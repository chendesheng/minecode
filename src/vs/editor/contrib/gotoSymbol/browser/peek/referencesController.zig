// Port of src/vs/editor/contrib/gotoSymbol/browser/peek/referencesController.ts.
// The terminal widget follows the mounted editor view, model and language.
const std = @import("std");
const Position = @import("../../../../common/core/position.zig").Position;
const LocationLink = @import("../../../../common/languages.zig").LocationLink;
const Editor = @import("../../../../browser/widget/codeEditor/codeEditorWidgetTerminal.zig").Editor;
const ViewBinding = @import("../../../../browser/widget/codeEditor/terminalEditorView.zig").ViewBinding;
const editor_service = @import("../../../../browser/services/codeEditorService.zig");
const SignalSubscription = @import("../../../../../base/common/event.zig").SignalSubscription;
const DefinitionsPeek = @import("referencesWidget.zig").DefinitionsPeek;

pub const ReferencesController = struct {
    pub const ID = "editor.contrib.referencesController";
    const Self = @This();
    editor: *Editor,
    peek: ?*DefinitionsPeek = null,
    listeners: [3]?SignalSubscription = @splat(null),

    pub fn create(editor: *Editor) !*Self {
        const self = try editor.allocator.create(Self);
        self.* = .{ .editor = editor };
        return self;
    }

    pub fn dispose(self: *Self) void {
        self.dismiss();
        self.editor.allocator.destroy(self);
    }

    pub fn navigate(self: *Self, links: []const LocationLink, anchor: Position) void {
        if (links.len == 1) return self.openReference(links[0]);
        self.show(links, anchor, "Definitions");
    }

    pub fn show(
        self: *Self,
        links: []const LocationLink,
        anchor: Position,
        title: []const u8,
    ) void {
        self.dismiss();
        const binding = ViewBinding.get(self.editor) orelse return;
        const view = binding.view orelse return;
        const peek = DefinitionsPeek.create(self.editor.allocator, view, .{
            .context = self,
            .navigate = navigateCallback,
        }) catch return;
        self.peek = peek;
        self.listeners[0] = binding.changed.listenSignal(self, close) catch return self.dismiss();
        self.listeners[1] = self.editor.on_will_change_model.listenSignal(self, close) catch return self.dismiss();
        self.listeners[2] = self.editor.on_did_change_model_language.listenSignal(self, close) catch return self.dismiss();
        peek.showLinks(anchor, title, links) catch self.dismiss();
    }

    fn close(self: *Self) !void {
        self.dismiss();
    }

    pub fn dismiss(self: *Self) void {
        for (&self.listeners) |*listener| {
            if (listener.*) |subscription| subscription.dispose();
            listener.* = null;
        }
        if (self.peek) |peek| peek.deinit();
        self.peek = null;
    }

    pub fn openSelected(self: *Self) void {
        if (self.peek) |peek| peek.openSelected();
    }

    fn navigateCallback(context: *anyopaque, link: LocationLink) void {
        const self: *Self = @ptrCast(@alignCast(context));
        // Closing the widget releases the entry and its URI.
        const allocator = self.editor.allocator;
        const uri = allocator.dupe(u8, link.uri) catch return;
        defer allocator.free(uri);
        var target = link;
        target.uri = uri;
        self.dismiss();
        self.openReference(target);
    }

    fn openReference(self: *Self, link: LocationLink) void {
        const services = self.editor.contribution_services orelse return;
        const editors = services.invokeFunction(struct {
            fn get(accessor: @import("../../../../../platform/instantiation/common/instantiation.zig").ServicesAccessor) !*editor_service.ICodeEditorService {
                return accessor.get(editor_service.code_editor_service_id);
            }
        }.get, .{}) catch return;
        editors.openCodeEditor(.{
            .resource = std.Uri.parse(link.uri) catch return,
            .selection = link.target_selection_range,
            .selection_utf16 = link.target_selection_range_utf16,
            .pinned = true,
        }) catch |err| std.log.scoped(.references).warn("Cannot open reference: {s}", .{@errorName(err)});
    }
};
