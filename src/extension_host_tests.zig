//! Dedicated test root for Node extension-host interoperability (`test-extension-host`)
//! and gallery integration tests (`test-gallery-integration`), avoiding compilation
//! of unrelated unit-test layers from `src/tests.zig`.

comptime {
    _ = @import("./vs/workbench/test/electron-browser/extensionHostRuntime.test.zig").Tests(@import("./vs/workbench/electron-browser/terminalHost.zig").TerminalWorkbench);
    _ = @import("./vs/workbench/api/test/browser/extensionHostAdapter.test.zig").Tests(
        @import("./vs/workbench/electron-browser/terminalHost.zig").TerminalWorkbench,
        @import("./vs/editor/standalone/browser/terminalEditorView.zig").View.createHandle,
    );
    _ = @import("./vs/workbench/services/extensions/test/common/extensionHostManager.test.zig");
}
