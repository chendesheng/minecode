// Port of `src/vs/editor/contrib/colorPicker/browser/colorPickerWidget.ts`.
// A retained IContentWidget replaces the canvas with an HSV cell grid and strips.
const std = @import("std");
const Editor = @import("../../../browser/widget/codeEditor/codeEditorWidgetTerminal.zig").Editor;
const Subscription = @import("../../../../base/common/event.zig").SignalSubscription;

const ui = @import("ui");
const css = @import("colorPicker_css.zig");
const colors = @import("color.zig");
const Data = colors.IColorData;
const defaults = @import("defaultDocumentColorProvider.zig");
const utils = @import("colorPickerParticipantUtils.zig");
const ColorPickerModel = @import("colorPickerModel.zig").ColorPickerModel;
const languages = @import("../../../common/languages.zig");
const browser = @import("../../../browser/editorBrowser.zig");
const view = @import("../../../browser/widget/codeEditor/terminalEditorView.zig");
const Token = @import("../../../../base/common/cancellation.zig").CancellationToken;
const Color = @import("../../../../base/common/color.zig").Color;
const HSLA = @import("../../../../base/common/color.zig").HSLA;
const Position = @import("../../../common/core/position.zig").Position;
const Async = @import("../../../../base/common/async.zig");
const Request = struct { editor: *Editor, data: Data, color: Color, initial: bool = false, search: bool = false, flush: bool = false };
const Result = struct { data: Data, color: Color, found: bool, items: []const languages.IColorPresentation };

pub const ColorPickerWidget = struct {
    editor: *Editor,
    standalone: bool,
    visible: bool = false,
    found: bool = false,
    editing: bool = false,
    dragging: bool = false,
    model: ColorPickerModel,
    data: Data = undefined,
    anchor: Position = undefined,
    hue: f32 = 0,
    storage: std.heap.ArenaAllocator,
    pending: Async.CancelablePromise(@This(), Request, Result) = .{},
    listeners: [5]?Subscription = @splat(null),
    view_listener: ?usize = null,
    registry: ?Subscription = null,
    attached: ?*view.IEditorView = null,
    node: ?*ui.Node = null,
    redraw: bool = false,

    pub fn init(self: *@This(), e: *Editor, standalone: bool) !void {
        self.* = .{ .editor = e, .standalone = standalone, .storage = .init(e.allocator), .model = .init(e.allocator, .black, &.{}, 0) };
        errdefer self.deinit();
        self.listeners[0] = try e.on_will_change_model.listenSignal(self, hide);
        self.listeners[1] = try e.on_did_change_model_content.listenSignal(self, content);
        self.listeners[2] = try e.on_did_change_language_features.listenSignal(self, bind);
        self.listeners[3] = try e.on_did_change_model_language.listenSignal(self, hide);
        self.view_listener = try (try view.ViewBinding.ensure(e)).changed.listen(self, changeView);
        if (standalone) self.listeners[4] = try e.on_did_change_cursor_position.listenSignal(self, content);
        _ = try self.model.on_did_change_color.listenSignal(self, changeColor);
        _ = try self.model.on_color_flushed.listenSignal(self, flush);
        _ = try self.model.on_did_change_presentation.listenSignal(self, render);
        try self.bind();
    }
    fn bind(self: *@This()) !void {
        try self.hide();
        if (self.registry) |s| s.dispose();
        self.registry = null;
        if (self.editor.language_features) |f| self.registry = try f.color_provider.on_did_change.listenSignal(self, hide);
    }
    fn changeView(v: ?*view.IEditorView, self: *@This()) !void {
        if (self.attached == v) return;
        if (self.attached) |old| try old.removeContentWidget(getId(self));
        self.attached = null;
        self.node = null;
        if (v) |new| if (self.visible) {
            try new.addContentWidget(self.interface());
            self.attached = new;
        };
    }
    fn content(self: *@This()) !void {
        if (!self.editing) try self.hide();
    }
    pub fn deinit(self: *@This()) void {
        if (self.view_listener) |id| if (view.ViewBinding.get(self.editor)) |binding| binding.changed.unlisten(id);
        for (self.listeners) |sub| if (sub) |s| s.dispose();
        if (self.registry) |s| s.dispose();
        self.hide() catch {};
        self.model.deinit();
        self.storage.deinit();
    }
    pub fn hide(self: *@This()) !void {
        self.pending.cancel();
        if (!self.visible) return;
        self.visible = false;
        self.dragging = false;
        self.model.color_presentations = &.{};
        _ = self.storage.reset(.free_all);
        try changeView(null, self);
        if (self.standalone) {
            self.editor.standalone_color_picker_focused = false;
            self.editor.standalone_color_picker_visible = false;
            try self.editor.on_did_change_standalone_color_picker_focused.fire(false);
            try self.editor.on_did_change_standalone_color_picker_visible.fire(false);
        } else self.editor.setHoverState(false, false);
    }
    pub fn focus(self: *@This()) !void {
        if (!self.visible or !self.standalone) return;
        self.editor.standalone_color_picker_focused = true;
        try self.editor.on_did_change_standalone_color_picker_focused.fire(true);
        if (self.node) |node| _ = node.focus();
        if (self.attached) |v| v.layoutContentWidget(self.interface());
    }
    pub fn show(self: *@This(), d: Data) !void {
        try self.hide();
        self.visible = true;
        errdefer self.hide() catch {};
        self.anchor = if (self.standalone) self.editor.modelCursorPosition() else d.color_info.range.startPosition();
        if (self.standalone) {
            self.editor.standalone_color_picker_visible = true;
            try self.editor.on_did_change_standalone_color_picker_visible.fire(true);
        } else self.editor.setHoverState(true, false);
        self.model.presentation_index = 0;
        try self.request(.{ .editor = self.editor, .data = d, .color = defaults.fromInfo(d.color_info.color), .initial = true, .search = self.standalone });
    }
    fn request(self: *@This(), req: Request) !void {
        try self.pending.start(self.editor.allocator, self.editor.window_queue, self, req, compute, apply);
    }
    fn compute(req: Request, a: std.mem.Allocator, t: Token) !Result {
        const found = if (req.search) try @import("standaloneColorPicker/standaloneColorPickerParticipant.zig").StandaloneColorPickerParticipant.createColorHover(a, req.editor, req.data, t) else null;
        const d = found orelse req.data;
        const c = if (found != null) defaults.fromInfo(d.color_info.color) else req.color;
        try t.throwIfCancellationRequested();
        const items = try utils.updateColorPresentations(a, req.editor, d, c, t);
        return .{ .data = d, .color = c, .found = found != null, .items = items };
    }
    fn apply(self: *@This(), req: Request, result: Result) !void {
        if (!self.visible) return;
        var arena = std.heap.ArenaAllocator.init(self.editor.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const items = try a.dupe(languages.IColorPresentation, result.items);
        for (items) |*item| {
            item.label = try a.dupe(u8, item.label);
            if (item.text_edit) |*edit| edit.text = try a.dupe(u8, edit.text);
            const extra = try a.dupe(languages.TextEdit, item.additional_text_edits);
            for (extra) |*edit| edit.text = try a.dupe(u8, edit.text);
            item.additional_text_edits = extra;
        }
        self.data = result.data;
        if (req.initial) {
            self.model.original_color = result.color;
            self.model.color = result.color;
            self.hue = result.color.hsla().h;
            self.found = result.found;
            if (result.found) {
                self.editing = true;
                defer self.editing = false;
                try self.editor.setSelection(result.data.color_info.range);
            }
        }
        std.mem.swap(std.heap.ArenaAllocator, &arena, &self.storage);
        try self.model.setColorPresentations(items);
        if (req.initial) {
            const original = try self.editor.model.getValueInRange(self.data.color_info.range, null);
            defer original.deinit();
            try self.model.guessColorPresentation(original.items);
            try changeView(view.ViewBinding.currentView(self.editor), self);
        }
        if (req.flush) try self.updateEditor();
    }
    fn render(self: *@This()) !void {
        self.redraw = true;
        if (self.attached) |v| v.layoutContentWidget(self.interface());
    }
    fn changeColor(self: *@This()) !void {
        try self.request(.{ .editor = self.editor, .data = self.data, .color = self.model.color });
    }
    fn flush(self: *@This()) !void {
        if (!self.standalone) try self.request(.{ .editor = self.editor, .data = self.data, .color = self.model.color, .flush = true });
    }
    pub fn updateEditor(self: *@This()) !void {
        if (!self.visible) return;
        const p = self.model.presentation() orelse return;
        self.editing = true;
        defer self.editing = false;
        self.data.color_info.range = try utils.updateEditorModel(self.editor, self.data.color_info.range, p, self.standalone);
    }
    pub fn insert(self: *@This()) !void {
        defer self.hide() catch {};
        try self.updateEditor();
        if (view.ViewBinding.currentView(self.editor)) |v| v.focusEditor();
    }
    pub fn interface(self: *@This()) browser.IContentWidget {
        return .{ .context = self, .get_id = getId, .get_position = position, .width = width, .height = height, .build = build, .update = update, .focus_node = focusNode, .is_focused = focused, .suppress_mouse_down = true, .allow_editor_overflow = true };
    }
    fn get(ctx: *anyopaque) *@This() {
        return @ptrCast(@alignCast(ctx));
    }
    fn getId(ctx: *anyopaque) []const u8 {
        return if (get(ctx).standalone) "editor.contrib.standaloneColorPickerWidget" else "editor.contrib.colorPickerWidget";
    }
    fn position(ctx: *anyopaque) ?browser.IContentWidgetPosition {
        const self = get(ctx);
        if (!self.visible) return null;
        return .{ .position = self.anchor, .preference = if (self.editor.contribution_options.hover.above) &.{ .above, .below } else &.{ .below, .above } };
    }
    fn width(_: *anyopaque, cols: usize) usize {
        return @min(cols, 36);
    }
    fn height(ctx: *anyopaque) usize {
        return if (get(ctx).standalone) 10 else 9;
    }
    fn focusNode(ctx: *anyopaque) ?*ui.Node {
        return get(ctx).node;
    }
    fn focused(ctx: *anyopaque) bool {
        return get(ctx).standalone and get(ctx).editor.standalone_color_picker_focused;
    }
    fn build(ctx: *anyopaque, doc: *ui.Document) !*ui.Node {
        const self = get(ctx);
        const root = try doc.createElement(.div);
        root.setFocusable(true);
        try root.setTabIndex(0);
        try root.addClass(css.Class.colorpicker_widget);
        try root.addEventListener(.{ .context = self, .mouse_down = mouse, .mouse_move = mouse, .mouse_up = mouse });
        self.node = root;
        self.redraw = true;
        _ = try update(ctx, doc, root);
        return root;
    }

    fn hsv(h: f32, s: f32, v: f32, alpha: f32) Color {
        const l = v * (1 - s / 2);
        const sat = if (l == 0 or l == 1) 0 else (v - l) / @min(l, 1 - l);
        return HSLA.init(h, sat, l, alpha).toRGBA();
    }
    fn ratio(n: usize, den: f32) f32 {
        return @as(f32, @floatFromInt(n)) / den;
    }
    fn sample(self: *@This(), x: usize, y: usize) Color {
        const level = 1 - ratio(y, 7);
        if (x < 32) return hsv(self.hue, ratio(x, 31), level, self.model.color.a);
        if (x < 34) return self.model.color.withAlpha(level);
        return hsv(@mod(level * 360, 360), 1, 1, 1);
    }
    fn cell(doc: *ui.Document, row: *ui.Node, class: css.Class, c: Color, label: []const u8) !void {
        const node = try doc.createElement(.div);
        try node.addClass(class);
        const b = c.makeOpaque(.{ .r = 90, .g = 90, .b = 90, .a = 1 });
        try node.setStyle(.{ .background = .{ .r = b.r, .g = b.g, .b = b.b }, .color = if (b.getRelativeLuminance() > 0.5) .{ .r = 0, .g = 0, .b = 0 } else .{ .r = 255, .g = 255, .b = 255 } });
        _ = try node.appendChild(try doc.createText(label));
        _ = try row.appendChild(node);
    }
    fn update(ctx: *anyopaque, doc: *ui.Document, root: *ui.Node) !bool {
        const self = get(ctx);
        if (!self.redraw) return false;
        root.clearChildren();
        const header = try doc.createElement(.div);
        try header.addClass(css.Class.colorpicker_header);
        _ = try root.appendChild(header);
        const c = self.model.color;
        try cell(doc, header, .picked_color, c, if (self.model.presentation()) |p| p.label else "");
        try cell(doc, header, .original_color, self.model.original_color, "    ");
        if (self.standalone) try cell(doc, header, .close_button, .black, " ×");
        const hi = @max(c.r, c.g, c.b);
        const lo = @min(c.r, c.g, c.b);
        const sx = if (hi == 0) 0 else (@as(usize, hi - lo) * 31 + hi / 2) / hi;
        const sy = 7 - (@as(usize, hi) * 7 + 127) / 255;
        for (0..8) |y| {
            const row = try doc.createElement(.div);
            try row.addClass(css.Class.colorpicker_body);
            _ = try root.appendChild(row);
            for (0..32) |x| try cell(doc, row, .saturation_box, self.sample(x, y), if (x == sx and y == sy) "○" else " ");
            try cell(doc, row, .strip, self.sample(32, y), if (@round((1 - c.a) * 7) == @as(f32, @floatFromInt(y))) "──" else "  ");
            try cell(doc, row, .strip, self.sample(34, y), if (@round((1 - self.hue / 360) * 7) == @as(f32, @floatFromInt(y))) "──" else "  ");
        }
        if (self.standalone) {
            const insert_button = try doc.createElement(.div);
            try insert_button.addClass(css.Class.insert_button);
            _ = try insert_button.appendChild(try doc.createText(if (self.found) " Replace " else " Insert "));
            _ = try root.appendChild(insert_button);
        }
        self.redraw = false;
        return true;
    }
    fn mouse(ctx: ?*anyopaque, event: *ui.MouseEvent) void {
        const self = get(ctx.?);
        if (event.kind != .down and !self.dragging) return;
        const box = (event.current_target orelse return).boundingRect();
        const x = event.x -| @as(usize, @intCast(@max(0, box.x.snap())));
        const y = event.y -| @as(usize, @intCast(@max(0, box.y.snap())));
        event.preventDefault();
        event.stopPropagation();
        self.pointer(event.kind, x, y) catch {};
    }
    pub fn pointer(self: *@This(), kind: ui.MouseKind, x: usize, y: usize) !void {
        if (kind == .up) {
            if (self.dragging) try self.model.flushColor();
            self.dragging = false;
            return;
        }
        if (kind == .down) {
            try self.focus();
            if (y == 0) {
                if (x < 30) return self.model.selectNextColorPresentation();
                if (x >= 34 and self.standalone) return self.hide();
                self.hue = self.model.original_color.hsla().h;
                try self.model.setColor(self.model.original_color);
                return self.model.flushColor();
            }
            if (y >= 9 and self.standalone) return self.insert();
            self.dragging = true;
        }
        if (!self.dragging) return;
        const row = std.math.clamp(y, 1, 8) - 1;
        if (x >= 34) {
            self.hue = @mod((1 - ratio(row, 7)) * 360, 360);
            const c = self.model.color.hsla();
            try self.model.setColor(HSLA.init(self.hue, c.s, c.l, c.a).toRGBA());
            try self.render();
        } else try self.model.setColor(self.sample(x, row));
    }
};
