// Entry point for the desktop application. Mirrors the upstream
// `src/vs/code/electron-main/main.ts` role: it delegates to the desktop app
// with the native window launcher supplied by the executable host. Process
// logging and crash hooks stay in `src/main.zig`.
const std = @import("std");
const app = @import("app.zig");

pub fn main(init: std.process.Init, launcher: app.Launcher) !u8 {
    return app.main(init, launcher);
}
