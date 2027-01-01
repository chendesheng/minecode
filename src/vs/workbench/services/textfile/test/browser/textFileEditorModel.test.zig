// Port of the `TextFileEditorModel` cases in
// `src/vs/workbench/services/textfile/test/browser/textFileEditorModel.test.ts`.
//
// The terminal editor owns the shared `EditorDocument`; the workbench model
// owns file resolution results, encoding, save participants, the asynchronous
// save queue, reload and the working-copy projection. These tests exercise
// the same transitions as the ported editor tests they replace.
const editor_all = @import("../../../../../editor/editor.all.zig");
const std = @import("std");
const testing = std.testing;
const editor_mod = @import("../../../../../editor/browser/widget/codeEditor/codeEditorWidgetTerminal.zig");
const Editor = editor_mod.Editor;
const TextFileService = @import("../../common/textFileService.zig").TextFileService;
const text_file_model = @import("../../common/textFileEditorModel.zig");
const TextFileEditorModel = text_file_model.TextFileEditorModel;
const DiskFileService = @import("../../../../../platform/files/common/fileService.zig").DiskFileService;
const dispatch = @import("../../../../../base/common/windowDispatch.zig");
const time_compat = @import("../../../../../base/common/timeCompat.zig");

fn tempPath(allocator: std.mem.Allocator, tmp: *std.testing.TmpDir, name: []const u8) ![]u8 {
    return std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}/{s}", .{ tmp.sub_path, name });
}

test "TextFileEditorModel tracks loaded content, dirty state and saves" {
    const allocator = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tempPath(allocator, &tmp, "tracked.txt");
    defer allocator.free(path);
    try testing.expect(std.fs.path.dirname(path) != null);

    var disk = DiskFileService.init(allocator, io);
    defer disk.deinit();
    var text_files = TextFileService.init(allocator, &disk);
    defer text_files.deinit();
    try text_files.write(path, "one");

    var resolved = try text_files.resolve(path, true);
    defer resolved.deinit(allocator);
    const loaded: editor_mod.LoadedText = .{
        .text = resolved.text,
        .encoding_name = @tagName(resolved.encoding),
        .absolute_path = resolved.absolute_path,
        .disk_version = resolved.disk_version,
    };
    const editor = try editor_all.createFromLoadedText(allocator, io, &loaded, path, 40, 8, .{});
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    const model = try TextFileEditorModel.attach(allocator, &text_files, editor.document, null);
    try testing.expect(!model.isDirty());
    {
        const line = try editor.model.getLineContent(1);
        defer line.deinit();
        try testing.expectEqualStrings("one", line.items);
    }
    try testing.expect(!editor.isDirty());

    var dirty_events: usize = 0;
    editor.document.dirty_listeners.append(editor.allocator, .{
        .context = &dirty_events,
        .callback = struct {
            fn changed(context: *anyopaque) void {
                const count: *usize = @ptrCast(@alignCast(context));
                count.* += 1;
            }
        }.changed,
    }) catch {};

    try editor.insertText("two");
    try testing.expect(model.isDirty());
    try testing.expect(editor.isDirty());
    const dirty_before_save = dirty_events;
    try model.save();
    try testing.expect(!model.isDirty());
    try testing.expect(!editor.isDirty());
    try testing.expect(dirty_events > dirty_before_save);

    const saved = try text_files.read(path, allocator);
    defer allocator.free(saved);
    try testing.expectEqualStrings("twoone", saved);

    // A clean save does not publish another dirty transition.
    try model.save();
    try testing.expectEqual(dirty_events, dirty_before_save + 1);

    // A watcher event for identical disk contents must still allow saving.
    try editor.insertText("!");
    try text_files.write(path, saved);
    editor.document.markConflict();
    try model.save();

    // A same-length rewrite conflicts even if the buffer and disk are both
    // dirty before the queued change notification is handled.
    try editor.insertText("?");
    try text_files.write(path, "changed");
    {
        const file = try tmp.dir.openFile(io, "tracked.txt", .{ .mode = .read_write });
        defer file.close(io);
        // Keep the changed stamp distinct even on coarse-resolution filesystems.
        try file.setTimestamps(io, .{ .modify_timestamp = .{ .new = .{ .nanoseconds = 1_600_000_000 * std.time.ns_per_s } } });
    }
    try testing.expectError(error.FileModifiedSince, model.save());
    try testing.expect(model.isDirty());
    const preserved = try text_files.read(path, allocator);
    defer allocator.free(preserved);
    try testing.expectEqualStrings("changed", preserved);
}

test "TextFileEditorModel preserves CRLF and BOM encodings across save" {
    const allocator = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tempPath(allocator, &tmp, "encoded.txt");
    defer allocator.free(path);

    var disk = DiskFileService.init(allocator, io);
    defer disk.deinit();
    var text_files = TextFileService.init(allocator, &disk);
    defer text_files.deinit();
    try text_files.writeWithEncoding(path, "a\r\nb\r\n", .utf8_with_bom);

    var resolved = try text_files.resolve(path, true);
    defer resolved.deinit(allocator);
    const loaded: editor_mod.LoadedText = .{
        .text = resolved.text,
        .encoding_name = @tagName(resolved.encoding),
        .absolute_path = resolved.absolute_path,
        .disk_version = resolved.disk_version,
    };
    const editor = try editor_all.createFromLoadedText(allocator, io, &loaded, path, 40, 8, .{});
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    const model = try TextFileEditorModel.attach(allocator, &text_files, editor.document, null);
    try testing.expectEqualStrings("utf8_with_bom", editor.getEncoding());
    try testing.expectEqualStrings("a\r\nb\r\n", resolved.text);

    try editor.insertText("X");
    try model.save();
    var buffer: [64]u8 = undefined;
    const bytes = try tmp.dir.readFile(io, "encoded.txt", &buffer);
    try testing.expectEqualStrings("\xEF\xBB\xBFXa\r\nb\r\n", bytes);
}

test "TextFileEditorModel changing the encoding controls the next save" {
    const allocator = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tempPath(allocator, &tmp, "encoding.txt");
    defer allocator.free(path);

    var disk = DiskFileService.init(allocator, io);
    defer disk.deinit();
    var text_files = TextFileService.init(allocator, &disk);
    defer text_files.deinit();

    const editor = try editor_all.createFromText(allocator, io, "hi", path, 40, 8);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    _ = try TextFileEditorModel.attach(allocator, &text_files, editor.document, null);
    try testing.expectEqualStrings("utf8", editor.getEncoding());
    editor.setEncoding("utf8_with_bom");
    try editor.save();

    var buffer: [64]u8 = undefined;
    try testing.expectEqualStrings("\xEF\xBB\xBFhi", try tmp.dir.readFile(io, "encoding.txt", &buffer));

    var resolved = try text_files.resolve(path, false);
    defer resolved.deinit(allocator);
    try testing.expectEqualStrings("utf8_with_bom", @tagName(resolved.encoding));
    try testing.expectEqualStrings("hi", resolved.text);
}

test "TextFileEditorModel reopening a missing file loads empty and creates it on save" {
    const allocator = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tempPath(allocator, &tmp, "new.txt");
    defer allocator.free(path);

    var disk = DiskFileService.init(allocator, io);
    defer disk.deinit();
    var text_files = TextFileService.init(allocator, &disk);
    defer text_files.deinit();

    var resolved = try text_files.resolve(path, true);
    defer resolved.deinit(allocator);
    try testing.expectEqualStrings("", resolved.text);
    const loaded: editor_mod.LoadedText = .{
        .text = resolved.text,
        .encoding_name = @tagName(resolved.encoding),
        .absolute_path = resolved.absolute_path,
        .disk_version = resolved.disk_version,
    };
    const editor = try editor_all.createFromLoadedText(allocator, io, &loaded, path, 40, 8, .{});
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    _ = try TextFileEditorModel.attach(allocator, &text_files, editor.document, null);
    try testing.expectEqual(@as(usize, 1), editor.model.getLineCount());
    try testing.expect(!editor.isDirty());
    try editor.insertText("hi");
    try editor.save();

    var buffer: [64]u8 = undefined;
    try testing.expectEqualStrings("hi", try tmp.dir.readFile(io, "new.txt", &buffer));
    const saved = editor.document.disk_version.?;
    const stat = try tmp.dir.statFile(io, "new.txt", .{});
    try testing.expectEqual(stat.mtime, saved.mtime.?);
    try editor.insertText("!");
    try editor.save();
    try testing.expectEqualStrings("hi!", try tmp.dir.readFile(io, "new.txt", &buffer));
}

test "TextFileEditorModel runs save participants before the snapshot" {
    const allocator = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tempPath(allocator, &tmp, "participants.txt");
    defer allocator.free(path);

    var disk = DiskFileService.init(allocator, io);
    defer disk.deinit();
    var text_files = TextFileService.init(allocator, &disk);
    defer text_files.deinit();
    try text_files.write(path, "initial");

    const Participant = struct {
        count: usize = 0,
        fail: bool = false,

        fn participate(context: *anyopaque, model: *@import("../../../../../editor/common/model/textModel.zig").TextModel, _: std.Io) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.count += 1;
            if (self.fail) return error.Canceled;
            var operations = [_]@import("../../../../../editor/common/model.zig").IdentifiedSingleEditOperation{
                .init(model.getFullModelRange(), @import("../../../../../base/common/strings.zig").String.initBorrowed("participant")),
            };
            _ = try model.applyEdits(&operations, false);
        }
    };
    var participant = Participant{};
    try text_files.addDocumentSaveParticipant(.{ .context = &participant, .participate = Participant.participate });

    var resolved = try text_files.resolve(path, true);
    defer resolved.deinit(allocator);
    const loaded: editor_mod.LoadedText = .{
        .text = resolved.text,
        .encoding_name = @tagName(resolved.encoding),
        .absolute_path = resolved.absolute_path,
        .disk_version = resolved.disk_version,
    };
    const editor = try editor_all.createFromLoadedText(allocator, io, &loaded, path, 40, 8, .{});
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    const model = try TextFileEditorModel.attach(allocator, &text_files, editor.document, null);
    try editor.insertText("!");

    try model.save();
    try testing.expectEqual(@as(usize, 1), participant.count);
    const saved = try text_files.read(path, allocator);
    defer allocator.free(saved);
    try testing.expectEqualStrings("participant", saved);
    try testing.expect(!editor.isDirty());

    // A canceled participant aborts the save before the snapshot; upstream
    // treats cancellation differently from other participant failures.
    try editor.insertText("?");
    participant.fail = true;
    try testing.expectError(error.Canceled, model.save());
    try testing.expect(editor.isDirty());
    const unchanged = try text_files.read(path, allocator);
    defer allocator.free(unchanged);
    try testing.expectEqualStrings("participant", unchanged);
}

test "TextFileEditorModel cancellation of a suspended save does not write the snapshot" {
    const allocator = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "save.txt", .data = "hello" });
    const path = try tempPath(allocator, &tmp, "save.txt");
    defer allocator.free(path);

    var runtime = try @import("ui").WorkerIo.init(allocator, io, .{});
    defer runtime.deinit();
    var queue = dispatch.Queue.initWithWorkerIo(&runtime);
    var disk = DiskFileService.init(allocator, io);
    defer disk.deinit();
    var text_files = TextFileService.init(allocator, &disk);
    defer text_files.deinit();

    const Probe = struct {
        entered: bool = false,
        finished: bool = false,
        result: ?anyerror!bool = null,
        callbacks: usize = 0,
        ready: std.Io.Event = .unset,

        fn participant(context: *anyopaque, _: *@import("../../../../../editor/common/model/textModel.zig").TextModel, serial: std.Io) !void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.entered = true;
            try self.ready.wait(serial);
            self.finished = true;
        }

        fn saved(context: *anyopaque, result: anyerror!bool) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.result = result;
            self.callbacks += 1;
        }
    };
    var probe: Probe = .{};
    try text_files.addDocumentSaveParticipant(.{ .context = &probe, .participate = Probe.participant });

    const editor = try editor_all.createFromText(allocator, io, "hello", path, 40, 8);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    const model = try TextFileEditorModel.attach(allocator, &text_files, editor.document, &queue);
    try editor.insertText("X");
    try model.requestSave(.{ .context = &probe, .complete = Probe.saved });
    try model.requestSave(.{ .context = &probe, .complete = Probe.saved });
    _ = queue.dispatch(time_compat.milliTimestamp(io));
    try testing.expect(probe.entered and !probe.finished);
    try testing.expect(probe.result == null);
    model.cancelPendingSave();
    try testing.expectError(error.Canceled, probe.result.?);
    try testing.expectEqual(@as(usize, 2), probe.callbacks);
    try testing.expect(editor.isDirty());
    var buffer: [64]u8 = undefined;
    try testing.expectEqualStrings("hello", try tmp.dir.readFile(io, "save.txt", &buffer));

    // A new save can proceed after the canceled operation is joined.
    probe.result = null;
    probe.ready.set(queue.io);
    try model.requestSave(.{ .context = &probe, .complete = Probe.saved });
    const deadline = time_compat.milliTimestamp(io) + 5_000;
    while (probe.result == null and time_compat.milliTimestamp(io) < deadline) {
        _ = queue.dispatch(time_compat.milliTimestamp(io));
        io.sleep(.fromMilliseconds(1), .awake) catch {};
    }
    try testing.expect(probe.result != null);
    try testing.expect(try probe.result.?);
    try testing.expect(probe.finished and !editor.isDirty());
    try testing.expectEqualStrings("Xhello", try tmp.dir.readFile(io, "save.txt", &buffer));
}

test "TextFileEditorModel queues a follow-up save requested while a disk write is in flight" {
    const allocator = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "queued.txt", .data = "hello" });
    const path = try tempPath(allocator, &tmp, "queued.txt");
    defer allocator.free(path);

    var runtime = try @import("ui").WorkerIo.init(allocator, io, .{});
    defer runtime.deinit();
    var queue = dispatch.Queue.initWithWorkerIo(&runtime);
    var disk = DiskFileService.init(allocator, io);
    defer disk.deinit();
    var text_files = TextFileService.init(allocator, &disk);
    defer text_files.deinit();

    const editor = try editor_all.createFromText(allocator, io, "hello", path, 40, 8);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    const model = try TextFileEditorModel.attach(allocator, &text_files, editor.document, &queue);

    const Listener = struct {
        results: usize = 0,
        last: ?anyerror!bool = null,
        fn complete(context: *anyopaque, result: anyerror!bool) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.results += 1;
            self.last = result;
        }
    };
    var first: Listener = .{};
    var second: Listener = .{};

    try editor.insertText("X");
    try model.requestSave(.{ .context = &first, .complete = Listener.complete });
    // Advance the save fiber past participants into the detached disk write.
    _ = queue.dispatch(time_compat.milliTimestamp(io));
    try testing.expect(model.pending_save != null);
    try testing.expect(!model.saving_participants);

    // Edit and save again while the first write is still pending.
    try editor.insertText("Y");
    try model.requestSave(.{ .context = &second, .complete = Listener.complete });
    try testing.expect(model.queued_save != null);

    const deadline = time_compat.milliTimestamp(io) + 5_000;
    while ((first.results == 0 or second.results == 0) and time_compat.milliTimestamp(io) < deadline) {
        _ = queue.dispatch(time_compat.milliTimestamp(io));
        io.sleep(.fromMilliseconds(1), .awake) catch {};
    }
    try testing.expectEqual(@as(usize, 1), first.results);
    try testing.expectEqual(@as(usize, 1), second.results);
    try testing.expect(try second.last.?);
    try testing.expect(!editor.isDirty());
    var buffer: [64]u8 = undefined;
    try testing.expectEqualStrings("XYhello", try tmp.dir.readFile(io, "queued.txt", &buffer));
}

test "TextFileEditorModel supports soft and hard revert" {
    const allocator = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tempPath(allocator, &tmp, "revert.txt");
    defer allocator.free(path);

    var disk = DiskFileService.init(allocator, io);
    defer disk.deinit();
    var text_files = TextFileService.init(allocator, &disk);
    defer text_files.deinit();
    try text_files.write(path, "on disk");

    var resolved = try text_files.resolve(path, true);
    defer resolved.deinit(allocator);
    const loaded: editor_mod.LoadedText = .{
        .text = resolved.text,
        .encoding_name = @tagName(resolved.encoding),
        .absolute_path = resolved.absolute_path,
        .disk_version = resolved.disk_version,
    };
    const editor = try editor_all.createFromLoadedText(allocator, io, &loaded, path, 40, 8, .{});
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    const model = try TextFileEditorModel.attach(allocator, &text_files, editor.document, null);

    try editor.insertText("dirty");
    try model.revert(true);
    {
        const line = try editor.model.getLineContent(1);
        defer line.deinit();
        try testing.expectEqualStrings("dirtyon disk", line.items);
    }
    try testing.expect(!editor.isDirty());

    try editor.insertText("again");
    try model.revert(false);
    try testing.expect(!editor.isDirty());
    const line = try editor.model.getLineContent(1);
    defer line.deinit();
    try testing.expectEqualStrings("on disk", line.items);
}

// Port of "orphaned tracking" in workingCopy/test/browser/resourceWorkingCopy.test.ts,
// with the same validation for text files and a deterministic window clock.
test "TextFileEditorModel: orphaned tracking preserves edits and ignores false deletes" {
    const a = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "note.txt", .data = "old" });
    const path = try tmp.dir.realPathFileAlloc(io, "note.txt", a);
    defer a.free(path);
    const service = @import("../../../../../platform/files/common/fileService.zig");
    var registry = service.ProviderFileService.init(a);
    defer registry.deinit();
    var disk = @import("../../../../../platform/files/node/diskFileSystemProvider.zig").DiskFileSystemProvider.init(a, io);
    defer disk.deinit();
    const files = registry.interface();
    const registration = try files.registerProvider("file", disk.interface());
    defer registration.dispose();
    var text_files = TextFileService.init(a, &disk.files);
    defer text_files.deinit();
    var queue = dispatch.Queue{ .io = io };
    defer queue.deinitWindowEvents();
    const document = try editor_mod.EditorDocument.createFromText(a, io, path, "local edits", null);
    defer document.release();
    const model = try TextFileEditorModel.attach(a, &text_files, document, &queue);
    try model.bindFileService(files);
    document.setFileDirty(true);
    var changes: usize = 0;
    _ = try model.on_did_change_orphaned.listen(&changes, struct {
        fn changed(_: *TextFileEditorModel, count: *usize) !void {
            count.* += 1;
        }
    }.changed);
    const parent = std.fs.path.dirname(path).?;
    disk.emitFileChanges(&.{.{ .type = .DELETED, .resource = parent }});
    const at = model.orphan_check.at.?;
    _ = queue.dispatch(at - 1);
    try testing.expect(model.orphan_check.at != null);
    _ = queue.dispatch(at);
    try testing.expect(!model.isOrphaned());
    try testing.expectEqual(0, changes);

    try tmp.dir.deleteFile(io, "note.txt");
    disk.emitFileChanges(&.{.{ .type = .DELETED, .resource = parent }});
    _ = queue.dispatch(model.orphan_check.at.?);
    try testing.expect(model.isOrphaned());
    try testing.expect(model.isDirty());
    try testing.expectEqual(1, changes);
    const backup = try model.interface().backup(a);
    defer backup.deinit(a);
    try testing.expectEqualStrings("local edits", backup.content);

    try model.save();
    try testing.expect(!model.isOrphaned());
    try testing.expect(!model.isDirty());
    try testing.expectEqual(2, changes);
    const saved = try tmp.dir.readFileAlloc(io, "note.txt", a, .unlimited);
    defer a.free(saved);
    try testing.expectEqualStrings("local edits", saved);

    try model.interface().restoreBackup(.{ .content = backup.content, .meta = backup.meta });
    try testing.expect(model.isOrphaned());
    disk.emitFileChanges(&.{.{ .type = .ADDED, .resource = path }});
    try testing.expect(!model.isOrphaned());
    try testing.expect(model.isDirty());
    try testing.expectEqual(4, changes);

    disk.emitFileChanges(&.{.{ .type = .DELETED, .resource = path }});
    const pending = model.orphan_check.at.?;
    model.destroy();
    _ = queue.dispatch(pending);
    try testing.expectEqual(4, changes);
}

test "TextFileEditorModel detaches and frees itself when its document is disposed" {
    const allocator = testing.allocator;
    var disk = DiskFileService.init(allocator, testing.io);
    defer disk.deinit();
    var text_files = TextFileService.init(allocator, &disk);
    defer text_files.deinit();

    const document = try editor_mod.EditorDocument.createFromText(allocator, testing.io, "gone", "/dispose.txt", null);
    const model = try TextFileEditorModel.attach(allocator, &text_files, document, null);
    try testing.expect(document.file_lifecycle != null);
    try testing.expectEqualStrings("workbench.editors.files.textFileEditor", model.interface().getTypeId());
    document.release();
    try testing.expect(true);
}

test "TextFileEditorModel: working copy reference survives closing one of its shared views" {
    const allocator = testing.allocator;
    const WorkingCopyService = @import("../../../workingCopy/common/workingCopyService.zig").WorkingCopyService;
    var service = WorkingCopyService.init(allocator);
    defer service.deinit();
    const first = try editor_all.createFromText(allocator, testing.io, "original", "a.txt", 40, 8);
    const second = try Editor.createViewFromEditor(first, 40, 8);
    defer {
        second.deinit();
        allocator.destroy(second);
    }
    const first_copy = text_file_model.workingCopyInterface(first.document);
    const second_copy = text_file_model.workingCopyInterface(second.document);
    try testing.expectEqual(first_copy.context, second_copy.context);
    try service.acquireWorkingCopy(first_copy);
    try service.acquireWorkingCopy(second_copy);
    try testing.expectEqual(@as(usize, 1), service.registrations.items.len);
    try testing.expect(service.releaseWorkingCopy(first_copy));
    first.deinit();
    allocator.destroy(first);
    try testing.expectEqual(@as(usize, 1), service.registrations.items.len);
    try second.insertText("x");
    try testing.expect(service.hasDirty());
    try testing.expectEqual(@as(usize, 1), service.dirtyCount());
    try second.undo();
    try testing.expect(!service.hasDirty());
    try testing.expect(service.releaseWorkingCopy(second_copy));
    try testing.expectEqual(@as(usize, 0), service.registrations.items.len);
}

test "TextFileEditorModel overwrite ignores modified-since after a blocked save" {
    const allocator = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "overwrite.txt", .data = "hello" });
    const path = try tempPath(allocator, &tmp, "overwrite.txt");
    defer allocator.free(path);

    var disk = DiskFileService.init(allocator, io);
    defer disk.deinit();
    var text_files = TextFileService.init(allocator, &disk);
    defer text_files.deinit();

    var resolved = try text_files.resolve(path, true);
    defer resolved.deinit(allocator);
    const loaded: editor_mod.LoadedText = .{
        .text = resolved.text,
        .encoding_name = @tagName(resolved.encoding),
        .absolute_path = resolved.absolute_path,
        .disk_version = resolved.disk_version,
    };
    const editor = try editor_all.createFromLoadedText(allocator, io, &loaded, path, 40, 8, .{});
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    const model = try TextFileEditorModel.attach(allocator, &text_files, editor.document, null);

    try editor.insertText("X");
    try tmp.dir.writeFile(io, .{ .sub_path = "overwrite.txt", .data = "external disk version with different length" });
    {
        const file = try tmp.dir.openFile(io, "overwrite.txt", .{ .mode = .read_write });
        defer file.close(io);
        try file.setTimestamps(io, .{ .modify_timestamp = .{ .new = .{ .nanoseconds = 1_600_000_000 * std.time.ns_per_s } } });
    }

    try testing.expectError(error.FileModifiedSince, model.requestSave(null));
    try testing.expect(editor.document.conflict);
    try testing.expectError(error.FileModifiedSince, model.requestSave(null));
    try testing.expect(model.isDirty());

    const Probe = struct {
        calls: usize = 0,
        saved: bool = false,
        fn complete(context: *anyopaque, result: anyerror!bool) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.calls += 1;
            self.saved = result catch false;
        }
    };
    var probe: Probe = .{};
    try model.requestSaveWithOptions(.{ .ignore_modified_since = true }, .{ .context = &probe, .complete = Probe.complete });
    try testing.expectEqual(@as(usize, 1), probe.calls);
    try testing.expect(probe.saved);
    try testing.expect(!model.isDirty());
    try testing.expect(!editor.document.conflict);

    var buffer: [128]u8 = undefined;
    try testing.expectEqualStrings("Xhello", try tmp.dir.readFile(io, "overwrite.txt", &buffer));
    try model.save();
}

test "TextFileEditorModel backup meta ignores legacy conflict flag on restore" {
    const allocator = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "legacy-backup.txt", .data = "one\n" });
    const path = try tempPath(allocator, &tmp, "legacy-backup.txt");
    defer allocator.free(path);

    var disk = DiskFileService.init(allocator, io);
    defer disk.deinit();
    var text_files = TextFileService.init(allocator, &disk);
    defer text_files.deinit();

    var resolved = try text_files.resolve(path, true);
    defer resolved.deinit(allocator);
    const loaded: editor_mod.LoadedText = .{
        .text = resolved.text,
        .encoding_name = @tagName(resolved.encoding),
        .absolute_path = resolved.absolute_path,
        .disk_version = resolved.disk_version,
    };
    const editor = try editor_all.createFromLoadedText(allocator, io, &loaded, path, 40, 8, .{});
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    const model = try TextFileEditorModel.attach(allocator, &text_files, editor.document, null);

    const LegacyMeta = struct {
        encoding: []const u8,
        language: []const u8,
        disk_version: @import("../../../../../platform/files/common/files.zig").FileVersion,
        conflict: bool,
        orphaned: bool,
    };
    const meta_json = try std.json.Stringify.valueAlloc(allocator, LegacyMeta{
        .encoding = "utf8",
        .language = "plaintext",
        .disk_version = resolved.disk_version,
        .conflict = true,
        .orphaned = false,
    }, .{});
    defer allocator.free(meta_json);

    // Disk advanced after the backup was recorded.
    try tmp.dir.writeFile(io, .{ .sub_path = "legacy-backup.txt", .data = "newer disk content with more bytes\n" });
    {
        const file = try tmp.dir.openFile(io, "legacy-backup.txt", .{ .mode = .read_write });
        defer file.close(io);
        try file.setTimestamps(io, .{ .modify_timestamp = .{ .new = .{ .nanoseconds = 1_600_000_000 * std.time.ns_per_s } } });
    }

    try text_file_model.restoreBackup(editor.document, .{ .content = "backup text\n", .meta = meta_json });
    try testing.expect(!editor.document.conflict);
    try testing.expect(model.isDirty());
    try testing.expectError(error.FileModifiedSince, model.requestSave(null));
    try testing.expect(editor.document.conflict);

    // Saving once clears conflict on the next backup; meta never writes it.
    try model.requestSaveWithOptions(.{ .ignore_modified_since = true }, null);
    try testing.expect(!editor.document.conflict);
    const copy = text_file_model.workingCopyInterface(editor.document);
    var content = try copy.backup(allocator);
    defer content.deinit(allocator);
    try testing.expect(content.meta != null);
    try testing.expect(std.mem.indexOf(u8, content.meta.?, "conflict") == null);

    var buffer: [64]u8 = undefined;
    try testing.expectEqualStrings("backup text\n", try tmp.dir.readFile(io, "legacy-backup.txt", &buffer));
}

test "TextFileEditorModel setEncoding decodes disk, refuses dirty reopen and encodes immediately" {
    const a = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tempPath(a, &tmp, "guide.txt");
    defer a.free(path);
    var disk = DiskFileService.init(a, io);
    defer disk.deinit();
    var files = TextFileService.init(a, &disk);
    defer files.deinit();
    const raw = "\xd0\xf2\xc4\xbb\r\n\x94\x39\xfc\x36\r\n";
    try files.write(path, raw);
    var loaded = try files.resolve(path, false);
    defer loaded.deinit(a);
    const editor = try editor_all.createFromLoadedText(a, io, &.{
        .text = loaded.text,
        .encoding_name = @tagName(loaded.encoding),
        .absolute_path = loaded.absolute_path,
        .disk_version = loaded.disk_version,
    }, path, 40, 8, .{});
    defer {
        editor.deinit();
        a.destroy(editor);
    }
    const model = try TextFileEditorModel.attach(a, &files, editor.document, null);
    try model.setEncoding(.gb18030, .decode);
    try testing.expect(!model.isDirty());
    const first = try editor.model.getLineContent(1);
    defer first.deinit();
    try testing.expectEqualStrings("序幕", first.items);
    var buffer: [64]u8 = undefined;
    try testing.expectEqualStrings(raw, try tmp.dir.readFile(io, "guide.txt", &buffer));
    try editor.insertText("!");
    try testing.expectError(error.DirtyTextDocument, model.setEncoding(.utf8, .decode));
    try testing.expect(model.isDirty());
    try testing.expectEqualStrings("gb18030", editor.getEncoding());
    try model.revert(false);
    try testing.expectEqualStrings("gb18030", editor.getEncoding());
    try model.setEncoding(.utf8, .encode);
    try testing.expect(!model.isDirty());
    try testing.expectEqualStrings("序幕\r\n😀\r\n", try tmp.dir.readFile(io, "guide.txt", &buffer));
    try model.setEncoding(.gb18030, .encode);
    try testing.expectEqualStrings(raw, try tmp.dir.readFile(io, "guide.txt", &buffer));
}

test "encoding: TextFileEditorModel stream versions cover raw bytes across reads and saves" {
    const a = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tempPath(a, &tmp, "stream.txt");
    defer a.free(path);
    var disk = DiskFileService.init(a, io);
    defer disk.deinit();
    var files = TextFileService.init(a, &disk);
    defer files.deinit();
    const text = try a.alloc(u8, 32770);
    defer a.free(text);
    @memset(text, 'a');
    @memcpy(text[511..515], "😀");
    @memcpy(text[8191..8195], "😀");
    @memcpy(text[8703..8707], "😀");
    @memcpy(text[text.len - 3 ..], "序");

    const editor = try editor_all.createFromText(a, io, text, path, 80, 8);
    defer {
        editor.deinit();
        a.destroy(editor);
    }
    const model = try TextFileEditorModel.attach(a, &files, editor.document, null);
    try model.setEncoding(.gb18030, .encode);
    const raw = try disk.readFileWithVersion(path);
    defer a.free(raw.bytes);
    try testing.expectEqual(raw.version.content_hash, editor.document.disk_version.?.content_hash);
    try testing.expectEqual(raw.version.size, editor.document.disk_version.?.size);
    try testing.expectEqualStrings("\x94\x39\xfc\x36", raw.bytes[8191..8195]);
    try testing.expectEqualStrings("\xd0\xf2", raw.bytes[raw.bytes.len - 2 ..]);
    var loaded = try files.readWithOptions(path, a, .{ .preferred = .gb18030 });
    defer loaded.deinit(a);
    try testing.expectEqualStrings(text, loaded.text);
    try testing.expectEqual(raw.version, loaded.disk_version);
}
