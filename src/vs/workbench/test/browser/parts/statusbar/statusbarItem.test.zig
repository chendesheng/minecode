// Port of the terminal-adapted cases from
// `src/vs/workbench/test/browser/parts/statusbar/statusbarItem.test.ts`.
//
// The upstream suite exercises DOM pointer, touch and managed-hover behavior.
// Those browser event/hover services have no terminal counterpart; this file
// covers the portable item state and the terminal label/truncation/paint
// adaptations instead.

const std = @import("std");
const ui = @import("ui");
const item_mod = @import("../../../../browser/parts/statusbar/statusbarItem.zig");
const StatusbarItem = item_mod.StatusbarItem;
const statusbar = @import("../../../../services/statusbar/browser/statusbar.zig");

test "StatusbarItem: update, glyphs, command and tooltip" {
    const allocator = std.testing.allocator;
    var doc = try ui.Document.init(allocator, .{ .cols = 30, .rows = 1 });
    defer doc.deinit();

    var item = StatusbarItem.init(.{
        .name = "Language",
        .text = "Zig",
        .tooltip = "Select Language Mode",
    });
    try std.testing.expectEqualStrings("Language", item.name());
    try std.testing.expectEqualStrings("Zig", item.text());
    try std.testing.expect(item.tooltip() != null);
    try std.testing.expect(!item.hasCommand());
    try std.testing.expect(item.leadingGlyph() == null);

    var args = std.json.Array.init(allocator);
    defer args.deinit();
    try args.append(.{ .string = "arg" });
    item.update(.{
        .name = "Language",
        .text = "Zig",
        .show_beak = true,
        .show_progress = .loading,
        .command = .{ .id = "test.command", .arguments = .{ .array = args } },
    });
    try std.testing.expectEqualStrings("\u{27F3}", item.leadingGlyph().?);
    try std.testing.expect(item.hasCommand());
    try std.testing.expectEqualStrings("test.command", item.command().?.id);
    try std.testing.expectEqualStrings("arg", item.command().?.arguments.?.array.items[0].string);

    const nodes = try item.build(&doc, .{ .max_width_cells = 12 }, .{});
    try std.testing.expectEqualStrings("Zig", nodes.text.textData());
    try std.testing.expect(nodes.label.style().display == .flex);
    try std.testing.expect(nodes.label.style().overflow == .hidden);
}

test "StatusbarItem: kind colors and progress/beak substitution" {
    const allocator = std.testing.allocator;
    var doc = try ui.Document.init(allocator, .{ .cols = 20, .rows = 1 });
    defer doc.deinit();

    const item = StatusbarItem.init(.{
        .name = "Warn",
        .text = "warning",
        .kind = .warning,
        .show_progress = .syncing,
    });
    const nodes = try item.build(&doc, .{}, .{ .hovered = true, .focused = true });
    try std.testing.expect(nodes.container.style().background != null);
    try std.testing.expect(nodes.label.style().underline == true);
    try std.testing.expectEqualStrings("\u{21BB}", item.leadingGlyph().?);
}

test "StatusbarItem: renders inline codicons in Nerd Font, plain and product-theme modes" {
    const icon_registry = @import("../../../../../platform/theme/common/iconRegistry.zig");
    const icon_presentation = @import("../../../../services/themes/browser/iconPresentation.zig");
    const product_theme_mod = @import("../../../../services/themes/browser/productIconThemeData.zig");

    const allocator = std.testing.allocator;
    var doc = try ui.Document.init(allocator, .{ .cols = 60, .rows = 1 });
    defer doc.deinit();

    var registry = icon_registry.IconRegistry.init(allocator);
    defer registry.deinit();
    try registry.seedCatalog();
    var presentation = icon_presentation.IconPresentation{ .registry = &registry, .font_mode = .nerd };

    var item = StatusbarItem.init(.{ .name = "SCM", .text = "$(repo) repo $(git-branch) main $(sync)" });
    item.setTheme(.{ .icons = presentation.interface() });

    const nerd_nodes = try item.build(&doc, .{}, .{});
    try std.testing.expectEqualStrings("\u{ea62} repo \u{ea68} main \u{ea77}", nerd_nodes.text.textData());

    // Pinned repo, lock, cloud-upload, loading, modifiers and escaped markers.
    item.update(.{ .name = "SCM", .text = "$(repo-pinned) $(lock) $(cloud-upload) $(loading~spin) $(sync~spin) \\$(sync)" });
    const more_nerd = try item.build(&doc, .{}, .{});
    try std.testing.expectEqualStrings("\u{eba0} \u{ea75} \u{eac3} \u{eb19} \u{ea77} $(sync)", more_nerd.text.textData());

    // Plain mode falls back to plain terminal glyphs and collapses empty unknown icons.
    presentation.font_mode = .plain;
    item.update(.{ .name = "SCM", .text = "$(repo) repo $(git-branch-conflicts) main! $(sync) $(unknown-icon) ok" });
    const plain_nodes = try item.build(&doc, .{}, .{});
    try std.testing.expectEqualStrings("\u{25a3} repo \u{2387}! main! \u{21bb} ok", plain_nodes.text.textData());

    // Product icon theme overrides take precedence over built-in Nerd Font artwork.
    var product_theme = product_theme_mod.ProductIconThemeData.init(allocator);
    defer product_theme.deinit();
    try product_theme.setIconDefinition("git-branch", .{ .font_character = "\\ec6f" });
    presentation.font_mode = .nerd;
    presentation.product_theme = &product_theme;
    item.update(.{ .name = "Branch", .text = "$(git-branch) main" });
    const themed_nodes = try item.build(&doc, .{}, .{});
    try std.testing.expectEqualStrings("\u{ec6f} main", themed_nodes.text.textData());
}

pub fn Tests(comptime Window: type, comptime factory: @import("../../../../browser/parts/editor/editorPane.zig").EditorViewFactory) type {
    return struct {
        const TestWindow = @import("../../workbenchTestServices.zig").TestWindow(Window, factory);

        test "StatusbarItem: switching commands forwards arguments once and reports failures without an editor" {
            const State = struct {
                hits: usize = 0,

                fn run(_: *anyopaque) !void {
                    return error.MissingArgument;
                }

                fn runWithArgument(ctx: *anyopaque, arg: @import("../../../../../platform/commands/common/commands.zig").CommandArgument) !void {
                    const self: *@This() = @ptrCast(@alignCast(ctx));
                    const args = arg.as(std.json.Value) orelse return error.InvalidArgument;
                    if (args.* != .array or args.array.items.len != 1) return error.InvalidArgument;
                    const value = args.array.items[0];
                    if (value != .string or !std.mem.eql(u8, "argument", value.string)) return error.InvalidArgument;
                    self.hits += 1;
                }
            };
            const allocator = std.testing.allocator;
            var args = std.json.Array.init(allocator);
            defer args.deinit();
            try args.append(.{ .string = "argument" });
            var state = State{};
            const window = try TestWindow.init(allocator, std.testing.io, &.{}, 100, 8);
            defer window.deinit();
            const wb = window.workbench;
            try std.testing.expect(wb.activeTab() == null);
            const id = "test.statusbar.argument";
            try wb.commands.registerCommand(.{ .id = id, .context = &state, .run = State.run, .run_with_argument = State.runWithArgument }, .{ .id = id, .title = "Status Command" }, .{});
            var entry = statusbar.StatusbarEntry{
                .name = "Test",
                .text = "CMD",
                .tooltip = "Test tooltip",
                .command = .{ .id = id, .arguments = .{ .array = args } },
            };
            const accessor = try wb.statusbar.addEntry(entry, id, .right, .{ .number = 50 });
            const part = &wb.statusbar.main_part;
            const notifications = &wb.notification_service.model.notifications;
            const initial = notifications.items.len;
            try std.testing.expect(try part.executeEntry(accessor.handle));
            entry.command = .{ .id = statusbar.toggle_tooltip_command_id };
            accessor.update(entry);
            try std.testing.expect(try part.executeEntry(accessor.handle));
            try std.testing.expectEqual(1, state.hits);
            try std.testing.expectEqual(initial, notifications.items.len);
            entry.command = .{ .id = id };
            accessor.update(entry);
            try std.testing.expect(try part.executeEntry(accessor.handle));
            try std.testing.expectEqual(initial + 1, notifications.items.len);
            try std.testing.expectEqual(@import("../../../../../base/common/severity.zig").Severity.Error, notifications.items[0].severity);
        }
    };
}
