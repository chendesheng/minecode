//! Layer test root: src/tui, src/extensions and the workbench suites instantiated with the terminal workbench.
//!
//! Registered by `zig build test`, `zig build test-tui` and
//! `zig build check-tests`. `src/tests.zig` re-exports every layer root for the
//! benchmarks that still need one monolithic test binary.

comptime {
    _ = @import("./extensions/git-base/src/test/foldingProvider.test.zig");
    _ = @import("./extensions/git/src/git.zig");
    _ = @import("./extensions/git/src/actionButton.zig");
    _ = @import("./extensions/git/src/statusbar.zig");
    _ = @import("./extensions/git/src/commands.zig");
    _ = @import("./extensions/git/src/branchProtection.zig");
    _ = @import("./extensions/git/src/operation.zig");
    _ = @import("./extensions/git/src/uri.zig");
    _ = @import("./extensions/git/src/model.zig");
    _ = @import("./extensions/git/src/repository.zig");
    _ = @import("./extensions/git/src/quickDiffProvider.zig");
    _ = @import("./extensions/git/src/test/git.test.zig");
    _ = @import("./extensions/git/src/test/smoke.test.zig").Tests(@import("./vs/workbench/electron-browser/terminalHost.zig"), @import("./vs/editor/standalone/browser/terminalEditorView.zig").View.createWorkbenchHandle, @import("./tui/gitTestFixture.zig"), @import("./tui/windowTestFixture.zig"));
    _ = @import("./extensions/git/src/test/staging.test.zig");
    _ = @import("./extensions/git/src/test/util.test.zig");
    _ = @import("./tui/benchmark.zig");
    _ = @import("./vs/workbench/services/views/test/browser/viewsService.test.zig").Tests(@import("./vs/workbench/electron-browser/terminalHost.zig").TerminalWorkbench, @import("./vs/editor/standalone/browser/terminalEditorView.zig").View.createHandle);
    _ = @import("./vs/workbench/services/configuration/test/browser/configurationService.test.zig").MountedTests(@import("./vs/workbench/electron-browser/terminalHost.zig"), @import("./vs/editor/standalone/browser/terminalEditorView.zig").View.createWorkbenchHandle, @import("./tui/windowTestFixture.zig"));
    _ = @import("./vs/workbench/contrib/mergeEditor/test/browser/mergeEditorSession.test.zig").MountedTests(@import("./vs/workbench/electron-browser/terminalHost.zig").TerminalWorkbench, @import("./vs/editor/standalone/browser/terminalEditorView.zig").View.createWorkbenchHandle);
    _ = @import("./vs/workbench/contrib/testing/test/browser/testingExplorerView.test.zig").Tests(@import("./vs/workbench/electron-browser/terminalHost.zig").TerminalWorkbench, @import("./vs/editor/standalone/browser/terminalEditorView.zig").View.createWorkbenchHandle);
    _ = @import("./vs/workbench/test/browser/notificationsList.test.zig").Tests(@import("./vs/workbench/electron-browser/terminalHost.zig").TerminalWorkbench, @import("./vs/editor/standalone/browser/terminalEditorView.zig").View.createWorkbenchHandle);
    _ = @import("./vs/workbench/test/browser/parts/statusbar/statusbarItem.test.zig").Tests(@import("./vs/workbench/electron-browser/terminalHost.zig").TerminalWorkbench, @import("./vs/editor/standalone/browser/terminalEditorView.zig").View.createWorkbenchHandle);
    _ = @import("./vs/workbench/services/editor/test/browser/modalEditorGroup.test.zig").Tests(@import("./vs/workbench/electron-browser/terminalHost.zig").TerminalWorkbench, @import("./vs/editor/standalone/browser/terminalEditorView.zig").View.createWorkbenchHandle);
    _ = @import("./vs/workbench/services/editor/test/browser/editorService.test.zig").Tests(@import("./vs/workbench/electron-browser/terminalHost.zig").TerminalWorkbench, @import("./vs/editor/standalone/browser/terminalEditorView.zig").View.createWorkbenchHandle);
    _ = @import("./vs/workbench/contrib/preferences/test/browser/settingsEditor2.test.zig").Tests(@import("./vs/workbench/electron-browser/terminalHost.zig"), @import("./vs/editor/standalone/browser/terminalEditorView.zig").View.createWorkbenchHandle);
    _ = @import("./vs/workbench/contrib/preferences/test/browser/preferencesContribution.test.zig").Tests(@import("./vs/workbench/electron-browser/terminalHost.zig"), @import("./vs/editor/standalone/browser/terminalEditorView.zig").View.createWorkbenchHandle);
    _ = @import("./extensions/markdown-language-features/src/test/preview.test.zig").Tests(@import("./vs/workbench/electron-browser/terminalHost.zig"), @import("./vs/editor/standalone/browser/terminalEditorView.zig").View.createWorkbenchHandle);
    _ = @import("./vs/workbench/contrib/multiDiffEditor/test/browser/scmMultiDiffSourceResolver.test.zig").MountedTests(@import("./vs/workbench/electron-browser/terminalHost.zig"), @import("./vs/editor/standalone/browser/terminalEditorView.zig").View.createWorkbenchHandle, @import("./tui/windowTestFixture.zig"), @import("./tui/gitTestFixture.zig"));
    _ = @import("./vs/workbench/contrib/multiDiffEditor/test/browser/multiDiffEditorInput.test.zig").MountedTests(@import("./vs/workbench/electron-browser/terminalHost.zig"), @import("./vs/editor/standalone/browser/terminalEditorView.zig").View.createWorkbenchHandle);
    _ = @import("./vs/workbench/contrib/multiDiffEditor/test/browser/multiDiffEditorWithFileList.test.zig").MountedTests(@import("./vs/workbench/electron-browser/terminalHost.zig"), @import("./vs/editor/standalone/browser/terminalEditorView.zig").View.createWorkbenchHandle, @import("./tui/windowTestFixture.zig"));
    _ = @import("./vs/workbench/contrib/multiDiffEditor/test/browser/multiDiffEditorLayoutDebug.test.zig").MountedTests(@import("./vs/workbench/electron-browser/terminalHost.zig"), @import("./vs/editor/standalone/browser/terminalEditorView.zig").View.createWorkbenchHandle);
    _ = @import("./vs/workbench/test/browser/parts/editor/diffEditorCommandsService.test.zig").MountedTests(@import("./vs/workbench/electron-browser/terminalHost.zig"), @import("./vs/editor/standalone/browser/terminalEditorView.zig").View.createWorkbenchHandle, @import("./tui/windowTestFixture.zig"), @import("./tui/gitTestFixture.zig"));
    _ = @import("./vs/workbench/contrib/mediaPreview/test/browser/imagePreviewEditor.test.zig").MountedTests(@import("./vs/workbench/electron-browser/terminalHost.zig"), @import("./vs/editor/standalone/browser/terminalEditorView.zig").View.createWorkbenchHandle);
    _ = @import("./vs/workbench/contrib/mediaPreview/test/browser/imageViewer.test.zig").MountedTests(@import("./vs/workbench/electron-browser/terminalHost.zig"), @import("./vs/editor/standalone/browser/terminalEditorView.zig").View.createWorkbenchHandle);
    _ = @import("./vs/workbench/contrib/mediaPreview/test/browser/mediaPreviewEditorInputs.test.zig").MountedTests(@import("./vs/workbench/electron-browser/terminalHost.zig"), @import("./vs/editor/standalone/browser/terminalEditorView.zig").View.createWorkbenchHandle);
    _ = @import("./vs/workbench/services/editor/test/browser/editorGroupsService.test.zig").Tests(@import("./vs/workbench/electron-browser/terminalHost.zig"), @import("./vs/editor/standalone/browser/terminalEditorView.zig").View.createWorkbenchHandle, @import("./tui/windowTestFixture.zig"));
    _ = @import("./vs/workbench/test/browser/parts/editor/editorGroupWatermark.test.zig").MountedTests(@import("./vs/workbench/electron-browser/terminalHost.zig"), @import("./vs/editor/standalone/browser/terminalEditorView.zig").View.createWorkbenchHandle, @import("./tui/windowTestFixture.zig"));
    _ = @import("./vs/workbench/test/browser/parts/editor/breadcrumbsControl.test.zig").MountedTests(@import("./vs/workbench/electron-browser/terminalHost.zig"), @import("./vs/editor/standalone/browser/terminalEditorView.zig").View.createWorkbenchHandle);
    _ = @import("./vs/workbench/test/browser/parts/editor/editorTypePicker.test.zig").MountedTests(@import("./vs/workbench/electron-browser/terminalHost.zig"), @import("./vs/editor/standalone/browser/terminalEditorView.zig").View.createWorkbenchHandle);
    _ = @import("./vs/workbench/test/browser/parts/statusbar/statusbarPart.test.zig").MountedTests(@import("./vs/workbench/electron-browser/terminalHost.zig"), @import("./vs/editor/standalone/browser/terminalEditorView.zig").View.createWorkbenchHandle, @import("./tui/windowTestFixture.zig"));
    _ = @import("./vs/workbench/contrib/files/test/browser/explorerView.test.zig").MountedTests(@import("./vs/workbench/electron-browser/terminalHost.zig"), @import("./vs/editor/standalone/browser/terminalEditorView.zig").View.createWorkbenchHandle, @import("./tui/windowTestFixture.zig"));
    _ = @import("./vs/workbench/services/history/test/browser/historyService.test.zig").MountedTests(@import("./vs/workbench/electron-browser/terminalHost.zig"), @import("./vs/editor/standalone/browser/terminalEditorView.zig").View.createWorkbenchHandle);
    _ = @import("./vs/workbench/test/browser/parts/editor/editorPane.test.zig").MountedTests(@import("./vs/workbench/electron-browser/terminalHost.zig"), @import("./vs/editor/standalone/browser/terminalEditorView.zig").View.createWorkbenchHandle);
    _ = @import("./vs/workbench/test/browser/parts/editor/editorCommandsContext.test.zig").MountedTests(@import("./vs/workbench/electron-browser/terminalHost.zig"), @import("./vs/editor/standalone/browser/terminalEditorView.zig").View.createWorkbenchHandle);
    _ = @import("./vs/workbench/services/workingCopy/test/common/workingCopyService.test.zig").MountedTests(@import("./vs/workbench/electron-browser/terminalHost.zig"), @import("./vs/editor/standalone/browser/terminalEditorView.zig").View.createWorkbenchHandle);
    _ = @import("./vs/workbench/test/browser/quickAccess.test.zig").MountedTests(@import("./vs/workbench/electron-browser/terminalHost.zig"), @import("./vs/editor/standalone/browser/terminalEditorView.zig").View.createWorkbenchHandle, @import("./tui/windowTestFixture.zig"));
    _ = @import("./vs/workbench/services/preferences/test/browser/preferencesService.test.zig").MountedTests(@import("./vs/workbench/electron-browser/terminalHost.zig"), @import("./vs/editor/standalone/browser/terminalEditorView.zig").View.createWorkbenchHandle, @import("./tui/windowTestFixture.zig"));
    _ = @import("./vs/workbench/test/browser/layout.test.zig").MountedTests(@import("./vs/workbench/electron-browser/terminalHost.zig"), @import("./vs/editor/standalone/browser/terminalEditorView.zig").View.createWorkbenchHandle, @import("./tui/windowTestFixture.zig"));
    _ = @import("./vs/workbench/services/themes/test/common/workbenchThemeService.test.zig").MountedTests(@import("./vs/workbench/electron-browser/terminalHost.zig"), @import("./vs/editor/standalone/browser/terminalEditorView.zig").View.createWorkbenchHandle);
    _ = @import("./vs/workbench/contrib/bulkEdit/test/browser/bulkEditPreview.test.zig").MountedTests(@import("./vs/workbench/electron-browser/terminalHost.zig"), @import("./vs/editor/standalone/browser/terminalEditorView.zig").View.createWorkbenchHandle, @import("./tui/windowTestFixture.zig"));
    _ = @import("./vs/workbench/contrib/bulkEdit/test/browser/bulkFileEdits.test.zig").MountedTests(@import("./vs/workbench/electron-browser/terminalHost.zig"), @import("./vs/editor/standalone/browser/terminalEditorView.zig").View.createWorkbenchHandle, @import("./tui/gitTestFixture.zig"), @import("./tui/windowTestFixture.zig"));
    _ = @import("./vs/workbench/contrib/files/test/browser/fileCommands.test.zig").MountedTests(@import("./vs/workbench/electron-browser/terminalHost.zig"), @import("./vs/editor/standalone/browser/terminalEditorView.zig").View.createWorkbenchHandle, @import("./tui/gitTestFixture.zig"), @import("./tui/windowTestFixture.zig"));
    _ = @import("./vs/workbench/contrib/terminal/test/browser/terminalActions.test.zig").MountedTests(@import("./vs/workbench/electron-browser/terminalHost.zig"), @import("./vs/editor/standalone/browser/terminalEditorView.zig").View.createWorkbenchHandle, @import("./tui/windowTestFixture.zig"));
    _ = @import("./vs/workbench/contrib/terminal/test/browser/terminalEditor.test.zig").MountedTests(@import("./vs/workbench/electron-browser/terminalHost.zig"), @import("./vs/editor/standalone/browser/terminalEditorView.zig").View.createWorkbenchHandle, @import("./tui/windowTestFixture.zig"));
    _ = @import("./vs/workbench/contrib/terminalContrib/suggest/test/browser/terminalSuggestAddon.test.zig").MountedTests(@import("./vs/workbench/electron-browser/terminalHost.zig"), @import("./vs/editor/standalone/browser/terminalEditorView.zig").View.createWorkbenchHandle);
    _ = @import("./vs/workbench/test/browser/contextViewService.test.zig").MountedTests(@import("./vs/workbench/electron-browser/terminalHost.zig"), @import("./vs/editor/standalone/browser/terminalEditorView.zig").View.createWorkbenchHandle);
    _ = @import("./vs/workbench/test/browser/parts/activitybar/activitybarPart.test.zig").MountedTests(@import("./vs/workbench/electron-browser/terminalHost.zig"), @import("./vs/editor/standalone/browser/terminalEditorView.zig").View.createWorkbenchHandle, @import("./tui/windowTestFixture.zig"));
    _ = @import("./vs/workbench/test/browser/parts/paneCompositePart.test.zig").MountedTests(@import("./vs/workbench/electron-browser/terminalHost.zig"), @import("./vs/editor/standalone/browser/terminalEditorView.zig").View.createWorkbenchHandle, @import("./tui/windowTestFixture.zig"));
    _ = @import("./vs/workbench/test/browser/parts/titlebar/titlebarPart.test.zig").MountedTests(@import("./vs/workbench/electron-browser/terminalHost.zig"), @import("./vs/editor/standalone/browser/terminalEditorView.zig").View.createWorkbenchHandle, @import("./tui/windowTestFixture.zig"));
    _ = @import("./vs/workbench/test/browser/parts/sidebar/sidebarPart.test.zig").MountedTests(@import("./vs/workbench/electron-browser/terminalHost.zig"), @import("./vs/editor/standalone/browser/terminalEditorView.zig").View.createWorkbenchHandle, @import("./tui/windowTestFixture.zig"));
    _ = @import("./vs/workbench/contrib/tasks/test/browser/abstractTaskService.test.zig").MountedTests(@import("./vs/workbench/electron-browser/terminalHost.zig"), @import("./vs/editor/standalone/browser/terminalEditorView.zig").View.createWorkbenchHandle);
    _ = @import("./vs/workbench/services/workspaces/test/common/workspaceTrust.test.zig").MountedTests(@import("./vs/workbench/electron-browser/terminalHost.zig"), @import("./vs/editor/standalone/browser/terminalEditorView.zig").View.createWorkbenchHandle);
    _ = @import("./vs/workbench/contrib/files/test/browser/textFileEditorTracker.test.zig").MountedTests(@import("./vs/workbench/electron-browser/terminalHost.zig"), @import("./vs/editor/standalone/browser/terminalEditorView.zig").View.createWorkbenchHandle);
    _ = @import("./vs/workbench/contrib/extensions/test/browser/extensionEditor.test.zig").MountedTests(@import("./vs/workbench/electron-browser/terminalHost.zig"), @import("./vs/editor/standalone/browser/terminalEditorView.zig").View.createWorkbenchHandle, @import("./tui/windowTestFixture.zig"));
    _ = @import("./vs/workbench/contrib/searchEditor/test/browser/searchEditorModel.test.zig").Tests(@import("./vs/workbench/electron-browser/terminalHost.zig"), @import("./vs/editor/standalone/browser/terminalEditorView.zig").View.createWorkbenchHandle, @import("./tui/windowTestFixture.zig"));
    _ = @import("./vs/workbench/test/browser/parts/editor/editorDropTarget.test.zig").Tests(@import("./vs/workbench/electron-browser/terminalHost.zig"), @import("./vs/editor/standalone/browser/terminalEditorView.zig").View.createWorkbenchHandle, @import("./tui/windowTestFixture.zig"));
    _ = @import("./vs/workbench/contrib/search/test/browser/searchView.test.zig").Tests(@import("./vs/workbench/electron-browser/terminalHost.zig"), @import("./vs/editor/standalone/browser/terminalEditorView.zig").View.createWorkbenchHandle, @import("./tui/windowTestFixture.zig"));
    _ = @import("./vs/workbench/contrib/markers/test/browser/markersView.test.zig").Tests(@import("./vs/workbench/electron-browser/terminalHost.zig"), @import("./vs/editor/standalone/browser/terminalEditorView.zig").View.createWorkbenchHandle, @import("./tui/windowTestFixture.zig"));
    _ = @import("./vs/workbench/test/browser/parts/editor/multiEditorTabsControl.test.zig").Tests(@import("./vs/workbench/electron-browser/terminalHost.zig"), @import("./vs/editor/standalone/browser/terminalEditorView.zig").View.createWorkbenchHandle, @import("./tui/windowTestFixture.zig"));
    _ = @import("./tui/workbench.test.zig");
    _ = @import("./vs/workbench/contrib/markers/browser/markersView.zig");
    _ = @import("./vs/workbench/contrib/markers/browser/markersFilterOptions.zig");
    _ = @import("./vs/workbench/contrib/hints/test/browser/hints.test.zig").Tests(@import("./vs/workbench/electron-browser/terminalHost.zig"), @import("./vs/editor/standalone/browser/terminalEditorView.zig").View.createWorkbenchHandle);
    _ = @import("./vs/workbench/test/electron-browser/extensionHostRuntime.test.zig").Tests(@import("./vs/workbench/electron-browser/terminalHost.zig").TerminalWorkbench);
    _ = @import("./vs/workbench/contrib/tasks/test/browser/terminalTaskSystem.integration.test.zig").Tests(@import("./vs/workbench/electron-browser/terminalHost.zig").TerminalWorkbench, @import("./vs/editor/standalone/browser/terminalEditorView.zig").View.createWorkbenchHandle);
    _ = @import("./vs/workbench/contrib/codeEditor/test/browser/documentSymbolsOutline.test.zig").Tests(@import("./vs/workbench/electron-browser/terminalHost.zig").TerminalWorkbench, @import("./vs/editor/standalone/browser/terminalEditorView.zig").View.createWorkbenchHandle);
    _ = @import("./markdown_extension_tests.zig");
    _ = @import("./tui/app.test.zig");
    _ = @import("./vs/workbench/contrib/files/browser/pager.zig");
    _ = @import("./extensions/git/src/patch.zig");
    _ = @import("./vs/workbench/api/browser/extensionHostAdapter.zig").Tests(@import("./vs/workbench/electron-browser/terminalHost.zig").TerminalWorkbench, @import("./vs/editor/standalone/browser/terminalEditorView.zig").View.createHandle);
    _ = @import("extensions/helix/test/helixExtension.test.zig").Tests(@import("./vs/workbench/electron-browser/terminalHost.zig").TerminalWorkbench, @import("./vs/editor/standalone/browser/terminalEditorView.zig").View.createHandle);
    _ = @import("extensions/helix/test/helixRuntime.test.zig").Tests(@import("./vs/workbench/electron-browser/terminalHost.zig").TerminalWorkbench, @import("./vs/editor/standalone/browser/terminalEditorView.zig").View.createHandle);
    _ = @import("extensions/helix/test/helixWindowCassette.test.zig").Tests(@import("./vs/workbench/electron-browser/terminalHost.zig").TerminalWorkbench, @import("./vs/editor/standalone/browser/terminalEditorView.zig").View.createHandle);
}
comptime {
    _ = @import("extensions/vim/test/vimExtension.test.zig").Tests(@import("./vs/workbench/electron-browser/terminalHost.zig").TerminalWorkbench, @import("./vs/editor/standalone/browser/terminalEditorView.zig").View.createHandle);
    _ = @import("extensions/vim/test/vimWindowCassette.test.zig").Tests(@import("./vs/workbench/electron-browser/terminalHost.zig").TerminalWorkbench, @import("./vs/editor/standalone/browser/terminalEditorView.zig").View.createHandle);
    _ = @import("extensions/vim/test/vimRuntime.test.zig").Tests(@import("./vs/workbench/electron-browser/terminalHost.zig").TerminalWorkbench, @import("./vs/editor/standalone/browser/terminalEditorView.zig").View.createHandle);
}
