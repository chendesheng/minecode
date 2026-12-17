// Port of `src/vs/editor/contrib/hover/test/browser/markerHoverParticipant.test.ts`.
//
// Terminal adaptation: the upstream tests inspect DOM nodes. Here the rendered
// rows are painted into a `ui.CellGrid` and read back as text. Link activation
// is dispatched through the native DOM focus and keyboard events.
const std = @import("std");

const ui = @import("ui");

const Range = @import("../../../../common/core/range.zig").Range;
const ModelDecorationOptions = @import("../../../../common/model.zig").ModelDecorationOptions;
const MarkerService = @import("../../../../../platform/markers/common/markerService.zig").MarkerService;
const markers = @import("../../../../../platform/markers/common/markers.zig");
const MarkerDecorationsService = @import("../../../../common/services/markerDecorationsService.zig").MarkerDecorationsService;
const hoverTypes = @import("../../browser/hoverTypes.zig");
const MarkerHover = @import("../../browser/markerHoverParticipant.zig").MarkerHover;
const MarkerHoverParticipant = @import("../../browser/markerHoverParticipant.zig").MarkerHoverParticipant;
const TestModel = @import("../../../../test/common/port/testSupport.zig").TestModel;

const DummyStatusBar = struct {
    fn addAction(_: *anyopaque, _: hoverTypes.HoverActionOptions) hoverTypes.IEditorHoverAction {
        return .{ .context = undefined, .set_enabled = setEnabled };
    }
    fn setEnabled(_: *anyopaque, _: bool) void {}
    fn hasContent(_: *anyopaque) bool {
        return false;
    }
    fn append(_: *anyopaque, _: *ui.Node) void {}
};

fn noop(_: *anyopaque) void {}
fn noopDimensions(_: *anyopaque, _: usize, _: usize) void {}

var dummy_status_bar: hoverTypes.IEditorHoverStatusBar = .{
    .context = undefined,
    .add_action = DummyStatusBar.addAction,
    .has_content = DummyStatusBar.hasContent,
    .append = DummyStatusBar.append,
};

fn renderContext() hoverTypes.IEditorHoverRenderContext {
    // The marker participant renders the rows directly and does not use the
    // status bar.
    return .{
        .context = undefined,
        .fragment = null,
        .status_bar = &dummy_status_bar,
        .hide = noop,
        .on_contents_changed = noop,
        .set_minimum_dimensions = noopDimensions,
        .focus = noop,
    };
}

fn validForAnchor(part: *const hoverTypes.IHoverPart, anchor: *const hoverTypes.HoverAnchor) bool {
    if (anchor.getType() != .range) return false;
    const range = anchor.getRange();
    return part.range.startColumn <= range.startColumn and
        part.range.endColumn >= range.endColumn;
}

fn makePart(owner: *MarkerHoverParticipant, hover: *MarkerHover) hoverTypes.IHoverPart {
    return .{
        .owner = owner,
        .range = hover.range,
        .data = hover,
        .is_valid_for_hover_anchor = validForAnchor,
    };
}

test "marker hover: renders diagnostics by severity without changing input order" {
    const testing = std.testing;
    const allocator = testing.allocator;

    var participant = MarkerHoverParticipant.init(allocator, undefined, null);
    defer participant.deinit();

    var hovers = [_]MarkerHover{
        .{ .range = Range.init(1, 10, 1, 15), .severity = markers.MarkerSeverity.Hint, .message = "Hint diagnostic" },
        .{ .range = Range.init(1, 10, 1, 15), .severity = markers.MarkerSeverity.Info, .message = "Info diagnostic" },
        .{ .range = Range.init(1, 10, 1, 15), .severity = markers.MarkerSeverity.Warning, .message = "First warning" },
        .{ .range = Range.init(1, 12, 1, 15), .severity = markers.MarkerSeverity.Warning, .message = "Second warning" },
        .{ .range = Range.init(1, 14, 1, 15), .severity = markers.MarkerSeverity.Error, .message = "Expected to find )" },
    };
    var parts: [hovers.len]hoverTypes.IHoverPart = undefined;
    for (&parts, 0..) |*part, index| part.* = makePart(&participant, &hovers[index]);
    const original_order = parts;

    const interface = participant.interface();
    const context = renderContext();
    const rendered = try interface.render_hover_parts.?(interface.context, &context, &parts);
    try testing.expectEqual(@as(usize, 5), rendered.len);

    const expected = [_][]const u8{
        "Error: Expected to find )",
        "Warning: First warning",
        "Warning: Second warning",
        "Info: Info diagnostic",
        "Hint: Hint diagnostic",
    };
    for (rendered, 0..) |part, index| {
        try testing.expectEqualStrings(expected[index], interface.get_accessible_content.?(interface.context, &part.hover_part));
    }
    // Rendering sorts a copy of the part list, matching upstream.
    for (&parts, original_order) |part, original| {
        try testing.expectEqual(original.data, part.data);
        try testing.expectEqual(original.range.startColumn, part.range.startColumn);
        try testing.expectEqual(original.range.endColumn, part.range.endColumn);
    }
}

test "marker hover: multiline message, source and code render as rows" {
    const testing = std.testing;
    const allocator = testing.allocator;

    var participant = MarkerHoverParticipant.init(allocator, undefined, null);
    defer participant.deinit();

    var hover = MarkerHover{
        .range = Range.init(1, 1, 1, 5),
        .severity = markers.MarkerSeverity.Warning,
        .message = "First line\nSecond line",
        .source = "test-source",
        .code = "test-code",
    };
    var part = makePart(&participant, &hover);
    const interface = participant.interface();
    const context = renderContext();
    const rendered = try interface.render_hover_parts.?(interface.context, &context, &[1]hoverTypes.IHoverPart{part});
    try testing.expectEqual(@as(usize, 1), rendered.len);

    var window = try ui.Window.init(allocator, .{ .cols = 60, .rows = 8 });
    defer window.deinit();
    const doc = window.document();
    const root = try doc.createElement(.div);
    try root.setStyle(.{ .position = .absolute, .width = .{ .percent = 100 }, .height = .{ .percent = 100 } });
    doc.setRoot(root);

    const rendered_part = rendered[0];
    _ = try rendered_part.build(rendered_part.context, doc, root, 40, 0);
    try window.paintFrame();
    const grid = window.grid();

    const row0 = try grid.rowText(allocator, 0);
    defer allocator.free(row0);
    const row1 = try grid.rowText(allocator, 1);
    defer allocator.free(row1);
    const row2 = try grid.rowText(allocator, 2);
    defer allocator.free(row2);
    try testing.expect(std.mem.indexOf(u8, row0, "First line") != null);
    try testing.expect(std.mem.indexOf(u8, row1, "Second line") != null);
    try testing.expect(std.mem.indexOf(u8, row2, "test-source(test-code)") != null);
    try testing.expectEqualStrings("Warning: First line\nSecond line", interface.get_accessible_content.?(interface.context, &part));
}

test "marker hover: preserves a single diagnostic with multiline text, code and related information" {
    const a = std.testing.allocator;
    const Probe = struct {
        opened: usize = 0,
        code: bool = false,
        related: bool = false,
        fn open(context: *anyopaque, resource: @import("../../../../../base/common/stdUri.zig").Components, selection: ?@import("../../../../../platform/editor/common/editor.zig").ITextEditorSelection) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.opened += 1;
            if (selection) |s| {
                self.related = std.mem.eql(u8, resource.path, "/related.ts") and s.start_line_number == 2 and s.start_column == 3 and s.end_line_number == null and s.end_column == null;
            } else self.code = std.mem.eql(u8, resource.scheme, "https") and std.mem.eql(u8, resource.authority, "example.com") and std.mem.eql(u8, resource.path, "/diagnostic");
        }
    };
    var probe: Probe = .{};
    var participant = MarkerHoverParticipant.init(a, undefined, null);
    defer participant.deinit();
    participant.opener = .{ .context = &probe, .open_resource = Probe.open };
    var hover: MarkerHover = .{
        .range = Range.init(1, 1, 1, 5),
        .severity = markers.MarkerSeverity.Warning,
        .message = "First line\nSecond line",
        .source = "test-source",
        .code = "test-code",
        .code_target = .{ .scheme = "https", .authority = "example.com", .path = "/diagnostic" },
        .related_information = &.{.{ .resource = .{ .scheme = "file", .path = "/related.ts" }, .message = "Related message", .start_line_number = 2, .start_column = 3, .end_line_number = 2, .end_column = 6 }},
    };
    const part = makePart(&participant, &hover);
    const interface = participant.interface();
    const context = renderContext();
    const rendered = try interface.render_hover_parts.?(interface.context, &context, &.{part});
    try std.testing.expectEqual(@as(usize, 1), rendered.len);
    try std.testing.expectEqual(part.data, rendered[0].hover_part.data);
    try std.testing.expectEqualStrings("Warning: First line\nSecond line\nrelated.ts(2, 3): Related message", interface.get_accessible_content.?(interface.context, &part));
    var window = try ui.Window.init(a, .{ .cols = 60, .rows = 8 });
    defer window.deinit();
    const doc = window.document();
    const root = try doc.createElement(.div);
    try root.setStyle(.{ .position = .absolute, .width = .{ .percent = 100 }, .height = .{ .percent = 100 } });
    doc.setRoot(root);
    _ = try rendered[0].build(rendered[0].context, doc, root, 40, 0);
    try window.paintFrame();
    const grid = window.grid();
    for ([_][]const u8{ "First line", "Second line", "test-source", "related.ts(2, 3): Related message" }, 0..) |expected, i| {
        const row = try grid.rowText(a, i);
        defer a.free(row);
        try std.testing.expect(std.mem.indexOf(u8, row, expected) != null);
    }
    try std.testing.expect(doc.moveFocusWithin(root, .forward));
    _ = doc.dispatchKey(.enter, .{});
    try std.testing.expect(doc.moveFocusWithin(root, .forward));
    _ = doc.dispatchKey(.enter, .{});
    try std.testing.expectEqual(@as(usize, 2), probe.opened);
    try std.testing.expect(probe.code and probe.related);
}

test "marker hover: marker decorations resolve to hover parts" {
    const testing = std.testing;
    const allocator = testing.allocator;

    var model = try TestModel.init(allocator, "some text", "plaintext");
    defer model.deinit();
    var marker_service = MarkerService.init(allocator);
    defer marker_service.deinit();
    const service = try MarkerDecorationsService.init(allocator, &marker_service);
    defer service.deinit();
    try service.registerModel(model.model);

    const resource = try markers.Resource.fromUri(allocator, model.model.uri());
    defer {
        var owned = resource;
        owned.deinit(allocator);
    }
    try marker_service.changeOne("test", resource, &.{
        .{
            .message = "Problem",
            .source = "test-source",
            .severity = markers.MarkerSeverity.Error,
            .start_line_number = 1,
            .start_column = 1,
            .end_line_number = 1,
            .end_column = 5,
        },
    }, null);

    const decorations = try model.model.getLineDecorations(1, 0, false);
    defer model.model.getAllocator().free(decorations);

    var participant = MarkerHoverParticipant.init(allocator, model.model, service);
    defer participant.deinit();
    const interface = participant.interface();
    var anchor = hoverTypes.HoverAnchor{ .range = hoverTypes.HoverRangeAnchor.init(0, Range.init(1, 2, 1, 2)) };
    const parts = interface.compute_sync.?(interface.context, &anchor, decorations, .mouse);
    try testing.expectEqual(@as(usize, 1), parts.len);
    try testing.expectEqual(@as(usize, 1), parts[0].range.startColumn);
    try testing.expectEqual(@as(usize, 5), parts[0].range.endColumn);
    const hover: *const MarkerHover = @ptrCast(@alignCast(parts[0].data.?));
    try testing.expectEqualStrings("Problem", hover.message);
    try testing.expectEqualStrings("test-source", hover.source.?);
    try testing.expect(parts[0].isValidForHoverAnchor(&anchor));

    var outside = hoverTypes.HoverAnchor{ .range = hoverTypes.HoverRangeAnchor.init(0, Range.init(1, 6, 1, 6)) };
    try testing.expect(!parts[0].isValidForHoverAnchor(&outside));
}

test "marker hover: marker decorations without markers are ignored" {
    const testing = std.testing;
    const allocator = testing.allocator;
    var model = try TestModel.init(allocator, "some text", "plaintext");
    defer model.deinit();
    var marker_service = MarkerService.init(allocator);
    defer marker_service.deinit();
    const service = try MarkerDecorationsService.init(allocator, &marker_service);
    defer service.deinit();
    try service.registerModel(model.model);

    var options = ModelDecorationOptions.init("not a marker", .AlwaysGrowsWhenTypingAtEdges);
    options.className = "line-insert";
    const delta = [_]@import("../../../../common/model.zig").ModelDeltaDecoration{.{
        .range = Range.init(1, 1, 1, 5),
        .options = &options,
    }};
    const ids = try model.model.deltaDecorations(&.{}, &delta, 0);
    defer allocator.free(ids);
    const decorations = try model.model.getLineDecorations(1, 0, false);
    defer model.model.getAllocator().free(decorations);

    var participant = MarkerHoverParticipant.init(allocator, model.model, service);
    defer participant.deinit();
    const interface = participant.interface();
    var anchor = hoverTypes.HoverAnchor{ .range = hoverTypes.HoverRangeAnchor.init(0, Range.init(1, 2, 1, 2)) };
    const parts = interface.compute_sync.?(interface.context, &anchor, decorations, .mouse);
    try testing.expectEqual(@as(usize, 0), parts.len);
}

const ITextModel = @import("../../../../common/model.zig").ITextModel;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const time_compat = @import("../../../../../base/common/timeCompat.zig");
const languages = @import("../../../../common/languages.zig");
const CancellationToken = @import("../../../../../base/common/cancellation.zig").CancellationToken;
const Position = @import("../../../../common/core/position.zig").Position;

pub fn MountedTests(comptime Desktop: type, comptime createView: anytype, comptime window_fixture: type, comptime text_files: type) type {
    const TestWindow = window_fixture.TestWindow(Desktop.TerminalWorkbench, createView);
    const renderFrame = Desktop.renderFrame;
    const seedFile = window_fixture.seedFile;
    return struct {
        test "Diff editor commands: marker hover opens related locations from both real diff resources" {
            const a = std.testing.allocator;
            const io = std.testing.io;
            const HoverController = @import("../../browser/contentHoverController.zig").ContentHoverController;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const path = try seedFile(a, io, &tmp, "marker-hover.txt", "original");
            defer a.free(path);
            const target = try seedFile(a, io, &tmp, "related file.txt", "header\n😀target\n");
            defer a.free(target);
            const absolute_target = try text_files.absolutePath(a, io, target);
            defer a.free(absolute_target);
            const window = try TestWindow.init(a, io, &.{}, 120, 28);
            defer window.deinit();
            const wb = window.workbench;
            try wb.language_extensions.enable();
            try wb.editors.openSnapshotDiff(wb.view_factory, io, null, path, "original", "modified", "Original", "Modified");
            const tab = wb.activeTab().?;
            const diff = tab.diff.?.widget;
            const FindLink = struct {
                fn find(node: *ui.Node) ?*ui.Node {
                    if (node.getAttribute("data-marker-hover-link")) |target_id| if (std.mem.eql(u8, target_id, "0")) return node;
                    var child = node.firstChild();
                    while (child) |value| : (child = value.nextSibling()) if (find(value)) |link| return link;
                    return null;
                }
            };
            var frame: std.Io.Writer.Allocating = .init(a);
            defer frame.deinit();
            for ([_]@TypeOf(diff.original_editor){ diff.original_editor, diff.modified_editor }) |editor| {
                try wb.part.activeView().?.activateTab(tab);
                if (diff.focusedEditor() != editor) try diff.switchSide();
                try renderFrame(wb, &frame.writer);
                var resource = try markers.Resource.fromUri(a, editor.model.uri());
                defer resource.deinit(a);
                try wb.marker_service.changeOne("related-test", resource, &.{.{
                    .message = "Diagnostic message",
                    .severity = markers.MarkerSeverity.Warning,
                    .start_line_number = 1,
                    .start_column = 1,
                    .end_line_number = 1,
                    .end_column = 5,
                    .related_information = &.{.{ .resource = .{ .scheme = "file", .path = absolute_target }, .message = "Related declaration", .start_line_number = 2, .start_column = 3, .end_line_number = 2, .end_column = 4 }},
                }}, null);
                const decorations = try editor.model.getLineDecorations(1, 0, false);
                defer a.free(decorations);
                const marker_decorations = editor.marker_decorations orelse return error.MissingMarkerDecorations;
                for (decorations) |decoration| {
                    if (marker_decorations.getMarker(editor.model, decoration.id) != null) break;
                } else return error.MissingMarkerDecoration;
                const controller = editor.getContribution(HoverController) orelse return error.MissingHover;
                controller.showContentHover(Range.init(1, 1, 1, 2), .immediate, .keyboard, true);
                try std.testing.expect(controller.widget().isVisible());
                try renderFrame(wb, &frame.writer);
                const hover = controller.widget().widget;
                try std.testing.expect(hover.isVisible());
                const accessible = hover.widgetContent() orelse return error.MissingMarkerHover;
                try std.testing.expect(std.mem.indexOf(u8, accessible, "related file.txt(2, 3): Related declaration") != null);
                const link = FindLink.find(hover.root orelse return error.MissingHoverRoot) orelse return error.MissingRelatedLink;
                var click: ui.MouseEvent = .{ .kind = .click, .x = 0, .y = 0 };
                link.ownerDocument().dispatchMouse(link, &click);
                // The link schedules editor activation after this event returns.
                try std.testing.expect(wb.activeTab().? == tab);
                for (0..5000) |_| {
                    _ = wb.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
                    if (wb.activeTab().? != tab) break;
                    time_compat.sleepMillis(std.testing.io, 1);
                }
                const related = wb.activeTab().?;
                try std.testing.expect(related != tab and related.file_input != null);
                try std.testing.expect(!related.editor.isReadOnly());
                try std.testing.expectEqual(Position.init(2, 5), related.editor.modelCursorPosition());
                controller.hideContentHover();
            }
        }

        test "Diff editor commands: marker hover queries the full diagnostic and transfers quick fixes without a second invocation" {
            const a = std.testing.allocator;
            const io = std.testing.io;

            const HoverController = @import("../../browser/contentHoverController.zig").ContentHoverController;
            const Disposable = @import("../../../../../base/common/lifecycle.zig").IDisposable;
            const Provider = struct {
                calls: usize = 0,
                cancelled: usize = 0,
                runs: usize = 0,
                last_model: ?ITextModel = null,
                last_range: ?Range = null,
                only_quickfix: bool = false,
                callback: ?languages.CodeActionCallback = null,
                fn provide(_: *anyopaque, _: Allocator, _: ITextModel, _: Range, _: languages.CodeActionContext, _: CancellationToken) !languages.CodeActionList {
                    return .{};
                }
                fn request(context: *anyopaque, _: Allocator, model: ITextModel, range: Range, action_context: languages.CodeActionContext, _: CancellationToken, callback: languages.CodeActionCallback) !?Disposable {
                    const self: *@This() = @ptrCast(@alignCast(context));
                    if (action_context.trigger_kind != 1) {
                        callback.complete(callback.context, .{});
                        return null;
                    }
                    self.calls += 1;
                    self.last_model = model;
                    self.last_range = range;
                    self.only_quickfix = std.mem.eql(u8, action_context.only orelse "", "quickfix");
                    self.callback = callback;
                    return Disposable.from(@This(), self, cancel);
                }
                fn cancel(self: *@This()) void {
                    self.cancelled += 1;
                    self.callback = null;
                }
                fn resolve(self: *@This(), actions: []const languages.CodeAction) void {
                    const callback = self.callback orelse return;
                    self.callback = null;
                    callback.complete(callback.context, .{ .actions = actions });
                }
                fn run(context: *anyopaque) !void {
                    const self: *@This() = @ptrCast(@alignCast(context));
                    self.runs += 1;
                }
            };
            const FindStatusAction = struct {
                fn find(node: *ui.Node, wanted: usize) ?*ui.Node {
                    var buffer: [32]u8 = undefined;
                    const id = std.fmt.bufPrint(&buffer, "{d}", .{wanted}) catch unreachable;
                    if (node.getAttribute("data-hover-status-action")) |value| if (std.mem.eql(u8, value, id)) return node;
                    var child = node.firstChild();
                    while (child) |value| : (child = value.nextSibling()) if (find(value, wanted)) |found| return found;
                    return null;
                }
            };
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const path = try seedFile(a, io, &tmp, "marker-fix.txt", "old line\nsecond line");
            defer a.free(path);
            const window = try TestWindow.init(a, io, &.{}, 120, 28);
            defer window.deinit();
            const wb = window.workbench;
            try wb.language_extensions.enable();
            try wb.editors.openSnapshotDiff(wb.view_factory, io, null, path, "old line\nsecond line", "new line\nsecond line", "Original", "Modified");
            const tab = wb.activeTab().?;
            const diff = tab.diff.?.widget;
            var options = diff.currentOptions();
            options.read_only = false;
            _ = try diff.updateOptions(options);
            var provider: Provider = .{};
            try wb.commands.registerCommand(.{ .id = "test.markerQuickFix", .context = &provider, .run = Provider.run }, .{ .id = "test.markerQuickFix", .title = "Fix diagnostic" }, .{ .show_in_palette = false });
            defer wb.commands.unregister("test.markerQuickFix");
            const registered = try wb.language_extensions.features.?.code_action_provider.register(.{ .language = "*" }, .{ .context = &provider, .provide_code_actions = Provider.provide, .request_code_actions = Provider.request, .provided_kinds = &.{ "quickfix", "refactor" } });
            defer registered.dispose();
            const range = Range.init(1, 2, 2, 4);
            for ([_]@TypeOf(diff.original_editor){ diff.original_editor, diff.modified_editor }) |editor| {
                var resource = try markers.Resource.fromUri(a, editor.model.uri());
                defer resource.deinit(a);
                try wb.marker_service.changeOne("marker-fix", resource, &.{.{ .message = "Fix this diagnostic", .severity = markers.MarkerSeverity.Error, .start_line_number = 1, .start_column = 2, .end_line_number = 2, .end_column = 4 }}, null);
            }
            var frame: std.Io.Writer.Allocating = .init(a);
            defer frame.deinit();
            try diff.switchSide();
            try renderFrame(wb, &frame.writer);
            const original = diff.original_editor.getContribution(HoverController).?;
            original.showContentHover(Range.init(1, 2, 1, 3), .immediate, .keyboard, true);
            try std.testing.expect(original.widget().isVisible());
            try std.testing.expectEqual(@as(usize, 0), provider.calls);
            // Copy belongs to the diagnostic part, not the status bar.
            try std.testing.expectEqual(@as(usize, 1), original.widget().widget.rendered.?.status_bar.actions.items.len);
            try std.testing.expectEqualStrings("View Problem", original.widget().widget.rendered.?.status_bar.actions.items[0].label);
            try std.testing.expect(original.widget().widget.rendered.?.parts[0].can_copy);
            original.hideContentHover();
            try diff.switchSide();
            try renderFrame(wb, &frame.writer);
            const modified = diff.modified_editor.getContribution(HoverController).?;
            modified.showContentHover(Range.init(1, 2, 1, 3), .immediate, .keyboard, true);
            try std.testing.expectEqual(@as(usize, 1), provider.calls);
            try std.testing.expect(provider.last_model.?.eql(diff.modifiedModel().interface()));
            try std.testing.expectEqual(range, provider.last_range.?);
            try std.testing.expect(provider.only_quickfix);
            const status = modified.widget().widget.rendered.?.status_bar;
            try std.testing.expectEqualStrings(" ", status.message.?);
            const checking = time_compat.milliTimestamp(std.testing.io) + 250;
            for (0..64) |_| {
                if (std.mem.eql(u8, status.message orelse "", "Checking for quick fixes...")) break;
                _ = wb.window_events.dispatch(checking);
            }
            try std.testing.expectEqualStrings("Checking for quick fixes...", status.message.?);
            provider.resolve(&.{ .{ .title = "Fix diagnostic", .kind = "quickfix", .command = .{ .id = "test.markerQuickFix", .title = "Fix diagnostic" } }, .{ .title = "Not a quick fix", .kind = "refactor" } });
            try std.testing.expect(status.message == null);
            try std.testing.expectEqual(@as(usize, 2), status.actions.items.len);
            var saw_quick_fix = false;
            for (status.actions.items) |action| {
                if (std.mem.eql(u8, action.label, "Quick Fix...")) saw_quick_fix = true;
                try std.testing.expect(!std.mem.eql(u8, action.label, "Copy"));
            }
            try std.testing.expect(saw_quick_fix);
            try renderFrame(wb, &frame.writer);
            var quick_fix_index: ?usize = null;
            for (status.actions.items, 0..) |action, index| {
                if (std.mem.eql(u8, action.label, "Quick Fix...")) quick_fix_index = index;
            }
            const button = FindStatusAction.find(modified.widget().widget.root.?, quick_fix_index orelse return error.MissingQuickFixStatusButton) orelse return error.MissingQuickFixStatusButton;
            var click: ui.MouseEvent = .{ .kind = .click, .x = 0, .y = 0 };
            button.ownerDocument().dispatchMouse(button, &click);
            const menu = wb.context_menu_service.current orelse return error.MissingQuickFixMenu;
            try std.testing.expectEqualStrings("Fix diagnostic", menu.items.items[1].label);
            try std.testing.expectEqual(@as(usize, 1), provider.calls);
            try wb.commands.execute("acceptSelectedCodeAction");
            try std.testing.expectEqual(@as(usize, 1), provider.runs);
            modified.hideContentHover();
            modified.showContentHover(Range.init(1, 2, 1, 3), .immediate, .keyboard, true);
            try std.testing.expect(provider.callback != null);
            modified.hideContentHover();
            try std.testing.expect(provider.callback == null and provider.cancelled == 1);
            modified.showContentHover(Range.init(1, 2, 1, 3), .immediate, .keyboard, true);
            provider.resolve(&.{});
            try std.testing.expectEqualStrings("No quick fixes available", modified.widget().widget.rendered.?.status_bar.message.?);
            modified.hideContentHover();
            modified.showContentHover(Range.init(1, 2, 1, 3), .immediate, .keyboard, true);
            try std.testing.expectEqualStrings("No quick fixes available", modified.widget().widget.rendered.?.status_bar.message.?);
            modified.hideContentHover();
        }

        test "Diff editor commands: marker hover menu actions inherit workbench context and select the owning pane range" {
            const a = std.testing.allocator;
            const io = std.testing.io;
            const marker_types = @import("../../../../../platform/markers/common/markers.zig");
            const action_types = @import("../../../../../platform/actions/common/actions.zig");
            const Expr = @import("../../../../../platform/contextkey/common/contextkey.zig").Expr;
            const HoverController = @import("../../browser/contentHoverController.zig").ContentHoverController;
            const Probe = struct {
                calls: usize = 0,
                fn run(context: *anyopaque) !void {
                    const self: *@This() = @ptrCast(@alignCast(context));
                    self.calls += 1;
                }
                fn find(node: *ui.Node) ?*ui.Node {
                    if (node.getAttribute("data-hover-status-action")) |id| if (std.mem.eql(u8, id, "1")) return node;
                    var child = node.firstChild();
                    while (child) |value| : (child = value.nextSibling()) if (find(value)) |found| return found;
                    return null;
                }
            };
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const path = try seedFile(a, io, &tmp, "marker-menu.txt", "original");
            defer a.free(path);
            const window = try TestWindow.init(a, io, &.{}, 120, 28);
            defer window.deinit();
            const wb = window.workbench;
            try wb.language_extensions.enable();
            try wb.editors.openSnapshotDiff(wb.view_factory, io, null, path, "original", "modified", "Original", "Modified");
            const diff = wb.activeTab().?.diff.?.widget;
            var options = diff.currentOptions();
            options.read_only = false;
            _ = try diff.updateOptions(options);
            var probe: Probe = .{};
            try wb.commands.registerCommand(.{ .id = "test.markerMenu", .context = &probe, .run = Probe.run }, .{ .id = "test.markerMenu", .title = "Marker Menu Action" }, .{ .show_in_palette = false });
            defer wb.commands.unregister("test.markerMenu");
            const readonly_when = Expr{ .Defined = "editorReadonly" };
            const writable_when = Expr{ .Not = "editorReadonly" };
            const readonly_item = try wb.commands.menus.appendMenuItemTracked(action_types.menu_ids.MarkerHoverStatusBar, .{ .command = .{ .id = "test.markerMenu", .title = "Read-only Diagnostic Action" }, .when = &readonly_when });
            defer readonly_item.dispose();
            const writable_item = try wb.commands.menus.appendMenuItemTracked(action_types.menu_ids.MarkerHoverStatusBar, .{ .command = .{ .id = "test.markerMenu", .title = "Writable Diagnostic Action" }, .when = &writable_when });
            defer writable_item.dispose();
            var frame: std.Io.Writer.Allocating = .init(a);
            defer frame.deinit();
            try renderFrame(wb, &frame.writer);
            const range = Range.init(1, 2, 1, 5);
            for ([_]@TypeOf(diff.original_editor){ diff.original_editor, diff.modified_editor }, [_][]const u8{ "Read-only Diagnostic Action", "Writable Diagnostic Action" }) |editor, label| {
                var resource = try marker_types.Resource.fromUri(a, editor.model.uri());
                defer resource.deinit(a);
                try wb.marker_service.changeOne("menu-marker", resource, &.{.{ .message = "Diagnostic", .severity = marker_types.MarkerSeverity.Warning, .start_line_number = 1, .start_column = 2, .end_line_number = 1, .end_column = 5 }}, null);
                const controller = editor.getContribution(HoverController).?;
                controller.showContentHover(Range.init(1, 2, 1, 3), .immediate, .keyboard, false);
                const bar = controller.widget().widget.rendered.?.status_bar;
                try std.testing.expect(bar.message == null);
                try std.testing.expectEqual(@as(usize, 2), bar.actions.items.len);
                try std.testing.expectEqualStrings("View Problem", bar.actions.items[0].label);
                try std.testing.expectEqualStrings(label, bar.actions.items[1].label);
                try renderFrame(wb, &frame.writer);
                const node = Probe.find(controller.widget().widget.root.?) orelse return error.MissingMarkerMenuAction;
                var event: ui.MouseEvent = .{ .kind = .click, .x = 0, .y = 0 };
                node.ownerDocument().dispatchMouse(node, &event);
                try std.testing.expect(!controller.isVisible());
                const selection = editor.modelSelection();
                try std.testing.expectEqual(range, Range.init(selection.startLineNumber, selection.startColumn, selection.endLineNumber, selection.endColumn));
            }
            try std.testing.expectEqual(@as(usize, 2), probe.calls);
        }
    };
}
