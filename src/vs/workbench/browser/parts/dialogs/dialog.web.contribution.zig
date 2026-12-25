// Port of src/vs/workbench/browser/parts/dialogs/dialog.web.contribution.ts.
// The modal DOM dialog consumes the first item in DialogsModel and closes
// it before displaying the next.
const std = @import("std");
const ui = @import("ui");
const DialogsModel = @import("../../../common/dialogs.zig").DialogsModel;
const BrowserDialogHandler = @import("dialogHandler.zig").BrowserDialogHandler;
const ThemeColors = @import("../../themeColors.zig").ThemeColors;

pub const DialogHandlerContribution = struct {
    pub const overlay_z_index: i32 = ui.dialog.overlay_z_index;

    allocator: std.mem.Allocator,
    model: *DialogsModel,
    handler: BrowserDialogHandler = .{},
    current: ?*ui.Dialog = null,
    current_id: ?usize = null,
    window: ?*ui.Window = null,
    pointer: ?*ui.Pointer = null,
    cursor_provider: ?ui.Window.CursorRegistration = null,
    will_show: usize,
    did_show: usize,

    pub fn create(allocator: std.mem.Allocator, model: *DialogsModel) !*DialogHandlerContribution {
        const self = try allocator.create(DialogHandlerContribution);
        errdefer allocator.destroy(self);
        self.* = .{ .allocator = allocator, .model = model, .will_show = undefined, .did_show = undefined };
        self.will_show = try model.on_will_show_dialog.listen(self, onWillShow);
        errdefer model.on_will_show_dialog.unlisten(self.will_show);
        self.did_show = try model.on_did_show_dialog.listen(self, onDidShow);
        errdefer model.on_did_show_dialog.unlisten(self.did_show);
        try self.processDialogs();
        return self;
    }

    fn onWillShow(_: void, self: *DialogHandlerContribution) !void {
        try self.processDialogs();
    }

    fn onDidShow(_: void, self: *DialogHandlerContribution) !void {
        // A queued prompt can be unsupported by the terminal widget. Resolve
        // it as cancelled rather than leaving the rest of the queue blocked.
        self.processDialogs() catch self.model.close(null);
    }

    fn listeners(self: *DialogHandlerContribution) ui.Listener {
        return .{ .context = self, .capture = true, .key_down = onKeyDown, .mouse_down = onMouse, .mouse_move = onMouse, .mouse_up = onMouse, .click = onMouse, .dblclick = onMouse, .wheel = onMouse };
    }

    pub fn attachWindow(self: *DialogHandlerContribution, window: *ui.Window, pointer: *ui.Pointer) !void {
        if (self.window == window) return;
        try window.addEventListener(self.listeners());
        self.detachWindow();
        self.window = window;
        self.pointer = pointer;
        errdefer self.detachWindow();
        if (self.current != null) try self.mountOverlay();
    }

    fn detachWindow(self: *DialogHandlerContribution) void {
        if (self.window) |window| _ = window.removeEventListener(self.listeners());
        self.detachOverlay();
        self.window = null;
        self.pointer = null;
    }

    fn onKeyDown(context: ?*anyopaque, event: *ui.KeyEvent) void {
        const self: *DialogHandlerContribution = @ptrCast(@alignCast(context.?));
        if (self.current == null) return;
        event.stopImmediatePropagation();
        event.preventDefault();
        _ = self.handleKey(event);
    }

    fn onMouse(context: ?*anyopaque, event: *ui.MouseEvent) void {
        const self: *DialogHandlerContribution = @ptrCast(@alignCast(context.?));
        if (self.current == null) return;
        event.stopImmediatePropagation();
        event.preventDefault();
        if (self.pointer) |pointer| pointer.* = self.pointerAt(event.x, event.y);
        _ = self.handleMouse(event);
    }

    fn mountOverlay(self: *DialogHandlerContribution) !void {
        const window = self.window orelse return;
        if (self.current) |dialog| try dialog.mount(window.document());
        if (self.cursor_provider == null) {
            self.cursor_provider = window.addCursorProvider(.{
                .context = self,
                .resolve = resolveCursor,
                .priority = 210,
            }) catch null;
        }
    }

    fn detachOverlay(self: *DialogHandlerContribution) void {
        if (self.current) |dialog| dialog.unmount();
        if (self.cursor_provider) |reg| {
            self.cursor_provider = null;
            if (self.window) |window| window.removeCursorProvider(reg);
        }
    }

    fn resolveCursor(context: *anyopaque) ui.Window.CursorResult {
        const self: *DialogHandlerContribution = @ptrCast(@alignCast(context));
        return if (self.current != null) .suppress else .pass;
    }

    pub fn renderForPresentation(self: *DialogHandlerContribution) void {
        const dialog = self.current orelse return;
        const window = self.window orelse return;
        dialog.mount(window.document()) catch {};
    }

    fn processDialogs(self: *DialogHandlerContribution) !void {
        const first = self.model.first();
        const id = if (first) |item| item.id else null;
        if (self.current_id == id) return;
        self.detachOverlay();
        if (self.current) |dialog| dialog.deinit();
        self.current = null;
        self.current_id = null;
        if (first) |item| {
            const dialog = try self.handler.show(self.allocator, item.args);
            errdefer dialog.deinit();
            self.current = dialog;
            self.current_id = item.id;
            errdefer {
                self.current = null;
                self.current_id = null;
            }
            try self.mountOverlay();
        }
    }

    pub fn setThemeColors(self: *DialogHandlerContribution, palette: ?*const ThemeColors) void {
        self.handler.setThemeColors(palette);
        if (self.current) |dialog| {
            dialog.theme = self.handler.theme;
            dialog.syncDom() catch {};
        }
    }

    pub fn handleKey(self: *DialogHandlerContribution, event: *ui.KeyEvent) bool {
        const dialog = self.current orelse return false;
        switch (dialog.handleKey(event)) {
            .none => dialog.syncDom() catch {},
            .activate => |index| self.close(index),
            .cancel => self.close(null),
        }
        return true;
    }

    pub fn handleMouse(self: *DialogHandlerContribution, event: *ui.MouseEvent) bool {
        const dialog = self.current orelse return false;
        if (dialog.handleMouse(event)) |index| {
            self.close(index);
        } else {
            dialog.syncDom() catch {};
        }
        return true;
    }

    pub fn pointerAt(self: *const DialogHandlerContribution, x: usize, y: usize) ui.Pointer {
        const dialog = self.current orelse return .default;
        return dialog.pointerAt(x, y);
    }

    fn close(self: *DialogHandlerContribution, selected: ?usize) void {
        self.model.close(selected);
    }

    pub fn destroy(self: *DialogHandlerContribution) void {
        self.detachWindow();
        self.model.on_will_show_dialog.unlisten(self.will_show);
        self.model.on_did_show_dialog.unlisten(self.did_show);
        if (self.current) |dialog| dialog.deinit();
        self.allocator.destroy(self);
    }
};
