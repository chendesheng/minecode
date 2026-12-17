// Tests of the portable `markersFilterOptions.zig` port.

const std = @import("std");
const markers = @import("../../../../../platform/markers/common/markers.zig");
const MarkerService = @import("../../../../../platform/markers/common/markerService.zig").MarkerService;
const model_mod = @import("../../browser/markersModel.zig");
const filter_mod = @import("../../browser/markersFilterOptions.zig");
const FilterOptions = filter_mod.FilterOptions;

test "markersFilterOptions: parses source filters and remaining text" {
    const allocator = std.testing.allocator;
    var include = try FilterOptions.init(allocator, "@source:ts error", true, true, true);
    defer include.deinit();
    try std.testing.expectEqual(@as(usize, 1), include.include_source_filters.len);
    try std.testing.expectEqualStrings("ts", include.include_source_filters[0]);
    try std.testing.expectEqualStrings("error", include.text_filter.text);
    try std.testing.expect(!include.text_filter.negate);

    var exclude = try FilterOptions.init(allocator, "!@source:eslint foo !@source:ts", true, true, true);
    defer exclude.deinit();
    try std.testing.expectEqual(@as(usize, 2), exclude.exclude_source_filters.len);
    try std.testing.expectEqualStrings("eslint", exclude.exclude_source_filters[0]);
    try std.testing.expectEqualStrings("ts", exclude.exclude_source_filters[1]);
    try std.testing.expectEqualStrings("foo", exclude.text_filter.text);

    var quoted = try FilterOptions.init(allocator, "foo @source:\"hello world\" bar", true, true, true);
    defer quoted.deinit();
    try std.testing.expectEqualStrings("hello world", quoted.include_source_filters[0]);
    try std.testing.expectEqualStrings("foo bar", quoted.text_filter.text);

    var negated_text = try FilterOptions.init(allocator, "!needle", true, true, true);
    defer negated_text.deinit();
    try std.testing.expect(negated_text.text_filter.negate);
    try std.testing.expectEqualStrings("needle", negated_text.text_filter.text);
}

test "markersFilterOptions: severity, source and text metadata filtering" {
    const allocator = std.testing.allocator;
    var service = MarkerService.init(allocator);
    defer service.deinit();
    try service.changeOne("owner", .{ .scheme = "file", .path = "/src/app.ts" }, &.{
        .{
            .severity = markers.MarkerSeverity.Error,
            .message = "Unexpected foo",
            .source = "eslint",
            .code = "no-foo",
            .start_line_number = 1,
        },
    }, null);
    try service.changeOne("owner", .{ .scheme = "file", .path = "/src/other.zig" }, &.{
        .{ .severity = markers.MarkerSeverity.Warning, .message = "bar", .source = "ts" },
    }, null);
    try service.changeOne("owner", .{ .scheme = "file", .path = "/src/hidden.ts" }, &.{
        .{ .severity = markers.MarkerSeverity.Info, .message = "foo hidden", .source = "eslint" },
    }, null);

    var model = model_mod.MarkersModel.init(allocator);
    defer model.deinit();
    try model.refresh(&service);

    var text_filter = try FilterOptions.init(allocator, "foo", true, true, true);
    defer text_filter.deinit();
    const text_items = try text_filter.filterMarkers(allocator, model.resourceMarkers(), .{ .table = null });
    defer {
        for (text_items) |*item| item.deinit(allocator);
        allocator.free(text_items);
    }
    try std.testing.expectEqual(@as(usize, 2), text_items.len);
    var saw_code = false;
    var saw_message = false;
    for (text_items) |item| {
        if (item.code_matches.len > 0) saw_code = true;
        if (item.message_matches.len > 0) saw_message = true;
    }
    try std.testing.expect(saw_code);
    try std.testing.expect(saw_message);

    var source_filter = try FilterOptions.init(allocator, "@source:ts", true, true, true);
    defer source_filter.deinit();
    const source_items = try source_filter.filterMarkers(allocator, model.resourceMarkers(), .{ .table = null });
    defer {
        for (source_items) |*item| item.deinit(allocator);
        allocator.free(source_items);
    }
    try std.testing.expectEqual(@as(usize, 1), source_items.len);
    try std.testing.expectEqualStrings("bar", source_items[0].marker.message);

    var warning_filter = try FilterOptions.init(allocator, "", true, false, false);
    defer warning_filter.deinit();
    const warning_items = try warning_filter.filterMarkers(allocator, model.resourceMarkers(), .{ .table = null });
    defer allocator.free(warning_items);
    try std.testing.expectEqual(@as(usize, 1), warning_items.len);
    try std.testing.expectEqualStrings("bar", warning_items[0].marker.message);

    var include_filter = try FilterOptions.init(allocator, "*.ts", false, false, false);
    defer include_filter.deinit();
    const include_items = try include_filter.filterMarkers(allocator, model.resourceMarkers(), .{ .table = null });
    defer {
        for (include_items) |*item| item.deinit(allocator);
        allocator.free(include_items);
    }
    try std.testing.expectEqual(@as(usize, 2), include_items.len);

    var parsed_exclude = try std.json.parseFromSlice(std.json.Value, allocator, "{\"**/hidden.ts\":true}", .{});
    defer parsed_exclude.deinit();
    var files_exclude_filter = try FilterOptions.initWithFilesExclude(allocator, "", true, true, true, &parsed_exclude.value);
    defer files_exclude_filter.deinit();
    const files_exclude_items = try files_exclude_filter.filterMarkers(allocator, model.resourceMarkers(), .{ .table = null });
    defer {
        for (files_exclude_items) |*item| item.deinit(allocator);
        allocator.free(files_exclude_items);
    }
    try std.testing.expectEqual(@as(usize, 2), files_exclude_items.len);
    for (files_exclude_items) |item| try std.testing.expect(!std.mem.eql(u8, item.marker.resource.path, "/src/hidden.ts"));
}

test "markersFilterOptions: files.exclude select per-root config and sibling clauses" {
    const allocator = std.testing.allocator;

    var root_value = try std.json.parseFromSlice(std.json.Value, allocator, "{\"*.ts\":true}", .{});
    defer root_value.deinit();
    var child_value = try std.json.parseFromSlice(std.json.Value, allocator, "{}", .{});
    defer child_value.deinit();
    var roots = [_]filter_mod.FilesExcludeRoot{
        .{ .root = "/src", .value = &root_value.value },
        .{ .root = "/src/app.ts", .value = &child_value.value },
    };
    var root_options = try FilterOptions.initWithFilesExcludeRoots(allocator, "", true, true, true, null, &roots, null);
    defer root_options.deinit();
    try std.testing.expect(root_options.matchesFilesExcludePath("/src/hidden.ts"));
    try std.testing.expect(!root_options.matchesFilesExcludePath("/src/app.ts"));

    var sibling_value = try std.json.parseFromSlice(std.json.Value, allocator, "{\"*.js\":{\"when\":\"$(basename).ts\"}}", .{});
    defer sibling_value.deinit();
    var sibling_state = SiblingState{ .exists = true };
    const sibling_query = filter_mod.SiblingQuery{ .context = &sibling_state, .callback = SiblingState.callback };
    const sibling_roots = [_]filter_mod.FilesExcludeRoot{.{ .root = "/src", .value = &sibling_value.value }};
    var sibling_options = try FilterOptions.initWithFilesExcludeRoots(allocator, "", true, true, true, null, &sibling_roots, sibling_query);
    defer sibling_options.deinit();
    try std.testing.expect(sibling_options.matchesFilesExcludePath("/src/drop.js"));
    try std.testing.expectEqual(@as(usize, 1), sibling_state.calls);
    sibling_state.exists = false;
    try std.testing.expect(!sibling_options.matchesFilesExcludePath("/src/drop.js"));
    try std.testing.expectEqual(@as(usize, 2), sibling_state.calls);
}

const SiblingState = struct {
    exists: bool,
    calls: usize = 0,

    fn callback(context: *anyopaque, path: []const u8, name: []const u8) bool {
        const self: *SiblingState = @ptrCast(@alignCast(context));
        self.calls += 1;
        return self.exists and std.mem.eql(u8, path, "/src/drop.js") and std.mem.eql(u8, name, "drop.ts");
    }
};
