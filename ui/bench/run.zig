//! UI benchmark runner.
//!
//!   zig build bench -- --runs 5 --markdown
//!   zig build bench -Doptimize=ReleaseFast -- --allocated --runs 3
//!   zig build bench -- --only scroll,editor --profile editor --seconds 10
//!
//! Every iteration is recorded: there is no warmup and no discarded sample.
//! The first sample (which carries one-time page faults and allocator growth)
//! is reported separately from the distribution.

const std = @import("std");
const builtin = @import("builtin");
const ui = @import("ui");
const harness = @import("harness.zig");
const baseline = @import("baseline.zig");
const calibration = @import("scenarios/calibration.zig");

const scenarios = [_]harness.Scenario{
    @import("scenarios/startup.zig").scenario,
    @import("scenarios/dom_ops.zig").scenario,
    @import("scenarios/toggle.zig").scenario,
    @import("scenarios/scroll.zig").scenario,
    @import("scenarios/editor.zig").scenario,
    @import("scenarios/wrap.zig").scenario,
    @import("scenarios/flex.zig").scenario,
    @import("scenarios/borders.zig").scenario,
    @import("scenarios/ansi.zig").scenario,
    @import("scenarios/interaction.zig").scenario,
    @import("scenarios/mouse.zig").scenario,
    @import("scenarios/drag_drop.zig").scenario,
    @import("scenarios/scroll_view.zig").scenario,
    @import("scenarios/inputbox.zig").scenario,
    @import("scenarios/image.zig").scenario,
    @import("scenarios/http_cache.zig").scenario,
    @import("scenarios/input.zig").scenario,
    @import("scenarios/composite.zig").scenario,
    @import("scenarios/overlays.zig").scenario,
    @import("scenarios/runtime.zig").scenario,
    calibration.scenario,
};

const Config = struct {
    runs: usize = 5,
    iterations: usize = 20,
    only: ?[]const u8 = null,
    markdown: bool = false,
    json: bool = false,
    allocated: bool = false,
    stress: bool = false,
    profile: ?[]const u8 = null,
    seconds: u64 = 5,
    baseline: ?[]const u8 = null,
    write_baseline: ?[]const u8 = null,
    report: ?[]const u8 = null,
    check: bool = false,
    max_regression_percent: f64 = 50,
    max_alloc_regression_percent: f64 = 5,
    regression_floor_ns: i64 = 10_000,
};

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const arena = init.arena.allocator();
    const gpa = init.gpa;

    var stdout_buffer: [8192]u8 = undefined;
    var stdout_writer = std.Io.File.stdout().writer(io, &stdout_buffer);
    const out = &stdout_writer.interface;

    const args = try init.minimal.args.toSlice(arena);
    const config = parseArgs(arena, args) catch |err| {
        try printUsage(out);
        std.debug.print("argument error: {s}\n", .{@errorName(err)});
        return;
    };
    if (config.profile) |name| {
        try runProfile(io, arena, gpa, out, config, name);
        return;
    }

    var selected = std.ArrayList(*const harness.Scenario).empty;
    defer selected.deinit(arena);
    for (&scenarios) |*scenario| {
        if (config.only) |only| {
            if (!containsCsv(only, scenario.name)) continue;
        }
        try selected.append(arena, scenario);
    }
    if (selected.items.len == 0) {
        try out.print("no scenarios selected\n", .{});
        return;
    }

    var parsed_baseline: ?baseline.Parsed = null;
    defer if (parsed_baseline) |*parsed| parsed.deinit(gpa);
    var baseline_map = std.StringHashMapUnmanaged(baseline.Entry){};
    defer baseline_map.deinit(arena);
    if (config.baseline) |path| {
        const data: ?[]const u8 = std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(8 << 20)) catch |err| blk: {
            if (config.check) {
                std.debug.print("benchmark baseline missing ({s}): {s}\n", .{ path, @errorName(err) });
                return error.BaselineMissing;
            }
            std.debug.print("baseline not read ({s}): {s}\n", .{ path, @errorName(err) });
            break :blk null;
        };
        if (data) |text| {
            if (baseline.parse(gpa, text)) |parsed| {
                parsed_baseline = parsed;
                for (parsed.entries.items) |entry| try baseline_map.put(arena, entry.label, entry);
            } else |err| {
                if (config.check) {
                    std.debug.print("benchmark baseline invalid ({s}): {s}\n", .{ path, @errorName(err) });
                    return error.InvalidBaseline;
                }
                std.debug.print("baseline ignored ({s}): {s}\n", .{ path, @errorName(err) });
            }
        }
    }
    if (config.check) {
        const parsed = if (parsed_baseline) |*value| value else return error.BaselineMissing;
        try validateCheckBaseline(parsed, config);
    }

    const all_entries = try arena.alloc(std.ArrayList(harness.Aggregator.Entry), selected.items.len);
    const all_aggregators = try arena.alloc(harness.Aggregator, selected.items.len);
    var aggregate_count: usize = 0;
    defer {
        for (all_aggregators[0..aggregate_count]) |*aggregator| aggregator.deinit();
    }

    const start_ns = harness.nowNs(io);
    for (selected.items, 0..) |scenario, scenario_index| {
        var aggregator = harness.Aggregator.init(arena, scenario.name);
        var run_index: usize = 0;
        while (run_index < config.runs) : (run_index += 1) {
            const work_allocator = std.heap.page_allocator;
            var counting = harness.CountingAllocator{ .child = work_allocator };
            const scenario_allocator = if (config.allocated) counting.allocator() else work_allocator;
            var context = harness.Context{
                .allocator = scenario_allocator,
                .harness_allocator = gpa,
                .io = io,
                .iterations = config.iterations,
                .stress = config.stress,
                .allocated = config.allocated,
                .counting = if (config.allocated) &counting else null,
            };
            defer context.deinit();
            try scenario.run(&context);
            try aggregator.addRun(context.measurements.items);
        }
        all_aggregators[scenario_index] = aggregator;
        all_entries[scenario_index] = aggregator.entries;
        aggregate_count += 1;
    }

    const elapsed_ns = harness.nowNs(io) - start_ns;

    if (config.write_baseline) |path| {
        try writeBaseline(io, arena, path, all_entries[0..selected.items.len], config);
    }

    var check_report: ?baseline.Report = null;
    defer if (check_report) |*report| report.deinit(gpa);
    if (config.check) {
        var readings = std.ArrayList(baseline.Reading).empty;
        defer readings.deinit(gpa);
        for (all_entries[0..selected.items.len]) |scenario_entries| {
            for (scenario_entries.items) |*entry| {
                const stats = try harness.Stats.fromSamples(gpa, entry.samples.items);
                const byte_stats = try harness.Stats.fromSamples(gpa, entry.byte_samples.items);
                try readings.append(gpa, .{
                    .label = entry.label,
                    .median_ns = stats.p50,
                    .alloc_bytes = byte_stats.p50,
                });
            }
        }
        const scale = try calibrationScale(readings.items, parsed_baseline.?.entries.items);
        check_report = try baseline.compare(
            gpa,
            parsed_baseline.?.entries.items,
            readings.items,
            checkLimits(config, scale),
        );
    }

    if (config.json) {
        for (selected.items, 0..) |scenario, index| {
            for (all_entries[index].items) |*entry| {
                const stats = try all_aggregators[index].stats(entry, gpa);
                const byte_stats = try harness.Stats.fromSamples(gpa, entry.byte_samples.items);
                try printJson(out, scenario.name, entry, stats, byte_stats);
            }
        }
    } else if (config.markdown) {
        try printMarkdown(io, out, selected.items, all_entries[0..selected.items.len], &baseline_map, gpa);
    } else {
        try printText(io, out, selected.items, all_entries[0..selected.items.len], &baseline_map, gpa);
    }
    if (config.report) |path| {
        try writeReport(
            io,
            gpa,
            path,
            selected.items,
            all_entries[0..selected.items.len],
            &baseline_map,
            config,
            elapsed_ns,
            if (check_report) |*report| report else null,
        );
    }
    try out.print("\n[{d} scenario(s), {d} run(s), {d} iteration(s)/run, {d:.1} ms total]\n", .{
        selected.items.len,
        config.runs,
        config.iterations,
        @as(f64, @floatFromInt(elapsed_ns)) / 1_000_000.0,
    });
    if (check_report) |*report| {
        for (report.violations.items) |violation| printViolation(violation);
        if (!report.passed()) {
            std.debug.print("benchmark check: FAIL ({d} label(s) compared, {d} violation(s), calibration {d:.2}x); baseline {s}\n", .{
                report.compared,
                report.violations.items.len,
                report.timing_scale,
                config.baseline.?,
            });
            try out.flush();
            return error.BenchmarkRegression;
        }
        std.debug.print("benchmark check: PASS ({d} label(s) compared, {d} new, calibration {d:.2}x)\n", .{
            report.compared,
            report.new_labels.items.len,
            report.timing_scale,
        });
    }
    try out.flush();
}

/// Writes a self-contained markdown report for CI. A gated run records the
/// committed baseline and thresholds together with the PASS/FAIL result;
/// a diagnostic run (the `UI stress + report` job) keeps saying that timing
/// noise is not a gate.
fn writeReport(
    io: std.Io,
    allocator: std.mem.Allocator,
    path: []const u8,
    selected: []const *const harness.Scenario,
    entries: []const std.ArrayList(harness.Aggregator.Entry),
    baseline_map: *const std.StringHashMapUnmanaged(baseline.Entry),
    config: Config,
    elapsed_ns: i64,
    check_report: ?*const baseline.Report,
) !void {
    var body: std.Io.Writer.Allocating = .init(allocator);
    defer body.deinit();
    try body.writer.print(
        "# UI benchmark report\n\n" ++
            "- build: `{s}`\n" ++
            "- host: `{s}-{s}`\n" ++
            "- scenarios: {d}\n" ++
            "- runs: {d}, iterations/run: {d}\n" ++
            "- allocation mode: {s}\n" ++
            "- baseline: {s}\n" ++
            "- elapsed: {d:.1} ms\n",
        .{
            @tagName(builtin.mode),
            @tagName(builtin.os.tag),
            @tagName(builtin.cpu.arch),
            selected.len,
            config.runs,
            config.iterations,
            if (config.allocated) "yes (bytes requested per step)" else "no",
            if (config.baseline) |value| value else "none",
            @as(f64, @floatFromInt(elapsed_ns)) / 1_000_000.0,
        },
    );
    if (check_report) |report| {
        const limits = checkLimits(config, report.timing_scale);
        try body.writer.print(
            "- check: **{s}** (timing +{d:.1}% after calibration, allocation +{d:.1}%, timing floor {d} µs)\n" ++
                "- calibration: {d:.2}x (current / recorded); recorded timings are multiplied by this factor\n" ++
                "- compared labels: {d}, new labels: {d}, violations: {d}\n\n" ++
                "Every iteration is reported; there is no JIT warmup or discarded sample. " ++
                "The first column is the first iteration, which carries one-time page faults and allocator growth. " ++
                "A regression check compares the medians with the committed baseline; only deltas above the stated limits fail the run.\n\n",
            .{
                if (report.passed()) "PASS" else "FAIL",
                limits.max_timing_percent,
                limits.max_alloc_percent,
                @divTrunc(limits.timing_floor_ns, 1000),
                report.timing_scale,
                report.compared,
                report.new_labels.items.len,
                report.violations.items.len,
            },
        );
    } else {
        try body.writer.writeAll(
            "Every iteration is reported; there is no JIT warmup or discarded sample. " ++
                "The first column is the first iteration, which carries one-time page faults and allocator growth. " ++
                "Timings are diagnostics; CI runner noise is not a pass/fail gate.\n\n",
        );
    }
    try printMarkdown(io, &body.writer, selected, entries, baseline_map, allocator);
    if (check_report) |report| {
        try body.writer.writeAll("\n## Regression check\n\n");
        if (report.violations.items.len == 0) {
            try body.writer.writeAll("No measurement exceeded the committed baseline limits.\n");
        } else {
            try body.writer.writeAll("| Label | Metric | Baseline | Current | Delta | Limit |\n");
            try body.writer.writeAll("| --- | --- | ---: | ---: | ---: | ---: |\n");
            for (report.violations.items) |violation| {
                if (violation.kind == .missing) {
                    try body.writer.print("| {s} | missing | {d} | — | — | — |\n", .{ violation.label, violation.baseline });
                } else {
                    try body.writer.print(
                        "| {s} | {s} | {d} | {d} | {s}{d:.1}% | +{d:.1}% |\n",
                        .{
                            violation.label,
                            @tagName(violation.kind),
                            violation.baseline,
                            violation.current,
                            if (violation.delta <= 0) @as([]const u8, "") else @as([]const u8, "+"),
                            percentDelta(violation.baseline, violation.current),
                            violation.limit_percent,
                        },
                    );
                }
            }
        }
        if (report.new_labels.items.len > 0) {
            try body.writer.writeAll("\nNew measurements (not gated until the baseline is refreshed): ");
            for (report.new_labels.items, 0..) |label, index| {
                if (index > 0) try body.writer.writeAll(", ");
                try body.writer.print("`{s}`", .{label});
            }
            try body.writer.writeAll("\n");
        }
    }
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = body.written() });
}

fn parseArgs(allocator: std.mem.Allocator, args: []const [:0]const u8) !Config {
    var config = Config{};
    var index: usize = 1;
    while (index < args.len) : (index += 1) {
        const arg = args[index];
        if (std.mem.eql(u8, arg, "--runs")) {
            index += 1;
            config.runs = try parseUsize(args, index);
        } else if (std.mem.eql(u8, arg, "--iterations")) {
            index += 1;
            config.iterations = try parseUsize(args, index);
        } else if (std.mem.eql(u8, arg, "--only")) {
            index += 1;
            config.only = try nextArg(allocator, args, index);
        } else if (std.mem.eql(u8, arg, "--markdown")) {
            config.markdown = true;
        } else if (std.mem.eql(u8, arg, "--json")) {
            config.json = true;
        } else if (std.mem.eql(u8, arg, "--allocated")) {
            config.allocated = true;
        } else if (std.mem.eql(u8, arg, "--stress")) {
            config.stress = true;
        } else if (std.mem.eql(u8, arg, "--profile")) {
            index += 1;
            config.profile = try nextArg(allocator, args, index);
        } else if (std.mem.eql(u8, arg, "--seconds")) {
            index += 1;
            config.seconds = try parseUsize(args, index);
        } else if (std.mem.eql(u8, arg, "--baseline")) {
            index += 1;
            config.baseline = try nextArg(allocator, args, index);
        } else if (std.mem.eql(u8, arg, "--write-baseline")) {
            index += 1;
            config.write_baseline = try nextArg(allocator, args, index);
        } else if (std.mem.eql(u8, arg, "--report")) {
            index += 1;
            config.report = try nextArg(allocator, args, index);
        } else if (std.mem.eql(u8, arg, "--check")) {
            config.check = true;
        } else if (std.mem.eql(u8, arg, "--max-regression")) {
            index += 1;
            config.max_regression_percent = try parsePercent(args, index);
        } else if (std.mem.eql(u8, arg, "--max-alloc-regression")) {
            index += 1;
            config.max_alloc_regression_percent = try parsePercent(args, index);
        } else if (std.mem.eql(u8, arg, "--regression-floor-us")) {
            index += 1;
            const microseconds = try parseUsize(args, index);
            config.regression_floor_ns = std.math.cast(i64, microseconds *| 1000) orelse
                return error.InvalidNumber;
        } else if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            return error.Help;
        } else {
            return error.UnknownArgument;
        }
    }
    if (config.runs == 0 or config.iterations == 0) return error.InvalidCount;
    if (config.check) {
        if (config.baseline == null) return error.CheckRequiresBaseline;
        if (config.write_baseline != null) return error.CheckWritesBaseline;
        if (config.profile != null) return error.CheckProfiles;
    }
    return config;
}

fn parseUsize(args: []const [:0]const u8, index: usize) !usize {
    if (index >= args.len) return error.MissingValue;
    return std.fmt.parseUnsigned(usize, args[index], 10) catch error.InvalidNumber;
}

fn parsePercent(args: []const [:0]const u8, index: usize) !f64 {
    if (index >= args.len) return error.MissingValue;
    const value = std.fmt.parseFloat(f64, args[index]) catch return error.InvalidNumber;
    if (!std.math.isFinite(value) or value < 0) return error.InvalidNumber;
    return value;
}

fn nextArg(allocator: std.mem.Allocator, args: []const [:0]const u8, index: usize) ![]const u8 {
    if (index >= args.len) return error.MissingValue;
    return allocator.dupe(u8, args[index]);
}

fn containsCsv(haystack: []const u8, needle: []const u8) bool {
    var iterator = std.mem.tokenizeScalar(u8, haystack, ',');
    while (iterator.next()) |item| {
        if (std.mem.eql(u8, item, needle)) return true;
    }
    return false;
}

fn runProfile(
    io: std.Io,
    allocator: std.mem.Allocator,
    gpa: std.mem.Allocator,
    out: *std.Io.Writer,
    config: Config,
    name: []const u8,
) !void {
    var chosen: ?*const harness.Scenario = null;
    for (&scenarios) |*scenario| {
        if (std.mem.eql(u8, scenario.name, name)) chosen = scenario;
    }
    const scenario = chosen orelse {
        try out.print("unknown profile scenario: {s}\n", .{name});
        try out.flush();
        return error.UnknownScenario;
    };
    const deadline = harness.nowNs(io) + @as(i64, @intCast(config.seconds)) * std.time.ns_per_s;
    try out.print("[profile] scenario={s} seconds={d} pid={d}\n", .{
        scenario.name,
        config.seconds,
        processId(),
    });
    try out.flush();

    var runs: usize = 0;
    while (harness.nowNs(io) < deadline) {
        var counting = harness.CountingAllocator{ .child = std.heap.page_allocator };
        const scenario_allocator = if (config.allocated) counting.allocator() else std.heap.page_allocator;
        var context = harness.Context{
            .allocator = scenario_allocator,
            .harness_allocator = gpa,
            .io = io,
            // Reuse one scenario setup for as many steps as requested; a
            // profiler must sample the timed operation, not repeated fixture
            // construction.
            .iterations = config.iterations,
            .stress = config.stress,
            .allocated = config.allocated,
            .counting = if (config.allocated) &counting else null,
        };
        defer context.deinit();
        try scenario.run(&context);
        runs += 1;
    }
    try out.print("[profile] completed {d} scenario runs\n", .{runs});
    try out.flush();
    _ = allocator;
}

fn processId() u32 {
    return switch (builtin.os.tag) {
        .linux => @intCast(std.os.linux.getpid()),
        .macos, .freebsd, .netbsd, .openbsd, .dragonfly => @intCast(std.c.getpid()),
        else => 0,
    };
}

/// Rejects a baseline whose recording environment cannot be compared with this
/// run. A different host, build mode or allocation mode would compare unrelated
/// units; Zig version and sample-count differences only make the numbers
/// noisier and are reported as warnings.
fn validateCheckBaseline(parsed: *const baseline.Parsed, config: Config) !void {
    const meta = parsed.meta orelse {
        std.debug.print("benchmark baseline has no metadata header; regenerate it with scripts/bench-baseline.sh\n", .{});
        return error.InvalidBaseline;
    };
    if (parsed.entries.items.len == 0) {
        std.debug.print("benchmark baseline has no measurements\n", .{});
        return error.EmptyBaseline;
    }
    if (baseline.findEntry(parsed.entries.items, calibration.measurement_label) == null) {
        std.debug.print("benchmark baseline has no calibration measurement; regenerate it with scripts/bench-baseline.sh\n", .{});
        return error.CalibrationMissing;
    }
    if (!meta.allocated) {
        std.debug.print("benchmark baseline was recorded without --allocated; regenerate it with scripts/bench-baseline.sh\n", .{});
        return error.BaselineNotAllocated;
    }
    if (!config.allocated) {
        std.debug.print("benchmark check requires --allocated so allocation bytes can be compared\n", .{});
        return error.CheckRequiresAllocated;
    }
    if (!std.mem.eql(u8, meta.mode, @tagName(builtin.mode))) {
        std.debug.print("benchmark baseline was recorded in {s}; this run is {s}\n", .{
            meta.mode,
            @tagName(builtin.mode),
        });
        return error.BaselineModeMismatch;
    }
    var host_buffer: [64]u8 = undefined;
    const host = currentHost(&host_buffer);
    if (meta.host.len > 0 and !std.mem.eql(u8, meta.host, host)) {
        std.debug.print("benchmark baseline host is {s}; this host is {s}. The committed baseline is recorded on the CI runner; record a local baseline with scripts/bench-baseline.sh to compare on this machine\n", .{
            meta.host,
            host,
        });
        return error.BaselineHostMismatch;
    }
    if (meta.zig.len > 0 and !std.mem.eql(u8, meta.zig, builtin.zig_version_string)) {
        std.debug.print("benchmark baseline used Zig {s}; this run uses {s}\n", .{
            meta.zig,
            builtin.zig_version_string,
        });
    }
    if (meta.runs != config.runs or meta.iterations != config.iterations) {
        std.debug.print("benchmark baseline used {d} run(s) x {d} iteration(s); this run uses {d} x {d}\n", .{
            meta.runs,
            meta.iterations,
            config.runs,
            config.iterations,
        });
    }
}

fn checkLimits(config: Config, timing_scale: f64) baseline.Limits {
    return .{
        .max_timing_percent = config.max_regression_percent,
        .max_alloc_percent = config.max_alloc_regression_percent,
        .timing_floor_ns = config.regression_floor_ns,
        .timing_scale = timing_scale,
    };
}

/// Measures how much slower or faster this runner is than the recording
/// machine with the calibration scenario. The ratio multiplies every recorded
/// timing baseline; allocation counts are independent of it.
fn calibrationScale(readings: []const baseline.Reading, entries: []const baseline.Entry) !f64 {
    const current = findReading(readings, calibration.measurement_label) orelse {
        std.debug.print("benchmark check requires the calibration scenario; run the complete benchmark suite\n", .{});
        return error.CalibrationMissing;
    };
    const recorded = baseline.findEntry(entries, calibration.measurement_label) orelse {
        std.debug.print("benchmark baseline has no calibration measurement; regenerate it with scripts/bench-baseline.sh\n", .{});
        return error.CalibrationMissing;
    };
    if (current.median_ns <= 0 or recorded.median_ns <= 0) return 1.0;
    return @as(f64, @floatFromInt(current.median_ns)) / @as(f64, @floatFromInt(recorded.median_ns));
}

fn findReading(readings: []const baseline.Reading, label: []const u8) ?baseline.Reading {
    for (readings) |reading| {
        if (std.mem.eql(u8, reading.label, label)) return reading;
    }
    return null;
}

fn currentHost(buffer: []u8) []const u8 {
    return std.fmt.bufPrint(buffer, "{s}-{s}", .{
        @tagName(builtin.os.tag),
        @tagName(builtin.cpu.arch),
    }) catch "unknown";
}

fn percentDelta(baseline_value: i64, current: i64) f64 {
    const denominator: f64 = @floatFromInt(@max(baseline_value, 1));
    return @as(f64, @floatFromInt(current - baseline_value)) * 100.0 / denominator;
}

fn printViolation(violation: baseline.Violation) void {
    switch (violation.kind) {
        .timing => std.debug.print("benchmark regression: {s}: median {d}ns -> {d}ns (+{d:.1}%, limit +{d:.1}%)\n", .{
            violation.label,
            violation.baseline,
            violation.current,
            percentDelta(violation.baseline, violation.current),
            violation.limit_percent,
        }),
        .allocation => std.debug.print("benchmark regression: {s}: allocated {d}B -> {d}B (+{d:.1}%, limit +{d:.1}%)\n", .{
            violation.label,
            violation.baseline,
            violation.current,
            percentDelta(violation.baseline, violation.current),
            violation.limit_percent,
        }),
        .missing => std.debug.print("benchmark regression: {s}: baseline measurement missing from this run\n", .{
            violation.label,
        }),
    }
}

fn writeBaseline(
    io: std.Io,
    allocator: std.mem.Allocator,
    path: []const u8,
    entries: []const std.ArrayList(harness.Aggregator.Entry),
    config: Config,
) !void {
    var flat = std.ArrayList(baseline.Entry).empty;
    defer flat.deinit(allocator);
    for (entries) |scenario_entries| {
        for (scenario_entries.items) |*entry| {
            const stats = try harness.Stats.fromSamples(allocator, entry.samples.items);
            const bytes = try harness.Stats.fromSamples(allocator, entry.byte_samples.items);
            try flat.append(allocator, .{
                .label = entry.label,
                .first_ns = entry.first_ns,
                .median_ns = stats.p50,
                .alloc_bytes = bytes.p50,
            });
        }
    }

    var host_buffer: [64]u8 = undefined;
    const meta = baseline.Meta{
        .mode = @tagName(builtin.mode),
        .host = currentHost(&host_buffer),
        .zig = builtin.zig_version_string,
        .runs = config.runs,
        .iterations = config.iterations,
        .allocated = config.allocated,
    };
    var body: std.Io.Writer.Allocating = .init(allocator);
    defer body.deinit();
    try baseline.write(&body.writer, meta, flat.items);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = body.written() });
}

fn printJson(
    out: *std.Io.Writer,
    scenario: []const u8,
    entry: *const harness.Aggregator.Entry,
    stats: harness.Stats,
    byte_stats: harness.Stats,
) !void {
    try out.print(
        "{{\"scenario\":\"{s}\",\"label\":\"{s}\",\"first_ns\":{d},\"min_ns\":{d},\"p50_ns\":{d},\"p90_ns\":{d},\"p99_ns\":{d},\"max_ns\":{d},\"alloc_bytes\":{d}}}\n",
        .{ scenario, entry.label, stats.first, stats.min, stats.p50, stats.p90, stats.p99, stats.max, byte_stats.p50 },
    );
}

fn printText(
    io: std.Io,
    out: *std.Io.Writer,
    selected: []const *const harness.Scenario,
    entries: []const std.ArrayList(harness.Aggregator.Entry),
    baseline_map: *const std.StringHashMapUnmanaged(baseline.Entry),
    allocator: std.mem.Allocator,
) !void {
    _ = io;
    for (selected, 0..) |scenario, index| {
        try out.print("\n{s} — {s}\n", .{ scenario.name, scenario.description });
        for (entries[index].items) |*entry| {
            const stats = try harness.Stats.fromSamples(allocator, entry.samples.items);
            const bytes = try harness.Stats.fromSamples(allocator, entry.byte_samples.items);
            const delta = if (baseline_map.get(entry.label)) |base|
                @as(f64, @floatFromInt(stats.p50 - base.median_ns)) * 100.0 /
                    @as(f64, @floatFromInt(@max(base.median_ns, 1)))
            else
                null;
            try out.print(
                "  {s}  first={d}ns p50={d}ns p90={d}ns p99={d}ns alloc={d}B",
                .{ entry.label, stats.first, stats.p50, stats.p90, stats.p99, bytes.p50 },
            );
            if (delta) |value| try out.print("  {s}{d:.1}%", .{
                if (value <= 0) @as([]const u8, "") else @as([]const u8, "+"),
                value,
            });
            try out.print("\n", .{});
        }
    }
}

fn printMarkdown(
    io: std.Io,
    out: *std.Io.Writer,
    selected: []const *const harness.Scenario,
    entries: []const std.ArrayList(harness.Aggregator.Entry),
    baseline_map: *const std.StringHashMapUnmanaged(baseline.Entry),
    allocator: std.mem.Allocator,
) !void {
    _ = io;
    try out.print("| Scenario | Measurement | first | p50 | p90 | p99 | alloc/step | delta |\n", .{});
    try out.print("| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |\n", .{});
    for (selected, 0..) |scenario, index| {
        for (entries[index].items) |*entry| {
            const stats = try harness.Stats.fromSamples(allocator, entry.samples.items);
            const bytes = try harness.Stats.fromSamples(allocator, entry.byte_samples.items);
            if (baseline_map.get(entry.label)) |base| {
                const delta = @as(f64, @floatFromInt(stats.p50 - base.median_ns)) * 100.0 /
                    @as(f64, @floatFromInt(@max(base.median_ns, 1)));
                try out.print(
                    "| {s} | {s} | {d} | {d} | {d} | {d} | {d} | {s}{d:.1}% |\n",
                    .{
                        scenario.name,
                        entry.label,
                        stats.first,
                        stats.p50,
                        stats.p90,
                        stats.p99,
                        bytes.p50,
                        if (delta <= 0) @as([]const u8, "") else @as([]const u8, "+"),
                        delta,
                    },
                );
            } else {
                try out.print(
                    "| {s} | {s} | {d} | {d} | {d} | {d} | {d} | — |\n",
                    .{ scenario.name, entry.label, stats.first, stats.p50, stats.p90, stats.p99, bytes.p50 },
                );
            }
        }
    }
}

fn printUsage(out: *std.Io.Writer) !void {
    try out.writeAll(
        \\usage: ui-bench [options]
        \\  --runs N              repeat each scenario N times (default 5)
        \\  --iterations N        steps per run (default 20)
        \\  --only a,b            run only the named scenarios
        \\  --markdown            print a markdown table
        \\  --json                print one JSON object per measurement
        \\  --allocated           count requested bytes per step
        \\  --stress              run the heavy variant (longer/hotter scenes)
        \\  --baseline FILE       compare medians with a previous JSONL baseline
        \\  --write-baseline FILE write the current medians as JSONL
        \\  --check               fail when a measurement regresses beyond the limits
        \\  --max-regression PCT  allowed median increase over the baseline (default 50)
        \\  --max-alloc-regression PCT
        \\                        allowed requested-byte increase (default 5)
        \\  --regression-floor-us US
        \\                        ignore timing deltas below this absolute floor (default 10)
        \\  --report FILE         write a markdown CI report
        \\  --profile NAME        keep a scenario running for sampling
        \\  --seconds N           profile duration (default 5)
        \\
    );
}
