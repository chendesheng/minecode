// Minecode adaptation: prepare a local VSIX from an extension Git remote for
// the CLI and the background workbench install command. The published
// installation and profile stay owned by extensionManagementService.
const std = @import("std");
const processes = @import("../../../base/node/processes.zig");

pub fn isRepository(input: []const u8) bool {
    if (std.mem.startsWith(u8, input, "https://") or std.mem.startsWith(u8, input, "ssh://")) return true;
    // Git's scp-like [user@]host:path syntax with an explicit SSH user.
    const at = std.mem.indexOfScalar(u8, input, '@') orelse return false;
    const colon = std.mem.indexOfScalar(u8, input, ':') orelse return false;
    return at > 0 and colon > at + 1 and colon + 1 < input.len and
        std.mem.indexOfAny(u8, input[0..colon], "/\\") == null;
}

pub const Package = struct {
    stage: []const u8,
    path: []const u8,
    revision: []const u8,

    pub fn deinit(self: Package, allocator: std.mem.Allocator, io: std.Io) void {
        std.Io.Dir.cwd().deleteTree(io, self.stage) catch {};
        allocator.free(self.stage);
        allocator.free(self.path);
        allocator.free(self.revision);
    }
};

/// Gate between inheriting the controlling terminal (the headless CLI) and
/// detaching child stdio (background workbench installs).
pub const Output = enum { inherit, ignore, stream };

/// Receives child output chunks while a background install runs. The sink is
/// called on the worker thread and must copy or enqueue bytes before returning.
pub const Sink = struct {
    context: *anyopaque,
    write: *const fn (*anyopaque, []const u8) void,
};

pub fn prepare(allocator: std.mem.Allocator, io: std.Io, location: []const u8, remote: []const u8, git_args: []const []const u8, npm_script: ?[]const u8) !Package {
    return prepareWithOutput(allocator, io, location, remote, git_args, npm_script, .inherit, null);
}

/// Workbench installs run while the editor TUI owns the terminal. Discard
/// clone/package output and disconnect stdin so subprocesses cannot draw over
/// or read from the active screen.
pub fn prepareQuiet(allocator: std.mem.Allocator, io: std.Io, location: []const u8, remote: []const u8, git_args: []const []const u8, npm_script: ?[]const u8) !Package {
    return prepareWithOutput(allocator, io, location, remote, git_args, npm_script, .ignore, null);
}

/// Workbench installs stream clone/package output to the sink instead of
/// inheriting the terminal, keeping the TUI intact while preserving progress.
pub fn prepareStreaming(allocator: std.mem.Allocator, io: std.Io, location: []const u8, remote: []const u8, git_args: []const []const u8, npm_script: ?[]const u8, sink: Sink) !Package {
    return prepareWithOutput(allocator, io, location, remote, git_args, npm_script, .stream, sink);
}

fn prepareWithOutput(allocator: std.mem.Allocator, io: std.Io, location: []const u8, remote: []const u8, git_args: []const []const u8, npm_script: ?[]const u8, output: Output, sink: ?Sink) !Package {
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(io, location);
    var random: [16]u8 = undefined;
    io.random(&random);
    var name_buf: [64]u8 = undefined;
    const name = try std.fmt.bufPrint(&name_buf, ".minecode-git-{x}", .{&random});
    const stage = try std.fs.path.join(allocator, &.{ location, name });
    errdefer allocator.free(stage);
    try cwd.createDir(io, stage, .default_dir);
    errdefer cwd.deleteTree(io, stage) catch {};

    var clone: std.ArrayList([]const u8) = .empty;
    defer clone.deinit(allocator);
    try clone.appendSlice(allocator, &.{ "git", "clone", "--depth=1" });
    try clone.appendSlice(allocator, git_args);
    try clone.appendSlice(allocator, &.{ "--", remote, "repo" });
    try run(allocator, io, stage, clone.items, error.GitCloneFailed, output, sink);
    const checkout = try std.fs.path.join(allocator, &.{ stage, "repo" });
    defer allocator.free(checkout);
    const head = try std.process.run(allocator, io, .{
        .argv = &.{ "git", "rev-parse", "--verify", "HEAD" },
        .cwd = .{ .path = checkout },
    });
    defer allocator.free(head.stdout);
    defer allocator.free(head.stderr);
    if (!head.term.success()) return error.InvalidGitRevision;
    const revision = std.mem.trimEnd(u8, head.stdout, "\r\n");
    if (revision.len != 40 and revision.len != 64) return error.InvalidGitRevision;
    for (revision) |digit| if (!std.ascii.isHex(digit)) return error.InvalidGitRevision;

    // An explicit recursion option leaves submodule selection to git clone.
    const submodules = for (git_args) |arg| {
        if (std.mem.eql(u8, arg, "--recursive") or std.mem.eql(u8, arg, "--no-recursive") or
            std.mem.eql(u8, arg, "--recurse-submodules") or std.mem.eql(u8, arg, "--no-recurse-submodules") or
            std.mem.startsWith(u8, arg, "--recurse-submodules=")) break "clone";
    } else "declared";
    try run(allocator, io, checkout, &.{ "node", "--input-type=commonjs", "-e", @embedFile("packageGitExtension.cjs"), "--", npm_script orelse "", submodules }, error.ExtensionPackagingFailed, output, sink);
    const path = try std.fs.path.join(allocator, &.{ stage, "extension.vsix" });
    errdefer allocator.free(path);
    // A release and a preview build can share both commit and manifest version.
    const build_key = if (npm_script) |script|
        try std.fmt.allocPrint(allocator, "{s}-{x}", .{ revision, std.hash.Wyhash.hash(0, script) })
    else
        try allocator.dupe(u8, revision);
    return .{ .stage = stage, .path = path, .revision = build_key };
}

fn run(allocator: std.mem.Allocator, io: std.Io, directory: []const u8, argv: []const []const u8, failure: anyerror, output: Output, sink: ?Sink) !void {
    switch (output) {
        .inherit, .ignore => {
            const stdio: std.process.SpawnOptions.StdIo = switch (output) {
                .inherit => .inherit,
                .ignore => .ignore,
                .stream => unreachable,
            };
            var child = try processes.spawn(io, .{ .argv = argv, .cwd = .{ .path = directory }, .stdin = stdio, .stdout = stdio, .stderr = stdio, .create_no_window = true });
            defer child.killAndWait(io);
            if (!(try child.wait(io)).success()) return failure;
        },
        .stream => {
            const destination = sink orelse return error.MissingOutputSink;
            var child = try processes.spawn(io, .{ .argv = argv, .cwd = .{ .path = directory }, .stdin = .ignore, .stdout = .pipe, .stderr = .pipe, .create_no_window = true });
            defer child.killAndWait(io);
            var buffer: std.Io.File.MultiReader.Buffer(2) = undefined;
            var reader: std.Io.File.MultiReader = undefined;
            reader.init(allocator, io, buffer.toStreams(), &.{ child.stdout.?, child.stderr.? });
            defer reader.deinit();
            while (true) {
                reader.fill(4096, .none) catch |err| switch (err) {
                    error.EndOfStream => break,
                    else => return err,
                };
                drainStream(&reader, 0, destination);
                drainStream(&reader, 1, destination);
            }
            drainStream(&reader, 0, destination);
            drainStream(&reader, 1, destination);
            try reader.checkAnyError();
            if (!(try child.wait(io)).success()) return failure;
        },
    }
}

fn drainStream(reader: *std.Io.File.MultiReader, index: usize, sink: Sink) void {
    const stream = reader.reader(index);
    const bytes = stream.buffered();
    if (bytes.len == 0) return;
    sink.write(sink.context, bytes);
    stream.tossBuffered();
}

test "Git extension URLs preserve gallery id and local VSIX parsing" {
    for ([_][]const u8{ "git@github.com:org/repo.git", "https://example.com/org/repo", "ssh://git@example.com:2222/org/repo.git" }) |url| {
        try std.testing.expect(isRepository(url));
    }
    for ([_][]const u8{ "publisher.name@1.2.3", "publisher.name@prerelease", "./name@v1.vsix", "C:\\name@v1.vsix" }) |other| {
        try std.testing.expect(!isRepository(other));
    }
}
