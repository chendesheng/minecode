//! Dedicated test root for Node extension-host interoperability (`test-e2e`)
//! and gallery workflow tests (`test-gallery-extensions`), avoiding compilation
//! of unrelated unit-test layers from `src/tests.zig`.

comptime {
    _ = @import("./tui/extensionHostRuntime.test.zig");
    _ = @import("./tui/hintsE2E.test.zig");
    _ = @import("./vs/workbench/api/browser/extensionHostAdapter.zig").Tests(
        @import("./tui/workbench.zig").TerminalWorkbench,
        @import("./tui/editorView.zig").View.createHandle,
    );
    _ = @import("./vs/workbench/services/extensions/test/common/extensionHostManager.test.zig");
    _ = @import("./vs/editor/common/languages/modesRegistry.zig");
}
