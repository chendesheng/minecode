// Built-in Vim extension integration tests.

const ITextModel = @import("../../../vs/editor/common/model.zig").ITextModel;
const std = @import("std");
const ui = @import("ui");
const BuiltinExtensionHost = @import("../../../vs/workbench/api/browser/builtinExtensionHost.zig").BuiltinExtensionHost;
const vim_extension = @import("../src/vimExtension.zig");
const time_compat = @import("../../../vs/base/common/timeCompat.zig");
const CancellationToken = @import("../../../vs/base/common/cancellation.zig").CancellationToken;
const Position = @import("../../../vs/editor/common/core/position.zig").Position;
const completion = @import("../../../vs/editor/common/languages/completion.zig");

pub fn Tests(comptime terminal_window_type: type, comptime factory: anytype) type {
    return struct {
        const TestWindow = @import("../../../vs/workbench/test/browser/workbenchTestServices.zig").TestWindow(terminal_window_type, factory);

        fn sendEx(host: *BuiltinExtensionHost, command: []const u8) !void {
            try std.testing.expect(host.dispatchKey(&.{ .key = .{ .char = ':' } }));
            for (command) |byte| {
                try std.testing.expect(host.dispatchKey(&.{ .key = .{ .char = byte } }));
            }
            try std.testing.expect(host.dispatchKey(&.{ .key = .enter }));
        }

        fn splitActiveView(host: *BuiltinExtensionHost) !void {
            try std.testing.expect(host.dispatchKey(&.{ .key = .{ .char = 'w' }, .mods = .{ .ctrl = true } }));
            try std.testing.expect(host.dispatchKey(&.{ .key = .{ .char = 'v' } }));
        }
        fn expectCursorShape(view: *@import("../../../vs/editor/browser/widget/codeEditor/terminalEditorView.zig").IEditorView, shape: ui.screen.CursorShape) !void {
            _ = view.setFocused(true);
            // Paint through the ordinary render pipeline, not a forced refresh.
            try view.paint();
            const cursor = view.cursorStyle() orelse return error.MissingCaret;
            try std.testing.expectEqual(shape, cursor.shape);
            try std.testing.expect(cursor.blinking);
        }

        test "Vim: cursor shape follows mode and active editor" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "hello" });
            try tmp.dir.writeFile(io, .{ .sub_path = "b.txt", .data = "world" });
            var a_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            var b_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const a_len = try tmp.dir.realPathFile(io, "a.txt", &a_buffer);
            const b_len = try tmp.dir.realPathFile(io, "b.txt", &b_buffer);
            const window = try TestWindow.init(allocator, io, &.{a_buffer[0..a_len]}, 80, 24);
            defer window.deinit();
            const workbench = window.workbench;
            const first = workbench.activeTab().?;
            try expectCursorShape(first.view, .bar);

            const host = try BuiltinExtensionHost.init(allocator, workbench.builtinExtensionServices());
            defer host.deinit();
            try host.registerBuiltin(try vim_extension.create(allocator));
            host.activate();
            try expectCursorShape(first.view, .block);

            try std.testing.expect(host.dispatchKey(&.{ .key = .{ .char = 'i' } }));
            try expectCursorShape(first.view, .bar);
            try std.testing.expect(host.dispatchKey(&.{ .key = .escape }));
            try expectCursorShape(first.view, .block);

            try std.testing.expect(host.dispatchKey(&.{ .key = .{ .char = 'v' } }));
            try expectCursorShape(first.view, .block);
            try std.testing.expect(host.dispatchKey(&.{ .key = .escape }));

            try std.testing.expect(host.dispatchKey(&.{ .key = .{ .char = 'R' } }));
            try expectCursorShape(first.view, .underline);
            try std.testing.expect(host.dispatchKey(&.{ .key = .escape }));
            try expectCursorShape(first.view, .block);

            const Settings = struct {
                value: std.json.Value = .{ .string = "underline" },
                fn get(context: *anyopaque, key: []const u8, _: ?[]const u8, _: ?[]const u8) ?*const std.json.Value {
                    const self: *@This() = @ptrCast(@alignCast(context));
                    return if (std.mem.eql(u8, key, "editor.cursorStyle")) &self.value else null;
                }
            };
            var settings = Settings{};
            _ = try first.view.applyEditorSettings(.{ .context = &settings, .get_value = Settings.get }, null, null);
            try expectCursorShape(first.view, .block);

            try workbench.openPath(b_buffer[0..b_len]);
            const second = workbench.activeTab().?;
            try std.testing.expect(first != second);
            try std.testing.expect(first.editor.cursorStyleOverride() == null);
            try expectCursorShape(second.view, .block);

            try splitActiveView(host);
            const split = workbench.activeTab().?;
            try std.testing.expect(split.editor != second.editor);
            try std.testing.expect(second.editor.cursorStyleOverride() == null);
            try expectCursorShape(split.view, .block);

            try workbench.commands.execute("workbench.action.focusPreviousGroup");
            try std.testing.expect(workbench.activeTab().? == second);
            try std.testing.expect(split.editor.cursorStyleOverride() == null);
            try expectCursorShape(second.view, .block);

            try workbench.openPath(a_buffer[0..a_len]);
            try std.testing.expect(workbench.activeTab().? == first);
            try expectCursorShape(first.view, .block);
            // Opening a tab reapplies workbench settings; simulate a configured
            // non-default style while the override is active.
            _ = try first.view.applyEditorSettings(.{ .context = &settings, .get_value = Settings.get }, null, null);
            host.extensions.deactivateAll();
            try expectCursorShape(first.view, .underline);
        }

        test "Vim extension: registers a key handler and edits through the host" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            try tmp.dir.writeFile(io, .{ .sub_path = "vim.txt", .data = "hello\n" });
            var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const relative_len = try tmp.dir.realPathFile(io, "vim.txt", &path_buffer);
            const relative = path_buffer[0..relative_len];

            const workbench_window = try TestWindow.init(allocator, io, &.{relative}, 80, 24);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();

            var host = try BuiltinExtensionHost.init(allocator, workbench.builtinExtensionServices());
            defer host.deinit();
            try host.registerBuiltin(try vim_extension.create(allocator));
            host.activate();

            const insert = ui.KeyEvent{ .key = .{ .char = 'i' } };
            try std.testing.expect(host.dispatchKey(&insert));
            const text = ui.KeyEvent{ .key = .{ .text = "abc" } };
            try std.testing.expect(host.dispatchKey(&text));
            const escape = ui.KeyEvent{ .key = .escape };
            try std.testing.expect(host.dispatchKey(&escape));

            var value = try workbench.activeTab().?.editor.model.getValue(.LF, false);
            defer value.deinit();
            try std.testing.expectEqualStrings("abchello\n", value.items);

            const undo = ui.KeyEvent{ .key = .{ .char = 'u' } };
            try std.testing.expect(host.dispatchKey(&undo));
            var undone = try workbench.activeTab().?.editor.model.getValue(.LF, false);
            defer undone.deinit();
            try std.testing.expectEqualStrings("hello\n", undone.items);
        }

        test "Vim extension: +yy writes the workbench clipboard" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            try tmp.dir.writeFile(io, .{ .sub_path = "clipboard.txt", .data = "hello\nworld\n" });
            var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const relative_len = try tmp.dir.realPathFile(io, "clipboard.txt", &path_buffer);
            const relative = path_buffer[0..relative_len];

            const workbench_window = try TestWindow.init(allocator, io, &.{relative}, 80, 24);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();

            var host = try BuiltinExtensionHost.init(allocator, workbench.builtinExtensionServices());
            defer host.deinit();
            try host.registerBuiltin(try vim_extension.create(allocator));
            host.activate();

            try std.testing.expect(host.dispatchKey(&.{ .key = .{ .char = '"' } }));
            try std.testing.expect(host.dispatchKey(&.{ .key = .{ .char = '+' } }));
            try std.testing.expect(host.dispatchKey(&.{ .key = .{ .char = 'y' } }));
            try std.testing.expect(host.dispatchKey(&.{ .key = .{ .char = 'y' } }));
            try std.testing.expectEqualStrings("hello\n", workbench.clipboard_service.text.?);
        }

        test "Vim extension: literal * key searches the word under the cursor" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            try tmp.dir.writeFile(io, .{ .sub_path = "star.txt", .data = "foo bar foo\n" });
            var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const relative_len = try tmp.dir.realPathFile(io, "star.txt", &path_buffer);
            const relative = path_buffer[0..relative_len];

            const workbench_window = try TestWindow.init(allocator, io, &.{relative}, 80, 24);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();

            var host = try BuiltinExtensionHost.init(allocator, workbench.builtinExtensionServices());
            defer host.deinit();
            try host.registerBuiltin(try vim_extension.create(allocator));
            host.activate();

            try std.testing.expect(host.dispatchKey(&.{ .key = .{ .char = '*' } }));
            const cursor = workbench.activeTab().?.editor.modelCursorPosition();
            try std.testing.expectEqual(Position.init(1, 9), cursor);
        }

        test "Vim extension: deactivation removes its key handler" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            try tmp.dir.writeFile(io, .{ .sub_path = "vim.txt", .data = "hello\n" });
            var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const relative_len = try tmp.dir.realPathFile(io, "vim.txt", &path_buffer);
            const relative = path_buffer[0..relative_len];

            const workbench_window = try TestWindow.init(allocator, io, &.{relative}, 80, 24);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();

            var host = try BuiltinExtensionHost.init(allocator, workbench.builtinExtensionServices());
            defer host.deinit();
            try host.registerBuiltin(try vim_extension.create(allocator));
            host.activate();
            host.extensions.deactivateAll();

            const insert = ui.KeyEvent{ .key = .{ .char = 'i' } };
            try std.testing.expect(!host.dispatchKey(&insert));
        }

        test "Vim: insert mode uses editor typing and completion" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            try tmp.dir.writeFile(io, .{ .sub_path = "insert.zig", .data = "" });
            var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const path_len = try tmp.dir.realPathFile(io, "insert.zig", &path_buffer);
            const workbench_window = try TestWindow.init(allocator, io, &.{path_buffer[0..path_len]}, 80, 24);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();
            try workbench.language_extensions.enable();

            const Completion = struct {
                fn provide(_: *anyopaque, _: std.mem.Allocator, _: ITextModel, _: Position, _: completion.CompletionContext, _: CancellationToken) !completion.CompletionList {
                    return .{ .items = &.{.{ .label = "alphabet", .insert_text = "alphabet" }} };
                }
            };
            const registration = try workbench.language_extensions.features.?.completion_provider.register(.{ .language = "*" }, .{
                .context = workbench,
                .provide_completion_items = Completion.provide,
            });
            defer registration.dispose();

            const host = try BuiltinExtensionHost.init(allocator, workbench.builtinExtensionServices());
            defer host.deinit();
            try host.registerBuiltin(try vim_extension.create(allocator));
            host.activate();

            const tab = workbench.activeTab().?;
            try tab.ensureControllers();
            // The terminal can deliver the mode change and the first typed character
            // in the same text run.
            try std.testing.expect(host.dispatchKey(&.{ .key = .{ .text = "i{" } }));
            var pair = try tab.editor.model.getLineContent(1);
            defer pair.deinit();
            try std.testing.expectEqualStrings("{}", pair.items);
            try std.testing.expectEqual(@as(usize, 2), tab.editor.modelCursorPosition().column);

            try std.testing.expect(host.dispatchKey(&.{ .key = .{ .char = 'a' } }));
            const suggest = tab.editor.getInstantiatedContribution(@import("../../../vs/editor/contrib/suggest/browser/suggestController.zig").SuggestController).?;
            try std.testing.expect(suggest.model.hasPendingTrigger());
            try std.testing.expect(try suggest.onTick(time_compat.milliTimestamp(std.testing.io) + 1000));
            try std.testing.expect(suggest.isOpen());
            try std.testing.expect(host.dispatchKey(&.{ .key = .tab }));
            var inserted = try tab.editor.model.getLineContent(1);
            defer inserted.deinit();
            try std.testing.expectEqualStrings("{alphabet}", inserted.items);

            // Typing the existing closing brace uses the editor's overtype behavior.
            try std.testing.expect(host.dispatchKey(&.{ .key = .{ .text = "}" } }));
            var closed = try tab.editor.model.getLineContent(1);
            defer closed.deinit();
            try std.testing.expectEqualStrings("{alphabet}", closed.items);
            try std.testing.expectEqual(@as(usize, 11), tab.editor.modelCursorPosition().column);
            try std.testing.expect(host.dispatchKey(&.{ .key = .escape }));
            try std.testing.expect(host.dispatchKey(&.{ .key = .{ .char = 'u' } }));
            var undone = try tab.editor.model.getLineContent(1);
            defer undone.deinit();
            try std.testing.expectEqualStrings("", undone.items);

            try std.testing.expect(host.dispatchKey(&.{ .key = .{ .text = "ia" } }));
            try std.testing.expect(suggest.model.hasPendingTrigger());
            try std.testing.expect(host.dispatchKey(&.{ .key = .escape }));
            try std.testing.expect(!suggest.model.hasPendingTrigger());
            try std.testing.expect(!suggest.isOpen());
        }

        test "Vim extension: vim.enabled is read from user settings" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            try tmp.dir.writeFile(io, .{ .sub_path = "vim.txt", .data = "hello\n" });
            try tmp.dir.writeFile(io, .{ .sub_path = "settings.json", .data = "{\"vim.enabled\": true}" });
            var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const relative_len = try tmp.dir.realPathFile(io, "vim.txt", &path_buffer);
            const relative = path_buffer[0..relative_len];
            var settings_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const settings_len = try tmp.dir.realPathFile(io, "settings.json", &settings_buffer);
            const settings_path = settings_buffer[0..settings_len];

            const workbench_window = try TestWindow.init(allocator, io, &.{relative}, 80, 24);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();
            try std.testing.expect(!(workbench.configuration orelse return error.MissingConfiguration).getBool("vim.enabled", false));
            try workbench.setUserSettingsPaths(&.{settings_path});
            try std.testing.expect((workbench.configuration orelse return error.MissingConfiguration).getBool("vim.enabled", false));
        }

        test "Vim extension: :q closes the active view, not just its tab" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "alpha" });
            try tmp.dir.writeFile(io, .{ .sub_path = "b.txt", .data = "beta" });
            try tmp.dir.writeFile(io, .{ .sub_path = "c.txt", .data = "gamma" });
            var a_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            var b_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            var c_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const a_len = try tmp.dir.realPathFile(io, "a.txt", &a_buffer);
            const b_len = try tmp.dir.realPathFile(io, "b.txt", &b_buffer);
            const c_len = try tmp.dir.realPathFile(io, "c.txt", &c_buffer);

            const workbench_window = try TestWindow.init(allocator, io, &.{ a_buffer[0..a_len], b_buffer[0..b_len] }, 80, 24);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();

            var host = try BuiltinExtensionHost.init(allocator, workbench.builtinExtensionServices());
            defer host.deinit();
            try host.registerBuiltin(try vim_extension.create(allocator));
            host.activate();

            try splitActiveView(host);
            try workbench.openPath(c_buffer[0..c_len]);
            try std.testing.expectEqual(@as(usize, 2), workbench.groupCount());
            try std.testing.expectEqual(@as(usize, 4), workbench.tabCount());

            try sendEx(host, "q");
            try std.testing.expectEqual(@as(usize, 1), workbench.groupCount());
            try std.testing.expectEqual(@as(usize, 2), workbench.tabCount());
            try std.testing.expectEqualStrings("b.txt", workbench.activeTab().?.input.getName());
            try std.testing.expect(!workbench.lifecycle.will_shutdown);

            // A second close on the last group closes its tabs and quits the
            // program because the last file was closed.
            try sendEx(host, "q");
            try std.testing.expectEqual(@as(usize, 0), workbench.tabCount());
            try std.testing.expect(workbench.activeTab() == null);
            try std.testing.expect(workbench.lifecycle.will_shutdown);
        }

        test "Vim extension: :bd closes only the active buffer in a split view" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "alpha" });
            try tmp.dir.writeFile(io, .{ .sub_path = "b.txt", .data = "beta" });
            try tmp.dir.writeFile(io, .{ .sub_path = "c.txt", .data = "gamma" });
            var a_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            var b_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            var c_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const a_len = try tmp.dir.realPathFile(io, "a.txt", &a_buffer);
            const b_len = try tmp.dir.realPathFile(io, "b.txt", &b_buffer);
            const c_len = try tmp.dir.realPathFile(io, "c.txt", &c_buffer);

            const workbench_window = try TestWindow.init(allocator, io, &.{ a_buffer[0..a_len], b_buffer[0..b_len] }, 80, 24);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();

            var host = try BuiltinExtensionHost.init(allocator, workbench.builtinExtensionServices());
            defer host.deinit();
            try host.registerBuiltin(try vim_extension.create(allocator));
            host.activate();

            try splitActiveView(host);
            try workbench.openPath(c_buffer[0..c_len]);
            try std.testing.expectEqual(@as(usize, 2), workbench.groupCount());
            try std.testing.expectEqual(@as(usize, 4), workbench.tabCount());

            try sendEx(host, "bd");
            try std.testing.expectEqual(@as(usize, 2), workbench.groupCount());
            try std.testing.expectEqual(@as(usize, 3), workbench.tabCount());
            const active = workbench.activePane().?;
            try std.testing.expectEqual(@as(usize, 1), active.tabs.items.len);
            try std.testing.expectEqualStrings("b.txt", active.activeTab().?.input.getName());
        }

        test "Vim extension: :q confirms a dirty last file before quitting" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            try tmp.dir.writeFile(io, .{ .sub_path = "dirty.txt", .data = "alpha\n" });
            var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const path_len = try tmp.dir.realPathFile(io, "dirty.txt", &path_buffer);

            const workbench_window = try TestWindow.init(allocator, io, &.{path_buffer[0..path_len]}, 80, 24);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();

            var host = try BuiltinExtensionHost.init(allocator, workbench.builtinExtensionServices());
            defer host.deinit();
            try host.registerBuiltin(try vim_extension.create(allocator));
            host.activate();

            try std.testing.expect(host.dispatchKey(&.{ .key = .{ .char = 'i' } }));
            try std.testing.expect(host.dispatchKey(&.{ .key = .{ .text = "X" } }));
            try std.testing.expect(host.dispatchKey(&.{ .key = .escape }));

            try sendEx(host, "q");
            try std.testing.expect(workbench.isDialogOpen());
            try std.testing.expect(!workbench.lifecycle.will_shutdown);
            try std.testing.expectEqual(@as(usize, 1), workbench.tabCount());
            var escape = ui.KeyEvent{ .key = .escape };
            workbench.ui_window.document().dispatchEvent(&escape);
            try std.testing.expect(escape.default_prevented);
            try std.testing.expect(!workbench.isDialogOpen());
            try std.testing.expect(!workbench.lifecycle.will_shutdown);
            try std.testing.expectEqual(@as(usize, 1), workbench.tabCount());
            try std.testing.expect(workbench.activeTab().?.editor.isDirty());

            // Discarding the changes closes the last file and quits.
            try sendEx(host, "q");
            try std.testing.expect(workbench.isDialogOpen());
            var down = ui.KeyEvent{ .key = .down };
            workbench.ui_window.document().dispatchEvent(&down);
            try std.testing.expect(down.default_prevented);
            var enter = ui.KeyEvent{ .key = .enter };
            workbench.ui_window.document().dispatchEvent(&enter);
            try std.testing.expect(enter.default_prevented);
            try std.testing.expect(!workbench.isDialogOpen());
            try std.testing.expectEqual(@as(usize, 0), workbench.tabCount());
            try std.testing.expect(workbench.lifecycle.will_shutdown);
        }

        test "Vim extension: :wq saves and quits without a confirmation dialog" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            try tmp.dir.createDirPath(io, "other");
            try tmp.dir.writeFile(io, .{ .sub_path = "other/.zshrc", .data = "export FOO=bar\n" });
            var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const path_len = try tmp.dir.realPathFile(io, "other/.zshrc", &path_buffer);
            const path = path_buffer[0..path_len];

            const workbench_window = try TestWindow.init(allocator, io, &.{path}, 80, 24);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();

            var host = try BuiltinExtensionHost.init(allocator, workbench.builtinExtensionServices());
            defer host.deinit();
            try host.registerBuiltin(try vim_extension.create(allocator));
            host.activate();

            const tab = workbench.activeTab().?;
            try tab.ensureControllers();
            try std.testing.expect(host.dispatchKey(&.{ .key = .{ .char = 'i' } }));
            try std.testing.expect(host.dispatchKey(&.{ .key = .{ .text = "export ADDED=1\n" } }));
            try std.testing.expect(host.dispatchKey(&.{ .key = .escape }));
            try std.testing.expect(workbench.activeTab().?.editor.isDirty());

            try sendEx(host, "wq");
            try std.testing.expect(!workbench.isDialogOpen());

            const deadline = time_compat.milliTimestamp(io) + 5_000;
            while (!workbench.lifecycle.will_shutdown and time_compat.milliTimestamp(io) < deadline) {
                try std.testing.expect(!workbench.isDialogOpen());
                _ = workbench.window_events.dispatch(time_compat.milliTimestamp(io));
                io.sleep(.fromMilliseconds(1), .awake) catch {};
            }
            try std.testing.expect(!workbench.isDialogOpen());
            try std.testing.expectEqual(@as(usize, 0), workbench.tabCount());
            try std.testing.expect(workbench.lifecycle.will_shutdown);

            const saved = try std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(1024));
            defer allocator.free(saved);
            try std.testing.expectEqualStrings("export ADDED=1\nexport FOO=bar\n", saved);
        }

        test "Vim extension: deactivating flushes open undo group and clears search highlights" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "hello world hello\n" });
            var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const path_len = try tmp.dir.realPathFile(io, "a.txt", &path_buffer);
            const path = path_buffer[0..path_len];

            const workbench_window = try TestWindow.init(allocator, io, &.{path}, 80, 24);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();

            const host = try BuiltinExtensionHost.init(allocator, workbench.builtinExtensionServices());
            defer host.deinit();
            try host.registerBuiltin(try vim_extension.create(allocator));
            host.activate();

            const tab = workbench.activeTab().?;
            try tab.ensureControllers();
            const countOwnerDecorations = struct {
                fn count(model: anytype, target_owner: usize) !usize {
                    const all = try model.getAllDecorations(target_owner, false);
                    defer model.getAllocator().free(all);
                    var n: usize = 0;
                    for (all) |item| {
                        if (item.ownerId == target_owner) n += 1;
                    }
                    return n;
                }
            }.count;
            const owner = tab.controllers.?.search_highlight_sink.owner;
            // Trigger search highlights and enter Insert mode to open an undo group.
            try std.testing.expect(host.dispatchKey(&.{ .key = .{ .char = '/' } }));
            for ("hello") |ch| try std.testing.expect(host.dispatchKey(&.{ .key = .{ .char = ch } }));
            try std.testing.expect(host.dispatchKey(&.{ .key = .enter }));
            try std.testing.expect((try countOwnerDecorations(tab.editor.model, owner)) > 0);
            try std.testing.expect(host.dispatchKey(&.{ .key = .{ .char = 'i' } }));
            try std.testing.expect(tab.editor.undo_group_depth > 0);

            host.extensions.deactivateAll();
            try std.testing.expectEqual(@as(usize, 0), tab.editor.undo_group_depth);
            try std.testing.expectEqual(@as(usize, 0), try countOwnerDecorations(tab.editor.model, owner));
        }

        test "Vim extension: closing a file evicts its engine" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "alpha\n" });
            try tmp.dir.writeFile(io, .{ .sub_path = "b.txt", .data = "beta\n" });
            var a_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
            var b_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const a_path = a_buf[0..try tmp.dir.realPathFile(io, "a.txt", &a_buf)];
            const b_path = b_buf[0..try tmp.dir.realPathFile(io, "b.txt", &b_buf)];

            const workbench_window = try TestWindow.init(allocator, io, &.{ a_path, b_path }, 80, 24);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();

            const host = try BuiltinExtensionHost.init(allocator, workbench.builtinExtensionServices());
            defer host.deinit();
            try host.registerBuiltin(try vim_extension.create(allocator));
            host.activate();

            // Put b.txt into visual mode, then close and reopen it.
            try std.testing.expect(host.dispatchKey(&.{ .key = .{ .char = 'v' } }));
            try std.testing.expectEqualStrings("visual", workbench.context_keys.getValue("vim.mode").string);
            try workbench.commands.execute("workbench.action.closeActiveEditor");
            try workbench.openPath(b_path);
            try std.testing.expectEqualStrings("normal", workbench.context_keys.getValue("vim.mode").string);
        }
    };
}
