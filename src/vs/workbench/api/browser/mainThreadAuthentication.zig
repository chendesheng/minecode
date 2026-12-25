// Bridge for the upstream Accounts menu and vscode.authentication.getAccounts.
const std = @import("std");
const ext_host_proxy = @import("../common/extHostProxy.zig");
const Allocator = std.mem.Allocator;
const CommandRegistry = @import("../../browser/commands.zig").CommandRegistry;
const QuickInputService = @import("../../../platform/quickinput/browser/quickInputService.zig").QuickInputService;
const IStatusbarService = @import("../../services/statusbar/browser/statusbar.zig").IStatusbarService;
const ManageAccountsAction = @import("../../contrib/authentication/browser/actions/manageAccountsAction.zig").ManageAccountsAction;
const auth = @import("../../services/authentication/common/authentication.zig");
const auth_service = @import("../../services/authentication/browser/authenticationService.zig");
const storage_mod = @import("../../../platform/storage/common/storage.zig");
const manager = @import("../../services/extensions/common/extensionHostManager.zig");
const rpc = @import("../../services/extensions/common/rpcProtocol.zig");
const protocol = @import("../common/extHost.protocol.zig");
const proxy = ext_host_proxy.identifierFromEnum;
const actor = proxy(protocol.ExtHostContext.ExtHostAuthentication);
const command = "workbench.action.accounts.manage";
const Window = @import("../../../base/common/windowDispatch.zig");

pub const Accounts = struct {
    allocator: Allocator,
    commands: *CommandRegistry,
    quick_input: *QuickInputService,
    statusbar: IStatusbarService,
    action: ManageAccountsAction,
    host: *manager.HostManager,
    window: *Window.Queue,
    queries: std.ArrayList(*Query) = .empty,
    extensions: []const manager.ExtensionDescription,
    pending: ?*@import("authenticationRequest.zig").Request = null,
    changed: bool = false,
    signing_in: ?u32 = null,
    service: *auth_service.AuthenticationService,

    pub fn init(self: *Accounts, allocator: Allocator, commands: *CommandRegistry, quick_input: *QuickInputService, statusbar: IStatusbarService, host: *manager.HostManager, window: *Window.Queue, extensions: []const manager.ExtensionDescription, storage: storage_mod.IStorageService, trusted: []const []const u8) !void {
        self.* = .{ .allocator = allocator, .commands = commands, .quick_input = quick_input, .statusbar = statusbar, .host = host, .window = window, .extensions = extensions, .service = undefined, .action = .{
            .authentication = self.interface(),
            .quick_input = quick_input,
            .window = window,
            .extensions = extensions,
            .choices = .init(allocator),
        } };
        self.service = try auth_service.AuthenticationService.init(allocator, transport(self), storage, trusted);
        errdefer self.service.deinit();
        try commands.registerCommand(.{ .id = command, .context = &self.action, .run = ManageAccountsAction.chooseProvider }, .{ .id = command, .title = "Manage Accounts", .category = "Accounts" }, .{});
    }

    pub fn deinit(self: *Accounts) void {
        self.action.deinit();
        while (self.queries.items.len != 0) self.queries.items[self.queries.items.len - 1].destroy();
        self.queries.deinit(self.allocator);
        if (self.signing_in) |id| self.host.rpc.cancel(id);
        if (self.pending) |request| {
            if (self.quick_input.isVisible() and self.quick_input.handler_context == @as(*anyopaque, request)) self.quick_input.hide();
            if (self.pending) |remaining| remaining.destroy();
        }
        self.service.deinit();
        self.commands.unregister(command);
    }

    pub fn invoke(self: *Accounts, method: []const u8, args: []const rpc.Arg, arena: Allocator) !rpc.HandlerReply {
        if (args.len == 0 or args[0] != .json) return error.InvalidArguments;
        const first = args[0].json;
        if (std.mem.eql(u8, method, "$registerAuthenticationProvider")) {
            const id = field(first, "id") orelse return error.InvalidProvider;
            try self.service.register(id, field(first, "label") orelse id);
            return .empty;
        }
        if (first != .string) return error.InvalidProvider;
        const id = first.string;
        if (std.mem.eql(u8, method, "$unregisterAuthenticationProvider")) {
            if (self.pending) |request| if (std.mem.eql(u8, request.provider, id)) {
                request.invalidated = true;
            };
            self.service.unregister(id);
            self.host.notify(actor, "$onDidUnregisterAuthenticationProvider", &.{.{ .json = first }}) catch {};
        } else if (std.mem.eql(u8, method, "$removeSession")) {
            const session_id = if (args.len > 1 and args[1] == .json and args[1].json == .string) args[1].json.string else return error.InvalidArguments;
            try self.host.notify(actor, "$removeSession", &.{ .{ .json = first }, .{ .json = .{ .string = session_id } } });
        } else if (std.mem.eql(u8, method, "$getAccounts")) {
            return self.beginQuery(id, .accounts);
        } else if (std.mem.eql(u8, method, "$ensureProvider")) {
            return self.beginQuery(id, .activate);
        } else if (std.mem.eql(u8, method, "$getSession")) {
            return @import("authenticationRequest.zig").Request.begin(self, args, arena);
        } else if (std.mem.eql(u8, method, "$sendDidChangeSessions")) {
            if (args.len > 1 and args[1] == .json and args[1].json == .object) {
                if (args[1].json.object.get("removed")) |removed| {
                    if (removed == .array) for (removed.array.items) |_| {
                        if (self.pending) |request| if (std.mem.eql(u8, request.provider, id)) {
                            request.invalidated = true;
                        };
                    };
                }
            }
            if (self.service.label(id)) |label| try self.host.notify(actor, "$onDidChangeAuthenticationSessions", &.{ .{ .json = first }, .{ .json = .{ .string = label } } });
        } else return error.UnsupportedAuthenticationOperation;
        return .empty;
    }

    pub fn requestRpc(self: *Accounts, arena: Allocator, target: @import("../../services/extensions/common/proxyIdentifier.zig").ProxyIdentifier, method: []const u8, args: []const rpc.Arg, token: ?@import("../../../base/common/cancellation.zig").CancellationToken, timeout: u32) !std.json.Value {
        if (@import("ui").WorkerIo.inFiber(self.window.io))
            return self.host.requestAwait(self.window, arena, target, method, args, token, timeout);
        return self.host.requestSync(arena, target, method, args, token, timeout);
    }

    const Query = struct {
        owner: *Accounts,
        arena: std.heap.ArenaAllocator,
        provider: []const u8,
        kind: enum { accounts, activate },
        channel: ?*rpc.RpcProtocol = null,
        id: u32 = 0,
        future: ?std.Io.Future(anyerror!rpc.HandlerReply) = null,
        completion: Window.Task,

        fn run(self: *Query) anyerror!rpc.HandlerReply {
            defer self.completion.post();
            const a = self.arena.allocator();
            switch (self.kind) {
                .accounts => return .{ .json = try self.owner.accounts(a, self.provider) },
                .activate => {
                    try self.owner.activate(a, self.provider);
                    return .empty;
                },
            }
        }

        fn start(context: *anyopaque, channel: *rpc.RpcProtocol, id: u32) void {
            const self: *Query = @ptrCast(@alignCast(context));
            self.channel = channel;
            self.id = id;
            self.future = self.owner.window.io.concurrent(run, .{self}) catch |err| {
                self.finish(.{ .err = .{ .name = "Error", .message = @errorName(err) } });
                return;
            };
        }

        fn completed(context: *anyopaque, _: i64, _: bool) bool {
            const self: *Query = @ptrCast(@alignCast(context));
            const reply = self.future.?.await(self.owner.window.io) catch |err| rpc.HandlerReply{ .err = .{ .name = "Error", .message = @errorName(err) } };
            self.future = null;
            self.finish(reply);
            return true;
        }

        fn finish(self: *Query, reply: rpc.HandlerReply) void {
            if (self.channel) |channel| channel.sendReply(self.id, reply);
            self.destroy();
        }

        fn destroy(self: *Query) void {
            const owner = self.owner;
            if (std.mem.indexOfScalar(*Query, owner.queries.items, self)) |index| _ = owner.queries.swapRemove(index);
            self.completion.detach();
            if (self.future) |*future| _ = future.cancel(owner.window.io) catch .empty;
            self.arena.deinit();
            owner.allocator.destroy(self);
        }
    };

    fn beginQuery(self: *Accounts, provider: []const u8, kind: @FieldType(Query, "kind")) !rpc.HandlerReply {
        const query = try self.allocator.create(Query);
        errdefer self.allocator.destroy(query);
        query.* = .{ .owner = self, .arena = .init(self.allocator), .provider = undefined, .kind = kind, .completion = .{ .queue = self.window, .context = query, .run = Query.completed, .progress = true } };
        errdefer query.arena.deinit();
        query.provider = try query.arena.allocator().dupe(u8, provider);
        try self.queries.append(self.allocator, query);
        return .{ .deferred = .{ .context = query, .start = Query.start } };
    }

    pub fn activate(self: *Accounts, arena: Allocator, id: []const u8) !void {
        try self.service.activate(arena, id);
    }

    pub fn interface(self: *Accounts) auth.IAuthenticationService {
        return .{ .context = self, .get_accounts = getAccounts, .create_session = createSession, .sign_out = signOut };
    }

    pub fn accounts(self: *Accounts, arena: Allocator, id: []const u8) !std.json.Value {
        const entries = try self.service.getAccounts(arena, id);
        var result = std.json.Array.init(arena);
        for (entries) |account| {
            var data: std.json.ObjectMap = .empty;
            try data.put(arena, "id", .{ .string = account.id });
            try data.put(arena, "label", .{ .string = account.label });
            try result.append(.{ .object = data });
        }
        return .{ .array = result };
    }

    fn getAccounts(context: *anyopaque, arena: Allocator, id: []const u8) ![]const auth.AuthenticationSessionAccount {
        const self: *Accounts = @ptrCast(@alignCast(context));
        return self.service.getAccounts(arena, id);
    }

    fn createSession(context: *anyopaque, provider: []const u8, requested_scopes: []const []const u8) !void {
        const self: *Accounts = @ptrCast(@alignCast(context));
        if (self.signing_in != null) return;
        var scopes = std.json.Array.init(self.allocator);
        defer scopes.deinit();
        for (requested_scopes) |scope| try scopes.append(.{ .string = scope });
        self.signing_in = try self.host.call(actor, "$createSession", &.{ .{ .json = .{ .string = provider } }, .{ .json = .{ .array = scopes } }, .{ .json = .{ .object = .empty } } }, null, .{ .context = self, .callback = signedIn });
    }

    fn signedIn(context: *anyopaque, reply: rpc.Reply) void {
        const self: *Accounts = @ptrCast(@alignCast(context));
        self.signing_in = null;
        self.statusbar.showHint(if (reply == .json and field(reply.json, "id") != null) "Signed in" else "Account sign-in did not complete");
        self.changed = true;
    }

    fn signOut(context: *anyopaque, provider_id: []const u8, account_label: []const u8) !void {
        const self: *Accounts = @ptrCast(@alignCast(context));
        var scratch = std.heap.ArenaAllocator.init(self.allocator);
        defer scratch.deinit();
        try self.service.signOut(scratch.allocator(), provider_id, account_label);
        self.statusbar.showHint("Signed out");
        self.changed = true;
    }

    fn transport(self: *Accounts) auth_service.Transport {
        return .{ .context = self, .activate = transportActivate, .get_sessions = transportGetSessions, .remove_session = transportRemoveSession };
    }

    fn transportActivate(context: *anyopaque, arena: Allocator, id: []const u8) !void {
        const self: *Accounts = @ptrCast(@alignCast(context));
        const event = try std.mem.concat(arena, u8, &.{ "onAuthenticationRequest:", id });
        _ = try self.requestRpc(arena, proxy(protocol.ExtHostContext.ExtHostExtensionService), "$activateByEvent", &.{ .{ .json = .{ .string = event } }, .{ .json = .{ .integer = 0 } } }, null, 5000);
    }

    fn transportGetSessions(context: *anyopaque, arena: Allocator, id: []const u8, scopes: ?std.json.Value, options: ?std.json.Value) !std.json.Value {
        const self: *Accounts = @ptrCast(@alignCast(context));
        const scopes_arg: rpc.Arg = if (scopes) |value| .{ .json = value } else .undefined;
        const options_arg: rpc.Arg = if (options) |value| .{ .json = value } else .{ .json = .{ .object = .empty } };
        return self.requestRpc(arena, actor, "$getSessions", &.{ .{ .json = .{ .string = id } }, scopes_arg, options_arg }, null, 5000);
    }

    fn transportRemoveSession(context: *anyopaque, arena: Allocator, provider: []const u8, id: []const u8) !void {
        const self: *Accounts = @ptrCast(@alignCast(context));
        _ = try self.requestRpc(arena, actor, "$removeSession", &.{ .{ .json = .{ .string = provider } }, .{ .json = .{ .string = id } } }, null, 5000);
    }

    pub fn field(value: std.json.Value, name: []const u8) ?[]const u8 {
        if (value != .object) return null;
        const item = value.object.get(name) orelse return null;
        return if (item == .string) item.string else null;
    }
};
