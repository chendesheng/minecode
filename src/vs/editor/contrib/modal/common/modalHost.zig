// Host contracts exercised by the native modal editing engines.
//
// The core editor contract (`ITextEditor`, `ITextEdit`) lives in
// `editor/browser/textEditorApi.zig`; this file adds the narrow command,
// history and window contracts consumed by `vimEngine` and `helixEngine`
// without importing concrete editor widgets or workbench internals.
const std = @import("std");
const text_editor_api = @import("../../../browser/textEditorApi.zig");

pub const LineRange = text_editor_api.LineRange;
pub const KeyInputEvent = text_editor_api.KeyInputEvent;
pub const ITextEdit = text_editor_api.ITextEdit;
pub const ITextEditor = text_editor_api.ITextEditor;
pub const RequestInvalidation = text_editor_api.RequestInvalidation;
pub const Invalidations = text_editor_api.Invalidations;

/// Narrow command contract: modal engines only execute command ids.
pub const CommandArgument = @import("../../../../platform/commands/common/commands.zig").CommandArgument;
pub const CommandCompletion = @import("../../../../platform/commands/common/commands.zig").Completion;

pub const ICommandService = struct {
    context: *anyopaque,
    execute_fn: *const fn (context: *anyopaque, command_id: []const u8) anyerror!bool,
    execute_with_argument_fn: ?*const fn (context: *anyopaque, command_id: []const u8, argument: CommandArgument) anyerror!bool = null,
    execute_with_completion_fn: ?*const fn (context: *anyopaque, id: []const u8, completion: CommandCompletion) anyerror!void = null,

    pub fn execute(self: ICommandService, command_id: []const u8) !bool {
        return self.execute_fn(self.context, command_id);
    }

    pub fn executeWithArgument(self: ICommandService, command_id: []const u8, argument: CommandArgument) !bool {
        if (self.execute_with_argument_fn) |call| return call(self.context, command_id, argument);
        return self.execute(command_id);
    }

    /// Like `ICommandService.executeCommand` returning a Thenable: runs the
    /// command and invokes `completion` once it settles.
    pub fn executeWithCompletion(self: ICommandService, id: []const u8, completion: CommandCompletion) !void {
        if (self.execute_with_completion_fn) |call| return call(self.context, id, completion);
        _ = try self.execute(id);
        completion.finish(completion.context, null);
    }
};

/// Narrow history contract used by `g;`/`g,` and word motions.
pub const IHistoryService = struct {
    context: *anyopaque,
    record_navigation_fn: *const fn (context: *anyopaque) void,
    go_back_fn: *const fn (context: *anyopaque) anyerror!bool,
    go_forward_fn: *const fn (context: *anyopaque) anyerror!bool,

    pub fn recordNavigation(self: IHistoryService) void {
        self.record_navigation_fn(self.context);
    }
    pub fn goBack(self: IHistoryService) !bool {
        return self.go_back_fn(self.context);
    }
    pub fn goForward(self: IHistoryService) !bool {
        return self.go_forward_fn(self.context);
    }
};

/// Narrow window contract: tab switching, open-path, messages and forced
/// close. Status entries and terminals stay in the built-in extension host.
pub const WindowAction = enum { file_picker_in_current_buffer_directory, file_picker_in_current_directory, file_explorer_in_current_buffer_directory, file_explorer_in_current_directory, buffer_picker, jumplist_picker, changed_file_picker, diagnostics_picker, goto_last_accessed_file, goto_last_modified_file, transpose_view };

pub const IWindowService = struct {
    context: *anyopaque,
    set_message_fn: *const fn (context: *anyopaque, text: []const u8) void,
    close_active_group_fn: *const fn (context: *anyopaque) anyerror!void,
    force_close_active_group_fn: *const fn (context: *anyopaque) anyerror!void,
    open_path_fn: *const fn (context: *anyopaque, path: []const u8) anyerror!void,
    switch_tab_fn: *const fn (context: *anyopaque, delta: isize) anyerror!void,
    io: ?std.Io = null,
    working_directory_fn: ?*const fn (*anyopaque) ?[]const u8 = null,
    modal_action_context: ?*anyopaque = null,
    modal_action_fn: ?*const fn (*anyopaque, WindowAction, bool) anyerror!?[]const u8 = null,

    pub fn runModalAction(self: IWindowService, action: WindowAction, repeat: bool) !?[]const u8 {
        const run = self.modal_action_fn orelse return "Helix: command unavailable";
        return run(self.modal_action_context orelse self.context, action, repeat);
    }

    pub fn setMessage(self: IWindowService, text: []const u8) void {
        self.set_message_fn(self.context, text);
    }
    pub fn closeActiveGroup(self: IWindowService) !void {
        return self.close_active_group_fn(self.context);
    }
    pub fn forceCloseActiveGroup(self: IWindowService) !void {
        return self.force_close_active_group_fn(self.context);
    }
    pub fn openPath(self: IWindowService, path: []const u8) !void {
        return self.open_path_fn(self.context, path);
    }
    pub fn switchTab(self: IWindowService, delta: isize) !void {
        return self.switch_tab_fn(self.context, delta);
    }
};
