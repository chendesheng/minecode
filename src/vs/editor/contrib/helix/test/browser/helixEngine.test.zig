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
    try std.testing.expectEqualStrings("workbench.action.files.save", wq.commands.last.?);
    try std.testing.expect(wq.window.closed_group);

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

test "Helix: r ignores an empty selection after the unavailable shell command" {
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
    try std.testing.expect(close.window.closed_group);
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
