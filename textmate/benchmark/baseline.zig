//! Committed TextMate benchmark baseline: format, parsing, and regression checking.
//!
//! Mirrors `ui/bench/baseline.zig`. The baseline is JSONL with one `#` metadata
//! header so a reviewer sees how and where it was recorded:
//!
//!     # textmate-bench baseline v1 mode=ReleaseFast host=linux-x86_64 zig=0.17.1 runs=3 theme=dark_vs fonts=false
//!     {"label":"large.js (line2)","median_ns":...,"allocs":0,"alloc_bytes":0,"state_allocs":5349,"state_bytes":457216,"checksum":"0x657b1a66"}
//!
//! Entries borrow the parsed text (`std.json.parseFromSliceLeaky`); callers
//! keep the baseline buffer alive for as long as the entries are used.

const std = @import("std");

pub const Entry = struct {
    label: []const u8,
    median_ns: i64,
    allocs: i64,
    alloc_bytes: i64,
    state_allocs: i64,
    state_bytes: i64,
    checksum: []const u8,
};

pub const Meta = struct {
    mode: []const u8 = "",
    host: []const u8 = "",
    zig: []const u8 = "",
    runs: usize = 0,
    theme: []const u8 = "",
    fonts: bool = false,
};

pub const Limits = struct {
    /// Allowed median increase over the baseline, in percent.
    max_timing_percent: f64 = 50,
    /// Allowed requested-byte increase over the baseline, in percent.
    max_alloc_percent: f64 = 5,
    /// Absolute timing increase below which a ratio does not fail the run.
    timing_floor_ns: i64 = 500_000,
};

pub const Reading = struct {
    label: []const u8,
    median_ns: i64,
    allocs: i64,
    alloc_bytes: i64,
    state_allocs: i64,
    state_bytes: i64,
    checksum: []const u8,
};

pub const ViolationKind = enum {
    timing,
    allocation,
    state_allocation,
    checksum,
    missing,
};

pub const Violation = struct {
    label: []const u8,
    kind: ViolationKind,
    baseline: i64,
    current: i64,
    limit_percent: f64,
    delta: i64,
    baseline_checksum: []const u8 = "",
    current_checksum: []const u8 = "",
};

pub const Report = struct {
    compared: usize = 0,
    /// Measurements present in this run but absent from the baseline. They are
    /// reported, not gated, until the baseline is refreshed.
    new_labels: std.ArrayList([]const u8) = .empty,
    violations: std.ArrayList(Violation) = .empty,

    pub fn deinit(self: *Report, allocator: std.mem.Allocator) void {
        self.new_labels.deinit(allocator);
        self.violations.deinit(allocator);
    }

    pub fn passed(self: *const Report) bool {
        return self.violations.items.len == 0;
    }
};

pub const Parsed = struct {
    meta: ?Meta = null,
    entries: std.ArrayList(Entry) = .empty,

    pub fn deinit(self: *Parsed, allocator: std.mem.Allocator) void {
        self.entries.deinit(allocator);
    }
};

/// Parses a committed baseline. Blank lines and `#` comments are ignored (the
/// first comment that contains metadata keys becomes `meta`). Every other line
/// must be a complete entry.
pub fn parse(allocator: std.mem.Allocator, data: []const u8) !Parsed {
    var parsed = Parsed{};
    errdefer parsed.deinit(allocator);

    var line_number: usize = 0;
    var lines = std.mem.splitScalar(u8, data, '\n');
    while (lines.next()) |raw_line| {
        line_number += 1;
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (line.len == 0) continue;
        if (line[0] == '#') {
            if (parsed.meta == null) parsed.meta = try parseMeta(line);
            continue;
        }

        const entry = std.json.parseFromSliceLeaky(Entry, allocator, line, .{}) catch {
            std.debug.print("baseline: invalid entry at line {d}: {s}\n", .{ line_number, line });
            return error.InvalidBaselineLine;
        };
        if (entry.label.len == 0 or entry.checksum.len == 0) {
            std.debug.print("baseline: empty label or checksum at line {d}\n", .{line_number});
            return error.InvalidBaselineValue;
        }
        if (entry.median_ns < 0 or entry.allocs < 0 or entry.alloc_bytes < 0 or
            entry.state_allocs < 0 or entry.state_bytes < 0)
        {
            std.debug.print("baseline: negative value at line {d}\n", .{line_number});
            return error.InvalidBaselineValue;
        }
        for (parsed.entries.items) |existing| {
            if (std.mem.eql(u8, existing.label, entry.label)) {
                std.debug.print("baseline: duplicate label at line {d}: {s}\n", .{ line_number, entry.label });
                return error.DuplicateBaselineLabel;
            }
        }
        try parsed.entries.append(allocator, entry);
    }
    return parsed;
}

fn parseMeta(line: []const u8) !Meta {
    var meta = Meta{};
    var recognized = false;
    var tokens = std.mem.tokenizeAny(u8, line[1..], " \t");
    while (tokens.next()) |token| {
        const separator = std.mem.indexOfScalar(u8, token, '=') orelse continue;
        const key = token[0..separator];
        const value = token[separator + 1 ..];
        if (std.mem.eql(u8, key, "mode")) {
            meta.mode = value;
        } else if (std.mem.eql(u8, key, "host")) {
            meta.host = value;
        } else if (std.mem.eql(u8, key, "zig")) {
            meta.zig = value;
        } else if (std.mem.eql(u8, key, "runs")) {
            meta.runs = std.fmt.parseUnsigned(usize, value, 10) catch return error.InvalidBaselineMeta;
        } else if (std.mem.eql(u8, key, "theme")) {
            meta.theme = value;
        } else if (std.mem.eql(u8, key, "fonts")) {
            meta.fonts = std.mem.eql(u8, value, "true");
        } else {
            continue;
        }
        recognized = true;
    }
    if (!recognized) return error.InvalidBaselineMeta;
    return meta;
}

pub fn writeEntryJson(writer: *std.Io.Writer, entry: Entry) !void {
    try writer.print(
        "{{\"label\":\"{s}\",\"median_ns\":{d},\"allocs\":{d},\"alloc_bytes\":{d},\"state_allocs\":{d},\"state_bytes\":{d},\"checksum\":\"{s}\"}}\n",
        .{
            entry.label,
            entry.median_ns,
            entry.allocs,
            entry.alloc_bytes,
            entry.state_allocs,
            entry.state_bytes,
            entry.checksum,
        },
    );
}

/// Writes the metadata header followed by one JSON object per entry.
pub fn write(writer: *std.Io.Writer, meta: Meta, entries: []const Entry) !void {
    try writer.print(
        "# textmate-bench baseline v1 mode={s} host={s} zig={s} runs={d} theme={s} fonts={s}\n",
        .{
            meta.mode,
            meta.host,
            meta.zig,
            meta.runs,
            meta.theme,
            if (meta.fonts) @as([]const u8, "true") else @as([]const u8, "false"),
        },
    );
    for (entries) |entry| {
        try writeEntryJson(writer, entry);
    }
}

/// Compares this run's readings with the committed baseline. Checks timing
/// medians, general heap allocation bytes, persistent state allocation bytes,
/// tokenization checksums, and missing baseline labels.
pub fn compare(
    allocator: std.mem.Allocator,
    baseline_entries: []const Entry,
    readings: []const Reading,
    limits: Limits,
) !Report {
    var report = Report{};
    errdefer report.deinit(allocator);

    for (readings) |reading| {
        const base = findEntry(baseline_entries, reading.label) orelse {
            try report.new_labels.append(allocator, reading.label);
            continue;
        };
        report.compared += 1;

        if (!std.mem.eql(u8, base.checksum, reading.checksum)) {
            try report.violations.append(allocator, .{
                .label = reading.label,
                .kind = .checksum,
                .baseline = 0,
                .current = 0,
                .limit_percent = 0,
                .delta = 0,
                .baseline_checksum = base.checksum,
                .current_checksum = reading.checksum,
            });
        }

        const timing_delta = reading.median_ns - base.median_ns;
        const timing_limit = @max(
            @as(f64, @floatFromInt(base.median_ns)) * limits.max_timing_percent / 100.0,
            @as(f64, @floatFromInt(limits.timing_floor_ns)),
        );
        if (@as(f64, @floatFromInt(timing_delta)) > timing_limit) {
            try report.violations.append(allocator, .{
                .label = reading.label,
                .kind = .timing,
                .baseline = base.median_ns,
                .current = reading.median_ns,
                .limit_percent = limits.max_timing_percent,
                .delta = timing_delta,
            });
        }

        if (exceedsAllocLimit(base.alloc_bytes, reading.alloc_bytes, limits.max_alloc_percent)) {
            try report.violations.append(allocator, .{
                .label = reading.label,
                .kind = .allocation,
                .baseline = base.alloc_bytes,
                .current = reading.alloc_bytes,
                .limit_percent = limits.max_alloc_percent,
                .delta = reading.alloc_bytes - base.alloc_bytes,
            });
        }

        if (exceedsAllocLimit(base.state_bytes, reading.state_bytes, limits.max_alloc_percent)) {
            try report.violations.append(allocator, .{
                .label = reading.label,
                .kind = .state_allocation,
                .baseline = base.state_bytes,
                .current = reading.state_bytes,
                .limit_percent = limits.max_alloc_percent,
                .delta = reading.state_bytes - base.state_bytes,
            });
        }
    }

    for (baseline_entries) |base| {
        var found = false;
        for (readings) |reading| {
            if (std.mem.eql(u8, reading.label, base.label)) {
                found = true;
                break;
            }
        }
        if (!found) {
            try report.violations.append(allocator, .{
                .label = base.label,
                .kind = .missing,
                .baseline = base.median_ns,
                .current = 0,
                .limit_percent = 0,
                .delta = -base.median_ns,
            });
        }
    }

    return report;
}

fn exceedsAllocLimit(base_bytes: i64, current_bytes: i64, max_percent: f64) bool {
    if (base_bytes == 0) return current_bytes > 0;
    const delta = current_bytes - base_bytes;
    return @as(f64, @floatFromInt(delta)) > @as(f64, @floatFromInt(base_bytes)) * max_percent / 100.0;
}

pub fn percentDelta(baseline_val: i64, current_val: i64) f64 {
    if (baseline_val <= 0) return if (current_val == 0) 0.0 else 100.0;
    return (@as(f64, @floatFromInt(current_val - baseline_val)) * 100.0) / @as(f64, @floatFromInt(baseline_val));
}

pub fn findEntry(entries: []const Entry, label: []const u8) ?*const Entry {
    for (entries) |*entry| {
        if (std.mem.eql(u8, entry.label, label)) return entry;
    }
    return null;
}

test "baseline round-trip write and parse" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    const entries = [_]Entry{
        .{
            .label = "large.js (line2)",
            .median_ns = 140_000_000,
            .allocs = 0,
            .alloc_bytes = 0,
            .state_allocs = 5349,
            .state_bytes = 457216,
            .checksum = "0x657b1a66",
        },
        .{
            .label = "inc-single-js",
            .median_ns = 13_550_000,
            .allocs = 0,
            .alloc_bytes = 0,
            .state_allocs = 0,
            .state_bytes = 0,
            .checksum = "0x62766bc8",
        },
    };
    const meta = Meta{
        .mode = "ReleaseFast",
        .host = "linux-x86_64",
        .zig = "0.17.1",
        .runs = 3,
        .theme = "dark_vs",
        .fonts = false,
    };

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try write(&out.writer, meta, &entries);

    var parsed = try parse(arena.allocator(), out.written());
    defer parsed.deinit(arena.allocator());
    try std.testing.expect(parsed.meta != null);
    try std.testing.expectEqualStrings("ReleaseFast", parsed.meta.?.mode);
    try std.testing.expectEqual(@as(usize, 3), parsed.meta.?.runs);
    try std.testing.expectEqual(false, parsed.meta.?.fonts);
    try std.testing.expectEqual(@as(usize, 2), parsed.entries.items.len);
    try std.testing.expectEqualStrings("0x657b1a66", parsed.entries.items[0].checksum);
}

test "baseline compare catches timing, allocation, checksum, and missing regressions" {
    const allocator = std.testing.allocator;
    const base = [_]Entry{
        .{ .label = "a", .median_ns = 10_000_000, .allocs = 0, .alloc_bytes = 0, .state_allocs = 10, .state_bytes = 1000, .checksum = "0x11111111" },
        .{ .label = "b", .median_ns = 100_000, .allocs = 0, .alloc_bytes = 0, .state_allocs = 0, .state_bytes = 0, .checksum = "0x22222222" },
        .{ .label = "gone", .median_ns = 5_000_000, .allocs = 0, .alloc_bytes = 0, .state_allocs = 0, .state_bytes = 0, .checksum = "0x33333333" },
    };
    const readings = [_]Reading{
        // Timing +60%, alloc 0 -> 64, state +20%, checksum changed
        .{ .label = "a", .median_ns = 16_000_000, .allocs = 1, .alloc_bytes = 64, .state_allocs = 12, .state_bytes = 1200, .checksum = "0xdeadbeef" },
        // Within 500 us floor even though +200%
        .{ .label = "b", .median_ns = 300_000, .allocs = 0, .alloc_bytes = 0, .state_allocs = 0, .state_bytes = 0, .checksum = "0x22222222" },
        // New label is reported, not failed
        .{ .label = "brand-new", .median_ns = 1_000_000, .allocs = 0, .alloc_bytes = 0, .state_allocs = 0, .state_bytes = 0, .checksum = "0x44444444" },
    };

    var report = try compare(allocator, &base, &readings, .{
        .max_timing_percent = 50,
        .max_alloc_percent = 5,
        .timing_floor_ns = 500_000,
    });
    defer report.deinit(allocator);

    try std.testing.expect(!report.passed());
    try std.testing.expectEqual(@as(usize, 2), report.compared);
    try std.testing.expectEqual(@as(usize, 1), report.new_labels.items.len);
    // Violations: checksum(a), timing(a), allocation(a), state_allocation(a), missing(gone)
    try std.testing.expectEqual(@as(usize, 5), report.violations.items.len);
    try std.testing.expectEqual(ViolationKind.checksum, report.violations.items[0].kind);
    try std.testing.expectEqual(ViolationKind.timing, report.violations.items[1].kind);
    try std.testing.expectEqual(ViolationKind.allocation, report.violations.items[2].kind);
    try std.testing.expectEqual(ViolationKind.state_allocation, report.violations.items[3].kind);
    try std.testing.expectEqual(ViolationKind.missing, report.violations.items[4].kind);
}
