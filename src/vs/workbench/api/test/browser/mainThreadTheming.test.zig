// Port tests for `src/vs/workbench/api/browser/mainThreadTheming.ts`.
const std = @import("std");
const MainThreadTheming = @import("../../browser/mainThreadTheming.zig").MainThreadTheming;
const theme_service = @import("../../../../platform/theme/common/themeService.zig");
const ColorScheme = @import("../../../../platform/theme/common/theme.zig").ColorScheme;
const Emitter = @import("../../../../base/common/event.zig").Emitter;

test "MainThreadTheming: pushes initial theme and color-theme updates" {
    const allocator = std.testing.allocator;

    const FakeTheme = struct {
        scheme: ColorScheme = .LIGHT,
        emitter: Emitter(void),

        const vtable: theme_service.IColorTheme.VTable = .{
            .getColor = getColor,
            .defines = defines,
            .getTokenStyleMetadata = getTokenStyleMetadata,
        };
        fn getColor(_: *anyopaque, _: theme_service.ColorIdentifier, _: bool) ?@import("../../../../base/common/color.zig").Color {
            return null;
        }
        fn defines(_: *anyopaque, _: theme_service.ColorIdentifier) bool {
            return false;
        }
        fn getTokenStyleMetadata(_: *anyopaque, _: []const u8, _: []const []const u8, _: []const u8) ?theme_service.ITokenStyle {
            return null;
        }

        fn getColorTheme(ctx: *anyopaque) theme_service.IColorTheme {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return theme_service.IColorTheme.init(self.scheme, "Fake", self, &vtable);
        }

        fn interface(self: *@This()) theme_service.IThemeService {
            return .{
                .context = self,
                .get_color_theme = getColorTheme,
                .on_did_color_theme_change = &self.emitter,
            };
        }
    };

    const Spy = struct {
        events: std.ArrayList([]const u8) = .empty,
        allocator: std.mem.Allocator,

        fn onChange(ctx: *anyopaque, scheme: []const u8) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            try self.events.append(self.allocator, scheme);
        }
    };

    var fake = FakeTheme{ .emitter = Emitter(void).init(allocator) };
    defer fake.emitter.deinit();
    var spy = Spy{ .allocator = allocator };
    defer spy.events.deinit(allocator);

    var actor = MainThreadTheming.init(fake.interface(), .{ .context = &spy, .on_color_theme_change = Spy.onChange });
    try actor.attach();
    try std.testing.expectEqual(@as(usize, 1), spy.events.items.len);
    try std.testing.expectEqualStrings("light", spy.events.items[0]);

    fake.scheme = .HIGH_CONTRAST_DARK;
    try fake.emitter.fire({});
    try std.testing.expectEqual(@as(usize, 2), spy.events.items.len);
    try std.testing.expectEqualStrings("hcDark", spy.events.items[1]);

    actor.deinit();
    fake.scheme = .DARK;
    try fake.emitter.fire({});
    try std.testing.expectEqual(@as(usize, 2), spy.events.items.len);
}
