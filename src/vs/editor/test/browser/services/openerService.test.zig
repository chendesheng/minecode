// Port of src/vs/editor/test/browser/services/openerService.test.ts.
const std = @import("std");
const editor = @import("../../../browser/services/codeEditorService.zig");
const OpenerService = @import("../../../browser/services/openerService.zig").OpenerService;
const Command = @import("../../../common/languages.zig").Command;
const Range = @import("../../../common/core/range.zig").Range;

const Probe = struct {
    opens: usize = 0,
    calls: usize = 0,
    expected: ?Range = null,

    fn current(_: *anyopaque) ?editor.ICodeEditor {
        return null;
    }

    fn open(context: *anyopaque, request: editor.OpenCodeEditorOptions) !void {
        const self: *Probe = @ptrCast(@alignCast(context));
        try std.testing.expectEqualDeep(self.expected, request.selection_utf16);
        try std.testing.expect(request.resource.fragment == null);
        try std.testing.expectEqual(self.opens == 2, request.side_by_side);
        try std.testing.expectEqual(self.opens == 1, request.preserve_focus);
        self.opens += 1;
    }

    fn execute(context: *anyopaque, command: Command) !void {
        const self: *Probe = @ptrCast(@alignCast(context));
        try std.testing.expectEqualStrings("someid", command.id);
        switch (self.calls) {
            0, 3 => try std.testing.expect(command.arguments == null),
            1 => try std.testing.expectEqualStrings("123", command.arguments.?.array.items[0].string),
            2 => {
                const args = command.arguments.?.array.items;
                try std.testing.expectEqual(@as(i64, 12), args[0].integer);
                try std.testing.expect(args[1].bool);
            },
            else => return error.UnexpectedCommand,
        }
        self.calls += 1;
    }
};

test "OpenerService: selection fragments and explicit command arguments" {
    var probe = Probe{};
    const editors = editor.ICodeEditorService{ .context = &probe, .focused = Probe.current, .active = Probe.current, .open_code_editor = Probe.open };
    var service = OpenerService{
        .allocator = std.testing.allocator,
        .commands = .{ .context = &probe, .execute = Probe.execute },
        .editors = &editors,
        .resources = .{ .context = &probe },
    };
    const api = service.interface();
    try api.openUrl("another:///somepath", .{});
    probe.expected = .init(23, 1, 23, 1);
    try api.openUrl("file:///a#L23", .{ .editor_options = .{ .preserve_focus = true } });
    probe.expected = .init(23, 45, 26, 3);
    try api.openUrl("file:///a#23,45-L26,3", .{ .open_to_side = true });
    try std.testing.expectEqual(@as(usize, 3), probe.opens);
    try api.openUrl("command:someid", .{});
    try std.testing.expectEqual(@as(usize, 0), probe.calls);
    for ([_][]const u8{ "command:someid", "command:someid?%22123%22", "command:someid?%5B12%2Ctrue%5D", "command:someid?bad" }) |url| {
        try api.openUrl(url, .{ .allow_commands = true });
    }
    try std.testing.expectEqual(@as(usize, 4), probe.calls);
}
