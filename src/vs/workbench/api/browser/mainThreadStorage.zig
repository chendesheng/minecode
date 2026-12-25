// Port of `src/vs/workbench/api/browser/mainThreadStorage.ts`.
//
// Terminal adaptation: the workbench's persistent storage service owns the
// data; there is no profile storage migration or settings sync. Shared
// (profile) extension state changes are forwarded to ExtHostStorage, like the
// upstream cross-window listener.
// Raw extension state is stored as JSON text under the extension id, exactly
// like `IExtensionStorageService.getExtensionStateRaw`/`setExtensionState`.
const std = @import("std");
const Allocator = std.mem.Allocator;
const rpc = @import("../../services/extensions/common/rpcProtocol.zig");
const protocol = @import("../common/extHost.protocol.zig");
const storage_mod = @import("../../../platform/storage/common/storage.zig");
const StorageService = storage_mod.StorageService;
const StorageScope = storage_mod.StorageScope;
const StorageTarget = storage_mod.StorageTarget;
const StorageValue = storage_mod.StorageValue;

pub const MainThreadStorage = struct {
    allocator: Allocator,
    storage: storage_mod.IStorageService,
    owned: ?*StorageService = null,
    host: ?*@import("../../services/extensions/common/extensionHostManager.zig").HostManager = null,
    watched_shared: std.StringHashMapUnmanaged(void) = .empty,
    change_listener: ?usize = null,
    writing_self: bool = false,

    pub fn init(allocator: Allocator) !MainThreadStorage {
        const owned = try StorageService.init(allocator);
        errdefer owned.deinit();
        return .{
            .allocator = allocator,
            .storage = owned.api,
            .owned = owned,
        };
    }

    /// The application passes its shared workbench storage so extension state
    /// has the same lifetime and persistence as every other workbench memento.
    pub fn initWithStorage(allocator: Allocator, shared: storage_mod.IStorageService) MainThreadStorage {
        return .{ .allocator = allocator, .storage = shared };
    }

    pub fn attachHost(self: *MainThreadStorage, host: *@import("../../services/extensions/common/extensionHostManager.zig").HostManager) !void {
        self.host = host;
        if (self.storage.on_did_change_value) |emitter| {
            self.change_listener = try emitter.listen(self, onStorageChanged);
        }
    }

    pub fn deinit(self: *MainThreadStorage) void {
        if (self.storage.on_did_change_value) |emitter| {
            if (self.change_listener) |listener| emitter.unlisten(listener);
        }
        self.change_listener = null;
        var watched = self.watched_shared.keyIterator();
        while (watched.next()) |key| self.allocator.free(key.*);
        self.watched_shared.deinit(self.allocator);
        if (self.owned) |owned| owned.deinit();
        self.owned = null;
    }

    pub fn invoke(
        self: *MainThreadStorage,
        method: []const u8,
        args: []const rpc.Arg,
        arena: Allocator,
    ) !rpc.HandlerReply {
        if (std.mem.eql(u8, method, "$initializeExtensionStorage")) {
            const shared = boolArg(args, 0) orelse return error.InvalidArguments;
            const extension_id = stringArg(args, 1) orelse return error.InvalidArguments;
            if (shared and !self.watched_shared.contains(extension_id)) {
                const owned = try self.allocator.dupe(u8, extension_id);
                errdefer self.allocator.free(owned);
                try self.watched_shared.put(self.allocator, owned, {});
            }
            const raw = self.storage.get(extension_id, scopeFor(shared), null);
            if (raw) |value| {
                return .{ .json = .{ .string = try arena.dupe(u8, value) } };
            }
            return .empty;
        }
        if (std.mem.eql(u8, method, "$setValue")) {
            const shared = boolArg(args, 0) orelse return error.InvalidArguments;
            const extension_id = stringArg(args, 1) orelse return error.InvalidArguments;
            const value = valueArg(args, 2) orelse return error.InvalidArguments;
            var output: std.Io.Writer.Allocating = .init(arena);
            try std.json.Stringify.value(value, .{}, &output.writer);
            self.writing_self = true;
            defer self.writing_self = false;
            try self.storage.store(extension_id, .{ .string = output.written() }, scopeFor(shared), .machine);
            return .empty;
        }
        if (std.mem.eql(u8, method, "$registerExtensionStorageKeysToSync")) {
            // No settings sync in the terminal workbench.
            return .empty;
        }
        if (methodKind(method) == .request) {
            return .{ .err = .{ .name = "Unsupported", .message = method } };
        }
        return .empty;
    }
};

fn scopeFor(shared: bool) StorageScope {
    return if (shared) .profile else .workspace;
}

fn onStorageChanged(event: storage_mod.IStorageValueChangeEvent, self: *MainThreadStorage) !void {
    if (self.writing_self or event.scope != .profile or !self.watched_shared.contains(event.key)) return;
    const raw = self.storage.get(event.key, .profile, null) orelse return;
    const host = self.host orelse return;
    const actor = @import("../common/extHostProxy.zig").identifierFromEnum(@import("../common/extHost.protocol.zig").ExtHostContext.ExtHostStorage);
    try host.notify(actor, "$acceptValue", &.{
        .{ .json = .{ .bool = true } },
        .{ .json = .{ .string = event.key } },
        .{ .json = .{ .string = raw } },
    });
}

fn methodKind(method: []const u8) protocol.MethodKind {
    for (protocol.MainThreadStorage.methods) |candidate| {
        if (std.mem.eql(u8, candidate.name, method)) return candidate.kind;
    }
    return .notification;
}

fn boolArg(args: []const rpc.Arg, index: usize) ?bool {
    if (index >= args.len or args[index] != .json or args[index].json != .bool) return null;
    return args[index].json.bool;
}

fn stringArg(args: []const rpc.Arg, index: usize) ?[]const u8 {
    if (index >= args.len or args[index] != .json or args[index].json != .string) return null;
    return args[index].json.string;
}

fn valueArg(args: []const rpc.Arg, index: usize) ?std.json.Value {
    if (index >= args.len or args[index] != .json) return null;
    return args[index].json;
}

test "MainThreadStorage: mementos are stored per scope" {
    const allocator = std.testing.allocator;
    var actor = try MainThreadStorage.init(allocator);
    defer actor.deinit();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();

    var initialize_args = [_]rpc.Arg{
        .{ .json = .{ .bool = false } },
        .{ .json = .{ .string = "vscode.typescript-language-features" } },
    };
    try std.testing.expectEqual(rpc.HandlerReply.empty, try actor.invoke("$initializeExtensionStorage", &initialize_args, scratch));

    var value: std.json.ObjectMap = .empty;
    try value.put(scratch, "suggestTS7NoPlugins.dismissed", .{ .bool = true });
    var set_args = [_]rpc.Arg{
        .{ .json = .{ .bool = false } },
        .{ .json = .{ .string = "vscode.typescript-language-features" } },
        .{ .json = .{ .object = value } },
    };
    try std.testing.expectEqual(rpc.HandlerReply.empty, try actor.invoke("$setValue", &set_args, scratch));

    const reply = try actor.invoke("$initializeExtensionStorage", &initialize_args, scratch);
    try std.testing.expect(reply == .json);
    try std.testing.expect(std.mem.indexOf(u8, reply.json.string, "suggestTS7NoPlugins") != null);

    var shared_args = [_]rpc.Arg{
        .{ .json = .{ .bool = true } },
        .{ .json = .{ .string = "vscode.typescript-language-features" } },
    };
    try std.testing.expectEqual(rpc.HandlerReply.empty, try actor.invoke("$initializeExtensionStorage", &shared_args, scratch));
}

test "MainThreadStorage: shared workbench storage survives adapter recreation" {
    const allocator = std.testing.allocator;
    var store = try StorageService.init(allocator);
    defer store.deinit();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    var set_args = [_]rpc.Arg{
        .{ .json = .{ .bool = true } },
        .{ .json = .{ .string = "publisher.extension" } },
        .{ .json = .{ .object = .empty } },
    };
    {
        var actor = MainThreadStorage.initWithStorage(allocator, store.api);
        defer actor.deinit();
        try std.testing.expectEqual(rpc.HandlerReply.empty, try actor.invoke("$setValue", &set_args, scratch));
    }
    try std.testing.expect(store.get("publisher.extension", .profile, null) != null);
    var initialize_args = [_]rpc.Arg{
        .{ .json = .{ .bool = true } },
        .{ .json = .{ .string = "publisher.extension" } },
    };
    var actor = MainThreadStorage.initWithStorage(allocator, store.api);
    defer actor.deinit();
    const reply = try actor.invoke("$initializeExtensionStorage", &initialize_args, scratch);
    try std.testing.expectEqualStrings("{}", reply.json.string);
}

test "MainThreadStorage: $setValue suppresses self-echoing onStorageChanged" {
    const allocator = std.testing.allocator;
    var store = try StorageService.init(allocator);
    defer store.deinit();
    var actor = MainThreadStorage.initWithStorage(allocator, store.api);
    defer actor.deinit();
    // Attach listener directly without a live HostManager; if writing_self
    // did not suppress the callback, `onStorageChanged` would run during `$setValue`.
    var echoed = false;
    const Spy = struct {
        flag: *bool,
        actor: *MainThreadStorage,
        fn onChange(event: storage_mod.IStorageValueChangeEvent, self: *@This()) !void {
            if (!self.actor.writing_self and event.scope == .profile) self.flag.* = true;
        }
    };
    var spy = Spy{ .flag = &echoed, .actor = &actor };
    const listener = try store.api.on_did_change_value.?.listen(&spy, Spy.onChange);
    defer store.api.on_did_change_value.?.unlisten(listener);

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    var init_args = [_]rpc.Arg{
        .{ .json = .{ .bool = true } },
        .{ .json = .{ .string = "publisher.ext" } },
    };
    _ = try actor.invoke("$initializeExtensionStorage", &init_args, scratch);
    var set_args = [_]rpc.Arg{
        .{ .json = .{ .bool = true } },
        .{ .json = .{ .string = "publisher.ext" } },
        .{ .json = .{ .object = .empty } },
    };
    _ = try actor.invoke("$setValue", &set_args, scratch);
    try std.testing.expect(!echoed);
    // External write outside `$setValue` IS observed.
    try store.api.store("publisher.ext", .{ .string = "{\"k\":1}" }, .profile, .machine);
    try std.testing.expect(echoed);
}
