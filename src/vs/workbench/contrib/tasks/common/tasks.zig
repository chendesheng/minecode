// Port of KeyedTaskIdentifier and TaskDefinition from
// src/vs/workbench/contrib/tasks/common/tasks.ts.
const std = @import("std");
const support_sort = @import("../../../../../support/sort.zig");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;

pub fn createTaskIdentifier(a: Allocator, external: Value, schema: ?Value) ![]const u8 {
    const kind = string(external, "type") orelse return error.InvalidTaskDefinition;
    var literal: std.json.ObjectMap = .empty;
    if (schema) |definition| {
        try literal.put(a, "type", .{ .string = kind });
        const required = field(definition, "required");
        const properties = field(definition, "properties");
        if (properties == .object) for (properties.object.keys(), properties.object.values()) |key, property| {
            const value = field(external, key);
            if (value != .null) {
                try literal.put(a, key, value);
            } else if (contains(required, key)) {
                const fallback = field(property, "default");
                if (fallback != .null) {
                    try literal.put(a, key, fallback);
                } else {
                    const property_type = string(property, "type") orelse return error.MissingTaskProperty;
                    const entry: Value = if (std.mem.eql(u8, property_type, "boolean")) .{ .bool = false } else if (std.mem.eql(u8, property_type, "number") or std.mem.eql(u8, property_type, "integer")) .{ .integer = 0 } else if (std.mem.eql(u8, property_type, "string")) .{ .string = "" } else return error.MissingTaskProperty;
                    try literal.put(a, key, entry);
                }
            }
        };
    } else {
        for (external.object.keys(), external.object.values()) |key, value| {
            if (!std.mem.eql(u8, key, "_key")) try literal.put(a, key, value);
        }
    }
    var result: std.ArrayList(u8) = .empty;
    try sortedStringify(a, &result, .{ .object = literal });
    return try result.toOwnedSlice(a);
}

fn sortedStringify(a: Allocator, out: *std.ArrayList(u8), value: Value) !void {
    const object = if (value == .array) blk: {
        var map: std.json.ObjectMap = .empty;
        for (value.array.items, 0..) |entry, index| {
            try map.put(a, try std.fmt.allocPrint(a, "{d}", .{index}), entry);
        }
        break :blk map;
    } else if (value == .object) value.object else return error.InvalidTaskDefinition;
    const keys = try a.dupe([]const u8, object.keys());
    support_sort.unstable([]const u8, keys, {}, struct {
        fn lessThan(_: void, lhs: []const u8, rhs: []const u8) bool {
            return std.mem.lessThan(u8, lhs, rhs);
        }
    }.lessThan);
    for (keys) |key| {
        try out.appendSlice(a, key);
        try out.append(a, ',');
        const entry = object.get(key).?;
        switch (entry) {
            .object, .array => try sortedStringify(a, out, entry),
            .string => |text| for (text) |byte| {
                try out.append(a, byte);
                if (byte == ',') try out.append(a, byte);
            },
            else => {
                const text = try std.json.Stringify.valueAlloc(a, entry, .{});
                try out.appendSlice(a, text);
            },
        }
        try out.append(a, ',');
    }
}

pub fn field(value: Value, key: []const u8) Value {
    return if (value == .object) value.object.get(key) orelse .null else .null;
}

pub fn string(value: Value, key: []const u8) ?[]const u8 {
    const entry = field(value, key);
    return if (entry == .string) entry.string else null;
}

fn contains(value: Value, key: []const u8) bool {
    if (value != .array) return false;
    for (value.array.items) |entry| if (entry == .string and std.mem.eql(u8, entry.string, key)) return true;
    return false;
}

test "TaskDefinition: sorted key escapes commas and ignores _key" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const value = try std.json.parseFromSliceLeaky(Value, a,
        \\{"type":"swift","_key":"ignored","command":"a,b","nested":{"z":5,"a":true}}
    , .{});
    try std.testing.expectEqualStrings("command,a,,b,nested,a,true,z,5,,type,swift,", try createTaskIdentifier(a, value, null));
}

test "TaskDefinition: contributed schema filters properties and fills required defaults" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const value = try std.json.parseFromSliceLeaky(Value, a,
        \\{"type":"build","extra":"ignored","name":"Run"}
    , .{});
    const schema = try std.json.parseFromSliceLeaky(Value, a,
        \\{"type":"build","required":["name","enabled","count"],"properties":{"name":{"type":"string"},"enabled":{"type":"boolean"},"count":{"type":"integer","default":3},"optional":{"type":"string"}}}
    , .{});
    try std.testing.expectEqualStrings("count,3,enabled,false,name,Run,type,build,", try createTaskIdentifier(a, value, schema));
}

/// Typed core of upstream's `Task` model. The JSON DTO remains the exchange
/// shape with the extension host; this model is the portable representation
/// consumed by task-service lifecycle checks and is migrated incrementally.
pub const TaskSourceKind = enum { workspace, user, extension, unknown };
pub const TaskGroupKind = enum { none, build, test_group };
pub const TaskGroup = struct {
    kind: TaskGroupKind = .none,
    is_default: bool = false,
    found: bool = false,
};
pub const RunOnOptions = enum { default, folder_open, worktree_created };
pub const InstancePolicy = enum { terminate_newest, terminate_oldest, prompt, warn, silent };
pub const TaskRunOptions = struct {
    reevaluate_on_rerun: bool = true,
    run_on: RunOnOptions = .default,
    instance_limit: ?usize = null,
    instance_policy: InstancePolicy = .prompt,
};
pub const PanelKind = enum { shared, dedicated, new };
pub const RevealKind = enum { always, silent, never };
pub const PresentationOptions = struct {
    reveal: RevealKind = .always,
    echo: bool = true,
    focus: bool = false,
    panel: PanelKind = .shared,
    show_reuse_message: bool = true,
    clear: bool = false,
    close: bool = false,
    group: ?[]const u8 = null,
};
pub const TaskSource = struct {
    kind: TaskSourceKind = .unknown,
    label: ?[]const u8 = null,
    extension_id: ?[]const u8 = null,
    scope_path: ?[]const u8 = null,
};
pub const EnvEntry = struct { key: []const u8, value: ?[]const u8 };
pub const ExecutionOptions = struct {
    cwd: ?[]const u8 = null,
    env: []const EnvEntry = &.{},
    executable: ?[]const u8 = null,
    shell_args: []const Value = &.{},
    has_shell_args: bool = false,
    shell_quoting: ?Value = null,
};
pub const ProcessExecution = struct {
    process: []const u8,
    args: []const Value = &.{},
    options: ExecutionOptions = .{},
};
pub const ShellExecution = struct {
    command: ?[]const u8 = null,
    /// The raw command value, which may be a string or a quoting object/array.
    command_value: Value = .null,
    command_line: ?[]const u8 = null,
    args: []const Value = &.{},
    options: ExecutionOptions = .{},
};
pub const CustomExecution = struct { id: []const u8 };
pub const Execution = union(enum) {
    none,
    process: ProcessExecution,
    shell: ShellExecution,
    custom: CustomExecution,
};
pub const Task = struct {
    name: []const u8,
    id: ?[]const u8 = null,
    definition: Value = .null,
    source: TaskSource = .{},
    execution: Execution = .none,
    group: TaskGroup = .{},
    presentation: PresentationOptions = .{},
    run_options: TaskRunOptions = .{},
    problem_matchers: []const Value = &.{},
    depends_on: []const []const u8 = &.{},
    is_background: bool = false,
    detail: ?[]const u8 = null,
    hide: bool = false,

    pub fn fromJson(a: Allocator, value: Value) !Task {
        if (value != .object) return error.InvalidTask;
        const name = string(value, "name") orelse string(value, "label") orelse return error.InvalidTask;
        var task: Task = .{ .name = name };
        task.id = string(value, "_id");
        task.definition = field(value, "definition");
        task.is_background = boolField(value, "isBackground") orelse false;
        task.detail = string(value, "detail");
        task.hide = boolField(value, "hide") orelse false;
        task.source = parseSource(field(value, "source"));
        task.execution = try parseExecution(a, field(value, "execution"));
        task.group = parseGroup(field(value, "group"));
        task.presentation = parsePresentation(field(value, "presentationOptions"));
        task.run_options = parseRunOptions(field(value, "runOptions"));
        const matchers = field(value, "problemMatchers");
        if (matchers == .array) task.problem_matchers = matchers.array.items;
        const depends = field(value, "dependsOn");
        if (depends == .string) {
            const labels = try a.alloc([]const u8, 1);
            labels[0] = depends.string;
            task.depends_on = labels;
        } else if (depends == .array) {
            var labels: std.ArrayList([]const u8) = .empty;
            for (depends.array.items) |entry| {
                if (entry == .string) try labels.append(a, entry.string) else if (entry == .object) {
                    if (string(entry, "task")) |label| try labels.append(a, label);
                }
            }
            task.depends_on = labels.items;
        }
        return task;
    }

    pub fn isCompound(self: Task) bool {
        return self.execution == .none and self.depends_on.len > 0;
    }
};

fn parseSource(value: Value) TaskSource {
    var source: TaskSource = .{
        .label = string(value, "label"),
        .extension_id = string(value, "extensionId"),
    };
    const scope = field(value, "scope");
    if (scope == .string) source.scope_path = scope.string else if (scope == .object) source.scope_path = string(scope, "path");
    source.kind = if (source.extension_id) |id| blk: {
        if (!std.mem.eql(u8, id, "$core")) break :blk TaskSourceKind.extension;
        if (source.label) |label| if (std.mem.eql(u8, label, "User")) break :blk TaskSourceKind.user;
        break :blk TaskSourceKind.workspace;
    } else TaskSourceKind.unknown;
    return source;
}

fn parseExecution(a: Allocator, value: Value) !Execution {
    if (value != .object) return .none;
    if (field(value, "customExecution") != .null) {
        return .{ .custom = .{ .id = string(value, "customExecution") orelse string(value, "_id") orelse "" } };
    }
    const options = parseExecutionOptions(a, field(value, "options"));
    const args = field(value, "args");
    if (string(value, "process")) |process| {
        return .{ .process = .{
            .process = process,
            .args = if (args == .array) args.array.items else &.{},
            .options = options,
        } };
    }
    if (string(value, "commandLine") != null or string(value, "command") != null) {
        return .{ .shell = .{
            .command = string(value, "command"),
            .command_value = field(value, "command"),
            .command_line = string(value, "commandLine"),
            .args = if (args == .array) args.array.items else &.{},
            .options = options,
        } };
    }
    return .none;
}

fn parseExecutionOptions(a: Allocator, value: Value) ExecutionOptions {
    var options: ExecutionOptions = .{
        .cwd = string(value, "cwd"),
        .executable = string(value, "executable"),
        .shell_quoting = if (field(value, "shellQuoting") != .null) field(value, "shellQuoting") else null,
    };
    const env = field(value, "env");
    if (env == .object) {
        var entries: std.ArrayList(EnvEntry) = .empty;
        for (env.object.keys(), env.object.values()) |key, entry| {
            const text = if (entry == .string) entry.string else null;
            entries.append(a, .{ .key = key, .value = text }) catch return options;
        }
        options.env = entries.items;
    }
    const shell_args = field(value, "shellArgs");
    if (shell_args == .array) {
        options.shell_args = shell_args.array.items;
        options.has_shell_args = true;
    }
    return options;
}

fn parseGroup(value: Value) TaskGroup {
    var group: TaskGroup = .{};
    if (value == .string) {
        group.found = true;
        group.kind = if (std.mem.eql(u8, value.string, "build")) .build else if (std.mem.eql(u8, value.string, "test")) .test_group else .none;
        return group;
    }
    if (value != .object) return group;
    group.found = true;
    const kind = string(value, "_id") orelse string(value, "kind") orelse "none";
    group.kind = if (std.mem.eql(u8, kind, "build")) .build else if (std.mem.eql(u8, kind, "test")) .test_group else .none;
    group.is_default = boolField(value, "isDefault") orelse false;
    return group;
}

fn parsePresentation(value: Value) PresentationOptions {
    var presentation: PresentationOptions = .{};
    if (value != .object) return presentation;
    if (string(value, "reveal")) |reveal| presentation.reveal = if (std.mem.eql(u8, reveal, "silent")) .silent else if (std.mem.eql(u8, reveal, "never")) .never else .always;
    if (string(value, "panel")) |panel| presentation.panel = if (std.mem.eql(u8, panel, "dedicated")) .dedicated else if (std.mem.eql(u8, panel, "new")) .new else .shared;
    presentation.echo = boolField(value, "echo") orelse presentation.echo;
    presentation.focus = boolField(value, "focus") orelse presentation.focus;
    presentation.show_reuse_message = boolField(value, "showReuseMessage") orelse presentation.show_reuse_message;
    presentation.clear = boolField(value, "clear") orelse presentation.clear;
    presentation.close = boolField(value, "close") orelse presentation.close;
    presentation.group = string(value, "group");
    return presentation;
}

fn parseRunOptions(value: Value) TaskRunOptions {
    var options: TaskRunOptions = .{};
    if (value != .object) return options;
    options.reevaluate_on_rerun = boolField(value, "reevaluateOnRerun") orelse options.reevaluate_on_rerun;
    if (string(value, "runOn")) |run_on| options.run_on = if (std.mem.eql(u8, run_on, "folderOpen")) .folder_open else if (std.mem.eql(u8, run_on, "worktreeCreated")) .worktree_created else .default;
    const limit = field(value, "instanceLimit");
    if (limit == .integer and limit.integer > 0) options.instance_limit = @intCast(limit.integer);
    if (string(value, "instancePolicy")) |policy| options.instance_policy =
        if (std.mem.eql(u8, policy, "silent")) .silent else if (std.mem.eql(u8, policy, "warn")) .warn else if (std.mem.eql(u8, policy, "terminateNewest")) .terminate_newest else if (std.mem.eql(u8, policy, "terminateOldest")) .terminate_oldest else .prompt;
    return options;
}

fn boolField(value: Value, key: []const u8) ?bool {
    const entry = field(value, key);
    return if (entry == .bool) entry.bool else null;
}
