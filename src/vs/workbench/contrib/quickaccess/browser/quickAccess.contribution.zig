// Port of `src/vs/workbench/contrib/quickaccess/browser/quickAccess.contribution.ts`.
// Command source and execution are bound per window. Help and View are unported.
const std = @import("std");
const quick = @import("../../../../platform/quickinput/common/quickAccess.zig");
const platform = @import("../../../../platform/quickinput/browser/commandsQuickAccess.zig");
const CommandsQuickAccessProvider = @import("commandsQuickAccess.zig").CommandsQuickAccessProvider;

pub const Commands = struct {
    source: platform.CommandPickSource,
    executor: platform.CommandExecutor,

    pub fn register(self: *Commands, registry: *quick.Registry) !void {
        _ = try registry.registerQuickAccessProvider(.{ .context = self, .prefix = CommandsQuickAccessProvider.PREFIX, .ctor = create });
    }

    fn create(context: *anyopaque, allocator: std.mem.Allocator) !quick.Provider {
        const self: *Commands = @ptrCast(@alignCast(context));
        return (try CommandsQuickAccessProvider.init(allocator, self.source, self.executor)).interface();
    }
};
