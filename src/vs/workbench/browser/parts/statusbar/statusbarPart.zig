// Port of
// `src/vs/workbench/browser/parts/statusbar/statusbarPart.ts`.
//
// The browser part owns DOM containers, a view model, focus navigation,
// overrides and style updates. The terminal part keeps the same split: the
// model owns entry order/visibility/focus; the part owns the item containers,
// the one-row flex layout, hover/tooltip state, hit testing and command
// activation. Items build their own label subtree in `statusbarItem.zig`.
//
// Terminal adaptation: one row of `ui` cells instead of a 22px DOM part. The
// status bar root uses the same flex rules as upstream (`left-items` grow,
// `right-items` are row-reverse), with one cell of outer horizontal padding
// and the right group clipped within the padded row instead of wrapping.
// The item max width is the cell equivalent of `max-width: 40vw`.
// CSS outline/pseudo-elements are replaced by
// underline/prefix glyphs; window focus events, auxiliary
// parts and scoped services have no terminal counterpart.
//
// The hover tooltip mounts beside the status bar in the workbench document.
// A terminal extension can lend its entry an InputBox. Mount the control
// immediately so its focus does not depend on the next frame.
// The persistent workbench hint is terminal-specific. It is independent
// of the notification service's scheduled status messages.

const std = @import("std");
const Allocator = std.mem.Allocator;
const ui = @import("ui");

const hash = @import("../../../../base/common/hash.zig");

const statusbar = @import("../../../services/statusbar/browser/statusbar.zig");
const StatusbarEntry = statusbar.StatusbarEntry;
const StatusbarEntryLocation = statusbar.StatusbarEntryLocation;
const StatusbarEntryOverride = statusbar.StatusbarEntryOverride;
const StatusbarEntryPriority = statusbar.StatusbarEntryPriority;
const StatusbarStyleOverride = statusbar.StatusbarStyleOverride;

const theme_colors_mod = @import("../../themeColors.zig");
const model_mod = @import("statusbarModel.zig");
const StatusbarModel = model_mod.StatusbarModel;
const Entry = model_mod.Entry;
const EntryHandle = model_mod.EntryHandle;
const StatusbarAlignment = statusbar.StatusbarAlignment;

const item_mod = @import("statusbarItem.zig");
const StatusbarItem = item_mod.StatusbarItem;

const status_standard = ui.Color{ .r = 0, .g = 122, .b = 204 };
const status_no_folder = ui.Color{ .r = 0x68, .g = 0x21, .b = 0x7A };
const status_foreground = ui.Color{ .r = 255, .g = 255, .b = 255 };
const tooltip_background = ui.Color{ .r = 37, .g = 37, .b = 38 };
const tooltip_foreground = ui.Color{ .r = 204, .g = 204, .b = 204 };

pub const PriorityInput = union(enum) {
    number: f64,
    location: StatusbarEntryLocation,
    priority: StatusbarEntryPriority,
};

pub const EntryAccessor = struct {
    part: *StatusbarPart,
    handle: EntryHandle,

    pub fn update(self: EntryAccessor, entry: StatusbarEntry) void {
        self.part.updateEntry(self.handle, entry);
    }

    pub fn activeInput(self: EntryAccessor) ?*ui.InputBox {
        const input = self.part.input orelse return null;
        return if (input.handle == self.handle) input.box else null;
    }

    pub fn dispose(self: EntryAccessor) void {
        self.part.removeEntry(self.handle);
    }
};

pub const EntryOverrideHandle = struct {
    part: *StatusbarPart,
    index: usize,

    pub fn dispose(self: EntryOverrideHandle) void {
        self.part.disposeEntryOverride(self.index);
    }
};

pub const StyleOverrideHandle = struct {
    part: *StatusbarPart,
    index: usize,

    pub fn dispose(self: StyleOverrideHandle) void {
        self.part.disposeStyleOverride(self.index);
    }
};

pub const RenderOptions = struct {
    no_folder: bool = false,
    part_focused: bool = false,
};

pub const Hit = union(enum) {
    entry: EntryHandle,
    part,
};

const BaseEntry = struct {
    handle: EntryHandle,
    id: []const u8,
    entry: StatusbarEntry,
};

const EntryOverrideEntry = struct {
    id: []const u8,
    override: StatusbarEntryOverride,
    active: bool = true,
};

const StyleOverrideEntry = struct {
    style: StatusbarStyleOverride,
    active: bool = true,
};

const NodeEntry = struct {
    handle: EntryHandle,
    container_node: *ui.Node,
    text_node: *ui.Node,
    label_node: *ui.Node,
    content_node: *ui.Node,
};

const Part = @import("../../part.zig").Part;

const context_keys = @import("../../../../platform/contextkey/common/contextkey.zig");

pub const StatusbarPart = struct {
    /// The desktop window carries its frame color through the status bar.
    desktop_frame: bool = false,
    focus_keys: ?[2]context_keys.IContextKey = null,
    base: Part,
    visible: bool = true,

    allocator: Allocator,
    model: StatusbarModel,
    element: ?*ui.Node = null,
    tooltip: ?*ui.Node = null,
    base_entries: std.ArrayList(BaseEntry),
    entry_overrides: std.ArrayList(EntryOverrideEntry),
    style_overrides: std.ArrayList(StyleOverrideEntry),
    nodes: std.ArrayList(NodeEntry),
    command_services: ?item_mod.CommandServices = null,
    menus: ?@import("../../../../platform/contextview/browser/contextMenuService.zig").IContextMenuService = null,
    toggle_bar: ?@import("statusbarActions.zig").ToggleStatusbarVisibilityAction = null,
    hovered: ?EntryHandle = null,
    rect: ui.Rect = .{},
    theme: ?*const theme_colors_mod.ThemeColors = null,
    visibility_listener: ?@import("../../../../base/common/event.zig").SignalSubscription = null,
    rendering: bool = false,
    render_again: bool = false,
    pending_hover_render: bool = false,
    in_presentation: bool = false,
    // A native extension can lend its entry a focused single-line control.
    // Keep the borrowed widget out of model snapshots and style overrides.
    input: ?struct {
        handle: EntryHandle,
        box: *ui.InputBox,
        previous_focus: ?*ui.Node,
    } = null,
    ui_window: ?*ui.Window = null,
    render_options: RenderOptions = .{},
    workspace_listener: ?@import("../../../../base/common/event.zig").SignalSubscription = null,

    pub fn setVisible(self: *StatusbarPart, visible: bool) !void {
        if (self.visible == visible) return;
        self.visible = visible;
        if (!visible) self.removeTooltip() else self.invalidate();
        try self.base.setVisible(visible);
    }

    pub fn setThemeColors(self: *StatusbarPart, palette: ?*const theme_colors_mod.ThemeColors) void {
        if (self.theme == palette) return;
        self.theme = palette;
        self.model.setTheme(statusbarTheme(palette));
        self.invalidate();
    }

    pub fn onIconsChanged(self: *StatusbarPart) !void {
        self.invalidate();
    }

    pub fn invalidate(self: *StatusbarPart) void {
        self.renderNow();
    }

    fn color(self: *const StatusbarPart, id: []const u8, fallback: ui.Color) ui.Color {
        const palette = self.theme orelse return fallback;
        return palette.colorOr(id, fallback);
    }

    pub fn showContextMenu(self: *StatusbarPart, handle: ?EntryHandle, service: @import("../../../../platform/contextview/browser/contextMenuService.zig").IContextMenuService, anchor: @import("../../../../platform/contextview/browser/contextMenuService.zig").Anchor, toggle_bar: @import("statusbarActions.zig").ToggleStatusbarVisibilityAction) !void {
        const Menu = @import("../../../../platform/contextview/browser/contextMenuService.zig").Menu;
        const menu = try Menu.init(self.allocator, @as(u8, 0), struct {
            fn run(_: *u8, _: []const u8) !void {}
        }.run);
        errdefer menu.deinit();
        try self.getContextMenuActions(menu, handle, toggle_bar);
        try service.showContextMenu(menu, anchor);
    }

    /// A right-click on an empty cell still offers the workbench and entry actions.
    pub fn getContextMenuActions(self: *StatusbarPart, menu: *@import("../../../../platform/contextview/browser/contextMenuHandler.zig").Menu, handle: ?EntryHandle, toggle_bar: anytype) !void {
        const actions = @import("statusbarActions.zig");
        const arena = menu.arena.allocator();
        try menu.addAction("workbench.action.toggleStatusbarVisibility", "Hide Status Bar", null, toggle_bar);
        try menu.separator();

        var handled = std.StringHashMap(void).init(arena);
        for (self.model.entries()) |entry| {
            // The terminal reserves empty entries for inactive contributions.
            if (entry.name().len == 0 and entry.item.text().len == 0) continue;
            if ((try handled.getOrPut(entry.id)).found_existing) continue;
            const id = try arena.dupe(u8, entry.id);
            const name = try arena.dupe(u8, entry.name());
            const action = actions.ToggleStatusbarEntryVisibilityAction.init(id, name, &self.model);
            try menu.addAction(id, name, action.checked, action);
        }

        const target = self.model.findByHandle(handle orelse return) orelse return;
        try menu.separator();
        if (target.item.entry.extension_id) |extension| {
            if (self.command_services) |services| try menu.addAction("statusbar.manage.extension", "Manage Extension", null, actions.ManageExtensionAction{
                .extension_id = try arena.dupe(u8, extension),
                .allocator = self.allocator,
                .commands = services.commands,
            });
        }
        const id = try arena.dupe(u8, target.id);
        const label = try std.fmt.allocPrint(arena, "Hide '{s}'", .{target.name()});
        try menu.addAction(id, label, null, actions.HideStatusbarEntryAction{ .id = id, .label = label, .model = &self.model });
    }

    pub fn init(allocator: Allocator) !StatusbarPart {
        return .{
            .base = Part.init(allocator, .statusbar, StatusbarPart),
            .allocator = allocator,
            .model = StatusbarModel.init(allocator),
            .base_entries = .empty,
            .entry_overrides = .empty,
            .style_overrides = .empty,
            .nodes = .empty,
        };
    }

    const WorkbenchState = @import("../../../../platform/workspace/common/workspace.zig").WorkbenchState;
    const WorkspaceContextService = @import("../../../services/workspaces/common/workspaceContextService.zig").WorkspaceContextService;

    pub fn bindWorkspace(self: *StatusbarPart, workspace: *WorkspaceContextService) !void {
        const listener = try workspace.on_did_change_workbench_state.listenDisposable(self, onWorkbenchStateChanged);
        if (self.workspace_listener) |old| old.dispose();
        self.workspace_listener = listener;
        try onWorkbenchStateChanged(workspace.getWorkbenchState(), self);
    }

    fn onWorkbenchStateChanged(state: WorkbenchState, self: *StatusbarPart) !void {
        self.render_options.no_folder = state == .EMPTY;
        self.invalidate();
    }

    /// The terminal projects the status bar's scoped keys into the window
    /// while the part owns focus, including between entry selections.
    pub fn bindContextKeys(self: *StatusbarPart, keys: context_keys.IContextKeyService) !void {
        self.focus_keys = .{
            try keys.createKey("statusBarFocused", .{ .boolean = false }),
            try keys.createKey("statusBarFocus", .{ .boolean = false }),
        };
        self.setPartFocused(self.render_options.part_focused);
    }

    pub fn setPartFocused(self: *StatusbarPart, focused: bool) void {
        const changed = self.render_options.part_focused != focused;
        self.render_options.part_focused = focused;
        if (changed) self.invalidate();
        if (self.focus_keys) |keys| for (keys) |key| key.set(.{ .boolean = focused });
    }

    fn layoutContents(base: *Part) void {
        const self: *StatusbarPart = @fieldParentPtr("base", base);
        self.invalidate();
    }

    fn onDidChangeEntryVisibility(_: model_mod.VisibilityChange, self: *StatusbarPart) !void {
        self.invalidate();
    }

    fn renderNow(self: *StatusbarPart) void {
        self.pending_hover_render = false;
        const window = self.ui_window orelse return;
        if (!self.visible) return;
        const bounds = self.base.bounds orelse return;
        if (self.rendering) {
            self.render_again = true;
            return;
        }
        self.rendering = true;
        defer self.rendering = false;
        var passes: usize = 0;
        while (passes < 8) : (passes += 1) {
            self.render_again = false;
            self.render(bounds, self.render_options) catch break;
            if (!self.render_again) break;
        }
        if (!self.in_presentation) window.requestPresentation();
    }

    pub fn renderForPresentation(self: *StatusbarPart) void {
        if (!self.pending_hover_render) return;
        const previous = self.in_presentation;
        self.in_presentation = true;
        defer self.in_presentation = previous;
        self.renderNow();
    }

    fn requestHoverRender(self: *StatusbarPart) void {
        self.pending_hover_render = true;
        if (self.ui_window) |window| window.requestPresentation();
    }

    pub fn attachWindow(self: *StatusbarPart, window: *ui.Window) !void {
        if (self.ui_window == window) return;
        const listener = try self.model.on_did_change_entry_visibility.listenDisposable(self, onDidChangeEntryVisibility);
        self.detachWindow();
        self.visibility_listener = listener;
        self.ui_window = window;
        self.base.layout_contents = layoutContents;
        self.invalidate();
    }

    fn detachWindow(self: *StatusbarPart) void {
        if (self.visibility_listener) |listener| listener.dispose();
        self.visibility_listener = null;
        self.clearHover();
        self.base.ui_window = null;
        self.ui_window = null;
    }

    pub fn deinit(self: *StatusbarPart) void {
        if (self.workspace_listener) |listener| listener.dispose();
        self.detachWindow();
        if (self.input) |input| self.setInput(input.handle, null);
        self.removeTooltip();
        if (self.element) |node| {
            node.remove();
            node.release();
        }
        self.base.deinit();
        self.nodes.deinit(self.allocator);
        self.style_overrides.deinit(self.allocator);
        self.entry_overrides.deinit(self.allocator);
        self.base_entries.deinit(self.allocator);
        self.model.deinit();
    }

    pub fn addEntry(
        self: *StatusbarPart,
        entry: StatusbarEntry,
        id: []const u8,
        alignment: StatusbarAlignment,
        priority_input: PriorityInput,
    ) !EntryAccessor {
        const priority = resolvePriority(id, priority_input);
        const effective = self.withEntryOverride(entry, id);
        const handle = try self.model.add(effective, id, alignment, priority);
        errdefer _ = self.model.remove(handle);
        try self.base_entries.append(self.allocator, .{ .handle = handle, .id = id, .entry = entry });
        self.invalidate();
        return .{ .part = self, .handle = handle };
    }

    pub fn updateEntry(self: *StatusbarPart, handle: EntryHandle, entry: StatusbarEntry) void {
        const base = self.baseEntry(handle) orelse return;
        base.entry = entry;
        if (self.model.update(handle, self.withEntryOverride(entry, base.id))) self.invalidate();
    }

    pub fn setInput(self: *StatusbarPart, handle: EntryHandle, box: ?*ui.InputBox) void {
        if (self.input) |current| {
            if (current.handle != handle and box == null) return;
            if (current.handle == handle and current.box == box) {
                if (self.ui_window) |window| {
                    self.renderInput(window, false) catch {};
                    window.requestPresentation();
                }
                return;
            }
            // Mirror QuickInputController.hide. A command may have closed
            // the invoking editor or moved focus to a dialog in the meantime.
            self.input = null;
            if (current.box.currentNode()) |node| {
                const restore = node.ownerDocument().focusedElement() == node;
                node.remove();
                if (restore) {
                    var previous = current.previous_focus;
                    while (previous) |target| : (previous = target.parent) {
                        if (target.focus()) break;
                    }
                }
            }
            current.box.releaseNode();
            if (current.previous_focus) |previous| previous.release();
        } else if (box == null) return;
        if (box) |value| {
            const previous = if (self.base.getContainer()) |node| node.ownerDocument().focusedElement() else null;
            self.input = .{
                .handle = handle,
                .box = value,
                .previous_focus = if (previous) |target| target.retain() else null,
            };
            if (self.base.getContainer()) |parent| {
                // The entry may have no label yet. Its next layout adopts
                // this same control in the flex field after the label.
                mountInput(value, parent) catch value.releaseNode();
            }
        }
        self.invalidate();
    }

    pub fn activeInput(self: *const StatusbarPart) ?*ui.InputBox {
        return if (self.input) |input| input.box else null;
    }

    fn mountInput(box: *ui.InputBox, parent: *ui.Node) !void {
        const node = try box.build(parent.ownerDocument(), 1);
        _ = try parent.appendChild(node);
        _ = node.focus();
    }

    fn renderInput(self: *StatusbarPart, window: *ui.Window, restore_focus: bool) !void {
        const box = self.activeInput() orelse return;
        const node = box.currentNode() orelse return;
        try window.ensureLayout();
        if (restore_focus) _ = node.focus();
        try box.render(node.boundingRect().w.snap());
    }

    pub fn removeEntry(self: *StatusbarPart, handle: EntryHandle) void {
        self.setInput(handle, null);
        for (self.base_entries.items, 0..) |base, index| {
            if (base.handle != handle) continue;
            _ = self.base_entries.orderedRemove(index);
            break;
        }
        if (self.model.remove(handle)) self.invalidate();
        if (self.hovered == handle) self.clearHover();
    }

    pub fn isEntryVisible(self: *const StatusbarPart, id: []const u8) bool {
        return !self.model.isHidden(id);
    }

    pub fn updateEntryVisibility(self: *StatusbarPart, id: []const u8, visible: bool) void {
        if (visible) {
            self.model.show(id);
        } else {
            self.model.hide(id);
        }
    }

    pub fn overrideEntry(
        self: *StatusbarPart,
        id: []const u8,
        override: StatusbarEntryOverride,
    ) !EntryOverrideHandle {
        try self.entry_overrides.append(self.allocator, .{ .id = id, .override = override });
        const index = self.entry_overrides.items.len - 1;
        self.reapplyForId(id);
        self.invalidate();
        return .{ .part = self, .index = index };
    }

    pub fn disposeEntryOverride(self: *StatusbarPart, index: usize) void {
        if (index >= self.entry_overrides.items.len) return;
        const entry = &self.entry_overrides.items[index];
        if (!entry.active) return;
        entry.active = false;
        self.reapplyForId(entry.id);
        self.invalidate();
    }

    pub fn overrideStyle(self: *StatusbarPart, style: StatusbarStyleOverride) !StyleOverrideHandle {
        try self.style_overrides.append(self.allocator, .{ .style = style });
        self.invalidate();
        return .{ .part = self, .index = self.style_overrides.items.len - 1 };
    }

    pub fn disposeStyleOverride(self: *StatusbarPart, index: usize) void {
        if (index >= self.style_overrides.items.len) return;
        self.style_overrides.items[index].active = false;
        self.invalidate();
    }

    pub fn activeStyleOverride(self: *const StatusbarPart) ?StatusbarStyleOverride {
        var result: ?StatusbarStyleOverride = null;
        for (self.style_overrides.items) |entry| {
            if (!entry.active) continue;
            if (result == null or entry.style.priority < result.?.priority) {
                result = entry.style;
            }
        }
        return result;
    }

    //#region Focus and activation

    pub fn focus(self: *StatusbarPart, preserve_entry_focus: bool) void {
        self.clearHover();
        if (preserve_entry_focus) {
            if (self.lastFocusedHandle()) |handle| self.setFocused(handle);
        } else self.clearFocus();
    }

    pub fn focusNextEntry(self: *StatusbarPart) ?*Entry {
        const entry = self.model.focusNextEntry();
        self.invalidate();
        self.focusLabel();
        return entry;
    }

    pub fn focusPreviousEntry(self: *StatusbarPart) ?*Entry {
        const entry = self.model.focusPreviousEntry();
        self.invalidate();
        self.focusLabel();
        return entry;
    }

    pub fn focusFirstEntry(self: *StatusbarPart) ?*Entry {
        const entry = self.model.focusFirstEntry();
        self.invalidate();
        self.focusLabel();
        return entry;
    }

    pub fn focusLastEntry(self: *StatusbarPart) ?*Entry {
        const entry = self.model.focusLastEntry();
        self.invalidate();
        self.focusLabel();
        return entry;
    }

    pub fn setFocused(self: *StatusbarPart, handle: ?EntryHandle) void {
        self.model.setFocused(handle);
        self.invalidate();
        self.focusLabel();
    }

    pub fn clearFocus(self: *StatusbarPart) void {
        self.model.clearFocus();
        self.invalidate();
        self.focusLabel();
    }

    pub fn focusedHandle(self: *const StatusbarPart) ?EntryHandle {
        return self.model.focused_handle;
    }

    pub fn lastFocusedHandle(self: *const StatusbarPart) ?EntryHandle {
        return self.model.last_focused_handle;
    }

    pub fn focusedEntry(self: *StatusbarPart) ?*Entry {
        return self.model.focusedEntry();
    }

    pub fn isEntryFocused(self: *const StatusbarPart) bool {
        return self.model.isEntryFocused();
    }

    pub fn executeEntry(self: *StatusbarPart, handle: EntryHandle) !bool {
        const entry = self.model.findByHandle(handle) orelse return false;
        return entry.item.executeCommand(self.command_services orelse return false);
    }

    pub fn executeFocused(self: *StatusbarPart) !bool {
        const handle = self.focusedHandle() orelse return false;
        return self.executeEntry(handle);
    }

    //#endregion

    //#region Hover / hit testing

    pub fn setHovered(self: *StatusbarPart, handle: ?EntryHandle) void {
        if (self.hovered == handle) return;
        const value = handle orelse return self.clearHover();
        if (self.model.findByHandle(value) == null) return self.clearHover();
        if (self.hovered == null) {
            if (self.ui_window) |window| window.document().addEventListener(self.hoverListener()) catch return;
        }
        self.hovered = value;
        self.requestHoverRender();
    }

    // The terminal shares one pointer highlight with its managed tooltip.
    // Observe keyboard use only while a status entry is hovered.
    fn hoverListener(self: *StatusbarPart) ui.Listener {
        return .{ .context = self, .capture = true, .key_down = onHoverKey };
    }

    fn onHoverKey(context: ?*anyopaque, _: *ui.KeyEvent) void {
        const self: *StatusbarPart = @ptrCast(@alignCast(context.?));
        self.clearHover();
    }

    pub fn clearHover(self: *StatusbarPart) void {
        if (self.hovered == null) return;
        self.hovered = null;
        self.requestHoverRender();
        if (self.ui_window) |window| _ = window.document().removeEventListener(self.hoverListener());
    }

    fn handleForNode(self: *const StatusbarPart, node: ?*ui.Node) ?EntryHandle {
        for (self.nodes.items) |entry| {
            if (entry.container_node.contains(node)) return entry.handle;
        }
        return null;
    }

    pub fn entryRect(self: *const StatusbarPart, id: []const u8) ?ui.Rect {
        const entry = self.model.findEntry(id) orelse return null;
        if (self.model.isHidden(id)) return null;
        const node = self.nodeFor(entry.handle) orelse return null;
        return node.content_node.boundingRect();
    }

    pub fn hitAt(self: *StatusbarPart, x: usize, y: usize) !?Hit {
        const root = self.element orelse return null;
        const window = root.ownerDocument().defaultView() orelse return null;
        const target = try window.elementFromPoint(x, y);
        if (!root.contains(target)) return null;
        if (self.handleForNode(target)) |handle| return .{ .entry = handle };
        return .part;
    }

    fn activate(self: *StatusbarPart, label: *ui.Node) void {
        const handle = self.handleForNode(label) orelse return;
        _ = self.executeEntry(handle) catch {};
    }

    fn onMouseMove(context: ?*anyopaque, event: *ui.MouseEvent) void {
        const self: *StatusbarPart = @ptrCast(@alignCast(context.?));
        self.setHovered(self.handleForNode(event.target));
    }

    fn onMouseLeave(context: ?*anyopaque, _: *ui.MouseEvent) void {
        const self: *StatusbarPart = @ptrCast(@alignCast(context.?));
        self.clearHover();
    }

    fn onMouseDown(context: ?*anyopaque, event: *ui.MouseEvent) void {
        const self: *StatusbarPart = @ptrCast(@alignCast(context.?));
        if (self.activeInput()) |input| {
            if (input.currentNode()) |node| if (node.contains(event.target)) return;
        }
        self.clearHover();
        const handle = self.handleForNode(event.target);
        const toggle = self.toggle_bar orelse return;
        if (event.button == .right) {
            event.preventDefault();
            self.showContextMenu(handle, self.menus orelse return, .mouse(event), toggle) catch {};
        } else if (event.button == .left) {
            // Rendering replaces the focused label node synchronously; keep
            // the browser default press action from blurring the replacement.
            event.preventDefault();
            toggle.layout_service.focusPart(.statusbar);
            self.setFocused(handle);
        }
    }

    fn focusLabel(self: *StatusbarPart) void {
        if (self.activeInput() != null) return;
        if (self.focusedHandle()) |handle| {
            const entry = self.nodeFor(handle) orelse return;
            _ = entry.label_node.focus();
        } else if (self.element) |root| {
            const doc = root.ownerDocument();
            // StatusbarPart.focus(false) returns focus to the bar itself.
            // Only blur when the workbench has moved to a different part.
            if (self.render_options.part_focused) {
                _ = root.focus();
            } else if (root.contains(doc.focusedElement())) doc.blur();
        }
    }

    //#endregion

    //#region Rendering

    pub fn render(self: *StatusbarPart, rect: ui.Rect, options: RenderOptions) !void {
        const x = rect.x.snap();
        const y = rect.y.snap();
        const width = rect.w.snap();
        if (width == 0 or rect.h.snap() == 0) return;
        self.rect = ui.Rect.fromFloats(@floatFromInt(x), @floatFromInt(y), @floatFromInt(width), 1);

        const parent = self.base.getContainer() orelse return;
        const doc = parent.ownerDocument();
        const window = doc.defaultView() orelse return;
        self.removeTooltip();
        self.nodes.clearRetainingCapacity();
        if (self.hovered) |handle| {
            if (self.model.findByHandle(handle) == null) self.clearHover();
        }

        const override = self.activeStyleOverride();
        var background: ui.Color = if (self.desktop_frame)
            theme_colors_mod.windowBackground(self.theme)
        else if (options.no_folder)
            self.color("statusBar.noFolderBackground", status_no_folder)
        else
            self.color("statusBar.background", status_standard);
        var foreground: ui.Color = self.color("statusBar.foreground", status_foreground);
        if (override) |value| {
            if (value.background) |rgb| background = colorFromRgb(rgb);
            if (value.foreground) |rgb| foreground = colorFromRgb(rgb);
        }

        const root = self.element orelse blk: {
            const node = try doc.createElement(.div);
            node.setFocusable(true);
            try node.setTabIndex(0);
            _ = try parent.appendChild(node);
            try node.addEventListener(.{ .context = self, .mouse_move = onMouseMove, .mouse_leave = onMouseLeave, .mouse_down = onMouseDown });
            self.element = node.retain();
            break :blk node;
        };
        const bounds = self.base.bounds orelse ui.Rect{};
        const restore_input_focus = if (self.activeInput()) |box|
            box.currentNode() == null or box.currentNode() == doc.focusedElement()
        else
            false;
        const is_gui = doc.viewport.mode == .gui;
        root.clearChildren();
        try root.setStyle(.{
            .position = .absolute,
            .left = .{ .cells = @floatCast(rect.floatX() - bounds.floatX()) },
            .top = .{ .cells = @floatCast(rect.floatY() - bounds.floatY()) },
            .width = .{ .cells = @floatFromInt(if (is_gui) width else width -| @min(width, 2)) },
            .display = .flex,
            .height = .{ .cells = 1 },
            .padding = if (is_gui)
                null
            else
                .{ .left = 1, .right = if (width > 1) 1 else 0 },
            .border = if (is_gui) .{ .top = 1 } else null,
            .border_style = if (is_gui) .single else null,
            .border_color = if (is_gui) self.color("statusBar.border", .{ .r = 43, .g = 43, .b = 43 }) else null,
            .font_size = if (is_gui) 12.0 else null,
            .overflow = .hidden,
            .background = background,
            .color = foreground,
            .underline = options.part_focused and !self.isEntryFocused(),
        });

        const left = try doc.createElement(.div);
        try left.setStyle(.{
            .display = .flex,
            .flex_grow = 1,
            .min_width = .{ .cells = 0 },
            .height = .{ .percent = 100 },
            .align_items = .center,
            .overflow = .hidden,
        });
        _ = try root.appendChild(left);

        const right = try doc.createElement(.div);
        try right.setStyle(.{
            .display = .flex,
            .flex_direction = .row_reverse,
            .flex_wrap = .nowrap,
            .flex_shrink = 0,
            // Leave room for the command label and caret on narrow screens.
            .max_width = if (self.input != null) .{ .cells = @floatFromInt(width -| 36) } else .{ .percent = 100 },
            .height = .{ .percent = 100 },
            .align_items = .center,
            .overflow = .hidden,
        });
        _ = try root.appendChild(right);

        var compact_left = std.AutoHashMap(EntryHandle, void).init(self.allocator);
        defer compact_left.deinit();
        var compact_right = std.AutoHashMap(EntryHandle, void).init(self.allocator);
        defer compact_right.deinit();
        try self.collectCompactFlags(&compact_left, &compact_right);

        const max_width_cells = @max((width * 40) / 100, 1);
        for (self.model.entries_list.items) |*entry| {
            if (entry.alignment != .left) continue;
            if (self.model.isHidden(entry.id) or entry.item.text().len == 0) continue;
            try self.appendItem(doc, left, entry, max_width_cells, &compact_left, &compact_right, self.isCompactHovered(entry.handle, &compact_left, &compact_right));
        }

        var index = self.model.entries_list.items.len;
        while (index > 0) {
            index -= 1;
            const entry = &self.model.entries_list.items[index];
            if (entry.alignment != .right) continue;
            if (self.model.isHidden(entry.id) or entry.item.text().len == 0) continue;
            try self.appendItem(doc, right, entry, max_width_cells, &compact_left, &compact_right, self.isCompactHovered(entry.handle, &compact_left, &compact_right));
        }

        try self.renderInput(window, restore_input_focus);
        try window.ensureLayout();
        if (options.part_focused and self.input == null) self.focusLabel();
        try self.paintTooltip(window, parent.parent orelse parent);
    }

    fn appendItem(
        self: *StatusbarPart,
        doc: *ui.Document,
        parent: *ui.Node,
        entry: *Entry,
        max_width_cells: usize,
        compact_left: *const std.AutoHashMap(EntryHandle, void),
        compact_right: *const std.AutoHashMap(EntryHandle, void),
        compact_hovered: bool,
    ) !void {
        const box = if (self.input) |input| (if (input.handle == entry.handle) input.box else null) else null;
        const nodes = try entry.item.build(doc, .{
            .input = box,
            .max_width_cells = if (box == null) max_width_cells else 0,
            .first_visible = entry.alignment == .left and entry.first_visible,
            .last_visible = entry.alignment == .right and entry.last_visible,
            .compact_left = compact_left.contains(entry.handle),
            .compact_right = compact_right.contains(entry.handle),
            .has_background = entry.item.kind() != .standard,
        }, .{
            .hovered = self.hovered == entry.handle,
            .compact_hovered = compact_hovered,
            .focused = self.model.focused_handle == entry.handle,
        });
        _ = try parent.appendChild(nodes.container);
        if (entry.item.command() != null and box == null) {
            var buffer: [48]u8 = undefined;
            try nodes.label.setAttribute("id", try std.fmt.bufPrint(&buffer, "statusbar-entry-{d}", .{entry.handle}));
            try nodes.bindCommand(self, activate);
        }
        try self.nodes.append(self.allocator, .{
            .label_node = nodes.label,
            .content_node = nodes.content,
            .handle = entry.handle,
            .container_node = nodes.container,
            .text_node = nodes.text,
        });
    }

    fn collectCompactFlags(
        self: *StatusbarPart,
        compact_left: *std.AutoHashMap(EntryHandle, void),
        compact_right: *std.AutoHashMap(EntryHandle, void),
    ) !void {
        for (self.model.entries_list.items) |entry| {
            if (self.model.isHidden(entry.id) or entry.item.text().len == 0) continue;
            const location = switch (entry.priority.primary) {
                .location => |value| value,
                .number => continue,
            };
            if (!location.compact) continue;
            const referenced = self.findVisibleHandle(location.location.id) orelse continue;
            if (location.alignment == .left) {
                try compact_left.put(referenced, {});
                try compact_right.put(entry.handle, {});
            } else {
                try compact_right.put(referenced, {});
                try compact_left.put(entry.handle, {});
            }
        }
    }

    fn findVisibleHandle(self: *const StatusbarPart, id: []const u8) ?EntryHandle {
        for (self.model.entries_list.items) |entry| {
            if (!std.mem.eql(u8, entry.id, id)) continue;
            if (self.model.isHidden(entry.id) or entry.item.text().len == 0) continue;
            return entry.handle;
        }
        return null;
    }

    fn compactGroupRoot(self: *const StatusbarPart, handle: EntryHandle) EntryHandle {
        var current = handle;
        var steps: usize = 0;
        while (steps < self.model.entries_list.items.len) : (steps += 1) {
            const entry = for (self.model.entries_list.items) |*item| {
                if (item.handle == current) break item;
            } else return current;
            const location = switch (entry.priority.primary) {
                .location => |value| value,
                .number => return current,
            };
            if (!location.compact) return current;
            const parent = self.findVisibleHandle(location.location.id) orelse return current;
            if (parent == current) return current;
            current = parent;
        }
        return current;
    }

    /// Upstream `compactEntryGroups`: hovering any entry in a compact group
    /// highlights the hovered entry with `statusBarItem.compactHoverBackground`
    /// and every other member of that group with `statusBarItem.hoverBackground`.
    fn isCompactHovered(
        self: *const StatusbarPart,
        handle: EntryHandle,
        compact_left: *const std.AutoHashMap(EntryHandle, void),
        compact_right: *const std.AutoHashMap(EntryHandle, void),
    ) bool {
        const hovered_handle = self.hovered orelse return false;
        if (!compact_left.contains(hovered_handle) and !compact_right.contains(hovered_handle)) return false;
        if (!compact_left.contains(handle) and !compact_right.contains(handle)) return false;
        return self.compactGroupRoot(hovered_handle) == self.compactGroupRoot(handle);
    }

    fn removeTooltip(self: *StatusbarPart) void {
        if (self.tooltip) |node| {
            node.remove();
            node.release();
            self.tooltip = null;
        }
    }

    fn paintTooltip(self: *StatusbarPart, window: *ui.Window, parent: *ui.Node) !void {
        const handle = self.hovered orelse return;
        const entry = self.model.findByHandle(handle) orelse return;
        const text = entry.item.tooltip() orelse return;
        const node_entry = self.nodeFor(handle) orelse return;
        const global_x = node_entry.text_node.boundingRect().x.snap();
        const tooltip_width = @min(
            parent.ownerDocument().cols,
            parent.ownerDocument().measureText(text) + 2,
        );
        if (tooltip_width <= 2 or parent.ownerDocument().rows == 0) return;
        const row = self.rect.y.snap();
        if (row == 0) return;
        const x = @min(global_x, parent.ownerDocument().cols - tooltip_width);
        const doc = parent.ownerDocument();
        const node = try doc.createElement(.div);
        const foreground = self.color("editorWidget.foreground", tooltip_foreground);
        try node.setStyle(.{
            .position = .absolute,
            .left = .{ .cells = @floatFromInt(x) },
            .top = .{ .cells = @floatFromInt(row - 1) },
            .width = .{ .cells = @floatFromInt(tooltip_width) },
            .height = .{ .cells = 1 },
            .padding = .{ .left = 1, .right = 1 },
            .white_space = .pre,
            .background = self.color("editorWidget.background", tooltip_background),
            .color = foreground,
            .overflow = .hidden,
        });
        _ = try node.appendChild(try doc.createText(text));
        _ = try parent.appendChild(node);
        self.tooltip = node.retain();
        try window.ensureLayout();
    }

    fn nodeFor(self: *const StatusbarPart, handle: EntryHandle) ?NodeEntry {
        for (self.nodes.items) |entry| {
            if (entry.handle == handle) return entry;
        }
        return null;
    }

    //#endregion

    fn baseEntry(self: *StatusbarPart, handle: EntryHandle) ?*BaseEntry {
        for (self.base_entries.items) |*base| {
            if (base.handle == handle) return base;
        }
        return null;
    }

    fn withEntryOverride(self: *const StatusbarPart, entry: StatusbarEntry, id: []const u8) StatusbarEntry {
        if (self.activeOverrideFor(id)) |override| {
            return statusbar.applyEntryOverride(entry, override);
        }
        return entry;
    }

    fn activeOverrideFor(self: *const StatusbarPart, id: []const u8) ?StatusbarEntryOverride {
        var index = self.entry_overrides.items.len;
        while (index > 0) {
            index -= 1;
            const entry = self.entry_overrides.items[index];
            if (!entry.active) continue;
            if (std.mem.eql(u8, entry.id, id)) return entry.override;
        }
        return null;
    }

    fn reapplyForId(self: *StatusbarPart, id: []const u8) void {
        for (self.base_entries.items) |*base| {
            const entry = self.model.findByHandle(base.handle) orelse continue;
            if (!std.mem.eql(u8, entry.id, id)) continue;
            _ = self.model.update(base.handle, self.withEntryOverride(base.entry, id));
        }
    }
};

fn resolvePriority(id: []const u8, input: PriorityInput) StatusbarEntryPriority {
    const secondary: f64 = @floatFromInt(hash.stringHashU32(id));
    return switch (input) {
        .number => |number| .{
            .primary = .{ .number = number },
            .secondary = secondary,
        },
        .location => |location| .{
            .primary = .{ .location = location },
            .secondary = secondary,
        },
        .priority => |priority| priority,
    };
}

fn statusbarTheme(palette: ?*const theme_colors_mod.ThemeColors) item_mod.Theme {
    const colors = palette orelse return item_mod.Theme.dark();
    return .{
        .icons = colors.icons,
        .standard_hover_background = colors.color("statusBarItem.hoverBackground", .{ 55, 55, 55 }),
        .compact_hover_background = colors.color("statusBarItem.compactHoverBackground", .{ 75, 75, 75 }),
        .prominent = .{
            .background = colors.color("statusBarItem.prominentBackground", .{ 0, 61, 102 }),
            .foreground = colors.color("statusBarItem.prominentForeground", .{ 255, 255, 255 }),
            .hover_background = colors.color("statusBarItem.prominentHoverBackground", .{ 0, 91, 132 }),
            .hover_foreground = colors.color("statusBarItem.prominentHoverForeground", .{ 255, 255, 255 }),
        },
        .warning = .{
            .background = colors.color("statusBarItem.warningBackground", .{ 90, 74, 0 }),
            .foreground = colors.color("statusBarItem.warningForeground", .{ 255, 255, 255 }),
            .hover_background = colors.color("statusBarItem.warningHoverBackground", .{ 120, 104, 30 }),
            .hover_foreground = colors.color("statusBarItem.warningHoverForeground", .{ 255, 255, 255 }),
        },
        .@"error" = .{
            .background = colors.color("statusBarItem.errorBackground", .{ 90, 29, 29 }),
            .foreground = colors.color("statusBarItem.errorForeground", .{ 255, 255, 255 }),
            .hover_background = colors.color("statusBarItem.errorHoverBackground", .{ 120, 59, 59 }),
            .hover_foreground = colors.color("statusBarItem.errorHoverForeground", .{ 255, 255, 255 }),
        },
        .remote = .{
            .background = colors.color("statusBarItem.remoteBackground", .{ 0, 122, 204 }),
            .foreground = colors.color("statusBarItem.remoteForeground", .{ 255, 255, 255 }),
            .hover_background = colors.color("statusBarItem.remoteHoverBackground", .{ 30, 152, 234 }),
            .hover_foreground = colors.color("statusBarItem.remoteHoverForeground", .{ 255, 255, 255 }),
        },
        .offline = .{
            .background = colors.color("statusBarItem.offlineBackground", .{ 108, 23, 23 }),
            .foreground = colors.color("statusBarItem.offlineForeground", .{ 255, 255, 255 }),
            .hover_background = colors.color("statusBarItem.offlineHoverBackground", .{ 138, 53, 53 }),
            .hover_foreground = colors.color("statusBarItem.offlineHoverForeground", .{ 255, 255, 255 }),
        },
    };
}

fn colorFromRgb(rgb: [3]u8) ui.Color {
    return .{ .r = rgb[0], .g = rgb[1], .b = rgb[2] };
}

/// Single-window TUI service. The browser service also creates auxiliary and
/// scoped parts; this port has one main part because the TUI has no multi-window
/// or auxiliary status-bar surfaces.
pub const StatusbarService = struct {
    allocator: Allocator,
    main_part: *StatusbarPart,
    hint: ?EntryAccessor = null,
    hint_buf: [256]u8 = undefined,

    pub fn init(allocator: Allocator) !StatusbarService {
        const part = try allocator.create(StatusbarPart);
        errdefer allocator.destroy(part);
        part.* = try StatusbarPart.init(allocator);
        return .{ .allocator = allocator, .main_part = part };
    }

    pub fn initWithStorage(allocator: Allocator, storage: @import("../../../../platform/storage/common/storage.zig").IStorageService) !StatusbarService {
        var service = try init(allocator);
        errdefer service.deinit();
        try service.main_part.model.bindStorage(storage);
        return service;
    }

    pub fn deinit(self: *StatusbarService) void {
        self.main_part.deinit();
        self.allocator.destroy(self.main_part);
    }

    pub fn interface(self: *StatusbarService) @import("../../../services/statusbar/browser/statusbar.zig").IStatusbarService {
        return .{
            .context = self,
            .focus_fn = focusContext,
            .focus_next_entry = focusNextContext,
            .focus_previous_entry = focusPreviousContext,
            .is_entry_focused = isEntryFocusedContext,
            .execute_focused = executeFocusedContext,
            .show_hint = showHintContext,
        };
    }

    fn showHintContext(context: *anyopaque, message: []const u8) void {
        const self: *StatusbarService = @ptrCast(@alignCast(context));
        self.showHint(message);
    }

    fn focusContext(context: *anyopaque, preserve: bool) void {
        const self: *StatusbarService = @ptrCast(@alignCast(context));
        self.main_part.focus(preserve);
    }

    fn focusNextContext(context: *anyopaque) void {
        const self: *StatusbarService = @ptrCast(@alignCast(context));
        _ = self.main_part.focusNextEntry();
    }

    fn focusPreviousContext(context: *anyopaque) void {
        const self: *StatusbarService = @ptrCast(@alignCast(context));
        _ = self.main_part.focusPreviousEntry();
    }

    fn isEntryFocusedContext(context: *anyopaque) bool {
        const self: *StatusbarService = @ptrCast(@alignCast(context));
        return self.main_part.isEntryFocused();
    }

    fn executeFocusedContext(context: *anyopaque) !void {
        const self: *StatusbarService = @ptrCast(@alignCast(context));
        _ = try self.main_part.executeFocused();
    }

    pub fn model(self: *StatusbarService) *StatusbarModel {
        return &self.main_part.model;
    }

    pub fn addEntry(
        self: *StatusbarService,
        entry: StatusbarEntry,
        id: []const u8,
        alignment: StatusbarAlignment,
        priority: PriorityInput,
    ) !EntryAccessor {
        return self.main_part.addEntry(entry, id, alignment, priority);
    }

    /// Reserve the terminal entry in registration order. Empty entries
    /// are skipped by both layout and keyboard navigation.
    pub fn initStatusHint(self: *StatusbarService) !void {
        if (self.hint != null) return;
        self.hint = try self.addEntry(.{ .name = "Source Control", .text = "" }, "workbench.hint", .right, .{ .number = 0 });
    }

    pub fn setStatusHint(self: *StatusbarService, comptime fmt: []const u8, args: anytype) void {
        // The entry borrows its text. A failed format must leave it intact.
        var buffer: [256]u8 = undefined;
        const message = std.fmt.bufPrint(&buffer, fmt, args) catch return;
        self.showHint(message);
    }

    pub fn showHint(self: *StatusbarService, message: []const u8) void {
        const accessor = self.hint orelse return;
        if (message.len > self.hint_buf.len) return;
        const text = self.hint_buf[0..message.len];
        std.mem.copyForwards(u8, text, message);
        accessor.update(.{ .name = "Source Control", .text = text });
    }

    pub fn setCommandServices(self: *StatusbarService, services: item_mod.CommandServices) void {
        self.main_part.command_services = services;
    }

    pub fn overrideEntry(self: *StatusbarService, id: []const u8, override: StatusbarEntryOverride) !EntryOverrideHandle {
        return self.main_part.overrideEntry(id, override);
    }

    pub fn overrideStyle(self: *StatusbarService, style: StatusbarStyleOverride) !StyleOverrideHandle {
        return self.main_part.overrideStyle(style);
    }

    pub fn updateEntryVisibility(self: *StatusbarService, id: []const u8, visible: bool) void {
        self.main_part.updateEntryVisibility(id, visible);
    }

    pub fn isEntryVisible(self: *StatusbarService, id: []const u8) bool {
        return self.main_part.isEntryVisible(id);
    }
};

test "StatusbarPart: flex layout, hit testing and focus" {
    var window = try ui.Window.init(std.testing.allocator, .{ .cols = 20, .rows = 1 });
    defer window.deinit();
    const doc = window.document();
    doc.setRoot(try doc.createElement(.div));
    var part = try StatusbarPart.init(std.testing.allocator);
    defer part.deinit();
    try part.base.create(doc.root.?);

    const left = try part.addEntry(.{ .name = "left", .text = "L" }, "left", .left, .{ .number = 3 });
    _ = left;
    const right = try part.addEntry(.{ .name = "right", .text = "R" }, "right", .right, .{ .number = 1 });
    _ = right;

    try part.render(ui.Rect.fromFloats(0, 0, 20, 1), .{});

    try window.paintFrame();
    const row = try window.grid().rowText(std.testing.allocator, 0);
    defer std.testing.allocator.free(row);
    try std.testing.expect(std.mem.indexOf(u8, row, "L") != null);
    try std.testing.expect(std.mem.indexOf(u8, row, "R") != null);
    try std.testing.expect(try part.hitAt(1, 0) != null);

    const focused = part.focusNextEntry().?;
    try std.testing.expectEqualStrings("left", focused.id);
}

test "StatusbarPart: hidden entries are omitted and overrides update text" {
    var window = try ui.Window.init(std.testing.allocator, .{ .cols = 12, .rows = 1 });
    defer window.deinit();
    const doc = window.document();
    doc.setRoot(try doc.createElement(.div));
    var part = try StatusbarPart.init(std.testing.allocator);
    defer part.deinit();
    try part.base.create(doc.root.?);
    const accessor = try part.addEntry(.{ .name = "a", .text = "A" }, "a", .left, .{ .number = 1 });

    try part.render(ui.Rect.fromFloats(0, 0, 12, 1), .{});

    try window.paintFrame();
    const text = try window.grid().rowText(std.testing.allocator, 0);
    defer std.testing.allocator.free(text);
    try std.testing.expect(std.mem.indexOf(u8, text, "A") != null);

    accessor.update(.{ .name = "a", .text = "B" });
    part.updateEntryVisibility("a", false);
    try part.render(ui.Rect.fromFloats(0, 0, 12, 1), .{});
    try window.paintFrame();
    const hidden = try window.grid().rowText(std.testing.allocator, 0);
    defer std.testing.allocator.free(hidden);
    try std.testing.expect(std.mem.indexOf(u8, hidden, "B") == null);
}

test "StatusbarPart: command entries request the pointer shape" {
    var window = try ui.Window.init(std.testing.allocator, .{ .cols = 20, .rows = 1 });
    defer window.deinit();
    const doc = window.document();
    doc.setRoot(try doc.createElement(.div));
    var part = try StatusbarPart.init(std.testing.allocator);
    defer part.deinit();
    try part.base.create(doc.root.?);
    _ = try part.addEntry(
        .{ .name = "cmd", .text = "C", .command = .{ .id = "test.cmd" } },
        "cmd",
        .left,
        .{ .number = 1 },
    );

    try part.render(ui.Rect.fromFloats(0, 0, 20, 1), .{});

    try window.paintFrame();

    const entry = part.nodes.items[0];
    const rect = entry.label_node.boundingRect();
    try std.testing.expect(rect.w.snap() > 0);
    try std.testing.expectEqual(ui.Pointer.pointer, (try window.pointerAt(rect.x.snap(), 0)).?);
    try std.testing.expectEqual(ui.Pointer.default, (try window.pointerAt(19, 0)) orelse .default);
}

test "StatusbarPart: window rendering follows layout and workspace state events" {
    const allocator = std.testing.allocator;
    const workspace = try StatusbarPart.WorkspaceContextService.initEmpty(allocator, "test");
    defer workspace.deinit();
    var window = try ui.Window.init(allocator, .{ .cols = 20, .rows = 2 });
    defer window.deinit();
    var output: std.Io.Writer.Allocating = .init(allocator);
    defer output.deinit();
    const doc = window.document();
    doc.setRoot(try doc.createElement(.div));
    {
        var part = try StatusbarPart.init(allocator);
        defer part.deinit();
        try part.attachWindow(&window);
        try part.bindWorkspace(workspace);
        try part.base.create(doc.root.?);
        part.base.layout(20, 1, 1, 0);
        try window.render(&output.writer, .{});
        const root = part.element.?;
        try std.testing.expectEqual(status_no_folder, root.style().background.?);
        try std.testing.expectEqual(@as(usize, 1), part.rect.y.snap());
        try workspace.addFolder("project");
        part.setPartFocused(true);
        try window.render(&output.writer, .{});
        try std.testing.expectEqual(root, part.element.?);
        try std.testing.expectEqual(status_standard, root.style().background.?);
        try std.testing.expect(root.style().underline.?);

        const a = try part.addEntry(.{ .name = "First", .text = "A" }, "a", .left, .{ .number = 2 });
        const b = try part.addEntry(.{ .name = "Second", .text = "B" }, "b", .left, .{ .number = 1 });
        try window.render(&output.writer, .{});
        _ = part.focusNextEntry();
        try window.render(&output.writer, .{});
        try std.testing.expect(!root.style().underline.?);
        try std.testing.expect(part.nodeFor(a.handle).?.label_node.style().underline.?);
        _ = part.focusNextEntry();
        try window.render(&output.writer, .{});
        try std.testing.expect(!part.nodeFor(a.handle).?.label_node.style().underline.?);
        try std.testing.expect(part.nodeFor(b.handle).?.label_node.style().underline.?);

        // Context menu actions change visibility directly on the model.
        part.model.hide("b");
        try window.render(&output.writer, .{});
        try std.testing.expect(part.nodeFor(b.handle) == null);
        try std.testing.expect(root.style().underline.?);
        part.model.show("b");
        a.update(.{ .name = "First", .text = "new" });
        try window.render(&output.writer, .{});
        try std.testing.expect(part.nodeFor(b.handle) != null);
        try std.testing.expectEqualStrings("new", part.nodeFor(a.handle).?.text_node.textData());
        const retained = part.nodeFor(a.handle).?.label_node.retain();
        defer retained.release();
        try window.render(&output.writer, .{});
        try std.testing.expectEqual(retained, part.nodeFor(a.handle).?.label_node);
        b.dispose();
    }
    try workspace.setConfiguration("project.code-workspace");
    try window.render(&output.writer, .{});
}

test "StatusbarPart: input entry shrinks and scrolls caret on narrow resize" {
    const allocator = std.testing.allocator;
    var window = try ui.Window.init(allocator, .{ .cols = 140, .rows = 1 });
    defer window.deinit();
    const doc = window.document();
    doc.setRoot(try doc.createElement(.div));
    var part = try StatusbarPart.init(allocator);
    defer part.deinit();
    try part.base.create(doc.root.?);

    _ = try part.addEntry(.{ .name = "problems", .text = " 0  0" }, "problems", .left, .{ .number = 3 });
    _ = try part.addEntry(.{ .name = "mode", .text = "-- NORMAL --" }, "mode", .left, .{ .number = 2 });
    const prompt = try part.addEntry(.{ .name = "cmd", .text = ":" }, "cmd", .left, .{ .number = 1 });
    _ = try part.addEntry(.{ .name = "pos", .text = "Ln 1, Col 9  Spaces: 4  UTF-8  LF  Plain Text" }, "pos", .right, .{ .number = 1 });

    var box = ui.InputBox.init(allocator);
    defer box.deinit();
    box.borderless = true;
    const value = "e abcdefghijklmnopqrstuvwxyz0123456789abcdefghijZ";
    try box.setValue(value);
    box.select(.{ .start = value.len - 1, .end = value.len - 1 });
    part.setInput(prompt.handle, &box);

    try part.render(ui.Rect.fromFloats(0, 0, 140, 1), .{});
    try window.paintFrame();

    // Shrinking the viewport must shrink the flex input container so InputBox
    // scrolls horizontally to keep the caret and trailing "Z" visible.
    try window.resize(80, 1);
    try part.render(ui.Rect.fromFloats(0, 0, 80, 1), .{});
    try window.paintFrame();

    const row = try window.grid().rowText(allocator, 0);
    defer allocator.free(row);
    try std.testing.expect(std.mem.indexOfScalar(u8, row, 'Z') != null);
    const cursor = window.grid().text_cursor orelse return error.TestExpectedTextCursor;
    try std.testing.expectEqual(@as(usize, 0), cursor.row);
    try std.testing.expectEqual(@as(u21, 'Z'), window.grid().cluster[window.grid().index(cursor.col, cursor.row)]);
}
