// HTTP response cache tests: WebKit-derived policy and the remote image path.

const std = @import("std");
const ui = @import("ui");

const Cache = ui.http_cache.Cache;
const HeaderList = ui.http_cache.HeaderList;
const Header = ui.http_cache.Header;
const Response = ui.http_cache.Response;

const one_px_png_base64 = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==";

fn pngBytes(allocator: std.mem.Allocator) ![]u8 {
    const size = try std.base64.standard.Decoder.calcSizeForSlice(one_px_png_base64);
    const bytes = try allocator.alloc(u8, size);
    errdefer allocator.free(bytes);
    try std.base64.standard.Decoder.decode(bytes, one_px_png_base64);
    return bytes;
}

const Fake = struct {
    calls: usize = 0,
    statuses: []const u16 = &.{200},
    cache_control: []const []const u8 = &.{"max-age=60"},
    vary: ?[]const u8 = null,
    etag: ?[]const u8 = null,
    extra_name: ?[]const u8 = null,
    extra_value: ?[]const u8 = null,
    body: []const u8 = "",
    saw_if_none_match: bool = false,
    saw_if_modified_since: bool = false,
    accept_value: ?[]const u8 = null,
    accept_buffer: [64]u8 = undefined,
    accept_length: usize = 0,

    fn responseIndex(self: *const Fake) usize {
        return @min(self.calls, self.statuses.len - 1);
    }

    fn fetch(context: *anyopaque, allocator: std.mem.Allocator, _: std.Io, request: ui.HttpRequest) !ui.HttpResponse {
        const self: *Fake = @ptrCast(@alignCast(context));
        const index = self.responseIndex();
        self.calls += 1;
        for (request.headers) |header| {
            if (std.ascii.eqlIgnoreCase(header.name, "if-none-match")) self.saw_if_none_match = true;
            if (std.ascii.eqlIgnoreCase(header.name, "if-modified-since")) self.saw_if_modified_since = true;
            if (std.ascii.eqlIgnoreCase(header.name, "accept") and header.value.len <= self.accept_buffer.len) {
                @memcpy(self.accept_buffer[0..header.value.len], header.value);
                self.accept_length = header.value.len;
                self.accept_value = self.accept_buffer[0..header.value.len];
            }
        }
        var headers = HeaderList.init(allocator);
        errdefer headers.deinit();
        try headers.append("Cache-Control", self.cache_control[index]);
        if (self.vary) |value| try headers.append("Vary", value);
        if (self.etag) |value| try headers.append("ETag", value);
        if (self.extra_name) |name| {
            if (self.extra_value) |value| try headers.append(name, value);
        }
        const body = try allocator.dupe(u8, self.body);
        return .{ .status = self.statuses[index], .headers = headers, .body = body };
    }

    fn impl(self: *Fake) ui.HttpFetch {
        return .{ .context = self, .fetch = fetch };
    }
};

test "http cache: parses cache-control directives like WebKit" {
    const allocator = std.testing.allocator;
    var headers = HeaderList.init(allocator);
    defer headers.deinit();
    try headers.append("Cache-Control", "max-age=60, no-cache=\"set-cookie\", must-revalidate");
    try headers.append("Cache-Control", "public, immutable, stale-while-revalidate=30");
    const directives = ui.http_cache.parseResponseDirectives(&headers);
    try std.testing.expectEqual(@as(?i64, 60_000), directives.max_age_ms);
    try std.testing.expect(!directives.no_cache); // no-cache with a field list is proxy-only
    try std.testing.expect(directives.must_revalidate);
    try std.testing.expect(directives.public);
    try std.testing.expect(directives.immutable);
    try std.testing.expectEqual(@as(?i64, 30_000), directives.stale_while_revalidate_ms);

    try headers.append("Cache-Control", "no-cache");
    try std.testing.expect(ui.http_cache.parseResponseDirectives(&headers).no_cache);

    const request_headers = [_]Header{
        .{ .name = "Cache-Control", .value = "max-stale, min-fresh=5" },
    };
    const request = ui.http_cache.parseRequestDirectives(&request_headers);
    try std.testing.expectEqual(@as(?i64, std.math.maxInt(i64)), request.max_stale_ms);
    try std.testing.expectEqual(@as(?i64, 5_000), request.min_fresh_ms);
}

test "http cache: parses HTTP dates and computes age and freshness" {
    try std.testing.expectEqual(@as(?i64, 784111777000), ui.http_cache.parseHttpDate("Sun, 06 Nov 1994 08:49:37 GMT"));
    try std.testing.expectEqual(@as(?i64, 784111777000), ui.http_cache.parseHttpDate("Sunday, 06-Nov-94 08:49:37 GMT"));
    try std.testing.expectEqual(@as(?i64, 784111777000), ui.http_cache.parseHttpDate("Sun Nov  6 08:49:37 1994"));
    try std.testing.expect(ui.http_cache.parseHttpDate("not a date") == null);

    const allocator = std.testing.allocator;
    var headers = HeaderList.init(allocator);
    defer headers.deinit();
    try headers.append("Date", "Sun, 06 Nov 1994 08:49:37 GMT");
    try headers.append("Age", "10");
    const response_ms = 784111777000 + 1_000;
    try std.testing.expectEqual(@as(i64, 14_000), ui.http_cache.currentAgeMs(&headers, response_ms, response_ms + 4_000));

    try headers.append("Cache-Control", "max-age=60");
    try std.testing.expectEqual(@as(i64, 60_000), ui.http_cache.freshnessLifetimeMs(&headers, 200, response_ms));

    headers.remove("Cache-Control");
    try headers.append("Expires", "Sun, 06 Nov 1994 08:50:37 GMT");
    try std.testing.expectEqual(@as(i64, 60_000), ui.http_cache.freshnessLifetimeMs(&headers, 200, response_ms));

    headers.remove("Expires");
    try headers.append("Last-Modified", "Sun, 06 Nov 1994 08:39:37 GMT");
    try std.testing.expectEqual(@as(i64, 60_000), ui.http_cache.freshnessLifetimeMs(&headers, 200, response_ms));
}

test "http cache: store and reuse decisions follow WebKit" {
    const allocator = std.testing.allocator;
    var headers = HeaderList.init(allocator);
    defer headers.deinit();
    try headers.append("Cache-Control", "max-age=60");
    try std.testing.expectEqual(ui.http_cache.StoreDecision.yes, ui.http_cache.storeDecision(200, &headers, &.{}, 0, 10, 4096));
    try headers.append("Cache-Control", "no-store");
    try std.testing.expectEqual(ui.http_cache.StoreDecision.no_store_response, ui.http_cache.storeDecision(200, &headers, &.{}, 0, 10, 4096));

    var plain = HeaderList.init(allocator);
    defer plain.deinit();
    try plain.append("ETag", "\"v1\"");
    // A validator makes even a zero-lifetime response reusable.
    try std.testing.expectEqual(ui.http_cache.StoreDecision.yes, ui.http_cache.storeDecision(200, &plain, &.{}, 0, 10, 4096));
    var empty = HeaderList.init(allocator);
    defer empty.deinit();
    try std.testing.expectEqual(ui.http_cache.StoreDecision.no_unlikely_reuse, ui.http_cache.storeDecision(200, &empty, &.{}, 0, 10, 4096));
    var partial = HeaderList.init(allocator);
    defer partial.deinit();
    try partial.append("Cache-Control", "max-age=60");
    try std.testing.expectEqual(ui.http_cache.StoreDecision.no_status, ui.http_cache.storeDecision(206, &partial, &.{}, 0, 10, 4096));

    var reusable = HeaderList.init(allocator);
    defer reusable.deinit();
    try reusable.append("Cache-Control", "max-age=60, must-revalidate");
    try reusable.append("ETag", "\"v1\"");
    try std.testing.expectEqual(ui.http_cache.ReuseDecision.use, ui.http_cache.reuseDecision(200, &reusable, &.{}, 0, 1_000));
    try std.testing.expectEqual(ui.http_cache.ReuseDecision.validate, ui.http_cache.reuseDecision(200, &reusable, &.{}, 0, 70_000));
    try std.testing.expectEqual(ui.http_cache.ReuseDecision.miss, ui.http_cache.reuseDecision(200, &empty, &.{}, 0, 70_000));
    const request = [_]Header{.{ .name = "Cache-Control", .value = "no-cache" }};
    try std.testing.expectEqual(ui.http_cache.ReuseDecision.validate, ui.http_cache.reuseDecision(200, &reusable, &request, 0, 1_000));
    var stale_ok = HeaderList.init(allocator);
    defer stale_ok.deinit();
    try stale_ok.append("Cache-Control", "max-age=60");
    try stale_ok.append("ETag", "\"v1\"");
    const max_stale = [_]Header{.{ .name = "Cache-Control", .value = "max-stale=120" }};
    try std.testing.expectEqual(ui.http_cache.ReuseDecision.use, ui.http_cache.reuseDecision(200, &stale_ok, &max_stale, 0, 90_000));
    // must-revalidate forbids serving stale even when max-stale allows it.
    try std.testing.expectEqual(ui.http_cache.ReuseDecision.validate, ui.http_cache.reuseDecision(200, &reusable, &max_stale, 0, 90_000));
}

test "http cache: a 304 merges only the allowed headers" {
    const allocator = std.testing.allocator;
    var stored = HeaderList.init(allocator);
    defer stored.deinit();
    try stored.append("Content-Type", "text/plain");
    try stored.append("Cache-Control", "max-age=0");
    var validating = HeaderList.init(allocator);
    defer validating.deinit();
    try validating.append("Content-Type", "application/json");
    try validating.append("Content-Length", "999");
    try validating.append("Cache-Control", "max-age=60");
    try validating.append("X-Foo", "bar");
    ui.http_cache.updateHeadersAfterRevalidation(&stored, &validating);
    try std.testing.expectEqualStrings("text/plain", stored.get("content-type").?);
    try std.testing.expectEqualStrings("max-age=60", stored.get("cache-control").?);
    try std.testing.expectEqualStrings("bar", stored.get("x-foo").?);
    try std.testing.expect(stored.get("content-length") == null);
}

test "http cache: serves fresh responses, revalidates stale ones and applies Vary" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var fresh = Fake{ .body = "fresh", .cache_control = &.{"max-age=60"}, .etag = "\"v1\"" };
    var cache = try Cache.init(allocator, 4096, io);
    defer cache.deinit();
    var first = try cache.fetch(allocator, io, fresh.impl(), "https://example.test/a.png", &.{}, 1_000);
    defer first.deinit(allocator);
    var second = try cache.fetch(allocator, io, fresh.impl(), "https://example.test/a.png", &.{}, 2_000);
    defer second.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), fresh.calls);
    try std.testing.expectEqualStrings("fresh", second.body);
    try std.testing.expectEqualStrings("1", second.headers.get("age").?);

    var stale = Fake{
        .body = "stale",
        .statuses = &.{ 200, 304 },
        .cache_control = &.{ "max-age=0", "max-age=60" },
        .etag = "\"v1\"",
        .extra_name = "X-Revalidated",
        .extra_value = "yes",
    };
    var cache2 = try Cache.init(allocator, 4096, io);
    defer cache2.deinit();
    var old = try cache2.fetch(allocator, io, stale.impl(), "https://example.test/b.png", &.{}, 1_000);
    old.deinit(allocator);
    var revalidated = try cache2.fetch(allocator, io, stale.impl(), "https://example.test/b.png", &.{}, 10_000);
    defer revalidated.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 2), stale.calls);
    try std.testing.expect(stale.saw_if_none_match);
    try std.testing.expectEqualStrings("stale", revalidated.body);
    try std.testing.expectEqualStrings("max-age=60", revalidated.headers.get("cache-control").?);
    try std.testing.expectEqualStrings("yes", revalidated.headers.get("x-revalidated").?);

    var varied = Fake{ .body = "vary", .vary = "Accept", .cache_control = &.{"max-age=60"} };
    var cache3 = try Cache.init(allocator, 4096, io);
    defer cache3.deinit();
    const plain = [_]Header{.{ .name = "Accept", .value = "text/plain" }};
    const image = [_]Header{.{ .name = "Accept", .value = "image/png" }};
    var one = try cache3.fetch(allocator, io, varied.impl(), "https://example.test/c.png", &plain, 0);
    one.deinit(allocator);
    var two = try cache3.fetch(allocator, io, varied.impl(), "https://example.test/c.png", &image, 0);
    two.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 2), varied.calls);
    var three = try cache3.fetch(allocator, io, varied.impl(), "https://example.test/c.png", &plain, 0);
    defer three.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 2), varied.calls);

    var no_store = Fake{ .body = "n", .cache_control = &.{"no-store"} };
    var cache4 = try Cache.init(allocator, 4096, io);
    defer cache4.deinit();
    var a = try cache4.fetch(allocator, io, no_store.impl(), "https://example.test/d.png", &.{}, 0);
    a.deinit(allocator);
    var b = try cache4.fetch(allocator, io, no_store.impl(), "https://example.test/d.png", &.{}, 0);
    b.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 2), no_store.calls);
}

test "http cache: evicts least recently used entries when over budget" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var fake = Fake{ .body = "0123456789012345678901234567890123456789", .cache_control = &.{"max-age=60"} };
    var cache = try Cache.init(allocator, 150, io);
    defer cache.deinit();
    var a = try cache.fetch(allocator, io, fake.impl(), "https://example.test/one.png", &.{}, 0);
    a.deinit(allocator);
    var b = try cache.fetch(allocator, io, fake.impl(), "https://example.test/two.png", &.{}, 0);
    b.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 2), fake.calls);

    var a2 = try cache.fetch(allocator, io, fake.impl(), "https://example.test/one.png", &.{}, 0);
    defer a2.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 3), fake.calls);
}

test "image loader: extensionless remote ICO is decoded, uploaded and painted" {
    if (!ui.image_decode.magickwand_available) return error.SkipZigTest;
    // One 32-bit DIB entry. The bitmap height includes the padded AND mask.
    const ico = "\x00\x00\x01\x00\x01\x00" ++
        "\x01\x01\x00\x00\x01\x00\x20\x00\x30\x00\x00\x00\x16\x00\x00\x00" ++
        "\x28\x00\x00\x00\x01\x00\x00\x00\x02\x00\x00\x00\x01\x00\x20\x00" ++
        @as([24]u8, @splat(0)) ++ "\x00\x00\xff\xff\x00\x00\x00\x00";
    try expectRemoteImage(ico, "image/vnd.microsoft.icon", 1, 1);
}

test "image loader: extensionless SVG badge is rasterized, uploaded and painted" {
    if (!ui.image_decode.magickwand_available) return error.SkipZigTest;
    const svg = "<!-- badge --><svg width='48' height='16' xmlns='http://www.w3.org/2000/svg'>" ++
        "<rect width='48' height='16' fill='#087'/><text x='2' y='12' fill='white'>build</text></svg>";
    try expectRemoteImage(svg, "image/svg+xml", 48, 16);
}

fn expectRemoteImage(body: []const u8, mime: []const u8, width: usize, height: usize) !void {
    const url = "https://example.test/images/abcdef";
    var fake = Fake{ .body = body, .extra_name = "Content-Type", .extra_value = mime };
    var runtime = ui.image.Runtime.init(std.testing.allocator);
    defer runtime.deinit();
    runtime.setProtocol(.unicode_placeholders);
    var surface = try ui.Window.init(std.testing.allocator, .{ .cols = 8, .rows = 4, .image_runtime = &runtime });
    defer surface.deinit();
    const doc = surface.document();
    doc.images.setRemoteFetch(fake.impl());
    const root = try doc.createElement(.div);
    doc.setRoot(root);
    const img = try doc.createElement(.img);
    try img.setSrc(url, std.testing.io);
    _ = try root.appendChild(img);
    try surface.paintFrame();

    try std.testing.expectEqual(ui.ImageStatus.ready, doc.images.statusForSrc(url));
    const entry = doc.images.entryForSrc(url).?;
    try std.testing.expectEqual(width, entry.width_px);
    try std.testing.expectEqual(height, entry.height_px);
    try std.testing.expect(ui.image_decode.isPng(entry.payload.bytes()));
    try std.testing.expect(entry.uploaded);
    const grid = surface.grid();
    try std.testing.expectEqual(ui.image.placeholder_codepoint, grid.cluster[grid.index(0, 0)]);
}

test "image loader: remote sources share the runtime HTTP cache" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const url = "https://example.test/pic.png";
    const png = try pngBytes(allocator);
    defer allocator.free(png);

    var fake = Fake{ .body = png, .cache_control = &.{"max-age=60"}, .etag = "\"v1\"" };
    var runtime = ui.image.Runtime.init(allocator);
    defer runtime.deinit();
    runtime.setProtocol(.unicode_placeholders);

    const makeSurface = struct {
        fn make(alloc: std.mem.Allocator, runtime_ptr: *ui.image.Runtime, fetch_context: *Fake) !*ui.Window {
            const surface = try alloc.create(ui.Window);
            errdefer alloc.destroy(surface);
            surface.* = try ui.Window.init(alloc, .{
                .cols = 4,
                .rows = 2,
                .image_runtime = runtime_ptr,
            });
            surface.document().images.setRemoteFetch(.{ .context = fetch_context, .fetch = Fake.fetch });
            return surface;
        }
    };
    const first = try makeSurface.make(allocator, &runtime, &fake);
    defer {
        first.deinit();
        allocator.destroy(first);
    }
    const second = try makeSurface.make(allocator, &runtime, &fake);
    defer {
        second.deinit();
        allocator.destroy(second);
    }

    try std.testing.expectEqual(ui.ImageStatus.ready, first.document().images.request(url, io));
    const one = first.document().images.entryForSrc(url) orelse return error.TestExpectedImageEntry;
    try std.testing.expectEqual(@as(usize, 1), one.width_px);

    try std.testing.expectEqual(ui.ImageStatus.ready, second.document().images.request(url, io));
    try std.testing.expect(second.document().images.entryForSrc(url) != null);
    try std.testing.expectEqual(@as(usize, 1), fake.calls);
}

test "image loader: switching gallery scenes during a remote fetch releases the old runtime safely" {
    const allocator = std.testing.allocator;
    const url = "https://example.test/pic.png";
    const png = try pngBytes(allocator);
    defer allocator.free(png);
    var fake = Fake{ .body = png };
    var worker = try ui.WorkerIo.init(allocator, std.testing.io, .{});
    defer worker.deinit();
    var surface = try ui.Window.init(allocator, .{ .cols = 4, .rows = 2 });
    defer surface.deinit();
    const images = surface.document().images;
    images.setRemoteFetch(fake.impl());
    const before = images.generation;

    {
        var scene = ui.image.Runtime.init(allocator);
        defer scene.deinit();
        // Pre-create the cache so the first dispatch suspends inside Cache.fetch,
        // not while obtaining the random salt for Cache.init.
        _ = scene.publishHttpCache(try Cache.init(allocator, 4096, std.testing.io));
        surface.setImageRuntime(&scene);
        errdefer images.cancelPending();
        try std.testing.expectEqual(ui.ImageStatus.loading, images.request(url, worker.io()));
        try std.testing.expect(worker.dispatch());
        surface.setImageRuntime(null);
        try std.testing.expectEqual(ui.ImageStatus.unknown, images.statusForSrc(url));
        try std.testing.expectEqual(before, images.generation);
        // Switching scenes must not wait for the network worker to finish.
        try std.testing.expect(images.group.token.load(.acquire) != null);
    }

    var next = ui.image.Runtime.init(allocator);
    defer next.deinit();
    surface.setImageRuntime(&next);
    var retry = Fake{ .body = png };
    images.setRemoteFetch(retry.impl());
    try std.testing.expectEqual(ui.ImageStatus.loading, images.request(url, worker.io()));
    try images.group.await(worker.io());
    try std.testing.expectEqual(ui.ImageStatus.ready, images.statusForSrc(url));
    try std.testing.expectEqual(before + 1, images.generation);
    try std.testing.expectEqual(1, fake.calls);
    try std.testing.expectEqual(1, retry.calls);
}

test "image loader: destroying an attached runtime cancels loads during cache creation" {
    const allocator = std.testing.allocator;
    var worker = try ui.WorkerIo.init(allocator, std.testing.io, .{});
    defer worker.deinit();
    const images = try ui.ImageStore.init(allocator, null, "");
    defer images.deinit();
    var fake = Fake{};
    images.setRemoteFetch(fake.impl());
    const url = "https://example.test/loading.png";
    {
        var runtime = ui.image.Runtime.init(allocator);
        defer runtime.deinit();
        images.setRuntime(&runtime);
        try std.testing.expectEqual(ui.ImageStatus.loading, images.request(url, worker.io()));
        // The first load suspends to initialize the cache's random salt.
        try std.testing.expect(worker.dispatch());
    }
    try std.testing.expect(images.imageRuntime() == null);
    try images.group.await(worker.io());
    try std.testing.expectEqual(ui.ImageStatus.unknown, images.statusForSrc(url));
    try std.testing.expectEqual(0, fake.calls);
}

test "http cache: HeaderList packing, aliasing, compaction and O(1) LRU order" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    // Exercise HeaderList growth, in-place overwrite, self-aliasing and compaction.
    var headers = HeaderList.init(allocator);
    defer headers.deinit();
    try headers.append("X-First", "alpha");
    try headers.append("X-Second", "beta-value-longer");
    // Self-aliasing: set X-First to a slice borrowed from X-Second while growing.
    try headers.set("X-First", headers.get("x-second").?);
    try std.testing.expectEqualStrings("beta-value-longer", headers.get("x-first").?);
    // Repeated overwrites trigger compaction without leaks.
    for (0..40) |i| {
        var val_buf: [32]u8 = undefined;
        const val = try std.fmt.bufPrint(&val_buf, "iteration-value-{d}", .{i});
        try headers.set("X-Second", val);
    }
    try std.testing.expectEqualStrings("iteration-value-39", headers.get("x-second").?);

    // Verify LRU touch promotes an older entry ahead of a newer one before eviction.
    var fake = Fake{ .body = "0123456789", .cache_control = &.{"max-age=60"} };
    var cache = try Cache.init(allocator, 1024 * 1024, io);
    defer cache.deinit();
    cache.max_entries = 2;

    var r1 = try cache.fetch(allocator, io, fake.impl(), "https://example.test/1", &.{}, 0);
    r1.deinit(allocator);
    var r2 = try cache.fetch(allocator, io, fake.impl(), "https://example.test/2", &.{}, 0);
    r2.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 2), fake.calls);

    // Touch /1 so /2 becomes the LRU victim.
    var r1_hit = try cache.fetch(allocator, io, fake.impl(), "https://example.test/1", &.{}, 1_000);
    r1_hit.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 2), fake.calls);

    // Inserting /3 evicts /2, leaving /1 cached.
    var r3 = try cache.fetch(allocator, io, fake.impl(), "https://example.test/3", &.{}, 1_000);
    r3.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 3), fake.calls);

    var r1_still = try cache.fetch(allocator, io, fake.impl(), "https://example.test/1", &.{}, 2_000);
    r1_still.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 3), fake.calls);

    var r2_miss = try cache.fetch(allocator, io, fake.impl(), "https://example.test/2", &.{}, 2_000);
    r2_miss.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 4), fake.calls);
}

test "http cache: concurrent publishes keep one cache" {
    const testing = std.testing;
    var runtime = ui.image.Runtime.init(testing.allocator);
    defer runtime.deinit();

    const count = 4;
    var candidates: [count]*ui.http_cache.Cache = undefined;
    for (&candidates) |*candidate| candidate.* = try ui.http_cache.Cache.init(testing.allocator, 4096, std.testing.io);

    var results: [count]*ui.http_cache.Cache = undefined;
    var ready = std.atomic.Value(u32).init(0);
    const Runner = struct {
        runtime: *ui.image.Runtime,
        candidate: *ui.http_cache.Cache,
        result: **ui.http_cache.Cache,
        ready: *std.atomic.Value(u32),
        fn run(self: @This()) void {
            _ = self.ready.fetchAdd(1, .release);
            while (self.ready.load(.acquire) < count) std.atomic.spinLoopHint();
            self.result.* = self.runtime.publishHttpCache(self.candidate);
        }
    };
    var threads: [count]std.Thread = undefined;
    for (0..count) |index| {
        threads[index] = try std.Thread.spawn(.{}, Runner.run, .{Runner{
            .runtime = &runtime,
            .candidate = candidates[index],
            .result = &results[index],
            .ready = &ready,
        }});
    }
    for (threads) |thread| thread.join();
    for (results) |result| try testing.expectEqual(results[0], result);
}
