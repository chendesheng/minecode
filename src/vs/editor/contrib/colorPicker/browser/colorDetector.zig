// Port of `src/vs/editor/contrib/colorPicker/browser/colorDetector.ts`.
// A one-cell NBSP replaces em sizing. The inline class carries the dynamic RGBA rule.
const std = @import("std");
const Editor = @import("../../../browser/widget/codeEditor/codeEditorWidgetTerminal.zig").Editor;
const Subscription = @import("../../../../base/common/event.zig").SignalSubscription;

const browser = @import("../../../browser/editorBrowser.zig");
const model = @import("../../../common/model.zig");
const debounce = @import("../../../common/services/languageFeatureDebounce.zig");
const async_mod = @import("../../../../base/common/async.zig");
const Token = @import("../../../../base/common/cancellation.zig").CancellationToken;
const Position = @import("../../../common/core/position.zig").Position;
const colors = @import("color.zig");
const options = @import("../../../common/config/editorOptions.zig");
const Request = struct { editor: *Editor, version: u32, started: i64 = 0 };
const Data = colors.IColorData;
const ui = @import("ui");
const class_prefix = "colorpicker-rgba-";
const Emitter = @import("../../../../base/common/event.zig").Emitter;
pub const DecoratorLimitReporter = struct {
    computed: usize = 0,
    limited: ?usize = null,
    on_did_change: Emitter(void),
    fn update(self: *@This(), total: usize, limit: usize) !void {
        const truncated = if (limit < total) limit else null;
        if (self.computed == total and self.limited == truncated) return;
        self.computed = total;
        self.limited = truncated;
        try self.on_did_change.fire({});
    }
};
pub const ColorDetector = struct {
    pub const ID = "editor.contrib.colorDetector";
    const Scheduler = async_mod.RunOnceScheduler(*ColorDetector);
    editor: *Editor,
    debounce_info: ?debounce.IFeatureDebounceInformation = null,
    debounce_model: ?debounce.ModelRef = null,
    listeners: [7]?Subscription = @splat(null),
    provider: ?Subscription = null,
    content: ?Subscription = null,
    scheduler: Scheduler,
    pending: async_mod.CancelablePromise(@This(), Request, []const Data) = .{},
    ids: []const u64 = &.{},
    color_datas: std.AutoHashMapUnmanaged(u64, Data) = .empty,
    color_decorator_ids: std.AutoHashMapUnmanaged(u64, void) = .empty,
    storage: std.heap.ArenaAllocator,
    limit_reporter: DecoratorLimitReporter,

    pub fn create(editor: *Editor) !*@This() {
        const self = try editor.allocator.create(@This());
        self.* = .{ .editor = editor, .scheduler = Scheduler.init(self, run, 1000), .storage = .init(editor.allocator), .limit_reporter = .{ .on_did_change = .init(editor.allocator) } };
        errdefer self.dispose();
        self.listeners[0] = try editor.on_will_change_model.listenSignal(self, reset);
        self.listeners[1] = try editor.on_did_change_model.listenSignal(self, updateColors);
        self.listeners[2] = try editor.on_did_change_model_language.listenSignal(self, updateColors);
        self.listeners[3] = try editor.on_did_change_configuration.listenDisposable(self, config);
        self.listeners[4] = try editor.on_did_change_language_features.listenSignal(self, bind);
        self.listeners[5] = try editor.on_did_change_window.listenSignal(self, bind);
        self.listeners[6] = try editor.on_did_change_contribution_services.listenSignal(self, updateColors);
        try self.bind();
        return self;
    }
    fn bind(self: *@This()) !void {
        if (self.provider) |s| s.dispose();
        self.provider = null;
        if (self.editor.language_features) |features| self.provider = try features.color_provider.on_did_change.listenSignal(self, updateColors);
        self.scheduler.cancel();
        if (self.editor.window_queue) |q| self.scheduler.attachWindow(q);
        try self.updateColors();
    }
    fn config(ev: options.ConfigurationChangedEvent, self: *@This()) !void {
        if (ev.hasChanged(.colorDecorators) or ev.hasChanged(.colorDecoratorsLimit) or ev.hasChanged(.defaultColorDecorators)) try self.updateColors();
    }
    fn reset(self: *@This()) !void {
        self.scheduler.cancel();
        self.pending.cancel();
        if (self.content) |s| s.dispose();
        self.content = null;
        if (self.ids.len > 0) try self.updateDecorations(&.{});
    }
    fn updateColors(self: *@This()) !void {
        if (self.debounce_model) |ref| ref.deinit(self.editor.allocator);
        self.debounce_model = null;
        self.debounce_info = null;
        try self.reset();
        const e = self.editor;
        const m = e.getModel() orelse return;
        const f = e.language_features orelse return;
        if (!e.contribution_options.color_decorators or !f.color_provider.has(m)) return;
        if (e.contribution_services) |services| {
            if (services.invokeFunction(debounce.getService, .{})) |service| {
                const registry = &e.language_features.?.color_provider;
                self.debounce_model = try debounce.ModelRef.fromRegistry(e.allocator, registry, e.model);
                self.debounce_info = try service.for_(@intFromPtr(registry), "Document Colors", .{ .min = 1000 });
            } else |_| {}
        }
        self.content = try e.on_did_change_model_content.listenSignal(self, changed);
        try self.beginCompute();
    }
    fn changed(self: *@This()) !void {
        if (self.scheduler.isScheduled()) return;
        if (self.editor.window_queue != null) self.scheduler.schedule(async_mod.nowMs(self.editor.clockIo()), if (self.debounce_info) |info| @intFromFloat(info.get(self.debounce_model.?)) else null) else try self.beginCompute();
    }
    fn run(self: *@This()) void {
        self.beginCompute() catch {};
    }
    fn beginCompute(self: *@This()) !void {
        const e = self.editor;
        try self.pending.start(e.allocator, e.window_queue, self, .{ .editor = e, .version = e.model.getVersionId(), .started = async_mod.nowMs(e.clockIo()) }, compute, apply);
    }
    fn compute(req: Request, a: std.mem.Allocator, t: Token) ![]const Data {
        const e = req.editor;
        return colors.getColors(a, &(e.language_features orelse return &.{}).color_provider, e.model, t, e.contribution_options.default_color_decorators);
    }
    fn apply(self: *@This(), req: Request, data: []const Data) !void {
        try self.recordDuration(req.started);
        if (self.editor.model.getVersionId() == req.version) try self.updateDecorations(data);
    }
    fn updateDecorations(self: *@This(), data: []const Data) !void {
        const m = self.editor.getModel() orelse return;
        const count = @min(data.len, self.editor.contribution_options.color_decorators_limit);
        var next = std.heap.ArenaAllocator.init(self.editor.allocator);
        defer next.deinit();
        const a = next.allocator();
        var colors_by_id: std.AutoHashMapUnmanaged(u64, Data) = .empty;
        var swatches: std.AutoHashMapUnmanaged(u64, void) = .empty;
        try colors_by_id.ensureTotalCapacity(a, @intCast(data.len));
        try swatches.ensureTotalCapacity(a, @intCast(count));
        // A single delta publishes both tracked ranges and the limited set of swatches.
        const items = try a.alloc(model.ModelDeltaDecoration, data.len + count);
        const empty = try a.create(model.ModelDecorationOptions);
        empty.* = .init("empty", .AlwaysGrowsWhenTypingAtEdges);
        for (data, 0..) |d, i| {
            items[i] = .{ .range = d.color_info.range, .options = empty };
            if (i >= count) continue;
            const c = @import("defaultDocumentColorProvider.zig").fromInfo(d.color_info.color);
            const class = try std.fmt.allocPrint(a, class_prefix ++ "{s} colorpicker-color-decoration", .{try c.toHexString(a)});
            const opt = try a.create(model.ModelDecorationOptions);
            opt.* = .init("colorDetector", .AlwaysGrowsWhenTypingAtEdges);
            opt.before = .{ .content = "\u{a0}", .inlineClassName = class, .inlineClassNameAffectsLetterSpacing = true, .attachedData = self, .cursorStops = null };
            items[data.len + i] = .{ .range = d.color_info.range, .options = opt };
        }
        const ids = try m.deltaDecorations(self.ids, items, @intFromPtr(self.editor));
        m.getAllocator().free(self.ids);
        self.ids = ids;
        for (ids[0..data.len], data) |id, d| colors_by_id.putAssumeCapacity(id, d);
        for (ids[data.len..]) |id| swatches.putAssumeCapacity(id, {});
        self.color_datas = colors_by_id;
        self.color_decorator_ids = swatches;
        std.mem.swap(std.heap.ArenaAllocator, &next, &self.storage);
        try self.limit_reporter.update(data.len, count);
    }
    pub fn getColorData(self: *@This(), p: Position) ?Data {
        const m = self.editor.getModel() orelse return null;
        if (self.color_datas.count() == 0) return null;
        const decorations = m.getDecorationsInRange(.fromPositions(p, p), @intFromPtr(self.editor), false, false, false) catch return null;
        defer m.getAllocator().free(decorations);
        for (decorations) |d| {
            var data = self.color_datas.get(d.id) orelse continue;
            data.color_info.range = d.range;
            return data;
        }
        return null;
    }
    pub fn hasDecorator(self: *@This(), range: @import("../../../common/core/range.zig").Range) bool {
        const m = self.editor.getModel() orelse return false;
        const decorations = m.getDecorationsInRange(range, @intFromPtr(self.editor), false, false, false) catch return false;
        defer m.getAllocator().free(decorations);
        for (decorations) |d| if (self.isColorDecoration(d.id) and @import("../../../common/core/range.zig").Range.equalsRange(d.range, range)) return true;
        return false;
    }
    pub fn isColorDecoration(self: *@This(), id: u64) bool {
        return self.color_decorator_ids.contains(id);
    }
    fn recordDuration(self: *@This(), started: i64) !void {
        if (self.debounce_info) |info| {
            const elapsed = @max(0, async_mod.nowMs(self.editor.clockIo()) - started);
            _ = try info.update(self.debounce_model.?, @floatFromInt(elapsed));
        }
    }
    pub fn dispose(self: *@This()) void {
        if (self.debounce_model) |ref| ref.deinit(self.editor.allocator);
        for (self.listeners) |sub| if (sub) |s| s.dispose();
        if (self.provider) |s| s.dispose();
        self.reset() catch {};
        self.limit_reporter.on_did_change.deinit();
        self.storage.deinit();
        self.editor.allocator.destroy(self);
    }
};
pub fn applyPaint(style: *ui.style.PaintStyle, classes: []const u8, background: ui.Color) void {
    const Color = @import("../../../../base/common/color.zig").Color;
    var iter = std.mem.tokenizeScalar(u8, classes, ' ');
    while (iter.next()) |name| {
        if (!std.mem.startsWith(u8, name, class_prefix)) continue;
        const c = Color.fromHex(name[class_prefix.len..]) catch continue;
        const bg = style.background orelse background;
        const b = c.makeOpaque(.{ .r = bg.r, .g = bg.g, .b = bg.b, .a = 1 });
        style.background = .{ .r = b.r, .g = b.g, .b = b.b };
    }
}
