// Port of `src/vs/editor/common/services/editorWebWorker.ts`.
// The full-range computeMoreMinimalEdits path serves virtual-document updates.
// Immutable worker snapshots use UTF-8 byte offsets, as does the native model.
const std = @import("std");
const diff = @import("../../../base/common/diff/diff.zig");
const eol_counter = @import("../core/misc/eolCounter.zig");
const Allocator = std.mem.Allocator;

const diff_limit = 100_000;

pub const MinimalEdits = struct {
    text: []u8,
    changes: []diff.DiffChange,

    pub fn deinit(self: MinimalEdits, allocator: Allocator) void {
        allocator.free(self.text);
        allocator.free(self.changes);
    }
};

fn utf16Length(text: []const u8) usize {
    var length: usize = 0;
    for (text) |byte| {
        if (byte & 0xc0 != 0x80) length += if (byte >= 0xf0) @as(usize, 2) else 1;
    }
    return length;
}

fn splitsEol(text: []const u8, offset: usize) bool {
    return offset > 0 and offset < text.len and text[offset - 1] == '\r' and text[offset] == '\n';
}

fn wholeEdit(allocator: Allocator, original: []const u8, text: []u8) !MinimalEdits {
    const changes = try allocator.alloc(diff.DiffChange, 1);
    changes[0] = diff.DiffChange.init(0, @intCast(original.len), 0, @intCast(text.len));
    return .{ .text = text, .changes = changes };
}

pub fn computeMoreMinimalEdits(allocator: Allocator, original: []const u8, value: []const u8, eol: eol_counter.EOL, pretty: bool) !MinimalEdits {
    var normalized: std.ArrayList(u8) = .empty;
    defer normalized.deinit(allocator);
    try normalized.appendSlice(allocator, value);
    try eol_counter.replaceEOL(allocator, &normalized, eol);
    const text = try normalized.toOwnedSlice(allocator);
    errdefer allocator.free(text);
    if (std.mem.eql(u8, original, text)) return .{ .text = text, .changes = try allocator.alloc(diff.DiffChange, 0) };
    if (@max(utf16Length(original), utf16Length(text)) > diff_limit) return wholeEdit(allocator, original, text);
    const changes = try diff.stringDiff(allocator, original, text, pretty);
    // The native model cannot address the middle of a CRLF. As with upstream's
    // surrogate-boundary fallback, keep the original edit in this case.
    for (changes) |change| {
        if (splitsEol(original, @intCast(change.originalStart)) or splitsEol(original, @intCast(change.getOriginalEnd())) or
            splitsEol(text, @intCast(change.modifiedStart)) or splitsEol(text, @intCast(change.getModifiedEnd())))
        {
            allocator.free(changes);
            return wholeEdit(allocator, original, text);
        }
    }
    return .{ .text = text, .changes = changes };
}

const ITextModel = @import("../model.zig").ITextModel;
const section = @import("findSectionHeaders.zig");
const unicode = @import("unicodeTextModelHighlighter.zig");
const colors = @import("../languages/defaultDocumentColorsComputer.zig");
const String = @import("../../../base/common/strings.zig").String;

/// The window scheduler serializes model access. Borrow only the requested
/// lines for one search, including viewport searches in very large documents.
const Lines = struct {
    model: ITextModel,
    lines: std.AutoHashMapUnmanaged(usize, String) = .empty,
    allocator: Allocator,
    failure: ?anyerror = null,
    fn deinit(self: *@This()) void {
        var it = self.lines.valueIterator();
        while (it.next()) |line| line.deinit();
        self.lines.deinit(self.allocator);
    }
    fn count(ctx: *anyopaque) usize {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        return self.model.getLineCount();
    }
    fn content(ctx: *anyopaque, n: usize) []const u8 {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        if (self.failure != null) return "";
        if (self.lines.get(n)) |s| return s.items;
        const line = self.model.getLineContent(n) catch |err| {
            self.failure = err;
            return "";
        };
        self.lines.put(self.allocator, n, line) catch |err| {
            self.failure = err;
            line.deinit();
            return "";
        };
        return line.items;
    }
};
pub fn findSectionHeaders(a: Allocator, model: ITextModel, options: section.FindSectionHeaderOptions) ![]section.SectionHeader {
    var lines = Lines{ .allocator = a, .model = model };
    defer lines.deinit();
    const headers = try section.findSectionHeaders(a, .{ .context = &lines, .getLineCount = Lines.count, .getLineContent = Lines.content }, &options);
    if (lines.failure) |err| {
        section.freeSectionHeaders(a, headers);
        return err;
    }
    return headers;
}
pub fn computeUnicodeHighlights(a: Allocator, io: std.Io, model: ITextModel, options: unicode.UnicodeHighlighterOptions, range: ?@import("../core/range.zig").Range) !unicode.IUnicodeHighlightsResult {
    var lines = Lines{ .allocator = a, .model = model };
    defer lines.deinit();
    var result = try unicode.UnicodeTextModelHighlighter.computeUnicodeHighlights(a, io, .{ .context = &lines, .getLineCount = Lines.count, .getLineContent = Lines.content }, options, range);
    if (lines.failure) |err| {
        result.deinit();
        return err;
    }
    return result;
}
pub fn computeDefaultDocumentColors(a: Allocator, model: ITextModel) ![]const @import("../languages.zig").IColorInformation {
    const Target = struct {
        fn getValue(ctx: *anyopaque, allocator: Allocator) ![]u8 {
            const m: *const ITextModel = @ptrCast(@alignCast(ctx));
            const text = try m.getValue(null, false);
            defer text.deinit();
            return allocator.dupe(u8, text.items);
        }
        fn positionAt(ctx: *anyopaque, offset: usize) @import("../core/position.zig").Position {
            const m: *const ITextModel = @ptrCast(@alignCast(ctx));
            return m.getPositionAt(offset);
        }
    };
    var target = model;
    var values = try colors.computeDefaultDocumentColors(a, .{ .context = &target, .getValue = Target.getValue, .positionAt = Target.positionAt });
    return values.toOwnedSlice(a);
}
