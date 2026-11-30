// test/repro-cancel-blank.js — reproduce: JSON edit mode + cancel -> blank preview.
// Run: node test/repro-cancel-blank.js
//
// Drives the REAL Web modules (json-preview, json-tree, json-editor, preview.js)
// through the exact native sequence:
//   1. MDP.render({kind:"json", ...})          (tree shows)
//   2. MDP.setJSONEdit(true)                   (editor shows)
//   3. MDP.setJSONEdit(false)                  (cancel -> tree should restore)
// and reports what the content host contains after each step.

"use strict";

const fs = require("fs");
const path = require("path");
const Module = require("module");

// ---- Pull the DOM mock out of tree.test.js (classes + makeDoc) -----------
const testSrc = fs.readFileSync(path.join(__dirname, "tree.test.js"), "utf8");
const marker = "// ---- Load modules";
const preamble = testSrc.slice(0, testSrc.indexOf(marker));

// ---- Real modules set globals (globalThis.MDPJSON / MDPJSONTree / MDPJSONEditor)
require("../Web/json-preview.js");
require("../Web/json-tree.js");
require("../Web/json-editor.js");

// ---- Stub `marked` (preview.js needs it at load) --------------------------
globalThis.__marked__ = { use() {}, parse() { return ""; } };

// ---- Build the app-level globals + drive the sequence (one scope) ----------
const combined = preamble + "\n" + `
const fs = require("fs");
const path = require("path");
globalThis.marked = globalThis.__marked__;
// tree.test.js's ClassList mock lacks toggle(force) which the editor needs
ClassList.prototype.toggle = function (c, force) {
  const has = this._set.has(c);
  const on = (force === undefined) ? !has : !!force;
  if (on) this._set.add(c); else this._set.delete(c);
  return on;
};
const contentEl = new MockElement("div");
contentEl.id = "content";
const baseEl = new MockElement("base");
baseEl.id = "doc-base";
const bodyEl = new MockElement("body");
const doc = makeDoc();
doc.getElementById = (id) => (id === "content" ? contentEl : id === "doc-base" ? baseEl : null);
doc.body = bodyEl;

let rafQueue = [];
let rafId = 0;
globalThis.document = doc;
globalThis.window = {
  requestAnimationFrame: (cb) => { rafQueue.push(cb); return ++rafId; },
  cancelAnimationFrame: () => {},
  getSelection: () => ({ type: "None" }),
  innerHeight: 800,
  scrollX: 0,
  scrollY: 0,
  scrollTo() {},
  matchMedia: () => ({ matches: true, addEventListener() {}, removeEventListener() {} }),
  addEventListener() {},
};

function drainFrames(maxIterations) {
  const limit = maxIterations || 500;
  let i = 0;
  while (rafQueue.length > 0 && i < limit) {
    const batch = rafQueue.splice(0, rafQueue.length);
    for (const cb of batch) { if (cb) cb(0); }
    i++;
  }
}

// ---- Load preview.js (IIFE; registers window.MDP) -------------------------
const previewSrc = ${JSON.stringify(fs.readFileSync(path.join(__dirname, "../Web/preview.js"), "utf8"))};
(0, eval)(previewSrc);

if (!globalThis.window.MDP) throw new Error("window.MDP not registered");

// ---- Drive the sequence ----------------------------------------------------
const SAMPLE = fs.readFileSync(path.join(__dirname, "../sample.json"), "utf8");
const DOC = "file:" + path.join(__dirname, "../sample.json");

function describe(host, label) {
  const btns = host.querySelectorAll("button").map(b => b.textContent).filter(Boolean);
  const ta = host.querySelectorAll("textarea");
  const rows = host.querySelectorAll(".json-row");
  console.log(label, JSON.stringify({
    buttons: btns,
    textareas: ta.length,
    jsonRows: rows.length,
    childCount: host._children.length,
  }));
}

console.log("== 1) render json (tree)");
window.MDP.render({ kind: "json", json: SAMPLE, documentID: DOC, resetScroll: true });
drainFrames();
describe(contentEl, "  content:");

console.log("== 2) setJSONEdit(true)");
window.MDP.setJSONEdit(true);
drainFrames();
describe(contentEl, "  content:");

console.log("== 3) setJSONEdit(false)  [cancel]");
window.MDP.setJSONEdit(false);
drainFrames();
describe(contentEl, "  content:");

const btns = contentEl.querySelectorAll("button").map(b => b.textContent);
const hasTree = btns.includes("Expand all");
if (hasTree) {
  console.log("PASS: tree restored after cancel");
} else {
  console.log("REPRO: preview is BLANK after cancel (tree not restored)");
}
`;

const m = new Module("repro", null);
m._compile(combined, __filename);
