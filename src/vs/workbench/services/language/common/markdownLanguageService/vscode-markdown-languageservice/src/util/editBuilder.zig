// Port of `vscode-markdown-languageservice/src/util/editBuilder.ts`.
//
// Native adaptation: edits are returned as owned plain data instead of LSP
// objects. `finish` copies every string into the allocator passed to `init`,
// so the builder can be released immediately and the caller owns the result
// through `WorkspaceEdit.deinit`. Document text edits keep the upstream
// "first edit for a resource determines its position" insertion order, and
// file renames are kept in a separate ordered list like upstream's
// `documentChanges` textual-then-rename split.

const std = @import("std");
const Allocator = std.mem.Allocator;
const uri_mod = @import("uri.zig");
const URI = uri_mod.URI;
const Range = @import("../types/range.zig").Range;

pub const TextEdit = struct {
    range: Range,
    new_text: []const u8,
};

pub const TextDocumentEdit = struct {
    uri: []const u8,
    edits: []TextEdit,
};

pub const RenameFile = struct {
    old_uri: []const u8,
    new_uri: []const u8,
};

/// Owned `lsp.WorkspaceEdit` equivalent. `deinit` releases every slice and
/// string allocated by `Builder.finish`.
pub const WorkspaceEdit = struct {
    allocator: Allocator,
    document_edits: []TextDocumentEdit = &.{},
    file_renames: []RenameFile = &.{},

    pub fn deinit(self: *WorkspaceEdit) void {
        for (self.document_edits) |*document| {
            for (document.edits) |*text_edit| {
                if (text_edit.new_text.len > 0) self.allocator.free(text_edit.new_text);
            }
            if (document.edits.len > 0) self.allocator.free(document.edits);
            if (document.uri.len > 0) self.allocator.free(document.uri);
        }
        if (self.document_edits.len > 0) self.allocator.free(self.document_edits);
        for (self.file_renames) |*rename| {
            if (rename.old_uri.len > 0) self.allocator.free(rename.old_uri);
            if (rename.new_uri.len > 0) self.allocator.free(rename.new_uri);
        }
        if (self.file_renames.len > 0) self.allocator.free(self.file_renames);
        self.* = undefined;
    }
};

const Group = struct {
    uri: []const u8,
    edits: std.ArrayListUnmanaged(TextEdit) = .empty,
};

const PendingRename = struct {
    old_uri: []const u8,
    new_uri: []const u8,
};

/// Port of `WorkspaceEditBuilder`.
pub const Builder = struct {
    allocator: Allocator,
    arena: std.heap.ArenaAllocator,
    groups: std.ArrayListUnmanaged(Group) = .empty,
    group_index: std.StringHashMapUnmanaged(usize) = .empty,
    renames: std.ArrayListUnmanaged(PendingRename) = .empty,

    pub fn init(allocator: Allocator) Builder {
        return .{ .allocator = allocator, .arena = std.heap.ArenaAllocator.init(allocator) };
    }

    pub fn deinit(self: *Builder) void {
        self.arena.deinit();
    }

    pub fn replace(self: *Builder, resource: URI, range: Range, new_text: []const u8) !void {
        const arena = self.arena.allocator();
        const uri_text = try resource.withoutFragment().toString(arena);
        const index = if (self.group_index.get(uri_text)) |existing|
            existing
        else blk: {
            const next = self.groups.items.len;
            try self.groups.append(arena, .{ .uri = uri_text });
            try self.group_index.put(arena, uri_text, next);
            break :blk next;
        };
        try self.groups.items[index].edits.append(arena, .{
            .range = range,
            .new_text = try arena.dupe(u8, new_text),
        });
    }

    pub fn renameFile(self: *Builder, old_uri: URI, new_uri: URI) !void {
        const arena = self.arena.allocator();
        try self.renames.append(arena, .{
            .old_uri = try old_uri.withoutFragment().toString(arena),
            .new_uri = try new_uri.withoutFragment().toString(arena),
        });
    }

    pub fn finish(self: *Builder) !WorkspaceEdit {
        const allocator = self.allocator;
        const document_edits = try allocator.alloc(TextDocumentEdit, self.groups.items.len);
        const file_renames = allocator.alloc(RenameFile, self.renames.items.len) catch |err| {
            allocator.free(document_edits);
            return err;
        };
        var edit = WorkspaceEdit{
            .allocator = allocator,
            .document_edits = document_edits,
            .file_renames = file_renames,
        };
        errdefer edit.deinit();
        for (edit.document_edits) |*document| document.* = .{ .uri = "", .edits = &.{} };
        for (edit.file_renames) |*rename| rename.* = .{ .old_uri = "", .new_uri = "" };

        for (self.groups.items, 0..) |group, index| {
            const document = &edit.document_edits[index];
            document.uri = try allocator.dupe(u8, group.uri);
            document.edits = try allocator.alloc(TextEdit, group.edits.items.len);
            for (document.edits) |*text_edit| {
                text_edit.* = .{ .range = Range.create(0, 0, 0, 0), .new_text = "" };
            }
            for (group.edits.items, 0..) |text_edit, edit_index| {
                document.edits[edit_index] = .{
                    .range = text_edit.range,
                    .new_text = try allocator.dupe(u8, text_edit.new_text),
                };
            }
        }

        for (self.renames.items, 0..) |rename, index| {
            edit.file_renames[index].old_uri = try allocator.dupe(u8, rename.old_uri);
            edit.file_renames[index].new_uri = try allocator.dupe(u8, rename.new_uri);
        }
        return edit;
    }
};

const testing = @import("std").testing;

test "edit builder: groups edits by resource and keeps insertion order" {
    const allocator = testing.allocator;
    var builder = Builder.init(allocator);
    defer builder.deinit();

    const doc = URI{ .scheme = "file", .path = "/workspace/doc.md" };
    const other = URI{ .scheme = "file", .path = "/workspace/other.md" };
    try builder.replace(doc, Range.create(0, 1, 0, 2), "a");
    try builder.replace(other, Range.create(1, 1, 1, 2), "b");
    try builder.replace(doc, Range.create(2, 0, 2, 1), "c");
    try builder.renameFile(doc, other);

    var edit = try builder.finish();
    defer edit.deinit();
    try testing.expectEqual(@as(usize, 2), edit.document_edits.len);
    try testing.expectEqualStrings("file:///workspace/doc.md", edit.document_edits[0].uri);
    try testing.expectEqual(@as(usize, 2), edit.document_edits[0].edits.len);
    try testing.expectEqualStrings("a", edit.document_edits[0].edits[0].new_text);
    try testing.expectEqualStrings("c", edit.document_edits[0].edits[1].new_text);
    try testing.expectEqual(@as(usize, 1), edit.file_renames.len);
}
