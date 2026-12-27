// Ported & terminal editor view test suite (previously inline in `src/tui/editorView.zig`
// and `src/tui/editorView.test.zig`). Lives under `workbench/test/browser/` because
// several tests construct workbench `ColorThemeData`, `ThemeColors`, `SyntaxTheme`,
// and `TextMateTokenizationFeature` fixtures.
const std = @import("std");
const ui = @import("ui");
const editor_view_mod = @import("../../../editor/standalone/browser/terminalEditorView.zig");
const View = editor_view_mod.View;
const Cell = editor_view_mod.Cell;
const CellFlag = editor_view_mod.CellFlag;
const DecorationOwner = editor_view_mod.DecorationOwner;
const applyFlagPaint = editor_view_mod.applyFlagPaint;
const decorationBit = editor_view_mod.decorationBit;
const selectionFallback = editor_view_mod.selectionFallback;
const fadeOver = editor_view_mod.fadeOver;
const color = editor_view_mod.color;
const bracket_match_background = editor_view_mod.bracket_match_background;
const current_line_background = editor_view_mod.current_line_background;
const cursor_background_fallback = editor_view_mod.cursor_background_fallback;
const dark_bracket_highlight_colors = editor_view_mod.dark_bracket_highlight_colors;
const dark_unexpected_bracket_color = editor_view_mod.dark_unexpected_bracket_color;
const default_text_color = editor_view_mod.default_text_color;
const diff_filler_background = editor_view_mod.diff_filler_background;
const diff_insert_char_background = editor_view_mod.diff_insert_char_background;
const diff_insert_line_background = editor_view_mod.diff_insert_line_background;
const find_match_background = editor_view_mod.find_match_background;
const indent_guide_active_color = editor_view_mod.indent_guide_active_color;
const indent_guide_color = editor_view_mod.indent_guide_color;
const overview_bracket_color = editor_view_mod.overview_bracket_color;
const overview_find_color = editor_view_mod.overview_find_color;
const overview_word_color = editor_view_mod.overview_word_color;
const scrollbar_thumb_color = editor_view_mod.scrollbar_thumb_color;
const selection_background_dark = editor_view_mod.selection_background_dark;
const selection_background_hc_dark = editor_view_mod.selection_background_hc_dark;
const selection_background_hc_light = editor_view_mod.selection_background_hc_light;
const selection_background_light = editor_view_mod.selection_background_light;
const selection_foreground_hc_dark = editor_view_mod.selection_foreground_hc_dark;
const selection_foreground_hc_light = editor_view_mod.selection_foreground_hc_light;
const whitespace_fallback_alpha = editor_view_mod.whitespace_fallback_alpha;

const editor_all = @import("../../../editor/editor.all.zig");
const Editor = @import("../../../editor/browser/widget/codeEditor/codeEditorWidgetTerminal.zig").Editor;
const editorBrowser = @import("../../../editor/browser/editorBrowser.zig");
const editor_css = @import("../../../editor/browser/editorCss.zig");
const editor_options = @import("../../../editor/common/config/editorOptions.zig");
const Position = @import("../../../editor/common/core/position.zig").Position;
const Range = @import("../../../editor/common/core/range.zig").Range;
const Selection = @import("../../../editor/common/core/selection.zig").Selection;
const model_module = @import("../../../editor/common/model.zig");
const ModelDeltaDecoration = model_module.ModelDeltaDecoration;
const ModelDecorationOptions = model_module.ModelDecorationOptions;
const view_events = @import("../../../editor/common/viewEvents.zig");
const tokenization = @import("../../../editor/common/tokenizationRegistry.zig");
const decorationsOverviewRuler = @import("../../../editor/browser/viewParts/overviewRuler/decorationsOverviewRuler.zig");
const folding_contribution = @import("../../../editor/contrib/folding/browser/folding.zig").FoldingController;
const MarkerDecorationsService = @import("../../../editor/common/services/markerDecorationsService.zig").MarkerDecorationsService;
const markers_mod = @import("../../../platform/markers/common/markers.zig");
const MarkerService = @import("../../../platform/markers/common/markerService.zig").MarkerService;
const theme_mod = @import("../../../platform/theme/common/theme.zig");
const theme_colors_mod = @import("../../browser/themeColors.zig");
const SyntaxTheme = @import("../../services/themes/browser/syntaxTheme.zig").SyntaxTheme;

fn rowText(view: *View, allocator: std.mem.Allocator, row: usize) ![]u8 {
    return view.surface.grid().rowText(allocator, row);
}

fn numberedLines(allocator: std.mem.Allocator, count: usize) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var buffer: [32]u8 = undefined;
    for (0..count) |index| {
        if (index != 0) try out.append(allocator, '\n');
        const text = try std.fmt.bufPrint(&buffer, "line{d}", .{index});
        try out.appendSlice(allocator, text);
    }
    return out.toOwnedSlice(allocator);
}

test "View: text, gutter and status" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(allocator, io, "a\nb", "test.txt", 80, 5);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    const view = try View.init(allocator, editor);
    defer view.deinit();

    view.setStatusText("test status", "");
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    const row0 = try rowText(view, allocator, 0);
    defer allocator.free(row0);
    try std.testing.expect(std.mem.indexOf(u8, row0, "1") != null);
    try std.testing.expect(std.mem.indexOf(u8, row0, "a") != null);

    const row1 = try rowText(view, allocator, 1);
    defer allocator.free(row1);
    try std.testing.expect(std.mem.indexOf(u8, row1, "2") != null);
    try std.testing.expect(std.mem.indexOf(u8, row1, "b") != null);

    const status = try rowText(view, allocator, 4);
    defer allocator.free(status);
    try std.testing.expect(std.mem.indexOf(u8, status, "test status") != null);

    const cursor = view.cursorCell().?;
    try std.testing.expectEqual(@as(usize, 0), cursor.row);
    try std.testing.expectEqual(editor.gutterWidth(), cursor.col);
}

test "View: content requests text, chrome requests default" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(allocator, io, "abc", "test.txt", 20, 5);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    const view = try View.init(allocator, editor);
    defer view.deinit();
    view.setStatusText("test status", "");

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    // Text cells, the empty space after the line, and the content area below
    // the last line all take the browser's I-beam.
    try std.testing.expectEqual(ui.Pointer.text, try view.pointerAt(editor.gutterWidth(), 0));
    try std.testing.expectEqual(ui.Pointer.text, try view.pointerAt(15, 0));
    try std.testing.expectEqual(ui.Pointer.text, try view.pointerAt(editor.gutterWidth(), 3));

    // Gutter, overview ruler/scrollbar and the status row keep the terminal
    // default; only the content root opts into text.
    try std.testing.expectEqual(ui.Pointer.default, try view.pointerAt(0, 0));
    try std.testing.expectEqual(ui.Pointer.default, try view.pointerAt(editor.screen_width - 1, 0));
    try std.testing.expectEqual(ui.Pointer.default, try view.pointerAt(3, editor.screen_height - 1));
}

test "View: CJK and tab runs keep the caret on the right cell" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(allocator, io, "中\tq", "test.txt", 20, 3);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    const view = try View.init(allocator, editor);
    defer view.deinit();

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    const row = try rowText(view, allocator, 0);
    defer allocator.free(row);
    try std.testing.expect(std.mem.indexOf(u8, row, "中") != null);
    try std.testing.expect(std.mem.indexOf(u8, row, "q") != null);

    // The caret is at column 1, on the first cell after the gutter.
    const cursor = view.cursorCell().?;
    try std.testing.expectEqual(editor.gutterWidth(), cursor.col);

    try editor.setCursorPosition(Position.init(1, 5));
    try view.refresh();
    try std.testing.expectEqual(Cell{ .row = 0, .col = editor.gutterWidth() + 4 }, view.cursorCell().?);
}

test "View: wordWrap off scrolls long lines through the UI scroll view" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(
        allocator,
        io,
        "0123456789abcdefghijklmnopqrstuvwxyz",
        "test.txt",
        20,
        3,
    );
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    editor.setWordWrapOptions(.off, 80, .Same, false);

    const view = try View.init(allocator, editor);
    defer view.deinit();
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    try std.testing.expectEqual(@as(usize, 1), editor.viewLineCount());
    const gutter = editor.gutterWidth();
    const grid = view.surface.grid();
    try std.testing.expectEqual(@as(u32, '0'), grid.cluster[grid.index(gutter, 0)]);

    try std.testing.expect(editor.setScrollLeft(5));
    try view.refresh();
    try view.renderAnsi(&out.writer);
    const scrolled = view.surface.grid();
    try std.testing.expectEqual(@as(u32, '5'), scrolled.cluster[scrolled.index(gutter, 0)]);
    // The gutter stays fixed while the text scrolls.
    const row = try rowText(view, allocator, 0);
    defer allocator.free(row);
    try std.testing.expect(std.mem.indexOf(u8, row, "1") != null);

    try std.testing.expect(editor.setScrollLeft(0));
    try view.refresh();
    try view.renderAnsi(&out.writer);
    const reset = view.surface.grid();
    try std.testing.expectEqual(@as(u32, '0'), reset.cluster[reset.index(gutter, 0)]);

    // The editor scrollbar consumes the horizontal wheel; the UI scroll
    // viewport mirrors ViewLayout's position during rendering.
    var wheel = ui.MouseEvent{ .kind = .wheel, .x = gutter + 1, .y = 0, .delta_x = 4 };
    _ = try view.dispatchMouse(&wheel);
    try std.testing.expectEqual(@as(usize, 4), editor.scrollLeft());
    try view.refresh();
    try view.renderAnsi(&out.writer);
    const wheeled = view.surface.grid();
    try std.testing.expectEqual(@as(u32, '4'), wheeled.cluster[wheeled.index(gutter, 0)]);

    // Clicking a scrolled cell maps through the same offset.
    var down = ui.MouseEvent{ .kind = .down, .x = gutter, .y = 0, .button = .left };
    _ = try view.dispatchMouse(&down);
    try std.testing.expectEqual(@as(usize, 5), editor.modelCursorPosition().column);

    // Moving the caret to the end reveals the far side of the long line.
    try editor.setCursorPosition(Position.init(1, 36));
    try std.testing.expect(editor.scrollLeft() > 0);
    try view.refresh();
    try view.renderAnsi(&out.writer);
    const tail = view.surface.grid();
    try std.testing.expectEqual(@as(u32, 'o'), tail.cluster[tail.index(gutter, 0)]);
    try std.testing.expectEqual(Cell{ .row = 0, .col = gutter + 35 - editor.scrollLeft() }, view.cursorCell().?);

    try editor.setCursorPosition(Position.init(1, 1));
    try view.refresh();
    try view.renderAnsi(&out.writer);
    const head = view.surface.grid();
    try std.testing.expectEqual(@as(u32, '0'), head.cluster[head.index(gutter, 0)]);
}

test "View: wrapped continuation leaves a blank gutter cell" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(
        allocator,
        io,
        "abcdefghij klmno",
        "test.txt",
        12,
        6,
    );
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    const view = try View.init(allocator, editor);
    defer view.deinit();

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    var row: usize = 0;
    while (row < editor.textHeight()) : (row += 1) {
        const text = try rowText(view, allocator, row);
        defer allocator.free(text);
        // Upstream renders an empty line-number string for wrapped
        // continuation rows; neither the invented arrow nor a filler appears.
        try std.testing.expect(std.mem.indexOf(u8, text, "↪") == null);
        try std.testing.expect(std.mem.indexOf(u8, text, "~") == null);
    }
}

test "View: primary caret follows clicks and movement across wrapped rows" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    // Five text cells per view line: abcde / fghij / klmno.
    const editor = try editor_all.createFromText(allocator, io, "abcdefghijklmno", "test.txt", 13, 6);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    const view = try View.init(allocator, editor);
    defer view.deinit();
    const gutter = editor.gutterWidth();
    try std.testing.expectEqual(@as(usize, 3), editor.viewLineCount());

    var click = testMouse(.down, gutter + 2, 1);
    try std.testing.expect(try view.dispatchMouse(&click));
    try std.testing.expectEqual(Position.init(1, 8), editor.modelCursorPosition());
    try std.testing.expectEqual(Position.init(2, 3), editor.viewCursorPosition());
    try std.testing.expectEqual(Cell{ .row = 1, .col = gutter + 2 }, view.cursorCell().?);

    try editor.moveRight(false);
    try std.testing.expectEqual(Position.init(1, 9), editor.modelCursorPosition());
    try std.testing.expectEqual(Cell{ .row = 1, .col = gutter + 3 }, view.cursorCell().?);

    try editor.setCursorPosition(Position.init(1, 13));
    try std.testing.expectEqual(Position.init(3, 3), editor.viewCursorPosition());
    try std.testing.expectEqual(Cell{ .row = 2, .col = gutter + 2 }, view.cursorCell().?);
}

test "View: secondary caret uses its wrapped view column" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(allocator, io, "abcdefghij", "test.txt", 13, 5);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    const view = try View.init(allocator, editor);
    defer view.deinit();
    _ = view.setFocused(true);
    try editor.setSelections(&.{ Selection.init(1, 2, 1, 2), Selection.init(1, 8, 1, 8) });
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    const gutter = editor.gutterWidth();
    const grid = view.surface.grid();
    try std.testing.expectEqual(Cell{ .row = 0, .col = gutter + 1 }, view.cursorCell().?);
    try std.testing.expectEqual(
        ui.cell.packColor(.{ .r = 149, .g = 149, .b = 149 }),
        grid.bg[grid.index(gutter + 2, 1)],
    );
    try std.testing.expectEqual(
        ui.cell.packColor(.{ .r = 30, .g = 30, .b = 30 }),
        grid.fg[grid.index(gutter + 2, 1)],
    );
    try std.testing.expectEqual(@as(u16, 0), grid.attrs[grid.index(gutter + 2, 1)] & ui.cell.Attr.inverse);
    try std.testing.expectEqual(@as(u16, 0), grid.attrs[grid.index(gutter, 1)] & ui.cell.Attr.inverse);
}

test "View: secondary caret at the end of a line keeps its cell" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(allocator, io, "alpha beta\ngamma delta", "test.txt", 40, 5);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    const view = try View.init(allocator, editor);
    defer view.deinit();
    _ = view.setFocused(true);
    // The second caret is one past the last glyph, like `Ctrl+D` on the final
    // word of a line. Upstream paints it in the cell after the text.
    try editor.setSelections(&.{ Selection.init(1, 2, 1, 2), Selection.init(1, 11, 1, 11) });
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    const gutter = editor.gutterWidth();
    const grid = view.surface.grid();
    const caret = ui.cell.packColor(.{ .r = 149, .g = 149, .b = 149 });
    try std.testing.expectEqual(Cell{ .row = 0, .col = gutter + 1 }, view.cursorCell().?);
    try std.testing.expectEqual(caret, grid.bg[grid.index(gutter + 10, 0)]);
    try std.testing.expectEqual(
        ui.cell.packColor(.{ .r = 30, .g = 30, .b = 30 }),
        grid.fg[grid.index(gutter + 10, 0)],
    );
    // The cell before the line-end caret keeps the editor background.
    try std.testing.expect(grid.bg[grid.index(gutter + 9, 0)] != caret);
}

test "View: line-end cursors paint the end cell of every line" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(
        allocator,
        io,
        "alpha beta\ngamma delta\nthird line",
        "test.txt",
        40,
        6,
    );
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    const view = try View.init(allocator, editor);
    defer view.deinit();
    _ = view.setFocused(true);
    // `Editor: Add Cursors to Line Ends` places every caret one past its line.
    try editor.setSelections(&.{
        Selection.init(1, 11, 1, 11),
        Selection.init(2, 12, 2, 12),
        Selection.init(3, 11, 3, 11),
    });
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    const gutter = editor.gutterWidth();
    const grid = view.surface.grid();
    const caret = ui.cell.packColor(.{ .r = 149, .g = 149, .b = 149 });
    // The primary caret stays the hardware cursor; the other two are cells.
    try std.testing.expectEqual(Cell{ .row = 0, .col = gutter + 10 }, view.cursorCell().?);
    try std.testing.expectEqual(caret, grid.bg[grid.index(gutter + 11, 1)]);
    try std.testing.expectEqual(caret, grid.bg[grid.index(gutter + 10, 2)]);
}

test "View: host cursor colors paint primary and secondary block cursors" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(
        allocator,
        io,
        "alpha beta\ngamma delta",
        "test.txt",
        40,
        6,
    );
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    const view = try View.init(allocator, editor);
    defer view.deinit();
    _ = view.setFocused(true);
    try editor.setSelections(&.{
        Selection.init(1, 1, 1, 1),
        Selection.init(2, 1, 2, 1),
    });
    var owner: u8 = 0;
    const colors = editor_options.TextEditorCursorColors{
        .primary = .{ .foreground = .{ 0x3c, 0x38, 0x36 }, .background = .{ 0xfe, 0x80, 0x19 } },
        .secondary = .{ .foreground = .{ 0x3c, 0x38, 0x36 }, .background = .{ 0xd6, 0x5d, 0x0e } },
    };
    editor.setCursorStyleOverride(&owner, .Block);
    editor.setCursorColorsOverride(&owner, colors);
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    const gutter = editor.gutterWidth();
    const grid = view.surface.grid();
    const primary_bg = ui.cell.packColor(.{ .r = 0xfe, .g = 0x80, .b = 0x19 });
    const secondary_bg = ui.cell.packColor(.{ .r = 0xd6, .g = 0x5d, .b = 0x0e });
    const foreground = ui.cell.packColor(.{ .r = 0x3c, .g = 0x38, .b = 0x36 });
    const primary = grid.index(gutter, 0);
    const secondary = grid.index(gutter, 1);
    try std.testing.expectEqual(primary_bg, grid.bg[primary]);
    try std.testing.expectEqual(foreground, grid.fg[primary]);
    try std.testing.expectEqual(secondary_bg, grid.bg[secondary]);
    try std.testing.expectEqual(foreground, grid.fg[secondary]);
    // The painted block replaces the hardware caret cell.
    try std.testing.expect(view.surface.document().text_cursor == null);

    editor.setCursorColorsOverride(&owner, null);
    try view.renderAnsi(&out.writer);
    try std.testing.expect(view.surface.document().text_cursor != null);
    const restored = view.surface.grid();
    try std.testing.expect(restored.bg[restored.index(gutter, 0)] != primary_bg);
    try std.testing.expectEqual(Cell{ .row = 0, .col = gutter }, view.cursorCell().?);
}

test "View: wrapped caret follows painted indentation tabs and wide characters" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const text = "    abcdefghijklmnop 中\tQ";
    const editor = try editor_all.createFromText(allocator, io, text, "test.txt", 20, 8);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    editor.setWordWrapOptions(.on, 80, .Same, false);
    const view = try View.init(allocator, editor);
    defer view.deinit();
    // Q follows a wide character and a tab on an indented continuation.
    try editor.setCursorPosition(Position.init(1, text.len));
    const position = editor.viewCursorPosition();
    try std.testing.expect(position.lineNumber > 1);
    const data = try editor.viewLineData(position.lineNumber);
    try std.testing.expect(data.minColumn > 1);
    try std.testing.expect(std.mem.indexOf(u8, data.content, "中\tQ") != null);

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);
    const cursor = view.cursorCell().?;
    try std.testing.expect(cursor.col > editor.gutterWidth() + data.minColumn - 1);
    const grid = view.surface.grid();
    try std.testing.expectEqual(@as(u32, 'Q'), grid.cluster[grid.index(cursor.col, cursor.row)]);
}

test "View: selection paints the theme background and dims covered text" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(allocator, io, "hello", "test.txt", 20, 3);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    try editor.moveRight(true);
    try editor.moveRight(true);

    const view = try View.init(allocator, editor);
    defer view.deinit();

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    const grid = view.surface.grid();
    const gutter = editor.gutterWidth();
    // No theme is installed: the dark registry default is the selection
    // background and plain text is the terminal default, so the covered glyph
    // is composited from the fallback foreground.
    try std.testing.expectEqual(
        ui.cell.packColor(color(selection_background_dark)),
        grid.bg[grid.index(gutter, 0)],
    );
    try std.testing.expectEqual(
        ui.cell.packColor(color([3]u8{ 154, 167, 179 })),
        grid.fg[grid.index(gutter, 0)],
    );
    try std.testing.expectEqual(@as(u16, 0), grid.attrs[grid.index(gutter, 0)] & ui.cell.Attr.inverse);

    // The unselected cell keeps the current-line background and no inverse
    // video: only the selection cells are covered.
    try std.testing.expectEqual(
        ui.cell.packColor(color(current_line_background)),
        grid.bg[grid.index(gutter + 2, 0)],
    );
    try std.testing.expectEqual(@as(u16, 0), grid.attrs[grid.index(gutter + 2, 0)] & ui.cell.Attr.inverse);
}

test "View: selection spans wrapped continuation rows" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    // Six gutter columns and the two-column overview ruler leave five text
    // columns, so this wraps as abcde / fghij.
    const editor = try editor_all.createFromText(allocator, io, "abcdefghij", "test.txt", 13, 5);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    try editor.setSelection(Range.init(1, 1, 1, 11));

    const view = try View.init(allocator, editor);
    defer view.deinit();

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    const grid = view.surface.grid();
    const gutter = editor.gutterWidth();
    try std.testing.expectEqual(@as(usize, 2), editor.viewLineCount());
    // Both visual rows belong to the selected model line; the continuation row
    // must carry the selection background from its first cell.
    try std.testing.expectEqual(
        ui.cell.packColor(color(selection_background_dark)),
        grid.bg[grid.index(gutter, 0)],
    );
    try std.testing.expectEqual(
        ui.cell.packColor(color(selection_background_dark)),
        grid.bg[grid.index(gutter, 1)],
    );
}

test "View: selection uses the installed theme colors" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(allocator, io, "hello", "test.txt", 20, 3);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    try editor.moveRight(true);
    try editor.moveRight(true);

    const color_utils = @import("../../../platform/theme/common/colorUtils.zig");
    const color_theme = @import("../../services/themes/common/colorThemeData.zig");
    var registry = color_utils.ColorRegistry.init(allocator);
    defer registry.deinit();
    const theme = try color_theme.ColorThemeData.createUnloadedTheme(allocator, &registry, "test-dark", &.{
        .{ "editor.background", "#101010" },
        .{ "editor.foreground", "#e0e0e0" },
        .{ "editor.selectionBackground", "#123456" },
    });
    defer theme.deinit();
    const palette = theme_colors_mod.ThemeColors.init(theme);

    const next = try color_theme.ColorThemeData.createUnloadedTheme(allocator, &registry, "second-dark", &.{
        .{ "editor.background", "#101010" },
        .{ "editor.foreground", "#e0e0e0" },
        .{ "editor.selectionBackground", "#654321" },
    });
    defer next.deinit();
    const next_palette = theme_colors_mod.ThemeColors.init(next);

    const view = try View.init(allocator, editor);
    defer view.deinit();
    try view.paint();
    const gutter_node = view.gutter_root.?;
    const scrollbar = view.scrollbar_root.?;
    const overlay = view.overlay_widgets_root.?;
    const content = view.content_widgets_root.?;
    const lines = view.terminal_view_host.viewRef().getViewLines();
    const line = lines.getViewLine(1).?.dom_node.?;
    view.setThemeColors(palette.interface());

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    try std.testing.expectEqual(gutter_node, view.gutter_root.?);
    try std.testing.expectEqual(scrollbar, view.scrollbar_root.?);
    try std.testing.expectEqual(overlay, view.overlay_widgets_root.?);
    try std.testing.expectEqual(content, view.content_widgets_root.?);
    try std.testing.expectEqual(line, lines.getViewLine(1).?.dom_node.?);
    const grid = view.surface.grid();
    const gutter = editor.gutterWidth();
    try std.testing.expectEqual(
        ui.cell.packColor(.{ .r = 0x12, .g = 0x34, .b = 0x56 }),
        grid.bg[grid.index(gutter, 0)],
    );
    // `editor.foreground` (#e0e0e0) composited 30% toward the selection color.
    try std.testing.expectEqual(
        ui.cell.packColor(.{ .r = 162, .g = 172, .b = 183 }),
        grid.fg[grid.index(gutter, 0)],
    );
    try std.testing.expectEqual(@as(u16, 0), grid.attrs[grid.index(gutter, 0)] & ui.cell.Attr.inverse);

    // Same scheme and background, different selection color.
    view.setThemeColors(next_palette.interface());
    try view.paint();
    try std.testing.expectEqual(line, lines.getViewLine(1).?.dom_node.?);
    try std.testing.expectEqual(overlay, view.overlay_widgets_root.?);
    try std.testing.expectEqual(ui.cell.packColor(.{ .r = 0x65, .g = 0x43, .b = 0x21 }), view.surface.grid().bg[grid.index(gutter, 0)]);
}

test "View: highlight backgrounds composite over a selection" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(allocator, io, "foo foo", "test.txt", 20, 3);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    try editor.setSelection(Range.init(1, 1, 1, 4));

    const color_utils = @import("../../../platform/theme/common/colorUtils.zig");
    const color_theme = @import("../../services/themes/common/colorThemeData.zig");
    var registry = color_utils.ColorRegistry.init(allocator);
    defer registry.deinit();
    const theme = try color_theme.ColorThemeData.createUnloadedTheme(allocator, &registry, "test-dark-occurrences", &.{
        .{ "editor.background", "#101010" },
        .{ "editor.foreground", "#e0e0e0" },
        .{ "editor.selectionBackground", "#204080" },
        .{ "editor.inactiveSelectionBackground", "#204080" },
        // Half-transparent gray: the browser stacks it over the selection.
        .{ "editor.wordHighlightBackground", "#80808080" },
        .{ "editor.findMatchBackground", "#80808080" },
    });
    defer theme.deinit();
    const palette = theme_colors_mod.ThemeColors.init(theme);

    const view = try View.init(allocator, editor);
    defer view.deinit();
    view.setThemeColors(palette.interface());
    try view.setWordHighlights(&[_]editorBrowser.Decoration{
        .{ .range = Range.init(1, 1, 1, 4), .kind = .word_highlight },
        .{ .range = Range.init(1, 5, 1, 8), .kind = .word_highlight },
    });
    try view.refresh();

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    const grid = view.surface.grid();
    const gutter = editor.gutterWidth();
    // Selection #204080 under the half-transparent #808080 highlight.
    try std.testing.expectEqual(
        ui.cell.packColor(.{ .r = 80, .g = 96, .b = 128 }),
        grid.bg[grid.index(gutter, 0)],
    );
    // The unselected occurrence is the same highlight over the editor
    // background, so the two ranges stay visually distinct.
    try std.testing.expectEqual(
        ui.cell.packColor(.{ .r = 72, .g = 72, .b = 72 }),
        grid.bg[grid.index(gutter + 4, 0)],
    );
    try std.testing.expect(grid.bg[grid.index(gutter, 0)] != grid.bg[grid.index(gutter + 4, 0)]);

    // A current find match under a selection must composite with the
    // selection, not cover it.
    try view.setWordHighlights(&.{});
    try view.setSearchHighlights(&[_]editorBrowser.Decoration{
        .{ .range = Range.init(1, 1, 1, 4), .kind = .current_find_match },
    });
    try view.refresh();
    try view.renderAnsi(&out.writer);

    try std.testing.expectEqual(
        ui.cell.packColor(.{ .r = 80, .g = 96, .b = 128 }),
        view.surface.grid().bg[view.surface.grid().index(gutter, 0)],
    );

    // An opaque highlight cannot blend, so the selection keeps the cell rather
    // than disappearing under the match color.
    const opaque_theme = try color_theme.ColorThemeData.createUnloadedTheme(allocator, &registry, "test-dark-opaque", &.{
        .{ "editor.background", "#101010" },
        .{ "editor.selectionBackground", "#204080" },
        .{ "editor.inactiveSelectionBackground", "#204080" },
        .{ "editor.findMatchBackground", "#808080" },
    });
    defer opaque_theme.deinit();
    const opaque_palette = theme_colors_mod.ThemeColors.init(opaque_theme);
    view.setThemeColors(opaque_palette.interface());
    try view.refresh();
    try view.renderAnsi(&out.writer);
    try std.testing.expectEqual(
        ui.cell.packColor(.{ .r = 0x20, .g = 0x40, .b = 0x80 }),
        view.surface.grid().bg[view.surface.grid().index(gutter, 0)],
    );
}

test "View: inactive selection uses the inactive theme color" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(allocator, io, "hello", "test.txt", 20, 3);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    try editor.moveRight(true);
    try editor.moveRight(true);

    const color_utils = @import("../../../platform/theme/common/colorUtils.zig");
    const color_theme = @import("../../services/themes/common/colorThemeData.zig");
    var registry = color_utils.ColorRegistry.init(allocator);
    defer registry.deinit();
    const theme = try color_theme.ColorThemeData.createUnloadedTheme(allocator, &registry, "test-dark-inactive", &.{
        .{ "editor.background", "#101010" },
        .{ "editor.foreground", "#e0e0e0" },
        .{ "editor.selectionBackground", "#123456" },
        .{ "editor.inactiveSelectionBackground", "#654321" },
    });
    defer theme.deinit();
    const palette = theme_colors_mod.ThemeColors.init(theme);
    const view = try View.init(allocator, editor);
    defer view.deinit();
    view.setThemeColors(palette.interface());

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);
    const gutter = editor.gutterWidth();
    try std.testing.expectEqual(
        ui.cell.packColor(.{ .r = 0x65, .g = 0x43, .b = 0x21 }),
        view.surface.grid().bg[view.surface.grid().index(gutter + 1, 0)],
    );

    _ = view.setFocused(true);
    try view.refresh();
    try view.renderAnsi(&out.writer);
    try std.testing.expectEqual(
        ui.cell.packColor(.{ .r = 0x12, .g = 0x34, .b = 0x56 }),
        view.surface.grid().bg[view.surface.grid().index(gutter + 1, 0)],
    );
}

test "View: sticky definition hover uses the projected model and clears on leave" {
    const allocator = std.testing.allocator;
    var features = @import("../../../editor/common/services/languageFeaturesService.zig").LanguageFeaturesService.init(allocator);
    defer features.deinit();
    const Probe = struct {
        calls: usize = 0,
        column: usize = 0,
        fn provide(context: *anyopaque, a: std.mem.Allocator, model: @import("../../../editor/common/model.zig").ITextModel, p: Position, _: @import("../../../base/common/cancellation.zig").CancellationToken) ![]@import("../../../editor/common/languages.zig").LocationLink {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.calls += 1;
            self.column = p.column;
            const result = try a.alloc(@import("../../../editor/common/languages.zig").LocationLink, 1);
            result[0] = .{ .uri = try @import("../../../base/common/stdUri.zig").resourceKey(a, model.uri()), .range = .init(1, 1, 1, 4), .target_selection_range = .init(1, 1, 1, 4) };
            return result;
        }
    };
    var probe = Probe{};
    const registration = try features.definition_provider.register(.{ .language = "*" }, .{ .context = &probe, .provide_definition = Probe.provide });
    defer registration.dispose();
    const editor = try editor_all.createFromText(allocator, std.testing.io, "fn main() {}\n", "test.zig", 40, 8);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    editor.attachLanguageServices(&features, null, null);
    const view = try View.init(allocator, editor);
    defer view.deinit();
    const controller = editor.getContribution(@import("../../../editor/contrib/stickyScroll/browser/stickyScrollController.zig").StickyScrollController).?;
    var host = view.stickyScrollHost();
    host.attach(controller);
    const iface = host.interface();
    controller.widget.line_numbers.clearRetainingCapacity();
    try controller.widget.line_numbers.append(allocator, 1);
    for (0..2) |_| iface.on_definition_hover.?(&host, 0, Position.init(1, 1), .{ .ctrl = true });
    try std.testing.expectEqual(@as(usize, 1), probe.calls);
    try std.testing.expectEqual(@as(usize, 2), probe.column);
    try std.testing.expectEqual(@as(?usize, 0), controller.widget.candidate_index);
    iface.on_definition_hover.?(&host, 0, null, .{});
    try std.testing.expect(controller.widget.candidate_index == null);
}

test "View: focused standalone view exposes the hardware caret" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(allocator, io, "one\ntwo", "test.txt", 20, 4);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    const view = try View.init(allocator, editor);
    defer view.deinit();
    _ = view.setFocused(true);
    try view.refresh();
    try view.paint();
    const presentation = view.cursorPresentation() orelse return error.MissingCaret;
    try std.testing.expectEqual(@as(usize, 0), presentation.cell.row);
}

test "View: current-line border paints on the cell-border plane" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(allocator, io, "one\ntwo", "test.txt", 20, 4);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    const color_utils = @import("../../../platform/theme/common/colorUtils.zig");
    const color_theme = @import("../../services/themes/common/colorThemeData.zig");
    var registry = color_utils.ColorRegistry.init(allocator);
    defer registry.deinit();
    const theme = try color_theme.ColorThemeData.createUnloadedTheme(allocator, &registry, "test-dark-border", &.{
        .{ "editor.background", "#101010" },
        .{ "editor.foreground", "#e0e0e0" },
        .{ "editor.lineHighlightBorder", "#ff0000" },
    });
    defer theme.deinit();
    const palette = theme_colors_mod.ThemeColors.init(theme);
    const view = try View.init(allocator, editor);
    defer view.deinit();
    try view.refresh();
    view.surface.setCellBorders(true);
    view.setThemeColors(palette.interface());
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);
    const grid = view.surface.grid();
    const cell = grid.index(editor.gutterWidth() + 1, 0);
    try std.testing.expect(grid.border[cell] != 0);
}

test "View: high contrast selection uses the selection foreground" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(allocator, io, "hello", "test.txt", 20, 3);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    try editor.moveRight(true);
    try editor.moveRight(true);

    const color_utils = @import("../../../platform/theme/common/colorUtils.zig");
    const color_theme = @import("../../services/themes/common/colorThemeData.zig");
    var registry = color_utils.ColorRegistry.init(allocator);
    defer registry.deinit();
    const theme = try color_theme.ColorThemeData.createUnloadedTheme(allocator, &registry, "test-hc-black", &.{
        .{ "editor.background", "#000000" },
        .{ "editor.foreground", "#ffffff" },
        .{ "editor.selectionBackground", "#ffffff" },
    });
    defer theme.deinit();
    const palette = theme_colors_mod.ThemeColors.init(theme);
    try std.testing.expectEqual(theme_mod.ColorScheme.HIGH_CONTRAST_DARK, palette.theme.theme_type);

    const view = try View.init(allocator, editor);
    defer view.deinit();
    view.setThemeColors(palette.interface());

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    const grid = view.surface.grid();
    const gutter = editor.gutterWidth();
    try std.testing.expectEqual(
        ui.cell.packColor(.{ .r = 255, .g = 255, .b = 255 }),
        grid.bg[grid.index(gutter, 0)],
    );
    // High contrast keeps the opaque selection foreground, not a blend of
    // `editor.foreground`.
    try std.testing.expectEqual(
        ui.cell.packColor(.{ .r = 0, .g = 0, .b = 0 }),
        grid.fg[grid.index(gutter, 0)],
    );
    try std.testing.expectEqual(@as(u16, 0), grid.attrs[grid.index(gutter, 0)] & ui.cell.Attr.inverse);
}

test "View: selection shows whitespace markers by default" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(allocator, io, "a b\tc d", "test.txt", 30, 3);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    try editor.setSelections(&[_]Selection{Selection.init(1, 1, 1, 5)});

    const view = try View.init(allocator, editor);
    defer view.deinit();

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    // The upstream default (`editor.renderWhitespace: selection`) replaces the
    // covered space with a middot and the covered tab with a rightwards arrow;
    // the whitespace after the selection is untouched.
    const rendered = try rowText(view, allocator, 0);
    defer allocator.free(rendered);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "a\u{00B7}b\u{2192}c d") != null);

    // Clearing the selection restores the plain text: the markers are driven by
    // the same selection state the selection background uses.
    try editor.setSelections(&[_]Selection{Selection.init(1, 5, 1, 5)});
    try view.refresh();
    try view.renderAnsi(&out.writer);
    const cleared = try rowText(view, allocator, 0);
    defer allocator.free(cleared);
    try std.testing.expect(std.mem.indexOf(u8, cleared, "a b c d") != null);
    try std.testing.expect(std.mem.indexOf(u8, cleared, "\u{00B7}") == null);
}

test "View: editor.renderWhitespace setting overrides the selection default" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(allocator, io, "a b c", "test.txt", 20, 3);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    try editor.setSelections(&[_]Selection{Selection.init(1, 1, 1, 4)});

    const view = try View.init(allocator, editor);
    defer view.deinit();

    const Settings = struct {
        value: std.json.Value = .{ .string = "none" },

        fn get(context: *anyopaque, key: []const u8, _: ?[]const u8, _: ?[]const u8) ?*const std.json.Value {
            const self: *@This() = @ptrCast(@alignCast(context));
            if (!std.mem.eql(u8, key, "editor.renderWhitespace")) return null;
            return &self.value;
        }
    };
    try view.paint();
    const widgets = view.content_widgets_root.?;
    const gutter = view.gutter_root.?;
    var settings = Settings{};
    _ = try view.applyEditorSettings(.{ .context = &settings, .get_value = Settings.get }, null, null);

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    try std.testing.expectEqual(widgets, view.content_widgets_root.?);
    try std.testing.expectEqual(gutter, view.gutter_root.?);
    const rendered = try rowText(view, allocator, 0);
    defer allocator.free(rendered);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "a b c") != null);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "\u{00B7}") == null);
}

test "View: refresh keeps the frame diff and the cursor visible" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(allocator, io, "a\nb", "test.txt", 20, 4);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    const view = try View.init(allocator, editor);
    defer view.deinit();

    var first: std.Io.Writer.Allocating = .init(allocator);
    defer first.deinit();
    try view.renderAnsi(&first.writer);
    try std.testing.expect(first.written().len > 0);

    var unchanged: std.Io.Writer.Allocating = .init(allocator);
    defer unchanged.deinit();
    try view.refresh();
    try view.renderAnsi(&unchanged.writer);
    try std.testing.expectEqual(@as(usize, 0), unchanged.written().len);

    try editor.moveDown(false);
    try view.refresh();
    var moved: std.Io.Writer.Allocating = .init(allocator);
    defer moved.deinit();
    try view.renderAnsi(&moved.writer);
    try std.testing.expect(moved.written().len > 0);
    try std.testing.expectEqual(@as(usize, 1), view.cursorCell().?.row);
}

const TestOverlay = struct {
    minimum_width: usize = 50,
    focused: bool = false,
    node: ?*ui.Node = null,
    keys: usize = 0,

    fn overlay(self: *TestOverlay) editorBrowser.IOverlayWidget {
        return .{
            .context = self,
            .get_id = getId,
            .get_position = getPosition,
            .width = width,
            .height = height,
            .build = build,
            .focus_node = focusNode,
            .is_focused = isFocused,
        };
    }

    fn getId(context: *anyopaque) []const u8 {
        _ = context;
        return "test.overlay";
    }

    fn getPosition(context: *anyopaque) editorBrowser.OverlayWidgetPositionPreference {
        _ = context;
        return .top_right_corner;
    }

    fn width(context: *anyopaque, cols: usize) usize {
        _ = context;
        return @min(cols, 6);
    }

    fn height(context: *anyopaque) usize {
        _ = context;
        return 1;
    }

    fn build(context: *anyopaque, doc: *ui.Document) !*ui.Node {
        const self: *TestOverlay = @ptrCast(@alignCast(context));
        const node = try doc.createElement(.div);
        node.setFocusable(true);
        try node.setStyle(.{
            .position = .absolute,
            .left = .{ .cells = 0 },
            .top = .{ .cells = 0 },
            .width = .{ .percent = 100 },
            .height = .{ .cells = 1 },
            .white_space = .pre,
            .reverse = true,
        });
        _ = try node.appendChild(try doc.createText("test"));
        try node.addEventListener(.{ .context = self, .key_down = onKey });
        self.node = node;
        return node;
    }

    fn focusNode(context: *anyopaque) ?*ui.Node {
        const self: *TestOverlay = @ptrCast(@alignCast(context));
        return self.node;
    }

    fn isFocused(context: *anyopaque) bool {
        const self: *TestOverlay = @ptrCast(@alignCast(context));
        return self.focused;
    }

    fn onKey(context: ?*anyopaque, event: *ui.KeyEvent) void {
        const self: *TestOverlay = @ptrCast(@alignCast(context orelse return));
        self.keys += 1;
        event.stopPropagation();
        event.preventDefault();
    }
};

test "View: registering and removing an overlay sizes content before painting" {
    const allocator = std.testing.allocator;
    const editor = try editor_all.createFromText(allocator, std.testing.io, "abc", "test.txt", 20, 4);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    const view = try View.init(allocator, editor);
    defer view.deinit();

    var overlay = TestOverlay{};
    var widget = overlay.overlay();
    widget.get_min_content_width = struct {
        fn get(context: *anyopaque) usize {
            const target: *TestOverlay = @ptrCast(@alignCast(context));
            return target.minimum_width;
        }
    }.get;
    try view.addOverlayWidget(widget);
    try std.testing.expectEqual(50, editor.viewLayout().overlay_min_width);
    overlay.minimum_width = 60;
    view.terminal_view_host.viewRef().layoutOverlayWidget(widget);
    try std.testing.expectEqual(60, editor.viewLayout().overlay_min_width);
    try view.removeOverlayWidget("test.overlay");
    try std.testing.expectEqual(0, editor.viewLayout().overlay_min_width);
}

test "View: overlay widget is placed top-right and takes focused keys" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(allocator, io, "abc", "test.txt", 20, 4);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    const view = try View.init(allocator, editor);
    defer view.deinit();

    var overlay = TestOverlay{};
    try view.addOverlayWidget(overlay.overlay());

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    const row = try rowText(view, allocator, 0);
    defer allocator.free(row);
    try std.testing.expect(std.mem.indexOf(u8, row, "test") != null);

    var event = ui.KeyEvent{ .key = .{ .char = 'x' } };
    try std.testing.expect(!view.dispatchKey(&event));

    const mounted = overlay.node;
    const overlays = view.terminal_view_host.viewRef().overlayWidgets();
    try std.testing.expect(!overlays.base.shouldRender());
    overlay.focused = true;
    view.invalidate();
    try view.render(true, false);
    try std.testing.expect(view.surface.document().activeElement() != mounted);
    const browser_view = view.terminal_view_host.viewRef();
    browser_view.layoutOverlayWidget(overlay.overlay());
    try std.testing.expect(overlays.base.shouldRender());
    try std.testing.expect(!browser_view.contentWidgets().base.shouldRender());
    try view.render(true, false);
    try std.testing.expectEqual(mounted, overlay.node);
    try std.testing.expect(view.surface.document().activeElement() != null);
    try std.testing.expect(view.dispatchKey(&event));
    try std.testing.expectEqual(@as(usize, 1), overlay.keys);
    try view.removeOverlayWidget("test.overlay");
    try std.testing.expectEqual(0, view.terminal_view_host.viewRef().overlayWidgets().entries.items.len);
    try view.render(true, false);
    browser_view.layoutOverlayWidget(overlay.overlay());
    try std.testing.expect(!overlays.base.shouldRender());
    try std.testing.expect(view.surface.document().activeElement() != mounted);
    try view.refresh();
}

const TestContentWidget = struct {
    position: Position,
    preference: editorBrowser.ContentWidgetPositionPreference = .below,
    preferences: []const editorBrowser.ContentWidgetPositionPreference = &.{},
    secondary: ?Position = null,
    width_cells: usize = 5,
    height_cells: usize = 1,
    node: ?*ui.Node = null,
    focused: bool = false,
    allow_overflow: bool = false,

    fn widget(self: *TestContentWidget) editorBrowser.IContentWidget {
        return .{
            .context = self,
            .get_id = getId,
            .get_position = getPosition,
            .width = width,
            .height = height,
            .build = build,
            .allow_editor_overflow = self.allow_overflow,
            .focus_node = focusNode,
            .is_focused = isFocused,
        };
    }

    fn getId(_: *anyopaque) []const u8 {
        return "test.content";
    }

    fn getPosition(context: *anyopaque) ?editorBrowser.IContentWidgetPosition {
        const self: *TestContentWidget = @ptrCast(@alignCast(context));
        if (self.preferences.len > 0) {
            return .{ .position = self.position, .secondary_position = self.secondary, .preference = self.preferences };
        }
        return .{ .position = self.position, .secondary_position = self.secondary, .preference = switch (self.preference) {
            .above => &.{.above},
            .below => &.{.below},
            .exact => &.{.exact},
        } };
    }

    fn width(context: *anyopaque, cols: usize) usize {
        const self: *TestContentWidget = @ptrCast(@alignCast(context));
        return @min(self.width_cells, cols);
    }

    fn height(context: *anyopaque) usize {
        const self: *TestContentWidget = @ptrCast(@alignCast(context));
        return self.height_cells;
    }

    fn build(context: *anyopaque, doc: *ui.Document) !*ui.Node {
        const self: *TestContentWidget = @ptrCast(@alignCast(context));
        const node = try doc.createElement(.div);
        node.setFocusable(true);
        try node.setStyle(.{
            .position = .absolute,
            .left = .{ .cells = 0 },
            .top = .{ .cells = 0 },
            .width = .{ .percent = 100 },
            .height = .{ .cells = 1 },
            .white_space = .pre,
            .reverse = true,
        });
        _ = try node.appendChild(try doc.createText("HOVER"));
        self.node = node;
        return node;
    }

    fn focusNode(context: *anyopaque) ?*ui.Node {
        const self: *TestContentWidget = @ptrCast(@alignCast(context));
        return self.node;
    }

    fn isFocused(context: *anyopaque) bool {
        return @as(*@This(), @ptrCast(@alignCast(context))).focused;
    }
};

test "View: content widget anchors to a model position" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(allocator, io, "abcdef", "test.txt", 20, 5);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    const view = try View.init(allocator, editor);
    defer view.deinit();

    var widget = TestContentWidget{
        .position = Position.init(1, 3),
        .width_cells = 7,
        .height_cells = 1,
    };
    try view.addContentWidget(widget.widget());

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    try std.testing.expectEqual(@as(usize, 1), view.terminal_view_host.viewRef().contentWidgets().entries.items.len);
    const entry = view.terminal_view_host.viewRef().contentWidgets().entries.items[0];
    // Column 3 starts at the second cell of the text area.
    try std.testing.expectEqual(editor.gutterWidth() + 2, entry.left);
    try std.testing.expectEqual(@as(usize, 1), entry.top);

    const row = try rowText(view, allocator, 1);
    defer allocator.free(row);
    try std.testing.expect(std.mem.indexOf(u8, row, "HOVER") != null);

    const target = try view.mouseTargetAt(entry.left + 1, entry.top);
    try std.testing.expectEqual(editorBrowser.MouseTargetType.content_widget, target.type);
}

test "View: content widget anchors on a wrapped line" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(allocator, io, "aaaa bbbb cccc dddd", "test.txt", 23, 6);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    const view = try View.init(allocator, editor);
    defer view.deinit();

    // Text width is 17; the word wrap puts `dddd` on the second view line.
    try std.testing.expectEqual(@as(usize, 1), view.visibleRowOf(Position.init(1, 18)).?);
    try std.testing.expectEqual(@as(usize, 0), view.visibleRowOf(Position.init(1, 1)).?);

    var widget = TestContentWidget{
        .position = Position.init(1, 18),
        .width_cells = 5,
        .height_cells = 1,
    };
    try view.addContentWidget(widget.widget());

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    try std.testing.expectEqual(@as(usize, 2), view.terminal_view_host.viewRef().contentWidgets().entries.items[0].top);
    // Column 18 is the third cell of the wrapped segment.
    try std.testing.expectEqual(editor.gutterWidth() + 2, view.terminal_view_host.viewRef().contentWidgets().entries.items[0].left);
}

test "View: content widget flips above and clamps to the text area" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(allocator, io, "a\nb\nc", "test.txt", 12, 4);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    const view = try View.init(allocator, editor);
    defer view.deinit();

    var below = TestContentWidget{
        .position = Position.init(2, 1),
        .preference = .below,
        .width_cells = 5,
        .height_cells = 2,
    };
    try view.addContentWidget(below.widget());

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    // Row 1 is the anchor; two rows below do not fit the three-row text area,
    // so the widget is clamped to its last two rows.
    try std.testing.expectEqual(@as(usize, 1), view.terminal_view_host.viewRef().contentWidgets().entries.items[0].top);

    below.preference = .above;
    try view.refresh();
    try view.renderAnsi(&out.writer);
    try std.testing.expectEqual(@as(usize, 0), view.terminal_view_host.viewRef().contentWidgets().entries.items[0].top);
}

test "View: content widgets try preferences in order and retain their container" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(allocator, io, "a\nb\nc", "test.txt", 20, 4);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    const view = try View.init(allocator, editor);
    defer view.deinit();

    var widget = TestContentWidget{
        .position = Position.init(3, 1),
        .preferences = &.{ .below, .above },
        .width_cells = 5,
        .height_cells = 2,
        .focused = true,
    };
    try view.addContentWidget(widget.widget());
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    const entries = view.terminal_view_host.viewRef().contentWidgets().entries.items;
    try std.testing.expectEqual(@as(usize, 1), entries.len);
    // Below would need rows 3-4 of a three-row text area; the second
    // preference above fits and wins without the pass-2 clamp.
    try std.testing.expectEqual(@as(usize, 0), entries[0].top);
    try std.testing.expect(entries[0].reused == false);
    const container = entries[0].container;
    try std.testing.expectEqual(widget.node.?, view.surface.document().activeElement());

    // The container survives a repaint; only its subtree/focus is refreshed.
    try view.refresh();
    try view.renderAnsi(&out.writer);
    const retained = view.terminal_view_host.viewRef().contentWidgets().entries.items[0];
    try std.testing.expectEqual(container, retained.container);
    try std.testing.expect(retained.reused);
    try std.testing.expectEqual(widget.node.?, view.surface.document().activeElement());
}

test "View: content widget geometry precedes all afterRender callbacks" {
    const allocator = std.testing.allocator;
    const editor = try editor_all.createFromText(allocator, std.testing.io, "a\nb\nc", "test.txt", 30, 5);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    const view = try View.init(allocator, editor);
    defer view.deinit();

    const First = struct {
        widget: TestContentWidget,
        second: *TestContentWidget,

        fn after(context: *anyopaque, _: ?ui.Rect) void {
            const widget: *TestContentWidget = @ptrCast(@alignCast(context));
            const self: *@This() = @fieldParentPtr("widget", widget);
            self.second.width_cells = 9;
        }

        fn id(_: *anyopaque) []const u8 {
            return "test.first";
        }
    };
    var second = TestContentWidget{ .position = Position.init(2, 1), .width_cells = 5 };
    var first = First{ .widget = .{ .position = Position.init(1, 1) }, .second = &second };
    var first_widget = first.widget.widget();
    first_widget.get_id = First.id;
    first_widget.after_render = First.after;
    try view.addContentWidget(first_widget);
    try view.addContentWidget(second.widget());
    try view.render(true, false);
    const widgets = view.terminal_view_host.viewRef().contentWidgets();
    try std.testing.expectEqual(5, widgets.entries.items[1].width);
    try std.testing.expectEqual(9, second.width_cells);
    // A scheduled pass with clean widgets does not query their anchors again.
    view.invalidate();
    try view.render(true, false);
    try std.testing.expectEqual(5, widgets.entries.items[1].width);
    try std.testing.expect(!widgets.base.shouldRender());
    const browser_view = view.terminal_view_host.viewRef();
    browser_view.layoutContentWidget(second.widget());
    try std.testing.expect(widgets.base.shouldRender());
    try std.testing.expect(!browser_view.overlayWidgets().base.shouldRender());
    try view.render(true, false);
    try std.testing.expectEqual(9, widgets.entries.items[1].width);
}

test "View: content widget rebuilds after its document is reset" {
    const allocator = std.testing.allocator;
    var surface = try ui.Window.init(allocator, .{ .cols = 20, .rows = 5 });
    defer surface.deinit();
    const doc = surface.document();
    doc.setRoot(try doc.createElement(.div));
    const editor = try editor_all.createFromText(allocator, std.testing.io, "abc", "test.txt", 20, 5);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    const view = try View.init(allocator, editor);
    defer view.deinit();

    var widget = TestContentWidget{ .position = Position.init(1, 1), .focused = true };
    var registration = widget.widget();
    registration.update = struct {
        fn update(_: *anyopaque, _: *ui.Document, _: *ui.Node) !bool {
            return error.UpdatedDiscardedNode;
        }
    }.update;
    try view.addContentWidget(registration);
    try view.refresh();
    try std.testing.expectEqual(widget.node.?, view.surface.document().activeElement());

    // Mounting replaces the standalone document. Do not invoke the
    // update callback with the old child after its document is gone.
    try view.mountInto(doc.root.?, 0, 0, 0);
    try view.refresh();
    const entry = view.terminal_view_host.viewRef().contentWidgets().entries.items[0];
    try std.testing.expect(!entry.reused);
    try std.testing.expectEqual(view.content_widgets_root, entry.container.parent);
    try std.testing.expectEqual(entry.child, doc.activeElement());
}

test "View: exact content widgets stay at the caret and only clamp their extent" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(allocator, io, "abcdef", "test.txt", 20, 5);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    const view = try View.init(allocator, editor);
    defer view.deinit();

    var widget = TestContentWidget{
        .position = Position.init(1, 3),
        .preference = .exact,
        .width_cells = 40,
        .height_cells = 1,
    };
    try view.addContentWidget(widget.widget());
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    const entry = view.terminal_view_host.viewRef().contentWidgets().entries.items[0];
    try std.testing.expectEqual(editor.gutterWidth() + 2, entry.left);
    try std.testing.expect(entry.left + entry.width <= editor.textAreaRight());
    try std.testing.expect(entry.width > 1);
}

test "View: overflowing content widgets render in the overflow host" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(allocator, io, "abcdef", "test.txt", 20, 5);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    const view = try View.init(allocator, editor);
    defer view.deinit();
    view.terminal_view_host.options.set(.allowOverflow, true);

    var widget = TestContentWidget{
        .position = Position.init(1, 2),
        .preference = .exact,
        .width_cells = 30,
        .height_cells = 1,
        .allow_overflow = true,
    };
    try view.addContentWidget(widget.widget());
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    const entry = view.terminal_view_host.viewRef().contentWidgets().entries.items[0];
    try std.testing.expectEqual(view.overflowing_content_widgets_root.?, entry.container.parent.?);
    // The overflowing box keeps the anchor and may extend past textRight.
    try std.testing.expectEqual(editor.gutterWidth() + 1, entry.left);
    try std.testing.expect(entry.left + entry.width > editor.textAreaRight());
}

test "View: bracket colorization paints nesting levels" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var catalog = try @import("../../services/language/common/languageCatalog.zig").WorkbenchLanguageCatalog.create(allocator, io);
    defer catalog.deinit();
    const editor = try editor_all.createFromTextWithLanguageCatalog(allocator, io, "{ [ ] }\nplain", "test.zig", 30, 6, catalog.interface());
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    @import("../../services/textMate/browser/textMateTokenizationFeature.zig").ensureTokenizer(io, "zig");
    try editor.setLanguage("zig");
    try editor.setCursorPosition(Position.init(2, 1));

    const view = try View.init(allocator, editor);
    defer view.deinit();
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    const grid = view.surface.grid();
    const gutter = editor.gutterWidth();
    const level0 = dark_bracket_highlight_colors[0];
    const level1 = dark_bracket_highlight_colors[1];
    const open_brace = ui.cell.unpackColor(grid.fg[grid.index(gutter, 0)]);
    try std.testing.expectEqual(level0[0], open_brace.r);
    try std.testing.expectEqual(level0[1], open_brace.g);
    try std.testing.expectEqual(level0[2], open_brace.b);
    const open_bracket = ui.cell.unpackColor(grid.fg[grid.index(gutter + 2, 0)]);
    try std.testing.expectEqual(level1[0], open_bracket.r);
    try std.testing.expectEqual(level1[1], open_bracket.g);
    try std.testing.expectEqual(level1[2], open_bracket.b);
    const close_bracket = ui.cell.unpackColor(grid.fg[grid.index(gutter + 4, 0)]);
    try std.testing.expectEqual(level1[0], close_bracket.r);
    const close_brace = ui.cell.unpackColor(grid.fg[grid.index(gutter + 6, 0)]);
    try std.testing.expectEqual(level0[0], close_brace.r);
}

test "View: unexpected closing bracket paints red" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(allocator, io, "}\nplain", "test.zig", 30, 6);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    try editor.setCursorPosition(Position.init(2, 1));

    const view = try View.init(allocator, editor);
    defer view.deinit();
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    const grid = view.surface.grid();
    const gutter = editor.gutterWidth();
    const closed = ui.cell.unpackColor(grid.fg[grid.index(gutter, 0)]);
    try std.testing.expectEqual(dark_unexpected_bracket_color[0], closed.r);
    try std.testing.expectEqual(dark_unexpected_bracket_color[1], closed.g);
    try std.testing.expectEqual(dark_unexpected_bracket_color[2], closed.b);
}

test "View: bracket match keeps the colorized foreground" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var catalog = try @import("../../services/language/common/languageCatalog.zig").WorkbenchLanguageCatalog.create(allocator, io);
    defer catalog.deinit();
    const editor = try editor_all.createFromTextWithLanguageCatalog(allocator, io, "{ x }", "test.zig", 30, 6, catalog.interface());
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    @import("../../services/textMate/browser/textMateTokenizationFeature.zig").ensureTokenizer(io, "zig");
    try editor.setLanguage("zig");
    try editor.setCursorPosition(Position.init(1, 1));

    const view = try View.init(allocator, editor);
    defer view.deinit();
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    const Controller = @import("../../../editor/contrib/bracketMatching/browser/bracketMatching.zig").BracketMatchingContribution;
    _ = view.setFocused(true);
    const contribution = editor.getContribution(Controller) orelse return error.MissingBracketController;
    const update = &contribution.update_brackets_soon;
    const deadline = update.deadline_ms.?;
    try view.renderAnsi(&out.writer);
    try std.testing.expectEqual(0, contribution.decorations.ids.len);
    try std.testing.expect(!update.poll(deadline - 1));
    try std.testing.expect(update.poll(deadline));
    try std.testing.expectEqual(2, contribution.decorations.ids.len);
    try view.renderAnsi(&out.writer);

    const grid = view.surface.grid();
    const gutter = editor.gutterWidth();
    // The bracket-match decoration adds a background, but the upstream
    // `.bracket-match` rule never overrides the colorization foreground.
    try std.testing.expect(grid.bg[grid.index(gutter, 0)] != 0);
    const bracket = ui.cell.unpackColor(grid.fg[grid.index(gutter, 0)]);
    try std.testing.expectEqual(dark_bracket_highlight_colors[0][0], bracket.r);
    try std.testing.expectEqual(dark_bracket_highlight_colors[0][1], bracket.g);
    try std.testing.expectEqual(dark_bracket_highlight_colors[0][2], bracket.b);
    _ = view.setFocused(false);
    try std.testing.expect(update.poll(update.deadline_ms.?));
    try std.testing.expectEqual(0, contribution.decorations.ids.len);
    _ = view.setFocused(true);
    try std.testing.expect(update.poll(update.deadline_ms.?));
    try std.testing.expectEqual(2, contribution.decorations.ids.len);
    try editor.updateOption(.matchBrackets, .never);
    try std.testing.expectEqual(0, contribution.decorations.ids.len);
    try std.testing.expect(update.poll(update.deadline_ms.?));
    try editor.setCursorPosition(Position.init(1, 2));
    try std.testing.expect(!update.isScheduled());
}

test "View: bracket colorization respects theme colors" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var catalog = try @import("../../services/language/common/languageCatalog.zig").WorkbenchLanguageCatalog.create(allocator, io);
    defer catalog.deinit();
    const editor = try editor_all.createFromTextWithLanguageCatalog(allocator, io, "{ x }\nplain", "test.zig", 30, 6, catalog.interface());
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    @import("../../services/textMate/browser/textMateTokenizationFeature.zig").ensureTokenizer(io, "zig");
    try editor.setLanguage("zig");
    try editor.setCursorPosition(Position.init(2, 1));

    const color_utils = @import("../../../platform/theme/common/colorUtils.zig");
    const color_theme = @import("../../services/themes/common/colorThemeData.zig");
    var registry = color_utils.ColorRegistry.init(allocator);
    defer registry.deinit();
    const theme = try color_theme.ColorThemeData.createUnloadedTheme(allocator, &registry, "test-dark", &.{
        .{ "editor.background", "#101010" },
        .{ "editorBracketHighlight.foreground1", "#010203" },
    });
    defer theme.deinit();
    const palette = theme_colors_mod.ThemeColors.init(theme);

    const view = try View.init(allocator, editor);
    defer view.deinit();
    view.setThemeColors(palette.interface());
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    const grid = view.surface.grid();
    const gutter = editor.gutterWidth();
    const open_brace = ui.cell.unpackColor(grid.fg[grid.index(gutter, 0)]);
    try std.testing.expectEqual(@as(u8, 1), open_brace.r);
    try std.testing.expectEqual(@as(u8, 2), open_brace.g);
    try std.testing.expectEqual(@as(u8, 3), open_brace.b);
}

test "View: disabling bracket colorization leaves token colors" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(allocator, io, "{ x }\nplain", "test.zig", 30, 6);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    try editor.setCursorPosition(Position.init(2, 1));
    editor.model.updateOptions(.{
        .tabSize = null,
        .indentSize = null,
        .insertSpaces = null,
        .trimAutoWhitespace = null,
        .bracketColorizationOptions = .{ .enabled = false, .independentColorPoolPerBracketType = false },
    });

    const view = try View.init(allocator, editor);
    defer view.deinit();
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    const grid = view.surface.grid();
    const gutter = editor.gutterWidth();
    const open_brace = ui.cell.unpackColor(grid.fg[grid.index(gutter, 0)]);
    try std.testing.expect(!(open_brace.r == 255 and open_brace.g == 215 and open_brace.b == 0));
}

test "View: strings are not bracket-colorized after eager tokenization" {
    @import("../../services/textMate/browser/textMateTokenizationFeature.zig").ensureTokenizer(std.testing.io, "zig");
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var catalog = try @import("../../services/language/common/languageCatalog.zig").WorkbenchLanguageCatalog.create(allocator, io);
    defer catalog.deinit();
    const editor = try editor_all.createFromTextWithLanguageCatalog(allocator, io, "\"{\"\n{\n}\nplain", "test.zig", 30, 6, catalog.interface());
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    @import("../../services/textMate/browser/textMateTokenizationFeature.zig").ensureTokenizer(io, "zig");
    try editor.setLanguage("zig");
    try editor.setCursorPosition(Position.init(4, 1));

    const view = try View.init(allocator, editor);
    defer view.deinit();
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    const grid = view.surface.grid();
    const gutter = editor.gutterWidth();
    const in_string = ui.cell.unpackColor(grid.fg[grid.index(gutter + 1, 0)]);
    try std.testing.expect(!(in_string.r == 255 and in_string.g == 215 and in_string.b == 0));
    const opening = ui.cell.unpackColor(grid.fg[grid.index(gutter, 1)]);
    try std.testing.expectEqual(@as(u8, 255), opening.r);
    try std.testing.expectEqual(@as(u8, 215), opening.g);
    try std.testing.expectEqual(@as(u8, 0), opening.b);
}

test "View: word highlight decorations paint text and strong colors" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(allocator, io, "word word", "test.txt", 20, 4);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    const view = try View.init(allocator, editor);
    defer view.deinit();
    try view.setWordHighlights(&[_]editorBrowser.Decoration{
        .{ .range = Range.init(1, 1, 1, 5), .kind = .word_highlight_text },
        .{ .range = Range.init(1, 6, 1, 10), .kind = .word_highlight_strong },
    });
    try view.refresh();

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    const grid = view.surface.grid();
    const gutter = editor.gutterWidth();
    const text = ui.cell.unpackColor(grid.bg[grid.index(gutter, 0)]);
    try std.testing.expectEqual(@as(u8, 71), text.r);
    try std.testing.expectEqual(@as(u8, 71), text.g);
    const strong = ui.cell.unpackColor(grid.bg[grid.index(gutter + 5, 0)]);
    try std.testing.expectEqual(@as(u8, 8), strong.r);
    try std.testing.expectEqual(@as(u8, 61), strong.g);
    try std.testing.expectEqual(@as(u8, 91), strong.b);
}

test "View: hover highlight paints the anchor range" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(allocator, io, "abcdef", "test.txt", 20, 4);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    const view = try View.init(allocator, editor);
    defer view.deinit();
    try view.setHoverDecorations(&[_]editorBrowser.Decoration{
        .{ .range = Range.init(1, 2, 1, 5), .kind = .hover_highlight },
    });
    try view.refresh();

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    const grid = view.surface.grid();
    // Columns 2..4 of the text are highlighted.
    const background = grid.bg[grid.index(editor.gutterWidth() + 1, 0)];
    try std.testing.expect(background != 0);
}

test "View: guides from folded hidden lines do not overwrite text" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(
        allocator,
        io,
        "pub const Description = struct {\n    label: []u8,\n    description: []u8,\n\n    pub fn deinit(self: Description, allocator: Allocator) void {\n        allocator.free(self.label);\n    }\n};\n",
        "test.zig",
        50,
        10,
    );
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    const view = try View.init(allocator, editor);
    defer view.deinit();

    try editor.setCursorPosition(Position.init(1, 1));
    try folding_contribution.get(editor).?.foldAtCursor();
    try view.refresh();

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    const row = try rowText(view, allocator, 0);
    defer allocator.free(row);
    try std.testing.expect(std.mem.indexOf(u8, row, "│") == null);
    try std.testing.expect(std.mem.indexOf(u8, row, "pub const Description") != null);
}

test "View: delayed indentation folding repaints expanded controls without a hidden range" {
    const allocator = std.testing.allocator;
    const editor = try editor_all.createFromText(allocator, std.testing.io, "class A {\n  void foo() {\n    work();\n  }\n}", "test.zig", 40, 8);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    const view = try View.init(allocator, editor);
    defer view.deinit();
    const Settings = struct {
        controls: std.json.Value = .{ .string = "always" },
        strategy: std.json.Value = .{ .string = "indentation" },

        fn get(context: *anyopaque, key: []const u8, _: ?[]const u8, _: ?[]const u8) ?*const std.json.Value {
            const self: *@This() = @ptrCast(@alignCast(context));
            if (std.mem.eql(u8, key, "editor.showFoldingControls")) return &self.controls;
            if (std.mem.eql(u8, key, "editor.foldingStrategy")) return &self.strategy;
            return null;
        }
    };
    var settings = Settings{};
    _ = try view.applyEditorSettings(.{ .context = &settings, .get_value = Settings.get }, null, null);
    try view.paint();
    try std.testing.expect(!view.needsRender());
    const count = editor.viewLineCount();
    editor.refreshFoldingIfDirty();
    try std.testing.expectEqual(count, editor.viewLineCount());
    try std.testing.expect(view.needsRender());
    try view.paint();
    const grid = view.surface.grid();
    for (0..2) |row| {
        try std.testing.expectEqual(@as(u32, '▾'), grid.cluster[grid.index(editor.gutterWidth() - 1, row)]);
    }
}

test "View: gutter fold control collapses and expands a region" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(
        allocator,
        io,
        "class A {\n  void f() {\n    x();\n  }\n}",
        "test.zig",
        40,
        8,
    );
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    const view = try View.init(allocator, editor);
    defer view.deinit();
    // Folding is computed by the debounced pass in the running workbench;
    // the test wants the markers on its first frame.
    editor.refreshFoldingIfDirty();

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    const gutter = editor.gutterWidth();
    const grid = view.surface.grid();
    // `mouseover` is the upstream default: an expanded control is hidden until
    // the pointer is over the gutter.
    try std.testing.expectEqual(@as(u32, 0), grid.cluster[grid.index(gutter - 1, 0)]);

    // The upstream rule is `.margin-view-overlays:hover`, so hovering the
    // line-number cell reveals the fold control too.
    var hover = testMouse(.move, 0, 0);
    _ = try view.dispatchMouse(&hover);
    try view.refresh();
    try view.renderAnsi(&out.writer);
    try std.testing.expectEqual(@as(u32, '▾'), grid.cluster[grid.index(gutter - 1, 0)]);
    const target = try view.mouseTargetAt(gutter - 1, 0);
    try std.testing.expectEqual(editorBrowser.MouseTargetType.gutter_line_decorations, target.type);

    var down = testMouse(.down, gutter - 1, 0);
    try std.testing.expect(try view.dispatchMouse(&down));
    try std.testing.expectEqual(@as(usize, 2), editor.viewLineCount());
    try std.testing.expectEqual(@as(usize, 5), editor.modelLineNumber(2));

    // A collapsed control stays visible without hover.
    var leave = testMouse(.move, gutter + 2, 1);
    _ = try view.dispatchMouse(&leave);
    try view.refresh();
    try view.renderAnsi(&out.writer);
    try std.testing.expectEqual(@as(u32, '▸'), grid.cluster[grid.index(gutter - 1, 0)]);
    const row1 = try rowText(view, allocator, 1);
    defer allocator.free(row1);
    try std.testing.expect(std.mem.indexOf(u8, row1, "5") != null);
    // The reused rendered line must follow the new view-line mapping: row 2
    // is now model line 5, not the hidden `void f()` line.
    try std.testing.expect(std.mem.indexOf(u8, row1, "void f") == null);
    try std.testing.expect(std.mem.indexOf(u8, row1, "}") != null);
    // The collapsed line paints its folded-background tint.
    const folded_bg = grid.bg[grid.index(gutter, 0)];
    const unfolded_bg = grid.bg[grid.index(gutter, 1)];
    try std.testing.expect(folded_bg != unfolded_bg);

    var up = testMouse(.up, gutter - 1, 0);
    _ = try view.dispatchMouse(&up);
    var down_again = testMouse(.down, gutter - 1, 0);
    try std.testing.expect(try view.dispatchMouse(&down_again));
    try std.testing.expectEqual(@as(usize, 5), editor.viewLineCount());
    try view.renderAnsi(&out.writer);
    const unfolded_row1 = try rowText(view, allocator, 1);
    defer allocator.free(unfolded_row1);
    try std.testing.expect(std.mem.indexOf(u8, unfolded_row1, "void f") != null);
}

test "View: folding keeps a scrolled viewport at the same model line" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(
        allocator,
        io,
        "pub const A = struct {\n    x: u8,\n};\npub const B = struct {\n    y: u8,\n};\npub const C = struct {\n    z: u8,\n};\n",
        "test.zig",
        40,
        6,
    );
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    const view = try View.init(allocator, editor);
    defer view.deinit();

    // Cursor stays on line 1 while the viewport is scrolled to line 4.
    _ = editor.setTopViewLine(4);
    try view.refresh();
    try std.testing.expectEqual(@as(usize, 4), editor.topViewLine());

    var down = testMouse(.down, editor.gutterWidth() - 1, 0);
    try std.testing.expect(try view.dispatchMouse(&down));
    try std.testing.expectEqual(@as(usize, 4), editor.topViewLine());
    try std.testing.expectEqual(@as(usize, 4), editor.modelLineNumber(editor.topViewLine()));
}

test "View: model-anchored view zones render retained content and recompute on hiding" {
    const allocator = std.testing.allocator;
    const editor = try editor_all.createFromText(allocator, std.testing.io, "first\nsecond\nthird\nfourth", "test.txt", 40, 5);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    const view = try View.init(allocator, editor);
    defer view.deinit();
    const Accessor = editorBrowser.IViewZoneChangeAccessor;
    const State = struct {
        id: []const u8 = "",
        computed_height: usize = 0,
        top: f64 = 0,
        builds: usize = 0,
        fn build(context: ?*anyopaque, doc: *ui.Document, _: editorBrowser.IViewZone.RenderInfo) anyerror!*ui.Node {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            self.builds += 1;
            const node = try doc.createElement(.div);
            const text = try doc.createText("zone text");
            _ = try node.appendChild(text);
            return node;
        }
        fn height(context: ?*anyopaque, value: usize) void {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            self.computed_height = value;
        }
        fn setTop(context: ?*anyopaque, value: f64) void {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            self.top = value;
        }
        fn add(self: *@This(), accessor: Accessor) anyerror!void {
            self.id = try accessor.addZone(.{
                .after_line_number = 1,
                .height_in_lines = 3,
                .context = self,
                .build = build,
                .on_computed_height = height,
                .on_dom_node_top = setTop,
                .suppress_mouse_down = true,
            });
        }
        fn remove(self: *@This(), accessor: Accessor) anyerror!void {
            try accessor.removeZone(self.id);
        }
    };
    var state = State{};
    const zones = view.viewZones();
    _ = try zones.changeViewZones(&state, State.add);
    try std.testing.expectEqual(@as(usize, 3), state.computed_height);
    try view.paint();
    try std.testing.expectEqual(@as(f64, 1), state.top);
    const text = try view.surface.grid().rowText(allocator, 1);
    defer allocator.free(text);
    try std.testing.expect(std.mem.indexOf(u8, text, "zone text") != null);
    try std.testing.expectEqual(@as(usize, 1), state.builds);
    const initial_node = view.zone_content_root.?.firstChild();
    try std.testing.expect(initial_node != null);
    try std.testing.expect(!zones.base.shouldRender());
    try view.refresh();
    try std.testing.expectEqual(initial_node, view.zone_content_root.?.firstChild());
    try std.testing.expectEqual(@as(usize, 1), state.builds);
    try std.testing.expect(editor.scrollViewLines(1));
    try view.paint();
    try std.testing.expectEqual(@as(f64, 0), state.top);
    try std.testing.expectEqual(initial_node, view.zone_content_root.?.firstChild());
    try std.testing.expectEqual(@as(usize, 1), state.builds);
    const target = try view.mouseTargetAt(editor.gutterWidth(), 0);
    try std.testing.expectEqual(editorBrowser.MouseTargetType.content_view_zone, target.type);
    try std.testing.expectEqualStrings(state.id, target.detail.?.view_zone.view_zone_id);

    try editor.setHiddenAreas(&.{Range.init(2, 1, 2, 2)});
    try std.testing.expectEqual(@as(usize, 0), state.computed_height);
    try view.paint();
    try std.testing.expect(view.zone_content_root.?.firstChild() == null);
    try editor.setHiddenAreas(&.{});
    try std.testing.expectEqual(@as(usize, 3), state.computed_height);
    try view.paint();
    try std.testing.expect(view.zone_content_root.?.firstChild() != null);
    _ = try zones.changeViewZones(&state, State.remove);
    try view.paint();
    try std.testing.expect(view.zone_content_root.?.firstChild() == null);
    try std.testing.expectEqual(@as(usize, 4), editor.model.getLineCount());
}

test "View: mouse target distinguishes text, empty area, gutter and status" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(allocator, io, "abc", "test.txt", 23, 5);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    const view = try View.init(allocator, editor);
    defer view.deinit();

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    const on_text = try view.mouseTargetAt(editor.gutterWidth() + 1, 0);
    try std.testing.expectEqual(editorBrowser.MouseTargetType.content_text, on_text.type);
    try std.testing.expectEqual(@as(usize, 2), on_text.position.?.column);

    const empty = try view.mouseTargetAt(15, 0);
    try std.testing.expectEqual(editorBrowser.MouseTargetType.content_empty, empty.type);
    const empty_detail = empty.detail.?.content_empty;
    try std.testing.expect(!empty_detail.is_after_lines);

    const after_lines = try view.mouseTargetAt(editor.gutterWidth(), 3);
    try std.testing.expectEqual(editorBrowser.MouseTargetType.content_empty, after_lines.type);
    try std.testing.expect(after_lines.detail.?.content_empty.is_after_lines);
    try std.testing.expectEqual(Position.init(1, 4), after_lines.position.?);
    try std.testing.expectEqual(Position.init(1, 4), after_lines.view_position.?);
    var below = testMouse(.down, editor.gutterWidth(), 3);
    try std.testing.expect(try view.dispatchMouse(&below));
    try std.testing.expectEqual(Position.init(1, 4), editor.modelCursorPosition());

    const gutter = try view.mouseTargetAt(0, 0);
    try std.testing.expectEqual(editorBrowser.MouseTargetType.gutter_line_numbers, gutter.type);

    const status = try view.mouseTargetAt(3, 4);
    try std.testing.expectEqual(editorBrowser.MouseTargetType.status, status.type);
}

test "View: the gutter keeps a blank cell before the text" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(allocator, io, "a\nb", "test.txt", 20, 4);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    const view = try View.init(allocator, editor);
    defer view.deinit();

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    const gutter = editor.gutterWidth();
    const grid = view.surface.grid();
    // Number column: right-aligned in `gutter - 1`; the last gutter cell is the
    // decorations/gap column; text starts at `gutter`.
    try std.testing.expectEqual(@as(u32, '1'), grid.cluster[grid.index(gutter - 2, 0)]);
    try std.testing.expectEqual(@as(u32, 0), grid.cluster[grid.index(gutter - 1, 0)]);
    try std.testing.expectEqual(@as(u32, 'a'), grid.cluster[grid.index(gutter, 0)]);
}

test "View: scrolling reuses the visible line DOM nodes" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(allocator);
    for (0..50) |line| {
        var buffer: [32]u8 = undefined;
        const formatted = try std.fmt.bufPrint(&buffer, "line {d}\n", .{line + 1});
        try text.appendSlice(allocator, formatted);
    }
    const editor = try editor_all.createFromText(allocator, io, text.items, "test.txt", 30, 10);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    const view = try View.init(allocator, editor);
    defer view.deinit();

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    const view_lines = view.terminal_view_host.viewRef().getViewLines();
    const first_window_start = view_lines.windowStart();
    const retained_number = first_window_start + 2;
    const retained = view_lines.lineAt(retained_number);
    const node_before = retained.dom_node orelse return error.TestUnexpectedResult;
    const text_before = node_before.firstChild() orelse return error.TestUnexpectedResult;
    const box_before = view.surface.box_tree.find(node_before) orelse return error.TestUnexpectedResult;
    const box_y_before = box_before.rect.floatY();
    // Equal token styles share one interned PaintStyle object (the CSS-class
    // analogue) rather than carrying a full Style per run.
    const neighbor = view_lines.lineAt(retained_number + 1).dom_node orelse return error.TestUnexpectedResult;
    const neighbor_run = neighbor.firstChild() orelse return error.TestUnexpectedResult;
    try std.testing.expect(text_before.paintStyle().? == neighbor_run.paintStyle().?);

    try std.testing.expect(editor.scrollViewLines(1));
    try view.refresh();
    try view.paint();

    try std.testing.expectEqual(first_window_start + 1, view_lines.windowStart());
    try std.testing.expectEqual(node_before, view_lines.lineAt(retained_number).dom_node.?);
    try std.testing.expectEqual(text_before, node_before.firstChild().?);
    // The retained line's box is moved, not rebuilt or re-laid-out.
    try std.testing.expectEqual(box_before, view.surface.box_tree.find(node_before).?);
    try std.testing.expectEqual(box_y_before - 1, box_before.rect.floatY());

    const perf = view.perfCounters();
    try std.testing.expectEqual(@as(usize, 1), perf.full_box_solves);
    try std.testing.expectEqual(@as(usize, 1), perf.line_added);
    try std.testing.expectEqual(@as(usize, 0), perf.line_rebuilt);
    try std.testing.expectEqual(
        view_lines.windowEnd() - view_lines.windowStart(),
        perf.line_translated,
    );

    // The UI scroll view's content node holds exactly the windowed line nodes:
    // the leaving line was unlinked and the entering line got a node, so the
    // DOM count stays at the viewport size instead of growing with the document.
    const content_root = view.line_scroll.contentNode();
    var child_count: usize = 0;
    var child = content_root.firstChild();
    while (child) |current| : (child = current.next) child_count += 1;
    try std.testing.expectEqual(view_lines.windowEnd() - view_lines.windowStart() + 1, child_count);
    try std.testing.expect(view_lines.lineAt(view_lines.windowEnd()).dom_node != null);
}

fn testMouse(kind: ui.MouseKind, x: usize, y: usize) ui.MouseEvent {
    return .{ .kind = kind, .x = x, .y = y, .button = .left };
}

test "View: a ruler after a multi-byte glyph checks the rendered cell, not the byte" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(allocator, io, "é", "test.txt", 20, 3);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    const view = try View.init(allocator, editor);
    defer view.deinit();
    // Column 2 is cell 1: the space after the two-byte `é`. The old byte check
    // inspected `content[1]` (a continuation byte) and suppressed the ruler.
    view.terminal_view_host.options.set(.rulers, &.{.{ .column = 2, .color = null }});
    try view.refresh();
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    const grid = view.surface.grid();
    const gutter = editor.gutterWidth();
    const cell = grid.index(gutter + 1, 0);
    try std.testing.expectEqual(@as(u32, '│'), grid.cluster[cell]);
    try std.testing.expectEqual(ui.cell.packColor(.{ .r = 90, .g = 90, .b = 90 }), grid.fg[cell]);
}

test "View: a left click places the caret and ignores gutter and status" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(allocator, io, "abc\ndef", "test.txt", 40, 6);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    const view = try View.init(allocator, editor);
    defer view.deinit();

    const gutter = editor.gutterWidth();
    var down = testMouse(.down, gutter + 1, 1);
    try std.testing.expect(try view.dispatchMouse(&down));
    try std.testing.expectEqual(@as(usize, 2), editor.modelCursorPosition().lineNumber);
    try std.testing.expectEqual(@as(usize, 2), editor.modelCursorPosition().column);

    // The status row and the gutter are not text.
    try editor.setCursorPosition(Position.init(1, 2));
    var gutter_click = testMouse(.down, gutter -| 1, 0);
    try std.testing.expect(!try view.dispatchMouse(&gutter_click));
    try std.testing.expectEqual(@as(usize, 1), editor.modelCursorPosition().lineNumber);
    try std.testing.expectEqual(@as(usize, 2), editor.modelCursorPosition().column);

    var status_click = testMouse(.down, gutter, 5);
    try std.testing.expect(!try view.dispatchMouse(&status_click));
    try std.testing.expectEqual(@as(usize, 1), editor.modelCursorPosition().lineNumber);

    // Past the end of the line clamps to its last column.
    var past_end = testMouse(.down, gutter + 20, 0);
    try std.testing.expect(try view.dispatchMouse(&past_end));
    try std.testing.expectEqual(@as(usize, 4), editor.modelCursorPosition().column);
}

test "View: clicks account for tabs, wide characters and wrapped lines" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(allocator, io, "ab\tcd\na何b", "test.txt", 40, 6);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    const view = try View.init(allocator, editor);
    defer view.deinit();
    const gutter = editor.gutterWidth();

    // ab -> cells 0-1, tab -> 2-3, c -> 4, d -> 5.
    var tab_click = testMouse(.down, gutter + 4, 0);
    try std.testing.expect(try view.dispatchMouse(&tab_click));
    try std.testing.expectEqual(@as(usize, 4), editor.modelCursorPosition().column);

    // a -> cell 0, 何 -> cells 1-2, b -> cell 3.
    var wide_click = testMouse(.down, gutter + 3, 1);
    try std.testing.expect(try view.dispatchMouse(&wide_click));
    try std.testing.expectEqual(@as(usize, 5), editor.modelCursorPosition().column);
}

test "View: a click on a wrapped continuation maps to its model line" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(allocator, io, "abcdefghij", "test.txt", 8, 4);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    const view = try View.init(allocator, editor);
    defer view.deinit();
    try std.testing.expect(editor.viewLineCount() > 1);

    const expected = try editor.positionAtViewPoint(2, 0);
    var click = testMouse(.down, editor.gutterWidth(), 1);
    try std.testing.expect(try view.dispatchMouse(&click));
    try std.testing.expectEqual(expected.lineNumber, editor.modelCursorPosition().lineNumber);
    try std.testing.expectEqual(expected.column, editor.modelCursorPosition().column);
}

test "View: click on a visible wrapped row does not reveal the next row" {
    const allocator = std.testing.allocator;
    const editor = try editor_all.createFromText(allocator, std.testing.io, "aaaa bbbbb ccccc ddddd eeeee fffff ggggg hhhhh iiiii jjjjj kkkkk lllll mmmmm nnnnn ooooo ppppp", "test.txt", 22, 5);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    editor.setWordWrapOptions(.on, 80, .None, false);
    const view = try View.init(allocator, editor);
    defer view.deinit();
    try view.refresh();
    const row = editor.textHeight() - 1;
    const line = editor.viewLineAtViewportRow(row).?;
    try std.testing.expect(line < editor.viewLineCount());
    const scroll_top = editor.scrollTop();
    var click = testMouse(.down, editor.textAreaRight() - 1, row);
    try std.testing.expect(try view.dispatchMouse(&click));
    try std.testing.expectEqual(line, editor.viewCursorPosition().lineNumber);
    try std.testing.expectEqual(scroll_top, editor.scrollTop());
}

test "View: click on the visible horizontal edge does not scroll" {
    const allocator = std.testing.allocator;
    const editor = try editor_all.createFromText(allocator, std.testing.io, "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789", "test.txt", 24, 5);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    editor.setWordWrapOptions(.off, 80, .None, false);
    const view = try View.init(allocator, editor);
    defer view.deinit();
    try view.refresh();
    try std.testing.expect(editor.setScrollLeft(10));
    try view.refresh();
    var click = testMouse(.down, editor.gutterWidth(), 0);
    try std.testing.expect(try view.dispatchMouse(&click));
    try std.testing.expectEqual(@as(usize, 10), editor.scrollLeft());
}

test "View: click counts dispatch word line and document selections through ViewController" {
    const allocator = std.testing.allocator;
    const editor = try editor_all.createFromText(allocator, std.testing.io, "alpha beta\nsecond row\nthird row", "test.txt", 40, 6);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    const view = try View.init(allocator, editor);
    defer view.deinit();
    try view.refresh();
    const x = editor.gutterWidth() + 2;
    for (1..5) |count| {
        var down = testMouse(.down, x, 0);
        try std.testing.expect(try view.dispatchMouse(&down));
        var up = testMouse(.up, x, 0);
        _ = try view.dispatchMouse(&up);
        const selection = editor.modelSelection();
        switch (count) {
            1 => try std.testing.expect(selection.isEmpty()),
            2 => try std.testing.expectEqual(Selection.init(1, 1, 1, 6), selection),
            3 => try std.testing.expectEqual(Selection.init(1, 1, 2, 1), selection),
            4 => try std.testing.expectEqual(Selection.init(1, 1, 3, 10), selection),
            else => unreachable,
        }
    }
}

test "View: clicking line numbers and alt-clicking content use navigation commands" {
    const allocator = std.testing.allocator;
    const editor = try editor_all.createFromText(allocator, std.testing.io, "alpha beta\nsecond row\nthird row", "test.txt", 40, 6);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    const view = try View.init(allocator, editor);
    defer view.deinit();
    try view.refresh();
    var down = testMouse(.down, 2, 1);
    try std.testing.expect(try view.dispatchMouse(&down));
    try std.testing.expectEqual(Selection.init(2, 1, 3, 1), editor.modelSelection());
    var up = testMouse(.up, 2, 1);
    _ = try view.dispatchMouse(&up);
    down = testMouse(.down, editor.gutterWidth() + 1, 0);
    _ = try view.dispatchMouse(&down);
    up = testMouse(.up, editor.gutterWidth() + 1, 0);
    _ = try view.dispatchMouse(&up);
    down = testMouse(.down, editor.gutterWidth() + 1, 2);
    down.mods.alt = true;
    _ = try view.dispatchMouse(&down);
    try std.testing.expectEqual(@as(usize, 2), editor.cursorCount());
}

test "View: deferred horizontal reveal waits for rendering and cancels on external scroll" {
    const allocator = std.testing.allocator;
    const editor = try editor_all.createFromText(allocator, std.testing.io, "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789\n2\n3\n4\n5\nabcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789", "test.txt", 24, 5);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    editor.setWordWrapOptions(.off, 80, .None, false);
    const view = try View.init(allocator, editor);
    defer view.deinit();
    try view.refresh();
    const event = @import("../../../editor/common/viewEvents.zig").ViewEvent{ .ViewRevealRangeRequest = .{
        .source = "api",
        .minimalReveal = true,
        .range = Range.init(6, 50, 6, 50),
        .selections = null,
        .verticalType = .Simple,
        .revealHorizontal = true,
        .scrollType = .Smooth,
    } };
    editor.emitViewEvent(event);
    try std.testing.expectEqual(@as(usize, 0), editor.scrollLeft());
    try view.refresh();
    try std.testing.expect(editor.scrollLeft() > 0);
    // The deferred reveal scrolls after the lines rendered, like upstream's
    // render-stage event scheduling another animation frame.
    try std.testing.expect(view.needsRender());
    var second = event;
    second.ViewRevealRangeRequest.range = Range.init(1, 1, 1, 1);
    editor.emitViewEvent(second);
    try std.testing.expect(editor.setScrollLeft(5));
    try view.refresh();
    try std.testing.expectEqual(@as(usize, 5), editor.scrollLeft());
}

test "View: shift-click extends and a drag selects without clicking" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(allocator, io, "hello world", "test.txt", 40, 5);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    const view = try View.init(allocator, editor);
    defer view.deinit();
    const gutter = editor.gutterWidth();

    var first = testMouse(.down, gutter, 0);
    _ = try view.dispatchMouse(&first);
    var extend = testMouse(.down, gutter + 3, 0);
    extend.mods.shift = true;
    try std.testing.expect(try view.dispatchMouse(&extend));
    const extended = editor.modelSelection();
    try std.testing.expectEqual(@as(usize, 1), extended.selectionStartColumn);
    try std.testing.expectEqual(@as(usize, 4), extended.positionColumn);

    const ClickLog = struct {
        count: usize = 0,

        fn onClick(context: ?*anyopaque, _: *ui.MouseEvent) void {
            const self: *@This() = @ptrCast(@alignCast(context orelse return));
            self.count += 1;
        }
    };
    var clicks = ClickLog{};
    try view.surface.document().root.?.addEventListener(.{
        .context = &clicks,
        .click = ClickLog.onClick,
    });

    var down = testMouse(.down, gutter, 0);
    _ = try view.dispatchMouse(&down);
    var move = testMouse(.move, gutter + 4, 0);
    try std.testing.expect(try view.dispatchMouse(&move));
    const selected = editor.modelSelection();
    try std.testing.expectEqual(@as(usize, 1), selected.startColumn);
    try std.testing.expectEqual(@as(usize, 5), selected.endColumn);
    var up = testMouse(.up, gutter + 4, 0);
    try std.testing.expect(!try view.dispatchMouse(&up));
    try std.testing.expectEqual(@as(usize, 0), clicks.count);

    // A plain press and release still clicks.
    var plain_down = testMouse(.down, gutter, 0);
    _ = try view.dispatchMouse(&plain_down);
    var plain_up = testMouse(.up, gutter, 0);
    _ = try view.dispatchMouse(&plain_up);
    try std.testing.expectEqual(@as(usize, 1), clicks.count);
}

test "View: the wheel scrolls without moving the caret and clamps" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(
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
    const view = try View.init(allocator, editor);
    defer view.deinit();
    editor.viewLayout().configure(false, 0, 0, 0);
    try std.testing.expectEqual(@as(usize, 1), editor.topViewLine());

    var down = ui.MouseEvent{ .kind = .wheel, .x = 1, .y = 0, .delta_y = 3 };
    try std.testing.expect(!try view.dispatchMouse(&down));
    try std.testing.expectEqual(@as(usize, 4), editor.topViewLine());
    try std.testing.expectEqual(@as(usize, 1), editor.modelCursorPosition().lineNumber);

    try view.refresh();
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);
    const row = try rowText(view, allocator, 0);
    defer allocator.free(row);
    try std.testing.expect(std.mem.indexOf(u8, row, "line3") != null);
    // The caret is off-screen, so the hardware cursor has no cell.
    try std.testing.expectEqual(@as(?Cell, null), view.cursorCell());

    // The status row does not scroll.
    var status = ui.MouseEvent{ .kind = .wheel, .x = 1, .y = 4, .delta_y = 3 };
    try std.testing.expect(!try view.dispatchMouse(&status));
    try std.testing.expectEqual(@as(usize, 4), editor.topViewLine());

    var up = ui.MouseEvent{ .kind = .wheel, .x = 1, .y = 0, .delta_y = -3 };
    _ = try view.dispatchMouse(&up);
    try std.testing.expectEqual(@as(usize, 1), editor.topViewLine());

    var end = ui.MouseEvent{ .kind = .wheel, .x = 1, .y = 0, .delta_y = 100 };
    _ = try view.dispatchMouse(&end);
    const max_top = editor.viewLineCount() - editor.textHeight() + 1;
    try std.testing.expectEqual(max_top, editor.topViewLine());

    // The next cursor move reveals the caret again.
    try editor.moveDown(false);
    try std.testing.expect(editor.topViewLine() <= editor.modelCursorPosition().lineNumber);
}

test "View: cursor presentation follows visibility and editor cursor style" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(allocator, io, "hello", "test.txt", 20, 3);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    const view = try View.init(allocator, editor);
    defer view.deinit();
    _ = view.setFocused(true);
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    const root = view.root_node.?;
    try std.testing.expectEqual(root, view.surface.document().focusedElement().?);
    try std.testing.expectEqualStrings("textbox", root.getAttribute("role").?);
    try std.testing.expect(view.isFocused());

    const presentation = view.cursorPresentation().?;
    try std.testing.expectEqual(ui.screen.CursorShape.bar, presentation.shape);
    try std.testing.expect(presentation.blinking);

    _ = view.setFocused(false);
    try view.refresh();
    try view.renderAnsi(&out.writer);
    try std.testing.expect(view.cursorPresentation() == null);
}

fn applyBracketUpdate(view: *View, expected_count: usize) !void {
    const Controller = @import("../../../editor/contrib/bracketMatching/browser/bracketMatching.zig").BracketMatchingContribution;
    const contribution = view.editor.getContribution(Controller) orelse return error.MissingBracketController;
    const update = &contribution.update_brackets_soon;
    try std.testing.expect(update.poll(update.deadline_ms orelse return error.ExpectedBracketUpdate));
    try std.testing.expectEqual(expected_count, contribution.decorations.ids.len);
}

test "View: matching brackets are highlighted while the cursor is on one" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(allocator, io, "(a)\n(\n)\nx", "test.zig", 20, 6);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    const view = try View.init(allocator, editor);
    defer view.deinit();
    _ = view.setFocused(true);

    try editor.setCursorPosition(Position.init(1, 2));
    try applyBracketUpdate(view, 2);
    try view.refresh();
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    const gutter = editor.gutterWidth();
    const bracket_bg = ui.cell.packColor(color(bracket_match_background));
    var grid = view.surface.grid();
    try std.testing.expectEqual(bracket_bg, grid.bg[grid.index(gutter, 0)]);
    try std.testing.expectEqual(bracket_bg, grid.bg[grid.index(gutter + 2, 0)]);

    // Cursor off any bracket clears the highlights.
    try editor.setCursorPosition(Position.init(4, 1));
    try applyBracketUpdate(view, 0);
    try view.refresh();
    try view.renderAnsi(&out.writer);
    grid = view.surface.grid();
    try std.testing.expect(grid.bg[grid.index(gutter, 0)] != bracket_bg);
    try std.testing.expect(grid.bg[grid.index(gutter + 2, 0)] != bracket_bg);

    // A pair spanning lines highlights both brackets.
    try editor.setCursorPosition(Position.init(2, 2));
    try applyBracketUpdate(view, 2);
    try view.refresh();
    try view.renderAnsi(&out.writer);
    grid = view.surface.grid();
    try std.testing.expectEqual(bracket_bg, grid.bg[grid.index(gutter, 1)]);
    try std.testing.expectEqual(bracket_bg, grid.bg[grid.index(gutter, 2)]);
}

test "View: a focused widget hides bracket highlights" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(allocator, io, "(a)", "test.zig", 20, 4);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    const view = try View.init(allocator, editor);
    defer view.deinit();
    _ = view.setFocused(true);
    try editor.setCursorPosition(Position.init(1, 2));

    try applyBracketUpdate(view, 2);
    try view.refresh();
    var overlay = TestOverlay{ .focused = true };
    try view.addOverlayWidget(overlay.overlay());
    try view.refresh();
    _ = overlay.node.?.focus();
    try std.testing.expect(!editor.hasViewFocus());
    try applyBracketUpdate(view, 0);
    try view.refresh();

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);
    const gutter = editor.gutterWidth();
    const bracket_bg = ui.cell.packColor(color(bracket_match_background));
    const grid = view.surface.grid();
    try std.testing.expect(grid.bg[grid.index(gutter, 0)] != bracket_bg);
}

test "View: typing an auto-closed bracket highlights the pair" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var catalog = try @import("../../services/language/common/languageCatalog.zig").WorkbenchLanguageCatalog.create(allocator, io);
    defer catalog.deinit();
    const editor = try editor_all.createFromTextWithLanguageCatalog(allocator, io, "", "test.zig", 20, 4, catalog.interface());
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    @import("../../services/textMate/browser/textMateTokenizationFeature.zig").ensureTokenizer(io, "zig");
    try editor.setLanguage("zig");

    const view = try View.init(allocator, editor);
    defer view.deinit();
    _ = view.setFocused(true);

    try editor.typeCharacter("(");
    try applyBracketUpdate(view, 2);
    try view.refresh();
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    const gutter = editor.gutterWidth();
    const bracket_bg = ui.cell.packColor(color(bracket_match_background));
    const grid = view.surface.grid();
    try std.testing.expectEqual(bracket_bg, grid.bg[grid.index(gutter, 0)]);
    try std.testing.expectEqual(bracket_bg, grid.bg[grid.index(gutter + 1, 0)]);
}

test "View: bracket highlights stay on their wrapped segment" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(allocator, io, "(abcdefghij)", "test.zig", 13, 4);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    try std.testing.expect(editor.viewLineCount() > 1);

    const view = try View.init(allocator, editor);
    defer view.deinit();
    _ = view.setFocused(true);
    try editor.setCursorPosition(Position.init(1, 2));
    try applyBracketUpdate(view, 2);
    try view.refresh();
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    const gutter = editor.gutterWidth();
    const bracket_bg = ui.cell.packColor(color(bracket_match_background));
    const grid = view.surface.grid();
    // The opening bracket is on the first segment.
    try std.testing.expectEqual(bracket_bg, grid.bg[grid.index(gutter, 0)]);
    // The last continuation is "j)"; its closing bracket is one cell in.
    try std.testing.expectEqual(bracket_bg, grid.bg[grid.index(gutter + 1, 2)]);
    // Previous continuations must not get a mis-mapped cell at their start.
    try std.testing.expect(grid.bg[grid.index(gutter, 1)] != bracket_bg);
    try std.testing.expect(grid.bg[grid.index(gutter, 2)] != bracket_bg);
}

test "View: find decorations stay on their wrapped segment" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(allocator, io, "abcdefghij", "test.txt", 14, 4);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    try std.testing.expect(editor.viewLineCount() > 1);

    const view = try View.init(allocator, editor);
    defer view.deinit();
    try view.setDecorations(&[_]editorBrowser.Decoration{
        .{ .range = Range.init(1, 7, 1, 11), .kind = .find_match },
    });
    try view.refresh();
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    const gutter = editor.gutterWidth();
    const match_bg = ui.cell.packColor(color(find_match_background));
    const grid = view.surface.grid();
    // "ghij" is the whole second segment: cells 0..3.
    var cell: usize = 0;
    while (cell < 4) : (cell += 1) {
        try std.testing.expectEqual(match_bg, grid.bg[grid.index(gutter + cell, 1)]);
    }
    try std.testing.expect(grid.bg[grid.index(gutter + 4, 1)] != match_bg);
    cell = 0;
    while (cell < 5) : (cell += 1) {
        try std.testing.expect(grid.bg[grid.index(gutter + cell, 0)] != match_bg);
    }
}

test "View: bracket highlights include the synthetic wrap indentation" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(allocator, io, "    (abcdefghij)", "test.zig", 14, 8);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    try std.testing.expect(editor.viewLineCount() > 1);

    const view = try View.init(allocator, editor);
    defer view.deinit();
    _ = view.setFocused(true);
    try editor.setCursorPosition(Position.init(1, 6));
    try applyBracketUpdate(view, 2);
    try view.refresh();
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    const gutter = editor.gutterWidth();
    const cols = view.surface.document().cols;
    const rows = editor.textHeight();
    const bracket_bg = ui.cell.packColor(color(bracket_match_background));
    const grid = view.surface.grid();

    var found_open = false;
    var found_close = false;
    var row: usize = 0;
    while (row < rows) : (row += 1) {
        var col = gutter;
        while (col < cols) : (col += 1) {
            const cluster = grid.cluster[grid.index(col, row)];
            if (cluster == '(') {
                found_open = true;
                try std.testing.expectEqual(bracket_bg, grid.bg[grid.index(col, row)]);
            } else if (cluster == ')') {
                found_close = true;
                try std.testing.expectEqual(bracket_bg, grid.bg[grid.index(col, row)]);
            }
        }
    }
    try std.testing.expect(found_open);
    try std.testing.expect(found_close);

    // Synthetic indentation cells are not bracket cells.
    row = 1;
    while (row < rows) : (row += 1) {
        try std.testing.expect(grid.bg[grid.index(gutter, row)] != bracket_bg);
    }
}

test "View: right column paints markers and the overlapping thumb" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const text = try numberedLines(allocator, 20);
    defer allocator.free(text);
    const editor = try editor_all.createFromText(allocator, io, text, "test.txt", 40, 8);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    const view = try View.init(allocator, editor);
    defer view.deinit();
    editor.viewLayout().configure(false, 0, 0, 0);
    try editor.setCursorPosition(Position.init(8, 1));
    try view.setDecorations(&[_]editorBrowser.Decoration{
        .{ .range = Range.init(1, 1, 1, 2), .kind = .find_match },
        .{ .range = Range.init(10, 1, 10, 2), .kind = .find_match },
    });
    try view.refresh();

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    const cols = view.surface.document().cols;
    const grid = view.surface.grid();
    try std.testing.expectEqual(@as(usize, 2), view.scrollbar_width);
    const marker_col = cols - 2;
    const thumb_col = cols - 1;
    try std.testing.expectEqual(marker_col, editor.textAreaRight());

    const find_fg = ui.cell.packColor(color(overview_find_color));
    const thumb_fg = ui.cell.packColor(color(scrollbar_thumb_color));

    // Twenty lines in a seven-row track need a 2.45-cell thumb. The cursor
    // scrolls the viewport, so the exact thumb starts at the lower half of row
    // 0 and ends at the row 2 boundary; half-cell glyphs render both edges.
    try std.testing.expectEqual(@as(u32, '▗'), grid.cluster[grid.index(marker_col, 0)]);
    try std.testing.expectEqual(@as(u32, '▄'), grid.cluster[grid.index(thumb_col, 0)]);
    try std.testing.expectEqual(thumb_fg, grid.fg[grid.index(marker_col, 0)]);
    try std.testing.expectEqual(thumb_fg, grid.fg[grid.index(thumb_col, 0)]);
    try std.testing.expectEqual(@as(u32, '▐'), grid.cluster[grid.index(marker_col, 1)]);
    try std.testing.expectEqual(@as(u32, '█'), grid.cluster[grid.index(thumb_col, 1)]);
    try std.testing.expectEqual(thumb_fg, grid.fg[grid.index(marker_col, 1)]);
    try std.testing.expectEqual(thumb_fg, grid.fg[grid.index(thumb_col, 1)]);
    try std.testing.expectEqual(@as(u32, '▐'), grid.cluster[grid.index(marker_col, 2)]);
    try std.testing.expectEqual(@as(u32, '█'), grid.cluster[grid.index(thumb_col, 2)]);
    try std.testing.expectEqual(thumb_fg, grid.fg[grid.index(marker_col, 2)]);
    try std.testing.expectEqual(thumb_fg, grid.fg[grid.index(thumb_col, 2)]);
    // The second find spans the lower half of row 2 (covered by the thumb) and
    // the upper half of row 3, so its left lane is the upper-right quadrant of
    // the first cell.
    try std.testing.expectEqual(@as(u32, '▝'), grid.cluster[grid.index(marker_col, 3)]);
    try std.testing.expectEqual(@as(u32, ' '), grid.cluster[grid.index(thumb_col, 3)]);
    try std.testing.expectEqual(find_fg, grid.fg[grid.index(marker_col, 3)]);

    // The shared area is two cells wide: the cell immediately to its left is
    // the end of the text area, not another scrollbar column. A background
    // fill (for example the scroll shadow) may materialize trailing cells as
    // spaces, so accept either an empty or a blank cell.
    try std.testing.expect(grid.cluster[grid.index(marker_col - 1, 0)] == 0 or
        grid.cluster[grid.index(marker_col - 1, 0)] == ' ');
    try std.testing.expect(grid.cluster[grid.index(marker_col - 1, 3)] == 0 or
        grid.cluster[grid.index(marker_col - 1, 3)] == ' ');
}

test "View: short document has no scrollbar thumb" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(allocator, io, "a\nb", "test.txt", 20, 5);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    const view = try View.init(allocator, editor);
    defer view.deinit();
    editor.viewLayout().configure(false, 0, 0, 0);
    try view.setDecorations(&[_]editorBrowser.Decoration{
        .{ .range = Range.init(2, 1, 2, 2), .kind = .find_match },
    });
    try view.refresh();

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    const cols = view.surface.document().cols;
    const grid = view.surface.grid();
    const marker_col = cols - 2;
    const thumb_col = cols - 1;
    const find_fg = ui.cell.packColor(color(overview_find_color));

    // Line 2 maps below the cursor row but no thumb is needed. Find uses the
    // first lane, so only the first cell's right half is filled.
    try std.testing.expectEqual(@as(u32, '▐'), grid.cluster[grid.index(marker_col, 1)]);
    try std.testing.expectEqual(@as(u32, ' '), grid.cluster[grid.index(thumb_col, 1)]);
    try std.testing.expectEqual(find_fg, grid.fg[grid.index(marker_col, 1)]);
    const thumb_fg = ui.cell.packColor(color(scrollbar_thumb_color));
    var row: usize = 0;
    while (row < editor.textHeight()) : (row += 1) {
        try std.testing.expect(grid.fg[grid.index(marker_col, row)] != thumb_fg);
        try std.testing.expect(grid.fg[grid.index(thumb_col, row)] != thumb_fg);
    }
}

test "View: mouse target distinguishes overview ruler and scrollbar" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const text = try numberedLines(allocator, 20);
    defer allocator.free(text);
    const editor = try editor_all.createFromText(allocator, io, text, "test.txt", 40, 6);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    const view = try View.init(allocator, editor);
    defer view.deinit();
    const cols = editor.screen_width;

    const scrollbar = try view.mouseTargetAt(cols - 1, 0);
    try std.testing.expectEqual(editorBrowser.MouseTargetType.scrollbar, scrollbar.type);
    const ruler = try view.mouseTargetAt(cols - 2, 0);
    try std.testing.expectEqual(editorBrowser.MouseTargetType.scrollbar, ruler.type);

    const caret_before = editor.modelCursorPosition();
    var down = testMouse(.down, cols - 1, 4);
    try std.testing.expect(!try view.dispatchMouse(&down));
    var up = testMouse(.up, cols - 1, 4);
    try std.testing.expect(!try view.dispatchMouse(&up));
    try std.testing.expect(editor.topViewLine() > 1);
    try std.testing.expectEqual(caret_before.lineNumber, editor.modelCursorPosition().lineNumber);
    try std.testing.expectEqual(caret_before.column, editor.modelCursorPosition().column);

    // Dragging the thumb maps row deltas through ScrollbarState.
    try std.testing.expect(editor.setTopViewLine(1));
    try view.refresh();
    var press = testMouse(.down, cols - 1, 0);
    try std.testing.expect(!try view.dispatchMouse(&press));
    var drag = testMouse(.move, cols - 1, 4);
    try std.testing.expect(!try view.dispatchMouse(&drag));
    var release = testMouse(.up, cols - 1, 4);
    try std.testing.expect(!try view.dispatchMouse(&release));
    try std.testing.expect(editor.topViewLine() > 1);
    try std.testing.expectEqual(caret_before.lineNumber, editor.modelCursorPosition().lineNumber);
    try std.testing.expectEqual(caret_before.column, editor.modelCursorPosition().column);
}

test "View: narrow terminal hides the scrollbar columns" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(allocator, io, "abc", "test.txt", 4, 5);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    const view = try View.init(allocator, editor);
    defer view.deinit();
    try std.testing.expectEqual(@as(usize, 0), view.scrollbar_width);

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    const cols = view.surface.document().cols;
    const target = try view.mouseTargetAt(cols - 1, 0);
    try std.testing.expect(target.type != .scrollbar);

    const grid = view.surface.grid();
    var row: usize = 0;
    while (row < editor.textHeight()) : (row += 1) {
        var col: usize = 0;
        while (col < cols) : (col += 1) {
            try std.testing.expect(grid.cluster[grid.index(col, row)] != '█');
        }
    }
}

test "View: overview markers honor the per-decoration flag" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(allocator, io, "a\nb\nc", "test.txt", 40, 5);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    const view = try View.init(allocator, editor);
    defer view.deinit();

    var markers: std.ArrayList(decorationsOverviewRuler.Decoration) = .empty;
    defer markers.deinit(allocator);
    var brackets = editor.createDecorationsCollection();
    defer brackets.clear() catch {};
    try brackets.set(&[_]editorBrowser.Decoration{
        .{ .range = Range.init(1, 1, 1, 2), .kind = .bracket_match, .show_in_overview_ruler = false },
        .{ .range = Range.init(2, 1, 2, 2), .kind = .find_scope },
        .{ .range = Range.init(3, 1, 3, 2), .kind = .bracket_match },
    });
    try view.appendOverviewMarkers(allocator, &markers);
    try std.testing.expectEqual(@as(usize, 1), markers.items.len);
    try std.testing.expectEqual(@as(usize, 3), markers.items[0].start_line_number);
    try std.testing.expectEqual(overview_bracket_color, markers.items[0].color);
}

test "View: overview marker theme ids resolve at paint time" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(allocator, io, "a\nb", "test.txt", 40, 5);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    const color_utils = @import("../../../platform/theme/common/colorUtils.zig");
    const color_theme = @import("../../services/themes/common/colorThemeData.zig");
    var registry = color_utils.ColorRegistry.init(allocator);
    defer registry.deinit();
    const theme = try color_theme.ColorThemeData.createUnloadedTheme(allocator, &registry, "test-overview", &.{
        .{ "editorOverviewRuler.errorForeground", "#112233" },
    });
    defer theme.deinit();
    const palette = theme_colors_mod.ThemeColors.init(theme);
    const view = try View.init(allocator, editor);
    defer view.deinit();
    view.setThemeColors(palette.interface());

    var options = @import("../../../editor/common/model.zig").ModelDecorationOptions.init("overview-test", .NeverGrowsWhenTypingAtEdges);
    options.overviewRuler = .{ .position = .Right, .color = .{ 255, 0, 0 }, .theme_id = "editorOverviewRuler.errorForeground" };
    const ids = try editor.model.deltaDecorations(&.{}, &.{.{ .range = Range.init(1, 1, 1, 2), .options = &options }}, 0);
    defer allocator.free(ids);
    view.invalidate();
    var markers: std.ArrayList(decorationsOverviewRuler.Decoration) = .empty;
    defer markers.deinit(allocator);
    try view.appendOverviewMarkers(allocator, &markers);
    try std.testing.expect(markers.items.len > 0);
    try std.testing.expectEqual([3]u8{ 0x11, 0x22, 0x33 }, markers.items[0].color);
}

test "View: overview markers follow wrapped view lines" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(allocator, io, "abcdefghij", "test.txt", 13, 5);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    try std.testing.expect(editor.viewLineCount() > 1);

    const view = try View.init(allocator, editor);
    defer view.deinit();

    var markers: std.ArrayList(decorationsOverviewRuler.Decoration) = .empty;
    defer markers.deinit(allocator);
    try view.replaceModelDecorations(DecorationOwner.find, &[_]editorBrowser.Decoration{
        .{ .range = Range.init(1, 1, 1, 2), .kind = .find_match },
        .{ .range = Range.init(1, 7, 1, 9), .kind = .find_match },
    });
    try view.appendOverviewMarkers(allocator, &markers);
    // Adjacent wrapped lines of the same lane and color form one range.
    try std.testing.expectEqual(@as(usize, 1), markers.items.len);
    try std.testing.expectEqual(@as(usize, 1), markers.items[0].start_line_number);
    try std.testing.expectEqual(@as(usize, 2), markers.items[0].end_line_number);
}

test "View: three overview lanes use half-cell glyphs" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(allocator, io, "a\nb\nc\nd", "test.txt", 40, 6);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    const view = try View.init(allocator, editor);
    defer view.deinit();
    editor.viewLayout().configure(false, 0, 0, 0);
    try editor.setCursorPosition(Position.init(1, 1));
    try view.setDecorations(&[_]editorBrowser.Decoration{
        .{ .range = Range.init(2, 1, 2, 2), .kind = .find_match },
        .{ .range = Range.init(3, 1, 3, 2), .kind = .bracket_match },
        .{ .range = Range.init(4, 1, 4, 2), .kind = .word_highlight },
    });
    try view.refresh();

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    const cols = view.surface.document().cols;
    const grid = view.surface.grid();
    const first = cols - 2;
    const second = cols - 1;

    // Cursor: half-height upper edge across the full 1.5-cell width.
    try std.testing.expectEqual(@as(u32, '▝'), grid.cluster[grid.index(first, 0)]);
    try std.testing.expectEqual(@as(u32, '▀'), grid.cluster[grid.index(second, 0)]);
    // Find: left lane, right half of the first cell.
    try std.testing.expectEqual(@as(u32, '▐'), grid.cluster[grid.index(first, 1)]);
    try std.testing.expectEqual(@as(u32, ' '), grid.cluster[grid.index(second, 1)]);
    // Bracket: right lane, right half of the second cell.
    try std.testing.expectEqual(@as(u32, ' '), grid.cluster[grid.index(first, 2)]);
    try std.testing.expectEqual(@as(u32, '▐'), grid.cluster[grid.index(second, 2)]);
    // Word: center lane, left half of the second cell.
    try std.testing.expectEqual(@as(u32, ' '), grid.cluster[grid.index(first, 3)]);
    try std.testing.expectEqual(@as(u32, '▌'), grid.cluster[grid.index(second, 3)]);
}

test "View: half-cell thumb uses quadrant edges" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const text = try numberedLines(allocator, 13);
    defer allocator.free(text);
    const editor = try editor_all.createFromText(allocator, io, text, "test.txt", 40, 6);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    const view = try View.init(allocator, editor);
    defer view.deinit();
    editor.viewLayout().configure(false, 0, 0, 0);
    try std.testing.expect(editor.setTopViewLine(2));
    try view.refresh();

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    const cols = view.surface.document().cols;
    const grid = view.surface.grid();
    const first = cols - 2;
    const second = cols - 1;

    // The exact thumb is 25/13 cells tall and starts at half a cell; both
    // edges quantize to half cells, so the lower half of row 0, all of row 1
    // and the upper half of row 2 are painted.
    try std.testing.expectEqual(@as(u32, '▗'), grid.cluster[grid.index(first, 0)]);
    try std.testing.expectEqual(@as(u32, '▄'), grid.cluster[grid.index(second, 0)]);
    try std.testing.expectEqual(@as(u32, '▐'), grid.cluster[grid.index(first, 1)]);
    try std.testing.expectEqual(@as(u32, '█'), grid.cluster[grid.index(second, 1)]);
    try std.testing.expectEqual(@as(u32, '▝'), grid.cluster[grid.index(first, 2)]);
    try std.testing.expectEqual(@as(u32, '▀'), grid.cluster[grid.index(second, 2)]);
    try std.testing.expectEqual(@as(u32, 0), grid.cluster[grid.index(first, 3)]);
}

test "View: half-cell markers use quadrant glyphs" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const text = try numberedLines(allocator, 13);
    defer allocator.free(text);
    const editor = try editor_all.createFromText(allocator, io, text, "test.txt", 40, 6);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    const view = try View.init(allocator, editor);
    defer view.deinit();
    editor.viewLayout().configure(false, 0, 0, 0);
    try view.setDecorations(&[_]editorBrowser.Decoration{
        .{ .range = Range.init(8, 1, 10, 2), .kind = .word_highlight },
    });
    try view.refresh();

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    const cols = view.surface.document().cols;
    const grid = view.surface.grid();
    const first = cols - 2;
    const second = cols - 1;
    const word_fg = ui.cell.packColor(color(overview_word_color));

    // Lines 8-10 project to half-cells 5..7: the lower half of row 2 and the
    // upper half of row 3. The center lane uses the left quadrants of the
    // second cell.
    try std.testing.expectEqual(@as(u32, ' '), grid.cluster[grid.index(first, 2)]);
    try std.testing.expectEqual(@as(u32, '▖'), grid.cluster[grid.index(second, 2)]);
    try std.testing.expectEqual(word_fg, grid.fg[grid.index(second, 2)]);
    try std.testing.expectEqual(@as(u32, ' '), grid.cluster[grid.index(first, 3)]);
    try std.testing.expectEqual(@as(u32, '▘'), grid.cluster[grid.index(second, 3)]);
    try std.testing.expectEqual(word_fg, grid.fg[grid.index(second, 3)]);
}

test "View: single-line center marker uses one half-cell" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const text = try numberedLines(allocator, 13);
    defer allocator.free(text);
    const editor = try editor_all.createFromText(allocator, io, text, "test.txt", 40, 6);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    const view = try View.init(allocator, editor);
    defer view.deinit();
    editor.viewLayout().configure(false, 0, 0, 0);
    try view.setDecorations(&[_]editorBrowser.Decoration{
        .{ .range = Range.init(11, 1, 11, 2), .kind = .word_highlight },
    });
    try view.refresh();

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    const cols = view.surface.document().cols;
    const grid = view.surface.grid();
    const word_fg = ui.cell.packColor(color(overview_word_color));

    // Line 11 projects to half-cell 7, so the center lane is one half-cell
    // tall instead of expanding to a full row.
    try std.testing.expectEqual(@as(u32, ' '), grid.cluster[grid.index(cols - 2, 3)]);
    try std.testing.expectEqual(@as(u32, '▖'), grid.cluster[grid.index(cols - 1, 3)]);
    try std.testing.expectEqual(word_fg, grid.fg[grid.index(cols - 1, 3)]);
}

test "View: indent guides mark leading whitespace and blank lines" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const text =
        "if x:\n" ++
        "    if y:\n" ++
        "        z()\n" ++
        "\n" ++
        "        w()\n" ++
        "    end\n" ++
        "end";
    const editor = try editor_all.createFromText(allocator, io, text, "test.zig", 40, 9);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    const view = try View.init(allocator, editor);
    defer view.deinit();
    try view.refresh();

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    const gutter = editor.gutterWidth();
    const grid = view.surface.grid();
    const guide_fg = ui.cell.packColor(color(indent_guide_color));
    const active_fg = ui.cell.packColor(color(indent_guide_active_color));

    // Level 1 on the first indented line. The caret is on the unindented first
    // line, which upstream treats as the start of the indented scope, so this
    // guide is the active scope.
    try std.testing.expectEqual(@as(u32, '│'), grid.cluster[grid.index(gutter, 1)]);
    try std.testing.expectEqual(active_fg, grid.fg[grid.index(gutter, 1)]);

    // Level 2 adds a normal guide at the next indentation column; the active
    // level-1 scope continues through the whole indented block.
    try std.testing.expectEqual(@as(u32, '│'), grid.cluster[grid.index(gutter, 2)]);
    try std.testing.expectEqual(active_fg, grid.fg[grid.index(gutter, 2)]);
    try std.testing.expectEqual(@as(u32, '│'), grid.cluster[grid.index(gutter + 4, 2)]);
    try std.testing.expectEqual(guide_fg, grid.fg[grid.index(gutter + 4, 2)]);

    // The blank line inherits both guides from the surrounding block.
    try std.testing.expectEqual(@as(u32, '│'), grid.cluster[grid.index(gutter, 3)]);
    try std.testing.expectEqual(@as(u32, '│'), grid.cluster[grid.index(gutter + 4, 3)]);
    try std.testing.expectEqual(guide_fg, grid.fg[grid.index(gutter + 4, 3)]);

    // The unindented first and last lines have no guides.
    try std.testing.expectEqual(@as(u32, 'i'), grid.cluster[grid.index(gutter, 0)]);
    try std.testing.expectEqual(@as(u32, 'e'), grid.cluster[grid.index(gutter, 6)]);
}

test "View: rendered whitespace uses one theme color and guides paint over it" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const text =
        "fn  a  b\n" ++
        "    child\n" ++
        "        grand\n";
    const editor = try editor_all.createFromText(allocator, io, text, "test.zig", 30, 6);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    const view = try View.init(allocator, editor);
    defer view.deinit();

    const color_utils = @import("../../../platform/theme/common/colorUtils.zig");
    const color_theme = @import("../../services/themes/common/colorThemeData.zig");
    var registry = color_utils.ColorRegistry.init(allocator);
    defer registry.deinit();
    const theme = try color_theme.ColorThemeData.createUnloadedTheme(allocator, &registry, "test-dark", &.{
        .{ "editor.background", "#101010" },
        .{ "editorWhitespace.foreground", "#00ff00" },
        .{ "editorIndentGuide.background1", "#ff0000" },
        .{ "editorIndentGuide.activeBackground1", "#ff0000" },
    });
    defer theme.deinit();
    const palette = theme_colors_mod.ThemeColors.init(theme);
    view.setThemeColors(palette.interface());

    view.terminal_view_host.options.set(.renderWhitespace, .all);
    const option_count = @typeInfo(editor_options.EditorOption).@"enum".field_names.len;
    var changed: [option_count]bool = @splat(false);
    changed[@backingInt(editor_options.EditorOption.renderWhitespace)] = true;
    const event = view_events.ViewConfigurationChangedEvent.init(
        editor_options.ConfigurationChangedEvent.init(&changed),
    );
    view.terminal_view_host.editor.emitViewEvent(.{ .ViewConfigurationChanged = event });

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    const grid = view.surface.grid();
    const gutter = editor.gutterWidth();
    const whitespace_fg = ui.cell.packColor(.{ .r = 0, .g = 255, .b = 0 });
    const guide_fg = ui.cell.packColor(.{ .r = 255, .g = 0, .b = 0 });

    // Every rendered space is the same mid-dot, regardless of the token that
    // precedes or follows it.
    for ([_]usize{ 2, 3, 5, 6 }) |column| {
        try std.testing.expectEqual(@as(u32, 0x00B7), grid.cluster[grid.index(gutter + column, 0)]);
        try std.testing.expectEqual(whitespace_fg, grid.fg[grid.index(gutter + column, 0)]);
    }

    // The indentation guide wins the cell over the whitespace dot at both
    // nesting levels, and it keeps its own color.
    try std.testing.expectEqual(@as(u32, 0x2502), grid.cluster[grid.index(gutter, 1)]);
    try std.testing.expectEqual(guide_fg, grid.fg[grid.index(gutter, 1)]);
    try std.testing.expectEqual(@as(u32, 0x2502), grid.cluster[grid.index(gutter, 2)]);
    try std.testing.expectEqual(guide_fg, grid.fg[grid.index(gutter, 2)]);
    try std.testing.expectEqual(@as(u32, 0x2502), grid.cluster[grid.index(gutter + 4, 2)]);
    try std.testing.expectEqual(guide_fg, grid.fg[grid.index(gutter + 4, 2)]);

    // The cells between the guides are still rendered whitespace.
    for ([_]usize{ 1, 2, 3, 5, 6, 7 }) |column| {
        try std.testing.expectEqual(@as(u32, 0x00B7), grid.cluster[grid.index(gutter + column, 2)]);
        try std.testing.expectEqual(whitespace_fg, grid.fg[grid.index(gutter + column, 2)]);
    }
}

test "View: space dot and tab arrow share the whitespace color" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(allocator, io, "\tfoo bar\n", "test.txt", 30, 3);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    const view = try View.init(allocator, editor);
    defer view.deinit();

    const color_utils = @import("../../../platform/theme/common/colorUtils.zig");
    const color_theme = @import("../../services/themes/common/colorThemeData.zig");
    var registry = color_utils.ColorRegistry.init(allocator);
    defer registry.deinit();
    const theme = try color_theme.ColorThemeData.createUnloadedTheme(allocator, &registry, "test-dark", &.{
        .{ "editor.background", "#101010" },
        .{ "editorWhitespace.foreground", "#00ff00" },
        .{ "editorIndentGuide.background1", "#ff0000" },
        .{ "editorIndentGuide.activeBackground1", "#ff0000" },
    });
    defer theme.deinit();
    const palette = theme_colors_mod.ThemeColors.init(theme);
    view.setThemeColors(palette.interface());

    view.terminal_view_host.options.set(.renderWhitespace, .all);
    const option_count = @typeInfo(editor_options.EditorOption).@"enum".field_names.len;
    var changed: [option_count]bool = @splat(false);
    changed[@backingInt(editor_options.EditorOption.renderWhitespace)] = true;
    const event = view_events.ViewConfigurationChangedEvent.init(
        editor_options.ConfigurationChangedEvent.init(&changed),
    );
    view.terminal_view_host.editor.emitViewEvent(.{ .ViewConfigurationChanged = event });

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    const grid = view.surface.grid();
    const gutter = editor.gutterWidth();
    // The tab expands to four cells. The indent guide keeps its first cell,
    // and the repeated `→` marker lands in the tab's padding at the next
    // column. The space after `foo` is the plain `·` marker.
    const arrow_cell = grid.index(gutter + 1, 0);
    const dot_cell = grid.index(gutter + 7, 0);
    try std.testing.expectEqual(@as(u32, 0x2192), grid.cluster[arrow_cell]);
    try std.testing.expectEqual(@as(u32, 0x00B7), grid.cluster[dot_cell]);
    // Both visible-whitespace glyphs paint the same `mtkw` color: the tab
    // marker must not pick up the guide color or a token color.
    const whitespace_fg = ui.cell.packColor(.{ .r = 0, .g = 255, .b = 0 });
    try std.testing.expectEqual(whitespace_fg, grid.fg[arrow_cell]);
    try std.testing.expectEqual(whitespace_fg, grid.fg[dot_cell]);
}

test "View: rendered whitespace falls back to a dimmed foreground" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(allocator, io, "a b", "test.txt", 20, 4);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    const view = try View.init(allocator, editor);
    defer view.deinit();

    view.terminal_view_host.options.set(.renderWhitespace, .all);
    const option_count = @typeInfo(editor_options.EditorOption).@"enum".field_names.len;
    var changed: [option_count]bool = @splat(false);
    changed[@backingInt(editor_options.EditorOption.renderWhitespace)] = true;
    const event = view_events.ViewConfigurationChangedEvent.init(
        editor_options.ConfigurationChangedEvent.init(&changed),
    );
    view.terminal_view_host.editor.emitViewEvent(.{ .ViewConfigurationChanged = event });

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    const grid = view.surface.grid();
    const gutter = editor.gutterWidth();
    const cell = grid.index(gutter + 1, 0);
    try std.testing.expectEqual(@as(u32, 0x00B7), grid.cluster[cell]);

    // Themes without `editorWhitespace.foreground` get the default foreground
    // faded over the editor background so the dot is dim but readable.
    const expected = fadeOver(
        color(default_text_color),
        whitespace_fallback_alpha,
        color([3]u8{ 30, 30, 33 }),
    );
    try std.testing.expectEqual(ui.cell.packColor(expected), grid.fg[cell]);
    try std.testing.expect(ui.cell.unpackColor(grid.fg[cell]).r < default_text_color[0]);
}

test "View: selected whitespace guide keeps the selection background" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(allocator, io, "    x", "test.txt", 20, 3);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    try editor.setSelections(&[_]Selection{Selection.init(1, 1, 1, 5)});

    const view = try View.init(allocator, editor);
    defer view.deinit();

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    const grid = view.surface.grid();
    const gutter = editor.gutterWidth();
    const guide = grid.index(gutter, 0);
    // The selected leading spaces render whitespace markers, but the guide
    // wins the shared cell. It must keep the selection background (the guide
    // text run has no background of its own) instead of dropping out of the
    // band as a dark cell, which is what the old inverse paint did.
    try std.testing.expectEqual(@as(u32, '\u{2502}'), grid.cluster[guide]);
    try std.testing.expectEqual(
        ui.cell.packColor(color(selection_background_dark)),
        grid.bg[guide],
    );
    try std.testing.expectEqual(@as(u16, 0), grid.attrs[guide] & ui.cell.Attr.inverse);
    // The guide keeps its own foreground color rather than the terminal default.
    try std.testing.expect(grid.fg[guide] != 0);
}

test "View: selected tab renders its marker after the indent guide" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(allocator, io, "\tfoo", "test.txt", 20, 3);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    try editor.setSelections(&[_]Selection{Selection.init(1, 1, 1, 5)});

    const view = try View.init(allocator, editor);
    defer view.deinit();

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    const grid = view.surface.grid();
    const gutter = editor.gutterWidth();
    const guide_cell = grid.index(gutter, 0);
    const arrow_cell = grid.index(gutter + 1, 0);
    const rendered = try rowText(view, allocator, 0);
    defer allocator.free(rendered);
    // The tab expands to four cells. The indent guide keeps its first cell and
    // the arrow is repeated in the next cell (one of the tab's padding cells),
    // so both stay visible while the selection is active.
    try std.testing.expect(std.mem.indexOf(u8, rendered, "\u{2502}\u{2192}  foo") != null);
    try std.testing.expectEqual(@as(u32, 0x2502), grid.cluster[guide_cell]);
    try std.testing.expectEqual(@as(u32, 0x2192), grid.cluster[arrow_cell]);
    try std.testing.expectEqual(
        ui.cell.packColor(color(selection_background_dark)),
        grid.bg[guide_cell],
    );
    try std.testing.expectEqual(
        ui.cell.packColor(color(selection_background_dark)),
        grid.bg[arrow_cell],
    );

    // Without a selection there is no marker: the guide stays and the padding
    // cells are blank.
    try editor.setSelections(&[_]Selection{Selection.init(1, 5, 1, 5)});
    try view.refresh();
    try view.renderAnsi(&out.writer);
    const cleared = view.surface.grid();
    try std.testing.expectEqual(@as(u32, 0x2502), cleared.cluster[guide_cell]);
    try std.testing.expectEqual(@as(u32, ' '), cleared.cluster[arrow_cell]);
}

test "View: each selected tab renders after its own indent guide" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(allocator, io, "\t\tfoo", "test.txt", 20, 3);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    try editor.setSelections(&[_]Selection{Selection.init(1, 1, 1, 3)});

    const view = try View.init(allocator, editor);
    defer view.deinit();

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    const grid = view.surface.grid();
    const gutter = editor.gutterWidth();
    const rendered = try rowText(view, allocator, 0);
    defer allocator.free(rendered);
    // Two four-cell tabs and two indent guides: `│→  │→  foo`.
    try std.testing.expect(std.mem.indexOf(u8, rendered, "\u{2502}\u{2192}  \u{2502}\u{2192}  foo") != null);
    try std.testing.expectEqual(@as(u32, 0x2502), grid.cluster[grid.index(gutter, 0)]);
    try std.testing.expectEqual(@as(u32, 0x2192), grid.cluster[grid.index(gutter + 1, 0)]);
    try std.testing.expectEqual(@as(u32, 0x2502), grid.cluster[grid.index(gutter + 4, 0)]);
    try std.testing.expectEqual(@as(u32, 0x2192), grid.cluster[grid.index(gutter + 5, 0)]);
}

test "View: one-cell tab keeps its indent guide" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(allocator, io, "\tfoo", "test.txt", 20, 3);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    // A one-cell tab has no padding cell to move the arrow into, so the guide
    // wins the shared cell and the marker is not visible.
    const Settings = struct {
        detect_indentation: std.json.Value = .{ .bool = false },
        tab_size: std.json.Value = .{ .integer = 1 },
        indent_size: std.json.Value = .{ .integer = 1 },

        fn get(context: *anyopaque, key: []const u8, _: ?[]const u8, _: ?[]const u8) ?*const std.json.Value {
            const self: *@This() = @ptrCast(@alignCast(context));
            if (std.mem.eql(u8, key, "editor.detectIndentation")) return &self.detect_indentation;
            if (std.mem.eql(u8, key, "editor.tabSize")) return &self.tab_size;
            if (std.mem.eql(u8, key, "editor.indentSize")) return &self.indent_size;
            return null;
        }
    };
    var settings = Settings{};
    _ = try editor.applyEditorSettings(.{ .context = &settings, .get_value = Settings.get }, null, null);

    try editor.setSelections(&[_]Selection{Selection.init(1, 1, 1, 5)});

    const view = try View.init(allocator, editor);
    defer view.deinit();

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    const grid = view.surface.grid();
    const gutter = editor.gutterWidth();
    const first_cell = grid.index(gutter, 0);
    const rendered = try rowText(view, allocator, 0);
    defer allocator.free(rendered);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "\u{2502}foo") != null);
    try std.testing.expectEqual(@as(u32, 0x2502), grid.cluster[first_cell]);
    try std.testing.expectEqual(
        ui.cell.packColor(color(selection_background_dark)),
        grid.bg[first_cell],
    );
}

test "View: indent guides honor per-level theme colors" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const text =
        "root\n" ++
        "    child\n" ++
        "        grand\n";
    const editor = try editor_all.createFromText(allocator, io, text, "test.zig", 40, 8);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    const color_utils = @import("../../../platform/theme/common/colorUtils.zig");
    const color_theme = @import("../../services/themes/common/colorThemeData.zig");
    var registry = color_utils.ColorRegistry.init(allocator);
    defer registry.deinit();
    const theme = try color_theme.ColorThemeData.createUnloadedTheme(allocator, &registry, "test-dark", &.{
        .{ "editor.background", "#101010" },
        .{ "editorIndentGuide.background1", "#ff0000" },
        .{ "editorIndentGuide.activeBackground1", "#aa0000" },
        .{ "editorIndentGuide.background2", "#00ff00" },
        .{ "editorIndentGuide.activeBackground2", "#00aa00" },
    });
    defer theme.deinit();
    const palette = theme_colors_mod.ThemeColors.init(theme);

    // The caret on `grand` makes line 3's level-2 guide the active scope;
    // line 2 keeps the normal level-1 color.
    try editor.setCursorPosition(Position.init(3, 1));
    const view = try View.init(allocator, editor);
    defer view.deinit();
    view.setThemeColors(palette.interface());
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    const grid = view.surface.grid();
    const gutter = editor.gutterWidth();
    const level1 = grid.fg[grid.index(gutter, 1)];
    try std.testing.expectEqual(ui.cell.packColor(.{ .r = 255, .g = 0, .b = 0 }), level1);
    const level2 = grid.fg[grid.index(gutter + 4, 2)];
    try std.testing.expectEqual(ui.cell.packColor(.{ .r = 0, .g = 170, .b = 0 }), level2);
}

test "View: bracket guides follow pairs and highlight the active pair" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const text =
        "fn main() {\n" ++
        "    if (x) {\n" ++
        "        y();\n" ++
        "    }\n" ++
        "}";
    const editor = try editor_all.createFromText(allocator, io, text, "test.zig", 40, 8);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    const view = try View.init(allocator, editor);
    defer view.deinit();
    // Upstream defaults bracket-pair guides off; this test exercises them.
    view.terminal_view_host.options.set(.guides, .{ .bracket_pairs = .on, .highlight_active_bracket_pair = true, .indentation = true, .highlight_active_indentation = .on });
    try editor.setCursorPosition(Position.init(2, 1));
    try view.refresh();

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    const gutter = editor.gutterWidth();
    const grid = view.surface.grid();
    // Upstream derives guide colors from the bracket highlight color: the
    // active pair uses the full color, inactive guides use it at 30% opacity
    // composited over the editor background.
    const active_fg = ui.cell.packColor(color(dark_bracket_highlight_colors[0]));
    const inner_fg = ui.cell.packColor(fadeOver(
        color(dark_bracket_highlight_colors[1]),
        0.3,
        color([3]u8{ 30, 30, 33 }),
    ));

    // The opening line keeps its text; a guide is not painted over `f`.
    try std.testing.expectEqual(@as(u32, 'f'), grid.cluster[grid.index(gutter, 0)]);

    // Cursor line 2 is inside the outer pair, which is highlighted at column 0.
    try std.testing.expectEqual(@as(u32, '│'), grid.cluster[grid.index(gutter, 1)]);
    try std.testing.expectEqual(active_fg, grid.fg[grid.index(gutter, 1)]);
    try std.testing.expectEqual(@as(u32, '│'), grid.cluster[grid.index(gutter, 2)]);
    try std.testing.expectEqual(active_fg, grid.fg[grid.index(gutter, 2)]);
    try std.testing.expectEqual(@as(u32, '│'), grid.cluster[grid.index(gutter, 3)]);
    try std.testing.expectEqual(active_fg, grid.fg[grid.index(gutter, 3)]);

    // The inner pair has its own guide at column 4 and is not active.
    try std.testing.expectEqual(@as(u32, '│'), grid.cluster[grid.index(gutter + 4, 2)]);
    try std.testing.expectEqual(inner_fg, grid.fg[grid.index(gutter + 4, 2)]);
}

test "View: last visible line keeps bracket guides closing below the viewport" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const text =
        "fn main() {\n" ++
        "    if (x) {\n" ++
        "        y();\n" ++
        "        z();\n" ++
        "    }\n" ++
        "}";
    // The status row leaves four text rows: lines 1-4 are visible.
    const editor = try editor_all.createFromText(allocator, io, text, "test.zig", 40, 5);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    const color_utils = @import("../../../platform/theme/common/colorUtils.zig");
    const color_theme = @import("../../services/themes/common/colorThemeData.zig");
    var registry = color_utils.ColorRegistry.init(allocator);
    defer registry.deinit();
    // Distinct colors make the source of a guide unambiguous. The two pairs
    // use bracket levels 1 and 2, so both theme entries are needed.
    const theme = try color_theme.ColorThemeData.createUnloadedTheme(allocator, &registry, "test-dark", &.{
        .{ "editor.background", "#101010" },
        .{ "editorIndentGuide.background1", "#00ff00" },
        .{ "editorIndentGuide.activeBackground1", "#00ff00" },
        .{ "editorIndentGuide.background2", "#00ff00" },
        .{ "editorIndentGuide.activeBackground2", "#00ff00" },
        .{ "editorBracketPairGuide.background1", "#ff0000" },
        .{ "editorBracketPairGuide.activeBackground1", "#ff0000" },
        .{ "editorBracketPairGuide.background2", "#ff0000" },
        .{ "editorBracketPairGuide.activeBackground2", "#ff0000" },
    });
    defer theme.deinit();
    const palette = theme_colors_mod.ThemeColors.init(theme);

    try editor.setCursorPosition(Position.init(3, 1));
    const view = try View.init(allocator, editor);
    defer view.deinit();
    view.terminal_view_host.options.set(.guides, .{ .bracket_pairs = .on, .highlight_active_bracket_pair = true, .indentation = true, .highlight_active_indentation = .on });
    view.setThemeColors(palette.interface());
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    const gutter = editor.gutterWidth();
    const grid = view.surface.grid();
    const bracket_fg = ui.cell.packColor(.{ .r = 255, .g = 0, .b = 0 });

    // Line 3 sees the inner pair's guide at the shared level-2 cell.
    try std.testing.expectEqual(@as(u32, '│'), grid.cluster[grid.index(gutter + 4, 2)]);
    try std.testing.expectEqual(bracket_fg, grid.fg[grid.index(gutter + 4, 2)]);

    // The enclosing pairs close on lines 5 and 6, below the viewport. Upstream
    // `indentGuides.ts` requests `visibleEndLineNumber + 1` so those guides
    // still reach the last visible line; without it the active indent guide
    // takes over that cell with the wrong color and position.
    try std.testing.expectEqual(@as(u32, '│'), grid.cluster[grid.index(gutter, 3)]);
    try std.testing.expectEqual(bracket_fg, grid.fg[grid.index(gutter, 3)]);
    try std.testing.expectEqual(@as(u32, '│'), grid.cluster[grid.index(gutter + 4, 3)]);
    try std.testing.expectEqual(bracket_fg, grid.fg[grid.index(gutter + 4, 3)]);
}

test "View: resizing the viewport recomputes guides for the new rows" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const text =
        "if x:\n" ++
        "    if y:\n" ++
        "        z()\n" ++
        "    w()\n" ++
        "end";
    // Height 3 reserves the status row, so only lines 1-2 are visible.
    const editor = try editor_all.createFromText(allocator, io, text, "test.zig", 40, 3);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    const view = try View.init(allocator, editor);
    defer view.deinit();
    try view.paint();

    // Grow the viewport; `z()` is now the last visible line and must receive
    // its new guides even though the size change raises no guide event.
    editor.setViewport(40, 6);
    view.invalidate();
    try view.paint();

    const gutter = editor.gutterWidth();
    const grid = view.surface.grid();
    const guide_fg = ui.cell.packColor(color(indent_guide_color));
    const active_fg = ui.cell.packColor(color(indent_guide_active_color));
    // The caret on the unindented first line makes the level-1 scope active.
    try std.testing.expectEqual(@as(u32, '│'), grid.cluster[grid.index(gutter, 2)]);
    try std.testing.expectEqual(active_fg, grid.fg[grid.index(gutter, 2)]);
    try std.testing.expectEqual(@as(u32, '│'), grid.cluster[grid.index(gutter + 4, 2)]);
    try std.testing.expectEqual(guide_fg, grid.fg[grid.index(gutter + 4, 2)]);
}

test "View: active indentation guide follows the cursor scope" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const text =
        "root\n" ++
        "    child\n" ++
        "        grand\n" ++
        "    sibling\n" ++
        "root";
    const editor = try editor_all.createFromText(allocator, io, text, "test.zig", 40, 8);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    const view = try View.init(allocator, editor);
    defer view.deinit();
    try editor.setCursorPosition(Position.init(2, 1));
    try view.refresh();

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    const gutter = editor.gutterWidth();
    const grid = view.surface.grid();
    const active_fg = ui.cell.packColor(color(indent_guide_active_color));
    const normal_fg = ui.cell.packColor(color(indent_guide_color));

    // Upstream highlights the child scope opened by the caret line: `child`
    // opens `grand`, so line 3's level-2 guide is the active one.
    try std.testing.expectEqual(@as(u32, '│'), grid.cluster[grid.index(gutter, 1)]);
    try std.testing.expectEqual(normal_fg, grid.fg[grid.index(gutter, 1)]);
    try std.testing.expectEqual(@as(u32, '│'), grid.cluster[grid.index(gutter, 2)]);
    try std.testing.expectEqual(normal_fg, grid.fg[grid.index(gutter, 2)]);
    try std.testing.expectEqual(@as(u32, '│'), grid.cluster[grid.index(gutter + 4, 2)]);
    try std.testing.expectEqual(active_fg, grid.fg[grid.index(gutter + 4, 2)]);

    // `sibling` and the closing `root` keep normal guides.
    try std.testing.expectEqual(@as(u32, '│'), grid.cluster[grid.index(gutter, 3)]);
    try std.testing.expectEqual(normal_fg, grid.fg[grid.index(gutter, 3)]);
}

test "View: contribution highlights are stored as model decorations" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(allocator, io, "alpha beta alpha", "test.txt", 40, 5);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    const view = try View.init(allocator, editor);
    defer view.deinit();
    try view.setDecorations(&[_]editorBrowser.Decoration{
        .{ .range = Range.init(1, 1, 1, 6), .kind = .find_match },
        .{ .range = Range.init(1, 12, 1, 17), .kind = .find_match },
    });

    const decorations = try editor.model.getAllDecorations(1, false);
    defer allocator.free(decorations);
    var visible_count: usize = 0;
    var first_decoration: ?@TypeOf(decorations[0]) = null;
    for (decorations) |decoration| {
        if (std.mem.startsWith(u8, decoration.options.description, "tracked-range-")) continue;
        if (first_decoration == null) first_decoration = decoration;
        visible_count += 1;
    }
    try std.testing.expectEqual(@as(usize, 2), visible_count);
    try std.testing.expectEqualStrings("findMatch", first_decoration.?.options.className.?);

    try view.setDecorations(&.{});
    const cleared = try editor.model.getAllDecorations(1, false);
    defer allocator.free(cleared);
    for (cleared) |decoration| {
        try std.testing.expect(std.mem.startsWith(u8, decoration.options.description, "tracked-range-"));
    }
}

test "view: snippet placeholder decoration classes map to cell flags" {
    try std.testing.expectEqual(CellFlag.snippet_placeholder, decorationBit("snippet-placeholder").?);
    try std.testing.expectEqual(CellFlag.finish_snippet_placeholder, decorationBit("finish-snippet-placeholder").?);
    try std.testing.expectEqual(CellFlag.value_set_replacement, decorationBit("valueSetReplacement").?);
}

test "view: diagnostic decoration classes map to cell flags" {
    try std.testing.expectEqual(CellFlag.diagnostic_error, decorationBit("squiggly-error").?);
    try std.testing.expectEqual(CellFlag.diagnostic_warning, decorationBit("squiggly-warning").?);
    try std.testing.expectEqual(CellFlag.diagnostic_info, decorationBit("squiggly-info").?);
    try std.testing.expectEqual(CellFlag.diagnostic_hint, decorationBit("squiggly-hint").?);
    try std.testing.expectEqual(CellFlag.diagnostic_unnecessary, decorationBit("squiggly-unnecessary").?);
    try std.testing.expectEqual(CellFlag.diagnostic_inline_unnecessary, decorationBit("squiggly-inline-unnecessary").?);
    try std.testing.expectEqual(CellFlag.diagnostic_deprecated, decorationBit("squiggly-inline-deprecated").?);
    try std.testing.expectEqual(CellFlag.search_range_highlight, decorationBit("rangeHighlight").?);
    try std.testing.expectEqual(CellFlag.symbol_highlight, decorationBit("symbolHighlight").?);
}

test "view: diagnostic flags select terminal underline styles" {
    const token_color: ui.Color = .{ .r = 10, .g = 20, .b = 30 };
    var error_style = ui.style.PaintStyle{ .color = token_color };
    applyFlagPaint(&error_style, CellFlag.diagnostic_error, null, false);
    try std.testing.expect(error_style.underline == true);
    try std.testing.expectEqual(ui.UnderlineStyle.curly, error_style.underline_style);
    try std.testing.expectEqual(token_color, error_style.color.?);
    try std.testing.expectEqual(@as(u8, 241), error_style.underline_color.?.r);
    try std.testing.expectEqual(@as(u8, 76), error_style.underline_color.?.g);
    try std.testing.expectEqual(@as(u8, 76), error_style.underline_color.?.b);

    var warning_style = ui.style.PaintStyle{ .color = token_color };
    applyFlagPaint(&warning_style, CellFlag.diagnostic_warning, null, false);
    try std.testing.expectEqual(ui.UnderlineStyle.curly, warning_style.underline_style);
    try std.testing.expectEqual(token_color, warning_style.color.?);
    try std.testing.expectEqual(@as(u8, 204), warning_style.underline_color.?.r);
    try std.testing.expectEqual(@as(u8, 167), warning_style.underline_color.?.g);

    var info_style = ui.style.PaintStyle{ .color = token_color };
    applyFlagPaint(&info_style, CellFlag.diagnostic_info, null, false);
    try std.testing.expectEqual(ui.UnderlineStyle.curly, info_style.underline_style);
    try std.testing.expectEqual(token_color, info_style.color.?);
    try std.testing.expectEqual(@as(u8, 55), info_style.underline_color.?.r);
    try std.testing.expectEqual(@as(u8, 148), info_style.underline_color.?.g);
    try std.testing.expectEqual(@as(u8, 255), info_style.underline_color.?.b);

    var hint_style = ui.style.PaintStyle{ .color = token_color };
    applyFlagPaint(&hint_style, CellFlag.diagnostic_hint, null, false);
    try std.testing.expectEqual(ui.UnderlineStyle.dotted, hint_style.underline_style);
    try std.testing.expectEqual(token_color, hint_style.color.?);
    try std.testing.expectEqual(@as(u8, 138), hint_style.underline_color.?.r);
    try std.testing.expectEqual(@as(u8, 138), hint_style.underline_color.?.g);
    try std.testing.expectEqual(@as(u8, 138), hint_style.underline_color.?.b);

    var unnecessary_style = ui.style.PaintStyle{};
    applyFlagPaint(&unnecessary_style, CellFlag.diagnostic_unnecessary, null, false);
    try std.testing.expect(unnecessary_style.dim == true);
    try std.testing.expect(unnecessary_style.underline == true);
    try std.testing.expectEqual(ui.UnderlineStyle.dashed, unnecessary_style.underline_style);

    var inline_unnecessary_style = ui.style.PaintStyle{};
    applyFlagPaint(&inline_unnecessary_style, CellFlag.diagnostic_inline_unnecessary, null, false);
    try std.testing.expect(inline_unnecessary_style.dim == true);
    try std.testing.expect(inline_unnecessary_style.underline != true);

    var deprecated_style = ui.style.PaintStyle{};
    applyFlagPaint(&deprecated_style, CellFlag.diagnostic_deprecated, null, false);
    try std.testing.expect(deprecated_style.strikethrough == true);
    try std.testing.expect(deprecated_style.underline != true);
}

test "view: selection fallbacks match the upstream registry defaults" {
    const dark = selectionFallback(.DARK);
    try std.testing.expectEqualSlices(u8, &selection_background_dark, &dark.background);
    try std.testing.expect(dark.foreground == null);

    const light = selectionFallback(.LIGHT);
    try std.testing.expectEqualSlices(u8, &selection_background_light, &light.background);
    try std.testing.expect(light.foreground == null);

    const hc_dark = selectionFallback(.HIGH_CONTRAST_DARK);
    try std.testing.expectEqualSlices(u8, &selection_background_hc_dark, &hc_dark.background);
    try std.testing.expectEqualSlices(u8, &selection_foreground_hc_dark, &hc_dark.foreground.?);

    const hc_light = selectionFallback(.HIGH_CONTRAST_LIGHT);
    try std.testing.expectEqualSlices(u8, &selection_background_hc_light, &hc_light.background);
    try std.testing.expectEqualSlices(u8, &selection_foreground_hc_light, &hc_light.foreground.?);
}

test "view: selection paint replaces reverse video and stays below decorations" {
    var style = ui.style.PaintStyle{};
    applyFlagPaint(&style, CellFlag.selected, null, false);
    try std.testing.expect(style.reverse != true);
    try std.testing.expectEqual(
        ui.cell.packColor(color(selection_background_dark)),
        ui.cell.packColor(style.background.?),
    );
    // The fallback foreground composited 30% toward the selection background.
    try std.testing.expectEqual(@as(u8, 154), style.color.?.r);
    try std.testing.expectEqual(@as(u8, 167), style.color.?.g);
    try std.testing.expectEqual(@as(u8, 179), style.color.?.b);

    // `SelectionsOverlay` is added before `DecorationsOverlay`, so a find match
    // is painted over the selection. Without a palette there is no alpha to
    // resolve and the fallback is opaque, so the selection keeps the cell
    // instead of disappearing under the fallback color.
    var combined = ui.style.PaintStyle{};
    applyFlagPaint(&combined, CellFlag.selected | CellFlag.find_match, null, false);
    try std.testing.expectEqual(
        ui.cell.packColor(color(selection_background_dark)),
        ui.cell.packColor(combined.background.?),
    );
}

test "view: find match paint keeps token foreground unless the theme defines one" {
    const allocator = std.testing.allocator;
    const token_color = color(.{ 0xd4, 0xd4, 0xd4 });

    // Without a theme, the current match must not force black text over the
    // highlight: upstream leaves the token foreground untouched unless the
    // theme defines `editor.findMatchForeground`.
    var implicit_current = ui.style.PaintStyle{ .color = token_color };
    applyFlagPaint(&implicit_current, CellFlag.current_find_match, null, false);
    try std.testing.expectEqual(token_color, implicit_current.color.?);
    var implicit_other = ui.style.PaintStyle{ .color = token_color };
    applyFlagPaint(&implicit_other, CellFlag.find_match, null, false);
    try std.testing.expectEqual(token_color, implicit_other.color.?);

    const color_utils = @import("../../../platform/theme/common/colorUtils.zig");
    const color_theme = @import("../../services/themes/common/colorThemeData.zig");
    var registry = color_utils.ColorRegistry.init(allocator);
    defer registry.deinit();
    const theme = try color_theme.ColorThemeData.createUnloadedTheme(allocator, &registry, "test-dark-find", &.{
        .{ "editor.background", "#1e1e1e" },
        .{ "editor.foreground", "#d4d4d4" },
        .{ "editor.findMatchBackground", "#9e6a03" },
        .{ "editor.findMatchHighlightBackground", "#ea5c0055" },
    });
    defer theme.deinit();
    const palette = theme_colors_mod.ThemeColors.init(theme);

    // A dark theme defining only the highlight backgrounds keeps the token
    // foreground, matching VS Code's default dark theme.
    var background_only_current = ui.style.PaintStyle{ .color = token_color };
    applyFlagPaint(&background_only_current, CellFlag.current_find_match, palette.interface(), false);
    try std.testing.expectEqual(token_color, background_only_current.color.?);
    var background_only_other = ui.style.PaintStyle{ .color = token_color };
    applyFlagPaint(&background_only_other, CellFlag.find_match, palette.interface(), false);
    try std.testing.expectEqual(token_color, background_only_other.color.?);

    // Explicit theme colors override both glyph colors through the upstream
    // `.currentFindMatchInline` / `.findMatchInline` foreground rules.
    const foreground_theme = try color_theme.ColorThemeData.createUnloadedTheme(allocator, &registry, "test-dark-find-foreground", &.{
        .{ "editor.background", "#1e1e1e" },
        .{ "editor.foreground", "#d4d4d4" },
        .{ "editor.findMatchBackground", "#9e6a03" },
        .{ "editor.findMatchForeground", "#ffffff" },
        .{ "editor.findMatchHighlightBackground", "#ea5c0055" },
        .{ "editor.findMatchHighlightForeground", "#ffd700" },
    });
    defer foreground_theme.deinit();
    const foreground_palette = theme_colors_mod.ThemeColors.init(foreground_theme);
    var themed_current = ui.style.PaintStyle{ .color = token_color };
    applyFlagPaint(&themed_current, CellFlag.current_find_match, foreground_palette.interface(), false);
    try std.testing.expectEqual(color(.{ 0xff, 0xff, 0xff }), themed_current.color.?);
    var themed_other = ui.style.PaintStyle{ .color = token_color };
    applyFlagPaint(&themed_other, CellFlag.find_match, foreground_palette.interface(), false);
    try std.testing.expectEqual(color(.{ 0xff, 0xd7, 0x00 }), themed_other.color.?);
}

test "View: dark theme find matches keep the token foreground" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(allocator, io, "alpha beta\nnormal", "test.txt", 30, 4);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    const color_utils = @import("../../../platform/theme/common/colorUtils.zig");
    const color_theme = @import("../../services/themes/common/colorThemeData.zig");
    var registry = color_utils.ColorRegistry.init(allocator);
    defer registry.deinit();
    const theme = try color_theme.ColorThemeData.createUnloadedTheme(allocator, &registry, "test-dark-find-render", &.{
        .{ "editor.background", "#1e1e1e" },
        .{ "editor.foreground", "#d4d4d4" },
        .{ "editor.findMatchBackground", "#9e6a03" },
        .{ "editor.findMatchHighlightBackground", "#ea5c0055" },
    });
    defer theme.deinit();
    const palette = theme_colors_mod.ThemeColors.init(theme);

    const view = try View.init(allocator, editor);
    defer view.deinit();
    view.setThemeColors(palette.interface());
    try view.setSearchHighlights(&[_]editorBrowser.Decoration{
        .{ .range = Range.init(1, 1, 1, 6), .kind = .current_find_match },
        .{ .range = Range.init(1, 7, 1, 11), .kind = .find_match },
    });
    try view.refresh();

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    const grid = view.surface.grid();
    const gutter = editor.gutterWidth();
    const normal_fg = grid.fg[grid.index(gutter, 1)];
    try std.testing.expectEqual(normal_fg, grid.fg[grid.index(gutter, 0)]);
    try std.testing.expectEqual(normal_fg, grid.fg[grid.index(gutter + 6, 0)]);
    try std.testing.expect(grid.fg[grid.index(gutter, 0)] != ui.cell.packColor(.{ .r = 0, .g = 0, .b = 0 }));
}

test "view: marker error ranges paint a curly underline" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var marker_service = MarkerService.init(allocator);
    defer marker_service.deinit();
    const marker_decorations = try MarkerDecorationsService.init(allocator, &marker_service);
    defer marker_decorations.deinit();

    const editor = try editor_all.createFromText(allocator, io, "{\"a\": 1}", "broken.json", 24, 4);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    editor.attachLanguageServices(null, &marker_service, marker_decorations);

    var resource = try markers_mod.Resource.fromUri(allocator, editor.model.uri());
    defer resource.deinit(allocator);
    try marker_service.changeOne("json", resource, &.{
        .{
            .message = "unexpected token",
            .severity = markers_mod.MarkerSeverity.Error,
            .start_line_number = 1,
            .start_column = 1,
            .end_line_number = 1,
            .end_column = 5,
        },
    }, null);

    const view = try View.init(allocator, editor);
    defer view.deinit();
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    const grid = view.surface.grid();
    const gutter = editor.gutterWidth();
    var col: usize = 0;
    while (col < 4) : (col += 1) {
        const attrs = grid.attrs[grid.index(gutter + col, 0)];
        try std.testing.expect((attrs & ui.cell.Attr.underline) != 0);
        try std.testing.expectEqual(ui.UnderlineStyle.curly, ui.cell.underlineStyleOf(attrs));
    }
    try std.testing.expect((grid.attrs[grid.index(gutter + 4, 0)] & ui.cell.Attr.underline) == 0);
}

test "view: hint ranges keep syntax foreground and color only the underline" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var marker_service = MarkerService.init(allocator);
    defer marker_service.deinit();
    const marker_decorations = try MarkerDecorationsService.init(allocator, &marker_service);
    defer marker_decorations.deinit();

    const editor = try editor_all.createFromText(allocator, io, "private byte[] _outBuffer = new byte[kBufferSize];", "CodecBase.cs", 80, 4);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    editor.attachLanguageServices(null, &marker_service, marker_decorations);

    var resource = try markers_mod.Resource.fromUri(allocator, editor.model.uri());
    defer resource.deinit(allocator);
    // Roslyn publishes a tagless Hint for the unused field. MarkerDecorations
    // shortens hints to two characters, like upstream, but only the squiggle
    // color changes; the identifier keeps its token foreground.
    try marker_service.changeOne("csharp", resource, &.{
        .{
            .message = "Private member is unused",
            .severity = markers_mod.MarkerSeverity.Hint,
            .start_line_number = 1,
            .start_column = 16,
            .end_line_number = 1,
            .end_column = 26,
        },
    }, null);

    const view = try View.init(allocator, editor);
    defer view.deinit();
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    const grid = view.surface.grid();
    const gutter = editor.gutterWidth();
    const token_fg = grid.fg[grid.index(gutter + 18, 0)];
    for (15..17) |col| {
        const index = grid.index(gutter + col, 0);
        try std.testing.expectEqual(token_fg, grid.fg[index]);
        try std.testing.expect((grid.attrs[index] & ui.cell.Attr.underline) != 0);
        try std.testing.expectEqual(ui.UnderlineStyle.dotted, ui.cell.underlineStyleOf(grid.attrs[index]));
        try std.testing.expectEqual(ui.cell.packColor(.{ .r = 138, .g = 138, .b = 138 }), grid.underline_fg[index]);
    }
    try std.testing.expect((grid.attrs[grid.index(gutter + 18, 0)] & ui.cell.Attr.underline) == 0);
}

test "View: block decorations paint a bordered range under the text" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(allocator, io, "one\ntwo\nthree\nfour", "test.txt", 40, 8);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    var options = ModelDecorationOptions.init("block", .AlwaysGrowsWhenTypingAtEdges);
    options.blockClassName = "movedModified";
    const deltas = [_]ModelDeltaDecoration{
        .{ .range = Range.init(2, 1, 3, 1), .options = &options },
    };
    const ids = try editor.model.deltaDecorations(&.{}, &deltas, 63);
    defer allocator.free(ids);

    const view = try View.init(allocator, editor);
    defer view.deinit();
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    try std.testing.expectEqual(@as(usize, 1), view.block_nodes.items.len);
    const node = view.block_nodes.items[0];
    try std.testing.expect(node.hasClass(editor_css.block_decorations.Class.block_decorations_block));
    const style = node.style();
    try std.testing.expect(style.border_color != null);
    try std.testing.expectEqual(@as(f64, 1), style.border.?.top.?);
    try std.testing.expectEqual(@as(f64, 1), style.border.?.left.?);
    try std.testing.expectEqual(@as(f64, 1), style.border.?.right.?);
    try std.testing.expectEqual(@as(f64, 1), style.border.?.bottom.?);

    const box = view.surface.box_tree.find(node) orelse return error.MissingBox;
    try std.testing.expectEqual(@as(f64, @floatFromInt(editor.gutterWidth())), box.rect.floatX());

    // The next frame updates the retained block node instead of recreating it.
    try view.refresh();
    try view.renderAnsi(&out.writer);
    try std.testing.expectEqual(node, view.block_nodes.items[0]);
    // Line 2 starts at view row 1 and the range covers two rows.
    try std.testing.expectEqual(@as(f64, 1), box.rect.floatY());
    try std.testing.expectEqual(@as(f64, 2), box.rect.floatH());
    try std.testing.expectEqual(@as(u8, 139), style.border_color.?.r);
    try std.testing.expectEqual(@as(u8, 139), style.border_color.?.g);
    try std.testing.expectEqual(@as(u8, 139), style.border_color.?.b);
}

test "View: glyph margin paints a themed glyph and reports the gutter target" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(allocator, io, "one\ntwo\nthree", "test.txt", 30, 6);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    var options = ModelDecorationOptions.init("glyph", .AlwaysGrowsWhenTypingAtEdges);
    options.glyphMarginClassName = "glyph-error";
    const deltas = [_]ModelDeltaDecoration{
        .{ .range = Range.init(2, 1, 2, 1), .options = &options },
    };
    const ids = try editor.model.deltaDecorations(&.{}, &deltas, 64);
    defer allocator.free(ids);

    const view = try View.init(allocator, editor);
    defer view.deinit();
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    try std.testing.expectEqual(@as(usize, 1), editor.gutterGlyphWidth());
    try std.testing.expectEqual(@as(usize, 7), editor.gutterWidth());
    const grid = view.surface.grid();
    try std.testing.expectEqual(@as(u32, 0x25CF), grid.cluster[grid.index(0, 1)]);
    try std.testing.expectEqual(ui.cell.packColor(.{ .r = 241, .g = 76, .b = 76 }), grid.fg[grid.index(0, 1)]);

    const target = try view.mouseTargetAt(0, 1);
    try std.testing.expectEqual(editorBrowser.MouseTargetType.gutter_glyph_margin, target.type);
}

test "View: glyph margin compacts multiple lanes" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(allocator, io, "one\ntwo\nthree", "test.txt", 30, 6);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    var left = ModelDecorationOptions.init("left-glyph", .AlwaysGrowsWhenTypingAtEdges);
    left.glyphMarginClassName = "glyph-error";
    left.glyphMargin = .{ .position = .Left, .persistLane = false };
    var right = ModelDecorationOptions.init("right-glyph", .AlwaysGrowsWhenTypingAtEdges);
    right.glyphMarginClassName = "glyph-warning";
    right.glyphMargin = .{ .position = .Right, .persistLane = false };
    var center = ModelDecorationOptions.init("center-glyph", .AlwaysGrowsWhenTypingAtEdges);
    center.glyphMarginClassName = "glyph-info";
    center.glyphMargin = .{ .position = .Center, .persistLane = false };
    const deltas = [_]ModelDeltaDecoration{
        .{ .range = Range.init(2, 1, 2, 1), .options = &left },
        .{ .range = Range.init(2, 1, 2, 1), .options = &right },
        .{ .range = Range.init(3, 1, 3, 1), .options = &center },
    };
    const ids = try editor.model.deltaDecorations(&.{}, &deltas, 65);
    defer allocator.free(ids);

    const view = try View.init(allocator, editor);
    defer view.deinit();
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    try std.testing.expectEqual(@as(usize, 2), editor.gutterGlyphWidth());
    const grid = view.surface.grid();
    try std.testing.expectEqual(@as(u32, 0x25CF), grid.cluster[grid.index(0, 1)]);
    try std.testing.expectEqual(@as(u32, 0x25B2), grid.cluster[grid.index(1, 1)]);
    // Line 3 only has the center lane, so compaction puts it in the first cell.
    try std.testing.expectEqual(@as(u32, 0x25CF), grid.cluster[grid.index(0, 2)]);
    try std.testing.expect(grid.cluster[grid.index(1, 2)] != 0x25CF);
}

test "View: glyph margin widgets win equal-z decorations and route mouse in model lanes" {
    const allocator = std.testing.allocator;
    const editor = try editor_all.createFromText(allocator, std.testing.io, "one long line one long line one long line\ntwo\nthree", "test.txt", 18, 12);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    var right = ModelDecorationOptions.init("right-glyph", .AlwaysGrowsWhenTypingAtEdges);
    right.glyphMarginClassName = "glyph-warning";
    right.glyphMargin = .{ .position = .Right, .persistLane = false };
    right.zIndex = 50;
    var left = ModelDecorationOptions.init("left-glyph", .AlwaysGrowsWhenTypingAtEdges);
    left.glyphMarginClassName = "glyph-error";
    left.glyphMargin = .{ .position = .Left, .persistLane = false };
    const ids = try editor.model.deltaDecorations(&.{}, &.{ .{ .range = Range.init(2, 1, 2, 1), .options = &right }, .{ .range = Range.init(2, 1, 2, 1), .options = &left } }, 65);
    defer allocator.free(ids);
    const Widget = struct {
        line: usize = 2,
        hits: usize = 0,
        fn id(_: *anyopaque) []const u8 {
            return "widget.test";
        }
        fn position(ptr: *anyopaque) editorBrowser.IGlyphMarginWidgetPosition {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            return .{ .range = Range.init(self.line, 1, self.line, 1), .lane = .Right, .zIndex = 50 };
        }
        fn presentation(_: *anyopaque) editorBrowser.IGlyphMarginWidget.Presentation {
            return .{ .codepoint = '→', .color = .{ .r = 200, .g = 200, .b = 200 }, .class_name = "widget-test", .tooltip = "Test action" };
        }
        fn mouse(ptr: *anyopaque, event: *ui.MouseEvent) !bool {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            if (event.button != .left) return false;
            if (event.kind == .up) self.hits += 1;
            return event.kind == .down or event.kind == .up;
        }
        fn interface(self: *@This()) editorBrowser.IGlyphMarginWidget {
            return .{ .context = self, .get_id = id, .get_position = position, .get_presentation = presentation, .handle_mouse = mouse };
        }
    };
    var widget: Widget = .{};
    const view = try View.init(allocator, editor);
    defer view.deinit();
    editor.setWordWrapOverride(.on);
    try view.terminal_view_host.addGlyphMarginWidget(widget.interface());
    defer view.terminal_view_host.removeGlyphMarginWidget("widget.test");
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);
    try std.testing.expectEqual(@as(usize, 2), editor.gutterGlyphWidth());
    const row = editor.visibleRowOfViewLine(editor.viewPositionOfModelPosition(.{ .lineNumber = 2, .column = 1 }).lineNumber).?;
    try std.testing.expect(row > 1);
    try std.testing.expectEqual(@as(u32, '→'), view.surface.grid().cluster[view.surface.grid().index(1, row)]);
    try std.testing.expectEqual(ui.Pointer.pointer, try view.pointerAt(1, row));
    var event: ui.MouseEvent = .{ .kind = .down, .button = .left, .x = 1, .y = row };
    try std.testing.expect(try view.dispatchMouse(&event));
    event.kind = .up;
    try std.testing.expect(try view.dispatchMouse(&event));
    try std.testing.expectEqual(@as(usize, 1), widget.hits);
    event.kind = .down;
    try std.testing.expect(try view.dispatchMouse(&event));
    event.kind = .up;
    event.x = editor.gutterWidth() + 1;
    _ = try view.dispatchMouse(&event);
    event.x = 1;
    _ = try view.dispatchMouse(&event);
    try std.testing.expectEqual(@as(usize, 1), widget.hits);
    widget.line = 3;
    view.terminal_view_host.layoutGlyphMarginWidget(widget.interface());
    try view.renderAnsi(&out.writer);
    try std.testing.expectEqual(@as(u32, 0x25B2), view.surface.grid().cluster[view.surface.grid().index(1, row)]);
    const next_row = editor.visibleRowOfViewLine(editor.viewPositionOfModelPosition(.{ .lineNumber = 3, .column = 1 }).lineNumber).?;
    try std.testing.expectEqual(@as(u32, '→'), view.surface.grid().cluster[view.surface.grid().index(0, next_row)]);
    view.terminal_view_host.removeGlyphMarginWidget("widget.test");
    try view.renderAnsi(&out.writer);
    try std.testing.expect(view.surface.grid().cluster[view.surface.grid().index(0, next_row)] != '→');
}

test "View: collapsed end-of-line markers paint an underline cell" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(allocator, io, "abc\n", "broken.js", 20, 4);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    var options = ModelDecorationOptions.init("squiggly-error", .AlwaysGrowsWhenTypingAtEdges);
    options.className = "squiggly-error";
    options.showIfCollapsed = true;
    const deltas = [_]ModelDeltaDecoration{
        // Just past the last character of a non-empty line.
        .{ .range = Range.init(1, 4, 1, 4), .options = &options },
        // An empty last line, the shape a missing-closing-brace diagnostic has.
        .{ .range = Range.init(2, 1, 2, 1), .options = &options },
    };
    const ids = try editor.model.deltaDecorations(&.{}, &deltas, 0);
    defer allocator.free(ids);

    const view = try View.init(allocator, editor);
    defer view.deinit();
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    const grid = view.surface.grid();
    const gutter = editor.gutterWidth();
    const past_text = grid.attrs[grid.index(gutter + 3, 0)];
    try std.testing.expect((past_text & ui.cell.Attr.underline) != 0);
    try std.testing.expectEqual(ui.UnderlineStyle.curly, ui.cell.underlineStyleOf(past_text));
    const empty_line = grid.attrs[grid.index(gutter, 1)];
    try std.testing.expect((empty_line & ui.cell.Attr.underline) != 0);
    try std.testing.expectEqual(ui.UnderlineStyle.curly, ui.cell.underlineStyleOf(empty_line));
}

test "View: init, paint and invalidate batch renders" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(allocator, io, "a\nb", "test.txt", 20, 5);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    const view = try View.init(allocator, editor);
    defer view.deinit();

    try std.testing.expectEqual(@as(usize, 0), view.renderCount());
    try view.paint();
    try std.testing.expectEqual(@as(usize, 1), view.renderCount());
    try view.paint();
    try std.testing.expectEqual(@as(usize, 1), view.renderCount());

    view.invalidate();
    try std.testing.expect(view.needsRender());
    try view.paint();
    try std.testing.expectEqual(@as(usize, 2), view.renderCount());
    try std.testing.expect(!view.needsRender());
}

test "View: has no terminal-only rebuild or resize method" {
    try std.testing.expect(!@hasDecl(View, "rebuild"));
    try std.testing.expect(!@hasDecl(View, "resize"));
    try std.testing.expect(@hasDecl(View, "render"));
}

test "View: viewport change resizes in place and retains chrome roots" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(allocator, io, "alpha\nbeta", "test.txt", 20, 6);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    const view = try View.init(allocator, editor);
    defer view.deinit();

    try view.paint();
    const root_before = view.root_node.?;
    const content_before = view.content_root.?;
    const gutter_before = view.gutter_root.?;
    const scrollbar_before = view.scrollbar_root.?;
    const status_before = view.status_root.?;

    editor.setViewport(30, 8);
    view.invalidate();
    try view.paint();

    try std.testing.expectEqual(@as(usize, 30), view.surface.document().cols);
    try std.testing.expectEqual(@as(usize, 8), view.surface.document().rows);
    try std.testing.expect(view.root_node.? == root_before);
    try std.testing.expect(view.content_root.? == content_before);
    try std.testing.expect(view.gutter_root.? == gutter_before);
    try std.testing.expect(view.scrollbar_root.? == scrollbar_before);
    try std.testing.expect(view.status_root.? == status_before);

    const row = try view.surface.grid().rowText(allocator, 0);
    defer allocator.free(row);
    try std.testing.expect(std.mem.indexOf(u8, row, "alpha") != null);
}

test "View: diff line backgrounds and filler rows composite over the dark theme" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(allocator, io, "one\ntwo\nthree", "test.txt", 40, 6);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    var insert_options = ModelDecorationOptions.init("line-insert", .AlwaysGrowsWhenTypingAtEdges);
    insert_options.className = "line-insert";
    insert_options.isWholeLine = true;
    var filler_options = ModelDecorationOptions.init("diff-filler", .AlwaysGrowsWhenTypingAtEdges);
    filler_options.className = "diff-filler";
    filler_options.isWholeLine = true;
    const deltas = [_]ModelDeltaDecoration{
        .{ .range = Range.init(1, 1, 1, 1), .options = &insert_options },
        .{ .range = Range.init(2, 1, 2, 1), .options = &filler_options },
    };
    const ids = try editor.model.deltaDecorations(&.{}, &deltas, 60);
    defer allocator.free(ids);

    const view = try View.init(allocator, editor);
    defer view.deinit();
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    const grid = view.surface.grid();
    const gutter = editor.gutterWidth();
    try std.testing.expectEqual(
        ui.cell.packColor(color(diff_insert_line_background)),
        grid.bg[grid.index(gutter, 0)],
    );
    try std.testing.expectEqual(
        ui.cell.packColor(color(diff_filler_background)),
        grid.bg[grid.index(gutter, 1)],
    );
    // The third row keeps the plain editor background (no value).
    try std.testing.expectEqual(@as(u32, 0), grid.bg[grid.index(gutter, 2)]);
    const color_utils = @import("../../../platform/theme/common/colorUtils.zig");
    const color_theme = @import("../../services/themes/common/colorThemeData.zig");
    var registry = color_utils.ColorRegistry.init(allocator);
    defer registry.deinit();
    const theme = try color_theme.ColorThemeData.createUnloadedTheme(allocator, &registry, "diff-custom", &.{
        .{ "editor.background", "#ffffff" },
        .{ "diffEditor.insertedLineBackground", "#123456" },
        .{ "diffEditor.diagonalFill", "#abcdef" },
    });
    defer theme.deinit();
    const palette = theme_colors_mod.ThemeColors.init(theme);
    view.setThemeColors(palette.interface());
    try view.renderAnsi(&out.writer);
    const themed_grid = view.surface.grid();
    try std.testing.expectEqual(ui.cell.packColor(color(.{ 0x12, 0x34, 0x56 })), themed_grid.bg[themed_grid.index(gutter, 0)]);
    try std.testing.expectEqual(ui.cell.packColor(color(.{ 0xab, 0xcd, 0xef })), themed_grid.bg[themed_grid.index(gutter, 1)]);
}

test "View: extension-authored translucent background preserves text and clears with range" {
    const allocator = std.testing.allocator;
    const editor = try editor_all.createFromText(allocator, std.testing.io, "abcd\nsecond", "test.go", 20, 4);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    try editor.setCursorPosition(Position.init(2, 1));
    var options = ModelDecorationOptions.init("extension coverage", .NeverGrowsWhenTypingAtEdges);
    options.className = "extension-coverage";
    options.terminal_background = .{ .r = 64, .g = 128, .b = 128, .a = 0.5 };
    const ids = try editor.model.deltaDecorations(&.{}, &.{.{ .range = Range.init(1, 2, 1, 4), .options = &options }}, 60);
    defer allocator.free(ids);
    const view = try View.init(allocator, editor);
    defer view.deinit();
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);
    const grid = view.surface.grid();
    const gutter = editor.gutterWidth();
    const tint = ui.cell.packColor(color(.{ 47, 79, 79 }));
    try std.testing.expectEqual(tint, grid.bg[grid.index(gutter + 1, 0)]);
    try std.testing.expectEqual(tint, grid.bg[grid.index(gutter + 2, 0)]);
    try std.testing.expectEqual(@as(u32, 0), grid.bg[grid.index(gutter + 3, 0)]);
    const row = try grid.rowText(allocator, 0);
    defer allocator.free(row);
    try std.testing.expect(std.mem.indexOf(u8, row, "abcd") != null);
    const removed = try editor.model.deltaDecorations(ids, &.{}, 60);
    defer allocator.free(removed);
    try view.renderAnsi(&out.writer);
    const after = view.surface.grid();
    try std.testing.expectEqual(@as(u32, 0), after.bg[after.index(gutter + 1, 0)]);
}

test "View: char-insert and char-delete inline classes paint cell backgrounds" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(allocator, io, "abcd\nsecond", "test.txt", 20, 4);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    var options = ModelDecorationOptions.init("char-insert", .AlwaysGrowsWhenTypingAtEdges);
    options.className = "char-insert";
    options.inlineClassName = "char-insert";
    const deltas = [_]ModelDeltaDecoration{
        .{ .range = Range.init(1, 2, 1, 3), .options = &options },
    };
    const ids = try editor.model.deltaDecorations(&.{}, &deltas, 61);
    defer allocator.free(ids);

    const view = try View.init(allocator, editor);
    defer view.deinit();
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    const grid = view.surface.grid();
    const gutter = editor.gutterWidth();
    try std.testing.expectEqual(
        ui.cell.packColor(color(diff_insert_char_background)),
        grid.bg[grid.index(gutter + 1, 0)],
    );
    // The neighbouring character keeps the plain background (the current line
    // itself carries the cursor-line highlight).
    try std.testing.expectEqual(@as(u32, 0), grid.bg[grid.index(gutter, 1)]);
}

test "View: char-insert fills the rest of a continuing row but not the final row" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(allocator, io, "abcd\nsecond", "test.txt", 20, 4);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    var options = @import("../../../editor/browser/widget/diffEditor/registrations.contribution.zig").diffAddDecoration;
    const deltas = [_]ModelDeltaDecoration{.{ .range = Range.init(1, 2, 2, 3), .options = &options }};
    const ids = try editor.model.deltaDecorations(&.{}, &deltas, 61);
    defer allocator.free(ids);
    const view = try View.init(allocator, editor);
    defer view.deinit();
    try view.paint();
    const grid = view.surface.grid();
    const gutter = editor.gutterWidth();
    const expected = ui.cell.packColor(color(diff_insert_char_background));
    try std.testing.expectEqual(expected, grid.bg[grid.index(gutter + 1, 0)]);
    try std.testing.expectEqual(expected, grid.bg[grid.index(gutter + 8, 0)]);
    try std.testing.expect(grid.bg[grid.index(gutter, 0)] != expected);
    try std.testing.expectEqual(expected, grid.bg[grid.index(gutter + 1, 1)]);
    try std.testing.expect(grid.bg[grid.index(gutter + 3, 1)] != expected);
    try std.testing.expect(grid.bg[grid.index(gutter + 8, 1)] != expected);
}

test "View: quick-diff gutter marker" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(allocator, io, "one\ntwo\nthree\nfour\nfive", "test.txt", 40, 7);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    editor.setLineDecorationsWidth(1);

    var options = ModelDecorationOptions.init("dirty-diff-added", .AlwaysGrowsWhenTypingAtEdges);
    options.linesDecorationsClassName = "dirty-diff-glyph dirty-diff-added primary";
    options.isWholeLine = true;
    var modified = options;
    modified.linesDecorationsClassName = "dirty-diff-glyph dirty-diff-modified primary pattern";
    var deleted = options;
    deleted.linesDecorationsClassName = "dirty-diff-glyph dirty-diff-deleted primary";
    deleted.isWholeLine = false;
    const deltas = [_]ModelDeltaDecoration{
        .{ .range = Range.init(2, 1, 3, 1), .options = &options },
        .{ .range = Range.init(4, 1, 4, 1), .options = &modified },
        .{ .range = Range.init(5, 5, 5, 5), .options = &deleted },
    };
    const ids = try editor.model.deltaDecorations(&.{}, &deltas, 62);
    defer allocator.free(ids);

    const view = try View.init(allocator, editor);
    defer view.deinit();
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    const grid = view.surface.grid();
    try std.testing.expectEqual(@as(usize, 7), editor.gutterWidth());
    try std.testing.expectEqual(@as(usize, 5), editor.foldCellColumn());
    try std.testing.expectEqual(@as(usize, 6), editor.quickDiffCellColumn());
    const col = editor.quickDiffCellColumn();
    try std.testing.expect(grid.cluster[grid.index(col, 0)] != '▌');
    for (1..4) |row| {
        try std.testing.expectEqual(@as(u32, '▌'), grid.cluster[grid.index(col, row)]);
    }
    try std.testing.expect(grid.fg[grid.index(col, 2)] != grid.fg[grid.index(col, 3)]);
    try std.testing.expectEqual(@as(u32, '▸'), grid.cluster[grid.index(col, 4)]);
    const row1 = try rowText(view, allocator, 1);
    defer allocator.free(row1);
    // The number and fold cells still line up before the marker cell.
    try std.testing.expect(std.mem.indexOf(u8, row1, "2") != null);
}

test "View: fold control sits before the quick-diff cell" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(
        allocator,
        io,
        "class A {\n  void f() {\n    x();\n  }\n}",
        "test.zig",
        40,
        8,
    );
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    editor.setLineDecorationsWidth(1);
    const view = try View.init(allocator, editor);
    defer view.deinit();
    editor.refreshFoldingIfDirty();

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    const grid = view.surface.grid();
    var hover = testMouse(.move, editor.foldCellColumn(), 0);
    _ = try view.dispatchMouse(&hover);
    try view.refresh();
    try view.renderAnsi(&out.writer);
    try std.testing.expectEqual(@as(u32, '▾'), grid.cluster[grid.index(editor.foldCellColumn(), 0)]);
    var down = testMouse(.down, editor.foldCellColumn(), 0);
    try std.testing.expect(try view.dispatchMouse(&down));
    try std.testing.expectEqual(@as(usize, 2), editor.viewLineCount());

    // Clicking the quick-diff marker cell does not toggle the fold.
    var marker_click = testMouse(.down, editor.quickDiffCellColumn(), 0);
    _ = try view.dispatchMouse(&marker_click);
    try std.testing.expectEqual(@as(usize, 2), editor.viewLineCount());
}

test "View: gutter-only line highlight paints the margin" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(allocator, io, "one\ntwo", "test.txt", 30, 4);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    const view = try View.init(allocator, editor);
    defer view.deinit();

    view.terminal_view_host.options.set(.renderLineHighlight, .gutter);
    const option_count = @typeInfo(editor_options.EditorOption).@"enum".field_names.len;
    var changed: [option_count]bool = @splat(false);
    changed[@backingInt(editor_options.EditorOption.renderLineHighlight)] = true;
    const event = view_events.ViewConfigurationChangedEvent.init(
        editor_options.ConfigurationChangedEvent.init(&changed),
    );
    view.terminal_view_host.editor.emitViewEvent(.{ .ViewConfigurationChanged = event });

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    try std.testing.expect(view.terminal_view_host.currentLineMargin().renderedLine(1).?.in_margin);
    const grid = view.surface.grid();
    try std.testing.expectEqual(ui.cell.packColor(.{ .r = 40, .g = 40, .b = 40 }), grid.bg[grid.index(0, 0)]);
    try std.testing.expect(grid.bg[grid.index(editor.gutterWidth(), 0)] != ui.cell.packColor(.{ .r = 40, .g = 40, .b = 40 }));
}

test "View: margin decorations paint the gutter row" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(allocator, io, "one\ntwo\nthree", "test.txt", 30, 6);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    var options = ModelDecorationOptions.init("insert-margin", .AlwaysGrowsWhenTypingAtEdges);
    options.marginClassName = "gutter-insert";
    const deltas = [_]ModelDeltaDecoration{
        .{ .range = Range.init(2, 1, 2, 1), .options = &options },
    };
    const ids = try editor.model.deltaDecorations(&.{}, &deltas, 66);
    defer allocator.free(ids);

    const view = try View.init(allocator, editor);
    defer view.deinit();
    view.terminal_view_host.viewRef().marginPart().setTheme(.{ .diff_inserted_background = .{ .r = 72, .g = 126, .b = 2 } });
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    const grid = view.surface.grid();
    try std.testing.expectEqual(
        ui.cell.packColor(.{ .r = 72, .g = 126, .b = 2 }),
        grid.bg[grid.index(0, 1)],
    );
}

test "View: line decoration classes paint the marker cell" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(allocator, io, "one\ntwo\nthree", "test.txt", 30, 6);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    var options = ModelDecorationOptions.init("insert-line", .AlwaysGrowsWhenTypingAtEdges);
    options.linesDecorationsClassName = "insert-sign";
    const deltas = [_]ModelDeltaDecoration{
        .{ .range = Range.init(2, 1, 2, 1), .options = &options },
    };
    const ids = try editor.model.deltaDecorations(&.{}, &deltas, 67);
    defer allocator.free(ids);

    const view = try View.init(allocator, editor);
    defer view.deinit();
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    const grid = view.surface.grid();
    try std.testing.expectEqual(@as(usize, 1), editor.lineDecorationsWidth());
    try std.testing.expectEqual(@as(u32, '+'), grid.cluster[grid.index(editor.gutterWidth() - 1, 1)]);
    try std.testing.expectEqual(ui.cell.packColor(.{ .r = 72, .g = 126, .b = 2 }), grid.fg[grid.index(editor.gutterWidth() - 1, 1)]);

    const removed = try editor.model.deltaDecorations(ids, &.{}, 68);
    defer allocator.free(removed);
    view.invalidate();
    try view.renderAnsi(&out.writer);
    try std.testing.expectEqual(@as(usize, 0), editor.lineDecorationsWidth());
}

test "View: focus-only line highlight follows forwarded focus" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(allocator, io, "one\ntwo", "test.txt", 30, 4);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    const view = try View.init(allocator, editor);
    defer view.deinit();

    view.terminal_view_host.options.set(.renderLineHighlight, .line);
    view.terminal_view_host.options.set(.renderLineHighlightOnlyWhenFocus, true);
    const option_count = @typeInfo(editor_options.EditorOption).@"enum".field_names.len;
    var changed: [option_count]bool = @splat(false);
    changed[@backingInt(editor_options.EditorOption.renderLineHighlight)] = true;
    changed[@backingInt(editor_options.EditorOption.renderLineHighlightOnlyWhenFocus)] = true;
    const event = view_events.ViewConfigurationChangedEvent.init(
        editor_options.ConfigurationChangedEvent.init(&changed),
    );
    view.terminal_view_host.editor.emitViewEvent(.{ .ViewConfigurationChanged = event });

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);
    try std.testing.expect(view.surface.grid().bg[view.surface.grid().index(editor.gutterWidth(), 0)] !=
        ui.cell.packColor(color(current_line_background)));

    _ = view.setFocused(true);
    try view.renderAnsi(&out.writer);
    try std.testing.expectEqual(
        ui.cell.packColor(color(current_line_background)),
        view.surface.grid().bg[view.surface.grid().index(editor.gutterWidth(), 0)],
    );

    _ = view.setFocused(false);
    try view.renderAnsi(&out.writer);
    try std.testing.expect(view.surface.grid().bg[view.surface.grid().index(editor.gutterWidth(), 0)] !=
        ui.cell.packColor(color(current_line_background)));
}

test "View: rulers paint a guide column" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(allocator, io, "one\ntwo", "test.txt", 40, 4);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    const view = try View.init(allocator, editor);
    defer view.deinit();

    view.terminal_view_host.options.set(.rulers, &.{
        .{ .column = 10, .color = null },
    });

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    const grid = view.surface.grid();
    const col = editor.gutterWidth() + 10 - 1;
    try std.testing.expectEqual(@as(u32, 0x2502), grid.cluster[grid.index(col, 0)]);
}

test "View: scroll decoration shadows the first row" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(allocator, io, "0\n1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n11", "test.txt", 30, 4);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    const view = try View.init(allocator, editor);
    defer view.deinit();

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);
    const shadow = ui.cell.packColor(.{ .r = 0, .g = 0, .b = 0 });
    try std.testing.expect(view.surface.grid().bg[view.surface.grid().index(editor.gutterWidth(), 0)] != shadow);

    _ = editor.scrollViewLines(3);
    view.invalidate();
    try view.renderAnsi(&out.writer);
    try std.testing.expectEqual(shadow, view.surface.grid().bg[view.surface.grid().index(editor.gutterWidth(), 0)]);
}

test "View: glyph hover contribution renders all lane messages and line number messages after the shared deadline" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(allocator, io, "one\ntwo\nthree\nfour\nfive\nsix\nseven", "test.txt", 40, 6);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    var options = ModelDecorationOptions.init("glyph-tip", .AlwaysGrowsWhenTypingAtEdges);
    options.glyphMarginClassName = "glyph-error";
    options.glyphMarginHoverMessage = &.{ "glyph message", "**second row**" };
    options.lineNumberHoverMessage = &.{"line number message"};
    const ids = try editor.model.deltaDecorations(&.{}, &.{.{ .range = Range.init(1, 1, 1, 1), .options = &options }}, 69);
    defer allocator.free(ids);
    const handle = try View.createHandle(allocator, editor);
    const view = View.nativeView(handle);
    defer view.deinit();
    var registry = @import("../../../platform/theme/common/colorUtils.zig").ColorRegistry.init(allocator);
    defer registry.deinit();
    const theme = try @import("../../services/themes/common/colorThemeData.zig").ColorThemeData.createUnloadedTheme(allocator, &registry, "hover-theme", &.{
        .{ "editorHoverWidget.background", "#123456" },
        .{ "editorHoverWidget.foreground", "#abcdef" },
    });
    defer theme.deinit();
    const palette = theme_colors_mod.ThemeColors.init(theme);
    view.setThemeColors(palette.interface());
    const Binding = @import("../../../editor/browser/widget/codeEditor/terminalEditorView.zig").ViewBinding;
    try Binding.setView(editor, handle);
    defer Binding.setView(editor, null) catch {};
    const controller = editor.getContribution(@import("../../../editor/contrib/hover/browser/glyphHoverController.zig").GlyphHoverController) orelse return error.MissingGlyphHoverController;
    controller.applySettings(.{ .delay = 4 });
    controller.setTheme(theme_colors_mod.ThemeColors.hoverTheme(&palette), null);
    var queue: @import("../../../base/common/windowDispatch.zig").Queue = .{ .io = io };
    controller.attachWindow(&queue);
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);
    const target = try view.mouseTargetAt(0, 0);
    try std.testing.expectEqual(editorBrowser.MouseTargetType.gutter_glyph_margin, target.type);
    try std.testing.expectEqual(@as(?@import("../../../editor/common/model.zig").GlyphMarginLane, .Center), target.detail.?.glyph_margin.glyphMarginLane);
    controller.onMouseMove(.{ .target = target, .x = 0, .y = 0 });
    const widget = controller.widget.?;
    try std.testing.expect(!widget.visible);
    for (0..4) |_| {
        if (widget.timer.pending) |pending| _ = queue.dispatch(pending.deadline_ms);
    }
    try std.testing.expect(widget.visible);
    try view.renderAnsi(&out.writer);
    var found = false;
    var second = false;
    var themed = false;
    for (0..view.surface.grid().rows) |row| {
        const text = try view.surface.grid().rowText(allocator, row);
        defer allocator.free(text);
        if (std.mem.indexOf(u8, text, "glyph message")) |_| {
            found = true;
            const grid = view.surface.grid();
            for (0..grid.cols) |col| {
                const index = grid.index(col, row);
                if (grid.bg[index] == ui.cell.packColor(.{ .r = 0x12, .g = 0x34, .b = 0x56 }) and grid.fg[index] == ui.cell.packColor(.{ .r = 0xab, .g = 0xcd, .b = 0xef })) themed = true;
            }
        }
        second = second or std.mem.indexOf(u8, text, "second row") != null;
    }
    if (!found or !second) {
        std.debug.print("glyph hover geometry {d}x{d}, {d} content rows, {d} visible rows, {d} messages\n", .{ widget.width_cells, widget.height_cells, widget.content_rows, widget.visible_rows, widget.contents.len });
        for (0..view.surface.grid().rows) |row| {
            const text = try view.surface.grid().rowText(allocator, row);
            defer allocator.free(text);
            std.debug.print("{s}\n", .{text});
        }
    }
    try std.testing.expect(found and second and themed);
    controller.hideGlyphHover();
    const line_target = try view.mouseTargetAt(editor.gutterGlyphWidth(), 0);
    try std.testing.expectEqual(editorBrowser.MouseTargetType.gutter_line_numbers, line_target.type);
    controller.onMouseMove(.{ .target = line_target, .x = editor.gutterGlyphWidth(), .y = 0 });
    for (0..4) |_| {
        if (widget.timer.pending) |pending| _ = queue.dispatch(pending.deadline_ms);
    }
    try std.testing.expect(widget.visible);
    try view.renderAnsi(&out.writer);
    try std.testing.expectEqual(editor.gutterGlyphWidth() + editor.gutterNumberWidth(), widget.left);
    _ = editor.scrollViewLines(2);
    try std.testing.expect(!widget.visible);
}

test "View: top inset reserves rows above the text" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(allocator, io, "one\ntwo", "test.txt", 30, 4);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    const view = try View.init(allocator, editor);
    defer view.deinit();
    view.setTopInset(1);
    // The view and editor inset owners stay synchronized (T5).
    try std.testing.expectEqual(@as(usize, 1), editor.top_inset_rows);
    try std.testing.expectEqual(@as(usize, 1), view.top_inset_rows);

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    const grid = view.surface.grid();
    try std.testing.expectEqual(@as(u32, 0), grid.cluster[grid.index(editor.gutterWidth() + 1, 0)]);
    try std.testing.expectEqual(@as(u32, 'o'), grid.cluster[grid.index(editor.gutterWidth(), 1)]);
    const zone_target = try view.mouseTargetAt(editor.gutterWidth() + 1, 0);
    try std.testing.expectEqual(editorBrowser.MouseTargetType.content_empty, zone_target.type);
    const text_target = try view.mouseTargetAt(editor.gutterWidth() + 1, 1);
    try std.testing.expectEqual(editorBrowser.MouseTargetType.content_text, text_target.type);
}

test "View: fallback status row right-aligns the right text" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(allocator, io, "one", "test.txt", 20, 3);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    const view = try View.init(allocator, editor);
    defer view.deinit();
    view.setStatusText("left", "R");
    try view.setStatusBarVisible(true);
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    const grid = view.surface.grid();
    const row = view.surface.grid().rows - 1;
    try std.testing.expectEqual(@as(u32, 'R'), grid.cluster[grid.index(editor.screen_width - 1, row)]);

    const bar = view.status_root.?;
    const widgets = view.content_widgets_root.?;
    const height = editor.textHeight();
    try view.setStatusBarVisible(false);
    try view.paint();
    try std.testing.expectEqual(height + 1, editor.textHeight());
    try std.testing.expectEqual(widgets, view.content_widgets_root.?);
    try std.testing.expectEqual(bar, view.status_root.?);
    try std.testing.expect(view.surface.grid().cluster[grid.index(editor.screen_width - 1, row)] != 'R');
    try view.setStatusBarVisible(true);
    try view.paint();
    try std.testing.expectEqual(height, editor.textHeight());
    try std.testing.expectEqual(bar, view.status_root.?);
    try std.testing.expectEqual(@as(u32, 'R'), view.surface.grid().cluster[grid.index(editor.screen_width - 1, row)]);
}

test "View: bracket colorization follows a line insertion above the pair" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var catalog = try @import("../../services/language/common/languageCatalog.zig").WorkbenchLanguageCatalog.create(allocator, io);
    defer catalog.deinit();
    const editor = try editor_all.createFromTextWithLanguageCatalog(allocator, io, "plain\n[ ]\nplain", "test.zig", 30, 6, catalog.interface());
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    @import("../../services/textMate/browser/textMateTokenizationFeature.zig").ensureTokenizer(io, "zig");
    try editor.setLanguage("zig");
    try editor.setCursorPosition(Position.init(1, 1));

    const view = try View.init(allocator, editor);
    defer view.deinit();
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    const gutter = editor.gutterWidth();
    const level0 = dark_bracket_highlight_colors[0];
    var grid = view.surface.grid();
    var open = ui.cell.unpackColor(grid.fg[grid.index(gutter, 1)]);
    try std.testing.expectEqual(level0[0], open.r);

    // A new line above the pair shifts it down; the colorization has to follow
    // the reused AST node instead of staying on its pre-edit row.
    try editor.typeCharacter("\n");
    try view.refresh();
    try view.renderAnsi(&out.writer);
    grid = view.surface.grid();
    const plain = ui.cell.unpackColor(grid.fg[grid.index(gutter, 1)]);
    try std.testing.expect(!(plain.r == level0[0] and plain.g == level0[1] and plain.b == level0[2]));
    open = ui.cell.unpackColor(grid.fg[grid.index(gutter, 2)]);
    try std.testing.expectEqual(level0[0], open.r);
    try std.testing.expectEqual(level0[1], open.g);
    try std.testing.expectEqual(level0[2], open.b);
}

test "View: ghost text starts at the caret, clips at the edge and leaves the buffer intact" {
    const allocator = std.testing.allocator;
    const editor = try editor_all.createFromText(allocator, std.testing.io, "éx", "test.txt", 30, 7);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    const view = try View.init(allocator, editor);
    defer view.deinit();
    try editor.setCursorPosition(Position.init(1, 4));
    var out = std.Io.Writer.Allocating.init(allocator);
    defer out.deinit();
    try std.testing.expect(try view.ghost_text.show(Range.init(1, 1, 1, 4), "éxabcdefg"));
    try view.refresh();
    try view.renderAnsi(&out.writer);
    const grid = view.surface.grid();
    const row = try grid.rowText(allocator, 0);
    defer allocator.free(row);
    try std.testing.expect(std.mem.indexOf(u8, row, "éxabcdefg") != null);
    var line = try editor.model.getLineContent(1);
    defer line.deinit();
    try std.testing.expectEqualStrings("éx", line.items);
    view.ghost_text.clear();
    try std.testing.expect(!try view.ghost_text.accept());
}

test "View: ghost text syntax highlighting tokenizes injected line and additional lines" {
    @import("../../services/textMate/browser/textMateTokenizationFeature.zig").ensureTokenizer(std.testing.io, "zig");
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var catalog = try @import("../../services/language/common/languageCatalog.zig").WorkbenchLanguageCatalog.create(allocator, io);
    defer catalog.deinit();
    const editor = try editor_all.createFromTextWithLanguageCatalog(allocator, io, "const x = ", "test.zig", 40, 6, catalog.interface());
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    try editor.setLanguage("zig");
    const view = try View.init(allocator, editor);
    defer view.deinit();
    try editor.setCursorPosition(Position.init(1, 11));

    const enabled = editor.contribution_options.inline_suggest_syntax_highlighting_enabled;
    try std.testing.expect(enabled);
    try std.testing.expect(try view.ghost_text.show(Range.init(1, 1, 1, 11), "const x = \"hi\";"));
    const injected = view.ghost_text.injected_tokens orelse return error.MissingInjectedTokens;
    try std.testing.expect(injected.len >= 2);
    var has_string = false;
    for (injected) |token| {
        if (token.metadata.tokenType == .String) has_string = true;
    }
    try std.testing.expect(has_string);
    var found_syntax_class = false;
    for (view.ghost_text.decoration_options) |maybe| {
        if (maybe) |options| {
            if (options.after) |after| {
                try std.testing.expect(after.tokens != null);
                try std.testing.expect(std.mem.indexOf(u8, after.inlineClassName.?, "syntax-highlighted") != null);
                found_syntax_class = true;
            }
        }
    }
    try std.testing.expect(found_syntax_class);
    var out = std.Io.Writer.Allocating.init(allocator);
    defer out.deinit();
    try view.refresh();
    try view.renderAnsi(&out.writer);
    const gutter = editor.gutterWidth();
    const highlighted_fg = view.surface.grid().fg[view.surface.grid().index(gutter + 11, 0)];
    try std.testing.expectEqual(@as(u32, 'h'), view.surface.grid().cluster[view.surface.grid().index(gutter + 11, 0)]);

    // Disabling editor.inlineSuggest.syntaxHighlightingEnabled falls back to
    // the single ghost color and removes the syntax-highlighted class.
    view.ghost_text.clear();
    editor.contribution_options.inline_suggest_syntax_highlighting_enabled = false;
    try std.testing.expect(try view.ghost_text.show(Range.init(1, 1, 1, 11), "const x = \"hi\";"));
    try std.testing.expect(view.ghost_text.injected_tokens == null);
    for (view.ghost_text.decoration_options) |maybe| {
        if (maybe) |options| {
            if (options.after) |after| {
                try std.testing.expect(after.tokens == null);
                try std.testing.expectEqualStrings("ghost-text-decoration", after.inlineClassName.?);
            }
        }
    }
    try view.refresh();
    try view.renderAnsi(&out.writer);
    const plain_fg = view.surface.grid().fg[view.surface.grid().index(gutter + 11, 0)];
    try std.testing.expectEqual(ui.cell.packColor(view.ghost_text.foreground), plain_fg);
    try std.testing.expect(highlighted_fg != plain_fg);

    // Additional ghost lines are tokenized independently and rendered as
    // styled runs in the view zone.
    view.ghost_text.clear();
    editor.contribution_options.inline_suggest_syntax_highlighting_enabled = true;
    try std.testing.expect(try view.ghost_text.show(Range.init(1, 1, 1, 11), "const x = f(a,\n\"hi\",\n1)"));
    try std.testing.expect(view.ghost_text.additional_token_lines.len == 2);
    try std.testing.expect(view.ghost_text.additional_token_lines[0].tokens.len >= 1);
    try std.testing.expect(view.ghost_text.additional_token_lines[1].tokens.len >= 1);
    try view.refresh();
    try view.renderAnsi(&out.writer);
    const zone_row = try rowText(view, allocator, 1);
    defer allocator.free(zone_row);
    try std.testing.expect(std.mem.indexOf(u8, zone_row, "\"hi\"") != null);
    view.ghost_text.clear();
}

test "View: multi-line ghost text uses an additional-lines view zone" {
    const allocator = std.testing.allocator;
    const editor = try editor_all.createFromText(allocator, std.testing.io, "f()", "test.py", 40, 8);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    const view = try View.init(allocator, editor);
    defer view.deinit();
    try editor.setCursorPosition(Position.init(1, 3));
    try std.testing.expect(try view.ghost_text.show(Range.init(1, 1, 1, 4), "f(a,\nb,\nc)"));
    try view.refresh();
    var out = std.Io.Writer.Allocating.init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);
    const grid = view.surface.grid();
    const row0 = try grid.rowText(allocator, 0);
    defer allocator.free(row0);
    try std.testing.expect(std.mem.indexOf(u8, row0, "f(a,)") != null);
    const row1 = try grid.rowText(allocator, 1);
    defer allocator.free(row1);
    try std.testing.expect(std.mem.indexOf(u8, row1, "b,") != null);
    view.ghost_text.clear();
}

test "View: accepting inline completion does not scroll for a wider line" {
    const allocator = std.testing.allocator;
    const editor = try editor_all.createFromText(
        allocator,
        std.testing.io,
        "abc\nthis line is much wider than the editor viewport\nlast",
        "test.txt",
        40,
        6,
    );
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    editor.setWordWrapOptions(.off, 80, .Same, false);
    const view = try View.init(allocator, editor);
    defer view.deinit();
    try editor.setCursorPosition(Position.init(1, 4));

    var proposed: [30]u8 = undefined;
    @memcpy(proposed[0..3], "abc");
    @memset(proposed[3..], 'd');
    try std.testing.expect(try view.ghost_text.show(Range.init(1, 1, 1, 4), &proposed));
    var out = std.Io.Writer.Allocating.init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);
    try std.testing.expect(editor.maxScrollLeft() > 0);
    try std.testing.expectEqual(@as(usize, 0), editor.scrollLeft());

    // The ghost decoration must be removed before the edit triggers cursor
    // reveal; otherwise the injected and inserted text are both counted and
    // the view scrolls to the wider line's maximum horizontal offset.
    try std.testing.expect(try view.ghost_text.accept());
    try view.renderAnsi(&out.writer);
    var line = try editor.model.getLineContent(1);
    defer line.deinit();
    try std.testing.expectEqualStrings(&proposed, line.items);
    try std.testing.expectEqual(@as(usize, 0), editor.scrollLeft());
}

test "View: inline completion displays the projected suffix and accepts the provider range" {
    const allocator = std.testing.allocator;
    const editor = try editor_all.createFromText(allocator, std.testing.io, "f() + 1", "test.py", 42, 8);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    const view = try View.init(allocator, editor);
    defer view.deinit();
    try editor.setCursorPosition(Position.init(1, 3));
    try std.testing.expect(try view.ghost_text.show(Range.init(1, 1, 1, 4), "f(value)"));
    try view.refresh();
    var out = std.Io.Writer.Allocating.init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);
    const grid = view.surface.grid();
    const row = try grid.rowText(allocator, 0);
    defer allocator.free(row);
    try std.testing.expect(std.mem.indexOf(u8, row, "f(value) + 1") != null);
    try std.testing.expect(try view.ghost_text.accept());
    const value = try editor.model.getLineContent(1);
    defer value.deinit();
    try std.testing.expectEqualStrings("f(value) + 1", value.items);
}

test "View: inline edit shows its target range, jumps there and accepts the full proposal" {
    const allocator = std.testing.allocator;
    const editor = try editor_all.createFromText(allocator, std.testing.io, "one two", "test.txt", 30, 4);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    const view = try View.init(allocator, editor);
    defer view.deinit();
    try editor.setCursorPosition(Position.init(1, 1));
    try std.testing.expect(try view.ghost_text.showEdit(Range.init(1, 5, 1, 8), "three"));
    try std.testing.expect(view.ghost_text.isVisible());
    try std.testing.expect(view.ghost_text.mode == .edit);
    try view.refresh();
    const entries = view.terminal_view_host.viewRef().contentWidgets().entries.items;
    try std.testing.expectEqual(@as(usize, 1), entries.len);
    // The edit is anchored at the target range, not at the cursor.
    try std.testing.expectEqual(@as(usize, 0), entries[0].top);
    try std.testing.expectEqual(editor.gutterWidth() + 4, entries[0].left);

    try std.testing.expect(try view.ghost_text.jump());
    try std.testing.expectEqual(@as(usize, 5), editor.modelCursorPosition().column);
    try std.testing.expect(try view.ghost_text.accept());
    var line = try editor.model.getLineContent(1);
    defer line.deinit();
    try std.testing.expectEqualStrings("one three", line.items);
}

test "View: embedded editor releases its mounted document before view-zone clipping and reset" {
    const a = std.testing.allocator;
    var surface = try ui.Window.init(a, .{ .cols = 60, .rows = 5 });
    defer surface.deinit();
    const doc = surface.document();
    doc.setRoot(try doc.createElement(.div));
    const parent_editor = try editor_all.createFromText(a, std.testing.io, "one\ntwo\nthree\nfour\nfive\nsix\nseven\neight\nnine\nten\neleven\ntwelve", "parent.txt", 60, 5);
    defer {
        parent_editor.deinit();
        a.destroy(parent_editor);
    }
    const parent = try View.init(a, parent_editor);
    defer parent.deinit();
    const child_editor = try editor_all.createFromText(a, std.testing.io, "embedded content", "child.txt", 40, 2);
    defer {
        child_editor.deinit();
        a.destroy(child_editor);
    }
    const child = try View.init(a, child_editor);
    defer child.deinit();
    const State = struct {
        parent: *View,
        child: *View,
        removed: usize = 0,
        id: ?[]const u8 = null,
        fn build(context: ?*anyopaque, zone_doc: *ui.Document, info: editorBrowser.IViewZone.RenderInfo) !*ui.Node {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            const root = try zone_doc.createElement(.div);
            try root.setStyle(.{ .width = .{ .percent = 100 }, .height = .{ .percent = 100 } });
            const mount = self.parent.surfaceContext();
            self.child.editor.setViewport(info.width, info.height);
            try self.child.mountInto(root, mount.x + info.left, mount.y + @as(usize, @intFromFloat(@max(0, info.viewport_top))), 0);
            try self.child.paint();
            return root;
        }
        fn beforeRemove(context: ?*anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            self.removed += 1;
            self.child.unmountSurface();
        }
        fn add(self: *@This(), accessor: editorBrowser.IViewZoneChangeAccessor) !void {
            self.id = try accessor.addZone(.{ .after_line_number = 1, .height_in_lines = 2, .context = self, .build = build, .on_before_node_removed = beforeRemove });
        }
        fn remove(self: *@This(), accessor: editorBrowser.IViewZoneChangeAccessor) !void {
            if (self.id) |id| try accessor.removeZone(id);
            self.id = null;
        }
    };
    var state: State = .{ .parent = parent, .child = child };
    _ = try parent.viewZones().changeViewZones(&state, State.add);
    defer _ = parent.viewZones().changeViewZones(&state, State.remove) catch {};
    try parent.paint();
    try std.testing.expect(child.isMounted());
    try std.testing.expectEqual(@as(usize, 0), state.removed);
    _ = parent_editor.setScrollTop(8);
    try parent.paint();
    try std.testing.expect(!child.isMounted());
    try std.testing.expect(child.root_node == null);
    try std.testing.expectEqual(@as(usize, 1), state.removed);
    _ = parent_editor.setScrollTop(0);
    try parent.paint();
    try std.testing.expect(child.isMounted());
    const retained = child.root_node.?;
    parent.setThemeColors(null);
    try parent.paint();
    try std.testing.expect(child.isMounted());
    try std.testing.expectEqual(retained, child.root_node.?);
    try std.testing.expectEqual(@as(usize, 1), state.removed);

    try parent.mountInto(doc.root.?, 0, 0, 0);
    try std.testing.expect(!child.isMounted());
    try parent.paint();
    try std.testing.expect(child.isMounted());
    try std.testing.expectEqual(doc, child.root_node.?.ownerDocument());
    try std.testing.expectEqual(@as(usize, 2), state.removed);
    _ = try parent.viewZones().changeViewZones(&state, State.remove);
    try std.testing.expect(!child.isMounted());
    try std.testing.expectEqual(@as(usize, 3), state.removed);
    try parent.paint();
}

test "View: horizontal scrollbar paints and scrolls the edit area without moving the caret" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(allocator, io, "0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ\nline two\nline three\nline four\nline five", "horizontal.txt", 30, 6);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    editor.setWordWrapOptions(.off, 80, .Same, false);
    const view = try View.init(allocator, editor);
    defer view.deinit();
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);
    try std.testing.expectEqual(@as(usize, 1), editor.horizontalScrollbarHeight());
    try std.testing.expectEqual(@as(usize, 4), editor.textHeight());
    const gutter = editor.gutterWidth();
    const right = editor.textAreaRight();
    const row = editor.textHeight();
    const cursor = editor.modelCursorPosition();
    const bar = view.terminal_view_host.viewRef().scrollbarPart();
    const track = bar.horizontal_track.?;
    const thumb_color = ui.cell.packColor(color(scrollbar_thumb_color));
    const grid = view.surface.grid();
    // The strip paints the lower half block instead of filling the cell row.
    try std.testing.expectEqual(@as(u32, 0x2584), grid.cluster[grid.index(gutter, row)]);
    try std.testing.expectEqual(thumb_color, grid.fg[grid.index(gutter, row)]);
    try std.testing.expectEqual(@as(u32, 0x2584), grid.cluster[grid.index(right - 1, row)]);
    try std.testing.expect(grid.fg[grid.index(right - 1, row)] != thumb_color);
    try std.testing.expectEqual(editorBrowser.MouseTargetType.scrollbar, (try view.mouseTargetAt(gutter, row)).type);

    var press = testMouse(.down, gutter, row);
    _ = try view.dispatchMouse(&press);
    var drag = testMouse(.move, right - 1, row);
    _ = try view.dispatchMouse(&drag);
    var release = testMouse(.up, right - 1, row);
    _ = try view.dispatchMouse(&release);
    try std.testing.expectEqual(editor.maxScrollLeft(), editor.scrollLeft());
    try std.testing.expectEqual(cursor, editor.modelCursorPosition());
    try view.refresh();
    try view.renderAnsi(&out.writer);
    try std.testing.expect(bar.horizontal_track.? == track);
    const scrolled = view.surface.grid();
    try std.testing.expectEqual(@as(u32, 0x2584), scrolled.cluster[scrolled.index(gutter, row)]);
    try std.testing.expectEqual(ui.cell.packColor(bar.theme.track), scrolled.fg[scrolled.index(gutter, row)]);
    try std.testing.expectEqual(@as(u32, 0x2584), scrolled.cluster[scrolled.index(right - 1, row)]);
    try std.testing.expectEqual(ui.cell.packColor(bar.theme.thumb_hover), scrolled.fg[scrolled.index(right - 1, row)]);

    var jump = testMouse(.down, gutter, row);
    _ = try view.dispatchMouse(&jump);
    try std.testing.expectEqual(@as(usize, 0), editor.scrollLeft());
    var up = testMouse(.up, gutter, row);
    _ = try view.dispatchMouse(&up);
    editor.setViewport(100, 6);
    try view.refresh();
    try std.testing.expectEqual(@as(usize, 0), editor.horizontalScrollbarHeight());
    try std.testing.expect(bar.horizontal_track == null);
    try std.testing.expectEqual(@as(usize, 5), editor.textHeight());
}

test "View: horizontal scrollbar settles after revealing a match on the last visible row" {
    const allocator = std.testing.allocator;
    const editor = try editor_all.createFromText(allocator, std.testing.io, "one\ntwo\nthree\nfour\nfive\nmatch on a line wider than the entire editor\nseven", "match.txt", 30, 6);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    editor.setWordWrapOptions(.off, 80, .Same, false);
    const view = try View.init(allocator, editor);
    defer view.deinit();
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);
    try std.testing.expectEqual(@as(usize, 0), editor.horizontalScrollbarHeight());

    // The only wide line enters at the bottom. Reserving the scrollbar row
    // hides it from the next measurement without resizing the editor.
    try editor.setSelection(Range.init(6, 1, 6, 6));
    try view.renderAnsi(&out.writer);
    try std.testing.expectEqual(@as(usize, 1), editor.horizontalScrollbarHeight());
    try std.testing.expect(view.needsRender());
    try view.renderAnsi(&out.writer);
    try std.testing.expectEqual(@as(usize, 1), editor.horizontalScrollbarHeight());
    const grid = view.surface.grid();
    try std.testing.expectEqual(@as(u32, 0x2584), grid.cluster[grid.index(editor.gutterWidth(), editor.textHeight())]);
    try std.testing.expect(!view.needsRender());
}

test "View: horizontal wheel reaches the editor scrollable from all edit area targets" {
    const allocator = std.testing.allocator;
    const editor = try editor_all.createFromText(allocator, std.testing.io, "0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ\nline two\nline three\nline four\nline five\nline six", "trackpad.txt", 30, 6);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    editor.setWordWrapOptions(.off, 80, .Same, false);
    const view = try View.init(allocator, editor);
    defer view.deinit();
    try view.refresh();
    const gutter = editor.gutterWidth();
    const caret = editor.modelCursorPosition();
    const scroll_row = editor.textHeight();

    // Feed the same SGR wheel reports sent by a terminal for trackpad
    // horizontal motion and Shift+wheel. The entire editor view listens,
    // not only the translated text subtree.
    const cases = [_]struct { code: usize, x: usize, y: usize, expected: usize }{
        .{ .code = 67, .x = gutter + 1, .y = 0, .expected = 3 },
        .{ .code = 67, .x = gutter - 1, .y = 0, .expected = 6 },
        .{ .code = 67, .x = gutter + 1, .y = scroll_row, .expected = 9 },
        .{ .code = 66, .x = gutter + 1, .y = 1, .expected = 6 },
        .{ .code = 69, .x = gutter + 1, .y = 1, .expected = 9 },
        .{ .code = 67, .x = gutter + 1, .y = scroll_row + 1, .expected = 9 },
    };
    for (cases) |sample| {
        const sequence = try std.fmt.allocPrint(allocator, "\x1b[<{d};{d};{d}M", .{ sample.code, sample.x + 1, sample.y + 1 });
        defer allocator.free(sequence);
        var decoded = try ui.input.decode(allocator, sequence);
        defer decoded.deinit(allocator);
        try std.testing.expectEqual(@as(usize, 1), decoded.items.len);
        var event = decoded.items[0].mouse;
        _ = try view.dispatchMouse(&event);
        try std.testing.expectEqual(sample.expected, editor.scrollLeft());
        try std.testing.expectEqual(@as(usize, 0), editor.scrollTop());
        try std.testing.expectEqual(caret, editor.modelCursorPosition());
    }

    // Predominant-axis filtering and fast scrolling apply to both axes,
    // and never double-scroll through the passive UI viewport.
    view.terminal_view_host.options.set(.mouseWheelScrollSensitivity, 0.5);
    view.terminal_view_host.options.set(.fastScrollSensitivity, 4);
    var mixed = ui.MouseEvent{ .kind = .wheel, .x = gutter + 1, .y = 0, .delta_x = 4, .delta_y = 2, .mods = .{ .alt = true } };
    _ = try view.dispatchMouse(&mixed);
    try std.testing.expectEqual(@as(usize, 17), editor.scrollLeft());
    try std.testing.expectEqual(@as(usize, 0), editor.scrollTop());
    view.terminal_view_host.options.set(.scrollPredominantAxis, false);
    mixed = .{ .kind = .wheel, .x = gutter + 1, .y = 0, .delta_x = -4, .delta_y = 4 };
    _ = try view.dispatchMouse(&mixed);
    try std.testing.expectEqual(@as(usize, 15), editor.scrollLeft());
    try std.testing.expectEqual(@as(usize, 2), editor.scrollTop());
    try std.testing.expectEqual(caret, editor.modelCursorPosition());
}

test "View: copied ranges flash across wrapped lines only in their originating split" {
    const a = std.testing.allocator;
    var runtime = try ui.WorkerIo.init(a, std.testing.io, .{});
    defer runtime.deinit();
    var window = @import("../../../base/common/windowDispatch.zig").Queue.initWithWorkerIo(&runtime);
    const editor = try editor_all.createFromText(a, std.testing.io, "abcdefghij", "test.txt", 14, 4);
    defer {
        editor.deinit();
        a.destroy(editor);
    }
    editor.attachWindow(&window);
    const sibling = try Editor.createViewFromEditor(editor, 14, 4);
    defer {
        sibling.deinit();
        a.destroy(sibling);
    }
    const view = try View.init(a, editor);
    defer view.deinit();
    const split = try View.init(a, sibling);
    defer split.deinit();
    editor.flashRanges(&.{Range.init(1, 5, 1, 10)});
    const bg = ui.cell.packColor((ui.SelectionFlash.Colors{}).background);
    var output: std.Io.Writer.Allocating = .init(a);
    defer output.deinit();
    for ([_]*View{ view, split }, 0..) |pane, index| {
        try pane.refresh();
        try pane.renderAnsi(&output.writer);
        const grid = pane.surface.grid();
        const gutter = pane.editor.gutterWidth();
        try std.testing.expectEqual(index == 0, grid.bg[grid.index(gutter + 4, 0)] == bg);
        try std.testing.expectEqual(index == 0, grid.bg[grid.index(gutter, 1)] == bg);
        try std.testing.expect(grid.bg[grid.index(gutter + 3, 1)] != bg);
    }
}

test "View: a secondary caret stays visible over the copy flash" {
    var style: ui.style.PaintStyle = .{};
    applyFlagPaint(&style, CellFlag.secondary_cursor | CellFlag.selection_flash, null, true);
    try std.testing.expectEqual((ui.SelectionFlash.Colors{}).background, style.background.?);
    try std.testing.expect(style.underline.?);
    try std.testing.expect(!style.reverse.?);

    style = .{};
    applyFlagPaint(&style, CellFlag.secondary_cursor, null, true);
    // 0.7 * 200 + 0.3 * 30 = 149 over the fallback editor background.
    try std.testing.expectEqual(color(.{ 149, 149, 149 }), style.background.?);
    try std.testing.expectEqual(color(cursor_background_fallback), style.color.?);
    try std.testing.expect(!style.reverse.?);
}

test "View: secondary caret dims the editor cursor color" {
    const color_utils = @import("../../../platform/theme/common/colorUtils.zig");
    const color_theme = @import("../../services/themes/common/colorThemeData.zig");
    var registry = color_utils.ColorRegistry.init(std.testing.allocator);
    defer registry.deinit();
    const theme = try color_theme.ColorThemeData.createUnloadedTheme(std.testing.allocator, &registry, "test-secondary-cursor", &.{
        .{ "editor.background", "#101010" },
        .{ "editor.foreground", "#e0e0e0" },
        .{ "editorCursor.foreground", "#aabbcc" },
    });
    defer theme.deinit();
    const palette = theme_colors_mod.ThemeColors.init(theme);

    var style: ui.style.PaintStyle = .{};
    applyFlagPaint(&style, CellFlag.secondary_cursor, palette.interface(), true);
    // 0.7 * #aabbcc over the #101010 editor background.
    try std.testing.expectEqual(color(.{ 124, 136, 148 }), style.background.?);
    // The main cursor's glyph color is the editor background when the theme
    // does not define `editorCursor.background`.
    try std.testing.expectEqual(color(.{ 0x10, 0x10, 0x10 }), style.color.?);
    try std.testing.expect(!style.reverse.?);
}

test "Editor: create, edit, undo, and render" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var editor = try editor_all.createFromText(allocator, io, "hello world\nsecond line", "test.txt", 24, 6);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    try std.testing.expectEqual(@as(usize, 2), editor.model.getLineCount());
    try std.testing.expect(editor.viewLineCount() >= 2);

    try editor.insertText("X");
    const edited = try editor.model.getLineContent(1);
    defer edited.deinit();
    try std.testing.expectEqualStrings("Xhello world", edited.items);

    try editor.undo();
    const undone = try editor.model.getLineContent(1);
    defer undone.deinit();
    try std.testing.expectEqualStrings("hello world", undone.items);
    try std.testing.expectEqual(Position.init(1, 1), editor.modelCursorPosition());

    try editor.redo();
    const redone = try editor.model.getLineContent(1);
    defer redone.deinit();
    try std.testing.expectEqualStrings("Xhello world", redone.items);
    try std.testing.expectEqual(Position.init(1, 2), editor.modelCursorPosition());

    const view = try View.init(allocator, editor);
    defer view.deinit();
    var out = std.Io.Writer.Allocating.init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);
    try std.testing.expect(out.written().len > 0);
}

test "Editor: tokenized Zig lines render through the wrapped view" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var editor = try editor_all.createFromText(allocator, io, "// hi\nconst x = 1;\n", "test.zig", 40, 8);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    @import("../../services/textMate/browser/textMateTokenizationFeature.zig").ensureTokenizer(io, "zig");
    try editor.setLanguage("zig");

    editor.ensureTokensVisible();
    const line = try editor.viewLineData(1);
    try std.testing.expect(line.tokens.getCount() > 0);
    try std.testing.expectEqual(@as(u9, 5), line.tokens.getForeground(0));

    const view = try View.init(allocator, editor);
    defer view.deinit();
    var out = std.Io.Writer.Allocating.init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);
    try std.testing.expect(out.written().len > 0);
}

test "Editor: syntax stays visible after inserting blank lines" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var editor = try editor_all.createFromText(
        allocator,
        io,
        "const a = 1;\n\n/// comment\npub fn f() void {}\n",
        "test.zig",
        80,
        10,
    );
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    @import("../../services/textMate/browser/textMateTokenizationFeature.zig").ensureTokenizer(io, "zig");
    try editor.setLanguage("zig");

    try editor.moveDown(false);
    try editor.newline();
    try editor.newline();

    const view = try View.init(allocator, editor);
    defer view.deinit();
    var out = std.Io.Writer.Allocating.init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);
    const rendered = out.written();
    try std.testing.expect(std.mem.indexOf(u8, rendered, "\x1b[38;2;106;153;85m") != null);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "\x1b[38;2;197;134;192m") != null);
}

test "Editor: typing a function keeps following comments highlighted" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var editor = try editor_all.createFromText(
        allocator,
        io,
        "const a = 1;\n\n/// comment\npub fn f() void {}\n",
        "test.zig",
        80,
        12,
    );
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    @import("../../services/textMate/browser/textMateTokenizationFeature.zig").ensureTokenizer(io, "zig");
    try editor.setLanguage("zig");

    try editor.moveDown(false);
    try editor.insertText("pub fn hell() void {");
    try editor.newline();
    try editor.insertText("}");

    const view = try View.init(allocator, editor);
    defer view.deinit();
    var out = std.Io.Writer.Allocating.init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);
    const rendered = out.written();
    try std.testing.expect(std.mem.indexOf(u8, rendered, "\x1b[38;2;106;153;85m") != null);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "\x1b[38;2;197;134;192m") != null);
}

test "Editor: reserving the scrollbar avoids a second wrapping pass" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var editor = try editor_all.createFromTextWithOptions(
        allocator,
        io,
        "abcdefgh",
        "test.txt",
        15,
        5,
        .{ .reserve_scrollbar = true },
    );
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    try std.testing.expectEqual(@as(usize, 2), editor.scrollbar_width);
    try std.testing.expectEqual(@as(usize, 7), editor.textAreaWidth());
    try std.testing.expectEqual(@as(usize, 2), editor.viewLineCount());
    try std.testing.expectEqual(@as(usize, 1), editor.view_lines.rebuildAllCount());

    const view = try View.init(allocator, editor);
    defer view.deinit();
    // View.init still sets the same width; it must not trigger another wrap.
    try std.testing.expectEqual(@as(usize, 1), editor.view_lines.rebuildAllCount());
}

test "syntax theme: editor paints the dark+ colors" {
    @import("../../services/textMate/browser/textMateTokenizationFeature.zig").ensureTokenizer(std.testing.io, "zig");
    var theme: SyntaxTheme = undefined;
    try theme.init(std.testing.allocator, std.testing.io);
    defer theme.deinit();

    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var editor = try editor_all.createFromText(allocator, io, "// hi\nconst x = 1;\n", "test.zig", 40, 8);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    @import("../../services/textMate/browser/textMateTokenizationFeature.zig").ensureTokenizer(io, "zig");
    try editor.setLanguage("zig");

    editor.ensureTokensVisible();
    var view = try View.init(allocator, editor);
    defer view.deinit();
    var out = std.Io.Writer.Allocating.init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    const rendered = out.written();
    try std.testing.expect(std.mem.indexOf(u8, rendered, "\x1b[38;2;106;153;85m") != null);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "\x1b[38;2;86;156;214m") != null);
}
