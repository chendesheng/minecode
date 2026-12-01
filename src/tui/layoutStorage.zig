// Native workspace/profile storage for the LayoutStateKeys in layout.ts.
// The terminal profile keeps machine-local layout values in atomic JSON files.
const std = @import("std");
const storage = @import("../vs/platform/storage/common/storage.zig");
const Layout = @import("../vs/workbench/browser/layout.zig").Layout;
const WorkspaceFolder = @import("../vs/platform/workspace/common/workspace.zig").WorkspaceFolder;
const WillShutdownEvent = @import("../vs/workbench/services/lifecycle/common/lifecycle.zig").WillShutdownEvent;

pub const LayoutStorage = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    layout: *Layout,
    restored_workspace: ?std.json.Parsed(Layout.WorkspaceState) = null,
    workspace_path: ?[]const u8,
    profile_path: []const u8,

    pub fn init(allocator: std.mem.Allocator, io: std.Io, layout: *Layout, folders: []const WorkspaceFolder, profile: []const u8, session: ?[]const u8) !LayoutStorage {
        const profile_path = try std.fs.path.join(allocator, &.{ profile, "User", "globalStorage", "layout.state.json" });
        errdefer allocator.free(profile_path);
        // A window without a folder but with an explicit session path keeps
        // its own state across launches.
        const workspace_path = try @import("workspaceStorage.zig").statePath(allocator, io, profile, folders, session, "layout.state.json");
        return .{ .allocator = allocator, .io = io, .layout = layout, .profile_path = profile_path, .workspace_path = workspace_path };
    }

    pub fn deinit(self: *LayoutStorage) void {
        if (self.restored_workspace) |parsed| parsed.deinit();
        self.allocator.free(self.profile_path);
        if (self.workspace_path) |path| self.allocator.free(path);
    }

    pub fn load(self: *LayoutStorage, reset_layout: bool) !?Layout.WorkspaceState {
        if (reset_layout) return null;
        if (try storage.readStateFile(Layout.ProfileState, self.allocator, self.io, self.profile_path)) |profile| {
            defer profile.deinit();
            try self.layout.restorePartSizes(profile.value);
        }
        const path = self.workspace_path orelse return null;
        const workspace = (try storage.readStateFile(Layout.WorkspaceState, self.allocator, self.io, path)) orelse return null;
        if (self.restored_workspace) |previous| previous.deinit();
        self.restored_workspace = workspace;
        return workspace.value;
    }

    pub fn save(_: WillShutdownEvent, self: *LayoutStorage) !void {
        try self.persist();
    }

    pub fn onWillSaveState(_: @import("../vs/platform/storage/common/storage.zig").IWillSaveStateEvent, self: *LayoutStorage) !void {
        try self.persist();
    }

    fn persist(self: *LayoutStorage) !void {
        if (self.workspace_path) |path| try storage.writeStateFile(self.allocator, self.io, path, self.layout.workspaceState());
        try storage.writeStateFile(self.allocator, self.io, self.profile_path, self.layout.profileState());
    }
};
