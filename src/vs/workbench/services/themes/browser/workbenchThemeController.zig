// Terminal window lifecycle for the workbench theme service. Theme service
// creation/listeners, palette ownership, syntax theme lifetime and icon-theme
// updates live here; the concrete window supplies a narrow host surface for
// configuration, extension sources and native frame scheduling.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const dispatch = @import("../../../../base/common/windowDispatch.zig");
const theme_service_mod = @import("workbenchThemeService.zig");
const ThemeService = theme_service_mod.ThemeService;
const config = @import("../../../../platform/configuration/common/configuration.zig");
const IconPresentation = @import("iconPresentation.zig").IconPresentation;
const theme = @import("../../../../platform/theme/common/themeService.zig");
const syntax_theme_mod = @import("syntaxTheme.zig");
const SyntaxTheme = syntax_theme_mod.SyntaxTheme;
const theme_colors_mod = @import("../../../browser/themeColors.zig");
const ThemeColors = theme_colors_mod.ThemeColors;
const extensions_registry = @import("../../extensions/common/extensionsRegistry.zig");
const host_color_scheme_mod = @import("../common/hostColorSchemeService.zig");

/// Terminal host color scheme. The terminal has no portable OS color-scheme
/// API, so the default is dark; `COLORFGBG`-style detection is left to the
/// host application. High contrast is reported as false.
const ColorSchemeHost = struct {
    dark: bool = true,
    high_contrast: bool = false,

    fn isDark(context: *anyopaque) bool {
        return @as(*ColorSchemeHost, @ptrCast(@alignCast(context))).dark;
    }

    fn isHighContrast(context: *anyopaque) bool {
        return @as(*ColorSchemeHost, @ptrCast(@alignCast(context))).high_contrast;
    }

    fn interface(self: *ColorSchemeHost) host_color_scheme_mod.IHostColorSchemeService {
        return .{
            .context = self,
            .is_dark = isDark,
            .is_high_contrast = isHighContrast,
        };
    }
};

pub const Host = struct {
    context: *anyopaque,
    allocator: Allocator,
    worker_io: *const Io,
    async_io: *const Io,
    window_events: *dispatch.Queue,
    ensure_configuration: *const fn (*anyopaque) void,
    request_frame: *const fn (*anyopaque) void,
};

pub const Controller = struct {
    host: Host,
    configuration: *const config.IConfigurationService,
    extension_points: *extensions_registry.ExtensionsRegistry,
    language_catalog: *const ?*@import("../../language/common/languageCatalog.zig").WorkbenchLanguageCatalog,
    register_colors: *const fn (*@import("../../../../platform/theme/common/colorUtils.zig").ColorRegistry) anyerror!void,
    configuration_listener: ?@import("../../../../base/common/event.zig").SignalSubscription = null,
    icon_presentation: IconPresentation,
    theme_service: ?*ThemeService = null,
    api: theme.IThemeService = undefined,
    syntax_theme: SyntaxTheme = .{},
    syntax_theme_ready: bool = false,
    scheme_host: ColorSchemeHost = .{},
    theme_palette: ?*ThemeColors = null,
    on_did_change_colors: theme_colors_mod.ColorChanges,
    on_did_change_icons: theme_colors_mod.IconChanges,

    pub fn iconSource(self: *Controller) theme_colors_mod.IconSource {
        return .{ .palette = &self.theme_palette, .changes = &self.on_did_change_icons };
    }

    pub fn deinit(self: *Controller) void {
        if (self.configuration_listener) |listener| listener.dispose();
        self.configuration_listener = null;
        self.on_did_change_icons.deinit();
        self.on_did_change_colors.deinit();
        if (self.theme_palette) |palette| self.host.allocator.destroy(palette);
        self.theme_palette = null;
        if (self.syntax_theme_ready) syntax_theme_mod.deinit(&self.syntax_theme);
        self.syntax_theme_ready = false;
        if (self.theme_service) |service| service.deinit();
        self.theme_service = null;
    }

    /// IWorkbenchThemeService refines IThemeService under the same id.
    /// The native controller owns the instance and its scheme listeners.
    pub fn registerService(self: *Controller, services: *@import("../../../../platform/instantiation/common/serviceCollection.zig").ServiceCollection) !void {
        if (services.get(theme.theme_service_id) != null) return;
        self.api = (try self.ensureThemeService()).interface();
        _ = try services.set(theme.theme_service_id, &self.api);
    }

    pub fn ensureThemeService(self: *Controller) !*ThemeService {
        if (self.theme_service) |service| return service;
        const service = try ThemeService.createDefault(self.host.allocator, self.host.worker_io.*, null);
        errdefer service.deinit();
        try self.register_colors(service.colors);
        try service.registerExtensionPoints(self.extension_points);
        service.setFileIconThemeRegistry(self.extension_points.catalog);
        service.attachWindow(.{ .io = self.host.async_io.*, .window = self.host.window_events, .scheme = self.scheme_host.interface() });
        _ = try service.onDidColorThemeChange.listen(self, onColorThemeChanged);
        _ = try service.onDidFileIconThemeChange.listenSignal(self, onFileIconThemeChanged);
        _ = try service.onDidProductIconThemeChange.listenSignal(self, onProductIconThemeChanged);
        self.theme_service = service;
        errdefer self.theme_service = null;
        if (self.configuration.on_did_change_configuration) |changes| {
            self.configuration_listener = try changes.listenDisposable(self, onConfigurationChanged);
        }
        errdefer if (self.configuration_listener) |listener| {
            listener.dispose();
            self.configuration_listener = null;
        };
        if (self.language_catalog.*) |catalog| try service.attachLanguageCatalog(catalog);
        self.syncIconPresentation();
        return service;
    }

    pub fn registerThemeSources(self: *Controller, themes: []const extensions_registry.Theme) !void {
        try (try self.ensureThemeService()).registerThemeSources(themes);
    }

    pub fn applyThemeSettings(self: *Controller) void {
        self.host.ensure_configuration(self.host.context);
        const service = self.ensureThemeService() catch return;
        service.restoreColorTheme();
    }

    /// Ensures the configuration service (and its attached theme service)
    /// exists before a theme picker reads or writes theme settings.
    pub fn ensureThemesForPicker(self: *Controller) !*ThemeService {
        self.host.ensure_configuration(self.host.context);
        return self.ensureThemeService();
    }

    pub fn ensureThemesForPickerErased(context: *anyopaque) anyerror!*ThemeService {
        const self: *Controller = @ptrCast(@alignCast(context));
        return self.ensureThemesForPicker();
    }

    fn onFileIconThemeChanged(self: *Controller) !void {
        self.host.request_frame(self.host.context);
    }

    // Minecode chooses glyphs in place of the browser font fallback. A new
    // settings model invalidates the mode even without individual key changes.
    fn onConfigurationChanged(change: config.Change, self: *Controller) !void {
        if (change.keys.len != 0 or change.overrides.len != 0) {
            if (!config.affectsConfiguration(change, theme_service_mod.ThemeSettings.ICON_MODE)) return;
        }
        self.syncIconPresentation();
        self.publishIcons();
        self.host.request_frame(self.host.context);
    }

    fn syncIconPresentation(self: *Controller) void {
        const service = self.theme_service orelse return;
        const mode = self.configuration.getString(theme_service_mod.ThemeSettings.ICON_MODE) orelse "nerd";
        self.icon_presentation.product_theme = service.getProductIconTheme();
        self.icon_presentation.font_mode = if (std.mem.eql(u8, mode, "plain")) .plain else .nerd;
    }

    fn publishIcons(self: *Controller) void {
        self.on_did_change_icons.fire(if (self.theme_palette) |palette| palette.icons else null) catch {};
    }

    fn onProductIconThemeChanged(self: *Controller) !void {
        self.syncIconPresentation();
        self.publishIcons();
        self.host.request_frame(self.host.context);
    }

    fn onColorThemeChanged(_: void, self: *Controller) !void {
        const service = self.theme_service orelse return;
        self.refreshSyntaxTheme(true);
        self.syncIconPresentation();
        const palette = try self.host.allocator.create(ThemeColors);
        palette.* = ThemeColors.init(service.getActiveTheme());
        palette.icons = self.icon_presentation.interface();
        const previous = self.theme_palette;
        self.theme_palette = palette;
        self.on_did_change_colors.fire(palette) catch {};
        self.publishIcons();
        if (previous) |old| self.host.allocator.destroy(old);
        self.host.request_frame(self.host.context);
    }

    fn refreshSyntaxTheme(self: *Controller, loaded: bool) void {
        const service = self.theme_service orelse return;
        if (self.syntax_theme_ready) {
            syntax_theme_mod.deinit(&self.syntax_theme);
            self.syntax_theme_ready = false;
        }
        if (loaded and service.getActiveTheme().is_loaded) {
            if (self.syntax_theme.initFromColorThemeData(self.host.allocator, self.host.worker_io.*, service.getActiveTheme())) |_| {
                self.syntax_theme_ready = true;
            } else |_| {}
        }
        if (!self.syntax_theme_ready) {
            self.syntax_theme.init(self.host.allocator, self.host.worker_io.*) catch return;
            self.syntax_theme_ready = true;
        }
    }
};
