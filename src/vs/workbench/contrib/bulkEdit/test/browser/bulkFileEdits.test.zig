// Port of `src/vs/workbench/contrib/bulkEdit/test/browser/bulkFileEdits.test.ts`.
const std = @import("std");
const files = @import("../../../../../platform/files/common/files.zig");
const FileService = @import("../../../../../platform/files/common/fileService.zig").ProviderFileService;
const Memory = @import("../../../../../platform/files/common/inMemoryFilesystemProvider.zig").InMemoryFileSystemProvider;
const working = @import("../../../../services/workingCopy/common/workingCopyFileService.zig");
const undo = @import("../../../../../platform/undoRedo/common/undoRedo.zig");
const UndoRedoService = @import("../../../../../platform/undoRedo/common/undoRedoService.zig").UndoRedoService;
const BulkFileEdits = @import("../../browser/bulkFileEdits.zig").BulkFileEdits;
const bulk = @import("../../../../../editor/browser/services/bulkEditService.zig");
const Options = @import("../../../../../editor/common/languages.zig").WorkspaceFileEditOptions;
const a = std.testing.allocator;
const Uri = std.Uri;

fn uri(value: []const u8) Uri {
    return Uri.parse(value) catch unreachable;
}
const resources = [_]Uri{ uri("file:///workspace/entry-0"), uri("file:///workspace/entry-1"), uri("file:///workspace/entry-2") };
const Entry = struct { kind: enum { read, delete, create, create_folder }, index: usize, contents: ?[3]u8 = null };
const Fixture = struct {
    types: []const u8,
    present: [3]bool = .{ true, true, true },
    entries: std.ArrayList(Entry) = .empty,

    fn index(resource: Uri) usize {
        const raw = switch (resource.path) {
            inline else => |value| value,
        };
        return raw[raw.len - 1] - '0';
    }
    fn stat(context: *anyopaque, resource: Uri) !files.IStat {
        const self: *Fixture = @ptrCast(@alignCast(context));
        const i = index(resource);
        if (!self.present[i]) return error.FileNotFound;
        return .{ .type = self.types[i], .mtime = 0, .ctime = 0, .size = 3 };
    }
    fn read(context: *anyopaque, allocator: std.mem.Allocator, resource: Uri) ![]u8 {
        const self: *Fixture = @ptrCast(@alignCast(context));
        const i = index(resource);
        try self.entries.append(a, .{ .kind = .read, .index = i });
        return allocator.dupe(u8, &.{ @intCast(i), 128, 255 });
    }
    fn del(context: *anyopaque, resource: Uri, _: files.IFileDeleteOptions) !void {
        const self: *Fixture = @ptrCast(@alignCast(context));
        const i = index(resource);
        try self.entries.append(a, .{ .kind = .delete, .index = i });
        self.present[i] = false;
    }
    fn create(context: *anyopaque, resource: Uri, bytes: []const u8, _: files.IFileWriteOptions) !void {
        const self: *Fixture = @ptrCast(@alignCast(context));
        const i = index(resource);
        try std.testing.expectEqual(@as(usize, 3), bytes.len);
        try self.entries.append(a, .{ .kind = .create, .index = i, .contents = bytes[0..3].* });
        self.present[i] = true;
    }
    fn folder(context: *anyopaque, resource: Uri) !void {
        const self: *Fixture = @ptrCast(@alignCast(context));
        const i = index(resource);
        try self.entries.append(a, .{ .kind = .create_folder, .index = i });
        self.present[i] = true;
    }
};

fn applyDelete(types: []const u8, extra: Options, expected: []const Entry) !void {
    var registry = FileService.init(a);
    defer registry.deinit();
    var fixture: Fixture = .{ .types = types };
    defer fixture.entries.deinit(a);
    var file = registry.interface();
    file.context = &fixture;
    file.stat_uri = Fixture.stat;
    file.read_uri = Fixture.read;
    file.delete_uri = Fixture.del;
    file.write_uri = Fixture.create;
    file.create_folder_uri = Fixture.folder;
    file.capabilities = null;
    var working_service = working.WorkingCopyFileService.init(a, file, null);
    defer working_service.deinit();
    var undo_service = UndoRedoService.init(a);
    defer undo_service.deinit();
    var edits: [3]bulk.ResourceEdit = undefined;
    for (types, 0..) |kind, i| {
        var options = extra;
        options.recursive = true;
        options.folder = options.folder or files.FileType.isDirectory(kind);
        edits[i] = .{ .file = .{ .old_resource = resources[i], .options = options } };
    }
    var group = undo.UndoRedoGroup.init();
    _ = try BulkFileEdits.apply(a, .{ .files = file, .working_copies = working_service.interface(), .undo_redo = &undo_service }, edits[0..types.len], .{}, &group);
    for (resources[0..types.len]) |resource| {
        if (try undo_service.canUndo(.{ .uri = resource })) {
            try undo_service.undo(.{ .uri = resource });
            break;
        }
    }
    try std.testing.expectEqualSlices(Entry, expected, fixture.entries.items);
}

test "BulkFileEdits: delete skips undo contents for non-regular files" {
    try applyDelete(&.{files.FileType.Unknown}, .{}, &.{.{ .kind = .delete, .index = 0 }});
}

test "BulkFileEdits: delete preserves undo contents for regular files" {
    try applyDelete(&.{files.FileType.File}, .{}, &.{ .{ .kind = .read, .index = 0 }, .{ .kind = .delete, .index = 0 }, .{ .kind = .create, .index = 0, .contents = .{ 0, 128, 255 } } });
}

test "BulkFileEdits: undo restores only regular files in a mixed deletion" {
    try applyDelete(&.{ files.FileType.File, files.FileType.Unknown, files.FileType.File }, .{}, &.{ .{ .kind = .read, .index = 0 }, .{ .kind = .read, .index = 2 }, .{ .kind = .delete, .index = 0 }, .{ .kind = .delete, .index = 1 }, .{ .kind = .delete, .index = 2 }, .{ .kind = .create, .index = 0, .contents = .{ 0, 128, 255 } }, .{ .kind = .create, .index = 2, .contents = .{ 2, 128, 255 } } });
}

test "BulkFileEdits: delete does not restore non-regular files when the folder option is set" {
    try applyDelete(&.{files.FileType.Unknown}, .{ .folder = true }, &.{.{ .kind = .delete, .index = 0 }});
}

test "BulkFileEdits: delete preserves undo for empty folders" {
    try applyDelete(&.{files.FileType.Directory}, .{}, &.{ .{ .kind = .delete, .index = 0 }, .{ .kind = .create_folder, .index = 0 } });
}

test "BulkFileEdits: delete skips undo contents exceeding the size limit" {
    try applyDelete(&.{files.FileType.File}, .{ .max_size = 2 }, &.{.{ .kind = .delete, .index = 0 }});
}

test "BulkFileEdits: create, copy and rename mutate real provider resources and reverse through the undo service" {
    var registry = FileService.init(a);
    defer registry.deinit();
    var memory = try Memory.init(a, std.testing.io);
    defer memory.deinit();
    var registration = try registry.interface().registerProvider("inmemory", memory.interface());
    defer registration.dispose();
    const file = registry.interface();
    var working_service = working.WorkingCopyFileService.init(a, file, null);
    defer working_service.deinit();
    var undo_service = UndoRedoService.init(a);
    defer undo_service.deinit();
    const services: @import("../../browser/bulkFileEdits.zig").Services = .{ .files = file, .working_copies = working_service.interface(), .undo_redo = &undo_service };
    const source = uri("inmemory:/first.txt");
    const copied = uri("inmemory:/copied.txt");
    const moved = uri("inmemory:/moved.txt");
    var group = undo.UndoRedoGroup.init();
    _ = try BulkFileEdits.apply(a, services, &.{.{ .file = .{ .new_resource = source, .options = .{ .contents = "hello" } } }}, .{}, &group);
    _ = try BulkFileEdits.apply(a, services, &.{.{ .file = .{ .old_resource = source, .new_resource = copied, .options = .{ .copy = true } } }}, .{}, &group);
    _ = try BulkFileEdits.apply(a, services, &.{.{ .file = .{ .old_resource = copied, .new_resource = moved } }}, .{}, &group);
    const bytes = try file.readFile(a, moved);
    defer a.free(bytes);
    try std.testing.expectEqualStrings("hello", bytes);
    try std.testing.expectError(error.FileNotFound, file.stat(copied));
    try undo_service.undo(.{ .uri = moved });
    try std.testing.expectError(error.FileNotFound, file.stat(source));
    try std.testing.expectError(error.FileNotFound, file.stat(copied));
    try std.testing.expectError(error.FileNotFound, file.stat(moved));
    try undo_service.redo(.{ .uri = moved });
    const redone = try file.readFile(a, moved);
    defer a.free(redone);
    try std.testing.expectEqualStrings("hello", redone);
}

const expectLine = window_fixture.expectLine;
const Io = std.Io;
const time_compat = @import("../../../../../base/common/timeCompat.zig");
const Range = @import("../../../../../editor/common/core/range.zig").Range;
const languages = @import("../../../../../editor/common/languages.zig");
const seedFile = window_fixture.seedFile;
const window_fixture = @import("../../../../test/browser/workbenchTestServices.zig");

pub fn MountedTests(comptime Desktop: type, comptime createView: anytype, comptime git_fixture: type, comptime native: type) type {
    const TestWindow = window_fixture.TestWindow(Desktop.TerminalWorkbench, createView);
    const pumpDiffForTests = git_fixture.pumpDiffForTests;
    const pumpSidebarForTests = native.pumpSidebarForTests;
    const runGitTest = git_fixture.runGitTest;
    return struct {
        test "Diff editor commands: workspace text and file edit groups share real model undo and redo" {
            const io = std.testing.io;
            const Probe = struct {
                result: ?bulk.IBulkEditResult = null,
                failure: ?anyerror = null,
                fn complete(context: *anyopaque, reply: anyerror!bulk.IBulkEditResult) void {
                    const self: *@This() = @ptrCast(@alignCast(context));
                    if (reply) |value| self.result = value else |err| self.failure = err;
                }
            };
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const path = try seedFile(a, io, &tmp, "original.txt", "old");
            defer a.free(path);
            const window = try TestWindow.init(a, io, &.{path}, 100, 24);
            defer window.deinit();
            const wb = window.workbench;
            const model = wb.activeTab().?.editor.model;
            const absolute = try @import("../../../../services/textfile/common/textFileService.zig").absolutePath(a, io, path);
            defer a.free(absolute);
            const directory = std.fs.path.dirname(absolute).?;
            const created_path = try std.fs.path.join(a, &.{ directory, "created.txt" });
            defer a.free(created_path);
            const moved_path = try std.fs.path.join(a, &.{ directory, "moved.txt" });
            defer a.free(moved_path);
            const created: std.Uri = .{ .scheme = "file", .path = .{ .raw = created_path } };
            const moved: std.Uri = .{ .scheme = "file", .path = .{ .raw = moved_path } };
            const edits = [_]languages.WorkspaceResourceEdit{
                .{ .file = .{ .new_resource = created, .options = .{ .contents = "created" } } },
                .{ .text = .{ .resource = model.uri(), .range = Range.init(1, 1, 1, 4), .text = "new" } },
                .{ .file = .{ .old_resource = created, .new_resource = moved } },
            };
            var probe: Probe = .{};
            _ = try wb.bulk_edit_api.apply(.{ .edits = &edits }, .{}, .{ .context = &probe, .complete = Probe.complete });
            for (0..5000) |_| {
                if (probe.result != null or probe.failure != null) break;
                _ = wb.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
                time_compat.sleepMillis(std.testing.io, 1);
            }
            if (probe.failure) |err| return err;
            try std.testing.expect(probe.result.?.is_applied);
            try std.testing.expectEqual(@as(usize, 3), probe.result.?.edit_count);
            try expectLine(model, 1, "new");
            const bytes = try wb.file_service_api.readFile(a, moved);
            defer a.free(bytes);
            try std.testing.expectEqualStrings("created", bytes);
            try std.testing.expectError(error.FileNotFound, wb.file_service_api.stat(created));
            try model.undo();
            try expectLine(model, 1, "old");
            try std.testing.expectError(error.FileNotFound, wb.file_service_api.stat(created));
            try std.testing.expectError(error.FileNotFound, wb.file_service_api.stat(moved));
            try model.redo();
            try expectLine(model, 1, "new");
            const redone = try wb.file_service_api.readFile(a, moved);
            defer a.free(redone);
            try std.testing.expectEqualStrings("created", redone);
        }

        test "Diff editor commands: multi-resource text edit installs one labeled workspace element" {
            const io = std.testing.io;
            const Probe = struct {
                result: ?bulk.IBulkEditResult = null,
                failure: ?anyerror = null,
                fn complete(context: *anyopaque, reply: anyerror!bulk.IBulkEditResult) void {
                    const self: *@This() = @ptrCast(@alignCast(context));
                    if (reply) |value| self.result = value else |err| self.failure = err;
                }
            };
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const first_path = try seedFile(a, io, &tmp, "first.txt", "first");
            defer a.free(first_path);
            const second_path = try seedFile(a, io, &tmp, "second.txt", "second");
            defer a.free(second_path);
            const window = try TestWindow.init(a, io, &.{ first_path, second_path }, 100, 24);
            defer window.deinit();
            const wb = window.workbench;
            const Model = @import("../../../../../editor/common/model/textModel.zig").TextModel;
            var first: ?*Model = null;
            var second: ?*Model = null;
            for (wb.part.group_views.items) |pane| for (pane.tabs.items) |tab| {
                if (std.mem.eql(u8, std.fs.path.basename(tab.editor.path), "first.txt")) first = tab.editor.model;
                if (std.mem.eql(u8, std.fs.path.basename(tab.editor.path), "second.txt")) second = tab.editor.model;
            };
            const left = first orelse return error.FirstEditorMissing;
            const right = second orelse return error.SecondEditorMissing;
            const edits = [_]languages.WorkspaceResourceEdit{
                .{ .text = .{ .resource = left.uri(), .text = "replaced first" } },
                .{ .text = .{ .resource = right.uri(), .range = Range.init(1, 1, 1, 1), .text = "replaced " } },
            };
            var probe: Probe = .{};
            _ = try wb.bulk_edit_api.apply(.{ .edits = &edits }, .{ .label = "Refactor Both", .code = "test.refactor" }, .{ .context = &probe, .complete = Probe.complete });
            for (0..5000) |_| {
                if (probe.result != null or probe.failure != null) break;
                _ = wb.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
                time_compat.sleepMillis(std.testing.io, 1);
            }
            if (probe.failure) |err| return err;
            try std.testing.expect(probe.result.?.is_applied);
            const service = left.getUndoRedoService();
            const entry = (try service.getLastElement(left.uri())).?;
            const edit_stack = @import("../../../../../editor/common/model/editStack.zig");
            try std.testing.expect(edit_stack.EditStackElement.fromPlatform(entry).? == .multi_model);
            try std.testing.expectEqual(entry, (try service.getLastElement(right.uri())).?);
            try std.testing.expectEqualStrings("Refactor Both", entry.label());
            try expectLine(left, 1, "replaced first");
            try expectLine(right, 1, "replaced second");
            try left.undo();
            try expectLine(left, 1, "first");
            try expectLine(right, 1, "second");
            try right.redo();
            try expectLine(left, 1, "replaced first");
            try expectLine(right, 1, "replaced second");
        }

        test "Diff editor commands: workspace undo and redo asynchronously reopen a closed affected model" {
            const io = std.testing.io;
            const Selection = @import("../../../../../editor/common/core/selection.zig").Selection;
            const models = @import("../../../../services/textmodelResolver/common/textModelResolverService.zig");
            const Probe = struct {
                result: ?bulk.IBulkEditResult = null,
                failure: ?anyerror = null,
                fn complete(context: *anyopaque, reply: anyerror!bulk.IBulkEditResult) void {
                    const self: *@This() = @ptrCast(@alignCast(context));
                    if (reply) |value| self.result = value else |err| self.failure = err;
                }
            };
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const first_path = try seedFile(a, io, &tmp, "first.txt", "first");
            defer a.free(first_path);
            const second_path = try seedFile(a, io, &tmp, "second.txt", "second");
            defer a.free(second_path);
            const window = try TestWindow.init(a, io, &.{ first_path, second_path }, 100, 24);
            defer window.deinit();
            const wb = window.workbench;
            const pane = wb.activePane().?;
            const first_tab = pane.tabs.items[0];
            const second_tab = pane.tabs.items[1];
            try pane.activateTab(first_tab);
            const first = first_tab.editor;
            const second = second_tab.editor;
            try first.setSelections(&.{Selection.init(1, 3, 1, 3)});
            var arena: std.heap.ArenaAllocator = .init(a);
            defer arena.deinit();
            const second_uri = try @import("../../../../../base/common/stdUri.zig").clone(arena.allocator(), second.model.uri());
            const edits = [_]languages.WorkspaceResourceEdit{
                .{ .text = .{ .resource = first.model.uri(), .text = "new first" } },
                .{ .text = .{ .resource = second_uri, .text = "new second" } },
            };
            var probe: Probe = .{};
            _ = try wb.bulk_edit_api.apply(.{ .edits = &edits }, .{ .editor = first, .label = "Edit Both" }, .{ .context = &probe, .complete = Probe.complete });
            for (0..5000) |_| {
                if (probe.result != null or probe.failure != null) break;
                _ = wb.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
                time_compat.sleepMillis(std.testing.io, 1);
            }
            if (probe.failure) |err| return err;
            try std.testing.expect(probe.result.?.is_applied);
            try second.save();
            try pane.activateTab(second_tab);
            try wb.commands.execute("workbench.action.closeActiveEditor");
            for (0..5000) |_| {
                if (wb.model_service_api.getModel(second_uri) == null) break;
                _ = wb.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
                time_compat.sleepMillis(std.testing.io, 1);
            }
            try std.testing.expect(wb.model_service_api.getModel(second_uri) == null);
            try pane.activateTab(first_tab);
            const undo_service = first.model.getUndoRedoService();
            try first.undo();
            try std.testing.expectEqual(@as(usize, 1), undo_service.pending_workspace_preparations.count());
            try expectLine(first.model, 1, "new first");
            // Grow the resource stack map while preparation is pending; the
            // continuation must relookup stack keys instead of retaining map pointers.
            const unrelated = try arena.allocator().alloc(std.Uri, 128);
            for (unrelated, 0..) |*resource, index| {
                resource.* = try std.Uri.parse(try std.fmt.allocPrint(arena.allocator(), "file:///unrelated-{d}.txt", .{index}));
            }
            const NoOp = struct {
                fn invoke(_: *anyopaque) !void {}
                fn dispose(_: *anyopaque) void {}
            };
            try undo_service.pushElement(.{ .workspace = .{ .context = @constCast(&{}), .resources = unrelated, .label = "Unrelated history", .code = "test", .undo_fn = NoOp.invoke, .redo_fn = NoOp.invoke, .dispose_fn = NoOp.dispose } }, null, null);
            for (0..5000) |_| {
                if (undo_service.pending_workspace_preparations.count() == 0) break;
                _ = wb.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
                time_compat.sleepMillis(std.testing.io, 1);
            }
            try std.testing.expectEqual(@as(usize, 0), undo_service.pending_workspace_preparations.count());
            try expectLine(first.model, 1, "first");
            try std.testing.expectEqual(Selection.init(1, 3, 1, 3), first.modelSelection());
            {
                var reopened = try wb.text_model_api.acquireModelReference(second_uri);
                defer reopened.dispose();
                try expectLine(reopened.object.textEditorModel, 1, "second");
                // Save the unmounted undo result, allowing the resolver to release
                // that working copy again before the reverse operation.
                try models.TextModelResolverService.documentOf(reopened).save();
            }
            for (0..5000) |_| {
                if (wb.model_service_api.getModel(second_uri) == null) break;
                _ = wb.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
                time_compat.sleepMillis(std.testing.io, 1);
            }
            try std.testing.expect(wb.model_service_api.getModel(second_uri) == null);
            try first.redo();
            try std.testing.expectEqual(@as(usize, 1), undo_service.pending_workspace_preparations.count());
            for (0..5000) |_| {
                if (undo_service.pending_workspace_preparations.count() == 0) break;
                _ = wb.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
                time_compat.sleepMillis(std.testing.io, 1);
            }
            try expectLine(first.model, 1, "new first");
            {
                var reopened = try wb.text_model_api.acquireModelReference(second_uri);
                defer reopened.dispose();
                try expectLine(reopened.object.textEditorModel, 1, "new second");
                try models.TextModelResolverService.documentOf(reopened).save();
            }
            for (0..5000) |_| {
                if (wb.model_service_api.getModel(second_uri) == null) break;
                _ = wb.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
                time_compat.sleepMillis(std.testing.io, 1);
            }
            try std.testing.expect(wb.model_service_api.getModel(second_uri) == null);

            // Closing an owner detaches a preparation, even if the worker's result
            // is already queued. It must not apply an edit after cancellation.
            try first.undo();
            try std.testing.expectEqual(@as(usize, 1), undo_service.pending_workspace_preparations.count());
            undo_service.cancelPendingPreparations();
            try std.testing.expectEqual(@as(usize, 0), undo_service.pending_workspace_preparations.count());
            for (0..20) |_| {
                _ = wb.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
                time_compat.sleepMillis(std.testing.io, 1);
            }
            try expectLine(first.model, 1, "new first");
            try std.testing.expect(wb.model_service_api.getModel(second_uri) == null);

            // If the closed resource can no longer be resolved, upstream splits the
            // workspace element and undoes only the initiating file.
            try tmp.dir.deleteFile(io, "second.txt");
            try first.undo();
            for (0..5000) |_| {
                if (undo_service.pending_workspace_preparations.count() == 0) break;
                _ = wb.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
                time_compat.sleepMillis(std.testing.io, 1);
            }
            try std.testing.expectEqual(@as(usize, 0), undo_service.pending_workspace_preparations.count());
            try expectLine(first.model, 1, "first");
            try std.testing.expect(wb.model_service_api.getModel(second_uri) == null);
        }

        test "Diff editor commands: active workspace snippet edits preserve tabstops and one workspace undo element" {
            const Selection = @import("../../../../../editor/common/core/selection.zig").Selection;
            const io = std.testing.io;
            const Probe = struct {
                result: ?bulk.IBulkEditResult = null,
                failure: ?anyerror = null,
                fn complete(context: *anyopaque, reply: anyerror!bulk.IBulkEditResult) void {
                    const self: *@This() = @ptrCast(@alignCast(context));
                    if (reply) |value| self.result = value else |err| self.failure = err;
                }
            };
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const root = root_buffer[0..try tmp.dir.realPath(io, &root_buffer)];
            if (!try runGitTest(a, root, &.{"init"})) return error.SkipZigTest;
            _ = try runGitTest(a, root, &.{ "config", "user.name", "Test User" });
            _ = try runGitTest(a, root, &.{ "config", "user.email", "test@example.com" });
            try std.testing.expect(try runGitTest(a, root, &.{ "config", "core.autocrlf", "false" }));
            try tmp.dir.writeFile(io, .{ .sub_path = "first.txt", .data = "original\nplain" });
            try tmp.dir.writeFile(io, .{ .sub_path = "second.txt", .data = "second" });
            try std.testing.expect(try runGitTest(a, root, &.{ "add", "first.txt", "second.txt" }));
            try std.testing.expect(try runGitTest(a, root, &.{ "-c", "commit.gpgsign=false", "commit", "-m", "base" }));
            try tmp.dir.writeFile(io, .{ .sub_path = "first.txt", .data = "working\nplain" });
            const first_path = try std.fs.path.join(a, &.{ root, "first.txt" });
            defer a.free(first_path);
            const second_path = try std.fs.path.join(a, &.{ root, "second.txt" });
            defer a.free(second_path);
            const window = try TestWindow.init(a, io, &.{second_path}, 100, 24);
            defer window.deinit();
            const wb = window.workbench;
            try wb.language_extensions.enable();
            const second = wb.activeTab().?.editor.model;
            try wb.initSidebar(root);
            pumpSidebarForTests(wb);
            try git_fixture.init(wb);
            try wb.workspace_extensions.git.commands.openDiff(first_path, .head, .working);
            try pumpDiffForTests(wb);
            const widget = wb.activeTab().?.diff.?.widget;
            const editor = widget.modified_editor;
            const first = editor.model;
            widget.setFocus(.modified);
            try std.testing.expect(!editor.isReadOnly());
            const edits = [_]languages.WorkspaceResourceEdit{
                .{ .text = .{ .resource = first.uri(), .range = Range.init(1, 1, 1, 8), .text = "${1:name} ${2:value}$0", .insert_as_snippet = true } },
                .{ .text = .{ .resource = first.uri(), .range = Range.init(2, 1, 2, 6), .text = "$price", .keep_whitespace = true } },
                .{ .text = .{ .resource = second.uri(), .text = "${1:inactive}$0", .insert_as_snippet = true } },
            };
            var probe: Probe = .{};
            _ = try wb.bulk_edit_api.apply(.{ .edits = &edits }, .{ .editor = editor, .label = "Snippet refactor" }, .{ .context = &probe, .complete = Probe.complete });
            for (0..5000) |_| {
                if (probe.result != null or probe.failure != null) break;
                _ = wb.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
                time_compat.sleepMillis(std.testing.io, 1);
            }
            if (probe.failure) |err| return err;
            try std.testing.expect(probe.result.?.is_applied);
            try expectLine(first, 1, "name value");
            try expectLine(first, 2, "$price");
            try expectLine(second, 1, "inactive");
            try expectLine(widget.original_editor.model, 1, "original");
            try std.testing.expect(editor.snippet_state.in_snippet_mode);
            try std.testing.expectEqual(Selection.init(1, 1, 1, 5), editor.modelSelection());
            try std.testing.expect(wb.context_keys.interface().getContextKeyValue("inSnippetMode").boolean);
            try std.testing.expect(!(wb.context_keys.interface().getContextKeyValue("hasPrevTabstop").boolean));
            try wb.commands.execute("jumpToNextSnippetPlaceholder");
            try std.testing.expectEqual(Selection.init(1, 6, 1, 11), editor.modelSelection());
            try std.testing.expect(editor.snippet_state.has_prev_tabstop);
            try wb.commands.execute("jumpToPrevSnippetPlaceholder");
            try std.testing.expectEqual(Selection.init(1, 1, 1, 5), editor.modelSelection());
            const service = first.getUndoRedoService();
            const entry = (try service.getLastElement(first.uri())).?;
            const edit_stack = @import("../../../../../editor/common/model/editStack.zig");
            try std.testing.expect(edit_stack.EditStackElement.fromPlatform(entry).? == .multi_model);
            try std.testing.expectEqual(entry, (try service.getLastElement(second.uri())).?);
            try std.testing.expectEqualStrings("Snippet refactor", entry.label());
            try first.undo();
            try std.testing.expect(!editor.snippet_state.in_snippet_mode);
            try expectLine(first, 1, "working");
            try expectLine(first, 2, "plain");
            try expectLine(second, 1, "second");
            try second.redo();
            try expectLine(first, 1, "name value");
            try expectLine(first, 2, "$price");
            try expectLine(second, 1, "inactive");
        }

        test "Diff editor commands: renaming a dirty file preserves contents and view state through workspace undo" {
            const io = std.testing.io;
            const Probe = struct {
                result: ?bulk.IBulkEditResult = null,
                failure: ?anyerror = null,
                fn complete(context: *anyopaque, reply: anyerror!bulk.IBulkEditResult) void {
                    const self: *@This() = @ptrCast(@alignCast(context));
                    if (reply) |value| self.result = value else |err| self.failure = err;
                }
            };
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const path = try seedFile(a, io, &tmp, "before.txt", "first\nsecond");
            defer a.free(path);
            const absolute = try @import("../../../../services/textfile/common/textFileService.zig").absolutePath(a, io, path);
            defer a.free(absolute);
            const target_path = try std.fs.path.join(a, &.{ std.fs.path.dirname(absolute).?, "after.txt" });
            defer a.free(target_path);
            const window = try TestWindow.init(a, io, &.{path}, 100, 24);
            defer window.deinit();
            const wb = window.workbench;
            const original = wb.activeTab().?.editor;
            var changes = [_]@import("../../../../../editor/common/model.zig").IdentifiedSingleEditOperation{.init(Range.init(2, 7, 2, 7), @import("../../../../../base/common/strings.zig").String.initBorrowed("!"))};
            _ = try original.model.pushEditOperations(null, &changes, null, null);
            try original.setCursorPosition(.init(2, 3));
            try std.testing.expect(original.isDirty());
            const target: std.Uri = .{ .scheme = "file", .path = .{ .raw = target_path } };
            const edits = [_]languages.WorkspaceResourceEdit{.{ .file = .{ .old_resource = original.model.uri(), .new_resource = target } }};
            var probe: Probe = .{};
            _ = try wb.bulk_edit_api.apply(.{ .edits = &edits }, .{}, .{ .context = &probe, .complete = Probe.complete });
            // Applying file operations must yield to the native dispatcher.
            try std.testing.expect(probe.result == null);
            try std.testing.expectError(error.FileNotFound, wb.file_service_api.stat(target));
            for (0..5000) |_| {
                _ = wb.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
                if (probe.result != null and std.mem.eql(u8, wb.activeTab().?.editor.path, target_path)) break;
                if (probe.failure != null) break;
                time_compat.sleepMillis(std.testing.io, 1);
            }
            if (probe.failure) |err| return err;
            try std.testing.expect(probe.result.?.is_applied);
            const moved = wb.activeTab().?.editor;
            try std.testing.expectEqualStrings(target_path, moved.path);
            try expectLine(moved.model, 2, "second!");
            try std.testing.expect(moved.isDirty());
            try std.testing.expectEqual(@as(usize, 2), moved.modelCursorPosition().lineNumber);
            try std.testing.expectEqual(@as(usize, 3), moved.modelCursorPosition().column);
            const disk = try wb.file_service_api.readFile(a, target);
            defer a.free(disk);
            try std.testing.expectEqualStrings("first\nsecond", disk);
            // Undo through the real CodeEditorWidget, not an isolated service call;
            // its replacement must not be destroyed until the dispatch turn.
            try moved.undo();
            for (0..5000) |_| {
                _ = wb.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
                if (std.mem.eql(u8, wb.activeTab().?.editor.path, absolute)) break;
                time_compat.sleepMillis(std.testing.io, 1);
            }
            const restored = wb.activeTab().?.editor;
            try std.testing.expectEqualStrings(absolute, restored.path);
            try std.testing.expect(restored.isDirty());
            try expectLine(restored.model, 2, "second!");
            try std.testing.expectError(error.FileNotFound, wb.file_service_api.stat(target));
        }
    };
}
