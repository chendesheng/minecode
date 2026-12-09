// Port of the schema loading, trust gating, and URL pattern matching logic from
// `vscode/extensions/json-language-features/client/src/jsonClient.ts` and
// `vscode/extensions/json-language-features/client/src/utils/urlMatch.ts`.
//
// Implements `SchemaRequestService` for `file:` (via `stdUri.zig` / `uri.zig`)
// and `http:`/`https:` (via `RequestService` with download gating, workspace
// trust, trusted-domain matching, proxy forwarding, and bounded cancellation).
// All blocking file and HTTP work runs inside `WorkerIo.workerCall` on the
// backing `worker_io` so the server's `WorkerIo` thread stays responsive.
//
// Known gaps documented in `docs/design.md` (Language features and built-in
// extensions):
// - `http.proxyStrictSSL` is not yet wired in `RequestService` (TLS uses system CA).
// - Reading unsaved open schema documents from editor buffers is not yet wired.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const ui = @import("ui");
const WorkerIo = ui.WorkerIo;
const RequestService = @import("../../../../platform/request/node/requestService.zig").RequestService;
const IRequestOptions = @import("../../../../base/parts/request/common/request.zig").IRequestOptions;
const ls_mod = @import("jsonLanguageService/vscode-json-languageservice/src/jsonLanguageService.zig");
const types = ls_mod.types;
const uri_util = ls_mod.uri;

pub const SchemaRequestResult = types.SchemaRequestResult;
pub const SchemaRequestService = types.SchemaRequestService;

pub const max_schema_bytes: usize = 16 * 1024 * 1024;
pub const default_timeout_ms: u32 = 30_000;

/// Error codes matching `SchemaRequestServiceErrors` in upstream `jsonClient.ts`.
pub const SchemaRequestServiceErrors = enum(u32) {
    UntrustedWorkspaceError = 1,
    UntrustedSchemaError = 2,
    OpenTextDocumentAccessError = 3,
    HTTPDisabledError = 4,
    HTTPError = 5,
    VSCodeAccessError = 6,
    UntitledAccessError = 7,
};

pub const TrustedDomainRule = struct {
    pattern: []const u8,
    trusted: bool,
};

/// Default trusted schema domains from upstream
/// `vscode/extensions/json-language-features/package.json`.
pub const default_trusted_domains = [_]TrustedDomainRule{
    .{ .pattern = "https://schemastore.azurewebsites.net/", .trusted = true },
    .{ .pattern = "https://raw.githubusercontent.com/microsoft/vscode/", .trusted = true },
    .{ .pattern = "https://raw.githubusercontent.com/devcontainers/spec/", .trusted = true },
    .{ .pattern = "https://www.schemastore.org/", .trusted = true },
    .{ .pattern = "https://json.schemastore.org/", .trusted = true },
    .{ .pattern = "https://spec.openapis.org/", .trusted = true },
    .{ .pattern = "https://json-schema.org/", .trusted = true },
    .{ .pattern = "https://developer.microsoft.com/json-schemas/", .trusted = true },
};

pub const SchemaRequestPolicy = struct {
    schema_download_enable: bool = true,
    workspace_trusted: bool = true,
    /// When `null`, uses `default_trusted_domains`.
    trusted_domains: ?[]const TrustedDomainRule = null,
    /// Schema URLs explicitly configured in `json.schemas` or associations
    /// (implicitly trusted per upstream `jsonClient.ts`).
    configured_schema_urls: []const []const u8 = &.{},
    proxy_url: ?[]const u8 = null,
    proxy_authorization: ?[]const u8 = null,
    timeout_ms: u32 = default_timeout_ms,
};

const OwnedDomainRule = struct {
    pattern: []u8,
    trusted: bool,
};

pub const JsonSchemaRequestService = struct {
    allocator: Allocator,
    server_io: Io,
    request_service: RequestService,
    schema_download_enable: bool = true,
    workspace_trusted: bool = true,
    use_custom_trusted_domains: bool = false,
    trusted_domains: std.ArrayListUnmanaged(OwnedDomainRule) = .empty,
    configured_schema_urls: std.ArrayListUnmanaged([]u8) = .empty,
    timeout_ms: u32 = default_timeout_ms,

    pub fn init(allocator: Allocator, server_io: Io) JsonSchemaRequestService {
        return .{
            .allocator = allocator,
            .server_io = server_io,
            .request_service = RequestService.init(allocator, WorkerIo.backingIo(server_io)),
        };
    }

    pub fn deinit(self: *JsonSchemaRequestService) void {
        self.request_service.deinit();
        for (self.trusted_domains.items) |r| self.allocator.free(r.pattern);
        self.trusted_domains.deinit(self.allocator);
        for (self.configured_schema_urls.items) |u| self.allocator.free(u);
        self.configured_schema_urls.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn interface(self: *JsonSchemaRequestService) SchemaRequestService {
        return .{
            .context = self,
            .getContentFn = getContentFn,
        };
    }

    /// Test seam forwarding to `RequestService.transport` / `transport_context`.
    pub fn setHttpTransport(
        self: *JsonSchemaRequestService,
        transport: ?*const fn (context: *anyopaque, allocator: Allocator, options: IRequestOptions, request: ui.HttpRequest) anyerror!ui.HttpResponse,
        context: ?*anyopaque,
    ) void {
        self.request_service.transport = transport;
        self.request_service.transport_context = context;
    }

    pub fn configurePolicy(self: *JsonSchemaRequestService, policy: SchemaRequestPolicy) !void {
        self.schema_download_enable = policy.schema_download_enable;
        self.workspace_trusted = policy.workspace_trusted;
        self.timeout_ms = if (policy.timeout_ms > 0) policy.timeout_ms else default_timeout_ms;

        for (self.trusted_domains.items) |r| self.allocator.free(r.pattern);
        self.trusted_domains.clearRetainingCapacity();
        if (policy.trusted_domains) |rules| {
            self.use_custom_trusted_domains = true;
            for (rules) |rule| {
                const pat = try self.allocator.dupe(u8, rule.pattern);
                errdefer self.allocator.free(pat);
                try self.trusted_domains.append(self.allocator, .{ .pattern = pat, .trusted = rule.trusted });
            }
        } else {
            self.use_custom_trusted_domains = false;
        }

        for (self.configured_schema_urls.items) |u| self.allocator.free(u);
        self.configured_schema_urls.clearRetainingCapacity();
        for (policy.configured_schema_urls) |u| {
            try self.configured_schema_urls.append(self.allocator, try self.allocator.dupe(u8, u));
        }

        try self.request_service.configure(policy.proxy_url, policy.proxy_authorization);
    }

    fn getContentFn(ctx: *anyopaque, allocator: Allocator, uri_str: []const u8) SchemaRequestResult {
        const self: *JsonSchemaRequestService = @ptrCast(@alignCast(ctx));
        return self.getContent(allocator, uri_str);
    }

    pub fn getContent(self: *JsonSchemaRequestService, allocator: Allocator, uri_str: []const u8) SchemaRequestResult {
        const scheme = uri_util.schemeOf(uri_str);
        if (std.ascii.eqlIgnoreCase(scheme, "file")) {
            return self.readFileSchema(allocator, uri_str);
        }
        if (std.ascii.eqlIgnoreCase(scheme, "http") or std.ascii.eqlIgnoreCase(scheme, "https")) {
            return self.readHttpSchema(allocator, uri_str);
        }
        if (std.ascii.eqlIgnoreCase(scheme, "untitled")) {
            return makeError(allocator, @backingInt(SchemaRequestServiceErrors.UntitledAccessError), "Unable to load {s}", .{uri_str});
        }
        return makeError(allocator, @backingInt(SchemaRequestServiceErrors.VSCodeAccessError), "Unsupported schema URI scheme '{s}'", .{scheme});
    }

    fn readFileSchema(self: *JsonSchemaRequestService, allocator: Allocator, uri_str: []const u8) SchemaRequestResult {
        const fs_path = uri_util.fileUriToFsPath(allocator, uri_str) catch |err| {
            return makeError(allocator, null, "Invalid file URI: {s}", .{@errorName(err)});
        };
        defer allocator.free(fs_path);

        const backing = WorkerIo.backingIo(self.server_io);
        const bytes = WorkerIo.workerCall(self.server_io, readFileWorker, .{ backing, allocator, fs_path }) catch |err| {
            if (err == error.Canceled) {
                return makeError(allocator, null, "Request canceled", .{});
            }
            return makeError(allocator, null, "{s}", .{@errorName(err)});
        };
        return .{ .ok = bytes };
    }

    fn readFileWorker(io: Io, allocator: Allocator, fs_path: []const u8) anyerror![]u8 {
        try io.checkCancel();
        const file = try std.Io.Dir.openFileAbsolute(io, fs_path, .{});
        defer file.close(io);
        const stat = try file.stat(io);
        const size: usize = @intCast(stat.size);
        if (size > max_schema_bytes) return error.SchemaTooLarge;
        const buf = try allocator.alloc(u8, size);
        errdefer allocator.free(buf);
        var reader = file.reader(io, &.{});
        try reader.interface.readSliceAll(buf);
        return buf;
    }

    fn readHttpSchema(self: *JsonSchemaRequestService, allocator: Allocator, uri_str: []const u8) SchemaRequestResult {
        if (!self.schema_download_enable) {
            return makeError(
                allocator,
                @backingInt(SchemaRequestServiceErrors.HTTPDisabledError),
                "Downloading schemas is disabled through setting 'json.schemaDownload.enable'",
                .{},
            );
        }
        if (!self.workspace_trusted) {
            return makeError(
                allocator,
                @backingInt(SchemaRequestServiceErrors.UntrustedWorkspaceError),
                "Downloading schemas is disabled in untrusted workspaces",
                .{},
            );
        }
        if (!self.isTrustedUrl(uri_str)) {
            return makeError(
                allocator,
                @backingInt(SchemaRequestServiceErrors.UntrustedSchemaError),
                "Location {s} is untrusted",
                .{uri_str},
            );
        }

        const backing = WorkerIo.backingIo(self.server_io);
        const bytes = WorkerIo.workerCall(self.server_io, fetchHttpWorker, .{
            backing,
            &self.request_service,
            allocator,
            uri_str,
            self.timeout_ms,
        }) catch |err| {
            return makeError(allocator, @backingInt(SchemaRequestServiceErrors.HTTPError), "{s}", .{@errorName(err)});
        };
        return .{ .ok = bytes };
    }

    fn fetchHttpWorker(
        io: Io,
        request_service: *RequestService,
        allocator: Allocator,
        url: []const u8,
        timeout_ms: u32,
    ) anyerror![]u8 {
        try io.checkCancel();
        var out_bytes: ?[]u8 = null;
        defer if (out_bytes) |b| allocator.free(b);

        const CallCtx = struct {
            svc: *RequestService,
            out_alloc: Allocator,
            out_slot: *?[]u8,
            url: []const u8,
            timeout_ms: u32,

            fn run(c: @This()) anyerror!void {
                var response = try c.svc.request(.{
                    .type = "GET",
                    .url = c.url,
                    .timeout = c.timeout_ms,
                    .proxy_authorization = c.svc.proxy_authorization,
                    .response_body_limit = max_schema_bytes,
                });
                defer response.deinit();
                const status = response.status_code orelse 0;
                if (status < 200 or status >= 300) {
                    return error.HttpStatusError;
                }
                c.out_slot.* = try c.out_alloc.dupe(u8, response.body.bytes);
            }
        };

        const TimeoutCtx = struct {
            io: Io,
            ms: u32,
            fn run(c: @This()) Io.Cancelable!void {
                try c.io.sleep(.fromMilliseconds(@intCast(c.ms)), .awake);
            }
        };

        const Winner = union(enum) {
            req: anyerror!void,
            timeout: Io.Cancelable!void,
        };
        var select_buf: [2]Winner = undefined;
        var sel = Io.Select(Winner).init(io, &select_buf);
        defer sel.cancelDiscard();

        sel.concurrent(.req, CallCtx.run, .{CallCtx{
            .svc = request_service,
            .out_alloc = allocator,
            .out_slot = &out_bytes,
            .url = url,
            .timeout_ms = timeout_ms,
        }}) catch {
            try CallCtx.run(.{
                .svc = request_service,
                .out_alloc = allocator,
                .out_slot = &out_bytes,
                .url = url,
                .timeout_ms = timeout_ms,
            });
            const bytes = out_bytes.?;
            out_bytes = null;
            return bytes;
        };
        sel.concurrent(.timeout, TimeoutCtx.run, .{TimeoutCtx{ .io = io, .ms = timeout_ms }}) catch {};

        switch (try sel.await()) {
            .req => |res| {
                try res;
                const bytes = out_bytes.?;
                out_bytes = null;
                return bytes;
            },
            .timeout => |t_res| {
                try t_res;
                return error.Timeout;
            },
        }
    }

    pub fn isTrustedUrl(self: *const JsonSchemaRequestService, url_str: []const u8) bool {
        if (self.use_custom_trusted_domains) {
            var rules_buf: [64]TrustedDomainRule = undefined;
            if (self.trusted_domains.items.len <= rules_buf.len) {
                for (self.trusted_domains.items, 0..) |r, i| {
                    rules_buf[i] = .{ .pattern = r.pattern, .trusted = r.trusted };
                }
                if (matchesUrlPattern(url_str, rules_buf[0..self.trusted_domains.items.len])) return true;
            } else {
                const tmp = self.allocator.alloc(TrustedDomainRule, self.trusted_domains.items.len) catch return false;
                defer self.allocator.free(tmp);
                for (self.trusted_domains.items, 0..) |r, i| {
                    tmp[i] = .{ .pattern = r.pattern, .trusted = r.trusted };
                }
                if (matchesUrlPattern(url_str, tmp)) return true;
            }
        } else {
            if (matchesUrlPattern(url_str, &default_trusted_domains)) return true;
        }

        // Explicitly configured schema URLs in `json.schemas` / associations are trusted
        for (self.configured_schema_urls.items) |cfg_url| {
            if (std.mem.eql(u8, cfg_url, url_str)) return true;
        }
        return false;
    }
};

fn makeError(allocator: Allocator, code: ?u32, comptime fmt: []const u8, args: anytype) SchemaRequestResult {
    const msg = std.fmt.allocPrint(allocator, fmt, args) catch allocator.dupe(u8, "OutOfMemory") catch unreachable;
    return .{ .err = .{ .message = msg, .code = code } };
}

/// Port of `matchesUrlPattern` from `vscode/extensions/json-language-features/client/src/utils/urlMatch.ts`.
pub fn matchesUrlPattern(url_str: []const u8, rules: []const TrustedDomainRule) bool {
    const parsed = std.Uri.parse(url_str) catch return false;
    const scheme = parsed.scheme;
    if (!std.ascii.eqlIgnoreCase(scheme, "http") and !std.ascii.eqlIgnoreCase(scheme, "https")) {
        return false;
    }
    var auth_buf: [512]u8 = undefined;
    const authority = formatAuthority(&auth_buf, parsed) orelse return false;
    if (isLocalhostAuthority(authority)) return true;

    const url_path = switch (parsed.path) {
        .raw => |s| s,
        .percent_encoded => |s| s,
    };

    for (rules) |rule| {
        const pat = std.mem.trim(u8, rule.pattern, " \t\r\n");
        if (pat.len == 0) continue;
        if (std.mem.eql(u8, pat, "*")) return rule.trusted;

        const pat_uri = std.Uri.parse(pat) catch continue;
        if (!std.ascii.eqlIgnoreCase(scheme, pat_uri.scheme)) continue;
        var pat_auth_buf: [512]u8 = undefined;
        const pat_auth = formatAuthority(&pat_auth_buf, pat_uri) orelse continue;
        if (!matchesAuthority(authority, pat_auth)) continue;

        const pat_path = switch (pat_uri.path) {
            .raw => |s| s,
            .percent_encoded => |s| s,
        };
        if (!matchesPath(url_path, pat_path)) continue;
        return rule.trusted;
    }
    return false;
}

fn formatAuthority(buf: []u8, uri: std.Uri) ?[]const u8 {
    const host_comp = uri.host orelse return null;
    const host = switch (host_comp) {
        .raw => |s| s,
        .percent_encoded => |s| s,
    };
    const default_port: u16 = if (std.ascii.eqlIgnoreCase(uri.scheme, "https")) 443 else 80;
    if (uri.port) |p| {
        if (p != default_port) {
            return std.fmt.bufPrint(buf, "{s}:{d}", .{ host, p }) catch null;
        }
    }
    if (host.len > buf.len) return null;
    @memcpy(buf[0..host.len], host);
    return buf[0..host.len];
}

fn matchesAuthority(url_auth: []const u8, pat_auth: []const u8) bool {
    if (std.ascii.eqlIgnoreCase(url_auth, pat_auth)) return true;
    if (std.mem.startsWith(u8, pat_auth, "*.")) {
        const domain = pat_auth[2..];
        if (std.ascii.eqlIgnoreCase(url_auth, domain)) return true;
        if (url_auth.len > domain.len + 1 and
            url_auth[url_auth.len - domain.len - 1] == '.' and
            std.ascii.eqlIgnoreCase(url_auth[url_auth.len - domain.len ..], domain))
        {
            return true;
        }
    }
    return false;
}

fn matchesPath(url_path: []const u8, pat_path: []const u8) bool {
    if (pat_path.len == 0 or std.mem.eql(u8, pat_path, "/")) return true;
    if (std.mem.eql(u8, url_path, pat_path)) return true;
    if (pat_path[pat_path.len - 1] == '/') {
        return std.mem.startsWith(u8, url_path, pat_path);
    }
    return url_path.len > pat_path.len and
        std.mem.startsWith(u8, url_path, pat_path) and
        url_path[pat_path.len] == '/';
}

fn isLocalhostAuthority(authority: []const u8) bool {
    // Strip optional :port
    var host = authority;
    if (std.mem.startsWith(u8, host, "[::1]")) {
        const rest = host["[::1]".len..];
        return rest.len == 0 or (rest[0] == ':' and allDigits(rest[1..]));
    }
    if (std.mem.lastIndexOfScalar(u8, host, ':')) |colon| {
        if (allDigits(host[colon + 1 ..])) {
            host = host[0..colon];
        }
    }
    if (std.ascii.eqlIgnoreCase(host, "localhost")) return true;
    if (std.mem.eql(u8, host, "127.0.0.1")) return true;
    if (host.len > ".localhost".len and std.ascii.eqlIgnoreCase(host[host.len - ".localhost".len ..], ".localhost")) {
        return true;
    }
    return false;
}

fn allDigits(s: []const u8) bool {
    if (s.len == 0) return false;
    for (s) |ch| {
        if (!std.ascii.isDigit(ch)) return false;
    }
    return true;
}
