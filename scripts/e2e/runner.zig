//! Execute a validated E2E AST, with one fixture spanning every launch.
const std = @import("std");
const dsl = @import("dsl.zig");
const eval = @import("dsl/eval.zig");
const smoke = @import("smoke.zig");
const fixture = @import("fixture.zig");
const screen = @import("screen.zig");
const Session = @import("session.zig");
const Str = dsl.Str;
const eq = dsl.eq;
const ast = dsl.ast;
const Io = std.Io;
const mem = std.mem;
const Allocator = mem.Allocator;
const join = std.fs.path.join;
const cwd = Io.Dir.cwd;
const now = fixture.now;
const implicit_quit_timeout_ms: i64 = 10_000;
const Watch = opaque {};
extern fn e2e_watch_start(root: [*:0]const u8, log: [*:0]const u8) ?*Watch;
extern fn e2e_watch_drain(w: *Watch) c_int;
extern fn e2e_watch_stop(w: *Watch) void;

pub const Runner = @This();
f: *fixture.Fixture,
app: ?*Session = null,
watch: ?*Watch = null,
watch_log: Str = "",
launches: usize = 0,
track: bool = false,
script_source: Str,
script_path: Str,
at: *dsl.Location,
case_deadline: i64,

pub fn run(
    a: Allocator,
    io: Io,
    env: *const std.process.Environ.Map,
    root: Str,
    launcher: Str,
    artifacts: Str,
    script_path: Str,
    smoke_name: Str,
    dependencies: ?Str,
    native_only: bool,
    timeout_ms: u32,
    script: ast.Script,
    at: *dsl.Location,
) !void {
    const case_deadline = now(io) + @as(i64, timeout_ms);
    var f = try fixture.Fixture.init(a, io, env, root, launcher, artifacts);
    if (native_only) try f.excludeJavascriptRuntimesFromLauncherPath();
    try smoke.setup(&f, smoke_name, dependencies);
    var site: smoke.Site = undefined;
    const browser = eq(smoke_name, "simple-browser");
    if (browser) try site.start(&f);
    defer if (browser) site.stop(io);

    if (script.needs_composer_phar) {
        if (env.get("MINECODE_GALLERY_COMPOSER_PHAR")) |p| {
            try f.env.put("MINECODE_GALLERY_COMPOSER_PHAR", try cwd().realPathFileAlloc(io, p, a));
        }
    }

    var r = Runner{
        .f = &f,
        .track = script.track_processes,
        .script_source = script.source,
        .script_path = script_path,
        .at = at,
        .case_deadline = case_deadline,
    };
    defer if (r.app) |app| app.deinit();
    defer r.stopWatch() catch |err| std.debug.print("Error closing fswatch: {s}\n", .{@errorName(err)});
    errdefer if (r.app) |app| app.dump() catch |err| std.debug.print("Error writing terminal dump: {s}\n", .{@errorName(err)});

    try r.execStmts(script.stmts);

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

fn setAt(r: *Runner, span: ast.Span) void {
    r.at.* = .{
        .line = span.line,
        .col = span.col,
        .source = ast.lineSlice(r.script_source, span.line),
    };
}

fn execStmts(r: *Runner, stmts: []const ast.Stmt) anyerror!void {
    for (stmts) |stmt| {
        r.setAt(stmt.span());
        if (now(r.f.io) >= r.case_deadline) return error.CaseTimeout;
        r.execStmt(stmt) catch |err| {
            if (isTimeoutError(err) and now(r.f.io) >= r.case_deadline) return error.CaseTimeout;
            return err;
        };
    }
}

fn execStmt(r: *Runner, stmt: ast.Stmt) anyerror!void {
    switch (stmt) {
        .call => |call| {
            var scratch = std.heap.ArenaAllocator.init(r.f.a);
            defer scratch.deinit();
            _ = try eval.evalExpr(r, scratch.allocator(), null, null, .{ .call = call });
        },
        .expect => |exp| try r.execExpect(exp),
        .fswatch => |watch| {
            const a = r.f.a;
            const dir = watch.dir.literal.value.string;
            const log_name = watch.log.literal.value.string;
            const root = try checkedRoot(r.f, dir);
            const log = try r.f.file(a, try join(a, &.{ "logs", log_name }));
            if (dsl.starts(log, root) and (log.len == root.len or std.fs.path.isSep(log[root.len]))) {
                return error.LogInsideWatchedDirectory;
            }
            try cwd().createDirPath(r.f.io, std.fs.path.dirname(log).?);
            r.watch_log = log_name;
            r.watch = e2e_watch_start(root.ptr, (try mem.concatWithSentinel(a, u8, &.{log}, 0)).ptr) orelse return error.WatchFailed;
            try r.execStmts(watch.body);
            try r.stopWatch();
        },
    }
}

pub fn execLaunch(r: *Runner, opts: Session.LaunchOptions) !void {
    if (r.app) |app| {
        app.deinit();
        r.app = null;
    }
    r.launches += 1;
    r.app = try Session.launch(r.f, opts, r.launches, r.track, r.case_deadline);
}

pub fn execResize(r: *Runner, cols: u16, rows: u16) !void {
    const app = r.app.?;
    const io = r.f.io;
    const deadline = @min(now(io) + 20_000, r.case_deadline);
    app.drainFrames();
    const start = app.transcript.items.len;
    try app.terminal.emulator.resize(cols, rows);
    try app.process.resize(cols, rows);
    while (now(io) < deadline) {
        if (try app.pump()) return error.UnexpectedExit;
        if (mem.find(u8, app.transcript.items[start..], "\x1b[?2026l") != null or
            (@import("builtin").os.tag == .windows and app.transcript.items.len > start))
        {
            return;
        }
    }
    return error.RepaintTimeout;
}

pub fn execCrash(r: *Runner) !void {
    const deadline = @min(now(r.f.io) + 20_000, r.case_deadline);
    try r.app.?.stop(true, deadline);
}

pub fn execMouse(r: *Runner, loc: ast.Locator, action: screen.MouseAction, timeout_ms: u64) !void {
    const io = r.f.io;
    const deadline = @min(now(io) + @as(i64, @intCast(timeout_ms)), r.case_deadline);
    var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer scratch.deinit();
    const a = scratch.allocator();
    while (now(io) < deadline) {
        _ = scratch.reset(.retain_capacity);
        const app = r.app.?;
        if (try app.pumpFrame()) return error.UnexpectedExit;
        const frame = try app.terminal.frame(a);
        if (frame.held) continue;
        if (r.watch) |w| if (e2e_watch_drain(w) == 0) return error.WatcherFailed;
        if (frame.search(loc, loc.text.?).first) |hit| {
            try app.send(try screen.mouse(a, action, hit));
            if (action.kind == .scroll) try settleScroll(r, deadline);
            return;
        }
    }
    return error.AssertionTimeout;
}

fn execExpect(r: *Runner, exp: ast.ExpectStmt) !void {
    const io = r.f.io;
    // Special lifecycle waits: app.stopped / app.suspended / app.running
    if (exp.app_wait_state) |desired| {
        const timeout_ms: i64 = @intCast(exp.timeout_ms orelse 15_000);
        const deadline = @min(now(io) + timeout_ms, r.case_deadline);
        switch (desired) {
            .stopped => try r.app.?.stop(false, deadline),
            .suspended => try r.app.?.state("suspended", deadline),
            .running => try r.app.?.state("running", deadline),
        }
        return;
    }

    // Special lifecycle wait: app.children.stopped
    if (exp.children_stopped) {
        const timeout_ms: i64 = @intCast(exp.timeout_ms orelse 15_000);
        const deadline = @min(now(io) + timeout_ms, r.case_deadline);
        const app = r.app.?;
        while (now(io) < deadline) {
            try app.tree.observe(io, false);
            if (!app.tree.running(null)) return;
            try Io.sleep(io, .fromMilliseconds(40), .awake);
        }
        return error.ProcessTimeout;
    }

    // Continuous stability hold: `expect(for=Ns) ...`
    if (exp.hold_ms) |hold_ms| {
        const deadline = @min(now(io) + @as(i64, @intCast(hold_ms)), r.case_deadline);
        try r.holdExpect(exp, deadline);
        return;
    }

    // Default or explicit retry wait: `expect` / `expect(timeout=Ns)`
    const default_ms: u64 = if (exp.extension_host_ready)
        45_000
    else if (exp.process_only != null)
        20_000
    else
        20_000;
    const timeout_ms = exp.timeout_ms orelse default_ms;
    const deadline = @min(now(io) + @as(i64, @intCast(timeout_ms)), r.case_deadline);
    try r.waitExpect(exp, deadline, timeout_ms == 0);
}

fn holdExpect(r: *Runner, exp: ast.ExpectStmt, deadline: i64) !void {
    const io = r.f.io;
    var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer scratch.deinit();
    var cache = eval.HighlightCache.init(r.f.a);
    defer cache.deinit();
    const a = scratch.allocator();
    while (now(io) < deadline) {
        _ = scratch.reset(.retain_capacity);
        const frame = try r.pumpNextFrame(a);
        if (frame != null and frame.?.held) continue;
        if (r.watch) |w| if (e2e_watch_drain(w) == 0) return error.WatcherFailed;
        for (exp.exprs) |expr| {
            const val = try eval.evalExpr(r, a, frame, &cache, expr);
            if (!val.bool) {
                r.setAt(expr.span());
                return if (exp.process_only != null) error.UnexpectedProcess else error.HoldAssertionFailed;
            }
        }
        try Io.sleep(io, .fromMilliseconds(40), .awake);
    }
}

fn waitExpect(r: *Runner, exp: ast.ExpectStmt, deadline: i64, immediate: bool) !void {
    const io = r.f.io;
    var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer scratch.deinit();
    var cache = eval.HighlightCache.init(r.f.a);
    defer cache.deinit();
    const a = scratch.allocator();
    var failed_expr: ast.Expr = exp.exprs[0];
    var tried_once = false;

    while (!tried_once or (!immediate and now(io) < deadline)) {
        tried_once = true;
        _ = scratch.reset(.retain_capacity);
        const frame = try r.pumpNextFrame(a);
        if (frame != null and frame.?.held) {
            if (immediate) return error.AssertionTimeout;
            continue;
        }
        if (r.watch) |w| if (e2e_watch_drain(w) == 0) return error.WatcherFailed;

        var all_ok = true;
        for (exp.exprs) |expr| {
            const val = try eval.evalExpr(r, a, frame, &cache, expr);
            if (!val.bool) {
                failed_expr = expr;
                r.setAt(expr.span());
                all_ok = false;
                break;
            }
        }
        if (all_ok) return;
        if (immediate) break;
        if (frame == null) {
            try Io.sleep(io, .fromMilliseconds(30), .awake);
        } else if (exp.process_only != null) {
            try Io.sleep(io, .fromMilliseconds(40), .awake);
        }
    }

    try r.dumpFailureDiagnostics(a, failed_expr);
    return if (exp.process_only != null) error.ProcessTimeout else error.AssertionTimeout;
}

fn pumpNextFrame(r: *Runner, a: Allocator) !?screen.Screen {
    if (r.app) |app| {
        if (app.active) {
            if (try app.pumpFrame()) return error.UnexpectedExit;
            return try app.terminal.frame(a);
        }
    }
    return null;
}

fn dumpFailureDiagnostics(r: *Runner, a: Allocator, expr: ast.Expr) !void {
    if (findFileRef(expr)) |reference| {
        const data = (r.readFileRef(a, reference) catch null) orelse "<missing>";
        const observed = try std.fmt.allocPrint(a, "{s} = {f}\n", .{ reference, std.zig.fmtString(data[0..@min(512, data.len)]) });
        std.debug.print("{s}", .{observed});
        try fixture.write(r.f.io, try join(a, &.{ r.f.artifacts, "observed.txt" }), observed);
    }
    if (findSnapshotCall(expr)) |screen_call| {
        if (r.app) |app| if (app.active) {
            const frame = try app.terminal.frame(a);
            const loc = eval.evalLocator(r, a, frame, null, screen_call) catch return;
            const actual = try frame.snapshotAnsi(a, &loc);
            try fixture.write(r.f.io, try join(a, &.{ r.f.artifacts, "observed.snapshot" }), actual);
        };
    }
}

fn findFileRef(expr: ast.Expr) ?Str {
    return switch (expr) {
        .call => |call| blk: {
            if (call.callee.* == .ident and eq(call.callee.ident.name, "file") and call.pos_args.len == 1) {
                if (call.pos_args[0] == .literal and call.pos_args[0].literal.value == .string) {
                    break :blk call.pos_args[0].literal.value.string;
                }
            }
            break :blk null;
        },
        .member => |m| findFileRef(m.target.*),
        .unary => |u| findFileRef(u.operand.*),
        .binary => |b| findFileRef(b.left.*) orelse findFileRef(b.right.*),
        else => null,
    };
}

fn findSnapshotCall(expr: ast.Expr) ?ast.CallExpr {
    return switch (expr) {
        .member => |m| if (eq(m.name, "snapshot") and m.target.* == .call) m.target.call else findSnapshotCall(m.target.*),
        .unary => |u| findSnapshotCall(u.operand.*),
        .binary => |b| findSnapshotCall(b.left.*) orelse findSnapshotCall(b.right.*),
        else => null,
    };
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
        error.AssertionTimeout,
        error.ProcessTimeout,
        error.RepaintTimeout,
        error.ExitTimeout,
        error.JobStateTimeout,
        error.CommandTimeout,
        error.Timeout,
        error.ShellStartupFailed,
        error.ShellJobMissing,
        => true,
        else => false,
    };
}

pub fn remainingSeconds(r: *Runner) f64 {
    const remaining_ms = r.case_deadline - now(r.f.io);
    return if (remaining_ms <= 0) 0 else @as(f64, @floatFromInt(remaining_ms)) / 1000.0;
}

fn checkedRoot(f: *fixture.Fixture, name: Str) ![:0]const u8 {
    return cwd().realPathFileAlloc(f.io, try fixture.checked(f.a, f.io, f.root, name), f.a);
}

const FileOperand = struct { path: Str, fixture: bool };

fn resolveFileOperand(a: Allocator, f: *fixture.Fixture, script_path: Str, reference: Str) !FileOperand {
    try dsl.util.fileReference(reference);
    if (dsl.pathName(reference)) |_| {
        if (f.file(a, reference)) |path| return .{ .path = path, .fixture = true } else |_| {}
    } else |_| {}
    const dir = std.fs.path.dirname(script_path) orelse ".";
    return .{ .path = try join(a, &.{ dir, reference }), .fixture = false };
}

pub fn readFileRef(r: *Runner, a: Allocator, reference: Str) !?Str {
    const resolved = try resolveFileOperand(a, r.f, r.script_path, reference);
    return fixture.read(a, r.f.io, resolved.path);
}

pub fn fileExists(r: *Runner, a: Allocator, reference: Str) !bool {
    const resolved = try resolveFileOperand(a, r.f, r.script_path, reference);
    const info = cwd().statFile(r.f.io, resolved.path, .{}) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    return info.kind == .file;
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
