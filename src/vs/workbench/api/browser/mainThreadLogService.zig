// Port of `src/vs/workbench/api/browser/mainThreadLogService.ts`.
const std = @import("std");
const rpc = @import("../../services/extensions/common/rpcProtocol.zig");
const protocol = @import("../common/extHost.protocol.zig");
const ext_host_proxy = @import("../common/extHostProxy.zig");
const std_uri = @import("../../../base/common/stdUri.zig");
const FileLoggerService = @import("../../../platform/log/common/fileLog.zig").FileLoggerService;
const LogLevel = @import("../../../platform/log/common/log.zig").LogLevel;
const Allocator = std.mem.Allocator;

pub const MainThreadLoggerService = struct {
    pub const Host = struct {
        context: *anyopaque,
        set_log_level: *const fn (*anyopaque, LogLevel, ?std.Uri) anyerror!void,
    };

    service: *FileLoggerService,
    host: ?Host = null,
    level_listener: ?usize = null,

    pub fn init(service: *FileLoggerService, host: ?Host) MainThreadLoggerService {
        return .{
            .service = service,
            .host = host,
        };
    }

    pub fn attach(self: *MainThreadLoggerService) !void {
        if (self.host == null or self.level_listener != null) return;
        self.level_listener = try self.service.on_did_change_log_level.listen(self, onLogLevelChanged);
    }

    pub fn deinit(self: *MainThreadLoggerService) void {
        if (self.level_listener) |listener| {
            self.service.on_did_change_log_level.unlisten(listener);
            self.level_listener = null;
        }
    }

    fn onLogLevelChanged(change: FileLoggerService.LogLevelChange, self: *MainThreadLoggerService) !void {
        const host = self.host orelse return;
        try host.set_log_level(host.context, change.level, change.resource);
    }

    pub fn invoke(self: *MainThreadLoggerService, method: []const u8, args: []const rpc.Arg, arena: Allocator) !rpc.HandlerReply {
        if (args.len == 0 or args[0] != .json) return error.InvalidArguments;
        if (std.mem.eql(u8, method, "$registerLogger")) {
            if (args[0].json != .object) return error.InvalidArguments;
            const dto = args[0].json.object;
            const resource = try uri(arena, dto.get("resource") orelse return error.InvalidArguments);
            _ = try self.service.registerLogger(resource, self.parseOptions(args[0].json));
            return .empty;
        }
        const resource = try uri(arena, args[0].json);
        if (std.mem.eql(u8, method, "$createLogger")) {
            try self.service.createLogger(resource, self.parseOptions(if (args.len > 1 and args[1] == .json) args[1].json else .null));
        } else if (std.mem.eql(u8, method, "$log")) {
            if (args.len < 2 or args[1] != .json or args[1].json != .array) return error.InvalidArguments;
            const messages = args[1].json.array.items;
            const entries = try arena.alloc(FileLoggerService.Entry, messages.len);
            for (messages, entries) |message, *entry| {
                if (message != .array or message.array.items.len != 2) return error.InvalidArguments;
                const level = message.array.items[0];
                const text = message.array.items[1];
                if (level != .integer or level.integer < 0 or level.integer > 5 or text != .string) return error.InvalidArguments;
                entry.* = .{ .level = @fromBackingInt(@intCast(level.integer)), .message = text.string };
            }
            try self.service.appendBatch(resource, entries);
        } else if (std.mem.eql(u8, method, "$flush")) {
            // FileLoggerService writes are synchronous at the native file
            // service boundary; the bytes are already available to the view.
            if ((try self.service.getLogger(resource)) == null) return error.LoggerNotCreated;
        } else if (std.mem.eql(u8, method, "$deregisterLogger")) {
            try self.service.deregisterLogger(resource);
        } else if (std.mem.eql(u8, method, "$setVisibility")) {
            if (args.len < 2 or args[1] != .json or args[1].json != .bool) return error.InvalidArguments;
            try self.service.setVisibility(resource, args[1].json.bool);
        } else return ext_host_proxy.unsupportedActorReply(protocol.MainThreadLogger.nid, method, arena);
        return .empty;
    }

    fn parseOptions(self: *const MainThreadLoggerService, value: std.json.Value) FileLoggerService.Options {
        if (value != .object) return .{ .level = self.service.default_level };
        const object = value.object;
        const raw_level = object.get("logLevel") orelse std.json.Value.null;
        const resolved_level: LogLevel = switch (raw_level) {
            .integer => |n| if (n >= 0 and n <= 5) @fromBackingInt(@intCast(n)) else self.service.default_level,
            // Upstream uses `logLevel: 'always'` for raw output channels so
            // messages are never filtered by the default log level.
            .string => |s| if (std.mem.eql(u8, s, "always")) LogLevel.trace else self.service.default_level,
            else => self.service.default_level,
        };
        return .{
            .id = string(object, "id"),
            .name = string(object, "name"),
            .extension_id = string(object, "extensionId"),
            .level = resolved_level,
            .raw = boolean(object, "donotUseFormatters"),
            .hidden = boolean(object, "hidden"),
            .no_rotation = boolean(object, "donotRotate"),
        };
    }
};

fn uri(arena: Allocator, value: std.json.Value) !std.Uri {
    return std.Uri.parse(try std_uri.encodedResourceFromJson(arena, value));
}

fn string(object: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const value = object.get(key) orelse return null;
    return if (value == .string) value.string else null;
}

fn boolean(object: std.json.ObjectMap, key: []const u8) bool {
    const value = object.get(key) orelse return false;
    return value == .bool and value.bool;
}
