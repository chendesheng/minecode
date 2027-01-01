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
    // nf-md-wrap and nf-md-wrap_disabled
    .{
        .codepoint = 0xF05B6,
        .body = "<path d='M2 3h12M2 7h9a3 3 0 0 1 0 6H7m2-2-2 2 2 2M2 11h2'/>",
    },
    .{
        .codepoint = 0xF0BDF,
        .body = "<path d='M2 3h12M2 8h12m-3-3 3 3-3 3M2 13h7'/>",
    },
    // add / plus
    .{
        .codepoint = 0xEA60,
        .body = "<path d='M8 3v10M3 8h10'/>",
    },
    // lightbulb
    .{
        .codepoint = 0xEA61,
        .body = "<path d='M6 12.2h4M6.6 14h2.8M5.8 10.6c-.2-1.1-1.6-2-1.6-3.8a3.8 3.8 0 1 1 7.6 0c0 1.8-1.4 2.7-1.6 3.8H5.8Z'/>",
    },
    // repo (book with spine and bookmark)
    .{
        .codepoint = 0xEA62,
        .body = "<path d='M3.5 2.5h8.5a1 1 0 0 1 1 1v9a1 1 0 0 1-1 1H4.5a1.5 1.5 0 0 1-1.5-1.5V4a1.5 1.5 0 0 1 .5-1.5Z'/><path d='M3.5 11.5H13'/><path d='M6 2.5v4l1.5-1 1.5 1v-4'/>",
    },
    // source-control / git-branch (Nerd Font alias)
    .{
        .codepoint = 0xEA68,
        .body = "<circle cx='5' cy='3.8' r='1.6'/><circle cx='11.2' cy='5.2' r='1.6'/><circle cx='5' cy='12.2' r='1.6'/><path d='M5 5.4v5.2M11.2 6.8c0 2.4-2.2 2.4-6.2 3.2'/>",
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
    // circle-filled (dirty indicator / dot)
    .{
        .codepoint = 0xEA71,
        .body = "<circle cx='8' cy='8' r='3.6' fill='{C}' stroke='none'/>",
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
    // lock
    .{
        .codepoint = 0xEA75,
        .body = "<rect x='3.5' y='7.2' width='9' height='6.3' rx='1.2'/><path d='M5.5 7.2V5.4a2.5 2.5 0 0 1 5 0v1.8'/>",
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
    // beaker (testing)
    .{
        .codepoint = 0xEA79,
        .body = "<path d='M5.5 2.5h5M6.5 2.5v3.6L3.2 12a1.2 1.2 0 0 0 1 1.8h7.6a1.2 1.2 0 0 0 1-1.8L9.5 6.1V2.5M4.6 9.8h6.8'/>",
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
    // new-file
    .{
        .codepoint = 0xEA7F,
        .body = "<path d='M4 2.2h5.2L12.5 5.5v3.2M9.2 2.2v3.3h3.3M4 2.2v11.6h4.2'/><path d='M11.5 9.5v4.5M9.2 11.8h4.6'/>",
    },
    // new-folder
    .{
        .codepoint = 0xEA80,
        .body = "<path d='M2.2 4a1 1 0 0 1 1-1h3.2l1.4 1.6h5a1 1 0 0 1 1 1v2.6M2.2 4v8a1 1 0 0 0 1 1h4.8'/><path d='M11.5 9.5v4.5M9.2 11.8h4.6'/>",
    },
    // trash
    .{
        .codepoint = 0xEA81,
        .body = "<path d='M3 4.5h10M6 4.5V3h4v1.5M4.5 4.5l.6 8.8h5.8l.6-8.8M6.8 7v4M9.2 7v4'/>",
    },
    // history
    .{
        .codepoint = 0xEA82,
        .body = "<path d='M3.2 8a4.8 4.8 0 1 0 1.4-3.4L3 6.2M3 3.2v3h3M8 5.2v3l2 1.4'/>",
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
    // symbol-variable
    .{
        .codepoint = 0xEA88,
        .body = "<path d='M2.5 5.5 8 2.8l5.5 2.7v5L8 13.2l-5.5-2.7v-5Z'/><path d='M2.5 5.5 8 8.2l5.5-2.7M8 8.2v5'/>",
    },
    // symbol-module / namespace
    .{
        .codepoint = 0xEA8B,
        .body = "<path d='M5.5 3C4 3 4 4.2 4 5.5S3.2 8 2.5 8c.7 0 1.5 1.2 1.5 2.5S4 13 5.5 13M10.5 3C12 3 12 4.2 12 5.5S12.8 8 13.5 8c-.7 0-1.5 1.2-1.5 2.5S12 13 10.5 13'/>",
    },
    // symbol-method / function
    .{
        .codepoint = 0xEA8C,
        .body = "<path d='M8 2.4 13.2 5.2v5.6L8 13.6 2.8 10.8V5.2L8 2.4Z'/><path d='M2.8 5.2 8 8l5.2-2.8M8 8v5.6'/>",
    },
    // symbol-struct
    .{
        .codepoint = 0xEA91,
        .body = "<rect x='2.5' y='2.8' width='11' height='4' rx='0.8'/><rect x='2.5' y='9.2' width='4.5' height='4' rx='0.8'/><rect x='9' y='9.2' width='4.5' height='4' rx='0.8'/>",
    },
    // symbol-enum
    .{
        .codepoint = 0xEA95,
        .body = "<rect x='2.5' y='2.8' width='11' height='3.2' rx='0.7'/><path d='M4.5 9h7M4.5 12h7'/>",
    },
    // arrow-down
    .{
        .codepoint = 0xEA9A,
        .body = "<path d='M8 3v10M4 9l4 4 4-4'/>",
    },
    // arrow-left
    .{
        .codepoint = 0xEA9B,
        .body = "<path d='M13 8H3M7 4 3 8l4 4'/>",
    },
    // arrow-right
    .{
        .codepoint = 0xEA9C,
        .body = "<path d='M3 8h10M9 4l4 4-4 4'/>",
    },
    // arrow-up
    .{
        .codepoint = 0xEAA1,
        .body = "<path d='M8 13V3M4 7l4-4 4 4'/>",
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
    // checklist
    .{
        .codepoint = 0xEAB3,
        .body = "<path d='M2.5 4.8 4 6.3 6.5 3.5M8.5 5h5M2.5 10.8 4 12.3 6.5 9.5M8.5 11h5'/>",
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
    // circle-outline
    .{
        .codepoint = 0xEABC,
        .body = "<circle cx='8' cy='8' r='4.5'/>",
    },
    // clear-all
    .{
        .codepoint = 0xEABF,
        .body = "<path d='M3 4.5h10M5 8h8M7 11.5h6'/>",
    },
    // cloud-upload
    .{
        .codepoint = 0xEAC3,
        .body = "<path d='M5 11.5H4a2.6 2.6 0 0 1-.4-5.1A4.2 4.2 0 0 1 11.7 5.5 2.7 2.7 0 0 1 12 11.5h-1'/><path d='M8 13.5V7.8M5.8 9.8 8 7.5l2.2 2.3'/>",
    },
    // collapse-all
    .{
        .codepoint = 0xEAC5,
        .body = "<rect x='2.5' y='5' width='8.5' height='8.5' rx='1'/><path d='M5 5V3.5a1 1 0 0 1 1-1h6.5a1 1 0 0 1 1 1V10a1 1 0 0 1-1 1H11'/><path d='M4.8 9.2h4'/>",
    },
    // debug-start / play
    .{
        .codepoint = 0xEAD3,
        .body = "<path d='M4.5 3.2 12.5 8l-8 4.8V3.2Z'/>",
    },
    // debug-stop
    .{
        .codepoint = 0xEAD7,
        .body = "<rect x='3.5' y='3.5' width='9' height='9' rx='1'/>",
    },
    // exclude
    .{
        .codepoint = 0xEAE5,
        .body = "<circle cx='8' cy='8' r='5.5'/><path d='M5.2 8h5.6'/>",
    },
    // extensions (4-block grid, upper-right detached like VS Code)
    .{
        .codepoint = 0xEAE6,
        .body = "<rect x='2.2' y='2.8' width='4.4' height='4.4' rx='0.6'/><rect x='2.2' y='8.8' width='4.4' height='4.4' rx='0.6'/><rect x='8.2' y='8.8' width='4.4' height='4.4' rx='0.6'/><rect x='9.2' y='2.2' width='4.2' height='4.2' rx='0.6'/>",
    },
    // files (Explorer activity bar icon)
    .{
        .codepoint = 0xEAF0,
        .body = "<path d='M5.5 2.2h4.6L13 5.1v7.2H5.5V2.2Z'/><path d='M10.1 2.2v2.9H13'/><path d='M3 5v8.8h6.8'/>",
    },
    // filter
    .{
        .codepoint = 0xEAF1,
        .body = "<path d='M2.5 3.5h11l-4.2 4.8v4.2l-2.6-1.3V8.3L2.5 3.5Z'/>",
    },
    // folder-opened
    .{
        .codepoint = 0xEAF7,
        .body = "<path d='M2.2 4a1 1 0 0 1 1-1h3.1l1.3 1.5h4.6a1 1 0 0 1 1 1v1.2H4.2L2.4 12.2V4Z'/><path d='M2.4 12.2 4.2 6.7h9.8l-1.6 5.5a.8.8 0 0 1-.8.6H3a.7.7 0 0 1-.6-.6Z'/>",
    },
    // gear
    .{
        .codepoint = 0xEAF8,
        .body = "<circle cx='8' cy='8' r='2.3'/><path d='M8 2.2v1.6M8 12.2v1.6M2.2 8h1.6M12.2 8h1.6M3.9 3.9l1.1 1.1M11 11l1.1 1.1M12.1 3.9 11 5M5 11l-1.1 1.1'/><circle cx='8' cy='8' r='4.4'/>",
    },
    // git-compare
    .{
        .codepoint = 0xEAFD,
        .body = "<circle cx='4.5' cy='4' r='1.5'/><circle cx='11.5' cy='12' r='1.5'/><path d='M4.5 5.5v6.5M11.5 10.5V4M9 4h2.5M7 12H4.5'/>",
    },
    // issues
    .{
        .codepoint = 0xEB0C,
        .body = "<circle cx='8' cy='8' r='5.6'/><circle cx='8' cy='8' r='1.5' fill='{C}' stroke='none'/>",
    },
    // loading
    .{
        .codepoint = 0xEB19,
        .body = "<circle cx='8' cy='8' r='5.2' opacity='0.28'/><path d='M8 2.8A5.2 5.2 0 0 1 13.2 8'/>",
    },
    // markdown
    .{
        .codepoint = 0xEB1D,
        .body = "<rect x='2' y='3.5' width='12' height='9' rx='1.2'/><path d='M4.2 10V6l2 2.2L8.2 6v4M11.2 6v4M9.8 8.6l1.4 1.4 1.4-1.4'/>",
    },
    // open-preview
    .{
        .codepoint = 0xEB28,
        .body = "<rect x='2.2' y='2.8' width='11.6' height='10.4' rx='1.2'/><path d='M8 2.8v10.4M10 6.5h2M10 9.5h2'/>",
    },
    // pin
    .{
        .codepoint = 0xEB2B,
        .body = "<path d='M6 3h4l-.6 3.5L11.5 8v1.2H4.5V8l2.1-1.5L6 3ZM8 9.2V13.5'/>",
    },
    // play / run
    .{
        .codepoint = 0xEB2C,
        .body = "<path d='M4.5 3.2 12.5 8l-8 4.8V3.2Z'/>",
    },
    // preserve-case (AB)
    .{
        .codepoint = 0xEB2E,
        .body = "<path d='M2.2 11.8 4.8 4.4 7.4 11.8M3.1 9.4h3.4M9.4 11.8V4.4h2.2a1.7 1.7 0 0 1 0 3.4H9.4M9.4 7.8h2.5a1.9 1.9 0 0 1 0 4H9.4'/>",
    },
    // refresh
    .{
        .codepoint = 0xEB37,
        .body = "<path d='M12.8 8a4.8 4.8 0 1 1-1.4-3.4L13 6.2M13 3v3.2H9.8'/>",
    },
    // regex (vector .*)
    .{
        .codepoint = 0xEB38,
        .body = "<circle cx='3.4' cy='11.4' r='1.3' fill='{C}' stroke='none'/><path d='M10.2 3.2v6.6M7.3 4.8l5.8 3.4M13.1 4.8 7.3 8.2'/>",
    },
    // replace-all
    .{
        .codepoint = 0xEB3C,
        .body = "<rect x='2.2' y='2.5' width='5' height='5' rx='0.8'/><rect x='8.8' y='8.5' width='5' height='5' rx='0.8'/><path d='M8.8 4.5h3v2.5M7.2 11.5h-3V9'/>",
    },
    // replace
    .{
        .codepoint = 0xEB3D,
        .body = "<rect x='2.5' y='3' width='5.2' height='5.2' rx='0.8'/><rect x='8.3' y='7.8' width='5.2' height='5.2' rx='0.8'/><path d='M9.5 4.2h2.8v2.5'/>",
    },
    // settings-gear
    .{
        .codepoint = 0xEB51,
        .body = "<circle cx='8' cy='8' r='2.3'/><path d='M8 2.2v1.6M8 12.2v1.6M2.2 8h1.6M12.2 8h1.6M3.9 3.9l1.1 1.1M11 11l1.1 1.1M12.1 3.9 11 5M5 11l-1.1 1.1'/><circle cx='8' cy='8' r='4.4'/>",
    },
    // split-horizontal
    .{
        .codepoint = 0xEB56,
        .body = "<rect x='2.2' y='2.8' width='11.6' height='10.4' rx='1.2'/><path d='M8 2.8v10.4'/>",
    },
    // symbol-class (hierarchy nodes)
    .{
        .codepoint = 0xEB5B,
        .body = "<rect x='5.5' y='2' width='5' height='3.4' rx='0.7'/><rect x='2' y='10.6' width='4.4' height='3.4' rx='0.7'/><rect x='9.6' y='10.6' width='4.4' height='3.4' rx='0.7'/><path d='M8 5.4v2.6M4.2 10.6V8h7.6v2.6'/>",
    },
    // symbol-constant
    .{
        .codepoint = 0xEB5D,
        .body = "<rect x='2.5' y='3' width='11' height='10' rx='1.2'/><path d='M5 6.5h6M5 9.5h6'/>",
    },
    // symbol-field
    .{
        .codepoint = 0xEB5F,
        .body = "<path d='M2.5 5.5 8 2.8l5.5 2.7v5L8 13.2l-5.5-2.7v-5Z'/><path d='M2.5 5.5 8 8.2l5.5-2.7'/>",
    },
    // symbol-file
    .{
        .codepoint = 0xEB60,
        .body = "<path d='M4 2.2h5.2L12.5 5.5v8.3H4V2.2Z'/><path d='M9.2 2.2v3.3h3.3'/>",
    },
    // symbol-interface
    .{
        .codepoint = 0xEB61,
        .body = "<circle cx='4.5' cy='8' r='2'/><circle cx='11.5' cy='8' r='2'/><path d='M6.5 8h3'/>",
    },
    // symbol-property
    .{
        .codepoint = 0xEB65,
        .body = "<path d='M10.5 3.5a2.8 2.8 0 0 0-3.2 3.2L3.2 10.8a1.2 1.2 0 0 0 1.7 1.7l4.1-4.1a2.8 2.8 0 0 0 3.2-3.2L10.8 6.6 9.4 5.2l1.1-1.7Z'/>",
    },
    // whole-word (vector ab + bottom bracket)
    .{
        .codepoint = 0xEB7E,
        .body = "<path d='M6.5 9.6V6.4c0-1-.7-1.6-1.7-1.6-.7 0-1.2.2-1.6.6M6.5 7.2H4.7c-.9 0-1.5.5-1.5 1.2s.6 1.2 1.4 1.2c.8 0 1.5-.4 1.9-1'/><path d='M9.2 3.2v6.4M9.2 6.8a1.9 1.9 0 1 1 0 2.6'/><path d='M2.4 11.4v1.6h11.2v-1.6'/>",
    },
    // list-flat
    .{
        .codepoint = 0xEB84,
        .body = "<path d='M3 4.2h10M3 8h10M3 11.8h10'/>",
    },
    // list-selection
    .{
        .codepoint = 0xEB85,
        .body = "<path d='M2.5 4.2h11M2.5 8h8M2.5 11.8h5.5'/>",
    },
    // list-tree
    .{
        .codepoint = 0xEB86,
        .body = "<path d='M3 4h10M5.5 8h7.5M5.5 12h7.5M3.5 4v8h2'/>",
    },
    // debug-alt
    .{
        .codepoint = 0xEB91,
        .body = "<path d='M5 3.2 12 8 5 12.8V3.2Z'/><circle cx='3.4' cy='11.8' r='1.1'/>",
    },
    // expand-all
    .{
        .codepoint = 0xEB95,
        .body = "<rect x='2.5' y='5' width='8.5' height='8.5' rx='1'/><path d='M5 5V3.5a1 1 0 0 1 1-1h6.5a1 1 0 0 1 1 1V10a1 1 0 0 1-1 1H11'/><path d='M4.8 9.2h4M6.8 7.2v4'/>",
    },
    // account
    .{
        .codepoint = 0xEB99,
        .body = "<circle cx='8' cy='5.5' r='2.5'/><path d='M3.2 13.2a4.8 4.8 0 0 1 9.6 0'/>",
    },
    // bell-dot
    .{
        .codepoint = 0xEB9A,
        .body = "<path d='M8 2.2a3.8 3.8 0 0 0-3.8 3.8v2.6L2.8 11h10.4l-1.4-2.4V6A3.8 3.8 0 0 0 8 2.2Z'/><path d='M6.5 11.4a1.6 1.6 0 0 0 3 0'/><circle cx='12.4' cy='3.6' r='1.6' fill='{C}' stroke='none'/>",
    },
    // run-all
    .{
        .codepoint = 0xEB9E,
        .body = "<path d='M3 3.5 8.5 8 3 12.5V3.5ZM8.5 3.5 14 8l-5.5 4.5'/>",
    },
    // pinned
    .{
        .codepoint = 0xEBA0,
        .body = "<path d='M6 3h4l-.6 3.5L11.5 8v1.2H4.5V8l2.1-1.5L6 3Z' fill='{C}'/><path d='M8 9.2V13.5'/>",
    },
    // pass
    .{
        .codepoint = 0xEBA4,
        .body = "<circle cx='8' cy='8' r='5.6'/><path d='M5.4 8.2 7.2 10 10.8 6.2'/>",
    },
    // copy
    .{
        .codepoint = 0xEBCC,
        .body = "<rect x='5.5' y='5.5' width='7.5' height='8.5' rx='1.2'/><path d='M3.8 10.5H3.2A1.2 1.2 0 0 1 2 9.3V3.2A1.2 1.2 0 0 1 3.2 2h6.1a1.2 1.2 0 0 1 1.2 1.2v.6'/>",
    },
    // layers (Outline activity bar icon)
    .{
        .codepoint = 0xEBD2,
        .body = "<path d='M8 2.6 13.4 5.5 8 8.4 2.6 5.5 8 2.6Z'/><path d='M2.6 8.3 8 11.2l5.4-2.9M2.6 11 8 13.8 13.4 11'/>",
    },
    // git-branch (Codicon U+EC6F)
    .{
        .codepoint = 0xEC6F,
        .body = "<circle cx='5' cy='3.8' r='1.6'/><circle cx='11.2' cy='5.2' r='1.6'/><circle cx='5' cy='12.2' r='1.6'/><path d='M5 5.4v5.2M11.2 6.8c0 2.4-2.2 2.4-6.2 3.2'/>",
    },
    // Seti folder & default file icons used in Explorer/Tabs
    .{
        .codepoint = 0xE613,
        .body = "<path d='M2.2 4a1 1 0 0 1 1-1h3.2l1.4 1.6h5a1 1 0 0 1 1 1V12a1 1 0 0 1-1 1H3.2a1 1 0 0 1-1-1V4Z'/>",
    },
    .{
        .codepoint = 0xE64E,
        .body = "<path d='M4 2.2h5.2L12.5 5.5v8.3H4V2.2Z'/><path d='M9.2 2.2v3.3h3.3'/>",
    },
    // Non-ASCII Unicode fallback icon glyphs used when no product icon theme overrides them
    .{
        .codepoint = 0x00D7, // × close
        .body = "<path d='M4 4l8 8M12 4l-8 8'/>",
    },
    .{
        .codepoint = 0x2026, // … ellipsis
        .body = "<circle cx='3.5' cy='8' r='1.1' fill='{C}' stroke='none'/><circle cx='8' cy='8' r='1.1' fill='{C}' stroke='none'/><circle cx='12.5' cy='8' r='1.1' fill='{C}' stroke='none'/>",
    },
    .{
        .codepoint = 0x203A, // › chevron-right
        .body = "<path d='M6 4l4 4-4 4'/>",
    },
    .{
        .codepoint = 0x2139, // ℹ info
        .body = "<circle cx='8' cy='8' r='5.8'/><path d='M8 7.5V11'/><circle cx='8' cy='5.2' r='0.75' fill='{C}' stroke='none'/>",
    },
    .{
        .codepoint = 0x2304, // ⌄ chevron-down
        .body = "<path d='M4 6l4 4 4-4'/>",
    },
    .{
        .codepoint = 0x2387, // ⎇ git-branch fallback
        .body = "<circle cx='5' cy='3.8' r='1.6'/><circle cx='11.2' cy='5.2' r='1.6'/><circle cx='5' cy='12.2' r='1.6'/><path d='M5 5.4v5.2M11.2 6.8c0 2.4-2.2 2.4-6.2 3.2'/>",
    },
    .{
        .codepoint = 0x25A3, // ▣ repo fallback
        .body = "<path d='M3.5 2.5h8.5a1 1 0 0 1 1 1v9a1 1 0 0 1-1 1H4.5a1.5 1.5 0 0 1-1.5-1.5V4a1.5 1.5 0 0 1 .5-1.5Z'/><path d='M3.5 11.5H13'/><path d='M6 2.5v4l1.5-1 1.5 1v-4'/>",
    },
    .{
        .codepoint = 0x25B8, // ▸ chevron-right fallback
        .body = "<path d='M6 4l4 4-4 4'/>",
    },
    .{
        .codepoint = 0x25BE, // ▾ chevron-down fallback
        .body = "<path d='M4 6l4 4 4-4'/>",
    },
    .{
        .codepoint = 0x25CF, // ● circle-filled dirty fallback
        .body = "<circle cx='8' cy='8' r='3.6' fill='{C}' stroke='none'/>",
    },
    .{
        .codepoint = 0x2699, // ⚙ gear fallback
        .body = "<circle cx='8' cy='8' r='2.3'/><path d='M8 2.2v1.6M8 12.2v1.6M2.2 8h1.6M12.2 8h1.6M3.9 3.9l1.1 1.1M11 11l1.1 1.1M12.1 3.9 11 5M5 11l-1.1 1.1'/><circle cx='8' cy='8' r='4.4'/>",
    },
    .{
        .codepoint = 0x26A0, // ⚠ warning fallback
        .body = "<path d='M8 2.2 14 13H2L8 2.2Z'/><path d='M8 6v3.5'/><circle cx='8' cy='11.3' r='0.7' fill='{C}' stroke='none'/>",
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
