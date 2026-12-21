// Port of the portable drop-target decisions in
// `src/vs/workbench/browser/parts/editor/editorDropTarget.ts` and the drop
// locations of `src/vs/base/browser/ui/grid/grid.ts`.
//
// The terminal window queue delivers captured motion and release in place
// of browser dragover and window dragend events, including copy modifiers.
// Terminal adaptation: upstream appends the drag image and the drop overlay as
// browser DOM nodes. Here they are retained `ui` nodes on the window overlay
// surface (`renderDom`), so they paint above the UI surface and cell content.
// Cells have no alpha, so the translucent `editorGroup.dropBackground` tint is
// pre-composited over the theme background and the fill therefore covers the
// editor text underneath during the drag; the active-contrast dashed outline
// becomes a solid cell-border-protocol box at the default stroke priority
// because DOM borders expose only a solid stroke. The generic `ui.DragSession`
// still stores a cell drag image for non-editor consumers, but this target no
// longer sets one.
//
// The group and editor targets share upstream's drop-area and split-direction
// decisions and keep the drag session, hover deadline and drop behavior
// unchanged.

const std = @import("std");
const ui = @import("ui");
const drop_css = @import("media/editordroptarget_css.zig");
const grid = @import("../../../../base/browser/ui/grid/grid.zig");
const ThemeColors = @import("../../themeColors.zig").ThemeColors;
const config_mod = @import("../../../../platform/configuration/common/configuration.zig");

/// The upstream drop overlay respects the workbench reduced-motion setting.
pub fn animationsEnabled(configuration: ?@import("../../../../platform/configuration/common/configuration.zig").IConfigurationService) bool {
    const config = configuration orelse return true;
    const value = config.getString("workbench.reduceMotion") orelse return true;
    return !std.mem.eql(u8, value, "on");
}

pub const Zone = enum { center, left, right, top, bottom };

pub fn DropOverlay(comptime Pane: type) type {
    return struct {
        const Self = @This();
        const fade_duration = 150;
        const move_duration = 70;

        pane: Pane,
        zone: Zone,
        rect: ui.Rect,
        from: ui.Rect,
        fade_start: i64,
        move_start: i64,
        next_frame: i64,

        pub fn position(previous: ?Self, pane: Pane, zone: Zone, rect: ui.Rect, now: i64) Self {
            if (previous) |old| {
                if (old.pane == pane) {
                    if (old.zone == zone and std.meta.eql(old.rect, rect)) return old;
                    return .{
                        .pane = pane,
                        .zone = zone,
                        .rect = rect,
                        .from = old.rectangle(now),
                        .fade_start = old.fade_start,
                        .move_start = now,
                        .next_frame = now + 16,
                    };
                }
            }
            return .{
                .pane = pane,
                .zone = zone,
                .rect = rect,
                .from = rect,
                .fade_start = now,
                .move_start = now - move_duration,
                .next_frame = now + 16,
            };
        }

        fn animationEnd(self: Self) i64 {
            return @max(self.fade_start + fade_duration, self.move_start + move_duration);
        }

        pub fn frameDeadline(self: Self) ?i64 {
            const end = self.animationEnd();
            return if (self.next_frame <= end) self.next_frame else null;
        }

        pub fn advance(self: *Self, now: i64) bool {
            const deadline = self.frameDeadline() orelse return false;
            if (now < deadline) return false;
            const end = self.animationEnd();
            self.next_frame = if (now >= end) end + 1 else @min(end, now + 16);
            return true;
        }

        fn rectangle(self: Self, now: i64) ui.Rect {
            const fraction = easeOut(now, self.move_start, move_duration);
            return ui.Rect.fromFloats(self.from.floatX() + (self.rect.floatX() - self.from.floatX()) * fraction, self.from.floatY() + (self.rect.floatY() - self.from.floatY()) * fraction, self.from.floatW() + (self.rect.floatW() - self.from.floatW()) * fraction, self.from.floatH() + (self.rect.floatH() - self.from.floatH()) * fraction);
        }

        /// Port of updateStyles and the overlay's CSS fade and move. Cells
        /// have no alpha, so the translucent drop background is pre-composited
        /// over the theme background; the contrast outline becomes a solid
        /// protocol border because DOM borders expose no dashed stroke.
        pub fn applyDom(self: Self, node: *ui.Node, theme: ?*const ThemeColors, cell_borders: bool, animate: bool, now: i64) void {
            const rect = if (animate) self.rectangle(now) else self.rect;
            const progress: f32 = if (animate) @floatCast(easeOut(now, self.fade_start, fade_duration)) else 1;
            const scheme = if (theme) |colors| colors.theme.theme_type else .DARK;
            const raw = if (theme) |colors| colors.rawColor("editorGroup.dropBackground") else null;
            const color: ui.Color = if (raw) |custom| .{ .r = custom.r, .g = custom.g, .b = custom.b } else switch (scheme) {
                .LIGHT => .{ .r = 0x26, .g = 0x77, .b = 0xcb },
                .HIGH_CONTRAST_LIGHT => .{ .r = 0x0f, .g = 0x4a, .b = 0x85 },
                else => .{ .r = 0x53, .g = 0x59, .b = 0x5d },
            };
            const alpha: f32 = if (raw) |custom| custom.a else switch (scheme) {
                .LIGHT => 0.18,
                .HIGH_CONTRAST_DARK => 0,
                else => 0.5,
            };
            const background: ui.Color = if (theme) |colors| colors.background else .{ .r = 30, .g = 30, .b = 30 };
            var fill: ?ui.Color = null;
            const effective = alpha * progress;
            if (effective > 0.001) fill = blend(background, color, effective);
            var outline: ?ui.Color = null;
            if (scheme == .HIGH_CONTRAST_DARK or scheme == .HIGH_CONTRAST_LIGHT) {
                const fallback: [3]u8 = if (scheme == .HIGH_CONTRAST_LIGHT) .{ 0x0f, 0x4a, 0x85 } else .{ 0xf3, 0x85, 0x18 };
                const contrast = theme.?.color("contrastActiveBorder", fallback);
                if (cell_borders) {
                    outline = contrast;
                } else if (alpha == 0 and 0.25 * progress > 0.001) {
                    fill = blend(background, contrast, 0.25 * progress);
                }
            }
            var style: ui.Style = .{
                .position = .absolute,
                .left = .{ .cells = @floatCast(rect.floatX()) },
                .top = .{ .cells = @floatCast(rect.floatY()) },
                .width = .{ .cells = @floatCast(rect.floatW()) },
                .height = .{ .cells = @floatCast(rect.floatH()) },
                .overflow = .hidden,
                .background = fill,
            };
            if (outline) |stroke| {
                // 3 cells -> 48/256, the direct cell painter's stroke width.
                style.border = .all(3);
                style.border_style = .single;
                style.border_color = stroke;
            }
            if (!std.meta.eql(node.style(), style)) node.setStyle(style) catch {};
        }
    };
}

fn easeOut(now: i64, start: i64, duration: i64) f64 {
    const elapsed: f64 = @floatFromInt(std.math.clamp(now - start, 0, duration));
    const length: f64 = @floatFromInt(duration);
    const remaining = 1 - elapsed / length;
    return 1 - remaining * remaining * remaining;
}

/// Composites a translucent theme color over the surface background, the
/// terminal equivalent of the browser's overlay tint.
fn blend(background: ui.Color, foreground: ui.Color, alpha: f32) ui.Color {
    return .{
        .r = mix(background.r, foreground.r, alpha),
        .g = mix(background.g, foreground.g, alpha),
        .b = mix(background.b, foreground.b, alpha),
    };
}

fn mix(background: u8, foreground: u8, alpha: f32) u8 {
    const blended = @as(f32, @floatFromInt(foreground)) * alpha +
        @as(f32, @floatFromInt(background)) * (1 - alpha);
    return @intFromFloat(@round(std.math.clamp(blended, 0, 255)));
}

pub fn dropArea(rect: ui.Rect, tab_offset: usize) ui.Rect {
    const offset = @min(rect.floatH(), @as(f64, @floatFromInt(tab_offset)));
    return ui.Rect.fromFloats(rect.floatX(), rect.floatY() + offset, rect.floatW(), rect.floatH() - offset);
}

pub const Options = struct {
    is_dragging_group: bool = false,
    prefer_split_vertically: bool = true,
    enable_splitting: bool = true,
    splits_only: bool = false,
};

/// Upstream getSplitDirection, projected onto terminal-cell coordinates.
pub fn zoneAt(rect: ui.Rect, x: usize, y: usize, options: Options) ?Zone {
    const x0 = rect.x.snap();
    const y0 = rect.y.snap();
    const width = rect.right().snap() -| x0;
    const height = rect.bottom().snap() -| y0;
    if (width == 0 or height == 0) return null;
    if (x < x0 or x >= x0 + width or y < y0 or y >= y0 + height) return null;

    if (!options.enable_splitting) return .center;
    const w: f64 = @floatFromInt(width);
    const h: f64 = @floatFromInt(height);
    const px: f64 = @floatFromInt(x - x0);
    const py: f64 = @floatFromInt(y - y0);
    const edge_width = w * (if (options.is_dragging_group and options.prefer_split_vertically) @as(f64, 0.3) else 0.1);
    const edge_height = h * (if (options.is_dragging_group and !options.prefer_split_vertically) @as(f64, 0.3) else 0.1);
    if (px > edge_width and px < w - edge_width and py > edge_height and py < h - edge_height) {
        if (!options.splits_only) return .center;
        const sides = [_]Zone{ .left, .right, .top, .bottom };
        const distances = [_]f64{ px / w, (w - px) / w, py / h, (h - py) / h };
        var nearest: usize = 0;
        for (1..distances.len) |i| {
            if (distances[i] < distances[nearest]) nearest = i;
        }
        return sides[nearest];
    }
    if (options.prefer_split_vertically) {
        if (px < w / 3) return .left;
        if (px > w * 2 / 3) return .right;
        return if (py < h / 2) .top else .bottom;
    }
    if (py < h / 3) return .top;
    if (py > h * 2 / 3) return .bottom;
    return if (px < w / 2) .left else .right;
}

/// Upstream positionOverlay. Use the grid's split rounding and gutter, then
/// clip the incoming group's area to the current drop area below the title.
pub fn positionOverlay(rect: ui.Rect, area: ui.Rect, zone: Zone, gap: f64) ui.Rect {
    if (zone == .center) return area;
    const split = grid.splitRects(rect, orientation(zone), 0.5, gap);
    const destination = if (newFirst(zone)) split.first else split.second;
    const y = @max(destination.floatY(), area.floatY());
    return ui.Rect.fromFloats(destination.floatX(), y, destination.floatW(), @max(destination.floatBottom() - y, 0));
}

pub fn orientation(zone: Zone) grid.Orientation {
    return switch (zone) {
        .left, .right => .horizontal,
        .top, .bottom => .vertical,
        .center => .horizontal,
    };
}

pub fn newFirst(zone: Zone) bool {
    return zone == .left or zone == .top;
}

test "editorDropTarget: upstream edge and center zones" {
    const rect = ui.Rect.fromFloats(0, 0, 100, 40);
    try std.testing.expectEqual(Zone.top, zoneAt(rect, 50, 1, .{}).?);
    try std.testing.expectEqual(Zone.bottom, zoneAt(rect, 50, 38, .{}).?);
    try std.testing.expectEqual(Zone.left, zoneAt(rect, 1, 20, .{}).?);
    try std.testing.expectEqual(Zone.right, zoneAt(rect, 98, 20, .{}).?);
    try std.testing.expectEqual(Zone.center, zoneAt(rect, 20, 20, .{}).?);
    try std.testing.expectEqual(Zone.left, zoneAt(rect, 20, 20, .{ .is_dragging_group = true }).?);
    try std.testing.expectEqual(Zone.top, zoneAt(rect, 1, 4, .{ .prefer_split_vertically = false }).?);
    try std.testing.expectEqual(Zone.center, zoneAt(rect, 1, 1, .{ .enable_splitting = false }).?);
    try std.testing.expect(zoneAt(rect, 101, 20, .{}) == null);
}

const Tab = @import("editorPane.zig").Tab;
const GroupPane = @import("editorGroupView.zig").EditorGroupView(*Tab);
const EditorPart = @import("editorPart.zig").EditorPart(GroupPane);
const editor_tabs_control = @import("editorTabsControl.zig");
const tab_bar = @import("multiEditorTabsControl.zig");
const group_mod = @import("../../../common/editor/editorGroupModel.zig");
const editor_mod = @import("../../../common/editor.zig");
const editor_groups = @import("../../../services/editor/common/editorGroupsService.zig");
const window = @import("../../../../base/common/windowDispatch.zig");
const time_compat = @import("../../../../base/common/timeCompat.zig");
const geometry = @import("../../../../base/browser/ui/geometry.zig");
const ThemeService = @import("../../../services/themes/browser/workbenchThemeService.zig").ThemeService;

const DragSource = struct { pane: *GroupPane, tab: ?*Tab };
const DragTarget = union(enum) {
    pane: *GroupPane,
    tabs: struct { pane: *GroupPane, index: ?usize, insertion: usize },
    terminal_panel,
};
const EditorDrag = ui.DragSession(DragSource, DragTarget, []*Tab);
const TabDrop = struct { pane: *GroupPane, index: usize };
const EditorOverlay = DropOverlay(*GroupPane);
const DragHover = struct { pane: *GroupPane, tab: *Tab, deadline: ?i64 };
/// The drop target owns the drag, hover activation deadline and overlay. The
/// terminal uses DragSession instead of browser DragEvent/DataTransfer. It
/// supplies the pointer for drag-image projection, the window overlay document
/// the ghost and drop zone live in, plus narrow lifetime/focus adapters for
/// groups and terminal input transfers.
pub const EditorDropTarget = struct {
    allocator: std.mem.Allocator,
    part: *EditorPart,
    configuration: config_mod.IConfigurationService,
    theme_palette: *?*ThemeColors,
    surface: *ui.Window,
    themes: *const ?*ThemeService,
    tabs: *tab_bar.MultiEditorTabsControl,
    breadcrumbs: *@import("breadcrumbsControl.zig").BreadcrumbsControlCollection,
    terminal: editor_tabs_control.TerminalTabActions,
    transfer: EditorPart.TransferHost,
    editor_drag: EditorDrag = .{},
    drag_target: ?EditorOverlay = null,
    drag_tab_drop: ?TabDrop = null,
    drag_hover: ?DragHover = null,
    drag_task: window.Task,
    /// Retained drag image node on the window overlay surface.
    drag_ghost: ?*ui.Node = null,
    drag_ghost_width: usize = 0,
    /// Retained drop-zone rectangle on the window overlay surface.
    drop_preview: ?*ui.Node = null,
    last_tab_click: ?tab_bar.TabClick = null,
    add_listener: ?usize = null,
    remove_listener: ?usize = null,
    move_listeners: std.AutoHashMapUnmanaged(*GroupPane, usize) = .empty,

    /// The terminal may retain capture or a double-click target after a
    /// command starts a move. Release them while the source still owns the tab.
    pub fn registerListeners(self: *EditorDropTarget) !void {
        self.add_listener = try self.part.on_did_add_group.listen(self, onAddGroup);
        self.remove_listener = try self.part.on_did_remove_group.listen(self, onRemoveGroup);
        for (self.part.group_views.items) |pane| try onAddGroup(pane, self);
    }

    fn onAddGroup(pane: *GroupPane, self: *EditorDropTarget) !void {
        const entry = try self.move_listeners.getOrPut(self.allocator, pane);
        if (entry.found_existing) return;
        errdefer _ = self.move_listeners.remove(pane);
        entry.value_ptr.* = try pane.on_will_move_editor.listen(self, onWillMoveEditor);
    }

    fn onRemoveGroup(pane: *GroupPane, self: *EditorDropTarget) !void {
        if (self.move_listeners.fetchRemove(pane)) |entry| pane.on_will_move_editor.unlisten(entry.value);
    }

    fn onWillMoveEditor(event: @import("../../../common/editor.zig").IEditorWillMoveEvent, self: *EditorDropTarget) !void {
        const group = self.part.service.getGroup(event.group_id) orelse return;
        const pane = self.part.viewForGroup(group) orelse return;
        const tab = pane.tabForInput(event.editor) orelse return;
        self.invalidateDragTab(pane, tab);
    }

    pub fn interface(self: *EditorDropTarget) EditorPart.IEditorDropTarget {
        const Adapter = struct {
            fn target(context: *anyopaque) *EditorDropTarget {
                return @ptrCast(@alignCast(context));
            }
            fn invalidatePane(context: *anyopaque, pane: *GroupPane) void {
                target(context).invalidateDragPane(pane);
            }
            fn invalidateTab(context: *anyopaque, pane: *GroupPane, tab: *Tab) void {
                target(context).invalidateDragTab(pane, tab);
            }
            fn clearDrag(context: *anyopaque, reset_click: bool) void {
                const owner = target(context);
                owner.clearTabDrag();
                if (reset_click) owner.last_tab_click = null;
            }
        };
        return .{ .context = self, .invalidate_pane = Adapter.invalidatePane, .invalidate_tab = Adapter.invalidateTab, .clear_drag = Adapter.clearDrag };
    }

    pub fn tabDrag(self: *EditorDropTarget) tab_bar.TabDrag {
        return .{
            .context = self,
            .last_click = &self.last_tab_click,
            .arm = struct {
                fn run(context: *anyopaque, pane: *GroupPane, tab: ?*Tab, sample: ui.MouseEvent) void {
                    const owner: *EditorDropTarget = @ptrCast(@alignCast(context));
                    owner.editor_drag.arm(.{ .pane = pane, .tab = tab }, sample);
                    owner.captureDrag();
                }
            }.run,
        };
    }

    pub fn dragTask(self: *EditorDropTarget, queue: *window.Queue) window.Task {
        return .{ .queue = queue, .context = self, .run = onEditorDragDeadline };
    }

    pub fn deinit(self: *EditorDropTarget) void {
        if (self.add_listener) |id| self.part.on_did_add_group.unlisten(id);
        if (self.remove_listener) |id| self.part.on_did_remove_group.unlisten(id);
        var listeners = self.move_listeners.iterator();
        while (listeners.next()) |entry| entry.key_ptr.*.on_will_move_editor.unlisten(entry.value_ptr.*);
        self.move_listeners.deinit(self.allocator);
        self.clearTabDrag();
        self.destroyDragNodes();
        self.drag_task.schedule(null);
    }

    pub fn renderForPresentation(self: *EditorDropTarget) void {
        const queue = self.drag_task.queue orelse return;
        if (self.drag_target == null and self.drag_ghost == null and self.drop_preview == null) return;
        self.renderDom(
            self.part.cell_borders,
            animationsEnabled(self.configuration),
            time_compat.milliTimestamp(queue.io),
        ) catch |err| std.log.scoped(.workbench).err("drag overlay render failed: {s}", .{@errorName(err)});
    }

    fn activeTab(self: *EditorDropTarget) ?*Tab {
        const pane = self.part.activeView() orelse return null;
        return pane.activeTab();
    }

    fn paneExists(self: *EditorDropTarget, pane: *GroupPane) bool {
        return std.mem.indexOfScalar(*GroupPane, self.part.group_views.items, pane) != null;
    }

    fn boolSetting(self: *EditorDropTarget, key: []const u8, default: bool) bool {
        return self.configuration.getBool(key, default);
    }

    fn preferredSideBySideDirection(self: *EditorDropTarget) editor_groups.GroupDirection {
        return editor_groups.preferredSideBySideGroupDirection(self.configuration);
    }

    fn cancelEditorDrag(context: *anyopaque) bool {
        const self: *EditorDropTarget = @ptrCast(@alignCast(context));
        if (self.editor_drag.source == null) return false;
        const was_active = self.editor_drag.active;
        self.clearTabDrag();
        return was_active;
    }

    fn captureDrag(self: *EditorDropTarget) void {
        if (self.drag_task.queue) |queue| queue.capturePointer(.{ .context = self, .dispatch = dragPointer, .cancel = lostCapture, .cancel_drag = cancelEditorDrag });
    }

    fn dragPointer(context: *anyopaque, input: window.PointerInput) bool {
        const self: *EditorDropTarget = @ptrCast(@alignCast(context));
        const handled = self.editor_drag.handleMouse(self, input.mouseEvent());
        // Another button's release does not finish a left-button drag.
        if (self.editor_drag.source == null) {
            if (self.drag_task.queue) |queue| queue.releasePointer(self);
        } else if (input.kind == .up) self.captureDrag();
        return handled;
    }

    fn lostCapture(context: *anyopaque) void {
        const self: *EditorDropTarget = @ptrCast(@alignCast(context));
        self.clearTabDrag();
    }

    pub fn clearTabDrag(self: *EditorDropTarget) void {
        if (self.drag_task.queue) |queue| queue.releasePointer(self);
        self.editor_drag.cancel(self);
    }

    pub fn invalidateDragPane(self: *EditorDropTarget, pane: *GroupPane) void {
        if (self.editor_drag.source) |source| {
            if (source.pane == pane or
                (self.drag_target != null and self.drag_target.?.pane == pane) or
                (self.drag_tab_drop != null and self.drag_tab_drop.?.pane == pane)) self.clearTabDrag();
        }
        if (self.last_tab_click) |click| {
            if (click.pane == pane) self.last_tab_click = null;
        }
    }

    pub fn invalidateDragTab(self: *EditorDropTarget, pane: *GroupPane, tab: *Tab) void {
        if (self.editor_drag.source) |source| {
            if (source.pane == pane or (self.drag_hover != null and self.drag_hover.?.tab == tab)) self.clearTabDrag();
        }
        if (self.last_tab_click) |click| {
            if (click.tab == tab) self.last_tab_click = null;
        }
    }

    pub fn dragTarget(self: *EditorDropTarget, source: DragSource, mouse: ui.MouseEvent) ?DragTarget {
        if (source.tab) |tab| {
            if (tab.terminal_control != null and (if (self.terminal.panel_rect(self.terminal.context)) |rect| geometry.contains(rect, mouse.x, mouse.y) else false))
                return .terminal_panel;
        }
        const pane = self.part.viewAt(mouse.x, mouse.y) orelse return null;
        if (!pane.isEmpty() and pane.tabs_visible and mouse.y == pane.rect.y.snap()) {
            const location = tab_bar.dropLocation(pane, mouse.x, mouse.y) orelse return null;
            return .{ .tabs = .{ .pane = pane, .index = location.index, .insertion = location.insertion } };
        }
        return .{ .pane = pane };
    }

    pub fn dispatchDrag(self: *EditorDropTarget, event: *EditorDrag.Event) void {
        defer self.scheduleEditorDragDeadline();
        switch (event.kind) {
            .dragstart => self.onEditorDragStart(event) catch event.preventDefault(),
            .dragenter => {},
            .dragleave => {
                self.drag_hover = null;
                self.drag_target = null;
                self.drag_tab_drop = null;
                self.destroyDropPreview();
            },
            .drag => self.surface.pointer = .no_drop,
            .dragover => self.onEditorDragOver(event),
            .drop => self.onEditorDrop(event) catch |err| {
                if (self.activeTab()) |active| active.editor.setMessage("Drop failed: {s}", .{@errorName(err)});
            },
            .dragend => {
                if (event.data_transfer.payload) |tabs| self.allocator.free(tabs);
                self.drag_target = null;
                self.drag_tab_drop = null;
                self.drag_hover = null;
                self.destroyDragNodes();
                self.surface.pointer = .default;
            },
        }
        if (event.kind != .dragend) {
            const now = if (self.drag_task.queue) |queue| time_compat.milliTimestamp(queue.io) else 0;
            self.renderDom(
                self.part.cell_borders,
                animationsEnabled(self.configuration),
                now,
            ) catch |err| std.log.scoped(.workbench).err("drag overlay render failed: {s}", .{@errorName(err)});
        }
        self.surface.requestPresentation();
    }

    /// Builds upstream's drag image as a retained overlay node. A single tab
    /// keeps its strip row (icon, label, dirty/close); multiple selected
    /// editors use the label-only `.monaco-drag-image` form.
    fn onEditorDragStart(self: *EditorDropTarget, event: *EditorDrag.Event) !void {
        const source = event.source;
        // DragSession delivers dragend even for a cancelled start. Keep
        // animation and pointer projection bound to that lifetime.
        self.tabs.clearHover();
        if (self.breadcrumbs.activeControl()) |control| control.clearHover();
        var tabs: std.ArrayList(*Tab) = .empty;
        defer tabs.deinit(self.allocator);
        try source.pane.orderedTabs(self.allocator, &tabs);
        if (source.tab != null) {
            var index = tabs.items.len;
            while (index > 0) {
                index -= 1;
                if (!source.pane.group.model.isSelected(.{ .editor = tabs.items[index].input })) {
                    _ = tabs.orderedRemove(index);
                }
            }
            if (tabs.items.len == 0) try tabs.append(self.allocator, source.tab.?);
        }
        if (tabs.items.len == 0) return error.EmptyDrag;
        event.data_transfer.payload = try tabs.toOwnedSlice(self.allocator);

        const close = tab_bar.closeButton(self.configuration);
        if (source.tab) |dragged| {
            if (event.data_transfer.payload.?.len == 1 and tab_bar.tabSizing(self.configuration) != .shrink) {
                for (source.pane.hits.items) |hit| {
                    if (source.pane.tabAtIndex(self.allocator, hit.index) != dragged) continue;
                    if (hit.end <= hit.start) continue;
                    var info = tab_bar.baseTabInfo(dragged, self.theme_palette.*, if (self.themes.*) |service| service.getFileIconTheme() else .{}, close.visible);
                    if (source.pane.title_control.tab_labels) |labels| {
                        const colors = self.configuration.getBool("workbench.editor.decorations.colors", true);
                        info.decoration = labels.items[hit.index].resource.render(colors);
                    }
                    try self.createDragGhost(.{
                        .tab = info,
                        .width = hit.end - hit.start,
                        .active = source.pane.activeTab() == dragged,
                        .close_button_left = close.left,
                    }, 0);
                    return;
                }
            }
        }
        const count = event.data_transfer.payload.?.len;
        const tab = source.tab orelse source.pane.activeTab() orelse event.data_transfer.payload.?[0];
        const name = tab.input.getName();
        const label = if (count == 1) name else if (source.tab == null)
            try std.fmt.allocPrint(self.allocator, "{s} (+{d})", .{ name, count - 1 })
        else
            try std.fmt.allocPrint(self.allocator, "{s} + {d}", .{ name, count - 1 });
        defer if (count > 1) self.allocator.free(label);
        try self.createDragGhost(.{ .label = label, .width = tab_bar.dragImageWidth(label) }, -1);
    }

    /// Creates the one-row ghost under the overlay document root. `offset`
    /// matches the old `DataTransfer.setDragImage` values: 0 keeps the tab row
    /// under the pointer, -1 places the label image one cell down and right.
    fn createDragGhost(self: *EditorDropTarget, image: tab_bar.DragImage, offset: isize) !void {
        const doc = self.surface.document();
        const root = doc.root orelse return error.MissingOverlayRoot;
        const width = @min(image.width, doc.cols);
        if (width == 0) return error.EmptyDragImage;
        self.destroyDragGhost();
        const node = try doc.createElement(.div);
        errdefer node.remove();
        try node.addClass(drop_css.Class.editor_drop_overlay);
        try node.setStyle(.{
            .position = .absolute,
            .left = .{ .cells = 0 },
            .top = .{ .cells = 0 },
            .width = .{ .cells = @floatFromInt(width) },
            .height = .{ .cells = 1 },
            .overflow = .hidden,
        });
        var spec = image;
        spec.width = width;
        try tab_bar.drawDragImage(doc, node, spec, self.theme_palette.*, self.part.cell_borders);
        _ = try root.appendChild(node);
        self.drag_ghost = node;
        self.drag_ghost_width = width;
        self.editor_drag.data_transfer.offset_x = offset;
        self.editor_drag.data_transfer.offset_y = offset;
        self.positionDragGhost(doc);
    }

    /// Projects the ghost to the current pointer, the DOM equivalent of
    /// `DragSession.paintImage`.
    fn positionDragGhost(self: *EditorDropTarget, doc: *ui.Document) void {
        const ghost = self.drag_ghost orelse return;
        const origin = self.editor_drag.dragImageOrigin(doc.cols, doc.rows, self.drag_ghost_width, 1, self.drag_tab_drop != null);
        var style = ghost.style();
        style.left = .{ .cells = @floatFromInt(origin.x) };
        style.top = .{ .cells = @floatFromInt(origin.y) };
        if (!std.meta.eql(style, ghost.style())) ghost.setStyle(style) catch {};
    }

    fn destroyDragGhost(self: *EditorDropTarget) void {
        const node = self.drag_ghost orelse return;
        self.drag_ghost = null;
        self.drag_ghost_width = 0;
        node.remove();
    }

    fn destroyDropPreview(self: *EditorDropTarget) void {
        const node = self.drop_preview orelse return;
        self.drop_preview = null;
        node.remove();
    }

    fn destroyDragNodes(self: *EditorDropTarget) void {
        self.destroyDragGhost();
        self.destroyDropPreview();
    }

    /// Paints the drag image and drop zone as retained overlay DOM nodes. The
    /// drag session registers presentation only while the image is live.
    pub fn renderDom(self: *EditorDropTarget, cell_borders: bool, animate: bool, now: i64) !void {
        const doc = self.surface.document();
        if (self.drag_ghost != null) self.positionDragGhost(doc);
        if (self.drag_target) |overlay| {
            try self.ensureDropPreview(doc);
            overlay.applyDom(self.drop_preview.?, self.theme_palette.*, cell_borders, animate, now);
        } else {
            self.destroyDropPreview();
        }
    }

    /// The drop zone paints under the ghost; keep the ghost last so it stays
    /// above the highlighted rectangle (paint order is DOM child order).
    fn ensureDropPreview(self: *EditorDropTarget, doc: *ui.Document) !void {
        if (self.drop_preview != null) return;
        const root = doc.root orelse return error.MissingOverlayRoot;
        const node = try doc.createElement(.div);
        errdefer node.remove();
        try node.addClass(drop_css.Class.editor_drop_overlay);
        if (self.drag_ghost) |ghost| {
            _ = try root.insertBefore(node, ghost);
        } else {
            _ = try root.appendChild(node);
        }
        self.drop_preview = node;
    }

    fn onEditorDragOver(self: *EditorDropTarget, event: *EditorDrag.Event) void {
        const source = event.source;
        const target = event.target orelse return;
        const tabs = event.data_transfer.payload orelse return;
        const now = time_compat.milliTimestamp(self.drag_task.queue.?.io);
        const previous_overlay = self.drag_target;
        self.drag_target = null;
        self.drag_tab_drop = null;
        var copy = editor_tabs_control.isCopyIntoOtherGroup(event.mouse.mods, source.tab != null and
            tabs[0].input.hasCapability(editor_mod.EditorInputCapabilities.Singleton));
        const old_hover = self.drag_hover;
        self.drag_hover = null;
        switch (target) {
            .terminal_panel => {
                if (tabs.len != 1) return;
                copy = false;
            },
            .tabs => |strip| {
                if (strip.pane == source.pane) {
                    if (source.tab == null) return;
                    copy = false;
                }
                if (!canTransferTabs(source, tabs, strip.pane, copy)) return;
                self.drag_tab_drop = .{
                    .pane = strip.pane,
                    .index = strip.insertion,
                };
                if (strip.index) |index| {
                    if (strip.pane.tabAtIndex(self.allocator, index)) |tab| {
                        self.drag_hover = if (old_hover != null and old_hover.?.pane == strip.pane and old_hover.?.tab == tab)
                            old_hover
                        else
                            .{ .pane = strip.pane, .tab = tab, .deadline = now + 1500 };
                    }
                }
            },
            .pane => |pane| {
                const area = dropArea(pane.rect, if (pane.tabs.items.len == 0) 0 else pane.titleHeight());
                const zone = zoneAt(area, event.mouse.x, event.mouse.y, .{
                    .is_dragging_group = source.tab == null,
                    .prefer_split_vertically = self.preferredSideBySideDirection() == .RIGHT,
                    .enable_splitting = self.boolSetting("workbench.editor.splitOnDragAndDrop", true) !=
                        editor_tabs_control.isToggleSplitOperation(event.mouse.mods),
                }) orelse return;
                if (pane == source.pane and (zone == .center or (!copy and
                    (source.tab == null or pane.tabs.items.len < 2)))) return;
                if (!canTransferTabs(source, tabs, if (zone == .center) pane else null, copy)) return;
                const gap = self.part.gap(orientation(zone), pane.rect);
                const rect = positionOverlay(pane.rect, area, zone, gap);
                if (rect.floatW() <= 0 or rect.floatH() <= 0) return;
                self.drag_target = EditorOverlay.position(previous_overlay, pane, zone, rect, now);
            },
        }
        event.data_transfer.drop_effect = if (copy) .copy else .move;
        self.surface.pointer = if (copy) .copy else .grabbing;
        event.preventDefault();
    }

    fn scheduleEditorDragDeadline(self: *EditorDropTarget) void {
        var deadline: ?i64 = null;
        if (self.drag_hover) |hover| deadline = hover.deadline;
        if (self.drag_target) |overlay| {
            if (animationsEnabled(self.configuration)) {
                if (overlay.frameDeadline()) |frame| deadline = @min(deadline orelse frame, frame);
            }
        }
        self.drag_task.schedule(deadline);
    }

    fn onEditorDragDeadline(context: *anyopaque, now: i64, _: bool) bool {
        const self: *EditorDropTarget = @ptrCast(@alignCast(context));
        defer self.scheduleEditorDragDeadline();
        var redraw = false;
        const animate = animationsEnabled(self.configuration);
        if (self.drag_target) |*overlay| {
            if (animate) redraw = overlay.advance(now);
        }
        if (self.drag_hover) |*hover| {
            if (hover.deadline) |deadline| {
                if (now >= deadline) {
                    hover.deadline = null;
                    if (self.paneExists(hover.pane) and hover.pane.indexOfTab(hover.tab) != null and
                        hover.pane.activeTab() != hover.tab)
                    {
                        hover.pane.activateTab(hover.tab) catch return redraw;
                        return true;
                    }
                }
            }
        }
        if (redraw) {
            self.renderDom(
                self.part.cell_borders,
                animate,
                now,
            ) catch |err| std.log.scoped(.workbench).err("drag overlay render failed: {s}", .{@errorName(err)});
            self.surface.requestPresentation();
        }
        return redraw;
    }

    /// Checks the editor operations before a drop can change the split tree.
    fn canTransferTabs(source: DragSource, tabs: []*Tab, target: ?*GroupPane, copy: bool) bool {
        for (tabs) |tab| {
            if (copy and (tab.input.hasCapability(editor_mod.EditorInputCapabilities.Singleton) or
                (tab.file_input == null and tab.image_input == null and tab.terminalInstance() == null))) return false;
            if (!copy) {
                const destination = target orelse continue;
                if (destination == source.pane) continue;
                const match = destination.group.model.findEditor(tab.input, .{}) orelse continue;
                const existing = destination.tabForInput(match.editor) orelse continue;
                if (existing.editor.model != tab.editor.model and tab.editor.isDirty()) return false;
            }
        }
        return true;
    }

    fn onEditorDrop(self: *EditorDropTarget, event: *EditorDrag.Event) !void {
        const tabs = event.data_transfer.payload orelse return;
        const copy = event.data_transfer.drop_effect == .copy;
        const source = event.source.pane;
        switch (event.target orelse return) {
            .terminal_panel => try self.terminal.move_to_panel(self.terminal.context, source, tabs[0]),
            .tabs => {
                const strip = self.drag_tab_drop orelse return;
                try self.dropEditors(source, tabs, strip.pane, strip.index, copy, event.source.tab == null);
            },
            .pane => {
                const overlay = self.drag_target orelse return;
                if (overlay.zone == .center) {
                    try self.dropEditors(source, tabs, overlay.pane, null, copy, event.source.tab == null);
                    return;
                }
                const split_orientation = orientation(overlay.zone);
                const first = newFirst(overlay.zone);
                const close_empty_groups = self.boolSetting("workbench.editor.closeEmptyGroups", true);
                self.part.setMaximizedGroup(null);
                if (!copy and (event.source.tab == null or
                    (tabs.len == 1 and source.tabs.items.len == 1 and close_empty_groups)))
                {
                    if (source == overlay.pane) return;
                    try self.part.moveGroupView(source, overlay.pane, split_orientation, first);
                    try focusGroup(source);
                    return;
                }

                const pane = try self.part.splitGroup(overlay.pane, split_orientation, first);
                errdefer if (copy or pane.tabs.items.len == 0) self.part.destroyGroup(pane, self.transfer);
                try self.dropEditors(source, tabs, pane, null, copy, event.source.tab == null);
            },
        }
    }

    fn focusGroup(pane: *GroupPane) !void {
        if (pane.activeTab()) |tab| try tab.ensureControllers();
        pane.focus();
    }

    /// Port of MultiEditorTabsControl.onDrop and the local editor/group
    /// branches of DropOverlay.onDrop. The existing group model owns order,
    /// sticky boundaries and matching inputs.
    fn dropEditors(
        self: *EditorDropTarget,
        source: *GroupPane,
        tabs: []*Tab,
        target: *GroupPane,
        insertion: ?usize,
        copy: bool,
        whole_group: bool,
    ) !void {
        const previous_active = source.activeTab();
        const target_active = target.activeTab();
        const group_active = if (whole_group and insertion == null) target_active else null;
        var preferred = group_active;
        var index = insertion;
        for (tabs) |tab| {
            const is_active = tab == previous_active;
            if (source == target) {
                const from = target.group.model.indexOf(.{ .input = tab.input }) orelse continue;
                const next = index orelse return;
                const to = if (from < next) next - 1 else next;
                if (from != to) _ = try target.group.model.moveEditor(tab.input, @intCast(to));
                index = to + 1;
                continue;
            }
            const options: group_mod.EditorOpenOptions = .{
                .pinned = true,
                .active = true,
                .sticky = source.group.model.isSticky(.{ .editor = tab.input }),
                .index = if (index) |i| @intCast(i) else null,
            };
            const result = if (copy)
                try target.copyEditor(tab, options, self.transfer.copy)
            else
                try source.moveEditor(target, tab, options, self.transfer.copy.lifecycle);
            if (preferred == null or (is_active and group_active == null)) preferred = result;
            if (index != null) index = (target.group.model.indexOf(.{ .input = result.input }) orelse index.?) + 1;
        }
        if (preferred) |active| try target.activateTab(active);
        if (!copy and source != target and
            (whole_group or self.boolSetting("workbench.editor.closeEmptyGroups", true)))
            self.part.collapseGroup(source, self.transfer);
        try focusGroup(target);
    }
};
