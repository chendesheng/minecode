//! HTTP response cache: fresh hits on a 200-entry LRU, Vary matching + 304
//! revalidation, and store + LRU eviction under capacity pressure.

const std = @import("std");
const ui = @import("ui");
const harness = @import("../harness.zig");

const entry_count = 200;
const base_time_ms: i64 = 1_700_000_000_000;

const MockServer = struct {
    fetches: usize = 0,
    revalidations: usize = 0,
    mode: enum { fresh_200, vary_304 } = .fresh_200,

    fn fetch(ctx: *anyopaque, allocator: std.mem.Allocator, _: std.Io, request: ui.HttpRequest) anyerror!ui.HttpResponse {
        const self: *MockServer = @ptrCast(@alignCast(ctx));
        self.fetches += 1;

        var headers = ui.http_cache.HeaderList.init(allocator);
        errdefer headers.deinit();

        if (self.mode == .vary_304) {
            for (request.headers) |header| {
                if (std.ascii.eqlIgnoreCase(header.name, "if-none-match")) {
                    self.revalidations += 1;
                    try headers.append("Cache-Control", "public, max-age=60");
                    try headers.append("Date", "Tue, 14 Nov 2023 22:13:20 GMT");
                    try headers.append("ETag", "\"v1\"");
                    return .{
                        .status = 304,
                        .headers = headers,
                        .body = try allocator.alloc(u8, 0),
                    };
                }
            }
            try headers.append("Cache-Control", "public, max-age=60");
            try headers.append("Date", "Tue, 14 Nov 2023 22:13:20 GMT");
            try headers.append("ETag", "\"v1\"");
            try headers.append("Vary", "Accept, Accept-Encoding");
            try headers.append("Content-Type", "image/png");
            const body = try allocator.alloc(u8, 256);
            @memset(body, 0xAB);
            return .{ .status = 200, .headers = headers, .body = body };
        }

        try headers.append("Cache-Control", "public, max-age=3600");
        try headers.append("Date", "Tue, 14 Nov 2023 22:13:20 GMT");
        try headers.append("ETag", "\"img-etag-1\"");
        try headers.append("Content-Type", "image/png");
        const body = try allocator.alloc(u8, 256);
        @memset(body, 0x5A);
        return .{ .status = 200, .headers = headers, .body = body };
    }

    fn asFetch(self: *MockServer) ui.HttpFetch {
        return .{ .context = self, .fetch = fetch };
    }
};

const HitState = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    cache: *ui.HttpCache,
    server: MockServer = .{},
    urls: [entry_count][64]u8 = undefined,
    url_lens: [entry_count]usize = undefined,

    fn init(allocator: std.mem.Allocator, io: std.Io) !HitState {
        const cache = try ui.HttpCache.init(allocator, 8 * 1024 * 1024, io);
        errdefer cache.deinit();
        var state = HitState{ .allocator = allocator, .io = io, .cache = cache };
        for (0..entry_count) |i| {
            const slice = std.fmt.bufPrint(&state.urls[i], "https://cdn.example.com/assets/icon-{d}.png", .{i}) catch unreachable;
            state.url_lens[i] = slice.len;
            var resp = try cache.fetch(allocator, io, state.server.asFetch(), slice, &.{}, base_time_ms);
            resp.deinit(allocator);
        }
        return state;
    }

    fn deinit(self: *HitState) void {
        self.cache.deinit();
    }
};

fn freshHitStep(state: *HitState, index: usize) !void {
    // 20 cache hits across the 200-entry LRU per step.
    for (0..20) |i| {
        const slot = (index * 13 + i * 7) % entry_count;
        const url = state.urls[slot][0..state.url_lens[slot]];
        var resp = try state.cache.fetch(
            state.allocator,
            state.io,
            state.server.asFetch(),
            url,
            &.{},
            base_time_ms + 30_000,
        );
        defer resp.deinit(state.allocator);
        if (resp.status != 200 or resp.body.len != 256) return error.BadCacheHit;
    }
}

const VaryState = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    cache: *ui.HttpCache,
    server: MockServer = .{ .mode = .vary_304 },
    now_ms: i64 = base_time_ms,

    fn init(allocator: std.mem.Allocator, io: std.Io) !VaryState {
        const cache = try ui.HttpCache.init(allocator, 4 * 1024 * 1024, io);
        errdefer cache.deinit();
        var state = VaryState{ .allocator = allocator, .io = io, .cache = cache };
        const req = [_]ui.HttpHeader{
            .{ .name = "Accept", .value = "image/png" },
            .{ .name = "Accept-Encoding", .value = "gzip" },
        };
        var resp = try cache.fetch(allocator, io, state.server.asFetch(), "https://cdn.example.com/banner.png", &req, base_time_ms);
        resp.deinit(allocator);
        return state;
    }

    fn deinit(self: *VaryState) void {
        self.cache.deinit();
    }
};

fn varyAnd304Step(state: *VaryState, index: usize) !void {
    const req = [_]ui.HttpHeader{
        .{ .name = "Accept", .value = "image/png" },
        .{ .name = "Accept-Encoding", .value = "gzip" },
    };
    // 8 fresh Vary hits + 1 stale 304 revalidation per step.
    for (0..8) |_| {
        var resp = try state.cache.fetch(
            state.allocator,
            state.io,
            state.server.asFetch(),
            "https://cdn.example.com/banner.png",
            &req,
            state.now_ms + 5_000,
        );
        defer resp.deinit(state.allocator);
        if (resp.status != 200) return error.BadVaryHit;
    }
    state.now_ms += 120_000 + @as(i64, @intCast(index % 3)) * 1000;
    var revalidated = try state.cache.fetch(
        state.allocator,
        state.io,
        state.server.asFetch(),
        "https://cdn.example.com/banner.png",
        &req,
        state.now_ms,
    );
    defer revalidated.deinit(state.allocator);
    if (revalidated.status != 200) return error.BadRevalidation;
}

const EvictState = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    cache: *ui.HttpCache,
    server: MockServer = .{},
    seq: usize = 0,

    fn init(allocator: std.mem.Allocator, io: std.Io) !EvictState {
        const cache = try ui.HttpCache.init(allocator, 8 * 1024 * 1024, io);
        errdefer cache.deinit();
        cache.max_entries = 64;
        var state = EvictState{ .allocator = allocator, .io = io, .cache = cache };
        // Pre-fill to capacity so every measured store triggers eviction.
        var buf: [64]u8 = undefined;
        for (0..64) |i| {
            const url = std.fmt.bufPrint(&buf, "https://cdn.example.com/evict/{d}.png", .{i}) catch unreachable;
            var resp = try cache.fetch(allocator, io, state.server.asFetch(), url, &.{}, base_time_ms);
            resp.deinit(allocator);
        }
        state.seq = 64;
        return state;
    }

    fn deinit(self: *EvictState) void {
        self.cache.deinit();
    }
};

fn evictStep(state: *EvictState, _: usize) !void {
    var buf: [64]u8 = undefined;
    for (0..8) |_| {
        const url = std.fmt.bufPrint(&buf, "https://cdn.example.com/evict/{d}.png", .{state.seq}) catch unreachable;
        state.seq += 1;
        var resp = try state.cache.fetch(state.allocator, state.io, state.server.asFetch(), url, &.{}, base_time_ms);
        defer resp.deinit(state.allocator);
        if (resp.status != 200) return error.BadStore;
    }
}

pub const scenario = harness.Scenario{
    .name = "http_cache",
    .description = "HTTP cache fresh hits, Vary + 304 revalidation and LRU eviction",
    .run = run,
};

fn run(ctx: *harness.Context) !void {
    var hits = try HitState.init(ctx.allocator, ctx.io);
    defer hits.deinit();
    try ctx.measure("http_cache: fresh hit (200 entries)", &hits, freshHitStep);

    var vary = try VaryState.init(ctx.allocator, ctx.io);
    defer vary.deinit();
    try ctx.measure("http_cache: vary hit and 304 revalidate", &vary, varyAnd304Step);

    var evict = try EvictState.init(ctx.allocator, ctx.io);
    defer evict.deinit();
    try ctx.measure("http_cache: store and lru eviction", &evict, evictStep);
}
