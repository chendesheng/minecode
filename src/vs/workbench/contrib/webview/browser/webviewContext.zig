// Port of the webview context menu plumbing from
// `src/vs/workbench/contrib/webview/browser/webviewElement.ts` and
// `webview.contribution.ts`.
//
// Terminal adaptation: webview content is rendered into the shared `ui`
// document, so the `did-context-menu` message is replaced by passing the hit
// node. `data-vscode-context` attributes on that node and its ancestors are
// merged from the outside in, with the innermost value winning, matching
// `pre/index.html`'s `closest('[data-vscode-context]')` loop. Menu resolution
// still goes through `MenuId.WebviewContext` and `MenuService`; the invoker
// routes the selected command back to the owning terminal surface.
const std = @import("std");
const ui = @import("ui");
const actions = @import("../../../../platform/actions/common/actions.zig");
const menu_service_mod = @import("../../../../platform/actions/common/menuService.zig");
const contextkey = @import("../../../../platform/contextkey/common/contextkey.zig");
const context_menus = @import("../../../../platform/contextview/browser/contextMenuService.zig");

pub const webview_id_context = "webviewId";
pub const webview_section_context = "webviewSection";
pub const prevent_default_context_menu_items_context = "preventDefaultContextMenuItems";
pub const link_context = "linkHref";
pub const open_link_command_id = "workbench.action.webview.openLink";
pub const copy_link_command_id = "workbench.action.webview.copyLink";

pub const CommandHandler = struct {
    context: *anyopaque,
    run: *const fn (context: *anyopaque, command_id: []const u8, data: *const Context) anyerror!void,
};

/// Evaluation context for one open webview context menu. The map and its
/// strings are owned by the context menu arena (the menu context is allocated
/// inside `contextMenuHandler.Menu`).
pub const Context = struct {
    parent: ?contextkey.IContext = null,
    webview_id: ?[]const u8 = null,
    values: std.StringHashMapUnmanaged(contextkey.ContextKeyValue) = .empty,
    handler: ?CommandHandler = null,

    pub fn getValue(ptr: *anyopaque, key: []const u8) contextkey.ContextKeyValue {
        const self: *Context = @ptrCast(@alignCast(ptr));
        if (std.mem.eql(u8, key, webview_id_context)) {
            return if (self.webview_id) |id| .{ .string = id } else .undefined_value;
        }
        if (self.values.get(key)) |value| return value;
        if (self.parent) |parent| return parent.getValue(key);
        return .undefined_value;
    }

    pub fn asContext(self: *Context) contextkey.IContext {
        return .{ .context = self, .get_value = getValue };
    }

    pub fn string(self: *const Context, key: []const u8) ?[]const u8 {
        const value = self.values.get(key) orelse return null;
        return if (value == .string) value.string else null;
    }

    pub fn boolean(self: *const Context, key: []const u8) ?bool {
        const value = self.values.get(key) orelse return null;
        return if (value == .boolean) value.boolean else null;
    }

    fn preventDefaults(self: *const Context) bool {
        return self.boolean(prevent_default_context_menu_items_context) orelse false;
    }
};

/// Reads and merges `data-vscode-context` JSON objects from `node` and its
/// ancestors. Earlier (inner) keys win over outer keys, as upstream spreads
/// the inner object after each outer one.
fn collectFromNode(arena: std.mem.Allocator, context: *Context, node: ?*const ui.Node) !void {
    var current: ?*const ui.Node = node;
    while (current) |candidate| : (current = candidate.parent) {
        const raw = candidate.getAttribute("data-vscode-context") orelse continue;
        const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, raw, .{}) catch continue;
        const object = switch (parsed) {
            .object => |object| object,
            else => continue,
        };
        var iterator = object.iterator();
        while (iterator.next()) |entry| {
            if (context.values.contains(entry.key_ptr.*)) continue;
            const value: contextkey.ContextKeyValue = switch (entry.value_ptr.*) {
                .string => |text| .{ .string = text },
                .bool => |flag| .{ .boolean = flag },
                .integer => |integer| .{ .number = @floatFromInt(integer) },
                .float => |float| .{ .number = float },
                .null => .null_value,
                else => continue,
            };
            try context.values.put(arena, entry.key_ptr.*, value);
        }
    }
}

fn runCommand(wrapper: *Wrapper, command_id: []const u8) anyerror!void {
    const data = wrapper.data orelse return;
    if (data.handler) |handler| try handler.run(handler.context, command_id, data);
}

fn invokeCommand(context: *anyopaque, command_id: []const u8, _: []const []const u8) anyerror!void {
    const wrapper: *Wrapper = @ptrCast(@alignCast(context));
    const data = wrapper.data orelse return;
    if (data.handler) |handler| try handler.run(handler.context, command_id, data);
}

const Wrapper = struct {
    data: ?*Context = null,
};

pub const Options = struct {
    allocator: std.mem.Allocator,
    menu_service: ?*menu_service_mod.MenuService = null,
    context_menu: ?context_menus.IContextMenuService = null,
    parent: ?contextkey.IContext = null,
    webview_id: ?[]const u8 = null,
    source: ?*const ui.Node = null,
    link: ?[]const u8 = null,
    anchor: context_menus.Anchor,
    handler: CommandHandler,
};

/// Shows the upstream `WebviewContext` menu. No menu is shown or retained when
/// the surface has no context menu service or the resolved menu is empty.
pub fn show(options: Options) !void {
    const context_menu = options.context_menu orelse return;
    const menu = try context_menus.Menu.init(options.allocator, Wrapper{}, runCommand);
    errdefer menu.deinit();
    const arena = menu.arena.allocator();

    const data = try arena.create(Context);
    data.* = .{ .parent = options.parent, .handler = options.handler };
    data.webview_id = if (options.webview_id) |id| try arena.dupe(u8, id) else null;
    const wrapper = menu.getActionsContext(Wrapper).?;
    wrapper.data = data;
    try collectFromNode(arena, data, options.source);
    if (options.link) |href| {
        if (href.len > 0) try data.values.put(arena, link_context, .{ .string = try arena.dupe(u8, href) });
    }

    if (options.menu_service) |menu_service| {
        try menu.appendMenuActionsWithOptions(menu_service, actions.menu_ids.WebviewContext, data.asContext(), false, .{
            .should_forward_args = true,
            .invoker = .{ .context = wrapper, .run = invokeCommand },
        });
    } else {
        // Directly hosted editors (and unit tests) can lack the workbench
        // menu service; keep the default read-only webview entries available.
        const has_link = data.string(link_context) != null;
        if (has_link) {
            try menu.add(open_link_command_id, .{ .label = "Open Link" });
            try menu.add(copy_link_command_id, .{ .label = "Copy Link" });
        }
        if (!data.preventDefaults()) {
            if (has_link) try menu.separator();
            try menu.add("editor.action.clipboardCutAction", .{ .label = "Cut" });
            try menu.add("editor.action.clipboardCopyAction", .{ .label = "Copy" });
            try menu.add("editor.action.clipboardPasteAction", .{ .label = "Paste" });
        }
    }
    if (menu.items.items.len == 0) {
        menu.deinit();
        return;
    }
    try context_menu.showContextMenu(menu, options.anchor);
}

test "webview context merges data-vscode-context from inner to outer" {
    const allocator = std.testing.allocator;
    var window = try ui.Window.init(allocator, .{ .cols = 10, .rows = 5 });
    defer window.deinit();
    const doc = window.document();
    const outer = try doc.createElement(.div);
    try outer.setAttribute("data-vscode-context", "{\"webviewSection\":\"outer\",\"keep\":\"outer\",\"preventDefaultContextMenuItems\":true}");
    const inner = try doc.createElement(.span);
    try inner.setAttribute("data-vscode-context", "{\"webviewSection\":\"inner\"}");
    _ = try outer.appendChild(inner);

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var context = Context{};
    try collectFromNode(arena.allocator(), &context, inner);
    try std.testing.expectEqualStrings("inner", context.string("webviewSection").?);
    try std.testing.expectEqualStrings("outer", context.string("keep").?);
    try std.testing.expect(context.boolean(prevent_default_context_menu_items_context).?);
}
