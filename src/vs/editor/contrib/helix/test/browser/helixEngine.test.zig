// Native Helix engine tests.
const std = @import("std");
const ui = @import("ui");
const Editor = @import("../../../../browser/widget/codeEditor/codeEditorWidgetTerminal.zig").Editor;
const HelixEngine = @import("../../browser/helixEngine.zig").HelixEngine;
const Mode = @import("../../browser/helixEngine.zig").Mode;
const Position = @import("../../../../common/core/position.zig").Position;
const Range = @import("../../../../common/core/range.zig").Range;
const Selection = @import("../../../../common/core/selection.zig").Selection;
const editorBrowser = @import("../../../../browser/editorBrowser.zig");

const Harness = @import("./helixTestHarness.zig").Harness;

test "Helix: pointer reset preserves a scrolled wrapped viewport" {
    const h = try Harness.initWithSize(std.testing.allocator, "first line with a long text that wraps around the viewport repeatedly\n" ++
        "second line\nthird line\nfourth line\nfifth line\nsixth line\nseventh line\neighth line\nninth line\ntenth line\n", 30, 5);
    defer h.deinit();
    h.editor.setWordWrapOverride(.on);
    // A mouse click or API navigation can change the selection after the last
    // Helix key. Wheel scrolling deliberately leaves the caret off-screen.
    try h.editor.setPosition(Position.init(2, 2));
    _ = h.editor.setTopViewLine(h.editor.viewLineCount());
    const before = h.editor.scrollTop();
    try std.testing.expect(before > 0);
    // The app invokes this on mouse-down, before hit testing the editor.
    h.engine.resetInteractionState();
    try std.testing.expectEqual(Position.init(2, 2), h.editor.modelCursorPosition());
    try std.testing.expectEqual(before, h.editor.scrollTop());
}

test "Helix: insert, escape, undo and redo" {
    const h = try Harness.init(std.testing.allocator, "hello");
    defer h.deinit();

    try h.sendChar('i');
    try h.sendText("abc");
    try h.send(.escape);
    try h.expectValue("abchello");

    try h.sendChar('u');
    try h.expectValue("hello");

    try h.sendChar('U');
    try h.expectValue("abchello");
}

test "Helix: bare cursor d deletes one character" {
    const h = try Harness.init(std.testing.allocator, "abc");
    defer h.deinit();

    try h.sendChar('d');
    try h.expectValue("bc");
    try h.sendChar('u');
    try h.expectValue("abc");
}

test "Helix: w selects a word and d deletes it" {
    const h = try Harness.init(std.testing.allocator, "hello world");
    defer h.deinit();

    try h.sendChar('w');
    try h.sendChar('d');
    try h.expectValue("world");

    try h.sendChar('u');
    try h.expectValue("hello world");
}

test "Helix: x selects a line and d deletes it" {
    const h = try Harness.init(std.testing.allocator, "one\ntwo");
    defer h.deinit();

    try h.sendChar('x');
    try h.sendChar('d');
    try h.expectValue("two");

    try h.sendChar('u');
    try h.expectValue("one\ntwo");
}

test "Helix: select mode extends the selection" {
    const h = try Harness.init(std.testing.allocator, "hello");
    defer h.deinit();

    try h.sendChar('v');
    try h.sendChar('l');
    try h.sendChar('l');
    try h.sendChar('d');
    // The initial one-grapheme normal-mode selection plus two selects covers
    // "hel" (Helix selections are ranges, not point cursors).
    try h.expectValue("lo");
}

test "Helix: character find and till include the block cursor" {
    // Helix commands.rs uses Range::point(range.cursor()).put_cursor for
    // normal-mode character motions. The head itself is exclusive.
    const cases = [_]struct {
        keys: []const u8,
        anchor: usize,
        head: usize,
        cursor: usize,
    }{
        .{ .keys = "tX", .anchor = 1, .head = 4, .cursor = 3 },
        .{ .keys = "fX", .anchor = 1, .head = 5, .cursor = 4 },
        .{ .keys = "2tX", .anchor = 1, .head = 8, .cursor = 7 },
        .{ .keys = "ltX", .anchor = 2, .head = 4, .cursor = 3 },
        .{ .keys = "lltX", .anchor = 3, .head = 8, .cursor = 7 },
        .{ .keys = "lllTa", .anchor = 5, .head = 2, .cursor = 2 },
        .{ .keys = "lllFa", .anchor = 5, .head = 1, .cursor = 1 },
        .{ .keys = "vtX", .anchor = 1, .head = 4, .cursor = 3 },
        .{ .keys = "tx", .anchor = 1, .head = 2, .cursor = 1 },
        .{ .keys = "llfX", .anchor = 3, .head = 5, .cursor = 4 },
    };
    for (cases) |case| {
        const h = try Harness.init(std.testing.allocator, "abcXdefXghi\n");
        defer h.deinit();
        for (case.keys) |key| try h.sendChar(key);
        try std.testing.expectEqual(Selection.init(1, case.anchor, 1, case.head), h.primarySelection());
        try std.testing.expectEqual(Position.init(1, case.cursor), h.cursor());
        try std.testing.expectEqual(Position.init(1, case.cursor), h.editor.modelCursorPosition());
    }
}

test "Helix: percent selects the whole file" {
    const h = try Harness.init(std.testing.allocator, "abc\ndef");
    defer h.deinit();

    try h.sendChar('%');
    try h.sendChar('d');
    try h.expectValue("");
    try h.sendChar('u');
    try h.expectValue("abc\ndef");
}

test "Helix: c changes the selection in one undo group" {
    const h = try Harness.init(std.testing.allocator, "hello world");
    defer h.deinit();

    try h.sendChar('w');
    try h.sendChar('c');
    try h.sendText("X");
    try h.send(.escape);
    try h.expectValue("Xworld");

    try h.sendChar('u');
    try h.expectValue("hello world");
}

test "Helix: y and p use the unnamed register" {
    const h = try Harness.init(std.testing.allocator, "abc");
    defer h.deinit();

    try h.sendChar('y');
    try h.sendChar('l');
    try h.sendChar('p');
    try h.expectValue("abac");
}

test "Helix: named registers" {
    const h = try Harness.init(std.testing.allocator, "abc");
    defer h.deinit();

    try h.sendChar('"');
    try h.sendChar('a');
    try h.sendChar('y');
    try h.sendChar('l');
    try h.sendChar('"');
    try h.sendChar('a');
    try h.sendChar('p');
    try h.expectValue("abac");
}

test "Helix: + and * yank to the system clipboard" {
    const h = try Harness.init(std.testing.allocator, "one\ntwo");
    defer h.deinit();

    try h.sendChar('"');
    try h.sendChar('+');
    try h.sendChar('y');
    try h.sendChar('l');
    try std.testing.expectEqualStrings("o", h.clipboard.value());

    // A line selection keeps its trailing line break, like upstream's
    // `Registers::write` for clipboard registers.
    try h.sendChar('x');
    try h.sendChar('"');
    try h.sendChar('+');
    try h.sendChar('y');
    try std.testing.expectEqualStrings("one\n", h.clipboard.value());

    try h.sendChar('"');
    try h.sendChar('*');
    try h.sendChar('y');
    try std.testing.expectEqualStrings("one\n", h.clipboard.value());
}

test "Helix: +p reads the system clipboard" {
    const h = try Harness.init(std.testing.allocator, "abc");
    defer h.deinit();

    try h.clipboard.set("xyz");
    try h.sendChar('"');
    try h.sendChar('+');
    try h.sendChar('p');
    try h.expectValue("axyzbc");
}

test "Helix: +p reuses yanked fragments only while the clipboard matches" {
    const h = try Harness.init(std.testing.allocator, "abc");
    defer h.deinit();

    try h.sendChar('"');
    try h.sendChar('+');
    try h.sendChar('y');
    try h.sendChar('l');
    try std.testing.expectEqualStrings("a", h.clipboard.value());

    // An external copy replaces the saved fragment.
    try h.clipboard.set("ZZ");
    try h.sendChar('"');
    try h.sendChar('+');
    try h.sendChar('p');
    try h.expectValue("abZZc");
}

test "Helix: +p reuses the fragments of a matching multi-selection yank" {
    const h = try Harness.init(std.testing.allocator, "foo foo");
    defer h.deinit();

    try h.sendChar('%');
    try h.sendChar('s');
    try h.sendText("foo");
    try h.send(.enter);
    try std.testing.expectEqual(@as(usize, 2), try h.selectionCount());

    try h.sendChar('"');
    try h.sendChar('+');
    try h.sendChar('y');
    try std.testing.expectEqualStrings("foo\nfoo", h.clipboard.value());

    try h.sendChar('"');
    try h.sendChar('+');
    try h.sendChar('p');
    try h.expectValue("foofoo foofoo");
}

test "Helix: multi-selection regex change and keep primary" {
    const h = try Harness.init(std.testing.allocator, "foo bar foo");
    defer h.deinit();

    try h.sendChar('%');
    try h.sendChar('s');
    try h.sendText("foo");
    try h.send(.enter);
    try std.testing.expectEqual(@as(usize, 2), try h.selectionCount());

    try h.sendChar('c');
    try h.sendText("X");
    try h.send(.escape);
    try h.expectValue("X bar X");
    try std.testing.expectEqual(@as(usize, 2), try h.selectionCount());

    try h.sendChar(',');
    try std.testing.expectEqual(@as(usize, 1), try h.selectionCount());
}

test "Helix: search and n/N move through matches" {
    const h = try Harness.init(std.testing.allocator, "foo foo foo");
    defer h.deinit();

    try h.sendChar('/');
    try h.sendText("foo");
    try h.send(.enter);
    try std.testing.expectEqual(@as(usize, 1), (try h.firstSelection()).startColumn);

    try h.sendChar('n');
    try std.testing.expectEqual(@as(usize, 5), (try h.firstSelection()).startColumn);
    try h.sendChar('n');
    try std.testing.expectEqual(@as(usize, 9), (try h.firstSelection()).startColumn);
    try h.sendChar('N');
    try std.testing.expectEqual(@as(usize, 5), (try h.firstSelection()).startColumn);
}

test "Helix: incremental search previews the match and Escape restores selections" {
    const h = try Harness.init(std.testing.allocator, "foo bar foo");
    defer h.deinit();

    try h.sendChar('/');
    try h.sendText("bar");
    try std.testing.expectEqual(@as(usize, 5), (try h.firstSelection()).startColumn);
    try std.testing.expectEqual(@as(usize, 8), (try h.firstSelection()).endColumn);
    try std.testing.expectEqual(@as(usize, 1), h.highlightCount());
    try std.testing.expectEqual(Range.init(1, 5, 1, 8), h.currentHighlight().?);

    try h.send(.escape);
    try std.testing.expectEqual(@as(usize, 1), (try h.firstSelection()).startColumn);
    try std.testing.expectEqual(@as(usize, 1), (try h.firstSelection()).endColumn);
    try std.testing.expectEqual(@as(usize, 0), h.highlightCount());
}

test "Helix: committed search highlights matches and n updates the current one" {
    const h = try Harness.init(std.testing.allocator, "foo bar foo");
    defer h.deinit();

    try h.sendChar('/');
    try h.sendText("foo");
    try h.send(.enter);
    try std.testing.expectEqual(@as(usize, 2), h.highlightCount());
    try std.testing.expectEqual(Range.init(1, 1, 1, 4), h.currentHighlight().?);

    try h.sendChar('n');
    try std.testing.expectEqual(@as(usize, 9), (try h.firstSelection()).startColumn);
    try std.testing.expectEqual(Range.init(1, 9, 1, 12), h.currentHighlight().?);

    try h.sendChar('N');
    try std.testing.expectEqual(@as(usize, 1), (try h.firstSelection()).startColumn);
    try std.testing.expectEqual(Range.init(1, 1, 1, 4), h.currentHighlight().?);
}

test "Helix: cancelling a prompt restores the committed highlights" {
    const h = try Harness.init(std.testing.allocator, "foo bar foo");
    defer h.deinit();

    try h.sendChar('/');
    try h.sendText("foo");
    try h.send(.enter);
    try std.testing.expectEqual(@as(usize, 2), h.highlightCount());

    try h.sendChar('/');
    try h.sendText("bar");
    try std.testing.expectEqual(@as(usize, 1), h.highlightCount());
    try std.testing.expectEqual(Range.init(1, 5, 1, 8), h.currentHighlight().?);

    try h.send(.escape);
    try std.testing.expectEqual(@as(usize, 2), h.highlightCount());
    try std.testing.expectEqual(Range.init(1, 1, 1, 4), h.currentHighlight().?);
}

test "Helix: search in select mode previews and commits an extended selection" {
    const h = try Harness.init(std.testing.allocator, "foo bar foo");
    defer h.deinit();

    try h.sendChar('v');
    try h.sendChar('/');
    try h.sendText("bar");
    try std.testing.expectEqual(@as(usize, 2), try h.selectionCount());
    try h.send(.enter);
    try std.testing.expectEqual(@as(usize, 2), try h.selectionCount());
    try std.testing.expectEqual(@as(usize, 1), h.highlightCount());
    try std.testing.expectEqual(Range.init(1, 5, 1, 8), h.currentHighlight().?);
}

test "Helix: command line save and switch buffer" {
    const h = try Harness.init(std.testing.allocator, "abc");
    defer h.deinit();

    try h.sendChar(':');
    try h.sendText("w");
    try h.send(.enter);
    try std.testing.expectEqualStrings("workbench.action.files.save", h.commands.last.?);

    try h.sendChar(':');
    try h.sendText("bn");
    try h.send(.enter);
    try std.testing.expectEqual(@as(isize, 1), h.window.tab_delta);
}

test "Helix: ctrl+z runs the suspend command" {
    const h = try Harness.init(std.testing.allocator, "abc");
    defer h.deinit();

    try h.sendCtrl('z');
    try std.testing.expectEqualStrings("workbench.action.suspend", h.commands.last.?);
}

test "Helix: x y p yanks and pastes a line" {
    const h = try Harness.init(std.testing.allocator, "one\ntwo");
    defer h.deinit();

    try h.sendChar('x');
    try h.sendChar('y');
    try h.sendChar('p');
    try h.expectValue("one\none\ntwo");

    try h.sendChar('u');
    try h.expectValue("one\ntwo");
}

test "Helix: Q records and q replays a macro" {
    const h = try Harness.init(std.testing.allocator, "abc");
    defer h.deinit();

    try h.sendChar('Q');
    try h.sendChar('d');
    try h.sendChar('Q');
    try h.expectValue("bc");

    try h.sendChar('q');
    try h.expectValue("c");
}

test "Helix: dot repeats the last insertion" {
    const h = try Harness.init(std.testing.allocator, "abc");
    defer h.deinit();

    try h.sendChar('i');
    try h.sendText("X");
    try h.send(.escape);
    try h.expectValue("Xabc");

    try h.sendChar('.');
    try h.expectValue("XXabc");
}

test "Helix: j follows visual lines and gj follows logical lines" {
    const long = "0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789\nsecond";
    const h = try Harness.initWithWidth(std.testing.allocator, long, 20);
    defer h.deinit();

    try h.sendChar('j');
    try std.testing.expectEqual(@as(usize, 1), h.cursor().lineNumber);
    try std.testing.expect(h.cursor().column > 1);

    try h.sendChar('g');
    try h.sendChar('j');
    try std.testing.expectEqual(@as(usize, 2), h.cursor().lineNumber);
}

test "Helix: f and t search across lines" {
    const f = try Harness.init(std.testing.allocator, "a\nb\nc");
    defer f.deinit();
    try f.sendChar('f');
    try f.sendChar('c');
    try f.sendChar('d');
    try f.expectValue("");

    const t = try Harness.init(std.testing.allocator, "a\nb\nc");
    defer t.deinit();
    try t.sendChar('t');
    try t.sendChar('c');
    try t.sendChar('d');
    try t.expectValue("c");
}

test "Helix: X extends to line bounds and Alt-x excludes the break" {
    const x = try Harness.init(std.testing.allocator, "one\ntwo");
    defer x.deinit();
    try x.sendChar('X');
    try x.sendChar('d');
    try x.expectValue("two");

    const alt = try Harness.init(std.testing.allocator, "one\ntwo");
    defer alt.deinit();
    try alt.sendAlt('x');
    try alt.sendChar('d');
    try alt.expectValue("\ntwo");
}

test "Helix: Ctrl-c dispatches the comment command" {
    const h = try Harness.init(std.testing.allocator, "abc");
    defer h.deinit();
    try h.sendCtrl('c');
    try std.testing.expectEqualStrings("editor.action.commentLine", h.commands.last.?);
    try h.expectValue("abc");
}

test "Helix: goto mode dispatches the LSP navigation commands" {
    const cases = [_]struct { keys: []const u8, command: []const u8 }{
        .{ .keys = "gd", .command = "editor.action.revealDefinition" },
        .{ .keys = "gD", .command = "editor.action.revealDeclaration" },
        .{ .keys = "gy", .command = "editor.action.goToTypeDefinition" },
        .{ .keys = "gr", .command = "editor.action.goToReferences" },
        .{ .keys = "gi", .command = "editor.action.goToImplementation" },
    };
    for (cases) |case| {
        const h = try Harness.init(std.testing.allocator, "abc");
        defer h.deinit();
        for (case.keys) |key| try h.sendChar(key);
        try std.testing.expectEqualStrings(case.command, h.commands.last.?);
        try std.testing.expectEqual(Mode.normal, h.mode());
    }
    // Goto actions push the current position onto the jumplist before the
    // editor command navigates.
    const jump = try Harness.init(std.testing.allocator, "abc");
    defer jump.deinit();
    try jump.sendChar('g');
    try jump.sendChar('d');
    try std.testing.expectEqual(@as(usize, 1), jump.history.records);
}

test "Helix: space mode dispatches the LSP commands" {
    const cases = [_]struct { key: u8, command: []const u8 }{
        .{ .key = 's', .command = "workbench.action.gotoSymbol" },
        .{ .key = 'S', .command = "workbench.action.showAllSymbols" },
        .{ .key = 'd', .command = "workbench.panel.markers" },
        .{ .key = 'D', .command = "workbench.panel.markers" },
        .{ .key = 'a', .command = "editor.action.codeAction" },
        .{ .key = 'r', .command = "editor.action.rename" },
        .{ .key = 'k', .command = "editor.action.showHover" },
        .{ .key = 'h', .command = "editor.action.findReferences" },
    };
    for (cases) |case| {
        const h = try Harness.init(std.testing.allocator, "abc");
        defer h.deinit();
        try h.sendChar(' ');
        try h.sendChar(case.key);
        try std.testing.expectEqualStrings(case.command, h.commands.last.?);
        try std.testing.expectEqual(Mode.normal, h.mode());
        // Hover, references, code actions and rename do not push a jump.
        try std.testing.expectEqual(@as(usize, 0), h.history.records);
    }
}

test "Helix: bracket modes dispatch diagnostic navigation" {
    const next = try Harness.init(std.testing.allocator, "abc");
    defer next.deinit();
    try next.sendChar(']');
    try next.sendChar('d');
    try std.testing.expectEqualStrings("editor.action.marker.next", next.commands.last.?);
    try std.testing.expectEqual(Mode.normal, next.mode());
    try std.testing.expectEqual(@as(usize, 0), next.history.records);

    const previous = try Harness.init(std.testing.allocator, "abc");
    defer previous.deinit();
    try previous.sendChar('[');
    try previous.sendChar('d');
    try std.testing.expectEqualStrings("editor.action.marker.prev", previous.commands.last.?);
    try std.testing.expectEqual(Mode.normal, previous.mode());

    const unknown = try Harness.init(std.testing.allocator, "abc");
    defer unknown.deinit();
    try unknown.sendChar('[');
    try unknown.sendChar('x');
    try std.testing.expectEqual(@as(?[]const u8, null), unknown.commands.last);
    try std.testing.expectEqual(Mode.normal, unknown.mode());

    const cancel = try Harness.init(std.testing.allocator, "abc");
    defer cancel.deinit();
    try cancel.sendChar(']');
    try cancel.send(.escape);
    try std.testing.expectEqual(@as(?[]const u8, null), cancel.commands.last);
    try std.testing.expectEqual(Mode.normal, cancel.mode());

    const select = try Harness.init(std.testing.allocator, "abc");
    defer select.deinit();
    try select.sendChar('v');
    try select.sendChar(']');
    try select.sendChar('d');
    try std.testing.expectEqualStrings("editor.action.marker.next", select.commands.last.?);
    try std.testing.expectEqual(Mode.select, select.mode());
}

test "Helix: gv restores the last selection" {
    const h = try Harness.init(std.testing.allocator, "one two");
    defer h.deinit();
    try h.sendChar('w');
    try h.sendChar('d');
    try h.sendChar('u');
    try h.sendChar('g');
    try h.sendChar('v');
    try h.sendChar('d');
    try h.expectValue("two");
}

test "Helix: count multiplies motions" {
    const h = try Harness.init(std.testing.allocator, "one two three four");
    defer h.deinit();
    try h.sendChar('2');
    try h.sendChar('w');
    try h.sendChar('d');
    // A repeated word motion re-anchors when it starts on a word boundary,
    // so the second `w` selects from "two" to "three" (helix `word_move`).
    try h.expectValue("one three four");
}

test "Helix: macro registers and absolute/relative line motions" {
    const h = try Harness.init(std.testing.allocator, "one\ntwo\nthree");
    defer h.deinit();
    try h.sendChar('2');
    try h.sendChar('G');
    try std.testing.expectEqual(@as(usize, 2), h.cursor().lineNumber);
    try h.sendChar('g');
    try h.sendChar('e');
    try std.testing.expectEqual(@as(usize, 3), h.cursor().lineNumber);
    try h.sendChar('g');
    try h.sendChar('h');
    try std.testing.expectEqual(@as(usize, 1), h.cursor().column);
}

test "Helix: counted G jumps to the line and bare G does nothing" {
    const counted = try Harness.init(std.testing.allocator, "one\ntwo\nthree\nfour");
    defer counted.deinit();
    try counted.editor.setCursorPosition(Position.init(4, 2));
    try counted.sendChar('2');
    try counted.sendChar('G');
    // Helix `goto_line` transforms every range to the start of the line, so
    // the block cursor lands on its first grapheme.
    try std.testing.expectEqual(Position.init(2, 1), counted.cursor());
    const counted_selection = try counted.firstSelection();
    try std.testing.expectEqual(@as(usize, 2), counted_selection.startLineNumber);
    try std.testing.expectEqual(@as(usize, 1), counted_selection.startColumn);
    try std.testing.expectEqual(@as(usize, 2), counted_selection.endColumn);
    try std.testing.expectEqual(@as(usize, 1), counted.history.records);

    // Bare `G` is `goto_line` with no count: Helix has no Vim-style
    // goto-last-line; that motion is `ge`.
    const bare = try Harness.init(std.testing.allocator, "one\ntwo\nthree");
    defer bare.deinit();
    try bare.editor.setCursorPosition(Position.init(2, 2));
    try bare.sendChar('G');
    try std.testing.expectEqual(Position.init(2, 2), bare.cursor());
    try std.testing.expectEqual(@as(usize, 0), bare.history.records);
}

test "Helix: counted G clamps to the last non-empty line" {
    // A trailing line break creates an empty final line that Helix's
    // `goto_line_without_jumplist` skips.
    const h = try Harness.init(std.testing.allocator, "one\ntwo\nthree\n");
    defer h.deinit();
    try h.sendChar('9');
    try h.sendChar('G');
    try std.testing.expectEqual(Position.init(3, 1), h.cursor());
    const clamped_selection = try h.firstSelection();
    try std.testing.expectEqual(@as(usize, 3), clamped_selection.startLineNumber);
    try std.testing.expectEqual(@as(usize, 1), clamped_selection.startColumn);
    try std.testing.expectEqual(@as(usize, 2), clamped_selection.endColumn);

    // A counted `gg` shares the same clamping through `goto_line_impl`.
    try h.sendChar('g');
    try h.sendChar('g');
    try std.testing.expectEqual(Position.init(1, 1), h.cursor());
    try h.sendChar('9');
    try h.sendChar('g');
    try h.sendChar('g');
    try std.testing.expectEqual(Position.init(3, 1), h.cursor());
}

test "Helix: counted G collapses a select-mode selection" {
    // Helix binds `G` to `goto_line` with `Movement::Move` in both modes; the
    // select-mode keymap only overrides `gg` with `extend_to_file_start`.
    const h = try Harness.init(std.testing.allocator, "one\ntwo\nthree\nfour");
    defer h.deinit();
    try h.editor.setCursorPosition(Position.init(3, 3));
    try h.sendChar('v');
    try h.sendChar('2');
    try h.sendChar('G');
    try std.testing.expectEqual(Mode.select, h.mode());
    const selection = try h.firstSelection();
    try std.testing.expectEqual(@as(usize, 2), selection.startLineNumber);
    try std.testing.expectEqual(@as(usize, 1), selection.startColumn);
    try std.testing.expectEqual(@as(usize, 2), selection.endColumn);
}

test "Helix: insert variants a, I, A, o and O" {
    const a = try Harness.init(std.testing.allocator, "abc");
    defer a.deinit();
    try a.sendChar('a');
    try a.sendText("X");
    try a.send(.escape);
    try a.expectValue("aXbc");

    const line_start = try Harness.init(std.testing.allocator, "  abc");
    defer line_start.deinit();
    try line_start.editor.setCursorPosition(Position.init(1, 4));
    try line_start.sendChar('I');
    try line_start.sendText("X");
    try line_start.send(.escape);
    try line_start.expectValue("  Xabc");

    const line_end = try Harness.init(std.testing.allocator, "abc");
    defer line_end.deinit();
    try line_end.sendChar('A');
    try line_end.sendText("X");
    try line_end.send(.escape);
    try line_end.expectValue("abcX");

    const below = try Harness.init(std.testing.allocator, "abc");
    defer below.deinit();
    try below.sendChar('o');
    try below.sendText("X");
    try below.send(.escape);
    try below.expectValue("abc\nX");

    const above = try Harness.init(std.testing.allocator, "abc");
    defer above.deinit();
    try above.sendChar('O');
    try above.sendText("X");
    try above.send(.escape);
    try above.expectValue("X\nabc");
}

test "Helix: b, e and W select word ranges" {
    const b = try Harness.init(std.testing.allocator, "hello world");
    defer b.deinit();
    try b.editor.setCursorPosition(Position.init(1, 7));
    try b.sendChar('b');
    try b.sendChar('d');
    try b.expectValue("world");

    const e = try Harness.init(std.testing.allocator, "hello world");
    defer e.deinit();
    try e.sendChar('e');
    try e.sendChar('d');
    try e.expectValue(" world");

    const big = try Harness.init(std.testing.allocator, "a  b  c");
    defer big.deinit();
    try big.sendChar('W');
    try big.sendChar('d');
    try big.expectValue("b  c");
}

test "Helix: F, T and Alt-. search backwards and repeat" {
    const f = try Harness.init(std.testing.allocator, "a.b.c");
    defer f.deinit();
    try f.editor.setCursorPosition(Position.init(1, 5));
    try f.sendChar('F');
    try f.sendChar('.');
    try f.sendChar('d');
    try f.expectValue("a.b");

    const t = try Harness.init(std.testing.allocator, "a.b.c");
    defer t.deinit();
    try t.editor.setCursorPosition(Position.init(1, 5));
    try t.sendChar('T');
    try t.sendChar('.');
    try t.sendChar('d');
    // Till skips a match immediately adjacent to the block cursor.
    try t.expectValue("a.");

    const repeat = try Harness.init(std.testing.allocator, "a.b.c");
    defer repeat.deinit();
    try repeat.sendChar('f');
    try repeat.sendChar('.');
    try std.testing.expectEqual(@as(usize, 3), (try repeat.firstSelection()).endColumn);
    try repeat.sendAlt('.');
    try std.testing.expectEqual(@as(usize, 5), (try repeat.firstSelection()).endColumn);
}

test "Helix: gh, gl and gs go to line boundaries" {
    const h = try Harness.init(std.testing.allocator, "  abc");
    defer h.deinit();
    try h.editor.setCursorPosition(Position.init(1, 4));
    try h.sendChar('g');
    try h.sendChar('h');
    try std.testing.expectEqual(@as(usize, 1), h.cursor().column);
    try h.sendChar('g');
    try h.sendChar('l');
    try std.testing.expectEqual(@as(usize, 5), h.cursor().column);
    try h.sendChar('g');
    try h.sendChar('s');
    try std.testing.expectEqual(@as(usize, 3), h.cursor().column);
}

test "Helix: P, R and r edit through registers and chars" {
    const p = try Harness.init(std.testing.allocator, "abc");
    defer p.deinit();
    try p.sendChar('y');
    try p.sendChar('l');
    try p.sendChar('P');
    try p.expectValue("aabc");

    const replace = try Harness.init(std.testing.allocator, "abc");
    defer replace.deinit();
    try replace.sendChar('y');
    try replace.sendChar('l');
    try replace.sendChar('R');
    try replace.expectValue("aac");

    const r = try Harness.init(std.testing.allocator, "abc");
    defer r.deinit();
    try r.sendChar('r');
    try r.sendChar('X');
    try r.expectValue("Xbc");
}

test "Helix: case changes and indentation" {
    const toggle = try Harness.init(std.testing.allocator, "abc");
    defer toggle.deinit();
    try toggle.sendChar('%');
    try toggle.sendChar('~');
    try toggle.expectValue("ABC");

    const lower = try Harness.init(std.testing.allocator, "ABC");
    defer lower.deinit();
    try lower.sendChar('%');
    try lower.sendChar('`');
    try lower.expectValue("abc");

    const upper = try Harness.init(std.testing.allocator, "abc");
    defer upper.deinit();
    try upper.sendChar('%');
    try upper.sendAlt('`');
    try upper.expectValue("ABC");

    const indent = try Harness.init(std.testing.allocator, "one\ntwo");
    defer indent.deinit();
    try indent.sendChar('x');
    try indent.sendChar('>');
    const indented = try indent.value();
    defer indent.allocator.free(indented);
    try std.testing.expect(std.mem.startsWith(u8, indented, "    one\ntwo"));
}

test "Helix: J and Alt-J join lines" {
    const join = try Harness.init(std.testing.allocator, "one\ntwo");
    defer join.deinit();
    try join.sendChar('J');
    try join.expectValue("one two");

    const select = try Harness.init(std.testing.allocator, "one\ntwo");
    defer select.deinit();
    try select.sendChar('x');
    try select.sendAlt('J');
    try select.expectValue("one two");
    const selection = try select.firstSelection();
    try std.testing.expectEqual(@as(usize, 4), selection.startColumn);
    try std.testing.expectEqual(@as(usize, 5), selection.endColumn);
}

test "Helix: Ctrl-a and Ctrl-x increment the selected number" {
    const h = try Harness.init(std.testing.allocator, "x 41");
    defer h.deinit();
    try h.sendChar('f');
    try h.sendChar('4');
    try h.sendChar(';');
    try h.sendChar('v');
    try h.sendChar('l');
    try h.sendCtrl('a');
    try h.expectValue("x 42");
    try h.sendCtrl('x');
    try h.expectValue("x 41");
}

test "Helix: Ctrl-a does not scan around a non-numeric selection" {
    const h = try Harness.init(std.testing.allocator, "x 41");
    defer h.deinit();
    try h.sendCtrl('a');
    try h.expectValue("x 41");
}

test "Helix: S splits selections on a regex" {
    const h = try Harness.init(std.testing.allocator, "a,b,c");
    defer h.deinit();
    try h.sendChar('%');
    try h.sendChar('S');
    try h.sendText(",");
    try h.send(.enter);
    try std.testing.expectEqual(@as(usize, 3), try h.selectionCount());
    try h.sendChar('c');
    try h.sendText("X");
    try h.send(.escape);
    try h.expectValue("X,X,X");
}

test "Helix: Alt-s splits a selection on newlines" {
    const h = try Harness.init(std.testing.allocator, "a\nb\nc");
    defer h.deinit();
    try h.sendChar('%');
    try h.sendAlt('s');
    try std.testing.expectEqual(@as(usize, 3), try h.selectionCount());
    try h.sendChar('c');
    try h.sendText("X");
    try h.send(.escape);
    try h.expectValue("X\nX\nX");
}

test "Helix: C copies a line down" {
    const h = try Harness.init(std.testing.allocator, "abc\ndef");
    defer h.deinit();
    try h.sendChar('x');
    try h.sendChar('C');
    // Helix `copy_selection_on_next_line` adds selections; it never edits.
    try h.expectValue("abc\ndef");
    try std.testing.expectEqual(@as(usize, 2), try h.selectionCount());
    const copied = try h.selections();
    defer h.allocator.free(copied);
    try std.testing.expectEqual(@as(usize, 2), copied.len);
    var lines = [_]usize{ copied[0].startLineNumber, copied[1].startLineNumber };
    std.mem.sort(usize, &lines, {}, std.sort.asc(usize));
    try std.testing.expectEqual(@as(usize, 1), lines[0]);
    try std.testing.expectEqual(@as(usize, 2), lines[1]);
}

test "Helix: C keeps the copied selection primary across the next motion" {
    const h = try Harness.init(std.testing.allocator, "abc\ndef");
    defer h.deinit();
    try h.sendChar('C');
    // Helix `copy_selection_on_next_line` makes the copy primary.
    try std.testing.expectEqual(Position.init(2, 1), h.cursor());
    try h.sendChar('l');
    // `move_char_right` transforms every range and keeps the primary range
    // primary, so the block cursor must stay on the copied line.
    try std.testing.expectEqual(Position.init(2, 2), h.cursor());
}

test "Helix: rotation, merge and trim selections" {
    const rotate = try Harness.init(std.testing.allocator, "foo bar foo");
    defer rotate.deinit();
    try rotate.sendChar('%');
    try rotate.sendChar('s');
    try rotate.sendText("foo");
    try rotate.send(.enter);
    try rotate.sendChar(')');
    try std.testing.expectEqual(@as(usize, 9), (try rotate.firstSelection()).startColumn);
    try rotate.sendChar('(');
    try std.testing.expectEqual(@as(usize, 1), (try rotate.firstSelection()).startColumn);

    const merge = try Harness.init(std.testing.allocator, "a b");
    defer merge.deinit();
    try merge.sendChar('%');
    try merge.sendChar('s');
    try merge.sendText("a|b");
    try merge.send(.enter);
    try std.testing.expectEqual(@as(usize, 2), try merge.selectionCount());
    try merge.sendAlt('-');
    try std.testing.expectEqual(@as(usize, 1), try merge.selectionCount());

    const trim = try Harness.init(std.testing.allocator, "  abc  \ndef");
    defer trim.deinit();
    try trim.sendChar('x');
    try trim.sendChar('_');
    try trim.expectValue("abc\ndef");
}

test "Helix: W and linewise yank registers" {
    const h = try Harness.init(std.testing.allocator, "one\ntwo");
    defer h.deinit();
    try h.sendChar('X');
    try h.sendChar('y');
    try h.sendChar('j');
    try h.sendChar('P');
    try h.expectValue("one\none\ntwo");
}

test "Helix: star sets a word-boundary search" {
    const h = try Harness.init(std.testing.allocator, "foo bar foo");
    defer h.deinit();
    try h.sendChar('*');
    try std.testing.expectEqualStrings("\\bfoo\\b", h.engine.last_search.items);
    try h.sendChar('n');
    try std.testing.expectEqual(@as(usize, 9), (try h.firstSelection()).startColumn);
}

test "Helix: command line escape, quit, edit and reload" {
    const escape = try Harness.init(std.testing.allocator, "abc");
    defer escape.deinit();
    try escape.sendChar(':');
    try escape.sendText("q");
    try escape.send(.escape);
    try escape.sendChar('x');
    try escape.sendChar('d');
    const escaped = try escape.value();
    defer escape.allocator.free(escaped);
    try std.testing.expectEqual(@as(usize, 0), escaped.len);

    const quit = try Harness.init(std.testing.allocator, "abc");
    defer quit.deinit();
    try quit.sendChar(':');
    try quit.sendText("q!");
    try quit.send(.enter);
    try std.testing.expect(quit.window.forced_group_close);

    const edit = try Harness.init(std.testing.allocator, "abc");
    defer edit.deinit();
    try edit.sendChar(':');
    try edit.sendText("e other.txt");
    try edit.send(.enter);
    try std.testing.expectEqualStrings("other.txt", edit.window.opened_path.?);

    const reload = try Harness.init(std.testing.allocator, "abc");
    defer reload.deinit();
    try reload.sendChar(':');
    try reload.sendText("reload");
    try reload.send(.enter);
    try std.testing.expectEqualStrings("workbench.action.files.revert", reload.commands.last.?);

    const unknown = try Harness.init(std.testing.allocator, "abc");
    defer unknown.deinit();
    try unknown.sendChar(':');
    try unknown.sendText("nonsense");
    try unknown.send(.enter);
    try std.testing.expectEqualStrings("Helix: unsupported command", unknown.window.message.?);
}

test "Helix: mm matches brackets and surround works" {
    const match = try Harness.init(std.testing.allocator, "(a)");
    defer match.deinit();
    try match.sendChar('m');
    try match.sendChar('m');
    try std.testing.expectEqual(@as(usize, 3), match.cursor().column);

    const add = try Harness.init(std.testing.allocator, "abc");
    defer add.deinit();
    try add.sendChar('%');
    try add.sendChar('m');
    try add.sendChar('s');
    try add.sendChar('(');
    try add.expectValue("(abc)");
    try add.sendChar('m');
    try add.sendChar('d');
    try add.sendChar('(');
    try add.expectValue("abc");

    const replace = try Harness.init(std.testing.allocator, "(abc)");
    defer replace.deinit();
    try replace.editor.setCursorPosition(Position.init(1, 2));
    try replace.sendChar('v');
    try replace.sendChar('l');
    try replace.sendChar('l');
    try replace.sendChar('m');
    try replace.sendChar('r');
    try replace.sendChar('(');
    try replace.sendChar('[');
    try replace.expectValue("[abc]");
}

test "Helix: view, window and space modes dispatch commands" {
    const view = try Harness.init(std.testing.allocator, "one\ntwo\nthree\nfour");
    defer view.deinit();
    try view.editor.setCursorPosition(Position.init(3, 1));
    try view.sendChar('z');
    try view.sendChar('c');
    try std.testing.expect(view.editor.topViewLine() >= 1);

    const window = try Harness.init(std.testing.allocator, "abc");
    defer window.deinit();
    try window.sendCtrl('w');
    try window.sendChar('v');
    try std.testing.expectEqualStrings("workbench.action.splitEditorRight", window.commands.last.?);
    try window.sendCtrl('w');
    try window.sendChar('s');
    try std.testing.expectEqualStrings("workbench.action.splitEditorDown", window.commands.last.?);

    const space = try Harness.init(std.testing.allocator, "abc");
    defer space.deinit();
    try space.sendChar(' ');
    try space.sendChar('?');
    try std.testing.expectEqualStrings("workbench.action.showCommands", space.commands.last.?);
}

test "Helix: collapse, flip and forward selection" {
    const h = try Harness.init(std.testing.allocator, "%abc");
    defer h.deinit();
    try h.editor.setCursorPosition(Position.init(1, 1));
    try h.sendChar('%');
    try h.sendAlt(';');
    var selection = try h.firstSelection();
    try std.testing.expectEqual(Position.init(1, 1), selection.getPosition());
    try h.sendAlt(';');
    selection = try h.firstSelection();
    try std.testing.expectEqual(Position.init(1, 5), selection.getPosition());
    try h.sendAlt(':');
    selection = try h.firstSelection();
    try std.testing.expectEqual(Position.init(1, 1), selection.getSelectionStart());
    try h.sendChar(';');
    try std.testing.expectEqual(@as(usize, 1), try h.selectionCount());
}

test "Helix: counts and UTF-8 movement" {
    const count = try Harness.init(std.testing.allocator, "one\ntwo\nthree\nfour");
    defer count.deinit();
    try count.sendChar('3');
    try count.sendChar('x');
    try count.sendChar('d');
    try count.expectValue("four");

    const utf8 = try Harness.init(std.testing.allocator, "a\u{00e9}bc");
    defer utf8.deinit();
    try utf8.sendChar('l');
    try std.testing.expectEqual(@as(usize, 2), utf8.cursor().column);
    try utf8.sendChar('l');
    try std.testing.expectEqual(@as(usize, 4), utf8.cursor().column);
    try utf8.sendChar('d');
    try utf8.expectValue("a\u{00e9}c");
}

test "Helix: dot with a count repeats the insertion" {
    const h = try Harness.init(std.testing.allocator, "abc");
    defer h.deinit();
    try h.sendChar('i');
    try h.sendText("X");
    try h.send(.escape);
    try h.sendChar('2');
    try h.sendChar('.');
    try h.expectValue("XXXabc");
}

test "Helix: prompt append, backspace and Ctrl-u" {
    const h = try Harness.init(std.testing.allocator, "abc");
    defer h.deinit();
    try h.sendChar(':');
    try h.sendText("wn");
    try h.send(.backspace);
    try h.sendCtrl('u');
    try h.sendText("w");
    try h.send(.enter);
    try std.testing.expectEqualStrings("workbench.action.files.save", h.commands.last.?);
}

test "Helix: insert Ctrl-w, Ctrl-u and Ctrl-k delete text" {
    const word = try Harness.init(std.testing.allocator, "one two");
    defer word.deinit();
    try word.sendChar('A');
    try word.sendCtrl('w');
    try word.expectValue("one ");
    try word.sendCtrl('u');
    try word.expectValue("");
    try word.send(.escape);

    const end = try Harness.init(std.testing.allocator, "abc");
    defer end.deinit();
    try end.sendChar('i');
    try end.sendCtrl('k');
    try end.expectValue("");
    try end.send(.escape);
}

test "Helix: Ctrl-o, Ctrl-i and Ctrl-s use the history service" {
    const h = try Harness.init(std.testing.allocator, "abc");
    defer h.deinit();
    try h.sendCtrl('o');
    try h.sendCtrl('i');
    try h.sendCtrl('s');
    try std.testing.expectEqual(@as(usize, 1), h.history.back);
    try std.testing.expectEqual(@as(usize, 1), h.history.forward);
    try std.testing.expectEqual(@as(usize, 1), h.history.records);
}

test "Helix: Alt-* sets a raw regex search" {
    const h = try Harness.init(std.testing.allocator, "foo");
    defer h.deinit();
    try h.sendChar('%');
    try h.sendAlt('*');
    try std.testing.expectEqualStrings("foo", h.engine.last_search.items);
}

test "Helix: noh clears the search" {
    const h = try Harness.init(std.testing.allocator, "foo foo");
    defer h.deinit();
    try h.sendChar('/');
    try h.sendText("foo");
    try h.send(.enter);
    try h.sendChar(':');
    try h.sendText("noh");
    try h.send(.enter);
    try std.testing.expectEqual(@as(usize, 0), h.engine.last_search.items.len);
    try std.testing.expectEqual(@as(usize, 0), h.highlightCount());
    try h.sendChar('n');
}

test "Helix: set ignorecase affects search" {
    const h = try Harness.init(std.testing.allocator, "Foo foo");
    defer h.deinit();
    try h.sendChar(':');
    try h.sendText("set ignorecase");
    try h.send(.enter);
    try h.sendChar('/');
    try h.sendText("foo");
    try h.send(.enter);
    try std.testing.expectEqual(@as(usize, 1), (try h.firstSelection()).startColumn);

    try h.sendChar(':');
    try h.sendText("noh");
    try h.send(.enter);
    try h.sendChar(':');
    try h.sendText("set noignorecase");
    try h.send(.enter);
    try h.sendChar('/');
    try h.sendText("foo");
    try h.send(.enter);
    try std.testing.expectEqual(@as(usize, 5), (try h.firstSelection()).startColumn);
}

test "Helix: Alt-, removes the primary selection and Alt-_ merges consecutive" {
    const remove = try Harness.init(std.testing.allocator, "a b");
    defer remove.deinit();
    try remove.sendChar('%');
    try remove.sendChar('s');
    try remove.sendText("a|b");
    try remove.send(.enter);
    try remove.sendAlt(',');
    try std.testing.expectEqual(@as(usize, 1), try remove.selectionCount());
    try std.testing.expectEqual(@as(usize, 3), (try remove.firstSelection()).startColumn);

    const merge = try Harness.init(std.testing.allocator, "ab");
    defer merge.deinit();
    try merge.sendChar('%');
    try merge.sendChar('s');
    try merge.sendText("a|b");
    try merge.send(.enter);
    try std.testing.expectEqual(@as(usize, 2), try merge.selectionCount());
    try merge.sendAlt('_');
    try std.testing.expectEqual(@as(usize, 1), try merge.selectionCount());
}

test "Helix: command line buffer and window commands" {
    const wq = try Harness.init(std.testing.allocator, "abc");
    defer wq.deinit();
    try wq.sendChar(':');
    try wq.sendText("wq");
    try wq.send(.enter);
    try std.testing.expectEqualStrings("workbench.action.closeEditorsAndGroup", wq.commands.last.?);

    const split = try Harness.init(std.testing.allocator, "abc");
    defer split.deinit();
    try split.sendCtrl('w');
    try split.sendChar('q');
    try std.testing.expectEqualStrings("workbench.action.closeEditorsAndGroup", split.commands.last.?);

    const comment = try Harness.init(std.testing.allocator, "abc");
    defer comment.deinit();
    try comment.sendChar(' ');
    try comment.sendChar('c');
    try std.testing.expectEqualStrings("editor.action.commentLine", comment.commands.last.?);
}

test "Helix: line motions g j/k and page motions keep the cursor visible" {
    const h = try Harness.init(std.testing.allocator, "one\ntwo\nthree\nfour");
    defer h.deinit();
    try h.sendChar('g');
    try h.sendChar('e');
    try std.testing.expectEqual(@as(usize, 4), h.cursor().lineNumber);
    try h.sendChar('g');
    try h.sendChar('k');
    try std.testing.expectEqual(@as(usize, 3), h.cursor().lineNumber);
    try h.sendCtrl('u');
    try h.sendCtrl('d');
    try std.testing.expect(h.cursor().lineNumber >= 1);
}

test "Helix: n in select mode adds search matches" {
    const h = try Harness.init(std.testing.allocator, "foo foo foo");
    defer h.deinit();
    try h.sendChar('/');
    try h.sendText("foo");
    try h.send(.enter);
    try h.sendChar('v');
    try h.sendChar('n');
    try std.testing.expectEqual(@as(usize, 2), try h.selectionCount());
    try h.sendChar('n');
    try std.testing.expectEqual(@as(usize, 3), try h.selectionCount());
}

test "Helix: Shift-Tab inserts a tab in insert mode" {
    const h = try Harness.init(std.testing.allocator, "abc");
    defer h.deinit();
    try h.sendChar('i');
    try h.send(.backtab);
    try h.send(.escape);
    try h.expectValue("\tabc");
}

test "Helix: Alt-* keeps the selection as a raw regex" {
    const h = try Harness.init(std.testing.allocator, "a.c");
    defer h.deinit();
    try h.sendChar('%');
    try h.sendAlt('*');
    try std.testing.expectEqualStrings("a.c", h.engine.last_search.items);
}

test "Helix: miw and maw select inside and around a word" {
    const inside = try Harness.init(std.testing.allocator, "hello world");
    defer inside.deinit();
    try inside.editor.setCursorPosition(Position.init(1, 2));
    try inside.sendChar('m');
    try inside.sendChar('i');
    try inside.sendChar('w');
    try inside.sendChar('d');
    try inside.expectValue(" world");

    const around = try Harness.init(std.testing.allocator, "hello world");
    defer around.deinit();
    try around.editor.setCursorPosition(Position.init(1, 2));
    try around.sendChar('m');
    try around.sendChar('a');
    try around.sendChar('w');
    try around.sendChar('d');
    try around.expectValue("world");
}

test "Helix: mi( and ma( select inside and around brackets" {
    const inside = try Harness.init(std.testing.allocator, "f(abc)");
    defer inside.deinit();
    try inside.editor.setCursorPosition(Position.init(1, 3));
    try inside.sendChar('m');
    try inside.sendChar('i');
    try inside.sendChar('(');
    try inside.sendChar('d');
    try inside.expectValue("f()");

    const around = try Harness.init(std.testing.allocator, "f(abc)");
    defer around.deinit();
    try around.editor.setCursorPosition(Position.init(1, 3));
    try around.sendChar('m');
    try around.sendChar('a');
    try around.sendChar('(');
    try around.sendChar('d');
    try around.expectValue("f");

    const nested = try Harness.init(std.testing.allocator, "f([a])");
    defer nested.deinit();
    try nested.editor.setCursorPosition(Position.init(1, 4));
    try nested.sendChar('m');
    try nested.sendChar('i');
    try nested.sendChar('(');
    try nested.sendChar('d');
    try nested.expectValue("f()");

    const multiline = try Harness.init(std.testing.allocator, "f(\n  a\n)");
    defer multiline.deinit();
    try multiline.editor.setCursorPosition(Position.init(2, 3));
    try multiline.sendChar('m');
    try multiline.sendChar('i');
    try multiline.sendChar('(');
    try multiline.sendChar('d');
    try multiline.expectValue("f()");
}

test "Helix: mm only matches a bracket under the cursor" {
    const h = try Harness.init(std.testing.allocator, "f(a)");
    defer h.deinit();
    try h.sendChar('m');
    try h.sendChar('m');
    try std.testing.expectEqual(@as(usize, 1), h.cursor().column);
}

test "Helix: mi\" and ma\" select inside and around quotes" {
    const inside = try Harness.init(std.testing.allocator, "x = \"hello\";");
    defer inside.deinit();
    try inside.editor.setCursorPosition(Position.init(1, 7));
    try inside.sendChar('m');
    try inside.sendChar('i');
    try inside.sendChar('"');
    try inside.sendChar('d');
    try inside.expectValue("x = \"\";");

    const around = try Harness.init(std.testing.allocator, "x = \"hello\";");
    defer around.deinit();
    try around.editor.setCursorPosition(Position.init(1, 7));
    try around.sendChar('m');
    try around.sendChar('a');
    try around.sendChar('"');
    try around.sendChar('d');
    try around.expectValue("x = ;");
}

test "Helix: mip and map select paragraphs" {
    const inside = try Harness.init(std.testing.allocator, "one\ntwo\n\nthree");
    defer inside.deinit();
    try inside.editor.setCursorPosition(Position.init(2, 2));
    try inside.sendChar('m');
    try inside.sendChar('i');
    try inside.sendChar('p');
    const inside_selection = try inside.firstSelection();
    try std.testing.expectEqual(Position.init(1, 1), inside_selection.getStartPosition());
    try std.testing.expectEqual(Position.init(2, 4), inside_selection.getEndPosition());

    const around = try Harness.init(std.testing.allocator, "one\ntwo\n\nthree");
    defer around.deinit();
    try around.editor.setCursorPosition(Position.init(2, 2));
    try around.sendChar('m');
    try around.sendChar('a');
    try around.sendChar('p');
    const around_selection = try around.firstSelection();
    try std.testing.expectEqual(Position.init(1, 1), around_selection.getStartPosition());
    try std.testing.expectEqual(Position.init(4, 1), around_selection.getEndPosition());
}

test "Helix: mim selects the closest surround pair" {
    const h = try Harness.init(std.testing.allocator, "f(a, (b), c)");
    defer h.deinit();
    try h.editor.setCursorPosition(Position.init(1, 7));
    try h.sendChar('m');
    try h.sendChar('i');
    try h.sendChar('m');
    try h.sendChar('d');
    try h.expectValue("f(a, (), c)");
}

test "Helix: text objects work on every selection" {
    const h = try Harness.init(std.testing.allocator, "one two three");
    defer h.deinit();
    try h.editor.setSelections(&[_]Selection{
        Selection.init(1, 1, 1, 1),
        Selection.init(1, 5, 1, 5),
        Selection.init(1, 9, 1, 9),
    });
    try h.sendChar('m');
    try h.sendChar('i');
    try h.sendChar('w');
    try std.testing.expectEqual(@as(usize, 3), try h.selectionCount());
    try h.sendChar('d');
    try h.expectValue("  ");
}

test "Helix: tree-sitter-only text objects report a message" {
    const h = try Harness.init(std.testing.allocator, "abc");
    defer h.deinit();
    try h.sendChar('m');
    try h.sendChar('i');
    try h.sendChar('f');
    try std.testing.expectEqualStrings("Helix: tree-sitter text object unavailable", h.window.message.?);
    try h.expectValue("abc");
}

test "Helix: text-object prefixes can arrive in one text run" {
    const h = try Harness.init(std.testing.allocator, "hello world");
    defer h.deinit();
    try h.editor.setCursorPosition(Position.init(1, 2));
    try h.sendChar('m');
    try h.sendText("iw");
    try h.sendChar('d');
    try h.expectValue(" world");
}

test "Helix: j and k keep the visual column across tab indentation" {
    // The long first line forces the wrapped-line movement path. `p` in the
    // second line is at visible column 5 (statusbar), while the short third
    // line clamps the caret; returning to the second line must restore that
    // visual column instead of falling back to the first.
    const h = try Harness.initWithWidth(std.testing.allocator, "0123456789abcdefghijklmnopqrstuvwxyz0123456789\n\tprocess.exit(1);\n}", 40);
    defer h.deinit();
    try std.testing.expect(h.editor.viewLineCount() > h.editor.model.getLineCount());
    try h.editor.setCursorPosition(Position.init(2, 2));

    try h.sendChar('j');
    try h.sendChar('k');
    try std.testing.expectEqual(Position.init(2, 2), h.cursor());
}

test "Helix: wrapped j collapses a backward selection at the block cursor" {
    // A backward Helix range's range end is its anchor. The editor's
    // wrapped-line move must start from the block cursor (the range position),
    // not from that end.
    const h = try Harness.initWithWidth(std.testing.allocator, "\tprocess.exit(1);\n\tprocess.exit(1);\n0123456789abcdefghijklmnopqrstuvwxyz", 40);
    defer h.deinit();
    try std.testing.expect(h.editor.viewLineCount() > h.editor.model.getLineCount());
    try h.editor.setSelections(&.{Selection.init(1, 5, 1, 3)});

    try h.sendChar('j');
    try std.testing.expectEqual(Position.init(2, 3), h.cursor());
}

test "Helix: j and k keep the desired column across short lines" {
    const h = try Harness.init(std.testing.allocator, "0123456789abcdef\nab\n0123456789abcdef");
    defer h.deinit();
    try h.editor.setCursorPosition(Position.init(1, 10));

    // The short line clamps the caret and remembers the desired column.
    try h.sendChar('j');
    try std.testing.expectEqual(Position.init(2, 3), h.cursor());

    // The next visual line restores it instead of staying pinned to the clamp.
    try h.sendChar('j');
    try std.testing.expectEqual(Position.init(3, 10), h.cursor());

    try h.sendChar('k');
    try std.testing.expectEqual(Position.init(2, 3), h.cursor());
    try h.sendChar('k');
    try std.testing.expectEqual(Position.init(1, 10), h.cursor());
}

test "Helix: counted j keeps the desired column" {
    const h = try Harness.init(std.testing.allocator, "0123456789abcdef\nab\n0123456789abcdef");
    defer h.deinit();
    try h.editor.setCursorPosition(Position.init(1, 10));
    try h.sendChar('2');
    try h.sendChar('j');
    try std.testing.expectEqual(Position.init(3, 10), h.cursor());
}

test "Helix: select-mode j keeps the desired column" {
    const h = try Harness.init(std.testing.allocator, "0123456789abcdef\nab\n0123456789abcdef");
    defer h.deinit();
    try h.editor.setCursorPosition(Position.init(1, 10));
    try h.sendChar('v');
    try h.sendChar('j');
    try h.sendChar('j');
    const selection = try h.firstSelection();
    try std.testing.expectEqual(Position.init(1, 10), selection.getSelectionStart());
    // Select-mode heads are exclusive, so the head is one grapheme past the
    // landing position (Helix `put_cursor` extend semantics).
    try std.testing.expectEqual(Position.init(3, 11), selection.getPosition());
}

test "Helix: k on the first line keeps the desired column" {
    // Mirrors `.vscode/tasks.json`: a short first line, then long comments.
    // A wide view keeps those comments on physical lines of their own.
    const h = try Harness.initWithWidth(std.testing.allocator, "{\n  // See https://go.microsoft.com/fwlink/?LinkId=733558\n  // for the documentation about the tasks.json format\n  \"version\": \"2.0.0\",", 120);
    defer h.deinit();
    try h.editor.setCursorPosition(Position.init(2, 10));

    // Entering the short first line clamps the caret but remembers the column.
    try h.sendChar('k');
    try std.testing.expectEqual(Position.init(1, 2), h.cursor());

    // A second `k` cannot move any further: it must not clear the column.
    try h.sendChar('k');
    try std.testing.expectEqual(Position.init(1, 2), h.cursor());

    try h.sendChar('j');
    try std.testing.expectEqual(Position.init(2, 10), h.cursor());
    try h.sendChar('j');
    try std.testing.expectEqual(Position.init(3, 10), h.cursor());
    try h.sendChar('k');
    try std.testing.expectEqual(Position.init(2, 10), h.cursor());
}

test "Helix: k on the first line does not move the caret" {
    const h = try Harness.initWithWidth(std.testing.allocator, "0123456789abcdef\nab", 120);
    defer h.deinit();
    try h.editor.setCursorPosition(Position.init(1, 10));

    try h.sendChar('k');
    try std.testing.expectEqual(Position.init(1, 10), h.cursor());
    try h.send(.up);
    try std.testing.expectEqual(Position.init(1, 10), h.cursor());

    try h.sendChar('j');
    try std.testing.expectEqual(Position.init(2, 3), h.cursor());
}

test "Helix: k on the wrapped first line does not move the caret" {
    // The long first line wraps in the terminal editor, so `k` takes the
    // visual-line path. Helix clamps the motion at the first line instead of
    // moving the block cursor to the first column.
    const h = try Harness.initWithWidth(std.testing.allocator, "0123456789abcdefghijklmnopqrstuvwxyz0123456789abcdefghijklmnopqrstuvwxyz\nsecond line", 40);
    defer h.deinit();
    try std.testing.expect(h.editor.viewLineCount() > h.editor.model.getLineCount());
    try h.editor.setCursorPosition(Position.init(1, 2));

    try h.sendChar('k');
    try std.testing.expectEqual(Position.init(1, 2), h.cursor());
}

test "Helix: j on the last line is a no-op and counts stop at the edge" {
    const h = try Harness.initWithWidth(std.testing.allocator, "0123456789abcdef\nab\n0123456789abcdef", 120);
    defer h.deinit();
    try h.editor.setCursorPosition(Position.init(1, 10));

    try h.sendChar('j');
    try std.testing.expectEqual(Position.init(2, 3), h.cursor());
    try h.sendChar('j');
    try std.testing.expectEqual(Position.init(3, 10), h.cursor());

    try h.sendChar('j');
    try std.testing.expectEqual(Position.init(3, 10), h.cursor());
    try h.send(.down);
    try std.testing.expectEqual(Position.init(3, 10), h.cursor());

    // A count clamps at the last line at the remembered column.
    try h.sendChar('k');
    try h.sendChar('k');
    try std.testing.expectEqual(Position.init(1, 10), h.cursor());
    try h.sendChar('9');
    try h.sendChar('j');
    try std.testing.expectEqual(Position.init(3, 10), h.cursor());
}

test "Helix: j collapses the selection before moving" {
    const h = try Harness.init(std.testing.allocator, "one two\nthree");
    defer h.deinit();
    try h.sendChar('w');
    const word_selection = try h.firstSelection();
    try std.testing.expect(!word_selection.isEmpty());

    try h.sendChar('j');
    // Helix collapses to the block cursor (a one-grapheme range) before
    // moving and lands on the same visual column.
    const collapsed = try h.firstSelection();
    try std.testing.expect(!collapsed.isEmpty());
    try std.testing.expectEqual(Position.init(2, 4), h.cursor());
}

test "Helix: modal regression: borrowed grapheme and word text agrees with native text across lines and pieces" {
    const SelectionOps = @import("../../browser/helixSelection.zig");
    const TextReader = @import("../../../modal/common/textReader.zig").TextReader;
    for ([_][]const u8{ "a\u{0301}β\n\n👩\u{200d}💻 z\n", "a\u{0301}β\r\n\r\n👩\u{200d}💻 z\r\n", "" }) |fixture| {
        const h = try Harness.init(std.testing.allocator, fixture);
        defer h.deinit();
        // Insert text in the first line, splitting the original model piece.
        try h.sendChar('i');
        try h.sendText("é");
        try h.send(.escape);
        var native = try h.editor.model.getValue(null, false);
        defer native.deinit();
        var reader = try TextReader.init(h.editor.model);
        defer reader.deinit();
        try std.testing.expectEqual(native.items.len, reader.len);
        for (native.items, 0..) |byte, offset| {
            try std.testing.expectEqual(byte, try reader.byteAt(offset));
        }
        for (0..native.items.len + 1) |offset| {
            try std.testing.expectEqual(SelectionOps.prevGraphemeBoundary(native.items, offset), try SelectionOps.readerPrevBoundary(&reader, offset));
            try std.testing.expectEqual(SelectionOps.nextGraphemeBoundary(native.items, offset), try SelectionOps.readerNextBoundary(&reader, offset));
            for (0..native.items.len + 1) |head| {
                const range = SelectionOps.Range{ .anchor = offset, .head = head };
                try std.testing.expectEqual(SelectionOps.ensureInvariants(native.items, range), try SelectionOps.ensureReaderInvariants(&reader, range));
                try std.testing.expectEqual(range.cursor(native.items), try SelectionOps.readerCursor(&reader, range));
                try std.testing.expectEqual(SelectionOps.putCursor(native.items, range, offset, true), try SelectionOps.readerPutCursor(&reader, range, offset, true));
            }
        }
    }
}

test "Helix: modal regression: horizontal motion crosses LF with multiple selections and combining text" {
    const h = try Harness.init(std.testing.allocator, "a\u{0301}\nb\ncd");
    defer h.deinit();
    try h.editor.setSelections(&.{
        Selection.init(1, 1, 1, 1),
        Selection.init(3, 1, 3, 1),
    });
    try h.sendChar('l');
    const moved = try h.selections();
    defer h.allocator.free(moved);
    try std.testing.expectEqual(@as(usize, 2), moved.len);
    try std.testing.expectEqual(Selection.init(1, 4, 2, 1), moved[0]);
    try std.testing.expectEqual(Selection.init(3, 2, 3, 3), moved[1]);
}

test "Helix: the editor cursor sits on the block cell, not the selection head" {
    const h = try Harness.init(std.testing.allocator, "one\ntwo\n");
    defer h.deinit();
    try h.sendChar('j');

    // The engine's Helix range is still one grapheme wide.
    const active = try h.firstSelection();
    try std.testing.expectEqual(Position.init(2, 1), active.getSelectionStart());
    try std.testing.expectEqual(Position.init(2, 2), active.getPosition());
    try std.testing.expectEqual(Position.init(2, 1), h.cursor());

    // The editor gets the projected selection: an empty caret on the block
    // cell, so normal mode paints no selection.
    try std.testing.expectEqual(Position.init(2, 1), h.editor.viewCursorPosition());
    try std.testing.expectEqual(Position.init(2, 1), h.editor.modelCursorPosition());
    const projected = try h.editor.getModelSelections();
    defer h.allocator.free(projected);
    try std.testing.expectEqual(@as(usize, 1), projected.len);
    try std.testing.expect(projected[0].isEmpty());
    try std.testing.expectEqual(Position.init(2, 1), projected[0].getPosition());
}

test "Helix: j across an empty line keeps the block cursor on that line" {
    const h = try Harness.init(std.testing.allocator, "a\n\nb\n");
    defer h.deinit();
    try h.sendChar('j');
    try std.testing.expectEqual(Position.init(2, 1), h.cursor());
    try std.testing.expectEqual(Position.init(2, 1), h.editor.viewCursorPosition());

    try h.sendChar('j');
    try std.testing.expectEqual(Position.init(3, 1), h.cursor());
    try std.testing.expectEqual(Position.init(3, 1), h.editor.viewCursorPosition());
}

test "Helix: the projected selection excludes its block cursor cell" {
    const h = try Harness.init(std.testing.allocator, "hello world");
    defer h.deinit();
    try h.sendChar('w');

    // `w` stops at the start of "world"; the space before it is the block
    // cursor cell.
    const active = try h.firstSelection();
    try std.testing.expectEqual(Position.init(1, 1), active.getSelectionStart());
    try std.testing.expectEqual(Position.init(1, 7), active.getPosition());
    try std.testing.expectEqual(Position.init(1, 6), h.cursor());
    try std.testing.expectEqual(Position.init(1, 6), h.editor.viewCursorPosition());

    const projected = try h.editor.getModelSelections();
    defer h.allocator.free(projected);
    try std.testing.expectEqual(@as(usize, 1), projected.len);
    try std.testing.expectEqual(Position.init(1, 1), projected[0].getSelectionStart());
    try std.testing.expectEqual(Position.init(1, 6), projected[0].getPosition());
}

test "Helix: every cursor is projected to its block cell" {
    const h = try Harness.init(std.testing.allocator, "one\ntwo\nthree\n");
    defer h.deinit();
    try h.engine.setSelections(&[_]Selection{
        Selection.init(1, 1, 1, 2),
        Selection.init(2, 1, 2, 2),
    });

    const projected = try h.editor.getModelSelections();
    defer h.allocator.free(projected);
    try std.testing.expectEqual(@as(usize, 2), projected.len);
    try std.testing.expect(projected[0].isEmpty());
    try std.testing.expect(projected[1].isEmpty());
    try std.testing.expectEqual(Position.init(1, 1), projected[0].getPosition());
    try std.testing.expectEqual(Position.init(2, 1), projected[1].getPosition());
}

test "Helix: yank flashes the effective ranges of every cursor" {
    var runtime = try ui.WorkerIo.init(std.testing.allocator, std.testing.io, .{});
    defer runtime.deinit();
    var window = @import("../../../../../base/common/windowDispatch.zig").Queue.initWithWorkerIo(&runtime);
    const h = try Harness.init(std.testing.allocator, "one\ntwo");
    defer h.deinit();
    h.editor.attachWindow(&window);
    try h.engine.setSelections(&.{ Selection.init(1, 1, 1, 1), Selection.init(2, 2, 2, 4) });
    try h.sendChar('y');
    try std.testing.expectEqualSlices(Range, &.{ Range.init(1, 1, 1, 2), Range.init(2, 2, 2, 4) }, h.editor.flash_ranges.items);
    try h.sendChar('l');
    try std.testing.expect(h.editor.range_flash.active());
    try std.testing.expectEqual(@as(usize, 2), h.editor.flash_ranges.items.len);
}

fn fillLines(allocator: std.mem.Allocator, line: []const u8, count: usize) ![]u8 {
    const text = try allocator.alloc(u8, line.len * count);
    for (0..count) |index| @memcpy(text[index * line.len ..][0..line.len], line);
    return text;
}

test "Helix: C keeps hundreds of selections correct" {
    const allocator = std.testing.allocator;
    const presses = 256;
    const line_count = 300;
    for ([_][]const u8{
        "line 0000 alpha beta gamma delta epsilon zeta eta theta\n",
        "line 0000 alpha beta gamma delta epsilon zeta eta theta\r\n",
    }) |line| {
        const text = try fillLines(allocator, line, line_count);
        defer allocator.free(text);

        const h = try Harness.init(allocator, text);
        defer h.deinit();

        for (0..presses) |_| try h.sendChar('C');

        try std.testing.expectEqual(presses + 1, try h.selectionCount());
        try h.expectValue(text);
        // Helix keeps the copy of the primary range primary, so each press
        // moves the block cursor one line down.
        try std.testing.expectEqual(Position.init(presses + 1, 1), h.cursor());
    }
}

test "Helix: select regex adds one selection per match" {
    const allocator = std.testing.allocator;
    const line_count = 300;
    for ([_][]const u8{
        "line 0000 alpha beta gamma delta epsilon zeta eta theta\n",
        "line 0000 alpha beta gamma delta epsilon zeta eta theta\r\n",
    }) |line| {
        const text = try fillLines(allocator, line, line_count);
        defer allocator.free(text);

        const h = try Harness.init(allocator, text);
        defer h.deinit();

        try h.sendChar('%');
        try h.sendChar('s');
        try h.sendText("line");
        try h.send(.enter);

        try std.testing.expectEqual(line_count, try h.selectionCount());
        try h.expectValue(text);
    }
}

test "Helix: Alt+s splits a whole-buffer selection per line" {
    const allocator = std.testing.allocator;
    const line_count = 300;
    for ([_][]const u8{
        "line 0000 alpha beta gamma delta epsilon zeta eta theta\n",
        "line 0000 alpha beta gamma delta epsilon zeta eta theta\r\n",
    }) |line| {
        const text = try fillLines(allocator, line, line_count);
        defer allocator.free(text);

        const h = try Harness.init(allocator, text);
        defer h.deinit();

        try h.sendChar('%');
        try h.sendAlt('s');

        try std.testing.expectEqual(line_count, try h.selectionCount());
        try h.expectValue(text);
    }
}

test "Helix: CRLF edits keep native line endings" {
    const allocator = std.testing.allocator;

    const delete_harness = try Harness.init(allocator, "one\r\ntwo\r\n");
    defer delete_harness.deinit();
    try delete_harness.sendChar('x');
    try delete_harness.sendChar('d');
    try delete_harness.expectValue("two\r\n");

    const insert_harness = try Harness.init(allocator, "one\r\ntwo\r\n");
    defer insert_harness.deinit();
    try insert_harness.sendChar('i');
    try insert_harness.sendText("X");
    try insert_harness.send(.escape);
    try insert_harness.expectValue("Xone\r\ntwo\r\n");

    const join_harness = try Harness.init(allocator, "one\r\ntwo\r\n");
    defer join_harness.deinit();
    try join_harness.sendChar('J');
    try join_harness.expectValue("one two\r\n");
}

// ---------------------------------------------------------------------------
// Key coverage: special keys, select mode, counts and reference edge cases.
// ---------------------------------------------------------------------------

test "Helix: arrow keys mirror h, j, k and l" {
    const h = try Harness.init(std.testing.allocator, "abc\ndef\nghi");
    defer h.deinit();

    try h.send(.right);
    try std.testing.expectEqual(Position.init(1, 2), h.cursor());
    try h.send(.down);
    try std.testing.expectEqual(Position.init(2, 2), h.cursor());
    try h.send(.left);
    try std.testing.expectEqual(Position.init(2, 1), h.cursor());
    try h.send(.up);
    try std.testing.expectEqual(Position.init(1, 1), h.cursor());
}

test "Helix: Home and End go to the line bounds" {
    const h = try Harness.init(std.testing.allocator, "  abc  \ndef");
    defer h.deinit();

    try h.send(.end);
    try std.testing.expectEqual(Position.init(1, 7), h.cursor());
    try h.send(.home);
    try std.testing.expectEqual(Position.init(1, 1), h.cursor());
    try h.sendChar('v');
    try h.send(.end);
    try std.testing.expectEqual(Position.init(1, 7), h.cursor());
    try std.testing.expectEqual(Position.init(1, 1), (try h.firstSelection()).getSelectionStart());
}

test "Helix: PageDown and PageUp match Ctrl-f and Ctrl-b" {
    const allocator = std.testing.allocator;
    const text = try fillLines(allocator, "line\n", 80);
    defer allocator.free(text);

    const paged = try Harness.init(allocator, text);
    defer paged.deinit();
    try paged.editor.setCursorPosition(Position.init(40, 1));
    try paged.send(.page_down);

    const ctrl = try Harness.init(allocator, text);
    defer ctrl.deinit();
    try ctrl.editor.setCursorPosition(Position.init(40, 1));
    try ctrl.sendCtrl('f');
    try std.testing.expectEqual(ctrl.cursor(), paged.cursor());
    try std.testing.expectEqual(ctrl.editor.topViewLine(), paged.editor.topViewLine());

    try paged.send(.page_up);
    try ctrl.sendCtrl('b');
    try std.testing.expectEqual(ctrl.cursor(), paged.cursor());
    try std.testing.expectEqual(ctrl.editor.topViewLine(), paged.editor.topViewLine());
}

test "Helix: Alt-d and Alt-c do not overwrite the yank register" {
    const delete = try Harness.init(std.testing.allocator, "abc");
    defer delete.deinit();
    try delete.sendChar('y');
    try delete.sendChar('l');
    try delete.sendAlt('d');
    try delete.sendChar('p');
    try delete.expectValue("aca");

    const change = try Harness.init(std.testing.allocator, "abc");
    defer change.deinit();
    try change.sendChar('y');
    try change.sendChar('l');
    try change.sendAlt('c');
    try std.testing.expectEqual(Mode.insert, change.mode());
    try change.send(.escape);
    try change.sendChar('p');
    try change.expectValue("aca");
}

test "Helix: equals formats the selected lines" {
    const h = try Harness.init(std.testing.allocator, "one\ntwo");
    defer h.deinit();
    try h.sendChar('x');
    try h.sendChar('=');
    try std.testing.expectEqualStrings("editor.action.formatSelection", h.commands.last.?);
    try std.testing.expectEqual(Mode.normal, h.mode());
}

test "Helix: Tab jumps forward like Ctrl-i" {
    const h = try Harness.init(std.testing.allocator, "abc");
    defer h.deinit();
    try h.send(.tab);
    try std.testing.expectEqual(@as(usize, 1), h.history.forward);

    try h.sendCtrl('i');
    try std.testing.expectEqual(@as(usize, 2), h.history.forward);
}

test "Helix: sticky Z view mode stays active until Escape" {
    const h = try Harness.init(std.testing.allocator, "one\ntwo\nthree\nfour\nfive");
    defer h.deinit();
    try h.editor.setCursorPosition(Position.init(3, 1));
    try h.sendChar('Z');
    try h.sendChar('t');
    try std.testing.expectEqual(Mode.view_mode, h.mode());
    try h.sendChar('j');
    try std.testing.expectEqual(Mode.view_mode, h.mode());
    try h.send(.escape);
    try std.testing.expectEqual(Mode.normal, h.mode());
}

test "Helix: yank, paste, replace and case exit select mode" {
    inline for (.{ 'y', 'p', 'P', 'R', 'r', '~' }) |key| {
        const h = try Harness.init(std.testing.allocator, "one\ntwo");
        defer h.deinit();
        try h.sendChar('%');
        try h.sendChar('v');
        if (key == 'r') {
            try h.sendChar('r');
            try h.sendChar('X');
        } else {
            try h.sendChar(key);
        }
        try std.testing.expectEqual(Mode.normal, h.mode());
    }
}

test "Helix: remove primary with one selection reports an error and keeps it" {
    const h = try Harness.init(std.testing.allocator, "abc");
    defer h.deinit();
    try h.sendAlt(',');
    try std.testing.expectEqual(@as(usize, 1), try h.selectionCount());
    try std.testing.expectEqual(Position.init(1, 1), (try h.firstSelection()).getSelectionStart());
    try std.testing.expectEqual(Position.init(1, 1), (try h.firstSelection()).getPosition());
    try std.testing.expectEqualStrings("no selections remaining", h.window.message.?);
}

test "Helix: counted rotate moves the primary by count" {
    const h = try Harness.init(std.testing.allocator, "a b c");
    defer h.deinit();
    try h.sendChar('%');
    try h.sendChar('s');
    try h.sendText("a|b|c");
    try h.send(.enter);
    try std.testing.expectEqual(@as(usize, 3), try h.selectionCount());
    try h.sendChar('2');
    try h.sendChar(')');
    try std.testing.expectEqual(@as(usize, 5), (try h.firstSelection()).getSelectionStart().column);
}

test "Helix: X preserves a backward selection direction" {
    const h = try Harness.init(std.testing.allocator, "abc\ndef");
    defer h.deinit();
    try h.engine.setSelections(&.{Selection.init(2, 4, 1, 1)});
    try h.sendChar('X');
    const selection = try h.firstSelection();
    try std.testing.expectEqual(Position.init(1, 1), selection.getPosition());
    try std.testing.expectEqual(Position.init(2, 4), selection.getSelectionStart());
}

test "Helix: p, P and R honor counts" {
    const paste = try Harness.init(std.testing.allocator, "x");
    defer paste.deinit();
    try paste.sendChar('y');
    try paste.sendChar('3');
    try paste.sendChar('p');
    try paste.expectValue("xxxx");

    const paste_before = try Harness.init(std.testing.allocator, "x");
    defer paste_before.deinit();
    try paste_before.sendChar('y');
    try paste_before.sendChar('3');
    try paste_before.sendChar('P');
    try paste_before.expectValue("xxxx");

    const replace = try Harness.init(std.testing.allocator, "abc");
    defer replace.deinit();
    try replace.sendChar('y');
    try replace.sendChar('l');
    try replace.sendChar('3');
    try replace.sendChar('R');
    try replace.expectValue("aaaac");
}

test "Helix: r accepts Enter and Tab" {
    const newline = try Harness.init(std.testing.allocator, "a\nb");
    defer newline.deinit();
    try newline.sendChar('r');
    try newline.send(.enter);
    try newline.expectValue("\n\nb");

    const tab = try Harness.init(std.testing.allocator, "ab");
    defer tab.deinit();
    try tab.sendChar('r');
    try tab.send(.tab);
    try tab.expectValue("\tb");
}

test "Helix: r replaces every grapheme and ignores an empty selection" {
    const multiline = try Harness.init(std.testing.allocator, "a\nb");
    defer multiline.deinit();
    try multiline.sendChar('%');
    try multiline.sendChar('r');
    try multiline.sendChar('X');
    try multiline.expectValue("XXX");

    const undo = try Harness.init(std.testing.allocator, "abc");
    defer undo.deinit();
    try undo.sendChar('i');
    try undo.sendText("X");
    try undo.send(.escape);
    try undo.sendChar('i');
    try undo.sendText("Y");
    try undo.send(.escape);
    try undo.sendChar('u');
    try undo.sendChar('g');
    try undo.sendChar('l');
    try undo.sendChar('g');
    try undo.sendChar('.');
    try std.testing.expectEqual(Position.init(1, 2), undo.cursor());

    const empty = try Harness.init(std.testing.allocator, "abc");
    defer empty.deinit();
    try empty.sendChar('%');
    try empty.sendChar(';');
    try empty.sendChar('$');
    try empty.sendChar('l');
    try empty.sendChar('r');
    try empty.sendChar('X');
    try empty.expectValue("abc");
}

test "Helix: ge and counted gg skip a trailing blank line" {
    const end = try Harness.init(std.testing.allocator, "one\ntwo\n");
    defer end.deinit();
    try end.sendChar('g');
    try end.sendChar('e');
    try std.testing.expectEqual(Position.init(2, 1), end.cursor());

    const start = try Harness.init(std.testing.allocator, "one\ntwo\n");
    defer start.deinit();
    try start.sendChar('3');
    try start.sendChar('g');
    try start.sendChar('g');
    try std.testing.expectEqual(Position.init(2, 1), start.cursor());
}

test "Helix: goto-column extends every selection on its own line" {
    const h = try Harness.init(std.testing.allocator, "ab\ncd");
    defer h.deinit();
    try h.sendChar('%');
    try h.sendChar('s');
    try h.sendText("a|c");
    try h.send(.enter);
    try std.testing.expectEqual(@as(usize, 2), try h.selectionCount());
    try h.sendChar('v');
    try h.sendChar('2');
    try h.sendChar('g');
    try h.sendChar('|');
    try std.testing.expectEqual(@as(usize, 2), try h.selectionCount());
    const selections = try h.selections();
    defer h.allocator.free(selections);
    var start_lines = [_]usize{ selections[0].getSelectionStart().lineNumber, selections[1].getSelectionStart().lineNumber };
    std.mem.sort(usize, &start_lines, {}, std.sort.asc(usize));
    try std.testing.expectEqual(@as(usize, 1), start_lines[0]);
    try std.testing.expectEqual(@as(usize, 2), start_lines[1]);
    for (selections) |selection| {
        // Extending places the selection head after the target grapheme; the
        // block cursor is the target column itself.
        try std.testing.expectEqual(@as(usize, 3), selection.getPosition().column);
    }
}

test "Helix: a command without a count does not leak a previous count" {
    const delete = try Harness.init(std.testing.allocator, "abcdef");
    defer delete.deinit();
    try delete.sendChar('2');
    try delete.sendChar('d');
    try delete.sendChar('l');
    try std.testing.expectEqual(Position.init(1, 2), delete.cursor());
    try delete.expectValue("bcdef");

    const insert = try Harness.init(std.testing.allocator, "abcdef");
    defer insert.deinit();
    try insert.sendChar('2');
    try insert.sendChar('i');
    try insert.sendText("X");
    try insert.send(.escape);
    try insert.sendChar('l');
    try std.testing.expectEqual(Position.init(1, 3), insert.cursor());
    try insert.expectValue("Xabcdef");
}

test "Helix: insert Backspace, Ctrl-h, Delete and Ctrl-d edit characters" {
    const backspace = try Harness.init(std.testing.allocator, "abc");
    defer backspace.deinit();
    try backspace.sendChar('A');
    try backspace.send(.backspace);
    try backspace.expectValue("ab");

    const ctrl_h = try Harness.init(std.testing.allocator, "abc");
    defer ctrl_h.deinit();
    try ctrl_h.sendChar('A');
    try ctrl_h.sendCtrl('h');
    try ctrl_h.expectValue("ab");

    const delete = try Harness.init(std.testing.allocator, "abc");
    defer delete.deinit();
    try delete.sendChar('i');
    try delete.send(.delete);
    try delete.expectValue("bc");

    const ctrl_d = try Harness.init(std.testing.allocator, "abc");
    defer ctrl_d.deinit();
    try ctrl_d.sendChar('i');
    try ctrl_d.sendCtrl('d');
    try ctrl_d.expectValue("bc");
}

test "Helix: insert Enter and Ctrl-j insert newlines" {
    const enter = try Harness.init(std.testing.allocator, "abc");
    defer enter.deinit();
    try enter.sendChar('i');
    try enter.send(.enter);
    try enter.expectValue("\nabc");

    const ctrl_j = try Harness.init(std.testing.allocator, "abc");
    defer ctrl_j.deinit();
    try ctrl_j.sendChar('i');
    try ctrl_j.sendCtrl('j');
    try ctrl_j.expectValue("\nabc");
}

test "Helix: insert Alt-Backspace and Alt-d delete words" {
    const before = try Harness.init(std.testing.allocator, "one two");
    defer before.deinit();
    try before.sendChar('A');
    const alt_backspace = ui.KeyEvent{ .key = .backspace, .mods = .{ .alt = true } };
    try before.sendEvent(alt_backspace);
    try before.expectValue("one ");

    const forward = try Harness.init(std.testing.allocator, "one two");
    defer forward.deinit();
    try forward.sendChar('i');
    const alt_d = ui.KeyEvent{ .key = .{ .char = 'd' }, .mods = .{ .alt = true } };
    try forward.sendEvent(alt_d);
    try forward.expectValue(" two");

    const alt_delete = try Harness.init(std.testing.allocator, "one two");
    defer alt_delete.deinit();
    try alt_delete.sendChar('i');
    const alt_del = ui.KeyEvent{ .key = .delete, .mods = .{ .alt = true } };
    try alt_delete.sendEvent(alt_del);
    try alt_delete.expectValue(" two");
}

test "Helix: insert Ctrl-r inserts the selected register" {
    const h = try Harness.init(std.testing.allocator, "abc");
    defer h.deinit();
    try h.sendChar('"');
    try h.sendChar('a');
    try h.sendChar('y');
    try h.sendChar('A');
    try h.sendCtrl('r');
    try h.sendChar('a');
    try h.expectValue("abca");
}

test "Helix: insert Ctrl-s starts a new undo checkpoint" {
    const h = try Harness.init(std.testing.allocator, "abc");
    defer h.deinit();
    try h.sendChar('i');
    try h.sendText("X");
    try h.sendCtrl('s');
    try h.sendText("Y");
    try h.send(.escape);
    try h.sendChar('u');
    try h.expectValue("Xabc");
    try h.sendChar('u');
    try h.expectValue("abc");
}

test "Helix: insert Ctrl-x triggers completion" {
    const h = try Harness.init(std.testing.allocator, "abc");
    defer h.deinit();
    try h.sendChar('i');
    try h.sendCtrl('x');
    try std.testing.expectEqualStrings("editor.action.triggerSuggest", h.commands.last.?);
}

test "Helix: insert Tab uses smart tab" {
    const whitespace = try Harness.init(std.testing.allocator, "  abc");
    defer whitespace.deinit();
    try whitespace.sendChar('i');
    try whitespace.send(.tab);
    try whitespace.expectValue("\t  abc");
}

test "Helix: insert Home and End move within the line" {
    const home = try Harness.init(std.testing.allocator, "  abc");
    defer home.deinit();
    try home.sendChar('A');
    try home.send(.home);
    try home.sendText("X");
    try home.expectValue("X  abc");

    const end = try Harness.init(std.testing.allocator, "abc\ndef");
    defer end.deinit();
    try end.sendChar('i');
    try end.send(.end);
    try end.sendText("X");
    try end.send(.escape);
    try end.expectValue("abcX\ndef");
}

test "Helix: insert arrow keys move the insertion point" {
    const horizontal = try Harness.init(std.testing.allocator, "abc");
    defer horizontal.deinit();
    try horizontal.sendChar('A');
    try horizontal.send(.left);
    try horizontal.sendText("X");
    try horizontal.expectValue("abXc");

    const vertical = try Harness.init(std.testing.allocator, "abc\ndef");
    defer vertical.deinit();
    try vertical.sendChar('A');
    try vertical.send(.down);
    try vertical.sendText("X");
    try vertical.expectValue("abc\ndefX");
}

test "Helix: goto viewport top, center and bottom" {
    const allocator = std.testing.allocator;
    const text = try fillLines(allocator, "line\n", 80);
    defer allocator.free(text);

    const h = try Harness.init(allocator, text);
    defer h.deinit();
    try h.editor.setCursorPosition(Position.init(40, 1));
    _ = h.editor.setTopViewLine(35);

    try h.sendChar('g');
    try h.sendChar('t');
    try std.testing.expectEqual(@as(usize, 35), h.cursor().lineNumber);
    try h.sendChar('g');
    try h.sendChar('c');
    try std.testing.expect(h.cursor().lineNumber > 35);
    try h.sendChar('g');
    try h.sendChar('b');
    try std.testing.expect(h.cursor().lineNumber > 35);
}

test "Helix: gf opens the path under the selection" {
    const h = try Harness.init(std.testing.allocator, "src/main.zig\n");
    defer h.deinit();
    try h.engine.setSelections(&.{Selection.init(1, 1, 1, 13)});
    try h.sendChar('g');
    try h.sendChar('f');
    try std.testing.expectEqualStrings("src/main.zig", h.window.opened_path.?);
}

test "Helix: gn and gp switch buffers" {
    const next = try Harness.init(std.testing.allocator, "abc");
    defer next.deinit();
    try next.sendChar('g');
    try next.sendChar('n');
    try std.testing.expectEqual(@as(isize, 1), next.window.tab_delta);

    const previous = try Harness.init(std.testing.allocator, "abc");
    defer previous.deinit();
    try previous.sendChar('g');
    try previous.sendChar('p');
    try std.testing.expectEqual(@as(isize, -1), previous.window.tab_delta);
}

test "Helix: z view mode subkeys scroll and align" {
    const allocator = std.testing.allocator;
    const text = try fillLines(allocator, "line\n", 80);
    defer allocator.free(text);

    const align_view = try Harness.init(allocator, text);
    defer align_view.deinit();
    try align_view.editor.setCursorPosition(Position.init(40, 1));
    try align_view.sendChar('z');
    try align_view.sendChar('b');
    try std.testing.expect(align_view.editor.topViewLine() < 40);

    const half = try Harness.init(allocator, text);
    defer half.deinit();
    try half.editor.setCursorPosition(Position.init(40, 1));
    try half.sendChar('z');
    try half.sendChar(' ');
    try std.testing.expect(half.cursor().lineNumber > 40);

    const back = try Harness.init(allocator, text);
    defer back.deinit();
    try back.editor.setCursorPosition(Position.init(40, 1));
    try back.sendChar('z');
    try back.send(.backspace);
    try std.testing.expect(back.editor.topViewLine() < 40);
    try std.testing.expect(back.cursor().lineNumber < 40);
}

test "Helix: window mode dispatches navigation and layout commands" {
    const cases = [_]struct { key: u21, command: []const u8 }{
        .{ .key = 'w', .command = "workbench.action.navigateEditorGroups" },
        .{ .key = 'v', .command = "workbench.action.splitEditorRight" },
        .{ .key = 's', .command = "workbench.action.splitEditorDown" },
        .{ .key = 'h', .command = "workbench.action.navigateLeft" },
        .{ .key = 'l', .command = "workbench.action.navigateRight" },
        .{ .key = 'j', .command = "workbench.action.navigateDown" },
        .{ .key = 'k', .command = "workbench.action.navigateUp" },
        .{ .key = 'o', .command = "workbench.action.closeOtherEditors" },
        .{ .key = '=', .command = "workbench.action.evenEditorWidths" },
    };
    inline for (cases) |case| {
        const h = try Harness.init(std.testing.allocator, "abc");
        defer h.deinit();
        try h.sendCtrl('w');
        try h.sendChar(case.key);
        try std.testing.expectEqualStrings(case.command, h.commands.last.?);
    }

    const close = try Harness.init(std.testing.allocator, "abc");
    defer close.deinit();
    try close.sendCtrl('w');
    try close.sendChar('q');
    try std.testing.expectEqualStrings("workbench.action.closeEditorsAndGroup", close.commands.last.?);
}

test "Helix: space mode dispatches its commands" {
    const cases = [_]struct { key: u21, command: []const u8 }{
        .{ .key = 'f', .command = "workbench.action.quickOpen" },
        .{ .key = 'b', .command = "workbench.action.quickOpen" },
        .{ .key = 'e', .command = "workbench.view.explorer" },
        .{ .key = 's', .command = "workbench.action.gotoSymbol" },
        .{ .key = 'S', .command = "workbench.action.showAllSymbols" },
        .{ .key = '/', .command = "workbench.action.findInFiles" },
        .{ .key = 'd', .command = "workbench.panel.markers" },
        .{ .key = 'a', .command = "editor.action.codeAction" },
        .{ .key = 'r', .command = "editor.action.rename" },
        .{ .key = 'k', .command = "editor.action.showHover" },
        .{ .key = 'h', .command = "editor.action.findReferences" },
        .{ .key = 'c', .command = "editor.action.commentLine" },
        .{ .key = 'C', .command = "editor.action.blockComment" },
        .{ .key = '?', .command = "workbench.action.showCommands" },
    };
    inline for (cases) |case| {
        const h = try Harness.init(std.testing.allocator, "abc");
        defer h.deinit();
        try h.sendChar(' ');
        try h.sendChar(case.key);
        try std.testing.expectEqualStrings(case.command, h.commands.last.?);
    }
}

test "Helix: K keeps and Alt-K removes selections matching a regex" {
    const keep = try Harness.init(std.testing.allocator, "a b c");
    defer keep.deinit();
    try keep.sendChar('%');
    try keep.sendChar('s');
    try keep.sendText("a|b|c");
    try keep.send(.enter);
    try std.testing.expectEqual(@as(usize, 3), try keep.selectionCount());
    try keep.sendChar('K');
    try keep.sendText("a");
    try keep.send(.enter);
    try std.testing.expectEqual(@as(usize, 1), try keep.selectionCount());
    try keep.expectValue("a b c");

    const remove = try Harness.init(std.testing.allocator, "a b c");
    defer remove.deinit();
    try remove.sendChar('%');
    try remove.sendChar('s');
    try remove.sendText("a|b|c");
    try remove.send(.enter);
    try remove.sendAlt('K');
    try remove.sendText("a");
    try remove.send(.enter);
    try std.testing.expectEqual(@as(usize, 2), try remove.selectionCount());
    try remove.expectValue("a b c");

    const none = try Harness.init(std.testing.allocator, "a b c");
    defer none.deinit();
    try none.sendChar('%');
    try none.sendChar('s');
    try none.sendText("a|b|c");
    try none.send(.enter);
    try none.sendChar('K');
    try none.sendText("z");
    try none.send(.enter);
    try std.testing.expectEqual(@as(usize, 3), try none.selectionCount());
    try std.testing.expectEqualStrings("no selections remaining", none.window.message.?);
}

test "Helix: ampersand aligns selections by cursor column" {
    const h = try Harness.init(std.testing.allocator, "  a\n b\nc");
    defer h.deinit();
    try h.sendChar('%');
    try h.sendChar('s');
    try h.sendText("a|b|c");
    try h.send(.enter);
    try h.sendChar('&');
    try h.expectValue("  a\n  b\n  c");
}

test "Helix: Alt-) and Alt-( rotate selection contents" {
    const h = try Harness.init(std.testing.allocator, "a b c");
    defer h.deinit();
    try h.sendChar('%');
    try h.sendChar('s');
    try h.sendText("a|b|c");
    try h.send(.enter);
    try h.sendAlt(')');
    try h.expectValue("c a b");
    try h.sendAlt('(');
    try h.expectValue("a b c");
}

test "Helix: bracket-space adds newlines above and below" {
    const above = try Harness.init(std.testing.allocator, "one\ntwo");
    defer above.deinit();
    try above.sendChar('[');
    try above.sendChar(' ');
    try above.expectValue("\none\ntwo");

    const below = try Harness.init(std.testing.allocator, "one\ntwo");
    defer below.deinit();
    try below.sendChar(']');
    try below.sendChar(' ');
    try below.expectValue("one\n\ntwo");

    const counted = try Harness.init(std.testing.allocator, "one\ntwo");
    defer counted.deinit();
    try counted.sendChar('2');
    try counted.sendChar('[');
    try counted.sendChar(' ');
    try counted.expectValue("\n\none\ntwo");
}

test "Helix: counted C copies to multiple lines" {
    const h = try Harness.init(std.testing.allocator, "a\nb\nc");
    defer h.deinit();
    try h.sendChar('2');
    try h.sendChar('C');
    try std.testing.expectEqual(@as(usize, 3), try h.selectionCount());
    try std.testing.expectEqual(Position.init(3, 1), h.cursor());
    try h.expectValue("a\nb\nc");
}

test "Helix: C copies a multi-line block" {
    const h = try Harness.init(std.testing.allocator, "a\nb\nc\nd");
    defer h.deinit();
    try h.sendChar('x');
    try h.sendChar('x');
    try std.testing.expectEqual(@as(usize, 1), try h.selectionCount());
    try h.sendChar('C');
    try std.testing.expectEqual(@as(usize, 2), try h.selectionCount());
    try std.testing.expectEqual(Position.init(4, 1), h.cursor());
    try h.expectValue("a\nb\nc\nd");
}

test "Helix: r ignores a count and clears it" {
    const h = try Harness.init(std.testing.allocator, "abc");
    defer h.deinit();
    try h.sendChar('3');
    try h.sendChar('r');
    try h.sendChar('X');
    try h.expectValue("Xbc");
    try h.sendChar('l');
    try std.testing.expectEqual(Position.init(1, 2), h.cursor());
}

test "Helix: Alt-. repeats match-bracket and bracket motions" {
    const match = try Harness.init(std.testing.allocator, "(a)");
    defer match.deinit();
    try match.sendChar('m');
    try match.sendChar('m');
    try std.testing.expectEqual(Position.init(1, 3), match.cursor());
    try match.sendAlt('.');
    try std.testing.expectEqual(Position.init(1, 1), match.cursor());

    const bracket = try Harness.init(std.testing.allocator, "abc");
    defer bracket.deinit();
    try bracket.sendChar('[');
    try bracket.sendChar('d');
    try std.testing.expectEqual(@as(usize, 1), bracket.commands.calls);
    try bracket.sendAlt('.');
    try std.testing.expectEqual(@as(usize, 2), bracket.commands.calls);
    try std.testing.expectEqualStrings("editor.action.marker.prev", bracket.commands.last.?);
}

test "Helix: K prompt Escape keeps the selections" {
    const h = try Harness.init(std.testing.allocator, "a b c");
    defer h.deinit();
    try h.sendChar('%');
    try h.sendChar('s');
    try h.sendText("a|b|c");
    try h.send(.enter);
    try h.sendChar('K');
    try h.sendText("a");
    try h.send(.escape);
    try std.testing.expectEqual(@as(usize, 3), try h.selectionCount());
    try std.testing.expectEqual(Mode.normal, h.mode());
}

test "Helix: align and rotate contents are no-ops for one selection" {
    const align_selection = try Harness.init(std.testing.allocator, "abc");
    defer align_selection.deinit();
    try align_selection.sendChar('&');
    try align_selection.expectValue("abc");

    const rotate = try Harness.init(std.testing.allocator, "abc");
    defer rotate.deinit();
    try rotate.sendAlt(')');
    try rotate.expectValue("abc");
}

test "Helix: z m is a view no-op" {
    const h = try Harness.init(std.testing.allocator, "one\ntwo\nthree");
    defer h.deinit();
    try h.sendChar('z');
    try h.sendChar('m');
    try std.testing.expectEqual(Mode.normal, h.mode());
    try std.testing.expectEqual(Position.init(1, 1), h.cursor());
}

test "Helix: counted X ignores the count and clears it" {
    const h = try Harness.init(std.testing.allocator, "one\ntwo");
    defer h.deinit();
    try h.sendChar('2');
    try h.sendChar('X');
    try h.sendChar('d');
    try h.expectValue("two");
    try h.sendChar('l');
    try std.testing.expectEqual(Position.init(1, 2), h.cursor());
}

test "Helix: Alt-x preserves a backward selection direction" {
    const h = try Harness.init(std.testing.allocator, "abc\ndef");
    defer h.deinit();
    try h.engine.setSelections(&.{Selection.init(2, 4, 1, 1)});
    try h.sendAlt('x');
    const selection = try h.firstSelection();
    try std.testing.expectEqual(Position.init(1, 1), selection.getPosition());
    try std.testing.expectEqual(Position.init(2, 4), selection.getSelectionStart());
}

test "Helix: dot repeats change, line-end, append and open-below entries" {
    const change = try Harness.init(std.testing.allocator, "abc");
    defer change.deinit();
    try change.sendChar('c');
    try change.sendText("X");
    try change.send(.escape);
    try change.sendChar('.');
    try change.expectValue("XXc");

    const line_end = try Harness.init(std.testing.allocator, "abc\ndef");
    defer line_end.deinit();
    try line_end.sendChar('A');
    try line_end.sendText("X");
    try line_end.send(.escape);
    try line_end.sendChar('j');
    try line_end.sendChar('.');
    try line_end.expectValue("abcX\ndefX");

    const append = try Harness.init(std.testing.allocator, "abc");
    defer append.deinit();
    try append.sendChar('a');
    try append.sendText("X");
    try append.send(.escape);
    try append.sendChar('.');
    try append.expectValue("aXXbc");

    const open = try Harness.init(std.testing.allocator, "abc");
    defer open.deinit();
    try open.sendChar('o');
    try open.sendText("X");
    try open.send(.escape);
    try open.sendChar('.');
    try open.expectValue("abc\nX\nX");
}

test "Helix: J strips a matching line-comment token" {
    const h = try Harness.init(std.testing.allocator, "// one\n// two");
    defer h.deinit();
    const service = h.editor.model.bracketPairs().languageConfigurationService;
    var registration = try service.registry.register(h.editor.languageId(), .{
        .comments = .{ .lineComment = .{ .comment = "//", .noIndent = null }, .blockComment = null },
        .brackets = null,
        .wordPattern = null,
        .indentationRules = null,
        .onEnterRules = null,
        .autoClosingPairs = null,
        .surroundingPairs = null,
        .colorizedBracketPairs = null,
        .autoCloseBefore = null,
        .folding = null,
    }, 0);
    defer registration.dispose();
    try h.sendChar('x');
    try h.sendChar('J');
    try h.expectValue("// one two");
}

test "Helix: case changes leave non-ASCII codepoints unchanged" {
    const h = try Harness.init(std.testing.allocator, "a\u{00e9}");
    defer h.deinit();
    try h.sendChar('%');
    try h.sendChar('~');
    try h.expectValue("A\u{00e9}");
}

test "Helix: Ctrl-a supports integer bases, separators and zero padding" {
    const cases = [_]struct { from: []const u8, to: []const u8 }{
        .{ .from = "0x10", .to = "0x11" },
        .{ .from = "0b101", .to = "0b110" },
        .{ .from = "0o17", .to = "0o20" },
        .{ .from = "1_000", .to = "1_001" },
        .{ .from = "007", .to = "008" },
        .{ .from = "-5", .to = "-4" },
    };
    inline for (cases) |case| {
        const h = try Harness.init(std.testing.allocator, case.from);
        defer h.deinit();
        try h.sendChar('%');
        try h.sendCtrl('a');
        try h.expectValue(case.to);
    }
}

test "Helix: Alt-) groups selection contents by count" {
    const h = try Harness.init(std.testing.allocator, "a b c d");
    defer h.deinit();
    try h.sendChar('%');
    try h.sendChar('s');
    try h.sendText("a|b|c|d");
    try h.send(.enter);
    try h.sendChar('2');
    try h.sendAlt(')');
    try h.expectValue("b a d c");
}

test "Helix: cursor and text-object commands cover word and bracket pairs" {
    const objects = [_]struct { text: []const u8, column: usize, kind: u21, expected: []const u8 }{
        .{ .text = "f(abc)", .column = 3, .kind = '(', .expected = "f()" },
        .{ .text = "f[abc]", .column = 3, .kind = '[', .expected = "f[]" },
        .{ .text = "f{abc}", .column = 3, .kind = '{', .expected = "f{}" },
        .{ .text = "x = \"hello\";", .column = 7, .kind = '"', .expected = "x = \"\";" },
        .{ .text = "x = 'hello';", .column = 7, .kind = '\'', .expected = "x = '';" },
        .{ .text = "x = `hello`;", .column = 7, .kind = '`', .expected = "x = ``;" },
        .{ .text = "hello world", .column = 3, .kind = 'w', .expected = " world" },
        .{ .text = "hello world", .column = 3, .kind = 'W', .expected = " world" },
    };
    inline for (objects) |case| {
        const h = try Harness.init(std.testing.allocator, case.text);
        defer h.deinit();
        try h.editor.setCursorPosition(Position.init(1, case.column));
        try h.sendChar('m');
        try h.sendChar('i');
        try h.sendChar(case.kind);
        try h.sendChar('d');
        try h.expectValue(case.expected);
    }
}

test "Helix: unsupported history, shell, window and space keys report status" {
    const history = try Harness.init(std.testing.allocator, "abc");
    defer history.deinit();
    try history.sendAlt('u');
    try std.testing.expectEqualStrings("Helix: earlier history unavailable", history.window.message.?);
    try history.sendAlt('U');
    try std.testing.expectEqualStrings("Helix: later history unavailable", history.window.message.?);
    try history.sendChar('g');
    try history.sendChar('.');
    try history.sendChar('g');
    try history.sendChar('w');
    try std.testing.expectEqual(@as(usize, 1), history.window.word_hint_requests);
    try history.sendChar('|');
    try std.testing.expectEqualStrings("Helix: shell commands unavailable", history.window.message.?);
    try history.sendChar('$');
    try std.testing.expectEqualStrings("Helix: shell commands unavailable", history.window.message.?);
    try history.sendCtrl('z');
    try std.testing.expectEqualStrings("workbench.action.suspend", history.commands.last.?);

    const window = try Harness.init(std.testing.allocator, "abc");
    defer window.deinit();
    try window.sendCtrl('w');
    try window.sendChar('t');
    try std.testing.expectEqualStrings("Helix: window command unavailable", window.window.message.?);

    const space = try Harness.init(std.testing.allocator, "abc");
    defer space.deinit();
    try space.sendChar(' ');
    try space.sendChar('j');
    try std.testing.expectEqualStrings("Helix: command unavailable", space.window.message.?);

    const bracket = try Harness.init(std.testing.allocator, "abc");
    defer bracket.deinit();
    try bracket.sendChar('[');
    try bracket.sendChar('p');
    try std.testing.expectEqualStrings("Helix: unimpaired motion unavailable", bracket.window.message.?);
}

test "Helix: documented TUI aliases stay available" {
    const zero = try Harness.init(std.testing.allocator, "abc");
    defer zero.deinit();
    try zero.sendChar('l');
    try zero.sendChar('l');
    try zero.sendChar('0');
    try std.testing.expectEqual(Position.init(1, 1), zero.cursor());

    const caret = try Harness.init(std.testing.allocator, "  abc");
    defer caret.deinit();
    try caret.sendChar('l');
    try caret.sendChar('l');
    try caret.sendChar('l');
    try caret.sendChar('^');
    try std.testing.expectEqual(Position.init(1, 3), caret.cursor());

    const bounds = try Harness.init(std.testing.allocator, "one\ntwo");
    defer bounds.deinit();
    try bounds.sendChar('V');
    try bounds.sendChar('d');
    try bounds.expectValue("two");

    const newline = try Harness.init(std.testing.allocator, "abc\ndef");
    defer newline.deinit();
    try newline.send(.enter);
    try std.testing.expectEqual(Position.init(2, 1), newline.cursor());

    const backspace = try Harness.init(std.testing.allocator, "abc");
    defer backspace.deinit();
    try backspace.sendChar('l');
    try backspace.send(.backspace);
    try std.testing.expectEqual(Position.init(1, 1), backspace.cursor());

    const delete = try Harness.init(std.testing.allocator, "abc");
    defer delete.deinit();
    try delete.send(.delete);
    try delete.expectValue("bc");

    const redo = try Harness.init(std.testing.allocator, "abc");
    defer redo.deinit();
    try redo.sendChar('i');
    try redo.sendText("X");
    try redo.send(.escape);
    try redo.sendChar('u');
    try redo.expectValue("abc");
    try redo.sendCtrl('r');
    try redo.expectValue("Xabc");
}

test "Helix: a on the final grapheme appends a line ending" {
    const h = try Harness.init(std.testing.allocator, "abc");
    defer h.deinit();
    try h.sendChar('g');
    try h.sendChar('l');
    try h.sendChar('a');
    try h.sendText("X");
    try h.send(.escape);
    try h.expectValue("abcX\n");
}

test "Helix: g. jumps to the last edit position from undo history" {
    const insert = try Harness.init(std.testing.allocator, "abc");
    defer insert.deinit();
    try insert.sendChar('i');
    try insert.sendText("XY");
    try insert.send(.escape);
    try insert.sendChar('g');
    try insert.sendChar('l');
    try insert.sendChar('g');
    try insert.sendChar('.');
    try std.testing.expectEqual(Position.init(1, 3), insert.cursor());

    const replacement = try Harness.init(std.testing.allocator, "abc");
    defer replacement.deinit();
    try replacement.sendChar('r');
    try replacement.sendChar('X');
    try replacement.sendChar('g');
    try replacement.sendChar('l');
    try replacement.sendChar('g');
    try replacement.sendChar('.');
    try std.testing.expectEqual(Position.init(1, 2), replacement.cursor());

    const undo = try Harness.init(std.testing.allocator, "abc");
    defer undo.deinit();
    try undo.sendChar('i');
    try undo.sendText("X");
    try undo.send(.escape);
    try undo.sendChar('i');
    try undo.sendText("Y");
    try undo.send(.escape);
    try undo.sendChar('u');
    try undo.sendChar('g');
    try undo.sendChar('l');
    try undo.sendChar('g');
    try undo.sendChar('.');
    try std.testing.expectEqual(Position.init(1, 2), undo.cursor());

    const empty = try Harness.init(std.testing.allocator, "abc");
    defer empty.deinit();
    try empty.sendChar('g');
    try empty.sendChar('l');
    try empty.sendChar('g');
    try empty.sendChar('.');
    try std.testing.expectEqual(Position.init(1, 3), empty.cursor());
}
