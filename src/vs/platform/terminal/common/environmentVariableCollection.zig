// Port of the process-creation merge behavior in
// src/vs/platform/terminal/common/environmentVariableCollection.ts.
// The native process boundary receives explicit EnvVar overrides. Shell-
// integration-time mutations require the shell-integration scripts.
const std = @import("std");
const EnvVar = @import("terminal.zig").EnvVar;
pub const InheritedEnvironment = *const fn (Allocator, []const u8) anyerror!?[]const u8;
const Allocator = std.mem.Allocator;

pub const MutatorType = enum(u8) { replace = 1, append = 2, prepend = 3 };
pub const Mutator = struct {
    key: []const u8,
    variable: []const u8,
    value: []const u8,
    kind: MutatorType,
    workspace_index: ?usize = null,
    apply_at_process_creation: bool = true,
    apply_at_shell_integration: bool = false,
};

pub fn apply(a: Allocator, collections: []const []const Mutator, env: *std.ArrayList(EnvVar), inherit: ?InheritedEnvironment, workspace_index: ?usize) !void {
    // Upstream builds the map in extension insertion order, unshifting each
    // mutator. Once the first entry is Replace, later entries are redundant.
    var groups: std.StringArrayHashMapUnmanaged(std.ArrayList(Mutator)) = .empty;
    for (collections) |collection| {
        for (collection) |mutator| {
            const entry = try groups.getOrPut(a, mutator.key);
            if (!entry.found_existing) entry.value_ptr.* = .empty;
            const values = entry.value_ptr;
            if (values.items.len > 0 and values.items[0].kind == .replace) continue;
            try values.insert(a, 0, mutator);
        }
    }
    var by_variable: std.StringArrayHashMapUnmanaged([]const Mutator) = .empty;
    for (groups.values()) |group| {
        var filtered: std.ArrayList(Mutator) = .empty;
        for (group.items) |mutator| {
            if (mutator.workspace_index != null and mutator.workspace_index != workspace_index) continue;
            try filtered.append(a, mutator);
        }
        if (filtered.items.len > 0) try by_variable.put(a, filtered.items[0].variable, filtered.items);
    }
    for (by_variable.keys(), by_variable.values()) |variable, mutators| {
        for (mutators) |mutator| {
            if (!mutator.apply_at_process_creation) continue;
            const previous = try getValue(a, env.items, variable, inherit);
            const value = switch (mutator.kind) {
                .replace => mutator.value,
                .append => try std.mem.concat(a, u8, &.{ previous, mutator.value }),
                .prepend => try std.mem.concat(a, u8, &.{ mutator.value, previous }),
            };
            try env.append(a, .{ .key = variable, .value = value });
        }
    }
}

fn getValue(a: Allocator, entries: []const EnvVar, variable: []const u8, inherit: ?InheritedEnvironment) ![]const u8 {
    var index = entries.len;
    while (index > 0) {
        index -= 1;
        if (std.mem.eql(u8, entries[index].key, variable)) return entries[index].value orelse "";
    }
    const lookup = inherit orelse return "";
    return (try lookup(a, variable)) orelse "";
}

test "EnvironmentVariableCollection: reverse contribution order, replacement and workspace scope" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env: std.ArrayList(EnvVar) = .empty;
    try env.append(a, .{ .key = "TEST", .value = "base" });
    const first = [_]Mutator{
        .{ .key = "TEST", .variable = "TEST", .value = "first:", .kind = .prepend },
        .{ .key = "OTHER", .variable = "OTHER", .value = "first", .kind = .replace },
        .{ .key = "SCOPED", .variable = "SCOPED", .value = "wrong", .kind = .replace, .workspace_index = 1 },
    };
    const second = [_]Mutator{
        .{ .key = "TEST", .variable = "TEST", .value = ":second", .kind = .append },
        .{ .key = "OTHER", .variable = "OTHER", .value = "ignored", .kind = .append },
    };
    try apply(a, &.{ &first, &second }, &env, null, 0);
    try std.testing.expectEqualStrings("first:base:second", try getValue(a, env.items, "TEST", null));
    try std.testing.expectEqualStrings("first", try getValue(a, env.items, "OTHER", null));
    try std.testing.expectEqualStrings("", try getValue(a, env.items, "SCOPED", null));
}
