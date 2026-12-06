// Port of contributed terminal profiles and provider ownership in
// src/vs/workbench/contrib/terminal/browser/terminalProfileService.ts.
// Native shell detection stays at the platform terminalProfiles boundary.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Window = @import("../../../../base/common/windowDispatch.zig").Queue;
const extension_points = @import("../../../services/extensions/common/extensionsRegistry.zig");

pub const Profile = struct { extension_id: []const u8, id: []const u8, title: []const u8 };
pub const Host = struct {
    context: *anyopaque,
    activate: *const fn (*anyopaque, Allocator, []const u8) anyerror!void,
    create: *const fn (*anyopaque, Allocator, []const u8) anyerror!void,
};

pub const TerminalProfileService = struct {
    allocator: Allocator,
    window: ?*Window,
    storage: std.heap.ArenaAllocator,
    profiles: std.ArrayList(Profile) = .empty,
    providers: std.ArrayList(Profile) = .empty,
    host: ?Host = null,
    requests: std.Io.Group = .init,

    pub fn init(a: Allocator, window: ?*Window) TerminalProfileService {
        return .{ .allocator = a, .window = window, .storage = .init(a) };
    }

    pub fn deinit(self: *TerminalProfileService) void {
        self.detach();
        self.storage.deinit();
    }

    pub fn detach(self: *TerminalProfileService) void {
        if (self.window) |window| self.requests.cancel(window.io);
        self.host = null;
        self.profiles = .empty;
        self.providers = .empty;
        _ = self.storage.reset(.free_all);
    }

    pub fn attach(self: *TerminalProfileService, host: Host) void {
        self.host = host;
    }

    pub fn declare(self: *TerminalProfileService, extension_id: []const u8, id: []const u8, title: []const u8) !void {
        const a = self.storage.allocator();
        try self.profiles.append(a, .{ .extension_id = try a.dupe(u8, extension_id), .id = try a.dupe(u8, id), .title = try a.dupe(u8, title) });
    }

    /// The terminal extension point supplies the full set of contributed
    /// profiles on every change, independently of registered providers.
    pub fn registerExtensionPoint(self: *TerminalProfileService, registry: *extension_points.ExtensionsRegistry) !@import("../../../../base/common/lifecycle.zig").IDisposable {
        const point = registry.getExtensionPoint("terminal") orelse try registry.registerExtensionPoint("terminal");
        return point.setHandler(.{ .context = self, .handle = acceptExtensionPointUsers });
    }

    fn acceptExtensionPointUsers(context: *anyopaque, users: []const extension_points.ExtensionPointUser, _: extension_points.ExtensionPointUserDelta) !void {
        const self: *TerminalProfileService = @ptrCast(@alignCast(context));
        self.profiles.clearRetainingCapacity();
        for (users) |user| {
            if (user.value != .object) continue;
            const profiles = user.value.object.get("profiles") orelse continue;
            if (profiles != .array) continue;
            for (profiles.array.items) |profile| {
                if (profile != .object) continue;
                const id = profile.object.get("id") orelse continue;
                const title = profile.object.get("title") orelse continue;
                if (id != .string or title != .string) continue;
                try self.declare(user.description.identifier, id.string, title.string);
            }
        }
    }

    pub fn registerProvider(self: *TerminalProfileService, extension_id: []const u8, id: []const u8) !void {
        if (self.hasProvider(extension_id, id)) return;
        const a = self.storage.allocator();
        try self.providers.append(a, .{ .extension_id = try a.dupe(u8, extension_id), .id = try a.dupe(u8, id), .title = "" });
    }

    pub fn unregisterProvider(self: *TerminalProfileService, id: []const u8) void {
        for (self.providers.items, 0..) |provider, index| {
            if (std.mem.eql(u8, provider.id, id)) {
                _ = self.providers.orderedRemove(index);
                return;
            }
        }
    }

    fn hasProvider(self: *const TerminalProfileService, extension_id: []const u8, id: []const u8) bool {
        for (self.providers.items) |provider| {
            if (std.ascii.eqlIgnoreCase(provider.extension_id, extension_id) and std.mem.eql(u8, provider.id, id)) return true;
        }
        return false;
    }

    pub fn create(self: *TerminalProfileService, extension_id: []const u8, id: []const u8) !void {
        // The menu's storage is released as soon as it closes. Capture the
        // selected identity before the window-owned activation fiber runs.
        const request = try self.allocator.create(Request);
        errdefer self.allocator.destroy(request);
        request.* = .{ .owner = self, .arena = .init(self.allocator), .extension_id = undefined, .id = undefined };
        errdefer request.arena.deinit();
        request.extension_id = try request.arena.allocator().dupe(u8, extension_id);
        request.id = try request.arena.allocator().dupe(u8, id);
        if (self.window) |window| {
            if (window.scheduler != null) {
                try self.requests.concurrent(window.io, Request.run, .{request});
                return;
            }
        }
        request.run();
    }

    const Request = struct {
        owner: *TerminalProfileService,
        arena: std.heap.ArenaAllocator,
        extension_id: []const u8,
        id: []const u8,

        fn run(self: *Request) void {
            defer {
                self.arena.deinit();
                self.owner.allocator.destroy(self);
            }
            self.execute() catch |err| std.log.scoped(.terminal).warn("Could not create contributed terminal profile: {s}", .{@errorName(err)});
        }

        fn execute(self: *Request) !void {
            const host = self.owner.host orelse return error.ExtensionHostUnavailable;
            const a = self.arena.allocator();
            const event = try std.fmt.allocPrint(a, "onTerminalProfile:{s}", .{self.id});
            try host.activate(host.context, a, event);
            if (!self.owner.hasProvider(self.extension_id, self.id)) return error.TerminalProfileProviderNotFound;
            try host.create(host.context, a, self.id);
        }
    };
};
