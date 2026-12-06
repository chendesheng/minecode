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
        \\  {"label":"unsupported dependencies","command":"local","dependsOn":"other"}
        \\]}
    , folders[0], &folders);
    try std.testing.expectEqual(@as(usize, 1), parsed.len);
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
