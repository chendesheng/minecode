// Port of src/vs/workbench/api/browser/mainThreadTreeViews.ts.
// The extension-point owner owns declared trees, and the shared AsyncDataTree
// owns pending children and cancellation. This actor translates the pinned
// host's indexed child batches and provider events.
const std = @import("std");
const rpc = @import("../../services/extensions/common/rpcProtocol.zig");
const tree = @import("../../browser/parts/views/treeView.zig");
const ViewsExtensionPoint = @import("viewsExtensionPoint.zig").ViewsExtensionPoint;
const IViewsService = @import("../../services/views/common/viewsService.zig").IViewsService;
const IDisposable = @import("../../../base/common/lifecycle.zig").IDisposable;
const Allocator = std.mem.Allocator;
const Value = std.json.Value;

pub const HostProxy = struct {
    context: *anyopaque,
    notify: *const fn (*anyopaque, []const u8, []const rpc.Arg) anyerror!void,
    request: *const fn (*anyopaque, []const u8, []const rpc.Arg, rpc.ReplyCallback) anyerror!IDisposable,
    execute: *const fn (*anyopaque, []const u8, Value) anyerror!void,
};

pub const MainThreadTreeViews = struct {
    allocator: Allocator,
    extension_point: *ViewsExtensionPoint,
    views: IViewsService,
    proxy: HostProxy,

    pub fn invoke(self: *MainThreadTreeViews, method: []const u8, args: []const rpc.Arg) !rpc.HandlerReply {
        const id = string(arg(args, 0)) orelse return error.InvalidArguments;
        if (eq(method, "$logResolveTreeNodeFailure")) {
            std.log.warn("Extension tree resolve failed: {s}", .{id});
            return .empty;
        }
        const view = self.extension_point.getTreeView(id) orelse return .{ .err = .{ .name = "NoTreeView", .message = id } };
        if (eq(method, "$registerTreeViewDataProvider")) {
            const options = arg(args, 1);
            try view.setDataProvider(.{
                .context = self,
                .request_children = requestChildren,
                .visibility = visibility,
                .selection = selection,
                .expansion = expansion,
                .checkbox = checkbox,
                .execute = execute,
            }, boolean(field(options, "showCollapseAll")) orelse false);
            return .empty;
        }
        if (eq(method, "$disposeTree")) {
            try view.setDataProvider(null, false);
            return .empty;
        }
        if (eq(method, "$refresh")) {
            const items = arg(args, 1);
            if (items == .object and items.object.count() > 0) {
                try refreshItems(view, items);
            } else {
                // Root refresh (undefined map) and maps whose entries no
                // longer exist both fall back to `viewer.refresh()` upstream.
                // The shared tree retains item identities by handle across
                // root refresh, including loaded expanded branches.
                try view.refresh();
            }
            return .empty;
        }
        if (eq(method, "$setMessage")) {
            const message = arg(args, 1);
            try view.setMessage(string(message) orelse string(field(message, "value")) orelse "");
            return .empty;
        }
        if (eq(method, "$setTitle")) {
            try self.extension_point.setTitle(id, string(arg(args, 1)) orelse view.name, string(arg(args, 2)) orelse "");
            return .empty;
        }
        if (eq(method, "$setBadge")) {
            try self.extension_point.setBadge(id, integer(field(arg(args, 1), "value")));
            return .empty;
        }
        if (eq(method, "$reveal")) {
            const options = arg(args, 2);
            const focus = boolean(field(options, "focus")) orelse false;
            _ = try self.views.open_view(self.views.context, id, focus);
            const info = arg(args, 1);
            const handle = string(field(field(info, "item"), "handle")) orelse return .empty;
            const request = try self.allocator.create(RevealRequest);
            errdefer self.allocator.destroy(request);
            request.* = .{ .view = view, .storage = .init(self.allocator) };
            errdefer request.storage.deinit();
            const a = request.storage.allocator();
            const chain = field(info, "parentChain");
            var parents: std.ArrayList([]const u8) = .empty;
            if (chain == .array) for (chain.array.items) |parent| {
                if (string(field(parent, "handle"))) |parent_handle| try parents.append(a, try a.dupe(u8, parent_handle));
            };
            const expand = field(options, "expand");
            request.reveal = .{
                .handle = try a.dupe(u8, handle),
                .parents = try parents.toOwnedSlice(a),
                .select = boolean(field(options, "select")) orelse false,
                .expand = if (integer(expand)) |n| @intCast(@max(0, @min(n, 3))) else if (boolean(expand) orelse false) 1 else 0,
                .context = request,
                .complete = RevealRequest.complete,
            };
            return .{ .deferred = .{ .context = request, .start = RevealRequest.start } };
        }
        return .{ .err = .{ .name = "Unsupported", .message = method } };
    }

    const RevealRequest = struct {
        view: *tree.CustomTreeView,
        storage: std.heap.ArenaAllocator,
        reveal: tree.Reveal = undefined,
        channel: *rpc.RpcProtocol = undefined,
        id: u32 = 0,

        fn start(context: *anyopaque, channel: *rpc.RpcProtocol, id: u32) void {
            const self: *RevealRequest = @ptrCast(@alignCast(context));
            self.channel = channel;
            self.id = id;
            self.view.reveal(self.reveal) catch |err| complete(self, err);
        }

        fn complete(context: *anyopaque, result: anyerror!void) void {
            const self: *RevealRequest = @ptrCast(@alignCast(context));
            const a = self.view.allocator;
            if (result) |_| self.channel.sendReply(self.id, .empty) else |err| self.channel.sendReply(self.id, .{ .err = .{ .name = @errorName(err), .message = @errorName(err) } });
            self.storage.deinit();
            a.destroy(self);
        }
    };

    fn requestChildren(context: *anyopaque, view: *tree.CustomTreeView, parent: ?[]const u8, completion: tree.Completion) !IDisposable {
        const self: *MainThreadTreeViews = @ptrCast(@alignCast(context));
        const request = try self.allocator.create(Request);
        errdefer self.allocator.destroy(request);
        request.* = .{ .owner = self, .view = view, .completion = completion };
        var args: [2]rpc.Arg = .{ .{ .json = .{ .string = view.id } }, .undefined };
        var handles = std.json.Array.init(self.allocator);
        defer handles.deinit();
        if (parent) |handle| {
            try handles.append(.{ .string = handle });
            args[1] = .{ .json = .{ .array = handles } };
        }
        request.pending = try self.proxy.request(self.proxy.context, "$getChildren", &args, .{ .context = request, .callback = Request.reply });
        return IDisposable.from(Request, request, Request.cancel);
    }

    const Request = struct {
        owner: *MainThreadTreeViews,
        view: *tree.CustomTreeView,
        completion: tree.Completion,
        pending: IDisposable = .none,

        fn cancel(self: *Request) void {
            self.pending.dispose();
            self.owner.allocator.destroy(self);
        }

        fn reply(context: *anyopaque, response: rpc.Reply) void {
            const self: *Request = @ptrCast(@alignCast(context));
            const a = self.owner.allocator;
            const result = self.children(response) catch |err| {
                self.completion.complete(self.completion.context, .{ .err = err });
                a.destroy(self);
                return;
            };
            self.completion.complete(self.completion.context, .{ .owned = result });
            a.destroy(self);
        }

        fn children(self: *Request, response: rpc.Reply) ![]*tree.Item {
            if (response == .err) {
                std.log.warn("Tree provider {s}: {s}", .{ self.view.id, response.err.message });
                return error.TreeProviderFailed;
            }
            const a = self.owner.allocator;
            var items: std.ArrayList(*tree.Item) = .empty;
            errdefer items.deinit(a);
            if (response == .json and response.json == .array) {
                for (response.json.array.items) |group| {
                    if (group != .array or group.array.items.len == 0 or group.array.items[0] != .integer or group.array.items[0].integer != 0) continue;
                    for (group.array.items[1..]) |dto| {
                        const handle = string(field(dto, "handle")) orelse continue;
                        try items.append(a, try self.view.intern(handle, parseItem(dto, handle)));
                    }
                }
            }
            return items.toOwnedSlice(a);
        }
    };

    fn visibility(context: *anyopaque, view: *tree.CustomTreeView, visible: bool) void {
        const self: *MainThreadTreeViews = @ptrCast(@alignCast(context));
        self.proxy.notify(self.proxy.context, "$setVisible", &.{ .{ .json = .{ .string = view.id } }, .{ .json = .{ .bool = visible } } }) catch {};
    }

    fn selection(context: *anyopaque, view: *tree.CustomTreeView, handle: ?[]const u8) void {
        const self: *MainThreadTreeViews = @ptrCast(@alignCast(context));
        var selected = std.json.Array.init(self.allocator);
        defer selected.deinit();
        if (handle) |id| selected.append(.{ .string = id }) catch return;
        self.proxy.notify(self.proxy.context, "$setSelectionAndFocus", &.{ .{ .json = .{ .string = view.id } }, .{ .json = .{ .array = selected } }, if (handle) |id| .{ .json = .{ .string = id } } else .undefined }) catch {};
    }

    fn expansion(context: *anyopaque, view: *tree.CustomTreeView, id: []const u8, expanded: bool) void {
        const self: *MainThreadTreeViews = @ptrCast(@alignCast(context));
        self.proxy.notify(self.proxy.context, "$setExpanded", &.{ .{ .json = .{ .string = view.id } }, .{ .json = .{ .string = id } }, .{ .json = .{ .bool = expanded } } }) catch {};
    }

    fn checkbox(context: *anyopaque, view: *tree.CustomTreeView, id: []const u8, checked: bool) void {
        const self: *MainThreadTreeViews = @ptrCast(@alignCast(context));
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var update: std.json.ObjectMap = .empty;
        update.put(a, "treeItemHandle", .{ .string = id }) catch return;
        update.put(a, "newState", .{ .bool = checked }) catch return;
        var updates = std.json.Array.init(a);
        updates.append(.{ .object = update }) catch return;
        self.proxy.notify(self.proxy.context, "$changeCheckboxState", &.{ .{ .json = .{ .string = view.id } }, .{ .json = .{ .array = updates } } }) catch {};
    }

    fn execute(context: *anyopaque, item: *const tree.Item) void {
        const self: *MainThreadTreeViews = @ptrCast(@alignCast(context));
        const command = item.data.command orelse return;
        self.proxy.execute(self.proxy.context, command.id, command.arguments) catch |err| std.log.warn("Tree command {s}: {s}", .{ command.id, @errorName(err) });
    }
};

/// Port of `MainThreadTreeViews.$refresh` through
/// `TreeViewDataProvider.getItemsToRefresh` and `TreeView.refresh`: refresh
/// only existing items, update their data in place and ask the shared tree to
/// update those item nodes rather than replacing the whole root.
pub fn refreshItems(view: *tree.CustomTreeView, items: Value) !void {
    if (items != .object) return;
    var to_refresh: std.ArrayList(*tree.Item) = .empty;
    defer to_refresh.deinit(view.allocator);
    const keys = items.object.keys();
    const values = items.object.values();
    for (keys, values) |handle, dto| {
        const current = view.items.get(handle) orelse continue;
        const new_handle = string(field(dto, "handle")) orelse handle;
        const data = parseItem(dto, new_handle);
        try current.update(data);
        if (eq(new_handle, handle) or !try renameItem(view, current, handle, new_handle)) {
            try to_refresh.append(view.allocator, current);
        } else if (data.parent_handle) |parent_handle| {
            if (view.items.get(parent_handle)) |parent| try to_refresh.append(view.allocator, parent);
        }
    }
    if (to_refresh.items.len == 0) {
        try view.refresh();
        return;
    }
    if (!view.body_visible) {
        // Upstream queues `elementsToRefresh` on the viewer while hidden. The
        // ported viewer only tracks a whole-tree `needs_refresh` flag, so
        // showing it falls back to a root refresh.
        view.needs_refresh = true;
        view.host.changed(view.host.context);
        return;
    }
    for (to_refresh.items) |item| {
        if (!view.tree.hasNode(item)) continue;
        _ = view.tree.updateChildren(item, true, true) catch |err| {
            std.log.scoped(.tree_views).warn("Tree refresh failed: {s}", .{@errorName(err)});
            continue;
        };
    }
    view.host.changed(view.host.context);
}

fn renameItem(view: *tree.CustomTreeView, item: *tree.Item, old_handle: []const u8, new_handle: []const u8) !bool {
    if (view.items.contains(new_handle)) return false;
    const owned = try view.allocator.dupe(u8, new_handle);
    errdefer view.allocator.free(owned);
    _ = view.items.remove(old_handle);
    view.allocator.free(item.handle);
    item.handle = owned;
    try view.items.putNoClobber(view.allocator, owned, item);
    return true;
}

fn parseItem(dto: Value, handle: []const u8) tree.ItemData {
    const label = field(field(dto, "label"), "label");
    const path = string(field(field(dto, "resourceUri"), "path"));
    const text = string(label) orelse string(field(label, "value")) orelse if (path) |value| std.fs.path.basename(value) else handle;
    const description = field(dto, "description");
    const command = field(dto, "command");
    return .{
        .label = text,
        .description = string(description) orelse if (boolean(description) orelse false) std.fs.path.dirname(path orelse "") orelse "" else "",
        .parent_handle = string(field(dto, "parentHandle")),
        .collapsible_state = switch (integer(field(dto, "collapsibleState")) orelse 0) {
            1 => .collapsed,
            2 => .expanded,
            else => .none,
        },
        .command = if (string(field(command, "id"))) |id| .{ .id = id, .arguments = field(command, "arguments") } else null,
        .checked = boolean(field(field(dto, "checkbox"), "isChecked")),
    };
}

fn eq(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}
fn arg(args: []const rpc.Arg, i: usize) Value {
    return if (i < args.len and args[i] == .json) args[i].json else .null;
}
fn field(value: Value, name: []const u8) Value {
    return if (value == .object) value.object.get(name) orelse .null else .null;
}
fn string(value: Value) ?[]const u8 {
    return if (value == .string) value.string else null;
}
fn boolean(value: Value) ?bool {
    return if (value == .bool) value.bool else null;
}
fn integer(value: Value) ?i64 {
    return if (value == .integer) value.integer else null;
}
