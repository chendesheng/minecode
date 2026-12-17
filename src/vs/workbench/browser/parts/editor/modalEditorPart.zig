// Port of src/vs/workbench/browser/parts/editor/modalEditorPart.ts.
// One registered group floats above the main grid. The terminal uses a
// one-row title and cell edges instead of CSS shadows and pixel sashes.
// Pixel constraints are expressed in 8 x 16 editor character cells.
const std = @import("std");
const ui = @import("ui");
const configuration = @import("../../../../platform/configuration/common/configuration.zig");
const Subscription = @import("../../../../base/common/event.zig").SignalSubscription;
const use_modal_setting = @import("../../../services/editor/common/editorService.zig").USE_MODAL_EDITOR_SETTING;
const css = @import("media/modalEditorPart_css.zig");
const ThemeColors = @import("../../themeColors.zig").ThemeColors;

// Declared beside the consuming part and re-exported by editorCommands.
// Importing GroupActions here would make the part depend on itself.
pub const CLOSE_MODAL_EDITOR_COMMAND_ID = "workbench.action.closeModalEditor";
pub const MOVE_MODAL_EDITOR_TO_MAIN_COMMAND_ID = "workbench.action.moveModalEditorToMain";
pub const TOGGLE_MODAL_EDITOR_MAXIMIZED_COMMAND_ID = "workbench.action.toggleModalEditorMaximized";
const dispatch = @import("../../../../base/common/windowDispatch.zig");
const CommandRegistry = @import("../../commands.zig").CommandRegistry;

pub fn ModalEditorPart(comptime GroupView: type) type {
    return struct {
        const Self = @This();
        pub const Bounds = struct { x: usize, y: usize, width: usize, height: usize };
        view: ?*GroupView = null,
        modal_key: ?@import("../../../../platform/contextkey/common/contextkey.zig").IContextKey = null,
        backdrop: ?*ui.Node = null,
        window: ?*dispatch.Queue = null,
        registry: ?*CommandRegistry = null,
        header: ?struct { root: *ui.Node, label: *ui.Node, actions: *ui.Node } = null,
        parent: ?*ui.Node = null,
        available: Bounds = .{ .x = 0, .y = 0, .width = 0, .height = 0 },
        bounds: Bounds = .{ .x = 0, .y = 0, .width = 0, .height = 0 },
        custom: ?Bounds = null,
        maximized: bool = false,
        config: ?configuration.IConfigurationService = null,
        editors_listener: ?Subscription = null,
        configuration_listener: ?Subscription = null,
        drag: ?struct { x: usize, y: usize, bounds: Bounds, left: bool, right: bool, bottom: bool } = null,

        pub fn createContainer(self: *Self) !?*ui.Node {
            if (self.backdrop) |node| return node;
            const parent = self.parent orelse return null;
            const root = try parent.ownerDocument().createElement(.div);
            errdefer root.remove();
            try root.addClass(css.Class.monaco_modal_editor_block);
            try root.setDecoration(.dim);
            try root.addEventListener(.{ .context = self, .mouse_down = onMouseDown, .dblclick = onDoubleClick });
            _ = try root.appendChild(try parent.ownerDocument().createElement(.div));
            self.backdrop = try parent.appendChild(root);
            return root;
        }

        // The entire modal shares one scope, including its title actions.
        pub fn setFocused(self: *Self, focused: bool) void {
            if (self.modal_key) |key| key.set(.{ .boolean = focused and self.view != null });
        }

        // The terminal modal has one group. EditorService.onDidEditorsChange
        // forwards this group's model event in the browser.
        pub fn attach(self: *Self, view: *GroupView, config: ?configuration.IConfigurationService) !void {
            self.view = view;
            self.config = config;
            self.editors_listener = try view.group.model.on_did_model_change.listenDisposable(self, onEditorsChange);
            if (config) |service| if (service.on_did_change_configuration) |changes| {
                self.configuration_listener = try changes.listenDisposable(self, onConfigurationChange);
            };
            self.enforceModalPartOptions();
        }

        fn onConfigurationChange(change: configuration.Change, self: *Self) !void {
            if (change.keys.len == 0 or configuration.affectsConfiguration(change, use_modal_setting))
                self.enforceModalPartOptions();
        }

        fn onEditorsChange(event: @import("../../../common/editor/editorGroupModel.zig").GroupModelChangeEvent, self: *Self) !void {
            switch (event) {
                .EDITOR_OPEN, .EDITOR_CLOSE => self.enforceModalPartOptions(),
                else => {},
            }
        }

        fn enforceModalPartOptions(self: *Self) void {
            const view = self.view orelse return;
            const mode = if (self.config) |config| config.getString(use_modal_setting) else null;
            const multiple = std.mem.eql(u8, mode orelse "some", "all") and view.group.model.count() > 1;
            view.applyPartOptions(.{
                .old = .{ .show_tabs = view.tabs_mode },
                .new = .{ .show_tabs = if (multiple) .multiple else .none },
            });
        }

        pub fn disposeListeners(self: *Self) void {
            if (self.editors_listener) |listener| listener.dispose();
            self.editors_listener = null;
            if (self.configuration_listener) |listener| listener.dispose();
            self.configuration_listener = null;
            self.config = null;
        }

        pub fn detach(self: *Self) void {
            self.disposeListeners();
            self.setFocused(false);
            self.stopDrag();
            if (self.header) |header| header.root.remove();
            self.header = null;
            if (self.backdrop) |node| node.remove();
            self.backdrop = null;
            self.view = null;
        }

        pub fn layoutContainer(self: *Self, parent: ?*ui.Node, width: usize, height: usize, top: usize) void {
            self.parent = parent;
            self.available = .{ .x = 0, .y = top, .width = width, .height = height -| top };
            self.layout();
        }

        pub fn toggleMaximized(self: *Self) void {
            self.maximized = !self.maximized;
            self.stopDrag();
            self.layout();
        }

        pub fn layout(self: *Self) void {
            const view = self.view orelse return;
            const a = self.available;
            const custom = if (self.maximized) null else self.custom;
            const w = if (self.maximized) a.width -| 2 else if (custom) |b| @min(a.width, b.width) else @min(a.width, std.math.clamp((a.width * 4 + 2) / 5, 50, 175));
            const h = if (self.maximized) a.height -| 1 else if (custom) |b| @min(a.height, b.height) else @min(a.height, std.math.clamp((a.height * 4 + 2) / 5, 19, 56));
            const x = if (custom) |b| @min(b.x, a.width - w) else (a.width - w) / 2;
            const y = if (custom) |b| std.math.clamp(b.y, a.y, a.y + a.height - h) else @max(a.y, (a.y + a.height - h) / 2);
            self.bounds = .{ .x = x, .y = y, .width = w, .height = h };
            view.rect = ui.Rect.fromFloats(@floatFromInt(x + 1), @floatFromInt(y + 1), @floatFromInt(w -| 2), @floatFromInt(h -| 2));
            view.layout();
        }

        fn run(self: *Self, event: *ui.MouseEvent, command: []const u8) void {
            event.preventDefault();
            event.stopPropagation();
            const registry = self.registry orelse return;
            registry.execute(command) catch |err| std.log.warn("Modal editor command {s}: {s}", .{ command, @errorName(err) });
        }

        fn onDoubleClick(context: ?*anyopaque, event: *ui.MouseEvent) void {
            const self: *Self = @ptrCast(@alignCast(context.?));
            const header = self.header orelse return;
            if (header.root.contains(event.target) and !header.actions.contains(event.target))
                self.run(event, TOGGLE_MODAL_EDITOR_MAXIMIZED_COMMAND_ID);
        }

        fn onMouseDown(context: ?*anyopaque, event: *ui.MouseEvent) void {
            const self: *Self = @ptrCast(@alignCast(context.?));
            const backdrop = self.backdrop orelse return;
            if (event.target == backdrop) return self.run(event, CLOSE_MODAL_EDITOR_COMMAND_ID);
            const b = self.bounds;
            const header = self.header;
            const in_header = header != null and header.?.root.contains(event.target);
            if (in_header and header.?.actions.contains(event.target)) {
                const offset = b.x + b.width -| event.x;
                if (offset <= 3) return self.run(event, CLOSE_MODAL_EDITOR_COMMAND_ID);
                if (offset <= 6) return self.run(event, TOGGLE_MODAL_EDITOR_MAXIMIZED_COMMAND_ID);
                return self.run(event, MOVE_MODAL_EDITOR_TO_MAIN_COMMAND_ID);
            }
            if (!in_header and event.target != backdrop.firstChild()) return;
            const left = event.x == b.x;
            const right = event.x + 1 == b.x + b.width;
            const bottom = event.y + 1 == b.y + b.height;
            if (!in_header and !left and !right and !bottom) return;
            if (self.maximized or event.button != .left) return;
            const window = self.window orelse return;
            event.preventDefault();
            event.stopPropagation();
            self.drag = .{ .x = event.x, .y = event.y, .bounds = b, .left = left, .right = right, .bottom = bottom };
            window.capturePointer(.{ .context = self, .dispatch = dragPointer, .cancel = lostCapture, .cancel_drag = cancelDrag });
        }

        fn stopDrag(self: *Self) void {
            if (self.window) |window| window.releasePointer(self);
            self.drag = null;
        }

        fn lostCapture(context: *anyopaque) void {
            const self: *Self = @ptrCast(@alignCast(context));
            self.stopDrag();
        }

        fn cancelDrag(context: *anyopaque) bool {
            lostCapture(context);
            return true;
        }

        fn dragPointer(context: *anyopaque, input: dispatch.PointerInput) bool {
            const self: *Self = @ptrCast(@alignCast(context));
            const drag = self.drag orelse return false;
            if (input.kind != .move) {
                self.stopDrag();
                return true;
            }
            const event = input.mouseEvent();
            var b = drag.bounds;
            if (drag.left) {
                const right = b.x + b.width;
                b.x = @min(event.x, right -| 50);
                b.width = right - b.x;
            }
            if (drag.right) b.width = @min(self.available.width -| b.x, @max(50, event.x + 1 -| b.x));
            if (drag.bottom) b.height = @min(self.available.y + self.available.height -| b.y, @max(19, event.y + 1 -| b.y));
            if (!drag.left and !drag.right and !drag.bottom) {
                b.x = b.x + event.x -| drag.x;
                b.y = b.y + event.y -| drag.y;
            }
            self.custom = b;
            self.layout();
            return true;
        }

        fn renderHeader(self: *Self, window: *ui.Window, fg: ui.Color, bg: ui.Color) !void {
            const view = self.view orelse return;
            const b = self.bounds;
            if (self.header == null) {
                const doc = window.document();
                const root = try doc.createElement(.div);
                errdefer root.remove();
                try root.addClass(css.Class.modal_editor_header);
                _ = try self.backdrop.?.appendChild(root);
                const label = try root.appendChild(try doc.createElement(.div));
                try label.addClass(css.Class.modal_editor_title);
                const actions = try root.appendChild(try doc.createElement(.div));
                try actions.addClass(css.Class.modal_editor_action_container);
                self.header = .{ .root = root, .label = label, .actions = actions };
            }
            const header = self.header.?;
            try header.root.setStyle(.{
                .left = .{ .cells = @floatFromInt(b.x) },
                .top = .{ .cells = @floatFromInt(b.y) },
                .width = .{ .cells = @floatFromInt(b.width) },
                .color = fg,
                .background = bg,
            });
            try header.label.setStyle(.{ .width = .{ .cells = @floatFromInt(b.width -| 12) } });
            try header.label.setTextContent(if (view.activeTab()) |tab| tab.input.getName() else "");
            try header.actions.setStyle(.{ .left = .{ .cells = @floatFromInt(b.width -| 9) } });
            try header.actions.setTextContent(if (self.maximized) " ↗  ▣  × " else " ↗  □  × ");
        }

        pub fn render(self: *Self, window: *ui.Window, palette: ?*const ThemeColors) !void {
            const b = self.bounds;
            if (b.width < 2 or b.height < 2) return;
            const fg = if (palette) |p| p.color("titleBar.activeForeground", .{ 220, 220, 220 }) else ui.Color{ .r = 220, .g = 220, .b = 220 };
            const bg = if (palette) |p| p.colorOr("titleBar.activeBackground", p.background) else ui.Color{ .r = 38, .g = 38, .b = 40 };
            const border = if (palette) |p| p.colorOr("editorWidget.border", p.colorOr("contrastBorder", fg)) else fg;
            const outline = self.backdrop.?.firstChild().?;
            try outline.setStyle(.{
                .position = .absolute,
                .left = .{ .cells = @floatFromInt(b.x) },
                .top = .{ .cells = @floatFromInt(b.y) },
                .width = .{ .cells = @floatFromInt(b.width) },
                .height = .{ .cells = @floatFromInt(b.height) },
                .background = bg,
            });
            try outline.setDecoration(.{ .outline = .{ .color = border, .background = bg, .glyph_only = true } });
            if (b.width >= 12) try self.renderHeader(window, fg, bg);
        }
    };
}
