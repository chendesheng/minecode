// Native in-process Markdown language client and worker runtime.
//
// Replaces the Node language-server process used by
// `vscode/extensions/markdown-language-features` with a lazily-started
// `ui.Worker` thread. Main posts FIFO document commands and typed requests;
// the worker owns immutable document versions, the parse/TOC/definition cache
// and computes symbol/folding results away from the window thread.
//
// Threading & ownership invariants:
// - the worker owns a thread-local `WorkerIo` at a stable address and never
//   schedules on the workbench's shared `worker_io`;
// - full document buffers cross as `ui.Transfer(OwnedTextBuffer)`; incremental
//   edits carry UTF-8 byte offsets and owned replacement text;
// - responses own their symbols/ranges until the window dispatcher converts
//   them; every error or late response releases its payload;
// - shutdown posts `.shutdown`, the pump returns to the worker root, teardown
//   frees server state, and main joins the OS thread.
//
// The worker computes requests inline. Markdown parsing has no file I/O yet;
// cancellation therefore drops the window handler and the stale response,
// matching the consumer-visible semantics of the upstream LSP cancellation.
// Workspace reads in Phase 3 must move to cancellable request fibers.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const ui = @import("ui");
const WorkerIo = ui.WorkerIo;
const Window = @import("../../../../base/common/windowDispatch.zig");
const Cancellation = @import("../../../../base/common/cancellation.zig");
const strings = @import("../../../../base/common/strings.zig");
const std_uri = @import("../../../../base/common/stdUri.zig");
const lsp = @import("markdown_language_server").lsp;
const service = @import("markdown_language_server").documentSymbol;
const DocumentSymbol = service.DocumentSymbol;
const deinitSymbols = service.deinitSymbols;
const folding_types = @import("markdown_language_server").foldingRange;
const FoldingRange = folding_types.FoldingRange;
const Position = @import("markdown_language_server").position.Position;
const Range = @import("markdown_language_server").range.Range;
const path_completions = @import("markdown_language_server").pathCompletions;
pub const PathCompletionList = path_completions.CompletionList;
const smart_select = @import("markdown_language_server").smartSelect;
pub const SelectionRanges = smart_select.SelectionRanges;
const workspace_symbols = @import("markdown_language_server").workspaceSymbols;
pub const WorkspaceSymbol = workspace_symbols.Symbol;
const diagnostics_mod = @import("markdown_language_server").diagnostics;
pub const DiagnosticOptions = diagnostics_mod.DiagnosticOptions;
pub const DiagnosticsResult = diagnostics_mod.DiagnosticsResult;
const config_mod = @import("markdown_language_server").config;
pub const PreferredMdPathExtensionStyle = config_mod.PreferredMdPathExtensionStyle;
pub const ReferenceLocation = server_mod.Server.ReferenceLocation;
const server_mod = @import("markdown_language_server").server;
const MarkdownServer = server_mod.Server;
pub const DocumentLink = server_mod.DocumentLink;
pub const Location = server_mod.Location;
pub const Highlight = server_mod.Highlight;
pub const HighlightKind = server_mod.HighlightKind;
pub const PrepareRenameResult = server_mod.PrepareRenameResult;
pub const RenameEdit = server_mod.RenameEdit;
pub const Hover = server_mod.Hover;
pub const FileRename = server_mod.FileRename;
pub const FileChangeKind = server_mod.FileChangeKind;
pub const RevalidatedDocument = server_mod.RevalidatedDocument;
pub const FileMoveEdits = server_mod.FileMoveEdits;
pub const CodeActionDiagnostic = server_mod.CodeActionDiagnostic;
pub const CodeActionContext = server_mod.CodeActionContext;
const code_action_types = @import("markdown_language_server").codeActionTypes;
pub const CodeAction = code_action_types.CodeAction;

pub const Error = error{
    ServerUnavailable,
    RequestFailed,
    Canceled,
    RenameNotSupported,
};

/// Owned UTF-8 text buffer with its originating thread-safe allocator,
/// produced from `TextModel.getValue`'s `String.toArrayList`.
pub const OwnedTextBuffer = struct {
    allocator: Allocator,
    list: std.ArrayListUnmanaged(u8),

    pub fn fromString(fallback_allocator: Allocator, s: *strings.String) Allocator.Error!OwnedTextBuffer {
        const allocator = s.allocator orelse fallback_allocator;
        return .{
            .allocator = allocator,
            .list = try s.toArrayList(allocator),
        };
    }

    pub fn fromText(allocator: Allocator, text: []const u8) Allocator.Error!OwnedTextBuffer {
        var list: std.ArrayListUnmanaged(u8) = .empty;
        errdefer list.deinit(allocator);
        try list.appendSlice(allocator, text);
        return .{ .allocator = allocator, .list = list };
    }

    pub fn deinit(self: *OwnedTextBuffer) void {
        self.list.deinit(self.allocator);
    }
};

pub const ContentChange = struct {
    /// UTF-8 byte offset in the current document.
    range_offset: usize,
    /// UTF-8 byte length of the replaced range.
    range_length: usize,
    text: []const u8,
};

pub const DocumentSymbolsCallback = struct {
    context: *anyopaque,
    complete: *const fn (*anyopaque, ?[]const DocumentSymbol) void,
};

pub const FoldingRangesCallback = struct {
    context: *anyopaque,
    complete: *const fn (*anyopaque, ?[]const FoldingRange) void,
};

pub const DocumentLinksCallback = struct {
    context: *anyopaque,
    complete: *const fn (*anyopaque, ?[]const DocumentLink) void,
};

pub const HighlightsCallback = struct {
    context: *anyopaque,
    complete: *const fn (*anyopaque, ?[]const Highlight) void,
};

pub const PathCompletionsCallback = struct {
    context: *anyopaque,
    complete: *const fn (*anyopaque, anyerror!?PathCompletionList) void,
};

pub const SelectionRangesCallback = struct {
    context: *anyopaque,
    complete: *const fn (*anyopaque, anyerror!?SelectionRanges) void,
};

pub const WorkspaceSymbolsCallback = struct {
    context: *anyopaque,
    complete: *const fn (*anyopaque, anyerror!?[]WorkspaceSymbol) void,
};

pub const DiagnosticsCallback = struct {
    context: *anyopaque,
    complete: *const fn (*anyopaque, anyerror!?DiagnosticsResult) void,
};

pub const PrepareRenameCallback = struct {
    context: *anyopaque,
    complete: *const fn (*anyopaque, anyerror!?PrepareRenameResult) void,
};

pub const RenameEditsCallback = struct {
    context: *anyopaque,
    complete: *const fn (*anyopaque, anyerror!?RenameEdit) void,
};

pub const HoverCallback = struct {
    context: *anyopaque,
    complete: *const fn (*anyopaque, anyerror!?Hover) void,
};

pub const FileRenameEditsCallback = struct {
    context: *anyopaque,
    complete: *const fn (*anyopaque, anyerror!?FileMoveEdits) void,
};

pub const CodeActionsCallback = struct {
    context: *anyopaque,
    complete: *const fn (*anyopaque, anyerror!?[]const CodeAction) void,
};

/// `markdown.findAllFileReferences` result. The locations are owned by the
/// callback; it must release them with `allocator.free` after deinitializing
/// each `ReferenceLocation`.
pub const FileReferencesCallback = struct {
    context: *anyopaque,
    complete: *const fn (*anyopaque, anyerror!?[]ReferenceLocation) void,
};

/// Delivered when the worker invalidates cache entries after a filesystem
/// event. The documents borrow the notification payload for the callback
/// duration only.
pub const RevalidationCallback = struct {
    context: *anyopaque,
    complete: *const fn (*anyopaque, []const RevalidatedDocument) void,
};

pub const ResolvedLink = MarkdownServer.ResolvedLink;
pub const ResolveLinkCallback = struct {
    context: *anyopaque,
    complete: *const fn (*anyopaque, ?ResolvedLink) void,
};

pub const ResponsePayload = union(enum) {
    resolved_link: ?ResolvedLink,
    document_symbols: []DocumentSymbol,
    folding_ranges: []FoldingRange,
    document_links: []DocumentLink,
    document_highlights: []Highlight,
    definition: ?Location,
    path_completions: PathCompletionList,
    selection_ranges: SelectionRanges,
    workspace_symbols: []WorkspaceSymbol,
    diagnostics: DiagnosticsResult,
    references: []ReferenceLocation,
    file_references: []ReferenceLocation,
    prepare_rename: PrepareRenameResult,
    rename_not_supported: void,
    rename_edits: ?RenameEdit,
    hover: ?Hover,
    file_renames: ?FileMoveEdits,
    code_actions: []CodeAction,
    /// Server-initiated notification (`id == 0`): open documents whose
    /// validation must be refreshed after a watched filesystem change.
    revalidate_documents: []RevalidatedDocument,
    err: void,

    pub fn deinit(self: *ResponsePayload, allocator: Allocator) void {
        switch (self.*) {
            .resolved_link => |target| if (target) |link| link.deinit(allocator),
            .document_symbols => |list| deinitSymbols(allocator, list),
            .folding_ranges => |list| allocator.free(list),
            .document_links => |list| {
                for (list) |*link| link.deinit(allocator);
                allocator.free(list);
            },
            .document_highlights => |list| allocator.free(list),
            .definition => |location| if (location) |value| {
                var owned = value;
                owned.deinit(allocator);
            },
            .path_completions => |*list| list.deinit(),
            .selection_ranges => |*list| list.deinit(),
            .workspace_symbols => |list| workspace_symbols.deinitSymbols(allocator, list),
            .diagnostics => |*result| result.deinit(),
            .references => |list| {
                for (list) |*location| location.deinit(allocator);
                allocator.free(list);
            },
            .file_references => |list| {
                for (list) |*location| location.deinit(allocator);
                allocator.free(list);
            },
            .prepare_rename => |result| {
                var owned = result;
                owned.deinit(allocator);
            },
            .rename_not_supported => {},
            .rename_edits => |edit| if (edit) |value| {
                var owned = value;
                owned.deinit();
            },
            .hover => |hover| if (hover) |value| {
                var owned = value;
                owned.deinit();
            },
            .file_renames => |edits| if (edits) |value| {
                var owned = value;
                owned.deinit();
            },
            .code_actions => |actions| code_action_types.deinitActions(actions),
            .revalidate_documents => |documents| {
                for (documents) |*document| document.deinit(allocator);
                allocator.free(documents);
            },
            .err => {},
        }
        self.* = .err;
    }
};

const Response = struct {
    id: u32,
    payload: ResponsePayload,

    fn deinit(self: *Response, allocator: Allocator) void {
        self.payload.deinit(allocator);
        self.* = undefined;
    }
};

const OwnedContentChange = struct {
    range_offset: usize,
    range_length: usize,
    text: []u8,

    fn deinit(self: *OwnedContentChange, allocator: Allocator) void {
        allocator.free(self.text);
    }
};

const OwnedCodeActionContext = struct {
    only: []const []const u8 = &.{},
    diagnostics: []const CodeActionDiagnostic = &.{},
    trigger_kind: u8 = 1,

    fn deinit(self: *OwnedCodeActionContext, allocator: Allocator) void {
        for (self.only) |kind| allocator.free(kind);
        if (self.only.len > 0) allocator.free(self.only);
        if (self.diagnostics.len > 0) allocator.free(self.diagnostics);
        self.* = undefined;
    }
};

const OwnedFileRename = struct {
    old_uri: []u8,
    new_uri: []u8,

    fn deinit(self: *OwnedFileRename, allocator: Allocator) void {
        allocator.free(self.old_uri);
        allocator.free(self.new_uri);
    }
};

const OwnedDiagnosticOptions = struct {
    options: DiagnosticOptions,
    owned_ignore_links: [][]const u8 = &.{},

    fn clone(allocator: Allocator, source: DiagnosticOptions) !OwnedDiagnosticOptions {
        var copy = source;
        if (source.ignore_links.len == 0) {
            copy.ignore_links = &.{};
            return .{ .options = copy };
        }
        const owned = try allocator.alloc([]const u8, source.ignore_links.len);
        var built: usize = 0;
        errdefer {
            for (owned[0..built]) |item| allocator.free(item);
            allocator.free(owned);
        }
        for (source.ignore_links, 0..) |pattern, index| {
            owned[index] = try allocator.dupe(u8, pattern);
            built = index + 1;
        }
        copy.ignore_links = owned;
        return .{ .options = copy, .owned_ignore_links = owned };
    }

    fn deinit(self: *OwnedDiagnosticOptions, allocator: Allocator) void {
        for (self.owned_ignore_links) |item| allocator.free(item);
        if (self.owned_ignore_links.len > 0) allocator.free(self.owned_ignore_links);
        self.* = undefined;
    }
};

const RequestKind = union(enum) {
    document_symbols: struct {
        uri: []u8,
        version: i64,
        include_link_definitions: bool,
    },
    folding_ranges: struct {
        uri: []u8,
        version: i64,
    },
    document_links: struct {
        uri: []u8,
        version: i64,
    },
    document_highlights: struct {
        uri: []u8,
        version: i64,
        position: Position,
    },
    definition: struct {
        uri: []u8,
        version: i64,
        position: Position,
    },
    path_completions: struct {
        uri: []u8,
        version: i64,
        position: Position,
        enabled: bool,
        include_workspace_header_completions: path_completions.IncludeWorkspaceHeaderCompletions,
    },
    resolve_link: struct { source: []u8, href: []u8 },
    file_references: struct {
        resource: []u8,
    },
    selection_ranges: struct {
        uri: []u8,
        version: i64,
        positions: []Position,
    },
    workspace_symbols: struct {
        query: []u8,
    },
    diagnostics: struct {
        uri: []u8,
        version: i64,
        options: OwnedDiagnosticOptions,
    },
    references: struct {
        uri: []u8,
        version: i64,
        position: Position,
        include_declaration: bool,
    },
    prepare_rename: struct {
        uri: []u8,
        version: i64,
        position: Position,
    },
    rename_edits: struct {
        uri: []u8,
        version: i64,
        position: Position,
        new_name: []u8,
    },
    hover: struct {
        uri: []u8,
        version: i64,
        position: Position,
    },
    file_renames: struct {
        renames: []OwnedFileRename,
    },
    code_actions: struct {
        uri: []u8,
        version: i64,
        range: Range,
        context: OwnedCodeActionContext,
    },

    fn deinit(self: *RequestKind, allocator: Allocator) void {
        switch (self.*) {
            .document_symbols => |v| allocator.free(v.uri),
            .folding_ranges => |v| allocator.free(v.uri),
            .document_links => |v| allocator.free(v.uri),
            .document_highlights => |v| allocator.free(v.uri),
            .definition => |v| allocator.free(v.uri),
            .path_completions => |v| allocator.free(v.uri),
            .resolve_link => |v| {
                allocator.free(v.source);
                allocator.free(v.href);
            },
            .file_references => |v| allocator.free(v.resource),
            .selection_ranges => |v| {
                allocator.free(v.uri);
                allocator.free(v.positions);
            },
            .workspace_symbols => |v| allocator.free(v.query),
            .diagnostics => |*v| {
                allocator.free(v.uri);
                v.options.deinit(allocator);
            },
            .references => |v| allocator.free(v.uri),
            .prepare_rename => |v| allocator.free(v.uri),
            .rename_edits => |v| {
                allocator.free(v.uri);
                allocator.free(v.new_name);
            },
            .hover => |v| allocator.free(v.uri),
            .file_renames => |v| {
                for (v.renames) |*rename| rename.deinit(allocator);
                if (v.renames.len > 0) allocator.free(v.renames);
            },
            .code_actions => |v| {
                allocator.free(v.uri);
                var context = v.context;
                context.deinit(allocator);
            },
        }
    }
};

const ServerCommand = union(enum) {
    open_document: struct {
        uri: []u8,
        language_id: []u8,
        version: i64,
        buffer: ui.Transfer(OwnedTextBuffer),
    },
    change_document: struct {
        uri: []u8,
        version: i64,
        changes: []OwnedContentChange,
    },
    replace_document: struct {
        uri: []u8,
        version: i64,
        buffer: ui.Transfer(OwnedTextBuffer),
    },
    close_document: []u8,
    configure_workspace: [][]const u8,
    configure_preferred_md_path_extension_style: PreferredMdPathExtensionStyle,
    /// Filesystem create/change/delete from the workbench workspace watcher.
    file_change: struct {
        uri: []u8,
        kind: FileChangeKind,
    },
    request: struct {
        id: u32,
        kind: RequestKind,
    },
    cancel: u32,
    shutdown: void,

    fn deinit(self: *ServerCommand, allocator: Allocator) void {
        switch (self.*) {
            .open_document => |*v| {
                allocator.free(v.uri);
                allocator.free(v.language_id);
                v.buffer.deinitSelf();
            },
            .change_document => |*v| {
                allocator.free(v.uri);
                for (v.changes) |*change| change.deinit(allocator);
                allocator.free(v.changes);
            },
            .replace_document => |*v| {
                allocator.free(v.uri);
                v.buffer.deinitSelf();
            },
            .close_document => |uri| allocator.free(uri),
            .configure_workspace => |uris| {
                for (uris) |uri| allocator.free(uri);
                if (uris.len > 0) allocator.free(uris);
            },
            .configure_preferred_md_path_extension_style => {},
            .file_change => |*change| allocator.free(change.uri),
            .request => |*request| request.kind.deinit(allocator),
            .cancel, .shutdown => {},
        }
    }
};

const MarkdownWorker = ui.Worker(ServerCommand, Response, .{ .capacity = 128 });

const PendingHandler = union(enum) {
    document_symbols: DocumentSymbolsCallback,
    folding_ranges: FoldingRangesCallback,
    document_links: DocumentLinksCallback,
    document_highlights: HighlightsCallback,
    path_completions: PathCompletionsCallback,
    selection_ranges: SelectionRangesCallback,
    workspace_symbols: WorkspaceSymbolsCallback,
    diagnostics: DiagnosticsCallback,
    prepare_rename: PrepareRenameCallback,
    rename_edits: RenameEditsCallback,
    hover: HoverCallback,
    file_renames: FileRenameEditsCallback,
    code_actions: CodeActionsCallback,
    resolve_link: ResolveLinkCallback,
    file_references: FileReferencesCallback,
    awaiter: *AwaitResponse,
};

const AwaitResponse = struct {
    io: Io,
    event: Io.Event = .unset,
    payload: ?ResponsePayload = null,
    allocator: Allocator,

    fn deliver(self: *AwaitResponse, payload: ?ResponsePayload) void {
        self.payload = payload;
        self.event.set(self.io);
    }

    fn canceled(self: *AwaitResponse) void {
        self.event.set(self.io);
    }

    fn deinitPayload(self: *AwaitResponse) void {
        if (self.payload) |*payload| {
            payload.deinit(self.allocator);
            self.payload = null;
        }
    }
};

pub const Client = struct {
    allocator: Allocator,
    worker_io: Io,
    worker: *MarkdownWorker,

    /// Responses received out of order while `nextResponse` waits for a
    /// specific id. Main-thread-only.
    deferred_responses: std.ArrayListUnmanaged(Response) = .empty,
    /// Main-thread-only: the worker channel reached EOF.
    worker_closed: bool = false,

    next_id: u32 = 1,
    handlers: std.AutoHashMapUnmanaged(u32, PendingHandler) = .empty,
    revalidation: ?RevalidationCallback = null,
    dispatch_task: Window.Task = .{},

    pub fn start(allocator: Allocator, worker_io: Io) !*Client {
        const self = try allocator.create(Client);
        errdefer allocator.destroy(self);
        self.* = undefined;
        self.allocator = allocator;
        self.worker_io = worker_io;
        self.deferred_responses = .empty;
        self.worker_closed = false;
        self.next_id = 1;
        self.handlers = .empty;
        self.revalidation = null;
        self.dispatch_task = .{};
        self.worker = MarkdownWorker.start(ServerThreadHooks, allocator, worker_io, self) catch {
            return Error.ServerUnavailable;
        };
        return self;
    }

    pub fn deinit(self: *Client) void {
        self.attachWindow(null);
        var handler_it = self.handlers.valueIterator();
        while (handler_it.next()) |handler| {
            switch (handler.*) {
                .awaiter => |awaiter| awaiter.deliver(null),
                else => {},
            }
        }
        while (!self.worker.postMessageOrDrop(self.worker_io, .shutdown)) {
            const maybe_response = self.worker.tryReceive(self.worker_io) catch break;
            if (maybe_response) |response| {
                var owned = response;
                owned.deinit(self.allocator);
            } else {
                self.worker.postMessage(self.worker_io, .shutdown) catch break;
                break;
            }
        }
        // The pump handles commands FIFO and closes the worker->main channel
        // from teardown. Free every remaining response (for example a reply
        // whose handler was canceled) before joining the OS thread.
        while (true) {
            const response = self.worker.receive(self.worker_io) catch break;
            var owned = response;
            owned.deinit(self.allocator);
        }
        self.worker.terminate(self.worker_io);
        for (self.deferred_responses.items) |*response| response.deinit(self.allocator);
        self.deferred_responses.deinit(self.allocator);
        // Disposal cancels pending requests; it does not invoke their
        // callbacks, whose request arenas may already be gone.
        self.handlers.deinit(self.allocator);
        self.allocator.destroy(self);
    }

    pub fn serverThreadId(self: *const Client) u64 {
        return self.worker.threadId();
    }

    fn onWorkerWake(context: *anyopaque) void {
        const self: *Client = @ptrCast(@alignCast(context));
        self.dispatch_task.post();
    }

    pub fn attachWindow(self: *Client, window: ?*Window.Queue) void {
        self.dispatch_task.schedule(null);
        self.dispatch_task = .{ .queue = window, .context = self, .run = dispatchReady, .progress = true };
        self.worker.setWake(self.worker_io, if (window == null) null else .{
            .context = self,
            .notify = onWorkerWake,
        });
        if (window != null and (self.worker.hasPending() or self.worker.isClosed())) self.dispatch_task.post();
    }

    pub fn hasWindow(self: *const Client) bool {
        return self.dispatch_task.queue != null;
    }

    pub fn setRevalidationCallback(self: *Client, callback: ?RevalidationCallback) void {
        self.revalidation = callback;
    }

    /// Non-blocking filesystem event command. The worker invalidates only the
    /// matching cache entry (plus whatever still references it) and may post a
    /// `revalidate_documents` notification.
    pub fn notifyFileChange(self: *Client, uri: []const u8, kind: FileChangeKind) !void {
        const uri_copy = try self.allocator.dupe(u8, uri);
        errdefer self.allocator.free(uri_copy);
        try self.enqueueCommand(.{ .file_change = .{ .uri = uri_copy, .kind = kind } });
    }

    fn dispatchReady(context: *anyopaque, _: i64, _: bool) bool {
        const self: *Client = @ptrCast(@alignCast(context));
        return self.dispatchResponses(false);
    }

    /// Posts `command` without taking ownership on failure: the caller's
    /// outstanding `errdefer` cleanup remains correct, and on success the
    /// worker owns the command's allocations.
    fn enqueueCommand(self: *Client, command: ServerCommand) !void {
        self.worker.postMessage(self.worker_io, command) catch |err| {
            return switch (err) {
                error.Closed => Error.ServerUnavailable,
                error.OutOfMemory => error.OutOfMemory,
            };
        };
    }

    fn allocRequestId(self: *Client) u32 {
        const id = self.next_id;
        self.next_id +%= 1;
        if (self.next_id == 0) self.next_id = 1;
        return id;
    }

    // --- Non-blocking document commands ---

    pub fn openDocumentOwned(self: *Client, uri: []const u8, language_id: []const u8, version: i64, owned_buffer: OwnedTextBuffer) !void {
        var buffer = owned_buffer;
        errdefer buffer.deinit();
        const uri_copy = try self.allocator.dupe(u8, uri);
        errdefer self.allocator.free(uri_copy);
        const language_copy = try self.allocator.dupe(u8, language_id);
        errdefer self.allocator.free(language_copy);
        try self.enqueueCommand(.{ .open_document = .{
            .uri = uri_copy,
            .language_id = language_copy,
            .version = version,
            .buffer = ui.Transfer(OwnedTextBuffer).init(buffer),
        } });
    }

    pub fn didOpen(self: *Client, uri: []const u8, language_id: []const u8, text: []const u8) !void {
        return self.didOpenVersion(uri, language_id, 1, text);
    }

    pub fn didOpenVersion(self: *Client, uri: []const u8, language_id: []const u8, version: i64, text: []const u8) !void {
        try self.openDocumentOwned(uri, language_id, version, try OwnedTextBuffer.fromText(self.allocator, text));
    }

    pub fn didChangeContent(self: *Client, uri: []const u8, version: i64, changes: []const ContentChange) !void {
        const uri_copy = try self.allocator.dupe(u8, uri);
        errdefer self.allocator.free(uri_copy);
        const list = try self.allocator.alloc(OwnedContentChange, changes.len);
        var built: usize = 0;
        errdefer {
            for (list[0..built]) |*change| change.deinit(self.allocator);
            self.allocator.free(list);
        }
        for (changes, 0..) |change, index| {
            list[index] = .{
                .range_offset = change.range_offset,
                .range_length = change.range_length,
                .text = try self.allocator.dupe(u8, change.text),
            };
            built = index + 1;
        }
        try self.enqueueCommand(.{ .change_document = .{
            .uri = uri_copy,
            .version = version,
            .changes = list,
        } });
    }

    pub fn replaceDocumentOwned(self: *Client, uri: []const u8, version: i64, owned_buffer: OwnedTextBuffer) !void {
        var buffer = owned_buffer;
        errdefer buffer.deinit();
        const uri_copy = try self.allocator.dupe(u8, uri);
        errdefer self.allocator.free(uri_copy);
        try self.enqueueCommand(.{ .replace_document = .{
            .uri = uri_copy,
            .version = version,
            .buffer = ui.Transfer(OwnedTextBuffer).init(buffer),
        } });
    }

    pub fn didChange(self: *Client, uri: []const u8, version: i64, text: []const u8) !void {
        try self.replaceDocumentOwned(uri, version, try OwnedTextBuffer.fromText(self.allocator, text));
    }

    pub fn didClose(self: *Client, uri: []const u8) !void {
        const uri_copy = try self.allocator.dupe(u8, uri);
        errdefer self.allocator.free(uri_copy);
        try self.enqueueCommand(.{ .close_document = uri_copy });
    }

    // --- Typed asynchronous requests (never block the window thread) ---

    /// Sends the workspace folder used by cross-file Markdown features. The
    /// server stores it as a file URI and installs the workspace adapter.
    pub fn setWorkspaceFolder(self: *Client, path: []const u8) !void {
        try self.setWorkspaceFolders(&.{path});
    }

    pub fn setWorkspaceFolders(self: *Client, paths: []const []const u8) !void {
        const uris = try self.allocator.alloc([]const u8, paths.len);
        var built: usize = 0;
        errdefer {
            for (uris[0..built]) |uri| self.allocator.free(uri);
            if (uris.len > 0) self.allocator.free(uris);
        }
        var arena_state = std.heap.ArenaAllocator.init(self.allocator);
        defer arena_state.deinit();
        for (paths, 0..) |path, index| {
            if (std.mem.startsWith(u8, path, "file://")) {
                uris[index] = try self.allocator.dupe(u8, path);
            } else {
                const absolute = if (std.fs.path.isAbsolute(path))
                    path
                else
                    std.Io.Dir.cwd().realPathFileAlloc(self.worker_io, path, arena_state.allocator()) catch path;
                uris[index] = try std_uri.resourceKey(self.allocator, .{ .scheme = "file", .path = .{ .raw = absolute } });
            }
            built = index + 1;
        }
        try self.enqueueCommand(.{ .configure_workspace = uris });
    }

    pub fn setPreferredMdPathExtensionStyle(self: *Client, style: PreferredMdPathExtensionStyle) !void {
        try self.enqueueCommand(.{ .configure_preferred_md_path_extension_style = style });
    }

    pub fn requestDocumentSymbols(
        self: *Client,
        uri: []const u8,
        version: i64,
        include_link_definitions: bool,
        callback: DocumentSymbolsCallback,
    ) !u32 {
        try self.handlers.ensureUnusedCapacity(self.allocator, 1);
        const uri_copy = try self.allocator.dupe(u8, uri);
        errdefer self.allocator.free(uri_copy);
        const id = self.allocRequestId();
        try self.enqueueCommand(.{ .request = .{
            .id = id,
            .kind = .{ .document_symbols = .{
                .uri = uri_copy,
                .version = version,
                .include_link_definitions = include_link_definitions,
            } },
        } });
        self.handlers.putAssumeCapacity(id, .{ .document_symbols = callback });
        return id;
    }

    pub fn requestFoldingRanges(
        self: *Client,
        uri: []const u8,
        version: i64,
        callback: FoldingRangesCallback,
    ) !u32 {
        try self.handlers.ensureUnusedCapacity(self.allocator, 1);
        const uri_copy = try self.allocator.dupe(u8, uri);
        errdefer self.allocator.free(uri_copy);
        const id = self.allocRequestId();
        try self.enqueueCommand(.{ .request = .{
            .id = id,
            .kind = .{ .folding_ranges = .{ .uri = uri_copy, .version = version } },
        } });
        self.handlers.putAssumeCapacity(id, .{ .folding_ranges = callback });
        return id;
    }

    pub fn requestDocumentLinks(
        self: *Client,
        uri: []const u8,
        version: i64,
        callback: DocumentLinksCallback,
    ) !u32 {
        try self.handlers.ensureUnusedCapacity(self.allocator, 1);
        const uri_copy = try self.allocator.dupe(u8, uri);
        errdefer self.allocator.free(uri_copy);
        const id = self.allocRequestId();
        try self.enqueueCommand(.{ .request = .{
            .id = id,
            .kind = .{ .document_links = .{ .uri = uri_copy, .version = version } },
        } });
        self.handlers.putAssumeCapacity(id, .{ .document_links = callback });
        return id;
    }

    pub fn requestDocumentHighlights(
        self: *Client,
        uri: []const u8,
        version: i64,
        position: Position,
        callback: HighlightsCallback,
    ) !u32 {
        try self.handlers.ensureUnusedCapacity(self.allocator, 1);
        const uri_copy = try self.allocator.dupe(u8, uri);
        errdefer self.allocator.free(uri_copy);
        const id = self.allocRequestId();
        try self.enqueueCommand(.{ .request = .{
            .id = id,
            .kind = .{ .document_highlights = .{ .uri = uri_copy, .version = version, .position = position } },
        } });
        self.handlers.putAssumeCapacity(id, .{ .document_highlights = callback });
        return id;
    }

    /// Blocking definition lookup for the synchronous `DefinitionProvider`
    /// contract. Must run on a window fiber (the definition contribution does
    /// this through `requires_window_fiber`).
    pub fn definition(self: *Client, uri: []const u8, version: i64, position: Position, token: Cancellation.CancellationToken) !?Location {
        const kind = RequestKind{ .definition = .{
            .uri = try self.allocator.dupe(u8, uri),
            .version = version,
            .position = position,
        } };
        var payload = try self.requestBlocking(kind, token);
        defer payload.deinit(self.allocator);
        switch (payload) {
            .definition => |location| {
                payload = .err;
                return location;
            },
            else => return null,
        }
    }

    pub fn requestPathCompletions(
        self: *Client,
        uri: []const u8,
        version: i64,
        position: Position,
        enabled: bool,
        include_workspace_header_completions: path_completions.IncludeWorkspaceHeaderCompletions,
        callback: PathCompletionsCallback,
    ) !u32 {
        try self.handlers.ensureUnusedCapacity(self.allocator, 1);
        const uri_copy = try self.allocator.dupe(u8, uri);
        errdefer self.allocator.free(uri_copy);
        const id = self.allocRequestId();
        try self.enqueueCommand(.{ .request = .{
            .id = id,
            .kind = .{ .path_completions = .{
                .uri = uri_copy,
                .version = version,
                .position = position,
                .enabled = enabled,
                .include_workspace_header_completions = include_workspace_header_completions,
            } },
        } });
        self.handlers.putAssumeCapacity(id, .{ .path_completions = callback });
        return id;
    }

    pub fn requestSelectionRanges(
        self: *Client,
        uri: []const u8,
        version: i64,
        positions: []const Position,
        callback: SelectionRangesCallback,
    ) !u32 {
        try self.handlers.ensureUnusedCapacity(self.allocator, 1);
        const uri_copy = try self.allocator.dupe(u8, uri);
        errdefer self.allocator.free(uri_copy);
        const positions_copy = try self.allocator.dupe(Position, positions);
        errdefer self.allocator.free(positions_copy);
        const id = self.allocRequestId();
        try self.enqueueCommand(.{ .request = .{
            .id = id,
            .kind = .{ .selection_ranges = .{ .uri = uri_copy, .version = version, .positions = positions_copy } },
        } });
        self.handlers.putAssumeCapacity(id, .{ .selection_ranges = callback });
        return id;
    }

    pub fn requestWorkspaceSymbols(
        self: *Client,
        query: []const u8,
        callback: WorkspaceSymbolsCallback,
    ) !u32 {
        try self.handlers.ensureUnusedCapacity(self.allocator, 1);
        const query_copy = try self.allocator.dupe(u8, query);
        errdefer self.allocator.free(query_copy);
        const id = self.allocRequestId();
        try self.enqueueCommand(.{ .request = .{
            .id = id,
            .kind = .{ .workspace_symbols = .{ .query = query_copy } },
        } });
        self.handlers.putAssumeCapacity(id, .{ .workspace_symbols = callback });
        return id;
    }

    pub fn requestDiagnostics(
        self: *Client,
        uri: []const u8,
        version: i64,
        options: DiagnosticOptions,
        callback: DiagnosticsCallback,
    ) !u32 {
        try self.handlers.ensureUnusedCapacity(self.allocator, 1);
        const uri_copy = try self.allocator.dupe(u8, uri);
        errdefer self.allocator.free(uri_copy);
        var owned_options = try OwnedDiagnosticOptions.clone(self.allocator, options);
        errdefer owned_options.deinit(self.allocator);
        const id = self.allocRequestId();
        try self.enqueueCommand(.{ .request = .{
            .id = id,
            .kind = .{ .diagnostics = .{ .uri = uri_copy, .version = version, .options = owned_options } },
        } });
        self.handlers.putAssumeCapacity(id, .{ .diagnostics = callback });
        return id;
    }

    pub fn resolveLinkTarget(self: *Client, source: []const u8, href: []const u8, callback: ResolveLinkCallback) !u32 {
        try self.handlers.ensureUnusedCapacity(self.allocator, 1);
        const resource = try self.allocator.dupe(u8, source);
        errdefer self.allocator.free(resource);
        const link = try self.allocator.dupe(u8, href);
        errdefer self.allocator.free(link);
        const id = self.allocRequestId();
        try self.enqueueCommand(.{ .request = .{ .id = id, .kind = .{ .resolve_link = .{ .source = resource, .href = link } } } });
        self.handlers.putAssumeCapacity(id, .{ .resolve_link = callback });
        return id;
    }

    /// `markdown.findAllFileReferences`: asks the server for every workspace
    /// link to `resource`. The result is delivered asynchronously with owned
    /// `ReferenceLocation` values; canceling the returned request id drops the
    /// late response.
    pub fn requestFileReferences(
        self: *Client,
        resource: []const u8,
        callback: FileReferencesCallback,
    ) !u32 {
        try self.handlers.ensureUnusedCapacity(self.allocator, 1);
        const resource_copy = try self.allocator.dupe(u8, resource);
        errdefer self.allocator.free(resource_copy);
        const id = self.allocRequestId();
        try self.enqueueCommand(.{ .request = .{
            .id = id,
            .kind = .{ .file_references = .{ .resource = resource_copy } },
        } });
        self.handlers.putAssumeCapacity(id, .{ .file_references = callback });
        return id;
    }

    pub fn references(
        self: *Client,
        uri: []const u8,
        version: i64,
        position: Position,
        include_declaration: bool,
        token: Cancellation.CancellationToken,
    ) ![]ReferenceLocation {
        const kind = RequestKind{ .references = .{
            .uri = try self.allocator.dupe(u8, uri),
            .version = version,
            .position = position,
            .include_declaration = include_declaration,
        } };
        var payload = try self.requestBlocking(kind, token);
        defer payload.deinit(self.allocator);
        switch (payload) {
            .references => |locations| {
                payload = .err;
                return locations;
            },
            else => return &.{},
        }
    }

    pub fn requestPrepareRename(
        self: *Client,
        uri: []const u8,
        version: i64,
        position: Position,
        callback: PrepareRenameCallback,
    ) !u32 {
        try self.handlers.ensureUnusedCapacity(self.allocator, 1);
        const uri_copy = try self.allocator.dupe(u8, uri);
        errdefer self.allocator.free(uri_copy);
        const id = self.allocRequestId();
        try self.enqueueCommand(.{ .request = .{
            .id = id,
            .kind = .{ .prepare_rename = .{
                .uri = uri_copy,
                .version = version,
                .position = position,
            } },
        } });
        self.handlers.putAssumeCapacity(id, .{ .prepare_rename = callback });
        return id;
    }

    pub fn requestRenameEdits(
        self: *Client,
        uri: []const u8,
        version: i64,
        position: Position,
        new_name: []const u8,
        callback: RenameEditsCallback,
    ) !u32 {
        try self.handlers.ensureUnusedCapacity(self.allocator, 1);
        const uri_copy = try self.allocator.dupe(u8, uri);
        errdefer self.allocator.free(uri_copy);
        const name_copy = try self.allocator.dupe(u8, new_name);
        errdefer self.allocator.free(name_copy);
        const id = self.allocRequestId();
        try self.enqueueCommand(.{ .request = .{
            .id = id,
            .kind = .{ .rename_edits = .{
                .uri = uri_copy,
                .version = version,
                .position = position,
                .new_name = name_copy,
            } },
        } });
        self.handlers.putAssumeCapacity(id, .{ .rename_edits = callback });
        return id;
    }

    pub fn requestHover(
        self: *Client,
        uri: []const u8,
        version: i64,
        position: Position,
        callback: HoverCallback,
    ) !u32 {
        try self.handlers.ensureUnusedCapacity(self.allocator, 1);
        const uri_copy = try self.allocator.dupe(u8, uri);
        errdefer self.allocator.free(uri_copy);
        const id = self.allocRequestId();
        try self.enqueueCommand(.{ .request = .{
            .id = id,
            .kind = .{ .hover = .{
                .uri = uri_copy,
                .version = version,
                .position = position,
            } },
        } });
        self.handlers.putAssumeCapacity(id, .{ .hover = callback });
        return id;
    }

    pub fn requestFileRenameEdits(
        self: *Client,
        renames: []const FileRename,
        callback: FileRenameEditsCallback,
    ) !u32 {
        try self.handlers.ensureUnusedCapacity(self.allocator, 1);
        const copies = try self.allocator.alloc(OwnedFileRename, renames.len);
        var built: usize = 0;
        errdefer {
            for (copies[0..built]) |*owned| owned.deinit(self.allocator);
            self.allocator.free(copies);
        }
        for (renames, 0..) |rename, index| {
            copies[index] = .{
                .old_uri = try self.allocator.dupe(u8, rename.old_uri),
                .new_uri = undefined,
            };
            copies[index].new_uri = self.allocator.dupe(u8, rename.new_uri) catch |err| {
                self.allocator.free(copies[index].old_uri);
                return err;
            };
            built = index + 1;
        }
        const id = self.allocRequestId();
        try self.enqueueCommand(.{ .request = .{
            .id = id,
            .kind = .{ .file_renames = .{ .renames = copies } },
        } });
        self.handlers.putAssumeCapacity(id, .{ .file_renames = callback });
        return id;
    }

    pub fn requestCodeActions(
        self: *Client,
        uri: []const u8,
        version: i64,
        range: Range,
        context: CodeActionContext,
        callback: CodeActionsCallback,
    ) !u32 {
        try self.handlers.ensureUnusedCapacity(self.allocator, 1);
        const uri_copy = try self.allocator.dupe(u8, uri);
        errdefer self.allocator.free(uri_copy);
        const only_copy = try self.allocator.alloc([]const u8, context.only.len);
        var built: usize = 0;
        errdefer {
            for (only_copy[0..built]) |kind| self.allocator.free(kind);
            self.allocator.free(only_copy);
        }
        for (context.only, 0..) |kind, index| {
            only_copy[index] = try self.allocator.dupe(u8, kind);
            built = index + 1;
        }
        const diagnostics_copy = try self.allocator.dupe(CodeActionDiagnostic, context.diagnostics);
        errdefer self.allocator.free(diagnostics_copy);
        const id = self.allocRequestId();
        try self.enqueueCommand(.{ .request = .{
            .id = id,
            .kind = .{ .code_actions = .{
                .uri = uri_copy,
                .version = version,
                .range = range,
                .context = .{
                    .only = only_copy,
                    .diagnostics = diagnostics_copy,
                    .trigger_kind = context.trigger_kind,
                },
            } },
        } });
        self.handlers.putAssumeCapacity(id, .{ .code_actions = callback });
        return id;
    }

    fn requestBlocking(self: *Client, kind_in: RequestKind, token: Cancellation.CancellationToken) !ResponsePayload {
        var kind = kind_in;
        var owns_kind = true;
        defer if (owns_kind) kind.deinit(self.allocator);
        if (self.dispatch_task.queue) |window| {
            if (!WorkerIo.inFiber(window.io)) return error.NotInWindowFiber;
            try token.throwIfCancellationRequested();
            var awaiter = AwaitResponse{ .io = window.io, .allocator = self.allocator };
            defer awaiter.deinitPayload();
            const subscription = try token.onCancellationRequested(Cancellation.CancellationListener.from(AwaitResponse, &awaiter, AwaitResponse.canceled));
            defer subscription.dispose();
            try self.handlers.ensureUnusedCapacity(self.allocator, 1);
            const id = self.allocRequestId();
            try self.enqueueCommand(.{ .request = .{ .id = id, .kind = kind } });
            owns_kind = false;
            self.handlers.putAssumeCapacity(id, .{ .awaiter = &awaiter });
            defer self.cancel(id);
            try awaiter.event.wait(window.io);
            try token.throwIfCancellationRequested();
            const payload = awaiter.payload orelse return Error.ServerUnavailable;
            awaiter.payload = null;
            return payload;
        }

        try token.throwIfCancellationRequested();
        const id = self.allocRequestId();
        try self.enqueueCommand(.{ .request = .{ .id = id, .kind = kind } });
        owns_kind = false;
        const response = (try self.nextResponse(id, true)) orelse return Error.ServerUnavailable;
        return response.payload;
    }

    pub fn cancel(self: *Client, id: u32) void {
        if (!self.handlers.remove(id)) return;
        self.enqueueCommand(.{ .cancel = id }) catch {};
    }

    fn takeDeferredResponse(self: *Client, id: ?u32) ?Response {
        for (self.deferred_responses.items, 0..) |response, index| {
            if (id == null or response.id == id.?) {
                return self.deferred_responses.orderedRemove(index);
            }
        }
        return null;
    }

    fn stashResponse(self: *Client, response: Response) !void {
        self.deferred_responses.append(self.allocator, response) catch |err| {
            var owned = response;
            owned.deinit(self.allocator);
            return err;
        };
    }

    fn drainResponses(self: *Client) void {
        while (true) {
            const maybe_response = self.worker.tryReceive(self.worker_io) catch |err| switch (err) {
                error.Closed => {
                    self.worker_closed = true;
                    return;
                },
            };
            const response = maybe_response orelse return;
            self.stashResponse(response) catch return;
        }
    }

    fn nextResponse(self: *Client, id: ?u32, wait: bool) !?Response {
        if (self.takeDeferredResponse(id)) |response| return response;
        self.drainResponses();
        if (self.takeDeferredResponse(id)) |response| return response;
        if (self.worker_closed) return Error.ServerUnavailable;
        if (!wait) return null;

        while (true) {
            const response = self.worker.receive(self.worker_io) catch |err| switch (err) {
                error.Closed => {
                    self.worker_closed = true;
                    return Error.ServerUnavailable;
                },
                error.Canceled => return error.Canceled,
            };
            if (id == null or response.id == id.?) return response;
            try self.stashResponse(response);
        }
    }

    pub fn dispatchResponses(self: *Client, wait: bool) bool {
        var completed = false;
        while (true) {
            const maybe_response = (self.nextResponse(null, wait and !completed and self.handlers.count() != 0) catch {
                self.deliverAllNil();
                return completed;
            }) orelse return completed;
            var response = maybe_response;

            if (response.id == 0) {
                if (self.revalidation) |callback| {
                    switch (response.payload) {
                        .revalidate_documents => |documents| callback.complete(callback.context, documents),
                        else => {},
                    }
                }
                response.payload.deinit(self.allocator);
                continue;
            }

            const pending = self.handlers.fetchRemove(response.id) orelse {
                response.payload.deinit(self.allocator);
                continue;
            };
            defer response.payload.deinit(self.allocator);
            switch (pending.value) {
                .document_symbols => |callback| switch (response.payload) {
                    .document_symbols => |symbols| callback.complete(callback.context, symbols),
                    else => callback.complete(callback.context, null),
                },
                .folding_ranges => |callback| switch (response.payload) {
                    .folding_ranges => |ranges| callback.complete(callback.context, ranges),
                    else => callback.complete(callback.context, null),
                },
                .document_links => |callback| switch (response.payload) {
                    .document_links => |links| callback.complete(callback.context, links),
                    else => callback.complete(callback.context, null),
                },
                .document_highlights => |callback| switch (response.payload) {
                    .document_highlights => |highlights| callback.complete(callback.context, highlights),
                    else => callback.complete(callback.context, null),
                },
                .path_completions => |callback| switch (response.payload) {
                    .path_completions => |list| {
                        callback.complete(callback.context, list);
                        response.payload = .err;
                    },
                    else => callback.complete(callback.context, null),
                },
                .selection_ranges => |callback| switch (response.payload) {
                    .selection_ranges => |list| {
                        callback.complete(callback.context, list);
                        response.payload = .err;
                    },
                    else => callback.complete(callback.context, null),
                },
                .workspace_symbols => |callback| switch (response.payload) {
                    .workspace_symbols => |list| {
                        callback.complete(callback.context, list);
                        response.payload = .err;
                    },
                    else => callback.complete(callback.context, null),
                },
                .diagnostics => |callback| switch (response.payload) {
                    .diagnostics => |result| {
                        callback.complete(callback.context, result);
                        response.payload = .err;
                    },
                    else => callback.complete(callback.context, null),
                },
                .prepare_rename => |callback| switch (response.payload) {
                    .prepare_rename => |result| {
                        callback.complete(callback.context, result);
                        response.payload = .err;
                    },
                    .rename_not_supported => callback.complete(callback.context, Error.RenameNotSupported),
                    else => callback.complete(callback.context, null),
                },
                .rename_edits => |callback| switch (response.payload) {
                    .rename_edits => |edit| {
                        callback.complete(callback.context, edit);
                        response.payload = .err;
                    },
                    else => callback.complete(callback.context, null),
                },
                .hover => |callback| switch (response.payload) {
                    .hover => |hover| {
                        callback.complete(callback.context, hover);
                        response.payload = .err;
                    },
                    else => callback.complete(callback.context, null),
                },
                .file_renames => |callback| switch (response.payload) {
                    .file_renames => |edits| {
                        callback.complete(callback.context, edits);
                        response.payload = .err;
                    },
                    else => callback.complete(callback.context, null),
                },
                .code_actions => |callback| switch (response.payload) {
                    .code_actions => |actions| {
                        callback.complete(callback.context, actions);
                        response.payload = .err;
                    },
                    else => callback.complete(callback.context, null),
                },
                .resolve_link => |callback| callback.complete(callback.context, if (response.payload == .resolved_link) response.payload.resolved_link else null),
                .file_references => |callback| switch (response.payload) {
                    .file_references => |locations| {
                        callback.complete(callback.context, locations);
                        response.payload = .err;
                    },
                    else => callback.complete(callback.context, null),
                },
                .awaiter => |awaiter| {
                    awaiter.deliver(response.payload);
                    response.payload = .err;
                },
            }
            completed = true;
        }
    }

    fn deliverAllNil(self: *Client) void {
        while (self.handlers.count() != 0) {
            var keys = self.handlers.keyIterator();
            const key = keys.next().?.*;
            const removed = self.handlers.fetchRemove(key).?;
            deliverNil(removed.value);
        }
    }

    fn deliverNil(handler: PendingHandler) void {
        switch (handler) {
            .document_symbols => |callback| callback.complete(callback.context, null),
            .folding_ranges => |callback| callback.complete(callback.context, null),
            .document_links => |callback| callback.complete(callback.context, null),
            .document_highlights => |callback| callback.complete(callback.context, null),
            .path_completions => |callback| callback.complete(callback.context, null),
            .selection_ranges => |callback| callback.complete(callback.context, null),
            .workspace_symbols => |callback| callback.complete(callback.context, null),
            .diagnostics => |callback| callback.complete(callback.context, null),
            .prepare_rename => |callback| callback.complete(callback.context, null),
            .rename_edits => |callback| callback.complete(callback.context, null),
            .hover => |callback| callback.complete(callback.context, null),
            .file_renames => |callback| callback.complete(callback.context, null),
            .code_actions => |callback| callback.complete(callback.context, null),
            .resolve_link => |callback| callback.complete(callback.context, null),
            .file_references => |callback| callback.complete(callback.context, null),
            .awaiter => |awaiter| awaiter.deliver(null),
        }
    }

    // --- Server OS thread & server-local WorkerIo runtime ---

    const ServerRuntime = struct {
        client: *Client,
        server_io: Io,
        parent_port: MarkdownWorker.ParentPort,
        server: *MarkdownServer,

        fn postResult(self: *ServerRuntime, id: u32, payload: ResponsePayload) void {
            if (!self.parent_port.postMessageOrDrop(Window.backingIo(self.server_io), .{
                .id = id,
                .payload = payload,
            })) {
                var owned = payload;
                owned.deinit(self.client.allocator);
            }
        }

        fn takeBufferForServer(allocator: Allocator, buffer: OwnedTextBuffer) ![]u8 {
            var owned = buffer;
            if (owned.allocator.ptr == allocator.ptr and owned.allocator.vtable == allocator.vtable) {
                return owned.list.toOwnedSlice(owned.allocator) catch |err| {
                    owned.deinit();
                    return err;
                };
            }
            defer owned.deinit();
            return allocator.dupe(u8, owned.list.items);
        }

        fn applyCommand(self: *ServerRuntime, command: *ServerCommand) bool {
            const allocator = self.client.allocator;
            switch (command.*) {
                .open_document => |*open| {
                    const text = takeBufferForServer(allocator, open.buffer.take()) catch {
                        command.deinit(allocator);
                        return false;
                    };
                    self.server.openDocument(open.uri, open.language_id, open.version, text) catch {};
                    command.deinit(allocator);
                },
                .replace_document => |*replace| {
                    const text = takeBufferForServer(allocator, replace.buffer.take()) catch {
                        command.deinit(allocator);
                        return false;
                    };
                    self.server.replaceDocument(replace.uri, replace.version, text) catch {};
                    command.deinit(allocator);
                },
                .change_document => |*change| {
                    const changes = allocator.alloc(server_mod.ContentChange, change.changes.len) catch {
                        command.deinit(allocator);
                        return false;
                    };
                    defer allocator.free(changes);
                    for (change.changes, 0..) |item, index| {
                        changes[index] = .{
                            .range_offset = item.range_offset,
                            .range_length = item.range_length,
                            .text = item.text,
                        };
                    }
                    self.server.textDocument().didChange(.{ .text_document = .{ .uri = change.uri, .version = change.version }, .content_changes = changes }) catch {};
                    command.deinit(allocator);
                },
                .close_document => |uri| {
                    self.server.textDocument().didClose(.{ .text_document = .{ .uri = uri } });
                    command.deinit(allocator);
                },
                .configure_workspace => |uris| {
                    self.server.installWorkspaceUris(uris);
                    command.deinit(allocator);
                },
                .configure_preferred_md_path_extension_style => |style| {
                    self.server.config.preferred_md_path_extension_style = style;
                },
                .file_change => |change| {
                    const affected: ?[]server_mod.RevalidatedDocument =
                        self.server.applyFileChange(allocator, change.uri, change.kind) catch null;
                    command.deinit(allocator);
                    if (affected) |documents| {
                        if (documents.len > 0) {
                            self.postResult(0, .{ .revalidate_documents = documents });
                        } else {
                            allocator.free(documents);
                        }
                    }
                },
                .request => |*request| {
                    const payload = self.computeRequest(&request.kind);
                    self.postResult(request.id, payload);
                    command.deinit(allocator);
                },
                .cancel => {
                    // Requests are computed inline; the client already removed
                    // the handler, so a late result is discarded on delivery.
                },
                .shutdown => return true,
            }
            return false;
        }

        fn computeRequest(self: *ServerRuntime, kind: *const RequestKind) ResponsePayload {
            const allocator = self.client.allocator;
            var endpoint = self.server.textDocument();
            return switch (kind.*) {
                .document_symbols => |value| blk: {
                    endpoint.include_link_definitions = value.include_link_definitions;
                    const symbols = endpoint.documentSymbol(allocator, .{
                        .text_document = .{ .uri = value.uri },
                        .version = value.version,
                    }) catch break :blk .err;
                    break :blk .{ .document_symbols = symbols };
                },
                .folding_ranges => |value| blk: {
                    const ranges = endpoint.foldingRange(allocator, .{
                        .text_document = .{ .uri = value.uri },
                        .version = value.version,
                    }) catch break :blk .err;
                    break :blk .{ .folding_ranges = ranges };
                },
                .document_links => |value| blk: {
                    const links = endpoint.documentLink(allocator, .{
                        .text_document = .{ .uri = value.uri },
                        .version = value.version,
                    }) catch break :blk .err;
                    break :blk .{ .document_links = links };
                },
                .document_highlights => |value| blk: {
                    const highlights = self.server.documentHighlights(allocator, value.uri, value.version, value.position) catch break :blk .err;
                    break :blk .{ .document_highlights = highlights };
                },
                .definition => |value| blk: {
                    const location = self.server.definition(allocator, value.uri, value.version, value.position) catch break :blk .err;
                    break :blk .{ .definition = location };
                },
                .path_completions => |value| blk: {
                    endpoint.path_completions_enabled = value.enabled;
                    endpoint.include_workspace_header_completions = value.include_workspace_header_completions;
                    const list = endpoint.completion(allocator, .{
                        .text_document = .{ .uri = value.uri },
                        .version = value.version,
                        .position = lsp.Position.fromByteColumn(value.position.line, value.position.character) orelse break :blk .err,
                    }) catch break :blk .err;
                    break :blk .{ .path_completions = list };
                },
                .selection_ranges => |value| blk: {
                    const ranges = self.server.selectionRanges(allocator, value.uri, value.version, value.positions) catch break :blk .err;
                    break :blk .{ .selection_ranges = ranges };
                },
                .workspace_symbols => |value| blk: {
                    const symbols = self.server.workspaceSymbols(allocator, value.query) catch break :blk .err;
                    break :blk .{ .workspace_symbols = symbols };
                },
                .diagnostics => |value| blk: {
                    endpoint.diagnostic_options = value.options.options;
                    const result = endpoint.diagnostic(allocator, .{
                        .text_document = .{ .uri = value.uri },
                        .version = value.version,
                    }) catch break :blk .err;
                    break :blk .{ .diagnostics = result };
                },
                .references => |value| blk: {
                    const locations = self.server.references(allocator, value.uri, value.version, value.position, value.include_declaration) catch break :blk .err;
                    break :blk .{ .references = locations };
                },
                .resolve_link => |value| .{ .resolved_link = self.server.resolveDocumentLink(allocator, value.source, value.href) catch null },
                .file_references => |value| blk: {
                    const locations = self.server.fileReferences(allocator, value.resource) catch break :blk .err;
                    break :blk .{ .file_references = locations };
                },
                .prepare_rename => |value| blk: {
                    const prepared = self.server.prepareRename(allocator, value.uri, value.version, value.position) catch |err| switch (err) {
                        error.RenameNotSupported => break :blk .{ .rename_not_supported = {} },
                        else => break :blk .err,
                    };
                    break :blk .{ .prepare_rename = prepared };
                },
                .rename_edits => |value| blk: {
                    const edit = self.server.provideRenameEdits(allocator, value.uri, value.version, value.position, value.new_name) catch break :blk .err;
                    break :blk .{ .rename_edits = edit };
                },
                .hover => |value| blk: {
                    const hover = endpoint.hover(allocator, .{
                        .text_document = .{ .uri = value.uri },
                        .version = value.version,
                        .position = lsp.Position.fromByteColumn(value.position.line, value.position.character) orelse break :blk .err,
                    }) catch break :blk .err;
                    break :blk .{ .hover = hover };
                },
                .file_renames => |value| blk: {
                    const list = allocator.alloc(server_mod.FileRename, value.renames.len) catch break :blk .err;
                    defer allocator.free(list);
                    for (value.renames, list) |owned, *rename| {
                        rename.* = .{ .old_uri = owned.old_uri, .new_uri = owned.new_uri };
                    }
                    const edits = self.server.fileRenameEdits(allocator, list) catch break :blk .err;
                    break :blk .{ .file_renames = edits };
                },
                .code_actions => |value| blk: {
                    const actions = self.server.codeActions(allocator, value.uri, value.version, value.range, .{
                        .only = value.context.only,
                        .diagnostics = value.context.diagnostics,
                        .trigger_kind = value.context.trigger_kind,
                    }) catch break :blk .err;
                    break :blk .{ .code_actions = actions };
                },
            };
        }
    };

    fn pumpLoop(runtime: *ServerRuntime) void {
        const allocator = runtime.client.allocator;
        var buffer: [64]ServerCommand = undefined;
        var should_stop = false;
        while (!should_stop) {
            const count = runtime.parent_port.receiveBatch(runtime.server_io, &buffer) catch break;
            for (buffer[0..count]) |*command| {
                if (should_stop) {
                    command.deinit(allocator);
                    continue;
                }
                if (runtime.applyCommand(command)) should_stop = true;
            }
        }
    }

    const ServerThreadHooks = struct {
        pub const State = struct {
            server: MarkdownServer,
            runtime: ServerRuntime,
        };

        pub fn setup(state: *State, client: *Client, server_io: Io, parent_port: MarkdownWorker.ParentPort) !void {
            state.server = MarkdownServer.init(client.allocator, server_io);
            state.server.installWorkspace(&.{});
            state.runtime = .{
                .client = client,
                .server_io = server_io,
                .parent_port = parent_port,
                .server = &state.server,
            };
        }

        pub fn run(state: *State) void {
            pumpLoop(&state.runtime);
        }

        pub fn teardown(state: *State) void {
            state.server.deinit();
        }
    };
};
