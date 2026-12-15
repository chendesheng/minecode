// Terminal snapshot input and diff pane integration cases for
// `src/vs/workbench/browser/parts/editor/textDiffEditor.ts`.
// The test root injects the real terminal editor view.
const editor_all = @import("../../../../../editor/editor.all.zig");
const std = @import("std");
const Io = std.Io;
const testing = std.testing;
const diff = @import("../../../../browser/parts/editor/textDiffEditor.zig");
const TextResourceEditorInput = diff.TextResourceEditorInput;

pub fn Tests(comptime View: type) type {
    return struct {
        const DiffView = diff.DiffView;
        test "TextResourceEditorInput: identity, read-only and no dirty state" {
            const allocator = testing.allocator;
            const original = try TextResourceEditorInput.init(allocator, testing.io, "/repo/a.zig", "HEAD", "a", .{ .scheme = "git", .path = .{ .raw = "/repo/a.zig" }, .query = .{ .raw = "HEAD" } });
            defer original.destroy();
            const modified = try TextResourceEditorInput.init(allocator, testing.io, "/repo/a.zig", "Working Tree", "b", .{ .scheme = "git", .path = .{ .raw = "/repo/a.zig" }, .query = .{ .raw = "working" } });
            defer modified.destroy();

            try testing.expectEqualStrings("a.zig", original.base.getName());
            try testing.expectEqualStrings("HEAD", original.base.getDescription(.SHORT).?);
            try testing.expect(original.base.isReadonly());
            try testing.expect(!original.base.isDirty());
            try testing.expect(original.base.matches(.{ .input = &original.base }));
            try testing.expect(!original.base.matches(.{ .input = &modified.base }));
            try testing.expect((try original.base.save(0)) != null);
        }

        test "DiffView: shares a file input and forwards its dirty state without replacing it on refresh" {
            const FileInput = @import("../../../../contrib/files/browser/editors/fileEditorInput.zig").FileEditorInput;
            const allocator = testing.allocator;
            const source = try editor_all.createFromText(allocator, testing.io, "modified\nend", "/repo/a.zig", 80, 8);
            defer {
                source.deinit();
                allocator.destroy(source);
            }
            const file = try FileInput.init(allocator, source.document);
            defer file.deinit();
            const view = try DiffView.createWithSources(.{ .view_factory = View.createHandle }, allocator, testing.io, .{ .original_path = "/repo/a.zig", .modified_path = "/repo/a.zig", .original_label = "HEAD", .modified_label = "Working Tree" }, "original\nend", "modified\nend", 80, 8, .{}, .{ .modified = .{ .file = file } }, null);
            defer view.destroy();
            try testing.expectEqual(source.model, view.widget.modifiedModel());
            try testing.expect(!view.widget.modified_editor.isReadOnly());
            try testing.expect(!view.input().isReadonly());
            try testing.expectEqual(file.interface(), view.diff_input.modified);
            try view.widget.revert(view.widget.state().?.mappings[0].line_range_mapping);
            try testing.expect(view.input().isDirty());
            {
                const line = try source.model.getLineContent(1);
                defer line.deinit();
                try testing.expectEqualStrings("original", line.items);
            }
            try view.replace("first\nend", "stale disk content\nend", 80, 8, .{});
            try testing.expectEqual(source.model, view.widget.modifiedModel());
            {
                const line = try source.model.getLineContent(1);
                defer line.deinit();
                try testing.expectEqualStrings("original", line.items);
            }
            try testing.expect(view.input().isDirty());
            view.swapSides();
            try testing.expect(view.widget.modified_editor.isReadOnly());
            try testing.expect(!view.widget.original_editor.isReadOnly());
            try testing.expect(view.input().isReadonly());
            try testing.expect(!view.input().isDirty());
        }

        test "DiffView: opens a diff tab input with distinct snapshot keys" {
            const allocator = testing.allocator;
            const io = std.testing.io;
            const view = try DiffView.create(
                View.createHandle,
                allocator,
                io,
                .{
                    .original_path = "/repo/a.zig",
                    .modified_path = "/repo/a.zig",
                    .original_label = "HEAD",
                    .modified_label = "Working Tree",
                },
                "a\nb",
                "a\nB",
                80,
                10,
                .{},
            );
            defer view.destroy();

            try testing.expect(std.mem.indexOf(u8, view.input().getName(), "HEAD") != null);
            try testing.expect(std.mem.indexOf(u8, view.input().getName(), "Working Tree") != null);
            try testing.expect(view.widget.changeCount() == 1);
            try testing.expect(view.widget.modified_editor.isReadOnly());
            try testing.expect(view.widget.original_editor.isReadOnly());

            const mounted_widget = view.widget;
            const old_original = view.widget.originalModel();
            const old_modified = view.widget.modifiedModel();
            try testing.expectEqual(old_original, view.original_input.resolve().model);
            try testing.expectEqual(old_modified, view.modified_input.resolve().model);
            try testing.expect(!std.mem.eql(u8, view.original_input.interface().resource.?, view.modified_input.interface().resource.?));
            view.widget.sash_layout.ratio = 0.7;
            try view.replace("a\nb\nc", "a\nB", 80, 10, .{});
            try testing.expectEqual(@as(usize, 1), view.widget.changeCount());
            try testing.expectEqual(mounted_widget, view.widget);
            try testing.expectEqual(old_original, view.widget.originalModel());
            try testing.expectEqual(old_modified, view.widget.modifiedModel());
            try testing.expectEqual(@as(f64, 0.7), view.widget.sash_layout.getRatio(0.5, true));
            view.swapSides();
            try testing.expectEqualStrings("Working Tree", view.model.original_label);
            try testing.expectEqualStrings("HEAD", view.model.modified_label);
            try testing.expectEqualStrings("a.zig (Working Tree ↔ HEAD)", view.input().getName());
            try testing.expectEqual(view.original_input.interface(), view.diff_input.original);
            try testing.expectEqual(view.modified_input.interface(), view.diff_input.modified);
            const existing_widget = view.widget;
            const original_model = view.widget.originalModel();
            const modified_model = view.widget.modifiedModel();
            var options = view.widget.currentOptions();
            options.render_side_by_side = false;
            try testing.expect(try view.updateOptions(options));
            try testing.expect(view.widget.inlineMode());
            try testing.expectEqual(existing_widget, view.widget);
            try testing.expectEqual(original_model, view.widget.originalModel());
            try testing.expectEqual(modified_model, view.widget.modifiedModel());
            try testing.expect(!(try view.updateOptions(options)));
        }

        test "DiffView: rapid snapshot replacements render only the latest input" {
            const allocator = testing.allocator;
            const ui = @import("ui");
            var win = try ui.Window.init(allocator, .{ .cols = 80, .rows = 8 });
            defer win.deinit();
            const parent = try win.document().createElement(.div);
            win.document().setRoot(parent);
            const view = try DiffView.create(
                View.createHandle,
                allocator,
                testing.io,
                .{
                    .original_path = "/repo/replace.zig",
                    .modified_path = "/repo/replace.zig",
                    .original_label = "HEAD",
                    .modified_label = "Working Tree",
                },
                "first old",
                "first new",
                80,
                8,
                .{ .use_inline_view_when_space_is_limited = false },
            );
            defer view.destroy();
            const widget = view.widget;
            try widget.mount(parent, 0, 0);
            try widget.paint(0, 0, 80, 8);
            try win.paintFrame();
            const initial = win.grid();
            var saw_initial = false;
            for (0..8) |row| {
                const text = try initial.rowText(allocator, row);
                defer allocator.free(text);
                saw_initial = saw_initial or std.mem.indexOf(u8, text, "first new") != null;
            }
            try testing.expect(saw_initial);
            for (0..6) |i| {
                var original: [16]u8 = undefined;
                var modified: [16]u8 = undefined;
                const left = try std.fmt.bufPrint(&original, "old-{d}", .{i});
                const right = try std.fmt.bufPrint(&modified, "new-{d}", .{i});
                try view.replace(left, right, 80, 8, .{ .use_inline_view_when_space_is_limited = false });
            }
            try widget.paint(0, 0, 80, 8);
            try win.paintFrame();
            const latest = win.grid();
            var saw_latest = false;
            var saw_stale = false;
            for (0..8) |row| {
                const text = try latest.rowText(allocator, row);
                defer allocator.free(text);
                saw_latest = saw_latest or std.mem.indexOf(u8, text, "new-5") != null;
                saw_stale = saw_stale or std.mem.indexOf(u8, text, "old-0") != null or std.mem.indexOf(u8, text, "new-4") != null;
            }
            try testing.expect(saw_latest);
            try testing.expect(!saw_stale);
            try testing.expectEqual(widget, view.widget);
            try testing.expectEqual(@as(usize, 1), widget.changeCount());
            var line = try widget.modifiedModel().getLineContent(1);
            defer line.deinit();
            try testing.expectEqualStrings("new-5", line.items);
            var original_line = try widget.originalModel().getLineContent(1);
            defer original_line.deinit();
            try testing.expectEqualStrings("old-5", original_line.items);
        }
    };
}
