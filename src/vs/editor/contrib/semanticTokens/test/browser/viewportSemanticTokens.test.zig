// Mounted integration coverage for src/vs/editor/contrib/semanticTokens/test/browser/viewportSemanticTokens.test.ts.

const std = @import("std");

pub fn MountedTests(comptime Desktop: type, comptime createView: anytype, comptime window_fixture: type) type {
    const TestWindow = window_fixture.TestWindow(Desktop.TerminalWorkbench, createView);
    return struct {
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
            const viewport = editor.getContribution(@import("../../browser/viewportSemanticTokens.zig").ViewportSemanticTokensContribution).?;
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
            const deadline = viewport.timer.at orelse return error.ExpectedViewportDeadline;
            for (0..1000) |_| {
                if (viewport.timer.at == null) break;
                _ = wb.window_events.dispatch(deadline);
            }
            try std.testing.expect(viewport.timer.at == null);
            try std.testing.expect(probe.calls > 0);
        }
    };
}
