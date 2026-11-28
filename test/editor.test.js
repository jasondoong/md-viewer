// test/editor.test.js — A1: skeleton + public-API lock-in for MDPJSONEditor.
// Run: node test/editor.test.js
//
// Loads Web/json-preview.js (provides MDPJSON.parse / lineColumn) then
// Web/json-editor.js via Module._compile, mirroring tree.test.js's minimal DOM
// mock + manual-rAF pattern. A1 only locks in that MDPJSONEditor exists and
// exposes enter/exit/requestSave/clear and can be driven through them without
// throwing. Deeper DOM behaviour (textarea value, save routing, etc.) is added
// in later steps (A2/B*). B7 is locked in as B7.1 (per-documentID draft
// isolation), B7.2 (32-entry store bound / eviction of the earliest entry),
// B7.3 (document of the B6/B7 plan contradiction), and B7.4 (true LRU
// eviction: re-entering the oldest id protects it; the next LRU id is
// evicted on the overflow). B9 is locked in as the handler-less-host
// section: with `window.webkit` absent, enter + input + requestSave never
// throw and deliver no message.

"use strict";

// ---- Minimal DOM mock ---------------------------------------------------
// (Subset of tree.test.js's mock, sufficient to load and drive the editor's
// public API. Incomplete pieces are filled in later steps.)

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
  // Match DOM semantics: force the class on/off based on the force flag.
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
// DOM (div/button/textarea + text nodes) and for the B8 security controls:
//   - text nodes escape & < > (so markup inside a text node is inert data);
//   - attribute values escape & " >;
//   - raw-text elements (<script>/<style>) serialize their content verbatim;
//   - form-control `value` set through the IDL property is NOT serialized: as
//     in a real browser, a <textarea> assigned via `.value` has no DOM content
//     and its innerHTML/outerHTML show no value.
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
    // Form controls (textarea/button) expose value/disabled as plain props.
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

  // Browser-compatible serialization of this element's content (see the
  // helpers above). Used by the B8 XSS gate to prove the payload never becomes
  // live markup inside the editor's host.
  get innerHTML() { return this._children.map(serializeNode).join(""); }
  // Minimal setter (B10): no DOM parsing — children are cleared and the raw
  // markup is recorded on the element for assertions (preview.js's Markdown
  // branch assigns `content.innerHTML` after running marked).
  set innerHTML(html) {
    for (const c of this._children) c._parent = null;
    this._children = [];
    this._rawInnerHTML = String(html);
  }

  // Minimal querySelectorAll (B10): no selector parsing — returns zero matches
  // so preview.js's Markdown post-processing (addHeadingIDs / highlight) is
  // call-safe without a DOM parser.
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

// ---- Build a mock document ----------------------------------------------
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
const MDPJSON = require("../Web/json-preview.js");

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
// Match a real browser: the bare globals are the same functions as on window
// (json-editor.js resolves rAF via the bare global, as in WKWebView).
globalThis.requestAnimationFrame = globalThis.window.requestAnimationFrame;
globalThis.cancelAnimationFrame = globalThis.window.cancelAnimationFrame;

// Drain all queued rAF callbacks.
function drainFrames(maxIterations) {
  const limit = maxIterations || 200;
  let i = 0;
  while (rafQueue.length > 0 && i < limit) {
    const batch = rafQueue.splice(0, rafQueue.length);
    for (const cb of batch) { if (cb) cb(0); }
    i++;
  }
}

// Load json-editor.js (runs its IIFE, sets globalThis.MDPJSONEditor) with our
// synchronous rAF, mirroring how tree.test.js loads json-tree.js.
const fs = require("fs");
const path = require("path");
const Module = require("module");
const editorSrc = fs.readFileSync(path.join(__dirname, "../Web/json-editor.js"), "utf8");
const editorModule = new Module("json-editor", null);
editorModule._compile(editorSrc, path.join(__dirname, "../Web/json-editor.js"));
const MDPJSONEditor = editorModule.exports;

// ---- Test helpers -------------------------------------------------------
let passed = 0, failed = 0;
function assert(cond, msg) {
  if (cond) { passed++; }
  else { failed++; console.error("  FAIL: " + msg); }
}
function section(name) { console.log("\n" + name); }

// ---- Tests --------------------------------------------------------------

// A1.1 MDPJSONEditor public API surface exists.
section("A1.1 MDPJSONEditor public API surface");
assert(MDPJSONEditor != null, "MDPJSONEditor is exported/defined");
assert(MDPJSONEditor && typeof MDPJSONEditor.enter === "function", "enter is a function");
assert(MDPJSONEditor && typeof MDPJSONEditor.exit === "function", "exit is a function");
assert(MDPJSONEditor && typeof MDPJSONEditor.requestSave === "function", "requestSave is a function");
assert(MDPJSONEditor && typeof MDPJSONEditor.clear === "function", "clear is a function");
assert(MDPJSONEditor && MDPJSONEditor.limits && MDPJSONEditor.limits.editorMaxBytes === 5 * 1024 * 1024,
  "limits.editorMaxBytes is 5 MiB");

// A1.2 Guard: enter(null) is a no-op returning null (no host, no doc needed).
section("A1.2 enter(null) guard");
assert(MDPJSONEditor.enter(null, { documentID: "x", source: "{}" }) === null,
  "enter(null, …) returns null");

// A1.3 Driving the full public API lifecycle does not throw.
section("A1.3 enter / requestSave / exit / clear lifecycle");
{
  const host = new MockElement("div");
  const ctrl = MDPJSONEditor.enter(host, { documentID: "d1", source: '{"a":1}' });
  assert(ctrl != null, "enter returns a controller");
  assert(typeof ctrl.requestSave === "function", "controller.requestSave is a function");
  assert(typeof ctrl.exit === "function", "controller.exit is a function");

  // requestSave on the live editor must run without throwing.
  MDPJSONEditor.requestSave();
  assert(true, "MDPJSONEditor.requestSave() did not throw");

  // exit tears down the live editor.
  MDPJSONEditor.exit();
  assert(true, "MDPJSONEditor.exit() did not throw");

  // clear is callable on the identity without throwing.
  MDPJSONEditor.clear("d1");
  assert(true, "MDPJSONEditor.clear(documentID) did not throw");
}

// A1.4 No-op guards when there is no live editor.
section("A1.4 requestSave/exit no-ops without a live editor");
{
  MDPJSONEditor.requestSave(); // no active editor → no throw
  MDPJSONEditor.exit();        // no active editor → no throw
  MDPJSONEditor.clear("never"); // unknown id → no throw
  assert(true, "no-op calls with no live editor did not throw");
}

// A2. enter(host, {documentID, source}) returns a controller and injects the
// editor DOM (.json-editor-textarea and .json-editor-save) under host.
section("A2. enter injects .json-editor-textarea and .json-editor-save");
{
  const host = new MockElement("div");
  const ctrl = MDPJSONEditor.enter(host, { documentID: "d2", source: '{"b":2}' });
  assert(ctrl != null, "enter returns a controller");
  assert(typeof ctrl.requestSave === "function", "controller exposes requestSave");
  assert(typeof ctrl.exit === "function", "controller exposes exit");
  const ta = host.querySelector(".json-editor-textarea");
  assert(ta != null, "host contains .json-editor-textarea");
  const save = host.querySelector(".json-editor-save");
  assert(save != null, "host contains .json-editor-save");
}

// B1. enter seeds the textarea with `source` verbatim and provides Save/Cancel.
section("B1. enter seeds textarea value with source and provides save/cancel buttons");
{
  const host = new MockElement("div");
  const ctrl = MDPJSONEditor.enter(host, { documentID: "d1", source: '{"a":1}' });
  assert(ctrl != null, "enter returns a controller");

  const ta = host.querySelector(".json-editor-textarea");
  assert(ta != null, "host contains .json-editor-textarea");
  assert(ta != null && ta.value === '{"a":1}',
    "textarea value equals the source verbatim (got: " + JSON.stringify(ta && ta.value) + ")");

  const save = host.querySelector(".json-editor-save");
  assert(save != null, "host contains .json-editor-save button");
  const cancel = host.querySelector(".json-editor-cancel");
  assert(cancel != null, "host contains .json-editor-cancel button");

  MDPJSONEditor.exit();
}

// B2. Typing updates dirty/valid and posts {kind:"state"} to the native
// `jsonEditor` handler. The report is throttled to one per animation frame, so
// the message arrives only after rAF is drained (mocked window.webkit handler).
section("B2. input updates dirty/valid and posts state via webkit jsonEditor handler after rAF drain");
{
  const messages = [];
  globalThis.window.webkit = {
    messageHandlers: {
      jsonEditor: { postMessage: (msg) => { messages.push(msg); } },
    },
  };

  const host = new MockElement("div");
  const ctrl = MDPJSONEditor.enter(host, { documentID: "b2", source: '{"a":1}' });
  assert(ctrl != null, "enter returns a controller");
  const ta = host.querySelector(".json-editor-textarea");
  assert(ta != null, "host contains .json-editor-textarea");

  // enter reports its initial state synchronously: valid, not dirty.
  let last = messages.length ? messages[messages.length - 1] : null;
  assert(last != null && last.kind === "state" && last.valid === true && last.dirty === false,
    "enter posts initial state {kind:state, dirty:false, valid:true} (got: " + JSON.stringify(last) + ")");
  const afterEnter = messages.length;

  // Make a valid change and fire `input`.
  ta.value = '{"a":2}';
  ta.dispatchEvent("input");

  // Throttled to rAF: the input handler itself must not post synchronously.
  assert(messages.length === afterEnter,
    "input alone posts nothing (report is throttled to an animation frame)");

  drainFrames();

  last = messages.length ? messages[messages.length - 1] : null;
  assert(last != null && last.kind === "state",
    "after draining rAF, a state message was posted (got: " + JSON.stringify(last) + ")");
  assert(last != null && last.dirty === true,
    "state.dirty is true after a change (got: " + JSON.stringify(last && last.dirty) + ")");
  assert(last != null && last.valid === true,
    "state.valid is true for valid JSON (got: " + JSON.stringify(last && last.valid) + ")");
  assert(last != null && last.documentID === "b2",
    "state carries the editor's documentID (got: " + JSON.stringify(last && last.documentID) + ")");
  assert(last != null && last.length === ta.value.length,
    "state.length matches the textarea value (got: " + JSON.stringify(last && last.length) + ")");

  // Reverting to the source flips dirty back to false.
  ta.value = '{"a":1}';
  ta.dispatchEvent("input");
  drainFrames();
  last = messages.length ? messages[messages.length - 1] : null;
  assert(last != null && last.kind === "state" && last.dirty === false && last.valid === true,
    "dirty flips back to false when the value returns to the source (got: " + JSON.stringify(last) + ")");

  MDPJSONEditor.exit();
  delete globalThis.window.webkit;
}

// B3. Invalid JSON: the rAF-throttled state report is valid:false with a
// nonempty error, the Save button is disabled, and the status element carries
// the invalid style class.
section("B3. invalid input '{bad' → state valid:false + nonempty error, save disabled, status invalid class after rAF drain");
{
  const messages = [];
  globalThis.window.webkit = {
    messageHandlers: {
      jsonEditor: { postMessage: (msg) => { messages.push(msg); } },
    },
  };

  const host = new MockElement("div");
  const ctrl = MDPJSONEditor.enter(host, { documentID: "b3", source: '{"a":1}' });
  assert(ctrl != null, "enter returns a controller");
  const ta = host.querySelector(".json-editor-textarea");
  assert(ta != null, "host contains .json-editor-textarea");
  const save = host.querySelector(".json-editor-save");
  assert(save != null, "host contains .json-editor-save");
  const status = host.querySelector(".json-editor-status");
  assert(status != null, "host contains .json-editor-status");
  const afterEnter = messages.length;

  // Type an invalid fragment and fire `input`; the report arrives after rAF drain.
  ta.value = "{bad";
  ta.dispatchEvent("input");
  assert(messages.length === afterEnter,
    "input alone posts nothing (report is throttled to an animation frame)");
  drainFrames();

  const last = messages.length ? messages[messages.length - 1] : null;
  assert(last != null && last.kind === "state",
    "after draining rAF, a state message was posted (got: " + JSON.stringify(last) + ")");
  assert(last != null && last.documentID === "b3",
    "state carries the editor's documentID (got: " + JSON.stringify(last && last.documentID) + ")");
  assert(last != null && last.valid === false,
    "state.valid is false for invalid JSON (got: " + JSON.stringify(last && last.valid) + ")");
  assert(last != null && typeof last.error === "string" && last.error.length > 0,
    "state.error is a nonempty string for invalid JSON (got: " + JSON.stringify(last && last.error) + ")");
  assert(save.disabled === true,
    ".json-editor-save.disabled is true while the JSON is invalid (got: " + save.disabled + ")");
  assert(status.classList.contains("json-editor-status-invalid"),
    ".json-editor-status carries the invalid style class (classes: " +
      JSON.stringify([...status.classList._set]) + ")");

  MDPJSONEditor.exit();
  delete globalThis.window.webkit;
}

// B4. requestSave reports to native synchronously (no rAF involved): for valid
// JSON it posts {kind:"save", ok:true, text:<full current text>}; for invalid
// JSON it posts {kind:"save", ok:false, error:<nonempty>} and must NOT carry any
// `text` property (native must never be handed invalid text to write).
section("B4. requestSave: valid → save ok:true + full text; invalid → save ok:false + error, no text");
{
  const messages = [];
  globalThis.window.webkit = {
    messageHandlers: {
      jsonEditor: { postMessage: (msg) => { messages.push(msg); } },
    },
  };

  const host = new MockElement("div");
  const ctrl = MDPJSONEditor.enter(host, { documentID: "b4", source: '{"a":1}' });
  assert(ctrl != null, "enter returns a controller");
  const ta = host.querySelector(".json-editor-textarea");
  assert(ta != null, "host contains .json-editor-textarea");

  // (a) Valid: make a change, let the throttled state report flush, then save.
  ta.value = '{"a":2,"b":[1,2,3]}';
  ta.dispatchEvent("input");
  drainFrames();

  host.querySelector(".json-editor-save").click();
  assert(messages.at(-1).kind === "saveRequest" && messages.at(-1).documentID === "b4",
    "toolbar asks native to issue a save request for the active document");
  const beforeSave = messages.length;
  MDPJSONEditor.requestSave("request-123");
  const save = messages.length > beforeSave ? messages[messages.length - 1] : null;
  assert(save != null && save.kind === "save",
    "valid requestSave posts a save message (got: " + JSON.stringify(save) + ")");
  assert(save != null && save.ok === true,
    "valid save has ok:true (got: " + JSON.stringify(save && save.ok) + ")");
  assert(save != null && save.text === ta.value,
    "valid save carries the full current text, not the source (got: " + JSON.stringify(save && save.text) + ")");
  assert(save != null && save.documentID === "b4",
    "save carries the editor's documentID (got: " + JSON.stringify(save && save.documentID) + ")");
  assert(save != null && save.requestID === "request-123", "save echoes request identity");

  // (b) Invalid: save reports the error and must not include any text.
  ta.value = "{bad";
  const beforeBad = messages.length;
  MDPJSONEditor.requestSave();
  const bad = messages.length > beforeBad ? messages[messages.length - 1] : null;
  assert(bad != null && bad.kind === "save",
    "invalid requestSave posts a save message (got: " + JSON.stringify(bad) + ")");
  assert(bad != null && bad.ok === false,
    "invalid save has ok:false (got: " + JSON.stringify(bad && bad.ok) + ")");
  assert(bad != null && typeof bad.error === "string" && bad.error.length > 0,
    "invalid save carries a nonempty error (got: " + JSON.stringify(bad && bad.error) + ")");
  assert(bad != null && !("text" in bad),
    "invalid save must not carry a text property (got: " + JSON.stringify(bad) + ")");

  MDPJSONEditor.exit();
  delete globalThis.window.webkit;
}

// B5. requestSave with no active editor is a no-op: it must not post anything
// to the native `jsonEditor` handler (guard on `!active`). A stale menu command
// or a host calling requestSave before/without entering edit mode must be inert.
section("B5. requestSave with no active editor posts no messages");
{
  const messages = [];
  globalThis.window.webkit = {
    messageHandlers: {
      jsonEditor: { postMessage: (msg) => { messages.push(msg); } },
    },
  };

  // Ensure no editor is live (defensive; prior sections exit theirs).
  MDPJSONEditor.exit();

  MDPJSONEditor.requestSave();
  drainFrames(); // also rule out any delayed post

  assert(messages.length === 0,
    "requestSave() with no active editor posts nothing (got " + messages.length +
      " message(s): " + JSON.stringify(messages) + ")");

  delete globalThis.window.webkit;
}

// B6. exit tears down the editor AND drops the stored in-progress text for the
// identity; re-entering with the same documentID and source must start from
// `source` again (no stale dirty draft surviving the exit). Without the store
// clear, re-entry would resurrect the edited text.
section("B6. exit clears the store; re-enter with same ID+source starts from source again");
{
  const messages = [];
  globalThis.window.webkit = {
    messageHandlers: {
      jsonEditor: { postMessage: (msg) => { messages.push(msg); } },
    },
  };

  const source1 = '{"a":1}';
  const host = new MockElement("div");

  // First entry: seeded from source; make a dirty change.
  const ctrl1 = MDPJSONEditor.enter(host, { documentID: "d1", source: source1 });
  assert(ctrl1 != null, "first enter returns a controller");
  const ta1 = host.querySelector(".json-editor-textarea");
  assert(ta1 != null, "host contains .json-editor-textarea after first enter");
  assert(ta1 != null && ta1.value === source1,
    "initial textarea value equals the source (got: " + JSON.stringify(ta1 && ta1.value) + ")");

  ta1.value = '{"a":2,"b":[1,2,3]}';
  ta1.dispatchEvent("input");
  drainFrames();
  let last = messages.length ? messages[messages.length - 1] : null;
  assert(last != null && last.kind === "state" && last.dirty === true,
    "editor reports dirty after the change (got: " + JSON.stringify(last) + ")");

  // exit: tear down the editor and drop the stored draft for d1.
  MDPJSONEditor.exit();
  assert(host.querySelector(".json-editor-textarea") == null,
    "editor DOM is removed from the host after exit");

  // Re-enter with the SAME identity and source: the store entry was cleared, so
  // the textarea must come back seeded from the source, not the old draft.
  const ctrl2 = MDPJSONEditor.enter(host, { documentID: "d1", source: source1 });
  assert(ctrl2 != null, "second enter returns a controller");
  const ta2 = host.querySelector(".json-editor-textarea");
  assert(ta2 != null, "host contains .json-editor-textarea after re-enter");
  assert(ta2 != null && ta2.value === source1,
    "re-enter seeds the textarea from the source again (store cleared, no stale draft) (got: " +
      JSON.stringify(ta2 && ta2.value) + ")");

  last = messages.length ? messages[messages.length - 1] : null;
  assert(last != null && last.kind === "state" && last.dirty === false && last.valid === true,
    "re-enter reports a fresh state {dirty:false, valid:true} (got: " + JSON.stringify(last) + ")");

  MDPJSONEditor.exit();
  delete globalThis.window.webkit;
}

// B7.1 documentID isolation, tested through a lifecycle the code supports
// WITHOUT an explicit exit: switching identities mid-session (the accidental
// re-render / folder-watch refresh case documented in the json-editor.js
// header). enter() for a different identity tears down the live editor but
// must not touch the other identity's stored draft, and re-entering each id
// restores its own draft.
//
// NOTE: exit() is deliberately NOT used between the switches. An explicit exit
// discards the stored draft by design (plan B6, locked in above and in the
// exit() implementation); see B7.3 for the resulting plan contradiction.
//
// Also note: the draft text is committed to the store by the rAF-throttled
// refresh, and entering a different identity cancels any pending frame, so
// each input must be drained before the next identity switch (matches real
// browser behaviour, where a cancelled frame never runs). The documentIDs are
// section-unique: the store is module-global, and earlier sections (e.g. A2)
// leave entries behind when they enter without exiting.
section("B7.1 documentID isolation: drafts survive an identity switch within an edit session (no exit)");
{
  const idA = "b71-1";
  const idB = "b71-2";
  const sourceA = '{"a":1}';
  const sourceB = '{"b":1}';
  const draftA = '{"a":2,"draft":true}';
  const draftB = '{"b":2,"draft":true}';
  const host = new MockElement("div");

  // Enter A, make a dirty change, let it commit to the store.
  const c1 = MDPJSONEditor.enter(host, { documentID: idA, source: sourceA });
  assert(c1 != null, "enter A returns a controller");
  let ta = host.querySelector(".json-editor-textarea");
  assert(ta != null && ta.value === sourceA,
    "A seeded from sourceA (got: " + JSON.stringify(ta && ta.value) + ")");
  ta.value = draftA;
  ta.dispatchEvent("input");
  drainFrames();

  // Switch identity to B WITHOUT exit: A's live editor is torn down by the
  // new enter, but A's stored draft must not be touched by B's edit.
  const c2 = MDPJSONEditor.enter(host, { documentID: idB, source: sourceB });
  assert(c2 != null, "enter B returns a controller");
  ta = host.querySelector(".json-editor-textarea");
  assert(ta != null && ta.value === sourceB,
    "B seeded from sourceB, not A's draft (got: " + JSON.stringify(ta && ta.value) + ")");
  ta.value = draftB;
  ta.dispatchEvent("input");
  drainFrames();

  // Back to A: its own draft must come back, not B's draft or the source.
  const c3 = MDPJSONEditor.enter(host, { documentID: idA, source: sourceA });
  assert(c3 != null, "re-enter A returns a controller");
  ta = host.querySelector(".json-editor-textarea");
  assert(ta != null && ta.value === draftA,
    "re-enter A restores its own draft (isolation + persistence) (got: " +
      JSON.stringify(ta && ta.value) + ")");

  // And B's draft is still intact for B.
  const c4 = MDPJSONEditor.enter(host, { documentID: idB, source: sourceB });
  assert(c4 != null, "re-enter B returns a controller");
  ta = host.querySelector(".json-editor-textarea");
  assert(ta != null && ta.value === draftB,
    "re-enter B restores its own draft (got: " + JSON.stringify(ta && ta.value) + ")");

  MDPJSONEditor.exit();
}

// B7.2 store bound: creating MAX_STORE(32)+1 distinct identities evicts the
// earliest entry (plan B7 red text: 「連續建立 > MAX_STORE(32) 個 id 後最早的被逐出」).
// Observed black-box through the public API only: MAX_STORE is module-private
// (33 = 32 + 1, per Web/json-editor.js). The evicted id re-seeds from its
// source on re-entry while the next-oldest id still carries its draft, proving
// eviction removed exactly the oldest entry.
//
// Observation order matters: re-entering the evicted id inserts a fresh entry
// and immediately evicts the next-oldest one, so assert lru-2 (retained) first,
// then lru-1 (evicted).
section("B7.2 store bound: after 33 distinct ids (MAX_STORE=32) the earliest entry is evicted");
{
  const COUNT = 33; // MAX_STORE (32) + 1, per Web/json-editor.js
  const host = new MockElement("div");

  for (let i = 1; i <= COUNT; i++) {
    const id = "lru-" + i;
    const source = '{"n":' + i + "}";
    const draft = '{"n":' + i + ',"draft":true}';
    const ctrl = MDPJSONEditor.enter(host, { documentID: id, source: source });
    assert(ctrl != null, "enter " + id + " returns a controller");
    const ta = host.querySelector(".json-editor-textarea");
    assert(ta != null, "enter " + id + " injects a textarea");
    if (ta != null) {
      ta.value = draft;
      ta.dispatchEvent("input");
      // Commit the draft to the store before the next identity switch (the
      // switch cancels any pending refresh frame).
      drainFrames();
    }
  }

  // Next-oldest entry (lru-2) must still be retained: re-entering it restores
  // its draft (no store entry is created, so this observation evicts nothing).
  MDPJSONEditor.enter(host, { documentID: "lru-2", source: '{"n":2}' });
  let ta = host.querySelector(".json-editor-textarea");
  assert(ta != null && ta.value === '{"n":2,"draft":true}',
    "next-oldest id (lru-2) is still retained with its draft (got: " +
      JSON.stringify(ta && ta.value) + ")");

  // Earliest id (lru-1) must have been evicted when the 33rd entry was
  // inserted: re-entering it seeds from the source, not the stored draft.
  const source1 = '{"n":1}';
  MDPJSONEditor.enter(host, { documentID: "lru-1", source: source1 });
  ta = host.querySelector(".json-editor-textarea");
  assert(ta != null && ta.value === source1,
    "earliest id (lru-1) was evicted: re-enter seeds from source, not draft (got: " +
      JSON.stringify(ta && ta.value) + ")");

  MDPJSONEditor.exit();
}

// B7.3 PLAN CONTRADICTION, locked in as documentation (not as a requirement):
// Plan section B7's red scenario is 「enter(d1) 改 A、exit；enter(d2) 改 B；再
// enter(d1) 應保留 A（隔離）」. The explicit exit between d1's edit and d1's
// re-entry deletes d1's stored draft by design — that is exactly plan section
// B6's requirement (「exit 回收編輯器並清 store；重新 enter 以 source 起算
// （不留舊稿）」), implemented in MDPJSONEditor.exit() (store.delete for the
// active documentID) and locked in by the B6 section above.
//
// B7's 「應保留 A」 therefore cannot hold under B6: satisfying it would
// require exit() to KEEP the stored draft, which would fail B6's committed
// assertion ("re-enter seeds the textarea from the source again (store
// cleared, no stale draft)") and change product behaviour — Cancel / exit
// ("Cancel editing and discard changes") and the post-save flow would silently
// resurrect unsaved text on the next edit. No code change can make both green.
//
// This section executes the plan's exact scenario and locks in the
// B6-compatible actual outcome: the re-entered d1 starts from its source, not
// from the draft the explicit exit discarded. If the product later decides
// drafts must survive an explicit exit, this section must be rewritten together
// with B6 and the exit() implementation — a product decision, not a B7-local
// change.
section("B7.3 plan B7 exact scenario: explicit exit discards the draft (B6 semantics); 'retain A' is unsatisfiable under B6");
{
  const idD1 = "b73-1";
  const idD2 = "b73-2";
  const source1 = '{"a":1}';
  const draftA = '{"a":2,"draft":true}';
  const source2 = '{"b":1}';
  const draftB = '{"b":2,"draft":true}';
  const host = new MockElement("div");

  MDPJSONEditor.enter(host, { documentID: idD1, source: source1 });
  let ta = host.querySelector(".json-editor-textarea");
  ta.value = draftA;
  ta.dispatchEvent("input");
  drainFrames();

  MDPJSONEditor.exit(); // B6: this deletes idD1's stored draft

  MDPJSONEditor.enter(host, { documentID: idD2, source: source2 });
  ta = host.querySelector(".json-editor-textarea");
  ta.value = draftB;
  ta.dispatchEvent("input");
  drainFrames();

  // Plan B7 expects draftA here; B6 and the implementation yield source1.
  MDPJSONEditor.enter(host, { documentID: idD1, source: source1 });
  ta = host.querySelector(".json-editor-textarea");
  assert(ta != null && ta.value === source1,
    "B7-exact-scenario actual behavior: re-enter the first id after an explicit exit starts " +
      "from source (B6 semantics); plan B7's expected draftA is unsatisfiable without " +
      "weakening B6 / changing exit() behavior (got: " + JSON.stringify(ta && ta.value) + ")");

  MDPJSONEditor.exit();
}

// B7.4 True LRU eviction (plan B7: 「store 依 documentID 分離 + LRU 上限」).
// Fill the store with 32 distinct ids (each with a committed draft), access the
// OLDEST id (re-enter it: its draft comes back and, under LRU, this makes it
// the most-recently-used entry), then insert a 33rd id. The overflow must evict
// the NEXT least-recently-used id (the second oldest), while the accessed
// id's draft is retained. A plain FIFO bound (evicting the first-inserted key)
// would evict the accessed oldest id instead, which this section rejects.
//
// Filling uses fresh ids (b74-*) so that entries left behind by earlier
// sections are evicted first while filling and the store ends holding exactly
// the 32 filled ids in insertion order. Each draft is committed via
// drainFrames() before the next identity switch, because the switch cancels
// the pending refresh frame. Observation order matters: re-entering the
// evicted id inserts a fresh entry (evicting the next LRU id), so assert the
// retained accessed draft first, then the evicted id.
section("B7.4 LRU eviction: accessing the oldest id protects it; the next least-recently-used id is evicted on overflow");
{
  const host = new MockElement("div");
  const FILL = 32; // MAX_STORE, per Web/json-editor.js
  const idOf = (i) => "b74-" + i;
  const sourceOf = (i) => '{"n":' + i + "}";
  const draftOf = (i) => '{"n":' + i + ',"draft":true}';

  // Fill the store with 32 distinct ids, each with a committed draft.
  for (let i = 1; i <= FILL; i++) {
    MDPJSONEditor.enter(host, { documentID: idOf(i), source: sourceOf(i) });
    const ta = host.querySelector(".json-editor-textarea");
    assert(ta != null, "enter " + idOf(i) + " injects a textarea");
    if (ta != null) {
      ta.value = draftOf(i);
      ta.dispatchEvent("input");
      // Commit the draft to the store before the next identity switch.
      drainFrames();
    }
  }

  // Access the oldest id (b74-1): its draft comes back, and under LRU this
  // access moves it to the most-recently-used end.
  MDPJSONEditor.enter(host, { documentID: idOf(1), source: sourceOf(1) });
  let ta = host.querySelector(".json-editor-textarea");
  assert(ta != null && ta.value === draftOf(1),
    "accessing the oldest id (b74-1) restores its draft (got: " +
      JSON.stringify(ta && ta.value) + ")");

  // Insert one more id: the store overflows (33 > 32) and must evict the
  // least-recently-used entry — b74-2, the next oldest — not b74-1.
  MDPJSONEditor.enter(host, { documentID: idOf(33), source: sourceOf(33) });
  ta = host.querySelector(".json-editor-textarea");
  assert(ta != null && ta.value === sourceOf(33),
    "b74-33 (new id) is seeded from its source (got: " +
      JSON.stringify(ta && ta.value) + ")");

  // The accessed draft must have survived the overflow eviction.
  MDPJSONEditor.enter(host, { documentID: idOf(1), source: sourceOf(1) });
  ta = host.querySelector(".json-editor-textarea");
  assert(ta != null && ta.value === draftOf(1),
    "accessed draft (b74-1) is retained after the overflow eviction (got: " +
      JSON.stringify(ta && ta.value) + ")");

  // The next least-recently-used id (b74-2) must have been evicted: re-entering
  // it seeds from source, not the stored draft.
  MDPJSONEditor.enter(host, { documentID: idOf(2), source: sourceOf(2) });
  ta = host.querySelector(".json-editor-textarea");
  assert(ta != null && ta.value === sourceOf(2),
    "next least-recently-used id (b74-2) was evicted: re-enter seeds from source, " +
      "not draft (got: " + JSON.stringify(ta && ta.value) + ")");

  MDPJSONEditor.exit();
}

// B8. SECURITY GATE (plan B8, XSS — do not weaken): a JSON string containing
// <script> markup must remain inert plain textarea text. After enter with the
// XSS payload as source:
//   1. the textarea holds the payload verbatim as its `value` (data, never
//      DOM content: a .value-set textarea serializes without it, as in a real
//      browser);
//   2. no SCRIPT element exists anywhere in the host subtree — the editor
//      builds only createElement/textNode DOM, never parsing the payload
//      through marked / innerHTML;
//   3. host.innerHTML carries no raw <script> markup and no part of the
//      payload: this is the plan's "escaped text or equivalent" — in a real
//      DOM the payload would appear escaped (&lt;script&gt;) only if present
//      as a text node, and raw only if a live script element existed;
//      neither occurs, so the payload is inert wherever it appears;
//   4. the payload never executes: window.__HACK stays undefined;
//   5. the status element contains exactly one text node created through
//      doc.createTextNode (no element children, no parsed markup), so status
//      messages are data, never HTML.
// The controls first prove the serializer is not vacuous: a real SCRIPT
// element serializes as raw <script>…</script>, while the same payload as a
// text node serializes escaped and creates no elements. These are the same
// invariants a real browser DOM exposes, so the section is browser-compatible.
section("B8. XSS: <script> in a JSON string stays inert textarea text; status is a text node; no execution");
{
  const payload = '{"x":"<script>window.__HACK=1</script>"}';

  // Control 1: a real SCRIPT element serializes with raw <script> markup
  // (raw-text element, exactly as in a real browser), so the innerHTML
  // assertions below can detect live markup injection.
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
    "control: payload as a text node serializes escaped as &lt;script&gt; (got: " + scratch.innerHTML + ")");
  assert(scratch.innerHTML.indexOf("<script>") === -1,
    "control: escaped text-node payload contains no raw <script> markup (got: " + scratch.innerHTML + ")");
  assert(scratch.children.length === 0,
    "control: text-node payload creates no elements");

  // Canary precondition: nothing has executed before enter.
  assert(globalThis.window.__HACK === undefined,
    "precondition: window.__HACK is undefined before enter");

  const host = new MockElement("div");
  const createdTextNodes = [];
  const origCreateTextNode = doc.createTextNode.bind(doc);
  doc.createTextNode = (t) => {
    const n = origCreateTextNode(t);
    createdTextNodes.push(n);
    return n;
  };

  try {
    const ctrl = MDPJSONEditor.enter(host, { documentID: "b8", source: payload });
    assert(ctrl != null, "enter returns a controller");

    // 1) The payload stays inert plain textarea text, verbatim; the textarea
    //    carries no DOM content of its own.
    const ta = host.querySelector(".json-editor-textarea");
    assert(ta != null, "host contains .json-editor-textarea");
    assert(ta != null && ta.value === payload,
      "textarea value equals the payload source verbatim (plain text) (got: " +
        JSON.stringify(ta && ta.value) + ")");
    assert(ta != null && ta.innerHTML === "",
      "textarea has no DOM content: the payload lives only in its value property (got: " +
        JSON.stringify(ta && ta.innerHTML) + ")");

    // 2) No SCRIPT element anywhere in the host subtree.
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

    // 3) host.innerHTML: no raw <script> markup, and no part of the payload —
    //    the payload never becomes DOM markup (escaped or otherwise).
    assert(typeof host.innerHTML === "string" && host.innerHTML.length > 0,
      "host.innerHTML serializes the editor DOM (got: " + JSON.stringify(host.innerHTML) + ")");
    assert(host.innerHTML.indexOf("<script>") === -1,
      "host.innerHTML contains no raw <script> markup (got: " + host.innerHTML + ")");
    assert(host.innerHTML.indexOf("window.__HACK") === -1,
      "host.innerHTML contains no part of the payload (got: " + host.innerHTML + ")");

    // 4) No execution, even after the rAF-throttled state report has run.
    drainFrames();
    assert(globalThis.window.__HACK === undefined,
      "window.__HACK is undefined after enter (+rAF drain): the payload did not execute");

    // 5) Status uses a safe text node: no element children, exactly one text
    //    node, created through doc.createTextNode, holding the plain message.
    const status = host.querySelector(".json-editor-status");
    assert(status != null, "host contains .json-editor-status");
    assert(status != null && status.children.length === 0,
      "status has no element children (markup in a status message can never create elements) (got " +
        (status ? status.children.length : "n/a") + " element(s))");
    assert(status != null && status._children.length === 1 && status._children[0].nodeType === 3,
      "status holds exactly one text node (got " + (status ? status._children.length : "n/a") + " child node(s))");
    const statusText = status != null ? status.textContent : "";
    assert(statusText === "Valid JSON",
      "status text is the plain validity message (got: " + JSON.stringify(statusText) + ")");
    assert(status != null && createdTextNodes.some(n => status._children.includes(n)),
      "the status text node was created through doc.createTextNode (not innerHTML)");
  } finally {
    doc.createTextNode = origCreateTextNode;
  }

  MDPJSONEditor.exit();
  assert(globalThis.window.__HACK === undefined,
    "window.__HACK is still undefined after exit");
}

// B9. Handler-less host (Windows host): with `window.webkit` absent at all,
// `enter` + input + `requestSave` must run to completion without throwing and
// must not deliver any message to native. This locks in that loading
// json-editor.js on a host that never wires the `jsonEditor` WebKit handler is
// a safe no-op with respect to native messaging: `postNative` checks for the
// handler first (short-circuiting) instead of touching
// `window.webkit.messageHandlers` on undefined.
//
// It also locks in the ACTUAL behavior the json-editor.js header now states
// (B9 aligned the header comment; no behavior change): if such a host still
// routes to the editor via preview.js's `setJSONEdit`, enter still builds the
// editor DOM and edits work locally — only the native reports (state/save)
// are silently dropped.
section("B9. no window.webkit (handler-less host): enter + input + requestSave never throw and post nothing");
{
  // Precondition: the host never wires the WebKit bridge. Defensively remove
  // any handler a prior section may have left behind.
  delete globalThis.window.webkit;
  assert(globalThis.window.webkit === undefined,
    "precondition: window.webkit is absent (handler-less host)");

  // Watch for an accidental delivery fallback: if postNative regressed to a
  // raw `window.postMessage` (or similar) instead of the guarded handler
  // lookup, this spy would record the delivery.
  const posts = [];
  const realPostMessage = globalThis.window.postMessage;
  globalThis.window.postMessage = (msg) => { posts.push(msg); };

  const host = new MockElement("div");
  const source = '{"a":1}';
  try {
    // enter: must not throw even though its initial refresh() calls postNative.
    const ctrl = MDPJSONEditor.enter(host, { documentID: "b9", source: source });
    assert(ctrl != null, "enter returns a controller without window.webkit");
    const ta = host.querySelector(".json-editor-textarea");
    assert(ta != null && ta.value === source,
      "enter still injects the editor and seeds the textarea (the DOM needs no handler) (got: " +
        JSON.stringify(ta && ta.value) + ")");

    // input: the rAF-throttled state report runs through the guarded postNative.
    ta.value = '{"a":2}';
    ta.dispatchEvent("input");
    drainFrames();

    // requestSave: the save report runs through the guarded postNative.
    MDPJSONEditor.requestSave();
    assert(true, "enter + input + requestSave did not throw without window.webkit");
  } catch (e) {
    assert(false, "enter + input + requestSave must not throw without window.webkit (got: " + e + ")");
  }

  assert(globalThis.window.webkit === undefined,
    "window.webkit is still absent: the editor never (re)creates the bridge");
  assert(posts.length === 0,
    "no message was delivered through any fallback channel (got: " + JSON.stringify(posts) + ")");

  MDPJSONEditor.exit();
  globalThis.window.postMessage = realPostMessage;
}

// B10. preview.js routing: `setJSONEdit(true)` → MDPJSONEditor.enter with the
// content host and the last rendered payload's documentID + json source;
// `setJSONEdit(false)` → MDPJSONEditor.exit() plus renderJSON(..., editMode
// false) which re-mounts the tree for the current JSON document; rendering a
// Markdown document → MDPJSONEditor.exit() so a live editor cannot linger
// under non-JSON content.
//
// This is a ROUTING test: Web/preview.js is loaded for real (Module._compile,
// as for json-editor.js) but the JSON editor/tree modules it routes to are
// STUBS that record calls — real editor DOM behaviour is covered by A1–B9
// above and by tree.test.js. The mock is extended minimally (getElementById +
// body on document, matchMedia/addEventListener/scroll on window, an innerHTML
// setter + querySelectorAll on elements); no DOM parser is implemented. MDPJSON
// is the real json-preview.js module (already loaded above), so the JSON branch
// parses for real before routing to the stub tree.
section("B10. preview.js setJSONEdit routing: true→enter, false→exit+tree restore, markdown→exit");
{
  // Stub the modules preview.js routes to; record every call.
  const calls = { enter: [], exit: 0, mount: [], clearActive: 0 };
  const prevEditorGlobal = globalThis.MDPJSONEditor; // real editor (json-editor.js)
  const prevTreeGlobal = globalThis.MDPJSONTree; // undefined here (tree not loaded)
  globalThis.MDPJSONEditor = {
    enter(host, opts) { calls.enter.push({ host: host, opts: opts }); return {}; },
    exit() { calls.exit++; },
    requestSave() {},
    clear() {},
  };
  globalThis.MDPJSONTree = {
    clearActive() { calls.clearActive++; },
    mount(host, node, opts) {
      calls.mount.push({ host: host, node: node, opts: opts });
      return { complete: true }; // avoid the size-limit fallback path
    },
    expandAll() {},
    collapseAll() {},
  };

  // Minimal mock extensions for preview.js's page setup (no DOM parsing).
  const contentEl = new MockElement("div");
  const baseEl = new MockElement("a");
  doc.getElementById = (id) => (id === "content" ? contentEl : id === "doc-base" ? baseEl : null);
  doc.body = new MockElement("body");
  globalThis.window.matchMedia = () => ({ matches: false, addEventListener() {} });
  globalThis.window.addEventListener = () => {};
  globalThis.window.scrollTo = () => {};
  globalThis.window.scrollX = 0;
  globalThis.window.scrollY = 0;
  // Stub marked: preview.js only needs .use() at load and .parse() per Markdown render.
  globalThis.marked = { use() {}, parse: (md) => "<p>" + String(md) + "</p>" };

  // Load preview.js for real (its IIFE installs window.MDP).
  const previewSrc = fs.readFileSync(path.join(__dirname, "../Web/preview.js"), "utf8");
  const previewModule = new Module("preview", null);
  previewModule._compile(previewSrc, path.join(__dirname, "../Web/preview.js"));
  const MDP = globalThis.window.MDP;
  assert(MDP != null && typeof MDP.setJSONEdit === "function",
    "preview.js defines window.MDP.setJSONEdit");

  const jsonSource = '{"a":1}';

  // (a) Render a JSON document, then setJSONEdit(true) → MDPJSONEditor.enter
  // with the content host and the last payload's documentID + json source.
  MDP.render({ kind: "json", json: jsonSource, documentID: "b10-a", resetScroll: true });
  assert(calls.mount.length === 1,
    "initial JSON render mounts the tree once (got " + calls.mount.length + ")");
  assert(calls.mount[0].host === contentEl, "tree mounts into the content host");
  assert(calls.mount[0].opts.documentID === "b10-a" && calls.mount[0].opts.source === jsonSource,
    "tree mount carries the payload's documentID + source (got: " +
      JSON.stringify(calls.mount[0].opts) + ")");

  MDP.setJSONEdit(true);
  assert(calls.enter.length === 1,
    "setJSONEdit(true) calls MDPJSONEditor.enter once (got " + calls.enter.length + ")");
  assert(calls.enter[0].host === contentEl, "enter targets the content host");
  assert(calls.enter[0].opts.documentID === "b10-a",
    "enter carries the last payload's documentID (got: " + JSON.stringify(calls.enter[0].opts) + ")");
  assert(calls.enter[0].opts.source === jsonSource,
    "enter carries the last payload's json source (got: " + JSON.stringify(calls.enter[0].opts) + ")");

  // (b) setJSONEdit(false) → MDPJSONEditor.exit() and renderJSON(..., false):
  // the tree is re-mounted for the current JSON document, with no re-enter.
  const exitBefore = calls.exit;
  const mountBefore = calls.mount.length;
  MDP.setJSONEdit(false);
  assert(calls.exit >= exitBefore + 1,
    "setJSONEdit(false) calls MDPJSONEditor.exit (exit " + exitBefore + "→" + calls.exit + ")");
  assert(calls.enter.length === 1, "setJSONEdit(false) does not call enter");
  assert(calls.mount.length === mountBefore + 1,
    "setJSONEdit(false) re-renders the JSON tree (mount " + mountBefore + "→" + calls.mount.length + ")");
  const restored = calls.mount[calls.mount.length - 1];
  assert(restored.host === contentEl && restored.opts.documentID === "b10-a" &&
         restored.opts.source === jsonSource,
    "restored tree mount is the current JSON document, rendered read-only (got: " +
      JSON.stringify(restored.opts) + ")");

  // (c) Render Markdown while a live editor is present → MDPJSONEditor.exit()
  // tears it down (no JSON tree re-mount on the Markdown path).
  MDP.setJSONEdit(true); // editor live again
  assert(calls.enter.length === 2, "setJSONEdit(true) again re-enters the editor");
  const exitBeforeMd = calls.exit;
  const mountBeforeMd = calls.mount.length;
  MDP.render({ kind: "markdown", markdown: "# B10", documentID: "b10-c", resetScroll: true });
  assert(calls.exit === exitBeforeMd + 1,
    "Markdown render calls MDPJSONEditor.exit to reclaim the live editor (exit " +
      exitBeforeMd + "→" + calls.exit + ")");
  assert(calls.mount.length === mountBeforeMd,
    "Markdown render does not re-mount the JSON tree");
  assert(contentEl._rawInnerHTML === "<p># B10</p>",
    "Markdown render went through the Markdown branch (content: " +
      JSON.stringify(contentEl._rawInnerHTML) + ")");

  // Restore the real modules for any later sections.
  globalThis.MDPJSONEditor = prevEditorGlobal;
  globalThis.MDPJSONTree = prevTreeGlobal;
  delete globalThis.marked;
}

// B11. clear() semantics: dead-path confirmation + the single-cleanup invariant
// (plan B11: 「驗證 save 成功流程後 store 對該 documentID 為空（經 exit 達成）；
// 若確認 clear() 永不被呼叫 → 於註解標記或於 save 成功後補 clear()，二選一，
// 取最小改動」).
//
// Determination (locked in below): no product path calls
// MDPJSONEditor.clear(). The macOS app bridges only MDP.render /
// MDP.setJSONEdit / MDP.requestSave (MDPreview/MarkdownWebView.swift), and
// preview.js never calls clear either. The save-success exit — native
// handleJSONSaveResult(ok:true) → saveJSON → jsonEditCommand(editing:false) →
// window.MDP.setJSONEdit(false) — clears the document's store entry via
// exit(), which deletes the active documentID's entry.
//
// Wiring clear() after the save-success exit instead would be a redundant
// second cleanup of the entry exit() already removed — the plan's stated risk
// (「避免與 B6 雙重清理造成行為分岔」; D5 「exit()/clear() 只清一次，無雙重
// 副作用」) — so the minimal change is to document the dead path in
// Web/json-editor.js (comments only, no behavior change).
//
// This section locks in, through the REAL editor + REAL preview.js (a counting
// proxy over the global MDPJSONEditor, with preview.js re-compiled for real as
// in B10):
//   1. the save-success flow (render json → setJSONEdit(true) → dirty edit →
//      requestSave ok:true full text → setJSONEdit(false)) posts the save
//      report and then leaves the store empty for that documentID via exit();
//   2. clear() is called zero times by the flow (the dead path);
//   3. re-entering the same document with the just-written content reports
//      dirty:false — no stale dirty draft resurrection;
//   4. repeat exit() and a host-side clear() after exit are side-effect-free
//      no-ops — re-entry stays clean (no double-cleanup branch);
//   5. clear() itself still carries its documented semantics: it removes the
//      stored in-progress draft for an identity without tearing the live
//      editor down (B7.1 proves the draft would otherwise survive).
section("B11. save-success exit clears the store via exit; clear() is uncalled (dead path) and idempotent");
{
  const messages = [];
  globalThis.window.webkit = {
    messageHandlers: { jsonEditor: { postMessage: (msg) => { messages.push(msg); } } },
  };

  // Counting proxy over the REAL editor: preview.js resolves MDPJSONEditor
  // from the global, so the flow runs on the real modules while we observe
  // whether clear() is ever invoked.
  const realEditor = globalThis.MDPJSONEditor;
  const clearCalls = [];
  let exitCount = 0;
  globalThis.MDPJSONEditor = {
    enter: (host, opts) => realEditor.enter(host, opts),
    exit: () => { exitCount++; return realEditor.exit(); },
    requestSave: () => realEditor.requestSave(),
    clear: (id) => { clearCalls.push(id); return realEditor.clear(id); },
    limits: realEditor.limits,
  };

  // Tree stub (as B10) so renderJSON's read-only path mounts after the real
  // parse; the real MDPJSON module (loaded at the top) parses for real.
  globalThis.MDPJSONTree = {
    clearActive() {},
    mount() { return { complete: true }; },
    expandAll() {},
    collapseAll() {},
  };

  // Re-install the load-time stub B10 removed, then re-compile preview.js
  // (fresh copy; B10 validated the load pattern).
  globalThis.marked = { use() {}, parse: (md) => "<p>" + String(md) + "</p>" };
  const previewSrcB11 = fs.readFileSync(path.join(__dirname, "../Web/preview.js"), "utf8");
  const previewModuleB11 = new Module("preview-b11", null);
  previewModuleB11._compile(previewSrcB11, path.join(__dirname, "../Web/preview.js"));
  const MDP = globalThis.window.MDP;

  const id = "b11-doc";
  const original = '{"a":1}';
  const saved = '{"a":2}';
  const contentEl = doc.getElementById("content"); // installed by the B10 section

  // 1) Render the JSON document, enter edit mode (real editor via the proxy),
  //    make a dirty change, and save: the web layer reports the full text.
  MDP.render({ kind: "json", json: original, documentID: id, resetScroll: true });
  MDP.setJSONEdit(true);
  let ta = contentEl.querySelector(".json-editor-textarea");
  assert(ta != null, "setJSONEdit(true) injects the real editor into the content host");
  assert(ta != null && ta.value === original,
    "editor seeds from the rendered source (got: " + JSON.stringify(ta && ta.value) + ")");

  ta.value = saved;
  ta.dispatchEvent("input");
  drainFrames();
  let last = messages.length ? messages[messages.length - 1] : null;
  assert(last != null && last.kind === "state" && last.dirty === true,
    "dirty state is reported before save (got: " + JSON.stringify(last) + ")");

  MDP.requestSave();
  last = messages.length ? messages[messages.length - 1] : null;
  assert(last != null && last.kind === "save" && last.ok === true &&
         last.text === saved && last.documentID === id,
    "requestSave reports {kind:save, ok:true, full text, documentID} (got: " +
      JSON.stringify(last) + ")");

  // 2) Native's post-save action: editing:false. The store entry for `id` must
  //    be cleared via exit(), and clear() must not be involved at all.
  MDP.setJSONEdit(false);
  assert(exitCount >= 1,
    "save-success flow tears the editor down via exit (exit count " + exitCount + ")");
  assert(clearCalls.length === 0,
    "save-success flow never calls MDPJSONEditor.clear (dead path; store cleared via exit) (got: " +
      JSON.stringify(clearCalls) + ")");

  // 3) Native re-renders the just-written content; re-entering edit mode for
  //    the same document must start from the written content, dirty:false —
  //    proving the store was emptied (an uncleared entry would report the old
  //    draft as dirty against the new source).
  MDP.render({ kind: "json", json: saved, documentID: id, resetScroll: true });
  MDP.setJSONEdit(true);
  ta = contentEl.querySelector(".json-editor-textarea");
  assert(ta != null && ta.value === saved,
    "re-enter seeds from the just-written content (got: " + JSON.stringify(ta && ta.value) + ")");
  last = messages.length ? messages[messages.length - 1] : null;
  assert(last != null && last.kind === "state" && last.dirty === false && last.valid === true &&
         last.documentID === id,
    "re-enter reports {dirty:false, valid:true}: the store for the documentID is empty (no stale draft) (got: " +
      JSON.stringify(last) + ")");

  // 4) Double cleanup is side-effect-free: repeat exits and a host-side
  //    clear() after exit are no-ops — re-entry stays clean. A host resolves
  //    MDPJSONEditor from the global (as preview.js does), so these calls go
  //    through the proxy (the file-scoped MDPJSONEditor const would bypass it).
  globalThis.MDPJSONEditor.exit();
  globalThis.MDPJSONEditor.exit();
  globalThis.MDPJSONEditor.clear(id);
  assert(clearCalls.length === 1 && clearCalls[0] === id,
    "the explicit host-side clear is the only clear() call so far (got: " +
      JSON.stringify(clearCalls) + ")");
  MDP.setJSONEdit(true);
  ta = contentEl.querySelector(".json-editor-textarea");
  last = messages.length ? messages[messages.length - 1] : null;
  assert(ta != null && ta.value === saved,
    "re-enter after repeat exit + clear is unchanged (got: " + JSON.stringify(ta && ta.value) + ")");
  assert(last != null && last.kind === "state" && last.dirty === false,
    "repeat exit + clear after exit cause no state branch (got: " + JSON.stringify(last) + ")");
  globalThis.MDPJSONEditor.exit();

  // 5) clear() semantics (its documented behavior; no host uses it today): it
  //    removes the stored in-progress draft for an identity without tearing the
  //    live editor down; a later re-entry seeds from the source, not the draft
  //    (B7.1 proves the draft would otherwise survive an identity switch).
  const host2 = new MockElement("div");
  const id2 = "b11-clear";
  const source2 = '{"c":1}';
  const draft2 = '{"c":2,"draft":true}';
  globalThis.MDPJSONEditor.enter(host2, { documentID: id2, source: source2 });
  let ta3 = host2.querySelector(".json-editor-textarea");
  assert(ta3 != null && ta3.value === source2, "enter seeds the fresh identity from its source");
  ta3.value = draft2;
  ta3.dispatchEvent("input");
  drainFrames(); // commit the draft to the store
  globalThis.MDPJSONEditor.clear(id2);
  ta3 = host2.querySelector(".json-editor-textarea");
  assert(ta3 != null, "clear() does not tear down the live editor (it only drops the stored draft)");
  globalThis.MDPJSONEditor.exit();
  globalThis.MDPJSONEditor.enter(host2, { documentID: id2, source: source2 });
  ta3 = host2.querySelector(".json-editor-textarea");
  assert(ta3 != null && ta3.value === source2,
    "clear() removed the stored draft: re-enter seeds from source, not the draft (got: " +
      JSON.stringify(ta3 && ta3.value) + ")");
  globalThis.MDPJSONEditor.exit();

  // 6) D5 (integrates B11 + C10): re-entry after a save-success must seed the
  //    textarea from the just-written content, not from a stale in-progress
  //    draft. Step 3 above re-rendered the draft itself (saved === draft), so
  //    its value check could not catch an uncleared store — only the dirty
  //    baseline could. Here the re-render carries written content that is
  //    deliberately distinct from the stale draft, so the value check itself
  //    discriminates: a store entry that survived the save-success exit would
  //    seed the textarea from the stale draft and report it as dirty against
  //    the old source.
  MDP.render({ kind: "json", json: saved, documentID: id, resetScroll: true });
  MDP.setJSONEdit(true);
  ta = contentEl.querySelector(".json-editor-textarea");
  assert(ta != null && ta.value === saved,
    "d5: re-enter starts from the written content (got: " + JSON.stringify(ta && ta.value) + ")");

  // Make a dirty draft that is distinct from the written content, then run the
  // save-success flow (the editor reports the draft's full text; native writes
  // it and exits edit mode, clearing the store entry via exit).
  const d5Draft = '{"a":3,"draft":true}';
  ta.value = d5Draft;
  ta.dispatchEvent("input");
  drainFrames();
  last = messages.length ? messages[messages.length - 1] : null;
  assert(last != null && last.kind === "state" && last.dirty === true,
    "d5: dirty draft is reported before save (got: " + JSON.stringify(last) + ")");
  MDP.requestSave();
  last = messages.length ? messages[messages.length - 1] : null;
  assert(last != null && last.kind === "save" && last.ok === true &&
         last.text === d5Draft && last.documentID === id,
    "d5: requestSave reports the draft's full text (got: " + JSON.stringify(last) + ")");
  const clearsBeforeD5 = clearCalls.length;
  MDP.setJSONEdit(false);
  assert(clearCalls.length === clearsBeforeD5,
    "d5: save-success still clears the store via exit, not clear (got: " +
      JSON.stringify(clearCalls) + ")");

  // Native re-renders the written content. The re-rendered source is distinct
  // from the stale draft (in the app it carries exactly the reported save text;
  // the divergence is deliberate here so the value check — not just the dirty
  // baseline — discriminates an uncleared store, as explained above).
  const d5Written = '{"a":4}';
  MDP.render({ kind: "json", json: d5Written, documentID: id, resetScroll: true });
  MDP.setJSONEdit(true);
  ta = contentEl.querySelector(".json-editor-textarea");
  assert(ta != null && ta.value === d5Written && ta.value !== d5Draft,
    "d5: re-enter after save seeds the textarea from the written content, not the stale draft (got: " +
      JSON.stringify(ta && ta.value) + ")");
  last = messages.length ? messages[messages.length - 1] : null;
  assert(last != null && last.kind === "state" && last.dirty === false && last.valid === true &&
         last.documentID === id,
    "d5: re-enter reports {dirty:false, valid:true} against the written content — the store entry was cleared, not reused (got: " +
      JSON.stringify(last) + ")");
  globalThis.MDPJSONEditor.exit();

  // Restore the real globals for any later sections.
  globalThis.MDPJSONEditor = realEditor;
  delete globalThis.MDPJSONTree;
  delete globalThis.marked;
  delete globalThis.window.webkit;
}

// B12. Cancel button, handler-less host: clicking Cancel must not throw (the
// post is dropped). The editor stays mounted — only a native reply
// (setJSONEdit(false)) tears it down, so a silent post never blanks the preview.
section("B12. no window.webkit: cancel click never throws and leaves the editor mounted");
{
  delete globalThis.window.webkit;
  const host = new MockElement("div");
  MDPJSONEditor.enter(host, { documentID: "b12", source: '{"a":1}' });
  const cancel = host.querySelector(".json-editor-cancel");
  assert(cancel != null, "host contains .json-editor-cancel");
  let threw = null;
  try { cancel.click(); } catch (e) { threw = e; }
  assert(threw === null, "cancel click does not throw on a handler-less host (got: " + threw + ")");
  assert(host.querySelector(".json-editor-textarea") != null,
    "editor stays mounted after a dropped cancel post (teardown comes from native's setJSONEdit(false))");
  MDPJSONEditor.exit();
}

// B13. Cancel button, wired host: clicking Cancel posts {kind:"cancel",
// documentID} to native and does NOT tear the editor down locally. The
// teardown happens when native replies (setJSONEdit(false) → exit() + tree
// restore). Destroying locally without the reply left native stuck in edit
// mode with a blank preview.
section("B13. cancel click posts {kind:'cancel'} and keeps the editor until native replies");
{
  const messages = [];
  globalThis.window.webkit = {
    messageHandlers: {
      jsonEditor: { postMessage: (msg) => { messages.push(msg); } },
    },
  };
  const host = new MockElement("div");
  MDPJSONEditor.enter(host, { documentID: "b13", source: '{"a":1}' });
  const before = messages.length;
  host.querySelector(".json-editor-cancel").click();
  const cancel = messages.length > before ? messages[messages.length - 1] : null;
  assert(cancel != null && cancel.kind === "cancel",
    "cancel click posts a cancel message (got: " + JSON.stringify(cancel) + ")");
  assert(cancel != null && cancel.documentID === "b13",
    "cancel carries the editor's documentID (got: " + JSON.stringify(cancel && cancel.documentID) + ")");
  assert(host.querySelector(".json-editor-textarea") != null,
    "editor stays mounted after the cancel request (native replies with setJSONEdit(false))");
  // Simulate the native reply: setJSONEdit(false) exits and re-renders the tree.
  MDPJSONEditor.exit();
  assert(host.querySelector(".json-editor-textarea") == null,
    "the native reply tears the editor down");
  delete globalThis.window.webkit;
}

// ---- Summary -----------------------------------------------------------
console.log("\n" + "=".repeat(50));
console.log("  Passed: " + passed + "  Failed: " + failed);
console.log("=".repeat(50));
process.exit(failed > 0 ? 1 : 0);
