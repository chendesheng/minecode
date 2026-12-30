// Built-in Helix extension integration tests.

const ITextModel = @import("../../../vs/editor/common/model.zig").ITextModel;
const std = @import("std");
const ui = @import("ui");
const BuiltinExtensionHost = @import("../../../vs/workbench/api/browser/builtinExtensionHost.zig").BuiltinExtensionHost;
const helix_extension = @import("../src/helixExtension.zig");
const time_compat = @import("../../../vs/base/common/timeCompat.zig");
const CancellationToken = @import("../../../vs/base/common/cancellation.zig").CancellationToken;
const Position = @import("../../../vs/editor/common/core/position.zig").Position;
const completion = @import("../../../vs/editor/common/languages/completion.zig");

pub fn Tests(comptime terminal_window_type: type, comptime factory: anytype) type {
    return struct {
        const TestWindow = @import("../../../vs/workbench/test/browser/workbenchTestServices.zig").TestWindow(terminal_window_type, factory);

        /// Types an Ex command into the `:` prompt and presses Enter.
        fn sendEx(host: *BuiltinExtensionHost, command: []const u8) !void {
            try std.testing.expect(host.dispatchKey(&.{ .key = .{ .char = ':' } }));
            for (command) |byte| {
                try std.testing.expect(host.dispatchKey(&.{ .key = .{ .char = byte } }));
            }
            try std.testing.expect(host.dispatchKey(&.{ .key = .enter }));
        }

        /// Ctrl-w v splits the active editor into a new active group.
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

        const select_cursor_colors = @import("../../../vs/editor/common/config/editorOptions.zig").TextEditorCursorColors{
            .primary = .{ .foreground = .{ 0x3c, 0x38, 0x36 }, .background = .{ 0xfe, 0x80, 0x19 } },
            .secondary = .{ .foreground = .{ 0x3c, 0x38, 0x36 }, .background = .{ 0xd6, 0x5d, 0x0e } },
        };

        test "Helix: cursor shape follows mode and active editor" {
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
            try host.registerBuiltin(try helix_extension.create(allocator));
            host.activate();
            try expectCursorShape(first.view, .block);
            try std.testing.expect(first.editor.cursorColorsOverride() == null);

            try std.testing.expect(host.dispatchKey(&.{ .key = .{ .char = 'i' } }));
            try expectCursorShape(first.view, .bar);
            try std.testing.expect(first.editor.cursorColorsOverride() == null);
            try std.testing.expect(host.dispatchKey(&.{ .key = .escape }));
            try expectCursorShape(first.view, .block);
            try std.testing.expect(first.editor.cursorColorsOverride() == null);

            try std.testing.expect(host.dispatchKey(&.{ .key = .{ .char = 'v' } }));
            try expectCursorShape(first.view, .block);
            try std.testing.expectEqual(select_cursor_colors, first.editor.cursorColorsOverride().?);
            try expectCursorShape(first.view, .block);
            try std.testing.expect(host.dispatchKey(&.{ .key = .escape }));
            try expectCursorShape(first.view, .block);
            try std.testing.expect(first.editor.cursorColorsOverride() == null);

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

            try workbench.commands.execute("helix.select_mode");
            try std.testing.expectEqualStrings("select", workbench.context_keys.getValue("helix.mode").string);
            try workbench.openPath(b_buffer[0..b_len]);
            try std.testing.expectEqualStrings("normal", workbench.context_keys.getValue("helix.mode").string);
            const second = workbench.activeTab().?;
            try std.testing.expect(first != second);
            try std.testing.expect(first.editor.cursorStyleOverride() == null);
            try std.testing.expect(first.editor.cursorColorsOverride() == null);
            try expectCursorShape(second.view, .block);
            try std.testing.expect(second.editor.cursorColorsOverride() == null);

            try splitActiveView(host);
            const split = workbench.activeTab().?;
            try std.testing.expect(split.editor != second.editor);
            try std.testing.expect(second.editor.cursorStyleOverride() == null);
            try std.testing.expect(second.editor.cursorColorsOverride() == null);
            try expectCursorShape(split.view, .block);

            try workbench.commands.execute("workbench.action.focusPreviousGroup");
            try std.testing.expect(workbench.activeTab().? == second);
            try std.testing.expect(split.editor.cursorStyleOverride() == null);
            try std.testing.expect(split.editor.cursorColorsOverride() == null);
            try expectCursorShape(second.view, .block);

            try workbench.openPath(a_buffer[0..a_len]);
            try std.testing.expect(workbench.activeTab().? == first);
            try expectCursorShape(first.view, .block);
            // Opening a tab reapplies workbench settings; simulate a configured
            // non-default style while the override is active.
            _ = try first.view.applyEditorSettings(.{ .context = &settings, .get_value = Settings.get }, null, null);
            // Helix displays a selection of "hello" with the block on o.
            // Deactivation leaves the cursor in place but releases the
            // inclusive interpretation used for occurrence matching.
            const highlighter = first.editor.getContribution(@import("../../../vs/editor/contrib/multicursor/browser/multicursor.zig").SelectionHighlighter).?;
            try first.editor.setSelections(&.{@import("../../../vs/editor/common/core/selection.zig").Selection.init(1, 1, 1, 5)});
            try std.testing.expectEqualStrings("hello", highlighter.state.?.session.search_text);
            host.extensions.deactivateAll();
            try std.testing.expectEqualStrings("hell", highlighter.state.?.session.search_text);
            try expectCursorShape(first.view, .underline);
            try std.testing.expect(first.editor.cursorColorsOverride() == null);
        }

        test "Helix extension: registers a key handler and edits through the host" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            try tmp.dir.writeFile(io, .{ .sub_path = "helix.txt", .data = "hello\n" });
            var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const relative_len = try tmp.dir.realPathFile(io, "helix.txt", &path_buffer);
            const relative = path_buffer[0..relative_len];

            const workbench_window = try TestWindow.init(allocator, io, &.{relative}, 80, 24);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();

            var host = try BuiltinExtensionHost.init(allocator, workbench.builtinExtensionServices());
            defer host.deinit();
            try host.registerBuiltin(try helix_extension.create(allocator));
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

        test "Helix extension: counted G jumps to the line and bare G does nothing" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            try tmp.dir.writeFile(io, .{ .sub_path = "goto.txt", .data = "one\ntwo\nthree\nfour\n" });
            var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const path_len = try tmp.dir.realPathFile(io, "goto.txt", &path_buffer);
            const workbench_window = try TestWindow.init(allocator, io, &.{path_buffer[0..path_len]}, 80, 24);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();

            var host = try BuiltinExtensionHost.init(allocator, workbench.builtinExtensionServices());
            defer host.deinit();
            try host.registerBuiltin(try helix_extension.create(allocator));
            host.activate();

            const editor = workbench.activeTab().?.editor;
            try std.testing.expect(host.dispatchKey(&.{ .key = .{ .char = '3' } }));
            try std.testing.expect(host.dispatchKey(&.{ .key = .{ .char = 'G' } }));
            try std.testing.expectEqual(@as(usize, 3), editor.modelCursorPosition().lineNumber);

            // Helix `goto_line` without a count is a no-op, not Vim's
            // goto-last-line.
            try std.testing.expect(host.dispatchKey(&.{ .key = .{ .char = 'G' } }));
            try std.testing.expectEqual(@as(usize, 3), editor.modelCursorPosition().lineNumber);

            // The count stops at the last line with content; the trailing
            // line break is an empty line five.
            try std.testing.expect(host.dispatchKey(&.{ .key = .{ .char = '9' } }));
            try std.testing.expect(host.dispatchKey(&.{ .key = .{ .char = 'G' } }));
            try std.testing.expectEqual(@as(usize, 4), editor.modelCursorPosition().lineNumber);
        }

        test "Helix extension: +y writes the workbench clipboard" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            try tmp.dir.writeFile(io, .{ .sub_path = "clipboard.txt", .data = "hello\n" });
            var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const relative_len = try tmp.dir.realPathFile(io, "clipboard.txt", &path_buffer);
            const relative = path_buffer[0..relative_len];

            const workbench_window = try TestWindow.init(allocator, io, &.{relative}, 80, 24);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();

            var host = try BuiltinExtensionHost.init(allocator, workbench.builtinExtensionServices());
            defer host.deinit();
            try host.registerBuiltin(try helix_extension.create(allocator));
            host.activate();

            try std.testing.expect(host.dispatchKey(&.{ .key = .{ .char = 'x' } }));
            try std.testing.expect(host.dispatchKey(&.{ .key = .{ .char = '"' } }));
            try std.testing.expect(host.dispatchKey(&.{ .key = .{ .char = '+' } }));
            try std.testing.expect(host.dispatchKey(&.{ .key = .{ .char = 'y' } }));
            try std.testing.expectEqualStrings("hello\n", workbench.clipboard_service.text.?);
        }

        test "Helix extension: literal * key is delivered to insert mode" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            try tmp.dir.writeFile(io, .{ .sub_path = "star.txt", .data = "hello\n" });
            var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const relative_len = try tmp.dir.realPathFile(io, "star.txt", &path_buffer);
            const relative = path_buffer[0..relative_len];

            const workbench_window = try TestWindow.init(allocator, io, &.{relative}, 80, 24);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();

            var host = try BuiltinExtensionHost.init(allocator, workbench.builtinExtensionServices());
            defer host.deinit();
            try host.registerBuiltin(try helix_extension.create(allocator));
            host.activate();

            try std.testing.expect(host.dispatchKey(&.{ .key = .{ .char = 'i' } }));
            try std.testing.expect(host.dispatchKey(&.{ .key = .{ .char = '*' } }));
            const value = try workbench.activeTab().?.editor.model.getValue(.LF, false);
            defer value.deinit();
            try std.testing.expectEqualStrings("*hello\n", value.items);
        }

        test "Helix extension: deactivation removes its key handler" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            try tmp.dir.writeFile(io, .{ .sub_path = "helix.txt", .data = "hello\n" });
            var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const relative_len = try tmp.dir.realPathFile(io, "helix.txt", &path_buffer);
            const relative = path_buffer[0..relative_len];

            const workbench_window = try TestWindow.init(allocator, io, &.{relative}, 80, 24);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();

            var host = try BuiltinExtensionHost.init(allocator, workbench.builtinExtensionServices());
            defer host.deinit();
            try host.registerBuiltin(try helix_extension.create(allocator));
            host.activate();
            host.extensions.deactivateAll();

            const insert = ui.KeyEvent{ .key = .{ .char = 'i' } };
            try std.testing.expect(!host.dispatchKey(&insert));
        }

        test "Helix extension: Insert mode pairs braces, accepts completion and repeats the inserted text" {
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
            try host.registerBuiltin(try helix_extension.create(allocator));
            host.activate();

            const tab = workbench.activeTab().?;
            try tab.ensureControllers();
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
            try std.testing.expect(host.dispatchKey(&.{ .key = .{ .text = "}" } }));
            var inserted = try tab.editor.model.getLineContent(1);
            defer inserted.deinit();
            try std.testing.expectEqualStrings("{alphabet}", inserted.items);

            try std.testing.expect(host.dispatchKey(&.{ .key = .escape }));
            try std.testing.expect(host.dispatchKey(&.{ .key = .{ .char = 'u' } }));
            var undone = try tab.editor.model.getLineContent(1);
            defer undone.deinit();
            try std.testing.expectEqualStrings("", undone.items);

            try std.testing.expect(host.dispatchKey(&.{ .key = .{ .char = '.' } }));
            var repeated = try tab.editor.model.getLineContent(1);
            defer repeated.deinit();
            try std.testing.expectEqualStrings("{alphabet}", repeated.items);

            try std.testing.expect(host.dispatchKey(&.{ .key = .{ .char = 'u' } }));
            try std.testing.expect(host.dispatchKey(&.{ .key = .{ .text = "ia" } }));
            try std.testing.expect(host.dispatchKey(&.{ .key = .{ .char = ' ' }, .mods = .{ .ctrl = true } }));
            try std.testing.expect(suggest.isOpen());
            try std.testing.expect(host.dispatchKey(&.{ .key = .escape }));
            try std.testing.expect(!suggest.isOpen());
            try std.testing.expect(!suggest.model.hasPendingTrigger());
        }

        test "Helix extension: helix.enabled is read from user settings" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            try tmp.dir.writeFile(io, .{ .sub_path = "helix.txt", .data = "hello\n" });
            try tmp.dir.writeFile(io, .{ .sub_path = "settings.json", .data = "{\"helix.enabled\": true}" });
            var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const relative_len = try tmp.dir.realPathFile(io, "helix.txt", &path_buffer);
            const relative = path_buffer[0..relative_len];
            var settings_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const settings_len = try tmp.dir.realPathFile(io, "settings.json", &settings_buffer);
            const settings_path = settings_buffer[0..settings_len];

            const workbench_window = try TestWindow.init(allocator, io, &.{relative}, 80, 24);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();
            try std.testing.expect(!(workbench.configuration orelse return error.MissingConfiguration).getBool("helix.enabled", false));
            try workbench.setUserSettingsPaths(&.{settings_path});
            try std.testing.expect((workbench.configuration orelse return error.MissingConfiguration).getBool("helix.enabled", false));
        }

        test "Helix extension: read-only edits report an error and do not crash" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            try tmp.dir.writeFile(io, .{ .sub_path = "helix.txt", .data = "hello\n" });
            var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const relative_len = try tmp.dir.realPathFile(io, "helix.txt", &path_buffer);
            const relative = path_buffer[0..relative_len];

            const workbench_window = try TestWindow.init(allocator, io, &.{relative}, 80, 24);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();

            var host = try BuiltinExtensionHost.init(allocator, workbench.builtinExtensionServices());
            defer host.deinit();
            try host.registerBuiltin(try helix_extension.create(allocator));
            host.activate();

            const editor = workbench.activeTab().?.editor;
            editor.setReadOnly(true);
            const delete = ui.KeyEvent{ .key = .{ .char = 'd' } };
            _ = host.dispatchKey(&delete);
            try std.testing.expect(std.mem.startsWith(u8, editor.message(), "Helix:"));

            var value = try editor.model.getValue(.LF, false);
            defer value.deinit();
            try std.testing.expectEqualStrings("hello\n", value.items);
        }

        test "Helix extension: :q closes the active view, not just its tab" {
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
            try host.registerBuiltin(try helix_extension.create(allocator));
            host.activate();

            // Split b into a second group, then give that group a second tab.
            try splitActiveView(host);
            try workbench.openPath(c_buffer[0..c_len]);
            try std.testing.expectEqual(@as(usize, 2), workbench.groupCount());
            try std.testing.expectEqual(@as(usize, 4), workbench.tabCount());
            try std.testing.expectEqual(@as(usize, 2), workbench.activePane().?.tabs.items.len);

            // `:q` closes the active view (both tabs) and collapses the group;
            // closing only the active tab would leave two groups and three tabs.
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

        test "Helix extension: :bd closes only the active buffer in a split view" {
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
            try host.registerBuiltin(try helix_extension.create(allocator));
            host.activate();

            try splitActiveView(host);
            try workbench.openPath(c_buffer[0..c_len]);
            try std.testing.expectEqual(@as(usize, 2), workbench.groupCount());
            try std.testing.expectEqual(@as(usize, 4), workbench.tabCount());

            // `:bd` closes one buffer/tab; the split view stays open.
            try sendEx(host, "bd");
            try std.testing.expectEqual(@as(usize, 2), workbench.groupCount());
            try std.testing.expectEqual(@as(usize, 3), workbench.tabCount());
            const active = workbench.activePane().?;
            try std.testing.expectEqual(@as(usize, 1), active.tabs.items.len);
            try std.testing.expectEqualStrings("b.txt", active.activeTab().?.input.getName());
        }

        test "Helix extension: :q! force-closes the active view" {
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
            try host.registerBuiltin(try helix_extension.create(allocator));
            host.activate();

            try splitActiveView(host);
            try workbench.openPath(c_buffer[0..c_len]);
            // Dirty the active tab: `:q!` must not open the save dialog.
            try std.testing.expect(host.dispatchKey(&.{ .key = .{ .char = 'i' } }));
            try std.testing.expect(host.dispatchKey(&.{ .key = .{ .text = "X" } }));
            try std.testing.expect(host.dispatchKey(&.{ .key = .escape }));

            try sendEx(host, "q!");
            try std.testing.expect(!workbench.isDialogOpen());
            try std.testing.expectEqual(@as(usize, 1), workbench.groupCount());
            try std.testing.expectEqual(@as(usize, 2), workbench.tabCount());
            try std.testing.expect(!workbench.lifecycle.will_shutdown);

            // Force-closing the last group quits without a confirmation dialog.
            try sendEx(host, "q!");
            try std.testing.expect(!workbench.isDialogOpen());
            try std.testing.expectEqual(@as(usize, 0), workbench.tabCount());
            try std.testing.expect(workbench.lifecycle.will_shutdown);
        }

        test "Helix extension: :bc closes the active buffer and shows the previous one" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            try tmp.dir.writeFile(io, .{ .sub_path = "previous.txt", .data = "previous\n" });
            try tmp.dir.writeFile(io, .{ .sub_path = "current.txt", .data = "current\n" });
            var previous_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            var current_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const previous_len = try tmp.dir.realPathFile(io, "previous.txt", &previous_buffer);
            const current_len = try tmp.dir.realPathFile(io, "current.txt", &current_buffer);

            const workbench_window = try TestWindow.init(allocator, io, &.{ previous_buffer[0..previous_len], current_buffer[0..current_len] }, 80, 24);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();

            var host = try BuiltinExtensionHost.init(allocator, workbench.builtinExtensionServices());
            defer host.deinit();
            try host.registerBuiltin(try helix_extension.create(allocator));
            host.activate();

            try workbench.group_actions.activateIndex(1);
            try std.testing.expectEqualStrings("current.txt", workbench.activeTab().?.input.getName());

            // Helix's native `:bc`/`:bclose` alias; it closes the current
            // buffer and the workbench activates the previously active one.
            try sendEx(host, "bc");
            try std.testing.expectEqual(@as(usize, 1), workbench.tabCount());
            try std.testing.expectEqualStrings("previous.txt", workbench.activeTab().?.input.getName());
        }

        test "Helix extension: :q confirms a dirty last file before quitting" {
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
            try host.registerBuiltin(try helix_extension.create(allocator));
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

        test "Helix: :wq saves and quits without a confirmation dialog" {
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

            const host = try BuiltinExtensionHost.init(allocator, workbench.builtinExtensionServices());
            defer host.deinit();
            try host.registerBuiltin(try helix_extension.create(allocator));
            host.activate();

            const tab = workbench.activeTab().?;
            try tab.ensureControllers();
            try std.testing.expect(host.dispatchKey(&.{ .key = .{ .char = 'i' } }));
            try std.testing.expect(host.dispatchKey(&.{ .key = .{ .text = "export ADDED=1" } }));
            try std.testing.expect(host.dispatchKey(&.{ .key = .enter }));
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

        test "Modal save and close runs save and close commands and vetoes failed saves" {
            const editor_input = @import("../../../vs/workbench/common/editor/editorInput.zig");
            const Gate = struct {
                calls: usize = 0,
                pending: ?editor_input.SaveCompletion = null,

                fn request(input: *editor_input.EditorInput, _: editor_input.GroupIdentifier, listener: ?editor_input.SaveCompletion) anyerror!void {
                    const self: *@This() = @ptrCast(@alignCast(input.impl.?));
                    self.calls += 1;
                    self.pending = listener;
                }
            };

            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            try tmp.dir.writeFile(io, .{ .sub_path = "notes.txt", .data = "alpha\n" });
            var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const path_len = try tmp.dir.realPathFile(io, "notes.txt", &path_buffer);

            const workbench_window = try TestWindow.init(allocator, io, &.{path_buffer[0..path_len]}, 80, 24);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();

            const host = try BuiltinExtensionHost.init(allocator, workbench.builtinExtensionServices());
            defer host.deinit();
            try host.registerBuiltin(try helix_extension.create(allocator));
            host.activate();

            const tab = workbench.activeTab().?;
            try tab.ensureControllers();
            const input = tab.input;
            const saved_impl = input.impl;
            const saved_request = input.request_save_fn;
            const saved_dirty_fn = input.is_dirty_fn;
            var gate: Gate = .{};
            input.impl = &gate;
            input.request_save_fn = Gate.request;
            input.is_dirty_fn = null;
            try input.setDirty(true);

            try sendEx(host, "wq");
            try std.testing.expectEqual(@as(usize, 1), gate.calls);
            try std.testing.expect(!workbench.isDialogOpen());
            try std.testing.expectEqual(@as(usize, 1), workbench.tabCount());
            try std.testing.expect(!workbench.lifecycle.will_shutdown);

            // A failed save never runs the close step.
            gate.pending.?.complete(gate.pending.?.context, false);
            try std.testing.expectEqual(@as(usize, 1), workbench.tabCount());
            try std.testing.expect(!workbench.isDialogOpen());
            try std.testing.expect(!workbench.lifecycle.will_shutdown);

            try sendEx(host, "wq");
            try std.testing.expectEqual(@as(usize, 2), gate.calls);
            const pending = gate.pending.?;
            input.impl = saved_impl;
            input.request_save_fn = saved_request;
            input.is_dirty_fn = saved_dirty_fn;
            pending.complete(pending.context, true);
            try std.testing.expectEqual(@as(usize, 0), workbench.tabCount());
            try std.testing.expect(!workbench.isDialogOpen());
            try std.testing.expect(workbench.lifecycle.will_shutdown);
        }

        test "Modal save and close saves active editor and closes clean siblings" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            try tmp.dir.writeFile(io, .{ .sub_path = "first.txt", .data = "one\n" });
            try tmp.dir.writeFile(io, .{ .sub_path = "second.txt", .data = "two\n" });
            var first_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            var second_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const first_len = try tmp.dir.realPathFile(io, "first.txt", &first_buffer);
            const second_len = try tmp.dir.realPathFile(io, "second.txt", &second_buffer);

            const workbench_window = try TestWindow.init(allocator, io, &.{second_buffer[0..second_len]}, 80, 24);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();
            try workbench.openPath(first_buffer[0..first_len]);

            const host = try BuiltinExtensionHost.init(allocator, workbench.builtinExtensionServices());
            defer host.deinit();
            try host.registerBuiltin(try helix_extension.create(allocator));
            host.activate();

            const tab = workbench.activeTab().?;
            try tab.ensureControllers();
            try tab.editor.insertText("EDIT ");
            try std.testing.expect(workbench.tabCount() == 2 and tab.editor.isDirty());

            try sendEx(host, "wq");
            try std.testing.expect(!workbench.isDialogOpen());
            try std.testing.expect(!workbench.lifecycle.will_shutdown);

            const deadline = time_compat.milliTimestamp(io) + 5_000;
            while (!workbench.lifecycle.will_shutdown and time_compat.milliTimestamp(io) < deadline) {
                try std.testing.expect(!workbench.isDialogOpen());
                _ = workbench.window_events.dispatch(time_compat.milliTimestamp(io));
                io.sleep(.fromMilliseconds(1), .awake) catch {};
            }
            try std.testing.expect(!workbench.isDialogOpen());
            try std.testing.expectEqual(@as(usize, 0), workbench.tabCount());
            try std.testing.expect(workbench.lifecycle.will_shutdown);

            const saved = try std.Io.Dir.cwd().readFileAlloc(io, first_buffer[0..first_len], allocator, .limited(1024));
            defer allocator.free(saved);
            try std.testing.expectEqualStrings("EDIT one\n", saved);
        }

        test "Helix: :wq save conflict offers Overwrite then saves and exits" {
            const IAction = @import("../../../vs/base/common/actions.zig").IAction;
            const external_text = "external version on disk that is longer than buffer\n";
            const expected_buffer = "EDIT alpha\n";
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            try tmp.dir.writeFile(io, .{ .sub_path = "conflict.txt", .data = "alpha\n" });
            var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const path_len = try tmp.dir.realPathFile(io, "conflict.txt", &path_buffer);
            const path = path_buffer[0..path_len];

            const workbench_window = try TestWindow.init(allocator, io, &.{path}, 80, 24);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();

            const host = try BuiltinExtensionHost.init(allocator, workbench.builtinExtensionServices());
            defer host.deinit();
            try host.registerBuiltin(try helix_extension.create(allocator));
            host.activate();

            const tab = workbench.activeTab().?;
            try tab.ensureControllers();
            try tab.editor.insertText("EDIT ");
            try std.testing.expect(tab.editor.isDirty());

            try tmp.dir.writeFile(io, .{ .sub_path = "conflict.txt", .data = external_text });
            {
                const file = try tmp.dir.openFile(io, "conflict.txt", .{ .mode = .read_write });
                defer file.close(io);
                try file.setTimestamps(io, .{ .modify_timestamp = .{ .new = .{ .nanoseconds = 1_600_000_000 * std.time.ns_per_s } } });
            }

            try sendEx(host, "wq");
            var overwrite: ?IAction = null;
            var conflict_items: usize = 0;
            const conflict_deadline = time_compat.milliTimestamp(io) + 5_000;
            while (overwrite == null and time_compat.milliTimestamp(io) < conflict_deadline) {
                try std.testing.expect(!workbench.isDialogOpen());
                for (workbench.notification_service.model.notifications.items) |item| {
                    for (item.actions.primary) |action| {
                        if (std.mem.eql(u8, action.label(), "Overwrite")) {
                            overwrite = action;
                            conflict_items += 1;
                            break;
                        }
                    }
                }
                if (overwrite != null) break;
                _ = workbench.window_events.dispatch(time_compat.milliTimestamp(io));
                io.sleep(.fromMilliseconds(1), .awake) catch {};
            }
            try std.testing.expect(overwrite != null);
            try std.testing.expectEqual(@as(usize, 1), conflict_items);
            try std.testing.expectEqualStrings("Overwrite", overwrite.?.label());
            try std.testing.expectEqual(@as(usize, 1), workbench.tabCount());
            try std.testing.expect(tab.editor.isDirty());
            try std.testing.expect(tab.editor.hasConflict());
            try std.testing.expect(std.mem.indexOf(u8, tab.editor.message(), "Conflict:") != null);
            try std.testing.expect(std.mem.indexOf(u8, tab.editor.message(), "Unable to save") == null);

            const before_overwrite = try std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(1024));
            defer allocator.free(before_overwrite);
            try std.testing.expectEqualStrings(external_text, before_overwrite);

            try overwrite.?.execute(null);
            const overwrite_deadline = time_compat.milliTimestamp(io) + 5_000;
            while ((tab.editor.isDirty() or tab.editor.document.hasPendingSave()) and time_compat.milliTimestamp(io) < overwrite_deadline) {
                _ = workbench.window_events.dispatch(time_compat.milliTimestamp(io));
                io.sleep(.fromMilliseconds(1), .awake) catch {};
            }
            _ = workbench.window_events.dispatch(time_compat.milliTimestamp(io));
            try std.testing.expect(!tab.editor.isDirty());
            try std.testing.expect(!tab.editor.document.conflict);
            try std.testing.expect(std.mem.indexOf(u8, tab.editor.message(), "Conflict:") == null);
            for (workbench.notification_service.model.notifications.items) |item| {
                for (item.actions.primary) |action| {
                    try std.testing.expect(!std.mem.eql(u8, action.label(), "Overwrite"));
                }
            }

            try sendEx(host, "wq");
            const quit_deadline = time_compat.milliTimestamp(io) + 5_000;
            while (!workbench.lifecycle.will_shutdown and time_compat.milliTimestamp(io) < quit_deadline) {
                try std.testing.expect(!workbench.isDialogOpen());
                _ = workbench.window_events.dispatch(time_compat.milliTimestamp(io));
                io.sleep(.fromMilliseconds(1), .awake) catch {};
            }
            try std.testing.expect(!workbench.isDialogOpen());
            try std.testing.expectEqual(@as(usize, 0), workbench.tabCount());
            try std.testing.expect(workbench.lifecycle.will_shutdown);

            const saved = try std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(1024));
            defer allocator.free(saved);
            try std.testing.expectEqualStrings(expected_buffer, saved);
        }

        test "Helix extension: deactivating flushes open undo group and closing evicts engine" {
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
            try host.registerBuiltin(try helix_extension.create(allocator));
            host.activate();

            // Put b.txt into select mode, close and reopen -> starts fresh in normal mode.
            try std.testing.expect(host.dispatchKey(&.{ .key = .{ .char = 'v' } }));
            try std.testing.expectEqualStrings("select", workbench.context_keys.getValue("helix.mode").string);
            try workbench.commands.execute("workbench.action.closeActiveEditor");
            try workbench.openPath(b_path);
            try std.testing.expectEqualStrings("normal", workbench.context_keys.getValue("helix.mode").string);

            // Enter Insert mode and deactivate -> undo group is flushed.
            const tab = workbench.activeTab().?;
            try std.testing.expect(host.dispatchKey(&.{ .key = .{ .char = 'i' } }));
            try std.testing.expect(tab.editor.undo_group_depth > 0);
            host.extensions.deactivateAll();
            try std.testing.expectEqual(@as(usize, 0), tab.editor.undo_group_depth);
        }
    };
}
