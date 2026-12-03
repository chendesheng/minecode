// Benchmark suite for the native Zig JSON language service port
// (`jsonc-parser`, `vscode-json-languageservice`, and `JsonService`).
//
// Measures wall time (ns/op) and heap allocation activity (allocs/op, bytes/op,
// live_delta) across scanning, parsing, formatting, TextDocument edits, schema
// loading/resolution, validation, completion, hover, document symbols, colors,
// folding, links, selection ranges, sorting, and incremental JsonService editing.
//
// Run with:
//   zig build bench-json -Doptimize=ReleaseFast
//   zig build bench-json -Doptimize=ReleaseFast -Djson-bench-filter="validation"
const std = @import("std");
const build_options = @import("build_options");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const jsonc = @import("../../jsonc-parser/src/main.zig");
const ls_mod = @import("../../vscode-json-languageservice/src/jsonLanguageService.zig");
const json_service_mod = @import("../jsonService.zig");

const TextDocument = ls_mod.TextDocument;
const ContentChange = ls_mod.text_document.ContentChange;
const Position = ls_mod.Position;
const Range = ls_mod.Range;
const LanguageService = ls_mod.LanguageService;
const SchemaRequestResult = ls_mod.types.SchemaRequestResult;
const SchemaRequestService = ls_mod.SchemaRequestService;
const WorkspaceContextService = ls_mod.WorkspaceContextService;
const JsonService = json_service_mod.JsonService;

const fixtures_base = "src/vs/workbench/services/language/common/jsonLanguageService/vscode-json-languageservice/src/test/fixtures";

fn enabled() bool {
    return build_options.bench;
}

fn nowNs(io: Io) i64 {
    return @intCast(std.Io.Timestamp.now(io, .awake).toNanoseconds());
}

const CountingAllocator = struct {
    child: Allocator,
    allocs: usize = 0,
    resizes: usize = 0,
    remaps: usize = 0,
    frees: usize = 0,
    requested_bytes: usize = 0,
    live_bytes: usize = 0,

    const Snapshot = struct {
        allocs: usize,
        resizes: usize,
        remaps: usize,
        frees: usize,
        requested_bytes: usize,
        live_bytes: usize,
    };

    fn snapshot(self: *const CountingAllocator) Snapshot {
        return .{
            .allocs = self.allocs,
            .resizes = self.resizes,
            .remaps = self.remaps,
            .frees = self.frees,
            .requested_bytes = self.requested_bytes,
            .live_bytes = self.live_bytes,
        };
    }

    fn allocator(self: *CountingAllocator) Allocator {
        return .{
            .ptr = self,
            .vtable = &.{
                .alloc = alloc,
                .resize = resize,
                .remap = remap,
                .free = free,
            },
        };
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        const ptr = self.child.rawAlloc(len, alignment, ret_addr);
        if (ptr != null) {
            self.allocs += 1;
            self.requested_bytes += len;
            self.live_bytes += len;
        }
        return ptr;
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        const ok = self.child.rawResize(memory, alignment, new_len, ret_addr);
        if (ok) {
            self.resizes += 1;
            if (new_len > memory.len) {
                const delta = new_len - memory.len;
                self.requested_bytes += delta;
                self.live_bytes += delta;
            } else {
                self.live_bytes -|= (memory.len - new_len);
            }
        }
        return ok;
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        const ptr = self.child.rawRemap(memory, alignment, new_len, ret_addr);
        if (ptr != null) {
            self.remaps += 1;
            if (new_len > memory.len) {
                const delta = new_len - memory.len;
                self.requested_bytes += delta;
                self.live_bytes += delta;
            } else {
                self.live_bytes -|= (memory.len - new_len);
            }
        }
        return ptr;
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        self.frees += 1;
        self.live_bytes -|= memory.len;
        self.child.rawFree(memory, alignment, ret_addr);
    }
};

fn reportMetric(
    name: []const u8,
    ops: usize,
    elapsed_ns: i64,
    before: CountingAllocator.Snapshot,
    after: CountingAllocator.Snapshot,
    sink: usize,
) void {
    const ops_f: f64 = @floatFromInt(@max(ops, 1));
    const ns_per_op = @as(f64, @floatFromInt(elapsed_ns)) / ops_f;
    const allocs_delta = after.allocs - before.allocs;
    const allocs_per_op = @as(f64, @floatFromInt(allocs_delta)) / ops_f;
    const bytes_delta = after.requested_bytes - before.requested_bytes;
    const bytes_per_op = @as(f64, @floatFromInt(bytes_delta)) / ops_f;
    const live_delta: i64 = @as(i64, @intCast(after.live_bytes)) - @as(i64, @intCast(before.live_bytes));
    std.debug.print(
        "[json-bench] {s:<48} ops={d:<4} {d:>11.1} ns/op  allocs/op={d:>9.1}  bytes/op={d:>12.1}  live_delta={d}  (sink={d})\n",
        .{ name, ops, ns_per_op, allocs_per_op, bytes_per_op, live_delta, sink },
    );
}

const BenchEnv = struct {
    counter: CountingAllocator,
    fixture_arena: std.heap.ArenaAllocator,

    fn initInPlace(self: *BenchEnv) void {
        self.counter = .{ .child = std.heap.c_allocator };
        self.fixture_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    }

    fn deinit(self: *BenchEnv) void {
        self.fixture_arena.deinit();
        std.debug.assert(self.counter.live_bytes == 0);
    }

    fn allocator(self: *BenchEnv) Allocator {
        return self.counter.allocator();
    }

    fn fixtureAllocator(self: *BenchEnv) Allocator {
        return self.fixture_arena.allocator();
    }
};

fn readFixture(allocator: Allocator, rel_path: []const u8) ![]u8 {
    const io = std.testing.io;
    const full_path = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ fixtures_base, rel_path });
    defer allocator.free(full_path);
    const file = try std.Io.Dir.cwd().openFile(io, full_path, .{});
    defer file.close(io);
    const stat = try file.stat(io);
    const buf = try allocator.alloc(u8, @intCast(stat.size));
    errdefer allocator.free(buf);
    var reader = file.reader(io, &.{});
    try reader.interface.readSliceAll(buf);
    return buf;
}

/// In-memory SchemaRequestService backed by pre-loaded fixture blobs so
/// schema benchmarks measure CPU + allocations without filesystem jitter.
const MemSchemaReq = struct {
    map: std.StringHashMapUnmanaged([]const u8) = .empty,

    fn put(self: *MemSchemaReq, a: Allocator, uri: []const u8, body: []const u8) !void {
        try self.map.put(a, uri, body);
    }

    fn getContent(ctx: *anyopaque, allocator: Allocator, raw_uri: []const u8) SchemaRequestResult {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        const clean = if (raw_uri.len > 0 and raw_uri[raw_uri.len - 1] == '#') raw_uri[0 .. raw_uri.len - 1] else raw_uri;
        if (self.map.get(clean)) |body| {
            return .{ .ok = allocator.dupe(u8, body) catch unreachable };
        }
        if (std.mem.startsWith(u8, clean, "vscode:")) {
            return .{ .ok = allocator.dupe(u8, "{\"definitions\":{\"colorGroup\":{}}}") catch unreachable };
        }
        return .{ .err = .{ .message = allocator.dupe(u8, "Not found") catch unreachable } };
    }

    fn interface(self: *MemSchemaReq) SchemaRequestService {
        return .{ .context = self, .getContentFn = getContent };
    }
};

const BenchWorkspaceCtx = struct {
    fn resolve(_: *anyopaque, allocator: Allocator, relative_path: []const u8, resource: []const u8) Allocator.Error![]u8 {
        return ls_mod.uri.resolveRelativePath(allocator, relative_path, resource);
    }

    fn interface(self: *BenchWorkspaceCtx) WorkspaceContextService {
        return .{ .context = self, .resolveRelativePathFn = resolve };
    }
};

fn buildJsoncFixture(allocator: Allocator, entries: usize) ![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, "{\n  // Leading configuration comment\n");
    for (0..entries) |i| {
        if (i % 5 == 0) {
            try out.appendSlice(allocator, "  /* Block comment describing section\n     spanning multiple lines */\n");
        }
        var line_buf: [256]u8 = undefined;
        const line = try std.fmt.bufPrint(
            &line_buf,
            "  \"section_{d:0>4}\": {{ \"name\": \"Item \\\"#{d}\\\" \\u0041\\u0042\", \"count\": {d}, \"ratio\": {d}.25, \"enabled\": {s}, \"tags\": [\"alpha\", \"beta\", \"gamma_{d}\"] }}{s} // trailing\n",
            .{ i, i, i * 3, i % 100, if (i % 2 == 0) "true" else "false", i, if (i + 1 < entries) "," else "" },
        );
        try out.appendSlice(allocator, line);
    }
    try out.appendSlice(allocator, "}\n");
    return out.toOwnedSlice(allocator);
}

fn buildMinifiedJsonFixture(allocator: Allocator, entries: usize) ![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, "{\"items\":[");
    for (0..entries) |i| {
        if (i > 0) try out.append(allocator, ',');
        var buf: [256]u8 = undefined;
        const item = try std.fmt.bufPrint(
            &buf,
            "{{\"id\":{d},\"title\":\"Record {d}\",\"active\":{s},\"nested\":{{\"a\":1,\"b\":\"val_{d}\",\"arr\":[1,2,3]}}}}",
            .{ i, i, if (i % 2 == 0) "true" else "false", i },
        );
        try out.appendSlice(allocator, item);
    }
    try out.appendSlice(allocator, "]}");
    return out.toOwnedSlice(allocator);
}

fn buildUnsortedJsoncFixture(allocator: Allocator, groups: usize, keys_per_group: usize) ![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, "{\n");
    var g = groups;
    while (g > 0) {
        g -= 1;
        var hbuf: [64]u8 = undefined;
        try out.appendSlice(allocator, try std.fmt.bufPrint(&hbuf, "  \"group_{d:0>3}\": {{\n", .{g}));
        var k = keys_per_group;
        while (k > 0) {
            k -= 1;
            var kbuf: [128]u8 = undefined;
            const sep = if (k > 0) "," else "";
            try out.appendSlice(allocator, try std.fmt.bufPrint(&kbuf, "    \"prop_{d:0>3}\": \"value_{d}\"{s}\n", .{ k, k, sep }));
        }
        const gsep = if (g > 0) "," else "";
        try out.appendSlice(allocator, try std.fmt.bufPrint(&hbuf, "  }}{s}\n", .{gsep}));
    }
    try out.appendSlice(allocator, "}\n");
    return out.toOwnedSlice(allocator);
}

fn buildUserSettingsDoc() []const u8 {
    return (
        \\{
        \\  "editor.tabSize": 2,
        \\  "editor.insertSpaces": true,
        \\  "editor.fontSize": 14,
        \\  "editor.wordWrap": "on",
        \\  "editor.lineNumbers": "relative",
        \\  "editor.cursorStyle": "line",
        \\  "editor.formatOnSave": true,
        \\  "editor.minimap.enabled": false,
        \\  "editor.renderWhitespace": "selection",
        \\  "editor.autoClosingBrackets": "languageDefined",
        \\  "editor.bracketPairColorization.enabled": true,
        \\  "editor.stickyScroll.enabled": true,
        \\  "files.autoSave": "afterDelay",
        \\  "files.autoSaveDelay": 1000,
        \\  "files.eol": "\n",
        \\  "files.trimTrailingWhitespace": true,
        \\  "files.insertFinalNewline": true,
        \\  "workbench.colorTheme": "Default Dark+",
        \\  "workbench.activityBar.location": "side",
        \\  "workbench.editor.enablePreview": false,
        \\  "terminal.integrated.fontSize": 13,
        \\  "search.followSymlinks": true,
        \\  "git.autofetch": true,
        \\  "json.format.enable": true,
        \\  "json.validate.enable": true
        \\}
    );
}

fn buildThemeColorsDoc(allocator: Allocator, workbench_colors_raw: []const u8, max_props: usize) ![]u8 {
    // Extract real color property names from workbench-colors.json schema.
    var errs: std.ArrayListUnmanaged(jsonc.ParseError) = .empty;
    defer errs.deinit(allocator);
    var parsed = (try jsonc.parse(allocator, workbench_colors_raw, &errs, .{})) orelse return error.InvalidFixture;
    defer parsed.deinit(allocator);

    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, "{\n");
    const props = parsed.object.get("properties").?.object;
    var it = props.iterator();
    var count: usize = 0;
    while (it.next()) |entry| {
        if (count >= max_props) break;
        if (count > 0) try out.appendSlice(allocator, ",\n");
        var buf: [256]u8 = undefined;
        const r = @as(u8, @truncate((count * 37) & 0xFF));
        const g = @as(u8, @truncate((count * 73) & 0xFF));
        const b = @as(u8, @truncate((count * 131) & 0xFF));
        try out.appendSlice(allocator, try std.fmt.bufPrint(&buf, "  \"{s}\": \"#{x:0>2}{x:0>2}{x:0>2}\"", .{ entry.key_ptr.*, r, g, b }));
        count += 1;
    }
    try out.appendSlice(allocator, "\n}\n");
    return out.toOwnedSlice(allocator);
}

const stress_validation_schema =
    \\{
    \\  "$schema": "https://json-schema.org/draft/2020-12/schema",
    \\  "type": "object",
    \\  "properties": {
    \\    "records": {
    \\      "type": "array",
    \\      "items": {
    \\        "type": "object",
    \\        "required": ["kind", "id", "email", "createdAt", "ip", "color", "status"],
    \\        "properties": {
    \\          "kind": { "type": "string" },
    \\          "id": { "type": "string", "format": "uuid" },
    \\          "email": { "type": "string", "format": "email" },
    \\          "createdAt": { "type": "string", "format": "date-time" },
    \\          "ip": { "type": "string", "format": "ipv4" },
    \\          "color": { "type": "string", "format": "color-hex" },
    \\          "code": { "type": "string", "pattern": "^[A-Z]{2,4}-[0-9]{4,6}$" },
    \\          "status": { "enum": ["pending", "active", "paused", "archived", "deleted"] },
    \\          "priority": { "type": "integer", "minimum": 1, "maximum": 100, "multipleOf": 1 },
    \\          "tags": { "type": "array", "items": { "type": "string" }, "uniqueItems": true }
    \\        },
    \\        "patternProperties": {
    \\          "^x-[a-z0-9_-]+$": { "type": "string", "minLength": 1, "maxLength": 64 }
    \\        },
    \\        "oneOf": [
    \\          {
    \\            "properties": {
    \\              "kind": { "const": "alpha" },
    \\              "alphaWeight": { "type": "number", "minimum": 0, "maximum": 100 }
    \\            },
    \\            "required": ["alphaWeight"]
    \\          },
    \\          {
    \\            "properties": {
    \\              "kind": { "const": "beta" },
    \\              "betaMode": { "enum": ["fast", "accurate", "balanced"] }
    \\            },
    \\            "required": ["betaMode"]
    \\          },
    \\          {
    \\            "properties": {
    \\              "kind": { "const": "gamma" },
    \\              "gammaCount": { "type": "integer", "minimum": 0 }
    \\            },
    \\            "required": ["gammaCount"]
    \\          }
    \\        ],
    \\        "unevaluatedProperties": false
    \\      }
    \\    }
    \\  },
    \\  "required": ["records"],
    \\  "additionalProperties": false
    \\}
;

fn buildStressValidationDoc(allocator: Allocator, count: usize) ![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, "{\n  \"records\": [\n");
    const statuses = [_][]const u8{ "pending", "active", "paused", "archived", "deleted" };
    const modes = [_][]const u8{ "fast", "accurate", "balanced" };
    for (0..count) |i| {
        if (i > 0) try out.appendSlice(allocator, ",\n");
        var buf: [512]u8 = undefined;
        const kind_idx = i % 3;
        const extra = switch (kind_idx) {
            0 => try std.fmt.bufPrint(&buf, "\"kind\": \"alpha\", \"alphaWeight\": {d}.5", .{i % 90}),
            1 => try std.fmt.bufPrint(&buf, "\"kind\": \"beta\", \"betaMode\": \"{s}\"", .{modes[i % modes.len]}),
            else => try std.fmt.bufPrint(&buf, "\"kind\": \"gamma\", \"gammaCount\": {d}", .{i}),
        };
        var extra_copy: [128]u8 = undefined;
        @memcpy(extra_copy[0..extra.len], extra);
        const extra_slice = extra_copy[0..extra.len];
        const rec = try std.fmt.bufPrint(
            &buf,
            "    {{ {s}, \"id\": \"550e8400-e29b-41d4-a716-{d:0>12}\", \"email\": \"user{d}@example.com\", \"createdAt\": \"2026-05-12T10:20:30Z\", \"ip\": \"10.0.{d}.{d}\", \"color\": \"#a1b2c3\", \"code\": \"AB-{d:0>5}\", \"status\": \"{s}\", \"priority\": {d}, \"tags\": [\"t1\", \"t2\", \"t3_{d}\"], \"x-meta\": \"v{d}\" }}",
            .{ extra_slice, i, i, (i / 250) % 255, (i % 250) + 1, i + 10000, statuses[i % statuses.len], (i % 99) + 1, i, i },
        );
        try out.appendSlice(allocator, rec);
    }
    try out.appendSlice(allocator, "\n  ]\n}\n");
    return out.toOwnedSlice(allocator);
}

const openapi_doc =
    \\{
    \\  "openapi": "3.2.0",
    \\  "info": {
    \\    "title": "Sample Pet Store API",
    \\    "version": "1.0.0",
    \\    "description": "Benchmark OpenAPI 3.2 document"
    \\  },
    \\  "paths": {
    \\    "/pets": {
    \\      "get": {
    \\        "summary": "List all pets",
    \\        "operationId": "listPets",
    \\        "responses": {
    \\          "200": {
    \\            "description": "A paged array of pets"
    \\          }
    \\        }
    \\      }
    \\    },
    \\    "/pets/{petId}": {
    \\      "get": {
    \\        "summary": "Info for a specific pet",
    \\        "operationId": "showPetById",
    \\        "responses": {
    \\          "200": {
    \\            "description": "Expected response to a valid request"
    \\          }
    \\        }
    \\      }
    \\    }
    \\  }
    \\}
;

fn loadOpenApiFixtures(req: *MemSchemaReq, fa: Allocator) !void {
    const Mapping = struct { uri: []const u8, file: []const u8 };
    const mappings = [_]Mapping{
        .{ .uri = "https://www.schemastore.org/openapi-3.X.json", .file = "openapi-3.X.json" },
        .{ .uri = "https://spec.openapis.org/oas/3.0/schema/2024-10-18", .file = "openapi/oas-3.0-schema-2024-10-18.json" },
        .{ .uri = "https://spec.openapis.org/oas/3.1/schema-base/2025-11-23", .file = "openapi/oas-3.1-schema-base-2025-11-23.json" },
        .{ .uri = "https://spec.openapis.org/oas/3.1/schema/2025-11-23", .file = "openapi/oas-3.1-schema-2025-11-23.json" },
        .{ .uri = "https://spec.openapis.org/oas/3.1/dialect/2024-11-10", .file = "openapi/oas-3.1-dialect-2024-11-10.json" },
        .{ .uri = "https://spec.openapis.org/oas/3.1/meta/2024-11-10", .file = "openapi/oas-3.1-meta-2024-11-10.json" },
        .{ .uri = "https://spec.openapis.org/oas/3.2/schema-base/2025-11-23", .file = "openapi/oas-3.2-schema-base-2025-11-23.json" },
        .{ .uri = "https://spec.openapis.org/oas/3.2/schema/2025-11-23", .file = "openapi/oas-3.2-schema-2025-11-23.json" },
        .{ .uri = "https://spec.openapis.org/oas/3.2/dialect/2025-09-17", .file = "openapi/oas-3.2-dialect-2025-09-17.json" },
        .{ .uri = "https://spec.openapis.org/oas/3.2/meta/2025-09-17", .file = "openapi/oas-3.2-meta-2025-09-17.json" },
    };
    for (mappings) |m| {
        const data = try readFixture(fa, m.file);
        try req.put(fa, m.uri, data);
    }
}

test "benchmark: JSON jsonc-parser scanner" {
    if (!enabled()) return error.SkipZigTest;
    var env: BenchEnv = undefined;
    env.initInPlace();
    defer env.deinit();
    const alloc = env.allocator();
    const fa = env.fixtureAllocator();
    const io = std.testing.io;

    const colors_raw = try readFixture(fa, "workbench-colors.json");
    const settings_raw = try readFixture(fa, "settings.json");
    const jsonc_raw = try buildJsoncFixture(fa, 600);

    // 1. Scan workbench-colors.json (416 KB, ignore_trivia = false)
    {
        const ops: usize = 30;
        var sink: usize = 0;
        for (0..5) |_| {
            var sc = jsonc.createScanner(alloc, colors_raw, false);
            defer sc.deinit();
            while (sc.scan() != .EOF) sink += 1;
        }
        const before = env.counter.snapshot();
        const t0 = nowNs(io);
        for (0..ops) |_| {
            var sc = jsonc.createScanner(alloc, colors_raw, false);
            defer sc.deinit();
            while (sc.scan() != .EOF) sink += @backingInt(sc.getToken());
        }
        const elapsed = nowNs(io) - t0;
        reportMetric("scanner/workbench-colors-416KB(all)", ops, elapsed, before, env.counter.snapshot(), sink);
    }

    // 2. Scan settings.json (2.29 MB, ignore_trivia = true)
    {
        const ops: usize = 10;
        var sink: usize = 0;
        const before = env.counter.snapshot();
        const t0 = nowNs(io);
        for (0..ops) |_| {
            var sc = jsonc.createScanner(alloc, settings_raw, true);
            defer sc.deinit();
            while (sc.scan() != .EOF) sink += sc.getTokenLength();
        }
        const elapsed = nowNs(io) - t0;
        reportMetric("scanner/settings-2.3MB(non-trivia)", ops, elapsed, before, env.counter.snapshot(), sink);
    }

    // 3. Scan JSONC with comments + escapes
    {
        const ops: usize = 50;
        var sink: usize = 0;
        const before = env.counter.snapshot();
        const t0 = nowNs(io);
        for (0..ops) |_| {
            var sc = jsonc.createScanner(alloc, jsonc_raw, false);
            defer sc.deinit();
            while (sc.scan() != .EOF) sink += sc.getTokenValue().len;
        }
        const elapsed = nowNs(io) - t0;
        reportMetric("scanner/jsonc-comments-escapes", ops, elapsed, before, env.counter.snapshot(), sink);
    }
}

test "benchmark: JSON jsonc-parser parse, parseTree, visit, stripComments" {
    if (!enabled()) return error.SkipZigTest;
    var env: BenchEnv = undefined;
    env.initInPlace();
    defer env.deinit();
    const alloc = env.allocator();
    const fa = env.fixtureAllocator();
    const io = std.testing.io;

    const colors_raw = try readFixture(fa, "workbench-colors.json");
    const jsonc_raw = try buildJsoncFixture(fa, 600);

    // 1. jsonc.parse
    {
        const ops: usize = 10;
        var sink: usize = 0;
        const before = env.counter.snapshot();
        const t0 = nowNs(io);
        for (0..ops) |_| {
            var errs: std.ArrayListUnmanaged(jsonc.ParseError) = .empty;
            defer errs.deinit(alloc);
            var val = (try jsonc.parse(alloc, colors_raw, &errs, .{})) orelse unreachable;
            sink += val.object.count();
            val.deinit(alloc);
        }
        const elapsed = nowNs(io) - t0;
        reportMetric("jsonc.parse/workbench-colors-416KB", ops, elapsed, before, env.counter.snapshot(), sink);
    }

    // 2. jsonc.parseTree
    {
        const ops: usize = 10;
        var sink: usize = 0;
        const before = env.counter.snapshot();
        const t0 = nowNs(io);
        for (0..ops) |_| {
            var errs: std.ArrayListUnmanaged(jsonc.ParseError) = .empty;
            defer errs.deinit(alloc);
            const root = (try jsonc.parseTree(alloc, colors_raw, &errs, .{})) orelse unreachable;
            sink += root.children.?.len;
            root.deinit(alloc);
        }
        const elapsed = nowNs(io) - t0;
        reportMetric("jsonc.parseTree/workbench-colors-416KB", ops, elapsed, before, env.counter.snapshot(), sink);
    }

    // 3. jsonc.visit
    {
        const ops: usize = 15;
        var sink: usize = 0;
        const VisitCounter = struct {
            count: usize = 0,
            fn onProp(ctx: *anyopaque, _: []const u8, _: usize, _: usize, _: usize, _: usize, _: []const jsonc.Segment) anyerror!void {
                const self: *@This() = @ptrCast(@alignCast(ctx));
                self.count += 1;
            }
            fn onLit(ctx: *anyopaque, _: jsonc.JsonValue, _: usize, _: usize, _: usize, _: usize, _: []const jsonc.Segment) anyerror!void {
                const self: *@This() = @ptrCast(@alignCast(ctx));
                self.count += 1;
            }
        };
        const before = env.counter.snapshot();
        const t0 = nowNs(io);
        for (0..ops) |_| {
            var vc = VisitCounter{};
            _ = try jsonc.visit(alloc, colors_raw, .{
                .context = &vc,
                .onObjectProperty = VisitCounter.onProp,
                .onLiteralValue = VisitCounter.onLit,
            }, .{});
            sink += vc.count;
        }
        const elapsed = nowNs(io) - t0;
        reportMetric("jsonc.visit/workbench-colors-416KB", ops, elapsed, before, env.counter.snapshot(), sink);
    }

    // 4. jsonc.stripComments
    {
        const ops: usize = 40;
        var sink: usize = 0;
        const before = env.counter.snapshot();
        const t0 = nowNs(io);
        for (0..ops) |_| {
            const stripped = try jsonc.stripComments(alloc, jsonc_raw, null);
            sink += stripped.len;
            alloc.free(stripped);
        }
        const elapsed = nowNs(io) - t0;
        reportMetric("jsonc.stripComments/jsonc-600-entries", ops, elapsed, before, env.counter.snapshot(), sink);
    }
}

test "benchmark: JSON jsonc-parser format" {
    if (!enabled()) return error.SkipZigTest;
    var env: BenchEnv = undefined;
    env.initInPlace();
    defer env.deinit();
    const alloc = env.allocator();
    const fa = env.fixtureAllocator();
    const io = std.testing.io;

    const colors_raw = try readFixture(fa, "workbench-colors.json");
    const minified_raw = try buildMinifiedJsonFixture(fa, 1000);

    // 1. Format minified JSON (produces many edits)
    {
        const ops: usize = 15;
        var sink: usize = 0;
        const before = env.counter.snapshot();
        const t0 = nowNs(io);
        for (0..ops) |_| {
            const edits = try jsonc.format(alloc, minified_raw, null, .{ .tab_size = 2, .insert_spaces = true });
            sink += edits.len;
            for (edits) |e| alloc.free(e.content);
            alloc.free(edits);
        }
        const elapsed = nowNs(io) - t0;
        reportMetric("format/minified-1000-items", ops, elapsed, before, env.counter.snapshot(), sink);
    }

    // 2. Format already-formatted 416KB JSON (mostly no-op edits)
    {
        const ops: usize = 15;
        var sink: usize = 0;
        const before = env.counter.snapshot();
        const t0 = nowNs(io);
        for (0..ops) |_| {
            const edits = try jsonc.format(alloc, colors_raw, null, .{ .tab_size = 4, .insert_spaces = true });
            sink += edits.len;
            for (edits) |e| alloc.free(e.content);
            alloc.free(edits);
        }
        const elapsed = nowNs(io) - t0;
        reportMetric("format/already-formatted-416KB", ops, elapsed, before, env.counter.snapshot(), sink);
    }

    // 3. Format with keep_lines = true
    {
        const ops: usize = 15;
        var sink: usize = 0;
        const before = env.counter.snapshot();
        const t0 = nowNs(io);
        for (0..ops) |_| {
            const edits = try jsonc.format(alloc, colors_raw, null, .{ .tab_size = 4, .insert_spaces = true, .keep_lines = true });
            sink += edits.len;
            for (edits) |e| alloc.free(e.content);
            alloc.free(edits);
        }
        const elapsed = nowNs(io) - t0;
        reportMetric("format/keep-lines-416KB", ops, elapsed, before, env.counter.snapshot(), sink);
    }
}

test "benchmark: JSON TextDocument" {
    if (!enabled()) return error.SkipZigTest;
    var env: BenchEnv = undefined;
    env.initInPlace();
    defer env.deinit();
    const alloc = env.allocator();
    const fa = env.fixtureAllocator();
    const io = std.testing.io;

    const colors_raw = try readFixture(fa, "workbench-colors.json");

    // 1. Line offset computation + 1000 positionAt lookups
    {
        const ops: usize = 30;
        var sink: usize = 0;
        const before = env.counter.snapshot();
        const t0 = nowNs(io);
        for (0..ops) |_| {
            var doc = try TextDocument.create(alloc, "file:///colors.json", "json", 1, colors_raw);
            defer doc.deinit();
            const step = colors_raw.len / 1000;
            for (0..1000) |i| {
                const p = doc.positionAt(i * step);
                sink += p.line + p.character;
            }
        }
        const elapsed = nowNs(io) - t0;
        reportMetric("TextDocument/create+1000x-positionAt-416KB", ops, elapsed, before, env.counter.snapshot(), sink);
    }

    // 2. Incremental update + positionAt (simulating 50 edits on 416KB doc)
    {
        const ops: usize = 20;
        var sink: usize = 0;
        const before = env.counter.snapshot();
        const t0 = nowNs(io);
        for (0..ops) |_| {
            var doc = try TextDocument.create(alloc, "file:///colors.json", "json", 1, colors_raw);
            defer doc.deinit();
            for (0..50) |e| {
                const pos = doc.positionAt(100 + e);
                sink += pos.line;
                try doc.update(&.{.{
                    .range_offset = 100,
                    .range_length = 1,
                    .text = "x",
                }}, @intCast(e + 2));
            }
        }
        const elapsed = nowNs(io) - t0;
        reportMetric("TextDocument/50x-incremental-edit-416KB", ops, elapsed, before, env.counter.snapshot(), sink);
    }
}

test "benchmark: JSON jsonParser AST parse" {
    if (!enabled()) return error.SkipZigTest;
    var env: BenchEnv = undefined;
    env.initInPlace();
    defer env.deinit();
    const alloc = env.allocator();
    const fa = env.fixtureAllocator();
    const io = std.testing.io;

    const colors_raw = try readFixture(fa, "workbench-colors.json");
    const settings_raw = try readFixture(fa, "settings.json");
    const jsonc_raw = try buildJsoncFixture(fa, 600);

    var colors_doc = try TextDocument.create(fa, "file:///colors.json", "json", 1, colors_raw);
    var settings_doc = try TextDocument.create(fa, "file:///settings.json", "json", 1, settings_raw);
    var jsonc_doc = try TextDocument.create(fa, "file:///config.jsonc", "jsonc", 1, jsonc_raw);
    _ = colors_doc.lineCount();
    _ = settings_doc.lineCount();
    _ = jsonc_doc.lineCount();

    // 1. Parse workbench-colors.json (416 KB)
    {
        const ops: usize = 15;
        var sink: usize = 0;
        const before = env.counter.snapshot();
        const t0 = nowNs(io);
        for (0..ops) |_| {
            var parsed = try ls_mod.parser.parse(alloc, &colors_doc, .{ .collect_comments = true });
            sink += parsed.root.?.childCount();
            parsed.deinit();
        }
        const elapsed = nowNs(io) - t0;
        reportMetric("jsonParser.parse/workbench-colors-416KB", ops, elapsed, before, env.counter.snapshot(), sink);
    }

    // 2. Parse settings.json (2.29 MB)
    {
        const ops: usize = 5;
        var sink: usize = 0;
        const before = env.counter.snapshot();
        const t0 = nowNs(io);
        for (0..ops) |_| {
            var parsed = try ls_mod.parser.parse(alloc, &settings_doc, .{ .collect_comments = true });
            sink += parsed.root.?.childCount();
            parsed.deinit();
        }
        const elapsed = nowNs(io) - t0;
        reportMetric("jsonParser.parse/settings-2.3MB", ops, elapsed, before, env.counter.snapshot(), sink);
    }

    // 3. Parse JSONC with comments + escapes
    {
        const ops: usize = 30;
        var sink: usize = 0;
        const before = env.counter.snapshot();
        const t0 = nowNs(io);
        for (0..ops) |_| {
            var parsed = try ls_mod.parser.parse(alloc, &jsonc_doc, .{ .collect_comments = true });
            sink += parsed.root.?.childCount() + parsed.comments.len;
            parsed.deinit();
        }
        const elapsed = nowNs(io) - t0;
        reportMetric("jsonParser.parse/jsonc-600-entries", ops, elapsed, before, env.counter.snapshot(), sink);
    }
}

test "benchmark: JSON JSONSchemaService load and resolve" {
    if (!enabled()) return error.SkipZigTest;
    var env: BenchEnv = undefined;
    env.initInPlace();
    defer env.deinit();
    const alloc = env.allocator();
    const fa = env.fixtureAllocator();
    const io = std.testing.io;

    const settings_raw = try readFixture(fa, "settings.json");
    const colors_raw = try readFixture(fa, "workbench-colors.json");

    var req = MemSchemaReq{};
    try req.put(fa, "https://example.test/settings.json", settings_raw);
    try req.put(fa, "https://example.test/workbench-colors.json", colors_raw);
    try loadOpenApiFixtures(&req, fa);
    var ws = BenchWorkspaceCtx{};

    // 1. LanguageService.init (meta-schema setup)
    {
        const ops: usize = 20;
        var sink: usize = 0;
        const before = env.counter.snapshot();
        const t0 = nowNs(io);
        for (0..ops) |_| {
            var ls = try ls_mod.getLanguageService(alloc, .{
                .schema_request_service = req.interface(),
                .workspace_context = ws.interface(),
            });
            sink += ls.json_schema_service.schemas_by_id.count();
            ls.deinit();
        }
        const elapsed = nowNs(io) - t0;
        reportMetric("LanguageService.init(meta-schemas)", ops, elapsed, before, env.counter.snapshot(), sink);
    }

    // 2. Load + resolve workbench-colors.json (416 KB)
    {
        const ops: usize = 10;
        var sink: usize = 0;
        const before = env.counter.snapshot();
        const t0 = nowNs(io);
        for (0..ops) |_| {
            var ls = try ls_mod.getLanguageService(alloc, .{
                .schema_request_service = req.interface(),
                .workspace_context = ws.interface(),
            });
            defer ls.deinit();
            const fm = [_][]const u8{"*.colors.json"};
            try ls.configure(.{ .schemas = &.{.{ .uri = "https://example.test/workbench-colors.json", .file_match = &fm }} });
            const resolved = (try ls.json_schema_service.getSchemaForResource("file:///theme.colors.json", null)) orelse unreachable;
            sink += resolved.schema.props.count();
        }
        const elapsed = nowNs(io) - t0;
        reportMetric("schema.load+resolve/workbench-colors-416KB", ops, elapsed, before, env.counter.snapshot(), sink);
    }

    // 3. Load + resolve settings.json (2.29 MB)
    {
        const ops: usize = 3;
        var sink: usize = 0;
        const before = env.counter.snapshot();
        const t0 = nowNs(io);
        for (0..ops) |_| {
            var ls = try ls_mod.getLanguageService(alloc, .{
                .schema_request_service = req.interface(),
                .workspace_context = ws.interface(),
            });
            defer ls.deinit();
            const fm = [_][]const u8{"settings.json"};
            try ls.configure(.{ .schemas = &.{.{ .uri = "https://example.test/settings.json", .file_match = &fm }} });
            const resolved = (try ls.json_schema_service.getSchemaForResource("file:///settings.json", null)) orelse unreachable;
            sink += resolved.schema.props.count();
        }
        const elapsed = nowNs(io) - t0;
        reportMetric("schema.load+resolve/settings-2.3MB", ops, elapsed, before, env.counter.snapshot(), sink);
    }

    // 4. Load + resolve OpenAPI 3.X multi-file 2020-12 schema
    {
        const ops: usize = 10;
        var sink: usize = 0;
        const before = env.counter.snapshot();
        const t0 = nowNs(io);
        for (0..ops) |_| {
            var ls = try ls_mod.getLanguageService(alloc, .{
                .schema_request_service = req.interface(),
                .workspace_context = ws.interface(),
            });
            defer ls.deinit();
            const fm = [_][]const u8{"openapi.json"};
            try ls.configure(.{ .schemas = &.{.{ .uri = "https://www.schemastore.org/openapi-3.X.json", .file_match = &fm }} });
            const resolved = (try ls.json_schema_service.getSchemaForResource("file:///openapi.json", null)) orelse unreachable;
            sink += resolved.schema.props.count();
        }
        const elapsed = nowNs(io) - t0;
        reportMetric("schema.load+resolve/openapi-3.X-multifile", ops, elapsed, before, env.counter.snapshot(), sink);
    }
}

test "benchmark: JSON validation (doValidation)" {
    if (!enabled()) return error.SkipZigTest;
    var env: BenchEnv = undefined;
    env.initInPlace();
    defer env.deinit();
    const alloc = env.allocator();
    const fa = env.fixtureAllocator();
    const io = std.testing.io;

    const settings_raw = try readFixture(fa, "settings.json");
    const colors_raw = try readFixture(fa, "workbench-colors.json");
    const theme_doc_text = try buildThemeColorsDoc(fa, colors_raw, 150);
    const stress_doc_text = try buildStressValidationDoc(fa, 200);

    var req = MemSchemaReq{};
    try req.put(fa, "https://example.test/settings.json", settings_raw);
    try req.put(fa, "https://example.test/workbench-colors.json", colors_raw);
    try req.put(fa, "https://example.test/stress.json", stress_validation_schema);
    try loadOpenApiFixtures(&req, fa);
    var ws = BenchWorkspaceCtx{};

    var ls = try ls_mod.getLanguageService(fa, .{
        .schema_request_service = req.interface(),
        .workspace_context = ws.interface(),
    });
    defer ls.deinit();

    const fm_settings = [_][]const u8{"user-settings.json"};
    const fm_colors = [_][]const u8{"theme-colors.json"};
    const fm_stress = [_][]const u8{"stress-doc.json"};
    const fm_openapi = [_][]const u8{"openapi.json"};
    try ls.configure(.{
        .schemas = &.{
            .{ .uri = "https://example.test/settings.json", .file_match = &fm_settings },
            .{ .uri = "https://example.test/workbench-colors.json", .file_match = &fm_colors },
            .{ .uri = "https://example.test/stress.json", .file_match = &fm_stress },
            .{ .uri = "https://www.schemastore.org/openapi-3.X.json", .file_match = &fm_openapi },
        },
    });

    // Warm up schema resolution in fixture allocator so validation benchmarks measure validation itself.
    _ = try ls.json_schema_service.getSchemaForResource("file:///user-settings.json", null);
    _ = try ls.json_schema_service.getSchemaForResource("file:///theme-colors.json", null);
    _ = try ls.json_schema_service.getSchemaForResource("file:///stress-doc.json", null);
    _ = try ls.json_schema_service.getSchemaForResource("file:///openapi.json", null);

    // 1. Validate 25-key user settings against 2.29MB VS Code settings schema
    {
        var doc = try TextDocument.create(fa, "file:///user-settings.json", "json", 1, buildUserSettingsDoc());
        var jdoc = try ls.parseJSONDocument(&doc);
        defer jdoc.deinit();

        const ops: usize = 50;
        var sink: usize = 0;
        const before = env.counter.snapshot();
        const t0 = nowNs(io);
        for (0..ops) |_| {
            const diags = try ls.doValidation(alloc, &doc, &jdoc, null, null);
            sink += diags.len;
            ls_mod.parser.freeDiagnostics(alloc, diags);
        }
        const elapsed = nowNs(io) - t0;
        reportMetric("validate/user-settings-vs-2.3MB-schema", ops, elapsed, before, env.counter.snapshot(), sink);
    }

    // 2. Validate 150 theme colors against 416KB workbench-colors schema (oneOf + color-hex)
    {
        var doc = try TextDocument.create(fa, "file:///theme-colors.json", "json", 1, theme_doc_text);
        var jdoc = try ls.parseJSONDocument(&doc);
        defer jdoc.deinit();

        const ops: usize = 20;
        var sink: usize = 0;
        const before = env.counter.snapshot();
        const t0 = nowNs(io);
        for (0..ops) |_| {
            const diags = try ls.doValidation(alloc, &doc, &jdoc, null, null);
            sink += diags.len;
            ls_mod.parser.freeDiagnostics(alloc, diags);
        }
        const elapsed = nowNs(io) - t0;
        reportMetric("validate/theme-150-colors-vs-416KB-schema", ops, elapsed, before, env.counter.snapshot(), sink);
    }

    // 3. Validate 200-record stress doc (pattern, patternProperties, format, enum, oneOf discriminator, uniqueItems, unevaluatedProperties)
    {
        var doc = try TextDocument.create(fa, "file:///stress-doc.json", "json", 1, stress_doc_text);
        var jdoc = try ls.parseJSONDocument(&doc);
        defer jdoc.deinit();

        const ops: usize = 10;
        var sink: usize = 0;
        const before = env.counter.snapshot();
        const t0 = nowNs(io);
        for (0..ops) |_| {
            const diags = try ls.doValidation(alloc, &doc, &jdoc, null, null);
            sink += diags.len;
            ls_mod.parser.freeDiagnostics(alloc, diags);
        }
        const elapsed = nowNs(io) - t0;
        reportMetric("validate/200-records-pattern+format+oneOf", ops, elapsed, before, env.counter.snapshot(), sink);
    }

    // 4. Validate OpenAPI 3.2 doc against multi-file 2020-12 schema
    {
        var doc = try TextDocument.create(fa, "file:///openapi.json", "json", 1, openapi_doc);
        var jdoc = try ls.parseJSONDocument(&doc);
        defer jdoc.deinit();

        const ops: usize = 30;
        var sink: usize = 0;
        const before = env.counter.snapshot();
        const t0 = nowNs(io);
        for (0..ops) |_| {
            const diags = try ls.doValidation(alloc, &doc, &jdoc, null, null);
            sink += diags.len;
            ls_mod.parser.freeDiagnostics(alloc, diags);
        }
        const elapsed = nowNs(io) - t0;
        reportMetric("validate/openapi-3.2-doc", ops, elapsed, before, env.counter.snapshot(), sink);
    }
}

test "benchmark: JSON completion and hover" {
    if (!enabled()) return error.SkipZigTest;
    var env: BenchEnv = undefined;
    env.initInPlace();
    defer env.deinit();
    const alloc = env.allocator();
    const fa = env.fixtureAllocator();
    const io = std.testing.io;

    const settings_raw = try readFixture(fa, "settings.json");
    const colors_raw = try readFixture(fa, "workbench-colors.json");
    const theme_doc_text = try buildThemeColorsDoc(fa, colors_raw, 150);

    var req = MemSchemaReq{};
    try req.put(fa, "https://example.test/settings.json", settings_raw);
    try req.put(fa, "https://example.test/workbench-colors.json", colors_raw);
    var ws = BenchWorkspaceCtx{};

    var ls = try ls_mod.getLanguageService(fa, .{
        .schema_request_service = req.interface(),
        .workspace_context = ws.interface(),
        .client_capabilities = .{
            .completion_documentation_markdown = true,
            .completion_snippet_support = true,
            .hover_markdown = true,
        },
    });
    defer ls.deinit();

    const fm_settings = [_][]const u8{"user-settings.json"};
    const fm_colors = [_][]const u8{"theme-colors.json"};
    try ls.configure(.{
        .schemas = &.{
            .{ .uri = "https://example.test/settings.json", .file_match = &fm_settings },
            .{ .uri = "https://example.test/workbench-colors.json", .file_match = &fm_colors },
        },
    });
    _ = try ls.json_schema_service.getSchemaForResource("file:///user-settings.json", null);
    _ = try ls.json_schema_service.getSchemaForResource("file:///theme-colors.json", null);

    // 1. Property completion at root against 2.29MB settings schema (thousands of properties)
    {
        const text = "{\n  \"editor.tabSize\": 4,\n  \"\"\n}";
        var doc = try TextDocument.create(fa, "file:///user-settings.json", "json", 1, text);
        var jdoc = try ls.parseJSONDocument(&doc);
        defer jdoc.deinit();

        const ops: usize = 5;
        var sink: usize = 0;
        const before = env.counter.snapshot();
        const t0 = nowNs(io);
        for (0..ops) |_| {
            var list = try ls.doComplete(alloc, &doc, Position.create(2, 3), &jdoc);
            sink += list.items.len;
            list.deinit(alloc);
        }
        const elapsed = nowNs(io) - t0;
        reportMetric("complete/root-props-settings-2.3MB", ops, elapsed, before, env.counter.snapshot(), sink);
    }

    // 2. Value completion for enum property in user-settings.json
    {
        const text = buildUserSettingsDoc();
        var doc = try TextDocument.create(fa, "file:///user-settings.json", "json", 1, text);
        var jdoc = try ls.parseJSONDocument(&doc);
        defer jdoc.deinit();

        const ops: usize = 50;
        var sink: usize = 0;
        const before = env.counter.snapshot();
        const t0 = nowNs(io);
        for (0..ops) |_| {
            var list = try ls.doComplete(alloc, &doc, Position.create(4, 23), &jdoc);
            sink += list.items.len;
            list.deinit(alloc);
        }
        const elapsed = nowNs(io) - t0;
        reportMetric("complete/value-enum-settings-2.3MB", ops, elapsed, before, env.counter.snapshot(), sink);
    }

    // 3. Hover on property key with 2.29MB settings schema
    {
        const text = buildUserSettingsDoc();
        var doc = try TextDocument.create(fa, "file:///user-settings.json", "json", 1, text);
        var jdoc = try ls.parseJSONDocument(&doc);
        defer jdoc.deinit();

        const ops: usize = 50;
        var sink: usize = 0;
        const before = env.counter.snapshot();
        const t0 = nowNs(io);
        for (0..ops) |_| {
            if (try ls.doHover(alloc, &doc, Position.create(4, 10), &jdoc)) |*h| {
                var hover = h.*;
                sink += hover.contents.len;
                hover.deinit(alloc);
            }
        }
        const elapsed = nowNs(io) - t0;
        reportMetric("hover/settings-prop-2.3MB-schema", ops, elapsed, before, env.counter.snapshot(), sink);
    }

    // 4. Hover on theme color with 416KB schema
    {
        var doc = try TextDocument.create(fa, "file:///theme-colors.json", "json", 1, theme_doc_text);
        var jdoc = try ls.parseJSONDocument(&doc);
        defer jdoc.deinit();

        const ops: usize = 30;
        var sink: usize = 0;
        const before = env.counter.snapshot();
        const t0 = nowNs(io);
        for (0..ops) |_| {
            if (try ls.doHover(alloc, &doc, Position.create(50, 5), &jdoc)) |*h| {
                var hover = h.*;
                sink += hover.contents.len;
                hover.deinit(alloc);
            }
        }
        const elapsed = nowNs(io) - t0;
        reportMetric("hover/theme-color-416KB-schema", ops, elapsed, before, env.counter.snapshot(), sink);
    }
}

test "benchmark: JSON symbols, colors, folding, links, selection, sort" {
    if (!enabled()) return error.SkipZigTest;
    var env: BenchEnv = undefined;
    env.initInPlace();
    defer env.deinit();
    const alloc = env.allocator();
    const fa = env.fixtureAllocator();
    const io = std.testing.io;

    const colors_raw = try readFixture(fa, "workbench-colors.json");
    const theme_doc_text = try buildThemeColorsDoc(fa, colors_raw, 150);
    const unsorted_doc_text = try buildUnsortedJsoncFixture(fa, 15, 20);

    var req = MemSchemaReq{};
    try req.put(fa, "https://example.test/workbench-colors.json", colors_raw);
    var ws = BenchWorkspaceCtx{};
    var ls = try ls_mod.getLanguageService(fa, .{
        .schema_request_service = req.interface(),
        .workspace_context = ws.interface(),
    });
    defer ls.deinit();
    const fm_colors = [_][]const u8{"theme-colors.json"};
    try ls.configure(.{ .schemas = &.{.{ .uri = "https://example.test/workbench-colors.json", .file_match = &fm_colors }} });
    _ = try ls.json_schema_service.getSchemaForResource("file:///theme-colors.json", null);

    var colors_doc = try TextDocument.create(fa, "file:///workbench-colors.json", "json", 1, colors_raw);
    var colors_jdoc = try ls.parseJSONDocument(&colors_doc);
    defer colors_jdoc.deinit();

    var theme_doc = try TextDocument.create(fa, "file:///theme-colors.json", "json", 1, theme_doc_text);
    var theme_jdoc = try ls.parseJSONDocument(&theme_doc);
    defer theme_jdoc.deinit();

    // 1. Hierarchical DocumentSymbols on 416KB workbench-colors.json
    {
        const ops: usize = 10;
        var sink: usize = 0;
        const before = env.counter.snapshot();
        const t0 = nowNs(io);
        for (0..ops) |_| {
            const syms = try ls.findDocumentSymbols2(alloc, &colors_doc, &colors_jdoc, .{ .result_limit = 5000 });
            sink += syms.len;
            for (syms) |*s| s.deinit(alloc);
            alloc.free(syms);
        }
        const elapsed = nowNs(io) - t0;
        reportMetric("symbols2/workbench-colors-416KB", ops, elapsed, before, env.counter.snapshot(), sink);
    }

    // 2. Flat SymbolInformation on 416KB workbench-colors.json
    {
        const ops: usize = 10;
        var sink: usize = 0;
        const before = env.counter.snapshot();
        const t0 = nowNs(io);
        for (0..ops) |_| {
            const syms = try ls.findDocumentSymbols(alloc, &colors_doc, &colors_jdoc, .{ .result_limit = 5000 });
            sink += syms.len;
            for (syms) |*s| s.deinit(alloc);
            alloc.free(syms);
        }
        const elapsed = nowNs(io) - t0;
        reportMetric("symbolsFlat/workbench-colors-416KB", ops, elapsed, before, env.counter.snapshot(), sink);
    }

    // 3. findDocumentColors on 150-color theme
    {
        const ops: usize = 20;
        var sink: usize = 0;
        const before = env.counter.snapshot();
        const t0 = nowNs(io);
        for (0..ops) |_| {
            const cols = try ls.findDocumentColors(alloc, &theme_doc, &theme_jdoc, .{ .result_limit = 5000 });
            sink += cols.len;
            alloc.free(cols);
        }
        const elapsed = nowNs(io) - t0;
        reportMetric("colors/theme-150-colors", ops, elapsed, before, env.counter.snapshot(), sink);
    }

    // 4. getFoldingRanges on 416KB workbench-colors.json
    {
        const ops: usize = 20;
        var sink: usize = 0;
        const before = env.counter.snapshot();
        const t0 = nowNs(io);
        for (0..ops) |_| {
            const ranges = try LanguageService.getFoldingRanges(alloc, &colors_doc, .{ .range_limit = 5000 });
            sink += ranges.len;
            alloc.free(ranges);
        }
        const elapsed = nowNs(io) - t0;
        reportMetric("folding/workbench-colors-416KB", ops, elapsed, before, env.counter.snapshot(), sink);
    }

    // 5. findLinks on 416KB workbench-colors.json (hundreds of $ref links)
    {
        const ops: usize = 10;
        var sink: usize = 0;
        const before = env.counter.snapshot();
        const t0 = nowNs(io);
        for (0..ops) |_| {
            const links = try LanguageService.findLinks(alloc, &colors_doc, &colors_jdoc);
            sink += links.len;
            for (links) |*l| l.deinit(alloc);
            alloc.free(links);
        }
        const elapsed = nowNs(io) - t0;
        reportMetric("links/workbench-colors-416KB", ops, elapsed, before, env.counter.snapshot(), sink);
    }

    // 6. getSelectionRanges (20 positions across 416KB doc)
    {
        var positions: [20]Position = undefined;
        const total_lines = colors_doc.lineCount();
        for (&positions, 0..) |*p, i| {
            p.* = Position.create(@intCast((i * total_lines) / 20), 10);
        }
        const ops: usize = 50;
        var sink: usize = 0;
        const before = env.counter.snapshot();
        const t0 = nowNs(io);
        for (0..ops) |_| {
            const srs = try LanguageService.getSelectionRanges(alloc, &colors_doc, &positions, &colors_jdoc);
            sink += srs.len;
            for (srs) |*sr| sr.deinit(alloc);
            alloc.free(srs);
        }
        const elapsed = nowNs(io) - t0;
        reportMetric("selectionRanges/416KB-20-positions", ops, elapsed, before, env.counter.snapshot(), sink);
    }

    // 7. sort 300-key nested JSON document
    {
        var sort_doc = try TextDocument.create(fa, "file:///unsorted.json", "json", 1, unsorted_doc_text);
        const ops: usize = 5;
        var sink: usize = 0;
        const before = env.counter.snapshot();
        const t0 = nowNs(io);
        for (0..ops) |_| {
            const edits = try LanguageService.sort(alloc, &sort_doc, .{ .tab_size = 2, .insert_spaces = true });
            sink += edits.len + if (edits.len > 0) edits[0].new_text.len else 0;
            for (edits) |*e| e.deinit(alloc);
            alloc.free(edits);
        }
        const elapsed = nowNs(io) - t0;
        reportMetric("sort/nested-300-keys", ops, elapsed, before, env.counter.snapshot(), sink);
    }
}

test "benchmark: JSON JsonService end-to-end incremental edit" {
    if (!enabled()) return error.SkipZigTest;
    var env: BenchEnv = undefined;
    env.initInPlace();
    defer env.deinit();
    const alloc = env.allocator();
    const fa = env.fixtureAllocator();
    const io = std.testing.io;

    const settings_raw = try readFixture(fa, "settings.json");
    const colors_raw = try readFixture(fa, "workbench-colors.json");
    const jsonc_raw = try buildJsoncFixture(fa, 600);

    var req = MemSchemaReq{};
    try req.put(fa, "https://example.test/settings.json", settings_raw);
    try req.put(fa, "https://example.test/workbench-colors.json", colors_raw);

    // 1. Incremental edit + validate on user settings against 2.29MB schema
    {
        var svc = try JsonService.init(alloc, req.interface(), .{});
        defer svc.deinit();
        const fm = [_][]const u8{"user-settings.json"};
        try svc.configure(.{}, &.{.{ .url = "https://example.test/settings.json", .file_match = &fm }});
        try svc.openDocumentCopy("file:///user-settings.json", "json", 1, buildUserSettingsDoc());
        // Warm up schema resolution
        const warm = try svc.validateDocument(alloc, "file:///user-settings.json", 100);
        ls_mod.parser.freeDiagnostics(alloc, warm);

        const ops: usize = 30;
        var sink: usize = 0;
        const tab_offset = std.mem.indexOf(u8, buildUserSettingsDoc(), "2,") orelse unreachable;
        const before = env.counter.snapshot();
        const t0 = nowNs(io);
        for (0..ops) |i| {
            const digit = if (i % 2 == 0) "4" else "2";
            _ = try svc.changeDocument("file:///user-settings.json", @intCast(i + 2), &.{.{
                .range_offset = tab_offset,
                .range_length = 1,
                .text = digit,
            }});
            const diags = try svc.validateDocument(alloc, "file:///user-settings.json", @intCast(200 + i));
            sink += diags.len;
            ls_mod.parser.freeDiagnostics(alloc, diags);
        }
        const elapsed = nowNs(io) - t0;
        reportMetric("JsonService/edit+validate-settings-2.3MB", ops, elapsed, before, env.counter.snapshot(), sink);
    }

    // 2. Incremental edit + validate on 600-entry JSONC document (syntax + model cache)
    {
        var svc = try JsonService.init(alloc, null, .{});
        defer svc.deinit();
        try svc.openDocumentCopy("file:///large.jsonc", "jsonc", 1, jsonc_raw);
        const warm = try svc.validateDocument(alloc, "file:///large.jsonc", 100);
        ls_mod.parser.freeDiagnostics(alloc, warm);

        const ops: usize = 25;
        var sink: usize = 0;
        const edit_offset = std.mem.indexOf(u8, jsonc_raw, "Item") orelse unreachable;
        const before = env.counter.snapshot();
        const t0 = nowNs(io);
        for (0..ops) |i| {
            const repl = if (i % 2 == 0) "Jtem" else "Item";
            _ = try svc.changeDocument("file:///large.jsonc", @intCast(i + 2), &.{.{
                .range_offset = edit_offset,
                .range_length = 4,
                .text = repl,
            }});
            const diags = try svc.validateDocument(alloc, "file:///large.jsonc", @intCast(200 + i));
            sink += diags.len;
            ls_mod.parser.freeDiagnostics(alloc, diags);
        }
        const elapsed = nowNs(io) - t0;
        reportMetric("JsonService/edit+validate-jsonc-600", ops, elapsed, before, env.counter.snapshot(), sink);
    }
}
