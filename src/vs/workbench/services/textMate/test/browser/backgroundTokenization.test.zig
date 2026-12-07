// Integration coverage for the terminal adaptation of upstream's threaded
// TextMate background tokenizer. Upstream has no unit test for the worker
// bootstrap, so this test drives a real TextModel through the worker thread.
const std = @import("std");
const time_compat = @import("../../../../../base/common/timeCompat.zig");
const TestModel = @import("../../../../../editor/test/common/port/testSupport.zig").TestModel;
const Range = @import("../../../../../editor/common/core/range.zig").Range;
const TokenizationRegistry = @import("../../../../../editor/common/tokenizationRegistry.zig").TokenizationRegistry;
const textMateTokenizer = @import("../../browser/textMateTokenizationFeature.zig");
const TextModel = @import("../../../../../editor/common/model/textModel.zig").TextModel;
const Factory = @import("../../browser/backgroundTokenization/threadedBackgroundTokenizerFactory.zig").Factory;

fn waitForWorker(factory: *Factory, window: *@import("../../../../../base/common/windowDispatch.zig").Queue) !void {
    var spins: usize = 0;
    while (factory.hasPendingWork() and spins < 20_000) : (spins += 1) {
        _ = window.dispatch(time_compat.milliTimestamp(std.testing.io));
        time_compat.sleepMillis(std.testing.io, 1);
    }
    try std.testing.expect(spins < 20_000);
    _ = window.dispatch(time_compat.milliTimestamp(std.testing.io));
}

fn hasCommentToken(model: *TextModel, line: usize) !bool {
    var tokens = try model.tokenization().getLineTokens(line);
    defer tokens.deinit();
    for (0..tokens.getCount()) |i| {
        if (tokens.getStandardTokenType(i) == .Comment) return true;
    }
    return false;
}

test "threaded textmate tokenizer: initial tokens and edits reach the renderer" {
    const allocator = std.testing.allocator;
    textMateTokenizer.ensureTokenizer(std.testing.io, "zig");

    var factory = try Factory.init(allocator);
    defer factory.deinit();
    var window = @import("../../../../../base/common/windowDispatch.zig").Queue{ .io = std.testing.io };
    factory.attachWindow(&window);
    TokenizationRegistry.instance.setBackgroundTokenizerFactory(factory.interface());
    defer TokenizationRegistry.instance.setBackgroundTokenizerFactory(null);

    var ctx = try TestModel.init(allocator, "const x = 1;\nconst y = 2; // hi\n", "zig");
    defer ctx.deinit();
    try std.testing.expectEqual(@as(usize, 1), factory.controllerCount());
    const view = try ctx.model.onBeforeAttached();
    defer {
        ctx.model.onBeforeDetached(view) catch {};
        ctx.allocator.destroy(view);
    }

    try waitForWorker(factory, &window);
    try std.testing.expect(try hasCommentToken(ctx.model, 2));

    try ctx.applyEdit(Range.init(1, 1, 1, 1), "// exported\n");
    try waitForWorker(factory, &window);
    try std.testing.expect(try hasCommentToken(ctx.model, 1));
    try std.testing.expect(try hasCommentToken(ctx.model, 3));
}

test "threaded textmate tokenizer: worker applies host theme via tokenizeLine2" {
    const SyntaxTheme = @import("../../../themes/browser/syntaxTheme.zig").SyntaxTheme;
    const allocator = std.testing.allocator;
    var theme: SyntaxTheme = undefined;
    try theme.init(allocator, std.testing.io);
    defer theme.deinit();

    textMateTokenizer.ensureTokenizer(std.testing.io, "zig");

    var factory = try Factory.init(allocator);
    defer factory.deinit();
    var window = @import("../../../../../base/common/windowDispatch.zig").Queue{ .io = std.testing.io };
    factory.attachWindow(&window);
    TokenizationRegistry.instance.setBackgroundTokenizerFactory(factory.interface());
    defer TokenizationRegistry.instance.setBackgroundTokenizerFactory(null);

    var ctx = try TestModel.init(allocator, "const x = 1; // hi\n", "zig");
    defer ctx.deinit();
    const view = try ctx.model.onBeforeAttached();
    defer {
        ctx.model.onBeforeDetached(view) catch {};
        ctx.allocator.destroy(view);
    }

    try waitForWorker(factory, &window);
    var tokens = try ctx.model.tokenization().getLineTokens(1);
    defer tokens.deinit();

    var saw_const = false;
    var saw_comment = false;
    for (0..tokens.getCount()) |i| {
        const text = tokens.getTokenText(i);
        const color = theme.theme.getColorMap()[tokens.getForeground(i)];
        if (std.mem.eql(u8, text, "const")) {
            saw_const = true;
            try std.testing.expectEqual(@as(u8, 0x56), color.r);
            try std.testing.expectEqual(@as(u8, 0x9C), color.g);
            try std.testing.expectEqual(@as(u8, 0xD6), color.b);
        } else if (std.mem.indexOf(u8, text, "// hi") != null) {
            saw_comment = true;
            try std.testing.expectEqual(@as(u8, 0x6A), color.r);
            try std.testing.expectEqual(@as(u8, 0x99), color.g);
            try std.testing.expectEqual(@as(u8, 0x55), color.b);
        }
    }
    try std.testing.expect(saw_const);
    try std.testing.expect(saw_comment);
}

test "threaded textmate tokenizer: theme replacement while running shares snapshots with zero leaks" {
    const SyntaxTheme = @import("../../../themes/browser/syntaxTheme.zig").SyntaxTheme;
    const tm_theme = @import("vscode_textmate").theme;
    const allocator = std.testing.allocator;
    var theme: SyntaxTheme = undefined;
    try theme.init(allocator, std.testing.io);
    defer theme.deinit();

    textMateTokenizer.ensureTokenizer(std.testing.io, "zig");

    var factory = try Factory.init(allocator);
    defer factory.deinit();
    var window = @import("../../../../../base/common/windowDispatch.zig").Queue{ .io = std.testing.io };
    factory.attachWindow(&window);
    TokenizationRegistry.instance.setBackgroundTokenizerFactory(factory.interface());
    defer TokenizationRegistry.instance.setBackgroundTokenizerFactory(null);

    var ctx = try TestModel.init(allocator, "const x = 1; // hi\n", "zig");
    defer ctx.deinit();
    const view = try ctx.model.onBeforeAttached();
    defer {
        ctx.model.onBeforeDetached(view) catch {};
        ctx.allocator.destroy(view);
    }
    try waitForWorker(factory, &window);

    const raw = tm_theme.RawTheme{};
    const snapshot = try textMateTokenizer.SharedThemeSnapshot.init(
        allocator,
        try textMateTokenizer.ThemeSnapshot.init(allocator, &raw, &.{}),
    );
    defer {
        var owned = snapshot;
        owned.release();
    }

    // Two live replacements share the same snapshot by refcount; the factory
    // must release each superseded handle and the worker must consume both
    // forwarded retains without leaking or blocking tokenization.
    factory.acceptTheme(snapshot);
    factory.acceptTheme(snapshot);
    try waitForWorker(factory, &window);

    var tokens = try ctx.model.tokenization().getLineTokens(1);
    defer tokens.deinit();
    try std.testing.expect(tokens.getCount() > 0);
}

test "threaded textmate tokenizer: a received command stays pending until processed" {
    const Worker = @import("../../browser/backgroundTokenization/worker/workerProtocol.zig").Worker;
    const allocator = std.testing.allocator;
    const channel = try Worker.Channel.create(allocator);
    defer channel.destroy(std.testing.io);

    // Drive both ends of the channel to stop exactly after the worker receives
    // a command, before it has had a chance to apply it or publish tokens.
    var worker = Worker{ .channel = channel, .allocator = allocator };
    const factory = try Factory.init(allocator);
    defer factory.deinit();
    factory.worker = &worker;
    defer factory.worker = null;
    factory.acceptTheme(null);
    var port = channel.port2();
    var command = (try port.tryReceive(std.testing.io)).?;
    defer command.deinit(allocator);
    try std.testing.expect(factory.hasPendingWork());
}
