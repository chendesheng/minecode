// Adapted hierarchy and lifecycle cases from
// `src/vs/workbench/contrib/search/test/browser/searchResult.test.ts`.
// Notebook and AI variants are not ported.

const std = @import("std");
const search = @import("../../../../services/search/common/search.zig");
const tree = @import("../../browser/searchTreeModel/searchTreeCommon.zig");

test "SearchResult: adds and removes file matches" {
    const allocator = std.testing.allocator;
    var query = try search.TextQuery.init(allocator, "foo", &.{"/root"}, "", "", &.{});
    defer query.deinit();
    const result = try tree.SearchResult.create(allocator, std.testing.io);
    defer result.deinit();
    result.setQuery(&query);

    const ranges = [_]search.SearchRange{search.SearchRange.init(0, 0, 0, 3)};
    const raw = try search.TextSearchMatch.init(allocator, "foo", &ranges, .{ .match_lines = 1, .chars_per_line = 1000 });
    var file = search.SearchFileResult{
        .allocator = allocator,
        .resource = try allocator.dupe(u8, "/root/a.txt"),
        .results = try allocator.alloc(search.TextSearchMatch, 1),
    };
    file.results[0] = raw;
    try result.add(&.{file}, false);
    try std.testing.expectEqual(@as(usize, 1), result.count());

    const files = try result.matches(allocator);
    defer allocator.free(files);
    result.removeFile(files[0]);
    try std.testing.expect(result.isEmpty());
    for (file.results) |*item| item.deinit();
    allocator.free(file.results);
    allocator.free(file.resource);
}

test "SearchResult: surrounding contexts are attached to the file match" {
    const allocator = std.testing.allocator;
    var query = try search.TextQuery.init(allocator, "foo", &.{"/root"}, "", "", &.{});
    defer query.deinit();
    const result = try tree.SearchResult.create(allocator, std.testing.io);
    defer result.deinit();
    result.setQuery(&query);

    const ranges = [_]search.SearchRange{search.SearchRange.init(1, 0, 1, 3)};
    const raw = try search.TextSearchMatch.init(allocator, "foo", &ranges, .{ .match_lines = 1, .chars_per_line = 1000 });
    const contexts = try allocator.alloc(search.TextSearchContext, 1);
    contexts[0] = .{
        .text = try allocator.dupe(u8, "context line"),
        .line_number = 1,
    };
    var file = search.SearchFileResult{
        .allocator = allocator,
        .resource = try allocator.dupe(u8, "/root/a.txt"),
        .results = try allocator.alloc(search.TextSearchMatch, 1),
        .contexts = contexts,
    };
    file.results[0] = raw;
    try result.add(&.{file}, false);

    const files = try result.matches(allocator);
    defer allocator.free(files);
    try std.testing.expectEqual(@as(usize, 1), files.len);
    try std.testing.expectEqualStrings("context line", files[0].contextForLine(1).?);

    for (file.results) |*item| item.deinit();
    allocator.free(file.results);
    allocator.free(file.contexts[0].text);
    allocator.free(file.contexts);
    allocator.free(file.resource);
}

test "SearchResult: initial file match uses the live model rather than stale disk results" {
    try checkModelBinding(true, false);
    try checkModelBinding(true, true);
}

test "SearchResult: bind a model registered after a file match without an editor" {
    try checkModelBinding(false, false);
    try checkModelBinding(false, true);
}

fn checkModelBinding(existing: bool, relative: bool) !void {
    const allocator = std.testing.allocator;
    const dispatch = @import("../../../../../base/common/windowDispatch.zig");
    const Resolver = @import("../../../../services/textmodelResolver/common/textModelResolverService.zig").TextModelResolverService;
    const updateModel = @import("../../../../../editor/common/services/modelService.zig").updateModel;
    var queue = dispatch.Queue{ .io = std.testing.io };
    var resolver = Resolver.init(allocator, std.testing.io, &queue);
    defer resolver.deinit();
    // The launch directory can differ from the test process directory.
    const cwd = try std.Io.Dir.cwd().realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(cwd);
    const root = try std.fs.path.join(allocator, &.{ cwd, "launch" });
    defer allocator.free(root);
    const path = try std.fs.path.join(allocator, &.{ root, "a.txt" });
    defer allocator.free(path);
    const original = if (relative) "a.txt" else path;
    const uri: std.Uri = .{ .scheme = "file", .path = .{ .raw = path } };
    var ref: ?@import("../../../../../editor/common/services/resolverService.zig").ModelReference =
        if (existing) try resolver.createResolvedModelReference(uri, path, "unmatched", false) else null;
    defer if (ref) |*owned| owned.dispose();
    var query = try search.TextQuery.init(allocator, "foo", &.{root}, "", "", &.{});
    defer query.deinit();
    const result = try tree.SearchResult.create(allocator, std.testing.io);
    const models = resolver.modelService();
    const initial = models.on_model_added.listenerCount();
    {
        defer result.deinit();
        try result.bindModels(models, &queue, root);
        result.setQuery(&query);
        const ranges = [_]search.SearchRange{search.SearchRange.init(0, 0, 0, 3)};
        var raw = try search.TextSearchMatch.init(allocator, "foo", &ranges, .{ .match_lines = 1, .chars_per_line = 1000 });
        defer raw.deinit();
        var files = [_]search.SearchFileResult{.{
            .allocator = allocator,
            .resource = try allocator.dupe(u8, original),
            .results = try allocator.alloc(search.TextSearchMatch, 1),
        }};
        defer allocator.free(files[0].resource);
        defer allocator.free(files[0].results);
        files[0].results[0] = raw;
        try result.add(&files, false);
        if (existing) {
            try std.testing.expectEqual(0, result.count());
        } else {
            try std.testing.expectEqual(1, result.count());
            ref = try resolver.createResolvedModelReference(uri, path, "foo", false);
        }
        const model = ref.?.object.textEditorModel;
        const folder = result.heading.getFolderMatch(original).?;
        const file = folder.getDownstreamFileMatch(original).?;
        try std.testing.expect(file.model == model);
        try updateModel(model, "foo foo");
        try std.testing.expect(queue.dispatch(file.scheduler.at.?));
        try std.testing.expectEqual(@as(usize, 2), result.count());
        // Dismiss both matches; subsequent model changes can return new matches.
        file.remove(file.matches()[0]);
        file.remove(file.matches()[0]);
        try std.testing.expectEqual(@as(usize, 0), result.count());
        try std.testing.expect(folder.getDownstreamFileMatch(original) == file);
        try updateModel(model, "x foo foo");
        try std.testing.expect(queue.dispatch(file.scheduler.at.?));
        try std.testing.expectEqual(@as(usize, 2), result.count());
    }
    try std.testing.expectEqual(initial, models.on_model_added.listenerCount());
}
