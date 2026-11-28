// StartStopProblemCollector marker cleanup and deduplication regression.
const std = @import("std");
const MarkerService = @import("../../../../../platform/markers/common/markerService.zig").MarkerService;
const Collector = @import("../../common/problemCollectors.zig").StartStopProblemCollector;

test "StartStopProblemCollector: compiler diagnostics are replaced at the end of the next build" {
    const a = std.testing.allocator;
    var service = MarkerService.init(a);
    defer service.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const task = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), "{\"problemMatchers\":[\"$msCompile\"]}", .{});
    var first = (try Collector.forTask(a, &service, task)).?;
    defer first.deinit();
    const path = if (@import("builtin").os.tag == .windows) "C:\\workspace\\app.cs" else "/workspace/app.cs";
    const line = try std.fmt.allocPrint(arena.allocator(), "{s}(5,10): error CS1001: Sample message", .{path});
    try first.processLine(line);
    try first.processLine(line);
    try first.done();
    const results = try service.read(a, .{ .owner = "msCompile" });
    defer a.free(results);
    try std.testing.expectEqual(@as(usize, 1), results.len);
    try std.testing.expectEqualStrings("CS1001", results[0].code.?);
    try service.changeOne("language-server", .{ .scheme = "file", .path = path }, &.{.{ .message = "other diagnostic" }}, null);
    var second = (try Collector.forTask(a, &service, task)).?;
    defer second.deinit();
    const concurrent_path = if (@import("builtin").os.tag == .windows) "C:\\workspace\\other.cs" else "/workspace/other.cs";
    try service.changeOne("msCompile", .{ .scheme = "file", .path = concurrent_path }, &.{.{ .message = "concurrent build diagnostic" }}, null);
    try second.done();
    const cleared = try service.read(a, .{});
    defer a.free(cleared);
    try std.testing.expectEqual(@as(usize, 2), cleared.len);
    var language_preserved = false;
    var concurrent_preserved = false;
    for (cleared) |marker| {
        if (std.mem.eql(u8, marker.owner, "language-server")) language_preserved = true;
        if (std.mem.eql(u8, marker.message, "concurrent build diagnostic")) concurrent_preserved = true;
    }
    try std.testing.expect(language_preserved and concurrent_preserved);
}
