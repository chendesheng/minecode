//! A single-select drop-down list built from DOM `select` and `option`
//! elements.
//!
//! The model follows the HTML `HTMLSelectElement`/`HTMLOptionElement` split:
//! the `<select>` owns a list of `<option>` children, selectedness lives on the
//! options (`selectedIndex` is derived from them), `option.value` falls back to
//! the option text, and adding or removing an option applies the DOM's select
//! reset algorithm. `setOptions`/`select`/`setSelectedIndex` are programmatic
//! and fire no events; a user choice dispatches bubbling `input` and `change`
//! events on the select element, so a listener observes the change exactly as
//! it would in a browser.
//!
//! The closed control is a real DOM `select`: a focusable flex box with the
//! selected label, a drop-down marker and the `option` elements (which the UA
//! keeps out of page flow). It is one row of content inside a one-cell border;
//! set `borderless` for the one-row toolbar form, where `focus_background`
//! replaces the border colour as the focus cue. The open list is terminal chrome, like the native
//! popup a browser does not expose in the page DOM: it is an absolutely
//! positioned node appended to the document root, so it paints above the rest
//! of the document without CSS stacking support. It anchors from the select's
//! laid-out rect, so the control must have been laid out once before it opens;
//! the popup is created on open and detached on close. A host that rebuilds
//! its document every frame therefore closes the list on the rebuild: `build`
//! starts from the closed control, matching `InputBox`, whose focus state the
//! host restores explicitly.
//! Optional menu annotations follow VS Code's custom select box. The caller
//! supplies cell-wrapped plain text for the details pane in place of HTML.
//!
//! Keyboard behavior follows the native select: Up/Down change the selection
//! while the control is closed and fire `input`/`change`; Enter or Space opens
//! the list, Up/Down/Home/End move the highlight, Enter/Space commits it, and
//! Escape closes without committing. Tab commits the highlight and lets focus
//! move on. Typing a printable character jumps to the next option whose label
//! starts with it. The terminal has no timers, so there is no timed typeahead
//! buffer; every character searches from the current option and wraps.
//!
//! Not ported: `<optgroup>`, multiple selection and the `size > 1` list box
//! (this control always shows one row), option `label` markup, and the native
//! popup's platform-specific animation. `multiple`/`size` remain represented on
//! the DOM elements; the widget always builds a single-select drop-down.

const std = @import("std");
const cell = @import("../render/cell.zig");
const dom = @import("../dom/dom.zig");
const event_mod = @import("../dom/event.zig");
const style_mod = @import("../style/style.zig");

const Allocator = std.mem.Allocator;
const Color = style_mod.Color;
const Document = dom.Document;
const KeyEvent = event_mod.KeyEvent;
const MouseEvent = event_mod.MouseEvent;
const Node = dom.Node;
const Style = style_mod.Style;

/// One `option` in the model. `value == null` falls back to the label, like an
/// option without a `value` attribute.
pub const Option = struct {
    label: []const u8,
    value: ?[]const u8 = null,
    disabled: bool = false,
    description: []const u8 = "",
    decorator_right: []const u8 = "",
};

const marker_glyph = "\u{25be}";
const border_cells = 1;
const gui_row_height: f32 = 28.0;
const gui_popup_pad: f32 = 4.0;
const gui_popup_border: f32 = 1.0;
const gui_popup_gap: f32 = 4.0;
const gui_detail_line_height: f32 = 18.0;
const gui_accent_blue = Color{ .r = 47, .g = 129, .b = 247 };
const gui_popup_bg = Color{ .r = 30, .g = 30, .b = 36 };
const gui_popup_border_col = Color{ .r = 62, .g = 62, .b = 74 };
const gui_control_bg = Color{ .r = 38, .g = 38, .b = 46 };
const gui_control_border = Color{ .r = 66, .g = 66, .b = 78 };

const gui_chevron_svg =
    "data:image/svg+xml,<svg xmlns='http://www.w3.org/2000/svg' width='24' height='24' viewBox='0 0 24 24' fill='none' stroke='%239a9aa8' stroke-width='2.2' stroke-linecap='round' stroke-linejoin='round'>" ++
    "<polyline points='6 9 12 15 18 9'/></svg>";

pub const Select = struct {
    allocator: Allocator,
    /// Owned copies of the options. `build` mirrors them into DOM elements.
    items: std.ArrayList(Option) = .empty,
    /// The selected option index, or null for no selection (`selectedIndex`
    /// -1). Kept in the model so it survives a document rebuild.
    selected: ?usize = null,
    enabled: bool = true,
    /// Focus state for the built control. The focus/blur listeners update it;
    /// a host that rebuilds every frame also sets it before `build`, matching
    /// `InputBox.focused`.
    focused: bool = false,
    /// Whether the popup list is open.
    open: bool = false,
    /// Highlighted option while the popup is open.
    active: ?usize = null,
    /// First option shown by a windowed popup.
    first_visible: usize = 0,
    /// Number of option rows the popup can show at once.
    visible_rows: usize = 0,
    detail_rows: usize = 0,
    details_above: bool = false,
    popup_width: usize = 0,
    gui_popup_rows_top: f32 = 0,
    width: usize = 0,

    /// Draw no border and occupy one terminal row. The focus cue is
    /// `focus_background`; the border fields are then unused. This is a
    /// structural style applied by `build` (a live control is not re-measured
    /// when the flag changes), unlike the paint-only focus fields.
    borderless: bool = false,

    color: ?Color = null,
    background: ?Color = null,
    border_color: ?Color = null,
    /// Border color while the control owns keyboard focus. Null keeps
    /// `border_color`. Ignored by a borderless control.
    focus_border_color: ?Color = null,
    /// Background while the control owns keyboard focus. A borderless control
    /// uses it as its focus cue; a bordered one can use it too.
    focus_background: ?Color = null,
    disabled_color: ?Color = null,
    marker_color: ?Color = null,

    popup_background: ?Color = null,
    popup_color: ?Color = null,
    popup_border_color: ?Color = null,
    /// Background of the option that is currently selected.
    popup_selected_background: ?Color = null,
    popup_selected_color: ?Color = null,
    /// Background of the option highlighted by keyboard or pointer while open.
    popup_active_background: ?Color = null,
    popup_active_color: ?Color = null,
    /// Background applied while the pointer is over an option row.
    popup_hover_background: ?Color = null,
    popup_disabled_color: ?Color = null,

    document_generation: Document.Generation = .{},

    /// The control and label built by the last `build`.
    element: ?*Node = null,
    label_node: ?*Node = null,
    option_nodes: std.ArrayList(*Node) = .empty,

    /// The open list, appended to the document root while it is shown.
    popup: ?*Node = null,
    popup_root: ?*Node = null,
    popup_rows: std.ArrayList(*Node) = .empty,

    pub fn init(allocator: Allocator) Select {
        return .{ .allocator = allocator };
    }

    /// Frees the widget's own model. Listeners and DOM nodes belong to the
    /// document, so the widget must stay alive while its control is attached.
    pub fn deinit(self: *Select) void {
        self.closePopup();
        self.releaseControl();
        self.freeItems();
        self.items.deinit(self.allocator);
        self.option_nodes.deinit(self.allocator);
        self.popup_rows.deinit(self.allocator);
    }

    fn releaseControl(self: *Select) void {
        if (self.currentElement()) |element| {
            for (self.option_nodes.items) |option| option.release();
            if (self.label_node) |label| label.release();
            element.release();
        }
        self.element = null;
        self.label_node = null;
        self.option_nodes.clearRetainingCapacity();
    }

    fn releasePopupRows(self: *Select) void {
        if (self.popup_rows.items.len > 0 and self.document_generation.isCurrent()) {
            for (self.popup_rows.items) |row| row.release();
        }
        self.popup_rows.clearRetainingCapacity();
    }

    pub fn currentElement(self: *const Select) ?*Node {
        const node = self.element orelse return null;
        return if (self.document_generation.isCurrent()) node else null;
    }

    fn currentPopup(self: *const Select) ?*Node {
        const node = self.popup orelse return null;
        return if (self.document_generation.isCurrent()) node else null;
    }

    pub fn optionCount(self: *const Select) usize {
        return self.items.items.len;
    }

    pub fn selectedIndex(self: *const Select) ?usize {
        return self.selected;
    }

    /// The selected option's value, or "" when nothing is selected. An option
    /// without an explicit value uses its label.
    pub fn value(self: *const Select) []const u8 {
        const index = self.selected orelse return "";
        if (index >= self.items.items.len) return "";
        const option = self.items.items[index];
        return option.value orelse option.label;
    }

    pub fn isOpen(self: *const Select) bool {
        if (!self.open) return false;
        const popup = self.currentPopup() orelse return false;
        const root = popup.ownerDocument().root orelse return false;
        return popup.parent == root;
    }

    /// Replaces the option list and selects the first enabled option, as a
    /// freshly populated `<select>` does. Programmatic; no events fire. The
    /// live control, when there is one, is updated in place.
    pub fn setOptions(self: *Select, options: []const Option) !void {
        self.freeItems();
        errdefer {
            self.selected = null;
            self.freeItems();
        }
        for (options) |option| {
            const label = try self.allocator.dupe(u8, option.label);
            errdefer self.allocator.free(label);
            const option_value = if (option.value) |text| try self.allocator.dupe(u8, text) else null;
            errdefer if (option_value) |text| self.allocator.free(text);
            const description = try self.allocator.dupe(u8, option.description);
            errdefer self.allocator.free(description);
            const decorator = try self.allocator.dupe(u8, option.decorator_right);
            errdefer self.allocator.free(decorator);
            try self.items.append(self.allocator, .{
                .label = label,
                .value = option_value,
                .disabled = option.disabled,
                .description = description,
                .decorator_right = decorator,
            });
        }
        self.closePopup();
        self.selected = self.firstEnabled(true);
        self.active = null;
        if (self.currentElement()) |element| try self.rebuildLiveOptions(element);
    }

    /// Selects `index` programmatically. Out-of-range indices are rejected;
    /// null clears the selection (`selectedIndex = -1`). Disabled options can
    /// be selected programmatically, as in the DOM. No events fire.
    pub fn select(self: *Select, index: ?usize) bool {
        if (index) |chosen| {
            if (chosen >= self.items.items.len) return false;
        }
        if (self.selected == index) return false;
        self.selected = index;
        self.syncSelection();
        return true;
    }

    /// DOM-named alias for the programmatic `selectedIndex` setter.
    pub fn setSelectedIndex(self: *Select, index: ?usize) bool {
        return self.select(index);
    }

    /// Enables or disables the control. A disabled select is not focusable and
    /// closes its list.
    pub fn setEnabled(self: *Select, enabled: bool) void {
        if (self.enabled == enabled) return;
        self.enabled = enabled;
        if (!enabled) {
            self.focused = false;
            self.closePopup();
            if (self.currentElement()) |element| {
                element.setFocusable(false);
                element.setDisabled(true) catch {};
                element.blur();
            }
        } else if (self.currentElement()) |element| {
            element.setFocusable(true);
            element.setDisabled(false) catch {};
        }
        self.updateRootStyle();
    }

    /// Builds the closed control for `doc` at `width` cells. The caller adds
    /// the returned select element to the document tree and may focus it.
    pub fn build(self: *Select, doc: *Document, width: usize) !*Node {
        self.closePopup();
        self.width = @max(width, 1);
        const is_gui = doc.viewport.mode == .gui;

        const root = try doc.createElement(.select);
        root.setFocusable(self.enabled);
        if (!self.enabled) try root.setAttribute("disabled", "");
        try root.setStyle(self.rootStyleFor(doc));
        self.releaseControl();
        self.document_generation = doc.currentGeneration();
        self.element = root.retain();

        const label = try doc.createText(self.labelText());
        self.label_node = label.retain();
        _ = try root.appendChild(label);

        if (is_gui and @import("../image/decode.zig").magickwand_available and doc.supportsImages()) {
            const chevron = try doc.createElement(.img);
            try chevron.setStyle(.{
                .display = .block,
                .width = .{ .px = 12 },
                .height = .{ .px = 12 },
                .flex_shrink = 0,
                .margin = .{ .left = .{ .px = 8 } },
            });
            try chevron.setDataUrlSrc(gui_chevron_svg);
            _ = try root.appendChild(chevron);
        } else {
            const marker = try doc.createElement(.span);
            try marker.setStyle(.{
                .flex_shrink = 0,
                .margin = if (is_gui) .{ .left = .{ .px = 8 } } else .{ .left = .{ .cells = 1 } },
                .color = self.marker_color,
            });
            _ = try marker.appendText(marker_glyph);
            _ = try root.appendChild(marker);
        }

        for (self.items.items) |option| {
            const node = try createOptionNode(doc, option);
            _ = try root.appendChild(node);
            try self.option_nodes.append(self.allocator, node);
            _ = node.retain();
        }
        root.setSelectedIndex(self.selected);

        try root.addEventListener(.{
            .context = self,
            .key_down = onKey,
            .mouse_down = onMouseDown,
            .focus = onFocus,
            .blur = onBlur,
        });
        return root;
    }

    /// Handles a key for the focused control. Returns whether the select
    /// consumed it; the caller then leaves the key out of host navigation.
    pub fn handleKey(self: *Select, event: *KeyEvent) bool {
        if (!self.enabled or !self.focused) return false;
        if (event.mods.ctrl) return false;

        var handled = false;
        switch (event.key) {
            .up, .down => {
                const forward = event.key == .down;
                if (event.mods.alt) {
                    handled = self.openPopup();
                } else if (self.isOpen()) {
                    self.moveActive(forward, 1);
                    handled = true;
                } else {
                    // The select owns the arrows even at an edge where no
                    // enabled option remains; the host must not move focus or
                    // scroll behind the control.
                    _ = self.moveSelection(forward, 1);
                    handled = true;
                }
            },
            .home, .end => {
                const forward = event.key == .end;
                if (self.isOpen()) {
                    self.moveActive(forward, self.items.items.len);
                    handled = true;
                } else {
                    _ = self.selectEdge(forward);
                    handled = true;
                }
            },
            .page_down, .page_up => {
                if (!self.isOpen()) return false;
                const forward = event.key == .page_down;
                self.moveActive(forward, @max(self.visible_rows, 1));
                handled = true;
            },
            .enter => handled = self.activate(),
            .char => |ch| {
                if (ch == ' ') {
                    handled = self.activate();
                } else if (ch >= 0x20 and ch != 0x7f) {
                    handled = self.typeahead(ch);
                }
            },
            .text => |text| {
                if (std.mem.eql(u8, text, " ")) {
                    handled = self.activate();
                } else {
                    handled = self.typeaheadText(text);
                }
            },
            .escape => {
                if (self.isOpen()) {
                    self.closePopup();
                    handled = true;
                }
            },
            .tab, .backtab => {
                // A browser commits the highlighted option and then moves
                // focus, so the closing is ours and the Tab default stays the
                // document's.
                if (self.isOpen()) {
                    const index = self.active;
                    self.closePopup();
                    if (index) |chosen| _ = self.commitUser(chosen);
                }
                return false;
            },
            else => {},
        }

        if (handled) {
            event.stopPropagation();
            event.preventDefault();
        }
        return handled;
    }

    fn freeItems(self: *Select) void {
        for (self.items.items) |option| {
            self.allocator.free(option.label);
            if (option.value) |text| self.allocator.free(text);
            self.allocator.free(option.description);
            self.allocator.free(option.decorator_right);
        }
        self.items.clearRetainingCapacity();
    }

    fn labelText(self: *const Select) []const u8 {
        const index = self.selected orelse return "";
        if (index >= self.items.items.len) return "";
        return self.items.items[index].label;
    }

    fn rootStyleFor(self: *const Select, doc: *const Document) Style {
        if (doc.viewport.mode == .gui) {
            const cell_w: f32 = @max(1.0, @as(f32, @floatCast(doc.viewport.cell_width.toFloat())));
            const outer_w: f32 = @max(110.0, @as(f32, @floatFromInt(self.width)) * cell_w);
            const pad_x: f32 = if (self.borderless) 7.0 else 10.0;
            const border_x: f32 = if (self.borderless) 0.0 else 1.0;
            const width_px: f32 = @max(64.0, outer_w - (pad_x + border_x) * 2.0);
            const height_px: f32 = if (self.borderless) 22.0 else 28.0;
            const base_bg = if (self.borderless) Color{ .r = 30, .g = 30, .b = 38 } else gui_control_bg;
            const focus_bg = if (self.borderless)
                self.focus_background orelse Color{ .r = 44, .g = 52, .b = 68 }
            else
                self.focus_background orelse gui_control_bg;
            var style = Style{
                .display = .flex,
                .flex_shrink = 0,
                .width = .{ .px = width_px },
                .height = .{ .px = height_px },
                .align_items = .center,
                .justify_content = .space_between,
                .padding = .{ .top = 0, .right = pad_x, .bottom = 0, .left = pad_x, .unit = .px },
                .background = if (self.focused) focus_bg else base_bg,
                .color = if (self.enabled) self.color orelse Color{ .r = 232, .g = 232, .b = 240 } else self.disabled_color orelse Color{ .r = 120, .g = 120, .b = 132 },
                .border_radius = style_mod.CornerRadiiDecl.all(if (self.borderless) 4 else 6),
                .font_family = .system_ui,
                .font_size = if (self.borderless) 12.0 else 13.0,
                .line_height = .normal,
                .white_space = .pre,
                .overflow = .hidden,
                .pointer = .pointer,
                .dim = if (self.enabled) null else true,
            };
            if (!self.borderless) {
                style.border = style_mod.EdgeDecl.allPx(1);
                style.border_style = .rounded;
                style.border_color = if (self.focused) gui_accent_blue else gui_control_border;
            }
            return style;
        }
        return self.rootStyle();
    }

    fn rootStyle(self: *const Select) Style {
        var style = Style{
            .display = .flex,
            .flex_shrink = 0,
            .width = .{ .cells = @floatFromInt(self.width) },
            .height = .{ .cells = 1 },
            .align_items = .center,
            .justify_content = .space_between,
            .padding = .{ .left = 1, .right = 1 },
            .background = if (self.focused)
                self.focus_background orelse self.background
            else
                self.background,
            .color = if (self.enabled) self.color else self.disabled_color orelse self.color,
            .white_space = .pre,
            .overflow = .hidden,
            .pointer = .pointer,
            .dim = if (self.enabled) null else true,
        };
        if (!self.borderless) {
            style.border = style_mod.EdgeDecl.all(border_cells);
            style.border_color = if (self.focused)
                self.focus_border_color orelse self.border_color
            else
                self.border_color;
        }
        return style;
    }

    /// Updates only the parts of the built control that change with focus and
    /// enabled state. Copies the current declaration first so host-added layout
    /// properties are preserved.
    fn updateRootStyle(self: *Select) void {
        const element = self.currentElement() orelse return;
        const doc = element.ownerDocument();
        const is_gui = doc.viewport.mode == .gui;
        var style = element.style();
        if (!self.borderless) {
            style.border_color = if (is_gui)
                (if (self.focused) gui_accent_blue else gui_control_border)
            else if (self.focused)
                self.focus_border_color orelse self.border_color
            else
                self.border_color;
        }
        // A borderless control has no border to colour, so focus paints the
        // background instead. Restore the base background on blur; a control
        // without one falls back to the inherited surface.
        if (self.focused) {
            if (self.focus_background) |color|
                style.background = color
            else if (is_gui and self.borderless)
                style.background = Color{ .r = 44, .g = 52, .b = 68 };
        } else if (is_gui) {
            style.background = if (self.borderless) Color{ .r = 30, .g = 30, .b = 38 } else gui_control_bg;
        } else if (self.background) |color| {
            style.background = color;
        } else if (self.focus_background != null) {
            style.background = null;
        }
        if (self.enabled) {
            style.dim = null;
            if (self.color) |color| style.color = color;
        } else {
            style.dim = true;
            if (self.disabled_color) |color| style.color = color;
        }
        element.setStyle(style) catch {};
    }

    fn updateLabel(self: *Select) void {
        if (!self.document_generation.isCurrent()) return;
        const label = self.label_node orelse return;
        const index = self.selected orelse {
            label.setTextBorrowed("");
            return;
        };
        if (index < self.option_nodes.items.len) {
            label.setTextContent(self.option_nodes.items[index].optionText()) catch return;
        }
    }

    fn syncSelection(self: *Select) void {
        if (self.currentElement()) |element| element.setSelectedIndex(self.selected);
        self.updateLabel();
    }

    fn createOptionNode(doc: *Document, option: Option) !*Node {
        const node = try doc.createElement(.option);
        if (option.value) |text| try node.setAttribute("value", text);
        if (option.disabled) try node.setAttribute("disabled", "");
        _ = try node.appendText(option.label);
        return node;
    }

    /// Mirror a changed option list into the already-built select without
    /// rebuilding the whole control.
    fn rebuildLiveOptions(self: *Select, element: *Node) !void {
        const doc = element.ownerDocument();
        for (self.option_nodes.items) |node| {
            node.remove();
            node.release();
        }
        self.option_nodes.clearRetainingCapacity();
        for (self.items.items) |option| {
            const node = try createOptionNode(doc, option);
            _ = try element.appendChild(node);
            try self.option_nodes.append(self.allocator, node);
            _ = node.retain();
        }
        element.setSelectedIndex(self.selected);
        self.updateLabel();
    }

    fn firstEnabled(self: *const Select, forward: bool) ?usize {
        if (self.items.items.len == 0) return null;
        const start: usize = if (forward) 0 else self.items.items.len - 1;
        return self.enabledFrom(start, forward);
    }

    /// The nearest enabled option at or after `start` in `forward` direction.
    /// Does not wrap; returns null at the edge.
    fn enabledFrom(self: *const Select, start: usize, forward: bool) ?usize {
        if (start >= self.items.items.len) return null;
        var index = start;
        while (true) {
            if (!self.items.items[index].disabled) return index;
            if (forward) {
                if (index + 1 >= self.items.items.len) return null;
                index += 1;
            } else {
                if (index == 0) return null;
                index -= 1;
            }
        }
    }

    fn stepEnabled(self: *const Select, from: usize, forward: bool) ?usize {
        if (forward) {
            if (from + 1 >= self.items.items.len) return null;
            return self.enabledFrom(from + 1, true);
        }
        if (from == 0) return null;
        return self.enabledFrom(from - 1, false);
    }

    fn selectEdge(self: *Select, forward: bool) bool {
        if (self.items.items.len == 0) return false;
        const index = self.enabledFrom(
            if (forward) self.items.items.len - 1 else 0,
            !forward,
        ) orelse return false;
        return self.commitUser(index);
    }

    fn moveSelection(self: *Select, forward: bool, count: usize) bool {
        if (self.items.items.len == 0) return false;
        const current = self.selected orelse return self.commitUser(self.enabledFrom(
            if (forward) 0 else self.items.items.len - 1,
            forward,
        ) orelse return false);
        var index = current;
        var moved = false;
        var step: usize = 0;
        while (step < count) : (step += 1) {
            index = self.stepEnabled(index, forward) orelse break;
            moved = true;
        }
        if (!moved) return false;
        return self.commitUser(index);
    }

    /// Moves the open list's highlight without committing the value.
    fn moveActive(self: *Select, forward: bool, count: usize) void {
        if (self.items.items.len == 0) return;
        var index = self.active orelse self.selected orelse self.firstEnabled(forward) orelse return;
        var moved = false;
        var step: usize = 0;
        while (step < count) : (step += 1) {
            index = self.stepEnabled(index, forward) orelse break;
            moved = true;
        }
        if (!moved) return;
        self.active = index;
        self.revealActive();
        self.styleRows();
    }

    fn typeahead(self: *Select, cp: u21) bool {
        if (self.items.items.len == 0) return false;
        const len = self.items.items.len;
        const current = self.active orelse self.selected orelse len - 1;
        var offset: usize = 1;
        while (offset <= len) : (offset += 1) {
            const index = (current + offset) % len;
            if (self.items.items[index].disabled) continue;
            const label = self.items.items[index].label;
            if (!startsWithCodepoint(label, cp)) continue;
            if (self.isOpen()) {
                self.active = index;
                self.revealActive();
                self.styleRows();
            } else {
                _ = self.commitUser(index);
            }
            return true;
        }
        return false;
    }

    fn typeaheadText(self: *Select, text: []const u8) bool {
        var handled = false;
        var offset: usize = 0;
        while (offset < text.len) {
            const decoded = dom.decodeAt(text, offset);
            if (decoded.len == 0) break;
            offset += decoded.len;
            if (decoded.cp < 0x20 or decoded.cp == 0x7f) continue;
            if (self.typeahead(decoded.cp)) handled = true;
        }
        return handled;
    }

    /// Enter/Space: opens the list when closed, commits the highlighted option
    /// when open.
    fn activate(self: *Select) bool {
        if (!self.isOpen()) return self.openPopup();
        const index = self.active orelse self.selected orelse return false;
        self.closePopup();
        _ = self.commitUser(index);
        return true;
    }

    /// A user selection: updates the model and DOM, then fires `input` and
    /// `change` on the select element. Returns whether the value changed.
    fn commitUser(self: *Select, index: usize) bool {
        if (index >= self.items.items.len) return false;
        if (self.selected) |current| {
            if (current == index) return false;
        }
        self.selected = index;
        self.syncSelection();
        if (self.currentElement()) |element| event_mod.dispatchInputChange(element);
        return true;
    }

    /// Opens the options of a laid-out control, including from host focus navigation.
    pub fn openPopup(self: *Select) bool {
        if (!self.enabled) return false;
        if (self.isOpen()) return true;
        if (self.open) self.closePopup();
        const element = self.currentElement() orelse return false;
        const doc = element.ownerDocument();
        const root = doc.root orelse return false;
        if (!isInclusiveAncestor(root, element)) return false;
        if (self.items.items.len == 0) return false;
        const rect = element.boundingRect();
        if (doc.viewport.mode == .gui) return self.openPopupGui(doc, root, rect);
        const cols = doc.cols;
        const rows = doc.rows;
        if (rows <= 2 * border_cells or cols == 0) return false;
        if (rect.w.snap() == 0) return false;

        const width = @min(@max(rect.w.snap(), 1), cols);
        if (width <= 2 * border_cells) return false;
        self.popup_width = width - 2 * border_cells;
        const left = @min(rect.x.snap(), cols -| width);
        const control_top = rect.y.snap();
        const control_height = @max(rect.h.snap(), 1);
        // A native select opens below and flips above when there is no room,
        // shrinking the list to the room on that side rather than covering the
        // control.
        var max_details: usize = 0;
        for (self.items.items) |item| {
            if (item.description.len != 0) max_details = @max(max_details, 1 + std.mem.count(u8, item.description, "\n"));
        }
        const needed = self.items.items.len + max_details + 2 * border_cells;
        const space_below = rows -| (control_top + control_height);
        const space_above = control_top;
        var place_above = false;
        var available = space_below;
        if (space_below < needed) {
            if (space_above >= needed) {
                place_above = true;
                available = space_above;
            } else if (space_above > space_below) {
                place_above = true;
                available = space_above;
            }
        }
        const room = available -| (2 * border_cells);
        // Reserve a stable details area as the highlight moves. In a short
        // window keep at least one selectable row.
        self.detail_rows = @min(max_details, room -| 1);
        self.details_above = place_above;
        const visible = @min(self.items.items.len, room - self.detail_rows);
        if (visible == 0) return false;
        // `width`/`height` are the content box, so the border is added on top.
        const popup_height = visible + self.detail_rows + 2 * border_cells;
        const top = if (place_above) control_top -| popup_height else control_top + control_height;

        self.visible_rows = visible;
        self.active = self.selected orelse self.firstEnabled(true) orelse 0;
        self.first_visible = 0;
        if (self.active) |active| {
            if (active >= visible) self.first_visible = active + 1 - visible;
        }
        const max_first = self.items.items.len -| visible;
        self.first_visible = @min(self.first_visible, max_first);

        const popup = doc.createElement(.div) catch return false;
        defer if (self.popup != popup) {
            self.releasePopupRows();
            popup.remove();
        };
        popup.setStyle(.{
            .position = .absolute,
            // The native select popup appears above document content.
            .z_index = std.math.maxInt(i32),
            .left = .{ .cells = @floatFromInt(left) },
            .top = .{ .cells = @floatFromInt(top) },
            .width = .{ .cells = @floatFromInt(self.popup_width) },
            .height = .{ .cells = @floatFromInt(visible + self.detail_rows) },
            .border = style_mod.EdgeDecl.all(border_cells),
            .border_color = self.popup_border_color,
            .background = self.popup_background,
            .color = self.popup_color,
            .white_space = .pre,
            .overflow = .hidden,
            .pointer = .pointer,
        }) catch return false;
        popup.addEventListener(self.popupListener()) catch return false;
        self.populateRows(doc, popup) catch return false;
        _ = root.appendChild(popup) catch return false;
        root.addEventListener(.{
            .context = self,
            .capture = true,
            .mouse_down = dismissOutside,
            .wheel = dismissOutside,
        }) catch return false;
        self.popup = popup.retain();
        self.popup_root = root.retain();
        self.open = true;
        return true;
    }

    fn openPopupGui(self: *Select, doc: *Document, root: *Node, rect: style_mod.Rect) bool {
        const vp_w: f32 = @floatCast(doc.viewport.width.toFloat());
        const vp_h: f32 = @floatCast(doc.viewport.height.toFloat());
        if (vp_w <= 20.0 or vp_h <= 20.0 or rect.floatW() <= 0.0) return false;

        const chrome: f32 = (gui_popup_pad + gui_popup_border) * 2.0;
        const inner_w: f32 = @min(@max(@as(f32, @floatCast(rect.floatW())), 140.0), vp_w - chrome - 8.0);
        const outer_w: f32 = inner_w + chrome;
        const left: f32 = std.math.clamp(@as(f32, @floatCast(rect.floatX())), 4.0, @max(4.0, vp_w - outer_w - 4.0));
        const ctrl_top: f32 = @floatCast(rect.floatY());
        const ctrl_bot: f32 = @floatCast(rect.floatBottom());

        var max_details: usize = 0;
        for (self.items.items) |item| {
            if (item.description.len != 0) max_details = @max(max_details, 1 + std.mem.count(u8, item.description, "\n"));
        }
        const details_h: f32 = @as(f32, @floatFromInt(max_details)) * gui_detail_line_height;
        const needed_h: f32 = @as(f32, @floatFromInt(self.items.items.len)) * gui_row_height + details_h + chrome;
        const space_below: f32 = @max(0.0, vp_h - ctrl_bot - gui_popup_gap - 4.0);
        const space_above: f32 = @max(0.0, ctrl_top - gui_popup_gap - 4.0);
        var place_above = false;
        var avail_h = space_below;
        if (space_below < needed_h and space_above > space_below) {
            place_above = true;
            avail_h = space_above;
        }
        const room_h = @max(0.0, avail_h - chrome);
        const max_rows: usize = @intFromFloat(@floor(@max(0.0, room_h - details_h) / gui_row_height));
        const visible: usize = @min(self.items.items.len, if (max_rows > 0) max_rows else @as(usize, @intFromFloat(@floor(room_h / gui_row_height))));
        if (visible == 0) return false;
        self.detail_rows = if (max_rows > 0) max_details else 0;
        self.details_above = place_above;

        const content_h: f32 = @as(f32, @floatFromInt(visible)) * gui_row_height + @as(f32, @floatFromInt(self.detail_rows)) * gui_detail_line_height;
        const outer_h: f32 = content_h + chrome;
        const top: f32 = if (place_above)
            @max(4.0, ctrl_top - gui_popup_gap - outer_h)
        else
            @min(ctrl_bot + gui_popup_gap, @max(4.0, vp_h - outer_h - 4.0));

        self.popup_width = @intFromFloat(@round(inner_w));
        self.visible_rows = visible;
        self.gui_popup_rows_top = top + gui_popup_border + gui_popup_pad +
            (if (place_above) @as(f32, @floatFromInt(self.detail_rows)) * gui_detail_line_height else 0.0);
        self.active = self.selected orelse self.firstEnabled(true) orelse 0;
        self.first_visible = 0;
        if (self.active) |active| {
            if (active >= visible) self.first_visible = active + 1 - visible;
        }
        const max_first = self.items.items.len -| visible;
        self.first_visible = @min(self.first_visible, max_first);

        const popup = doc.createElement(.div) catch return false;
        defer if (self.popup != popup) {
            self.releasePopupRows();
            popup.remove();
        };
        popup.setStyle(.{
            .position = .absolute,
            .z_index = std.math.maxInt(i32),
            .left = .{ .px = left },
            .top = .{ .px = top },
            .width = .{ .px = inner_w },
            .height = .{ .px = content_h },
            .display = .flex,
            .flex_direction = .column,
            .padding = style_mod.EdgeDecl.allPx(gui_popup_pad),
            .border = style_mod.EdgeDecl.allPx(gui_popup_border),
            .border_style = .rounded,
            .border_color = gui_popup_border_col,
            .border_radius = style_mod.CornerRadiiDecl.all(8),
            .box_shadow = .{
                .offset_y = 8.0,
                .blur_radius = 24.0,
                .color = .{ .r = 0, .g = 0, .b = 0, .a = 140 },
            },
            .background = gui_popup_bg,
            .color = self.popup_color orelse Color{ .r = 232, .g = 232, .b = 240 },
            .font_family = .system_ui,
            .font_size = 13.0,
            .line_height = .normal,
            .white_space = .pre,
            .overflow = .hidden,
            .pointer = .pointer,
        }) catch return false;
        popup.addEventListener(self.popupListener()) catch return false;
        self.populateRows(doc, popup) catch return false;
        _ = root.appendChild(popup) catch return false;
        root.addEventListener(.{
            .context = self,
            .capture = true,
            .mouse_down = dismissOutside,
            .wheel = dismissOutside,
        }) catch return false;
        self.popup = popup.retain();
        self.popup_root = root.retain();
        self.open = true;
        return true;
    }

    pub fn containsTarget(self: *const Select, target: *Node) bool {
        if (self.currentElement()) |element| if (isInclusiveAncestor(element, target)) return true;
        if (self.currentPopup()) |popup| return isInclusiveAncestor(popup, target);
        return false;
    }

    fn popupListener(self: *Select) dom.Listener {
        return .{
            .context = self,
            .mouse_down = onPopupMouseDown,
            .mouse_move = onPopupMouseMove,
            .wheel = onPopupWheel,
        };
    }

    pub fn closePopup(self: *Select) void {
        self.active = null;
        self.first_visible = 0;
        self.visible_rows = 0;
        self.detail_rows = 0;
        self.open = false;

        if (self.currentPopup()) |popup| {
            if (self.popup_root) |root| {
                _ = root.removeEventListener(.{
                    .context = self,
                    .capture = true,
                    .mouse_down = dismissOutside,
                    .wheel = dismissOutside,
                });
                root.release();
            }
            _ = popup.removeEventListener(self.popupListener());
            popup.remove();
            popup.release();
        }
        self.popup = null;
        self.popup_root = null;
        self.releasePopupRows();
    }

    fn populateRows(self: *Select, doc: *Document, popup: *Node) !void {
        self.releasePopupRows();
        const is_gui = doc.viewport.mode == .gui;
        if (self.details_above) try self.appendDetails(popup);
        const end = @min(self.first_visible + self.visible_rows, self.items.items.len);
        var index = self.first_visible;
        while (index < end) : (index += 1) {
            const row = try doc.createElement(.div);
            try row.setStyle(self.rowStyleFor(doc, index));
            if (!self.items.items[index].disabled) {
                if (is_gui) {
                    try row.setHoverStyle(.{ .background = Color{ .r = 46, .g = 46, .b = 56 } });
                } else if (self.popup_hover_background) |background| {
                    try row.setHoverStyle(.{ .background = background });
                }
            }
            const item = self.items.items[index];
            if (is_gui) {
                const check = try doc.createElement(.span);
                try check.setStyle(.{
                    .width = .{ .px = 18.0 },
                    .flex_shrink = 0,
                });
                if (self.selected != null and self.selected.? == index) {
                    _ = try check.appendText("✓");
                }
                _ = try row.appendChild(check);
                const lbl = try doc.createElement(.span);
                try lbl.setStyle(.{ .flex_grow = 1, .overflow = .hidden, .text_overflow = .ellipsis });
                _ = try lbl.appendText(item.label);
                _ = try row.appendChild(lbl);
                if (item.decorator_right.len != 0) {
                    const dec = try doc.createElement(.span);
                    try dec.setStyle(.{ .flex_shrink = 0, .dim = true, .margin = .{ .left = .{ .px = 8 } } });
                    _ = try dec.appendText(item.decorator_right);
                    _ = try row.appendChild(dec);
                }
            } else {
                _ = try row.appendText(item.label);
                if (item.decorator_right.len != 0) {
                    const width = self.popup_width -| 2;
                    const used = doc.measureText(item.label) + doc.measureText(item.decorator_right);
                    if (width > used) {
                        const padding = try self.allocator.alloc(u8, width - used);
                        defer self.allocator.free(padding);
                        @memset(padding, ' ');
                        _ = try row.appendText(padding);
                        _ = try row.appendText(item.decorator_right);
                    }
                }
            }
            _ = try popup.appendChild(row);
            try self.popup_rows.append(self.allocator, row);
            _ = row.retain();
        }
        if (!self.details_above) try self.appendDetails(popup);
    }

    fn appendDetails(self: *Select, popup: *Node) !void {
        if (self.detail_rows == 0) return;
        const doc = popup.ownerDocument();
        const details = try doc.createElement(.div);
        if (doc.viewport.mode == .gui) {
            try details.setStyle(.{
                .height = .{ .px = @as(f32, @floatFromInt(self.detail_rows)) * gui_detail_line_height },
                .padding = .{ .left = 8, .right = 8, .unit = .px },
                .color = Color{ .r = 152, .g = 152, .b = 166 },
                .font_size = 12.0,
                .white_space = .pre,
                .overflow = .hidden,
                .pointer = .default,
            });
        } else {
            try details.setStyle(.{
                .height = .{ .cells = @floatFromInt(self.detail_rows) },
                .padding = .{ .left = 1, .right = 1 },
                .white_space = .pre,
                .overflow = .hidden,
                .pointer = .default,
            });
        }
        _ = try details.appendText(self.items.items[self.active.?].description);
        _ = try popup.appendChild(details);
    }

    fn rowStyleFor(self: *const Select, doc: *const Document, index: usize) Style {
        if (doc.viewport.mode == .gui) {
            const option = self.items.items[index];
            const is_active = self.active != null and self.active.? == index;
            const background: ?Color = if (is_active and !option.disabled) gui_accent_blue else null;
            const color: Color = if (option.disabled)
                self.popup_disabled_color orelse Color{ .r = 112, .g = 112, .b = 126 }
            else if (is_active)
                Color{ .r = 255, .g = 255, .b = 255 }
            else
                self.popup_color orelse Color{ .r = 232, .g = 232, .b = 240 };
            return .{
                .display = .flex,
                .flex_direction = .row,
                .align_items = .center,
                .flex_shrink = 0,
                .height = .{ .px = gui_row_height },
                .padding = .{ .top = 0, .right = 8, .bottom = 0, .left = 8, .unit = .px },
                .border_radius = style_mod.CornerRadiiDecl.all(5),
                .white_space = .pre,
                .overflow = .hidden,
                .background = background,
                .color = color,
                .dim = if (option.disabled) true else null,
                .pointer = if (option.disabled) .default else .pointer,
            };
        }
        return self.rowStyle(index);
    }

    fn rowStyle(self: *const Select, index: usize) Style {
        const option = self.items.items[index];
        const is_active = self.active != null and self.active.? == index;
        const is_selected = self.selected != null and self.selected.? == index;
        const background = if (is_active)
            self.popup_active_background orelse self.popup_selected_background
        else if (is_selected)
            self.popup_selected_background
        else
            null;
        const color = if (option.disabled)
            self.popup_disabled_color orelse self.popup_color
        else if (is_active)
            self.popup_active_color orelse self.popup_selected_color orelse self.popup_color
        else
            self.popup_color;
        return .{
            .height = .{ .cells = 1 },
            .width = .{ .percent = 100 },
            .padding = .{ .left = 1 },
            .white_space = .pre,
            .overflow = .hidden,
            .background = background,
            .color = color,
            .dim = if (option.disabled) true else null,
        };
    }

    fn styleRows(self: *Select) void {
        const popup = self.currentPopup() orelse return;
        if (self.detail_rows != 0) {
            const details = if (self.details_above) popup.firstChild() else popup.lastChild();
            if (details) |node| node.setTextContent(self.items.items[self.active.?].description) catch {};
        }
        const doc = popup.ownerDocument();
        for (self.popup_rows.items, 0..) |row, offset| {
            const index = self.first_visible + offset;
            if (index >= self.items.items.len) break;
            row.setStyle(self.rowStyleFor(doc, index)) catch {};
        }
    }

    fn revealActive(self: *Select) void {
        const active = self.active orelse return;
        if (self.visible_rows == 0) return;
        var first = self.first_visible;
        if (active < first) {
            first = active;
        } else if (active >= first + self.visible_rows) {
            first = active + 1 - self.visible_rows;
        }
        const max_first = self.items.items.len -| self.visible_rows;
        first = @min(first, max_first);
        if (first == self.first_visible) return;
        self.first_visible = first;
        const popup = self.currentPopup() orelse return;
        const doc = popup.ownerDocument();
        // Replace the window contents; the popup frame itself keeps its size.
        popup.clearChildren();
        self.populateRows(doc, popup) catch {};
    }

    fn popupOptionAtEvent(self: *const Select, event: *const MouseEvent) ?usize {
        const popup = self.currentPopup() orelse return null;
        const doc = popup.ownerDocument();
        if (doc.viewport.mode == .gui and event.has_client_coords) {
            const rect = popup.boundingRect();
            const px = event.client_x;
            const py = event.client_y;
            const inner_left: f32 = @floatCast(rect.floatX() + gui_popup_border + gui_popup_pad);
            const inner_right: f32 = @floatCast(rect.floatRight() - gui_popup_border - gui_popup_pad);
            if (px < inner_left or px >= inner_right) return null;
            if (py < self.gui_popup_rows_top) return null;
            const slot: usize = @intFromFloat(@floor((py - self.gui_popup_rows_top) / gui_row_height));
            if (slot >= self.visible_rows) return null;
            const index = self.first_visible + slot;
            if (index >= self.items.items.len) return null;
            return index;
        }
        return self.popupOptionAt(event.x, event.y);
    }

    fn popupOptionAt(self: *const Select, x: usize, y: usize) ?usize {
        const popup = self.currentPopup() orelse return null;
        const rect = popup.boundingRect();
        const left = rect.x.snap();
        const top = rect.y.snap();
        const width = rect.w.snap();
        if (x <= left or x + 1 >= left + width) return null;
        const rows_top = top + border_cells + (if (self.details_above) self.detail_rows else 0);
        if (y < rows_top or y >= rows_top + self.visible_rows) return null;
        const index = self.first_visible + (y - rows_top);
        if (index >= self.items.items.len) return null;
        return index;
    }
};

fn startsWithCodepoint(text: []const u8, cp: u21) bool {
    if (text.len == 0) return false;
    const first = dom.decodeAt(text, 0).cp;
    return foldAscii(first) == foldAscii(cp);
}

fn foldAscii(cp: u21) u21 {
    return if (cp >= 'A' and cp <= 'Z') cp + 32 else cp;
}

fn onKey(context: ?*anyopaque, event: *KeyEvent) void {
    const self: *Select = @ptrCast(@alignCast(context orelse return));
    _ = self.handleKey(event);
}

fn onMouseDown(context: ?*anyopaque, event: *MouseEvent) void {
    const self: *Select = @ptrCast(@alignCast(context orelse return));
    if (event.button != .left or !self.enabled) return;
    if (self.isOpen()) {
        self.closePopup();
    } else {
        _ = self.openPopup();
    }
}

fn onFocus(context: ?*anyopaque, _: *event_mod.FocusEvent) void {
    const self: *Select = @ptrCast(@alignCast(context orelse return));
    self.focused = true;
    self.updateRootStyle();
}

fn onBlur(context: ?*anyopaque, _: *event_mod.FocusEvent) void {
    const self: *Select = @ptrCast(@alignCast(context orelse return));
    self.focused = false;
    self.closePopup();
    self.updateRootStyle();
}

fn onPopupMouseDown(context: ?*anyopaque, event: *MouseEvent) void {
    const self: *Select = @ptrCast(@alignCast(context orelse return));
    if (!self.isOpen() or event.button != .left) return;
    // Clicking the list must not move focus off the select, so the popup is
    // still driven by the control's key listener.
    event.preventDefault();
    const index = self.popupOptionAtEvent(event) orelse return;
    event.stopPropagation();
    const disabled = self.items.items[index].disabled;
    self.closePopup();
    if (!disabled) _ = self.commitUser(index);
}

fn onPopupMouseMove(context: ?*anyopaque, event: *MouseEvent) void {
    const self: *Select = @ptrCast(@alignCast(context orelse return));
    const index = self.popupOptionAtEvent(event) orelse return;
    if (self.items.items[index].disabled or self.active == index) return;
    self.active = index;
    self.styleRows();
    event.stopPropagation();
}

fn onPopupWheel(context: ?*anyopaque, event: *MouseEvent) void {
    const self: *Select = @ptrCast(@alignCast(context orelse return));
    if (!self.isOpen() or event.delta_y == 0) return;
    const max_first = self.items.items.len -| self.visible_rows;
    const before = self.first_visible;
    if (event.delta_y > 0) {
        self.first_visible = @min(self.first_visible + 1, max_first);
    } else {
        self.first_visible -|= 1;
    }
    if (self.first_visible != before) {
        if (self.currentPopup()) |popup| {
            const doc = popup.ownerDocument();
            popup.clearChildren();
            self.populateRows(doc, popup) catch {};
        }
    }
    event.preventDefault();
}

fn dismissOutside(context: ?*anyopaque, event: *MouseEvent) void {
    const self: *Select = @ptrCast(@alignCast(context orelse return));
    if (!self.isOpen()) return;
    const target = event.target orelse return;
    if (!self.containsTarget(target)) self.closePopup();
}

fn isInclusiveAncestor(ancestor: *Node, node: *Node) bool {
    var current: ?*Node = node;
    while (current) |candidate| : (current = candidate.parent) {
        if (candidate == ancestor) return true;
    }
    return false;
}
