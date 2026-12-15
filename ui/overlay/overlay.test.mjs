import assert from "node:assert/strict";
import test from "node:test";

// Minimal DOM for the renderer's id lookup, layer ownership and SVG attributes.
class Element {
  constructor() {
    this.children = [];
    this.style = {};
    this.attributes = {};
  }
  setAttribute(name, value) { this.attributes[name] = value; }
  appendChild(node) { this.children.push(node); node.parent = this; }
  replaceChildren(...nodes) { this.children = nodes; }
  remove() { this.parent.children = this.parent.children.filter(node => node !== this); }
}

const root = new Element();
const layer = new Element();
layer.id = "ink-layer";
root.appendChild(layer);
globalThis.window = {};
globalThis.document = {
  getElementById: id => [root, ...root.children, ...layer.children].find(n => n.id === id),
  createElement: () => new Element(),
  createElementNS: () => new Element(),
};
await import("./overlay.js");
const { freeDiveDispatch: dispatchInkCommand, freeDiveSetDisplayOrigin: setDisplayOrigin } = window;

test("drawing and clearing a model id cannot replace or remove the ink layer", () => {
  dispatchInkCommand({ op: "draw_text", id: "layer", text: "hello" });
  assert.equal(layer.children[0].textContent, "hello");
  dispatchInkCommand({ op: "clear_ink", target_id: "" });
  assert.equal(layer.children.length, 1);
  dispatchInkCommand({ op: "clear_ink", target_id: "layer" });
  assert.equal(layer.children.length, 0);
  assert.equal(root.children[0], layer);
});

test("the global vector viewBox is offset only once on a secondary display", () => {
  setDisplayOrigin(-1000, 200);
  dispatchInkCommand({
    op: "draw_vector", id: "a", bounds: { x: -900, y: 300, width: 300, height: 200 },
    shapes: [{ kind: "line", from: { x: -890, y: 310 }, to: { x: -610, y: 490 } }],
  });
  const box = layer.children[0];
  assert.equal(box.style.left, "100px");
  assert.equal(box.style.top, "100px");
  assert.equal(box.children[0].attributes.viewBox, "-900 300 300 200");
  assert.equal(box.children[0].children[0].attributes.x1, "-890");
});
