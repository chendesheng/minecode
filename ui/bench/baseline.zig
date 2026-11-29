//! Committed UI benchmark baseline: format, parsing and regression checking.
//!
//! The baseline is JSONL with one `#` metadata header so a reviewer sees how
//! and where it was recorded:
//!
//!     # ui-bench baseline v1 mode=ReleaseFast host=linux-x86_64 zig=0.17.1 runs=7 iterations=20 allocated=true
//!     {"label":"startup: scene to first frame","first_ns":...,"median_ns":...,"alloc_bytes":...}
//!
//! Entries borrow the parsed text (`std.json.parseFromSliceLeaky`); callers
//! keep the baseline buffer alive for as long as the entries are used. The
//! check is deliberately separate from `harness.zig`: it is pure data handling,
//! so it can be unit-tested without running a benchmark.

const std = @import("std");

pub const Entry = struct {
    label: []const u8,
    first_ns: i64,
    median_ns: i64,
    alloc_bytes: i64,
};

pub const Meta = struct {
    mode: []const u8 = "",
    host: []const u8 = "",
    zig: []const u8 = "",
    runs: usize = 0,
    iterations: usize = 0,
    allocated: bool = false,
};

pub const Limits = struct {
    /// Allowed median increase over the baseline, in percent.
    max_timing_percent: f64 = 50,
    /// Allowed requested-byte increase over the baseline, in percent.
    max_alloc_percent: f64 = 5,
    /// Absolute timing increase below which a ratio does not fail the run. The
    /// smallest scenarios are a few microseconds; scheduling noise there would
    /// otherwise dominate.
    timing_floor_ns: i64 = 10_000,
    /// Multiplier for baseline timings derived from the calibration workload
    /// measured in the same run as the scenarios. A different GitHub runner
    /// can be 2x slower than the recording machine; without this factor the
    /// committed baseline would gate hardware, not code.
    timing_scale: f64 = 1.0,
};

pub const Reading = struct {
    label: []const u8,
    median_ns: i64,
    alloc_bytes: i64,
};

pub const ViolationKind = enum { timing, allocation, missing };

pub const Violation = struct {
    label: []const u8,
    kind: ViolationKind,
    baseline: i64,
    current: i64,
    limit_percent: f64,
    delta: i64,
};

pub const Report = struct {
    compared: usize = 0,
    /// Calibration factor applied to baseline timings (current / recorded).
    timing_scale: f64 = 1.0,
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
/// must be a complete entry: a corrupt committed baseline is an error instead
/// of a silently shorter comparison set.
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
        if (entry.label.len == 0) {
            std.debug.print("baseline: empty label at line {d}\n", .{line_number});
            return error.InvalidBaselineValue;
        }
        if (entry.first_ns < 0 or entry.median_ns < 0 or entry.alloc_bytes < 0) {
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
        } else if (std.mem.eql(u8, key, "iterations")) {
            meta.iterations = std.fmt.parseUnsigned(usize, value, 10) catch return error.InvalidBaselineMeta;
        } else if (std.mem.eql(u8, key, "allocated")) {
            meta.allocated = std.mem.eql(u8, value, "true");
        } else {
            continue;
        }
        recognized = true;
    }
    if (!recognized) return error.InvalidBaselineMeta;
    return meta;
}

/// Writes the metadata header followed by one JSON object per entry. The order
/// is the scenario order supplied by the runner, which keeps regenerated
/// baselines diff-friendly.
pub fn write(writer: *std.Io.Writer, meta: Meta, entries: []const Entry) !void {
    try writer.print(
        "# ui-bench baseline v1 mode={s} host={s} zig={s} runs={d} iterations={d} allocated={s}\n",
        .{
            meta.mode,
            meta.host,
            meta.zig,
            meta.runs,
            meta.iterations,
            if (meta.allocated) @as([]const u8, "true") else @as([]const u8, "false"),
        },
    );
    for (entries) |entry| {
        try writer.print(
            "{{\"label\":\"{s}\",\"first_ns\":{d},\"median_ns\":{d},\"alloc_bytes\":{d}}}\n",
            .{ entry.label, entry.first_ns, entry.median_ns, entry.alloc_bytes },
        );
    }
}

/// Compares this run's medians with the committed baseline. A missing baseline
/// label is a violation: a removed or renamed benchmark must not silently
/// disappear from the gate. A label that only exists in this run is reported
/// through `new_labels` and is not gated yet. Timing baselines are multiplied
/// by `limits.timing_scale`; allocation counts are not scaled because the
/// counting allocator measures requested bytes, not time.
pub fn compare(
    allocator: std.mem.Allocator,
    baseline_entries: []const Entry,
    readings: []const Reading,
    limits: Limits,
) !Report {
    var report = Report{ .timing_scale = limits.timing_scale };
    errdefer report.deinit(allocator);

    for (readings) |reading| {
        const base = findEntry(baseline_entries, reading.label) orelse {
            try report.new_labels.append(allocator, reading.label);
            continue;
        };
        report.compared += 1;

        const scaled_baseline_ns = scaledNs(base.median_ns, limits.timing_scale);
        const timing_delta = reading.median_ns - scaled_baseline_ns;
        const timing_limit = @max(
            @as(f64, @floatFromInt(scaled_baseline_ns)) * limits.max_timing_percent / 100.0,
            @as(f64, @floatFromInt(limits.timing_floor_ns)),
        );
        if (@as(f64, @floatFromInt(timing_delta)) > timing_limit) {
            try report.violations.append(allocator, .{
                .label = reading.label,
                .kind = .timing,
                .baseline = scaled_baseline_ns,
                .current = reading.median_ns,
                .limit_percent = limits.max_timing_percent,
                .delta = timing_delta,
            });
        }

        const alloc_delta = reading.alloc_bytes - base.alloc_bytes;
        const alloc_failed = if (base.alloc_bytes == 0)
            reading.alloc_bytes > 0
        else
            @as(f64, @floatFromInt(alloc_delta)) >
                @as(f64, @floatFromInt(base.alloc_bytes)) * limits.max_alloc_percent / 100.0;
        if (alloc_failed) {
            try report.violations.append(allocator, .{
                .label = reading.label,
                .kind = .allocation,
                .baseline = base.alloc_bytes,
                .current = reading.alloc_bytes,
                .limit_percent = limits.max_alloc_percent,
                .delta = alloc_delta,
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

/// Applies the calibration factor to a recorded median. Non-finite or
/// non-positive scales fall back to the recorded value, which keeps a corrupt
/// calibration from turning every measurement into a pass or a failure.
pub fn scaledNs(recorded_ns: i64, scale: f64) i64 {
    if (!std.math.isFinite(scale) or scale <= 0) return recorded_ns;
    return @intFromFloat(@round(@as(f64, @floatFromInt(recorded_ns)) * scale));
}

pub fn findEntry(entries: []const Entry, label: []const u8) ?*const Entry {
    for (entries) |*entry| {
        if (std.mem.eql(u8, entry.label, label)) return entry;
    }
    return null;
}
