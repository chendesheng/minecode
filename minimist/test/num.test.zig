// Port of `test/num.js` from minimist 1.2.8.
//
// Upstream's "already a number" case passes JavaScript numbers in the argv
// array. This port accepts strings only, so the same vector uses their string
// spellings; both take the `isNumber` coercion path.
const cases = @import("cases.zig");

test "nums" {
    try cases.expectArgv(&.{ "-x", "1234", "-y", "5.67", "-z", "1e7", "-w", "10f", "--hex", "0xdeadbeef", "789" }, .{},
        \\{"x":1234,"y":5.67,"z":10000000,"w":"10f","hex":3735928559,"_":[789]}
    );
}

test "already a number" {
    try cases.expectArgv(&.{ "-x", "1234", "789" }, .{},
        \\{"x":1234,"_":[789]}
    );
}
