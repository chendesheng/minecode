// Workspace sidebar view-state storage owned at the views layer. The terminal
// window previously kept `ViewDescriptorsState` and its workspace/explorer/SCM
// model arguments together; this owner keeps that lifetime and delegates the
// generic view-state encoding to `ViewDescriptorsState`.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const descriptors = @import("../../../services/views/common/viewContainerModel.zig");
const ViewDescriptorsState = descriptors.ViewDescriptorsState;
const ViewContainerModel = descriptors.ViewContainerModel;
const WorkspaceFolder = @import("../../../../platform/workspace/common/workspace.zig").WorkspaceFolder;

pub const State = struct {
    allocator: Allocator,
    io: Io,
    storage: ?ViewDescriptorsState = null,

    pub fn deinit(self: *State) void {
        if (self.storage) |state| state.deinit();
        self.storage = null;
    }

    pub fn setUserDataDir(
        self: *State,
        user_data_dir: []const u8,
        folders: []const WorkspaceFolder,
        models: []const ?*ViewContainerModel,
    ) !void {
        const state = try ViewDescriptorsState.init(self.allocator, self.io, user_data_dir);
        if (self.storage) |old| old.deinit();
        self.storage = state;
        try self.restore(folders, models);
    }

    pub fn restore(self: *State, folders: []const WorkspaceFolder, models: []const ?*ViewContainerModel) !void {
        const state = self.storage orelse return;
        try state.restore(folders, models);
    }

    pub fn save(self: *State, folders: []const WorkspaceFolder, models: []const ?*ViewContainerModel) !void {
        const state = self.storage orelse return;
        try state.save(folders, models);
    }
};
