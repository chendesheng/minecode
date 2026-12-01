// Port of `test/parse_modified.js` from minimist 1.2.8.
const cases = @import("cases.zig");

test "parse with modifier functions" {
    try cases.expectArgv(&.{ "-b", "123" }, .{ .boolean = &.{"b"} },
        \\{"b":true,"_":[123]}
    );
}
