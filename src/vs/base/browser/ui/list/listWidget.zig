// Port of the core of `src/vs/base/browser/ui/list/listWidget.ts`.
//
// Terminal adaptation: focus, selection, keyboard and wheel/click routing are
// host-side; rendering is delegated to `ListView`'s DOM row host. Drag/drop,
// context menus and DOM focus are not part of this terminal subset.

const std = @import("std");
const ui = @import("ui");
const list = @import("./list.zig");
const list_view_mod = @import("./listView.zig");

pub const Element = list.Element;
pub const VirtualDelegate = list.VirtualDelegate;
pub const ListView = list_view_mod.ListView;
pub const OptionsUpdate = list_view_mod.OptionsUpdate;

/// Port of `IMultipleSelectionController<T>` from
/// `src/vs/base/browser/ui/list/listWidget.ts`. Workbench-owned controllers
/// decide whether a mouse event toggles one row or extends a range.
pub const IMultipleSelectionController = struct {
    context: *anyopaque,
    is_selection_single_change_event: *const fn (context: *anyopaque, event: *const ui.MouseEvent) bool,
    is_selection_range_change_event: *const fn (context: *anyopaque, event: *const ui.MouseEvent) bool,
};

pub const ListWidget = struct {
    pub const ResourceNavigatorHooks = struct {
        context: *anyopaque,
        selection_from_keyboard: ?*const fn (context: *anyopaque, event: *const ui.KeyEvent) void = null,
        pointer: ?*const fn (context: *anyopaque, event: *const ui.MouseEvent) void = null,
        mouse_double_click: ?*const fn (context: *anyopaque, event: *const ui.MouseEvent) void = null,
    };

    view: ListView,
    focused: bool = false,
    /// Upstream `multipleSelectionSupport`, enabled by default. Shift range
    /// selection and Ctrl toggle are gated on this option.
    multiple_selection_support: bool = true,
    /// Upstream `multipleSelectionController` option. When unset, Ctrl toggles
    /// a single row and Shift extends the range. The terminal's `ui.Modifiers`
    /// has no Meta state, so the workbench's `ctrlCmd` modifier maps to Ctrl.
    multiple_selection_controller: ?IMultipleSelectionController = null,
    anchor: ?usize = null,
    /// Upstream `List.focus` trait: focused row indexes, independent from the
    /// selection indexes in `view`. Selection changes do not implicitly
    /// overwrite this state; keyboard/mouse navigation updates both so the
    /// terminal's existing selection-driven behavior is preserved.
    focus_rows: std.ArrayList(usize) = .empty,
    last_rect: ui.Rect = .{},
    selection_context: ?*anyopaque = null,
    on_selection: ?*const fn (context: ?*anyopaque, selection: ?usize) void = null,
    on_focus: ?*const fn (context: ?*anyopaque) void = null,
    activation_context: ?*anyopaque = null,
    on_activate: ?*const fn (context: ?*anyopaque, index: usize) void = null,
    /// Terminal context-menu hook: right-button down event and optional row.
    on_context_menu: ?*const fn (context: ?*anyopaque, index: ?usize, event: *const ui.MouseEvent) void = null,
    /// Terminal adapter for upstream ListWidget's `onDidChangeSelection`,
    /// `onPointer` and `onMouseDblClick` subscriptions used by
    /// ResourceNavigator. A single owner may install one navigator callback set.
    resource_navigator: ?ResourceNavigatorHooks = null,

    pub fn init(
        allocator: std.mem.Allocator,
        delegate: VirtualDelegate,
    ) ListWidget {
        return .{ .view = ListView.init(allocator, delegate) };
    }

    /// Port of the options branch of `new List(..., options)`.
    pub fn initWithOptions(
        allocator: std.mem.Allocator,
        delegate: VirtualDelegate,
        options: list_view_mod.Options,
    ) !ListWidget {
        return .{ .view = try ListView.initWithOptions(allocator, delegate, options) };
    }

    pub fn deinit(self: *ListWidget) void {
        self.focus_rows.deinit(self.view.allocator);
        self.view.deinit();
    }

    const SelectionSnapshot = struct {
        stack: [16]usize = undefined,
        heap: ?[]usize = null,
        len: usize = 0,

        fn capture(allocator: std.mem.Allocator, current: []const usize) SelectionSnapshot {
            var snap = SelectionSnapshot{ .len = current.len };
            if (current.len <= snap.stack.len) {
                @memcpy(snap.stack[0..current.len], current);
            } else {
                snap.heap = allocator.dupe(usize, current) catch null;
            }
            return snap;
        }

        fn deinit(self: *SelectionSnapshot, allocator: std.mem.Allocator) void {
            if (self.heap) |buf| allocator.free(buf);
        }

        fn changed(self: *const SelectionSnapshot, current: []const usize) bool {
            if (self.len != current.len) return true;
            if (self.len <= self.stack.len) {
                return !std.mem.eql(usize, self.stack[0..self.len], current);
            }
            const before = self.heap orelse return true;
            return !std.mem.eql(usize, before, current);
        }
    };

    fn snapshotSelection(self: *const ListWidget) SelectionSnapshot {
        return SelectionSnapshot.capture(self.view.allocator, self.view.getSelection());
    }

    pub fn count(self: *const ListWidget) usize {
        return self.view.count();
    }

    pub fn replaceAll(self: *ListWidget, elements: []const Element) !void {
        try self.view.replaceAll(elements);
    }

    pub fn splice(self: *ListWidget, index: usize, delete_count: usize, elements: []const Element) !void {
        var previous = self.snapshotSelection();
        defer previous.deinit(self.view.allocator);
        try self.view.splice(index, delete_count, elements);
        const end = index +| delete_count;
        if (self.anchor) |anchor| {
            if (anchor >= end) {
                const delta: isize = @as(isize, @intCast(elements.len)) - @as(isize, @intCast(delete_count));
                self.anchor = @intCast(@as(isize, @intCast(anchor)) + delta);
            } else if (anchor >= index) {
                self.anchor = null;
            }
        }
        if (previous.changed(self.view.getSelection())) {
            if (self.on_selection) |callback| callback(self.selection_context, self.view.selection());
        }
    }

    pub fn updateElementHeight(self: *ListWidget, index: usize, size: ?f64) !void {
        try self.view.updateElementHeight(index, size, null);
    }

    pub fn updateWidth(self: *ListWidget, index: usize) !void {
        try self.view.updateWidth(index);
    }

    pub fn contentWidth(self: *const ListWidget) usize {
        return self.view.contentWidth();
    }

    pub fn onDidChangeContentWidth(self: *ListWidget) *@import("../../../common/event.zig").Emitter(usize) {
        return self.view.onDidChangeContentWidth();
    }

    pub fn scrollLeft(self: *const ListWidget) usize {
        return self.view.scrollLeft();
    }

    pub fn scrollTop(self: *const ListWidget) f64 {
        return self.view.scroll_top;
    }

    pub fn setScrollTop(self: *ListWidget, value: f64) void {
        self.view.setScrollTop(value);
    }

    /// List.reveal positions the row within the space below any sticky rows.
    pub fn reveal(self: *ListWidget, index: usize, relative_top: ?f64, padding_top: f64) void {
        if (index >= self.count()) return;
        const relative = relative_top orelse return self.view.revealAt(index, padding_top);
        const element_top = self.view.range_map.positionAt(@intCast(index));
        const m = self.view.elementHeight(index) - self.view.viewport_height + padding_top;
        self.setScrollTop(m * std.math.clamp(relative, 0, 1) + element_top - padding_top);
    }

    pub fn setScrollbarColors(self: *ListWidget, track_color: ?ui.Color, thumb_color: ui.Color) void {
        self.view.setScrollbarColors(track_color, thumb_color);
    }

    pub fn setScrollbarStyle(self: *ListWidget, track_color: ?ui.Color, thumb_color: ui.Color, hover_color: ?ui.Color, active_color: ?ui.Color) void {
        self.view.setScrollbarStyle(track_color, thumb_color, hover_color, active_color);
    }

    pub fn setScrollLeft(self: *ListWidget, value: usize) void {
        self.view.setScrollLeft(value);
    }

    pub fn scrollByX(self: *ListWidget, delta: i64) bool {
        return self.view.scrollByX(delta);
    }

    pub fn rerender(self: *ListWidget) !void {
        try self.view.rerender();
    }

    pub fn updateOptions(self: *ListWidget, options: OptionsUpdate) !void {
        try self.view.updateOptions(options);
    }

    pub fn withScrollAnchorAtBottom(
        self: *ListWidget,
        context: *anyopaque,
        callback: *const fn (context: *anyopaque) anyerror!void,
    ) anyerror!void {
        return self.view.withScrollAnchorAtBottom(context, callback);
    }

    pub fn setFocus(self: *ListWidget, focused: bool) void {
        self.focused = focused;
        self.view.focused = focused;
    }

    pub fn selection(self: *const ListWidget) ?usize {
        return self.view.selection();
    }

    pub fn getSelection(self: *const ListWidget) []const usize {
        return self.view.getSelection();
    }

    /// Upstream `List.getFocus()`: the independently tracked focused rows.
    pub fn getFocus(self: *const ListWidget) []const usize {
        return self.focus_rows.items;
    }

    /// Upstream `List.setFocus(indexes)`: replace the focus trait without
    /// touching selection. Named setFocusIndices because this port's
    /// `setFocus(bool)` retains its existing DOM-focus meaning.
    pub fn setFocusIndices(self: *ListWidget, indexes: []const usize) void {
        var changed = false;
        if (indexes.len != self.focus_rows.items.len) {
            changed = true;
        } else {
            for (indexes, self.focus_rows.items) |index, previous| {
                if (index != previous) {
                    changed = true;
                    break;
                }
            }
        }
        if (!changed) return;
        self.focus_rows.clearRetainingCapacity();
        for (indexes) |index| {
            if (index < self.count()) self.focus_rows.append(self.view.allocator, index) catch break;
        }
        if (self.on_focus) |callback| callback(self.selection_context);
    }

    pub fn setSelection(self: *ListWidget, index: ?usize) void {
        self.setSelectionWithPadding(index, 0);
    }

    /// Selection reveal with the sticky-scroll widget height reserved at the
    /// top of the viewport, like upstream `reveal(index, top, paddingTop)`.
    pub fn setSelectionWithPadding(self: *ListWidget, index: ?usize, padding_top: f64) void {
        self.view.setSelectionWithPadding(index, padding_top);
        if (self.on_selection) |callback| callback(self.selection_context, index);
    }

    pub fn setSelectionArray(self: *ListWidget, indexes: []const usize) void {
        self.setSelectionArrayWithPadding(indexes, 0);
    }

    pub fn setSelectionArrayWithPadding(self: *ListWidget, indexes: []const usize, padding_top: f64) void {
        var previous = self.snapshotSelection();
        defer previous.deinit(self.view.allocator);
        self.view.setSelectionArrayWithPadding(indexes, padding_top);
        if (previous.changed(self.view.getSelection())) {
            if (self.on_selection) |callback| callback(self.selection_context, self.view.selection());
        }
    }

    /// Restores a selection without scrolling the viewport, like the
    /// selection rewrite a list splice performs upstream.
    pub fn selectOnly(self: *ListWidget, index: ?usize) void {
        var previous = self.snapshotSelection();
        defer previous.deinit(self.view.allocator);
        self.view.selectOnly(index);
        if (previous.changed(self.view.getSelection())) {
            if (self.on_selection) |callback| callback(self.selection_context, self.view.selection());
        }
    }

    pub fn selectOnlyArray(self: *ListWidget, indexes: []const usize) void {
        var previous = self.snapshotSelection();
        defer previous.deinit(self.view.allocator);
        self.view.selectOnlyArray(indexes);
        if (previous.changed(self.view.getSelection())) {
            if (self.on_selection) |callback| callback(self.selection_context, self.view.selection());
        }
    }

    /// Port of the selection part of the `list.clear` command. With
    /// `selectionNavigation` enabled a multi-selection collapses to the
    /// focused/primary row; otherwise selection is cleared. The anchor is
    /// always cleared. Callers that own a separate focus row clear it when the
    /// selection was not multi-selection.
    pub fn clearSelection(self: *ListWidget, use_selection_navigation: bool) void {
        self.clearSelectionWithFocus(use_selection_navigation, self.primaryFocus());
    }

    pub fn clearSelectionWithFocus(self: *ListWidget, use_selection_navigation: bool, focused_index: ?usize) void {
        const selected = self.getSelection();
        const had_multiple = selected.len > 1;
        if (selected.len > 1 and use_selection_navigation) {
            const focused = focused_index orelse self.primaryFocus() orelse self.view.selection() orelse selected[0];
            if (focused < self.count()) {
                self.selectOnlyArray(&.{focused});
            } else {
                self.selectOnlyArray(&.{});
            }
        } else {
            self.selectOnlyArray(&.{});
        }
        // Upstream list.clear only clears the focus trait in the single/empty
        // selection branch. A multi-selection clear keeps its focus row.
        if (!had_multiple) self.setFocusIndices(&.{});
        self.anchor = null;
    }

    fn primaryFocus(self: *const ListWidget) ?usize {
        return if (self.focus_rows.items.len > 0) self.focus_rows.items[0] else null;
    }

    pub fn clearHover(self: *ListWidget) void {
        self.view.clearHover();
    }

    /// True while the pointer is over a row of the list (the view's hover
    /// index is set). Hosts use it to show the clickable-row pointer.
    pub fn hasHoveredRow(self: *const ListWidget) bool {
        return self.view.hovered != null;
    }

    /// Updates viewport and hit-test geometry without painting. DOM-backed
    /// hosts call this before building their own row nodes.
    pub fn prepareRender(self: *ListWidget, rect: ui.Rect) void {
        self.last_rect = rect;
        self.view.setViewportHeight(@floatFromInt(rect.h.snap()));
    }

    /// DOM counterpart of `render`. The list owns its row host through
    /// `ListView.renderDom`; callers only supply the mount point and geometry.
    pub fn renderDom(
        self: *ListWidget,
        doc: *ui.Document,
        parent: *ui.Node,
        rect: ui.Rect,
        background: ?ui.Color,
    ) !void {
        self.prepareRender(rect);
        self.view.focused = self.focused;
        try self.view.renderDom(doc, parent, rect, background);
    }

    /// Keyboard navigation follows the list widget's focus/selection model.
    pub fn handleKey(self: *ListWidget, event: *const ui.KeyEvent) bool {
        return self.handleKeyWithPadding(event, 0);
    }

    /// `padding_top` is the sticky widget height. Upstream passes it to the
    /// previous-page navigation so the new selection stays below the pinned
    /// rows (`focusPreviousPage(..., () => stickyScrollController?.height)`).
    pub fn handleKeyWithPadding(self: *ListWidget, event: *const ui.KeyEvent, padding_top: f64) bool {
        if (!self.focused or self.view.count() == 0) return false;
        const item_count = self.view.count();
        const current = self.primaryFocus() orelse self.view.selection() orelse 0;
        const previous_selection = self.view.selection();
        const previous_selection_len = self.view.getSelection().len;
        switch (event.key) {
            .up => {
                self.selectAndFocus(if (current == 0) 0 else current - 1);
                self.notifyKeyboardSelection(event, previous_selection, previous_selection_len);
                return true;
            },
            .down => {
                self.selectAndFocus(@min(current + 1, item_count - 1));
                self.notifyKeyboardSelection(event, previous_selection, previous_selection_len);
                return true;
            },
            .home => {
                self.selectAndFocus(0);
                self.notifyKeyboardSelection(event, previous_selection, previous_selection_len);
                return true;
            },
            .end => {
                self.selectAndFocus(item_count - 1);
                self.notifyKeyboardSelection(event, previous_selection, previous_selection_len);
                return true;
            },
            .page_up => {
                self.focusPreviousPage(padding_top);
                self.syncFocusToSelection();
                self.notifyKeyboardSelection(event, previous_selection, previous_selection_len);
                return true;
            },
            .page_down => {
                self.focusNextPage();
                self.syncFocusToSelection();
                self.notifyKeyboardSelection(event, previous_selection, previous_selection_len);
                return true;
            },
            .enter => {
                if (self.on_activate) |callback| callback(self.activation_context, current);
                return true;
            },
            else => return false,
        }
    }

    fn notifyKeyboardSelection(
        self: *ListWidget,
        event: *const ui.KeyEvent,
        previous_selection: ?usize,
        previous_selection_len: usize,
    ) void {
        if (self.view.selection() == previous_selection and self.view.getSelection().len == previous_selection_len) return;
        const hooks = self.resource_navigator orelse return;
        if (hooks.selection_from_keyboard) |callback| callback(hooks.context, event);
    }

    fn selectAndFocus(self: *ListWidget, index: usize) void {
        self.setSelection(index);
        self.setFocusIndices(&.{index});
    }

    fn syncFocusToSelection(self: *ListWidget) void {
        if (self.view.selection()) |index| {
            self.setFocusIndices(&.{index});
        } else {
            self.setFocusIndices(&.{});
        }
    }

    /// Upstream `ListWidget.focusNextPage`: at the bottom of the current page
    /// move to the last row of the next page, otherwise scroll one page and
    /// focus its bottom row.
    fn focusNextPage(self: *ListWidget) void {
        if (self.view.viewport_height <= 0) {
            // Headless callers can navigate before a layout pass. Keep a
            // one-row page instead of treating the empty viewport as a wall.
            const current = self.view.selection() orelse 0;
            self.setSelection(@min(current + 1, self.view.count() - 1));
            return;
        }
        const last_index = self.view.indexAt(self.view.scroll_top + self.view.viewport_height);
        const last_page_index: usize = if (last_index <= 0) 0 else @intCast(last_index - 1);
        const current = self.view.selection();
        if ((current == null or current.? != last_page_index) and
            (current == null or last_page_index > current.?))
        {
            self.setSelection(last_page_index);
            return;
        }
        const previous_scroll_top = self.view.scroll_top;
        var next_scroll_top = previous_scroll_top + self.view.viewport_height;
        if (current) |index| if (last_page_index > index) {
            if (self.view.elementAt(last_page_index)) |element| {
                next_scroll_top -= self.view.delegate.height(element);
            }
        };
        self.view.setScrollTop(next_scroll_top);
        if (self.view.scroll_top != previous_scroll_top) {
            self.view.selectOnly(null);
            self.focusNextPage();
        }
    }

    /// Upstream `ListWidget.focusPreviousPage`, including the sticky-scroll
    /// top padding used by trees.
    fn focusPreviousPage(self: *ListWidget, padding_top: f64) void {
        if (self.view.viewport_height <= 0) {
            const current = self.view.selection() orelse 0;
            self.setSelection(current -| 1);
            return;
        }
        const scroll_top = self.view.scroll_top + padding_top;
        const first_index = if (scroll_top == 0)
            self.view.indexAt(0)
        else
            self.view.range_map.indexAfter(scroll_top - 1);
        const first_page_index: usize = if (first_index < 0) 0 else @min(@as(usize, @intCast(first_index)), self.view.count() - 1);
        const current = self.view.selection();
        if ((current == null or current.? != first_page_index) and
            (current == null or current.? >= first_page_index))
        {
            self.setSelection(first_page_index);
            return;
        }
        self.view.setScrollTop(scroll_top - self.view.viewport_height - padding_top);
        if (self.view.scroll_top + padding_top != scroll_top) {
            self.view.selectOnly(null);
            self.focusPreviousPage(padding_top);
        }
    }

    /// Hit-test a rendered list element using the shared range map. Context
    /// menu and checkbox consumers use the same coordinate path as selection.
    pub fn indexAt(self: *const ListWidget, x: usize, y: usize) ?usize {
        const rect = self.last_rect;
        const left = rect.x.snap();
        const top = rect.y.snap();
        if (x < left or x >= left + rect.w.snap() or y < top or y >= top + rect.h.snap()) return null;
        const position = self.view.scroll_top + @as(f64, @floatFromInt(y - top));
        const index = self.view.range_map.indexAt(position);
        if (index < 0 or index >= @as(i64, @intCast(self.view.count()))) return null;
        return @intCast(index);
    }

    /// Wheel scrolls the viewport independently of selection. A left click
    /// selects the row under the pointer. Coordinates are viewport cells.
    pub fn eventIndex(self: *const ListWidget, event: *const ui.MouseEvent) ?usize {
        // Non-DOM callers (including standalone list model tests) supply
        // coordinates only. A dispatched event never selects through a gap.
        if (event.target == null) return self.indexAt(event.x, event.y);
        // View-owned row hosts resolve targets against their own scrollable
        // container. Callers that hand-build indexed rows (the breadcrumbs
        // picker) never call `renderDom`, so they keep the shared ancestor
        // walk bounded by the receiver instead.
        const index = if (self.view.dom_host != null)
            self.view.getItemIndexFromEventTarget(event) orelse return null
        else
            list_view_mod.getRowIndexFromEventTarget(event) orelse return null;
        return if (index < self.view.count()) index else null;
    }

    fn isSelectionSingleChangeEvent(self: *const ListWidget, event: *const ui.MouseEvent) bool {
        if (self.multiple_selection_controller) |controller| {
            return controller.is_selection_single_change_event(controller.context, event);
        }
        return event.mods.ctrl;
    }

    fn isSelectionRangeChangeEvent(self: *const ListWidget, event: *const ui.MouseEvent) bool {
        if (self.multiple_selection_controller) |controller| {
            return controller.is_selection_range_change_event(controller.context, event);
        }
        return event.mods.shift;
    }

    pub fn handleMouse(self: *ListWidget, event: *const ui.MouseEvent) bool {
        const rect = self.last_rect;
        const x = rect.x.snap();
        const y = rect.y.snap();
        const width = rect.w.snap();
        const height = rect.h.snap();
        const inside = event.x >= x and event.x < x + width and
            event.y >= y and event.y < y + height;
        self.view.mouse_inside = inside;
        if (!inside) {
            self.view.hovered = null;
            return false;
        }

        if (event.kind == .move) {
            self.view.hovered = self.eventIndex(event);
            return true;
        }

        switch (event.kind) {
            .wheel => {
                var handled = false;
                const sensitivity = self.view.mouse_wheel_scroll_sensitivity *
                    (if (event.mods.alt) self.view.fast_scroll_sensitivity else 1);
                if (event.delta_y != 0) {
                    self.view.scrollBy(self.wheelScrollDelta(event.delta_y, sensitivity));
                    handled = true;
                }
                if (self.view.horizontal_scrolling and event.delta_x != 0) {
                    const delta = self.wheelScrollDelta(event.delta_x, sensitivity);
                    const safe_delta = std.math.clamp(delta, -9.0e15, 9.0e15);
                    _ = self.view.scrollByX(@intFromFloat(safe_delta));
                    handled = true;
                }
                return handled;
            },
            .down => {
                if (event.button != .left) {
                    if (event.button == .right and self.on_context_menu != null) {
                        if (self.on_context_menu) |callback| callback(self.selection_context, self.eventIndex(event), event);
                        return true;
                    }
                    if (event.button == .middle) {
                        if (self.resource_navigator) |hooks| {
                            if (hooks.pointer) |callback| callback(hooks.context, event);
                            return true;
                        }
                    }
                    return false;
                }
                const index = self.eventIndex(event) orelse return event.target == null;
                if (self.multiple_selection_support and self.isSelectionRangeChangeEvent(event)) {
                    const anchor = self.anchor orelse self.view.selection() orelse index;
                    self.anchor = anchor;
                    const lo = @min(anchor, index);
                    const hi = @max(anchor, index);
                    var next: std.ArrayList(usize) = .empty;
                    defer next.deinit(self.view.allocator);
                    next.ensureTotalCapacity(self.view.allocator, hi - lo + 1) catch return true;
                    var candidate = lo;
                    while (candidate <= hi) : (candidate += 1) {
                        next.appendAssumeCapacity(candidate);
                    }
                    self.selectOnlyArray(next.items);
                    self.setFocusIndices(&.{index});
                    return true;
                }
                if (self.multiple_selection_support and self.isSelectionSingleChangeEvent(event)) {
                    var next: std.ArrayList(usize) = .empty;
                    defer next.deinit(self.view.allocator);
                    const current = self.view.getSelection();
                    next.ensureTotalCapacity(self.view.allocator, current.len + 1) catch return true;
                    var found = false;
                    for (current) |value| {
                        if (value == index) {
                            found = true;
                        } else {
                            next.appendAssumeCapacity(value);
                        }
                    }
                    if (!found) next.appendAssumeCapacity(index);
                    self.anchor = index;
                    self.selectOnlyArray(next.items);
                    self.setFocusIndices(&.{index});
                    return true;
                }
                self.setSelection(index);
                self.anchor = index;
                self.setFocusIndices(&.{index});
                if (self.resource_navigator) |hooks| {
                    if (hooks.pointer) |callback| callback(hooks.context, event);
                    if (event.detail >= 2) {
                        if (hooks.mouse_double_click) |callback| callback(hooks.context, event);
                    }
                }
                return true;
            },
            .dblclick => {
                if (event.button != .left) return false;
                if (self.resource_navigator) |hooks| {
                    if (hooks.mouse_double_click) |callback| callback(hooks.context, event);
                    return true;
                }
                return false;
            },
            else => return false,
        }
    }

    /// Terminal wheel deltas are reported in lines (TermDOM reports three per
    /// notch). Keep the existing three-cell scale, then apply the upstream
    /// ScrollableElement multipliers. Like upstream, round the resulting delta
    /// away from zero so a fractional sensitivity still scrolls.
    fn wheelScrollDelta(_: *const ListWidget, delta: i32, sensitivity: f64) f64 {
        const value = @as(f64, @floatFromInt(delta)) * 3 * sensitivity;
        if (value > 0) return @ceil(value);
        if (value < 0) return @floor(value);
        return 0;
    }
};
