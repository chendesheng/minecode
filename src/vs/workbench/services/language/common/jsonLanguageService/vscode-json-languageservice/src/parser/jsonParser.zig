// Port of `vscode-json-languageservice/src/parser/jsonParser.ts`.
//
// Native UTF-8 adaptation: all offsets, lengths, and diagnostic ranges use
// 0-based UTF-8 byte positions.

const std = @import("std");
const Allocator = std.mem.Allocator;
const jsonc = @import("../../../jsonc-parser/src/main.zig");
const types = @import("../jsonLanguageTypes.zig");
const schema_mod = @import("../jsonSchema.zig");
const uri_util = @import("../uri.zig");
const strings = @import("../utils/strings.zig");
const vocabularies = @import("../services/vocabularies.zig");
const TextDocument = @import("../textDocument.zig").TextDocument;

const ASTNode = types.ASTNode;
const ASTNodeType = types.ASTNodeType;
const Diagnostic = types.Diagnostic;
const DiagnosticSeverity = types.DiagnosticSeverity;
const ErrorCode = types.ErrorCode;
const JSONPath = types.JSONPath;
const Range = types.Range;
const SchemaDraft = types.SchemaDraft;
const Segment = types.Segment;
const Vocabularies = types.Vocabularies;
const SchemaObject = schema_mod.SchemaObject;
const SchemaValue = schema_mod.SchemaValue;

pub const IRange = struct {
    offset: usize,
    length: usize,
};

pub const IProblem = struct {
    location: IRange,
    severity: ?DiagnosticSeverity = null,
    code: ?ErrorCode = null,
    message: []const u8,
};

pub const JSONDocumentConfig = struct {
    collect_comments: bool = false,
    schema_draft: ?SchemaDraft = null,
};

pub const IApplicableSchema = struct {
    node: *const ASTNode,
    inverted: bool = false,
    schema: *SchemaObject,
};

const FormatSpec = struct {
    error_message: []const u8,
    pattern: []const u8,
    ignore_case: bool = false,
};

fn getFormatSpec(name: []const u8) ?FormatSpec {
    if (std.mem.eql(u8, name, "color-hex")) return .{
        .error_message = "Invalid color format. Use #RGB, #RGBA, #RRGGBB or #RRGGBBAA.",
        .pattern = "^#([0-9A-Fa-f]{3,4}|([0-9A-Fa-f]{2}){3,4})$",
    };
    if (std.mem.eql(u8, name, "date-time")) return .{
        .error_message = "String is not a RFC3339 date-time.",
        .pattern = "^(\\d{4})-(0[1-9]|1[0-2])-(0[1-9]|[12][0-9]|3[01])T([01][0-9]|2[0-3]):([0-5][0-9]):([0-5][0-9]|60)(\\.[0-9]+)?(Z|(\\+|-)([01][0-9]|2[0-3]):([0-5][0-9]))$",
        .ignore_case = true,
    };
    if (std.mem.eql(u8, name, "date")) return .{
        .error_message = "String is not a RFC3339 date.",
        .pattern = "^(\\d{4})-(0[1-9]|1[0-2])-(0[1-9]|[12][0-9]|3[01])$",
        .ignore_case = true,
    };
    if (std.mem.eql(u8, name, "time")) return .{
        .error_message = "String is not a RFC3339 time.",
        .pattern = "^([01][0-9]|2[0-3]):([0-5][0-9]):([0-5][0-9]|60)(\\.[0-9]+)?(Z|(\\+|-)([01][0-9]|2[0-3]):([0-5][0-9]))$",
        .ignore_case = true,
    };
    if (std.mem.eql(u8, name, "duration")) return .{
        .error_message = "String is not an ISO 8601 duration.",
        .pattern = "^P(?!$)(\\d+Y)?(\\d+M)?(\\d+W)?(\\d+D)?(T(?=\\d)(\\d+H)?(\\d+M)?(\\d+(\\.\\d+)?S)?)?$",
    };
    if (std.mem.eql(u8, name, "uuid")) return .{
        .error_message = "String is not a valid UUID.",
        .pattern = "^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$",
        .ignore_case = true,
    };
    if (std.mem.eql(u8, name, "email")) return .{
        .error_message = "String is not an e-mail address.",
        .pattern = "^(([^<>()\\[\\]\\\\.,;:\\s@\"]+(\\.[^<>()\\[\\]\\\\.,;:\\s@\"]+)*)|(\".+\"))@((\\[[0-9]{1,3}\\.[0-9]{1,3}\\.[0-9]{1,3}\\.[0-9]{1,3}])|(([a-zA-Z0-9-]+\\.)+[a-zA-Z]{2,}))$",
    };
    if (std.mem.eql(u8, name, "hostname")) return .{
        .error_message = "String is not a hostname.",
        .pattern = "^(?=.{1,253}\\.?$)[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?(?:\\.[a-z0-9](?:[-0-9a-z]{0,61}[a-z0-9])?)*\\.?$",
        .ignore_case = true,
    };
    if (std.mem.eql(u8, name, "ipv4")) return .{
        .error_message = "String is not an IPv4 address.",
        .pattern = "^(?:(?:25[0-5]|2[0-4]\\d|1\\d\\d|[1-9]?\\d)\\.){3}(?:25[0-5]|2[0-4]\\d|1\\d\\d|[1-9]?\\d)$",
    };
    if (std.mem.eql(u8, name, "ipv6")) return .{
        .error_message = "String is not an IPv6 address.",
        .pattern = "^((([0-9a-f]{1,4}:){7}([0-9a-f]{1,4}|:))|(([0-9a-f]{1,4}:){6}(:[0-9a-f]{1,4}|((25[0-5]|2[0-4]\\d|1\\d\\d|[1-9]?\\d)(\\.(25[0-5]|2[0-4]\\d|1\\d\\d|[1-9]?\\d)){3})|:))|(([0-9a-f]{1,4}:){5}(((:[0-9a-f]{1,4}){1,2})|:((25[0-5]|2[0-4]\\d|1\\d\\d|[1-9]?\\d)(\\.(25[0-5]|2[0-4]\\d|1\\d\\d|[1-9]?\\d)){3})|:))|(([0-9a-f]{1,4}:){4}(((:[0-9a-f]{1,4}){1,3})|((:[0-9a-f]{1,4})?:((25[0-5]|2[0-4]\\d|1\\d\\d|[1-9]?\\d)(\\.(25[0-5]|2[0-4]\\d|1\\d\\d|[1-9]?\\d)){3}))|:))|(([0-9a-f]{1,4}:){3}(((:[0-9a-f]{1,4}){1,4})|((:[0-9a-f]{1,4}){0,2}:((25[0-5]|2[0-4]\\d|1\\d\\d|[1-9]?\\d)(\\.(25[0-5]|2[0-4]\\d|1\\d\\d|[1-9]?\\d)){3}))|:))|(([0-9a-f]{1,4}:){2}(((:[0-9a-f]{1,4}){1,5})|((:[0-9a-f]{1,4}){0,3}:((25[0-5]|2[0-4]\\d|1\\d\\d|[1-9]?\\d)(\\.(25[0-5]|2[0-4]\\d|1\\d\\d|[1-9]?\\d)){3}))|:))|(([0-9a-f]{1,4}:){1}(((:[0-9a-f]{1,4}){1,6})|((:[0-9a-f]{1,4}){0,4}:((25[0-5]|2[0-4]\\d|1\\d\\d|[1-9]?\\d)(\\.(25[0-5]|2[0-4]\\d|1\\d\\d|[1-9]?\\d)){3}))|:))|(:(((:[0-9a-f]{1,4}){1,7})|((:[0-9a-f]{1,4}){0,5}:((25[0-5]|2[0-4]\\d|1\\d\\d|[1-9]?\\d)(\\.(25[0-5]|2[0-4]\\d|1\\d\\d|[1-9]?\\d)){3}))|:)))$",
        .ignore_case = true,
    };
    return null;
}

pub fn normalizeId(allocator: Allocator, id: []const u8) ![]u8 {
    return uri_util.normalizeId(allocator, id);
}

pub fn getSchemaDraftFromId(allocator: Allocator, schema_id: []const u8) ?SchemaDraft {
    const norm = uri_util.normalizeId(allocator, schema_id) catch return null;
    defer allocator.free(norm);
    if (std.mem.eql(u8, norm, "https://json-schema.org/draft-03/schema")) return .v3;
    if (std.mem.eql(u8, norm, "https://json-schema.org/draft-04/schema")) return .v4;
    if (std.mem.eql(u8, norm, "https://json-schema.org/draft-06/schema")) return .v6;
    if (std.mem.eql(u8, norm, "https://json-schema.org/draft-07/schema")) return .v7;
    if (std.mem.eql(u8, norm, "https://json-schema.org/draft/2019-09/schema")) return .v2019_09;
    if (std.mem.eql(u8, norm, "https://json-schema.org/draft/2020-12/schema")) return .v2020_12;
    return null;
}

pub fn asSchema(arena: Allocator, value: ?SchemaValue) Allocator.Error!?*SchemaObject {
    return schema_mod.asSchema(arena, value);
}

pub fn contains(node: *const ASTNode, offset: usize, include_right_bound: bool) bool {
    return (offset >= node.offset and offset < node.offset + node.length) or
        (include_right_bound and offset == node.offset + node.length);
}

pub fn findNodeAtOffset(node: *const ASTNode, offset: usize, include_right_bound: bool) ?*const ASTNode {
    if (contains(node, offset, include_right_bound)) {
        const count = node.childCount();
        for (0..count) |i| {
            const child = node.childAt(i);
            if (child.offset > offset) break;
            if (findNodeAtOffset(child, offset, include_right_bound)) |found| {
                return found;
            }
        }
        return node;
    }
    return null;
}

pub fn getNodePath(allocator: Allocator, node: *const ASTNode) Allocator.Error![]Segment {
    var path: std.ArrayListUnmanaged(Segment) = .empty;
    errdefer {
        for (path.items) |seg| {
            if (seg == .property) allocator.free(seg.property);
        }
        path.deinit(allocator);
    }
    try collectNodePath(allocator, node, &path);
    return path.toOwnedSlice(allocator);
}

fn collectNodePath(allocator: Allocator, node: *const ASTNode, out: *std.ArrayListUnmanaged(Segment)) Allocator.Error!void {
    const parent = node.parent orelse return;
    try collectNodePath(allocator, parent, out);
    if (parent.type == .property) {
        try out.append(allocator, .{ .property = try allocator.dupe(u8, parent.keyNode().stringValue()) });
    } else if (parent.type == .array) {
        for (parent.items(), 0..) |child, idx| {
            if (child == node) {
                try out.append(allocator, .{ .index = @intCast(idx) });
                break;
            }
        }
    }
}

pub fn getNodeValue(allocator: Allocator, node: *const ASTNode) Allocator.Error!jsonc.JsonValue {
    return switch (node.type) {
        .array => blk: {
            const items = node.items();
            const arr = try allocator.alloc(jsonc.JsonValue, items.len);
            var built: usize = 0;
            errdefer {
                for (arr[0..built]) |*v| v.deinit(allocator);
                allocator.free(arr);
            }
            for (items, 0..) |item, i| {
                arr[i] = try getNodeValue(allocator, item);
                built = i + 1;
            }
            break :blk .{ .array = arr };
        },
        .object => blk: {
            var obj: std.StringArrayHashMapUnmanaged(jsonc.JsonValue) = .empty;
            errdefer {
                var it = obj.iterator();
                while (it.next()) |e| {
                    allocator.free(e.key_ptr.*);
                    e.value_ptr.deinit(allocator);
                }
                obj.deinit(allocator);
            }
            for (node.properties()) |prop| {
                const val_node = prop.valueNode() orelse continue;
                const key = prop.keyNode().stringValue();
                const val = try getNodeValue(allocator, val_node);
                if (obj.getPtr(key)) |existing| {
                    existing.deinit(allocator);
                    existing.* = val;
                } else {
                    const key_copy = try allocator.dupe(u8, key);
                    errdefer allocator.free(key_copy);
                    try obj.put(allocator, key_copy, val);
                }
            }
            break :blk .{ .object = obj };
        },
        .string => .{ .string = try allocator.dupe(u8, node.stringValue()) },
        .number => .{ .number = node.numberValue() },
        .boolean => .{ .bool = node.boolValue() },
        .null => .null,
        .property => .null,
    };
}

pub const EvaluationContext = struct {
    schema_draft: SchemaDraft,
    explicit_schema_draft: ?SchemaDraft = null,
    active_vocabularies: ?*const Vocabularies = null,
};

pub const SchemaCollector = struct {
    arena: Allocator,
    noop: bool = false,
    focus_offset: ?usize = null,
    exclude: ?*const ASTNode = null,
    schemas: std.ArrayListUnmanaged(IApplicableSchema) = .empty,

    pub fn add(self: *SchemaCollector, item: IApplicableSchema) Allocator.Error!void {
        if (self.noop) return;
        try self.schemas.append(self.arena, item);
    }

    pub fn merge(self: *SchemaCollector, other: *const SchemaCollector) Allocator.Error!void {
        if (self.noop or other.noop) return;
        try self.schemas.appendSlice(self.arena, other.schemas.items);
    }

    pub fn include(self: *const SchemaCollector, node: *const ASTNode) bool {
        if (self.noop) return true;
        if (self.exclude != null and node == self.exclude.?) return false;
        if (self.focus_offset) |off| return contains(node, off, false);
        return true;
    }

    pub fn newSub(self: *const SchemaCollector) SchemaCollector {
        return .{
            .arena = self.arena,
            .noop = self.noop,
            .focus_offset = null,
            .exclude = self.exclude,
        };
    }
};

pub const ValidationResult = struct {
    arena: Allocator,
    problems: std.ArrayListUnmanaged(IProblem) = .empty,
    properties_matches: usize = 0,
    processed_properties: std.StringHashMapUnmanaged(void) = .empty,
    properties_value_matches: usize = 0,
    primary_value_matches: usize = 0,
    enum_value_match: bool = false,
    enum_values: ?std.ArrayListUnmanaged(SchemaValue) = null,

    pub fn init(arena: Allocator) ValidationResult {
        return .{ .arena = arena };
    }

    pub fn hasProblems(self: *const ValidationResult) bool {
        for (self.problems.items) |p| {
            if (p.code != .Deprecated) return true;
        }
        return false;
    }

    pub fn merge(self: *ValidationResult, other: *const ValidationResult) Allocator.Error!void {
        try self.problems.appendSlice(self.arena, other.problems.items);
        self.properties_matches += other.properties_matches;
        self.properties_value_matches += other.properties_value_matches;
        try self.mergeProcessedProperties(other);
    }

    pub fn mergeEnumValues(self: *ValidationResult, other: *const ValidationResult) Allocator.Error!void {
        if (!self.enum_value_match and !other.enum_value_match and self.enum_values != null and other.enum_values != null) {
            try self.enum_values.?.appendSlice(self.arena, other.enum_values.?.items);
        }
    }

    pub fn updateEnumMismatchProblemMessages(self: *ValidationResult) Allocator.Error!void {
        if (!self.enum_value_match) {
            if (self.enum_values) |vals| {
                for (self.problems.items) |*err_item| {
                    if (err_item.code == .EnumValueMismatch) {
                        err_item.message = try formatEnumMismatchMessage(self.arena, vals.items);
                    }
                }
            }
        }
    }

    pub fn mergePropertyMatch(self: *ValidationResult, prop_result: *const ValidationResult) Allocator.Error!void {
        try self.problems.appendSlice(self.arena, prop_result.problems.items);
        self.properties_matches += 1;
        if (prop_result.enum_value_match or (!prop_result.hasProblems() and prop_result.properties_matches > 0)) {
            self.properties_value_matches += 1;
        }
        if (prop_result.enum_value_match and prop_result.enum_values != null and prop_result.enum_values.?.items.len == 1) {
            self.primary_value_matches += 1;
        }
    }

    pub fn mergeProcessedProperties(self: *ValidationResult, other: *const ValidationResult) Allocator.Error!void {
        var it = other.processed_properties.keyIterator();
        while (it.next()) |key| {
            try self.processed_properties.put(self.arena, key.*, {});
        }
    }

    pub fn compare(self: *const ValidationResult, other: *const ValidationResult) i32 {
        const self_has = self.hasProblems();
        const other_has = other.hasProblems();
        if (self_has != other_has) return if (self_has) -1 else 1;
        if (self.enum_value_match != other.enum_value_match) return if (other.enum_value_match) -1 else 1;
        if (self.primary_value_matches != other.primary_value_matches) {
            return if (self.primary_value_matches > other.primary_value_matches) 1 else -1;
        }
        if (self.properties_value_matches != other.properties_value_matches) {
            return if (self.properties_value_matches > other.properties_value_matches) 1 else -1;
        }
        if (self.properties_matches != other.properties_matches) {
            return if (self.properties_matches > other.properties_matches) 1 else -1;
        }
        return 0;
    }
};

fn formatEnumMismatchMessage(arena: Allocator, values: []const SchemaValue) Allocator.Error![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    try out.appendSlice(arena, "Value is not accepted. Valid values: ");
    for (values, 0..) |v, i| {
        if (i > 0) try out.appendSlice(arena, ", ");
        try schema_mod.writeSchemaValue(arena, &out, v);
    }
    try out.append(arena, '.');
    return out.toOwnedSlice(arena);
}

pub const JSONDocument = struct {
    arena: std.heap.ArenaAllocator,
    root: ?*ASTNode = null,
    syntax_errors: []Diagnostic = &.{},
    comments: []Range = &.{},

    pub fn deinit(self: *JSONDocument) void {
        self.arena.deinit();
        self.* = undefined;
    }

    pub fn getNodeFromOffset(self: *const JSONDocument, offset: usize, include_right_bound: bool) ?*const ASTNode {
        const root = self.root orelse return null;
        return findNodeAtOffset(root, offset, include_right_bound);
    }

    pub fn visit(self: *const JSONDocument, ctx: *anyopaque, visitor_fn: *const fn (*anyopaque, *const ASTNode) bool) void {
        const root = self.root orelse return;
        _ = visitNode(root, ctx, visitor_fn);
    }

    fn visitNode(node: *const ASTNode, ctx: *anyopaque, visitor_fn: *const fn (*anyopaque, *const ASTNode) bool) bool {
        var cont = visitor_fn(ctx, node);
        const count = node.childCount();
        var i: usize = 0;
        while (i < count and cont) : (i += 1) {
            cont = visitNode(node.childAt(i), ctx, visitor_fn);
        }
        return cont;
    }

    /// Validates this document against `schema`. Returns caller-owned diagnostics
    /// (free each diagnostic and the slice using `freeDiagnostics`).
    pub fn validate(
        self: *const JSONDocument,
        allocator: Allocator,
        text_document: *TextDocument,
        schema_opt: ?*SchemaObject,
        severity: DiagnosticSeverity,
        schema_draft: ?SchemaDraft,
        active_vocabularies: ?*const Vocabularies,
    ) Allocator.Error!?[]Diagnostic {
        const root = self.root orelse return null;
        const schema = schema_opt orelse return null;

        var scratch = std.heap.ArenaAllocator.init(allocator);
        defer scratch.deinit();
        const a = scratch.allocator();

        var validation_result = ValidationResult.init(a);
        const drafts = resolveDrafts(a, schema, schema_draft);
        const context = EvaluationContext{
            .schema_draft = drafts.effective_draft,
            .explicit_schema_draft = drafts.explicit_draft,
            .active_vocabularies = active_vocabularies,
        };
        var collector = SchemaCollector{ .arena = a, .noop = true };
        var schema_stack: std.ArrayListUnmanaged(*SchemaObject) = .empty;
        var schema_roots: std.ArrayListUnmanaged(*SchemaObject) = .empty;
        try schema_roots.append(a, schema);

        try validateNode(a, root, schema, &validation_result, &collector, context, &schema_stack, &schema_roots);

        var out = try allocator.alloc(Diagnostic, validation_result.problems.items.len);
        var built: usize = 0;
        errdefer {
            for (out[0..built]) |*d| d.deinit(allocator);
            allocator.free(out);
        }
        for (validation_result.problems.items, 0..) |p, i| {
            const range = Range.create(
                text_document.positionAt(p.location.offset),
                text_document.positionAt(p.location.offset + p.location.length),
            );
            out[i] = .{
                .range = range,
                .message = try allocator.dupe(u8, p.message),
                .severity = p.severity orelse severity,
                .code = if (p.code) |c| @backingInt(c) else null,
            };
            built = i + 1;
        }
        return out;
    }

    pub fn getMatchingSchemas(
        self: *const JSONDocument,
        allocator: Allocator,
        schema_opt: ?*SchemaObject,
        focus_offset: ?usize,
        exclude: ?*const ASTNode,
        active_vocabularies: ?*const Vocabularies,
    ) Allocator.Error![]IApplicableSchema {
        const root = self.root orelse return try allocator.alloc(IApplicableSchema, 0);
        const schema = schema_opt orelse return try allocator.alloc(IApplicableSchema, 0);

        var scratch = std.heap.ArenaAllocator.init(allocator);
        defer scratch.deinit();
        const a = scratch.allocator();

        var validation_result = ValidationResult.init(a);
        const drafts = resolveDrafts(a, schema, null);
        const context = EvaluationContext{
            .schema_draft = drafts.effective_draft,
            .explicit_schema_draft = drafts.explicit_draft,
            .active_vocabularies = active_vocabularies,
        };
        var collector = SchemaCollector{
            .arena = a,
            .noop = false,
            .focus_offset = focus_offset,
            .exclude = exclude,
        };
        var schema_stack: std.ArrayListUnmanaged(*SchemaObject) = .empty;
        var schema_roots: std.ArrayListUnmanaged(*SchemaObject) = .empty;
        try schema_roots.append(a, schema);

        try validateNode(a, root, schema, &validation_result, &collector, context, &schema_stack, &schema_roots);

        return allocator.dupe(IApplicableSchema, collector.schemas.items);
    }
};

pub fn freeDiagnostics(allocator: Allocator, diagnostics: []Diagnostic) void {
    for (diagnostics) |*d| d.deinit(allocator);
    if (diagnostics.len > 0) allocator.free(diagnostics);
}

fn resolveDrafts(arena: Allocator, schema: *const SchemaObject, schema_draft_override: ?SchemaDraft) struct { explicit_draft: ?SchemaDraft, effective_draft: SchemaDraft } {
    const explicit_draft = schema_draft_override orelse
        (if (schema.getString("$schema")) |s| getSchemaDraftFromId(arena, s) else null);
    const effective_draft = explicit_draft orelse .v2020_12;
    return .{ .explicit_draft = explicit_draft, .effective_draft = effective_draft };
}

fn isKeyword201909(keyword: []const u8) bool {
    return std.mem.eql(u8, keyword, "dependentRequired") or
        std.mem.eql(u8, keyword, "dependentSchemas") or
        std.mem.eql(u8, keyword, "unevaluatedProperties") or
        std.mem.eql(u8, keyword, "unevaluatedItems") or
        std.mem.eql(u8, keyword, "minContains") or
        std.mem.eql(u8, keyword, "maxContains");
}

fn isKeywordEnabledInContext(keyword: []const u8, context: EvaluationContext) bool {
    if (std.mem.eql(u8, keyword, "dependencies")) {
        return @backingInt(context.schema_draft) <= @backingInt(SchemaDraft.v7);
    }
    if (isKeyword201909(keyword)) {
        return @backingInt(context.schema_draft) >= @backingInt(SchemaDraft.v2019_09);
    }
    if (std.mem.eql(u8, keyword, "prefixItems")) {
        return @backingInt(context.schema_draft) >= @backingInt(SchemaDraft.v2020_12);
    }
    if (@backingInt(context.schema_draft) >= @backingInt(SchemaDraft.v2019_09) and context.active_vocabularies != null) {
        return vocabularies.isKeywordEnabled(keyword, context.active_vocabularies);
    }
    return true;
}

fn hasRecursiveAnchor(s: *const SchemaObject) bool {
    return s.getBool("$recursiveAnchor") == true;
}

fn isSchemaRoot(s: *const SchemaObject) bool {
    return s.getSchemaId() != null;
}

fn validateNode(
    arena: Allocator,
    n_opt: ?*const ASTNode,
    schema: *SchemaObject,
    validation_result: *ValidationResult,
    matching_schemas: *SchemaCollector,
    context: EvaluationContext,
    schema_stack: *std.ArrayListUnmanaged(*SchemaObject),
    schema_roots: *std.ArrayListUnmanaged(*SchemaObject),
) Allocator.Error!void {
    const n = n_opt orelse return;
    if (!matching_schemas.include(n)) return;
    if (n.type == .property) {
        return validateNode(arena, n.valueNode(), schema, validation_result, matching_schemas, context, schema_stack, schema_roots);
    }
    const node = n;

    if (schema.getString("$recursiveRef") != null) {
        var current_resource_root: ?*SchemaObject = null;
        var idx = schema_stack.items.len;
        while (idx > 0) {
            idx -= 1;
            if (isSchemaRoot(schema_stack.items[idx])) {
                current_resource_root = schema_stack.items[idx];
                break;
            }
        }
        var target_schema: ?*SchemaObject = null;
        if (current_resource_root != null and hasRecursiveAnchor(current_resource_root.?)) {
            for (schema_stack.items) |s| {
                if (hasRecursiveAnchor(s)) {
                    target_schema = s;
                    break;
                }
            }
        } else {
            target_schema = current_resource_root orelse (if (schema_roots.items.len > 0) schema_roots.items[0] else null);
        }
        if (target_schema) |ts| {
            if (ts != schema) {
                try validateNode(arena, node, ts, validation_result, matching_schemas, context, schema_stack, schema_roots);
            }
        }
    }

    const is_new_root = isSchemaRoot(schema) and std.mem.indexOfScalar(*SchemaObject, schema_roots.items, schema) == null;
    if (is_new_root) {
        try schema_roots.append(arena, schema);
    }
    try schema_stack.append(arena, schema);
    defer {
        _ = schema_stack.pop();
        if (is_new_root) _ = schema_roots.pop();
    }

    if (schema.dynamic_ref_info) |dyn_info| {
        if (dyn_info.target) |dyn_target| {
            var target_schema = dyn_target;
            if (dyn_info.name) |dyn_name| {
                if (dyn_target.getString("$dynamicAnchor")) |target_anchor| {
                    if (std.mem.eql(u8, target_anchor, dyn_name)) {
                        for (schema_roots.items) |root_s| {
                            if (root_s.anchor_maps) |maps| {
                                if (maps.dynamic.get(dyn_name)) |candidate| {
                                    target_schema = candidate;
                                    break;
                                }
                            }
                        }
                    }
                }
            }
            if (target_schema != schema) {
                try validateNode(arena, node, target_schema, validation_result, matching_schemas, context, schema_stack, schema_roots);
            }
        }
    }

    try validateGenericNode(arena, node, schema, validation_result, matching_schemas, context, schema_stack, schema_roots);

    switch (node.type) {
        .object => try validateObjectNode(arena, node, schema, validation_result, matching_schemas, context, schema_stack, schema_roots),
        .array => try validateArrayNode(arena, node, schema, validation_result, matching_schemas, context, schema_stack, schema_roots),
        .string => try validateStringNode(arena, node, schema, validation_result, context),
        .number => try validateNumberNode(arena, node, schema, validation_result, context),
        else => {},
    }

    try matching_schemas.add(.{ .node = node, .schema = schema });
}

fn matchesType(node: *const ASTNode, type_name: []const u8) bool {
    const node_type_str: []const u8 = switch (node.type) {
        .object => "object",
        .array => "array",
        .string => "string",
        .number => "number",
        .boolean => "boolean",
        .null => "null",
        .property => "property",
    };
    return std.mem.eql(u8, node_type_str, type_name) or
        (std.mem.eql(u8, type_name, "integer") and node.type == .number and node.isInteger());
}

fn validateGenericNode(
    arena: Allocator,
    node: *const ASTNode,
    schema: *SchemaObject,
    validation_result: *ValidationResult,
    matching_schemas: *SchemaCollector,
    context: EvaluationContext,
    schema_stack: *std.ArrayListUnmanaged(*SchemaObject),
    schema_roots: *std.ArrayListUnmanaged(*SchemaObject),
) Allocator.Error!void {
    if (schema.get("type")) |type_val| {
        if (isKeywordEnabledInContext("type", context)) {
            switch (type_val) {
                .array => |arr| {
                    var matched = false;
                    for (arr.items) |item| {
                        if (item == .string and matchesType(node, item.string)) {
                            matched = true;
                            break;
                        }
                    }
                    if (!matched) {
                        const msg = if (schema.getString("errorMessage")) |em|
                            em
                        else blk: {
                            var buf: std.ArrayListUnmanaged(u8) = .empty;
                            try buf.appendSlice(arena, "Incorrect type. Expected one of ");
                            var first = true;
                            for (arr.items) |item| {
                                if (item == .string) {
                                    if (!first) try buf.appendSlice(arena, ", ");
                                    first = false;
                                    try buf.appendSlice(arena, item.string);
                                }
                            }
                            try buf.append(arena, '.');
                            break :blk try buf.toOwnedSlice(arena);
                        };
                        try validation_result.problems.append(arena, .{
                            .location = .{ .offset = node.offset, .length = node.length },
                            .message = msg,
                        });
                    }
                },
                .string => |t| {
                    if (!matchesType(node, t)) {
                        const msg = schema.getString("errorMessage") orelse
                            try std.fmt.allocPrint(arena, "Incorrect type. Expected \"{s}\".", .{t});
                        try validation_result.problems.append(arena, .{
                            .location = .{ .offset = node.offset, .length = node.length },
                            .message = msg,
                        });
                    }
                },
                else => {},
            }
        }
    }

    if (schema.getArray("allOf")) |all_of| {
        if (isKeywordEnabledInContext("allOf", context)) {
            for (all_of) |sub_ref| {
                const sub_schema = (try asSchema(arena, sub_ref)) orelse continue;
                var sub_res = ValidationResult.init(arena);
                var sub_match = matching_schemas.newSub();
                try validateNode(arena, node, sub_schema, &sub_res, &sub_match, context, schema_stack, schema_roots);
                try validation_result.merge(&sub_res);
                try matching_schemas.merge(&sub_match);
            }
        }
    }

    if (try asSchema(arena, schema.get("not"))) |not_schema| {
        if (isKeywordEnabledInContext("not", context)) {
            var sub_res = ValidationResult.init(arena);
            var sub_match = matching_schemas.newSub();
            try validateNode(arena, node, not_schema, &sub_res, &sub_match, context, schema_stack, schema_roots);
            if (!sub_res.hasProblems()) {
                try validation_result.problems.append(arena, .{
                    .location = .{ .offset = node.offset, .length = node.length },
                    .message = schema.getString("errorMessage") orelse "Matches a schema that is not allowed.",
                });
            }
            for (sub_match.schemas.items) |*ms| {
                ms.inverted = !ms.inverted;
                try matching_schemas.add(ms.*);
            }
        }
    }

    if (schema.getArray("anyOf")) |any_of| {
        if (isKeywordEnabledInContext("anyOf", context)) {
            try testAlternatives(arena, node, any_of, false, validation_result, matching_schemas, context, schema_stack, schema_roots);
        }
    }
    if (schema.getArray("oneOf")) |one_of| {
        if (isKeywordEnabledInContext("oneOf", context)) {
            try testAlternatives(arena, node, one_of, true, validation_result, matching_schemas, context, schema_stack, schema_roots);
        }
    }

    if (try asSchema(arena, schema.get("if"))) |if_schema| {
        if (isKeywordEnabledInContext("if", context)) {
            var sub_res = ValidationResult.init(arena);
            var sub_match = matching_schemas.newSub();
            try validateNode(arena, node, if_schema, &sub_res, &sub_match, context, schema_stack, schema_roots);
            try matching_schemas.merge(&sub_match);
            if (!sub_res.hasProblems()) {
                try validation_result.mergeProcessedProperties(&sub_res);
                if (try asSchema(arena, schema.get("then"))) |then_schema| {
                    var branch_res = ValidationResult.init(arena);
                    var branch_match = matching_schemas.newSub();
                    try validateNode(arena, node, then_schema, &branch_res, &branch_match, context, schema_stack, schema_roots);
                    try validation_result.merge(&branch_res);
                    try matching_schemas.merge(&branch_match);
                }
            } else if (try asSchema(arena, schema.get("else"))) |else_schema| {
                var branch_res = ValidationResult.init(arena);
                var branch_match = matching_schemas.newSub();
                try validateNode(arena, node, else_schema, &branch_res, &branch_match, context, schema_stack, schema_roots);
                try validation_result.merge(&branch_res);
                try matching_schemas.merge(&branch_match);
            }
        }
    }

    if (schema.getArray("enum")) |enum_arr| {
        if (isKeywordEnabledInContext("enum", context)) {
            var val = try getNodeValue(arena, node);
            _ = &val;
            var enum_match = false;
            for (enum_arr) |e| {
                if (e.eqlJsonValue(val)) {
                    enum_match = true;
                    break;
                }
            }
            var vals_copy: std.ArrayListUnmanaged(SchemaValue) = .empty;
            try vals_copy.appendSlice(arena, enum_arr);
            validation_result.enum_values = vals_copy;
            validation_result.enum_value_match = enum_match;
            if (!enum_match) {
                try validation_result.problems.append(arena, .{
                    .location = .{ .offset = node.offset, .length = node.length },
                    .code = .EnumValueMismatch,
                    .message = schema.getString("errorMessage") orelse try formatEnumMismatchMessage(arena, enum_arr),
                });
            }
        }
    }

    if (schema.get("const")) |const_val| {
        if (isKeywordEnabledInContext("const", context)) {
            const val = try getNodeValue(arena, node);
            if (!const_val.eqlJsonValue(val)) {
                const msg = schema.getString("errorMessage") orelse blk: {
                    const s = try schema_mod.stringifySchemaValue(arena, const_val);
                    break :blk try std.fmt.allocPrint(arena, "Value must be {s}.", .{s});
                };
                try validation_result.problems.append(arena, .{
                    .location = .{ .offset = node.offset, .length = node.length },
                    .code = .EnumValueMismatch,
                    .message = msg,
                });
                validation_result.enum_value_match = false;
            } else {
                validation_result.enum_value_match = true;
            }
            var vals_copy: std.ArrayListUnmanaged(SchemaValue) = .empty;
            try vals_copy.append(arena, const_val);
            validation_result.enum_values = vals_copy;
        }
    }

    const dep_msg = schema.getString("deprecationMessage");
    const is_deprecated = schema.getBool("deprecated") == true;
    if (dep_msg != null or is_deprecated) {
        const msg = dep_msg orelse "Value is deprecated";
        const target_node = if (node.parent != null and node.parent.?.type == .property) node.parent.? else node;
        try validation_result.problems.append(arena, .{
            .location = .{ .offset = target_node.offset, .length = target_node.length },
            .severity = .Warning,
            .message = msg,
            .code = .Deprecated,
        });
    }
}

fn testAlternatives(
    arena: Allocator,
    node: *const ASTNode,
    alternatives: []const SchemaValue,
    max_one_match: bool,
    validation_result: *ValidationResult,
    matching_schemas: *SchemaCollector,
    context: EvaluationContext,
    schema_stack: *std.ArrayListUnmanaged(*SchemaObject),
    schema_roots: *std.ArrayListUnmanaged(*SchemaObject),
) Allocator.Error!void {
    const BestMatch = struct {
        schema: *SchemaObject,
        validation_result: ValidationResult,
        matching_schemas: SchemaCollector,
    };

    const alts_to_test = (try tryDiscriminatorOptimization(arena, node, alternatives)) orelse alternatives;

    var matches_count: usize = 0;
    var best_match: ?BestMatch = null;

    for (alts_to_test) |sub_ref| {
        const sub_schema = (try asSchema(arena, sub_ref)) orelse continue;
        var sub_res = ValidationResult.init(arena);
        var sub_match = matching_schemas.newSub();
        try validateNode(arena, node, sub_schema, &sub_res, &sub_match, context, schema_stack, schema_roots);
        if (!sub_res.hasProblems()) {
            matches_count += 1;
        }
        if (best_match == null) {
            best_match = .{ .schema = sub_schema, .validation_result = sub_res, .matching_schemas = sub_match };
        } else {
            var bm = &best_match.?;
            if (!max_one_match and !sub_res.hasProblems() and !bm.validation_result.hasProblems()) {
                try bm.matching_schemas.merge(&sub_match);
                bm.validation_result.properties_matches += sub_res.properties_matches;
                bm.validation_result.properties_value_matches += sub_res.properties_value_matches;
                try bm.validation_result.mergeProcessedProperties(&sub_res);
            } else {
                const cmp = sub_res.compare(&bm.validation_result);
                if (cmp > 0) {
                    best_match = .{ .schema = sub_schema, .validation_result = sub_res, .matching_schemas = sub_match };
                } else if (cmp == 0) {
                    try bm.matching_schemas.merge(&sub_match);
                    try bm.validation_result.mergeEnumValues(&sub_res);
                }
            }
        }
    }

    if (matches_count > 1 and max_one_match) {
        try validation_result.problems.append(arena, .{
            .location = .{ .offset = node.offset, .length = 1 },
            .message = "Matches multiple schemas when only one must validate.",
        });
    }
    if (best_match) |*bm| {
        try bm.validation_result.updateEnumMismatchProblemMessages();
        try validation_result.merge(&bm.validation_result);
        try matching_schemas.merge(&bm.matching_schemas);
    }
}

fn tryDiscriminatorOptimization(arena: Allocator, node: *const ASTNode, alternatives: []const SchemaValue) Allocator.Error!?[]const SchemaValue {
    if (alternatives.len < 2) return null;

    if (node.type == .object and node.properties().len > 0) {
        // key -> (discriminator_string_value -> list of alternative indices)
        var const_map: std.StringHashMapUnmanaged(std.StringHashMapUnmanaged(std.ArrayListUnmanaged(usize))) = .empty;
        for (alternatives, 0..) |alt_ref, alt_idx| {
            const alt = (try asSchema(arena, alt_ref)) orelse return null;
            const props = alt.getObject("properties") orelse return null;
            var it = props.props.iterator();
            while (it.next()) |entry| {
                const prop_schema = (try asSchema(arena, entry.value_ptr.*)) orelse continue;
                if (prop_schema.get("const")) |c| {
                    if (c == .string) {
                        const gop = try const_map.getOrPut(arena, entry.key_ptr.*);
                        if (!gop.found_existing) gop.value_ptr.* = .empty;
                        const vgop = try gop.value_ptr.getOrPut(arena, c.string);
                        if (!vgop.found_existing) vgop.value_ptr.* = .empty;
                        try vgop.value_ptr.append(arena, alt_idx);
                    }
                } else if (prop_schema.getArray("enum")) |enum_arr| {
                    for (enum_arr) |ev| {
                        if (ev == .string) {
                            const gop = try const_map.getOrPut(arena, entry.key_ptr.*);
                            if (!gop.found_existing) gop.value_ptr.* = .empty;
                            const vgop = try gop.value_ptr.getOrPut(arena, ev.string);
                            if (!vgop.found_existing) vgop.value_ptr.* = .empty;
                            try vgop.value_ptr.append(arena, alt_idx);
                        }
                    }
                }
            }
        }
        var it = const_map.iterator();
        while (it.next()) |entry| {
            var covered: std.AutoHashMapUnmanaged(usize, void) = .empty;
            var vit = entry.value_ptr.valueIterator();
            while (vit.next()) |indices| {
                for (indices.items) |idx| try covered.put(arena, idx, {});
            }
            if (covered.count() == alternatives.len) {
                for (node.properties()) |prop| {
                    if (std.mem.eql(u8, prop.keyNode().stringValue(), entry.key_ptr.*)) {
                        if (prop.valueNode()) |vn| {
                            if (vn.type == .string) {
                                if (entry.value_ptr.get(vn.stringValue())) |matching| {
                                    var out = try arena.alloc(SchemaValue, matching.items.len);
                                    for (matching.items, 0..) |idx, j| out[j] = alternatives[idx];
                                    return out;
                                }
                            }
                        }
                        break;
                    }
                }
                break;
            }
        }
    }
    return null;
}

const NormalizedFloat = struct {
    value: f64,
    multiplier: i32,
};

fn normalizeFloat(float_val: f64) ?NormalizedFloat {
    if (std.math.isNan(float_val) or std.math.isInf(float_val)) return null;
    var buf: [64]u8 = undefined;
    // Scientific notation gives exact significant digits + base-10 exponent.
    const s = std.fmt.bufPrint(&buf, "{e}", .{float_val}) catch return null;
    const e_pos = std.mem.indexOfAny(u8, s, "eE") orelse return null;
    const mantissa = s[0..e_pos];
    const exp = std.fmt.parseInt(i32, s[e_pos + 1 ..], 10) catch return null;

    var digits_buf: [64]u8 = undefined;
    var dlen: usize = 0;
    var frac_len: i32 = 0;
    var saw_dot = false;
    for (mantissa) |ch| {
        if (ch == '.') {
            saw_dot = true;
            continue;
        }
        if (dlen >= digits_buf.len) return null;
        digits_buf[dlen] = ch;
        dlen += 1;
        if (saw_dot) frac_len += 1;
    }
    // Trim trailing zeros in fractional part to keep integer mantissa compact
    while (frac_len > 0 and dlen > 1 and digits_buf[dlen - 1] == '0') {
        dlen -= 1;
        frac_len -= 1;
    }
    const val = std.fmt.parseFloat(f64, digits_buf[0..dlen]) catch return null;
    return .{
        .value = val,
        .multiplier = frac_len - exp,
    };
}

fn validateNumberNode(
    arena: Allocator,
    node: *const ASTNode,
    schema: *SchemaObject,
    validation_result: *ValidationResult,
    context: EvaluationContext,
) Allocator.Error!void {
    const val = node.numberValue();

    if (schema.getNumber("multipleOf")) |mult| {
        if (isKeywordEnabledInContext("multipleOf", context)) {
            var remainder: f64 = -1;
            if (!std.math.isNan(mult) and !std.math.isInf(mult) and @trunc(mult) == mult) {
                remainder = @rem(val, mult);
            } else {
                const norm_mult_opt = normalizeFloat(mult);
                const norm_val_opt = normalizeFloat(val);
                if (norm_mult_opt != null and norm_val_opt != null) {
                    var norm_mult = norm_mult_opt.?;
                    var norm_val = norm_val_opt.?;
                    const diff: i32 = if (norm_val.multiplier >= norm_mult.multiplier)
                        norm_val.multiplier - norm_mult.multiplier
                    else
                        norm_mult.multiplier - norm_val.multiplier;
                    const scale = std.math.pow(f64, 10.0, @floatFromInt(diff));
                    if (norm_val.multiplier < norm_mult.multiplier) {
                        norm_val.value *= scale;
                    } else {
                        norm_mult.value *= scale;
                    }
                    remainder = @rem(norm_val.value, norm_mult.value);
                }
            }
            if (remainder != 0) {
                var num_buf: [64]u8 = undefined;
                const num_str = jsonc.formatJsNumber(&num_buf, mult);
                try validation_result.problems.append(arena, .{
                    .location = .{ .offset = node.offset, .length = node.length },
                    .message = try std.fmt.allocPrint(arena, "Value is not divisible by {s}.", .{num_str}),
                });
            }
        }
    }

    const min_val = schema.getNumber("minimum");
    const max_val = schema.getNumber("maximum");
    const excl_min_raw = schema.get("exclusiveMinimum");
    const excl_max_raw = schema.get("exclusiveMaximum");

    const excl_min: ?f64 = if (excl_min_raw) |em| switch (em) {
        .number => |n| n,
        .bool => |b| if (b) min_val else null,
        else => null,
    } else null;

    if (excl_min) |em| {
        if (val <= em and isKeywordEnabledInContext("exclusiveMinimum", context)) {
            var buf: [64]u8 = undefined;
            try validation_result.problems.append(arena, .{
                .location = .{ .offset = node.offset, .length = node.length },
                .message = try std.fmt.allocPrint(arena, "Value is below the exclusive minimum of {s}.", .{jsonc.formatJsNumber(&buf, em)}),
            });
        }
    }

    const excl_max: ?f64 = if (excl_max_raw) |em| switch (em) {
        .number => |n| n,
        .bool => |b| if (b) max_val else null,
        else => null,
    } else null;

    if (excl_max) |em| {
        if (val >= em and isKeywordEnabledInContext("exclusiveMaximum", context)) {
            var buf: [64]u8 = undefined;
            try validation_result.problems.append(arena, .{
                .location = .{ .offset = node.offset, .length = node.length },
                .message = try std.fmt.allocPrint(arena, "Value is above the exclusive maximum of {s}.", .{jsonc.formatJsNumber(&buf, em)}),
            });
        }
    }

    const eff_min: ?f64 = if (excl_min_raw != null and excl_min_raw.? == .bool and excl_min_raw.?.bool) null else min_val;
    if (eff_min) |m| {
        if (val < m and isKeywordEnabledInContext("minimum", context)) {
            var buf: [64]u8 = undefined;
            try validation_result.problems.append(arena, .{
                .location = .{ .offset = node.offset, .length = node.length },
                .message = try std.fmt.allocPrint(arena, "Value is below the minimum of {s}.", .{jsonc.formatJsNumber(&buf, m)}),
            });
        }
    }

    const eff_max: ?f64 = if (excl_max_raw != null and excl_max_raw.? == .bool and excl_max_raw.?.bool) null else max_val;
    if (eff_max) |m| {
        if (val > m and isKeywordEnabledInContext("maximum", context)) {
            var buf: [64]u8 = undefined;
            try validation_result.problems.append(arena, .{
                .location = .{ .offset = node.offset, .length = node.length },
                .message = try std.fmt.allocPrint(arena, "Value is above the maximum of {s}.", .{jsonc.formatJsNumber(&buf, m)}),
            });
        }
    }
}

fn validateStringNode(
    arena: Allocator,
    node: *const ASTNode,
    schema: *SchemaObject,
    validation_result: *ValidationResult,
    context: EvaluationContext,
) Allocator.Error!void {
    const val = node.stringValue();

    if (schema.getNumber("minLength")) |min_len| {
        if (@as(f64, @floatFromInt(strings.stringLength(val))) < min_len and isKeywordEnabledInContext("minLength", context)) {
            var buf: [64]u8 = undefined;
            try validation_result.problems.append(arena, .{
                .location = .{ .offset = node.offset, .length = node.length },
                .message = try std.fmt.allocPrint(arena, "String is shorter than the minimum length of {s}.", .{jsonc.formatJsNumber(&buf, min_len)}),
            });
        }
    }

    if (schema.getNumber("maxLength")) |max_len| {
        if (@as(f64, @floatFromInt(strings.stringLength(val))) > max_len and isKeywordEnabledInContext("maxLength", context)) {
            var buf: [64]u8 = undefined;
            try validation_result.problems.append(arena, .{
                .location = .{ .offset = node.offset, .length = node.length },
                .message = try std.fmt.allocPrint(arena, "String is longer than the maximum length of {s}.", .{jsonc.formatJsNumber(&buf, max_len)}),
            });
        }
    }

    if (schema.getString("pattern")) |pattern| {
        if (isKeywordEnabledInContext("pattern", context)) {
            if (strings.extendedRegExp(arena, pattern)) |re| {
                defer re.deinit();
                if (!re.testMatch(val)) {
                    const msg = schema.getString("patternErrorMessage") orelse
                        schema.getString("errorMessage") orelse
                        try std.fmt.allocPrint(arena, "String does not match the pattern of \"{s}\".", .{pattern});
                    try validation_result.problems.append(arena, .{
                        .location = .{ .offset = node.offset, .length = node.length },
                        .message = msg,
                    });
                }
            }
        }
    }

    if (schema.getString("format")) |fmt| {
        if (isKeywordEnabledInContext("format", context) and vocabularies.isFormatAssertionEnabled(context.active_vocabularies, context.explicit_schema_draft)) {
            if (std.mem.eql(u8, fmt, "uri") or std.mem.eql(u8, fmt, "uri-reference")) {
                var err_msg: ?[]const u8 = null;
                if (val.len == 0) {
                    err_msg = "URI expected.";
                } else if (std.mem.eql(u8, fmt, "uri")) {
                    // RFC 3986 scheme check matching `^(([^:/?#]+?):)?...`
                    const colon = std.mem.indexOfScalar(u8, val, ':');
                    const delim = std.mem.indexOfAny(u8, val, "/?#");
                    const has_scheme = colon != null and colon.? > 0 and (delim == null or colon.? < delim.?);
                    if (!has_scheme) {
                        err_msg = "URI with a scheme is expected.";
                    }
                }
                if (err_msg) |em| {
                    const msg = schema.getString("patternErrorMessage") orelse
                        schema.getString("errorMessage") orelse
                        try std.fmt.allocPrint(arena, "String is not a URI: {s}", .{em});
                    try validation_result.problems.append(arena, .{
                        .location = .{ .offset = node.offset, .length = node.length },
                        .message = msg,
                    });
                }
            } else if (getFormatSpec(fmt)) |spec| {
                var valid = false;
                if (val.len > 0) {
                    if (strings.compileJsRegExp(arena, spec.pattern, .{ .ignore_case = spec.ignore_case })) |re| {
                        defer re.deinit();
                        valid = re.testMatch(val);
                    }
                }
                if (!valid) {
                    const msg = schema.getString("patternErrorMessage") orelse
                        schema.getString("errorMessage") orelse
                        spec.error_message;
                    try validation_result.problems.append(arena, .{
                        .location = .{ .offset = node.offset, .length = node.length },
                        .message = msg,
                    });
                }
            }
        }
    }
}

fn validateArrayNode(
    arena: Allocator,
    node: *const ASTNode,
    schema: *SchemaObject,
    validation_result: *ValidationResult,
    matching_schemas: *SchemaCollector,
    context: EvaluationContext,
    schema_stack: *std.ArrayListUnmanaged(*SchemaObject),
    schema_roots: *std.ArrayListUnmanaged(*SchemaObject),
) Allocator.Error!void {
    const items = node.items();
    var prefix_items_schemas: ?[]const SchemaValue = null;
    var additional_item_schema: ?SchemaValue = null;
    const raw_items = schema.get("items");

    if (@backingInt(context.schema_draft) >= @backingInt(SchemaDraft.v2020_12)) {
        prefix_items_schemas = schema.getArray("prefixItems");
        if (raw_items) |ri| {
            if (ri != .array) additional_item_schema = ri;
        }
    } else {
        if (raw_items) |ri| {
            if (ri == .array) {
                prefix_items_schemas = ri.array.items;
                additional_item_schema = schema.get("additionalItems");
            } else {
                additional_item_schema = ri;
            }
        }
    }

    var index: usize = 0;
    if (prefix_items_schemas) |prefix_arr| {
        const max = @min(prefix_arr.len, items.len);
        while (index < max) : (index += 1) {
            if (try asSchema(arena, prefix_arr[index])) |sub_schema| {
                var item_res = ValidationResult.init(arena);
                try validateNode(arena, items[index], sub_schema, &item_res, matching_schemas, context, schema_stack, schema_roots);
                try validation_result.mergePropertyMatch(&item_res);
            }
            const idx_key = try std.fmt.allocPrint(arena, "{d}", .{index});
            try validation_result.processed_properties.put(arena, idx_key, {});
        }
    }

    if (additional_item_schema) |add_schema| {
        if (index < items.len) {
            switch (add_schema) {
                .bool => |b| {
                    if (!b) {
                        try validation_result.problems.append(arena, .{
                            .location = .{ .offset = node.offset, .length = node.length },
                            .message = try std.fmt.allocPrint(arena, "Array has too many items according to schema. Expected {d} or fewer.", .{index}),
                        });
                    }
                    while (index < items.len) : (index += 1) {
                        const idx_key = try std.fmt.allocPrint(arena, "{d}", .{index});
                        try validation_result.processed_properties.put(arena, idx_key, {});
                        validation_result.properties_value_matches += 1;
                    }
                },
                .object => |obj_schema| {
                    while (index < items.len) : (index += 1) {
                        var item_res = ValidationResult.init(arena);
                        try validateNode(arena, items[index], obj_schema, &item_res, matching_schemas, context, schema_stack, schema_roots);
                        try validation_result.mergePropertyMatch(&item_res);
                        const idx_key = try std.fmt.allocPrint(arena, "{d}", .{index});
                        try validation_result.processed_properties.put(arena, idx_key, {});
                    }
                },
                else => {},
            }
        }
    }

    if (try asSchema(arena, schema.get("contains"))) |contains_schema| {
        if (isKeywordEnabledInContext("contains", context)) {
            var contains_count: usize = 0;
            var noop_collector = SchemaCollector{ .arena = arena, .noop = true };
            for (items, 0..) |item, idx| {
                var item_res = ValidationResult.init(arena);
                try validateNode(arena, item, contains_schema, &item_res, &noop_collector, context, schema_stack, schema_roots);
                if (!item_res.hasProblems()) {
                    contains_count += 1;
                    if (@backingInt(context.schema_draft) >= @backingInt(SchemaDraft.v2020_12)) {
                        const idx_key = try std.fmt.allocPrint(arena, "{d}", .{idx});
                        try validation_result.processed_properties.put(arena, idx_key, {});
                    }
                }
            }
            const min_contains = schema.getNumber("minContains");
            if (contains_count == 0 and min_contains == null) {
                try validation_result.problems.append(arena, .{
                    .location = .{ .offset = node.offset, .length = node.length },
                    .message = schema.getString("errorMessage") orelse "Array does not contain required item.",
                });
            }
            if (min_contains) |mc| {
                if (@as(f64, @floatFromInt(contains_count)) < mc and isKeywordEnabledInContext("minContains", context)) {
                    var buf: [64]u8 = undefined;
                    try validation_result.problems.append(arena, .{
                        .location = .{ .offset = node.offset, .length = node.length },
                        .message = schema.getString("errorMessage") orelse try std.fmt.allocPrint(arena, "Array has too few items that match the contains contraint. Expected {s} or more.", .{jsonc.formatJsNumber(&buf, mc)}),
                    });
                }
            }
            if (schema.getNumber("maxContains")) |mxc| {
                if (@as(f64, @floatFromInt(contains_count)) > mxc and isKeywordEnabledInContext("maxContains", context)) {
                    var buf: [64]u8 = undefined;
                    try validation_result.problems.append(arena, .{
                        .location = .{ .offset = node.offset, .length = node.length },
                        .message = schema.getString("errorMessage") orelse try std.fmt.allocPrint(arena, "Array has too many items that match the contains contraint. Expected {s} or less.", .{jsonc.formatJsNumber(&buf, mxc)}),
                    });
                }
            }
        }
    }

    if (schema.get("unevaluatedItems")) |uneval_items| {
        if (isKeywordEnabledInContext("unevaluatedItems", context)) {
            for (items, 0..) |item, idx| {
                const idx_key = try std.fmt.allocPrint(arena, "{d}", .{idx});
                if (!validation_result.processed_properties.contains(idx_key)) {
                    switch (uneval_items) {
                        .bool => |b| {
                            if (!b) {
                                try validation_result.problems.append(arena, .{
                                    .location = .{ .offset = node.offset, .length = node.length },
                                    .message = "Item does not match any validation rule from the array.",
                                });
                            }
                        },
                        .object => |obj_schema| {
                            var item_res = ValidationResult.init(arena);
                            try validateNode(arena, item, obj_schema, &item_res, matching_schemas, context, schema_stack, schema_roots);
                            try validation_result.mergePropertyMatch(&item_res);
                        },
                        else => {},
                    }
                }
                try validation_result.processed_properties.put(arena, idx_key, {});
                validation_result.properties_value_matches += 1;
            }
        }
    }

    if (schema.getNumber("minItems")) |min_items| {
        if (@as(f64, @floatFromInt(items.len)) < min_items and isKeywordEnabledInContext("minItems", context)) {
            var buf: [64]u8 = undefined;
            try validation_result.problems.append(arena, .{
                .location = .{ .offset = node.offset, .length = node.length },
                .message = try std.fmt.allocPrint(arena, "Array has too few items. Expected {s} or more.", .{jsonc.formatJsNumber(&buf, min_items)}),
            });
        }
    }

    if (schema.getNumber("maxItems")) |max_items| {
        if (@as(f64, @floatFromInt(items.len)) > max_items and isKeywordEnabledInContext("maxItems", context)) {
            var buf: [64]u8 = undefined;
            try validation_result.problems.append(arena, .{
                .location = .{ .offset = node.offset, .length = node.length },
                .message = try std.fmt.allocPrint(arena, "Array has too many items. Expected {s} or fewer.", .{jsonc.formatJsNumber(&buf, max_items)}),
            });
        }
    }

    if (schema.getBool("uniqueItems") == true and isKeywordEnabledInContext("uniqueItems", context)) {
        const val = try getNodeValue(arena, node);
        if (val == .array) {
            var has_dups = false;
            const arr = val.array;
            if (arr.len > 1) {
                outer: for (0..arr.len - 1) |i| {
                    for (i + 1..arr.len) |j| {
                        if (arr[i].eql(arr[j])) {
                            has_dups = true;
                            break :outer;
                        }
                    }
                }
            }
            if (has_dups) {
                try validation_result.problems.append(arena, .{
                    .location = .{ .offset = node.offset, .length = node.length },
                    .message = "Array has duplicate items.",
                });
            }
        }
    }
}

fn validateObjectNode(
    arena: Allocator,
    node: *const ASTNode,
    schema: *SchemaObject,
    validation_result: *ValidationResult,
    matching_schemas: *SchemaCollector,
    context: EvaluationContext,
    schema_stack: *std.ArrayListUnmanaged(*SchemaObject),
    schema_roots: *std.ArrayListUnmanaged(*SchemaObject),
) Allocator.Error!void {
    var seen_keys: std.StringArrayHashMapUnmanaged(?*const ASTNode) = .empty;
    var unprocessed: std.StringArrayHashMapUnmanaged(void) = .empty;
    for (node.properties()) |prop| {
        const key = prop.keyNode().stringValue();
        try seen_keys.put(arena, key, prop.valueNode());
        try unprocessed.put(arena, key, {});
    }

    if (schema.getArray("required")) |req| {
        if (isKeywordEnabledInContext("required", context)) {
            for (req) |item| {
                if (item != .string) continue;
                const prop_name = item.string;
                const found = seen_keys.get(prop_name);
                if (found == null or found.? == null) {
                    try validation_result.problems.append(arena, .{
                        .location = .{ .offset = node.offset, .length = node.length },
                        .message = try std.fmt.allocPrint(arena, "Missing property \"{s}\".", .{prop_name}),
                    });
                }
            }
        }
    }

    if (schema.getObject("properties")) |props_schema| {
        if (isKeywordEnabledInContext("properties", context)) {
            var it = props_schema.props.iterator();
            while (it.next()) |entry| {
                const prop_name = entry.key_ptr.*;
                _ = unprocessed.orderedRemove(prop_name);
                try validation_result.processed_properties.put(arena, prop_name, {});
                const child_opt = seen_keys.get(prop_name) orelse continue;
                const child = child_opt orelse continue;
                switch (entry.value_ptr.*) {
                    .bool => |b| {
                        if (!b) {
                            const prop_node = child.parent.?;
                            try validation_result.problems.append(arena, .{
                                .location = .{ .offset = prop_node.keyNode().offset, .length = prop_node.keyNode().length },
                                .message = schema.getString("errorMessage") orelse try std.fmt.allocPrint(arena, "Property {s} is not allowed.", .{prop_name}),
                            });
                        } else {
                            validation_result.properties_matches += 1;
                            validation_result.properties_value_matches += 1;
                        }
                    },
                    .object => |prop_schema| {
                        var prop_res = ValidationResult.init(arena);
                        try validateNode(arena, child, prop_schema, &prop_res, matching_schemas, context, schema_stack, schema_roots);
                        try validation_result.mergePropertyMatch(&prop_res);
                    },
                    else => {},
                }
            }
        }
    }

    if (schema.getObject("patternProperties")) |pat_props| {
        if (isKeywordEnabledInContext("patternProperties", context)) {
            var pat_matches: std.ArrayListUnmanaged([]const u8) = .empty;
            var pat_it = pat_props.props.iterator();
            while (pat_it.next()) |pat_entry| {
                const re = strings.extendedRegExp(arena, pat_entry.key_ptr.*) orelse continue;
                defer re.deinit();
                var key_it = seen_keys.iterator();
                while (key_it.next()) |key_entry| {
                    const prop_name = key_entry.key_ptr.*;
                    if (re.testMatch(prop_name)) {
                        if (unprocessed.contains(prop_name)) {
                            try pat_matches.append(arena, prop_name);
                        }
                        const child = key_entry.value_ptr.* orelse continue;
                        switch (pat_entry.value_ptr.*) {
                            .bool => |b| {
                                if (!b) {
                                    const prop_node = child.parent.?;
                                    try validation_result.problems.append(arena, .{
                                        .location = .{ .offset = prop_node.keyNode().offset, .length = prop_node.keyNode().length },
                                        .message = schema.getString("errorMessage") orelse try std.fmt.allocPrint(arena, "Property {s} is not allowed.", .{prop_name}),
                                    });
                                } else {
                                    validation_result.properties_matches += 1;
                                    validation_result.properties_value_matches += 1;
                                }
                            },
                            .object => |prop_schema| {
                                var prop_res = ValidationResult.init(arena);
                                try validateNode(arena, child, prop_schema, &prop_res, matching_schemas, context, schema_stack, schema_roots);
                                try validation_result.mergePropertyMatch(&prop_res);
                            },
                            else => {},
                        }
                    }
                }
            }
            for (pat_matches.items) |prop_name| {
                _ = unprocessed.orderedRemove(prop_name);
                try validation_result.processed_properties.put(arena, prop_name, {});
            }
        }
    }

    if (schema.get("additionalProperties")) |add_props| {
        if (isKeywordEnabledInContext("additionalProperties", context)) {
            var to_process: std.ArrayListUnmanaged([]const u8) = .empty;
            for (unprocessed.keys()) |k| try to_process.append(arena, k);

            for (to_process.items) |prop_name| {
                _ = unprocessed.orderedRemove(prop_name);
                try validation_result.processed_properties.put(arena, prop_name, {});
                const child_opt = seen_keys.get(prop_name) orelse continue;
                const child = child_opt orelse continue;
                switch (add_props) {
                    .bool => |b| {
                        if (!b) {
                            const prop_node = child.parent.?;
                            try validation_result.problems.append(arena, .{
                                .location = .{ .offset = prop_node.keyNode().offset, .length = prop_node.keyNode().length },
                                .message = schema.getString("errorMessage") orelse try std.fmt.allocPrint(arena, "Property {s} is not allowed.", .{prop_name}),
                            });
                        }
                    },
                    .object => |add_schema| {
                        var prop_res = ValidationResult.init(arena);
                        try validateNode(arena, child, add_schema, &prop_res, matching_schemas, context, schema_stack, schema_roots);
                        try validation_result.mergePropertyMatch(&prop_res);
                    },
                    else => {},
                }
            }
        }
    }

    if (schema.getObject("dependentRequired")) |dep_req| {
        if (isKeywordEnabledInContext("dependentRequired", context)) {
            var it = dep_req.props.iterator();
            while (it.next()) |entry| {
                const found = seen_keys.get(entry.key_ptr.*);
                if (found != null and found.? != null and entry.value_ptr.* == .array) {
                    try validatePropertyDependencies(arena, node, &seen_keys, entry.key_ptr.*, entry.value_ptr.*, validation_result, matching_schemas, context, schema_stack, schema_roots);
                }
            }
        }
    }

    if (schema.getObject("dependentSchemas")) |dep_schemas| {
        if (isKeywordEnabledInContext("dependentSchemas", context)) {
            var it = dep_schemas.props.iterator();
            while (it.next()) |entry| {
                const found = seen_keys.get(entry.key_ptr.*);
                if (found != null and found.? != null) {
                    try validatePropertyDependencies(arena, node, &seen_keys, entry.key_ptr.*, entry.value_ptr.*, validation_result, matching_schemas, context, schema_stack, schema_roots);
                }
            }
        }
    }

    if (schema.get("unevaluatedProperties")) |uneval_props| {
        if (isKeywordEnabledInContext("unevaluatedProperties", context)) {
            var processed: std.ArrayListUnmanaged([]const u8) = .empty;
            for (unprocessed.keys()) |prop_name| {
                if (!validation_result.processed_properties.contains(prop_name)) {
                    try processed.append(arena, prop_name);
                    const child_opt = seen_keys.get(prop_name) orelse continue;
                    const child = child_opt orelse continue;
                    switch (uneval_props) {
                        .bool => |b| {
                            if (!b) {
                                const prop_node = child.parent.?;
                                try validation_result.problems.append(arena, .{
                                    .location = .{ .offset = prop_node.keyNode().offset, .length = prop_node.keyNode().length },
                                    .message = schema.getString("errorMessage") orelse try std.fmt.allocPrint(arena, "Property {s} is not allowed.", .{prop_name}),
                                });
                            }
                        },
                        .object => |uneval_schema| {
                            var prop_res = ValidationResult.init(arena);
                            try validateNode(arena, child, uneval_schema, &prop_res, matching_schemas, context, schema_stack, schema_roots);
                            try validation_result.mergePropertyMatch(&prop_res);
                        },
                        else => {},
                    }
                }
            }
            for (processed.items) |prop_name| {
                _ = unprocessed.orderedRemove(prop_name);
                try validation_result.processed_properties.put(arena, prop_name, {});
            }
        }
    }

    if (schema.getNumber("maxProperties")) |max_props| {
        if (isKeywordEnabledInContext("maxProperties", context) and @as(f64, @floatFromInt(node.properties().len)) > max_props) {
            var buf: [64]u8 = undefined;
            try validation_result.problems.append(arena, .{
                .location = .{ .offset = node.offset, .length = node.length },
                .message = try std.fmt.allocPrint(arena, "Object has more properties than limit of {s}.", .{jsonc.formatJsNumber(&buf, max_props)}),
            });
        }
    }

    if (schema.getNumber("minProperties")) |min_props| {
        if (isKeywordEnabledInContext("minProperties", context) and @as(f64, @floatFromInt(node.properties().len)) < min_props) {
            var buf: [64]u8 = undefined;
            try validation_result.problems.append(arena, .{
                .location = .{ .offset = node.offset, .length = node.length },
                .message = try std.fmt.allocPrint(arena, "Object has fewer properties than the required number of {s}", .{jsonc.formatJsNumber(&buf, min_props)}),
            });
        }
    }

    if (schema.getObject("dependencies")) |deps| {
        if (isKeywordEnabledInContext("dependencies", context)) {
            var it = deps.props.iterator();
            while (it.next()) |entry| {
                const found = seen_keys.get(entry.key_ptr.*);
                if (found != null and found.? != null) {
                    try validatePropertyDependencies(arena, node, &seen_keys, entry.key_ptr.*, entry.value_ptr.*, validation_result, matching_schemas, context, schema_stack, schema_roots);
                }
            }
        }
    }

    if (try asSchema(arena, schema.get("propertyNames"))) |prop_names_schema| {
        if (isKeywordEnabledInContext("propertyNames", context)) {
            for (node.properties()) |prop| {
                try validateNode(arena, prop.keyNode(), prop_names_schema, validation_result, matching_schemas, context, schema_stack, schema_roots);
            }
        }
    }
}

fn validatePropertyDependencies(
    arena: Allocator,
    node: *const ASTNode,
    seen_keys: *const std.StringArrayHashMapUnmanaged(?*const ASTNode),
    key: []const u8,
    property_dep: SchemaValue,
    validation_result: *ValidationResult,
    matching_schemas: *SchemaCollector,
    context: EvaluationContext,
    schema_stack: *std.ArrayListUnmanaged(*SchemaObject),
    schema_roots: *std.ArrayListUnmanaged(*SchemaObject),
) Allocator.Error!void {
    if (property_dep == .array) {
        for (property_dep.array.items) |req_item| {
            if (req_item != .string) continue;
            const req_prop = req_item.string;
            const found = seen_keys.get(req_prop);
            if (found == null or found.? == null) {
                try validation_result.problems.append(arena, .{
                    .location = .{ .offset = node.offset, .length = node.length },
                    .message = try std.fmt.allocPrint(arena, "Object is missing property {s} required by property {s}.", .{ req_prop, key }),
                });
            } else {
                validation_result.properties_value_matches += 1;
            }
        }
    } else if (try asSchema(arena, property_dep)) |prop_schema| {
        var prop_res = ValidationResult.init(arena);
        try validateNode(arena, node, prop_schema, &prop_res, matching_schemas, context, schema_stack, schema_roots);
        try validation_result.mergePropertyMatch(&prop_res);
        try validation_result.mergeProcessedProperties(&prop_res);
    }
}

pub fn parse(allocator: Allocator, text_document: *TextDocument, config: JSONDocumentConfig) Allocator.Error!JSONDocument {
    var doc = JSONDocument{
        .arena = std.heap.ArenaAllocator.init(allocator),
    };
    errdefer doc.deinit();
    const a = doc.arena.allocator();

    const text = text_document.getText();
    var sc = jsonc.createScanner(a, text, false);
    defer sc.deinit();

    var problems: std.ArrayListUnmanaged(Diagnostic) = .empty;
    var comment_ranges: std.ArrayListUnmanaged(Range) = .empty;

    const ParserState = struct {
        arena: Allocator,
        text_document: *TextDocument,
        text: []const u8,
        sc: *jsonc.JSONScanner,
        problems: *std.ArrayListUnmanaged(Diagnostic),
        comment_ranges: *std.ArrayListUnmanaged(Range),
        collect_comments: bool,
        last_problem_offset: ?usize = null,

        fn scanNext(self: *@This()) Allocator.Error!jsonc.SyntaxKind {
            while (true) {
                const token = self.sc.scan();
                _ = try self.checkScanError();
                switch (token) {
                    .LineCommentTrivia, .BlockCommentTrivia => {
                        if (self.collect_comments) {
                            try self.comment_ranges.append(self.arena, Range.create(
                                self.text_document.positionAt(self.sc.getTokenOffset()),
                                self.text_document.positionAt(self.sc.getTokenOffset() + self.sc.getTokenLength()),
                            ));
                        }
                    },
                    .Trivia, .LineBreakTrivia => {},
                    else => return token,
                }
            }
        }

        fn errorAtRange(self: *@This(), message: []const u8, code: ErrorCode, start_offset: usize, end_offset: usize, severity: DiagnosticSeverity) Allocator.Error!void {
            if (self.problems.items.len == 0 or self.last_problem_offset == null or start_offset != self.last_problem_offset.?) {
                const range = Range.create(
                    self.text_document.positionAt(start_offset),
                    self.text_document.positionAt(end_offset),
                );
                try self.problems.append(self.arena, .{
                    .range = range,
                    .message = try self.arena.dupe(u8, message),
                    .severity = severity,
                    .code = @backingInt(code),
                    .source = try self.arena.dupe(u8, self.text_document.language_id),
                });
                self.last_problem_offset = start_offset;
            }
        }

        fn reportError(
            self: *@This(),
            message: []const u8,
            code: ErrorCode,
            node_opt: ?*ASTNode,
            skip_until_after: []const jsonc.SyntaxKind,
            skip_until: []const jsonc.SyntaxKind,
        ) Allocator.Error!?*ASTNode {
            var start = self.sc.getTokenOffset();
            var end = start + self.sc.getTokenLength();
            if (start == end and start > 0) {
                start -= 1;
                while (start > 0 and isAsciiWs(self.text[start])) {
                    start -= 1;
                }
                end = start + 1;
            }
            try self.errorAtRange(message, code, start, end, .Error);
            if (node_opt) |node| {
                _ = try self.finalize(node, false);
            }
            if (skip_until_after.len + skip_until.len > 0) {
                var token = self.sc.getToken();
                while (token != .EOF) {
                    if (std.mem.indexOfScalar(jsonc.SyntaxKind, skip_until_after, token) != null) {
                        _ = try self.scanNext();
                        break;
                    } else if (std.mem.indexOfScalar(jsonc.SyntaxKind, skip_until, token) != null) {
                        break;
                    }
                    token = try self.scanNext();
                }
            }
            return node_opt;
        }

        fn checkScanError(self: *@This()) Allocator.Error!bool {
            switch (self.sc.getTokenError()) {
                .InvalidUnicode => {
                    _ = try self.reportError("Invalid unicode sequence in string.", .InvalidUnicode, null, &.{}, &.{});
                    return true;
                },
                .InvalidEscapeCharacter => {
                    _ = try self.reportError("Invalid escape character in string.", .InvalidEscapeCharacter, null, &.{}, &.{});
                    return true;
                },
                .UnexpectedEndOfNumber => {
                    _ = try self.reportError("Unexpected end of number.", .UnexpectedEndOfNumber, null, &.{}, &.{});
                    return true;
                },
                .UnexpectedEndOfComment => {
                    _ = try self.reportError("Unexpected end of comment.", .UnexpectedEndOfComment, null, &.{}, &.{});
                    return true;
                },
                .UnexpectedEndOfString => {
                    _ = try self.reportError("Unexpected end of string.", .UnexpectedEndOfString, null, &.{}, &.{});
                    return true;
                },
                .InvalidCharacter => {
                    _ = try self.reportError("Invalid characters in string. Control characters must be escaped.", .InvalidCharacter, null, &.{}, &.{});
                    return true;
                },
                .None => return false,
            }
        }

        fn finalize(self: *@This(), node: *ASTNode, scan_next: bool) Allocator.Error!*ASTNode {
            node.length = self.sc.getTokenOffset() + self.sc.getTokenLength() - node.offset;
            if (scan_next) _ = try self.scanNext();
            return node;
        }

        fn parseArray(self: *@This(), parent: ?*ASTNode) Allocator.Error!?*ASTNode {
            if (self.sc.getToken() != .OpenBracketToken) return null;
            const node = try self.arena.create(ASTNode);
            node.* = .{
                .type = .array,
                .parent = parent,
                .offset = self.sc.getTokenOffset(),
                .data = .{ .array = .{} },
            };
            _ = try self.scanNext();

            var items_list: std.ArrayListUnmanaged(*ASTNode) = .empty;
            var needs_comma = false;
            while (self.sc.getToken() != .CloseBracketToken and self.sc.getToken() != .EOF) {
                if (self.sc.getToken() == .CommaToken) {
                    if (!needs_comma) {
                        _ = try self.reportError("Value expected", .ValueExpected, null, &.{}, &.{});
                    }
                    const comma_offset = self.sc.getTokenOffset();
                    _ = try self.scanNext();
                    if (self.sc.getToken() == .CloseBracketToken) {
                        if (needs_comma) {
                            try self.errorAtRange("Trailing comma", .TrailingComma, comma_offset, comma_offset + 1, .Error);
                        }
                        continue;
                    }
                } else if (needs_comma) {
                    _ = try self.reportError("Expected comma", .CommaExpected, null, &.{}, &.{});
                }
                const item = try self.parseValue(node);
                if (item) |it| {
                    try items_list.append(self.arena, it);
                } else {
                    _ = try self.reportError("Value expected", .ValueExpected, null, &.{}, &.{ .CloseBracketToken, .CommaToken });
                }
                needs_comma = true;
            }
            node.data.array.items = try items_list.toOwnedSlice(self.arena);
            if (self.sc.getToken() != .CloseBracketToken) {
                return try self.reportError("Expected comma or closing bracket", .CommaOrCloseBacketExpected, node, &.{}, &.{});
            }
            return try self.finalize(node, true);
        }

        const SeenEntry = union(enum) {
            first: *ASTNode,
            duplicate_reported,
        };

        fn parseProperty(self: *@This(), parent: *ASTNode, keys_seen: *std.StringHashMapUnmanaged(SeenEntry)) Allocator.Error!?*ASTNode {
            const node = try self.arena.create(ASTNode);
            node.* = .{
                .type = .property,
                .parent = parent,
                .offset = self.sc.getTokenOffset(),
                .data = .{ .property = .{ .key_node = undefined } },
            };

            var key = try self.parseString(node);
            if (key == null) {
                if (self.sc.getToken() == .Unknown) {
                    _ = try self.reportError("Property keys must be doublequoted", .PropertyKeysMustBeDoublequoted, null, &.{}, &.{});
                    const key_node = try self.arena.create(ASTNode);
                    key_node.* = .{
                        .type = .string,
                        .parent = node,
                        .offset = self.sc.getTokenOffset(),
                        .length = self.sc.getTokenLength(),
                        .data = .{ .string = .{ .value = try self.arena.dupe(u8, self.sc.getTokenValue()) } },
                    };
                    key = key_node;
                    _ = try self.scanNext();
                } else {
                    return null;
                }
            }
            const key_node = key.?;
            node.data.property.key_node = key_node;

            if (!std.mem.eql(u8, key_node.stringValue(), "//")) {
                if (keys_seen.get(key_node.stringValue())) |seen| {
                    try self.errorAtRange("Duplicate object key", .DuplicateKey, key_node.offset, key_node.offset + key_node.length, .Warning);
                    switch (seen) {
                        .first => |first_prop| {
                            const fk = first_prop.keyNode();
                            try self.errorAtRange("Duplicate object key", .DuplicateKey, fk.offset, fk.offset + fk.length, .Warning);
                        },
                        .duplicate_reported => {},
                    }
                    try keys_seen.put(self.arena, key_node.stringValue(), .duplicate_reported);
                } else {
                    try keys_seen.put(self.arena, key_node.stringValue(), .{ .first = node });
                }
            }

            if (self.sc.getToken() == .ColonToken) {
                node.data.property.colon_offset = self.sc.getTokenOffset();
                _ = try self.scanNext();
            } else {
                _ = try self.reportError("Colon expected", .ColonExpected, null, &.{}, &.{});
                if (self.sc.getToken() == .StringLiteral and
                    self.text_document.positionAt(key_node.offset + key_node.length).line < self.text_document.positionAt(self.sc.getTokenOffset()).line)
                {
                    node.length = key_node.length;
                    return node;
                }
            }

            const value = try self.parseValue(node);
            if (value == null) {
                return try self.reportError("Value expected", .ValueExpected, node, &.{}, &.{ .CloseBraceToken, .CommaToken });
            }
            node.data.property.value_node = value.?;
            node.length = value.?.offset + value.?.length - node.offset;
            return node;
        }

        fn parseObject(self: *@This(), parent: ?*ASTNode) Allocator.Error!?*ASTNode {
            if (self.sc.getToken() != .OpenBraceToken) return null;
            const node = try self.arena.create(ASTNode);
            node.* = .{
                .type = .object,
                .parent = parent,
                .offset = self.sc.getTokenOffset(),
                .data = .{ .object = .{} },
            };
            var keys_seen: std.StringHashMapUnmanaged(SeenEntry) = .empty;
            var props_list: std.ArrayListUnmanaged(*ASTNode) = .empty;
            _ = try self.scanNext();

            var needs_comma = false;
            while (self.sc.getToken() != .CloseBraceToken and self.sc.getToken() != .EOF) {
                if (self.sc.getToken() == .CommaToken) {
                    if (!needs_comma) {
                        _ = try self.reportError("Property expected", .PropertyExpected, null, &.{}, &.{});
                    }
                    const comma_offset = self.sc.getTokenOffset();
                    _ = try self.scanNext();
                    if (self.sc.getToken() == .CloseBraceToken) {
                        if (needs_comma) {
                            try self.errorAtRange("Trailing comma", .TrailingComma, comma_offset, comma_offset + 1, .Error);
                        }
                        continue;
                    }
                } else if (needs_comma) {
                    _ = try self.reportError("Expected comma", .CommaExpected, null, &.{}, &.{});
                }
                const prop = try self.parseProperty(node, &keys_seen);
                if (prop) |p| {
                    try props_list.append(self.arena, p);
                } else {
                    _ = try self.reportError("Property expected", .PropertyExpected, null, &.{}, &.{ .CloseBraceToken, .CommaToken });
                }
                needs_comma = true;
            }
            node.data.object.properties = try props_list.toOwnedSlice(self.arena);
            if (self.sc.getToken() != .CloseBraceToken) {
                return try self.reportError("Expected comma or closing brace", .CommaOrCloseBraceExpected, node, &.{}, &.{});
            }
            return try self.finalize(node, true);
        }

        fn parseString(self: *@This(), parent: ?*ASTNode) Allocator.Error!?*ASTNode {
            if (self.sc.getToken() != .StringLiteral) return null;
            const node = try self.arena.create(ASTNode);
            node.* = .{
                .type = .string,
                .parent = parent,
                .offset = self.sc.getTokenOffset(),
                .data = .{ .string = .{ .value = try self.arena.dupe(u8, self.sc.getTokenValue()) } },
            };
            return try self.finalize(node, true);
        }

        fn parseNumber(self: *@This(), parent: ?*ASTNode) Allocator.Error!?*ASTNode {
            if (self.sc.getToken() != .NumericLiteral) return null;
            const node = try self.arena.create(ASTNode);
            node.* = .{
                .type = .number,
                .parent = parent,
                .offset = self.sc.getTokenOffset(),
                .data = .{ .number = .{ .value = std.math.nan(f64), .is_integer = true } },
            };
            if (self.sc.getTokenError() == .None) {
                const token_val = self.sc.getTokenValue();
                const parsed = std.fmt.parseFloat(f64, token_val) catch {
                    return try self.reportError("Invalid number format.", .Undefined, node, &.{}, &.{});
                };
                if (std.math.isNan(parsed)) {
                    return try self.reportError("Invalid number format.", .Undefined, node, &.{}, &.{});
                }
                node.data.number.value = parsed;
                // Preserve JS/JSON Schema integer semantics: `1.0` satisfies `type: integer`,
                // while `1e-1` does not.
                node.data.number.is_integer = !std.math.isInf(parsed) and @trunc(parsed) == parsed;
            }
            return try self.finalize(node, true);
        }

        fn parseLiteral(self: *@This(), parent: ?*ASTNode) Allocator.Error!?*ASTNode {
            const node = switch (self.sc.getToken()) {
                .NullKeyword => blk: {
                    const n = try self.arena.create(ASTNode);
                    n.* = .{ .type = .null, .parent = parent, .offset = self.sc.getTokenOffset(), .data = .{ .null = {} } };
                    break :blk n;
                },
                .TrueKeyword => blk: {
                    const n = try self.arena.create(ASTNode);
                    n.* = .{ .type = .boolean, .parent = parent, .offset = self.sc.getTokenOffset(), .data = .{ .boolean = .{ .value = true } } };
                    break :blk n;
                },
                .FalseKeyword => blk: {
                    const n = try self.arena.create(ASTNode);
                    n.* = .{ .type = .boolean, .parent = parent, .offset = self.sc.getTokenOffset(), .data = .{ .boolean = .{ .value = false } } };
                    break :blk n;
                },
                else => return null,
            };
            return try self.finalize(node, true);
        }

        fn parseValue(self: *@This(), parent: ?*ASTNode) Allocator.Error!?*ASTNode {
            if (try self.parseArray(parent)) |n| return n;
            if (try self.parseObject(parent)) |n| return n;
            if (try self.parseString(parent)) |n| return n;
            if (try self.parseNumber(parent)) |n| return n;
            return try self.parseLiteral(parent);
        }
    };

    var p = ParserState{
        .arena = a,
        .text_document = text_document,
        .text = text,
        .sc = &sc,
        .problems = &problems,
        .comment_ranges = &comment_ranges,
        .collect_comments = config.collect_comments,
    };

    const token = try p.scanNext();
    if (token != .EOF) {
        doc.root = try p.parseValue(null);
        if (doc.root == null) {
            _ = try p.reportError("Expected a JSON object, array or literal.", .Undefined, null, &.{}, &.{});
        } else if (sc.getToken() != .EOF) {
            _ = try p.reportError("End of file expected.", .Undefined, null, &.{}, &.{});
        }
    }
    doc.syntax_errors = try problems.toOwnedSlice(a);
    doc.comments = try comment_ranges.toOwnedSlice(a);
    return doc;
}

fn isAsciiWs(ch: u8) bool {
    return ch == ' ' or ch == '\t' or ch == '\r' or ch == '\n';
}
