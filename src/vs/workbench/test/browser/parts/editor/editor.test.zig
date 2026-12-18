// Terminal editor-factory registry coverage for the port of common/editor.ts.
// The native window uses the same deferred registration/start contract as the
// upstream editor group and editor-part tests, without decorator reflection.
const std = @import("std");
const factory = @import("../../../../common/editor/editorFactory.zig");
const EditorFactoryRegistry = factory.EditorFactoryRegistry;
const IEditorSerializer = factory.IEditorSerializer;
const Allocator = std.mem.Allocator;
const EditorInput = @import("../../../../common/editor/editorInput.zig").EditorInput;
const instantiation = @import("../../../../../platform/instantiation/common/instantiationService.zig");
const ServicesAccessor = @import("../../../../../platform/instantiation/common/instantiation.zig").ServicesAccessor;
const ServiceCollection = @import("../../../../../platform/instantiation/common/serviceCollection.zig").ServiceCollection;

test "EditorResourceAccessor: original URI uses the requested side and scheme" {
    const accessor = @import("../../../../common/editor.zig").EditorResourceAccessor;
    const allocator = std.testing.allocator;
    try std.testing.expect(accessor.getOriginalUri(null, .{}) == null);
    var untitled = EditorInput.init(allocator, "untitled");
    defer untitled.deinit();
    untitled.resource = "untitled:Untitled-1";
    try std.testing.expectEqualStrings("untitled", accessor.getOriginalUri(&untitled, .{ .support_side_by_side = .PRIMARY }).?.scheme);
    try std.testing.expectEqualStrings("untitled", accessor.getCanonicalUri(&untitled, .{ .support_side_by_side = .PRIMARY }).?.scheme);
    try std.testing.expect(accessor.getOriginalUri(&untitled, .{ .filter_by_scheme = &.{"file"} }) == null);
    try std.testing.expect(accessor.getCanonicalUri(&untitled, .{ .filter_by_scheme = &.{"file"} }) == null);
    untitled.resource = "vscode-terminal:/1";
    try std.testing.expectEqualStrings("vscode-terminal", accessor.getOriginalUri(&untitled, .{}).?.scheme);
    try std.testing.expectEqualStrings("vscode-terminal", accessor.getCanonicalUri(&untitled, .{}).?.scheme);
    var left = EditorInput.init(allocator, "left");
    defer left.deinit();
    var right = EditorInput.init(allocator, "right");
    defer right.deinit();
    left.resource = if (@import("builtin").os.tag == .windows) "C:\\left" else "/left";
    right.resource = if (@import("builtin").os.tag == .windows) "C:\\right" else "/right";
    const diff = try @import("../../../../common/editor/diffEditorInput.zig").DiffEditorInput.init(allocator, null, null, &left, &right);
    defer diff.destroy();
    const pair = try @import("../../../../common/editor/sideBySideEditorInput.zig").SideBySideEditorInput.init(allocator, null, null, &left, &right);
    defer pair.destroy();
    for ([_]*EditorInput{ &diff.base, &pair.base }) |input| {
        try std.testing.expect(accessor.getOriginalUri(input, .{}) == null);
        try std.testing.expect(accessor.getCanonicalUri(input, .{}) == null);
        const primary = accessor.getOriginalUri(input, .{ .support_side_by_side = .PRIMARY, .filter_by_scheme = &.{"file"} }).?;
        try std.testing.expectEqualStrings(right.resource.?, primary.path.raw);
        const canonical_primary = accessor.getCanonicalUri(input, .{ .support_side_by_side = .PRIMARY, .filter_by_scheme = &.{"file"} }).?;
        try std.testing.expectEqualStrings(right.resource.?, canonical_primary.path.raw);
        const secondary = accessor.getOriginalUri(input, .{ .support_side_by_side = .SECONDARY }).?;
        try std.testing.expectEqualStrings(left.resource.?, secondary.path.raw);
        const canonical_secondary = accessor.getCanonicalUri(input, .{ .support_side_by_side = .SECONDARY }).?;
        try std.testing.expectEqualStrings(left.resource.?, canonical_secondary.path.raw);
        try std.testing.expect(accessor.getOriginalUri(input, .{ .support_side_by_side = .ANY, .filter_by_scheme = &.{"untitled"} }) == null);
        try std.testing.expect(accessor.getCanonicalUri(input, .{ .support_side_by_side = .ANY, .filter_by_scheme = &.{"untitled"} }) == null);
        const sides = accessor.getOriginalUris(input, &.{}).?;
        try std.testing.expectEqualStrings(right.resource.?, sides.primary.?.path.raw);
        try std.testing.expectEqualStrings(left.resource.?, sides.secondary.?.path.raw);
        const canonical_sides = accessor.getCanonicalUris(input, &.{}).?;
        try std.testing.expectEqualStrings(right.resource.?, canonical_sides.primary.?.path.raw);
        try std.testing.expectEqualStrings(left.resource.?, canonical_sides.secondary.?.path.raw);
    }
}

test "EditorFactoryRegistry rejects duplicate serializers" {
    const allocator = std.testing.allocator;
    var registry = EditorFactoryRegistry.init(allocator);
    defer registry.deinit();

    const Serializer = struct {
        fn canSerialize(_: *anyopaque, _: *EditorInput) bool {
            return true;
        }
        fn serialize(_: *anyopaque, _: *EditorInput, _: Allocator) anyerror!?[]const u8 {
            return null;
        }
        fn deserialize(_: *anyopaque, _: []const u8) anyerror!?*EditorInput {
            return null;
        }
    };

    var context: u8 = 0;
    const serializer = IEditorSerializer{
        .context = &context,
        .canSerialize = Serializer.canSerialize,
        .serialize = Serializer.serialize,
        .deserialize = Serializer.deserialize,
    };

    try registry.registerEditorSerializer("test.input", serializer);
    try std.testing.expectError(error.AlreadyRegistered, registry.registerEditorSerializer("test.input", serializer));
    try std.testing.expect(registry.getEditorSerializerByType("test.input") != null);
}

test "EditorFactoryRegistry creates registered factories during start and registrations after start immediately" {
    const allocator = std.testing.allocator;
    var registry = EditorFactoryRegistry.init(allocator);
    defer registry.deinit();
    const Probe = struct {
        calls: usize = 0,
        fn create(context: *anyopaque, accessor: ServicesAccessor) !IEditorSerializer {
            const self: *@This() = @ptrCast(@alignCast(context));
            _ = try accessor.get(instantiation.instantiation_service_id);
            self.calls += 1;
            return .{ .context = self, .canSerialize = canSerialize, .serialize = serialize, .deserialize = deserialize };
        }
        fn canSerialize(_: *anyopaque, _: *EditorInput) bool {
            return true;
        }
        fn serialize(_: *anyopaque, _: *EditorInput, _: Allocator) !?[]const u8 {
            return null;
        }
        fn deserialize(_: *anyopaque, _: []const u8) !?*EditorInput {
            return null;
        }
        fn start(accessor: ServicesAccessor, target: *EditorFactoryRegistry) !void {
            try target.start(accessor);
        }
    };
    var probe = Probe{};
    const constructor = factory.SerializerFactory{ .context = &probe, .create = Probe.create };
    try registry.registerEditorSerializerFactory("before", constructor);
    try std.testing.expectEqual(@as(usize, 0), probe.calls);
    try std.testing.expect(registry.getEditorSerializerByType("before") == null);
    try std.testing.expectError(error.AlreadyRegistered, registry.registerEditorSerializerFactory("before", constructor));
    var services = ServiceCollection.init(allocator);
    defer services.deinit();
    var service: instantiation.InstantiationService = undefined;
    try service.init(allocator, &services);
    defer service.deinit();
    try service.invokeFunction(Probe.start, .{&registry});
    try std.testing.expectEqual(@as(usize, 1), probe.calls);
    try std.testing.expect(registry.getEditorSerializerByType("before") != null);
    try registry.registerEditorSerializerFactory("after", constructor);
    try std.testing.expectEqual(@as(usize, 2), probe.calls);
    try std.testing.expect(registry.getEditorSerializerByType("after") != null);
    registry.stop(&service);
    try registry.registerEditorSerializerFactory("later", constructor);
    try std.testing.expectEqual(@as(usize, 2), probe.calls);
}

// Port of the whenEditorClosed cases in src/vs/workbench/test/browser/parts/editor/editor.test.ts.
// File and custom inputs both expose their resource on the terminal base input.
test "whenEditorClosed waits for single, multiple, custom and side-by-side resources" {
    const wait_mod = @import("../../../../browser/editor.zig");
    const service = @import("../../../../services/editor/common/editorService.zig");
    const copies_mod = @import("../../../../services/workingCopy/common/workingCopyService.zig");
    const Diff = @import("../../../../common/editor/diffEditorInput.zig").DiffEditorInput;
    const Emitter = @import("../../../../../base/common/event.zig").Emitter;
    const a = std.testing.allocator;
    const Fixture = struct {
        remaining: []const service.IEditorIdentifier = &.{},
        calls: usize = 0,
        fn getEditors(ctx: *anyopaque, allocator: Allocator) ![]service.IEditorIdentifier {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return allocator.dupe(service.IEditorIdentifier, self.remaining);
        }
        fn done(ctx: *anyopaque) !void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.calls += 1;
        }
    };
    var fixture = Fixture{};
    var events = Emitter(service.IEditorCloseEvent).init(a);
    defer events.deinit();
    var api: service.IEditorService = undefined;
    api.context = &fixture;
    api.on_did_close_editor = &events;
    api.get_editors = Fixture.getEditors;
    var copies = copies_mod.WorkingCopyService.init(a);
    defer copies.deinit();
    var one = EditorInput.init(a, "file");
    defer one.deinit();
    one.resource = "first.txt";
    var two = EditorInput.init(a, "custom");
    defer two.deinit();
    two.resource = "second.txt";
    const diff = try Diff.init(a, null, null, &one, &two);
    defer diff.destroy();
    for ([_]usize{ 1, 2 }) |count| {
        for ([_]bool{ false, true }) |side_by_side| {
            var resources = [_]wait_mod.WaitResource{ .{ .path = one.resource.? }, .{ .path = two.resource.? } };
            fixture.calls = 0;
            var wait = wait_mod.EditorWait{
                .allocator = a,
                .io = std.testing.io,
                .editors = &api,
                .copies = &copies,
                .resources = resources[0..count],
                .done = .{ .context = &fixture, .run = Fixture.done },
            };
            try wait.whenEditorClosed();
            defer wait.deinit();
            var event = service.IEditorCloseEvent{ .editor = &one, .group_id = 1, .index = 0, .pinned = true, .sticky = false, .context = .MOVE };
            try events.fire(event);
            try std.testing.expect(!resources[0].closed);
            fixture.remaining = &.{.{ .editor = &one, .group_id = 2 }};
            event.context = .REPLACE;
            try events.fire(event);
            try std.testing.expect(!resources[0].closed);
            fixture.remaining = &.{};
            event.context = .UNKNOWN;
            if (side_by_side) event.editor = &diff.base;
            try events.fire(event);
            if (count == 2 and !side_by_side) {
                try std.testing.expectEqual(@as(usize, 0), fixture.calls);
                event.editor = &two;
                try events.fire(event);
            }
            try events.fire(event);
            try std.testing.expectEqual(@as(usize, 1), fixture.calls);
            try std.testing.expect(!events.hasListeners());
        }
    }
}

test "EditorPart: tab mode follows enforced options and disposal order" {
    const allocator = std.testing.allocator;
    const Tab = @import("../../../../browser/parts/editor/editorPane.zig").Tab;
    const Group = @import("../../../../browser/parts/editor/editorGroupView.zig").EditorGroupView(*Tab);
    const Part = @import("../../../../browser/parts/editor/editorPart.zig").EditorPart(Group);
    const service = try @import("../../../../services/editor/common/editorGroupsService.zig").EditorGroupsService.init(allocator, .{});
    defer service.deinit();
    const part = try Part.init(allocator, service);
    defer part.deinit();
    const configured = try part.enforcePartOptions(.single);
    for ([_]@import("../../../../services/layout/browser/layoutService.zig").EditorTabsMode{ .multiple, .none, .single }) |mode| {
        const override = try part.enforcePartOptions(mode);
        try std.testing.expectEqual(mode, part.part_options.show_tabs);
        try std.testing.expectEqual(mode == .multiple, part.activeView().?.tabs_visible);
        override.dispose();
        try std.testing.expect(!part.activeView().?.tabs_visible);
        try std.testing.expectEqual(.single, part.part_options.show_tabs);
    }
    const replacement = try part.enforcePartOptions(.none);
    configured.dispose();
    try std.testing.expectEqual(.none, part.part_options.show_tabs);
    replacement.dispose();
    try std.testing.expect(part.activeView().?.tabs_visible);
    try std.testing.expectEqual(.multiple, part.part_options.show_tabs);
}
