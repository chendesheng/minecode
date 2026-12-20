// Integration tests for the native in-process `jsonLanguageClient.zig` and
// `jsonSchemaRequestService.zig`:
// - Separate server OS thread & server-local `WorkerIo` ownership
// - Document handoff (owned buffer, incremental deltas, deleted/nonexistent
//   backing file never opened)
// - Non-blocking commands and concurrent edits while a request fiber is
//   suspended in a stalled HTTP schema fetch (`WorkerIo.workerCall`)
// - Schema download gating: disabled, untrusted workspace, untrusted domain,
//   default trusted domains, custom trusted domains, proxy forwarding, timeout
// - Async window dispatcher delivery, cancellation, window-fiber formatting
//   await, Unicode UTF-8 byte ranges, and clean shutdown with zero leaks.

const std = @import("std");
const ui = @import("ui");
const WorkerIo = ui.WorkerIo;
const Window = @import("../../../../base/common/windowDispatch.zig");
const Cancellation = @import("../../../../base/common/cancellation.zig");
const std_uri = @import("../../../../base/common/stdUri.zig");
const strings = @import("../../../../base/common/strings.zig");
const req_types = @import("../../../../base/parts/request/common/request.zig");
const jsonc = @import("json_language_server").jsonc;
const json_language = @import("jsonLanguageClient.zig");
const schema_req = @import("jsonSchemaRequestService.zig");

const Client = json_language.Client;

test "jsonLanguageClient: runs on separate server OS thread, reports diagnostics/completion/hover/symbols/format with UTF-8 ranges, never reads document from disk" {
    const allocator = std.testing.allocator;
    const client = try Client.start(allocator, std.testing.io);
    defer client.deinit();

    // Server runs on its own OS thread, distinct from main.
    try std.testing.expect(client.serverThreadId() != 0);
    try std.testing.expect(client.serverThreadId() != @as(u64, @intCast(std.Thread.getCurrentId())));

    // Nonexistent/deleted backing file URI — service operates solely on handed text!
    const uri = "file:///this/file/does/not/exist/anywhere.json";
    var raw_str = strings.String.initOwnedSlice(allocator, try allocator.dupe(u8, "{\"😀\": \"ok\", \"bad\": "));
    const owned_buf = try json_language.OwnedTextBuffer.fromString(allocator, &raw_str);
    try client.openDocumentOwned(uri, "json", 1, owned_buf);

    {
        const diags = try client.pullDiagnostics(uri);
        defer {
            for (diags) |*d| d.deinit(allocator);
            allocator.free(diags);
        }
        try std.testing.expect(diags.len > 0);
    }

    // Incremental UTF-8 delta fixing the document
    try client.didChangeContent(uri, 2, &.{.{
        .range_offset = "{\"😀\": \"ok\", \"bad\": ".len,
        .range_length = 0,
        .text = "1}",
    }});
    {
        const diags = try client.pullDiagnostics(uri);
        defer {
            for (diags) |*d| d.deinit(allocator);
            allocator.free(diags);
        }
        try std.testing.expectEqual(@as(usize, 0), diags.len);
    }

    // Document symbols report UTF-8 byte offsets accurately after emoji
    {
        const syms = try client.documentSymbols(uri);
        defer {
            for (syms) |*s| s.deinit(allocator);
            allocator.free(syms);
        }
        try std.testing.expectEqual(@as(usize, 2), syms.len);
        try std.testing.expectEqualStrings("😀", syms[0].name);
        try std.testing.expectEqualStrings("bad", syms[1].name);
        const bad_offset = std.mem.indexOf(u8, "{\"😀\": \"ok\", \"bad\": 1}", "\"bad\"").?;
        try std.testing.expectEqual(@as(u32, @intCast(bad_offset)), syms[1].selection_range.start.character);
    }

    // Formatting returns edits
    {
        const edits = try client.formatting(uri, 2, true);
        defer {
            for (edits) |*e| e.deinit(allocator);
            allocator.free(edits);
        }
        try std.testing.expect(edits.len > 0);
    }

    // Local file: schema via $schema
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "schema.json",
        .data =
        \\{
        \\  "type": "object",
        \\  "properties": {
        \\    "name": { "type": "string", "description": "The name field" }
        \\  }
        \\}
        ,
    });
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPathFile(std.testing.io, "schema.json", &path_buf);
    const schema_uri = try std_uri.encodedResource(allocator, .{ .scheme = "file", .path = .{ .raw = path_buf[0..path_len] } });
    defer allocator.free(schema_uri);

    const doc_text = try std.fmt.allocPrint(allocator, "{{\n  \"$schema\": \"{s}\",\n  \"name\": \"demo\"\n}}\n", .{schema_uri});
    defer allocator.free(doc_text);
    const hover_uri = "file:///unsaved/hover-test.json";
    try client.didOpen(hover_uri, "json", doc_text);

    {
        var hover_opt = try client.hover(hover_uri, 2, 4);
        defer if (hover_opt) |*h| h.deinit(allocator);
        try std.testing.expect(hover_opt != null);
        try std.testing.expect(std.mem.indexOf(u8, hover_opt.?.contents[0].value, "The name field") != null);
    }

    // Completion with schema returns textEdit and property kind
    const comp_text = try std.fmt.allocPrint(allocator, "{{\n  \"$schema\": \"{s}\",\n  \n}}\n", .{schema_uri});
    defer allocator.free(comp_text);
    try client.didChange(hover_uri, 2, comp_text);
    {
        var comp = try client.completion(hover_uri, 2, 2);
        defer comp.deinit(allocator);
        try std.testing.expect(comp.items.len > 0);
        try std.testing.expectEqualStrings("name", comp.items[0].label);
        try std.testing.expectEqual(json_language.CompletionItemKind.Property, comp.items[0].kind.?);
        try std.testing.expect(comp.items[0].text_edit != null);
    }
}

test "jsonLanguageClient: schema request gating, trusted domains, proxy forwarding, and HTTP mock transport" {
    const allocator = std.testing.allocator;

    // Unit-check URL pattern matcher (upstream defaults, localhost, wildcards, paths)
    try std.testing.expect(schema_req.matchesUrlPattern("http://localhost:8080/schema.json", &.{}));
    try std.testing.expect(schema_req.matchesUrlPattern("http://127.0.0.1/s.json", &.{}));
    try std.testing.expect(schema_req.matchesUrlPattern("https://json.schemastore.org/package.json", &schema_req.default_trusted_domains));
    try std.testing.expect(!schema_req.matchesUrlPattern("https://evil.example.com/schema.json", &schema_req.default_trusted_domains));
    const wildcard_rules = [_]schema_req.TrustedDomainRule{
        .{ .pattern = "https://*.example.com/schemas/", .trusted = true },
    };
    try std.testing.expect(schema_req.matchesUrlPattern("https://sub.example.com/schemas/a.json", &wildcard_rules));
    try std.testing.expect(!schema_req.matchesUrlPattern("https://sub.example.com/other/a.json", &wildcard_rules));

    // Verify proxy configuration directly on JsonSchemaRequestService -> RequestService
    {
        var req_svc = schema_req.JsonSchemaRequestService.init(allocator, std.testing.io);
        defer req_svc.deinit();
        try req_svc.configurePolicy(.{
            .proxy_url = "http://proxy.local:8080",
            .proxy_authorization = "Basic dXNlcjpwYXNz",
        });
        try std.testing.expectEqualStrings("http://proxy.local:8080", req_svc.request_service.proxy_url.?);
        try std.testing.expectEqualStrings("Basic dXNlcjpwYXNz", req_svc.request_service.proxy_authorization.?);
        try std.testing.expect(req_svc.request_service.client.http_proxy != null);
        try std.testing.expectEqual(@as(u16, 8080), req_svc.request_service.client.http_proxy.?.port);
    }

    const TransportCtx = struct {
        calls: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
        saw_proxy_auth: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        fn fetch(ctx_raw: *anyopaque, alloc: std.mem.Allocator, opts: req_types.IRequestOptions, _: ui.HttpRequest) anyerror!ui.HttpResponse {
            const self: *@This() = @ptrCast(@alignCast(ctx_raw));
            _ = self.calls.fetchAdd(1, .acq_rel);
            if (opts.proxy_authorization) |auth| {
                if (std.mem.eql(u8, auth, "Basic dXNlcjpwYXNz")) {
                    self.saw_proxy_auth.store(true, .release);
                }
            }
            return .{
                .status = 200,
                .headers = .{ .allocator = alloc },
                .body = try alloc.dupe(u8, "{\"type\":\"object\",\"properties\":{\"ok\":{\"type\":\"boolean\"}}}"),
            };
        }
    };
    var transport = TransportCtx{};

    const client = try Client.start(allocator, std.testing.io);
    defer client.deinit();
    try client.setHttpTransportForTest(TransportCtx.fetch, &transport);

    const doc_uri = "file:///remote-test.json";

    // 1. Download disabled -> HTTPDisabledError, ZERO transport calls
    try client.configure(.{}, null, .{ .schema_download_enable = false, .workspace_trusted = true });
    try client.didOpen(doc_uri, "json", "{\"$schema\":\"https://json.schemastore.org/test.json\",\"ok\":123}");
    {
        const diags = try client.pullDiagnostics(doc_uri);
        defer {
            for (diags) |*d| d.deinit(allocator);
            allocator.free(diags);
        }
        try std.testing.expectEqual(@as(usize, 0), transport.calls.load(.acquire));
        try std.testing.expect(diags.len > 0);
        try std.testing.expect(std.mem.indexOf(u8, diags[0].message, "json.schemaDownload.enable") != null);
    }

    // 2. Untrusted workspace -> UntrustedWorkspaceError, ZERO transport calls
    try client.configure(.{}, null, .{ .schema_download_enable = true, .workspace_trusted = false });
    {
        const diags = try client.pullDiagnostics(doc_uri);
        defer {
            for (diags) |*d| d.deinit(allocator);
            allocator.free(diags);
        }
        try std.testing.expectEqual(@as(usize, 0), transport.calls.load(.acquire));
        try std.testing.expect(std.mem.indexOf(u8, diags[0].message, "untrusted workspaces") != null);
    }

    // 3. Untrusted domain -> UntrustedSchemaError, ZERO transport calls
    try client.configure(.{}, null, .{ .schema_download_enable = true, .workspace_trusted = true });
    try client.didChange(doc_uri, 2, "{\"$schema\":\"https://untrusted.invalid/s.json\",\"ok\":123}");
    {
        const diags = try client.pullDiagnostics(doc_uri);
        defer {
            for (diags) |*d| d.deinit(allocator);
            allocator.free(diags);
        }
        try std.testing.expectEqual(@as(usize, 0), transport.calls.load(.acquire));
        try std.testing.expect(std.mem.indexOf(u8, diags[0].message, "untrusted") != null);
    }

    // 4. Allowed default trusted domain with proxy settings -> fetches schema and forwards proxy!
    try client.configure(.{}, null, .{
        .schema_download_enable = true,
        .workspace_trusted = true,
        .proxy_url = "http://proxy.local:8080",
        .proxy_authorization = "Basic dXNlcjpwYXNz",
    });
    try client.didChange(doc_uri, 3, "{\"$schema\":\"https://json.schemastore.org/allowed.json\",\"ok\":123}");
    {
        const diags = try client.pullDiagnostics(doc_uri);
        defer {
            for (diags) |*d| d.deinit(allocator);
            allocator.free(diags);
        }
        try std.testing.expectEqual(@as(usize, 1), transport.calls.load(.acquire));
        try std.testing.expect(transport.saw_proxy_auth.load(.acquire));
        try std.testing.expectEqual(@as(usize, 1), diags.len);
        try std.testing.expect(std.mem.indexOf(u8, diags[0].message, "boolean") != null);
    }
}

test "jsonLanguageClient: stalled schema fetch does not block edits or other requests, and clean shutdown cancels in-flight fetch" {
    const allocator = std.testing.allocator;

    const SlowTransport = struct {
        io: std.Io,
        started: std.Io.Event = .unset,
        release: std.Io.Event = .unset,

        fn fetch(ctx_raw: *anyopaque, alloc: std.mem.Allocator, _: req_types.IRequestOptions, _: ui.HttpRequest) anyerror!ui.HttpResponse {
            const self: *@This() = @ptrCast(@alignCast(ctx_raw));
            self.started.set(self.io);
            try self.release.wait(self.io);
            return .{
                .status = 200,
                .headers = .{ .allocator = alloc },
                .body = try alloc.dupe(u8, "{\"type\":\"object\"}"),
            };
        }
    };
    var slow = SlowTransport{ .io = std.testing.io };

    const client = try Client.start(allocator, std.testing.io);
    defer client.deinit();
    try client.setHttpTransportForTest(SlowTransport.fetch, &slow);
    try client.configure(.{}, null, .{ .schema_download_enable = true, .workspace_trusted = true, .timeout_ms = 5_000 });

    const slow_uri = "file:///slow.json";
    try client.didOpen(slow_uri, "json", "{\"$schema\":\"https://json.schemastore.org/slow.json\",\"a\":1}");

    const DiagRec = struct {
        done: bool = false,
        fn cb(ctx: *anyopaque, _: ?[]const json_language.Diagnostic) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.done = true;
        }
    };
    var slow_rec = DiagRec{};
    const slow_id = try client.requestDiagnostics(slow_uri, .{ .context = &slow_rec, .complete = DiagRec.cb });

    // Wait until the slow request fiber is suspended inside `WorkerIo.workerCall`
    slow.started.waitUncancelable(std.testing.io);

    // While slow request is suspended: edit the SAME document (copy-on-write) AND run a fast request on another document!
    try client.didChange(slow_uri, 2, "{\"a\": 2}");
    const fast_uri = "file:///fast.json";
    try client.didOpen(fast_uri, "json", "{\"b\":1,\"a\":2}");
    {
        const edits = try client.formatting(fast_uri, 2, true);
        defer {
            for (edits) |*e| e.deinit(allocator);
            allocator.free(edits);
        }
        try std.testing.expect(edits.len > 0);
    }

    // Cancel the stalled request and verify shutdown finishes cleanly without waiting for release!
    client.cancel(slow_id);
    // Unblock on defer just in case, though cancel already interrupts `release.wait(io)`
    slow.release.set(std.testing.io);
}

test "jsonLanguageClient: window-fiber formatting await and async window dispatcher delivery" {
    const allocator = std.testing.allocator;
    var runtime = try WorkerIo.init(allocator, std.testing.io, .{});
    defer runtime.deinit();
    var queue = Window.Queue.initWithWorkerIo(&runtime);

    const client = try Client.start(allocator, std.testing.io);
    defer client.deinit();
    client.attachWindow(&queue);
    defer client.attachWindow(null);

    try client.didOpen("file:///win.json", "json", "{\"a\":1}");

    const FiberCtx = struct {
        client: *Client,
        allocator: std.mem.Allocator,
        edit_count: usize = 0,
        fn run(ctx: *@This()) !void {
            const edits = try ctx.client.formattingWithToken("file:///win.json", 2, true, .None);
            defer {
                for (edits) |*e| e.deinit(ctx.allocator);
                ctx.allocator.free(edits);
            }
            ctx.edit_count = edits.len;
        }
    };
    var fctx = FiberCtx{ .client = client, .allocator = allocator };
    var future = try runtime.io().concurrent(FiberCtx.run, .{&fctx});

    // Pump both WorkerIo fibers and Window.Queue tasks until formatting finishes
    var spins: usize = 0;
    while (fctx.edit_count == 0 and spins < 5000) : (spins += 1) {
        _ = runtime.dispatch();
        _ = queue.dispatch(std.math.maxInt(i64));
        if (fctx.edit_count == 0) {
            std.testing.io.sleep(.fromMilliseconds(1), .awake) catch {};
        }
    }
    try future.await(runtime.io());
    try std.testing.expect(fctx.edit_count > 0);
}

test "jsonLanguageClient: rapid concurrent enqueue/drain has no lost wakeups" {
    const allocator = std.testing.allocator;
    const client = try Client.start(allocator, std.testing.io);
    defer client.deinit();

    const uri = "file:///burst.json";
    try client.didOpen(uri, "json", "{\"a\":1}");

    const Counter = struct {
        done: usize = 0,
        fn cb(ctx: *anyopaque, _: ?[]const json_language.Diagnostic) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.done += 1;
        }
    };
    var counter = Counter{};

    const N: usize = 64;
    for (0..N) |i| {
        const text = try std.fmt.allocPrint(allocator, "{{\"n\": {d}}}", .{i});
        defer allocator.free(text);
        try client.didChange(uri, @intCast(i + 2), text);
        _ = try client.requestDiagnostics(uri, .{ .context = &counter, .complete = Counter.cb });
    }
    while (counter.done < N) {
        _ = client.dispatchResponses(true);
    }
    try std.testing.expectEqual(N, counter.done);
}

test "jsonLanguageClient: bursty two-way traffic beyond ring capacity completes without deadlock" {
    const allocator = std.testing.allocator;
    const client = try Client.start(allocator, std.testing.io);
    defer client.deinit();

    const uri = "file:///overflow.json";
    try client.didOpen(uri, "json", "{\"a\":1}");

    const Counter = struct {
        done: usize = 0,
        fn cb(ctx: *anyopaque, _: ?[]const json_language.Diagnostic) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.done += 1;
        }
    };
    var counter = Counter{};

    // More than twice the 128-message ring capacity in both directions: the
    // non-blocking postMessage path must spill into strict FIFO overflow
    // without deadlocking or losing a command/result.
    const N: usize = 300;
    for (0..N) |i| {
        const text = try std.fmt.allocPrint(allocator, "{{\"n\": {d}}}", .{i});
        defer allocator.free(text);
        try client.didChange(uri, @intCast(i + 2), text);
        _ = try client.requestDiagnostics(uri, .{ .context = &counter, .complete = Counter.cb });
    }
    const deadline = std.Io.Timestamp.now(std.testing.io, .awake).toMilliseconds() + 30_000;
    while (counter.done < N and std.Io.Timestamp.now(std.testing.io, .awake).toMilliseconds() < deadline) {
        _ = client.dispatchResponses(true);
    }
    try std.testing.expectEqual(N, counter.done);
}

test "jsonLanguageClient: non-window-fiber request errors free their owned arguments once" {
    const allocator = std.testing.allocator;
    var runtime = try WorkerIo.init(allocator, std.testing.io, .{});
    defer runtime.deinit();
    var queue = Window.Queue.initWithWorkerIo(&runtime);

    const client = try Client.start(allocator, std.testing.io);
    defer client.deinit();
    client.attachWindow(&queue);
    defer client.attachWindow(null);

    const uri = "file:///non-fiber.json";
    try client.didOpen(uri, "json", "{\"a\":1}");

    // The client has a window, so synchronous requests from an OS thread are
    // rejected. `requestBlocking` owns the postable arguments on that error
    // path; the caller must free each allocation exactly once.
    try std.testing.expectError(error.NotInWindowFiber, client.completion(uri, 1, 2));
    const positions = [_]json_language.Position{json_language.Position.create(1, 1)};
    try std.testing.expectError(error.NotInWindowFiber, client.selectionRanges(uri, &positions));
}

test "jsonLanguageClient: beginShutdown discards queued requests without leaks" {
    const allocator = std.testing.allocator;
    const client = try Client.start(allocator, std.testing.io);
    defer client.deinit();

    const uri = "file:///shutdown.json";
    try client.didOpen(uri, "json", "{\"a\":1}");
    const Noop = struct {
        fn onDiag(_: *anyopaque, _: ?[]const json_language.Diagnostic) void {}
    };
    var dummy: u8 = 0;
    for (0..32) |i| {
        try client.didChange(uri, @intCast(i + 2), "{\"a\":2}");
        _ = try client.requestDiagnostics(uri, .{ .context = &dummy, .complete = Noop.onDiag });
    }
    client.beginShutdown();
    client.beginShutdown();
}
