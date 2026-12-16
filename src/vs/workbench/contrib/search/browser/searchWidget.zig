// Terminal adaptation of the input half of
// `src/vs/workbench/contrib/search/browser/searchWidget.ts`.
//
// The browser widget is a DOM form with a search input, replace input, option
// toggles and the query-details file-pattern inputs. The terminal version
// mounts the form below its sidebar or editor container. Each InputBox
// keeps its input element when the surrounding toolbar changes.
// The results tree is painted separately by `searchViewTerminal.zig` because a
// terminal search panel is a fixed sidebar, not a browser overflow container.
// Option icons are `ui.Icon` elements: the library sizes the glyph (Nerd Font
// private-use artwork is two cells) and the widget only paints color,
// background, underline and the hover state.

const std = @import("std");
const Allocator = std.mem.Allocator;
const ui = @import("ui");
const css = @import("media/searchview_css.zig");
const editor_css = @import("../../../../editor/browser/editorCss.zig");

const keys = @import("../../../../base/common/keyCodes.zig");
const base_actions = @import("searchActionsBase.zig");
const TerminalView = @import("searchViewTerminal.zig").SearchView;

// searchWidget.ts registers Replace All as a command with a keybinding.
pub const replace_all_action = blk: {
    var action = base_actions.withKeybinding(
        base_actions.viewAction("search.action.replaceAll", "Replace All", .active, TerminalView.commandReplaceAll, .{}),
        .{ .primary = keys.KeyMod.CtrlCmd | base_actions.alt_enter },
        &base_actions.replace_all_when,
    );
    action.f1 = false;
    break :blk action;
};

// Ctrl+R is a terminal shortcut. Inside Search it takes precedence over
// the window's Open Recent and development Reload Window defaults.
pub const toggle_replace_action = blk: {
    var action = base_actions.viewAction("search.action.toggleReplace", "Toggle Replace", .active, TerminalView.commandToggleReplace, .{});
    action.f1 = false;
    action.keybindings = &.{.{
        .id = action.command.id,
        .weight = 251,
        .when = &base_actions.search_focus,
        .bindings = .{
            .primary = keys.KeyMod.CtrlCmd | @backingInt(keys.KeyCode.KeyR),
            .secondary = &.{keys.KeyMod.CtrlCmd | keys.KeyMod.Shift | @backingInt(keys.KeyCode.KeyR)},
        },
    }};
    break :blk action;
};

pub const Field = enum { search, replace, includes, excludes };
pub const Option = enum { match_case, whole_word, regex, preserve_case };

pub const Colors = struct {
    background: ui.Color = .{ .r = 30, .g = 30, .b = 33 },
    foreground: ui.Color = .{ .r = 220, .g = 220, .b = 220 },
    input_background: ui.Color = .{ .r = 43, .g = 43, .b = 45 },
    input_foreground: ui.Color = .{ .r = 220, .g = 220, .b = 220 },
    placeholder: ui.Color = .{ .r = 140, .g = 140, .b = 148 },
    border: ui.Color = .{ .r = 70, .g = 70, .b = 75 },
    focus_border: ui.Color = .{ .r = 80, .g = 130, .b = 180 },
    hover: ui.Color = .{ .r = 60, .g = 60, .b = 64 },
    /// `inputOption.hoverBackground`, the `:hover` background of the upstream
    /// `Toggle`. It differs from the toolbar hover used by plain buttons.
    option_hover: ui.Color = .{ .r = 60, .g = 60, .b = 64 },
    option_active: ui.Color = .{ .r = 62, .g = 72, .b = 94 },
    option_foreground: ui.Color = .{ .r = 245, .g = 245, .b = 245 },
    disabled: ui.Color = .{ .r = 140, .g = 140, .b = 148 },
    icons: ?icon_presentation.IIconPresenter = null,
};

/// Resolved option artwork and whether it is the plain fallback. A codicon
/// glyph already contains the whole-word underline, so the cell underline is
/// only drawn for the fallback text.
const IconText = struct {
    text: []const u8,
    fallback: bool,
};

fn iconText(colors: Colors, value: icon_presentation.Icon) IconText {
    const icons = colors.icons orelse return .{ .text = value.fallback, .fallback = true };
    const text = icons.resolveIcon(value);
    return .{ .text = text, .fallback = std.mem.eql(u8, text, value.fallback) };
}

const codicons = @import("../../../../base/common/codicons.zig");
const icon_presentation = @import("../../../../platform/theme/common/iconPresentation.zig");
const search_editor_css = @import("../../searchEditor/browser/media/searchEditor_css.zig");

pub const Callbacks = struct {
    context: *anyopaque,
    on_change: ?*const fn (context: *anyopaque, field: Field, value: []const u8) void = null,
    on_submit: ?*const fn (context: *anyopaque, field: Field) void = null,
    on_escape: ?*const fn (context: *anyopaque, field: Field) void = null,
    on_toggle: ?*const fn (context: *anyopaque, option: Option) void = null,
    on_toggle_replace: ?*const fn (context: *anyopaque) void = null,
    on_toggle_details: ?*const fn (context: *anyopaque) void = null,
    on_use_excludes: ?*const fn (context: *anyopaque) void = null,
    on_context: ?*const fn (context: *anyopaque) void = null,
    on_replace_all: ?*const fn (context: *anyopaque) void = null,
};

pub const Layout = struct {
    height: usize = 0,
    search_y: usize = css.widgets_padding_top,
    replace_y: ?usize = null,
    more_y: usize = 0,
    includes_y: ?usize = null,
    excludes_y: ?usize = null,
};

pub const Control = enum { toggle_replace, match_case, whole_word, regex, preserve_case, replace_all, more, use_excludes, context_lines, toggle_context };

const FieldContext = struct {
    widget: *SearchWidget,
    field: Field,
};

pub const SearchWidget = struct {
    allocator: Allocator,
    search: ui.InputBox,
    replace: ui.InputBox,
    includes: ui.InputBox,
    excludes: ui.InputBox,
    contexts: [4]FieldContext,
    editor_mode: bool = false,
    context_enabled: bool = false,
    context_lines: ui.InputBox,
    callbacks: ?Callbacks = null,
    focus_field: Field = .search,
    focus_control: ?Control = null,
    /// Whether the search view (not just the pointer) owns input focus. The
    /// Search view sets this from its panel/results focus state; a row hover
    /// must never change it.
    focused: bool = false,
    replace_visible: bool = false,
    details_visible: bool = false,
    match_case: bool = false,
    whole_word: bool = false,
    regex: bool = false,
    preserve_case: bool = false,
    use_excludes: bool = true,
    element: ?*ui.Node = null,
    pending_focus: bool = false,
    on_replace_toggled: @import("../../../../base/common/event.zig").Emitter(void),
    on_did_height_change: @import("../../../../base/common/event.zig").Emitter(void),
    layout: Layout = .{},
    colors: Colors = .{},
    cell_borders: bool = false,
    replace_all_enabled: bool = false,
    controls: [std.enums.values(Control).len]?*ui.Node = @splat(null),
    nodes: [4]?*ui.Node = @splat(null),
    input_rows: [4]?*ui.Node = @splat(null),
    /// The sidebar still presents its form with the results. The editor
    /// instead receives layout, theme, focus and input events directly.
    last_render_signature: ?u64 = null,

    pub fn init(allocator: Allocator) !*SearchWidget {
        const self = try allocator.create(SearchWidget);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .search = ui.InputBox.init(allocator),
            .replace = ui.InputBox.init(allocator),
            .includes = ui.InputBox.init(allocator),
            .excludes = ui.InputBox.init(allocator),
            .contexts = undefined,
            .on_replace_toggled = .init(allocator),
            .on_did_height_change = .init(allocator),
            .context_lines = ui.InputBox.init(allocator),
        };
        for (0..4) |index| {
            self.contexts[index] = .{ .widget = self, .field = @fromBackingInt(@intCast(index)) };
        }
        self.configureInput(&self.search, &self.contexts[0], "Search");
        self.configureInput(&self.replace, &self.contexts[1], "Replace");
        self.configureInput(&self.includes, &self.contexts[2], "e.g. *.ts, src/**/include");
        self.configureInput(&self.excludes, &self.contexts[3], "e.g. *.ts, src/**/exclude");
        return self;
    }

    fn configureInput(self: *SearchWidget, box: *ui.InputBox, context: *FieldContext, placeholder_text: []const u8) void {
        _ = self;
        box.placeholder = placeholder_text;
        box.placeholder_when_focused = true;
        box.callback_context = context;
        box.on_change = onInputChange;
        box.on_enter = onInputEnter;
        box.on_escape = onInputEscape;
    }

    pub fn deinit(self: *SearchWidget) void {
        if (self.element) |element| {
            element.remove();
            element.release();
        }
        self.on_replace_toggled.deinit();
        self.on_did_height_change.deinit();
        self.search.deinit();
        self.replace.deinit();
        self.includes.deinit();
        self.excludes.deinit();
        self.context_lines.deinit();
        self.allocator.destroy(self);
    }

    pub fn setCopySupport(self: *SearchWidget, support: *const ui.text_selection.CopySupport) void {
        inline for (.{ "search", "replace", "includes", "excludes", "context_lines" }) |field| {
            @field(self, field).copy_support = support;
        }
    }

    pub fn input(self: *SearchWidget, field: Field) *ui.InputBox {
        return switch (field) {
            .search => &self.search,
            .replace => &self.replace,
            .includes => &self.includes,
            .excludes => &self.excludes,
        };
    }

    pub fn value(self: *SearchWidget, field: Field) []const u8 {
        return self.input(field).getValue();
    }

    pub fn setValue(self: *SearchWidget, field: Field, text: []const u8) !void {
        const box = self.input(field);
        try box.setValue(text);
        self.refreshInput(box);
    }

    pub fn setReplaceVisible(self: *SearchWidget, visible: bool) void {
        if (self.replace_visible == visible) return;
        self.replace_visible = visible;
        if (!visible) {
            if (self.focus_field == .replace) self.focusField(.search);
            if (self.focus_control == .preserve_case or self.focus_control == .replace_all) self.focus_control = null;
        }
        self.on_replace_toggled.fire({}) catch {};
    }

    pub fn setDetailsVisible(self: *SearchWidget, visible: bool) void {
        if (self.details_visible == visible) return;
        self.details_visible = visible;
        if (!self.details_visible and (self.focus_field == .includes or self.focus_field == .excludes)) {
            self.focusField(.search);
        }
        // The terminal hosts the pattern inputs in the same query form.
        self.on_did_height_change.fire({}) catch {};
    }

    pub fn focusField(self: *SearchWidget, field: Field) void {
        self.focus_field = field;
        self.focus_control = null;
        self.updateInputFocus();
    }

    pub fn setFocused(self: *SearchWidget, focused: bool) void {
        if (self.focused == focused) return;
        self.focused = focused;
        self.updateInputFocus();
    }

    fn updateInputFocus(self: *SearchWidget) void {
        self.pending_focus = false;
        self.updateControls();
        inline for ([_]Field{ .search, .replace, .includes, .excludes }) |field| {
            self.setBoxFocus(self.input(field), self.focused and self.focus_control == null and self.focus_field == field);
        }
        self.setBoxFocus(&self.context_lines, self.focused and self.focus_control == .context_lines);
        // Icon controls in the query form share a single keyboard target.
        if (self.editor_mode) if (self.element) |form| {
            if (self.focused and self.focus_control != null and self.focus_control != .context_lines) {
                _ = form.focus();
            } else form.blur();
        };
    }

    fn setBoxFocus(self: *SearchWidget, box: *ui.InputBox, wanted: bool) void {
        if (box.currentNode()) |node| {
            const was_focused = box.focused;
            defer if (was_focused != box.focused) self.refreshInput(box);
            if (wanted) {
                self.pending_focus = !node.focus();
            } else node.blur();
        } else if (wanted) self.pending_focus = true;
    }

    pub fn selectAll(self: *SearchWidget, field: Field) void {
        const box = self.input(field);
        box.selectAll();
        self.refreshInput(box);
    }

    // Both forms own retained InputBoxes. Edits and selection changes
    // use the width assigned by the last layout.
    fn refreshInput(_: *SearchWidget, box: *ui.InputBox) void {
        if (box.currentNode() != null) box.render(box.last_width) catch {};
    }

    pub fn setReplaceAllActionState(self: *SearchWidget, enabled: bool) void {
        if (self.replace_all_enabled == enabled) return;
        self.replace_all_enabled = enabled;
        self.updateControls();
    }

    pub fn updateControls(self: *SearchWidget) void {
        for (self.input_rows, 0..) |maybe, index| {
            const row = maybe orelse continue;
            const focused = self.focused and @backingInt(self.focus_field) == index;
            row.setStyleField(.border_color, if (focused) self.colors.focus_border else self.colors.border) catch {};
        }
        for (self.controls, 0..) |maybe, index| {
            const node = maybe orelse continue;
            const control: Control = @fromBackingInt(@intCast(index));
            const focused = self.focused and self.focus_control == control;
            const checked = switch (control) {
                .context_lines => {
                    node.setStyleField(.border_color, if (focused) self.colors.focus_border else self.colors.border) catch {};
                    continue;
                },
                .toggle_context => self.context_enabled,
                .use_excludes => self.use_excludes,
                .match_case => self.match_case,
                .whole_word => self.whole_word,
                .regex => self.regex,
                .preserve_case => self.preserve_case,
                .more, .toggle_replace, .replace_all => false,
            };
            const enabled = control != .replace_all or self.replace_all_enabled;
            var style = node.style();
            style.pointer = if (enabled) .pointer else .default;
            style.background = if (focused) self.colors.focus_border else if (checked) self.colors.option_active else null;
            style.color = if (!enabled) self.colors.disabled else if (checked) self.colors.option_foreground else self.colors.foreground;
            node.setStyle(style) catch {};
            const hover = switch (control) {
                .more, .toggle_context, .toggle_replace, .replace_all => self.colors.hover,
                else => self.colors.option_hover,
            };
            node.setHoverStyle(if (!enabled or checked) null else .{ .background = hover }) catch {};
        }
    }

    pub fn detach(self: *SearchWidget) void {
        if (self.element) |element| element.remove();
    }

    const FocusTarget = union(enum) {
        field: Field,
        control: Control,
    };

    pub fn cycleFocus(self: *SearchWidget, backwards: bool) bool {
        const order = [_]FocusTarget{
            .{ .control = .toggle_replace },
            .{ .field = .search },
            .{ .field = .replace },
            .{ .control = .match_case },
            .{ .control = .whole_word },
            .{ .control = .regex },
            .{ .control = .context_lines },
            .{ .control = .toggle_context },
            .{ .control = .preserve_case },
            .{ .control = .replace_all },
            .{ .control = .more },
            .{ .field = .includes },
            .{ .field = .excludes },
            .{ .control = .use_excludes },
        };
        var targets: [order.len]FocusTarget = undefined;
        var count: usize = 0;
        var index: usize = 0;
        for (order) |target| {
            switch (target) {
                .field => |field| {
                    if (field == .replace and !self.replace_visible) continue;
                    if ((field == .includes or field == .excludes) and !self.details_visible) continue;
                    if (self.focus_control == null and self.focus_field == field) index = count;
                },
                .control => |control| {
                    if (self.controlRect(control) == null) continue;
                    if (control == .replace_all and !self.replace_all_enabled) continue;
                    if (self.focus_control == control) index = count;
                },
            }
            targets[count] = target;
            count += 1;
        }
        if (self.editor_mode and ((backwards and index == 0) or (!backwards and index + 1 == count))) return false;
        const next = if (backwards) (index + count - 1) % count else (index + 1) % count;
        switch (targets[next]) {
            .field => |field| self.focusField(field),
            .control => |control| {
                self.focus_control = control;
                self.updateInputFocus();
            },
        }
        return true;
    }

    pub fn computeLayout(self: *const SearchWidget) Layout {
        const search_y: usize = css.widgets_padding_top;
        const more_y = search_y + 1 + @intFromBool(self.replace_visible);
        return .{
            .height = more_y + @as(usize, if (self.details_visible) 4 else 1),
            .search_y = search_y,
            .replace_y = if (self.replace_visible) search_y + 1 else null,
            .more_y = more_y,
            .includes_y = if (self.details_visible) more_y + 1 else null,
            .excludes_y = if (self.details_visible) more_y + 3 else null,
        };
    }

    pub fn render(self: *SearchWidget, parent: *ui.Node, left: usize, top: usize, width: usize, height: usize) !void {
        const layout = self.computeLayout();
        self.layout = layout;
        const doc = parent.ownerDocument();
        const root = self.element orelse create: {
            _ = try doc.registerSheet(css.sheet);
            _ = try doc.registerSheet(search_editor_css.sheet);
            const node = try doc.createElement(.div);
            try node.addClass(css.Class.search_view);
            if (self.editor_mode) {
                node.setFocusable(true);
                try node.setTabIndex(-1);
            }
            self.element = node.retain();
            break :create node;
        };
        if (root.parent != parent) _ = try parent.appendChild(root);
        try root.setStyle(.{
            .position = .absolute,
            .left = cells(left),
            .top = cells(top),
            .width = cells(width),
            .height = cells(@min(height, layout.height)),
            .z_index = 1,
            .overflow = .hidden,
            .background = self.colors.background,
            .color = self.colors.foreground,
        });
        const signature = if (self.editor_mode) null else self.renderSignature(width, layout);
        if (signature != null and signature == self.last_render_signature) return;
        self.last_render_signature = null;
        self.nodes = @splat(null);
        self.input_rows = @splat(null);
        self.controls = @splat(null);
        const previous = root.firstChild();
        const content = try appendElement(doc, root, null, .{ .position = .relative, .width = .{ .percent = 100 }, .height = cells(layout.height) });
        errdefer content.remove();
        if (self.editor_mode) try root.addClass(search_editor_css.Class.search_editor);
        const widgets = try appendElement(doc, content, .search_widgets_container, .{
            .padding = .{ .top = css.widgets_padding_top },
            .height = cells(layout.more_y - layout.search_y),
        });
        const widget = try appendElement(doc, widgets, .search_widget, .{
            .height = cells(layout.more_y - layout.search_y),
        });
        const context_width = search_editor_css.context_width + search_editor_css.context_toggle_width + 2 * search_editor_css.context_gap;
        const show_context = self.editor_mode and width >= context_width + 10;
        try self.renderSearchInput(doc, widget, width - if (show_context) @as(usize, context_width) else 0);
        if (show_context) try self.renderContextControls(doc, widget, width);
        if (!self.editor_mode) {
            try self.renderReplaceInput(doc, widget, width);
            const toggle = try appendElement(doc, widget, .toggle_replace_button, .{});
            try self.renderButton(toggle, .toggle_replace, iconText(self.colors, icon_presentation.disclosureIcon(self.replace_visible)).text, false, true);
        }

        const details = try appendElement(doc, content, .query_details, .{
            .height = cells(layout.height - layout.more_y),
        });
        const more = try appendElement(doc, details, .more, .{
            .top = cells(0),
            .left = cells(width -| (css.widgets_right + css.icon_button_width)),
        });
        try self.renderButton(more, .more, iconText(self.colors, icon_presentation.codicon(codicons.Codicon.ellipsis, "…")).text, false, true);
        if (self.details_visible) try self.renderQueryDetails(doc, details, width);

        if (previous) |old| old.remove();
        if (self.pending_focus) self.updateInputFocus();
        self.last_render_signature = signature;
    }

    fn hashInput(hasher: *std.hash.Wyhash, box: *const ui.InputBox) void {
        hasher.update(box.getValue());
        hasher.update(std.mem.asBytes(&box.cursor));
        hasher.update(std.mem.asBytes(&box.anchor));
        hasher.update(std.mem.asBytes(&box.scroll_x.offset));
        if (box.flash.active()) {
            hasher.update(std.mem.asBytes(&box.flashed_range.start));
            hasher.update(std.mem.asBytes(&box.flashed_range.end));
            hasher.update(std.mem.asBytes(&box.flash_colors));
        }
        hasher.update(&[_]u8{ @intFromBool(box.focused), @intFromBool(box.enabled) });
    }

    fn renderSignature(self: *const SearchWidget, width: usize, layout: Layout) u64 {
        var hasher = std.hash.Wyhash.init(0);
        hasher.update(std.mem.asBytes(&width));
        hasher.update(std.mem.asBytes(&layout));
        hasher.update(std.mem.asBytes(&self.colors));
        hasher.update(&[_]u8{
            @intFromBool(self.editor_mode),
            @intFromBool(self.context_enabled),
            @intFromBool(self.focused),
            @intFromBool(self.replace_visible),
            @intFromBool(self.details_visible),
            @intFromBool(self.match_case),
            @intFromBool(self.whole_word),
            @intFromBool(self.regex),
            @intFromBool(self.preserve_case),
            @intFromBool(self.use_excludes),
            @intFromBool(self.cell_borders),
            @intFromBool(self.replace_all_enabled),
            @backingInt(self.focus_field),
        });
        if (self.focus_control) |control| hasher.update(&.{@backingInt(control)}) else hasher.update(&.{255});
        hashInput(&hasher, &self.search);
        hashInput(&hasher, &self.replace);
        hashInput(&hasher, &self.includes);
        hashInput(&hasher, &self.excludes);
        hashInput(&hasher, &self.context_lines);
        return hasher.final();
    }

    fn mountInput(box: *ui.InputBox, holder: *ui.Node, width: usize) !*ui.Node {
        const node = if (box.currentNode()) |node| node else try box.build(holder.ownerDocument(), width);
        _ = try holder.appendChild(node);
        try box.render(width);
        return node;
    }

    fn renderSearchInput(self: *SearchWidget, doc: *ui.Document, widget: *ui.Node, width: usize) !void {
        const row_width = width -| (css.input_indent + css.widgets_right);
        const row = try appendElement(doc, widget, .search_container, self.inputStyle(.search, 0, row_width));
        const options = [_]struct { control: Control, icon: IconText, checked: bool }{
            .{ .control = .match_case, .icon = iconText(self.colors, icon_presentation.codicon(codicons.Codicon.caseSensitive, "Aa")), .checked = self.match_case },
            .{ .control = .whole_word, .icon = iconText(self.colors, icon_presentation.codicon(codicons.Codicon.wholeWord, "ab")), .checked = self.whole_word },
            .{ .control = .regex, .icon = iconText(self.colors, icon_presentation.codicon(codicons.Codicon.regex, ".*")), .checked = self.regex },
        };
        const option_stride = css.icon_button_width;
        const option_count: usize = @min(options.len, row_width / option_stride);
        const input_width = row_width -| (option_count * option_stride);
        try self.appendInput(doc, row, .search, input_width);
        for (options[0..option_count], 0..) |option, index| {
            try self.appendOption(row, .{ .left = input_width + index * option_stride }, option.control, option.icon, option.checked);
        }
    }

    fn renderContextControls(self: *SearchWidget, doc: *ui.Document, widget: *ui.Node, width: usize) !void {
        const right = width - css.widgets_right;
        const toggle_x = right - search_editor_css.context_toggle_width;
        const input_x = toggle_x - search_editor_css.context_gap - search_editor_css.context_width;
        const number_box = try appendElement(doc, widget, null, .{
            .left = cells(input_x),
            .top = cells(0),
            .background = self.colors.input_background,
            .border = if (self.cell_borders) ui.EdgeDecl.all(1) else null,
            .border_style = .rounded,
            .border_color = if (self.focused and self.focus_control == .context_lines) self.colors.focus_border else self.colors.border,
        });
        try number_box.addClass(search_editor_css.Class.context_lines_input);
        self.context_lines.color = self.colors.input_foreground;
        _ = try mountInput(&self.context_lines, number_box, search_editor_css.context_width);
        self.controls[@backingInt(Control.context_lines)] = number_box;

        const toggle = try appendElement(doc, widget, null, .{ .left = cells(toggle_x), .top = cells(0) });
        try toggle.addClass(search_editor_css.Class.context_lines_toggle);
        try self.renderButton(toggle, .toggle_context, iconText(self.colors, icon_presentation.codicon(codicons.Codicon.listSelection, "C")).text, self.context_enabled, true);
    }

    pub fn contextLines(self: *SearchWidget) usize {
        if (!self.editor_mode or !self.context_enabled) return 0;
        return std.fmt.parseInt(u16, self.context_lines.getValue(), 10) catch 0;
    }

    fn renderReplaceInput(self: *SearchWidget, doc: *ui.Document, widget: *ui.Node, width: usize) !void {
        const row_width = width -| (css.input_indent + css.widgets_right);
        const row = try appendElement(doc, widget, .replace_container, .{ .top = cells(1), .width = cells(row_width) });
        if (!self.replace_visible) {
            try row.addClass(css.Class.disabled);
            return;
        }
        const action_width: usize = if (row_width >= 2) 2 else 0;
        const box_width = row_width - action_width;
        const box = try appendElement(doc, row, .replace_input, self.inputStyle(.replace, 0, box_width));
        const option_width: usize = if (box_width >= 2) 2 else 0;
        try self.appendInput(doc, box, .replace, box_width - option_width);
        if (option_width != 0) try self.appendOption(box, .{ .end = box_width }, .preserve_case, iconText(self.colors, icon_presentation.codicon(codicons.Codicon.preserveCase, "AB")), self.preserve_case);
        if (action_width == 0) return;
        const action = try appendElement(doc, row, .replace_action_bar, .{
            .top = cells(0),
            .left = cells(box_width),
            .right = cells(0),
            .width = cells(action_width),
        });
        try self.renderButton(action, .replace_all, iconText(self.colors, icon_presentation.codicon(codicons.Codicon.replaceAll, "⇄")).text, false, self.replace_all_enabled);
    }

    fn renderQueryDetails(self: *SearchWidget, doc: *ui.Document, details: *ui.Node, width: usize) !void {
        const row_width = width -| (css.input_indent + css.widgets_right);
        for ([_]Field{ .includes, .excludes }, 0..) |field, index| {
            const y = index * 2;
            const heading = try appendElement(doc, details, .file_types_heading, .{
                .top = cells(y),
                .width = cells(if (index == 0) row_width -| css.icon_button_width else row_width),
            });
            _ = try heading.appendChild(try doc.createText(if (field == .includes) "files to include" else "files to exclude"));
            const row = try appendElement(doc, details, .file_types, self.inputStyle(field, y + 1, row_width));
            const option_width: usize = if (field == .excludes and row_width >= css.icon_button_width) css.icon_button_width else 0;
            try self.appendInput(doc, row, field, row_width - option_width);
            // Upstream's `Codicon.exclude` (a gear with a minus badge), not the
            // plain settings gear: this control disables exclude settings and
            // ignore files rather than opening a settings menu.
            if (option_width != 0) try self.appendOption(row, .{ .end = row_width }, .use_excludes, iconText(self.colors, icon_presentation.codicon(codicons.Codicon.exclude, "⚙")), self.use_excludes);
        }
    }

    fn inputStyle(self: *const SearchWidget, field: Field, y: usize, width: usize) ui.Style {
        return .{
            .top = cells(y),
            .width = cells(width),
            .background = self.colors.input_background,
            .border = if (self.cell_borders) ui.EdgeDecl.all(1) else null,
            .border_style = .rounded,
            .border_color = if (self.focused and self.focus_field == field) self.colors.focus_border else self.colors.border,
        };
    }

    fn appendInput(self: *SearchWidget, doc: *ui.Document, parent: *ui.Node, field: Field, width: usize) !void {
        if (width == 0) return;
        const box = self.input(field);
        box.color = self.colors.input_foreground;
        box.placeholder_color = self.colors.placeholder;
        const holder = try appendElement(doc, parent, null, .{
            .position = .absolute,
            .left = cells(0),
            .top = cells(0),
            .width = cells(width),
            .height = cells(1),
            .overflow = .hidden,
        });
        const node = try mountInput(box, holder, width);
        self.nodes[@backingInt(field)] = node;
        self.input_rows[@backingInt(field)] = parent;
    }

    const OptionPlacement = union(enum) {
        left: usize,
        /// Align the icon's right edge with a container of this width.
        end: usize,
    };

    fn appendOption(self: *SearchWidget, parent: *ui.Node, placement: OptionPlacement, control: Control, icon: IconText, checked: bool) !void {
        // The icon element is the control: `ui.Icon` computes its cell width
        // from the library's icon-width policy (a Nerd Font glyph is two cells), so
        // the caller never passes a slot width and only paints the element.
        var style = ui.Style{
            .position = .absolute,
            .top = cells(0),
            .color = if (checked) self.colors.option_foreground else self.colors.foreground,
            .background = if (self.focused and self.focus_control == control)
                self.colors.focus_border
            else if (checked)
                self.colors.option_active
            else
                null,
            .underline = control == .whole_word and icon.fallback,
            .pointer = .pointer,
        };
        switch (placement) {
            .left => |x| style.left = cells(x),
            .end => {},
        }
        const node = try ui.Icon.create(parent, icon.text, style);
        switch (placement) {
            .left => {},
            .end => |container| {
                var placed = node.style();
                const width = placed.width.?.cells;
                placed.left = .{ .cells = @as(f32, @floatFromInt(container)) - width };
                try node.setStyle(placed);
            },
        }
        // The upstream Toggle paints its checked state with an inline
        // background, and an inline declaration beats the `:hover` rule. A
        // checked option therefore keeps its active background under the
        // pointer; only an unchecked option shows the hover background.
        if (!checked) try node.setHoverStyle(.{ .background = self.colors.option_hover });
        self.controls[@backingInt(control)] = node;
    }

    fn renderButton(self: *SearchWidget, button: *ui.Node, control: Control, icon: []const u8, checked: bool, enabled: bool) !void {
        var style = button.style();
        style.display = .flex;
        style.align_items = .center;
        style.justify_content = .center;
        style.pointer = if (enabled) .pointer else .default;
        style.color = if (!enabled) self.colors.disabled else if (checked) self.colors.option_foreground else self.colors.foreground;
        style.background = if (self.focused and self.focus_control == control)
            self.colors.focus_border
        else if (checked)
            self.colors.option_active
        else
            null;
        try button.setStyle(style);
        // A checked toggle keeps its active background under the pointer, as
        // the upstream Toggle sets that background inline.
        if (enabled and !checked) try button.setHoverStyle(.{ .background = self.colors.hover });
        _ = try ui.Icon.create(button, icon, .{});
        self.controls[@backingInt(control)] = button;
    }

    pub fn controlRect(self: *const SearchWidget, control: Control) ?ui.Rect {
        const node = self.controls[@backingInt(control)] orelse return null;
        const rect = node.boundingRect();
        if (rect.floatW() == 0 or rect.floatH() == 0) return null;
        const origin = self.element.?.boundingRect();
        return ui.Rect.fromFloats(rect.floatX() - origin.floatX(), rect.floatY() - origin.floatY(), rect.floatW(), rect.floatH());
    }

    pub fn clearHover(self: *SearchWidget) void {
        const root = self.element orelse return;
        var target = root.ownerDocument().hover_target;
        while (target) |node| : (target = node.parent) {
            if (node == root) {
                _ = root.ownerDocument().clearHover();
                return;
            }
        }
    }

    pub fn pointerAt(self: *SearchWidget, x: usize, y: usize) ui.Pointer {
        const root = self.element orelse return .default;
        const origin = root.boundingRect();
        return (root.ownerDocument().defaultView().?.pointerAt(origin.x.snap() + x, origin.y.snap() + y) catch null) orelse .default;
    }

    pub fn handleMouse(self: *SearchWidget, local_x: usize, local_y: usize, local_event: *ui.MouseEvent) bool {
        const root = self.element orelse return false;
        const surface = root.ownerDocument().defaultView().?;
        const origin = root.boundingRect();
        const x = origin.x.snap() + local_x;
        const y = origin.y.snap() + local_y;
        var translated = local_event.*;
        translated.x = x;
        translated.y = y;
        const event = &translated;
        _ = surface.updateHoverAt(x, y) catch false;
        const activating = (event.kind == .down or event.kind == .click) and event.button != .right and event.button != .middle;
        for (self.controls, 0..) |optional, index| {
            const node = optional orelse continue;
            if (!contains(node, x, y)) continue;
            const control: Control = @fromBackingInt(@intCast(index));
            if (control == .context_lines) {
                if (activating) {
                    self.focus_control = .context_lines;
                    self.updateInputFocus();
                }
                if (self.context_lines.handleMouse(event)) self.refreshInput(&self.context_lines);
            } else if (activating) self.activate(control);
            return true;
        }
        for (self.nodes, 0..) |optional, index| {
            const node = optional orelse continue;
            if (!contains(node, x, y)) continue;
            const field: Field = @fromBackingInt(@intCast(index));
            if (activating) self.focusField(field);
            if (event.kind == .move and field != self.focus_field) return true;
            const box = self.input(field);
            if (box.handleMouse(event)) self.refreshInput(box);
            return true;
        }
        return false;
    }

    fn activate(self: *SearchWidget, control: Control) void {
        defer self.updateControls();
        const callbacks = self.callbacks orelse return;
        switch (control) {
            .context_lines => {},
            .toggle_context => {
                self.context_enabled = !self.context_enabled;
                if (callbacks.on_context) |callback| callback(callbacks.context);
            },
            .toggle_replace => if (callbacks.on_toggle_replace) |callback| callback(callbacks.context),
            .more => if (callbacks.on_toggle_details) |callback| callback(callbacks.context),
            .replace_all => if (self.replace_all_enabled) {
                if (callbacks.on_replace_all) |callback| callback(callbacks.context);
            },
            .use_excludes => {
                self.use_excludes = !self.use_excludes;
                if (callbacks.on_use_excludes) |callback| callback(callbacks.context);
            },
            .match_case, .whole_word, .regex, .preserve_case => {
                if (control != .preserve_case) self.focusField(.search);
                if (callbacks.on_toggle) |callback| callback(callbacks.context, switch (control) {
                    .match_case => .match_case,
                    .whole_word => .whole_word,
                    .regex => .regex,
                    .preserve_case => .preserve_case,
                    else => unreachable,
                });
            },
        }
    }

    pub fn handleKey(self: *SearchWidget, event: *ui.KeyEvent) bool {
        if (self.focus_control) |control| {
            if (control == .context_lines) {
                if (event.key == .enter) {
                    if (self.callbacks) |callbacks| {
                        if (callbacks.on_context) |callback| callback(callbacks.context);
                    }
                    return true;
                }
                if (event.key == .char and !event.mods.ctrl and !event.mods.alt and
                    (event.key.char < '0' or event.key.char > '9')) return true;
                return self.inputKey(&self.context_lines, event);
            }
            if (event.mods.ctrl or event.mods.alt) return false;
            if (event.key == .enter or (event.key == .char and event.key.char == ' ')) self.activate(control);
            return event.key != .up and event.key != .down;
        }
        return self.inputKey(self.input(self.focus_field), event);
    }

    fn inputKey(self: *SearchWidget, box: *ui.InputBox, event: *ui.KeyEvent) bool {
        const handled = box.handleKey(event);
        if (handled) self.refreshInput(box);
        return handled;
    }

    fn onInputChange(context: ?*anyopaque, text: []const u8) void {
        const field_context: *FieldContext = @ptrCast(@alignCast(context orelse return));
        field_context.widget.callbacksChanged(field_context.field, text);
    }

    fn onInputEnter(context: ?*anyopaque) void {
        const field_context: *FieldContext = @ptrCast(@alignCast(context orelse return));
        const callbacks = field_context.widget.callbacks orelse return;
        if (callbacks.on_submit) |callback| callback(callbacks.context, field_context.field);
    }

    fn onInputEscape(context: ?*anyopaque) void {
        const field_context: *FieldContext = @ptrCast(@alignCast(context orelse return));
        const callbacks = field_context.widget.callbacks orelse return;
        if (callbacks.on_escape) |callback| callback(callbacks.context, field_context.field);
    }

    fn callbacksChanged(self: *SearchWidget, field: Field, text: []const u8) void {
        const callbacks = self.callbacks orelse return;
        if (callbacks.on_change) |callback| callback(callbacks.context, field, text);
    }
};

fn cells(value: usize) ui.Dimension {
    return .{ .cells = @floatFromInt(value) };
}

fn appendElement(doc: *ui.Document, parent: ?*ui.Node, class: ?css.Class, style: ui.Style) !*ui.Node {
    const node = try doc.createElement(.div);
    if (class) |value| try node.addClass(value);
    try node.setStyle(style);
    if (parent) |container| _ = try container.appendChild(node);
    return node;
}

fn contains(node: *ui.Node, x: usize, y: usize) bool {
    const rect = node.boundingRect();
    return x >= rect.x.snap() and x < rect.right().snap() and
        y >= rect.y.snap() and y < rect.bottom().snap();
}

fn renderTest(widget: *SearchWidget, window: *ui.Window, width: usize) !void {
    const doc = window.document();
    if (doc.root == null) doc.setRoot(try doc.createElement(.div));
    try widget.render(doc.root.?, 0, 0, width, doc.rows);
    try window.paintFrame();
}

test "SearchWidget: renders search row and toggle controls" {
    const allocator = std.testing.allocator;
    var window = try ui.Window.init(std.testing.allocator, .{ .cols = 40, .rows = 12 });
    defer window.deinit();
    const widget = try SearchWidget.init(allocator);
    defer widget.deinit();

    try renderTest(widget, &window, 28);
    const row = try window.grid().rowText(allocator, widget.layout.search_y);
    defer allocator.free(row);
    try std.testing.expect(std.mem.indexOf(u8, row, "Search") != null);
    try std.testing.expect(std.mem.indexOf(u8, row, "Aa") != null);
    try std.testing.expect(std.mem.indexOf(u8, row, ".*") != null);

    // The plain whole-word fallback is underlined; a resolved codicon is not.
    const word = widget.controlRect(.whole_word).?;
    try std.testing.expect(window.grid().attrs[window.grid().index(word.x.snap(), word.y.snap())] & ui.cell.Attr.underline != 0);

    try std.testing.expectEqual(widget.layout.search_y + 1, widget.layout.more_y);
    const more = try window.grid().rowText(allocator, widget.layout.more_y);
    defer allocator.free(more);
    try std.testing.expect(std.mem.indexOf(u8, more, "…") != null);
    try std.testing.expect(widget.controls[@backingInt(Control.more)].?.hasClass(css.Class.more));
    try std.testing.expect(widget.controlRect(.replace_all) == null);
    const collapsed_toggle = widget.controlRect(.toggle_replace).?;
    try std.testing.expectEqual(@as(f64, 1), collapsed_toggle.floatH());

    widget.replace_visible = true;
    try renderTest(widget, &window, 28);
    const replace_row = try window.grid().rowText(allocator, widget.layout.replace_y.?);
    defer allocator.free(replace_row);
    try std.testing.expect(std.mem.indexOf(u8, replace_row, "Replace") != null);
    try std.testing.expect(std.mem.indexOf(u8, replace_row, "AB") != null);
    try std.testing.expect(std.mem.indexOf(u8, replace_row, "⇄") != null);
    try std.testing.expectEqual(widget.layout.replace_y.? + 1, widget.layout.more_y);

    // Upstream centers the 16px toggle over the whole search+replace block.
    // A cell grid cannot center between rows, so the open/close icon keeps the
    // collapsed cell instead of following the replace input onto the second row.
    const expanded_toggle = widget.controlRect(.toggle_replace).?;
    try std.testing.expectEqual(collapsed_toggle.x.snap(), expanded_toggle.x.snap());
    try std.testing.expectEqual(collapsed_toggle.y.snap(), expanded_toggle.y.snap());
    const search_row = try window.grid().rowText(allocator, widget.layout.search_y);
    defer allocator.free(search_row);
    try std.testing.expect(std.mem.indexOf(u8, search_row, "▾") != null);
    try std.testing.expect(std.mem.indexOf(u8, replace_row, "▾") == null);
}

test "SearchWidget: centers and aligns Search Editor icon buttons" {
    var window = try ui.Window.init(std.testing.allocator, .{ .cols = 40, .rows = 12 });
    defer window.deinit();
    const widget = try SearchWidget.init(std.testing.allocator);
    defer widget.deinit();
    widget.editor_mode = true;
    widget.context_enabled = true;
    widget.setDetailsVisible(true);
    try renderTest(widget, &window, 40);

    const grid = window.grid();
    const right: usize = 40 - css.widgets_right;
    const buttons = [_]struct { control: Control, icon: u32 }{
        .{ .control = .toggle_context, .icon = 'C' },
        .{ .control = .more, .icon = '…' },
    };
    for (buttons) |button| {
        const rect = widget.controlRect(button.control).?;
        const left = rect.x.snap();
        const y = rect.y.snap();
        try std.testing.expectEqual(right, rect.right().snap());
        try std.testing.expectEqual(@as(usize, 3), right - left);
        try std.testing.expectEqual(button.icon, grid.cluster[grid.index(left + 1, y)]);
    }

    // The excludes toggle is an icon control: it is flush with the row edge
    // and takes exactly the glyph's measured cells.
    const gear = widget.controlRect(.use_excludes).?;
    const gear_left = gear.x.snap();
    const gear_y = gear.y.snap();
    try std.testing.expectEqual(right, gear.right().snap());
    try std.testing.expectEqual(@as(f64, 1), gear.floatW());
    try std.testing.expectEqual(@as(u32, '⚙'), grid.cluster[grid.index(gear_left, gear_y)]);
}

test "SearchWidget: resolved option glyphs use the library two-cell width" {
    var window = try ui.Window.init(std.testing.allocator, .{ .cols = 40, .rows = 12 });
    defer window.deinit();
    const widget = try SearchWidget.init(std.testing.allocator);
    defer widget.deinit();
    widget.match_case = true;
    widget.whole_word = true;
    widget.regex = true;

    const Presenter = struct {
        fn resolve(_: *anyopaque, _: icon_presentation.Icon) []const u8 {
            return "\u{eab1}";
        }
    };
    var context: u8 = 0;
    widget.colors.icons = .{ .context = &context, .resolve = Presenter.resolve };
    try renderTest(widget, &window, 28);

    const grid = window.grid();
    const active = ui.cell.packColor(widget.colors.option_active);
    for ([_]Control{ .match_case, .whole_word, .regex }) |control| {
        const rect = widget.controlRect(control).?;
        const x = rect.x.snap();
        const y = rect.y.snap();
        // Nerd Font private-use artwork is two cells even though wcwidth
        // reports the codepoint as one ambiguous cell.
        try std.testing.expectEqual(@as(f64, 2), rect.floatW());
        try std.testing.expectEqual(@as(u32, 0xeab1), grid.cluster[grid.index(x, y)]);
        try std.testing.expectEqual(active, grid.bg[grid.index(x, y)]);
        try std.testing.expectEqual(active, grid.bg[grid.index(x + 1, y)]);
        // A resolved whole-word codicon already carries its underline.
        try std.testing.expectEqual(@as(u16, 0), grid.attrs[grid.index(x, y)] & ui.cell.Attr.underline);
    }
    try std.testing.expectEqual(
        @as(f64, 3),
        widget.controlRect(.whole_word).?.floatX() - widget.controlRect(.match_case).?.floatX(),
    );
}

test "SearchWidget: mouse clicks toggle options and place the caret" {
    const allocator = std.testing.allocator;
    var window = try ui.Window.init(std.testing.allocator, .{ .cols = 40, .rows = 12 });
    defer window.deinit();
    const widget = try SearchWidget.init(allocator);
    defer widget.deinit();

    const State = struct { option: ?Option = null };
    var state = State{};
    widget.callbacks = .{ .context = &state, .on_toggle = struct {
        fn callback(context: *anyopaque, value: Option) void {
            const typed: *State = @ptrCast(@alignCast(context));
            typed.option = value;
        }
    }.callback };
    try renderTest(widget, &window, 28);
    const rect = widget.controlRect(.regex).?;
    var event = ui.MouseEvent{ .kind = .down, .x = rect.x.snap(), .y = rect.y.snap(), .button = .left };
    try std.testing.expect(widget.handleMouse(event.x, event.y, &event));
    try std.testing.expectEqual(Option.regex, state.option.?);
}

test "SearchWidget: hover does not move input focus, press does" {
    const allocator = std.testing.allocator;
    var window = try ui.Window.init(std.testing.allocator, .{ .cols = 40, .rows = 12 });
    defer window.deinit();
    const widget = try SearchWidget.init(allocator);
    defer widget.deinit();

    widget.setFocused(true);
    widget.replace_visible = true;
    widget.focusField(.replace);
    try renderTest(widget, &window, 28);
    try std.testing.expect(!widget.search.focused);
    try std.testing.expect(widget.replace.focused);

    // Idle motion over the search row is hover only.
    var move = ui.MouseEvent{ .kind = .move, .x = 3, .y = widget.layout.search_y };
    try std.testing.expect(widget.handleMouse(move.x, move.y, &move));
    try std.testing.expectEqual(Field.replace, widget.focus_field);
    try renderTest(widget, &window, 28);
    try std.testing.expect(!widget.search.focused);
    try std.testing.expect(widget.replace.focused);

    // A press moves the caret and the keyboard to the search field.
    var down = ui.MouseEvent{ .kind = .down, .x = 3, .y = widget.layout.search_y, .button = .left };
    try std.testing.expect(widget.handleMouse(down.x, down.y, &down));
    try std.testing.expectEqual(Field.search, widget.focus_field);
    var key = ui.KeyEvent{ .key = .{ .char = 'x' } };
    try std.testing.expect(widget.handleKey(&key));
    try std.testing.expectEqualStrings("x", widget.value(.search));
    try renderTest(widget, &window, 28);
    try std.testing.expect(widget.search.focused);
    try std.testing.expect(!widget.replace.focused);

    // The view owning no input focus hides the caret without forgetting the
    // last field.
    widget.setFocused(false);
    try renderTest(widget, &window, 28);
    try std.testing.expect(!widget.search.focused);
    try std.testing.expectEqual(Field.search, widget.focus_field);
}

test "SearchWidget: sidebar edits and replace actions update before the next layout" {
    const allocator = std.testing.allocator;
    var window = try ui.Window.init(allocator, .{ .cols = 40, .rows = 12 });
    defer window.deinit();
    const widget = try SearchWidget.init(allocator);
    defer widget.deinit();
    widget.setReplaceVisible(true);
    try renderTest(widget, &window, 32);
    const action = widget.controls[@backingInt(Control.replace_all)].?;
    try std.testing.expectEqual(widget.colors.disabled, action.style().color.?);
    widget.setReplaceAllActionState(true);
    try std.testing.expectEqual(widget.colors.foreground, action.style().color.?);
    widget.setFocused(true);
    try widget.setValue(.search, "query");
    try window.paintFrame();
    const row = try window.grid().rowText(allocator, widget.layout.search_y);
    defer allocator.free(row);
    try std.testing.expect(std.mem.indexOf(u8, row, "query") != null);
    widget.setReplaceAllActionState(false);
    try std.testing.expectEqual(widget.colors.disabled, action.style().color.?);
}

test "SearchWidget: an unchanged frame keeps its retained nodes" {
    const allocator = std.testing.allocator;
    var window = try ui.Window.init(std.testing.allocator, .{ .cols = 40, .rows = 12 });
    defer window.deinit();
    const widget = try SearchWidget.init(allocator);
    defer widget.deinit();

    try renderTest(widget, &window, 32);
    const more = widget.controls[@backingInt(Control.more)].?;
    const search_box = widget.search.currentNode().?;
    try renderTest(widget, &window, 32);
    try std.testing.expectEqual(more, widget.controls[@backingInt(Control.more)].?);
    try std.testing.expectEqual(search_box, widget.search.currentNode().?);

    // A state change rebuilds the tree and updates the signature.
    widget.match_case = true;
    try renderTest(widget, &window, 32);
    try std.testing.expect(widget.last_render_signature != null);
}

test "SearchWidget: narrow toolbar gives the input the remaining columns" {
    var window = try ui.Window.init(std.testing.allocator, .{ .cols = 40, .rows = 12 });
    defer window.deinit();
    const widget = try SearchWidget.init(std.testing.allocator);
    defer widget.deinit();
    widget.replace_visible = true;
    for ([_]usize{ 28, 16, 12, 28 }) |width| {
        try renderTest(widget, &window, width);
        const first = widget.controlRect(.match_case).?;
        const second = widget.controlRect(.whole_word).?;
        const third = widget.controlRect(.regex).?;
        try std.testing.expectEqual(@as(f64, 3), second.floatX() - first.floatX());
        try std.testing.expectEqual(@as(f64, 3), third.floatX() - second.floatX());
        try std.testing.expectEqual(@as(f64, 2), first.floatW());
        try std.testing.expectEqual(@as(f64, 2), widget.controlRect(.replace_all).?.floatW());
    }
}

test "SearchWidget: a checked toggle keeps its active background under the pointer" {
    var window = try ui.Window.init(std.testing.allocator, .{ .cols = 40, .rows = 12 });
    defer window.deinit();
    const widget = try SearchWidget.init(std.testing.allocator);
    defer widget.deinit();
    widget.use_excludes = true;
    widget.details_visible = true;
    try renderTest(widget, &window, 40);

    const gear = widget.controlRect(.use_excludes).?;
    var move = ui.MouseEvent{ .kind = .move, .x = gear.x.snap(), .y = gear.y.snap() };
    try std.testing.expect(widget.handleMouse(move.x, move.y, &move));
    try renderTest(widget, &window, 40);
    // The upstream Toggle writes its checked background inline, so the
    // `inputOption.hoverBackground` rule cannot hide it while hovering.
    try std.testing.expectEqual(
        ui.cell.packColor(widget.colors.option_active),
        window.grid().bg[window.grid().index(move.x, move.y)],
    );

    // An unchecked toggle still shows the input option hover background.
    widget.use_excludes = false;
    try renderTest(widget, &window, 40);
    try std.testing.expect(widget.handleMouse(move.x, move.y, &move));
    try renderTest(widget, &window, 40);
    try std.testing.expectEqual(
        ui.cell.packColor(widget.colors.option_hover),
        window.grid().bg[window.grid().index(move.x, move.y)],
    );
}

test "SearchWidget: the excludes toggle uses the upstream exclude icon" {
    var window = try ui.Window.init(std.testing.allocator, .{ .cols = 40, .rows = 12 });
    defer window.deinit();
    const widget = try SearchWidget.init(std.testing.allocator);
    defer widget.deinit();
    widget.details_visible = true;

    const Recorder = struct {
        excluded: bool = false,
        fn resolve(context: *anyopaque, value: icon_presentation.Icon) []const u8 {
            const self: *@This() = @ptrCast(@alignCast(context));
            if (std.mem.eql(u8, value.theme_icon.id, codicons.Codicon.exclude.id)) self.excluded = true;
            return value.fallback;
        }
    };
    var recorder = Recorder{};
    widget.colors.icons = .{ .context = &recorder, .resolve = Recorder.resolve };
    try renderTest(widget, &window, 40);
    try std.testing.expect(recorder.excluded);
    try std.testing.expect(widget.controlRect(.use_excludes) != null);
}
