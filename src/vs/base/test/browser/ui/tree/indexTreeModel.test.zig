// Port of the core insert/delete/collapse cases of
// `src/vs/base/test/browser/ui/tree/indexTreeModel.test.ts`.

const std = @import("std");
const testing = std.testing;
const tree = @import("../../../../browser/ui/tree/tree.zig");
const index_tree = @import("../../../../browser/ui/tree/indexTreeModel.zig");
const Model = index_tree.IndexTreeModel(i32);
const Element = tree.TreeElement(i32);

fn collect(model: *Model, allocator: std.mem.Allocator) ![]*Model.Node {
    var list: std.ArrayList(*Model.Node) = .empty;
    errdefer list.deinit(allocator);
    try model.collectRendered(allocator, &list);
    return list.toOwnedSlice(allocator);
}

test "IndexTreeModel: collectRendered grows the caller's list with its allocator" {
    var model = try Model.init(testing.allocator, "test", -1, .{});
    defer model.deinit();
    try model.splice(&.{0}, 0, &.{.{ .element = 7 }});

    var rendered: std.ArrayList(*Model.Node) = .empty;
    defer rendered.deinit(testing.allocator);
    var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 0 });
    try testing.expectError(error.OutOfMemory, model.collectRendered(failing.allocator(), &rendered));
    try testing.expectEqual(0, rendered.items.len);
    try model.collectRendered(testing.allocator, &rendered);
    try model.collectRendered(testing.allocator, &rendered);
    try testing.expectEqual(2, rendered.items.len);
    try testing.expectEqual(7, rendered.items[0].element);
    try testing.expectEqual(rendered.items[0], rendered.items[1]);
}

test "IndexTreeModel: insert and deep insert" {
    const allocator = testing.allocator;
    var model = try Model.init(allocator, "test", -1, .{});
    defer model.deinit();

    const children = [_]Element{
        .{ .element = 10 },
        .{ .element = 11 },
        .{ .element = 12 },
    };
    const elements = [_]Element{
        .{ .element = 0, .children = &children },
        .{ .element = 1 },
        .{ .element = 2 },
    };
    try model.splice(&.{0}, 0, &elements);

    const rendered = try collect(&model, allocator);
    defer allocator.free(rendered);
    try testing.expectEqual(@as(usize, 6), rendered.len);
    try testing.expectEqual(@as(i32, 0), rendered[0].element);
    try testing.expectEqual(@as(usize, 1), rendered[0].depth);
    try testing.expectEqual(@as(i32, 10), rendered[1].element);
    try testing.expectEqual(@as(usize, 2), rendered[1].depth);
    try testing.expectEqual(@as(i32, 12), rendered[3].element);
    try testing.expectEqual(@as(i32, 1), rendered[4].element);
    try testing.expectEqual(@as(usize, 6), model.root.render_node_count);
}

test "IndexTreeModel: deep insert collapsed" {
    const allocator = testing.allocator;
    var model = try Model.init(allocator, "test", -1, .{});
    defer model.deinit();

    const children = [_]Element{
        .{ .element = 10 },
        .{ .element = 11 },
        .{ .element = 12 },
    };
    const elements = [_]Element{
        .{ .element = 0, .children = &children, .collapsed = true },
        .{ .element = 1 },
        .{ .element = 2 },
    };
    try model.splice(&.{0}, 0, &elements);

    const rendered = try collect(&model, allocator);
    defer allocator.free(rendered);
    try testing.expectEqual(@as(usize, 3), rendered.len);
    try testing.expect(rendered[0].collapsed);
    try testing.expectEqual(@as(i32, 0), rendered[0].element);
    try testing.expectEqual(@as(i32, 1), rendered[1].element);
    try testing.expectEqual(@as(i32, 2), rendered[2].element);
}

test "IndexTreeModel: delete and render indexes" {
    const allocator = testing.allocator;
    var model = try Model.init(allocator, "test", -1, .{});
    defer model.deinit();

    const elements = [_]Element{
        .{ .element = 0 },
        .{ .element = 1 },
        .{ .element = 2 },
        .{ .element = 3 },
    };
    try model.splice(&.{0}, 0, &elements);
    const node1 = try model.getNode(&.{1});
    try testing.expectEqual(@as(?usize, 1), model.getListIndex(node1));

    try model.splice(&.{1}, 2, &.{});
    const rendered = try collect(&model, allocator);
    defer allocator.free(rendered);
    try testing.expectEqual(@as(usize, 2), rendered.len);
    try testing.expectEqual(@as(i32, 0), rendered[0].element);
    try testing.expectEqual(@as(i32, 3), rendered[1].element);
    try testing.expect(!model.has(&.{2}));
}

test "IndexTreeModel: recursive collapse skips the root and non-collapsible leaves" {
    const allocator = testing.allocator;
    var model = try Model.init(allocator, "test", -1, .{});
    defer model.deinit();
    const children = [_]Element{.{ .element = 10 }};
    const elements = [_]Element{ .{ .element = 0, .children = &children }, .{ .element = 1 } };
    try model.splice(&.{0}, 0, &elements);

    try testing.expect(try model.setCollapsed(&.{}, true, true));
    try testing.expect(!model.root.collapsed);
    try testing.expect(model.isCollapsed(&.{0}));
    try testing.expect(!model.isCollapsed(&.{ 0, 0 }));
    try testing.expect(!model.isCollapsed(&.{1}));
    try testing.expectEqual(@as(usize, 2), model.root.render_node_count);
    try testing.expect(!try model.setCollapsed(&.{}, true, true));
    try testing.expect(try model.setCollapsed(&.{}, false, true));
    try testing.expectEqual(@as(usize, 3), model.root.render_node_count);
}

test "IndexTreeModel: collapse and expand" {
    const allocator = testing.allocator;
    var model = try Model.init(allocator, "test", -1, .{});
    defer model.deinit();

    const children = [_]Element{
        .{ .element = 10 },
        .{ .element = 11 },
    };
    const elements = [_]Element{
        .{ .element = 0, .children = &children },
        .{ .element = 1 },
    };
    try model.splice(&.{0}, 0, &elements);

    try testing.expect(model.isCollapsible(&.{0}));
    try testing.expect(try model.setCollapsed(&.{0}, true, false));
    try testing.expect(model.isCollapsed(&.{0}));
    try testing.expectEqual(@as(usize, 2), model.root.render_node_count);

    try testing.expect(try model.setCollapsed(&.{0}, false, false));
    try testing.expectEqual(@as(usize, 4), model.root.render_node_count);

    try testing.expect(try model.setCollapsed(&.{0}, true, false));
    try model.expandTo(&.{ 0, 0 });
    try testing.expect(!model.isCollapsed(&.{0}));
    try testing.expectEqual(@as(usize, 4), model.root.render_node_count);
}

test "IndexTreeModel: setCollapsible" {
    const allocator = testing.allocator;
    var model = try Model.init(allocator, "test", -1, .{});
    defer model.deinit();

    try model.splice(&.{0}, 0, &.{.{ .element = 7 }});
    try testing.expect(!model.isCollapsible(&.{0}));
    try testing.expect(try model.setCollapsible(&.{0}, true));
    try testing.expect(model.isCollapsible(&.{0}));
    try testing.expect(try model.setCollapsible(&.{0}, false));
    try testing.expect(!model.isCollapsible(&.{0}));
}

test "IndexTreeModel: collapseByDefault and first/last element" {
    const allocator = testing.allocator;
    var model = try Model.init(allocator, "test", -1, .{ .collapse_by_default = true });
    defer model.deinit();

    const children = [_]Element{.{ .element = 2 }};
    try model.splice(&.{0}, 0, &.{.{ .element = 1, .children = &children }});
    try testing.expect(model.isCollapsed(&.{0}));

    const node = try model.getNode(&.{0});
    try testing.expectEqual(@as(?i32, 2), model.getFirstElementChild(node));
    _ = try model.setCollapsed(&.{0}, false, false);
    try testing.expectEqual(@as(?i32, 2), model.getFirstElementChild(node));
    try testing.expectEqual(@as(?i32, 2), model.getLastElementAncestor(node));
}

const FilterState = struct {
    hidden: i32 = -1,
    recurse: i32 = -2,
    hide_all_children: bool = false,
    fn filter(context: *anyopaque, element: i32, parent: tree.TreeVisibility) tree.TreeVisibility {
        _ = parent;
        const state: *FilterState = @ptrCast(@alignCast(context));
        if (state.hide_all_children and element >= 10) return .hidden;
        if (element == state.hidden) return .hidden;
        if (element == state.recurse) return .recurse;
        return .visible;
    }
};

test "IndexTreeModel: simple filter hides rows" {
    const allocator = testing.allocator;
    var state = FilterState{ .hidden = 1 };
    var model = try Model.init(allocator, "test", -1, .{
        .filter = .{ .context = &state, .filter = FilterState.filter },
    });
    defer model.deinit();

    try model.splice(&.{0}, 0, &.{
        .{ .element = 0 },
        .{ .element = 1 },
        .{ .element = 2 },
    });
    const rendered = try collect(&model, allocator);
    defer allocator.free(rendered);
    try testing.expectEqual(@as(usize, 2), rendered.len);
    try testing.expectEqual(@as(i32, 0), rendered[0].element);
    try testing.expectEqual(@as(i32, 2), rendered[1].element);

    state.hidden = 2;
    try model.refilter();
    const refreshed = try collect(&model, allocator);
    defer allocator.free(refreshed);
    try testing.expectEqual(@as(usize, 2), refreshed.len);
    try testing.expectEqual(@as(i32, 1), refreshed[1].element);
}

test "IndexTreeModel: recursive filter keeps ancestors of visible children" {
    const allocator = testing.allocator;
    var state = FilterState{ .hidden = 10, .recurse = 0 };
    var model = try Model.init(allocator, "test", -1, .{
        .filter = .{ .context = &state, .filter = FilterState.filter },
    });
    defer model.deinit();

    const children = [_]Element{
        .{ .element = 10 },
        .{ .element = 11 },
    };
    try model.splice(&.{0}, 0, &.{.{ .element = 0, .children = &children }});
    const rendered = try collect(&model, allocator);
    defer allocator.free(rendered);
    try testing.expectEqual(@as(usize, 2), rendered.len);
    try testing.expectEqual(@as(i32, 0), rendered[0].element);
    try testing.expectEqual(@as(i32, 11), rendered[1].element);

    state.hide_all_children = true;
    try model.refilter();
    const hidden_all = try collect(&model, allocator);
    defer allocator.free(hidden_all);
    try testing.expectEqual(@as(usize, 0), hidden_all.len);
}

test "IndexTreeModel: collapsed recursive filter still shows its row" {
    const allocator = testing.allocator;
    var state = FilterState{ .hidden = 10, .recurse = 0 };
    var model = try Model.init(allocator, "test", -1, .{
        .filter = .{ .context = &state, .filter = FilterState.filter },
    });
    defer model.deinit();

    const children = [_]Element{
        .{ .element = 10 },
        .{ .element = 11 },
    };
    try model.splice(&.{0}, 0, &.{.{ .element = 0, .children = &children, .collapsed = true }});
    const rendered = try collect(&model, allocator);
    defer allocator.free(rendered);
    try testing.expectEqual(@as(usize, 1), rendered.len);
    try testing.expectEqual(@as(i32, 0), rendered[0].element);
}

const SmartIds = struct {
    fn getId(_: *anyopaque, element: i32) []const u8 {
        return switch (element) {
            0 => "0",
            1 => "1",
            2 => "2",
            3 => "3",
            else => "?",
        };
    }
};

test "IndexTreeModel: smart splice preserves node identity and collapse state" {
    const allocator = testing.allocator;
    var model = try Model.init(allocator, "test", -1, .{});
    defer model.deinit();

    const children1 = [_]Element{.{ .element = 10 }};
    try model.splice(&.{0}, 0, &.{
        .{ .element = 0 },
        .{ .element = 1, .children = &children1 },
        .{ .element = 2 },
    });
    try testing.expect(try model.setCollapsed(&.{1}, true, false));
    const node1 = try model.getNode(&.{1});

    var context: u8 = 0;
    const provider = tree.IdentityProvider(i32){
        .context = @ptrCast(&context),
        .get_id = SmartIds.getId,
    };
    try model.spliceWithOptions(&.{0}, 3, &.{
        .{ .element = 0 },
        .{ .element = 1, .children = &children1 },
        .{ .element = 2 },
    }, .{ .identity_provider = provider, .diff_depth = 1 });

    try testing.expect((try model.getNode(&.{1})) == node1);
    try testing.expect(model.isCollapsed(&.{1}));
    const rendered = try collect(&model, allocator);
    defer allocator.free(rendered);
    try testing.expectEqual(@as(usize, 3), rendered.len);

    try model.spliceWithOptions(&.{0}, 3, &.{
        .{ .element = 0 },
        .{ .element = 1, .children = &children1 },
        .{ .element = 3 },
    }, .{ .identity_provider = provider, .diff_depth = 1 });
    try testing.expect((try model.getNode(&.{1})) == node1);
    try testing.expect(model.isCollapsed(&.{1}));
    const changed = try collect(&model, allocator);
    defer allocator.free(changed);
    try testing.expectEqual(@as(usize, 3), changed.len);
    try testing.expectEqual(@as(i32, 3), changed[2].element);
}

test "IndexTreeModel: explicit expanded element overrides collapseByDefault" {
    const a = testing.allocator;
    var model = try Model.init(a, "test", -1, .{ .collapse_by_default = true });
    defer model.deinit();
    try model.splice(&.{0}, 0, &.{
        .{ .element = 1, .children = &.{.{ .element = 10 }}, .collapsed = false },
        .{ .element = 2, .children = &.{.{ .element = 20 }} },
    });
    try testing.expect(!(try model.getNode(&.{0})).collapsed);
    try testing.expect((try model.getNode(&.{1})).collapsed);
    const rendered = try collect(&model, a);
    defer a.free(rendered);
    try testing.expectEqual(@as(usize, 3), rendered.len);
    try testing.expectEqual(@as(i32, 10), rendered[1].element);
}

const SpliceLog = struct {
    count: usize = 0,
    last_start: usize = 0,
    last_delete: usize = 0,
    last_inserted: usize = 0,
    fn onSplice(data: Model.ListSpliceData, self: *SpliceLog) anyerror!void {
        self.count += 1;
        self.last_start = data.start;
        self.last_delete = data.delete_count;
        self.last_inserted = data.elements.len;
    }
};

test "IndexTreeModel: emits incremental rendered-node splices" {
    const allocator = testing.allocator;
    var model = try Model.init(allocator, "test", -1, .{});
    defer model.deinit();
    var log = SpliceLog{};
    _ = try model.on_did_splice_rendered_nodes.listen(&log, SpliceLog.onSplice);

    const children = [_]Element{ .{ .element = 10 }, .{ .element = 11 } };
    try model.splice(&.{0}, 0, &.{ .{ .element = 0, .children = &children }, .{ .element = 1 } });
    try testing.expectEqual(@as(usize, 1), log.count);
    try testing.expectEqual(@as(usize, 0), log.last_start);
    try testing.expectEqual(@as(usize, 4), log.last_inserted);

    // Collapsing node 0 deletes only its two descendants at index 1.
    try testing.expect(try model.setCollapsed(&.{0}, true, false));
    try testing.expectEqual(@as(usize, 1), log.last_start);
    try testing.expectEqual(@as(usize, 2), log.last_delete);
    try testing.expectEqual(@as(usize, 0), log.last_inserted);

    try testing.expect(try model.setCollapsed(&.{0}, false, false));
    try testing.expectEqual(@as(usize, 2), log.last_inserted);

    // Inserting after the expanded node splices only the new tail row.
    try model.splice(&.{2}, 0, &.{.{ .element = 2 }});
    try testing.expectEqual(@as(usize, 4), log.last_start);
    try testing.expectEqual(@as(usize, 0), log.last_delete);
    try testing.expectEqual(@as(usize, 1), log.last_inserted);
}

test "IndexTreeModel: getLastElementAncestor descends and getFirstElementChild ignores collapse" {
    const allocator = testing.allocator;
    var model = try Model.init(allocator, "test", -1, .{});
    defer model.deinit();
    const deep = [_]Element{.{ .element = 21 }};
    const second = [_]Element{.{ .element = 20, .children = &deep }};
    try model.splice(&.{0}, 0, &.{ .{ .element = 1 }, .{ .element = 2, .children = &second } });
    try testing.expectEqual(@as(?i32, 21), model.getLastElementAncestor(model.root));
    const node = try model.getNode(&.{1});
    _ = try model.setCollapsed(&.{1}, true, false);
    try testing.expectEqual(@as(?i32, 20), model.getFirstElementChild(node));
}

test "IndexTreeModel: filter is not re-invoked by collapse and expand" {
    const allocator = testing.allocator;
    const Counter = struct {
        calls: usize = 0,
        fn filter(context: *anyopaque, _: i32, _: tree.TreeVisibility) tree.TreeVisibility {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.calls += 1;
            return .visible;
        }
    };
    var counter = Counter{};
    var model = try Model.init(allocator, "test", -1, .{ .filter = .{ .context = &counter, .filter = Counter.filter } });
    defer model.deinit();
    const children = [_]Element{ .{ .element = 10 }, .{ .element = 11 } };
    try model.splice(&.{0}, 0, &.{.{ .element = 0, .children = &children }});
    const after_splice = counter.calls;
    _ = try model.setCollapsed(&.{0}, true, false);
    _ = try model.setCollapsed(&.{0}, false, false);
    try model.expandTo(&.{ 0, 1 });
    try testing.expectEqual(after_splice, counter.calls);
}
