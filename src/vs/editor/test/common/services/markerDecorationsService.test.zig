// Port of `src/vs/editor/test/common/services/markerDecorationsService.test.ts`.
//
// Standalone fixtures exercise both explicit registration and the window
// model service's initial enumeration and add/remove event sequence.

const std = @import("std");
const TestModel = @import("../port/testSupport.zig").TestModel;
const markers = @import("../../../../platform/markers/common/markers.zig");
const MarkerService = @import("../../../../platform/markers/common/markerService.zig").MarkerService;
const decorations_mod = @import("../../../common/services/markerDecorationsService.zig");
const MarkerDecorationsService = decorations_mod.MarkerDecorationsService;
const Range = @import("../../../common/core/range.zig").Range;

fn markerData(line: u32, severity: u32) markers.MarkerData {
    return .{
        .message = "problem",
        .severity = severity,
        .start_line_number = line,
        .start_column = 1,
        .end_line_number = line,
        .end_column = 2,
    };
}

test "markerDecorationsService: applies and removes decorations" {
    const allocator = std.testing.allocator;
    var model = try TestModel.init(allocator, "one\ntwo\nthree", "plaintext");
    defer model.deinit();
    var marker_service = MarkerService.init(allocator);
    defer marker_service.deinit();
    var service = try MarkerDecorationsService.init(allocator, &marker_service);
    defer service.deinit();

    try service.registerModel(model.model);
    const resource = try markers.Resource.fromUri(allocator, model.model.uri());
    defer {
        var owned = resource;
        owned.deinit(allocator);
    }

    try marker_service.changeOne("test", resource, &.{
        markerData(1, markers.MarkerSeverity.Error),
        markerData(2, markers.MarkerSeverity.Warning),
    }, null);

    const live = try service.getLiveMarkers(allocator, model.model);
    defer allocator.free(live);
    try std.testing.expectEqual(@as(usize, 2), live.len);

    try marker_service.changeOne("test", resource, &.{}, null);
    const empty = try service.getLiveMarkers(allocator, model.model);
    defer allocator.free(empty);
    try std.testing.expectEqual(@as(usize, 0), empty.len);

    service.unregisterModel(model.model);
}

test "markerDecorationsService: model disposal releases its registration" {
    const allocator = std.testing.allocator;
    var model = try TestModel.init(allocator, "one\ntwo", "plaintext");
    var marker_service = MarkerService.init(allocator);
    defer marker_service.deinit();
    var service = try MarkerDecorationsService.init(allocator, &marker_service);
    defer service.deinit();
    try service.registerModel(model.model);
    const resource = try markers.Resource.fromUri(allocator, model.model.uri());
    defer {
        var owned = resource;
        owned.deinit(allocator);
    }
    try marker_service.changeOne("test", resource, &.{markerData(1, markers.MarkerSeverity.Error)}, null);
    try std.testing.expectEqual(@as(usize, 1), service.models.items.len);

    model.deinit();
    try std.testing.expectEqual(@as(usize, 0), service.models.items.len);
}

test "markerDecorationsService: limit and suppression" {
    const allocator = std.testing.allocator;
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(allocator);
    for (0..5100) |_| try text.appendSlice(allocator, "value\n");
    var model = try TestModel.init(allocator, text.items, "plaintext");
    defer model.deinit();
    var marker_service = MarkerService.init(allocator);
    defer marker_service.deinit();
    var service = try MarkerDecorationsService.init(allocator, &marker_service);
    defer service.deinit();
    try service.registerModel(model.model);

    const resource = try markers.Resource.fromUri(allocator, model.model.uri());
    defer {
        var owned = resource;
        owned.deinit(allocator);
    }
    const data = try allocator.alloc(markers.MarkerData, 5001);
    defer allocator.free(data);
    for (data, 0..) |*item, index| {
        item.* = markerData(@intCast(index + 1), markers.MarkerSeverity.Error);
    }
    try marker_service.changeOne("test", resource, data, null);
    const live = try service.getLiveMarkers(allocator, model.model);
    defer allocator.free(live);
    try std.testing.expectEqual(@as(usize, 5000), live.len);

    const suppression = try service.addMarkerSuppression(model.model, Range.init(1, 1, 100, 2));
    const suppressed = try service.getLiveMarkers(allocator, model.model);
    defer allocator.free(suppressed);
    try std.testing.expectEqual(@as(usize, 4900), suppressed.len);
    suppression.dispose();

    const restored = try service.getLiveMarkers(allocator, model.model);
    defer allocator.free(restored);
    try std.testing.expectEqual(@as(usize, 5000), restored.len);
}

test "markerDecorationsService: initialize existing models and clear transient diagnostics on removal" {
    const a = std.testing.allocator;
    const resolved = @import("../../../common/services/resolverService.zig");
    const Model = resolved.IResolvedTextEditorModel;
    const Emitter = @import("../../../../base/common/event.zig").Emitter;
    const Fixture = struct {
        model: Model,
        fn get(_: *anyopaque, _: std.Uri) ?Model {
            return null;
        }
        fn list(context: *anyopaque, allocator: std.mem.Allocator) ![]Model {
            const self: *@This() = @ptrCast(@alignCast(context));
            return allocator.dupe(Model, &.{self.model});
        }
    };
    var model = try TestModel.init(a, "one", "plaintext");
    defer model.deinit();
    var marker_service = MarkerService.init(a);
    defer marker_service.deinit();
    var resource = try markers.Resource.fromUri(a, model.model.uri());
    defer resource.deinit(a);
    try marker_service.changeOne("test", resource, &.{markerData(1, markers.MarkerSeverity.Error)}, null);
    var added = Emitter(Model).init(a);
    defer added.deinit();
    var removed = Emitter(Model).init(a);
    defer removed.deinit();
    var fixture = Fixture{ .model = .{ .textEditorModel = model.model, .onWillDispose = &model.model._onWillDispose, .readonly = false } };
    {
        const service = try MarkerDecorationsService.init(a, &marker_service);
        defer service.deinit();
        try service.bindModels(.{ .context = &fixture, .get_model = Fixture.get, .get_models = Fixture.list, .on_model_added = &added, .on_model_removed = &removed });
        const live = try service.getLiveMarkers(a, model.model);
        defer a.free(live);
        try std.testing.expectEqual(1, live.len);
        try removed.fire(fixture.model);
        const empty = try service.getLiveMarkers(a, model.model);
        defer a.free(empty);
        try std.testing.expectEqual(0, empty.len);
        const remaining = try marker_service.read(a, .{ .resource = resource });
        defer a.free(remaining);
        try std.testing.expectEqual(0, remaining.len);
        try marker_service.changeOne("test", resource, &.{markerData(1, markers.MarkerSeverity.Warning)}, null);
        try added.fire(fixture.model);
        const restored = try service.getLiveMarkers(a, model.model);
        defer a.free(restored);
        try std.testing.expectEqual(1, restored.len);
    }
    try std.testing.expectEqual(0, added.listenerCount());
    try std.testing.expectEqual(0, removed.listenerCount());
}
