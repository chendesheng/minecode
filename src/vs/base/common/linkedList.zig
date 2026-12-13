// Port of `src/vs/base/common/linkedList.ts`.
//
// Zig adaptation: nodes are explicitly owned by the list and freed with the
// caller's allocator when removed or when the list is cleared/deinitialized.
// `push` and `unshift` return the `*Node` handle directly (instead of a JS
// closure) so callers can unlink in O(1) via `remove(allocator, node)` without
// allocating a closure object.
const std = @import("std");
const Allocator = std.mem.Allocator;

pub fn LinkedList(comptime E: type) type {
    return struct {
        const Self = @This();

        pub const Node = struct {
            element: E,
            next: ?*Node = null,
            prev: ?*Node = null,
        };

        pub const Iterator = struct {
            current: ?*Node,

            pub fn next(self: *Iterator) ?E {
                const node = self.current orelse return null;
                self.current = node.next;
                return node.element;
            }

            pub fn nextPtr(self: *Iterator) ?*E {
                const node = self.current orelse return null;
                self.current = node.next;
                return &node.element;
            }

            pub fn nextNode(self: *Iterator) ?*Node {
                const node = self.current orelse return null;
                self.current = node.next;
                return node;
            }
        };

        pub const ReverseIterator = struct {
            current: ?*Node,

            pub fn next(self: *ReverseIterator) ?E {
                const node = self.current orelse return null;
                self.current = node.prev;
                return node.element;
            }

            pub fn nextPtr(self: *ReverseIterator) ?*E {
                const node = self.current orelse return null;
                self.current = node.prev;
                return &node.element;
            }

            pub fn nextNode(self: *ReverseIterator) ?*Node {
                const node = self.current orelse return null;
                self.current = node.prev;
                return node;
            }
        };

        first: ?*Node = null,
        last: ?*Node = null,
        len: usize = 0,

        pub const empty: Self = .{};

        pub fn size(self: *const Self) usize {
            return self.len;
        }

        pub fn isEmpty(self: *const Self) bool {
            return self.first == null;
        }

        pub fn clear(self: *Self, allocator: Allocator) void {
            var node = self.first;
            while (node) |current| {
                const next = current.next;
                allocator.destroy(current);
                node = next;
            }
            self.first = null;
            self.last = null;
            self.len = 0;
        }

        pub fn deinit(self: *Self, allocator: Allocator) void {
            self.clear(allocator);
        }

        pub fn unshift(self: *Self, allocator: Allocator, element: E) !*Node {
            return self.insert(allocator, element, false);
        }

        pub fn push(self: *Self, allocator: Allocator, element: E) !*Node {
            return self.insert(allocator, element, true);
        }

        fn insert(self: *Self, allocator: Allocator, element: E, at_the_end: bool) !*Node {
            const new_node = try allocator.create(Node);
            new_node.* = .{ .element = element };
            if (self.first == null) {
                self.first = new_node;
                self.last = new_node;
            } else if (at_the_end) {
                const old_last = self.last.?;
                self.last = new_node;
                new_node.prev = old_last;
                old_last.next = new_node;
            } else {
                const old_first = self.first.?;
                self.first = new_node;
                new_node.next = old_first;
                old_first.prev = new_node;
            }
            self.len += 1;
            return new_node;
        }

        pub fn shift(self: *Self, allocator: Allocator) ?E {
            const head = self.first orelse return null;
            const res = head.element;
            self.remove(allocator, head);
            return res;
        }

        pub fn pop(self: *Self, allocator: Allocator) ?E {
            const tail = self.last orelse return null;
            const res = tail.element;
            self.remove(allocator, tail);
            return res;
        }

        pub fn peek(self: *const Self) ?E {
            const tail = self.last orelse return null;
            return tail.element;
        }

        pub fn peekFirst(self: *const Self) ?E {
            const head = self.first orelse return null;
            return head.element;
        }

        pub fn remove(self: *Self, allocator: Allocator, node: *Node) void {
            if (node.prev != null and node.next != null) {
                const anchor = node.prev.?;
                anchor.next = node.next;
                node.next.?.prev = anchor;
            } else if (node.prev == null and node.next == null) {
                self.first = null;
                self.last = null;
            } else if (node.next == null) {
                self.last = node.prev;
                self.last.?.next = null;
            } else if (node.prev == null) {
                self.first = node.next;
                self.first.?.prev = null;
            }
            self.len -= 1;
            allocator.destroy(node);
        }

        pub fn iterator(self: *const Self) Iterator {
            return .{ .current = self.first };
        }

        pub fn reverseIterator(self: *const Self) ReverseIterator {
            return .{ .current = self.last };
        }
    };
}
