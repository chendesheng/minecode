// Port of src/vs/workbench/contrib/debug/browser/debugService.ts.
// Window-owned no-debug sessions: the adapter factory comes from the extension
// host, while this service owns the lifecycle and lookup of live sessions.
const std = @import("std");
const DebugSession = @import("debugSession.zig").DebugSession;
const Allocator = std.mem.Allocator;
const Value = std.json.Value;

pub const DebugService = struct {
    allocator: Allocator,
    io: std.Io,
    sessions: std.AutoHashMapUnmanaged(u32, *DebugSession) = .empty,
    next_handle: u32 = 1,

    pub fn init(allocator: Allocator, io: std.Io) DebugService {
        return .{ .allocator = allocator, .io = io };
    }

    pub fn deinit(self: *DebugService) void {
        self.clear();
        self.sessions.deinit(self.allocator);
    }

    pub fn clear(self: *DebugService) void {
        var iterator = self.sessions.valueIterator();
        while (iterator.next()) |session| session.*.destroy(self.allocator);
        self.sessions.clearRetainingCapacity();
    }

    pub fn create(self: *DebugService, config: Value, folder: Value, parent: Value) !*DebugSession {
        const handle = self.next_handle;
        self.next_handle += 1;
        var random: [16]u8 = undefined;
        self.io.random(&random);
        random[6] = (random[6] & 0x0f) | 0x40;
        random[8] = (random[8] & 0x3f) | 0x80;
        const hex = std.fmt.bytesToHex(random, .lower);
        var id: [36]u8 = undefined;
        const name = try std.fmt.bufPrint(&id, "{s}-{s}-{s}-{s}-{s}", .{ hex[0..8], hex[8..12], hex[12..16], hex[16..20], hex[20..32] });
        const session = try DebugSession.create(self.allocator, handle, name, config, folder, parent);
        errdefer session.destroy(self.allocator);
        try self.sessions.put(self.allocator, handle, session);
        return session;
    }

    pub fn get(self: *DebugService, handle: u32) ?*DebugSession {
        return self.sessions.get(handle);
    }

    pub fn getById(self: *DebugService, id: []const u8) ?*DebugSession {
        var iterator = self.sessions.valueIterator();
        while (iterator.next()) |session| {
            if (std.mem.eql(u8, session.*.id, id)) return session.*;
        }
        return null;
    }

    pub fn collect(self: *DebugService, session: *DebugSession) void {
        if (session.starting or session.phase != .ended) return;
        _ = self.sessions.remove(session.handle);
        session.destroy(self.allocator);
    }
};
