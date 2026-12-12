// Port of `vscode-markdown-languageservice/src/languageFeatures/documentSymbols.ts`.
//
// Native adaptations:
// - the table of contents and link definitions are native values produced by
//   `tableOfContents.zig` and `linkDefinitions.zig`, not LSP DTOs;
// - symbols own their strings and children through the caller's allocator;
// - ranges stay zero-based UTF-8 and are converted by the workbench provider.
//
// Heading symbol ranges use the full section (`sectionRange`), matching
// upstream, while the selection range is the same section range. Upstream's
// `#tocToDocumentSymbol` does not use `idDeclarationLocation` for the symbol
// selection, so neither does this port.

const std = @import("std");
const Allocator = std.mem.Allocator;
const toc_mod = @import("../tableOfContents.zig");
const TableOfContents = toc_mod.TableOfContents;
const TocHeaderEntry = toc_mod.TocHeaderEntry;
const link_definitions = @import("../linkDefinitions.zig");
const LinkDefinition = link_definitions.LinkDefinition;
const document_symbol = @import("../types/documentSymbol.zig");
const DocumentSymbol = document_symbol.DocumentSymbol;
const SymbolKind = document_symbol.SymbolKind;
const position_mod = @import("../types/position.zig");
const isBefore = position_mod.isBefore;
const range_mod = @import("../types/range.zig");
const Range = range_mod.Range;

pub const ProvideDocumentSymbolOptions = struct {
    include_link_definitions: bool = false,
};

const Node = struct {
    name: []u8,
    kind: SymbolKind,
    range: Range,
    selection_range: Range,
    level: isize,
    parent: ?*Node,
    children: std.array_list.Managed(*Node),

    fn init(allocator: Allocator, name: []u8, kind: SymbolKind, range: Range, selection_range: Range, level: isize, parent: ?*Node) Node {
        return .{
            .name = name,
            .kind = kind,
            .range = range,
            .selection_range = selection_range,
            .level = level,
            .parent = parent,
            .children = std.array_list.Managed(*Node).init(allocator),
        };
    }
};

pub fn provide(
    allocator: Allocator,
    toc: *const TableOfContents,
    definitions: []const LinkDefinition,
    options: ProvideDocumentSymbolOptions,
) ![]DocumentSymbol {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var roots = std.array_list.Managed(*Node).init(arena);
    var root = Node.init(arena, try arena.dupe(u8, ""), .null_, Range.create(0, 0, 0, 0), Range.create(0, 0, 0, 0), -1, null);
    var parent: *Node = &root;
    var definition_index: usize = 0;

    for (toc.entries) |*entry| {
        if (options.include_link_definitions) {
            while (definition_index < definitions.len and
                isBefore(definitions[definition_index].source_range.end, entry.section_range.start))
            {
                try appendDefinition(arena, parent, &definitions[definition_index]);
                definition_index += 1;
            }
        }

        while (parent != &root and @as(isize, @intCast(entry.level)) <= parent.level) {
            parent = parent.parent.?;
        }

        const name = try std.fmt.allocPrint(arena, "{s} {s}", .{
            try hashPrefix(arena, entry.level),
            entry.text,
        });
        const node = try arena.create(Node);
        node.* = Node.init(
            arena,
            name,
            .string,
            entry.section_range,
            entry.section_range,
            @intCast(entry.level),
            parent,
        );
        try parent.children.append(node);
        parent = node;
    }

    if (options.include_link_definitions) {
        while (definition_index < definitions.len) : (definition_index += 1) {
            try appendDefinition(arena, &root, &definitions[definition_index]);
        }
    }

    try roots.appendSlice(root.children.items);
    return materializeNodes(allocator, roots.items);
}

fn appendDefinition(arena: Allocator, parent: *Node, definition: *const LinkDefinition) !void {
    const name = try std.fmt.allocPrint(arena, "[{s}]", .{definition.label});
    const node = try arena.create(Node);
    node.* = Node.init(
        arena,
        name,
        .constant,
        definition.source_range,
        definition.label_range,
        0,
        parent,
    );
    try parent.children.append(node);
}

fn hashPrefix(arena: Allocator, level: usize) ![]const u8 {
    const value = try arena.alloc(u8, level);
    @memset(value, '#');
    return value;
}

fn materializeNodes(allocator: Allocator, nodes: []const *Node) Allocator.Error![]DocumentSymbol {
    const result = try allocator.alloc(DocumentSymbol, nodes.len);
    var built: usize = 0;
    errdefer {
        for (result[0..built]) |*symbol| symbol.deinit(allocator);
        allocator.free(result);
    }
    for (nodes, 0..) |node, index| {
        result[index] = try materializeNode(allocator, node);
        built = index + 1;
    }
    return result;
}

fn materializeNode(allocator: Allocator, node: *const Node) Allocator.Error!DocumentSymbol {
    const name = try allocator.dupe(u8, node.name);
    errdefer allocator.free(name);
    const children = try materializeNodes(allocator, node.children.items);
    return .{
        .name = name,
        .kind = node.kind,
        .range = node.range,
        .selection_range = node.selection_range,
        .children = children,
    };
}
