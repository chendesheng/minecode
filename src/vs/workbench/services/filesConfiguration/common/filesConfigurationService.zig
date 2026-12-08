// Port of the session readonly, Hot Exit and autosave configuration in
// src/vs/workbench/services/filesConfiguration/common/filesConfigurationService.ts.
const std = @import("std");
pub const service_id = @import("../../../../platform/instantiation/common/instantiation.zig").ServiceIdentifier(FilesConfigurationService, "filesConfigurationService");
pub const FilesConfigurationService = struct {
    allocator: std.mem.Allocator,
    overrides: std.StringHashMapUnmanaged(bool) = .empty,
    configuration: *@import("../../../../platform/configuration/common/configuration.zig").IConfigurationService,
    workspace: *@import("../../workspaces/common/workspaceContextService.zig").WorkspaceContextService,
    marker_service: ?*@import("../../../../platform/markers/common/markerService.zig").MarkerService = null,
    on_did_change_readonly: @import("../../../../base/common/event.zig").Emitter(void),

    pub const HotExit = enum { off, onExit, onExitAndWindowClose };

    pub fn hotExitConfiguration(self: *@This()) HotExit {
        const value = self.configuration.getString("files.hotExit") orelse return .onExit;
        return std.meta.stringToEnum(HotExit, value) orelse .onExit;
    }

    pub fn autoSaveEnabled(self: *@This(), path: []const u8) bool {
        const mode = self.configuration.getValueWithOverrides("files.autoSave", .{ .resource = path }) orelse return false;
        if (mode.* != .string) return false;
        if (!(std.mem.eql(u8, mode.string, "afterDelay") or std.mem.eql(u8, mode.string, "onFocusChange") or std.mem.eql(u8, mode.string, "onWindowChange"))) return false;
        if (self.configuration.getValueWithOverrides("files.autoSaveWorkspaceFilesOnly", .{ .resource = path })) |setting| {
            if (setting.* == .bool and setting.bool and self.workspace.getWorkspaceFolder(path) == null) return false;
        }
        if (self.autoSaveRequiresNoErrors(path)) {
            // When diagnostics are not available, preserve user edits via
            // Hot Exit rather than write a file contrary to this setting.
            const markers = self.marker_service orelse return false;
            const found = markers.read(self.allocator, .{
                .resource = .{ .scheme = "file", .path = path },
                .severities = @import("../../../../platform/markers/common/markers.zig").MarkerSeverity.Error,
                .take = 1,
            }) catch return false;
            defer self.allocator.free(found);
            if (found.len > 0) return false;
        }
        return true;
    }

    fn autoSaveRequiresNoErrors(self: *@This(), path: []const u8) bool {
        const value = self.configuration.getValueWithOverrides("files.autoSaveWhenNoErrors", .{ .resource = path }) orelse return false;
        return value.* == .bool and value.bool;
    }

    pub fn hasShortAutoSaveDelay(self: *@This(), path: []const u8) bool {
        if (!self.autoSaveEnabled(path) or self.autoSaveRequiresNoErrors(path)) return false;
        const mode = self.configuration.getValueWithOverrides("files.autoSave", .{ .resource = path }) orelse return false;
        if (mode.* != .string or !std.mem.eql(u8, mode.string, "afterDelay")) return false;
        const delay = self.configuration.getValueWithOverrides("files.autoSaveDelay", .{ .resource = path }) orelse return true;
        return delay.* == .integer and delay.integer <= 1000;
    }

    pub fn isReadonly(self: *@This(), resource: std.Uri) bool {
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const path = @import("../../../../base/common/stdUri.zig").fsPath(resource, arena.allocator()) catch return false;
        if (self.overrides.get(path)) |value| return value;
        if (self.workspace.getWorkspace().configuration) |file| if (std.mem.eql(u8, file, path)) return false;
        const relative = if (self.workspace.getWorkspaceFolder(path)) |folder| std.mem.trimStart(u8, path[folder.resource.len..], "/\\") else path;
        return self.matches("files.readonlyInclude", path, relative) and !self.matches("files.readonlyExclude", path, relative);
    }

    fn matches(self: *@This(), key: []const u8, path: []const u8, relative: []const u8) bool {
        const setting = self.configuration.getValueWithOverrides(key, .{ .resource = path }) orelse return false;
        if (setting.* != .object) return false;
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        var it = setting.object.iterator();
        while (it.next()) |entry| {
            if (entry.value_ptr.* != .bool or !entry.value_ptr.bool) continue;
            const expr = @import("../../../../base/common/glob.zig").Expression.init(arena.allocator(), &.{entry.key_ptr.*}, .{}) catch continue;
            if (expr.matches(relative) or expr.matches(path)) return true;
        }
        return false;
    }

    pub fn updateReadonly(self: *@This(), resource: std.Uri, value: ?bool) !void {
        if (!std.mem.eql(u8, resource.scheme, "file")) return;
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const path = try @import("../../../../base/common/stdUri.zig").fsPath(resource, arena.allocator());
        if (value) |state| {
            if (self.overrides.getPtr(path)) |current| {
                if (current.* == state) return;
                current.* = state;
            } else {
                const key = try self.allocator.dupe(u8, path);
                errdefer self.allocator.free(key);
                try self.overrides.put(self.allocator, key, state);
            }
        } else {
            const old = self.overrides.fetchRemove(path) orelse return;
            self.allocator.free(old.key);
        }
        try self.on_did_change_readonly.fire({});
    }
    pub fn deinit(self: *@This()) void {
        var keys = self.overrides.keyIterator();
        while (keys.next()) |key| self.allocator.free(key.*);
        self.overrides.deinit(self.allocator);
        self.on_did_change_readonly.deinit();
    }
};
