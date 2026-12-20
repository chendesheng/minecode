// Mounted integration coverage for src/vs/editor/contrib/semanticTokens/test/browser/viewportSemanticTokens.test.ts.

const std = @import("std");
const Range = @import("../../../../common/core/range.zig").Range;
const languages = @import("../../../../common/languages.zig");
const ITextModel = @import("../../../../common/model.zig").ITextModel;
const IDisposable = @import("../../../../../base/common/lifecycle.zig").IDisposable;
const Emitter = @import("../../../../../base/common/event.zig").Emitter;
const Viewport = @import("../../browser/viewportSemanticTokens.zig").ViewportSemanticTokensContribution;

const Provider = struct {
    changed: Emitter(void),
    ranges: std.ArrayList(Range) = .empty,

    fn interface(self: *Provider) languages.DocumentRangeSemanticTokensProvider {
        return .{ .context = self, .legend = .{ .token_types = &.{"class"}, .token_modifiers = &.{} }, .on_did_change = &self.changed, .request_document_range_semantic_tokens = request };
    }

    fn request(context: *anyopaque, a: std.mem.Allocator, _: ITextModel, range: Range, callback: languages.SemanticTokensCallback) !IDisposable {
        const self: *Provider = @ptrCast(@alignCast(context));
        try self.ranges.append(std.testing.allocator, range);
        callback.complete(callback.context, .{ .allocator = a, .id = 1, .payload = .{ .full = try a.dupe(u32, &.{ 0, 1, 1, 1, 1 }) } });
        return .none;
    }
};

fn dispatchViewport(viewport: *Viewport) !void {
    const deadline = viewport.timer.at orelse return error.ExpectedViewportDeadline;
    for (0..1000) |_| {
        if (viewport.timer.at == null) return;
        _ = viewport.services.?.window.dispatch(deadline);
    }
    return error.ExpectedViewportDispatch;
}

pub fn MountedTests(comptime Desktop: type, comptime createView: anytype, comptime window_fixture: type) type {
    const TestWindow = window_fixture.TestWindow(Desktop.TerminalWorkbench, createView);
    return struct {
        fn enableColoring(window: TestWindow, tmp: *std.testing.TmpDir) !void {
            const path = try window_fixture.seedBinary(std.testing.allocator, std.testing.io, tmp, "settings.json",
                \\{"editor.semanticHighlighting.enabled":true}
            );
            defer std.testing.allocator.free(path);
            try window.workbench.setUserSettingsPaths(&.{path});
            try window.workbench.language_extensions.enable();
        }

        test "ViewportSemanticTokens: DocumentRangeSemanticTokens provider onDidChange event should trigger refresh" {
            const a = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            try tmp.dir.writeFile(io, .{ .sub_path = "viewport.txt", .data = "Hello world" });
            const path = try tmp.dir.realPathFileAlloc(io, "viewport.txt", a);
            defer a.free(path);
            const window = try TestWindow.init(a, io, &.{path}, 80, 12);
            defer window.deinit();
            const wb = window.workbench;
            try enableColoring(window, &tmp);
            const viewport = wb.activeTab().?.editor.getContribution(Viewport).?;
            var provider = Provider{ .changed = .init(a) };
            defer provider.changed.deinit();
            defer provider.ranges.deinit(a);
            const registration = try viewport.services.?.registry.register(.{ .language = "plaintext" }, provider.interface());
            defer registration.dispose();
            const deadline = viewport.timer.at.?;
            try dispatchViewport(viewport);
            try std.testing.expectEqual(1, provider.ranges.items.len);
            _ = wb.window_events.dispatch(deadline + 1000);
            try std.testing.expectEqual(1, provider.ranges.items.len);
            try provider.changed.fire({});
            try dispatchViewport(viewport);
            try std.testing.expectEqual(2, provider.ranges.items.len);
        }

        test "ViewportSemanticTokens: preserve wrapped columns on lines beyond the TypeScript request limit and split folds" {
            const a = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            try tmp.dir.writeFile(io, .{ .sub_path = "wrapped.txt", .data = "abc\nhidden\n" ++ @as([120_000]u8, @splat(120)) });
            const path = try tmp.dir.realPathFileAlloc(io, "wrapped.txt", a);
            defer a.free(path);
            const window = try TestWindow.init(a, io, &.{path}, 80, 12);
            defer window.deinit();
            const wb = window.workbench;
            try enableColoring(window, &tmp);
            const editor = wb.activeTab().?.editor;
            const viewport = editor.getContribution(Viewport).?;
            editor.setWordWrapOptions(.word_wrap_column, 40, .None, false);
            try std.testing.expect(editor.setScrollTop(100));
            var provider = Provider{ .changed = .init(a) };
            defer provider.changed.deinit();
            defer provider.ranges.deinit(a);
            const registration = try viewport.services.?.registry.register(.{ .language = "plaintext" }, provider.interface());
            defer registration.dispose();
            try dispatchViewport(viewport);
            try std.testing.expectEqual(1, provider.ranges.items.len);
            const last = 100 + editor.textHeight() + 20;
            try std.testing.expectEqual(Range.init(3, 78 * 40 + 1, 3, (last - 2) * 40 + 1), provider.ranges.items[0]);

            try std.testing.expect(editor.setScrollTop(0));
            try editor.setHiddenAreas(&.{Range.init(2, 1, 2, 7)});
            try dispatchViewport(viewport);
            try std.testing.expectEqual(3, provider.ranges.items.len);
            try std.testing.expectEqual(Range.init(1, 1, 1, 4), provider.ranges.items[1]);
            try std.testing.expectEqual(Range.init(3, 1, 3, (editor.textHeight() + 19) * 40 + 1), provider.ranges.items[2]);
        }

        test "Workbench: viewport semantic tokens defer configuration reads on scroll" {
            const a = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            try tmp.dir.writeFile(io, .{ .sub_path = "viewport.txt", .data = "1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n11\n12\n13\n14\n15\n" });
            const path = try tmp.dir.realPathFileAlloc(io, "viewport.txt", a);
            defer a.free(path);
            const window = try TestWindow.init(a, io, &.{path}, 80, 12);
            defer window.deinit();
            const wb = window.workbench;
            try wb.language_extensions.enable();
            const editor = wb.activeTab().?.editor;
            const viewport = editor.getContribution(Viewport).?;
            const feature = viewport.services.?.document;
            const previous = feature.configuration.?;
            try std.testing.expect(viewport.model == editor.model);
            const config = @import("../../../../../platform/configuration/common/configuration.zig");
            const Model = @import("../../../../common/model/textModel.zig").TextModel;
            const Probe = struct {
                delegate: @TypeOf(previous),
                calls: usize = 0,
                fn get(context: *anyopaque, model: *Model, key: []const u8) ?*const config.Value {
                    const self: *@This() = @ptrCast(@alignCast(context));
                    self.calls += 1;
                    return self.delegate.getValue(model, key);
                }
                fn update(context: *anyopaque, model: *Model, key: []const u8, value: ?config.Value, target: ?config.ConfigurationTarget) !void {
                    const self: *@This() = @ptrCast(@alignCast(context));
                    try self.delegate.updateValue(model, key, value, target);
                }
            };
            var probe = Probe{ .delegate = previous };
            feature.configuration = .{ .context = &probe, .get_value = Probe.get, .update_value = Probe.update };
            defer feature.configuration = previous;
            viewport.timer.cancel();
            try std.testing.expect(editor.setScrollTop(5));
            try std.testing.expectEqual(@as(usize, 0), probe.calls);
            try dispatchViewport(viewport);
            try std.testing.expect(probe.calls > 0);
        }
    };
}
