// Editor keyboard shortcuts, find bar, word highlight, hover rendering,
// smart-select, in-place replace, and mouse input tests wired through the
// workbench keybinding service and standalone terminal editor view.
const std = @import("std");
const ui = @import("ui");
const input = ui.input;
const editor_all = @import("../../../editor/editor.all.zig");
const ITextModel = @import("../../../editor/common/model.zig").ITextModel;
const Editor = @import("../../../editor/browser/widget/codeEditor/codeEditorWidgetTerminal.zig").Editor;
const editorInputDispatch = @import("../../../editor/browser/widget/codeEditor/codeEditorWidgetTerminalInput.zig");
const handleKeyEvent = @import("../../../editor/contrib/editorInputActions.zig").handleKeyEvent;
const View = @import("../../../editor/standalone/browser/terminalEditorView.zig").View;
const FindController = @import("../../../editor/contrib/find/browser/findController.zig").FindController;
const editorBrowser = @import("../../../editor/browser/editorBrowser.zig");
const Position = @import("../../../editor/common/core/position.zig").Position;
const Range = @import("../../../editor/common/core/range.zig").Range;
const Selection = @import("../../../editor/common/core/selection.zig").Selection;
const word_character_classifier = @import("../../../editor/common/core/wordCharacterClassifier.zig");
const time_compat = @import("../../../base/common/timeCompat.zig");
const languages = @import("../../../editor/common/languages.zig");
const hoverTypes = @import("../../../editor/contrib/hover/browser/hoverTypes.zig");
const ContentHoverController = @import("../../../editor/contrib/hover/browser/contentHoverController.zig").ContentHoverController;
const MarkdownHoverParticipant = @import("../../../editor/contrib/hover/browser/markdownHoverParticipant.zig").MarkdownHoverParticipant;
const WordHighlighterContribution = @import("../../../editor/contrib/wordHighlighter/browser/wordHighlighter.zig").WordHighlighterContribution;
const SuggestController = @import("../../../editor/contrib/suggest/browser/suggestController.zig").SuggestController;

fn handleMouseEvent(view: *View, hover: ?*ContentHoverController, suggest: ?*SuggestController, editor: *Editor, event: *input.MouseEvent) !void {
    _ = try @import("../../../editor/contrib/editorInputActions.zig").handleMouseEvent(view, hover, suggest, editor, event);
}

fn viewTextHeight(context: *anyopaque) usize {
    const view: *View = @ptrCast(@alignCast(context));
    return view.editor.textHeight();
}

fn viewVisibleRowOf(context: *anyopaque, position: Position) ?usize {
    const view: *View = @ptrCast(@alignCast(context));
    return view.visibleRowOf(position);
}

fn viewRequestFrame(_: *anyopaque) void {
    // The event loop refreshes and renders after every input batch and after
    // any hover timer fired, so no extra frame request is needed.
}

fn viewFocusEditor(context: *anyopaque) void {
    const view: *View = @ptrCast(@alignCast(context));
    view.focusEditor();
}

fn viewHasEditorFocus(context: *anyopaque) bool {
    const view: *View = @ptrCast(@alignCast(context));
    return view.hasEditorFocus();
}

fn viewSetWordDecorations(context: *anyopaque, decorations: []const editorBrowser.Decoration) void {
    const view: *View = @ptrCast(@alignCast(context));
    view.setWordHighlights(decorations) catch {};
}

fn viewSetHoverDecoration(context: *anyopaque, range: ?Range) void {
    const view: *View = @ptrCast(@alignCast(context));
    if (range) |value| {
        view.setHoverDecorations(&[_]editorBrowser.Decoration{
            .{ .range = value, .kind = .hover_highlight },
        }) catch {};
    } else {
        view.setHoverDecorations(&.{}) catch {};
    }
}

fn viewModelColumnAtViewLineStart(context: *anyopaque, position: Position) usize {
    const view: *View = @ptrCast(@alignCast(context));
    const view_position = view.editor.viewPositionOfModelPosition(position);
    const data = view.editor.viewLineData(view_position.lineNumber) catch return 1;
    return view.editor.modelColumnOfViewPosition(view_position.lineNumber, data.minColumn);
}

fn requestViewRender(context: ?*anyopaque) void {
    const view: *View = @ptrCast(@alignCast(context orelse return));
    view.invalidate();
}

fn setViewDecorations(context: ?*anyopaque, decorations: []const editorBrowser.Decoration) void {
    const view: *View = @ptrCast(@alignCast(context orelse return));
    view.setDecorations(decorations) catch {};
}

/// Editor tests that exercise the real editor-action rules through the
/// workbench-owned keybinding service. The service executes resolved commands
/// on the editor it was created for, mirroring the shared tab service.
const TestShortcutHost = struct {
    allocator: std.mem.Allocator,
    editor: *Editor,
    context: *@import("../../../platform/contextkey/common/contextkey.zig").ContextKeyService,
    service: *@import("../../services/keybinding/browser/keybindingService.zig").KeybindingService,

    fn create(allocator: std.mem.Allocator, editor: *Editor) !*TestShortcutHost {
        const Service = @import("../../services/keybinding/browser/keybindingService.zig").KeybindingService;
        const keybindings = @import("../../../platform/keybinding/common/keybindingsRegistry.zig");
        const contextkey = @import("../../../platform/contextkey/common/contextkey.zig");
        const self = try allocator.create(TestShortcutHost);
        errdefer allocator.destroy(self);
        self.* = .{ .allocator = allocator, .editor = editor, .context = undefined, .service = undefined };
        const context = try allocator.create(contextkey.ContextKeyService);
        errdefer allocator.destroy(context);
        context.* = contextkey.ContextKeyService.init(allocator);
        errdefer context.deinit();
        self.context = context;
        // The shared workbench context defines both keys while an editor owns
        // text focus; a standalone editor test host must provide them too.
        const text_focus = try context.createKey("textInputFocus", .{ .boolean = false });
        text_focus.set(.{ .boolean = true });
        const editor_focus = try context.createKey("editorTextFocus", .{ .boolean = false });
        editor_focus.set(.{ .boolean = true });
        var rules = keybindings.KeybindingsRegistry.init(allocator);
        defer rules.deinit();
        for (@import("../../../editor/editor.all.zig").shortcut_commands) |action| {
            for (action.keybindings) |rule| {
                var keybinding = rule;
                keybinding.id = action.id;
                _ = try rules.registerKeybindingRule(keybinding);
            }
        }
        for (@import("../../../editor/contrib/clipboard/browser/clipboard.zig").editor_keybindings) |rule| {
            _ = try rules.registerKeybindingRule(rule);
        }
        self.service = try Service.initWithOptions(allocator, .{
            .rules = &.{},
            .contributions = &rules,
            .context = context,
            .executor = .{ .context = self, .execute = executeCommand },
        });
        errdefer self.service.deinit();
        editor.attachKeybindingDispatch(.{ .context = self, .dispatch = dispatchKey, .lookup = lookupKey });
        return self;
    }

    fn destroy(self: *TestShortcutHost) void {
        self.editor.attachKeybindingDispatch(null);
        self.service.deinit();
        self.context.deinit();
        self.allocator.destroy(self.context);
        self.allocator.destroy(self);
    }

    fn executeCommand(context: *anyopaque, command_id: []const u8) !void {
        const self: *TestShortcutHost = @ptrCast(@alignCast(context));
        _ = try self.editor.executeShortcutCommand(command_id);
    }

    fn dispatchKey(context: *anyopaque, _: *anyopaque, event: input.KeyEvent) !bool {
        const self: *TestShortcutHost = @ptrCast(@alignCast(context));
        return self.service.dispatch(event);
    }

    fn lookupKey(context: *anyopaque, allocator: std.mem.Allocator, command_id: []const u8) !?@import("../../../base/common/keybindings.zig").ResolvedKeybinding {
        const self: *TestShortcutHost = @ptrCast(@alignCast(context));
        return self.service.service.lookupKeybinding(allocator, command_id, false);
    }
};

fn dispatch(editor: *Editor, event: input.KeyEvent) bool {
    return editorInputDispatch.dispatch(editor, event);
}

test "app: a decoded paste belongs to its receiving editor and undoes as one edit" {
    const a = std.testing.allocator;
    const first = try editor_all.createFromText(a, std.testing.io, "first", "first.txt", 40, 8);
    defer {
        first.deinit();
        a.destroy(first);
    }
    const second = try editor_all.createFromText(a, std.testing.io, "second", "second.txt", 40, 8);
    defer {
        second.deinit();
        a.destroy(second);
    }
    var keys = try input.decodeKeys(a, "\x1b[200~猫\nmore\x1b[201~");
    defer keys.deinit(a);
    try std.testing.expectEqual(@as(usize, 3), keys.items.len);
    _ = dispatch(first, keys.items[0]);
    _ = dispatch(second, keys.items[1]);
    _ = dispatch(second, keys.items[2]);
    _ = dispatch(first, .{ .key = .{ .char = 'x' } });
    const typed = try first.model.getLineContent(1);
    defer typed.deinit();
    try std.testing.expectEqualStrings("xfirst", typed.items);
    const pasted = try second.model.getLineContent(2);
    defer pasted.deinit();
    try std.testing.expectEqualStrings("moresecond", pasted.items);
    try second.undo();
    try std.testing.expectEqual(@as(usize, 1), second.model.getLineCount());
    const restored = try second.model.getLineContent(1);
    defer restored.deinit();
    try std.testing.expectEqualStrings("second", restored.items);
}

test "app: q inserts text" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var editor = try editor_all.createFromText(allocator, io, "hello", "test.txt", 40, 8);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    const q_event = input.KeyEvent{ .key = .{ .text = "q" } };
    try std.testing.expect(!dispatch(editor, q_event));
    const line = try editor.model.getLineContent(1);
    defer line.deinit();
    try std.testing.expectEqualStrings("qhello", line.items);
    try std.testing.expect(editor.isDirty());
}

test "app: move lines and line comment shortcuts" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var catalog = try @import("../../services/language/common/languageCatalog.zig").WorkbenchLanguageCatalog.create(allocator, io);
    defer catalog.deinit();
    var editor = try editor_all.createFromTextWithLanguageCatalog(allocator, io, "a\nb", "test.zig", 40, 8, catalog.interface());
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    var shortcuts = try TestShortcutHost.create(allocator, editor);
    defer shortcuts.destroy();

    const alt_down = input.KeyEvent{ .key = .down, .mods = .{ .alt = true } };
    try std.testing.expect(!dispatch(editor, alt_down));
    const first = try editor.model.getLineContent(1);
    defer first.deinit();
    try std.testing.expectEqualStrings("b", first.items);

    const ctrl_slash = input.KeyEvent{ .key = .{ .char = '/' }, .mods = .{ .ctrl = true } };
    try std.testing.expect(!dispatch(editor, ctrl_slash));
    const second = try editor.model.getLineContent(2);
    defer second.deinit();
    try std.testing.expectEqualStrings("// a", second.items);

    const ctrl_l = input.KeyEvent{ .key = .{ .char = 'l' }, .mods = .{ .ctrl = true } };
    try std.testing.expect(!dispatch(editor, ctrl_l));
    try std.testing.expectEqual(@as(usize, 2), editor.modelSelection().endLineNumber);
}

test "app: folding shortcuts fold and unfold the current region" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var editor = try editor_all.createFromText(
        allocator,
        io,
        "class A {\n  void f() {\n    x();\n  }\n}",
        "test.zig",
        40,
        10,
    );
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    var shortcuts = try TestShortcutHost.create(allocator, editor);
    defer shortcuts.destroy();

    const ctrl_k = input.KeyEvent{ .key = .{ .char = 'k' }, .mods = .{ .ctrl = true } };
    const ctrl_l = input.KeyEvent{ .key = .{ .char = 'l' }, .mods = .{ .ctrl = true } };
    try std.testing.expect(!dispatch(editor, ctrl_k));
    try std.testing.expect(!dispatch(editor, ctrl_l));
    try std.testing.expectEqual(@as(usize, 2), editor.viewLineCount());

    try std.testing.expect(!dispatch(editor, ctrl_k));
    try std.testing.expect(!dispatch(editor, ctrl_l));
    try std.testing.expectEqual(@as(usize, 5), editor.viewLineCount());
}

test "app: jump to bracket shortcut" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var editor = try editor_all.createFromText(allocator, io, "(a)", "test.zig", 40, 8);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    var shortcuts = try TestShortcutHost.create(allocator, editor);
    defer shortcuts.destroy();

    const ctrl_backslash = input.KeyEvent{ .key = .{ .char = '\\' }, .mods = .{ .ctrl = true } };
    try std.testing.expect(!dispatch(editor, ctrl_backslash));
    try std.testing.expectEqual(@as(usize, 3), editor.modelCursorPosition().column);
}

test "app: indent lines shortcut" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var editor = try editor_all.createFromText(allocator, io, "a", "test.txt", 40, 8);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    var shortcuts = try TestShortcutHost.create(allocator, editor);
    defer shortcuts.destroy();

    const ctrl_bracket = input.KeyEvent{ .key = .{ .char = ']' }, .mods = .{ .ctrl = true } };
    try std.testing.expect(!dispatch(editor, ctrl_bracket));
    const line = try editor.model.getLineContent(1);
    defer line.deinit();
    try std.testing.expectEqualStrings("    a", line.items);
}

test "app: typing an open bracket auto-closes it" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var catalog = try @import("../../services/language/common/languageCatalog.zig").WorkbenchLanguageCatalog.create(allocator, io);
    defer catalog.deinit();
    var editor = try editor_all.createFromTextWithLanguageCatalog(allocator, io, "", "test.zig", 40, 8, catalog.interface());
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    const open_paren = input.KeyEvent{ .key = .{ .text = "(" } };
    try std.testing.expect(!dispatch(editor, open_paren));

    const value = try editor.model.getValue(.TextDefined, false);
    defer value.deinit();
    try std.testing.expectEqualStrings("()", value.items);
    try std.testing.expectEqual(@as(usize, 2), editor.modelCursorPosition().column);
}

// Regression: the decoder used to drop 0x06, so Ctrl-F never reached the app.
test "app: Ctrl-F opens the find bar through the byte decoder" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(
        allocator,
        io,
        "alpha beta\nalpha gamma",
        "test.txt",
        100,
        8,
    );
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    var shortcuts = try TestShortcutHost.create(allocator, editor);
    defer shortcuts.destroy();

    const view = try View.init(allocator, editor);
    defer view.deinit();

    const find = try FindController.init(allocator, editor, .{
        .context = view,
        .set = setViewDecorations,
    });
    defer find.deinit();
    find.widget().layout_context = view;
    find.widget().on_layout = requestViewRender;
    // Keep the search string empty regardless of the seeding default; this
    // test covers the Ctrl-F byte decoder and the widget's open/close state.
    find.setSeedSearchStringFromSelection(.never);
    editor.setFindController(find, FindController.startFromContext);
    try view.addOverlayWidget(find.widget().interface());
    defer view.removeOverlayWidget("editor.widget.findWidget") catch {};

    const hover = try ContentHoverController.init(allocator, editor.model, &.{}, .{}, .{
        .context = view,
        .text_height = viewTextHeight,
        .visible_row_of = viewVisibleRowOf,
        .request_frame = viewRequestFrame,
        .focus_editor = viewFocusEditor,
        .set_hover_decoration = viewSetHoverDecoration,
    });
    defer hover.deinit();
    try hover.attachEditorEvents(editor);

    var word_sink = View.ModelDecorationSink{ .model = editor.model, .owner = 3 };
    const word_highlighter = try WordHighlighterContribution.init(allocator, editor, .{
        .context = view,
        .decoration_context = word_sink.context(),
        .has_text_focus = viewHasEditorFocus,
        .set_decorations = View.ModelDecorationSink.set,
        .request_frame = viewRequestFrame,
    }, .{});
    defer word_highlighter.deinit();

    var open_events = try ui.input.decodeKeys(allocator, "\x06");
    defer open_events.deinit(allocator);
    for (open_events.items) |*event| {
        try std.testing.expect(!try handleKeyEvent(view.interface(), hover, word_highlighter, null, editor, event, 0, null));
    }

    try std.testing.expect(find.isOpen());
    try std.testing.expectEqualStrings("", find.state.search_string);

    try view.refresh();
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    const open_row = try view.surface.grid().rowText(allocator, 0);
    defer allocator.free(open_row);
    try std.testing.expect(std.mem.indexOf(u8, open_row, "Find") != null);
    try std.testing.expect(view.surface.document().focusedElement() != null);

    // Escape is handled by the widget, not inserted into the document.
    var close_events = try ui.input.decodeKeys(allocator, "\x1b");
    defer close_events.deinit(allocator);
    for (close_events.items) |*event| {
        try std.testing.expect(!try handleKeyEvent(view.interface(), hover, word_highlighter, null, editor, event, 0, null));
    }
    try std.testing.expect(!find.isOpen());

    try view.refresh();
    try view.renderAnsi(&out.writer);
    const closed_row = try view.surface.grid().rowText(allocator, 0);
    defer allocator.free(closed_row);
    try std.testing.expect(std.mem.indexOf(u8, closed_row, "Find") == null);
}

test "app: the word under the caret highlights its occurrences" {
    const allocator = std.testing.allocator;
    defer word_character_classifier.freeWordClassifierCache();
    const io = std.testing.io;
    const editor = try editor_all.createFromText(allocator, io, "word word word other", "test.txt", 60, 5);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    const view = try View.init(allocator, editor);
    defer view.deinit();

    var word_sink = View.ModelDecorationSink{ .model = editor.model, .owner = 3 };
    const word_highlighter = try WordHighlighterContribution.init(allocator, editor, .{
        .context = view,
        .decoration_context = word_sink.context(),
        .has_text_focus = viewHasEditorFocus,
        .set_decorations = View.ModelDecorationSink.set,
        .request_frame = viewRequestFrame,
    }, .{});
    var queue = @import("../../../base/common/windowDispatch.zig").Queue{ .io = io };
    defer word_highlighter.deinit();
    word_highlighter.attachWindow(&queue);

    try std.testing.expect(queue.dispatch(word_highlighter.word_highlighter.?.pending_deadline_ms.?));

    try view.refresh();
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    const gutter = editor.gutterWidth();
    const grid = view.surface.grid();
    for ([_]usize{ 0, 5, 10 }) |offset| {
        const background = ui.cell.unpackColor(grid.bg[grid.index(gutter + offset, 0)]);
        try std.testing.expectEqual(@as(u8, 71), background.r);
        try std.testing.expectEqual(@as(u8, 71), background.g);
        try std.testing.expectEqual(@as(u8, 71), background.b);
    }
    // `other` is not an occurrence of `word`.
    const other = ui.cell.unpackColor(grid.bg[grid.index(gutter + 16, 0)]);
    try std.testing.expectEqual(@as(u8, 32), other.r);

    // Move to `other`: the old highlights are replaced.
    try editor.setCursorPosition(Position.init(1, 17));
    try std.testing.expect(queue.dispatch(word_highlighter.word_highlighter.?.pending_deadline_ms.?));
    try view.refresh();
    try view.renderAnsi(&out.writer);

    const moved = ui.cell.unpackColor(view.surface.grid().bg[view.surface.grid().index(gutter + 0, 0)]);
    try std.testing.expectEqual(@as(u8, 32), moved.r);
}

test "app: hover coordinate host uses the wrapped segment start" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(allocator, io, "aaaa bbbb cccc dddd", "test.zig", 20, 6);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    const view = try View.init(allocator, editor);
    defer view.deinit();

    try std.testing.expectEqual(@as(usize, 1), viewModelColumnAtViewLineStart(view, Position.init(1, 3)));
    // The final word wraps to the second view line. The gutter width decides
    // where the break lands, so derive the expected column from the view line
    // data instead of hard-coding a text-area width.
    const wrapped = editor.viewPositionOfModelPosition(Position.init(1, 18));
    try std.testing.expect(wrapped.lineNumber > 1);
    const wrapped_data = try editor.viewLineData(wrapped.lineNumber);
    const expected_column = editor.modelColumnOfViewPosition(wrapped.lineNumber, wrapped_data.minColumn);
    try std.testing.expectEqual(expected_column, viewModelColumnAtViewLineStart(view, Position.init(1, 18)));
}

const TestHoverProvider = struct {
    fn provide(_: *anyopaque, _: @import("../../../editor/common/model.zig").ITextModel, _: Position, _: @import("../../../base/common/cancellation.zig").CancellationToken, _: ?*const languages.HoverContext) !?languages.Hover {
        return .{ .range = Range.init(1, 7, 1, 12), .contents = &.{.{ .value = "**value**" }} };
    }
};

test "app: hovering a word shows the rendered markdown hover" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(allocator, io, "const value = 42;\nmore\nmore\nmore\nmore\nmore\nmore\nmore\nmore\nmore\nmore\nmore\nmore\nmore\nmore\nmore\nmore\nmore\nmore\nmore\nmore", "test.zig", 60, 8);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    const view = try View.init(allocator, editor);
    defer view.deinit();

    var context: u8 = 0;
    const providers = [_]languages.HoverProvider{.{ .context = &context, .provide_hover = TestHoverProvider.provide }};
    var participant = MarkdownHoverParticipant.init(allocator, editor.model, &providers);
    defer participant.deinit();
    const participants = [_]hoverTypes.IEditorHoverParticipant{participant.interface()};

    const hover = try ContentHoverController.init(allocator, editor.model, &participants, .{}, .{
        .context = view,
        .text_height = viewTextHeight,
        .visible_row_of = viewVisibleRowOf,
        .request_frame = viewRequestFrame,
        .focus_editor = viewFocusEditor,
        .set_hover_decoration = viewSetHoverDecoration,
        .coordinates = .{
            .context = view,
            .model_column_at_view_line_start = viewModelColumnAtViewLineStart,
        },
    });
    defer hover.deinit();
    try hover.attachEditorEvents(editor);
    const hover_widget = hover.widget().contentWidget();
    try view.addContentWidget(hover_widget);
    // Manual test registrations have the same lifetime contract as
    // MountedHover: detach the node before freeing its widget owner.
    defer view.removeContentWidget(hover_widget.get_id(hover_widget.context)) catch {};
    // Establish the viewport before generating browser-equivalent hover input.
    try view.refresh();
    try view.paint();

    const target = editorBrowser.MouseTarget{
        .type = .content_text,
        .position = Position.init(1, 7),
        .range = Range.init(1, 7, 1, 7),
        .mouse_column = 10,
    };
    const event = hoverTypes.EditorMouseEvent{ .target = target, .x = 9, .y = 0 };
    hover.onMouseMove(event);
    try std.testing.expect(!hover.isVisible());

    const now = time_compat.milliTimestamp(std.testing.io);
    _ = hover.onTick(now + 1000); // async half of the hover delay
    _ = hover.onTick(now + 2000); // sync half
    try std.testing.expect(hover.isVisible());

    try view.refresh();
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    const box = view.terminal_view_host.viewRef().contentWidgets().entries.items[0];
    const grid = view.surface.grid();
    try std.testing.expectEqual(@as(u32, '╭'), grid.cluster[grid.index(box.left, box.top)]);
    try std.testing.expectEqual(@as(u32, '╯'), grid.cluster[grid.index(box.left + box.width - 1, box.top + box.height - 1)]);

    var found_word = false;
    for (0..5) |row| {
        const text = try view.surface.grid().rowText(allocator, row);
        defer allocator.free(text);
        if (std.mem.indexOf(u8, text, "value") != null) found_word = true;
    }
    try std.testing.expect(found_word);

    // The word range is highlighted below the hover (the dark-theme
    // `hoverHighlight` composited over the editor background).
    const highlighted = ui.cell.unpackColor(grid.bg[grid.index(editor.gutterWidth() + 6, 0)]);
    try std.testing.expectEqual(@as(u8, 32), highlighted.r);
    try std.testing.expectEqual(@as(u8, 42), highlighted.g);
    try std.testing.expectEqual(@as(u8, 52), highlighted.b);

    // Leaving the text hides the hover and clears the highlight.
    var leave = event;
    leave.target.type = .gutter_line_numbers;
    hover.onEditorMouseLeave(leave);
    try std.testing.expect(!hover.isVisible());
    try view.refresh();
    try view.renderAnsi(&out.writer);
    const cleared = ui.cell.unpackColor(view.surface.grid().bg[view.surface.grid().index(editor.gutterWidth() + 6, 0)]);
    // Back to the current-line background, not the hover highlight.
    try std.testing.expectEqual(@as(u8, 32), cleared.r);
    try std.testing.expectEqual(@as(u8, 32), cleared.g);
    try std.testing.expectEqual(@as(u8, 36), cleared.b);

    // Show it again, click inside the box and close it with Escape. The click
    // focuses the hover, Escape gives the keyboard back to the editor.
    hover.onMouseMove(event);
    _ = hover.onTick(time_compat.milliTimestamp(std.testing.io) + 3000);
    _ = hover.onTick(time_compat.milliTimestamp(std.testing.io) + 4000);
    try std.testing.expect(hover.isVisible());
    try view.refresh();
    try view.renderAnsi(&out.writer);

    const entry = view.terminal_view_host.viewRef().contentWidgets().entries.items[0];
    var down = ui.MouseEvent{
        .kind = .down,
        .x = entry.left + 2,
        .y = entry.top + 1,
        .button = .left,
    };
    _ = try view.dispatchMouse(&down);
    var release = down;
    release.kind = .up;
    _ = try view.dispatchMouse(&release);
    try std.testing.expect(view.surface.document().focusedElement() != null);
    try std.testing.expect(hover.isFocused());

    var escape = ui.KeyEvent{ .key = .escape };
    try std.testing.expect(view.dispatchKey(&escape));
    try std.testing.expect(!hover.isVisible());
    try std.testing.expectEqual(view.root_node.?, view.surface.document().focusedElement().?);

    // Programmatic scroll delivers the same editor event without a native
    // mouse-wheel sample, and the hover disappears before another frame.
    hover.onMouseMove(event);
    _ = hover.onTick(time_compat.milliTimestamp(std.testing.io) + 3000);
    _ = hover.onTick(time_compat.milliTimestamp(std.testing.io) + 4000);
    try std.testing.expect(hover.isVisible());
    _ = editor.setTopViewLine(3);
    try std.testing.expect(!hover.isVisible());
}

test "app: hover renders a GFM table and task list" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    // The fenced code block is highlighted by the workbench-owned tokenizer;
    // register it explicitly so the test is independent of suite order.
    @import("../../services/textMate/browser/textMateTokenizationFeature.zig").ensureTokenizer(io, "zig");
    const editor = try editor_all.createFromText(allocator, io, "value here", "test.zig", 72, 80);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    const view = try View.init(allocator, editor);
    defer view.deinit();

    const CancellationToken = @import("../../../base/common/cancellation.zig").CancellationToken;
    const Provider = struct {
        contents: [1]languages.IMarkdownString = .{.{ .value =
        \\| name | value |
        \\|---|---|
        \\| alpha | 1 |
        \\
        \\- [x] done
        \\
        \\> A quote that wraps in the hover box should keep its left border on both rows.
        \\
        \\```zig
        \\const answer = 42;
        \\```
        }},
        range: Range = .{ .startLineNumber = 1, .startColumn = 1, .endLineNumber = 1, .endColumn = 6 },

        fn provide(
            context: *anyopaque,
            _: ITextModel,
            _: Position,
            _: CancellationToken,
            _: ?*const languages.HoverContext,
        ) anyerror!?languages.Hover {
            const self: *@This() = @ptrCast(@alignCast(context));
            return .{ .contents = &self.contents, .range = self.range };
        }
    };
    var provider = Provider{};
    const providers = [_]languages.HoverProvider{.{
        .context = &provider,
        .provide_hover = Provider.provide,
    }};

    var participant = MarkdownHoverParticipant.init(allocator, editor.model, &providers);
    defer participant.deinit();
    const participants = [_]hoverTypes.IEditorHoverParticipant{participant.interface()};

    const hover = try ContentHoverController.init(allocator, editor.model, &participants, .{}, .{
        .context = view,
        .text_height = viewTextHeight,
        .visible_row_of = viewVisibleRowOf,
        .request_frame = viewRequestFrame,
        .focus_editor = viewFocusEditor,
        .set_hover_decoration = viewSetHoverDecoration,
        .coordinates = .{
            .context = view,
            .model_column_at_view_line_start = viewModelColumnAtViewLineStart,
        },
    });
    defer hover.deinit();
    try hover.attachEditorEvents(editor);
    const hover_widget = hover.widget().contentWidget();
    try view.addContentWidget(hover_widget);
    // Manual test registrations have the same lifetime contract as
    // MountedHover: detach the node before freeing its widget owner.
    defer view.removeContentWidget(hover_widget.get_id(hover_widget.context)) catch {};
    // Establish the viewport before generating browser-equivalent hover input.
    try view.refresh();
    try view.paint();

    const target = editorBrowser.MouseTarget{
        .type = .content_text,
        .position = Position.init(1, 3),
        .range = Range.init(1, 1, 1, 6),
        .mouse_column = 3,
    };
    hover.onMouseMove(.{ .target = target, .x = 2, .y = 0 });
    const now = time_compat.milliTimestamp(std.testing.io);
    _ = hover.onTick(now + 1000);
    _ = hover.onTick(now + 2000);
    try std.testing.expect(hover.isVisible());

    try view.refresh();
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    const box = view.terminal_view_host.viewRef().contentWidgets().entries.items[0];
    const grid = view.surface.grid();
    try std.testing.expectEqual(@as(u32, '╭'), grid.cluster[grid.index(box.left, box.top)]);
    try std.testing.expectEqual(@as(u32, '╯'), grid.cluster[grid.index(box.left + box.width - 1, box.top + box.height - 1)]);

    var found_table = false;
    var found_cell = false;
    var found_task = false;
    var found_quote_continuation = false;
    const keyword_color = ui.cell.packColor(.{ .r = 197, .g = 134, .b = 192 });
    var found_keyword = false;
    for (grid.fg) |foreground| {
        if (foreground == keyword_color) found_keyword = true;
    }
    for (0..grid.rows) |row| {
        const text = try grid.rowText(allocator, row);
        defer allocator.free(text);
        if (std.mem.indexOf(u8, text, "┌") != null) found_table = true;
        if (std.mem.indexOf(u8, text, "alpha") != null) found_cell = true;
        if (std.mem.indexOf(u8, text, "☑ done") != null) {
            const col = std.mem.indexOfScalar(u32, grid.cluster[row * grid.cols ..][0..grid.cols], '☑').?;
            const checkbox = (try view.surface.elementFromPoint(col, row)) orelse return error.MissingCheckbox;
            try std.testing.expect(checkbox.isCheckbox() and checkbox.isChecked() and checkbox.isDisabled());
            found_task = true;
        }
        if (std.mem.indexOf(u8, text, "both rows") != null and
            std.mem.indexOf(u8, text, "││") != null)
        {
            found_quote_continuation = true;
        }
    }
    try std.testing.expect(found_table);
    try std.testing.expect(found_cell);
    try std.testing.expect(found_task);
    try std.testing.expect(found_quote_continuation);
    try std.testing.expect(found_keyword);

    hover.hideContentHover();
    try view.refresh();
}

test "app: long hover content scrolls without moving the editor" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(
        allocator,
        io,
        "value\nvalue\nvalue\nvalue\nvalue\nvalue\nvalue\nvalue\nvalue\nvalue",
        "test.zig",
        40,
        10,
    );
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    const view = try View.init(allocator, editor);
    defer view.deinit();

    const LongProvider = struct {
        contents: [1]languages.IMarkdownString = undefined,

        fn provide(context: *anyopaque, _: ITextModel, _: Position, _: @import("../../../base/common/cancellation.zig").CancellationToken, _: ?*const languages.HoverContext) anyerror!?languages.Hover {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.contents[0] = .{ .value = "one\n\ntwo\n\nthree\n\nfour\n\nfive\n\nsix\n\nseven\n\neight\n\nnine\n\nten" };
            return .{ .contents = &self.contents, .range = Range.init(1, 1, 1, 5) };
        }
    };
    var long_provider = LongProvider{};
    const providers = [_]languages.HoverProvider{.{
        .context = &long_provider,
        .provide_hover = LongProvider.provide,
    }};

    var participant = MarkdownHoverParticipant.init(allocator, editor.model, &providers);
    defer participant.deinit();
    const participants = [_]hoverTypes.IEditorHoverParticipant{participant.interface()};
    const hover = try ContentHoverController.init(allocator, editor.model, &participants, .{}, .{
        .context = view,
        .text_height = viewTextHeight,
        .visible_row_of = viewVisibleRowOf,
        .request_frame = viewRequestFrame,
        .focus_editor = viewFocusEditor,
        .set_hover_decoration = viewSetHoverDecoration,
    });
    defer hover.deinit();
    try hover.attachEditorEvents(editor);
    const hover_widget = hover.widget().contentWidget();
    try view.addContentWidget(hover_widget);
    // Manual test registrations have the same lifetime contract as
    // MountedHover: detach the node before freeing its widget owner.
    defer view.removeContentWidget(hover_widget.get_id(hover_widget.context)) catch {};
    // Establish the viewport before generating browser-equivalent hover input.
    try view.refresh();
    try view.paint();

    const target = editorBrowser.MouseTarget{
        .type = .content_text,
        .position = Position.init(1, 1),
        .range = Range.init(1, 1, 1, 1),
        .mouse_column = 1,
    };
    hover.onMouseMove(.{ .target = target, .x = 3, .y = 0 });
    _ = hover.onTick(time_compat.milliTimestamp(std.testing.io) + 1000);
    _ = hover.onTick(time_compat.milliTimestamp(std.testing.io) + 2000);
    try std.testing.expect(hover.isVisible());

    try view.refresh();
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    const widget = hover.widget().widget;
    try std.testing.expect(widget.content_rows > widget.visible_rows);
    try std.testing.expect(widget.show_scrollbar);

    const top_before = editor.topViewLine();
    const entry = view.terminal_view_host.viewRef().contentWidgets().entries.items[0];
    var wheel = ui.MouseEvent{
        .kind = .wheel,
        .x = entry.left + 3,
        .y = entry.top + 2,
        .delta_y = 1,
    };
    _ = try view.dispatchMouse(&wheel);
    try std.testing.expect(wheel.default_prevented);
    try std.testing.expect(widget.scroll_top > 0);
    try std.testing.expectEqual(top_before, editor.topViewLine());
}

test "app: decoded clicks, drags and wheel reach the editor" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const text =
        "line0\nline1\nline2\nline3\nline4\nline5\nline6\nline7\nline8\nline9";
    const editor = try editor_all.createFromText(allocator, io, text, "test.txt", 40, 6);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    const view = try View.init(allocator, editor);
    defer view.deinit();
    const find = try FindController.init(allocator, editor, .{
        .context = view,
        .set = setViewDecorations,
    });
    defer find.deinit();
    try view.addOverlayWidget(find.widget().interface());
    defer view.removeOverlayWidget("editor.widget.findWidget") catch {};

    const hover = try ContentHoverController.init(allocator, editor.model, &.{}, .{}, .{
        .context = view,
        .text_height = viewTextHeight,
        .visible_row_of = viewVisibleRowOf,
        .request_frame = viewRequestFrame,
        .focus_editor = viewFocusEditor,
        .set_hover_decoration = viewSetHoverDecoration,
    });
    defer hover.deinit();
    try hover.attachEditorEvents(editor);

    const gutter = editor.gutterWidth();
    var press_buf: [40]u8 = undefined;
    var release_buf: [40]u8 = undefined;
    const press = try std.fmt.bufPrint(&press_buf, "\x1b[<0;{d};2M", .{gutter + 2});
    const release = try std.fmt.bufPrint(&release_buf, "\x1b[<0;{d};2m", .{gutter + 2});

    var buffer: [128]u8 = undefined;
    const events = try std.fmt.bufPrint(&buffer, "{s}{s}", .{ press, release });
    var items = try ui.input.decode(allocator, events);
    defer items.deinit(allocator);
    for (items.items) |*item| {
        switch (item.*) {
            .key, .focus => return error.TestUnexpectedResult,
            .mouse => |*mouse| try handleMouseEvent(view, hover, null, editor, mouse),
        }
    }

    try std.testing.expectEqual(@as(usize, 2), editor.modelCursorPosition().lineNumber);
    try std.testing.expectEqual(@as(usize, 2), editor.modelCursorPosition().column);

    // Drag from the start of line 3 five cells to the right.
    var drag_buf: [64]u8 = undefined;
    const drag = try std.fmt.bufPrint(
        &drag_buf,
        "\x1b[<0;{d};3M\x1b[<32;{d};3M\x1b[<0;{d};3m",
        .{ gutter + 1, gutter + 6, gutter + 6 },
    );
    var drag_items = try ui.input.decode(allocator, drag);
    defer drag_items.deinit(allocator);
    for (drag_items.items) |*item| {
        switch (item.*) {
            .key, .focus => return error.TestUnexpectedResult,
            .mouse => |*mouse| try handleMouseEvent(view, hover, null, editor, mouse),
        }
    }
    const selection = editor.modelSelection();
    try std.testing.expectEqual(@as(usize, 3), selection.selectionStartLineNumber);
    try std.testing.expectEqual(@as(usize, 1), selection.selectionStartColumn);
    try std.testing.expectEqual(@as(usize, 6), selection.positionColumn);

    var wheel_items = try ui.input.decode(allocator, "\x1b[<65;1;1M");
    defer wheel_items.deinit(allocator);
    for (wheel_items.items) |*item| {
        switch (item.*) {
            .key, .focus => return error.TestUnexpectedResult,
            .mouse => |*mouse| try handleMouseEvent(view, hover, null, editor, mouse),
        }
    }
    try std.testing.expectEqual(@as(usize, 4), editor.topViewLine());
    try std.testing.expectEqual(@as(usize, 3), editor.modelCursorPosition().lineNumber);

    const value = try editor.model.getValue(.TextDefined, false);
    defer value.deinit();
    try std.testing.expectEqualStrings(text, value.items);
}

test "app: smart select shortcuts expand and shrink the selection" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var editor = try editor_all.createFromText(allocator, io, "fooBar", "test.txt", 40, 8);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    try editor.setSelections(&[_]Selection{Selection.init(1, 2, 1, 2)});

    const expand = input.KeyEvent{
        .key = .right,
        .mods = .{ .shift = true, .alt = true },
    };
    try std.testing.expect(!dispatch(editor, expand));
    try std.testing.expectEqualDeep(Selection.init(1, 1, 1, 4), editor.modelSelection());

    const shrink = input.KeyEvent{
        .key = .left,
        .mods = .{ .shift = true, .alt = true },
    };
    try std.testing.expect(!dispatch(editor, shrink));
    try std.testing.expectEqualDeep(Selection.init(1, 2, 1, 2), editor.modelSelection());
}

test "app: in-place replace shortcut cycles the value" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var editor = try editor_all.createFromText(allocator, io, "true", "test.zig", 40, 8);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    var shortcuts = try TestShortcutHost.create(allocator, editor);
    defer shortcuts.destroy();

    const next = input.KeyEvent{
        .key = .{ .char = '.' },
        .mods = .{ .alt = true },
    };
    try std.testing.expect(!dispatch(editor, next));
    const value = try editor.model.getValue(.TextDefined, false);
    defer value.deinit();
    try std.testing.expectEqualStrings("false", value.items);
}

test "app: navigation keys resolve through the keybinding registry" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var editor = try editor_all.createFromText(allocator, io, "abc", "test.zig", 40, 8);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    try editor.setSelections(&[_]Selection{Selection.init(1, 3, 1, 3)});

    var shortcuts = try TestShortcutHost.create(allocator, editor);
    defer shortcuts.destroy();

    const left = input.KeyEvent{ .key = .left };

    try std.testing.expect(try editor.dispatchShortcut(left));
    try std.testing.expectEqualDeep(Selection.init(1, 2, 1, 2), editor.modelSelection());

    const shift_left = input.KeyEvent{ .key = .left, .mods = .{ .shift = true } };
    try std.testing.expect(try editor.dispatchShortcut(shift_left));
    try std.testing.expectEqualDeep(Selection.init(1, 2, 1, 1), editor.modelSelection());

    // Smart selection is registered now and resolves through the host.
    const alt_shift_left = input.KeyEvent{ .key = .left, .mods = .{ .alt = true, .shift = true } };
    try std.testing.expect(try editor.dispatchShortcut(alt_shift_left));

    // Unregistered combinations keep falling back to the legacy dispatch.
    const ctrl_alt_left = input.KeyEvent{ .key = .left, .mods = .{ .ctrl = true, .alt = true } };
    try std.testing.expect(!(try editor.dispatchShortcut(ctrl_alt_left)));
}

test "app: editing keys resolve through the keybinding registry" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var editor = try editor_all.createFromText(allocator, io, "abc", "test.zig", 40, 8);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    try editor.setSelections(&[_]Selection{Selection.init(1, 3, 1, 3)});
    var shortcuts = try TestShortcutHost.create(allocator, editor);
    defer shortcuts.destroy();

    try std.testing.expect(try editor.dispatchShortcut(.{ .key = .enter }));

    try std.testing.expectEqual(@as(usize, 2), editor.model.getLineCount());

    try std.testing.expect(try editor.dispatchShortcut(.{ .key = .backspace }));
    try std.testing.expectEqual(@as(usize, 1), editor.model.getLineCount());

    try std.testing.expect(try editor.dispatchShortcut(.{ .key = .tab }));
    const line = try editor.model.getLineContent(1);
    defer line.deinit();
    // The default language configuration inserts spaces up to the tab stop;
    // the caret sits after "ab" once the newline is removed.
    try std.testing.expectEqualStrings("ab  c", line.items);
}

test "app: decoded mouse reports carry UI click counts" {
    const allocator = std.testing.allocator;
    var items = try ui.input.decode(
        allocator,
        "\x1b[<0;3;2M\x1b[<0;3;2m\x1b[<0;3;2M\x1b[<0;3;2m",
    );
    defer items.deinit(allocator);

    var tracker = ui.ClickTracker{};
    var details: [4]usize = undefined;
    var count: usize = 0;
    for (items.items) |*item| switch (item.*) {
        .key, .focus => return error.TestUnexpectedResult,
        .mouse => |*mouse| {
            tracker.stamp(1000, mouse);
            if (count == details.len) return error.TestUnexpectedResult;
            details[count] = mouse.detail;
            count += 1;
        },
    };
    try std.testing.expectEqual(@as(usize, 4), count);
    try std.testing.expectEqual(@as(usize, 1), details[0]);
    try std.testing.expectEqual(@as(usize, 1), details[1]);
    try std.testing.expectEqual(@as(usize, 2), details[2]);
    try std.testing.expectEqual(@as(usize, 2), details[3]);
}
