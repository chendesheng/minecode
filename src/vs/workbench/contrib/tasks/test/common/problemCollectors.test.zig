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
    const task = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), "{\"name\":\"test\",\"problemMatchers\":[\"$msCompile\"]}", .{});
    var first = (try Collector.forTask(a, &service, task, &.{})).?;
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
    var second = (try Collector.forTask(a, &service, task, &.{})).?;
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

test "StartStopProblemCollector: multi-line matcher consumes grouped lines" {
    const a = std.testing.allocator;
    var service = MarkerService.init(a);
    defer service.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const task = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(),
        \\{"name":"test","source":{"scope":{"path":"/workspace"}},
        \\ "problemMatchers":[{"owner":"multi","pattern":[
        \\   {"regexp":"^File: (.+)$","file":1},
        \\   {"regexp":"^Line: (\\d+):(\\d+): (warning|error): (.+)$","line":1,"column":2,"severity":3,"message":4}]}]}
    , .{});
    var collector = (try Collector.forTask(a, &service, task, &.{})).?;
    defer collector.deinit();
    try collector.processLine("File: src/app.zig");
    try collector.processLine("Line: 9:4: error: grouped failure");
    try collector.done();
    const results = try service.read(a, .{ .owner = "multi" });
    defer a.free(results);
    try std.testing.expectEqual(@as(usize, 1), results.len);
    try std.testing.expectEqualStrings("grouped failure", results[0].message);
    try std.testing.expectEqual(@as(u32, 9), results[0].start_line_number);
    try std.testing.expectEqual(@as(u32, 4), results[0].start_column);
}

test "StartStopProblemCollector: background patterns toggle processing state" {
    const a = std.testing.allocator;
    var service = MarkerService.init(a);
    defer service.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const task = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(),
        \\{"name":"test","source":{"scope":{"path":"/workspace"}},
        \\ "problemMatchers":[{"owner":"watch",
        \\   "pattern":{"regexp":"^(.+?):(\\d+): (.+)$","file":1,"line":2,"message":3},
        \\   "background":{"beginsPattern":"^Starting compilation","endsPattern":"^Finished compilation"}}]}
    , .{});
    const State = struct {
        events: [4]bool = undefined,
        len: usize = 0,
        fn change(context: ?*anyopaque, active: bool) void {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            self.events[self.len] = active;
            self.len += 1;
        }
    };
    var state: State = .{};
    var collector = (try Collector.forTask(a, &service, task, &.{})).?;
    defer collector.deinit();
    collector.state_context = &state;
    collector.on_state_change = State.change;
    try collector.processLine("Starting compilation in watch mode...");
    try std.testing.expect(collector.backgroundActive());
    try collector.processLine("Finished compilation with 1 error.");
    try std.testing.expect(!collector.backgroundActive());
    try std.testing.expectEqual(@as(usize, 2), state.len);
    try std.testing.expect(state.events[0]);
    try std.testing.expect(!state.events[1]);
    try collector.processLine("src/app.zig:3: watch issue");
    try collector.done();
    const results = try service.read(a, .{ .owner = "watch" });
    defer a.free(results);
    try std.testing.expectEqual(@as(usize, 1), results.len);
    try std.testing.expectEqualStrings("watch issue", results[0].message);
}

test "StartStopProblemCollector: applyTo openDocuments filters closed resources" {
    const a = std.testing.allocator;
    var service = MarkerService.init(a);
    defer service.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const task = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(),
        \\{"name":"test","source":{"scope":{"path":"/workspace"}},
        \\ "problemMatchers":[{"owner":"filtered","applyTo":"openDocuments",
        \\   "pattern":{"regexp":"^(.+?):(\\d+): (.+)$","file":1,"line":2,"message":3}}]}
    , .{});
    const Filter = struct {
        fn isOpen(_: ?*anyopaque, path: []const u8) bool {
            return std.mem.indexOf(u8, path, "open.zig") != null;
        }
    };
    var collector = (try Collector.forTask(a, &service, task, &.{})).?;
    defer collector.deinit();
    collector.resource_open = Filter.isOpen;
    try collector.processLine("/workspace/open.zig:1: visible issue");
    try collector.processLine("/workspace/closed.zig:2: hidden issue");
    try collector.done();
    const results = try service.read(a, .{ .owner = "filtered" });
    defer a.free(results);
    try std.testing.expectEqual(@as(usize, 1), results.len);
    try std.testing.expectEqualStrings("visible issue", results[0].message);
}

test "StartStopProblemCollector: one collector per configured matcher" {
    const a = std.testing.allocator;
    var service = MarkerService.init(a);
    defer service.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const task = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(),
        \\{"name":"test","source":{"scope":{"path":"/workspace"}},"problemMatchers":[
        \\ {"owner":"multi-a","pattern":{"regexp":"^A: (.+?):(\\d+): (.+)$","file":1,"line":2,"message":3}},
        \\ {"owner":"multi-b","pattern":{"regexp":"^B: (.+?):(\\d+): (.+)$","file":1,"line":2,"message":3}}]}
    , .{});
    const collectors = try Collector.collectorsForTask(a, &service, task, &.{});
    defer {
        for (collectors) |*collector| collector.deinit();
        if (collectors.len > 0) a.free(collectors);
    }
    try std.testing.expectEqual(@as(usize, 2), collectors.len);
    for (collectors) |*collector| try collector.processLine(if (std.mem.eql(u8, collector.matcher.owner, "multi-a")) "A: src/a.zig:2: first" else "B: src/b.zig:3: second");
    for (collectors) |*collector| try collector.done();
    const first = try service.read(a, .{ .owner = "multi-a" });
    defer a.free(first);
    const second = try service.read(a, .{ .owner = "multi-b" });
    defer a.free(second);
    try std.testing.expectEqual(@as(usize, 1), first.len);
    try std.testing.expectEqual(@as(usize, 1), second.len);
    try std.testing.expectEqualStrings("first", first[0].message);
    try std.testing.expectEqualStrings("second", second[0].message);
}
