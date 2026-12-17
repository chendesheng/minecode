// Terminal integration tests for the provider and picker contracts in
// `src/vs/workbench/contrib/tasks/browser/abstractTaskService.ts`.
const std = @import("std");
const AbstractTaskService = @import("../../browser/abstractTaskService.zig").AbstractTaskService;
const ExtensionDescription = @import("../../../../services/extensions/common/extensionHostManager.zig").ExtensionDescription;
const CommandRegistry = @import("../../../../browser/commands.zig").CommandRegistry;
const QuickInputService = @import("../../../../../platform/quickinput/browser/quickInputService.zig").QuickInputService;
const QuickPick = @import("../../../../../platform/quickinput/browser/quickInput.zig").QuickPick;

test "Run Task activates its type, requests contributed tasks and runs the selected execution" {
    const Host = struct {
        ran: bool = false,
        activations: usize = 0,
        changes: usize = 0,
        serial: ?std.Io = null,
        activation_ready: std.Io.Event = .unset,
        owner_thread: std.Thread.Id,
        fn show(_: *anyopaque, _: *QuickPick) !void {}
        fn hide(_: *anyopaque) void {}
        fn activate(context: *anyopaque, _: std.mem.Allocator, event: []const u8) !void {
            const self: *@This() = @ptrCast(@alignCast(context));
            try std.testing.expectEqualStrings("onTaskType:build", event);
            self.activations += 1;
            if (self.serial) |io| {
                try self.activation_ready.wait(io);
                try std.testing.expectEqual(self.owner_thread, std.Thread.getCurrentId());
            }
        }
        fn provide(context: *anyopaque, arena: std.mem.Allocator, valid_types: std.json.Value) ![]const std.json.Value {
            const self: *@This() = @ptrCast(@alignCast(context));
            try std.testing.expectEqual(@as(usize, 1), self.activations);
            try std.testing.expect(valid_types.object.get("build").?.bool);
            const tasks = try std.json.parseFromSliceLeaky(std.json.Value, arena,
                \\[{"name":"Compile","definition":{"type":"build"},"source":{"extensionId":"test.tasks","label":"build","scope":2},"execution":{"process":"zig","args":["build"],"options":{"cwd":"/example"}}},
                \\ {"name":"Wrong type","definition":{"type":"other"},"source":{"extensionId":"test.tasks","label":"build","scope":2},"execution":{"process":"zig","args":["build"],"options":{"cwd":"/example"}}}]
            , .{});
            return tasks.array.items;
        }
        fn run(context: *anyopaque, arena: std.mem.Allocator, task: std.json.Value) !?*@import("../../../terminal/browser/terminalInstance.zig").TerminalInstance {
            const self: *@This() = @ptrCast(@alignCast(context));
            const config = try @import("../../browser/terminalTaskSystem.zig").launchConfig(arena, task, "/bin/bash");
            try std.testing.expectEqualStrings("Compile", config.name.?);
            try std.testing.expectEqualStrings("zig", config.shell.?);
            try std.testing.expectEqual(@as(usize, 1), config.args.?.len);
            try std.testing.expectEqualStrings("build", config.args.?[0]);
            try std.testing.expectEqualStrings("/example", config.cwd.?);
            self.ran = true;
            return null;
        }
        fn changed(_: void, self: *@This()) !void {
            self.changes += 1;
        }
    };
    const allocator = std.testing.allocator;
    var runtime = try @import("ui").WorkerIo.init(allocator, std.testing.io, .{});
    defer runtime.deinit();
    var window = @import("../../../../../base/common/windowDispatch.zig").Queue.initWithWorkerIo(&runtime);
    for ([_]bool{ false, true }) |deferred| {
        var host: Host = .{ .serial = if (deferred) window.io else null, .owner_thread = std.Thread.getCurrentId() };
        var commands = CommandRegistry.init(allocator);
        defer commands.deinit();
        const input = try QuickInputService.init(allocator, std.testing.io, .{ .context = &host, .show = Host.show, .hide = Host.hide });
        defer input.deinit();
        const manifest = try std.json.parseFromSlice(std.json.Value, allocator,
            \\{"contributes":{"taskDefinitions":[{"type":"build"}]}}
        , .{});
        defer manifest.deinit();
        const extension = ExtensionDescription{ .path = "", .parsed = manifest, .manifest = manifest.value, .identifier = "test.tasks", .activation_events = &.{} };
        var service: AbstractTaskService = undefined;
        try service.init(allocator, &commands, input, &.{extension}, .{ .context = &host, .window = if (deferred) &window else null, .activate = Host.activate, .run_terminal = Host.run });
        defer service.deinit();
        const listener = try service.on_did_change_task_providers.listen(&host, Host.changed);
        defer service.on_did_change_task_providers.unlisten(listener);
        {
            const registration = try service.interface().registerTaskProvider(.{ .context = &host, .provide_tasks = Host.provide }, "build");
            defer registration.dispose();
            try commands.execute("workbench.action.tasks.runTask");
            if (deferred) {
                @import("../../../../../base/common/timeCompat.zig").sleepMillis(std.testing.io, 20);
                _ = window.dispatch(@import("../../../../../base/common/timeCompat.zig").milliTimestamp(std.testing.io));
            }
            const picker = input.pickerRef();
            try std.testing.expectEqualStrings("build", picker.items.items[0].item.id);
            picker.accept();
            if (deferred) {
                const clock = @import("../../../../../base/common/timeCompat.zig");
                try std.testing.expect(service.pending != null);
                try std.testing.expect(!input.isVisible());
                _ = window.dispatch(clock.milliTimestamp(std.testing.io));
                try std.testing.expectEqual(@as(usize, 1), host.activations);
                try std.testing.expect(!input.isVisible());
                host.activation_ready.set(window.io);
                const deadline = clock.milliTimestamp(std.testing.io) + 5000;
                while (service.pending != null and clock.milliTimestamp(std.testing.io) < deadline) {
                    _ = window.dispatch(clock.milliTimestamp(std.testing.io));
                    std.testing.io.sleep(.fromMilliseconds(1), .awake) catch {};
                }
                try std.testing.expect(service.pending == null);
            }
            try std.testing.expectEqual(@as(usize, 1), picker.items.items.len);
            try std.testing.expectEqualStrings("Compile", picker.items.items[0].item.label);
            picker.accept();
            try std.testing.expect(host.ran);
        }
        try std.testing.expectEqual(@as(usize, 2), host.changes);
    }
}

test "Disposing tasks removes all owned commands and keeps replacement handlers" {
    const Host = struct {
        fn show(_: *anyopaque, _: *QuickPick) !void {}
        fn hide(_: *anyopaque) void {}
        fn run(_: *anyopaque) !void {}
    };
    var host = Host{};
    const a = std.testing.allocator;
    var commands = CommandRegistry.init(a);
    defer commands.deinit();
    const input = try QuickInputService.init(a, std.testing.io, .{ .context = &host, .show = Host.show, .hide = Host.hide });
    defer input.deinit();
    const id = "workbench.action.tasks.runTask";
    {
        var service: AbstractTaskService = undefined;
        try service.init(a, &commands, input, &.{}, .{ .context = &host });
        defer service.deinit();
        try std.testing.expect(commands.get("workbench.action.tasks.configureDefaultTestTask") != null);
        try commands.registerCommand(.{ .id = id, .context = &host, .run = Host.run }, .{ .id = id, .title = "Replacement" }, .{});
    }
    try std.testing.expectEqual(1, commands.registrations.count());
    try commands.execute(id);
}

test "Run Build Task selects the default workspace build task" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, ".minecode");
    try tmp.dir.writeFile(io, .{
        .sub_path = ".minecode/tasks.json",
        .data =
        \\{"version":"2.0.0","tasks":[
        \\  {"label":"build","type":"shell","command":"echo build","group":{"kind":"build","isDefault":true}},
        \\  {"label":"test","type":"shell","command":"echo test","group":"test"}
        \\]}
        ,
    });
    const root = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(root);
    const WorkspaceContext = @import("../../../../services/workspaces/common/workspaceContextService.zig").WorkspaceContextService;
    const workspace = try WorkspaceContext.initWithFolders(allocator, "test", &.{root});
    defer workspace.deinit();

    const Host = struct {
        ran: usize = 0,
        fn show(_: *anyopaque, _: *QuickPick) !void {}
        fn hide(_: *anyopaque) void {}
        fn run(context: *anyopaque, arena: std.mem.Allocator, task: std.json.Value) !?*@import("../../../terminal/browser/terminalInstance.zig").TerminalInstance {
            const self: *@This() = @ptrCast(@alignCast(context));
            try std.testing.expectEqualStrings("build", @import("../../common/tasks.zig").string(task, "name").?);
            _ = arena;
            self.ran += 1;
            return null;
        }
    };
    var host: Host = .{};
    var commands = CommandRegistry.init(allocator);
    defer commands.deinit();
    const input = try QuickInputService.init(allocator, std.testing.io, .{ .context = &host, .show = Host.show, .hide = Host.hide });
    defer input.deinit();
    var service: AbstractTaskService = undefined;
    try service.init(allocator, &commands, input, &.{}, .{
        .context = &host,
        .window = null,
        .workspace = .{ .context = workspace, .io = io },
        .run_terminal = Host.run,
    });
    defer service.deinit();
    try commands.execute("workbench.action.tasks.build");
    try std.testing.expectEqual(@as(usize, 1), host.ran);
}

test "Task inputs: promptString is resolved before the task is launched" {
    const allocator = std.testing.allocator;
    const Host = struct {
        command: ?[]const u8 = null,
        command_buf: [64]u8 = undefined,
        fn show(_: *anyopaque, _: *QuickPick) !void {}
        fn hide(_: *anyopaque) void {}
        fn run(context: *anyopaque, arena: std.mem.Allocator, task: std.json.Value) !?*@import("../../../terminal/browser/terminalInstance.zig").TerminalInstance {
            _ = arena;
            const self: *@This() = @ptrCast(@alignCast(context));
            const execution = @import("../../common/tasks.zig").field(task, "execution");
            const command = @import("../../common/tasks.zig").string(execution, "command").?;
            const len = @min(command.len, self.command_buf.len);
            @memcpy(self.command_buf[0..len], command[0..len]);
            self.command = self.command_buf[0..len];
            return null;
        }
    };
    var host: Host = .{};
    var commands = CommandRegistry.init(allocator);
    defer commands.deinit();
    const input = try QuickInputService.init(allocator, std.testing.io, .{ .context = &host, .show = Host.show, .hide = Host.hide });
    defer input.deinit();
    var service: AbstractTaskService = undefined;
    try service.init(allocator, &commands, input, &.{}, .{
        .context = &host,
        .window = null,
        .run_terminal = Host.run,
    });
    defer service.deinit();

    var task_arena = std.heap.ArenaAllocator.init(allocator);
    defer task_arena.deinit();
    const task = try std.json.parseFromSliceLeaky(std.json.Value, task_arena.allocator(),
        \\{"name":"input task","source":{"extensionId":"$core","label":"Workspace"},"definition":{"type":"shell"},
        \\ "execution":{"command":"echo ${input:name}"},
        \\ "__inputs":[{"id":"name","type":"promptString","description":"Name","default":"fallback"}]}
    , .{});
    try service.interface().runTask(task);
    const picker = input.pickerRef();
    try std.testing.expect(picker.isVisible());
    try picker.setValue("chosen");
    picker.accept();
    try std.testing.expectEqualStrings("echo chosen", host.command.?);
}

test "Task inputs: release prompts on presentation failure, cancellation and service disposal" {
    const allocator = std.testing.allocator;
    const Host = struct {
        fail_show: bool = true,
        fn show(context: *anyopaque, _: *QuickPick) !void {
            const self: *@This() = @ptrCast(@alignCast(context));
            if (self.fail_show) return error.PresentationFailed;
        }
        fn hide(_: *anyopaque) void {}
    };
    var host: Host = .{};
    var commands = CommandRegistry.init(allocator);
    defer commands.deinit();
    const input = try QuickInputService.init(allocator, std.testing.io, .{ .context = &host, .show = Host.show, .hide = Host.hide });
    defer input.deinit();
    var task_arena = std.heap.ArenaAllocator.init(allocator);
    defer task_arena.deinit();
    const task = try std.json.parseFromSliceLeaky(std.json.Value, task_arena.allocator(),
        \\{"execution":{"command":"echo ${input:name} ${input:choice}"},
        \\ "__inputs":[{"id":"name","type":"promptString","description":"Name","default":"fallback"},
        \\ {"id":"choice","type":"pickString","description":"Choice","options":["one","two"]}]}
    , .{});
    {
        var service: AbstractTaskService = undefined;
        try service.init(allocator, &commands, input, &.{}, .{ .context = &host });
        defer service.deinit();
        try std.testing.expectError(error.PresentationFailed, service.interface().runTask(task));
        try std.testing.expect(!input.isVisible());

        host.fail_show = false;
        try service.interface().runTask(task);
        try std.testing.expect(input.isVisible());
        input.hide();
        try std.testing.expect(!input.isVisible());

        try service.interface().runTask(task);
        try input.pickerRef().setValue("chosen");
        input.pickerRef().accept();
        try std.testing.expect(input.isVisible());
        try std.testing.expectEqualStrings("one", input.pickerRef().activeItem().?.label);
    }
    try std.testing.expect(!input.isVisible());
}

test "Task configuration variables resolve ${config:key} before launch" {
    const allocator = std.testing.allocator;
    const Host = struct {
        command: ?[]const u8 = null,
        command_buf: [64]u8 = undefined,
        fn show(_: *anyopaque, _: *QuickPick) !void {}
        fn hide(_: *anyopaque) void {}
        fn resolveConfig(_: *anyopaque, a: std.mem.Allocator, key: []const u8) !?[]const u8 {
            if (std.mem.eql(u8, key, "answer")) return try a.dupe(u8, "42");
            return null;
        }
        fn run(context: *anyopaque, _: std.mem.Allocator, task: std.json.Value) !?*@import("../../../terminal/browser/terminalInstance.zig").TerminalInstance {
            const self: *@This() = @ptrCast(@alignCast(context));
            const execution = @import("../../common/tasks.zig").field(task, "execution");
            const command = @import("../../common/tasks.zig").string(execution, "command").?;
            const len = @min(command.len, self.command_buf.len);
            @memcpy(self.command_buf[0..len], command[0..len]);
            self.command = self.command_buf[0..len];
            return null;
        }
    };
    var host: Host = .{};
    var commands = CommandRegistry.init(allocator);
    defer commands.deinit();
    const input = try QuickInputService.init(allocator, std.testing.io, .{ .context = &host, .show = Host.show, .hide = Host.hide });
    defer input.deinit();
    var service: AbstractTaskService = undefined;
    try service.init(allocator, &commands, input, &.{}, .{
        .context = &host,
        .window = null,
        .run_terminal = Host.run,
        .resolve_config = Host.resolveConfig,
    });
    defer service.deinit();
    var task_arena = std.heap.ArenaAllocator.init(allocator);
    defer task_arena.deinit();
    const task = try std.json.parseFromSliceLeaky(std.json.Value, task_arena.allocator(),
        \\{"name":"config task","source":{"extensionId":"$core","label":"Workspace"},"definition":{"type":"shell"},
        \\ "execution":{"command":"echo ${config:answer}"}}
    , .{});
    try service.interface().runTask(task);
    try std.testing.expectEqualStrings("echo 42", host.command.?);
}

test "Recent tasks are deduplicated and ordered most-recent-first" {
    const allocator = std.testing.allocator;
    const Host = struct {
        fn show(_: *anyopaque, _: *QuickPick) !void {}
        fn hide(_: *anyopaque) void {}
        fn run(_: *anyopaque, _: std.mem.Allocator, _: std.json.Value) !?*@import("../../../terminal/browser/terminalInstance.zig").TerminalInstance {
            return null;
        }
    };
    var host: Host = .{};
    var commands = CommandRegistry.init(allocator);
    defer commands.deinit();
    const input = try QuickInputService.init(allocator, std.testing.io, .{ .context = &host, .show = Host.show, .hide = Host.hide });
    defer input.deinit();
    var service: AbstractTaskService = undefined;
    try service.init(allocator, &commands, input, &.{}, .{ .context = &host, .window = null, .run_terminal = Host.run });
    defer service.deinit();
    var task_arena = std.heap.ArenaAllocator.init(allocator);
    defer task_arena.deinit();
    const tasks = try std.json.parseFromSliceLeaky(std.json.Value, task_arena.allocator(),
        \\[{"name":"first","source":{"extensionId":"$core","label":"Workspace"},"definition":{"type":"shell","task":"first"},"execution":{"command":"echo first"}},
        \\ {"name":"second","source":{"extensionId":"$core","label":"Workspace"},"definition":{"type":"shell","task":"second"},"execution":{"command":"echo second"}}]
    , .{});
    try service.interface().runTask(tasks.array.items[0]);
    try service.interface().runTask(tasks.array.items[1]);
    try std.testing.expectEqual(@as(usize, 2), service.recent_tasks.items.len);
    try std.testing.expectEqualStrings("second", service.recent_tasks.items[0].object.get("name").?.string);
    try service.interface().runTask(tasks.array.items[0]);
    try std.testing.expectEqual(@as(usize, 2), service.recent_tasks.items.len);
    try std.testing.expectEqualStrings("first", service.recent_tasks.items[0].object.get("name").?.string);
}

test "Compound task completes with lifecycle events and no terminal" {
    const allocator = std.testing.allocator;
    const Host = struct {
        runs: usize = 0,
        fn show(_: *anyopaque, _: *QuickPick) !void {}
        fn hide(_: *anyopaque) void {}
        fn run(context: *anyopaque, _: std.mem.Allocator, _: std.json.Value) !?*@import("../../../terminal/browser/terminalInstance.zig").TerminalInstance {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.runs += 1;
            return null;
        }
    };
    var host: Host = .{};
    var commands = CommandRegistry.init(allocator);
    defer commands.deinit();
    const input = try QuickInputService.init(allocator, std.testing.io, .{ .context = &host, .show = Host.show, .hide = Host.hide });
    defer input.deinit();
    var service: AbstractTaskService = undefined;
    try service.init(allocator, &commands, input, &.{}, .{ .context = &host, .window = null, .run_terminal = Host.run });
    defer service.deinit();
    const State = struct {
        started: usize = 0,
        ended: usize = 0,
        fn listen(event: @import("../../common/taskService.zig").TaskEvent, self: *@This()) !void {
            if (event.kind == .start) self.started += 1;
            if (event.kind == .end) self.ended += 1;
        }
    };
    var state: State = .{};
    const listener = try service.on_did_state_change.listenDisposable(&state, State.listen);
    defer listener.dispose();
    var task_arena = std.heap.ArenaAllocator.init(allocator);
    defer task_arena.deinit();
    const task = try std.json.parseFromSliceLeaky(std.json.Value, task_arena.allocator(),
        \\{"name":"all","source":{"extensionId":"$core","label":"Workspace"},"definition":{"type":"shell","task":"all"},
        \\ "dependsOn":[]}
    , .{});
    try service.interface().runTask(task);
    try std.testing.expectEqual(@as(usize, 1), state.started);
    try std.testing.expectEqual(@as(usize, 1), state.ended);
    try std.testing.expectEqual(@as(usize, 0), host.runs);
}

test "runTask command argument selects a configured task by label" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", a);
    try tmp.dir.createDirPath(std.testing.io, ".minecode");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = ".minecode/tasks.json", .data =
        \\{"version":"2.0.0","tasks":[{"label":"hello","type":"shell","command":"echo hello"}]}
    });
    const WorkspaceContext = @import("../../../../services/workspaces/common/workspaceContextService.zig").WorkspaceContextService;
    const workspace = try WorkspaceContext.initWithFolders(a, "test", &.{root});
    defer workspace.deinit();
    const Host = struct {
        command: ?[]const u8 = null,
        buf: [64]u8 = undefined,
        fn show(_: *anyopaque, _: *QuickPick) !void {}
        fn hide(_: *anyopaque) void {}
        fn run(context: *anyopaque, _: std.mem.Allocator, task: std.json.Value) !?*@import("../../../terminal/browser/terminalInstance.zig").TerminalInstance {
            const self: *@This() = @ptrCast(@alignCast(context));
            const command = @import("../../common/tasks.zig").string(@import("../../common/tasks.zig").field(task, "execution"), "command").?;
            const len = @min(command.len, self.buf.len);
            @memcpy(self.buf[0..len], command[0..len]);
            self.command = self.buf[0..len];
            return null;
        }
    };
    var host: Host = .{};
    var commands = CommandRegistry.init(allocator);
    defer commands.deinit();
    const input = try QuickInputService.init(allocator, std.testing.io, .{ .context = &host, .show = Host.show, .hide = Host.hide });
    defer input.deinit();
    var service: AbstractTaskService = undefined;
    try service.init(allocator, &commands, input, &.{}, .{
        .context = &host,
        .workspace = .{ .context = workspace, .io = std.testing.io },
        .window = null,
        .run_terminal = Host.run,
    });
    defer service.deinit();
    var args = std.json.Array.init(a);
    try args.append(.{ .string = "hello" });
    const value: std.json.Value = .{ .array = args };
    _ = try service.commands.platform.executeWithArgument("workbench.action.tasks.runTask", .{ .type_name = @typeName(std.json.Value), .value = @ptrCast(&value) });
    try std.testing.expectEqualStrings("echo hello", host.command.?);
}

test "Rerun Last Task reevaluates configured tasks when requested" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.createDirPath(io, ".minecode");
    try tmp.dir.writeFile(io, .{ .sub_path = ".minecode/tasks.json", .data =
        \\{"version":"2.0.0","tasks":[{"label":"probe","type":"shell","command":"echo one"}]}
    });
    const WorkspaceContext = @import("../../../../services/workspaces/common/workspaceContextService.zig").WorkspaceContextService;
    const workspace = try WorkspaceContext.initWithFolders(a, "test", &.{root});
    defer workspace.deinit();
    const Host = struct {
        command: ?[]const u8 = null,
        buf: [64]u8 = undefined,
        fn show(_: *anyopaque, _: *QuickPick) !void {}
        fn hide(_: *anyopaque) void {}
        fn run(context: *anyopaque, _: std.mem.Allocator, task: std.json.Value) !?*@import("../../../terminal/browser/terminalInstance.zig").TerminalInstance {
            const self: *@This() = @ptrCast(@alignCast(context));
            const command = @import("../../common/tasks.zig").string(@import("../../common/tasks.zig").field(task, "execution"), "command").?;
            const len = @min(command.len, self.buf.len);
            @memcpy(self.buf[0..len], command[0..len]);
            self.command = self.buf[0..len];
            return null;
        }
    };
    var host: Host = .{};
    var commands = CommandRegistry.init(allocator);
    defer commands.deinit();
    const input = try QuickInputService.init(allocator, std.testing.io, .{ .context = &host, .show = Host.show, .hide = Host.hide });
    defer input.deinit();
    var service: AbstractTaskService = undefined;
    try service.init(allocator, &commands, input, &.{}, .{
        .context = &host,
        .workspace = .{ .context = workspace, .io = io },
        .window = null,
        .run_terminal = Host.run,
    });
    defer service.deinit();
    const configured = try @import("../../common/taskConfiguration.zig").load(a, io, workspace);
    try std.testing.expectEqual(@as(usize, 1), configured.len);
    try service.interface().runTask(configured[0]);
    try std.testing.expectEqualStrings("echo one", host.command.?);
    try tmp.dir.writeFile(io, .{ .sub_path = ".minecode/tasks.json", .data =
        \\{"version":"2.0.0","tasks":[{"label":"probe","type":"shell","command":"echo two"}]}
    });
    try commands.execute("workbench.action.tasks.reRunTask");
    try std.testing.expectEqualStrings("echo two", host.command.?);
}

test "Task dependsOn parallel starts all dependencies before waiting" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.createDirPath(io, ".minecode");
    try tmp.dir.writeFile(io, .{ .sub_path = ".minecode/tasks.json", .data =
        \\{"version":"2.0.0","tasks":[
        \\ {"label":"all","type":"shell","command":"echo parent","dependsOn":["a","b"],"dependsOrder":"parallel"},
        \\ {"label":"seq","type":"shell","command":"echo parent","dependsOn":["a","b"],"dependsOrder":"sequence"},
        \\ {"label":"a","type":"shell","command":"echo a"},
        \\ {"label":"b","type":"shell","command":"echo b"}]}
    });
    const WorkspaceContext = @import("../../../../services/workspaces/common/workspaceContextService.zig").WorkspaceContextService;
    const workspace = try WorkspaceContext.initWithFolders(a, "test", &.{root});
    defer workspace.deinit();
    const Host = struct {
        runs: usize = 0,
        fn show(_: *anyopaque, _: *QuickPick) !void {}
        fn hide(_: *anyopaque) void {}
        fn run(context: *anyopaque, _: std.mem.Allocator, _: std.json.Value) !?*@import("../../../terminal/browser/terminalInstance.zig").TerminalInstance {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.runs += 1;
            return null;
        }
    };
    var host: Host = .{};
    var commands = CommandRegistry.init(allocator);
    defer commands.deinit();
    const input = try QuickInputService.init(allocator, std.testing.io, .{ .context = &host, .show = Host.show, .hide = Host.hide });
    defer input.deinit();
    var service: AbstractTaskService = undefined;
    try service.init(allocator, &commands, input, &.{}, .{
        .context = &host,
        .workspace = .{ .context = workspace, .io = io },
        .window = null,
        .run_terminal = Host.run,
    });
    defer service.deinit();
    const configured = try @import("../../common/taskConfiguration.zig").load(a, io, workspace);
    var all: ?std.json.Value = null;
    var seq: ?std.json.Value = null;
    for (configured) |task| {
        const name = @import("../../common/tasks.zig").string(task, "name") orelse continue;
        if (std.mem.eql(u8, name, "all")) all = task;
        if (std.mem.eql(u8, name, "seq")) seq = task;
    }
    try service.interface().runTask(all.?);
    try std.testing.expectEqual(@as(usize, 2), host.runs);
    host.runs = 0;
    try service.interface().runTask(seq.?);
    try std.testing.expectEqual(@as(usize, 1), host.runs);
}

test "Task inputs: pickString starts on its default option" {
    const allocator = std.testing.allocator;
    const Host = struct {
        command: ?[]const u8 = null,
        buf: [64]u8 = undefined,
        fn show(_: *anyopaque, _: *QuickPick) !void {}
        fn hide(_: *anyopaque) void {}
        fn run(context: *anyopaque, _: std.mem.Allocator, task: std.json.Value) !?*@import("../../../terminal/browser/terminalInstance.zig").TerminalInstance {
            const self: *@This() = @ptrCast(@alignCast(context));
            const command = @import("../../common/tasks.zig").string(@import("../../common/tasks.zig").field(task, "execution"), "command").?;
            const len = @min(command.len, self.buf.len);
            @memcpy(self.buf[0..len], command[0..len]);
            self.command = self.buf[0..len];
            return null;
        }
    };
    var host: Host = .{};
    var commands = CommandRegistry.init(allocator);
    defer commands.deinit();
    const input = try QuickInputService.init(allocator, std.testing.io, .{ .context = &host, .show = Host.show, .hide = Host.hide });
    defer input.deinit();
    var service: AbstractTaskService = undefined;
    try service.init(allocator, &commands, input, &.{}, .{ .context = &host, .window = null, .run_terminal = Host.run });
    defer service.deinit();
    var task_arena = std.heap.ArenaAllocator.init(allocator);
    defer task_arena.deinit();
    const task = try std.json.parseFromSliceLeaky(std.json.Value, task_arena.allocator(),
        \\{"name":"pick","source":{"extensionId":"$core","label":"Workspace"},"definition":{"type":"shell"},
        \\ "execution":{"command":"echo ${input:choice}"},
        \\ "__inputs":[{"id":"choice","type":"pickString","options":["one","two"],"default":"two"}]}
    , .{});
    try service.interface().runTask(task);
    const picker = input.pickerRef();
    try std.testing.expect(picker.isVisible());
    try std.testing.expectEqualStrings("two", picker.activeItem().?.label);
    picker.accept();
    try std.testing.expectEqualStrings("echo two", host.command.?);
}

test "Run Build Task prompts when multiple defaults exist" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, ".minecode");
    try tmp.dir.writeFile(io, .{
        .sub_path = ".minecode/tasks.json",
        .data =
        \\{"version":"2.0.0","tasks":[
        \\ {"label":"build-a","type":"shell","command":"echo a","group":{"kind":"build","isDefault":true}},
        \\ {"label":"build-b","type":"shell","command":"echo b","group":{"kind":"build","isDefault":true}}
        \\]}
        ,
    });
    const root = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(root);
    const WorkspaceContext = @import("../../../../services/workspaces/common/workspaceContextService.zig").WorkspaceContextService;
    const workspace = try WorkspaceContext.initWithFolders(allocator, "test", &.{root});
    defer workspace.deinit();
    const Host = struct {
        fn show(_: *anyopaque, _: *QuickPick) !void {}
        fn hide(_: *anyopaque) void {}
        fn run(_: *anyopaque, _: std.mem.Allocator, _: std.json.Value) !?*@import("../../../terminal/browser/terminalInstance.zig").TerminalInstance {
            return null;
        }
    };
    var host: Host = .{};
    var commands = CommandRegistry.init(allocator);
    defer commands.deinit();
    const input = try QuickInputService.init(allocator, std.testing.io, .{ .context = &host, .show = Host.show, .hide = Host.hide });
    defer input.deinit();
    var service: AbstractTaskService = undefined;
    try service.init(allocator, &commands, input, &.{}, .{
        .context = &host,
        .workspace = .{ .context = workspace, .io = io },
        .window = null,
        .run_terminal = Host.run,
    });
    defer service.deinit();
    try commands.execute("workbench.action.tasks.build");
    const picker = input.pickerRef();
    try std.testing.expect(picker.isVisible());
    try std.testing.expectEqual(@as(usize, 2), picker.items.items.len);
}

const AutomaticTaskSettings = struct {
    const config = @import("../../../../../platform/configuration/common/configuration.zig");
    value: std.json.Value = .{ .string = "on" },

    fn interface(self: *@This()) config.IConfigurationService {
        return .{ .context = self, .get_value = get, .inspect_fn = inspectSetting };
    }
    fn get(ctx: *anyopaque, key: []const u8) ?*const std.json.Value {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        return if (std.mem.eql(u8, key, "task.allowAutomaticTasks")) &self.value else null;
    }
    fn inspectSetting(ctx: *anyopaque, key: []const u8, _: config.Overrides) config.ConfigurationValue {
        const value = get(ctx, key);
        return .{ .value = value, .user = value };
    }
};

test "Automatic tasks run folderOpen tasks when enabled" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, ".minecode");
    try tmp.dir.writeFile(io, .{
        .sub_path = ".minecode/tasks.json",
        .data =
        \\{"version":"2.0.0","tasks":[
        \\ {"label":"auto","type":"shell","command":"echo auto","runOptions":{"runOn":"folderOpen"}},
        \\ {"label":"manual","type":"shell","command":"echo manual"}]}
        ,
    });
    const root = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(root);
    const WorkspaceContext = @import("../../../../services/workspaces/common/workspaceContextService.zig").WorkspaceContextService;
    const workspace = try WorkspaceContext.initWithFolders(allocator, "test", &.{root});
    defer workspace.deinit();
    const Host = struct {
        runs: usize = 0,
        fn show(_: *anyopaque, _: *QuickPick) !void {}
        fn hide(_: *anyopaque) void {}
        fn run(context: *anyopaque, _: std.mem.Allocator, _: std.json.Value) !?*@import("../../../terminal/browser/terminalInstance.zig").TerminalInstance {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.runs += 1;
            return null;
        }
    };
    var host: Host = .{};
    var commands = CommandRegistry.init(allocator);
    defer commands.deinit();
    const input = try QuickInputService.init(allocator, std.testing.io, .{ .context = &host, .show = Host.show, .hide = Host.hide });
    defer input.deinit();
    var service: AbstractTaskService = undefined;
    try service.init(allocator, &commands, input, &.{}, .{
        .context = &host,
        .workspace = .{ .context = workspace, .io = io },
        .window = null,
        .run_terminal = Host.run,
    });
    defer service.deinit();
    const Trust = struct {
        trusted: bool = false,
        fn isTrusted(context: *anyopaque) bool {
            const self: *@This() = @ptrCast(@alignCast(context));
            return self.trusted;
        }
    };
    var trust: Trust = .{};
    var changed = @import("../../../../../base/common/event.zig").Emitter(bool).init(allocator);
    defer changed.deinit();
    var settings: AutomaticTaskSettings = .{};
    const automatic = try @import("../../browser/runAutomaticTasks.zig").RunAutomaticTasks.init(.{
        .allocator = allocator,
        .commands = &commands,
    }, service.interface(), .{
        .context = &trust,
        .is_workspace_trusted = Trust.isTrusted,
        .on_did_change_trust = &changed,
    }, settings.interface());
    defer automatic.deinit();
    try automatic.tryRunTasks();
    try std.testing.expectEqual(0, host.runs);
    trust.trusted = true;
    try changed.fire(true);
    try std.testing.expectEqual(@as(usize, 1), host.runs);
    try automatic.tryRunTasks();
    try std.testing.expectEqual(@as(usize, 1), host.runs);
}

test "Run Task skips the picker for a single workspace task when configured" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, ".minecode");
    try tmp.dir.writeFile(io, .{
        .sub_path = ".minecode/tasks.json",
        .data =
        \\{"version":"2.0.0","tasks":[{"label":"only","type":"shell","command":"echo only"}]}
        ,
    });
    const root = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(root);
    const WorkspaceContext = @import("../../../../services/workspaces/common/workspaceContextService.zig").WorkspaceContextService;
    const workspace = try WorkspaceContext.initWithFolders(allocator, "test", &.{root});
    defer workspace.deinit();
    const Host = struct {
        runs: usize = 0,
        fn show(_: *anyopaque, _: *QuickPick) !void {}
        fn hide(_: *anyopaque) void {}
        fn resolve(_: *anyopaque, a: std.mem.Allocator, key: []const u8) !?[]const u8 {
            if (std.mem.eql(u8, key, "task.quickOpen.skip")) return try a.dupe(u8, "true");
            return null;
        }
        fn run(context: *anyopaque, _: std.mem.Allocator, _: std.json.Value) !?*@import("../../../terminal/browser/terminalInstance.zig").TerminalInstance {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.runs += 1;
            return null;
        }
    };
    var host: Host = .{};
    var commands = CommandRegistry.init(allocator);
    defer commands.deinit();
    const input = try QuickInputService.init(allocator, std.testing.io, .{ .context = &host, .show = Host.show, .hide = Host.hide });
    defer input.deinit();
    var service: AbstractTaskService = undefined;
    try service.init(allocator, &commands, input, &.{}, .{
        .context = &host,
        .workspace = .{ .context = workspace, .io = io },
        .window = null,
        .run_terminal = Host.run,
        .resolve_config = Host.resolve,
    });
    defer service.deinit();
    try commands.execute("workbench.action.tasks.runTask");
    try std.testing.expect(!input.isVisible());
    try std.testing.expectEqual(@as(usize, 1), host.runs);
}

test "Running a task saves dirty editors first" {
    const allocator = std.testing.allocator;
    const Host = struct {
        saves: usize = 0,
        fn show(_: *anyopaque, _: *QuickPick) !void {}
        fn hide(_: *anyopaque) void {}
        fn save(context: *anyopaque) !void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.saves += 1;
        }
        fn run(_: *anyopaque, _: std.mem.Allocator, _: std.json.Value) !?*@import("../../../terminal/browser/terminalInstance.zig").TerminalInstance {
            return null;
        }
    };
    var host: Host = .{};
    var commands = CommandRegistry.init(allocator);
    defer commands.deinit();
    const input = try QuickInputService.init(allocator, std.testing.io, .{ .context = &host, .show = Host.show, .hide = Host.hide });
    defer input.deinit();
    var service: AbstractTaskService = undefined;
    try service.init(allocator, &commands, input, &.{}, .{ .context = &host, .window = null, .run_terminal = Host.run, .save_all = Host.save });
    defer service.deinit();
    var task_arena = std.heap.ArenaAllocator.init(allocator);
    defer task_arena.deinit();
    const task = try std.json.parseFromSliceLeaky(std.json.Value, task_arena.allocator(),
        \\{"name":"save","source":{"extensionId":"$core","label":"Workspace"},"definition":{"type":"shell"},
        \\ "execution":{"command":"echo save"}}
    , .{});
    try service.interface().runTask(task);
    try std.testing.expectEqual(@as(usize, 1), host.saves);
}

test "Configure Default Test Task opens the workspace tasks file" {
    const allocator = std.testing.allocator;
    const Host = struct {
        opened: ?@import("../../browser/abstractTaskService.zig").TaskConfigFile = null,
        fn show(_: *anyopaque, _: *QuickPick) !void {}
        fn hide(_: *anyopaque) void {}
        fn open(context: *anyopaque, file: @import("../../browser/abstractTaskService.zig").TaskConfigFile) !void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.opened = file;
        }
        fn run(_: *anyopaque, _: std.mem.Allocator, _: std.json.Value) !?*@import("../../../terminal/browser/terminalInstance.zig").TerminalInstance {
            return null;
        }
    };
    var host: Host = .{};
    var commands = CommandRegistry.init(allocator);
    defer commands.deinit();
    const input = try QuickInputService.init(allocator, std.testing.io, .{ .context = &host, .show = Host.show, .hide = Host.hide });
    defer input.deinit();
    var service: AbstractTaskService = undefined;
    try service.init(allocator, &commands, input, &.{}, .{ .context = &host, .window = null, .run_terminal = Host.run, .open_tasks_config = Host.open });
    defer service.deinit();
    try commands.execute("workbench.action.tasks.configureDefaultTestTask");
    try std.testing.expectEqual(@import("../../browser/abstractTaskService.zig").TaskConfigFile.workspace, host.opened.?);
}

test "Allow Automatic Tasks writes the setting and starts folder-open tasks" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, ".minecode");
    try tmp.dir.writeFile(io, .{
        .sub_path = ".minecode/tasks.json",
        .data =
        \\{"version":"2.0.0","tasks":[{"label":"auto-allow","type":"shell","command":"echo auto","runOptions":{"runOn":"folderOpen"}}]}
        ,
    });
    const root = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(root);
    const WorkspaceContext = @import("../../../../services/workspaces/common/workspaceContextService.zig").WorkspaceContextService;
    const workspace = try WorkspaceContext.initWithFolders(allocator, "test", &.{root});
    defer workspace.deinit();
    const Host = struct {
        settings: AutomaticTaskSettings = .{ .value = .{ .string = "off" } },
        runs: usize = 0,
        fn show(_: *anyopaque, _: *QuickPick) !void {}
        fn hide(_: *anyopaque) void {}
        fn setConfig(context: *anyopaque, key: []const u8, value: []const u8) !void {
            if (!std.mem.eql(u8, key, "task.allowAutomaticTasks")) return;
            const self: *@This() = @ptrCast(@alignCast(context));
            self.settings.value = .{ .string = value };
        }
        fn run(context: *anyopaque, _: std.mem.Allocator, _: std.json.Value) !?*@import("../../../terminal/browser/terminalInstance.zig").TerminalInstance {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.runs += 1;
            return null;
        }
    };
    var host: Host = .{};
    var commands = CommandRegistry.init(allocator);
    defer commands.deinit();
    const input = try QuickInputService.init(allocator, std.testing.io, .{ .context = &host, .show = Host.show, .hide = Host.hide });
    defer input.deinit();
    var service: AbstractTaskService = undefined;
    try service.init(allocator, &commands, input, &.{}, .{
        .context = &host,
        .workspace = .{ .context = workspace, .io = io },
        .window = null,
        .run_terminal = Host.run,
        .set_configuration = Host.setConfig,
    });
    defer service.deinit();
    var management = @import("../../../../services/workspaces/common/workspaceTrust.zig").WorkspaceTrustManagementService{ .io = io, .workspace = workspace };
    const automatic = try @import("../../browser/runAutomaticTasks.zig").RunAutomaticTasks.init(.{
        .allocator = allocator,
        .commands = &commands,
    }, service.interface(), management.interface(), host.settings.interface());
    defer automatic.deinit();
    try automatic.tryRunTasks();
    try std.testing.expectEqual(0, host.runs);
    try commands.execute("workbench.action.tasks.allowAutomaticTasks");
    try std.testing.expectEqualStrings("on", host.settings.value.string);
    try std.testing.expectEqual(@as(usize, 1), host.runs);
}

test "task.saveBeforeRun never skips editor saving" {
    const allocator = std.testing.allocator;
    const Host = struct {
        saves: usize = 0,
        fn show(_: *anyopaque, _: *QuickPick) !void {}
        fn hide(_: *anyopaque) void {}
        fn resolve(_: *anyopaque, a: std.mem.Allocator, key: []const u8) !?[]const u8 {
            if (std.mem.eql(u8, key, "task.saveBeforeRun")) return try a.dupe(u8, "never");
            return null;
        }
        fn save(context: *anyopaque) !void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.saves += 1;
        }
        fn run(_: *anyopaque, _: std.mem.Allocator, _: std.json.Value) !?*@import("../../../terminal/browser/terminalInstance.zig").TerminalInstance {
            return null;
        }
    };
    var host: Host = .{};
    var commands = CommandRegistry.init(allocator);
    defer commands.deinit();
    const input = try QuickInputService.init(allocator, std.testing.io, .{ .context = &host, .show = Host.show, .hide = Host.hide });
    defer input.deinit();
    var service: AbstractTaskService = undefined;
    try service.init(allocator, &commands, input, &.{}, .{ .context = &host, .window = null, .run_terminal = Host.run, .save_all = Host.save, .resolve_config = Host.resolve });
    defer service.deinit();
    var task_arena = std.heap.ArenaAllocator.init(allocator);
    defer task_arena.deinit();
    const task = try std.json.parseFromSliceLeaky(std.json.Value, task_arena.allocator(),
        \\{"name":"no-save","source":{"extensionId":"$core","label":"Workspace"},"definition":{"type":"shell"},
        \\ "execution":{"command":"echo no-save"}}
    , .{});
    try service.interface().runTask(task);
    try std.testing.expectEqual(@as(usize, 0), host.saves);
}

test "task.autoDetect off hides contributed task types" {
    const allocator = std.testing.allocator;
    const manager = @import("../../../../services/extensions/common/extensionHostManager.zig");
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator,
        \\{"contributes":{"taskDefinitions":[{"type":"fake-provider"}]}}
    , .{});
    defer parsed.deinit();
    const extension = manager.ExtensionDescription{
        .path = "/fake",
        .parsed = parsed,
        .manifest = parsed.value,
        .identifier = "fixture.fake",
        .activation_events = &.{},
    };
    const Host = struct {
        fn show(_: *anyopaque, _: *QuickPick) !void {}
        fn hide(_: *anyopaque) void {}
        fn resolve(_: *anyopaque, a: std.mem.Allocator, key: []const u8) !?[]const u8 {
            if (std.mem.eql(u8, key, "task.autoDetect")) return try a.dupe(u8, "off");
            return null;
        }
        fn run(_: *anyopaque, _: std.mem.Allocator, _: std.json.Value) !?*@import("../../../terminal/browser/terminalInstance.zig").TerminalInstance {
            return null;
        }
    };
    var host: Host = .{};
    var commands = CommandRegistry.init(allocator);
    defer commands.deinit();
    const input = try QuickInputService.init(allocator, std.testing.io, .{ .context = &host, .show = Host.show, .hide = Host.hide });
    defer input.deinit();
    var service: AbstractTaskService = undefined;
    try service.init(allocator, &commands, input, &.{extension}, .{ .context = &host, .window = null, .run_terminal = Host.run, .resolve_config = Host.resolve });
    defer service.deinit();
    try commands.execute("workbench.action.tasks.runTask");
    for (input.pickerRef().items.items) |item| {
        if (item != .item) continue;
        try std.testing.expect(!std.mem.eql(u8, item.item.id, "fake-provider"));
    }
}

const Allocator = std.mem.Allocator;
const seedFile = window_fixture.seedFile;
const window_fixture = @import("../../../../test/browser/workbenchTestServices.zig");

pub fn MountedTests(comptime Desktop: type, comptime createView: anytype) type {
    const TestWindow = window_fixture.TestWindow(Desktop.TerminalWorkbench, createView);
    const waitForContributions = TestWindow.waitForContributions;
    const restoreContributions = TestWindow.restoreContributions;
    return struct {
        test "Workbench: build progress joins matching tasks and handles termination before inactive" {
            const window = try TestWindow.init(std.testing.allocator, std.testing.io, &.{}, 80, 24);
            defer window.deinit();
            const wb = window.workbench;
            try restoreContributions(wb);
            const changes = &wb.task_host.?.service.?.on_did_state_change;
            const progress = &wb.progress_service;
            const before = progress.tasks.items.len;
            var event = @import("../../common/taskService.zig").TaskEvent{ .id = "one", .task = .null, .terminal_id = 1, .kind = .active, .group = .build };
            try changes.fire(event);
            try std.testing.expectEqual(before, progress.tasks.items.len);
            event.has_problem_matchers = true;
            try changes.fire(event);
            event.id = "two";
            try changes.fire(event);
            try std.testing.expectEqual(before + 1, progress.tasks.items.len);
            const task = progress.tasks.items[before];
            try std.testing.expectEqualStrings("Building...", task.text);
            try std.testing.expectEqualStrings("workbench.action.tasks.showTasks", task.command.?);
            event.kind = .inactive;
            try changes.fire(event);
            try std.testing.expectEqual(before + 1, progress.tasks.items.len);
            event.id = "one";
            event.kind = .terminated;
            try changes.fire(event);
            event.kind = .inactive;
            try changes.fire(event);
            try std.testing.expectEqual(before, progress.tasks.items.len);
        }

        test "Workbench: task status at Restored and one automatic task at Eventually" {
            try checkAutomaticTaskPermission("on", 1, false);
        }

        test "Workbench: a folder cannot authorize its automatic tasks or override a user opt-out" {
            try checkAutomaticTaskPermission(null, 0, true);
            try checkAutomaticTaskPermission("off", 0, false);
        }

        fn checkAutomaticTaskPermission(setting: ?[]const u8, expected_runs: usize, expect_prompt: bool) !void {
            const a = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const root = try tmp.dir.realPathFileAlloc(io, ".", a);
            defer a.free(root);
            try tmp.dir.createDirPath(io, ".minecode");
            try tmp.dir.writeFile(io, .{
                .sub_path = ".minecode/tasks.json",
                .data =
                \\{"version":"2.0.0","tasks":[{"label":"auto","type":"shell","command":"echo auto","runOptions":{"runOn":"folderOpen"}}]}
                ,
            });
            try tmp.dir.writeFile(io, .{ .sub_path = ".minecode/settings.json", .data = "{\"task.allowAutomaticTasks\":\"on\"}" });
            const contents = if (setting) |value| try std.fmt.allocPrint(a, "{{\"task.allowAutomaticTasks\":\"{s}\"}}", .{value}) else try a.dupe(u8, "{}");
            defer a.free(contents);
            const settings = try seedFile(a, io, &tmp, "settings.json", contents);
            defer a.free(settings);
            const window = try TestWindow.initWithOptions(a, io, &.{}, 100, 24, .{ .initial_workspace_folders = &.{root} }, null);
            defer window.deinit();
            const wb = window.workbench;
            const service = try wb.task_host.?.getService();
            const previous = service.on_did_state_change.listenerCount();
            try wb.setUserSettingsPaths(&.{settings});
            const Probe = struct {
                runs: usize = 0,
                fn run(context: *anyopaque, _: std.mem.Allocator, _: std.json.Value) !?*@import("../../../terminal/browser/terminalInstance.zig").TerminalInstance {
                    const self: *@This() = @ptrCast(@alignCast(context));
                    self.runs += 1;
                    return null;
                }
            };
            var probe: Probe = .{};
            const real_host = service.host;
            defer service.host = real_host;
            service.host = .{ .context = &probe, .workspace = real_host.workspace, .run_terminal = Probe.run };
            try restoreContributions(wb);
            try std.testing.expectEqual(previous + 1, service.on_did_state_change.listenerCount());
            try std.testing.expectEqual(@as(usize, 0), probe.runs);
            try wb.lifecycle.setPhase(.Eventually);
            try waitForContributions(wb);
            try std.testing.expectEqual(expected_runs, probe.runs);
            try std.testing.expectEqual(expect_prompt, wb.dialog_service.model.dialogs.items.len != 0);
            if (expect_prompt) wb.dialog_service.model.close(null);
            try service.on_did_change_task_config.fire({});
            try std.testing.expectEqual(expected_runs, probe.runs);
            wb.lifecycle.shutdown(.quit);
            try std.testing.expectEqual(previous, service.on_did_state_change.listenerCount());
        }
    };
}
