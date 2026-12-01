// Port of `test/unknown.js` from minimist 1.2.8.
//
// The JavaScript tests record calls in a closure array. The port uses the
// context-carrying `unknown_context` option so the recorder owns that state.
const std = @import("std");
const minimist = @import("minimist");
const cases = @import("cases.zig");

const alias_h = minimist.Options{
    .alias = &.{.{ .name = "h", .aliases = &.{"herp"} }},
};

test "boolean and alias is not unknown" {
    var recorder = cases.UnknownRecorder.init(std.testing.allocator, false);
    defer recorder.deinit();

    var options = alias_h;
    options.boolean = &.{"h"};
    options.unknown_context = recorder.unknown();

    {
        var parsed = try minimist.parse(std.testing.allocator, &.{ "-h", "true", "--derp", "true" }, options);
        defer parsed.deinit();
        try cases.expectValue("aliased", parsed.value(),
            \\{"_":[],"h":true,"herp":true}
        );
    }
    {
        var parsed = try minimist.parse(std.testing.allocator, &.{ "--herp", "true", "-d", "true" }, options);
        defer parsed.deinit();
        try cases.expectValue("regular", parsed.value(),
            \\{"_":[],"h":true,"herp":true}
        );
    }

    try recorder.expectCalls(&.{ "--derp", "-d" });
}

test "flag boolean true any double hyphen argument is not unknown" {
    var recorder = cases.UnknownRecorder.init(std.testing.allocator, false);
    defer recorder.deinit();

    var options = minimist.Options{ .all_boolean = true };
    options.unknown_context = recorder.unknown();

    var parsed = try minimist.parse(
        std.testing.allocator,
        &.{ "--honk", "--tacos=good", "cow", "-p", "55" },
        options,
    );
    defer parsed.deinit();

    try recorder.expectCalls(&.{ "--tacos=good", "cow", "-p" });
    try cases.expectValue("all bool", parsed.value(),
        \\{"_":[],"honk":true}
    );
}

test "string and alias is not unknown" {
    var recorder = cases.UnknownRecorder.init(std.testing.allocator, false);
    defer recorder.deinit();

    var options = alias_h;
    options.string = &.{"h"};
    options.unknown_context = recorder.unknown();

    {
        var parsed = try minimist.parse(std.testing.allocator, &.{ "-h", "hello", "--derp", "goodbye" }, options);
        defer parsed.deinit();
        try cases.expectValue("aliased", parsed.value(),
            \\{"_":[],"h":"hello","herp":"hello"}
        );
    }
    {
        var parsed = try minimist.parse(std.testing.allocator, &.{ "--herp", "hello", "-d", "moon" }, options);
        defer parsed.deinit();
        try cases.expectValue("regular", parsed.value(),
            \\{"_":[],"herp":"hello","h":"hello"}
        );
    }

    try recorder.expectCalls(&.{ "--derp", "-d" });
}

test "default and alias is not unknown" {
    var recorder = cases.UnknownRecorder.init(std.testing.allocator, false);
    defer recorder.deinit();

    var options = alias_h;
    options.default = &.{.{ .key = "h", .value = .{ .string = "bar" } }};
    options.unknown_context = recorder.unknown();

    {
        var parsed = try minimist.parse(std.testing.allocator, &.{ "-h", "hello" }, options);
        defer parsed.deinit();
        try cases.expectValue("aliased", parsed.value(),
            \\{"_":[],"h":"hello","herp":"hello"}
        );
    }
    {
        var parsed = try minimist.parse(std.testing.allocator, &.{ "--herp", "hello" }, options);
        defer parsed.deinit();
        try cases.expectValue("regular", parsed.value(),
            \\{"_":[],"herp":"hello","h":"hello"}
        );
    }

    try recorder.expectCalls(&.{});
}

test "value following -- is not unknown" {
    var recorder = cases.UnknownRecorder.init(std.testing.allocator, false);
    defer recorder.deinit();

    var options = minimist.Options{ .double_dash = true };
    options.unknown_context = recorder.unknown();

    var parsed = try minimist.parse(
        std.testing.allocator,
        &.{ "--bad", "--", "good", "arg" },
        options,
    );
    defer parsed.deinit();

    try recorder.expectCalls(&.{"--bad"});
    try cases.expectValue("after --", parsed.value(),
        \\{"_":[],"--":["good","arg"]}
    );
}
