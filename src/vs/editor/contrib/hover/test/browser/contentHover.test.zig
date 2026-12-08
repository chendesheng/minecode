// Port of `src/vs/editor/contrib/hover/test/browser/contentHover.test.ts`.
//
// The upstream tests use `withTestCodeEditor` and a real view model. The TUI
// harness uses `Editor`/`TestModel`; the wrap case is expressed through the
// coordinates host, which is the same `startColumnBoundary` value the editor's
// view model supplies in the browser.
const ITextModel = @import("../../../../common/model.zig").ITextModel;
const std = @import("std");

const Position = @import("../../../../common/core/position.zig").Position;
const Range = @import("../../../../common/core/range.zig").Range;
const ModelDecoration = @import("../../../../common/model.zig").ModelDecoration;
const ModelDecorationOptions = @import("../../../../common/model.zig").ModelDecorationOptions;
const TrackedRangeStickiness = @import("../../../../common/model.zig").TrackedRangeStickiness;
const hoverTypes = @import("../../browser/hoverTypes.zig");
const IHoverPart = hoverTypes.IHoverPart;
const HoverAnchor = hoverTypes.HoverAnchor;
const HoverRangeAnchor = hoverTypes.HoverRangeAnchor;
const HoverCoordinatesHost = @import("../../browser/contentHoverRendered.zig").HoverCoordinatesHost;
const computeHoverPositions = @import("../../browser/contentHoverRendered.zig").computeHoverPositions;
const ContentHoverComputer = @import("../../browser/contentHoverComputer.zig").ContentHoverComputer;
const MarkdownHoverParticipant = @import("../../browser/markdownHoverParticipant.zig").MarkdownHoverParticipant;

const TestModel = @import("../../../../test/common/port/testSupport.zig").TestModel;

fn validPart(range: Range) IHoverPart {
    return .{
        .owner = @ptrFromInt(1),
        .range = range,
        .is_valid_for_hover_anchor = struct {
            fn check(_: *const IHoverPart, _: *const HoverAnchor) bool {
                return true;
            }
        }.check,
    };
}

test "issue #151235: Gitlens hover shows up in the wrong place" {
    const testing = std.testing;
    const part = validPart(Range.init(4, 1, 5, 6));

    const positions = computeHoverPositions(null, Range.init(5, 5, 5, 5), &[_]IHoverPart{part});
    try testing.expectEqual(Position.init(5, 5), positions.show_at_position);
    try testing.expectEqual(Position.init(5, 5), positions.show_at_secondary_position);
}

test "issue #95328: Hover placement with word-wrap" {
    const testing = std.testing;

    const Host = struct {
        fn boundary(_: *anyopaque, _: Position) usize {
            return 6;
        }
    };
    var host_state: u8 = 0;
    const host = HoverCoordinatesHost{
        .context = &host_state,
        .model_column_at_view_line_start = Host.boundary,
    };

    const part = validPart(Range.init(1, 1, 1, 15));
    const positions = computeHoverPositions(host, Range.init(1, 8, 1, 8), &[_]IHoverPart{part});
    try testing.expectEqual(Position.init(1, 8), positions.show_at_position);
    try testing.expectEqual(Position.init(1, 6), positions.show_at_secondary_position);
}

test "markdown participant: line decoration hover messages become hover parts" {
    const testing = std.testing;
    const allocator = testing.allocator;

    var ctx = try TestModel.init(allocator, "hello world", "nullLanguage");
    defer ctx.deinit();

    var options = ModelDecorationOptions.init("test.hover", .AlwaysGrowsWhenTypingAtEdges);
    options.hoverMessage = "**hello**";
    var decorations = [_]ModelDecoration{
        .{ .id = 1, .ownerId = 0, .range = Range.init(1, 1, 1, 6), .options = &options },
    };

    var participant = MarkdownHoverParticipant.init(allocator, ctx.model, &.{});
    defer participant.deinit();
    const iface = participant.interface();

    const anchor = HoverAnchor{ .range = HoverRangeAnchor.init(0, Range.init(1, 2, 1, 2)) };
    const parts = iface.compute_sync.?(iface.context, &anchor, &decorations, .mouse);
    try testing.expectEqual(@as(usize, 1), parts.len);
    try testing.expectEqual(@as(usize, 1), parts[0].range.startColumn);
    try testing.expectEqual(@as(usize, 6), parts[0].range.endColumn);
    try testing.expect(parts[0].isValidForHoverAnchor(&anchor));
}

test "markdown participant: provider hover uses the provider range" {
    const testing = std.testing;
    const allocator = testing.allocator;

    var ctx = try TestModel.init(allocator, "hello", "nullLanguage");
    defer ctx.deinit();

    const Provider = struct {
        contents: [1]@import("../../../../common/languages.zig").IMarkdownString = undefined,
        range: Range,

        fn provide(context: *anyopaque, _: ITextModel, _: Position, _: @import("../../../../../base/common/cancellation.zig").CancellationToken, _: ?*const @import("../../../../common/languages.zig").HoverContext) anyerror!?@import("../../../../common/languages.zig").Hover {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.contents[0] = .{ .value = "provider" };
            return .{ .contents = &self.contents, .range = self.range };
        }
    };
    var provider_state = Provider{ .range = Range.init(1, 2, 1, 4) };
    const providers = [_]@import("../../../../common/languages.zig").HoverProvider{.{
        .context = &provider_state,
        .provide_hover = Provider.provide,
    }};

    var participant = MarkdownHoverParticipant.init(allocator, ctx.model, &providers);
    defer participant.deinit();
    const iface = participant.interface();

    const anchor = HoverAnchor{ .range = HoverRangeAnchor.init(0, Range.init(1, 1, 1, 1)) };
    const parts = iface.compute_async.?(iface.context, &anchor, &.{}, .mouse, .None);
    try testing.expectEqual(@as(usize, 1), parts.len);
    try testing.expectEqual(@as(usize, 2), parts[0].range.startColumn);
    try testing.expectEqual(@as(usize, 4), parts[0].range.endColumn);
}

test "markdown participant: hover message part stays valid for a covering anchor" {
    const testing = std.testing;
    const allocator = testing.allocator;

    var ctx = try TestModel.init(allocator, "hello world", "nullLanguage");
    defer ctx.deinit();

    var options = ModelDecorationOptions.init("test.hover", .AlwaysGrowsWhenTypingAtEdges);
    options.hoverMessage = "message";
    var decorations = [_]ModelDecoration{
        .{ .id = 1, .ownerId = 0, .range = Range.init(1, 1, 1, 11), .options = &options },
    };

    var participant = MarkdownHoverParticipant.init(allocator, ctx.model, &.{});
    defer participant.deinit();
    const iface = participant.interface();

    var inside = HoverAnchor{ .range = HoverRangeAnchor.init(0, Range.init(1, 4, 1, 4)) };
    const parts = iface.compute_sync.?(iface.context, &inside, &decorations, .mouse);
    try testing.expectEqual(@as(usize, 1), parts.len);

    var outside = HoverAnchor{ .range = HoverRangeAnchor.init(0, Range.init(1, 12, 1, 12)) };
    try testing.expect(!parts[0].isValidForHoverAnchor(&outside));
}

const ui = @import("ui");
const ContentHoverWidget = @import("../../browser/contentHoverWidget.zig").ContentHoverWidget;
const ContentHoverResult = @import("../../browser/contentHoverTypes.zig").ContentHoverResult;
const RenderedContentHover = @import("../../browser/contentHoverRendered.zig").RenderedContentHover;
const IRenderedHoverPart = hoverTypes.IRenderedHoverPart;
const IEditorHoverParticipant = hoverTypes.IEditorHoverParticipant;

const HoverLayout = struct {
    width: usize,
    content_width: usize,
    show_scrollbar: bool,
};

const LayoutPart = struct {
    rows: usize,

    fn measure(_: *const anyopaque, max_width: usize) usize {
        return @min(@as(usize, 30), max_width);
    }

    fn height(context: *const anyopaque, _: usize) usize {
        const self: *const LayoutPart = @ptrCast(@alignCast(context));
        return self.rows;
    }

    fn build(_: *const anyopaque, _: *ui.Document, _: *ui.Node, _: usize, _: usize) anyerror!usize {
        return 0;
    }
};

const LayoutParticipant = struct {
    parts: [1]IRenderedHoverPart = undefined,

    fn render(context: *anyopaque, _: *const hoverTypes.IEditorHoverRenderContext, _: []const IHoverPart) anyerror![]const IRenderedHoverPart {
        const self: *LayoutParticipant = @ptrCast(@alignCast(context));
        return self.parts[0..];
    }
};

fn alwaysValid(_: *const IHoverPart, _: *const HoverAnchor) bool {
    return true;
}

fn layoutHover(rows: usize, cols: usize) !HoverLayout {
    const allocator = std.testing.allocator;

    var part_state = LayoutPart{ .rows = rows };
    var participant_state: LayoutParticipant = .{};
    const hover_part = IHoverPart{
        .owner = &participant_state,
        .range = Range.init(1, 1, 1, 2),
        .is_valid_for_hover_anchor = alwaysValid,
    };
    participant_state.parts[0] = .{
        .hover_part = hover_part,
        .context = &part_state,
        .measure = LayoutPart.measure,
        .height = LayoutPart.height,
        .build = LayoutPart.build,
    };

    const participants = [_]IEditorHoverParticipant{.{
        .context = &participant_state,
        .hover_ordinal = 0,
        .render_hover_parts = LayoutParticipant.render,
    }};

    const anchor = HoverAnchor{ .range = HoverRangeAnchor.init(0, Range.init(1, 1, 1, 2)) };
    var result = try ContentHoverResult.init(allocator, &.{hover_part}, true, .{ .anchor = anchor });
    defer result.deinit();

    const rendered = try RenderedContentHover.init(allocator, &result, &participants, null, .{});
    const Host = struct {
        fn textHeight(_: *anyopaque) usize {
            return 40;
        }
        fn visibleRow(_: *anyopaque, _: Position) ?usize {
            return 0;
        }
        fn requestFrame(_: *anyopaque) void {}
        fn hide(_: *anyopaque) void {}
        fn focusEditor(_: *anyopaque) void {}
    };
    var host_state: u8 = 0;
    const widget = try ContentHoverWidget.init(allocator, .{
        .context = &host_state,
        .text_height = Host.textHeight,
        .visible_row_of = Host.visibleRow,
        .request_frame = Host.requestFrame,
        .hide = Host.hide,
        .focus_editor = Host.focusEditor,
    });
    defer widget.deinit();
    widget.show(rendered);

    const iface = widget.interface();
    _ = iface.width(iface.context, cols);
    return .{
        .width = widget.widget_width,
        .content_width = widget.content_width,
        .show_scrollbar = widget.show_scrollbar,
    };
}

test "content hover: the scrollbar column grows the box instead of wrapping content" {
    const testing = std.testing;

    const layout = try layoutHover(100, 80);
    try testing.expect(layout.show_scrollbar);
    try testing.expectEqual(@as(usize, 30), layout.content_width);
    try testing.expectEqual(ui.ScrollView.fitWidth(30, 1, true, 52).width, layout.width);
}

test "content hover: a box at the editor edge narrows content for the bar" {
    const testing = std.testing;

    const layout = try layoutHover(100, 20);
    try testing.expect(layout.show_scrollbar);
    try testing.expectEqual(@as(usize, 17), layout.content_width);
    try testing.expectEqual(@as(usize, 20), layout.width);
}

test "content hover: no scrollbar does not grow the box" {
    const testing = std.testing;

    const layout = try layoutHover(4, 80);
    try testing.expect(!layout.show_scrollbar);
    try testing.expectEqual(@as(usize, 30), layout.content_width);
    try testing.expectEqual(@as(usize, 32), layout.width);
}

test "content hover copy control: paint only on part hover or focus" {
    const a = std.testing.allocator;
    const Copy = @import("../../browser/hoverCopyButton.zig").HoverCopyButton;
    const css = @import("../../browser/hover_css.zig");
    var doc = try ui.Document.init(a, .{ .cols = 16, .rows = 3 });
    defer doc.deinit();
    _ = try doc.registerSheet(css.sheet);
    const root = try doc.createElement(.div);
    try root.setStyle(.{ .width = .{ .cells = 16 }, .height = .{ .cells = 3 } });
    doc.setRoot(root);
    const part = try doc.createElement(.div);
    try part.setStyle(.{ .position = .relative, .width = .{ .cells = 10 }, .height = .{ .cells = 1 } });
    _ = try root.appendChild(part);
    _ = try part.appendChild(try doc.createText("type"));
    try Copy.build(&doc, part, 8, false, null, "");
    const button = part.lastChild().?;
    try std.testing.expectEqual(ui.Pointer.pointer, button.computedStyle().pointer);
    var grid = try ui.CellGrid.init(a, 16, 3);
    defer grid.deinit();
    try ui.paint.paintDocument(&doc, &grid);
    const hidden = try grid.rowText(a, 0);
    defer a.free(hidden);
    try std.testing.expect(std.mem.indexOf(u8, hidden, "⧉") == null);

    _ = doc.setHoverTarget(part);
    try ui.paint.paintDocument(&doc, &grid);
    const hovered = try grid.rowText(a, 0);
    defer a.free(hovered);
    try std.testing.expect(std.mem.indexOf(u8, hovered, "⧉") != null);

    _ = doc.setHoverTarget(null);
    button.remove();
    try Copy.build(&doc, part, 8, true, null, "");
    try ui.paint.paintDocument(&doc, &grid);
    const focused = try grid.rowText(a, 0);
    defer a.free(focused);
    try std.testing.expect(std.mem.indexOf(u8, focused, "⧉") != null);
}

test "content hover: actionable link labels determine width and open file positions" {
    const a = std.testing.allocator;
    const languages = @import("../../../../common/languages.zig");
    const CancellationToken = @import("../../../../../base/common/cancellation.zig").CancellationToken;
    const Components = @import("../../../../../base/common/stdUri.zig").Components;
    const Selection = @import("../../../../../platform/editor/common/editor.zig").ITextEditorSelection;
    const Provider = struct {
        fn provide(_: *anyopaque, _: ITextModel, _: Position, _: CancellationToken, _: ?*const languages.HoverContext) !?languages.Hover {
            return .{
                .range = Range.init(1, 1, 1, 5),
                .contents = &.{.{ .value = "Go to [ArenaAllocator](file:///opt/zig/lib/std/heap/ArenaAllocator.zig#L7,2) | [Allocator](file:///opt/zig/lib/std/mem/Allocator.zig#L1)" }},
            };
        }
    };
    const Probe = struct {
        calls: usize = 0,
        correct: bool = false,
        fn open(context: *anyopaque, resource: Components, selection: ?Selection) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.calls += 1;
            self.correct = std.mem.eql(u8, resource.path, "/opt/zig/lib/std/heap/ArenaAllocator.zig") and
                resource.fragment.len == 0 and std.meta.eql(selection, @as(?Selection, .point(7, 2)));
        }
    };
    const Find = struct {
        fn link(root: *ui.Node) ?*ui.Node {
            if (root.getAttribute("data-markdown-hover-link") != null) return root;
            var child = root.firstChild();
            while (child) |next| : (child = next.nextSibling()) if (link(next)) |found| return found;
            return null;
        }
    };
    var model = try TestModel.init(a, "type", "zig");
    defer model.deinit();
    var context: u8 = 0;
    const providers = [_]languages.HoverProvider{.{ .context = &context, .provide_hover = Provider.provide }};
    var participant = MarkdownHoverParticipant.init(a, model.model, &providers);
    defer participant.deinit();
    var probe: Probe = .{};
    participant.opener = .{ .context = &probe, .open_resource = Probe.open };
    const iface = participant.interface();
    const anchor = HoverAnchor{ .range = HoverRangeAnchor.init(0, Range.init(1, 1, 1, 2)) };
    const parts = iface.compute_async.?(iface.context, &anchor, &.{}, .keyboard, .None);
    var result = try ContentHoverResult.init(a, parts, true, .{ .anchor = anchor });
    defer result.deinit();
    const rendered = try RenderedContentHover.init(a, &result, &.{iface}, null, .{});
    defer rendered.deinit();
    const expected = "Go to ArenaAllocator | Allocator";
    try std.testing.expectEqual(@as(usize, expected.len), rendered.measureWidth(100));
    try std.testing.expectEqualStrings(expected ++ "\n", rendered.getWidgetContent());
    var doc = try ui.Document.init(a, .{ .cols = 100, .rows = 8 });
    defer doc.deinit();
    const root = try doc.createElement(.div);
    doc.setRoot(root);
    _ = try rendered.build(&doc, root, rendered.measureWidth(100), 0, null);
    const link = Find.link(root) orelse return error.MissingHoverLink;
    try std.testing.expect(link.asElement().focusable);
    const label = try link.textContentAlloc(a);
    defer a.free(label);
    try std.testing.expectEqualStrings("ArenaAllocator", label);
    var click: ui.MouseEvent = .{ .kind = .click, .button = .left, .x = 0, .y = 0 };
    doc.dispatchMouse(link, &click);
    try std.testing.expectEqual(@as(usize, 1), probe.calls);
    try std.testing.expect(probe.correct);
}
