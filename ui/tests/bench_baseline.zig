const std = @import("std");
const baseline = @import("bench_baseline");

test "baseline parses the metadata header and JSONL entries" {
    const data =
        \\# ui-bench baseline v1 mode=fast host=linux-x86_64 zig=0.17.1 runs=7 iterations=20 allocated=true
        \\
        \\{"label":"startup: scene to first frame","first_ns":100,"median_ns":200,"alloc_bytes":300}
        \\{"label":"scroll: one retained row","first_ns":10,"median_ns":20,"alloc_bytes":0}
        \\
    ;
    var parsed = try baseline.parse(std.testing.allocator, data);
    defer parsed.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 2), parsed.entries.items.len);
    try std.testing.expectEqualStrings("startup: scene to first frame", parsed.entries.items[0].label);
    try std.testing.expectEqual(@as(i64, 200), parsed.entries.items[0].median_ns);
    try std.testing.expectEqual(@as(i64, 0), parsed.entries.items[1].alloc_bytes);

    const meta = parsed.meta orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("fast", meta.mode);
    try std.testing.expectEqualStrings("linux-x86_64", meta.host);
    try std.testing.expectEqualStrings("0.17.1", meta.zig);
    try std.testing.expectEqual(@as(usize, 7), meta.runs);
    try std.testing.expectEqual(@as(usize, 20), meta.iterations);
    try std.testing.expect(meta.allocated);
}

test "baseline rejects malformed entries and metadata" {
    const malformed_entry =
        \\# ui-bench baseline v1 mode=fast host=linux-x86_64 zig=0.17.1 runs=7 iterations=20 allocated=true
        \\{"label":"broken"
        \\
    ;
    try std.testing.expectError(error.InvalidBaselineLine, baseline.parse(std.testing.allocator, malformed_entry));

    const malformed_meta =
        \\# ui-bench baseline v1 mode=fast host=linux-x86_64 zig=0.17.1 runs=seven iterations=20 allocated=true
        \\{"label":"startup: scene to first frame","first_ns":100,"median_ns":200,"alloc_bytes":300}
        \\
    ;
    try std.testing.expectError(error.InvalidBaselineMeta, baseline.parse(std.testing.allocator, malformed_meta));

    const duplicate =
        \\{"label":"startup: scene to first frame","first_ns":100,"median_ns":200,"alloc_bytes":300}
        \\{"label":"startup: scene to first frame","first_ns":100,"median_ns":200,"alloc_bytes":300}
        \\
    ;
    try std.testing.expectError(error.DuplicateBaselineLabel, baseline.parse(std.testing.allocator, duplicate));
}

test "baseline write round-trips through parse" {
    const entries = [_]baseline.Entry{
        .{ .label = "startup: scene to first frame", .first_ns = 100, .median_ns = 200, .alloc_bytes = 300 },
        .{ .label = "editor: edit one retained line", .first_ns = 10, .median_ns = 20, .alloc_bytes = 0 },
    };
    const meta = baseline.Meta{
        .mode = "fast",
        .host = "linux-x86_64",
        .zig = "0.17.1",
        .runs = 7,
        .iterations = 20,
        .allocated = true,
    };

    var text: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer text.deinit();
    try baseline.write(&text.writer, meta, &entries);

    var parsed = try baseline.parse(std.testing.allocator, text.written());
    defer parsed.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, entries.len), parsed.entries.items.len);
    try std.testing.expectEqualStrings(entries[1].label, parsed.entries.items[1].label);
    try std.testing.expectEqual(entries[1].median_ns, parsed.entries.items[1].median_ns);
    const parsed_meta = parsed.meta orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings(meta.host, parsed_meta.host);
    try std.testing.expect(parsed_meta.allocated);
}

test "baseline compare detects timing, allocation and missing measurements" {
    const entries = [_]baseline.Entry{
        .{ .label = "slower", .first_ns = 0, .median_ns = 100_000, .alloc_bytes = 1_000 },
        .{ .label = "same", .first_ns = 0, .median_ns = 100_000, .alloc_bytes = 0 },
        .{ .label = "removed", .first_ns = 0, .median_ns = 50_000, .alloc_bytes = 0 },
    };
    const readings = [_]baseline.Reading{
        .{ .label = "slower", .median_ns = 200_000, .alloc_bytes = 2_000 },
        .{ .label = "same", .median_ns = 100_000, .alloc_bytes = 0 },
        .{ .label = "added", .median_ns = 10_000, .alloc_bytes = 10 },
    };
    const limits = baseline.Limits{
        .max_timing_percent = 50,
        .max_alloc_percent = 5,
        .timing_floor_ns = 10_000,
    };

    var report = try baseline.compare(std.testing.allocator, &entries, &readings, limits);
    defer report.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 2), report.compared);
    try std.testing.expectEqual(@as(usize, 1), report.new_labels.items.len);
    try std.testing.expectEqualStrings("added", report.new_labels.items[0]);
    try std.testing.expect(!report.passed());
    try std.testing.expectEqual(@as(usize, 3), report.violations.items.len);

    try std.testing.expectEqual(baseline.ViolationKind.timing, report.violations.items[0].kind);
    try std.testing.expectEqualStrings("slower", report.violations.items[0].label);
    try std.testing.expectEqual(@as(i64, 100_000), report.violations.items[0].delta);
    try std.testing.expectEqual(baseline.ViolationKind.allocation, report.violations.items[1].kind);
    try std.testing.expectEqual(baseline.ViolationKind.missing, report.violations.items[2].kind);
    try std.testing.expectEqualStrings("removed", report.violations.items[2].label);
}

test "baseline compare applies the absolute timing floor" {
    const entries = [_]baseline.Entry{
        .{ .label = "tiny", .first_ns = 0, .median_ns = 5_000, .alloc_bytes = 0 },
    };
    const readings = [_]baseline.Reading{
        .{ .label = "tiny", .median_ns = 12_000, .alloc_bytes = 0 },
    };
    const limits = baseline.Limits{
        .max_timing_percent = 50,
        .max_alloc_percent = 5,
        .timing_floor_ns = 10_000,
    };

    var report = try baseline.compare(std.testing.allocator, &entries, &readings, limits);
    defer report.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 1), report.compared);
    try std.testing.expect(report.passed());
}

test "baseline compare rejects the first allocation on a zero-byte measurement" {
    const entries = [_]baseline.Entry{
        .{ .label = "editor", .first_ns = 0, .median_ns = 10_000, .alloc_bytes = 0 },
    };
    const readings = [_]baseline.Reading{
        .{ .label = "editor", .median_ns = 10_000, .alloc_bytes = 1 },
    };
    const limits = baseline.Limits{
        .max_timing_percent = 50,
        .max_alloc_percent = 5,
        .timing_floor_ns = 10_000,
    };

    var report = try baseline.compare(std.testing.allocator, &entries, &readings, limits);
    defer report.deinit(std.testing.allocator);

    try std.testing.expect(!report.passed());
    try std.testing.expectEqual(@as(usize, 1), report.violations.items.len);
    try std.testing.expectEqual(baseline.ViolationKind.allocation, report.violations.items[0].kind);
}

test "baseline compare scales timing baselines with the calibration factor" {
    const entries = [_]baseline.Entry{
        .{ .label = "scenario", .first_ns = 0, .median_ns = 100_000, .alloc_bytes = 1_000 },
    };
    const limits = baseline.Limits{
        .max_timing_percent = 50,
        .max_alloc_percent = 5,
        .timing_floor_ns = 10_000,
        .timing_scale = 2.0,
    };

    const within_scaled_budget = [_]baseline.Reading{
        .{ .label = "scenario", .median_ns = 180_000, .alloc_bytes = 1_000 },
    };
    var passing = try baseline.compare(std.testing.allocator, &entries, &within_scaled_budget, limits);
    defer passing.deinit(std.testing.allocator);
    try std.testing.expect(passing.passed());
    try std.testing.expectEqual(@as(f64, 2.0), passing.timing_scale);

    const over_scaled_budget = [_]baseline.Reading{
        .{ .label = "scenario", .median_ns = 320_000, .alloc_bytes = 1_000 },
    };
    var failing = try baseline.compare(std.testing.allocator, &entries, &over_scaled_budget, limits);
    defer failing.deinit(std.testing.allocator);
    try std.testing.expect(!failing.passed());
    try std.testing.expectEqual(@as(usize, 1), failing.violations.items.len);
    try std.testing.expectEqual(@as(i64, 200_000), failing.violations.items[0].baseline);
    try std.testing.expectEqual(@as(i64, 120_000), failing.violations.items[0].delta);
}

test "scaledNs ignores a non-finite calibration factor" {
    try std.testing.expectEqual(@as(i64, 200), baseline.scaledNs(100, 2.0));
    try std.testing.expectEqual(@as(i64, 100), baseline.scaledNs(100, std.math.nan(f64)));
    try std.testing.expectEqual(@as(i64, 100), baseline.scaledNs(100, 0));
}
