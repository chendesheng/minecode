// Port of `src/vs/editor/contrib/codeAction/browser/codeActionContributions.ts`.
const registry = @import("../../../../platform/configuration/common/configurationRegistry.zig");
pub const editor_actions = @import("codeActionCommands.zig").editor_actions;

pub fn register(editor: *@import("../../../browser/widget/codeEditor/codeEditorWidgetTerminal.zig").Editor) !void {
    try editor.registerEditorContribution(@import("codeActionController.zig").CodeActionController, .eventually);
    try editor.registerEditorContribution(@import("lightBulbWidget.zig").LightBulbWidget, .lazy);
}

pub const properties = [_]registry.PropertySchema{
    .{ .key = "editor.codeActionWidget.showHeaders", .description = "Enable/disable showing group headers in the Code Action menu.", .value_type = "boolean", .default = .{ .bool = true }, .scope = .LANGUAGE_OVERRIDABLE },
    .{ .key = "editor.codeActionWidget.includeNearbyQuickFixes", .description = "Enable/disable showing nearest Quick Fix within a line when not currently on a diagnostic.", .value_type = "boolean", .default = .{ .bool = true }, .scope = .LANGUAGE_OVERRIDABLE },
};
