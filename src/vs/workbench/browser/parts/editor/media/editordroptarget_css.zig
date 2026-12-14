// Port of src/vs/workbench/browser/parts/editor/media/editordroptarget.css.
// The terminal positions the indicator directly in viewport cells. Its drag
// image shares the overlay stacking level and follows it in document order.
// CSS transitions, opacity and the browser drop-into prompt are omitted.
const ui = @import("ui");

pub const base: u16 = 0x0260;
pub const Class = enum(u16) { editor_drop_overlay = base };
pub const styles = [_]ui.Style{
    .{ .position = .absolute, .z_index = 10000, .pointer_events = .none },
};
pub const sheet = ui.css.Sheet{ .base = base, .styles = &styles };
