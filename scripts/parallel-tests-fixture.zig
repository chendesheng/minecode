//! The first case must stay on its worker while another worker picks up the
//! third. The build gives this fixture its own temporary working directory.
const std = @import("std");
const Pool = @import("parallel-tests.zig").Pool;
const large_input: [11000]u8 = @splat('x');

test "blocked worker can wait for a later case" {
    try waitForThirdCase(std.testing.io);
}

fn waitForThirdCase(io: std.Io) !void {
    const start = std.Io.Clock.Timestamp.now(io, .awake);
    while (true) {
        std.Io.Dir.cwd().access(io, "third-case-started", .{}) catch |err| switch (err) {
            error.FileNotFound => {
                if (start.untilNow(io).raw.toMilliseconds() >= 10_000) return error.CasesDidNotOverlap;
                try std.Io.sleep(io, .fromMilliseconds(10), .awake);
                continue;
            },
            else => return err,
        };
        return;
    }
}

test "available worker finishes a short case" {}

test "available worker claims the next case exactly once" {
    try markThirdCase(std.testing.io);
}

fn markThirdCase(io: std.Io) !void {
    const file = try std.Io.Dir.cwd().createFile(io, "third-case-started", .{ .exclusive = true });
    file.close(io);
}

// Build the same overlap fixture as an executable to cover runtime-discovered
// cases. A failing middle case must not stop its worker or leak its output.
pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (std.mem.eql(u8, args[args.len - 1], "--minecode-test-worker")) {
        return Pool.serveCases(init, runCase);
    }
    var pool: Pool = undefined;
    try pool.init(init.minimal, null);
    defer pool.deinit();
    try pool.startCases(&.{ "wait", "fail", &large_input });
    const first = pool.waitCase(0);
    const second = pool.waitCase(1);
    const third = pool.waitCase(2);
    if (first.flags.status != .pass or third.flags.status != .pass) return error.CasesDidNotOverlap;
    if (second.flags.status != .fail or second.err != null) return error.MissingFailure;
    if (first.stderr.len != 0 or third.stderr.len != 0 or
        !std.mem.eql(u8, second.stderr, "case diagnostic")) return error.MisplacedOutput;
}

fn runCase(init: std.process.Init, input: []const u8) !bool {
    if (std.mem.eql(u8, input, "wait")) {
        try waitForThirdCase(init.io);
    } else if (std.mem.eql(u8, input, "fail")) {
        try std.Io.File.stderr().writeStreamingAll(init.io, "case diagnostic");
        return false;
    } else if (std.mem.eql(u8, input, &large_input)) {
        try markThirdCase(init.io);
    } else return error.UnexpectedCase;
    return true;
}
