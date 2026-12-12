// Standalone installed-test runner. Only terminal infrastructure crosses this
// module boundary. Minecode runs in a separate process.
pub const pty = @import("vs/platform/terminal/node/pty.zig");
pub const vt = @import("vs/workbench/contrib/terminal/browser/terminalEmulator.zig");
pub const abi = @import("terminal-vt");
