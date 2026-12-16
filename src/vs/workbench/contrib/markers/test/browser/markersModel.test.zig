// Port of the behavior cases in
// `src/vs/workbench/contrib/markers/test/browser/markersModel.test.ts`.
//
// Related-information and `toString` cases are omitted because the terminal
// platform marker has no related information and the model borrows service
// records instead of owning copies.

const std = @import("std");
const markers = @import("../../../../../platform/markers/common/markers.zig");
const MarkerService = @import("../../../../../platform/markers/common/markerService.zig").MarkerService;
const model_mod = @import("../../browser/markersModel.zig");
const MarkersModel = model_mod.MarkersModel;

test "markersModel: reset clears resources and total" {
    const allocator = std.testing.allocator;
    var service = MarkerService.init(allocator);
    defer service.deinit();
    try service.changeOne("owner", .{ .scheme = "file", .path = "/a.zig" }, &.{
        .{ .message = "one", .severity = markers.MarkerSeverity.Error },
    }, null);
    try service.changeOne("owner", .{ .scheme = "file", .path = "/b.zig" }, &.{
        .{ .message = "two", .severity = markers.MarkerSeverity.Warning },
    }, null);

    var model = MarkersModel.init(allocator);
    defer model.deinit();
    try model.refresh(&service);
    try std.testing.expectEqual(@as(usize, 2), model.total());
    try std.testing.expectEqual(@as(usize, 2), model.resourceMarkers().len);

    model.reset();
    try std.testing.expectEqual(@as(usize, 0), model.total());
    try std.testing.expectEqual(@as(usize, 0), model.resourceMarkers().len);
}

test "markersModel: resources sort by severity then path" {
    const allocator = std.testing.allocator;
    var service = MarkerService.init(allocator);
    defer service.deinit();
    try service.changeOne("owner", .{ .scheme = "file", .path = "/warn.zig" }, &.{
        .{ .message = "w", .severity = markers.MarkerSeverity.Warning },
    }, null);
    try service.changeOne("owner", .{ .scheme = "file", .path = "/error.zig" }, &.{
        .{ .message = "e", .severity = markers.MarkerSeverity.Error },
    }, null);
    try service.changeOne("owner", .{ .scheme = "file", .path = "/a-warn.zig" }, &.{
        .{ .message = "w2", .severity = markers.MarkerSeverity.Warning },
    }, null);

    var model = MarkersModel.init(allocator);
    defer model.deinit();
    try model.refresh(&service);
    const resources = model.resourceMarkers();
    try std.testing.expectEqualStrings("/error.zig", resources[0].path);
    try std.testing.expectEqualStrings("/a-warn.zig", resources[1].path);
    try std.testing.expectEqualStrings("/warn.zig", resources[2].path);
}

test "markersModel: unsupported schemes are skipped" {
    const allocator = std.testing.allocator;
    var service = MarkerService.init(allocator);
    defer service.deinit();
    try service.changeOne("owner", .{ .scheme = "inmemory", .path = "/x.zig" }, &.{
        .{ .message = "hidden", .severity = markers.MarkerSeverity.Error },
    }, null);

    var model = MarkersModel.init(allocator);
    defer model.deinit();
    try model.refresh(&service);
    try std.testing.expectEqual(@as(usize, 0), model.total());
}

test "markersModel: table item metadata and MarkersViewModel state" {
    const allocator = std.testing.allocator;
    var service = MarkerService.init(allocator);
    defer service.deinit();
    try service.changeOne("owner", .{ .scheme = "file", .path = "/a.zig" }, &.{
        .{ .severity = markers.MarkerSeverity.Error, .message = "broken", .source = "lint" },
    }, null);
    var model = MarkersModel.init(allocator);
    defer model.deinit();
    try model.refresh(&service);
    const marker = model.resourceMarkers()[0].markers.items[0];

    var item = model_mod.MarkerTableItem.init(marker);
    defer item.deinit(allocator);
    item.message_matches = try @import("../../../../../base/common/filters.zig").matchesFuzzy(allocator, "brok", marker.message) orelse &.{};
    try std.testing.expect(item.message_matches.len > 0);

    var keys = @import("../../../../../platform/contextkey/common/contextkey.zig").ContextKeyService.init(allocator);
    defer keys.deinit();
    const MarkersViewModel = @import("../../browser/markersTreeViewer.zig").MarkersViewModel;
    var view_model = MarkersViewModel.init(allocator, try MarkersViewModel.bindViewMode(keys.interface()));
    defer view_model.deinit();
    const first = try view_model.add(marker);
    try std.testing.expect(try view_model.add(marker) == first);
    first.quick_fix_action.setQuickFixes(&.{ "Fix one", "Fix two" });
    first.quick_fix_action.autoFixable(true);
    try std.testing.expect(first.quick_fix_action.enabled);
    try std.testing.expect(first.quick_fix_action.auto_fixable);
    try std.testing.expectEqual(@as(usize, 2), first.quick_fix_action.quick_fixes.len);
    first.quick_fix_action.setQuickFixes(&.{});
    try std.testing.expect(!first.quick_fix_action.enabled);

    view_model.setMultiline(false);
    try std.testing.expect(!first.multiline);
    const Observer = struct {
        key: @import("../../../../../platform/contextkey/common/contextkey.zig").IContextKey,
        calls: usize = 0,
        previous_tree: bool = false,
        fn changed(mode: @import("../../common/markers.zig").MarkersViewMode, self: *@This()) !void {
            self.calls += 1;
            self.previous_tree = mode == .table and std.mem.eql(u8, "tree", self.key.get().string);
        }
    };
    var observer = Observer{ .key = view_model.view_mode_key };
    _ = try view_model.on_did_change_view_mode.listen(&observer, Observer.changed);
    try std.testing.expect(view_model.setViewMode(.table));
    try std.testing.expect(observer.previous_tree);
    try std.testing.expectEqualStrings("table", view_model.view_mode_key.get().string);
    try std.testing.expect(!view_model.setViewMode(.table));
    try std.testing.expectEqual(1, observer.calls);
    try std.testing.expectEqual(@import("../../common/markers.zig").MarkersViewMode.table, view_model.view_mode);
    view_model.remove(marker);
    try std.testing.expect(view_model.get(marker) == null);
}

test "markersModel: borrowed marker URI preserves the model identity" {
    const uri_util = @import("../../../../../base/common/stdUri.zig");
    const a = std.testing.allocator;
    for ([_][]const u8{ "git://repo/a%20b%23.ts?revision=1#changed", "file:///C:/dir/file%20name.txt", "file://server/share/a.txt" }) |raw| {
        const uri = try std.Uri.parse(raw);
        var resource = try markers.Resource.fromUri(a, uri);
        defer resource.deinit(a);
        const original = try uri_util.resourceKey(a, uri);
        defer a.free(original);
        const borrowed = try uri_util.resourceKey(a, resource.toUri());
        defer a.free(borrowed);
        try std.testing.expectEqualStrings(original, borrowed);
    }
}
