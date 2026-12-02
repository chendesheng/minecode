// Port of the default `GitBranchProtectionProvider` from
// `vscode/extensions/git/src/branchProtection.ts`.
//
// The extension-side registry also accepts providers contributed through the
// Git extension API (`registerBranchProtectionProvider`); that bridge is not
// ported, so this file covers the `git.branchProtection` settings provider
// only. Branch patterns are compiled with the shared workbench glob
// implementation instead of picomatch; `*` stays within one `/` segment in
// both matchers.
const std = @import("std");
const glob = @import("../../../vs/base/common/glob.zig");

/// Owns the compiled `git.branchProtection` expression for one repository.
pub const Protection = struct {
    allocator: std.mem.Allocator,
    arena: std.heap.ArenaAllocator,
    expression: glob.Expression = .empty,

    pub fn init(allocator: std.mem.Allocator) Protection {
        return .{ .allocator = allocator, .arena = std.heap.ArenaAllocator.init(allocator) };
    }

    pub fn deinit(self: *Protection) void {
        self.arena.deinit();
    }

    /// Rebuilds the matcher from the non-empty `git.branchProtection` values.
    pub fn update(self: *Protection, patterns: []const []const u8) !void {
        _ = self.arena.reset(.retain_capacity);
        self.expression = try glob.Expression.init(self.arena.allocator(), patterns, .{});
    }

    /// Upstream `GitBranchProtectionProvider`: the default provider's rules
    /// include every configured branch pattern under the empty remote.
    pub fn matches(self: Protection, branch: []const u8) bool {
        return self.expression.matches(branch);
    }
};

test "branchProtection: git.branchProtection patterns" {
    var protection = Protection.init(std.testing.allocator);
    defer protection.deinit();
    try protection.update(&.{ "main", "release/*" });
    try std.testing.expect(protection.matches("main"));
    try std.testing.expect(protection.matches("release/1.0"));
    try std.testing.expect(!protection.matches("feature/x"));
    try std.testing.expect(!protection.matches("main-2"));

    try protection.update(&.{});
    try std.testing.expect(!protection.matches("main"));
}
