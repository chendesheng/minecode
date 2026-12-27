// Staged in the pinned Ghostty source directory. Both entry points import
// src/terminal/main.zig through this module, so Zig compiles it only once.
const std = @import("std");
const app = @import("src/main_c.zig");
const engine = @import("minecode-vt");
pub const ghostty_vt = @import("src/lib_vt.zig");

// Ghostty's macOS signpost initialization needs a root function for dladdr.
pub const ghostty_init = app.ghostty_init;

comptime {
    const Termio = @import("src/termio/Termio.zig");
    if (engine.Terminal != @FieldType(Termio, "terminal"))
        @compileError("the integrated terminal and GhosttyKit must use the same Terminal type");
}

pub const std_options: std.Options = blk: {
    var options = app.std_options;
    options.logFn = log;
    break :blk options;
};

extern "c" fn _NSGetArgc() *const c_int;

fn log(comptime level: std.log.Level, comptime scope: @EnumLiteral(), comptime format: []const u8, args: anytype) void {
    // Match src/main.zig. Only the no-argument window process initializes
    // Ghostty's global logger. PTY children log through the workbench.
    if (_NSGetArgc().* == 1) {
        app.std_options.logFn(level, scope, format, args);
    } else {
        engine.std_options.logFn(level, scope, format, args);
    }
}
