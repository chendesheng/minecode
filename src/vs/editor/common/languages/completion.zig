// Port of the completion subset of `src/vs/editor/common/languages.ts`.
//
// Terminal adaptation: the provider returns plain data and allocates its
// result with the caller-supplied allocator. The suggest controller owns that
// allocator's lifetime and resets its arena after the completion session.

const std = @import("std");
const Allocator = std.mem.Allocator;
const ITextModel = @import("../model.zig").ITextModel;
const Position = @import("../core/position.zig").Position;
const Range = @import("../core/range.zig").Range;
const CancellationToken = @import("../../../base/common/cancellation.zig").CancellationToken;
const IDisposable = @import("../../../base/common/lifecycle.zig").IDisposable;
const standalone = @import("../standalone/standaloneEnums.zig");

pub const CompletionItemKind = standalone.CompletionItemKind;
pub const CompletionItemInsertTextRule = standalone.CompletionItemInsertTextRule;
pub const CompletionTriggerKind = standalone.CompletionTriggerKind;
pub const CompletionItemTag = standalone.CompletionItemTag;

pub const CompletionItemLabel = struct {
    label: []const u8,
    detail: ?[]const u8 = null,
    description: ?[]const u8 = null,
};

pub const TextEdit = struct {
    range: Range,
    new_text: []const u8,
};

/// `CompletionItem.command`: executed after the item is accepted.
pub const CompletionCommand = struct {
    id: []const u8,
    title: []const u8 = "",
    arguments: ?std.json.Value = null,
};

pub const CompletionItem = struct {
    label: []const u8,
    /// Extension that provided this item, used for command error attribution.
    extension_id: ?[]const u8 = null,
    cache_id: ?[2]u32 = null,
    structured_label: bool = false,
    label_detail: ?[]const u8 = null,
    label_description: ?[]const u8 = null,
    kind: CompletionItemKind = .Text,
    detail: ?[]const u8 = null,
    documentation: ?[]const u8 = null,
    documentation_is_markdown: bool = false,
    sort_text: ?[]const u8 = null,
    filter_text: ?[]const u8 = null,
    insert_text: []const u8,
    insert_text_rules: u32 = 0,
    // A simple range supplies both ends. InsertReplaceEdit can supply
    // a shorter insert end while sharing the same edit start.
    range: ?Range = null,
    insert_range: ?Range = null,
    additional_text_edits: []const TextEdit = &.{},
    commit_characters: []const []const u8 = &.{},
    preselect: bool = false,
    deprecated: bool = false,
    tags: u32 = 0,
    provider_index: usize = 0,
    resolved: bool = false,
    command: ?CompletionCommand = null,
};

pub const CompletionList = struct {
    items: []const CompletionItem = &.{},
    is_incomplete: bool = false,
    /// The provider owns the backing cache until this list is disposed.
    disposable: IDisposable = .none,

    pub fn dispose(self: CompletionList) void {
        self.disposable.dispose();
    }
};

pub const CompletionContext = struct {
    trigger_kind: CompletionTriggerKind = .Invoke,
    trigger_character: ?[]const u8 = null,
};

pub const CompletionRequest = struct {
    pub const Callback = *const fn (callback_context: *anyopaque, request_context: *anyopaque, result: anyerror!CompletionList) void;
    context: *anyopaque,
    /// Delivers the promise result on the window thread, possibly immediately.
    /// Cancellation prevents subsequent callbacks. Result storage belongs to
    /// the completion session allocator, including after request disposal.
    on_complete: *const fn (context: *anyopaque, callback_context: *anyopaque, callback: Callback) void,
    cancel: *const fn (context: *anyopaque) void,
};

pub const ResolveCompletionCallback = struct {
    context: *anyopaque,
    complete: *const fn (*anyopaque, anyerror!CompletionItem) void,
};

pub const CompletionItemProvider = struct {
    /// The snippet provider participates in every trigger-character group.
    is_snippet_provider: bool = false,
    request_resolve_completion_item: ?*const fn (*anyopaque, Allocator, ITextModel, CompletionItem, CancellationToken, ResolveCompletionCallback) anyerror!?IDisposable = null,
    context: *anyopaque,
    provide_completion_items: *const fn (
        context: *anyopaque,
        allocator: Allocator,
        model: ITextModel,
        position: Position,
        trigger: CompletionContext,
        token: CancellationToken,
    ) anyerror!CompletionList,
    trigger_characters: []const []const u8 = &.{},
    provide_completion_items_deferred: ?*const fn (
        context: *anyopaque,
        allocator: Allocator,
        model: ITextModel,
        position: Position,
        trigger: CompletionContext,
        token: CancellationToken,
    ) anyerror!?CompletionRequest = null,
    resolve_completion_item: ?*const fn (
        context: *anyopaque,
        allocator: Allocator,
        model: ITextModel,
        item: CompletionItem,
    ) anyerror!CompletionItem = null,
};
