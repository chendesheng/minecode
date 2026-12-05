//! TUI-local stand-in for a language hover provider.
//!
//! VS Code receives hover contents from language extensions registered in the
//! language-feature registry. The TUI ships grammars but no extensions, so this
//! provider reports the word under the cursor and its language/token type. It
//! exercises the ported hover contribution; it is not upstream behavior and is
//! documented as TUI-specific in `README.md`.
//!
//! The fallback is registered for every language. Real language providers (the
//! workbench JSON client today) register for their documents alongside it, so
//! the hover controller composes their results with this fallback.
const ITextModel = @import("../../../common/model.zig").ITextModel;
const std = @import("std");
const Allocator = std.mem.Allocator;

const Position = @import("../../../common/core/position.zig").Position;
const Range = @import("../../../common/core/range.zig").Range;
const languages = @import("../../../common/languages.zig");
const Hover = languages.Hover;
const HoverProvider = languages.HoverProvider;
const IMarkdownString = languages.IMarkdownString;
const token_utils = @import("../../../common/tokens/lineTokens.zig");

pub const TuiHoverProvider = struct {
    allocator: Allocator,
    /// Results are consumed by the hover participant right after the call;
    /// the retained scratch arena keeps direct-provider tests leak-free.
    scratch: std.heap.ArenaAllocator,
    model: ?ITextModel = null,

    pub fn init(allocator: Allocator) TuiHoverProvider {
        return .{ .allocator = allocator, .scratch = std.heap.ArenaAllocator.init(allocator) };
    }

    pub fn deinit(self: *TuiHoverProvider) void {
        self.scratch.deinit();
    }

    pub fn interface(self: *TuiHoverProvider) HoverProvider {
        return .{ .context = self, .provide_hover = provideHover };
    }

    pub fn setModel(self: *TuiHoverProvider, model: ITextModel) void {
        self.model = model;
    }

    fn ownsModel(self: *TuiHoverProvider, model: ITextModel) bool {
        return self.model == null or self.model.?.eql(model);
    }

    pub fn provideHover(context: *anyopaque, model: ITextModel, position: Position, _: @import("../../../../base/common/cancellation.zig").CancellationToken, _: ?*const languages.HoverContext) anyerror!?Hover {
        const self: *TuiHoverProvider = @ptrCast(@alignCast(context));
        if (!self.ownsModel(model)) return null;
        _ = self.scratch.reset(.retain_capacity);
        return fallback(self.scratch.allocator(), model, position);
    }

    fn fallback(allocator: Allocator, model: ITextModel, position: Position) !?Hover {
        var word = model.getWordAtPosition(position) orelse return null;
        defer word.deinit();
        if (word.word.items.len == 0) return null;
        const language_id = model.getLanguageIdAtPosition(position.lineNumber, position.column);
        const token_type = token_utils.getStandardTokenTypeAtPosition(model, position) catch null;
        var details: std.ArrayList(u8) = .empty;
        defer details.deinit(allocator);
        if (language_id.len > 0) try details.appendSlice(allocator, language_id);
        if (token_type) |kind| {
            if (details.items.len > 0) try details.appendSlice(allocator, " · ");
            try details.appendSlice(allocator, @tagName(kind));
        }
        const value = try std.fmt.allocPrint(allocator, "**`{s}`**\n\n{s}", .{ word.word.items, details.items });
        const contents = try allocator.alloc(IMarkdownString, 1);
        contents[0] = .{ .value = value };
        return .{ .contents = contents, .range = Range.init(position.lineNumber, word.startColumn, position.lineNumber, word.endColumn) };
    }
};

test "tui hover provider: reports the word under the cursor" {
    const testing = std.testing;
    const TestModel = @import("../../../test/common/port/testSupport.zig").TestModel;

    var ctx = try TestModel.init(testing.allocator, "const value = 42;", "zig");
    defer ctx.deinit();

    var provider = TuiHoverProvider.init(testing.allocator);
    defer provider.deinit();

    const hover = try TuiHoverProvider.provideHover(&provider, ctx.model.interface(), Position.init(1, 7), .None, null);
    try testing.expect(hover != null);
    try testing.expect(hover.?.range != null);
    try testing.expectEqual(@as(usize, 7), hover.?.range.?.startColumn);
    try testing.expectEqual(@as(usize, 12), hover.?.range.?.endColumn);
    try testing.expect(std.mem.indexOf(u8, hover.?.contents[0].value, "value") != null);
    try testing.expect(std.mem.indexOf(u8, hover.?.contents[0].value, "zig") != null);

    // `getWordAtPosition` also matches at a word's end column, as upstream does.
    const at_word_end = try TuiHoverProvider.provideHover(&provider, ctx.model.interface(), Position.init(1, 6), .None, null);
    try testing.expect(at_word_end != null);
}
