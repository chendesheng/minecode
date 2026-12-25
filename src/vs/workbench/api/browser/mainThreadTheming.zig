// Port of `src/vs/workbench/api/browser/mainThreadTheming.ts`.
const std = @import("std");
const theme_service = @import("../../../platform/theme/common/themeService.zig");
const IThemeService = theme_service.IThemeService;

pub const MainThreadTheming = struct {
    pub const Host = struct {
        context: *anyopaque,
        on_color_theme_change: *const fn (*anyopaque, []const u8) anyerror!void,
    };

    theme_service: ?IThemeService,
    host: Host,
    listener: ?usize = null,

    pub fn init(service: ?IThemeService, host: Host) MainThreadTheming {
        return .{
            .theme_service = service,
            .host = host,
        };
    }

    pub fn attach(self: *MainThreadTheming) !void {
        if (self.theme_service) |service| {
            if (self.listener == null) {
                self.listener = try service.on_did_color_theme_change.listen(self, onThemeChanged);
            }
            try self.pushCurrentTheme();
        } else {
            try self.host.on_color_theme_change(self.host.context, "dark");
        }
    }

    pub fn deinit(self: *MainThreadTheming) void {
        if (self.listener) |id| {
            if (self.theme_service) |service| {
                service.on_did_color_theme_change.unlisten(id);
            }
            self.listener = null;
        }
    }

    fn onThemeChanged(_: void, self: *MainThreadTheming) !void {
        try self.pushCurrentTheme();
    }

    fn pushCurrentTheme(self: *MainThreadTheming) !void {
        const service = self.theme_service orelse return;
        const current = service.colorTheme();
        try self.host.on_color_theme_change(self.host.context, current.theme_type.toString());
    }
};
