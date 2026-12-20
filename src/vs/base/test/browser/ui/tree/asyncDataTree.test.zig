// Port of the portable cases from
// `src/vs/base/test/browser/ui/tree/asyncDataTree.test.ts`, adapted to the
// DOM list renderer, a test-owned `ui.Window`, and the poll-based async
// contract.
// Twistie `collapsible`/`collapsed` class assertions map to the tree's
// `isCollapsible`/`isCollapsed` state; the terminal row has no twistie class.

const std = @import("std");
const testing = std.testing;
const ui = @import("ui");
const list = @import("../../../../browser/ui/list/list.zig");
const async_tree = @import("../../../../browser/ui/tree/asyncDataTree.zig");

const Element = struct {
    id: []const u8,
    suffix: []const u8 = "",
    children: []const *const Element = &.{},
};

const ElementData = async_tree.DataElement(*const Element, *const Element);
const ElementChildren = async_tree.Children(*const Element);

fn find(element: *const Element, id: []const u8) ?*const Element {
    if (std.mem.eql(u8, element.id, id)) return element;
    for (element.children) |child| {
        if (find(child, id)) |result| return result;
    }
    return null;
}

const Ctx = struct {
    calls: usize = 0,
    log: [32][]const u8 = undefined,
    log_len: usize = 0,

    fn record(self: *Ctx, element: *const Element) void {
        self.calls += 1;
        if (self.log_len < self.log.len) {
            self.log[self.log_len] = element.id;
            self.log_len += 1;
        }
    }

    fn expectLog(self: *const Ctx, expected: []const []const u8) !void {
        try testing.expectEqual(expected.len, self.log_len);
        for (expected, 0..) |wanted, index| {
            try testing.expectEqualStrings(wanted, self.log[index]);
        }
    }
};

fn getChildren(context: *anyopaque, element: ElementData) ElementChildren {
    const ctx: *Ctx = @ptrCast(@alignCast(context));
    switch (element) {
        .input => |root| {
            ctx.record(root);
            return .{ .items = root.children };
        },
        .item => |item| {
            ctx.record(item);
            return .{ .items = item.children };
        },
    }
}

fn hasChildren(_: *anyopaque, element: *const Element) bool {
    return element.children.len > 0;
}

const Job = struct {
    done: bool = false,
    failed: bool = false,
    items: []const *const Element = &.{},
    cancelled: bool = false,

    fn poll(context: *anyopaque) ?async_tree.Result(*const Element) {
        const job: *Job = @ptrCast(@alignCast(context));
        if (!job.done) return null;
        if (job.failed) return .{ .err = error.LoadFailed };
        return .{ .items = job.items };
    }

    fn cancel(context: *anyopaque) void {
        const job: *Job = @ptrCast(@alignCast(context));
        job.cancelled = true;
    }

    fn pending(self: *Job) ElementChildren {
        return .{ .pending = .{
            .context = self,
            .poll = poll,
            .cancel = cancel,
        } };
    }
};

const AsyncCtx = struct {
    root_job: *Job,
    a_job: *Job,
    outstanding: usize = 0,
    total_calls: usize = 0,
};

fn getChildrenAsync(context: *anyopaque, element: ElementData) ElementChildren {
    const ctx: *AsyncCtx = @ptrCast(@alignCast(context));
    ctx.outstanding += 1;
    ctx.total_calls += 1;
    switch (element) {
        .input => return ctx.root_job.pending(),
        .item => return ctx.a_job.pending(),
    }
}

var renderer_context: u8 = 0;

fn domTemplate(_: *anyopaque, container: *ui.Node) anyerror!*anyopaque {
    return @ptrCast(try container.appendChild(try container.ownerDocument().createText("")));
}

fn domElement(
    _: *anyopaque,
    element: list.Element,
    _: usize,
    template: *anyopaque,
    _: list.DomRowDetails,
) anyerror!void {
    const model_node: *const async_tree.AsyncDataTree(*const Element, *const Element).Tree.Node = @ptrCast(@alignCast(element));
    const async_node = model_node.element orelse return;
    const value = async_node.element orelse return;

    var buffer: [128]u8 = undefined;
    if (value.id.len + value.suffix.len > buffer.len) return error.LabelTooLong;
    @memcpy(buffer[0..value.id.len], value.id);
    @memcpy(buffer[value.id.len .. value.id.len + value.suffix.len], value.suffix);

    const text: *ui.Node = @ptrCast(@alignCast(template));
    try text.setTextContent(buffer[0 .. value.id.len + value.suffix.len]);
}

fn compressedDomElement(
    _: *anyopaque,
    element: list.Element,
    _: usize,
    template: *anyopaque,
    _: list.DomRowDetails,
) anyerror!void {
    const AsyncNodeType = async_tree.CompressibleAsyncDataTree(*const Element, *const Element).Node;
    const model_node: *const async_tree.CompressibleAsyncDataTree(*const Element, *const Element).Tree.Node = @ptrCast(@alignCast(element));
    const compressed = model_node.element orelse return;
    if (compressed.elements.len == 0) return;

    var buffer: [128]u8 = undefined;
    var len: usize = 0;
    for (compressed.elements, 0..) |stored, index| {
        if (index > 0) {
            if (len == buffer.len) return error.LabelTooLong;
            buffer[len] = '/';
            len += 1;
        }
        const async_node: *const AsyncNodeType = stored;
        const value = async_node.element orelse continue;
        if (len + value.id.len + value.suffix.len > buffer.len) return error.LabelTooLong;
        @memcpy(buffer[len .. len + value.id.len], value.id);
        len += value.id.len;
        @memcpy(buffer[len .. len + value.suffix.len], value.suffix);
        len += value.suffix.len;
    }

    const text: *ui.Node = @ptrCast(@alignCast(template));
    try text.setTextContent(buffer[0..len]);
}

fn domRenderer(comptime compressible: bool) list.DomRenderer {
    return .{
        .context = @ptrCast(&renderer_context),
        .template_id = 1,
        .render_template = domTemplate,
        .render_element = if (compressible) compressedDomElement else domElement,
    };
}

const WindowFixture = struct {
    window: ui.Window,
    root: *ui.Node,

    fn init(self: *WindowFixture, allocator: std.mem.Allocator, cols: usize, rows: usize) !void {
        self.window = try ui.Window.init(allocator, .{ .cols = cols, .rows = rows });
        errdefer self.window.deinit();
        const doc = self.window.document();
        self.root = try doc.createElement(.div);
        try self.root.setStyle(.{
            .position = .absolute,
            .left = .{ .cells = 0 },
            .top = .{ .cells = 0 },
            .width = .{ .cells = @floatFromInt(cols) },
            .height = .{ .cells = @floatFromInt(rows) },
        });
        doc.setRoot(self.root);
    }

    fn deinit(self: *WindowFixture) void {
        self.window.deinit();
    }
};

fn paintTree(tree: anytype, fixture: *WindowFixture, cols: usize, rows: usize) !void {
    tree.setDomRenderer(domRenderer(@TypeOf(tree.*).is_compressible));
    try tree.renderDom(
        fixture.window.document(),
        fixture.root,
        ui.Rect.fromFloats(0, 0, @floatFromInt(cols), @floatFromInt(rows)),
        null,
    );
    try fixture.window.paintFrame();
}

fn domRowCount(tree: anytype) usize {
    return tree.tree.view.widget.view.domRowCount();
}

fn expectPaintedRows(window: *ui.Window, expected: []const []const u8) !void {
    const grid = window.grid();
    for (expected, 0..) |wanted, row| {
        var buffer: [64]u8 = undefined;
        var len: usize = 0;
        for (0..grid.cols) |col| {
            const cluster = grid.cluster[grid.index(col, row)];
            if (cluster == 0 or cluster == ' ') break;
            if (cluster > 0x7f) return error.NonAsciiRow;
            if (len == buffer.len) return error.RowTooLong;
            buffer[len] = @intCast(cluster);
            len += 1;
        }
        try testing.expectEqualStrings(wanted, buffer[0..len]);
    }
}

fn twistieCollapsible(tree: anytype, element: anytype) bool {
    return tree.isCollapsible(element);
}

fn twistieCollapsed(tree: anytype, element: anytype) bool {
    return tree.isCollapsible(element) and tree.isCollapsed(element);
}

fn incompressibleLeaves(_: *anyopaque, element: *const Element) bool {
    return element.children.len == 0;
}

fn incompressibleExceptNest(_: *anyopaque, element: *const Element) bool {
    return element.children.len == 0 or std.mem.eql(u8, element.id, "nest");
}

fn incompressibleAlways(_: *anyopaque, _: *const Element) bool {
    return true;
}

test "AsyncDataTree: setInput resolves loaded children and expand requests only the child" {
    const allocator = testing.allocator;
    var c = Element{ .id = "c" };
    var a_children = [_]*const Element{&c};
    var a = Element{ .id = "a", .children = &a_children };
    var b = Element{ .id = "b" };
    var root_children = [_]*const Element{ &a, &b };
    var root = Element{ .id = "root", .children = &root_children };

    var context = Ctx{};
    const Tree = async_tree.AsyncDataTree(*const Element, *const Element);
    const tree = try Tree.init(allocator, "test", .{
        .context = &context,
        .has_children = hasChildren,
        .get_children = getChildren,
    }, .{});

    _ = try tree.setInput(&root);
    try testing.expectEqual(@as(usize, 1), context.calls);
    try testing.expectEqual(@as(usize, 2), tree.count());
    try testing.expect(tree.hasNode(&a));
    try testing.expect(tree.isCollapsed(&a));

    _ = tree.expand(&a, false);
    try testing.expectEqual(@as(usize, 2), context.calls);
    try testing.expect(!tree.isCollapsed(&a));
    try testing.expectEqual(@as(usize, 3), tree.count());

    var fixture: WindowFixture = undefined;
    try fixture.init(allocator, 10, 3);
    defer fixture.deinit();
    defer tree.deinit();
    try paintTree(tree, &fixture, 10, 3);
    try expectPaintedRows(&fixture.window, &.{ "a", "c", "b" });
}

test "AsyncDataTree: pending children are applied by poll" {
    const allocator = testing.allocator;
    var c = Element{ .id = "c" };
    var a_children = [_]*const Element{&c};
    var a = Element{ .id = "a", .children = &a_children };
    var b = Element{ .id = "b" };
    var root_children = [_]*const Element{ &a, &b };
    var root = Element{ .id = "root", .children = &root_children };

    var root_job = Job{ .items = &root_children };
    var a_job = Job{ .items = &a_children };
    var context = AsyncCtx{ .root_job = &root_job, .a_job = &a_job };
    const Tree = async_tree.AsyncDataTree(*const Element, *const Element);
    const tree = try Tree.init(allocator, "test", .{
        .context = &context,
        .has_children = hasChildren,
        .get_children = getChildrenAsync,
    }, .{});
    defer tree.deinit();

    _ = try tree.setInput(&root);
    try testing.expectEqual(@as(usize, 0), tree.count());
    try testing.expectEqual(@as(usize, 1), tree.pendingCount());

    root_job.done = true;
    try testing.expect(tree.poll());
    try testing.expectEqual(@as(usize, 2), tree.count());

    _ = tree.expand(&a, false);
    try testing.expectEqual(@as(usize, 1), tree.pendingCount());
    try testing.expectEqual(@as(usize, 2), tree.count());
    a_job.done = true;
    try testing.expect(tree.poll());
    try testing.expectEqual(@as(usize, 3), tree.count());
}

test "AsyncDataTree: refreshing a collapsed node keeps it stale without getChildren" {
    const allocator = testing.allocator;
    var aa = Element{ .id = "aa" };
    var a_children = [_]*const Element{&aa};
    var a = Element{ .id = "a", .children = &a_children };
    var root_children = [_]*const Element{&a};
    var root = Element{ .id = "root", .children = &root_children };

    var context = Ctx{};
    const Tree = async_tree.AsyncDataTree(*const Element, *const Element);
    const tree = try Tree.init(allocator, "test", .{
        .context = &context,
        .has_children = hasChildren,
        .get_children = getChildren,
    }, .{});
    defer tree.deinit();

    _ = try tree.setInput(&root);
    const calls_after_input = context.calls;
    _ = tree.expand(&a, false);
    try testing.expectEqual(calls_after_input + 1, context.calls);
    _ = tree.collapse(&a, false);
    _ = try tree.updateChildren(&a, true, false);
    try testing.expectEqual(calls_after_input + 1, context.calls);
    try testing.expect(tree.isCollapsed(&a));

    var navigator = tree.nav(&a);
    try testing.expectEqual(&a, navigator.current().?);
    try testing.expectEqual(&a, navigator.first().?);
    try testing.expectEqual(&a, navigator.last().?);
}

test "AsyncDataTree: event completion updates lazy children and cancellation detaches without polling" {
    const a = testing.allocator;
    const Disposable = @import("../../../../common/lifecycle.zig").IDisposable;
    const Completion = async_tree.Completion(*const Element);
    const JobEvent = struct {
        completion: ?Completion = null,
        canceled: bool = false,
        changes: usize = 0,
        fn start(context: *anyopaque, completion: Completion) !Disposable {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.completion = completion;
            return Disposable.from(@This(), self, cancel);
        }
        fn cancel(self: *@This()) void {
            self.canceled = true;
            self.completion = null;
        }
        fn changed(context: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.changes += 1;
        }
        fn get(context: *anyopaque, _: ElementData) ElementChildren {
            return .{ .event_pending = .{ .context = context, .start = start } };
        }
        fn deliver(self: *@This(), items: []const *const Element) void {
            const completion = self.completion.?;
            self.completion = null;
            completion.complete(completion.context, .{ .items = items });
        }
    };
    var child = Element{ .id = "child" };
    var root = Element{ .id = "root", .children = &.{&child} };
    var job: JobEvent = .{};
    const Tree = async_tree.AsyncDataTree(*const Element, *const Element);
    const tree = try Tree.init(a, "event-tree", .{ .context = &job, .get_children = JobEvent.get, .has_children = hasChildren }, .{});
    defer tree.deinit();
    tree.on_change = .{ .context = &job, .callback = JobEvent.changed };
    try testing.expect(try tree.setInput(&root));
    try testing.expectEqual(@as(usize, 0), tree.count());
    job.deliver(root.children);
    try testing.expectEqual(@as(usize, 1), tree.count());
    try testing.expectEqual(@as(usize, 1), job.changes);
    try testing.expect(!tree.hasPending());
    try testing.expect(try tree.setInput(&root));
    _ = try tree.setInput(null);
    try testing.expect(job.canceled);
    try testing.expect(job.completion == null);
    try testing.expectEqual(@as(usize, 0), tree.count());
}

test "AsyncDataTree: Collapse state should be preserved across refresh calls" {
    const allocator = testing.allocator;
    var a = Element{ .id = "a" };
    var root_children = [_]*const Element{&a};
    var root = Element{ .id = "root", .children = &root_children };

    var context = Ctx{};
    const Tree = async_tree.AsyncDataTree(*const Element, *const Element);
    const tree = try Tree.init(allocator, "test", .{
        .context = &context,
        .has_children = hasChildren,
        .get_children = getChildren,
    }, .{});

    var fixture: WindowFixture = undefined;
    try fixture.init(allocator, 10, 4);
    defer fixture.deinit();
    defer tree.deinit();
    try paintTree(tree, &fixture, 10, 4);
    try testing.expectEqual(@as(usize, 0), domRowCount(tree));

    _ = try tree.setInput(&root);
    try testing.expectEqual(@as(usize, 1), tree.count());
    try paintTree(tree, &fixture, 10, 4);
    try expectPaintedRows(&fixture.window, &.{"a"});

    var aa = Element{ .id = "aa" };
    var ab = Element{ .id = "ab" };
    var ac = Element{ .id = "ac" };
    var a_children = [_]*const Element{ &aa, &ab, &ac };
    a.children = &a_children;
    _ = try tree.updateChildren(null, true, false);
    try testing.expectEqual(@as(usize, 1), tree.count());
    try paintTree(tree, &fixture, 10, 4);
    try expectPaintedRows(&fixture.window, &.{"a"});

    _ = tree.expand(&a, false);
    try testing.expectEqual(@as(usize, 4), tree.count());
    try paintTree(tree, &fixture, 10, 4);
    try expectPaintedRows(&fixture.window, &.{ "a", "aa", "ab", "ac" });

    a.children = &.{};
    _ = try tree.updateChildren(null, true, false);
    try testing.expectEqual(@as(usize, 1), tree.count());
    try paintTree(tree, &fixture, 10, 4);
    try expectPaintedRows(&fixture.window, &.{"a"});
}

test "AsyncDataTree: issue #68648" {
    const allocator = testing.allocator;
    var a = Element{ .id = "a" };
    var root_children = [_]*const Element{&a};
    var root = Element{ .id = "root", .children = &root_children };

    var context = Ctx{};
    const Tree = async_tree.AsyncDataTree(*const Element, *const Element);
    const tree = try Tree.init(allocator, "test", .{
        .context = &context,
        .has_children = hasChildren,
        .get_children = getChildren,
    }, .{});
    defer tree.deinit();

    _ = try tree.setInput(&root);
    try context.expectLog(&.{"root"});
    try testing.expect(!twistieCollapsible(tree, &a));
    try testing.expect(!twistieCollapsed(tree, &a));
    try testing.expect((try tree.getNode(&a)).collapsed);

    var aa = Element{ .id = "aa" };
    var ab = Element{ .id = "ab" };
    var ac = Element{ .id = "ac" };
    var a_children = [_]*const Element{ &aa, &ab, &ac };
    a.children = &a_children;
    _ = try tree.updateChildren(null, true, false);

    try context.expectLog(&.{ "root", "root" });
    try testing.expect(twistieCollapsible(tree, &a));
    try testing.expect(twistieCollapsed(tree, &a));
    try testing.expect((try tree.getNode(&a)).collapsed);

    a.children = &.{};
    _ = try tree.updateChildren(null, true, false);

    try context.expectLog(&.{ "root", "root", "root" });
    try testing.expect(!twistieCollapsible(tree, &a));
    try testing.expect(!twistieCollapsed(tree, &a));
    try testing.expect((try tree.getNode(&a)).collapsed);

    a.children = &a_children;
    _ = try tree.updateChildren(null, true, false);

    try context.expectLog(&.{ "root", "root", "root", "root" });
    try testing.expect(twistieCollapsible(tree, &a));
    try testing.expect(twistieCollapsed(tree, &a));
    try testing.expect((try tree.getNode(&a)).collapsed);
}

test "AsyncDataTree: issue #67722 - once resolved, refreshed collapsed nodes should only get children when expanded" {
    const allocator = testing.allocator;
    var aa = Element{ .id = "aa" };
    var ab = Element{ .id = "ab" };
    var ac = Element{ .id = "ac" };
    var a_children = [_]*const Element{ &aa, &ab, &ac };
    var a = Element{ .id = "a", .children = &a_children };
    var root_children = [_]*const Element{&a};
    var root = Element{ .id = "root", .children = &root_children };

    var context = Ctx{};
    const Tree = async_tree.AsyncDataTree(*const Element, *const Element);
    const tree = try Tree.init(allocator, "test", .{
        .context = &context,
        .has_children = hasChildren,
        .get_children = getChildren,
    }, .{});
    defer tree.deinit();

    _ = try tree.setInput(&root);
    try testing.expect(tree.isCollapsed(&a));
    try context.expectLog(&.{"root"});

    _ = tree.expand(&a, false);
    try testing.expect(!tree.isCollapsed(&a));
    try context.expectLog(&.{ "root", "a" });

    _ = tree.collapse(&a, false);
    try testing.expect(tree.isCollapsed(&a));
    try context.expectLog(&.{ "root", "a" });

    _ = try tree.updateChildren(null, true, false);
    try testing.expect(tree.isCollapsed(&a));
    try context.expectLog(&.{ "root", "a", "root" });
}

test "AsyncDataTree: resolved collapsed nodes which lose children should lose twistie as well" {
    const allocator = testing.allocator;
    var aa = Element{ .id = "aa" };
    var ab = Element{ .id = "ab" };
    var ac = Element{ .id = "ac" };
    var a_children = [_]*const Element{ &aa, &ab, &ac };
    var a = Element{ .id = "a", .children = &a_children };
    var root_children = [_]*const Element{&a};
    var root = Element{ .id = "root", .children = &root_children };

    var context = Ctx{};
    const Tree = async_tree.AsyncDataTree(*const Element, *const Element);
    const tree = try Tree.init(allocator, "test", .{
        .context = &context,
        .has_children = hasChildren,
        .get_children = getChildren,
    }, .{});
    defer tree.deinit();

    _ = try tree.setInput(&root);
    _ = tree.expand(&a, false);

    try testing.expect(twistieCollapsible(tree, &a));
    try testing.expect(!twistieCollapsed(tree, &a));
    try testing.expect(!tree.isCollapsed(&a));

    _ = tree.collapse(&a, false);
    a.children = &.{};
    _ = try tree.updateChildren(null, true, false);

    try testing.expect(!twistieCollapsible(tree, &a));
    try testing.expect(!twistieCollapsed(tree, &a));
    try testing.expect(tree.isCollapsed(&a));
}

test "AsyncDataTree: issue #192422 - resolved collapsed nodes with changed children don't show old children" {
    const allocator = testing.allocator;
    var b = Element{ .id = "b" };
    var a_children = [_]*const Element{&b};
    var a = Element{ .id = "a", .children = &a_children };
    var root_children = [_]*const Element{&a};
    var root = Element{ .id = "root", .children = &root_children };
    var c = Element{ .id = "c" };
    var replacement = [_]*const Element{&c};

    const Data = struct {
        a_calls: usize = 0,
        replacement: []const *const Element = &.{},
        fn get(context: *anyopaque, element: ElementData) ElementChildren {
            const self: *@This() = @ptrCast(@alignCast(context));
            switch (element) {
                .input => |input| return .{ .items = input.children },
                .item => |item| {
                    if (std.mem.eql(u8, item.id, "a")) {
                        self.a_calls += 1;
                        if (self.a_calls > 1) return .{ .items = self.replacement };
                    }
                    return .{ .items = item.children };
                },
            }
        }
    };
    var data = Data{ .replacement = &replacement };
    const Tree = async_tree.AsyncDataTree(*const Element, *const Element);
    const tree = try Tree.init(allocator, "test", .{
        .context = &data,
        .has_children = hasChildren,
        .get_children = Data.get,
    }, .{});

    _ = try tree.setInput(&root);
    const a_node = try tree.getNode(&a);
    try testing.expect(a_node.collapsed);
    _ = tree.expand(&a, false);
    try testing.expect(!a_node.collapsed);
    try testing.expectEqual(@as(usize, 1), a_node.children.items.len);
    try testing.expectEqual(&b, a_node.children.items[0].element.?);

    var fixture: WindowFixture = undefined;
    try fixture.init(allocator, 10, 3);
    defer fixture.deinit();
    defer tree.deinit();
    try paintTree(tree, &fixture, 10, 3);
    try expectPaintedRows(&fixture.window, &.{ "a", "b" });

    _ = tree.collapse(&a, false);
    try testing.expect(a_node.collapsed);
    _ = try tree.updateChildren(&a, true, false);
    try testing.expect(a_node.collapsed);
    try testing.expectEqual(@as(usize, 0), a_node.children.items.len);
    try paintTree(tree, &fixture, 10, 3);
    try expectPaintedRows(&fixture.window, &.{"a"});

    _ = tree.expand(&a, false);
    try testing.expect(!a_node.collapsed);
    try testing.expectEqual(@as(usize, 1), a_node.children.items.len);
    try testing.expectEqual(&c, a_node.children.items[0].element.?);
    try paintTree(tree, &fixture, 10, 3);
    try expectPaintedRows(&fixture.window, &.{ "a", "c" });
}

test "AsyncDataTree: issue #192422 - resolved collapsed nodes with unchanged children immediately show children" {
    const allocator = testing.allocator;
    var b = Element{ .id = "b" };
    var a_children = [_]*const Element{&b};
    var a = Element{ .id = "a", .children = &a_children };
    var root_children = [_]*const Element{&a};
    var root = Element{ .id = "root", .children = &root_children };

    var context = Ctx{};
    const Tree = async_tree.AsyncDataTree(*const Element, *const Element);
    const tree = try Tree.init(allocator, "test", .{
        .context = &context,
        .has_children = hasChildren,
        .get_children = getChildren,
    }, .{});

    var fixture: WindowFixture = undefined;
    try fixture.init(allocator, 10, 3);
    defer fixture.deinit();
    defer tree.deinit();

    _ = try tree.setInput(&root);
    const a_node = try tree.getNode(&a);
    try testing.expect(a_node.collapsed);
    _ = tree.expand(&a, false);
    try testing.expect(!a_node.collapsed);
    try testing.expectEqual(@as(usize, 1), a_node.children.items.len);
    try testing.expectEqual(&b, a_node.children.items[0].element.?);
    try paintTree(tree, &fixture, 10, 3);
    try expectPaintedRows(&fixture.window, &.{ "a", "b" });

    _ = tree.collapse(&a, false);
    try testing.expect(a_node.collapsed);
    try testing.expectEqual(@as(usize, 1), a_node.children.items.len);
    try paintTree(tree, &fixture, 10, 3);
    try expectPaintedRows(&fixture.window, &.{"a"});

    _ = tree.expand(&a, false);
    try testing.expect(!a_node.collapsed);
    try testing.expectEqual(@as(usize, 1), a_node.children.items.len);
    try testing.expectEqual(&b, a_node.children.items[0].element.?);
    try paintTree(tree, &fixture, 10, 3);
    try expectPaintedRows(&fixture.window, &.{ "a", "b" });
}

test "AsyncDataTree: support default collapse state per element" {
    const allocator = testing.allocator;
    var aa = Element{ .id = "aa" };
    var ab = Element{ .id = "ab" };
    var ac = Element{ .id = "ac" };
    var a_children = [_]*const Element{ &aa, &ab, &ac };
    var a = Element{ .id = "a", .children = &a_children };
    var root_children = [_]*const Element{&a};
    var root = Element{ .id = "root", .children = &root_children };

    const Collapse = struct {
        fn collapse(_: *anyopaque, element: *const Element) bool {
            return !std.mem.eql(u8, element.id, "a");
        }
    };
    var context = Ctx{};
    const Tree = async_tree.AsyncDataTree(*const Element, *const Element);
    const tree = try Tree.init(allocator, "test", .{
        .context = &context,
        .has_children = hasChildren,
        .get_children = getChildren,
    }, .{});
    defer tree.deinit();
    tree.setCollapseByDefault(.{ .context = @ptrCast(&context), .callback = Collapse.collapse });

    _ = try tree.setInput(&root);
    try testing.expect(!tree.isCollapsed(&a));
    try context.expectLog(&.{ "root", "a" });
}

test "AsyncDataTree: issue #80098 - concurrent refresh and expand" {
    const allocator = testing.allocator;
    var aa = Element{ .id = "aa" };
    var a_children = [_]*const Element{&aa};
    var a = Element{ .id = "a", .children = &a_children };
    var root_children = [_]*const Element{&a};
    var root = Element{ .id = "root", .children = &root_children };

    var root_job = Job{ .items = &root_children };
    var a_job = Job{ .items = &a_children };
    var context = AsyncCtx{ .root_job = &root_job, .a_job = &a_job };
    const Tree = async_tree.AsyncDataTree(*const Element, *const Element);
    const tree = try Tree.init(allocator, "test", .{
        .context = &context,
        .has_children = hasChildren,
        .get_children = getChildrenAsync,
    }, .{});
    defer tree.deinit();

    _ = try tree.setInput(&root);
    try testing.expectEqual(@as(usize, 1), context.outstanding);
    root_job.done = true;
    context.outstanding -= 1;
    try testing.expect(tree.poll());
    try testing.expectEqual(@as(usize, 1), tree.count());

    _ = try tree.updateChildren(&a, true, false);
    const expand_result = tree.expand(&a, false);
    try testing.expectEqual(@as(usize, 1), context.outstanding);
    try testing.expectEqual(@as(usize, 1), tree.pendingCount());
    try testing.expectEqual(@as(usize, 1), tree.count());

    a_job.done = true;
    context.outstanding -= 1;
    try testing.expect(tree.poll());
    try testing.expectEqual(@as(usize, 0), context.outstanding);
    try testing.expectEqual(@as(usize, 2), context.total_calls);
    try testing.expectEqual(@as(usize, 2), tree.count());
    try testing.expect(!tree.hasPending());
    try testing.expect(expand_result);
}

test "AsyncDataTree: issue #80098 - first expand should call getChildren" {
    const allocator = testing.allocator;
    var aa = Element{ .id = "aa" };
    var a_children = [_]*const Element{&aa};
    var a = Element{ .id = "a", .children = &a_children };
    var root_children = [_]*const Element{&a};
    var root = Element{ .id = "root", .children = &root_children };

    var root_job = Job{ .items = &root_children };
    var a_job = Job{ .items = &a_children };
    var context = AsyncCtx{ .root_job = &root_job, .a_job = &a_job };
    const Tree = async_tree.AsyncDataTree(*const Element, *const Element);
    const tree = try Tree.init(allocator, "test", .{
        .context = &context,
        .has_children = hasChildren,
        .get_children = getChildrenAsync,
    }, .{});
    defer tree.deinit();

    _ = try tree.setInput(&root);
    root_job.done = true;
    context.outstanding -= 1;
    try testing.expect(tree.poll());
    try testing.expectEqual(@as(usize, 1), tree.count());

    _ = tree.expand(&a, false);
    try testing.expectEqual(@as(usize, 1), context.outstanding);
    try testing.expectEqual(@as(usize, 1), tree.pendingCount());
    try testing.expectEqual(@as(usize, 1), tree.count());

    a_job.done = true;
    context.outstanding -= 1;
    try testing.expect(tree.poll());
    try testing.expectEqual(@as(usize, 0), context.outstanding);
    try testing.expectEqual(@as(usize, 2), context.total_calls);
    try testing.expectEqual(@as(usize, 2), tree.count());
    try testing.expect(!tree.hasPending());
    try testing.expect(!tree.isCollapsed(&a));
}

test "AsyncDataTree: issue #78388 - tree should react to hasChildren toggles" {
    const allocator = testing.allocator;
    var a = Element{ .id = "a" };
    var root_children = [_]*const Element{&a};
    var root = Element{ .id = "root", .children = &root_children };

    var context = Ctx{};
    const Tree = async_tree.AsyncDataTree(*const Element, *const Element);
    const tree = try Tree.init(allocator, "test", .{
        .context = &context,
        .has_children = hasChildren,
        .get_children = getChildren,
    }, .{});
    defer tree.deinit();

    _ = try tree.setInput(&root);
    try testing.expectEqual(@as(usize, 1), tree.count());
    try testing.expect(!twistieCollapsible(tree, &a));
    try testing.expect(!twistieCollapsed(tree, &a));

    var aa = Element{ .id = "aa" };
    a.children = &.{&aa};
    _ = try tree.updateChildren(&a, false, false);
    try testing.expectEqual(@as(usize, 1), tree.count());
    try testing.expect(twistieCollapsible(tree, &a));
    try testing.expect(twistieCollapsed(tree, &a));

    a.children = &.{};
    _ = try tree.updateChildren(&a, false, false);
    try testing.expectEqual(@as(usize, 1), tree.count());
    try testing.expect(!twistieCollapsible(tree, &a));
    try testing.expect(!twistieCollapsed(tree, &a));
}

test "AsyncDataTree: issues #84569, #82629 - rerender" {
    const allocator = testing.allocator;
    var b1 = Element{ .id = "b", .suffix = "1" };
    var a_children = [_]*const Element{&b1};
    var a = Element{ .id = "a", .children = &a_children };
    var root_children = [_]*const Element{&a};
    var root = Element{ .id = "root", .children = &root_children };

    var context = Ctx{};
    const Tree = async_tree.AsyncDataTree(*const Element, *const Element);
    const tree = try Tree.init(allocator, "test", .{
        .context = &context,
        .has_children = hasChildren,
        .get_children = getChildren,
    }, .{});

    _ = try tree.setInput(&root);
    _ = tree.expand(&a, false);

    var fixture: WindowFixture = undefined;
    try fixture.init(allocator, 10, 3);
    defer fixture.deinit();
    defer tree.deinit();
    try paintTree(tree, &fixture, 10, 3);
    try expectPaintedRows(&fixture.window, &.{ "a", "b1" });

    var b2 = Element{ .id = "b", .suffix = "2" };
    var updated_children = [_]*const Element{&b2};
    a.children = &updated_children;

    _ = try tree.updateChildren(&a, true, true);
    _ = try tree.updateChildren(&b2, true, true);

    try paintTree(tree, &fixture, 10, 3);
    try expectPaintedRows(&fixture.window, &.{ "a", "b2" });
}

test "AsyncDataTree: issue #199264 - dispose during render" {
    const allocator = testing.allocator;
    var a1 = Element{ .id = "a" };
    var root1_children = [_]*const Element{&a1};
    var root1 = Element{ .id = "root", .children = &root1_children };
    var a2 = Element{ .id = "a" };
    var root2_children = [_]*const Element{&a2};
    var root2 = Element{ .id = "root", .children = &root2_children };

    const Switch = struct {
        root1: *const Element,
        job: *Job,
        calls: usize = 0,
        fn get(context: *anyopaque, _: ElementData) ElementChildren {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.calls += 1;
            if (self.calls == 1) return .{ .items = self.root1.children };
            return self.job.pending();
        }
    };
    var job = Job{};
    var data = Switch{ .root1 = &root1, .job = &job };
    const Tree = async_tree.AsyncDataTree(*const Element, *const Element);
    const tree = try Tree.init(allocator, "test", .{
        .context = &data,
        .has_children = hasChildren,
        .get_children = Switch.get,
    }, .{});

    var fixture: WindowFixture = undefined;
    try fixture.init(allocator, 10, 3);
    defer fixture.deinit();

    _ = try tree.setInput(&root1);
    try paintTree(tree, &fixture, 10, 3);
    try expectPaintedRows(&fixture.window, &.{"a"});
    try testing.expectEqual(@as(usize, 1), domRowCount(tree));

    try testing.expect(try tree.setInput(&root2));
    try testing.expectEqual(@as(usize, 1), tree.pendingCount());
    tree.deinit();

    try testing.expect(job.cancelled);
    try testing.expectEqual(@as(usize, 2), data.calls);
    const content = try fixture.root.textContentAlloc(allocator);
    defer allocator.free(content);
    try testing.expectEqualStrings("", content);
}

test "AsyncDataTree: issue #121567" {
    const allocator = testing.allocator;
    var aa = Element{ .id = "aa" };
    var a_children = [_]*const Element{&aa};
    var a = Element{ .id = "a", .children = &a_children };
    var root_children = [_]*const Element{&a};
    var root = Element{ .id = "root", .children = &root_children };

    var context = Ctx{};
    const Tree = async_tree.AsyncDataTree(*const Element, *const Element);
    const tree = try Tree.init(allocator, "test", .{
        .context = &context,
        .has_children = hasChildren,
        .get_children = getChildren,
    }, .{});
    defer tree.deinit();

    _ = try tree.setInput(&root);
    try testing.expectEqual(@as(usize, 1), context.calls);
    try testing.expect(tree.isCollapsible(&a));
    try testing.expect(tree.isCollapsed(&a));

    _ = try tree.updateChildren(&a, false, false);
    try testing.expectEqual(@as(usize, 1), context.calls);
    try testing.expect(tree.isCollapsible(&a));
    try testing.expect(tree.isCollapsed(&a));

    const children = a.children;
    a.children = &.{};
    _ = try tree.updateChildren(&a, false, false);
    try testing.expectEqual(@as(usize, 1), context.calls);
    try testing.expect(!tree.isCollapsible(&a));
    try testing.expect(tree.isCollapsed(&a));

    a.children = children;
    _ = try tree.updateChildren(&a, false, false);
    try testing.expectEqual(@as(usize, 1), context.calls);
    try testing.expect(tree.isCollapsible(&a));
    try testing.expect(tree.isCollapsed(&a));

    _ = tree.expand(&a, false);
    try testing.expectEqual(@as(usize, 2), context.calls);
    try testing.expect(tree.isCollapsible(&a));
    try testing.expect(!tree.isCollapsed(&a));
}

test "AsyncDataTree: issue #199441" {
    const allocator = testing.allocator;
    var b_txt = Element{ .id = "b.txt" };
    var b_children = [_]*const Element{&b_txt};
    var b = Element{ .id = "b", .children = &b_children };
    var a_children = [_]*const Element{&b};
    var a = Element{ .id = "a", .children = &a_children };
    var root_children = [_]*const Element{&a};
    var root = Element{ .id = "root", .children = &root_children };
    var c_txt = Element{ .id = "c.txt" };
    var c_children = [_]*const Element{&c_txt};
    var c = Element{ .id = "c", .children = &c_children };

    const Collapse = struct {
        fn expanded(_: *anyopaque, _: *const Element) bool {
            return false;
        }
    };
    var context = Ctx{};
    const Tree = async_tree.CompressibleAsyncDataTree(*const Element, *const Element);
    const tree = try Tree.init(allocator, "test", .{
        .context = &context,
        .has_children = hasChildren,
        .get_children = getChildren,
    }, .{});
    tree.setCompressionDelegate(.{ .context = @ptrCast(&context), .is_incompressible = incompressibleLeaves });
    tree.setCollapseByDefault(.{ .context = @ptrCast(&context), .callback = Collapse.expanded });

    var fixture: WindowFixture = undefined;
    try fixture.init(allocator, 10, 5);
    defer fixture.deinit();
    defer tree.deinit();

    _ = try tree.setInput(&root);
    try paintTree(tree, &fixture, 10, 5);
    try expectPaintedRows(&fixture.window, &.{ "a/b", "b.txt" });

    var a_children_updated = [_]*const Element{ &b, &c };
    a.children = &a_children_updated;
    _ = try tree.updateChildren(null, true, false);
    try paintTree(tree, &fixture, 10, 5);
    try expectPaintedRows(&fixture.window, &.{ "a", "b", "b.txt", "c", "c.txt" });
}

fn expandAndRefreshCompressed(allocator: std.mem.Allocator, compression_enabled: bool) !void {
    var b_txt = Element{ .id = "b.txt" };
    var b_children = [_]*const Element{&b_txt};
    var b = Element{ .id = "b", .children = &b_children };
    var a_children = [_]*const Element{&b};
    var a = Element{ .id = "a", .children = &a_children };

    var nest_txt = Element{ .id = "nest.txt" };
    var nest_children = [_]*const Element{&nest_txt};
    var nest = Element{ .id = "nest", .children = &nest_children };
    var n_children = [_]*const Element{&nest};
    var n = Element{ .id = "n", .children = &n_children };

    var root_children = [_]*const Element{ &a, &n };
    var root = Element{ .id = "root", .children = &root_children };

    var context = Ctx{};
    const Tree = async_tree.CompressibleAsyncDataTree(*const Element, *const Element);
    const tree = try Tree.init(allocator, "test", .{
        .context = &context,
        .has_children = hasChildren,
        .get_children = getChildren,
    }, .{
        .compression_enabled = compression_enabled,
        .auto_expand_compressed_children = true,
    });
    tree.setCompressionDelegate(.{ .context = @ptrCast(&context), .is_incompressible = incompressibleExceptNest });

    var fixture: WindowFixture = undefined;
    try fixture.init(allocator, 10, 5);
    defer fixture.deinit();
    defer tree.deinit();

    _ = try tree.setInput(&root);
    _ = tree.expand(&a, false);
    _ = tree.expand(&n, false);
    _ = try tree.updateChildren(null, true, false);

    try paintTree(tree, &fixture, 10, 5);
    if (compression_enabled) {
        try testing.expectEqual(@as(usize, 4), domRowCount(tree));
        try expectPaintedRows(&fixture.window, &.{ "a/b", "b.txt", "n", "nest" });
    } else {
        try testing.expectEqual(@as(usize, 4), domRowCount(tree));
        try expectPaintedRows(&fixture.window, &.{ "a", "b", "n", "nest" });
    }
}

test "AsyncDataTree: issues #145510, #149084 - autoExpandCompressedChildren only expands single children compressed with their parent" {
    try expandAndRefreshCompressed(testing.allocator, true);
    try expandAndRefreshCompressed(testing.allocator, false);
}

test "AsyncDataTree: autoExpandSingleChildren expands single children that are not compressed" {
    const allocator = testing.allocator;
    var b_txt = Element{ .id = "b.txt" };
    var b_children = [_]*const Element{&b_txt};
    var b = Element{ .id = "b", .children = &b_children };
    var a_children = [_]*const Element{&b};
    var a = Element{ .id = "a", .children = &a_children };
    var root_children = [_]*const Element{&a};
    var root = Element{ .id = "root", .children = &root_children };

    var context = Ctx{};
    const Tree = async_tree.CompressibleAsyncDataTree(*const Element, *const Element);
    const tree = try Tree.init(allocator, "test", .{
        .context = &context,
        .has_children = hasChildren,
        .get_children = getChildren,
    }, .{
        .auto_expand_single_children = true,
    });
    tree.setCompressionDelegate(.{ .context = @ptrCast(&context), .is_incompressible = incompressibleAlways });

    var fixture: WindowFixture = undefined;
    try fixture.init(allocator, 10, 3);
    defer fixture.deinit();
    defer tree.deinit();

    _ = try tree.setInput(&root);
    _ = tree.expand(&a, false);

    try paintTree(tree, &fixture, 10, 3);
    try expectPaintedRows(&fixture.window, &.{ "a", "b", "b.txt" });
}

test "AsyncDataTree: Tree Navigation: AsyncDataTree" {
    const allocator = testing.allocator;
    var aa_txt = Element{ .id = "aa.txt" };
    var aa_children = [_]*const Element{&aa_txt};
    var aa = Element{ .id = "aa", .children = &aa_children };
    var ab_txt = Element{ .id = "ab.txt" };
    var ab_children = [_]*const Element{&ab_txt};
    var ab = Element{ .id = "ab", .children = &ab_children };
    var a_children = [_]*const Element{ &aa, &ab };
    var a = Element{ .id = "a", .children = &a_children };

    var ba_txt = Element{ .id = "ba.txt" };
    var ba_children = [_]*const Element{&ba_txt};
    var ba = Element{ .id = "ba", .children = &ba_children };
    var bb_txt = Element{ .id = "bb.txt" };
    var bb_children = [_]*const Element{&bb_txt};
    var bb = Element{ .id = "bb", .children = &bb_children };
    var b_children = [_]*const Element{ &ba, &bb };
    var b = Element{ .id = "b", .children = &b_children };

    var ca_txt = Element{ .id = "ca.txt" };
    var ca_children = [_]*const Element{&ca_txt};
    var ca = Element{ .id = "ca", .children = &ca_children };
    var cb_txt = Element{ .id = "cb.txt" };
    var cb_children = [_]*const Element{&cb_txt};
    var cb = Element{ .id = "cb", .children = &cb_children };
    var c_children = [_]*const Element{ &ca, &cb };
    var c = Element{ .id = "c", .children = &c_children };

    var root_children = [_]*const Element{ &a, &b, &c };
    var root = Element{ .id = "root", .children = &root_children };

    var context = Ctx{};
    const Tree = async_tree.AsyncDataTree(*const Element, *const Element);
    const tree = try Tree.init(allocator, "test", .{
        .context = &context,
        .has_children = hasChildren,
        .get_children = getChildren,
    }, .{});

    var fixture: WindowFixture = undefined;
    try fixture.init(allocator, 10, 10);
    defer fixture.deinit();
    defer tree.deinit();

    _ = try tree.setInput(&root);
    try paintTree(tree, &fixture, 10, 10);
    try expectPaintedRows(&fixture.window, &.{ "a", "b", "c" });

    var navigator = tree.nav(null);
    try testing.expectEqual(@as(?*const Element, null), navigator.current());
    try testing.expectEqualStrings("a", navigator.first().?.id);
    try testing.expectEqualStrings("c", navigator.last().?.id);

    var nav_b = tree.nav(find(&root, "b").?);
    try testing.expectEqualStrings("a", nav_b.previous().?.id);
    nav_b = tree.nav(find(&root, "b").?);
    try testing.expectEqualStrings("c", nav_b.next().?.id);

    _ = tree.expand(find(&root, "a").?, false);
    _ = tree.expand(find(&root, "aa").?, false);
    _ = tree.expand(find(&root, "ab").?, false);
    _ = tree.expand(find(&root, "b").?, false);
    _ = tree.expand(find(&root, "ba").?, false);
    _ = tree.expand(find(&root, "bb").?, false);
    _ = tree.expand(find(&root, "c").?, false);
    _ = tree.expand(find(&root, "ca").?, false);
    _ = tree.expand(find(&root, "cb").?, false);

    try paintTree(tree, &fixture, 10, 10);
    try testing.expectEqual(@as(usize, 10), domRowCount(tree));
    try expectPaintedRows(&fixture.window, &.{
        "a", "aa", "aa.txt", "ab", "ab.txt", "b", "ba", "ba.txt", "bb", "bb.txt",
    });

    navigator = tree.nav(null);
    try testing.expectEqualStrings("a", navigator.first().?.id);
    try testing.expectEqualStrings("cb.txt", navigator.last().?.id);

    nav_b = tree.nav(find(&root, "b").?);
    try testing.expectEqualStrings("ab.txt", nav_b.previous().?.id);
    nav_b = tree.nav(find(&root, "b").?);
    try testing.expectEqualStrings("ba", nav_b.next().?.id);

    var nav_ab_txt = tree.nav(find(&root, "ab.txt").?);
    try testing.expectEqualStrings("ab", nav_ab_txt.previous().?.id);
    nav_ab_txt = tree.nav(find(&root, "ab.txt").?);
    try testing.expectEqualStrings("b", nav_ab_txt.next().?.id);

    var nav_bb_txt = tree.nav(find(&root, "bb.txt").?);
    try testing.expectEqualStrings("c", nav_bb_txt.next().?.id);

    _ = tree.collapse(find(&root, "b").?, false);
    try paintTree(tree, &fixture, 10, 10);
    try expectPaintedRows(&fixture.window, &.{
        "a", "aa", "aa.txt", "ab", "ab.txt", "b", "c", "ca", "ca.txt", "cb",
    });

    nav_b = tree.nav(find(&root, "b").?);
    try testing.expectEqualStrings("c", nav_b.next().?.id);
}

test "AsyncDataTree: Test Navigation: CompressibleAsyncDataTree" {
    const allocator = testing.allocator;
    var aa_txt = Element{ .id = "aa.txt" };
    var aa_children = [_]*const Element{&aa_txt};
    var aa = Element{ .id = "aa", .children = &aa_children };
    var a_children = [_]*const Element{&aa};
    var a = Element{ .id = "a", .children = &a_children };

    var ba_txt = Element{ .id = "ba.txt" };
    var ba_children = [_]*const Element{&ba_txt};
    var ba = Element{ .id = "ba", .children = &ba_children };
    var b_children = [_]*const Element{&ba};
    var b = Element{ .id = "b", .children = &b_children };

    var ca_txt = Element{ .id = "ca.txt" };
    var ca_children = [_]*const Element{&ca_txt};
    var ca = Element{ .id = "ca", .children = &ca_children };
    var cb_txt = Element{ .id = "cb.txt" };
    var cb_children = [_]*const Element{&cb_txt};
    var cb = Element{ .id = "cb", .children = &cb_children };
    var c_children = [_]*const Element{ &ca, &cb };
    var c = Element{ .id = "c", .children = &c_children };

    var root_children = [_]*const Element{ &a, &b, &c };
    var root = Element{ .id = "root", .children = &root_children };

    var context = Ctx{};
    const Tree = async_tree.CompressibleAsyncDataTree(*const Element, *const Element);
    const tree = try Tree.init(allocator, "test", .{
        .context = &context,
        .has_children = hasChildren,
        .get_children = getChildren,
    }, .{});
    tree.setCompressionDelegate(.{ .context = @ptrCast(&context), .is_incompressible = incompressibleLeaves });

    var fixture: WindowFixture = undefined;
    try fixture.init(allocator, 10, 10);
    defer fixture.deinit();
    defer tree.deinit();

    _ = try tree.setInput(&root);
    try paintTree(tree, &fixture, 10, 10);
    try expectPaintedRows(&fixture.window, &.{ "a", "b", "c" });

    var navigator = tree.nav(null);
    try testing.expectEqual(@as(?*const Element, null), navigator.current());
    try testing.expectEqualStrings("a", navigator.first().?.id);
    try testing.expectEqualStrings("c", navigator.last().?.id);

    var nav_b = tree.nav(find(&root, "b").?);
    try testing.expectEqualStrings("a", nav_b.previous().?.id);
    nav_b = tree.nav(find(&root, "b").?);
    try testing.expectEqualStrings("c", nav_b.next().?.id);

    _ = tree.expand(find(&root, "a").?, false);
    _ = tree.expand(find(&root, "aa").?, false);
    _ = tree.expand(find(&root, "b").?, false);
    _ = tree.expand(find(&root, "ba").?, false);
    _ = tree.expand(find(&root, "c").?, false);
    _ = tree.expand(find(&root, "ca").?, false);
    _ = tree.expand(find(&root, "cb").?, false);

    try paintTree(tree, &fixture, 10, 10);
    try testing.expectEqual(@as(usize, 9), domRowCount(tree));
    try expectPaintedRows(&fixture.window, &.{
        "a/aa", "aa.txt", "b/ba", "ba.txt", "c", "ca", "ca.txt", "cb", "cb.txt",
    });

    navigator = tree.nav(null);
    try testing.expectEqualStrings("aa", navigator.first().?.id);
    try testing.expectEqualStrings("cb.txt", navigator.last().?.id);

    nav_b = tree.nav(find(&root, "b").?);
    try testing.expectEqualStrings("aa.txt", nav_b.previous().?.id);
    nav_b = tree.nav(find(&root, "b").?);
    try testing.expectEqualStrings("ba.txt", nav_b.next().?.id);

    var nav_ba = tree.nav(find(&root, "ba").?);
    try testing.expectEqualStrings("aa.txt", nav_ba.previous().?.id);
    nav_ba = tree.nav(find(&root, "ba").?);
    try testing.expectEqualStrings("ba.txt", nav_ba.next().?.id);

    var nav_aa_txt = tree.nav(find(&root, "aa.txt").?);
    try testing.expectEqualStrings("aa", nav_aa_txt.previous().?.id);
    nav_aa_txt = tree.nav(find(&root, "aa.txt").?);
    try testing.expectEqualStrings("ba", nav_aa_txt.next().?.id);
}

test "AsyncDataTree: expandTo expands ancestors without expanding target" {
    const allocator = testing.allocator;
    var leaf = Element{ .id = "leaf" };
    var target_children = [_]*const Element{&leaf};
    var target = Element{ .id = "target", .children = &target_children };
    var parent_children = [_]*const Element{&target};
    var parent = Element{ .id = "parent", .children = &parent_children };
    var root_children = [_]*const Element{&parent};
    var root = Element{ .id = "root", .children = &root_children };

    var context = Ctx{};
    const Tree = async_tree.AsyncDataTree(*const Element, *const Element);
    const tree = try Tree.init(allocator, "test", .{
        .context = &context,
        .has_children = hasChildren,
        .get_children = getChildren,
    }, .{});
    defer tree.deinit();

    _ = try tree.setInput(&root);
    _ = tree.expand(&parent, false);
    _ = tree.collapse(&parent, false);
    try testing.expect(tree.isCollapsed(&parent));
    try testing.expect(tree.isCollapsed(&target));

    tree.expandTo(&target);
    try testing.expect(!tree.isCollapsed(&parent));
    try testing.expect(tree.isCollapsed(&target));
}

test "AsyncDataTree: failed async load keeps node stale for retry" {
    const allocator = testing.allocator;
    var leaf = Element{ .id = "leaf" };
    var folder_children = [_]*const Element{&leaf};
    var folder = Element{ .id = "folder", .children = &folder_children };
    var root_children = [_]*const Element{&folder};
    var root = Element{ .id = "root", .children = &root_children };

    const FailOnce = struct {
        folder_calls: usize = 0,
        fail_job: Job = .{},
        ok_job: Job = .{},

        fn get(ctx: *anyopaque, el: ElementData) ElementChildren {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return switch (el) {
                .input => |r| .{ .items = r.children },
                .item => |item| {
                    self.folder_calls += 1;
                    if (self.folder_calls == 1) {
                        self.fail_job = .{ .done = true, .failed = true };
                        return self.fail_job.pending();
                    }
                    self.ok_job = .{ .done = true, .items = item.children };
                    return self.ok_job.pending();
                },
            };
        }
    };
    var state = FailOnce{};
    const Tree = async_tree.AsyncDataTree(*const Element, *const Element);
    const tree = try Tree.init(allocator, "test", .{
        .context = &state,
        .has_children = hasChildren,
        .get_children = FailOnce.get,
    }, .{});
    defer tree.deinit();

    _ = try tree.setInput(&root);
    _ = tree.expand(&folder, false);
    try testing.expect(tree.poll());
    try testing.expect(tree.isCollapsed(&folder));
    try testing.expect((try tree.getNode(&folder)).stale);

    // Retrying expand reloads the folder because `stale` stayed true.
    _ = tree.expand(&folder, false);
    try testing.expect(tree.poll());
    try testing.expect(!tree.isCollapsed(&folder));
    try testing.expectEqual(@as(usize, 2), tree.count());
    try testing.expectEqual(@as(usize, 2), state.folder_calls);
}

test "AsyncDataTree: synchronous event_pending completion inside start leaves no dangling pending state" {
    const allocator = testing.allocator;
    var child = Element{ .id = "child" };
    var root_children = [_]*const Element{&child};
    var root = Element{ .id = "root", .children = &root_children };

    const SyncEvent = struct {
        disposed: usize = 0,
        items: []const *const Element,

        fn dispose(ctx: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.disposed += 1;
        }

        fn start(ctx: *anyopaque, completion: async_tree.Completion(*const Element)) anyerror!async_tree.IDisposable {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            // Complete synchronously before returning the disposable handle.
            completion.complete(completion.context, .{ .items = self.items });
            return .{ .context = ctx, .disposeFn = dispose };
        }

        fn get(ctx: *anyopaque, el: ElementData) ElementChildren {
            return switch (el) {
                .input => .{ .event_pending = .{ .context = ctx, .start = start } },
                .item => .{ .items = &.{} },
            };
        }
    };

    var sync_event = SyncEvent{ .items = &root_children };
    const Tree = async_tree.AsyncDataTree(*const Element, *const Element);
    const tree = try Tree.init(allocator, "test", .{
        .context = &sync_event,
        .has_children = hasChildren,
        .get_children = SyncEvent.get,
    }, .{});
    defer tree.deinit();

    const pending = try tree.setInput(&root);
    try testing.expect(!pending);
    try testing.expect(!tree.hasPending());
    try testing.expectEqual(@as(usize, 1), tree.count());
    try testing.expectEqual(@as(usize, 1), sync_event.disposed);
}

test "AsyncDataTree: handleKey delegates to sticky scroll when focused and preserves scroll on updateChildren" {
    const allocator = testing.allocator;
    var items: [8]Element = undefined;
    var children: [8]*const Element = undefined;
    const names = [_][]const u8{ "c0", "c1", "c2", "c3", "c4", "c5", "c6", "c7" };
    for (0..8) |i| {
        items[i] = .{ .id = names[i] };
        children[i] = &items[i];
    }
    var folder = Element{ .id = "folder", .children = &children };
    var root_children = [_]*const Element{&folder};
    var root = Element{ .id = "root", .children = &root_children };

    var context = Ctx{};
    const Tree = async_tree.AsyncDataTree(*const Element, *const Element);
    const tree = try Tree.init(allocator, "test", .{
        .context = &context,
        .has_children = hasChildren,
        .get_children = getChildren,
    }, .{
        .enable_sticky_scroll = true,
        .sticky_scroll_max_item_count = 1,
    });
    tree.setFocus(true);

    var fixture: WindowFixture = undefined;
    try fixture.init(allocator, 16, 4);
    defer fixture.deinit();
    defer tree.deinit();

    _ = try tree.setInput(&root);
    _ = tree.expand(&folder, false);
    tree.setSelectionElement(&items[0]);
    tree.tree.view.widget.view.setScrollTop(3);
    try paintTree(tree, &fixture, 16, 4);

    // Refreshing children must preserve selection without scrolling back to row 0.
    _ = try tree.updateChildren(&folder, false, false);
    try testing.expectEqual(@as(f64, 3), tree.scrollTop());
    try testing.expectEqual(&items[0], tree.selectionElement().?);

    // Sticky scroll keyboard handling delegates Enter from `AsyncDataTree.handleKey`.
    try paintTree(tree, &fixture, 16, 4);
    try testing.expect(tree.tree.view.focusStickyScroll());
    var enter = ui.KeyEvent{ .key = .enter };
    try testing.expect(tree.handleKey(&enter));
    try testing.expect(!tree.tree.view.stickyScrollFocused());
    try testing.expectEqual(&folder, tree.selectionElement().?);
}

test "AsyncDataTree: sorter, getViewState, and setInputWithViewState" {
    const allocator = testing.allocator;
    var ca = Element{ .id = "ca" };
    var b_children = [_]*const Element{&ca};
    var b = Element{ .id = "b", .children = &b_children };
    var a = Element{ .id = "a" };
    var c = Element{ .id = "c" };
    var root_children = [_]*const Element{ &c, &b, &a };
    var root = Element{ .id = "root", .children = &root_children };

    const Id = struct {
        fn get(_: *anyopaque, el: *const Element) []const u8 {
            return el.id;
        }
    };
    const Sorter = struct {
        fn compare(_: *anyopaque, lhs: *const Element, rhs: *const Element) i32 {
            return switch (std.mem.order(u8, lhs.id, rhs.id)) {
                .lt => -1,
                .eq => 0,
                .gt => 1,
            };
        }
    };
    var context = Ctx{};
    const Tree = async_tree.AsyncDataTree(*const Element, *const Element);
    const tree = try Tree.init(allocator, "test", .{
        .context = &context,
        .has_children = hasChildren,
        .get_children = getChildren,
    }, .{});
    defer tree.deinit();
    tree.setIdentityProvider(.{ .context = &context, .get_id = Id.get });
    tree.setSorter(.{ .context = &context, .compare = Sorter.compare });

    _ = try tree.setInput(&root);
    try testing.expectEqualStrings("a", tree.renderedItem(0).?.id);
    try testing.expectEqualStrings("b", tree.renderedItem(1).?.id);
    try testing.expectEqualStrings("c", tree.renderedItem(2).?.id);

    _ = tree.expand(&b, false);
    tree.setSelectionElement(&ca);
    var state = try tree.getViewState();
    defer state.deinit();

    _ = try tree.setInput(null);
    try testing.expectEqual(@as(usize, 0), tree.count());

    _ = try tree.setInputWithViewState(&root, &state);
    try testing.expect(!tree.isCollapsed(&b));
    try testing.expectEqual(&ca, tree.selectionElement().?);
}
