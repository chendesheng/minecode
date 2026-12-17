// Port of the single-window part registration, visibility and settings contracts
// from `src/vs/workbench/services/layout/browser/layoutService.ts`.
// A terminal uses cell geometry and one main window for every part.
const std = @import("std");
const ui = @import("ui");
const configuration = @import("../../../../platform/configuration/common/configuration.zig");

const Part = @import("../../../browser/part.zig").Part;
const IDisposable = @import("../../../../base/common/lifecycle.zig").IDisposable;
const Emitter = @import("../../../../base/common/event.zig").Emitter;

pub const IViewSize = struct { width: usize = 0, height: usize = 0 };

pub const IPartVisibilityChangeEvent = struct { part_id: Parts, visible: bool };

pub const layout_service_id = @import("../../../../platform/instantiation/common/instantiation.zig").ServiceIdentifier(IWorkbenchLayoutService, "layoutService");

pub const Direction = @import("../../../../base/browser/ui/grid/grid.zig").Direction;

pub const IWorkbenchLayoutService = struct {
    /// Platform consumers receive this subset of the same layout instance.
    base: @import("../../../../platform/layout/browser/layoutService.zig").ILayoutService,
    context: *anyopaque,
    layout_fn: *const fn (*anyopaque) void,
    get_side_bar_position: *const fn (*anyopaque) Position,
    get_panel_position: *const fn (*anyopaque) Position,
    set_panel_position: *const fn (*anyopaque, Position) anyerror!void,
    get_panel_alignment: *const fn (*anyopaque) PanelAlignment,
    set_panel_alignment: *const fn (*anyopaque, PanelAlignment) anyerror!void,
    on_did_change_panel_position: *Emitter(Position),
    on_did_change_panel_alignment: *Emitter(PanelAlignment),
    get_visible_neighbor_part: *const fn (*anyopaque, Parts, Direction) ?Parts,
    get_container: *const fn (*anyopaque, ?Parts) ?*ui.Node,
    get_part_bounds: *const fn (*anyopaque, Parts) ?ui.Rect,
    get_size: *const fn (*anyopaque, Parts) IViewSize,
    set_size: *const fn (*anyopaque, Parts, IViewSize) anyerror!void,
    resize_part: *const fn (*anyopaque, Parts, isize, isize) anyerror!void,
    register_part: *const fn (*anyopaque, *Part) anyerror!IDisposable,
    set_part_hidden: *const fn (*anyopaque, bool, Parts) anyerror!void,
    is_visible: *const fn (*anyopaque, Parts) bool,
    has_focus: *const fn (*anyopaque, Parts) bool,
    focus_part: *const fn (*anyopaque, Parts) void,
    on_did_change_part_visibility: *Emitter(IPartVisibilityChangeEvent),
    on_did_change_zen_mode: *Emitter(bool),
    on_did_change_main_editor_centered: *Emitter(bool),
    on_did_change_panel_maximized: *Emitter(bool),
    is_panel_maximized: *const fn (*anyopaque) bool,
    toggle_maximized_panel: *const fn (*anyopaque) anyerror!void,
    toggle_zen_mode: *const fn (*anyopaque) anyerror!void,
    is_zen_mode_active: *const fn (*anyopaque) bool,
    is_main_editor_centered: *const fn (*anyopaque) bool,
    center_main_editor_layout: *const fn (*anyopaque, bool) anyerror!void,

    pub fn getSideBarPosition(self: @This()) Position {
        return self.get_side_bar_position(self.context);
    }

    pub fn getPanelPosition(self: @This()) Position {
        return self.get_panel_position(self.context);
    }

    pub fn setPanelPosition(self: @This(), position: Position) !void {
        try self.set_panel_position(self.context, position);
    }

    pub fn getPanelAlignment(self: @This()) PanelAlignment {
        return self.get_panel_alignment(self.context);
    }

    pub fn setPanelAlignment(self: @This(), alignment: PanelAlignment) !void {
        try self.set_panel_alignment(self.context, alignment);
    }

    pub fn getVisibleNeighborPart(self: @This(), part: Parts, direction: Direction) ?Parts {
        return self.get_visible_neighbor_part(self.context, part, direction);
    }

    pub fn getContainer(self: @This(), part: ?Parts) ?*ui.Node {
        return self.get_container(self.context, part);
    }

    /// Terminal equivalent of the part container's client rect. Read the
    /// last grid layout without forcing DOM layout during a paint callback.
    pub fn getPartBounds(self: @This(), part: Parts) ?ui.Rect {
        return self.get_part_bounds(self.context, part);
    }

    pub fn layout(self: @This()) void {
        self.layout_fn(self.context);
    }

    pub fn getSize(self: @This(), part: Parts) IViewSize {
        return self.get_size(self.context, part);
    }

    pub fn setSize(self: @This(), part: Parts, size: IViewSize) !void {
        try self.set_size(self.context, part, size);
    }

    pub fn resizePart(self: @This(), part: Parts, width_delta: isize, height_delta: isize) !void {
        try self.resize_part(self.context, part, width_delta, height_delta);
    }

    pub fn isPanelMaximized(self: @This()) bool {
        return self.is_panel_maximized(self.context);
    }

    pub fn toggleMaximizedPanel(self: @This()) !void {
        try self.toggle_maximized_panel(self.context);
    }

    pub fn toggleZenMode(self: @This()) !void {
        try self.toggle_zen_mode(self.context);
    }

    pub fn isMainEditorLayoutCentered(self: @This()) bool {
        return self.is_main_editor_centered(self.context);
    }

    pub fn centerMainEditorLayout(self: @This(), centered: bool) !void {
        try self.center_main_editor_layout(self.context, centered);
    }

    pub fn registerPart(self: @This(), part: *Part) !IDisposable {
        return self.register_part(self.context, part);
    }
    pub fn setPartHidden(self: @This(), hidden: bool, part: Parts) !void {
        try self.set_part_hidden(self.context, hidden, part);
    }
    pub fn hasFocus(self: @This(), part: Parts) bool {
        return self.has_focus(self.context, part);
    }
    pub fn focusPart(self: @This(), part: Parts) void {
        self.focus_part(self.context, part);
    }
    pub fn isVisible(self: @This(), part: Parts) bool {
        return self.is_visible(self.context, part);
    }
};

/// Horizontal workbench constraints use the sidebar's 170 px / 10 columns
/// scale. Round minimums up so a fractional column still reserves space.
pub fn widthInCells(pixels: usize) usize {
    return std.math.divCeil(usize, pixels, 17) catch unreachable;
}

/// Upstream `Parts`. The terminal paints the same single-window parts.
pub const Parts = enum {
    titlebar,
    banner,
    activitybar,
    sidebar,
    editor,
    panel,
    auxiliarybar,
    statusbar,
};

/// Upstream `Position`: the side bar position and the panel position.
pub const Position = enum { left, right, top, bottom };

pub fn isHorizontal(position: Position) bool {
    return position == .top or position == .bottom;
}

pub const PanelAlignment = enum { left, right, center, justify };

/// Upstream `ActivityBarPosition`. The terminal shell supports every value:
/// `default` is the vertical rail left of the side bar, `top`/`bottom` move the
/// activity bar into the side bar title area as a composite bar, `hidden` keeps
/// the side bar title label but removes the activity entries.
pub const ActivityBarPosition = enum {
    default,
    top,
    bottom,
    hidden,
};

/// Upstream `LayoutSettings` ids read by the terminal shell.
pub const LayoutSettings = struct {
    pub const sidebar_position = "workbench.sideBar.location";
    pub const panel_opens_maximized = "workbench.panel.opensMaximized";
    pub const panel_position = "workbench.panel.defaultLocation";
    pub const panel_show_labels = "workbench.panel.showLabels";
    pub const status_bar_visible = "workbench.statusBar.visible";
    pub const always_show_header_actions = "workbench.view.alwaysShowHeaderActions";
    pub const activity_bar_location = "workbench.activityBar.location";
    pub const activity_bar_auto_hide = "workbench.activityBar.autoHide";
    pub const activity_bar_compact = "workbench.activityBar.compact";
    pub const editor_tabs_mode = "workbench.editor.showTabs";
    pub const editor_centered_layout_auto_resize = "workbench.editor.centeredLayoutAutoResize";
};

/// Upstream `EditorTabsMode` (`workbench.editor.showTabs` and
/// `zenMode.showTabs`).
pub const EditorTabsMode = enum { multiple, single, none };

/// Upstream `ZenModeSettings` ids.
pub const ZenModeSettings = struct {
    pub const show_tabs = "zenMode.showTabs";
    pub const hide_line_numbers = "zenMode.hideLineNumbers";
    pub const hide_status_bar = "zenMode.hideStatusBar";
    pub const hide_activity_bar = "zenMode.hideActivityBar";
    pub const center_layout = "zenMode.centerLayout";
    pub const full_screen = "zenMode.fullScreen";
    pub const restore = "zenMode.restore";
    pub const silent_notifications = "zenMode.silentNotifications";
};

pub const PartOpensMaximizedOptions = enum { always, never, preserve };

/// Layout and sidebar settings with upstream defaults.
pub const LayoutSettingsValues = struct {
    sidebar_position: Position = .left,
    panel_opens_maximized: PartOpensMaximizedOptions = .preserve,
    panel_position: Position = .bottom,
    panel_show_labels: bool = true,
    status_bar_visible: bool = true,
    activity_bar_location: ActivityBarPosition = .default,
    activity_bar_auto_hide: bool = false,
    activity_bar_compact: bool = false,
    always_show_header_actions: bool = false,

    /// Reads the layout settings for `resource` (the workspace folder).
    ///
    /// Terminal adaptation: the port's configuration service only resolves the
    /// folder-level `.minecode/settings.json` layer for a resource inside the
    /// folder, so the workbench passes its workspace root; upstream
    /// `getValue(key)` resolves the window-level setting without a resource.
    pub fn load(configuration_service: ?configuration.IConfigurationService, resource: ?[]const u8) LayoutSettingsValues {
        var values = LayoutSettingsValues{};
        const config = configuration_service orelse return values;
        const overrides: configuration.Overrides = if (resource) |path| .{ .resource = path } else .{};
        if (config.getValueWithOverrides(LayoutSettings.sidebar_position, overrides)) |v| {
            if (v.* == .string and std.mem.eql(u8, v.string, "right")) values.sidebar_position = .right;
        }
        if (config.getValueWithOverrides(LayoutSettings.panel_show_labels, overrides)) |value| {
            if (value.* == .bool) values.panel_show_labels = value.bool;
        }
        if (config.getValueWithOverrides(LayoutSettings.panel_position, overrides)) |value| {
            if (value.* == .string) values.panel_position = std.meta.stringToEnum(Position, value.string) orelse .bottom;
        }
        if (config.getValueWithOverrides(LayoutSettings.panel_opens_maximized, overrides)) |value| {
            if (value.* == .string) values.panel_opens_maximized = std.meta.stringToEnum(PartOpensMaximizedOptions, value.string) orelse .preserve;
        }
        if (config.getValueWithOverrides(LayoutSettings.status_bar_visible, overrides)) |value| {
            if (value.* == .bool) values.status_bar_visible = value.bool;
        }
        if (config.getValueWithOverrides(LayoutSettings.activity_bar_location, overrides)) |value| {
            values.activity_bar_location = activityBarPosition(value.*, .default);
        }
        if (config.getValueWithOverrides(LayoutSettings.activity_bar_auto_hide, overrides)) |value| {
            if (value.* == .bool) values.activity_bar_auto_hide = value.bool;
        }
        values.always_show_header_actions = config.getBool(LayoutSettings.always_show_header_actions, false);
        if (config.getValueWithOverrides(LayoutSettings.activity_bar_compact, overrides)) |value| {
            if (value.* == .bool) values.activity_bar_compact = value.bool;
        }
        return values;
    }
};

pub fn activityBarPosition(value: std.json.Value, fallback: ActivityBarPosition) ActivityBarPosition {
    if (value != .string) return fallback;
    if (std.mem.eql(u8, value.string, "default")) return .default;
    if (std.mem.eql(u8, value.string, "top")) return .top;
    if (std.mem.eql(u8, value.string, "bottom")) return .bottom;
    if (std.mem.eql(u8, value.string, "hidden")) return .hidden;
    return fallback;
}

pub fn editorTabsMode(value: std.json.Value, fallback: EditorTabsMode) EditorTabsMode {
    if (value != .string) return fallback;
    if (std.mem.eql(u8, value.string, "multiple")) return .multiple;
    if (std.mem.eql(u8, value.string, "single")) return .single;
    if (std.mem.eql(u8, value.string, "none")) return .none;
    return fallback;
}

test "layoutService: activity bar position values and defaults" {
    var values = LayoutSettingsValues{};
    try std.testing.expectEqual(ActivityBarPosition.default, values.activity_bar_location);
    try std.testing.expect(!values.activity_bar_auto_hide);
    try std.testing.expect(!values.activity_bar_compact);

    values = LayoutSettingsValues.load(null, null);
    try std.testing.expectEqual(ActivityBarPosition.default, values.activity_bar_location);

    try std.testing.expectEqual(ActivityBarPosition.top, activityBarPosition(.{ .string = "top" }, .default));
    try std.testing.expectEqual(ActivityBarPosition.bottom, activityBarPosition(.{ .string = "bottom" }, .default));
    try std.testing.expectEqual(ActivityBarPosition.hidden, activityBarPosition(.{ .string = "hidden" }, .default));
    try std.testing.expectEqual(ActivityBarPosition.default, activityBarPosition(.{ .string = "sideways" }, .default));
    try std.testing.expectEqual(ActivityBarPosition.top, activityBarPosition(.{ .integer = 1 }, .top));
}

test "layoutService: editor tabs mode values and defaults" {
    try std.testing.expectEqual(EditorTabsMode.multiple, editorTabsMode(.{ .string = "multiple" }, .none));
    try std.testing.expectEqual(EditorTabsMode.single, editorTabsMode(.{ .string = "single" }, .multiple));
    try std.testing.expectEqual(EditorTabsMode.none, editorTabsMode(.{ .string = "none" }, .multiple));
    try std.testing.expectEqual(EditorTabsMode.multiple, editorTabsMode(.{ .string = "bogus" }, .multiple));
    try std.testing.expectEqual(EditorTabsMode.none, editorTabsMode(.{ .bool = true }, .none));
}
