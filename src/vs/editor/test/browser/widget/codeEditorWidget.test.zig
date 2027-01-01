// Lifecycle regressions for the CodeEditorWidget.setModel port from
// `src/vs/editor/browser/widget/codeEditor/codeEditorWidget.ts`, alongside
// upstream `src/vs/editor/test/browser/widget/codeEditorWidget.test.ts`.
const editor_all = @import("../../../editor.all.zig");
const std = @import("std");
const common = @import("../../../common/editorCommon.zig");
const terminal = @import("../../../browser/widget/codeEditor/codeEditorWidgetTerminal.zig");
const Editor = terminal.Editor;
const EditorDocument = terminal.EditorDocument;
const Selection = @import("../../../common/core/selection.zig").Selection;
const TextModel = @import("../../../common/model/textModel.zig").TextModel;

const Io = std.Io;
const Allocator = std.mem.Allocator;
const Position = @import("../../../common/core/position.zig").Position;
const Range = @import("../../../common/core/range.zig").Range;
const LanguageService = @import("../../../common/services/languageService.zig").LanguageService;
const CursorMoveCommands = @import("../../../common/cursor/cursorMoveCommands.zig").CursorMoveCommands;
const strings = @import("../../../../base/common/strings.zig");
const language_configuration = @import("../../../common/languages/languageConfiguration.zig");
const languagesAssociations = @import("../../../common/services/languagesAssociations.zig");
const input = @import("ui").input;
const ModelDecorationOptions = model_module.ModelDecorationOptions;
const language_catalog = @import("../../../common/services/languageCatalog.zig");
const model_module = @import("../../../common/model.zig");
const ModelDecorationsChangedEvent = @import("../../../common/textModelEvents.zig").ModelDecorationsChangedEvent;

fn isTrackedRangeDecoration(decoration: model_module.ModelDecoration) bool {
    return std.mem.startsWith(u8, decoration.options.description, "tracked-range-");
}

const ModelChanges = struct {
    editor: *Editor,
    old: ?*TextModel = null,
    new: ?*TextModel = null,
    order: usize = 0,
    correct: bool = true,

    fn matches(uri: ?std.Uri, model: ?*TextModel) bool {
        if (model) |value| {
            const resource = uri orelse return false;
            var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena.deinit();
            const actual = resource.path.toRawMaybeAlloc(arena.allocator()) catch return false;
            const expected = value.uri().path.toRawMaybeAlloc(arena.allocator()) catch return false;
            return std.mem.eql(u8, resource.scheme, value.uri().scheme) and std.mem.eql(u8, actual, expected);
        }
        return uri == null;
    }

    fn will(event: common.IModelChangedEvent, self: *ModelChanges) !void {
        self.correct = self.correct and self.order % 2 == 0 and self.editor.getModel() == self.old and matches(event.oldModelUrl, self.old) and matches(event.newModelUrl, self.new);
        self.order += 1;
    }

    fn did(event: common.IModelChangedEvent, self: *ModelChanges) !void {
        self.correct = self.correct and self.order % 2 == 1 and self.editor.getModel() == self.new and matches(event.oldModelUrl, self.old) and matches(event.newModelUrl, self.new);
        self.order += 1;
    }
};

const EventCallLog = struct {
    lines: [32][96]u8 = undefined,
    lens: [32]usize = @splat(0),
    count: usize = 0,

    fn push(self: *EventCallLog, value: []const u8) void {
        std.debug.assert(self.count < self.lines.len);
        std.debug.assert(value.len <= self.lines[0].len);
        @memcpy(self.lines[self.count][0..value.len], value);
        self.lens[self.count] = value.len;
        self.count += 1;
    }

    fn expect(self: *const EventCallLog, expected: []const []const u8) !void {
        try std.testing.expectEqual(expected.len, self.count);
        for (expected, 0..) |want, index| {
            try std.testing.expectEqualStrings(want, self.lines[index][0..self.lens[index]]);
        }
    }
};

fn pushContentChangeCall(log: *EventCallLog, event: @import("../../../common/textModelEvents.zig").ModelContentChangedEvent) void {
    var buffer: [96]u8 = undefined;
    var len: usize = 0;
    const prefix = "contentchange(";
    @memcpy(buffer[0..prefix.len], prefix);
    len = prefix.len;
    for (event.changes.items, 0..) |change, index| {
        if (index > 0) {
            buffer[len] = ',';
            buffer[len + 1] = ' ';
            len += 2;
        }
        @memcpy(buffer[len .. len + change.text.items.len], change.text.items);
        len += change.text.items.len;
        const suffix = std.fmt.bufPrint(buffer[len..], ", {d}, {d}", .{ change.rangeOffset, change.rangeLength }) catch return;
        len += suffix.len;
    }
    buffer[len] = ')';
    len += 1;
    log.push(buffer[0..len]);
}

test "CodeEditorWidget: onDidChangeModelDecorations" {
    const allocator = std.testing.allocator;
    const editor = try editor_all.createFromText(allocator, std.testing.io, "", "test.txt", 40, 5);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    const Listener = struct {
        fn on(_: ModelDecorationsChangedEvent, count: *usize) !void {
            count.* += 1;
        }
    };
    var count: usize = 0;
    const subscription = try editor.on_did_change_model_decorations.listenDisposable(&count, Listener.on);
    defer subscription.dispose();

    var options = ModelDecorationOptions.init("test", .AlwaysGrowsWhenTypingAtEdges);
    const ids = try editor.model.deltaDecorations(&.{}, &.{.{ .range = Range.init(1, 1, 1, 1), .options = &options }}, 0);
    defer allocator.free(ids);
    try std.testing.expectEqual(@as(usize, 1), count);
}

test "CodeEditorWidget: onDidChangeModelLanguage" {
    const allocator = std.testing.allocator;
    const editor = try editor_all.createFromText(allocator, std.testing.io, "", "test.txt", 40, 5);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    const Listener = struct {
        fn on(_: @import("../../../common/textModelEvents.zig").ModelLanguageChangedEvent, count: *usize) !void {
            count.* += 1;
        }
    };
    var count: usize = 0;
    const subscription = try editor.on_did_change_model_language.listenDisposable(&count, Listener.on);
    defer subscription.dispose();

    editor.model.setLanguage("testMode");
    try std.testing.expectEqual(@as(usize, 1), count);
}

test "CodeEditorWidget: onDidChangeModelContent" {
    const allocator = std.testing.allocator;
    const editor = try editor_all.createFromText(allocator, std.testing.io, "", "test.txt", 40, 5);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    const Listener = struct {
        fn on(event: @import("../../../common/textModelEvents.zig").ModelContentChangedEvent, invoked: *bool) !void {
            invoked.* = true;
            try std.testing.expectEqualStrings("hello", event.changes.items[0].text.items);
        }
    };
    var invoked = false;
    const subscription = try editor.on_did_change_model_content.listenDisposable(&invoked, Listener.on);
    defer subscription.dispose();

    try editor.insertText("hello");
    try std.testing.expect(invoked);
}

test "CodeEditorWidget: partial semantic tokens invalidate every wrapped row before the model event" {
    const a = std.testing.allocator;
    const editor = try editor_all.createFromText(a, std.testing.io, "a\nabcdefghij\nb", "test.txt", 40, 5);
    defer {
        editor.deinit();
        a.destroy(editor);
    }
    editor.setWordWrapOptions(.word_wrap_column, 4, .None, false);
    const events = @import("../../../common/viewEvents.zig");
    const Listener = struct {
        view: ?events.ViewTokensChangedRange = null,
        delivered: bool = false,

        fn onTokens(context: *anyopaque, event: *const events.ViewTokensChangedEvent) bool {
            const self: *@This() = @ptrCast(@alignCast(context));
            if (event.ranges.len == 1) self.view = event.ranges[0];
            return true;
        }

        fn onModel(change: @import("../../../common/textModelEvents.zig").ModelTokensChangedEvent, self: *@This()) !void {
            self.delivered = self.view != null and change.semanticTokensApplied and change.ranges.len == 1 and
                change.ranges[0].fromLineNumber == 2 and change.ranges[0].toLineNumber == 2;
        }
    };
    var listener = Listener{};
    var handler = @import("../../../common/viewEventHandler.zig").ViewEventHandler.init(&listener, .{ .onTokensChanged = Listener.onTokens });
    editor.addViewEventHandler(&handler);
    defer editor.removeViewEventHandler(&handler);
    const subscription = try editor.on_did_change_model_tokens.listenDisposable(&listener, Listener.onModel);
    defer subscription.dispose();
    _ = editor.view_event_dispatcher.beginEmitViewEvents();
    try editor.model.setPartialSemanticTokens(Range.init(2, 5, 2, 7), &.{});
    try std.testing.expect(listener.view == null);
    editor.view_event_dispatcher.endEmitViewEvents();
    try std.testing.expectEqual(@as(?events.ViewTokensChangedRange, .{ .fromLineNumber = 2, .toLineNumber = 4 }), listener.view);
    try std.testing.expect(listener.delivered);
}

test "CodeEditorWidget: onDidChangeModelOptions" {
    const allocator = std.testing.allocator;
    const editor = try editor_all.createFromText(allocator, std.testing.io, "", "test.txt", 40, 5);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    const Listener = struct {
        fn on(_: @import("../../../common/textModelEvents.zig").ModelOptionsChangedEvent, invoked: *bool) !void {
            invoked.* = true;
        }
    };
    var invoked = false;
    const subscription = try editor.on_did_change_model_options.listenDisposable(&invoked, Listener.on);
    defer subscription.dispose();

    editor.model.updateOptions(.{
        .tabSize = 3,
        .indentSize = null,
        .insertSpaces = null,
        .trimAutoWhitespace = null,
        .bracketColorizationOptions = null,
    });
    try std.testing.expect(invoked);
}

test "CodeEditorWidget: issue #145872 - Model change events are emitted before the selection updates" {
    const allocator = std.testing.allocator;
    const editor = try editor_all.createFromText(allocator, std.testing.io, "", "test.txt", 40, 5);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    const State = struct {
        editor: *Editor,
        observed_selection: ?Selection = null,

        fn onContent(_: @import("../../../common/textModelEvents.zig").ModelContentChangedEvent, state: *@This()) !void {
            state.observed_selection = state.editor.getSelection();
        }
    };
    var state: State = .{ .editor = editor };
    const subscription = try editor.on_did_change_model_content.listenDisposable(&state, State.onContent);
    defer subscription.dispose();

    try editor.insertText("hello");
    try std.testing.expectEqual(Selection.init(1, 6, 1, 6), state.observed_selection.?);
}

test "CodeEditorWidget: monaco-editor issue #2774 - Wrong order of events onDidChangeModelContent and onDidChangeCursorSelection on redo" {
    const allocator = std.testing.allocator;
    const editor = try editor_all.createFromText(allocator, std.testing.io, "", "test.txt", 40, 5);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    const State = struct {
        log: *EventCallLog,

        fn onContent(event: @import("../../../common/textModelEvents.zig").ModelContentChangedEvent, state: *@This()) !void {
            pushContentChangeCall(state.log, event);
        }
        fn onSelection(event: @import("../../../common/cursorEvents.zig").ICursorSelectionChangedEvent, state: *@This()) !void {
            var buffer: [64]u8 = undefined;
            const position = event.selection.getPosition();
            const line = std.fmt.bufPrint(&buffer, "cursorchange({d}, {d})", .{ position.lineNumber, position.column }) catch return;
            state.log.push(line);
        }
    };
    var log: EventCallLog = .{};
    var state: State = .{ .log = &log };
    const content_subscription = try editor.on_did_change_model_content.listenDisposable(&state, State.onContent);
    defer content_subscription.dispose();
    const selection_subscription = try editor.on_did_change_cursor_selection.listenDisposable(&state, State.onSelection);
    defer selection_subscription.dispose();

    try editor.insertText("a");
    try editor.model.undo();
    try editor.model.redo();

    try log.expect(&.{
        "contentchange(a, 0, 0)",
        "cursorchange(1, 2)",
        "contentchange(, 0, 1)",
        "cursorchange(1, 1)",
        "contentchange(a, 0, 0)",
        "cursorchange(1, 2)",
    });
}

test "CodeEditorWidget: issue #146174: Events delivered out of order when adding decorations in content change listener (1 of 2)" {
    const allocator = std.testing.allocator;
    const editor = try editor_all.createFromText(allocator, std.testing.io, "", "test.txt", 40, 5);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    const State = struct {
        log: *EventCallLog,
        label: []const u8,
        editor: *Editor,
        allocator: Allocator,
        decoration_options: *ModelDecorationOptions,
        add_decoration: bool,
        decoration_added: bool = false,

        fn onContent(event: @import("../../../common/textModelEvents.zig").ModelContentChangedEvent, state: *@This()) !void {
            const change = event.changes.items[0];
            var buffer: [96]u8 = undefined;
            const line = std.fmt.bufPrint(&buffer, "{s} - contentchange({s}, {d}, {d})", .{
                state.label,
                change.text.items,
                change.rangeOffset,
                change.rangeLength,
            }) catch return;
            state.log.push(line);
            if (state.add_decoration and !state.decoration_added) {
                state.decoration_added = true;
                const ids = try state.editor.model.deltaDecorations(&.{}, &.{.{
                    .range = Range.init(1, 1, 1, 1),
                    .options = state.decoration_options,
                }}, 0);
                state.allocator.free(ids);
            }
        }
        fn onSelection(event: @import("../../../common/cursorEvents.zig").ICursorSelectionChangedEvent, state: *@This()) !void {
            var buffer: [96]u8 = undefined;
            const position = event.selection.getPosition();
            const line = std.fmt.bufPrint(&buffer, "{s} - cursorchange({d}, {d})", .{
                state.label,
                position.lineNumber,
                position.column,
            }) catch return;
            state.log.push(line);
        }
    };
    var log: EventCallLog = .{};
    var decoration_options = ModelDecorationOptions.init("test", .AlwaysGrowsWhenTypingAtEdges);
    var one: State = .{ .log = &log, .label = "listener1", .editor = editor, .allocator = allocator, .decoration_options = &decoration_options, .add_decoration = false };
    var two: State = .{ .log = &log, .label = "listener2", .editor = editor, .allocator = allocator, .decoration_options = &decoration_options, .add_decoration = false };
    const content1 = try editor.on_did_change_model_content.listenDisposable(&one, State.onContent);
    defer content1.dispose();
    const selection1 = try editor.on_did_change_cursor_selection.listenDisposable(&one, State.onSelection);
    defer selection1.dispose();
    const content2 = try editor.on_did_change_model_content.listenDisposable(&two, State.onContent);
    defer content2.dispose();
    const selection2 = try editor.on_did_change_cursor_selection.listenDisposable(&two, State.onSelection);
    defer selection2.dispose();

    try editor.insertText("a");
    try log.expect(&.{
        "listener1 - contentchange(a, 0, 0)",
        "listener2 - contentchange(a, 0, 0)",
        "listener1 - cursorchange(1, 2)",
        "listener2 - cursorchange(1, 2)",
    });
}

test "CodeEditorWidget: issue #146174: Events delivered out of order when adding decorations in content change listener (2 of 2)" {
    const allocator = std.testing.allocator;
    const editor = try editor_all.createFromText(allocator, std.testing.io, "", "test.txt", 40, 5);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    const State = struct {
        log: *EventCallLog,
        label: []const u8,
        editor: *Editor,
        allocator: Allocator,
        decoration_options: *ModelDecorationOptions,
        add_decoration: bool,
        decoration_added: bool = false,

        fn onContent(event: @import("../../../common/textModelEvents.zig").ModelContentChangedEvent, state: *@This()) !void {
            const change = event.changes.items[0];
            var buffer: [96]u8 = undefined;
            const line = std.fmt.bufPrint(&buffer, "{s} - contentchange({s}, {d}, {d})", .{
                state.label,
                change.text.items,
                change.rangeOffset,
                change.rangeLength,
            }) catch return;
            state.log.push(line);
            if (state.add_decoration and !state.decoration_added) {
                state.decoration_added = true;
                const ids = try state.editor.model.deltaDecorations(&.{}, &.{.{
                    .range = Range.init(1, 1, 1, 1),
                    .options = state.decoration_options,
                }}, 0);
                state.allocator.free(ids);
            }
        }
        fn onSelection(event: @import("../../../common/cursorEvents.zig").ICursorSelectionChangedEvent, state: *@This()) !void {
            var buffer: [96]u8 = undefined;
            const position = event.selection.getPosition();
            const line = std.fmt.bufPrint(&buffer, "{s} - cursorchange({d}, {d})", .{
                state.label,
                position.lineNumber,
                position.column,
            }) catch return;
            state.log.push(line);
        }
    };
    var log: EventCallLog = .{};
    var decoration_options = ModelDecorationOptions.init("test", .AlwaysGrowsWhenTypingAtEdges);
    var one: State = .{ .log = &log, .label = "listener1", .editor = editor, .allocator = allocator, .decoration_options = &decoration_options, .add_decoration = true };
    var two: State = .{ .log = &log, .label = "listener2", .editor = editor, .allocator = allocator, .decoration_options = &decoration_options, .add_decoration = false };
    const content1 = try editor.on_did_change_model_content.listenDisposable(&one, State.onContent);
    defer content1.dispose();
    const selection1 = try editor.on_did_change_cursor_selection.listenDisposable(&one, State.onSelection);
    defer selection1.dispose();
    const content2 = try editor.on_did_change_model_content.listenDisposable(&two, State.onContent);
    defer content2.dispose();
    const selection2 = try editor.on_did_change_cursor_selection.listenDisposable(&two, State.onSelection);
    defer selection2.dispose();

    try editor.insertText("a");
    try log.expect(&.{
        "listener1 - contentchange(a, 0, 0)",
        "listener2 - contentchange(a, 0, 0)",
        "listener1 - cursorchange(1, 2)",
        "listener2 - cursorchange(1, 2)",
    });
}

test "Editor: setModel keeps the widget and its lifecycle listeners across null and new models" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    const one = try EditorDocument.createFromText(a, io, "one.txt", "first\nsecond\nthird", try std.Uri.parse("test:/one.txt"));
    defer one.release();
    const two = try EditorDocument.createFromText(a, io, "two.txt", "new", try std.Uri.parse("test:/two.txt"));
    defer two.release();
    const editor = try editor_all.createDetached(a, io, 40, 10, .{});
    defer {
        editor.deinit();
        a.destroy(editor);
    }
    var changes: ModelChanges = .{ .editor = editor, .new = one.model };
    _ = try editor.on_will_change_model.listen(&changes, ModelChanges.will);
    _ = try editor.on_did_change_model.listen(&changes, ModelChanges.did);
    try std.testing.expect(!editor.hasModel());
    try editor.setModel(null);
    try std.testing.expectEqual(@as(usize, 0), changes.order);
    try editor.setModel(one);
    try std.testing.expectEqual(@as(usize, 1), one.views.items.len);
    try std.testing.expectEqual(@as(usize, 2), changes.order);
    try editor.setModel(one);
    try std.testing.expectEqual(@as(usize, 2), changes.order);
    try editor.setSelections(&.{Selection.init(3, 2, 3, 2)});
    editor.setWordWrapOverride(.off);
    editor.setReadOnly(true);

    changes.old = one.model;
    changes.new = null;
    try editor.setModel(null);
    try std.testing.expectEqual(@as(usize, 4), changes.order);
    try std.testing.expect(!editor.hasModel());
    try std.testing.expectEqual(@as(usize, 0), one.views.items.len);
    editor.setViewport(32, 7);
    editor.setStatusRow(false);
    editor.setGutterOptions(false, 3, false);

    changes.old = null;
    changes.new = two.model;
    try editor.setModel(two);
    try std.testing.expect(changes.correct);
    try std.testing.expectEqual(@as(usize, 6), changes.order);
    try std.testing.expectEqual(two.model, editor.getModel().?);
    try std.testing.expectEqual(@as(usize, 1), two.views.items.len);
    try std.testing.expectEqual(@as(usize, 7), editor.textHeight());
    try std.testing.expectEqual(@as(usize, 32), editor.textAreaWidth());
    try std.testing.expectEqual(.off, editor.wrap_mode);
    try std.testing.expect(editor.isReadOnly());
    const selections = try editor.getSelections();
    defer a.free(selections);
    try std.testing.expectEqual(@as(usize, 1), selections.len);
    try std.testing.expectEqual(Selection.init(1, 1, 1, 1), selections[0]);
    _ = try one.replaceGeneratedContents("detached edit\nwith more lines");
    try std.testing.expectEqual(@as(usize, 1), editor.viewLineCount());
    {
        const line = try editor.model.getLineContent(1);
        defer line.deinit();
        try std.testing.expectEqualStrings("new", line.items);
    }
    _ = try two.replaceGeneratedContents("new\nmodel change");
    try std.testing.expectEqual(@as(usize, 2), editor.viewLineCount());
}

test "CodeEditorWidget: setModel clears view focus when the model becomes null" {
    const a = std.testing.allocator;
    const editor = try editor_all.createFromText(a, std.testing.io, "one\ntwo", "focus.txt", 80, 20);
    defer {
        editor.deinit();
        a.destroy(editor);
    }
    editor.setViewFocus(true);
    try std.testing.expect(editor.hasViewFocus());
    try editor.setModel(null);
    try std.testing.expect(!editor.hasViewFocus());
}

test "Editor: model disposal detaches the widget" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    const document = try EditorDocument.createFromText(a, io, "disposed.txt", "one\ntwo", try std.Uri.parse("test:/disposed.txt"));
    defer document.release();
    const editor = try editor_all.createDetached(a, io, 40, 10, .{});
    defer {
        editor.deinit();
        a.destroy(editor);
    }
    try editor.setModel(document);
    try std.testing.expect(editor.hasModel());
    try std.testing.expectEqual(@as(usize, 1), document.views.items.len);

    document.model._onWillDispose.fire({}) catch {};
    try std.testing.expect(!editor.hasModel());
    try std.testing.expectEqual(@as(usize, 0), document.views.items.len);
}

test "CodeEditorWidget: onVisible and onHide refresh the view focus state" {
    const allocator = std.testing.allocator;
    const editor = try editor_all.createFromText(allocator, std.testing.io, "one\ntwo", "visibility.txt", 40, 10);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    const StandaloneView = @import("../../../standalone/browser/terminalEditorView.zig").View;
    const ViewBinding = @import("../../../browser/widget/codeEditor/terminalEditorView.zig").ViewBinding;
    const handle = try StandaloneView.createHandle(allocator, editor);
    const view = StandaloneView.nativeView(handle);
    defer view.deinit();
    try ViewBinding.setView(editor, handle);
    defer ViewBinding.setView(editor, null) catch {};

    _ = view.setFocused(true);
    try std.testing.expect(editor.hasViewFocus());
    try std.testing.expect(view.isFocused());

    editor.onHide();
    try std.testing.expect(!editor.isVisible());
    try std.testing.expect(!editor.hasViewFocus());
    try std.testing.expect(!view.isFocused());

    editor.onVisible();
    try std.testing.expect(editor.isVisible());
    try std.testing.expect(editor.hasViewFocus());
    try std.testing.expect(view.isFocused());
}

test "Editor: setModel detaches shared cursor tracking and reattaches model updates" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    const shared = try EditorDocument.createFromText(a, io, "shared.txt", "shared\nother", null);
    defer shared.release();
    const next = try EditorDocument.createFromText(a, io, "next.txt", "another", null);
    defer next.release();
    const first = try editor_all.createViewFromDocument(shared, 40, 10, .{});
    defer {
        first.deinit();
        a.destroy(first);
    }
    const second = try editor_all.createViewFromDocument(shared, 40, 10, .{});
    defer {
        second.deinit();
        a.destroy(second);
    }
    try std.testing.expect(first.cursor_tracking and second.cursor_tracking);
    try second.setSelections(&.{Selection.init(2, 2, 2, 2)});
    try second.setModel(next);
    try std.testing.expect(!first.cursor_tracking and !second.cursor_tracking);
    try std.testing.expectEqual(@as(usize, 1), shared.views.items.len);
    try std.testing.expectEqual(@as(usize, 1), next.views.items.len);
    _ = try shared.replaceGeneratedContents("this is still the first pane\nsecond\nthird");
    try std.testing.expectEqual(@as(usize, 3), first.viewLineCount());
    try std.testing.expectEqual(@as(usize, 1), second.viewLineCount());
    try second.setModel(shared);
    try std.testing.expect(first.cursor_tracking and second.cursor_tracking);
    try std.testing.expectEqual(@as(usize, 0), next.views.items.len);
    try std.testing.expectEqual(@as(usize, 3), second.viewLineCount());
}

test "CodeEditorWidget: contribution ownership registers all descriptions before eager construction" {
    const Later = struct {
        pub const ID = "test.later";
        editor: *Editor,
        pub fn create(editor: *Editor) !*@This() {
            const self = try editor.allocator.create(@This());
            self.* = .{ .editor = editor };
            return self;
        }
        pub fn dispose(self: *@This()) void {
            self.editor.allocator.destroy(self);
        }
    };
    const First = struct {
        pub const ID = "test.first";
        editor: *Editor,
        dependency: ?*Later,
        pub fn create(editor: *Editor) !*@This() {
            const self = try editor.allocator.create(@This());
            self.* = .{ .editor = editor, .dependency = editor.getContribution(Later) };
            return self;
        }
        pub fn dispose(self: *@This()) void {
            self.editor.allocator.destroy(self);
        }
        fn install(editor: *Editor) !void {
            try editor.registerEditorContribution(@This(), .eager);
            try editor.registerEditorContribution(Later, .lazy);
        }
    };
    const a = std.testing.allocator;
    const editor = try Editor.createDetached(a, std.testing.io, 80, 20, .{ .contributions = .{ .custom = First.install } });
    defer {
        editor.deinit();
        a.destroy(editor);
    }
    const first = editor.getInstantiatedContribution(First) orelse return error.MissingEagerContribution;
    try std.testing.expect(first.dependency != null);
    try std.testing.expectEqual(first.dependency, editor.getInstantiatedContribution(Later));
}

test "CodeEditorWidget: suggest can initialize while a pooled editor has no model" {
    const a = std.testing.allocator;
    const editor = try editor_all.createDetached(a, std.testing.io, 80, 20, .{});
    defer {
        editor.deinit();
        a.destroy(editor);
    }
    const Suggest = @import("../../../contrib/suggest/browser/suggestController.zig").SuggestController;
    editor.onBeforeInteractionEvent();
    const suggest = editor.getInstantiatedContribution(Suggest) orelse return error.MissingSuggestController;
    try std.testing.expectEqual(Selection.init(1, 1, 1, 1), suggest.model.current_selection);
    try std.testing.expect(!suggest.isOpen());
    const document = try EditorDocument.createFromText(a, std.testing.io, "pooled.txt", "test", null);
    defer document.release();
    try editor.setModel(document);
    try std.testing.expectEqual(suggest, editor.getContribution(Suggest).?);
    try editor.setModel(null);
    try std.testing.expectEqual(suggest, editor.getContribution(Suggest).?);
}

test "CodeEditorWidget: contribution ownership keeps lazy widgets independent of code actions" {
    const a = std.testing.allocator;
    const editor = try editor_all.createFromText(a, std.testing.io, "text", "test.txt", 80, 20);
    defer {
        editor.deinit();
        a.destroy(editor);
    }
    const Message = @import("../../../contrib/message/browser/messageController.zig").MessageController;
    const LightBulb = @import("../../../contrib/codeAction/browser/lightBulbWidget.zig").LightBulbWidget;
    const Actions = @import("../../../contrib/codeAction/browser/codeActionController.zig").CodeActionController;
    try std.testing.expect(editor.getInstantiatedContribution(Message) == null);
    try std.testing.expect(editor.getInstantiatedContribution(LightBulb) == null);
    const message = editor.getContribution(Message) orelse return error.MissingMessageController;
    const lightbulb = editor.getContribution(LightBulb) orelse return error.MissingLightBulb;
    try std.testing.expect(editor.getInstantiatedContribution(Actions) == null);
    const Hints = @import("../../../contrib/inlayHints/browser/inlayHintsController.zig").InlayHintsController;
    const Marker = @import("../../../contrib/gotoError/browser/gotoError.zig").MarkerController;
    const Suggest = @import("../../../contrib/suggest/browser/suggestController.zig").SuggestController;
    const Snippet = @import("../../../contrib/snippet/browser/snippetController2.zig").SnippetController2;
    const Hover = @import("../../../contrib/hover/browser/contentHoverController.zig").ContentHoverController;
    const Lens = @import("../../../contrib/codelens/browser/codelensController.zig").CodeLensContribution;
    const Sticky = @import("../../../contrib/stickyScroll/browser/stickyScrollController.zig").StickyScrollController;
    const GlyphHover = @import("../../../contrib/hover/browser/glyphHoverController.zig").GlyphHoverController;
    try std.testing.expectEqual(.before_first_interaction, editor.contributions.pending.get(Hover.ID).?.instantiation);
    try std.testing.expectEqual(.after_first_render, editor.contributions.pending.get(Lens.ID).?.instantiation);
    try std.testing.expectEqual(.after_first_render, editor.contributions.pending.get(Sticky.ID).?.instantiation);
    try std.testing.expectEqual(.eventually, editor.contributions.pending.get(Actions.ID).?.instantiation);
    try std.testing.expectEqual(.after_first_render, editor.contributions.pending.get(Hints.ID).?.instantiation);
    try std.testing.expectEqual(.lazy, editor.contributions.pending.get(Marker.ID).?.instantiation);
    try std.testing.expectEqual(.before_first_interaction, editor.contributions.pending.get(GlyphHover.ID).?.instantiation);
    try std.testing.expectEqual(.before_first_interaction, editor.contributions.pending.get(Suggest.ID).?.instantiation);
    editor.onBeforeInteractionEvent();
    const hover = editor.getInstantiatedContribution(Hover) orelse return error.MissingHoverController;
    const lens = editor.getContribution(Lens) orelse return error.MissingCodeLens;
    const sticky = editor.getContribution(Sticky) orelse return error.MissingStickyScroll;
    try std.testing.expect(!hover.isAttached() and !hover.isVisible());
    const suggest = editor.getInstantiatedContribution(Suggest) orelse return error.MissingSuggestController;
    try std.testing.expect(editor.getInstantiatedContribution(Snippet) == null);
    try std.testing.expect(editor.getInstantiatedContribution(GlyphHover) != null);
    const actions = editor.getContribution(Actions) orelse return error.MissingCodeActionController;
    try std.testing.expect(!actions.bound);
    try editor.setModel(null);
    try std.testing.expectEqual(hover, editor.getContribution(Hover).?);
    try std.testing.expectEqual(lens, editor.getContribution(Lens).?);
    try std.testing.expectEqual(sticky, editor.getContribution(Sticky).?);
    try std.testing.expectEqual(suggest, editor.getContribution(Suggest).?);
    try std.testing.expectEqual(actions, editor.getContribution(Actions).?);
    try std.testing.expectEqual(message, editor.getContribution(Message).?);
    try std.testing.expectEqual(lightbulb, editor.getContribution(LightBulb).?);
    try std.testing.expectEqualStrings("editor.contrib.lightbulbWidget", LightBulb.ID);
    try std.testing.expectEqualStrings("css.editor.codeLens", @import("../../../contrib/codelens/browser/codelensController.zig").CodeLensContribution.ID);
    try std.testing.expectEqualStrings("editor.contrib.InlayHints", @import("../../../contrib/inlayHints/browser/inlayHintsController.zig").InlayHintsController.ID);
}

test "CodeEditorWidget: contribution ownership cancels only the detached editor's document links" {
    const links = @import("../../../contrib/links/browser/links.zig");
    const languages = @import("../../../common/languages.zig");
    const cancellation = @import("../../../../base/common/cancellation.zig");
    const Features = @import("../../../common/services/languageFeaturesService.zig").LanguageFeaturesService;
    const Probe = struct {
        canceled: usize = 0,
        opened: usize = 0,
        synchronous: bool = false,
        callback: ?languages.DocumentLinksCallback = null,
        const list = languages.LinksList{ .links = &.{
            .{ .range = Range.init(1, 1, 1, 3), .url = "file:///first" },
            .{ .range = Range.init(1, 5, 1, 7), .url = "file:///last" },
        } };
        fn provide(_: *anyopaque, _: Allocator, _: model_module.ITextModel, _: cancellation.CancellationToken) !?languages.LinksList {
            return null;
        }
        fn request(context: *anyopaque, _: Allocator, _: model_module.ITextModel, callback: languages.DocumentLinksCallback) !?cancellation.IDisposable {
            const self: *@This() = @ptrCast(@alignCast(context));
            if (self.synchronous) {
                callback.complete(callback.context, list);
                return null;
            }
            self.callback = callback;
            return cancellation.IDisposable.from(@This(), self, cancel);
        }
        fn cancel(self: *@This()) void {
            self.canceled += 1;
        }
        fn open(context: *anyopaque, url: []const u8, options: @import("../../../../platform/opener/common/opener.zig").OpenOptions) !void {
            try std.testing.expect(options.allow_commands);
            try std.testing.expect(!options.open_to_side);
            const self: *@This() = @ptrCast(@alignCast(context));
            try std.testing.expectEqualStrings(if (self.opened % 2 == 0) "file:///first" else "file:///last", url);
            self.opened += 1;
        }
    };
    const a = std.testing.allocator;
    var features = Features.init(a);
    defer features.deinit();
    var probe: Probe = .{};
    const host = @import("../../../../platform/opener/common/opener.zig").IOpenerService{ .context = &probe, .open_url = Probe.open };
    const registration = try features.link_provider.register(.{ .language = "*" }, .{ .context = &probe, .provide_links = Probe.provide, .request_links = Probe.request });
    defer registration.dispose();
    const left = try editor_all.createFromText(a, std.testing.io, "one", "left.txt", 80, 20);
    defer {
        left.deinit();
        a.destroy(left);
    }
    left.attachLanguageServices(&features, null, null);
    {
        const right = try editor_all.createFromText(a, std.testing.io, "one two", "right.txt", 80, 20);
        defer {
            right.deinit();
            a.destroy(right);
        }
        right.attachLanguageServices(&features, null, null);
        try right.setSelections(&.{ Selection.init(1, 1, 1, 1), Selection.init(1, 6, 1, 6) });
        const a_links = left.getContribution(links.LinkDetector).?;
        const b_links = right.getContribution(links.LinkDetector).?;
        try std.testing.expect(a_links != b_links);
        try a_links.openLinks(host);
        try b_links.openLinks(host);
        try std.testing.expectEqual(0, probe.canceled);
        try left.setModel(null);
        try std.testing.expectEqual(1, probe.canceled);
        const callback = probe.callback.?;
        callback.complete(callback.context, Probe.list);
        try std.testing.expectEqual(2, probe.opened);
        probe.synchronous = true;
        try b_links.openLinks(host);
        try std.testing.expectEqual(4, probe.opened);
        probe.synchronous = false;
        try b_links.openLinks(host);
    }
    try std.testing.expectEqual(2, probe.canceled);
}

test "CodeEditorWidget: owned Find contribution survives model changes and restarts the query" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    const FindController = @import("../../../contrib/find/browser/findController.zig").FindController;
    const first = try EditorDocument.createFromText(a, io, "first.txt", "alpha\nbeta\nalpha", null);
    defer first.release();
    const second = try EditorDocument.createFromText(a, io, "second.txt", "alpha alpha alpha", null);
    defer second.release();
    const editor = try editor_all.createViewFromDocument(first, 100, 8, .{});
    defer {
        editor.deinit();
        a.destroy(editor);
    }
    const find = editor.getContribution(FindController).?;
    const widget = find.widget();
    find.setSeedSearchStringFromSelection(.never);
    try find.open(false);
    try widget.find_input.setValue("alpha");
    try std.testing.expectEqual(@as(usize, 2), find.state.matches_count);
    try editor.setModel(null);
    try std.testing.expectEqual(find, editor.getContribution(FindController).?);
    try std.testing.expectEqual(widget, find.widget());
    try std.testing.expect(widget.model == null);
    try std.testing.expect(find.isOpen());
    try std.testing.expectEqualStrings("alpha", find.state.search_string);
    try std.testing.expectEqual(@as(usize, 0), find.state.matches_count);
    try editor.setModel(second);
    try std.testing.expectEqual(find, editor.getContribution(FindController).?);
    try std.testing.expectEqual(widget, find.widget());
    try std.testing.expectEqual(find.model, widget.model.?);
    try std.testing.expectEqual(@as(usize, 3), find.state.matches_count);
    _ = try first.replaceGeneratedContents("no matches");
    try std.testing.expectEqual(@as(usize, 3), find.state.matches_count);
}

test "CodeEditorWidget: word highlighter contribution and view state survive model replacement" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    const Word = @import("../../../contrib/wordHighlighter/browser/wordHighlighter.zig").WordHighlighterContribution;
    const decoration = @import("../../../browser/editorBrowser.zig").Decoration;
    const Host = struct {
        fn focus(_: *anyopaque) bool {
            return true;
        }
        fn set(_: *anyopaque, _: []const decoration) void {}
        fn frame(_: *anyopaque) void {}
    };
    const first = try EditorDocument.createFromText(a, io, "first.txt", "alpha alpha", null);
    defer first.release();
    const second = try EditorDocument.createFromText(a, io, "second.txt", "alpha alpha alpha", null);
    defer second.release();
    const editor = try editor_all.createViewFromDocument(first, 100, 8, .{});
    defer {
        editor.deinit();
        a.destroy(editor);
    }
    const host: @import("../../../contrib/wordHighlighter/browser/wordHighlighter.zig").WordHighlighterHost = .{ .context = editor, .has_text_focus = Host.focus, .set_decorations = Host.set, .request_frame = Host.frame };
    const word = editor.getContribution(Word) orelse return error.MissingWordHighlighter;
    word.bindHost(host);
    word.trigger();
    try std.testing.expect(word.saveViewState());
    var state = try editor.saveViewState(a);
    defer state.deinit(a);
    const word_json = (try state.contributionsState.getJson(a, Word.ID)) orelse return error.MissingWordState;
    defer a.free(word_json);
    const word_state = try std.json.parseFromSlice(bool, a, word_json, .{});
    defer word_state.deinit();
    try std.testing.expectEqual(true, word_state.value);
    word.unbindHost();
    try editor.setModel(null);
    try std.testing.expectEqual(word, editor.getContribution(Word).?);
    try std.testing.expect(word.word_highlighter == null);
    try editor.setModel(second);
    try std.testing.expectEqual(word, editor.getContribution(Word).?);
    word.bindHost(host);
    try std.testing.expectEqual(second.model, word.word_highlighter.?.model);
    try editor.restoreViewState(state);
    _ = word.onTick(std.math.maxInt(i64));
    try std.testing.expect(word.saveViewState());
}

const TestLanguageCatalog = struct {
    fn registerLanguages(_: *anyopaque, service: *LanguageService) !void {
        try service.registerLanguage(.{ .id = "zig", .aliases = &.{"Zig"}, .extensions = &.{".zig"} });
        try service.registerLanguage(.{ .id = "json", .aliases = &.{"JSON"}, .extensions = &.{".json"} });
        try service.registerLanguage(.{ .id = "jsonc", .aliases = &.{"JSON with Comments"}, .extensions = &.{".jsonc"} });
        try service.registerLanguage(.{ .id = "snippets", .aliases = &.{"Code Snippets"}, .extensions = &.{".code-snippets"} });
        try service.registerLanguage(.{ .id = "plaintext", .aliases = &.{"Plain Text"}, .extensions = &.{".txt"} });
    }

    fn configureLanguage(_: *anyopaque, _: Allocator, language_id: []const u8) !?language_configuration.LanguageConfiguration {
        if (std.mem.eql(u8, language_id, "json")) {
            const RegExp = @import("regexp").RegExp;
            var config = language_configuration.empty();
            config.comments = .{
                .lineComment = .{ .comment = "//", .noIndent = null },
                .blockComment = .{ "/*", "*/" },
            };
            config.brackets = &test_json_brackets;
            config.indentationRules = .{
                .increaseIndentPattern = try RegExp.init("({+(?=((\\\\.|[^\"\\\\])*\"(\\\\.|[^\"\\\\])*\")*[^\"}]*)$)|(\\[+(?=((\\\\.|[^\"\\\\])*\"(\\\\.|[^\"\\\\])*\")*[^\"\\]]*)$)", .{}),
                .decreaseIndentPattern = try RegExp.init("^\\s*[}\\]],?\\s*$", .{}),
                .indentNextLinePattern = null,
                .unIndentedLinePattern = null,
            };
            config.folding = .{ .offSide = false, .markers = null };
            return config;
        }
        if (!std.mem.eql(u8, language_id, "zig")) return null;
        var config = language_configuration.empty();
        config.comments = .{
            .lineComment = .{ .comment = "//", .noIndent = null },
            .blockComment = null,
        };
        config.brackets = &test_language_brackets;
        config.folding = .{ .offSide = false, .markers = null };
        return config;
    }
};

var test_language_catalog_context: u8 = 0;
var test_language_brackets = [_]language_configuration.CharacterPair{
    .{ "{", "}" },
    .{ "[", "]" },
    .{ "(", ")" },
};
var test_json_brackets = [_]language_configuration.CharacterPair{
    .{ "{", "}" },
    .{ "[", "]" },
};
const test_language_catalog: language_catalog.LanguageCatalog = .{
    .context = &test_language_catalog_context,
    .register_languages = TestLanguageCatalog.registerLanguages,
    .configure_language = TestLanguageCatalog.configureLanguage,
};

fn disableBracketColorization(model: *TextModel) void {
    model.updateOptions(.{
        .tabSize = null,
        .indentSize = null,
        .insertSpaces = null,
        .trimAutoWhitespace = null,
        .bracketColorizationOptions = .{
            .enabled = false,
            .independentColorPoolPerBracketType = false,
        },
    });
}

test "Editor: split copy shares the model and keeps view state independent" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const source = try editor_all.createFromText(
        allocator,
        io,
        "0\n1\n2\n3\n4\n5\n6\n7\n8\n9",
        "split-copy.txt",
        30,
        6,
    );
    defer {
        source.deinit();
        allocator.destroy(source);
    }

    const copy = try Editor.createViewFromEditor(source, 30, 6);
    try std.testing.expect(source.model == copy.model);
    try source.setCursorPosition(Position.init(1, 2));
    try copy.setCursorPosition(Position.init(3, 1));
    try std.testing.expectEqual(Position.init(1, 2), source.modelCursorPosition());
    try std.testing.expectEqual(Position.init(3, 1), copy.modelCursorPosition());

    _ = source.setTopViewLine(1);
    _ = copy.setTopViewLine(4);
    try std.testing.expectEqual(@as(usize, 1), source.topViewLine());
    try std.testing.expectEqual(@as(usize, 4), copy.topViewLine());

    try copy.insertText("X");
    const changed = try source.model.getLineContent(3);
    defer changed.deinit();
    try std.testing.expectEqualStrings("X2", changed.items);
    try std.testing.expectEqual(Position.init(1, 2), source.modelCursorPosition());
    try std.testing.expect(source.isDirty());
    try std.testing.expect(copy.isDirty());

    // Closing one view leaves the shared document alive for the other.
    copy.deinit();
    allocator.destroy(copy);
    try source.setCursorPosition(Position.init(1, 1));
    try source.insertText("Y");
    const after_close = try source.model.getLineContent(1);
    defer after_close.deinit();
    try std.testing.expectEqualStrings("Y0", after_close.items);
}

test "Editor: unfocused split preserves viewport start when lines are inserted above it" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const document = try EditorDocument.createFromText(
        allocator,
        io,
        "viewport.txt",
        "0\n1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n11\n12\n13\n14",
        null,
    );
    defer document.release();
    const active = try Editor.createViewFromDocument(document, 40, 6, .{});
    defer {
        active.deinit();
        allocator.destroy(active);
    }
    const inactive = try Editor.createViewFromDocument(document, 40, 6, .{});
    defer {
        inactive.deinit();
        allocator.destroy(inactive);
    }
    active.setViewFocus(true);
    try std.testing.expect(!inactive.hasViewFocus());
    _ = inactive.setTopViewLine(10);

    const TerminalViewHost = @import("../../../browser/widget/codeEditor/terminalViewHost.zig").TerminalViewHost;
    const host = try TerminalViewHost.init(allocator, inactive);
    defer host.deinit();
    try host.renderViewport();
    try std.testing.expectEqual(@as(usize, 10), host.viewport_hint_start);
    try std.testing.expect(inactive.viewport_start.?.is_valid);
    try std.testing.expectEqual(@as(usize, 10), inactive.topViewLine());

    // Lines inserted above the anchor move the model tracked range, so the
    // unfocused split keeps the same model line at its viewport start.
    try active.setCursorPosition(Position.init(1, 1));
    try active.insertText("a\nb\n");
    try std.testing.expectEqual(@as(usize, 12), inactive.topViewLine());
    const line = try document.model.getLineContent(12);
    defer line.deinit();
    try std.testing.expectEqualStrings("9", line.items);

    // Scrolling invalidates the hint; a later edit must not recover the old
    // viewport-start model position.
    _ = inactive.setTopViewLine(10);
    try std.testing.expect(!inactive.viewport_start.?.is_valid);
    try active.setCursorPosition(Position.init(1, 1));
    try active.insertText("c\n");
    try std.testing.expectEqual(@as(usize, 10), inactive.topViewLine());
}

test "Editor: model injected-text event changes projected lines without editing the model" {
    const allocator = std.testing.allocator;
    const editor = try editor_all.createFromText(allocator, std.testing.io, "abcd", "test.txt", 11, 5);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    const version = editor.model.getVersionId();
    const original_count = editor.viewLineCount();
    var options = ModelDecorationOptions.init("injected", .AlwaysGrowsWhenTypingAtEdges);
    options.showIfCollapsed = true;
    options.before = .{
        .content = "XYZ",
        .inlineClassName = "injected-class",
        .inlineClassNameAffectsLetterSpacing = false,
        .attachedData = null,
        .cursorStops = .Both,
    };
    const ids = try editor.model.deltaDecorations(&.{}, &.{.{ .range = Range.init(1, 3, 1, 3), .options = &options }}, 98);
    defer allocator.free(ids);
    try std.testing.expect(editor.viewLineCount() > original_count);
    try std.testing.expectEqual(editor.viewLineCount(), editor.viewLayout().getLineCount());
    const data = try editor.viewLineData(1);
    try std.testing.expectEqualStrings("abXYZ", data.content);
    try std.testing.expectEqualStrings("injected-class", data.inlineDecorations.?[0].inlineClassName);
    try std.testing.expectEqual(@as(usize, 3), editor.modelColumnOfViewPosition(1, 4));
    try std.testing.expectEqual(version, editor.model.getVersionId());
    const removed = try editor.model.deltaDecorations(ids, &.{}, 98);
    defer allocator.free(removed);
    try std.testing.expectEqual(original_count, editor.viewLineCount());
    try std.testing.expectEqualStrings("abcd", (try editor.viewLineData(1)).content);
    try std.testing.expectEqual(version, editor.model.getVersionId());
}

test "Editor: viewport reflows wrapping" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var editor = try editor_all.createFromText(allocator, io, "abcdefghij", "test.txt", 11, 5);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    try std.testing.expectEqual(@as(usize, 2), editor.viewLineCount());
    editor.setViewport(20, 5);
    try std.testing.expectEqual(@as(usize, 1), editor.viewLineCount());
}

test "Editor: scrollbar width reserves wrapping and text columns" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var editor = try editor_all.createFromText(allocator, io, "abcdefghijk", "test.txt", 17, 5);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    try std.testing.expectEqual(@as(usize, 1), editor.viewLineCount());
    try std.testing.expectEqual(@as(usize, 11), editor.textAreaWidth());
    try std.testing.expectEqual(@as(usize, 17), editor.textAreaRight());

    editor.setScrollbarWidth(2);
    try std.testing.expectEqual(@as(usize, 2), editor.scrollbar_width);
    try std.testing.expectEqual(@as(usize, 9), editor.textAreaWidth());
    try std.testing.expectEqual(@as(usize, 15), editor.textAreaRight());
    try std.testing.expectEqual(@as(usize, 2), editor.viewLineCount());

    editor.setScrollbarWidth(0);
    try std.testing.expectEqual(@as(usize, 0), editor.scrollbar_width);
    try std.testing.expectEqual(@as(usize, 11), editor.textAreaWidth());
    try std.testing.expectEqual(@as(usize, 1), editor.viewLineCount());
}

test "Editor: scroll height and absolute top line follow the viewport" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var editor = try editor_all.createFromText(
        allocator,
        io,
        "line0\nline1\nline2\nline3\nline4\nline5\nline6\nline7\nline8\nline9\nline10\nline11",
        "test.txt",
        40,
        5,
    );
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    try std.testing.expectEqual(@as(usize, 12), editor.viewLineCount());
    // scrollBeyondLastLine extends the scroll range by the viewport remainder.
    try std.testing.expectEqual(@as(usize, 15), editor.scrollHeight());

    try std.testing.expect(editor.setTopViewLine(99));
    try std.testing.expectEqual(@as(usize, 12), editor.topViewLine());
    try std.testing.expect(editor.setTopViewLine(0));
    try std.testing.expectEqual(@as(usize, 1), editor.topViewLine());
    try std.testing.expect(!editor.setTopViewLine(1));
}

test "Editor: discarding future and removed undo elements releases their memory" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var editor = try editor_all.createFromText(allocator, io, "hello", "test.txt", 40, 8);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    try editor.insertText("a");
    try editor.undo();
    try editor.insertText("b");
    try editor.undo();
    try editor.insertText("c");

    try editor.undo_redo.removeElements(editor.model.uri());
}

test "Editor: random edits release token storage" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const source = @embedFile("../../../../base/common/arrays.zig");

    var editor = try editor_all.createFromText(allocator, io, source, "test.zig", 100, 30);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    var prng = std.Random.DefaultPrng.init(0x1234);
    const random = prng.random();
    var i: usize = 0;
    while (i < 400) : (i += 1) {
        switch (random.uintLessThan(u8, 8)) {
            0 => try editor.insertText("a"),
            1 => try editor.newline(),
            2 => try editor.deleteLeft(),
            3 => try editor.deleteRight(),
            4 => try editor.undo(),
            5 => try editor.redo(),
            6 => try editor.moveDown(false),
            else => try editor.moveUp(false),
        }
    }
}

test "Editor: a closing brace stays on the newly inserted line" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var editor = try editor_all.createFromText(allocator, io, "a\n\n/// comment\n", "test.zig", 80, 20);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    try editor.moveDown(false);
    try editor.insertText("fn hello() {");
    try editor.newline();

    const selection = editor.modelSelection();
    try std.testing.expectEqual(selection.startLineNumber, selection.endLineNumber);
    try std.testing.expectEqual(selection.startColumn, selection.endColumn);

    try editor.insertText("}");

    const line2 = try editor.model.getLineContent(2);
    defer line2.deinit();
    const line3 = try editor.model.getLineContent(3);
    defer line3.deinit();
    const line4 = try editor.model.getLineContent(4);
    defer line4.deinit();
    try std.testing.expectEqualStrings("fn hello() {", line2.items);
    try std.testing.expectEqualStrings("}", line3.items);
    try std.testing.expectEqualStrings("/// comment", line4.items);
}

test "Editor: multi-cursor edit across shifted lines is undoable" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var editor = try editor_all.createFromText(allocator, io, "a\nb\nc\nd", "test.txt", 40, 8);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    // One cursor removes the first line, the other edits the last line. The
    // raw change for the last line is computed after the line count shifted.
    try editor.setSelections(&[_]Selection{
        Selection.init(1, 1, 2, 1),
        Selection.init(4, 2, 4, 2),
    });
    try editor.insertText("X");

    const after = try editor.model.getValue(.LF, false);
    defer after.deinit();
    try std.testing.expectEqualStrings("Xb\nc\ndX", after.items);

    try editor.undo();
    const undone = try editor.model.getValue(.LF, false);
    defer undone.deinit();
    try std.testing.expectEqualStrings("a\nb\nc\nd", undone.items);

    try editor.redo();
    const redone = try editor.model.getValue(.LF, false);
    defer redone.deinit();
    try std.testing.expectEqualStrings("Xb\nc\ndX", redone.items);
}

test "Editor: undo restores cursor state for following edits" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var editor = try editor_all.createFromText(allocator, io, "hello", "test.txt", 40, 5);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    try editor.setCursorPosition(Position.init(1, 6));
    try editor.insertText("X");
    try std.testing.expectEqual(Position.init(1, 7), editor.modelCursorPosition());

    try editor.undo();
    const undone = try editor.model.getValue(.LF, false);
    defer undone.deinit();
    try std.testing.expectEqualStrings("hello", undone.items);
    try std.testing.expectEqual(Position.init(1, 6), editor.modelCursorPosition());

    // The restored selection must be usable by the next edit.
    try editor.insertText("Y");
    const retyped = try editor.model.getValue(.LF, false);
    defer retyped.deinit();
    try std.testing.expectEqualStrings("helloY", retyped.items);
    try std.testing.expectEqual(Position.init(1, 7), editor.modelCursorPosition());
}

test "Editor: undo of grouped typing restores the original text" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var editor = try editor_all.createFromText(allocator, io, "var", "test.txt", 40, 5);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    try editor.insertText(" ");
    try editor.insertText("q");
    try editor.insertText("u");
    try editor.insertText("e");
    try editor.insertText("u");
    try editor.insertText("e");
    try editor.undo();

    const value = try editor.model.getValue(.LF, false);
    defer value.deinit();
    try std.testing.expectEqualStrings("var", value.items);
}

test "Editor: grouped undo restores consecutive edits" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var editor = try editor_all.createFromText(allocator, io, "var queue = ArrayQueue(i32).init();\n", "test.zig", 80, 20);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    const cases = [_][]const u8{ "insert", "deleteLeft", "deleteRight", "replaceThenType" };
    for (cases) |kind| {
        const before = try editor.model.getValue(.LF, false);
        defer before.deinit();
        editor.model.pushStackElement();

        if (std.mem.eql(u8, kind, "insert")) {
            try editor.insertText(" ");
            try editor.insertText("a");
            try editor.insertText("b");
            try editor.insertText("c");
            try editor.insertText("d");
        } else if (std.mem.eql(u8, kind, "deleteLeft")) {
            try editor.moveLineEnd(false);
            try editor.deleteLeft();
            try editor.deleteLeft();
            try editor.deleteLeft();
            try editor.deleteLeft();
            try editor.deleteLeft();
        } else if (std.mem.eql(u8, kind, "deleteRight")) {
            try editor.moveLineStart(false);
            try editor.deleteRight();
            try editor.deleteRight();
            try editor.deleteRight();
            try editor.deleteRight();
            try editor.deleteRight();
        } else {
            try editor.moveLineStart(false);
            try editor.moveRight(true);
            try editor.moveRight(true);
            try editor.moveRight(true);
            try editor.insertText("a");
            try editor.insertText("b");
            try editor.insertText("c");
        }

        const after = try editor.model.getValue(.LF, false);
        defer after.deinit();
        editor.undo() catch {
            std.debug.print("UNDOERR {s}\n", .{kind});
            return error.TestUnexpectedResult;
        };
        const undone = try editor.model.getValue(.LF, false);
        defer undone.deinit();
        if (!std.mem.eql(u8, before.items, undone.items)) {
            std.debug.print("GROUP MISMATCH {s}\nbefore=[{s}]\nafter=[{s}]\nundone=[{s}]\n", .{ kind, before.items, after.items, undone.items });
            return error.TestUnexpectedResult;
        }
        try editor.redo();
    }
}

test "Editor: move and copy lines" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var editor = try editor_all.createFromText(allocator, io, "a\nb\nc", "test.txt", 40, 8);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    _ = try editor.executeShortcutCommand("editor.action.moveLinesDown");
    const moved = try editor.model.getLineContent(1);
    defer moved.deinit();
    try std.testing.expectEqualStrings("b", moved.items);

    var copy_editor = try editor_all.createFromText(allocator, io, "a\nb\nc", "test.txt", 40, 8);
    defer {
        copy_editor.deinit();
        allocator.destroy(copy_editor);
    }
    try copy_editor.moveDown(false);
    _ = try copy_editor.executeShortcutCommand("editor.action.copyLinesUp");
    const copied = try copy_editor.model.getLineContent(2);
    defer copied.deinit();
    try std.testing.expectEqualStrings("b", copied.items);
    const copied2 = try copy_editor.model.getLineContent(3);
    defer copied2.deinit();
    try std.testing.expectEqualStrings("b", copied2.items);
}

test "Editor: line comments toggle back to the original text" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var editor = try editor_all.createFromTextWithLanguageCatalog(allocator, io, "let x = 1;", "test.zig", 40, 8, &test_language_catalog);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    _ = try editor.executeShortcutCommand("editor.action.commentLine");
    const commented = try editor.model.getLineContent(1);
    defer commented.deinit();
    try std.testing.expectEqualStrings("// let x = 1;", commented.items);

    _ = try editor.executeShortcutCommand("editor.action.commentLine");
    const uncommented = try editor.model.getLineContent(1);
    defer uncommented.deinit();
    try std.testing.expectEqualStrings("let x = 1;", uncommented.items);
}

test "Editor: block comment shortcut is language aware" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var editor = try editor_all.createFromTextWithLanguageCatalog(allocator, io, "abc", "test.zig", 40, 8, &test_language_catalog);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    _ = try editor.executeShortcutCommand("editor.action.blockComment");
    try std.testing.expect(std.mem.indexOf(u8, editor.message(), "Block comments are not supported") != null);
}

test "Editor: jump to, select to, and remove matching brackets" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    {
        var editor = try editor_all.createFromText(allocator, io, "(a)", "test.zig", 40, 8);
        defer {
            editor.deinit();
            allocator.destroy(editor);
        }
        _ = try editor.executeShortcutCommand("editor.action.jumpToBracket");
        try std.testing.expectEqual(@as(usize, 3), editor.modelCursorPosition().column);
    }

    {
        var editor = try editor_all.createFromText(allocator, io, "(a)", "test.zig", 40, 8);
        defer {
            editor.deinit();
            allocator.destroy(editor);
        }
        _ = try editor.executeShortcutCommand("editor.action.selectToBracket");
        const selection = editor.modelSelection();
        try std.testing.expectEqual(@as(usize, 1), selection.startColumn);
        try std.testing.expectEqual(@as(usize, 4), selection.endColumn);
    }

    {
        var editor = try editor_all.createFromText(allocator, io, "(a)", "test.zig", 40, 8);
        defer {
            editor.deinit();
            allocator.destroy(editor);
        }
        _ = try editor.executeShortcutCommand("editor.action.removeBrackets");
        const value = try editor.model.getValue(.TextDefined, false);
        defer value.deinit();
        try std.testing.expectEqualStrings("a", value.items);
    }
}

test "Editor: indent and outdent a selected line block" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var editor = try editor_all.createFromText(allocator, io, "a\nb", "test.txt", 40, 8);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    try editor.moveDown(true); // select line 1
    try editor.insertTab();
    const first = try editor.model.getLineContent(1);
    defer first.deinit();
    try std.testing.expectEqualStrings("    a", first.items);
    const second = try editor.model.getLineContent(2);
    defer second.deinit();
    try std.testing.expectEqualStrings("b", second.items);

    try editor.moveUp(false);
    try editor.outdent();
    const unindented = try editor.model.getLineContent(1);
    defer unindented.deinit();
    try std.testing.expectEqualStrings("a", unindented.items);
}

test "Editor: conversion between tab and space indentation" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var editor = try editor_all.createFromText(allocator, io, "\ta", "test.txt", 40, 8);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    _ = try editor.executeShortcutCommand("editor.action.indentationToSpaces");
    const spaces = try editor.model.getLineContent(1);
    defer spaces.deinit();
    try std.testing.expectEqualStrings("    a", spaces.items);

    _ = try editor.executeShortcutCommand("editor.action.indentationToTabs");
    const tabs = try editor.model.getLineContent(1);
    defer tabs.deinit();
    try std.testing.expectEqualStrings("\ta", tabs.items);
}

test "Editor: reindent lines uses language indentation rules" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const RegExp = @import("regexp").RegExp;

    const increase = try RegExp.init("\\{$", .{});
    const decrease = try RegExp.init("^\\s*\\}", .{});
    // The language service owns and frees both regexes on deinit.

    var editor = try editor_all.createFromTextWithLanguageCatalog(allocator, io, "if (a) {\nb\n}", "test.zig", 40, 8, &test_language_catalog);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    var config = language_configuration.empty();
    config.indentationRules = .{
        .decreaseIndentPattern = decrease,
        .increaseIndentPattern = increase,
        .indentNextLinePattern = null,
        .unIndentedLinePattern = null,
    };
    try editor.language_service.registerLanguageConfiguration("zig", config);

    _ = try editor.executeShortcutCommand("editor.action.reindentlines");
    const line2 = try editor.model.getLineContent(2);
    defer line2.deinit();
    try std.testing.expectEqualStrings("    b", line2.items);
}

test "Editor: Enter honors increaseIndentPattern" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const RegExp = @import("regexp").RegExp;

    const increase = try RegExp.init("^\\s*for\\b", .{});
    const decrease = try RegExp.init("^\\s*end\\b", .{});

    var editor = try editor_all.createFromTextWithLanguageCatalog(allocator, io, "for", "test.zig", 40, 8, &test_language_catalog);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    var config = language_configuration.empty();
    config.indentationRules = .{
        .decreaseIndentPattern = decrease,
        .increaseIndentPattern = increase,
        .indentNextLinePattern = null,
        .unIndentedLinePattern = null,
    };
    try editor.language_service.registerLanguageConfiguration("zig", config);

    try editor.setCursorPosition(Position.init(1, 4));
    try editor.newline();

    const line2 = try editor.model.getLineContent(2);
    defer line2.deinit();
    try std.testing.expectEqualStrings("    ", line2.items);
    try std.testing.expectEqual(Position.init(2, 5), editor.modelCursorPosition());
}

test "Editor: JSON Enter indents inside braces" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var editor = try editor_all.createFromTextWithLanguageCatalog(allocator, io, "{\n}", "test.json", 40, 8, &test_language_catalog);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    try editor.setCursorPosition(Position.init(1, 2));
    try editor.newline();

    const line1 = try editor.model.getLineContent(1);
    defer line1.deinit();
    const line2 = try editor.model.getLineContent(2);
    defer line2.deinit();
    const line3 = try editor.model.getLineContent(3);
    defer line3.deinit();
    try std.testing.expectEqualStrings("{", line1.items);
    try std.testing.expectEqualStrings("    ", line2.items);
    try std.testing.expectEqualStrings("}", line3.items);
    try std.testing.expectEqual(Position.init(2, 5), editor.modelCursorPosition());
}

test "Editor: JSON Enter ignores braces inside strings" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var editor = try editor_all.createFromTextWithLanguageCatalog(allocator, io, "\"a {\"", "test.json", 40, 8, &test_language_catalog);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    try editor.setCursorPosition(Position.init(1, 6));
    try editor.newline();

    const line2 = try editor.model.getLineContent(2);
    defer line2.deinit();
    try std.testing.expectEqualStrings("", line2.items);
    try std.testing.expectEqual(Position.init(2, 1), editor.modelCursorPosition());
}

test "Editor: JSON Enter between braces indents and leaves the closing brace" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var editor = try editor_all.createFromTextWithLanguageCatalog(allocator, io, "{}", "test.json", 40, 8, &test_language_catalog);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    try editor.setCursorPosition(Position.init(1, 2));
    try editor.newline();

    const line1 = try editor.model.getLineContent(1);
    defer line1.deinit();
    const line2 = try editor.model.getLineContent(2);
    defer line2.deinit();
    const line3 = try editor.model.getLineContent(3);
    defer line3.deinit();
    try std.testing.expectEqualStrings("{", line1.items);
    try std.testing.expectEqualStrings("    ", line2.items);
    try std.testing.expectEqualStrings("}", line3.items);
    try std.testing.expectEqual(Position.init(2, 5), editor.modelCursorPosition());
}

test "Editor: extension-host newline typing honors JSON indentation" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var editor = try editor_all.createFromTextWithLanguageCatalog(allocator, io, "{\n}", "test.json", 40, 8, &test_language_catalog);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    try editor.setCursorPosition(Position.init(1, 2));
    // `default:type` from the extension host inserts "\n" through typeCharacter.
    try editor.typeCharacter("\n");

    const line2 = try editor.model.getLineContent(2);
    defer line2.deinit();
    try std.testing.expectEqualStrings("    ", line2.items);
    try std.testing.expectEqual(Position.init(2, 5), editor.modelCursorPosition());
}

test "Editor: insertLineAfter honors JSON indentation" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var editor = try editor_all.createFromTextWithLanguageCatalog(allocator, io, "{\n}", "test.json", 40, 8, &test_language_catalog);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    try editor.setCursorPosition(Position.init(1, 1));
    try editor.insertLineAfter();

    const line2 = try editor.model.getLineContent(2);
    defer line2.deinit();
    try std.testing.expectEqualStrings("    ", line2.items);
    try std.testing.expectEqual(Position.init(2, 5), editor.modelCursorPosition());
}

test "Editor: typing a JSON closing brace outdents the line" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var editor = try editor_all.createFromTextWithLanguageCatalog(allocator, io, "{\n    \n}", "test.json", 40, 8, &test_language_catalog);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    try editor.setCursorPosition(Position.init(2, 5));
    try editor.typeCharacter("}");

    const line2 = try editor.model.getLineContent(2);
    defer line2.deinit();
    try std.testing.expectEqualStrings("}", line2.items);
    try std.testing.expectEqual(Position.init(2, 2), editor.modelCursorPosition());
}

test "Editor: add cursor below and edit both lines" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var editor = try editor_all.createFromText(allocator, io, "a\nb", "test.txt", 40, 8);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    _ = try editor.executeShortcutCommand("editor.action.insertCursorBelow");
    try std.testing.expectEqual(@as(usize, 2), editor.cursorCount());

    try editor.insertText("x");
    const first = try editor.model.getLineContent(1);
    defer first.deinit();
    const second = try editor.model.getLineContent(2);
    defer second.deinit();
    try std.testing.expectEqualStrings("xa", first.items);
    try std.testing.expectEqualStrings("xb", second.items);
}

test "Editor: select next occurrence and replace all selections" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var editor = try editor_all.createFromText(allocator, io, "foo foo", "test.txt", 40, 8);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    _ = try editor.executeShortcutCommand("editor.action.selectNextOccurrence");
    _ = try editor.executeShortcutCommand("editor.action.selectNextOccurrence");
    try std.testing.expectEqual(@as(usize, 2), editor.cursorCount());

    try editor.insertText("bar");
    const value = try editor.model.getValue(.TextDefined, false);
    defer value.deinit();
    try std.testing.expectEqualStrings("bar bar", value.items);
}

test "Editor: auto-closes brackets and deletes the pair" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var editor = try editor_all.createFromTextWithLanguageCatalog(allocator, io, "", "test.zig", 40, 8, &test_language_catalog);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    try editor.typeCharacter("(");
    const value = try editor.model.getValue(.TextDefined, false);
    defer value.deinit();
    try std.testing.expectEqualStrings("()", value.items);
    try std.testing.expectEqual(Position.init(1, 2), editor.modelCursorPosition());

    try editor.deleteLeft();
    const after_delete = try editor.model.getValue(.TextDefined, false);
    defer after_delete.deinit();
    try std.testing.expectEqualStrings("", after_delete.items);
    try std.testing.expectEqual(Position.init(1, 1), editor.modelCursorPosition());
}

test "Editor: overtypes an existing closing bracket" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var editor = try editor_all.createFromTextWithLanguageCatalog(allocator, io, "", "test.zig", 40, 8, &test_language_catalog);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    try editor.typeCharacter("(");
    try editor.typeCharacter(")");
    const value = try editor.model.getValue(.TextDefined, false);
    defer value.deinit();
    try std.testing.expectEqualStrings("()", value.items);
    try std.testing.expectEqual(Position.init(1, 3), editor.modelCursorPosition());
}

test "Editor: movement applies to every cursor" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var editor = try editor_all.createFromText(allocator, io, "a\nb", "test.txt", 40, 8);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    _ = try editor.executeShortcutCommand("editor.action.insertCursorBelow");
    try editor.moveRight(false);
    try editor.insertText("x");

    const first = try editor.model.getLineContent(1);
    defer first.deinit();
    const second = try editor.model.getLineContent(2);
    defer second.deinit();
    try std.testing.expectEqualStrings("ax", first.items);
    try std.testing.expectEqualStrings("bx", second.items);
}

test "Editor: word movement applies to every cursor" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var editor = try editor_all.createFromText(allocator, io, "foo bar\nbaz qux", "test.txt", 40, 8);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    _ = try editor.executeShortcutCommand("editor.action.insertCursorBelow");
    try editor.moveWordRight(false);

    const cursors = try editor.viewCursorStates();
    defer allocator.free(cursors);
    try std.testing.expectEqual(@as(usize, 2), cursors.len);
    try std.testing.expectEqual(@as(usize, 5), cursors[0].viewState.position.column);
    try std.testing.expectEqual(@as(usize, 5), cursors[1].viewState.position.column);
}

test "Editor: virtual model resource owns its URI through a shared view" {
    const allocator = std.testing.allocator;
    const query = try allocator.dupe(u8, "ref=HEAD");
    const document = try EditorDocument.createFromText(allocator, std.testing.io, "a.zig", "const a = 1;", .{ .scheme = "git", .path = .{ .raw = "/repo/a.zig" }, .query = .{ .raw = query } });
    allocator.free(query);
    defer document.release();
    const view = try editor_all.createViewFromDocument(document, 40, 8, .{});
    defer {
        view.deinit();
        allocator.destroy(view);
    }
    try std.testing.expectEqual(document.model, view.model);
    try std.testing.expectEqualStrings("git", view.model.uri().scheme);
    try std.testing.expectEqualStrings("ref=HEAD", view.model.uri().query.?.raw);
    try std.testing.expectEqualStrings("/repo/a.zig", view.model.uri().path.raw);
    // Editor-only documents have no workbench catalog and stay plaintext.
    try std.testing.expectEqualStrings("plaintext", view.languageId());
}

test "Editor: applies the workbench language catalog at document creation" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var editor = try editor_all.createFromTextWithLanguageCatalog(allocator, io, "const x = 1;", "test.zig", 40, 8, &test_language_catalog);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    try std.testing.expectEqualStrings("zig", editor.languageId());
    const config = editor.language_service.getLanguageConfiguration("zig") orelse return error.TestUnexpectedResult;
    try std.testing.expect(config.comments != null);
    try std.testing.expectEqualStrings("//", config.comments.?.lineComment.?.comment);
    try std.testing.expect(config.brackets != null);
}

test "editor applies configured files.associations" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var editor = try editor_all.createFromText(allocator, io, "body", "sample.custom", 20, 5);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    try std.testing.expectEqualStrings("plaintext", editor.languageId());

    const associations = [_]languagesAssociations.ILanguageAssociation{
        .{ .id = "zig", .mime = "", .filepattern = "*.custom" },
    };
    try editor.applyFileAssociations(&associations);
    try std.testing.expectEqualStrings("zig", editor.languageId());

    // Clearing the configured associations restores the bundled detection.
    try editor.applyFileAssociations(&.{});
    try std.testing.expectEqualStrings("plaintext", editor.languageId());
}

test "Editor: Alt+F dispatches formatDocument" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromTextWithLanguageCatalog(allocator, io, "{}", "test.json", 40, 8, &test_language_catalog);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    // The workbench owns keybinding resolution; editor tests provide the
    // narrow contract and assert that the resolved action runs on this editor.
    const Dispatch = struct {
        fn dispatch(_: *anyopaque, target: *anyopaque, key: input.KeyEvent) !bool {
            if (!key.mods.alt) return false;
            switch (key.key) {
                .char => |ch| if (ch != 'F') return false,
                else => return false,
            }
            const target_editor: *Editor = @ptrCast(@alignCast(target));
            return target_editor.executeShortcutCommand("editor.action.formatDocument");
        }

        fn lookup(_: *anyopaque, _: Allocator, _: []const u8) !?@import("../../../../base/common/keybindings.zig").ResolvedKeybinding {
            return null;
        }
    };
    var dispatch_context: u8 = 0;
    editor.attachKeybindingDispatch(.{ .context = &dispatch_context, .dispatch = Dispatch.dispatch, .lookup = Dispatch.lookup });
    const event = input.KeyEvent{ .key = .{ .char = 'F' }, .mods = .{ .alt = true } };
    try std.testing.expect(try editor.dispatchShortcut(event));
    try std.testing.expectEqualStrings("No formatter for json files", editor.message());
}

test "Editor: incremental edits do not rebuild the whole wrapping model" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var text: Io.Writer.Allocating = .init(allocator);
    defer text.deinit();
    for (0..100) |i| try text.writer.print("const line_{d} = {d};\n", .{ i, i });

    var editor = try editor_all.createFromText(allocator, io, text.written(), "test.zig", 80, 10);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    try std.testing.expectEqual(@as(usize, 101), editor.model.getLineCount());
    const rebuilds_before = editor.view_lines.rebuildAllCount();
    try editor.insertText("x");
    try std.testing.expectEqual(rebuilds_before, editor.view_lines.rebuildAllCount());

    try editor.insertText("\n");
    try std.testing.expectEqual(rebuilds_before, editor.view_lines.rebuildAllCount());
    try std.testing.expectEqual(@as(usize, 102), editor.model.getLineCount());
    try std.testing.expectEqual(editor.model.getLineCount(), editor.viewLineCount());
}

test "Editor: inline edits do not request a full visible refresh" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var editor = try editor_all.createFromText(allocator, io, "const x = 1;\nconst y = 2;\n", "test.zig", 40, 8);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    editor.ensureTokensVisible();
    try std.testing.expect(!editor.tokens_need_refresh);
    try editor.insertText("z");
    try std.testing.expect(!editor.tokens_need_refresh);
    editor.ensureTokensVisible();
    try std.testing.expect(editor.model.tokenization().hasAccurateTokensForLine(1));
    try std.testing.expect(editor.model.tokenization().hasAccurateTokensForLine(2));
}

test "Editor: forcing accurate tokens does not dirty bracket pairs" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var editor = try editor_all.createFromText(allocator, io, "if (a) {\n  b();\n}\n", "test.zig", 40, 8);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    editor.ensureTokensVisible();
    const pairs = editor.model.bracketPairs();
    try pairs.updateNow();
    try std.testing.expect(!pairs.isDirty());
    editor.model.forceTokenization(1);
    try std.testing.expect(!pairs.isDirty());
}

test "Editor: bracket colorization is enabled by default" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var editor = try editor_all.createFromText(allocator, io, "{\n  x\n}", "test.zig", 40, 8);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    try std.testing.expect(editor.model.getOptions().bracketPairColorizationOptions.enabled);
    try std.testing.expect(!editor.model.getOptions().bracketPairColorizationOptions.independentColorPoolPerBracketType);
    editor.ensureTokensVisible();
    try editor.model.bracketPairs().updateNow();
    const pair = editor.model.bracketPairs().matchBracket(Position.init(1, 1), null);
    try std.testing.expect(pair != null);
    try std.testing.expectEqual(Position.init(3, 1), pair.?[1].getStartPosition());
}

test "Editor: large document builds bracket AST on request" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var text: std.Io.Writer.Allocating = .init(allocator);
    defer text.deinit();
    for (0..600) |i| {
        try text.writer.print("const value_{d} = {{\n}};\n", .{i});
    }
    var editor = try editor_all.createFromText(allocator, io, text.written(), "test.zig", 80, 20);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    const pairs = editor.model.bracketPairs();
    try std.testing.expect(pairs.isDirty());
    var brackets = try pairs.getBracketsInRange(Range.init(1, 1, 1, editor.model.getLineMaxColumn(1)), false);
    defer brackets.deinit(allocator);
    try std.testing.expect(brackets.items.len > 0);
    try std.testing.expect(!pairs.isDirty());
    try std.testing.expect(pairs.hasDocument());
}

test "Editor: AST bracket matching (colorization disabled)" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var editor = try editor_all.createFromText(allocator, io, "(a)", "test.zig", 40, 8);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    disableBracketColorization(editor.model);
    editor.ensureTokensVisible();
    // Match upstream: colorization settings do not switch matching to the
    // legacy fallback scanner.
    try std.testing.expect(!editor.model.bracketPairs().useFallbackMatcher());
    const bracket_pairs = editor.model.bracketPairs();
    const matched = bracket_pairs.matchBracket(Position.init(1, 2), null);
    try std.testing.expect(matched != null);
    try std.testing.expectEqual(@as(usize, 1), matched.?[0].startColumn);
    try std.testing.expectEqual(@as(usize, 3), matched.?[1].startColumn);
    const enclosing = bracket_pairs.findEnclosingBrackets(Position.init(1, 2), null);
    try std.testing.expect(enclosing != null);
    try std.testing.expectEqual(@as(usize, 1), enclosing.?[0].startColumn);

    var multi = try editor_all.createFromText(allocator, io, "if (a) {\n  b();\n}\n", "test.zig", 40, 8);
    defer {
        multi.deinit();
        allocator.destroy(multi);
    }
    disableBracketColorization(multi.model);
    multi.ensureTokensVisible();
    const multi_pairs = multi.model.bracketPairs();
    const braces = multi_pairs.matchBracket(Position.init(1, 8), null).?;
    try std.testing.expectEqual(Position.init(1, 8), braces[0].getStartPosition());
    try std.testing.expectEqual(Position.init(3, 1), braces[1].getStartPosition());
    const outer = multi_pairs.findEnclosingBrackets(Position.init(2, 3), null).?;
    try std.testing.expectEqual(Position.init(1, 8), outer[0].getStartPosition());
    const next = multi_pairs.findNextBracket(Position.init(1, 1)).?;
    try std.testing.expectEqual(@as(usize, 4), next.range.startColumn);
    try std.testing.expectEqualStrings("(", next.bracketText);
    const previous = multi_pairs.findPrevBracket(Position.init(1, 7)).?;
    try std.testing.expectEqual(@as(usize, 6), previous.range.startColumn);
    try std.testing.expectEqualStrings(")", previous.bracketText);

    // Brackets inside strings are ignored by the fallback token filter.
    var stringed = try editor_all.createFromText(allocator, io, "const s = \"{\";", "test.zig", 40, 8);
    defer {
        stringed.deinit();
        allocator.destroy(stringed);
    }
    disableBracketColorization(stringed.model);
    stringed.ensureTokensVisible();
    try std.testing.expect(stringed.model.bracketPairs().matchBracket(Position.init(1, 12), null) == null);
}

test "Editor: plaintext resolves the built-in bracket configuration" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var editor = try editor_all.createFromText(allocator, io, "(a)", "test.txt", 40, 8);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    try editor.model.bracketPairs().updateNow();
    const pair = editor.model.bracketPairs().matchBracket(Position.init(1, 1), null);
    try std.testing.expect(pair != null);
    try std.testing.expectEqual(@as(usize, 1), pair.?[0].startColumn);
    try std.testing.expectEqual(@as(usize, 3), pair.?[1].startColumn);
}

test "Editor: read-only guards, line-number map and gutter width" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(allocator, io, "one\ntwo", "test.txt", 40, 6);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    try std.testing.expect(!editor.isReadOnly());
    editor.setReadOnly(true);
    try std.testing.expect(editor.isReadOnly());
    try std.testing.expectError(error.ReadOnly, editor.insertText("x"));
    try std.testing.expectError(error.ReadOnly, editor.typeCharacter("x"));
    try std.testing.expectError(error.ReadOnly, editor.newline());
    try std.testing.expectError(error.ReadOnly, editor.deleteLeft());
    try std.testing.expectError(error.ReadOnly, editor.deleteRight());
    try std.testing.expectError(error.ReadOnly, editor.undo());
    try std.testing.expectError(error.ReadOnly, editor.redo());
    try std.testing.expectError(error.ReadOnly, editor.insertTab());
    try std.testing.expectError(error.ReadOnly, editor.indentLines());
    try std.testing.expectError(error.ReadOnly, editor.outdentLines());
    try std.testing.expectError(error.ReadOnly, editor.executeShortcutCommand("editor.action.commentLine"));
    try std.testing.expectError(error.ReadOnly, editor.formatDocument());
    try std.testing.expectError(error.ReadOnly, editor.save());
    var value = try editor.model.getValue(.TextDefined, true);
    defer value.deinit();
    try std.testing.expectEqualStrings("one\ntwo", value.items);

    // Navigation and selection still work on a read-only snapshot.
    try editor.moveDown(false);
    try editor.selectAll();

    editor.setReadOnly(false);
    const map = [_]?usize{ 10, null };
    editor.setLineNumberMap(&map);
    try std.testing.expectEqual(@as(?usize, 10), editor.displayLineNumber(1));
    try std.testing.expectEqual(@as(?usize, null), editor.displayLineNumber(2));
    editor.clearLineNumberMap();
    try std.testing.expectEqual(@as(?usize, 2), editor.displayLineNumber(2));

    try std.testing.expectEqual(@as(usize, 6), editor.gutterWidth());
    editor.setLineDecorationsWidth(1);
    try std.testing.expectEqual(@as(usize, 7), editor.gutterWidth());
    try std.testing.expectEqual(@as(usize, 5), editor.foldCellColumn());
    try std.testing.expectEqual(@as(usize, 6), editor.quickDiffCellColumn());
}

test "Editor: gutter follows line-number and folding options" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(allocator, io, "a\nb\nc", "test.txt", 40, 5);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    // Defaults: five number cells and one folding cell.
    try std.testing.expectEqual(@as(usize, 6), editor.gutterWidth());
    try std.testing.expectEqual(@as(usize, 5), editor.gutterNumberWidth());
    try std.testing.expectEqual(@as(usize, 5), editor.foldCellColumn());
    try std.testing.expect(editor.hasFoldControl());

    // `editor.lineNumbers: off` removes the number cells but keeps folding.
    editor.setGutterOptions(false, 5, true);
    try std.testing.expectEqual(@as(usize, 1), editor.gutterWidth());
    try std.testing.expectEqual(@as(usize, 0), editor.gutterNumberWidth());
    try std.testing.expect(editor.hasFoldControl());

    // `editor.lineNumbersMinChars` widens a short line-number column.
    editor.setGutterOptions(true, 3, true);
    try std.testing.expectEqual(@as(usize, 4), editor.gutterWidth());
    try std.testing.expectEqual(@as(usize, 3), editor.gutterNumberWidth());

    // Folding disabled removes the fold cell.
    editor.setGutterOptions(true, 3, false);
    try std.testing.expectEqual(@as(usize, 3), editor.gutterWidth());
    try std.testing.expect(!editor.hasFoldControl());

    editor.setGutterOptions(true, 5, true);
    try std.testing.expectEqual(@as(usize, 6), editor.gutterWidth());
}

test "Editor: API setSelections does not reveal an offscreen selection" {
    const allocator = std.testing.allocator;
    const editor = try editor_all.createFromText(allocator, std.testing.io, "a\nb\nc\nd\ne\nf\ng\nh\ni\nj", "test.txt", 40, 4);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    try std.testing.expect(editor.setTopViewLine(7));
    const before = editor.scrollTop();
    try editor.setSelections(&.{Selection.init(1, 1, 2, 1)});
    try std.testing.expectEqual(Position.init(2, 1), editor.modelCursorPosition());
    try std.testing.expectEqual(before, editor.scrollTop());
}

test "Editor: reveal centers, tops and bottoms a line" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const text =
        "line0\nline1\nline2\nline3\nline4\nline5\nline6\nline7\nline8\nline9\n" ++
        "line10\nline11\nline12\nline13\nline14\nline15\nline16\nline17\nline18\nline19";
    var editor = try editor_all.createFromText(allocator, io, text, "test.txt", 40, 7);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    // textHeight is six rows. Line 10's box middle is 9.5, so the desired
    // zero-based top is floor(9.5 - 3) = 6 (one-based top 7).
    try std.testing.expect(editor.revealLine(10, .Center));
    try std.testing.expectEqual(@as(usize, 7), editor.topViewLine());

    // Top places the line at the first view row.
    try std.testing.expect(editor.revealLine(10, .Top));
    try std.testing.expectEqual(@as(usize, 10), editor.topViewLine());

    // Bottom keeps one row below the revealed line, matching upstream's
    // Simple/Bottom padding.
    try std.testing.expect(editor.revealLine(10, .Bottom));
    try std.testing.expectEqual(@as(usize, 6), editor.topViewLine());

    // A visible line under Default does not move the viewport.
    try std.testing.expect(!editor.revealLine(10, .Simple));
    try std.testing.expectEqual(@as(usize, 6), editor.topViewLine());

    // An off-screen line scrolls minimally, again leaving the padded row.
    try std.testing.expect(editor.setTopViewLine(1));
    try std.testing.expect(editor.revealLine(10, .Simple));
    try std.testing.expectEqual(@as(usize, 6), editor.topViewLine());
}

test "CodeEditorWidget: onDidScrollChange reports viewport scroll changes" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const text =
        "line0\nline1\nline2\nline3\nline4\nline5\nline6\nline7\nline8\nline9\n" ++
        "line10\nline11\nline12\nline13\nline14\nline15\nline16\nline17\nline18\nline19";
    const editor = try editor_all.createFromText(allocator, io, text, "test.txt", 40, 7);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    const Recorder = struct {
        count: usize = 0,
        last: ?common.IScrollEvent = null,

        fn on(event: common.IScrollEvent, self: *@This()) !void {
            self.count += 1;
            self.last = event;
        }
    };
    var recorder: Recorder = .{};
    const subscription = try editor.on_did_scroll_change.listenDisposable(&recorder, Recorder.on);
    defer subscription.dispose();

    try std.testing.expect(editor.setScrollTop(4));
    try std.testing.expectEqual(@as(usize, 1), recorder.count);
    const event = recorder.last.?;
    try std.testing.expect(event.scrollTopChanged);
    try std.testing.expectEqual(@as(f64, 4), event.scrollTop);
    try std.testing.expect(event.scrollHeight >= event.scrollTop + @as(f64, @floatFromInt(editor.textHeight())));

    try std.testing.expect(!editor.setScrollTop(4));
    try std.testing.expectEqual(@as(usize, 1), recorder.count);
}

test "Editor: cursorMove by wrapped line and viewport center" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const text = "one\ntwo\nthree\nfour\nfive\nsix\nseven\neight\nnine\nten";
    var editor = try editor_all.createFromText(allocator, io, text, "test.txt", 40, 7);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    try editor.setCursorPosition(Position.init(2, 1));
    const down = CursorMoveCommands.parse("down", "wrappedLine", false, 1, false).?;
    try std.testing.expect(try editor.cursorMove(down));
    try std.testing.expectEqual(@as(usize, 3), editor.modelCursorPosition().lineNumber);

    const select_down = CursorMoveCommands.parse("down", "line", true, 1, false).?;
    try std.testing.expect(try editor.cursorMove(select_down));
    try std.testing.expect(editor.modelSelection().isEmpty() == false);

    try editor.setCursorPosition(Position.init(1, 1));
    try std.testing.expect(editor.setTopViewLine(5));
    const center = CursorMoveCommands.parse("viewPortCenter", "line", false, 1, false).?;
    try std.testing.expect(try editor.cursorMove(center));
    // Visible model lines are 5..10; the center is line 8.
    try std.testing.expectEqual(@as(usize, 8), editor.modelCursorPosition().lineNumber);
}

test "Editor: one undo group covers an insert session with newlines" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var editor = try editor_all.createFromText(allocator, io, "a", "test.txt", 40, 8);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    try editor.setCursorPosition(Position.init(1, 2));
    editor.beginUndoGroup();
    try editor.insertText("b");
    try editor.newline();
    try editor.insertText("c");
    editor.endUndoGroup();

    var value = try editor.model.getValue(.LF, false);
    defer value.deinit();
    try std.testing.expectEqualStrings("ab\nc", value.items);

    try editor.undo();
    var undone = try editor.model.getValue(.LF, false);
    defer undone.deinit();
    try std.testing.expectEqualStrings("a", undone.items);
    try std.testing.expectEqual(Position.init(1, 2), editor.modelCursorPosition());

    try editor.redo();
    var redone = try editor.model.getValue(.LF, false);
    defer redone.deinit();
    try std.testing.expectEqualStrings("ab\nc", redone.items);
}

test "Editor: logical-line movement preserves the visible column" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var editor = try editor_all.createFromText(allocator, io, "abcdef\nab\nabcdef", "test.txt", 40, 8);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    try editor.setCursorPosition(Position.init(1, 6));
    try editor.moveLogicalLine(true, false, 1);
    try std.testing.expectEqual(Position.init(2, 3), editor.modelCursorPosition());

    try editor.moveLogicalLine(true, false, 1);
    try std.testing.expectEqual(Position.init(3, 6), editor.modelCursorPosition());

    try editor.moveLogicalLine(false, false, 1);
    try std.testing.expectEqual(Position.init(2, 3), editor.modelCursorPosition());
    try editor.moveLogicalLine(false, false, 1);
    try std.testing.expectEqual(Position.init(1, 6), editor.modelCursorPosition());
}

test "Editor: logical-line selection carries the desired column" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var editor = try editor_all.createFromText(allocator, io, "abcdef\nab\nabcdef", "test.txt", 40, 8);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    try editor.setCursorPosition(Position.init(1, 6));
    try editor.moveLogicalLine(true, true, 1);
    const selection = editor.modelSelection();
    try std.testing.expectEqual(Position.init(1, 6), selection.getStartPosition());
    try std.testing.expectEqual(Position.init(2, 3), selection.getEndPosition());
}

test "wrapped view lines retain immutable text through edits and undo" {
    const a = std.testing.allocator;
    const editor = try editor_all.createFromText(a, std.testing.io, "abcdef0123456789\nsecond", "cached.txt", 10, 10);
    defer {
        editor.deinit();
        a.destroy(editor);
    }
    const before = try editor.model.getLineContent(1);
    defer before.deinit();
    try std.testing.expect(!before.isOwned());
    var tokens = try editor.model.tokenization().getLineTokens(1);
    defer tokens.deinit();
    var retained = try tokens.retainForView(a);
    defer retained.deinit();
    try std.testing.expectEqual(before.items.ptr, retained.getLineContent().ptr);
    try editor.insertText("X");
    const after = try editor.model.getLineContent(1);
    defer after.deinit();
    try std.testing.expect(after.items.ptr != before.items.ptr);
    try std.testing.expectEqualStrings("abcdef0123456789", retained.getLineContent());
    try std.testing.expectEqualStrings("Xabcdef0123456789", after.items);
    try editor.undo();
    const undone = try editor.model.getLineContent(1);
    defer undone.deinit();
    try std.testing.expectEqualStrings(before.items, undone.items);
    try std.testing.expectEqualStrings("Xabcdef0123456789", after.items);
}

test "CodeEditorWidget: editor contribution registrations use the upstream phases and survive detachment" {
    const a = std.testing.allocator;
    const editor = try editor_all.createFromText(a, std.testing.io, "abc", "phases.txt", 80, 20);
    defer {
        editor.deinit();
        a.destroy(editor);
    }
    const copy = @import("../../../contrib/dropOrPasteInto/browser/copyPasteController.zig").CopyPasteController;
    const peek = @import("../../../contrib/peekView/browser/peekView.zig").PeekContextController;
    const drop = @import("../../../contrib/dropOrPasteInto/browser/dropIntoEditorController.zig").DropIntoEditorController;
    const menu = @import("../../../contrib/contextmenu/browser/contextmenu.zig").ContextMenuController;
    const definition = @import("../../../contrib/gotoSymbol/browser/link/goToDefinitionAtPosition.zig").GotoDefinitionAtPositionEditorContribution;
    const format = @import("../../../contrib/format/browser/formatActions.zig").FormatOnPaste;
    const indent = @import("../../../contrib/indentation/browser/indentation.zig").AutoIndentOnPaste;
    const selection = @import("../../../contrib/multicursor/browser/multicursor.zig").SelectionHighlighter;
    const marker = @import("../../../contrib/gotoError/browser/markerSelectionStatus.zig").MarkerSelectionStatus;
    const completions = @import("../../../contrib/inlineCompletions/browser/controller/inlineCompletionsController.zig").InlineCompletionsController;
    try std.testing.expect(editor.getInstantiatedContribution(copy) != null);
    try std.testing.expect(editor.getInstantiatedContribution(peek) != null);
    inline for (.{
        @import("../../../contrib/unusualLineTerminators/browser/unusualLineTerminators.zig").UnusualLineTerminatorsDetector,
        @import("../../../contrib/linkedEditing/browser/linkedEditing.zig").LinkedEditingContribution,
        @import("../../../contrib/floatingMenu/browser/floatingMenu.zig").FloatingEditorToolbar,
        @import("../../../contrib/sectionHeaders/browser/sectionHeaders.zig").SectionHeaderDetector,
        @import("../../../contrib/unicodeHighlighter/browser/unicodeHighlighter.zig").UnicodeHighlighter,
        @import("../../../contrib/colorPicker/browser/colorDetector.zig").ColorDetector,
        @import("../../../contrib/colorPicker/browser/standaloneColorPicker/standaloneColorPickerController.zig").StandaloneColorPickerController,
    }) |T| {
        try std.testing.expectEqual(.after_first_render, editor.contributions.pending.get(T.ID).?.instantiation);
        try std.testing.expect(editor.getContribution(T) != null);
    }
    inline for (.{
        @import("../../../contrib/longLinesHelper/browser/longLinesHelper.zig").LongLinesHelper,
        @import("../../../contrib/readOnlyMessage/browser/contribution.zig").ReadOnlyMessageController,
        @import("../../../contrib/middleScroll/browser/middleScrollController.zig").MiddleScrollController,
        @import("../../../contrib/dnd/browser/dnd.zig").DragAndDropController,
        @import("../../../contrib/colorPicker/browser/hoverColorPicker/hoverColorPickerContribution.zig").HoverColorPickerContribution,
    }) |T| {
        try std.testing.expectEqual(.before_first_interaction, editor.contributions.pending.get(T.ID).?.instantiation);
        try std.testing.expect(editor.getContribution(T) != null);
    }
    inline for (.{
        @import("../../../contrib/placeholderText/browser/placeholderTextContribution.zig").PlaceholderTextContribution,
    }) |T| {
        try std.testing.expect(editor.getInstantiatedContribution(T) != null);
        try std.testing.expect(editor.getContribution(T) != null);
    }
    try std.testing.expect(!editor.in_reference_search_editor);
    inline for (.{ drop, menu, definition, format, indent }) |T| try std.testing.expectEqual(.before_first_interaction, editor.contributions.pending.get(T.ID).?.instantiation);
    inline for (.{ selection, marker }) |T| try std.testing.expectEqual(.after_first_render, editor.contributions.pending.get(T.ID).?.instantiation);
    try std.testing.expectEqual(.eventually, editor.contributions.pending.get(completions.ID).?.instantiation);
    editor.onBeforeInteractionEvent();
    inline for (.{ drop, menu, definition, format, indent }) |T| try std.testing.expect(editor.getInstantiatedContribution(T) != null);
    const first = editor.getContribution(completions).?;
    const other = try Editor.createViewFromEditor(editor, 80, 20);
    defer {
        other.deinit();
        a.destroy(other);
    }
    try std.testing.expect(first != other.getContribution(completions).?);
    try editor.setModel(null);
    try std.testing.expect(first == editor.getContribution(completions).?);
}

const PasteOptions = struct {
    key: []const u8,
    value: std.json.Value = .{ .bool = true },
    fn get(ctx: *anyopaque, key: []const u8, _: ?[]const u8, _: ?[]const u8) ?*const std.json.Value {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        return if (std.mem.eql(u8, key, self.key)) &self.value else null;
    }
    fn apply(self: *@This(), editor: *Editor) !void {
        _ = try editor.applyEditorSettings(.{ .context = self, .get_value = get }, editor.languageId(), null);
    }
};

test "CodeEditorWidget: format on paste follows range provider registration and the exact pasted range" {
    const languages = @import("../../../common/languages.zig");
    const Probe = struct {
        range: ?Range = null,
        fn provide(context: *anyopaque, a: Allocator, _: model_module.ITextModel, r: Range, _: languages.FormattingOptions, _: @import("../../../../base/common/cancellation.zig").CancellationToken) ![]const languages.TextEdit {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.range = r;
            const edits = try a.alloc(languages.TextEdit, 1);
            edits[0] = .{ .range = r, .text = "formatted" };
            return edits;
        }
    };
    const a = std.testing.allocator;
    var features = @import("../../../common/services/languageFeaturesService.zig").LanguageFeaturesService.init(a);
    defer features.deinit();
    const editor = try editor_all.createFromText(a, std.testing.io, "!", "test.js", 80, 20);
    defer {
        editor.deinit();
        a.destroy(editor);
    }
    editor.attachLanguageServices(&features, null, null);
    var settings = PasteOptions{ .key = "editor.formatOnPaste" };
    try settings.apply(editor);
    editor.onBeforeInteractionEvent();
    var probe = Probe{};
    const registration = try features.document_range_formatting_edit_provider.register(.{ .language = "*" }, .{ .context = &probe, .provide_document_range_formatting_edits = Probe.provide });
    {
        defer registration.dispose();
        try editor.pasteText("one\ntwo");
        try std.testing.expect(Range.equalsRange(Range.init(1, 1, 2, 4), probe.range));
        const line = try editor.model.getLineContent(1);
        defer line.deinit();
        try std.testing.expectEqualStrings("formatted!", line.items);
    }
    probe.range = null;
    try editor.pasteText("unchanged");
    try std.testing.expect(probe.range == null);
}

test "CodeEditorWidget: auto indent on paste reindents a block and preserves relative indentation" {
    const a = std.testing.allocator;
    const editor = try editor_all.createFromTextWithLanguageCatalog(a, std.testing.io, "{\n\n}", "test.json", 80, 20, &test_language_catalog);
    defer {
        editor.deinit();
        a.destroy(editor);
    }
    var settings = PasteOptions{ .key = "editor.autoIndentOnPaste" };
    try settings.apply(editor);
    try editor.setCursorPosition(Position.init(2, 1));
    try std.testing.expectEqual(.Full, editor.cursor_config.autoIndent);
    try editor.pasteText("\"nested\": {\n    \"number\": 1\n}");
    const first = try editor.model.getLineContent(2);
    defer first.deinit();
    try std.testing.expectEqualStrings("    \"nested\": {", first.items);
    const second = try editor.model.getLineContent(3);
    defer second.deinit();
    try std.testing.expectEqualStrings("        \"number\": 1", second.items);
    try editor.undo();
    const previous = try editor.model.getLineContent(2);
    defer previous.deinit();
    try std.testing.expectEqualStrings("\"nested\": {", previous.items);
}

test "CodeEditorWidget: selection highlighter excludes selections, follows Find and clears on detach" {
    const a = std.testing.allocator;
    const editor = try editor_all.createFromText(a, std.testing.io, "foo Foo foo", "test.txt", 80, 20);
    defer {
        editor.deinit();
        a.destroy(editor);
    }
    const highlighter = editor.getContribution(@import("../../../contrib/multicursor/browser/multicursor.zig").SelectionHighlighter).?;
    const find = editor.getContribution(@import("../../../contrib/find/browser/findController.zig").FindController).?;
    try editor.setSelections(&.{Selection.init(1, 1, 1, 4)});
    {
        const items = try editor.model.getAllDecorations(@intFromPtr(editor), false);
        defer a.free(items);
        var visible_count: usize = 0;
        var first_decoration: ?model_module.ModelDecoration = null;
        for (items) |item| {
            if (isTrackedRangeDecoration(item)) continue;
            if (first_decoration == null) first_decoration = item;
            visible_count += 1;
        }
        try std.testing.expectEqual(@as(usize, 2), visible_count);
        try std.testing.expectEqual(@as(usize, 5), first_decoration.?.range.startColumn);
        const split = try Editor.createViewFromEditor(editor, 80, 20);
        defer {
            split.deinit();
            a.destroy(split);
        }
        try std.testing.expect(first_decoration.?.visibleTo(@intFromPtr(editor)));
        try std.testing.expect(!first_decoration.?.visibleTo(@intFromPtr(split)));
    }
    find.state.change(.{ .search_string = "foo", .is_revealed = true }, false, false);
    try std.testing.expect(highlighter.state == null);
    find.state.change(.{ .match_case = true }, false, false);
    find.state.change(.{ .is_revealed = false }, false, false);
    try std.testing.expectEqual(@as(usize, 2), highlighter.state.?.matches.items.len);
    try editor.setModel(null);
    try std.testing.expect(highlighter.state == null);
}

test "CodeEditorWidget: selection diagnostics tracks marker changes, severity, cursor and service removal" {
    const markers = @import("../../../../platform/markers/common/markers.zig");
    const a = std.testing.allocator;
    var service = @import("../../../../platform/markers/common/markerService.zig").MarkerService.init(a);
    defer service.deinit();
    const editor = try editor_all.createFromText(a, std.testing.io, "abc def", "test.txt", 80, 20);
    defer {
        editor.deinit();
        a.destroy(editor);
    }
    var resource = try markers.Resource.fromUri(a, editor.model.uri());
    defer resource.deinit(a);
    _ = editor.getContribution(@import("../../../contrib/gotoError/browser/markerSelectionStatus.zig").MarkerSelectionStatus).?;
    editor.attachLanguageServices(null, &service, null);
    try editor.setCursorPosition(Position.init(1, 2));
    try service.changeOne("test", resource, &.{.{ .severity = markers.MarkerSeverity.Hint, .message = "hint", .end_column = 4 }}, null);
    try std.testing.expect(!editor.selection_has_diagnostics);
    try service.changeOne("test", resource, &.{.{ .severity = markers.MarkerSeverity.Info, .message = "info", .end_column = 4 }}, null);
    try std.testing.expect(editor.selection_has_diagnostics);
    try editor.setCursorPosition(Position.init(1, 6));
    try std.testing.expect(!editor.selection_has_diagnostics);
    try editor.setSelections(&.{Selection.init(1, 2, 1, 7)});
    try std.testing.expect(editor.selection_has_diagnostics);
    editor.attachLanguageServices(null, null, null);
    try std.testing.expect(!editor.selection_has_diagnostics);
}

test "CodeEditorWidget: inline completions debounce typing and paste and cancel on blur or model switch" {
    const Inline = @import("../../../contrib/inlineCompletions/browser/controller/inlineCompletionsController.zig").InlineCompletionsController;
    const Probe = struct {
        calls: usize = 0,
        pending: bool = false,
        enabled: bool = true,
        detached: bool = false,
        fn from(ctx: *anyopaque) *@This() {
            return @ptrCast(@alignCast(ctx));
        }
        fn isEnabled(ctx: *anyopaque) bool {
            return from(ctx).enabled;
        }
        fn request(ctx: *anyopaque, _: i64) !void {
            from(ctx).calls += 1;
            from(ctx).pending = true;
        }
        fn cancel(ctx: *anyopaque, _: bool) void {
            from(ctx).pending = false;
        }
        fn accepted(_: *anyopaque) !void {}
        fn refresh(_: *anyopaque) void {}
        fn detach(ctx: *anyopaque) void {
            from(ctx).detached = true;
        }
    };
    const a = std.testing.allocator;
    var probe = Probe{};
    var queue = @import("../../../../base/common/windowDispatch.zig").Queue{ .io = std.testing.io };
    const editor = try editor_all.createFromText(a, std.testing.io, "", "inline.txt", 80, 20);
    defer {
        editor.deinit();
        a.destroy(editor);
    }
    const ctrl = editor.getContribution(Inline).?;
    ctrl.bind(.{ .context = &probe, .window = &queue, .enabled = Probe.isEnabled, .request = Probe.request, .cancel = Probe.cancel, .accepted = Probe.accepted, .refresh = Probe.refresh, .detach = Probe.detach });
    editor.setViewFocus(true);
    try editor.typeCharacter("x");
    const due = ctrl.edit_task.at.?;
    _ = queue.dispatch(due);
    _ = queue.dispatch(due + 199);
    try std.testing.expectEqual(@as(usize, 0), probe.calls);
    _ = queue.dispatch(due + 200);
    try std.testing.expectEqual(@as(usize, 1), probe.calls);
    try std.testing.expect(probe.pending);
    editor.setViewFocus(false);
    try std.testing.expect(!probe.pending);

    // Another control can hold focus even when the pane remains active.
    // A programmatic edit must not request a completion from that pane.
    try editor.insertText("background");
    try std.testing.expect(ctrl.edit_task.at == null);
    try std.testing.expectEqual(@as(usize, 1), probe.calls);
    try std.testing.expect(!probe.pending);
    editor.setViewFocus(true);
    try editor.pasteText("xyz");
    const pasted = ctrl.edit_task.at.?;
    _ = queue.dispatch(pasted);
    _ = queue.dispatch(pasted + 200);
    try std.testing.expectEqual(@as(usize, 2), probe.calls);
    try std.testing.expect(!ctrl.request_edits);
    try editor.setModel(null);
    try std.testing.expect(!probe.pending);
    ctrl.unbind();
    try std.testing.expect(probe.detached);
    try std.testing.expect(queue.scheduled.first == null);
}

test "CodeEditorWidget: definition gesture decorates the provider origin range until modifier release" {
    const languages = @import("../../../common/languages.zig");
    const Provider = struct {
        fn find(ctx: *anyopaque, a: Allocator, _: model_module.ITextModel, _: Position, _: @import("../../../../base/common/cancellation.zig").CancellationToken) ![]languages.LocationLink {
            const count: *usize = @ptrCast(@alignCast(ctx));
            count.* += 1;
            const result = try a.alloc(languages.LocationLink, 1);
            const target = Range.init(1, 1, 1, 4);
            result[0] = .{ .uri = try a.dupe(u8, "file:///test.txt"), .range = target, .target_selection_range = target, .origin_selection_range = Range.init(1, 2, 1, 4) };
            return result;
        }
    };
    const a = std.testing.allocator;
    var features = @import("../../../common/services/languageFeaturesService.zig").LanguageFeaturesService.init(a);
    defer features.deinit();
    var calls: usize = 0;
    const reg = try features.definition_provider.register(.{ .language = "*" }, .{ .context = &calls, .provide_definition = Provider.find });
    defer reg.dispose();
    const editor = try editor_all.createFromText(a, std.testing.io, "foo bar", "test.txt", 80, 20);
    defer {
        editor.deinit();
        a.destroy(editor);
    }
    editor.attachLanguageServices(&features, null, null);
    editor.onBeforeInteractionEvent();
    const ctrl = editor.getInstantiatedContribution(@import("../../../contrib/gotoSymbol/browser/link/goToDefinitionAtPosition.zig").GotoDefinitionAtPositionEditorContribution).?;
    var move = @import("ui").MouseEvent{ .kind = .move, .mods = .{ .ctrl = true } };
    const event = @import("../../../browser/editorBrowser.zig").EditorMouseEvent{ .event = &move, .target = .{ .type = .content_text, .position = Position.init(1, 2) } };
    try editor.on_did_mouse_event.fire(event);
    try editor.on_did_mouse_event.fire(event);
    try std.testing.expectEqual(@as(usize, 1), calls);
    try std.testing.expect(Range.equalsRange(ctrl.link_decorations.getRange(0), Range.init(1, 2, 1, 4)));
    move.mods.ctrl = false;
    try editor.on_did_mouse_event.fire(event);
    try std.testing.expect(ctrl.link_decorations.getRange(0) == null);
}

test "CodeEditorWidget: placeholder, long line click, middle button and read-only message use editor events" {
    const a = std.testing.allocator;
    const editor = try editor_all.createFromText(a, std.testing.io, "", "message.txt", 80, 20);
    defer {
        editor.deinit();
        a.destroy(editor);
    }
    const view = try @import("../../../standalone/browser/terminalEditorView.zig").View.createHandle(a, editor);
    defer view.deinit();
    const binding = @import("../../../browser/widget/codeEditor/terminalEditorView.zig").ViewBinding;
    try binding.setView(editor, view);
    defer binding.setView(editor, null) catch unreachable;
    editor.onBeforeInteractionEvent();
    const placeholder = editor.getContribution(@import("../../../contrib/placeholderText/browser/placeholderTextContribution.zig").PlaceholderTextContribution).?;
    try editor.updateOption(.placeholder, "Type here");
    try std.testing.expect(placeholder.visible);
    try view.refresh();
    try editor.insertText("abcdef");
    try std.testing.expect(!placeholder.visible);
    try editor.updateOption(.stopRenderingLineAfter, 3);
    var mouse = @import("ui").MouseEvent{ .kind = .down, .button = .left };
    try editor.on_did_mouse_event.fire(.{ .target = .{ .type = .content_text, .position = .init(1, 3) }, .event = &mouse });
    try std.testing.expectEqual(-1, editor.contribution_options.stop_rendering_line_after);
    try editor.updateOption(.scrollOnMiddleClick, true);
    const middle = editor.getContribution(@import("../../../contrib/middleScroll/browser/middleScrollController.zig").MiddleScrollController).?;
    mouse = .{ .kind = .down, .button = .middle, .x = 3, .y = 4 };
    try editor.on_did_mouse_event.fire(.{ .target = .{}, .event = &mouse });
    try std.testing.expect(mouse.default_prevented and middle.origin.?.top == 4);
    try editor.updateOption(.scrollOnMiddleClick, false);
    try std.testing.expect(middle.origin == null);
    editor.setReadOnly(true);
    try editor.updateOption(.readOnlyMessage, "Locked");
    try std.testing.expectError(error.ReadOnly, editor.insertText("a"));
    const msg = editor.getContribution(@import("../../../contrib/message/browser/messageController.zig").MessageController).?;
    try std.testing.expectEqualStrings("Locked", msg.message.?);
    const line = try editor.model.getLineContent(1);
    defer line.deinit();
    try std.testing.expectEqualStrings("abcdef", line.items);
}
test "CodeEditorWidget: unusual line terminators respect off, auto, read-only and undo" {
    const a = std.testing.allocator;
    const original = "a\u{2028}b\u{2029}c";
    const editor = try editor_all.createFromText(a, std.testing.io, original, "separators.txt", 80, 20);
    defer {
        editor.deinit();
        a.destroy(editor);
    }
    _ = editor.getContribution(@import("../../../contrib/unusualLineTerminators/browser/unusualLineTerminators.zig").UnusualLineTerminatorsDetector).?;
    try editor.updateOption(.unusualLineTerminators, .off);
    editor.setReadOnly(true);
    try editor.updateOption(.unusualLineTerminators, .auto);
    try std.testing.expect(editor.model.mightContainUnusualLineTerminators());
    editor.setReadOnly(false);
    try editor.updateOption(.unusualLineTerminators, .off);
    try editor.updateOption(.unusualLineTerminators, .auto);
    const cleaned = try editor.model.getValue(null, false);
    defer cleaned.deinit();
    try std.testing.expectEqualStrings("abc", cleaned.items);
    try editor.undo();
    const restored = try editor.model.getValue(null, false);
    defer restored.deinit();
    try std.testing.expectEqualStrings(original, restored.items);
}
test "CodeEditorWidget: unicode and minimap decorators are scoped to the attached model" {
    const a = std.testing.allocator;
    const editor = try editor_all.createFromText(a, std.testing.io, "a\u{200B}b", "unicode.txt", 80, 20);
    defer {
        editor.deinit();
        a.destroy(editor);
    }
    const unicode = editor.getContribution(@import("../../../contrib/unicodeHighlighter/browser/unicodeHighlighter.zig").UnicodeHighlighter).?;
    try std.testing.expectEqual(1, unicode.ids.len);
    try std.testing.expectEqual(2, editor.model.getDecorationRange(unicode.ids[0]).?.startColumn);
    const section = editor.getContribution(@import("../../../contrib/sectionHeaders/browser/sectionHeaders.zig").SectionHeaderDetector).?;
    try section.updateDecorations(&.{.{ .range = .init(1, 1, 1, 2), .text = "Header", .hasSeparatorLine = true, .shouldBeInComments = false }});
    const opts = editor.model.getDecorationOptions(section.ids[0]).?.minimap.?;
    try std.testing.expectEqual(.Underlined, opts.sectionHeaderStyle);
    try std.testing.expectEqualStrings("Header", opts.sectionHeaderText.?);
    try editor.setModel(null);
    try std.testing.expectEqual(0, section.ids.len);
    try std.testing.expectEqual(0, unicode.ids.len);
}
test "CodeEditorWidget: drag and drop moves and copies a UTF-8 selection as one undo step" {
    const a = std.testing.allocator;
    for ([_]bool{ false, true }) |copy| {
        const editor = try editor_all.createFromText(a, std.testing.io, "abéde", "drag.txt", 80, 20);
        defer {
            editor.deinit();
            a.destroy(editor);
        }
        try editor.setSelection(.init(1, 2, 1, 5));
        var command = @import("../../../contrib/dnd/browser/dragAndDropCommand.zig").DragAndDropCommand{ .selection = editor.getSelection(), .target_position = .init(1, 7), .copy = copy };
        try editor.executeCommand(command.interface());
        const moved = try editor.model.getValue(null, false);
        defer moved.deinit();
        try std.testing.expectEqualStrings(if (copy) "abédebé" else "adebé", moved.items);
        try std.testing.expectEqual(if (copy) @as(usize, 7) else 4, editor.getSelection().startColumn);
        try editor.undo();
        const restored = try editor.model.getValue(null, false);
        defer restored.deinit();
        try std.testing.expectEqualStrings("abéde", restored.items);
    }
}
test "CodeEditorWidget: multiline drag computes wraps at the post-edit line before cursor reveal" {
    const a = std.testing.allocator;
    const original = "abc\nxZ\nQrst\n123456789";
    const editor = try editor_all.createFromText(a, std.testing.io, original, "move.txt", 40, 10);
    defer {
        editor.deinit();
        a.destroy(editor);
    }
    editor.setWordWrapOptions(.word_wrap_column, 4, .None, false);
    const rebuilds = editor.view_lines.rebuildAllCount();
    try editor.setSelection(.init(1, 2, 2, 2));
    var command = @import("../../../contrib/dnd/browser/dragAndDropCommand.zig").DragAndDropCommand{
        .selection = editor.getSelection(),
        .target_position = .init(3, 4),
        .copy = false,
    };
    try editor.executeCommand(command.interface());
    try std.testing.expectEqual(Selection.init(2, 4, 3, 2), editor.getSelection());
    const expected = [_][]const u8{ "aZ", "Qrsb", "c", "xt", "1234", "5678", "9" };
    try std.testing.expectEqual(expected.len, editor.view_lines.getViewLineCount());
    for (expected, 1..) |row, i| try std.testing.expectEqualStrings(row, (try editor.viewLineData(i)).content);
    try std.testing.expectEqual(rebuilds, editor.view_lines.rebuildAllCount());
    try editor.undo();
    const restored = try editor.model.getValue(null, false);
    defer restored.deinit();
    try std.testing.expectEqualStrings(original, restored.items);
    try std.testing.expectEqualStrings("Qrst", (try editor.viewLineData(3)).content);
}

test "CodeEditorWidget: wrapped projections update before deferred content events merge" {
    const a = std.testing.allocator;
    const editor = try editor_all.createFromText(a, std.testing.io, "abc\nxy", "move.txt", 40, 10);
    defer {
        editor.deinit();
        a.destroy(editor);
    }
    editor.setWordWrapOptions(.word_wrap_column, 4, .None, false);
    {
        editor.model._eventEmitter.beginDeferredEmit();
        defer editor.model._eventEmitter.endDeferredEmit(null);
        var first = [_]model_module.IdentifiedSingleEditOperation{.init(.init(2, 3, 2, 3), strings.String.initBorrowed("1234"))};
        _ = try editor.model.applyEdits(&first, false);
        try std.testing.expectEqual(3, editor.view_lines.getViewLineCount());
        var second = [_]model_module.IdentifiedSingleEditOperation{.init(.init(1, 4, 1, 4), strings.String.initBorrowed("\nz"))};
        _ = try editor.model.applyEdits(&second, false);
        try std.testing.expectEqual(4, editor.view_lines.getViewLineCount());
    }
    try std.testing.expectEqualStrings("xy12", (try editor.viewLineData(3)).content);
    try std.testing.expectEqualStrings("34", (try editor.viewLineData(4)).content);
}

test "CodeEditorWidget: a mounted view paints the owning window and reuses its document across repaints" {
    const a = std.testing.allocator;
    const ui = @import("ui");
    var window = try ui.Window.init(a, .{ .cols = 64, .rows = 16 });
    defer window.deinit();
    const doc = window.document();
    try @import("../../../browser/editorCss.zig").register(doc);
    try @import("../../../contrib/editorContribCss.zig").register(doc);
    const root = try doc.createElement(.div);
    doc.setRoot(root);
    const pane = try doc.createElement(.div);
    const mount_x: usize = 5;
    const mount_y: usize = 3;
    try pane.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = @floatFromInt(mount_x) },
        .top = .{ .cells = @floatFromInt(mount_y) },
        .width = .{ .cells = 50 },
        .height = .{ .cells = 10 },
    });
    _ = try root.appendChild(pane);

    const editor = try editor_all.createFromText(a, std.testing.io, "alpha\nbeta", "mounted.txt", 50, 10);
    defer {
        editor.deinit();
        a.destroy(editor);
    }
    const NativeView = @import("../../../standalone/browser/terminalEditorView.zig").View;
    const view = try NativeView.createHandle(a, editor);
    defer view.deinit();
    const binding = @import("../../../browser/widget/codeEditor/terminalEditorView.zig").ViewBinding;
    try binding.setView(editor, view);
    defer binding.setView(editor, null) catch unreachable;

    try view.mountInto(pane, mount_x, mount_y, 0);
    _ = view.setFocused(true);
    try view.refresh();
    try window.paintFrame();
    const context = view.surfaceContext();
    try std.testing.expectEqual(&window, context.surface);
    try std.testing.expectEqual(mount_x, context.x);
    try std.testing.expectEqual(mount_y, context.y);
    const native = NativeView.nativeView(view);
    try std.testing.expect(!native.owns_surface);
    try std.testing.expectEqual(doc, native.root_node.?.ownerDocument());
    const first = try window.grid().rowText(a, mount_y);
    defer a.free(first);
    try std.testing.expect(std.mem.indexOf(u8, first, "alpha") != null);
    const presentation = native.cursorPresentation() orelse return error.MissingEditorCaret;
    const caret = window.textCursor() orelse return error.MissingWindowCaret;
    try std.testing.expectEqual(native.root_node.?, doc.text_cursor.?.owner);
    try std.testing.expectEqual(presentation.cell.row + mount_y, caret.row);
    try std.testing.expectEqual(presentation.cell.col + mount_x, caret.col);
    try std.testing.expectEqual(presentation.shape, caret.shape);
    try std.testing.expectEqual(presentation.blinking, caret.blinking);

    try editor.insertText("changed ");
    try view.refresh();
    try window.paintFrame();
    const later = try window.grid().rowText(a, mount_y);
    defer a.free(later);
    try std.testing.expect(std.mem.indexOf(u8, later, "changed alpha") != null);
    try std.testing.expectEqual(caret.col + "changed ".len, window.textCursor().?.col);
    _ = view.setFocused(false);
    try std.testing.expect(doc.text_cursor == null);
    try window.paintFrame();
    try std.testing.expect(window.textCursor() == null);
    try std.testing.expectEqual(&window, view.surfaceContext().surface);
    try std.testing.expect(!native.owns_surface);
}
