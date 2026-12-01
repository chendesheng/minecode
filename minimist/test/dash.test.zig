// Port of `test/dash.js` from minimist 1.2.8.
const cases = @import("cases.zig");

test "-" {
    try cases.expectArgv(&.{ "-n", "-" }, .{},
        \\{"n":"-","_":[]}
    );
    try cases.expectArgv(&.{ "--nnn", "-" }, .{},
        \\{"nnn":"-","_":[]}
    );
    try cases.expectArgv(&.{"-"}, .{},
        \\{"_":["-"]}
    );
    try cases.expectArgv(&.{"-f-"}, .{},
        \\{"f":"-","_":[]}
    );
    try cases.expectArgv(&.{ "-b", "-" }, .{ .boolean = &.{"b"} },
        \\{"b":true,"_":["-"]}
    );
    try cases.expectArgv(&.{ "-s", "-" }, .{ .string = &.{"s"} },
        \\{"s":"-","_":[]}
    );
}

test "-a -- b" {
    try cases.expectArgv(&.{ "-a", "--", "b" }, .{},
        \\{"a":true,"_":["b"]}
    );
    try cases.expectArgv(&.{ "--a", "--", "b" }, .{},
        \\{"a":true,"_":["b"]}
    );
}

test "move arguments after the -- into their own `--` array" {
    try cases.expectArgv(&.{ "--name", "John", "before", "--", "after" }, .{ .double_dash = true },
        \\{"name":"John","_":["before"],"--":["after"]}
    );
}

test "--- option value" {
    try cases.expectArgv(&.{ "-n", "---" }, .{},
        \\{"n":"---","_":[]}
    );
    try cases.expectArgv(&.{ "--nnn", "---" }, .{},
        \\{"nnn":"---","_":[]}
    );
}
