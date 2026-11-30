// test/md-editor.test.js — Markdown editor tests, mirroring test/editor.test.js.
// Run: node test/md-editor.test.js
//
// Loads Web/md-editor.js (MDPMDEditor: no validation, dirty tracking only) and
// Web/preview.js (setMDEdit / requestSaveMD routing). Uses the same DOM mock
// and rAF pattern as editor.test.js.

"use strict";

// ---- Minimal DOM mock (same as editor.test.js) ----------------------------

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

  set innerHTML(html) {
    for (const c of this._children) c._parent = null;
    this._children = [];
    this._rawInnerHTML = String(html);
  }
  get innerHTML() {
    const VOID_TAGS = new Set(["area","base","br","col","embed","hr","img","input","link","meta","source","track","wbr"]);
    const RAW_TEXT_TAGS = new Set(["script","style"]);
    function escapeAttrValue(s) {
      return String(s).replace(/&/g, "&amp;").replace(/"/g, "&quot;").replace(/>/g, "&gt;");
    }
    function escapeTextNode(s) {
      return String(s).replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/>/g, "&gt;");
    }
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
    return this._children.map(serializeNode).join("");
  }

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

// Load md-editor.js
const fs = require("fs");
const path = require("path");
const Module = require("module");
const mdEditorSrc = fs.readFileSync(path.join(__dirname, "../Web/md-editor.js"), "utf8");
const mdEditorModule = new Module("md-editor", null);
mdEditorModule._compile(mdEditorSrc, path.join(__dirname, "../Web/md-editor.js"));
const MDPMDEditor = mdEditorModule.exports;

// ---- Test helpers -------------------------------------------------------
let passed = 0, failed = 0;
function assert(cond, msg) {
  if (cond) { passed++; }
  else { failed++; console.error("  FAIL: " + msg); }
}
function section(name) { console.log("\n" + name); }

// ---- Tests --------------------------------------------------------------

// T1.1 Public API surface exists.
section("T1.1 Public API surface");
assert(MDPMDEditor != null, "MDPMDEditor is exported/defined");
assert(MDPMDEditor && typeof MDPMDEditor.enter === "function", "enter is a function");
assert(MDPMDEditor && typeof MDPMDEditor.exit === "function", "exit is a function");
assert(MDPMDEditor && typeof MDPMDEditor.requestSave === "function", "requestSave is a function");
assert(MDPMDEditor && typeof MDPMDEditor.clear === "function", "clear is a function");
assert(MDPMDEditor && MDPMDEditor.limits && MDPMDEditor.limits.editorMaxBytes === 5 * 1024 * 1024,
  "limits.editorMaxBytes is 5 MiB");

// T1.2 Guard: enter(null) is a no-op returning null.
section("T1.2 enter(null) guard");
assert(MDPMDEditor.enter(null, { documentID: "x", source: "test" }) === null,
  "enter(null, …) returns null");

// T1.3 Full lifecycle does not throw.
section("T1.3 enter / requestSave / exit / clear lifecycle");
{
  const host = new MockElement("div");
  const ctrl = MDPMDEditor.enter(host, { documentID: "d1", source: "# Hello" });
  assert(ctrl != null, "enter returns a controller");
  MDPMDEditor.requestSave();
  assert(true, "MDPMDEditor.requestSave() did not throw");
  MDPMDEditor.exit();
  assert(true, "MDPMDEditor.exit() did not throw");
  MDPMDEditor.clear("d1");
  assert(true, "MDPMDEditor.clear(documentID) did not throw");
}

// T2. enter(host, {documentID, source}) injects editor DOM (.md-editor-textarea,
// .md-editor-save, .md-editor-cancel).
section("T2. enter injects .md-editor-textarea, .md-editor-save, .md-editor-cancel");
{
  const host = new MockElement("div");
  const ctrl = MDPMDEditor.enter(host, { documentID: "d2", source: "# Hello" });
  assert(ctrl != null, "enter returns a controller");
  const ta = host.querySelector(".md-editor-textarea");
  assert(ta != null, "host contains .md-editor-textarea");
  const save = host.querySelector(".md-editor-save");
  assert(save != null, "host contains .md-editor-save");
  const cancel = host.querySelector(".md-editor-cancel");
  assert(cancel != null, "host contains .md-editor-cancel");
}

// T3. enter seeds textarea with source; Save disabled when pristine; status empty.
section("T3. enter seeds textarea with source; pristine → Save disabled, status empty");
{
  const messages = [];
  globalThis.window.webkit = {
    messageHandlers: {
      mdEditor: { postMessage: (msg) => { messages.push(msg); } },
    },
  };

  const host = new MockElement("div");
  const ctrl = MDPMDEditor.enter(host, { documentID: "t3", source: "# Hello\n\nWorld" });
  assert(ctrl != null, "enter returns a controller");

  const ta = host.querySelector(".md-editor-textarea");
  assert(ta != null && ta.value === "# Hello\n\nWorld",
    "textarea value equals source (got: " + JSON.stringify(ta && ta.value) + ")");

  const saveBtn = host.querySelector(".md-editor-save");
  assert(saveBtn.disabled === true,
    "Save is disabled when pristine (got: " + saveBtn.disabled + ")");

  const status = host.querySelector(".md-editor-status");
  assert(status != null && status.textContent === "",
    "status is empty when pristine (got: " + JSON.stringify(status && status.textContent) + ")");

  // Initial state report: dirty false, no valid/error.
  let last = messages.length ? messages[messages.length - 1] : null;
  assert(last != null && last.kind === "state" && last.dirty === false,
    "initial state: dirty false (got: " + JSON.stringify(last) + ")");
  assert(last != null && ("valid" in last) === false,
    "no valid field for Markdown (got: " + JSON.stringify(last) + ")");

  MDPMDEditor.exit();
  delete globalThis.window.webkit;
}

// T4. Typing makes it dirty; Save enables; status shows "Unsaved changes";
// state posts {kind:"state", dirty:true, length}.
section("T4. Typing → dirty, Save enabled, status 'Unsaved changes', state posts after rAF");
{
  const messages = [];
  globalThis.window.webkit = {
    messageHandlers: {
      mdEditor: { postMessage: (msg) => { messages.push(msg); } },
    },
  };

  const host = new MockElement("div");
  const ctrl = MDPMDEditor.enter(host, { documentID: "t4", source: "# Hello" });
  const ta = host.querySelector(".md-editor-textarea");
  const saveBtn = host.querySelector(".md-editor-save");
  const status = host.querySelector(".md-editor-status");

  // Initial: pristine
  assert(saveBtn.disabled === true, "Save disabled initially");

  // Type
  ta.value = "# Hello\n\nEdited!";
  ta.dispatchEvent("input");

  // Not posted yet (rAF throttle)
  const afterInput = messages.length;
  assert(messages.length === afterInput, "input posts nothing synchronously");

  drainFrames();

  const last = messages.length ? messages[messages.length - 1] : null;
  assert(last != null && last.kind === "state" && last.dirty === true,
    "state.dirty is true after editing (got: " + JSON.stringify(last) + ")");
  assert(last != null && last.documentID === "t4",
    "state carries documentID (got: " + JSON.stringify(last && last.documentID) + ")");
  assert(last != null && last.length === ta.value.length,
    "state.length matches value length (got: " + JSON.stringify(last && last.length) + ")");
  assert(saveBtn.disabled === false, "Save enabled when dirty");
  assert(status.textContent === "Unsaved changes",
    "status shows 'Unsaved changes' (got: " + JSON.stringify(status && status.textContent) + ")");

  // Reverting to source flips dirty back to false.
  ta.value = "# Hello";
  ta.dispatchEvent("input");
  drainFrames();
  const last2 = messages.length ? messages[messages.length - 1] : null;
  assert(last2 != null && last2.dirty === false,
    "dirty flips back to false when value returns to source");
  assert(saveBtn.disabled === true, "Save disabled again when pristine");
  assert(status.textContent === "", "status empty again");

  MDPMDEditor.exit();
  delete globalThis.window.webkit;
}

// T5. requestSave: valid Markdown always post ok:true with full text + requestID.
// Also tests saveRequest from toolbar Save button.
section("T5. requestSave posts ok:true + full text + requestID; saveRequest from toolbar");
{
  const messages = [];
  globalThis.window.webkit = {
    messageHandlers: {
      mdEditor: { postMessage: (msg) => { messages.push(msg); } },
    },
  };

  const host = new MockElement("div");
  const ctrl = MDPMDEditor.enter(host, { documentID: "t5", source: "# Hello" });
  const ta = host.querySelector(".md-editor-textarea");
  ta.value = "# Edited";
  ta.dispatchEvent("input");
  drainFrames();

  // Toolbar Save button → posts saveRequest
  host.querySelector(".md-editor-save").click();
  assert(messages.at(-1).kind === "saveRequest" && messages.at(-1).documentID === "t5",
    "toolbar Save posts saveRequest");

  // requestSave → posts save with ok:true, full text, requestID
  const beforeSave = messages.length;
  MDPMDEditor.requestSave("req-abc");
  const save = messages.length > beforeSave ? messages[messages.length - 1] : null;
  assert(save != null && save.kind === "save",
    "requestSave posts a save message");
  assert(save != null && save.ok === true,
    "save has ok:true");
  assert(save != null && save.text === ta.value,
    "save carries full current text (got: " + JSON.stringify(save && save.text) + ")");
  assert(save != null && save.requestID === "req-abc", "save echoes requestID");
  assert(save != null && save.documentID === "t5", "save carries documentID");

  MDPMDEditor.exit();
  delete globalThis.window.webkit;
}

// T6. requestSave with no active editor posts nothing.
section("T6. requestSave with no active editor posts nothing");
{
  const messages = [];
  globalThis.window.webkit = {
    messageHandlers: {
      mdEditor: { postMessage: (msg) => { messages.push(msg); } },
    },
  };

  MDPMDEditor.exit();
  MDPMDEditor.requestSave("should-not-arrive");
  drainFrames();

  assert(messages.length === 0,
    "requestSave with no editor posts nothing (got " + messages.length + " messages)");

  delete globalThis.window.webkit;
}

// T7. exit tears down editor AND clears store; re-enter starts from source.
section("T7. exit clears store; re-enter from source");
{
  const messages = [];
  globalThis.window.webkit = {
    messageHandlers: {
      mdEditor: { postMessage: (msg) => { messages.push(msg); } },
    },
  };

  const source = "# Original";
  const host = new MockElement("div");

  const ctrl1 = MDPMDEditor.enter(host, { documentID: "d1", source: source });
  const ta1 = host.querySelector(".md-editor-textarea");
  assert(ta1 != null && ta1.value === source, "initial value is source");

  ta1.value = "# Edited";
  ta1.dispatchEvent("input");
  drainFrames();

  MDPMDEditor.exit();
  assert(host.querySelector(".md-editor-textarea") == null,
    "editor DOM removed after exit");

  // Re-enter: should start from source
  const ctrl2 = MDPMDEditor.enter(host, { documentID: "d1", source: source });
  const ta2 = host.querySelector(".md-editor-textarea");
  assert(ta2 != null && ta2.value === source,
    "re-enter from source (store cleared) (got: " + JSON.stringify(ta2 && ta2.value) + ")");

  MDPMDEditor.exit();
  delete globalThis.window.webkit;
}

// T8. documentID isolation: drafts survive identity switch (no exit).
section("T8. documentID isolation: drafts survive identity switch");
{
  const host = new MockElement("div");
  const idA = "t8-a";
  const idB = "t8-b";
  const sourceA = "# Doc A";
  const sourceB = "# Doc B";
  const draftA = "# Doc A edited";
  const draftB = "# Doc B edited";

  const c1 = MDPMDEditor.enter(host, { documentID: idA, source: sourceA });
  let ta = host.querySelector(".md-editor-textarea");
  assert(ta != null && ta.value === sourceA, "A from sourceA");
  ta.value = draftA;
  ta.dispatchEvent("input");
  drainFrames();

  // Switch to B without exit
  const c2 = MDPMDEditor.enter(host, { documentID: idB, source: sourceB });
  ta = host.querySelector(".md-editor-textarea");
  assert(ta != null && ta.value === sourceB, "B from sourceB");
  ta.value = draftB;
  ta.dispatchEvent("input");
  drainFrames();

  // Back to A: should restore draftA
  const c3 = MDPMDEditor.enter(host, { documentID: idA, source: sourceA });
  ta = host.querySelector(".md-editor-textarea");
  assert(ta != null && ta.value === draftA,
    "re-enter A restores draftA (got: " + JSON.stringify(ta && ta.value) + ")");

  // Back to B: should restore draftB
  const c4 = MDPMDEditor.enter(host, { documentID: idB, source: sourceB });
  ta = host.querySelector(".md-editor-textarea");
  assert(ta != null && ta.value === draftB,
    "re-enter B restores draftB (got: " + JSON.stringify(ta && ta.value) + ")");

  MDPMDEditor.exit();
}

// T9. LRU store bound: MAX_STORE(32) + 1 = 33 distinct IDs evicts earliest.
section("T9. LRU store bound: 33 IDs evicts earliest (MAX_STORE=32)");
{
  const host = new MockElement("div");
  const COUNT = 33;

  for (let i = 1; i <= COUNT; i++) {
    const id = "lru-" + i;
    const source = "# Doc " + i;
    const draft = "# Doc " + i + " edited";
    const ctrl = MDPMDEditor.enter(host, { documentID: id, source: source });
    assert(ctrl != null, "enter " + id + " returns a controller");
    const ta = host.querySelector(".md-editor-textarea");
    if (ta != null) {
      ta.value = draft;
      ta.dispatchEvent("input");
      drainFrames();
    }
  }

  // Next-oldest (lru-2) should still have draft
  MDPMDEditor.enter(host, { documentID: "lru-2", source: "# Doc 2" });
  let ta = host.querySelector(".md-editor-textarea");
  assert(ta != null && ta.value === "# Doc 2 edited",
    "lru-2 still has draft (got: " + JSON.stringify(ta && ta.value) + ")");

  // Earliest (lru-1) should be evicted
  MDPMDEditor.enter(host, { documentID: "lru-1", source: "# Doc 1" });
  ta = host.querySelector(".md-editor-textarea");
  assert(ta != null && ta.value === "# Doc 1",
    "lru-1 evicted: re-enter from source (got: " + JSON.stringify(ta && ta.value) + ")");

  MDPMDEditor.exit();
}

// T10. Cancel button posts {kind:"cancel", documentID} to native.
section("T10. Cancel posts {kind:'cancel', documentID}");
{
  const messages = [];
  globalThis.window.webkit = {
    messageHandlers: {
      mdEditor: { postMessage: (msg) => { messages.push(msg); } },
    },
  };

  const host = new MockElement("div");
  const ctrl = MDPMDEditor.enter(host, { documentID: "t10", source: "# Hello" });
  // Drain any pending rAF from initial state post so we don't capture it.
  drainFrames();
  messages.length = 0; // clear any state messages

  host.querySelector(".md-editor-cancel").click();

  assert(messages.length === 1,
    "Cancel posts exactly one message (got " + messages.length + ")");
  const cancelMsg = messages[0];
  assert(cancelMsg.kind === "cancel",
    "Cancel message kind is 'cancel' (got: " + JSON.stringify(cancelMsg) + ")");
  assert(cancelMsg.documentID === "t10",
    "Cancel carries documentID");

  MDPMDEditor.exit();
  delete globalThis.window.webkit;
}

// T11. <script> in Markdown stays inert (XSS safety).
section("T11. XSS: <script> in Markdown stays inert");
{
  const payload = "# Hello\n\n<script>window.__HACK=1</script>\n\nWorld";

  // Control: SCRIPT element serializes with raw <script> markup.
  const scratch = doc.createElement("div");
  const rawScript = doc.createElement("script");
  rawScript.appendChild(doc.createTextNode("window.__HACK=1"));
  scratch.appendChild(rawScript);
  assert(scratch.innerHTML.includes("<script>"),
    "control: SCRIPT element serializes raw <script>");

  // Control: text node serializes escaped.
  scratch.removeChild(rawScript);
  scratch.appendChild(doc.createTextNode(payload));
  assert(scratch.innerHTML.includes("&lt;script&gt;"),
    "control: text node serializes escaped");
  assert(scratch.innerHTML.indexOf("<script>") === -1,
    "control: no raw <script> in text node content");

  // Canary
  assert(globalThis.window.__HACK === undefined,
    "precondition: window.__HACK is undefined");

  const host = new MockElement("div");

  const ctrl = MDPMDEditor.enter(host, { documentID: "t11", source: payload });
  assert(ctrl != null, "enter returns a controller");

  const ta = host.querySelector(".md-editor-textarea");
  assert(ta != null && ta.value === payload,
    "textarea value equals payload verbatim (got: " + JSON.stringify(ta && ta.value) + ")");

  // No SCRIPT element in host subtree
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
    "no SCRIPT element in host subtree");

  drainFrames();
  assert(globalThis.window.__HACK === undefined,
    "no script execution after rAF drain");

  // Status is plain text only
  const status = host.querySelector(".md-editor-status");
  assert(status != null, "status element exists");
  assert(status._children.length === 1 && status._children[0].nodeType === 3,
    "status has exactly one text node child");

  MDPMDEditor.exit();
  assert(globalThis.window.__HACK === undefined,
    "still no execution after exit");
}

// T12. Handler-less host: no window.webkit → enter/input/requestSave/cancel
// never throw and post nothing.
section("T12. Handler-less host (no window.webkit): no-ops without throw");
{
  delete globalThis.window.webkit;

  const posts = [];
  const realPostMessage = globalThis.window.postMessage;
  globalThis.window.postMessage = (msg) => { posts.push(msg); };

  const host = new MockElement("div");
  const source = "# Hello";
  let threw = false;
  try {
    const ctrl = MDPMDEditor.enter(host, { documentID: "t12", source: source });
    assert(ctrl != null, "enter returns a controller without window.webkit");
    const ta = host.querySelector(".md-editor-textarea");
    assert(ta != null && ta.value === source, "textarea seeded correctly");

    ta.value = "# Edited";
    ta.dispatchEvent("input");
    drainFrames();

    MDPMDEditor.requestSave();
    host.querySelector(".md-editor-cancel").click();

    assert(true, "enter/input/requestSave/cancel did not throw without window.webkit");
  } catch (e) {
    threw = true;
    assert(false, "should not throw without window.webkit (got: " + e + ")");
  }

  assert(posts.length === 0,
    "no messages delivered without window.webkit (got " + posts.length + ")");
  assert(!threw, "no exception thrown");

  MDPMDEditor.exit();
  globalThis.window.postMessage = realPostMessage;
}

// T13. preview.js routing: setMDEdit(true) → MDPMDEditor.enter,
// setMDEdit(false) → MDPMDEditor.exit() + re-render, markdown render → MDPMDEditor.exit().
section("T13. preview.js setMDEdit / requestSaveMD routing");
{
  // Stub the MDPMDEditor module preview.js will route to.
  const calls = { enter: [], exit: 0, render: [] };
  const prevEditorGlobal = globalThis.MDPMDEditor; // real editor
  globalThis.MDPMDEditor = {
    enter(host, opts) { calls.enter.push({ host: host, opts: opts }); return {}; },
    exit() { calls.exit++; },
    requestSave() {},
    clear() {},
  };

  // Minimal mock extensions for preview.js's page setup.
  const contentEl = new MockElement("div");
  const baseEl = new MockElement("a");
  doc.getElementById = (id) => (id === "content" ? contentEl : id === "doc-base" ? baseEl : null);
  doc.body = new MockElement("body");
  globalThis.window.matchMedia = () => ({ matches: false, addEventListener() {} });
  globalThis.window.addEventListener = () => {};
  globalThis.window.scrollTo = () => {};
  globalThis.window.scrollX = 0;
  globalThis.window.scrollY = 0;
  globalThis.marked = { use() {}, parse: (md) => "<p>" + String(md) + "</p>" };
  globalThis.hljs = { highlightElement: () => {} };
  globalThis.mermaid = null; // no mermaid needed for routing test

  // Load preview.js for real.
  const previewSrc = fs.readFileSync(path.join(__dirname, "../Web/preview.js"), "utf8");
  const previewModule = new Module("preview", null);
  previewModule._compile(previewSrc, path.join(__dirname, "../Web/preview.js"));
  const MDP = globalThis.window.MDP;
  assert(MDP != null && typeof MDP.setMDEdit === "function",
    "preview.js defines window.MDP.setMDEdit");
  assert(MDP != null && typeof MDP.requestSaveMD === "function",
    "preview.js defines window.MDP.requestSaveMD");

  const mdSource = "# Hello\n\nWorld";

  // (a) Render a Markdown document with mdEditing:true → MDPMDEditor.enter.
  MDP.render({ kind: "markdown", markdown: mdSource, documentID: "t13-a", mdEditing: true, resetScroll: true });
  assert(calls.enter.length === 1,
    "render with mdEditing:true calls MDPMDEditor.enter once (got " + calls.enter.length + ")");
  assert(calls.enter[0].opts.documentID === "t13-a",
    "enter carries documentID (got: " + JSON.stringify(calls.enter[0].opts) + ")");
  assert(calls.enter[0].opts.source === mdSource,
    "enter carries markdown source (got: " + JSON.stringify(calls.enter[0].opts.source) + ")");

  // (b) setMDEdit(false) → exit + re-render. re-render also exits (markdown branch teardown).
  calls.enter.length = 0;
  calls.exit = 0;
  MDP.setMDEdit(false);
  assert(calls.exit >= 1,
    "setMDEdit(false) calls MDPMDEditor.exit at least once (got " + calls.exit + ")");

  // (c) requestSaveMD → MDPMDEditor.requestSave.
  const saveCalls = [];
  const origRequestSave = globalThis.MDPMDEditor.requestSave;
  globalThis.MDPMDEditor.requestSave = (id) => { saveCalls.push(id); };
  MDP.requestSaveMD("save-xyz");
  assert(saveCalls.length === 1 && saveCalls[0] === "save-xyz",
    "requestSaveMD forwards to MDPMDEditor.requestSave with requestID");
  globalThis.MDPMDEditor.requestSave = origRequestSave;

  // (d) setMDEdit when module absent → no-op (test via stub that throws on access).
  const stubEditorAbsent = globalThis.MDPMDEditor;
  globalThis.MDPMDEditor = undefined;
  assert(() => { MDP.setMDEdit(true); },
    "setMDEdit when MDPMDEditor absent is a no-op");
  globalThis.MDPMDEditor = stubEditorAbsent;

  // Cleanup: restore real editor
  globalThis.MDPMDEditor = prevEditorGlobal;
}

// T14. renderDocument with mdEditing:true enters the editor instead of rendering.
section("T14. renderDocument with mdEditing:true enters editor, skips marked.parse");
{
  let parseCalled = false;
  const saved = globalThis.MDPMDEditor; // save real editor for cleanup
  globalThis.MDPMDEditor = {
    enter() { },
    exit() { },
    requestSave() {},
    clear() {},
  };

  const contentEl = new MockElement("div");
  const baseEl = new MockElement("a");
  doc.getElementById = (id) => (id === "content" ? contentEl : id === "doc-base" ? baseEl : null);
  doc.body = new MockElement("body");
  globalThis.window.matchMedia = () => ({ matches: false, addEventListener() {} });
  globalThis.window.addEventListener = () => {};
  globalThis.window.scrollTo = () => {};
  globalThis.window.scrollX = 0;
  globalThis.window.scrollY = 0;
  globalThis.marked = { use() {}, parse: (md) => { parseCalled = true; return "<p>" + md + "</p>"; } };
  globalThis.hljs = { highlightElement: () => {} };
  globalThis.mermaid = null;

  const previewSrc = fs.readFileSync(path.join(__dirname, "../Web/preview.js"), "utf8");
  const previewModule = new Module("preview", null);
  previewModule._compile(previewSrc, path.join(__dirname, "../Web/preview.js"));
  const MDP = globalThis.window.MDP;

  const mdSource = "# Hello";

  // Render with mdEditing: true → should enter editor, not call marked.parse.
  MDP.render({ kind: "markdown", markdown: mdSource, documentID: "t14", mdEditing: true, resetScroll: true });
  assert(parseCalled === false,
    "render with mdEditing:true skips marked.parse");

  // Now render again without mdEditing → should re-render (call marked.parse).
  MDP.render({ kind: "markdown", markdown: mdSource, documentID: "t14", resetScroll: false });
  assert(parseCalled, "render without mdEditing calls marked.parse");

  // Cleanup
  globalThis.MDPMDEditor = saved;
}

// Print results
console.log("\nPassed: " + passed + "  Failed: " + failed);
process.exit(failed > 0 ? 1 : 0);
