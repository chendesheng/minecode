// Extension-host terminal completion provider from src/vs/workbench/api/browser/mainThreadTerminalService.ts.
// Converts UTF-8/UTF-16 cursor and replacement offsets and avoids duplicating
// terminal open/close lifecycle already mirrored by MainThreadTerminalService.
const std = @import("std");
const ext_host_proxy = @import("../common/extHostProxy.zig");
const manager = @import("../../services/extensions/common/extensionHostManager.zig");
const protocol = @import("../common/extHost.protocol.zig");
const rpc = @import("../../services/extensions/common/rpcProtocol.zig");
const position_converter = @import("../common/positionConverter.zig");
const proxy = ext_host_proxy.identifierFromEnum;
const shell_integration = proxy(protocol.ExtHostContext.ExtHostTerminalShellIntegration);
const api = @import("../../contrib/terminalContrib/suggest/browser/terminalCompletionService.zig");
const TerminalInstance = @import("../../contrib/terminal/browser/terminalInstance.zig").TerminalInstance;
const actor = proxy(protocol.ExtHostContext.ExtHostTerminalService);

pub const Session = struct {
    host: *manager.HostManager,
    allocator: std.mem.Allocator,
    extension_activated: bool = false,
    pending: ?u32 = null,
    results: ?api.Results = null,
    command_line: ?[]u8 = null,
    cursor_utf8: usize = 0,

    pub fn create(context: *anyopaque) !api.Session {
        const host: *manager.HostManager = @ptrCast(@alignCast(context));
        const self = try host.allocator.create(Session);
        self.* = .{ .host = host, .allocator = host.allocator };
        return .{ .service = self.interface(), .disposable = .{ .context = self, .disposeFn = dispose } };
    }

    fn dispose(context: *anyopaque) void {
        const self: *Session = @ptrCast(@alignCast(context));
        cancel(self);
        self.allocator.destroy(self);
    }

    pub fn interface(self: *Session) api.ITerminalCompletionService {
        return .{ .context = self, .provide = provide, .cancel_fn = cancel };
    }

    fn cancel(context: *anyopaque) void {
        const self: *Session = @ptrCast(@alignCast(context));
        if (self.pending) |id| self.host.rpc.cancel(id);
        self.pending = null;
        self.results = null;
        if (self.command_line) |line| self.allocator.free(line);
        self.command_line = null;
    }

    fn provide(context: *anyopaque, instance: *TerminalInstance, line: []const u8, cursor: usize, results: api.Results) !void {
        const self: *Session = @ptrCast(@alignCast(context));
        cancel(self);
        const terminal_id = rpc.Arg{ .json = .{ .integer = @intCast(instance.id) } };
        if (instance.cwd orelse instance.initial_cwd) |cwd| {
            try self.host.notify(shell_integration, "$cwdChange", &.{ terminal_id, .{ .json = .{ .string = cwd } } });
        }
        if (instance.shell_type) |shell| try self.host.notify(actor, "$acceptTerminalShellType", &.{ terminal_id, .{ .json = .{ .string = @tagName(shell) } } });
        try self.host.notify(actor, "$acceptActiveTerminalChanged", &.{terminal_id});

        self.command_line = try self.allocator.dupe(u8, line);
        self.cursor_utf8 = @min(cursor, line.len);
        self.results = results;
        errdefer cancel(self);

        if (self.extension_activated) {
            try self.requestCompletions(self.command_line.?);
            return;
        }
        // Activation is a separate RPC promise. Its reply is dispatched on
        // the window, so the terminal remains responsive while the provider
        // extension starts. Cache activation so subsequent keystrokes skip the
        // extra round-trip.
        self.pending = try self.host.call(proxy(protocol.ExtHostContext.ExtHostExtensionService), "$activateByEvent", &.{ .{ .json = .{ .string = "onTerminalShellIntegration:*" } }, .{ .json = .{ .integer = 0 } } }, null, .{ .context = self, .callback = activated });
    }

    fn activated(context: *anyopaque, reply: rpc.Reply) void {
        const self: *Session = @ptrCast(@alignCast(context));
        self.pending = null;
        const line = self.command_line orelse return;
        if (reply == .err) return receive(context, reply);
        self.extension_activated = true;
        self.requestCompletions(line) catch receive(context, .{ .err = .{ .name = "Error", .message = "Could not request terminal completions" } });
    }

    fn requestCompletions(self: *Session, line: []const u8) !void {
        var arena: std.heap.ArenaAllocator = .init(self.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const cursor_utf16 = utf8ByteOffsetToUtf16(line, self.cursor_utf8);
        var ctx: std.json.ObjectMap = .empty;
        try ctx.put(a, "commandLine", .{ .string = line });
        try ctx.put(a, "cursorIndex", .{ .integer = @intCast(cursor_utf16) });
        self.pending = try self.host.call(actor, "$provideTerminalCompletions", &.{ .{ .json = .{ .string = "vscode.terminal-suggest" } }, .{ .json = .{ .object = ctx } } }, null, .{ .context = self, .callback = receive });
    }

    fn receive(context: *anyopaque, reply: rpc.Reply) void {
        const self: *Session = @ptrCast(@alignCast(context));
        self.pending = null;
        const results = self.results orelse return;
        self.results = null;
        const line = self.command_line;
        self.command_line = null;
        defer if (line) |owned| self.allocator.free(owned);
        var items: std.ArrayList(api.Completion) = .empty;
        defer items.deinit(self.allocator);
        if (reply == .json and reply.json == .object) {
            if (reply.json.object.get("items")) |entries| {
                if (entries == .array) for (entries.array.items) |entry| {
                    const completion = parseCompletion(entry, line orelse "") orelse continue;
                    items.append(self.allocator, completion) catch break;
                };
            }
        }
        results.accept(results.context, items.items);
    }
};

fn isAscii(text: []const u8) bool {
    for (text) |byte| if (byte >= 0x80) return false;
    return true;
}

fn utf8ByteOffsetToUtf16(line: []const u8, byte_offset: usize) usize {
    const clamped = @min(byte_offset, line.len);
    if (isAscii(line)) return clamped;
    return position_converter.utf16OffsetForColumn(line, clamped + 1) -| 1;
}

fn utf16OffsetToUtf8Byte(line: []const u8, utf16_offset: usize) usize {
    if (isAscii(line)) return @min(utf16_offset, line.len);
    return @min(position_converter.columnForUtf16Offset(line, utf16_offset + 1) -| 1, line.len);
}

fn parseCompletion(entry: std.json.Value, line: []const u8) ?api.Completion {
    if (entry != .object) return null;
    const raw = entry.object.get("label") orelse return null;
    const label = if (raw == .object) raw.object.get("label") orelse return null else raw;
    const range = entry.object.get("replacementRange") orelse return null;
    if (label != .string or range != .array or range.array.items.len != 2) return null;
    const start, const end = range.array.items[0..2].*;
    if (start != .integer or end != .integer) return null;
    const start_utf16 = std.math.cast(usize, start.integer) orelse return null;
    const end_utf16 = std.math.cast(usize, end.integer) orelse return null;
    return .{ .label = label.string, .replacement_range = .{
        utf16OffsetToUtf8Byte(line, start_utf16),
        utf16OffsetToUtf8Byte(line, end_utf16),
    } };
}

test "terminalCompletionSession: converts UTF-8 and UTF-16 cursor and replacement ranges" {
    const line = "echo café foo";
    // "echo café " is 11 UTF-8 bytes ("é" is 2 bytes) and 10 UTF-16 code units.
    try std.testing.expectEqual(@as(usize, 10), utf8ByteOffsetToUtf16(line, 11));
    try std.testing.expectEqual(@as(usize, 11), utf16OffsetToUtf8Byte(line, 10));
}
