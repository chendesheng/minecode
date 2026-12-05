//! The first case must stay on its worker while another worker picks up the
//! third. The build gives this fixture its own temporary working directory.
const std = @import("std");

test "blocked worker can wait for a later case" {
    const io = std.testing.io;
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
    const io = std.testing.io;
    const file = try std.Io.Dir.cwd().createFile(io, "third-case-started", .{ .exclusive = true });
    file.close(io);
}
