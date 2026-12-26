// Port of the terminal subset of
// `src/vs/editor/contrib/suggest/test/browser/suggest.test.ts`.

// The test root injects the real terminal View; the tests keep their
// upstream contribution path and all existing rendering assertions.
const ITextModel = @import("../../../../common/model.zig").ITextModel;
const editor_all = @import("../../../../editor.all.zig");
pub fn Tests(comptime ViewType: type) type {
    return struct {
        const View = ViewType;
        const std = @import("std");
        const ui = @import("ui");
        const Editor = @import("../../../../browser/widget/codeEditor/codeEditorWidgetTerminal.zig").Editor;
        const Position = @import("../../../../common/core/position.zig").Position;
        const SuggestController = @import("../../browser/suggestController.zig").SuggestController;
        const WordBasedCompletionProvider = @import("../../browser/wordBasedSuggestions.zig").WordBasedCompletionProvider;

        const Harness = struct {
            editor: *Editor,
            editor_focused: bool = true,
            frames: usize = 0,
            command_runs: usize = 0,
            last_command_id: [64]u8 = undefined,
            last_command_id_len: usize = 0,
            last_command_arg: [16]u8 = undefined,
            last_command_arg_len: usize = 0,

            fn textHeight(context: *anyopaque) usize {
                const self: *Harness = @ptrCast(@alignCast(context));
                return self.editor.textHeight();
            }

            fn visibleRowOf(_: *anyopaque, _: Position) ?usize {
                return 0;
            }

            fn requestFrame(context: *anyopaque) void {
                const self: *Harness = @ptrCast(@alignCast(context));
                self.frames += 1;
            }

            fn focusEditor(_: *anyopaque) void {}

            fn hasEditorFocus(context: *anyopaque) bool {
                const self: *Harness = @ptrCast(@alignCast(context));
                return self.editor_focused;
            }

            fn executeCommand(context: *anyopaque, command: @import("../../../../common/languages.zig").Command) anyerror!void {
                const self: *Harness = @ptrCast(@alignCast(context));
                self.command_runs += 1;
                self.last_command_id_len = @min(command.id.len, self.last_command_id.len);
                @memcpy(self.last_command_id[0..self.last_command_id_len], command.id[0..self.last_command_id_len]);
                if (command.arguments) |arguments| {
                    if (arguments == .array and arguments.array.items.len > 0 and arguments.array.items[0] == .string) {
                        const text = arguments.array.items[0].string;
                        self.last_command_arg_len = @min(text.len, self.last_command_arg.len);
                        @memcpy(self.last_command_arg[0..self.last_command_arg_len], text[0..self.last_command_arg_len]);
                    }
                }
            }
        };

        test "SuggestController: typing opens suggestions and Enter accepts" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            const editor = try editor_all.createFromText(allocator, io, "alpha\na", "test.txt", 40, 8);
            defer {
                editor.deinit();
                allocator.destroy(editor);
            }
            try editor.setCursorPosition(Position.init(2, 2));

            var provider = WordBasedCompletionProvider.init();
            const providers = [_]@import("../../../../common/languages/completion.zig").CompletionItemProvider{provider.interface()};
            var harness = Harness{ .editor = editor };
            const controller = try SuggestController.init(allocator, editor, &providers, .{
                .context = &harness,
                .text_height = Harness.textHeight,
                .visible_row_of = Harness.visibleRowOf,
                .request_frame = Harness.requestFrame,
                .focus_editor = Harness.focusEditor,
                .has_editor_focus = Harness.hasEditorFocus,
                .commands = .{ .context = @ptrCast(&harness), .execute = Harness.executeCommand },
            });
            var queue = @import("../../../../../base/common/windowDispatch.zig").Queue{ .io = io };
            defer controller.deinit();
            controller.attachWindow(&queue);

            // No shortcut: a typed word character schedules the 10 ms quick trigger.
            try editor.typeCharacter("l");
            try std.testing.expect(!controller.isOpen());
            const deadline = controller.model.deadline_ms.?;
            try std.testing.expect(!queue.dispatch(deadline - 1));
            try std.testing.expect(queue.dispatch(deadline));
            try std.testing.expect(controller.isOpen());
            try std.testing.expectEqual(@as(usize, 1), controller.model.completionModel().?.count());
            try std.testing.expectEqualStrings("alpha", controller.model.completionModel().?.selected().?.label);

            var enter = ui.KeyEvent{ .key = .enter };
            try std.testing.expect(try controller.handleKey(&enter, 10));
            try std.testing.expect(!controller.isOpen());

            const line = try editor.model.getLineContent(2);
            defer line.deinit();
            try std.testing.expectEqualStrings("alpha", line.items);
            try std.testing.expectEqual(@as(usize, 6), editor.modelCursorPosition().column);
            // The cursor event for bracketed paste has its upstream Paste reason,
            // so it does not retrigger quick suggestions.
            try editor.pasteText(" beta");
            try std.testing.expect(!controller.model.hasPendingTrigger());
        }

        test "SuggestController: CJK punctuation triggers without splitting its UTF-8 bytes" {
            const allocator = std.testing.allocator;
            const editor = try editor_all.createFromText(allocator, std.testing.io, "", "test.txt", 40, 8);
            defer {
                editor.deinit();
                allocator.destroy(editor);
            }
            try editor.setCursorPosition(Position.init(1, 1));
            var provider = StaticProvider{ .items = &.{.{
                .label = "fullwidth",
                .insert_text = "。ok",
                .commit_characters = &.{"。"},
            }} };
            var providers = [_]completion.CompletionItemProvider{provider.interface()};
            providers[0].trigger_characters = &.{"。"};
            var harness = makeHarness(editor);
            const controller = try makeController(allocator, editor, &harness, &providers);
            defer controller.deinit();

            try editor.typeCharacter("。");
            try std.testing.expect(controller.isOpen());
            try std.testing.expectEqual(@import("../../browser/suggestModel.zig").Trigger.character, controller.model.trigger);
            try std.testing.expectEqual(@as(usize, 1), controller.model.completionModel().?.count());
            try std.testing.expectEqualStrings("fullwidth", controller.model.completionModel().?.selected().?.label);
            try std.testing.expect(controller.model.hasCommitCharacterText("。"));
        }

        test "SuggestController: Escape dismisses and focus change cancels" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            const editor = try editor_all.createFromText(allocator, io, "alpha\nal", "test.txt", 40, 8);
            defer {
                editor.deinit();
                allocator.destroy(editor);
            }
            try editor.setCursorPosition(Position.init(2, 3));

            var provider = WordBasedCompletionProvider.init();
            const providers = [_]@import("../../../../common/languages/completion.zig").CompletionItemProvider{provider.interface()};
            var harness = Harness{ .editor = editor };
            const controller = try SuggestController.init(allocator, editor, &providers, .{
                .context = &harness,
                .text_height = Harness.textHeight,
                .visible_row_of = Harness.visibleRowOf,
                .request_frame = Harness.requestFrame,
                .focus_editor = Harness.focusEditor,
                .has_editor_focus = Harness.hasEditorFocus,
                .commands = .{ .context = @ptrCast(&harness), .execute = Harness.executeCommand },
            });
            defer controller.deinit();

            _ = try controller.onTypedCharacter('l', 0);
            _ = try controller.onTick(10);
            try std.testing.expect(controller.isOpen());

            var escape = ui.KeyEvent{ .key = .escape };
            try std.testing.expect(try controller.handleKey(&escape, 10));
            try std.testing.expect(!controller.isOpen());

            controller.cancel();
            harness.editor_focused = true;
            _ = try controller.onTypedCharacter('l', 20);
            harness.editor_focused = false;
            try std.testing.expect(!try controller.onTick(40));
            try std.testing.expect(!controller.isOpen());
            // A real focus event cancels an already visible suggestion session.
            harness.editor_focused = true;
            _ = try controller.model.triggerExplicit(50);
            try std.testing.expect(controller.isOpen());
            editor.emitViewEvent(.{ .ViewFocusChanged = .{ .isFocused = false } });
            try std.testing.expect(!controller.isOpen());
        }

        test "SuggestController: widget renders below the caret and filters" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            const editor = try editor_all.createFromText(allocator, io, "alpha\n", "test.txt", 40, 8);
            defer {
                editor.deinit();
                allocator.destroy(editor);
            }
            try editor.setCursorPosition(Position.init(2, 1));
            try editor.insertText("al");

            var provider = WordBasedCompletionProvider.init();
            const providers = [_]@import("../../../../common/languages/completion.zig").CompletionItemProvider{provider.interface()};
            var harness = Harness{ .editor = editor };
            const controller = try SuggestController.init(allocator, editor, &providers, .{
                .context = &harness,
                .text_height = Harness.textHeight,
                .visible_row_of = Harness.visibleRowOf,
                .request_frame = Harness.requestFrame,
                .focus_editor = Harness.focusEditor,
                .has_editor_focus = Harness.hasEditorFocus,
                .commands = .{ .context = @ptrCast(&harness), .execute = Harness.executeCommand },
            });
            defer controller.deinit();

            const view = try View.init(allocator, editor);
            defer view.deinit();
            try view.addContentWidget(controller.widgetInterface());

            _ = try controller.onTypedCharacter('l', 0);
            _ = try controller.onTick(10);
            try std.testing.expect(controller.isOpen());
            try view.refresh();

            var out: std.Io.Writer.Allocating = .init(allocator);
            defer out.deinit();
            try view.renderAnsi(&out.writer);
            const grid = view.surface.grid();
            const row = 2;
            const text = try grid.rowText(allocator, row);
            defer allocator.free(text);
            try std.testing.expect(std.mem.indexOf(u8, text, "alpha") != null);

            try editor.typeCharacter("p");
            try view.refresh();
            try std.testing.expectEqual(@as(usize, 1), controller.model.completionModel().?.count());

            // The provider range was captured for the "al" prefix. After refiltering
            // to "alp", accepting must replace the whole current word, not leave the
            // later "p" behind.
            var enter = ui.KeyEvent{ .key = .enter };
            try std.testing.expect(try controller.handleKey(&enter, 20));
            const line = try editor.model.getLineContent(2);
            defer line.deinit();
            try std.testing.expectEqualStrings("alpha", line.items);
        }

        test "SuggestController: suggestion icons use symbol colors unless focused" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            const editor = try editor_all.createFromText(allocator, io, "a", "test.txt", 60, 14);
            defer {
                editor.deinit();
                allocator.destroy(editor);
            }

            const Color = @import("../../../../../base/common/color.zig").Color;
            const IColorTheme = @import("../../../../../platform/theme/common/themeService.zig").IColorTheme;
            const TestTheme = struct {
                class_color: Color = .{ .r = 0x10, .g = 0x20, .b = 0x30, .a = 1 },
                method_color: Color = .{ .r = 0x40, .g = 0x50, .b = 0x60, .a = 1 },
                selected_icon_color: Color = .{ .r = 0xA0, .g = 0xB0, .b = 0xC0, .a = 1 },

                fn interface(self: *@This()) IColorTheme {
                    return .{ .theme_type = .DARK, .label = "test", .context = self, .vtable = &vtable };
                }
                const vtable = IColorTheme.VTable{
                    .getColor = getColor,
                    .defines = defines,
                    .getTokenStyleMetadata = getTokenStyleMetadata,
                };
                fn getColor(context: *anyopaque, id: []const u8, _: bool) ?Color {
                    const self: *@This() = @ptrCast(@alignCast(context));
                    if (std.mem.eql(u8, id, "symbolIcon.classForeground")) return self.class_color;
                    if (std.mem.eql(u8, id, "symbolIcon.methodForeground")) return self.method_color;
                    if (std.mem.eql(u8, id, "editorSuggestWidget.selectedIconForeground")) return self.selected_icon_color;
                    return null;
                }
                fn defines(_: *anyopaque, _: []const u8) bool {
                    return false;
                }
                fn getTokenStyleMetadata(_: *anyopaque, _: []const u8, _: []const []const u8, _: []const u8) ?@import("../../../../../platform/theme/common/themeService.zig").ITokenStyle {
                    return null;
                }
            };
            var theme_state = TestTheme{};
            const items = [_]completion.CompletionItem{
                .{ .label = "alpha", .insert_text = "alpha", .kind = .Class },
                .{ .label = "beta", .insert_text = "beta", .kind = .Method },
                .{ .label = "gamma", .insert_text = "gamma", .kind = .Class },
            };
            var provider = StaticProvider{ .items = &items };
            const providers = [_]completion.CompletionItemProvider{provider.interface()};
            var harness = makeHarness(editor);
            const controller = try makeController(allocator, editor, &harness, &providers);
            defer controller.deinit();
            controller.widget.setTheme(.{
                .color_theme = theme_state.interface(),
                .selected_icon = .{ .r = 0xA0, .g = 0xB0, .b = 0xC0 },
            });
            const view = try View.init(allocator, editor);
            defer view.deinit();
            try view.addContentWidget(controller.widgetInterface());
            _ = try controller.model.triggerExplicit(0);
            _ = try controller.onTick(10);
            controller.widget.show(Position.init(1, 1));
            try view.refresh();

            var out: std.Io.Writer.Allocating = .init(allocator);
            defer out.deinit();
            try view.renderAnsi(&out.writer);
            const grid = view.surface.grid();
            var saw_class = false;
            var saw_method = false;
            var saw_selected = false;
            for (grid.fg) |cell| {
                if (cell == ui.cell.packColor(.{ .r = 0x10, .g = 0x20, .b = 0x30 })) saw_class = true;
                if (cell == ui.cell.packColor(.{ .r = 0x40, .g = 0x50, .b = 0x60 })) saw_method = true;
                if (cell == ui.cell.packColor(.{ .r = 0xA0, .g = 0xB0, .b = 0xC0 })) saw_selected = true;
            }
            try std.testing.expect(saw_class);
            try std.testing.expect(saw_method);
            try std.testing.expect(saw_selected);

            // A live color theme change repaints the inline icon color.
            theme_state.class_color = .{ .r = 0x11, .g = 0x22, .b = 0x33, .a = 1 };
            controller.widget.setTheme(.{
                .color_theme = theme_state.interface(),
                .selected_icon = .{ .r = 0xA0, .g = 0xB0, .b = 0xC0 },
            });
            try view.refresh();
            try view.renderAnsi(&out.writer);
            var saw_new_class = false;
            for (view.surface.grid().fg) |cell| {
                if (cell == ui.cell.packColor(.{ .r = 0x11, .g = 0x22, .b = 0x33 })) saw_new_class = true;
            }
            try std.testing.expect(saw_new_class);
        }

        const completion = @import("../../../../common/languages/completion.zig");
        const Range = @import("../../../../common/core/range.zig").Range;
        const Selection = @import("../../../../common/core/selection.zig").Selection;
        const CancellationToken = @import("../../../../../base/common/cancellation.zig").CancellationToken;

        const StaticProvider = struct {
            items: []const completion.CompletionItem,
            documentation: ?[]const u8 = null,

            fn interface(self: *StaticProvider) completion.CompletionItemProvider {
                return .{
                    .context = self,
                    .provide_completion_items = provide,
                    .resolve_completion_item = if (self.documentation != null) resolve else null,
                };
            }

            fn provide(context: *anyopaque, _: std.mem.Allocator, _: ITextModel, _: Position, _: completion.CompletionContext, _: CancellationToken) anyerror!completion.CompletionList {
                const self: *StaticProvider = @ptrCast(@alignCast(context));
                return .{ .items = self.items };
            }

            fn resolve(context: *anyopaque, _: std.mem.Allocator, _: ITextModel, item: completion.CompletionItem) anyerror!completion.CompletionItem {
                const self: *StaticProvider = @ptrCast(@alignCast(context));
                var result = item;
                result.documentation = self.documentation;
                result.resolved = true;
                return result;
            }
        };

        fn makeHarness(editor: *Editor) Harness {
            return .{ .editor = editor };
        }

        fn makeController(allocator: std.mem.Allocator, editor: *Editor, harness: *Harness, providers: []const completion.CompletionItemProvider) !*SuggestController {
            return SuggestController.init(allocator, editor, providers, .{
                .context = harness,
                .text_height = Harness.textHeight,
                .visible_row_of = Harness.visibleRowOf,
                .request_frame = Harness.requestFrame,
                .focus_editor = Harness.focusEditor,
                .has_editor_focus = Harness.hasEditorFocus,
                .commands = .{ .context = @ptrCast(harness), .execute = Harness.executeCommand },
            });
        }

        test "SuggestController: accepted items execute their completion command" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            const editor = try editor_all.createFromText(allocator, io, "a", "test.txt", 40, 8);
            defer {
                editor.deinit();
                allocator.destroy(editor);
            }
            const items = [_]completion.CompletionItem{.{
                .label = "alpha",
                .insert_text = "alpha",
                .command = .{ .id = "test.afterAccept", .title = "After accept" },
            }};
            var provider = StaticProvider{ .items = &items };
            const providers = [_]completion.CompletionItemProvider{provider.interface()};
            var harness = makeHarness(editor);
            const controller = try makeController(allocator, editor, &harness, &providers);
            defer controller.deinit();
            _ = try controller.model.triggerExplicit(0);
            _ = try controller.onTick(10);
            var enter = ui.KeyEvent{ .key = .enter };
            try std.testing.expect(try controller.handleKey(&enter, 0));
            try std.testing.expectEqual(@as(usize, 1), harness.command_runs);
            try editor.undo();
            const line = try editor.model.getLineContent(1);
            defer line.deinit();
            try std.testing.expectEqualStrings("a", line.items);
        }

        test "SuggestController: accepted completion commands survive session reset" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            const editor = try editor_all.createFromText(allocator, io, "a", "test.txt", 40, 8);
            defer {
                editor.deinit();
                allocator.destroy(editor);
            }
            const Owner = struct {
                id_text: ?[]u8 = null,
                arg_text: ?[]u8 = null,
                disposed: bool = false,

                fn dispose(context: *anyopaque) void {
                    const self: *@This() = @ptrCast(@alignCast(context));
                    if (self.id_text) |text| @memset(text, 'x');
                    if (self.arg_text) |text| @memset(text, 'y');
                    self.disposed = true;
                }
            };
            const Provider = struct {
                owner: *Owner,

                fn interface(self: *@This()) completion.CompletionItemProvider {
                    return .{ .context = self, .provide_completion_items = provide };
                }

                fn provide(context: *anyopaque, arena: std.mem.Allocator, _: ITextModel, _: Position, _: completion.CompletionContext, _: CancellationToken) anyerror!completion.CompletionList {
                    const self: *@This() = @ptrCast(@alignCast(context));
                    const id_text = try arena.dupe(u8, "test.afterAccept");
                    const arg_text = try arena.dupe(u8, "arg");
                    self.owner.id_text = id_text;
                    self.owner.arg_text = arg_text;
                    var arguments = std.json.Array.init(arena);
                    try arguments.append(.{ .string = arg_text });
                    const items = try arena.alloc(completion.CompletionItem, 1);
                    items[0] = .{
                        .label = try arena.dupe(u8, "alpha"),
                        .insert_text = try arena.dupe(u8, "alpha"),
                        .command = .{
                            .id = id_text,
                            .title = try arena.dupe(u8, "After accept"),
                            .arguments = .{ .array = arguments },
                        },
                    };
                    return .{
                        .items = items,
                        .disposable = .{ .context = self.owner, .disposeFn = Owner.dispose },
                    };
                }
            };
            var owner = Owner{};
            var provider = Provider{ .owner = &owner };
            const providers = [_]completion.CompletionItemProvider{provider.interface()};
            var harness = makeHarness(editor);
            const controller = try makeController(allocator, editor, &harness, &providers);
            defer controller.deinit();
            _ = try controller.model.triggerExplicit(0);
            _ = try controller.onTick(10);
            var enter = ui.KeyEvent{ .key = .enter };
            try std.testing.expect(try controller.handleKey(&enter, 0));
            try std.testing.expect(owner.disposed);
            try std.testing.expectEqual(@as(usize, 1), harness.command_runs);
            try std.testing.expectEqualStrings("test.afterAccept", harness.last_command_id[0..harness.last_command_id_len]);
            try std.testing.expectEqualStrings("arg", harness.last_command_arg[0..harness.last_command_arg_len]);
        }

        test "SuggestController: accepted trigger-suggest command retriggers the model directly" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            const editor = try editor_all.createFromText(allocator, io, "a", "test.txt", 40, 8);
            defer {
                editor.deinit();
                allocator.destroy(editor);
            }
            const Provider = struct {
                calls: usize = 0,
                released: usize = 0,

                fn provide(context: *anyopaque, allocator_: std.mem.Allocator, _: ITextModel, _: Position, _: completion.CompletionContext, _: CancellationToken) anyerror!completion.CompletionList {
                    const self: *@This() = @ptrCast(@alignCast(context));
                    self.calls += 1;
                    const items = try allocator_.alloc(completion.CompletionItem, 1);
                    items[0] = .{
                        .label = "alpha",
                        .insert_text = "alpha",
                        .command = .{ .id = "editor.action.triggerSuggest", .title = "Trigger suggest" },
                    };
                    return .{ .items = items, .disposable = .{ .context = self, .disposeFn = release } };
                }

                fn release(context: *anyopaque) void {
                    const self: *@This() = @ptrCast(@alignCast(context));
                    self.released += 1;
                }
            };
            var provider = Provider{};
            const providers = [_]completion.CompletionItemProvider{.{
                .context = &provider,
                .provide_completion_items = Provider.provide,
            }};
            var harness = makeHarness(editor);
            const controller = try makeController(allocator, editor, &harness, &providers);
            defer controller.deinit();
            _ = try controller.model.triggerExplicit(0);
            try std.testing.expectEqual(@as(usize, 1), provider.calls);
            var enter = ui.KeyEvent{ .key = .enter };
            try std.testing.expect(try controller.handleKey(&enter, 0));
            try std.testing.expectEqual(@as(usize, 0), harness.command_runs);
            try std.testing.expectEqual(@as(usize, 2), provider.calls);
            try std.testing.expectEqual(@as(usize, 1), provider.released);
            try std.testing.expect(controller.isOpen());
            try std.testing.expectEqualStrings("alpha", controller.model.selectedItem().?.label);
        }

        test "SuggestController: asynchronous completion command clears after settlement" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            const languages = @import("../../../../common/languages.zig");
            const platform_commands = @import("../../../../../platform/commands/common/commands.zig");
            const editor = try editor_all.createFromText(allocator, io, "a", "test.txt", 40, 8);
            defer {
                editor.deinit();
                allocator.destroy(editor);
            }
            const Provider = struct {
                disposed: bool = false,

                fn provide(context: *anyopaque, allocator_: std.mem.Allocator, _: ITextModel, _: Position, _: completion.CompletionContext, _: CancellationToken) anyerror!completion.CompletionList {
                    const self: *@This() = @ptrCast(@alignCast(context));
                    const items = try allocator_.alloc(completion.CompletionItem, 1);
                    items[0] = .{
                        .label = "alpha",
                        .insert_text = "alpha",
                        .command = .{ .id = "test.async", .title = "Async" },
                    };
                    return .{ .items = items, .disposable = .{ .context = self, .disposeFn = release } };
                }

                fn release(context: *anyopaque) void {
                    const self: *@This() = @ptrCast(@alignCast(context));
                    self.disposed = true;
                }
            };
            const AsyncHost = struct {
                calls: usize = 0,
                pending: ?platform_commands.Completion = null,

                fn execute(_: *anyopaque, _: languages.Command) anyerror!void {}

                fn executeWithCompletion(context: *anyopaque, _: languages.Command, completion_value: platform_commands.Completion) anyerror!void {
                    const self: *@This() = @ptrCast(@alignCast(context));
                    self.calls += 1;
                    self.pending = completion_value;
                }
            };
            var provider = Provider{};
            const providers = [_]completion.CompletionItemProvider{.{
                .context = &provider,
                .provide_completion_items = Provider.provide,
            }};
            var harness = makeHarness(editor);
            var async_host = AsyncHost{};
            const controller = try SuggestController.init(allocator, editor, &providers, .{
                .context = &harness,
                .text_height = Harness.textHeight,
                .visible_row_of = Harness.visibleRowOf,
                .request_frame = Harness.requestFrame,
                .focus_editor = Harness.focusEditor,
                .has_editor_focus = Harness.hasEditorFocus,
                .commands = .{ .context = &async_host, .execute = AsyncHost.execute, .execute_with_completion = AsyncHost.executeWithCompletion },
            });
            defer controller.deinit();
            var queue = @import("../../../../../base/common/windowDispatch.zig").Queue{ .io = io };
            controller.attachWindow(&queue);
            _ = try controller.model.triggerExplicit(0);
            var enter = ui.KeyEvent{ .key = .enter };
            try std.testing.expect(try controller.handleKey(&enter, 0));
            try std.testing.expectEqual(@as(usize, 1), async_host.calls);
            try std.testing.expect(!provider.disposed);
            const pending = async_host.pending orelse return error.MissingCommandCompletion;
            async_host.pending = null;
            pending.finish(pending.context, null);
            try std.testing.expect(provider.disposed);
        }

        test "SuggestController: cancel retains completion list caches until clear" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            const editor = try editor_all.createFromText(allocator, io, "a", "test.txt", 40, 8);
            defer {
                editor.deinit();
                allocator.destroy(editor);
            }
            const Provider = struct {
                released: usize = 0,

                fn provide(context: *anyopaque, allocator_: std.mem.Allocator, _: ITextModel, _: Position, _: completion.CompletionContext, _: CancellationToken) anyerror!completion.CompletionList {
                    const self: *@This() = @ptrCast(@alignCast(context));
                    const items = try allocator_.alloc(completion.CompletionItem, 1);
                    items[0] = .{ .label = "alpha", .insert_text = "alpha" };
                    return .{ .items = items, .disposable = .{ .context = self, .disposeFn = release } };
                }

                fn release(context: *anyopaque) void {
                    const self: *@This() = @ptrCast(@alignCast(context));
                    self.released += 1;
                }
            };
            var provider = Provider{};
            const providers = [_]completion.CompletionItemProvider{.{
                .context = &provider,
                .provide_completion_items = Provider.provide,
            }};
            var harness = makeHarness(editor);
            const controller = try makeController(allocator, editor, &harness, &providers);
            defer controller.deinit();
            _ = try controller.model.triggerExplicit(0);
            controller.model.cancel();
            try std.testing.expectEqual(@as(usize, 0), provider.released);
            controller.cancel();
            try std.testing.expectEqual(@as(usize, 1), provider.released);
        }

        test "SuggestController: deferred provider results refilter the open session" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            const editor = try editor_all.createFromText(allocator, io, "al", "test.txt", 40, 8);
            defer {
                editor.deinit();
                allocator.destroy(editor);
            }
            try editor.setCursorPosition(Position.init(1, 3));
            const immediate = [_]completion.CompletionItem{.{ .label = "alpha", .insert_text = "alpha" }};
            const Deferred = struct {
                callback: ?completion.CompletionRequest.Callback = null,
                callback_context: ?*anyopaque = null,
                fn interface(self: *@This()) completion.CompletionItemProvider {
                    return .{ .context = self, .provide_completion_items = provide, .provide_completion_items_deferred = deferred };
                }
                fn provide(_: *anyopaque, _: std.mem.Allocator, _: ITextModel, _: Position, _: completion.CompletionContext, _: CancellationToken) anyerror!completion.CompletionList {
                    return .{ .items = &immediate };
                }
                fn deferred(context: *anyopaque, _: std.mem.Allocator, _: ITextModel, _: Position, _: completion.CompletionContext, _: CancellationToken) anyerror!?completion.CompletionRequest {
                    return .{
                        .context = context,
                        .on_complete = onComplete,
                        .cancel = cancel,
                    };
                }
                fn onComplete(context: *anyopaque, callback_context: *anyopaque, callback: completion.CompletionRequest.Callback) void {
                    const self: *@This() = @ptrCast(@alignCast(context));
                    self.callback = callback;
                    self.callback_context = callback_context;
                }
                fn cancel(context: *anyopaque) void {
                    const self: *@This() = @ptrCast(@alignCast(context));
                    self.callback = null;
                }
            };
            var deferred = Deferred{};
            var providers = [_]completion.CompletionItemProvider{deferred.interface()};
            providers[0].trigger_characters = &.{"\""};
            var harness = makeHarness(editor);
            const controller = try makeController(allocator, editor, &harness, &providers);
            defer controller.deinit();
            // Ctrl+Space before the automatic request shows a widget must
            // invoke all providers instead of toggling the hidden details.
            try std.testing.expect(try controller.onTypedCharacter('"', 0));
            try std.testing.expect(controller.model.isLoading());
            var invoke = ui.KeyEvent{ .key = .{ .char = ' ' }, .mods = .{ .ctrl = true } };
            try std.testing.expect(try controller.handleKey(&invoke, 10));
            try std.testing.expectEqual(.explicit, controller.model.trigger);
            // A provider with a deferred request does not contribute immediate
            // items; the list opens when the request completes.
            try std.testing.expectEqual(@as(usize, 0), controller.model.completionModel().?.count());
            const callback = deferred.callback orelse return error.MissingDeferredRequest;
            const extra = [_]completion.CompletionItem{
                .{ .label = "alphabet", .insert_text = "alphabet" },
                .{ .label = "beta", .insert_text = "beta" },
            };
            callback(deferred.callback_context.?, &deferred, .{ .items = &extra });
            try std.testing.expectEqual(@as(usize, 1), controller.model.completionModel().?.count());
            try std.testing.expectEqualStrings("alphabet", controller.model.selectedItem().?.label);
        }

        test "SuggestController: additional edits and multi-cursor acceptance" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            const editor = try editor_all.createFromText(allocator, io, "a\nb", "test.txt", 40, 8);
            defer {
                editor.deinit();
                allocator.destroy(editor);
            }
            try editor.setSelections(&[_]Selection{
                Selection.init(1, 1, 1, 1),
                Selection.init(2, 1, 2, 1),
            });

            const extra = [_]completion.TextEdit{.{ .range = Range.init(2, 2, 2, 2), .new_text = "> " }};
            const items = [_]completion.CompletionItem{.{
                .label = "!",
                .insert_text = "!",
                .additional_text_edits = &extra,
            }};
            var provider = StaticProvider{ .items = &items };
            const providers = [_]completion.CompletionItemProvider{provider.interface()};
            var harness = makeHarness(editor);
            const controller = try makeController(allocator, editor, &harness, &providers);
            defer controller.deinit();

            _ = try controller.model.triggerExplicit(0);
            try std.testing.expect(controller.isOpen());
            var enter = ui.KeyEvent{ .key = .enter };
            try std.testing.expect(try controller.handleKey(&enter, 0));

            const line1 = try editor.model.getLineContent(1);
            defer line1.deinit();
            const line2 = try editor.model.getLineContent(2);
            defer line2.deinit();
            try std.testing.expectEqualStrings("!a", line1.items);
            try std.testing.expectEqualStrings("!b> ", line2.items);
        }

        test "SuggestController: commit character accepts before inserting" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            const editor = try editor_all.createFromText(allocator, io, "foo\nf", "test.txt", 40, 8);
            defer {
                editor.deinit();
                allocator.destroy(editor);
            }
            try editor.setCursorPosition(Position.init(2, 2));

            const items = [_]completion.CompletionItem{.{
                .label = "foo",
                .insert_text = "foo",
                .commit_characters = &.{"."},
            }};
            var provider = StaticProvider{ .items = &items };
            const providers = [_]completion.CompletionItemProvider{provider.interface()};
            var harness = makeHarness(editor);
            const controller = try makeController(allocator, editor, &harness, &providers);
            defer controller.deinit();

            _ = try controller.onTypedCharacter('f', 0);
            _ = try controller.onTick(10);
            var commit = ui.KeyEvent{ .key = .{ .char = '.' } };
            try std.testing.expect(try controller.handleKey(&commit, 10));
            const line = try editor.model.getLineContent(2);
            defer line.deinit();
            try std.testing.expectEqualStrings("foo", line.items);
        }

        test "SuggestController: resolve supplies documentation" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            const editor = try editor_all.createFromText(allocator, io, "foo\nf", "test.txt", 40, 8);
            defer {
                editor.deinit();
                allocator.destroy(editor);
            }
            try editor.setCursorPosition(Position.init(2, 2));

            const items = [_]completion.CompletionItem{.{ .label = "foo", .insert_text = "foo" }};
            var provider = StaticProvider{ .items = &items, .documentation = "Documented foo" };
            const providers = [_]completion.CompletionItemProvider{provider.interface()};
            var harness = makeHarness(editor);
            const controller = try makeController(allocator, editor, &harness, &providers);
            defer controller.deinit();

            _ = try controller.onTypedCharacter('f', 0);
            _ = try controller.onTick(10);
            _ = try controller.model.resolveSelected();
            try std.testing.expectEqualStrings("Documented foo", controller.model.selectedItem().?.documentation.?);
        }

        test "SuggestController: snippet placeholders become a session" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            const editor = try editor_all.createFromText(allocator, io, "", "test.txt", 40, 8);
            defer {
                editor.deinit();
                allocator.destroy(editor);
            }

            const items = [_]completion.CompletionItem{.{
                .label = "fn",
                .insert_text = "fn ${1:name}() {\n\t$0\n}",
                .insert_text_rules = @backingInt(completion.CompletionItemInsertTextRule.InsertAsSnippet),
            }};
            var provider = StaticProvider{ .items = &items };
            const providers = [_]completion.CompletionItemProvider{provider.interface()};
            var harness = makeHarness(editor);
            const controller = try makeController(allocator, editor, &harness, &providers);
            defer controller.deinit();

            _ = try controller.model.triggerExplicit(0);
            var enter = ui.KeyEvent{ .key = .enter };
            try std.testing.expect(try controller.handleKey(&enter, 0));
            try std.testing.expect(controller.hasSnippetSession());

            const selection = editor.modelSelection();
            try std.testing.expectEqual(@as(usize, 4), selection.startColumn);
            try std.testing.expectEqual(@as(usize, 8), selection.endColumn);
            try editor.insertText("do_it");
            var tab = ui.KeyEvent{ .key = .tab };
            try std.testing.expect(try controller.handleKey(&tab, 0));

            const text = try editor.model.getValue(.TextDefined, false);
            defer text.deinit();
            try std.testing.expect(std.mem.indexOf(u8, text.items, "fn do_it() {") != null);
            try std.testing.expect(std.mem.indexOf(u8, text.items, "$") == null);
        }

        test "SuggestController: deferred provider reports loading then results" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            const editor = try editor_all.createFromText(allocator, io, "foo\nf", "test.txt", 40, 8);
            defer {
                editor.deinit();
                allocator.destroy(editor);
            }
            try editor.setCursorPosition(Position.init(2, 2));

            const items = [_]completion.CompletionItem{.{ .label = "foo", .insert_text = "foo" }};

            const window_dispatch = @import("../../../../../base/common/windowDispatch.zig");
            var queue = window_dispatch.Queue{ .io = io };
            const DeferredState = struct {
                ready_at: i64,
                items: []const completion.CompletionItem,
                task: window_dispatch.Task,
                callback_context: *anyopaque = undefined,
                callback: completion.CompletionRequest.Callback = undefined,

                fn onComplete(context: *anyopaque, callback_context: *anyopaque, callback: completion.CompletionRequest.Callback) void {
                    const self: *@This() = @ptrCast(@alignCast(context));
                    self.callback_context = callback_context;
                    self.callback = callback;
                    self.task.schedule(self.ready_at);
                }

                fn run(context: *anyopaque, _: i64, _: bool) bool {
                    const self: *@This() = @ptrCast(@alignCast(context));
                    self.callback(self.callback_context, self, .{ .items = self.items });
                    return true;
                }

                fn cancel(context: *anyopaque) void {
                    const self: *@This() = @ptrCast(@alignCast(context));
                    self.task.schedule(null);
                }
            };

            const DeferredProvider = struct {
                ready_at: i64,
                queue: *window_dispatch.Queue,
                items: []const completion.CompletionItem,

                fn interface(self: *@This()) completion.CompletionItemProvider {
                    return .{
                        .context = self,
                        .provide_completion_items = provide,
                        .provide_completion_items_deferred = deferred,
                    };
                }

                fn provide(_: *anyopaque, _: std.mem.Allocator, _: ITextModel, _: Position, _: completion.CompletionContext, _: CancellationToken) anyerror!completion.CompletionList {
                    return .{};
                }

                fn deferred(context: *anyopaque, session_allocator: std.mem.Allocator, _: ITextModel, _: Position, _: completion.CompletionContext, _: CancellationToken) anyerror!?completion.CompletionRequest {
                    const self: *@This() = @ptrCast(@alignCast(context));
                    const state = try session_allocator.create(DeferredState);
                    state.* = .{ .ready_at = self.ready_at, .items = self.items, .task = .{ .queue = self.queue, .context = state, .run = DeferredState.run } };
                    return .{
                        .context = state,
                        .on_complete = DeferredState.onComplete,
                        .cancel = DeferredState.cancel,
                    };
                }
            };

            var provider = DeferredProvider{ .ready_at = 10, .items = &items, .queue = &queue };
            const providers = [_]completion.CompletionItemProvider{provider.interface()};
            var harness = makeHarness(editor);
            const controller = try makeController(allocator, editor, &harness, &providers);
            defer controller.deinit();
            controller.attachWindow(&queue);

            _ = try controller.model.triggerExplicit(0);
            try std.testing.expect(controller.isOpen());
            try std.testing.expect(controller.model.isLoading());
            try std.testing.expect(!queue.dispatch(0));
            try std.testing.expect(controller.model.isLoading());
            try std.testing.expect(queue.dispatch(10));
            try std.testing.expect(!controller.model.isLoading());
            try std.testing.expectEqual(@as(usize, 1), controller.model.completionModel().?.count());
            try std.testing.expectEqualStrings("foo", controller.model.selectedItem().?.label);

            // Cancellation removes the provider callback before freeing its arena.
            _ = try controller.model.triggerExplicit(0);
            try std.testing.expect(controller.model.isLoading());
            controller.cancel();
            try std.testing.expect(!queue.dispatch(10));
            try std.testing.expect(!controller.isOpen());

            // Editor model replacement must cancel the same provider request
            // before destroying its previous document. The contribution and
            // completion widget themselves remain available to the new model.
            const widget = controller.widget;
            _ = try controller.model.triggerExplicit(0);
            try std.testing.expect(controller.model.isLoading());
            const Document = @import("../../../../browser/widget/codeEditor/codeEditorWidgetTerminal.zig").EditorDocument;
            const next = try Document.createFromText(allocator, io, "next.txt", "f", null);
            defer next.release();
            try editor.setModel(next);
            try std.testing.expect(!queue.dispatch(10));
            try std.testing.expect(!controller.isOpen());
            try std.testing.expectEqual(widget, controller.widget);
            try editor.setCursorPosition(Position.init(1, 2));
            _ = try controller.model.triggerExplicit(0);
            try std.testing.expect(controller.model.isLoading());
            try std.testing.expect(queue.dispatch(10));
            try std.testing.expectEqualStrings("foo", controller.model.selectedItem().?.label);
        }

        test "SuggestController: resolved documentation appears in the details pane; markdown selection" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            const editor = try editor_all.createFromText(allocator, io, "foo\nf", "test.txt", 60, 10);
            defer {
                editor.deinit();
                allocator.destroy(editor);
            }
            try editor.setCursorPosition(Position.init(2, 2));

            const items = [_]completion.CompletionItem{.{ .label = "foo", .insert_text = "foo" }};
            var provider = StaticProvider{ .items = &items, .documentation = "DOCS-FOO" };
            const providers = [_]completion.CompletionItemProvider{provider.interface()};
            var harness = makeHarness(editor);
            const controller = try makeController(allocator, editor, &harness, &providers);
            defer controller.deinit();

            const view = try View.init(allocator, editor);
            defer view.deinit();
            try view.addContentWidget(controller.widgetInterface());
            try view.addOverlayWidget(controller.widget.details.interface());

            _ = try controller.onTypedCharacter('f', 0);
            _ = try controller.onTick(10);
            controller.widget.toggleDetails();
            try view.refresh();

            var out: std.Io.Writer.Allocating = .init(allocator);
            defer out.deinit();
            try view.renderAnsi(&out.writer);
            const grid = view.surface.grid();
            var found = false;
            var row: usize = 0;
            while (row < grid.rows) : (row += 1) {
                const text = try grid.rowText(allocator, row);
                defer allocator.free(text);
                if (std.mem.indexOf(u8, text, "DOCS-FOO") != null) {
                    found = true;
                    break;
                }
            }
            try std.testing.expect(found);
            const FindRow = struct {
                fn find(node: *ui.Node) ?*ui.Node {
                    if (node.isSelectableTextRow()) return node;
                    var child = node.firstChild();
                    while (child) |next| : (child = next.nextSibling()) if (find(next)) |value| return value;
                    return null;
                }
            };
            const selected_row = FindRow.find(controller.widget.details.widget.node.?) orelse return error.ExpectedDocumentationRow;
            const x = selected_row.boundingRect().x.snap();
            const y = selected_row.boundingRect().y.snap();
            var down: ui.MouseEvent = .{ .kind = .down, .button = .left, .x = x, .y = y };
            var up: ui.MouseEvent = .{ .kind = .up, .button = .left, .x = x + 4, .y = y };
            selected_row.ownerDocument().dispatchMouse(selected_row, &down);
            selected_row.ownerDocument().dispatchMouse(selected_row, &up);
            const Copy = struct {
                called: bool = false,
                fn write(context: *anyopaque, text: []const u8) !void {
                    const self: *@This() = @ptrCast(@alignCast(context));
                    try std.testing.expectEqualStrings("DOCS", text);
                    self.called = true;
                }
            };
            var copy = Copy{};
            selected_row.ownerDocument().selection_clipboard = .{ .context = &copy, .write = Copy.write };
            defer selected_row.ownerDocument().selection_clipboard = null;
            const key = selected_row.ownerDocument().dispatchKey(.{ .char = 'c' }, .{ .ctrl = true });
            try std.testing.expect(key.default_prevented);
            try std.testing.expect(copy.called);
        }

        test "SuggestController: snippet variables and mirrors" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            const editor = try editor_all.createFromText(allocator, io, "", "sample.zig", 40, 8);
            defer {
                editor.deinit();
                allocator.destroy(editor);
            }

            const items = [_]completion.CompletionItem{.{
                .label = "mirror",
                .insert_text = "file=${TM_FILENAME} ${1:name} ${1:name}",
                .insert_text_rules = @backingInt(completion.CompletionItemInsertTextRule.InsertAsSnippet),
            }};
            var provider = StaticProvider{ .items = &items };
            const providers = [_]completion.CompletionItemProvider{provider.interface()};
            var harness = makeHarness(editor);
            const controller = try makeController(allocator, editor, &harness, &providers);
            defer controller.deinit();

            _ = try controller.model.triggerExplicit(0);
            var enter = ui.KeyEvent{ .key = .enter };
            try std.testing.expect(try controller.handleKey(&enter, 0));
            try std.testing.expect(controller.hasSnippetSession());

            // Both mirrors are selected together.
            const selections = try editor.getModelSelections();
            defer allocator.free(selections);
            try std.testing.expectEqual(@as(usize, 2), selections.len);

            try editor.insertText("value");
            const text = try editor.model.getValue(.TextDefined, false);
            defer text.deinit();
            try std.testing.expectEqualStrings("file=sample.zig value value", text.items);
        }

        test "SuggestController: snippet choice opens options and accepts one" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            const editor = try editor_all.createFromText(allocator, io, "", "test.txt", 40, 8);
            defer {
                editor.deinit();
                allocator.destroy(editor);
            }

            const items = [_]completion.CompletionItem{.{
                .label = "choice",
                .insert_text = "${1|one,two|}$0",
                .insert_text_rules = @backingInt(completion.CompletionItemInsertTextRule.InsertAsSnippet),
            }};
            var provider = StaticProvider{ .items = &items };
            const providers = [_]completion.CompletionItemProvider{provider.interface()};
            var harness = makeHarness(editor);
            const controller = try makeController(allocator, editor, &harness, &providers);
            defer controller.deinit();

            _ = try controller.model.triggerExplicit(0);
            var enter = ui.KeyEvent{ .key = .enter };
            try std.testing.expect(try controller.handleKey(&enter, 0));
            try std.testing.expect(controller.choice_active);
            try std.testing.expect(controller.isOpen());
            try std.testing.expectEqual(@as(usize, 2), controller.model.completionModel().?.count());

            var down = ui.KeyEvent{ .key = .down };
            try std.testing.expect(try controller.handleKey(&down, 0));
            try std.testing.expectEqualStrings("two", controller.model.completionModel().?.selected().?.label);
            try std.testing.expect(try controller.handleKey(&enter, 0));

            const line = try editor.model.getLineContent(1);
            defer line.deinit();
            try std.testing.expectEqualStrings("two", line.items);
            try std.testing.expect(!controller.choice_active);
            try std.testing.expect(!controller.isOpen());
        }

        test "SuggestController: accepting a snippet inside a placeholder merges it" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            const editor = try editor_all.createFromText(allocator, io, "", "test.txt", 40, 8);
            defer {
                editor.deinit();
                allocator.destroy(editor);
            }

            const items = [_]completion.CompletionItem{.{
                .label = "nested",
                .insert_text = "${1:inner}$0",
                .insert_text_rules = @backingInt(completion.CompletionItemInsertTextRule.InsertAsSnippet),
            }};
            var provider = StaticProvider{ .items = &items };
            const providers = [_]completion.CompletionItemProvider{provider.interface()};
            var harness = makeHarness(editor);
            const controller = try makeController(allocator, editor, &harness, &providers);
            defer controller.deinit();

            _ = try controller.model.triggerExplicit(0);
            var enter = ui.KeyEvent{ .key = .enter };
            try std.testing.expect(try controller.handleKey(&enter, 0));
            try std.testing.expect(controller.hasSnippetSession());

            _ = try controller.model.triggerExplicit(0);
            try std.testing.expect(try controller.handleKey(&enter, 0));

            const line = try editor.model.getLineContent(1);
            defer line.deinit();
            try std.testing.expectEqualStrings("inner", line.items);
            try std.testing.expect(controller.hasSnippetSession());
        }

        test "SuggestController: snippet placeholder navigation helpers" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            const editor = try editor_all.createFromText(allocator, io, "", "test.txt", 40, 8);
            defer {
                editor.deinit();
                allocator.destroy(editor);
            }

            const items = [_]completion.CompletionItem{.{
                .label = "snippet",
                .insert_text = "${1:one}-${2:two}$0",
                .insert_text_rules = @backingInt(completion.CompletionItemInsertTextRule.InsertAsSnippet),
            }};
            var provider = StaticProvider{ .items = &items };
            const providers = [_]completion.CompletionItemProvider{provider.interface()};
            var harness = makeHarness(editor);
            const controller = try makeController(allocator, editor, &harness, &providers);
            defer controller.deinit();

            _ = try controller.model.triggerExplicit(0);
            var enter = ui.KeyEvent{ .key = .enter };
            try std.testing.expect(try controller.handleKey(&enter, 0));
            try std.testing.expect(controller.hasSnippetSession());
            var moves: usize = 0;
            while (try controller.nextSnippetPlaceholder()) : (moves += 1) {
                if (moves > 8) break;
            }
            try std.testing.expect(moves >= 2);
            try std.testing.expect(!controller.hasSnippetSession());
        }

        test "SuggestController: hide clears rows and the mounted list follows its document" {
            const allocator = std.testing.allocator;
            var window = try ui.Window.init(allocator, .{ .cols = 90, .rows = 14 });
            defer window.deinit();
            const doc = window.document();
            try @import("../../../../browser/editorCss.zig").register(doc);
            try @import("../../../editorContribCss.zig").register(doc);
            const pane = try doc.createElement(.div);
            doc.setRoot(pane);

            const editor = try editor_all.createFromText(allocator, std.testing.io, "", "test.js", 90, 14);
            defer {
                editor.deinit();
                allocator.destroy(editor);
            }
            var provider = StaticProvider{ .items = &.{
                .{ .label = "alpha", .insert_text = "alpha" },
                .{ .label = "beta", .insert_text = "beta" },
            } };
            const providers = [_]completion.CompletionItemProvider{provider.interface()};
            var harness = makeHarness(editor);
            const controller = try makeController(allocator, editor, &harness, &providers);
            defer controller.deinit();
            const view = try View.init(allocator, editor);
            defer view.deinit();
            const widget = controller.widgetInterface();
            try view.addContentWidget(widget);
            try controller.triggerSuggest(0);
            try view.refresh();
            const first_root = widget.focus_node(widget.context).?;
            try std.testing.expectEqual(@as(usize, 2), controller.widget.visibleRows());

            controller.cancel();
            try view.refresh();
            try std.testing.expectEqual(@as(usize, 0), controller.widget.visibleRows());
            try std.testing.expectEqual(@as(usize, 0), controller.widget.element.?.suggestions.count());
            try std.testing.expectEqual(@as(usize, 0), controller.widget.element.?.suggestions.view.domRowCount());
            try std.testing.expectEqual(first_root, widget.focus_node(widget.context).?);
            try controller.triggerSuggest(10);
            controller.selectSuggestion(1, false);
            try view.refresh();
            try std.testing.expectEqual(first_root, widget.focus_node(widget.context).?);

            // Moving from a standalone editor to the workbench retires the
            // old document without ending the active completion session.
            try view.mountInto(pane, 0, 0, 0);
            try std.testing.expect(widget.focus_node(widget.context) == null);
            try view.refresh();
            try window.paintFrame();
            try std.testing.expectEqual(doc, widget.focus_node(widget.context).?.ownerDocument());
            try std.testing.expectEqual(@as(?usize, 1), controller.widget.element.?.suggestions.selection());
            try std.testing.expectEqualStrings("beta", controller.model.selectedItem().?.label);
            const row = try window.grid().rowText(allocator, 2);
            defer allocator.free(row);
            try std.testing.expect(std.mem.indexOf(u8, row, "beta") != null);
            try view.removeContentWidget(widget.get_id(widget.context));
            try std.testing.expect(widget.focus_node(widget.context) == null);
            try window.paintFrame();
            const removed = try window.grid().rowText(allocator, 2);
            defer allocator.free(removed);
            try std.testing.expect(std.mem.indexOf(u8, removed, "beta") == null);
        }

        test "SuggestController: dot triggers only member providers and typing refocuses the best match" {
            const allocator = std.testing.allocator;
            const editor = try editor_all.createFromText(allocator, std.testing.io, "console.", "test.js", 90, 14);
            defer {
                editor.deinit();
                allocator.destroy(editor);
            }
            try editor.setCursorPosition(Position.init(1, 9));
            var members = StaticProvider{ .items = &.{
                .{ .label = "log", .insert_text = ".log", .range = Range.init(1, 8, 1, 9), .kind = .Method, .detail = "(method) Console.log(...data: any[]): void" },
                .{ .label = "timeLog", .insert_text = "timeLog", .kind = .Method },
                .{ .label = "clear", .insert_text = "clear", .kind = .Method },
            } };
            var unrelated = StaticProvider{ .items = &.{.{ .label = "log", .insert_text = "console.log()", .kind = .Snippet }} };
            var providers = [_]completion.CompletionItemProvider{ members.interface(), unrelated.interface() };
            providers[0].trigger_characters = &.{"."};
            var harness = makeHarness(editor);
            const controller = try makeController(allocator, editor, &harness, &providers);
            defer controller.deinit();
            try std.testing.expect(try controller.onTypedCharacter('.', 0));
            try std.testing.expectEqual(@as(usize, 3), controller.model.completionModel().?.count());
            _ = controller.model.select(2);
            try editor.typeCharacter("l");
            try editor.typeCharacter("o");
            try editor.typeCharacter("g");
            try std.testing.expectEqual(@as(usize, 2), controller.model.completionModel().?.count());
            try std.testing.expectEqualStrings("log", controller.model.selectedItem().?.label);
            try std.testing.expect(!controller.widget.show_status_bar);
            try std.testing.expect(!controller.widget.details_visible);
            const view = try View.init(allocator, editor);
            defer view.deinit();
            try view.addContentWidget(controller.widgetInterface());
            try view.refresh();
            var out: std.Io.Writer.Allocating = .init(allocator);
            defer out.deinit();
            try view.renderAnsi(&out.writer);
            const grid = view.surface.grid();
            const first = try grid.rowText(allocator, 1);
            defer allocator.free(first);
            const second = try grid.rowText(allocator, 2);
            defer allocator.free(second);
            try std.testing.expect(std.mem.indexOf(u8, first, "(method) Console.log") != null);
            try std.testing.expect(std.mem.indexOf(u8, second, "timeLog") != null);
            const widget = controller.widgetInterface();
            try std.testing.expectEqual(@as(usize, 2), widget.height(widget.context));
            const Class = @import("../../browser/media/suggest_css.zig").Class;
            const Find = struct {
                fn child(node: *ui.Node, class: Class) ?*ui.Node {
                    if (node.hasClass(class)) return node;
                    var it = node.firstChild();
                    while (it) |n| : (it = n.nextSibling()) if (child(n, class)) |match| return match;
                    return null;
                }
            };
            const focused = Find.child(controller.widget.element.?.root, .focused) orelse return error.MissingFocusedRow;
            const more = Find.child(focused, .read_more) orelse return error.MissingChevron;
            const rect = more.boundingRect();
            try std.testing.expectEqual(focused.boundingRect().x.snap() + focused.boundingRect().w.snap() - 1, rect.x.snap());
            try std.testing.expect(Find.child(focused, .details_label) != null);
            try std.testing.expect(Find.child(focused, .focus_highlight) != null);
            try std.testing.expect(std.mem.indexOf(u8, first, "›") == null);
            var hover: ui.MouseEvent = .{ .kind = .move, .button = .none, .x = focused.boundingRect().x.snap() + 1, .y = 1 };
            _ = try view.dispatchMouse(&hover);
            try view.renderAnsi(&out.writer);
            const hovered = try view.surface.grid().rowText(allocator, 1);
            defer allocator.free(hovered);
            try std.testing.expect(std.mem.indexOf(u8, hovered, "›") != null);
            var down: ui.MouseEvent = .{ .kind = .down, .button = .left, .x = rect.x.snap(), .y = rect.y.snap() };
            var up: ui.MouseEvent = .{ .kind = .up, .button = .left, .x = rect.x.snap(), .y = rect.y.snap() };
            _ = try view.dispatchMouse(&down);
            _ = try view.dispatchMouse(&up);
            try std.testing.expect(controller.widget.details.isVisible());
            var tab = ui.KeyEvent{ .key = .tab };
            _ = try controller.handleKey(&tab, 20);
            const line = try editor.model.getLineContent(1);
            defer line.deinit();
            try std.testing.expectEqualStrings("console.log", line.items);
        }

        test "SuggestDetailsWidget: multi-line markdown documentation renders fenced code blocks" {
            const allocator = std.testing.allocator;
            const editor = try editor_all.createFromText(allocator, std.testing.io, "log", "test.js", 80, 12);
            defer {
                editor.deinit();
                allocator.destroy(editor);
            }
            try editor.setCursorPosition(Position.init(1, 4));
            var provider = StaticProvider{ .items = &.{.{
                .label = "log",
                .insert_text = "console.log()",
                .detail = "Log to the console",
                .documentation = "Log to the console\n\n```js\nconsole.log();\n```",
                .documentation_is_markdown = true,
            }} };
            const providers = [_]completion.CompletionItemProvider{provider.interface()};
            var harness = makeHarness(editor);
            const controller = try makeController(allocator, editor, &harness, &providers);
            defer controller.deinit();
            const view = try View.init(allocator, editor);
            defer view.deinit();
            try view.addContentWidget(controller.widgetInterface());
            try view.addOverlayWidget(controller.widget.details.interface());
            try controller.triggerSuggest(0);
            try view.refresh();
            var out: std.Io.Writer.Allocating = .init(allocator);
            defer out.deinit();
            try view.renderAnsi(&out.writer);
            controller.widget.toggleDetails();
            try std.testing.expect(controller.widget.details.isVisible());
            try view.refresh();
            try view.renderAnsi(&out.writer);
            var found_code = false;
            for (0..12) |row| {
                const text = try view.surface.grid().rowText(allocator, row);
                defer allocator.free(text);
                if (std.mem.indexOf(u8, text, "console.log(") != null) {
                    found_code = true;
                    break;
                }
            }
            try std.testing.expect(found_code);
        }

        test "SuggestController: focus cancels the previous resolver and retains the list until dismissal" {
            const Disposable = @import("../../../../../base/common/lifecycle.zig").IDisposable;
            const Provider = struct {
                const Self = @This();
                const items = [_]completion.CompletionItem{
                    .{ .label = "alpha", .insert_text = "alpha" },
                    .{ .label = "beta", .insert_text = "beta" },
                };
                pending: ?completion.ResolveCompletionCallback = null,
                cancelled: usize = 0,
                released: usize = 0,

                fn provide(context: *anyopaque, _: std.mem.Allocator, _: ITextModel, _: Position, _: completion.CompletionContext, _: CancellationToken) !completion.CompletionList {
                    const self: *Self = @ptrCast(@alignCast(context));
                    return .{ .items = &items, .disposable = Disposable.from(Self, self, release) };
                }

                fn release(self: *Self) void {
                    self.released += 1;
                }

                fn resolve(context: *anyopaque, _: std.mem.Allocator, _: ITextModel, _: completion.CompletionItem, _: CancellationToken, callback: completion.ResolveCompletionCallback) !?Disposable {
                    const self: *Self = @ptrCast(@alignCast(context));
                    try std.testing.expect(self.pending == null);
                    self.pending = callback;
                    return Disposable.from(Self, self, cancel);
                }

                fn cancel(self: *Self) void {
                    self.pending = null;
                    self.cancelled += 1;
                }
            };
            const allocator = std.testing.allocator;
            const editor = try editor_all.createFromText(allocator, std.testing.io, "", "test.js", 80, 14);
            defer {
                editor.deinit();
                allocator.destroy(editor);
            }
            var provider = Provider{};
            const providers = [_]completion.CompletionItemProvider{.{
                .context = &provider,
                .provide_completion_items = Provider.provide,
                .request_resolve_completion_item = Provider.resolve,
            }};
            var registry = @import("../../../../common/languageFeatureRegistry.zig").LanguageFeatureRegistry(completion.CompletionItemProvider).init(allocator);
            defer registry.deinit();
            var harness = makeHarness(editor);
            const controller = try makeController(allocator, editor, &harness, &providers);
            defer controller.deinit();
            const first = try registry.register(.{ .language = "*" }, providers[0]);
            try controller.model.setRegistry(&registry);
            try controller.triggerSuggest(0);
            try std.testing.expect(provider.pending != null);
            controller.selectSuggestion(1, false);
            try std.testing.expectEqual(@as(usize, 1), provider.cancelled);
            try std.testing.expectEqual(@as(usize, 0), provider.released);
            const ready = provider.pending.?;
            provider.pending = null;
            var resolved = Provider.items[1];
            resolved.detail = "beta(): void";
            ready.complete(ready.context, resolved);
            try std.testing.expectEqualStrings("beta(): void", controller.model.selectedItem().?.detail.?);
            try std.testing.expect(provider.pending == null);
            controller.cancel();
            try std.testing.expectEqual(@as(usize, 1), provider.released);
            try std.testing.expectEqual(@as(usize, 1), provider.cancelled);

            // The extension host unregisters providers before releasing its RPC
            // proxy. The old list must be released before unregister returns.
            try controller.triggerSuggest(1);
            const second = try registry.register(.{ .language = "*" }, providers[0]);
            try std.testing.expect(controller.model.isOpen());
            try std.testing.expectEqual(2, provider.released);
            first.dispose();
            try std.testing.expect(controller.model.isOpen());
            try std.testing.expectEqual(4, provider.released);
            second.dispose();
            try std.testing.expect(!controller.model.isOpen());
            try std.testing.expectEqual(5, provider.released);
            try std.testing.expect(provider.pending == null);
        }

        test "SuggestController: provider receives the typed trigger character" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            const completion_mod = @import("../../../../common/languages/completion.zig");
            const editor = try editor_all.createFromText(allocator, io, "a", "test.txt", 40, 8);
            defer {
                editor.deinit();
                allocator.destroy(editor);
            }
            try editor.setCursorPosition(Position.init(1, 2));

            const Capture = struct {
                seen: ?u8 = null,
                fn provide(context: *anyopaque, _: std.mem.Allocator, _: ITextModel, _: Position, trigger: completion_mod.CompletionContext, _: @import("../../../../../base/common/cancellation.zig").CancellationToken) anyerror!completion_mod.CompletionList {
                    const self: *@This() = @ptrCast(@alignCast(context));
                    if (trigger.trigger_character) |text| {
                        if (text.len == 1) self.seen = text[0];
                    }
                    return .{};
                }
            };
            var capture = Capture{};
            const providers = [_]completion_mod.CompletionItemProvider{.{
                .context = &capture,
                .provide_completion_items = Capture.provide,
                .trigger_characters = &.{"("},
            }};
            var harness = Harness{ .editor = editor };
            const controller = try SuggestController.init(allocator, editor, &providers, .{
                .context = &harness,
                .text_height = Harness.textHeight,
                .visible_row_of = Harness.visibleRowOf,
                .request_frame = Harness.requestFrame,
                .focus_editor = Harness.focusEditor,
                .has_editor_focus = Harness.hasEditorFocus,
                .commands = .{ .context = @ptrCast(&harness), .execute = Harness.executeCommand },
            });
            defer controller.deinit();
            _ = try controller.onTypedCharacter('(', 0);
            try std.testing.expectEqual(@as(?u8, '('), capture.seen);
        }

        test "SuggestController: insert and alternate replace share an edit start after typing" {
            const allocator = std.testing.allocator;
            for ([_]bool{ false, true }) |alternate| {
                const editor = try editor_all.createFromText(allocator, std.testing.io, "aXYZ", "test.txt", 40, 8);
                defer {
                    editor.deinit();
                    allocator.destroy(editor);
                }
                try editor.setCursorPosition(Position.init(1, 2));
                var provider = StaticProvider{ .items = &.{.{
                    .label = "alpha",
                    .insert_text = "alpha",
                    .range = Range.init(1, 1, 1, 5),
                    .insert_range = Range.init(1, 1, 1, 2),
                }} };
                var harness = makeHarness(editor);
                const providers = [_]completion.CompletionItemProvider{provider.interface()};
                const controller = try makeController(allocator, editor, &harness, &providers);
                defer controller.deinit();
                try controller.triggerSuggest(0);
                try editor.typeCharacter("l");
                var enter = ui.KeyEvent{ .key = .enter, .mods = .{ .shift = alternate } };
                try std.testing.expect(try controller.handleKey(&enter, 20));
                const line = try editor.model.getLineContent(1);
                defer line.deinit();
                try std.testing.expectEqualStrings(if (alternate) "alpha" else "alphaXYZ", line.items);
            }
        }

        test "SuggestController: insert mode overwrites the typed prefix" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            const editor = try editor_all.createFromText(allocator, io, "alpha\na", "test.txt", 40, 8);
            defer {
                editor.deinit();
                allocator.destroy(editor);
            }
            try editor.setCursorPosition(Position.init(2, 2));
            var provider = WordBasedCompletionProvider.init();
            const providers = [_]@import("../../../../common/languages/completion.zig").CompletionItemProvider{provider.interface()};
            var harness = Harness{ .editor = editor };
            const Options = struct {
                fn insertMode(_: *anyopaque) bool {
                    return false;
                }
            };
            var options_context: u8 = 0;
            const controller = try SuggestController.init(allocator, editor, &providers, .{
                .context = &harness,
                .text_height = Harness.textHeight,
                .visible_row_of = Harness.visibleRowOf,
                .request_frame = Harness.requestFrame,
                .focus_editor = Harness.focusEditor,
                .has_editor_focus = Harness.hasEditorFocus,
                .suggest_insert_mode_replace = Options.insertMode,
            });
            defer controller.deinit();
            _ = &options_context;
            _ = try controller.onTypedCharacter('a', 0);
            _ = try controller.onTick(10);
            try std.testing.expect(controller.isOpen());
            var enter = ui.KeyEvent{ .key = .enter };
            try std.testing.expect(try controller.handleKey(&enter, 10));
            const line = try editor.model.getLineContent(2);
            defer line.deinit();
            try std.testing.expectEqualStrings("alpha", line.items);
        }
    };
}
