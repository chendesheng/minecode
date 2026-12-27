const std = @import("std");
const ui = @import("ui");
const desktop_main = @import("./vs/workbench/electron-browser/desktop.main.zig");
const electron_main = @import("./vs/code/electron-main/main.zig");
const tty = ui.tty;

pub const panic = tty.panic;

/// The standard library calls `root.debug.handleSegfault` for SIGSEGV, SIGBUS,
/// SIGILL and SIGFPE. A crash signal does not go through `panic`, so without
/// this hook the stack trace would be printed while the TUI still owns the
/// alternate screen and raw mode; the terminal would discard it on exit.
pub const debug = struct {
    pub fn handleSegfault(addr: ?usize, name: []const u8, opt_ctx: anytype) noreturn {
        tty.restoreTerminalForCrash();
        std.debug.defaultHandleSegfault(addr, name, opt_ctx);
    }
};

/// The TUI owns the alternate screen, so `std.log` must never use its default
/// stderr writer while the screen is active. The app routes engine diagnostics
/// (libghostty-vt's parser included) into the workbench log file instead.
pub const std_options: std.Options = .{ .logFn = @import("./vs/platform/log/common/processLog.zig").logStd };

extern fn minecode_app_main() void;

pub fn main(init: std.process.Init) !u8 {
    // Only Minecode.app links this entry point as a static library. The
    // Ghostty PTY child and CLI helpers re-enter with explicit arguments.
    const builtin = @import("builtin");
    if (comptime builtin.os.tag == .macos and builtin.output_mode == .Lib) {
        if (init.minimal.args.vector.len == 1) {
            minecode_app_main();
            return 0;
        }
    }
    return electron_main.main(init, .{
        .context = null,
        .run_window = desktop_main.runWindowFromLauncher,
    });
}
