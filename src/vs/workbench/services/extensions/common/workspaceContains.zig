// Port of `src/vs/workbench/services/extensions/common/workspaceContains.ts`.
// The local terminal uses native file existence and the shared file walker
// rather than remote URI providers and QueryBuilder's browser services.
const std = @import("std");
const search = @import("../../search/common/search.zig");
const FileWalker = @import("../../search/node/fileSearch.zig").FileWalker;
const WorkspaceFolder = @import("../../../../platform/workspace/common/workspace.zig").WorkspaceFolder;
const prefix = "workspaceContains:";
const timeout_ms = 7000;

/// Returns the matching activation reason, owned by the caller's allocator.
/// Literal names are checked relative to each root; glob patterns use the
/// same existence query as the extension host's MainThreadWorkspace RPC.
pub fn checkActivateWorkspaceContainsExtension(allocator: std.mem.Allocator, io: std.Io, folders: []const WorkspaceFolder, events: []const []const u8) !?[]const u8 {
    var patterns: std.ArrayList([]const u8) = .empty;
    defer patterns.deinit(allocator);
    for (events) |event| {
        if (!std.mem.startsWith(u8, event, prefix)) continue;
        const name = event[prefix.len..];
        if (std.mem.indexOfAny(u8, name, "*?") != null) {
            try patterns.append(allocator, name);
            continue;
        }
        for (folders) |folder| {
            const path = try std.fs.path.resolve(allocator, &.{ folder.resource, name });
            defer allocator.free(path);
            if (std.Io.Dir.cwd().access(io, path, .{})) |_| {
                return try allocator.dupe(u8, event);
            } else |_| {}
        }
    }
    if (patterns.items.len == 0 or folders.len == 0) return null;
    const deadline = std.Io.Timestamp.now(io, .awake).toMilliseconds() + timeout_ms;
    for (folders) |folder| {
        for (patterns.items) |pattern| {
            const remaining = deadline - std.Io.Timestamp.now(io, .awake).toMilliseconds();
            if (remaining <= 0) return null;
            var query = try search.FileQuery.init(allocator, &.{.{ .resource = folder.resource, .name = folder.name }}, .{ .include_pattern = pattern, .exists = true });
            defer query.deinit();
            var walker = try FileWalker.init(allocator, io, &query, "rg");
            defer walker.deinit();
            var timeout = try io.concurrent(cancelAfter, .{ io, &walker, remaining });
            defer timeout.cancel(io);
            var result = try walker.walk();
            defer result.deinit();
            if (result.limit_hit) {
                const joined = try std.mem.join(allocator, ",", patterns.items);
                defer allocator.free(joined);
                return try std.mem.concat(allocator, u8, &.{ prefix, joined });
            }
        }
    }
    return null;
}

fn cancelAfter(io: std.Io, walker: *FileWalker, milliseconds: i64) void {
    io.sleep(.fromMilliseconds(milliseconds), .awake) catch return;
    walker.cancel();
}
