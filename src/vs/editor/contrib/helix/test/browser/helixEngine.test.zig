// Native Helix integration and internal contracts. Record reference key
// sequences in ../data/oracle/. Replay seeds a block selection by editing a
// scratch buffer, so fresh undo history and bare editor points are tested here.
const std = @import("std");
const ui = @import("ui");
const Mode = @import("../../browser/helixEngine.zig").Mode;
const Command = @import("../../browser/helixEngine.zig").Command;
const Position = @import("../../../../common/core/position.zig").Position;
const Range = @import("../../../../common/core/range.zig").Range;
const Selection = @import("../../../../common/core/selection.zig").Selection;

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

test "Helix: search from a bare editor point includes the current match" {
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
    try std.testing.expectEqual(@as(usize, 0), h.highlightCount());

    try h.send(.escape);
    try std.testing.expectEqual(@as(usize, 1), (try h.firstSelection()).startColumn);
    try std.testing.expectEqual(@as(usize, 1), (try h.firstSelection()).endColumn);
    try std.testing.expectEqual(@as(usize, 0), h.highlightCount());
}

test "Helix: selection highlights include the final grapheme without search decorations" {
    const h = try Harness.init(std.testing.allocator, "x ab猫 ab猫 ab犬");
    defer h.deinit();
    const highlighter = h.editor.getContribution(@import("../../../multicursor/browser/multicursor.zig").SelectionHighlighter).?;

    try h.sendChar('/');
    try h.sendText("ab猫");
    try std.testing.expectEqualStrings("ab猫", highlighter.state.?.session.search_text);
    try std.testing.expectEqual(@as(usize, 2), highlighter.state.?.matches.items.len);
    try std.testing.expectEqual(@as(usize, 0), h.highlightCount());
    try h.send(.escape);
    try std.testing.expect(highlighter.state == null);
}

test "Helix: committed search leaves no search decorations and n moves the selection" {
    const h = try Harness.init(std.testing.allocator, "foo bar foo");
    defer h.deinit();

    try h.sendChar('/');
    try h.sendText("foo");
    try h.send(.enter);
    try std.testing.expectEqual(@as(usize, 0), h.highlightCount());
    try std.testing.expectEqualSlices(Selection, &.{Selection.init(1, 1, 1, 4)}, h.engine.selections.items);

    try h.sendChar('n');
    try std.testing.expectEqual(@as(usize, 9), (try h.firstSelection()).startColumn);
    try std.testing.expectEqual(@as(usize, 0), h.highlightCount());
    try std.testing.expectEqualSlices(Selection, &.{Selection.init(1, 9, 1, 12)}, h.engine.selections.items);

    try h.sendChar('N');
    try std.testing.expectEqual(@as(usize, 1), (try h.firstSelection()).startColumn);
    try std.testing.expectEqual(@as(usize, 0), h.highlightCount());
    try std.testing.expectEqualSlices(Selection, &.{Selection.init(1, 1, 1, 4)}, h.engine.selections.items);
}

test "Helix: cancelling a prompt restores the committed selection without search decorations" {
    const h = try Harness.init(std.testing.allocator, "foo bar foo");
    defer h.deinit();

    try h.sendChar('/');
    try h.sendText("foo");
    try h.send(.enter);
    try std.testing.expectEqual(@as(usize, 0), h.highlightCount());
    try std.testing.expectEqualSlices(Selection, &.{Selection.init(1, 1, 1, 4)}, h.engine.selections.items);

    try h.sendChar('/');
    try h.sendText("bar");
    try std.testing.expectEqual(@as(usize, 0), h.highlightCount());
    try std.testing.expectEqualSlices(Selection, &.{Selection.init(1, 5, 1, 8)}, h.engine.selections.items);

    try h.send(.escape);
    try std.testing.expectEqual(@as(usize, 0), h.highlightCount());
    try std.testing.expectEqualSlices(Selection, &.{Selection.init(1, 1, 1, 4)}, h.engine.selections.items);
}

test "Helix: search input edits preview the match and invalid submission preserves the last search" {
    const h = try Harness.init(std.testing.allocator, "foo bar foo");
    defer h.deinit();
    try h.sendChar('/');
    try h.sendText("foo");
    try h.send(.enter);
    try std.testing.expectEqualSlices(Selection, &.{Selection.init(1, 1, 1, 4)}, h.engine.selections.items);
    try h.sendChar('?');
    try h.sendText("br");
    try h.send(.left);
    try h.sendChar('a');
    try std.testing.expectEqual(@as(usize, 0), h.highlightCount());
    try std.testing.expectEqualSlices(Selection, &.{Selection.init(1, 5, 1, 8)}, h.engine.selections.items);
    try h.sendChar('[');
    try std.testing.expect(h.window.message == null);
    try std.testing.expectEqual(@as(usize, 0), h.highlightCount());
    try std.testing.expectEqualSlices(Selection, &.{Selection.init(1, 1, 1, 4)}, h.engine.selections.items);
    try h.send(.enter);
    try std.testing.expectEqualStrings("invalid regex", h.window.message.?);
    try std.testing.expectEqualStrings("foo", h.engine.last_search.items);
    try std.testing.expectEqual(@as(usize, 0), h.highlightCount());
    try std.testing.expectEqualSlices(Selection, &.{Selection.init(1, 1, 1, 4)}, h.engine.selections.items);
}

test "Helix: search in select mode previews and commits an extended selection" {
    const h = try Harness.init(std.testing.allocator, "foo bar foo");
    defer h.deinit();

    try h.sendChar('v');
    try h.sendChar('/');
    try h.sendText("bar");
    try std.testing.expectEqual(@as(usize, 2), try h.selectionCount());
    try std.testing.expectEqual(@as(usize, 0), h.highlightCount());
    var found_match = false;
    for (h.engine.selections.items) |selection| {
        if (selection.startLineNumber == 1 and selection.startColumn == 5 and
            selection.endLineNumber == 1 and selection.endColumn == 8) found_match = true;
    }
    try std.testing.expect(found_match);
    try h.send(.enter);
    try std.testing.expectEqual(@as(usize, 2), try h.selectionCount());
    try std.testing.expectEqual(@as(usize, 0), h.highlightCount());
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

test "Helix: Ctrl-c dispatches the comment command" {
    const h = try Harness.init(std.testing.allocator, "abc");
    defer h.deinit();
    try h.sendCtrl('c');
    try std.testing.expectEqualStrings("editor.action.commentLine", h.commands.last.?);
    try h.expectValue("abc");
}

test "Helix: goto mode dispatches the LSP navigation commands" {
    const cases = [_]struct { keys: []const u8, named: Command, command: []const u8 }{
        .{ .keys = "gd", .named = .goto_definition, .command = "editor.action.revealDefinition" },
        .{ .keys = "gD", .named = .goto_declaration, .command = "editor.action.revealDeclaration" },
        .{ .keys = "gy", .named = .goto_type_definition, .command = "editor.action.goToTypeDefinition" },
        .{ .keys = "gr", .named = .goto_reference, .command = "editor.action.goToReferences" },
        .{ .keys = "gi", .named = .goto_implementation, .command = "editor.action.goToImplementation" },
    };
    for (cases) |case| {
        const h = try Harness.init(std.testing.allocator, "abc");
        defer h.deinit();
        for (case.keys) |key| try h.sendChar(key);
        try std.testing.expectEqualStrings(case.command, h.commands.last.?);
        try std.testing.expectEqual(Mode.normal, h.mode());

        const named = try Harness.init(std.testing.allocator, "abc");
        defer named.deinit();
        try named.engine.executeCommand(case.named);
        try std.testing.expectEqualStrings(case.command, named.commands.last.?);
        try std.testing.expectEqual(h.history.records, named.history.records);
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
        .{ .key = 'D', .command = "workbench.actions.view.problems" },
        .{ .key = 'a', .command = "editor.action.codeAction" },
        .{ .key = 'r', .command = "editor.action.rename" },
        .{ .key = 'k', .command = "editor.action.showHover" },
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

    const named = try Harness.init(std.testing.allocator, "abc");
    defer named.deinit();
    try named.engine.executeCommand(.goto_next_diag);
    try std.testing.expectEqualStrings(next.commands.last.?, named.commands.last.?);
    try named.engine.executeCommand(.goto_prev_diag);
    try std.testing.expectEqualStrings(previous.commands.last.?, named.commands.last.?);
    try named.sendChar('2');
    try named.engine.executeCommand(.repeat_last_motion);
    try std.testing.expectEqual(@as(usize, 4), named.commands.calls);
    try std.testing.expectEqualStrings(previous.commands.last.?, named.commands.last.?);
    try std.testing.expectEqual(@as(usize, 0), named.history.records);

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

test "Helix: indent follows the editor space settings" {
    const indent = try Harness.init(std.testing.allocator, "one\ntwo");
    defer indent.deinit();
    try indent.sendChar('x');
    try indent.sendChar('>');
    const indented = try indent.value();
    defer indent.allocator.free(indented);
    try std.testing.expect(std.mem.startsWith(u8, indented, "    one\ntwo"));
}

test "Helix: star sets a word-boundary search" {
    const h = try Harness.init(std.testing.allocator, "foo bar foo");
    defer h.deinit();
    try h.sendChar('*');
    try std.testing.expectEqualStrings("\\bfoo\\b", h.engine.last_search.items);
    try h.sendChar('n');
    try std.testing.expectEqual(@as(usize, 9), (try h.firstSelection()).startColumn);
}

test "Helix: command line quit, edit and reload" {
    const close = try Harness.init(std.testing.allocator, "abc");
    defer close.deinit();
    try close.sendChar(':');
    try close.sendText("q");
    try close.send(.enter);
    try std.testing.expect(close.window.closed_group);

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

test "Helix: Alt-* sets the search pattern without word boundaries" {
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

test "Helix: command line buffer and window commands" {
    const wq = try Harness.init(std.testing.allocator, "abc");
    defer wq.deinit();
    try wq.sendChar(':');
    try wq.sendText("wq");
    try wq.send(.enter);
    try std.testing.expectEqual(@as(usize, 2), wq.commands.count);
    try std.testing.expectEqualStrings("workbench.action.files.save", wq.commands.ids[0]);
    try std.testing.expectEqualStrings("helix.closeGroup", wq.commands.ids[1]);

    const deferred = try Harness.init(std.testing.allocator, "abc");
    defer deferred.deinit();
    deferred.commands.defer_completion = true;
    try deferred.sendChar(':');
    try deferred.sendText("wq");
    try deferred.send(.enter);
    try std.testing.expectEqual(@as(usize, 1), deferred.commands.count);
    deferred.commands.pending.?.finish(deferred.commands.pending.?.context, null);
    try std.testing.expectEqual(@as(usize, 2), deferred.commands.count);
    try std.testing.expectEqualStrings("helix.closeGroup", deferred.commands.ids[1]);

    const failed = try Harness.init(std.testing.allocator, "abc");
    defer failed.deinit();
    failed.commands.fail_completion = true;
    try failed.sendChar(':');
    try failed.sendText("wq");
    try failed.send(.enter);
    try std.testing.expectEqual(@as(usize, 1), failed.commands.count);

    const split = try Harness.init(std.testing.allocator, "abc");
    defer split.deinit();
    try split.sendCtrl('w');
    try split.sendChar('q');
    try std.testing.expect(split.window.closed_group);

    const comment = try Harness.init(std.testing.allocator, "abc");
    defer comment.deinit();
    try comment.sendChar(' ');
    try comment.sendChar('c');
    try std.testing.expectEqualStrings("editor.action.commentLine", comment.commands.last.?);
}

test "Helix: Shift-Tab inserts a tab in insert mode" {
    const h = try Harness.init(std.testing.allocator, "abc");
    defer h.deinit();
    try h.sendChar('i');
    try h.send(.backtab);
    try h.send(.escape);
    try h.expectValue("\tabc");
}

test "Helix: Alt-* escapes regex metacharacters in the search pattern" {
    const h = try Harness.init(std.testing.allocator, "a.c");
    defer h.deinit();
    try h.sendChar('%');
    try h.sendAlt('*');
    try std.testing.expectEqualStrings("a\\.c", h.engine.last_search.items);
}

test "Helix: outline names cannot stand in for inner symbol ranges" {
    const h = try Harness.init(std.testing.allocator, "abc");
    defer h.deinit();
    try h.sendChar('m');
    try h.sendChar('i');
    try h.sendChar('f');
    try std.testing.expectEqualStrings("Helix: inner symbol range unavailable", h.window.message.?);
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

test "Helix: select previews input edits against the initial selection" {
    // helix-core selection::test_select_on_matches, with the pattern
    // delivered in two batches through the status input.
    const h = try Harness.init(std.testing.allocator, "Nobody expects the Spanish inquisition");
    defer h.deinit();
    try h.sendChar('%');
    const original = h.primarySelection();
    try h.sendChar('v');
    try h.sendChar('s');
    try h.sendText("[A-Z]");
    try std.testing.expectEqual(2, try h.selectionCount());
    try h.sendText("[a-z]*");
    const expected = [_]Selection{ Selection.init(1, 1, 1, 7), Selection.init(1, 20, 1, 27) };
    try std.testing.expectEqualSlices(Selection, &expected, h.engine.selections.items);
    try h.sendChar('[');
    try std.testing.expectEqualSlices(Selection, &.{original}, h.engine.selections.items);
    try std.testing.expect(h.window.message == null);
    try h.send(.backspace);
    try std.testing.expectEqualSlices(Selection, &expected, h.engine.selections.items);
    try h.sendCtrl('u');
    try std.testing.expectEqualSlices(Selection, &.{original}, h.engine.selections.items);
    try h.sendText("missing");
    try std.testing.expectEqualSlices(Selection, &.{original}, h.engine.selections.items);
    try h.sendCtrl('u');
    try h.sendText("[A-Z][a-z]*");
    try h.send(.escape);
    try std.testing.expectEqual(Mode.select, h.mode());
    try std.testing.expectEqualSlices(Selection, &.{original}, h.engine.selections.items);
}

test "Helix: split preview matches split_regex before Enter and survives caret edits" {
    const h = try Harness.init(std.testing.allocator, "ab,cd,ef\n");
    defer h.deinit();
    try h.sendChar('f');
    try h.sendChar('f');
    try h.sendChar('S');
    try h.sendChar(',');
    const expected = [_]Selection{ Selection.init(1, 1, 1, 3), Selection.init(1, 4, 1, 6), Selection.init(1, 7, 1, 9) };
    try std.testing.expectEqualSlices(Selection, &expected, h.engine.selections.items);
    try h.send(.home);
    try h.sendChar('x');
    try std.testing.expectEqual(1, try h.selectionCount());
    try h.send(.backspace);
    try std.testing.expectEqualSlices(Selection, &expected, h.engine.selections.items);
    try h.send(.enter);
    try std.testing.expectEqualSlices(Selection, &expected, h.engine.selections.items);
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
// Terminal input, command dispatch and editor-specific state.
// ---------------------------------------------------------------------------

test "Helix: equals formats the selected lines" {
    const h = try Harness.init(std.testing.allocator, "one\ntwo");
    defer h.deinit();
    try h.sendChar('x');
    try h.sendChar('=');
    try std.testing.expectEqualStrings("editor.action.formatSelection", h.commands.last.?);
    try std.testing.expectEqual(Selection.init(1, 1, 1, 4), try h.firstSelection());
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

test "Helix: counts repeat history navigation and buffer switching" {
    const h = try Harness.init(std.testing.allocator, "abc");
    defer h.deinit();

    try h.sendChar('2');
    try h.send(.tab);
    try std.testing.expectEqual(@as(usize, 2), h.history.forward);

    try h.sendChar('3');
    try h.sendCtrl('i');
    try std.testing.expectEqual(@as(usize, 5), h.history.forward);

    try h.sendChar('2');
    try h.sendCtrl('o');
    try std.testing.expectEqual(@as(usize, 2), h.history.back);

    try h.sendChar('2');
    try h.sendChar('g');
    try h.sendChar('n');
    try std.testing.expectEqual(@as(isize, 2), h.window.tab_delta);

    try h.sendChar('3');
    try h.sendChar('g');
    try h.sendChar('p');
    try std.testing.expectEqual(@as(isize, -3), h.window.tab_delta);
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

test "Helix: remove primary with one selection reports an error and keeps it" {
    const h = try Harness.init(std.testing.allocator, "abc");
    defer h.deinit();
    try h.sendAlt(',');
    try std.testing.expectEqual(@as(usize, 1), try h.selectionCount());
    try std.testing.expectEqual(Position.init(1, 1), (try h.firstSelection()).getSelectionStart());
    try std.testing.expectEqual(Position.init(1, 1), (try h.firstSelection()).getPosition());
    try std.testing.expectEqualStrings("no selections remaining", h.window.message.?);
}

test "Helix: shell prompt owns pending keys until cancelled" {
    const empty = try Harness.init(std.testing.allocator, "abc");
    defer empty.deinit();
    try empty.sendChar('%');
    try empty.sendChar(';');
    try empty.sendChar('$');
    try empty.sendChar('l');
    try empty.sendChar('r');
    try empty.sendChar('X');
    try std.testing.expectEqualStrings("lrX", empty.engine.command_line.input.getValue());
    try empty.send(.escape);
    try empty.expectValue("abc");
}

test "Helix: insert Alt-Backspace and Alt-Delete delete words" {
    const before = try Harness.init(std.testing.allocator, "one two");
    defer before.deinit();
    try before.sendChar('A');
    const alt_backspace = ui.KeyEvent{ .key = .backspace, .mods = .{ .alt = true } };
    try before.sendEvent(alt_backspace);
    try before.expectValue("one ");

    const alt_delete = try Harness.init(std.testing.allocator, "one two");
    defer alt_delete.deinit();
    try alt_delete.sendChar('i');
    const alt_del = ui.KeyEvent{ .key = .delete, .mods = .{ .alt = true } };
    try alt_delete.sendEvent(alt_del);
    try alt_delete.expectValue(" two");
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

// The public entry point must skip the prefix key without losing a count
// or leaving the engine in a minor mode. Compare both paths directly.
test "Helix: named navigation consumes counts and finishes like its default binding" {
    const allocator = std.testing.allocator;
    const text = try fillLines(allocator, "abcdefg\n", 80);
    defer allocator.free(text);
    const cases = [_]struct { count: ?u8 = null, keys: []const u8, command: Command }{
        .{ .count = '5', .keys = "g|", .command = .goto_column },
        .{ .count = '3', .keys = "gj", .command = .move_line_down },
        .{ .keys = "gc", .command = .goto_window_center },
        .{ .keys = "zz", .command = .align_view_center },
    };
    for (cases) |case| {
        const keys = try Harness.initWithSize(allocator, text, 60, 30);
        defer keys.deinit();
        const named = try Harness.initWithSize(allocator, text, 60, 30);
        defer named.deinit();
        for ([_]*Harness{ keys, named }) |h| {
            try h.editor.setCursorPosition(Position.init(40, 2));
            _ = h.editor.setTopViewLine(31);
            if (case.count) |digit| try h.sendChar(digit);
        }
        for (case.keys) |key| try keys.sendChar(key);
        try named.engine.executeCommand(case.command);
        try std.testing.expectEqual(keys.cursor(), named.cursor());
        try std.testing.expectEqual(keys.editor.topViewLine(), named.editor.topViewLine());
        try std.testing.expectEqual(keys.mode(), named.mode());
        try std.testing.expectEqualStrings("", named.engine.pendingStatus());
    }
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
    try std.testing.expectEqual(@as(usize, 40), h.cursor().lineNumber);
    try h.sendChar('g');
    try h.sendChar('c');
    try std.testing.expectEqual(@as(usize, 40), h.cursor().lineNumber);
    try h.sendChar('g');
    try h.sendChar('b');
    try std.testing.expectEqual(@as(usize, 41), h.cursor().lineNumber);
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

test "Helix: window mode dispatches navigation and layout commands" {
    const cases = [_]struct { key: u21, command: []const u8 }{
        .{ .key = 'w', .command = "workbench.action.navigateEditorGroups" },
        .{ .key = 'v', .command = "workbench.action.splitEditorRight" },
        .{ .key = 's', .command = "workbench.action.splitEditorDown" },
        .{ .key = 'h', .command = "workbench.action.navigateLeft" },
        .{ .key = 'l', .command = "workbench.action.navigateRight" },
        .{ .key = 'j', .command = "workbench.action.navigateDown" },
        .{ .key = 'k', .command = "workbench.action.navigateUp" },
        .{ .key = 'o', .command = "workbench.action.joinAllGroups" },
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
    try std.testing.expect(close.window.closed_group);
}

test "Helix: space mode dispatches its commands" {
    const cases = [_]struct { key: u21, command: []const u8 }{
        .{ .key = 'f', .command = "workbench.action.quickOpen" },
        .{ .key = 'e', .command = "workbench.view.explorer" },
        .{ .key = 's', .command = "workbench.action.gotoSymbol" },
        .{ .key = 'S', .command = "workbench.action.showAllSymbols" },
        .{ .key = '/', .command = "workbench.action.findInFiles" },
        .{ .key = 'a', .command = "editor.action.codeAction" },
        .{ .key = 'r', .command = "editor.action.rename" },
        .{ .key = 'k', .command = "editor.action.showHover" },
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

test "Helix: keep and remove preview multiple selections and reset cancels the input" {
    // Preview the key_keep_selections and key_remove_selections cassettes
    // before submission, then simulate a click outside the input.
    const h = try Harness.init(std.testing.allocator, "a b c");
    defer h.deinit();
    try h.sendChar('%');
    try h.sendChar('s');
    try h.sendText("a|b|c");
    try h.send(.enter);
    const original = try h.selections();
    defer h.allocator.free(original);
    for ([_]bool{ false, true }) |remove| {
        if (remove) try h.sendAlt('K') else try h.sendChar('K');
        try h.sendChar('a');
        try std.testing.expectEqualSlices(Selection, if (remove) original[1..] else original[0..1], h.engine.selections.items);
        h.engine.resetInteractionState();
        try std.testing.expect(!h.engine.hasPrompt());
        try std.testing.expectEqualSlices(Selection, original, h.engine.selections.items);
    }
}

test "Helix: K with no matches reports an error and keeps the selections" {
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

test "Helix: Alt-. repeats diagnostic command dispatch" {
    const bracket = try Harness.init(std.testing.allocator, "abc");
    defer bracket.deinit();
    try bracket.sendChar('[');
    try bracket.sendChar('d');
    try std.testing.expectEqual(@as(usize, 1), bracket.commands.calls);
    try bracket.sendAlt('.');
    try std.testing.expectEqual(@as(usize, 2), bracket.commands.calls);
    try std.testing.expectEqualStrings("editor.action.marker.prev", bracket.commands.last.?);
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

test "Helix: history, word hints, shell prompts and unavailable host actions" {
    const history = try Harness.init(std.testing.allocator, "abc");
    defer history.deinit();
    try history.sendChar('d');
    try history.sendAlt('u');
    try history.expectValue("abc");
    try history.sendAlt('U');
    try history.expectValue("bc");
    try history.sendChar('g');
    try history.sendChar('.');
    try history.sendChar('g');
    try history.sendChar('w');
    try std.testing.expectEqualStrings("minecode.action.focusHints", history.commands.last.?);
    try history.sendChar('|');
    try std.testing.expectEqualStrings("pipe:", history.engine.statusText());
    try history.send(.escape);
    try history.sendChar('$');
    try std.testing.expectEqualStrings("keep-pipe:", history.engine.statusText());
    try history.send(.escape);
    try history.sendCtrl('z');
    try std.testing.expectEqualStrings("workbench.action.suspend", history.commands.last.?);

    const window = try Harness.init(std.testing.allocator, "abc");
    defer window.deinit();
    try window.sendCtrl('w');
    try window.sendChar('t');
    try std.testing.expectEqualStrings("Helix: command unavailable", window.window.message.?);

    const space = try Harness.init(std.testing.allocator, "abc");
    defer space.deinit();
    try space.sendChar(' ');
    try space.sendChar('j');
    try std.testing.expectEqualStrings("Helix: command unavailable", space.window.message.?);

    const bracket = try Harness.init(std.testing.allocator, "abc");
    defer bracket.deinit();
    try bracket.sendChar('[');
    try bracket.sendChar('?');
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

test "Helix: 1,000-cursor motions, regex select, edits, and insert typing" {
    const allocator = std.testing.allocator;
    const count: usize = 1000;
    const line_lf = "alpha beta gamma\n";
    const line_crlf = "alpha beta gamma\r\n";

    // Build 1,000-line LF and CRLF buffers.
    const text_lf = try allocator.alloc(u8, line_lf.len * count);
    defer allocator.free(text_lf);
    for (0..count) |i| @memcpy(text_lf[i * line_lf.len ..][0..line_lf.len], line_lf);

    const text_crlf = try allocator.alloc(u8, line_crlf.len * count);
    defer allocator.free(text_crlf);
    for (0..count) |i| @memcpy(text_crlf[i * line_crlf.len ..][0..line_crlf.len], line_crlf);

    // 1. %s/alpha produces 1,000 selections on both LF and CRLF.
    for ([_][]const u8{ text_lf, text_crlf }) |doc| {
        const h = try Harness.init(allocator, doc);
        defer h.deinit();
        try h.sendChar('%');
        try h.sendChar('s');
        try h.sendText("alpha");
        try h.send(.enter);
        try std.testing.expectEqual(count, try h.selectionCount());
    }

    // 2. 999C, motions, K filter, >, r, d, and insert-mode typing + Esc.
    {
        const h = try Harness.init(allocator, text_lf);
        defer h.deinit();
        for ("999") |d| try h.sendChar(d);
        try h.sendChar('C');
        try std.testing.expectEqual(count, try h.selectionCount());

        // Motions preserve all 1,000 cursors.
        try h.sendChar('l');
        try h.sendChar('w');
        try h.sendChar('b');
        try h.sendChar('g');
        try h.sendChar('h');
        try std.testing.expectEqual(count, try h.selectionCount());

        // Select full lines via Alt-s and filter with K.
        try h.sendChar('%');
        try h.sendAlt('s');
        try std.testing.expectEqual(count, try h.selectionCount());
        try h.sendChar('K');
        try h.sendText("beta");
        try h.send(.enter);
        try std.testing.expectEqual(count, try h.selectionCount());

        // Indent all 1,000 lines, then go to line start and replace first char.
        try h.sendChar('>');
        try h.sendChar('g');
        try h.sendChar('h');
        try h.sendChar('r');
        try h.sendChar('!');
        try h.sendChar('d');

        // Enter insert mode, type "xy", and return to normal mode.
        try h.sendChar('i');
        try h.sendChar('x');
        try h.sendChar('y');
        try h.send(.escape);
        try std.testing.expectEqual(count, try h.selectionCount());

        // Verify first and last lines received the exact edits (indent 4 spaces, replace col 1 ' '->'!', delete '!', insert "xy").
        const expected_line = "xy   alpha beta gamma";
        const first_line = try h.editor.model.getLineContent(1);
        defer first_line.deinit();
        try std.testing.expectEqualStrings(expected_line, first_line.items);
        const last_line = try h.editor.model.getLineContent(count);
        defer last_line.deinit();
        try std.testing.expectEqualStrings(expected_line, last_line.items);
    }
}

test "Helix: named language, picker and window commands use the registered actions" {
    const cases = [_]struct { Command, []const u8 }{
        .{ .hover, "editor.action.showHover" },
        .{ .rename_symbol, "editor.action.rename" },
        .{ .code_action, "editor.action.codeAction" },
        .{ .symbol_picker, "workbench.action.gotoSymbol" },
        .{ .workspace_symbol_picker, "workbench.action.showAllSymbols" },
        .{ .global_search, "workbench.action.findInFiles" },
        .{ .file_picker, "workbench.action.quickOpen" },
        .{ .file_explorer, "workbench.view.explorer" },
        .{ .command_palette, "workbench.action.showCommands" },
        .{ .jump_view_left, "workbench.action.navigateLeft" },
        .{ .jump_view_right, "workbench.action.navigateRight" },
        .{ .jump_view_up, "workbench.action.navigateUp" },
        .{ .jump_view_down, "workbench.action.navigateDown" },
        .{ .hsplit, "workbench.action.splitEditorDown" },
        .{ .vsplit, "workbench.action.splitEditorRight" },
        .{ .rotate_view, "workbench.action.navigateEditorGroups" },
        .{ .toggle_line_comments, "editor.action.commentLine" },
        .{ .toggle_block_comments, "editor.action.blockComment" },
    };
    for (cases) |case| {
        const h = try Harness.init(std.testing.allocator, "abc");
        defer h.deinit();
        try h.engine.executeCommand(case[0]);
        try std.testing.expectEqualStrings(case[1], h.commands.last.?);
    }

    const h = try Harness.init(std.testing.allocator, "abc");
    defer h.deinit();
    try h.engine.executeCommand(.insert_mode);
    try h.engine.executeCommand(.completion);
    try std.testing.expectEqualStrings("editor.action.triggerSuggest", h.commands.last.?);
    try std.testing.expectEqual(Mode.insert, h.mode());
    try h.engine.executeCommand(.signature_help);
    try std.testing.expectEqualStrings("editor.action.triggerParameterHints", h.commands.last.?);
    try std.testing.expectEqual(Mode.insert, h.mode());
}

test "Helix: named navigation passes counts, history and file selections to the host" {
    const h = try Harness.init(std.testing.allocator, "other.txt");
    defer h.deinit();
    try h.engine.executeCommand(.save_selection);
    try std.testing.expectEqual(@as(usize, 1), h.history.records);
    try h.sendChar('2');
    try h.engine.executeCommand(.jump_backward);
    try h.engine.executeCommand(.jump_forward);
    try std.testing.expectEqual(@as(usize, 2), h.history.back);
    try std.testing.expectEqual(@as(usize, 1), h.history.forward);
    try h.sendChar('3');
    try h.engine.executeCommand(.goto_previous_buffer);
    try std.testing.expectEqual(@as(isize, -3), h.window.tab_delta);
    try h.engine.executeCommand(.goto_next_buffer);
    try std.testing.expectEqual(@as(isize, 1), h.window.tab_delta);
    try h.engine.executeCommand(.select_all);
    try h.engine.executeCommand(.goto_file);
    try std.testing.expectEqualStrings("other.txt", h.window.opened_path.?);
    try h.engine.executeCommand(.wclose);
    try std.testing.expect(h.window.closed_group);
}

test "Helix: Space clipboard bindings use the live system register" {
    const h = try Harness.init(std.testing.allocator, "a bb");
    defer h.deinit();
    try h.engine.setSelections(&.{ Selection.init(1, 1, 1, 2), Selection.init(1, 3, 1, 5) });
    try h.sendChar(' ');
    try h.sendChar('y');
    try std.testing.expectEqualStrings("a\nbb", h.clipboard.value());
    try h.sendChar(' ');
    try h.sendChar('Y');
    try std.testing.expectEqualStrings("a", h.clipboard.value());
    for ("pPR", [_][]const u8{ "a!bc", "!abc", "!bc" }) |ch, expected| {
        const edit = try Harness.init(std.testing.allocator, "abc");
        defer edit.deinit();
        try edit.clipboard.set("!");
        try edit.sendChar(' ');
        try edit.sendChar(ch);
        try edit.expectValue(expected);
        try std.testing.expectEqual(Mode.normal, edit.mode());
    }
}

test "Helix: clipboard yanks distinguish primary, separate and joined fragments" {
    const cases = [_]struct { u8, Command, Command, Command }{
        .{ '+', .yank_to_clipboard, .yank_joined_to_clipboard, .yank_main_selection_to_clipboard },
        .{ '*', .yank_to_primary_clipboard, .yank_joined_to_primary_clipboard, .yank_main_selection_to_primary_clipboard },
    };
    for (cases) |case| {
        const h = try Harness.init(std.testing.allocator, "a bb");
        defer h.deinit();
        try h.engine.setSelections(&.{ Selection.init(1, 1, 1, 2), Selection.init(1, 3, 1, 5) });
        try h.engine.executeCommand(.rotate_selections_last);
        try h.engine.executeCommand(case[3]);
        try std.testing.expectEqualStrings("bb", h.clipboard.value());
        try h.engine.executeCommand(case[1]);
        try std.testing.expectEqualStrings("a\nbb", h.clipboard.value());
        try std.testing.expectEqual(@as(usize, 2), h.engine.registers.named.get(case[0]).?.entries.items.len);
        try h.engine.executeCommand(case[2]);
        try std.testing.expectEqualStrings("a\nbb", h.clipboard.value());
        try std.testing.expectEqual(@as(usize, 1), h.engine.registers.named.get(case[0]).?.entries.items.len);
        try h.engine.executeCommand(.rotate_selections_first);
        try h.engine.executeCommand(case[3]);
        try std.testing.expectEqualStrings("a", h.clipboard.value());
        try h.engine.executeCommand(.yank_joined);
        const entries = h.engine.registers.unnamed.entries.items;
        try std.testing.expectEqual(@as(usize, 1), entries.len);
        try std.testing.expectEqualStrings("a\nbb", entries[0].text);
    }
}

test "Helix: named clipboard edits read the same live register as explicit keys" {
    const cases = [_]struct { Command, u8, u8 }{
        .{ .paste_clipboard_before, '+', 'P' },
        .{ .paste_clipboard_after, '+', 'p' },
        .{ .replace_selections_with_clipboard, '+', 'R' },
        .{ .paste_primary_clipboard_before, '*', 'P' },
        .{ .paste_primary_clipboard_after, '*', 'p' },
        .{ .replace_selections_with_primary_clipboard, '*', 'R' },
    };
    for (cases) |case| {
        const keyed = try Harness.init(std.testing.allocator, "abc");
        defer keyed.deinit();
        const named = try Harness.init(std.testing.allocator, "abc");
        defer named.deinit();
        for ([_]*Harness{ keyed, named }) |h| {
            try h.clipboard.set("é");
            try h.sendChar('l');
        }
        try keyed.sendChar('"');
        try keyed.sendChar(case[1]);
        try keyed.sendChar(case[2]);
        try named.engine.executeCommand(case[0]);
        const value = try keyed.value();
        defer std.testing.allocator.free(value);
        try std.testing.expect(std.mem.indexOf(u8, value, "é") != null);
        try named.expectValue(value);
        try std.testing.expectEqual(try keyed.firstSelection(), try named.firstSelection());
    }
}

// These commands need custom mappings that the default-key cassette format
// cannot express. Checked with hx 25.07.1 using Z for reversal, V/G for the
// two previous-word ends and Ctrl-k for the insert checkpoint.
test "Helix: named reversal respects count groups and a noninitial primary" {
    const h = try Harness.init(std.testing.allocator, "a bb ccc dddd\n");
    defer h.deinit();
    try h.engine.setSelections(&.{
        Selection.init(1, 3, 1, 5),
        Selection.init(1, 1, 1, 2),
        Selection.init(1, 6, 1, 9),
        Selection.init(1, 10, 1, 14),
    });
    try h.sendChar('2');
    try h.engine.executeCommand(.reverse_selection_contents);
    try h.expectValue("bb a dddd ccc\n");
    try h.engine.executeCommand(.undo);
    try h.engine.executeCommand(.reverse_selection_contents);
    try h.expectValue("dddd ccc bb a\n");
}

test "Helix: named previous word ends distinguish punctuation" {
    const cases = [_]struct { Command, []const u8 }{
        .{ .move_prev_word_end, "foo bar-\n" },
        .{ .move_prev_long_word_end, "foo\n" },
    };
    for (cases) |case| {
        const h = try Harness.init(std.testing.allocator, "foo bar-baz\n");
        defer h.deinit();
        try h.engine.executeCommand(.goto_line_end);
        try h.engine.executeCommand(case[0]);
        try h.engine.executeCommand(.delete_selection);
        try h.expectValue(case[1]);
    }
}

test "Helix: a named insert checkpoint seals the preceding undo group" {
    const h = try Harness.init(std.testing.allocator, "abc\n");
    defer h.deinit();
    try h.engine.executeCommand(.insert_mode);
    try h.sendChar('X');
    try h.engine.executeCommand(.commit_undo_checkpoint);
    try std.testing.expectEqual(Mode.insert, h.mode());
    try h.sendChar('Y');
    try h.send(.escape);
    try h.engine.executeCommand(.undo);
    try h.expectValue("Xabc\n");
}

// The default-key recorder cannot name arbitrary commands. These edits
// were captured with custom mappings in Helix 25.07.1. Each prefix positions
// the cursor or sets a count, then d exposes the resulting selection.
test "Helix: subword motions across case changes and underscore runs" {
    const cases = [_]struct { []const u8, Command, []const u8 }{
        .{ "", .move_next_sub_word_start, "Two__threeFour\n" },
        .{ "2", .move_next_sub_word_start, "onethreeFour\n" },
        .{ "2", .move_next_sub_word_end, "one__threeFour\n" },
        .{ "gl2", .move_prev_sub_word_start, "oneTwo__Four\n" },
        .{ "gl2", .move_prev_sub_word_end, "oneTwoFour\n" },
        .{ "2", .extend_next_sub_word_start, "threeFour\n" },
        .{ "2", .extend_next_sub_word_end, "__threeFour\n" },
        .{ "gl2", .extend_prev_sub_word_start, "oneTwo__\n" },
        .{ "gl2", .extend_prev_sub_word_end, "oneTwo\n" },
    };
    for (cases) |case| {
        const h = try Harness.init(std.testing.allocator, "oneTwo__threeFour\n");
        defer h.deinit();
        for (case[0]) |key| try h.sendChar(key);
        try h.engine.executeCommand(case[1]);
        try h.sendChar('d');
        try h.expectValue(case[2]);
    }
    const h = try Harness.init(std.testing.allocator, "çaÉtéTest\n");
    defer h.deinit();
    try h.engine.executeCommand(.move_next_sub_word_start);
    try h.sendChar('d');
    try h.expectValue("ÉtéTest\n");
}

test "Helix: line head reversal, newline, file end and paragraph selections" {
    const cases = [_]struct { []const u8, []const Command, []const u8 }{
        .{ "j", &.{ .extend_line_above, .extend_line }, "\nghi\n\njkl\n" },
        .{ "j2", &.{.extend_line_above}, "\nghi\n\njkl\n" },
        .{ "jj", &.{ .select_line_above, .select_line_above, .select_line_below }, "abc\nghi\n\njkl\n" },
        .{ "j", &.{ .select_line_below, .select_line_below, .select_line_above }, "abc\n\nghi\n\njkl\n" },
        .{ "l", &.{.extend_to_file_end}, "a" },
        .{ "l", &.{.extend_to_line_end_newline}, "adef\n\nghi\n\njkl\n" },
        .{ "j", &.{.goto_next_paragraph}, "abc\nghi\n\njkl\n" },
        .{ "2", &.{.goto_next_paragraph}, "jkl\n" },
        .{ "ge", &.{.goto_prev_paragraph}, "abc\ndef\n\njkl\n" },
        .{ "ge2", &.{.goto_prev_paragraph}, "jkl\n" },
    };
    for (cases) |case| {
        const h = try Harness.init(std.testing.allocator, "abc\ndef\n\nghi\n\njkl\n");
        defer h.deinit();
        for (case[0]) |key| try h.sendChar(key);
        for (case[1]) |command| try h.engine.executeCommand(command);
        try h.sendChar('d');
        try h.expectValue(case[2]);
    }
    const end = try Harness.init(std.testing.allocator, "abc\ndef\n");
    defer end.deinit();
    try end.engine.executeCommand(.goto_file_end);
    try std.testing.expectEqual(Position.init(3, 1), end.cursor());
    try std.testing.expectEqual(@as(usize, 1), end.history.records);

    const spaces = try Harness.init(std.testing.allocator, "one\n \ntwo\n\nthree\n\nfour\n");
    defer spaces.deinit();
    try spaces.sendChar('2');
    try spaces.engine.executeCommand(.goto_next_paragraph);
    try spaces.sendChar('d');
    try spaces.expectValue("four\n");
}

test "Helix: copying registers snapshots fragments before the destination key" {
    const h = try Harness.init(std.testing.allocator, "abc\ndef\n\nghi\n\njkl\n");
    defer h.deinit();
    for ("\"ay") |key| try h.sendChar(key);
    try h.engine.executeCommand(.copy_between_registers);
    try std.testing.expect(h.engine.isCommandPrefix());
    try h.sendChar('a');
    try std.testing.expect(h.engine.isCommandPrefix());
    try h.sendChar('b');
    try std.testing.expect(!h.engine.isCommandPrefix());
    for ("gl\"bp") |key| try h.sendChar(key);
    try h.expectValue("abca\ndef\n\nghi\n\njkl\n");

    try h.clipboard.set("old");
    try h.engine.executeCommand(.copy_between_registers);
    try h.sendChar('+');
    try h.clipboard.set("new");
    try h.sendChar('"');
    try std.testing.expectEqualStrings("old", h.engine.registers.unnamed.entries.items[0].text);
    try h.engine.executeCommand(.copy_between_registers);
    try h.sendChar('+');
    try h.send(.escape);
    try std.testing.expect(!h.engine.isCommandPrefix());
    try std.testing.expectEqualStrings("old", h.engine.registers.unnamed.entries.items[0].text);
}

test "Helix: bounding a search preserves existing boundaries and updates the search register" {
    const h = try Harness.init(std.testing.allocator, "foo foos foo\n");
    defer h.deinit();
    for ("vll") |key| try h.sendChar(key);
    try h.engine.executeCommand(.search_selection);
    try h.engine.executeCommand(.make_search_word_bounded);
    try h.engine.executeCommand(.make_search_word_bounded);
    try std.testing.expectEqualStrings("\\bfoo\\b", h.engine.last_search.items);
    try h.engine.executeCommand(.copy_between_registers);
    try h.sendChar('/');
    try h.sendChar('+');
    try std.testing.expectEqualStrings("\\bfoo\\b", h.clipboard.value());
}

test "Helix: named paging separates scrolling from synchronized cursor motion" {
    const text = try fillLines(std.testing.allocator, "0123456789\n", 80);
    defer std.testing.allocator.free(text);
    const h = try Harness.initWithSize(std.testing.allocator, text, 40, 16);
    defer h.deinit();
    try h.engine.executeCommand(.page_cursor_down);
    try std.testing.expectEqual(17, h.cursor().lineNumber);
    try h.engine.executeCommand(.page_cursor_up);
    try std.testing.expectEqual(1, h.cursor().lineNumber);
    try h.engine.executeCommand(.half_page_down);
    try std.testing.expectEqual(9, h.editor.topViewLine());
    try std.testing.expectEqual(14, h.cursor().lineNumber);
    try h.engine.executeCommand(.half_page_up);
    try std.testing.expectEqual(1, h.editor.topViewLine());
    try std.testing.expectEqual(11, h.cursor().lineNumber);
}

test "Helix: middle alignment centers the block cursor in an unwrapped viewport" {
    const h = try Harness.initWithWidth(std.testing.allocator, &(@as([120]u8, @splat('x'))), 40);
    defer h.deinit();
    h.editor.setWordWrapOverride(.off);
    // The headless harness has no ViewLines pass to report measured width.
    h.editor.viewLayout().setMaxLineWidth(120);
    try h.engine.setSelections(&.{Selection.init(1, 65, 1, 66)});
    try h.engine.executeCommand(.align_view_middle);
    try std.testing.expectEqual(64 - h.editor.textAreaWidth() / 2, h.editor.scrollLeft());
    try std.testing.expectEqual(Position.init(1, 65), h.cursor());
}

test "Helix: named editor, window and snippet actions dispatch through the host" {
    const cases = [_]struct { Command, []const u8 }{
        .{ .swap_view_left, "workbench.action.moveActiveEditorGroupLeft" },
        .{ .swap_view_right, "workbench.action.moveActiveEditorGroupRight" },
        .{ .swap_view_up, "workbench.action.moveActiveEditorGroupUp" },
        .{ .swap_view_down, "workbench.action.moveActiveEditorGroupDown" },
        .{ .rotate_view_reverse, "workbench.action.focusPreviousGroup" },
        .{ .wonly, "workbench.action.joinAllGroups" },
        .{ .workspace_diagnostics_picker, "workbench.actions.view.problems" },
        .{ .@"suspend", "workbench.action.suspend" },
    };
    for (cases) |case| {
        const h = try Harness.init(std.testing.allocator, "abc");
        defer h.deinit();
        try h.engine.executeCommand(case[0]);
        try std.testing.expectEqualStrings(case[1], h.commands.last.?);
    }
    const h = try Harness.init(std.testing.allocator, "abc");
    defer h.deinit();
    try h.engine.executeCommand(.goto_word);
    try std.testing.expectEqualStrings("minecode.action.focusHints", h.commands.last.?);
    try h.engine.executeCommand(.insert_mode);
    try h.engine.executeCommand(.no_op);
    try std.testing.expectEqual(1, h.commands.calls);
    try std.testing.expectEqual(Mode.insert, h.mode());
    try h.engine.executeCommand(.goto_next_tabstop);
    try std.testing.expectEqualStrings("jumpToNextSnippetPlaceholder", h.commands.last.?);
    try h.engine.executeCommand(.goto_prev_tabstop);
    try std.testing.expectEqualStrings("jumpToPrevSnippetPlaceholder", h.commands.last.?);
    try std.testing.expectEqual(Mode.insert, h.mode());
}

test "Helix: opening a file or scratch buffer in a split uses the new group" {
    const cases = [_]struct { Command, Command, []const u8 }{
        .{ .hsplit_new, .goto_file_hsplit, "workbench.action.splitEditorDown" },
        .{ .vsplit_new, .goto_file_vsplit, "workbench.action.splitEditorRight" },
    };
    for (cases) |case| {
        const h = try Harness.init(std.testing.allocator, "other.txt");
        defer h.deinit();
        try h.engine.executeCommand(.select_all);
        try h.engine.executeCommand(case[1]);
        try std.testing.expectEqualStrings(case[2], h.commands.last.?);
        try std.testing.expectEqualStrings("other.txt", h.window.opened_path.?);
        try h.engine.executeCommand(case[0]);
        try std.testing.expectEqual(3, h.commands.calls);
        try std.testing.expectEqualStrings("workbench.action.files.newUntitledFile", h.commands.last.?);
    }
}

test "Helix: diagnostic boundaries select complete markers from the active document" {
    const markers = @import("../../../../../platform/markers/common/markers.zig");
    const MarkerService = @import("../../../../../platform/markers/common/markerService.zig").MarkerService;
    const allocator = std.testing.allocator;
    var service = MarkerService.init(allocator);
    defer service.deinit();
    const h = try Harness.init(allocator, "abc\ndef\nghi\n");
    defer h.deinit();
    h.editor.marker_service = &service;
    var resource = try markers.Resource.fromUri(allocator, h.editor.model.uri());
    defer resource.deinit(allocator);
    try service.changeOne("test", resource, &.{
        .{ .message = "last", .start_line_number = 3, .end_line_number = 3, .start_column = 2, .end_column = 4 },
        .{ .message = "first", .start_line_number = 1, .end_line_number = 1, .start_column = 2, .end_column = 4 },
    }, null);
    try h.engine.executeCommand(.goto_last_diag);
    try std.testing.expectEqual(Selection.init(3, 2, 3, 4), try h.firstSelection());
    try h.engine.executeCommand(.goto_first_diag);
    try std.testing.expectEqual(Selection.init(1, 2, 1, 4), try h.firstSelection());
}

test "Helix: modified line ranges retain deletion points, direction, counts and edges" {
    const Lines = @import("../../../modal/common/modalHost.zig").LineRange;
    const h = try Harness.init(std.testing.allocator, "one\ntwo\nthree\nfour\nfive\nsix\n");
    defer h.deinit();
    h.engine.editor.modified_ranges_fn = struct {
        fn ranges(_: *anyopaque, allocator: std.mem.Allocator) !?[]Lines {
            return try allocator.dupe(Lines, &.{ Lines.init(1, 2), Lines.init(3, 3), Lines.init(5, 7) });
        }
    }.ranges;
    try h.engine.executeCommand(.goto_last_change);
    try std.testing.expectEqual(Selection.init(5, 1, 7, 1), try h.firstSelection());
    try h.engine.executeCommand(.goto_next_change);
    try std.testing.expectEqual(Selection.init(5, 1, 7, 1), try h.firstSelection());
    try h.engine.executeCommand(.goto_prev_change);
    try std.testing.expectEqual(Selection.init(3, 2, 3, 1), try h.firstSelection());
    try h.engine.executeCommand(.goto_prev_change);
    try std.testing.expectEqual(Selection.init(2, 1, 1, 1), try h.firstSelection());
    try h.engine.executeCommand(.goto_first_change);
    try std.testing.expectEqual(Selection.init(1, 1, 2, 1), try h.firstSelection());
    try h.sendChar('2');
    try h.engine.executeCommand(.goto_next_change);
    try std.testing.expectEqual(Selection.init(5, 1, 7, 1), try h.firstSelection());
}

// The reference recorder has no language providers. These tests exercise
// the provider contracts, including the result ownership and cancellation.
const Languages = @import("../../../../common/languages.zig");
const Features = @import("../../../../common/services/languageFeaturesService.zig").LanguageFeaturesService;
const Model = @import("../../../../common/model.zig").ITextModel;
const Cancellation = @import("../../../../../base/common/cancellation.zig").CancellationToken;
const Disposable = @import("../../../../../base/common/lifecycle.zig").IDisposable;
const StructureProvider = struct {
    pending: ?Languages.SelectionRangesCallback = null,
    released: usize = 0,

    fn symbol(name: []const u8, kind: u32, r: Range) Languages.DocumentSymbol {
        return .{ .name = name, .kind = kind, .range = r, .selection_range = Range.init(r.startLineNumber, r.startColumn, r.startLineNumber, r.startColumn + 1) };
    }
    fn symbols(_: *anyopaque, a: std.mem.Allocator, _: Model, _: Cancellation) ![]const Languages.DocumentSymbol {
        var parent = symbol("C", 4, Range.init(2, 1, 6, 2));
        var marked = symbol("beta", 5, Range.init(4, 1, 4, 5));
        marked.detail = "test";
        parent.children = try a.dupe(Languages.DocumentSymbol, &.{ symbol("testAlpha", 5, Range.init(3, 1, 3, 10)), marked, symbol("key", 7, Range.init(5, 1, 5, 4)) });
        return a.dupe(Languages.DocumentSymbol, &.{ parent, symbol("fn", 11, Range.init(7, 1, 7, 3)) });
    }
    fn ranges(_: *anyopaque, a: std.mem.Allocator, _: Model, positions: []const Position, _: Cancellation) ![]const []const Languages.SelectionRange {
        const result = try a.alloc([]const Languages.SelectionRange, positions.len);
        for (positions, result) |p, *items| {
            items.* = try a.dupe(Languages.SelectionRange, &.{ .{ .range = Range.init(p.lineNumber, 3, p.lineNumber, 6) }, .{ .range = Range.init(p.lineNumber, 1, p.lineNumber, 8) } });
        }
        return result;
    }
    fn delayed(ctx: *anyopaque, _: std.mem.Allocator, _: Model, _: []const Position, callback: Languages.SelectionRangesCallback) !Disposable {
        const self: *StructureProvider = @ptrCast(@alignCast(ctx));
        self.pending = callback;
        return Disposable.from(StructureProvider, self, cancel);
    }
    fn cancel(self: *StructureProvider) void {
        self.pending = null;
    }
    fn semantic(ctx: *anyopaque, a: std.mem.Allocator, _: Model, previous: ?u32, callback: Languages.SemanticTokensCallback) !Disposable {
        try std.testing.expect(previous == null);
        callback.complete(callback.context, .{ .allocator = a, .id = 1, .payload = .{ .full = try a.dupe(u32, &.{ 0, 3, 2, 1, 0, 0, 3, 4, 0, 0, 1, 1, 1, 1, 0 }) } });
        const self: *StructureProvider = @ptrCast(@alignCast(ctx));
        return Disposable.from(StructureProvider, self, cancel);
    }
    fn rangeTokens(ctx: *anyopaque, a: std.mem.Allocator, model: Model, range: Range, callback: Languages.SemanticTokensCallback) !Disposable {
        try std.testing.expectEqual(Range.init(1, 1, 3, 2), range);
        return semantic(ctx, a, model, null, callback);
    }
    fn release(ctx: *anyopaque, _: u32) void {
        const self: *StructureProvider = @ptrCast(@alignCast(ctx));
        self.released += 1;
    }
};

test "Helix: structural commands without providers never use editor word, bracket or name guesses" {
    const h = try Harness.init(std.testing.allocator, "fn testName(p) { // hi\n}");
    defer h.deinit();
    var features = Features.init(std.testing.allocator);
    defer features.deinit();
    h.engine.editor.language_features = &features;
    try h.engine.setSelections(&.{ Selection.init(1, 6, 1, 5), Selection.init(1, 13, 1, 14) });
    const before = try h.selections();
    defer std.testing.allocator.free(before);
    for ([_]Command{ .expand_selection, .shrink_selection, .move_parent_node_end, .extend_parent_node_start, .goto_next_function, .goto_prev_class, .goto_next_parameter, .goto_next_comment, .goto_next_test, .goto_next_entry, .select_all_children, .select_next_sibling }) |cmd| {
        h.window.message = null;
        try h.engine.executeCommand(cmd);
        try std.testing.expect(h.window.message != null);
        try std.testing.expectEqualStrings(h.window.message.?, h.engine.pendingStatus());
        try std.testing.expectEqualSlices(Selection, before, h.engine.selections.items);
    }
}

test "Helix: document symbols supply exact typed ranges, direction, counts and hierarchy" {
    const h = try Harness.init(std.testing.allocator, ".\nC {\ntestAlpha\nbeta\nkey\n}\nfn\n.");
    defer h.deinit();
    var features = Features.init(std.testing.allocator);
    defer features.deinit();
    var provider: StructureProvider = .{};
    _ = try features.document_symbol_provider.register(.{ .language = "*" }, .{ .context = &provider, .provide_document_symbols = StructureProvider.symbols });
    h.engine.editor.language_features = &features;
    try h.sendChar(']');
    try h.sendChar('t');
    try std.testing.expectEqual(Selection.init(2, 1, 6, 2), h.primarySelection());
    try h.sendAlt('I');
    try std.testing.expectEqual(3, try h.selectionCount());
    try h.engine.executeCommand(.keep_primary_selection);
    try h.sendAlt('n');
    try std.testing.expectEqual(Selection.init(4, 1, 4, 5), h.primarySelection());
    try h.sendAlt('p');
    try std.testing.expectEqual(Selection.init(3, 10, 3, 1), h.primarySelection());
    try h.sendAlt('a');
    try std.testing.expectEqual(3, try h.selectionCount());
    try h.engine.setSelections(&.{Selection.init(1, 1, 1, 2)});
    try h.engine.executeCommand(.goto_next_test);
    try std.testing.expectEqual(Selection.init(4, 1, 4, 5), h.primarySelection());
    try h.engine.executeCommand(.goto_next_entry);
    try std.testing.expectEqual(Selection.init(5, 1, 5, 4), h.primarySelection());
    try h.engine.executeCommand(.goto_prev_function);
    try std.testing.expectEqual(Selection.init(4, 5, 4, 1), h.primarySelection());
    try h.engine.setSelections(&.{Selection.init(1, 1, 1, 2)});
    try h.sendChar('2');
    try h.sendChar(']');
    try h.sendChar('f');
    try std.testing.expectEqual(Selection.init(4, 1, 4, 5), h.primarySelection());
    try h.sendChar('v');
    try h.sendChar(']');
    try h.sendChar('f');
    try std.testing.expectEqual(Selection.init(4, 1, 7, 3), h.primarySelection());
    try h.send(.escape);
    try h.engine.setSelections(&.{Selection.init(4, 2, 4, 3)});
    try h.sendChar('m');
    try h.sendChar('a');
    try h.sendChar('f');
    try std.testing.expectEqual(Selection.init(4, 1, 4, 5), h.primarySelection());
    try h.sendChar('m');
    try h.sendChar('i');
    try h.sendChar('f');
    try std.testing.expectEqualStrings("Helix: inner symbol range unavailable", h.engine.pendingStatus());
    try std.testing.expectEqual(Selection.init(4, 1, 4, 5), h.primarySelection());
}

test "Helix: selection providers preserve multi-cursor expansion history and parent boundaries" {
    const h = try Harness.init(std.testing.allocator, "a abc z\nb xyz y");
    defer h.deinit();
    var features = Features.init(std.testing.allocator);
    defer features.deinit();
    var provider: StructureProvider = .{};
    _ = try features.selection_range_provider.register(.{ .language = "*" }, .{ .context = &provider, .provide_selection_ranges = StructureProvider.ranges });
    h.engine.editor.language_features = &features;
    const original = [_]Selection{ Selection.init(1, 5, 1, 4), Selection.init(2, 4, 2, 5) };
    try h.engine.setSelections(&original);
    try h.sendAlt('o');
    try std.testing.expectEqualSlices(Selection, &.{ Selection.init(1, 6, 1, 3), Selection.init(2, 3, 2, 6) }, h.engine.selections.items);
    try h.sendAlt('o');
    try std.testing.expectEqual(Selection.init(1, 8, 1, 1), h.primarySelection());
    try h.sendAlt('i');
    try h.sendAlt('i');
    try std.testing.expectEqualSlices(Selection, &original, h.engine.selections.items);
    try h.sendAlt('b');
    try std.testing.expectEqual(Selection.init(1, 4, 1, 3), h.primarySelection());
    try h.sendAlt('b');
    try std.testing.expectEqual(Selection.init(1, 2, 1, 1), h.primarySelection());
    try h.engine.setSelections(&.{original[1]});
    try h.sendChar('v');
    try h.sendAlt('e');
    try std.testing.expectEqual(Selection.init(2, 4, 2, 7), h.primarySelection());
    try h.send(.escape);
    try h.engine.setSelections(&.{original[1]});
    try h.sendChar('i');
    try h.send(.tab);
    try std.testing.expectEqual(Position.init(2, 6), h.editor.modelCursorPosition());
    try h.expectValue("a abc z\nb xyz y");
}

test "Helix: semantic tokens use legend indices, UTF-16 deltas and release result ids" {
    const h = try Harness.init(std.testing.allocator, "😀 ab //hi\n z\n.");
    defer h.deinit();
    var features = Features.init(std.testing.allocator);
    defer features.deinit();
    var provider: StructureProvider = .{};
    _ = try features.document_semantic_tokens_provider.register(.{ .language = "*" }, .{ .context = &provider, .legend = .{ .token_types = &.{ "comment", "parameter" }, .token_modifiers = &.{} }, .request_document_semantic_tokens = StructureProvider.semantic, .release_document_semantic_tokens = StructureProvider.release });
    h.engine.editor.language_features = &features;
    try h.engine.executeCommand(.goto_next_parameter);
    try std.testing.expectEqual(Selection.init(1, 6, 1, 8), h.primarySelection());
    try h.engine.executeCommand(.goto_next_comment);
    try std.testing.expectEqual(Selection.init(1, 9, 1, 13), h.primarySelection());
    try h.engine.executeCommand(.goto_next_parameter);
    try std.testing.expectEqual(Selection.init(2, 2, 2, 3), h.primarySelection());
    try h.engine.executeCommand(.goto_prev_comment);
    try std.testing.expectEqual(Selection.init(1, 13, 1, 9), h.primarySelection());
    try std.testing.expectEqual(4, provider.released);
}

test "Helix: range-only semantic provider and missing token types" {
    const h = try Harness.init(std.testing.allocator, "😀 ab //hi\n z\n.");
    defer h.deinit();
    var features = Features.init(std.testing.allocator);
    defer features.deinit();
    var provider: StructureProvider = .{};
    _ = try features.document_range_semantic_tokens_provider.register(.{ .language = "*" }, .{ .context = &provider, .legend = .{ .token_types = &.{ "variable", "parameter" }, .token_modifiers = &.{} }, .request_document_range_semantic_tokens = StructureProvider.rangeTokens });
    h.engine.editor.language_features = &features;
    try h.engine.setSelections(&.{Selection.init(1, 6, 1, 7)});
    try h.sendChar('m');
    try h.sendChar('i');
    try h.sendChar('a');
    try std.testing.expectEqual(Selection.init(1, 6, 1, 8), h.primarySelection());
    try h.engine.executeCommand(.goto_next_comment);
    try std.testing.expectEqual(Selection.init(1, 6, 1, 8), h.primarySelection());
    try std.testing.expectEqualStrings("Helix: no matching language range", h.engine.pendingStatus());
    try std.testing.expectEqual(0, provider.released);
}

test "Helix: pending selection ranges cancel on cursor, content and superseding key changes" {
    var features = Features.init(std.testing.allocator);
    defer features.deinit();
    var provider: StructureProvider = .{};
    _ = try features.selection_range_provider.register(.{ .language = "*" }, .{ .context = &provider, .provide_selection_ranges = StructureProvider.ranges, .request_selection_ranges = StructureProvider.delayed });
    const h = try Harness.init(std.testing.allocator, "a abc z");
    defer h.deinit();
    h.engine.editor.language_features = &features;
    try h.sendAlt('o');
    try std.testing.expect(provider.pending != null);
    try h.editor.setPosition(Position.init(1, 4));
    try std.testing.expect(provider.pending == null);
    try h.sendAlt('o');
    try h.sendChar('l');
    try std.testing.expect(provider.pending == null);
    try h.sendAlt('o');
    try h.engine.editor.insertText("x");
    try std.testing.expect(provider.pending == null);
    try h.sendAlt('o');
    const reply = provider.pending.?;
    provider.pending = null;
    reply.complete(reply.context, &.{&.{.{ .range = Range.init(1, 1, 1, 9) }}});
    try std.testing.expectEqual(Selection.init(1, 1, 1, 9), h.primarySelection());
    try h.sendAlt('o');
    const empty = provider.pending.?;
    provider.pending = null;
    empty.complete(empty.context, &.{});
    try std.testing.expectEqualStrings("Helix: selection ranges unavailable", h.engine.pendingStatus());
    try std.testing.expectEqual(Selection.init(1, 1, 1, 9), h.primarySelection());
    try h.sendChar('h');
    try std.testing.expectEqualStrings("", h.engine.pendingStatus());
}

// Native contracts for provider replies and real process I/O. The cassette
// harness disables language servers and permits only its fixed echo fixture.
test "Helix: document highlights select only provider ranges and retain the primary reference" {
    const P = struct {
        fn provide(_: *anyopaque, a: std.mem.Allocator, _: Model, cursor: Position, _: Cancellation) !?[]const Languages.DocumentHighlight {
            try std.testing.expectEqual(Position.init(2, 2), cursor);
            return try a.dupe(Languages.DocumentHighlight, &.{ .{ .range = Range.init(1, 1, 1, 4) }, .{ .range = Range.init(2, 1, 2, 4) } });
        }
    };
    const h = try Harness.init(std.testing.allocator, "foo foo\nfoo");
    defer h.deinit();
    var features = Features.init(std.testing.allocator);
    defer features.deinit();
    h.engine.editor.language_features = &features;
    const provider = Languages.DocumentHighlightProvider{ .context = h, .provide_document_highlights = P.provide };
    var fallback = provider;
    fallback.textual_fallback = true;
    _ = try features.document_highlight_provider.register(.{ .language = "*" }, fallback);
    try h.editor.setPosition(Position.init(2, 2));
    try h.engine.executeCommand(.select_references_to_symbol_under_cursor);
    try std.testing.expectEqualStrings("Helix: document highlights unavailable", h.engine.pendingStatus());
    try std.testing.expectEqual(1, try h.selectionCount());
    _ = try features.document_highlight_provider.register(.{ .language = "*" }, provider);
    try h.sendChar(' ');
    try h.sendChar('h');
    try std.testing.expectEqualSlices(Selection, &.{ Selection.init(2, 1, 2, 4), Selection.init(1, 1, 1, 4) }, h.engine.selections.items);
    try std.testing.expectEqual(0, h.history.records);
}

test "Helix: modal actions separate scoped pickers and remember the last picker across commands" {
    const Action = @import("../../../modal/common/modalHost.zig").WindowAction;
    const Mock = struct {
        fn run(context: *anyopaque, action: Action, repeat: bool) !?[]const u8 {
            const state: *@import("helixTestHarness.zig").WindowState = @ptrCast(@alignCast(context));
            state.message = if (repeat) "repeat" else @tagName(action);
            return null;
        }
    };
    const h = try Harness.init(std.testing.allocator, "sample");
    defer h.deinit();
    h.engine.window.modal_action_fn = Mock.run;
    try h.engine.executeCommand(.last_picker);
    try std.testing.expectEqualStrings("Helix: no last picker", h.engine.pendingStatus());
    for ([_]struct { u21, Action }{ .{ 'd', .diagnostics_picker }, .{ 'b', .buffer_picker }, .{ 'j', .jumplist_picker }, .{ 'g', .changed_file_picker }, .{ 'F', .file_picker_in_current_directory }, .{ 'E', .file_explorer_in_current_buffer_directory }, .{ '.', .file_explorer_in_current_buffer_directory } }) |case| {
        try h.sendChar(' ');
        try h.sendChar(case[0]);
        try std.testing.expectEqualStrings(@tagName(case[1]), h.window.message.?);
        try std.testing.expectEqual(Mode.normal, h.mode());
        try h.sendChar(' ');
        try h.sendChar('\'');
        try std.testing.expectEqualStrings("repeat", h.window.message.?);
    }
    for ([_]Command{ .file_explorer_in_current_directory, .file_picker_in_current_buffer_directory, .goto_last_modified_file, .goto_last_accessed_file, .transpose_view }) |command| {
        try h.engine.executeCommand(command);
        try std.testing.expectEqualStrings(@tagName(command), h.window.message.?);
    }
}

test "Helix: extend_to_word retains the far edge of the primary selection in both directions" {
    const h = try Harness.init(std.testing.allocator, "one two three");
    defer h.deinit();
    h.engine.window.extend_word_hints_fn = @import("helixTestHarness.zig").WindowState.startWordHints;
    try h.sendChar('v');
    try h.sendChar('g');
    try h.sendChar('w');
    try std.testing.expectEqual(1, h.window.word_hint_requests);
    const hints = @import("../../../hints/browser/wordHints.zig");
    try h.editor.setSelection(Range.init(1, 5, 1, 7));
    try hints.extendToWord(h.editor, Range.init(1, 9, 1, 14));
    try std.testing.expectEqual(Selection.init(1, 5, 1, 13), h.editor.getSelection());
    try hints.extendToWord(h.editor, Range.init(1, 1, 1, 4));
    try std.testing.expectEqual(Selection.init(1, 14, 1, 1), h.editor.getSelection());
}

test "Helix: shell commands preserve selection direction, strip a trailing newline and undo as one edit" {
    // Adapt Helix test_multi_selection_shell_commands with a primary in the middle.
    for ([_]struct { Command, []const u8 }{
        .{ .shell_pipe, "foo\nfoo\nfoo" },
        .{ .shell_insert_output, "foolorem\nfooipsum\nfoodolor" },
        .{ .shell_append_output, "loremfoo\nipsumfoo\ndolorfoo" },
    }) |case| {
        const h = try Harness.init(std.testing.allocator, "lorem\nipsum\ndolor");
        defer h.deinit();
        h.engine.window.io = std.testing.io;
        try h.engine.setSelections(&.{ Selection.init(2, 6, 2, 1), Selection.init(1, 6, 1, 1), Selection.init(3, 6, 3, 1) });
        try h.engine.executeCommand(case[0]);
        try h.sendText("echo foo");
        try h.expectValue("lorem\nipsum\ndolor");
        try h.send(.enter);
        try h.expectValue(case[1]);
        try std.testing.expectEqual(3, try h.selectionCount());
        const start: usize = if (case[0] == .shell_append_output) 6 else 1;
        try std.testing.expectEqual(Selection.init(2, start + 3, 2, start), h.primarySelection());
        try h.sendChar('u');
        try h.expectValue("lorem\nipsum\ndolor");
    }
}

test "Helix: shell keep uses stdin and exit status, ignored output and failed commands never edit" {
    const h = try Harness.init(std.testing.allocator, "red\nblue\nred");
    defer h.deinit();
    h.engine.window.io = std.testing.io;
    try h.engine.setSelections(&.{ Selection.init(2, 1, 2, 5), Selection.init(1, 1, 1, 4), Selection.init(3, 1, 3, 4) });
    try h.sendChar('$');
    try h.sendText(if (@import("builtin").os.tag == .windows) "findstr red" else "grep -q red");
    try h.send(.enter);
    try std.testing.expectEqual(2, try h.selectionCount());
    try std.testing.expectEqual(Selection.init(3, 1, 3, 4), h.primarySelection());
    try h.engine.executeCommand(.shell_keep_pipe);
    try h.sendText("exit 1");
    try h.send(.enter);
    try std.testing.expectEqualStrings("Helix: no selections remaining", h.engine.pendingStatus());
    try std.testing.expectEqual(2, try h.selectionCount());
    try h.engine.executeCommand(.shell_pipe_to);
    try h.sendText("echo ignored");
    try h.send(.enter);
    try h.sendChar('|');
    try h.sendText("exit 1");
    try h.send(.enter);
    try std.testing.expectEqualStrings("Helix: shell command failed", h.engine.pendingStatus());
    try h.sendChar('!');
    try h.sendText("echo never");
    try h.send(.escape);
    try h.expectValue("red\nblue\nred");
}

test "Helix: shell pipes drain output concurrently with large standard input" {
    const a = std.testing.allocator;
    const data = try a.alloc(u8, 256 * 1024);
    defer a.free(data);
    @memset(data, 'a');
    // The Windows shell already receives a quoted /C argument. Pass the
    // single PowerShell expression without another layer of double quotes,
    // which Zig's argv encoding would escape with literal backslashes.
    const command = if (@import("builtin").os.tag == .windows)
        "powershell.exe -NoProfile -NonInteractive -Command [Console]::OpenStandardInput().CopyTo([Console]::OpenStandardOutput())"
    else
        "cat";
    const result = try @import("../../browser/helixShell.zig").run(a, std.testing.io, null, command, data);
    defer a.free(result.stdout);
    defer a.free(result.stderr);
    if (!result.term.success()) std.debug.print("Shell pipe exited with {any}\n{s}\n", .{ result.term, result.stderr });
    try std.testing.expect(result.term.success());
    try std.testing.expectEqualSlices(u8, data, result.stdout);
}
