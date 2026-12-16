// Port of `src/vs/workbench/contrib/snippets/browser/snippets.ts`.
// Extension files are read synchronously and yield completion items.
// Enablement, usage tracking and resource filters remain unported.
const CompletionItem = @import("../../../../editor/common/languages/completion.zig").CompletionItem;
const instantiation = @import("../../../../platform/instantiation/common/instantiation.zig");

pub const snippets_service_id = instantiation.ServiceIdentifier(ISnippetsService, "snippetService");

pub fn getSnippetsService(accessor: instantiation.ServicesAccessor) !*ISnippetsService {
    return accessor.get(snippets_service_id);
}

pub const ISnippetsService = struct {
    context: *anyopaque,
    get_snippets: *const fn (*anyopaque, []const u8) anyerror![]const CompletionItem,

    /// Borrowed until the next extension update or service disposal.
    pub fn getSnippets(self: ISnippetsService, language: []const u8) ![]const CompletionItem {
        return self.get_snippets(self.context, language);
    }
};
