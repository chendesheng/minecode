// Port of the editor registration, focused and active editor contracts in
// src/vs/editor/browser/services/codeEditorService.ts.
pub const ICodeEditor = @import("../editorBrowser.zig").ICodeEditor;
const IDiffEditor = @import("../editorBrowser.zig").IDiffEditor;
const ServiceIdentifier = @import("../../../platform/instantiation/common/instantiation.zig").ServiceIdentifier;
const std = @import("std");
const Range = @import("../../common/core/range.zig").Range;
const TextModel = @import("../../common/model/textModel.zig").TextModel;
const Emitter = @import("../../../base/common/event.zig").Emitter;

/// Value stored by `setTransientModelProperty`/`getTransientModelProperty`.
pub const TransientPropertyValue = union(enum) {
    none,
    boolean: bool,
    integer: i64,
    string: []const u8,

    pub fn eql(a: TransientPropertyValue, b: TransientPropertyValue) bool {
        return switch (a) {
            .none => b == .none,
            .boolean => |v| b == .boolean and b.boolean == v,
            .integer => |v| b == .integer and b.integer == v,
            .string => |v| b == .string and std.mem.eql(u8, b.string, v),
        };
    }
};

/// Terminal continuation counterpart of upstream openCodeEditor's promise.
/// The callback receives the actual mounted text editor after URI resolution.
pub const CodeEditorOpened = struct {
    context: ?*anyopaque = null,
    run: *const fn (?*anyopaque, ICodeEditor) void,

    pub fn complete(self: CodeEditorOpened, editor: ICodeEditor) void {
        self.run(self.context, editor);
    }
};

pub const OpenCodeEditorOptions = struct {
    resource: std.Uri,
    selection: ?Range = null,
    selection_utf16: ?Range = null,
    selection_source: ?@import("../../common/cursorEvents.zig").TextEditorSelectionSource = null,
    pinned: bool = false,
    side_by_side: bool = false,
    preserve_focus: bool = false,
    on_opened: ?CodeEditorOpened = null,
};

pub const ICodeEditorService = struct {
    context: *anyopaque,
    focused: *const fn (*anyopaque) ?ICodeEditor,
    active: *const fn (*anyopaque) ?ICodeEditor,
    focused_diff: ?*const fn (*anyopaque) ?IDiffEditor = null,
    on_code_editor_add: ?*Emitter(ICodeEditor) = null,
    on_code_editor_remove: ?*Emitter(ICodeEditor) = null,
    on_diff_editor_add: ?*Emitter(IDiffEditor) = null,
    on_diff_editor_remove: ?*Emitter(IDiffEditor) = null,
    add_diff_editor: ?*const fn (*anyopaque, IDiffEditor) anyerror!void = null,
    remove_diff_editor: ?*const fn (*anyopaque, IDiffEditor) void = null,
    list_diff_editors: ?*const fn (*anyopaque) []const IDiffEditor = null,
    add_code_editor: ?*const fn (*anyopaque, ICodeEditor) anyerror!void = null,
    remove_code_editor: ?*const fn (*anyopaque, ICodeEditor) void = null,
    list_code_editors: ?*const fn (*anyopaque) []const ICodeEditor = null,
    open_code_editor: ?*const fn (*anyopaque, OpenCodeEditorOptions) anyerror!void = null,
    register_decoration_type: ?*const fn (*anyopaque, []const u8, std.json.Value) anyerror!void = null,
    remove_decoration_type: ?*const fn (*anyopaque, []const u8) anyerror!void = null,
    set_decorations_by_type: ?*const fn (*anyopaque, *TextModel, []const u8, []const Range) anyerror!void = null,
    clear_editor_decorations: ?*const fn (*anyopaque) void = null,
    set_model_property: ?*const fn (*anyopaque, std.Uri, []const u8, TransientPropertyValue) anyerror!void = null,
    get_model_property: ?*const fn (*anyopaque, std.Uri, []const u8) ?TransientPropertyValue = null,
    set_transient_model_property: ?*const fn (*anyopaque, *TextModel, []const u8, TransientPropertyValue) anyerror!void = null,
    get_transient_model_property: ?*const fn (*anyopaque, *const TextModel, []const u8) ?TransientPropertyValue = null,
    on_did_change_transient_model_property: ?*Emitter(*TextModel) = null,

    pub fn setModelProperty(self: ICodeEditorService, resource: std.Uri, key: []const u8, value: TransientPropertyValue) !void {
        if (self.set_model_property) |set| try set(self.context, resource, key, value);
    }
    pub fn getModelProperty(self: ICodeEditorService, resource: std.Uri, key: []const u8) ?TransientPropertyValue {
        return (self.get_model_property orelse return null)(self.context, resource, key);
    }

    pub fn setTransientModelProperty(self: ICodeEditorService, model: *TextModel, key: []const u8, value: TransientPropertyValue) !void {
        if (self.set_transient_model_property) |set| try set(self.context, model, key, value);
    }

    pub fn getTransientModelProperty(self: ICodeEditorService, model: *const TextModel, key: []const u8) ?TransientPropertyValue {
        if (self.get_transient_model_property) |get| return get(self.context, model, key);
        return null;
    }

    pub fn registerDecorationType(self: ICodeEditorService, key: []const u8, options: std.json.Value) !void {
        const register = self.register_decoration_type orelse return error.DecorationServiceUnavailable;
        try register(self.context, key, options);
    }

    pub fn removeDecorationType(self: ICodeEditorService, key: []const u8) !void {
        const remove = self.remove_decoration_type orelse return error.DecorationServiceUnavailable;
        try remove(self.context, key);
    }

    pub fn setDecorationsByType(self: ICodeEditorService, model: *TextModel, key: []const u8, ranges: []const Range) !void {
        const set = self.set_decorations_by_type orelse return error.DecorationServiceUnavailable;
        try set(self.context, model, key, ranges);
    }

    pub fn clearEditorDecorations(self: ICodeEditorService) void {
        if (self.clear_editor_decorations) |clear| clear(self.context);
    }

    pub fn addCodeEditor(self: ICodeEditorService, editor: ICodeEditor) !void {
        if (self.add_code_editor) |add| try add(self.context, editor);
    }

    pub fn removeCodeEditor(self: ICodeEditorService, editor: ICodeEditor) void {
        if (self.remove_code_editor) |remove| remove(self.context, editor);
    }

    pub fn listCodeEditors(self: ICodeEditorService) []const ICodeEditor {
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

    pub fn getFocusedCodeEditor(self: ICodeEditorService) ?ICodeEditor {
        return self.focused(self.context);
    }

    pub fn getFocusedDiffEditor(self: ICodeEditorService) ?IDiffEditor {
        const find = self.focused_diff orelse return null;
        return find(self.context);
    }

    pub fn getActiveCodeEditor(self: ICodeEditorService) ?ICodeEditor {
        return self.active(self.context);
    }

    pub fn openCodeEditor(self: ICodeEditorService, options: OpenCodeEditorOptions) !void {
        const open = self.open_code_editor orelse return error.EditorOpeningUnavailable;
        try open(self.context, options);
    }
};
pub const code_editor_service_id = ServiceIdentifier(ICodeEditorService, "codeEditorService");
