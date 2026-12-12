// Port of `vscode-json-languageservice/src/services/jsonHover.ts`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const types = @import("../jsonLanguageTypes.zig");
const schema_mod = @import("../jsonSchema.zig");
const parser = @import("../parser/jsonParser.zig");
const schema_service_mod = @import("jsonSchemaService.zig");
const contrib_mod = @import("../jsonContributions.zig");
const TextDocument = @import("../textDocument.zig").TextDocument;

const Hover = types.Hover;
const MarkupContent = types.MarkupContent;
const Position = types.Position;
const Range = types.Range;
const JSONSchemaService = schema_service_mod.JSONSchemaService;
const JSONWorkerContribution = contrib_mod.JSONWorkerContribution;

pub const JSONHover = struct {
    schema_service: *JSONSchemaService,
    contributions: []const JSONWorkerContribution = &.{},

    pub fn init(schema_service: *JSONSchemaService, contributions: []const JSONWorkerContribution) JSONHover {
        return .{
            .schema_service = schema_service,
            .contributions = contributions,
        };
    }

    pub fn doHover(self: *JSONHover, allocator: Allocator, document: *TextDocument, position: Position, doc: *const parser.JSONDocument) Allocator.Error!?Hover {
        const offset = document.offsetAt(position);
        var node = doc.getNodeFromOffset(offset, false) orelse return null;
        if ((node.type == .object or node.type == .array) and offset > node.offset + 1 and offset + 1 < node.offset + node.length) {
            return null;
        }
        const hover_range_node = node;

        if (node.type == .string) {
            if (node.parent) |parent| {
                if (parent.type == .property and parent.keyNode() == node) {
                    node = parent.valueNode() orelse return null;
                }
            }
        }

        const hover_range = Range.create(
            document.positionAt(hover_range_node.offset),
            document.positionAt(hover_range_node.offset + hover_range_node.length),
        );

        const location = try parser.getNodePath(allocator, node);
        defer {
            for (location) |seg| {
                if (seg == .property) allocator.free(seg.property);
            }
            allocator.free(location);
        }

        var ci = self.contributions.len;
        while (ci > 0) {
            ci -= 1;
            const c = self.contributions[ci];
            if (c.getInfoContributionFn) |f| {
                const items = try f(c.context, allocator, document.uri, location);
                if (items.len > 0) {
                    return Hover{
                        .contents = items,
                        .range = hover_range,
                    };
                }
                allocator.free(items);
            }
        }

        const resolved = (try self.schema_service.getSchemaForResource(document.uri, doc)) orelse return null;

        const matching = try doc.getMatchingSchemasWithCache(
            allocator,
            resolved.schema,
            node.offset,
            null,
            if (resolved.active_vocabularies) |*v| v else null,
            &self.schema_service.regex_cache,
        );
        defer allocator.free(matching);

        var scratch = std.heap.ArenaAllocator.init(allocator);
        defer scratch.deinit();
        const sa = scratch.allocator();

        var title: ?[]const u8 = null;
        var markdown_description: ?[]const u8 = null;
        var markdown_enum_desc: ?[]const u8 = null;
        var enum_value_str: ?[]const u8 = null;

        for (matching) |m| {
            if (m.node != node or m.inverted) continue;
            const s = m.schema;
            if (title == null) title = s.getString("title");
            if (markdown_description == null) {
                if (s.getString("markdownDescription")) |md| {
                    markdown_description = md;
                } else if (s.getString("description")) |d| {
                    markdown_description = try toMarkdown(sa, d);
                }
            }
            if (s.getArray("enum")) |enum_arr| {
                var found_idx: ?usize = null;
                for (enum_arr, 0..) |ev, idx| {
                    if (parser.schemaValueEqlAstNode(ev, node)) {
                        found_idx = idx;
                        break;
                    }
                }
                if (found_idx) |idx| {
                    if (s.getArray("markdownEnumDescriptions")) |med| {
                        if (idx < med.len and med[idx] == .string) {
                            markdown_enum_desc = med[idx].string;
                        }
                    } else if (s.getArray("enumDescriptions")) |ed| {
                        if (idx < ed.len and ed[idx] == .string) {
                            markdown_enum_desc = try toMarkdown(sa, ed[idx].string);
                        }
                    }
                    if (markdown_enum_desc != null) {
                        const ev = enum_arr[idx];
                        enum_value_str = if (ev == .string) ev.string else try schema_mod.stringifySchemaValue(sa, ev);
                    }
                }
            }
        }

        var out: std.ArrayListUnmanaged(u8) = .empty;
        errdefer out.deinit(allocator);

        if (title) |t| {
            const md_title = try toMarkdown(sa, t);
            try out.appendSlice(allocator, md_title);
        }
        if (markdown_description) |md| {
            if (out.items.len > 0) try out.appendSlice(allocator, "\n\n");
            try out.appendSlice(allocator, md);
        }
        if (markdown_enum_desc) |med| {
            if (out.items.len > 0) try out.appendSlice(allocator, "\n\n");
            const code_block = try toMarkdownCodeBlock(sa, enum_value_str orelse "");
            try out.append(allocator, '`');
            try out.appendSlice(allocator, code_block);
            try out.appendSlice(allocator, "`: ");
            try out.appendSlice(allocator, med);
        }

        const contents = try allocator.alloc(MarkupContent, 1);
        errdefer allocator.free(contents);
        contents[0] = .{
            .kind = .markdown,
            .value = try out.toOwnedSlice(allocator),
        };
        return Hover{
            .contents = contents,
            .range = hover_range,
        };
    }
};

pub fn toMarkdown(allocator: Allocator, plain: []const u8) Allocator.Error![]u8 {
    const trimmed = std.mem.trim(u8, plain, " \t\r\n");
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(allocator);

    var at_line_start = true;
    var i: usize = 0;
    while (i < trimmed.len) {
        const ch = trimmed[i];
        if (ch == '\n') {
            try out.appendSlice(allocator, "\\\n");
            at_line_start = true;
            i += 1;
            continue;
        }
        if (ch == ' ') {
            var count: usize = 0;
            while (i + count < trimmed.len and trimmed[i + count] == ' ') count += 1;
            if (at_line_start) {
                for (0..count) |_| try out.appendSlice(allocator, "&nbsp;");
            } else if (count >= 2) {
                try out.append(allocator, ' ');
                for (0..count - 1) |_| try out.appendSlice(allocator, "&nbsp;");
            } else {
                try out.append(allocator, ' ');
            }
            at_line_start = false;
            i += count;
            continue;
        }
        if (ch == '\t') {
            var count: usize = 0;
            while (i + count < trimmed.len and trimmed[i + count] == '\t') count += 1;
            for (0..count * 4) |_| try out.appendSlice(allocator, "&nbsp;");
            at_line_start = false;
            i += count;
            continue;
        }
        at_line_start = false;
        switch (ch) {
            '\\', '`', '*', '_', '{', '}', '[', ']', '(', ')', '<', '>', '#', '+', '-', '.', '!' => {
                try out.append(allocator, '\\');
                try out.append(allocator, ch);
            },
            else => try out.append(allocator, ch),
        }
        i += 1;
    }
    return out.toOwnedSlice(allocator);
}

fn toMarkdownCodeBlock(allocator: Allocator, content: []const u8) Allocator.Error![]u8 {
    if (std.mem.indexOfScalar(u8, content, '`') != null) {
        return std.mem.concat(allocator, u8, &.{ "`` ", content, " ``" });
    }
    return allocator.dupe(u8, content);
}
