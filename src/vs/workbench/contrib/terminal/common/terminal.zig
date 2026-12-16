// Port of the command IDs and DEFAULT_COMMANDS_TO_SKIP_SHELL in
// `src/vs/workbench/contrib/terminal/common/terminal.ts`. The terminal
// contribution IDs are expanded here from terminalContribExports.ts.
// Minecode's additional terminal shortcuts are listed separately.

const std = @import("std");

pub const TerminalCommandId = struct {
    pub const toggle = "workbench.action.terminal.toggleTerminal";
    pub const new = "workbench.action.terminal.new";
    pub const editor = "workbench.action.createTerminalEditor";
    pub const editor_side = "workbench.action.createTerminalEditorSide";
    pub const editor_same_group = "workbench.action.createTerminalEditorSameGroup";
    pub const move_to_editor = "workbench.action.terminal.moveToEditor";
    pub const move_to_panel = "workbench.action.terminal.moveToTerminalPanel";
    pub const split = "workbench.action.terminal.split";
    pub const kill_editor = "workbench.action.terminal.killEditor";
    pub const focus_next_pane = "workbench.action.terminal.focusNextPane";
    pub const focus_previous_pane = "workbench.action.terminal.focusPreviousPane";
    pub const focus_tabs = "workbench.action.terminal.focusTabs";
    pub const rename = "workbench.action.terminal.rename";
    pub const kill = "workbench.action.terminal.kill";
    pub const focus = "workbench.action.terminal.focus";
    pub const focus_next = "workbench.action.terminal.focusNext";
    pub const focus_previous = "workbench.action.terminal.focusPrevious";
    pub const resize_up = "workbench.action.terminal.resizeUp";
    pub const resize_down = "workbench.action.terminal.resizeDown";
    pub const scroll_to_top = "workbench.action.terminal.scrollToTop";
    pub const scroll_to_bottom = "workbench.action.terminal.scrollToBottom";
    pub const select_default_profile = "workbench.action.terminal.selectDefaultProfile";
};

pub const DEFAULT_COMMANDS_TO_SKIP_SHELL = [_][]const u8{
    "workbench.action.terminal.clearSelection",
    "workbench.action.terminal.clear",
    "workbench.action.terminal.copyAndClearSelection",
    "workbench.action.terminal.copySelection",
    "workbench.action.terminal.copySelectionAsHtml",
    "workbench.action.terminal.copyLastCommand",
    "workbench.action.terminal.copyLastCommandOutput",
    "workbench.action.terminal.copyLastCommandAndLastCommandOutput",
    "workbench.action.terminal.deleteToLineStart",
    "workbench.action.terminal.deleteWordLeft",
    "workbench.action.terminal.deleteWordRight",
    TerminalCommandId.focus_next_pane,
    TerminalCommandId.focus_next,
    TerminalCommandId.focus_previous_pane,
    TerminalCommandId.focus_previous,
    TerminalCommandId.focus,
    "workbench.action.terminal.sizeToContentWidth",
    TerminalCommandId.kill,
    TerminalCommandId.kill_editor,
    TerminalCommandId.move_to_editor,
    "workbench.action.terminal.moveToLineEnd",
    "workbench.action.terminal.moveToLineStart",
    TerminalCommandId.move_to_panel,
    "workbench.action.terminal.newInActiveWorkspace",
    TerminalCommandId.new,
    "workbench.action.terminal.newInNewWindow",
    "workbench.action.terminal.paste",
    "workbench.action.terminal.pastePwsh",
    "workbench.action.terminal.pasteSelection",
    "workbench.action.terminal.resizePaneDown",
    "workbench.action.terminal.resizePaneLeft",
    "workbench.action.terminal.resizePaneRight",
    "workbench.action.terminal.resizePaneUp",
    "workbench.action.terminal.runActiveFile",
    "workbench.action.terminal.runSelectedText",
    "workbench.action.terminal.scrollDown",
    "workbench.action.terminal.scrollDownPage",
    TerminalCommandId.scroll_to_bottom,
    "workbench.action.terminal.scrollToNextCommand",
    "workbench.action.terminal.scrollToPreviousCommand",
    TerminalCommandId.scroll_to_top,
    "workbench.action.terminal.scrollUp",
    "workbench.action.terminal.scrollUpPage",
    "workbench.action.terminal.sendSequence",
    "workbench.action.terminal.selectAll",
    "workbench.action.terminal.selectToNextCommand",
    "workbench.action.terminal.selectToNextLine",
    "workbench.action.terminal.selectToPreviousCommand",
    "workbench.action.terminal.selectToPreviousLine",
    "workbench.action.terminal.splitInActiveWorkspace",
    TerminalCommandId.split,
    TerminalCommandId.toggle,
    "workbench.action.terminal.focusHover",
    "editor.action.accessibilityHelp",
    "workbench.action.terminal.stopVoice",
    "workbench.action.terminal.sendSignal",
    "workbench.action.tasks.rerunForActiveTerminal",
    "editor.action.toggleTabFocusMode",
    "notifications.hideList",
    "notifications.hideToasts",
    "workbench.action.closeQuickOpen",
    "workbench.action.quickOpen",
    "workbench.action.quickOpenPreviousEditor",
    "workbench.action.showCommands",
    "workbench.action.tasks.build",
    "workbench.action.tasks.restartTask",
    "workbench.action.tasks.runTask",
    "workbench.action.tasks.reRunTask",
    "workbench.action.tasks.showLog",
    "workbench.action.tasks.showTasks",
    "workbench.action.tasks.terminate",
    "workbench.action.tasks.test",
    "workbench.action.toggleFullScreen",
    "workbench.action.terminal.focusAtIndex1",
    "workbench.action.terminal.focusAtIndex2",
    "workbench.action.terminal.focusAtIndex3",
    "workbench.action.terminal.focusAtIndex4",
    "workbench.action.terminal.focusAtIndex5",
    "workbench.action.terminal.focusAtIndex6",
    "workbench.action.terminal.focusAtIndex7",
    "workbench.action.terminal.focusAtIndex8",
    "workbench.action.terminal.focusAtIndex9",
    "workbench.action.focusSecondEditorGroup",
    "workbench.action.focusThirdEditorGroup",
    "workbench.action.focusFourthEditorGroup",
    "workbench.action.focusFifthEditorGroup",
    "workbench.action.focusSixthEditorGroup",
    "workbench.action.focusSeventhEditorGroup",
    "workbench.action.focusEighthEditorGroup",
    "workbench.action.focusNextPart",
    "workbench.action.focusPreviousPart",
    "workbench.action.nextPanelView",
    "workbench.action.previousPanelView",
    "workbench.action.nextSideBarView",
    "workbench.action.previousSideBarView",
    "workbench.action.debug.disconnect",
    "workbench.action.debug.start",
    "workbench.action.debug.stop",
    "workbench.action.debug.run",
    "workbench.action.debug.restart",
    "workbench.action.debug.continue",
    "workbench.action.debug.pause",
    "workbench.action.debug.stepInto",
    "workbench.action.debug.stepOut",
    "workbench.action.debug.stepOver",
    "sessions.goBack",
    "sessions.goForward",
    "sessions.focusActiveSession",
    "sessions.focusSessionInGrid1",
    "sessions.focusSessionInGrid2",
    "sessions.focusSessionInGrid3",
    "sessions.focusSessionInGrid4",
    "sessions.focusSessionInGrid5",
    "sessions.focusSessionInGrid6",
    "sessions.focusSessionInGrid7",
    "sessions.focusSessionInGrid8",
    "sessions.focusSessionInGrid9",
    "workbench.action.chatWindow.toggleTerminal",
    "workbench.action.agentToggleSidePanel",
    "sessionsViewPane.navigatePreviousSession",
    "sessionsViewPane.navigateNextSession",
    "workbench.action.nextEditor",
    "workbench.action.previousEditor",
    "workbench.action.nextEditorInGroup",
    "workbench.action.previousEditorInGroup",
    "workbench.action.openNextRecentlyUsedEditor",
    "workbench.action.openPreviousRecentlyUsedEditor",
    "workbench.action.openNextRecentlyUsedEditorInGroup",
    "workbench.action.openPreviousRecentlyUsedEditorInGroup",
    "workbench.action.quickOpenPreviousRecentlyUsedEditor",
    "workbench.action.quickOpenLeastRecentlyUsedEditor",
    "workbench.action.quickOpenPreviousRecentlyUsedEditorInGroup",
    "workbench.action.quickOpenLeastRecentlyUsedEditorInGroup",
    "workbench.action.focusActiveEditorGroup",
    "workbench.action.focusFirstEditorGroup",
    "workbench.action.focusLastEditorGroup",
    "workbench.action.firstEditorInGroup",
    "workbench.action.lastEditorInGroup",
    "workbench.action.navigateUp",
    "workbench.action.navigateDown",
    "workbench.action.navigateRight",
    "workbench.action.navigateLeft",
    "workbench.action.togglePanel",
    "workbench.action.quickOpenView",
    "workbench.action.toggleMaximizedPanel",
    "workbench.action.zoomIn",
    "workbench.action.zoomOut",
    "workbench.action.zoomReset",
    "notification.acceptPrimaryAction",
    "runCommands",
    "workbench.action.terminal.chat.start",
    "workbench.action.terminal.chat.close",
    "workbench.action.terminal.chat.discard",
    "workbench.action.terminal.chat.makeRequest",
    "workbench.action.terminal.chat.cancel",
    "workbench.action.terminal.chat.feedbackHelpful",
    "workbench.action.terminal.chat.feedbackUnhelpful",
    "workbench.action.terminal.chat.feedbackReportIssue",
    "workbench.action.terminal.chat.runCommand",
    "workbench.action.terminal.chat.insertCommand",
    "workbench.action.terminal.chat.viewInChat",

    // terminalContribExports.ts
    "workbench.action.terminal.focusAccessibleBuffer",
    "workbench.action.terminal.focusFind",
    "workbench.action.terminal.hideFind",
    "workbench.action.terminal.findNext",
    "workbench.action.terminal.findPrevious",
    "workbench.action.terminal.toggleFindRegex",
    "workbench.action.terminal.toggleFindWholeWord",
    "workbench.action.terminal.toggleFindCaseSensitive",
    "workbench.action.terminal.searchWorkspace",
    "workbench.action.terminal.goToRecentDirectory",
    "workbench.action.terminal.runRecentCommand",
    "workbench.action.terminal.selectPrevSuggestion",
    "workbench.action.terminal.selectPrevPageSuggestion",
    "workbench.action.terminal.selectNextSuggestion",
    "workbench.action.terminal.selectNextPageSuggestion",
    "workbench.action.terminal.acceptSelectedSuggestion",
    "workbench.action.terminal.acceptSelectedSuggestionEnter",
    "workbench.action.terminal.hideSuggestWidget",
    "workbench.action.terminal.triggerSuggest",
    "workbench.action.terminal.suggestToggleDetails",
    "workbench.action.terminal.suggestToggleDetailsFocus",

    // Existing Minecode commands and bindings.
    "workbench.action.quit",
    TerminalCommandId.editor,
    TerminalCommandId.editor_side,
    TerminalCommandId.editor_same_group,
    TerminalCommandId.focus_tabs,
    TerminalCommandId.rename,
    TerminalCommandId.resize_up,
    TerminalCommandId.resize_down,
    TerminalCommandId.select_default_profile,
};

pub fn skipsShell(command_id: []const u8) bool {
    for (DEFAULT_COMMANDS_TO_SKIP_SHELL) |id| {
        if (std.mem.eql(u8, id, command_id)) return true;
    }
    return false;
}

test "terminal: skip-shell list covers terminal commands" {
    try std.testing.expect(skipsShell(TerminalCommandId.toggle));
    try std.testing.expect(skipsShell("workbench.action.quickOpen"));
    for ([_][]const u8{ "workbench.action.zoomIn", "workbench.action.zoomOut", "workbench.action.zoomReset", "workbench.action.focusFirstEditorGroup", "workbench.action.terminal.triggerSuggest" }) |id|
        try std.testing.expect(skipsShell(id));
    try std.testing.expect(!skipsShell("workbench.action.findInFiles"));
}
