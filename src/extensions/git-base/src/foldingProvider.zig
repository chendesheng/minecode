// Port of vscode/extensions/git-base/src/foldingProvider.ts.
// The editor provider interface uses one-based, inclusive line numbers.
const std = @import("std");
const languages = @import("../../../vs/editor/common/languages.zig");
const ITextModel = @import("../../../vs/editor/common/model.zig").ITextModel;
const CancellationToken = @import("../../../vs/base/common/cancellation.zig").CancellationToken;
const Range = languages.FoldingRange;

pub const GitCommitFoldingProvider = struct {
    pub fn interface(self: *@This()) languages.FoldingRangeProvider {
        return .{ .context = self, .id = "vscode.git-base", .provide_folding_ranges = provideFoldingRanges };
    }

    fn provideFoldingRanges(_: *anyopaque, a: std.mem.Allocator, model: ITextModel, token: CancellationToken) !?[]const Range {
        var ranges: std.ArrayList(Range) = .empty;
        errdefer ranges.deinit(a);
        const end = model.getLineCount();
        var block: ?Range = null;
        for (1..end + 1) |number| {
            if (token.isCancellationRequested()) return error.Canceled;
            const line = try model.getLineContent(number);
            defer line.deinit();
            const comment = std.mem.startsWith(u8, line.items, "#");
            const diff = std.mem.startsWith(u8, line.items, "diff --git ");
            if (block) |active| {
                if (diff or comment != (active.kind == .comment)) {
                    if (number - active.start > 1) try ranges.append(a, .{ .start = active.start, .end = number - 1, .kind = active.kind });
                    block = null;
                }
            }
            if (block == null and (comment or diff)) block = .{ .start = number, .end = end, .kind = if (comment) .comment else null };
        }
        if (block) |active| if (active.start < end) try ranges.append(a, active);
        return try ranges.toOwnedSlice(a);
    }
};
