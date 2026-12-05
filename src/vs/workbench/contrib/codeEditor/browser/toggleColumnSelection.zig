// Port of src/vs/workbench/contrib/codeEditor/browser/toggleColumnSelection.ts.
// The configuration write completes on the window dispatcher. The pending
// selection conversion is owned by the editor contribution, not the window.
const std = @import("std");
const Editor = @import("../../../../editor/browser/widget/codeEditor/codeEditorWidgetTerminal.zig").Editor;
const ColumnSelection = @import("../../../../editor/common/cursor/cursorColumnSelection.zig").ColumnSelection;
const Position = @import("../../../../editor/common/core/position.zig").Position;
const Selection = @import("../../../../editor/common/core/selection.zig").Selection;
const actions = @import("../../../../platform/actions/common/actions.zig");
const configuration = @import("../../../../platform/configuration/common/configuration.zig");
const contextkey = @import("../../../../platform/contextkey/common/contextkey.zig");
const editor_service = @import("../../../../editor/browser/services/codeEditorService.zig");
const Disposable = @import("../../../../base/common/lifecycle.zig").IDisposable;
const Accessor = @import("../../../../platform/instantiation/common/instantiation.zig").ServicesAccessor;
const setting = "editor.columnSelection";
const checked = contextkey.Expr{ .Equals = .{ .key = "config." ++ setting, .value = .{ .boolean = true } } };

pub const action: actions.Action2 = .{
    .command = .{ .id = "editor.action.toggleColumnSelection", .title = "Toggle Column Selection Mode", .toggled = &checked },
    .f1 = true,
    .menus = &.{.{ .id = actions.menu_ids.MenubarSelectionMenu, .group = "4_config", .order = 2 }},
    .context = @constCast(&{}),
    .run_fn = toggle,
};

fn configEnabled(service: configuration.IConfigurationService) bool {
    const value = service.getValue(setting) orelse return false;
    return value.* == .bool and value.bool;
}

const ICodeEditor = @import("../../../../editor/browser/editorBrowser.zig").ICodeEditor;

fn activeEditor(service: editor_service.ICodeEditorService) ?ICodeEditor {
    return service.getFocusedCodeEditor() orelse service.getActiveCodeEditor();
}

fn toggle(_: *anyopaque, accessor: Accessor) !void {
    const config = try accessor.get(configuration.configuration_service_id);
    const service = try accessor.get(editor_service.code_editor_service_id);
    const old = configEnabled(config.*);
    const editor = activeEditor(service.*) orelse {
        try config.requestUpdateValue(setting, .{ .bool = !old }, .USER);
        return;
    };
    const controller = editor.getContribution(ModeChange) orelse return;
    if (controller.pending) |pending| pending.dispose();
    controller.pending = null;
    controller.old = old;
    controller.config = config.*;
    controller.service = service.*;
    controller.model = editor.getModel();
    controller.pending = try config.requestUpdateResourceValue(setting, .{ .bool = !old }, .{}, .USER, .{ .context = controller, .complete = ModeChange.complete });
}

pub const ModeChange = struct {
    pub const ID = "workbench.contrib.toggleColumnSelection";
    editor: *Editor,
    model: ?*@import("../../../../editor/common/model/textModel.zig").TextModel = null,
    old: bool = false,
    config: configuration.IConfigurationService = undefined,
    service: editor_service.ICodeEditorService = undefined,
    pending: ?Disposable = null,

    pub fn attach(editor: *Editor) !*ModeChange {
        if (editor.getContribution(ModeChange)) |controller| return controller;
        const controller = try editor.allocator.create(ModeChange);
        errdefer editor.allocator.destroy(controller);
        controller.* = .{ .editor = editor };
        try editor.registerOwnedContribution(ModeChange, controller, dispose);
        return controller;
    }

    fn dispose(self: *ModeChange) void {
        if (self.pending) |pending| pending.dispose();
        self.editor.allocator.destroy(self);
    }

    fn complete(context: *anyopaque, result: anyerror!void) void {
        const self: *ModeChange = @ptrCast(@alignCast(context));
        self.pending = null;
        result catch return;
        if (!ICodeEditor.same(activeEditor(self.service), self.editor.interface()) or self.editor.getModel() != self.model or self.model == null) return;
        const enabled = configEnabled(self.config);
        if (enabled == self.old) return;
        self.convert(enabled) catch |err| self.editor.setMessage("Column selection: {s}", .{@errorName(err)});
    }

    fn convert(self: *ModeChange, enabled: bool) !void {
        const editor = self.editor;
        const data = editor.getCursorColumnSelectData();
        const view = editor.view_lines.interface();
        if (enabled) {
            var result = try ColumnSelection.columnSelect(editor.allocator, &editor.cursor_config, view, data.fromViewLineNumber, data.fromViewVisualColumn, data.toViewLineNumber, data.toViewVisualColumn);
            defer result.deinit(editor.allocator);
            try editor.applyColumnSelection(result);
        } else if (data.isReal) {
            const from_view = Position.init(data.fromViewLineNumber, editor.cursor_config.columnFromVisibleColumn(view, data.fromViewLineNumber, data.fromViewVisualColumn));
            const to_view = Position.init(data.toViewLineNumber, editor.cursor_config.columnFromVisibleColumn(view, data.toViewLineNumber, data.toViewVisualColumn));
            const converter = editor.converter.interface();
            const from = converter.convertViewPositionToModelPosition(converter.context, from_view);
            const to = converter.convertViewPositionToModelPosition(converter.context, to_view);
            try editor.setSelections(&.{Selection.init(from.lineNumber, from.column, to.lineNumber, to.column)});
        }
    }
};
