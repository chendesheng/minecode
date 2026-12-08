// Browser pointer to the native terminal SGR mouse protocol.
export function installMouseAdapter(term, terminalElement, write, ignoreMouse, target = window) {
  const canvas = term.element?.querySelector("canvas") ?? terminalElement.querySelector("canvas");
  if (!canvas) return;
  let pressed = null;
  let lastMotion = null;

  const inside = (event) => {
    const rect = canvas.getBoundingClientRect();
    return event.clientX >= rect.left && event.clientX < rect.right &&
      event.clientY >= rect.top && event.clientY < rect.bottom;
  };
  const cellAt = (event) => {
    const rect = canvas.getBoundingClientRect();
    const metrics = term.renderer?.getMetrics?.();
    const cw = term.renderer?.charWidth || metrics?.width || rect.width / Math.max(term.cols, 1);
    const ch = term.renderer?.charHeight || metrics?.height || rect.height / Math.max(term.rows, 1);
    const col = Math.floor((event.clientX - rect.left) / cw);
    const row = Math.floor((event.clientY - rect.top) / ch);
    return {
      col: Math.min(Math.max(col, 0), Math.max(term.cols - 1, 0)) + 1,
      row: Math.min(Math.max(row, 0), Math.max(term.rows - 1, 0)) + 1,
    };
  };
  const modifiers = (event) => (event.shiftKey ? 4 : 0) + (event.altKey ? 8 : 0) + (event.ctrlKey ? 16 : 0);
  const send = (code, x, y, release) => {
    write(`\x1b[<${code};${x};${y}${release ? "m" : "M"}`);
  };
  const onDown = (event) => {
    if (ignoreMouse()) return;
    if (!inside(event) || event.button > 2) return;
    event.preventDefault();
    event.stopPropagation();
    term.focus();
    pressed = event.button;
    lastMotion = null;
    const { col, row } = cellAt(event);
    send(event.button + modifiers(event), col, row, false);
  };
  const onMove = (event) => {
    if (ignoreMouse() || !inside(event)) {
      lastMotion = null;
      return;
    }
    event.preventDefault();
    event.stopPropagation();
    const { col, row } = cellAt(event);
    // Minecode requests DECSET 1003 (all-motion) with SGR coordinates:
    // button 3 plus motion bit 32 means no buttons are held.
    const code = 32 + (pressed ?? 3) + modifiers(event);
    const motion = { code, col, row };
    // Terminal motion is cell-based. Avoid flooding the guest with repeated
    // pixel movements in one cell, but still report modifier changes.
    if (lastMotion?.code === code && lastMotion.col === col && lastMotion.row === row) return;
    lastMotion = motion;
    send(code, col, row, false);
  };
  const onUp = (event) => {
    if (ignoreMouse()) return;
    if (pressed === null) return;
    event.preventDefault();
    event.stopPropagation();
    const button = pressed;
    pressed = null;
    lastMotion = null;
    const { col, row } = cellAt(event);
    send(button + modifiers(event), col, row, true);
  };
  const onWheel = (event) => {
    if (ignoreMouse()) return;
    if (!inside(event) || event.deltaY === 0) return;
    event.preventDefault();
    event.stopPropagation();
    const { col, row } = cellAt(event);
    send((event.deltaY < 0 ? 64 : 65) + modifiers(event), col, row, false);
  };
  const onContextMenu = (event) => {
    if (!inside(event)) return;
    event.preventDefault();
    event.stopPropagation();
  };

  target.addEventListener("mousedown", onDown, { capture: true, passive: false });
  target.addEventListener("mousemove", onMove, { capture: true, passive: false });
  target.addEventListener("mouseup", onUp, { capture: true, passive: false });
  target.addEventListener("wheel", onWheel, { capture: true, passive: false });
  target.addEventListener("contextmenu", onContextMenu, { capture: true, passive: false });
  target.addEventListener("blur", () => { pressed = null; lastMotion = null; });
}
