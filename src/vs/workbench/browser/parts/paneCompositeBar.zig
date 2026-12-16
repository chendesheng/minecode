// Port of PaneCompositeBar visibility and ViewContainerActivityAction in
// `src/vs/workbench/browser/parts/paneCompositeBar.ts`.
// Terminal bars display the first activity description. The service borrows
// the producer's text, so each action takes an owned copy on change. The
// owning bar supplies the view item's onDidChangeActivity callback.
const std = @import("std");
const activities = @import("../../services/activity/browser/activityService.zig");
const Subscription = @import("../../../base/common/event.zig").SignalSubscription;

const PaneCompositePart = @import("paneCompositePart.zig").PaneCompositePart;
const Model = @import("../../services/views/common/viewContainerModel.zig").ViewContainerModel;

/// The terminal composite bar keeps a directly opened empty pane visible
/// until it closes. Ordinary visibility follows the active descriptors,
/// including views the user has collapsed or hidden.
pub const PaneCompositeBar = struct {
    view_container_disposables: std.StringHashMapUnmanaged(*Registration) = .empty,

    const Registration = struct {
        part: *PaneCompositePart,
        model: *Model,
        active: Subscription,
        restored: Subscription,
        closed: Subscription,

        fn showOrHideViewContainer(self: *Registration) !void {
            const id = self.model.container.id;
            const open = if (self.part.active_id) |current| std.mem.eql(u8, current, id) else false;
            _ = try self.part.setPaneCompositeVisible(id, open or self.model.hasActiveViewDescriptors());
        }

        fn onClose(id: []const u8, self: *Registration) !void {
            if (std.mem.eql(u8, id, self.model.container.id)) try self.showOrHideViewContainer();
        }

        fn dispose(self: *Registration) void {
            self.closed.dispose();
            self.restored.dispose();
            self.active.dispose();
            self.part.allocator.destroy(self);
        }
    };

    pub fn onDidRegisterViewContainer(self: *PaneCompositeBar, part: *PaneCompositePart, model: *Model) !void {
        const registration = try part.allocator.create(Registration);
        errdefer part.allocator.destroy(registration);
        registration.* = .{ .part = part, .model = model, .active = undefined, .restored = undefined, .closed = undefined };
        registration.active = try model.on_did_change_active_view_descriptors.listenSignal(registration, Registration.showOrHideViewContainer);
        errdefer registration.active.dispose();
        registration.restored = try model.on_did_restore_state.listenSignal(registration, Registration.showOrHideViewContainer);
        errdefer registration.restored.dispose();
        registration.closed = try part.on_did_pane_composite_close.listenDisposable(registration, Registration.onClose);
        errdefer registration.closed.dispose();
        try self.view_container_disposables.putNoClobber(part.allocator, model.container.id, registration);
        errdefer _ = self.view_container_disposables.remove(model.container.id);
        try registration.showOrHideViewContainer();
    }

    pub fn onDidDeregisterViewContainer(self: *PaneCompositeBar, id: []const u8) void {
        if (self.view_container_disposables.fetchRemove(id)) |entry| entry.value.dispose();
    }

    pub fn deinit(self: *PaneCompositeBar, allocator: std.mem.Allocator) void {
        var entries = self.view_container_disposables.valueIterator();
        while (entries.next()) |entry| entry.*.dispose();
        self.view_container_disposables.deinit(allocator);
    }
};

pub const ViewContainerActivityAction = struct {
    pub const Source = struct {
        service: *activities.ActivityService,
        context: *anyopaque,
        changed: *const fn (*anyopaque) void,
    };

    allocator: std.mem.Allocator,
    id: []const u8,
    source: Source,
    listener: Subscription,
    description: std.ArrayList(u8) = .empty,

    pub fn create(allocator: std.mem.Allocator, id: []const u8, source: Source) !*ViewContainerActivityAction {
        const self = try allocator.create(ViewContainerActivityAction);
        errdefer allocator.destroy(self);
        self.* = .{ .allocator = allocator, .id = id, .source = source, .listener = undefined };
        errdefer self.description.deinit(allocator);
        try self.updateActivity();
        self.listener = try source.service.on_did_change_activity.listenDisposable(self, onDidChangeActivity);
        return self;
    }

    pub fn deinit(self: *ViewContainerActivityAction) void {
        self.listener.dispose();
        self.description.deinit(self.allocator);
        self.allocator.destroy(self);
    }

    fn onDidChangeActivity(change: activities.Change, self: *ViewContainerActivityAction) !void {
        if (change != .container or !std.mem.eql(u8, change.container, self.id)) return;
        try self.updateActivity();
        self.source.changed(self.source.context);
    }

    fn updateActivity(self: *ViewContainerActivityAction) !void {
        const text = self.source.service.getContainerBadgeDescription(self.id) orelse "";
        try self.description.resize(self.allocator, text.len);
        @memcpy(self.description.items, text);
    }
};
