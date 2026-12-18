// Port of the local-extension subset of
// `src/vs/workbench/contrib/extensions/test/electron-browser/extensionsWorkbenchService.test.ts`.
//
// Terminal adaptation: the service scans local directories instead of a
// gallery/extension-management server. Installed inventory, enablement state,
// change events, persistence through an injected Store and refresh are
// covered; gallery install/update, extension packs, recommendations and
// running-extension state are not ported.
const std = @import("std");
const service_mod = @import("../../browser/extensionsWorkbenchService.zig");
const enablement_mod = @import("../../../../services/extensionManagement/browser/extensionEnablementService.zig");
const quick_input = @import("../../../../../platform/quickinput/common/quickInput.zig");
const Emitter = @import("../../../../../base/common/event.zig").Emitter;
const ExtensionsWorkbenchService = service_mod.ExtensionsWorkbenchService;
const ExtensionEnablementService = enablement_mod.ExtensionEnablementService;
const Store = enablement_mod.Store;

const io = std.testing.io;
const testing = std.testing;

const TestStore = struct {
    value: ?[]u8 = null,
    allocator: std.mem.Allocator,

    fn init(allocator: std.mem.Allocator) TestStore {
        return .{ .allocator = allocator };
    }

    fn deinit(self: *TestStore) void {
        if (self.value) |value| self.allocator.free(value);
    }

    fn store(self: *TestStore) Store {
        return .{ .context = self, .load = load, .save = save };
    }

    fn load(context: *anyopaque, allocator: std.mem.Allocator) anyerror!?[]const u8 {
        const self: *TestStore = @ptrCast(@alignCast(context));
        const value = self.value orelse return null;
        const copy = try allocator.dupe(u8, value);
        return @as(?[]const u8, copy);
    }

    fn save(context: *anyopaque, value: []const u8) anyerror!void {
        const self: *TestStore = @ptrCast(@alignCast(context));
        if (self.value) |old| self.allocator.free(old);
        self.value = try self.allocator.dupe(u8, value);
    }
};

const InputFake = struct {
    allocator: std.mem.Allocator,
    result: ?[]const u8,
    placeholder: ?[]const u8 = null,
    on_show: Emitter(void),
    on_hide: Emitter(void),

    fn init(allocator: std.mem.Allocator, result: ?[]const u8) InputFake {
        return .{
            .allocator = allocator,
            .result = result,
            .on_show = Emitter(void).init(allocator),
            .on_hide = Emitter(void).init(allocator),
        };
    }

    fn deinit(self: *InputFake) void {
        self.on_show.deinit();
        self.on_hide.deinit();
    }

    fn service(self: *InputFake) quick_input.IQuickInputService {
        return .{
            .quick_access = undefined,
            .context = self,
            .pick_fn = unexpectedPick,
            .input_fn = input,
            .show_session_fn = unexpectedSession,
            .update_session_fn = unexpectedUpdate,
            .hide_session_fn = unexpectedHide,
            .on_show = &self.on_show,
            .on_hide = &self.on_hide,
        };
    }

    fn input(context: *anyopaque, placeholder: []const u8, handler: quick_input.InputResultHandler, handler_context: *anyopaque) anyerror!void {
        const self: *InputFake = @ptrCast(@alignCast(context));
        self.placeholder = placeholder;
        try handler(handler_context, self.result);
    }
    fn unexpectedPick(_: *anyopaque, _: []const quick_input.QuickPickItem, _: quick_input.IPickOptions, _: quick_input.PickResultHandler, _: *anyopaque) anyerror!void {
        return error.Unexpected;
    }
    fn unexpectedSession(_: *anyopaque, _: quick_input.SessionOptions, _: quick_input.SessionCallbacks) anyerror!void {
        return error.Unexpected;
    }
    fn unexpectedUpdate(_: *anyopaque, _: *anyopaque, _: quick_input.SessionUpdate) anyerror!bool {
        return error.Unexpected;
    }
    fn unexpectedHide(_: *anyopaque, _: *anyopaque) void {}
};

const Fixture = struct {
    tmp: std.testing.TmpDir,
    system: []u8,
    user: []u8,
    root: []u8,
    allocator: std.mem.Allocator,

    fn init(allocator: std.mem.Allocator) !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        try tmp.dir.createDirPath(io, "system");
        try tmp.dir.createDirPath(io, "user");
        var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(io, &path_buffer);
        const root = try allocator.dupe(u8, path_buffer[0..length]);
        errdefer allocator.free(root);
        return .{
            .tmp = tmp,
            .system = try std.fs.path.join(allocator, &.{ root, "system" }),
            .user = try std.fs.path.join(allocator, &.{ root, "user" }),
            .root = root,
            .allocator = allocator,
        };
    }

    fn deinit(self: *Fixture) void {
        self.allocator.free(self.system);
        self.allocator.free(self.user);
        self.allocator.free(self.root);
        self.tmp.cleanup();
    }

    fn write(self: *Fixture, builtin: bool, folder: []const u8, manifest: []const u8) !void {
        var dir_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const dir = try std.fmt.bufPrint(&dir_buffer, "{s}/{s}", .{ if (builtin) "system" else "user", folder });
        try self.tmp.dir.createDirPath(io, dir);
        var file_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const file = try std.fmt.bufPrint(&file_buffer, "{s}/package.json", .{dir});
        try self.tmp.dir.writeFile(io, .{ .sub_path = file, .data = manifest });
    }
};

test "test for empty installed extensions" {
    const allocator = testing.allocator;
    var fixture = try Fixture.init(allocator);
    defer fixture.deinit();
    var enablement = try ExtensionEnablementService.init(allocator, null);
    defer enablement.deinit();
    var service = try ExtensionsWorkbenchService.init(allocator, io, .{
        .system_location = fixture.system,
        .user_location = fixture.user,
        .enablement = enablement,
    });
    defer service.deinit();

    try testing.expectEqual(@as(usize, 0), service.queryLocal().len);
    try testing.expectEqual(@as(usize, 0), service.enabledDescriptions().len);
}

test "test for installed extensions" {
    const allocator = testing.allocator;
    var fixture = try Fixture.init(allocator);
    defer fixture.deinit();
    try fixture.write(true, "pub.system-extension-1.0.0",
        \\{"name":"system-extension","publisher":"pub","version":"1.0.0","engines":{"vscode":"*"},"displayName":"System Extension"}
    );
    try fixture.write(false, "pub.user-extension-1.0.0",
        \\{"name":"user-extension","publisher":"pub","version":"1.0.0","engines":{"vscode":"*"},"displayName":"User Extension"}
    );

    var enablement = try ExtensionEnablementService.init(allocator, null);
    defer enablement.deinit();
    var service = try ExtensionsWorkbenchService.init(allocator, io, .{
        .system_location = fixture.system,
        .user_location = fixture.user,
        .enablement = enablement,
    });
    defer service.deinit();

    try testing.expectEqual(@as(usize, 2), service.queryLocal().len);
    try testing.expectEqual(@as(usize, 2), service.enabledDescriptions().len);
    try testing.expectEqual(@as(usize, 1), service.systemExtensions().len);
    try testing.expectEqual(@as(usize, 1), service.userExtensions().len);

    const builtin = service.find("pub.system-extension").?;
    try testing.expect(builtin.is_builtin);
    try testing.expectEqualStrings("System Extension", builtin.display_name);
    try testing.expect(builtin.isEnabled());

    const user = service.find("pub.user-extension").?;
    try testing.expect(!user.is_builtin);
    try testing.expectEqualStrings("User Extension", user.display_name);
}

test "ExtensionsWorkbenchService: install command accepts VSIX paths and Git remotes" {
    const allocator = std.testing.allocator;
    var fixture = try Fixture.init(allocator);
    defer fixture.deinit();
    var enablement = try ExtensionEnablementService.init(allocator, null);
    defer enablement.deinit();
    var service = try ExtensionsWorkbenchService.init(allocator, io, .{
        .system_location = fixture.system,
        .user_location = fixture.user,
        .enablement = enablement,
    });
    defer service.deinit();
    var input = InputFake.init(allocator, null);
    defer input.deinit();
    service.quick_input = input.service();

    for ([_][]const u8{
        "https://github.com/org/repo.git",
        "ssh://git@example.com:2222/org/repo.git",
        "git@github.com:org/repo.git",
        "fixtures/example.vsix",
        "C:\\fixtures\\example.VSIX",
    }) |source| {
        input.result = source;
        // The source passed validation and reached the management operation,
        // which needs an attached window in this headless service test.
        try testing.expectError(error.ExtensionManagementUnavailable, service.installFromVSIX());
        try testing.expect(std.mem.indexOf(u8, input.placeholder.?, "Git URL") != null);
    }
    for ([_][]const u8{ "extension.vsixx", "publisher.extension", "git@github.com" }) |source| {
        input.result = source;
        try testing.expectError(error.InvalidVSIXPath, service.installFromVSIX());
    }
    input.result = "";
    try service.installFromVSIX();
    input.result = null;
    try service.installFromVSIX();
}

test "test system extensions can be disabled" {
    const allocator = testing.allocator;
    var fixture = try Fixture.init(allocator);
    defer fixture.deinit();
    try fixture.write(true, "pub.system-extension-1.0.0",
        \\{"name":"system-extension","publisher":"pub","version":"1.0.0","engines":{"vscode":"*"}}
    );
    try fixture.write(false, "pub.user-extension-1.0.0",
        \\{"name":"user-extension","publisher":"pub","version":"1.0.0","engines":{"vscode":"*"}}
    );

    const Observer = struct {
        count: usize = 0,
        fn run(self: *@This()) !void {
            self.count += 1;
        }
    };
    var observer = Observer{};
    var enablement = try ExtensionEnablementService.init(allocator, null);
    defer enablement.deinit();
    var service = try ExtensionsWorkbenchService.init(allocator, io, .{
        .system_location = fixture.system,
        .user_location = fixture.user,
        .enablement = enablement,
    });
    defer service.deinit();
    _ = try service.on_change.listenSignal(&observer, Observer.run);

    try testing.expect(try service.setEnablement("pub.system-extension", .DisabledGlobally));
    try testing.expectEqual(@as(usize, 1), observer.count);
    try testing.expect(!service.find("pub.system-extension").?.isEnabled());
    try testing.expectEqual(@as(usize, 1), service.enabledDescriptions().len);
    try testing.expectEqualStrings("pub.user-extension", service.enabledDescriptions()[0].identifier);
    // The raw system scan still reports the installed disabled extension.
    try testing.expectEqual(@as(usize, 1), service.systemExtensions().len);

    try testing.expect(try service.setEnablement("pub.system-extension", .EnabledGlobally));
    try testing.expect(service.find("pub.system-extension").?.isEnabled());
    try testing.expectEqual(@as(usize, 2), service.enabledDescriptions().len);
}

test "test enablement state is persisted and restored from the store" {
    const allocator = testing.allocator;
    var fixture = try Fixture.init(allocator);
    defer fixture.deinit();
    try fixture.write(true, "pub.system-extension-1.0.0",
        \\{"name":"system-extension","publisher":"pub","version":"1.0.0","engines":{"vscode":"*"}}
    );

    var store = TestStore.init(allocator);
    defer store.deinit();
    var enablement = try ExtensionEnablementService.init(allocator, store.store());
    defer enablement.deinit();
    var service = try ExtensionsWorkbenchService.init(allocator, io, .{
        .system_location = fixture.system,
        .user_location = fixture.user,
        .enablement = enablement,
    });
    defer service.deinit();
    try testing.expect(try service.setEnablement("pub.system-extension", .DisabledGlobally));
    try testing.expectEqualStrings("[{\"id\":\"pub.system-extension\"}]", store.value.?);

    // A second service created from the same profile state sees the disabled
    // extension and excludes it from the declarative scan input.
    var restored_enablement = try ExtensionEnablementService.init(allocator, store.store());
    defer restored_enablement.deinit();
    var restored = try ExtensionsWorkbenchService.init(allocator, io, .{
        .system_location = fixture.system,
        .user_location = fixture.user,
        .enablement = restored_enablement,
    });
    defer restored.deinit();
    try testing.expect(!restored.find("pub.system-extension").?.isEnabled());
    try testing.expectEqual(@as(usize, 0), restored.enabledDescriptions().len);
}

test "test refresh picks up a newly installed user extension" {
    const allocator = testing.allocator;
    var fixture = try Fixture.init(allocator);
    defer fixture.deinit();
    try fixture.write(true, "pub.system-extension-1.0.0",
        \\{"name":"system-extension","publisher":"pub","version":"1.0.0","engines":{"vscode":"*"}}
    );
    var enablement = try ExtensionEnablementService.init(allocator, null);
    defer enablement.deinit();
    var service = try ExtensionsWorkbenchService.init(allocator, io, .{
        .system_location = fixture.system,
        .user_location = fixture.user,
        .enablement = enablement,
    });
    defer service.deinit();
    try testing.expectEqual(@as(usize, 1), service.queryLocal().len);

    try fixture.write(false, "pub.user-extension-1.0.0",
        \\{"name":"user-extension","publisher":"pub","version":"1.0.0","engines":{"vscode":"*"}}
    );
    try service.refresh();
    try testing.expectEqual(@as(usize, 2), service.queryLocal().len);
    try testing.expect(service.find("pub.user-extension") != null);
}

test "effective local extension host inventory uses enabled merged descriptions" {
    const allocator = testing.allocator;
    const host = @import("../../../../services/extensions/common/abstractExtensionService.zig");
    var fixture = try Fixture.init(allocator);
    defer fixture.deinit();
    try fixture.write(true, "bundled", "{\"name\":\"bundled\",\"publisher\":\"pub\",\"version\":\"1.0.0\",\"engines\":{\"vscode\":\"*\"},\"main\":\"./extension.js\"}");
    try fixture.write(true, "theme", "{\"name\":\"theme\",\"publisher\":\"pub\",\"version\":\"1.0.0\",\"engines\":{\"vscode\":\"*\"}}");
    try fixture.write(true, "override", "{\"name\":\"override\",\"publisher\":\"pub\",\"version\":\"1.0.0\",\"engines\":{\"vscode\":\"*\"}}");
    try fixture.write(false, "override-2.0.0", "{\"name\":\"override\",\"publisher\":\"pub\",\"version\":\"2.0.0\",\"engines\":{\"vscode\":\"*\"},\"main\":\"./extension.js\"}");
    try fixture.write(false, "disabled", "{\"name\":\"disabled\",\"publisher\":\"pub\",\"version\":\"1.0.0\",\"engines\":{\"vscode\":\"*\"}}");
    try fixture.tmp.dir.createDirPath(io, "runtime/extensions/bundled");
    try fixture.tmp.dir.writeFile(io, .{ .sub_path = "runtime/extensions/bundled/package.json", .data = "{\"name\":\"bundled\",\"publisher\":\"pub\",\"version\":\"1.0.0\",\"engines\":{\"vscode\":\"*\"},\"main\":\"./extension.js\"}" });
    try fixture.tmp.dir.writeFile(io, .{ .sub_path = "runtime/extensions/bundled/extension.js", .data = "exports.activate = () => {};" });
    const runtime = try std.fs.path.join(allocator, &.{ fixture.root, "runtime" });
    defer allocator.free(runtime);

    var enablement = try ExtensionEnablementService.init(allocator, null);
    defer enablement.deinit();
    var service = try ExtensionsWorkbenchService.init(allocator, io, .{ .system_location = fixture.system, .user_location = fixture.user, .enablement = enablement });
    defer service.deinit();
    try testing.expect(try service.setEnablement("pub.disabled", .DisabledGlobally));
    const paths = try host.resolveEnabledPaths(allocator, io, service.enabledDescriptions(), runtime);
    defer host.freePaths(allocator, paths);
    const descriptions = try host.readExtensions(allocator, io, paths);
    defer {
        for (descriptions) |*description| description.deinit(allocator);
        allocator.free(descriptions);
    }
    try testing.expectEqual(@as(usize, 3), descriptions.len);
    for (descriptions) |description| {
        if (std.mem.eql(u8, description.identifier, "pub.bundled")) {
            try testing.expect(description.is_builtin);
            const expected = try std.fs.path.join(allocator, &.{ runtime, "extensions", "bundled" });
            defer allocator.free(expected);
            try testing.expectEqualStrings(expected, description.path);
        } else if (std.mem.eql(u8, description.identifier, "pub.theme")) {
            try testing.expect(description.is_builtin);
            try testing.expect(description.manifest.object.get("main") == null);
            try testing.expectEqualStrings(service.find("pub.theme").?.location, description.path);
        } else if (std.mem.eql(u8, description.identifier, "pub.override")) {
            try testing.expect(!description.is_builtin);
            try testing.expect(!description.is_under_development);
            try testing.expectEqualStrings("2.0.0", description.manifest.object.get("version").?.string);
            try testing.expectEqualStrings(service.find("pub.override").?.location, description.path);
        } else return error.UnexpectedHostExtension;
    }
}

test "ExtensionsWorkbenchService: pages retain independent default gallery models" {
    const allocator = testing.allocator;
    const gallery = @import("../../../../../platform/extensionManagement/common/extensionGalleryService.zig");
    var enablement = try ExtensionEnablementService.init(allocator, null);
    defer enablement.deinit();
    const service = try ExtensionsWorkbenchService.init(allocator, io, .{ .enablement = enablement });
    defer service.deinit();
    const first = try gallery.Page.parse(allocator,
        \\{"results":[{"extensions":[{"extensionName":"one","publisher":{"publisherName":"pub"},"versions":[{"version":"1.0.0"}]}]}]}
    );
    try service.setGalleryPage(first, false, .popular);
    const second = try gallery.Page.parse(allocator,
        \\{"results":[{"extensions":[{"extensionName":"two","publisher":{"publisherName":"pub"},"versions":[{"version":"2.0.0"}]}]}]}
    );
    try service.setGalleryPage(second, true, .popular);
    const search = try gallery.Page.parse(allocator,
        \\{"results":[{"extensions":[{"extensionName":"three","publisher":{"publisherName":"pub"},"versions":[{"version":"3.0.0"}]}]}]}
    );
    try service.setGalleryPage(search, false, .search);
    try testing.expectEqual(@as(usize, 2), service.galleryExtensionsFor(.popular).len);
    try testing.expectEqual(@as(usize, 1), service.galleryExtensions().len);
    try testing.expectEqualStrings("1.0.0", service.find("PUB.ONE").?.version);
    try testing.expectEqualStrings("2.0.0", service.find("pub.two").?.version);
    try testing.expectEqualStrings("3.0.0", service.find("pub.three").?.version);
}

test "ExtensionsWorkbenchService: auto update respects delay, pin, channel and consent" {
    const model = @import("../../common/extensions.zig");
    var local: model.IExtension = .{ .identifier = "pub.extension", .name = "extension", .display_name = "Extension", .description = "", .version = "1.0.0", .publisher = "pub", .categories = &.{}, .location = "", .is_builtin = false, .uuid = "uuid", .executes_code = false };
    var remote = local;
    remote.version = "2.0.0";
    remote.vsix_url = "https://example.test/package";
    remote.last_updated = 1000;
    const twelve_hours = 12 * 60 * 60 * 1000;
    try testing.expect(!service_mod.shouldAutoUpdate(local, remote, 1000 + twelve_hours - 1, 12));
    try testing.expect(service_mod.shouldAutoUpdate(local, remote, 1000 + twelve_hours, 12));
    local.pinned = true;
    try testing.expect(!service_mod.shouldAutoUpdate(local, remote, 1000 + twelve_hours, 12));
    local.pinned = false;
    local.enablement_state = .DisabledWorkspace;
    try testing.expect(!service_mod.shouldAutoUpdate(local, remote, 1000 + twelve_hours, 12));
    local.enablement_state = .EnabledGlobally;
    remote.is_pre_release = true;
    try testing.expect(!service_mod.shouldAutoUpdate(local, remote, 1000 + twelve_hours, 12));
    remote.is_pre_release = false;
    remote.uuid = "republished";
    try testing.expect(!service_mod.shouldAutoUpdate(local, remote, 1000 + twelve_hours, 12));
    remote.uuid = local.uuid;
    remote.executes_code = true;
    try testing.expect(!service_mod.shouldAutoUpdate(local, remote, 1000 + twelve_hours, 12));
    local.executes_code = true;
    try testing.expect(service_mod.shouldAutoUpdate(local, remote, 1000 + twelve_hours, 12));
}

test "ExtensionsWorkbenchService: extension and publisher automatic-update preferences" {
    const model = @import("../../common/extensions.zig");
    var local: model.IExtension = .{ .identifier = "pub.extension", .name = "extension", .display_name = "Extension", .description = "", .version = "1.0.0", .publisher = "Pub", .categories = &.{}, .location = "", .is_builtin = false };
    try testing.expect(service_mod.autoUpdatePolicy(true, &.{}, local));
    try testing.expect(!service_mod.autoUpdatePolicy(true, &.{.{ .string = "pub.extension" }}, local));
    try testing.expect(!service_mod.autoUpdatePolicy(false, &.{}, local));
    try testing.expect(service_mod.autoUpdatePolicy(false, &.{.{ .string = "pub" }}, local));
    try testing.expect(!service_mod.autoUpdatePolicy(false, &.{ .{ .string = "pub" }, .{ .string = "-pub.extension" } }, local));
    try testing.expect(service_mod.autoUpdatePolicy(false, &.{ .{ .string = "pub" }, .{ .string = "pub.extension" } }, local));
    local.pinned = true;
    try testing.expect(!service_mod.autoUpdatePolicy(true, &.{}, local));
    local.is_builtin = true;
    try testing.expect(!service_mod.autoUpdatePolicy(false, &.{.{ .string = "pub" }}, local));
}

test "workspace extensions: folder contributions stay out of the installed inventory" {
    const a = testing.allocator;
    var fixture = try Fixture.init(a);
    defer fixture.deinit();
    const manifest =
        \\{"name":"syntax","publisher":"example","version":"1.0.0","engines":{"vscode":"*"},
        \\ "main":"./entry.js","contributes":{"languages":[{"id":"example-lang"}],
        \\ "configurationDefaults":{"editor.tabSize":17}}}
    ;
    try fixture.tmp.dir.createDirPath(io, ".minecode/extensions/syntax");
    try fixture.tmp.dir.writeFile(io, .{ .sub_path = ".minecode/extensions/syntax/package.json", .data = manifest });
    const enablement = try ExtensionEnablementService.init(a, null);
    defer enablement.deinit();
    const service = try ExtensionsWorkbenchService.init(a, io, .{ .user_location = fixture.user, .enablement = enablement });
    defer service.deinit();

    var empty = try service.scanDeclarative(&.{fixture.system});
    defer empty.deinit();
    try testing.expect(empty.language("example-lang") == null);
    var workspace = try service.scanDeclarative(&.{ fixture.system, fixture.root, fixture.root });
    defer workspace.deinit();
    try testing.expectEqual(@as(usize, 1), workspace.languages.len);
    try testing.expect(workspace.language("example-lang") != null);
    try testing.expect(workspace.extensions[0].configuration_defaults == null);
    try testing.expectEqual(@as(usize, 0), service.enabledDescriptions().len);
    try testing.expectEqual(@as(usize, 0), service.queryLocal().len);

    try fixture.write(false, "syntax", manifest);
    try service.refresh();
    try testing.expect(try service.setEnablement("example.syntax", .DisabledGlobally));
    var disabled = try service.scanDeclarative(&.{fixture.root});
    defer disabled.deinit();
    try testing.expect(disabled.language("example-lang") == null);
}

test "workspace extensions: workspace contributions override enabled user extensions" {
    const a = testing.allocator;
    var fixture = try Fixture.init(a);
    defer fixture.deinit();
    const user_manifest =
        \\{"name":"syntax","publisher":"example","version":"1.0.0","engines":{"vscode":"*"},
        \\ "main":"./entry.js","contributes":{"languages":[{"id":"user-only-lang"}]}}
    ;
    const workspace_manifest =
        \\{"name":"syntax","publisher":"example","version":"1.0.0","engines":{"vscode":"*"},
        \\ "main":"./entry.js","contributes":{"languages":[{"id":"workspace-lang"}]}}
    ;
    try fixture.write(false, "syntax", user_manifest);
    try fixture.tmp.dir.createDirPath(io, ".minecode/extensions/syntax");
    try fixture.tmp.dir.writeFile(io, .{ .sub_path = ".minecode/extensions/syntax/package.json", .data = workspace_manifest });

    const enablement = try ExtensionEnablementService.init(a, null);
    defer enablement.deinit();
    const service = try ExtensionsWorkbenchService.init(a, io, .{ .user_location = fixture.user, .enablement = enablement });
    defer service.deinit();

    var workspace = try service.scanDeclarative(&.{fixture.root});
    defer workspace.deinit();
    try testing.expect(workspace.language("workspace-lang") != null);
    try testing.expect(workspace.language("user-only-lang") == null);
    try testing.expect(workspace.hasWorkspaceExtension("example.syntax"));
    try testing.expectEqual(@as(usize, 1), workspace.extensions.len);
    try testing.expect(workspace.extensions[0].is_workspace);

    // Explicit profile disablement continues to suppress workspace contributions.
    try testing.expect(try service.setEnablement("example.syntax", .DisabledGlobally));
    var disabled = try service.scanDeclarative(&.{fixture.root});
    defer disabled.deinit();
    try testing.expect(disabled.language("workspace-lang") == null);
    try testing.expect(!disabled.hasWorkspaceExtension("example.syntax"));
}
