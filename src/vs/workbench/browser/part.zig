// Port of the grid-view contract in `src/vs/workbench/browser/part.ts`.
// Dimensions and content positions are terminal cells in the single main window.
const std = @import("std");
const ui = @import("ui");
const dom_text = @import("../../base/browser/ui/domText.zig");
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
    placeholder: dom_text.RetainedOverlayLabel = .{},
    ui_window: ?*ui.Window = null,
    presentation: IDisposable = .none,
    before_paint: ?ui.Window.BeforePaintRegistration = null,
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
                const parent: *const T = @fieldParentPtr("base", part);
                return parent.visible;
            }
            fn set(part: *Part, visible: bool) !void {
                const parent: *T = @fieldParentPtr("base", part);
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
            self.placeholder.hide();
            return;
        }
        const segments = [_]dom_text.Segment{.{ .x = 1, .text = text, .color = foreground }};
        try self.placeholder.update(parent, bounds, rect.x.snap(), rect.y.snap(), width, height, background, &segments);
    }

    pub fn hidePlaceholder(self: *Part) void {
        self.placeholder.hide();
    }

    /// Window hooks erase the callback context. Keep the concrete service
    /// references supplied at composition typed until the part is disposed.
    pub fn bindPresentation(self: *Part, win: *ui.Window, owner: anytype, services: anytype, comptime order: usize, comptime render: anytype) !void {
        const Binding = struct {
            part: @TypeOf(owner),
            dependencies: @TypeOf(services),

            fn run(context: *anyopaque) !void {
                const binding: *@This() = @ptrCast(@alignCast(context));
                try render(binding.part, &binding.dependencies);
            }

            fn release(context: *anyopaque) void {
                const binding: *@This() = @ptrCast(@alignCast(context));
                binding.part.allocator.destroy(binding);
            }
        };
        const binding = try owner.allocator.create(Binding);
        errdefer owner.allocator.destroy(binding);
        binding.* = .{ .part = owner, .dependencies = services };
        const registration = try win.addBeforePaint(.{ .context = binding, .run = Binding.run, .order = order });
        self.attachBeforePaint(null, null);
        self.ui_window = win;
        self.before_paint = registration;
        self.presentation = .{ .context = binding, .disposeFn = Binding.release };
    }

    pub fn attachBeforePaint(self: *Part, win: ?*ui.Window, hook: ?ui.Window.BeforePaintHook) void {
        if (self.before_paint) |reg| {
            self.before_paint = null;
            if (self.ui_window) |prev| prev.removeBeforePaint(reg);
        }
        self.presentation.dispose();
        self.presentation = .none;
        self.ui_window = win;
        if (win) |target| {
            if (hook) |value| {
                self.before_paint = target.addBeforePaint(value) catch null;
            }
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
        self.attachBeforePaint(null, null);
        self.placeholder.deinit();
        self.registration.dispose();
        self.on_did_change.deinit();
        self.on_did_visibility_change.deinit();
    }
};
