// Lifecycle controller for the terminal Definitions/References peek. The peek
// widget and its state live in the editor contribution; this owner keeps the
// active Tab, dispose/model listeners and the peek pointer together instead of
// leaving that state on TerminalWorkbench.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Position = @import("../../../../common/core/position.zig").Position;
const LocationLink = @import("../../../../common/languages.zig").LocationLink;
const IModelChangedEvent = @import("../../../../common/editorCommon.zig").IModelChangedEvent;
const DefinitionsPeek = @import("referencesWidget.zig").DefinitionsPeek;

pub fn Controller(comptime Tab: type) type {
    return struct {
        const Self = @This();
        allocator: Allocator,
        peek: ?*DefinitionsPeek = null,
        owner: ?*Tab = null,
        dispose_listener: ?usize = null,
        model_listener: ?usize = null,
        navigate_context: *anyopaque,
        navigate_fn: *const fn (*anyopaque, LocationLink) void,

        pub fn show(
            self: *Self,
            tab: *Tab,
            links: []const LocationLink,
            anchor: Position,
            title: []const u8,
        ) void {
            self.dismiss();
            const peek = DefinitionsPeek.create(self.allocator, tab.view, .{
                .context = self,
                .navigate = navigateCallback,
            }) catch return;
            self.peek = peek;
            self.owner = tab;
            self.dispose_listener = tab.listenWillDispose(self, onOwnerDisposed) catch {
                self.dismiss();
                return;
            };
            self.model_listener = tab.editor.on_will_change_model.listen(self, onModelChanging) catch {
                self.dismiss();
                return;
            };
            peek.showLinks(anchor, title, links) catch self.dismiss();
        }

        fn onOwnerDisposed(_: void, self: *Self) !void {
            self.dismiss();
        }

        fn onModelChanging(_: IModelChangedEvent, self: *Self) !void {
            self.dismiss();
        }

        pub fn dismiss(self: *Self) void {
            if (self.owner) |owner| {
                if (self.dispose_listener) |id| owner.unlistenWillDispose(id);
                if (self.model_listener) |id| owner.editor.on_will_change_model.unlisten(id);
            }
            self.model_listener = null;
            self.owner = null;
            self.dispose_listener = null;
            if (self.peek) |peek| peek.deinit();
            self.peek = null;
        }

        pub fn openSelected(self: *Self) void {
            if (self.peek) |peek| peek.openSelected();
        }

        fn navigateCallback(context: *anyopaque, link: LocationLink) void {
            const self: *Self = @ptrCast(@alignCast(context));
            self.navigate_fn(self.navigate_context, link);
        }
    };
}
