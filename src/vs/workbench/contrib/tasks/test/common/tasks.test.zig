// Typed task model conversion from the JSON DTO exchanged with the host.
const std = @import("std");
const tasks = @import("../../common/tasks.zig");

test "Task: typed process task parses execution, source, group and options" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const value = try std.json.parseFromSliceLeaky(std.json.Value, a,
        \\{"name":"compile","_id":"$core.shell.compile",
        \\ "definition":{"type":"process","task":"compile"},
        \\ "source":{"extensionId":"$core","label":"Workspace","scope":{"path":"/workspace"}},
        \\ "execution":{"process":"zig","args":["build"],"options":{"cwd":"/workspace","env":{"MODE":"debug"}}},
        \\ "group":{"_id":"build","isDefault":true},
        \\ "presentationOptions":{"reveal":"silent","panel":"dedicated","focus":true},
        \\ "runOptions":{"runOn":"folderOpen","instanceLimit":2,"instancePolicy":"silent"},
        \\ "problemMatchers":["$gcc"],"isBackground":true,"detail":"Build it"}
    , .{});
    const task = try tasks.Task.fromJson(a, value);
    try std.testing.expectEqualStrings("compile", task.name);
    try std.testing.expectEqualStrings("$core.shell.compile", task.id.?);
    try std.testing.expectEqual(tasks.TaskSourceKind.workspace, task.source.kind);
    try std.testing.expectEqualStrings("/workspace", task.source.scope_path.?);
    try std.testing.expectEqual(tasks.TaskGroupKind.build, task.group.kind);
    try std.testing.expect(task.group.is_default);
    try std.testing.expectEqual(tasks.RevealKind.silent, task.presentation.reveal);
    try std.testing.expectEqual(tasks.PanelKind.dedicated, task.presentation.panel);
    try std.testing.expect(task.presentation.focus);
    try std.testing.expectEqual(tasks.RunOnOptions.folder_open, task.run_options.run_on);
    try std.testing.expectEqual(@as(?usize, 2), task.run_options.instance_limit);
    try std.testing.expectEqual(tasks.InstancePolicy.silent, task.run_options.instance_policy);
    try std.testing.expectEqual(@as(usize, 1), task.problem_matchers.len);
    try std.testing.expect(task.is_background);
    try std.testing.expectEqualStrings("Build it", task.detail.?);
    switch (task.execution) {
        .process => |exec| {
            try std.testing.expectEqualStrings("zig", exec.process);
            try std.testing.expectEqualStrings("build", exec.args[0].string);
            try std.testing.expectEqualStrings("/workspace", exec.options.cwd.?);
            try std.testing.expectEqualStrings("MODE", exec.options.env[0].key);
        },
        else => return error.WrongExecution,
    }
}

test "Task: typed compound task has no execution and keeps dependency labels" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const value = try std.json.parseFromSliceLeaky(std.json.Value, a,
        \\{"name":"all","definition":{"type":"shell"},"source":{"extensionId":"$core","label":"User"},
        \\ "dependsOn":[{"task":"one"},"two"]}
    , .{});
    const task = try tasks.Task.fromJson(a, value);
    try std.testing.expect(task.execution == .none);
    try std.testing.expectEqual(@as(usize, 2), task.depends_on.len);
    try std.testing.expectEqualStrings("one", task.depends_on[0]);
    try std.testing.expectEqualStrings("two", task.depends_on[1]);
    try std.testing.expect(task.isCompound());
    try std.testing.expectEqual(tasks.TaskSourceKind.user, task.source.kind);
}

test "Task: run options default to prompt and parse newest/oldest policies" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const default_value = try std.json.parseFromSliceLeaky(std.json.Value, a,
        \\{"name":"default","definition":{"type":"shell"}}
    , .{});
    try std.testing.expectEqual(tasks.InstancePolicy.prompt, (try tasks.Task.fromJson(a, default_value)).run_options.instance_policy);

    const newest = try std.json.parseFromSliceLeaky(std.json.Value, a,
        \\{"name":"newest","definition":{"type":"shell"},"runOptions":{"instancePolicy":"terminateNewest","instanceLimit":3}}
    , .{});
    const newest_task = try tasks.Task.fromJson(a, newest);
    try std.testing.expectEqual(tasks.InstancePolicy.terminate_newest, newest_task.run_options.instance_policy);
    try std.testing.expectEqual(@as(?usize, 3), newest_task.run_options.instance_limit);

    const oldest = try std.json.parseFromSliceLeaky(std.json.Value, a,
        \\{"name":"oldest","definition":{"type":"shell"},"runOptions":{"instancePolicy":"terminateOldest"}}
    , .{});
    try std.testing.expectEqual(tasks.InstancePolicy.terminate_oldest, (try tasks.Task.fromJson(a, oldest)).run_options.instance_policy);
}
