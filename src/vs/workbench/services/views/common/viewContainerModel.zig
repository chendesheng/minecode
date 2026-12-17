// Port of the portable state in
// `src/vs/workbench/services/views/common/viewContainerModel.ts`.
//
// The workbench supplies the workspace storage location for these view states.

const std = @import("std");
const contextkey = @import("../../../../platform/contextkey/common/contextkey.zig");
const SignalSubscription = @import("../../../../base/common/event.zig").SignalSubscription;
const support_sort = @import("../../../../../support/sort.zig");
const Allocator = std.mem.Allocator;
const Emitter = @import("../../../../base/common/event.zig").Emitter;

pub const ViewDescriptor = @import("../../../common/views.zig").ViewDescriptor;

pub const ViewState = struct {
    id: []const u8,
    container: []const u8,
    visible: bool,
    collapsed: bool,
    order: usize,
    size: ?f64 = null,
};

/// Workspace view visibility, order, collapsed state and stored size. The
/// terminal file adapter uses the existing views.state.json representation.
pub const ViewDescriptorsState = struct {
    const storage = @import("../../../../platform/storage/common/storage.zig");
    const WorkspaceFolder = @import("../../../../platform/workspace/common/workspace.zig").WorkspaceFolder;

    allocator: Allocator,
    io: std.Io,
    root: []const u8,

    pub fn init(allocator: Allocator, io: std.Io, profile: []const u8) !ViewDescriptorsState {
        return .{ .allocator = allocator, .io = io, .root = try std.fs.path.join(allocator, &.{ profile, "User", "workspaceStorage" }) };
    }

    pub fn deinit(self: ViewDescriptorsState) void {
        self.allocator.free(self.root);
    }

    pub fn restore(self: ViewDescriptorsState, folders: []const WorkspaceFolder, models: []const ?*ViewContainerModel) !void {
        const path = try storage.workspaceFolderStatePath(self.allocator, self.root, folders, "views.state.json");
        defer self.allocator.free(path);
        const saved = (storage.readStateFile([]ViewState, self.allocator, self.io, path) catch return) orelse return;
        defer saved.deinit();
        for (models) |entry| if (entry) |model| model.restoreState(saved.value);
    }

    pub fn save(self: ViewDescriptorsState, folders: []const WorkspaceFolder, models: []const ?*ViewContainerModel) !void {
        const path = try storage.workspaceFolderStatePath(self.allocator, self.root, folders, "views.state.json");
        defer self.allocator.free(path);
        var states: std.ArrayList(ViewState) = .empty;
        defer states.deinit(self.allocator);
        for (models) |entry| {
            const model = entry orelse continue;
            for (model.views.items) |view| {
                if (!view.in_container) continue;
                try states.append(self.allocator, .{ .id = view.id, .container = model.container.id, .visible = view.visible, .collapsed = view.collapsed, .order = view.order, .size = view.size });
            }
        }
        try storage.writeStateFile(self.allocator, self.io, path, states.items);
    }
};

pub const ViewContainer = struct {
    id: []const u8,
    title: []const u8,
    icon: []const u8,
};

pub const ViewContainerModel = struct {
    pub const ActiveChange = struct {
        added: []const ViewDescriptor = &.{},
        removed: []const ViewDescriptor = &.{},
    };

    allocator: Allocator,
    container: ViewContainer,
    views: std.ArrayList(ViewDescriptor),
    active_view: ?[]const u8 = null,
    context: ?contextkey.IContext = null,
    context_listener: ?SignalSubscription = null,
    conditions: std.StringHashMapUnmanaged([]const []const u8) = .empty,
    // The terminal model owns the collapsed flag that upstream ViewPane
    // otherwise keeps in its DOM-backed Pane. Notify the mounted container
    // at mutation time, not on a later layout/render pass.
    on_did_change_active_view_descriptors: Emitter(ActiveChange),
    on_did_add_visible_view_descriptors: Emitter(void),
    on_did_remove_visible_view_descriptors: Emitter(void),
    on_did_move_visible_view_descriptors: Emitter(void),
    on_did_change_collapsed: Emitter(void),
    on_did_restore_state: Emitter(void),

    pub fn init(allocator: Allocator, container: ViewContainer) ViewContainerModel {
        return .{
            .allocator = allocator,
            .container = container,
            .views = .empty,
            .on_did_change_active_view_descriptors = .init(allocator),
            .on_did_add_visible_view_descriptors = .init(allocator),
            .on_did_remove_visible_view_descriptors = .init(allocator),
            .on_did_move_visible_view_descriptors = .init(allocator),
            .on_did_change_collapsed = .init(allocator),
            .on_did_restore_state = .init(allocator),
        };
    }

    pub fn deinit(self: *ViewContainerModel) void {
        if (self.context_listener) |listener| listener.dispose();
        var conditions = self.conditions.valueIterator();
        while (conditions.next()) |keys| self.allocator.free(keys.*);
        self.conditions.deinit(self.allocator);
        self.on_did_change_active_view_descriptors.deinit();
        self.on_did_add_visible_view_descriptors.deinit();
        self.on_did_remove_visible_view_descriptors.deinit();
        self.on_did_move_visible_view_descriptors.deinit();
        self.on_did_change_collapsed.deinit();
        self.on_did_restore_state.deinit();
        self.views.deinit(self.allocator);
    }

    fn descriptorActive(view: ViewDescriptor) bool {
        return view.in_container and view.available;
    }

    pub fn hasActiveViewDescriptors(self: *const ViewContainerModel) bool {
        for (self.views.items) |view| if (descriptorActive(view)) return true;
        return false;
    }

    fn descriptorVisible(view: ViewDescriptor) bool {
        return descriptorActive(view) and view.visible;
    }

    // Removal is broadcast before the active set changes are announced.
    // An activation listener may show or hide the view synchronously.
    fn descriptorChanged(self: *ViewContainerModel, previous: ?ViewDescriptor, current: ?ViewDescriptor) void {
        const was_active = if (previous) |view| descriptorActive(view) else false;
        const active = if (current) |view| descriptorActive(view) else false;
        const was_visible = if (previous) |view| descriptorVisible(view) else false;
        const visible = if (current) |view| descriptorVisible(view) else false;
        if (was_visible and !visible) self.on_did_remove_visible_view_descriptors.fire({}) catch {};
        if (was_active != active) {
            self.on_did_change_active_view_descriptors.fire(if (active)
                .{ .added = &.{current.?} }
            else
                .{ .removed = &.{previous.?} }) catch {};
        }
        if (!was_visible and visible and self.isVisible(current.?.id))
            self.on_did_add_visible_view_descriptors.fire({}) catch {};
    }

    fn removeCondition(self: *ViewContainerModel, id: []const u8) void {
        if (self.conditions.fetchRemove(id)) |entry| self.allocator.free(entry.value);
        if (self.conditions.count() == 0) {
            if (self.context_listener) |listener| listener.dispose();
            self.context_listener = null;
        }
    }

    fn bindCondition(self: *ViewContainerModel, view: *ViewDescriptor) !void {
        const condition = view.when orelse return self.removeCondition(view.id);
        const context = self.context orelse {
            view.available = false;
            return;
        };
        const keys = try condition.keys(self.allocator);
        errdefer self.allocator.free(keys);
        if (self.context_listener == null) {
            if (context.on_did_change_context) |events| self.context_listener = try events.listenDisposable(self, onDidChangeContext);
        }
        const entry = try self.conditions.getOrPut(self.allocator, view.id);
        if (entry.found_existing) self.allocator.free(entry.value_ptr.*);
        entry.key_ptr.* = view.id;
        entry.value_ptr.* = keys;
        view.available = condition.evaluate(context);
    }

    fn onDidChangeContext(event: contextkey.ContextKeyChangeEvent, self: *ViewContainerModel) !void {
        var filters = self.conditions.valueIterator();
        while (filters.next()) |keys| {
            if (event.affectsSome(keys.*)) break;
        } else return;

        // Commit the whole change before listeners run. A listener can call
        // setVisible, so only announce additions still visible afterwards.
        const changes = try self.allocator.alloc(ViewDescriptor, self.conditions.count());
        defer self.allocator.free(changes);
        var added_count: usize = 0;
        var removed_start = changes.len;
        var hide = false;
        for (self.views.items) |*view| {
            const condition = view.when orelse continue;
            const active = condition.evaluate(self.context.?);
            if (view.available == active) continue;
            view.available = active;
            if (!view.in_container) continue;
            if (active) {
                changes[added_count] = view.*;
                added_count += 1;
            } else {
                hide = hide or view.visible;
                removed_start -= 1;
                changes[removed_start] = view.*;
            }
        }
        if (added_count == 0 and removed_start == changes.len) return;
        const added = changes[0..added_count];
        const removed = changes[removed_start..];
        std.mem.reverse(ViewDescriptor, removed);
        if (hide) try self.on_did_remove_visible_view_descriptors.fire({});
        try self.on_did_change_active_view_descriptors.fire(.{ .added = added, .removed = removed });
        for (added) |view| {
            if (view.visible and self.isVisible(view.id)) return self.on_did_add_visible_view_descriptors.fire({});
        }
    }

    pub fn addView(self: *ViewContainerModel, descriptor: ViewDescriptor) !void {
        var view = descriptor;
        if (view.when != null or self.conditions.count() != 0) {
            try self.views.ensureUnusedCapacity(self.allocator, 1);
            try self.bindCondition(&view);
        }
        for (self.views.items) |*existing| {
            if (std.mem.eql(u8, existing.id, view.id)) {
                const before = existing.*;
                const collapsed_changed = existing.collapsed != view.collapsed;
                existing.* = view;
                self.descriptorChanged(before, view);
                if (collapsed_changed) self.on_did_change_collapsed.fire({}) catch {};
                return;
            }
        }
        try self.views.append(self.allocator, view);
        if (self.active_view == null and descriptorVisible(view)) self.active_view = view.id;
        self.descriptorChanged(null, view);
    }

    pub fn removeView(self: *ViewContainerModel, id: []const u8) void {
        for (self.views.items, 0..) |view, index| {
            if (std.mem.eql(u8, view.id, id)) {
                _ = self.views.orderedRemove(index);
                if (view.when != null) self.removeCondition(id);
                if (self.active_view != null and std.mem.eql(u8, self.active_view.?, id)) self.active_view = null;
                self.descriptorChanged(view, null);
                return;
            }
        }
    }

    pub fn setVisible(self: *ViewContainerModel, id: []const u8, visible: bool) void {
        for (self.views.items) |*view| {
            if (std.mem.eql(u8, view.id, id)) {
                if (view.visible == visible) return;
                const before = view.*;
                view.visible = visible;
                self.descriptorChanged(before, view.*);
                return;
            }
        }
    }

    pub fn viewId(self: *const ViewContainerModel, layout_id: []const u8) []const u8 {
        for (self.views.items) |view| {
            if (std.mem.eql(u8, view.id, layout_id)) return view.view_id orelse view.id;
        }
        return layout_id;
    }

    /// Only an active descriptor can be opened through IViewsService.
    pub fn activeViewDescriptor(self: *const ViewContainerModel, id: []const u8) ?ViewDescriptor {
        for (self.views.items) |view| {
            if (!view.in_container or !view.available) continue;
            if (std.mem.eql(u8, view.id, id)) return view;
            if (view.view_id) |public_id| if (std.mem.eql(u8, public_id, id)) return view;
        }
        return null;
    }

    pub fn contains(self: *const ViewContainerModel, id: []const u8) bool {
        return self.activeViewDescriptor(id) != null;
    }

    pub fn setAvailable(self: *ViewContainerModel, id: []const u8, available: bool) void {
        for (self.views.items) |*view| {
            if (!std.mem.eql(u8, view.id, id)) continue;
            if (view.available == available) return;
            const before = view.*;
            view.available = available;
            self.descriptorChanged(before, view.*);
            return;
        }
    }

    pub fn isVisible(self: *const ViewContainerModel, id: []const u8) bool {
        for (self.views.items) |view| {
            if (std.mem.eql(u8, view.id, id)) return view.in_container and view.available and view.visible;
        }
        return false;
    }

    pub fn isCollapsed(self: *const ViewContainerModel, id: []const u8) bool {
        for (self.views.items) |view| {
            if (std.mem.eql(u8, view.id, id)) return view.collapsed;
        }
        return false;
    }

    pub fn setCollapsed(self: *ViewContainerModel, id: []const u8, collapsed: bool) void {
        for (self.views.items) |*view| {
            if (std.mem.eql(u8, view.id, id)) {
                if (view.collapsed == collapsed) return;
                view.collapsed = collapsed;
                self.on_did_change_collapsed.fire({}) catch {};
                return;
            }
        }
    }

    pub fn setActiveView(self: *ViewContainerModel, id: []const u8) void {
        for (self.views.items) |view| {
            if (std.mem.eql(u8, view.id, id) and view.in_container and view.available and view.visible) {
                self.active_view = view.id;
                return;
            }
        }
    }

    pub fn setSize(self: *ViewContainerModel, id: []const u8, size: f64) void {
        for (self.views.items) |*view| {
            if (std.mem.eql(u8, view.id, id)) {
                view.size = size;
                return;
            }
        }
    }

    pub fn toggleVisibility(self: *ViewContainerModel, id: []const u8) void {
        var visible_count: usize = 0;
        for (self.views.items) |view| {
            if (view.in_container and view.available and view.visible) visible_count += 1;
        }
        for (self.views.items) |*view| {
            if (!std.mem.eql(u8, view.id, id)) continue;
            if (view.in_container and view.available and view.can_toggle_visibility and (!view.visible or visible_count > 1)) {
                self.setVisible(id, !view.visible);
            }
            return;
        }
    }

    pub const DropPosition = enum { before, after };

    pub fn canMoveView(self: *const ViewContainerModel, id: []const u8) bool {
        for (self.views.items) |view| {
            if (std.mem.eql(u8, view.id, id)) return view.in_container and view.available and view.can_move;
        }
        return false;
    }

    pub fn move(self: *ViewContainerModel, from: []const u8, to: []const u8, position: DropPosition) void {
        support_sort.stable(ViewDescriptor, self.views.items, {}, lessThan);
        var source: ?usize = null;
        var target: ?usize = null;
        for (self.views.items, 0..) |view, index| {
            if (view.in_container and view.can_move and std.mem.eql(u8, view.id, from)) source = index;
            if (view.in_container and std.mem.eql(u8, view.id, to)) target = index;
        }
        const first = source orelse return;
        const anchor = target orelse return;
        if (first == anchor) return;
        const insertion = anchor + @intFromBool(position == .after) - @intFromBool(first < anchor);
        if (first == insertion) return;
        const view = self.views.orderedRemove(first);
        self.views.insertAssumeCapacity(insertion, view);
        for (self.views.items, 0..) |*item, index| item.order = index;
        self.on_did_move_visible_view_descriptors.fire({}) catch {};
    }

    pub fn canMoveTo(self: *const ViewContainerModel, id: []const u8, target: *const ViewContainerModel) bool {
        if (self == target or !self.canMoveView(id)) return false;
        for (target.views.items) |view| {
            if (std.mem.eql(u8, view.id, id)) return view.available and !view.in_container;
        }
        return false;
    }

    pub fn moveTo(self: *ViewContainerModel, id: []const u8, target: *ViewContainerModel) bool {
        if (!self.canMoveTo(id, target)) return false;
        var order: usize = 0;
        for (target.views.items) |view| {
            if (view.in_container) order = @max(order, view.order +| 1);
        }
        for (self.views.items) |*source| {
            if (!std.mem.eql(u8, source.id, id)) continue;
            for (target.views.items) |*destination| {
                if (!std.mem.eql(u8, destination.id, id)) continue;
                const before = source.*;
                destination.* = source.*;
                destination.visible = true;
                destination.collapsed = false;
                destination.order = order;
                destination.size = null;
                source.in_container = false;
                const moved = destination.*;
                self.descriptorChanged(before, null);
                target.descriptorChanged(null, moved);
                return true;
            }
        }
        return false;
    }

    pub fn restoreState(self: *ViewContainerModel, states: []const ViewState) void {
        defer self.on_did_restore_state.fire({}) catch {};
        for (self.views.items) |*view| {
            for (states) |state| {
                if (!std.mem.eql(u8, state.id, view.id)) continue;
                view.in_container = std.mem.eql(u8, state.container, self.container.id);
                if (!view.in_container) break;
                if (view.can_toggle_visibility) view.visible = state.visible;
                view.collapsed = state.collapsed;
                view.order = state.order;
                if (state.size) |size| {
                    if (std.math.isFinite(size) and size > 0 and size <= 1_000_000) view.size = size;
                }
                break;
            }
        }
        for (self.views.items) |view| {
            if (view.in_container and view.available and view.visible) return;
        }
        for (self.views.items) |*view| {
            if (!view.in_container or !view.available) continue;
            view.visible = true;
            return;
        }
    }

    pub fn activeView(self: *const ViewContainerModel) ?[]const u8 {
        return self.active_view;
    }

    /// Visible views in `order` order. The returned slice is allocated; the
    /// caller owns it.
    pub fn visibleViews(self: *const ViewContainerModel, allocator: Allocator) ![]ViewDescriptor {
        var result: std.ArrayList(ViewDescriptor) = .empty;
        errdefer result.deinit(allocator);
        for (self.views.items) |view| {
            if (view.in_container and view.available and view.visible) try result.append(allocator, view);
        }
        std.sort.insertion(ViewDescriptor, result.items, {}, lessThan);
        return result.toOwnedSlice(allocator);
    }
};

fn lessThan(_: void, a: ViewDescriptor, b: ViewDescriptor) bool {
    return a.order < b.order;
}
