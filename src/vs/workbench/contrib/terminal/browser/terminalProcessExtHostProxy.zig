// Port of src/vs/workbench/contrib/terminal/browser/terminalProcessExtHostProxy.ts.
// The workbench owns a terminal emulator for the extension process, while the
// extension host owns its Pseudoterminal. Native launch, file descriptors
// and PID are deliberately absent from this backend.
const std = @import("std");

pub const Dimensions = struct { cols: u16, rows: u16 };
pub const Request = union(enum) {
    start: Dimensions,
    input: []const u8,
    shutdown: bool,
};

pub const Host = struct {
    context: *anyopaque,
    request: *const fn (*anyopaque, usize, Request) anyerror!void,
};

pub const TerminalProcessExtHostProxy = struct {
    id: usize,
    host: Host,
    started: bool = false,
    closed: bool = false,
    pid: ?u32 = null,

    pub fn start(self: *TerminalProcessExtHostProxy, cols: u16, rows: u16) !void {
        if (self.closed or self.started) return;
        self.started = true;
        try self.host.request(self.host.context, self.id, .{ .start = .{ .cols = cols, .rows = rows } });
    }

    pub fn input(self: *TerminalProcessExtHostProxy, data: []const u8) !void {
        if (self.closed) return;
        try self.host.request(self.host.context, self.id, .{ .input = data });
    }

    pub fn shutdown(self: *TerminalProcessExtHostProxy) void {
        if (self.closed) return;
        self.closed = true;
        self.host.request(self.host.context, self.id, .{ .shutdown = true }) catch {};
    }

    pub fn ready(self: *TerminalProcessExtHostProxy, process_id: i64) void {
        self.pid = if (process_id >= 0) std.math.cast(u32, process_id) else null;
    }

    pub fn exited(self: *TerminalProcessExtHostProxy) void {
        self.closed = true;
    }
};

test "TerminalProcessExtHostProxy: request start once, deliver input and close once" {
    const Probe = struct {
        starts: usize = 0,
        inputs: usize = 0,
        closes: usize = 0,

        fn request(context: *anyopaque, id: usize, value: Request) !void {
            const self: *@This() = @ptrCast(@alignCast(context));
            try std.testing.expectEqual(@as(usize, 42), id);
            switch (value) {
                .start => |dimensions| {
                    try std.testing.expectEqual(@as(u16, 80), dimensions.cols);
                    try std.testing.expectEqual(@as(u16, 24), dimensions.rows);
                    self.starts += 1;
                },
                .input => |data| {
                    try std.testing.expectEqualStrings("text", data);
                    self.inputs += 1;
                },
                .shutdown => |immediate| {
                    try std.testing.expect(immediate);
                    self.closes += 1;
                },
            }
        }
    };
    var probe: Probe = .{};
    var proxy: TerminalProcessExtHostProxy = .{ .id = 42, .host = .{ .context = &probe, .request = Probe.request } };
    try proxy.start(80, 24);
    try proxy.start(80, 24);
    proxy.ready(-1);
    try std.testing.expectEqual(@as(?u32, null), proxy.pid);
    try proxy.input("text");
    proxy.shutdown();
    proxy.shutdown();
    try proxy.input("ignored");
    try std.testing.expectEqual(@as(usize, 1), probe.starts);
    try std.testing.expectEqual(@as(usize, 1), probe.inputs);
    try std.testing.expectEqual(@as(usize, 1), probe.closes);
}
