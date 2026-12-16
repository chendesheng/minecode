// Terminal tests for the SCM History view pane
// (`src/vs/workbench/contrib/scm/browser/scmHistoryViewPane.zig`).
//
// Upstream covers the pane through the SCM history data source and the
// workbench tree. The terminal pane owns the row model, pagination and input
// handling directly, so these tests exercise that surface: page growth, the
// Load More row and the rendered row labels. The hover overlay is covered by
// the Workbench integration test in `workbench.zig`.

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const ui = @import("ui");
const history = @import("../../common/history.zig");
const observableModule = @import("../../../../../base/common/observableInternal/observables/observableValue.zig");
const scm_history = @import("../../browser/scmHistoryViewPane.zig");
const list_service = @import("../../../../../platform/list/browser/listService.zig");

const Emitter = @import("../../../../../base/common/event.zig").Emitter;

const editor_service = @import("../../../../services/editor/common/editorService.zig");
const command_api = @import("../../../../../platform/commands/common/commands.zig");

const TestHost = struct {
    opened: usize = 0,
    focused: usize = 0,
    opened_history: usize = 0,

    fn editors(self: *TestHost) editor_service.IEditorService {
        var result: editor_service.IEditorService = undefined;
        result.context = self;
        result.request_open_resource_uri_fn = openResource;
        result.open_diff_fn = openDiff;
        return result;
    }

    fn openResource(context: *anyopaque, uri: std.Uri, label: []const u8) !void {
        const self: *TestHost = @ptrCast(@alignCast(context));
        try testing.expectEqualStrings("test", uri.scheme);
        try testing.expect(label.len > 0);
        self.opened += 1;
    }

    fn openDiff(context: *anyopaque, lhs: editor_service.DiffOperand, rhs: editor_service.DiffOperand) !void {
        const self: *TestHost = @ptrCast(@alignCast(context));
        try testing.expectEqualStrings("old name.txt (1234)", lhs.labeled_resource.label);
        try testing.expectEqualStrings("new.txt (abcd)", rhs.labeled_resource.label);
        self.opened += 1;
    }

    fn openChanges(context: *anyopaque, argument: command_api.CommandArgument) anyerror!void {
        const request = argument.as(scm_history.ViewChanges) orelse return error.ExpectedHistoryItem;
        try testing.expectEqualStrings("commit-0", request.item.id);
        const self: *TestHost = @ptrCast(@alignCast(context));
        self.opened_history += 1;
    }

    fn focusEditor(context: *anyopaque) void {
        const self: *TestHost = @ptrCast(@alignCast(context));
        self.focused += 1;
    }
};

/// Linear history provider: `total` commits, newest first. `provideHistoryItems`
/// slices `[skip, skip + limit)` like the Git extension and records the request
/// so the pane's pagination is observable.
const TestHistoryProvider = struct {
    allocator: Allocator,
    total: usize,
    base: history.ISCMHistoryProvider = undefined,
    current: history.ISCMHistoryItemRef = undefined,
    ref_observable: *observableModule.ObservableValue(?history.ISCMHistoryItemRef, void) = undefined,
    ref_changes_observable: *observableModule.ObservableValue(history.ISCMHistoryItemRefsChangeEvent, void) = undefined,
    fetch_count: usize = 0,
    last_skip: ?usize = null,
    last_limit: usize = 0,
    /// When set, every history item also has a second parent that is not part
    /// of the loaded page, the shape that used to rasterize as a diagonal.
    merge_parents: bool = false,

    fn init(self: *TestHistoryProvider, allocator: Allocator, total: usize) !void {
        self.allocator = allocator;
        self.total = total;
        self.fetch_count = 0;
        self.last_skip = null;
        self.last_limit = 0;
        self.merge_parents = false;
        self.current = .{ .id = "main", .name = "main", .revision = "commit-0" };
        self.ref_observable = try observableModule.observableValue(?history.ISCMHistoryItemRef, void, allocator, "test.historyItemRef", self.current, null);
        self.ref_changes_observable = try observableModule.observableValue(history.ISCMHistoryItemRefsChangeEvent, void, allocator, "test.historyItemRefChanges", .{}, null);
        self.base = .{
            .context = self,
            .history_item_ref = self.ref_observable.observable(),
            .history_item_ref_changes = self.ref_changes_observable.observable(),
            .provide_history_item_refs_fn = provideRefs,
            .provide_history_items_fn = provideItems,
            .provide_history_item_changes_fn = provideChanges,
            .resolve_history_item_refs_common_ancestor_fn = resolveCommonAncestor,
        };
    }

    fn deinit(self: *TestHistoryProvider) void {
        self.ref_observable.destroy();
        self.ref_changes_observable.destroy();
    }

    fn interface(self: *TestHistoryProvider) *history.ISCMHistoryProvider {
        return &self.base;
    }

    fn provideRefs(context: *anyopaque, allocator: Allocator, ids: ?[]const []const u8) ![]history.ISCMHistoryItemRef {
        _ = context;
        _ = ids;
        return allocator.alloc(history.ISCMHistoryItemRef, 0);
    }

    fn provideChanges(context: *anyopaque, allocator: Allocator, id: []const u8, parent: ?[]const u8) ![]history.ISCMHistoryItemChange {
        _ = context;
        _ = id;
        _ = parent;
        return allocator.alloc(history.ISCMHistoryItemChange, 0);
    }

    fn resolveCommonAncestor(context: *anyopaque, allocator: Allocator, ids: []const []const u8) !?[]u8 {
        _ = context;
        _ = allocator;
        _ = ids;
        return null;
    }

    const CapturedPage = struct {
        total: usize,
        skip: usize,
        limit: usize,
        owner: std.Thread.Id,

        fn run(context: *anyopaque, allocator: Allocator, _: std.Io) ![]history.ISCMHistoryItem {
            const page: *CapturedPage = @ptrCast(@alignCast(context));
            try testing.expect(page.owner != std.Thread.getCurrentId());
            var snapshot: TestHistoryProvider = undefined;
            snapshot.total = page.total;
            snapshot.fetch_count = 0;
            snapshot.merge_parents = false;
            return provideItems(&snapshot, allocator, .{ .skip = page.skip, .limit = .{ .count = page.limit } });
        }
    };

    fn capturePage(context: *anyopaque, allocator: Allocator, options: history.ISCMHistoryOptions) !history.HistoryItemsRequest {
        const self: *TestHistoryProvider = @ptrCast(@alignCast(context));
        const page = try allocator.create(CapturedPage);
        self.fetch_count += 1;
        self.last_skip = options.skip;
        self.last_limit = options.limit.count;
        page.* = .{ .total = self.total, .skip = options.skip.?, .limit = options.limit.count, .owner = std.Thread.getCurrentId() };
        return .{ .context = page, .read = CapturedPage.run };
    }

    fn provideItems(context: *anyopaque, allocator: Allocator, options: history.ISCMHistoryOptions) ![]history.ISCMHistoryItem {
        const self: *TestHistoryProvider = @ptrCast(@alignCast(context));
        self.fetch_count += 1;
        self.last_skip = options.skip;
        const requested = switch (options.limit) {
            .count => |count| count,
            .none => self.total,
            .id => 1,
        };
        self.last_limit = requested;
        const skip = options.skip orelse 0;
        if (skip >= self.total) return allocator.alloc(history.ISCMHistoryItem, 0);
        const end = @min(self.total, skip + requested);

        const items = try allocator.alloc(history.ISCMHistoryItem, end - skip);
        for (items, skip..) |*item, index| {
            const id = try std.fmt.allocPrint(allocator, "commit-{d}", .{index});
            const subject = try std.fmt.allocPrint(allocator, "subject {d}", .{index});
            const parent_count: usize = if (index + 1 < self.total)
                (if (self.merge_parents) 2 else 1)
            else
                0;
            const parent_ids = try allocator.alloc([]const u8, parent_count);
            if (parent_count > 0) {
                parent_ids[0] = try std.fmt.allocPrint(allocator, "commit-{d}", .{index + 1});
            }
            if (parent_count > 1) {
                parent_ids[1] = try std.fmt.allocPrint(allocator, "side-{d}", .{index});
            }
            item.* = .{
                .id = id,
                .parent_ids = parent_ids,
                .subject = subject,
                .message = try allocator.dupe(u8, subject),
                .author = "Test Author",
                .display_id = id,
                .references = &.{},
            };
        }
        return items;
    }
};

fn testRect() ui.Rect {
    return ui.Rect.fromFloats(0, 0, 40, 12);
}

fn createView(allocator: Allocator, host: *TestHost, provider: *TestHistoryProvider) !*scm_history.SCMHistoryViewPane {
    const view = try scm_history.SCMHistoryViewPane.init(allocator, .{
        .context = host,
        .editors = host.editors(),
        .focus_editor = TestHost.focusEditor,
    }, null);
    view.setConfig(.{ .page_size = 2, .page_on_scroll = false });
    view.setProvider(provider.interface());
    return view;
}

test "SCM history view pane: renamed files keep both URI labels and abbreviated parent" {
    var host = TestHost{};
    const item = history.ISCMHistoryItem{ .id = "abcdef", .display_id = "abcd", .subject = "", .message = "", .parent_ids = &.{"123456"} };
    try scm_history.openHistoryItemChange(testing.allocator, host.editors(), &item, &.{
        .path = "new.txt",
        .original_uri = "test:/old%20name.txt",
        .modified_uri = "test:/new.txt",
    });
    try testing.expectEqual(1, host.opened);
    try scm_history.openHistoryItemChange(testing.allocator, host.editors(), &item, &.{ .path = "absent.txt" });
    try testing.expectEqual(1, host.opened);
}

test "SCM history view pane: Open Changes resolves graph comparisons and synthetic parents" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const resolve = scm_history.ViewChanges.resolve;
    const local = history.ISCMHistoryItemRef{ .id = "refs/heads/main", .name = "main" };
    const remote = history.ISCMHistoryItemRef{ .id = "refs/remotes/origin/main", .name = "origin/main" };
    var item = history.ISCMHistoryItem{ .id = "commit", .display_id = "com", .subject = "Subject", .message = "", .parent_ids = &.{} };
    try testing.expect(try resolve(allocator, &item, local, remote, null) == null);
    item.parent_ids = &.{ "first", "second" };
    const normal = (try resolve(allocator, &item, local, null, null)).?;
    try testing.expectEqualStrings("first", normal.parent);
    try testing.expectEqualStrings("com - Subject", normal.title);
    item.parent_ids = &.{history.SCMIncomingHistoryItemId};
    const above = (try resolve(allocator, &item, local, remote, "base")).?;
    try testing.expectEqualStrings("base", above.parent);
    item.id = history.SCMIncomingHistoryItemId;
    try testing.expect(try resolve(allocator, &item, local, remote, null) == null);
    const incoming = (try resolve(allocator, &item, local, remote, "base")).?;
    try testing.expectEqualStrings(remote.id, incoming.id);
    try testing.expectEqualStrings("Subject - main ↔ origin/main", incoming.title);
    item.id = history.SCMOutgoingHistoryItemId;
    const outgoing = (try resolve(allocator, &item, local, remote, "base")).?;
    try testing.expectEqualStrings(local.id, outgoing.id);
    try testing.expectEqualStrings("Subject - origin/main ↔ main", outgoing.title);
}

test "SCM history view pane: hover exposes Open Changes without expanding the row" {
    var ui_window = try ui.Window.init(std.testing.allocator, .{ .cols = 120, .rows = 40 });
    defer ui_window.deinit();
    const parent = try ui_window.document().createElement(.div);
    ui_window.document().setRoot(parent);
    const allocator = testing.allocator;
    var host = TestHost{};
    var provider: TestHistoryProvider = undefined;
    try provider.init(allocator, 6);
    defer provider.deinit();
    const view = try createView(allocator, &host, &provider);
    defer {
        view.deinit();
        allocator.destroy(view);
    }
    var commands = command_api.CommandRegistry.init(allocator);
    defer commands.deinit();
    try commands.register(.{
        .id = scm_history.VIEW_CHANGES_ID,
        .context = &host,
        .run = struct {
            fn run(_: *anyopaque) !void {
                return error.ExpectedHistoryItem;
            }
        }.run,
        .run_with_argument = TestHost.openChanges,
    });
    view.commands = &commands;
    const rect = testRect();
    try view.body.mount(parent);
    try view.render(rect, false);
    try ui_window.paintFrame();
    try testing.expect(ui_window.grid().cluster[ui_window.grid().index(37, 0)] != scm_history.open_changes_glyph);
    _ = try view.handleMouse(&.{ .kind = .move, .x = 9, .y = 0 }, rect);
    try view.render(rect, false);
    try ui_window.paintFrame();
    try testing.expectEqual(@as(u32, scm_history.open_changes_glyph), ui_window.grid().cluster[ui_window.grid().index(37, 0)]);
    try view.renderHover(parent, ui.Rect.fromFloats(0, 0, 80, 20), .right);
    try ui_window.paintFrame();
    const hover = view.hover.element.?;
    const root = hover.firstChild().?;
    const text = root.firstChild().?;
    try testing.expectEqualStrings(view.hoverContent().?, text.textData());
    try testing.expectEqual(@as(u32, '╭'), ui_window.grid().cluster[ui_window.grid().index(20, 0)]);
    try view.renderHover(parent, ui.Rect.fromFloats(40, 0, 40, 20), .left);
    try ui_window.paintFrame();
    try testing.expectEqual(root, hover.firstChild().?);
    try testing.expectEqual(text, root.firstChild().?);
    try testing.expectEqual(@as(u32, '╭'), ui_window.grid().cluster[ui_window.grid().index(40, 0)]);
    const rows_before = view.rows.items.len;
    try testing.expect(try view.handleMouse(&.{ .kind = .down, .button = .left, .x = 37, .y = 0 }, rect));
    try testing.expectEqual(@as(usize, 1), host.opened_history);
    try testing.expectEqual(@as(usize, 0), view.changes.count());
    try testing.expectEqual(rows_before, view.rows.items.len);
    view.clearHover();
    try testing.expect(view.hover.element == null);

    // A narrow row keeps the subject/author inline line and clips it with the
    // shared text ellipsis.
    try view.render(ui.Rect.fromFloats(0, 0, 20, 12), false);
    try ui_window.paintFrame();
    const narrow_row = try ui_window.grid().rowText(allocator, 0);
    defer allocator.free(narrow_row);
    try testing.expect(std.mem.indexOf(u8, narrow_row, "\u{2026}") != null);
}

test "SCM history view pane: the scrollbar thumb follows wheel scrolling" {
    var ui_window = try ui.Window.init(std.testing.allocator, .{ .cols = 120, .rows = 40 });
    defer ui_window.deinit();
    const parent = try ui_window.document().createElement(.div);
    ui_window.document().setRoot(parent);
    const allocator = testing.allocator;
    var host = TestHost{};
    var provider: TestHistoryProvider = undefined;
    try provider.init(allocator, 6);
    defer provider.deinit();
    const view = try createView(allocator, &host, &provider);
    defer {
        view.deinit();
        allocator.destroy(view);
    }
    const rect = ui.Rect.fromFloats(0, 0, 40, 2);
    const track = ui.cell.packColor(.{ .r = 30, .g = 32, .b = 40 });
    const thumb = ui.cell.packColor(.{ .r = 105, .g = 108, .b = 122 });
    try view.body.mount(parent);
    try view.render(rect, false);
    try ui_window.paintFrame();
    try testing.expectEqual(thumb, ui_window.grid().bg[ui_window.grid().index(39, 0)]);
    try testing.expectEqual(track, ui_window.grid().bg[ui_window.grid().index(39, 1)]);
    try testing.expectEqual(@as(u32, ' '), ui_window.grid().cluster[ui_window.grid().index(39, 1)]);
    try testing.expectEqual(@as(usize, 2), view.row_host.?.rowCount());
    var row_one_node: ?*ui.Node = null;
    var row_one_template: ?*anyopaque = null;
    for (view.row_host.?.rows.items) |row| {
        if (row.index == 1) {
            row_one_node = row.node;
            row_one_template = row.template;
        }
    }
    try testing.expect(row_one_node != null);

    try testing.expect(try view.handleMouse(&.{ .kind = .wheel, .x = 39, .y = 0, .delta_y = 1 }, rect));
    try view.render(rect, false);
    try ui_window.paintFrame();
    try testing.expectEqual(track, ui_window.grid().bg[ui_window.grid().index(39, 0)]);
    try testing.expectEqual(thumb, ui_window.grid().bg[ui_window.grid().index(39, 1)]);
    try testing.expectEqual(@as(u32, ' '), ui_window.grid().cluster[ui_window.grid().index(39, 0)]);
    try testing.expectEqual(@as(usize, 2), view.row_host.?.rowCount());
    var reused = false;
    for (view.row_host.?.rows.items) |row| {
        if (row.index == 1) {
            try testing.expect(row_one_node.? == row.node);
            try testing.expect(row_one_template.? == row.template);
            reused = true;
        }
    }
    try testing.expect(reused);
}

test "SCM history view pane: load more appends the next page" {
    const allocator = testing.allocator;
    var host = TestHost{};
    var provider: TestHistoryProvider = undefined;
    try provider.init(allocator, 6);
    defer provider.deinit();

    const view = try createView(allocator, &host, &provider);
    defer {
        view.deinit();
        allocator.destroy(view);
    }

    // One page of two commits plus the Load More row.
    try testing.expectEqual(@as(usize, 3), view.rows.items.len);
    try testing.expectEqual(@as(usize, 1), provider.fetch_count);
    try testing.expectEqual(@as(usize, 2), provider.last_limit);
    try view.loadMore();
    try testing.expectEqual(@as(usize, 5), view.rows.items.len);
    try testing.expectEqual(@as(usize, 2), provider.last_limit);
    try testing.expectEqual(@as(?usize, 2), provider.last_skip);
    try testing.expectEqual(@as(usize, 4), view.rows.items.len - 1);

    // The third page consumes the rest of the history.
    try view.loadMore();
    try testing.expectEqual(@as(usize, 6), view.rows.items.len);
    try testing.expectEqual(@as(usize, 2), provider.last_limit);
    try testing.expectEqual(@as(?usize, 4), provider.last_skip);
}

test "SCM history view pane: pagination keeps the scrolled viewport independent of selection" {
    var ui_window = try ui.Window.init(std.testing.allocator, .{ .cols = 120, .rows = 40 });
    defer ui_window.deinit();
    const parent = try ui_window.document().createElement(.div);
    ui_window.document().setRoot(parent);
    const allocator = testing.allocator;
    var host = TestHost{};
    var provider: TestHistoryProvider = undefined;
    try provider.init(allocator, 6);
    defer provider.deinit();
    const view = try createView(allocator, &host, &provider);
    defer {
        view.deinit();
        allocator.destroy(view);
    }
    try view.loadMore();
    view.setConfig(.{ .page_size = 2, .page_on_scroll = true });
    const rect = ui.Rect.fromFloats(0, 0, 40, 2);
    try view.body.mount(parent);
    try view.render(rect, false);
    try ui_window.paintFrame();

    // Wheel scrolling leaves the selection at the first commit. Reaching the
    // end appends a page without revealing that offscreen selection.
    try testing.expect(try view.handleMouse(&.{ .kind = .wheel, .x = 5, .y = 0, .delta_y = 3 }, rect));
    try testing.expectEqual(@as(usize, 6), view.rows.items.len);
    try testing.expectEqual(@as(usize, 0), view.selection);
    try testing.expectEqual(@as(usize, 3), view.scroll);
    try view.render(rect, false);
    try ui_window.paintFrame();
    const top_row = try ui_window.grid().rowText(allocator, 0);
    defer allocator.free(top_row);
    try testing.expect(std.mem.indexOf(u8, top_row, "subject 3") != null);
    try testing.expectEqual(ui.cell.packColor(.{ .r = 105, .g = 108, .b = 122 }), ui_window.grid().bg[ui_window.grid().index(39, 1)]);

    // An explicit refresh still starts at the top, as upstream does.
    try view.refreshAction();
    try testing.expectEqual(@as(usize, 0), view.scroll);
}

test "SCM history view pane: WorkerIo pagination publishes on completion and cancels on reload" {
    var ui_window = try ui.Window.init(std.testing.allocator, .{ .cols = 120, .rows = 40 });
    defer ui_window.deinit();
    const parent = try ui_window.document().createElement(.div);
    ui_window.document().setRoot(parent);
    const allocator = testing.allocator;
    const io = testing.io;
    const dispatch = @import("../../../../../base/common/windowDispatch.zig");
    const time = @import("../../../../../base/common/timeCompat.zig");
    var scheduler = try ui.WorkerIo.init(allocator, io, .{});
    defer scheduler.deinit();
    var window = dispatch.Queue.initWithWorkerIo(&scheduler);
    var host = TestHost{};
    var provider: TestHistoryProvider = undefined;
    try provider.init(allocator, 6);
    defer provider.deinit();
    provider.base.capture_history_items_fn = TestHistoryProvider.capturePage;
    const view = try createView(allocator, &host, &provider);
    defer {
        view.deinit();
        allocator.destroy(view);
    }
    view.host.window = &window;
    view.setConfig(.{ .page_size = 2, .page_on_scroll = true });
    const rect = ui.Rect.fromFloats(0, 0, 40, 2);
    try view.body.mount(parent);
    try view.render(rect, false);
    try ui_window.paintFrame();
    try testing.expect(try view.handleMouse(&.{ .kind = .wheel, .x = 5, .y = 0, .delta_y = 1 }, rect));
    try testing.expectEqual(@as(usize, 1), view.scroll);
    try view.loadMore(); // a second scroll must not start another request
    try testing.expectEqual(@as(usize, 2), provider.fetch_count);
    try testing.expectEqual(@as(usize, 3), view.rows.items.len);
    const deadline = time.milliTimestamp(std.testing.io) + 5000;
    while (view.rows.items.len == 3 and time.milliTimestamp(std.testing.io) < deadline) {
        _ = window.dispatch(time.milliTimestamp(std.testing.io));
        if (view.rows.items.len == 3) try io.sleep(.fromMilliseconds(1), .awake);
    }
    try testing.expectEqual(@as(usize, 5), view.rows.items.len);
    try testing.expectEqual(@as(usize, 1), view.scroll);
    try testing.expectEqual(@as(usize, 0), view.selection);
    try view.loadMore();
    view.setProvider(null);
    _ = window.dispatch(time.milliTimestamp(std.testing.io));
    try testing.expectEqual(@as(usize, 1), view.rows.items.len);

    // Mounting a live provider is also asynchronous. It must not run the
    // standalone provider API or block the window while displaying the first page.
    const before = provider.fetch_count;
    view.setProvider(provider.interface());
    try testing.expectEqual(before + 1, provider.fetch_count);
    try testing.expectEqual(@as(?usize, 0), provider.last_skip);
    try testing.expectEqual(@as(usize, 1), view.rows.items.len);
    const initial_deadline = time.milliTimestamp(std.testing.io) + 5000;
    while (view.rows.items.len == 1 and time.milliTimestamp(std.testing.io) < initial_deadline) {
        _ = window.dispatch(time.milliTimestamp(std.testing.io));
        if (view.rows.items.len == 1) try io.sleep(.fromMilliseconds(1), .awake);
    }
    try testing.expectEqual(@as(usize, 3), view.rows.items.len);
}

test "SCM history view pane: expanded changes remain clickable during a history refresh" {
    const dispatch = @import("../../../../../base/common/windowDispatch.zig");
    const time = @import("../../../../../base/common/timeCompat.zig");
    const allocator = testing.allocator;
    var scheduler = try ui.WorkerIo.init(allocator, testing.io, .{});
    defer scheduler.deinit();
    var window = dispatch.Queue.initWithWorkerIo(&scheduler);
    var host = TestHost{};
    var provider: TestHistoryProvider = undefined;
    try provider.init(allocator, 6);
    defer provider.deinit();
    provider.base.provide_history_item_changes_fn = struct {
        fn changes(_: *anyopaque, arena: Allocator, _: []const u8, _: ?[]const u8) ![]history.ISCMHistoryItemChange {
            return arena.dupe(history.ISCMHistoryItemChange, &.{ .{ .path = "hunks.txt", .modified_uri = "test:/hunks.txt" }, .{ .path = "whole.txt", .original_uri = "test:/whole.txt" } });
        }
    }.changes;
    const view = try createView(allocator, &host, &provider);
    defer {
        view.deinit();
        allocator.destroy(view);
    }
    try testing.expect(try view.handleKey(&.{ .key = .right }));
    try testing.expect(try view.handleMouse(&.{ .kind = .click, .button = .left, .x = 8, .y = 2 }, testRect()));
    try testing.expectEqual(1, host.opened);

    // A ref event arrives between the two file clicks. Hold the completion
    // in the window queue until the second click has been handled.
    provider.base.capture_history_items_fn = TestHistoryProvider.capturePage;
    view.host.window = &window;
    provider.total = 1;
    view.onHistoryItemRefsChanged(false);
    try testing.expect(view.page_job != null);
    try testing.expect(try view.handleMouse(&.{ .kind = .click, .button = .left, .x = 8, .y = 1 }, testRect()));
    try testing.expectEqual(2, host.opened);
    try testing.expectEqualStrings("hunks.txt", view.rows.items[view.selection].change.change.path);

    const deadline = time.milliTimestamp(testing.io) + 5000;
    while (view.page_job != null and time.milliTimestamp(testing.io) < deadline) {
        _ = window.dispatch(time.milliTimestamp(testing.io));
        if (view.page_job != null) try testing.io.sleep(.fromMilliseconds(1), .awake);
    }
    try testing.expect(view.page_job == null);
    try testing.expectEqual(1, view.view_models.len);
    try testing.expectEqual(3, view.rows.items.len);
    try testing.expectEqualStrings("hunks.txt", view.rows.items[view.selection].change.change.path);
}

test "SCM history view pane: one click on Load More loads the next page" {
    var ui_window = try ui.Window.init(std.testing.allocator, .{ .cols = 120, .rows = 40 });
    defer ui_window.deinit();
    const parent = try ui_window.document().createElement(.div);
    ui_window.document().setRoot(parent);
    const allocator = testing.allocator;
    var host = TestHost{};
    var provider: TestHistoryProvider = undefined;
    try provider.init(allocator, 6);
    defer provider.deinit();

    const view = try createView(allocator, &host, &provider);
    defer {
        view.deinit();
        allocator.destroy(view);
    }

    const rect = testRect();
    try view.body.mount(parent);
    try view.render(rect, true);
    try ui_window.paintFrame();

    // The graph cell and the subject are separated by one space, matching the
    // gap upstream's IconLabel places after the leading icon.
    const first_row = try ui_window.grid().rowText(allocator, 0);
    defer allocator.free(first_row);
    const subject_at = std.mem.indexOf(u8, first_row, "subject 0") orelse return error.TestUnexpectedResult;
    try testing.expect(subject_at > 0);
    try testing.expectEqual(@as(u8, ' '), first_row[subject_at - 1]);

    // Shrink the viewport, then scroll past the selection to Load More.
    const small_rect = ui.Rect.fromFloats(0, 0, 40, 2);
    try view.render(small_rect, true);
    try ui_window.paintFrame();
    try testing.expect(try view.handleMouse(&.{ .kind = .wheel, .x = 2, .y = 0, .delta_y = 1 }, small_rect));
    try testing.expectEqual(@as(usize, 1), view.scroll);
    // A single click activates Load More without revealing the selection.
    var click = ui.MouseEvent{ .kind = .down, .x = 2, .y = 1, .button = .left };
    try testing.expect(try view.handleMouse(&click, small_rect));
    try testing.expectEqual(@as(usize, 5), view.rows.items.len);
    try testing.expectEqual(@as(usize, 1), view.scroll);
    try testing.expectEqual(@as(usize, 2), provider.last_limit);
    try testing.expectEqual(@as(?usize, 2), provider.last_skip);
}

test "SCM history view pane: merge graph uses orthogonal connectors" {
    var ui_window = try ui.Window.init(std.testing.allocator, .{ .cols = 120, .rows = 40 });
    defer ui_window.deinit();
    const parent = try ui_window.document().createElement(.div);
    ui_window.document().setRoot(parent);
    const allocator = testing.allocator;
    var host = TestHost{};
    var provider: TestHistoryProvider = undefined;
    try provider.init(allocator, 6);
    defer provider.deinit();
    // Every commit merges a side branch that is not in the loaded page, so the
    // graph opens one lane per row. Before the cell-connection rewrite these
    // rows were `╲` diagonals that read as a single slope.
    provider.merge_parents = true;

    const view = try createView(allocator, &host, &provider);
    defer {
        view.deinit();
        allocator.destroy(view);
    }

    try view.body.mount(parent);
    try view.render(ui.Rect.fromFloats(0, 0, 80, 12), true);
    try ui_window.paintFrame();

    const first_row = try ui_window.grid().rowText(allocator, 0);
    defer allocator.free(first_row);
    const second_row = try ui_window.grid().rowText(allocator, 1);
    defer allocator.free(second_row);

    for ([_][]const u8{ first_row, second_row }) |row| {
        try testing.expect(std.mem.indexOf(u8, row, "\u{2571}") == null); // ╱
        try testing.expect(std.mem.indexOf(u8, row, "\u{2572}") == null); // ╲
        try testing.expect(std.mem.indexOf(u8, row, "subject") != null);
    }
    // Row 0 opens the first side lane with a corner; row 1 crosses that lane
    // and opens the next one.
    try testing.expect(std.mem.indexOf(u8, first_row, "\u{256E}") != null); // ╮
    try testing.expect(std.mem.indexOf(u8, second_row, "\u{253C}") != null); // ┼
}

test "SCM history view pane: mounted nonzero-origin rows resolve hover and click targets" {
    var ui_window = try ui.Window.init(std.testing.allocator, .{ .cols = 120, .rows = 40 });
    defer ui_window.deinit();
    const parent = try ui_window.document().createElement(.div);
    ui_window.document().setRoot(parent);
    const allocator = testing.allocator;
    var host = TestHost{};
    var provider: TestHistoryProvider = undefined;
    try provider.init(allocator, 6);
    defer provider.deinit();
    const view = try createView(allocator, &host, &provider);
    defer {
        view.deinit();
        allocator.destroy(view);
    }

    const rect = ui.Rect.fromFloats(3, 2, 70, 4);
    try view.body.mount(parent);
    try view.render(rect, true);
    try ui_window.paintFrame();
    try std.testing.expect(view.rows.items.len > 1);

    var hover = ui.MouseEvent{ .kind = .move, .x = rect.x.snap() + 8, .y = rect.y.snap() + 1, .button = .none };
    _ = try ui_window.dispatchMouseAt(&hover);
    try std.testing.expect(hover.target != null);
    _ = try view.handleMouse(&hover, rect);
    try std.testing.expectEqual(@as(?usize, 1), view.hoveredRow());

    var press = ui.MouseEvent{ .kind = .down, .x = hover.x, .y = hover.y, .button = .left };
    _ = try ui_window.dispatchMouseAt(&press);
    try std.testing.expect(press.target != null);
    try std.testing.expect(try view.handleMouse(&press, rect));
    try std.testing.expect(view.selection_active);
    try std.testing.expectEqual(@as(usize, 1), view.selection);
}

test "SCM history view pane: native centerline connectors share the commit cell columns" {
    var ui_window = try ui.Window.init(std.testing.allocator, .{ .cols = 120, .rows = 40 });
    defer ui_window.deinit();
    const parent = try ui_window.document().createElement(.div);
    ui_window.document().setRoot(parent);
    const allocator = testing.allocator;
    var host = TestHost{};
    var provider: TestHistoryProvider = undefined;
    try provider.init(allocator, 6);
    defer provider.deinit();
    provider.merge_parents = true;

    const view = try createView(allocator, &host, &provider);
    defer {
        view.deinit();
        allocator.destroy(view);
    }

    const rect = ui.Rect.fromFloats(3, 2, 70, 3);
    const lane0 = 5;
    const lane1 = 6;
    const Segment = ui.cell_border.Segment;

    try view.body.mount(parent);
    try view.render(rect, true);
    try ui_window.paintFrame();
    const dot = ui_window.grid().cluster[ui_window.grid().index(lane0, 2)];
    try testing.expectEqual(@as(u32, '\u{25C9}'), dot); // ◉
    try testing.expectEqual(@as(u32, '\u{256E}'), ui_window.grid().cluster[ui_window.grid().index(lane1, 2)]); // ╮
    try testing.expectEqual(@as(u32, '\u{253C}'), ui_window.grid().cluster[ui_window.grid().index(lane1, 3)]); // ┼
    try testing.expectEqual(@as(u32, '\u{2502}'), ui_window.grid().cluster[ui_window.grid().index(lane0, 4)]); // │
    const lane_color = ui.cell.unpackColor(ui_window.grid().fg[ui_window.grid().index(lane0, 4)]);

    const caps = ui.cell_border.parseReply("\x1bP1+bcell-border;ok;1;pen,rect,half,center\x1b\\").?;
    ui_window.border_capabilities = caps;
    ui_window.setCellBorders(true);
    try view.render(rect, true);
    try ui_window.paintFrame();
    // The node stays at the same column as the native vertical stroke; a
    // box-drawing glyph is no longer sent for any of the connector cells.
    try testing.expectEqual(dot, ui_window.grid().cluster[ui_window.grid().index(lane0, 2)]);
    try testing.expect(ui_window.grid().borderSetAt(lane0, 2).isEmpty());
    try testing.expectEqual(@as(u32, ' '), ui_window.grid().cluster[ui_window.grid().index(lane0, 4)]);
    const line = ui_window.grid().borderSetAt(lane0, 4).*;
    try testing.expect(line.strokeAt(Segment.v_top) != null);
    try testing.expect(line.strokeAt(Segment.v_bottom) != null);
    try testing.expect(line.strokeAt(Segment.left) == null);
    try testing.expect(line.strokeAt(Segment.right) == null);
    try testing.expect(line.strokeAt(Segment.v_top).?.color.eql(.{ .rgb = lane_color }));

    const corner = ui_window.grid().borderSetAt(lane1, 2).*;
    try testing.expect(corner.strokeAt(Segment.h_left) != null);
    try testing.expect(corner.strokeAt(Segment.v_bottom) != null);
    try testing.expect(corner.strokeAt(Segment.v_top) == null);
    const junction = ui_window.grid().borderSetAt(lane1, 3).*;
    try testing.expect(junction.strokeAt(Segment.v_top) != null);
    try testing.expect(junction.strokeAt(Segment.v_bottom) != null);
    try testing.expect(junction.strokeAt(Segment.h_left) != null);
    try testing.expect(junction.strokeAt(Segment.h_right) != null);
    const first_row = try ui_window.grid().rowText(allocator, 2);
    defer allocator.free(first_row);
    try testing.expect(std.mem.indexOf(u8, first_row, "subject 0") != null);

    // Capability negotiation is independent of the retained DOM cache.
    const edge_only = ui.cell_border.parseReply("\x1bP1+bcell-border;ok;1;pen,rect\x1b\\").?;
    ui_window.border_capabilities = edge_only;
    ui_window.setCellBorders(true);
    try view.render(rect, true);
    try ui_window.paintFrame();
    try testing.expectEqual(@as(u32, '\u{2502}'), ui_window.grid().cluster[ui_window.grid().index(lane0, 4)]);
    try testing.expect(ui_window.grid().borderSetAt(lane0, 4).isEmpty());
}

test "SCM history reference picker owns provider values through acceptance and disposal" {
    const allocator = testing.allocator;
    var host = TestHost{};
    var provider: TestHistoryProvider = undefined;
    try provider.init(allocator, 2);
    defer provider.deinit();
    provider.base.provide_history_item_refs_fn = RefPickerFixture.refs;

    const input = try RefPickerFixture.QuickInputService.init(allocator, std.testing.io, .{ .context = &host, .show = RefPickerFixture.show, .hide = RefPickerFixture.hide });
    defer input.deinit();
    {
        const view = try createView(allocator, &host, &provider);
        defer {
            view.deinit();
            allocator.destroy(view);
        }
        view.quick_input = input;
        try view.pickHistoryItemRef();
        try testing.expect(input.isVisible());
        const picker = input.pickerRef();
        try testing.expect(picker.can_select_many);
        try testing.expect(picker.isChecked("auto"));
        try testing.expect(picker.activeItem() == null);
        try RefPickerFixture.toggle(picker, "main");
        try testing.expect(!picker.isChecked("auto"));
        picker.accept();
        try testing.expect(!input.isVisible());
        try testing.expect(view.filterKind() == .selected);
        try testing.expectEqualStrings("main", view.filter_ids.items[0]);

        // Disposing the view while its second picker is still visible cancels
        // the outstanding request before the view and provider go away.
        try view.pickHistoryItemRef();
        try testing.expect(input.isVisible());
    }
    try testing.expect(!input.isVisible());
}

const RefPickerFixture = struct {
    const QuickPick = @import("../../../../../platform/quickinput/browser/quickInput.zig").QuickPick;
    const QuickInputService = @import("../../../../../platform/quickinput/browser/quickInputService.zig").QuickInputService;

    fn show(_: *anyopaque, _: *QuickPick) !void {}
    fn hide(_: *anyopaque) void {}

    fn refs(_: *anyopaque, allocator: Allocator, ids: ?[]const []const u8) ![]history.ISCMHistoryItemRef {
        const available = [_]history.ISCMHistoryItemRef{
            .{ .id = "tag", .name = "v1", .category = "tags", .icon = .tag },
            .{ .id = "remote", .name = "origin/main", .category = "remote branches", .icon = .remote, .description = "Remote branch at 0123456" },
            .{ .id = "topic", .name = "topic", .category = "branches", .icon = .branch },
            .{ .id = "main", .name = "main", .category = "branches", .icon = .branch },
        };
        var result: std.ArrayList(history.ISCMHistoryItemRef) = .empty;
        try result.ensureTotalCapacity(allocator, available.len);
        for (available) |ref| {
            if (ids) |filter| {
                for (filter) |id| {
                    if (std.mem.eql(u8, ref.id, id)) break;
                } else continue;
            }
            result.appendAssumeCapacity(try ref.clone(allocator));
        }
        return result.toOwnedSlice(allocator);
    }

    fn capture(_: *anyopaque, allocator: Allocator) !history.HistoryItemRefsRequest {
        const owner = try allocator.create(std.Thread.Id);
        owner.* = std.Thread.getCurrentId();
        return .{ .context = owner, .read = read };
    }

    fn read(context: *anyopaque, allocator: Allocator, _: std.Io) ![]history.ISCMHistoryItemRef {
        const owner: *std.Thread.Id = @ptrCast(@alignCast(context));
        try testing.expect(owner.* != std.Thread.getCurrentId());
        return refs(context, allocator, null);
    }

    fn toggle(picker: *QuickPick, id: []const u8) !void {
        for (picker.items.items, 0..) |entry, index| {
            if (entry == .item and std.mem.eql(u8, entry.item.id, id)) {
                picker.setActiveIndex(index);
                return picker.toggleActiveChecked();
            }
        }
        return error.TestExpectedReference;
    }
};

test "SCM history reference picker groups and pins checks, with exclusive modes and empty acceptance" {
    const a = testing.allocator;
    var host = TestHost{};
    var provider: TestHistoryProvider = undefined;
    try provider.init(a, 2);
    defer provider.deinit();
    provider.base.provide_history_item_refs_fn = RefPickerFixture.refs;
    const input = try RefPickerFixture.QuickInputService.init(a, testing.io, .{
        .context = &host,
        .show = RefPickerFixture.show,
        .hide = RefPickerFixture.hide,
    });
    defer input.deinit();
    const view = try createView(a, &host, &provider);
    defer {
        view.deinit();
        a.destroy(view);
    }
    view.quick_input = input;
    try view.pickHistoryItemRef();
    const picker = input.pickerRef();
    const items = picker.items.items;
    try testing.expectEqualStrings("branches", items[2].separator.label);
    try testing.expectEqualStrings("topic", items[3].item.id);
    try testing.expectEqualStrings("git-branch", items[3].item.icon.?.theme_icon.id);
    try testing.expectEqualStrings("remote branches", items[5].separator.label);
    try testing.expectEqualStrings("cloud", items[6].item.icon.?.theme_icon.id);
    try testing.expectEqualStrings("Remote branch at 0123456", items[6].item.description);
    try testing.expectEqualStrings("tags", items[7].separator.label);
    try testing.expectEqualStrings("tag", items[8].item.icon.?.theme_icon.id);

    try RefPickerFixture.toggle(picker, "all");
    try testing.expect(picker.isChecked("all") and !picker.isChecked("auto"));
    try RefPickerFixture.toggle(picker, "remote");
    try testing.expect(!picker.isChecked("all"));
    try picker.setValue("MA*N");
    try testing.expectEqual(2, picker.rows.items.len);
    try testing.expectEqualStrings("main", picker.items.items[0].item.id);
    try testing.expectEqual(4, picker.items.items[0].item.highlights.label[0].end);
    try RefPickerFixture.toggle(picker, "main");
    try picker.setValue("no match");
    try testing.expectEqual(0, picker.rows.items.len);
    try testing.expectEqual(2, picker.checked_ids.items.len);
    picker.accept();
    try testing.expectEqualStrings("2 Items", view.filterLabel());
    try testing.expectEqual(2, view.filterRefs().len);

    try view.pickHistoryItemRef();
    try testing.expectEqualStrings("", picker.items.items[2].separator.label);
    try testing.expectEqualStrings("main", picker.items.items[3].item.id);
    try testing.expectEqualStrings("remote", picker.items.items[4].item.id);
    try testing.expectEqualStrings("branches", picker.items.items[5].separator.label);
    try testing.expect(picker.isChecked("main") and picker.isChecked("remote"));
    try RefPickerFixture.toggle(picker, "auto");
    try testing.expectEqual(1, picker.checked_ids.items.len);
    try RefPickerFixture.toggle(picker, "auto");
    try testing.expectEqual(0, picker.checked_ids.items.len);
    picker.accept();
    try testing.expect(!input.isVisible());
    try testing.expectEqualStrings("2 Items", view.filterLabel());

    try view.pickHistoryItemRef();
    try RefPickerFixture.toggle(picker, "all");
    picker.accept();
    try testing.expect(view.filterKind() == .all);
    try view.pickHistoryItemRef();
    try testing.expect(picker.isChecked("all"));
    try RefPickerFixture.toggle(picker, "tag");
    picker.hide();
    try testing.expect(view.filterKind() == .all);

    // A provider may return prefix matches for a deleted branch. Only
    // references with the original IDs may be part of the next query.
    provider.base.provide_history_item_refs_fn = struct {
        fn provide(context: *anyopaque, allocator: Allocator, _: ?[]const []const u8) ![]history.ISCMHistoryItemRef {
            return RefPickerFixture.refs(context, allocator, null);
        }
    }.provide;
    try view.setFilterRefs(&.{ "removed", "main", "tag" });
    try testing.expectEqual(2, view.filterRefs().len);
    try testing.expectEqualStrings("2 Items", view.filterLabel());
    try view.setFilterRefs(&.{"removed"});
    try testing.expect(view.filterKind() == .auto);
}

test "SCM history reference picker keeps typed input while loading and detaches pending reads" {
    const dispatch = @import("../../../../../base/common/windowDispatch.zig");
    const time = @import("../../../../../base/common/timeCompat.zig");
    const a = testing.allocator;
    var scheduler = try ui.WorkerIo.init(a, testing.io, .{});
    defer scheduler.deinit();
    var window = dispatch.Queue.initWithWorkerIo(&scheduler);
    var host = TestHost{};
    var provider: TestHistoryProvider = undefined;
    try provider.init(a, 1);
    defer provider.deinit();
    provider.base.capture_history_item_refs_fn = RefPickerFixture.capture;
    const input = try RefPickerFixture.QuickInputService.init(a, testing.io, .{
        .context = &host,
        .show = RefPickerFixture.show,
        .hide = RefPickerFixture.hide,
    });
    defer input.deinit();
    const view = try createView(a, &host, &provider);
    defer {
        view.deinit();
        a.destroy(view);
    }
    view.host.window = &window;
    view.quick_input = input;
    try view.pickHistoryItemRef();
    const picker = input.pickerRef();
    try testing.expect(picker.busy and picker.isVisible());
    try picker.setValue("origin/");
    const deadline = time.milliTimestamp(testing.io) + 5000;
    while (picker.busy and time.milliTimestamp(testing.io) < deadline) {
        _ = window.dispatch(time.milliTimestamp(testing.io));
        if (picker.busy) try testing.io.sleep(.fromMilliseconds(1), .awake);
    }
    try testing.expect(!picker.busy and picker.isChecked("auto"));
    try testing.expectEqual(1, picker.rows.items.len);
    try testing.expectEqualStrings("origin/main", picker.items.items[0].item.label);
    try view.pickHistoryItemRef();
    try testing.expect(picker.busy);
    picker.hide();
    _ = window.dispatch(time.milliTimestamp(testing.io));
    try testing.expect(!picker.isVisible() and view.ref_picker == null);
    try view.pickHistoryItemRef();
    view.setProvider(null);
    _ = window.dispatch(time.milliTimestamp(testing.io));
    try testing.expect(!picker.isVisible() and view.ref_picker == null);
}

test "SCM history view pane: list.showHover opens the focused row hover" {
    var ui_window = try ui.Window.init(std.testing.allocator, .{ .cols = 120, .rows = 40 });
    defer ui_window.deinit();
    const parent = try ui_window.document().createElement(.div);
    ui_window.document().setRoot(parent);
    const allocator = testing.allocator;
    var host = TestHost{};
    var provider: TestHistoryProvider = undefined;
    try provider.init(allocator, 4);
    defer provider.deinit();
    const view = try createView(allocator, &host, &provider);
    defer {
        view.deinit();
        allocator.destroy(view);
    }
    try view.body.mount(parent);
    try view.render(testRect(), true);
    try ui_window.paintFrame();
    try testing.expect(view.rows.items.len > 0);

    var lists = list_service.ListService.init(allocator);
    defer lists.deinit();
    try view.registerList(&lists);
    view.setPaneFocused(true);
    view.focus_index = 0;
    const widget = lists.lastFocusedList().?;
    try testing.expect(widget.show_hover != null);
    widget.show_hover.?(widget.context);
    try testing.expectEqual(@as(?usize, 0), view.hoveredRow());
    try testing.expect(view.hoverContent() != null);
}
