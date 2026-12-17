// Port of the configuration-aware context key cases from
// src/vs/platform/contextkey/test/browser/contextkey.test.ts.
const std = @import("std");
const contextkey = @import("../../common/contextkey.zig");
const ConfigAwareContextValuesContainer = @import("../../browser/contextKeyService.zig").ConfigAwareContextValuesContainer;
const configuration = @import("../../../configuration/common/configuration.zig");
const Emitter = @import("../../../../base/common/event.zig").Emitter;

test "ConfigAwareContextValuesContainer: caches configuration and invalidates affected keys before context event" {
    const allocator = std.testing.allocator;
    const Configuration = struct {
        primary: configuration.Value = .{ .string = "first" },
        other: configuration.Value = .{ .bool = false },
        changes: Emitter(configuration.Change),

        fn get(context: *anyopaque, key: []const u8) ?*const configuration.Value {
            const self: *@This() = @ptrCast(@alignCast(context));
            if (std.mem.eql(u8, key, "editor.primary")) return &self.primary;
            if (std.mem.eql(u8, key, "other")) return &self.other;
            return null;
        }
    };
    var config = Configuration{ .changes = .init(allocator) };
    defer config.changes.deinit();
    var service = contextkey.ContextKeyService.init(allocator);
    defer service.deinit();
    var container = ConfigAwareContextValuesContainer.init(allocator, &service, .{
        .context = &config,
        .get_value = Configuration.get,
        .on_did_change_configuration = &config.changes,
    });
    defer container.deinit();
    try container.registerListeners();
    try std.testing.expectEqualStrings("first", service.getValue("config.editor.primary").string);
    try std.testing.expect(!service.getValue("config.other").boolean);
    config.primary = .{ .string = "second" };
    config.other = .{ .bool = true };
    try std.testing.expectEqualStrings("first", service.getValue("config.editor.primary").string);
    const Observer = struct {
        service: *contextkey.ContextKeyService,
        affected: bool = false,
        fn changed(change: contextkey.ContextKeyChangeEvent, self: *@This()) !void {
            if (!change.affectsSome(&.{"config.editor.primary"})) return;
            self.affected = true;
            try std.testing.expectEqualStrings("second", self.service.getValue("config.editor.primary").string);
        }
    };
    var observer = Observer{ .service = &service };
    const id = try service.onDidChangeContext.listen(&observer, Observer.changed);
    defer service.onDidChangeContext.unlisten(id);
    try config.changes.fire(.{ .source = .USER, .keys = &.{"editor.primary"} });
    try std.testing.expect(observer.affected);
    try std.testing.expect(!service.getValue("config.other").boolean);
    try config.changes.fire(.{ .source = .DEFAULT, .keys = &.{} });
    try std.testing.expect(service.getValue("config.other").boolean);
}

test "ContextKeyService: generated names survive reuse of both callers' buffers" {
    var service = contextkey.ContextKeyService.init(std.testing.allocator);
    defer service.deinit();
    var first = "view.test.visible".*;
    var second = first;
    const key = try service.interface().createKey(&first, .{ .boolean = false });
    const other = try service.interface().createKey(&second, .{ .boolean = false });
    @memset(&first, 'a');
    @memset(&second, 'b');
    key.set(.{ .boolean = true });
    try std.testing.expect(other.get().boolean);
    try std.testing.expect(service.getValue("view.test.visible").boolean);
    other.reset();
    try std.testing.expect(!key.get().boolean);
}

test "ContextKeyService: target ancestry, remount and disposal" {
    const allocator = std.testing.allocator;
    const getContext = @import("../../browser/contextKeyService.zig").getContext;
    var window = try @import("ui").Window.init(allocator, .{ .cols = 10, .rows = 2 });
    defer window.deinit();
    const doc = window.document();
    const parent = try doc.createElement(.div);
    const child = try parent.appendChild(try doc.createElement(.div));
    const leaf = try child.appendChild(try doc.createElement(.div));
    const other = try doc.createElement(.div);
    var root = contextkey.ContextKeyService.init(allocator);
    defer root.deinit();
    _ = try root.createKey("testKey", .{ .number = 1 });
    const outer = try root.interface().createScoped(parent);
    defer outer.deinit();
    outer.setValue("testKey", .{ .number = 2 });
    try std.testing.expectEqual(2, getContext(&root, leaf).getValue("testKey").number);
    try std.testing.expectEqual(1, getContext(&root, other).getValue("testKey").number);
    {
        const inner = try root.interface().createScoped(child);
        defer inner.deinit();
        inner.setValue("testKey", .{ .number = 3 });
        try std.testing.expectEqual(3, getContext(&root, leaf).getValue("testKey").number);
        try std.testing.expectError(error.TargetAlreadyScoped, inner.attachTarget(parent));
        try inner.attachTarget(other);
        try std.testing.expectEqual(2, getContext(&root, leaf).getValue("testKey").number);
        try std.testing.expectEqual(3, getContext(&root, other).getValue("testKey").number);
    }
    try std.testing.expectEqual(1, getContext(&root, other).getValue("testKey").number);
}

test "ContextKeyService: only changed primitive, array and object values fire events" {
    const a = std.testing.allocator;
    var service = contextkey.ContextKeyService.init(a);
    defer service.deinit();
    const key = try service.createKey("testString", .{ .string = "hello" });
    const Counter = struct {
        count: usize = 0,
        fn increment(self: *@This()) !void {
            self.count += 1;
        }
    };
    var counter = Counter{};
    const listener = try service.onDidChangeContext.listenSignal(&counter, Counter.increment);
    defer listener.dispose();
    key.reset();
    key.set(.{ .string = "hello" });
    try std.testing.expectEqual(0, counter.count);
    var buffer = "world".*;
    key.set(.{ .string = &buffer });
    @memset(&buffer, 'x');
    try std.testing.expectEqualStrings("world", key.get().string);
    try std.testing.expectEqual(1, counter.count);
    const values = [_][]const u8{
        "[]",                               "[]",                               "[\"a:b\",\"c:d\"]",                "[\"a:b\",\"c:d\"]", "[\"a:b\",\"d\"]",
        "{\"foo\":[\"bar\"],\"count\":42}", "{\"count\":42,\"foo\":[\"bar\"]}", "{\"count\":43,\"foo\":[\"bar\"]}",
    };
    for (values, [_]usize{ 2, 2, 3, 3, 4, 5, 5, 6 }) |json, expected| {
        var parsed = try std.json.parseFromSlice(std.json.Value, a, json, .{});
        defer parsed.deinit();
        try service.setCustomContext("testValue", parsed.value);
        try std.testing.expectEqual(expected, counter.count);
    }
}

test "ContextKeyService: binding publishes its default once through the service" {
    var service = contextkey.ContextKeyService.init(std.testing.allocator);
    defer service.deinit();
    const Observer = struct {
        count: usize = 0,
        fn change(event: contextkey.ContextKeyChangeEvent, self: *@This()) !void {
            if (event.affectsSome(&.{"show"})) self.count += 1;
        }
    };
    var observer = Observer{};
    const listener = try service.onDidChangeContext.listenDisposable(&observer, Observer.change);
    defer listener.dispose();

    const visible = try service.createKey("show", .{ .boolean = true });
    try std.testing.expectEqual(1, observer.count);
    visible.set(.{ .boolean = true });
    try std.testing.expectEqual(1, observer.count);
    _ = try service.createKey("show", .{ .boolean = false });
    try std.testing.expect(!visible.get().boolean);
    try std.testing.expectEqual(2, observer.count);
}

test "ContextKeyService: input focus follows the window through transitions and disposal" {
    const a = std.testing.allocator;
    var window = try @import("ui").Window.init(a, .{ .cols = 16, .rows = 3 });
    defer window.deinit();
    const doc = window.document();
    const root = try doc.createElement(.div);
    doc.setRoot(root);
    const input = try root.appendChild(try doc.createElement(.input));
    const button = try root.appendChild(try doc.createElement(.button));
    input.setFocusable(true);
    button.setFocusable(true);
    var service = contextkey.ContextKeyService.init(a);
    defer service.deinit();
    try std.testing.expect(input.focus());
    {
        var tracker: @import("../../browser/contextKeyService.zig").InputContextKeys = undefined;
        try tracker.attach(&window, service.interface());
        defer tracker.deinit();
        try std.testing.expect(service.getValue("inputFocus").boolean);
        try std.testing.expect(button.focus());
        try std.testing.expect(!service.getValue("inputFocus").boolean);
        try std.testing.expect(input.focus());
        input.blur();
        try std.testing.expect(!service.getValue("inputFocus").boolean);
    }
    try std.testing.expect(input.focus());
    try std.testing.expect(!service.getValue("inputFocus").boolean);
}
