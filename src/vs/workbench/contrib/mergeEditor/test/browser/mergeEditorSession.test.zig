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
