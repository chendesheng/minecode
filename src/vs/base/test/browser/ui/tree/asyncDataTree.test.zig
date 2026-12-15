// Port of the portable cases from
// `src/vs/base/test/browser/ui/tree/asyncDataTree.test.ts`, adapted to the
// DOM list renderer, a test-owned `ui.Window`, and the poll-based async
// contract.

const std = @import("std");
const testing = std.testing;
const ui = @import("ui");
const list = @import("../../../../browser/ui/list/list.zig");
const async_tree = @import("../../../../browser/ui/tree/asyncDataTree.zig");

const Element = struct {
    id: u8,
    children: []const *const Element = &.{},
};

const Ctx = struct {
    calls: usize = 0,
};

fn getChildren(context: *anyopaque, element: async_tree.DataElement(*const Element, *const Element)) async_tree.Children(*const Element) {
    const ctx: *Ctx = @ptrCast(@alignCast(context));
    ctx.calls += 1;
    switch (element) {
        .input => |root| return .{ .items = root.children },
        .item => |item| return .{ .items = item.children },
    }
}

fn hasChildren(_: *anyopaque, element: *const Element) bool {
    return element.children.len > 0;
}

const Job = struct {
    done: bool = false,
    items: []const *const Element = &.{},
    cancelled: bool = false,

    fn poll(context: *anyopaque) ?async_tree.Result(*const Element) {
        const job: *Job = @ptrCast(@alignCast(context));
        if (!job.done) return null;
        return .{ .items = job.items };
    }

    fn cancel(context: *anyopaque) void {
        const job: *Job = @ptrCast(@alignCast(context));
        job.cancelled = true;
    }

    fn pending(self: *Job) async_tree.Children(*const Element) {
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
};

fn getChildrenAsync(context: *anyopaque, element: async_tree.DataElement(*const Element, *const Element)) async_tree.Children(*const Element) {
    const ctx: *AsyncCtx = @ptrCast(@alignCast(context));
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
    const AsyncNodeType = async_tree.AsyncDataTree(*const Element, *const Element).Node;
    const model_node: *const async_tree.AsyncDataTree(*const Element, *const Element).Tree.Node = @ptrCast(@alignCast(element));
    const compressed = model_node.element orelse return;
    if (compressed.elements.len == 0) return;
    const async_node: *const AsyncNodeType = compressed.elements[compressed.elements.len - 1];
    const value = async_node.element orelse return;
    const glyph: u21 = @intCast('a' + value.id);
    var buffer: [4]u8 = undefined;
    const len = std.unicode.utf8Encode(glyph, &buffer) catch return error.InvalidCodepoint;
    const text: *ui.Node = @ptrCast(@alignCast(template));
    try text.setTextContent(buffer[0..len]);
}

fn domRenderer() list.DomRenderer {
    return .{
        .context = @ptrCast(&renderer_context),
        .template_id = 1,
        .render_template = domTemplate,
        .render_element = domElement,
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

test "AsyncDataTree: setInput resolves loaded children and expand requests only the child" {
    const allocator = testing.allocator;
    var c = Element{ .id = 2 };
    var a_children = [_]*const Element{&c};
    var a = Element{ .id = 0, .children = &a_children };
    var b = Element{ .id = 1 };
    var root_children = [_]*const Element{ &a, &b };
    var root = Element{ .id = 3, .children = &root_children };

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

    tree.setDomRenderer(domRenderer());
    var fixture: WindowFixture = undefined;
    try fixture.init(allocator, 10, 3);
    defer fixture.deinit();
    defer tree.deinit();
    try tree.renderDom(fixture.window.document(), fixture.root, ui.Rect.fromFloats(0, 0, 10, 3), null);
    try fixture.window.paintFrame();
    const grid = fixture.window.grid();
    try testing.expectEqual(@as(u32, 'a'), grid.cluster[grid.index(0, 0)]);
    try testing.expectEqual(@as(u32, 'c'), grid.cluster[grid.index(0, 1)]);
    try testing.expectEqual(@as(u32, 'b'), grid.cluster[grid.index(0, 2)]);
}

test "AsyncDataTree: pending children are applied by poll" {
    const allocator = testing.allocator;
    var c = Element{ .id = 2 };
    var a_children = [_]*const Element{&c};
    var a = Element{ .id = 0, .children = &a_children };
    var b = Element{ .id = 1 };
    var root_children = [_]*const Element{ &a, &b };
    var root = Element{ .id = 3, .children = &root_children };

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
    var aa = Element{ .id = 1 };
    var a_children = [_]*const Element{&aa};
    var a = Element{ .id = 0, .children = &a_children };
    var root_children = [_]*const Element{&a};
    var root = Element{ .id = 2, .children = &root_children };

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
        fn get(context: *anyopaque, _: async_tree.DataElement(*const Element, *const Element)) async_tree.Children(*const Element) {
            return .{ .event_pending = .{ .context = context, .start = start } };
        }
        fn deliver(self: *@This(), items: []const *const Element) void {
            const completion = self.completion.?;
            self.completion = null;
            completion.complete(completion.context, .{ .items = items });
        }
    };
    var child = Element{ .id = 1 };
    var root = Element{ .id = 0, .children = &.{&child} };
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
