// Port of `test/dotted.js` from minimist 1.2.8.
//
// Upstream passes `''` as the argument list in the default tests; an empty
// string has length zero, so it is the same vector as an empty slice here.
const cases = @import("cases.zig");

test "dotted alias" {
    try cases.expectArgv(&.{ "--a.b", "22" }, .{
        .default = &.{.{ .key = "a.b", .value = .{ .number = 11 } }},
        .alias = &.{.{ .name = "a.b", .aliases = &.{"aa.bb"} }},
    },
        \\{"a":{"b":22},"aa":{"bb":22},"_":[]}
    );
}

test "dotted default" {
    try cases.expectArgv(&.{}, .{
        .default = &.{.{ .key = "a.b", .value = .{ .number = 11 } }},
        .alias = &.{.{ .name = "a.b", .aliases = &.{"aa.bb"} }},
    },
        \\{"a":{"b":11},"aa":{"bb":11},"_":[]}
    );
}

test "dotted default with no alias" {
    try cases.expectArgv(&.{}, .{ .default = &.{.{ .key = "a.b", .value = .{ .number = 11 } }} },
        \\{"a":{"b":11},"_":[]}
    );
}
