// Web/md-editor.js
//
// Shared, offline Markdown *editor* for the preview page. Loaded as a plain script
// (no imports, no network) after json-editor.js (which is loaded after json-preview.js
// and json-tree.js), and BEFORE preview.js, in index.html.
//
//   globalThis.MDPMDEditor.enter(host, options) -> controller
//   globalThis.MDPMDEditor.exit()              // tear down the live editor
//   globalThis.MDPMDEditor.requestSave()       // report current text to native
//   globalThis.MDPMDEditor.clear(documentID)   // drop stored in-progress text for a doc
//
// `options` may carry:
//   { documentID }  stable per-window identity; in-progress text is kept here so an
//                  accidental re-render (e.g. a folder-watch refresh) does not lose
//                  unsaved edits. Never reused across identities.
//   { source }      the original source string, shown on first entry (preserves the
//                  on-disk formatting, so a no-op save rewrites the same bytes).
//
// The editor renders a <textarea> bound to the editable text plus a small toolbar
// (Save / Cancel / status). Unlike the JSON editor, there is NO validation:
// Markdown has no formal grammar, so only dirty tracking is provided.
// Saving goes through `requestSave`, which reports the FULL current text
// (always ok:true) to native for the host to write. Nothing is written from
// the web layer.
//
// Safety: the editor never reaches marked / innerHTML / the Markdown URL
// pipeline. The textarea value is plain text; status strings are text nodes only,
// so markup in a Markdown file is data, never HTML/JS.
//
// Windows host compatibility: this module only posts to native when a `mdEditor`
// WebKit handler is present — `postNative` checks for the handler first, so on a
// host that does not wire it (e.g. the Windows host) no state or save message is
// ever delivered, and enter / input / requestSave never throw. Loading this
// script is a no-op there; if such a host still routes to the editor via
// `setMDEdit`, the editor DOM still renders and edits work locally — only the
// native reports are silently dropped.

(function (root) {
  "use strict";

  // Bound the editable text so an impractically huge document is not crammed into
  // a single <textarea>. Matches the editor text limit used by the native side.
  var EDITOR_MAX_BYTES = 5 * 1024 * 1024; // 5 MiB

  // Tab inserts 2 spaces for list indentation convenience.
  var INDENT_SPACES = 2;

  // In-progress text per document identity. A new identity gets its own entry; the
  // map is LRU-bounded so it cannot grow without limit.
  var store = new Map();
  var MAX_STORE = 32;

  // The single live editor (one host at a time).
  var active = null;

  // Post a message to the native side. Guarded so a host without the handler
  // (e.g. the Windows host, or a build that predates this feature) is unaffected.
  function postNative(msg) {
    if (window.webkit && window.webkit.messageHandlers &&
        window.webkit.messageHandlers.mdEditor) {
      window.webkit.messageHandlers.mdEditor.postMessage(msg);
    }
  }

  function makeEl(doc, tag, className) {
    var el = doc.createElement(tag);
    if (className) el.className = className;
    return el;
  }

  // Validate is not needed for Markdown — no formal grammar. Only dirty tracking.

  function makeEditor(host, doc, documentID, source) {
    var s = store.get(documentID);
    if (s && documentID != null) {
      // LRU refresh: delete + set moves this entry to the most-recently-used end.
      store.delete(documentID);
      store.set(documentID, s);
    } else {
      s = { source: source, text: source };
      store.set(documentID, s);
      if (store.size > MAX_STORE) {
        var firstKey = store.keys().next().value;
        store.delete(firstKey);
      }
    }

    var rootEl = makeEl(doc, "div", "md-editor");

    var toolbar = makeEl(doc, "div", "md-editor-toolbar");
    var saveBtn = makeEl(doc, "button", "md-editor-btn md-editor-save");
    saveBtn.type = "button";
    saveBtn.textContent = "Save";
    saveBtn.setAttribute("title", "Save Markdown (⌘S)");
    saveBtn.setAttribute("aria-label", "Save Markdown");
    saveBtn.addEventListener("click", function () {
      if (!active || !active.alive) return;
      refresh(active, false);
      postNative({ kind: "saveRequest", documentID: active.documentID });
    });
    var cancelBtn = makeEl(doc, "button", "md-editor-btn md-editor-cancel");
    cancelBtn.type = "button";
    cancelBtn.textContent = "Cancel";
    cancelBtn.setAttribute("title", "Cancel editing and discard changes");
    cancelBtn.setAttribute("aria-label", "Cancel editing");
    cancelBtn.addEventListener("click", function () {
      if (!active) return;
      postNative({ kind: "cancel", documentID: active.documentID });
    });
    var statusEl = makeEl(doc, "div", "md-editor-status");
    statusEl.setAttribute("role", "status");
    toolbar.appendChild(saveBtn);
    toolbar.appendChild(cancelBtn);
    toolbar.appendChild(statusEl);

    var textarea = doc.createElement("textarea");
    textarea.className = "md-editor-textarea";
    textarea.spellcheck = false;
    textarea.setAttribute("aria-label", "Markdown source editor");
    textarea.value = s.text;

    // Tab inserts spaces rather than moving focus.
    textarea.addEventListener("keydown", function (e) {
      if (e.key === "Tab") {
        e.preventDefault();
        var start = textarea.selectionStart;
        var end = textarea.selectionEnd;
        var spaces = " ".repeat(INDENT_SPACES);
        textarea.setRangeText(spaces, start, end, "end");
        onChange();
      }
    });

    rootEl.appendChild(toolbar);
    rootEl.appendChild(textarea);

    var ed = {
      host: host,
      doc: doc,
      documentID: documentID,
      textarea: textarea,
      state: s,
      saveBtn: saveBtn,
      cancelBtn: cancelBtn,
      statusEl: statusEl,
      alive: true,
      frameId: null,
      onChange: onChange
    };

    textarea.addEventListener("input", onChange);
    // Remove any prior editor/tree from the host.
    while (host.firstChild) host.removeChild(host.firstChild);
    host.appendChild(rootEl);

    // Report initial state synchronously so native can enable/disable Save.
    refresh(ed, true);

    // Focus the editor for immediate typing.
    try { textarea.focus(); } catch (e) { /* ignore */ }

    return ed;
  }

  // Throttled (one report per animation frame) state update to native.
  function onChange() {
    if (!active || !active.alive) return;
    var ed = active;
    if (ed.frameId != null) return;
    ed.frameId = (typeof requestAnimationFrame === "function")
      ? requestAnimationFrame(function () { ed.frameId = null; refresh(ed, false); })
      : setTimeout(function () { ed.frameId = null; refresh(ed, false); }, 0);
  }

  // Recompute dirtiness, update the toolbar, and report to native.
  function refresh(ed, initial) {
    if (!ed.alive) return;
    var s = ed.state;
    s.text = ed.textarea.value;
    s.dirty = (s.text !== s.source);

    // Toolbar status (text nodes only — markup stays inert).
    var msg = s.dirty ? "Unsaved changes" : "";
    while (ed.statusEl.firstChild) ed.statusEl.removeChild(ed.statusEl.firstChild);
    ed.statusEl.appendChild(ed.doc.createTextNode(msg));
    ed.saveBtn.disabled = !s.dirty;

    postNative({
      kind: "state",
      documentID: ed.documentID,
      dirty: s.dirty,
      length: s.text.length
    });
  }

  function destroyEditor() {
    if (!active) return;
    var ed = active;
    ed.alive = false;
    if (ed.frameId != null) {
      if (typeof cancelAnimationFrame === "function") cancelAnimationFrame(ed.frameId);
      else clearTimeout(ed.frameId);
      ed.frameId = null;
    }
    if (ed.host && ed.host._activeEditor === ed) ed.host._activeEditor = null;
    if (ed.rootEl && ed.rootEl.parentNode) ed.rootEl.parentNode.removeChild(ed.rootEl);
    active = null;
  }

  var MDPMDEditor = {
    // Enter edit mode on `host`. Idempotent for the same host+identity: an already
    // live editor is reused so unsaved edits and focus survive a re-render.
    enter: function (host, options) {
      var doc = (typeof document !== "undefined") ? document : null;
      if (!host || !doc) return null;
      options = options || {};
      var documentID = (options.documentID != null) ? options.documentID : null;

      // A live editor for the same host and identity is reused as-is.
      if (active && active.host === host && active.documentID === documentID) {
        return {
          alive: true,
          requestSave: function () { MDPMDEditor.requestSave(); },
          exit: function () { MDPMDEditor.exit(); }
        };
      }

      // Tear down any previous editor (different identity or a live tree) first.
      destroyEditor();
      if (host._activeTree && host._activeTree.destroy) host._activeTree.destroy();

      var ed = makeEditor(host, doc, documentID, options.source || "");
      ed.rootEl = ed.host.firstChild;
      host._activeEditor = ed;
      active = ed;

      return {
        alive: true,
        requestSave: function () { MDPMDEditor.requestSave(); },
        exit: function () { MDPMDEditor.exit(); }
      };
    },

    // Leave edit mode: tear down the editor and drop its in-progress text so the
    // next entry starts from the current on-disk/pasted source.
    exit: function () {
      if (!active) return;
      var ed = active;
      if (ed.documentID != null) store.delete(ed.documentID);
      destroyEditor();
    },

    // Report the current editor text to native. Always ok:true (no validation
    // for Markdown). Only valid while an editor is active.
    requestSave: function (requestID) {
      if (!active || !active.alive) return;
      var ed = active;
      var s = ed.state;
      s.text = ed.textarea.value;
      postNative({
        kind: "save",
        requestID: requestID,
        documentID: ed.documentID,
        ok: true,
        text: s.text
      });
    },

    // Drop stored in-progress text for a document identity.
    clear: function (documentID) {
      if (documentID != null) store.delete(documentID);
    },

    limits: { editorMaxBytes: EDITOR_MAX_BYTES }
  };

  if (root && typeof root === "object") root.MDPMDEditor = MDPMDEditor;
  if (typeof module !== "undefined" && module.exports) module.exports = MDPMDEditor;
})(typeof globalThis !== "undefined" ? globalThis : this);
