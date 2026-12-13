// Port of `vscode-json-languageservice/src/utils/sort.ts`.

const std = @import("std");
const support_sort = @import("language_support").sort;
const Allocator = std.mem.Allocator;
const jsonc = @import("../../../jsonc-parser/src/main.zig");
const types = @import("../jsonLanguageTypes.zig");
const TextDocument = @import("../textDocument.zig").TextDocument;
const ContentChange = @import("../textDocument.zig").ContentChange;
const format_util = @import("format.zig");
const pt = @import("propertyTree.zig");
const PropertyTree = pt.PropertyTree;
const Container = pt.Container;

pub fn sort(allocator: Allocator, document_to_sort: *TextDocument, formatting_options: types.SortOptions) ![]types.TextEdit {
    const options = types.FormattingOptions{
        .tab_size = formatting_options.tab_size,
        .insert_spaces = formatting_options.insert_spaces,
        .insert_final_newline = formatting_options.insert_final_newline,
        .keep_lines = false,
    };

    const initial_edits = try format_util.format(allocator, document_to_sort, options, null);
    defer {
        for (initial_edits) |*e| e.deinit(allocator);
        allocator.free(initial_edits);
    }
    const formatted_str = try TextDocument.applyEdits(allocator, document_to_sort, initial_edits);
    defer allocator.free(formatted_str);

    var formatted_doc = try TextDocument.create(allocator, "test://test.json", "json", 0, formatted_str);
    defer formatted_doc.deinit();

    var tree_arena = std.heap.ArenaAllocator.init(allocator);
    defer tree_arena.deinit();
    const json_property_tree = try findJsoncPropertyTree(tree_arena.allocator(), &formatted_doc);

    var sorted_doc = try sortJsoncDocument(allocator, tree_arena.allocator(), &formatted_doc, json_property_tree);
    defer sorted_doc.deinit();

    const final_edits = try format_util.format(allocator, &sorted_doc, options, null);
    defer {
        for (final_edits) |*e| e.deinit(allocator);
        allocator.free(final_edits);
    }
    const sorted_and_formatted = try TextDocument.applyEdits(allocator, &sorted_doc, final_edits);
    errdefer allocator.free(sorted_and_formatted);

    const out = try allocator.alloc(types.TextEdit, 1);
    out[0] = types.TextEdit.replace(
        types.Range.create(types.Position.create(0, 0), document_to_sort.positionAt(document_to_sort.getText().len)),
        sorted_and_formatted,
    );
    return out;
}

fn findJsoncPropertyTree(arena: Allocator, formatted_doc: *TextDocument) !*PropertyTree {
    const formatted_str = formatted_doc.getText();
    var sc = jsonc.createScanner(arena, formatted_str, false);
    defer sc.deinit();

    const root_tree = try PropertyTree.create(arena, "", null);
    var current_tree: ?*PropertyTree = root_tree;
    var current_property: ?*PropertyTree = root_tree;
    var last_property: ?*PropertyTree = root_tree;

    var last_token_line: u32 = 0;
    var number_of_chars_on_prev_lines: usize = 0;

    var last_non_trivia: ?jsonc.SyntaxKind = null;
    var second_to_last_non_trivia: ?jsonc.SyntaxKind = null;
    var line_of_last_non_trivia: ?u32 = null;
    var end_index_of_last_non_trivia: u32 = 0;

    var beginning_line_number: u32 = 0;
    var container_stack: std.ArrayListUnmanaged(Container) = .empty;

    var update_last_property_end = false;
    var update_beginning_line = false;

    while (true) {
        const token = sc.scan();
        if (token == .EOF) break;

        const token_start_line: u32 = @intCast(sc.getTokenStartLine());

        if (update_last_property_end and
            token != .LineBreakTrivia and token != .Trivia and
            token != .LineCommentTrivia and token != .BlockCommentTrivia and
            current_property != null and current_property.?.end_line_number == null)
        {
            const end_line = token_start_line;
            if (second_to_last_non_trivia == .CloseBraceToken or second_to_last_non_trivia == .CloseBracketToken) {
                if (last_property) |lp| lp.end_line_number = if (end_line > 0) end_line - 1 else 0;
            } else {
                if (current_property) |cp| cp.end_line_number = if (end_line > 0) end_line - 1 else 0;
            }
            beginning_line_number = end_line;
            update_last_property_end = false;
        }

        if (update_beginning_line and
            token != .LineBreakTrivia and token != .Trivia and
            token != .LineCommentTrivia and token != .BlockCommentTrivia)
        {
            beginning_line_number = token_start_line;
            update_beginning_line = false;
        }

        if (token_start_line != last_token_line) {
            var line = last_token_line;
            while (line < token_start_line) : (line += 1) {
                const line_len = formatted_doc.getTextRange(types.Range.create(types.Position.create(line, 0), types.Position.create(line + 1, 0))).len;
                number_of_chars_on_prev_lines += line_len;
            }
            last_token_line = token_start_line;
        }

        const top_container: ?Container = if (container_stack.items.len > 0) container_stack.items[container_stack.items.len - 1] else null;

        switch (token) {
            .StringLiteral => {
                if (last_non_trivia == null or
                    last_non_trivia == .OpenBraceToken or
                    (last_non_trivia == .CommaToken and top_container == .object))
                {
                    if (current_tree) |ct| {
                        const child = try PropertyTree.create(arena, sc.getTokenValue(), beginning_line_number);
                        last_property = current_property;
                        current_property = try ct.addChildProperty(arena, child);
                    }
                }
            },
            .OpenBracketToken => {
                if (root_tree.beginning_line_number == null) {
                    root_tree.beginning_line_number = token_start_line;
                }
                if (top_container == .object) {
                    current_tree = current_property;
                } else if (top_container == .array) {
                    if (current_tree) |ct| {
                        const child = try PropertyTree.create(arena, sc.getTokenValue(), beginning_line_number);
                        child.no_key_name = true;
                        last_property = current_property;
                        current_property = try ct.addChildProperty(arena, child);
                        current_tree = current_property;
                    }
                }
                try container_stack.append(arena, .array);
                if (current_property) |cp| cp.type = .array;
                beginning_line_number = token_start_line + 1;
            },
            .OpenBraceToken => {
                if (root_tree.beginning_line_number == null) {
                    root_tree.beginning_line_number = token_start_line;
                } else if (top_container == .array) {
                    if (current_tree) |ct| {
                        const child = try PropertyTree.create(arena, sc.getTokenValue(), beginning_line_number);
                        child.no_key_name = true;
                        last_property = current_property;
                        current_property = try ct.addChildProperty(arena, child);
                    }
                }
                if (current_property) |cp| cp.type = .object;
                try container_stack.append(arena, .object);
                current_tree = current_property;
                beginning_line_number = token_start_line + 1;
            },
            .CloseBracketToken => {
                const end_line = token_start_line;
                _ = container_stack.pop();
                if (current_property != null and current_property.?.end_line_number == null and
                    (last_non_trivia == .CloseBraceToken or last_non_trivia == .CloseBracketToken))
                {
                    const cp = current_property.?;
                    cp.end_line_number = if (end_line > 0) end_line - 1 else 0;
                    cp.last_property = true;
                    cp.line_where_to_add_comma = line_of_last_non_trivia;
                    cp.index_where_to_add_comma = end_index_of_last_non_trivia;
                    last_property = cp;
                    current_property = cp.parent;
                    current_tree = current_property;
                }
                root_tree.end_line_number = end_line;
                beginning_line_number = end_line + 1;
            },
            .CloseBraceToken => {
                const end_line = token_start_line;
                _ = container_stack.pop();
                if (last_non_trivia != .OpenBraceToken) {
                    if (current_property) |cp| {
                        if (cp.end_line_number == null) {
                            cp.end_line_number = if (end_line > 0) end_line - 1 else 0;
                            cp.last_property = true;
                            cp.line_where_to_add_comma = line_of_last_non_trivia;
                            cp.index_where_to_add_comma = end_index_of_last_non_trivia;
                        }
                        last_property = cp;
                        current_property = cp.parent;
                        current_tree = current_property;
                    }
                }
                root_tree.end_line_number = token_start_line;
                beginning_line_number = end_line + 1;
            },
            .CommaToken => {
                const end_line = token_start_line;
                if (current_property != null and current_property.?.end_line_number == null and
                    (top_container == .object or
                        (top_container == .array and (last_non_trivia == .CloseBraceToken or last_non_trivia == .CloseBracketToken))))
                {
                    const cp = current_property.?;
                    cp.end_line_number = end_line;
                    cp.comma_index = @intCast(sc.getTokenOffset() - number_of_chars_on_prev_lines);
                    cp.comma_line = end_line;
                }
                if (last_non_trivia == .CloseBraceToken or last_non_trivia == .CloseBracketToken) {
                    last_property = current_property;
                    current_property = if (current_property) |cp| cp.parent else null;
                    current_tree = current_property;
                }
                beginning_line_number = end_line + 1;
            },
            .BlockCommentTrivia => {
                if (last_non_trivia == .CommaToken and line_of_last_non_trivia == token_start_line and
                    ((top_container == .array and (second_to_last_non_trivia == .CloseBraceToken or second_to_last_non_trivia == .CloseBracketToken)) or
                        top_container == .object))
                {
                    if (current_property) |cp| cp.end_line_number = null;
                    update_last_property_end = true;
                }
                if ((last_non_trivia == .OpenBraceToken or last_non_trivia == .OpenBracketToken) and
                    line_of_last_non_trivia == token_start_line)
                {
                    update_beginning_line = true;
                }
            },
            else => {},
        }

        if (token != .LineBreakTrivia and token != .BlockCommentTrivia and token != .LineCommentTrivia and token != .Trivia) {
            second_to_last_non_trivia = last_non_trivia;
            last_non_trivia = token;
            line_of_last_non_trivia = token_start_line;
            end_index_of_last_non_trivia = @intCast(sc.getTokenOffset() + sc.getTokenLength() - number_of_chars_on_prev_lines);
        }
    }

    return root_tree;
}

const SortingRange = struct {
    beginning_line_number: u32,
    property_tree_array: []*PropertyTree,
};

fn sortJsoncDocument(allocator: Allocator, arena: Allocator, json_doc: *TextDocument, property_tree: *PropertyTree) !TextDocument {
    var sorted_doc = try TextDocument.create(allocator, "test://test.json", "json", 0, json_doc.getText());
    errdefer sorted_doc.deinit();

    if (property_tree.children_properties.items.len == 0) {
        return sorted_doc;
    }

    var queue: std.ArrayListUnmanaged(SortingRange) = .empty;
    try updateSortingQueue(arena, &queue, property_tree, property_tree.beginning_line_number orelse 0);

    var scratch: std.ArrayListUnmanaged(u8) = .empty;
    defer scratch.deinit(allocator);

    var head: usize = 0;
    while (head < queue.items.len) : (head += 1) {
        const data_to_sort = queue.items[head];
        const arr = data_to_sort.property_tree_array;
        var beginning_line = data_to_sort.beginning_line_number;

        for (arr, 0..) |prop, i| {
            const prop_begin = prop.beginning_line_number orelse continue;
            const prop_end = prop.end_line_number orelse continue;
            const prop_start_off = json_doc.offsetAt(types.Position.create(prop_begin, 0));
            const prop_end_off = json_doc.offsetAt(types.Position.create(prop_end + 1, 0));
            const content_to_replace = json_doc.getText()[prop_start_off..prop_end_off];
            var replacement: []const u8 = content_to_replace;

            if (prop.last_property and i + 1 != arr.len) {
                if (prop.line_where_to_add_comma != null and prop.index_where_to_add_comma != null) {
                    const abs_off = json_doc.offsetAt(types.Position.create(prop.line_where_to_add_comma.?, prop.index_where_to_add_comma.?));
                    const rel = @min(abs_off -| prop_start_off, content_to_replace.len);
                    scratch.clearRetainingCapacity();
                    try scratch.ensureUnusedCapacity(allocator, content_to_replace.len + 1);
                    scratch.appendSliceAssumeCapacity(content_to_replace[0..rel]);
                    scratch.appendAssumeCapacity(',');
                    scratch.appendSliceAssumeCapacity(content_to_replace[rel..]);
                    replacement = scratch.items;
                }
            } else if (!prop.last_property and i + 1 == arr.len) {
                if (prop.comma_line != null and prop.comma_index != null) {
                    const abs_off = json_doc.offsetAt(types.Position.create(prop.comma_line.?, prop.comma_index.?));
                    const rel = @min(abs_off -| prop_start_off, content_to_replace.len);
                    const rel_end = @min(rel + 1, content_to_replace.len);
                    scratch.clearRetainingCapacity();
                    try scratch.ensureUnusedCapacity(allocator, content_to_replace.len);
                    scratch.appendSliceAssumeCapacity(content_to_replace[0..rel]);
                    scratch.appendSliceAssumeCapacity(content_to_replace[rel_end..]);
                    replacement = scratch.items;
                }
            }

            const length = prop_end - prop_begin + 1;
            try sorted_doc.update(&.{.{
                .range = types.Range.create(types.Position.create(beginning_line, 0), types.Position.create(beginning_line + length, 0)),
                .text = replacement,
            }}, 1);
            try updateSortingQueue(arena, &queue, prop, beginning_line);
            beginning_line += length;
        }
    }

    return sorted_doc;
}

/// Locale-like case-insensitive-first tie-broken comparison matching JS
/// `a.localeCompare(b)` for ASCII/UTF-8 property keys (lowercase before
/// uppercase on equal letters, matching ICU/en-US default collation).
fn localeCompare(a: []const u8, b: []const u8) bool {
    const min_len = @min(a.len, b.len);
    for (0..min_len) |i| {
        const la = std.ascii.toLower(a[i]);
        const lb = std.ascii.toLower(b[i]);
        if (la != lb) return la < lb;
    }
    if (a.len != b.len) return a.len < b.len;
    // Tie-break: lowercase comes before uppercase in en-US localeCompare ('a' < 'A')
    for (0..min_len) |i| {
        if (a[i] != b[i]) {
            const a_lower = std.ascii.isLower(a[i]);
            const b_lower = std.ascii.isLower(b[i]);
            if (a_lower != b_lower) return a_lower;
            return a[i] < b[i];
        }
    }
    return false;
}

fn sortProperties(properties: []*PropertyTree) void {
    support_sort.stable(*PropertyTree, properties, {}, struct {
        fn lessThan(_: void, a: *PropertyTree, b: *PropertyTree) bool {
            return localeCompare(a.property_name, b.property_name);
        }
    }.lessThan);
}

fn updateSortingQueue(arena: Allocator, queue: *std.ArrayListUnmanaged(SortingRange), property_tree: *PropertyTree, beginning_line: u32) Allocator.Error!void {
    if (property_tree.children_properties.items.len == 0) return;
    if (property_tree.type == .object) {
        var min_begin: u32 = std.math.maxInt(u32);
        for (property_tree.children_properties.items) |child| {
            if (child.beginning_line_number) |b| {
                if (b < min_begin) min_begin = b;
            }
        }
        const tree_begin = property_tree.beginning_line_number orelse 0;
        const diff = if (min_begin >= tree_begin) min_begin - tree_begin else 0;
        sortProperties(property_tree.children_properties.items);
        try queue.append(arena, .{
            .beginning_line_number = beginning_line + diff,
            .property_tree_array = property_tree.children_properties.items,
        });
    } else if (property_tree.type == .array) {
        try updateSortingQueueForArrayProperties(arena, queue, property_tree, beginning_line);
    }
}

fn updateSortingQueueForArrayProperties(arena: Allocator, queue: *std.ArrayListUnmanaged(SortingRange), property_tree: *PropertyTree, beginning_line: u32) Allocator.Error!void {
    const parent_begin = property_tree.beginning_line_number orelse 0;
    for (property_tree.children_properties.items) |sub| {
        const sub_begin = sub.beginning_line_number orelse continue;
        if (sub.type == .object) {
            if (sub.children_properties.items.len == 0) continue;
            var min_begin: u32 = std.math.maxInt(u32);
            for (sub.children_properties.items) |child| {
                if (child.beginning_line_number) |b| {
                    if (b < min_begin) min_begin = b;
                }
            }
            const diff = if (min_begin >= sub_begin) min_begin - sub_begin else 0;
            sortProperties(sub.children_properties.items);
            try queue.append(arena, .{
                .beginning_line_number = beginning_line + (sub_begin - parent_begin) + diff,
                .property_tree_array = sub.children_properties.items,
            });
        } else if (sub.type == .array) {
            try updateSortingQueueForArrayProperties(arena, queue, sub, beginning_line + (sub_begin - parent_begin));
        }
    }
}
