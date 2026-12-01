// Port of `test/bool.js` from minimist 1.2.8.
const minimist = @import("minimist");
const cases = @import("cases.zig");

test "flag boolean default false" {
    try cases.expectArgv(&.{"moo"}, .{
        .boolean = &.{ "t", "verbose" },
        .default = &.{
            .{ .key = "verbose", .value = .{ .boolean = false } },
            .{ .key = "t", .value = .{ .boolean = false } },
        },
    },
        \\{"verbose":false,"t":false,"_":["moo"]}
    );
}

test "boolean groups" {
    try cases.expectArgv(&.{ "-x", "-z", "one", "two", "three" }, .{ .boolean = &.{ "x", "y", "z" } },
        \\{"x":true,"y":false,"z":true,"_":["one","two","three"]}
    );
}

test "boolean and alias with chainable api" {
    const aliased = &.{ "-h", "derp" };
    const regular = &.{ "--herp", "derp" };
    const options: minimist.Options = .{
        .boolean = &.{"herp"},
        .alias = &.{.{ .name = "h", .aliases = &.{"herp"} }},
    };
    try cases.expectArgv(aliased, options,
        \\{"herp":true,"h":true,"_":["derp"]}
    );
    try cases.expectArgv(regular, options,
        \\{"herp":true,"h":true,"_":["derp"]}
    );
}

test "boolean and alias with options hash" {
    const options: minimist.Options = .{
        .alias = &.{.{ .name = "h", .aliases = &.{"herp"} }},
        .boolean = &.{"herp"},
    };
    try cases.expectArgv(&.{ "-h", "derp" }, options,
        \\{"herp":true,"h":true,"_":["derp"]}
    );
    try cases.expectArgv(&.{ "--herp", "derp" }, options,
        \\{"herp":true,"h":true,"_":["derp"]}
    );
}

test "boolean and alias array with options hash" {
    const options: minimist.Options = .{
        .alias = &.{.{ .name = "h", .aliases = &.{ "herp", "harp" } }},
        .boolean = &.{"h"},
    };
    const expected =
        \\{"harp":true,"herp":true,"h":true,"_":["derp"]}
    ;
    try cases.expectArgv(&.{ "-h", "derp" }, options, expected);
    try cases.expectArgv(&.{ "--herp", "derp" }, options, expected);
    try cases.expectArgv(&.{ "--harp", "derp" }, options, expected);
}

test "boolean and alias using explicit true" {
    const options: minimist.Options = .{
        .alias = &.{.{ .name = "h", .aliases = &.{"herp"} }},
        .boolean = &.{"h"},
    };
    try cases.expectArgv(&.{ "-h", "true" }, options,
        \\{"herp":true,"h":true,"_":[]}
    );
    try cases.expectArgv(&.{ "--herp", "true" }, options,
        \\{"herp":true,"h":true,"_":[]}
    );
}

test "boolean and --x=true" {
    try cases.expectArgv(&.{ "--boool", "--other=true" }, .{ .boolean = &.{"boool"} },
        \\{"boool":true,"other":"true","_":[]}
    );
    try cases.expectArgv(&.{ "--boool", "--other=false" }, .{ .boolean = &.{"boool"} },
        \\{"boool":true,"other":"false","_":[]}
    );
}

test "boolean --boool=true" {
    try cases.expectArgv(&.{"--boool=true"}, .{
        .default = &.{.{ .key = "boool", .value = .{ .boolean = false } }},
        .boolean = &.{"boool"},
    },
        \\{"boool":true,"_":[]}
    );
}

test "boolean --boool=false" {
    try cases.expectArgv(&.{"--boool=false"}, .{
        .default = &.{.{ .key = "boool", .value = .{ .boolean = true } }},
        .boolean = &.{"boool"},
    },
        \\{"boool":false,"_":[]}
    );
}

test "boolean using something similar to true" {
    try cases.expectArgv(&.{ "-h", "true.txt" }, .{ .boolean = &.{"h"} },
        \\{"h":true,"_":["true.txt"]}
    );
}
