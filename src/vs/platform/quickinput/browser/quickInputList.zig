// Terminal quick-pick widget: the TUI view for
// `src/vs/platform/quickinput/browser/quickInput.ts` +
// `quickInputList.ts`.
//
// The picker is a retained div in the workbench document. Its chrome (rounded frame, input row — a real `ui.InputBox` node —
// header/footer, scrollbar and progress) is absolutely positioned in the
// overlay, as is each virtualized Monaco-list row. Inside a row the structure
// follows upstream `quickInputList.ts` and `quickInput.css` through the ported
// `media/quickInput_css.zig` sheet:
//
//   row > entry > label > rows > row > icon + label/description/detail
//         row > keybinding > KeybindingLabel, entry > separator, entry > action bar
//
// `renderDom` rebuilds that subtree only when a state/theme/size fingerprint
// changes. The input element and the retained `ui.ScrollView` that owns the
// list viewport and themed scrollbar survive those updates.
//
// Terminal adaptations: a terminal row is one cell high, so upstream's second
// text row (detail) follows the description on the same row. `text-overflow:
// ellipsis`, opacity, pixel padding and borders are replaced by flex clipping
// and cell metrics. The narrow progress underline fallback (terminals without
// the cell-border pen) is applied to the painted surface grid after the DOM
// paint, because an SGR underline over the existing input glyphs cannot be
// expressed without overwriting them. The rounded frame still uses the native
// cell-border protocol when available and box-drawing glyphs otherwise.
// Multi-select uses one row for the filter, count badge and OK button. The
// badge gives way to the filter on narrow terminals. The list takes keyboard
// focus on navigation, with Ctrl+Space retained as a terminal toggle shortcut.
// Description hovers use the upstream plain-text fallback in a single row.

const std = @import("std");
const Allocator = std.mem.Allocator;
const ui = @import("ui");
const KeybindingLabel = @import("../../../base/browser/ui/keybindingLabel/keybindingLabel.zig").KeybindingLabel;
const OS = @import("../../../base/common/platform.zig").OS;
const list_service = @import("../../list/browser/listService.zig");
const list_widget_mod = @import("../../../base/browser/ui/list/listWidget.zig");
const codicons = @import("../../../base/common/codicons.zig");
const icon_presentation = @import("../../theme/common/iconPresentation.zig");
const QuickPick = @import("./quickInput.zig").QuickPick;

const model = @import("../common/quickInput.zig");
const Match = @import("../../../base/common/filters.zig").Match;
pub const ItemAction = model.ItemAction;
const ScrollbarState = @import("../../../base/browser/ui/scrollbar/scrollbarState.zig").ScrollbarState;
const clock = @import("../../../base/common/timeCompat.zig");
const busy_delay_ms = 800;
const progress_frame_ms = 50;
const scrollbar_hide_ms = 500;
const css = @import("./media/quickInput_css.zig");

const base_background = ui.Color{ .r = 31, .g = 31, .b = 31 };
const base_foreground = ui.Color{ .r = 230, .g = 230, .b = 230 };
const base_dim_foreground = ui.Color{ .r = 145, .g = 145, .b = 158 };
const base_active_background = ui.Color{ .r = 4, .g = 57, .b = 94 };
const base_hover_background = ui.Color{ .r = 52, .g = 58, .b = 74 };

pub const Layout = struct {
    x: usize = 0,
    y: usize = 0,
    width: usize = 0,
    height: usize = 0,
    list_rows: usize = 0,
    inset: usize = 0,
    header_rows: usize = 0,
    footer_rows: usize = 0,
    ok_width: usize = 0,

    fn filterWidth(self: Layout) usize {
        return self.content().width -| (if (self.ok_width > 0) self.ok_width + 1 else 0);
    }

    fn overOk(self: Layout, x: usize, y: usize) bool {
        const inner = self.inputContent();
        return y == inner.y and x >= inner.x + inner.width - self.ok_width and x < inner.x + inner.width;
    }

    fn inputContent(self: Layout) Layout {
        var result = self.content();
        result.y += self.header_rows;
        result.height -|= self.header_rows + self.footer_rows;
        return result;
    }

    fn content(self: Layout) Layout {
        return .{ .x = self.x + self.inset, .y = self.y + self.inset, .width = self.width - 2 * self.inset, .height = self.height - 2 * self.inset, .list_rows = self.list_rows };
    }
};

/// The workbench resolves its palette into the colors the picker paints.
/// Platform code does not depend on a concrete theme implementation.
pub const Styles = struct {
    background: ui.Color = base_background,
    foreground: ui.Color = base_foreground,
    dim_foreground: ui.Color = base_dim_foreground,
    active_background: ui.Color = base_active_background,
    hover_background: ui.Color = base_hover_background,
    focus_border: ui.Color = .{ .r = 0, .g = 122, .b = 204 },
    widget_border: ui.Color = .{ .r = 69, .g = 69, .b = 69 },
    input_background: ui.Color = base_background,
    badge_background: ui.Color = .{ .r = 0, .g = 122, .b = 204 },
    badge_foreground: ui.Color = .{ .r = 255, .g = 255, .b = 255 },
    button_background: ui.Color = .{ .r = 14, .g = 99, .b = 156 },
    button_hover_background: ui.Color = .{ .r = 17, .g = 119, .b = 187 },
    button_foreground: ui.Color = .{ .r = 255, .g = 255, .b = 255 },
    hover_widget_background: ui.Color = .{ .r = 45, .g = 45, .b = 45 },
    hover_widget_foreground: ui.Color = base_foreground,
    picker_group_border: ui.Color = base_dim_foreground,
    keybinding_background: ui.Color = .{ .r = 55, .g = 55, .b = 55 },
    keybinding_foreground: ui.Color = base_foreground,
    progress_background: ui.Color = .{ .r = 14, .g = 112, .b = 192 },
    scrollbar_active_background: ui.Color = .{ .r = 165, .g = 165, .b = 165 },
    scrollbar_hover_background: ui.Color = .{ .r = 130, .g = 130, .b = 130 },
    scrollbar_background: ui.Color = .{ .r = 90, .g = 90, .b = 90 },
};

/// A file row's resolved icon. The workbench owns the file-icon theme and
/// passes the themed or fallback glyph and color for each label.
pub const FileIcon = struct {
    glyph: u21,
    color: ui.Color,
};

pub const FileIconProvider = struct {
    context: *anyopaque,
    resolve: *const fn (*anyopaque, name: []const u8) ?FileIcon,
};

pub const QuickPickWidget = struct {
    allocator: Allocator,
    styles: Styles = .{},
    colors: Styles = .{},
    icon_presenter: ?icon_presentation.IIconPresenter = null,
    open_to_bottom: bool = false,
    focused_action: ?usize = null,
    list_focused: bool = false,
    list_focus: ?list_service.ListFocus = null,
    ok_focused: bool = false,
    focused_button: ?struct { item: ?usize, index: usize } = null,
    progress_frame: ?usize = null,
    scrollbar: ?ScrollbarState = null,
    scrollbar_visible: bool = false,
    scrollbar_hide_at: i64 = 0,
    scroll_by_page: bool = false,
    over_list: bool = false,
    over_thumb: bool = false,
    drag: ?struct { state: ScrollbarState, start_y: usize } = null,
    list_scroll_view: ?*ui.ScrollView = null,
    action_context: ?*anyopaque = null,
    on_action: ?*const fn (*anyopaque, *QuickPick, usize, model.ItemAction) void = null,
    input: ui.InputBox,
    controller: @import("quickInputController.zig").QuickInputController = .{},
    input_row: ?*ui.Node = null,
    dom_fingerprint: u64 = 0,
    dom_dirty: bool = true,
    layout: Layout = .{},
    container_offset: @import("../../layout/browser/layoutService.zig").LayoutOffsetInfo = .{},
    hover_index: ?usize = null,
    description_hover: @import("./quickInput.zig").QuickInputHoverDelegate = .{},
    syncing: bool = false,
    active_picker: ?*QuickPick = null,
    /// Resolved per-row icon presentation supplied by the workbench.
    file_icon_provider: ?FileIconProvider = null,

    pub fn init(allocator: Allocator) !*QuickPickWidget {
        const self = try allocator.create(QuickPickWidget);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .input = ui.InputBox.init(allocator),
        };
        self.input.placeholder_when_focused = true;
        self.input.callback_context = self;
        self.input.on_change = onInputChanged;
        return self;
    }

    pub fn attachList(self: *QuickPickWidget, service: *list_service.ListService) !void {
        if (self.list_focus != null) return;
        self.list_focus = .init(service.allocator);
        errdefer {
            self.list_focus.?.deinit();
            self.list_focus = null;
        }
        const focus = if (self.list_focus) |*value| value else unreachable;
        try service.register(.{
            .context = self,
            .focus = focus,
            .run = runListCommand,
            .update_options = applyListOptions,
            .selection_count = listSelectionCount,
            .multiple_selection_support = false,
            .supports_find = false,
            .scroll_boundary = listScrollBoundary,
            .clear_selection = clearListSelection,
        });
        if (self.list_focused) focus.setFocused(true);
    }

    fn applyListOptions(context: *anyopaque, options: list_widget_mod.OptionsUpdate) !void {
        const self: *QuickPickWidget = @ptrCast(@alignCast(context));
        if (options.scroll_by_page) |value| self.scroll_by_page = value;
    }

    fn listSelectionCount(context: *anyopaque) usize {
        const self: *QuickPickWidget = @ptrCast(@alignCast(context));
        const picker = self.active_picker orelse return 0;
        return if (picker.activeItem() != null) 1 else 0;
    }

    fn clearListSelection(context: *anyopaque, _: bool) void {
        const self: *QuickPickWidget = @ptrCast(@alignCast(context));
        if (self.active_picker) |picker| picker.setActiveIndex(null);
        if (self.list_focus) |*focus| focus.notifySelectionChanged();
    }

    fn listScrollBoundary(context: *anyopaque) list_service.ListScrollBoundary {
        const self: *QuickPickWidget = @ptrCast(@alignCast(context));
        const picker = self.active_picker orelse return .none;
        return list_service.scrollBoundaryFor(
            @floatFromInt(picker.scroll_top),
            @floatFromInt(picker.rows.items.len),
            @floatFromInt(self.layout.list_rows),
        );
    }

    fn notifySelectionChangedIfNeeded(self: *QuickPickWidget, picker: *const QuickPick, had_selection: bool) void {
        if (had_selection == (picker.activeItem() != null)) return;
        if (self.list_focus) |*focus| focus.notifySelectionChanged();
    }

    fn notifyScrollChangedIfNeeded(
        self: *QuickPickWidget,
        picker: *const QuickPick,
        previous_scroll: usize,
        previous_row_count: usize,
        previous_list_rows: usize,
    ) void {
        if (previous_scroll == picker.scroll_top and
            previous_row_count == picker.rows.items.len and
            previous_list_rows == self.layout.list_rows) return;
        if (self.list_focus) |*focus| focus.notifyScrollChanged();
    }

    fn setListFocused(self: *QuickPickWidget, focused: bool) void {
        if (self.list_focused == focused) return;
        self.list_focused = focused;
        if (self.list_focus) |*focus| focus.setFocused(focused);
    }

    fn runListCommand(context: *anyopaque, operation: list_service.Navigation) !void {
        const self: *QuickPickWidget = @ptrCast(@alignCast(context));
        const picker = self.active_picker orelse return;
        var event = ui.KeyEvent{ .key = operation.key() };
        _ = self.handleKey(picker, &event);
    }

    pub fn setStyles(self: *QuickPickWidget, styles: Styles) void {
        self.styles = styles;
        // The fingerprint only tracks the picker's five base colors; the
        // border, keybinding, scrollbar and progress colors need an explicit
        // rebuild when the palette changes.
        self.dom_dirty = true;
    }

    fn resolveColors(self: *const QuickPickWidget) Styles {
        return self.styles;
    }

    pub fn deinit(self: *QuickPickWidget) void {
        if (self.list_scroll_view) |view| self.allocator.destroy(view);
        self.list_scroll_view = null;
        self.description_hover.hide();
        if (self.list_focus) |*focus| focus.deinit();
        self.list_focus = null;
        self.controller.deinit();
        self.input.deinit();
        self.allocator.destroy(self);
    }

    /// Computes the overlay geometry for a viewport and the current items.
    pub fn computeLayout(
        self: *QuickPickWidget,
        picker: *QuickPick,
        cols: usize,
        viewport_rows: usize,
    ) Layout {
        const top = @min(self.container_offset.quick_pick_top, viewport_rows -| 1);
        const rows = viewport_rows - top;
        // Leave room for a 63-cell prompt beside the count and OK on wide screens.
        const max_width: usize = if (picker.can_select_many) 86 else 80;
        var width: usize = @min(cols -| 2, max_width);
        width = @max(width, @min(cols, 20));
        width = @min(width, cols -| 2 * self.container_offset.quick_pick_inset);

        const inset: usize = if (width >= 3 and rows >= 3) 1 else 0;
        const extra = rows -| (1 + 2 * inset);
        const header: usize = if ((picker.title.len > 0 or picker.buttons.len > 0) and extra > 0) 1 else 0;
        const footer: usize = if ((picker.prompt.len > 0 or picker.validation_message.len > 0 or self.focused_button != null) and extra > header) 1 else 0;
        const max_rows: usize = if (picker.can_select_many) @max(1, rows * 2 / 5) else 15;
        const list_rows: usize = @min(picker.rows.items.len, max_rows, extra -| (header + footer));
        const height = @min(rows, 1 + list_rows + header + footer + 2 * inset);
        self.layout = .{
            .inset = inset,
            .x = (cols -| width) / 2,
            .y = top,
            .width = width,
            .height = height,
            .list_rows = list_rows,
            .header_rows = header,
            .footer_rows = footer,
            .ok_width = if (picker.can_select_many and width - 2 * inset >= 8) 4 else 0,
        };
        picker.page_size = @max(list_rows, 1);
        return self.layout;
    }

    pub fn render(self: *QuickPickWidget, parent: *ui.Node, picker: *QuickPick, now: i64) !Layout {
        return self.renderWidget(parent, picker, now, false);
    }

    /// QuickInputController.show fires onShow between mounting the UI and
    /// focusing it. A listener can return focus to the invoking editor.
    pub fn renderForShow(self: *QuickPickWidget, parent: *ui.Node, picker: *QuickPick, now: i64) !void {
        _ = try self.renderWidget(parent, picker, now, true);
    }

    fn renderWidget(self: *QuickPickWidget, parent: *ui.Node, picker: *QuickPick, now: i64, defer_focus: bool) !Layout {
        const previous_scroll = picker.scroll_top;
        const previous_row_count = picker.rows.items.len;
        const previous_list_rows = self.layout.list_rows;
        defer self.notifyScrollChangedIfNeeded(picker, previous_scroll, previous_row_count, previous_list_rows);
        const doc = parent.ownerDocument();
        const layout = self.computeLayout(picker, doc.cols, doc.rows);
        const opening = !self.controller.visible;
        const root = try self.controller.show(parent);
        self.active_picker = picker;
        self.colors = self.resolveColors();
        self.syncInput(picker);
        if (layout.list_rows > 0 and picker.rows.items.len > 0) {
            picker.scroll_top = @min(picker.scroll_top, picker.rows.items.len -| layout.list_rows);
        }
        self.updateScrollbar(picker, layout, now);
        self.progress_frame = progressFrame(picker, now);

        const state_hash = self.fingerprint(picker, layout);
        if (opening or self.dom_dirty or state_hash != self.dom_fingerprint) {
            try root.setStyle(.{
                .left = .{ .cells = @floatFromInt(layout.x) },
                .top = .{ .cells = @floatFromInt(layout.y) },
                .width = .{ .cells = @floatFromInt(layout.width) },
                .height = .{ .cells = @floatFromInt(layout.height) },
                .background = self.colors.background,
            });
            const scroll_root: ?*ui.Node = if (self.list_scroll_view) |view| view.root else null;
            var child = root.firstChild();
            while (child) |node| {
                child = node.next;
                if (node != self.input_row and node != scroll_root) node.remove();
            }
            try self.buildDom(doc, root, picker, layout);
            if (!defer_focus) self.updateFocus(picker, opening);
            self.dom_fingerprint = state_hash;
            self.dom_dirty = false;
        }
        return layout;
    }

    pub fn updateFocus(self: *QuickPickWidget, picker: *QuickPick, opening: bool) void {
        const root = self.controller.container orelse return;
        const doc = root.ownerDocument();
        // The terminal list uses the widget root as its focus target.
        // A disabled or absent query must still take focus on open.
        const input = self.input.currentNode();
        const active = doc.focusedElement();
        const focus_input = picker.enabled and input != null and self.focused_action == null and
            self.focused_button == null and !self.ok_focused and !self.list_focused;
        if (focus_input and (opening or active == root or active == input)) {
            if (!doc.focus(input.?)) _ = doc.focus(root);
        } else if (!focus_input and (opening or (input != null and active == input))) {
            _ = doc.focus(root);
        }
    }

    fn buildDom(self: *QuickPickWidget, doc: *ui.Document, root: *ui.Node, picker: *QuickPick, layout: Layout) !void {
        const content = layout.content();
        const full_x = content.x - layout.x;
        const full_y = content.y - layout.y;
        const full_width = content.width;
        const full_height = content.height;

        if (layout.header_rows > 0) {
            const count = buttonCount(picker.buttons, full_width);
            const title_width = full_width - count * 3;
            if (try addTextSpan(doc, root, full_x, full_y, title_width, picker.title, .{ .fg = self.colors.foreground }, &.{})) |title|
                try title.setAttribute("data-part", "title");
            try self.buildButtons(doc, root, picker.buttons[0..count], full_x + title_width, full_y, null, .{ .fg = self.colors.foreground });
        }
        if (layout.footer_rows > 0) {
            const tooltip = if (self.focusedButton(picker)) |button| button.tooltip else "";
            const message = if (picker.validation_message.len > 0) picker.validation_message else if (tooltip.len > 0) tooltip else picker.prompt;
            if (try addTextSpan(doc, root, full_x, full_y + full_height - 1, full_width, message, .{ .fg = self.colors.foreground }, &.{})) |footer| {
                try footer.setAttribute("data-part", "footer");
                try footer.setTestId("picker-message");
            }
        }

        const inner = layout.inputContent();
        const inner_x = inner.x - layout.x;
        const inner_y = inner.y - layout.y;
        const filter_width = layout.filterWidth();
        var text_width = filter_width;
        if (picker.can_select_many) {
            var buffer: [32]u8 = undefined;
            const count = try std.fmt.bufPrint(&buffer, "{d} Selected", .{picker.checked_ids.items.len});
            const badge_width = count.len + 2;
            if (filter_width >= badge_width + 5) {
                text_width -= badge_width;
                const badge = try overlayLabel(doc, root, inner_x + text_width, inner_y, badge_width, count, "count", self.colors.badge_foreground, self.colors.badge_background);
                try badge.setTestId("picker-count");
            }
            if (layout.ok_width > 0) {
                const ok = try overlayLabel(doc, root, inner_x + inner.width - layout.ok_width, inner_y, layout.ok_width, "OK", "ok", self.colors.button_foreground, if (self.ok_focused) self.colors.button_hover_background else self.colors.button_background);
                try ok.setAttribute("role", "button");
                try ok.setTestId("picker-ok");
                try ok.setHoverStyle(.{ .background = self.colors.button_hover_background });
            }
        }
        try self.buildInput(doc, root, inner_x, inner_y, text_width);
        const focus = try doc.createElement(.div);
        focus.setPointerEvents(false);
        try focus.setStyle(.{
            .position = .absolute,
            .left = .{ .cells = @floatFromInt(inner_x) },
            .top = .{ .cells = @floatFromInt(inner_y) },
            .width = .{ .cells = @floatFromInt(filter_width) },
            .height = .{ .cells = 1 },
        });
        try focus.setDecoration(.{ .rounded_focus_ring = self.styles.focus_border });
        _ = try root.appendChild(focus);

        const list_view = try self.configureListScrollView(doc, root, picker, layout, inner_y);
        try self.buildList(doc, root, picker, layout, inner_y, list_view);
        try self.buildProgress(doc, root, layout);
        // Full-width list rows would otherwise paint over the frame edges.
        try self.buildFrame(doc, root, layout);
        const hover = &self.description_hover;
        if (hover.delayed.visible and layout.list_rows > 1) {
            const index = hover.target orelse return;
            if (index >= picker.items.items.len or picker.items.items[index] != .item) return;
            const text = picker.items.items[index].item.description;
            const width = @min(inner.width, textWidth(text) + 2);
            const x = @min(hover.x, inner.width - width);
            const y = if (hover.y < layout.list_rows) hover.y + 1 else hover.y -| 1;
            const node = try overlayLabel(doc, root, inner_x + x, inner_y + y, width, text, "description-hover", self.colors.hover_widget_foreground, self.colors.hover_widget_background);
            node.setPointerEvents(false);
        }
    }

    fn overlayLabel(doc: *ui.Document, parent: *ui.Node, x: usize, y: usize, width: usize, text: []const u8, part: []const u8, fg: ui.Color, bg: ui.Color) !*ui.Node {
        const node = try doc.createElement(.div);
        try node.addClass(css.Class.overlay_label);
        try node.setAttribute("data-part", part);
        try node.setStyle(.{
            .left = .{ .cells = @floatFromInt(x) },
            .top = .{ .cells = @floatFromInt(y) },
            .width = .{ .cells = @floatFromInt(width) },
            .color = fg,
            .background = bg,
        });
        _ = try node.appendChild(try doc.createText(text));
        _ = try parent.appendChild(node);
        return node;
    }

    fn buildFrame(self: *QuickPickWidget, doc: *ui.Document, root: *ui.Node, layout: Layout) !void {
        if (layout.inset == 0) return;
        const border = self.styles.widget_border;
        const frame = try doc.createElement(.div);
        frame.setPointerEvents(false);
        try frame.setStyle(.{
            .position = .absolute,
            .left = .{ .cells = 0 },
            .top = .{ .cells = 0 },
            .width = .{ .cells = @floatFromInt(layout.width) },
            .height = .{ .cells = @floatFromInt(layout.height) },
            .overflow = .hidden,
        });
        try frame.setDecoration(.{ .rounded_frame = .{ .color = border, .background = self.colors.background } });
        _ = try root.appendChild(frame);
    }

    fn buildInput(
        self: *QuickPickWidget,
        doc: *ui.Document,
        root: *ui.Node,
        x: usize,
        y: usize,
        width: usize,
    ) !void {
        const row = self.input_row orelse try doc.createElement(.div);
        try row.setStyle(.{
            .position = .absolute,
            .left = .{ .cells = @floatFromInt(x) },
            .top = .{ .cells = @floatFromInt(y) },
            .width = .{ .cells = @floatFromInt(width) },
            .height = .{ .cells = 1 },
            .white_space = .pre,
            .overflow = .hidden,
            .background = self.styles.input_background,
            .color = self.colors.foreground,
        });
        try row.setAttribute("data-part", "input");
        try row.setTestId("picker-input");
        _ = try root.appendChild(row);
        self.input_row = row;
        if (self.input.currentNode() != null) {
            try self.input.render(width);
        } else {
            _ = try row.appendChild(try self.input.build(doc, width));
        }
    }

    fn buildButtons(
        self: *QuickPickWidget,
        doc: *ui.Document,
        parent: *ui.Node,
        buttons: []const model.Button,
        x: usize,
        y: usize,
        item: ?usize,
        paint: SpanPaint,
    ) !void {
        for (buttons, 0..) |button, index| {
            var button_paint = paint;
            if (self.focused_button) |focus| {
                if (focus.item == item and focus.index == index) button_paint.reverse = true;
            }
            var raw: [4]u8 = undefined;
            if (try appendGlyph(doc, parent, x + index * 3 + 1, y, self.buttonText(button, &raw), button_paint)) |node|
                try node.setAttribute("data-part", "button");
        }
    }

    fn iconText(self: *const QuickPickWidget, value: icon_presentation.Icon) []const u8 {
        const presenter = self.icon_presenter orelse return value.fallback;
        return presenter.resolveIcon(value);
    }

    fn buttonText(self: *const QuickPickWidget, button: model.Button, raw: *[4]u8) []const u8 {
        if (button.checked) |checked| {
            return self.iconText(icon_presentation.checkboxIcon(checked));
        }
        const value: ?icon_presentation.Icon = switch (button.glyph) {
            '\u{2190}' => icon_presentation.codicon(codicons.Codicon.arrowLeft, "←"),
            '\u{22EF}' => icon_presentation.codicon(codicons.Codicon.ellipsis, "⋯"),
            '\u{2699}' => icon_presentation.codicon(codicons.Codicon.gear, "⚙"),
            '\u{00D7}' => icon_presentation.codicon(codicons.Codicon.remove, "×"),
            else => null,
        };
        if (value) |icon| return self.iconText(icon);
        const length = std.unicode.utf8Encode(button.glyph, raw) catch 0;
        return raw[0..length];
    }

    /// Item buttons are toolbar children in the browser: hidden until the row
    /// is hovered/focused unless the button is `always_visible`. Hidden
    /// buttons take no cell; `data-button-index` still indexes the item list.
    fn buildFlexButtons(
        self: *QuickPickWidget,
        doc: *ui.Document,
        parent: *ui.Node,
        buttons: []const model.Button,
        item: ?usize,
        show_all: bool,
        limit: usize,
    ) !void {
        var built: usize = 0;
        for (buttons, 0..) |button, index| {
            if (built >= limit) break;
            if (!show_all and !button.always_visible) continue;
            var button_paint = SpanPaint{ .fg = if (item != null) self.colors.foreground else self.colors.dim_foreground };
            if (self.focused_button) |focus| {
                if (focus.item == item and focus.index == index) button_paint.reverse = true;
            }
            var raw: [4]u8 = undefined;
            if (try appendFlexGlyph(doc, parent, self.buttonText(button, &raw), button_paint, css.Class.action)) |node| {
                try node.setAttribute("data-part", "button");
                var digits: [20]u8 = undefined;
                try node.setAttribute("data-button-index", try std.fmt.bufPrint(&digits, "{d}", .{index}));
            }
            built += 1;
        }
    }

    fn configureListScrollView(
        self: *QuickPickWidget,
        doc: *ui.Document,
        root: *ui.Node,
        picker: *QuickPick,
        layout: Layout,
        inner_y: usize,
    ) !*ui.ScrollView {
        const overflowing = picker.rows.items.len > layout.list_rows;
        const list_width = layout.width -| (if (overflowing) layout.inset else 0);
        const options: ui.ScrollViewOptions = .{
            .left = 0,
            .top = @floatFromInt(inner_y + 1),
            .width = list_width,
            .height = layout.list_rows,
            .content_height = picker.rows.items.len,
            .initial_scroll = picker.scroll_top,
            .scrollbar = true,
            .vertical_visibility = .auto,
            .handle_mouse_wheel = true,
            .wheel_scroll_scale = 3,
            .always_consume_mouse_wheel = true,
            .scroll_by_page = self.scroll_by_page,
            .background = self.colors.background,
            .track_color = null,
            .thumb_color = self.styles.scrollbar_background,
            .thumb_hover_color = self.styles.scrollbar_hover_background,
            .thumb_active_color = self.styles.scrollbar_active_background,
            .on_scroll = .{ .context = self, .callback = onListScroll },
        };
        if (self.list_scroll_view) |view| {
            if (view.doc == doc) {
                if (view.root.parent != root) _ = try root.appendChild(view.root);
                view.contentNode().clearChildren();
                try view.reconfigure(options);
                try self.finishListScrollView(view);
                return view;
            }
            self.allocator.destroy(view);
            self.list_scroll_view = null;
        }
        const view = try self.allocator.create(ui.ScrollView);
        errdefer self.allocator.destroy(view);
        try view.init(doc, root, options);
        self.list_scroll_view = view;
        try self.finishListScrollView(view);
        return view;
    }

    fn finishListScrollView(self: *QuickPickWidget, view: *ui.ScrollView) !void {
        if (view.track) |track| try track.setAttribute("data-part", "scrollbar");
        view.setScrollbarVisible(self.scrollbar_visible and self.scrollbar != null);
    }

    fn onListScroll(context: ?*anyopaque, _: usize, top: usize) void {
        const self: *QuickPickWidget = @ptrCast(@alignCast(context orelse return));
        const picker = self.active_picker orelse return;
        const max_scroll = picker.rows.items.len -| self.layout.list_rows;
        const next = @min(top, max_scroll);
        if (picker.scroll_top == next) return;
        picker.scroll_top = next;
        self.dom_dirty = true;
        if (self.list_focus) |*focus| focus.notifyScrollChanged();
        if (self.controller.container) |container| if (container.ownerDocument().defaultView()) |window| window.requestPresentation();
    }

    fn buildList(
        self: *QuickPickWidget,
        doc: *ui.Document,
        root: *ui.Node,
        picker: *QuickPick,
        layout: Layout,
        inner_y: usize,
        scroll: *ui.ScrollView,
    ) !void {
        _ = root;
        _ = inner_y;
        if (layout.list_rows == 0 or layout.list_rows > picker.rows.items.len) return;
        const content = scroll.contentNode();
        const top = picker.scroll_top;
        const row_width = scroll.viewportWidth();
        for (picker.rows.items[top..][0..layout.list_rows], 0..) |index, offset| {
            if (index >= picker.items.items.len) continue;
            const entry = picker.items.items[index].item;
            try self.buildRow(doc, content, picker, entry, index, top + offset, row_width);
        }
    }

    pub fn handlesScrollbarEvent(self: *const QuickPickWidget, event: *const ui.MouseEvent) bool {
        const view = if (self.list_scroll_view) |value| value else return false;
        if (view.isScrollbarDragging()) return true;
        if (event.kind == .wheel) {
            const target = event.target orelse return false;
            return view.root.contains(target);
        }
        const target = event.target orelse return false;
        if (view.track) |track| if (track.contains(target)) return true;
        return false;
    }

    fn buildRow(
        self: *QuickPickWidget,
        doc: *ui.Document,
        root: *ui.Node,
        picker: *QuickPick,
        entry: model.Item,
        index: usize,
        row_top: usize,
        row_width: usize,
    ) !void {
        const is_active = picker.active_index == index;
        const is_hover = self.hover_index == index and !is_active;
        const row_bg = if (is_active)
            self.colors.active_background
        else if (is_hover)
            self.colors.hover_background
        else
            self.colors.background;
        const row_fg = if (is_active) self.colors.foreground else self.colors.dim_foreground;
        const detail_fg = if (is_active) self.colors.foreground else self.colors.dim_foreground;

        // The list row itself is absolutely positioned (virtualization); its
        // content follows the upstream quick-input flex tree.
        const row = try doc.createElement(.div);
        try row.setStyle(.{
            .position = .absolute,
            .left = .{ .cells = 0 },
            .top = .{ .cells = @floatFromInt(row_top) },
            .width = .{ .cells = @floatFromInt(row_width) },
            .height = .{ .cells = 1 },
            .background = row_bg,
            .color = row_fg,
            .overflow = .hidden,
            .display = .flex,
            .align_items = .center,
        });
        try row.setAttribute("role", "option");
        try row.setAttribute("data-part", "row");
        try row.setTestId("picker");
        if (is_active) try row.setAttribute("aria-selected", "true");
        _ = try root.appendChild(row);

        if (index > 0 and picker.items.items[index - 1] == .separator and index != picker.rows.items[0]) {
            const line = try doc.createElement(.div);
            line.setPointerEvents(false);
            try line.setStyle(.{
                .position = .absolute,
                .left = .{ .cells = 0 },
                .top = .{ .cells = @floatFromInt(row_top) },
                .width = .{ .cells = @floatFromInt(row_width) },
                .height = .{ .cells = 1 },
            });
            try line.setDecoration(.{ .hairline = .{ .edge = .top, .color = self.styles.picker_group_border } });
            _ = try root.appendChild(line);
        }

        // .quick-input-list-entry: the label/checkbox group, separator and
        // action bar share one flex row.
        const entry_node = try doc.createElement(.div);
        try entry_node.addClass(css.Class.entry);
        if (entry.id.len > 0) try entry_node.setAttribute("data-quick-input-id", entry.id);
        _ = try row.appendChild(entry_node);

        const label_node = try doc.createElement(.div);
        try label_node.addClass(css.Class.label);
        _ = try entry_node.appendChild(label_node);

        if (picker.can_select_many) {
            const checked = picker.isChecked(entry.id);
            var check_buf: [32]u8 = undefined;
            const check_text = std.fmt.bufPrint(&check_buf, "{s} ", .{self.iconText(icon_presentation.checkboxIcon(checked))}) catch " ";
            const checkbox = try appendFlexText(
                doc,
                label_node,
                check_text,
                .{ .fg = row_fg },
                &.{},
                css.Class.checkbox,
            );
            if (checkbox) |node| {
                try node.setAttribute("data-part", "checkbox");
                try node.setAttribute("aria-checked", if (checked) "true" else "false");
            }
        }

        const rows = try doc.createElement(.div);
        try rows.addClass(css.Class.rows);
        _ = try label_node.appendChild(rows);
        const line = try doc.createElement(.div);
        try line.addClass(css.Class.row);
        _ = try rows.appendChild(line);

        // .monaco-icon-label: icon + name/description, flex 1 so the
        // keybinding group and action bar stay at the right edge.
        const icon_label = try doc.createElement(.div);
        try icon_label.addClass(css.Class.icon_label);
        _ = try line.appendChild(icon_label);

        if (entry.icon) |icon| {
            if (try appendFlexGlyph(doc, icon_label, self.iconText(icon), .{ .fg = detail_fg }, css.Class.icon)) |node|
                try node.setAttribute("data-part", "icon");
        } else if (entry.file_icon) {
            if (self.file_icon_provider) |provider| {
                if (provider.resolve(provider.context, entry.label)) |icon| {
                    if (try appendFlexGlyphWithGap(doc, icon_label, icon.glyph, .{ .fg = icon.color })) |node|
                        try node.setAttribute("data-part", "file-icon");
                }
            }
        }

        if (try appendFlexText(doc, icon_label, entry.label, .{ .fg = self.colors.foreground }, entry.highlights.label, css.Class.text)) |node|
            try node.setAttribute("data-part", "label");
        if (entry.description.len > 0) {
            if (try appendFlexText(doc, icon_label, entry.description, .{ .fg = detail_fg }, entry.highlights.description, css.Class.label_meta)) |node|
                try node.setAttribute("data-part", "description");
        }
        if (entry.detail.len > 0) {
            if (try appendFlexText(doc, icon_label, entry.detail, .{ .fg = detail_fg }, &.{}, css.Class.label_meta)) |node|
                try node.setAttribute("data-part", "detail");
        }

        if (entry.keybinding) |binding| {
            const container = try doc.createElement(.div);
            try container.addClass(css.Class.keybinding);
            _ = try line.appendChild(container);
            const label = KeybindingLabel{
                .os = OS,
                .foreground = if (is_active) row_fg else self.styles.keybinding_foreground,
                .background = if (is_active or is_hover) null else self.styles.keybinding_background,
            };
            try label.render(container, binding.chords, binding.aria_label);
        }

        if (index > 0 and picker.items.items[index - 1] == .separator) {
            const group = picker.items.items[index - 1].separator.label;
            if (group.len > 0) {
                if (try appendFlexText(doc, entry_node, group, .{ .fg = detail_fg }, &.{}, css.Class.separator)) |node|
                    try node.setAttribute("data-part", "separator");
            }
        }

        const show_actions = is_active or is_hover;
        const actions = actionCount(entry, show_actions, row_width);
        const buttons = rowButtonCount(entry, show_actions, row_width);
        if (actions > 0 or buttons > 0) {
            const bar = try doc.createElement(.div);
            try bar.addClass(css.Class.action_bar);
            _ = try entry_node.appendChild(bar);
            try self.buildFlexButtons(doc, bar, entry.buttons, index, show_actions, buttons);
            for (entry.actions[0..actions], 0..) |action, action_index| {
                const action_icon: icon_presentation.Icon = switch (action) {
                    .open_side => if (self.open_to_bottom)
                        icon_presentation.codicon(codicons.Codicon.splitVertical, "⊟")
                    else
                        icon_presentation.codicon(codicons.Codicon.splitHorizontal, "◫"),
                    .configure_keybinding => icon_presentation.codicon(codicons.Codicon.gear, "⚙"),
                    .remove_history => icon_presentation.codicon(codicons.Codicon.remove, "×"),
                };
                if (try appendFlexGlyph(doc, bar, self.iconText(action_icon), .{
                    .fg = row_fg,
                    .reverse = is_active and self.focused_action == action_index,
                }, css.Class.action)) |node| {
                    try node.setAttribute("data-part", "action");
                    var digits: [20]u8 = undefined;
                    try node.setAttribute("data-action-index", try std.fmt.bufPrint(&digits, "{d}", .{action_index}));
                }
            }
        }
    }

    fn buildProgress(self: *QuickPickWidget, doc: *ui.Document, root: *ui.Node, layout: Layout) !void {
        const step = self.progress_frame orelse return;
        const geometry = progressGeometry(layout, step) orelse return;
        const node = try doc.createElement(.div);
        try node.setStyle(.{
            .position = .absolute,
            .left = .{ .cells = @floatFromInt(geometry.x) },
            .top = .{ .cells = @floatFromInt(geometry.y) },
            .width = .{ .cells = @floatFromInt(geometry.width) },
            .height = .{ .cells = 1 },
        });
        try node.setDecoration(.{ .progress_underline = self.progressColor() });
        node.setPointerEvents(false);
        try node.setAttribute("data-part", "progress");
        _ = try root.appendChild(node);
    }

    /// The `progressBar.background` theme color.
    fn progressColor(self: *QuickPickWidget) ui.Color {
        return self.styles.progress_background;
    }

    fn scrollbarColor(self: *QuickPickWidget) ui.Color {
        if (self.drag != null) return self.styles.scrollbar_active_background;
        if (self.over_thumb) return self.styles.scrollbar_hover_background;
        return self.styles.scrollbar_background;
    }

    /// Cheap state hash of everything the built subtree reads. A change of any
    /// input, selection, scroll, hover, theme, capability or visible-item field
    /// marks the retained DOM for a rebuild; unchanged frames reuse its nodes.
    fn fingerprint(self: *const QuickPickWidget, picker: *const QuickPick, layout: Layout) u64 {
        var fp = Fingerprint{};
        fp.addInt(layout.x);
        fp.addInt(layout.y);
        fp.addInt(layout.width);
        fp.addInt(layout.height);
        fp.addInt(layout.list_rows);
        fp.addInt(layout.inset);
        fp.addInt(layout.header_rows);
        fp.addInt(layout.footer_rows);
        fp.addColor(self.colors.background);
        fp.addColor(self.colors.foreground);
        fp.addColor(self.colors.dim_foreground);
        fp.addColor(self.colors.active_background);
        fp.addColor(self.colors.hover_background);
        fp.addBool(self.open_to_bottom);
        if (self.focused_action) |index| {
            fp.addBool(true);
            fp.addInt(index);
        } else fp.addBool(false);
        if (self.focused_button) |focus| {
            fp.addBool(true);
            if (focus.item) |item| {
                fp.addBool(true);
                fp.addInt(item);
            } else fp.addBool(false);
            fp.addInt(focus.index);
        } else fp.addBool(false);
        if (self.hover_index) |index| {
            fp.addBool(true);
            fp.addInt(index);
        } else fp.addBool(false);
        fp.addBool(self.drag != null);
        fp.addBool(self.over_thumb);
        fp.addBool(self.scrollbar_visible);
        if (self.scrollbar) |state| {
            fp.addBool(true);
            fp.addFloat(state._visibleSize);
            fp.addFloat(state._scrollSize);
            fp.addFloat(state.getScrollPosition());
            fp.addFloat(state.getSliderPosition());
            fp.addFloat(state.getSliderSize());
        } else fp.addBool(false);
        if (self.progress_frame) |step| {
            fp.addBool(true);
            fp.addInt(step);
        } else fp.addBool(false);

        fp.addStr(picker.title);
        fp.addStr(picker.prompt);
        fp.addStr(picker.validation_message);
        fp.addStr(picker.placeholder);
        fp.addBool(picker.busy);
        fp.addBool(picker.can_select_many);
        fp.addInt(picker.checked_ids.items.len);
        fp.addBool(self.ok_focused);
        fp.addBool(self.list_focused);
        fp.addBool(self.description_hover.delayed.visible);
        fp.addBool(picker.password);
        fp.addBool(picker.enabled);
        if (picker.active_index) |index| {
            fp.addBool(true);
            fp.addInt(index);
        } else fp.addBool(false);
        fp.addInt(picker.scroll_top);
        fp.addInt(picker.rows.items.len);
        fp.addInt(picker.items.items.len);
        fp.addInt(picker.buttons.len);
        for (picker.buttons) |button| {
            fp.addU64(@bitCast(button.handle));
            fp.addStr(button.tooltip);
            if (button.checked) |checked| {
                fp.addBool(true);
                fp.addBool(checked);
            } else fp.addBool(false);
            fp.addInt(button.glyph);
        }
        const top = @min(picker.scroll_top, picker.rows.items.len);
        const visible = @min(layout.list_rows, picker.rows.items.len - top);
        for (picker.rows.items[top..][0..visible]) |index| {
            fp.addInt(index);
            if (index >= picker.items.items.len) continue;
            switch (picker.items.items[index]) {
                .item => |entry| {
                    fp.addBool(true);
                    fp.addStr(entry.id);
                    fp.addStr(entry.label);
                    fp.addStr(entry.description);
                    fp.addStr(entry.detail);
                    fp.addBool(entry.file_icon);
                    if (entry.icon) |icon| fp.addStr(self.iconText(icon));
                    if (entry.keybinding) |binding| {
                        fp.addStr(binding.aria_label);
                        fp.addInt(binding.chords.len);
                        for (binding.chords) |chord| {
                            fp.addBool(chord.ctrl_key);
                            fp.addBool(chord.shift_key);
                            fp.addBool(chord.alt_key);
                            fp.addBool(chord.meta_key);
                            fp.addStr(chord.key_label orelse "");
                        }
                    } else fp.addInt(0);
                    fp.addInt(entry.actions.len);
                    for (entry.actions) |action| fp.addU64(@backingInt(action));
                    fp.addInt(entry.buttons.len);
                    for (entry.buttons) |button| {
                        fp.addU64(@bitCast(button.handle));
                        fp.addBool(button.always_visible);
                        fp.addInt(button.glyph);
                        if (button.checked) |checked| {
                            fp.addBool(true);
                            fp.addBool(checked);
                        } else fp.addBool(false);
                    }
                    fp.addInt(entry.highlights.label.len);
                    for (entry.highlights.label) |match| {
                        fp.addInt(match.start);
                        fp.addInt(match.end);
                    }
                    fp.addInt(entry.highlights.description.len);
                    for (entry.highlights.description) |match| {
                        fp.addInt(match.start);
                        fp.addInt(match.end);
                    }
                    fp.addBool(picker.isChecked(entry.id));
                },
                .separator => |separator| {
                    fp.addBool(false);
                    fp.addStr(separator.id);
                    fp.addStr(separator.label);
                },
            }
            if (index > 0 and picker.items.items[index - 1] == .separator) {
                fp.addBool(true);
                fp.addStr(picker.items.items[index - 1].separator.label);
            } else fp.addBool(false);
        }

        fp.addStr(self.input.getValue());
        fp.addInt(self.input.cursor);
        fp.addInt(self.input.anchor);
        fp.addInt(self.input.view_start);
        fp.addInt(self.input.scroll_x.offset);
        fp.addBool(self.input.focused);
        fp.addBool(self.input.enabled);
        fp.addBool(self.input.password);
        fp.addStr(self.input.placeholder);
        return fp.finish();
    }

    // quickInput.ts delays ProgressBar.infinite() for 800 ms. Quantize the
    // four-second CSS animation to cells along the bottom of the input.
    fn progressFrame(picker: *const QuickPick, now: i64) ?usize {
        if (!picker.busy) return null;
        const elapsed = now - picker.busy_since_ms - busy_delay_ms;
        if (elapsed < 0) return null;
        return @intCast(@divTrunc(@mod(elapsed, 4000), progress_frame_ms));
    }

    pub fn needsAnimationFrame(self: *const QuickPickWidget, picker: *const QuickPick, now: i64) bool {
        return self.progress_frame != progressFrame(picker, now) or self.scrollbar_visible != self.showScrollbar(now);
    }

    pub fn animationTimeout(self: *const QuickPickWidget, picker: *const QuickPick, now: i64, maximum: i32) i32 {
        var timeout: i64 = maximum;
        if (picker.busy) {
            const elapsed = now - picker.busy_since_ms - busy_delay_ms;
            timeout = @min(timeout, if (elapsed < 0) -elapsed else progress_frame_ms - @mod(elapsed, progress_frame_ms));
        }
        const dragging = self.drag != null or (if (self.list_scroll_view) |view| view.isScrollbarDragging() else false);
        if (self.scrollbar_visible and !self.over_list and !dragging)
            timeout = @min(timeout, @max(0, self.scrollbar_hide_at - now));
        return @intCast(timeout);
    }

    fn showScrollbar(self: *const QuickPickWidget, now: i64) bool {
        const dragging = self.drag != null or (if (self.list_scroll_view) |view| view.isScrollbarDragging() else false);
        return self.scrollbar != null and (self.over_list or dragging or now < self.scrollbar_hide_at);
    }

    fn updateScrollbar(self: *QuickPickWidget, picker: *QuickPick, layout: Layout, now: i64) void {
        const inner = layout.inputContent();
        const state = ScrollbarState.initWithMinimumSliderSize(0, 1, 0, @floatFromInt(inner.list_rows), @floatFromInt(picker.rows.items.len), @floatFromInt(picker.scroll_top), 1);
        if (inner.width < 2 or inner.list_rows == 0 or !state.isNeeded()) {
            self.scrollbar = null;
            self.scrollbar_visible = false;
            self.drag = null;
            return;
        }
        if (self.scrollbar == null or self.scrollbar.?._visibleSize != state._visibleSize or
            self.scrollbar.?._scrollSize != state._scrollSize or self.scrollbar.?.getScrollPosition() != state.getScrollPosition())
            self.scrollbar_hide_at = now + scrollbar_hide_ms;
        self.scrollbar = state;
        self.scrollbar_visible = self.showScrollbar(now);
    }

    pub fn resetInteraction(self: *QuickPickWidget) void {
        self.leaveList();
        self.drag = null;
        self.scrollbar = null;
        self.scrollbar_visible = false;
        if (self.list_scroll_view) |view| view.setScrollbarVisible(false);
        self.focused_action = null;
        self.ok_focused = false;
        self.setListFocused(false);
        self.focused_button = null;
        self.progress_frame = null;
    }

    pub fn leaveList(self: *QuickPickWidget) void {
        self.description_hover.hide();
        self.over_list = false;
        self.over_thumb = false;
        self.hover_index = null;
        self.scrollbar_hide_at = 0;
    }

    fn syncInput(self: *QuickPickWidget, picker: *QuickPick) void {
        if (!std.mem.eql(u8, self.input.getValue(), picker.value.items)) {
            self.syncing = true;
            self.input.setValue(picker.value.items) catch {};
            self.syncing = false;
        }
        self.input.enabled = picker.enabled;
        self.input.password = picker.password;
        if (picker.value_selection) |selection| {
            self.input.select(.{ .start = selection.start, .end = selection.end });
            picker.value_selection = null;
        }
        self.input.placeholder = picker.placeholder;
        self.input.color = self.colors.foreground;
        self.input.placeholder_color = self.colors.dim_foreground;
        if (self.input.currentNode() == null) self.input.focused = self.focused_action == null and self.focused_button == null;
    }

    fn focusedButton(self: *const QuickPickWidget, picker: *const QuickPick) ?model.Button {
        const focus = self.focused_button orelse return null;
        const buttons = if (focus.item) |index| blk: {
            if (index >= picker.items.items.len or picker.items.items[index] != .item) return null;
            break :blk picker.items.items[index].item.buttons;
        } else picker.buttons;
        return if (focus.index < buttons.len) buttons[focus.index] else null;
    }

    fn advanceButton(self: *QuickPickWidget, picker: *QuickPick, backward: bool) bool {
        const width = self.layout.inputContent().width;
        const top = buttonCount(picker.buttons, width);
        const row = if (picker.activeItem()) |item| buttonCount(item.buttons, width -| 2 -| (if (picker.can_select_many) @as(usize, 2) else 0)) else 0;
        const total = top + row;
        if (total == 0) return false;
        const current: ?usize = if (self.focused_button) |focus| if (focus.item == null) focus.index else top + focus.index else null;
        const next: ?usize = if (current) |index| if (backward) (if (index == 0) null else index - 1) else (if (index + 1 >= total) null else index + 1) else if (backward) total - 1 else 0;
        self.focused_button = if (next) |index| if (index < top) .{ .item = null, .index = index } else .{ .item = picker.active_index, .index = index - top } else null;
        return true;
    }

    fn actionCount(entry: model.Item, show: bool, width: usize) usize {
        return if (show) @min(entry.actions.len, (width -| 3) / 3) else 0;
    }

    /// Handles one key. Returns true when the picker consumed it.
    pub fn handleKey(self: *QuickPickWidget, picker: *QuickPick, event: *ui.KeyEvent) bool {
        const had_selection = picker.activeItem() != null;
        defer self.notifySelectionChangedIfNeeded(picker, had_selection);
        const previous_scroll = picker.scroll_top;
        const previous_row_count = picker.rows.items.len;
        const previous_list_rows = self.layout.list_rows;
        defer self.notifyScrollChangedIfNeeded(picker, previous_scroll, previous_row_count, previous_list_rows);
        self.description_hover.hide();
        self.active_picker = picker;
        self.syncInput(picker);
        if (event.key == .escape) {
            picker.hide();
            return true;
        }
        if (!picker.enabled) return true;
        if (event.key == .tab) {
            self.setListFocused(false);
            if (self.advanceButton(picker, event.mods.shift)) return true;
            if (self.layout.ok_width > 0) {
                self.ok_focused = !self.ok_focused;
                return true;
            }
            const entry = picker.activeItem() orelse return true;
            const count = actionCount(entry.*, true, self.layout.inputContent().width);
            if (count == 0) return true;
            self.focused_action = if (self.focused_action) |i| blk: {
                if (event.mods.shift) break :blk if (i == 0) null else i - 1;
                break :blk if (i + 1 >= count) null else i + 1;
            } else if (event.mods.shift) count - 1 else 0;
            return true;
        }
        const space = switch (event.key) {
            .text => |text| std.mem.eql(u8, text, " "),
            .char => |ch| ch == ' ',
            else => false,
        };
        if (self.ok_focused and space) {
            picker.accept();
            return true;
        }
        if (picker.can_select_many and space and (self.list_focused or event.mods.ctrl) and !event.mods.alt) {
            picker.toggleActiveChecked() catch {};
            return true;
        }
        self.ok_focused = false;
        if (event.key == .enter) {
            if (self.focusedButton(picker)) |button| {
                const focus = self.focused_button.?;
                const id = if (focus.item) |index| picker.items.items[index].id() else null;
                self.focused_button = null;
                picker.triggerButton(id, button);
                return true;
            }
        }
        self.focused_button = null;
        const focused = self.focused_action;
        self.focused_action = null;
        if (picker.can_select_many) {
            const navigation = switch (event.key) {
                .up, .down, .page_up, .page_down => true,
                .home, .end => event.mods.ctrl,
                .char => |ch| event.mods.ctrl and !event.mods.alt and (ch == 'n' or ch == 'N' or ch == 'p' or ch == 'P'),
                else => false,
            };
            if (navigation) self.setListFocused(true);
        }
        switch (event.key) {
            .escape => {
                picker.hide();
                return true;
            },
            .enter => {
                if (focused) |i| {
                    const entry = picker.activeItem() orelse return true;
                    if (i < entry.actions.len) {
                        if (self.on_action) |callback| callback(self.action_context.?, picker, picker.active_index.?, entry.actions[i]);
                    }
                    return true;
                }
                picker.accept();
                return true;
            },
            .up => {
                picker.focusPrevious();
                return true;
            },
            .down => {
                picker.focusNext();
                return true;
            },
            .page_up => {
                picker.focusPreviousPage();
                return true;
            },
            .page_down => {
                picker.focusNextPage();
                return true;
            },
            .home => {
                if (event.mods.ctrl) {
                    picker.focusFirst();
                    return true;
                }
            },
            .end => {
                if (event.mods.ctrl) {
                    picker.focusLast();
                    return true;
                }
            },
            .char => |ch| {
                // Upstream binds select-next/select-previous in quick open to
                // Ctrl+N/Ctrl+P on macOS (`KeyMod.WinCtrl`). A terminal only
                // delivers Ctrl, so these are the reachable variants of
                // `workbench.action.quickOpenSelectNext`/`SelectPrevious`.
                // They must run before the input box, which consumes every
                // Ctrl chord without moving the list.
                if (event.mods.ctrl and !event.mods.alt) {
                    switch (ch) {
                        'n', 'N' => {
                            picker.focusNext();
                            return true;
                        },
                        'p', 'P' => {
                            picker.focusPrevious();
                            return true;
                        },
                        else => {},
                    }
                }
            },
            else => {},
        }

        self.setListFocused(false);
        if (picker.can_select_many) {
            if (self.input.currentNode()) |input| _ = input.focus();
        }
        return self.input.handleKey(event);
    }

    /// Handles one absolute workbench mouse event while the picker is open.
    pub fn handleMouse(
        self: *QuickPickWidget,
        picker: *QuickPick,
        event: *ui.MouseEvent,
    ) bool {
        const had_selection = picker.activeItem() != null;
        defer self.notifySelectionChangedIfNeeded(picker, had_selection);
        const previous_scroll = picker.scroll_top;
        const previous_row_count = picker.rows.items.len;
        const previous_list_rows = self.layout.list_rows;
        defer self.notifyScrollChangedIfNeeded(picker, previous_scroll, previous_row_count, previous_list_rows);
        self.active_picker = picker;
        if (!picker.enabled) return true;
        const full = self.layout.content();
        if (self.layout.header_rows > 0 and event.y == full.y and event.x >= full.x and event.x < full.x + full.width) {
            const count = buttonCount(picker.buttons, full.width);
            const start = full.x + full.width - count * 3;
            if (event.x >= start and (event.kind == .down or event.kind == .click) and event.button == .left) {
                picker.triggerButton(null, picker.buttons[(event.x - start) / 3]);
            }
            return true;
        }
        const inner = self.layout.inputContent();
        if (self.drag) |drag| {
            if (event.kind == .move or event.kind == .up) {
                const delta = @as(f64, @floatFromInt(event.y)) - @as(f64, @floatFromInt(drag.start_y));
                const desired = drag.state.getDesiredScrollPositionFromDelta(delta);
                picker.scroll_top = @min(picker.rows.items.len -| inner.list_rows, ui.cell.snap(@max(0, desired)));
                if (self.list_scroll_view) |view| _ = view.scrollTo(picker.scroll_top);
                if (event.kind == .up) self.drag = null;
                self.over_list = event.x >= inner.x and event.x < inner.x + inner.width and event.y > inner.y and event.y < inner.y + inner.height;
                return true;
            }
        }
        if (event.x < inner.x or event.x >= inner.x + inner.width or event.y < inner.y or event.y >= inner.y + inner.height) {
            self.leaveList();
            return true;
        }
        const x = event.x - inner.x;
        const y = event.y - inner.y;
        if (event.kind != .move) self.description_hover.hide();
        if (y == 0) {
            self.leaveList();
            if (self.layout.overOk(event.x, event.y)) {
                if ((event.kind == .down or event.kind == .click) and event.button == .left) picker.accept();
                return true;
            }
            if (event.kind == .down or event.kind == .click) {
                self.setListFocused(false);
                self.ok_focused = false;
            }
            self.syncInput(picker);
            // The input box already has mouse listeners. Let this same
            // event reach its target instead of starting another dispatch.
            if (self.controller.container) |container| {
                if (event.target) |target| return !container.contains(target);
            }
            return true;
        }

        const row = y - 1;
        if (row >= self.layout.list_rows) return true;
        self.over_list = true;
        self.over_thumb = false;
        if (self.scrollbar) |state| {
            if (x == inner.width - 1 and event.kind != .wheel) {
                const offset: f64 = @floatFromInt(row);
                self.over_thumb = offset >= state.getSliderPosition() and offset < state.getSliderPosition() + state.getSliderSize();
                self.hover_index = null;
                self.description_hover.hide();
                var initial = state;
                if ((event.kind == .down or event.kind == .click) and event.button == .left and !self.over_thumb) {
                    const desired = if (self.scroll_by_page)
                        state.getDesiredScrollPositionFromOffsetPaged(offset)
                    else
                        state.getDesiredScrollPositionFromOffset(offset);
                    picker.scroll_top = @min(picker.rows.items.len -| inner.list_rows, ui.cell.snap(@max(0, desired)));
                    _ = initial.setScrollPosition(@floatFromInt(picker.scroll_top));
                }
                if (event.kind == .down and event.button == .left) self.drag = .{ .state = initial, .start_y = event.y };
                if (self.list_scroll_view) |view| {
                    view.setScrollbarHovered(self.over_thumb);
                    _ = view.scrollTo(picker.scroll_top);
                }
                return true;
            }
        }
        if (self.list_scroll_view) |view| view.setScrollbarHovered(false);
        const index = self.layoutIndex(picker, row);
        if (event.kind == .move) {
            self.hover_index = index;
            if (self.controller.container) |container| {
                if (index) |item| {
                    if (domPartAt(container.ownerDocument(), event.x, event.y, "description") != null) {
                        self.description_hover.enter(item, x, y);
                        return true;
                    }
                }
            }
            self.description_hover.hide();
            return true;
        }
        if (event.kind == .click or event.kind == .down) {
            if (index) |value| {
                self.focused_action = null;
                self.setListFocused(false);
                self.ok_focused = false;
                switch (picker.items.items[value]) {
                    .item => |entry| {
                        if (event.button != .left) return true;
                        // The flex action bar is hit through the retained DOM:
                        // each action/button span carries its index.
                        if (self.controller.container) |container| {
                            if (domPartIndexAt(container.ownerDocument(), event.x, event.y, "action", "data-action-index")) |action_index| {
                                if (action_index < entry.actions.len) {
                                    if (self.on_action) |callback| callback(self.action_context.?, picker, value, entry.actions[action_index]);
                                    return true;
                                }
                            }
                            if (domPartIndexAt(container.ownerDocument(), event.x, event.y, "button", "data-button-index")) |button_index| {
                                if (button_index < entry.buttons.len) {
                                    picker.triggerButton(entry.id, entry.buttons[button_index]);
                                    return true;
                                }
                            }
                        }
                        picker.setActiveIndex(value);
                        if (picker.can_select_many) picker.toggleActiveChecked() catch {} else picker.accept();
                    },
                    .separator => {},
                }
            }
            return true;
        }
        if (event.kind == .wheel) {
            const max_scroll = picker.rows.items.len -| self.layout.list_rows;
            if (event.delta_y > 0) {
                picker.scroll_top = @min(max_scroll, picker.scroll_top + 3);
            } else if (event.delta_y < 0) {
                picker.scroll_top = picker.scroll_top -| 3;
            }
            if (self.list_scroll_view) |view| _ = view.scrollTo(picker.scroll_top);
            return true;
        }
        return true;
    }

    fn layoutIndex(self: *const QuickPickWidget, picker: *const QuickPick, row: usize) ?usize {
        _ = self;
        const index = picker.scroll_top + row;
        if (index >= picker.rows.items.len) return null;
        return picker.rows.items[index];
    }

    fn domPartIndexAt(
        document: *ui.Document,
        x: usize,
        y: usize,
        part: []const u8,
        index_attr: []const u8,
    ) ?usize {
        const node = domPartAt(document, x, y, part) orelse return null;
        const raw = node.getAttribute(index_attr) orelse return null;
        return std.fmt.parseInt(usize, raw, 10) catch null;
    }

    fn domPartAt(document: *ui.Document, x: usize, y: usize, part: []const u8) ?*ui.Node {
        const hit = document.elementFromPoint(x, y) orelse return null;
        var current: ?*ui.Node = hit;
        while (current) |node| : (current = node.parent) {
            const value = node.getAttribute("data-part") orelse continue;
            if (!std.mem.eql(u8, value, part)) continue;
            return node;
        }
        return null;
    }

    /// The pointer shape at a screen cell: the input row is text, item rows are
    /// clickable, separators and the area outside the picker are not.
    pub fn pointerAt(self: *const QuickPickWidget, picker: *const QuickPick, x: usize, y: usize) ui.Pointer {
        const layout = self.layout.inputContent();
        if (x < layout.x or x >= layout.x + layout.width or
            y < layout.y or y >= layout.y + layout.height)
        {
            return .default;
        }
        if (self.layout.overOk(x, y)) return .pointer;
        if (y == layout.y) return .text;
        if (self.scrollbar != null and x == layout.x + layout.width - 1) return .default;
        const row = y - layout.y - 1;
        const index = self.layoutIndex(picker, row) orelse return .default;
        return switch (picker.items.items[index]) {
            .item => .pointer,
            .separator => .default,
        };
    }

    fn pickerChanged(self: *QuickPickWidget, value: []const u8) void {
        const picker = self.active_picker orelse return;
        picker.setValue(value) catch {};
    }
};

fn onInputChanged(context: ?*anyopaque, value: []const u8) void {
    const self: *QuickPickWidget = @ptrCast(@alignCast(context orelse return));
    if (self.syncing) return;
    self.pickerChanged(value);
}

fn textWidth(text: []const u8) usize {
    var width: usize = 0;
    var offset: usize = 0;
    while (offset < text.len) {
        const decoded = ui.dom.decodeAt(text, offset);
        width += ui.dom.defaultMeasureWidth(decoded.cp);
        offset += decoded.len;
    }
    return width;
}

fn isMatched(matches: []const Match, offset: usize) bool {
    for (matches) |match| {
        if (offset >= match.start and offset < match.end) return true;
    }
    return false;
}

const SpanPaint = struct {
    fg: ui.Color,
    bold: bool = false,
    dim: bool = false,
    reverse: bool = false,
};

/// Appends a flex text run: no absolute position, the caller's flex container
/// decides its width. The browser quick pick uses `flex: 1` + text-overflow;
/// the terminal clips the run to the cells flex resolves for it.
fn appendFlexText(
    doc: *ui.Document,
    parent: *ui.Node,
    text: []const u8,
    paint: SpanPaint,
    matches: []const Match,
    class: css.Class,
) !?*ui.Node {
    if (text.len == 0) return null;
    const span = try doc.createElement(.span);
    try span.addClass(class);
    try span.setStyle(.{
        .color = paint.fg,
        .bold = if (paint.bold) true else null,
        .dim = if (paint.dim) true else null,
        .reverse = if (paint.reverse) true else null,
    });
    try appendTextRuns(doc, span, text, matches, paint);
    _ = try parent.appendChild(span);
    return span;
}

fn appendFlexGlyph(
    doc: *ui.Document,
    parent: *ui.Node,
    glyph: []const u8,
    paint: SpanPaint,
    class: css.Class,
) !?*ui.Node {
    return appendFlexText(doc, parent, glyph, paint, &.{}, class);
}

/// Icon column: one glyph cell plus the upstream padding gap.
fn appendFlexGlyphWithGap(
    doc: *ui.Document,
    parent: *ui.Node,
    glyph: u21,
    paint: SpanPaint,
) !?*ui.Node {
    var buffer: [8]u8 = undefined;
    const length = std.unicode.utf8Encode(glyph, &buffer) catch return null;
    buffer[length] = ' ';
    return appendFlexText(doc, parent, buffer[0 .. length + 1], paint, &.{}, css.Class.icon);
}

/// Appends one absolutely positioned, single-row text span. The optional
/// `matches` mark label/description ranges that the cell painter rendered bold.
fn addTextSpan(
    doc: *ui.Document,
    parent: *ui.Node,
    x: usize,
    y: usize,
    max_width: usize,
    text: []const u8,
    paint: SpanPaint,
    matches: []const Match,
) !?*ui.Node {
    if (max_width == 0 or text.len == 0) return null;
    const span = try doc.createElement(.span);
    try span.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = @floatFromInt(x) },
        .top = .{ .cells = @floatFromInt(y) },
        .width = .{ .cells = @floatFromInt(max_width) },
        .height = .{ .cells = 1 },
        .white_space = .pre,
        .overflow = .hidden,
        .color = paint.fg,
        .bold = if (paint.bold) true else null,
        .dim = if (paint.dim) true else null,
        .reverse = if (paint.reverse) true else null,
    });
    try appendTextRuns(doc, span, text, matches, paint);
    _ = try parent.appendChild(span);
    return span;
}

fn appendTextRuns(doc: *ui.Document, span: *ui.Node, text: []const u8, matches: []const Match, paint: SpanPaint) !void {
    if (matches.len == 0) {
        try appendRun(doc, span, text, paint, paint.bold);
        return;
    }
    var start: usize = 0;
    var offset: usize = 0;
    var bold = paint.bold or isMatched(matches, 0);
    while (offset < text.len) {
        const decoded = ui.dom.decodeAt(text, offset);
        if (decoded.len == 0) break;
        offset += decoded.len;
        const next_bold = paint.bold or (offset < text.len and isMatched(matches, offset));
        if (next_bold != bold or offset == text.len) {
            try appendRun(doc, span, text[start..offset], paint, bold);
            start = offset;
            bold = next_bold;
        }
    }
}

fn appendRun(doc: *ui.Document, span: *ui.Node, text: []const u8, paint: SpanPaint, bold: bool) !void {
    if (text.len == 0) return;
    const node = try doc.createText(text);
    try node.setStyle(.{
        .color = paint.fg,
        .bold = if (bold) true else null,
        .dim = if (paint.dim) true else null,
        .reverse = if (paint.reverse) true else null,
    });
    _ = try span.appendChild(node);
}

fn appendGlyph(doc: *ui.Document, parent: *ui.Node, x: usize, y: usize, glyph: []const u8, paint: SpanPaint) !?*ui.Node {
    return addTextSpan(doc, parent, x, y, 1, glyph, paint, &.{});
}

fn buttonCount(buttons: []const model.Button, width: usize) usize {
    return @min(buttons.len, (width -| 3) / 3);
}

/// Follows the browser toolbar: hidden buttons occupy no cells.
fn rowButtonCount(entry: model.Item, show: bool, width: usize) usize {
    var count: usize = 0;
    for (entry.buttons) |button| {
        if (show or button.always_visible) count += 1;
    }
    return @min(count, (width -| 3) / 3);
}

const ProgressGeometry = struct {
    x: usize,
    y: usize,
    width: usize,
};

/// The quantized progress bar cells along the bottom edge of the input row.
fn progressGeometry(layout: Layout, step: usize) ?ProgressGeometry {
    const inner = layout.inputContent();
    if (inner.width == 0) return null;
    const frames = 4000 / progress_frame_ms;
    const bit = @max(1, inner.width / 50);
    const width = @min(inner.width, bit + 4 * bit * @min(step, frames - step) / frames);
    const x = (inner.x - layout.x) + (inner.width - width) * step / (frames - 1);
    return .{ .x = x, .y = inner.y - layout.y, .width = width };
}

/// Streaming state hash for the rendered picker subtree.
const Fingerprint = struct {
    hasher: std.hash.Wyhash = std.hash.Wyhash.init(0),

    fn addRaw(self: *Fingerprint, value: u64) void {
        var bytes: [8]u8 = undefined;
        std.mem.writeInt(u64, &bytes, value, .little);
        self.hasher.update(&bytes);
    }

    fn addInt(self: *Fingerprint, value: usize) void {
        self.addRaw(@intCast(value));
    }

    fn addU64(self: *Fingerprint, value: u64) void {
        self.addRaw(value);
    }

    fn addBool(self: *Fingerprint, value: bool) void {
        self.addRaw(@intFromBool(value));
    }

    fn addStr(self: *Fingerprint, value: []const u8) void {
        self.addInt(value.len);
        self.hasher.update(value);
    }

    fn addColor(self: *Fingerprint, value: ui.Color) void {
        self.addRaw((@as(u64, value.r) << 16) | (@as(u64, value.g) << 8) | value.b);
    }

    fn addFloat(self: *Fingerprint, value: f64) void {
        self.addRaw(@bitCast(value));
    }

    fn finish(self: *Fingerprint) u64 {
        return self.hasher.final();
    }
};

fn findPart(node: *ui.Node, part: []const u8) ?*ui.Node {
    if (node.kind() == .element) {
        if (node.getAttribute("data-part")) |value| {
            if (std.mem.eql(u8, value, part)) return node;
        }
    }
    var child = node.firstChild();
    while (child) |current| : (child = current.nextSibling()) {
        if (findPart(current, part)) |found| return found;
    }
    return null;
}

fn findClass(node: *ui.Node, class: css.Class) ?*ui.Node {
    if (node.hasClass(class)) return node;
    var child = node.firstChild();
    while (child) |current| : (child = current.nextSibling()) {
        if (findClass(current, class)) |found| return found;
    }
    return null;
}

fn countPart(node: *ui.Node, part: []const u8) usize {
    var count: usize = if (node.kind() == .element and node.getAttribute("data-part") != null and
        std.mem.eql(u8, node.getAttribute("data-part").?, part)) 1 else 0;
    var child = node.firstChild();
    while (child) |current| : (child = current.nextSibling()) count += countPart(current, part);
    return count;
}

fn renderTestWidget(widget: *QuickPickWidget, window: *ui.Window, picker: *QuickPick, now: i64) !Layout {
    const layout = try widget.render(window.document().root.?, picker, now);
    try window.paintFrame();
    return layout;
}

test "QuickPickWidget: focus survives model and viewport changes and returns to the opener" {
    const allocator = std.testing.allocator;
    var window = try ui.Window.init(allocator, .{ .cols = 40, .rows = 10 });
    defer window.deinit();
    const doc = window.document();
    const host = try doc.createElement(.div);
    doc.setRoot(host);
    const opener = try doc.createElement(.button);
    opener.setFocusable(true);
    _ = try host.appendChild(opener);
    try std.testing.expect(opener.focus());

    var picker = try QuickPick.init(allocator, std.testing.io);
    defer picker.deinit();
    const widget = try QuickPickWidget.init(allocator);
    defer widget.deinit();
    _ = try widget.render(host, &picker, 0);
    const input = widget.input.currentNode().?;
    try std.testing.expectEqual(host, widget.controller.container.?.parent.?);
    try std.testing.expectEqual(input, doc.focusedElement().?);
    try picker.setItems(&.{.{ .item = .{ .label = "example" } }});
    try window.resize(60, 15);
    _ = try widget.render(host, &picker, 0);
    try std.testing.expectEqual(input, widget.input.currentNode().?);
    try std.testing.expectEqual(input, doc.focusedElement().?);
    try std.testing.expect(!widget.controller.hide());
    try std.testing.expectEqual(opener, doc.focusedElement().?);

    picker.enabled = false;
    _ = try widget.render(host, &picker, 0);
    try std.testing.expectEqual(widget.controller.container.?, doc.focusedElement().?);
    picker.enabled = true;
    _ = try widget.render(host, &picker, 0);
    try std.testing.expectEqual(input, doc.focusedElement().?);
    try std.testing.expect(!widget.controller.hide());
    try std.testing.expectEqual(opener, doc.focusedElement().?);

    _ = try widget.render(host, &picker, 0);
    const other = try doc.createElement(.button);
    other.setFocusable(true);
    _ = try host.appendChild(other);
    try std.testing.expect(other.focus());
    try std.testing.expect(!widget.controller.hide());
    try std.testing.expectEqual(other, doc.focusedElement().?);
}

test "QuickPickWidget: a full results page leaves room for the input and frame" {
    var picker = try QuickPick.init(std.testing.allocator, std.testing.io);
    defer picker.deinit();
    const items: [16]model.QuickPickItem = @splat(.{ .item = .{ .label = "file" } });
    try picker.setItems(&items);
    const widget = try QuickPickWidget.init(std.testing.allocator);
    defer widget.deinit();

    for (0..25) |rows| {
        const layout = widget.computeLayout(&picker, 80, rows);
        try std.testing.expectEqual(@min(rows, 18), layout.height);
        try std.testing.expectEqual(@min(rows -| (1 + 2 * layout.inset), 15), layout.list_rows);
    }
}

test "QuickPickWidget: a busy picker keeps the input row clear around the placeholder and caret" {
    const allocator = std.testing.allocator;
    var picker = try QuickPick.init(allocator, std.testing.io);
    defer picker.deinit();
    picker.setPlaceholder("Type a file");
    picker.setBusy(true);

    var window = try ui.Window.init(allocator, .{ .cols = 40, .rows = 10 });
    defer window.deinit();
    window.document().setRoot(try window.document().createElement(.div));
    const widget = try QuickPickWidget.init(allocator);
    defer widget.deinit();

    const layout = try renderTestWidget(widget, &window, &picker, clock.milliTimestamp(picker.io));
    try std.testing.expectEqual(@as(usize, 3), layout.height);

    const row = try window.grid().rowText(allocator, layout.content().y);
    defer allocator.free(row);
    try std.testing.expect(std.mem.indexOf(u8, row, "Type a file") != null);
    try std.testing.expect(std.mem.indexOf(u8, row, "…") == null);
    const grid = window.grid();
    try std.testing.expectEqual(@as(u21, 'T'), grid.cluster[grid.index(layout.content().x, layout.content().y)]);
    try std.testing.expectEqual(ui.screen.TextCursor{ .col = layout.content().x, .row = layout.content().y }, grid.text_cursor.?);
    try std.testing.expectEqual(
        @as(u16, 0),
        grid.attrs[grid.index(layout.content().x + 1, layout.content().y)] & ui.cell.Attr.inverse,
    );
}

test "QuickPickWidget: renders input, items, separators and active row" {
    const allocator = std.testing.allocator;
    var picker = try QuickPick.init(allocator, std.testing.io);
    defer picker.deinit();

    try picker.setItems(&.{
        .{ .separator = .{ .label = "file results" } },
        .{ .item = .{ .id = "a", .label = "alpha.txt", .description = "src" } },
        .{ .item = .{ .id = "b", .label = "beta.txt", .description = "src" } },
    });
    try picker.setValue("a");

    var window = try ui.Window.init(allocator, .{ .cols = 40, .rows = 10 });
    defer window.deinit();
    window.document().setRoot(try window.document().createElement(.div));
    const widget = try QuickPickWidget.init(allocator);
    defer widget.deinit();

    const layout = try renderTestWidget(widget, &window, &picker, clock.milliTimestamp(picker.io));
    try std.testing.expectEqual(@as(usize, 5), layout.height);

    const row = try window.grid().rowText(allocator, 2);
    defer allocator.free(row);
    try std.testing.expect(std.mem.indexOf(u8, row, "file results") != null);

    const name = std.mem.indexOf(u8, row, "alpha.txt") orelse return error.MissingLabel;
    try std.testing.expect(name < std.mem.indexOf(u8, row, "file results").?);
    const grid = window.grid();
    const right = layout.x + layout.width - 1;
    const bottom = layout.y + layout.height - 1;
    try std.testing.expectEqual(@as(u32, '╭'), grid.cluster[grid.index(layout.x, layout.y)]);
    try std.testing.expectEqual(@as(u32, '╮'), grid.cluster[grid.index(right, layout.y)]);
    try std.testing.expectEqual(@as(u32, '╰'), grid.cluster[grid.index(layout.x, bottom)]);
    try std.testing.expectEqual(@as(u32, '╯'), grid.cluster[grid.index(right, bottom)]);
    try std.testing.expectEqual(ui.Pointer.default, widget.pointerAt(&picker, layout.x + 1, layout.y));
    try std.testing.expectEqual(ui.Pointer.text, widget.pointerAt(&picker, layout.x + 1, layout.y + 1));
    try std.testing.expectEqual(ui.Pointer.pointer, widget.pointerAt(&picker, layout.x + 1, layout.y + 2));
    try std.testing.expectEqual(ui.Pointer.default, widget.pointerAt(&picker, 0, 0));

    const caps = ui.cell_border.parseReply("\x1bP1+bcell-border;ok;1;pen,rect,round,outside,radius\x1b\\").?;
    window.setCellBorders(caps.has(.pen));
    window.border_capabilities = caps;
    _ = try renderTestWidget(widget, &window, &picker, clock.milliTimestamp(picker.io));
    const joint = ui.cell_border.Joint;
    try std.testing.expect(window.grid().borderSetAt(layout.x, layout.y).joints & joint.top_left != 0);
    try std.testing.expect(window.grid().borderSetAt(right, layout.y).joints & joint.top_right != 0);
    try std.testing.expect(window.grid().borderSetAt(layout.x, bottom).joints & joint.bottom_left != 0);
    try std.testing.expect(window.grid().borderSetAt(right, bottom).joints & joint.bottom_right != 0);
}

test "QuickPickWidget: quick access rows keep one clipped icon-label line" {
    const allocator = std.testing.allocator;
    var picker = try QuickPick.init(allocator, std.testing.io);
    defer picker.deinit();
    const long_label = "a-file-name-that-is-quite-long.ts";
    const short_label = "alpha";
    const description = "src/vs/workbench/contrib/quickaccess/browser";
    try picker.setItems(&.{
        .{ .item = .{ .id = "a", .label = long_label, .description = description } },
        .{ .item = .{ .id = "b", .label = short_label, .description = description } },
    });

    var window = try ui.Window.init(allocator, .{ .cols = 24, .rows = 7 });
    defer window.deinit();
    window.document().setRoot(try window.document().createElement(.div));
    const widget = try QuickPickWidget.init(allocator);
    defer widget.deinit();

    const layout = try renderTestWidget(widget, &window, &picker, clock.milliTimestamp(picker.io));

    // The icon label is one inline line: a long name keeps the row and clips
    // the description behind it, instead of shrinking the name by a share.
    const long_row = try window.grid().rowText(allocator, layout.content().y + 1);
    defer allocator.free(long_row);
    try std.testing.expect(std.mem.indexOf(u8, long_row, "a-file-name-that-is") != null);
    try std.testing.expect(std.mem.indexOf(u8, long_row, "src/vs") == null);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, long_row, "\u{2026}"));

    // A short name leaves the inline description visible, clipped with the
    // same UI text ellipsis.
    const short_row = try window.grid().rowText(allocator, layout.content().y + 2);
    defer allocator.free(short_row);
    try std.testing.expect(std.mem.indexOf(u8, short_row, "alpha") != null);
    try std.testing.expect(std.mem.indexOf(u8, short_row, "src/vs") != null);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, short_row, "\u{2026}"));

    // The DOM keeps both full strings; truncation is paint-only.
    const content = try widget.controller.container.?.textContentAlloc(allocator);
    defer allocator.free(content);
    try std.testing.expect(std.mem.indexOf(u8, content, long_label) != null);
    try std.testing.expect(std.mem.indexOf(u8, content, short_label) != null);
    try std.testing.expect(std.mem.indexOf(u8, content, description) != null);
}

test "QuickPickWidget: supplied styles drive background, focus and highlight colors" {
    const allocator = std.testing.allocator;
    var picker = try QuickPick.init(allocator, std.testing.io);
    defer picker.deinit();
    try picker.setItems(&.{
        .{ .item = .{ .id = "a", .label = "alpha.txt" } },
        .{ .item = .{ .id = "b", .label = "beta.txt" } },
    });

    var window = try ui.Window.init(allocator, .{ .cols = 40, .rows = 10 });
    defer window.deinit();
    window.document().setRoot(try window.document().createElement(.div));
    const widget = try QuickPickWidget.init(allocator);
    defer widget.deinit();
    widget.setStyles(.{
        .background = .{ .r = 11, .g = 12, .b = 13 },
        .foreground = .{ .r = 210, .g = 211, .b = 212 },
        .active_background = .{ .r = 21, .g = 22, .b = 23 },
        .hover_background = .{ .r = 31, .g = 32, .b = 33 },
        .focus_border = .{ .r = 41, .g = 42, .b = 43 },
    });
    try std.testing.expect(widget.dom_dirty);

    const layout = try renderTestWidget(widget, &window, &picker, clock.milliTimestamp(picker.io));
    const grid = window.grid();
    try std.testing.expectEqual(widget.styles, widget.colors);
    try std.testing.expectEqual(ui.cell.packColor(widget.styles.active_background), grid.bg[grid.index(layout.x + 1, layout.y + layout.inset + 1)]);
    try std.testing.expectEqual(ui.cell.packColor(widget.styles.background), grid.bg[grid.index(layout.x + 1, layout.y + layout.inset + 2)]);
    widget.hover_index = 1;
    _ = try renderTestWidget(widget, &window, &picker, clock.milliTimestamp(picker.io));
    try std.testing.expectEqual(ui.cell.packColor(widget.styles.hover_background), window.grid().bg[window.grid().index(layout.x + 1, layout.y + layout.inset + 2)]);
}

test "QuickPickWidget: progress starts at 800 ms, advances and clears on completion" {
    const allocator = std.testing.allocator;
    var window = try ui.Window.init(allocator, .{ .cols = 80, .rows = 20 });
    defer window.deinit();
    window.document().setRoot(try window.document().createElement(.div));
    const widget = try QuickPickWidget.init(allocator);
    defer widget.deinit();
    var picker = try QuickPick.init(allocator, std.testing.io);
    defer picker.deinit();

    picker.setBusy(true);
    const start = picker.busy_since_ms;
    const inner = (try renderTestWidget(widget, &window, &picker, start + 799)).content();
    const first = window.grid().index(inner.x, inner.y);
    try std.testing.expectEqual(@as(?usize, null), widget.progress_frame);
    try std.testing.expectEqual(@as(i32, 1), widget.animationTimeout(&picker, start + 799, 250));
    try std.testing.expect(widget.needsAnimationFrame(&picker, start + 800));
    _ = try renderTestWidget(widget, &window, &picker, start + 800);
    try std.testing.expect(window.grid().attrs[first] & ui.cell.Attr.underline != 0);
    _ = try renderTestWidget(widget, &window, &picker, start + 2800);
    try std.testing.expect(window.grid().attrs[first] & ui.cell.Attr.underline == 0);
    const middle = window.grid().index(inner.x + inner.width / 2, inner.y);
    try std.testing.expect(window.grid().attrs[middle] & ui.cell.Attr.underline != 0);
    picker.setBusy(false);
    _ = try renderTestWidget(widget, &window, &picker, start + 2801);
    try std.testing.expect(window.grid().attrs[middle] & ui.cell.Attr.underline == 0);
    try std.testing.expect(!widget.needsAnimationFrame(&picker, start + 4000));
}

test "QuickPickWidget: overflow scrollbar reveals on hover, pages by track and drags past the list" {
    const allocator = std.testing.allocator;
    var window = try ui.Window.init(allocator, .{ .cols = 80, .rows = 26 });
    defer window.deinit();
    window.document().setRoot(try window.document().createElement(.div));
    const widget = try QuickPickWidget.init(allocator);
    defer widget.deinit();
    var picker = try QuickPick.init(allocator, std.testing.io);
    defer picker.deinit();
    const items: [60]model.QuickPickItem = @splat(.{ .item = .{ .label = "file" } });
    try picker.setItems(&items);
    picker.show();
    const inner = (try renderTestWidget(widget, &window, &picker, 0)).content();
    const x = inner.x + inner.width - 1;
    const y = inner.y + 1;
    const i = window.grid().index(x, y);
    const thumb_color = window.grid().bg[i];
    try std.testing.expect(widget.scrollbar_visible);
    _ = try renderTestWidget(widget, &window, &picker, 500);
    try std.testing.expect(!widget.scrollbar_visible);
    try std.testing.expect(thumb_color != window.grid().bg[i]);
    var event = ui.MouseEvent{ .kind = .move, .x = x, .y = y };
    _ = widget.handleMouse(&picker, &event);
    _ = try renderTestWidget(widget, &window, &picker, 900);
    try std.testing.expect(widget.scrollbar_visible);
    try std.testing.expect(widget.over_thumb);
    try std.testing.expect(window.grid().bg[i] != thumb_color);
    event.kind = .down;
    event.button = .left;
    _ = widget.handleMouse(&picker, &event);
    event.kind = .move;
    event.x = 0;
    event.y = inner.y + inner.height + 4;
    _ = widget.handleMouse(&picker, &event);
    try std.testing.expectEqual(items.len - inner.list_rows, picker.scroll_top);
    event.kind = .up;
    _ = widget.handleMouse(&picker, &event);
    try std.testing.expect(widget.drag == null);
    _ = try renderTestWidget(widget, &window, &picker, 1000);
    event = .{ .kind = .click, .x = x, .y = y, .button = .left };
    _ = widget.handleMouse(&picker, &event);
    try std.testing.expectEqual(@as(usize, 0), picker.scroll_top);
    try std.testing.expect(picker.isVisible());
    try std.testing.expect(picker.selected_index == null);
    widget.scroll_by_page = true;
    picker.scroll_top = 0;
    _ = try renderTestWidget(widget, &window, &picker, 1010);
    event = .{ .kind = .click, .x = x, .y = inner.y + inner.list_rows, .button = .left };
    _ = widget.handleMouse(&picker, &event);
    try std.testing.expectEqual(inner.list_rows, picker.scroll_top);
    _ = try renderTestWidget(widget, &window, &picker, 1020);
    event.y = inner.y + 1;
    _ = widget.handleMouse(&picker, &event);
    try std.testing.expectEqual(@as(usize, 0), picker.scroll_top);
    try picker.setItems(items[0..2]);
    _ = try renderTestWidget(widget, &window, &picker, 1100);
    try std.testing.expect(widget.scrollbar == null);
}

test "QuickPickWidget: DOM scrollbar drags and wheel scrolls through the retained ScrollView" {
    const allocator = std.testing.allocator;
    var window = try ui.Window.init(allocator, .{ .cols = 80, .rows = 26 });
    defer window.deinit();
    window.document().setRoot(try window.document().createElement(.div));
    const widget = try QuickPickWidget.init(allocator);
    defer widget.deinit();
    var picker = try QuickPick.init(allocator, std.testing.io);
    defer picker.deinit();
    const items: [60]model.QuickPickItem = @splat(.{ .item = .{ .label = "file" } });
    try picker.setItems(&items);
    picker.show();
    const layout = try renderTestWidget(widget, &window, &picker, 0);
    const inner = layout.content();
    const x = inner.x + inner.width - 1;
    const y = inner.y + 1;
    const doc = window.document();

    var down = ui.MouseEvent{ .kind = .down, .button = .left, .x = x, .y = y };
    _ = try window.dispatchMouseAt(&down);
    try std.testing.expect(doc.pointer_capture != null);
    var move = ui.MouseEvent{ .kind = .move, .button = .left, .x = x, .y = inner.y + inner.height + 4 };
    _ = try window.dispatchMouseAt(&move);
    try std.testing.expect(picker.scroll_top > 0);
    var up = ui.MouseEvent{ .kind = .up, .button = .left, .x = x, .y = inner.y + inner.height + 4 };
    _ = try window.dispatchMouseAt(&up);
    try std.testing.expect(doc.pointer_capture == null);

    picker.scroll_top = 0;
    _ = try renderTestWidget(widget, &window, &picker, 10);
    var wheel = ui.MouseEvent{ .kind = .wheel, .x = inner.x + 2, .y = y, .delta_y = 1 };
    _ = try window.dispatchMouseAt(&wheel);
    try std.testing.expect(picker.scroll_top > 0);
}

test "QuickPickWidget: session title, password and validation render without exposing value" {
    const a = std.testing.allocator;
    var picker = try QuickPick.init(a, std.testing.io);
    defer picker.deinit();
    picker.title = "Credential";
    picker.prompt = "Prompt";
    picker.validation_message = "Try again";
    picker.password = true;
    try picker.setValue("é秘密");
    var window = try ui.Window.init(a, .{ .cols = 40, .rows = 10 });
    defer window.deinit();
    window.document().setRoot(try window.document().createElement(.div));
    const widget = try QuickPickWidget.init(a);
    defer widget.deinit();
    const layout = try renderTestWidget(widget, &window, &picker, clock.milliTimestamp(picker.io));
    const header = try window.grid().rowText(a, layout.content().y);
    defer a.free(header);
    const value = try window.grid().rowText(a, layout.inputContent().y);
    defer a.free(value);
    const footer = try window.grid().rowText(a, layout.content().y + layout.content().height - 1);
    defer a.free(footer);
    try std.testing.expect(std.mem.indexOf(u8, header, "Credential") != null);
    try std.testing.expect(std.mem.indexOf(u8, value, "***") != null);
    try std.testing.expect(std.mem.indexOf(u8, value, "秘密") == null);
    try std.testing.expect(std.mem.indexOf(u8, footer, "Try again") != null);
}

test "QuickPickWidget: multi-select and extension buttons are reachable by keyboard" {
    const a = std.testing.allocator;
    var picker = try QuickPick.init(a, std.testing.io);
    defer picker.deinit();
    const Receiver = struct {
        handle: ?i64 = null,
        is_item: bool = false,
        fn receive(context: *anyopaque, item: ?[]const u8, button: model.Button) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.handle = button.handle;
            self.is_item = item != null;
        }
    };
    var receiver: Receiver = .{};
    picker.buttons = &.{.{ .handle = -1, .tooltip = "Back", .glyph = '←' }};
    picker.on_button = Receiver.receive;
    picker.on_button_context = &receiver;
    picker.can_select_many = true;
    try picker.setItems(&.{.{ .item = .{ .id = "a", .label = "Alpha", .buttons = &.{.{ .handle = 2, .tooltip = "Configure" }} } }});
    var window = try ui.Window.init(a, .{ .cols = 50, .rows = 10 });
    defer window.deinit();
    window.document().setRoot(try window.document().createElement(.div));
    const widget = try QuickPickWidget.init(a);
    defer widget.deinit();
    const Icons = struct {
        fn resolve(_: *anyopaque, _: []const u8) ?FileIcon {
            return .{ .glyph = 'F', .color = .{ .r = 200, .g = 200, .b = 200 } };
        }
    };
    widget.file_icon_provider = .{ .context = undefined, .resolve = Icons.resolve };
    const layout = try renderTestWidget(widget, &window, &picker, clock.milliTimestamp(picker.io));
    var toggle = ui.KeyEvent{ .key = .{ .char = ' ' }, .mods = .{ .ctrl = true } };
    try std.testing.expect(widget.handleKey(&picker, &toggle));
    try std.testing.expect(picker.isChecked("a"));
    _ = try renderTestWidget(widget, &window, &picker, clock.milliTimestamp(picker.io));
    const row = try window.grid().rowText(a, layout.inputContent().y + 1);
    defer a.free(row);
    try std.testing.expect(std.mem.indexOf(u8, row, "☑") != null);
    try std.testing.expect(std.mem.indexOf(u8, row, "Alpha") != null);
    var tab = ui.KeyEvent{ .key = .tab };
    var enter = ui.KeyEvent{ .key = .enter };
    try std.testing.expect(widget.handleKey(&picker, &tab));
    try std.testing.expect(widget.handleKey(&picker, &enter));
    try std.testing.expectEqual(@as(?i64, -1), receiver.handle);
    try std.testing.expect(!receiver.is_item);
    try std.testing.expect(widget.handleKey(&picker, &tab));
    try std.testing.expect(widget.handleKey(&picker, &tab));
    try std.testing.expect(widget.handleKey(&picker, &enter));
    try std.testing.expectEqual(@as(?i64, 2), receiver.handle);
    try std.testing.expect(receiver.is_item);
}

test "QuickPickWidget: item buttons are hidden until their row is active" {
    const allocator = std.testing.allocator;
    var picker = try QuickPick.init(allocator, std.testing.io);
    defer picker.deinit();
    const plain = [_]model.Button{.{ .handle = 1, .tooltip = "Configure" }};
    const always = [_]model.Button{.{ .handle = 2, .tooltip = "Remove", .always_visible = true }};
    try picker.setItems(&.{
        .{ .item = .{ .id = "a", .label = "first", .buttons = &plain } },
        .{ .item = .{ .id = "b", .label = "second", .buttons = &always } },
        .{ .item = .{ .id = "c", .label = "third", .buttons = &plain } },
    });

    var window = try ui.Window.init(allocator, .{ .cols = 40, .rows = 10 });
    defer window.deinit();
    window.document().setRoot(try window.document().createElement(.div));
    const widget = try QuickPickWidget.init(allocator);
    defer widget.deinit();

    _ = try renderTestWidget(widget, &window, &picker, clock.milliTimestamp(picker.io));
    const root = window.document().root.?;
    // The active first row and the always-visible button of the second row
    // take a cell; the third row's idle button is hidden like the upstream
    // toolbar (`display: none` until hover/focus).
    try std.testing.expectEqual(@as(usize, 2), countPart(root, "button"));

    widget.hover_index = 2;
    _ = try renderTestWidget(widget, &window, &picker, clock.milliTimestamp(picker.io));
    try std.testing.expectEqual(@as(usize, 3), countPart(root, "button"));
}

test "QuickPickWidget: separate modifier keys and consecutive chords on the grid" {
    const allocator = std.testing.allocator;
    var picker = try QuickPick.init(allocator, std.testing.io);
    defer picker.deinit();
    try picker.setItems(&.{
        .{ .item = .{ .label = "active" } },
        .{ .item = .{ .label = "history", .keybinding = .{
            .chords = &.{.{ .ctrl_key = false, .shift_key = true, .alt_key = true, .meta_key = false, .key_label = "H", .key_aria_label = "H" }},
            .aria_label = "Shift+Option+H",
        } } },
        .{ .item = .{ .label = "theme", .keybinding = .{
            .chords = &.{
                .{ .ctrl_key = false, .shift_key = false, .alt_key = false, .meta_key = true, .key_label = "K", .key_aria_label = "K" },
                .{ .ctrl_key = false, .shift_key = false, .alt_key = false, .meta_key = true, .key_label = "T", .key_aria_label = "T" },
            },
            .aria_label = "Command+K Command+T",
        } } },
    });
    var window = try ui.Window.init(allocator, .{ .cols = 100, .rows = 16 });
    defer window.deinit();
    window.document().setRoot(try window.document().createElement(.div));
    const widget = try QuickPickWidget.init(allocator);
    defer widget.deinit();
    _ = try renderTestWidget(widget, &window, &picker, 0);
    const key = findPart(window.document().root.?, "keycap").?;
    try std.testing.expect(key.hasClass(@import("../../../base/browser/ui/keybindingLabel/keybindingLabel_css.zig").Class.monaco_keybinding_key));
    const rect = key.boundingRect();
    const grid = window.grid();
    const history = try grid.rowText(allocator, rect.y.snap());
    defer allocator.free(history);
    try std.testing.expect(std.mem.indexOf(u8, history, if (OS == .Macintosh) "⇧   ⌥   H" else "Shift  +  Alt  +  H") != null);
    const theme = try grid.rowText(allocator, rect.y.snap() + 1);
    defer allocator.free(theme);
    const expected = switch (OS) {
        .Macintosh => "⌘   K     ⌘   T",
        .Linux => "Super  +  K     Super  +  T",
        .Windows => "Windows  +  K     Windows  +  T",
    };
    try std.testing.expect(std.mem.indexOf(u8, theme, expected) != null);
    const x = ui.cell.snap(rect.floatX() + rect.floatW());
    try std.testing.expectEqual(ui.cell.packColor(widget.styles.keybinding_background), grid.bg[grid.index(x - 1, rect.y.snap())]);
    try std.testing.expectEqual(ui.cell.packColor(widget.styles.background), grid.bg[grid.index(x, rect.y.snap())]);
}

test "QuickPickWidget: DOM rows, checkbox, keycaps, progress and scrollbar" {
    const allocator = std.testing.allocator;
    var picker = try QuickPick.init(allocator, std.testing.io);
    defer picker.deinit();
    var items: [20]model.QuickPickItem = undefined;
    items[0] = .{ .separator = .{ .label = "Group" } };
    items[1] = .{ .item = .{
        .id = "a",
        .label = "alpha",
        .description = "src",
        .keybinding = .{
            .chords = &.{.{ .ctrl_key = true, .shift_key = false, .alt_key = false, .meta_key = false, .key_label = "P", .key_aria_label = "P" }},
            .aria_label = "Control+P",
        },
        .file_icon = true,
        .actions = &.{.open_side},
        .buttons = &.{.{ .handle = 2, .tooltip = "Configure", .glyph = '⚙' }},
    } };
    for (items[2..]) |*item| item.* = .{ .item = .{ .label = "file" } };
    try picker.setItems(&items);
    picker.can_select_many = true;
    try picker.toggleActiveChecked();
    picker.buttons = &.{.{ .handle = 9, .tooltip = "Back", .glyph = '←' }};
    picker.setBusy(true);

    var window = try ui.Window.init(allocator, .{ .cols = 50, .rows = 12 });
    defer window.deinit();
    window.document().setRoot(try window.document().createElement(.div));
    const widget = try QuickPickWidget.init(allocator);
    defer widget.deinit();
    const Icons = struct {
        fn resolve(_: *anyopaque, _: []const u8) ?FileIcon {
            return .{ .glyph = 'F', .color = .{ .r = 200, .g = 200, .b = 200 } };
        }
    };
    widget.file_icon_provider = .{ .context = undefined, .resolve = Icons.resolve };
    const caps = ui.cell_border.parseReply("\x1bP1+bcell-border;ok;1;pen,rect,round,outside,radius\x1b\\").?;
    window.setCellBorders(caps.has(.pen));
    window.border_capabilities = caps;

    const now = picker.busy_since_ms + 1000;
    const layout = try renderTestWidget(widget, &window, &picker, now);
    try std.testing.expect(layout.list_rows > 0);
    try std.testing.expect(picker.rows.items.len > layout.list_rows);

    // Inspect the rendered DOM snapshot.
    const surface_row = try (window.grid()).rowText(allocator, layout.inputContent().y - layout.y + 1);
    defer allocator.free(surface_row);
    try std.testing.expect(std.mem.indexOf(u8, surface_row, "alpha") != null);

    const doc = window.document();
    const root = doc.root.?;
    try std.testing.expectEqual(@as(usize, layout.list_rows), countPart(root, "row"));
    try std.testing.expect(findPart(root, "input") != null);
    try std.testing.expect(findPart(root, "progress") != null);
    try std.testing.expect(findPart(root, "scrollbar") != null);
    try std.testing.expect(findPart(root, "action") != null);
    try std.testing.expect(findPart(root, "button") != null);
    try std.testing.expect(findPart(root, "keycap") != null);

    const checkbox = findPart(root, "checkbox").?;
    const checkbox_text = try checkbox.textContentAlloc(allocator);
    defer allocator.free(checkbox_text);
    try std.testing.expectEqualStrings("☑ ", checkbox_text);

    const label = findPart(root, "label").?;
    const label_text = try label.textContentAlloc(allocator);
    defer allocator.free(label_text);
    try std.testing.expectEqualStrings("alpha", label_text);
    // One-cell inset + one-cell row start + checkbox (2) + file icon (2).
    try std.testing.expectEqual(@as(usize, layout.x + 5), ui.cell.snap(label.boundingRect().floatX()));

    // Upstream flex tree: row > entry > label > rows; separator and action
    // bar are children of entry, not absolutely positioned row children.
    const row_node = findPart(root, "row").?;
    const entry_node = findClass(root, css.Class.entry).?;
    const label_node = findClass(root, css.Class.label).?;
    const rows_node = findClass(root, css.Class.rows).?;
    const icon_label = findClass(root, css.Class.icon_label).?;
    const action_bar = findClass(root, css.Class.action_bar).?;
    try std.testing.expect(entry_node.parent == row_node);
    try std.testing.expect(label_node.parent == entry_node);
    try std.testing.expect(rows_node.parent == label_node);
    try std.testing.expect(icon_label.parent != null and icon_label.parent.?.hasClass(css.Class.row));
    try std.testing.expect(action_bar.parent == entry_node);
    const surface = &window;
    try std.testing.expectEqual(ui.Display.flex, surface.box_tree.find(entry_node).?.styleConst().display);
    try std.testing.expectEqual(ui.Display.flex, surface.box_tree.find(rows_node).?.styleConst().display);
    try std.testing.expectEqual(ui.Position.static, surface.box_tree.find(action_bar).?.styleConst().position);

    const keycap = findPart(root, "keycap").?;
    const keycap_text = try keycap.textContentAlloc(allocator);
    defer allocator.free(keycap_text);
    try std.testing.expectEqualStrings(if (OS == .Macintosh) "⌃" else "Ctrl", keycap_text);
    try std.testing.expectEqual(@as(usize, 2), countPart(root, "keycap"));
    try std.testing.expectEqualStrings("Control+P", keycap.parent.?.getAttribute("aria-label").?);
    try std.testing.expect(std.mem.indexOf(u8, surface_row, if (OS == .Macintosh) "⌃   P" else "Ctrl  +  P") != null);

    // Pointer shapes still come from the widget hit geometry over the DOM rows.
    try std.testing.expectEqual(ui.Pointer.pointer, widget.pointerAt(&picker, layout.x + 2, layout.inputContent().y + 1));
    try std.testing.expectEqual(ui.Pointer.text, widget.pointerAt(&picker, layout.x + 2, layout.inputContent().y));

    // Unchanged state reuses the retained subtree; flipping the check state
    // rebuilds it in place.
    const fingerprint = widget.dom_fingerprint;
    _ = try renderTestWidget(widget, &window, &picker, now);
    try std.testing.expectEqual(fingerprint, widget.dom_fingerprint);
    try std.testing.expect(findPart(root, "label").? == label);
    try picker.toggleActiveChecked();
    _ = try renderTestWidget(widget, &window, &picker, now);
    const unchecked = try findPart(root, "checkbox").?.textContentAlloc(allocator);
    defer allocator.free(unchecked);
    try std.testing.expectEqualStrings("☐ ", unchecked);
}

test "QuickPickWidget: exposes item id metadata and clears it when absent" {
    const allocator = std.testing.allocator;
    var window = try ui.Window.init(allocator, .{ .cols = 50, .rows = 8 });
    defer window.deinit();
    window.document().setRoot(try window.document().createElement(.div));
    var picker = try QuickPick.init(allocator, std.testing.io);
    defer picker.deinit();
    const with_id = [_]model.QuickPickItem{.{ .item = .{ .id = "item-id", .label = "item with id" } }};
    try picker.setItems(&with_id);
    const widget = try QuickPickWidget.init(allocator);
    defer widget.deinit();
    _ = try renderTestWidget(widget, &window, &picker, 0);
    const entry = findClass(window.document().root.?, css.Class.entry).?;
    try std.testing.expectEqualStrings("item-id", entry.getAttribute("data-quick-input-id").?);
    const without_id = [_]model.QuickPickItem{.{ .item = .{ .label = "item without id" } }};
    try picker.setItems(&without_id);
    _ = try renderTestWidget(widget, &window, &picker, 0);
    const recycled = findClass(window.document().root.?, css.Class.entry).?;
    try std.testing.expect(recycled.getAttribute("data-quick-input-id") == null);
}

test "QuickPickWidget: result rows expose picker test ids only when enabled" {
    const allocator = std.testing.allocator;
    var window = try ui.Window.init(allocator, .{ .cols = 50, .rows = 8, .test_ids = true });
    defer window.deinit();
    window.document().setRoot(try window.document().createElement(.div));
    var picker = try QuickPick.init(allocator, std.testing.io);
    defer picker.deinit();
    const items = [_]model.QuickPickItem{
        .{ .item = .{ .label = "first" } },
        .{ .item = .{ .label = "second" } },
    };
    try picker.setItems(&items);
    const widget = try QuickPickWidget.init(allocator);
    defer widget.deinit();
    _ = try renderTestWidget(widget, &window, &picker, 0);
    const rows = try window.document().findAllByTestId(allocator, "picker");
    defer allocator.free(rows);
    try std.testing.expectEqual(@as(usize, 2), rows.len);
    try std.testing.expectEqualStrings("row", rows[0].getAttribute("data-part").?);
    try std.testing.expectEqualStrings("row", rows[1].getAttribute("data-part").?);
    try std.testing.expectEqualStrings("picker-input", widget.input_row.?.getTestId().?);
    const rects = try window.testIdRects(allocator);
    defer allocator.free(rects);
    try std.testing.expectEqual(@as(usize, 4), rects.len);
    try std.testing.expectEqualStrings("quick-input", rects[0].test_id);
    try std.testing.expectEqualStrings("picker-input", rects[1].test_id);
    try std.testing.expectEqualStrings("picker", rects[2].test_id);
    try std.testing.expectEqualStrings("picker", rects[3].test_id);
    try std.testing.expectEqual(rects[1].rect.bottom, rects[2].rect.y);
    try std.testing.expectEqual(rects[2].rect.bottom, rects[3].rect.y);

    var disabled = try ui.Window.init(allocator, .{ .cols = 50, .rows = 8 });
    defer disabled.deinit();
    disabled.document().setRoot(try disabled.document().createElement(.div));
    var other_picker = try QuickPick.init(allocator, std.testing.io);
    defer other_picker.deinit();
    try other_picker.setItems(&items);
    const disabled_widget = try QuickPickWidget.init(allocator);
    defer disabled_widget.deinit();
    _ = try renderTestWidget(disabled_widget, &disabled, &other_picker, 0);
    const attr = try disabled.document().findAllByAttribute(allocator, "data-testid", "picker");
    defer allocator.free(attr);
    try std.testing.expectEqual(@as(usize, 0), attr.len);
}

test "QuickPickWidget: titled input and message are separate from results" {
    const allocator = std.testing.allocator;
    var window = try ui.Window.init(allocator, .{ .cols = 50, .rows = 8, .test_ids = true });
    defer window.deinit();
    window.document().setRoot(try window.document().createElement(.div));
    var picker = try QuickPick.init(allocator, std.testing.io);
    defer picker.deinit();
    picker.title = "Git";
    picker.placeholder = "Username for fixture";
    picker.prompt = "Prompt";
    const widget = try QuickPickWidget.init(allocator);
    defer widget.deinit();
    const layout = try renderTestWidget(widget, &window, &picker, 0);
    try std.testing.expectEqual(@as(usize, 1), layout.header_rows);
    try std.testing.expectEqual(@as(usize, 0), layout.list_rows);
    try std.testing.expectEqual(@as(usize, 1), layout.footer_rows);
    try std.testing.expectEqualStrings("picker-input", widget.input_row.?.getTestId().?);
    const footer = findPart(window.document().root.?, "footer").?;
    try std.testing.expectEqualStrings("picker-message", footer.getTestId().?);
    try std.testing.expect(window.document().findByTestId("picker") == null);
    const rects = try window.testIdRects(allocator);
    defer allocator.free(rects);
    try std.testing.expectEqual(@as(usize, 3), rects.len);
    try std.testing.expectEqualStrings("quick-input", rects[0].test_id);
    try std.testing.expectEqualStrings("picker-message", rects[1].test_id);
    try std.testing.expectEqualStrings("picker-input", rects[2].test_id);
    try std.testing.expectEqual(rects[1].rect.y, rects[2].rect.bottom);
}

test "QuickPickWidget: title bar is hidden when empty" {
    const allocator = std.testing.allocator;
    var picker = try QuickPick.init(allocator, std.testing.io);
    defer picker.deinit();
    const widget = try QuickPickWidget.init(allocator);
    defer widget.deinit();
    try std.testing.expectEqual(@as(usize, 0), widget.computeLayout(&picker, 40, 10).header_rows);
    picker.title = "Title";
    try std.testing.expectEqual(@as(usize, 1), widget.computeLayout(&picker, 40, 10).header_rows);
    picker.title = "";
    picker.buttons = &.{.{ .handle = 1, .tooltip = "Back" }};
    try std.testing.expectEqual(@as(usize, 1), widget.computeLayout(&picker, 40, 10).header_rows);
    picker.buttons = &.{};
    try std.testing.expectEqual(@as(usize, 0), widget.computeLayout(&picker, 40, 10).header_rows);
}

test "QuickPickWidget: removes its widget from the container when disposed" {
    const allocator = std.testing.allocator;
    var window = try ui.Window.init(allocator, .{ .cols = 40, .rows = 10 });
    defer window.deinit();
    const root = try window.document().createElement(.div);
    window.document().setRoot(root);
    var picker = try QuickPick.init(allocator, std.testing.io);
    defer picker.deinit();
    const widget = try QuickPickWidget.init(allocator);
    var disposed = false;
    defer if (!disposed) widget.deinit();
    _ = try renderTestWidget(widget, &window, &picker, 0);
    try std.testing.expect(findClass(root, css.Class.widget) != null);
    widget.deinit();
    disposed = true;
    try std.testing.expect(findClass(root, css.Class.widget) == null);
}

test "QuickPickWidget: file rows use the supplied icon presentation and full labels" {
    const allocator = std.testing.allocator;
    var picker = try QuickPick.init(allocator, std.testing.io);
    defer picker.deinit();
    const items = [_]model.QuickPickItem{
        .{ .item = .{
            .id = "audio",
            .label = "AudioDiagnostics.cs",
            .description = "Speech",
            .file_icon = true,
            .highlights = .{ .label = &.{.{ .start = 0, .end = 3 }} },
        } },
        .{ .item = .{ .label = "PcmCapture.cs", .file_icon = true } },
    };
    try picker.setItems(&items);

    const Icons = struct {
        fn resolve(_: *anyopaque, _: []const u8) ?FileIcon {
            return .{ .glyph = 0xE648, .color = .{ .r = 0x68, .g = 0x21, .b = 0x7a } };
        }
    };
    var window = try ui.Window.init(allocator, .{ .cols = 60, .rows = 8 });
    defer window.deinit();
    window.document().setRoot(try window.document().createElement(.div));
    const widget = try QuickPickWidget.init(allocator);
    defer widget.deinit();
    widget.file_icon_provider = .{ .context = undefined, .resolve = Icons.resolve };

    const layout = try renderTestWidget(widget, &window, &picker, picker.busy_since_ms);

    const doc = window.document();
    const root = doc.root.?;
    const label = findPart(root, "label").?;
    const label_text = try label.textContentAlloc(allocator);
    defer allocator.free(label_text);
    try std.testing.expectEqualStrings("AudioDiagnostics.cs", label_text);

    const icon = findPart(root, "file-icon").?;
    const icon_text = try icon.textContentAlloc(allocator);
    defer allocator.free(icon_text);
    var expected: [8]u8 = undefined;
    const expected_len = try std.unicode.utf8Encode(0xE648, &expected);
    expected[expected_len] = ' ';
    try std.testing.expectEqualStrings(expected[0 .. expected_len + 1], icon_text);

    const row = try (window.grid()).rowText(allocator, layout.inputContent().y - layout.y + 1);
    defer allocator.free(row);
    try std.testing.expect(std.mem.indexOf(u8, row, "AudioDiagnostics.cs") != null);
    try std.testing.expect(std.mem.indexOf(u8, row, "Speech") != null);
}

test "QuickPickWidget: multi-select header, right-aligned group, keyboard and OK hit testing" {
    const a = std.testing.allocator;
    var window = try ui.Window.init(a, .{ .cols = 100, .rows = 20 });
    defer window.deinit();
    const doc = window.document();
    doc.setRoot(try doc.createElement(.div));
    const widget = try QuickPickWidget.init(a);
    defer widget.deinit();
    var picker = try QuickPick.init(a, std.testing.io);
    defer picker.deinit();

    var accepted = false;
    picker.on_accept_context = &accepted;
    picker.on_accept = struct {
        fn accept(context: *anyopaque) void {
            const result: *bool = @ptrCast(@alignCast(context));
            result.* = true;
        }
    }.accept;
    picker.can_select_many = true;
    picker.placeholder = "Select one/more history item references to view, type to filter";
    picker.item_activation = .none;
    try picker.setItems(&.{
        .{ .separator = .{ .label = "branches" } },
        .{ .item = .{ .id = "feature", .label = "feature", .description = "abc1234", .icon = icon_presentation.codicon(codicons.Codicon.gitBranch, "B") } },
    });
    try picker.setCheckedIds(&.{"hidden"});
    const layout = try renderTestWidget(widget, &window, &picker, 0);
    const inner = layout.inputContent();
    const header = try window.grid().rowText(a, inner.y);
    defer a.free(header);
    try std.testing.expect(std.mem.indexOf(u8, header, picker.placeholder) != null);
    try std.testing.expect(std.mem.indexOf(u8, header, "1 Selected") != null);
    try std.testing.expect(std.mem.indexOf(u8, header, "OK") != null);
    const row = try window.grid().rowText(a, inner.y + 1);
    defer a.free(row);
    try std.testing.expect(std.mem.indexOf(u8, row, "☐ B feature abc1234") != null);
    const group = findPart(doc.root.?, "separator").?;
    try std.testing.expect(ui.cell.snap(group.boundingRect().floatX()) >= inner.x + inner.width - 12);
    const ok_x = inner.x + inner.width - 2;
    try std.testing.expectEqual(ui.Pointer.pointer, widget.pointerAt(&picker, ok_x, inner.y));
    try std.testing.expectEqual(ui.cell.packColor(widget.styles.button_background), window.grid().bg[window.grid().index(ok_x, inner.y)]);
    try std.testing.expectEqual(ui.cell.packColor(widget.styles.badge_background), window.grid().bg[window.grid().index(ok_x - 6, inner.y)]);
    try std.testing.expect(findPart(doc.root.?, "ok").?.hasClass(css.Class.overlay_label));

    var down = ui.KeyEvent{ .key = .down };
    var space = ui.KeyEvent{ .key = .{ .text = " " } };
    try std.testing.expect(widget.handleKey(&picker, &down));
    try std.testing.expect(widget.handleKey(&picker, &space));
    try std.testing.expect(picker.isChecked("feature"));
    _ = try renderTestWidget(widget, &window, &picker, 0);
    const updated = try window.grid().rowText(a, inner.y);
    defer a.free(updated);
    try std.testing.expect(std.mem.indexOf(u8, updated, "2 Selected") != null);
    try std.testing.expectEqual(@as(u32, '│'), window.grid().cluster[window.grid().index(layout.x, inner.y + 1)]);
    var letter = ui.KeyEvent{ .key = .{ .char = 'a' } };
    try std.testing.expect(widget.handleKey(&picker, &letter));
    try std.testing.expectEqualStrings("a", picker.value.items);
    var click = ui.MouseEvent{ .kind = .down, .button = .left, .x = ok_x, .y = inner.y };
    try std.testing.expect(widget.handleMouse(&picker, &click));
    try std.testing.expect(accepted);
}

test "QuickPickWidget: description hover is delayed and canceled when leaving the row" {
    const a = std.testing.allocator;
    const dispatch = @import("../../../base/common/windowDispatch.zig");
    var scheduler = try ui.WorkerIo.init(a, std.testing.io, .{});
    defer scheduler.deinit();
    var queue = dispatch.Queue.initWithWorkerIo(&scheduler);
    var window = try ui.Window.init(a, .{ .cols = 100, .rows = 20 });
    defer window.deinit();
    const doc = window.document();
    doc.setRoot(try doc.createElement(.div));
    const widget = try QuickPickWidget.init(a);
    defer widget.deinit();
    widget.description_hover.bind(&queue, null);
    var picker = try QuickPick.init(a, std.testing.io);
    defer picker.deinit();
    picker.can_select_many = true;
    try picker.setItems(&.{
        .{ .item = .{ .id = "top", .label = "top" } },
        .{ .separator = .{ .label = "remote branches" } },
        .{ .item = .{ .id = "main", .label = "main", .description = "abc1234" } },
        .{ .item = .{ .id = "next", .label = "next" } },
    });
    const layout = try renderTestWidget(widget, &window, &picker, 0);
    const description = findPart(doc.root.?, "description").?;
    var event = ui.MouseEvent{ .kind = .move, .x = ui.cell.snap(description.boundingRect().floatX()) + 2, .y = layout.inputContent().y + 2 };
    try std.testing.expect(widget.handleMouse(&picker, &event));
    const deadline = widget.description_hover.delayed.deadline.at orelse return error.MissingHover;
    _ = queue.dispatch(deadline - 1);
    try std.testing.expect(!widget.description_hover.delayed.visible);
    _ = queue.dispatch(deadline);
    _ = try renderTestWidget(widget, &window, &picker, deadline);
    const tooltip = try window.grid().rowText(a, event.y + 1);
    defer a.free(tooltip);
    try std.testing.expect(std.mem.indexOf(u8, tooltip, "abc1234") != null);
    event.y += 1;
    try std.testing.expect(widget.handleMouse(&picker, &event));
    try std.testing.expect(!widget.description_hover.delayed.visible);
    event.y -= 1;
    try std.testing.expect(widget.handleMouse(&picker, &event));
    widget.leaveList();
    try std.testing.expect(widget.description_hover.delayed.deadline.at == null);
}

test "QuickPickWidget: registers quick input list focus with IListService" {
    var lists = list_service.ListService.init(std.testing.allocator);
    defer lists.deinit();
    const widget = try QuickPickWidget.init(std.testing.allocator);
    defer widget.deinit();
    try widget.attachList(&lists);
    widget.setListFocused(true);
    try std.testing.expect(lists.lastFocusedList() != null);
    try std.testing.expect(lists.lastFocusedList().?.focus == &widget.list_focus.?);
    try std.testing.expect(lists.lastFocusedList().?.focus.focused);
    widget.setListFocused(false);
    try std.testing.expect(!lists.lastFocusedList().?.focus.focused);
}
