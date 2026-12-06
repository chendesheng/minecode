// Port of the workspace custom-task configuration subset of
// `src/vs/workbench/contrib/tasks/common/taskConfiguration.ts`.
// Version 2.0 process/shell tasks, workspace variables and OS overrides feed
// the existing task DTO and terminal system. Built-in matcher names flow to
// the problem collector; dependency/interactive variable resolution, legacy
// configurations and declarative custom matchers remain gaps.
const std = @import("std");
const workspace_config = @import("../../../services/configuration/common/configuration.zig");
const tasks = @import("tasks.zig");
const jsonc = @import("../../../../platform/configuration/common/configurationModels.zig");
const uri = @import("../../../../base/common/stdUri.zig");
const resolver = @import("../../../services/configurationResolver/common/variableResolver.zig");
const WorkspaceContext = @import("../../../services/workspaces/common/workspaceContextService.zig").WorkspaceContextService;
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const Folder = resolver.Folder;

/// Snapshot the workspace folders before any asynchronous file read.
pub fn load(a: Allocator, io: std.Io, context: *WorkspaceContext) ![]const Value {
    const workspace = context.getWorkspace();
    const folders = try a.alloc(Folder, workspace.folders.items.len);
    for (workspace.folders.items, folders) |folder, *target| target.* = .{ .path = try a.dupe(u8, folder.resource), .name = try a.dupe(u8, folder.name) };
    var result: std.ArrayList(Value) = .empty;
    for (folders) |folder| {
        const path = try workspace_config.folderConfigPath(a, folder.path, "tasks.json");
        const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, a, .unlimited) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        const configured = parse(a, bytes, folder, folders) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => {
                std.log.warn("Cannot load tasks from {s}: {s}", .{ path, @errorName(err) });
                continue;
            },
        };
        try result.appendSlice(a, configured);
    }
    return result.items;
}

pub fn parse(a: Allocator, text: []const u8, folder: Folder, folders: []const Folder) ![]const Value {
    const raw = try std.json.parseFromSliceLeaky(Value, a, try jsonc.stripJsonc(a, text), .{ .duplicate_field_behavior = .use_last });
    if (!std.mem.eql(u8, tasks.string(raw, "version") orelse "", "2.0.0")) return error.UnsupportedTaskConfiguration;
    const entries = tasks.field(raw, "tasks");
    if (entries != .array) return &.{};
    var result: std.ArrayList(Value) = .empty;
    for (entries.array.items) |entry| {
        if (entry != .object) continue;
        const kind = tasks.string(entry, "type") orelse tasks.string(raw, "type") orelse "shell";
        if (!std.mem.eql(u8, kind, "shell") and !std.mem.eql(u8, kind, "process")) continue;
        const label = tasks.string(entry, "label") orelse continue;
        const command = choose(raw, entry, "command");
        if (command == .null) continue;
        // Do not silently run only the final task of an unported dependency graph.
        if (choose(raw, entry, "dependsOn") != .null) continue;
        const task = customTask(a, raw, entry, folder, folders, kind, label, command) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => {
                std.log.warn("Cannot configure task '{s}': {s}", .{ label, @errorName(err) });
                continue;
            },
        };
        try result.append(a, task);
    }
    return result.items;
}

fn choose(global: Value, local: Value, key: []const u8) Value {
    const os_key = switch (@import("builtin").os.tag) {
        .windows => "windows",
        .macos => "osx",
        else => "linux",
    };
    for ([_]Value{ tasks.field(local, os_key), local, tasks.field(global, os_key), global }) |object| {
        const value = tasks.field(object, key);
        if (value != .null) return value;
    }
    return .null;
}

fn customTask(a: Allocator, global: Value, local: Value, folder: Folder, folders: []const Folder, kind: []const u8, label: []const u8, command: Value) !Value {
    const process = std.mem.eql(u8, kind, "process");
    var execution: std.json.ObjectMap = .empty;
    const resolved_command = try resolveValue(a, command, folder, folders);
    if (process and resolved_command != .string) return error.InvalidTask;
    try execution.put(a, if (process) "process" else "command", resolved_command);
    const args = choose(global, local, "args");
    if (args == .array) try execution.put(a, "args", try resolveValue(a, args, folder, folders));
    const raw_options = choose(global, local, "options");
    var options: std.json.ObjectMap = .empty;
    const cwd = try resolver.resolveWorkspaceVariables(a, tasks.string(raw_options, "cwd") orelse folder.path, folder, folders);
    try options.put(a, "cwd", .{ .string = if (std.fs.path.isAbsolute(cwd)) cwd else try std.fs.path.join(a, &.{ folder.path, cwd }) });
    const env = tasks.field(raw_options, "env");
    if (env == .object) try options.put(a, "env", try resolveValue(a, env, folder, folders));
    const shell = tasks.field(raw_options, "shell");
    if (!process and shell == .object) {
        for ([_][]const u8{ "executable", "args", "quoting" }, [_][]const u8{ "executable", "shellArgs", "shellQuoting" }) |source, dest| {
            const value = tasks.field(shell, source);
            if (value != .null) try options.put(a, dest, try resolveValue(a, value, folder, folders));
        }
    }
    try execution.put(a, "options", .{ .object = options });
    // Workspace custom task identity is scoped to the actual source folder.
    var definition: std.json.ObjectMap = .empty;
    try definition.put(a, "type", .{ .string = kind });
    try definition.put(a, "task", .{ .string = label });
    try definition.put(a, "workspaceFolder", .{ .string = folder.path });
    var source: std.json.ObjectMap = .empty;
    try source.put(a, "extensionId", .{ .string = "$core" });
    try source.put(a, "label", .{ .string = "Workspace" });
    try source.put(a, "scope", try uri.jsonComponents(a, .{ .scheme = "file", .path = .{ .raw = folder.path } }));
    var task: std.json.ObjectMap = .empty;
    try task.put(a, "name", .{ .string = label });
    try task.put(a, "definition", .{ .object = definition });
    try task.put(a, "source", .{ .object = source });
    try task.put(a, "execution", .{ .object = execution });
    const problem_matcher = choose(global, local, "problemMatcher");
    var matchers = std.json.Array.init(a);
    if (problem_matcher == .string) try matchers.append(problem_matcher) else if (problem_matcher == .array) {
        for (problem_matcher.array.items) |matcher| if (matcher == .string) try matchers.append(matcher);
    }
    try task.put(a, "problemMatchers", .{ .array = matchers });
    const group = choose(global, local, "group");
    if (group == .string or group == .object) {
        var group_dto: std.json.ObjectMap = .empty;
        if (if (group == .string) group.string else tasks.string(group, "kind")) |id| {
            try group_dto.put(a, "_id", .{ .string = id });
            const is_default = tasks.field(group, "isDefault");
            try group_dto.put(a, "isDefault", .{ .bool = is_default == .bool and is_default.bool });
            try task.put(a, "group", .{ .object = group_dto });
        }
    }
    const background = choose(global, local, "isBackground");
    try task.put(a, "isBackground", .{ .bool = background == .bool and background.bool });
    if (tasks.string(local, "detail")) |detail| try task.put(a, "detail", .{ .string = detail });
    const presentation = choose(global, local, "presentation");
    if (presentation == .object) {
        var dto: std.json.ObjectMap = .empty;
        const reveal = tasks.string(presentation, "reveal") orelse "always";
        try dto.put(a, "reveal", .{ .integer = if (std.mem.eql(u8, reveal, "never")) 3 else if (std.mem.eql(u8, reveal, "silent")) 2 else 1 });
        const focus = tasks.field(presentation, "focus");
        if (focus == .bool) try dto.put(a, "focus", focus);
        try task.put(a, "presentationOptions", .{ .object = dto });
    }
    return .{ .object = task };
}

fn resolveValue(a: Allocator, value: Value, folder: Folder, folders: []const Folder) !Value {
    return switch (value) {
        .string => .{ .string = try resolver.resolveWorkspaceVariables(a, value.string, folder, folders) },
        .array => blk: {
            var array = std.json.Array.init(a);
            for (value.array.items) |item| try array.append(try resolveValue(a, item, folder, folders));
            break :blk .{ .array = array };
        },
        .object => blk: {
            var object: std.json.ObjectMap = .empty;
            for (value.object.keys(), value.object.values()) |key, item| try object.put(a, key, try resolveValue(a, item, folder, folders));
            break :blk .{ .object = object };
        },
        else => value,
    };
}
