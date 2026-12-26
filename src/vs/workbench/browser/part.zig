// Port of the grid-view contract in `src/vs/workbench/browser/part.ts`.
// Dimensions and content positions are terminal cells in the single main window.
const std = @import("std");
const ui = @import("ui");
const Emitter = @import("../../base/common/event.zig").Emitter;
const IDisposable = @import("../../base/common/lifecycle.zig").IDisposable;
const service = @import("../services/layout/browser/layoutService.zig");
const config_keys = @import("../../platform/configuration/common/configuration.zig");
const WorkspaceContextService = @import("../services/workspaces/common/workspaceContextService.zig").WorkspaceContextService;

pub const Part = struct {
    id: service.Parts,
    // Terminal parts emit the undefined-size variant of IView.onDidChange.
    on_did_change: Emitter(void),
    on_did_visibility_change: Emitter(bool),
    bounds: ?ui.Rect = null,
    parent: ?*ui.Node = null,
    decorations: ?*ui.Node = null,
    next_decoration: ?*ui.Node = null,
    placeholder: ?*ui.Node = null,
    ui_window: ?*ui.Window = null,
    title_area: ?*ui.Node = null,
    create_title_area: ?*const fn (*Part, *ui.Node) anyerror!*ui.Node = null,
    content_area: ?*ui.Node = null,
    create_content_area: ?*const fn (*Part, *ui.Node) anyerror!*ui.Node = null,
    layout_contents: ?*const fn (*Part) void = null,
    settings: ?config_keys.IConfigurationService = null,
    workspace_context: ?*const WorkspaceContextService = null,
    settings_listener: ?@import("../../base/common/event.zig").SignalSubscription = null,
    theme_listener: ?@import("../../base/common/event.zig").SignalSubscription = null,
    registration: IDisposable = .none,
    resize_primary: ?*const fn (*Part, usize) anyerror!usize = null,
    apply_position: ?*const fn (*Part, service.Position) anyerror!void = null,
    read_visible: *const fn (*const Part) bool,
    apply_visible: *const fn (*Part, bool) anyerror!void,

    // The containing Zig struct embeds its Part base at a stable address.
    pub fn init(allocator: std.mem.Allocator, id: service.Parts, comptime T: type) Part {
        const Adapter = struct {
            fn get(part: *const Part) bool {
                const parent: *const T = @alignCast(@fieldParentPtr("base", part));
                return parent.visible;
            }
            fn set(part: *Part, visible: bool) !void {
                const parent: *T = @alignCast(@fieldParentPtr("base", part));
                try parent.setVisible(visible);
            }
        };
        return .{ .id = id, .on_did_change = .init(allocator), .on_did_visibility_change = .init(allocator), .read_visible = Adapter.get, .apply_visible = Adapter.set };
    }

    pub fn register(self: *Part, layout_service: service.IWorkbenchLayoutService) !void {
        self.registration = try layout_service.registerPart(self);
    }

    pub fn create(self: *Part, parent: *ui.Node) !void {
        self.parent = parent;
        if (self.create_title_area) |create_area| self.title_area = try create_area(self, parent);
        if (self.create_content_area) |create_area| self.content_area = try create_area(self, parent);
    }

    pub fn getContainer(self: *const Part) ?*ui.Node {
        return self.parent;
    }

    pub fn layout(self: *Part, width: f64, height: f64, top: f64, left: f64) void {
        self.bounds = ui.Rect.fromFloats(left, top, width, height);
        if (self.parent) |container| {
            const style = ui.Style{
                .overflow = if (width <= 0 or height <= 0) .hidden else null,
                .position = .absolute,
                .left = .{ .cells = @floatCast(left) },
                .top = .{ .cells = @floatCast(top) },
                .width = .{ .cells = @floatCast(width) },
                .height = .{ .cells = @floatCast(height) },
            };
            if (!std.meta.eql(container.style(), style)) container.setStyle(style) catch {};
            if (self.layout_contents) |layout_contents| layout_contents(self);
        }
    }

    /// Non-interactive outlines and sashes share the part's coordinate system.
    pub fn beginDecorations(self: *Part) !void {
        const parent = self.parent.?;
        const layer = self.decorations orelse blk: {
            const node = try parent.ownerDocument().createElement(.div);
            node.setPointerEvents(false);
            try node.setStyle(.{
                .position = .absolute,
                .left = .{ .cells = 0 },
                .top = .{ .cells = 0 },
                .width = .{ .percent = 100 },
                .height = .{ .percent = 100 },
                .z_index = 100,
            });
            self.decorations = try parent.appendChild(node);
            break :blk node;
        };
        self.next_decoration = layer.firstChild();
    }

    pub fn endDecorations(self: *Part) void {
        while (self.next_decoration) |node| {
            self.next_decoration = node.nextSibling();
            node.remove();
        }
    }

    pub fn decorate(self: *Part, rect: ui.Rect, decoration: ui.dom.Decoration) !void {
        const bounds = self.bounds.?;
        const node = self.next_decoration orelse blk: {
            const layer = self.decorations.?;
            const child = try layer.appendChild(try layer.ownerDocument().createElement(.div));
            child.setPointerEvents(false);
            break :blk child;
        };
        self.next_decoration = node.nextSibling();
        const style = ui.Style{
            .position = .absolute,
            .left = .{ .cells = @floatCast(rect.floatX() - bounds.floatX()) },
            .top = .{ .cells = @floatCast(rect.floatY() - bounds.floatY()) },
            .width = .{ .cells = @floatCast(rect.floatW()) },
            .height = .{ .cells = @floatCast(rect.floatH()) },
        };
        if (!std.meta.eql(node.style(), style)) try node.setStyle(style);
        try node.setDecoration(decoration);
    }

    pub fn fireChange(self: *Part) !void {
        if (self.ui_window) |window| window.requestPresentation();
        try self.on_did_change.fire({});
    }

    pub fn setVisible(self: *Part, visible: bool) !void {
        try self.on_did_visibility_change.fire(visible);
    }

    pub fn renderPlaceholder(
        self: *Part,
        rect: ui.Rect,
        text: []const u8,
        foreground: ui.Color,
        background: ui.Color,
    ) !void {
        const parent = self.parent orelse return;
        const bounds = self.bounds orelse return;
        const width = rect.w.snap();
        const height = rect.h.snap();
        if (width == 0 or height == 0) {
            self.hidePlaceholder();
            return;
        }
        const doc = parent.ownerDocument();
        var node: *ui.Node = undefined;
        var created = false;
        if (self.placeholder) |existing| {
            if (existing.parent == parent) {
                node = existing;
            } else {
                existing.remove();
                existing.release();
                self.placeholder = null;
                node = try doc.createElement(.div);
                created = true;
            }
        } else {
            node = try doc.createElement(.div);
            created = true;
        }
        errdefer if (created) node.remove();
        try node.setStyle(.{
            .position = .absolute,
            .left = .{ .cells = @floatFromInt(rect.x.snap() -| bounds.x.snap()) },
            .top = .{ .cells = @floatFromInt(rect.y.snap() -| bounds.y.snap()) },
            .width = .{ .cells = @floatFromInt(width) },
            .height = .{ .cells = @floatFromInt(height) },
            .padding = .{ .left = 1 },
            .white_space = .pre,
            .overflow = .hidden,
            .background = background,
            .color = foreground,
        });
        if (node.firstChild()) |text_node| {
            try text_node.setTextContent(text);
        } else if (text.len > 0) {
            _ = try node.appendChild(try doc.createText(text));
        }
        if (created) {
            _ = try parent.appendChild(node);
            self.placeholder = node.retain();
        }
    }

    pub fn hidePlaceholder(self: *Part) void {
        if (self.placeholder) |node| {
            if (node.parent != null and node.style().display == null) node.setStyleField(.display, .none) catch {};
        }
    }

    /// Keep subscriptions on the part across workspace/profile replacements.
    /// Read initial settings directly and handle keyless reloads as full changes.
    pub fn bindSettings(self: *Part, binding: config_keys.IConfigurationService, workspace: *const WorkspaceContextService, comptime Owner: type, comptime keys: []const []const u8, comptime apply: anytype) !void {
        const Listener = struct {
            fn changed(change: config_keys.Change, base: *Part) !void {
                const config = base.settings orelse return;
                if (change.keys.len > 0) {
                    for (keys) |key| {
                        if (config_keys.affectsConfiguration(change, key)) break;
                    } else return;
                }
                const owner: *Owner = @fieldParentPtr("base", base);
                const folders = if (base.workspace_context) |workspace_context| workspace_context.workspaceFolders() else &.{};
                try apply(owner, config, if (folders.len == 0) null else folders[0].resource);
            }
        };
        const listener = if (binding.on_did_change_configuration) |changes| try changes.listenDisposable(self, Listener.changed) else null;
        if (self.settings_listener) |old| old.dispose();
        self.settings_listener = listener;
        self.settings = binding;
        self.workspace_context = workspace;
        try Listener.changed(.{ .source = .DEFAULT, .keys = &.{} }, self);
    }

    /// Themable.onThemeChange updates retained content after the
    /// controller has installed the new palette.
    pub fn bindTheme(self: *Part, changes: *Emitter(void)) !void {
        const listener = try changes.listenSignal(self, updateStyles);
        self.unbindTheme();
        self.theme_listener = listener;
        try self.updateStyles();
    }

    pub fn bindColors(self: *Part, changes: *@import("themeColors.zig").ColorChanges, current: ?*const @import("themeColors.zig").ThemeColors, owner: anytype) !void {
        const listener = try @import("themeColors.zig").bind(changes, current, owner);
        self.unbindTheme();
        self.theme_listener = listener;
    }

    pub fn unbindTheme(self: *Part) void {
        if (self.theme_listener) |listener| listener.dispose();
        self.theme_listener = null;
    }

    fn updateStyles(self: *Part) !void {
        if (self.layout_contents) |layout_contents| layout_contents(self);
    }

    pub fn deinit(self: *Part) void {
        if (self.settings_listener) |listener| listener.dispose();
        self.unbindTheme();
        if (self.placeholder) |node| {
            node.remove();
            node.release();
            self.placeholder = null;
        }
        self.registration.dispose();
        self.on_did_change.deinit();
        self.on_did_visibility_change.deinit();
    }
};
