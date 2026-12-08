import assert from "node:assert/strict";
import test from "node:test";
import { installMouseAdapter } from "./mouse.mjs";

function fixture() {
  const listeners = new Map();
  const packets = [];
  const target = { addEventListener: (name, listener) => listeners.set(name, listener) };
  const canvas = { getBoundingClientRect: () => ({ left: 10, top: 20, right: 110, bottom: 100, width: 100, height: 80 }) };
  let ignored = false;
  const term = { cols: 10, rows: 4, renderer: { charWidth: 10, charHeight: 20 }, focus() {} };
  installMouseAdapter(term, { querySelector: () => canvas }, packet => packets.push(packet), () => ignored, target);
  function emit(name, extra = {}) {
    let stopped = false;
    listeners.get(name)({ clientX: 25, clientY: 45, button: 0, preventDefault() {}, stopPropagation() { stopped = true; }, ...extra });
    return stopped;
  }
  return { packets, emit, ignore: value => { ignored = value; } };
}

test("idle browser mouse motion forwards SGR hover and modifier changes", () => {
  const { packets, emit } = fixture();
  assert.equal(emit("mousemove"), true);
  emit("mousemove", { clientX: 26 });
  emit("mousemove", { ctrlKey: true });
  emit("mousemove", { clientX: 35 });
  emit("mousemove", { clientX: 200 });
  emit("mousemove", { clientX: 35 });
  assert.deepEqual(packets, [
    "\x1b[<35;2;2M", "\x1b[<51;2;2M", "\x1b[<35;3;2M", "\x1b[<35;3;2M",
  ]);
});

test("hover coexists with click, drag, release, wheel and touch suppression", () => {
  const { packets, emit, ignore } = fixture();
  emit("mousedown");
  emit("mousemove", { clientX: 35 });
  emit("mouseup", { clientX: 35 });
  emit("mousemove", { clientX: 35 });
  emit("wheel", { deltaY: -1 });
  ignore(true);
  assert.equal(emit("mousemove"), false);
  ignore(false);
  emit("mousemove");
  assert.deepEqual(packets, [
    "\x1b[<0;2;2M", "\x1b[<32;3;2M", "\x1b[<0;3;2m",
    "\x1b[<35;3;2M", "\x1b[<64;2;2M", "\x1b[<35;2;2M",
  ]);
});
