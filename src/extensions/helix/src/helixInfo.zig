// Native adaptation of Helix KeyTrieNode::infobox, helix-view/src/info.rs
// and helix-term/src/ui/info.rs. The built-in maps have static ASCII labels.
// The window reserves Minecode's single status row. Native cell borders
// occupy no layout cells, so keep the title and body in their own rows.
const std = @import("std");
const ui = @import("ui");
const engine = @import("../../../vs/editor/contrib/helix/browser/helixEngine.zig");
const keymap = @import("../../../vs/editor/contrib/modal/common/keymap.zig");
const api = @import("../../../vs/workbench/api/common/extensionApi.zig");

const Row = struct { keys: []const u8, description: []const u8 };

fn matchRows() []const Row {
    comptime var rows: []const Row = &.{};
    for (engine.match_bindings) |binding| {
        rows = rows ++ [_]Row{.{ .keys = &[_]u8{binding[0]}, .description = binding[1].label() }};
    }
    return rows;
}

// commands.rs select_textobject and SURROUND_HELP_TEXT. Structural objects
// use Minecode's language providers. Only list supported objects and pairs.
const objects = [_]Row{
    .{ .keys = "w", .description = "Word" },
    .{ .keys = "W", .description = "WORD" },
    .{ .keys = "p", .description = "Paragraph" },
    .{ .keys = "t", .description = "Type definition" },
    .{ .keys = "f", .description = "Function" },
    .{ .keys = "a", .description = "Argument/parameter" },
    .{ .keys = "c", .description = "Comment" },
    .{ .keys = "T", .description = "Test" },
    .{ .keys = "e", .description = "Data structure entry" },
    .{ .keys = "m", .description = "Closest surrounding pair" },
    .{ .keys = " ", .description = "Or a bracket or quote character" },
};
const pairs = [_]Row{
    .{ .keys = "m", .description = "Nearest matching pair" },
    .{ .keys = "( or )", .description = "Parentheses" },
    .{ .keys = "{ or }", .description = "Curly braces" },
    .{ .keys = "< or >", .description = "Angled brackets" },
    .{ .keys = "[ or ]", .description = "Square brackets" },
    .{ .keys = " ", .description = "Or another character" },
};

fn charName(ch: u8) []const u8 {
    return if (ch == ' ') "space" else &[_]u8{ch};
}

fn viewKey(key: engine.ViewKey) []const u8 {
    return switch (key) {
        .char => |ch| charName(ch),
        .ctrl => |ch| "C-" ++ charName(ch),
        .backspace => "backspace",
    };
}

fn viewRows() []const Row {
    comptime var rows: []const Row = &.{};
    for (engine.view_bindings) |binding| {
        const keys = viewKey(binding.key) ++ if (binding.alias) |alias| ", " ++ viewKey(alias) else "";
        rows = rows ++ [_]Row{.{ .keys = keys, .description = binding.command.label() }};
    }
    return rows;
}

fn bracketRows(forward: bool) []const Row {
    comptime var rows: []const Row = &.{};
    for (engine.bracket_bindings) |binding| {
        const command = if (forward) binding.right else binding.left;
        rows = rows ++ [_]Row{.{ .keys = charName(binding.key), .description = command.label() }};
    }
    return rows;
}

fn gotoRows(extend: bool) []const Row {
    comptime var rows: []const Row = &.{};
    for (engine.goto_bindings) |binding| {
        rows = rows ++ [_]Row{.{
            .keys = &[_]u8{binding.key},
            .description = if (binding.command(extend)) |cmd| cmd.label() else "Restore previous selections",
        }};
    }
    return rows;
}

fn spaceRows(empty: bool) []const Row {
    comptime var rows: []const Row = &.{};
    for (engine.space_bindings) |binding| {
        if (empty and !binding.availableWithoutBuffer()) continue;
        const key = if (binding.alt) "A-" ++ &[_]u8{binding.key} else &[_]u8{binding.key};
        rows = rows ++ [_]Row{.{ .keys = key, .description = if (binding.command) |cmd| cmd.label() else "Window" }};
    }
    return rows;
}

fn windowRows(empty: bool) []const Row {
    comptime var rows: []const Row = &.{};
    const bindings = keymap.windowBindings(.helix);
    for (bindings, 0..) |binding, index| {
        const action = binding[1];
        for (bindings[0..index]) |prior| {
            if (prior[1] == action) break;
        } else {
            var keys: []const u8 = "";
            for (bindings[index..]) |other| {
                if (other[1] != action) continue;
                if (keys.len != 0) keys = keys ++ ", ";
                keys = keys ++ &[_]u8{@intCast(other[0])};
            }
            const description = if (action == .equalize) "Equalize split sizes" else @field(engine.Command, @tagName(action)).label();
            rows = rows ++ [_]Row{.{ .keys = keys, .description = description }};
        }
    }
    if (empty) return rows;
    for (engine.window_files) |entry| {
        rows = rows ++ [_]Row{.{ .keys = &[_]u8{entry[0]}, .description = entry[1].label() }};
    }
    return rows;
}

const Info = struct {
    title: []const u8,
    text: []const u8,
    width: usize,
    height: usize,

    fn init(title: []const u8, rows: []const Row) Info {
        var key_width: usize = 0;
        var description_width: usize = 0;
        for (rows) |row| {
            key_width = @max(key_width, row.keys.len);
            description_width = @max(description_width, row.description.len);
        }
        var text: []const u8 = "";
        for (rows, 0..) |row, index| {
            if (index != 0) text = text ++ "\n";
            text = text ++ row.keys;
            for (row.keys.len..key_width + 2) |_| text = text ++ " ";
            text = text ++ row.description;
        }
        return .{ .title = title, .text = text, .width = key_width + 2 + description_width + 4, .height = rows.len + 2 };
    }

    fn layout(self: Info, root: *ui.Node, area: api.WindowOverlay.Area) !void {
        const width = @min(area.cols, self.width);
        const height = @min(area.rows, self.height);
        if (width < 5 or height < 3) return root.setStyle(.{ .display = .none });
        const foreground = ui.Color{ .r = 0xeb, .g = 0xdb, .b = 0xb2 };
        try root.setStyle(.{
            .position = .absolute,
            .z_index = std.math.maxInt(i32),
            .pointer_events = .none,
            .left = .{ .cells = @floatFromInt(area.cols - width) },
            .top = .{ .cells = @floatFromInt(area.rows - height) },
            .width = .{ .cells = @floatFromInt(width) },
            .height = .{ .cells = @floatFromInt(height) },
            .background = area.quick_input_background,
            .color = foreground,
            .overflow = .hidden,
        });
        if (root.firstChild() == null) {
            const body = try root.ownerDocument().createElement(.div);
            errdefer body.remove();
            _ = try body.appendText(self.text);
            const title = try root.ownerDocument().createElement(.span);
            errdefer title.remove();
            _ = try title.appendText(self.title);
            _ = try root.appendChild(body);
            _ = try root.appendChild(title);
        }
        const inset: f32 = if (area.cell_borders) 1 else 0;
        try root.firstChild().?.setStyle(.{
            .width = .{ .cells = @floatFromInt(width - 4) },
            .height = .{ .cells = @floatFromInt(height - 2) },
            .border = ui.EdgeDecl.all(1),
            .border_color = foreground,
            .padding = .{ .left = 1 + inset, .right = 1 + inset, .top = inset, .bottom = inset },
            .white_space = .pre,
            .overflow = .hidden,
        });
        try root.lastChild().?.setStyle(.{
            .position = .absolute,
            .left = .{ .cells = 1 },
            .top = .{ .cells = 0 },
            .width = .{ .cells = @floatFromInt(@min(self.title.len, width - 2)) },
            .height = .{ .cells = 1 },
            .background = area.quick_input_background,
            .overflow = .hidden,
        });
    }
};

fn overlay(comptime title: []const u8, comptime rows: []const Row) api.WindowOverlay {
    return .{ .layout = struct {
        fn layout(root: *ui.Node, area: api.WindowOverlay.Area) !void {
            const info = comptime Info.init(title, rows);
            try info.layout(root, area);
        }
    }.layout };
}

pub const Menu = enum {
    goto,
    goto_select,
    empty_goto,
    empty_space,
    empty_window,
    space,
    window,
    match,
    inside,
    around,
    surround_add,
    surround_delete,
    surround_replace,
    replace_with,
    view,
    left_bracket,
    right_bracket,

    pub fn isEmptyGroup(self: Menu) bool {
        return self == .empty_goto or self == .empty_space or self == .empty_window;
    }

    pub fn widget(self: Menu) api.WindowOverlay {
        @setEvalBranchQuota(10000);
        return switch (self) {
            .goto => overlay("Goto", comptime gotoRows(false)),
            .goto_select => overlay("Goto", comptime gotoRows(true)),
            .empty_goto => overlay("Goto", &.{.{ .keys = "w", .description = engine.Command.goto_word.label() }}),
            .empty_space => overlay("Space", comptime spaceRows(true)),
            .space => overlay("Space", comptime spaceRows(false)),
            .window => overlay("Window", comptime windowRows(false)),
            .empty_window => overlay("Window", comptime windowRows(true)),
            .match => overlay("Match", comptime matchRows()),
            .inside => overlay("Match inside", &objects),
            .around => overlay("Match around", &objects),
            .surround_add => overlay("Surround selections with", pairs[1..]),
            .surround_delete => overlay("Delete surrounding pair of", &pairs),
            .surround_replace => overlay("Replace surrounding pair of", &pairs),
            .replace_with => overlay("Replace with a pair of", pairs[1..]),
            .view => overlay("View", comptime viewRows()),
            .left_bracket => overlay("Left bracket", comptime bracketRows(false)),
            .right_bracket => overlay("Right bracket", comptime bracketRows(true)),
        };
    }
};

// Workbench chords already use normalized dispatch keys. Never interpret
// raw input independently of the keybinding service.
pub fn forEmptyGroup(chords: []const api.CurrentChord) ?Menu {
    const eql = std.mem.eql;
    if (chords.len == 1) {
        if (eql(u8, chords[0].keypress, "Space")) return .empty_space;
        if (eql(u8, chords[0].keypress, "ctrl+W")) return .empty_window;
        if (eql(u8, chords[0].keypress, "G")) return .empty_goto;
    }
    if (chords.len == 2 and eql(u8, chords[0].keypress, "Space") and eql(u8, chords[1].keypress, "W")) return .empty_window;
    return null;
}

pub fn forEngine(owner: *const engine.HelixEngine) ?Menu {
    return switch (owner.mode) {
        .goto_mode => if (owner.minor_select) .goto_select else .goto,
        .space_mode => .space,
        .window_mode => .window,
        .match_mode => if (owner.pending_text_object) |around| (if (around) .around else .inside) else .match,
        .surround_add => .surround_add,
        .surround_delete => .surround_delete,
        .surround_replace => if (owner.surround) |state| (if (state.first == null) .surround_replace else .replace_with) else null,
        .view_mode => .view,
        .left_bracket_mode => .left_bracket,
        .right_bracket_mode => .right_bracket,
        else => null,
    };
}
