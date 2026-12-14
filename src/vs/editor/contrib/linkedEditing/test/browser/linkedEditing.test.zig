// Port of src/vs/editor/contrib/linkedEditing/test/browser/linkedEditing.test.ts.
const std = @import("std");
const a = std.testing.allocator;
const Features = @import("../../../../common/services/languageFeaturesService.zig").LanguageFeaturesService;
const all = @import("../../../../editor.all.zig");
const Range = @import("../../../../common/core/range.zig").Range;
const Position = @import("../../../../common/core/position.zig").Position;
const Token = @import("../../../../../base/common/cancellation.zig").CancellationToken;
const languages = @import("../../../../common/languages.zig");
const Model = @import("../../../../common/model.zig").ITextModel;

const Contribution = @import("../../browser/linkedEditing.zig").LinkedEditingContribution;
const Provider = struct {
    fn provide(_: *anyopaque, arena: std.mem.Allocator, m: Model, pos: Position, _: Token) !?languages.LinkedEditingRanges {
        if (pos.column < 2) return null;
        const text = try m.getLineContent(1);
        defer text.deinit();
        const end = std.mem.indexOfScalar(u8, text.items, '>') orelse return null;
        const ranges = try arena.dupe(Range, &.{ .init(1, 2, 1, end + 1), .init(1, end + 4, 1, text.items.len) });
        return .{ .ranges = ranges, .word_pattern = "[a-z]+" };
    }
};
test "LinkedEditing: typing in either tag synchronizes both ranges and undo reverts the pair" {
    for ([_]usize{ 3, 8 }) |col| {
        var features = Features.init(a);
        defer features.deinit();
        const registration = try features.linked_editing_range_provider.register(.{ .language = "*" }, .{ .context = &features, .provide_linked_editing_ranges = Provider.provide });
        defer registration.dispose();
        const editor = try all.createFromText(a, std.testing.io, "<ab></ab>", "tags.txt", 80, 20);
        defer {
            editor.deinit();
            a.destroy(editor);
        }
        editor.attachLanguageServices(&features, null, null);
        const linked = editor.getContribution(Contribution).?;
        try editor.setPosition(.init(1, col));
        try std.testing.expect(!editor.linked_editing_visible);
        try editor.updateOption(.linkedEditing, true);
        try std.testing.expect(editor.linked_editing_visible);
        try std.testing.expectEqual(2, linked.decorations.ids.len);
        try editor.insertText("x");
        const text = try editor.model.getValue(null, false);
        defer text.deinit();
        try std.testing.expectEqualStrings("<axb></axb>", text.items);
        try editor.undo();
        const restored = try editor.model.getValue(null, false);
        defer restored.deinit();
        try std.testing.expectEqualStrings("<ab></ab>", restored.items);
        try editor.setModel(null);
        try std.testing.expect(!editor.linked_editing_visible);
    }
}

const MatchProvider = struct {
    pattern: ?[]const u8,
    fn provide(ctx: *anyopaque, arena: std.mem.Allocator, m: Model, pos: Position, _: Token) !?languages.LinkedEditingRanges {
        const self: *MatchProvider = @ptrCast(@alignCast(ctx));
        var word = m.getWordAtPosition(pos) orelse return .{ .ranges = &.{}, .word_pattern = self.pattern };
        defer word.deinit();
        const separators = @import("../../../../common/core/wordHelper.zig").USUAL_WORD_SEPARATORS;
        var matches = try m.findMatches(word.word.items, null, false, true, @constCast(separators), false, std.math.maxInt(usize));
        defer matches.deinit(m.getAllocator());
        const ranges = try arena.alloc(Range, matches.items.len);
        for (ranges, matches.items) |*r, match| r.* = match.range;
        return .{ .ranges = ranges, .word_pattern = self.pattern };
    }
};

const Case = struct {
    name: []const u8,
    initial: []const u8 = "<ooo></ooo>",
    word_pattern: ?[]const u8 = null,
    column: usize,
    move_to: ?usize = null,
    selection: ?Range = null,
    edit_other: bool = false,
    quick: bool = false,
    paste: bool = false,
    inputs: []const []const u8 = &.{},
    command: ?[]const u8 = null,
    undo: usize = 0,
    redo: bool = false,
    expected: []const u8,
};

// These contributions register Action2 commands with the editor service.
// They are not part of the standalone editor's shortcut command list.
fn runDeleteAction(editor: @import("../../../../browser/editorBrowser.zig").ICodeEditor, id: []const u8) !void {
    const service = @import("../../../../browser/services/codeEditorService.zig");
    const ICodeEditor = @import("../../../../browser/editorBrowser.zig").ICodeEditor;
    const Action = @import("../../../../../platform/actions/common/actions.zig").Action2;
    const Handler = struct {
        fn focused(ctx: *anyopaque) ?ICodeEditor {
            return @as(*ICodeEditor, @ptrCast(@alignCast(ctx))).*;
        }
        fn run(accessor: @import("../../../../../platform/instantiation/common/instantiation.zig").ServicesAccessor, action: Action) !void {
            return action.run_fn(action.context, accessor);
        }
    };
    var current = editor;
    var api = service.ICodeEditorService{ .context = &current, .focused = Handler.focused, .active = Handler.focused };
    var services = @import("../../../../../platform/instantiation/common/serviceCollection.zig").ServiceCollection.init(a);
    defer services.deinit();
    _ = try services.set(service.code_editor_service_id, &api);
    var instantiation: @import("../../../../../platform/instantiation/common/instantiationService.zig").InstantiationService = undefined;
    try instantiation.init(a, &services);
    defer instantiation.deinit();
    const actions = @import("../../../wordOperations/browser/wordOperations.zig").editor_actions ++ @import("../../../linesOperations/browser/linesOperations.zig").editor_actions;
    for (&actions) |action| if (std.mem.eql(u8, action.command.id, id)) return instantiation.invokeFunction(Handler.run, .{action});
    return error.MissingAction;
}

fn runCase(case: Case) !void {
    errdefer std.debug.print("Linked editing case {s}\n", .{case.name});
    var features = Features.init(a);
    defer features.deinit();
    var provider = MatchProvider{ .pattern = case.word_pattern };
    const registration = try features.linked_editing_range_provider.register(.{ .language = "*" }, .{ .context = &provider, .provide_linked_editing_ranges = MatchProvider.provide });
    defer registration.dispose();
    var queue = @import("../../../../../base/common/windowDispatch.zig").Queue{ .io = std.testing.io };
    const editor = try all.createFromText(a, std.testing.io, case.initial, "test.ttt", 80, 20);
    defer {
        editor.deinit();
        a.destroy(editor);
    }
    editor.attachWindow(&queue);
    editor.attachLanguageServices(&features, null, null);
    try editor.updateOption(.linkedEditing, true);
    const linked = editor.getContribution(Contribution).?;
    linked.setDebounceDuration(0);
    try editor.setPosition(.init(1, case.column));
    _ = linked.update.flush(0);
    if (case.selection) |s| {
        try editor.setSelection(s);
        _ = linked.update.flush(0);
    }
    if (case.edit_other) {
        try editor.executeEdits(&.{.{ .range = .init(1, 8, 1, 11), .text = "other" }});
        _ = linked.update.flush(0);
    }
    const count = if (case.command == null) case.inputs.len else @as(usize, if (case.quick) 3 else 1);
    for (0..count) |i| {
        if (i == 1) if (case.move_to) |col| {
            try editor.setPosition(.init(1, col));
            _ = linked.update.flush(0);
        };
        if (case.command) |cmd| {
            if (std.mem.eql(u8, cmd, "deleteLeft")) try editor.deleteLeft() else try runDeleteAction(editor.interface(), cmd);
        } else if (case.paste) try editor.pasteText(case.inputs[i]) else try editor.insertText(case.inputs[i]);
        // Upstream awaits the sync trigger after both quick edits and
        // explicitly requests ranges before letting the 0 ms timer fire.
        if (case.quick and i == 0) continue;
        if (case.quick and i == 1) try linked.updateRanges(false);
        _ = linked.sync.flush(0);
    }
    for (0..case.undo) |_| try editor.undo();
    if (case.redo) try editor.redo();
    _ = linked.sync.flush(0);
    _ = linked.update.flush(0);
    const text = try editor.model.getValue(null, false);
    defer text.deinit();
    try std.testing.expectEqualStrings(case.expected, text.items);
}

test "LinkedEditing: upstream insert, move, breakout, delete and undo cases" {
    const cases = [_]Case{
        .{ .name = "Simple insert - initial", .column = 2, .inputs = &.{"i"}, .expected = "<iooo></iooo>" },
        .{ .name = "Simple insert - middle", .column = 3, .inputs = &.{"i"}, .expected = "<oioo></oioo>" },
        .{ .name = "Simple insert - end", .column = 5, .inputs = &.{"i"}, .expected = "<oooi></oooi>" },
        .{ .name = "Simple insert end - initial", .column = 8, .inputs = &.{"i"}, .expected = "<iooo></iooo>" },
        .{ .name = "Simple insert end - middle", .column = 9, .inputs = &.{"i"}, .expected = "<oioo></oioo>" },
        .{ .name = "Simple insert end - end", .column = 11, .inputs = &.{"i"}, .expected = "<oooi></oooi>" },
        .{ .name = "Simple insert - out of boundary", .column = 1, .inputs = &.{"i"}, .expected = "i<ooo></ooo>" },
        .{ .name = "Simple insert - out of boundary 2", .column = 6, .inputs = &.{"i"}, .expected = "<ooo>i</ooo>" },
        .{ .name = "Simple insert - out of boundary 3", .column = 7, .inputs = &.{"i"}, .expected = "<ooo><i/ooo>" },
        .{ .name = "Simple insert - out of boundary 4", .column = 12, .inputs = &.{"i"}, .expected = "<ooo></ooo>i" },
        .{ .name = "Continuous insert", .column = 2, .inputs = &.{ "i", "i" }, .expected = "<iiooo></iiooo>" },
        .{ .name = "Quick inserts with a range update before synchronization", .column = 2, .quick = true, .inputs = &.{ "i", "j", "k" }, .expected = "<ijkooo></ijkooo>" },
        .{ .name = "Quick inserts in closing tag with a range update before synchronization", .column = 8, .quick = true, .inputs = &.{ "i", "j", "k" }, .expected = "<ijkooo></ijkooo>" },
        .{ .name = "Insert - move - insert", .column = 2, .move_to = 4, .inputs = &.{ "i", "i" }, .expected = "<ioioo></ioioo>" },
        .{ .name = "Insert - move - insert outside region", .column = 2, .move_to = 7, .inputs = &.{ "i", "i" }, .expected = "<iooo>i</iooo>" },
        .{ .name = "Edits outside the reference range refresh linked editing", .column = 2, .edit_other = true, .inputs = &.{"i"}, .expected = "<iooo></other>" },
        .{ .name = "Selection insert - simple", .column = 2, .selection = .init(1, 2, 1, 3), .inputs = &.{"i"}, .expected = "<ioo></ioo>" },
        .{ .name = "Selection insert - whole", .column = 2, .selection = .init(1, 2, 1, 5), .inputs = &.{"i"}, .expected = "<i></i>" },
        .{ .name = "Selection insert - across boundary", .column = 2, .selection = .init(1, 1, 1, 3), .inputs = &.{"i"}, .expected = "ioo></oo>" },
        .{ .name = "Breakout - type space", .column = 5, .inputs = &.{" "}, .expected = "<ooo ></ooo>" },
        .{ .name = "Breakout - type space then undo", .column = 5, .inputs = &.{" "}, .undo = 1, .expected = "<ooo></ooo>" },
        .{ .name = "Breakout - type space in middle", .column = 4, .inputs = &.{" "}, .expected = "<oo o></ooo>" },
        .{ .name = "Breakout - paste content starting with space", .column = 5, .paste = true, .inputs = &.{" i=\"i\""}, .expected = "<ooo i=\"i\"></ooo>" },
        .{ .name = "Breakout - paste content starting with space then undo", .column = 5, .paste = true, .inputs = &.{" i=\"i\""}, .undo = 1, .expected = "<ooo></ooo>" },
        .{ .name = "Breakout - paste content starting with space in middle", .column = 4, .paste = true, .inputs = &.{" i"}, .expected = "<oo io></ooo>" },
        .{ .name = "Breakout with stop pattern - insert", .column = 2, .word_pattern = "[a-yA-Y]+", .inputs = &.{"i"}, .expected = "<iooo></iooo>" },
        .{ .name = "Breakout with stop pattern - insert stop char", .column = 2, .word_pattern = "[a-yA-Y]+", .inputs = &.{"z"}, .expected = "<zooo></ooo>" },
        .{ .name = "Breakout with stop pattern - paste char", .column = 2, .word_pattern = "[a-yA-Y]+", .paste = true, .inputs = &.{"z"}, .expected = "<zooo></ooo>" },
        .{ .name = "Breakout with stop pattern - paste string", .column = 2, .word_pattern = "[a-yA-Y]+", .paste = true, .inputs = &.{"zo"}, .expected = "<zoooo></ooo>" },
        .{ .name = "Breakout with stop pattern - insert at end", .column = 5, .word_pattern = "[a-yA-Y]+", .inputs = &.{"z"}, .expected = "<oooz></ooo>" },
        .{ .name = "Breakout with stop pattern - insert stop char, respos", .column = 2, .word_pattern = "[a-eA-E]+", .inputs = &.{"i"}, .expected = "<iooo></ooo>" },
        .{ .name = "Delete - left char", .column = 5, .command = "deleteLeft", .expected = "<oo></oo>" },
        .{ .name = "Quick deletes with a range update before synchronization", .column = 5, .quick = true, .command = "deleteLeft", .expected = "<></>" },
        .{ .name = "Delete - left char then undo", .column = 5, .command = "deleteLeft", .undo = 1, .expected = "<ooo></ooo>" },
        .{ .name = "Delete - left word", .column = 5, .command = "deleteWordLeft", .expected = "<></>" },
        .{ .name = "Delete - left word then undo", .column = 5, .command = "deleteWordLeft", .undo = 2, .expected = "<ooo></ooo>" },
        .{ .name = "Delete - left all then undo twice", .column = 5, .command = "deleteAllLeft", .undo = 2, .expected = "<ooo></ooo>" },
        .{ .name = "Delete - selection", .column = 5, .selection = .init(1, 2, 1, 3), .command = "deleteLeft", .expected = "<oo></oo>" },
        .{ .name = "Delete - selection across boundary", .column = 3, .selection = .init(1, 1, 1, 3), .command = "deleteLeft", .expected = "oo></oo>" },
        .{ .name = "Undo/redo - simple undo", .column = 2, .inputs = &.{"i"}, .undo = 2, .expected = "<ooo></ooo>" },
        .{ .name = "Undo/redo - simple undo/redo", .column = 2, .inputs = &.{"i"}, .undo = 1, .redo = true, .expected = "<iooo></iooo>" },
        .{ .name = "Multiline insert", .column = 2, .initial = "<ooo>\n</ooo>", .inputs = &.{"i"}, .expected = "<iooo>\n</iooo>" },
    };
    for (cases) |case| try runCase(case);
}
