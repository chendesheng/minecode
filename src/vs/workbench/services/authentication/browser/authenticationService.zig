// Port of the provider/session subset of
// `src/vs/workbench/services/authentication/browser/authenticationService.ts`.
//
// The bridge supplies the extension-host transport; this service owns the
// registered-provider table, account enumeration, session removal and the
// persistent account-access policy. The remaining interactive consent and
// account-menu flow stays at the RPC boundary until its UI services are typed.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Event = @import("../../../../base/common/event.zig");
const storage = @import("../../../../platform/storage/common/storage.zig");
const Account = @import("../common/authentication.zig").AuthenticationSessionAccount;
const browser_authenticationAccessService = @import("authenticationAccessService.zig");

pub const Transport = struct {
    context: *anyopaque,
    activate: *const fn (*anyopaque, Allocator, []const u8) anyerror!void,
    get_sessions: *const fn (*anyopaque, Allocator, []const u8, ?std.json.Value, ?std.json.Value) anyerror!std.json.Value,
    remove_session: *const fn (*anyopaque, Allocator, []const u8, []const u8) anyerror!void,
};

const Provider = struct {
    label: []u8,

    fn free(self: Provider, allocator: Allocator) void {
        allocator.free(self.label);
    }
};

pub const AuthenticationService = struct {
    allocator: Allocator,
    transport: Transport,
    access: *browser_authenticationAccessService.AuthenticationAccessService,
    providers: std.StringArrayHashMapUnmanaged(Provider) = .empty,
    onDidRegisterProvider: Event.Emitter([]const u8),
    onDidUnregisterProvider: Event.Emitter([]const u8),

    pub fn init(allocator: Allocator, transport: Transport, storage_service: storage.IStorageService, trusted: []const []const u8) !*AuthenticationService {
        const access = try browser_authenticationAccessService.AuthenticationAccessService.init(allocator, storage_service, trusted);
        errdefer access.deinit();
        const self = try allocator.create(AuthenticationService);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .transport = transport,
            .access = access,
            .onDidRegisterProvider = Event.Emitter([]const u8).init(allocator),
            .onDidUnregisterProvider = Event.Emitter([]const u8).init(allocator),
        };
        return self;
    }

    pub fn deinit(self: *AuthenticationService) void {
        var iterator = self.providers.iterator();
        while (iterator.next()) |entry| {
            entry.value_ptr.free(self.allocator);
            self.allocator.free(entry.key_ptr.*);
        }
        self.providers.deinit(self.allocator);
        self.onDidRegisterProvider.deinit();
        self.onDidUnregisterProvider.deinit();
        self.access.deinit();
        self.allocator.destroy(self);
    }

    pub fn register(self: *AuthenticationService, id: []const u8, provider_label: []const u8) !void {
        if (self.providers.contains(id)) return;
        const id_copy = try self.allocator.dupe(u8, id);
        errdefer self.allocator.free(id_copy);
        const label_copy = try self.allocator.dupe(u8, provider_label);
        errdefer self.allocator.free(label_copy);
        try self.providers.put(self.allocator, id_copy, .{ .label = label_copy });
        self.onDidRegisterProvider.fire(id) catch |err| std.log.scoped(.authentication).warn("provider register listener failed: {s}", .{@errorName(err)});
    }

    pub fn unregister(self: *AuthenticationService, id: []const u8) void {
        if (self.providers.fetchOrderedRemove(id)) |entry| {
            entry.value.free(self.allocator);
            self.allocator.free(entry.key);
            self.onDidUnregisterProvider.fire(id) catch |err| std.log.scoped(.authentication).warn("provider unregister listener failed: {s}", .{@errorName(err)});
        }
    }

    pub fn isRegistered(self: *const AuthenticationService, id: []const u8) bool {
        return self.providers.contains(id);
    }

    pub fn label(self: *const AuthenticationService, id: []const u8) ?[]const u8 {
        const provider = self.providers.get(id) orelse return null;
        return provider.label;
    }

    pub fn activate(self: *AuthenticationService, allocator: Allocator, id: []const u8) !void {
        if (self.isRegistered(id)) return;
        try self.transport.activate(self.transport.context, allocator, id);
    }

    pub fn getSessions(self: *AuthenticationService, allocator: Allocator, id: []const u8, scopes: ?std.json.Value, options: ?std.json.Value) !std.json.Value {
        return self.transport.get_sessions(self.transport.context, allocator, id, scopes, options);
    }

    /// Accounts are de-duplicated by label in provider order, matching the
    /// upstream `AuthenticationService.getAccounts` contract.
    pub fn getAccounts(self: *AuthenticationService, allocator: Allocator, id: []const u8) ![]const Account {
        var scratch = std.heap.ArenaAllocator.init(self.allocator);
        defer scratch.deinit();
        const a = scratch.allocator();
        try self.activate(a, id);
        const sessions = try self.getSessions(a, id, null, null);
        if (sessions != .array) return error.AuthenticationProviderUnavailable;
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        defer seen.deinit(allocator);
        var accounts: std.ArrayList(Account) = .empty;
        errdefer {
            for (accounts.items) |account| {
                allocator.free(account.id);
                allocator.free(account.label);
            }
            accounts.deinit(allocator);
        }
        for (sessions.array.items) |session| {
            if (session != .object) continue;
            const account = session.object.get("account") orelse continue;
            const account_id = field(account, "id") orelse continue;
            const label_value = field(account, "label") orelse continue;
            if ((try seen.getOrPut(allocator, label_value)).found_existing) continue;
            try accounts.append(allocator, .{ .id = try allocator.dupe(u8, account_id), .label = try allocator.dupe(u8, label_value) });
        }
        return accounts.toOwnedSlice(allocator);
    }

    pub fn signOut(self: *AuthenticationService, allocator: Allocator, provider_id: []const u8, account_label: []const u8) !void {
        var scratch = std.heap.ArenaAllocator.init(allocator);
        defer scratch.deinit();
        const sessions = try self.getSessions(scratch.allocator(), provider_id, null, null);
        if (sessions != .array) return error.AuthenticationProviderUnavailable;
        for (sessions.array.items) |session| {
            if (session != .object) continue;
            const id = field(session, "id") orelse continue;
            const account = session.object.get("account") orelse continue;
            if (!std.mem.eql(u8, account_label, field(account, "label") orelse continue)) continue;
            try self.transport.remove_session(self.transport.context, scratch.allocator(), provider_id, id);
        }
        self.access.removeAllowedExtensions(provider_id, account_label);
    }

    fn field(value: std.json.Value, name: []const u8) ?[]const u8 {
        if (value != .object) return null;
        const item = value.object.get(name) orelse return null;
        return if (item == .string) item.string else null;
    }
};

pub fn getAccounts(allocator: Allocator, sessions: []const Account) ![]const Account {
    return dedupeAccounts(allocator, sessions);
}

fn dedupeAccounts(allocator: Allocator, sessions: []const Account) ![]const Account {
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    defer seen.deinit(allocator);
    var accounts: std.ArrayList(Account) = .empty;
    errdefer accounts.deinit(allocator);
    for (sessions) |account| {
        if ((try seen.getOrPut(allocator, account.label)).found_existing) continue;
        try accounts.append(allocator, account);
    }
    return accounts.toOwnedSlice(allocator);
}
