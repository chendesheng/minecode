// Port of src/vs/workbench/contrib/terminal/browser/terminalExtensions.ts.
// Each workbench owns the scoped constructor bindings for its terminal instances.
const std = @import("std");
const TerminalInstance = @import("terminalInstance.zig").TerminalInstance;
const IDisposable = @import("../../../../base/common/lifecycle.zig").IDisposable;

pub const TerminalContributionRegistry = struct {
    pub const Description = struct {
        id: []const u8,
        context: *anyopaque,
        create: *const fn (*anyopaque, *TerminalInstance) anyerror!IDisposable,
    };
    descriptions: std.ArrayList(Description) = .empty,

    pub fn registerTerminalContribution(self: *TerminalContributionRegistry, allocator: std.mem.Allocator, description: Description) !void {
        for (self.descriptions.items) |existing| if (std.mem.eql(u8, existing.id, description.id)) return error.DuplicateTerminalContribution;
        try self.descriptions.append(allocator, description);
    }

    pub fn deinit(self: *TerminalContributionRegistry, allocator: std.mem.Allocator) void {
        self.descriptions.deinit(allocator);
    }
};
