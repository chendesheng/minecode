// Port of `vscode-json-languageservice/src/services/jsonDocumentSymbols.ts`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const jsonc = @import("../../../jsonc-parser/src/main.zig");
const types = @import("../jsonLanguageTypes.zig");
const parser = @import("../parser/jsonParser.zig");
const colors = @import("../utils/colors.zig");
const schema_service_mod = @import("jsonSchemaService.zig");
const TextDocument = @import("../textDocument.zig").TextDocument;

const ASTNode = types.ASTNode;
const ASTNodeType = types.ASTNodeType;
const Color = types.Color;
const ColorInformation = types.ColorInformation;
const ColorInformationContext = types.ColorInformationContext;
const ColorPresentation = types.ColorPresentation;
const DocumentSymbol = types.DocumentSymbol;
const DocumentSymbolsContext = types.DocumentSymbolsContext;
const Location = types.Location;
const Range = types.Range;
const SymbolInformation = types.SymbolInformation;
const SymbolKind = types.SymbolKind;
const TextEdit = types.TextEdit;
const JSONSchemaService = schema_service_mod.JSONSchemaService;

pub const JSONDocumentSymbols = struct {
    schema_service: *JSONSchemaService,

    pub fn init(schema_service: *JSONSchemaService) JSONDocumentSymbols {
        return .{ .schema_service = schema_service };
    }

    pub fn findDocumentSymbols(
        self: *const JSONDocumentSymbols,
        allocator: Allocator,
        document: *TextDocument,
        doc: *const parser.JSONDocument,
        context: DocumentSymbolsContext,
    ) Allocator.Error![]SymbolInformation {
        _ = self;
        const root = doc.root orelse return allocator.alloc(SymbolInformation, 0);
        var limit: usize = context.result_limit orelse std.math.maxInt(usize);
        const resource_string = document.uri;

        var result: std.ArrayListUnmanaged(SymbolInformation) = .empty;
        errdefer {
            for (result.items) |*s| s.deinit(allocator);
            result.deinit(allocator);
        }

        if (isKeybindingsResource(resource_string) and root.type == .array) {
            for (root.items()) |item| {
                if (item.type == .object) {
                    for (item.properties()) |prop| {
                        if (std.mem.eql(u8, prop.keyNode().stringValue(), "key")) {
                            if (prop.valueNode()) |vn| {
                                try result.append(allocator, .{
                                    .name = try getName(allocator, vn),
                                    .kind = .Function,
                                    .location = .{
                                        .uri = try allocator.dupe(u8, document.uri),
                                        .range = getRange(document, item),
                                    },
                                });
                                if (limit <= 1) {
                                    if (context.on_result_limit_exceeded) |cb| cb.onExceeded(cb.context, resource_string);
                                    return result.toOwnedSlice(allocator);
                                }
                                limit -= 1;
                            }
                        }
                    }
                }
            }
            return result.toOwnedSlice(allocator);
        }

        var scratch = std.heap.ArenaAllocator.init(allocator);
        defer scratch.deinit();
        const sa = scratch.allocator();

        const Entry = struct {
            node: *const ASTNode,
            container_name: []const u8,
        };
        var to_visit: std.ArrayListUnmanaged(Entry) = .empty;
        defer to_visit.deinit(allocator);
        try to_visit.append(allocator, .{ .node = root, .container_name = "" });

        var next_to_visit: usize = 0;
        var limit_exceeded = false;

        while (next_to_visit < to_visit.items.len) {
            const next = to_visit.items[next_to_visit];
            next_to_visit += 1;

            if (next.node.type == .array) {
                for (next.node.items()) |item| {
                    if (item.type == .object or item.type == .array) {
                        try to_visit.append(allocator, .{
                            .node = item,
                            .container_name = next.container_name,
                        });
                    }
                }
            } else if (next.node.type == .object) {
                for (next.node.properties()) |prop| {
                    const value_node = prop.valueNode() orelse continue;
                    if (limit > 0) {
                        limit -= 1;
                        const key_label = try getKeyLabel(allocator, prop);
                        errdefer allocator.free(key_label);
                        const uri_copy = try allocator.dupe(u8, document.uri);
                        errdefer allocator.free(uri_copy);
                        const cont_copy = try allocator.dupe(u8, next.container_name);
                        errdefer allocator.free(cont_copy);

                        try result.append(allocator, .{
                            .name = key_label,
                            .kind = getSymbolKind(value_node.type),
                            .location = .{ .uri = uri_copy, .range = getRange(document, prop) },
                            .container_name = cont_copy,
                        });
                        if (value_node.type == .object or value_node.type == .array) {
                            const key_raw = prop.keyNode().stringValue();
                            const child_container: []const u8 = if (next.container_name.len > 0)
                                try std.fmt.allocPrint(sa, "{s}.{s}", .{ next.container_name, key_raw })
                            else
                                key_raw;
                            try to_visit.append(allocator, .{ .node = value_node, .container_name = child_container });
                        }
                    } else {
                        limit_exceeded = true;
                    }
                }
            }
        }

        if (limit_exceeded) {
            if (context.on_result_limit_exceeded) |cb| cb.onExceeded(cb.context, resource_string);
        }
        return result.toOwnedSlice(allocator);
    }

    pub fn findDocumentSymbols2(
        self: *const JSONDocumentSymbols,
        allocator: Allocator,
        document: *TextDocument,
        doc: *const parser.JSONDocument,
        context: DocumentSymbolsContext,
    ) Allocator.Error![]DocumentSymbol {
        _ = self;
        const root = doc.root orelse return allocator.alloc(DocumentSymbol, 0);
        var limit: usize = context.result_limit orelse std.math.maxInt(usize);
        const resource_string = document.uri;

        if (isKeybindingsResource(resource_string) and root.type == .array) {
            var result: std.ArrayListUnmanaged(DocumentSymbol) = .empty;
            errdefer {
                for (result.items) |*s| s.deinit(allocator);
                result.deinit(allocator);
            }
            for (root.items()) |item| {
                if (item.type == .object) {
                    for (item.properties()) |prop| {
                        if (std.mem.eql(u8, prop.keyNode().stringValue(), "key")) {
                            if (prop.valueNode()) |vn| {
                                try result.append(allocator, .{
                                    .name = try getName(allocator, vn),
                                    .kind = .Function,
                                    .range = getRange(document, item),
                                    .selection_range = getRange(document, prop.keyNode()),
                                });
                                if (limit <= 1) {
                                    if (context.on_result_limit_exceeded) |cb| cb.onExceeded(cb.context, resource_string);
                                    return result.toOwnedSlice(allocator);
                                }
                                limit -= 1;
                            }
                        }
                    }
                }
            }
            return result.toOwnedSlice(allocator);
        }

        // BFS building a tree of builder nodes in a local arena, then materializing DocumentSymbol slices
        var builder_arena = std.heap.ArenaAllocator.init(allocator);
        defer builder_arena.deinit();
        const ba = builder_arena.allocator();

        const Builder = struct {
            name: []u8 = &.{},
            detail: ?[]u8 = null,
            kind: SymbolKind = .Object,
            range: Range = Range.createCoords(0, 0, 0, 0),
            selection_range: Range = Range.createCoords(0, 0, 0, 0),
            children: std.ArrayListUnmanaged(*@This()) = .empty,

            fn freeOwnedStrings(b: *@This(), alloc: Allocator) void {
                if (b.name.len > 0) {
                    alloc.free(b.name);
                    b.name = &.{};
                }
                if (b.detail) |d| {
                    alloc.free(d);
                    b.detail = null;
                }
                for (b.children.items) |c| c.freeOwnedStrings(alloc);
            }

            fn materialize(b: *@This(), alloc: Allocator) Allocator.Error!DocumentSymbol {
                const kids: []DocumentSymbol = if (b.children.items.len > 0) try alloc.alloc(DocumentSymbol, b.children.items.len) else &.{};
                var built: usize = 0;
                errdefer {
                    for (kids[0..built]) |*k| k.deinit(alloc);
                    if (kids.len > 0) alloc.free(kids);
                }
                for (b.children.items, 0..) |c, i| {
                    kids[i] = try c.materialize(alloc);
                    built = i + 1;
                }
                const sym = DocumentSymbol{
                    .name = b.name,
                    .detail = b.detail,
                    .kind = b.kind,
                    .range = b.range,
                    .selection_range = b.selection_range,
                    .children = kids,
                };
                b.name = &.{};
                b.detail = null;
                return sym;
            }
        };

        const root_builder = try ba.create(Builder);
        root_builder.* = .{};
        defer root_builder.freeOwnedStrings(allocator);

        const VisitItem = struct {
            node: *const ASTNode,
            parent_builder: *Builder,
        };
        var to_visit: std.ArrayListUnmanaged(VisitItem) = .empty;
        try to_visit.append(ba, .{ .node = root, .parent_builder = root_builder });

        var next_to_visit: usize = 0;
        var limit_exceeded = false;

        while (next_to_visit < to_visit.items.len) {
            const next = to_visit.items[next_to_visit];
            next_to_visit += 1;

            if (next.node.type == .array) {
                for (next.node.items(), 0..) |item, idx| {
                    if (limit > 0) {
                        limit -= 1;
                        const range = getRange(document, item);
                        const child_b = try ba.create(Builder);
                        child_b.* = .{
                            .name = try std.fmt.allocPrint(allocator, "{d}", .{idx}),
                            .kind = getSymbolKind(item.type),
                            .range = range,
                            .selection_range = range,
                        };
                        errdefer child_b.freeOwnedStrings(allocator);
                        try next.parent_builder.children.append(ba, child_b);
                        if (item.type == .object or item.type == .array) {
                            try to_visit.append(ba, .{ .node = item, .parent_builder = child_b });
                        }
                    } else {
                        limit_exceeded = true;
                    }
                }
            } else if (next.node.type == .object) {
                for (next.node.properties()) |prop| {
                    const value_node = prop.valueNode() orelse continue;
                    if (limit > 0) {
                        limit -= 1;
                        const child_b = try ba.create(Builder);
                        const name = try getKeyLabel(allocator, prop);
                        errdefer allocator.free(name);
                        const detail = try getDetail(allocator, value_node);
                        errdefer if (detail) |d| allocator.free(d);
                        child_b.* = .{
                            .name = name,
                            .detail = detail,
                            .kind = getSymbolKind(value_node.type),
                            .range = getRange(document, prop),
                            .selection_range = getRange(document, prop.keyNode()),
                        };
                        try next.parent_builder.children.append(ba, child_b);
                        if (value_node.type == .object or value_node.type == .array) {
                            try to_visit.append(ba, .{ .node = value_node, .parent_builder = child_b });
                        }
                    } else {
                        limit_exceeded = true;
                    }
                }
            }
        }

        if (limit_exceeded) {
            if (context.on_result_limit_exceeded) |cb| cb.onExceeded(cb.context, resource_string);
        }

        const out = try allocator.alloc(DocumentSymbol, root_builder.children.items.len);
        var built: usize = 0;
        errdefer {
            for (out[0..built]) |*s| s.deinit(allocator);
            allocator.free(out);
        }
        for (root_builder.children.items, 0..) |c, i| {
            out[i] = try c.materialize(allocator);
            built = i + 1;
        }
        return out;
    }

    pub fn findDocumentColors(
        self: *JSONDocumentSymbols,
        allocator: Allocator,
        document: *TextDocument,
        doc: *const parser.JSONDocument,
        context: ColorInformationContext,
    ) Allocator.Error![]ColorInformation {
        const resolved = (try self.schema_service.getSchemaForResource(document.uri, doc)) orelse return allocator.alloc(ColorInformation, 0);
        var limit: usize = context.result_limit orelse std.math.maxInt(usize);

        const matching = try doc.getMatchingSchemasWithCache(
            allocator,
            resolved.schema,
            null,
            null,
            if (resolved.active_vocabularies) |*v| v else null,
            &self.schema_service.regex_cache,
        );
        defer allocator.free(matching);

        var result: std.ArrayListUnmanaged(ColorInformation) = .empty;
        errdefer result.deinit(allocator);
        var visited: std.AutoHashMapUnmanaged(usize, void) = .empty;
        defer visited.deinit(allocator);

        for (matching) |s| {
            if (s.inverted) continue;
            const fmt = s.schema.getString("format") orelse continue;
            if (!std.mem.eql(u8, fmt, "color") and !std.mem.eql(u8, fmt, "color-hex")) continue;
            if (s.node.type != .string) continue;
            if (visited.contains(s.node.offset)) continue;
            try visited.put(allocator, s.node.offset, {});
            if (colors.colorFromHex(s.node.stringValue())) |color| {
                try result.append(allocator, .{
                    .color = color,
                    .range = getRange(document, s.node),
                });
            }
            if (limit <= 1) {
                if (context.on_result_limit_exceeded) |cb| cb.onExceeded(cb.context, document.uri);
                break;
            }
            limit -= 1;
        }
        return result.toOwnedSlice(allocator);
    }

    pub fn getColorPresentations(allocator: Allocator, color: Color, range: Range) Allocator.Error![]ColorPresentation {
        const red256: u32 = @intFromFloat(@round(color.red * 255.0));
        const green256: u32 = @intFromFloat(@round(color.green * 255.0));
        const blue256: u32 = @intFromFloat(@round(color.blue * 255.0));

        const label = if (color.alpha == 1.0)
            try std.fmt.allocPrint(allocator, "#{x:0>2}{x:0>2}{x:0>2}", .{ red256, green256, blue256 })
        else blk: {
            const alpha256: u32 = @intFromFloat(@round(color.alpha * 255.0));
            break :blk try std.fmt.allocPrint(allocator, "#{x:0>2}{x:0>2}{x:0>2}{x:0>2}", .{ red256, green256, blue256, alpha256 });
        };
        errdefer allocator.free(label);

        const quoted = try jsonc.stringifyJsonValue(allocator, .{ .string = label });
        errdefer allocator.free(quoted);

        const out = try allocator.alloc(ColorPresentation, 1);
        out[0] = .{
            .label = label,
            .text_edit = TextEdit.replace(range, quoted),
        };
        return out;
    }
};

fn isKeybindingsResource(uri: []const u8) bool {
    if (std.mem.eql(u8, uri, "vscode://defaultsettings/keybindings.json")) return true;
    const suffix = "/user/keybindings.json";
    if (uri.len < suffix.len) return false;
    return std.ascii.eqlIgnoreCase(uri[uri.len - suffix.len ..], suffix);
}

fn getSymbolKind(node_type: ASTNodeType) SymbolKind {
    return switch (node_type) {
        .object => .Module,
        .string => .String,
        .number => .Number,
        .array => .Array,
        .boolean => .Boolean,
        else => .Variable,
    };
}

fn getKeyLabel(allocator: Allocator, prop: *const ASTNode) Allocator.Error![]u8 {
    const raw = prop.keyNode().stringValue();
    if (std.mem.indexOfScalar(u8, raw, '\n') == null) {
        if (raw.len > 0 and std.mem.trim(u8, raw, " \t\r\n").len > 0) {
            return allocator.dupe(u8, raw);
        }
        return std.fmt.allocPrint(allocator, "\"{s}\"", .{raw});
    }
    var replaced: std.ArrayListUnmanaged(u8) = .empty;
    errdefer replaced.deinit(allocator);
    try replaced.ensureTotalCapacity(allocator, raw.len + 8);
    for (raw) |ch| {
        if (ch == '\n') {
            try replaced.appendSlice(allocator, "↵");
        } else {
            try replaced.append(allocator, ch);
        }
    }
    const name = replaced.items;
    if (name.len > 0 and std.mem.trim(u8, name, " \t\r\n").len > 0) {
        return replaced.toOwnedSlice(allocator);
    }
    defer replaced.deinit(allocator);
    return std.fmt.allocPrint(allocator, "\"{s}\"", .{name});
}

fn getDetail(allocator: Allocator, node: *const ASTNode) Allocator.Error!?[]u8 {
    return switch (node.type) {
        .boolean => try allocator.dupe(u8, if (node.boolValue()) "true" else "false"),
        .number => blk: {
            var buf: [64]u8 = undefined;
            break :blk try allocator.dupe(u8, jsonc.formatJsNumber(&buf, node.numberValue()));
        },
        .null => try allocator.dupe(u8, "null"),
        .string => try allocator.dupe(u8, node.stringValue()),
        .array => if (node.items().len == 0) try allocator.dupe(u8, "[]") else null,
        .object => if (node.properties().len == 0) try allocator.dupe(u8, "{}") else null,
        .property => null,
    };
}

fn getRange(document: *TextDocument, node: *const ASTNode) Range {
    return Range.create(
        document.positionAt(node.offset),
        document.positionAt(node.offset + node.length),
    );
}

fn getName(allocator: Allocator, node: *const ASTNode) Allocator.Error![]u8 {
    return switch (node.type) {
        .string => blk: {
            const v = node.stringValue();
            break :blk try allocator.dupe(u8, if (v.len > 0) v else "<empty>");
        },
        .boolean => try allocator.dupe(u8, if (node.boolValue()) "true" else "<empty>"),
        .number => blk: {
            const v = node.numberValue();
            if (v == 0) break :blk try allocator.dupe(u8, "<empty>");
            var buf: [64]u8 = undefined;
            break :blk try allocator.dupe(u8, jsonc.formatJsNumber(&buf, v));
        },
        else => try allocator.dupe(u8, "<empty>"),
    };
}
