// Focused tests for the baseline `MainThreadLanguageFeatures` actor.
// Upstream covers this through `extHostLanguageFeatures.test.ts`; the Zig
// host side is reused, so these tests use a fake ExtHost proxy.

const std = @import("std");
const rpc = @import("../../../services/extensions/common/rpcProtocol.zig");
const actor_mod = @import("../../browser/mainThreadLanguageFeatures.zig");
const MainThreadLanguageFeatures = actor_mod.MainThreadLanguageFeatures;
const LanguageFeaturesService = @import("../../../../editor/common/services/languageFeaturesService.zig").LanguageFeaturesService;
const TestModel = @import("../../../../editor/test/common/port/testSupport.zig").TestModel;

const Fake = struct {
    request_calls: usize = 0,
    released: ?i64 = null,
    completion_command_id: ?[]const u8 = null,
    completion_command_ident: ?[]const u8 = null,
    completion_command_arguments_json: ?[]const u8 = null,
    completion_commit_characters: ?[]const u8 = null,
    arena: std.heap.ArenaAllocator,

    fn request(context: *anyopaque, allocator: std.mem.Allocator, method: []const u8, args: []const rpc.Arg, token: ?@import("../../../../base/common/cancellation.zig").CancellationToken, timeout_ms: u32) anyerror!std.json.Value {
        _ = allocator;
        _ = token;
        _ = timeout_ms;
        const self: *Fake = @ptrCast(@alignCast(context));
        self.request_calls += 1;
        if (std.mem.eql(u8, method, "$provideHover")) {
            var object: std.json.ObjectMap = .empty;
            try object.put(self.arena.allocator(), "id", .{ .integer = 1 });
            try object.put(self.arena.allocator(), "contents", .{ .string = "fake hover" });
            var range: std.json.ObjectMap = .empty;
            try range.put(self.arena.allocator(), "startLineNumber", .{ .integer = 1 });
            try range.put(self.arena.allocator(), "startColumn", .{ .integer = 1 });
            try range.put(self.arena.allocator(), "endLineNumber", .{ .integer = 1 });
            try range.put(self.arena.allocator(), "endColumn", .{ .integer = 2 });
            try object.put(self.arena.allocator(), "range", .{ .object = range });
            return rpc.cloneJsonValue(self.arena.allocator(), .{ .object = object });
        }
        if (std.mem.eql(u8, method, "$provideDefinition") or
            std.mem.eql(u8, method, "$provideDeclaration") or
            std.mem.eql(u8, method, "$provideImplementation") or
            std.mem.eql(u8, method, "$provideTypeDefinition"))
        {
            return try locationLinksJson(self.arena.allocator(), 1);
        }
        if (std.mem.eql(u8, method, "$provideReferences")) {
            return try locationsJson(self.arena.allocator());
        }
        if (std.mem.eql(u8, method, "$resolveCompletionItem")) {
            try std.testing.expect(self.released == null);
            try std.testing.expectEqual(@as(i64, 2), args[0].json.integer);
            try std.testing.expectEqual(@as(i64, 7), args[1].json.array.items[0].integer);
            try std.testing.expectEqual(@as(i64, 0), args[1].json.array.items[1].integer);
            return try std.json.parseFromSliceLeaky(std.json.Value, self.arena.allocator(),
                \\{"a":"fake","c":"(method) fake(): void","d":{"value":"method docs"},"x":[7,0]}
            , .{});
        }
        if (std.mem.eql(u8, method, "$provideCompletionItems")) {
            var item: std.json.ObjectMap = .empty;
            try item.put(self.arena.allocator(), "x", try std.json.parseFromSliceLeaky(std.json.Value, self.arena.allocator(), "[7,0]", .{}));
            try item.put(self.arena.allocator(), "a", .{ .string = "fake" });
            try item.put(self.arena.allocator(), "h", .{ .string = "fake" });
            if (self.completion_command_id) |id| try item.put(self.arena.allocator(), "o", .{ .string = id });
            if (self.completion_command_ident) |ident| try item.put(self.arena.allocator(), "n", .{ .string = ident });
            if (self.completion_command_arguments_json) |arguments| {
                try item.put(self.arena.allocator(), "p", try std.json.parseFromSliceLeaky(std.json.Value, self.arena.allocator(), arguments, .{}));
            }
            if (self.completion_commit_characters) |characters| try item.put(self.arena.allocator(), "k", .{ .string = characters });
            var items = std.json.Array.init(self.arena.allocator());
            try items.append(.{ .object = item });
            var object: std.json.ObjectMap = .empty;
            try object.put(self.arena.allocator(), "x", .{ .integer = 7 });
            try object.put(self.arena.allocator(), "b", .{ .array = items });
            try object.put(self.arena.allocator(), "c", .{ .bool = false });
            return rpc.cloneJsonValue(self.arena.allocator(), .{ .object = object });
        }
        return .null;
    }

    fn notify(context: *anyopaque, method: []const u8, args: []const rpc.Arg) anyerror!void {
        const self: *Fake = @ptrCast(@alignCast(context));
        if (std.mem.eql(u8, method, "$releaseCompletionItems")) {
            try std.testing.expect(self.released == null);
            self.released = args[1].json.integer;
        }
    }

    fn uriJson(arena: std.mem.Allocator, path: []const u8) !std.json.Value {
        var uri: std.json.ObjectMap = .empty;
        try uri.put(arena, "$mid", .{ .integer = 1 });
        try uri.put(arena, "scheme", .{ .string = "file" });
        try uri.put(arena, "authority", .{ .string = "" });
        try uri.put(arena, "path", .{ .string = path });
        try uri.put(arena, "query", .{ .string = "" });
        try uri.put(arena, "fragment", .{ .string = "" });
        return .{ .object = uri };
    }

    fn rangeJson(arena: std.mem.Allocator, line: usize) !std.json.Value {
        var range: std.json.ObjectMap = .empty;
        try range.put(arena, "startLineNumber", .{ .integer = @intCast(line) });
        try range.put(arena, "startColumn", .{ .integer = 1 });
        try range.put(arena, "endLineNumber", .{ .integer = @intCast(line) });
        try range.put(arena, "endColumn", .{ .integer = 2 });
        return .{ .object = range };
    }

    fn locationLinksJson(arena: std.mem.Allocator, line: usize) !std.json.Value {
        var item: std.json.ObjectMap = .empty;
        try item.put(arena, "uri", try uriJson(arena, "/tmp/fake.ts"));
        try item.put(arena, "range", try rangeJson(arena, line));
        try item.put(arena, "targetSelectionRange", try rangeJson(arena, line));
        var items = std.json.Array.init(arena);
        try items.append(.{ .object = item });
        return rpc.cloneJsonValue(arena, .{ .array = items });
    }

    fn locationsJson(arena: std.mem.Allocator) !std.json.Value {
        var items = std.json.Array.init(arena);
        for ([_]usize{ 1, 2 }) |line| {
            var item: std.json.ObjectMap = .empty;
            try item.put(arena, "uri", try uriJson(arena, "/tmp/fake.ts"));
            try item.put(arena, "range", try rangeJson(arena, line));
            try items.append(.{ .object = item });
        }
        return rpc.cloneJsonValue(arena, .{ .array = items });
    }
};

test "mainThreadLanguageFeatures: hover registration and provider call" {
    const allocator = std.testing.allocator;
    var model = try TestModel.init(allocator, "hello", "typescript");
    defer model.deinit();
    var features = LanguageFeaturesService.init(allocator);
    defer features.deinit();
    var fake = Fake{ .arena = std.heap.ArenaAllocator.init(allocator) };
    defer fake.arena.deinit();
    var actor = try MainThreadLanguageFeatures.init(allocator, &features, .{
        .context = &fake,
        .request = Fake.request,
        .notify = Fake.notify,
    });
    defer actor.deinit();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const selectors = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), "[{\"language\":\"typescript\"}]", .{});
    const register_args = [_]rpc.Arg{
        .{ .json = .{ .integer = 1 } },
        .{ .json = selectors },
    };
    _ = try actor.invoke("$registerHoverProvider", &register_args, null, arena.allocator());

    const providers = try features.hover_provider.ordered(arena.allocator(), model.model, false);
    try std.testing.expectEqual(@as(usize, 1), providers.len);
    const hover = try providers[0].provide_hover(providers[0].context, model.model.interface(), @import("../../../../editor/common/core/position.zig").Position.init(1, 1), @import("../../../../base/common/cancellation.zig").CancellationToken.None, null);
    try std.testing.expect(hover != null);
    try std.testing.expectEqualStrings("fake hover", hover.?.contents[0].value);

    _ = try actor.invoke("$unregister", &.{.{ .json = .{ .integer = 1 } }}, null, arena.allocator());
    try std.testing.expect(!features.hover_provider.has(model.model));
}

test "mainThreadLanguageFeatures: completion registration and result conversion" {
    const allocator = std.testing.allocator;
    var model = try TestModel.init(allocator, "hello", "typescript");
    defer model.deinit();
    var features = LanguageFeaturesService.init(allocator);
    defer features.deinit();
    var fake = Fake{ .arena = std.heap.ArenaAllocator.init(allocator) };
    defer fake.arena.deinit();
    var actor = try MainThreadLanguageFeatures.init(allocator, &features, .{
        .context = &fake,
        .request = Fake.request,
        .notify = Fake.notify,
    });
    defer actor.deinit();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const selectors = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), "[{\"language\":\"*\"}]", .{});
    const register_args = [_]rpc.Arg{
        .{ .json = .{ .integer = 2 } },
        .{ .json = selectors },
        .{ .json = .{ .array = std.json.Array.init(arena.allocator()) } },
        .{ .json = .{ .bool = true } },
        .{ .json = .{ .object = .empty } },
    };
    _ = try actor.invoke("$registerCompletionsProvider", &register_args, null, arena.allocator());
    const providers = try features.completion_provider.ordered(arena.allocator(), model.model, false);
    try std.testing.expectEqual(@as(usize, 1), providers.len);
    const list = try providers[0].provide_completion_items(
        providers[0].context,
        arena.allocator(),
        model.model.interface(),
        @import("../../../../editor/common/core/position.zig").Position.init(1, 1),
        .{},
        @import("../../../../base/common/cancellation.zig").CancellationToken.None,
    );
    try std.testing.expectEqual(@as(usize, 1), list.items.len);
    try std.testing.expectEqualStrings("fake", list.items[0].label);
    try std.testing.expect(fake.released == null);
    const item = try providers[0].resolve_completion_item.?(providers[0].context, arena.allocator(), model.model.interface(), list.items[0]);
    try std.testing.expectEqualStrings("(method) fake(): void", item.detail.?);
    try std.testing.expectEqualStrings("method docs", item.documentation.?);
    try std.testing.expect(item.documentation_is_markdown);
    list.dispose();
    try std.testing.expectEqual(@as(?i64, 7), fake.released);

    fake.completion_commit_characters = "。😀";
    fake.released = null;
    const unicode = try providers[0].provide_completion_items(
        providers[0].context,
        arena.allocator(),
        model.model.interface(),
        @import("../../../../editor/common/core/position.zig").Position.init(1, 1),
        .{},
        @import("../../../../base/common/cancellation.zig").CancellationToken.None,
    );
    defer unicode.dispose();
    try std.testing.expectEqual(@as(usize, 2), unicode.items[0].commit_characters.len);
    try std.testing.expectEqualStrings("。", unicode.items[0].commit_characters[0]);
    try std.testing.expectEqualStrings("😀", unicode.items[0].commit_characters[1]);
}

test "mainThreadLanguageFeatures: completion items decode suggestion commands" {
    const allocator = std.testing.allocator;
    var model = try TestModel.init(allocator, "hello", "typescript");
    defer model.deinit();
    var features = LanguageFeaturesService.init(allocator);
    defer features.deinit();
    var fake = Fake{ .arena = std.heap.ArenaAllocator.init(allocator) };
    defer fake.arena.deinit();
    var actor = try MainThreadLanguageFeatures.init(allocator, &features, .{
        .context = &fake,
        .request = Fake.request,
        .notify = Fake.notify,
    });
    defer actor.deinit();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const selectors = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), "[{\"language\":\"*\"}]", .{});
    const register_args = [_]rpc.Arg{
        .{ .json = .{ .integer = 2 } },
        .{ .json = selectors },
        .{ .json = .{ .array = std.json.Array.init(arena.allocator()) } },
        .{ .json = .{ .bool = false } },
        .{ .json = .{ .string = "fixture.ext" } },
    };
    _ = try actor.invoke("$registerCompletionsProvider", &register_args, null, arena.allocator());
    const providers = try features.completion_provider.ordered(arena.allocator(), model.model, false);
    try std.testing.expectEqual(@as(usize, 1), providers.len);
    const Position = @import("../../../../editor/common/core/position.zig").Position;
    const CancellationToken = @import("../../../../base/common/cancellation.zig").CancellationToken;

    fake.completion_command_id = "test.afterAccept";
    fake.completion_command_arguments_json = "[3,\"x\"]";
    const direct = try providers[0].provide_completion_items(
        providers[0].context,
        arena.allocator(),
        model.model.interface(),
        Position.init(1, 1),
        .{},
        CancellationToken.None,
    );
    defer direct.dispose();
    const direct_command = direct.items[0].command.?;
    try std.testing.expectEqualStrings("fixture.ext", direct.items[0].extension_id.?);
    try std.testing.expectEqualStrings("test.afterAccept", direct_command.id);
    try std.testing.expectEqualStrings("", direct_command.title);
    try std.testing.expectEqual(@as(i64, 3), direct_command.arguments.?.array.items[0].integer);
    try std.testing.expectEqualStrings("x", direct_command.arguments.?.array.items[1].string);

    // A delegated command sends the command ident as its sole argument,
    // ignoring commandArguments just like upstream _inflateSuggestDto.
    fake.completion_command_id = "__vscDelegatingCommand";
    fake.completion_command_ident = "__vscCachedCommand";
    const delegated = try providers[0].provide_completion_items(
        providers[0].context,
        arena.allocator(),
        model.model.interface(),
        Position.init(1, 1),
        .{},
        CancellationToken.None,
    );
    defer delegated.dispose();
    const delegated_command = delegated.items[0].command.?;
    try std.testing.expectEqualStrings("fixture.ext", delegated.items[0].extension_id.?);
    try std.testing.expectEqualStrings("__vscDelegatingCommand", delegated_command.id);
    try std.testing.expectEqual(@as(usize, 1), delegated_command.arguments.?.array.items.len);
    try std.testing.expectEqualStrings("__vscCachedCommand", delegated_command.arguments.?.array.items[0].string);

    fake.completion_command_id = null;
    fake.completion_command_ident = "__vscWithoutCommand";
    const plain = try providers[0].provide_completion_items(
        providers[0].context,
        arena.allocator(),
        model.model.interface(),
        Position.init(1, 1),
        .{},
        CancellationToken.None,
    );
    defer plain.dispose();
    try std.testing.expectEqualStrings("fixture.ext", plain.items[0].extension_id.?);
    try std.testing.expect(plain.items[0].command == null);
}

test "mainThreadLanguageFeatures: declaration, implementation and type definition conversion" {
    const allocator = std.testing.allocator;
    var model = try TestModel.init(allocator, "hello", "typescript");
    defer model.deinit();
    var features = LanguageFeaturesService.init(allocator);
    defer features.deinit();
    var fake = Fake{ .arena = std.heap.ArenaAllocator.init(allocator) };
    defer fake.arena.deinit();
    var actor = try MainThreadLanguageFeatures.init(allocator, &features, .{
        .context = &fake,
        .request = Fake.request,
        .notify = Fake.notify,
    });
    defer actor.deinit();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const selectors = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), "[{\"language\":\"typescript\"}]", .{});
    const CancellationToken = @import("../../../../base/common/cancellation.zig").CancellationToken;
    const Position = @import("../../../../editor/common/core/position.zig").Position;

    const declarations = [_]rpc.Arg{
        .{ .json = .{ .integer = 3 } },
        .{ .json = selectors },
    };
    _ = try actor.invoke("$registerDeclarationSupport", &declarations, null, arena.allocator());
    const declaration_providers = try features.declaration_provider.ordered(arena.allocator(), model.model, false);
    try std.testing.expectEqual(@as(usize, 1), declaration_providers.len);
    const declaration_links = try declaration_providers[0].provide_declaration(
        declaration_providers[0].context,
        arena.allocator(),
        model.model.interface(),
        Position.init(1, 1),
        CancellationToken.None,
    );
    try std.testing.expectEqual(@as(usize, 1), declaration_links.len);
    try std.testing.expectEqualStrings("file:///tmp/fake.ts", declaration_links[0].uri);
    try std.testing.expectEqual(@as(usize, 1), declaration_links[0].target_selection_range.startLineNumber);

    const implementations = [_]rpc.Arg{
        .{ .json = .{ .integer = 4 } },
        .{ .json = selectors },
    };
    _ = try actor.invoke("$registerImplementationSupport", &implementations, null, arena.allocator());
    const implementation_providers = try features.implementation_provider.ordered(arena.allocator(), model.model, false);
    try std.testing.expectEqual(@as(usize, 1), implementation_providers.len);

    const type_definitions = [_]rpc.Arg{
        .{ .json = .{ .integer = 5 } },
        .{ .json = selectors },
    };
    _ = try actor.invoke("$registerTypeDefinitionSupport", &type_definitions, null, arena.allocator());
    const type_providers = try features.type_definition_provider.ordered(arena.allocator(), model.model, false);
    try std.testing.expectEqual(@as(usize, 1), type_providers.len);
}

test "mainThreadLanguageFeatures: reference registration and result conversion" {
    const allocator = std.testing.allocator;
    var model = try TestModel.init(allocator, "hello", "typescript");
    defer model.deinit();
    var features = LanguageFeaturesService.init(allocator);
    defer features.deinit();
    var fake = Fake{ .arena = std.heap.ArenaAllocator.init(allocator) };
    defer fake.arena.deinit();
    var actor = try MainThreadLanguageFeatures.init(allocator, &features, .{
        .context = &fake,
        .request = Fake.request,
        .notify = Fake.notify,
    });
    defer actor.deinit();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const selectors = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), "[{\"language\":\"*\"}]", .{});
    const register_args = [_]rpc.Arg{
        .{ .json = .{ .integer = 6 } },
        .{ .json = selectors },
    };
    _ = try actor.invoke("$registerReferenceSupport", &register_args, null, arena.allocator());
    const providers = try features.reference_provider.ordered(arena.allocator(), model.model, false);
    try std.testing.expectEqual(@as(usize, 1), providers.len);
    const locations = try providers[0].provide_references(
        providers[0].context,
        arena.allocator(),
        model.model.interface(),
        @import("../../../../editor/common/core/position.zig").Position.init(1, 1),
        .{ .include_declaration = true },
        @import("../../../../base/common/cancellation.zig").CancellationToken.None,
    );
    try std.testing.expectEqual(@as(usize, 2), locations.len);
    try std.testing.expectEqualStrings("file:///tmp/fake.ts", locations[0].uri);
    try std.testing.expectEqual(@as(usize, 2), locations[1].range.startLineNumber);
}

test "mainThreadLanguageFeatures: CodeLens async provide resolve change and release" {
    const a = std.testing.allocator;
    const languages = @import("../../../../editor/common/languages.zig");
    const Disposable = @import("../../../../base/common/lifecycle.zig").IDisposable;
    const CancellationToken = @import("../../../../base/common/cancellation.zig").CancellationToken;
    const Proxy = struct {
        pending: ?rpc.ReplyCallback = null,
        last_method: []const u8 = "",
        releases: usize = 0,
        cancels: usize = 0,
        resolved_cache: i64 = -1,
        fn request(_: *anyopaque, _: std.mem.Allocator, _: []const u8, _: []const rpc.Arg, _: ?CancellationToken, _: u32) !std.json.Value {
            return error.MustUseAsyncRequest;
        }
        fn asyncRequest(context: *anyopaque, method: []const u8, args: []const rpc.Arg, callback: rpc.ReplyCallback) !Disposable {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.last_method = method;
            self.pending = callback;
            if (std.mem.eql(u8, method, "$resolveCodeLens")) self.resolved_cache = args[1].json.object.get("cacheId").?.array.items[0].integer;
            return .{ .context = self, .disposeFn = cancel };
        }
        fn cancel(context: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.pending = null;
            self.cancels += 1;
        }
        fn notify(context: *anyopaque, method: []const u8, args: []const rpc.Arg) !void {
            const self: *@This() = @ptrCast(@alignCast(context));
            try std.testing.expectEqualStrings("$releaseCodeLenses", method);
            try std.testing.expectEqual(31, args[0].json.integer);
            try std.testing.expectEqual(42, args[1].json.integer);
            self.releases += 1;
        }
        fn complete(self: *@This(), value: std.json.Value) void {
            const callback = self.pending.?;
            self.pending = null;
            callback.call(.{ .json = value });
        }
    };
    const Receiver = struct {
        list: ?languages.CodeLensList = null,
        resolved: ?languages.CodeLens = null,
        changes: usize = 0,
        fn provide(context: *anyopaque, list: ?languages.CodeLensList) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.list = list;
        }
        fn resolve(context: *anyopaque, lens: ?languages.CodeLens) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.resolved = lens;
        }
        fn changed(_: void, self: *@This()) !void {
            self.changes += 1;
        }
    };
    var model = try TestModel.init(a, "😀hello", "typescript");
    defer model.deinit();
    var features = LanguageFeaturesService.init(a);
    defer features.deinit();
    var proxy: Proxy = .{};
    var actor = try MainThreadLanguageFeatures.init(a, &features, .{ .context = &proxy, .request = Proxy.request, .notify = Proxy.notify, .request_async = Proxy.asyncRequest });
    defer actor.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const scratch = arena.allocator();
    const selector = try std.json.parseFromSliceLeaky(std.json.Value, scratch, "[{\"language\":\"typescript\"}]", .{});
    _ = try actor.invoke("$registerCodeLensSupport", &.{ .{ .json = .{ .integer = 31 } }, .{ .json = selector }, .{ .json = .{ .integer = 32 } } }, null, scratch);
    const providers = try features.code_lens_provider.ordered(scratch, model.model, false);
    try std.testing.expectEqual(1, providers.len);
    const provider = providers[0];
    var receiver: Receiver = .{};
    const change_listener = try provider.on_did_change.?.listen(&receiver, Receiver.changed);
    _ = try actor.invoke("$emitCodeLensEvent", &.{.{ .json = .{ .integer = 32 } }}, null, scratch);
    try std.testing.expectEqual(1, receiver.changes);
    provider.on_did_change.?.unlisten(change_listener);
    _ = try provider.request_code_lenses.?(provider.context, scratch, model.model.interface(), .{ .context = &receiver, .complete = Receiver.provide });
    try std.testing.expectEqualStrings("$provideCodeLenses", proxy.last_method);
    try std.testing.expect(receiver.list == null);
    proxy.complete(try std.json.parseFromSliceLeaky(std.json.Value, scratch, "{\"cacheId\":42,\"lenses\":[{\"cacheId\":[42,0],\"range\":{\"startLineNumber\":1,\"startColumn\":3,\"endLineNumber\":1,\"endColumn\":4}}]}", .{}));
    const list = receiver.list.?;
    try std.testing.expectEqual(1, list.lenses.len);
    try std.testing.expectEqual(5, list.lenses[0].range.startColumn);
    _ = try provider.request_resolve_code_lens.?(provider.context, scratch, model.model.interface(), list.lenses[0], .{ .context = &receiver, .complete = Receiver.resolve });
    try std.testing.expectEqualStrings("$resolveCodeLens", proxy.last_method);
    try std.testing.expectEqual(42, proxy.resolved_cache);
    proxy.complete(try std.json.parseFromSliceLeaky(std.json.Value, scratch, "{\"cacheId\":[42,0],\"range\":{\"startLineNumber\":1,\"startColumn\":3,\"endLineNumber\":1,\"endColumn\":4},\"command\":{\"id\":\"internal.run\",\"title\":\"Run\",\"arguments\":[7]}}", .{}));
    try std.testing.expectEqualStrings("internal.run", receiver.resolved.?.command.?.id);
    try std.testing.expectEqual(7, receiver.resolved.?.command.?.arguments.?.array.items[0].integer);
    list.disposable.?.dispose();
    try std.testing.expectEqual(1, proxy.releases);
    const pending = (try provider.request_code_lenses.?(provider.context, scratch, model.model.interface(), .{ .context = &receiver, .complete = Receiver.provide })).?;
    pending.dispose();
    try std.testing.expectEqual(1, proxy.cancels);
    _ = try actor.invoke("$unregister", &.{.{ .json = .{ .integer = 31 } }}, null, scratch);
    try std.testing.expect(!features.code_lens_provider.has(model.model));
}

test "mainThreadLanguageFeatures: document highlight actors preserve UTF-16 ranges, multi-resource merging and cancellation" {
    const a = std.testing.allocator;
    const languages = @import("../../../../editor/common/languages.zig");
    const Position = @import("../../../../editor/common/core/position.zig").Position;
    const Range = @import("../../../../editor/common/core/range.zig").Range;
    const CancellationToken = @import("../../../../base/common/cancellation.zig").CancellationToken;
    const Disposable = @import("../../../../base/common/lifecycle.zig").IDisposable;
    const uri = @import("../../../../base/common/stdUri.zig");
    const Proxy = struct {
        callback: ?rpc.ReplyCallback = null,
        method: []const u8 = "",
        position_column: i64 = 0,
        other_count: usize = 0,
        canceled: bool = false,

        fn request(_: *anyopaque, _: std.mem.Allocator, _: []const u8, _: []const rpc.Arg, _: ?CancellationToken, _: u32) !std.json.Value {
            return error.MustUseAsyncRequest;
        }
        fn asyncRequest(context: *anyopaque, method: []const u8, args: []const rpc.Arg, callback: rpc.ReplyCallback) !Disposable {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.callback = callback;
            self.method = method;
            self.position_column = args[2].json.object.get("column").?.integer;
            self.other_count = if (args.len == 4) args[3].json.array.items.len else 0;
            return .{ .context = self, .disposeFn = cancel };
        }
        fn cancel(context: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.callback = null;
            self.canceled = true;
        }
        fn complete(self: *@This(), value: std.json.Value) void {
            const cb = self.callback.?;
            self.callback = null;
            cb.call(.{ .json = value });
        }
    };
    const Receiver = struct {
        document: ?[]const languages.DocumentHighlight = null,
        multi: ?[]const languages.MultiDocumentHighlight = null,
        fn documentReady(context: *anyopaque, result: anyerror!?[]const languages.DocumentHighlight) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.document = result catch unreachable;
        }
        fn multiReady(context: *anyopaque, result: anyerror!?[]const languages.MultiDocumentHighlight) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.multi = result catch unreachable;
        }
    };
    var primary = try TestModel.init(a, "😀hello", "typescript");
    defer primary.deinit();
    var other = try TestModel.init(a, "éother", "typescript");
    defer other.deinit();
    var features = LanguageFeaturesService.init(a);
    defer features.deinit();
    var proxy: Proxy = .{};
    var actor = try MainThreadLanguageFeatures.init(a, &features, .{ .context = &proxy, .request = Proxy.request, .notify = Fake.notify, .request_async = Proxy.asyncRequest });
    defer actor.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const scratch = arena.allocator();
    const selectors = try std.json.parseFromSliceLeaky(std.json.Value, scratch, "[{\"language\":\"typescript\"}]", .{});
    _ = try actor.invoke("$registerDocumentHighlightProvider", &.{ .{ .json = .{ .integer = 70 } }, .{ .json = selectors } }, null, scratch);
    _ = try actor.invoke("$registerMultiDocumentHighlightProvider", &.{ .{ .json = .{ .integer = 71 } }, .{ .json = selectors } }, null, scratch);
    const single = (try features.document_highlight_provider.ordered(scratch, primary.model, false))[0];
    const multi = (try features.multi_document_highlight_provider.ordered(scratch, primary.model, false))[0];
    var receiver: Receiver = .{};
    const position = Position.init(1, 5);
    _ = try single.request_document_highlights.?(single.context, scratch, primary.model.interface(), position, .None, .{ .context = &receiver, .complete = Receiver.documentReady });
    try std.testing.expectEqualStrings("$provideDocumentHighlights", proxy.method);
    try std.testing.expectEqual(3, proxy.position_column);
    const primary_highlights = try std.json.parseFromSliceLeaky(std.json.Value, scratch, "[{\"range\":{\"startLineNumber\":1,\"startColumn\":3,\"endLineNumber\":1,\"endColumn\":8},\"kind\":1}]", .{});
    proxy.complete(primary_highlights);
    try std.testing.expectEqual(Range.init(1, 5, 1, 10), receiver.document.?[0].range);
    try std.testing.expectEqual(languages.DocumentHighlightKind.Read, receiver.document.?[0].kind.?);
    _ = try multi.request_multi_document_highlights.?(multi.context, scratch, primary.model.interface(), position, &.{other.model.interface()}, .None, .{ .context = &receiver, .complete = Receiver.multiReady });
    try std.testing.expectEqualStrings("$provideMultiDocumentHighlights", proxy.method);
    try std.testing.expectEqual(1, proxy.other_count);
    const other_highlights = try std.json.parseFromSliceLeaky(std.json.Value, scratch, "[{\"range\":{\"startLineNumber\":1,\"startColumn\":2,\"endLineNumber\":1,\"endColumn\":7},\"kind\":2}]", .{});
    var results = std.json.Array.init(scratch);
    for ([_]*@import("../../../../editor/common/model/textModel.zig").TextModel{ primary.model, other.model, other.model }, 0..) |model, index| {
        var entry: std.json.ObjectMap = .empty;
        try entry.put(scratch, "uri", try uri.jsonComponents(scratch, model.uri()));
        try entry.put(scratch, "highlights", if (index == 0) primary_highlights else other_highlights);
        try results.append(.{ .object = entry });
    }
    proxy.complete(.{ .array = results });
    try std.testing.expectEqual(2, receiver.multi.?.len);
    try std.testing.expectEqual(2, receiver.multi.?[1].highlights.len);
    try std.testing.expectEqual(Range.init(1, 3, 1, 8), receiver.multi.?[1].highlights[0].range);
    try std.testing.expectEqual(languages.DocumentHighlightKind.Write, receiver.multi.?[1].highlights[0].kind.?);
    const pending = (try single.request_document_highlights.?(single.context, scratch, primary.model.interface(), position, .None, .{ .context = &receiver, .complete = Receiver.documentReady })).?;
    pending.dispose();
    try std.testing.expect(proxy.canceled and proxy.callback == null);
    _ = try actor.invoke("$unregister", &.{.{ .json = .{ .integer = 70 } }}, null, scratch);
    _ = try actor.invoke("$unregister", &.{.{ .json = .{ .integer = 71 } }}, null, scratch);
    try std.testing.expect(!features.document_highlight_provider.has(primary.model));
    try std.testing.expect(!features.multi_document_highlight_provider.has(primary.model));
}

test "mainThreadLanguageFeatures: document links provide, async request, resolve and release" {
    const a = std.testing.allocator;
    const languages = @import("../../../../editor/common/languages.zig");
    const Disposable = @import("../../../../base/common/lifecycle.zig").IDisposable;
    const CancellationToken = @import("../../../../base/common/cancellation.zig").CancellationToken;
    const Range = @import("../../../../editor/common/core/range.zig").Range;
    const Proxy = struct {
        arena: std.heap.ArenaAllocator,
        pending: ?rpc.ReplyCallback = null,
        method: []const u8 = "",
        provide_handle: i64 = -1,
        resolve_handle: i64 = -1,
        resolve_cache: [2]i64 = .{ -1, -1 },
        release_handle: i64 = -1,
        release_cache: i64 = -1,
        releases: usize = 0,
        cancels: usize = 0,

        fn request(context: *anyopaque, allocator: std.mem.Allocator, method: []const u8, args: []const rpc.Arg, token: ?CancellationToken, timeout_ms: u32) anyerror!std.json.Value {
            _ = allocator;
            _ = token;
            _ = timeout_ms;
            const self: *@This() = @ptrCast(@alignCast(context));
            self.method = method;
            if (std.mem.eql(u8, method, "$provideDocumentLinks")) {
                try std.testing.expectEqual(@as(usize, 2), args.len);
                self.provide_handle = args[0].json.integer;
                try std.testing.expectEqualStrings("inmemory", args[1].json.object.get("scheme").?.string);
                return self.linksJson();
            }
            if (std.mem.eql(u8, method, "$resolveDocumentLink")) {
                try std.testing.expectEqual(@as(usize, 2), args.len);
                self.resolve_handle = args[0].json.integer;
                self.resolve_cache = .{ args[1].json.array.items[0].integer, args[1].json.array.items[1].integer };
                return self.resolveJson();
            }
            return error.UnexpectedMethod;
        }

        fn asyncRequest(context: *anyopaque, method: []const u8, args: []const rpc.Arg, callback: rpc.ReplyCallback) !Disposable {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.method = method;
            try std.testing.expectEqualStrings("$provideDocumentLinks", method);
            try std.testing.expectEqual(@as(usize, 2), args.len);
            self.provide_handle = args[0].json.integer;
            self.pending = callback;
            return .{ .context = self, .disposeFn = cancel };
        }

        fn cancel(context: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.pending = null;
            self.cancels += 1;
        }

        fn notify(context: *anyopaque, method: []const u8, args: []const rpc.Arg) !void {
            const self: *@This() = @ptrCast(@alignCast(context));
            try std.testing.expectEqualStrings("$releaseDocumentLinks", method);
            try std.testing.expectEqual(@as(usize, 2), args.len);
            self.release_handle = args[0].json.integer;
            self.release_cache = args[1].json.integer;
            self.releases += 1;
        }

        fn rangeJson(self: *@This()) !std.json.Value {
            const writer = self.arena.allocator();
            var range: std.json.ObjectMap = .empty;
            try range.put(writer, "startLineNumber", .{ .integer = 1 });
            try range.put(writer, "startColumn", .{ .integer = 3 });
            try range.put(writer, "endLineNumber", .{ .integer = 1 });
            try range.put(writer, "endColumn", .{ .integer = 4 });
            return .{ .object = range };
        }

        fn linksJson(self: *@This()) !std.json.Value {
            const writer = self.arena.allocator();
            var link: std.json.ObjectMap = .empty;
            try link.put(writer, "range", try self.rangeJson());
            try link.put(writer, "url", .{ .string = "file:///tmp/fake.md" });
            try link.put(writer, "tooltip", .{ .string = "fake link" });
            var chained = std.json.Array.init(writer);
            try chained.append(.{ .integer = 50 });
            try chained.append(.{ .integer = 0 });
            try link.put(writer, "cacheId", .{ .array = chained });
            var items = std.json.Array.init(writer);
            try items.append(.{ .object = link });
            var object: std.json.ObjectMap = .empty;
            try object.put(writer, "links", .{ .array = items });
            try object.put(writer, "cacheId", .{ .integer = 50 });
            return .{ .object = object };
        }

        fn resolveJson(self: *@This()) !std.json.Value {
            const writer = self.arena.allocator();
            var object: std.json.ObjectMap = .empty;
            try object.put(writer, "range", try self.rangeJson());
            try object.put(writer, "url", try Fake.uriJson(writer, "/tmp/resolved.md"));
            try object.put(writer, "tooltip", .{ .string = "resolved link" });
            var chained = std.json.Array.init(writer);
            try chained.append(.{ .integer = 50 });
            try chained.append(.{ .integer = 0 });
            try object.put(writer, "cacheId", .{ .array = chained });
            return .{ .object = object };
        }

        fn complete(self: *@This(), value: std.json.Value) void {
            const callback = self.pending.?;
            self.pending = null;
            callback.call(.{ .json = value });
        }
    };
    const Receiver = struct {
        calls: usize = 0,
        list: anyerror!?languages.LinksList = null,
        fn ready(context: *anyopaque, result: anyerror!?languages.LinksList) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.calls += 1;
            self.list = result;
        }
    };
    var model = try TestModel.init(a, "😀hello", "typescript");
    defer model.deinit();
    var features = LanguageFeaturesService.init(a);
    defer features.deinit();
    var proxy = Proxy{ .arena = std.heap.ArenaAllocator.init(a) };
    defer proxy.arena.deinit();
    var actor = try MainThreadLanguageFeatures.init(a, &features, .{ .context = &proxy, .request = Proxy.request, .notify = Proxy.notify, .request_async = Proxy.asyncRequest });
    defer actor.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const scratch = arena.allocator();
    const selector = try std.json.parseFromSliceLeaky(std.json.Value, scratch, "[{\"language\":\"typescript\"}]", .{});

    _ = try actor.invoke("$registerDocumentLinkProvider", &.{ .{ .json = .{ .integer = 80 } }, .{ .json = selector }, .{ .json = .{ .bool = true } } }, null, scratch);
    const providers = try features.link_provider.ordered(scratch, model.model, false);
    try std.testing.expectEqual(@as(usize, 1), providers.len);
    const provider = providers[0];
    try std.testing.expect(provider.resolve_link != null);

    // Synchronous provider path: DTO ranges are UTF-16 columns, so the
    // surrogate pair shifts the editor range by two byte columns.
    const sync_list = (try provider.provide_links(provider.context, scratch, model.model.interface(), CancellationToken.None)).?;
    try std.testing.expectEqualStrings("$provideDocumentLinks", proxy.method);
    try std.testing.expectEqual(@as(i64, 80), proxy.provide_handle);
    try std.testing.expectEqual(@as(usize, 1), sync_list.links.len);
    try std.testing.expectEqual(Range.init(1, 5, 1, 6), sync_list.links[0].range);
    try std.testing.expectEqualStrings("file:///tmp/fake.md", sync_list.links[0].url.?);
    try std.testing.expectEqualStrings("fake link", sync_list.links[0].tooltip.?);
    try std.testing.expectEqual([2]u32{ 50, 0 }, sync_list.links[0].cache_id.?);
    sync_list.disposable.?.dispose();
    try std.testing.expectEqual(@as(usize, 1), proxy.releases);
    try std.testing.expectEqual(@as(i64, 80), proxy.release_handle);
    try std.testing.expectEqual(@as(i64, 50), proxy.release_cache);

    // Asynchronous request path mirrors hover's cancellable continuation.
    var receiver = Receiver{};
    const request_disposable = try provider.request_links.?(provider.context, scratch, model.model.interface(), .{ .context = &receiver, .complete = Receiver.ready });
    try std.testing.expect(request_disposable != null);
    try std.testing.expectEqualStrings("$provideDocumentLinks", proxy.method);
    try std.testing.expect(proxy.pending != null);
    proxy.complete(try proxy.linksJson());
    try std.testing.expectEqual(@as(usize, 1), receiver.calls);
    const async_list = (try receiver.list).?;
    try std.testing.expectEqual(@as(usize, 1), async_list.links.len);
    try std.testing.expectEqual(Range.init(1, 5, 1, 6), async_list.links[0].range);
    try std.testing.expectEqual([2]u32{ 50, 0 }, async_list.links[0].cache_id.?);

    // Resolve sends the chained cache id and revives a UriComponents URL.
    const resolved = (try provider.resolve_link.?(provider.context, scratch, async_list.links[0], CancellationToken.None)).?;
    try std.testing.expectEqualStrings("$resolveDocumentLink", proxy.method);
    try std.testing.expectEqual(@as(i64, 80), proxy.resolve_handle);
    try std.testing.expectEqual([2]i64{ 50, 0 }, proxy.resolve_cache);
    try std.testing.expectEqualStrings("file:///tmp/resolved.md", resolved.url.?);
    try std.testing.expectEqualStrings("resolved link", resolved.tooltip.?);
    try std.testing.expectEqual(Range.init(1, 5, 1, 6), resolved.range);

    // A link without a chained cache id is already complete, as upstream.
    var plain_link = sync_list.links[0];
    plain_link.cache_id = null;
    const plain = (try provider.resolve_link.?(provider.context, scratch, plain_link, CancellationToken.None));
    try std.testing.expect(plain != null);
    try std.testing.expectEqualStrings("file:///tmp/fake.md", plain.?.url.?);

    async_list.disposable.?.dispose();
    try std.testing.expectEqual(@as(usize, 2), proxy.releases);

    // Disposing the pending request cancels it; a later reply is never
    // delivered.
    const canceled = (try provider.request_links.?(provider.context, scratch, model.model.interface(), .{ .context = &receiver, .complete = Receiver.ready })).?;
    canceled.dispose();
    try std.testing.expectEqual(@as(usize, 1), proxy.cancels);
    try std.testing.expect(proxy.pending == null);
    try std.testing.expectEqual(@as(usize, 1), receiver.calls);

    _ = try actor.invoke("$unregister", &.{.{ .json = .{ .integer = 80 } }}, null, scratch);
    try std.testing.expect(!features.link_provider.has(model.model));

    // `supportsResolve: false` keeps the optional resolve callback unset.
    _ = try actor.invoke("$registerDocumentLinkProvider", &.{ .{ .json = .{ .integer = 81 } }, .{ .json = selector }, .{ .json = .{ .bool = false } } }, null, scratch);
    const no_resolve = try features.link_provider.ordered(scratch, model.model, false);
    try std.testing.expectEqual(@as(usize, 1), no_resolve.len);
    try std.testing.expect(no_resolve[0].resolve_link == null);
    _ = try actor.invoke("$unregister", &.{.{ .json = .{ .integer = 81 } }}, null, scratch);
    try std.testing.expect(!features.link_provider.has(model.model));
}

test "mainThreadLanguageFeatures: linked ranges and color edits round-trip UTF-16 columns" {
    const Proxy = struct {
        fn request(_: *anyopaque, a: std.mem.Allocator, method: []const u8, args: []const rpc.Arg, _: ?@import("../../../../base/common/cancellation.zig").CancellationToken, _: u32) anyerror!std.json.Value {
            if (std.mem.eql(u8, method, "$provideLinkedEditingRanges")) {
                try std.testing.expectEqual(70, args[0].json.integer);
                try std.testing.expectEqual(3, args[2].json.object.get("column").?.integer);
                return std.json.parseFromSliceLeaky(std.json.Value, a,
                    \\{"ranges":[{"startLineNumber":1,"startColumn":3,"endLineNumber":1,"endColumn":10}],"wordPattern":{"pattern":"[a-f]+","flags":"i"}}
                , .{});
            }
            try std.testing.expectEqual(71, args[0].json.integer);
            if (std.mem.eql(u8, method, "$provideDocumentColors")) {
                return std.json.parseFromSliceLeaky(std.json.Value, a,
                    \\[{"color":[1,0,0,0.5],"range":{"startLineNumber":1,"startColumn":3,"endLineNumber":1,"endColumn":10}}]
                , .{});
            }
            try std.testing.expectEqualStrings("$provideColorPresentations", method);
            try std.testing.expectEqual(0.5, args[2].json.object.get("color").?.array.items[3].float);
            try std.testing.expectEqual(10, args[2].json.object.get("range").?.object.get("endColumn").?.integer);
            return std.json.parseFromSliceLeaky(std.json.Value, a,
                \\[{"label":"#f00","textEdit":{"range":{"startLineNumber":1,"startColumn":3,"endLineNumber":1,"endColumn":10},"text":"#f00"},
                \\  "additionalTextEdits":[{"range":{"startLineNumber":1,"startColumn":10,"endLineNumber":1,"endColumn":10},"text":";"}]}]
            , .{});
        }
        fn notify(_: *anyopaque, _: []const u8, _: []const rpc.Arg) anyerror!void {}
    };
    const a = std.testing.allocator;
    var model = try TestModel.init(a, "😀#ff0000", "typescript");
    defer model.deinit();
    var features = LanguageFeaturesService.init(a);
    defer features.deinit();
    var proxy: Proxy = .{};
    var actor = try MainThreadLanguageFeatures.init(a, &features, .{ .context = &proxy, .request = Proxy.request, .notify = Proxy.notify });
    defer actor.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const scratch = arena.allocator();
    const selector = try std.json.parseFromSliceLeaky(std.json.Value, scratch, "[{\"language\":\"typescript\"}]", .{});
    _ = try actor.invoke("$registerLinkedEditingRangeProvider", &.{ .{ .json = .{ .integer = 70 } }, .{ .json = selector } }, null, scratch);
    _ = try actor.invoke("$registerDocumentColorProvider", &.{ .{ .json = .{ .integer = 71 } }, .{ .json = selector } }, null, scratch);
    const linked = (try features.linked_editing_range_provider.ordered(scratch, model.model, false))[0];
    const ranges = (try linked.provide_linked_editing_ranges(linked.context, scratch, model.model.interface(), .init(1, 5), .None)).?;
    try std.testing.expectEqual(5, ranges.ranges[0].startColumn);
    try std.testing.expectEqual(12, ranges.ranges[0].endColumn);
    try std.testing.expectEqualStrings("[a-f]+", ranges.word_pattern.?);
    try std.testing.expect(ranges.ignore_case);
    const provider = (try features.color_provider.ordered(scratch, model.model, false))[0];
    const info = (try provider.provide_document_colors(provider.context, scratch, model.model.interface(), .None)).?[0];
    try std.testing.expectEqual(ranges.ranges[0], info.range);
    const presentation = (try provider.provide_color_presentations(provider.context, scratch, model.model.interface(), info, .None)).?[0];
    try std.testing.expectEqualStrings("#f00", presentation.text_edit.?.text);
    try std.testing.expectEqual(info.range, presentation.text_edit.?.range);
    try std.testing.expectEqual(12, presentation.additional_text_edits[0].range.startColumn);
}

test "mainThreadLanguageFeatures: inline completion change events require supportsOnDidChange" {
    const allocator = std.testing.allocator;
    var features = LanguageFeaturesService.init(allocator);
    defer features.deinit();
    var fake = Fake{ .arena = std.heap.ArenaAllocator.init(allocator) };
    defer fake.arena.deinit();
    var actor = try MainThreadLanguageFeatures.init(allocator, &features, .{
        .context = &fake,
        .request = Fake.request,
        .notify = Fake.notify,
    });
    defer actor.deinit();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    const selector = try std.json.parseFromSliceLeaky(std.json.Value, scratch, "[{\"language\":\"typescript\"}]", .{});
    const Receiver = struct {
        count: usize = 0,
        handle: u32 = 0,
        data: ?[]const u8 = null,
        fn changed(event: actor_mod.InlineCompletionChange, self: *@This()) !void {
            self.count += 1;
            self.handle = event.handle;
            if (event.hint) |hint| if (hint == .object) if (hint.object.get("data")) |data| {
                if (data == .string) self.data = data.string;
            };
        }
    };
    var receiver: Receiver = .{};
    const listener = try actor.inlineCompletionChanges().listen(&receiver, Receiver.changed);
    defer actor.inlineCompletionChanges().unlisten(listener);

    var enabled_args = [_]rpc.Arg{
        .{ .json = .{ .integer = 100 } },
        .{ .json = selector },
        .{ .json = .{ .bool = false } },
        .{ .json = .{ .string = "fixture.ext" } },
        .{ .json = .{ .string = "1.0.0" } },
        .{ .json = .null },
        .{ .json = .{ .array = std.json.Array.init(scratch) } },
        .{ .json = .null },
        .{ .json = .null },
        .{ .json = .{ .array = std.json.Array.init(scratch) } },
        .{ .json = .{ .bool = true } },
    };
    _ = try actor.invoke("$registerInlineCompletionsSupport", &enabled_args, null, scratch);
    try std.testing.expect(actor.supportsInlineCompletionOnDidChange(100));

    const hint = try std.json.parseFromSliceLeaky(std.json.Value, scratch, "{\"data\":\"changed\"}", .{});
    var change_args = [_]rpc.Arg{ .{ .json = .{ .integer = 100 } }, .{ .json = hint } };
    _ = try actor.invoke("$emitInlineCompletionsChange", &change_args, null, scratch);
    try std.testing.expectEqual(@as(usize, 1), receiver.count);
    try std.testing.expectEqual(@as(u32, 100), receiver.handle);
    try std.testing.expectEqualStrings("changed", receiver.data.?);

    var disabled_args = enabled_args;
    disabled_args[0] = .{ .json = .{ .integer = 101 } };
    disabled_args[10] = .{ .json = .{ .bool = false } };
    _ = try actor.invoke("$registerInlineCompletionsSupport", &disabled_args, null, scratch);
    try std.testing.expect(!actor.supportsInlineCompletionOnDidChange(101));
    change_args[0] = .{ .json = .{ .integer = 101 } };
    _ = try actor.invoke("$emitInlineCompletionsChange", &change_args, null, scratch);
    try std.testing.expectEqual(@as(usize, 1), receiver.count);

    _ = try actor.invoke("$unregister", &.{.{ .json = .{ .integer = 100 } }}, null, scratch);
    try std.testing.expect(!actor.supportsInlineCompletionOnDidChange(100));
    change_args[0] = .{ .json = .{ .integer = 100 } };
    _ = try actor.invoke("$emitInlineCompletionsChange", &change_args, null, scratch);
    try std.testing.expectEqual(@as(usize, 1), receiver.count);
}

test "MainThreadLanguageFeatures: pushes $setWordDefinitions and supports $setLanguageConfiguration" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const WorkbenchLanguageCatalog = @import("../../../services/language/common/languageCatalog.zig").WorkbenchLanguageCatalog;

    var features = LanguageFeaturesService.init(allocator);
    defer features.deinit();
    const catalog = try WorkbenchLanguageCatalog.create(allocator, io);
    defer catalog.deinit();

    const Spy = struct {
        push_count: usize = 0,
        last_plaintext_pattern: ?[]u8 = null,
        allocator: std.mem.Allocator,

        fn request(_: *anyopaque, _: std.mem.Allocator, _: []const u8, _: []const rpc.Arg, _: ?@import("../../../../base/common/cancellation.zig").CancellationToken, _: u32) anyerror!std.json.Value {
            return .null;
        }
        fn notify(ctx: *anyopaque, method: []const u8, args: []const rpc.Arg) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (!std.mem.eql(u8, method, "$setWordDefinitions")) return;
            self.push_count += 1;
            if (args.len > 0 and args[0] == .json and args[0].json == .array) {
                for (args[0].json.array.items) |item| {
                    if (item != .object) continue;
                    const id = item.object.get("languageId") orelse continue;
                    const src = item.object.get("regexSource") orelse continue;
                    if (id == .string and std.mem.eql(u8, id.string, "plaintext") and src == .string) {
                        if (self.last_plaintext_pattern) |old| self.allocator.free(old);
                        self.last_plaintext_pattern = try self.allocator.dupe(u8, src.string);
                    }
                }
            }
        }
    };

    var spy = Spy{ .allocator = allocator };
    defer if (spy.last_plaintext_pattern) |p| allocator.free(p);

    var actor = try MainThreadLanguageFeatures.init(allocator, &features, .{
        .context = &spy,
        .request = Spy.request,
        .notify = Spy.notify,
    });
    defer actor.deinit();
    actor.language_catalog = catalog;
    try actor.attachWordDefinitions();

    try std.testing.expectEqual(@as(usize, 1), spy.push_count);
    try std.testing.expect(spy.last_plaintext_pattern != null);

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    const cfg = try std.json.parseFromSliceLeaky(std.json.Value, scratch, "{\"wordPattern\":{\"pattern\":\"[a-z_]+\",\"flags\":\"i\"},\"comments\":{\"lineComment\":\"#\"}}", .{});
    const set_args = [_]rpc.Arg{
        .{ .json = .{ .integer = 42 } },
        .{ .json = .{ .string = "plaintext" } },
        .{ .json = cfg },
    };
    _ = try actor.invoke("$setLanguageConfiguration", &set_args, null, scratch);
    try std.testing.expectEqual(@as(usize, 2), spy.push_count);
    try std.testing.expectEqualStrings("[a-z_]+", spy.last_plaintext_pattern.?);

    _ = try actor.invoke("$unregister", &.{.{ .json = .{ .integer = 42 } }}, null, scratch);
    try std.testing.expectEqual(@as(usize, 3), spy.push_count);
    try std.testing.expect(!std.mem.eql(u8, "[a-z_]+", spy.last_plaintext_pattern.?));
}
