// Port of `src/vs/editor/common/model/tokens/abstractSyntaxTokenBackend.ts`.
//
// The 50 ms RunOnceScheduler is replaced by the TUI's frame-driven refresh;
// the attached-view visible-range plumbing is kept.
const std = @import("std");
const Allocator = std.mem.Allocator;
const ArrayList = std.ArrayList;
const TextModel = @import("../textModel.zig").TextModel;
const LineTokens = @import("../../tokens/lineTokens.zig").LineTokens;
const StandardTokenType = @import("../../encodedTokenAttributes.zig").StandardTokenType;
const Emitter = @import("../../../../base/common/event.zig").Emitter;
const LanguageIdCodec = @import("../../languages.zig").LanguageIdCodec;
const ModelContentChangedEvent = @import("../../textModelEvents.zig").ModelContentChangedEvent;
const LineRange = @import("../../core/ranges/lineRange.zig").LineRange;
const LineRangeSet = @import("../../core/ranges/lineRange.zig").LineRangeSet;
const Pair = @import("../../../../base/common/utils.zig").Pair;
const pair = @import("../../../../base/common/utils.zig").pair;
const ModelTokensChangedEvent = @import("../../textModelEvents.zig").ModelTokensChangedEvent;

pub const BackgroundTokenizationState = enum(u8) {
    InProgress = 1,
    Completed = 2,
};

pub const AttachedViewAndState = Pair(*AttachedView, ?AttachedViewState);

pub const VisibleLine = struct { startLineNumber: usize, endLineNumber: usize };

pub const AttachedViews = struct {
    _onDidChangeVisibleRanges: Emitter(AttachedViewAndState),
    _views: ArrayList(*AttachedView),
    visibleLineRanges: std.ArrayList(LineRange),
    allocator: Allocator,

    pub fn init(allocator: Allocator) AttachedViews {
        return .{
            ._onDidChangeVisibleRanges = Emitter(AttachedViewAndState).init(allocator),
            ._views = .empty,
            .visibleLineRanges = .empty,
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *AttachedViews) void {
        // Upstream consumers own their IAttachedView. The port keeps the model
        // as owner for views that were never detached (e.g. model teardown),
        // while `detachView` hands the allocation back to the caller.
        for (self._views.items) |view| {
            view.deinit();
            self.allocator.destroy(view);
        }
        self._views.deinit(self.allocator);
        self.visibleLineRanges.deinit(self.allocator);
        self._onDidChangeVisibleRanges.deinit();
    }

    fn triggerViewChanged(self: *AttachedViews) !void {
        var set = LineRangeSet.empty(self.allocator);
        defer set.deinit();

        for (self._views.items) |view| {
            if (view._state) |state| {
                for (state.visibleLineRanges.items) |lineRange| {
                    try set.addRange(lineRange);
                }
            }
        }

        self.visibleLineRanges.clearRetainingCapacity();
        try self.visibleLineRanges.appendSlice(self.allocator, set.ranges());
    }

    pub fn onDidChangeVisibleRanges(self: *AttachedViews, ctx: anytype, callback: fn (e: AttachedViewAndState, ctx: @TypeOf(ctx)) anyerror!void) !Emitter(AttachedViewAndState).ListenerId {
        return try self._onDidChangeVisibleRanges.listen(ctx, callback);
    }

    pub fn unsubscribe(self: *AttachedViews, id: Emitter(AttachedViewAndState).ListenerId) void {
        self._onDidChangeVisibleRanges.unlisten(id);
    }

    pub fn attachView(self: *AttachedViews) !*AttachedView {
        const view = try self.allocator.create(AttachedView);
        view.* = AttachedView.init(self, struct {
            fn handle(ctx: *anyopaque, attachedView: *AttachedView, state: AttachedViewState) void {
                const views: *AttachedViews = @ptrCast(@alignCast(ctx));
                views.triggerViewChanged() catch {};
                views._onDidChangeVisibleRanges.fire(.{ .first = attachedView, .second = state }) catch {};
            }
        }.handle);
        errdefer self.allocator.destroy(view);
        try self._views.append(self.allocator, view);
        try self.triggerViewChanged();
        return view;
    }

    pub fn detachView(self: *AttachedViews, view: *AttachedView) !void {
        for (self._views.items, 0..) |candidate, i| {
            if (candidate == view) {
                _ = self._views.orderedRemove(i);
                try self._onDidChangeVisibleRanges.fire(.{ .first = view, .second = null });
                // Upstream `detachView` only removes the view from the set; the
                // caller owns the object and destroys it after this call.
                view.deinit();
                try self.triggerViewChanged();
                return;
            }
        }
    }
};

fn lineRangeSliceEquals(a: []const LineRange, b: []const LineRange) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| {
        if (!x.equals(y)) return false;
    }
    return true;
}

pub const AttachedViewState = struct {
    allocator: Allocator,
    visibleLineRanges: std.ArrayList(LineRange),
    stabilized: bool,

    pub fn init(allocator: Allocator, visibleLineRanges: std.ArrayList(LineRange), stabilized: bool) AttachedViewState {
        return .{ .allocator = allocator, .visibleLineRanges = visibleLineRanges, .stabilized = stabilized };
    }

    pub fn deinit(self: *AttachedViewState) void {
        self.visibleLineRanges.deinit(self.allocator);
    }

    pub fn equals(self: AttachedViewState, other: AttachedViewState) bool {
        if (!lineRangeSliceEquals(self.visibleLineRanges.items, other.visibleLineRanges.items)) return false;
        return self.stabilized == other.stabilized;
    }
};

pub const AttachedView = struct {
    _state: ?AttachedViewState,
    _ctx: *anyopaque,
    handleStateChange: *const fn (ctx: *anyopaque, view: *AttachedView, state: AttachedViewState) void,

    pub fn init(ctx: *anyopaque, handleStateChange: *const fn (ctx: *anyopaque, view: *AttachedView, state: AttachedViewState) void) AttachedView {
        return .{ ._state = null, ._ctx = ctx, .handleStateChange = handleStateChange };
    }

    pub fn deinit(self: *AttachedView) void {
        if (self._state) |*state| {
            state.deinit();
            self._state = null;
        }
    }

    pub fn setVisibleLines(self: *AttachedView, allocator: Allocator, visibleLines: []const VisibleLine, stabilized: bool) !void {
        if (self._state) |*existing| {
            if (existing.allocator.ptr == allocator.ptr and existing.allocator.vtable == allocator.vtable) {
                existing.visibleLineRanges.clearRetainingCapacity();
                try existing.visibleLineRanges.ensureTotalCapacity(allocator, visibleLines.len);
                for (visibleLines) |line| {
                    existing.visibleLineRanges.appendAssumeCapacity(LineRange.init(line.startLineNumber, line.endLineNumber + 1));
                }
                existing.stabilized = stabilized;
                self.handleStateChange(self._ctx, self, existing.*);
                return;
            }
        }

        var visibleLineRanges: std.ArrayList(LineRange) = .empty;
        errdefer visibleLineRanges.deinit(allocator);
        try visibleLineRanges.ensureTotalCapacity(allocator, visibleLines.len);
        for (visibleLines) |line| {
            visibleLineRanges.appendAssumeCapacity(LineRange.init(line.startLineNumber, line.endLineNumber + 1));
        }

        if (self._state) |*state| state.deinit();
        const state = AttachedViewState.init(allocator, visibleLineRanges, stabilized);
        self._state = state;
        self.handleStateChange(self._ctx, self, state);
    }
};

pub const AttachedViewHandler = struct {
    allocator: Allocator,
    _computedLineRanges: ArrayList(LineRange),
    _lineRanges: ArrayList(LineRange),
    refreshTokens: *const fn (ctx: *anyopaque, handler: *AttachedViewHandler) void,
    _ctx: *anyopaque,

    pub fn init(allocator: Allocator, ctx: *anyopaque, refreshTokens: *const fn (ctx: *anyopaque, handler: *AttachedViewHandler) void) AttachedViewHandler {
        return .{
            .allocator = allocator,
            ._computedLineRanges = .empty,
            ._lineRanges = .empty,
            .refreshTokens = refreshTokens,
            ._ctx = ctx,
        };
    }

    pub fn deinit(self: *AttachedViewHandler) void {
        self._computedLineRanges.deinit(self.allocator);
        self._lineRanges.deinit(self.allocator);
    }

    pub fn lineRanges(self: *const AttachedViewHandler) []const LineRange {
        return self._lineRanges.items;
    }

    pub fn update(self: *AttachedViewHandler) void {
        if (lineRangeSliceEquals(self._computedLineRanges.items, self._lineRanges.items)) return;
        self._computedLineRanges.clearRetainingCapacity();
        self._computedLineRanges.appendSlice(self.allocator, self._lineRanges.items) catch return;
        self.refreshTokens(self._ctx, self);
    }

    pub fn handleStateChange(self: *AttachedViewHandler, state: AttachedViewState) void {
        self._lineRanges.clearRetainingCapacity();
        self._lineRanges.appendSlice(self.allocator, state.visibleLineRanges.items) catch return;
        if (state.stabilized) {
            self.update();
        }
    }
};

pub const AbstractSyntaxTokenBackend = struct {
    _backgroundTokenizationState: BackgroundTokenizationState,
    _languageIdCodec: *LanguageIdCodec,
    _textModel: *anyopaque,

    _onDidChangeBackgroundTokenizationState: Emitter(void),
    _onDidChangeTokens: Emitter(ModelTokensChangedEvent),

    pub fn init(
        backgroundTokenizationState: BackgroundTokenizationState,
        languageIdCodec: *LanguageIdCodec,
        textModel_: *TextModel,
    ) AbstractSyntaxTokenBackend {
        const allocator = textModel_.getAllocator();
        return .{
            ._backgroundTokenizationState = backgroundTokenizationState,
            ._languageIdCodec = languageIdCodec,
            ._textModel = textModel_,
            ._onDidChangeBackgroundTokenizationState = Emitter(void).init(allocator),
            ._onDidChangeTokens = Emitter(ModelTokensChangedEvent).init(allocator),
        };
    }

    pub fn deinit(self: *AbstractSyntaxTokenBackend) void {
        self._onDidChangeBackgroundTokenizationState.deinit();
        self._onDidChangeTokens.deinit();
    }

    pub fn textModel(self: *AbstractSyntaxTokenBackend) *TextModel {
        return @ptrCast(@alignCast(self._textModel));
    }

    pub fn getBackgroundTokenizationState(self: *const AbstractSyntaxTokenBackend) BackgroundTokenizationState {
        return self._backgroundTokenizationState;
    }

    pub fn onDidChangeBackgroundTokenizationState(self: *AbstractSyntaxTokenBackend, ctx: anytype, callback: fn (e: void, ctx: @TypeOf(ctx)) anyerror!void) !void {
        try self._onDidChangeBackgroundTokenizationState.event(ctx, callback);
    }

    pub fn onDidChangeTokens(self: *AbstractSyntaxTokenBackend, ctx: anytype, callback: fn (e: ModelTokensChangedEvent, ctx: @TypeOf(ctx)) anyerror!void) !void {
        try self._onDidChangeTokens.event(ctx, callback);
    }
};

test "AttachedViewState.equals compares ranges and stabilized flag" {
    const allocator = std.testing.allocator;
    var r1: std.ArrayList(LineRange) = .empty;
    try r1.append(allocator, LineRange.init(1, 10));
    var s1 = AttachedViewState.init(allocator, r1, true);
    defer s1.deinit();

    var r2: std.ArrayList(LineRange) = .empty;
    try r2.append(allocator, LineRange.init(1, 10));
    var s2 = AttachedViewState.init(allocator, r2, true);
    defer s2.deinit();

    var r3: std.ArrayList(LineRange) = .empty;
    try r3.append(allocator, LineRange.init(1, 10));
    var s3 = AttachedViewState.init(allocator, r3, false);
    defer s3.deinit();

    try std.testing.expect(s1.equals(s2));
    try std.testing.expect(!s1.equals(s3));
}

test "AttachedViews updates visibleLineRanges on setVisibleLines and detachView" {
    const allocator = std.testing.allocator;
    var views = AttachedViews.init(allocator);
    defer views.deinit();

    const v1 = try views.attachView();
    const v2 = try views.attachView();

    try v1.setVisibleLines(allocator, &.{.{ .startLineNumber = 1, .endLineNumber = 10 }}, true);
    try std.testing.expectEqual(@as(usize, 1), views.visibleLineRanges.items.len);
    try std.testing.expectEqual(LineRange.init(1, 11), views.visibleLineRanges.items[0]);

    try v2.setVisibleLines(allocator, &.{.{ .startLineNumber = 8, .endLineNumber = 20 }}, true);
    try std.testing.expectEqual(@as(usize, 1), views.visibleLineRanges.items.len);
    try std.testing.expectEqual(LineRange.init(1, 21), views.visibleLineRanges.items[0]);

    try views.detachView(v1);
    allocator.destroy(v1);
    try std.testing.expectEqual(@as(usize, 1), views.visibleLineRanges.items.len);
    try std.testing.expectEqual(LineRange.init(8, 21), views.visibleLineRanges.items[0]);
}

test "AttachedViewHandler handles repeated range changes safely without use-after-free" {
    const allocator = std.testing.allocator;
    const Counter = struct {
        calls: usize = 0,
        last_start: usize = 0,
        last_end: usize = 0,
        fn refresh(ctx: *anyopaque, handler: *AttachedViewHandler) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.calls += 1;
            const ranges = handler.lineRanges();
            if (ranges.len > 0) {
                self.last_start = ranges[0].startLineNumber;
                self.last_end = ranges[0].endLineNumberExclusive;
            }
        }
    };
    var counter = Counter{};
    var handler = AttachedViewHandler.init(allocator, &counter, Counter.refresh);
    defer handler.deinit();

    var views = AttachedViews.init(allocator);
    defer views.deinit();
    const view = try views.attachView();

    // First range triggers refresh.
    try view.setVisibleLines(allocator, &.{.{ .startLineNumber = 1, .endLineNumber = 20 }}, true);
    handler.handleStateChange(view._state.?);
    try std.testing.expectEqual(@as(usize, 1), counter.calls);
    try std.testing.expectEqual(@as(usize, 1), counter.last_start);
    try std.testing.expectEqual(@as(usize, 21), counter.last_end);

    // Identical range is deduplicated.
    try view.setVisibleLines(allocator, &.{.{ .startLineNumber = 1, .endLineNumber = 20 }}, true);
    handler.handleStateChange(view._state.?);
    try std.testing.expectEqual(@as(usize, 1), counter.calls);

    // Different range triggers refresh again (previously read freed _computedLineRanges).
    try view.setVisibleLines(allocator, &.{.{ .startLineNumber = 25, .endLineNumber = 60 }}, true);
    handler.handleStateChange(view._state.?);
    try std.testing.expectEqual(@as(usize, 2), counter.calls);
    try std.testing.expectEqual(@as(usize, 25), counter.last_start);
    try std.testing.expectEqual(@as(usize, 61), counter.last_end);
}
