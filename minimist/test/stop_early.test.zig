// Port of `test/stop_early.js` from minimist 1.2.8.
const cases = @import("cases.zig");

test "stops parsing on the first non-option when stopEarly is set" {
    try cases.expectArgv(&.{ "--aaa", "bbb", "ccc", "--ddd" }, .{ .stop_early = true },
        \\{"aaa":"bbb","_":["ccc","--ddd"]}
    );
}
