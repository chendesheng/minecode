// Port of `src/vs/editor/contrib/codeAction/browser/codeActionMenu.ts`.
const std = @import("std");
const types = @import("../common/types.zig");
const Kind = @import("../../../../base/common/hierarchicalKind.zig").HierarchicalKind;
const list = @import("../../../../platform/actionWidget/browser/actionList.zig");
const Groups = [_]struct { kind: Kind, title: []const u8 }{
    .{ .kind = types.CodeActionKind.QuickFix, .title = "Quick Fix" },
    .{ .kind = types.CodeActionKind.RefactorExtract, .title = "⚒ Extract" },
    .{ .kind = types.CodeActionKind.RefactorInline, .title = "⚒ Inline" },
    .{ .kind = types.CodeActionKind.RefactorRewrite, .title = "⚒ Rewrite" },
    .{ .kind = types.CodeActionKind.RefactorMove, .title = "⚒ Move" },
    .{ .kind = types.CodeActionKind.SurroundWith, .title = "□ Surround With" },
    .{ .kind = types.CodeActionKind.Source, .title = "◇ Source Action" },
    .{ .kind = Kind.Empty, .title = "More Actions..." },
};

pub fn toMenuItems(
    a: std.mem.Allocator,
    actions: []const types.CodeActionItem,
    headers: bool,
    keybinding_label: ?*const fn (context: ?*anyopaque, command_id: []const u8) ?[]const u8,
    keybinding_context: ?*anyopaque,
) ![]list.IActionListItem {
    var result: std.ArrayList(list.IActionListItem) = .empty;
    errdefer result.deinit(a);
    if (!headers) {
        for (actions, 0..) |item, index| try result.append(a, try row(a, item, index, false, keybinding_label, keybinding_context));
    } else {
        var groups: [Groups.len]std.ArrayList(usize) = @splat(.empty);
        defer for (&groups) |*items| items.deinit(a);
        for (actions, 0..) |item, index| {
            const kind = if (item.action.kind) |value| Kind.init(value) else Kind.None;
            for (Groups, 0..) |group, group_index| {
                if (group.kind.contains(kind)) {
                    try groups[group_index].append(a, index);
                    break;
                }
            }
        }
        for (Groups, &groups) |group, *items| {
            if (items.items.len == 0) continue;
            try result.append(a, .{ .kind = .Header, .label = group.title });
            for (items.items) |index| try result.append(a, try row(a, actions[index], index, true, keybinding_label, keybinding_context));
        }
    }
    return result.toOwnedSlice(a);
}

fn row(
    allocator: std.mem.Allocator,
    item: types.CodeActionItem,
    index: usize,
    headers: bool,
    keybinding_label: ?*const fn (context: ?*anyopaque, command_id: []const u8) ?[]const u8,
    keybinding_context: ?*anyopaque,
) !list.IActionListItem {
    var keybinding: []const u8 = "";
    if (item.action.command) |command| {
        if (keybinding_label) |resolve| keybinding = resolve(keybinding_context, command.id) orelse "";
    }
    const title = if (!headers) item.action.disabled orelse item.action.title else item.action.title;
    const label = if (item.action.is_ai) try std.fmt.allocPrint(allocator, "✦ {s}", .{title}) else title;
    return .{
        .kind = .Action,
        .item = index,
        .label = label,
        .disabled = item.action.disabled != null,
        .keybinding = keybinding,
        .can_preview = if (item.action.edit) |edit| edit.edits.len > 0 else false,
    };
}

test "codeActionMenu: rows include resolved keybinding labels" {
    const allocator = std.testing.allocator;
    const actions = [_]types.CodeActionItem{.{ .action = .{
        .title = "Fix all",
        .command = .{ .id = "test.fixAll", .title = "Fix all" },
    } }};
    const Resolver = struct {
        fn resolve(_: ?*anyopaque, command_id: []const u8) ?[]const u8 {
            return if (std.mem.eql(u8, command_id, "test.fixAll")) "Ctrl+K Ctrl+F" else null;
        }
    };
    const items = try toMenuItems(allocator, &actions, false, Resolver.resolve, null);
    defer allocator.free(items);
    try std.testing.expectEqual(@as(usize, 1), items.len);
    try std.testing.expectEqualStrings("Ctrl+K Ctrl+F", items[0].keybinding);

    const ai_actions = [_]types.CodeActionItem{.{ .action = .{ .title = "AI fix", .is_ai = true } }};
    const ai_items = try toMenuItems(allocator, &ai_actions, false, null, null);
    defer {
        allocator.free(@constCast(ai_items[0].label));
        allocator.free(ai_items);
    }
    try std.testing.expectEqualStrings("✦ AI fix", ai_items[0].label);

    const refactor_actions = [_]types.CodeActionItem{.{ .action = .{ .title = "Extract method", .kind = "refactor.extract" } }};
    const grouped = try toMenuItems(allocator, &refactor_actions, true, null, null);
    defer allocator.free(grouped);
    try std.testing.expectEqualStrings("⚒ Extract", grouped[0].label);
    try std.testing.expectEqualStrings("Extract method", grouped[1].label);
}
