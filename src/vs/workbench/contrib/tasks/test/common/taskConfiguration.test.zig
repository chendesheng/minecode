// Workspace custom task cases for `tasks/test/common/taskConfiguration.test.ts`.
const std = @import("std");
const configuration = @import("../../common/taskConfiguration.zig");
const task = @import("../../common/tasks.zig");
const terminal = @import("../../browser/terminalTaskSystem.zig");

test "TaskConfiguration: load tasks only from the Minecode directory" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const WorkspaceContext = @import("../../../../services/workspaces/common/workspaceContextService.zig").WorkspaceContextService;
    const workspace = try WorkspaceContext.initWithFolders(a, "test", &.{root});
    defer workspace.deinit();
    const contents = "{\"version\":\"2.0.0\",\"tasks\":[{\"label\":\"Build\",\"command\":\"zig build\"}]}";
    try tmp.dir.createDirPath(io, ".vscode");
    try tmp.dir.writeFile(io, .{ .sub_path = ".vscode/tasks.json", .data = contents });
    try std.testing.expectEqual(@as(usize, 0), (try configuration.load(a, io, workspace)).len);

    try tmp.dir.createDirPath(io, ".minecode");
    try tmp.dir.writeFile(io, .{ .sub_path = ".minecode/tasks.json", .data = contents });
    const loaded = try configuration.load(a, io, workspace);
    try std.testing.expectEqual(@as(usize, 1), loaded.len);
    try std.testing.expectEqualStrings("Build", task.string(loaded[0], "name").?);
}

test "TaskConfiguration: generated .NET process task resolves its folder and exact argv" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", a);
    const folder: @import("../../../../services/configurationResolver/common/variableResolver.zig").Folder = .{ .path = path, .name = "project" };
    const parsed = try configuration.parse(a,
        \\{
        \\  // The C# extension generates this process task.
        \\  "version": "2.0.0",
        \\  "tasks": [
        \\    { "label": "build", "command": "dotnet", "type": "process",
        \\      "args": ["build", "${workspaceFolder}/App/Probe.csproj", "/property:GenerateFullPaths=true"],
        \\      "problemMatcher": "$msCompile", "group": {"kind":"build", "isDefault": true},
        \\    },
        \\  ],
        \\}
    , folder, &.{folder});
    try std.testing.expectEqual(@as(usize, 1), parsed.len);
    const launch = try terminal.launchConfig(a, parsed[0], "/bin/sh");
    try std.testing.expectEqualStrings("build", launch.name.?);
    try std.testing.expectEqualStrings("dotnet", launch.shell.?);
    try std.testing.expectEqualStrings(path, launch.cwd.?);
    try std.testing.expectEqual(@as(usize, 3), launch.args.?.len);
    try std.testing.expectEqualStrings("build", launch.args.?[0]);
    try std.testing.expectEqualStrings(try std.fmt.allocPrint(a, "{s}/App/Probe.csproj", .{path}), launch.args.?[1]);
    try std.testing.expectEqualStrings("/property:GenerateFullPaths=true", launch.args.?[2]);
    try std.testing.expectEqualStrings("$msCompile", task.field(parsed[0], "problemMatchers").array.items[0].string);
    try std.testing.expectEqualStrings("$core", task.string(task.field(parsed[0], "source"), "extensionId").?);
    try std.testing.expect(task.field(task.field(parsed[0], "group"), "isDefault").bool);
}

test "TaskConfiguration: task OS override precedes global command and named folder is resolved" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", a);
    const other = try std.fs.path.join(a, &.{ path, "library" });
    const folders = [_]@import("../../../../services/configurationResolver/common/variableResolver.zig").Folder{ .{ .path = path, .name = "app" }, .{ .path = other, .name = "library" } };
    const parsed = try configuration.parse(a,
        \\{"version":"2.0.0","type":"process","command":"global","args":["global"], "tasks":[
        \\  {"label":"run","command":"local","options":{"cwd":"${workspaceFolder:library}"},
        \\   "osx":{"command":"mac"}, "windows":{"command":"win"}, "linux":{"command":"linux"}},
        \\  {"label":"dependent","command":"local","dependsOn":"run"}
        \\]}
    , folders[0], &folders);
    try std.testing.expectEqual(@as(usize, 2), parsed.len);
    try std.testing.expectEqualStrings("run", task.string(parsed[1], "dependsOn").?);
    const launch = try terminal.launchConfig(a, parsed[0], "/bin/sh");
    const expected = switch (@import("builtin").os.tag) {
        .macos => "mac",
        .windows => "win",
        else => "linux",
    };
    try std.testing.expectEqualStrings(expected, launch.shell.?);
    try std.testing.expectEqualStrings(other, launch.cwd.?);
    try std.testing.expectEqualStrings("global", launch.args.?[0]);
}

test "TaskConfiguration: workspace file tasks section is loaded" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const workspace_file = try std.fs.path.join(a, &.{ root, "tasks.code-workspace" });
    try tmp.dir.writeFile(io, .{
        .sub_path = "tasks.code-workspace",
        .data =
        \\{"folders":[{"path":"."}],"tasks":{"version":"2.0.0","tasks":[{"label":"workspace task","type":"shell","command":"echo ws"}]}}
        ,
    });
    const WorkspaceContext = @import("../../../../services/workspaces/common/workspaceContextService.zig").WorkspaceContextService;
    const workspace = try WorkspaceContext.initWithFolders(a, "test", &.{root});
    defer workspace.deinit();
    try workspace.setConfiguration(workspace_file);
    const loaded = try configuration.load(a, io, workspace);
    try std.testing.expectEqual(@as(usize, 1), loaded.len);
    try std.testing.expectEqualStrings("workspace task", task.string(loaded[0], "name").?);
    try std.testing.expectEqualStrings("Workspace", task.string(task.field(loaded[0], "source"), "label").?);
}

test "TaskConfiguration: legacy 1.0 shell command task converts to the internal task shape" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const folder: @import("../../../../services/configurationResolver/common/variableResolver.zig").Folder = .{ .path = "/workspace", .name = "workspace" };
    const parsed = try configuration.parse(a,
        \\{"version":"1.0.0","command":"echo","isShellCommand":true,"args":["hello"],
        \\ "tasks":[{"taskName":"greet","isBuildCommand":true,"args":["world"]}]}
    , folder, &.{folder});
    try std.testing.expectEqual(@as(usize, 1), parsed.len);
    try std.testing.expectEqualStrings("greet", task.string(parsed[0], "name").?);
    try std.testing.expectEqualStrings("echo", task.string(task.field(parsed[0], "execution"), "command").?);
    const args = task.field(task.field(parsed[0], "execution"), "args").array.items;
    try std.testing.expectEqual(@as(usize, 3), args.len);
    try std.testing.expectEqualStrings("hello", args[0].string);
    try std.testing.expectEqualStrings("greet", args[1].string);
    try std.testing.expectEqualStrings("world", args[2].string);
    try std.testing.expectEqualStrings("build", task.string(task.field(parsed[0], "group"), "_id").?);
}

test "TaskConfiguration: legacy 0.1 command task defaults to a process build task" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const folder: @import("../../../../services/configurationResolver/common/variableResolver.zig").Folder = .{ .path = "/workspace", .name = "workspace" };
    const parsed = try configuration.parse(a,
        \\{"version":"0.1.0","command":"tsc","tasks":[{"taskName":"tsc"}]}
    , folder, &.{folder});
    try std.testing.expectEqual(@as(usize, 1), parsed.len);
    try std.testing.expectEqualStrings("tsc", task.string(parsed[0], "name").?);
    try std.testing.expectEqualStrings("tsc", task.string(task.field(parsed[0], "execution"), "process").?);
    try std.testing.expectEqualStrings("build", task.string(task.field(parsed[0], "group"), "_id").?);
}

test "TaskConfiguration: dependsOn-only compound task has no execution" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const folder: @import("../../../../services/configurationResolver/common/variableResolver.zig").Folder = .{ .path = "/workspace", .name = "workspace" };
    const parsed = try configuration.parse(a,
        \\{"version":"2.0.0","tasks":[
        \\ {"label":"all","dependsOn":["one","two"]},
        \\ {"label":"one","type":"shell","command":"echo one"}]}
    , folder, &.{folder});
    try std.testing.expectEqual(@as(usize, 2), parsed.len);
    var compound: ?std.json.Value = null;
    for (parsed) |entry| if (std.mem.eql(u8, task.string(entry, "name").?, "all")) {
        compound = entry;
    };
    try std.testing.expect(compound != null);
    try std.testing.expectEqual(std.json.Value.null, task.field(compound.?, "execution"));
    const depends = task.field(compound.?, "dependsOn");
    try std.testing.expectEqual(@as(usize, 2), depends.array.items.len);
}

test "TaskConfiguration: presentation, detail, hide and icon are preserved" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const folder: @import("../../../../services/configurationResolver/common/variableResolver.zig").Folder = .{ .path = "/workspace", .name = "workspace" };
    const parsed = try configuration.parse(a,
        \\{"version":"2.0.0","tasks":[{"label":"lint","type":"shell","command":"lint",
        \\ "detail":"Run the linter","hide":true,"icon":{"id":"check","color":"green"},
        \\ "presentation":{"reveal":"silent","focus":true,"echo":false,"panel":"dedicated",
        \\ "showReuseMessage":false,"clear":true,"close":true,"group":"lint"}}]}
    , folder, &.{folder});
    try std.testing.expectEqual(@as(usize, 1), parsed.len);
    try std.testing.expectEqualStrings("Run the linter", task.string(parsed[0], "detail").?);
    try std.testing.expect(task.field(parsed[0], "hide").bool);
    const presentation = task.field(parsed[0], "presentationOptions");
    try std.testing.expectEqual(@as(i64, 2), task.field(presentation, "reveal").integer);
    try std.testing.expect(task.field(presentation, "focus").bool);
    try std.testing.expect(!task.field(presentation, "echo").bool);
    try std.testing.expectEqualStrings("dedicated", task.string(presentation, "panel").?);
    try std.testing.expect(!task.field(presentation, "showReuseMessage").bool);
    try std.testing.expect(task.field(presentation, "clear").bool);
    try std.testing.expect(task.field(presentation, "close").bool);
    try std.testing.expectEqualStrings("lint", task.string(presentation, "group").?);
    try std.testing.expectEqualStrings("check", task.string(task.field(parsed[0], "icon"), "id").?);
}

test "TaskConfiguration: OS-specific type overrides the task type" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const folder: @import("../../../../services/configurationResolver/common/variableResolver.zig").Folder = .{ .path = "/workspace", .name = "workspace" };
    const os_key = switch (@import("builtin").os.tag) {
        .windows => "windows",
        .macos => "osx",
        else => "linux",
    };
    const json = try std.fmt.allocPrint(a,
        \\{{"version":"2.0.0","tasks":[{{"label":"run","type":"shell","command":"echo hi","{s}":{{"type":"process"}}}}]}}
    , .{os_key});
    const parsed = try configuration.parse(a, json, folder, &.{folder});
    try std.testing.expectEqual(@as(usize, 1), parsed.len);
    try std.testing.expectEqualStrings("echo hi", task.string(task.field(parsed[0], "execution"), "process").?);
}

test "TaskConfiguration: command display reflects shell and process executions" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const folder: @import("../../../../services/configurationResolver/common/variableResolver.zig").Folder = .{ .path = "/workspace", .name = "workspace" };
    const parsed = try configuration.parse(a,
        \\{"version":"2.0.0","tasks":[
        \\ {"label":"shell","type":"shell","command":"echo","args":["hello"]},
        \\ {"label":"process","type":"process","command":"zig","args":["build"] }]}
    , folder, &.{folder});
    try std.testing.expectEqualStrings("echo hello", (try terminal.commandDisplay(a, parsed[0])).?);
    try std.testing.expectEqualStrings("zig build", (try terminal.commandDisplay(a, parsed[1])).?);
}

test "TaskConfiguration: legacy OS override changes the converted command" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const folder: @import("../../../../services/configurationResolver/common/variableResolver.zig").Folder = .{ .path = "/workspace", .name = "workspace" };
    const os_key = switch (@import("builtin").os.tag) {
        .windows => "windows",
        .macos => "osx",
        else => "linux",
    };
    const json = try std.fmt.allocPrint(a,
        \\{{"version":"1.0.0","command":"echo","isShellCommand":true,"{s}":{{"command":"platform-echo"}},
        \\ "tasks":[{{"taskName":"run","isBuildCommand":true}}]}}
    , .{os_key});
    const parsed = try configuration.parse(a, json, folder, &.{folder});
    try std.testing.expectEqual(@as(usize, 1), parsed.len);
    try std.testing.expectEqualStrings("platform-echo", task.string(task.field(parsed[0], "execution"), "command").?);
}

test "TaskConfiguration: legacy taskSelector prefixes the merged task name" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const folder: @import("../../../../services/configurationResolver/common/variableResolver.zig").Folder = .{ .path = "/workspace", .name = "workspace" };
    const parsed = try configuration.parse(a,
        \\{"version":"1.0.0","command":"msbuild","taskSelector":"/t:","tasks":[{"taskName":"Build"}]}
    , folder, &.{folder});
    const args = task.field(task.field(parsed[0], "execution"), "args").array.items;
    try std.testing.expectEqual(@as(usize, 1), args.len);
    try std.testing.expectEqualStrings("/t:Build", args[0].string);
}

test "TaskConfiguration: legacy global command synthesizes a default build task" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const folder: @import("../../../../services/configurationResolver/common/variableResolver.zig").Folder = .{ .path = "/workspace", .name = "workspace" };
    const parsed = try configuration.parse(a,
        \\{"version":"0.1.0","command":"tsc"}
    , folder, &.{folder});
    try std.testing.expectEqual(@as(usize, 1), parsed.len);
    try std.testing.expectEqualStrings("tsc", task.string(parsed[0], "name").?);
    try std.testing.expectEqualStrings("tsc", task.string(task.field(parsed[0], "execution"), "process").?);
    try std.testing.expectEqualStrings("build", task.string(task.field(parsed[0], "group"), "_id").?);
    try std.testing.expect(task.field(task.field(parsed[0], "execution"), "args") == .null);
}
