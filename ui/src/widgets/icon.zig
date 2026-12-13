//! Self-sizing icon/label element.
//!
//! The terminal has no font metrics, so the UI measures the text with its
//! icon policy (`ui.text.iconWidth`, where Nerd Font/Codicon private-use
//! glyphs occupy two cells) and owns the element width. Callers supply presentation
//! only: color, background, underline and positioning. The element is a span
//! with a text child, so a caller may append it to any node, including a
//! `<button>`, and make it interactive with a normal `addEventListener`.
//!
//! Style changes after creation use `setStyleField`; `setStyle` replaces the
//! inline style and would drop the width computed here.

const dom = @import("../dom/dom.zig");
const style = @import("../style/style.zig");
const text_width = @import("../text_width.zig");

pub const Icon = struct {
    /// Creates the icon span for `text` and appends it to `parent`.
    ///
    /// `value` carries the caller's paint and placement; the cell width and
    /// the single-row height are computed here. A span with `display: block`
    /// behaves like a div, so no separate element kind is needed.
    pub fn create(parent: *dom.Node, text: []const u8, value: style.Style) !*dom.Node {
        const doc = parent.ownerDocument();
        const node = try doc.createElement(.span);
        var computed = value;
        const cells = @max(text_width.iconWidth(text), 1);
        computed.width = .{ .cells = @floatFromInt(cells) };
        if (computed.height == null) computed.height = .{ .cells = 1 };
        if (computed.display == null) computed.display = .inline_block;
        if (computed.white_space == null) computed.white_space = .pre;
        if (computed.flex_shrink == null) computed.flex_shrink = 0;
        try node.setStyle(computed);
        _ = try node.appendChild(try doc.createText(text));
        _ = try parent.appendChild(node);
        return node;
    }
};
