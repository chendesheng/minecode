// Port of `src/vs/workbench/contrib/preferences/browser/tocTree.ts`.
// A terminal row represents one visible group of the upstream object tree.
// Counts come from the full tree of settings matching the target and query.
const std = @import("std");
const Element = @import("settingsTreeModels.zig").SettingsTreeElement;

pub const TOCTree = struct {
    allocator: std.mem.Allocator,
    rows: std.ArrayList(Row) = .empty,
    expansion: std.StringHashMap(bool),
    selected: ?[]const u8 = null,
    scroll: usize = 0,
    expand_by_default: bool = false,

    pub const Row = struct {
        group: *const Element,
        depth: usize,
        collapsible: bool,
        expanded: bool,
    };

    pub fn init(allocator: std.mem.Allocator) TOCTree {
        return .{ .allocator = allocator, .expansion = std.StringHashMap(bool).init(allocator) };
    }

    pub fn deinit(self: *TOCTree) void {
        self.clearExpansion();
        self.expansion.deinit();
        if (self.selected) |id| self.allocator.free(id);
        self.rows.deinit(self.allocator);
    }

    fn clearExpansion(self: *TOCTree) void {
        var it = self.expansion.keyIterator();
        while (it.next()) |key| self.allocator.free(key.*);
        self.expansion.clearRetainingCapacity();
    }

    pub fn resetSearch(self: *TOCTree, searching: bool) void {
        self.clearExpansion();
        self.expand_by_default = searching;
        self.clearSelection();
        self.scroll = 0;
    }

    pub fn clearSelection(self: *TOCTree) void {
        if (self.selected) |id| self.allocator.free(id);
        self.selected = null;
    }

    pub fn select(self: *TOCTree, id: []const u8) !void {
        if (self.isSelected(id)) return;
        const copy = try self.allocator.dupe(u8, id);
        if (self.selected) |old| self.allocator.free(old);
        self.selected = copy;
    }

    pub fn isSelected(self: *const TOCTree, id: []const u8) bool {
        return std.mem.eql(u8, self.selected orelse return false, id);
    }

    pub fn toggle(self: *TOCTree, row: Row) !void {
        if (!row.collapsible) return;
        if (self.expansion.getPtr(row.group.id)) |expanded| {
            expanded.* = !expanded.*;
        } else {
            const key = try self.allocator.dupe(u8, row.group.id);
            errdefer self.allocator.free(key);
            try self.expansion.put(key, !row.expanded);
        }
    }

    pub fn refresh(self: *TOCTree, root: *const Element) !void {
        self.rows.clearRetainingCapacity();
        try self.appendGroups(root, 0);
    }

    fn appendGroups(self: *TOCTree, parent: *const Element, depth: usize) !void {
        for (parent.children) |group| {
            if (group.kind != .group or group.count == 0) continue;
            const collapsible = for (group.children) |child| {
                if (child.kind == .group) break true;
            } else false;
            const expanded = collapsible and (self.expansion.get(group.id) orelse self.expand_by_default);
            try self.rows.append(self.allocator, .{ .group = group, .depth = depth, .collapsible = collapsible, .expanded = expanded });
            if (expanded) try self.appendGroups(group, depth + 1);
        }
    }
};
