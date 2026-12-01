// Port of `test/proto.js` from minimist 1.2.8.
//
// Zig has no prototype chain and this port never writes an `__proto__` or
// `constructor` path segment. The upstream assertions such as
// `t.equal({}.x, undefined)` therefore cannot exist here; the whole parsed
// tree below is the observable result. Upstream's `setKey` also stops at the
// dangerous segment and keeps any objects created before it, which is why the
// expected JSON trees match the JavaScript release exactly (see
// `test/reference/cases.json`, generated from minimist 1.2.8).
const std = @import("std");
const minimist = @import("minimist");
const cases = @import("cases.zig");

test "proto pollution" {
    var parsed = try minimist.parse(std.testing.allocator, &.{ "--__proto__.x", "123" }, .{});
    defer parsed.deinit();
    try cases.expectValue("proto pollution", parsed.value(),
        \\{"_":[]}
    );
    try std.testing.expect(parsed.get("x") == null);
}

test "proto pollution (array)" {
    var parsed = try minimist.parse(std.testing.allocator, &.{ "--x", "4", "--x", "5", "--x.__proto__.z", "789" }, .{});
    defer parsed.deinit();
    try cases.expectValue("proto pollution array", parsed.value(),
        \\{"_":[],"x":[4,5]}
    );
    try std.testing.expect(parsed.get("z") == null);
    try std.testing.expect(parsed.get("x").?.get("z") == null);
}

test "proto pollution (number)" {
    var parsed = try minimist.parse(std.testing.allocator, &.{ "--x", "5", "--x.__proto__.z", "100" }, .{});
    defer parsed.deinit();
    try cases.expectValue("proto pollution number", parsed.value(),
        \\{"_":[],"x":5}
    );
    try std.testing.expect(parsed.get("x").?.get("z") == null);
}

test "proto pollution (string)" {
    var parsed = try minimist.parse(std.testing.allocator, &.{ "--x", "abc", "--x.__proto__.z", "def" }, .{});
    defer parsed.deinit();
    try cases.expectValue("proto pollution string", parsed.value(),
        \\{"_":[],"x":"abc"}
    );
    try std.testing.expect(parsed.get("x").?.get("z") == null);
}

test "proto pollution (constructor)" {
    var parsed = try minimist.parse(std.testing.allocator, &.{ "--constructor.prototype.y", "123" }, .{});
    defer parsed.deinit();
    try cases.expectValue("proto pollution constructor", parsed.value(),
        \\{"_":[]}
    );
    try std.testing.expect(parsed.get("y") == null);
}

test "proto pollution (constructor function)" {
    var parsed = try minimist.parse(std.testing.allocator, &.{ "--_.concat.constructor.prototype.y", "123" }, .{});
    defer parsed.deinit();
    try cases.expectValue("proto pollution constructor function", parsed.value(),
        \\{"_":[]}
    );
    try std.testing.expect(parsed.get("y") == null);
}

test "proto pollution (constructor function) snyk" {
    var parsed = try minimist.parse(
        std.testing.allocator,
        &.{ "--_.constructor.constructor.prototype.foo", "bar" },
        .{},
    );
    defer parsed.deinit();
    try cases.expectValue("proto pollution constructor snyk", parsed.value(),
        \\{"_":[]}
    );
    try std.testing.expect(parsed.get("y") == null);
    try std.testing.expect(parsed.get("foo") == null);
}
