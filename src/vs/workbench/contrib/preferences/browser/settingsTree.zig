// Port of the group and setting row presentation in
// `src/vs/workbench/contrib/preferences/browser/settingsTree.ts`.
// Heights and wrapping use terminal cells. The same measured row determines
// control placement, pointer hit testing and scroll bounds.
// SelectBoxList option details use wrapped plain text in the terminal popup.
const ui = @import("ui");
const ThemeColors = @import("../../../browser/themeColors.zig").ThemeColors;
const icon_presentation = @import("../../../../platform/theme/common/iconPresentation.zig");
const Toggle = @import("../../../../base/browser/ui/toggle/toggle.zig").Toggle;
const std = @import("std");
const configuration = @import("../../../../platform/configuration/common/configuration.zig");
const markdown = @import("../../../../editor/common/markdown/markdownTerminalRenderer.zig");
const models = @import("settingsTreeModels.zig");
const Element = models.SettingsTreeElement;
const Items = @import("settingsWidgets.zig").Items;
const indicators = @import("settingsEditorSettingIndicators.zig");

pub const Row = struct {
    kind: models.Kind,
    element: *Element,
    top: usize,
    height: usize,
    title: []const []const markdown.Span,
    description: []const []const markdown.Span = &.{},
    control_line: usize = 0,
    deprecation: []const []const markdown.Span = &.{},
    boolean: bool = false,
    items: ?Items = null,

    /// Reserve one cell for the checkbox and one space before its label.
    pub fn descriptionInset(self: *const Row) usize {
        return if (self.boolean) 2 else 0;
    }

    pub fn measure(arena: std.mem.Allocator, io: std.Io, element: *Element, top: usize, width: usize) !Row {
        const indicators_text = try indicators.SettingsTreeIndicatorsLabel.label(arena, element);
        var title_parts = [_]markdown.Span{
            .{ .text = element.label },
            .{ .text = " " },
            .{ .text = indicators_text, .style = .{ .italic = true, .bold = false } },
        };
        const title_lines = try markdown.wrapLine(arena, .{ .spans = if (indicators_text.len == 0) title_parts[0..1] else &title_parts }, width);
        var row: Row = .{ .kind = element.kind, .element = element, .top = top, .height = title_lines.len, .title = title_lines };
        const setting = element.setting orelse {
            // One cell row of bottom padding replaces the larger group heading font.
            row.height += 1;
            return row;
        };
        row.boolean = setting.value_type == .boolean;
        const description_width = width -| row.descriptionInset();
        row.description = try descriptionLines(arena, io, element.description, setting.description_is_markdown, description_width, true);
        row.control_line = title_lines.len + if (row.boolean) @as(usize, 0) else row.description.len;
        row.height = title_lines.len + (if (row.boolean) @max(row.description.len, 1) else row.description.len + 1) + 1;
        row.items = try Items.fromSetting(arena, setting, element.value, element.default_value, element.is_configured);
        if (row.items) |items| {
            if (items.hasHeader()) {
                row.control_line += 1;
                row.height += 1;
            }
            row.height += items.count();
        }
        if (setting.deprecation_message) |message| {
            if (message.len > 0) {
                row.deprecation = try descriptionLines(arena, io, &.{message}, setting.deprecation_message_is_markdown, width -| 2, true);
                row.height += row.deprecation.len;
            }
        }
        return row;
    }
};

fn descriptionLines(arena: std.mem.Allocator, io: std.Io, description: []const []const u8, is_markdown: bool, width: usize, linkify: bool) ![]const []const markdown.Span {
    var lines: std.ArrayList([]const markdown.Span) = .empty;
    if (is_markdown and description.len > 0) {
        const source = try std.mem.join(arena, "\n", description);
        var content = try markdown.parseDocument(arena, io, try fixSettingLinks(arena, source, linkify), .{});
        defer content.deinit();
        for (content.lines) |line| {
            const wrapped = try markdown.wrapLine(arena, line, width);
            for (wrapped) |spans| {
                const copy = try arena.dupe(markdown.Span, spans);
                for (copy) |*span| {
                    span.text = try arena.dupe(u8, span.text);
                    if (span.link) |target| span.link = try arena.dupe(u8, target);
                    span.image = null;
                }
                try lines.append(arena, copy);
            }
        }
    } else if (description.len != 1 or description[0].len != 0) {
        for (description) |line| try lines.appendSlice(arena, try wrapText(arena, line, width));
    }
    return lines.items;
}

fn wrapText(arena: std.mem.Allocator, text: []const u8, width: usize) ![]const []const markdown.Span {
    var spans = [_]markdown.Span{.{ .text = text }};
    return markdown.wrapLine(arena, .{ .spans = &spans }, width);
}

// Upstream fixSettingLinks recognizes a setting ID between quoted # markers.
fn fixSettingLinks(arena: std.mem.Allocator, source: []const u8, linkify: bool) ![]const u8 {
    var result: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < source.len) {
        const quote = source[i];
        if ((quote == '`' or quote == '\'') and i + 1 < source.len and source[i + 1] == '#') {
            const start = i + 2;
            var end = start;
            while (end < source.len and source[end] != '#' and source[end] != quote and !std.ascii.isWhitespace(source[end])) end += 1;
            if (end > start and end + 1 < source.len and source[end] == '#' and source[end + 1] == quote) {
                const key = source[start..end];
                const label = try models.settingKeyToDisplayFormat(arena, key, "", false);
                if (linkify) {
                    try result.print(arena, "[{s}: {s}](#{s})", .{ label.category, label.label, key });
                } else {
                    try result.print(arena, "\"{s}: {s}\"", .{ label.category, label.label });
                }
                i = end + 2;
                continue;
            }
        }
        try result.append(arena, source[i]);
        i += 1;
    }
    return result.items;
}

// SettingEnumRenderer uses the contributed label when present. Literal line
// endings must be escaped in both the closed control and its options.
pub fn enumLabel(arena: std.mem.Allocator, setting: *const models.ISetting, value: std.json.Value) ![]const u8 {
    if (setting.enum_item_labels) |labels| {
        for (setting.enum_values orelse &.{}, 0..) |option, i| {
            if (i < labels.len and labels[i].len > 0 and configuration.jsonValuesEqual(option, value)) return labels[i];
        }
    }
    const text = if (value == .string) value.string else try std.json.Stringify.valueAlloc(arena, value, .{});
    if (std.mem.indexOfAny(u8, text, "\r\n") == null) return text;
    const escaped = try std.mem.replaceOwned(u8, arena, text, "\r", "\\r");
    return std.mem.replaceOwned(u8, arena, escaped, "\n", "\\n");
}

test "Settings enum displays line endings on one row" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const setting = models.ISetting{ .key = "files.eol", .enum_values = &.{ .{ .string = "\r\n" }, .{ .string = "auto" } } };
    try std.testing.expectEqualStrings("\\r\\n", try enumLabel(arena.allocator(), &setting, .{ .string = "\r\n" }));
}

/// Both controls send the selected setting value through the configuration editor.
pub const SettingChange = struct {
    context: *anyopaque,
    update: *const fn (*anyopaque, []const u8, std.json.Value) void,
};

pub const SettingBoolRenderer = struct {
    change: SettingChange,
    key: []const u8,

    pub fn render(arena: std.mem.Allocator, parent: *ui.Node, row: Row, x: usize, y: usize, color: ui.Color, palette: ?*const ThemeColors, change: SettingChange) !*Toggle {
        const binding = try arena.create(SettingBoolRenderer);
        binding.* = .{ .change = change, .key = row.element.setting.?.key };
        const value = row.element.value;
        const checked = icon_presentation.checkboxIcon(true);
        const unchecked = icon_presentation.checkboxIcon(false);
        const toggle = try Toggle.create(arena, parent, binding.key, value != null and value.?.* == .bool and value.?.bool, .{
            .checked = if (palette) |p| p.icon(checked) else checked.fallback,
            .unchecked = if (palette) |p| p.icon(unchecked) else unchecked.fallback,
        }, .{
            .position = .absolute,
            .left = .{ .cells = @floatFromInt(x) },
            .top = .{ .cells = @floatFromInt(y) },
            .width = .{ .cells = 2 },
            .height = .{ .cells = 1 },
            .color = color,
            .pointer = .pointer,
        }, .{ .context = binding, .change = onChange });
        try toggle.node.setAttribute("id", binding.key);
        return toggle;
    }

    fn onChange(context: ?*anyopaque, event: *ui.UiEvent) void {
        const self: *SettingBoolRenderer = @ptrCast(@alignCast(context.?));
        self.change.update(self.change.context, self.key, .{ .bool = event.target.?.isChecked() });
    }
};

pub const SettingEnumRenderer = struct {
    control: *ui.Select,
    change: SettingChange,
    key: []const u8,
    values: []const std.json.Value,

    // Upstream's 320px control occupies approximately 40 monospace cells.
    pub const max_width = 40;

    fn optionDescription(arena: std.mem.Allocator, io: std.Io, setting: *const models.ISetting, index: usize, width: usize) ![]const u8 {
        const descriptions = setting.enum_descriptions orelse return "";
        if (index >= descriptions.len or descriptions[index].len == 0) return "";
        const lines = try descriptionLines(arena, io, &.{descriptions[index]}, setting.enum_descriptions_are_markdown, width, false);
        var text: std.ArrayList(u8) = .empty;
        for (lines, 0..) |line, i| {
            if (i != 0) try text.append(arena, '\n');
            for (line) |span| try text.appendSlice(arena, span.text);
        }
        return text.items;
    }

    pub fn render(arena: std.mem.Allocator, io: std.Io, parent: *ui.Node, row: Row, x: usize, y: usize, width: usize, fg: ui.Color, palette: ?*const ThemeColors, change: SettingChange) !*ui.Select {
        const doc = parent.ownerDocument();
        const setting = row.element.setting.?;
        const values = setting.enum_values orelse &.{};
        var typed_values: std.ArrayList(std.json.Value) = .empty;
        var options: std.ArrayList(ui.SelectOption) = .empty;
        const default = row.element.default_value;
        const created_default = for (values) |value| {
            if (default) |item| if (configuration.jsonValuesEqual(value, item.*)) break false;
        } else true;
        if (created_default) {
            try typed_values.append(arena, try configuration.cloneValue(arena, if (default) |item| item.* else .null));
            const text = try enumValueText(arena, default);
            try options.append(arena, .{ .label = text, .value = text, .decorator_right = "default" });
        }
        var selected: usize = 0;
        const control_width = @max(1, @min(width, max_width) -| 2);
        for (values, 0..) |value, index| {
            if (row.element.value) |current| {
                if (configuration.jsonValuesEqual(value, current.*)) selected = options.items.len;
            }
            try typed_values.append(arena, try configuration.cloneValue(arena, value));
            try options.append(arena, .{
                .label = try enumLabel(arena, setting, value),
                .value = try enumValueText(arena, &value),
                .description = try optionDescription(arena, io, setting, index, @max(1, control_width -| 2)),
                .decorator_right = if (default != null and configuration.jsonValuesEqual(value, default.?.*)) "default" else "",
            });
        }
        const control = try arena.create(ui.Select);
        control.* = ui.Select.init(arena);
        errdefer control.deinit();
        control.borderless = true;
        control.color = if (palette) |pal| pal.colorOr("settings.dropdownForeground", fg) else fg;
        control.background = if (palette) |pal| pal.color("settings.dropdownBackground", .{ 60, 60, 60 }) else .{ .r = 60, .g = 60, .b = 60 };
        control.popup_background = control.background;
        control.popup_color = control.color;
        control.popup_border_color = if (palette) |pal| pal.color("settings.dropdownListBorder", .{ 110, 110, 110 }) else fg;
        control.popup_active_background = if (palette) |pal|
            pal.colorOr("quickInputList.focusBackground", pal.color("list.activeSelectionBackground", .{ 4, 57, 94 }))
        else
            .{ .r = 4, .g = 57, .b = 94 };
        control.popup_active_color = if (palette) |pal|
            pal.colorOr("quickInputList.focusForeground", pal.colorOr("list.activeSelectionForeground", fg))
        else
            fg;
        try control.setOptions(options.items);
        _ = control.select(selected);
        const node = try control.build(doc, control_width);
        try node.setAttribute("aria-label", setting.key);
        var style = node.style();
        style.position = .absolute;
        style.left = .{ .cells = @floatFromInt(x) };
        style.top = .{ .cells = @floatFromInt(y) };
        try node.setStyle(style);
        _ = try parent.appendChild(node);
        const binding = try arena.create(SettingEnumRenderer);
        binding.* = .{ .control = control, .change = change, .key = setting.key, .values = typed_values.items };
        try node.addEventListener(.{ .context = binding, .change = onChange });
        return control;
    }

    fn onChange(ctx: ?*anyopaque, _: *ui.UiEvent) void {
        const self: *SettingEnumRenderer = @ptrCast(@alignCast(ctx.?));
        const index = self.control.selectedIndex() orelse return;
        if (index >= self.values.len) return;
        self.change.update(self.change.context, self.key, self.values[index]);
    }

    fn enumValueText(arena: std.mem.Allocator, value: ?*const std.json.Value) ![]const u8 {
        const v = value orelse return "undefined";
        return if (v.* == .string) v.string else std.json.Stringify.valueAlloc(arena, v.*, .{});
    }
};
