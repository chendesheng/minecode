// Terminal integration test for the merge-editor launch path. Upstream's
// `mergeEditorInputModel` tests run against the browser `ITextFileService`;
// this port exercises the same model through the workspace result document and
// verifies the `--merge` contract: resolve a conflict, save the result, and do
// not modify the three source files.
const std = @import("std");
const Io = std.Io;
const EditorDocument = @import("../../../../../editor/browser/widget/codeEditor/codeEditorWidgetTerminal.zig").EditorDocument;
const session_mod = @import("../../browser/mergeEditorSession.zig");
const modified = @import("../../browser/model/modifiedBaseRange.zig");

fn tempRoot(tmp: *std.testing.TmpDir, io: Io, buffer: *[std.Io.Dir.max_path_bytes]u8) ![]const u8 {
    const length = try tmp.dir.realPath(io, buffer);
    return buffer[0..length];
}

fn writeFile(io: Io, path: []const u8, data: []const u8) !void {
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = data });
}

fn readFile(allocator: std.mem.Allocator, io: Io, path: []const u8) ![]u8 {
    return std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(1024 * 1024));
}

test "mergeEditorSession: resolves a conflict, saves the result and leaves inputs unchanged" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = try tempRoot(&tmp, io, &buffer);

    const base_path = try std.fs.path.join(allocator, &.{ root, "base.txt" });
    defer allocator.free(base_path);
    const input1_path = try std.fs.path.join(allocator, &.{ root, "input1.txt" });
    defer allocator.free(input1_path);
    const input2_path = try std.fs.path.join(allocator, &.{ root, "input2.txt" });
    defer allocator.free(input2_path);
    const result_path = try std.fs.path.join(allocator, &.{ root, "result.txt" });
    defer allocator.free(result_path);

    const base_text = "a\nb\nc\n";
    const input1_text = "a\nX\nc\n";
    const input2_text = "a\nY\nc\n";
    const result_text = "a\n<<<<<<< HEAD\nX\n=======\nY\n>>>>>>> branch\nc\n";
    try writeFile(io, base_path, base_text);
    try writeFile(io, input1_path, input1_text);
    try writeFile(io, input2_path, input2_text);
    try writeFile(io, result_path, result_text);

    const result_document = try EditorDocument.createFromText(allocator, io, result_path, result_text, .{ .scheme = "file", .path = .{ .raw = result_path } });
    defer result_document.release();

    const session = try session_mod.MergeEditorSession.create(
        allocator,
        io,
        base_path,
        input1_path,
        input2_path,
        result_path,
        result_document,
        null,
    );
    defer session.deinit();

    try std.testing.expectEqual(@as(usize, 1), session.conflictCount());
    try std.testing.expectEqual(@as(usize, 1), session.unhandledConflictCount());
    try std.testing.expectEqual(@as(?usize, 0), session.nextConflict());

    try session.acceptConflict(0, modified.InputNumber.input1);
    try std.testing.expectEqual(@as(usize, 0), session.unhandledConflictCount());
    var value = try result_document.model.getValue(null, false);
    defer value.deinit();
    try std.testing.expectEqualStrings("a\nX\nc\n", value.items);

    try session.save();
    const saved = try readFile(allocator, io, result_path);
    defer allocator.free(saved);
    try std.testing.expectEqualStrings("a\nX\nc\n", saved);

    const base_after = try readFile(allocator, io, base_path);
    defer allocator.free(base_after);
    const input1_after = try readFile(allocator, io, input1_path);
    defer allocator.free(input1_after);
    const input2_after = try readFile(allocator, io, input2_path);
    defer allocator.free(input2_after);
    try std.testing.expectEqualStrings(base_text, base_after);
    try std.testing.expectEqualStrings(input1_text, input1_after);
    try std.testing.expectEqualStrings(input2_text, input2_after);
}

test "mergeEditorSession: toggling the accepted input and resetting follows the model state" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = try tempRoot(&tmp, io, &buffer);

    const base_path = try std.fs.path.join(allocator, &.{ root, "base.txt" });
    defer allocator.free(base_path);
    const input1_path = try std.fs.path.join(allocator, &.{ root, "input1.txt" });
    defer allocator.free(input1_path);
    const input2_path = try std.fs.path.join(allocator, &.{ root, "input2.txt" });
    defer allocator.free(input2_path);
    const result_path = try std.fs.path.join(allocator, &.{ root, "result.txt" });
    defer allocator.free(result_path);

    try writeFile(io, base_path, "a\nb\nc\n");
    try writeFile(io, input1_path, "a\nX\nc\n");
    try writeFile(io, input2_path, "a\nY\nc\n");
    try writeFile(io, result_path, "a\nb\nc\n");

    const result_document = try EditorDocument.createFromText(allocator, io, result_path, "a\nb\nc\n", .{ .scheme = "file", .path = .{ .raw = result_path } });
    defer result_document.release();

    const session = try session_mod.MergeEditorSession.create(allocator, io, base_path, input1_path, input2_path, result_path, result_document, null);
    defer session.deinit();

    try std.testing.expect(session.conflictCount() >= 1);
    try session.toggleConflict(0, .input1);
    var value = try result_document.model.getValue(null, false);
    defer value.deinit();
    try std.testing.expectEqualStrings("a\nX\nc\n", value.items);

    try session.toggleConflict(0, .input2);
    value.deinit();
    value = try result_document.model.getValue(null, false);
    try std.testing.expectEqualStrings("a\nY\nc\n", value.items);

    try session.reset();
    try session.save();
    const saved = try readFile(allocator, io, result_path);
    defer allocator.free(saved);
    try std.testing.expect(std.mem.indexOf(u8, saved, "b") != null);
}

test "merge editor creates a missing result and preserves existing data" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [Io.Dir.max_path_bytes]u8 = undefined;
    const dir = buffer[0..try tmp.dir.realPath(io, &buffer)];
    const result = try std.fs.path.join(a, &.{ dir, "result.txt" });
    const MergeEditorInput = @import("../../browser/mergeEditorInput.zig").MergeEditorInput;
    const resources = MergeEditorInput.Resources{
        .input1 = "left",
        .input2 = "right",
        .base = "base",
        .result = result,
    };
    const input = MergeEditorInput{ .resources = resources };
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "result.txt", .{}));
    try input.ensureResultFile(io);
    try std.testing.expectEqual(0, (try tmp.dir.statFile(io, "result.txt", .{})).size);
    try tmp.dir.writeFile(io, .{ .sub_path = "result.txt", .data = "resolved" });
    try input.ensureResultFile(io);
    try std.testing.expectEqualStrings("resolved", try tmp.dir.readFile(io, "result.txt", &buffer));
}

pub fn MountedTests(comptime Workbench: type, comptime createView: anytype) type {
    const fixture = @import("../../../../test/browser/workbenchTestServices.zig");
    const TestWindow = fixture.TestWindow(Workbench, createView);
    const seedFile = fixture.seedFile;
    const ui = @import("ui");
    const time_compat = @import("../../../../../base/common/timeCompat.zig");
    const MergeEditor = @import("../../browser/view/mergeEditor.zig").MergeEditor;
    return struct {
        test "Workbench: merge commands follow the active result pane and release it on close" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const base = try seedFile(allocator, io, &tmp, "base.txt", "a\nb\nc\n");
            defer allocator.free(base);
            const left = try seedFile(allocator, io, &tmp, "left.txt", "a\nX\nc\n");
            defer allocator.free(left);
            const right = try seedFile(allocator, io, &tmp, "right.txt", "a\nY\nc\n");
            defer allocator.free(right);
            const result = try seedFile(allocator, io, &tmp, "result.txt", "a\n<<<<<<< HEAD\nX\n=======\nY\n>>>>>>> branch\nc\n");
            defer allocator.free(result);
            const window = try TestWindow.init(allocator, io, &.{result}, 80, 20);
            defer window.deinit();
            const wb = window.workbench;
            var merge = MergeEditor{};
            defer merge.deinit();
            const tab = wb.activeTab().?;
            const keys = &wb.context_keys;
            const resolver = try wb.window_keybindings.get();
            const events = wb.editor_api.on_did_active_editor_change;
            const before = events.listenerCount();
            const missing = try std.fs.path.join(allocator, &.{ std.fs.path.dirname(left).?, "missing.txt" });
            defer allocator.free(missing);
            try std.testing.expectError(error.FileNotFound, merge.setInput(.{
                .base = base,
                .input1 = missing,
                .input2 = right,
                .result = result,
            }, &wb.editor_opening, wb.editor_api, keys.interface()));
            try std.testing.expect(merge.tab == null);
            try std.testing.expect(tab.merge_editor == null);
            try std.testing.expectEqual(before, events.listenerCount());
            try merge.setInput(.{
                .base = base,
                .input1 = left,
                .input2 = right,
                .result = result,
            }, &wb.editor_opening, wb.editor_api, keys.interface());
            const session = merge.input.input_model.?;
            try std.testing.expectEqual(tab.editor.document, session.result_document);
            try std.testing.expectEqual(session, try merge.input.resolve(allocator, io, tab.editor.document, wb.configuration_api));
            try std.testing.expectEqualStrings("Merge: conflict 1/1, 1 unhandled", wb.statusbar.model().findEntry("workbench.hint").?.item.text());
            try std.testing.expectEqual(before + 1, events.listenerCount());
            const doc = wb.ui_window.document();
            const toggle = ui.KeyEvent{ .key = .{ .char = '1' }, .mods = .{ .alt = true } };
            try std.testing.expectEqualStrings("merge.toggleActiveConflictInput1", resolver.softDispatch(toggle).commandId.?);
            try std.testing.expectEqualStrings("merge.goToNextUnhandledConflict", resolver.softDispatch(.{ .key = .f8 }).commandId.?);
            try std.testing.expectEqualStrings("merge.goToPreviousUnhandledConflict", resolver.softDispatch(.{ .key = .f7 }).commandId.?);
            try wb.openPath(base);
            try std.testing.expect(!merge.active);
            try std.testing.expectEqualStrings("", wb.statusbar.model().findEntry("workbench.hint").?.item.text());
            try std.testing.expect(!std.mem.eql(u8, "merge.toggleActiveConflictInput1", resolver.softDispatch(toggle).commandId orelse ""));
            try wb.commands.execute("merge.toggleActiveConflictInput1");
            try std.testing.expectEqual(1, session.unhandledConflictCount());
            try wb.openPath(result);
            var event = toggle;
            doc.dispatchEvent(&event);
            try std.testing.expect(event.default_prevented);
            try std.testing.expectEqual(0, session.unhandledConflictCount());
            try std.testing.expectEqualStrings("Merge: conflict 1/1, 0 unhandled", wb.statusbar.model().findEntry("workbench.hint").?.item.text());
            var save = ui.KeyEvent{ .key = .{ .char = 's' }, .mods = .{ .ctrl = true } };
            doc.dispatchEvent(&save);
            try std.testing.expect(save.default_prevented);
            var guard: usize = 0;
            while (tab.editor.document.isDirty() and guard < 2000) : (guard += 1) {
                _ = wb.window_events.dispatch(time_compat.milliTimestamp(io));
                std.Io.sleep(io, .fromMilliseconds(1), .awake) catch {};
            }
            const saved = try std.Io.Dir.cwd().readFileAlloc(io, result, allocator, .limited(1024));
            defer allocator.free(saved);
            try std.testing.expectEqualStrings("a\nX\nc\n", saved);
            try wb.commands.execute("workbench.action.closeActiveEditor");
            try std.testing.expect(merge.tab == null);
            try std.testing.expect(merge.input.input_model == null);
            try std.testing.expectEqual(before, events.listenerCount());
            try std.testing.expect(!std.mem.eql(u8, "merge.goToNextUnhandledConflict", resolver.softDispatch(.{ .key = .f8 }).commandId orelse ""));
        }
    };
}
