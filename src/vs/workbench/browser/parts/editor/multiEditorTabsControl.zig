//! Port of `src/vs/workbench/browser/parts/editor/multiEditorTabsControl.ts`.
//! Tabs, close actions, overflow and title actions are DOM descendants of
//! the group title. Delegated listeners resolve the target within the strip.
//! The model owns order, selection and preview state. A terminal reports
//! middle and context presses without auxclick or contextmenu, so these
//! actions use mouse-down. A second press can follow a scrolled tab.
//!
//! Terminal adaptations:
//! - Resource label decorations use the theme foreground and terminal
//!   strikethrough on names and descriptions. The DOM title carries the
//!   tooltip text. Browser hover widgets are not part of the strip.
//! - The strip retains its root. Tab widths use whole cells. The visible
//!   spans also describe drag feedback and the geometry for focus hints.
//! - The file icon theme is adapted as the Explorer's Nerd Font glyphs; tabs
//!   reuse `fileIconThemeData.zig`, so the header and the breadcrumb row paint the same
//!   glyph and color for one file.
//! - A live tab drag over the strip paints upstream's `drop-target-left`/
//!   `drop-target-right` insertion feedback: a one-cell node with a left/right
//!   cell-border stroke where the terminal supports the protocol, or a
//!   one-eighth block glyph otherwise.
//! - The browser's 1px active-tab top border becomes a one-row node with a top
//!   cell-border stroke when the terminal supports cell borders, and the
//!   active tab's background and bold text otherwise.
//! - Tab hover, `tab.border` and `tab.lastPinnedBorder` are painted from the
//!   theme; right-click opens the terminal context menu instead of closing or
//!   activating a tab.
//! - Tab action space is always reserved (`tabActionReserveSpace`), but only
//!   the active/hovered tab and the dirty dot paint a glyph. Clicking the dot
//!   or the close glyph closes the tab.
//! - Overflow clips leading tabs behind an ellipsis and reveals the active tab
//!   with its close cell, instead of a horizontal scrollbar.
//!
//! The tab drag image is an overlay DOM node built from the same tab geometry
//! and theme colors (`drawDragImage`); the drop target positions it at the
//! pointer on the window overlay surface. Drop-zone rectangles are overlay
//! boxes painted by `editorDropTarget`.

const std = @import("std");
const codicons = @import("../../../../base/common/codicons.zig");
const icon_presentation = @import("../../../../platform/theme/common/iconPresentation.zig");
const ui = @import("ui");
const theme_colors_mod = @import("../../themeColors.zig");
const file_icon = @import("../../../services/themes/browser/fileIconThemeData.zig");
const group_contract = @import("editor.zig");
const title_control = @import("editorTitleControl.zig");

const decorations = @import("../../../services/decorations/common/decorations.zig");
const ResourceLabel = @import("../../labels.zig").ResourceLabel;

pub const TabInfo = struct {
    label: []const u8,
    /// Optional dimmed description after the label (upstream `labelFormat`).
    description: []const u8 = "",
    icon: ?file_icon.Icon = null,
    /// Resolved terminal-icon text for non-file tabs (search editor,
    /// extension, terminal). Takes precedence over the file icon.
    icon_text: ?[]const u8 = null,
    icon_fg: ?ui.Color = null,
    decoration: decorations.IDecorationData = .{},
    dirty: bool = false,
    /// Upstream `!isPinned`: preview tabs are italic.
    pinned: bool = true,
    sticky: bool = false,
    selected: bool = false,
    closeable: bool = true,
};

pub const TabSizing = enum { fit, shrink, fixed };

pub const DrawOptions = struct {
    fn hasDropdown(self: DrawOptions, id: []const u8) bool {
        return std.mem.eql(u8, self.dropdown_action orelse return false, id);
    }

    group_active: bool = true,
    hovered: ?usize = null,
    primary_actions: []const @import("../../../../base/common/actions.zig").IAction = &.{},
    has_secondary: bool = false,
    dropdown_action: ?[]const u8 = null,

    toolbar_hits: ?*std.ArrayList(title_control.ToolbarHit) = null,
    toolbar_hovered: ?[]const u8 = null,
    /// Ordered insertion index of a live tab drag over this strip, or null.
    /// Upstream paints this as `drop-target-left`/`drop-target-right`.
    drop_index: ?usize = null,
    /// Put the close cell before the icon/label (`tabCloseButton: left`).
    close_button_left: bool = false,
    tab_sizing: TabSizing = .shrink,
    /// Whether the terminal negotiated the cell-border protocol; without it
    /// the insertion feedback falls back to a block glyph.
    cell_borders: bool = false,
};

/// The terminal tab strip's hit rectangle; the group view keeps this cache.
pub const Hit = group_contract.TabHit;

const base_strip_background = ui.Style{
    .color = .{ .r = 190, .g = 190, .b = 190 },
    .background = .{ .r = 37, .g = 37, .b = 38 },
};
const base_active_style = ui.Style{
    .color = .{ .r = 245, .g = 245, .b = 245 },
    .background = .{ .r = 30, .g = 30, .b = 30 },
    .bold = true,
};
const base_inactive_group_active_style = ui.Style{
    .color = .{ .r = 205, .g = 205, .b = 205 },
    .background = .{ .r = 45, .g = 45, .b = 45 },
};
const base_inactive_style = ui.Style{
    .color = .{ .r = 150, .g = 150, .b = 150 },
    .background = .{ .r = 37, .g = 37, .b = 38 },
};
const base_hover_style = ui.Style{
    .color = .{ .r = 235, .g = 235, .b = 235 },
    .background = .{ .r = 31, .g = 31, .b = 31 },
};
const base_unfocused_hover_style = ui.Style{
    .color = .{ .r = 205, .g = 205, .b = 205 },
    .background = .{ .r = 45, .g = 45, .b = 45 },
};
const base_separator_style = ui.Style{
    .color = .{ .r = 70, .g = 70, .b = 70 },
    .background = .{ .r = 37, .g = 37, .b = 38 },
};
const base_last_pinned_style = ui.Style{
    .color = .{ .r = 204, .g = 195, .b = 195 },
    .background = .{ .r = 37, .g = 37, .b = 38 },
};
const base_dirty_style = ui.Style{
    .color = .{ .r = 230, .g = 170, .b = 70 },
    .bold = true,
};
const base_title_action_style = ui.Style{
    .color = .{ .r = 150, .g = 150, .b = 150 },
    .background = .{ .r = 37, .g = 37, .b = 38 },
};
const base_title_action_hover_style = ui.Style{
    .color = .{ .r = 235, .g = 235, .b = 235 },
    .background = .{ .r = 55, .g = 55, .b = 58 },
};
const base_title_action_active_style = ui.Style{
    .color = .{ .r = 245, .g = 245, .b = 245 },
    .background = .{ .r = 45, .g = 75, .b = 105 },
    .bold = true,
};
/// Upstream `tab.dragAndDropBorder`; the default is the active tab foreground.
const base_drop_style = ui.Style{
    .color = .{ .r = 245, .g = 245, .b = 245 },
};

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

/// One glyph cell plus the gap after it.
fn iconSpace(tab: TabInfo) usize {
    if (tab.icon_text) |text| return textWidth(text) + 1;
    return if (tab.icon != null) 2 else 0;
}

fn resolvedIconText(palette: ?*const theme_colors_mod.ThemeColors, icon: icon_presentation.Icon) []const u8 {
    return if (palette) |colors| colors.icon(icon) else icon.fallback;
}

fn closeWidth(tab: TabInfo) usize {
    return if (tab.closeable) 2 else 0;
}

fn tabWidth(tab: TabInfo, cols: usize, sizing: TabSizing, count: usize) usize {
    const description_width = if (tab.description.len > 0) textWidth(tab.description) + 1 else 0;
    const width = textWidth(tab.label) + description_width + 2 + iconSpace(tab) + closeWidth(tab);
    const cap: usize = switch (sizing) {
        .shrink => @max(cols -| 1, 1),
        .fit => if (count == 0) @max(cols -| 1, 1) else @max(cols / count, 4),
        .fixed => @min(12, @max(cols -| 1, 1)),
    };
    return @min(@max(width, 4), cap);
}

const Tab = @import("editorPane.zig").Tab;
const Workspace = @import("../../../../platform/workspace/common/workspace.zig").Workspace;
const resource_input = @import("../../../common/editor/resourceEditorInput.zig");
const TabStrip = group_contract.TabStrip(*Tab);
const editor = @import("../../../common/editor.zig");
const config_mod = @import("../../../../platform/configuration/common/configuration.zig");
const ThemeService = @import("../../../services/themes/browser/workbenchThemeService.zig").ThemeService;

const GroupView = @import("editorGroupView.zig").EditorGroupView(*Tab);
const time = @import("../../../../base/common/timeCompat.zig");
const TabTarget = struct {
    index: usize,
    node: *ui.Node,
    close: bool,
};

const Target = union(enum) {
    tab: TabTarget,
    toolbar: usize,
    dropdown: usize,
    overflow,
    strip,
};

fn targetOf(root: *ui.Node, target: ?*ui.Node) ?Target {
    if (!root.contains(target)) return null;
    var current = target.?;
    var close = false;
    while (current != root) : (current = current.parent orelse return null) {
        if (current.getAttribute("data-close") != null) close = true;
        if (current.getAttribute("data-tab")) |value| return .{ .tab = .{
            .index = std.fmt.parseInt(usize, value, 10) catch return null,
            .node = current,
            .close = close,
        } };
        if (current.getAttribute("data-toolbar")) |value| return .{ .toolbar = std.fmt.parseInt(usize, value, 10) catch return null };
        if (current.getAttribute("data-dropdown")) |value| return .{ .dropdown = std.fmt.parseInt(usize, value, 10) catch return null };
        if (current.getAttribute("data-overflow") != null) return .overflow;
    }
    return .strip;
}

pub const TabDropLocation = struct {
    index: ?usize,
    insertion: usize,
};

/// MultiEditorTabsControl.getTabDragOverLocation. A gap inserts before
/// the next visible tab. The close button belongs to its enclosing tab.
pub fn dropLocation(pane: *GroupView, x: usize, y: usize) ?TabDropLocation {
    const root = pane.tab_dom_root orelse return null;
    const surface = root.ownerDocument().defaultView() orelse return null;
    const target = targetOf(root, surface.elementFromPoint(x, y) catch return null) orelse return null;
    switch (target) {
        .toolbar, .dropdown => return null,
        .tab => |tab| {
            const rect = tab.node.boundingRect();
            const after = x > rect.x.snap() + rect.w.snap() / 2;
            return .{ .index = tab.index, .insertion = tab.index + @as(usize, @intFromBool(after)) };
        },
        .strip, .overflow => {
            var child = root.firstChild();
            while (child) |node| : (child = node.nextSibling()) {
                const value = node.getAttribute("data-tab") orelse continue;
                if (node.boundingRect().x.snap() > x) return .{ .index = null, .insertion = std.fmt.parseInt(usize, value, 10) catch return null };
            }
            return .{ .index = null, .insertion = pane.tabs.items.len };
        },
    }
}

pub const TabClick = struct {
    pane: *GroupView,
    tab: *Tab,
    at_ms: i64,
    x: usize,
    y: usize,
    /// Geometry of the clicked tab in the frame the click was recorded in.
    /// The strip can scroll when the click activates a partially visible tab,
    /// so the second click is matched against the old rectangle instead of
    /// trusting the new frame's hit.
    start: usize,
    end: usize,
};

pub const TabDrag = struct {
    context: *anyopaque,
    last_click: *?TabClick,
    arm: *const fn (*anyopaque, *GroupView, ?*Tab, ui.MouseEvent) void,
};

/// The window provides the existing group actions, menus and drag service.
/// Listeners belong to each retained group title and disappear with it.
pub const MultiEditorTabsControl = struct {
    menus: *@import("editorTabsControl.zig").EditorTabsControl,
    drop: TabDrag,
    layout: @import("../../../services/layout/browser/layoutService.zig").IWorkbenchLayoutService,
    io: std.Io,
    statusbar: @import("../../../services/statusbar/browser/statusbar.zig").IStatusbarService,
    decorations_service: ?decorations.IDecorationsService = null,
    hovered_pane: ?*GroupView = null,
    hovered_tab: ?*Tab = null,
    hovered_toolbar: ?[]const u8 = null,

    pub fn bindDecorations(self: *MultiEditorTabsControl, service: decorations.IDecorationsService) !@import("../../../../base/common/event.zig").SignalSubscription {
        self.decorations_service = service;
        return service.on_did_change_decorations.listenDisposable(self, doHandleDecorationsChange);
    }

    fn doHandleDecorationsChange(resource: ?std.Uri, self: *MultiEditorTabsControl) !void {
        const part = self.menus.groups.part;
        const key = if (resource) |uri| try @import("../../../../base/common/stdUri.zig").resourceKey(part.allocator, uri) else null;
        defer if (key) |value| part.allocator.free(value);
        const decoration = if (resource) |uri| self.decorations_service.?.getDecoration(uri) else null;
        var changed = false;
        for (part.group_views.items) |pane| {
            if (updateDecorations(pane, key, decoration)) changed = true;
        }
        if (part.modal.view) |pane| {
            if (updateDecorations(pane, key, decoration)) changed = true;
        }
        if (changed) part.requestUpdate();
    }

    fn updateDecorations(pane: *GroupView, key: ?[]const u8, decoration: ?decorations.IDecorationData) bool {
        const labels = pane.title_control.tab_labels orelse return false;
        const resource = key orelse {
            pane.title_control.clearTabLabels();
            return true;
        };
        var changed = false;
        for (labels.items) |*label| {
            if (label.resource.notifyFileDecorationsChanges(resource, decoration)) changed = true;
        }
        return changed;
    }

    pub fn renderGroup(self: *MultiEditorTabsControl, pane: *GroupView, doc: *ui.Document, services: anytype, active_group: bool, cell_borders: bool) !void {
        if (pane.isEmpty()) {
            clearDom(pane.tabStrip());
            return;
        }
        try redraw(pane.tabStrip(), doc, .{
            .input = self,
            .configuration = services.configuration,
            .workspace = services.workspace,
            .theme_service = services.theme_service.*,
            .palette = services.palette.*,
            .group_active = active_group,
            .hovered_tab = if (self.hovered_pane == pane) self.hovered_tab else null,
            .toolbar_hovered = if (self.hovered_pane == pane) self.hovered_toolbar else null,
            .drop_index = if (services.drop_target.drag_tab_drop) |drop| (if (drop.pane == pane) drop.index else null) else null,
            .cell_borders = cell_borders,
        });
    }

    pub fn paneLifecycle(self: *MultiEditorTabsControl) GroupView.PaneLifecycle.Tabs {
        return .{ .context = self, .closed = handleClosedEditor };
    }

    /// handleClosedEditors: the terminal retains the hovered tab by identity
    /// and stores the context menu selection until the popup is dismissed.
    fn handleClosedEditor(context: *anyopaque, tab: *Tab) void {
        const self: *MultiEditorTabsControl = @ptrCast(@alignCast(context));
        self.menus.invalidateTab(tab);
        if (self.hovered_tab == tab) self.clearHover();
        self.menus.groups.part.requestUpdate();
    }

    pub fn clearHover(self: *MultiEditorTabsControl) void {
        self.hovered_pane = null;
        self.hovered_tab = null;
        self.hovered_toolbar = null;
    }

    fn groupFor(self: *MultiEditorTabsControl, root: *ui.Node) ?*GroupView {
        const part = self.menus.groups.part;
        if (part.modal.view) |pane| if (pane.tab_dom_root == root) return pane;
        for (part.group_views.items) |pane| if (pane.tab_dom_root == root) return pane;
        return null;
    }

    fn onMouseLeave(context: ?*anyopaque, event: *ui.MouseEvent) void {
        const self: *MultiEditorTabsControl = @ptrCast(@alignCast(context.?));
        if (self.groupFor(event.current_target.?) == self.hovered_pane) self.clearHover();
    }

    fn onMouseMove(context: ?*anyopaque, event: *ui.MouseEvent) void {
        const self: *MultiEditorTabsControl = @ptrCast(@alignCast(context.?));
        const pane = self.groupFor(event.current_target.?) orelse return;
        self.clearHover();
        self.hovered_pane = pane;
        const target = targetOf(event.current_target.?, event.target) orelse return;
        switch (target) {
            .tab => |tab| self.hovered_tab = pane.tabAtIndex(pane.allocator, tab.index),
            .toolbar, .dropdown => |slot| if (slot < pane.toolbar_hits.items.len) {
                self.hovered_toolbar = pane.toolbar_hits.items[slot].id;
            },
            else => {},
        }
    }

    fn onMouseUp(context: ?*anyopaque, event: *ui.MouseEvent) void {
        if (event.button != .left or event.mods.shift or event.mods.ctrl) return;
        const self: *MultiEditorTabsControl = @ptrCast(@alignCast(context.?));
        const pane = self.groupFor(event.current_target.?) orelse return;
        const target = targetOf(event.current_target.?, event.target) orelse return;
        if (target != .tab or target.tab.close) return;
        target.tab.node.blur();
        if (pane.group.model.selection.items.len <= 1) return;
        if (pane.activeTab()) |active| pane.group.model.setSelection(active.input, &.{}) catch {};
    }

    fn onMouseDown(context: ?*anyopaque, event: *ui.MouseEvent) void {
        const self: *MultiEditorTabsControl = @ptrCast(@alignCast(context.?));
        const pane = self.groupFor(event.current_target.?) orelse return;
        const target = targetOf(event.current_target.?, event.target) orelse return;
        event.preventDefault();
        event.stopPropagation();
        self.layout.focusPart(.editor);
        self.menus.groups.part.service.activateGroup(pane.group);
        if (event.button == .left and !event.mods.shift and !event.mods.ctrl and self.doubleClick(pane, event)) return;

        const menu = self.menus.context_menu.interface();
        switch (target) {
            .dropdown => |slot| {
                if (event.button != .left or slot >= pane.toolbar_hits.items.len) return;
                const tab = pane.activeTab() orelse return;
                const dropdown = tab.title_dropdown orelse return;
                if (!std.mem.eql(u8, dropdown.action_id, pane.toolbar_hits.items[slot].id)) return;
                dropdown.show(dropdown.context, pane.group.id, menu, .mouse(event)) catch |err| self.reportTitleActionError(err);
            },
            .toolbar => |slot| {
                if (event.button != .left or slot >= pane.toolbar_hits.items.len) return;
                const action = pane.toolbar_hits.items[slot];
                if (!action.enabled) return;
                pane.title_control.runAction(action, menu, .mouse(event), event.mods.alt or event.mods.shift) catch |err| self.reportTitleActionError(err);
                if (self.menus.context_menu.current == null) self.layout.focusPart(.editor);
                self.menus.groups.part.requestUpdate();
            },
            .overflow => if (event.button == .left) {
                _ = self.menus.showOverflowMenu(pane, .mouse(event)) catch false;
            },
            .tab => |hit| {
                const tab = pane.tabAtIndex(pane.allocator, hit.index) orelse return;
                if (event.button == .right or (event.button == .left and @import("builtin").os.tag == .macos and event.mods.ctrl)) {
                    self.menus.onTabContextMenu(pane, tab, .mouse(event)) catch {};
                    return;
                }
                if (event.button == .middle or (event.button == .left and hit.close)) {
                    self.menus.groups.closeEditor(pane, tab) catch {};
                    return;
                }
                if (event.button != .left) return;
                const rect = hit.node.boundingRect();
                self.selectTab(pane, tab, hit.index, event.mods) catch return;
                if (!event.mods.shift and !event.mods.ctrl) self.drop.last_click.* = .{
                    .pane = pane,
                    .tab = tab,
                    .at_ms = time.milliTimestamp(self.io),
                    .x = event.x,
                    .y = event.y,
                    .start = rect.x.snap(),
                    .end = rect.right().snap(),
                };
                self.arm(pane, tab, event);
            },
            .strip => if (event.button == .left) {
                self.drop.last_click.* = null;
                self.arm(pane, null, event);
            },
        }
    }

    fn reportTitleActionError(self: *MultiEditorTabsControl, err: anyerror) void {
        var buffer: [256]u8 = undefined;
        const message = std.fmt.bufPrint(&buffer, "Editor title action failed: {s}", .{@errorName(err)}) catch return;
        self.statusbar.showHint(message);
    }

    fn selectTab(self: *MultiEditorTabsControl, pane: *GroupView, tab: *Tab, index: usize, mods: ui.Modifiers) !void {
        const EditorInput = @import("../../../common/editor/editorInput.zig").EditorInput;
        const model = &pane.group.model;
        const selection = try model.selectedEditors(pane.allocator);
        defer pane.allocator.free(selection);
        var inactive: std.ArrayList(*EditorInput) = .empty;
        defer inactive.deinit(pane.allocator);
        const clicked_selected = model.isSelected(.{ .editor = tab.input });
        const toggle = @import("builtin").os.tag != .macos and mods.ctrl;
        const last = &pane.title_control.last_single_select_selected_editor;
        if (mods.shift) {
            if (last.* == null or !model.isSelected(.{ .editor = last.*.? })) {
                last.* = model.activeEditor() orelse tab.input;
            }
            const anchor = last.*.?;
            const start = model.indexOf(.{ .input = anchor }) orelse index;
            try inactive.appendSlice(pane.allocator, selection);
            // Remove the contiguous selection on the opposite side of the anchor.
            var adjacent = start;
            while (true) {
                if (start < index) {
                    if (adjacent == 0) break;
                    adjacent -= 1;
                } else {
                    adjacent += 1;
                }
                const candidate = model.getEditorByIndex(adjacent) orelse break;
                const found = std.mem.indexOfScalar(*EditorInput, inactive.items, candidate) orelse break;
                _ = inactive.orderedRemove(found);
            }
            for (@min(start, index)..@max(start, index) + 1) |i| {
                if (model.getEditorByIndex(i)) |candidate| try inactive.append(pane.allocator, candidate);
            }
        } else if (toggle and clicked_selected and selection.len > 1) {
            for (selection) |candidate| {
                if (candidate != tab.input) try inactive.append(pane.allocator, candidate);
            }
            const active = model.activeEditor() orelse tab.input;
            try model.setSelection(if (active == tab.input) inactive.items[0] else active, inactive.items);
            pane.syncActivePane();
            return;
        } else {
            if (toggle or clicked_selected) try inactive.appendSlice(pane.allocator, selection);
            if (toggle) last.* = tab.input;
        }
        try self.menus.groups.activateIndex(index);
        try model.setSelection(tab.input, inactive.items);
    }

    fn arm(self: *MultiEditorTabsControl, pane: *GroupView, tab: ?*Tab, event: *ui.MouseEvent) void {
        // The drag session outlives this dispatch and the next redraw can
        // replace the source element. Keep only the pointer sample.
        var sample = event.*;
        sample.target = null;
        sample.current_target = null;
        self.drop.arm(self.drop.context, pane, tab, sample);
    }

    fn doubleClick(self: *MultiEditorTabsControl, pane: *GroupView, event: *ui.MouseEvent) bool {
        const previous = self.drop.last_click.* orelse return false;
        if (previous.pane != pane or event.y != previous.y or event.x < previous.start or event.x >= previous.end or
            time.milliTimestamp(self.io) - previous.at_ms > 800 or pane.indexOfTab(previous.tab) == null) return false;
        self.drop.last_click.* = null;
        if (pane.group.model.isPinned(.{ .editor = previous.tab.input })) {
            self.menus.groups.part.toggleExpandGroup(pane);
        } else {
            _ = pane.group.model.pin(previous.tab.input) catch {};
        }
        self.menus.groups.part.requestUpdate();
        return true;
    }

    // Terminals expose key-down only. VS Code handles navigation on key-up.
    fn onKeyDown(context: ?*anyopaque, event: *ui.KeyEvent) void {
        const self: *MultiEditorTabsControl = @ptrCast(@alignCast(context.?));
        const pane = self.groupFor(event.current_target.?) orelse return;
        const target = targetOf(event.current_target.?, event.target) orelse return;
        if (target != .tab or event.mods.ctrl or event.mods.alt) return;
        const hit = target.tab;
        if (event.key == .f10 and event.mods.shift) {
            const tab = pane.tabAtIndex(pane.allocator, hit.index) orelse return;
            self.menus.onTabContextMenu(pane, tab, .rect(hit.node.boundingRect(), false)) catch {};
        } else {
            if (event.mods.shift) return;
            const index = switch (event.key) {
                .left, .up => if (hit.index > 0) hit.index - 1 else return,
                .right, .down => hit.index + 1,
                .home => 0,
                .end => pane.tabs.items.len -| 1,
                .enter => hit.index,
                .char => |ch| if (ch == ' ') hit.index else return,
                else => return,
            };
            if (index >= pane.tabs.items.len) return;
            self.menus.groups.part.service.activateGroup(pane.group);
            self.menus.groups.activateIndex(index) catch return;
            if (event.key == .enter or event.key == .char) {
                hit.node.blur();
                self.layout.focusPart(.editor);
            } else focusTab(event.current_target.?, index);
        }
        event.preventDefault();
        event.stopPropagation();
    }

    fn focusTab(root: *ui.Node, index: usize) void {
        var child = root.firstChild();
        while (child) |node| : (child = node.nextSibling()) {
            const value = node.getAttribute("data-tab") orelse continue;
            if ((std.fmt.parseInt(usize, value, 10) catch continue) == index) {
                _ = node.focus();
                return;
            }
        }
    }
};

pub const RedrawOptions = struct {
    input: ?*MultiEditorTabsControl = null,
    configuration: ?config_mod.IConfigurationService,
    workspace: *const Workspace,
    theme_service: ?*ThemeService,
    palette: ?*const theme_colors_mod.ThemeColors,
    group_active: bool,
    hovered_tab: ?*Tab,
    toolbar_hovered: ?[]const u8 = null,
    drop_index: ?usize,
    cell_borders: bool,
};

fn stringSetting(configuration: ?config_mod.IConfigurationService, key: []const u8, fallback: []const u8) []const u8 {
    const service = configuration orelse return fallback;
    const value = service.getValue(key) orelse return fallback;
    return if (value.* == .string) value.string else fallback;
}

pub fn tabSizing(config: ?config_mod.IConfigurationService) TabSizing {
    return std.meta.stringToEnum(TabSizing, stringSetting(config, "workbench.editor.tabSizing", "fit")) orelse .fit;
}

pub const CloseButton = struct {
    visible: bool,
    left: bool,
};

/// The `workbench.editor.tabCloseButton` option, shared by the strip and the
/// drag image so both reserve the same close cell.
pub fn closeButton(configuration: ?config_mod.IConfigurationService) CloseButton {
    const setting = stringSetting(configuration, "workbench.editor.tabCloseButton", "right");
    return .{ .visible = tabCloseButtonVisible(setting), .left = std.mem.eql(u8, setting, "left") };
}

/// Base label/icon state for one tab, shared by the strip and the drag image.
/// The caller adds the group-model state (pinned/sticky/selected) and the
/// description, which depend on the group and the label format.
pub fn baseTabInfo(tab: *const Tab, palette: ?*const theme_colors_mod.ThemeColors, icons: file_icon.FileIconThemeData, close_visible: bool) TabInfo {
    return tabInfoWithLabel(tab, palette, icons, close_visible, tab.input.getName());
}

fn tabInfoWithLabel(tab: *const Tab, palette: ?*const theme_colors_mod.ThemeColors, icons: file_icon.FileIconThemeData, close_visible: bool, name: []const u8) TabInfo {
    var info: TabInfo = .{
        .label = name,
        .dirty = tab.input.isDirty(),
        .closeable = close_visible and !tab.input.hasCapability(editor.EditorInputCapabilities.CannotClose),
    };
    if (tab.input.getIcon()) |icon| {
        info.icon_text = resolvedIconText(palette, icon);
        info.icon_fg = if (tab.text_editor_header != null)
            if (palette) |colors| colors.color("tab.activeForeground", .{ 110, 164, 118 }) else .{ .r = 110, .g = 164, .b = 118 }
        else if (palette) |colors| colors.color("icon.foreground", .{ 197, 197, 197 }) else .{ .r = 197, .g = 197, .b = 197 };
    } else if (tab.markdown_panel != null) {
        // Upstream's webview tab uses the markdown preview icon asset.
        info.icon_text = resolvedIconText(palette, icon_presentation.codicon(codicons.Codicon.openPreview, "◫"));
        info.icon_fg = if (palette) |colors| colors.color("tab.activeForeground", .{ 204, 204, 204 }) else .{ .r = 204, .g = 204, .b = 204 };
    } else if (tab.terminal_control != null) {
        info.icon_text = resolvedIconText(palette, icon_presentation.codicon(codicons.Codicon.terminal, "❯"));
        info.icon_fg = .{ .r = 204, .g = 204, .b = 204 };
    } else if (tab.editor.path.len > 0) {
        info.icon = icons.forFile(std.fs.path.basename(tab.editor.path), tab.editor.languageId());
    }
    return info;
}

/// The themed strip background (upstream `editorGroupHeader.tabsBackground`).
pub fn stripBackground(palette: ?*const theme_colors_mod.ThemeColors) ui.Style {
    if (palette) |colors| return .{
        .color = colors.color("tab.inactiveForeground", .{ 190, 190, 190 }),
        .background = colors.color("editorGroupHeader.tabsBackground", .{ 37, 37, 38 }),
    };
    return base_strip_background;
}

/// Builds the tab strip row as nodes under a retained container. Coordinates
/// are cells relative to `root`; `x`/`y` are the absolute viewport origin used
/// for the hit rectangles the host routes mouse events with.
pub const TabDom = struct {
    doc: *ui.Document,
    root: *ui.Node,
    x: usize,
    y: usize,
    /// Visible strip size in cells, clamped to the document viewport.
    width: usize,
    height: usize,
    origin: usize = 0,

    /// Position children relative to the action they belong to. The row
    /// layout still measures all columns from the start of the strip.
    fn item(self: *TabDom, start: usize, width: usize, role: []const u8) !TabDom {
        const node = try self.doc.createElement(.div);
        _ = try self.root.appendChild(node);
        try node.setAttribute("role", role);
        try node.setStyle(.{
            .position = .absolute,
            .left = .{ .cells = @floatFromInt(start - self.origin) },
            .top = .{ .cells = 0 },
            .width = .{ .cells = @floatFromInt(width) },
            .height = .{ .cells = 1 },
            .overflow = .hidden,
            .pointer = .pointer,
        });
        var child = self.*;
        child.root = node;
        child.origin = start;
        return child;
    }

    pub fn init(doc: *ui.Document, root: *ui.Node, x: usize, y: usize, width: usize, height: usize) TabDom {
        const cols = if (x >= doc.cols) 0 else @min(width, doc.cols - x);
        const rows = if (y >= doc.rows) 0 else @min(height, doc.rows - y);
        return .{ .doc = doc, .root = root, .x = x, .y = y, .width = cols, .height = rows };
    }

    /// One row background fill; `fillRect`'s cell equivalent.
    fn fill(self: *TabDom, col: usize, width: usize, paint: ui.Style) !void {
        if (self.height == 0 or col >= self.width) return;
        const visible = @min(width, self.width - col);
        if (visible == 0) return;
        const node = try self.doc.createElement(.div);
        try node.setStyle(.{
            .position = .absolute,
            .left = .{ .cells = @floatFromInt(col - self.origin) },
            .top = .{ .cells = 0 },
            .width = .{ .cells = @floatFromInt(visible) },
            .height = .{ .cells = 1 },
            .overflow = .hidden,
            .background = paint.background,
            .color = paint.color,
            .bold = paint.bold,
            .italic = paint.italic,
            .underline = paint.underline,
            .strikethrough = paint.strikethrough,
            .dim = paint.dim,
            .reverse = paint.reverse,
        });
        _ = try self.root.appendChild(node);
    }

    /// One glyph at `col`; `grid.putCodepoint`'s cell equivalent.
    fn glyph(self: *TabDom, col: usize, codepoint: u21, paint: ui.Style) !void {
        if (self.height == 0 or col >= self.width) return;
        var buffer: [4]u8 = undefined;
        const length = std.unicode.utf8Encode(codepoint, &buffer) catch return;
        try self.glyphText(col, buffer[0..length], paint);
    }

    fn glyphText(self: *TabDom, col: usize, value: []const u8, paint: ui.Style) !void {
        if (value.len == 0 or self.height == 0 or col >= self.width) return;
        const span = try self.doc.createElement(.span);
        try span.setStyle(.{
            .position = .absolute,
            .left = .{ .cells = @floatFromInt(col - self.origin) },
            .top = .{ .cells = 0 },
            .height = .{ .cells = 1 },
            .white_space = .nowrap,
            .overflow = .hidden,
            .pointer_events = .none,
        });
        const text = try self.doc.createText(value);
        try text.setStyle(textPaint(paint));
        _ = try span.appendChild(text);
        _ = try self.root.appendChild(span);
    }

    /// Renders a mapped Codicon/fallback glyph as a crisp 2x Retina SVG in GUI
    /// mode (centered in `width_cells`), falling back to `label` in TUI mode.
    fn iconCell(self: *TabDom, col: usize, width_cells: usize, text: []const u8, svg_hint: ?[]const u8, paint: ui.Style, icon_px: f32) !void {
        if (self.height == 0 or col >= self.width or width_cells == 0) return;
        if (self.doc.viewport.mode == .gui) {
            const candidate = svg_hint orelse text;
            if (ui.Icon.canRenderSvg(self.doc, candidate)) {
                const holder = try self.doc.createElement(.span);
                try holder.setStyle(.{
                    .position = .absolute,
                    .left = .{ .cells = @floatFromInt(col - self.origin) },
                    .top = .{ .cells = 0 },
                    .width = .{ .cells = @floatFromInt(@min(width_cells, self.width - col)) },
                    .height = .{ .percent = 100 },
                    .display = .flex,
                    .align_items = .center,
                    .justify_content = .center,
                    .pointer_events = .none,
                });
                _ = try ui.Icon.appendSvg(holder, candidate, paint.color, icon_px);
                _ = try self.root.appendChild(holder);
                return;
            }
        }
        _ = try self.label(col, text, width_cells, paint);
    }

    /// One inline label line clipped at `max_cells`; returns the cells the
    /// text occupies, like the cell painter's `drawLabel`. The shared text
    /// ellipsis draws the trailing marker; a one-cell line clips its grapheme.
    fn label(self: *TabDom, col: usize, value: []const u8, max_cells: usize, paint: ui.Style) !usize {
        const limit = @min(max_cells, self.width -| col);
        const width = textWidth(value);
        if (value.len > 0 and limit > 0 and self.height > 0 and col < self.width) {
            const span = try self.doc.createElement(.span);
            try span.setStyle(.{
                .position = .absolute,
                .left = .{ .cells = @floatFromInt(col - self.origin) },
                .top = .{ .cells = 0 },
                .width = .{ .cells = @floatFromInt(limit) },
                .height = .{ .cells = 1 },
                .white_space = .pre,
                .overflow = .hidden,
                .text_overflow = .ellipsis,
                .color = paint.color,
                .background = paint.background,
                .bold = paint.bold,
                .italic = paint.italic,
                .underline = paint.underline,
                .strikethrough = paint.strikethrough,
                .dim = paint.dim,
                .reverse = paint.reverse,
            });
            _ = try span.appendChild(try self.doc.createText(value));
            _ = try self.root.appendChild(span);
        }
        return @min(width, limit);
    }

    /// The active tab's top border: a one-row node with a protocol top stroke.
    fn borderTop(self: *TabDom, col: usize, width: usize, color: ui.Color) !void {
        if (self.height == 0 or col >= self.width) return;
        const visible = @min(width, self.width - col);
        if (visible == 0) return;
        const stroke: f32 = if (self.doc.viewport.mode == .gui) 1.0 else @floatCast(border_stroke_cells);
        const node = try self.doc.createElement(.div);
        try node.setStyle(.{
            .position = .absolute,
            .left = .{ .cells = @floatFromInt(col - self.origin) },
            .top = .{ .cells = 0 },
            .width = .{ .cells = @floatFromInt(visible) },
            .height = .{ .cells = 1 },
            .border = .{ .top = stroke },
            .border_style = .single,
            .border_color = color,
        });
        _ = try self.root.appendChild(node);
    }

    /// The drop insertion boundary: a one-cell node whose left or right
    /// border marks upstream's `drop-target-left`/`right`.
    fn borderSegment(self: *TabDom, col: usize, edge: DropEdge, color: ui.Color) !void {
        if (self.height == 0 or col >= self.width) return;
        const stroke: f32 = if (self.doc.viewport.mode == .gui) 2.0 else @floatCast(border_stroke_cells);
        const node = try self.doc.createElement(.div);
        try node.setStyle(.{
            .position = .absolute,
            .left = .{ .cells = @floatFromInt(col - self.origin) },
            .top = .{ .cells = 0 },
            .width = .{ .cells = 1 },
            .height = .{ .cells = 1 },
            .pointer_events = .none,
            .border = if (edge == .left)
                .{ .left = stroke }
            else
                .{ .right = stroke },
            .border_style = .single,
            .border_color = color,
        });
        _ = try self.root.appendChild(node);
    }

    /// The cell-border writer caps a stroke at 64/256 cells; the old direct
    /// painter used 96/256 (about two thirds of a cell), so ask for that
    /// width and let the writer clamp it.
    const border_stroke_cells: f64 = 6;

    fn drawDropIndicator(
        self: *TabDom,
        layout_cols: usize,
        hits: []const Hit,
        drop_index: usize,
        style: ui.Style,
        cell_borders: bool,
    ) !void {
        if (hits.len == 0 or layout_cols == 0) return;
        const strip_end = self.x + layout_cols;
        const boundary = dropBoundary(hits, drop_index) orelse return;
        if (boundary.cell < self.x or boundary.cell >= strip_end) return;

        if (cell_borders) {
            try self.borderSegment(boundary.cell - self.x, boundary.edge, style.color orelse .{ .r = 245, .g = 245, .b = 245 });
            return;
        }

        // Without the cell-border protocol a one-eighth block stands in for the
        // browser's 2px line. Between tabs it replaces the tab's leading padding;
        // at the end it uses the free cell after the last tab when there is one.
        var cell = boundary.cell;
        if (boundary.edge == .right and boundary.free_cell < strip_end) {
            cell = boundary.free_cell;
        }
        if (cell < self.x or cell >= strip_end) return;
        try self.glyph(cell - self.x, 0x258F, .{ .color = style.color });
    }

    /// Builds the strip under `root` and fills `hits` with the visible tab
    /// rectangles. `active` is an index into `tabs`; when it does not fit, the
    /// strip scrolls so the active tab is visible on the right.
    pub fn drawDom(
        self: *TabDom,
        tabs: []const TabInfo,
        active: usize,
        allocator: std.mem.Allocator,
        hits: *std.ArrayList(Hit),
        options: DrawOptions,
        palette: ?*const theme_colors_mod.ThemeColors,
    ) !void {
        hits.clearRetainingCapacity();
        if (options.toolbar_hits) |toolbar_hits| toolbar_hits.clearRetainingCapacity();
        if (self.height == 0 or self.width == 0) return;

        const cols = self.width;
        var active_style = base_active_style;
        var inactive_group_active_style = base_inactive_group_active_style;
        var inactive_style = base_inactive_style;
        var hover_style = base_hover_style;
        var unfocused_hover_style = base_unfocused_hover_style;
        var separator_style = base_separator_style;
        var last_pinned_style = base_last_pinned_style;
        var active_top_color: ?ui.Color = null;
        var active_bottom_color: ?ui.Color = null;
        var tabs_border_color: ui.Color = .{ .r = 43, .g = 43, .b = 43 };
        var tab_border_color: ui.Color = .{ .r = 43, .g = 43, .b = 43 };
        var dirty_style = base_dirty_style;
        var title_action_style = base_title_action_style;
        var title_action_hover_style = base_title_action_hover_style;
        var title_action_active_style = base_title_action_active_style;
        var drop_style = base_drop_style;
        var description_color: ui.Color = .{ .r = 150, .g = 150, .b = 150 };
        if (palette) |colors| {
            active_style = .{
                .color = colors.color("tab.activeForeground", .{ 245, 245, 245 }),
                .background = colors.color("tab.activeBackground", .{ 30, 30, 30 }),
                .bold = true,
            };
            inactive_group_active_style = .{
                .color = colors.color("tab.unfocusedActiveForeground", .{ 205, 205, 205 }),
                .background = colors.color("tab.unfocusedActiveBackground", .{ 45, 45, 45 }),
            };
            inactive_style = .{
                .color = colors.color("tab.inactiveForeground", .{ 150, 150, 150 }),
                .background = colors.color("tab.inactiveBackground", .{ 37, 37, 38 }),
            };
            hover_style = .{
                .color = colors.color("tab.hoverForeground", .{ 235, 235, 235 }),
                .background = colors.color("tab.hoverBackground", .{ 31, 31, 31 }),
            };
            unfocused_hover_style = .{
                .color = colors.color("tab.unfocusedHoverForeground", .{ 205, 205, 205 }),
                .background = colors.color("tab.unfocusedHoverBackground", .{ 45, 45, 45 }),
            };
            separator_style = .{
                .color = colors.color("tab.border", .{ 37, 37, 38 }),
                .background = colors.color("editorGroupHeader.tabsBackground", .{ 37, 37, 38 }),
            };
            last_pinned_style = .{
                .color = colors.color("tab.lastPinnedBorder", .{ 204, 195, 195 }),
                .background = colors.color("editorGroupHeader.tabsBackground", .{ 37, 37, 38 }),
            };
            const top_id = if (options.group_active) "tab.activeBorderTop" else "tab.unfocusedActiveBorderTop";
            if (colors.rawColor(top_id)) |raw| {
                if (raw.a > 0.001) active_top_color = colors.compositeColor(raw);
            }
            const bottom_id = if (options.group_active) "tab.activeBorder" else "tab.unfocusedActiveBorder";
            if (colors.rawColor(bottom_id)) |raw| {
                if (raw.a > 0.001) active_bottom_color = colors.compositeColor(raw);
            }
            tab_border_color = colors.color("tab.border", .{ 43, 43, 43 });
            tabs_border_color = colors.colorOr("editorGroupHeader.tabsBorder", tab_border_color);
            dirty_style = .{
                .color = colors.color("gitDecoration.modifiedResourceForeground", .{ 230, 170, 70 }),
                .bold = true,
            };
            title_action_style = .{
                .color = colors.color("tab.inactiveForeground", .{ 150, 150, 150 }),
                .background = colors.color("editorGroupHeader.tabsBackground", .{ 37, 37, 38 }),
            };
            title_action_hover_style = .{
                .color = colors.color("tab.activeForeground", .{ 235, 235, 235 }),
                .background = colors.color("toolbar.hoverBackground", .{ 55, 55, 58 }),
            };
            title_action_active_style = .{
                .color = colors.color("tab.activeForeground", .{ 255, 255, 255 }),
                .background = colors.color("toolbar.activeBackground", .{ 75, 75, 78 }),
            };
            drop_style = .{
                .color = colors.color("tab.dragAndDropBorder", .{ 245, 245, 245 }),
            };
            description_color = colors.color("descriptionForeground", .{ 150, 150, 150 });
        }
        if (tabs.len == 0) return;

        const primary_actions = options.primary_actions;
        var primary_count: usize = 0;
        var primary_width: usize = 0;
        for (primary_actions) |action| if (title_control.EditorTitleControl.actionVisible(action)) {
            primary_count += 1;
            primary_width += if (options.hasDropdown(action.id())) @as(usize, 5) else 3;
        };
        // The tab label can truncate. Its file icon, close button and the
        // editor actions retain their boxes on either side of that text.
        const reserved_tab_width = if (active < tabs.len)
            @max(5, iconSpace(tabs[active]) + closeWidth(tabs[active]) + 2)
        else
            5;
        const available = cols -| reserved_tab_width;
        const show_overflow = available >= 3 and (options.has_secondary or primary_width > available);
        var action_width: usize = if (show_overflow) 3 else 0;
        var visible_primary: usize = 0;
        for (primary_actions) |action| {
            if (!title_control.EditorTitleControl.actionVisible(action)) continue;
            const width: usize = if (options.hasDropdown(action.id())) 5 else 3;
            if (action_width + width > available) break;
            action_width += width;
            visible_primary += 1;
        }
        const layout_cols = cols -| action_width;
        const widths = try self.doc.allocator.alloc(usize, tabs.len);
        defer self.doc.allocator.free(widths);
        for (tabs, 0..) |tab, index| {
            const sizing = if (action_width > 0 and index == active and options.tab_sizing != .fixed) .shrink else options.tab_sizing;
            widths[index] = tabWidth(tab, layout_cols, sizing, tabs.len);
        }

        // Find the first tab to paint. Start at zero unless the active tab would
        // be clipped, in which case walk backwards until it fits.
        var first: usize = 0;
        if (active < tabs.len) {
            first = revealFirst(tabs.len, widths, active, layout_cols);
        }
        if (first > 0) {
            // Reserve the leading ellipsis and re-walk with the reduced width.
            const reduced = layout_cols -| 2;
            if (active < tabs.len) first = revealFirst(tabs.len, widths, active, reduced);
            var more = try self.item(0, @min(2, layout_cols), "button");
            try more.root.setAttribute("data-overflow", "");
            try more.root.setAttribute("aria-label", "Show Opened Editors");
            try more.glyph(0, 0x2026, separator_style);
        }

        const is_gui = self.doc.viewport.mode == .gui;
        if (is_gui) {
            // Upstream `.tabs-and-actions-container`: 1px bottom border across
            // the full tab strip (`editorGroupHeader.tabsBorder`).
            var strip_style = self.root.style();
            strip_style.border = .{ .bottom = 1 };
            strip_style.border_style = .single;
            strip_style.border_color = tabs_border_color;
            try self.root.setStyle(strip_style);
        }

        var col: usize = if (first > 0) 2 else 0;
        var index = first;
        while (index < tabs.len and col < layout_cols) : (index += 1) {
            if (index > first and !is_gui) {
                if (col >= layout_cols) break;
                const separator = if (index > 0 and tabs[index - 1].pinned and !tabs[index].pinned)
                    last_pinned_style
                else
                    separator_style;
                try self.fill(col, 1, separator);
                col += 1;
                if (col >= layout_cols) break;
            }

            const tab = tabs[index];
            const tab_width = @min(widths[index], layout_cols - col);
            if (tab_width < 2) break;

            const is_active = index == active;
            const hovered = options.hovered == index;
            const paint: ui.Style = if (is_active)
                (if (options.group_active) active_style else inactive_group_active_style)
            else if (hovered)
                (if (options.group_active) hover_style else unfocused_hover_style)
            else if (tab.selected)
                (if (palette) |colors| ui.Style{
                    .color = colors.color("tab.selectedForeground", .{ 245, 245, 245 }),
                    .background = colors.color("tab.selectedBackground", .{ 55, 55, 61 }),
                } else ui.Style{
                    .color = .{ .r = 245, .g = 245, .b = 245 },
                    .background = .{ .r = 55, .g = 55, .b = 61 },
                })
            else
                inactive_style;
            var tab_view = try self.item(col, tab_width, "tab");
            var index_buf: [32]u8 = undefined;
            try tab_view.root.setAttribute("data-tab", try std.fmt.bufPrint(&index_buf, "{d}", .{index}));
            try tab_view.root.setAttribute("aria-selected", if (is_active or tab.selected) "true" else "false");
            try tab_view.root.setAttribute("aria-label", tab.label);
            if (tab.decoration.tooltip) |tooltip| try tab_view.root.setAttribute("title", tooltip);
            tab_view.root.setFocusable(true);
            try tab_view.root.setTabIndex(if (is_active) 0 else -1);
            try tab_view.fill(col, tab_width, paint);
            if (is_gui) {
                // Upstream `multieditortabscontrol.css`: each tab has a 1px right
                // border (`tab.border` or `tab.lastPinnedBorder`), inactive tabs
                // keep the bottom hairline while the active tab connects cleanly
                // to the editor/breadcrumbs below (plus optional `tab.activeBorderTop`
                // / `tab.activeBorder`).
                const is_last_pinned = tab.pinned and index + 1 < tabs.len and !tabs[index + 1].pinned;
                const right_color = if (is_last_pinned) (last_pinned_style.color orelse tab_border_color) else tab_border_color;
                const tab_border_node = try self.doc.createElement(.div);
                try tab_border_node.setStyle(.{
                    .position = .absolute,
                    .left = .{ .cells = 0 },
                    .top = .{ .cells = 0 },
                    .width = .{ .percent = 100 },
                    .height = .{ .percent = 100 },
                    .pointer_events = .none,
                    .border = .{
                        .right = 1,
                        .bottom = if (!is_active) 1 else null,
                    },
                    .border_style = .single,
                    .border_color = right_color,
                });
                _ = try tab_view.root.appendChild(tab_border_node);
                if (is_active) {
                    if (active_top_color) |border_color| try tab_view.borderTop(col, tab_width, border_color);
                    if (active_bottom_color) |border_color| {
                        const bottom_node = try self.doc.createElement(.div);
                        try bottom_node.setStyle(.{
                            .position = .absolute,
                            .left = .{ .cells = 0 },
                            .top = .{ .cells = 0 },
                            .width = .{ .percent = 100 },
                            .height = .{ .percent = 100 },
                            .pointer_events = .none,
                            .border = .{ .bottom = 1 },
                            .border_style = .single,
                            .border_color = border_color,
                        });
                        _ = try tab_view.root.appendChild(bottom_node);
                    }
                }
            } else if (is_active and options.cell_borders) {
                if (active_top_color) |border_color| try tab_view.borderTop(col, tab_width, border_color);
            }

            var cursor = col + 1 + (if (options.close_button_left) closeWidth(tab) else 0);

            // Explorer file icon or resolved theme icon, then a gap.
            if (cursor + iconSpace(tab) <= col + tab_width -| (if (options.close_button_left) 0 else closeWidth(tab))) {
                if (tab.icon_text) |text| {
                    const cells = textWidth(text);
                    try tab_view.iconCell(cursor, @max(cells, 1), text, null, .{
                        .color = tab.icon_fg orelse .{ .r = 204, .g = 204, .b = 204 },
                        .background = paint.background,
                    }, 14);
                    cursor += cells;
                    try tab_view.glyph(cursor, ' ', paint);
                    cursor += 1;
                } else if (tab.icon) |icon| {
                    var icon_buf: [4]u8 = undefined;
                    const icon_len = std.unicode.utf8Encode(icon.glyph, &icon_buf) catch 0;
                    if (icon_len > 0) {
                        try tab_view.iconCell(cursor, 1, icon_buf[0..icon_len], null, .{
                            .color = icon.color,
                            .background = paint.background,
                        }, 14);
                    }
                    cursor += 1;
                    try tab_view.glyph(cursor, ' ', paint);
                    cursor += 1;
                }
            }

            const reserved_close = closeWidth(tab);
            const label_end = if (options.close_button_left)
                col + tab_width -| 1
            else
                col + tab_width -| reserved_close -| 1;
            const label_cells = label_end -| cursor;
            var label_paint = decorateLabel(paint, tab.decoration, palette);
            if (!tab.pinned) label_paint.italic = true;
            const drawn = try tab_view.label(cursor, tab.label, label_cells, label_paint);
            if (drawn == textWidth(tab.label) and tab.description.len > 0 and cursor + drawn + 1 < label_end) {
                const desc_start = cursor + drawn + 1;
                const desc_cells = label_end - desc_start;
                const desc_paint = decorateLabel(.{ .color = description_color, .background = paint.background }, tab.decoration, palette);
                _ = try tab_view.label(desc_start, tab.description, desc_cells, desc_paint);
            }

            if (reserved_close == 2 and tab_width >= 4) {
                const close_col = if (options.close_button_left) col else col + tab_width - 2;
                const show_close = tab.closeable and (is_active or hovered or tab.dirty);
                if (show_close) {
                    const close_icon = if (tab.dirty and !hovered)
                        icon_presentation.codicon(codicons.Codicon.circleFilled, "●")
                    else
                        icon_presentation.codicon(codicons.Codicon.close, "×");
                    const close_text = resolvedIconText(palette, close_icon);
                    const close_paint: ui.Style = if (tab.dirty and !hovered)
                        .{ .color = dirty_style.color, .background = paint.background, .bold = dirty_style.bold }
                    else
                        .{ .color = paint.color, .background = paint.background };
                    var close = try tab_view.item(close_col, 1, "button");
                    try close.root.setAttribute("data-close", "");
                    try close.root.setAttribute("aria-label", "Close");
                    try close.iconCell(close_col, 1, close_text, icon_presentation.codiconText(close_icon), close_paint, if (tab.dirty and !hovered) 10 else 13);
                    try hits.append(allocator, .{
                        .start = self.x + col,
                        .end = self.x + col + tab_width,
                        .index = index,
                        .close_start = self.x + close_col,
                        .close_end = self.x + close_col + 1,
                    });
                    col += tab_width;
                    continue;
                }
            }

            try hits.append(allocator, .{ .start = self.x + col, .end = self.x + col + tab_width, .index = index });
            col += tab_width;
        }

        // Upstream `updateDropFeedback`: preview the insertion boundary of a live
        // tab drag. The title action keeps its right corner.
        if (options.drop_index) |drop_index| {
            try self.drawDropIndicator(layout_cols, hits.items, drop_index, drop_style, options.cell_borders);
        }

        if (action_width > 0) {
            var slot: usize = 0;
            var start = layout_cols;
            for (primary_actions) |action| {
                if (!title_control.EditorTitleControl.actionVisible(action)) continue;
                if (slot == visible_primary) break;
                const dropdown = options.hasDropdown(action.id());
                const width: usize = if (dropdown) 5 else 3;
                const hovered = if (options.toolbar_hovered) |id| std.mem.eql(u8, id, action.id()) else false;
                var paint = if (action.checked() == true) title_action_active_style else if (hovered) title_action_hover_style else title_action_style;
                if (!action.enabled()) paint.color = inactive_style.color;
                var control = try self.item(start, width, "button");
                try control.root.setAttribute("aria-label", action.label());
                if (!action.enabled()) {
                    try control.root.setAttribute("aria-disabled", "true");
                    var style = control.root.style();
                    style.pointer = .default;
                    try control.root.setStyle(style);
                }
                var slot_buf: [32]u8 = undefined;
                try control.root.setAttribute("data-toolbar", try std.fmt.bufPrint(&slot_buf, "{d}", .{slot}));
                try control.fill(start, width, paint);
                const action_icon = title_control.EditorTitleControl.glyphIcon(action);
                const action_text = if (palette) |colors| colors.icon(action_icon) else action_icon.fallback;
                try control.iconCell(start + 1, 2, action_text, icon_presentation.codiconText(action_icon), paint, 15);
                if (dropdown) {
                    var arrow = try control.item(start + 3, 2, "button");
                    try arrow.root.setAttribute("data-dropdown", try std.fmt.bufPrint(&slot_buf, "{d}", .{slot}));
                    const chevron_icon = icon_presentation.codicon(codicons.Codicon.chevronDown, "⌄");
                    const chevron = resolvedIconText(palette, chevron_icon);
                    try arrow.iconCell(start + 4, 1, chevron, icon_presentation.codiconText(chevron_icon), paint, 12);
                }
                if (options.toolbar_hits) |toolbar_hits| try toolbar_hits.append(allocator, .{
                    .start = self.x + start,
                    .end = self.x + start + width,
                    .id = action.id(),
                    .enabled = action.enabled(),
                    .dropdown_start = if (dropdown) self.x + start + 3 else null,
                });
                start += width;
                slot += 1;
            }
            if (show_overflow) {
                const hovered = if (options.toolbar_hovered) |id| std.mem.eql(u8, id, title_control.overflow_id) else false;
                const paint = if (hovered) title_action_hover_style else title_action_style;
                var control = try self.item(start, 3, "button");
                var slot_buf: [32]u8 = undefined;
                try control.root.setAttribute("data-toolbar", try std.fmt.bufPrint(&slot_buf, "{d}", .{slot}));
                try control.fill(start, 3, paint);
                try control.iconCell(start + 1, 1, "\u{2026}", "\u{ea7c}", paint, 14);
                if (options.toolbar_hits) |toolbar_hits| try toolbar_hits.append(allocator, .{ .start = self.x + start, .end = self.x + start + 3, .id = title_control.overflow_id, .enabled = true, .include_navigation = visible_primary < primary_count });
            }
        }
    }
};

/// Upstream `.monaco-drag-image` caps the label image at 120px; the terminal
/// equivalent is this cell width (the old cell drag image used the same cap).
pub const drag_image_max_width: usize = 18;

/// Width of the label-only drag image: `min(text + 2, 18)`, like upstream
/// `applyDragImage` and the cell image it replaced.
pub fn dragImageWidth(label: []const u8) usize {
    var text_width: usize = 0;
    var offset: usize = 0;
    while (offset < label.len and text_width < drag_image_max_width) {
        const decoded = ui.dom.decodeAt(label, offset);
        text_width += ui.dom.defaultMeasureWidth(decoded.cp);
        offset += decoded.len;
    }
    return @min(text_width + 2, drag_image_max_width);
}

/// The drag image contents: either the dragged tab's row (upstream uses the
/// tab element as the drag image when sizing is not `shrink`) or a label-only
/// image (the `applyDragImage` path used for multiple selected editors).
pub const DragImage = struct {
    label: []const u8 = "",
    /// The tab's icon/label/dirty/close cells; null builds the label image.
    tab: ?TabInfo = null,
    width: usize,
    /// The dragged tab is the group's active tab.
    active: bool = true,
    close_button_left: bool = false,
};

/// Draws the one-row drag image under `root`, which the drop target already
/// positioned on the window overlay surface. This is the DOM replacement for
/// `editorTabsControl.applyDragImage` and for the captured tab row: the same
/// tab theme colors, icon, truncated label and dirty/close cell.
pub fn drawDragImage(
    doc: *ui.Document,
    root: *ui.Node,
    image: DragImage,
    palette: ?*const theme_colors_mod.ThemeColors,
    cell_borders: bool,
) !void {
    if (image.width == 0) return;
    var dom = TabDom.init(doc, root, 0, 0, image.width, 1);
    if (dom.width == 0) return;
    const width = dom.width;

    if (image.tab) |tab| {
        const paint = dragTabPaint(tab, image.active, palette);
        try dom.fill(0, width, paint);
        var cursor: usize = 1 + if (image.close_button_left) closeWidth(tab) else 0;
        if (cursor + 2 <= width -| (if (image.close_button_left) 0 else closeWidth(tab))) {
            if (tab.icon_text) |text| {
                const cells = textWidth(text);
                _ = try dom.label(cursor, text, cells, .{
                    .color = tab.icon_fg orelse .{ .r = 204, .g = 204, .b = 204 },
                    .background = paint.background,
                });
                cursor += cells;
                try dom.glyph(cursor, ' ', paint);
                cursor += 1;
            } else if (tab.icon) |icon| {
                try dom.glyph(cursor, icon.glyph, .{
                    .color = icon.color,
                    .background = paint.background,
                });
                cursor += 1;
                try dom.glyph(cursor, ' ', paint);
                cursor += 1;
            }
        }
        const reserved_close = closeWidth(tab);
        const label_end = if (image.close_button_left) width -| 1 else width -| reserved_close -| 1;
        const label_cells = label_end -| cursor;
        var label_paint = decorateLabel(paint, tab.decoration, palette);
        if (!tab.pinned) label_paint.italic = true;
        _ = try dom.label(cursor, tab.label, label_cells, label_paint);
        // The strip shows the close action on the active, hovered or dirty tab;
        // the drag image has no hover, so it mirrors the active/dirty states.
        if (reserved_close == 2 and width >= 4 and (image.active or tab.dirty)) {
            const close_col = if (image.close_button_left) 0 else width - 2;
            const close_icon = if (tab.dirty)
                icon_presentation.codicon(codicons.Codicon.circleFilled, "●")
            else
                icon_presentation.codicon(codicons.Codicon.close, "×");
            const close_text = resolvedIconText(palette, close_icon);
            const close_paint: ui.Style = if (tab.dirty)
                .{
                    .color = if (palette) |colors| colors.color("gitDecoration.modifiedResourceForeground", .{ 230, 170, 70 }) else .{ .r = 230, .g = 170, .b = 70 },
                    .background = paint.background,
                    .bold = true,
                }
            else
                .{ .color = paint.color, .background = paint.background };
            _ = try dom.label(close_col, close_text, 1, close_paint);
        }
        return;
    }

    const fg: ui.Color = if (palette) |colors| colors.color("list.activeSelectionForeground", .{ 255, 255, 255 }) else .{ .r = 255, .g = 255, .b = 255 };
    const bg: ui.Color = if (palette) |colors| colors.color("list.activeSelectionBackground", .{ 4, 57, 94 }) else .{ .r = 4, .g = 57, .b = 94 };
    const paint: ui.Style = .{ .color = fg, .background = bg };
    try dom.fill(0, width, paint);
    _ = try dom.label(1, image.label, width -| 1, paint);
    if (cell_borders) {
        // Upstream draws a 1px outline; the protocol stroke is one cell wide.
        var style = root.style();
        style.border = .all(1);
        style.border_style = .single;
        style.border_color = if (palette) |colors| colors.color("list.focusOutline", .{ 0, 127, 212 }) else ui.Color{ .r = 0, .g = 127, .b = 212 };
        try root.setStyle(style);
    }
}

fn decorateLabel(base: ui.Style, decoration: decorations.IDecorationData, palette: ?*const theme_colors_mod.ThemeColors) ui.Style {
    var paint = base;
    if (decoration.strikethrough) paint.strikethrough = true;
    if (decoration.color) |id| {
        if (palette) |colors| {
            if (colors.colorOptional(id)) |color| paint.color = color;
        } else {
            // The unthemed terminal uses the dark listErrorForeground default.
            paint.color = .{ .r = 248, .g = 128, .b = 112 };
        }
    }
    return paint;
}

/// The tab's strip colors, reduced to the states a drag image can show: the
/// dragged tab is active or an inactive selected tab. Unfocused-group hover
/// variants are irrelevant because the drag starts in the focused group.
fn dragTabPaint(tab: TabInfo, active: bool, palette: ?*const theme_colors_mod.ThemeColors) ui.Style {
    if (palette) |colors| {
        if (active) return .{
            .color = colors.color("tab.activeForeground", .{ 245, 245, 245 }),
            .background = colors.color("tab.activeBackground", .{ 30, 30, 30 }),
            .bold = true,
        };
        if (tab.selected) return .{
            .color = colors.color("tab.selectedForeground", .{ 245, 245, 245 }),
            .background = colors.color("tab.selectedBackground", .{ 55, 55, 61 }),
        };
        return .{
            .color = colors.color("tab.inactiveForeground", .{ 150, 150, 150 }),
            .background = colors.color("tab.inactiveBackground", .{ 37, 37, 38 }),
        };
    }
    if (active) return base_active_style;
    if (tab.selected) return .{
        .color = .{ .r = 245, .g = 245, .b = 245 },
        .background = .{ .r = 55, .g = 55, .b = 61 },
    };
    return base_inactive_style;
}

fn textPaint(paint: ui.Style) ui.Style {
    return .{
        .color = paint.color,
        .bold = paint.bold,
        .italic = paint.italic,
        .underline = paint.underline,
        .strikethrough = paint.strikethrough,
        .dim = paint.dim,
        .reverse = paint.reverse,
    };
}

/// Drops the strip's retained subtree and hit caches, for a group whose title
/// row is hidden or has no editors.
pub fn clearDom(pane: TabStrip) void {
    pane.toolbar_hits.clearRetainingCapacity();
    pane.hits.clearRetainingCapacity();
    if (pane.tab_dom_root.*) |root| {
        root.remove();
        pane.tab_dom_root.* = null;
    }
}

pub fn redraw(pane: TabStrip, doc: *ui.Document, options: RedrawOptions) !void {
    if (!pane.visible) {
        clearDom(pane);
        return;
    }
    const x = ui.cell.snap(pane.rect.x);
    const y = ui.cell.snap(pane.rect.y);
    const width = ui.cell.snap(pane.rect.w);
    if (y >= doc.rows or x >= doc.cols or width == 0) {
        pane.toolbar_hits.clearRetainingCapacity();
        pane.hits.clearRetainingCapacity();
        return;
    }
    var arena = std.heap.ArenaAllocator.init(pane.allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    var ordered: std.ArrayList(*Tab) = .empty;
    try pane.ordered_tabs(pane.context, scratch, &ordered);
    const close_button = stringSetting(options.configuration, "workbench.editor.tabCloseButton", "right");
    if (pane.title_control.tab_labels == null) {
        pane.title_control.tab_labels = try computeTabLabels(scratch, pane, ordered.items, options);
    }
    const labels = pane.title_control.tab_labels.?.items;
    const infos = try scratch.alloc(TabInfo, ordered.items.len);
    const icons: file_icon.FileIconThemeData = if (options.theme_service) |service| service.getFileIconTheme() else .{};
    const decoration_colors = if (options.configuration) |config| config.getBool("workbench.editor.decorations.colors", true) else true;
    for (ordered.items, infos, labels) |tab, *info, label| {
        info.* = tabInfoWithLabel(tab, options.palette, icons, tabCloseButtonVisible(close_button), label.name);
        info.description = label.description;
        info.decoration = label.resource.render(decoration_colors);
        info.pinned = pane.group.model.isPinned(.{ .editor = tab.input });
        info.sticky = pane.group.model.isSticky(.{ .editor = tab.input });
        info.selected = pane.group.model.isSelected(.{ .editor = tab.input });
    }
    var hovered_index: ?usize = null;
    if (options.hovered_tab != null) {
        for (ordered.items, 0..) |tab, index| {
            if (tab == options.hovered_tab.?) {
                hovered_index = index;
                break;
            }
        }
    }
    const active_tab = pane.active;
    const dropdown = if (active_tab) |tab| tab.title_dropdown else null;
    // The group's title node owns the tab row; the retained strip root sits at
    // its top-left corner. `pane.dom` is created by the group's layout pass.
    const title = pane.title orelse {
        pane.toolbar_hits.clearRetainingCapacity();
        pane.hits.clearRetainingCapacity();
        return;
    };
    if (pane.tab_dom_root.* == null or pane.tab_dom_root.*.?.parent != title or pane.tab_dom_root.*.?.ownerDocument() != doc) {
        if (pane.tab_dom_root.*) |old| old.remove();
        pane.tab_dom_root.* = try doc.createElement(.div);
        const strip = pane.tab_dom_root.*.?;
        _ = try title.appendChild(strip);
        try strip.setAttribute("role", "tablist");
        try strip.setTestId("editor.tabs");
        if (options.input) |input| try strip.addEventListener(.{
            .context = input,
            .mouse_down = MultiEditorTabsControl.onMouseDown,
            .mouse_up = MultiEditorTabsControl.onMouseUp,
            .mouse_move = MultiEditorTabsControl.onMouseMove,
            .mouse_leave = MultiEditorTabsControl.onMouseLeave,
            .key_down = MultiEditorTabsControl.onKeyDown,
        });
    }
    const root = pane.tab_dom_root.*.?;
    const restore_focus = root.contains(doc.focusedElement());
    root.clearChildren();

    var tab_dom = TabDom.init(doc, root, x, y, width, 1);
    if (tab_dom.width == 0) {
        pane.toolbar_hits.clearRetainingCapacity();
        pane.hits.clearRetainingCapacity();
        return;
    }
    const background = stripBackground(options.palette);
    const root_style = ui.Style{
        .position = .absolute,
        .left = .{ .cells = 0 },
        .top = .{ .cells = 0 },
        .width = .{ .cells = @floatFromInt(tab_dom.width) },
        .height = .{ .cells = 1 },
        .overflow = .hidden,
        .background = background.background,
        .color = background.color,
    };
    if (!std.meta.eql(root.style(), root_style)) try root.setStyle(root_style);

    const active_index = if (active_tab) |active| std.mem.indexOfScalar(*Tab, ordered.items, active) orelse 0 else 0;
    try tab_dom.drawDom(
        infos,
        active_index,
        pane.allocator,
        pane.hits,
        .{
            .group_active = options.group_active,
            .hovered = hovered_index,
            .close_button_left = std.mem.eql(u8, close_button, "left"),
            .tab_sizing = tabSizing(options.configuration),
            .primary_actions = pane.title_control.primaryActions(),
            .has_secondary = pane.title_control.hasSecondaryActions(),
            .dropdown_action = if (dropdown) |item| item.action_id else null,
            .toolbar_hits = pane.toolbar_hits,
            .toolbar_hovered = options.toolbar_hovered,
            .drop_index = options.drop_index,
            .cell_borders = options.cell_borders,
        },
        options.palette,
    );
    if (restore_focus) MultiEditorTabsControl.focusTab(root, active_index);
}

const TabLabels = title_control.TabLabels;

fn computeTabLabels(scratch: std.mem.Allocator, pane: TabStrip, ordered: []const *Tab, options: RedrawOptions) !TabLabels {
    const format = pane.title_control.label_format;
    const verbosity: editor.Verbosity = switch (format) {
        .short => .SHORT,
        .long => .LONG,
        .default, .medium => .MEDIUM,
    };
    const shorten_duplicates = format == .default;
    var arena = std.heap.ArenaAllocator.init(pane.allocator);
    errdefer arena.deinit();
    const owned = arena.allocator();
    const infos = try owned.alloc(TabLabels.Label, ordered.len);
    var duplicates: std.StringArrayHashMapUnmanaged(std.ArrayList(usize)) = .empty;
    for (ordered, infos, 0..) |tab, *info, index| {
        const name = try owned.dupe(u8, tab.input.getName());
        info.* = .{ .name = name };
        if (options.input) |input| {
            if (input.decorations_service) |service| {
                if (editor.EditorResourceAccessor.getOriginalUri(tab.input, .{ .support_side_by_side = .PRIMARY })) |resource| {
                    info.resource = try ResourceLabel.setResource(owned, service, resource);
                }
            }
        }
        const description = (try tabDescription(scratch, tab, verbosity, options.workspace)) orelse continue;
        info.description = description;
        if (shorten_duplicates) {
            const names = try duplicates.getOrPut(scratch, name);
            if (!names.found_existing) names.value_ptr.* = .empty;
            try names.value_ptr.append(scratch, index);
        }
    }
    for (duplicates.values()) |indices| try shortenTabLabels(scratch, ordered, infos, indices.items, options.workspace);
    for (infos) |*info| info.description = try owned.dupe(u8, info.description);
    return .{ .arena = arena, .items = infos };
}

fn tabDescription(scratch: std.mem.Allocator, tab: *const Tab, verbosity: editor.Verbosity, workspace: *const Workspace) !?[]const u8 {
    if (tab.input.getDescription(verbosity)) |description| return description;
    if (tab.text_editor_header != null or tab.markdown_panel != null or tab.terminal_control != null) return null;
    return resource_input.getDescription(scratch, tab.editor.path, verbosity, workspace);
}

fn shortenTabLabels(scratch: std.mem.Allocator, tabs: []const *Tab, infos: []TabLabels.Label, indices: []const usize, workspace: *const Workspace) !void {
    const force_description = editor.EditorInputCapabilities.ForceDescription;
    if (indices.len == 1) {
        if (!tabs[indices[0]].input.hasCapability(force_description)) infos[indices[0]].description = "";
        return;
    }
    var descriptions: std.StringArrayHashMapUnmanaged([]const u8) = .empty;
    var use_long = false;
    for (indices) |index| {
        const long = (try tabDescription(scratch, tabs[index], .LONG, workspace)) orelse "";
        const entry = try descriptions.getOrPut(scratch, infos[index].description);
        if (entry.found_existing and !std.mem.eql(u8, entry.value_ptr.*, long)) use_long = true;
        entry.value_ptr.* = long;
    }
    if (use_long) {
        descriptions.clearRetainingCapacity();
        for (indices) |index| {
            infos[index].description = (try tabDescription(scratch, tabs[index], .LONG, workspace)) orelse "";
            try descriptions.put(scratch, infos[index].description, "");
        }
    }
    if (descriptions.count() == 1) {
        for (indices) |index| {
            if (!tabs[index].input.hasCapability(force_description)) infos[index].description = "";
        }
        return;
    }
    const paths = try scratch.alloc(?[]const u8, descriptions.count());
    for (descriptions.keys(), paths) |key, *path| path.* = key;
    const shortened = try @import("../../../../base/common/labels.zig").shorten(scratch, paths, std.fs.path.sep);
    for (indices) |index| infos[index].description = shortened[descriptions.getIndex(infos[index].description).?] orelse "";
}

fn revealFirst(count: usize, widths: []const usize, active: usize, cols: usize) usize {
    // Keep the active tab visible even when it is wider than the available
    // cells; otherwise the leading tabs would win and the active one would be
    // clipped away.
    var first: usize = active;
    var used: usize = 0;
    var index = active + 1;
    while (index > 0) {
        index -= 1;
        const separator: usize = if (used > 0) 1 else 0;
        const extra = widths[index] + separator;
        if (used + extra > cols) break;
        used += extra;
        first = index;
    }
    _ = count;
    return first;
}

/// Returns the tab index at `col` in the strip painted by `draw`.
pub fn hitAt(hits: []const Hit, col: usize) ?usize {
    for (hits) |hit| {
        if (col >= hit.start and col < hit.end) return hit.index;
    }
    return null;
}

/// Returns the tab index whose close cell contains `col`.
pub fn closeHitAt(hits: []const Hit, col: usize) ?usize {
    for (hits) |hit| {
        const start = hit.close_start orelse continue;
        const end = hit.close_end orelse continue;
        if (col >= start and col < end) return hit.index;
    }
    return null;
}

/// Ordered insertion index for a tab drag at `col`, the terminal reduction of
/// upstream `getTabDragOverLocation` + `computeDropTarget`. The pointer's tab
/// half chooses before/after that tab; the leading ellipsis and the gaps map
/// to the next visible tab; the trailing strip maps to `tab_count`.
pub fn dropIndexAt(hits: []const Hit, col: usize, tab_count: usize) usize {
    if (hits.len == 0) return 0;
    for (hits) |hit| {
        if (col >= hit.start and col < hit.end) {
            const midpoint = (hit.end - hit.start) / 2;
            const after = col - hit.start > midpoint;
            return @min(hit.index + @as(usize, @intFromBool(after)), tab_count);
        }
        if (col < hit.start) return @min(hit.index, tab_count);
    }
    return tab_count;
}

const DropEdge = enum { left, right };

const DropBoundary = struct {
    cell: usize,
    edge: DropEdge,
    /// The first free cell after the boundary, used by the glyph fallback.
    free_cell: usize,
};

fn dropBoundary(hits: []const Hit, drop_index: usize) ?DropBoundary {
    if (hits.len == 0) return null;
    if (drop_index < hits[0].index) {
        return .{
            .cell = hits[0].start,
            .edge = .left,
            .free_cell = hits[0].start,
        };
    }
    for (hits) |hit| {
        if (hit.index == drop_index) {
            return .{
                .cell = hit.start,
                .edge = .left,
                .free_cell = hit.start,
            };
        }
        if (hit.index > drop_index) break;
    }
    const last = hits[hits.len - 1];
    if (last.end == 0) return null;
    return .{
        .cell = last.end - 1,
        .edge = .right,
        .free_cell = last.end,
    };
}

pub fn tabCloseButtonVisible(setting: []const u8) bool {
    return !std.mem.eql(u8, setting, "off");
}
