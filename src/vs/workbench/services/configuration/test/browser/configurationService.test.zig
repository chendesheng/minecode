// Port of the workspace-scope cases in
// `src/vs/workbench/services/configuration/test/browser/configurationService.test.ts`.
//
// The terminal harness has no file service, user-data profile, remote agent or
// policy service, so these tests use real temporary settings files and the
// ported `WorkspaceContextService` instead of the browser test services.

const std = @import("std");
const Io = std.Io;
const service_mod = @import("../../browser/configurationService.zig");
const ConfigurationService = service_mod.ConfigurationService;
const workspace_context = @import("../../../workspaces/common/workspaceContextService.zig");
const WorkspaceContextService = workspace_context.WorkspaceContextService;

fn writeFile(tmp: *std.testing.TmpDir, io: Io, path: []const u8, contents: []const u8) !void {
    var file = try tmp.dir.createFile(io, path, .{});
    defer file.close(io);
    try file.writeStreamingAll(io, contents);
}

fn absoluteRoot(tmp: *std.testing.TmpDir, io: Io, buffer: *[std.Io.Dir.max_path_bytes]u8) ![]const u8 {
    const len = try tmp.dir.realPath(io, buffer);
    return buffer[0..len];
}

test "ConfigurationService: terminal defaults" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = try absoluteRoot(&tmp, io, &buffer);
    const context = try WorkspaceContextService.initWithFolders(allocator, "test", &.{root});
    defer context.deinit();

    const service = try ConfigurationService.init(allocator, io, context, .{});
    defer service.deinit();

    try std.testing.expect(service.getBool("explorer.excludeGitIgnore", false));
    const exclude = service.getValue("files.exclude", .{}).?;
    try std.testing.expect(exclude.object.get("**/.git").?.bool);
    try std.testing.expect(exclude.object.get("**/.DS_Store").?.bool);
}

test "ConfigurationService: workspace settings override user settings" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try writeFile(
        &tmp,
        io,
        "user-settings.json",
        "{\"editor.tabSize\": 2, \"explorer.excludeGitIgnore\": false}",
    );
    try tmp.dir.createDirPath(io, ".minecode");
    try writeFile(&tmp, io, ".minecode/settings.json", "{\"editor.tabSize\": 4}");

    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = try absoluteRoot(&tmp, io, &buffer);
    var user_path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const user_len = try tmp.dir.realPath(io, &user_path_buffer);
    const user_path = try std.fmt.allocPrint(allocator, "{s}/user-settings.json", .{user_path_buffer[0..user_len]});
    defer allocator.free(user_path);

    const context = try WorkspaceContextService.initWithFolders(allocator, "test", &.{root});
    defer context.deinit();
    const service = try ConfigurationService.init(allocator, io, context, .{
        .user_settings_paths = &.{user_path},
    });
    defer service.deinit();

    // A single folder supplies the Workspace target even without a resource.
    try std.testing.expectEqual(@as(i64, 4), service.getValue("editor.tabSize", .{}).?.integer);
    try std.testing.expect(!service.getBool("explorer.excludeGitIgnore", true));

    const file_path = try std.fmt.allocPrint(allocator, "{s}/main.zig", .{root});
    defer allocator.free(file_path);
    const api = service.interface();
    try std.testing.expectEqual(@as(i64, 4), api.getValue("editor.tabSize").?.integer);
    try std.testing.expectEqual(@as(i64, 4), api.getValueWithOverrides("editor.tabSize", .{ .resource = file_path }).?.integer);
    const inspected = service.inspect("editor.tabSize", .{ .resource = file_path });
    try std.testing.expectEqual(@as(i64, 2), inspected.user.?.integer);
    try std.testing.expectEqual(@as(i64, 4), inspected.workspace.?.integer);
    try std.testing.expectEqual(@as(i64, 4), inspected.workspace_folder.?.integer);
    try std.testing.expectEqual(@as(i64, 4), inspected.value.?.integer);

    const keys = service.keys();
    try std.testing.expectEqual(@as(usize, 2), keys.user.len);
    try std.testing.expectEqual(@as(usize, 1), keys.workspace.len);
}

test "ConfigurationService: later user layers override earlier ones" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try writeFile(&tmp, io, "vscode-user.json",
        \\{
        \\  // VS Code profile layer
        \\  "editor.tabSize": 8,
        \\  "files.eol": "\n",
        \\}
    );
    try writeFile(&tmp, io, "tui-user.json",
        \\{
        \\  "editor.tabSize": 3,
        \\  "editor.insertSpaces": false,
        \\}
    );

    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = try absoluteRoot(&tmp, io, &buffer);
    const vscode_user = try std.fmt.allocPrint(allocator, "{s}/vscode-user.json", .{root});
    defer allocator.free(vscode_user);
    const tui_user = try std.fmt.allocPrint(allocator, "{s}/tui-user.json", .{root});
    defer allocator.free(tui_user);
    const missing_user = try std.fmt.allocPrint(allocator, "{s}/missing-settings.json", .{root});
    defer allocator.free(missing_user);

    const context = try WorkspaceContextService.initWithFolders(allocator, "test", &.{root});
    defer context.deinit();
    const service = try ConfigurationService.init(allocator, io, context, .{
        .user_settings_paths = &.{ vscode_user, tui_user, missing_user },
    });
    defer service.deinit();

    // The later TUI layer wins; the earlier layer's other keys survive and a
    // missing file behaves like an empty layer.
    try std.testing.expectEqual(@as(i64, 3), service.getValue("editor.tabSize", .{}).?.integer);
    try std.testing.expect(!service.getValue("editor.insertSpaces", .{}).?.bool);
    try std.testing.expectEqualStrings("\n", service.getValue("files.eol", .{}).?.string);
    const inspected = service.inspect("editor.tabSize", .{});
    try std.testing.expectEqual(@as(i64, 3), inspected.user.?.integer);
}

test "ConfigurationService: single-folder settings use only the Minecode directory" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const vscode = "{\"editor.tabSize\": 17}";
    try tmp.dir.createDirPath(io, ".vscode");
    try writeFile(&tmp, io, ".vscode/settings.json", vscode);
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = try absoluteRoot(&tmp, io, &buffer);
    const context = try WorkspaceContextService.initWithFolders(allocator, "test", &.{root});
    defer context.deinit();
    const service = try ConfigurationService.init(allocator, io, context, .{});
    defer service.deinit();
    const resource = try std.fs.path.join(allocator, &.{ root, "example.txt" });
    defer allocator.free(resource);
    const overrides = service_mod.Overrides{ .resource = resource };
    try std.testing.expect(service.inspect("editor.tabSize", overrides).workspace_folder == null);
    const watched = try service.settingsFilePaths(allocator);
    defer service.freeSettingsFilePaths(allocator, watched);
    const expected = try std.fs.path.join(allocator, &.{ root, ".minecode", "settings.json" });
    defer allocator.free(expected);
    try std.testing.expectEqual(@as(usize, 1), watched.len);
    try std.testing.expectEqualStrings(expected, watched[0]);

    try service.updateResourceValue("editor.tabSize", .{ .integer = 7 }, overrides, .WORKSPACE);
    try std.testing.expectEqual(@as(i64, 7), service.inspect("editor.tabSize", overrides).workspace_folder.?.integer);
    try writeFile(&tmp, io, ".minecode/settings.json", "{\"editor.tabSize\": 9}");
    try service.reload();
    try std.testing.expectEqual(@as(i64, 9), service.getValue("editor.tabSize", overrides).?.integer);
    const original = try tmp.dir.readFileAlloc(io, ".vscode/settings.json", allocator, .limited(1024));
    defer allocator.free(original);
    try std.testing.expectEqualStrings(vscode, original);
}

test "ConfigurationService: workspace file settings and folder override" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try writeFile(&tmp, io, "workspace.code-workspace",
        \\{
        \\  "settings": {
        \\    "editor.tabSize": 3,
        \\    "files.eol": "\n"
        \\  }
        \\}
    );
    try tmp.dir.createDirPath(io, ".minecode");
    try writeFile(&tmp, io, ".minecode/settings.json", "{\"editor.tabSize\": 5}");

    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = try absoluteRoot(&tmp, io, &buffer);
    const workspace_path = try std.fmt.allocPrint(allocator, "{s}/workspace.code-workspace", .{root});
    defer allocator.free(workspace_path);

    const context = try WorkspaceContextService.initWithFolders(allocator, "test", &.{root});
    defer context.deinit();
    try context.setConfiguration(workspace_path);

    const service = try ConfigurationService.init(allocator, io, context, .{});
    defer service.deinit();

    try std.testing.expectEqual(@as(i64, 3), service.getValue("editor.tabSize", .{}).?.integer);
    try std.testing.expectEqualStrings("\n", service.getValue("files.eol", .{}).?.string);

    const file_path = try std.fmt.allocPrint(allocator, "{s}/main.zig", .{root});
    defer allocator.free(file_path);
    try std.testing.expectEqual(
        @as(i64, 5),
        service.getValue("editor.tabSize", .{ .resource = file_path }).?.integer,
    );

    const inspected = service.inspect("editor.tabSize", .{ .resource = file_path });
    try std.testing.expectEqual(@as(i64, 3), inspected.workspace.?.integer);
    try std.testing.expectEqual(@as(i64, 5), inspected.workspace_folder.?.integer);
    try std.testing.expectEqual(@as(i64, 5), inspected.value.?.integer);
    try service.interface().updateResourceValue("editor.tabSize", .{ .integer = 7 }, .{ .resource = file_path }, null);
    try std.testing.expectEqual(@as(i64, 7), service.getValue("editor.tabSize", .{ .resource = file_path }).?.integer);
    try std.testing.expectEqual(@as(i64, 3), service.getValue("editor.tabSize", .{}).?.integer);
    try service.interface().updateResourceValue("files.eol", .{ .string = "\r\n" }, .{ .resource = file_path }, null);
    try std.testing.expectEqualStrings("\r\n", service.getValue("files.eol", .{}).?.string);
    try std.testing.expectEqual(@as(i64, 7), service.getValue("editor.tabSize", .{ .resource = file_path }).?.integer);
}

test "ConfigurationService: reload emits a change event" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, ".minecode");
    try writeFile(&tmp, io, ".minecode/settings.json", "{\"editor.tabSize\": 2}");

    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = try absoluteRoot(&tmp, io, &buffer);
    const context = try WorkspaceContextService.initWithFolders(allocator, "test", &.{root});
    defer context.deinit();
    const service = try ConfigurationService.init(allocator, io, context, .{});
    defer service.deinit();

    const file_path = try std.fmt.allocPrint(allocator, "{s}/main.zig", .{root});
    defer allocator.free(file_path);

    var changes: usize = 0;
    try service.onDidChangeConfiguration(&changes, struct {
        fn changed(_: service_mod.Change, count: *usize) anyerror!void {
            count.* += 1;
        }
    }.changed);

    try writeFile(&tmp, io, ".minecode/settings.json", "{\"editor.tabSize\": 6}");
    try service.interface().reloadConfiguration();
    try service.interface().reloadConfiguration(); // unchanged scopes do not fire twice

    try std.testing.expectEqual(@as(usize, 1), changes);
    try std.testing.expectEqual(
        @as(i64, 6),
        service.getValue("editor.tabSize", .{ .resource = file_path }).?.integer,
    );
}

test "ConfigurationService: reload reports added removed updated and override keys only" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, ".minecode");
    try writeFile(&tmp, io, ".minecode/settings.json",
        \\{"files.associations":{"*.foo":"zig"}, "editor.tabSize":2, "editor.insertSpaces":true, "[zig]":{"editor.tabSize":4}}
    );
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = try absoluteRoot(&tmp, io, &buffer);
    const context = try WorkspaceContextService.initWithFolders(allocator, "test", &.{root});
    defer context.deinit();
    const service = try ConfigurationService.init(allocator, io, context, .{});
    defer service.deinit();
    const config = @import("../../../../../platform/configuration/common/configuration.zig");
    const Listener = struct {
        count: usize = 0,
        valid: bool = false,
        fn changed(change: service_mod.Change, self: *@This()) !void {
            self.count += 1;
            self.valid = change.keys.len == 3 and
                config.affectsConfiguration(change, "files.associations") and
                config.affectsConfiguration(change, "editor.tabSize") and
                config.affectsConfiguration(change, "files.eol") and
                !config.affectsConfiguration(change, "editor.insertSpaces") and
                config.affectsConfigurationWithOverrides(change, "editor.wordWrap", "zig") and
                !config.affectsConfigurationWithOverrides(change, "editor.wordWrap", "python");
        }
    };
    var listener: Listener = .{};
    try service.onDidChangeConfiguration(&listener, Listener.changed);
    try service.reload();
    try std.testing.expectEqual(@as(usize, 0), listener.count);
    try writeFile(&tmp, io, ".minecode/settings.json",
        \\{"editor.tabSize":6, "editor.insertSpaces":true, "files.eol":"lf", "[zig]":{"editor.tabSize":4,"editor.wordWrap":"on"}}
    );
    try service.reload();
    try std.testing.expectEqual(@as(usize, 1), listener.count);
    try std.testing.expect(listener.valid);
    try service.reload();
    try std.testing.expectEqual(@as(usize, 1), listener.count);
}

test "ConfigurationService: settings files accept comments and trailing commas" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, ".minecode");
    try writeFile(&tmp, io, ".minecode/settings.json",
        \\{
        \\  // editor settings
        \\  "editor.tabSize": 8,
        \\}
    );

    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = try absoluteRoot(&tmp, io, &buffer);
    const context = try WorkspaceContextService.initWithFolders(allocator, "test", &.{root});
    defer context.deinit();
    const service = try ConfigurationService.init(allocator, io, context, .{});
    defer service.deinit();

    const file_path = try std.fmt.allocPrint(allocator, "{s}/main.zig", .{root});
    defer allocator.free(file_path);
    try std.testing.expectEqual(
        @as(i64, 8),
        service.getValue("editor.tabSize", .{ .resource = file_path }).?.integer,
    );
}

test "ConfigurationService: language overrides from workspace settings" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try writeFile(&tmp, io, "user-settings.json", "{\"editor.tabSize\": 2}");
    try tmp.dir.createDirPath(io, ".minecode");
    try writeFile(&tmp, io, ".minecode/settings.json", "{\"[typescript]\": {\"editor.tabSize\": 4}}");

    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = try absoluteRoot(&tmp, io, &buffer);
    var user_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const user_len = try tmp.dir.realPath(io, &user_buffer);
    const user_path = try std.fmt.allocPrint(allocator, "{s}/user-settings.json", .{user_buffer[0..user_len]});
    defer allocator.free(user_path);

    const context = try WorkspaceContextService.initWithFolders(allocator, "test", &.{root});
    defer context.deinit();
    const service = try ConfigurationService.init(allocator, io, context, .{ .user_settings_paths = &.{user_path} });
    defer service.deinit();

    const resource = try std.fmt.allocPrint(allocator, "{s}/main.zig", .{root});
    defer allocator.free(resource);
    try std.testing.expectEqual(@as(i64, 2), service.getValue("editor.tabSize", .{ .resource = resource }).?.integer);
    try std.testing.expectEqual(@as(i64, 4), service.getValue("editor.tabSize", .{ .resource = resource, .override_identifier = "typescript" }).?.integer);
    const first = service.getValue("editor.tabSize", .{ .resource = resource, .override_identifier = "typescript" }).?;
    try std.testing.expectEqual(@as(i64, 2), service.getValue("editor.tabSize", .{ .resource = resource, .override_identifier = "python" }).?.integer);
    try std.testing.expectEqual(first, service.getValue("editor.tabSize", .{ .resource = resource, .override_identifier = "typescript" }).?);
    try std.testing.expectEqual(@as(i64, 4), first.integer);
    const typescript_inspect = service.inspect("editor.tabSize", .{ .resource = resource, .override_identifier = "typescript" });
    try std.testing.expectEqual(@as(i64, 4), typescript_inspect.value.?.integer);
    try std.testing.expectEqual(@as(usize, 1), typescript_inspect.override_identifiers.len);
    try std.testing.expectEqualStrings("typescript", typescript_inspect.override_identifiers[0]);
    try service.interface().updateResourceValue("editor.tabSize", .{ .integer = 6 }, .{ .resource = resource, .override_identifier = "typescript" }, null);
    try std.testing.expectEqual(@as(i64, 6), service.getValue("editor.tabSize", .{ .resource = resource, .override_identifier = "typescript" }).?.integer);
    try std.testing.expectEqual(@as(i64, 2), service.getValue("editor.tabSize", .{ .resource = resource, .override_identifier = "python" }).?.integer);
    try std.testing.expectEqual(@as(i64, 2), service.getValue("editor.tabSize", .{}).?.integer);
}

test "ConfigurationService: untrusted workspaces ignore restricted workspace values" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, ".minecode");
    try writeFile(&tmp, io, ".minecode/settings.json", "{\"restricted.setting\": 8}");

    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = try absoluteRoot(&tmp, io, &buffer);
    const context = try WorkspaceContextService.initWithFolders(allocator, "test", &.{root});
    defer context.deinit();
    const service = try ConfigurationService.init(allocator, io, context, .{});
    defer service.deinit();
    try service.registry.registerConfiguration("test", &.{.{
        .key = "restricted.setting",
        .value_type = "number",
        .default = std.json.Value{ .integer = 4 },
        .restricted = true,
    }});
    try service.reload();

    const resource = try std.fmt.allocPrint(allocator, "{s}/main.zig", .{root});
    defer allocator.free(resource);
    try std.testing.expectEqual(@as(i64, 8), service.getValue("restricted.setting", .{ .resource = resource }).?.integer);
    service.trusted = false;
    try std.testing.expectEqual(@as(i64, 4), service.getValue("restricted.setting", .{ .resource = resource }).?.integer);
}

test "ConfigurationService: application and machine settings ignore workspace values" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(&tmp, io, "user-settings.json", "{\"application.setting\": 2, \"machine.setting\": 2}");
    try tmp.dir.createDirPath(io, ".minecode");
    try writeFile(&tmp, io, ".minecode/settings.json", "{\"application.setting\": 8, \"machine.setting\": 8}");

    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = try absoluteRoot(&tmp, io, &buffer);
    var user_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const user_len = try tmp.dir.realPath(io, &user_buffer);
    const user_path = try std.fmt.allocPrint(allocator, "{s}/user-settings.json", .{user_buffer[0..user_len]});
    defer allocator.free(user_path);

    const context = try WorkspaceContextService.initWithFolders(allocator, "test", &.{root});
    defer context.deinit();
    const service = try ConfigurationService.init(allocator, io, context, .{ .user_settings_paths = &.{user_path} });
    defer service.deinit();
    try service.registry.registerConfiguration("test", &.{
        .{
            .key = "application.setting",
            .value_type = "number",
            .default = std.json.Value{ .integer = 4 },
            .scope = .APPLICATION,
        },
        .{
            .key = "machine.setting",
            .value_type = "number",
            .default = std.json.Value{ .integer = 4 },
            .scope = .MACHINE_OVERRIDABLE,
        },
    });

    try std.testing.expectEqual(@import("../../../../../platform/configuration/common/configuration.zig").ConfigurationScope.APPLICATION, service.registry.getConfigurationProperties().get("application.setting").?.scope);
    try std.testing.expectEqual(@as(i64, 2), service.user.getValue("application.setting").?.integer);
    const resource = try std.fmt.allocPrint(allocator, "{s}/main.zig", .{root});
    defer allocator.free(resource);
    try std.testing.expectEqual(@as(i64, 2), service.getValue("application.setting", .{ .resource = resource }).?.integer);
    try std.testing.expectEqual(@as(i64, 2), service.inspect("application.setting", .{ .resource = resource }).value.?.integer);
    try std.testing.expect(service.inspect("application.setting", .{ .resource = resource }).workspace == null);
    try std.testing.expectEqual(@as(i64, 2), service.getValue("machine.setting", .{ .resource = resource }).?.integer);
    const machine_value = service.getValue("machine.setting", .{ .resource = resource }).?;
    try std.testing.expectEqual(machine_value, service.getValue("machine.setting", .{ .resource = resource }).?);
    try std.testing.expectEqual(machine_value, service.inspect("machine.setting", .{ .resource = resource }).value.?);
    try std.testing.expect(service.inspect("machine.setting", .{ .resource = resource }).workspace == null);
}

test "ConfigurationService: untrusted workspaces ignore unregistered workspace values" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(&tmp, io, "user-settings.json", "{\"unregistered.setting\": \"userValue\"}");
    try tmp.dir.createDirPath(io, ".minecode");
    try writeFile(&tmp, io, ".minecode/settings.json", "{\"unregistered.setting\": \"workspaceValue\"}");

    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = try absoluteRoot(&tmp, io, &buffer);
    var user_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const user_len = try tmp.dir.realPath(io, &user_buffer);
    const user_path = try std.fmt.allocPrint(allocator, "{s}/user-settings.json", .{user_buffer[0..user_len]});
    defer allocator.free(user_path);
    const context = try WorkspaceContextService.initWithFolders(allocator, "test", &.{root});
    defer context.deinit();
    const service = try ConfigurationService.init(allocator, io, context, .{ .user_settings_paths = &.{user_path} });
    defer service.deinit();

    const resource = try std.fmt.allocPrint(allocator, "{s}/main.zig", .{root});
    defer allocator.free(resource);
    try std.testing.expectEqualStrings("workspaceValue", service.getValue("unregistered.setting", .{ .resource = resource }).?.string);
    const Listener = struct {
        fn onChange(_: @import("../../../../../platform/configuration/common/configuration.zig").Change, count: *usize) anyerror!void {
            count.* += 1;
        }
    };
    var changes: usize = 0;
    try service.onDidChangeConfiguration(&changes, Listener.onChange);
    try service.updateWorkspaceTrust(false);
    try std.testing.expectEqualStrings("userValue", service.getValue("unregistered.setting", .{ .resource = resource }).?.string);
    try std.testing.expect(changes > 0);

    try service.updateWorkspaceTrust(true);
    try std.testing.expectEqualStrings("workspaceValue", service.getValue("unregistered.setting", .{ .resource = resource }).?.string);
    try std.testing.expectEqual(@as(usize, 2), changes);

    try service.registry.registerConfiguration("test", &.{.{ .key = "unregistered.setting", .value_type = "string", .default = std.json.Value{ .string = "default" } }});
    try std.testing.expectEqualStrings("workspaceValue", service.getValue("unregistered.setting", .{ .resource = resource }).?.string);
}

test "ConfigurationService: queued window updates preserve order and publish after disk completion" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    const Window = @import("../../../../../base/common/windowDispatch.zig");
    const configuration = @import("../../../../../platform/configuration/common/configuration.zig");
    var scheduler = try @import("ui").WorkerIo.init(a, io, .{});
    defer scheduler.deinit();
    var window = Window.Queue.initWithWorkerIo(&scheduler);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(&tmp, io, "settings.json", "{}");
    const path = try tmp.dir.realPathFileAlloc(io, "settings.json", a);
    defer a.free(path);
    const workspace = try WorkspaceContextService.initEmpty(a, "test");
    defer workspace.deinit();
    const service = try ConfigurationService.init(a, io, workspace, .{ .user_settings_paths = &.{path} });
    defer service.deinit();
    service.attachWindow(&window);

    const Probe = struct {
        service: *ConfigurationService,
        owner: std.Thread.Id,
        calls: usize = 0,
        failure: ?anyerror = null,
        observed: [2]i64 = .{ 0, 0 },

        fn complete(context: *anyopaque, result: anyerror!void) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            result catch |err| {
                self.failure = err;
                return;
            };
            if (self.owner != std.Thread.getCurrentId()) {
                self.failure = error.WrongThread;
                return;
            }
            self.observed[self.calls] = self.service.getValue("editor.tabSize", .{}).?.integer;
            self.calls += 1;
        }
    };
    var probe = Probe{ .service = service, .owner = std.Thread.getCurrentId() };
    const listener = configuration.UpdateListener{ .context = &probe, .complete = Probe.complete };
    const api = service.interface();
    _ = try api.requestUpdateResourceValue("editor.tabSize", .{ .integer = 7 }, .{}, .USER, listener);
    _ = try api.requestUpdateResourceValue("editor.tabSize", .{ .integer = 9 }, .{}, .USER, listener);
    try std.testing.expectEqual(@as(usize, 0), probe.calls);
    _ = window.dispatch(0);
    try std.testing.expectEqual(@as(usize, 0), probe.calls);
    for (0..3000) |_| {
        _ = window.dispatch(0);
        if (probe.calls == 2 or probe.failure != null) break;
        io.sleep(.fromMilliseconds(1), .awake) catch {};
    }
    if (probe.failure) |err| return err;
    try std.testing.expectEqual(@as(usize, 2), probe.calls);
    try std.testing.expectEqualSlices(i64, &.{ 7, 9 }, &probe.observed);
    const text = try tmp.dir.readFileAlloc(io, "settings.json", a, .unlimited);
    defer a.free(text);
    // JSONC property insertion follows upstream formatting (`": "`), unlike
    // the former whole-tree `std.json.Stringify` writer.
    try std.testing.expect(std.mem.indexOf(u8, text, "\"editor.tabSize\": 9") != null);
}

// The terminal selects ordered settings files in place of browser profiles.
pub fn MountedTests(comptime Desktop: type, comptime createView: anytype, comptime native: type) type {
    const fixture = @import("../../../../test/browser/workbenchTestServices.zig");
    const TestWindow = fixture.TestWindow(Desktop.TerminalWorkbench, createView);
    const configuration = @import("../../../../../platform/configuration/common/configuration.zig");

    const renderFrame = Desktop.renderFrame;
    const frameText = native.frameText;
    const seedFile = fixture.seedFile;
    return struct {
        test "configuration: empty windows bind defaults before opening the first editor" {
            const window = try TestWindow.init(std.testing.allocator, std.testing.io, &.{}, 100, 28);
            defer window.deinit();
            const wb = window.workbench;
            try std.testing.expect(wb.activeTab() == null);
            const service = wb.configuration orelse return error.ConfigurationNotInitialized;
            try std.testing.expectEqual(service.interface().context, wb.configuration_api.context);
            var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena.deinit();
            const data = try wb.extensionHostServices().configurationData(arena.allocator());
            const defaults = data.object.get("defaults").?.object.get("contents").?;
            try std.testing.expect(defaults.object.get("files").?.object.get("exclude").?.object.get("**/.git").?.bool);
            const exclude = service.getValue("files.exclude", .{}).?;
            try std.testing.expect(exclude.object.get("**/.git").?.bool);
        }

        test "configuration: folder observers see the updated workspace settings" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            try tmp.dir.createDirPath(io, ".minecode");
            try writeFile(&tmp, io, ".minecode/settings.json", "{\"editor.tabSize\":7}");
            var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const root = try absoluteRoot(&tmp, io, &buffer);
            const window = try TestWindow.init(allocator, io, &.{}, 100, 28);
            defer window.deinit();
            const wb = window.workbench;
            const user = try fixture.seedFile(allocator, io, &tmp, "user.json", "{\"editor.tabSize\":2}");
            defer allocator.free(user);
            try wb.setUserSettingsPaths(&.{user});
            const service = wb.configuration.?;
            const Observer = struct {
                api: configuration.IConfigurationService,
                seen: [2]i64 = .{ 0, 0 },
                count: usize = 0,

                fn changed(_: workspace_context.WorkspaceFoldersChangeEvent, self: *@This()) !void {
                    if (self.count < self.seen.len) self.seen[self.count] = self.api.getValue("editor.tabSize").?.integer;
                    self.count += 1;
                }
            };
            var observer = Observer{ .api = wb.configuration_api };
            const listener = try wb.workspace.on_did_change_workspace_folders.listenDisposable(&observer, Observer.changed);
            defer listener.dispose();
            try wb.setWorkspaceFolders(&.{root});
            try std.testing.expectEqual(service, wb.configuration.?);
            try wb.setWorkspaceFolders(&.{});
            try std.testing.expectEqual(service, wb.configuration.?);
            try std.testing.expectEqual(2, observer.count);
            try std.testing.expectEqualSlices(i64, &.{ 7, 2 }, &observer.seen);
        }

        test "configuration: cancelled workspace replacement preserves old workspace, terminal root and search view" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            try tmp.dir.createDirPath(io, "old/.minecode");
            try writeFile(&tmp, io, "old/.minecode/settings.json", "{\"editor.tabSize\":7}");
            try tmp.dir.createDirPath(io, "next/.minecode");
            try writeFile(&tmp, io, "next/.minecode/settings.json", "{\"editor.tabSize\":4}");
            var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const base = try absoluteRoot(&tmp, io, &buffer);
            const old_root = try std.fs.path.join(allocator, &.{ base, "old" });
            defer allocator.free(old_root);
            const next_root = try std.fs.path.join(allocator, &.{ base, "next" });
            defer allocator.free(next_root);

            const window = try TestWindow.init(allocator, io, &.{}, 100, 28);
            defer window.deinit();
            const wb = window.workbench;
            const user = try fixture.seedFile(allocator, io, &tmp, "user.json", "{\"editor.tabSize\":2}");
            defer allocator.free(user);
            try wb.setUserSettingsPaths(&.{user});
            try wb.setWorkspaceFolders(&.{old_root});
            try std.testing.expectEqual(@as(i64, 7), wb.configuration_api.getValue("editor.tabSize").?.integer);
            const terminal_service = try wb.terminal_controller.ensureService();
            try std.testing.expectEqualStrings(old_root, terminal_service.options.workspace_root.?);
            try wb.initSidebarFromWorkspace();
            _ = try wb.showActivityById("search");
            const search_view = wb.search_window.view;

            // Cancelling updates makes the replacement fail before any workspace
            // or subscriber state changes; old search and terminal state survive.
            wb.configuration.?.cancelUpdates();
            if (wb.setWorkspaceFolders(&.{next_root})) |_| {
                return error.TestExpectedReplacementFailure;
            } else |_| {}
            try std.testing.expectEqual(@as(usize, 1), wb.workspace.workspaceFolders().len);
            try std.testing.expectEqualStrings(old_root, wb.workspace.workspaceFolders()[0].resource);
            try std.testing.expectEqual(@as(i64, 7), wb.configuration_api.getValue("editor.tabSize").?.integer);
            try std.testing.expectEqualStrings(old_root, wb.terminal_controller.service.?.options.workspace_root.?);
            try std.testing.expect(wb.terminal_controller.service.? == terminal_service);
            try std.testing.expect(wb.search_window.view == search_view);
        }

        test "configuration: workspace folder changes update subscribers, terminal root and multi-root state" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            try tmp.dir.createDirPath(io, "old/.minecode");
            try writeFile(&tmp, io, "old/.minecode/settings.json", "{\"editor.tabSize\":7}");
            try tmp.dir.createDirPath(io, "next/.minecode");
            try writeFile(&tmp, io, "next/.minecode/settings.json", "{\"editor.tabSize\":4}");
            var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const base = try absoluteRoot(&tmp, io, &buffer);
            const old_root = try std.fs.path.join(allocator, &.{ base, "old" });
            defer allocator.free(old_root);
            const next_root = try std.fs.path.join(allocator, &.{ base, "next" });
            defer allocator.free(next_root);

            const window = try TestWindow.init(allocator, io, &.{}, 100, 28);
            defer window.deinit();
            const wb = window.workbench;
            const user = try fixture.seedFile(allocator, io, &tmp, "user.json", "{\"editor.tabSize\":2}");
            defer allocator.free(user);
            try wb.setUserSettingsPaths(&.{user});
            try wb.setWorkspaceFolders(&.{old_root});
            const terminal_service = try wb.terminal_controller.ensureService();
            try wb.initSidebarFromWorkspace();
            _ = try wb.showActivityById("search");
            try std.testing.expect(wb.search_window.view != null);

            const Observer = struct {
                removed_count: usize = 0,
                fn changed(change: workspace_context.WorkspaceFoldersChangeEvent, self: *@This()) !void {
                    _ = change;
                    self.removed_count += 1;
                }
            };
            var observer = Observer{};
            const listener = try wb.workspace.on_did_change_workspace_folders.listenDisposable(&observer, Observer.changed);
            defer listener.dispose();

            try wb.setWorkspaceFolders(&.{next_root});
            try std.testing.expectEqual(@as(i64, 4), wb.configuration_api.getValue("editor.tabSize").?.integer);
            try std.testing.expectEqualStrings(next_root, wb.terminal_controller.service.?.options.workspace_root.?);
            try std.testing.expect(!wb.terminal_controller.service.?.options.multi_root);
            try std.testing.expect(wb.search_window.view == null);

            try wb.setWorkspaceFolders(&.{ old_root, next_root });
            try std.testing.expectEqual(@as(usize, 2), wb.workspace.workspaceFolders().len);
            try std.testing.expect(wb.terminal_controller.service.?.options.multi_root);
            try std.testing.expectEqualStrings(old_root, wb.terminal_controller.service.?.options.workspace_root.?);

            try wb.setWorkspaceFolders(&.{next_root});
            try std.testing.expectEqual(@as(usize, 1), wb.workspace.workspaceFolders().len);
            try std.testing.expectEqualStrings(next_root, wb.terminal_controller.service.?.options.workspace_root.?);
            try std.testing.expect(!wb.terminal_controller.service.?.options.multi_root);

            try wb.setWorkspaceFolders(&.{});
            try std.testing.expectEqual(@as(usize, 0), wb.workspace.workspaceFolders().len);
            try std.testing.expect(wb.terminal_controller.service.?.options.workspace_root == null);
            try std.testing.expectEqual(@as(i64, 2), wb.configuration_api.getValue("editor.tabSize").?.integer);
            try std.testing.expect(observer.removed_count >= 3);
            _ = terminal_service;
        }

        test "configuration: switch user settings profiles without losing listeners" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const first = try fixture.seedFile(allocator, io, &tmp, "one.json",
                \\{"editor.tabSize":2,"scm.countBadge":"off","editor.insertSpaces":true}
            );
            defer allocator.free(first);
            const second = try fixture.seedFile(allocator, io, &tmp, "two.json",
                \\{"editor.tabSize":6,"editor.insertSpaces":true}
            );
            defer allocator.free(second);
            const window = try TestWindow.init(allocator, io, &.{}, 100, 28);
            defer window.deinit();
            const wb = window.workbench;
            try wb.setUserSettingsPaths(&.{first});
            const service = wb.configuration.?;
            const Observer = struct {
                calls: usize = 0,
                precise: bool = true,

                fn changed(change: configuration.Change, self: *@This()) !void {
                    self.calls += 1;
                    self.precise = self.precise and change.source == .WORKSPACE and configuration.affectsConfiguration(change, "editor.tabSize") and
                        configuration.affectsConfiguration(change, "scm.countBadge") and
                        !configuration.affectsConfiguration(change, "editor.insertSpaces");
                }
            };
            var observer = Observer{};
            const listener = try wb.configuration_api.on_did_change_configuration.?.listenDisposable(&observer, Observer.changed);
            defer listener.dispose();
            try wb.setUserSettingsPaths(&.{second});
            try std.testing.expectEqual(service, wb.configuration.?);
            try std.testing.expectEqual(1, observer.calls);
            try std.testing.expect(observer.precise);
            try std.testing.expectEqual(6, wb.configuration_api.getValue("editor.tabSize").?.integer);
            try wb.setUserSettingsPaths(wb.user_settings_paths);
            try std.testing.expectEqual(1, observer.calls);
            try wb.setUserSettingsPaths(&.{first});
            try std.testing.expectEqual(2, observer.calls);
            try std.testing.expect(observer.precise);
            try std.testing.expectEqualStrings("off", wb.configuration_api.getString("scm.countBadge").?);
            try wb.setUserConfigurationValue("editor.tabSize", .{ .integer = 8 });
            try std.testing.expectEqual(8, wb.configuration_api.getValue("editor.tabSize").?.integer);
        }

        test "configuration: restored windows deliver initial profile values and follow profile and folder switches" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            try tmp.dir.createDirPath(io, "project/.minecode");
            try writeFile(&tmp, io, "project/.minecode/settings.json",
                \\{"workbench.iconMode":"plain","git.enabled":false,"terminal.integrated.allowChords":false,"terminal.integrated.commandsToSkipShell":["-workbench.action.quickOpen","folder.only"],"breadcrumbs.enabled":false}
            );
            const first = try fixture.seedFile(allocator, io, &tmp, "one.json",
                \\{"workbench.iconMode":"plain","git.enabled":false,"terminal.integrated.allowChords":false,"terminal.integrated.commandsToSkipShell":["-workbench.action.quickOpen","profile.one"],"breadcrumbs.enabled":false}
            );
            defer allocator.free(first);
            const second = try fixture.seedFile(allocator, io, &tmp, "two.json",
                \\{"workbench.iconMode":"nerd","git.enabled":true,"terminal.integrated.allowChords":true,"terminal.integrated.commandsToSkipShell":["-workbench.action.quickOpen","profile.two"],"breadcrumbs.enabled":true}
            );
            defer allocator.free(second);
            var root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const root_dir = try absoluteRoot(&tmp, io, &root_buffer);
            const root = try std.fmt.allocPrint(allocator, "{s}/project", .{root_dir});
            defer allocator.free(root);

            var registry = @import("../../../../common/editor/editorFactory.zig").EditorFactoryRegistry.init(allocator);
            defer registry.deinit();
            var groups = [_]@import("../../../../common/editor/editorGroupModel.zig").SerializedEditorGroupModel{.{ .id = 7 }};
            const previous = Desktop.TerminalWorkbench.PreviousState{ .registry = &registry, .data = .{
                .groups = &groups,
                .active_group = 0,
            } };
            const window = try TestWindow.initWithOptions(allocator, io, &.{}, 60, 12, .{
                .initial_user_settings_paths = &.{first},
            }, previous);
            defer window.deinit();
            const wb = window.workbench;
            try std.testing.expectEqual(@as(usize, 1), wb.groupCount());
            try std.testing.expectEqual(@as(usize, 0), wb.tabCount());

            const config_service = wb.configuration.?;
            const themes = wb.theme_controller.theme_service.?;
            try std.testing.expect(themes.configuration == config_service);
            try std.testing.expect(themes.configuration_listener != null);
            try std.testing.expectEqual(.plain, wb.theme_controller.icon_presentation.font_mode);
            try std.testing.expect(wb.workspace_extensions.git.model.configuration_service == config_service);
            try std.testing.expect(wb.workspace_extensions.git.model.configuration_listener != null);
            try std.testing.expect(!wb.workspace_extensions.git.model.configuration_service.?.getBool("git.enabled", true));
            try std.testing.expect(wb.terminal_controller.configuration.configuration_service == config_service);
            try std.testing.expect(wb.terminal_controller.configuration.listener != null);
            try std.testing.expect(!wb.terminal_controller.configuration.allow_chords);
            try std.testing.expect(wb.terminal_controller.skipsShell("profile.one"));
            try std.testing.expect(!wb.terminal_controller.skipsShell("profile.two"));
            try std.testing.expect(!wb.terminal_controller.skipsShell("workbench.action.quickOpen"));
            try std.testing.expectEqual(config_service.interface().context, wb.breadcrumbs.configuration.?.context);
            try std.testing.expect(wb.breadcrumbs.configuration_listener != null);
            try std.testing.expect(!wb.breadcrumbs.settings.enabled);

            const git_listener = wb.workspace_extensions.git.model.configuration_listener;
            const terminal_listener = wb.terminal_controller.configuration.listener;
            const breadcrumbs_listener = wb.breadcrumbs.configuration_listener;
            const theme_service_listener = themes.configuration_listener;
            const theme_controller_listener = wb.theme_controller.configuration_listener.?.listener_id;
            const listeners = config_service.change_emitter.listenerCount();

            const Counter = struct {
                count: usize = 0,
                fn changed(self: *@This()) !void {
                    self.count += 1;
                }
            };
            var icons: Counter = .{};
            const icon_listener = try wb.theme_controller.on_did_change_icons.listenSignal(&icons, Counter.changed);
            defer icon_listener.dispose();

            try wb.setUserSettingsPaths(&.{second});
            try std.testing.expectEqual(@as(usize, 1), icons.count);
            try std.testing.expectEqual(.nerd, wb.theme_controller.icon_presentation.font_mode);
            try std.testing.expect(wb.workspace_extensions.git.model.configuration_service.?.getBool("git.enabled", true));
            try std.testing.expect(wb.terminal_controller.configuration.allow_chords);
            try std.testing.expect(wb.terminal_controller.skipsShell("profile.two"));
            try std.testing.expect(!wb.terminal_controller.skipsShell("profile.one"));
            try std.testing.expect(wb.breadcrumbs.settings.enabled);
            try std.testing.expectEqual(listeners, config_service.change_emitter.listenerCount());
            try std.testing.expectEqual(git_listener, wb.workspace_extensions.git.model.configuration_listener);
            try std.testing.expectEqual(terminal_listener, wb.terminal_controller.configuration.listener);
            try std.testing.expectEqual(breadcrumbs_listener, wb.breadcrumbs.configuration_listener);
            try std.testing.expectEqual(theme_service_listener, themes.configuration_listener);
            try std.testing.expectEqual(theme_controller_listener, wb.theme_controller.configuration_listener.?.listener_id);

            try wb.setWorkspaceFolders(&.{root});
            try std.testing.expectEqual(@as(usize, 2), icons.count);
            try std.testing.expectEqual(.plain, wb.theme_controller.icon_presentation.font_mode);
            try std.testing.expect(!wb.workspace_extensions.git.model.configuration_service.?.getBool("git.enabled", true));
            try std.testing.expect(!wb.terminal_controller.configuration.allow_chords);
            try std.testing.expect(wb.terminal_controller.skipsShell("folder.only"));
            try std.testing.expect(!wb.terminal_controller.skipsShell("profile.two"));
            try std.testing.expect(!wb.breadcrumbs.settings.enabled);
            try std.testing.expect(wb.workspace_extensions.git.model.configuration_service == config_service);
            try std.testing.expectEqual(listeners, config_service.change_emitter.listenerCount());

            try wb.setWorkspaceFolders(&.{});
            try std.testing.expectEqual(@as(usize, 3), icons.count);
            try std.testing.expectEqual(.nerd, wb.theme_controller.icon_presentation.font_mode);
            try std.testing.expect(wb.workspace_extensions.git.model.configuration_service.?.getBool("git.enabled", true));
            try std.testing.expect(wb.terminal_controller.configuration.allow_chords);
            try std.testing.expect(wb.terminal_controller.skipsShell("profile.two"));
            try std.testing.expect(!wb.terminal_controller.skipsShell("folder.only"));
            try std.testing.expect(wb.breadcrumbs.settings.enabled);
            try std.testing.expectEqual(listeners, config_service.change_emitter.listenerCount());
            try std.testing.expectEqual(theme_controller_listener, wb.theme_controller.configuration_listener.?.listener_id);
            try std.testing.expectEqual(theme_service_listener, themes.configuration_listener);
        }

        test "Workbench: declarative markdown configuration applies to open tabs" {
            const allocator = std.testing.allocator;
            var registry = extensions_registry.scan(allocator, std.testing.io, &.{"vscode/extensions/markdown-basics"}) catch return error.SkipZigTest;
            defer registry.deinit();
            if (registry.language("markdown") == null) return error.SkipZigTest;

            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "README.md", .data = "# Hello\n" });
            var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const length = try tmp.dir.realPathFile(std.testing.io, "README.md", &buffer);

            const workbench_window = try TestWindow.init(allocator, std.testing.io, &.{buffer[0..length]}, 40, 9);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();
            workbench.setDeclarativeExtensions(&registry);

            const key = "diffEditor.ignoreTrimWhitespace";
            const markdown = @import("../../../../../platform/configuration/common/configuration.zig").Overrides{ .override_identifier = "markdown" };
            try std.testing.expectEqual(false, workbench.configuration.?.getValue(key, markdown).?.bool);
            try workbench.setUserSettingsPaths(&.{});
            try std.testing.expectEqual(false, workbench.configuration.?.getValue(key, markdown).?.bool);

            const tab = workbench.activeTab().?;
            try std.testing.expectEqualStrings("markdown", tab.editor.languageId());
            const config = tab.editor.language_service.getLanguageConfiguration("markdown") orelse return error.TestUnexpectedResult;
            try std.testing.expect(config.comments != null);
            try std.testing.expectEqualStrings("<!--", config.comments.?.blockComment.?[0]);
            try std.testing.expect(config.folding.?.offSide orelse false);
        }

        test "Workbench: extension configuration contributions reload as one delta" {
            const a = std.testing.allocator;
            const window = try TestWindow.init(a, std.testing.io, &.{}, 40, 9);
            defer window.deinit();
            const workbench = window.workbench;
            const config = workbench.configuration.?;
            const Change = @import("../../../../../platform/configuration/common/configuration.zig").Change;
            const Listener = struct {
                count: usize = 0,
                fn changed(_: Change, self: *@This()) !void {
                    self.count += 1;
                }
            };
            var listener = Listener{};
            const id = try config.listenConfigurationChange(&listener, Listener.changed);
            var listening = true;
            defer if (listening) config.unlistenConfigurationChange(id);
            const first = try std.json.parseFromSlice(std.json.Value, a, "{\"contributes\":{\"configuration\":{\"properties\":{\"test.first\":{\"type\":\"boolean\",\"default\":true}}}}}", .{});
            defer first.deinit();
            const second = try std.json.parseFromSlice(std.json.Value, a, "{\"contributes\":{\"configuration\":{\"properties\":{\"test.second\":{\"type\":\"boolean\",\"default\":true}}}}}", .{});
            defer second.deinit();
            const Description = @import("../../../extensions/common/extensionHostManager.zig").ExtensionDescription;
            const descriptions = [_]Description{
                .{ .path = "", .parsed = first, .manifest = first.value, .identifier = "test.one", .activation_events = &.{} },
                .{ .path = "", .parsed = second, .manifest = second.value, .identifier = "test.two", .activation_events = &.{} },
            };
            try @import("../../../extensions/common/abstractExtensionService.zig").doHandleExtensionPoints(&workbench.extension_points, null, &descriptions);
            try config.reload();
            try std.testing.expectEqual(@as(usize, 1), listener.count);
            try std.testing.expect(config.getBool("test.first", false));
            try std.testing.expect(config.getBool("test.second", false));
            // The same extension-point handler removes the first extension's
            // properties without disturbing the other extension.
            try @import("../../../extensions/common/abstractExtensionService.zig").doHandleExtensionPoints(&workbench.extension_points, &descriptions, descriptions[1..]);
            try config.reload();
            try std.testing.expectEqual(@as(usize, 2), listener.count);
            try std.testing.expect(!config.getBool("test.first", false));
            try std.testing.expect(config.getBool("test.second", false));

            // Rebuilding the configuration models for a different settings path or
            // workspace does not recreate the window's extension-point registry.
            config.unlistenConfigurationChange(id);
            listening = false;
            const registry = config.registry;
            try workbench.setUserSettingsPaths(&.{});
            try std.testing.expect(workbench.configuration.?.registry == registry);
            try std.testing.expect(!workbench.configuration.?.getBool("test.first", false));
            try std.testing.expect(workbench.configuration.?.getBool("test.second", false));
            try workbench.setWorkspaceFolders(&.{});
            try std.testing.expect(workbench.configuration.?.registry == registry);
            try std.testing.expect(workbench.configuration.?.getBool("test.second", false));
        }

        test "Workbench: editor settings apply to open editors and reload" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();

            const path = try seedFile(allocator, io, &tmp, "settings_editor.txt", "alpha beta\nbeta\n");
            defer allocator.free(path);
            var settings_file = try tmp.dir.createFile(io, "editor-settings.json", .{});
            try settings_file.writeStreamingAll(io, "{\"editor.lineNumbers\":\"relative\",\"editor.renderWhitespace\":\"all\",\"editor.matchBrackets\":\"never\"}");
            settings_file.close(io);

            var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const root_len = try tmp.dir.realPath(io, &buffer);
            const settings_path = try std.fmt.allocPrint(allocator, "{s}/editor-settings.json", .{buffer[0..root_len]});
            defer allocator.free(settings_path);

            const workbench_window = try TestWindow.init(allocator, io, &.{path}, 60, 12);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();
            try workbench.setUserSettingsPaths(&.{settings_path});

            const tab = workbench.activeTab().?;
            try std.testing.expectEqual(
                editor_options.RenderLineNumbersType.Relative,
                tab.view.terminal_view_host.options.get(.lineNumbers).render_type,
            );
            try std.testing.expectEqual(
                editor_options.RenderWhitespace.all,
                tab.view.terminal_view_host.options.get(.renderWhitespace),
            );
            try std.testing.expectEqual(
                editor_options.MatchBrackets.never,
                tab.view.terminal_view_host.options.get(.matchBrackets),
            );
            try std.testing.expectEqual(editor_options.MatchBrackets.never, tab.editor.contribution_options.get(.matchBrackets));

            // The settings change must reach the view-line options, not just the
            // computed-options store: the open editor renders middle dots for spaces.
            var rendered: std.Io.Writer.Allocating = .init(allocator);
            defer rendered.deinit();
            try renderFrame(workbench, &rendered.writer);
            const frame = try frameText(allocator, workbench.ui_window.grid());
            defer allocator.free(frame);
            try std.testing.expect(std.mem.indexOf(u8, frame, "\u{00B7}") != null);

            // Editing the file and re-applying the layer updates the open editor.
            var reloaded_settings = try tmp.dir.createFile(io, "editor-settings.json", .{ .truncate = true });
            try reloaded_settings.writeStreamingAll(io, "{\"editor.lineNumbers\":\"off\"}");
            reloaded_settings.close(io);
            try workbench.setUserSettingsPaths(&.{settings_path});
            try std.testing.expectEqual(
                editor_options.RenderLineNumbersType.Off,
                tab.view.terminal_view_host.options.get(.lineNumbers).render_type,
            );
        }

        test "Workbench: files.associations change the opened editor language" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();

            var settings_file = try tmp.dir.createFile(io, "settings.json", .{});
            try settings_file.writeStreamingAll(io, "{\"files.associations\":{\"*.custom\":\"zig\"}}");
            settings_file.close(io);
            var settings_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const settings_dir_len = try tmp.dir.realPath(io, &settings_buffer);
            const settings_path = try std.fs.path.join(allocator, &.{ settings_buffer[0..settings_dir_len], "settings.json" });
            defer allocator.free(settings_path);

            const path = try seedFile(allocator, io, &tmp, "sample.custom", "body");
            defer allocator.free(path);

            const workbench_window = try TestWindow.init(allocator, io, &.{}, 40, 9);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();
            try workbench.setUserSettingsPaths(&.{settings_path});
            try workbench.openPath(path);

            try std.testing.expectEqualStrings("zig", workbench.activeTab().?.editor.languageId());
            // A resolved document has no group or tab yet. It must see the
            // same initial mapping and the same synchronous change.
            var reference = try workbench.text_model_api.createModelFromText(try std.Uri.parse("test:/other.custom"), "other.custom", "body", null, true);
            defer reference.dispose();
            try std.testing.expectEqualStrings("zig", reference.object.getLanguageId());
            try workbench.setUserConfigurationValue("files.associations", null);
            try std.testing.expectEqualStrings("plaintext", workbench.activeTab().?.editor.languageId());
            try std.testing.expectEqualStrings("plaintext", reference.object.getLanguageId());
        }

        test "Workbench: language overrides reach open editors through IConfigurationService" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const settings = try fixture.seedFile(allocator, io, &tmp, "settings.json",
                \\{"files.associations":{"*.custom":"zig"},"[zig]":{"editor.lineNumbers":"off"}}
            );
            defer allocator.free(settings);
            const path = try seedFile(allocator, io, &tmp, "override.custom", "body");
            defer allocator.free(path);

            const workbench_window = try TestWindow.initWithOptions(allocator, io, &.{}, 40, 9, .{
                .initial_user_settings_paths = &.{settings},
            }, null);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();
            try workbench.openPath(path);
            const tab = workbench.activeTab().?;
            try std.testing.expectEqualStrings("zig", tab.editor.languageId());
            try std.testing.expectEqual(
                editor_options.RenderLineNumbersType.Off,
                tab.view.terminal_view_host.options.get(.lineNumbers).render_type,
            );
            // The override is read through the resource/language-aware interface.
            const reader_value = workbench.editor_configuration.configuration.getValueWithOverrides("editor.lineNumbers", .{
                .override_identifier = "zig",
                .resource = tab.editor.path,
            }) orelse return error.MissingOverride;
            try std.testing.expectEqualStrings("off", reader_value.string);
        }
    };
}

const editor_options = @import("../../../../../editor/common/config/editorOptions.zig");
const extensions_registry = @import("../../../extensions/common/extensionsRegistry.zig");
