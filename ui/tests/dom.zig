const std = @import("std");
const ui = @import("ui");
const MouseEvent = ui.dom.MouseEvent;
const Document = ui.dom.Document;
const Node = ui.dom.Node;

test "Node: clearing children detaches intact subtrees for later insertion" {
    var doc = try Document.init(std.testing.allocator, .{ .cols = 10, .rows = 2 });
    defer doc.deinit();
    const root = try doc.createElement(.div);
    doc.setRoot(root);
    const parent = try root.appendChild(try doc.createElement(.div));
    const branch = try parent.appendChild(try doc.createElement(.div));
    const label = try branch.appendText("original");
    const sibling = try parent.appendChild(try doc.createElement(.span));
    var calls: usize = 0;
    try branch.addEventListener(.{ .context = &calls, .input = struct {
        fn handle(ctx: ?*anyopaque, _: *ui.dom.UiEvent) void {
            const count: *usize = @ptrCast(@alignCast(ctx.?));
            count.* += 1;
        }
    }.handle });

    _ = branch.retain();
    defer branch.release();
    _ = sibling.retain();
    defer sibling.release();
    parent.clearChildren();
    try std.testing.expect(parent.firstChild() == null);
    try std.testing.expect(branch.parent == null and branch.prev == null and branch.next == null);
    try std.testing.expect(sibling.parent == null and sibling.prev == null and sibling.next == null);
    parent.remove();
    _ = try root.appendChild(try doc.createElement(.div));
    _ = try root.insertBefore(branch, root.firstChild());
    try std.testing.expectEqual(label, branch.firstChild().?);
    try std.testing.expectEqual(branch, label.parent.?);
    try std.testing.expectEqualStrings("original", label.textData());
    ui.event.dispatchUiEvent(label, .input);
    try std.testing.expectEqual(@as(usize, 1), calls);
}

test "Node links: insertion cannot outlive the child's document" {
    var first = try Document.init(std.testing.allocator, .{ .cols = 10, .rows = 2 });
    defer first.deinit();
    var other = try Document.init(std.testing.allocator, .{ .cols = 10, .rows = 2 });
    defer other.deinit();
    const parent = try first.createElement(.div);
    const child = try parent.appendText("old");
    const dest = try other.createElement(.div);
    const marker = try dest.appendText("marker");

    try std.testing.expectError(error.WrongDocument, dest.appendChild(child));
    try std.testing.expectError(error.WrongDocument, dest.insertBefore(child, marker));
    try std.testing.expectEqual(child, parent.firstChild().?);
    try std.testing.expectEqual(marker, dest.firstChild().?);
}

test "Node links: append, insert, remove, last child" {
    const allocator = std.testing.allocator;
    var doc = try Document.init(allocator, .{ .cols = 10, .rows = 2 });
    defer doc.deinit();

    const root = try doc.createElement(.div);
    const a = try doc.createText("a");
    const b = try doc.createText("b");
    const c = try doc.createText("c");

    _ = try root.appendChild(a);
    _ = try root.appendChild(c);
    _ = try root.insertBefore(b, c);

    try std.testing.expectEqual(a, root.firstChild().?);
    try std.testing.expectEqual(c, root.lastChild().?);
    try std.testing.expectEqual(b, a.nextSibling().?);
    try std.testing.expectEqual(a, b.previousSibling().?);
    try std.testing.expectEqual(c, b.nextSibling().?);

    const detached = root.removeChild(b);
    defer detached.release();
    try std.testing.expectEqual(c, a.nextSibling().?);
    try std.testing.expectEqual(a, c.previousSibling().?);
    try std.testing.expectEqual(c, root.lastChild().?);
    try std.testing.expect(b.parent == null);

    root.removeChild(c).release();
    try std.testing.expectEqual(a, root.lastChild().?);

    root.removeChild(a).release();
    try std.testing.expect(root.firstChild() == null);
    try std.testing.expect(root.lastChild() == null);
}

test "Node: moving a child reparents it" {
    const allocator = std.testing.allocator;
    var doc = try Document.init(allocator, .{ .cols = 10, .rows = 2 });
    defer doc.deinit();

    const one = try doc.createElement(.div);
    const two = try doc.createElement(.div);
    const child = try doc.createText("x");

    _ = try one.appendChild(child);
    _ = try two.appendChild(child);
    try std.testing.expectEqual(two, child.parent.?);
    try std.testing.expect(one.firstChild() == null);
}

test "Document: removing the focused root clears the fallback before a new root is installed" {
    var doc = try Document.init(std.testing.allocator, .{ .cols = 10, .rows = 2 });
    defer doc.deinit();

    const root = try doc.createElement(.div);
    root.setFocusable(true);
    doc.setRoot(root);
    var press = MouseEvent{ .kind = .down, .button = .left };
    doc.dispatchMouse(root, &press);
    var key = doc.dispatchKey(.enter, .{});
    try std.testing.expectEqual(root, key.target.?);

    root.remove();
    const replacement = try doc.createElement(.div);
    try std.testing.expect(doc.focusedElement() == null);
    try std.testing.expect(doc.focus_start == null);
    try std.testing.expect(doc.activeElement() == null);
    doc.dispatchEvent(&key);
    try std.testing.expect(key.target == null);
    doc.setRoot(replacement);
    try std.testing.expectEqual(replacement, doc.dispatchKey(.enter, .{}).target.?);
}

test "Node: moving a focused subtree keeps focus only within the connected tree" {
    var doc = try Document.init(std.testing.allocator, .{ .cols = 10, .rows = 2 });
    defer doc.deinit();

    const root = try doc.createElement(.div);
    doc.setRoot(root);
    const attached = try root.appendChild(try doc.createElement(.div));
    const detached = try doc.createElement(.div);
    const marker = try detached.appendChild(try doc.createElement(.div));
    const branch = try doc.createElement(.div);
    const control = try branch.appendChild(try doc.createElement(.div));
    control.setFocusable(true);
    const readonly: *const Node = control;

    for ([_]?*Node{ null, marker }) |reference| {
        _ = try root.appendChild(branch);
        var press = MouseEvent{ .kind = .down, .button = .left };
        doc.dispatchMouse(control, &press);
        _ = try attached.appendChild(branch);
        try std.testing.expect(readonly.isFocusable());
        try std.testing.expectEqual(control, doc.focusedElement().?);
        try std.testing.expectEqual(control, doc.focus_start.?);

        _ = try detached.insertBefore(branch, reference);
        try std.testing.expect(!readonly.isFocusable());
        try std.testing.expect(doc.focusedElement() == null);
        try std.testing.expect(doc.focus_start == null);
        try std.testing.expectEqual(root, doc.dispatchKey(.enter, .{}).target.?);
    }
}

test "Document: clear drops the tree and focus but keeps capacity" {
    const allocator = std.testing.allocator;
    var doc = try Document.init(allocator, .{ .cols = 10, .rows = 2 });
    defer doc.deinit();

    const root = try doc.createElement(.div);
    const child = try doc.createElement(.div);
    child.setFocusable(true);
    _ = try root.appendChild(child);
    doc.setRoot(root);
    try std.testing.expect(doc.focus(child));
    try std.testing.expectEqual(child, doc.activeElement().?);

    doc.clear();
    try std.testing.expect(doc.root == null);
    try std.testing.expect(doc.active_element == null);

    const next_root = try doc.createElement(.div);
    doc.setRoot(next_root);
    try std.testing.expectEqual(next_root, doc.root.?);
    try std.testing.expect(doc.activeElement() != null);
}

test "Node: text content and attributes" {
    const allocator = std.testing.allocator;
    var doc = try Document.init(allocator, .{ .cols = 10, .rows = 2 });
    defer doc.deinit();

    const root = try doc.createElement(.div);
    _ = try root.appendChild(try doc.createText("hello "));
    const span = try doc.createElement(.span);
    _ = try span.appendChild(try doc.createText("world"));
    _ = try root.appendChild(span);

    const text = try root.textContentAlloc(allocator);
    defer allocator.free(text);
    try std.testing.expectEqualStrings("hello world", text);

    try root.setAttribute("id", "root");
    try std.testing.expectEqualStrings("root", root.getAttribute("id").?);
    const TestClass = enum(u16) { a };
    try root.addClass(TestClass.a);
    try std.testing.expect(root.hasClass(TestClass.a));
    try root.toggleClass(TestClass.a);
    try std.testing.expect(!root.hasClass(TestClass.a));

    try root.setTextContent("plain");
    const plain = try root.textContentAlloc(allocator);
    defer allocator.free(plain);
    try std.testing.expectEqualStrings("plain", plain);
    try std.testing.expect(!root.firstChild().?.isElement());
}

test "Node: cycle is rejected" {
    const allocator = std.testing.allocator;
    var doc = try Document.init(allocator, .{ .cols = 10, .rows = 2 });
    defer doc.deinit();

    const parent = try doc.createElement(.div);
    const child = try doc.createElement(.div);
    _ = try parent.appendChild(child);
    try std.testing.expectError(error.Cycle, child.appendChild(parent));
}

test "Document: hover target covers the inclusive ancestor chain" {
    const allocator = std.testing.allocator;
    var doc = try Document.init(allocator, .{ .cols = 10, .rows = 2 });
    defer doc.deinit();

    const root = try doc.createElement(.div);
    const parent = try doc.createElement(.div);
    const child = try doc.createElement(.div);
    const sibling = try doc.createElement(.div);
    _ = try root.appendChild(parent);
    _ = try parent.appendChild(child);
    _ = try root.appendChild(sibling);
    doc.setRoot(root);

    try std.testing.expect(doc.setHoverTarget(child));
    try std.testing.expectEqual(child, doc.hoverTarget().?);
    try std.testing.expect(child.isHovered());
    try std.testing.expect(parent.isHovered());
    try std.testing.expect(root.isHovered());
    try std.testing.expect(!sibling.isHovered());

    // Re-setting the same target is a no-op.
    try std.testing.expect(!doc.setHoverTarget(child));

    try std.testing.expect(doc.clearHover());
    try std.testing.expect(doc.hoverTarget() == null);
    try std.testing.expect(!child.isHovered());
    try std.testing.expect(!parent.isHovered());
}

test "Document: detaching the hovered subtree clears the target" {
    const allocator = std.testing.allocator;
    var doc = try Document.init(allocator, .{ .cols = 10, .rows = 2 });
    defer doc.deinit();

    const root = try doc.createElement(.div);
    const parent = try doc.createElement(.div);
    const child = try doc.createElement(.div);
    _ = try root.appendChild(parent);
    _ = try parent.appendChild(child);
    doc.setRoot(root);

    try std.testing.expect(doc.setHoverTarget(child));
    const detached = parent.removeChild(child);
    defer detached.release();
    try std.testing.expect(doc.hoverTarget() == null);
    try std.testing.expect(!child.isHovered());

    // Detaching a sibling leaves the target alone.
    const other = try doc.createElement(.div);
    _ = try root.appendChild(other);
    try std.testing.expect(doc.setHoverTarget(parent));
    root.removeChild(other).release();
    try std.testing.expectEqual(parent, doc.hoverTarget().?);
}

test "Document: clear, removal and root changes drop a detached hover target" {
    const allocator = std.testing.allocator;
    var doc = try Document.init(allocator, .{ .cols = 10, .rows = 2 });
    defer doc.deinit();

    const root = try doc.createElement(.div);
    const parent = try doc.createElement(.div);
    const child = try doc.createElement(.div);
    _ = try root.appendChild(parent);
    _ = try parent.appendChild(child);
    doc.setRoot(root);

    try std.testing.expect(doc.setHoverTarget(child));
    child.remove();
    try std.testing.expect(doc.hoverTarget() == null);

    const next = try doc.createElement(.div);
    _ = try parent.appendChild(next);
    try std.testing.expect(doc.setHoverTarget(next));
    const replacement = try doc.createElement(.div);
    doc.setRoot(replacement);
    try std.testing.expect(doc.hoverTarget() == null);

    _ = try replacement.appendChild(try doc.createText("x"));
    try std.testing.expect(doc.setHoverTarget(replacement));
    doc.clear();
    try std.testing.expect(doc.hoverTarget() == null);
}

test "Document: a detached node keeps its own hover style" {
    const allocator = std.testing.allocator;
    var doc = try Document.init(allocator, .{ .cols = 10, .rows = 2 });
    defer doc.deinit();

    const root = try doc.createElement(.div);
    doc.setRoot(root);
    const first = try doc.createElement(.div);
    try first.setHoverStyle(.{ .background = .{ .r = 1, .g = 2, .b = 3 } });
    try std.testing.expect(first.hoverStyle() != null);
    _ = first.retain();
    defer first.release();
    first.remove();

    const second = try doc.createElement(.div);
    try std.testing.expect(first != second);
    try std.testing.expect(first.hoverStyle() != null);
    try std.testing.expect(second.hoverStyle() == null);
}

test "Document: class styles survive clear and nodes hold integer IDs" {
    const allocator = std.testing.allocator;
    var doc = try Document.init(allocator, .{ .cols = 10, .rows = 2 });
    defer doc.deinit();

    const Class = enum(u16) { panel, selected };
    const base = try doc.registerSheet(.{ .styles = &.{
        .{ .color = .{ .r = 1, .g = 2, .b = 3 } },
        .{ .bold = true },
    } });
    try std.testing.expectEqual(@as(u16, 0), base);

    const root = try doc.createElement(.div);
    doc.setRoot(root);
    const child = try doc.createElement(.div);
    try child.setClasses(&.{ Class.panel, Class.selected });
    _ = try root.appendChild(child);
    try std.testing.expect(child.hasClass(Class.panel));
    try std.testing.expectEqual(@as(usize, 2), child.classList().len);

    doc.clear();
    // The stylesheet is document state, like a webpage's stylesheet.
    try std.testing.expect(doc.classStyle(@backingInt(Class.selected)) != null);
    try std.testing.expectEqual(@as(?bool, true), doc.classStyle(@backingInt(Class.selected)).?.bold);

    const next = try doc.createElement(.div);
    doc.setRoot(next);
    try next.addClass(Class.selected);
    try std.testing.expect(next.hasClass(Class.selected));
    next.removeClass(Class.selected);
    try std.testing.expect(!next.hasClass(Class.selected));
}

test "Document: an img element stores replaced content and falls back to alt text" {
    const allocator = std.testing.allocator;
    var doc = try Document.init(allocator, .{ .cols = 10, .rows = 2 });
    defer doc.deinit();

    // HTML's initial display for `img` is inline; the replacement box is
    // atomic in the inline flow.
    try std.testing.expectEqual(ui.style.Display.inline_, ui.dom.defaultDisplay(.img));

    const img = try doc.createElement(.img);
    const root = try doc.createElement(.div);
    doc.setRoot(root);
    _ = try root.appendChild(img);
    try img.setAttribute("alt", "logo");

    // No payload: the element is not replaced and paints its alt text.
    try std.testing.expectEqualStrings("logo", img.altText());
    try std.testing.expect(img.imageContent() == null);

    try img.setImage(.{ .image_id = 7, .width = 4, .height = 2 });
    const image = img.imageContent().?;
    try std.testing.expectEqual(@as(u32, 7), image.image_id);
    try std.testing.expectEqual(@as(usize, 4), image.width);
    try std.testing.expectEqual(@as(usize, 2), image.height);

    // A payload the terminal cannot paint is treated like a failed load.
    try img.setImage(.{ .image_id = 0, .width = 4, .height = 2 });
    try std.testing.expect(img.imageContent() == null);
    try img.setAttribute("alt", "other");
    try std.testing.expectEqualStrings("other", img.altText());

    try img.setImage(null);
    try std.testing.expect(img.imageContent() == null);
}

test "Node: independent owners release a detached descendant and its payload" {
    var memory: std.heap.DebugAllocator(.{ .enable_memory_limit = true, .stack_trace_frames = 0 }) = .init;
    defer std.debug.assert(memory.deinit() == .ok);
    var doc = try Document.init(memory.allocator(), .{ .cols = 8, .rows = 2 });
    defer doc.deinit();
    const root = try doc.createElement(.div);
    doc.setRoot(root);
    const branch = try root.appendChild(try doc.createElement(.div));
    const item = try branch.appendChild(try doc.createElement(.span));
    const label = try item.appendText("kept");
    const one = item.retain();
    const two = item.retain();

    branch.remove();
    try std.testing.expectEqual(@as(usize, 3), doc.liveNodeCount());
    try std.testing.expect(item.parent == null);
    try std.testing.expectEqual(item, label.parent.?);
    one.release();
    try std.testing.expectEqualStrings("kept", two.firstChild().?.textData());
    _ = try root.appendChild(two);
    two.release();
    try std.testing.expectEqual(item, root.firstChild().?);
    root.clearChildren();
    try std.testing.expectEqual(@as(usize, 1), doc.liveNodeCount());

    // Warm one transient iteration so initial pool slabs are allocated before
    // checking steady-state memory reuse.
    {
        const row = try root.appendChild(try doc.createElement(.div));
        try row.setAttribute("role", "row");
        _ = try row.appendText("transient");
        root.clearChildren();
    }

    const baseline = memory.total_requested_bytes;
    for (0..1000) |_| {
        const row = try root.appendChild(try doc.createElement(.div));
        try row.setAttribute("role", "row");
        _ = try row.appendText("transient");
        root.clearChildren();
    }
    try std.testing.expectEqual(baseline, memory.total_requested_bytes);
    try std.testing.expectEqual(@as(usize, 1), doc.liveNodeCount());
}

test "Node: input listener removes its target before change dispatch" {
    var doc = try Document.init(std.testing.allocator, .{ .cols = 8, .rows = 2 });
    defer doc.deinit();
    const root = try doc.createElement(.div);
    doc.setRoot(root);
    const target = try root.appendChild(try doc.createElement(.input));
    var saw_change = false;
    try target.addEventListener(.{
        .context = &saw_change,
        .input = struct {
            fn remove(_: ?*anyopaque, e: *ui.dom.UiEvent) void {
                e.target.?.remove();
            }
        }.remove,
        .change = struct {
            fn change(ctx: ?*anyopaque, e: *ui.dom.UiEvent) void {
                const result: *bool = @ptrCast(@alignCast(ctx.?));
                result.* = e.target.?.parent == null;
            }
        }.change,
    });
    ui.event.dispatchInputChange(target);
    try std.testing.expect(saw_change);
    try std.testing.expectEqual(@as(usize, 1), doc.liveNodeCount());
}

test "Node: compact struct sizes stay bounded" {
    try std.testing.expectEqual(@as(usize, 32), @sizeOf(Node));
    try std.testing.expectEqual(@as(usize, 56), @sizeOf(ui.dom.ElementNode));
    try std.testing.expectEqual(@as(usize, 56), @sizeOf(ui.dom.TextNode));
}

test "Node: SSO, pooled and heap text storage with repeated updates and self-aliasing" {
    var memory: std.heap.DebugAllocator(.{ .enable_memory_limit = true, .stack_trace_frames = 0 }) = .init;
    defer std.debug.assert(memory.deinit() == .ok);
    var doc = try Document.init(memory.allocator(), .{ .cols = 10, .rows = 2 });
    defer doc.deinit();

    const root = try doc.createElement(.div);
    doc.setRoot(root);
    const node = try root.appendText("hello world");
    try std.testing.expectEqual(ui.dom.TextStorage.inline_buf, node.textStorage());
    try std.testing.expectEqualStrings("hello world", node.textData());

    // Self-aliasing slice inside inline_buf.
    try node.setTextContent(node.textData()[6..]);
    try std.testing.expectEqualStrings("world", node.textData());

    // Grow into pooled buckets (32, 64, 128, 256, 512) and heap (> 512).
    const s24_buf: [24]u8 = @splat('z');
    try node.setTextContent(&s24_buf);
    try std.testing.expectEqual(ui.dom.TextStorage.pool_32, node.textStorage());
    try std.testing.expectEqualStrings(&s24_buf, node.textData());

    const s60_buf: [60]u8 = @splat('a');
    const s60 = &s60_buf;
    try node.setTextContent(s60);
    try std.testing.expectEqual(ui.dom.TextStorage.pool_64, node.textStorage());
    try std.testing.expectEqualStrings(s60, node.textData());

    // Self-aliasing shrink from pool_64 back to SSO inline_buf.
    try node.setTextContent(node.textData()[0..10]);
    try std.testing.expectEqual(ui.dom.TextStorage.inline_buf, node.textStorage());
    const s10_buf: [10]u8 = @splat('a');
    try std.testing.expectEqualStrings(&s10_buf, node.textData());

    const s200_buf: [200]u8 = @splat('b');
    const s200 = &s200_buf;
    try node.setTextContent(s200);
    try std.testing.expectEqual(ui.dom.TextStorage.pool_256, node.textStorage());

    const s700_buf: [700]u8 = @splat('c');
    const s700 = &s700_buf;
    try node.setTextContent(s700);
    try std.testing.expectEqual(ui.dom.TextStorage.heap, node.textStorage());
    try std.testing.expectEqualStrings(s700, node.textData());

    // Self-aliasing shrink from heap to pool_512.
    try node.setTextContent(node.textData()[0..400]);
    try std.testing.expectEqual(ui.dom.TextStorage.pool_512, node.textStorage());
    try std.testing.expectEqual(@as(usize, 0), doc.heap_text_count);

    // Repeated text and attribute updates must not leak memory.
    try node.setTextContent("warm");
    try root.setAttribute("data-k", "initial");
    const baseline = memory.total_requested_bytes;
    for (0..200) |i| {
        if (i % 2 == 0) {
            try node.setTextContent("short");
            try root.setAttribute("data-k", "val-a");
        } else {
            try node.setTextContent("medium-length-pooled-text-entry-0123456789");
            try root.setAttribute("data-k", "val-bbbbbbbbbbbb");
        }
    }
    try node.setTextContent("warm");
    try root.setAttribute("data-k", "initial");
    try std.testing.expectEqual(baseline, memory.total_requested_bytes);

    // Clear with live heap text and rare data.
    try node.setTextContent(s700);
    try std.testing.expectEqual(@as(usize, 1), doc.heap_text_count);
    doc.clear();
    try std.testing.expectEqual(@as(usize, 0), doc.liveNodeCount());
    try std.testing.expectEqual(@as(usize, 0), doc.heap_text_count);
}

test "Node: inline classes spill to rare storage past 4 and return on shrink" {
    var doc = try Document.init(std.testing.allocator, .{ .cols = 10, .rows = 2 });
    defer doc.deinit();
    const el = try doc.createElement(.div);
    defer el.remove();

    try el.setClasses(&.{ 1, 2, 3, 4 });
    try std.testing.expect(!el.hasRareData());
    try std.testing.expectEqualSlices(u16, &.{ 1, 2, 3, 4 }, el.classList());

    try el.addClass(5);
    try std.testing.expect(el.hasRareData());
    try std.testing.expectEqualSlices(u16, &.{ 1, 2, 3, 4, 5 }, el.classList());

    el.removeClass(3);
    try std.testing.expectEqualSlices(u16, &.{ 1, 2, 4, 5 }, el.classList());
    try std.testing.expect(el.classCount() == 4);

    try el.addClass(6);
    try std.testing.expectEqualSlices(u16, &.{ 1, 2, 4, 5, 6 }, el.classList());
    try el.setClasses(&.{ 9, 10 });
    try std.testing.expectEqualSlices(u16, &.{ 9, 10 }, el.classList());
    try std.testing.expect(el.classCount() == 2);
}

test "Node: tab_index stays inline for small values and spills to rare for large values" {
    var doc = try Document.init(std.testing.allocator, .{ .cols = 10, .rows = 2 });
    defer doc.deinit();
    const el = try doc.createElement(.div);
    defer el.remove();

    try std.testing.expectEqual(@as(i32, 0), el.tabIndex());
    try el.setTabIndex(-1);
    try std.testing.expect(!el.hasRareData());
    try std.testing.expectEqual(@as(i32, -1), el.tabIndex());

    try el.setTabIndex(42);
    try std.testing.expect(!el.hasRareData());
    try std.testing.expectEqual(@as(i32, 42), el.tabIndex());

    try el.setTabIndex(500);
    try std.testing.expect(el.hasRareData());
    try std.testing.expectEqual(@as(i32, 500), el.tabIndex());

    try el.setTabIndex(-200);
    try std.testing.expectEqual(@as(i32, -200), el.tabIndex());

    try el.setTabIndex(0);
    try std.testing.expectEqual(@as(i32, 0), el.tabIndex());
}

test "Node: deep detached subtree collection is iterative and leak-free" {
    var doc = try Document.init(std.testing.allocator, .{ .cols = 10, .rows = 2 });
    defer doc.deinit();
    const root = try doc.createElement(.div);
    doc.setRoot(root);

    var parent = root;
    for (0..5000) |_| {
        const child = try doc.createElement(.div);
        _ = try parent.appendChild(child);
        parent = child;
    }
    try std.testing.expectEqual(@as(usize, 5001), doc.liveNodeCount());
    root.firstChild().?.remove();
    try std.testing.expectEqual(@as(usize, 1), doc.liveNodeCount());
}

test "Node: setStyleField syncs style, mask, display and visibility" {
    var doc = try Document.init(std.testing.allocator, .{ .cols = 10, .rows = 2 });
    defer doc.deinit();
    const root = try doc.createElement(.div);
    doc.setRoot(root);
    const el = try root.appendChild(try doc.createElement(.div));

    try std.testing.expectEqual(ui.dom.StyleStorage.none, el.styleStorage());
    // Paint-only inline style with no classes stays inline with zero pool allocation.
    try el.setStyle(.{ .color = .{ .r = 10, .g = 20, .b = 30 }, .bold = true });
    try std.testing.expectEqual(ui.dom.StyleStorage.inline_paint, el.styleStorage());
    try std.testing.expectEqual(ui.Color{ .r = 10, .g = 20, .b = 30 }, el.style().color.?);
    try std.testing.expectEqual(@as(?bool, true), el.style().bold);

    // Adding a class spills inline paint into paint_decl_pool while preserving values.
    try el.addClass(1);
    try std.testing.expectEqual(ui.dom.StyleStorage.pooled_paint, el.styleStorage());
    try std.testing.expectEqual(ui.Color{ .r = 10, .g = 20, .b = 30 }, el.style().color.?);
    try std.testing.expectEqual(@as(?bool, true), el.style().bold);
    try el.setStyle(.{});
    try std.testing.expectEqual(ui.dom.StyleStorage.none, el.styleStorage());

    try el.setStyleField(.display, .flex);
    try std.testing.expectEqual(ui.dom.StyleStorage.full_style, el.styleStorage());
    try std.testing.expectEqual(ui.style.Display.flex, el.declaredDisplay());
    try std.testing.expect(el.styleMask().display);

    try el.setStyleField(.visibility, .hidden);
    try std.testing.expectEqual(ui.style.Visibility.hidden, el.computedVisibility());

    try el.setStyleField(.display, null);
    try el.setStyleField(.visibility, null);
    try std.testing.expectEqual(ui.dom.StyleStorage.none, el.styleStorage());
    try std.testing.expect(el.styleMask().isEmpty());
    try std.testing.expectEqual(ui.style.Display.block, el.declaredDisplay());
    try std.testing.expectEqual(ui.style.Visibility.visible, el.computedVisibility());
}

test "Document: hover chain stays accurate across reparenting, detached insert, clearChildren and recycling" {
    var doc = try Document.init(std.testing.allocator, .{ .cols = 10, .rows = 4 });
    defer doc.deinit();

    const root = try doc.createElement(.div);
    const branch_a = try doc.createElement(.div);
    const branch_b = try doc.createElement(.div);
    const leaf_a = try doc.createElement(.div);
    const leaf_b = try doc.createElement(.div);
    _ = try branch_a.appendChild(leaf_a);
    _ = try branch_b.appendChild(leaf_b);
    _ = try root.appendChild(branch_a);
    _ = try root.appendChild(branch_b);
    doc.setRoot(root);

    // Switching hover across disjoint branches clears old branch and marks new branch.
    try std.testing.expect(doc.setHoverTarget(leaf_a));
    try std.testing.expect(leaf_a.isHovered() and branch_a.isHovered() and root.isHovered());
    try std.testing.expect(!branch_b.isHovered() and !leaf_b.isHovered());

    try std.testing.expect(doc.setHoverTarget(leaf_b));
    try std.testing.expect(!leaf_a.isHovered() and !branch_a.isHovered());
    try std.testing.expect(leaf_b.isHovered() and branch_b.isHovered() and root.isHovered());

    // Reparenting a hovered node via appendChild/insertBefore clears hover cleanly.
    _ = try branch_a.appendChild(leaf_b);
    try std.testing.expect(doc.hoverTarget() == null);
    try std.testing.expect(!leaf_b.isHovered() and !branch_b.isHovered() and !branch_a.isHovered() and !root.isHovered());

    // Setting hover on a detached node and then inserting it propagates hover to new ancestors.
    const detached = try doc.createElement(.div);
    try std.testing.expect(doc.setHoverTarget(detached));
    try std.testing.expect(detached.isHovered());
    try std.testing.expect(!branch_b.isHovered());
    _ = try branch_b.appendChild(detached);
    try std.testing.expect(detached.isHovered());
    try std.testing.expect(branch_b.isHovered());
    try std.testing.expect(root.isHovered());

    // clearChildren on the hover target itself preserves hover on the target and its ancestors.
    _ = try detached.appendChild(try doc.createElement(.span));
    detached.clearChildren();
    try std.testing.expectEqual(detached, doc.hoverTarget().?);
    try std.testing.expect(detached.isHovered() and branch_b.isHovered() and root.isHovered());

    // clearChildren on an ancestor of the hover target clears hover and all flags.
    branch_b.clearChildren();
    try std.testing.expect(doc.hoverTarget() == null);
    try std.testing.expect(!branch_b.isHovered() and !root.isHovered());

    // HoverStyle set -> clear -> set, and slab recycling yields clean flags.
    try leaf_a.setHoverStyle(.{ .bold = true });
    try std.testing.expect(leaf_a.hoverStyle() != null);
    try leaf_a.setHoverStyle(null);
    try std.testing.expect(leaf_a.hoverStyle() == null);
    try leaf_a.setHoverStyle(.{ .italic = true });
    try std.testing.expect(doc.setHoverTarget(leaf_a));
    leaf_a.remove();
    try std.testing.expect(doc.hoverTarget() == null);
    try std.testing.expect(!branch_a.isHovered() and !root.isHovered());

    const recycled = try doc.createElement(.div);
    defer recycled.remove();
    try std.testing.expect(!recycled.isHovered());
    try std.testing.expect(!recycled.hasListeners());
    try std.testing.expect(recycled.hoverStyle() == null);
}

test "Node: isCheckbox is false for non-input elements with rare data" {
    var doc = try Document.init(std.testing.allocator, .{ .cols = 10, .rows = 2 });
    defer doc.deinit();

    const root = try doc.createElement(.div);
    doc.setRoot(root);
    const div = try root.appendChild(try doc.createElement(.div));
    try div.setAttribute("type", "checkbox");
    try div.setHoverStyle(.{ .bold = true });
    try std.testing.expect(!div.isCheckbox());

    const input = try root.appendChild(try doc.createElement(.input));
    try input.setAttribute("type", "checkbox");
    try std.testing.expect(input.isCheckbox());
}

test "DOM: attribute lookup returns first and all attached element matches" {
    const allocator = std.testing.allocator;
    var doc = try Document.init(allocator, .{ .cols = 10, .rows = 2 });
    defer doc.deinit();

    const root = try doc.createElement(.div);
    const first = try doc.createElement(.div);
    const text = try doc.createText("value");
    const second = try doc.createElement(.span);
    const other = try doc.createElement(.span);
    _ = try first.appendChild(text);
    _ = try root.appendChild(first);
    _ = try root.appendChild(second);
    _ = try root.appendChild(other);
    doc.setRoot(root);
    try first.setAttribute("data-role", "item");
    try second.setAttribute("data-role", "item");
    try other.setAttribute("data-role", "other");

    try std.testing.expect(first.hasAttribute("data-role"));
    try std.testing.expect(!text.hasAttribute("data-role"));
    try std.testing.expectEqual(first, doc.findByAttribute("data-role", "item").?);
    try std.testing.expect(doc.findByAttribute("data-role", "missing") == null);

    const items = try doc.findAllByAttribute(allocator, "data-role", "item");
    defer allocator.free(items);
    try std.testing.expectEqual(@as(usize, 2), items.len);
    try std.testing.expectEqual(first, items[0]);
    try std.testing.expectEqual(second, items[1]);

    const all = try doc.findAllWithAttribute(allocator, "data-role");
    defer allocator.free(all);
    try std.testing.expectEqual(@as(usize, 3), all.len);
    try std.testing.expectEqualStrings("item", all[0].value);
    try std.testing.expectEqual(other, all[2].node);

    // Detached nodes are not part of the document lookup.
    const detached = try doc.createElement(.div);
    try detached.setAttribute("data-role", "item");
    try std.testing.expectEqual(first, doc.findByAttribute("data-role", "item").?);
    detached.remove();
}

test "DOM: setTestId is disabled by default and allocation-free when disabled" {
    const allocator = std.testing.allocator;
    var doc = try Document.init(allocator, .{ .cols = 10, .rows = 2 });
    defer doc.deinit();

    const root = try doc.createElement(.div);
    doc.setRoot(root);
    try std.testing.expect(!doc.testIdsEnabled());
    try root.setTestId("editor");
    try std.testing.expect(!root.hasRareData());
    try std.testing.expect(root.getAttribute("data-testid") == null);
    try std.testing.expect(root.getTestId() == null);
    try std.testing.expect(doc.findByTestId("editor") == null);
    const none = try doc.findAllByTestId(allocator, "editor");
    defer allocator.free(none);
    try std.testing.expectEqual(@as(usize, 0), none.len);
}

test "DOM: setTestId stores data-testid, clears, skips unchanged and duplicate lookup works" {
    const allocator = std.testing.allocator;
    var doc = try Document.init(allocator, .{ .cols = 10, .rows = 2, .test_ids = true });
    defer doc.deinit();

    const root = try doc.createElement(.div);
    const first = try doc.createElement(.div);
    const second = try doc.createElement(.div);
    _ = try root.appendChild(first);
    _ = try root.appendChild(second);
    doc.setRoot(root);
    try std.testing.expect(doc.testIdsEnabled());

    try first.setTestId("picker");
    try second.setTestId("picker");
    try std.testing.expectEqualStrings("picker", first.getTestId().?);
    try std.testing.expectEqualStrings("picker", first.getAttribute("data-testid").?);
    try std.testing.expectEqual(first, doc.findByTestId("picker").?);

    const items = try doc.findAllByTestId(allocator, "picker");
    defer allocator.free(items);
    try std.testing.expectEqual(@as(usize, 2), items.len);
    try std.testing.expectEqual(first, items[0]);
    try std.testing.expectEqual(second, items[1]);

    try first.setTestId("editor");
    try std.testing.expectEqualStrings("editor", first.getTestId().?);
    try first.setTestId(null);
    try std.testing.expect(first.getTestId() == null);
    try std.testing.expect(!first.hasAttribute("data-testid"));

    const text = try first.appendChild(try doc.createText("text"));
    try text.setTestId("ignored");
    try std.testing.expect(text.getTestId() == null);
    try std.testing.expect(!text.hasAttribute("data-testid"));
}
