// Port of src/vs/editor/contrib/gotoSymbol/browser/peek/referencesController.ts.
// The terminal widget is scoped to the source tab and its model lifetime.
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
        editors: *const @import("../../../../browser/services/codeEditorService.zig").ICodeEditorService,

        pub fn navigate(self: *Self, tab: *Tab, links: []const LocationLink, anchor: Position) void {
            if (links.len == 1) return self.openReference(links[0]);
            self.show(tab, links, anchor, "Definitions");
        }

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
            // Closing the widget releases the entry and its URI.
            const uri = self.allocator.dupe(u8, link.uri) catch return;
            defer self.allocator.free(uri);
            var target = link;
            target.uri = uri;
            self.dismiss();
            self.openReference(target);
        }

        fn openReference(self: *Self, link: LocationLink) void {
            self.editors.openCodeEditor(.{
                .resource = std.Uri.parse(link.uri) catch return,
                .selection = link.target_selection_range,
                .selection_utf16 = link.target_selection_range_utf16,
                .pinned = true,
            }) catch |err| std.log.scoped(.references).warn("Cannot open reference: {s}", .{@errorName(err)});
        }
    };
}
