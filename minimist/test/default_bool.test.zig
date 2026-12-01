// Port of `test/default_bool.js` from minimist 1.2.8.
const cases = @import("cases.zig");

test "boolean default true" {
    try cases.expectArgv(&.{}, .{
        .boolean = &.{"sometrue"},
        .default = &.{.{ .key = "sometrue", .value = .{ .boolean = true } }},
    },
        \\{"sometrue":true,"_":[]}
    );
}

test "boolean default false" {
    try cases.expectArgv(&.{}, .{
        .boolean = &.{"somefalse"},
        .default = &.{.{ .key = "somefalse", .value = .{ .boolean = false } }},
    },
        \\{"somefalse":false,"_":[]}
    );
}

test "boolean default to null" {
    try cases.expectArgv(&.{}, .{
        .boolean = &.{"maybe"},
        .default = &.{.{ .key = "maybe", .value = .null }},
    },
        \\{"maybe":null,"_":[]}
    );
    try cases.expectArgv(&.{"--maybe"}, .{
        .boolean = &.{"maybe"},
        .default = &.{.{ .key = "maybe", .value = .null }},
    },
        \\{"maybe":true,"_":[]}
    );
}
