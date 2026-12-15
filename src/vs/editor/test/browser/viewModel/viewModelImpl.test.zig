// Port of `src/vs/editor/test/browser/viewModel/viewModelImpl.test.ts`.
//
// Terminal adaptation: the browser `TestConfiguration`/`ViewModel` helpers are
// replaced by the ported `TestModel` and `IEditorConfiguration` stubs; the
// assertions exercise the same view-model API.
const std = @import("std");
const Allocator = std.mem.Allocator;

const ViewModel = @import("../../../common/viewModel/viewModelImpl.zig").ViewModel;
const view_events = @import("../../../common/viewEvents.zig");
const Viewport = @import("../../../common/viewModel.zig").Viewport;
const editor_configuration = @import("../../../common/config/editorConfiguration.zig");
const Position = @import("../../../common/core/position.zig").Position;
const Range = @import("../../../common/core/range.zig").Range;
const Selection = @import("../../../common/core/selection.zig").Selection;

const testing = std.testing;
const test_support = @import("../../common/port/testSupport.zig");
const browser_config = @import("../../../browser/config/editorConfiguration.zig");
const actions = @import("../../../../platform/actions/common/actions.zig");

const Fixture = struct {
    allocator: Allocator,
    model: test_support.TestModel,
    options: browser_config.ComputedEditorOptions,
    configuration: editor_configuration.IEditorConfiguration,

    fn init(self: *Fixture, allocator: Allocator, text: []const u8, wrapping_column: usize) !*ViewModel {
        self.allocator = allocator;
        self.model = try test_support.TestModel.init(allocator, text, "plaintext");
        self.options = browser_config.ComputedEditorOptions.init();
        self.configuration = .{
            .is_simple_widget = false,
            .context_menu_id = actions.menu_ids.EditorContext,
            .options = self.options.interface(),
        };
        return ViewModel.init(allocator, 1, &self.configuration, self.model.model, wrapping_column);
    }

    fn deinit(self: *Fixture) void {
        self.model.deinit();
    }
};

test "view model: lines, rendering data and coordinates" {
    const allocator = testing.allocator;
    var fixture: Fixture = undefined;
    const view_model_instance = try fixture.init(allocator, "hello\nworld", 80);
    defer {
        view_model_instance.deinit();
        fixture.deinit();
    }

    const vm = view_model_instance.interface();
    try testing.expectEqual(@as(usize, 2), vm.lineCount());
    try testing.expectEqual(@as(usize, 6), vm.lineMaxColumn(1));
    try testing.expectEqual(@as(usize, 5), vm.lineLength(1));

    const rendering = try vm.viewportViewLineRenderingData(Range.init(1, 1, 2, 1), 2);
    try testing.expectEqualStrings("world", rendering.content);
    try testing.expectEqual(@as(usize, 4), rendering.tabSize);
    try testing.expect(!vm.viewLineContinuesWithWrappedLine(1));

    const model_position = view_model_instance.converter.interface().convertViewPositionToModelPosition(
        view_model_instance.converter.interface().context,
        Position.init(2, 3),
    );
    try testing.expectEqual(@as(usize, 2), model_position.lineNumber);
    try testing.expectEqual(@as(usize, 3), model_position.column);
}

test "view model: selections, focus and viewport" {
    const allocator = testing.allocator;
    var fixture: Fixture = undefined;
    const instance = try fixture.init(allocator, "one\ntwo\nthree", 80);
    defer {
        instance.deinit();
        fixture.deinit();
    }

    const selection = Selection.init(2, 1, 2, 4);
    try instance.setSelections(&.{selection});
    try testing.expectEqual(@as(usize, 1), instance.getSelections().len);
    try testing.expectEqual(@as(usize, 2), instance.getSelections()[0].startLineNumber);

    instance.setFocus(true);
    try testing.expect(instance.hasFocus());

    instance.setViewport(2, 3, 2, Viewport.init(0, 0, 80, 40));
    try testing.expectEqual(@as(usize, 2), instance.viewportStartLine());
    instance.interface().setViewport(1, 2, 1);
    try testing.expectEqual(@as(usize, 1), instance.viewportStartLine());
    try testing.expectEqual(@as(f64, 19), instance.lineHeight());
}

test "view model: viewport start tracks model edits and disposes its tracked range" {
    const allocator = testing.allocator;
    var fixture: Fixture = undefined;
    const instance = try fixture.init(allocator, "one\ntwo\nthree", 80);
    try testing.expect(!instance.viewport_start.is_valid);
    instance.setViewport(2, 3, 2, Viewport.init(0, 0, 80, 40));
    try testing.expect(instance.viewport_start.is_valid);
    const tracked_id = instance.viewport_start.model_tracked_range.?;

    try fixture.model.applyEdit(Range.init(1, 1, 1, 1), "zero\n");
    try testing.expect(!instance.viewport_start.is_valid);
    const tracked = fixture.model.model.getTrackedRange(tracked_id).?;
    try testing.expectEqual(@as(usize, 3), tracked.startLineNumber);

    instance.deinit();
    try testing.expect(fixture.model.model.getTrackedRange(tracked_id) == null);
    fixture.deinit();
}

test "view model: maps model decorations into the viewport" {
    const allocator = testing.allocator;
    var fixture: Fixture = undefined;
    const instance = try fixture.init(allocator, "line one\nline two", 80);
    defer {
        instance.deinit();
        fixture.deinit();
    }

    var options = std.mem.zeroes(@import("../../../common/model.zig").ModelDecorationOptions);
    options.className = "test-decoration";
    options.inlineClassName = "test-inline";
    const decoration = @import("../../../common/model.zig").ModelDeltaDecoration{
        .range = Range.init(1, 1, 1, 4),
        .options = &options,
    };
    const ids = try fixture.model.model.deltaDecorations(&.{}, &.{decoration}, 0);
    defer {
        const removed = fixture.model.model.deltaDecorations(ids, &.{}, 0) catch &[_]u64{};
        if (removed.len > 0) allocator.free(removed);
        allocator.free(ids);
    }

    const decorations = try instance.interface().decorationsInViewport(Range.init(1, 1, 2, 1), allocator);
    defer allocator.free(decorations);
    var found: ?@import("../../../common/viewModel/viewModelDecoration.zig").ViewModelDecoration = null;
    for (decorations) |candidate| {
        if (candidate.options.className) |class_name| {
            if (std.mem.eql(u8, class_name, "test-decoration")) found = candidate;
        }
    }
    try testing.expect(found != null);
    try testing.expectEqual(@as(usize, 1), found.?.range.startLineNumber);
    try testing.expectEqual(@as(usize, 4), found.?.range.endColumn);

    const rendering = try instance.interface().viewportViewLineRenderingData(Range.init(1, 1, 2, 1), 1);
    try testing.expectEqual(@as(usize, 1), rendering.inlineDecorations.len);
    try testing.expectEqualStrings("test-inline", rendering.inlineDecorations[0].inlineClassName);
    try testing.expect(!rendering.hasVariableFonts);
}

test "view model integrates with the terminal view" {
    const allocator = testing.allocator;
    var fixture: Fixture = undefined;
    const instance = try fixture.init(allocator, "hello\nworld", 80);
    defer {
        instance.deinit();
        fixture.deinit();
    }
    fixture.options.set(.lineHeight, 19);

    var context = @import("../../../common/viewModel/viewContext.zig").ViewContext.init(&fixture.configuration, @import("../../common/viewModelTestStubs.zig").TestColorTheme.dark(), instance.interface());
    var view: @import("../../../browser/view.zig").View = undefined;
    view.init(allocator, &context);
    defer view.deinit();

    const rendering = try instance.interface().viewportViewLineRenderingData(Range.init(1, 1, 2, 6), 1);
    var rendered = try @import("../../../common/viewLayout/viewLineRenderer.zig").renderLine(allocator, .{
        .content = rendering.content,
        .tokens = rendering.tokens,
        .tab_size = rendering.tabSize,
        .start_visible_column = rendering.startVisibleColumn,
    });
    defer rendered.deinit(allocator);
    try testing.expectEqualStrings("hello", rendered.bytes);

    const Opts = @import("../../../browser/viewParts/viewLines/viewLineOptions.zig").ViewLineOptions;
    const VL = @import("../../../browser/viewParts/viewLines/viewLine.zig").ViewLine;
    const Factory = struct {
        allocator: Allocator,
        context: *@import("../../../common/viewModel/viewContext.zig").ViewContext,
        options: Opts,
        fn create(ctx: *anyopaque) anyerror!VL {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return VL.init(self.allocator, self.context, self.options);
        }
    };
    var factory = Factory{ .allocator = allocator, .context = &context, .options = Opts.init(&fixture.configuration, .DARK) };
    var collection = @import("../../../browser/view/viewLayer.zig").VisibleLinesCollection(VL).init(allocator, context.view_layout, .{ .context = &factory, .create = Factory.create });
    defer collection.deinit();
    const selections = [_]Selection{Selection.init(1, 1, 1, 1)};
    const offsets = [_]f64{ 0, 19 };
    var viewport = @import("../../../common/viewLayout/viewLinesViewportData.zig").ViewportData{
        .selections = &selections,
        .startLineNumber = 1,
        .endLineNumber = 2,
        .relativeVerticalOffset = &offsets,
        .visibleRange = Range.init(1, 1, 2, 6),
        .bigNumbersDelta = 0,
        .whitespaceViewportData = &.{},
        .lineHeight = 19,
        ._model = instance.interface(),
    };
    var sb = try @import("../../../common/core/stringBuilder.zig").StringBuilder.init(allocator, 16);
    defer sb.deinit();
    try collection.renderLines(&viewport, &sb);
    try testing.expectEqualStrings("helloworld", sb.build());
    _ = collection.onFlushed(&.{});

    _ = view.setFocused(true);
    try testing.expect(view.hasFocus());
    try testing.expectEqual(@as(usize, 2), instance.lines.getViewLineCount());
}

test "view model applies model content changes" {
    const allocator = testing.allocator;
    var fixture: Fixture = undefined;
    const instance = try fixture.init(allocator, "hello", 80);
    defer {
        instance.deinit();
        fixture.deinit();
    }

    try fixture.model.applyEdit(Range.init(1, 1, 1, 1), "X");
    const first = try instance.lines.getViewLineData(1);
    try testing.expectEqualStrings("Xhello", first.content);

    try fixture.model.applyEdit(Range.init(1, 1, 1, 1), "a\nb");
    try testing.expectEqual(@as(usize, 2), instance.lines.getViewLineCount());
    const second = try instance.lines.getViewLineData(2);
    try testing.expectEqualStrings("bXhello", second.content);
}

test "view model dispatches view events to registered handlers" {
    const allocator = testing.allocator;
    var fixture: Fixture = undefined;
    const instance = try fixture.init(allocator, "hello", 80);
    defer {
        instance.deinit();
        fixture.deinit();
    }

    const State = struct {
        flushes: usize = 0,
        line_changes: usize = 0,
        focus_changes: usize = 0,

        fn onFlushed(context: *anyopaque, _: *const view_events.ViewFlushedEvent) bool {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.flushes += 1;
            return true;
        }
        fn onLinesChanged(context: *anyopaque, _: *const view_events.ViewLinesChangedEvent) bool {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.line_changes += 1;
            return true;
        }
        fn onFocusChanged(context: *anyopaque, _: *const view_events.ViewFocusChangedEvent) bool {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.focus_changes += 1;
            return true;
        }
    };
    var state = State{};
    var handler = @import("../../../common/viewEventHandler.zig").ViewEventHandler.init(&state, .{
        .onFlushed = State.onFlushed,
        .onLinesChanged = State.onLinesChanged,
        .onFocusChanged = State.onFocusChanged,
    });
    instance.addViewEventHandler(&handler);

    instance.setFocus(true);
    try testing.expectEqual(@as(usize, 1), state.focus_changes);

    try fixture.model.applyEdit(Range.init(1, 1, 1, 1), "X");
    try testing.expectEqual(@as(usize, 1), state.flushes);
    try testing.expectEqual(@as(usize, 1), state.line_changes);

    instance.removeViewEventHandler(&handler);
    try fixture.model.applyEdit(Range.init(1, 1, 1, 1), "Y");
    try testing.expectEqual(@as(usize, 1), state.flushes);
}

test "view model computes glyph margin lanes from decorations" {
    const allocator = testing.allocator;
    var fixture: Fixture = undefined;
    const instance = try fixture.init(allocator, "one\ntwo", 80);
    defer {
        instance.deinit();
        fixture.deinit();
    }

    const GlyphMarginLane = @import("../../../common/model.zig").GlyphMarginLane;
    var center_options = std.mem.zeroes(@import("../../../common/model.zig").ModelDecorationOptions);
    center_options.glyphMarginClassName = "center";
    center_options.glyphMargin = .{ .position = .Center, .persistLane = false };
    var right_options = std.mem.zeroes(@import("../../../common/model.zig").ModelDecorationOptions);
    right_options.glyphMarginClassName = "right";
    right_options.glyphMargin = .{ .position = .Right, .persistLane = false };

    const new_decorations = [_]@import("../../../common/model.zig").ModelDeltaDecoration{
        .{ .range = Range.init(1, 1, 1, 2), .options = &center_options },
        .{ .range = Range.init(1, 1, 1, 2), .options = &right_options },
    };
    const ids = try fixture.model.model.deltaDecorations(&.{}, &new_decorations, 0);
    defer {
        const removed = fixture.model.model.deltaDecorations(ids, &.{}, 0) catch &[_]u64{};
        if (removed.len > 0) allocator.free(removed);
        allocator.free(ids);
    }

    instance.updateGlyphMarginLanes();
    try testing.expectEqual(@as(usize, 2), instance.requiredGlyphLanes());
    const lanes = try instance.getGlyphLanesAtLine(allocator, 1);
    defer allocator.free(lanes);
    try testing.expectEqual(@as(usize, 2), lanes.len);
    try testing.expectEqual(GlyphMarginLane.Center, lanes[0]);
    try testing.expectEqual(GlyphMarginLane.Right, lanes[1]);
}

test "view model dispatches cursor state changes" {
    const allocator = testing.allocator;
    var fixture: Fixture = undefined;
    const instance = try fixture.init(allocator, "hello\nworld", 80);
    defer {
        instance.deinit();
        fixture.deinit();
    }

    const State = struct {
        count: usize = 0,
        start_column: usize = 0,

        fn onCursorStateChanged(context: *anyopaque, event: *const view_events.ViewCursorStateChangedEvent) bool {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.count += 1;
            if (event.selections.len > 0) self.start_column = event.selections[0].startColumn;
            return true;
        }
    };
    var state = State{};
    var handler = @import("../../../common/viewEventHandler.zig").ViewEventHandler.init(&state, .{
        .onCursorStateChanged = State.onCursorStateChanged,
    });
    instance.addViewEventHandler(&handler);

    try instance.setSelections(&.{Selection.init(1, 2, 1, 4)});
    try testing.expectEqual(@as(usize, 1), state.count);
    try testing.expectEqual(@as(usize, 2), state.start_column);
}
