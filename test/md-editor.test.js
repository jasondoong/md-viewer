// test/md-editor.test.js — P1: skeleton + public-API lock-in for MDPMDEditor
// (the Markdown source editor planned in md_edit_plan.md §4.1).
// Run: node test/md-editor.test.js
//
// These tests are written against the plan BEFORE any implementation exists:
// they are EXPECTED TO FAIL (red) until Web/md-editor.js and the preview.js
// additions (MDP.setMDEdit / MDP.requestSaveMD / the markdown branch's
// mdEditing payload) land. They mirror the structure and DOM mock of
// test/editor.test.js (A1–B13) and the plan's P1 acceptance items:
//
//   M1   public API surface (enter/exit/requestSave/clear, 5 MiB limit)
//   M2   enter injects toolbar + textarea; source seeded verbatim;
//        aria-label "Markdown source editor"; spellcheck off
//   M3   state reports {kind:"state", documentID, dirty, length} — NO
//        valid/error keys — rAF-throttled; Save button enabled iff dirty;
//        status text "Unsaved changes" / ""
//   M4   requestSave posts {kind:"save", ok:true, text:<full text>, requestID,
//        documentID}; there is no validation concept, so even a pristine
//        editor posts the full text (the dirty gate is native-side)
//   M5   requestSave with no live editor posts nothing
//   M6   toolbar Save → {kind:"saveRequest"}; Cancel → {kind:"cancel"}; the
//        editor stays mounted (teardown comes from native's setMDEdit(false))
//   M7   exit clears the store; re-enter with the same identity seeds from
//        the source again (no stale draft)
//   M8   per-documentID draft isolation across identity switches (no exit)
//   M9   store LRU bound (32) with true LRU eviction
//   M10  security gate: <script> markup in the markdown stays inert textarea
//        text (never marked / innerHTML / URL pipeline)
//   M11  handler-less host (no window.webkit): enter + input + requestSave
//        never throw and deliver no message
//   M12  preview.js routing: setMDEdit(true) → enter with the last payload's
//        documentID + markdown source; setMDEdit(false) → exit + markdown
//        re-render (or exit only for non-markdown); the markdown branch of
//        renderDocument with payload.mdEditing skips marked.parse and enters
//        the editor (without it, exits any live editor first); requestSaveMD
//        routes; the whole thing is a no-op when the module is absent
//
// The editor's class names are asserted on the mirrored json-editor names
// with the "md-" prefix (.md-editor / .md-editor-toolbar / .md-editor-save /
// .md-editor-cancel / .md-editor-status / .md-editor-textarea), per the
// plan's "對鏡复刻" mapping (§3).

"use strict";

// ---- Minimal DOM mock ---------------------------------------------------
// (Same subset as test/editor.test.js, sufficient to load and drive the
// editor's public API.)

class TextNode {
  constructor(text) {
    this.nodeType = 3;
    this._text = String(text);
    this._parent = null;
  }
  get textContent() { return this._text; }
  set textContent(v) { this._text = String(v); }
  get firstChild() { return null; }
  get parentNode() { return this._parent; }
}

class ClassList {
  constructor() { this._set = new Set(); }
  add(c) { this._set.add(c); }
  remove(c) { this._set.delete(c); }
  contains(c) { return this._set.has(c); }
  toggle(c, force) {
    const has = this._set.has(c);
    const on = (force === undefined) ? !has : !!force;
    if (on) this._set.add(c); else this._set.delete(c);
    return on;
  }
  get length() { return this._set.size; }
}

// ---- Realistic innerHTML serialization (mock) ---------------------------
// Subset of the browser HTML serialization algorithm, enough for the editor's
// DOM (div/button/textarea + text nodes) and for the M10 security controls:
//   - text nodes escape & < > (markup inside a text node is inert data);
//   - attribute values escape & " >;
//   - raw-text elements (<script>/<style>) serialize their content verbatim;
//   - a <textarea> assigned via `.value` has no DOM content and serializes
//     without it, as in a real browser.
function escapeTextNode(s) {
  return String(s).replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/>/g, "&gt;");
}
function escapeAttrValue(s) {
  return String(s).replace(/&/g, "&amp;").replace(/"/g, "&quot;").replace(/>/g, "&gt;");
}
const VOID_TAGS = new Set(["area","base","br","col","embed","hr","img","input","link","meta","source","track","wbr"]);
const RAW_TEXT_TAGS = new Set(["script","style"]);
function serializeNode(node) {
  if (node.nodeType === 3) return escapeTextNode(node._text);
  const tag = node.tagName.toLowerCase();
  let out = "<" + tag;
  for (const name in node._attributes) {
    out += " " + name + '="' + escapeAttrValue(node._attributes[name]) + '"';
  }
  out += ">";
  if (RAW_TEXT_TAGS.has(tag)) {
    out += node._children.filter(c => c.nodeType === 3).map(c => c._text).join("");
  } else {
    out += node._children.map(serializeNode).join("");
  }
  if (!VOID_TAGS.has(tag)) out += "</" + tag + ">";
  return out;
}

class MockElement {
  constructor(tag) {
    this.nodeType = 1;
    this.tagName = tag.toUpperCase();
    this._children = [];
    this._parent = null;
    this._listeners = {};
    this._attributes = {};
    this._className = "";
    this.style = {};
    this.tabIndex = 0;
    this._classList = new ClassList();
    this._focused = false;
    this._hidden = false;
    this.value = "";
    this.disabled = false;
    this.type = "";
  }

  get hidden() { return this._hidden; }
  set hidden(v) { this._hidden = !!v; }

  get className() { return this._className; }
  set className(v) {
    this._className = String(v);
    this._classList = new ClassList();
    this._className.split(/\s+/).filter(Boolean).forEach(c => this._classList.add(c));
  }

  get classList() { return this._classList; }

  get firstChild() { return this._children[0] || null; }
  get lastChild() { return this._children[this._children.length - 1] || null; }
  get parentNode() { return this._parent; }
  get children() { return this._children.filter(c => c.nodeType === 1); }

  get textContent() {
    return this._children.map(c => {
      if (c.nodeType === 3) return c.textContent;
      return c.textContent || "";
    }).join("");
  }
  set textContent(v) {
    this._children = [];
    if (v) this._children.push(new TextNode(v));
  }

  get innerHTML() { return this._children.map(serializeNode).join(""); }
  // Minimal setter: no DOM parsing — children are cleared and the raw markup is
  // recorded on the element for assertions (preview.js's Markdown branch assigns
  // `content.innerHTML` after running marked).
  set innerHTML(html) {
    for (const c of this._children) c._parent = null;
    this._children = [];
    this._rawInnerHTML = String(html);
  }

  // No selector parsing: preview.js's Markdown post-processing (addHeadingIDs /
  // highlight) is call-safe without a DOM parser.
  querySelectorAll() { return []; }

  appendChild(child) {
    child._parent = this;
    this._children.push(child);
    return child;
  }

  remove() {
    if (this._parent) this._parent.removeChild(this);
  }

  removeChild(child) {
    const i = this._children.indexOf(child);
    if (i !== -1) { this._children.splice(i, 1); child._parent = null; }
    return child;
  }

  setAttribute(name, val) { this._attributes[name] = String(val); }
  getAttribute(name) { return this._attributes[name] != null ? this._attributes[name] : null; }
  removeAttribute(name) { delete this._attributes[name]; }

  addEventListener(type, fn) {
    if (!this._listeners[type]) this._listeners[type] = [];
    this._listeners[type].push(fn);
  }
  dispatchEvent(type, ev) {
    (this._listeners[type] || []).forEach(fn => fn(ev || { preventDefault() {} }));
  }
  click() { this.dispatchEvent("click"); }
  focus() { this._focused = true; }

  // Minimal class-selector support for the editor's structure assertions: a
  // leading-dot selector (".foo") matches the first descendant element bearing
  // that class. Descendants only (matches DOM querySelector, excludes self).
  querySelector(selector) {
    let cls = null;
    if (typeof selector === "string" && selector.charAt(0) === ".") cls = selector.slice(1);
    const found = [];
    const walk = (node) => {
      for (const child of node._children) {
        if (child.nodeType !== 1) continue;
        if (cls == null ? true : child.classList.contains(cls)) found.push(child);
        walk(child);
      }
    };
    walk(this);
    return found[0] || null;
  }
}

function makeDoc() {
  return {
    _active: null,
    createTextNode(t) { return new TextNode(t); },
    createElement(tag) { return new MockElement(tag); },
    addEventListener() {},
    get activeElement() { return this._active || null; },
    set activeElement(v) { this._active = v; },
  };
}

// ---- Load modules -------------------------------------------------------
const doc = makeDoc();
let rafQueue = [];
let rafId = 0;
globalThis.document = doc;
globalThis.window = {
  requestAnimationFrame: (cb) => { rafQueue.push(cb); return ++rafId; },
  cancelAnimationFrame: () => {},
  getSelection: () => ({ type: "None" }),
  innerHeight: 800,
};
globalThis.requestAnimationFrame = globalThis.window.requestAnimationFrame;
globalThis.cancelAnimationFrame = globalThis.window.cancelAnimationFrame;

function drainFrames(maxIterations) {
  const limit = maxIterations || 200;
  let i = 0;
  while (rafQueue.length > 0 && i < limit) {
    const batch = rafQueue.splice(0, rafQueue.length);
    for (const cb of batch) { if (cb) cb(0); }
    i++;
  }
}

// Load md-editor.js the same way editor.test.js loads json-editor.js. The file
// does not exist yet (plan P1 is unimplemented): record that as a failure and
// keep the rest of the suite runnable so every planned behaviour fails loudly
// instead of the script crashing on load.
const fs = require("fs");
const path = require("path");
const Module = require("module");

// ---- Test helpers -------------------------------------------------------
let passed = 0, failed = 0;
function assert(cond, msg) {
  if (cond) { passed++; }
  else { failed++; console.error("  FAIL: " + msg); }
}
function section(name) { console.log("\n" + name); }
// Runs a section body, converting a throw (e.g. MDPMDEditor is undefined
// before implementation) into a single counted failure.
function drive(label, fn) {
  try {
    fn();
  } catch (e) {
    failed++;
    console.error("  FAIL (threw): " + label + " — " + (e && e.message ? e.message : e));
  }
}

let mdEditorSrc = null;
try {
  mdEditorSrc = fs.readFileSync(path.join(__dirname, "../Web/md-editor.js"), "utf8");
} catch (e) {
  mdEditorSrc = null;
}
if (mdEditorSrc != null) {
  const editorModule = new Module("md-editor", null);
  editorModule._compile(mdEditorSrc, path.join(__dirname, "../Web/md-editor.js"));
}
const realEditor = globalThis.MDPMDEditor; // undefined until P1 lands

// ---- Tests --------------------------------------------------------------

// M1.1 MDPMDEditor public API surface exists (plan §4.1, mirrors A1.1).
section("M1.1 MDPMDEditor public API surface");
assert(mdEditorSrc != null, "Web/md-editor.js exists (plan P1: new module)");
assert(globalThis.MDPMDEditor != null, "MDPMDEditor is exported/defined");
assert(globalThis.MDPMDEditor && typeof globalThis.MDPMDEditor.enter === "function", "enter is a function");
assert(globalThis.MDPMDEditor && typeof globalThis.MDPMDEditor.exit === "function", "exit is a function");
assert(globalThis.MDPMDEditor && typeof globalThis.MDPMDEditor.requestSave === "function", "requestSave is a function");
assert(globalThis.MDPMDEditor && typeof globalThis.MDPMDEditor.clear === "function", "clear is a function");
assert(globalThis.MDPMDEditor && globalThis.MDPMDEditor.limits &&
       globalThis.MDPMDEditor.limits.editorMaxBytes === 5 * 1024 * 1024,
  "limits.editorMaxBytes is 5 MiB (reuses Workspace.editorTextLimit)");

// M1.2 Guard: enter(null) is a no-op returning null (mirrors A1.2).
section("M1.2 enter(null) guard");
drive("enter(null) guard", () => {
  assert(globalThis.MDPMDEditor.enter(null, { documentID: "x", source: "# x" }) === null,
    "enter(null, …) returns null");
});

// M2. enter injects the toolbar + textarea and seeds the source verbatim
// (plan §4.1: textarea + Save / Cancel / status toolbar; mirrors A2/B1).
section("M2. enter injects .md-editor-textarea + Save/Cancel and seeds the source verbatim");
drive("M2 enter structure", () => {
  const host = new MockElement("div");
  const source = "# Title\n\n- item 1\n- item 2\n";
  const ctrl = globalThis.MDPMDEditor.enter(host, { documentID: "m2", source: source });
  assert(ctrl != null, "enter returns a controller");
  const ta = host.querySelector(".md-editor-textarea");
  assert(ta != null, "host contains .md-editor-textarea");
  assert(ta != null && ta.value === source,
    "textarea value equals the source verbatim (got: " + JSON.stringify(ta && ta.value) + ")");
  assert(ta != null && ta.getAttribute("aria-label") === "Markdown source editor",
    "textarea aria-label is 'Markdown source editor' (got: " +
      JSON.stringify(ta && ta.getAttribute("aria-label")) + ")");
  assert(ta != null && ta.spellcheck === false, "textarea has spellcheck off");
  const save = host.querySelector(".md-editor-save");
  assert(save != null, "host contains .md-editor-save button");
  const cancel = host.querySelector(".md-editor-cancel");
  assert(cancel != null, "host contains .md-editor-cancel button");
  assert(host.querySelector(".md-editor-status") != null, "host contains .md-editor-status");
  globalThis.MDPMDEditor.exit();
});

// M3. State reporting: the MD editor has NO validity concept (plan §2.2: no
// valid/error state). enter reports the initial state; input is throttled to
// one rAF frame; Save is enabled iff dirty; the status text is
// "Unsaved changes" / "" (mirrors B2, minus valid).
section("M3. input updates dirty and posts {kind:'state', documentID, dirty, length} (no valid/error) after rAF drain");
{
  const messages = [];
  globalThis.window.webkit = {
    messageHandlers: {
      mdEditor: { postMessage: (msg) => { messages.push(msg); } },
    },
  };
  const host = new MockElement("div");
  drive("M3 state reporting", () => {
    const source = "# A\n";
    globalThis.MDPMDEditor.enter(host, { documentID: "m3", source: source });
    const ta = host.querySelector(".md-editor-textarea");
    const save = host.querySelector(".md-editor-save");
    const status = host.querySelector(".md-editor-status");
    assert(ta != null, "host contains .md-editor-textarea");
    assert(save != null, "host contains .md-editor-save");
    assert(status != null, "host contains .md-editor-status");

    // enter reports its initial state synchronously: not dirty; no validity keys.
    let last = messages.length ? messages[messages.length - 1] : null;
    assert(last != null && last.kind === "state" && last.dirty === false,
      "enter posts initial state {kind:state, dirty:false} (got: " + JSON.stringify(last) + ")");
    assert(last != null && !("valid" in last),
      "state has NO valid key (markdown has no validity concept) (got: " + JSON.stringify(last) + ")");
    assert(last != null && !("error" in last),
      "state has NO error key (got: " + JSON.stringify(last) + ")");
    assert(last != null && last.length === source.length,
      "state.length matches the textarea value (got: " + JSON.stringify(last && last.length) + ")");
    assert(save.disabled === true,
      "Save is disabled for a pristine draft (got: " + save.disabled + ")");
    const afterEnter = messages.length;

    // Make a change and fire `input`.
    ta.value = "# A\n\nchanged\n";
    ta.dispatchEvent("input");
    assert(messages.length === afterEnter,
      "input alone posts nothing (report is throttled to an animation frame)");
    drainFrames();

    last = messages.length ? messages[messages.length - 1] : null;
    assert(last != null && last.kind === "state",
      "after draining rAF, a state message was posted (got: " + JSON.stringify(last) + ")");
    assert(last != null && last.dirty === true,
      "state.dirty is true after a change (got: " + JSON.stringify(last && last.dirty) + ")");
    assert(last != null && last.documentID === "m3",
      "state carries the editor's documentID (got: " + JSON.stringify(last && last.documentID) + ")");
    assert(last != null && last.length === ta.value.length,
      "state.length matches the changed textarea value (got: " + JSON.stringify(last && last.length) + ")");
    assert(last != null && !("valid" in last) && !("error" in last),
      "the dirty state still carries no valid/error keys (got: " + JSON.stringify(last) + ")");
    assert(save.disabled === false,
      "Save is enabled for a dirty draft (got: " + save.disabled + ")");
    assert(status.textContent === "Unsaved changes",
      "status text is 'Unsaved changes' while dirty (got: " + JSON.stringify(status.textContent) + ")");

    // Reverting to the source flips dirty back to false.
    ta.value = source;
    ta.dispatchEvent("input");
    drainFrames();
    last = messages.length ? messages[messages.length - 1] : null;
    assert(last != null && last.kind === "state" && last.dirty === false,
      "dirty flips back to false when the value returns to the source (got: " + JSON.stringify(last) + ")");
    assert(save.disabled === true, "Save is disabled again once pristine (got: " + save.disabled + ")");
    assert(status.textContent === "",
      "status text is empty when pristine (got: " + JSON.stringify(status.textContent) + ")");

    globalThis.MDPMDEditor.exit();
  });
  delete globalThis.window.webkit;
}

// M4. requestSave reports to native synchronously: it posts
// {kind:"save", ok:true, text:<full current text>, requestID, documentID}.
// There is no validation that can fail (plan §2.2), so even a PRISTINE editor
// posts ok:true with the full text; the dirty gate lives on the native side.
// A save message must never carry an error property (mirrors B4, minus the
// invalid branch).
section("M4. requestSave posts {kind:'save', ok:true, full text, requestID, documentID} — always, even pristine");
{
  const messages = [];
  globalThis.window.webkit = {
    messageHandlers: {
      mdEditor: { postMessage: (msg) => { messages.push(msg); } },
    },
  };
  const host = new MockElement("div");
  drive("M4 requestSave", () => {
    const source = "# A\n";
    globalThis.MDPMDEditor.enter(host, { documentID: "m4", source: source });
    const ta = host.querySelector(".md-editor-textarea");
    assert(ta != null, "host contains .md-editor-textarea");

    // (a) Dirty: make a change, flush the throttled state, then save with a
    //     request id.
    ta.value = "# A\n\nmore\n";
    ta.dispatchEvent("input");
    drainFrames();
    const before = messages.length;
    globalThis.MDPMDEditor.requestSave("request-42");
    const save = messages.length > before ? messages[messages.length - 1] : null;
    assert(save != null && save.kind === "save",
      "dirty requestSave posts a save message (got: " + JSON.stringify(save) + ")");
    assert(save != null && save.ok === true,
      "save has ok:true (got: " + JSON.stringify(save && save.ok) + ")");
    assert(save != null && save.text === ta.value,
      "save carries the full current text, not the source (got: " + JSON.stringify(save && save.text) + ")");
    assert(save != null && save.documentID === "m4",
      "save carries the editor's documentID (got: " + JSON.stringify(save && save.documentID) + ")");
    assert(save != null && save.requestID === "request-42",
      "save echoes the request identity (got: " + JSON.stringify(save && save.requestID) + ")");
    assert(save != null && !("error" in save),
      "save carries no error property (got: " + JSON.stringify(save) + ")");

    // (b) Pristine: reverting and saving still posts ok:true with the full
    //     (unmodified) text — the web layer never gates on dirty.
    ta.value = source;
    ta.dispatchEvent("input");
    drainFrames();
    const beforePristine = messages.length;
    globalThis.MDPMDEditor.requestSave();
    const pristine = messages.length > beforePristine ? messages[messages.length - 1] : null;
    assert(pristine != null && pristine.kind === "save" && pristine.ok === true &&
           pristine.text === source,
      "pristine requestSave still posts ok:true with the full text (got: " + JSON.stringify(pristine) + ")");

    globalThis.MDPMDEditor.exit();
  });
  delete globalThis.window.webkit;
}

// M5. requestSave with no active editor is a no-op: it must not post anything
// (mirrors B5).
section("M5. requestSave with no active editor posts no messages");
{
  const messages = [];
  globalThis.window.webkit = {
    messageHandlers: {
      mdEditor: { postMessage: (msg) => { messages.push(msg); } },
    },
  };
  drive("M5 no-op requestSave", () => {
    globalThis.MDPMDEditor.exit(); // ensure no editor is live
    globalThis.MDPMDEditor.requestSave();
    drainFrames(); // rule out any delayed post
    assert(messages.length === 0,
      "requestSave() with no active editor posts nothing (got " + messages.length +
        " message(s): " + JSON.stringify(messages) + ")");
  });
  delete globalThis.window.webkit;
}

// M6. Toolbar buttons: Save asks native to issue a save request
// ({kind:"saveRequest", documentID}); Cancel posts {kind:"cancel", documentID}
// and keeps the editor mounted (teardown arrives from native's
// setMDEdit(false); a silent post must never blank the preview) — mirrors B4's
// saveRequest and B12/B13.
section("M6. toolbar Save posts saveRequest; Cancel posts cancel and stays mounted");
{
  const messages = [];
  globalThis.window.webkit = {
    messageHandlers: {
      mdEditor: { postMessage: (msg) => { messages.push(msg); } },
    },
  };
  const host = new MockElement("div");
  drive("M6 toolbar routing", () => {
    globalThis.MDPMDEditor.enter(host, { documentID: "m6", source: "# A\n" });
    const before = messages.length;
    host.querySelector(".md-editor-save").click();
    let last = messages.length > before ? messages[messages.length - 1] : null;
    assert(last != null && last.kind === "saveRequest" && last.documentID === "m6",
      "Save click posts a saveRequest for the active document (got: " + JSON.stringify(last) + ")");

    const beforeCancel = messages.length;
    host.querySelector(".md-editor-cancel").click();
    last = messages.length > beforeCancel ? messages[messages.length - 1] : null;
    assert(last != null && last.kind === "cancel" && last.documentID === "m6",
      "Cancel click posts a cancel carrying the documentID (got: " + JSON.stringify(last) + ")");
    assert(host.querySelector(".md-editor-textarea") != null,
      "editor stays mounted after the cancel request (native replies with setMDEdit(false))");

    globalThis.MDPMDEditor.exit();
    assert(host.querySelector(".md-editor-textarea") == null,
      "the native reply tears the editor down");
  });
  delete globalThis.window.webkit;
}

// M7. exit tears down the editor AND drops the stored draft for the identity;
// re-entering with the same documentID and source starts from the source
// again (mirrors B6).
section("M7. exit clears the store; re-enter with the same ID+source starts from the source again");
{
  const messages = [];
  globalThis.window.webkit = {
    messageHandlers: {
      mdEditor: { postMessage: (msg) => { messages.push(msg); } },
    },
  };
  const host = new MockElement("div");
  drive("M7 exit clears store", () => {
    const source = "# A\n";
    globalThis.MDPMDEditor.enter(host, { documentID: "m7", source: source });
    let ta = host.querySelector(".md-editor-textarea");
    assert(ta != null && ta.value === source, "initial textarea value equals the source");

    ta.value = "# B\n\na stale draft\n";
    ta.dispatchEvent("input");
    drainFrames();
    let last = messages.length ? messages[messages.length - 1] : null;
    assert(last != null && last.kind === "state" && last.dirty === true,
      "editor reports dirty after the change (got: " + JSON.stringify(last) + ")");

    globalThis.MDPMDEditor.exit();
    assert(host.querySelector(".md-editor-textarea") == null,
      "editor DOM is removed from the host after exit");

    globalThis.MDPMDEditor.enter(host, { documentID: "m7", source: source });
    ta = host.querySelector(".md-editor-textarea");
    assert(ta != null && ta.value === source,
      "re-enter seeds the textarea from the source again (store cleared, no stale draft) (got: " +
        JSON.stringify(ta && ta.value) + ")");
    last = messages.length ? messages[messages.length - 1] : null;
    assert(last != null && last.kind === "state" && last.dirty === false,
      "re-enter reports a fresh state {dirty:false} (got: " + JSON.stringify(last) + ")");

    globalThis.MDPMDEditor.exit();
  });
  delete globalThis.window.webkit;
}

// M8. documentID isolation, tested through a lifecycle the code supports
// WITHOUT an explicit exit: switching identities mid-session tears down the
// live editor but must not touch the other identity's stored draft
// (mirrors B7.1).
section("M8. documentID isolation: drafts survive an identity switch within an edit session (no exit)");
{
  const host = new MockElement("div");
  drive("M8 draft isolation", () => {
    const idA = "m8-1";
    const idB = "m8-2";
    const sourceA = "# A\n";
    const sourceB = "# B\n";
    const draftA = "# A\n\nA's draft\n";
    const draftB = "# B\n\nB's draft\n";

    globalThis.MDPMDEditor.enter(host, { documentID: idA, source: sourceA });
    let ta = host.querySelector(".md-editor-textarea");
    assert(ta != null && ta.value === sourceA, "A seeded from sourceA");
    ta.value = draftA;
    ta.dispatchEvent("input");
    drainFrames(); // commit the draft before the switch

    globalThis.MDPMDEditor.enter(host, { documentID: idB, source: sourceB });
    ta = host.querySelector(".md-editor-textarea");
    assert(ta != null && ta.value === sourceB,
      "B seeded from sourceB, not A's draft (got: " + JSON.stringify(ta && ta.value) + ")");
    ta.value = draftB;
    ta.dispatchEvent("input");
    drainFrames();

    globalThis.MDPMDEditor.enter(host, { documentID: idA, source: sourceA });
    ta = host.querySelector(".md-editor-textarea");
    assert(ta != null && ta.value === draftA,
      "re-enter A restores its own draft (isolation + persistence) (got: " +
        JSON.stringify(ta && ta.value) + ")");

    globalThis.MDPMDEditor.enter(host, { documentID: idB, source: sourceB });
    ta = host.querySelector(".md-editor-textarea");
    assert(ta != null && ta.value === draftB,
      "re-enter B restores its own draft (got: " + JSON.stringify(ta && ta.value) + ")");

    globalThis.MDPMDEditor.exit();
  });
}

// M9. True LRU eviction (plan: "per-documentID draft store、LRU 上限 32",
// mirroring B7.2/B7.4): fill 32 distinct ids, access the oldest, insert a
// 33rd — the overflow evicts the next least-recently-used id, not the
// accessed one; a plain FIFO bound would be rejected.
section("M9. LRU store bound: 33 distinct ids evict the least-recently-used entry");
{
  const host = new MockElement("div");
  const FILL = 32; // MAX_STORE, mirroring json-editor.js
  drive("M9 LRU eviction", () => {
    const idOf = (i) => "m9-" + i;
    const sourceOf = (i) => "# doc " + i + "\n";
    const draftOf = (i) => "# doc " + i + "\ndraft\n";

    for (let i = 1; i <= FILL; i++) {
      globalThis.MDPMDEditor.enter(host, { documentID: idOf(i), source: sourceOf(i) });
      const ta = host.querySelector(".md-editor-textarea");
      assert(ta != null, "enter " + idOf(i) + " injects a textarea");
      if (ta != null) {
        ta.value = draftOf(i);
        ta.dispatchEvent("input");
        drainFrames(); // commit the draft before the next identity switch
      }
    }

    // Access the oldest id: its draft comes back and, under LRU, this makes it
    // the most-recently-used entry.
    globalThis.MDPMDEditor.enter(host, { documentID: idOf(1), source: sourceOf(1) });
    let ta = host.querySelector(".md-editor-textarea");
    assert(ta != null && ta.value === draftOf(1),
      "accessing the oldest id (m9-1) restores its draft (got: " + JSON.stringify(ta && ta.value) + ")");

    // Insert one more id: the store overflows (33 > 32) and must evict the
    // least-recently-used entry — m9-2, the next oldest — not m9-1.
    globalThis.MDPMDEditor.enter(host, { documentID: idOf(33), source: sourceOf(33) });
    ta = host.querySelector(".md-editor-textarea");
    assert(ta != null && ta.value === sourceOf(33),
      "m9-33 (new id) is seeded from its source (got: " + JSON.stringify(ta && ta.value) + ")");

    globalThis.MDPMDEditor.enter(host, { documentID: idOf(1), source: sourceOf(1) });
    ta = host.querySelector(".md-editor-textarea");
    assert(ta != null && ta.value === draftOf(1),
      "accessed draft (m9-1) is retained after the overflow eviction (got: " +
        JSON.stringify(ta && ta.value) + ")");

    globalThis.MDPMDEditor.enter(host, { documentID: idOf(2), source: sourceOf(2) });
    ta = host.querySelector(".md-editor-textarea");
    assert(ta != null && ta.value === sourceOf(2),
      "next least-recently-used id (m9-2) was evicted: re-enter seeds from source, " +
        "not draft (got: " + JSON.stringify(ta && ta.value) + ")");

    globalThis.MDPMDEditor.exit();
  });
}

// M10. SECURITY GATE (plan §4.1: "textarea 值與狀態文字皆純文字節點；不進入
// marked / innerHTML / URL pipeline" — do not weaken, mirrors B8): markdown
// containing <script> markup must remain inert plain textarea text.
section("M10. XSS: <script> in markdown stays inert textarea text; status is a text node; no execution");
{
  const payload = "# Title\n\n<script>window.__HACK=1</script>\n";

  // Control 1: a real SCRIPT element serializes with raw <script> markup (as
  // in a real browser), so the innerHTML assertions can detect live injection.
  const scratch = doc.createElement("div");
  const rawScript = doc.createElement("script");
  rawScript.appendChild(doc.createTextNode("window.__HACK=1"));
  scratch.appendChild(rawScript);
  assert(scratch.innerHTML.includes("<script>"),
    "control: a real SCRIPT element serializes with raw <script> markup (got: " + scratch.innerHTML + ")");
  // Control 2: the same payload as a TEXT node serializes escaped and creates
  // no elements — inert data, never markup.
  scratch.removeChild(rawScript);
  scratch.appendChild(doc.createTextNode(payload));
  assert(scratch.innerHTML.includes("&lt;script&gt;"),
    "control: payload as a text node serializes escaped (got: " + scratch.innerHTML + ")");
  assert(scratch.children.length === 0, "control: text-node payload creates no elements");

  assert(globalThis.window.__HACK === undefined,
    "precondition: window.__HACK is undefined before enter");

  const host = new MockElement("div");
  drive("M10 XSS gate", () => {
    const createdTextNodes = [];
    const origCreateTextNode = doc.createTextNode.bind(doc);
    doc.createTextNode = (t) => {
      const n = origCreateTextNode(t);
      createdTextNodes.push(n);
      return n;
    };
    try {
      globalThis.MDPMDEditor.enter(host, { documentID: "m10", source: payload });

      const ta = host.querySelector(".md-editor-textarea");
      assert(ta != null, "host contains .md-editor-textarea");
      assert(ta != null && ta.value === payload,
        "textarea value equals the payload source verbatim (plain text) (got: " +
          JSON.stringify(ta && ta.value) + ")");
      assert(ta != null && ta.innerHTML === "",
        "textarea has no DOM content: the payload lives only in its value property (got: " +
          JSON.stringify(ta && ta.innerHTML) + ")");

      // No SCRIPT element anywhere in the host subtree.
      const findByTag = (node, tag) => {
        for (const c of node._children) {
          if (c.nodeType !== 1) continue;
          if (c.tagName === tag) return c;
          const f = findByTag(c, tag);
          if (f) return f;
        }
        return null;
      };
      assert(findByTag(host, "SCRIPT") == null,
        "no SCRIPT element exists anywhere in the host subtree");

      // host.innerHTML: no raw <script> markup, no part of the payload.
      assert(host.innerHTML.indexOf("<script>") === -1,
        "host.innerHTML contains no raw <script> markup (got: " + host.innerHTML + ")");
      assert(host.innerHTML.indexOf("window.__HACK") === -1,
        "host.innerHTML contains no part of the payload (got: " + host.innerHTML + ")");

      drainFrames(); // also let any throttled state report run
      assert(globalThis.window.__HACK === undefined,
        "window.__HACK is undefined after enter (+rAF drain): the payload did not execute");

      // Status uses a safe text node: no element children, exactly one text
      // node created through doc.createTextNode.
      const status = host.querySelector(".md-editor-status");
      assert(status != null, "host contains .md-editor-status");
      assert(status != null && status.children.length === 0,
        "status has no element children (got " + (status ? status.children.length : "n/a") + ")");
      assert(status != null && status._children.length === 1 && status._children[0].nodeType === 3,
        "status holds exactly one text node (got " + (status ? status._children.length : "n/a") + ")");
      assert(status != null && createdTextNodes.some(n => status._children.includes(n)),
        "the status text node was created through doc.createTextNode (not innerHTML)");
    } finally {
      doc.createTextNode = origCreateTextNode;
    }

    globalThis.MDPMDEditor.exit();
    assert(globalThis.window.__HACK === undefined,
      "window.__HACK is still undefined after exit");
  });
}

// M11. Handler-less host (Windows host / older builds; plan §2.2 + risk 3):
// with `window.webkit` absent at all, enter + input + requestSave must run to
// completion without throwing and must not deliver any message to native
// (mirrors B9).
section("M11. no window.webkit (handler-less host): enter + input + requestSave never throw and post nothing");
{
  delete globalThis.window.webkit;
  assert(globalThis.window.webkit === undefined,
    "precondition: window.webkit is absent (handler-less host)");
  const posts = [];
  const realPostMessage = globalThis.window.postMessage;
  globalThis.window.postMessage = (msg) => { posts.push(msg); };

  const host = new MockElement("div");
  const source = "# A\n";
  drive("M11 handler-less lifecycle", () => {
      const ctrl = globalThis.MDPMDEditor.enter(host, { documentID: "m11", source: source });
      assert(ctrl != null, "enter returns a controller without window.webkit");
      const ta = host.querySelector(".md-editor-textarea");
      assert(ta != null && ta.value === source,
        "enter still injects the editor and seeds the textarea (the DOM needs no handler) (got: " +
          JSON.stringify(ta && ta.value) + ")");

      ta.value = "# A\n\nedited\n";
      ta.dispatchEvent("input");
      drainFrames();

      globalThis.MDPMDEditor.requestSave();
      assert(true, "enter + input + requestSave did not throw without window.webkit");
    });

  assert(globalThis.window.webkit === undefined,
    "window.webkit is still absent: the editor never (re)creates the bridge");
  assert(posts.length === 0,
    "no message was delivered through any fallback channel (got: " + JSON.stringify(posts) + ")");

  drive("M11 cleanup", () => { globalThis.MDPMDEditor.exit(); });
  globalThis.window.postMessage = realPostMessage;
}

// M12. preview.js routing (plan §4.1, mirrors B10): `setMDEdit(true)` →
// MDPMDEditor.enter with the content host and the last payload's documentID +
// markdown source; `setMDEdit(false)` → MDPMDEditor.exit() plus a Markdown
// branch re-render (or exit only for a non-markdown last payload); the
// markdown branch of renderDocument with payload.mdEditing enters the editor
// and SKIPS marked.parse (without it, it exits any live editor first);
// `requestSaveMD` routes to MDPMDEditor.requestSave; with the module absent
// (older / non-WKWebView hosts) the whole thing is a no-op that never throws.
//
// This is a ROUTING test: Web/preview.js is loaded for real (Module._compile)
// but MDPMDEditor is a STUB that records calls — the real editor's DOM
// behaviour is covered by M1–M11.
section("M12. preview.js setMDEdit/requestSaveMD routing and the markdown branch mdEditing payload");
{
  const calls = { enter: [], exit: 0, requestSave: [] };
  globalThis.MDPMDEditor = {
    enter(host, opts) { calls.enter.push({ host: host, opts: opts }); return { requestSave() {}, exit() {} }; },
    exit() { calls.exit++; },
    requestSave(requestID) { calls.requestSave.push(requestID); },
    clear() {},
    limits: { editorMaxBytes: 5 * 1024 * 1024 },
  };

  // Minimal mock extensions for preview.js's page setup (no DOM parsing),
  // mirroring editor.test.js B10. marked is a counting stub so the test can
  // prove the mdEditing branch skips marked.parse.
  let markedParseCount = 0;
  const contentEl = new MockElement("div");
  const baseEl = new MockElement("a");
  doc.getElementById = (id) => (id === "content" ? contentEl : id === "doc-base" ? baseEl : null);
  doc.body = new MockElement("body");
  globalThis.window.matchMedia = () => ({ matches: false, addEventListener() {} });
  globalThis.window.addEventListener = () => {};
  globalThis.window.scrollTo = () => {};
  globalThis.window.scrollX = 0;
  globalThis.window.scrollY = 0;
  globalThis.marked = { use() {}, parse: (md) => { markedParseCount++; return "<p>" + String(md) + "</p>"; } };

  const previewSrc = fs.readFileSync(path.join(__dirname, "../Web/preview.js"), "utf8");
  const previewModule = new Module("preview-md", null);
  previewModule._compile(previewSrc, path.join(__dirname, "../Web/preview.js"));
  const MDP = globalThis.window.MDP;
  assert(MDP != null && typeof MDP.setMDEdit === "function",
    "preview.js defines window.MDP.setMDEdit (got: " + (MDP && typeof MDP.setMDEdit) + ")");
  assert(MDP != null && typeof MDP.requestSaveMD === "function",
    "preview.js defines window.MDP.requestSaveMD (got: " + (MDP && typeof MDP.requestSaveMD) + ")");

  const mdSource = "# Routing\n\nbody text\n";

  // (a) Render a Markdown document, then setMDEdit(true) → enter with the
  //     content host and the last payload's documentID + markdown source.
  // The whole flow is driven through drive(): before P1 lands, MDP.setMDEdit
  // and requestSaveMD do not exist yet, so the first call must fail as a
  // counted assertion, not crash the script.
  drive("M12 preview.js routing", () => {
  MDP.render({ kind: "markdown", markdown: mdSource, documentID: "m12-a", resetScroll: true });
  assert(markedParseCount === 1,
    "initial markdown render runs marked.parse once (got " + markedParseCount + ")");
  assert(contentEl._rawInnerHTML === "<p>" + mdSource + "</p>",
    "initial markdown render went through the Markdown branch (content: " +
      JSON.stringify(contentEl._rawInnerHTML) + ")");

  MDP.setMDEdit(true);
  assert(calls.enter.length === 1,
    "setMDEdit(true) calls MDPMDEditor.enter once (got " + calls.enter.length + ")");
  assert(calls.enter.length === 1 && calls.enter[0].host === contentEl,
    "enter targets the content host");
  assert(calls.enter.length === 1 && calls.enter[0].opts.documentID === "m12-a",
    "enter carries the last payload's documentID (got: " + JSON.stringify(calls.enter[0] && calls.enter[0].opts) + ")");
  assert(calls.enter.length === 1 && calls.enter[0].opts.source === mdSource,
    "enter carries the last payload's markdown source (got: " + JSON.stringify(calls.enter[0] && calls.enter[0].opts) + ")");

  // (b) setMDEdit(false) → exit + a Markdown branch re-render of the current
  //     document (mirror of setJSONEdit(false) restoring the tree).
  const exitBefore = calls.exit;
  const parseBefore = markedParseCount;
  MDP.setMDEdit(false);
  assert(calls.exit >= exitBefore + 1,
    "setMDEdit(false) calls MDPMDEditor.exit (exit " + exitBefore + "→" + calls.exit + ")");
  assert(calls.enter.length === 1, "setMDEdit(false) does not call enter");
  assert(markedParseCount === parseBefore + 1,
    "setMDEdit(false) re-renders the Markdown document (parse " + parseBefore + "→" + markedParseCount + ")");
  assert(contentEl._rawInnerHTML === "<p>" + mdSource + "</p>",
    "restored render is the current Markdown document (content: " +
      JSON.stringify(contentEl._rawInnerHTML) + ")");

  // (c) payload.mdEditing === true: the markdown branch enters the editor and
  //     SKIPS marked.parse (no render generation concerns are observable here).
  MDP.setMDEdit(true); // editor live again
  assert(calls.enter.length === 2, "setMDEdit(true) again re-enters the editor");
  const parseBeforeEdit = markedParseCount;
  const contentBeforeEdit = contentEl._rawInnerHTML;
  MDP.render({ kind: "markdown", markdown: mdSource, documentID: "m12-a", mdEditing: true, resetScroll: true });
  assert(calls.enter.length === 3,
    "a markdown render with mdEditing:true enters the editor (got " + calls.enter.length + ")");
  assert(calls.enter.length === 3 && calls.enter[2].opts.documentID === "m12-a" &&
         calls.enter[2].opts.source === mdSource,
    "the mdEditing render enters with the payload's documentID + markdown source (got: " +
      JSON.stringify(calls.enter[2] && calls.enter[2].opts) + ")");
  assert(markedParseCount === parseBeforeEdit,
    "the mdEditing render skips marked.parse (parse " + parseBeforeEdit + "→" + markedParseCount + ")");
  assert(contentEl._rawInnerHTML === contentBeforeEdit,
    "the mdEditing render does not touch the rendered content (content: " +
      JSON.stringify(contentEl._rawInnerHTML) + ")");

  // (d) A markdown render WITHOUT mdEditing tears the live editor down (the
  //     anti-lingering guard, mirror of the Markdown branch's JSON editor
  //     teardown) and renders normally.
  const exitBeforeMd = calls.exit;
  MDP.render({ kind: "markdown", markdown: "# Bye\n", documentID: "m12-a", resetScroll: true });
  assert(calls.exit >= exitBeforeMd + 1,
    "a plain markdown render exits the live MD editor (exit " + exitBeforeMd + "→" + calls.exit + ")");
  assert(contentEl._rawInnerHTML === "<p># Bye\n</p>",
    "the plain markdown render re-renders normally (content: " +
      JSON.stringify(contentEl._rawInnerHTML) + ")");

  // (e) requestSaveMD routes to MDPMDEditor.requestSave with the id.
  MDP.setMDEdit(true); // live editor for the routing to reach
  const saveBefore = calls.requestSave.length;
  MDP.requestSaveMD("md-request-7");
  assert(calls.requestSave.length === saveBefore + 1 &&
         calls.requestSave[calls.requestSave.length - 1] === "md-request-7",
    "requestSaveMD('md-request-7') routes to MDPMDEditor.requestSave with the id (got: " +
      JSON.stringify(calls.requestSave) + ")");

  // (f) setMDEdit(false) for a NON-markdown last payload exits only (no
  //     markdown re-render).
  MDP.render({ kind: "json", json: "{}", documentID: "m12-json", resetScroll: true });
  const parseBeforeJson = markedParseCount;
  const exitBeforeJson = calls.exit;
  MDP.setMDEdit(false);
  assert(calls.exit >= exitBeforeJson + 1,
    "setMDEdit(false) with a JSON last payload still exits the editor (exit " +
      exitBeforeJson + "→" + calls.exit + ")");
  assert(markedParseCount === parseBeforeJson,
    "setMDEdit(false) with a JSON last payload performs no markdown re-render (parse " +
      parseBeforeJson + "→" + markedParseCount + ")");

  // (g) Module absent (older / non-WKWebView hosts): setMDEdit / requestSaveMD
  //     are no-ops that never throw (plan §4.1: "MDPMDEditor 不存在時整體 no-op").
  delete globalThis.MDPMDEditor;
  try {
    MDP.setMDEdit(true);
    MDP.setMDEdit(false);
    MDP.requestSaveMD("md-request-8");
    assert(true, "setMDEdit(true/false) + requestSaveMD are no-ops when the module is absent");
  } catch (e) {
    assert(false, "setMDEdit/requestSaveMD must not throw when the module is absent (got: " + e + ")");
  }
  });

  // Restore the real (or absent) module for any later sections.
  if (realEditor != null) globalThis.MDPMDEditor = realEditor;
  delete globalThis.marked;
}

// ---- Summary -----------------------------------------------------------
console.log("\n" + "=".repeat(50));
console.log("  Passed: " + passed + "  Failed: " + failed);
console.log("=".repeat(50));
process.exit(failed > 0 ? 1 : 0);
