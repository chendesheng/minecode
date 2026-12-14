// Port of src/vs/workbench/contrib/codeEditor/browser/toggleColumnSelection.ts.
// The action keeps its selection conversion until the configuration callback
// completes. Editor disposal detaches the continuation.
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
    const widget = Editor.fromInterface(editor) orelse {
        try config.requestUpdateValue(setting, .{ .bool = !old }, .USER);
        return;
    };
    const request = try editor.allocator.create(ModeChange);
    request.* = .{ .editor = widget, .old = old, .config = config.*, .service = service.* };
    errdefer request.dispose();
    request.listener = try editor.onWillDispose().listenSignal(request, onDispose);
    // A synchronous update invokes complete before returning null.
    if (try config.requestUpdateResourceValue(setting, .{ .bool = !old }, .{}, .USER, .{ .context = request, .complete = ModeChange.complete })) |handle| request.pending = handle;
}

fn onDispose(request: *ModeChange) !void {
    request.dispose();
}

const ModeChange = struct {
    editor: *Editor,
    old: bool,
    config: configuration.IConfigurationService,
    service: editor_service.ICodeEditorService,
    pending: ?Disposable = null,
    listener: ?@import("../../../../base/common/event.zig").SignalSubscription = null,

    fn dispose(self: *ModeChange) void {
        if (self.pending) |pending| pending.dispose();
        if (self.listener) |listener| listener.dispose();
        self.editor.allocator.destroy(self);
    }

    fn complete(context: *anyopaque, result: anyerror!void) void {
        const self: *ModeChange = @ptrCast(@alignCast(context));
        self.pending = null;
        defer self.dispose();
        result catch return;
        if (!ICodeEditor.same(activeEditor(self.service), self.editor.interface()) or !self.editor.hasModel()) return;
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
