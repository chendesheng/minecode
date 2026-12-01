// Port of `test/all_bool.js` from minimist 1.2.8.
const cases = @import("cases.zig");

test "flag boolean true (default all --args to boolean)" {
    try cases.expectArgv(&.{ "moo", "--honk", "cow" }, .{ .all_boolean = true },
        \\{"honk":true,"_":["moo","cow"]}
    );
}

test "flag boolean true only affects double hyphen arguments without equals signs" {
    try cases.expectArgv(&.{ "moo", "--honk", "cow", "-p", "55", "--tacos=good" }, .{ .all_boolean = true },
        \\{"honk":true,"tacos":"good","p":55,"_":["moo","cow"]}
    );
}
