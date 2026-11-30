// Port of `vscode-json-languageservice/src/test/jsonSchemaTestSuite.test.ts`.
//
// Runs the vendored official JSON Schema Test Suite (commit
// `f6fd52a0a95472e079cbfc6ef7f089702b80e045`) across draft4, draft6, draft7,
// draft2019-09, and draft2020-12.

const std = @import("std");
const jsonc = @import("../../../jsonc-parser/src/main.zig");
const types = @import("../jsonLanguageTypes.zig");
const schema_mod = @import("../jsonSchema.zig");
const parser = @import("../parser/jsonParser.zig");
const uri_util = @import("../uri.zig");
const schema_service_mod = @import("../services/jsonSchemaService.zig");
const validation_mod = @import("../services/jsonValidation.zig");
const config_mod = @import("../services/configuration.zig");
const TextDocument = @import("../textDocument.zig").TextDocument;

const fixtures_root = "src/vs/workbench/services/language/common/jsonLanguageService/vscode-json-languageservice/src/test/fixtures/json-schema-test-suite";

const draft06_meta_schema =
    \\{
    \\  "$id": "http://json-schema.org/draft-06/schema#",
    \\  "$schema": "http://json-schema.org/draft-06/schema#",
    \\  "title": "Core schema meta-schema",
    \\  "definitions": {
    \\    "schemaArray": { "type": "array", "minItems": 1, "items": { "$ref": "#" } },
    \\    "nonNegativeInteger": { "type": "integer", "minimum": 0 },
    \\    "nonNegativeIntegerDefault0": { "allOf": [{ "$ref": "#/definitions/nonNegativeInteger" }, { "default": 0 }] },
    \\    "simpleTypes": { "enum": ["array", "boolean", "integer", "null", "number", "object", "string"] },
    \\    "stringArray": { "type": "array", "items": { "type": "string" }, "uniqueItems": true, "default": [] }
    \\  },
    \\  "type": ["object", "boolean"],
    \\  "properties": {
    \\    "$id": { "type": "string", "format": "uri-reference" },
    \\    "$schema": { "type": "string", "format": "uri" },
    \\    "$ref": { "type": "string", "format": "uri-reference" },
    \\    "title": { "type": "string" },
    \\    "description": { "type": "string" },
    \\    "default": {},
    \\    "examples": { "type": "array", "items": {} },
    \\    "multipleOf": { "type": "number", "exclusiveMinimum": 0 },
    \\    "maximum": { "type": "number" },
    \\    "exclusiveMaximum": { "type": "number" },
    \\    "minimum": { "type": "number" },
    \\    "exclusiveMinimum": { "type": "number" },
    \\    "maxLength": { "$ref": "#/definitions/nonNegativeInteger" },
    \\    "minLength": { "$ref": "#/definitions/nonNegativeIntegerDefault0" },
    \\    "pattern": { "type": "string", "format": "regex" },
    \\    "additionalItems": { "$ref": "#" },
    \\    "items": { "anyOf": [{ "$ref": "#" }, { "$ref": "#/definitions/schemaArray" }], "default": {} },
    \\    "maxItems": { "$ref": "#/definitions/nonNegativeInteger" },
    \\    "minItems": { "$ref": "#/definitions/nonNegativeIntegerDefault0" },
    \\    "uniqueItems": { "type": "boolean", "default": false },
    \\    "contains": { "$ref": "#" },
    \\    "maxProperties": { "$ref": "#/definitions/nonNegativeInteger" },
    \\    "minProperties": { "$ref": "#/definitions/nonNegativeIntegerDefault0" },
    \\    "required": { "$ref": "#/definitions/stringArray" },
    \\    "additionalProperties": { "$ref": "#" },
    \\    "definitions": { "type": "object", "additionalProperties": { "$ref": "#" }, "default": {} },
    \\    "properties": { "type": "object", "additionalProperties": { "$ref": "#" }, "default": {} },
    \\    "patternProperties": { "type": "object", "additionalProperties": { "$ref": "#" }, "propertyNames": { "format": "regex" }, "default": {} },
    \\    "dependencies": { "type": "object", "additionalProperties": { "anyOf": [{ "$ref": "#" }, { "$ref": "#/definitions/stringArray" }] } },
    \\    "propertyNames": { "$ref": "#" },
    \\    "const": {},
    \\    "enum": { "type": "array", "minItems": 1, "uniqueItems": true },
    \\    "type": { "anyOf": [{ "$ref": "#/definitions/simpleTypes" }, { "type": "array", "items": { "$ref": "#/definitions/simpleTypes" }, "minItems": 1, "uniqueItems": true }] },
    \\    "format": { "type": "string" },
    \\    "allOf": { "$ref": "#/definitions/schemaArray" },
    \\    "anyOf": { "$ref": "#/definitions/schemaArray" },
    \\    "oneOf": { "$ref": "#/definitions/schemaArray" },
    \\    "not": { "$ref": "#" }
    \\  },
    \\  "default": {}
    \\}
;

const RemoteLoader = struct {
    io: std.Io,

    fn getContent(ctx: *anyopaque, allocator: std.mem.Allocator, uri: []const u8) types.SchemaRequestResult {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        if (std.mem.startsWith(u8, uri, "http://localhost:1234/")) {
            const rel = uri["http://localhost:1234/".len..];
            const full_path = std.fs.path.join(allocator, &.{ fixtures_root, "remotes", rel }) catch {
                return .{ .ok = allocator.dupe(u8, "{}") catch unreachable };
            };
            defer allocator.free(full_path);
            const content = std.Io.Dir.cwd().readFileAlloc(self.io, full_path, allocator, .unlimited) catch {
                const msg = std.fmt.allocPrint(allocator, "{{ \"error\": \"Failed to load remote schema: {s}\" }}", .{uri}) catch unreachable;
                return .{ .ok = msg };
            };
            return .{ .ok = content };
        }
        if (std.mem.eql(u8, uri, "https://json-schema.org/draft-06/schema") or
            std.mem.eql(u8, uri, "http://json-schema.org/draft-06/schema#") or
            std.mem.eql(u8, uri, "http://json-schema.org/draft-06/schema"))
        {
            return .{ .ok = allocator.dupe(u8, draft06_meta_schema) catch unreachable };
        }
        return .{ .ok = allocator.dupe(u8, "{}") catch unreachable };
    }
};

const DraftSpec = struct {
    name: []const u8,
    draft: types.SchemaDraft,
    schema_uri: []const u8,
};

const drafts = [_]DraftSpec{
    .{ .name = "draft4", .draft = .v4, .schema_uri = "http://json-schema.org/draft-04/schema#" },
    .{ .name = "draft6", .draft = .v6, .schema_uri = "http://json-schema.org/draft-06/schema#" },
    .{ .name = "draft7", .draft = .v7, .schema_uri = "http://json-schema.org/draft-07/schema#" },
    .{ .name = "draft2019-09", .draft = .v2019_09, .schema_uri = "https://json-schema.org/draft/2019-09/schema" },
    .{ .name = "draft2020-12", .draft = .v2020_12, .schema_uri = "https://json-schema.org/draft/2020-12/schema" },
};

fn runDraftSuite(spec: DraftSpec) !void {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var loader = RemoteLoader{ .io = io };
    const req_svc = types.SchemaRequestService{
        .context = &loader,
        .getContentFn = RemoteLoader.getContent,
    };

    var schema_service = schema_service_mod.JSONSchemaService.init(allocator, req_svc, uri_util.defaultWorkspaceContext());
    defer schema_service.deinit();

    // Register built-in meta-schemas (matches getLanguageService)
    var meta_arena = std.heap.ArenaAllocator.init(allocator);
    defer meta_arena.deinit();
    const metas = try config_mod.buildBuiltInMetaSchemas(meta_arena.allocator());
    var contribs = try allocator.alloc(schema_service_mod.SchemaContributionEntry, metas.len);
    defer allocator.free(contribs);
    for (metas, 0..) |m, i| contribs[i] = .{ .uri = m.uri, .schema = m.schema };
    try schema_service.setSchemaContributions(contribs, &.{});

    var validator = validation_mod.JSONValidation.init(&schema_service);

    const folder_path = try std.fs.path.join(allocator, &.{ fixtures_root, "tests", spec.name });
    defer allocator.free(folder_path);

    var dir = try std.Io.Dir.cwd().openDir(io, folder_path, .{ .iterate = true });
    defer dir.close(io);

    var filenames: std.ArrayListUnmanaged([]u8) = .empty;
    defer {
        for (filenames.items) |f| allocator.free(f);
        filenames.deinit(allocator);
    }
    var iter = dir.iterate();
    while (try iter.next(io)) |entry| {
        if (entry.kind == .file and std.mem.endsWith(u8, entry.name, ".json")) {
            try filenames.append(allocator, try allocator.dupe(u8, entry.name));
        }
    }
    std.mem.sort([]u8, filenames.items, {}, struct {
        fn lt(_: void, a: []u8, b: []u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.lt);

    var total_cases: usize = 0;
    var failures: usize = 0;

    for (filenames.items) |file_name| {
        const raw = try dir.readFileAlloc(io, file_name, allocator, .unlimited);
        defer allocator.free(raw);

        var file_arena = std.heap.ArenaAllocator.init(allocator);
        defer file_arena.deinit();
        const fa = file_arena.allocator();

        const parsed_opt = try jsonc.parse(fa, raw, null, .{});
        const parsed = parsed_opt orelse return error.InvalidTestFixture;
        if (parsed != .array) continue;

        for (parsed.array) |group_val| {
            if (group_val != .object) continue;
            const group_desc = if (group_val.object.get("description")) |d| (if (d == .string) d.string else "") else "";
            const schema_json = group_val.object.get("schema") orelse continue;
            const tests_val = group_val.object.get("tests") orelse continue;
            if (tests_val != .array) continue;

            for (tests_val.array) |test_val| {
                if (test_val != .object) continue;
                const test_desc = if (test_val.object.get("description")) |d| (if (d == .string) d.string else "") else "";
                const data_val = test_val.object.get("data") orelse continue;
                const valid_val = test_val.object.get("valid") orelse continue;
                const expected_valid = if (valid_val == .bool) valid_val.bool else continue;

                total_cases += 1;

                var case_arena = std.heap.ArenaAllocator.init(allocator);
                defer case_arena.deinit();
                const ca = case_arena.allocator();

                const data_str = try jsonc.stringifyJsonValue(ca, data_val);
                var text_doc = try TextDocument.create(allocator, "foo://bar/file.json", "json", 0, data_str);
                defer text_doc.deinit();

                var json_doc = try parser.parse(allocator, &text_doc, .{});
                defer json_doc.deinit();
                try std.testing.expectEqual(@as(usize, 0), json_doc.syntax_errors.len);

                const sv = try schema_mod.SchemaValue.fromJsonValue(ca, schema_json);
                const schema_obj = (try schema_mod.asSchema(ca, sv)).?;
                if (schema_json == .object and !schema_obj.has("$schema")) {
                    try schema_obj.props.put(ca, "$schema", .{ .string = spec.schema_uri });
                }

                // Reset external schemas between cases so cases don't leak embedded $id state
                schema_service.clearExternalSchemas();

                const diags = try validator.doValidation(allocator, &text_doc, &json_doc, .{ .schema_draft = spec.draft }, schema_obj);
                defer parser.freeDiagnostics(allocator, diags);

                const actual_valid = diags.len == 0;
                if (actual_valid != expected_valid) {
                    failures += 1;
                    std.debug.print(
                        "FAIL [{s}/{s}] {s} :: {s} (expected valid={}, got {} diags",
                        .{ spec.name, file_name, group_desc, test_desc, expected_valid, diags.len },
                    );
                    if (diags.len > 0) std.debug.print(": {s}", .{diags[0].message});
                    std.debug.print(")\n", .{});
                }
            }
        }
    }

    try std.testing.expect(total_cases > 0);
    try std.testing.expectEqual(@as(usize, 0), failures);
}

test "JSON Schema Test Suite: draft4" {
    try runDraftSuite(drafts[0]);
}

test "JSON Schema Test Suite: draft6" {
    try runDraftSuite(drafts[1]);
}

test "JSON Schema Test Suite: draft7" {
    try runDraftSuite(drafts[2]);
}

test "JSON Schema Test Suite: draft2019-09" {
    try runDraftSuite(drafts[3]);
}

test "JSON Schema Test Suite: draft2020-12" {
    try runDraftSuite(drafts[4]);
}
