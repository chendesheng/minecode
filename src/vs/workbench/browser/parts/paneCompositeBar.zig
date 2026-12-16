// Port of ViewContainerActivityAction in
// `src/vs/workbench/browser/parts/paneCompositeBar.ts`.
// Terminal bars display the first activity description. The service borrows
// the producer's text, so each action takes an owned copy on change. The
// owning bar supplies the view item's onDidChangeActivity callback.
const std = @import("std");
const activities = @import("../../services/activity/browser/activityService.zig");
const Subscription = @import("../../../base/common/event.zig").SignalSubscription;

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
