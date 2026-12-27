// Port of the local-extension query cases from
// `src/vs/workbench/contrib/extensions/test/electron-browser/extensionsViews.test.ts`.
//
// Terminal adaptation: the terminal has one combined list, so `@enabled` and
// `@disabled` report local enablement across installed and built-in entries
// (upstream's version compares against the running-extension list), and
// user-installed entries sort before built-ins. Gallery, recommendation and
// paging cases are not portable and are not ported.
const std = @import("std");
const ui = @import("ui");
const views = @import("../../browser/extensionsViews.zig");
const model = @import("../../common/extensions.zig");
const IExtension = model.IExtension;
const testing = std.testing;

const themes_upper = [_][]const u8{"Themes"};
const themes_lower = [_][]const u8{"themes"};
const programming_upper = [_][]const u8{"Programming languages"};
const programming_lower = [_][]const u8{"programming languages"};
const random_category = [_][]const u8{"random"};
const no_categories = [_][]const u8{};

fn extension(
    identifier: []const u8,
    display_name: []const u8,
    categories: []const []const u8,
    enabled: bool,
    builtin: bool,
) IExtension {
    return .{
        .identifier = identifier,
        .name = identifier,
        .display_name = display_name,
        .description = "",
        .version = "1.0.0",
        .publisher = "pub",
        .categories = categories,
        .location = identifier,
        .is_builtin = builtin,
        .enablement_state = if (enabled) .EnabledGlobally else .DisabledGlobally,
    };
}

const local_extensions = [_]IExtension{
    extension("pub.first-enabled-extension", "first-enabled-extension", &themes_upper, true, false),
    extension("pub.second-enabled-extension", "second-enabled-extension", &programming_upper, true, false),
    extension("pub.first-disabled-extension", "first-disabled-extension", &themes_lower, false, false),
    extension("pub.second-disabled-extension", "second-disabled-extension", &programming_lower, false, false),
    extension("pub.random-enabled-extension", "random-enabled-extension", &random_category, true, false),
    extension("pub.my-theme", "my-theme", &themes_upper, true, true),
    extension("pub.my-lang", "my-lang", &programming_upper, true, true),
};

fn expectNames(query: []const u8, expected: []const []const u8) !void {
    const allocator = testing.allocator;
    const filtered = try views.filterExtensions(allocator, &local_extensions, query);
    defer allocator.free(filtered);
    try testing.expectEqual(expected.len, filtered.len);
    for (expected, filtered) |name, entry| {
        try testing.expectEqualStrings(name, entry.display_name);
    }
}

test "Test installed query results" {
    try expectNames("@installed", &.{
        "first-disabled-extension",
        "first-enabled-extension",
        "random-enabled-extension",
        "second-disabled-extension",
        "second-enabled-extension",
    });
    try expectNames("@installed first", &.{
        "first-disabled-extension",
        "first-enabled-extension",
    });
    try expectNames("@disabled", &.{
        "first-disabled-extension",
        "second-disabled-extension",
    });
    try expectNames("@enabled", &.{
        "first-enabled-extension",
        "random-enabled-extension",
        "second-enabled-extension",
        "my-lang",
        "my-theme",
    });
    try expectNames("@builtin", &.{ "my-lang", "my-theme" });
    try expectNames("@builtin my-theme", &.{"my-theme"});
    try expectNames("second", &.{ "second-disabled-extension", "second-enabled-extension" });
}

test "Test builtin category queries" {
    try expectNames("@builtin category:themes", &.{"my-theme"});
    try expectNames("@builtin category:\"programming languages\"", &.{"my-lang"});
    try expectNames("category:themes", &.{
        "first-disabled-extension",
        "first-enabled-extension",
        "my-theme",
    });
}

test "Test id query" {
    try expectNames("@id:pub.second-disabled-extension", &.{"second-disabled-extension"});
    try expectNames("@id:PUB.SECOND-disabled-EXTENSION", &.{"second-disabled-extension"});
}

test "Test combined enabled and disabled query is empty" {
    try expectNames("@enabled @disabled", &.{});
    try expectNames("@installed @disabled", &.{
        "first-disabled-extension",
        "second-disabled-extension",
    });
}

test "Test unknown gallery query matches as text" {
    try expectNames("@outdated", &.{});
}

test "Test installed extensions sort before built-ins" {
    const allocator = testing.allocator;
    const entries = [_]IExtension{
        extension("pub.aaa-builtin", "aaa-builtin", &no_categories, true, true),
        extension("pub.zzz-user", "zzz-user", &no_categories, true, false),
    };
    const filtered = try views.filterExtensions(allocator, &entries, "");
    defer allocator.free(filtered);
    try testing.expectEqual(@as(usize, 2), filtered.len);
    try testing.expectEqualStrings("zzz-user", filtered[0].display_name);
    try testing.expectEqualStrings("aaa-builtin", filtered[1].display_name);
}

test "Sort token keeps installed display-name order and built-ins have a separate query" {
    // VS Code's filterInstalledExtensions excludes built-ins when a
    // sort is specified. The explicit builtin query still sorts them.
    try expectNames("@sort:name", &.{
        "first-disabled-extension",
        "first-enabled-extension",
        "random-enabled-extension",
        "second-disabled-extension",
        "second-enabled-extension",
    });
    try expectNames("@builtin @sort:name", &.{ "my-lang", "my-theme" });
}

test "Test description text matches" {
    const allocator = testing.allocator;
    var entries = [_]IExtension{
        extension("pub.one", "one", &no_categories, true, false),
    };
    entries[0].description = "Provides snippets and syntax highlighting";
    const filtered = try views.filterExtensions(allocator, &entries, "snippets");
    defer allocator.free(filtered);
    try testing.expectEqual(@as(usize, 1), filtered.len);
}

test "Sort-only query selects installed extensions by update date" {
    const allocator = testing.allocator;
    var entries = [_]IExtension{
        extension("pub.first", "First", &no_categories, true, false),
        extension("pub.second", "Second", &no_categories, true, false),
        extension("pub.builtin", "Builtin", &no_categories, true, true),
    };
    entries[0].installed_timestamp = 100;
    entries[1].installed_timestamp = 200;
    entries[2].installed_timestamp = 300;
    const filtered = try views.filterExtensions(allocator, &entries, "@sort:updateDate");
    defer allocator.free(filtered);
    try testing.expectEqual(@as(usize, 2), filtered.len);
    try testing.expectEqualStrings("pub.second", filtered[0].identifier);
    try testing.expectEqualStrings("pub.first", filtered[1].identifier);
}

const theme_colors = @import("../../../../browser/themeColors.zig");
const list_mod = @import("../../../../../base/browser/ui/list/list.zig");

var test_host_context: u8 = 0;

fn testTheme(_: *anyopaque) ?*const theme_colors.ThemeColors {
    return null;
}

fn testRequestFrame(_: *anyopaque) void {}

fn testOpenExtension(_: *anyopaque, _: []const u8) anyerror!void {}

fn initTestView(allocator: std.mem.Allocator) !*views.ExtensionsListView {
    return views.ExtensionsListView.init(allocator, .{ .host = .{
        .context = @ptrCast(&test_host_context),
        .open_extension = testOpenExtension,
        .request_frame = testRequestFrame,
        .theme = .{ .context = @ptrCast(&test_host_context), .get = testTheme },
    } });
}

test "Extension search field keeps its first character visible" {
    const allocator = testing.allocator;
    var ui_window = try ui.Window.init(allocator, .{ .cols = 32, .rows = 1 });
    defer ui_window.deinit();
    const parent = try ui_window.document().createElement(.div);
    ui_window.document().setRoot(parent);
    const view = try initTestView(allocator);
    defer view.deinit();
    view.focused = true;
    view.input_focused = true;
    try view.mountSearch(parent);
    const rect = ui.Rect.fromFloats(0, 0, 32, 1);
    try view.renderSearch(rect);
    try ui_window.paintFrame();

    const placeholder_row = try ui_window.grid().rowText(allocator, 0);
    defer allocator.free(placeholder_row);
    try testing.expect(std.mem.indexOf(u8, placeholder_row, "Search Extensions") != null);

    // The query is laid out inside the clipped input holder. Keep the whole
    // composed query visible, including its first character.
    for ([_][]const u8{ "c", "#" }) |text| {
        var event = ui.KeyEvent{ .key = .{ .text = text } };
        ui_window.document().dispatchEvent(&event);
        try view.renderSearch(rect);
        try ui_window.paintFrame();
    }
    try testing.expectEqualStrings("c#", view.queryText());
    const query_row = try ui_window.grid().rowText(allocator, 0);
    defer allocator.free(query_row);
    try testing.expect(std.mem.indexOf(u8, query_row, "c#") != null);
}

/// Drives the real DOM template through the view's normal render path. The
/// list is virtualized, so one element is installed directly after init.
fn renderSingleRow(parent: *ui.Node, view: *views.ExtensionsListView, window: *ui.Window, entry: *const IExtension, width: usize, height: usize) !void {
    const allocator = view.allocator;
    const rows = try allocator.alloc(*const IExtension, 1);
    rows[0] = entry;
    if (view.rows.len > 0) allocator.free(view.rows);
    view.rows = rows;
    const elements = [_]list_mod.Element{@ptrCast(entry)};
    try view.list.replaceAll(&elements);
    view.list.setSelection(0);
    try view.mountList(parent);
    try view.render(ui.Rect.fromFloats(0, 0, @floatFromInt(width), @floatFromInt(height)), true);
    try window.paintFrame();
}

test "Extension list pre-release bookmark does not replace the extension icon" {
    const allocator = testing.allocator;
    var ui_window = try ui.Window.init(allocator, .{ .cols = 24, .rows = 3 });
    defer ui_window.deinit();
    const parent = try ui_window.document().createElement(.div);
    ui_window.document().setRoot(parent);
    const view = try initTestView(allocator);
    defer view.deinit();
    var entry = extension("redhat.vscode-yaml", "YAML", &no_categories, true, false);
    entry.has_pre_release = true;
    // An installed stable version with a pre-release available still uses
    // the ordinary icon and has no bookmark.
    try renderSingleRow(parent, view, &ui_window, &entry, 24, 3);
    try testing.expectEqual(@as(u32, ' '), ui_window.grid().cluster[0]);
    try testing.expectEqual(@as(u32, 'X'), ui_window.grid().cluster[1]);
    try testing.expect(ui_window.grid().cluster[ui_window.grid().cols + 1] != 'P');

    // The bookmark is separate for an installed pre-release version.
    entry.is_pre_release = true;
    try renderSingleRow(parent, view, &ui_window, &entry, 24, 3);
    try testing.expectEqual(@as(u32, ' '), ui_window.grid().cluster[0]);
    try testing.expectEqual(@as(u32, 'X'), ui_window.grid().cluster[1]);
    try testing.expectEqual(@as(u32, 'P'), ui_window.grid().cluster[ui_window.grid().cols + 1]);

    // Gallery extensions advertise available pre-release versions.
    entry.state = .Uninstalled;
    entry.is_pre_release = false;
    try renderSingleRow(parent, view, &ui_window, &entry, 24, 3);
    try testing.expectEqual(@as(u32, ' '), ui_window.grid().cluster[0]);
    try testing.expectEqual(@as(u32, 'X'), ui_window.grid().cluster[1]);
    try testing.expectEqual(@as(u32, 'P'), ui_window.grid().cluster[ui_window.grid().cols + 1]);
}

test "Extension view empty message ellipsis uses the message color" {
    const allocator = testing.allocator;
    var ui_window = try ui.Window.init(allocator, .{ .cols = 24, .rows = 2 });
    defer ui_window.deinit();
    const parent = try ui_window.document().createElement(.div);
    ui_window.document().setRoot(parent);
    const view = try initTestView(allocator);
    defer view.deinit();
    try view.setFilter("a very long query that overflows the view", .all);
    try view.mountList(parent);
    try view.render(ui.Rect.fromFloats(0, 0, 24, 1), true);
    try ui_window.paintFrame();

    const grid = ui_window.grid();
    var ellipsis_col: ?usize = null;
    for (0..24) |col| {
        if (grid.cluster[grid.index(col, 0)] == 0x2026) {
            ellipsis_col = col;
            break;
        }
    }
    const col = ellipsis_col orelse return error.MissingEllipsis;
    const expected = ui.cell.packColor(@import("../../browser/extensionsList.zig").colors(null).dim);
    try testing.expectEqual(expected, grid.fg[grid.index(3, 0)]);
    try testing.expectEqual(expected, grid.fg[grid.index(col, 0)]);
}

test "Extension list row measures CJK text in terminal cells" {
    const allocator = testing.allocator;
    var ui_window = try ui.Window.init(allocator, .{ .cols = 60, .rows = 3 });
    defer ui_window.deinit();
    const parent = try ui_window.document().createElement(.div);
    ui_window.document().setRoot(parent);
    const view = try initTestView(allocator);
    defer view.deinit();
    var entry = extension("pub.cjk", "可视化扩展", &no_categories, true, false);
    entry.description = "可视化 Go 编译助手：交叉编译、CGO/Zig 可移植 Linux、竞态检测、Bui…";
    try renderSingleRow(parent, view, &ui_window, &entry, 20, 3);

    // The first display-name glyph is a two-cell glyph with an empty
    // continuation cell; the row background and text stay inside the width.
    try testing.expectEqual(@as(u32, 0x53ef), ui_window.grid().cluster[ui_window.grid().index(3, 0)]);
    try testing.expectEqual(@as(usize, 2), ui_window.grid().widthAt(3, 0));
    try testing.expectEqual(@as(u32, 0), ui_window.grid().cluster[ui_window.grid().index(4, 0)]);

    // The description follows the same policy and is clipped by the row width
    // rather than painting one cell per codepoint.
    try testing.expectEqual(@as(usize, 2), ui_window.grid().widthAt(3, 1));
    try testing.expectEqual(@as(u32, 0), ui_window.grid().cluster[ui_window.grid().index(4, 1)]);
    for (20..60) |col| try testing.expectEqual(@as(u32, 0), ui_window.grid().cluster[ui_window.grid().index(col, 1)]);
    // The clipped line ends in the shared text ellipsis at the row edge.
    const description_row = try ui_window.grid().rowText(allocator, 1);
    defer allocator.free(description_row);
    try testing.expect(std.mem.indexOf(u8, description_row, "\u{2026}") != null);
}

test "Extension list scrollbar uses theme colors and drags through the DOM" {
    const allocator = testing.allocator;
    var ui_window = try ui.Window.init(allocator, .{ .cols = 30, .rows = 5 });
    defer ui_window.deinit();
    const parent = try ui_window.document().createElement(.div);
    ui_window.document().setRoot(parent);
    const view = try initTestView(allocator);
    defer view.deinit();

    const color_utils = @import("../../../../../platform/theme/common/colorUtils.zig");
    const color_theme = @import("../../../../services/themes/common/colorThemeData.zig");
    var registry = color_utils.ColorRegistry.init(allocator);
    defer registry.deinit();
    const theme = try color_theme.ColorThemeData.createUnloadedTheme(allocator, &registry, "extensions-scrollbar", &.{
        .{ "editor.background", "#000000" },
        .{ "scrollbarSlider.background", "#ff0000" },
    });
    defer theme.deinit();
    const palette = theme_colors.ThemeColors.init(theme);
    var palette_ptr: ?*const theme_colors.ThemeColors = &palette;
    const ThemeCtx = struct {
        fn get(ctx: *anyopaque) ?*const theme_colors.ThemeColors {
            return @as(*const ?*const theme_colors.ThemeColors, @ptrCast(@alignCast(ctx))).*;
        }
    };
    view.host.theme = .{ .context = @ptrCast(&palette_ptr), .get = ThemeCtx.get };

    var entries = [_]IExtension{
        extension("pub.one", "First extension", &no_categories, true, false),
        extension("pub.two", "Second extension", &no_categories, true, false),
        extension("pub.three", "Third extension", &no_categories, true, false),
    };
    const rows = try allocator.alloc(*const IExtension, entries.len);
    for (&entries, 0..) |*entry, index| rows[index] = entry;
    if (view.rows.len > 0) allocator.free(view.rows);
    view.rows = rows;
    var elements: [entries.len]list_mod.Element = undefined;
    for (rows, 0..) |entry, index| elements[index] = @ptrCast(entry);
    try view.list.replaceAll(&elements);
    view.list.setSelection(0);
    try view.mountList(parent);
    try view.render(ui.Rect.fromFloats(0, 0, 30, 5), true);
    try ui_window.paintFrame();

    const host = view.list.view.dom_host orelse return error.MissingDomHost;
    try testing.expect(host.scroll_view.hasVerticalScrollbar());
    const grid = ui_window.grid();
    const scrollbar_x = 30 - 1;
    try testing.expectEqual(
        ui.cell.packColor(.{ .r = 255, .g = 0, .b = 0 }),
        grid.bg[grid.index(scrollbar_x, 0)],
    );
    try testing.expectEqual(@as(f64, 0), view.list.view.scroll_top);

    // Press the thumb, drag past the bottom of the viewport and release.
    var down = ui.MouseEvent{ .kind = .down, .button = .left, .x = scrollbar_x, .y = 0 };
    _ = try ui_window.dispatchMouseAt(&down);
    try testing.expect(ui_window.document().pointer_capture != null);
    var move = ui.MouseEvent{ .kind = .move, .button = .left, .x = scrollbar_x, .y = 4 };
    _ = try ui_window.dispatchMouseAt(&move);
    try testing.expect(view.list.view.scroll_top > 0);
    var up = ui.MouseEvent{ .kind = .up, .button = .left, .x = scrollbar_x, .y = 4 };
    _ = try ui_window.dispatchMouseAt(&up);
    try testing.expect(ui_window.document().pointer_capture == null);
}
