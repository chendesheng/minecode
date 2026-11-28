// Port of the editor registration, focused and active editor contracts in
// src/vs/editor/browser/services/codeEditorService.ts.
const Editor = @import("../widget/codeEditor/codeEditorWidgetTerminal.zig").Editor;
const IDiffEditor = @import("../editorBrowser.zig").IDiffEditor;
const ServiceIdentifier = @import("../../../platform/instantiation/common/instantiation.zig").ServiceIdentifier;
const std = @import("std");
const Range = @import("../../common/core/range.zig").Range;

/// Terminal continuation counterpart of upstream openCodeEditor's promise.
/// The callback receives the actual mounted text editor after URI resolution.
pub const OpenCodeEditorOptions = struct {
    resource: std.Uri,
    selection: Range,
    selection_utf16: ?Range = null,
    pinned: bool = false,
    on_opened: ?*const fn (*Editor) void = null,
};

pub const ICodeEditorService = struct {
    context: *anyopaque,
    focused: *const fn (*anyopaque) ?*Editor,
    active: *const fn (*anyopaque) ?*Editor,
    focused_diff: ?*const fn (*anyopaque) ?IDiffEditor = null,
    add_diff_editor: ?*const fn (*anyopaque, IDiffEditor) anyerror!void = null,
    remove_diff_editor: ?*const fn (*anyopaque, IDiffEditor) void = null,
    list_diff_editors: ?*const fn (*anyopaque) []const IDiffEditor = null,
    add_code_editor: ?*const fn (*anyopaque, *Editor) anyerror!void = null,
    remove_code_editor: ?*const fn (*anyopaque, *Editor) void = null,
    list_code_editors: ?*const fn (*anyopaque) []const *Editor = null,
    open_code_editor: ?*const fn (*anyopaque, OpenCodeEditorOptions) anyerror!void = null,
    register_decoration_type: ?*const fn (*anyopaque, []const u8, std.json.Value) anyerror!void = null,
    remove_decoration_type: ?*const fn (*anyopaque, []const u8) anyerror!void = null,
    set_decorations_by_type: ?*const fn (*anyopaque, *@import("../../common/model/textModel.zig").TextModel, []const u8, []const Range) anyerror!void = null,
    clear_editor_decorations: ?*const fn (*anyopaque) void = null,

    pub fn registerDecorationType(self: ICodeEditorService, key: []const u8, options: std.json.Value) !void {
        const register = self.register_decoration_type orelse return error.DecorationServiceUnavailable;
        try register(self.context, key, options);
    }

    pub fn removeDecorationType(self: ICodeEditorService, key: []const u8) !void {
        const remove = self.remove_decoration_type orelse return error.DecorationServiceUnavailable;
        try remove(self.context, key);
    }

    pub fn setDecorationsByType(self: ICodeEditorService, model: *@import("../../common/model/textModel.zig").TextModel, key: []const u8, ranges: []const Range) !void {
        const set = self.set_decorations_by_type orelse return error.DecorationServiceUnavailable;
        try set(self.context, model, key, ranges);
    }

    pub fn clearEditorDecorations(self: ICodeEditorService) void {
        if (self.clear_editor_decorations) |clear| clear(self.context);
    }

    pub fn addCodeEditor(self: ICodeEditorService, editor: *Editor) !void {
        if (self.add_code_editor) |add| try add(self.context, editor);
    }

    pub fn removeCodeEditor(self: ICodeEditorService, editor: *Editor) void {
        if (self.remove_code_editor) |remove| remove(self.context, editor);
    }

    pub fn listCodeEditors(self: ICodeEditorService) []const *Editor {
        if (self.list_code_editors) |list| return list(self.context);
        return &.{};
    }

    pub fn addDiffEditor(self: ICodeEditorService, editor: IDiffEditor) !void {
        if (self.add_diff_editor) |add| try add(self.context, editor);
    }

    pub fn removeDiffEditor(self: ICodeEditorService, editor: IDiffEditor) void {
        if (self.remove_diff_editor) |remove| remove(self.context, editor);
    }

    pub fn listDiffEditors(self: ICodeEditorService) []const IDiffEditor {
        if (self.list_diff_editors) |list| return list(self.context);
        return &.{};
    }

    pub fn getFocusedCodeEditor(self: ICodeEditorService) ?*Editor {
        return self.focused(self.context);
    }

    pub fn getFocusedDiffEditor(self: ICodeEditorService) ?IDiffEditor {
        const find = self.focused_diff orelse return null;
        return find(self.context);
    }

    pub fn getActiveCodeEditor(self: ICodeEditorService) ?*Editor {
        return self.active(self.context);
    }

    pub fn openCodeEditor(self: ICodeEditorService, options: OpenCodeEditorOptions) !void {
        const open = self.open_code_editor orelse return error.EditorOpeningUnavailable;
        try open(self.context, options);
    }
};
pub const code_editor_service_id = ServiceIdentifier(ICodeEditorService, "codeEditorService");
