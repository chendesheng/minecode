// Port of src/vs/workbench/contrib/snippets/browser/snippetCompletionProvider.ts.
// The suggest model scores candidates and the snippet session expands placeholders.
const ITextModel = @import("../../../../editor/common/model.zig").ITextModel;
const std = @import("std");
const Allocator = std.mem.Allocator;
const completion = @import("../../../../editor/common/languages/completion.zig");
const Position = @import("../../../../editor/common/core/position.zig").Position;
const Range = @import("../../../../editor/common/core/range.zig").Range;
const CancellationToken = @import("../../../../base/common/cancellation.zig").CancellationToken;
const wordStartColumn = @import("../../../../editor/contrib/suggest/browser/suggestModel.zig").wordStartColumn;

pub const SnippetCompletionProvider = struct {
    const Service = @import("snippets.zig").ISnippetsService;
    service: *Service,

    pub fn interface(self: SnippetCompletionProvider) completion.CompletionItemProvider {
        return .{ .context = self.service, .is_snippet_provider = true, .provide_completion_items = provide, .resolve_completion_item = resolve };
    }

    fn resolve(_: *anyopaque, allocator: Allocator, _: ITextModel, item: completion.CompletionItem) !completion.CompletionItem {
        const parser = @import("../../../../editor/contrib/snippet/browser/snippetParser.zig");
        const insert = try parser.asInsertText(allocator, item.insert_text);
        defer allocator.free(insert);
        var result = item;
        result.documentation = try std.fmt.allocPrint(allocator, "```\n{s}\n```", .{insert});
        result.documentation_is_markdown = true;
        return result;
    }

    fn provide(context: *anyopaque, allocator: Allocator, model: ITextModel, position: Position, trigger: completion.CompletionContext, token: CancellationToken) anyerror!completion.CompletionList {
        const service: *Service = @ptrCast(@alignCast(context));
        if (token.isCancellationRequested()) return .{};
        // Capture the line and trigger before loading files, as in
        // provideCompletionItems. The model can change while awaiting I/O.
        var line = try model.getLineContent(position.lineNumber);
        defer line.deinit();
        const trigger_character = if (trigger.trigger_character) |ch| try allocator.dupe(u8, ch) else null;
        defer if (trigger_character) |ch| allocator.free(ch);
        const snippets = try service.getSnippets(model.getLanguageId());
        if (token.isCancellationRequested() or snippets.len == 0) return .{};
        const cursor = position.column - 1;
        const word = wordStartColumn(line.items, position.column) - 1;
        var items: std.ArrayList(completion.CompletionItem) = .empty;
        for (snippets) |snippet| {
            if (trigger_character) |ch| {
                if (!std.ascii.startsWithIgnoreCase(snippet.label, ch)) continue;
            }
            // Include punctuation belonging to a prefix such as "#region".
            var start = cursor -| snippet.label.len;
            while (start < word and !std.ascii.startsWithIgnoreCase(snippet.label, line.items[start..cursor])) start += 1;
            if (start > word) start = word;
            const typed = line.items[start..cursor];
            var end = cursor;
            if (std.ascii.startsWithIgnoreCase(snippet.label, typed)) {
                const rest = snippet.label[typed.len..];
                if (std.ascii.startsWithIgnoreCase(line.items[cursor..], rest)) end += rest.len;
            }
            var item = snippet;
            // Suggest sessions outlive extension-point cache replacement.
            item.label = try allocator.dupe(u8, snippet.label);
            item.insert_text = try allocator.dupe(u8, snippet.insert_text);
            item.label_description = if (snippet.label_description) |value| try allocator.dupe(u8, value) else null;
            item.detail = if (snippet.detail) |value| try allocator.dupe(u8, value) else null;
            item.documentation = if (snippet.documentation) |value| try allocator.dupe(u8, value) else null;
            item.sort_text = if (snippet.sort_text) |value| try allocator.dupe(u8, value) else null;
            item.range = Range.init(position.lineNumber, start + 1, position.lineNumber, end + 1);
            try items.append(allocator, item);
        }
        return .{ .items = try items.toOwnedSlice(allocator) };
    }
};
