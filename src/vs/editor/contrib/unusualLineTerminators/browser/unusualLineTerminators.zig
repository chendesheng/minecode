// Port of `src/vs/editor/contrib/unusualLineTerminators/browser/unusualLineTerminators.ts`.
const std = @import("std");
const Editor = @import("../../../browser/widget/codeEditor/codeEditorWidgetTerminal.zig").Editor;
const Subscription = @import("../../../../base/common/event.zig").SignalSubscription;
const dialogs = @import("../../../../platform/dialogs/common/dialogs.zig");
const Accessor = @import("../../../../platform/instantiation/common/instantiation.zig").ServicesAccessor;
const Content = @import("../../../common/textModelEvents.zig").InternalModelContentChangeEvent;
const ignore = "ignoreUnusualLineTerminators";

pub const UnusualLineTerminatorsDetector = struct {
    pub const ID = "editor.contrib.unusualLineTerminatorsDetector";
    editor: *Editor,
    listeners: [5]?Subscription = @splat(null),
    dialog: ?dialogs.IDialogHandle = null,
    presenting: bool = false,

    pub fn create(editor: *Editor) !*@This() {
        const self = try editor.allocator.create(@This());
        self.* = .{ .editor = editor };
        errdefer self.dispose();
        self.listeners[0] = try editor.on_did_change_model.listenSignal(self, check);
        self.listeners[1] = try editor.on_did_change_model_content.listenDisposable(self, content);
        self.listeners[2] = try editor.on_did_change_configuration.listenDisposable(self, configuration);
        self.listeners[3] = try editor.on_will_change_model.listenSignal(self, cancel);
        self.listeners[4] = try editor.on_did_change_contribution_services.listenSignal(self, check);
        try self.check();
        return self;
    }
    fn content(event: Content, self: *@This()) !void {
        if (!event.contentChangedEvent.isUndoing) try self.check();
    }
    fn configuration(event: @import("../../../common/config/editorOptions.zig").ConfigurationChangedEvent, self: *@This()) !void {
        if (event.hasChanged(.unusualLineTerminators)) try self.check();
    }
    fn cancel(self: *@This()) !void {
        self.presenting = false;
        if (self.dialog) |d| d.cancel();
        self.dialog = null;
    }
    fn check(self: *@This()) !void {
        const e = self.editor;
        const mode = e.contribution_options.unusual_line_terminators;
        if (mode == .off or e.read_only or self.presenting) return;
        const model = e.getModel() orelse return;
        if (!model.mightContainUnusualLineTerminators()) return;
        if (e.code_editor_service) |service| if (service.getModelProperty(model.uri(), ignore)) |v| {
            if (v == .boolean and v.boolean) return;
        };
        if (mode == .auto) return self.remove();
        const services = e.contribution_services orelse return;
        try services.invokeFunction(prompt, .{self});
    }
    fn remove(self: *@This()) !void {
        const selections = try self.editor.getSelections();
        defer self.editor.allocator.free(selections);
        try self.editor.model.removeUnusualLineTerminators(selections);
    }
    fn prompt(accessor: Accessor, self: *@This()) !void {
        const service = accessor.get(dialogs.dialog_service_id) catch return;
        const detail = try std.fmt.allocPrint(self.editor.allocator, "The file '{s}' contains one or more unusual line terminator characters, like Line Separator (LS) or Paragraph Separator (PS).\n\nIt is recommended to remove them from the file. This can be configured via \x60editor.unusualLineTerminators\x60.", .{std.fs.path.basename(self.editor.path)});
        defer self.editor.allocator.free(detail);
        self.presenting = true;
        errdefer self.presenting = false;
        const handle = try service.confirm(.{ .message = "Detected unusual line terminators", .detail = detail, .primary_button = "Remove Unusual Line Terminators", .cancel_button = "Ignore" }, .{ .context = self, .complete = complete });
        if (self.presenting) self.dialog = handle;
    }
    fn complete(ctx: *anyopaque, result: dialogs.IConfirmationResult) void {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        if (!self.presenting) return;
        self.presenting = false;
        self.dialog = null;
        const m = self.editor.getModel() orelse return;
        if (result.confirmed) self.remove() catch {} else if (self.editor.code_editor_service) |s| s.setModelProperty(m.uri(), ignore, .{ .boolean = true }) catch {};
    }
    pub fn dispose(self: *@This()) void {
        self.cancel() catch {};
        for (self.listeners) |l| if (l) |sub| sub.dispose();
        self.editor.allocator.destroy(self);
    }
};
