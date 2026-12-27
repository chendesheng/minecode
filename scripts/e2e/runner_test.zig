//! Exercise coordinator budgets and retries against a package stub. Scripts
//! use only `sh`, so no editor launch is necessary.
const std = @import("std");
const builtin = @import("builtin");
const windows = builtin.os.tag == .windows;
const Io = std.Io;
const cwd = Io.Dir.cwd;
const mem = std.mem;
const join = std.fs.path.join;
const fmt = std.fmt.allocPrint;

const Result = struct { code: u8, output: []const u8 };

fn expect(ok: bool) !void {
    if (!ok) return error.ExpectationFailed;
}

fn splitResult(a: mem.Allocator, res: std.process.RunResult) !Result {
    if (res.term != .exited) return error.UnexpectedTermination;
    return .{ .code = res.term.exited, .output = try mem.concat(a, u8, &.{ res.stdout, res.stderr }) };
}

fn runRunner(a: mem.Allocator, io: Io, runner: []const u8, extra: []const []const u8) !Result {
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.append(a, runner);
    try argv.appendSlice(a, extra);
    const res = try std.process.run(a, io, .{
        .argv = argv.items,
        .timeout = .{ .duration = .{ .clock = .awake, .raw = .fromMilliseconds(15_000) } },
    });
    return splitResult(a, res);
}

fn exists(io: Io, path: []const u8) !bool {
    cwd().access(io, path, .{}) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    return true;
}

fn readFile(a: mem.Allocator, io: Io, path: []const u8) ![]const u8 {
    return cwd().readFileAlloc(io, path, a, .limited(1024 * 1024));
}

fn ptyAvailable(io: Io) bool {
    if (windows) return true;
    const file = cwd().openFile(io, "/dev/ptmx", .{ .mode = .read_write }) catch return false;
    file.close(io);
    return true;
}

pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(a);
    if (args.len != 3) return error.ExpectedRunnerAndStub;
    const runner = args[1];
    const launcher_stub = args[2];
    const temp_parent = init.environ_map.get(if (windows) "TEMP" else "TMPDIR") orelse if (windows) return error.MissingTemp else "/tmp";
    var random: [8]u8 = undefined;
    try io.randomSecure(&random);
    const work = try join(a, &.{ temp_parent, try fmt(a, "minecode-e2e-runner-test-{s}", .{std.fmt.bytesToHex(random, .lower)}) });
    try cwd().createDir(io, work, if (windows) .default_dir else .fromMode(0o700));
    defer cwd().deleteTree(io, work) catch {};
    const root = try cwd().realPathFileAlloc(io, work, a);
    const stub = try join(a, &.{ root, "package" });
    const cases = try join(a, &.{ root, "cases" });
    const state = try join(a, &.{ root, "state" });
    try cwd().createDirPath(io, cases);
    try cwd().createDirPath(io, state);
    try cwd().createDirPath(io, try join(a, &.{ stub, "share/minecode/extensions" }));
    try cwd().createDirPath(io, try join(a, &.{ stub, "bin" }));
    const executable = try join(a, &.{ stub, "bin", if (windows) "minecode.exe" else "minecode" });
    const stub_bytes = try cwd().readFileAlloc(io, launcher_stub, a, .limited(64 * 1024 * 1024));
    try cwd().writeFile(io, .{
        .sub_path = executable,
        .data = stub_bytes,
        .flags = if (windows) .{} else .{ .permissions = .executable_file },
    });

    const timeout_script = try join(a, &.{ cases, "timeout.e2e" });
    try cwd().writeFile(io, .{ .sub_path = timeout_script, .data = "sh(\"exec sleep 10\")\napp.launch()\n" });
    const marker = try mem.replaceOwned(u8, a, try join(a, &.{ state, "retry.marker" }), "\\", "/");
    const retry_script = try join(a, &.{ cases, "retry.e2e" });
    try cwd().writeFile(io, .{ .sub_path = retry_script, .data = try fmt(a,
        \\sh(```sh
        \\if [ -f "{s}" ]; then exit 0; fi
        \\touch "{s}"
        \\exit 1
        \\```)
        \\app.launch()
        \\
    , .{ marker, marker }) });
    const fail_script = try join(a, &.{ cases, "permanent.e2e" });
    try cwd().writeFile(io, .{ .sub_path = fail_script, .data = "sh(\"exit 1\")\napp.launch()\n" });

    const timeout_artifacts = try join(a, &.{ root, "artifacts-timeout" });
    const started = Io.Timestamp.now(io, .awake).toMilliseconds();
    const timeout = try runRunner(a, io, runner, &.{
        "--package-dir", stub, "--native-only", "--artifacts-dir", timeout_artifacts, "--case-timeout-ms", "300", timeout_script,
    });
    const elapsed = Io.Timestamp.now(io, .awake).toMilliseconds() - started;
    try expect(timeout.code != 0);
    try expect(elapsed < 5_000);
    const timeout_failure = try readFile(a, io, try join(a, &.{ timeout_artifacts, "timeout", "failure.txt" }));
    try expect(mem.find(u8, timeout_failure, "CaseTimeout") != null);

    const retry_artifacts = try join(a, &.{ root, "artifacts-retry" });
    const retry = try runRunner(a, io, runner, &.{
        "--package-dir", stub, "--native-only", "--artifacts-dir", retry_artifacts, "--retries", "1", "--case-timeout-ms", "15000", retry_script,
    });
    if (ptyAvailable(io)) {
        try expect(retry.code == 0);
        try expect(mem.find(u8, retry.output, "FLAKY retry") != null);
        try expect(mem.find(u8, retry.output, "1 passed (1 flaky), 0 failed") != null);
        try expect(try exists(io, try join(a, &.{ retry_artifacts, "retry", "attempt-1", "failure.txt" })));
        try expect(try exists(io, try join(a, &.{ retry_artifacts, "retry", "attempt-2" })));
        try expect(!try exists(io, try join(a, &.{ retry_artifacts, "retry", "failure.txt" })));
    } else {
        // The retry itself still runs; only the trailing launch cannot create a
        // PTY in a restricted container without PTY devices.
        std.debug.print("E2E retry harness: PTY unavailable; skipping flaky-pass assertion\n", .{});
        try expect(mem.find(u8, retry.output, "RETRY retry (attempt 1 failed)") != null);
        try expect(try exists(io, try join(a, &.{ retry_artifacts, "retry", "attempt-1", "failure.txt" })));
    }

    const fail_artifacts = try join(a, &.{ root, "artifacts-fail" });
    const failure = try runRunner(a, io, runner, &.{
        "--package-dir", stub, "--native-only", "--artifacts-dir", fail_artifacts, "--retries", "1", "--case-timeout-ms", "15000", fail_script,
    });
    try expect(failure.code != 0);
    try expect(mem.find(u8, failure.output, "RETRY permanent (attempt 1 failed)") != null);
    try expect(mem.find(u8, failure.output, "0 passed (0 flaky), 1 failed") != null);
    try expect(try exists(io, try join(a, &.{ fail_artifacts, "permanent", "attempt-1", "failure.txt" })));
    try expect(try exists(io, try join(a, &.{ fail_artifacts, "permanent", "attempt-2", "failure.txt" })));
    try expect(try exists(io, try join(a, &.{ fail_artifacts, "permanent", "failure.txt" })));
}
