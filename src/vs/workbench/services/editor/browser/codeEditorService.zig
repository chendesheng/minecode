// Port of getActiveCodeEditor in src/vs/workbench/services/editor/browser/codeEditorService.ts
// and the focus lookup in src/vs/editor/browser/services/abstractCodeEditorService.ts.
// Terminal group views expose the mounted code editors and their focus state.
const ViewBinding = @import("../../../../editor/browser/widget/codeEditor/terminalEditorView.zig").ViewBinding;
const std = @import("std");
const service = @import("../../../../editor/browser/services/codeEditorService.zig");
const IDiffEditor = @import("../../../../editor/browser/editorBrowser.zig").IDiffEditor;
const ICodeEditor = service.ICodeEditor;
const Registry = @import("../../../../editor/browser/services/abstractCodeEditorService.zig").DecorationTypeRegistry;
const TransientStore = @import("../../../../editor/browser/services/abstractCodeEditorService.zig").TransientModelPropertyStore;
const TextModel = @import("../../../../editor/common/model/textModel.zig").TextModel;
const Range = @import("../../../../editor/common/core/range.zig").Range;
const Tab = @import("../../../browser/parts/editor/editorPane.zig").Tab;
const GroupView = @import("../../../browser/parts/editor/editorGroupView.zig").EditorGroupView(*Tab);
const EditorPart = @import("../../../browser/parts/editor/editorPart.zig").EditorPart(GroupView);

pub const CodeEditorService = struct {
    part: *EditorPart,
    allocator: std.mem.Allocator,
    editors: std.ArrayList(ICodeEditor) = .empty,
    diff_editors: std.ArrayList(IDiffEditor) = .empty,
    decorations: Registry,
    model_properties: @import("../../../../editor/browser/services/abstractCodeEditorService.zig").ModelProperties,
    transient_properties: TransientStore,
    opening: ?struct { context: *anyopaque, open: *const fn (*anyopaque, service.OpenCodeEditorOptions) anyerror!void } = null,

    pub fn init(allocator: std.mem.Allocator, part: *EditorPart) CodeEditorService {
        return .{ .allocator = allocator, .part = part, .decorations = .init(allocator), .model_properties = .{ .allocator = allocator }, .transient_properties = .init(allocator) };
    }

    pub fn deinit(self: *CodeEditorService) void {
        self.model_properties.deinit();
        self.transient_properties.deinit();
        self.decorations.deinit();
        self.diff_editors.deinit(self.allocator);
        self.editors.deinit(self.allocator);
    }

    pub fn interface(self: *CodeEditorService) service.ICodeEditorService {
        return .{
            .context = self,
            .focused = focusedEditor,
            .active = activeEditor,
            .focused_diff = focusedDiffEditor,
            .add_diff_editor = addDiffEditor,
            .remove_diff_editor = removeDiffEditor,
            .list_diff_editors = listDiffEditors,
            .add_code_editor = addCodeEditor,
            .remove_code_editor = removeCodeEditor,
            .list_code_editors = listCodeEditors,
            .open_code_editor = openCodeEditor,
            .register_decoration_type = registerDecorationType,
            .remove_decoration_type = removeDecorationType,
            .set_decorations_by_type = setDecorationsByType,
            .clear_editor_decorations = clearEditorDecorations,
            .set_model_property = setModelProperty,
            .get_model_property = getModelProperty,
            .set_transient_model_property = setTransientModelProperty,
            .get_transient_model_property = getTransientModelProperty,
            .on_did_change_transient_model_property = &self.transient_properties.on_did_change_transient_model_property,
        };
    }

    fn setModelProperty(context: *anyopaque, resource: std.Uri, key: []const u8, value: service.TransientPropertyValue) !void {
        const self: *CodeEditorService = @ptrCast(@alignCast(context));
        try self.model_properties.setModelProperty(resource, key, value);
    }
    fn getModelProperty(context: *anyopaque, resource: std.Uri, key: []const u8) ?service.TransientPropertyValue {
        const self: *CodeEditorService = @ptrCast(@alignCast(context));
        return self.model_properties.getModelProperty(resource, key);
    }

    fn setTransientModelProperty(context: *anyopaque, model: *TextModel, key: []const u8, value: service.TransientPropertyValue) !void {
        const self: *CodeEditorService = @ptrCast(@alignCast(context));
        try self.transient_properties.setTransientModelProperty(model, key, value);
    }

    fn getTransientModelProperty(context: *anyopaque, model: *const TextModel, key: []const u8) ?service.TransientPropertyValue {
        const self: *CodeEditorService = @ptrCast(@alignCast(context));
        return self.transient_properties.getTransientModelProperty(model, key);
    }

    fn registerDecorationType(context: *anyopaque, key: []const u8, options: std.json.Value) !void {
        const self: *CodeEditorService = @ptrCast(@alignCast(context));
        try self.decorations.registerDecorationType(key, options);
    }

    fn removeDecorationType(context: *anyopaque, key: []const u8) !void {
        const self: *CodeEditorService = @ptrCast(@alignCast(context));
        try self.decorations.removeDecorationType(key);
    }

    fn setDecorationsByType(context: *anyopaque, model: *TextModel, key: []const u8, ranges: []const Range) !void {
        const self: *CodeEditorService = @ptrCast(@alignCast(context));
        try self.decorations.setDecorationsByType(model, key, ranges);
    }

    fn clearEditorDecorations(context: *anyopaque) void {
        const self: *CodeEditorService = @ptrCast(@alignCast(context));
        self.decorations.clearEditor();
    }

    fn openCodeEditor(context: *anyopaque, options: service.OpenCodeEditorOptions) !void {
        const self: *CodeEditorService = @ptrCast(@alignCast(context));
        const opening = self.opening orelse return error.EditorOpeningUnavailable;
        try opening.open(opening.context, options);
    }

    fn addCodeEditor(context: *anyopaque, editor: ICodeEditor) !void {
        const self: *CodeEditorService = @ptrCast(@alignCast(context));
        for (self.editors.items) |existing| if (ICodeEditor.same(existing, editor)) return;
        try self.editors.append(self.allocator, editor);
    }

    fn removeCodeEditor(context: *anyopaque, editor: ICodeEditor) void {
        const self: *CodeEditorService = @ptrCast(@alignCast(context));
        for (self.editors.items, 0..) |existing, index| {
            if (!ICodeEditor.same(existing, editor)) continue;
            _ = self.editors.orderedRemove(index);
            return;
        }
    }

    fn listCodeEditors(context: *anyopaque) []const ICodeEditor {
        const self: *CodeEditorService = @ptrCast(@alignCast(context));
        return self.editors.items;
    }

    fn addDiffEditor(context: *anyopaque, editor: IDiffEditor) !void {
        const self: *CodeEditorService = @ptrCast(@alignCast(context));
        for (self.diff_editors.items) |existing| if (existing.context == editor.context) return;
        try self.diff_editors.append(self.allocator, editor);
    }

    fn removeDiffEditor(context: *anyopaque, editor: IDiffEditor) void {
        const self: *CodeEditorService = @ptrCast(@alignCast(context));
        for (self.diff_editors.items, 0..) |existing, index| {
            if (existing.context != editor.context) continue;
            _ = self.diff_editors.orderedRemove(index);
            return;
        }
    }

    fn listDiffEditors(context: *anyopaque) []const IDiffEditor {
        const self: *CodeEditorService = @ptrCast(@alignCast(context));
        return self.diff_editors.items;
    }

    fn hasTextControl(tab: *const Tab) bool {
        return !tab.isImage() and tab.terminal_control == null and tab.markdown_preview == null;
    }

    fn focusedEditor(context: *anyopaque) ?ICodeEditor {
        const self: *CodeEditorService = @ptrCast(@alignCast(context));
        for (self.part.group_views.items) |group| {
            const tab = group.activeTab() orelse continue;
            if (!hasTextControl(tab)) continue;
            if (tab.activeDiffWidget()) |widget| {
                if (widget.focusedView().hasWidgetFocus()) return widget.focusedEditor().interface();
            } else if (!tab.isMultiDiff()) {
                if (ViewBinding.embeddedFocus(tab.editor)) |child| {
                    if (child.view.hasWidgetFocus()) return child.view.editor.interface();
                }
                if (tab.view.hasWidgetFocus()) return tab.editor.interface();
            }
        }
        return null;
    }

    fn focusedDiffEditor(context: *anyopaque) ?@import("../../../../editor/browser/editorBrowser.zig").IDiffEditor {
        const self: *CodeEditorService = @ptrCast(@alignCast(context));
        for (self.part.group_views.items) |group| {
            const tab = group.activeTab() orelse continue;
            if (tab.activeDiffWidget()) |widget| {
                if (widget.focusedView().hasWidgetFocus()) return widget.interface();
            } else if (!tab.isMultiDiff()) {
                if (ViewBinding.embeddedFocus(tab.editor)) |child| {
                    if (child.view.hasWidgetFocus()) return child.diff;
                }
            }
        }
        // The accessible review surface is not a code-editor widget. The
        // active diff pane is also the action target from the command palette.
        const group = self.part.activeView() orelse return null;
        const tab = group.activeTab() orelse return null;
        const widget = tab.activeDiffWidget() orelse return null;
        return widget.interface();
    }

    fn activeEditor(context: *anyopaque) ?ICodeEditor {
        const self: *CodeEditorService = @ptrCast(@alignCast(context));
        const group = self.part.activeView() orelse return null;
        const tab = group.activeTab() orelse return null;
        if (!hasTextControl(tab)) return null;
        return if (tab.codeEditorControl()) |control| control.interface() else null;
    }
};
