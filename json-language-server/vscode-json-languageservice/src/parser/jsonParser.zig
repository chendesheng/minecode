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
    regex_cache: ?*strings.RegexCache = null,
    track_unevaluated_props: bool = false,

    fn forChild(self: EvaluationContext) EvaluationContext {
        var c = self;
        c.track_unevaluated_props = false;
        return c;
    }
};

/// Single-pass keyword view over a `SchemaObject`'s flat key/value slices.
/// Most schema objects have 1–5 properties; scanning the flat arrays once
/// avoids 15–25 hash-table lookups per validated AST node.
const SchemaKeywords = struct {
    recursive_ref: ?[]const u8 = null,
    type_val: ?SchemaValue = null,
    all_of: ?[]const SchemaValue = null,
    not_val: ?SchemaValue = null,
    any_of: ?[]const SchemaValue = null,
    one_of: ?[]const SchemaValue = null,
    if_val: ?SchemaValue = null,
    then_val: ?SchemaValue = null,
    else_val: ?SchemaValue = null,
    enum_arr: ?[]const SchemaValue = null,
    const_val: ?SchemaValue = null,
    deprecation_message: ?[]const u8 = null,
    deprecated: bool = false,
    error_message: ?[]const u8 = null,
    pattern_error_message: ?[]const u8 = null,
    // String keywords
    min_length: ?f64 = null,
    max_length: ?f64 = null,
    pattern: ?[]const u8 = null,
    format: ?[]const u8 = null,
    // Number keywords
    multiple_of: ?f64 = null,
    minimum: ?f64 = null,
    maximum: ?f64 = null,
    exclusive_minimum: ?SchemaValue = null,
    exclusive_maximum: ?SchemaValue = null,
    // Array keywords
    items: ?SchemaValue = null,
    prefix_items: ?[]const SchemaValue = null,
    additional_items: ?SchemaValue = null,
    contains: ?SchemaValue = null,
    min_contains: ?f64 = null,
    max_contains: ?f64 = null,
    unevaluated_items: ?SchemaValue = null,
    min_items: ?f64 = null,
    max_items: ?f64 = null,
    unique_items: bool = false,
    // Object keywords
    required: ?[]const SchemaValue = null,
    properties: ?*SchemaObject = null,
    pattern_properties: ?*SchemaObject = null,
    additional_properties: ?SchemaValue = null,
    dependent_required: ?*SchemaObject = null,
    dependent_schemas: ?*SchemaObject = null,
    unevaluated_properties: ?SchemaValue = null,
    max_properties: ?f64 = null,
    min_properties: ?f64 = null,
    dependencies: ?*SchemaObject = null,
    property_names: ?SchemaValue = null,

    fn extract(schema: *const SchemaObject) SchemaKeywords {
        var kw = SchemaKeywords{};
        const keys = schema.props.keys();
        const vals = schema.props.values();
        for (keys, vals) |k, v| {
            if (k.len == 0) continue;
            switch (k[0]) {
                '$' => {
                    if (std.mem.eql(u8, k, "$recursiveRef") and v == .string) kw.recursive_ref = v.string;
                },
                'a' => {
                    if (std.mem.eql(u8, k, "allOf") and v == .array) {
                        kw.all_of = v.array.items;
                    } else if (std.mem.eql(u8, k, "anyOf") and v == .array) {
                        kw.any_of = v.array.items;
                    } else if (std.mem.eql(u8, k, "additionalProperties")) {
                        kw.additional_properties = v;
                    } else if (std.mem.eql(u8, k, "additionalItems")) {
                        kw.additional_items = v;
                    }
                },
                'c' => {
                    if (std.mem.eql(u8, k, "const")) {
                        kw.const_val = v;
                    } else if (std.mem.eql(u8, k, "contains")) {
                        kw.contains = v;
                    }
                },
                'd' => {
                    if (std.mem.eql(u8, k, "deprecationMessage") and v == .string) {
                        kw.deprecation_message = v.string;
                    } else if (std.mem.eql(u8, k, "deprecated") and v == .bool) {
                        kw.deprecated = v.bool;
                    } else if (std.mem.eql(u8, k, "dependentRequired") and v == .object) {
                        kw.dependent_required = v.object;
                    } else if (std.mem.eql(u8, k, "dependentSchemas") and v == .object) {
                        kw.dependent_schemas = v.object;
                    } else if (std.mem.eql(u8, k, "dependencies") and v == .object) {
                        kw.dependencies = v.object;
                    }
                },
                'e' => {
                    if (std.mem.eql(u8, k, "enum") and v == .array) {
                        kw.enum_arr = v.array.items;
                    } else if (std.mem.eql(u8, k, "else")) {
                        kw.else_val = v;
                    } else if (std.mem.eql(u8, k, "errorMessage") and v == .string) {
                        kw.error_message = v.string;
                    } else if (std.mem.eql(u8, k, "exclusiveMinimum")) {
                        kw.exclusive_minimum = v;
                    } else if (std.mem.eql(u8, k, "exclusiveMaximum")) {
                        kw.exclusive_maximum = v;
                    }
                },
                'f' => {
                    if (std.mem.eql(u8, k, "format") and v == .string) kw.format = v.string;
                },
                'i' => {
                    if (std.mem.eql(u8, k, "items")) {
                        kw.items = v;
                    } else if (std.mem.eql(u8, k, "if")) {
                        kw.if_val = v;
                    }
                },
                'm' => {
                    if (v == .number) {
                        if (std.mem.eql(u8, k, "minimum")) {
                            kw.minimum = v.number;
                        } else if (std.mem.eql(u8, k, "maximum")) {
                            kw.maximum = v.number;
                        } else if (std.mem.eql(u8, k, "multipleOf")) {
                            kw.multiple_of = v.number;
                        } else if (std.mem.eql(u8, k, "minLength")) {
                            kw.min_length = v.number;
                        } else if (std.mem.eql(u8, k, "maxLength")) {
                            kw.max_length = v.number;
                        } else if (std.mem.eql(u8, k, "minItems")) {
                            kw.min_items = v.number;
                        } else if (std.mem.eql(u8, k, "maxItems")) {
                            kw.max_items = v.number;
                        } else if (std.mem.eql(u8, k, "minContains")) {
                            kw.min_contains = v.number;
                        } else if (std.mem.eql(u8, k, "maxContains")) {
                            kw.max_contains = v.number;
                        } else if (std.mem.eql(u8, k, "minProperties")) {
                            kw.min_properties = v.number;
                        } else if (std.mem.eql(u8, k, "maxProperties")) {
                            kw.max_properties = v.number;
                        }
                    }
                },
                'n' => {
                    if (std.mem.eql(u8, k, "not")) kw.not_val = v;
                },
                'o' => {
                    if (std.mem.eql(u8, k, "oneOf") and v == .array) kw.one_of = v.array.items;
                },
                'p' => {
                    if (std.mem.eql(u8, k, "properties") and v == .object) {
                        kw.properties = v.object;
                    } else if (std.mem.eql(u8, k, "pattern") and v == .string) {
                        kw.pattern = v.string;
                    } else if (std.mem.eql(u8, k, "patternProperties") and v == .object) {
                        kw.pattern_properties = v.object;
                    } else if (std.mem.eql(u8, k, "prefixItems") and v == .array) {
                        kw.prefix_items = v.array.items;
                    } else if (std.mem.eql(u8, k, "propertyNames")) {
                        kw.property_names = v;
                    } else if (std.mem.eql(u8, k, "patternErrorMessage") and v == .string) {
                        kw.pattern_error_message = v.string;
                    }
                },
                'r' => {
                    if (std.mem.eql(u8, k, "required") and v == .array) kw.required = v.array.items;
                },
                't' => {
                    if (std.mem.eql(u8, k, "type")) {
                        kw.type_val = v;
                    } else if (std.mem.eql(u8, k, "then")) {
                        kw.then_val = v;
                    }
                },
                'u' => {
                    if (std.mem.eql(u8, k, "unevaluatedProperties")) {
                        kw.unevaluated_properties = v;
                    } else if (std.mem.eql(u8, k, "unevaluatedItems")) {
                        kw.unevaluated_items = v;
                    } else if (std.mem.eql(u8, k, "uniqueItems") and v == .bool) {
                        kw.unique_items = v.bool;
                    }
                },
                else => {},
            }
        }
        return kw;
    }
};

pub fn schemaValueEqlAstNode(sv: SchemaValue, node: *const ASTNode) bool {
    return switch (sv) {
        .null => node.type == .null,
        .bool => |b| node.type == .boolean and node.boolValue() == b,
        .number => |n| node.type == .number and node.numberValue() == n,
        .string => |s| node.type == .string and std.mem.eql(u8, s, node.stringValue()),
        .array => |arr| blk: {
            if (node.type != .array) break :blk false;
            const items = node.items();
            if (arr.items.len != items.len) break :blk false;
            for (arr.items, items) |x, y| {
                if (!schemaValueEqlAstNode(x, y)) break :blk false;
            }
            break :blk true;
        },
        .object => |obj| blk: {
            if (node.type != .object) break :blk false;
            const props = node.properties();
            // Deduplicate node keys (last wins, matching JS/getNodeValue semantics) when checking equality.
            // Fast path: most schema const/enum objects have distinct keys.
            var unique_count: usize = 0;
            for (props, 0..) |p, idx| {
                if (p.valueNode() == null) continue;
                const k = p.keyNode().stringValue();
                // Check if superseded by a later property with the same key.
                var later = false;
                for (props[idx + 1 ..]) |q| {
                    if (q.valueNode() != null and std.mem.eql(u8, q.keyNode().stringValue(), k)) {
                        later = true;
                        break;
                    }
                }
                if (later) continue;
                unique_count += 1;
                const sv_val = obj.props.get(k) orelse break :blk false;
                if (!schemaValueEqlAstNode(sv_val, p.valueNode().?)) break :blk false;
            }
            break :blk unique_count == obj.props.count();
        },
    };
}

fn astNodeEql(a: *const ASTNode, b: *const ASTNode) bool {
    if (a.type != b.type) return false;
    return switch (a.type) {
        .null => true,
        .boolean => a.boolValue() == b.boolValue(),
        .number => a.numberValue() == b.numberValue(),
        .string => std.mem.eql(u8, a.stringValue(), b.stringValue()),
        .array => blk: {
            const ai = a.items();
            const bi = b.items();
            if (ai.len != bi.len) break :blk false;
            for (ai, bi) |x, y| {
                if (!astNodeEql(x, y)) break :blk false;
            }
            break :blk true;
        },
        .object => blk: {
            const ap = a.properties();
            const bp = b.properties();
            // Count unique valid keys in a and verify each matches b's last value for that key.
            var a_unique: usize = 0;
            for (ap, 0..) |p, idx| {
                const av = p.valueNode() orelse continue;
                const k = p.keyNode().stringValue();
                var later = false;
                for (ap[idx + 1 ..]) |q| {
                    if (q.valueNode() != null and std.mem.eql(u8, q.keyNode().stringValue(), k)) {
                        later = true;
                        break;
                    }
                }
                if (later) continue;
                a_unique += 1;
                var bv: ?*const ASTNode = null;
                var j = bp.len;
                while (j > 0) {
                    j -= 1;
                    if (bp[j].valueNode()) |v| {
                        if (std.mem.eql(u8, bp[j].keyNode().stringValue(), k)) {
                            bv = v;
                            break;
                        }
                    }
                }
                if (bv == null or !astNodeEql(av, bv.?)) break :blk false;
            }
            var b_unique: usize = 0;
            for (bp, 0..) |p, idx| {
                if (p.valueNode() == null) continue;
                const k = p.keyNode().stringValue();
                var later = false;
                for (bp[idx + 1 ..]) |q| {
                    if (q.valueNode() != null and std.mem.eql(u8, q.keyNode().stringValue(), k)) {
                        later = true;
                        break;
                    }
                }
                if (!later) b_unique += 1;
            }
            break :blk a_unique == b_unique;
        },
        .property => true,
    };
}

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
    evaluated_array_prefix: usize = 0,
    processed_indices: std.AutoHashMapUnmanaged(usize, void) = .empty,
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
        if (other.problems.items.len > 0) {
            try self.problems.appendSlice(self.arena, other.problems.items);
        }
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
        if (prop_result.problems.items.len > 0) {
            try self.problems.appendSlice(self.arena, prop_result.problems.items);
        }
        self.properties_matches += 1;
        if (prop_result.enum_value_match or (!prop_result.hasProblems() and prop_result.properties_matches > 0)) {
            self.properties_value_matches += 1;
        }
        if (prop_result.enum_value_match and prop_result.enum_values != null and prop_result.enum_values.?.items.len == 1) {
            self.primary_value_matches += 1;
        }
    }

    pub fn mergeProcessedProperties(self: *ValidationResult, other: *const ValidationResult) Allocator.Error!void {
        if (other.evaluated_array_prefix > self.evaluated_array_prefix) {
            self.evaluated_array_prefix = other.evaluated_array_prefix;
        }
        if (other.processed_indices.count() > 0) {
            var idx_it = other.processed_indices.keyIterator();
            while (idx_it.next()) |idx| {
                if (idx.* >= self.evaluated_array_prefix) {
                    try self.processed_indices.put(self.arena, idx.*, {});
                }
            }
        }
        if (other.processed_properties.count() > 0) {
            var it = other.processed_properties.keyIterator();
            while (it.next()) |key| {
                try self.processed_properties.put(self.arena, key.*, {});
            }
        }
    }

    pub fn isIndexProcessed(self: *const ValidationResult, idx: usize) bool {
        return idx < self.evaluated_array_prefix or self.processed_indices.contains(idx);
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
        var local_cache = strings.RegexCache.init(allocator);
        defer local_cache.deinit();
        return self.validateWithCache(allocator, text_document, schema_opt, severity, schema_draft, active_vocabularies, &local_cache);
    }

    pub fn validateWithCache(
        self: *const JSONDocument,
        allocator: Allocator,
        text_document: *TextDocument,
        schema_opt: ?*SchemaObject,
        severity: DiagnosticSeverity,
        schema_draft: ?SchemaDraft,
        active_vocabularies: ?*const Vocabularies,
        regex_cache: ?*strings.RegexCache,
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
            .regex_cache = regex_cache,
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
        var local_cache = strings.RegexCache.init(allocator);
        defer local_cache.deinit();
        return self.getMatchingSchemasWithCache(allocator, schema_opt, focus_offset, exclude, active_vocabularies, &local_cache);
    }

    pub fn getMatchingSchemasWithCache(
        self: *const JSONDocument,
        allocator: Allocator,
        schema_opt: ?*SchemaObject,
        focus_offset: ?usize,
        exclude: ?*const ASTNode,
        active_vocabularies: ?*const Vocabularies,
        regex_cache: ?*strings.RegexCache,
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
            .regex_cache = regex_cache,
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

    const kw = SchemaKeywords.extract(schema);
    var eff_ctx = context;
    if (kw.unevaluated_properties != null) eff_ctx.track_unevaluated_props = true;

    if (kw.recursive_ref != null) {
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
                try validateNode(arena, node, ts, validation_result, matching_schemas, eff_ctx, schema_stack, schema_roots);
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
                try validateNode(arena, node, target_schema, validation_result, matching_schemas, eff_ctx, schema_stack, schema_roots);
            }
        }
    }

    try validateGenericNode(arena, node, &kw, validation_result, matching_schemas, eff_ctx, schema_stack, schema_roots);

    switch (node.type) {
        .object => try validateObjectNode(arena, node, &kw, validation_result, matching_schemas, eff_ctx, schema_stack, schema_roots),
        .array => try validateArrayNode(arena, node, &kw, validation_result, matching_schemas, eff_ctx, schema_stack, schema_roots),
        .string => try validateStringNode(arena, node, &kw, validation_result, eff_ctx),
        .number => try validateNumberNode(arena, node, &kw, validation_result, eff_ctx),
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
    kw: *const SchemaKeywords,
    validation_result: *ValidationResult,
    matching_schemas: *SchemaCollector,
    context: EvaluationContext,
    schema_stack: *std.ArrayListUnmanaged(*SchemaObject),
    schema_roots: *std.ArrayListUnmanaged(*SchemaObject),
) Allocator.Error!void {
    if (kw.type_val) |type_val| {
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
                        const msg = if (kw.error_message) |em|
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
                        const msg = kw.error_message orelse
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

    if (kw.all_of) |all_of| {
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

    if (try asSchema(arena, kw.not_val)) |not_schema| {
        if (isKeywordEnabledInContext("not", context)) {
            var sub_res = ValidationResult.init(arena);
            var sub_match = matching_schemas.newSub();
            try validateNode(arena, node, not_schema, &sub_res, &sub_match, context, schema_stack, schema_roots);
            if (!sub_res.hasProblems()) {
                try validation_result.problems.append(arena, .{
                    .location = .{ .offset = node.offset, .length = node.length },
                    .message = kw.error_message orelse "Matches a schema that is not allowed.",
                });
            }
            for (sub_match.schemas.items) |*ms| {
                ms.inverted = !ms.inverted;
                try matching_schemas.add(ms.*);
            }
        }
    }

    if (kw.any_of) |any_of| {
        if (isKeywordEnabledInContext("anyOf", context)) {
            try testAlternatives(arena, node, any_of, false, validation_result, matching_schemas, context, schema_stack, schema_roots);
        }
    }
    if (kw.one_of) |one_of| {
        if (isKeywordEnabledInContext("oneOf", context)) {
            try testAlternatives(arena, node, one_of, true, validation_result, matching_schemas, context, schema_stack, schema_roots);
        }
    }

    if (try asSchema(arena, kw.if_val)) |if_schema| {
        if (isKeywordEnabledInContext("if", context)) {
            var sub_res = ValidationResult.init(arena);
            var sub_match = matching_schemas.newSub();
            try validateNode(arena, node, if_schema, &sub_res, &sub_match, context, schema_stack, schema_roots);
            try matching_schemas.merge(&sub_match);
            if (!sub_res.hasProblems()) {
                try validation_result.mergeProcessedProperties(&sub_res);
                if (try asSchema(arena, kw.then_val)) |then_schema| {
                    var branch_res = ValidationResult.init(arena);
                    var branch_match = matching_schemas.newSub();
                    try validateNode(arena, node, then_schema, &branch_res, &branch_match, context, schema_stack, schema_roots);
                    try validation_result.merge(&branch_res);
                    try matching_schemas.merge(&branch_match);
                }
            } else if (try asSchema(arena, kw.else_val)) |else_schema| {
                var branch_res = ValidationResult.init(arena);
                var branch_match = matching_schemas.newSub();
                try validateNode(arena, node, else_schema, &branch_res, &branch_match, context, schema_stack, schema_roots);
                try validation_result.merge(&branch_res);
                try matching_schemas.merge(&branch_match);
            }
        }
    }

    if (kw.enum_arr) |enum_arr| {
        if (isKeywordEnabledInContext("enum", context)) {
            var enum_match = false;
            for (enum_arr) |e| {
                if (schemaValueEqlAstNode(e, node)) {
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
                    .message = kw.error_message orelse try formatEnumMismatchMessage(arena, enum_arr),
                });
            }
        }
    }

    if (kw.const_val) |const_val| {
        if (isKeywordEnabledInContext("const", context)) {
            if (!schemaValueEqlAstNode(const_val, node)) {
                const msg = kw.error_message orelse blk: {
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

    if (kw.deprecation_message != null or kw.deprecated) {
        const msg = kw.deprecation_message orelse "Value is deprecated";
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
    if (alternatives.len < 2 or node.type != .object) return null;
    const node_props = node.properties();
    if (node_props.len == 0) return null;

    // Quick check: every alternative must be an object schema with a `properties` map.
    for (alternatives) |alt_ref| {
        if (alt_ref != .object) return null;
        if (alt_ref.object.getObject("properties") == null) return null;
    }

    // Probe each string property on `node` directly instead of building nested
    // hash maps over all properties of all alternatives on every validation.
    for (node_props) |prop| {
        const vn = prop.valueNode() orelse continue;
        if (vn.type != .string) continue;
        const key = prop.keyNode().stringValue();
        const val = vn.stringValue();

        var all_have_disc = true;
        var match_count: usize = 0;
        for (alternatives) |alt_ref| {
            const props = alt_ref.object.getObject("properties").?;
            const prop_val = props.get(key) orelse {
                all_have_disc = false;
                break;
            };
            if (prop_val != .object) {
                all_have_disc = false;
                break;
            }
            const ps = prop_val.object;
            if (ps.get("const")) |c| {
                if (c != .string) {
                    all_have_disc = false;
                    break;
                }
                if (std.mem.eql(u8, c.string, val)) match_count += 1;
            } else if (ps.getArray("enum")) |enum_arr| {
                var has_str = false;
                var matched_alt = false;
                for (enum_arr) |ev| {
                    if (ev == .string) {
                        has_str = true;
                        if (std.mem.eql(u8, ev.string, val)) matched_alt = true;
                    }
                }
                if (!has_str) {
                    all_have_disc = false;
                    break;
                }
                if (matched_alt) match_count += 1;
            } else {
                all_have_disc = false;
                break;
            }
        }
        if (all_have_disc) {
            if (match_count == 0) return null;
            var out = try arena.alloc(SchemaValue, match_count);
            var j: usize = 0;
            for (alternatives) |alt_ref| {
                const ps = alt_ref.object.getObject("properties").?.get(key).?.object;
                var matched_alt = false;
                if (ps.get("const")) |c| {
                    matched_alt = std.mem.eql(u8, c.string, val);
                } else if (ps.getArray("enum")) |enum_arr| {
                    for (enum_arr) |ev| {
                        if (ev == .string and std.mem.eql(u8, ev.string, val)) {
                            matched_alt = true;
                            break;
                        }
                    }
                }
                if (matched_alt) {
                    out[j] = alt_ref;
                    j += 1;
                }
            }
            return out;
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
    kw: *const SchemaKeywords,
    validation_result: *ValidationResult,
    context: EvaluationContext,
) Allocator.Error!void {
    const val = node.numberValue();

    if (kw.multiple_of) |mult| {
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

    const min_val = kw.minimum;
    const max_val = kw.maximum;
    const excl_min_raw = kw.exclusive_minimum;
    const excl_max_raw = kw.exclusive_maximum;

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

fn isHexDigit(ch: u8) bool {
    return (ch >= '0' and ch <= '9') or (ch >= 'a' and ch <= 'f') or (ch >= 'A' and ch <= 'F');
}

fn isAsciiDigit(ch: u8) bool {
    return ch >= '0' and ch <= '9';
}

fn isValidColorHex(val: []const u8) bool {
    if (val.len != 4 and val.len != 5 and val.len != 7 and val.len != 9) return false;
    if (val[0] != '#') return false;
    for (val[1..]) |ch| {
        if (!isHexDigit(ch)) return false;
    }
    return true;
}

fn isValidUuid(val: []const u8) bool {
    if (val.len != 36) return false;
    if (val[8] != '-' or val[13] != '-' or val[18] != '-' or val[23] != '-') return false;
    for (val, 0..) |ch, i| {
        if (i == 8 or i == 13 or i == 18 or i == 23) continue;
        if (!isHexDigit(ch)) return false;
    }
    return true;
}

fn isValidIpv4(val: []const u8) bool {
    var parts: usize = 0;
    var i: usize = 0;
    while (true) {
        const start = i;
        var octet: u16 = 0;
        while (i < val.len and isAsciiDigit(val[i])) : (i += 1) {
            octet = octet * 10 + (val[i] - '0');
            if (octet > 255) return false;
        }
        const seg_len = i - start;
        if (seg_len == 0 or seg_len > 3) return false;
        if (seg_len > 1 and val[start] == '0') return false;
        parts += 1;
        if (parts == 4) return i == val.len;
        if (i >= val.len or val[i] != '.') return false;
        i += 1;
    }
}

fn isValidRfc3339Date(val: []const u8) bool {
    if (val.len != 10) return false;
    if (val[4] != '-' or val[7] != '-') return false;
    if (!isAsciiDigit(val[0]) or !isAsciiDigit(val[1]) or !isAsciiDigit(val[2]) or !isAsciiDigit(val[3])) return false;
    if (!isAsciiDigit(val[5]) or !isAsciiDigit(val[6])) return false;
    if (!isAsciiDigit(val[8]) or !isAsciiDigit(val[9])) return false;
    const month = (val[5] - '0') * 10 + (val[6] - '0');
    const day = (val[8] - '0') * 10 + (val[9] - '0');
    return month >= 1 and month <= 12 and day >= 1 and day <= 31;
}

fn isValidRfc3339Time(val: []const u8) bool {
    if (val.len < 9) return false;
    if (val[2] != ':' or val[5] != ':') return false;
    if (!isAsciiDigit(val[0]) or !isAsciiDigit(val[1]) or
        !isAsciiDigit(val[3]) or !isAsciiDigit(val[4]) or
        !isAsciiDigit(val[6]) or !isAsciiDigit(val[7])) return false;
    const hour = (val[0] - '0') * 10 + (val[1] - '0');
    const min = (val[3] - '0') * 10 + (val[4] - '0');
    const sec = (val[6] - '0') * 10 + (val[7] - '0');
    if (hour > 23 or min > 59 or sec > 60) return false;
    var i: usize = 8;
    if (i < val.len and val[i] == '.') {
        i += 1;
        const frac_start = i;
        while (i < val.len and isAsciiDigit(val[i])) : (i += 1) {}
        if (i == frac_start) return false;
    }
    if (i >= val.len) return false;
    if (val[i] == 'Z' or val[i] == 'z') {
        return i + 1 == val.len;
    }
    if (val[i] == '+' or val[i] == '-') {
        if (i + 6 != val.len) return false;
        if (val[i + 3] != ':') return false;
        if (!isAsciiDigit(val[i + 1]) or !isAsciiDigit(val[i + 2]) or
            !isAsciiDigit(val[i + 4]) or !isAsciiDigit(val[i + 5])) return false;
        const tz_h = (val[i + 1] - '0') * 10 + (val[i + 2] - '0');
        const tz_m = (val[i + 4] - '0') * 10 + (val[i + 5] - '0');
        return tz_h <= 23 and tz_m <= 59;
    }
    return false;
}

fn isValidRfc3339DateTime(val: []const u8) bool {
    if (val.len < 20) return false;
    if (val[10] != 'T' and val[10] != 't') return false;
    return isValidRfc3339Date(val[0..10]) and isValidRfc3339Time(val[11..]);
}

fn validateFastFormat(fmt: []const u8, val: []const u8) ?bool {
    if (std.mem.eql(u8, fmt, "color-hex")) return isValidColorHex(val);
    if (std.mem.eql(u8, fmt, "uuid")) return isValidUuid(val);
    if (std.mem.eql(u8, fmt, "ipv4")) return isValidIpv4(val);
    if (std.mem.eql(u8, fmt, "date")) return isValidRfc3339Date(val);
    if (std.mem.eql(u8, fmt, "time")) return isValidRfc3339Time(val);
    if (std.mem.eql(u8, fmt, "date-time")) return isValidRfc3339DateTime(val);
    return null;
}

fn validateStringNode(
    arena: Allocator,
    node: *const ASTNode,
    kw: *const SchemaKeywords,
    validation_result: *ValidationResult,
    context: EvaluationContext,
) Allocator.Error!void {
    if (kw.min_length == null and kw.max_length == null and kw.pattern == null and kw.format == null) return;
    const val = node.stringValue();

    if (kw.min_length) |min_len| {
        if (@as(f64, @floatFromInt(strings.stringLength(val))) < min_len and isKeywordEnabledInContext("minLength", context)) {
            var buf: [64]u8 = undefined;
            try validation_result.problems.append(arena, .{
                .location = .{ .offset = node.offset, .length = node.length },
                .message = try std.fmt.allocPrint(arena, "String is shorter than the minimum length of {s}.", .{jsonc.formatJsNumber(&buf, min_len)}),
            });
        }
    }

    if (kw.max_length) |max_len| {
        if (@as(f64, @floatFromInt(strings.stringLength(val))) > max_len and isKeywordEnabledInContext("maxLength", context)) {
            var buf: [64]u8 = undefined;
            try validation_result.problems.append(arena, .{
                .location = .{ .offset = node.offset, .length = node.length },
                .message = try std.fmt.allocPrint(arena, "String is longer than the maximum length of {s}.", .{jsonc.formatJsNumber(&buf, max_len)}),
            });
        }
    }

    if (kw.pattern) |pattern| {
        if (isKeywordEnabledInContext("pattern", context)) {
            var matched: ?bool = null;
            if (context.regex_cache) |cache| {
                if (cache.getExtended(pattern)) |re| {
                    matched = re.testMatch(val);
                }
            } else if (strings.extendedRegExp(arena, pattern)) |re| {
                defer re.deinit();
                matched = re.testMatch(val);
            }
            if (matched == false) {
                const msg = kw.pattern_error_message orelse
                    kw.error_message orelse
                    try std.fmt.allocPrint(arena, "String does not match the pattern of \"{s}\".", .{pattern});
                try validation_result.problems.append(arena, .{
                    .location = .{ .offset = node.offset, .length = node.length },
                    .message = msg,
                });
            }
        }
    }

    if (kw.format) |fmt| {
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
                    const msg = kw.pattern_error_message orelse
                        kw.error_message orelse
                        try std.fmt.allocPrint(arena, "String is not a URI: {s}", .{em});
                    try validation_result.problems.append(arena, .{
                        .location = .{ .offset = node.offset, .length = node.length },
                        .message = msg,
                    });
                }
            } else if (getFormatSpec(fmt)) |spec| {
                var valid = false;
                if (val.len > 0) {
                    if (validateFastFormat(fmt, val)) |fast_ok| {
                        valid = fast_ok;
                    } else if (context.regex_cache) |cache| {
                        if (cache.getFormat(fmt, spec.pattern, .{ .ignore_case = spec.ignore_case })) |re| {
                            valid = re.testMatch(val);
                        }
                    } else if (strings.compileJsRegExp(arena, spec.pattern, .{ .ignore_case = spec.ignore_case })) |re| {
                        defer re.deinit();
                        valid = re.testMatch(val);
                    }
                }
                if (!valid) {
                    const msg = kw.pattern_error_message orelse
                        kw.error_message orelse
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
    kw: *const SchemaKeywords,
    validation_result: *ValidationResult,
    matching_schemas: *SchemaCollector,
    context: EvaluationContext,
    schema_stack: *std.ArrayListUnmanaged(*SchemaObject),
    schema_roots: *std.ArrayListUnmanaged(*SchemaObject),
) Allocator.Error!void {
    const items = node.items();
    const child_ctx = context.forChild();
    var prefix_items_schemas: ?[]const SchemaValue = null;
    var additional_item_schema: ?SchemaValue = null;
    const raw_items = kw.items;

    if (@backingInt(context.schema_draft) >= @backingInt(SchemaDraft.v2020_12)) {
        prefix_items_schemas = kw.prefix_items;
        if (raw_items) |ri| {
            if (ri != .array) additional_item_schema = ri;
        }
    } else {
        if (raw_items) |ri| {
            if (ri == .array) {
                prefix_items_schemas = ri.array.items;
                additional_item_schema = kw.additional_items;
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
                try validateNode(arena, items[index], sub_schema, &item_res, matching_schemas, child_ctx, schema_stack, schema_roots);
                try validation_result.mergePropertyMatch(&item_res);
            }
        }
        if (max > validation_result.evaluated_array_prefix) {
            validation_result.evaluated_array_prefix = max;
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
                    validation_result.properties_value_matches += items.len - index;
                    index = items.len;
                    if (items.len > validation_result.evaluated_array_prefix) {
                        validation_result.evaluated_array_prefix = items.len;
                    }
                },
                .object => |obj_schema| {
                    while (index < items.len) : (index += 1) {
                        var item_res = ValidationResult.init(arena);
                        try validateNode(arena, items[index], obj_schema, &item_res, matching_schemas, child_ctx, schema_stack, schema_roots);
                        try validation_result.mergePropertyMatch(&item_res);
                    }
                    if (items.len > validation_result.evaluated_array_prefix) {
                        validation_result.evaluated_array_prefix = items.len;
                    }
                },
                else => {},
            }
        }
    }

    if (try asSchema(arena, kw.contains)) |contains_schema| {
        if (isKeywordEnabledInContext("contains", context)) {
            var contains_count: usize = 0;
            var noop_collector = SchemaCollector{ .arena = arena, .noop = true };
            for (items, 0..) |item, idx| {
                var item_res = ValidationResult.init(arena);
                try validateNode(arena, item, contains_schema, &item_res, &noop_collector, child_ctx, schema_stack, schema_roots);
                if (!item_res.hasProblems()) {
                    contains_count += 1;
                    if (@backingInt(context.schema_draft) >= @backingInt(SchemaDraft.v2020_12)) {
                        if (idx >= validation_result.evaluated_array_prefix) {
                            try validation_result.processed_indices.put(arena, idx, {});
                        }
                    }
                }
            }
            const min_contains = kw.min_contains;
            if (contains_count == 0 and min_contains == null) {
                try validation_result.problems.append(arena, .{
                    .location = .{ .offset = node.offset, .length = node.length },
                    .message = kw.error_message orelse "Array does not contain required item.",
                });
            }
            if (min_contains) |mc| {
                if (@as(f64, @floatFromInt(contains_count)) < mc and isKeywordEnabledInContext("minContains", context)) {
                    var buf: [64]u8 = undefined;
                    try validation_result.problems.append(arena, .{
                        .location = .{ .offset = node.offset, .length = node.length },
                        .message = kw.error_message orelse try std.fmt.allocPrint(arena, "Array has too few items that match the contains contraint. Expected {s} or more.", .{jsonc.formatJsNumber(&buf, mc)}),
                    });
                }
            }
            if (kw.max_contains) |mxc| {
                if (@as(f64, @floatFromInt(contains_count)) > mxc and isKeywordEnabledInContext("maxContains", context)) {
                    var buf: [64]u8 = undefined;
                    try validation_result.problems.append(arena, .{
                        .location = .{ .offset = node.offset, .length = node.length },
                        .message = kw.error_message orelse try std.fmt.allocPrint(arena, "Array has too many items that match the contains contraint. Expected {s} or less.", .{jsonc.formatJsNumber(&buf, mxc)}),
                    });
                }
            }
        }
    }

    if (kw.unevaluated_items) |uneval_items| {
        if (isKeywordEnabledInContext("unevaluatedItems", context)) {
            for (items, 0..) |item, idx| {
                if (!validation_result.isIndexProcessed(idx)) {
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
                            try validateNode(arena, item, obj_schema, &item_res, matching_schemas, child_ctx, schema_stack, schema_roots);
                            try validation_result.mergePropertyMatch(&item_res);
                        },
                        else => {},
                    }
                }
                validation_result.properties_value_matches += 1;
            }
            if (items.len > validation_result.evaluated_array_prefix) {
                validation_result.evaluated_array_prefix = items.len;
            }
        }
    }

    if (kw.min_items) |min_items| {
        if (@as(f64, @floatFromInt(items.len)) < min_items and isKeywordEnabledInContext("minItems", context)) {
            var buf: [64]u8 = undefined;
            try validation_result.problems.append(arena, .{
                .location = .{ .offset = node.offset, .length = node.length },
                .message = try std.fmt.allocPrint(arena, "Array has too few items. Expected {s} or more.", .{jsonc.formatJsNumber(&buf, min_items)}),
            });
        }
    }

    if (kw.max_items) |max_items| {
        if (@as(f64, @floatFromInt(items.len)) > max_items and isKeywordEnabledInContext("maxItems", context)) {
            var buf: [64]u8 = undefined;
            try validation_result.problems.append(arena, .{
                .location = .{ .offset = node.offset, .length = node.length },
                .message = try std.fmt.allocPrint(arena, "Array has too many items. Expected {s} or fewer.", .{jsonc.formatJsNumber(&buf, max_items)}),
            });
        }
    }

    if (kw.unique_items and isKeywordEnabledInContext("uniqueItems", context)) {
        var has_dups = false;
        if (items.len > 1) {
            outer: for (0..items.len - 1) |i| {
                for (i + 1..items.len) |j| {
                    if (astNodeEql(items[i], items[j])) {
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

fn validateObjectNode(
    arena: Allocator,
    node: *const ASTNode,
    kw: *const SchemaKeywords,
    validation_result: *ValidationResult,
    matching_schemas: *SchemaCollector,
    context: EvaluationContext,
    schema_stack: *std.ArrayListUnmanaged(*SchemaObject),
    schema_roots: *std.ArrayListUnmanaged(*SchemaObject),
) Allocator.Error!void {
    const has_obj_rules = kw.required != null or kw.properties != null or kw.pattern_properties != null or
        kw.additional_properties != null or kw.dependent_required != null or kw.dependent_schemas != null or
        kw.unevaluated_properties != null or kw.max_properties != null or kw.min_properties != null or
        kw.dependencies != null or kw.property_names != null;
    if (!has_obj_rules) return;

    const child_ctx = context.forChild();
    const track_uneval = context.track_unevaluated_props;
    const node_props = node.properties();
    var seen_keys: std.StringArrayHashMapUnmanaged(?*const ASTNode) = .empty;
    var unprocessed: []bool = &.{};
    if (node_props.len > 0) {
        try seen_keys.ensureTotalCapacity(arena, node_props.len);
        for (node_props) |prop| {
            const key = prop.keyNode().stringValue();
            seen_keys.putAssumeCapacity(key, prop.valueNode());
        }
        if (kw.additional_properties != null or kw.unevaluated_properties != null or kw.pattern_properties != null) {
            unprocessed = try arena.alloc(bool, seen_keys.count());
            @memset(unprocessed, true);
        }
    }

    if (kw.required) |req| {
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

    if (kw.properties) |props_schema| {
        if (isKeywordEnabledInContext("properties", context) and seen_keys.count() > 0) {
            const keys = seen_keys.keys();
            const vals = seen_keys.values();
            if (keys.len <= props_schema.props.count()) {
                for (keys, vals, 0..) |prop_name, child_opt, idx| {
                    const schema_entry = props_schema.props.get(prop_name) orelse continue;
                    if (unprocessed.len > 0) unprocessed[idx] = false;
                    if (track_uneval) try validation_result.processed_properties.put(arena, prop_name, {});
                    const child = child_opt orelse continue;
                    switch (schema_entry) {
                        .bool => |b| {
                            if (!b) {
                                const prop_node = child.parent.?;
                                try validation_result.problems.append(arena, .{
                                    .location = .{ .offset = prop_node.keyNode().offset, .length = prop_node.keyNode().length },
                                    .message = kw.error_message orelse try std.fmt.allocPrint(arena, "Property {s} is not allowed.", .{prop_name}),
                                });
                            } else {
                                validation_result.properties_matches += 1;
                                validation_result.properties_value_matches += 1;
                            }
                        },
                        .object => |prop_schema| {
                            var prop_res = ValidationResult.init(arena);
                            try validateNode(arena, child, prop_schema, &prop_res, matching_schemas, child_ctx, schema_stack, schema_roots);
                            try validation_result.mergePropertyMatch(&prop_res);
                        },
                        else => {},
                    }
                }
            } else {
                var it = props_schema.props.iterator();
                while (it.next()) |entry| {
                    const prop_name = entry.key_ptr.*;
                    const idx = seen_keys.getIndex(prop_name) orelse continue;
                    if (unprocessed.len > 0) unprocessed[idx] = false;
                    if (track_uneval) try validation_result.processed_properties.put(arena, prop_name, {});
                    const child = vals[idx] orelse continue;
                    switch (entry.value_ptr.*) {
                        .bool => |b| {
                            if (!b) {
                                const prop_node = child.parent.?;
                                try validation_result.problems.append(arena, .{
                                    .location = .{ .offset = prop_node.keyNode().offset, .length = prop_node.keyNode().length },
                                    .message = kw.error_message orelse try std.fmt.allocPrint(arena, "Property {s} is not allowed.", .{prop_name}),
                                });
                            } else {
                                validation_result.properties_matches += 1;
                                validation_result.properties_value_matches += 1;
                            }
                        },
                        .object => |prop_schema| {
                            var prop_res = ValidationResult.init(arena);
                            try validateNode(arena, child, prop_schema, &prop_res, matching_schemas, child_ctx, schema_stack, schema_roots);
                            try validation_result.mergePropertyMatch(&prop_res);
                        },
                        else => {},
                    }
                }
            }
        }
    }

    if (kw.pattern_properties) |pat_props| {
        if (isKeywordEnabledInContext("patternProperties", context) and seen_keys.count() > 0) {
            const keys = seen_keys.keys();
            const vals = seen_keys.values();
            var pat_it = pat_props.props.iterator();
            while (pat_it.next()) |pat_entry| {
                var owned_re: ?strings.JsRegExp = null;
                defer if (owned_re) |re| re.deinit();
                const re_ptr: *const strings.JsRegExp = if (context.regex_cache) |cache|
                    cache.getExtended(pat_entry.key_ptr.*) orelse continue
                else blk: {
                    owned_re = strings.extendedRegExp(arena, pat_entry.key_ptr.*) orelse continue;
                    break :blk &owned_re.?;
                };

                for (keys, vals, 0..) |prop_name, child_opt, idx| {
                    if (re_ptr.testMatch(prop_name)) {
                        if (unprocessed[idx]) {
                            unprocessed[idx] = false;
                            if (track_uneval) try validation_result.processed_properties.put(arena, prop_name, {});
                        }
                        const child = child_opt orelse continue;
                        switch (pat_entry.value_ptr.*) {
                            .bool => |b| {
                                if (!b) {
                                    const prop_node = child.parent.?;
                                    try validation_result.problems.append(arena, .{
                                        .location = .{ .offset = prop_node.keyNode().offset, .length = prop_node.keyNode().length },
                                        .message = kw.error_message orelse try std.fmt.allocPrint(arena, "Property {s} is not allowed.", .{prop_name}),
                                    });
                                } else {
                                    validation_result.properties_matches += 1;
                                    validation_result.properties_value_matches += 1;
                                }
                            },
                            .object => |prop_schema| {
                                var prop_res = ValidationResult.init(arena);
                                try validateNode(arena, child, prop_schema, &prop_res, matching_schemas, child_ctx, schema_stack, schema_roots);
                                try validation_result.mergePropertyMatch(&prop_res);
                            },
                            else => {},
                        }
                    }
                }
            }
        }
    }

    if (kw.additional_properties) |add_props| {
        if (isKeywordEnabledInContext("additionalProperties", context) and seen_keys.count() > 0) {
            const keys = seen_keys.keys();
            const vals = seen_keys.values();
            for (keys, vals, 0..) |prop_name, child_opt, idx| {
                if (!unprocessed[idx]) continue;
                unprocessed[idx] = false;
                if (track_uneval) try validation_result.processed_properties.put(arena, prop_name, {});
                const child = child_opt orelse continue;
                switch (add_props) {
                    .bool => |b| {
                        if (!b) {
                            const prop_node = child.parent.?;
                            try validation_result.problems.append(arena, .{
                                .location = .{ .offset = prop_node.keyNode().offset, .length = prop_node.keyNode().length },
                                .message = kw.error_message orelse try std.fmt.allocPrint(arena, "Property {s} is not allowed.", .{prop_name}),
                            });
                        }
                    },
                    .object => |add_schema| {
                        var prop_res = ValidationResult.init(arena);
                        try validateNode(arena, child, add_schema, &prop_res, matching_schemas, child_ctx, schema_stack, schema_roots);
                        try validation_result.mergePropertyMatch(&prop_res);
                    },
                    else => {},
                }
            }
        }
    }

    if (kw.dependent_required) |dep_req| {
        if (isKeywordEnabledInContext("dependentRequired", context) and seen_keys.count() > 0) {
            var it = dep_req.props.iterator();
            while (it.next()) |entry| {
                const found = seen_keys.get(entry.key_ptr.*);
                if (found != null and found.? != null and entry.value_ptr.* == .array) {
                    try validatePropertyDependencies(arena, node, &seen_keys, entry.key_ptr.*, entry.value_ptr.*, validation_result, matching_schemas, context, schema_stack, schema_roots);
                }
            }
        }
    }

    if (kw.dependent_schemas) |dep_schemas| {
        if (isKeywordEnabledInContext("dependentSchemas", context) and seen_keys.count() > 0) {
            var it = dep_schemas.props.iterator();
            while (it.next()) |entry| {
                const found = seen_keys.get(entry.key_ptr.*);
                if (found != null and found.? != null) {
                    try validatePropertyDependencies(arena, node, &seen_keys, entry.key_ptr.*, entry.value_ptr.*, validation_result, matching_schemas, context, schema_stack, schema_roots);
                }
            }
        }
    }

    if (kw.unevaluated_properties) |uneval_props| {
        if (isKeywordEnabledInContext("unevaluatedProperties", context) and seen_keys.count() > 0) {
            const keys = seen_keys.keys();
            const vals = seen_keys.values();
            for (keys, vals, 0..) |prop_name, child_opt, idx| {
                if (!unprocessed[idx]) continue;
                if (!validation_result.processed_properties.contains(prop_name)) {
                    unprocessed[idx] = false;
                    try validation_result.processed_properties.put(arena, prop_name, {});
                    const child = child_opt orelse continue;
                    switch (uneval_props) {
                        .bool => |b| {
                            if (!b) {
                                const prop_node = child.parent.?;
                                try validation_result.problems.append(arena, .{
                                    .location = .{ .offset = prop_node.keyNode().offset, .length = prop_node.keyNode().length },
                                    .message = kw.error_message orelse try std.fmt.allocPrint(arena, "Property {s} is not allowed.", .{prop_name}),
                                });
                            }
                        },
                        .object => |uneval_schema| {
                            var prop_res = ValidationResult.init(arena);
                            try validateNode(arena, child, uneval_schema, &prop_res, matching_schemas, child_ctx, schema_stack, schema_roots);
                            try validation_result.mergePropertyMatch(&prop_res);
                        },
                        else => {},
                    }
                }
            }
        }
    }

    if (kw.max_properties) |max_props| {
        if (isKeywordEnabledInContext("maxProperties", context) and @as(f64, @floatFromInt(node_props.len)) > max_props) {
            var buf: [64]u8 = undefined;
            try validation_result.problems.append(arena, .{
                .location = .{ .offset = node.offset, .length = node.length },
                .message = try std.fmt.allocPrint(arena, "Object has more properties than limit of {s}.", .{jsonc.formatJsNumber(&buf, max_props)}),
            });
        }
    }

    if (kw.min_properties) |min_props| {
        if (isKeywordEnabledInContext("minProperties", context) and @as(f64, @floatFromInt(node_props.len)) < min_props) {
            var buf: [64]u8 = undefined;
            try validation_result.problems.append(arena, .{
                .location = .{ .offset = node.offset, .length = node.length },
                .message = try std.fmt.allocPrint(arena, "Object has fewer properties than the required number of {s}", .{jsonc.formatJsNumber(&buf, min_props)}),
            });
        }
    }

    if (kw.dependencies) |deps| {
        if (isKeywordEnabledInContext("dependencies", context) and seen_keys.count() > 0) {
            var it = deps.props.iterator();
            while (it.next()) |entry| {
                const found = seen_keys.get(entry.key_ptr.*);
                if (found != null and found.? != null) {
                    try validatePropertyDependencies(arena, node, &seen_keys, entry.key_ptr.*, entry.value_ptr.*, validation_result, matching_schemas, context, schema_stack, schema_roots);
                }
            }
        }
    }

    if (try asSchema(arena, kw.property_names)) |prop_names_schema| {
        if (isKeywordEnabledInContext("propertyNames", context)) {
            for (node_props) |prop| {
                try validateNode(arena, prop.keyNode(), prop_names_schema, validation_result, matching_schemas, child_ctx, schema_stack, schema_roots);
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
    var sc = jsonc.createScanner(allocator, text, false);
    defer sc.deinit();

    const SeenEntry = union(enum) {
        first: *ASTNode,
        duplicate_reported,
    };
    const SeenMap = std.StringHashMapUnmanaged(SeenEntry);

    var node_scratch: std.ArrayListUnmanaged(*ASTNode) = .empty;
    defer node_scratch.deinit(allocator);
    var map_pool: std.ArrayListUnmanaged(SeenMap) = .empty;
    defer {
        for (map_pool.items) |*m| m.deinit(allocator);
        map_pool.deinit(allocator);
    }

    var problems: std.ArrayListUnmanaged(Diagnostic) = .empty;
    var comment_ranges: std.ArrayListUnmanaged(Range) = .empty;

    const ParserState = struct {
        arena: Allocator,
        scratch_alloc: Allocator,
        node_scratch: *std.ArrayListUnmanaged(*ASTNode),
        map_pool: *std.ArrayListUnmanaged(SeenMap),
        text_document: *TextDocument,
        text: []const u8,
        sc: *jsonc.JSONScanner,
        problems: *std.ArrayListUnmanaged(Diagnostic),
        comment_ranges: *std.ArrayListUnmanaged(Range),
        collect_comments: bool,
        last_problem_offset: ?usize = null,
        node_slab: []ASTNode = &.{},
        node_idx: usize = 0,
        str_slab: []u8 = &.{},
        str_idx: usize = 0,
        ptr_slab: []*ASTNode = &.{},
        ptr_idx: usize = 0,

        inline fn allocNode(self: *@This()) Allocator.Error!*ASTNode {
            if (self.node_idx < self.node_slab.len) {
                const ptr = &self.node_slab[self.node_idx];
                self.node_idx += 1;
                return ptr;
            }
            return self.allocNodeSlow();
        }

        noinline fn allocNodeSlow(self: *@This()) Allocator.Error!*ASTNode {
            const cap = @min(@max(self.text.len / 64, 8), 4096);
            self.node_slab = try self.arena.alloc(ASTNode, cap);
            self.node_idx = 1;
            return &self.node_slab[0];
        }

        inline fn dupeString(self: *@This(), s: []const u8) Allocator.Error![]const u8 {
            if (s.len == 0) return "";
            if (self.str_idx + s.len <= self.str_slab.len) {
                const dst = self.str_slab[self.str_idx .. self.str_idx + s.len];
                @memcpy(dst, s);
                self.str_idx += s.len;
                return dst;
            }
            return self.dupeStringSlow(s);
        }

        noinline fn dupeStringSlow(self: *@This(), s: []const u8) Allocator.Error![]const u8 {
            const base = @min(@max(self.text.len / 2, 64), 65536);
            const cap = @max(s.len, base);
            const buf = try self.arena.alloc(u8, cap);
            @memcpy(buf[0..s.len], s);
            if (cap - s.len > self.str_slab.len - self.str_idx) {
                self.str_slab = buf;
                self.str_idx = s.len;
            }
            return buf[0..s.len];
        }

        inline fn dupeChildren(self: *@This(), slice: []const *ASTNode) Allocator.Error![]*ASTNode {
            if (slice.len == 0) return &.{};
            if (self.ptr_idx + slice.len <= self.ptr_slab.len) {
                const dst = self.ptr_slab[self.ptr_idx .. self.ptr_idx + slice.len];
                @memcpy(dst, slice);
                self.ptr_idx += slice.len;
                return dst;
            }
            return self.dupeChildrenSlow(slice);
        }

        noinline fn dupeChildrenSlow(self: *@This(), slice: []const *ASTNode) Allocator.Error![]*ASTNode {
            const base = @min(@max(self.text.len / 64, 8), 4096);
            const cap = @max(slice.len, base);
            const buf = try self.arena.alloc(*ASTNode, cap);
            @memcpy(buf[0..slice.len], slice);
            if (cap - slice.len > self.ptr_slab.len - self.ptr_idx) {
                self.ptr_slab = buf;
                self.ptr_idx = slice.len;
            }
            return buf[0..slice.len];
        }

        fn scanNext(self: *@This()) Allocator.Error!jsonc.SyntaxKind {
            while (true) {
                const token = self.sc.scanSkipWhitespace();
                if (self.sc.getTokenError() != .None) {
                    _ = try self.checkScanError();
                }
                switch (token) {
                    .LineCommentTrivia, .BlockCommentTrivia => {
                        if (self.collect_comments) {
                            try self.comment_ranges.append(self.arena, Range.create(
                                self.text_document.positionAt(self.sc.getTokenOffset()),
                                self.text_document.positionAt(self.sc.getTokenOffset() + self.sc.getTokenLength()),
                            ));
                        }
                    },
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
            const node = try self.allocNode();
            node.* = .{
                .type = .array,
                .parent = parent,
                .offset = self.sc.getTokenOffset(),
                .data = .{ .array = .{} },
            };
            _ = try self.scanNext();

            const base_len = self.node_scratch.items.len;
            defer self.node_scratch.shrinkRetainingCapacity(base_len);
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
                    try self.node_scratch.append(self.scratch_alloc, it);
                } else {
                    _ = try self.reportError("Value expected", .ValueExpected, null, &.{}, &.{ .CloseBracketToken, .CommaToken });
                }
                needs_comma = true;
            }
            node.data.array.items = try self.dupeChildren(self.node_scratch.items[base_len..]);
            if (self.sc.getToken() != .CloseBracketToken) {
                return try self.reportError("Expected comma or closing bracket", .CommaOrCloseBacketExpected, node, &.{}, &.{});
            }
            return try self.finalize(node, true);
        }

        fn parseProperty(
            self: *@This(),
            parent: *ASTNode,
            base_len: usize,
            keys_seen: *?SeenMap,
        ) Allocator.Error!?*ASTNode {
            const node = try self.allocNode();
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
                    const key_node = try self.allocNode();
                    key_node.* = .{
                        .type = .string,
                        .parent = node,
                        .offset = self.sc.getTokenOffset(),
                        .length = self.sc.getTokenLength(),
                        .data = .{ .string = .{ .value = try self.dupeString(self.sc.getTokenValue()) } },
                    };
                    key = key_node;
                    _ = try self.scanNext();
                } else {
                    return null;
                }
            }
            const key_node = key.?;
            node.data.property.key_node = key_node;

            const key_str = key_node.stringValue();
            if (!std.mem.eql(u8, key_str, "//")) {
                const existing_props = self.node_scratch.items[base_len..];
                if (keys_seen.* == null and existing_props.len < 8) {
                    // Small-object fast path: linear scan avoids allocating a hash map for objects with <= 8 properties.
                    var first_match: ?*ASTNode = null;
                    var dup_count: usize = 0;
                    for (existing_props) |prev_prop| {
                        if (std.mem.eql(u8, prev_prop.keyNode().stringValue(), key_str)) {
                            if (first_match == null) first_match = prev_prop;
                            dup_count += 1;
                        }
                    }
                    if (first_match) |fp| {
                        try self.errorAtRange("Duplicate object key", .DuplicateKey, key_node.offset, key_node.offset + key_node.length, .Warning);
                        if (dup_count == 1) {
                            const fk = fp.keyNode();
                            try self.errorAtRange("Duplicate object key", .DuplicateKey, fk.offset, fk.offset + fk.length, .Warning);
                        }
                    }
                } else {
                    if (keys_seen.* == null) {
                        var map: SeenMap = self.map_pool.pop() orelse .empty;
                        map.clearRetainingCapacity();
                        errdefer map.deinit(self.scratch_alloc);
                        try map.ensureTotalCapacity(self.scratch_alloc, 16);
                        for (existing_props) |prev_prop| {
                            const pk = prev_prop.keyNode().stringValue();
                            if (std.mem.eql(u8, pk, "//")) continue;
                            if (map.getPtr(pk)) |slot| {
                                slot.* = .duplicate_reported;
                            } else {
                                map.putAssumeCapacity(pk, .{ .first = prev_prop });
                            }
                        }
                        keys_seen.* = map;
                    }
                    const map = &keys_seen.*.?;
                    const gop = try map.getOrPut(self.scratch_alloc, key_str);
                    if (gop.found_existing) {
                        try self.errorAtRange("Duplicate object key", .DuplicateKey, key_node.offset, key_node.offset + key_node.length, .Warning);
                        switch (gop.value_ptr.*) {
                            .first => |first_prop| {
                                const fk = first_prop.keyNode();
                                try self.errorAtRange("Duplicate object key", .DuplicateKey, fk.offset, fk.offset + fk.length, .Warning);
                                gop.value_ptr.* = .duplicate_reported;
                            },
                            .duplicate_reported => {},
                        }
                    } else {
                        gop.value_ptr.* = .{ .first = node };
                    }
                }
            }

            if (self.sc.getToken() == .ColonToken) {
                const delta = self.sc.getTokenOffset() - node.offset;
                if (delta <= std.math.maxInt(u32)) {
                    node.flags.has_colon = true;
                    node.colon_delta = @intCast(delta);
                }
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
            const node = try self.allocNode();
            node.* = .{
                .type = .object,
                .parent = parent,
                .offset = self.sc.getTokenOffset(),
                .data = .{ .object = .{} },
            };
            var keys_seen: ?SeenMap = null;
            defer if (keys_seen) |*m| {
                self.map_pool.append(self.scratch_alloc, m.*) catch m.deinit(self.scratch_alloc);
            };
            const base_len = self.node_scratch.items.len;
            defer self.node_scratch.shrinkRetainingCapacity(base_len);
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
                const prop = try self.parseProperty(node, base_len, &keys_seen);
                if (prop) |p| {
                    try self.node_scratch.append(self.scratch_alloc, p);
                } else {
                    _ = try self.reportError("Property expected", .PropertyExpected, null, &.{}, &.{ .CloseBraceToken, .CommaToken });
                }
                needs_comma = true;
            }
            node.data.object.properties = try self.dupeChildren(self.node_scratch.items[base_len..]);
            if (self.sc.getToken() != .CloseBraceToken) {
                return try self.reportError("Expected comma or closing brace", .CommaOrCloseBraceExpected, node, &.{}, &.{});
            }
            return try self.finalize(node, true);
        }

        fn parseString(self: *@This(), parent: ?*ASTNode) Allocator.Error!?*ASTNode {
            if (self.sc.getToken() != .StringLiteral) return null;
            const node = try self.allocNode();
            node.* = .{
                .type = .string,
                .parent = parent,
                .offset = self.sc.getTokenOffset(),
                .data = .{ .string = .{ .value = try self.dupeString(self.sc.getTokenValue()) } },
            };
            return try self.finalize(node, true);
        }

        fn parseNumber(self: *@This(), parent: ?*ASTNode) Allocator.Error!?*ASTNode {
            if (self.sc.getToken() != .NumericLiteral) return null;
            const node = try self.allocNode();
            node.* = .{
                .type = .number,
                .flags = .{ .is_integer = true },
                .parent = parent,
                .offset = self.sc.getTokenOffset(),
                .data = .{ .number = .{ .value = std.math.nan(f64) } },
            };
            if (self.sc.getTokenError() == .None) {
                const token_val = self.sc.getTokenValue();
                const parsed = jsonc.parseJsonNumber(token_val) orelse {
                    return try self.reportError("Invalid number format.", .Undefined, node, &.{}, &.{});
                };
                node.data.number.value = parsed;
                // Preserve JS/JSON Schema integer semantics: `1.0` satisfies `type: integer`,
                // while `1e-1` does not.
                node.flags.is_integer = !std.math.isInf(parsed) and @trunc(parsed) == parsed;
            }
            return try self.finalize(node, true);
        }

        fn parseLiteral(self: *@This(), parent: ?*ASTNode) Allocator.Error!?*ASTNode {
            const tok = self.sc.getToken();
            const node = try self.allocNode();
            switch (tok) {
                .NullKeyword => {
                    node.* = .{ .type = .null, .parent = parent, .offset = self.sc.getTokenOffset(), .data = .{ .null = {} } };
                },
                .TrueKeyword => {
                    node.* = .{ .type = .boolean, .parent = parent, .offset = self.sc.getTokenOffset(), .data = .{ .boolean = .{ .value = true } } };
                },
                .FalseKeyword => {
                    node.* = .{ .type = .boolean, .parent = parent, .offset = self.sc.getTokenOffset(), .data = .{ .boolean = .{ .value = false } } };
                },
                else => unreachable,
            }
            return try self.finalize(node, true);
        }

        fn parseValue(self: *@This(), parent: ?*ASTNode) Allocator.Error!?*ASTNode {
            return switch (self.sc.getToken()) {
                .OpenBracketToken => self.parseArray(parent),
                .OpenBraceToken => self.parseObject(parent),
                .StringLiteral => self.parseString(parent),
                .NumericLiteral => self.parseNumber(parent),
                .NullKeyword, .TrueKeyword, .FalseKeyword => self.parseLiteral(parent),
                else => null,
            };
        }
    };

    var p = ParserState{
        .arena = a,
        .scratch_alloc = allocator,
        .node_scratch = &node_scratch,
        .map_pool = &map_pool,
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
