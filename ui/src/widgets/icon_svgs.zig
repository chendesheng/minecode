//! Unicode-to-SVG icon table for `ui.Icon` in native GUI mode.
//!
//! Maps Codicon / Nerd Font Private Use Area codepoints to crisp 16x16 vector
//! SVG bodies rendered at 2x Retina (32x32) via LunaSVG so `ui.Icon` works
//! identically in TUI (Unicode glyph) and GUI (inline SVG texture) without
//! depending on installed system icon fonts.

const std = @import("std");
const style = @import("../style/style.zig");

const SvgEntry = struct {
    codepoint: u21,
    body: []const u8,
};

// Every SVG body uses the 16x16 coordinate space and inherits `stroke="rgb(...)"`
// from the outer `<svg>` wrapper; elements that need a solid fill use `fill="rgb(R,G,B)"`
// via the `{C}` token substituted by `renderDataUrl`.
const entries = [_]SvgEntry{
    // add / plus
    .{
        .codepoint = 0xEA60,
        .body = "<path d='M8 3v10M3 8h10'/>",
    },
    // repo (book with spine and bookmark)
    .{
        .codepoint = 0xEA62,
        .body = "<path d='M3.5 2.5h8.5a1 1 0 0 1 1 1v9a1 1 0 0 1-1 1H4.5a1.5 1.5 0 0 1-1.5-1.5V4a1.5 1.5 0 0 1 .5-1.5Z'/><path d='M3.5 11.5H13'/><path d='M6 2.5v4l1.5-1 1.5 1v-4'/>",
    },
    // warning
    .{
        .codepoint = 0xEA6C,
        .body = "<path d='M8 2.2 14 13H2L8 2.2Z'/><path d='M8 6v3.5'/><circle cx='8' cy='11.3' r='0.7' fill='{C}' stroke='none'/>",
    },
    // search
    .{
        .codepoint = 0xEA6D,
        .body = "<circle cx='7' cy='7' r='4.2'/><path d='M10.2 10.2 13.6 13.6'/>",
    },
    // edit (pencil)
    .{
        .codepoint = 0xEA73,
        .body = "<path d='M11.2 2.4 13.6 4.8 5.4 13H3v-2.4l8.2-8.2Z'/><path d='M9.6 4 12 6.4'/>",
    },
    // info
    .{
        .codepoint = 0xEA74,
        .body = "<circle cx='8' cy='8' r='5.8'/><path d='M8 7.5V11'/><circle cx='8' cy='5.2' r='0.75' fill='{C}' stroke='none'/>",
    },
    // close
    .{
        .codepoint = 0xEA76,
        .body = "<path d='M4 4l8 8M12 4l-8 8'/>",
    },
    // sync
    .{
        .codepoint = 0xEA77,
        .body = "<path d='M12.6 6.2A5 5 0 0 0 4 4.8'/><path d='M12.8 3.2v3.2H9.6'/><path d='M3.4 9.8A5 5 0 0 0 12 11.2'/><path d='M3.2 12.8V9.6h3.2'/>",
    },
    // file
    .{
        .codepoint = 0xEA7B,
        .body = "<path d='M4 2.2h5.2L12.5 5.5v8.3H4V2.2Z'/><path d='M9.2 2.2v3.3h3.3'/>",
    },
    // ellipsis
    .{
        .codepoint = 0xEA7C,
        .body = "<circle cx='3.5' cy='8' r='1.1' fill='{C}' stroke='none'/><circle cx='8' cy='8' r='1.1' fill='{C}' stroke='none'/><circle cx='12.5' cy='8' r='1.1' fill='{C}' stroke='none'/>",
    },
    // trash
    .{
        .codepoint = 0xEA81,
        .body = "<path d='M3 4.5h10M6 4.5V3h4v1.5M4.5 4.5l.6 8.8h5.8l.6-8.8M6.8 7v4M9.2 7v4'/>",
    },
    // folder
    .{
        .codepoint = 0xEA83,
        .body = "<path d='M2.2 4a1 1 0 0 1 1-1h3.2l1.4 1.6h5a1 1 0 0 1 1 1V12a1 1 0 0 1-1 1H3.2a1 1 0 0 1-1-1V4Z'/>",
    },
    // terminal
    .{
        .codepoint = 0xEA85,
        .body = "<rect x='2' y='3' width='12' height='10' rx='1.5'/><path d='M4.8 6.2 7 8l-2.2 1.8M8.2 10h3'/>",
    },
    // error
    .{
        .codepoint = 0xEA87,
        .body = "<circle cx='8' cy='8' r='5.8'/><path d='M5.8 5.8l4.4 4.4M10.2 5.8l-4.4 4.4'/>",
    },
    // folder-opened
    .{
        .codepoint = 0xEA9A,
        .body = "<path d='M2.2 4a1 1 0 0 1 1-1h3.1l1.3 1.5h4.6a1 1 0 0 1 1 1v1.2H4.2L2.4 12.2V4Z'/><path d='M2.4 12.2 4.2 6.7h9.8l-1.6 5.5a.8.8 0 0 1-.8.6H3a.7.7 0 0 1-.6-.6Z'/>",
    },
    // bell
    .{
        .codepoint = 0xEAA2,
        .body = "<path d='M8 2.2a3.8 3.8 0 0 0-3.8 3.8v2.6L2.8 11h10.4l-1.4-2.4V6A3.8 3.8 0 0 0 8 2.2Z'/><path d='M6.5 11.4a1.6 1.6 0 0 0 3 0'/>",
    },
    // case-sensitive (vector Aa)
    .{
        .codepoint = 0xEAB1,
        .body = "<path d='M2.2 12 4.9 4.2 7.6 12M3.2 9.5h3.4'/><path d='M13.3 12V8.2c0-1.2-.8-1.9-2-1.9-.8 0-1.5.3-1.9.8'/><path d='M13.3 9.2h-2.1c-1 0-1.7.6-1.7 1.4s.7 1.4 1.6 1.4c1 0 1.8-.5 2.2-1.2'/>",
    },
    // check
    .{
        .codepoint = 0xEAB2,
        .body = "<path d='M3 8.5 6.4 11.8 13.2 4.4'/>",
    },
    // chevron-down
    .{
        .codepoint = 0xEAB4,
        .body = "<path d='M4 6l4 4 4-4'/>",
    },
    // chevron-left
    .{
        .codepoint = 0xEAB5,
        .body = "<path d='M10 4 6 8l4 4'/>",
    },
    // chevron-right
    .{
        .codepoint = 0xEAB6,
        .body = "<path d='M6 4l4 4-4 4'/>",
    },
    // chevron-up
    .{
        .codepoint = 0xEAB7,
        .body = "<path d='M4 10l4-4 4 4'/>",
    },
    // cloud-upload
    .{
        .codepoint = 0xEAC3,
        .body = "<path d='M5 11.5H4a2.6 2.6 0 0 1-.4-5.1A4.2 4.2 0 0 1 11.7 5.5 2.7 2.7 0 0 1 12 11.5h-1'/><path d='M8 13.5V7.8M5.8 9.8 8 7.5l2.2 2.3'/>",
    },
    // gear
    .{
        .codepoint = 0xEAF8,
        .body = "<circle cx='8' cy='8' r='2.3'/><path d='M8 2.2v1.6M8 12.2v1.6M2.2 8h1.6M12.2 8h1.6M3.9 3.9l1.1 1.1M11 11l1.1 1.1M12.1 3.9 11 5M5 11l-1.1 1.1'/><circle cx='8' cy='8' r='4.4'/>",
    },
    // loading
    .{
        .codepoint = 0xEB19,
        .body = "<circle cx='8' cy='8' r='5.2' opacity='0.28'/><path d='M8 2.8A5.2 5.2 0 0 1 13.2 8'/>",
    },
    // regex (vector .*)
    .{
        .codepoint = 0xEB38,
        .body = "<circle cx='3.4' cy='11.4' r='1.3' fill='{C}' stroke='none'/><path d='M10.2 3.2v6.6M7.3 4.8l5.8 3.4M13.1 4.8 7.3 8.2'/>",
    },
    // symbol-class (hierarchy nodes)
    .{
        .codepoint = 0xEB5B,
        .body = "<rect x='5.5' y='2' width='5' height='3.4' rx='0.7'/><rect x='2' y='10.6' width='4.4' height='3.4' rx='0.7'/><rect x='9.6' y='10.6' width='4.4' height='3.4' rx='0.7'/><path d='M8 5.4v2.6M4.2 10.6V8h7.6v2.6'/>",
    },
    // whole-word (vector ab + bottom bracket)
    .{
        .codepoint = 0xEB7E,
        .body = "<path d='M6.5 9.6V6.4c0-1-.7-1.6-1.7-1.6-.7 0-1.2.2-1.6.6M6.5 7.2H4.7c-.9 0-1.5.5-1.5 1.2s.6 1.2 1.4 1.2c.8 0 1.5-.4 1.9-1'/><path d='M9.2 3.2v6.4M9.2 6.8a1.9 1.9 0 1 1 0 2.6'/><path d='M2.4 11.4v1.6h11.2v-1.6'/>",
    },
    // copy
    .{
        .codepoint = 0xEBCC,
        .body = "<rect x='5.5' y='5.5' width='7.5' height='8.5' rx='1.2'/><path d='M3.8 10.5H3.2A1.2 1.2 0 0 1 2 9.3V3.2A1.2 1.2 0 0 1 3.2 2h6.1a1.2 1.2 0 0 1 1.2 1.2v.6'/>",
    },
};

pub fn svgBody(codepoint: u21) ?[]const u8 {
    for (entries) |entry| {
        if (entry.codepoint == codepoint) return entry.body;
    }
    return null;
}

pub fn hasSvg(codepoint: u21) bool {
    return svgBody(codepoint) != null;
}

/// Renders a self-contained `data:image/svg+xml,...` URL tinted with `color`
/// into `buf`, or returns null when `codepoint` has no SVG mapping or `buf`
/// is too small.
pub fn renderDataUrl(buf: []u8, codepoint: u21, color: style.Color) ?[]const u8 {
    const body = svgBody(codepoint) orelse return null;

    var color_buf: [24]u8 = undefined;
    const rgb_str = std.fmt.bufPrint(&color_buf, "rgb({d},{d},{d})", .{ color.r, color.g, color.b }) catch return null;

    var pos: usize = 0;
    const header = std.fmt.bufPrint(
        buf[pos..],
        "data:image/svg+xml,<svg xmlns='http://www.w3.org/2000/svg' width='32' height='32' viewBox='0 0 16 16' fill='none' stroke='{s}' stroke-width='1.35' stroke-linecap='round' stroke-linejoin='round'>",
        .{rgb_str},
    ) catch return null;
    pos += header.len;

    // Substitute any `{C}` tokens inside `body` with `rgb(r,g,b)`.
    var cursor: usize = 0;
    while (std.mem.indexOfPos(u8, body, cursor, "{C}")) |idx| {
        const chunk = body[cursor..idx];
        if (pos + chunk.len + rgb_str.len > buf.len) return null;
        @memcpy(buf[pos .. pos + chunk.len], chunk);
        pos += chunk.len;
        @memcpy(buf[pos .. pos + rgb_str.len], rgb_str);
        pos += rgb_str.len;
        cursor = idx + 3;
    }
    const tail = body[cursor..];
    const footer = "</svg>";
    if (pos + tail.len + footer.len > buf.len) return null;
    @memcpy(buf[pos .. pos + tail.len], tail);
    pos += tail.len;
    @memcpy(buf[pos .. pos + footer.len], footer);
    pos += footer.len;
    return buf[0..pos];
}
