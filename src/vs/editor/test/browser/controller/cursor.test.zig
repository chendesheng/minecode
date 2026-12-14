// Port of the multi-character auto-closing cases in
// `src/vs/editor/test/browser/controller/cursor.test.ts` using the terminal editor.
const std = @import("std");
const editor_all = @import("../../../editor.all.zig");
const Editor = @import("../../../browser/widget/codeEditor/codeEditorWidgetTerminal.zig").Editor;
const language_configuration = @import("../../../common/languages/languageConfiguration.zig");
const Pair = language_configuration.StandardAutoClosingPairConditional;
const Selection = @import("../../../common/core/selection.zig").Selection;
const Range = @import("../../../common/core/range.zig").Range;
const Edit = @import("../../../common/model.zig").IdentifiedSingleEditOperation;
const ContentChange = @import("../../../common/textModelEvents.zig").InternalModelContentChangeEvent;
const String = @import("../../../../base/common/strings.zig").String;

fn pair(open: []const u8, close: []const u8) Pair {
    return Pair.init(.{ .open = open, .close = close, .notIn = null });
}

fn createEditor(text: []const u8, pairs: []const Pair) !*Editor {
    const editor = try editor_all.createFromText(std.testing.allocator, std.testing.io, text, "test.txt", 60, 8);
    editor.cursor_config.auto_closing_pairs = pairs;
    return editor;
}

fn destroyEditor(editor: *Editor) void {
    editor.deinit();
    std.testing.allocator.destroy(editor);
}

fn expectState(editor: *Editor, text: []const u8, columns: []const usize) !void {
    const value = try editor.model.getValue(.LF, false);
    defer value.deinit();
    try std.testing.expectEqualStrings(text, value.items);
    const selections = try editor.getSelections();
    defer std.testing.allocator.free(selections);
    try std.testing.expectEqual(columns.len, selections.len);
    for (columns, selections) |column, selection| {
        try std.testing.expectEqual(Selection.init(1, column, 1, column), selection);
    }
}

test "autoClosingPairs - JavaScript braces fall back to the opener shared by all cursors" {
    const pairs = [_]Pair{ pair("${", "}"), pair("{", "}") };
    const editor = try createEditor("function test()  $", &pairs);
    defer destroyEditor(editor);
    try editor.setSelections(&.{ Selection.init(1, 17, 1, 17), Selection.init(1, 19, 1, 19) });
    try editor.typeCharacter("{");
    try expectState(editor, "function test() {} ${}", &.{ 18, 22 });
    try editor.undo();
    try expectState(editor, "function test()  $", &.{ 17, 19 });
}

test "autoClosingPairs - JavaScript braces at column one and after a dollar" {
    const pairs = [_]Pair{ pair("{", "}"), pair("${", "}") };
    const editor = try createEditor("", &pairs);
    defer destroyEditor(editor);
    try editor.typeCharacter("{");
    try expectState(editor, "{}", &.{2});
    try editor.deleteLeft();
    try expectState(editor, "", &.{1});
    try editor.typeCharacter("$");
    try editor.typeCharacter("{");
    try expectState(editor, "${}", &.{3});
    try editor.undo();
    try expectState(editor, "${", &.{3});
    try editor.undo();
    try expectState(editor, "$", &.{2});
    editor.cursor_config.autoClosingBrackets = .never;
    try editor.typeCharacter("{");
    try expectState(editor, "${", &.{3});
}

test "autoClosingPairs - JavaScript braces after multibyte text" {
    const pairs = [_]Pair{ pair("${", "}"), pair("{", "}") };
    for ([_][]const u8{ "你好", "😀$" }) |prefix| {
        const editor = try createEditor(prefix, &pairs);
        defer destroyEditor(editor);
        try editor.setCursorPosition(.init(1, prefix.len + 1));
        try editor.typeCharacter("{");
        const expected = try std.mem.concat(std.testing.allocator, u8, &.{ prefix, "{}" });
        defer std.testing.allocator.free(expected);
        try expectState(editor, expected, &.{prefix.len + 2});
    }
}

test "autoClosingPairs - multi-character autoclose" {
    const pairs = [_]Pair{ pair("begin", "end"), pair("/**", " */") };
    const editor = try createEditor("begi", &pairs);
    defer destroyEditor(editor);
    try editor.setCursorPosition(.init(1, 5));
    try editor.typeCharacter("n");
    try expectState(editor, "beginend", &.{6});

    const comment = try createEditor("/*", &pairs);
    defer destroyEditor(comment);
    try comment.setCursorPosition(.init(1, 3));
    try comment.typeCharacter("*");
    try expectState(comment, "/** */", &.{4});
}

test "autoClosingPairs - #338693 undo removes only auto-closed characters first" {
    const pairs = [_]Pair{pair("begin", "end")};
    const editor = try createEditor("begi begi", &pairs);
    defer destroyEditor(editor);
    try editor.setSelections(&.{ Selection.init(1, 5, 1, 5), Selection.init(1, 10, 1, 10) });
    try editor.typeCharacter("n");
    try expectState(editor, "beginend beginend", &.{ 6, 15 });
    try editor.undo();
    try expectState(editor, "begin begin", &.{ 6, 12 });
    try editor.undo();
    try expectState(editor, "begi begi", &.{ 5, 10 });
}

test "autoClosingPairs - #338693 reentrant edits invalidate the pending close" {
    const Listener = struct {
        editor: *Editor,
        edit: Edit,
        first: bool = true,

        fn changed(_: ContentChange, self: *@This()) !void {
            if (!self.first) return;
            self.first = false;
            var edits = [_]Edit{self.edit};
            _ = try self.editor.model.applyEdits(&edits, false);
        }
    };
    const pairs = [_]Pair{pair("begin", "end")};
    for ([_]Edit{
        Edit.init(Range.init(1, 5, 1, 6), null),
        Edit.init(Range.init(1, 1, 1, 1), String.initBorrowed("begin\n")),
    }, [_][]const u8{ "begi", "begin\nbegin" }) |edit, expected| {
        const editor = try createEditor("begi", &pairs);
        defer destroyEditor(editor);
        var listener = Listener{ .editor = editor, .edit = edit };
        const id = try editor.model.onDidChangeContentWithContextId(&listener, Listener.changed);
        defer editor.model.removeDidChangeContentListener(id);
        try editor.setCursorPosition(.init(1, 5));
        try editor.typeCharacter("n");
        const value = try editor.model.getValue(.LF, false);
        defer value.deinit();
        try std.testing.expectEqualStrings(expected, value.items);
    }
}

test "autoClosingPairs - auto-indent keeps both braces and places the cursor inside" {
    const RegExp = @import("regexp").RegExp;
    const editor = try createEditor("if (true)\n    ", &.{});
    defer destroyEditor(editor);
    var pairs = [_]language_configuration.IAutoClosingPairConditional{
        .{ .open = "${", .close = "}", .notIn = null },
        .{ .open = "{", .close = "}", .notIn = null },
    };
    var config = language_configuration.empty();
    config.autoClosingPairs = &pairs;
    config.indentationRules = .{
        .increaseIndentPattern = try RegExp.init("\\{$", .{}),
        .decreaseIndentPattern = try RegExp.init("^\\s*}", .{}),
        .indentNextLinePattern = try RegExp.init("^if\\b", .{}),
        .unIndentedLinePattern = null,
    };
    try editor.language_service.registerLanguageConfiguration("indentRulesLanguage", config);
    try editor.setLanguage("indentRulesLanguage");
    try editor.setCursorPosition(.init(2, 5));
    try editor.typeCharacter("{");
    const line = try editor.model.getLineContent(2);
    defer line.deinit();
    try std.testing.expectEqualStrings("{}", line.items);
    try std.testing.expectEqual(Selection.init(2, 2, 2, 2), editor.getSelection());
    try editor.undo();
    const original = try editor.model.getLineContent(2);
    defer original.deinit();
    try std.testing.expectEqualStrings("    ", original.items);
    try std.testing.expectEqual(Selection.init(2, 5, 2, 5), editor.getSelection());
}

test "autoClosingPairs - #338693 undo after multi-character autoclose with auto-indentation" {
    const RegExp = @import("regexp").RegExp;
    const editor = try createEditor("\tfoo\n\tbegi", &.{});
    defer destroyEditor(editor);
    var pairs = [_]language_configuration.IAutoClosingPairConditional{
        .{ .open = "begin", .close = "end", .notIn = null },
    };
    var config = language_configuration.empty();
    config.autoClosingPairs = &pairs;
    config.indentationRules = .{
        .increaseIndentPattern = try RegExp.init("^\\s*procedure\\b", .{}),
        .decreaseIndentPattern = try RegExp.init("^\\s*begin\\b", .{}),
        .indentNextLinePattern = null,
        .unIndentedLinePattern = null,
    };
    try editor.language_service.registerLanguageConfiguration("autoClosingWithIndentRulesLanguage", config);
    try editor.setLanguage("autoClosingWithIndentRulesLanguage");
    try editor.setCursorPosition(.init(2, 6));
    try editor.typeCharacter("n");
    for ([_][]const u8{ "beginend", "begin", "\tbegi" }, 0..) |expected, index| {
        if (index != 0) try editor.undo();
        const value = try editor.model.getLineContent(2);
        defer value.deinit();
        try std.testing.expectEqualStrings(expected, value.items);
        try std.testing.expectEqual(Selection.init(2, 6, 2, 6), editor.getSelection());
    }
}

test "autoClosingPairs - #72177 multi-character autoclose with conflicting patterns" {
    const pairs = [_]Pair{ pair("(", ")"), pair("(*", "*)"), pair("<@", "@>"), pair("<@@", "@@>") };
    const editor = try createEditor("", &pairs);
    defer destroyEditor(editor);
    try editor.typeCharacter("(");
    try expectState(editor, "()", &.{2});
    try editor.typeCharacter("*");
    try expectState(editor, "(**)", &.{3});

    const unclosed = try createEditor("(", &pairs);
    defer destroyEditor(unclosed);
    try unclosed.setCursorPosition(.init(1, 2));
    try unclosed.typeCharacter("*");
    try expectState(unclosed, "(**)", &.{3});

    const nested = try createEditor("", &pairs);
    defer destroyEditor(nested);
    try nested.typeCharacter("<");
    try nested.typeCharacter("@");
    try expectState(nested, "<@@>", &.{3});
    try nested.typeCharacter("@");
    try expectState(nested, "<@@@@>", &.{4});
    try nested.typeCharacter("(");
    try expectState(nested, "<@@()@@>", &.{5});
}
