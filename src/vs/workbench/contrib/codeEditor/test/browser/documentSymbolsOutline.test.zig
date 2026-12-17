// Port of the shared-model case in
// src/vs/workbench/contrib/codeEditor/test/browser/documentSymbolsOutline.test.ts.
// Use two outline targets on a mounted text editor and exercise settings
// and marker events while both hold the same cached provider result.
const std = @import("std");
const languages = @import("../../../../../editor/common/languages.zig");
const markers = @import("../../../../../platform/markers/common/markers.zig");
const outline = @import("../../../../services/outline/browser/outline.zig");

const Provider = struct {
    calls: usize = 0,

    fn symbols(context: *anyopaque, a: std.mem.Allocator, _: @import("../../../../../editor/common/model.zig").ITextModel, _: @import("../../../../../base/common/cancellation.zig").CancellationToken) ![]languages.DocumentSymbol {
        const self: *Provider = @ptrCast(@alignCast(context));
        self.calls += 1;
        return a.dupe(languages.DocumentSymbol, &.{.{
            .name = "value",
            .kind = 13,
            .range = .init(1, 1, 1, 6),
            .selection_range = .init(1, 1, 1, 6),
        }});
    }
};

pub fn Tests(comptime Workbench: type, comptime createView: anytype) type {
    const TestWindow = @import("../../../../test/browser/workbenchTestServices.zig").TestWindow(Workbench, createView);
    return struct {
        test "DocumentSymbolsOutline: the pane uses the modified diff control even with original focus" {
            const a = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            try tmp.dir.writeFile(io, .{ .sub_path = "sample.txt", .data = "original" });
            const path = try tmp.dir.realPathFileAlloc(io, "sample.txt", a);
            defer a.free(path);
            const window = try TestWindow.init(a, io, &.{}, 120, 28);
            defer window.deinit();
            const wb = window.workbench;
            try TestWindow.eventuallyContributions(wb);
            try wb.language_extensions.enable();
            try wb.editors.openSnapshotDiff(wb.view_factory, io, null, path, "original", "value", "Original", "Modified");
            const diff = wb.activeTab().?.diff.?.widget;
            var provider: Provider = .{};
            const registration = try diff.modified_editor.language_features.?.document_symbol_provider.register(.{ .language = "*" }, .{ .context = &provider, .provide_document_symbols = Provider.symbols });
            defer registration.dispose();
            if (diff.focusedEditor() != diff.original_editor) try diff.switchSide();
            _ = try wb.showActivityById("explorer");
            wb.explorer.container.?.model.setCollapsed("outline", false);
            wb.explorer.container.?.setActive("outline");
            try wb.commands.execute("outline.focus");
            const view = wb.outline_pane.view.?;
            try std.testing.expect(view.editor == diff.modified_editor);
            try std.testing.expectEqual(1, view.rowCount());
            try std.testing.expectEqualStrings("value", view.rowLabel(0).?);
        }

        test "DocumentSymbolsOutline: update shared markers and filters without requesting new symbols" {
            const a = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            try tmp.dir.writeFile(io, .{ .sub_path = "sample.txt", .data = "value" });
            try tmp.dir.writeFile(io, .{ .sub_path = "settings.json", .data = "{}" });
            const path = try tmp.dir.realPathFileAlloc(io, "sample.txt", a);
            defer a.free(path);
            const settings = try tmp.dir.realPathFileAlloc(io, "settings.json", a);
            defer a.free(settings);
            const window = try TestWindow.init(a, io, &.{path}, 80, 20);
            defer window.deinit();
            const wb = window.workbench;
            try TestWindow.eventuallyContributions(wb);
            try wb.setUserSettingsPaths(&.{settings});
            try wb.language_extensions.enable();
            const tab = wb.activeTab().?;
            var provider: Provider = .{};
            const registration = try tab.editor.language_features.?.document_symbol_provider.register(.{ .language = "*" }, .{ .context = &provider, .provide_document_symbols = Provider.symbols });
            defer registration.dispose();
            const pane = outline.OutlineEditor{ .context = tab, .control = tab.editor, .resource = path, .language_id = tab.editor.languageId() };
            const outlines = try wb.instantiation.invokeFunction(outline.getOutlineService, .{});
            const tree = (try outlines.createOutline(pane, .OutlinePane)).?;
            defer tree.dispose();
            const crumbs = (try outlines.createOutline(pane, .Breadcrumbs)).?;
            defer crumbs.dispose();
            const roots = tree.config.tree_data_source.?;
            const other = crumbs.config.tree_data_source.?;
            try std.testing.expectEqual(@as(usize, 1), provider.calls);
            var resource = try markers.Resource.fromUri(a, tab.editor.model.uri());
            defer resource.deinit(a);
            try wb.marker_service.changeOne("outline", resource, &.{.{
                .message = "warning",
                .severity = markers.MarkerSeverity.Warning,
                .start_line_number = 1,
                .start_column = 1,
                .end_line_number = 1,
                .end_column = 3,
            }}, null);
            try std.testing.expectEqual(1, roots.get_roots(roots.context)[0].marker_count);
            for ([_][]const u8{ "outline.problems.enabled", "problems.visibility" }) |key| {
                try wb.configuration_api.updateValue(key, .{ .bool = false }, .USER);
                try std.testing.expectEqual(0, roots.get_roots(roots.context)[0].marker_count);
                try std.testing.expectEqual(0, other.get_roots(other.context)[0].marker_count);
                try wb.configuration_api.updateValue(key, .{ .bool = true }, .USER);
                try std.testing.expectEqual(1, roots.get_roots(roots.context)[0].marker_count);
                try std.testing.expectEqual(1, other.get_roots(other.context)[0].marker_count);
            }
            const Changes = struct {
                count: usize = 0,
                fn onChange(_: outline.OutlineChangeEvent, self: *@This()) !void {
                    self.count += 1;
                }
            };
            var changes: Changes = .{};
            const listener = try tree.on_did_change.?.listenDisposable(&changes, Changes.onChange);
            defer listener.dispose();
            try wb.configuration_api.updateValue("outline.showVariables", .{ .bool = false }, .USER);
            // The filter and icon listeners both observe the outline section.
            try std.testing.expectEqual(2, changes.count);
            const filter = tree.config.filter.?;
            try std.testing.expect(!filter.is_visible(filter.context, roots.get_roots(roots.context)[0].element));
            const source = crumbs.config.breadcrumbs_data_source;
            try std.testing.expectEqual(1, source.get_breadcrumb_elements(source.context).len);
            try wb.configuration_api.updateValue("breadcrumbs.showVariables", .{ .bool = false }, .USER);
            try std.testing.expectEqual(0, source.get_breadcrumb_elements(source.context).len);
            try std.testing.expectEqual(3, changes.count);
            try std.testing.expectEqual(@as(usize, 1), provider.calls);
        }
    };
}
