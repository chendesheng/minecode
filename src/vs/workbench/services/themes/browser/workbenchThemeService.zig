// Port of the active-theme subset of
// `src/vs/workbench/services/themes/browser/workbenchThemeService.ts`.
//
// Terminal adaptations: color and file-icon theme extension points use
// native resource paths, and file icon definitions use terminal glyphs. The
// active color theme is persisted by id in the storage service.
//
// Async terminal adaptation: `prepareTheme` reads/parses a theme and its
// `include` chain on a worker Io; `applyPreparedTheme` swaps the active theme,
// persists the id and fires `onDidColorThemeChange` on the TUI thread. The
// synchronous `activate` path remains for startup and tests.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Emitter = @import("../../../../base/common/event.zig").Emitter;
const color_utils = @import("../../../../platform/theme/common/colorUtils.zig");
const theme_service = @import("../../../../platform/theme/common/themeService.zig");
const theme_mod = @import("../../../../platform/theme/common/theme.zig");
const storage_mod = @import("../../../../platform/storage/common/storage.zig");
const color_theme = @import("../common/colorThemeData.zig");
const theme_configuration = @import("../common/themeConfiguration.zig");
const configuration_mod = @import("../../../../platform/configuration/common/configuration.zig");
const scheme_service = @import("../common/hostColorSchemeService.zig");
const dispatch = @import("../../../../base/common/windowDispatch.zig");
const WindowQueue = dispatch.Queue;
const time_compat = @import("../../../../base/common/timeCompat.zig");

const FileIconThemeData = @import("fileIconThemeData.zig").FileIconThemeData;
const product_icon_theme_data = @import("productIconThemeData.zig");
const ProductIconThemeData = product_icon_theme_data.ProductIconThemeData;
const ConfigurationService = @import("../../configuration/browser/configurationService.zig").ConfigurationService;
const ExtensionRegistry = @import("../../extensions/common/extensionsRegistry.zig").Registry;
const extension_points = @import("../../extensions/common/extensionsRegistry.zig");
const Disposable = @import("../../../../base/common/lifecycle.zig").IDisposable;
const WorkbenchLanguageCatalog = @import("../../language/common/languageCatalog.zig").WorkbenchLanguageCatalog;
const ThemeColors = @import("../../../browser/themeColors.zig").ThemeColors;

const Value = configuration_mod.Value;

const ColorThemeData = color_theme.ColorThemeData;
const ResourceReader = color_theme.ResourceReader;
const IColorTheme = theme_service.IColorTheme;
const ColorScheme = theme_mod.ColorScheme;
const StorageService = storage_mod.StorageService;

pub const STORAGE_KEY = "workbench.theme.activeId";

/// Port of upstream `ThemeSettingTarget`: where a theme selection is written.
/// `auto` resolves to the workspace or user settings target that already
/// carries the setting; `null` (upstream `undefined`) applies the theme and
/// refreshes storage without touching settings; `preview` applies without
/// persisting anything.
pub const ThemeSettingTarget = enum { auto, user, workspace, preview };

pub const ThemeEntry = struct {
    label: []const u8,
    theme_type: ColorScheme,
    /// Extension/tree root for file-backed themes; null for the built-in
    /// empty fallback entries used by tests and the no-submodule path.
    root: ?[]const u8 = null,
    path: ?[]const u8 = null,
    /// Upstream `IThemeExtensionPoint.description` (usually absent).
    description: []const u8 = "",
    /// Owning extension identifier (`publisher.name`), used by the theme
    /// picker's "Manage Extension" action.
    extension_id: ?[]const u8 = null,
};

/// One selectable theme as the picker sees it. Mirrors the portable subset of
/// upstream `IWorkbenchTheme` (id/label/description/extension data).
pub const WorkbenchTheme = struct {
    id: []const u8,
    label: []const u8,
    description: []const u8 = "",
    theme_type: ColorScheme = .DARK,
    extension_id: ?[]const u8 = null,
};

/// Maps a contributed `uiTheme` to the ported color scheme enum.
pub fn colorSchemeForUiTheme(ui_theme: []const u8) ColorScheme {
    if (std.mem.eql(u8, ui_theme, "vs")) return .LIGHT;
    if (std.mem.eql(u8, ui_theme, "hc-black")) return .HIGH_CONTRAST_DARK;
    if (std.mem.eql(u8, ui_theme, "hc-light")) return .HIGH_CONTRAST_LIGHT;
    return .DARK;
}

/// Reads theme files and their `include` targets relative to an extension or
/// built-in theme root.
const FileResourceReader = struct {
    root: []const u8,
    io: Io,
    arena: std.heap.ArenaAllocator,

    fn read(context: *anyopaque, path: []const u8) anyerror![]const u8 {
        const self: *FileResourceReader = @ptrCast(@alignCast(context));
        const full_path = try std.fs.path.join(self.arena.allocator(), &.{ self.root, path });
        return std.Io.Dir.cwd().readFileAlloc(self.io, full_path, self.arena.allocator(), .unlimited);
    }

    fn interface(self: *FileResourceReader) ResourceReader {
        return .{ .context = self, .read = read };
    }
};

const ThemeLoadOutcome = union(enum) {
    theme: *ColorThemeData,
    err: anyerror,
};

/// One worker-thread color-theme load. The prepared theme is installed on the
/// TUI thread when the window receives its completion.
const ThemeLoadJob = struct {
    allocator: Allocator,
    io: Io,
    service: *ThemeService,
    future: Io.Future(ThemeLoadOutcome),
    completion: @import("../../../../base/common/windowDispatch.zig").Task,
    request: ThemeService.PrepareRequest,
};

fn runThemeLoadJob(job: *ThemeLoadJob) ThemeLoadOutcome {
    defer job.completion.post();
    const theme = dispatch.workerCall(job.io, ThemeService.prepareTheme, .{
        job.allocator, job.service.colors, &job.request, dispatch.backingIo(job.io),
    }) catch |err| return .{ .err = err };
    return .{ .theme = theme };
}

pub const ThemeService = struct {
    allocator: Allocator,
    io: Io,
    colors: *color_utils.ColorRegistry,
    owns_colors: bool = false,
    storage: ?*StorageService,
    themes: std.StringHashMap(ThemeEntry),
    theme_sources: std.heap.ArenaAllocator,
    source_overrides: std.StringHashMapUnmanaged(?OriginalTheme) = .empty,
    point_handlers: [2]Disposable = .{ .none, .none },
    base_file_icon_registry: ?*const ExtensionRegistry = null,
    live_file_icon_registry: ?*ExtensionRegistry = null,
    language_catalog: ?*WorkbenchLanguageCatalog = null,
    language_listener: ?@import("../../../../base/common/event.zig").SignalSubscription = null,
    active_id: []const u8,
    active: *ColorThemeData,
    onDidColorThemeChange: Emitter(void),
    current_file_icon_theme: FileIconThemeData = .{},
    file_icon_arena: std.heap.ArenaAllocator,
    loaded_file_icon_path: ?[]const u8 = null,
    loaded_file_icon_data: ?std.json.Value = null,
    onDidFileIconThemeChange: Emitter(FileIconThemeData),
    /// Selected product icon theme. The terminal has no custom icon-font
    /// renderer, so only the definition lookup (direct and inherited
    /// overrides) is observable; a host supplies definitions explicitly.
    current_product_icon_theme: ProductIconThemeData,
    onDidProductIconThemeChange: Emitter(void),
    file_icon_registry: ?*const ExtensionRegistry = null,
    configuration: ?*ConfigurationService = null,
    configuration_listener: ?usize = null,
    theme_runtime: ?Runtime = null,
    theme_job: ?*ThemeLoadJob = null,
    theme_candidates: [3]?[]u8 = .{ null, null, null },
    theme_candidate_index: usize = 0,

    const OriginalTheme = struct { id: []const u8, entry: ThemeEntry };

    pub const Runtime = struct {
        io: Io,
        window: *WindowQueue,
        scheme: scheme_service.IHostColorSchemeService,
    };

    pub fn attachWindow(self: *ThemeService, runtime: Runtime) void {
        self.theme_runtime = runtime;
    }

    /// Native workbench registry owns the default colors. Standalone users
    /// that already have a registry continue to use init with a borrowed one.
    pub fn createDefault(allocator: Allocator, io: Io, storage: ?*StorageService) !*ThemeService {
        const registry = try allocator.create(color_utils.ColorRegistry);
        registry.* = color_utils.ColorRegistry.init(allocator);
        errdefer {
            registry.deinit();
            allocator.destroy(registry);
        }
        // VS Code's baseColors.ts and editorColors.ts supply these even for
        // themes such as Light High Contrast that omit editor colors.
        _ = try registry.registerColor("foreground", .{
            .dark = .{ .string = "#CCCCCC" },
            .light = .{ .string = "#616161" },
            .hc_dark = .{ .string = "#FFFFFF" },
            .hc_light = .{ .string = "#292929" },
        }, null, "Overall foreground color", false);
        _ = try registry.registerColor("editor.background", .{
            .dark = .{ .string = "#1E1E1E" },
            .light = .{ .string = "#FFFFFF" },
            .hc_dark = .{ .string = "#000000" },
            .hc_light = .{ .string = "#FFFFFF" },
        }, null, "Editor background color", false);
        _ = try registry.registerColor("editor.foreground", .{
            .dark = .{ .string = "#BBBBBB" },
            .light = .{ .string = "#333333" },
            .hc_dark = .{ .string = "#FFFFFF" },
            .hc_light = .{ .string = "foreground" },
        }, null, "Editor foreground color", false);
        // listColors.ts leaves error labels uncolored in high contrast
        // unless the theme supplies its own color.
        _ = try registry.registerColor("list.errorForeground", .{
            .dark = .{ .string = "#F88070" },
            .light = .{ .string = "#B01011" },
        }, null, "Foreground color of list items containing errors.", false);
        // listColors.ts supplies the base color for settings row backgrounds.
        _ = try registry.registerColor("list.hoverBackground", .{
            .dark = .{ .string = "#2A2D2E" },
            .light = .{ .string = "#F0F0F0" },
            .hc_dark = .{ .color = .{ .r = 255, .g = 255, .b = 255, .a = 0.1 } },
            .hc_light = .{ .color = .{ .r = 15, .g = 74, .b = 133, .a = 0.1 } },
        }, null, "List/Tree background when hovering over items using the mouse.", false);
        const service = try init(allocator, io, registry, storage);
        service.owns_colors = true;
        return service;
    }

    pub fn init(allocator: Allocator, io: Io, colors: *color_utils.ColorRegistry, storage: ?*StorageService) !*ThemeService {
        const self = try allocator.create(ThemeService);
        errdefer allocator.destroy(self);
        const active = try ColorThemeData.createUnloadedTheme(allocator, colors, "vs-dark", &.{});
        self.* = .{
            .allocator = allocator,
            .io = io,
            .colors = colors,
            .storage = storage,
            .themes = std.StringHashMap(ThemeEntry).init(allocator),
            .theme_sources = .init(allocator),
            .active_id = try allocator.dupe(u8, "vs-dark"),
            .active = active,
            .onDidColorThemeChange = Emitter(void).init(allocator),
            .file_icon_arena = .init(allocator),
            .onDidFileIconThemeChange = .init(allocator),
            .current_product_icon_theme = ProductIconThemeData.init(allocator),
            .onDidProductIconThemeChange = .init(allocator),
        };
        try self.registerTheme("vs-dark", "Dark (Visual Studio)", .DARK);
        return self;
    }

    /// Restores the persisted active theme. Call after registering themes so
    /// the stored id can be resolved.
    pub fn restore(self: *ThemeService) !void {
        const storage = self.storage orelse return;
        const id = storage.get(STORAGE_KEY, .profile, null) orelse return;
        if (!self.themes.contains(id)) return;
        try self.applyThemeId(id);
    }

    pub fn deinit(self: *ThemeService) void {
        for (self.point_handlers) |handler| handler.dispose();
        if (self.language_listener) |listener| listener.dispose();
        self.cancelColorThemeLoad();
        self.active.deinit();
        self.themes.deinit();
        self.theme_sources.deinit();
        if (self.live_file_icon_registry) |catalog| {
            catalog.deinit();
            self.allocator.destroy(catalog);
        }
        self.allocator.free(self.active_id);
        self.detachConfiguration();
        self.file_icon_arena.deinit();
        self.onDidFileIconThemeChange.deinit();
        self.current_product_icon_theme.deinit();
        self.onDidProductIconThemeChange.deinit();
        self.onDidColorThemeChange.deinit();
        if (self.owns_colors) {
            self.colors.deinit();
            self.allocator.destroy(self.colors);
        }
        self.allocator.destroy(self);
    }

    pub fn getFileIconTheme(self: *const ThemeService) FileIconThemeData {
        return self.current_file_icon_theme;
    }

    pub fn getProductIconTheme(self: *const ThemeService) *const ProductIconThemeData {
        return &self.current_product_icon_theme;
    }

    /// Installs a product icon theme and announces the new definition set.
    /// The service takes ownership of `theme`.
    pub fn setProductIconTheme(self: *ThemeService, theme: ProductIconThemeData) !void {
        self.current_product_icon_theme.deinit();
        self.current_product_icon_theme = theme;
        try self.onDidProductIconThemeChange.fire({});
    }

    pub fn setFileIconThemeRegistry(self: *ThemeService, registry: ?*const ExtensionRegistry) void {
        self.base_file_icon_registry = registry;
        if (self.live_file_icon_registry) |live| {
            live.languages = if (self.language_catalog) |catalog| catalog.languageDefinitions() else if (registry) |catalog| catalog.languages else &.{};
            return;
        }
        if (self.file_icon_registry == registry) return;
        self.file_icon_registry = registry;
        self.restoreFileIconTheme();
    }

    pub fn attachLanguageCatalog(self: *ThemeService, catalog: *WorkbenchLanguageCatalog) !void {
        if (self.language_listener) |listener| listener.dispose();
        self.language_listener = null;
        self.language_catalog = catalog;
        self.language_listener = try catalog.on_did_change.listenSignal(self, onLanguagesChanged);
        try self.onLanguagesChanged();
    }

    fn onLanguagesChanged(self: *ThemeService) !void {
        const catalog = self.language_catalog orelse return;
        const definitions = catalog.languageDefinitions();
        if (self.live_file_icon_registry) |icons| icons.languages = definitions;
        self.current_file_icon_theme.language_definitions = definitions;
        try self.onDidFileIconThemeChange.fire(self.current_file_icon_theme);
    }

    pub fn setConfiguration(self: *ThemeService, configuration: *ConfigurationService) !void {
        if (self.configuration == configuration) return;
        const listener = try configuration.listenConfigurationChange(self, onConfigurationChanged);
        self.detachConfiguration();
        self.configuration = configuration;
        self.configuration_listener = listener;
        self.restoreFileIconTheme();
    }

    pub fn detachConfiguration(self: *ThemeService) void {
        self.cancelColorThemeLoad();
        if (self.configuration_listener) |listener| self.configuration.?.unlistenConfigurationChange(listener);
        self.configuration_listener = null;
        self.configuration = null;
    }

    // Upstream installConfigurationListener: settings selection restores the
    // color theme; customization changes update the current theme directly.
    fn onConfigurationChanged(change: configuration_mod.Change, self: *ThemeService) !void {
        var color_selection_changed = false;
        for ([_][]const u8{
            ThemeSettings.COLOR_THEME,
            ThemeSettings.PREFERRED_DARK_THEME,
            ThemeSettings.PREFERRED_LIGHT_THEME,
            ThemeSettings.PREFERRED_HC_DARK_THEME,
            ThemeSettings.PREFERRED_HC_LIGHT_THEME,
            ThemeSettings.DETECT_COLOR_SCHEME,
            ThemeSettings.DETECT_HC,
            ThemeSettings.SYSTEM_COLOR_THEME,
        }) |key| {
            if (configuration_mod.affectsConfiguration(change, key)) {
                color_selection_changed = true;
                break;
            }
        }
        // Upstream returns early when the configured theme already is the
        // current theme data. This also prevents a redundant reload directly
        // after the picker writes the selection.
        if (color_selection_changed and !self.configuredThemeMatchesActive()) self.restoreColorThemeAsync();
        if (configuration_mod.affectsConfiguration(change, ThemeSettings.FILE_ICON_THEME) and !self.configuredFileIconThemeMatchesActive()) self.restoreFileIconTheme();
        const config = self.configuration orelse return;
        var changed = false;
        if (configuration_mod.affectsConfiguration(change, ThemeSettings.COLOR_CUSTOMIZATIONS)) {
            try self.applyColorCustomizations(self.allocator, config.getValue(ThemeSettings.COLOR_CUSTOMIZATIONS, .{}));
            changed = true;
        }
        if (configuration_mod.affectsConfiguration(change, ThemeSettings.TOKEN_COLOR_CUSTOMIZATIONS)) {
            try self.applyTokenColorCustomizations(config.getValue(ThemeSettings.TOKEN_COLOR_CUSTOMIZATIONS, .{}));
            changed = true;
        }
        if (configuration_mod.affectsConfiguration(change, ThemeSettings.SEMANTIC_TOKEN_COLOR_CUSTOMIZATIONS)) {
            try self.applySemanticTokenColorCustomizations(self.allocator, config.getValue(ThemeSettings.SEMANTIC_TOKEN_COLOR_CUSTOMIZATIONS, .{}));
            changed = true;
        }
        if (changed) {
            self.updateFileIconColors();
            try self.onDidColorThemeChange.fire({});
        }
    }

    fn resolveFileIconThemeEntry(catalog: ?*const ExtensionRegistry, id: ?[]const u8) ?extension_points.IconTheme {
        const selected = id orelse return null;
        const available = catalog orelse return null;
        var index = available.icon_themes.len;
        while (index > 0) {
            index -= 1;
            const theme = available.icon_themes[index];
            if (std.mem.eql(u8, selected, theme.id)) return theme;
        }
        return null;
    }

    fn restoreFileIconTheme(self: *ThemeService) void {
        var id: ?[]const u8 = ThemeSettingDefaults.FILE_ICON_THEME;
        if (self.configuration) |config| {
            if (config.getValue(ThemeSettings.FILE_ICON_THEME, .{})) |value| {
                switch (value.*) {
                    .null => id = null,
                    .string => id = value.string,
                    else => {},
                }
            }
        }
        self.installFileIconTheme(id, true);
    }

    /// Installs a file icon theme. `fallback_to_default` mirrors the upstream
    /// restore fallback (an unknown configured id keeps the default theme);
    /// selection passes false so an unknown id disables the icons.
    fn installFileIconTheme(self: *ThemeService, requested: ?[]const u8, fallback_to_default: bool) void {
        const previous = self.current_file_icon_theme;
        var previous_arena: ?std.heap.ArenaAllocator = null;
        defer if (previous_arena) |*arena| arena.deinit();

        var data: FileIconThemeData = if (requested == null) .{ .disabled = true } else .{};
        if (requested) |id| {
            var entry = resolveFileIconThemeEntry(self.file_icon_registry, id);
            if (entry == null and fallback_to_default) entry = resolveFileIconThemeEntry(self.file_icon_registry, ThemeSettingDefaults.FILE_ICON_THEME);
            if (entry) |theme| {
                const theme_data: ?std.json.Value = if (theme.data) |inline_data|
                    inline_data
                else if (theme.path.len == 0)
                    null
                else blk: {
                    const full_path = std.fs.path.join(self.allocator, &.{ theme.root, theme.path }) catch break :blk null;
                    defer self.allocator.free(full_path);
                    if (previous.catalog == self.file_icon_registry and self.loaded_file_icon_path != null and std.mem.eql(u8, self.loaded_file_icon_path.?, full_path)) {
                        break :blk self.loaded_file_icon_data;
                    }
                    var next_arena = std.heap.ArenaAllocator.init(self.allocator);
                    const loaded = extension_points.loadIconThemeData(next_arena.allocator(), self.io, theme);
                    const path_copy = next_arena.allocator().dupe(u8, full_path) catch null;
                    previous_arena = self.file_icon_arena;
                    self.file_icon_arena = next_arena;
                    self.loaded_file_icon_path = path_copy;
                    self.loaded_file_icon_data = loaded;
                    break :blk loaded;
                };
                data = .{
                    .catalog = self.file_icon_registry,
                    .settings_id = theme.id,
                    .theme = theme_data,
                    .variant = previous.variant,
                    .foreground = previous.foreground,
                };
            }
        }
        if (self.language_catalog) |catalog| data.language_definitions = catalog.languageDefinitions();
        self.current_file_icon_theme = data;
        self.updateFileIconColors();
        if (previous.catalog != data.catalog or previous.disabled != data.disabled or !std.mem.eql(u8, previous.settings_id orelse "", data.settings_id orelse "")) {
            self.onDidFileIconThemeChange.fire(self.current_file_icon_theme) catch {};
        }
    }

    /// Browser CSS selects scheme variants and inherits foreground from the
    /// active color theme. The terminal resolves those values to cell colors.
    pub fn updateFileIconColors(self: *ThemeService) void {
        self.current_file_icon_theme.variant = switch (self.active.theme_type) {
            .LIGHT => "light",
            .HIGH_CONTRAST_LIGHT => "highContrastLight",
            .HIGH_CONTRAST_DARK => "highContrast",
            .DARK => "",
        };
        self.current_file_icon_theme.foreground = ThemeColors.init(self.active).color("foreground", .{ 204, 204, 204 });
    }

    pub fn registerTheme(self: *ThemeService, id: []const u8, label: []const u8, theme_type: ColorScheme) !void {
        try self.themes.put(id, .{ .label = label, .theme_type = theme_type });
    }

    /// Registers a file-backed theme keyed by its `settings_id` (the value
    /// `workbench.colorTheme` stores). Later registrations win, so the TUI
    /// scan roots can override profile and built-in themes with the same id.
    pub fn registerThemeFile(
        self: *ThemeService,
        settings_id: []const u8,
        label: []const u8,
        theme_type: ColorScheme,
        root: []const u8,
        path: []const u8,
        description: []const u8,
        extension_id: ?[]const u8,
    ) !void {
        try self.themes.put(settings_id, .{
            .label = label,
            .theme_type = theme_type,
            .root = root,
            .path = path,
            .description = description,
            .extension_id = extension_id,
        });
    }

    pub fn getActiveTheme(self: *ThemeService) *ColorThemeData {
        return self.active;
    }

    pub fn getColorTheme(self: *ThemeService) IColorTheme {
        return self.active.interface();
    }

    pub fn interface(self: *ThemeService) theme_service.IThemeService {
        return .{ .context = self, .get_color_theme = getColorThemeContext, .on_did_color_theme_change = &self.onDidColorThemeChange };
    }

    fn getColorThemeContext(context: *anyopaque) IColorTheme {
        const self: *ThemeService = @ptrCast(@alignCast(context));
        return self.active.interface();
    }

    pub fn getActiveThemeId(self: *const ThemeService) []const u8 {
        return self.active_id;
    }

    /// Resolves a `workbench.colorTheme` value (legacy ids migrated) to a
    /// registered entry key. Falls back to matching the contributed label,
    /// which is what extensions without an explicit `id` store.
    pub fn findThemeSettingsId(self: *const ThemeService, value: []const u8) ?[]const u8 {
        const migrated = migrateThemeSettingsId(value);
        if (self.themes.contains(migrated)) return migrated;
        var iterator = self.themes.iterator();
        while (iterator.next()) |entry| {
            if (std.mem.eql(u8, entry.value_ptr.label, migrated)) return entry.key_ptr.*;
        }
        return null;
    }

    /// Loads a registered theme (including its `include` chain) without
    /// installing it. A missing/broken file leaves the previous theme active
    /// because the caller swaps only after this succeeds.
    fn loadRegisteredTheme(self: *ThemeService, id: []const u8) !*ColorThemeData {
        const entry = self.themes.get(id) orelse return error.UnknownTheme;
        const theme = try ColorThemeData.createUnloadedTheme(self.allocator, self.colors, id, &.{});
        errdefer theme.deinit();
        theme.theme_type = entry.theme_type;
        theme.label = try theme.arena.allocator().dupe(u8, entry.label);
        if (entry.path) |location| {
            theme.location = try theme.arena.allocator().dupe(u8, location);
            const root = entry.root orelse return error.MissingThemeRoot;
            var reader = FileResourceReader{
                .root = root,
                .io = if (self.theme_runtime) |runtime| dispatch.backingIo(runtime.io) else self.io,
                .arena = std.heap.ArenaAllocator.init(self.allocator),
            };
            defer reader.arena.deinit();
            try theme.ensureLoaded(reader.interface());
        }
        return theme;
    }

    /// Swaps the active theme. `persist` mirrors upstream's
    /// `settingsTarget !== 'preview'` storage write.
    fn swapActiveTheme(self: *ThemeService, id: []const u8, theme: *ColorThemeData, persist: bool) !void {
        const id_copy = try self.allocator.dupe(u8, id);
        self.allocator.free(self.active_id);
        self.active_id = id_copy;
        self.active.deinit();
        self.active = theme;
        if (persist) {
            if (self.storage) |service| {
                service.store(STORAGE_KEY, .{ .string = id }, .profile, .user) catch {};
            }
        }
    }

    /// Loads and applies a registered theme. A missing/broken file leaves the
    /// previous theme active.
    pub fn activate(self: *ThemeService, id: []const u8) !void {
        const theme = try self.loadRegisteredTheme(id);
        self.swapActiveTheme(id, theme, true) catch |err| {
            theme.deinit();
            return err;
        };
        self.updateFileIconColors();
        try self.onDidColorThemeChange.fire({});
    }

    /// Port of upstream `IWorkbenchThemeService.setColorTheme` for the
    /// installed catalog. `id` is the contributed settings id (the value
    /// `workbench.colorTheme` stores); legacy ids and labels are resolved.
    /// Unknown ids are ignored, as upstream returns `null`.
    pub fn setColorTheme(self: *ThemeService, id: []const u8, target: ?ThemeSettingTarget) !void {
        const resolved = self.findThemeSettingsId(id) orelse return;
        const preview = target != null and target.? == .preview;
        // A picker selection is authoritative: drop a configuration-driven
        // worker load that was queued before it.
        self.cancelColorThemeLoad();
        if (!self.active.is_loaded or !std.mem.eql(u8, resolved, self.active_id)) {
            const theme = try self.loadRegisteredTheme(resolved);
            self.swapActiveTheme(resolved, theme, !preview) catch |err| {
                theme.deinit();
                return err;
            };
            self.applyConfiguredCustomizations();
            self.updateFileIconColors();
            self.onDidColorThemeChange.fire({}) catch {};
        } else if (!preview) {
            // Upstream fast path: same loaded theme, refresh storage only.
            if (self.storage) |service| service.store(STORAGE_KEY, .{ .string = resolved }, .profile, .user) catch {};
        }
        if (preview or target == null) return;
        if (self.writtenThemeSettings()) |settings| try settings.setColorTheme(resolved, target);
    }

    /// Port of upstream `IWorkbenchThemeService.setFileIconTheme`. Unknown and
    /// empty ids select the "None" theme (icons disabled); `preview` applies
    /// without writing the setting.
    pub fn setFileIconTheme(self: *ThemeService, id: ?[]const u8, target: ?ThemeSettingTarget) !void {
        const resolved: ?[]const u8 = if (id) |value| blk: {
            if (value.len == 0 or resolveFileIconThemeEntry(self.file_icon_registry, value) == null) break :blk null;
            break :blk value;
        } else null;
        const preview = target != null and target.? == .preview;
        if (!self.fileIconThemeMatches(resolved)) self.installFileIconTheme(resolved, false);
        if (preview or target == null) return;
        if (self.writtenThemeSettings()) |settings| try settings.setFileIconTheme(resolved, target);
    }

    /// Port of upstream `IWorkbenchThemeService.setProductIconTheme` for the
    /// terminal's single Default theme. Contributed product icon themes are
    /// not loaded because the terminal cannot load their icon fonts.
    pub fn setProductIconThemeId(self: *ThemeService, id: ?[]const u8, target: ?ThemeSettingTarget) !void {
        if (id != null and id.?.len > 0) return;
        const preview = target != null and target.? == .preview;
        if (!std.mem.eql(u8, self.current_product_icon_theme.id, product_icon_theme_data.DEFAULT_PRODUCT_ICON_THEME_ID)) {
            try self.setProductIconTheme(ProductIconThemeData.init(self.allocator));
        }
        if (preview or target == null) return;
        if (self.writtenThemeSettings()) |settings| try settings.setProductIconTheme(ThemeSettingDefaults.PRODUCT_ICON_THEME, target);
    }

    /// Port of upstream `IWorkbenchThemeService.getColorThemes` for the
    /// installed catalog. Entries and their strings are owned by `allocator`.
    ///
    /// Terminal adaptation: the path-less registrations are fallback themes
    /// (for example the `vs-dark` entry installed before the built-in catalog
    /// is available). They are only selectable when no file-backed theme is
    /// registered, so the normal picker matches the upstream list.
    pub fn getColorThemes(self: *const ThemeService, allocator: Allocator) ![]const WorkbenchTheme {
        var has_file_backed = false;
        var probe = self.themes.iterator();
        while (probe.next()) |entry| {
            if (entry.value_ptr.path != null) {
                has_file_backed = true;
                break;
            }
        }
        var themes: std.ArrayList(WorkbenchTheme) = .empty;
        errdefer {
            for (themes.items) |theme| freeWorkbenchTheme(allocator, theme);
            themes.deinit(allocator);
        }
        var iterator = self.themes.iterator();
        while (iterator.next()) |entry| {
            const value = entry.value_ptr.*;
            if (has_file_backed and value.path == null) continue;
            try themes.append(allocator, .{
                .id = try allocator.dupe(u8, entry.key_ptr.*),
                .label = try allocator.dupe(u8, value.label),
                .description = try allocator.dupe(u8, value.description),
                .theme_type = value.theme_type,
                .extension_id = if (value.extension_id) |extension_id| try allocator.dupe(u8, extension_id) else null,
            });
        }
        return themes.toOwnedSlice(allocator);
    }

    /// Port of upstream `IWorkbenchThemeService.getFileIconThemes`. Later
    /// registrations win for duplicate ids, matching the restore lookup.
    pub fn getFileIconThemes(self: *const ThemeService, allocator: Allocator) ![]const WorkbenchTheme {
        const catalog = self.file_icon_registry orelse return &.{};
        var last_indices = std.StringHashMap(usize).init(allocator);
        defer last_indices.deinit();
        for (catalog.icon_themes, 0..) |theme, index| try last_indices.put(theme.id, index);
        var themes: std.ArrayList(WorkbenchTheme) = .empty;
        errdefer {
            for (themes.items) |theme| freeWorkbenchTheme(allocator, theme);
            themes.deinit(allocator);
        }
        for (catalog.icon_themes, 0..) |theme, index| {
            if (last_indices.get(theme.id).? != index) continue;
            try themes.append(allocator, .{
                .id = try allocator.dupe(u8, theme.id),
                .label = try allocator.dupe(u8, theme.label),
                .description = try allocator.dupe(u8, theme.description),
                .extension_id = if (theme.extension_id) |extension_id| try allocator.dupe(u8, extension_id) else null,
            });
        }
        return themes.toOwnedSlice(allocator);
    }

    /// The terminal cannot load custom icon fonts, so no product icon theme is
    /// contributed: the picker only offers the Default theme.
    pub fn getProductIconThemes(self: *const ThemeService, allocator: Allocator) ![]const WorkbenchTheme {
        _ = self;
        _ = allocator;
        return &.{};
    }

    /// Port of upstream `IWorkbenchThemeService.getPreferredColorScheme`.
    pub fn getPreferredColorScheme(self: *ThemeService) ?ColorScheme {
        const settings = self.themeSettings() orelse return null;
        return settings.getPreferredColorScheme();
    }

    fn freeWorkbenchTheme(allocator: Allocator, theme: WorkbenchTheme) void {
        allocator.free(theme.id);
        allocator.free(theme.label);
        allocator.free(theme.description);
        if (theme.extension_id) |extension_id| allocator.free(extension_id);
    }

    /// The configuration-backed theme settings. Requires both the attached
    /// configuration service and the window color-scheme host.
    fn themeSettings(self: *ThemeService) ?theme_configuration.ThemeConfiguration {
        const config = self.configuration orelse return null;
        const runtime = self.theme_runtime orelse return null;
        return theme_configuration.ThemeConfiguration.init(config.interface(), runtime.scheme);
    }

    fn writtenThemeSettings(self: *ThemeService) ?theme_configuration.ThemeConfiguration {
        var settings = self.themeSettings() orelse return null;
        settings.writer = .{ .context = self.configuration.?, .write = writeThemeSetting };
        return settings;
    }

    /// Terminal adaptation for nullable theme settings: write a literal JSON
    /// `null` (`workbench.iconTheme: null` disables file icons) instead of
    /// removing the property.
    fn writeThemeSetting(context: *anyopaque, key: []const u8, value: Value, target: ThemeSettingTarget) anyerror!void {
        const config: *ConfigurationService = @ptrCast(@alignCast(context));
        const concrete: configuration_mod.ConfigurationTarget = switch (target) {
            .user => .USER,
            .workspace => .WORKSPACE,
            .auto, .preview => return error.UnsupportedConfigurationTarget,
        };
        try config.updateValuePreservingNull(key, value, concrete);
    }

    /// True when the configured preferred theme already is the loaded active
    /// theme. Upstream returns early without reloading in this case; matching
    /// it also avoids a second load/event right after the picker writes the
    /// selection.
    fn configuredThemeMatchesActive(self: *ThemeService) bool {
        if (!self.active.is_loaded) return false;
        const settings = self.themeSettings() orelse return false;
        const value = settings.getColorTheme() orelse return false;
        const id = self.findThemeSettingsId(value) orelse return false;
        return std.mem.eql(u8, id, self.active_id);
    }

    /// True when the configured file icon theme already is installed.
    fn configuredFileIconThemeMatchesActive(self: *ThemeService) bool {
        var id: ?[]const u8 = ThemeSettingDefaults.FILE_ICON_THEME;
        if (self.configuration) |config| {
            if (config.getValue(ThemeSettings.FILE_ICON_THEME, .{})) |value| {
                switch (value.*) {
                    .null => id = null,
                    .string => id = value.string,
                    else => {},
                }
            }
        }
        if (id) |value| {
            if (resolveFileIconThemeEntry(self.file_icon_registry, value) == null) {
                if (resolveFileIconThemeEntry(self.file_icon_registry, ThemeSettingDefaults.FILE_ICON_THEME) == null) return false;
                id = ThemeSettingDefaults.FILE_ICON_THEME;
            }
        }
        return self.fileIconThemeMatches(id);
    }

    fn fileIconThemeMatches(self: *const ThemeService, id: ?[]const u8) bool {
        if (id) |value| {
            if (self.current_file_icon_theme.disabled) return false;
            const settings_id = self.current_file_icon_theme.settings_id orelse return false;
            return std.mem.eql(u8, settings_id, value);
        }
        return self.current_file_icon_theme.disabled;
    }

    /// Copied registration data for a worker-thread theme load. The request
    /// owns its strings and can outlive the caller's stack frame.
    pub const PrepareRequest = struct {
        allocator: Allocator,
        id: []u8,
        label: []u8,
        theme_type: ColorScheme,
        root: ?[]u8,
        path: ?[]u8,

        pub fn init(self: *ThemeService, id: []const u8, allocator: Allocator) !PrepareRequest {
            const entry = self.themes.get(id) orelse return error.UnknownTheme;
            const id_copy = try allocator.dupe(u8, id);
            errdefer allocator.free(id_copy);
            const label_copy = try allocator.dupe(u8, entry.label);
            errdefer allocator.free(label_copy);
            const root_copy = if (entry.root) |root| try allocator.dupe(u8, root) else null;
            errdefer if (root_copy) |root| allocator.free(root);
            const path_copy = if (entry.path) |path| try allocator.dupe(u8, path) else null;
            return .{
                .allocator = allocator,
                .id = id_copy,
                .label = label_copy,
                .theme_type = entry.theme_type,
                .root = root_copy,
                .path = path_copy,
            };
        }

        pub fn deinit(self: *PrepareRequest) void {
            if (self.path) |path| self.allocator.free(path);
            if (self.root) |root| self.allocator.free(root);
            self.allocator.free(self.label);
            self.allocator.free(self.id);
            self.* = undefined;
        }
    };

    /// Loads a theme (including its `include` chain) on the supplied Io. This
    /// mirrors upstream's asynchronous theme-data creation: parsing and file
    /// reads happen off the TUI thread, while `applyPreparedTheme` swaps the
    /// active theme and fires `onDidColorThemeChange` on the event loop.
    pub fn prepareTheme(
        allocator: Allocator,
        colors: *color_utils.ColorRegistry,
        request: *const PrepareRequest,
        io: Io,
    ) !*ColorThemeData {
        const theme = try ColorThemeData.createUnloadedTheme(allocator, colors, request.id, &.{});
        errdefer theme.deinit();
        theme.theme_type = request.theme_type;
        theme.label = try theme.arena.allocator().dupe(u8, request.label);
        if (request.path) |location| {
            theme.location = try theme.arena.allocator().dupe(u8, location);
            const root = request.root orelse return error.MissingThemeRoot;
            var reader = FileResourceReader{
                .root = root,
                .io = io,
                .arena = std.heap.ArenaAllocator.init(allocator),
            };
            defer reader.arena.deinit();
            try theme.ensureLoaded(reader.interface());
        }
        return theme;
    }

    /// Installs a theme produced by `prepareTheme` on the TUI thread. Only the
    /// id allocation can fail; once the active theme is swapped, storage and
    /// the change event are non-fatal (like upstream's fire-and-forget event).
    pub fn applyPreparedTheme(self: *ThemeService, id: []const u8, theme: *ColorThemeData) !void {
        try self.installPreparedTheme(id, theme);
        self.updateFileIconColors();
        self.onDidColorThemeChange.fire({}) catch {};
    }

    fn installPreparedTheme(self: *ThemeService, id: []const u8, theme: *ColorThemeData) !void {
        return self.swapActiveTheme(id, theme, true);
    }

    pub fn registerThemeSources(self: *ThemeService, themes: []const @import("../../extensions/common/extensionsRegistry.zig").Theme) !void {
        const a = self.theme_sources.allocator();
        for (themes) |theme| {
            const id = try a.dupe(u8, theme.settings_id);
            if (!self.source_overrides.contains(id)) {
                const original = if (self.themes.getEntry(id)) |entry| OriginalTheme{ .id = entry.key_ptr.*, .entry = entry.value_ptr.* } else null;
                try self.source_overrides.put(a, id, original);
            }
            try self.registerThemeFile(
                id,
                try a.dupe(u8, theme.label),
                colorSchemeForUiTheme(theme.ui_theme),
                try a.dupe(u8, theme.root),
                try a.dupe(u8, theme.path),
                try a.dupe(u8, theme.description),
                if (theme.extension_id) |extension_id| try a.dupe(u8, extension_id) else null,
            );
        }
    }

    pub fn registerExtensionPoints(self: *ThemeService, points: *extension_points.ExtensionsRegistry) !void {
        const color = try points.registerExtensionPoint("themes");
        self.point_handlers[0] = try color.setHandler(.{ .context = self, .handle = acceptColorThemes });
        const icons = try points.registerExtensionPoint("iconThemes");
        self.point_handlers[1] = try icons.setHandler(.{ .context = self, .handle = acceptFileIconThemes });
    }

    fn acceptColorThemes(context: *anyopaque, users: []const extension_points.ExtensionPointUser, delta: extension_points.ExtensionPointUserDelta) !void {
        const self: *ThemeService = @ptrCast(@alignCast(context));
        if (delta.added.len == 0 and delta.removed.len == 0) return;
        var scratch = std.heap.ArenaAllocator.init(self.allocator);
        defer scratch.deinit();
        const a = scratch.allocator();
        var themes: std.ArrayList(extension_points.Theme) = .empty;
        for (users) |user| {
            if (self.base_file_icon_registry) |catalog| {
                if (catalog.hasWorkspaceExtension(user.description.identifier)) continue;
            }
            try themes.appendSlice(a, try extension_points.collectThemes(a, self.io, user.description.location, user.description.identifier, user.value));
        }
        if (self.base_file_icon_registry) |catalog| {
            for (catalog.themes) |theme| {
                const extension = catalog.extensionForRoot(theme.root) orelse continue;
                if (extension.is_workspace) try themes.append(a, theme);
            }
        }
        // Restore the non-extension registrations, including the fallback,
        // before replacing the extension's theme registry.
        var iterator = self.source_overrides.iterator();
        while (iterator.next()) |entry| {
            _ = self.themes.remove(entry.key_ptr.*);
            if (entry.value_ptr.*) |original| try self.themes.put(original.id, original.entry);
        }
        self.source_overrides = .empty;
        _ = self.theme_sources.reset(.free_all);
        try self.registerThemeSources(themes.items);
        if (self.configuredThemeValues() != null) self.restoreColorThemeAsync() else if (!self.themes.contains(self.active_id)) try self.activate("vs-dark");
    }

    fn acceptFileIconThemes(context: *anyopaque, users: []const extension_points.ExtensionPointUser, delta: extension_points.ExtensionPointUserDelta) !void {
        const self: *ThemeService = @ptrCast(@alignCast(context));
        if (delta.added.len == 0 and delta.removed.len == 0) return;
        const next = try self.allocator.create(ExtensionRegistry);
        errdefer self.allocator.destroy(next);
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        errdefer arena.deinit();
        const a = arena.allocator();
        var themes: std.ArrayList(extension_points.IconTheme) = .empty;
        for (users) |user| {
            if (self.base_file_icon_registry) |catalog| {
                if (catalog.hasWorkspaceExtension(user.description.identifier)) continue;
            }
            try themes.appendSlice(a, try extension_points.collectIconThemes(a, self.io, user.description.location, user.description.identifier, user.value));
        }
        if (self.base_file_icon_registry) |catalog| {
            for (catalog.icon_themes) |theme| {
                const extension = catalog.extensionForRoot(theme.root) orelse continue;
                if (extension.is_workspace) try themes.append(a, theme);
            }
        }
        const owned_themes = try themes.toOwnedSlice(a);
        next.* = .{
            .allocator = self.allocator,
            .arena = arena,
            .extensions = &.{},
            .languages = if (self.language_catalog) |catalog| catalog.languageDefinitions() else if (self.base_file_icon_registry) |catalog| catalog.languages else &.{},
            .grammars = &.{},
            .themes = &.{},
            .icon_themes = owned_themes,
            .snippets = &.{},
        };
        const previous = self.live_file_icon_registry;
        self.live_file_icon_registry = next;
        self.file_icon_registry = next;
        self.restoreFileIconTheme();
        if (previous) |catalog| {
            catalog.deinit();
            self.allocator.destroy(catalog);
        }
    }

    fn configuredThemeValues(self: *ThemeService) ?[3][]const u8 {
        const settings = self.themeSettings() orelse return null;
        return .{ settings.getColorTheme() orelse ThemeSettingDefaults.COLOR_THEME_DARK, ThemeSettingDefaults.COLOR_THEME_DARK, "vs-dark" };
    }

    /// Startup applies the same configured theme and fallback sequence before
    /// the first rendered frame. Subsequent changes use the window queue.
    pub fn restoreColorTheme(self: *ThemeService) void {
        self.cancelColorThemeLoad();
        const values = self.configuredThemeValues() orelse return;
        for (values) |value| {
            const id = self.findThemeSettingsId(value) orelse continue;
            var request = PrepareRequest.init(self, id, self.allocator) catch continue;
            defer request.deinit();
            const theme = prepareTheme(self.allocator, self.colors, &request, if (self.theme_runtime) |runtime| dispatch.backingIo(runtime.io) else self.io) catch continue;
            self.installPreparedTheme(id, theme) catch {
                theme.deinit();
                continue;
            };
            break;
        }
        self.finishConfiguredTheme();
    }

    pub fn restoreColorThemeAsync(self: *ThemeService) void {
        self.cancelColorThemeLoad();
        const values = self.configuredThemeValues() orelse return;
        var count: usize = 0;
        for (values) |value| {
            const id = self.findThemeSettingsId(value) orelse continue;
            var duplicate = false;
            for (self.theme_candidates[0..count]) |existing| {
                if (existing) |candidate| {
                    if (std.mem.eql(u8, candidate, id)) duplicate = true;
                }
            }
            if (duplicate) continue;
            self.theme_candidates[count] = self.allocator.dupe(u8, id) catch continue;
            count += 1;
        }
        self.startThemeCandidate();
    }

    fn startThemeCandidate(self: *ThemeService) void {
        const runtime = self.theme_runtime orelse return;
        while (self.theme_candidate_index < self.theme_candidates.len) {
            const maybe_id = self.theme_candidates[self.theme_candidate_index];
            self.theme_candidate_index += 1;
            const id = maybe_id orelse continue;
            var request = PrepareRequest.init(self, id, self.allocator) catch continue;
            const job = self.allocator.create(ThemeLoadJob) catch {
                request.deinit();
                continue;
            };
            job.* = .{
                .allocator = self.allocator,
                .io = runtime.io,
                .service = self,
                .completion = .{ .queue = runtime.window, .context = self, .run = applyLoadedTheme, .progress = true },
                .future = undefined,
                .request = request,
            };
            job.future = runtime.io.async(runThemeLoadJob, .{job});
            self.theme_job = job;
            return;
        }
        self.freeThemeCandidates();
        self.finishConfiguredTheme();
    }

    fn applyLoadedTheme(context: *anyopaque, _: i64, _: bool) bool {
        const self: *ThemeService = @ptrCast(@alignCast(context));
        const job = self.theme_job orelse return false;
        const result = job.future.await(job.io);
        self.theme_job = null;
        switch (result) {
            .theme => |theme| {
                self.installPreparedTheme(job.request.id, theme) catch theme.deinit();
                job.request.deinit();
                self.allocator.destroy(job);
                self.freeThemeCandidates();
                self.finishConfiguredTheme();
            },
            .err => {
                job.request.deinit();
                self.allocator.destroy(job);
                self.startThemeCandidate();
            },
        }
        return true;
    }

    pub fn cancelColorThemeLoad(self: *ThemeService) void {
        if (self.theme_job) |job| {
            self.theme_job = null;
            job.completion.detach();
            const result = job.future.cancel(job.io);
            switch (result) {
                .theme => |theme| theme.deinit(),
                .err => {},
            }
            job.request.deinit();
            self.allocator.destroy(job);
        }
        self.freeThemeCandidates();
        self.theme_candidate_index = 0;
    }

    fn freeThemeCandidates(self: *ThemeService) void {
        for (&self.theme_candidates) |*id| {
            if (id.*) |value| self.allocator.free(value);
            id.* = null;
        }
    }

    fn applyConfiguredCustomizations(self: *ThemeService) void {
        const config = self.configuration orelse return;
        self.applyColorCustomizations(self.allocator, config.getValue(ThemeSettings.COLOR_CUSTOMIZATIONS, .{})) catch {};
        self.applyTokenColorCustomizations(config.getValue(ThemeSettings.TOKEN_COLOR_CUSTOMIZATIONS, .{})) catch {};
        self.applySemanticTokenColorCustomizations(self.allocator, config.getValue(ThemeSettings.SEMANTIC_TOKEN_COLOR_CUSTOMIZATIONS, .{})) catch {};
    }

    fn finishConfiguredTheme(self: *ThemeService) void {
        self.applyConfiguredCustomizations();
        self.updateFileIconColors();
        self.onDidColorThemeChange.fire({}) catch {};
    }

    /// Applies the configured theme value. Returns false when the value is not
    /// a registered theme (the caller falls back to the default theme).
    pub fn activateSettingsId(self: *ThemeService, value: []const u8) !bool {
        const id = self.findThemeSettingsId(value) orelse return false;
        try self.activate(id);
        return true;
    }

    /// Applies `workbench.colorCustomizations`: flat entries plus the
    /// `["<theme settings id>"]` scoped block, later entries winning.
    pub fn applyColorCustomizations(self: *ThemeService, allocator: Allocator, value: ?*const Value) !void {
        var pairs: std.ArrayList([2][]const u8) = .empty;
        defer pairs.deinit(allocator);
        if (value) |colors| {
            if (colors.* == .object) {
                try appendColorEntries(allocator, &pairs, colors.object);
                const scoped_key = try std.fmt.allocPrint(allocator, "[{s}]", .{self.active_id});
                defer allocator.free(scoped_key);
                if (colors.object.get(scoped_key)) |scoped| {
                    if (scoped == .object) try appendColorEntries(allocator, &pairs, scoped.object);
                }
            }
        }
        try self.active.setCustomColors(pairs.items);
    }

    fn appendColorEntries(
        allocator: std.mem.Allocator,
        pairs: *std.ArrayList([2][]const u8),
        object: std.json.ObjectMap,
    ) !void {
        var iterator = object.iterator();
        while (iterator.next()) |entry| {
            const key = entry.key_ptr.*;
            if (key.len > 0 and key[0] == '[') continue;
            const text = switch (entry.value_ptr.*) {
                .string => |inner| inner,
                else => continue,
            };
            try pairs.append(allocator, .{ key, text });
        }
    }

    pub fn applyTokenColorCustomizations(self: *ThemeService, value: ?*const Value) !void {
        try self.active.setTokenColorCustomizations(value, self.active_id);
    }

    pub fn applySemanticTokenColorCustomizations(self: *ThemeService, allocator: Allocator, value: ?*const Value) !void {
        const semantic = value orelse return;
        if (semantic.* != .object) return;
        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();
        try std.json.Stringify.value(semantic.*, .{}, &out.writer);
        try self.active.setCustomSemanticTokenColorsJson(out.written());
    }

    /// Applies a registered theme, optionally loading its file first. Kept for
    /// the standalone syntax-theme loader and tests.
    pub fn setTheme(self: *ThemeService, id: []const u8, reader: ?ResourceReader, path: ?[]const u8) !void {
        const entry = self.themes.get(id) orelse return error.UnknownTheme;
        const theme = try ColorThemeData.createUnloadedTheme(self.allocator, self.colors, id, &.{});
        errdefer theme.deinit();
        theme.theme_type = entry.theme_type;
        if (path) |location| theme.location = location;
        if (reader) |resource_reader| try theme.ensureLoaded(resource_reader);

        self.active.deinit();
        self.active = theme;
        try self.applyThemeId(id);
    }

    fn applyThemeId(self: *ThemeService, id: []const u8) !void {
        const entry = self.themes.get(id) orelse return error.UnknownTheme;
        self.allocator.free(self.active_id);
        self.active_id = try self.allocator.dupe(u8, id);
        self.active.theme_type = entry.theme_type;
        if (self.storage) |service| {
            try service.store(STORAGE_KEY, .{ .string = id }, .profile, .user);
        }
        self.updateFileIconColors();
        try self.onDidColorThemeChange.fire({});
    }
};

test "theme service applies and restores the active theme" {
    const allocator = std.testing.allocator;
    var registry = color_utils.ColorRegistry.init(allocator);
    defer registry.deinit();
    const storage = try StorageService.init(allocator);
    defer storage.deinit();

    const service = try ThemeService.init(allocator, std.testing.io, &registry, storage);
    defer service.deinit();
    try std.testing.expectEqualStrings("vs-dark", service.getActiveThemeId());

    try service.registerTheme("vs-light", "Light (Visual Studio)", .LIGHT);
    try service.setTheme("vs-light", null, null);
    try std.testing.expectEqualStrings("vs-light", service.getActiveThemeId());
    try std.testing.expectEqual(ColorScheme.LIGHT, service.getActiveTheme().theme_type);
    try std.testing.expectEqual(ColorScheme.LIGHT, service.interface().colorTheme().theme_type);
    try std.testing.expectEqualStrings("vs-light", storage.get(STORAGE_KEY, .profile, null).?);

    const restored = try ThemeService.init(allocator, std.testing.io, &registry, storage);
    defer restored.deinit();
    try restored.registerTheme("vs-light", "Light (Visual Studio)", .LIGHT);
    try restored.restore();
    try std.testing.expectEqualStrings("vs-light", restored.getActiveThemeId());
}

pub const ThemeSettingDefaults = struct {
    pub const COLOR_THEME_DARK = "Dark 2026";
    pub const COLOR_THEME_LIGHT = "Light 2026";
    pub const COLOR_THEME_HC_DARK = "Default High Contrast";
    pub const COLOR_THEME_HC_LIGHT = "Default High Contrast Light";
    pub const FILE_ICON_THEME = "vs-seti";
    pub const PRODUCT_ICON_THEME = "Default";
};

pub const ThemeSettings = struct {
    pub const COLOR_THEME = "workbench.colorTheme";
    pub const FILE_ICON_THEME = "workbench.iconTheme";
    pub const PRODUCT_ICON_THEME = "workbench.productIconTheme";
    /// Terminal-only font mode: `nerd` draws Codicon/Nerd Font glyphs, `plain`
    /// draws the inventory fallbacks for fonts without those glyphs.
    pub const ICON_MODE = "workbench.iconMode";
    pub const COLOR_CUSTOMIZATIONS = "workbench.colorCustomizations";
    pub const TOKEN_COLOR_CUSTOMIZATIONS = "editor.tokenColorCustomizations";
    pub const SEMANTIC_TOKEN_COLOR_CUSTOMIZATIONS = "editor.semanticTokenColorCustomizations";

    pub const PREFERRED_DARK_THEME = "workbench.preferredDarkColorTheme";
    pub const PREFERRED_LIGHT_THEME = "workbench.preferredLightColorTheme";
    pub const PREFERRED_HC_DARK_THEME = "workbench.preferredHighContrastColorTheme"; // id kept for compatibility
    pub const PREFERRED_HC_LIGHT_THEME = "workbench.preferredHighContrastLightColorTheme";
    pub const DETECT_COLOR_SCHEME = "window.autoDetectColorScheme";
    pub const DETECT_HC = "window.autoDetectHighContrast";

    pub const SYSTEM_COLOR_THEME = "window.systemColorTheme";
};

/// Migrates legacy theme setting ids to their current equivalents.
pub fn migrateThemeSettingsId(settings_id: []const u8) []const u8 {
    const mappings = [_][2][]const u8{
        .{ "Default Dark Modern", "Dark Modern" },
        .{ "Default Light Modern", "Light Modern" },
        .{ "Default Dark+", "Dark+" },
        .{ "Default Light+", "Light+" },
        .{ "Experimental Dark", ThemeSettingDefaults.COLOR_THEME_DARK },
        .{ "VS Code Dark", ThemeSettingDefaults.COLOR_THEME_DARK },
        .{ "Experimental Light", ThemeSettingDefaults.COLOR_THEME_LIGHT },
        .{ "VS Code Light", ThemeSettingDefaults.COLOR_THEME_LIGHT },
    };
    for (mappings) |mapping| {
        if (std.mem.eql(u8, settings_id, mapping[0])) return mapping[1];
    }
    return settings_id;
}

test "migrateThemeSettingsId migrates Default-prefixed ids" {
    try std.testing.expectEqualStrings("Dark Modern", migrateThemeSettingsId("Default Dark Modern"));
    try std.testing.expectEqualStrings("Light Modern", migrateThemeSettingsId("Default Light Modern"));
    try std.testing.expectEqualStrings("Dark+", migrateThemeSettingsId("Default Dark+"));
    try std.testing.expectEqualStrings("Light+", migrateThemeSettingsId("Default Light+"));
}

test "migrateThemeSettingsId migrates Experimental ids" {
    try std.testing.expectEqualStrings(ThemeSettingDefaults.COLOR_THEME_DARK, migrateThemeSettingsId("Experimental Dark"));
    try std.testing.expectEqualStrings(ThemeSettingDefaults.COLOR_THEME_LIGHT, migrateThemeSettingsId("Experimental Light"));
    try std.testing.expectEqualStrings(ThemeSettingDefaults.COLOR_THEME_DARK, migrateThemeSettingsId("VS Code Dark"));
    try std.testing.expectEqualStrings(ThemeSettingDefaults.COLOR_THEME_LIGHT, migrateThemeSettingsId("VS Code Light"));
}

test "migrateThemeSettingsId returns unknown ids unchanged" {
    try std.testing.expectEqualStrings("Dark Modern", migrateThemeSettingsId("Dark Modern"));
    try std.testing.expectEqualStrings("Dark 2026", migrateThemeSettingsId("Dark 2026"));
    try std.testing.expectEqualStrings("Some Custom Theme", migrateThemeSettingsId("Some Custom Theme"));
    try std.testing.expectEqualStrings("", migrateThemeSettingsId(""));
}

pub const ColorSchemeHost = struct {
    dark: bool = false,
    high_contrast: bool = false,
};

/// Terminal-adapted subset of `ThemeConfiguration` covering color-scheme
/// detection. The upstream configuration service is replaced by explicit flags.
pub const ThemeSchemeConfiguration = struct {
    detect_color_scheme: bool,
    detect_high_contrast: bool,
    host: *const ColorSchemeHost,

    pub fn isPreferredColorSchemeChange(self: *const ThemeSchemeConfiguration, previous: ColorSchemeHost) bool {
        const dark_changed = previous.dark != self.host.dark;
        if (self.detect_color_scheme and dark_changed) return true;
        if (self.detect_high_contrast) {
            return previous.high_contrast != self.host.high_contrast or (self.host.high_contrast and dark_changed);
        }
        return false;
    }
};

test "restores only for preferred color scheme changes" {
    var host = ColorSchemeHost{ .dark = true, .high_contrast = false };
    var configuration = ThemeSchemeConfiguration{ .detect_color_scheme = false, .detect_high_contrast = true, .host = &host };
    var results: [5]bool = undefined;
    results[0] = configuration.isPreferredColorSchemeChange(.{ .dark = false, .high_contrast = false });
    host.high_contrast = true;
    results[1] = configuration.isPreferredColorSchemeChange(.{ .dark = true, .high_contrast = false });
    host.dark = false;
    results[2] = configuration.isPreferredColorSchemeChange(.{ .dark = true, .high_contrast = true });
    host.high_contrast = false;
    results[3] = configuration.isPreferredColorSchemeChange(.{ .dark = false, .high_contrast = true });
    configuration.detect_color_scheme = true;
    host.dark = true;
    results[4] = configuration.isPreferredColorSchemeChange(.{ .dark = false, .high_contrast = false });
    try std.testing.expectEqual([5]bool{ false, true, true, true, true }, results);
}

test "theme service loads a file-backed theme and applies customizations" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var file = try tmp.dir.createFile(io, "custom.json", .{});
    try file.writeStreamingAll(io,
        \\{
        \\  "colors": { "editor.background": "#112233", "editor.foreground": "#ddeeff" },
        \\  "tokenColors": [{ "scope": "keyword", "settings": { "foreground": "#ff0000" } }]
        \\}
    );
    file.close(io);

    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &buffer);
    const root = try allocator.dupe(u8, buffer[0..root_len]);
    defer allocator.free(root);

    var registry = color_utils.ColorRegistry.init(allocator);
    defer registry.deinit();
    const service = try ThemeService.init(allocator, std.testing.io, &registry, null);
    defer service.deinit();

    try service.registerThemeFile("Custom Theme", "Custom Theme", .DARK, root, "custom.json", "", null);
    try std.testing.expectEqualStrings("Custom Theme", service.findThemeSettingsId("Custom Theme").?);
    try std.testing.expect(try service.activateSettingsId("Custom Theme"));
    const background = service.getActiveTheme().getColor("editor.background", false).?;
    try std.testing.expectEqual(@as(u8, 0x11), background.r);
    try std.testing.expectEqual(@as(u8, 0x22), background.g);
    try std.testing.expectEqual(@as(u8, 0x33), background.b);

    var colors = try std.json.parseFromSlice(std.json.Value, allocator,
        \\{ "editor.background": "#445566", "[Custom Theme]": { "editor.background": "#010203" } }
    , .{});
    defer colors.deinit();
    try service.applyColorCustomizations(allocator, &colors.value);
    const customized = service.getActiveTheme().getColor("editor.background", false).?;
    try std.testing.expectEqual(@as(u8, 0x01), customized.r);
    try std.testing.expectEqual(@as(u8, 0x02), customized.g);
    try std.testing.expectEqual(@as(u8, 0x03), customized.b);

    var tokens = try std.json.parseFromSlice(std.json.Value, allocator,
        \\{
        \\  "comments": "#333333",
        \\  "textMateRules": [{ "scope": "keyword", "settings": { "foreground": "#00ff00" } }],
        \\  "[Custom*]": {
        \\    "comments": { "foreground": "#444444", "fontStyle": "italic" },
        \\    "textMateRules": [{ "scope": "keyword", "settings": { "foreground": "#112233" } }]
        \\  },
        \\  "[Other][Custom Theme]": {
        \\    "textMateRules": [{ "scope": "keyword", "settings": { "foreground": "#abcdef" } }]
        \\  },
        \\  "[Other]": { "comments": "#555555" }
        \\}
    , .{});
    defer tokens.deinit();
    try service.applyTokenColorCustomizations(&tokens.value);
    const theme = service.getActiveTheme();
    const rules = theme.getTokenColors();
    try std.testing.expectEqual(9, rules.len);
    try std.testing.expectEqualStrings("#ff0000", rules[1].settings.foreground.?);
    try std.testing.expectEqualStrings("#00ff00", rules[4].settings.foreground.?);
    try std.testing.expectEqualStrings("comment", rules[5].scope.?[0]);
    try std.testing.expectEqualStrings("#444444", rules[5].settings.foreground.?);
    try std.testing.expectEqualStrings("italic", rules[5].settings.font_style.?);
    try std.testing.expectEqualStrings("#112233", rules[7].settings.foreground.?);
    try std.testing.expectEqualStrings("#abcdef", rules[8].settings.foreground.?);
    try service.applyTokenColorCustomizations(null);
    try std.testing.expectEqual(2, theme.getTokenColors().len);
    try std.testing.expectEqualStrings("#ff0000", theme.getTokenColors()[1].settings.foreground.?);
}
