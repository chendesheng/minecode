//! Execute a validated script, with one fixture spanning every launch.
const std = @import("std");
const dsl = @import("dsl.zig");
const smoke = @import("smoke.zig");
const fixture = @import("fixture.zig");
const screen = @import("screen.zig");
const Session = @import("session.zig");
const Str = dsl.Str;
const eq = dsl.eq;
const Step = dsl.Step;
const Io = std.Io;
const mem = std.mem;
const Allocator = mem.Allocator;
const join = std.fs.path.join;
const cwd = Io.Dir.cwd;
const now = fixture.now;
const sh_timeout_s: f64 = 30;
const package_timeout_s: f64 = 60;
const implicit_quit_timeout_ms: i64 = 10_000;
const Watch = opaque {};
extern fn e2e_watch_start(root: [*:0]const u8, log: [*:0]const u8) ?*Watch;
extern fn e2e_watch_drain(w: *Watch) c_int;
extern fn e2e_watch_stop(w: *Watch) void;
const Runner = @This();
f: *fixture.Fixture,
app: ?*Session = null,
watch: ?*Watch = null,
watch_log: Str = "",
launches: usize = 0,
track: bool = false,
script_path: Str,
at: *dsl.Location,
case_deadline: i64,

pub fn run(a: Allocator, io: Io, env: *const std.process.Environ.Map, root: Str, launcher: Str, artifacts: Str, script_path: Str, smoke_name: Str, dependencies: ?Str, native_only: bool, timeout_ms: u32, steps: []const Step, at: *dsl.Location) !void {
    const case_deadline = now(io) + @as(i64, timeout_ms);
    var f = try fixture.Fixture.init(a, io, env, root, launcher, artifacts);
    if (native_only) try f.excludeJavascriptRuntimesFromLauncherPath();
    try smoke.setup(&f, smoke_name, dependencies);
    var site: smoke.Site = undefined;
    const browser = eq(smoke_name, "simple-browser");
    if (browser) try site.start(&f, steps);
    defer if (browser) site.stop(io);
    var r = Runner{ .f = &f, .at = at, .case_deadline = case_deadline, .script_path = script_path };
    defer if (r.app) |app| app.deinit();
    defer r.stopWatch() catch |err| std.debug.print("Error closing fswatch: {s}\n", .{@errorName(err)});
    errdefer if (r.app) |app| app.dump() catch |err| std.debug.print("Error writing terminal dump: {s}\n", .{@errorName(err)});
    for (steps) |s| {
        if (s.cmd == .process or s.cmd == .children) r.track = true;
        if (s.cmd == .@"install-extension" and dsl.starts(s.args[0], "devsense.composer-php-vscode")) {
            if (env.get("MINECODE_GALLERY_COMPOSER_PHAR")) |p| try f.env.put("MINECODE_GALLERY_COMPOSER_PHAR", try cwd().realPathFileAlloc(io, p, a));
        }
    }
    var i: usize = 0;
    while (i < steps.len) {
        const s = steps[i];
        at.* = .{ .line = s.line, .source = s.source };
        if (now(io) >= r.case_deadline) return error.CaseTimeout;
        const end = if (s.cmd == .@"expect-all") s.group_end else i + 1;
        try r.execute(s, steps[i + 1 .. end]);
        i = end;
    }
    if (r.app) |app| {
        if (app.active) {
            at.source = "implicit Alt+Q";
            if (now(io) >= r.case_deadline) return error.CaseTimeout;
            if (!try app.pump()) try app.send("\x1bq");
            const deadline = @min(now(io) + implicit_quit_timeout_ms, r.case_deadline);
            app.stop(false, deadline) catch |err| {
                if (isTimeoutError(err) and now(io) >= r.case_deadline) return error.CaseTimeout;
                return err;
            };
        }
    }
}
fn stopWatch(r: *Runner) !void {
    const w = r.watch orelse return;
    r.watch = null;
    const drained = e2e_watch_drain(w);
    e2e_watch_stop(w);
    const f = r.f;
    const file = try f.file(f.a, try join(f.a, &.{ "logs", r.watch_log }));
    try cwd().copyFile(file, .cwd(), try join(f.a, &.{ f.artifacts, "logs", r.watch_log }), f.io, .{ .make_path = true });
    if (drained == 0) return error.WatcherFailed;
}
fn isTimeoutError(err: anyerror) bool {
    return switch (err) {
        error.AssertionTimeout, error.ProcessTimeout, error.RepaintTimeout, error.ExitTimeout, error.JobStateTimeout, error.CommandTimeout, error.Timeout, error.ShellStartupFailed, error.ShellJobMissing => true,
        else => false,
    };
}
fn remainingSeconds(r: *Runner) f64 {
    const remaining_ms = r.case_deadline - now(r.f.io);
    return if (remaining_ms <= 0) 0 else @as(f64, @floatFromInt(remaining_ms)) / 1000;
}
fn execute(r: *Runner, s: Step, children: []const Step) !void {
    if (now(r.f.io) >= r.case_deadline) return error.CaseTimeout;
    return r.executeStep(s, children) catch |err| {
        if (isTimeoutError(err) and now(r.f.io) >= r.case_deadline) return error.CaseTimeout;
        return err;
    };
}
fn executeStep(r: *Runner, s: Step, children: []const Step) !void {
    const f = r.f;
    const a = f.a;
    const io = f.io;
    const v = s.args;
    const step_deadline = now(io) + @as(i64, @intFromFloat(1000 * (s.timeout orelse @as(f64, switch (s.cmd) {
        .@"extension-host" => 45,
        .children, .app => 15,
        .process => if (!s.running() and r.app.?.active) @as(f64, 1) else 20,
        else => 20,
    }))));
    const deadline = @min(step_deadline, r.case_deadline);
    switch (s.cmd) {
        .launch => {
            if (r.app) |app| {
                app.deinit();
                r.app = null;
            }
            r.launches += 1;
            r.app = try Session.launch(f, s, r.launches, r.track, r.case_deadline);
        },
        .file => try fixture.write(io, try f.file(a, v[0]), v[1]),
        .settings => try f.settings(v[0]),
        .sh => {
            const timeout = @min(sh_timeout_s, remainingSeconds(r));
            if (timeout <= 0) return error.CaseTimeout;
            _ = try f.command(a, &.{ f.shell, "-c", v[0] }, timeout);
        },
        .@"package-fixture" => {
            const timeout = @min(package_timeout_s, remainingSeconds(r));
            if (timeout <= 0) return error.CaseTimeout;
            try f.package(v[0], try f.file(a, try std.fmt.allocPrint(a, "fixtures/{s}.vsix", .{v[0]})), timeout);
        },
        .@"install-extension" => {
            const remaining = remainingSeconds(r);
            if (remaining <= 0) return error.CaseTimeout;
            try f.install(s, remaining);
        },
        .fswatch => {
            const root = try checkedRoot(f, v[0]);
            const log = try f.file(a, try join(a, &.{ "logs", v[1] }));
            if (dsl.starts(log, root) and (log.len == root.len or std.fs.path.isSep(log[root.len]))) return error.LogInsideWatchedDirectory;
            try cwd().createDirPath(io, std.fs.path.dirname(log).?);
            r.watch_log = v[1];
            r.watch = e2e_watch_start(root.ptr, (try mem.concatWithSentinel(a, u8, &.{log}, 0)).ptr) orelse return error.WatchFailed;
        },
        .end => try r.stopWatch(),
        .type => try r.app.?.send(try mem.concat(a, u8, v)),
        .resize => {
            const app = r.app.?;
            app.drainFrames();
            const start = app.transcript.items.len;
            try app.terminal.emulator.resize(s.cols, s.rows);
            try app.process.resize(s.cols, s.rows);
            while (now(io) < deadline) {
                if (try app.pump()) return error.UnexpectedExit;
                if (mem.find(u8, app.transcript.items[start..], "\x1b[?2026l") != null or (@import("builtin").os.tag == .windows and app.transcript.items.len > start)) return;
            }
            return error.RepaintTimeout;
        },
        .crash => try r.app.?.stop(true, deadline),
        .app => if (eq(v[0], "stopped")) try r.app.?.stop(false, deadline) else try r.app.?.state(v[0], deadline),
        .process, .children => {
            const app = r.app.?;
            const observe_absence = app.active and !s.running();
            while (now(io) < deadline) {
                if (app.active and try app.pump()) return error.UnexpectedExit;
                try app.tree.observe(io, app.active);
                const alive = app.tree.running(if (s.cmd == .process) v[0] else null);
                if (observe_absence) {
                    if (alive) return error.UnexpectedProcess;
                } else if (alive == if (s.cmd == .process) s.running() else s.negated) return;
                try Io.sleep(io, .fromMilliseconds(40), .awake);
            }
            if (!observe_absence) return error.ProcessTimeout;
        },
        else => try r.wait(s, children, deadline),
    }
}
fn checkedRoot(f: *fixture.Fixture, name: Str) ![:0]const u8 {
    return cwd().realPathFileAlloc(f.io, try fixture.checked(f.a, f.io, f.root, name), f.a);
}
const FileOperand = struct { path: Str, fixture: bool };

fn resolveFileOperand(a: Allocator, f: *fixture.Fixture, script_path: Str, reference: Str) !FileOperand {
    if (reference.len == 0 or reference[0] == '/' or reference[0] == '\\' or mem.findScalar(u8, reference, ':') != null or mem.findScalar(u8, reference, 0) != null) return error.InvalidFileReference;
    if (dsl.pathName(reference)) |_| {
        if (f.file(a, reference)) |path| return .{ .path = path, .fixture = true } else |_| {}
    } else |_| {}
    const dir = std.fs.path.dirname(script_path) orelse ".";
    return .{ .path = try join(a, &.{ dir, reference }), .fixture = false };
}

fn loadStaticOperand(a: Allocator, f: *fixture.Fixture, script_path: Str, operand: dsl.Operand) !Str {
    return switch (operand) {
        .text => |text| text,
        .file => |reference| blk: {
            const resolved = try resolveFileOperand(a, f, script_path, reference);
            break :blk (try fixture.read(a, f.io, resolved.path)) orelse return error.MissingOperandFile;
        },
        else => error.InvalidComparison,
    };
}

const SnapshotKind = enum { highlights, screen };
const SnapshotGoal = struct { kind: SnapshotKind, locator: dsl.Locator, snapshot: dsl.Operand };

fn snapshotGoal(comparison: dsl.Comparison) ?SnapshotGoal {
    if (comparison.left == .highlights) {
        if (comparison.right.len != 1) return null;
        return .{ .kind = .highlights, .locator = comparison.left.highlights, .snapshot = comparison.right[0] };
    }
    if (comparison.left == .snapshot) {
        if (comparison.right.len != 1) return null;
        return .{ .kind = .screen, .locator = comparison.left.snapshot, .snapshot = comparison.right[0] };
    }
    if (comparison.right.len == 1) {
        if (comparison.right[0] == .highlights) return .{ .kind = .highlights, .locator = comparison.right[0].highlights, .snapshot = comparison.left };
        if (comparison.right[0] == .snapshot) return .{ .kind = .screen, .locator = comparison.right[0].snapshot, .snapshot = comparison.left };
    }
    return null;
}

const SnapshotTarget = struct {
    kind: SnapshotKind,
    locator: dsl.Locator,
    expected: Str,
    highlight: ?screen.HighlightSnapshot = null,
};

fn evalOperand(a: Allocator, r: *Runner, frame: ?screen.Screen, operand: dsl.Operand) !?Str {
    const f = r.f;
    return switch (operand) {
        .text => |text| text,
        .file => |reference| blk: {
            const resolved = try resolveFileOperand(a, f, r.script_path, reference);
            break :blk (try fixture.read(a, f.io, resolved.path)) orelse null;
        },
        .clipboard => if (r.app) |app| app.clipboardText() else null,
        .screen => |loc| if (frame) |fr| try fr.selectedText(a, &loc) else null,
        .highlights, .snapshot => error.InvalidComparison,
    };
}

fn fileExists(a: Allocator, r: *Runner, reference: Str) !bool {
    const resolved = try resolveFileOperand(a, r.f, r.script_path, reference);
    const info = cwd().statFile(r.f.io, resolved.path, .{}) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    return info.kind == .file;
}

fn matchesComparison(r: *Runner, a: Allocator, frame: ?screen.Screen, comparison: dsl.Comparison, target: ?*const SnapshotTarget) !bool {
    if (target) |goal| return switch (goal.kind) {
        .highlights => frame.?.matchesHighlightSnapshot(&goal.locator, &goal.highlight.?),
        .screen => try frame.?.matchesScreenSnapshot(a, &goal.locator, goal.expected),
    };
    if (eq(comparison.op, "exists")) {
        return switch (comparison.left) {
            .file => |reference| try fileExists(a, r, reference),
            else => error.InvalidComparison,
        };
    }
    const left = try evalOperand(a, r, frame, comparison.left) orelse return false;
    if (eq(comparison.op, "equals")) {
        const right = try evalOperand(a, r, frame, comparison.right[0]) orelse return false;
        return eq(left, right);
    }
    for (comparison.right) |operand| {
        const right = try evalOperand(a, r, frame, operand) orelse return false;
        if (eq(comparison.op, "matches")) {
            if (!try dsl.matches(right, left)) return false;
        } else if (mem.find(u8, left, right) == null) return false;
    }
    return true;
}

fn wait(r: *Runner, s: Step, children: []const Step, deadline: i64) !void {
    const f = r.f;
    var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer scratch.deinit();
    const a = scratch.allocator();
    var snapshot_arena = std.heap.ArenaAllocator.init(f.a);
    defer snapshot_arena.deinit();
    var snapshot_target: ?SnapshotTarget = null;
    if (s.cmd == .compare) {
        if (snapshotGoal(s.comparison.?)) |goal| {
            const data = try loadStaticOperand(a, f, r.script_path, goal.snapshot);
            const expected = try snapshot_arena.allocator().dupe(u8, data);
            var target = SnapshotTarget{ .kind = goal.kind, .locator = goal.locator, .expected = expected };
            if (goal.kind == .highlights) target.highlight = try screen.parseHighlightSnapshot(snapshot_arena.allocator(), expected);
            snapshot_target = target;
        }
    }
    while (now(f.io) < deadline) {
        _ = scratch.reset(.retain_capacity);
        var frame: ?screen.Screen = null;
        if (r.app) |app| {
            if (app.active) {
                if (try app.pumpFrame()) return error.UnexpectedExit;
                frame = try app.terminal.frame(a);
                if (frame.?.held) continue;
            }
        }
        if (r.watch) |w| if (e2e_watch_drain(w) == 0) return error.WatcherFailed;
        switch (s.cmd) {
            .click, .hover, .scroll, .drag => {
                if (frame.?.search(s, s.loc.text.?).first) |hit| {
                    try r.app.?.send(try screen.mouse(a, s, hit));
                    if (s.cmd == .scroll) try settleScroll(r, deadline);
                    return;
                }
            },
            .@"expect-all" => {
                for (children) |child| {
                    if (try r.matches(a, frame, child, null) == child.negated) {
                        r.at.* = .{ .line = child.line, .source = child.source };
                        break;
                    }
                } else return;
            },
            else => if (try r.matches(a, frame, s, if (snapshot_target) |*value| value else null) != s.negated) return,
        }
        if (frame == null) try Io.sleep(f.io, .fromMilliseconds(30), .awake);
    }
    if (s.cmd == .compare) {
        switch (s.comparison.?.left) {
            .file => |reference| {
                const resolved = resolveFileOperand(a, f, r.script_path, reference) catch null;
                const data = if (resolved) |loc| (try fixture.read(a, f.io, loc.path)) orelse "<missing>" else "<missing>";
                const observed = try std.fmt.allocPrint(a, "{s} = {f}\n", .{ reference, std.zig.fmtString(data[0..@min(512, data.len)]) });
                std.debug.print("{s}", .{observed});
                try fixture.write(f.io, try join(a, &.{ f.artifacts, "observed.txt" }), observed);
            },
            else => {},
        }
        if (snapshotGoal(s.comparison.?)) |goal| if (goal.kind == .screen) {
            if (r.app) |app| if (app.active) {
                const frame = try app.terminal.frame(a);
                const actual = try frame.snapshotAnsi(a, &goal.locator);
                try fixture.write(f.io, try join(a, &.{ f.artifacts, "observed.snapshot" }), actual);
            };
        };
    }
    return error.AssertionTimeout;
}

/// Wheel reports are processed asynchronously. Wait for the last burst to
/// finish and the viewport to stop repainting before the next step locates UI.
fn settleScroll(r: *Runner, deadline: i64) !void {
    const app = r.app orelse return;
    const io = r.f.io;
    var last_length = app.transcript.items.len;
    var quiet_since = now(io);
    while (now(io) < deadline) {
        try Io.sleep(io, .fromMilliseconds(5), .awake);
        if (try app.pump()) return error.UnexpectedExit;
        if (app.transcript.items.len != last_length) {
            last_length = app.transcript.items.len;
            quiet_since = now(io);
        } else if (now(io) - quiet_since >= 500) {
            return;
        }
    }
    return error.AssertionTimeout;
}

fn matches(r: *Runner, a: Allocator, frame: ?screen.Screen, s: Step, target: ?*const SnapshotTarget) !bool {
    const f = r.f;
    const v = s.args;
    // A negative SCM check still needs a visible, expanded target.
    if (s.negated) if (s.loc.test_id) |id| {
        if (dsl.starts(id, "sidepanel.scm")) if (frame) |visible| {
            if (!visible.hasTestId(id)) return true;
        };
    };
    switch (s.cmd) {
        .screen, .cursor => return frame.?.matches(s),
        .compare => return matchesComparison(r, a, frame, s.comparison.?, target),
        .@"extension-host" => {
            const file = try f.file(a, "logs/main.log");
            const data = (try fixture.read(a, f.io, file)) orelse return false;
            return mem.find(u8, data, "startup: extension-host-ready=") != null;
        },
        .process => {
            const app = r.app.?;
            try app.tree.observe(f.io, true);
            return app.tree.running(v[0]) == eq(v[1], "running");
        },
        else => return error.InvalidAssertion,
    }
}
