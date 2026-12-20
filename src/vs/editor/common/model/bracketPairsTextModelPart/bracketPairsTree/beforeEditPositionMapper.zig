// Port of `src/vs/editor/common/model/bracketPairsTextModelPart/bracketPairsTree/beforeEditPositionMapper.ts`.
const std = @import("std");
const Allocator = std.mem.Allocator;
const ArrayList = std.ArrayList;
const length_mod = @import("./length.zig");
const Length = length_mod.Length;

pub const TextEditInfo = struct {
    startOffset: Length,
    endOffset: Length,
    newLength: Length,

    pub fn init(startOffset: Length, endOffset: Length, newLength: Length) TextEditInfo {
        return .{ .startOffset = startOffset, .endOffset = endOffset, .newLength = newLength };
    }
};

const TL = struct { line: usize, column: usize };

fn toTL(length: Length) TL {
    return .{ .line = length_mod.lengthLineCount(length), .column = length_mod.lengthColumnCount(length) };
}

fn fromTL(value: TL) Length {
    return length_mod.toLength(value.line, value.column);
}

const EditCache = struct {
    offset: TL,
    endOffsetBefore: TL,
    endOffsetAfter: TL,
};

pub const BeforeEditPositionMapper = struct {
    inline_edit: [1]EditCache = undefined,
    inline_len: usize = 0,
    allocator: Allocator,
    edits: ?ArrayList(EditCache) = null,
    nextEditIdx: usize = 0,
    deltaOldToNewLineCount: isize = 0,
    deltaOldToNewColumnCount: isize = 0,
    deltaLineIdxInOld: isize = -1,

    /// Edits must be sorted by offset in ascending order.
    pub fn init(allocator: Allocator, edits: []const TextEditInfo) !BeforeEditPositionMapper {
        if (edits.len == 0) return .{ .allocator = allocator };
        if (edits.len == 1) {
            const edit = edits[0];
            return .{
                .allocator = allocator,
                .inline_edit = .{.{
                    .offset = toTL(edit.startOffset),
                    .endOffsetBefore = toTL(edit.endOffset),
                    .endOffsetAfter = toTL(length_mod.lengthAdd(edit.startOffset, edit.newLength)),
                }},
                .inline_len = 1,
            };
        }
        var cache = try ArrayList(EditCache).initCapacity(allocator, edits.len);
        errdefer cache.deinit(allocator);
        for (edits) |edit| {
            cache.appendAssumeCapacity(.{
                .offset = toTL(edit.startOffset),
                .endOffsetBefore = toTL(edit.endOffset),
                .endOffsetAfter = toTL(length_mod.lengthAdd(edit.startOffset, edit.newLength)),
            });
        }
        return .{ .allocator = allocator, .edits = cache };
    }

    pub fn deinit(self: *BeforeEditPositionMapper) void {
        if (self.edits) |*cache| cache.deinit(self.allocator);
    }

    fn editSlice(self: *const BeforeEditPositionMapper) []const EditCache {
        if (self.edits) |cache| return cache.items;
        return self.inline_edit[0..self.inline_len];
    }

    pub fn getOffsetBeforeChange(self: *BeforeEditPositionMapper, offset: Length) Length {
        self.adjustNextEdit(offset);
        return self.translateCurToOld(offset);
    }

    pub fn getDistanceToNextChange(self: *BeforeEditPositionMapper, offset: Length) ?Length {
        self.adjustNextEdit(offset);
        const slice = self.editSlice();
        if (self.nextEditIdx >= slice.len) return null;
        const nextEdit = slice[self.nextEditIdx];
        const nextChangeOffset = self.translateOldToCur(nextEdit.offset);
        return length_mod.lengthDiffNonNegative(offset, nextChangeOffset);
    }

    fn translateOldToCur(self: *BeforeEditPositionMapper, old: TL) Length {
        if (@as(isize, @intCast(old.line)) == self.deltaLineIdxInOld) {
            return fromTL(.{
                .line = @intCast(@as(isize, @intCast(old.line)) + self.deltaOldToNewLineCount),
                .column = @intCast(@as(isize, @intCast(old.column)) + self.deltaOldToNewColumnCount),
            });
        }
        return fromTL(.{
            .line = @intCast(@as(isize, @intCast(old.line)) + self.deltaOldToNewLineCount),
            .column = old.column,
        });
    }

    fn translateCurToOld(self: *BeforeEditPositionMapper, offset: Length) Length {
        const cur = toTL(offset);
        if (@as(isize, @intCast(cur.line)) - self.deltaOldToNewLineCount == self.deltaLineIdxInOld) {
            return fromTL(.{
                .line = @intCast(@as(isize, @intCast(cur.line)) - self.deltaOldToNewLineCount),
                .column = @intCast(@as(isize, @intCast(cur.column)) - self.deltaOldToNewColumnCount),
            });
        }
        return fromTL(.{
            .line = @intCast(@as(isize, @intCast(cur.line)) - self.deltaOldToNewLineCount),
            .column = cur.column,
        });
    }

    fn adjustNextEdit(self: *BeforeEditPositionMapper, offset: Length) void {
        const slice = self.editSlice();
        while (self.nextEditIdx < slice.len) {
            const nextEdit = slice[self.nextEditIdx];
            const nextEditEndOffsetInCur = self.translateOldToCur(nextEdit.endOffsetAfter);
            if (length_mod.lengthLessThanEqual(nextEditEndOffsetInCur, offset)) {
                self.nextEditIdx += 1;
                const endInCur = toTL(nextEditEndOffsetInCur);
                const endBeforeInCur = toTL(self.translateOldToCur(nextEdit.endOffsetBefore));
                const lineDelta: isize = @as(isize, @intCast(endInCur.line)) - @as(isize, @intCast(endBeforeInCur.line));
                self.deltaOldToNewLineCount += lineDelta;
                const previousColumnDelta: isize = if (self.deltaLineIdxInOld == @as(isize, @intCast(nextEdit.endOffsetBefore.line))) self.deltaOldToNewColumnCount else 0;
                const columnDelta: isize = @as(isize, @intCast(endInCur.column)) - @as(isize, @intCast(endBeforeInCur.column));
                self.deltaOldToNewColumnCount = previousColumnDelta + columnDelta;
                self.deltaLineIdxInOld = @intCast(nextEdit.endOffsetBefore.line);
            } else break;
        }
    }
};
