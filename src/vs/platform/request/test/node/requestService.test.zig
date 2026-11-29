// Port of the configuration-facing subset of
// `src/vs/platform/request/test/node/requestService.test.ts`.
//
// The Node suite mocks the `http`/`https` layer. The terminal service exposes
// no injectable transport, so this file covers the portable configuration
// surface (proxy parsing/clearing and lifecycle); the transport is exercised by
// the live editor smoke test rather than a loopback server owned by the test
// runner.

const std = @import("std");
const RequestService = @import("../../node/requestService.zig").RequestService;

test "request service: configures and clears an http proxy" {
    const allocator = std.testing.allocator;
    var service = RequestService.init(allocator, std.testing.io);
    defer service.deinit();

    try service.configure("http://127.0.0.1:8080", "Basic abc");
    try std.testing.expect(service.client.http_proxy != null);
    try std.testing.expect(service.client.https_proxy != null);
    try std.testing.expectEqual(@as(u16, 8080), service.client.http_proxy.?.port);
    try std.testing.expectEqualStrings("Basic abc", service.client.http_proxy.?.authorization.?);

    try service.configure(null, null);
    try std.testing.expect(service.client.http_proxy == null);
    try std.testing.expect(service.client.https_proxy == null);
}

test "request service: rejects malformed and non-http URLs" {
    const allocator = std.testing.allocator;
    var service = RequestService.init(allocator, std.testing.io);
    defer service.deinit();

    try std.testing.expectError(error.InvalidUrl, service.request(.{ .url = "" }));
    try std.testing.expectError(error.InvalidUrl, service.request(.{ .url = "not a url" }));
    try std.testing.expectError(error.UnsupportedScheme, service.request(.{ .url = "file:///tmp/hello" }));
}

const Allocator = std.mem.Allocator;
const ui = @import("ui");
const request_types = @import("../../../../base/parts/request/common/request.zig");

const FakeTransport = struct {
    calls: usize = 0,
    statuses: []const u16 = &.{200},
    cache_control: []const []const u8 = &.{"max-age=60"},
    age: ?[]const u8 = null,
    etag: ?[]const u8 = null,
    body: []const u8 = "body",
    saw_if_none_match: bool = false,

    fn responseIndex(self: *const FakeTransport) usize {
        return @min(self.calls, self.statuses.len - 1);
    }

    fn perform(
        context: *anyopaque,
        allocator: Allocator,
        options: request_types.IRequestOptions,
        request: ui.HttpRequest,
    ) anyerror!ui.HttpResponse {
        _ = options;
        const self: *FakeTransport = @ptrCast(@alignCast(context));
        const index = self.responseIndex();
        self.calls += 1;
        for (request.headers) |header| {
            if (std.ascii.eqlIgnoreCase(header.name, "if-none-match")) self.saw_if_none_match = true;
        }
        var headers = ui.http_cache.HeaderList.init(allocator);
        errdefer headers.deinit();
        try headers.append("Cache-Control", self.cache_control[index]);
        if (self.age) |value| try headers.append("Age", value);
        if (self.etag) |value| try headers.append("ETag", value);
        const body = try allocator.dupe(u8, self.body);
        return .{ .status = self.statuses[index], .headers = headers, .body = body };
    }
};

test "request service: GET responses are served from the HTTP cache" {
    const allocator = std.testing.allocator;
    var service = RequestService.init(allocator, std.testing.io);
    defer service.deinit();
    var fake = FakeTransport{ .cache_control = &.{"max-age=60"}, .etag = "\"v1\"" };
    service.transport = FakeTransport.perform;
    service.transport_context = &fake;

    var first = try service.request(.{ .url = "https://example.test/data" });
    defer first.deinit();
    try std.testing.expectEqual(@as(?u16, 200), first.status_code);
    try std.testing.expectEqualStrings("body", first.body.bytes);

    var second = try service.request(.{ .url = "https://example.test/data" });
    defer second.deinit();
    try std.testing.expectEqual(@as(usize, 1), fake.calls);
    try std.testing.expectEqualStrings("body", second.body.bytes);
    try std.testing.expect(second.header("age") != null);
}

test "request service: a stale GET revalidates and reuses the stored body" {
    const allocator = std.testing.allocator;
    var service = RequestService.init(allocator, std.testing.io);
    defer service.deinit();
    var fake = FakeTransport{
        .statuses = &.{ 200, 304 },
        .cache_control = &.{ "max-age=0", "max-age=60" },
        // WebKit's reuse rule allows age == lifetime. Make the first
        // response measurably stale even when both requests share a clock tick.
        .age = "1",
        .etag = "\"v1\"",
        .body = "cached body",
    };
    service.transport = FakeTransport.perform;
    service.transport_context = &fake;

    var first = try service.request(.{ .url = "https://example.test/stale" });
    defer first.deinit();
    var second = try service.request(.{ .url = "https://example.test/stale" });
    defer second.deinit();
    try std.testing.expectEqual(@as(usize, 2), fake.calls);
    try std.testing.expect(fake.saw_if_none_match);
    try std.testing.expectEqualStrings("cached body", second.body.bytes);
    try std.testing.expectEqualStrings("max-age=60", second.header("cache-control").?);
}

test "request service: unsafe methods bypass the cache and invalidate the URL" {
    const allocator = std.testing.allocator;
    var service = RequestService.init(allocator, std.testing.io);
    defer service.deinit();
    var fake = FakeTransport{ .cache_control = &.{"max-age=60"}, .etag = "\"v1\"" };
    service.transport = FakeTransport.perform;
    service.transport_context = &fake;

    var first = try service.request(.{ .url = "https://example.test/item" });
    defer first.deinit();
    try std.testing.expectEqual(@as(usize, 1), fake.calls);

    var post = try service.request(.{ .url = "https://example.test/item", .data = "x" });
    defer post.deinit();
    try std.testing.expectEqual(@as(usize, 2), fake.calls);

    var refetched = try service.request(.{ .url = "https://example.test/item" });
    defer refetched.deinit();
    try std.testing.expectEqual(@as(usize, 3), fake.calls);
}

test "request service: disable_cache forces validation" {
    const allocator = std.testing.allocator;
    var service = RequestService.init(allocator, std.testing.io);
    defer service.deinit();
    var fake = FakeTransport{ .cache_control = &.{"max-age=60"}, .etag = "\"v1\"" };
    service.transport = FakeTransport.perform;
    service.transport_context = &fake;

    var warm = try service.request(.{ .url = "https://example.test/refresh" });
    defer warm.deinit();
    var hit = try service.request(.{ .url = "https://example.test/refresh" });
    defer hit.deinit();
    try std.testing.expectEqual(@as(usize, 1), fake.calls);

    var forced = try service.request(.{ .url = "https://example.test/refresh", .disable_cache = true });
    defer forced.deinit();
    try std.testing.expectEqual(@as(usize, 2), fake.calls);
    try std.testing.expect(fake.saw_if_none_match);
}

test "request service: response limits also apply to cached bodies" {
    const allocator = std.testing.allocator;
    var service = RequestService.init(allocator, std.testing.io);
    defer service.deinit();
    var fake = FakeTransport{ .body = "eight!!!" };
    service.transport = FakeTransport.perform;
    service.transport_context = &fake;

    const url = "https://example.test/limited";
    var first = try service.request(.{ .url = url, .response_body_limit = 8 });
    defer first.deinit();
    try std.testing.expectEqualStrings("eight!!!", first.body.bytes);
    try std.testing.expectError(error.BodyTooLarge, service.request(.{ .url = url, .response_body_limit = 4 }));
    try std.testing.expectEqual(@as(usize, 1), fake.calls);
    var allowed = try service.request(.{ .url = url, .response_body_limit = 9 });
    defer allowed.deinit();
    try std.testing.expectEqualStrings("eight!!!", allowed.body.bytes);
    try std.testing.expectEqual(@as(usize, 1), fake.calls);
}
