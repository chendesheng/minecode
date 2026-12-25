// Port of `src/vs/workbench/api/browser/mainThreadLanguages.ts`.
// Handles language ID discovery (`$acceptLanguageIds`, `$getLanguages`),
// `$changeLanguage`, and language status items (`$setLanguageStatus`,
// `$removeLanguageStatus`).
const std = @import("std");
const language_status = @import("../../services/languageStatus/common/languageStatusService.zig");
const WorkbenchLanguageCatalog = @import("../../services/language/common/languageCatalog.zig").WorkbenchLanguageCatalog;
const IModelService = @import("../../../editor/common/services/modelService.zig").IModelService;
const parseSelector = @import("../common/extHostTypeConverters.zig").parseSelector;
const linked_text = @import("../../../base/common/linkedText.zig");
const std_uri = @import("../../../base/common/stdUri.zig");
const rpc = @import("../../services/extensions/common/rpcProtocol.zig");
const protocol = @import("../common/extHost.protocol.zig");
const ext_host_proxy = @import("../common/extHostProxy.zig");
const IDisposable = @import("../../../base/common/lifecycle.zig").IDisposable;
const Severity = @import("../../../base/common/severity.zig").Severity;
const Command = @import("../../../editor/common/languages.zig").Command;
const Allocator = std.mem.Allocator;

pub const MainThreadLanguages = struct {
    pub const Host = struct {
        context: *anyopaque,
        accept_language_ids: *const fn (*anyopaque, []const []const u8) anyerror!void,
    };

    allocator: Allocator,
    service: language_status.ILanguageStatusService,
    language_catalog: ?*WorkbenchLanguageCatalog = null,
    model_service: ?IModelService = null,
    host: ?Host = null,
    catalog_listener: ?usize = null,
    status: std.AutoHashMap(u32, *Entry),

    const Entry = struct {
        arena: std.heap.ArenaAllocator,
        registration: IDisposable = .none,
    };

    pub fn init(allocator: Allocator, service: language_status.ILanguageStatusService) MainThreadLanguages {
        return .{ .allocator = allocator, .service = service, .status = .init(allocator) };
    }

    pub fn attach(self: *MainThreadLanguages) !void {
        const catalog = self.language_catalog orelse return;
        if (self.host == null) return;
        if (self.catalog_listener == null) {
            self.catalog_listener = try catalog.on_did_change.listen(self, onLanguageCatalogChanged);
        }
        try self.pushLanguageIds();
    }

    fn onLanguageCatalogChanged(_: void, self: *MainThreadLanguages) !void {
        self.pushLanguageIds() catch {};
    }

    fn pushLanguageIds(self: *MainThreadLanguages) !void {
        const catalog = self.language_catalog orelse return;
        const host = self.host orelse return;
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const ids = try catalog.getRegisteredLanguageIds(arena.allocator());
        try host.accept_language_ids(host.context, ids);
    }

    pub fn deinit(self: *MainThreadLanguages) void {
        if (self.catalog_listener) |id| {
            if (self.language_catalog) |catalog| catalog.on_did_change.unlisten(id);
            self.catalog_listener = null;
        }
        var values = self.status.valueIterator();
        while (values.next()) |entry| self.dispose(entry.*);
        self.status.deinit();
    }

    fn dispose(self: *MainThreadLanguages, entry: *Entry) void {
        entry.registration.dispose();
        entry.arena.deinit();
        self.allocator.destroy(entry);
    }

    fn remove(self: *MainThreadLanguages, handle: u32) void {
        if (self.status.fetchRemove(handle)) |entry| self.dispose(entry.value);
    }

    pub fn invoke(self: *MainThreadLanguages, method: []const u8, args: []const rpc.Arg) !rpc.HandlerReply {
        var scratch = std.heap.ArenaAllocator.init(self.allocator);
        defer scratch.deinit();
        return self.invokeWithArena(method, args, scratch.allocator());
    }

    pub fn invokeWithArena(self: *MainThreadLanguages, method: []const u8, args: []const rpc.Arg, arena: Allocator) !rpc.HandlerReply {
        if (std.mem.eql(u8, method, "$getLanguages")) {
            var arr = std.json.Array.init(arena);
            if (self.language_catalog) |catalog| {
                const ids = try catalog.getRegisteredLanguageIds(arena);
                for (ids) |id| try arr.append(.{ .string = id });
            } else {
                try arr.append(.{ .string = "plaintext" });
            }
            return .{ .json = .{ .array = arr } };
        }
        if (std.mem.eql(u8, method, "$changeLanguage")) {
            if (args.len < 2 or args[0] != .json or args[1] != .json or args[1].json != .string) return error.InvalidArguments;
            const language_id = args[1].json.string;
            if (self.language_catalog) |catalog| {
                if (!catalog.isRegisteredLanguageId(language_id)) {
                    return .{ .err = .{
                        .name = "Error",
                        .message = std.fmt.allocPrint(arena, "Unknown language id: {s}", .{language_id}) catch "Unknown language id",
                    } };
                }
            }
            const model_service = self.model_service orelse return error.ModelNotFound;
            const resource = try std.Uri.parse(try std_uri.encodedResourceFromJson(arena, args[0].json));
            const model = model_service.getModel(resource) orelse return error.ModelNotFound;
            model.textEditorModel.setLanguage(language_id);
            return .empty;
        }
        if (!std.mem.eql(u8, method, "$setLanguageStatus") and !std.mem.eql(u8, method, "$removeLanguageStatus")) {
            return ext_host_proxy.unsupportedActorReply(protocol.MainThreadLanguages.nid, method, arena);
        }
        if (args.len == 0 or args[0] != .json or args[0].json != .integer) return error.InvalidArguments;
        const handle = std.math.cast(u32, args[0].json.integer) orelse return error.InvalidArguments;
        if (std.mem.eql(u8, method, "$removeLanguageStatus")) {
            self.remove(handle);
            return .empty;
        }
        if (args.len < 2 or args[1] != .json or args[1].json != .object) return error.InvalidArguments;
        const entry = try self.allocator.create(Entry);
        errdefer self.allocator.destroy(entry);
        entry.* = .{ .arena = .init(self.allocator) };
        errdefer entry.arena.deinit();
        const entry_arena = entry.arena.allocator();
        const dto = args[1].json.object;
        const label = dto.get("label") orelse return error.InvalidArguments;
        const text = if (label == .string) label.string else if (label == .object) field(label.object, "value") else "";
        const short = if (label == .object) optionalField(label.object, "shortValue") else null;
        const severity: std.json.Value = dto.get("severity") orelse .{ .integer = 0 };
        const busy: std.json.Value = dto.get("busy") orelse .{ .bool = false };
        const detail = try entry_arena.dupe(u8, field(dto, "detail"));
        const value: language_status.ILanguageStatus = .{
            .id = try entry_arena.dupe(u8, field(dto, "id")),
            .name = try entry_arena.dupe(u8, field(dto, "name")),
            .selector = try parseSelector(entry_arena, dto.get("selector") orelse return error.InvalidArguments),
            .severity = if (severity == .integer and severity.integer >= 0 and severity.integer <= 3) @fromBackingInt(@intCast(severity.integer)) else Severity.Ignore,
            .label = try entry_arena.dupe(u8, text),
            .short_label = if (short) |label_text| try entry_arena.dupe(u8, label_text) else null,
            .detail = try linked_text.parseLinkedText(entry_arena, detail),
            .busy = busy == .bool and busy.bool,
            .source = try entry_arena.dupe(u8, field(dto, "source")),
            .command = try parseCommand(entry_arena, dto.get("command") orelse .null),
            .accessibility_label = try parseAccessibility(entry_arena, dto.get("accessibilityInfo") orelse .null, "label"),
            .accessibility_role = try parseAccessibility(entry_arena, dto.get("accessibilityInfo") orelse .null, "role"),
        };
        try self.status.ensureUnusedCapacity(1);
        self.remove(handle);
        entry.registration = try self.service.addStatus(value);
        self.status.putAssumeCapacity(handle, entry);
        return .empty;
    }
};

fn optionalField(object: std.json.ObjectMap, name: []const u8) ?[]const u8 {
    const value = object.get(name) orelse return null;
    return if (value == .string) value.string else null;
}

fn field(object: std.json.ObjectMap, name: []const u8) []const u8 {
    return optionalField(object, name) orelse "";
}

fn parseAccessibility(arena: Allocator, value: std.json.Value, name: []const u8) !?[]const u8 {
    if (value != .object) return null;
    const data = optionalField(value.object, name) orelse return null;
    return try arena.dupe(u8, data);
}

fn parseCommand(arena: Allocator, value: std.json.Value) !?Command {
    if (value != .object) return null;
    const id = optionalField(value.object, "id") orelse return null;
    const arguments = if (value.object.get("arguments")) |args| blk: {
        const serialized = try std.json.Stringify.valueAlloc(arena, args, .{});
        break :blk try std.json.parseFromSliceLeaky(std.json.Value, arena, serialized, .{ .allocate = .alloc_always });
    } else null;
    return .{ .id = try arena.dupe(u8, id), .title = try arena.dupe(u8, field(value.object, "title")), .arguments = arguments };
}
