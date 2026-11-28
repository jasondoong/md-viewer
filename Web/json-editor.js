// Web/json-editor.js
//
// Shared, offline JSON *editor* for the preview page. Loaded as a plain script
// (no imports, no network) AFTER json-preview.js (it reuses MDPJSON.parse for
// validation) and json-tree.js, and BEFORE preview.js, in index.html.
//
//   globalThis.MDPJSONEditor.enter(host, options) -> controller
//   globalThis.MDPJSONEditor.exit()               // tear down the live editor
//   globalThis.MDPJSONEditor.requestSave()        // validate + report current text to native
//   globalThis.MDPJSONEditor.clear(documentID)    // drop stored in-progress text for a doc
//                                                 // (no host calls it today — the
//                                                 //  save-success exit clears via
//                                                 //  exit(); see clear() below)
//
// `options` may carry:
//   { documentID }  stable per-window identity; in-progress text is kept here so an
//                  accidental re-render (e.g. a folder-watch refresh) does not lose
//                  unsaved edits. Never reused across identities.
//   { source }      the original source string, shown on first entry (preserves the
//                  on-disk formatting, so a no-op save is a no-op on the file).
//
// The editor renders a <textarea> bound to the editable text plus a small toolbar
// (Save / Cancel / status). It validates on every change with MDPJSON.parse and
// reports { dirty, valid, error } to the native side through a `jsonEditor`
// message handler. Saving goes through `requestSave`, which validates again and
// reports the FULL current text (only valid JSON is reported) to native for the
// host to write. Nothing is written from the web layer.
//
// Safety: the editor never reaches marked / innerHTML / the Markdown URL
// pipeline. The textarea value is plain text; status strings are text nodes only,
// so markup in a JSON string or key is data, never HTML/JS.
//
// Windows host compatibility: this module only posts to native when a `jsonEditor`
// WebKit handler is present — `postNative` checks for the handler first, so on a
// host that does not wire it (e.g. the Windows host) no state or save message is
// ever delivered, and enter / input / requestSave never throw. Loading this
// script is a no-op there; if such a host still routes to the editor via
// `setJSONEdit`, the editor DOM still renders and edits work locally — only the
// native reports are silently dropped.

(function (root) {
  "use strict";

  // Bound the editable text so an impractically huge document is not crammed into
  // a single <textarea> (and the save bridge is never handed an unbounded payload).
  var EDITOR_MAX_BYTES = 5 * 1024 * 1024; // 5 MiB, matching the paste input limit
  var INDENT_SPACES = 2; // Tab inserts this many spaces for convenience

  // In-progress text per document identity. A new identity gets its own entry; the
  // map is LRU-bounded so it cannot grow without limit.
  var store = new Map();
  var MAX_STORE = 32;

  // The single live editor (one host at a time, like json-tree's moduleActive).
  var active = null;

  // Post a message to the native side. Guarded so a host without the handler (e.g.
  // the Windows host, or a build that predates this feature) is unaffected.
  function postNative(msg) {
    if (window.webkit && window.webkit.messageHandlers &&
        window.webkit.messageHandlers.jsonEditor) {
      window.webkit.messageHandlers.jsonEditor.postMessage(msg);
    }
  }

  function textNode(doc, s) { return doc.createTextNode(s); }

  function makeEl(doc, tag, className) {
    var el = doc.createElement(tag);
    if (className) el.className = className;
    return el;
  }

  // A readable validity message. Line/column is appended only when the parser gave
  // a certain numeric offset (reusing MDPJSON.lineColumn); we never guess a spot.
  function validityMessage(source, err) {
    var base = (err && err.message) ? err.message : "invalid JSON";
    if (err && typeof err.offset === "number" && MDPJSON.lineColumn) {
      var loc = MDPJSON.lineColumn(source, err.offset);
      return base + " (line " + loc.line + ", column " + loc.column + ")";
    }
    return base;
  }

  // Validate `text` with the lossless parser and return { valid, message }.
  function validate(text) {
    var r = MDPJSON.parse(text);
    if (r.ok) return { valid: true, message: "" };
    return { valid: false, message: validityMessage(text, r.error) };
  }

  function makeEditor(host, doc, documentID, source) {
    var s = store.get(documentID);
    if (s && documentID != null) {
      // LRU refresh: Map keeps an existing key at its original insertion
      // position, so delete + set moves this entry to the most-recently-used
      // end; when the store later overflows, the head (least recently used)
      // is the key evicted below.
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
    // On first entry for this identity, seed from the original source so the
    // on-disk formatting is preserved and an unchanged save rewrites the same
    // bytes. A later entry (e.g. after a folder-watch refresh) keeps in-progress
    // edits already in the store.

    var root = makeEl(doc, "div", "json-editor");

    var toolbar = makeEl(doc, "div", "json-editor-toolbar");
    var saveBtn = makeEl(doc, "button", "json-editor-btn json-editor-save");
    saveBtn.type = "button";
    saveBtn.textContent = "Save";
    saveBtn.setAttribute("title", "Save JSON (⌘S)");
    saveBtn.setAttribute("aria-label", "Save JSON");
    saveBtn.addEventListener("click", function () {
      if (!active || !active.alive) return;
      refresh(active, false);
      postNative({ kind: "saveRequest", documentID: active.documentID });
    });
    var cancelBtn = makeEl(doc, "button", "json-editor-btn json-editor-cancel");
    cancelBtn.type = "button";
    cancelBtn.textContent = "Cancel";
    cancelBtn.setAttribute("title", "Cancel editing and discard changes");
    cancelBtn.setAttribute("aria-label", "Cancel editing");
    cancelBtn.addEventListener("click", function () {
      // Cancel is a REQUEST to native: native leaves edit mode and replies
      // with setJSONEdit(false), which tears this editor down and restores the
      // read-only tree. Tearing down locally without that reply left native
      // stuck in edit mode with a blank preview. On a host without the
      // jsonEditor handler (e.g. the Windows host) the post is dropped and
      // the editor stays open — consistent with Save, which needs it too.
      if (!active) return;
      postNative({ kind: "cancel", documentID: active.documentID });
    });
    var statusEl = makeEl(doc, "div", "json-editor-status");
    statusEl.setAttribute("role", "status");
    toolbar.appendChild(saveBtn);
    toolbar.appendChild(cancelBtn);
    toolbar.appendChild(statusEl);

    var textarea = doc.createElement("textarea");
    textarea.className = "json-editor-textarea";
    textarea.spellcheck = false;
    textarea.setAttribute("aria-label", "JSON source editor");
    textarea.value = s.text;

    // Tab inserts spaces rather than moving focus — expected for JSON editing.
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

    root.appendChild(toolbar);
    root.appendChild(textarea);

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
    // Start from a clean host so a prior tree / raw view can't linger under the
    // editor (belt-and-suspenders on top of destroyEditor / tree.destroy above).
    while (host.firstChild) host.removeChild(host.firstChild);
    host.appendChild(root);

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

  // Recompute validity/dirtiness, update the toolbar, and report to native.
  function refresh(ed, initial) {
    if (!ed.alive) return;
    var s = ed.state;
    s.text = ed.textarea.value;
    var v = validate(s.text);
    s.valid = v.valid;
    s.dirty = (s.text !== s.source);

    // Toolbar status (text nodes only — markup stays inert).
    var msg = "";
    if (!v.valid) {
      msg = "Invalid JSON: " + v.message;
    } else if (s.dirty) {
      msg = "Unsaved changes";
    } else {
      msg = "Valid JSON";
    }
    while (ed.statusEl.firstChild) ed.statusEl.removeChild(ed.statusEl.firstChild);
    ed.statusEl.appendChild(ed.doc.createTextNode(msg));
    ed.statusEl.classList.toggle("json-editor-status-invalid", !v.valid);
    ed.saveBtn.disabled = (!v.valid || !s.dirty);

    postNative({
      kind: "state",
      documentID: ed.documentID,
      dirty: s.dirty,
      valid: v.valid,
      error: v.valid ? "" : v.message,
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

  var MDPJSONEditor = {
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
          requestSave: function () { MDPJSONEditor.requestSave(); },
          exit: function () { MDPJSONEditor.exit(); }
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
        requestSave: function () { MDPJSONEditor.requestSave(); },
        exit: function () { MDPJSONEditor.exit(); }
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

    // Validate the live editor and report the result to native. Only valid JSON is
    // reported with its full text; native decides where/how to write.
    requestSave: function (requestID) {
      if (!active || !active.alive) return;
      var ed = active;
      var s = ed.state;
      s.text = ed.textarea.value;
      var v = validate(s.text);
      if (!v.valid) {
        postNative({
          kind: "save",
          requestID: requestID,
          documentID: ed.documentID,
          ok: false,
          error: v.message
        });
        return;
      }
      postNative({
        kind: "save",
        requestID: requestID,
        documentID: ed.documentID,
        ok: true,
        text: s.text
      });
    },

    // Drop stored in-progress text for a document identity.
    //
    // Dead path (plan B11): no host calls this today. The macOS app bridges only
    // MDP.render / MDP.setJSONEdit / MDP.requestSave, and every edit-mode exit —
    // including the save-success exit (native replies setJSONEdit(false) after
    // handleJSONSaveResult(ok:true)) — already deletes the active document's store
    // entry in exit(). Clearing via clear() as well would be a redundant second
    // cleanup of the same entry, so it is deliberately NOT wired in.
    //
    // Kept as public API so a host can discard a document's in-progress draft
    // without tearing the editor down (e.g. a dropped identity). It is idempotent,
    // and calling it after exit() is a safe no-op — both locked in by
    // test/editor.test.js (B11).
    clear: function (documentID) {
      if (documentID != null) store.delete(documentID);
    },

    limits: { editorMaxBytes: EDITOR_MAX_BYTES }
  };

  if (root && typeof root === "object") root.MDPJSONEditor = MDPJSONEditor;
  if (typeof module !== "undefined" && module.exports) module.exports = MDPJSONEditor;
})(typeof globalThis !== "undefined" ? globalThis : this);
