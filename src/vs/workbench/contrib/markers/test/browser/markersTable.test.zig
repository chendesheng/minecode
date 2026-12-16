// Tests for the portable MarkersTable definitions/renderers in markersTable.zig.

const std = @import("std");
const ui = @import("ui");
const markers = @import("../../../../../platform/markers/common/markers.zig");
const MarkerService = @import("../../../../../platform/markers/common/markerService.zig").MarkerService;
const model_mod = @import("../../browser/markersModel.zig");
const filter_mod = @import("../../browser/markersFilterOptions.zig");
const table_mod = @import("../../browser/markersTable.zig");

test "markersTable: columns, delegate and rendered marker rows" {
    const allocator = std.testing.allocator;
    if (table_mod.markers_table_columns.len != 5) return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("Code", table_mod.markers_table_columns[1].label);
    try std.testing.expectEqualStrings("Message", table_mod.markers_table_columns[2].label);
    try std.testing.expectEqualStrings("File", table_mod.markers_table_columns[3].label);
    try std.testing.expectEqualStrings("Source", table_mod.markers_table_columns[4].label);
    try std.testing.expectEqual(table_mod.severity_template_id, table_mod.markers_table_columns[0].template_id);
    try std.testing.expectEqual(@as(usize, 1), table_mod.delegate().header_row_height);
    var delegate_dummy: u8 = 0;
    try std.testing.expectEqual(@as(f64, 1), table_mod.delegate().height(@ptrCast(&delegate_dummy)));

    var service = MarkerService.init(allocator);
    defer service.deinit();
    try service.changeOne("owner", .{ .scheme = "file", .path = "/repo/app.zig" }, &.{
        .{
            .severity = markers.MarkerSeverity.Error,
            .message = "broken thing",
            .source = "lint",
            .code = "no-broken",
            .start_line_number = 3,
            .start_column = 2,
        },
    }, null);
    var model = model_mod.MarkersModel.init(allocator);
    defer model.deinit();
    try model.refresh(&service);
    const marker = model.resourceMarkers()[0].markers.items[0];

    var keys = @import("../../../../../platform/contextkey/common/contextkey.zig").ContextKeyService.init(allocator);
    defer keys.deinit();
    const MarkersViewModel = @import("../../browser/markersTreeViewer.zig").MarkersViewModel;
    var vm = MarkersViewModel.init(allocator, try MarkersViewModel.bindViewMode(keys.interface()));
    defer vm.deinit();
    const marker_view = try vm.add(marker);
    marker_view.quick_fix_action.setQuickFixes(&.{"Fix"});
    var options = try filter_mod.FilterOptions.init(allocator, "", true, true, true);
    defer options.deinit();

    var table = try table_mod.MarkersTable.init(allocator, .{ .view_model = &vm });
    try table.reset(&options, model.resourceMarkers());
    try std.testing.expectEqual(@as(usize, 1), table.length());

    var ui_window = try ui.Window.init(allocator, .{ .cols = 80, .rows = 8 });
    defer ui_window.deinit();
    defer table.deinit();
    const parent = try ui_window.document().createElement(.div);
    ui_window.document().setRoot(parent);
    try table.render(ui_window.document(), parent, ui.Rect.fromFloats(0, 0, 80, 6), null);
    try ui_window.paintFrame();
    const header = try ui_window.grid().rowText(allocator, 0);
    defer allocator.free(header);
    try std.testing.expect(std.mem.indexOf(u8, header, "Code") != null);
    try std.testing.expect(std.mem.indexOf(u8, header, "Message") != null);
    try std.testing.expect(std.mem.indexOf(u8, header, "File") != null);
    try std.testing.expect(std.mem.indexOf(u8, header, "Source") != null);
    const row = try ui_window.grid().rowText(allocator, 1);
    defer allocator.free(row);
    try std.testing.expect(std.mem.indexOf(u8, row, "lint") != null);
    try std.testing.expect(std.mem.indexOf(u8, row, "broken thing") != null);
    try std.testing.expect(std.mem.indexOf(u8, row, "app.zig") != null);
    try std.testing.expect(std.mem.indexOf(u8, row, "3:2") != null);
    try std.testing.expect(std.mem.indexOf(u8, row, "💡") != null);

    const grid = ui_window.grid();
    const selected_cell = grid.index(1, 1);
    const before_selection = grid.bg[selected_cell];
    table.setSelection(0);
    try table.render(ui_window.document(), parent, ui.Rect.fromFloats(0, 0, 80, 6), null);
    try ui_window.paintFrame();
    try std.testing.expect(grid.bg[selected_cell] != before_selection);

    var narrowed = try filter_mod.FilterOptions.init(allocator, "broken", true, true, true);
    defer narrowed.deinit();
    try table.reset(&narrowed, model.resourceMarkers());
    try std.testing.expectEqual(@as(usize, 1), table.length());
}
