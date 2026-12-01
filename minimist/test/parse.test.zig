// Port of `test/parse.js` from minimist 1.2.8.
const cases = @import("cases.zig");

test "parse args" {
    try cases.expectArgv(&.{"--no-moo"}, .{},
        \\{"moo":false,"_":[]}
    );
    try cases.expectArgv(&.{ "-v", "a", "-v", "b", "-v", "c" }, .{},
        \\{"v":["a","b","c"],"_":[]}
    );
}

test "comprehensive" {
    try cases.expectArgv(&.{
        "--name=meowmers", "bare",    "-cats",        "woo",
        "-h",              "awesome", "--multi=quux", "--key",
        "value",           "-b",      "--bool",       "--no-meep",
        "--multi=baz",     "--",      "--not-a-flag", "eek",
    }, .{},
        \\{"c":true,"a":true,"t":true,"s":"woo","h":"awesome","b":true,"bool":true,"key":"value","multi":["quux","baz"],"meep":false,"name":"meowmers","_":["bare","--not-a-flag","eek"]}
    );
}

test "flag boolean" {
    try cases.expectArgv(&.{ "-t", "moo" }, .{ .boolean = &.{"t"} },
        \\{"t":true,"_":["moo"]}
    );
}

test "flag boolean value" {
    try cases.expectArgv(&.{ "--verbose", "false", "moo", "-t", "true" }, .{
        .boolean = &.{ "t", "verbose" },
        .default = &.{.{ .key = "verbose", .value = .{ .boolean = true } }},
    },
        \\{"verbose":false,"t":true,"_":["moo"]}
    );
}

test "newlines in params" {
    try cases.expectArgv(&.{ "-s", "X\nX" }, .{},
        \\{"_":[],"s":"X\nX"}
    );
    try cases.expectArgv(&.{"--s=X\nX"}, .{},
        \\{"_":[],"s":"X\nX"}
    );
}

test "strings" {
    try cases.expectArgv(&.{ "-s", "0001234" }, .{ .string = &.{"s"} },
        \\{"_":[],"s":"0001234"}
    );
    try cases.expectArgv(&.{ "-x", "56" }, .{ .string = &.{"x"} },
        \\{"_":[],"x":"56"}
    );
}

test "stringArgs" {
    try cases.expectArgv(&.{ "  ", "  " }, .{ .string = &.{"_"} },
        \\{"_":["  ","  "]}
    );
}

test "empty strings" {
    try cases.expectArgv(&.{"-s"}, .{ .string = &.{"s"} },
        \\{"_":[],"s":""}
    );
    try cases.expectArgv(&.{"--str"}, .{ .string = &.{"str"} },
        \\{"_":[],"str":""}
    );
    try cases.expectArgv(&.{"-art"}, .{ .string = &.{ "a", "t" } },
        \\{"_":[],"a":"","r":true,"t":""}
    );
}

test "string and alias" {
    try cases.expectArgv(&.{ "--str", "000123" }, .{
        .string = &.{"s"},
        .alias = &.{.{ .name = "s", .aliases = &.{"str"} }},
    },
        \\{"_":[],"str":"000123","s":"000123"}
    );
    try cases.expectArgv(&.{ "-s", "000123" }, .{
        .string = &.{"str"},
        .alias = &.{.{ .name = "str", .aliases = &.{"s"} }},
    },
        \\{"_":[],"s":"000123","str":"000123"}
    );
    try cases.expectArgv(&.{"-s123"}, .{
        .alias = &.{.{ .name = "str", .aliases = &.{ "s", "S" } }},
        .string = &.{"str"},
    },
        \\{"_":[],"s":"123","str":"123","S":"123"}
    );
}

test "slashBreak" {
    try cases.expectArgv(&.{"-I/foo/bar/baz"}, .{},
        \\{"_":[],"I":"/foo/bar/baz"}
    );
    try cases.expectArgv(&.{"-xyz/foo/bar/baz"}, .{},
        \\{"_":[],"x":true,"y":true,"z":"/foo/bar/baz"}
    );
}

test "alias" {
    try cases.expectArgv(&.{ "-f", "11", "--zoom", "55" }, .{ .alias = &.{.{ .name = "z", .aliases = &.{"zoom"} }} },
        \\{"_":[],"f":11,"zoom":55,"z":55}
    );
}

test "multiAlias" {
    try cases.expectArgv(&.{ "-f", "11", "--zoom", "55" }, .{ .alias = &.{.{ .name = "z", .aliases = &.{ "zm", "zoom" } }} },
        \\{"_":[],"f":11,"zoom":55,"z":55,"zm":55}
    );
}

test "nested dotted objects" {
    try cases.expectArgv(&.{
        "--foo.bar",          "3", "--foo.baz",      "4",
        "--foo.quux.quibble", "5", "--foo.quux.o_O", "--beep.boop",
    }, .{},
        \\{"_":[],"foo":{"bar":3,"baz":4,"quux":{"quibble":5,"o_O":true}},"beep":{"boop":true}}
    );
}
