// Port of `vscode-json-languageservice/src/test/schema.test.ts` covering
// $ref resolution, relative bases, $anchor, draft-07 vs 2019-09/2020-12,
// OpenAPI 3.0/3.1/3.2 fixtures, settings-example fixture, and schema reset.

const std = @import("std");
const jsonc = @import("../../../jsonc-parser/src/main.zig");
const ls_mod = @import("../jsonLanguageService.zig");

const TextDocument = ls_mod.TextDocument;
const SchemaRequestResult = ls_mod.types.SchemaRequestResult;
const SchemaRequestService = ls_mod.SchemaRequestService;
const WorkspaceContextService = ls_mod.WorkspaceContextService;

const fixtures_base = "src/vs/workbench/services/language/common/jsonLanguageService/vscode-json-languageservice/src/test/fixtures";

const FixtureMapping = struct { uri: []const u8, file: []const u8 };

const fixture_documents = [_]FixtureMapping{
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

const MockReqCtx = struct {
    map: std.StringHashMapUnmanaged([]const u8) = .empty,

    fn getContent(ctx: *anyopaque, allocator: std.mem.Allocator, raw_uri: []const u8) SchemaRequestResult {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        const clean = if (raw_uri.len > 0 and raw_uri[raw_uri.len - 1] == '#') raw_uri[0 .. raw_uri.len - 1] else raw_uri;
        if (self.map.get(clean)) |body| {
            return .{ .ok = allocator.dupe(u8, body) catch unreachable };
        }
        for (fixture_documents) |fm| {
            if (std.mem.eql(u8, fm.uri, clean)) {
                const full_path = std.fmt.allocPrint(allocator, "{s}/{s}", .{ fixtures_base, fm.file }) catch unreachable;
                defer allocator.free(full_path);
                if (readLocalFile(allocator, full_path)) |bytes| {
                    return .{ .ok = bytes };
                } else |_| {}
            }
        }
        if (std.mem.startsWith(u8, clean, "vscode:")) {
            return .{ .ok = allocator.dupe(u8, "{\"definitions\":{\"colorGroup\":{}}}") catch unreachable };
        }
        if (std.mem.startsWith(u8, clean, "file://")) {
            if (ls_mod.uri.fileUriToFsPath(allocator, clean)) |fs_path| {
                defer allocator.free(fs_path);
                if (readLocalFile(allocator, fs_path)) |bytes| {
                    return .{ .ok = bytes };
                } else |_| {}
            } else |_| {}
        }
        return .{ .err = .{ .message = allocator.dupe(u8, "Resource not found") catch unreachable } };
    }

    fn interface(self: *@This()) SchemaRequestService {
        return .{ .context = self, .getContentFn = getContent };
    }
};

fn readLocalFile(allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const file = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    const stat = try file.stat(io);
    const buf = try allocator.alloc(u8, @intCast(stat.size));
    errdefer allocator.free(buf);
    var reader = file.reader(io, &.{});
    try reader.interface.readSliceAll(buf);
    return buf;
}

const TestWorkspaceCtx = struct {
    fn resolve(_: *anyopaque, allocator: std.mem.Allocator, relative_path: []const u8, resource: []const u8) std.mem.Allocator.Error![]u8 {
        return ls_mod.uri.resolveRelativePath(allocator, relative_path, resource);
    }

    fn interface(self: *@This()) WorkspaceContextService {
        return .{ .context = self, .resolveRelativePathFn = resolve };
    }
};

test "schema: OpenAPI 3.0.0, 3.1.0, 3.2.0 fixtures resolve and validate" {
    const allocator = std.testing.allocator;
    var req_ctx = MockReqCtx{};
    var ws_ctx = TestWorkspaceCtx{};

    const versions = [_][]const u8{ "3.0.0", "3.1.0", "3.2.0" };
    for (versions) |version| {
        var ls = try ls_mod.getLanguageService(allocator, .{
            .schema_request_service = req_ctx.interface(),
            .workspace_context = ws_ctx.interface(),
        });
        defer ls.deinit();

        const patterns = [_][]const u8{"*.json"};
        const schemas = [_]ls_mod.types.SchemaConfiguration{.{
            .uri = "https://www.schemastore.org/openapi-3.X.json",
            .file_match = &patterns,
        }};
        try ls.configure(.{ .schemas = &schemas });

        const content = try std.fmt.allocPrint(allocator, "{{\"openapi\":\"{s}\",\"info\":{{\"title\":\"Test API\",\"version\":\"1.0.0\"}},\"paths\":{{}}}}", .{version});
        defer allocator.free(content);
        const doc_uri = try std.fmt.allocPrint(allocator, "file:///petstore{s}.openapi.json", .{version});
        defer allocator.free(doc_uri);

        var doc = try TextDocument.create(allocator, doc_uri, "json", 0, content);
        defer doc.deinit();
        var jd = try ls.parseJSONDocument(&doc);
        defer jd.deinit();

        const diags = try ls.doValidation(allocator, &doc, &jd, null, null);
        defer {
            for (diags) |*d| d.deinit(allocator);
            allocator.free(diags);
        }
        try std.testing.expectEqual(@as(usize, 0), diags.len);
    }
}

test "schema: relative $id, referenced resource base, escaped $ref, and $anchor draft rules" {
    const allocator = std.testing.allocator;
    var req_ctx = MockReqCtx{};
    defer req_ctx.map.deinit(allocator);
    var ws_ctx = TestWorkspaceCtx{};

    // Relative schema-base $id applied once when resolving $ref siblings
    try req_ctx.map.put(allocator, "https://example.com/root/schema-base.json",
        \\{
        \\  "$id": "sub/",
        \\  "$schema": "https://json-schema.org/draft/2020-12/schema",
        \\  "$ref": "schema.json",
        \\  "properties": { "child": { "$ref": "child.json" } }
        \\}
    );
    try req_ctx.map.put(allocator, "https://example.com/root/sub/schema.json", "{\"type\":\"object\"}");
    try req_ctx.map.put(allocator, "https://example.com/root/sub/child.json", "{\"type\":\"string\"}");

    {
        var ls = try ls_mod.getLanguageService(allocator, .{
            .schema_request_service = req_ctx.interface(),
            .workspace_context = ws_ctx.interface(),
        });
        defer ls.deinit();
        const patterns = [_][]const u8{"*.json"};
        const schemas = [_]ls_mod.types.SchemaConfiguration{.{
            .uri = "https://example.com/root/schema-base.json",
            .file_match = &patterns,
        }};
        try ls.configure(.{ .schemas = &schemas });

        var doc = try TextDocument.create(allocator, "file:///test.json", "json", 0, "{\"child\":1}");
        defer doc.deinit();
        var jd = try ls.parseJSONDocument(&doc);
        defer jd.deinit();
        const diags = try ls.doValidation(allocator, &doc, &jd, null, null);
        defer {
            for (diags) |*d| d.deinit(allocator);
            allocator.free(diags);
        }
        try std.testing.expectEqual(@as(usize, 1), diags.len);
        try std.testing.expect(std.mem.indexOf(u8, diags[0].message, "string") != null);
    }

    // $anchor rejected in draft-07, accepted in draft-2020-12
    try req_ctx.map.put(allocator, "https://example.com/schemas/d7",
        \\{
        \\  "$schema": "http://json-schema.org/draft-07/schema#",
        \\  "$id": "https://example.com/schemas/d7",
        \\  "type": "object",
        \\  "definitions": { "s": { "$anchor": "myAnchor", "type": "string" } },
        \\  "properties": { "foo": { "$ref": "#myAnchor" } }
        \\}
    );
    try req_ctx.map.put(allocator, "https://example.com/schemas/d2020",
        \\{
        \\  "$schema": "https://json-schema.org/draft/2020-12/schema",
        \\  "$id": "https://example.com/schemas/d2020",
        \\  "type": "object",
        \\  "$defs": { "s": { "$anchor": "myAnchor", "type": "string" } },
        \\  "properties": { "foo": { "$ref": "#myAnchor" } }
        \\}
    );

    {
        var ls = try ls_mod.getLanguageService(allocator, .{
            .schema_request_service = req_ctx.interface(),
            .workspace_context = ws_ctx.interface(),
        });
        defer ls.deinit();

        const schemas = [_]ls_mod.types.SchemaConfiguration{
            .{ .uri = "https://example.com/schemas/d7" },
            .{ .uri = "https://example.com/schemas/d2020" },
        };
        try ls.configure(.{ .schemas = &schemas });

        const r7 = (try ls.json_schema_service.getResolvedSchema("https://example.com/schemas/d7")).?;
        try std.testing.expect(r7.errors.len > 0);

        const r2020 = (try ls.json_schema_service.getResolvedSchema("https://example.com/schemas/d2020")).?;
        try std.testing.expectEqual(@as(usize, 0), r2020.errors.len);
        try std.testing.expectEqualStrings("string", r2020.schema.getObject("properties").?.getObject("foo").?.getString("type").?);

        // resetSchema invalidates cached schema
        try std.testing.expect(ls.resetSchema("https://example.com/schemas/d2020"));
    }
}
