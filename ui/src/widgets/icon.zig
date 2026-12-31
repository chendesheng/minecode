//! Self-sizing icon/label element.
//!
//! In TUI mode the terminal has no font metrics, so the UI measures the text
//! with its icon policy (`ui.text.iconWidth`, where Nerd Font/Codicon
//! private-use glyphs occupy two cells) and owns the element width. In GUI
//! mode, mapped Unicode icon glyphs render as crisp inline 2x Retina SVG
//! `<img>` children (tinted with the resolved foreground color) inside the
//! same `<span>` wrapper, so callers keep identical API, styling, and event
//! listeners across both backends.
//!
//! Style changes after creation use `setStyleField`; `setStyle` replaces the
//! inline style and would drop the width computed here.

const std = @import("std");
const dom = @import("../dom/dom.zig");
const icon_svgs = @import("icon_svgs.zig");
const image_decode = @import("../image/decode.zig");
const style = @import("../style/style.zig");
const text_width = @import("../text_width.zig");

pub const svgs = icon_svgs;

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

        if (doc.viewport.mode == .gui and image_decode.magickwand_available and doc.supportsImages()) {
            if (singleCodepoint(text)) |cp| {
                const tint = value.color orelse doc.computedStyle(parent).color orelse style.Color{ .r = 232, .g = 232, .b = 242 };
                var url_buf: [1536]u8 = undefined;
                if (icon_svgs.renderDataUrl(&url_buf, cp, tint)) |data_url| {
                    if (computed.width == null) computed.width = .{ .px = 18 };
                    if (computed.height == null) computed.height = .{ .px = 18 };
                    if (computed.display == null) computed.display = .inline_flex;
                    if (computed.align_items == null) computed.align_items = .center;
                    if (computed.justify_content == null) computed.justify_content = .center;
                    if (computed.border_radius == null and computed.background != null) {
                        computed.border_radius = style.CornerRadiiDecl.all(4);
                    }
                    if (computed.flex_shrink == null) computed.flex_shrink = 0;
                    try node.setStyle(computed);

                    const img = try doc.createElement(.img);
                    try img.setStyle(.{
                        .display = .block,
                        .width = .{ .px = 14 },
                        .height = .{ .px = 14 },
                        .flex_shrink = 0,
                    });
                    try img.setDataUrlSrc(data_url);
                    _ = try node.appendChild(img);
                    _ = try parent.appendChild(node);
                    return node;
                }
            }
        }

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

fn singleCodepoint(text: []const u8) ?u21 {
    if (text.len == 0) return null;
    const len = std.unicode.utf8ByteSequenceLength(text[0]) catch return null;
    if (len != text.len) return null;
    return std.unicode.utf8Decode(text) catch null;
}
