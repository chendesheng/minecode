// Port of `test/whitespace.js` from minimist 1.2.8.
const cases = @import("cases.zig");

test "whitespace should be whitespace" {
    try cases.expectArgv(&.{ "-x", "\t" }, .{},
        \\{"x":"\t","_":[]}
    );
}
