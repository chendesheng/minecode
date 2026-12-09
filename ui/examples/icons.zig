//! Icon list: Nerd Font/Codicon artwork drawn with `ui.Icon`.
//!
//! Each row shows the two-cell icon control the library sizes from
//! `ui.text.iconWidth`. The terminal advances the same codepoint by one cell
//! (`ui.text.width`), so the list prints both numbers next to the glyph.
//! Up/Down select, Enter/Space toggles the star, a click on an icon counts a
//! click and selects its row, and `q` quits.
//!
//! Run with `cd ui && zig build example-icons`.

const std = @import("std");
const ui = @import("ui");
const common = @import("common.zig");

const Allocator = std.mem.Allocator;

const Entry = struct {
    name: []const u8,
    glyph: u21,
};

const entries = [_]Entry{
    .{ .name = "repo", .glyph = 0xEA62 },
    .{ .name = "search", .glyph = 0xEA6D },
    .{ .name = "close", .glyph = 0xEA76 },
    .{ .name = "sync", .glyph = 0xEA77 },
    .{ .name = "file", .glyph = 0xEA7B },
    .{ .name = "folder", .glyph = 0xEA83 },
    .{ .name = "terminal", .glyph = 0xEA85 },
    .{ .name = "bell", .glyph = 0xEAA2 },
    .{ .name = "check", .glyph = 0xEAB2 },
    .{ .name = "chevron down", .glyph = 0xEAB4 },
    .{ .name = "cloud upload", .glyph = 0xEAC3 },
    .{ .name = "gear", .glyph = 0xEAF8 },
    .{ .name = "loading", .glyph = 0xEB19 },
    .{ .name = "symbol class", .glyph = 0xEB5B },
    .{ .name = "case sensitive", .glyph = 0xEAB1 },
    .{ .name = "whole word", .glyph = 0xEB7E },
    .{ .name = "regex", .glyph = 0xEB38 },
};

const background = common.rgb(16, 16, 22);
const foreground = common.rgb(232, 232, 242);
const dim = common.rgb(140, 140, 160);
const selected_background = common.rgb(40, 52, 78);
const icon_background = common.rgb(46, 46, 60);
const icon_selected_background = common.rgb(62, 82, 132);
const starred_background = common.rgb(96, 78, 40);
const star_color = common.rgb(230, 190, 90);
const status_background = common.rgb(38, 38, 50);
const status_foreground = common.rgb(220, 220, 235);

pub fn main(init: std.process.Init) !void {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();
    const example = try iconsExample(allocator);
    defer if (example.deinit) |destroy| destroy(example.context);
    try common.runInteractive(allocator, init.io, example);
}

pub fn iconsExample(allocator: Allocator) !common.Example {
    const app = try allocator.create(App);
    app.* = .{ .allocator = allocator };
    return .{
        .title = "icons",
        .context = app,
        .build = build,
        .deinit = deinit,
        // The scene owns the arrow keys and its root holds keyboard focus.
        .wants_keys = true,
        // Click and key listeners mutate the example state; rebuild to paint.
        .rebuild_after_event = true,
    };
}

fn deinit(context: ?*anyopaque) void {
    const app: *App = @ptrCast(@alignCast(context orelse return));
    app.allocator.destroy(app);
}

fn glyphText(buffer: *[4]u8, glyph: u21) []const u8 {
    const length = std.unicode.utf8Encode(glyph, buffer) catch return "";
    return buffer[0..length];
}

fn build(
    context: ?*anyopaque,
    doc: *ui.Document,
    parent: *ui.Node,
    size: common.Size,
) !void {
    const app: *App = @ptrCast(@alignCast(context orelse return));

    const root = try common.addBox(doc, parent, .{
        .position = .absolute,
        .left = .{ .cells = 0 },
        .top = .{ .cells = 0 },
        .width = .{ .percent = 100 },
        .height = .{ .percent = 100 },
        .display = .flex,
        .flex_direction = .column,
        .background = background,
        .overflow = .hidden,
    });

    _ = try common.addLabel(doc, root, "icons - ui.Icon list", .{
        .height = .{ .cells = 1 },
        .flex_shrink = 0,
        .margin = .{ .left = .{ .cells = 2 } },
        .overflow = .hidden,
    }, .{
        .color = foreground,
        .bold = true,
    });
    _ = try common.addLabel(doc, root, "Up/Down select   Enter/Space star   click an icon   q quits", .{
        .height = .{ .cells = 1 },
        .flex_shrink = 0,
        .margin = .{ .left = .{ .cells = 2 } },
        .overflow = .hidden,
    }, .{
        .color = dim,
    });

    const list = try common.addBox(doc, root, .{
        .display = .flex,
        .flex_direction = .column,
        .flex_grow = 1,
        .margin = .{ .left = .{ .cells = 2 }, .right = .{ .cells = 2 }, .top = .{ .cells = 1 } },
        .overflow = .hidden,
    });

    // Two header rows, the list's top margin and the status row.
    app.visible_rows = @max(size.height -| 4, 1);
    if (app.selected < app.scroll) app.scroll = app.selected;
    if (app.selected >= app.scroll + app.visible_rows) app.scroll = app.selected - app.visible_rows + 1;
    const last = @min(entries.len, app.scroll + app.visible_rows);

    var selected_row: ?*ui.Node = null;
    for (entries[app.scroll..last], app.scroll..) |entry, index| {
        const row = try common.addBox(doc, list, .{
            .height = .{ .cells = 1 },
            .flex_shrink = 0,
            .display = .flex,
            .align_items = .center,
            .background = if (index == app.selected) selected_background else null,
            .padding = .{ .left = 1 },
            .overflow = .hidden,
        });
        app.rows[index] = .{ .app = app, .index = index };
        try row.addEventListener(app.rows[index].listener());
        if (index == app.selected) {
            row.asElement().focusable = true;
            selected_row = row;
        }

        var glyph_buffer: [4]u8 = undefined;
        const glyph = glyphText(&glyph_buffer, entry.glyph);
        // The library owns the icon box: two cells for private-use artwork.
        // The caller only paints it, and the node is a normal child that can
        // carry a listener (or be appended to a `<button>`).
        const icon = try ui.Icon.create(row, glyph, .{
            .background = if (app.stars[index])
                starred_background
            else if (index == app.selected)
                icon_selected_background
            else
                icon_background,
            .color = foreground,
            .margin = .{ .right = .{ .cells = 1 } },
        });
        try icon.addEventListener(app.rows[index].iconListener());

        // Two adjacent bare text runs form one anonymous flex item; the
        // layout tree measures the run's max-content as the sum of both.
        _ = try common.addText(doc, row, if (app.stars[index]) "★ " else "  ", .{
            .color = star_color,
        });
        var text_buffer: [160]u8 = undefined;
        const text = std.fmt.bufPrint(
            &text_buffer,
            "{s:<16} U+{X:0>4}   advance {d}   icon {d}",
            .{ entry.name, entry.glyph, ui.text.width(glyph), ui.text.iconWidth(glyph) },
        ) catch "";
        _ = try common.addText(doc, row, text, .{
            .color = if (index == app.selected) foreground else dim,
        });
    }

    const status = try common.addBox(doc, root, .{
        .width = .{ .percent = 100 },
        .height = .{ .cells = 1 },
        .flex_shrink = 0,
        .background = status_background,
    });
    const selected = entries[app.selected];
    var selected_buffer: [4]u8 = undefined;
    const selected_glyph = glyphText(&selected_buffer, selected.glyph);
    var status_buffer: [200]u8 = undefined;
    const status_text = std.fmt.bufPrint(
        &status_buffer,
        " {s}  U+{X:0>4}   ui.text.width {d}   ui.text.iconWidth {d}   clicks {d}",
        .{
            selected.name,
            selected.glyph,
            ui.text.width(selected_glyph),
            ui.text.iconWidth(selected_glyph),
            app.clicks,
        },
    ) catch "";
    _ = try common.addText(doc, status, status_text, .{
        .color = status_foreground,
    });

    // The selected row holds keyboard focus; arrow keys and activation bubble
    // to the scene root listener. A focused element is the key dispatch target.
    if (selected_row) |row| _ = doc.focus(row);
    try root.addEventListener(.{ .context = app, .key_down = onKey });
}

const App = struct {
    allocator: Allocator,
    selected: usize = 0,
    scroll: usize = 0,
    stars: [entries.len]bool = std.mem.zeroes([entries.len]bool),
    clicks: usize = 0,
    visible_rows: usize = 1,
    rows: [entries.len]Row = undefined,
};

const Row = struct {
    app: *App,
    index: usize,

    fn listener(self: *Row) ui.Listener {
        return .{ .context = self, .click = select };
    }

    fn iconListener(self: *Row) ui.Listener {
        return .{ .context = self, .click = clickIcon };
    }

    fn select(context: ?*anyopaque, _: *ui.MouseEvent) void {
        const self: *Row = @ptrCast(@alignCast(context orelse return));
        self.app.selected = self.index;
    }

    fn clickIcon(context: ?*anyopaque, _: *ui.MouseEvent) void {
        const self: *Row = @ptrCast(@alignCast(context orelse return));
        self.app.clicks += 1;
        self.app.selected = self.index;
    }
};

fn onKey(context: ?*anyopaque, event: *ui.KeyEvent) void {
    const app: *App = @ptrCast(@alignCast(context orelse return));
    const last = entries.len - 1;

    switch (event.key) {
        .up => app.selected = app.selected -| 1,
        .down => app.selected = @min(app.selected + 1, last),
        .home => app.selected = 0,
        .end => app.selected = last,
        .page_up => app.selected = app.selected -| app.visible_rows,
        .page_down => app.selected = @min(app.selected + app.visible_rows, last),
        .enter => app.stars[app.selected] = !app.stars[app.selected],
        .char => |ch| {
            if (ch != ' ') return;
            app.stars[app.selected] = !app.stars[app.selected];
        },
        .text => |text| {
            // A terminal reports Space as printable text rather than a key.
            if (!std.mem.eql(u8, text, " ")) return;
            app.stars[app.selected] = !app.stars[app.selected];
        },
        else => return,
    }
    event.preventDefault();
    event.stopPropagation();
}
