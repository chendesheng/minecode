// Terminal integration coverage for
// src/vs/workbench/contrib/searchEditor/test/browser/searchEditorModel.test.ts.
// Exercise configuration delivery through the mounted Search Editor.
const std = @import("std");
const SearchEditorInput = @import("../../browser/searchEditorInput.zig").SearchEditorInput;

/// These cases mount the real editor using the TUI root's desktop factory.
pub fn Tests(comptime Host: type, comptime createView: anytype) type {
    const fixture = @import("../../../../test/browser/workbenchTestServices.zig");
    const Workbench = Host.TerminalWorkbench;
    const TestWindow = fixture.TestWindow(Workbench, createView);
    const seedFile = fixture.seedFile;
    return struct {
        test "SearchEditorModel: the submitted query names the tab before search starts" {
            const a = std.testing.allocator;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const source = try seedFile(a, std.testing.io, &tmp, "source.txt", "result");
            defer a.free(source);
            const window = try TestWindow.init(a, std.testing.io, &.{source}, 90, 24);
            defer window.deinit();
            const wb = window.workbench;
            try wb.initSidebar(std.fs.path.dirname(source).?);
            try wb.commands.execute("search.action.openNewEditor");
            const input = SearchEditorInput.fromBase(wb.activeTab().?.input).?;
            const Observer = struct {
                input: *SearchEditorInput,
                count: usize = 0,
                before_search: bool = false,
                fn changed(self: *@This()) !void {
                    self.count += 1;
                    self.before_search = self.input.search_editor.model.query == null;
                }
            };
            var observer = Observer{ .input = input };
            const subscription = try input.base.on_did_change_label.listenSignal(&observer, Observer.changed);
            defer subscription.dispose();
            try input.search_editor.form.setValue(.search, "  1234567😀abc  ");
            try wb.commands.execute("rerunSearchEditorSearch");
            try std.testing.expectEqualStrings("Search", input.base.getName());
            _ = try wb.window_events.dispatchChecked(input.search_editor.pending_at.?);
            try std.testing.expect(observer.before_search);
            try std.testing.expectEqual(1, observer.count);
            try std.testing.expectEqualStrings("Search: 1234567😀...", input.base.getName());

            // Different queries can have the same visible prefix.
            try input.search_editor.form.setValue(.search, "1234567😀xyz");
            try wb.commands.execute("rerunSearchEditorSearch");
            _ = try wb.window_events.dispatchChecked(input.search_editor.pending_at.?);
            try std.testing.expectEqual(1, observer.count);
            try std.testing.expectEqualStrings("1234567😀xyz", input.search_editor.configuration_model.config.query);
            for ([_]struct { []const u8, []const u8 }{
                .{ "\u{feff}abc\u{3000}", "Search: abc" },
                .{ "12345678901", "Search: 12345678901" },
                .{ "123456789012", "Search: 123456789..." },
                .{ "12345678😀xy", "Search: 12345678�..." },
                .{ "  \t", "Search" },
            }) |case| {
                try input.search_editor.configuration_model.updateConfig(.{ .query = case[0] });
                try std.testing.expectEqualStrings(case[1], input.base.getName());
            }
        }
    };
}
