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
    var clipboard = @import("../../../../../platform/clipboard/browser/clipboardService.zig").ClipboardService.init(a);
    defer clipboard.deinit();
    var feedback: ui.CopyButton.State = .{ .theme = @import("../../../../common/editorTheme.zig").copyButtonTheme(null) };
    const copy = Copy{ .clipboard = clipboard.interface(), .feedback = &feedback };
    const css = @import("../../browser/hover_css.zig");
    var window = try ui.Window.init(a, .{ .cols = 16, .rows = 3 });
    defer window.deinit();
    const doc = window.document();
    _ = try doc.registerSheet(css.sheet);
    const root = try doc.createElement(.div);
    try root.setStyle(.{ .width = .{ .cells = 16 }, .height = .{ .cells = 3 } });
    doc.setRoot(root);
    const part = try doc.createElement(.div);
    try part.setStyle(.{ .position = .relative, .width = .{ .cells = 10 }, .height = .{ .cells = 1 } });
    _ = try root.appendChild(part);
    _ = try part.appendChild(try doc.createText("type"));
    try copy.build(doc, part, 8, false, 0, "");
    const button = part.lastChild().?;
    try std.testing.expectEqualStrings("button", button.getAttribute("role").?);
    try std.testing.expectEqualStrings("Copy", button.getAttribute("aria-label").?);
    try std.testing.expectEqual(0, button.tabIndex());
    try std.testing.expectEqual(ui.Pointer.pointer, button.computedStyle().pointer);
    try window.paintFrame();
    const hidden = try window.grid().rowText(a, 0);
    defer a.free(hidden);
    try std.testing.expect(std.mem.indexOf(u8, hidden, "⧉") == null);

    _ = doc.setHoverTarget(part);
    try window.paintFrame();
    const hovered = try window.grid().rowText(a, 0);
    defer a.free(hovered);
    try std.testing.expect(std.mem.indexOf(u8, hovered, "⧉") != null);
    var click: ui.MouseEvent = .{ .kind = .click, .button = .left, .x = 8, .y = 0 };
    doc.dispatchMouse(button, &click);
    try std.testing.expect(clipboard.text == null);
    try std.testing.expect(!button.hasAttribute("data-copied"));

    _ = doc.setHoverTarget(null);
    button.remove();
    try copy.build(doc, part, 8, true, 0, "type");
    try std.testing.expect(doc.focus(part.lastChild().?));
    try window.paintFrame();
    const focused = try window.grid().rowText(a, 0);
    defer a.free(focused);
    try std.testing.expect(std.mem.indexOf(u8, focused, "⧉") != null);
    _ = doc.dispatchKey(.{ .char = ' ' }, .{});
    try std.testing.expectEqualStrings("type", clipboard.text.?);
    try window.paintFrame();
    try std.testing.expect(std.mem.indexOfScalar(u32, window.grid().cluster, '✓') != null);
    doc.blur();
    try window.paintFrame();
    try std.testing.expect(std.mem.indexOfScalar(u32, window.grid().cluster, '⧉') != null);

    const Failed = struct {
        fn write(_: *anyopaque, _: []const u8) !void {
            return error.ClipboardUnavailable;
        }
    };
    var failed = copy;
    failed.clipboard.write_text = Failed.write;
    part.lastChild().?.remove();
    try failed.build(doc, part, 8, true, 0, "other");
    doc.dispatchMouse(part.lastChild().?, &click);
    try window.paintFrame();
    try std.testing.expect(std.mem.indexOfScalar(u32, window.grid().cluster, '⧉') != null);
}

test "content hover: actionable link labels determine width and open file positions" {
    const a = std.testing.allocator;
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
    try std.testing.expect(link.isFocusableFlag());
    const label = try link.textContentAlloc(a);
    defer a.free(label);
    try std.testing.expectEqualStrings("ArenaAllocator", label);
    var click: ui.MouseEvent = .{ .kind = .click, .button = .left, .x = 0, .y = 0 };
    doc.dispatchMouse(link, &click);
    try std.testing.expectEqual(@as(usize, 1), probe.calls);
    try std.testing.expect(probe.correct);
}

test "content hover: trusted command links open through the shared opener" {
    const a = std.testing.allocator;
    const opener_mod = @import("../../../../../platform/opener/common/opener.zig");
    const Provider = struct {
        trusted: bool,
        contents: [1]languages.IMarkdownString = undefined,
        fn provide(context: *anyopaque, _: ITextModel, _: Position, _: CancellationToken, _: ?*const languages.HoverContext) !?languages.Hover {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.contents[0] = .{
                .value = "Adjust [settings](command:test.unicode?%5B%7B%22codePoint%22%3A65306%7D%5D)",
                .is_trusted = if (self.trusted) true else null,
            };
            return .{
                .range = Range.init(1, 1, 1, 5),
                .contents = &self.contents,
            };
        }
    };
    const Probe = struct {
        calls: usize = 0,
        allow_commands: bool = false,
        url: []const u8 = "",
        fn openUrl(context: *anyopaque, url: []const u8, options: opener_mod.OpenOptions) !void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.calls += 1;
            self.allow_commands = options.allow_commands;
            self.url = url;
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
    for ([_]bool{ true, false }) |trusted| {
        var model = try TestModel.init(a, "type", "zig");
        defer model.deinit();
        var provider_state = Provider{ .trusted = trusted };
        const providers = [_]languages.HoverProvider{.{ .context = &provider_state, .provide_hover = Provider.provide }};
        var participant = MarkdownHoverParticipant.init(a, model.model, &providers);
        defer participant.deinit();
        var probe: Probe = .{};
        participant.opener = .{ .context = &probe, .open_url = Probe.openUrl };
        const iface = participant.interface();
        const anchor = HoverAnchor{ .range = HoverRangeAnchor.init(0, Range.init(1, 1, 1, 2)) };
        const parts = iface.compute_async.?(iface.context, &anchor, &.{}, .keyboard, .None);
        var result = try ContentHoverResult.init(a, parts, true, .{ .anchor = anchor });
        defer result.deinit();
        const rendered = try RenderedContentHover.init(a, &result, &.{iface}, null, .{});
        defer rendered.deinit();
        var doc = try ui.Document.init(a, .{ .cols = 100, .rows = 8 });
        defer doc.deinit();
        const root = try doc.createElement(.div);
        doc.setRoot(root);
        _ = try rendered.build(&doc, root, rendered.measureWidth(100), 0, null);
        if (!trusted) {
            try std.testing.expect(Find.link(root) == null);
            try std.testing.expect(std.mem.indexOf(u8, rendered.getWidgetContent(), "Adjust settings") != null);
            continue;
        }
        const link = Find.link(root) orelse return error.MissingHoverLink;
        try std.testing.expect(link.isFocusableFlag());
        const label = try link.textContentAlloc(a);
        defer a.free(label);
        try std.testing.expectEqualStrings("settings", label);
        var click: ui.MouseEvent = .{ .kind = .click, .button = .left, .x = 0, .y = 0 };
        doc.dispatchMouse(link, &click);
        try std.testing.expectEqual(@as(usize, 1), probe.calls);
        try std.testing.expect(probe.allow_commands);
        try std.testing.expectEqualStrings("command:test.unicode?%5B%7B%22codePoint%22%3A65306%7D%5D", probe.url);
    }
}

test "unicode hover participant: renders a trusted Adjust settings command link" {
    const a = std.testing.allocator;
    const editor_all = @import("../../../../editor.all.zig");
    const unicode_mod = @import("../../../unicodeHighlighter/browser/unicodeHighlighter.zig");
    const opener_mod = @import("../../../../../platform/opener/common/opener.zig");
    const editor = try editor_all.createFromText(a, std.testing.io, "a：b", "unicode-hover.txt", 60, 8);
    defer {
        editor.deinit();
        a.destroy(editor);
    }
    const highlighter = editor.getContribution(unicode_mod.UnicodeHighlighter).?;
    try std.testing.expectEqual(@as(usize, 1), highlighter.ids.len);
    const decorations = try editor.model.getLineDecorations(1, 0, false);
    defer if (decorations.len > 0) editor.model.getAllocator().free(decorations);
    const anchor = HoverAnchor{ .range = HoverRangeAnchor.init(0, editor.model.getDecorationRange(highlighter.ids[0]).?) };
    const Probe = struct {
        calls: usize = 0,
        allow_commands: bool = false,
        url: []const u8 = "",
        fn openUrl(context: *anyopaque, url: []const u8, options: opener_mod.OpenOptions) !void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.calls += 1;
            self.allow_commands = options.allow_commands;
            self.url = url;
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
    const participant = try a.create(unicode_mod.UnicodeHighlighterHoverParticipant);
    participant.* = .{ .editor = editor, .markdown = MarkdownHoverParticipant.init(a, editor.model, &.{}) };
    defer {
        participant.markdown.deinit();
        a.destroy(participant);
    }
    var probe: Probe = .{};
    participant.markdown.opener = .{ .context = &probe, .open_url = Probe.openUrl };
    const iface = participant.interface();
    const parts = iface.compute_sync.?(iface.context, &anchor, decorations, .mouse);
    try std.testing.expectEqual(@as(usize, 1), parts.len);
    var result = try ContentHoverResult.init(a, parts, true, .{ .anchor = anchor });
    defer result.deinit();
    const rendered = try RenderedContentHover.init(a, &result, &.{iface}, null, .{});
    defer rendered.deinit();
    try std.testing.expectEqual(@as(usize, 0), rendered.status_bar.actions.items.len);
    const content = rendered.getWidgetContent();
    try std.testing.expect(std.mem.indexOf(u8, content, "The character") != null);
    try std.testing.expect(std.mem.indexOf(u8, content, "Adjust settings") != null);
    try std.testing.expect(std.mem.indexOf(u8, content, "[Adjust") == null);

    var doc = try ui.Document.init(a, .{ .cols = 120, .rows = 10 });
    defer doc.deinit();
    const root = try doc.createElement(.div);
    doc.setRoot(root);
    _ = try rendered.build(&doc, root, rendered.measureWidth(120), 0, null);
    const link = Find.link(root) orelse return error.MissingHoverLink;
    try std.testing.expect(link.isFocusableFlag());
    const label = try link.textContentAlloc(a);
    defer a.free(label);
    try std.testing.expectEqualStrings("Adjust settings", label);
    var click: ui.MouseEvent = .{ .kind = .click, .button = .left, .x = 0, .y = 0 };
    doc.dispatchMouse(link, &click);
    try std.testing.expectEqual(@as(usize, 1), probe.calls);
    try std.testing.expect(probe.allow_commands);
    const prefix = "command:editor.action.unicodeHighlight.showExcludeOptions?";
    try std.testing.expect(std.mem.startsWith(u8, probe.url, prefix));

    var scratch_arena = std.heap.ArenaAllocator.init(a);
    defer scratch_arena.deinit();
    const scratch = scratch_arena.allocator();
    const parsed_uri = try std.Uri.parse(probe.url);
    const query = parsed_uri.query orelse return error.MissingCommandQuery;
    const decoded = try query.toRawMaybeAlloc(scratch);
    const args = try std.json.parseFromSliceLeaky(std.json.Value, scratch, decoded, .{});
    try std.testing.expect(args == .array and args.array.items.len == 1);
    const object = args.array.items[0].object;
    try std.testing.expectEqual(@as(i64, 0xff1a), object.get("codePoint").?.integer);
    const reason = object.get("reason").?.object;
    try std.testing.expectEqual(@as(i64, 0), reason.get("kind").?.integer);
    try std.testing.expectEqualStrings(":", reason.get("confusableWith").?.string);
    try std.testing.expect(reason.get("notAmbiguousInLocales").?.array.items.len > 0);
    try std.testing.expect(!object.get("inComment").?.bool);
    try std.testing.expect(!object.get("inString").?.bool);
}

const Editor = @import("../../../../browser/widget/codeEditor/codeEditorWidgetTerminal.zig").Editor;
const Io = std.Io;
const time_compat = @import("../../../../../base/common/timeCompat.zig");
const languages = @import("../../../../common/languages.zig");
const CancellationToken = @import("../../../../../base/common/cancellation.zig").CancellationToken;
const markers_mod = @import("../../../../../platform/markers/common/markers.zig");

pub fn MountedTests(comptime Desktop: type, comptime createView: anytype, comptime native: type, comptime window_fixture: type) type {
    const TestWindow = window_fixture.TestWindow(Desktop.TerminalWorkbench, createView);
    const renderFrame = Desktop.renderFrame;
    const Workbench = Desktop.TerminalWorkbench;
    const frameText = native.frameText;
    const dispatchWindowKey = TestWindow.dispatchWindowKey;
    const seedFile = window_fixture.seedFile;
    const pumpSidebarForTests = native.pumpSidebarForTests;
    const dispatchWindowPointer = TestWindow.dispatchWindowPointer;
    return struct {
        test "Workbench: content widgets show diagnostics in a rounded hover" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();

            const path = try seedFile(allocator, io, &tmp, "hover-diagnostic.txt", "one\ntwo\nthree");
            defer allocator.free(path);
            const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
            defer allocator.free(root);

            const workbench_window = try TestWindow.init(allocator, io, &.{path}, 100, 16);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();
            try workbench.initSidebar(root);
            pumpSidebarForTests(workbench);
            try workbench.language_extensions.enable();
            const service = &workbench.marker_service;
            const tab = workbench.activeTab() orelse return error.TestExpectedTab;

            var resource = markers_mod.Resource.fromUri(allocator, tab.editor.model.uri()) catch return error.TestUnexpectedResult;
            defer resource.deinit(allocator);
            try service.changeOne("test", resource, &.{
                .{
                    .severity = markers_mod.MarkerSeverity.Error,
                    .message = "boom",
                    .source = "test",
                    .start_line_number = 2,
                    .start_column = 1,
                    .end_line_number = 2,
                    .end_column = 4,
                },
            }, null);

            // Mount the workbench layout first. Its initial viewport may clamp the
            // scroll position; upstream hides an open hover on that scroll event.
            var out: std.Io.Writer.Allocating = .init(allocator);
            defer out.deinit();
            try renderFrame(workbench, &out.writer);
            try tab.editor.setCursorPosition(Position.init(2, 2));
            const keys = workbench.context_keys.interface();
            try std.testing.expect(!keys.getContextKeyValue("editorHoverVisible").boolean);
            try std.testing.expect(try workbench.commands.platform.execute("editor.action.showHover"));
            const controllers = tab.controllers orelse return error.TestUnexpectedResult;
            try std.testing.expect(controllers.editor.getInstantiatedContribution(@import("../../browser/contentHoverController.zig").ContentHoverController).?.isVisible());
            try std.testing.expect(keys.getContextKeyValue("editorHoverVisible").boolean);
            try std.testing.expect(!keys.getContextKeyValue("editorHoverFocused").boolean);
            const content = controllers.editor.getInstantiatedContribution(@import("../../browser/contentHoverController.zig").ContentHoverController).?.widget().getWidgetContent() orelse return error.TestUnexpectedResult;
            try std.testing.expect(std.mem.indexOf(u8, content, "Error: boom") != null);

            try renderFrame(workbench, &out.writer);
            const rendered = try frameText(allocator, workbench.ui_window.grid());
            defer allocator.free(rendered);
            try std.testing.expect(std.mem.indexOf(u8, rendered, "boom") != null);
            const fallback = workbench.ui_window.grid();
            for ([_]u32{ '╭', '╮', '╰', '╯' }) |corner| {
                try std.testing.expect(std.mem.indexOfScalar(u32, fallback.cluster, corner) != null);
            }

            workbench.setCellBorderCapabilities(ui.cell_border.parseReply("\x1bP1+bcell-border;ok;1;pen,rect,round,outside,radius\x1b\\").?);
            try renderFrame(workbench, &out.writer);
            const grid = workbench.ui_window.grid();
            var joints: u8 = 0;
            for (0..grid.rows) |y| {
                for (0..grid.cols) |x| joints |= grid.borderSetAt(x, y).joints;
            }
            const corner = ui.cell_border.Joint;
            try std.testing.expectEqual(corner.top_left | corner.top_right | corner.bottom_left | corner.bottom_right, joints);
            const native_text = try frameText(allocator, workbench.ui_window.grid());
            defer allocator.free(native_text);
            try std.testing.expect(std.mem.indexOf(u8, native_text, "boom") != null);
            var prefix: ui.KeyEvent = .{ .key = .{ .char = 'k' }, .mods = .{ .ctrl = true } };
            const hover = controllers.editor.getInstantiatedContribution(@import("../../browser/contentHoverController.zig").ContentHoverController).?;
            try std.testing.expect(!hover.onKeyDown(&prefix));
            try std.testing.expect(!(try workbench.window_keybindings.get()).inChordMode());
            try std.testing.expect(keys.getContextKeyValue("editorHoverVisible").boolean);
            try std.testing.expect(dispatchWindowKey(workbench, &prefix));
            var show: ui.KeyEvent = .{ .key = .{ .char = 'i' }, .mods = .{ .ctrl = true } };
            try std.testing.expect(!hover.onKeyDown(&show));
            try std.testing.expect((try workbench.window_keybindings.get()).inChordMode());
            try std.testing.expect(keys.getContextKeyValue("editorHoverVisible").boolean);
            try std.testing.expect(dispatchWindowKey(workbench, &show));
            try std.testing.expect(keys.getContextKeyValue("editorHoverFocused").boolean);
            try workbench.commands.execute("editor.action.goToBottomHover");
            try workbench.commands.execute("editor.action.hideHover");
            try std.testing.expect(!keys.getContextKeyValue("editorHoverVisible").boolean);
            try std.testing.expect(!keys.getContextKeyValue("editorHoverFocused").boolean);
        }

        fn expectGlyphHoverVisible(workbench: *Workbench, widget: *@import("../../browser/glyphHoverWidget.zig").GlyphHoverWidget) !void {
            const timeout = time_compat.milliTimestamp(std.testing.io) + 5000;
            while (widget.timer.pending) |pending| {
                if (time_compat.milliTimestamp(std.testing.io) >= timeout) return error.TestExpectedGlyphHoverDeadline;
                _ = workbench.window_events.dispatch(pending.deadline_ms);
            }
            try std.testing.expect(widget.visible);
        }

        test "Diff editor glyph hover follows real pane mouse targets, settings and boundary leave events; markdown selection" {
            const a = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const path = try seedFile(a, io, &tmp, "hover.txt", "one\ntwo\nthree\n");
            defer a.free(path);
            const settings = try seedFile(a, io, &tmp, "hover-settings.json", "{}");
            defer a.free(settings);
            const window = try TestWindow.init(a, io, &.{}, 120, 28);
            defer window.deinit();
            const wb = window.workbench;
            try wb.setUserSettingsPaths(&.{settings});
            try wb.setUserConfigurationValue("editor.hover.delay", .{ .integer = 10 });
            try wb.editors.openSnapshotDiff(wb.view_factory, io, null, path, "one\ntwo\nthree\n", "one\nchanged\nthree\n", "Original", "Modified");
            const tab = wb.activeTab().?;
            const diff = tab.diff.?.widget;
            try std.testing.expect(diff.sideBySide());
            const model = @import("../../../../common/model.zig");
            var left = model.ModelDecorationOptions.init("left-hover", .AlwaysGrowsWhenTypingAtEdges);
            left.glyphMarginClassName = "glyph-error";
            left.glyphMarginHoverMessage = &.{"Original glyph hover"};
            var right = model.ModelDecorationOptions.init("right-hover", .AlwaysGrowsWhenTypingAtEdges);
            right.glyphMarginClassName = "glyph-error";
            right.glyphMarginHoverMessage = &.{"Modified glyph hover"};
            const left_ids = try diff.originalModel().deltaDecorations(&.{}, &.{.{ .range = Range.init(1, 1, 1, 1), .options = &left }}, 91);
            defer a.free(left_ids);
            const right_ids = try diff.modifiedModel().deltaDecorations(&.{}, &.{.{ .range = Range.init(1, 1, 1, 1), .options = &right }}, 91);
            defer a.free(right_ids);
            var frame: std.Io.Writer.Allocating = .init(a);
            defer frame.deinit();
            try renderFrame(wb, &frame.writer);
            const GlyphHoverController = @import("../../browser/glyphHoverController.zig").GlyphHoverController;
            try std.testing.expect(diff.original_editor.getInstantiatedContribution(GlyphHoverController) == null);
            const bounds = tab.element.?.boundingRect();
            var mouse: ui.MouseEvent = .{ .kind = .move, .x = bounds.x.snap(), .y = bounds.y.snap() };
            const Probe = struct {
                moves: usize = 0,
                fn observe(e: @import("../../../../browser/editorBrowser.zig").EditorMouseEvent, self: *@This()) !void {
                    if (e.event.kind == .move and e.event.is_trusted and e.event.current_target != null and e.event.document != null) self.moves += 1;
                }
            };
            var probe = Probe{};
            var listener = try diff.original_editor.on_did_mouse_event.listenDisposable(&probe, Probe.observe);
            defer listener.dispose();
            try dispatchWindowPointer(wb, mouse);
            try std.testing.expectEqual(@as(usize, 1), probe.moves);
            const original = diff.original_editor.getInstantiatedContribution(GlyphHoverController).?;
            try std.testing.expectEqual(@as(u64, 10), original.settings.delay);
            const original_widget = original.widget.?;
            try std.testing.expect(!original_widget.visible);
            try expectGlyphHoverVisible(wb, original_widget);
            try renderFrame(wb, &frame.writer);
            const rendered = try frameText(a, wb.ui_window.grid());
            defer a.free(rendered);
            try std.testing.expect(std.mem.indexOf(u8, rendered, "Original glyph hover") != null);
            mouse.x = bounds.x.snap() + diff.paneWidths().modifiedLeft();
            try dispatchWindowPointer(wb, mouse);
            try std.testing.expect(!original_widget.visible);
            const modified = diff.modified_editor.getInstantiatedContribution(GlyphHoverController).?;
            const modified_widget = modified.widget.?;
            try expectGlyphHoverVisible(wb, modified_widget);
            try wb.setUserConfigurationValue("editor.hover.enabled", .{ .string = "off" });
            try std.testing.expect(!modified_widget.visible);
            try std.testing.expectEqual(@as(@import("../../browser/hoverUtils.zig").HoverEnabled, .off), modified.settings.enabled);
            try dispatchWindowPointer(wb, mouse);
            try std.testing.expect(modified_widget.timer.pending == null);
            try wb.setUserConfigurationValue("editor.hover.enabled", .{ .string = "on" });
            var new_probe = Probe{};
            var new_listener = try diff.modified_editor.on_did_mouse_event.listenDisposable(&new_probe, Probe.observe);
            defer new_listener.dispose();
            try dispatchWindowPointer(wb, mouse);
            try std.testing.expectEqual(@as(usize, 1), new_probe.moves);
            try expectGlyphHoverVisible(wb, modified_widget);
            // Leave the editor through the real document event path.
            var outside = ui.MouseEvent{ .kind = .move, .x = 1, .y = wb.rows - 1 };
            _ = try wb.ui_window.dispatchMouseAt(&outside);
            try std.testing.expect(!original_widget.visible and !modified_widget.visible);

            // The glyph hover uses the same selectable Markdown rows as content
            // hover, and keeps the range active while it owns focus.
            mouse.x = bounds.x.snap();
            try dispatchWindowPointer(wb, mouse);
            try expectGlyphHoverVisible(wb, original_widget);
            try renderFrame(wb, &frame.writer);
            const FindRow = struct {
                fn find(node: *ui.Node) ?*ui.Node {
                    if (node.isSelectableTextRow()) return node;
                    var child = node.firstChild();
                    while (child) |next| : (child = next.nextSibling()) if (find(next)) |row| return row;
                    return null;
                }
            };
            const row = FindRow.find(original_widget.root.?) orelse return error.ExpectedSelectableGlyphRow;
            const x = row.boundingRect().x.snap();
            const y = row.boundingRect().y.snap();
            var press: ui.MouseEvent = .{ .kind = .down, .button = .left, .x = x + 9, .y = y };
            var release: ui.MouseEvent = .{ .kind = .up, .button = .left, .x = x + 14, .y = y };
            row.ownerDocument().dispatchMouse(row, &press);
            row.ownerDocument().dispatchMouse(row, &release);
            var copy: ui.KeyEvent = .{ .key = .{ .char = 'c' }, .mods = .{ .ctrl = true } };
            try std.testing.expect(diff.original_view.interface().dispatchTextSelectionCopy(&copy));
            try std.testing.expect(copy.default_prevented);
            try std.testing.expectEqualStrings("glyph", wb.clipboard_service.text.?);
        }

        test "Diff editor commands: accessible hover uses the focused real pane and updates content through verbosity events" {
            const a = std.testing.allocator;
            const io = std.testing.io;
            const TextModel = @import("../../../../common/model/textModel.zig").TextModel;
            const HoverController = @import("../../browser/contentHoverController.zig").ContentHoverController;
            const Provider = struct {
                original: *TextModel,
                increased: usize = 0,
                fn provide(context: *anyopaque, model: ITextModel, _: Position, _: CancellationToken, hover_context: ?*const languages.HoverContext) !?languages.Hover {
                    const self: *@This() = @ptrCast(@alignCast(context));
                    const detailed = if (hover_context) |value| if (value.verbosity_request) |request| request.verbosity_delta > 0 else false else false;
                    if (detailed) self.increased += 1;
                    return .{
                        .id = if (detailed) 2 else 1,
                        .range = Range.init(1, 1, 1, 5),
                        .contents = if (model.eql(self.original.interface()))
                            (if (detailed) &.{.{ .value = "Original details" }} else &.{.{ .value = "Original summary" }})
                        else
                            (if (detailed) &.{.{ .value = "Modified details" }} else &.{.{ .value = "Modified summary" }}),
                        .can_increase_verbosity = !detailed,
                        .can_decrease_verbosity = detailed,
                    };
                }
            };
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const path = try seedFile(a, io, &tmp, "accessible-hover.txt", "original");
            defer a.free(path);
            const window = try TestWindow.init(a, io, &.{}, 120, 28);
            defer window.deinit();
            const wb = window.workbench;
            try wb.language_extensions.enable();
            try wb.editors.openSnapshotDiff(wb.view_factory, io, null, path, "original", "modified", "Original", "Modified");
            const diff = wb.activeTab().?.diff.?.widget;
            var provider: Provider = .{ .original = diff.originalModel() };
            const registration = try wb.language_extensions.features.?.hover_provider.register(.{ .language = "*" }, .{ .context = &provider, .provide_hover = Provider.provide });
            defer registration.dispose();
            var frame: std.Io.Writer.Allocating = .init(a);
            defer frame.deinit();
            const service = &wb.accessible_view;
            for ([_]@TypeOf(diff.original_editor){ diff.original_editor, diff.modified_editor }, [_][]const u8{ "Original", "Modified" }) |editor, name| {
                if (diff.focusedEditor() != editor) try diff.switchSide();
                try renderFrame(wb, &frame.writer);
                const controller = editor.getContribution(HoverController).?;
                controller.showContentHover(Range.init(1, 1, 1, 2), .immediate, .keyboard, true);
                const rendered = controller.widget().widget.rendered orelse return error.MissingHover;
                var focused_index: ?usize = null;
                for (rendered.parts, 0..) |part, index| {
                    if (part.can_increase_verbosity) {
                        focused_index = index;
                        break;
                    }
                }
                const index = focused_index orelse return error.NoVerbosityHover;
                controller.widget().focusHoverPartWithIndex(index);
                try wb.commands.execute("editor.action.accessibleView");
                try std.testing.expect(service.visible());
                try std.testing.expectEqual(.Hover, service.current.?.provider.id);
                try std.testing.expect(controller.should_keep_open_on_editor_mouse_move_or_leave);
                const summary = try std.fmt.allocPrint(a, "{s} summary\n", .{name});
                defer a.free(summary);
                var value = try service.current.?.editor.model.getValue(null, false);
                defer value.deinit();
                try std.testing.expectEqualStrings(summary, value.items);
                const keys = &wb.context_keys;
                try std.testing.expect(keys.getValue("accessibleViewIsShown").boolean);
                var tab_key: ui.KeyEvent = .{ .key = .tab };
                try std.testing.expect(ui.event.dispatchEventInFocusScope(wb.ui_window.document(), &tab_key, null));
                try std.testing.expectEqual(@as(?usize, 0), service.current.?.focused_action);
                var enter: ui.KeyEvent = .{ .key = .enter };
                try std.testing.expect(ui.event.dispatchEventInFocusScope(wb.ui_window.document(), &enter, null));
                const details = try std.fmt.allocPrint(a, "{s} details\n", .{name});
                defer a.free(details);
                var updated = try service.current.?.editor.model.getValue(null, false);
                defer updated.deinit();
                try std.testing.expectEqualStrings(details, updated.items);
                try wb.commands.execute("editor.action.accessibilityHelp");
                try std.testing.expectEqual(.Help, service.current.?.provider.kind);
                var help = try service.current.?.editor.model.getValue(null, false);
                defer help.deinit();
                try std.testing.expect(std.mem.indexOf(u8, help.items, "can be decreased") != null);
                var escape: ui.KeyEvent = .{ .key = .escape };
                try std.testing.expect(ui.event.dispatchEventInFocusScope(wb.ui_window.document(), &escape, null));
                try std.testing.expectEqual(.View, service.current.?.provider.kind);
                try std.testing.expect(ui.event.dispatchEventInFocusScope(wb.ui_window.document(), &escape, null));
                try std.testing.expect(!service.visible());
                try std.testing.expect(!controller.should_keep_open_on_editor_mouse_move_or_leave);
                try std.testing.expectEqual(index, controller.widget().focusedHoverPartIndex());
                // Accessible View borrows the hover. A subsequent Quick Input
                // covers it and takes focus without waiting for pointer motion.
                try std.testing.expect(controller.isVisible());
                try wb.quick_access.showFilePicker();
                try std.testing.expect(!controller.isVisible());
                const query = wb.quick_access.widget.input.currentNode() orelse return error.MissingQuickInput;
                try std.testing.expectEqual(query, wb.ui_window.document().focusedElement() orelse return error.MissingQuickInputFocus);
                try std.testing.expect(ui.event.dispatchEventInFocusScope(wb.ui_window.document(), &escape, null));
                try std.testing.expect(!wb.quick_access.isOpen());
            }
            try std.testing.expectEqual(@as(usize, 2), provider.increased);
        }

        test "Workbench: language hover preserves provider content and copies only the selected part" {
            const a = std.testing.allocator;
            const io = std.testing.io;
            const HoverController = @import("../../browser/contentHoverController.zig").ContentHoverController;
            const Provider = struct {
                contents: []const languages.IMarkdownString,
                fn provide(context: *anyopaque, _: ITextModel, _: Position, _: CancellationToken, _: ?*const languages.HoverContext) !?languages.Hover {
                    const self: *@This() = @ptrCast(@alignCast(context));
                    return .{ .range = Range.init(1, 1, 1, 5), .contents = self.contents };
                }
            };
            const Find = struct {
                fn node(root: *ui.Node, attribute: []const u8, value: []const u8) ?*ui.Node {
                    if (root.getAttribute(attribute)) |actual| if (std.mem.eql(u8, actual, value)) return root;
                    var child = root.firstChild();
                    while (child) |next| : (child = next.nextSibling()) if (node(next, attribute, value)) |found| return found;
                    return null;
                }
            };
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const path = try seedFile(a, io, &tmp, "hover-provider.zig", "type\n");
            defer a.free(path);
            const window = try TestWindow.init(a, io, &.{path}, 100, 26);
            defer window.deinit();
            const wb = window.workbench;
            wb.theme_controller.applyThemeSettings();
            try wb.language_extensions.enable();
            const editor = wb.activeTab().?.editor;
            var frame: std.Io.Writer.Allocating = .init(a);
            defer frame.deinit();
            try renderFrame(wb, &frame.writer);
            try editor.setCursorPosition(Position.init(1, 2));
            const controller = editor.getContribution(HoverController).?;
            try std.testing.expect(!wb.language_extensions.features.?.hover_provider.has(editor.model));
            try std.testing.expect(try wb.commands.platform.execute("editor.action.showHover"));
            try std.testing.expect(!controller.isVisible());
            controller.hideContentHover();

            // The exact markdown payload returned by ZLS 0.17.0 for a Zig type keyword.
            var zls: Provider = .{ .contents = &.{.{ .value = "```zig\ntype\n```\n```zig\n(type)\n```" }} };
            const registration = try wb.language_extensions.features.?.hover_provider.register(.{ .language = "zig" }, .{ .context = &zls, .provide_hover = Provider.provide });
            defer registration.dispose();
            try std.testing.expect(try wb.commands.platform.execute("editor.action.showHover"));
            const widget = controller.widget().widget;
            const rendered = widget.rendered orelse return error.MissingZlsHover;
            try std.testing.expectEqual(@as(usize, 1), rendered.parts.len);
            try std.testing.expectEqual(@as(usize, 0), rendered.status_bar.actions.items.len);
            const first_content = rendered.parts[0].accessible_content;
            try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, first_content, "type"));
            try std.testing.expect(std.mem.indexOf(u8, first_content, "Other") == null);
            try renderFrame(wb, &frame.writer);
            var root = widget.root orelse return error.MissingHoverRoot;
            var part = Find.node(root, "data-hover-part", "0") orelse return error.MissingHoverPart;
            var copy = Find.node(part, "data-hover-copy", "true") orelse return error.MissingCopyButton;
            try std.testing.expectEqual(.hidden, copy.computedStyle().visibility);
            const copy_rect = copy.boundingRect();
            const x = copy_rect.x.snap();
            const y = copy_rect.y.snap();
            const pointer = TestWindow.dispatchWindowPointer;
            try pointer(wb, .{ .kind = .move, .x = x - 1, .y = y });
            try renderFrame(wb, &frame.writer);
            const hovered = wb.ui_window.grid();
            const pos = hovered.index(x, y);
            const glyph = pos + (std.mem.indexOfScalar(u32, hovered.cluster[pos..][0..2], '\u{ebcc}') orelse return error.MissingCopyIcon);
            const normal = hovered.fg[glyph];
            try pointer(wb, .{ .kind = .move, .x = x, .y = y });
            try pointer(wb, .{ .kind = .down, .button = .left, .x = x, .y = y });
            try renderFrame(wb, &frame.writer);
            try pointer(wb, .{ .kind = .up, .button = .left, .x = x, .y = y });
            try std.testing.expectEqualStrings(first_content, wb.clipboard_service.text orelse return error.NoClipboardAfterPointerCopy);
            try renderFrame(wb, &frame.writer);
            try std.testing.expectEqual(@as(u32, '\u{eab2}'), wb.ui_window.grid().cluster[glyph]);
            try std.testing.expectEqual(ui.cell.packColor(.{ .r = 0x73, .g = 0xc9, .b = 0x91 }), wb.ui_window.grid().fg[glyph]);
            try pointer(wb, .{ .kind = .move, .x = x - 1, .y = y });
            try renderFrame(wb, &frame.writer);
            try std.testing.expectEqual(@as(u32, '\u{eab2}'), wb.ui_window.grid().cluster[glyph]);
            try pointer(wb, .{ .kind = .move, .x = x, .y = y });
            try renderFrame(wb, &frame.writer);
            try std.testing.expectEqual(@as(u32, '\u{eab2}'), wb.ui_window.grid().cluster[glyph]);
            // The popup border lies outside the provider's hover part.
            try pointer(wb, .{ .kind = .move, .x = x + copy_rect.w.snap(), .y = y });
            try renderFrame(wb, &frame.writer);
            try std.testing.expectEqual(@as(u32, ' '), wb.ui_window.grid().cluster[glyph]);
            try pointer(wb, .{ .kind = .move, .x = x, .y = y });
            try renderFrame(wb, &frame.writer);
            try std.testing.expectEqual(@as(u32, '\u{ebcc}'), wb.ui_window.grid().cluster[glyph]);
            try std.testing.expectEqual(normal, wb.ui_window.grid().fg[glyph]);

            controller.hideContentHover();
            var extra: Provider = .{ .contents = &.{.{ .value = "Second provider documentation" }} };
            const extra_registration = try wb.language_extensions.features.?.hover_provider.register(.{ .language = "zig" }, .{ .context = &extra, .provide_hover = Provider.provide });
            defer extra_registration.dispose();
            try std.testing.expect(try wb.commands.platform.execute("editor.action.showHover"));
            try renderFrame(wb, &frame.writer);
            const multi = widget.rendered orelse return error.MissingMultipleProviderHover;
            try std.testing.expectEqual(@as(usize, 2), multi.parts.len);
            try std.testing.expectEqual(@as(usize, 0), multi.status_bar.actions.items.len);
            controller.widget().focusHoverPartWithIndex(1);
            try renderFrame(wb, &frame.writer);
            root = widget.root orelse return error.MissingHoverRoot;
            part = Find.node(root, "data-hover-part", "1") orelse return error.MissingHoverPart;
            copy = Find.node(part, "data-hover-copy", "true") orelse return error.MissingCopyButton;
            try std.testing.expectEqual(.visible, copy.computedStyle().visibility);
            const rect = copy.boundingRect();
            const grid = wb.ui_window.grid();
            const start = grid.index(rect.x.snap(), rect.y.snap());
            try std.testing.expect(std.mem.indexOfScalar(u32, grid.cluster[start..][0..2], '\u{ebcc}') != null);
            try std.testing.expect(part.ownerDocument().focus(part));
            _ = part.ownerDocument().dispatchKey(.tab, .{});
            try std.testing.expectEqual(copy, part.ownerDocument().activeElement().?);
            _ = copy.ownerDocument().dispatchKey(.enter, .{});
            try std.testing.expectEqualStrings(multi.parts[1].accessible_content, wb.clipboard_service.text orelse return error.NoClipboardAfterKeyboardCopy);
            try std.testing.expect(!std.mem.eql(u8, multi.parts[0].accessible_content, wb.clipboard_service.text.?));
        }

        test "Workbench: markdown selection in hover excludes controls and copies partial text" {
            const a = std.testing.allocator;
            const io = std.testing.io;
            const HoverController = @import("../../browser/contentHoverController.zig").ContentHoverController;
            const Provider = struct {
                fn provide(_: *anyopaque, _: ITextModel, _: Position, _: CancellationToken, _: ?*const languages.HoverContext) !?languages.Hover {
                    return .{ .range = Range.init(1, 1, 1, 5), .contents = &.{.{ .value = "Hello **world**!" }} };
                }
            };
            const Find = struct {
                fn row(root: *ui.Node) ?*ui.Node {
                    if (root.isSelectableTextRow()) return root;
                    var child = root.firstChild();
                    while (child) |node| : (child = node.nextSibling()) if (row(node)) |found| return found;
                    return null;
                }
            };
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const path = try seedFile(a, io, &tmp, "selection-hover.zig", "type\n");
            defer a.free(path);
            const window = try TestWindow.init(a, io, &.{path}, 100, 26);
            defer window.deinit();
            const wb = window.workbench;
            try wb.language_extensions.enable();
            var provider: u8 = 0;
            const registration = try wb.language_extensions.features.?.hover_provider.register(.{ .language = "zig" }, .{ .context = &provider, .provide_hover = Provider.provide });
            defer registration.dispose();
            const editor = wb.activeTab().?.editor;
            var frame: std.Io.Writer.Allocating = .init(a);
            defer frame.deinit();
            try renderFrame(wb, &frame.writer);
            try editor.setCursorPosition(Position.init(1, 2));
            try std.testing.expect(try wb.commands.platform.execute("editor.action.showHover"));
            try renderFrame(wb, &frame.writer);
            const controller = editor.getContribution(HoverController).?;
            const widget = controller.widget().widget;
            const row = Find.row(widget.root.?) orelse return error.MissingSelectableMarkdownRow;
            const x = row.boundingRect().x.snap();
            const y = row.boundingRect().y.snap();
            const Clicks = struct {
                count: usize = 0,
                fn record(context: ?*anyopaque, _: *ui.MouseEvent) void {
                    const self: *@This() = @ptrCast(@alignCast(context.?));
                    self.count += 1;
                }
                fn stop(_: ?*anyopaque, event: *ui.MouseEvent) void {
                    event.preventDefault();
                    event.stopPropagation();
                }
            };
            var clicks = Clicks{};
            // A widget can own the press and still act on click, as Sticky Scroll
            // and the suggestion details affordance do.
            try widget.root.?.addEventListener(.{ .mouse_down = Clicks.stop });
            try widget.root.?.addEventListener(.{ .context = &clicks, .capture = true, .click = Clicks.record });
            inline for (.{ .down, .up }) |kind| {
                try dispatchWindowPointer(wb, .{ .kind = kind, .button = .left, .x = x + 6, .y = y });
            }
            try std.testing.expectEqual(@as(usize, 1), clicks.count);
            try std.testing.expect(widget.root.?.removeEventListener(.{ .mouse_down = Clicks.stop }));
            var down: ui.MouseEvent = .{ .kind = .down, .button = .left, .x = x + 6, .y = y };
            row.ownerDocument().dispatchMouse(row, &down);
            // The default selection action must still see the original text row.
            try std.testing.expect(down.target == row);
            var move: ui.MouseEvent = .{ .kind = .move, .button = .left, .x = x + 11, .y = y };
            row.ownerDocument().dispatchMouse(row, &move);
            var up: ui.MouseEvent = .{ .kind = .up, .button = .left, .x = x + 11, .y = y };
            row.ownerDocument().dispatchMouse(row, &up);
            try std.testing.expect(widget.root.?.hasTextSelection());
            try renderFrame(wb, &frame.writer);
            try std.testing.expect(controller.isVisible());
            const current = Find.row(widget.root.?) orelse return error.MissingSelectableMarkdownRow;
            try std.testing.expect(current.textSelection() != null);
            var copy: ui.KeyEvent = .{ .key = .{ .char = 'c' }, .mods = .{ .ctrl = true } };
            try wb.activeTab().?.handleEditorKey(&copy, 0, null);
            try std.testing.expect(copy.default_prevented);
            try std.testing.expectEqualStrings("world", wb.clipboard_service.text.?);
            try std.testing.expect(editor.getSelection().isEmpty());
        }

        test "Workbench: Unicode exclude options open from JSON command arguments" {
            const a = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const path = try seedFile(a, io, &tmp, "unicode-command.txt", "a：b");
            defer a.free(path);
            const settings = try seedFile(a, io, &tmp, "unicode-command-settings.json", "{}");
            defer a.free(settings);
            const window = try TestWindow.init(a, io, &.{path}, 100, 20);
            defer window.deinit();
            const wb = window.workbench;
            try wb.setUserSettingsPaths(&.{settings});
            const HoverController = @import("../../browser/contentHoverController.zig").ContentHoverController;
            const hover = wb.activeTab().?.editor.getContribution(HoverController).?;
            try std.testing.expect(hover.mounted != null);
            try std.testing.expect(hover.mounted.?.unicode_hover_participant.markdown.opener != null);
            const parsed = try std.json.parseFromSlice([]const std.json.Value, a, "[{\"codePoint\":65306,\"reason\":{\"kind\":0,\"confusableWith\":\":\",\"notAmbiguousInLocales\":[\"en-\"]},\"inComment\":false,\"inString\":false}]", .{});
            defer parsed.deinit();
            const argument = @import("../../../../../platform/commands/common/commands.zig").CommandArgument;
            try std.testing.expect(try wb.commands.platform.executeWithArgument("editor.action.unicodeHighlight.showExcludeOptions", argument.from([]const std.json.Value, &parsed.value)));
            try std.testing.expect(wb.quick_access.isPickOpen());
            const picker = wb.quick_access.inputService().pickerRef();
            try std.testing.expectEqualStrings("Configure Unicode Highlight Options", picker.placeholder);
            try std.testing.expectEqual(@as(usize, 3), picker.items.items.len);
            try std.testing.expectEqualStrings("locale:en-", picker.items.items[0].id());
            try std.testing.expect(std.mem.indexOf(u8, picker.items.items[0].item.label, "en-") != null);
            try std.testing.expectEqualStrings("character", picker.items.items[1].id());
            try std.testing.expectEqualStrings("Exclude U+ff1a \"：\" from being highlighted", picker.items.items[1].item.label);
            try std.testing.expectEqualStrings("Disable highlighting of ambiguous characters", picker.items.items[2].item.label);
            picker.setActiveIndex(1);
            var enter = ui.KeyEvent{ .key = .enter };
            wb.ui_window.document().dispatchEvent(&enter);
            try std.testing.expect(!wb.quick_access.isPickOpen());
            const allowed = wb.configuration_api.getValue("editor.unicodeHighlight.allowedCharacters") orelse return error.MissingAllowedCharacters;
            try std.testing.expect(allowed.* == .object);
            const allowed_char = allowed.*.object.get("：") orelse return error.MissingAllowedCharacter;
            try std.testing.expect(allowed_char == .bool and allowed_char.bool);
        }
    };
}
