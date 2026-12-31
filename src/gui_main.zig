// Native GUI desktop entry point (`minecode-gui`).
//
// Shares the CLI argument, profile, logging, and reload orchestration in
// `src/vs/code/electron-main/main.zig`, launching the workbench on `ui.GuiHost`
// instead of a terminal session.
const std = @import("std");
const desktop_main = @import("./vs/workbench/electron-browser/desktop.main.zig");
const electron_main = @import("./vs/code/electron-main/main.zig");

/// Route engine diagnostics (including libghostty-vt) into the workbench log
/// file so GUI launches keep the same structured log output as the TUI.
pub const std_options: std.Options = .{ .logFn = @import("./vs/platform/log/common/processLog.zig").logStd };

pub fn main(init: std.process.Init) !u8 {
    return electron_main.main(init, .{
        .context = null,
        .run_window = desktop_main.runGuiWindowFromLauncher,
    });
}
