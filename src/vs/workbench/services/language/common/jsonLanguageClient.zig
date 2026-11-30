// Native in-process JSON language client and worker runtime.
//
// Replaces the Node child-process LSP client with an in-process UTF-8 Zig
// `JsonService` running on a single lazily-started OS thread that owns a
// server-local `WindowIo` backed by the workbench's existing `worker_io`.
//
// Threading & ownership invariants:
// - The server OS thread creates, uses, and destroys `server_window_io` at a
//   stable address on its own stack. Main NEVER schedules on `server_io`.
// - Main enqueues typed commands onto a mutex-guarded inbox (`worker_io` mutex)
//   and signals a manual-reset `Io.Event`. The server pump fiber awaits that
//   event on `server_io` and resets it only while holding `inbox_mutex` with an
//   empty inbox so wakeups are never lost.
// - All blocking file/HTTP schema fetches execute via `WindowIo.workerCall` on
//   `worker_io`, suspending only their request fiber while the pump fiber keeps
//   applying document edits, cancellations, and configuration updates.
// - Shutdown enqueues `.shutdown`, cancels/joins all tracked request and timer
//   fibers on the server thread, calls `server_window_io.deinit()` on the
//   server thread root, and then main joins the OS thread.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const ui = @import("ui");
const WindowIo = ui.WindowIo;
const Window = @import("../../../../base/common/windowDispatch.zig");
const Cancellation = @import("../../../../base/common/cancellation.zig");
const strings = @import("../../../../base/common/strings.zig");
const jsonc = @import("jsonLanguageService/jsonc-parser/src/main.zig");
const ls_mod = @import("jsonLanguageService/vscode-json-languageservice/src/jsonLanguageService.zig");
const service_mod = @import("jsonLanguageService/server/jsonService.zig");
const schema_req_mod = @import("jsonSchemaRequestService.zig");
const req_types = @import("../../../../base/parts/request/common/request.zig");

pub const Position = ls_mod.Position;
pub const Range = ls_mod.Range;
pub const Diagnostic = ls_mod.Diagnostic;
pub const DiagnosticSeverity = ls_mod.types.DiagnosticSeverity;
pub const CompletionItem = ls_mod.CompletionItem;
pub const CompletionItemKind = ls_mod.types.CompletionItemKind;
pub const CompletionList = ls_mod.CompletionList;
pub const Hover = ls_mod.Hover;
pub const DocumentSymbol = ls_mod.DocumentSymbol;
pub const SymbolInformation = ls_mod.SymbolInformation;
pub const TextEdit = ls_mod.TextEdit;
pub const FormattingOptions = ls_mod.FormattingOptions;
pub const SortOptions = ls_mod.SortOptions;
pub const Color = ls_mod.Color;
pub const ColorInformation = ls_mod.ColorInformation;
pub const ColorPresentation = ls_mod.ColorPresentation;
pub const FoldingRange = ls_mod.FoldingRange;
pub const SelectionRange = ls_mod.SelectionRange;
pub const DocumentLink = ls_mod.DocumentLink;
pub const CodeAction = ls_mod.types.CodeAction;
pub const JSONLanguageStatus = ls_mod.JSONLanguageStatus;
pub const ContentChange = service_mod.ContentChange;
pub const JsonValue = jsonc.JsonValue;
pub const JsonServiceOptions = service_mod.JsonServiceOptions;
pub const JsonSchemaSetting = service_mod.JsonSchemaSetting;
pub const SchemaAssociation = service_mod.SchemaAssociation;
pub const SeverityLevel = ls_mod.types.SeverityLevel;
pub const SchemaRequestPolicy = schema_req_mod.SchemaRequestPolicy;
pub const TrustedDomainRule = schema_req_mod.TrustedDomainRule;
pub const SchemaRequestServiceErrors = schema_req_mod.SchemaRequestServiceErrors;
pub const default_trusted_domains = schema_req_mod.default_trusted_domains;
pub const jsonValueFromStdJson = service_mod.jsonValueFromStdJson;
pub const cloneJsonValue = service_mod.cloneJsonValue;

pub const Error = error{
    ServerUnavailable,
    RequestFailed,
    Canceled,
};

pub const Document = struct {
    client: ?*Client = null,
    uri: ?[]const u8 = null,
};

/// Owned UTF-8 text buffer with its originating thread-safe allocator,
/// produced from `TextModel.getValue`'s `String.toArrayList`.
pub const OwnedTextBuffer = struct {
    allocator: Allocator,
    list: std.ArrayListUnmanaged(u8),

    pub fn fromString(fallback_allocator: Allocator, s: *strings.String) Allocator.Error!OwnedTextBuffer {
        var managed = try s.toArrayList(fallback_allocator);
        return .{
            .allocator = managed.allocator,
            .list = managed.moveToUnmanaged(),
        };
    }

    pub fn deinit(self: *OwnedTextBuffer) void {
        self.list.deinit(self.allocator);
    }
};

pub const DiagnosticsCallback = struct {
    context: *anyopaque,
    complete: *const fn (*anyopaque, ?[]const Diagnostic) void,
};

pub const CompletionCallback = struct {
    context: *anyopaque,
    complete: *const fn (*anyopaque, ?*const CompletionList) void,
};

pub const HoverCallback = struct {
    context: *anyopaque,
    complete: *const fn (*anyopaque, ?*const Hover) void,
};

pub const DocumentSymbolsCallback = struct {
    context: *anyopaque,
    complete: *const fn (*anyopaque, ?[]const DocumentSymbol) void,
};

pub const ResponsePayload = union(enum) {
    diagnostics: []Diagnostic,
    completion: CompletionList,
    hover: ?Hover,
    document_symbols: []DocumentSymbol,
    document_symbols_flat: []SymbolInformation,
    formatting: []TextEdit,
    sort: []TextEdit,
    folding_ranges: []FoldingRange,
    selection_ranges: []SelectionRange,
    document_links: []DocumentLink,
    document_colors: []ColorInformation,
    color_presentations: []ColorPresentation,
    code_actions: []CodeAction,
    language_status: JSONLanguageStatus,
    err: void,

    pub fn deinit(self: *ResponsePayload, allocator: Allocator) void {
        switch (self.*) {
            .diagnostics => |list| {
                for (list) |*d| d.deinit(allocator);
                allocator.free(list);
            },
            .completion => |*cl| cl.deinit(allocator),
            .hover => |*h_opt| {
                if (h_opt.*) |*h| h.deinit(allocator);
            },
            .document_symbols => |list| {
                for (list) |*s| s.deinit(allocator);
                allocator.free(list);
            },
            .document_symbols_flat => |list| {
                for (list) |*s| s.deinit(allocator);
                allocator.free(list);
            },
            .formatting, .sort => |list| {
                for (list) |*e| e.deinit(allocator);
                allocator.free(list);
            },
            .folding_ranges => |list| allocator.free(list),
            .selection_ranges => |list| {
                for (list) |*sr| sr.deinit(allocator);
                allocator.free(list);
            },
            .document_links => |list| {
                for (list) |*l| l.deinit(allocator);
                allocator.free(list);
            },
            .document_colors => |list| allocator.free(list),
            .color_presentations => |list| {
                for (list) |*cp| cp.deinit(allocator);
                allocator.free(list);
            },
            .code_actions => |list| {
                for (list) |*ca| ca.deinit(allocator);
                allocator.free(list);
            },
            .language_status => |*st| st.deinit(allocator),
            .err => {},
        }
        self.* = .err;
    }
};

const Response = struct {
    id: u32,
    payload: ResponsePayload,
};

const PendingHandler = union(enum) {
    diagnostics: DiagnosticsCallback,
    completion: CompletionCallback,
    hover: HoverCallback,
    document_symbols: DocumentSymbolsCallback,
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
        if (self.payload) |*p| {
            p.deinit(self.allocator);
            self.payload = null;
        }
    }
};

const OwnedContentChange = struct {
    range: ?Range = null,
    range_offset: ?usize = null,
    range_length: ?usize = null,
    text: []u8,

    fn deinit(self: *OwnedContentChange, allocator: Allocator) void {
        allocator.free(self.text);
    }
};

const OwnedSchemaSettingCmd = struct {
    url: ?[]u8 = null,
    file_match: ?[][]u8 = null,
    schema: ?jsonc.JsonValue = null,
    folder_uri: ?[]u8 = null,

    fn deinit(self: *OwnedSchemaSettingCmd, allocator: Allocator) void {
        if (self.url) |u| allocator.free(u);
        if (self.file_match) |fm| {
            for (fm) |p| allocator.free(p);
            allocator.free(fm);
        }
        if (self.schema) |*s| s.deinit(allocator);
        if (self.folder_uri) |fu| allocator.free(fu);
    }
};

const OwnedAssociationCmd = struct {
    uri: []u8,
    file_match: [][]u8,
    folder_uri: ?[]u8 = null,

    fn deinit(self: *OwnedAssociationCmd, allocator: Allocator) void {
        allocator.free(self.uri);
        for (self.file_match) |p| allocator.free(p);
        allocator.free(self.file_match);
        if (self.folder_uri) |fu| allocator.free(fu);
    }
};

const OwnedTrustedDomain = struct {
    pattern: []u8,
    trusted: bool,
};

const OwnedPolicyCmd = struct {
    schema_download_enable: bool,
    workspace_trusted: bool,
    trusted_domains: ?[]OwnedTrustedDomain = null,
    configured_schema_urls: [][]u8 = &.{},
    proxy_url: ?[]u8 = null,
    proxy_authorization: ?[]u8 = null,
    timeout_ms: u32,

    fn deinit(self: *OwnedPolicyCmd, allocator: Allocator) void {
        if (self.trusted_domains) |tds| {
            for (tds) |r| allocator.free(r.pattern);
            allocator.free(tds);
        }
        if (self.configured_schema_urls.len > 0) {
            for (self.configured_schema_urls) |u| allocator.free(u);
            allocator.free(self.configured_schema_urls);
        }
        if (self.proxy_url) |p| allocator.free(p);
        if (self.proxy_authorization) |p| allocator.free(p);
    }
};

const RequestKind = union(enum) {
    diagnostics: []u8,
    completion: struct { uri: []u8, pos: Position },
    hover: struct { uri: []u8, pos: Position },
    document_symbols: []u8,
    document_symbols_flat: []u8,
    formatting: struct { uri: []u8, range: ?Range, options: FormattingOptions },
    sort: struct { uri: []u8, options: SortOptions },
    folding_ranges: []u8,
    selection_ranges: struct { uri: []u8, positions: []Position },
    document_links: []u8,
    document_colors: []u8,
    color_presentations: struct { color: Color, range: Range },
    code_actions: []u8,
    language_status: []u8,
    validate_content: struct { schema_uri: []u8, content: []u8 },

    fn deinit(self: *RequestKind, allocator: Allocator) void {
        switch (self.*) {
            .diagnostics, .document_symbols, .document_symbols_flat, .folding_ranges, .document_links, .document_colors, .code_actions, .language_status => |u| allocator.free(u),
            .completion => |v| allocator.free(v.uri),
            .hover => |v| allocator.free(v.uri),
            .formatting => |v| allocator.free(v.uri),
            .sort => |v| allocator.free(v.uri),
            .selection_ranges => |v| {
                allocator.free(v.uri);
                allocator.free(v.positions);
            },
            .color_presentations => {},
            .validate_content => |v| {
                allocator.free(v.schema_uri);
                allocator.free(v.content);
            },
        }
    }
};

const HttpTransportFn = *const fn (context: *anyopaque, allocator: Allocator, options: req_types.IRequestOptions, request: ui.HttpRequest) anyerror!ui.HttpResponse;

const ServerCommand = union(enum) {
    open_document: struct {
        uri: []u8,
        language_id: []u8,
        version: i64,
        buffer: OwnedTextBuffer,
    },
    change_document: struct {
        uri: []u8,
        version: i64,
        changes: []OwnedContentChange,
    },
    replace_document: struct {
        uri: []u8,
        version: i64,
        buffer: OwnedTextBuffer,
    },
    close_document: []u8,
    configure: struct {
        options: JsonServiceOptions,
        schemas: ?[]OwnedSchemaSettingCmd,
        policy: ?OwnedPolicyCmd,
    },
    set_schema_associations: []OwnedAssociationCmd,
    reset_schemas: [][]u8,
    set_http_transport: struct {
        transport: ?HttpTransportFn,
        context: ?*anyopaque,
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
                v.buffer.deinit();
            },
            .change_document => |*v| {
                allocator.free(v.uri);
                for (v.changes) |*c| c.deinit(allocator);
                allocator.free(v.changes);
            },
            .replace_document => |*v| {
                allocator.free(v.uri);
                v.buffer.deinit();
            },
            .close_document => |u| allocator.free(u),
            .configure => |*v| {
                if (v.schemas) |list| {
                    for (list) |*s| s.deinit(allocator);
                    allocator.free(list);
                }
                if (v.policy) |*p| p.deinit(allocator);
            },
            .set_schema_associations => |list| {
                for (list) |*a| a.deinit(allocator);
                allocator.free(list);
            },
            .reset_schemas => |list| {
                for (list) |u| allocator.free(u);
                allocator.free(list);
            },
            .set_http_transport => {},
            .request => |*r| r.kind.deinit(allocator),
            .cancel, .shutdown => {},
        }
    }
};

pub const Client = struct {
    allocator: Allocator,
    worker_io: Io,
    server_thread: ?std.Thread = null,
    server_thread_id: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    ready_event: Io.Event = .unset,
    start_failed: bool = false,

    // Main -> Server inbox (synchronized with `worker_io`)
    inbox_mutex: Io.Mutex = .init,
    inbox: std.ArrayListUnmanaged(ServerCommand) = .empty,
    inbox_event: Io.Event = .unset,

    // Server -> Main result queue (synchronized with `worker_io`)
    results_mutex: Io.Mutex = .init,
    results: std.ArrayListUnmanaged(Response) = .empty,
    results_cond: Io.Condition = .init,
    closed: bool = false,

    // Main-thread state
    next_id: u32 = 1,
    handlers: std.AutoHashMapUnmanaged(u32, PendingHandler) = .empty,
    dispatch_task: Window.Task = .{},

    pub fn start(allocator: Allocator, worker_io: Io) !*Client {
        const self = try allocator.create(Client);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .worker_io = worker_io,
        };
        self.server_thread = try std.Thread.spawn(.{}, serverThreadMain, .{self});
        self.ready_event.waitUncancelable(worker_io);
        if (self.start_failed) {
            if (self.server_thread) |t| t.join();
            self.server_thread = null;
            return Error.ServerUnavailable;
        }
        return self;
    }

    pub fn deinit(self: *Client) void {
        self.attachWindow(null);
        // Enqueue shutdown so server thread cancels/joins all fibers and calls WindowIo.deinit()
        self.enqueueCommand(.shutdown) catch {};
        if (self.server_thread) |t| {
            t.join();
            self.server_thread = null;
        }
        for (self.inbox.items) |*cmd| cmd.deinit(self.allocator);
        self.inbox.deinit(self.allocator);
        for (self.results.items) |*resp| resp.payload.deinit(self.allocator);
        self.results.deinit(self.allocator);
        self.handlers.deinit(self.allocator);
        self.allocator.destroy(self);
    }

    pub fn serverThreadId(self: *const Client) u64 {
        return self.server_thread_id.load(.acquire);
    }

    pub fn attachWindow(self: *Client, window: ?*Window.Queue) void {
        self.results_mutex.lockUncancelable(self.worker_io);
        defer self.results_mutex.unlock(self.worker_io);
        self.dispatch_task.schedule(null);
        self.dispatch_task = .{ .queue = window, .context = self, .run = dispatchReady, .progress = true };
        if (self.results.items.len != 0 or self.closed) self.dispatch_task.post();
    }

    pub fn hasWindow(self: *const Client) bool {
        return self.dispatch_task.queue != null;
    }

    fn dispatchReady(context: *anyopaque, _: i64, _: bool) bool {
        const self: *Client = @ptrCast(@alignCast(context));
        return self.dispatchResponses(false);
    }

    fn enqueueCommand(self: *Client, cmd: ServerCommand) Allocator.Error!void {
        self.inbox_mutex.lockUncancelable(self.worker_io);
        defer self.inbox_mutex.unlock(self.worker_io);
        try self.inbox.append(self.allocator, cmd);
        self.inbox_event.set(self.worker_io);
    }

    fn allocRequestId(self: *Client) u32 {
        const id = self.next_id;
        self.next_id +%= 1;
        if (self.next_id == 0) self.next_id = 1;
        return id;
    }

    // --- Non-blocking document & configuration commands ---

    pub fn openDocumentOwned(self: *Client, uri: []const u8, language_id: []const u8, version: i64, owned_buffer: OwnedTextBuffer) !void {
        var buf = owned_buffer;
        errdefer buf.deinit();
        const uri_copy = try self.allocator.dupe(u8, uri);
        errdefer self.allocator.free(uri_copy);
        const lang_copy = try self.allocator.dupe(u8, language_id);
        errdefer self.allocator.free(lang_copy);
        try self.enqueueCommand(.{ .open_document = .{
            .uri = uri_copy,
            .language_id = lang_copy,
            .version = version,
            .buffer = buf,
        } });
    }

    pub fn didOpen(self: *Client, uri: []const u8, language_id: []const u8, text: []const u8) !void {
        return self.didOpenVersion(uri, language_id, 1, text);
    }

    pub fn didOpenVersion(self: *Client, uri: []const u8, language_id: []const u8, version: i64, text: []const u8) !void {
        var list: std.ArrayListUnmanaged(u8) = .empty;
        errdefer list.deinit(self.allocator);
        try list.appendSlice(self.allocator, text);
        try self.openDocumentOwned(uri, language_id, version, .{ .allocator = self.allocator, .list = list });
    }

    pub fn didChangeContent(self: *Client, uri: []const u8, version: i64, changes: []const ContentChange) !void {
        const uri_copy = try self.allocator.dupe(u8, uri);
        errdefer self.allocator.free(uri_copy);
        const list = try self.allocator.alloc(OwnedContentChange, changes.len);
        var built: usize = 0;
        errdefer {
            for (list[0..built]) |*c| c.deinit(self.allocator);
            self.allocator.free(list);
        }
        for (changes, 0..) |c, i| {
            list[i] = .{
                .range = c.range,
                .range_offset = c.range_offset,
                .range_length = c.range_length,
                .text = try self.allocator.dupe(u8, c.text),
            };
            built = i + 1;
        }
        try self.enqueueCommand(.{ .change_document = .{
            .uri = uri_copy,
            .version = version,
            .changes = list,
        } });
    }

    pub fn replaceDocumentOwned(self: *Client, uri: []const u8, version: i64, owned_buffer: OwnedTextBuffer) !void {
        var buf = owned_buffer;
        errdefer buf.deinit();
        const uri_copy = try self.allocator.dupe(u8, uri);
        errdefer self.allocator.free(uri_copy);
        try self.enqueueCommand(.{ .replace_document = .{
            .uri = uri_copy,
            .version = version,
            .buffer = buf,
        } });
    }

    pub fn didChange(self: *Client, uri: []const u8, version: i64, text: []const u8) !void {
        var list: std.ArrayListUnmanaged(u8) = .empty;
        errdefer list.deinit(self.allocator);
        try list.appendSlice(self.allocator, text);
        try self.replaceDocumentOwned(uri, version, .{ .allocator = self.allocator, .list = list });
    }

    pub fn didClose(self: *Client, uri: []const u8) !void {
        const uri_copy = try self.allocator.dupe(u8, uri);
        errdefer self.allocator.free(uri_copy);
        try self.enqueueCommand(.{ .close_document = uri_copy });
    }

    pub fn configure(
        self: *Client,
        options: JsonServiceOptions,
        schemas: ?[]const JsonSchemaSetting,
        policy: ?SchemaRequestPolicy,
    ) !void {
        var owned_schemas: ?[]OwnedSchemaSettingCmd = null;
        errdefer if (owned_schemas) |list| {
            for (list) |*s| s.deinit(self.allocator);
            self.allocator.free(list);
        };
        if (schemas) |list| {
            const arr = try self.allocator.alloc(OwnedSchemaSettingCmd, list.len);
            var built: usize = 0;
            errdefer {
                for (arr[0..built]) |*s| s.deinit(self.allocator);
                self.allocator.free(arr);
            }
            for (list, 0..) |item, i| {
                const url = if (item.url) |u| try self.allocator.dupe(u8, u) else null;
                errdefer if (url) |u| self.allocator.free(u);
                const folder_uri = if (item.folder_uri) |fu| try self.allocator.dupe(u8, fu) else null;
                errdefer if (folder_uri) |fu| self.allocator.free(fu);
                var fm_copy: ?[][]u8 = null;
                if (item.file_match) |fm| {
                    const fm_arr = try self.allocator.alloc([]u8, fm.len);
                    var fm_built: usize = 0;
                    errdefer {
                        for (fm_arr[0..fm_built]) |p| self.allocator.free(p);
                        self.allocator.free(fm_arr);
                    }
                    for (fm, 0..) |p, j| {
                        fm_arr[j] = try self.allocator.dupe(u8, p);
                        fm_built = j + 1;
                    }
                    fm_copy = fm_arr;
                }
                errdefer if (fm_copy) |fm| {
                    for (fm) |p| self.allocator.free(p);
                    self.allocator.free(fm);
                };
                const s_copy: ?jsonc.JsonValue = if (item.schema) |sv| try cloneJsonValue(self.allocator, sv) else null;
                arr[i] = .{ .url = url, .file_match = fm_copy, .schema = s_copy, .folder_uri = folder_uri };
                built = i + 1;
            }
            owned_schemas = arr;
        }

        var owned_policy: ?OwnedPolicyCmd = null;
        errdefer if (owned_policy) |*p| p.deinit(self.allocator);
        if (policy) |p| {
            var op = OwnedPolicyCmd{
                .schema_download_enable = p.schema_download_enable,
                .workspace_trusted = p.workspace_trusted,
                .timeout_ms = p.timeout_ms,
            };
            errdefer op.deinit(self.allocator);
            if (p.trusted_domains) |tds| {
                const td_arr = try self.allocator.alloc(OwnedTrustedDomain, tds.len);
                var td_built: usize = 0;
                errdefer {
                    for (td_arr[0..td_built]) |r| self.allocator.free(r.pattern);
                    self.allocator.free(td_arr);
                }
                for (tds, 0..) |r, i| {
                    td_arr[i] = .{ .pattern = try self.allocator.dupe(u8, r.pattern), .trusted = r.trusted };
                    td_built = i + 1;
                }
                op.trusted_domains = td_arr;
            }
            if (p.configured_schema_urls.len > 0) {
                const urls = try self.allocator.alloc([]u8, p.configured_schema_urls.len);
                var u_built: usize = 0;
                errdefer {
                    for (urls[0..u_built]) |u| self.allocator.free(u);
                    self.allocator.free(urls);
                }
                for (p.configured_schema_urls, 0..) |u, i| {
                    urls[i] = try self.allocator.dupe(u8, u);
                    u_built = i + 1;
                }
                op.configured_schema_urls = urls;
            }
            if (p.proxy_url) |pu| op.proxy_url = try self.allocator.dupe(u8, pu);
            if (p.proxy_authorization) |pa| op.proxy_authorization = try self.allocator.dupe(u8, pa);
            owned_policy = op;
        }

        try self.enqueueCommand(.{ .configure = .{
            .options = options,
            .schemas = owned_schemas,
            .policy = owned_policy,
        } });
    }

    pub fn setSchemaAssociations(self: *Client, associations: []const SchemaAssociation) !void {
        const list = try self.allocator.alloc(OwnedAssociationCmd, associations.len);
        var built: usize = 0;
        errdefer {
            for (list[0..built]) |*a| a.deinit(self.allocator);
            self.allocator.free(list);
        }
        for (associations, 0..) |assoc, i| {
            const u = try self.allocator.dupe(u8, assoc.uri);
            errdefer self.allocator.free(u);
            const fm = try self.allocator.alloc([]u8, assoc.file_match.len);
            var fm_built: usize = 0;
            errdefer {
                for (fm[0..fm_built]) |p| self.allocator.free(p);
                self.allocator.free(fm);
            }
            for (assoc.file_match, 0..) |p, j| {
                fm[j] = try self.allocator.dupe(u8, p);
                fm_built = j + 1;
            }
            const fu = if (assoc.folder_uri) |f| try self.allocator.dupe(u8, f) else null;
            list[i] = .{ .uri = u, .file_match = fm, .folder_uri = fu };
            built = i + 1;
        }
        try self.enqueueCommand(.{ .set_schema_associations = list });
    }

    pub fn notifySchemaContentChanged(self: *Client, uris: []const []const u8) !void {
        const list = try self.allocator.alloc([]u8, uris.len);
        var built: usize = 0;
        errdefer {
            for (list[0..built]) |u| self.allocator.free(u);
            self.allocator.free(list);
        }
        for (uris, 0..) |u, i| {
            list[i] = try self.allocator.dupe(u8, u);
            built = i + 1;
        }
        try self.enqueueCommand(.{ .reset_schemas = list });
    }

    pub fn setHttpTransportForTest(self: *Client, transport: ?HttpTransportFn, context: ?*anyopaque) !void {
        try self.enqueueCommand(.{ .set_http_transport = .{
            .transport = transport,
            .context = context,
        } });
    }

    // --- Typed asynchronous request APIs (never block main thread) ---

    pub fn requestDiagnostics(self: *Client, uri: []const u8, callback: DiagnosticsCallback) !u32 {
        try self.handlers.ensureUnusedCapacity(self.allocator, 1);
        const uri_copy = try self.allocator.dupe(u8, uri);
        errdefer self.allocator.free(uri_copy);
        const id = self.allocRequestId();
        try self.enqueueCommand(.{ .request = .{ .id = id, .kind = .{ .diagnostics = uri_copy } } });
        self.handlers.putAssumeCapacity(id, .{ .diagnostics = callback });
        return id;
    }

    pub fn requestCompletion(self: *Client, uri: []const u8, line: u32, character: u32, callback: CompletionCallback) !u32 {
        try self.handlers.ensureUnusedCapacity(self.allocator, 1);
        const uri_copy = try self.allocator.dupe(u8, uri);
        errdefer self.allocator.free(uri_copy);
        const id = self.allocRequestId();
        try self.enqueueCommand(.{ .request = .{ .id = id, .kind = .{ .completion = .{ .uri = uri_copy, .pos = Position.create(line, character) } } } });
        self.handlers.putAssumeCapacity(id, .{ .completion = callback });
        return id;
    }

    pub fn requestHover(self: *Client, uri: []const u8, line: u32, character: u32, callback: HoverCallback) !u32 {
        try self.handlers.ensureUnusedCapacity(self.allocator, 1);
        const uri_copy = try self.allocator.dupe(u8, uri);
        errdefer self.allocator.free(uri_copy);
        const id = self.allocRequestId();
        try self.enqueueCommand(.{ .request = .{ .id = id, .kind = .{ .hover = .{ .uri = uri_copy, .pos = Position.create(line, character) } } } });
        self.handlers.putAssumeCapacity(id, .{ .hover = callback });
        return id;
    }

    pub fn requestDocumentSymbols(self: *Client, uri: []const u8, callback: DocumentSymbolsCallback) !u32 {
        try self.handlers.ensureUnusedCapacity(self.allocator, 1);
        const uri_copy = try self.allocator.dupe(u8, uri);
        errdefer self.allocator.free(uri_copy);
        const id = self.allocRequestId();
        try self.enqueueCommand(.{ .request = .{ .id = id, .kind = .{ .document_symbols = uri_copy } } });
        self.handlers.putAssumeCapacity(id, .{ .document_symbols = callback });
        return id;
    }

    pub fn cancel(self: *Client, id: u32) void {
        if (!self.handlers.remove(id)) return;
        self.enqueueCommand(.{ .cancel = id }) catch {};
    }

    // --- Synchronous / fiber-awaitable typed request APIs ---

    pub fn pullDiagnostics(self: *Client, uri: []const u8) ![]Diagnostic {
        const uri_copy = try self.allocator.dupe(u8, uri);
        errdefer self.allocator.free(uri_copy);
        var payload = try self.requestBlocking(.{ .diagnostics = uri_copy }, .None);
        switch (payload) {
            .diagnostics => |list| return list,
            else => {
                payload.deinit(self.allocator);
                return Error.RequestFailed;
            },
        }
    }

    pub fn completion(self: *Client, uri: []const u8, line: u32, character: u32) !CompletionList {
        const uri_copy = try self.allocator.dupe(u8, uri);
        errdefer self.allocator.free(uri_copy);
        var payload = try self.requestBlocking(.{ .completion = .{ .uri = uri_copy, .pos = Position.create(line, character) } }, .None);
        switch (payload) {
            .completion => |cl| return cl,
            else => {
                payload.deinit(self.allocator);
                return Error.RequestFailed;
            },
        }
    }

    pub fn hover(self: *Client, uri: []const u8, line: u32, character: u32) !?Hover {
        const uri_copy = try self.allocator.dupe(u8, uri);
        errdefer self.allocator.free(uri_copy);
        var payload = try self.requestBlocking(.{ .hover = .{ .uri = uri_copy, .pos = Position.create(line, character) } }, .None);
        switch (payload) {
            .hover => |h| return h,
            else => {
                payload.deinit(self.allocator);
                return Error.RequestFailed;
            },
        }
    }

    pub fn documentSymbols(self: *Client, uri: []const u8) ![]DocumentSymbol {
        const uri_copy = try self.allocator.dupe(u8, uri);
        errdefer self.allocator.free(uri_copy);
        var payload = try self.requestBlocking(.{ .document_symbols = uri_copy }, .None);
        switch (payload) {
            .document_symbols => |list| return list,
            else => {
                payload.deinit(self.allocator);
                return Error.RequestFailed;
            },
        }
    }

    pub fn documentSymbolsFlat(self: *Client, uri: []const u8) ![]SymbolInformation {
        const uri_copy = try self.allocator.dupe(u8, uri);
        errdefer self.allocator.free(uri_copy);
        var payload = try self.requestBlocking(.{ .document_symbols_flat = uri_copy }, .None);
        switch (payload) {
            .document_symbols_flat => |list| return list,
            else => {
                payload.deinit(self.allocator);
                return Error.RequestFailed;
            },
        }
    }

    pub fn formatting(self: *Client, uri: []const u8, tab_size: u32, insert_spaces: bool) ![]TextEdit {
        return self.formattingWithToken(uri, tab_size, insert_spaces, .None);
    }

    pub fn formattingWithToken(self: *Client, uri: []const u8, tab_size: u32, insert_spaces: bool, token: Cancellation.CancellationToken) ![]TextEdit {
        const uri_copy = try self.allocator.dupe(u8, uri);
        errdefer self.allocator.free(uri_copy);
        var payload = try self.requestBlocking(.{ .formatting = .{
            .uri = uri_copy,
            .range = null,
            .options = .{ .tab_size = tab_size, .insert_spaces = insert_spaces },
        } }, token);
        switch (payload) {
            .formatting => |list| return list,
            else => {
                payload.deinit(self.allocator);
                return Error.RequestFailed;
            },
        }
    }

    pub fn rangeFormatting(self: *Client, uri: []const u8, range: ?Range, options: FormattingOptions, token: Cancellation.CancellationToken) ![]TextEdit {
        const uri_copy = try self.allocator.dupe(u8, uri);
        errdefer self.allocator.free(uri_copy);
        var payload = try self.requestBlocking(.{ .formatting = .{ .uri = uri_copy, .range = range, .options = options } }, token);
        switch (payload) {
            .formatting => |list| return list,
            else => {
                payload.deinit(self.allocator);
                return Error.RequestFailed;
            },
        }
    }

    pub fn sortDocument(self: *Client, uri: []const u8, options: SortOptions) ![]TextEdit {
        const uri_copy = try self.allocator.dupe(u8, uri);
        errdefer self.allocator.free(uri_copy);
        var payload = try self.requestBlocking(.{ .sort = .{ .uri = uri_copy, .options = options } }, .None);
        switch (payload) {
            .sort => |list| return list,
            else => {
                payload.deinit(self.allocator);
                return Error.RequestFailed;
            },
        }
    }

    pub fn foldingRanges(self: *Client, uri: []const u8) ![]FoldingRange {
        const uri_copy = try self.allocator.dupe(u8, uri);
        errdefer self.allocator.free(uri_copy);
        var payload = try self.requestBlocking(.{ .folding_ranges = uri_copy }, .None);
        switch (payload) {
            .folding_ranges => |list| return list,
            else => {
                payload.deinit(self.allocator);
                return Error.RequestFailed;
            },
        }
    }

    pub fn selectionRanges(self: *Client, uri: []const u8, positions: []const Position) ![]SelectionRange {
        const uri_copy = try self.allocator.dupe(u8, uri);
        errdefer self.allocator.free(uri_copy);
        const pos_copy = try self.allocator.dupe(Position, positions);
        errdefer self.allocator.free(pos_copy);
        var payload = try self.requestBlocking(.{ .selection_ranges = .{ .uri = uri_copy, .positions = pos_copy } }, .None);
        switch (payload) {
            .selection_ranges => |list| return list,
            else => {
                payload.deinit(self.allocator);
                return Error.RequestFailed;
            },
        }
    }

    pub fn documentLinks(self: *Client, uri: []const u8) ![]DocumentLink {
        const uri_copy = try self.allocator.dupe(u8, uri);
        errdefer self.allocator.free(uri_copy);
        var payload = try self.requestBlocking(.{ .document_links = uri_copy }, .None);
        switch (payload) {
            .document_links => |list| return list,
            else => {
                payload.deinit(self.allocator);
                return Error.RequestFailed;
            },
        }
    }

    pub fn documentColors(self: *Client, uri: []const u8) ![]ColorInformation {
        const uri_copy = try self.allocator.dupe(u8, uri);
        errdefer self.allocator.free(uri_copy);
        var payload = try self.requestBlocking(.{ .document_colors = uri_copy }, .None);
        switch (payload) {
            .document_colors => |list| return list,
            else => {
                payload.deinit(self.allocator);
                return Error.RequestFailed;
            },
        }
    }

    pub fn colorPresentations(self: *Client, color: Color, range: Range) ![]ColorPresentation {
        var payload = try self.requestBlocking(.{ .color_presentations = .{ .color = color, .range = range } }, .None);
        switch (payload) {
            .color_presentations => |list| return list,
            else => {
                payload.deinit(self.allocator);
                return Error.RequestFailed;
            },
        }
    }

    pub fn codeActions(self: *Client, uri: []const u8) ![]CodeAction {
        const uri_copy = try self.allocator.dupe(u8, uri);
        errdefer self.allocator.free(uri_copy);
        var payload = try self.requestBlocking(.{ .code_actions = uri_copy }, .None);
        switch (payload) {
            .code_actions => |list| return list,
            else => {
                payload.deinit(self.allocator);
                return Error.RequestFailed;
            },
        }
    }

    pub fn languageStatus(self: *Client, uri: []const u8) !JSONLanguageStatus {
        const uri_copy = try self.allocator.dupe(u8, uri);
        errdefer self.allocator.free(uri_copy);
        var payload = try self.requestBlocking(.{ .language_status = uri_copy }, .None);
        switch (payload) {
            .language_status => |st| return st,
            else => {
                payload.deinit(self.allocator);
                return Error.RequestFailed;
            },
        }
    }

    pub fn validateContent(self: *Client, schema_uri: []const u8, content: []const u8) ![]Diagnostic {
        const s_copy = try self.allocator.dupe(u8, schema_uri);
        errdefer self.allocator.free(s_copy);
        const c_copy = try self.allocator.dupe(u8, content);
        errdefer self.allocator.free(c_copy);
        var payload = try self.requestBlocking(.{ .validate_content = .{ .schema_uri = s_copy, .content = c_copy } }, .None);
        switch (payload) {
            .diagnostics => |list| return list,
            else => {
                payload.deinit(self.allocator);
                return Error.RequestFailed;
            },
        }
    }

    fn requestBlocking(self: *Client, kind_in: RequestKind, token: Cancellation.CancellationToken) !ResponsePayload {
        var kind = kind_in;
        if (self.dispatch_task.queue) |window| {
            if (!WindowIo.inFiber(window.io)) {
                kind.deinit(self.allocator);
                return error.NotInWindowFiber;
            }
            token.throwIfCancellationRequested() catch |err| {
                kind.deinit(self.allocator);
                return err;
            };
            var awaiter = AwaitResponse{ .io = window.io, .allocator = self.allocator };
            defer awaiter.deinitPayload();
            const subscription = try token.onCancellationRequested(Cancellation.CancellationListener.from(AwaitResponse, &awaiter, AwaitResponse.canceled));
            defer subscription.dispose();
            try self.handlers.ensureUnusedCapacity(self.allocator, 1);
            const id = self.allocRequestId();
            self.enqueueCommand(.{ .request = .{ .id = id, .kind = kind } }) catch |err| {
                kind.deinit(self.allocator);
                return err;
            };
            self.handlers.putAssumeCapacity(id, .{ .awaiter = &awaiter });
            defer self.cancel(id);
            try awaiter.event.wait(window.io);
            try token.throwIfCancellationRequested();
            const payload = awaiter.payload orelse return Error.ServerUnavailable;
            awaiter.payload = null;
            return payload;
        }

        // Non-window blocking wait (tests / preview)
        token.throwIfCancellationRequested() catch |err| {
            kind.deinit(self.allocator);
            return err;
        };
        const id = self.allocRequestId();
        self.enqueueCommand(.{ .request = .{ .id = id, .kind = kind } }) catch |err| {
            kind.deinit(self.allocator);
            return err;
        };
        const resp = (try self.nextResponse(id, true)) orelse return Error.ServerUnavailable;
        return resp.payload;
    }

    fn nextResponse(self: *Client, id: ?u32, wait: bool) !?Response {
        self.results_mutex.lockUncancelable(self.worker_io);
        defer self.results_mutex.unlock(self.worker_io);
        while (true) {
            for (self.results.items, 0..) |resp, i| {
                if (id == null or resp.id == id.?) {
                    return self.results.orderedRemove(i);
                }
            }
            if (self.closed) return Error.ServerUnavailable;
            if (!wait) return null;
            self.results_cond.waitUncancelable(self.worker_io, &self.results_mutex);
        }
    }

    pub fn dispatchResponses(self: *Client, wait: bool) bool {
        var completed = false;
        while (true) {
            var resp = (self.nextResponse(null, wait and !completed and self.handlers.count() != 0) catch {
                while (self.handlers.count() != 0) {
                    var keys = self.handlers.keyIterator();
                    const key = keys.next().?.*;
                    const removed = self.handlers.fetchRemove(key).?;
                    deliverNil(removed.value);
                    completed = true;
                }
                return completed;
            }) orelse return completed;

            const pending = self.handlers.fetchRemove(resp.id) orelse {
                resp.payload.deinit(self.allocator);
                continue;
            };
            switch (pending.value) {
                .awaiter => |a| a.deliver(resp.payload),
                .diagnostics => |cb| {
                    defer resp.payload.deinit(self.allocator);
                    switch (resp.payload) {
                        .diagnostics => |list| cb.complete(cb.context, list),
                        else => cb.complete(cb.context, null),
                    }
                },
                .completion => |cb| {
                    defer resp.payload.deinit(self.allocator);
                    switch (resp.payload) {
                        .completion => |*cl| cb.complete(cb.context, cl),
                        else => cb.complete(cb.context, null),
                    }
                },
                .hover => |cb| {
                    defer resp.payload.deinit(self.allocator);
                    switch (resp.payload) {
                        .hover => |*h_opt| cb.complete(cb.context, if (h_opt.*) |*h| h else null),
                        else => cb.complete(cb.context, null),
                    }
                },
                .document_symbols => |cb| {
                    defer resp.payload.deinit(self.allocator);
                    switch (resp.payload) {
                        .document_symbols => |list| cb.complete(cb.context, list),
                        else => cb.complete(cb.context, null),
                    }
                },
            }
            completed = true;
        }
    }

    fn deliverNil(handler: PendingHandler) void {
        switch (handler) {
            .awaiter => |a| a.deliver(null),
            .diagnostics => |cb| cb.complete(cb.context, null),
            .completion => |cb| cb.complete(cb.context, null),
            .hover => |cb| cb.complete(cb.context, null),
            .document_symbols => |cb| cb.complete(cb.context, null),
        }
    }

    fn postResult(self: *Client, id: u32, payload_in: ResponsePayload) void {
        var payload = payload_in;
        self.results_mutex.lockUncancelable(self.worker_io);
        self.results.append(self.allocator, .{ .id = id, .payload = payload }) catch {
            self.results_mutex.unlock(self.worker_io);
            payload.deinit(self.allocator);
            return;
        };
        self.results_cond.broadcast(self.worker_io);
        self.dispatch_task.post();
        self.results_mutex.unlock(self.worker_io);
    }

    // --- Server OS Thread & Server-Local WindowIo Runtime ---

    const ActiveRequest = struct {
        id: u32,
        kind: RequestKind,
        future: Io.Future(void) = undefined,
        canceled: bool = false,
        done_next: ?*ActiveRequest = null,
    };

    const ServerRuntime = struct {
        client: *Client,
        server_io: Io,
        schema_req: *schema_req_mod.JsonSchemaRequestService,
        service: *service_mod.JsonService,
        active_requests: std.ArrayListUnmanaged(*ActiveRequest) = .empty,
        done_head: ?*ActiveRequest = null,
        reaper_group: Io.Group = .init,
        shutting_down: bool = false,

        fn nowMs(self: *const ServerRuntime) i64 {
            return std.Io.Timestamp.now(self.client.worker_io, .awake).toMilliseconds();
        }

        fn reapDone(self: *ServerRuntime) void {
            while (self.done_head) |req| {
                self.done_head = req.done_next;
                req.done_next = null;
                req.future.await(self.server_io);
                req.kind.deinit(self.client.allocator);
                self.client.allocator.destroy(req);
            }
        }

        fn removeActive(self: *ServerRuntime, target: *ActiveRequest) bool {
            for (self.active_requests.items, 0..) |item, idx| {
                if (item == target) {
                    _ = self.active_requests.swapRemove(idx);
                    return true;
                }
            }
            return false;
        }

        fn cancelRequestById(self: *ServerRuntime, id: u32) void {
            for (self.active_requests.items, 0..) |req, idx| {
                if (req.id == id) {
                    _ = self.active_requests.swapRemove(idx);
                    req.canceled = true;
                    self.reaper_group.async(self.server_io, cancelAndReapRequest, .{ self, req });
                    return;
                }
            }
        }

        fn cancelAllActive(self: *ServerRuntime) void {
            while (self.active_requests.pop()) |req| {
                req.canceled = true;
                self.reaper_group.async(self.server_io, cancelAndReapRequest, .{ self, req });
            }
        }

        fn cancelAndReapRequest(self: *ServerRuntime, req: *ActiveRequest) void {
            req.future.cancel(self.server_io);
            req.kind.deinit(self.client.allocator);
            self.client.allocator.destroy(req);
        }

        fn executeRequestFiber(self: *ServerRuntime, req: *ActiveRequest) void {
            defer {
                if (self.removeActive(req)) {
                    req.done_next = self.done_head;
                    self.done_head = req;
                }
            }
            if (req.canceled or self.shutting_down) return;
            const payload = self.computeRequest(&req.kind);
            if (req.canceled or self.shutting_down) {
                var p = payload;
                p.deinit(self.client.allocator);
                return;
            }
            self.client.postResult(req.id, payload);
        }

        fn computeRequest(self: *ServerRuntime, kind: *const RequestKind) ResponsePayload {
            const alloc = self.client.allocator;
            const now = self.nowMs();
            return switch (kind.*) {
                .diagnostics => |uri| blk: {
                    const snap = self.service.retainDocument(uri) orelse break :blk .{ .diagnostics = alloc.alloc(Diagnostic, 0) catch break :blk .err };
                    defer snap.release();
                    const inst = self.service.retainLanguageService();
                    defer inst.release();
                    const res = self.service.validateSnapshot(alloc, snap, inst, now) catch break :blk .err;
                    break :blk .{ .diagnostics = res };
                },
                .completion => |v| blk: {
                    const snap = self.service.retainDocument(v.uri) orelse break :blk .{ .completion = .{} };
                    defer snap.release();
                    const inst = self.service.retainLanguageService();
                    defer inst.release();
                    const res = self.service.doCompleteSnapshot(alloc, snap, inst, v.pos, now) catch break :blk .err;
                    break :blk .{ .completion = res };
                },
                .hover => |v| blk: {
                    const snap = self.service.retainDocument(v.uri) orelse break :blk .{ .hover = null };
                    defer snap.release();
                    const inst = self.service.retainLanguageService();
                    defer inst.release();
                    const res = self.service.doHoverSnapshot(alloc, snap, inst, v.pos, now) catch break :blk .err;
                    break :blk .{ .hover = res };
                },
                .document_symbols => |uri| blk: {
                    const snap = self.service.retainDocument(uri) orelse break :blk .{ .document_symbols = alloc.alloc(DocumentSymbol, 0) catch break :blk .err };
                    defer snap.release();
                    const inst = self.service.retainLanguageService();
                    defer inst.release();
                    const res = self.service.findDocumentSymbolsSnapshot(alloc, snap, inst, now) catch break :blk .err;
                    break :blk .{ .document_symbols = res };
                },
                .document_symbols_flat => |uri| blk: {
                    const res = self.service.findDocumentSymbolsFlat(alloc, uri, now) catch break :blk .err;
                    break :blk .{ .document_symbols_flat = res };
                },
                .formatting => |v| blk: {
                    const res = self.service.format(alloc, v.uri, v.range, v.options) catch break :blk .err;
                    break :blk .{ .formatting = res };
                },
                .sort => |v| blk: {
                    const res = self.service.sort(alloc, v.uri, v.options) catch break :blk .err;
                    break :blk .{ .sort = res };
                },
                .folding_ranges => |uri| blk: {
                    const res = self.service.getFoldingRanges(alloc, uri) catch break :blk .err;
                    break :blk .{ .folding_ranges = res };
                },
                .selection_ranges => |v| blk: {
                    const res = self.service.getSelectionRanges(alloc, v.uri, v.positions, now) catch break :blk .err;
                    break :blk .{ .selection_ranges = res };
                },
                .document_links => |uri| blk: {
                    const res = self.service.findLinks(alloc, uri, now) catch break :blk .err;
                    break :blk .{ .document_links = res };
                },
                .document_colors => |uri| blk: {
                    const snap = self.service.retainDocument(uri) orelse break :blk .{ .document_colors = alloc.alloc(ColorInformation, 0) catch break :blk .err };
                    defer snap.release();
                    const inst = self.service.retainLanguageService();
                    defer inst.release();
                    const res = self.service.findDocumentColorsSnapshot(alloc, snap, inst, now) catch break :blk .err;
                    break :blk .{ .document_colors = res };
                },
                .color_presentations => |v| blk: {
                    const res = service_mod.JsonService.getColorPresentations(alloc, v.color, v.range) catch break :blk .err;
                    break :blk .{ .color_presentations = res };
                },
                .code_actions => |uri| blk: {
                    const res = self.service.getCodeActions(alloc, uri) catch break :blk .err;
                    break :blk .{ .code_actions = res };
                },
                .language_status => |uri| blk: {
                    const res = self.service.getLanguageStatus(alloc, uri, now) catch break :blk .err;
                    break :blk .{ .language_status = res };
                },
                .validate_content => |v| blk: {
                    const res = self.service.validateContent(alloc, v.schema_uri, v.content) catch break :blk .err;
                    break :blk .{ .diagnostics = res };
                },
            };
        }

        fn applyCommand(self: *ServerRuntime, cmd: *ServerCommand) bool {
            const alloc = self.client.allocator;
            switch (cmd.*) {
                .open_document => |*v| {
                    const buf = v.buffer;
                    // Ownership transfers to JsonService (or freed on error)
                    self.service.openDocument(v.uri, v.language_id, v.version, buf.allocator, buf.list) catch {
                        var b = buf;
                        b.deinit();
                    };
                    alloc.free(v.uri);
                    alloc.free(v.language_id);
                    cmd.* = .shutdown; // prevent double free
                },
                .change_document => |*v| {
                    var changes_buf = alloc.alloc(ContentChange, v.changes.len) catch {
                        cmd.deinit(alloc);
                        return false;
                    };
                    defer alloc.free(changes_buf);
                    for (v.changes, 0..) |c, i| {
                        changes_buf[i] = .{
                            .range = c.range,
                            .range_offset = c.range_offset,
                            .range_length = c.range_length,
                            .text = c.text,
                        };
                    }
                    _ = self.service.changeDocument(v.uri, v.version, changes_buf) catch {};
                    cmd.deinit(alloc);
                },
                .replace_document => |*v| {
                    const buf = v.buffer;
                    _ = self.service.replaceDocument(v.uri, v.version, buf.allocator, buf.list) catch {};
                    alloc.free(v.uri);
                    cmd.* = .shutdown; // buffer transferred
                },
                .close_document => |u| {
                    self.service.closeDocument(u);
                    alloc.free(u);
                },
                .configure => |*v| {
                    defer cmd.deinit(alloc);
                    if (v.policy) |*p| {
                        var td_slice: ?[]TrustedDomainRule = null;
                        if (p.trusted_domains) |tds| {
                            const arr = alloc.alloc(TrustedDomainRule, tds.len) catch null;
                            if (arr) |a| {
                                for (tds, 0..) |r, i| a[i] = .{ .pattern = r.pattern, .trusted = r.trusted };
                                td_slice = a;
                            }
                        }
                        defer if (td_slice) |a| alloc.free(a);
                        const cfg_urls = alloc.alloc([]const u8, p.configured_schema_urls.len) catch null;
                        defer if (cfg_urls) |cu| alloc.free(cu);
                        if (cfg_urls) |cu| {
                            for (p.configured_schema_urls, 0..) |u, i| cu[i] = u;
                        }
                        self.schema_req.configurePolicy(.{
                            .schema_download_enable = p.schema_download_enable,
                            .workspace_trusted = p.workspace_trusted,
                            .trusted_domains = td_slice,
                            .configured_schema_urls = if (cfg_urls) |cu| cu else &.{},
                            .proxy_url = p.proxy_url,
                            .proxy_authorization = p.proxy_authorization,
                            .timeout_ms = p.timeout_ms,
                        }) catch {};
                    }
                    var schema_settings_buf: ?[]JsonSchemaSetting = null;
                    var fm_buffers: std.ArrayListUnmanaged([][]const u8) = .empty;
                    defer {
                        for (fm_buffers.items) |b| alloc.free(b);
                        fm_buffers.deinit(alloc);
                        if (schema_settings_buf) |b| alloc.free(b);
                    }
                    if (v.schemas) |list| {
                        if (alloc.alloc(JsonSchemaSetting, list.len)) |arr| {
                            for (list, 0..) |item, i| {
                                var fm_view: ?[]const []const u8 = null;
                                if (item.file_match) |fm| {
                                    if (alloc.alloc([]const u8, fm.len)) |fmb| {
                                        for (fm, 0..) |p, j| fmb[j] = p;
                                        fm_buffers.append(alloc, fmb) catch {};
                                        fm_view = fmb;
                                    } else |_| {}
                                }
                                arr[i] = .{
                                    .url = item.url,
                                    .file_match = fm_view,
                                    .schema = item.schema,
                                    .folder_uri = item.folder_uri,
                                };
                            }
                            schema_settings_buf = arr;
                        } else |_| {}
                    }
                    self.service.configure(v.options, schema_settings_buf) catch {};
                },
                .set_schema_associations => |list| {
                    defer cmd.deinit(alloc);
                    var assoc_buf = alloc.alloc(SchemaAssociation, list.len) catch return false;
                    defer alloc.free(assoc_buf);
                    var fm_buffers: std.ArrayListUnmanaged([][]const u8) = .empty;
                    defer {
                        for (fm_buffers.items) |b| alloc.free(b);
                        fm_buffers.deinit(alloc);
                    }
                    for (list, 0..) |a, i| {
                        const fmb = alloc.alloc([]const u8, a.file_match.len) catch return false;
                        for (a.file_match, 0..) |p, j| fmb[j] = p;
                        fm_buffers.append(alloc, fmb) catch {};
                        assoc_buf[i] = .{ .uri = a.uri, .file_match = fmb, .folder_uri = a.folder_uri };
                    }
                    self.service.setSchemaAssociations(assoc_buf) catch {};
                },
                .reset_schemas => |list| {
                    defer cmd.deinit(alloc);
                    const views = alloc.alloc([]const u8, list.len) catch return false;
                    defer alloc.free(views);
                    for (list, 0..) |u, i| views[i] = u;
                    _ = self.service.resetSchemas(views) catch {};
                },
                .set_http_transport => |v| {
                    self.schema_req.setHttpTransport(v.transport, v.context);
                },
                .request => |*r| {
                    const req = alloc.create(ActiveRequest) catch {
                        r.kind.deinit(alloc);
                        self.client.postResult(r.id, .err);
                        return false;
                    };
                    req.* = .{ .id = r.id, .kind = r.kind };
                    self.active_requests.append(alloc, req) catch {
                        req.kind.deinit(alloc);
                        alloc.destroy(req);
                        self.client.postResult(r.id, .err);
                        return false;
                    };
                    req.future = self.server_io.concurrent(ServerRuntime.executeRequestFiber, .{ self, req }) catch {
                        _ = self.removeActive(req);
                        ServerRuntime.executeRequestFiber(self, req);
                        req.kind.deinit(alloc);
                        alloc.destroy(req);
                        return false;
                    };
                },
                .cancel => |id| {
                    self.cancelRequestById(id);
                },
                .shutdown => {
                    self.shutting_down = true;
                    return true;
                },
            }
            return false;
        }
    };

    fn cacheCleanupFiber(server: *ServerRuntime) void {
        while (!server.shutting_down) {
            server.server_io.sleep(.fromMilliseconds(60_000), .awake) catch return;
            if (server.shutting_down) return;
            server.service.pruneModelCache(server.nowMs());
        }
    }

    fn pumpLoop(server: *ServerRuntime) void {
        const client = server.client;
        var batch: std.ArrayListUnmanaged(ServerCommand) = .empty;
        defer batch.deinit(client.allocator);

        var cleanup_future = server.server_io.concurrent(cacheCleanupFiber, .{server}) catch null;

        while (true) {
            server.reapDone();

            client.inbox_mutex.lockUncancelable(client.worker_io);
            if (client.inbox.items.len == 0) {
                // Reset ONLY while holding `inbox_mutex` with an empty inbox
                // so a concurrent main-thread enqueue can never lose a wakeup.
                client.inbox_event.reset();
                client.inbox_mutex.unlock(client.worker_io);
                client.inbox_event.wait(server.server_io) catch break;
                continue;
            }
            // Swap inbox into local batch so we release the mutex immediately.
            std.mem.swap(std.ArrayListUnmanaged(ServerCommand), &client.inbox, &batch);
            client.inbox_mutex.unlock(client.worker_io);

            var should_stop = false;
            for (batch.items) |*cmd| {
                if (should_stop) {
                    cmd.deinit(client.allocator);
                    continue;
                }
                if (server.applyCommand(cmd)) {
                    should_stop = true;
                }
            }
            batch.clearRetainingCapacity();

            if (should_stop) break;
        }

        // Ordered shutdown on the server thread: cancel & join all fibers
        // before returning to the server root which calls `WindowIo.deinit()`.
        server.shutting_down = true;
        if (cleanup_future) |*cf| cf.cancel(server.server_io);
        server.cancelAllActive();
        server.reaper_group.await(server.server_io) catch {};
        server.reapDone();
    }

    fn serverThreadMain(self: *Client) void {
        self.server_thread_id.store(@intCast(std.Thread.getCurrentId()), .release);

        var server_window_io = WindowIo.init(self.allocator, self.worker_io) catch {
            self.start_failed = true;
            self.ready_event.set(self.worker_io);
            return;
        };
        const server_io = server_window_io.io();

        var schema_req = schema_req_mod.JsonSchemaRequestService.init(self.allocator, server_io);
        const service = service_mod.JsonService.init(self.allocator, schema_req.interface(), .{}) catch {
            schema_req.deinit();
            server_window_io.deinit();
            self.start_failed = true;
            self.ready_event.set(self.worker_io);
            return;
        };

        var runtime = ServerRuntime{
            .client = self,
            .server_io = server_io,
            .schema_req = &schema_req,
            .service = service,
        };

        self.ready_event.set(self.worker_io);

        // Run pump fiber on server_io and await completion on server thread root.
        var pump_future = server_io.concurrent(pumpLoop, .{&runtime}) catch {
            pumpLoop(&runtime);
            // Fall through to cleanup
            service.deinit();
            schema_req.deinit();
            runtime.active_requests.deinit(self.allocator);
            server_window_io.deinit();
            self.markClosed();
            return;
        };
        pump_future.await(server_io);

        // All fibers are now joined; tear down service and server-local WindowIo
        // on the server thread before exiting so main can join the OS thread.
        service.deinit();
        schema_req.deinit();
        runtime.active_requests.deinit(self.allocator);
        server_window_io.deinit();
        self.markClosed();
    }

    fn markClosed(self: *Client) void {
        self.results_mutex.lockUncancelable(self.worker_io);
        self.closed = true;
        self.results_cond.broadcast(self.worker_io);
        self.dispatch_task.post();
        self.results_mutex.unlock(self.worker_io);
    }
};
