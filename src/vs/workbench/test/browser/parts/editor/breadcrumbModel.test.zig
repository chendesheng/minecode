// Port of the adapted cases in
// `src/vs/workbench/test/browser/parts/editor/breadcrumbModel.test.ts`.
//
// Upstream resolves `URI`s through the workspace, label and URI-identity
// services. The terminal model works on canonical path strings, so the cases
// cover the workspace-relative/absolute decision, the multi-root root label,
// `filePath` modes and the breadcrumbs data source. The local label service
// does not yet support contributed resource label formatters.

const std = @import("std");
const WorkspaceContextService = @import("../../../../services/workspaces/common/workspaceContextService.zig").WorkspaceContextService;
const OutlineService = @import("../../../../services/outline/browser/outlineService.zig").OutlineService;
const outline_mod = @import("../../../../services/outline/browser/outline.zig");
const OutlineEditor = outline_mod.OutlineEditor;
const OutlineTarget = outline_mod.OutlineTarget;
const IOutline = outline_mod.IOutline;
const FileKind = @import("../../../../../platform/files/common/files.zig").FileKind;
const model_mod = @import("../../../../browser/parts/editor/breadcrumbsModel.zig");
const BreadcrumbsModel = model_mod.BreadcrumbsModel;

test "BreadcrumbsModel: files inside a single-root workspace" {
    const allocator = std.testing.allocator;
    const workspace = try WorkspaceContextService.initWithFolders(allocator, "w", &.{"/repo"});
    defer workspace.deinit();

    const model = try BreadcrumbsModel.init(allocator, "/repo/src/a.ts", workspace, .{}, null, null);
    defer model.deinit();

    const elements = model.getElements();
    try std.testing.expectEqual(@as(usize, 2), elements.len);
    try std.testing.expectEqual(FileKind.FOLDER, elements[0].file.kind);
    try std.testing.expectEqual(FileKind.FILE, elements[1].file.kind);
    try std.testing.expect(std.mem.endsWith(u8, elements[0].file.path, "/src"));
    try std.testing.expect(std.mem.endsWith(u8, elements[1].file.path, "/a.ts"));
    try std.testing.expect(model.isRelative());
}

test "BreadcrumbsModel: files outside the workspace keep absolute segments" {
    const allocator = std.testing.allocator;
    const workspace = try WorkspaceContextService.initWithFolders(allocator, "w", &.{"/repo"});
    defer workspace.deinit();

    const model = try BreadcrumbsModel.init(allocator, "/outside/file.ts", workspace, .{}, null, null);
    defer model.deinit();

    const elements = model.getElements();
    try std.testing.expectEqual(@as(usize, 2), elements.len);
    try std.testing.expectEqual(FileKind.FOLDER, elements[0].file.kind);
    try std.testing.expectEqual(FileKind.FILE, elements[1].file.kind);
    try std.testing.expectEqualStrings("/outside", elements[0].file.path);
    try std.testing.expectEqualStrings("/outside/file.ts", elements[1].file.path);
    try std.testing.expect(!model.isRelative());
}

test "BreadcrumbsModel: filePath off and last" {
    const allocator = std.testing.allocator;
    const workspace = try WorkspaceContextService.initWithFolders(allocator, "w", &.{"/repo"});
    defer workspace.deinit();

    const model = try BreadcrumbsModel.init(allocator, "/repo/a/b.ts", workspace, .{ .file_path = .last }, null, null);
    defer model.deinit();
    try std.testing.expectEqual(@as(usize, 1), model.getElements().len);
    try std.testing.expectEqualStrings("/repo/a/b.ts", model.getElements()[0].file.path);

    try model.setSettings(.{ .file_path = .off });
    try std.testing.expectEqual(@as(usize, 0), model.getElements().len);
}

test "BreadcrumbsModel: workspace folder changes update a live model and stop at disposal" {
    const allocator = std.testing.allocator;
    const workspace = try WorkspaceContextService.initWithFolders(allocator, "w", &.{});
    defer workspace.deinit();
    const folders = &workspace.on_did_change_workspace_folders;
    const before = folders.listenerCount();
    var updates: usize = 0;
    {
        const model = try BreadcrumbsModel.init(allocator, "/repo/src/file.ts", workspace, .{}, null, null);
        defer model.deinit();
        _ = try model.on_did_update.listen(&updates, struct {
            fn changed(_: void, count: *usize) !void {
                count.* += 1;
            }
        }.changed);
        try std.testing.expect(!model.isRelative());
        try std.testing.expectEqual(@as(usize, 3), model.getElements().len);
        try workspace.addFolder("/repo");
        try std.testing.expectEqual(@as(usize, 1), updates);
        try std.testing.expect(model.isRelative());
        try std.testing.expectEqual(@as(usize, 2), model.getElements().len);
        try std.testing.expectEqualStrings("/repo/src", model.getElements()[0].file.path);
    }
    try std.testing.expectEqual(before, folders.listenerCount());
    try workspace.addFolder("/other");
    try std.testing.expectEqual(@as(usize, 1), updates);
}

test "BreadcrumbsModel: multi-root workspace keeps the root label" {
    const allocator = std.testing.allocator;
    const workspace = try WorkspaceContextService.initWithFolders(allocator, "w", &.{ "/repo/a", "/repo/b" });
    defer workspace.deinit();

    const model = try BreadcrumbsModel.init(allocator, "/repo/a/file.ts", workspace, .{}, null, null);
    defer model.deinit();
    const elements = model.getElements();
    try std.testing.expectEqual(@as(usize, 2), elements.len);
    try std.testing.expectEqual(FileKind.ROOT_FOLDER, elements[0].file.kind);
    try std.testing.expectEqualStrings("a", elements[0].file.label.?);
}

test "BreadcrumbsModel: symbols from an outline provider" {
    const allocator = std.testing.allocator;
    const workspace = try WorkspaceContextService.initWithFolders(allocator, "w", &.{"/repo"});
    defer workspace.deinit();

    var service = OutlineService.init(allocator);
    defer service.deinit();

    const Fake = struct {
        var labels = [_][]const u8{ "parseAuthority", "port" };
        var elements: [2]outline_mod.OutlineElement = undefined;
        var outline: IOutline = undefined;

        fn matches(_: *anyopaque, _: OutlineEditor) bool {
            return true;
        }
        fn create(_: *anyopaque, _: OutlineEditor, _: OutlineTarget) !?*IOutline {
            return &outline;
        }
        fn getElements(_: *anyopaque) []const outline_mod.OutlineElement {
            return &elements;
        }
        fn reveal(_: *anyopaque, _: *anyopaque, _: outline_mod.RevealOptions) !void {}
        fn dispose(_: *anyopaque) void {}
    };
    var fake_instance: Fake = .{};
    Fake.elements[0] = .{ .element = @ptrCast(@constCast(&Fake.labels[0])), .label = Fake.labels[0] };
    Fake.elements[1] = .{ .element = @ptrCast(@constCast(&Fake.labels[1])), .label = Fake.labels[1] };
    Fake.outline = .{
        .context = @ptrCast(&fake_instance),
        .uri = "/repo/file.ts",
        .outline_kind = "test",
        .config = .{ .breadcrumbs_data_source = .{
            .context = @ptrCast(&fake_instance),
            .get_breadcrumb_elements = Fake.getElements,
        } },
        .on_did_change = null,
        .revealFn = Fake.reveal,
        .disposeFn = Fake.dispose,
    };
    const registration = try service.registerOutlineCreator(.{
        .context = @ptrCast(&fake_instance),
        .matches = Fake.matches,
        .create_outline = Fake.create,
    });
    defer registration.dispose();

    const editor = OutlineEditor{ .context = @ptrCast(&fake_instance), .resource = "/repo/file.ts", .language_id = "javascript" };
    const model = try BreadcrumbsModel.init(allocator, "/repo/file.ts", workspace, .{}, service.interface(), editor);
    defer model.deinit();

    const elements = model.getElements();
    try std.testing.expectEqual(@as(usize, 3), elements.len);
    try std.testing.expectEqualStrings("parseAuthority", elements[1].outline.label);
    try std.testing.expectEqualStrings("port", elements[2].outline.label);

    try model.setSettings(.{ .symbol_path = .last });
    try std.testing.expectEqual(@as(usize, 2), model.getElements().len);
    try std.testing.expectEqualStrings("port", model.getElements()[1].outline.label);
}

test "BreadcrumbsModel: keeps the full path without a contributed resource label home" {
    const allocator = std.testing.allocator;
    const workspace = try WorkspaceContextService.initEmpty(allocator, "w");
    defer workspace.deinit();

    const resource = "/Users/test/.copilot/session-state/5ec17bb7-5596-41c5-9d24-4787d8b0a698/file.md";
    const model = try BreadcrumbsModel.init(allocator, resource, workspace, .{}, null, null);
    defer model.deinit();

    try std.testing.expect(!model.isRelative());
    const elements = model.getElements();
    const names = [_][]const u8{ "Users", "test", ".copilot", "session-state", "5ec17bb7-5596-41c5-9d24-4787d8b0a698", "file.md" };
    try std.testing.expectEqual(names.len, elements.len);
    for (elements, names, 0..) |element, name, i| {
        try std.testing.expectEqualStrings(name, element.file.label orelse std.fs.path.basenamePosix(element.file.path));
        try std.testing.expectEqual(if (i + 1 == names.len) FileKind.FILE else FileKind.FOLDER, element.file.kind);
    }
    try std.testing.expectEqualStrings(resource, elements[elements.len - 1].file.path);
}

test "BreadcrumbsModel: a standalone Windows file includes the drive" {
    const allocator = std.testing.allocator;
    const workspace = try WorkspaceContextService.initEmpty(allocator, "w");
    defer workspace.deinit();

    const model = try BreadcrumbsModel.init(allocator, "C:\\Users\\test\\file.md", workspace, .{}, null, null);
    defer model.deinit();

    const elements = model.getElements();
    try std.testing.expectEqual(4, elements.len);
    try std.testing.expectEqual(FileKind.FOLDER, elements[0].file.kind);
    try std.testing.expectEqualStrings("C:\\", elements[0].file.path);
    try std.testing.expectEqualStrings("C:\\Users", elements[1].file.path);
    try std.testing.expectEqualStrings("C:\\Users\\test", elements[2].file.path);
    try std.testing.expectEqualStrings("C:\\Users\\test\\file.md", elements[3].file.path);
}
