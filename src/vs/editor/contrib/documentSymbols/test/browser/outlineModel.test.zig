// Port of `src/vs/editor/contrib/documentSymbols/test/browser/outlineModel.test.ts`.
//
// Callback-backed providers exercise the upstream promise and cancellation cases.

const ITextModel = @import("../../../../common/model.zig").ITextModel;
const editor_all = @import("../../../../editor.all.zig");
const std = @import("std");
const Allocator = std.mem.Allocator;
const languages = @import("../../../../common/languages.zig");
const Position = @import("../../../../common/core/position.zig").Position;
const Range = @import("../../../../common/core/range.zig").Range;
const MarkerSeverity = @import("../../../../../platform/markers/common/markers.zig").MarkerSeverity;
const CancellationToken = @import("../../../../../base/common/cancellation.zig").CancellationToken;
const outline_model = @import("../../browser/outlineModel.zig");
const OutlineElement = outline_model.OutlineElement;
const OutlineGroup = outline_model.OutlineGroup;
const OutlineMarker = outline_model.OutlineMarker;
const OutlineModel = outline_model.OutlineModel;

test "OutlineModel: create compacts one provider and computes enclosing position" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(
        allocator,
        io,
        "class A {\n  method() {}\n}\n",
        "test.ts",
        60,
        10,
    );
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    const Provider = struct {
        fn provide(_: *anyopaque, arena: Allocator, _: ITextModel, _: CancellationToken) anyerror![]const languages.DocumentSymbol {
            const method = languages.DocumentSymbol{
                .name = "method",
                .kind = 5,
                .range = Range.init(2, 3, 2, 14),
                .selection_range = Range.init(2, 9, 2, 15),
            };
            const methods = [_]languages.DocumentSymbol{method};
            const children = try arena.dupe(languages.DocumentSymbol, &methods);
            const class = [_]languages.DocumentSymbol{.{
                .name = "A",
                .kind = 4,
                .range = Range.init(1, 1, 3, 2),
                .selection_range = Range.init(1, 7, 1, 8),
                .children = children,
            }};
            return arena.dupe(languages.DocumentSymbol, &class);
        }
    };
    var context: u8 = 0;
    const provider = languages.DocumentSymbolProvider{
        .context = @ptrCast(&context),
        .display_name = "test",
        .provide_document_symbols = Provider.provide,
    };
    const outline = try OutlineModel.create(allocator, editor.model, provider);
    defer outline.deinit();

    try std.testing.expectEqual(@as(usize, 1), outline.roots.len);
    try std.testing.expectEqual(@as(usize, 1), outline.roots[0].children.len);
    try std.testing.expectEqualStrings("A", outline.roots[0].symbol.name);
    try std.testing.expectEqualStrings("root/provider_0/A", outline.roots[0].id);
    try std.testing.expectEqualStrings("root/provider_0/A/method", outline.roots[0].children[0].id);

    const chain = try outline.elementChain(allocator, Position.init(2, 10));
    defer allocator.free(chain);
    try std.testing.expectEqual(@as(usize, 2), chain.len);
    try std.testing.expectEqualStrings("method", chain[1].symbol.name);

    const enclosing = outline.getItemEnclosingPosition(Position.init(2, 10)).?;
    try std.testing.expectEqualStrings("method", enclosing.symbol.name);
    try std.testing.expect(outline.getItemEnclosingPosition(Position.init(9, 1)) == null);
}

test "OutlineModel: duplicate symbol ids fall back to the range" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(
        allocator,
        io,
        "foo\nfoo\n",
        "test.ts",
        60,
        10,
    );
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    const Provider = struct {
        fn provide(_: *anyopaque, arena: Allocator, _: ITextModel, _: CancellationToken) anyerror![]const languages.DocumentSymbol {
            const symbols = [_]languages.DocumentSymbol{
                .{ .name = "foo", .kind = 12, .range = Range.init(1, 1, 1, 4), .selection_range = Range.init(1, 1, 1, 4) },
                .{ .name = "foo", .kind = 12, .range = Range.init(2, 1, 2, 4), .selection_range = Range.init(2, 1, 2, 4) },
            };
            return arena.dupe(languages.DocumentSymbol, &symbols);
        }
    };
    var context: u8 = 0;
    const provider = languages.DocumentSymbolProvider{
        .context = @ptrCast(&context),
        .provide_document_symbols = Provider.provide,
    };
    const outline = try OutlineModel.create(allocator, editor.model, provider);
    defer outline.deinit();

    try std.testing.expectEqualStrings("root/provider_0/foo", outline.roots[0].id);
    try std.testing.expectEqualStrings("root/provider_0/foo_2_1", outline.roots[1].id);
}

test "OutlineElement - updateMarker" {
    const allocator = std.testing.allocator;
    var e0 = OutlineElement{ .id = "foo1", .symbol = fakeSymbol(Range.init(1, 1, 1, 10)) };
    var e1 = OutlineElement{ .id = "foo2", .symbol = fakeSymbol(Range.init(2, 1, 5, 1)) };
    var e2 = OutlineElement{ .id = "foo3", .symbol = fakeSymbol(Range.init(6, 1, 10, 10)) };
    var children = [_]*OutlineElement{ &e0, &e1, &e2 };
    var group = OutlineGroup{ .id = "group", .children = children[0..] };
    var groups = [_]*OutlineGroup{&group};
    var model = OutlineModel{
        .allocator = allocator,
        .arena = std.heap.ArenaAllocator.init(allocator),
        .groups = groups[0..],
        .roots = children[0..],
    };
    defer model.arena.deinit();

    var markers = [_]OutlineMarker{
        .{ .range = Range.init(6, 1, 6, 7), .severity = MarkerSeverity.Error },
        .{ .range = Range.init(1, 1, 1, 4), .severity = MarkerSeverity.Error },
        .{ .range = Range.init(10, 2, 14, 1), .severity = MarkerSeverity.Error },
    };
    try model.updateMarker(&markers);
    try std.testing.expectEqual(@as(usize, 1), e0.marker.?.count);
    try std.testing.expect(e1.marker == null);
    try std.testing.expectEqual(@as(usize, 2), e2.marker.?.count);

    try model.updateMarker(&.{});
    try std.testing.expect(e0.marker == null);
    try std.testing.expect(e1.marker == null);
    try std.testing.expect(e2.marker == null);
}

test "OutlineElement - updateMarker rollup" {
    const allocator = std.testing.allocator;
    var c1 = OutlineElement{ .id = "A/B", .symbol = fakeSymbol(Range.init(2, 4, 5, 4)) };
    var c2 = OutlineElement{ .id = "A/C", .symbol = fakeSymbol(Range.init(6, 4, 9, 4)) };
    var parent_children = [_]*OutlineElement{ &c1, &c2 };
    var parent = OutlineElement{
        .id = "A",
        .symbol = fakeSymbol(Range.init(1, 1, 11, 1)),
        .children = parent_children[0..],
    };
    var roots = [_]*OutlineElement{&parent};
    var group = OutlineGroup{ .id = "group", .children = roots[0..] };
    var groups = [_]*OutlineGroup{&group};
    var model = OutlineModel{
        .allocator = allocator,
        .arena = std.heap.ArenaAllocator.init(allocator),
        .groups = groups[0..],
        .roots = roots[0..],
    };
    defer model.arena.deinit();

    var markers = [_]OutlineMarker{.{ .range = Range.init(2, 4, 5, 4), .severity = MarkerSeverity.Error }};
    try model.updateMarker(&markers);
    try std.testing.expectEqual(@as(usize, 0), parent.marker.?.count);
    try std.testing.expectEqual(@as(usize, 1), c1.marker.?.count);
    try std.testing.expect(c2.marker == null);

    var markers2 = [_]OutlineMarker{
        .{ .range = Range.init(2, 4, 5, 4), .severity = MarkerSeverity.Error },
        .{ .range = Range.init(2, 6, 2, 8), .severity = MarkerSeverity.Error },
        .{ .range = Range.init(7, 6, 7, 8), .severity = MarkerSeverity.Error },
    };
    try model.updateMarker(&markers2);
    try std.testing.expectEqual(@as(usize, 0), parent.marker.?.count);
    try std.testing.expectEqual(@as(usize, 2), c1.marker.?.count);
    try std.testing.expectEqual(@as(usize, 1), c2.marker.?.count);

    var markers3 = [_]OutlineMarker{
        .{ .range = Range.init(1, 4, 1, 11), .severity = MarkerSeverity.Warning },
        .{ .range = Range.init(7, 6, 7, 8), .severity = MarkerSeverity.Warning },
    };
    try model.updateMarker(&markers3);
    try std.testing.expectEqual(@as(usize, 1), parent.marker.?.count);
    try std.testing.expect(c1.marker == null);
    try std.testing.expectEqual(@as(usize, 1), c2.marker.?.count);
}

fn fakeSymbol(range: Range) languages.DocumentSymbol {
    return .{
        .name = "foo",
        .detail = "fake",
        .kind = 17,
        .range = range,
        .selection_range = range,
    };
}

const ServiceProvider = struct {
    count: usize = 0,
    cancelled: bool = false,
    callback: ?languages.DocumentSymbolCallback = null,

    fn provide(ctx: *anyopaque, _: Allocator, _: ITextModel, _: CancellationToken) ![]const languages.DocumentSymbol {
        const self: *ServiceProvider = @ptrCast(@alignCast(ctx));
        self.count += 1;
        return &.{};
    }
    fn request(ctx: *anyopaque, _: Allocator, _: ITextModel, callback: languages.DocumentSymbolCallback) !?@import("../../../../../base/common/lifecycle.zig").IDisposable {
        const self: *ServiceProvider = @ptrCast(@alignCast(ctx));
        self.count += 1;
        self.callback = callback;
        return .{ .context = self, .disposeFn = cancel };
    }
    fn cancel(ctx: *anyopaque) void {
        const self: *ServiceProvider = @ptrCast(@alignCast(ctx));
        self.cancelled = true;
        self.callback = null;
    }
    fn accept(ctx: *anyopaque, result: *OutlineModel) void {
        const received: *usize = @ptrCast(@alignCast(ctx));
        received.* += 1;
        result.deinit();
    }
};

test "OutlineModel#create, cached" {
    const allocator = std.testing.allocator;
    var service = outline_model.OutlineModelService.init(allocator, std.testing.io);
    defer service.deinit();
    const editor = try editor_all.createFromText(allocator, std.testing.io, "foo", "path.foo", 60, 10);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    var provider = ServiceProvider{};
    const providers = [_]languages.DocumentSymbolProvider{.{ .context = &provider, .provide_document_symbols = ServiceProvider.provide }};
    var received: usize = 0;
    _ = try service.getOrCreate(editor.model, &providers, &received, ServiceProvider.accept);
    try std.testing.expectEqual(1, provider.count);
    _ = try service.getOrCreate(editor.model, &providers, &received, ServiceProvider.accept);
    try std.testing.expectEqual(1, provider.count);
    try editor.insertText("XXX");
    _ = try service.getOrCreate(editor.model, &providers, &received, ServiceProvider.accept);
    try std.testing.expectEqual(2, provider.count);
    try std.testing.expectEqual(3, received);
}

test "OutlineModel#create, re-registered provider has a new cache identity" {
    const allocator = std.testing.allocator;
    var service = outline_model.OutlineModelService.init(allocator, std.testing.io);
    defer service.deinit();
    const editor = try editor_all.createFromText(allocator, std.testing.io, "foo", "path.foo", 60, 10);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    const Registry = @import("../../../../common/languageFeatureRegistry.zig").LanguageFeatureRegistry(languages.DocumentSymbolProvider);
    var registry = Registry.init(allocator);
    defer registry.deinit();
    var provider = ServiceProvider{};
    const value: languages.DocumentSymbolProvider = .{ .context = &provider, .provide_document_symbols = ServiceProvider.provide };
    var registration = try registry.register(.{ .filter = .{ .language = "*" } }, value);
    defer registration.dispose();
    const first = try registry.ordered(allocator, editor.model, false);
    defer allocator.free(first);
    var received: usize = 0;
    _ = try service.getOrCreate(editor.model, first, &received, ServiceProvider.accept);
    try std.testing.expectEqual(1, provider.count);

    registration.dispose();
    registration = try registry.register(.{ .filter = .{ .language = "*" } }, value);
    const second = try registry.ordered(allocator, editor.model, false);
    defer allocator.free(second);
    _ = try service.getOrCreate(editor.model, second, &received, ServiceProvider.accept);
    try std.testing.expectEqual(2, provider.count);
    try std.testing.expectEqual(2, received);
}

test "OutlineModel#create, cached/cancel" {
    const allocator = std.testing.allocator;
    var service = outline_model.OutlineModelService.init(allocator, std.testing.io);
    defer service.deinit();
    const editor = try editor_all.createFromText(allocator, std.testing.io, "foo", "path.foo", 60, 10);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    var provider = ServiceProvider{};
    const providers = [_]languages.DocumentSymbolProvider{.{ .context = &provider, .provide_document_symbols = ServiceProvider.provide, .request_document_symbols = ServiceProvider.request }};
    var received: usize = 0;
    try std.testing.expect(!provider.cancelled);
    const first = (try service.getOrCreate(editor.model, &providers, &received, ServiceProvider.accept)).?;
    const second = (try service.getOrCreate(editor.model, &providers, &received, ServiceProvider.accept)).?;
    first.dispose();
    try std.testing.expect(!provider.cancelled);
    second.dispose();
    try std.testing.expect(provider.cancelled);
    try std.testing.expectEqual(1, provider.count);
    try std.testing.expectEqual(0, received);

    _ = try service.getOrCreate(editor.model, &providers, &received, ServiceProvider.accept);
    _ = try service.getOrCreate(editor.model, &providers, &received, ServiceProvider.accept);
    const response = provider.callback.?;
    response.complete(response.context, &.{});
    try std.testing.expectEqual(2, received);
    try std.testing.expectEqual(2, provider.count);
}

test "OutlineElement - updateMarker/multiple groups" {
    const a = std.testing.allocator;
    var c1 = OutlineElement{ .id = "c1", .symbol = fakeSymbol(Range.init(1, 1, 11, 1)) };
    var r1 = [_]*OutlineElement{&c1};
    var g1 = OutlineGroup{ .id = "g1", .children = &r1 };
    var x = OutlineElement{ .id = "c2.1", .symbol = fakeSymbol(Range.init(1, 3, 2, 19)) };
    var y = OutlineElement{ .id = "c2.2", .symbol = fakeSymbol(Range.init(4, 1, 6, 10)) };
    var children = [_]*OutlineElement{ &x, &y };
    var c2 = OutlineElement{ .id = "c2", .symbol = fakeSymbol(Range.init(1, 1, 7, 1)), .children = &children };
    var r2 = [_]*OutlineElement{&c2};
    var g2 = OutlineGroup{ .id = "g2", .children = &r2 };
    var groups = [_]*OutlineGroup{ &g1, &g2 };
    var model = OutlineModel{ .allocator = a, .arena = std.heap.ArenaAllocator.init(a), .groups = &groups };
    defer model.arena.deinit();
    try model.updateMarker(&.{
        .{ .range = Range.init(1, 1, 2, 8), .severity = MarkerSeverity.Error },
        .{ .range = Range.init(6, 1, 6, 98), .severity = MarkerSeverity.Error },
    });
    try std.testing.expectEqual(2, c1.marker.?.count);
    try std.testing.expectEqual(1, x.marker.?.count);
    try std.testing.expectEqual(1, y.marker.?.count);
}

test "OutlineModelService: the delayed singleton owns its timer through window disposal" {
    const a = std.testing.allocator;
    const Queue = @import("../../../../../base/common/windowDispatch.zig").Queue;
    const InstantiationService = @import("../../../../../platform/instantiation/common/instantiationService.zig").InstantiationService;
    var window = Queue{ .io = std.testing.io };
    var services = @import("../../../../../platform/instantiation/common/serviceCollection.zig").ServiceCollection.init(a);
    defer services.deinit();
    var registry = @import("../../../../../platform/instantiation/common/extensions.zig").SingletonRegistry.init(a);
    defer registry.deinit();
    try outline_model.registerSingleton(&registry);
    try registry.apply(&services);
    var fired: usize = 0;
    const Callback = struct {
        fn run(context: *anyopaque) void {
            const count: *usize = @ptrCast(@alignCast(context));
            count.* += 1;
        }
    };
    {
        var owner: InstantiationService = undefined;
        try owner.initWithOptions(a, &services, .{ .strict = true, .idle_queue = &window });
        defer owner.deinit();
        const ref = try owner.getDelayed(outline_model.outline_model_service_id);
        const models = try ref.get();
        try models.schedule(&fired, 150, Callback.run);
        const deadline = models.timer_task.at.?;
        try std.testing.expect(!window.dispatch(deadline - 1));
        try std.testing.expect(window.dispatch(deadline));
        try std.testing.expectEqual(1, fired);
        try models.schedule(&fired, 150, Callback.run);
    }
    try std.testing.expect(!window.dispatch(std.math.maxInt(i64)));
    try std.testing.expectEqual(1, fired);
}
