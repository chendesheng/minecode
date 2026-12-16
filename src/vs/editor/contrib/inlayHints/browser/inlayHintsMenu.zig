// Port of the inlay hint label context menu from
// `src/vs/editor/contrib/inlayHints/browser/inlayHintsController.ts`'s
// `InlayHintLabelPart` actions. The owner builds the menu and dispatches its
// navigation/command actions through a narrow host surface.
const std = @import("std");
const Allocator = std.mem.Allocator;
const languages = @import("../../../common/languages.zig");
const locations = @import("inlayHintsLocations.zig");
const Part = @import("inlayHints.zig").RenderedInlayHintLabelPart;
const ContextMenu = @import("../../../../platform/contextview/browser/contextMenuHandler.zig").Menu;
const IContextMenuService = @import("../../../../platform/contextview/browser/contextMenuService.zig").IContextMenuService;
const IOpenerService = @import("../../../../platform/opener/common/opener.zig").IOpenerService;

pub const NavigationKind = enum { definition, type_definition, implementation, references };

/// Navigation and presentation dependencies supplied by the editor window.
pub const Host = struct {
    context: *anyopaque,
    allocator: Allocator,
    opener: IOpenerService,
    commands: languages.CommandHost,
    context_menu: IContextMenuService,
    open_navigation: *const fn (*anyopaque, languages.Location, NavigationKind, bool) anyerror!bool,
};

pub fn show(host: Host, part: *const Part, x: usize, y: usize) void {
    if (part.index >= part.item.hint.label.len) return;
    const label = part.item.hint.label[part.index];
    if (label.location == null and label.command == null) return;
    const Context = struct {
        allocator: Allocator,
        host: Host,
        label: languages.InlayHintLabelPart,
    };
    const menu = ContextMenu.init(host.allocator, Context{
        .allocator = host.allocator,
        .host = host,
        .label = .{ .label = "" },
    }, struct {
        fn run(menu_context: *Context, id: []const u8) anyerror!void {
            const menu_host = menu_context.host;
            if (std.mem.eql(u8, id, "inlay.openLocation")) {
                if (menu_context.label.location) |location| {
                    if (try menu_host.open_navigation(menu_host.context, location, .definition, false)) return;
                }
                try locations.openPart(menu_context.allocator, menu_context.label, menu_host.opener, menu_host.commands);
            } else if (std.mem.eql(u8, id, "inlay.goTypeDefinition")) {
                if (menu_context.label.location) |location| {
                    _ = menu_host.open_navigation(menu_host.context, location, .type_definition, false) catch false;
                }
            } else if (std.mem.eql(u8, id, "inlay.goImplementation")) {
                if (menu_context.label.location) |location| {
                    _ = menu_host.open_navigation(menu_host.context, location, .implementation, false) catch false;
                }
            } else if (std.mem.eql(u8, id, "inlay.goReferences")) {
                if (menu_context.label.location) |location| {
                    _ = menu_host.open_navigation(menu_host.context, location, .references, false) catch false;
                }
            } else if (std.mem.eql(u8, id, "inlay.peekDefinition")) {
                if (menu_context.label.location) |location| {
                    _ = menu_host.open_navigation(menu_host.context, location, .definition, true) catch false;
                }
            } else if (std.mem.eql(u8, id, "inlay.peekTypeDefinition")) {
                if (menu_context.label.location) |location| {
                    _ = menu_host.open_navigation(menu_host.context, location, .type_definition, true) catch false;
                }
            } else if (std.mem.eql(u8, id, "inlay.peekImplementation")) {
                if (menu_context.label.location) |location| {
                    _ = menu_host.open_navigation(menu_host.context, location, .implementation, true) catch false;
                }
            } else if (std.mem.eql(u8, id, "inlay.peekReferences")) {
                if (menu_context.label.location) |location| {
                    _ = menu_host.open_navigation(menu_host.context, location, .references, true) catch false;
                }
            } else if (std.mem.eql(u8, id, "inlay.runCommand")) {
                if (menu_context.label.command) |command| try menu_host.commands.execute(menu_host.commands.context, command);
            }
        }
    }.run) catch return;
    const arena = menu.arena.allocator();
    const menu_context = menu.getActionsContext(Context).?;
    menu_context.label = .{
        .label = arena.dupe(u8, label.label) catch "",
        .tooltip = null,
        .location = if (label.location) |location| .{ .uri = arena.dupe(u8, location.uri) catch "", .range = location.range } else null,
        .command = if (label.command) |command| .{ .id = arena.dupe(u8, command.id) catch "", .title = arena.dupe(u8, command.title) catch "" } else null,
    };
    if (menu_context.label.location != null) {
        menu.add("inlay.openLocation", .{ .label = "Go to Definition" }) catch {};
        menu.add("inlay.goTypeDefinition", .{ .label = "Go to Type Definition" }) catch {};
        menu.add("inlay.goImplementation", .{ .label = "Go to Implementations" }) catch {};
        menu.add("inlay.goReferences", .{ .label = "Go to References" }) catch {};
        menu.separator() catch {};
        menu.add("inlay.peekDefinition", .{ .label = "Peek Definition" }) catch {};
        menu.add("inlay.peekTypeDefinition", .{ .label = "Peek Type Definition" }) catch {};
        menu.add("inlay.peekImplementation", .{ .label = "Peek Implementations" }) catch {};
        menu.add("inlay.peekReferences", .{ .label = "Peek References" }) catch {};
    }
    if (menu_context.label.command != null) {
        menu.separator() catch {};
        menu.add("inlay.runCommand", .{ .label = menu_context.label.command.?.title }) catch {};
    }
    host.context_menu.showContextMenu(menu, .{ .x = x, .y = y, .opening_press = true }) catch menu.deinit();
}
