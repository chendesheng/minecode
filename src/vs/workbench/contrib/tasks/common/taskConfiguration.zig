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
    // The workspace file's `tasks` property is an external task-runner
    // configuration. Accept both the full `{version,tasks}` object and a bare
    // array, matching the two forms accepted by upstream.
    if (workspace.configuration) |workspace_path| {
        const bytes = std.Io.Dir.cwd().readFileAlloc(io, workspace_path, a, .unlimited) catch |err| switch (err) {
            error.FileNotFound => null,
            else => return err,
        };
        if (bytes) |text| {
            const raw = std.json.parseFromSliceLeaky(Value, a, try jsonc.stripJsonc(a, text), .{ .duplicate_field_behavior = .use_last }) catch null;
            if (raw) |root| {
                const section = tasks.field(root, "tasks");
                if (section == .object or section == .array) {
                    var synthetic: std.json.ObjectMap = .empty;
                    if (section == .object) {
                        for (section.object.keys(), section.object.values()) |key, entry| try synthetic.put(a, key, entry);
                    } else {
                        try synthetic.put(a, "version", .{ .string = "2.0.0" });
                        try synthetic.put(a, "tasks", section);
                    }
                    const root_object: Value = .{ .object = synthetic };
                    if (folders.len > 0) {
                        const parsed = parse(a, try std.json.Stringify.valueAlloc(a, root_object, .{}), folders[0], folders) catch |err| switch (err) {
                            error.OutOfMemory => return err,
                            else => &.{},
                        };
                        for (parsed) |task| {
                            if (task == .object) {
                                if (task.object.getPtr("source")) |source| {
                                    if (source.* == .object) try source.object.put(a, "label", .{ .string = "Workspace" });
                                }
                            }
                            try result.append(a, task);
                        }
                    }
                }
            }
        }
    }
    return result.items;
}

pub fn parse(a: Allocator, text: []const u8, folder: Folder, folders: []const Folder) ![]const Value {
    const raw = try std.json.parseFromSliceLeaky(Value, a, try jsonc.stripJsonc(a, text), .{ .duplicate_field_behavior = .use_last });
    const version = tasks.string(raw, "version") orelse return error.UnsupportedTaskConfiguration;
    if (std.mem.eql(u8, version, "2.0.0")) return parseV2(a, raw, folder, folders);
    if (std.mem.eql(u8, version, "1.0.0")) return parseLegacy(a, raw, folder, folders, true);
    if (std.mem.eql(u8, version, "0.1.0")) return parseLegacy(a, raw, folder, folders, false);
    return error.UnsupportedTaskConfiguration;
}

fn parseV2(a: Allocator, raw: Value, folder: Folder, folders: []const Folder) ![]const Value {
    const entries = tasks.field(raw, "tasks");
    if (entries != .array) return &.{};
    const inputs = tasks.field(raw, "inputs");
    var result: std.ArrayList(Value) = .empty;
    for (entries.array.items) |entry| {
        if (entry != .object) continue;
        const kind_value = choose(raw, entry, "type");
        const kind = if (kind_value == .string) kind_value.string else "shell";
        if (!std.mem.eql(u8, kind, "shell") and !std.mem.eql(u8, kind, "process")) continue;
        const label = tasks.string(entry, "label") orelse continue;
        const command = choose(raw, entry, "command");
        if (command == .null) {
            const depends_on = choose(raw, entry, "dependsOn");
            if (depends_on == .null) continue;
            var compound = compoundTask(a, raw, entry, folder, kind, label) catch |err| {
                std.log.warn("Cannot configure task '{s}': {s}", .{ label, @errorName(err) });
                continue;
            };
            if (inputs == .array) try compound.object.put(a, "__inputs", inputs);
            try result.append(a, compound);
            continue;
        }
        var task = customTask(a, raw, entry, folder, folders, kind, label, command) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => {
                std.log.warn("Cannot configure task '{s}': {s}", .{ label, @errorName(err) });
                continue;
            },
        };
        if (inputs == .array) try task.object.put(a, "__inputs", inputs);
        try result.append(a, task);
    }
    return result.items;
}

/// Converts the legacy 1.0.0/0.1.0 command-task shape into the same internal
/// 2.0 DTO consumed by selection and execution. OS-specific overrides, custom
/// problem matcher objects and full `taskSelector` inheritance remain limited.
fn parseLegacy(a: Allocator, raw: Value, folder: Folder, folders: []const Folder, v1: bool) ![]const Value {
    const entries = tasks.field(raw, "tasks");
    var result: std.ArrayList(Value) = .empty;
    const empty_root: std.json.ObjectMap = .empty;
    const global: Value = .{ .object = empty_root };
    const global_command_value = choose(raw, raw, "command");
    const global_command = if (global_command_value == .string) global_command_value.string else null;
    const global_shell_value = choose(raw, raw, "isShellCommand");
    const global_is_shell = if (global_shell_value == .bool) global_shell_value.bool else false;
    const global_args = tasks.field(raw, "args");
    const global_options = tasks.field(raw, "options");
    const global_matcher = choose(raw, raw, "problemMatcher");
    const global_show_output = tasks.field(raw, "showOutput");
    const global_echo = tasks.field(raw, "echoCommand");
    var task_entries = entries;
    if (entries != .array) {
        const default_command = global_command orelse return result.items;
        var default_entry: std.json.ObjectMap = .empty;
        try default_entry.put(a, "taskName", .{ .string = default_command });
        try default_entry.put(a, "command", .{ .string = default_command });
        try default_entry.put(a, "suppressTaskName", .{ .bool = true });
        try default_entry.put(a, "isBuildCommand", .{ .bool = true });
        var array = std.json.Array.init(a);
        try array.append(.{ .object = default_entry });
        task_entries = .{ .array = array };
    }
    {
        for (task_entries.array.items) |entry| {
            if (entry != .object) continue;
            const label = tasks.string(entry, "taskName") orelse tasks.string(entry, "label") orelse continue;
            const entry_command = tasks.string(entry, "command");
            const command = entry_command orelse global_command orelse label;
            const is_shell = boolField(entry, "isShellCommand") orelse global_is_shell;
            var synthetic: std.json.ObjectMap = .empty;
            try synthetic.put(a, "label", .{ .string = label });
            try synthetic.put(a, "type", .{ .string = if (is_shell) "shell" else "process" });
            try synthetic.put(a, "command", .{ .string = command });
            var args = std.json.Array.init(a);
            const entry_args = tasks.field(entry, "args");
            if (global_args == .array) {
                for (global_args.array.items) |arg| try args.append(arg);
            }
            const entry_has_command = tasks.string(entry, "command") != null;
            const suppress = boolField(entry, "suppressTaskName") orelse boolField(raw, "suppressTaskName") orelse entry_has_command;
            if (!suppress) {
                const selector = tasks.string(entry, "taskSelector") orelse tasks.string(raw, "taskSelector");
                if (selector) |prefix| {
                    try args.append(.{ .string = try std.fmt.allocPrint(a, "{s}{s}", .{ prefix, label }) });
                } else {
                    try args.append(.{ .string = label });
                }
            }
            if (entry_args == .array) {
                for (entry_args.array.items) |arg| try args.append(arg);
            }
            if (args.items.len > 0) try synthetic.put(a, "args", .{ .array = args });
            const options = tasks.field(entry, "options");
            if (options == .object) {
                try synthetic.put(a, "options", options);
            } else if (global_options == .object) {
                try synthetic.put(a, "options", global_options);
            }
            const matcher = choose(raw, entry, "problemMatcher");
            if (matcher != .null) {
                try synthetic.put(a, "problemMatcher", matcher);
            } else if (global_matcher != .null) {
                try synthetic.put(a, "problemMatcher", global_matcher);
            }
            const build = boolField(entry, "isBuildCommand") orelse (!v1 and label.len > 0);
            const is_test = boolField(entry, "isTestCommand") orelse false;
            if (build or is_test) {
                var group: std.json.ObjectMap = .empty;
                try group.put(a, "kind", .{ .string = if (build) "build" else "test" });
                try group.put(a, "isDefault", .{ .bool = boolField(entry, "isDefaultBuildCommand") orelse (build and !v1) });
                try synthetic.put(a, "group", .{ .object = group });
            }
            var presentation: std.json.ObjectMap = .empty;
            const show_output = choose(raw, entry, "showOutput");
            const reveal: i64 = if (show_output == .bool and !show_output.bool)
                3
            else if (show_output == .string and std.mem.eql(u8, show_output.string, "silent"))
                2
            else if (show_output == .string and std.mem.eql(u8, show_output.string, "never"))
                3
            else if (global_show_output == .bool and !global_show_output.bool)
                3
            else
                1;
            try presentation.put(a, "reveal", .{ .integer = reveal });
            const echo = tasks.field(entry, "echoCommand");
            if (echo == .bool) {
                try presentation.put(a, "echo", echo);
            } else if (global_echo == .bool) {
                try presentation.put(a, "echo", global_echo);
            }
            try synthetic.put(a, "presentation", .{ .object = presentation });
            const watching = tasks.field(entry, "isWatching");
            if (watching == .bool) try synthetic.put(a, "isBackground", watching);
            const task = customTask(a, global, .{ .object = synthetic }, folder, folders, if (is_shell) "shell" else "process", label, .{ .string = command }) catch continue;
            try result.append(a, task);
        }
    }
    return result.items;
}

fn boolField(value: Value, key: []const u8) ?bool {
    const field_value = tasks.field(value, key);
    return if (field_value == .bool) field_value.bool else null;
}

/// A task with only `dependsOn` (a compound task) has no execution of its
/// own. It is represented without an `execution` field so the task service can
/// complete it after its dependencies instead of launching a terminal.
fn compoundTask(a: Allocator, global: Value, local: Value, folder: Folder, kind: []const u8, label: []const u8) !Value {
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
    try task.put(a, "dependsOn", choose(global, local, "dependsOn"));
    const depends_order = choose(global, local, "dependsOrder");
    if (depends_order != .null) try task.put(a, "dependsOrder", depends_order);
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
    const run_options = choose(global, local, "runOptions");
    if (run_options == .object) {
        var dto: std.json.ObjectMap = .empty;
        for ([_][]const u8{ "reevaluateOnRerun", "runOn", "instanceLimit", "instancePolicy" }) |key| {
            const value = tasks.field(run_options, key);
            if (value != .null) try dto.put(a, key, value);
        }
        try task.put(a, "runOptions", .{ .object = dto });
    }
    try task.put(a, "isBackground", .{ .bool = false });
    return .{ .object = task };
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
    if (problem_matcher == .string) {
        try matchers.append(problem_matcher);
    } else if (problem_matcher == .array) {
        for (problem_matcher.array.items) |matcher| {
            if (matcher == .string or matcher == .object) try matchers.append(matcher);
        }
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
    const depends_on = choose(global, local, "dependsOn");
    if (depends_on != .null) try task.put(a, "dependsOn", depends_on);
    const depends_order = choose(global, local, "dependsOrder");
    if (depends_order == .string) try task.put(a, "dependsOrder", depends_order);
    const run_options = choose(global, local, "runOptions");
    if (run_options == .object) {
        var dto: std.json.ObjectMap = .empty;
        for ([_][]const u8{ "reevaluateOnRerun", "runOn", "instanceLimit", "instancePolicy" }) |key| {
            const value = tasks.field(run_options, key);
            if (value != .null) try dto.put(a, key, value);
        }
        try task.put(a, "runOptions", .{ .object = dto });
    }
    if (tasks.string(local, "detail")) |detail| try task.put(a, "detail", .{ .string = detail });
    const presentation = choose(global, local, "presentation");
    if (presentation == .object) {
        var dto: std.json.ObjectMap = .empty;
        const reveal = tasks.string(presentation, "reveal") orelse "always";
        try dto.put(a, "reveal", .{ .integer = if (std.mem.eql(u8, reveal, "never")) 3 else if (std.mem.eql(u8, reveal, "silent")) 2 else 1 });
        for ([_][]const u8{ "echo", "focus", "panel", "showReuseMessage", "clear", "close", "group" }) |key| {
            const value = tasks.field(presentation, key);
            if (value != .null) try dto.put(a, key, value);
        }
        try task.put(a, "presentationOptions", .{ .object = dto });
    }
    const detail = choose(global, local, "detail");
    if (detail == .string) try task.put(a, "detail", detail);
    const hide = choose(global, local, "hide");
    if (hide == .bool) try task.put(a, "hide", hide);
    const icon = choose(global, local, "icon");
    if (icon == .object) try task.put(a, "icon", icon);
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
