//! Layer test root: src/tui, src/extensions and the workbench suites instantiated with the terminal workbench.
//!
//! Registered by `zig build test`, `zig build test-tui` and
//! `zig build check-tests`. `src/tests.zig` re-exports every layer root for the
//! tools that still need one monolithic test binary (E2E and benchmarks).

comptime {
    _ = @import("./extensions/git/src/git.zig");
    _ = @import("./extensions/git/src/statusbar.zig");
    _ = @import("./extensions/git/src/commands.zig");
    _ = @import("./extensions/git/src/branchProtection.zig");
    _ = @import("./extensions/git/src/operation.zig");
    _ = @import("./extensions/git/src/uri.zig");
    _ = @import("./extensions/git/src/model.zig");
    _ = @import("./extensions/git/src/repository.zig");
    _ = @import("./extensions/git/src/quickDiffProvider.zig");
    _ = @import("./extensions/git/src/test/git.test.zig");
    _ = @import("./extensions/git/src/test/staging.test.zig");
    _ = @import("./extensions/git/src/test/util.test.zig");
    _ = @import("./tui/vscodeProfile.zig");
    _ = @import("./tui/benchmark.zig");
    _ = @import("./vs/workbench/services/views/test/browser/viewsService.test.zig").Tests(@import("./tui/workbench.zig").TerminalWorkbench, @import("./tui/editorView.zig").View.createHandle);
    _ = @import("./tui/workbench.test.zig");
    _ = @import("./tui/pasteDropHost.test.zig");
    _ = @import("./markdown_extension_tests.zig");
    _ = @import("./tui/clipboardService.zig");
    _ = @import("./tui/app.zig");
    _ = @import("./tui/tui.zig");
    _ = @import("./tui/editorView.zig");
    _ = @import("./tui/editorView.test.zig");
    _ = @import("./vs/workbench/api/browser/extensionHostAdapter.zig").Tests(@import("./tui/workbench.zig").TerminalWorkbench, @import("./tui/editorView.zig").View.createHandle);
    _ = @import("./vs/workbench/contrib/helix/test/browser/helixExtension.test.zig").Tests(@import("./tui/workbench.zig").TerminalWorkbench, @import("./tui/editorView.zig").View.createHandle);
    _ = @import("./vs/workbench/contrib/helix/test/browser/helixRuntime.test.zig").Tests(@import("./tui/workbench.zig").TerminalWorkbench, @import("./tui/editorView.zig").View.createHandle);
    _ = @import("./vs/workbench/contrib/helix/test/browser/helixWindowCassette.test.zig").Tests(@import("./tui/workbench.zig").TerminalWorkbench, @import("./tui/editorView.zig").View.createHandle);
}
comptime {
    _ = @import("./vs/workbench/contrib/vim/test/browser/vimExtension.test.zig").Tests(@import("./tui/workbench.zig").TerminalWorkbench, @import("./tui/editorView.zig").View.createHandle);
    _ = @import("./vs/workbench/contrib/vim/test/browser/vimWindowCassette.test.zig").Tests(@import("./tui/workbench.zig").TerminalWorkbench, @import("./tui/editorView.zig").View.createHandle);
    _ = @import("./vs/workbench/contrib/vim/test/browser/vimRuntime.test.zig").Tests(@import("./tui/workbench.zig").TerminalWorkbench, @import("./tui/editorView.zig").View.createHandle);
    _ = @import("./tui/extensionStateStorage.zig");
    _ = @import("./tui/secretStorage.zig");
}
