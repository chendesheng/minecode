// Port of the installed-theme picker and theme commands from
// `src/vs/workbench/contrib/themes/browser/themes.contribution.ts`.
//
// Terminal adaptations:
// - The browser `QuickPick` becomes a quick-input session on the workbench
//   quick-input service. Item buttons use cell glyphs ('⚙') because the
//   terminal picker has no ThemeIcon/CSS class engine.
// - The marketplace picker (`MarketplaceThemesPicker`) and
//   `getMarketplace*Themes` are not ported: the terminal has no extension
//   resource loader for gallery theme files. The "Install Additional ..."
//   entries open the Extensions view search instead, which is upstream's
//   path when gallery resources are unavailable.
// - Theme loads for preview/selection are synchronous on the TUI thread (the
//   existing `ThemeService.activate` path); the upstream 200 ms highlight
//   debounce, accept/cancel ordering and persistence targets are preserved.
// - Contributed product icon themes are not loaded because the terminal cannot
//   load their icon fonts, so that picker offers the Default theme only.
// - The picker item ids for the "None" and "Default" pseudo entries are
//   internal non-empty ids; upstream uses ''. Their labels and behavior match.
const std = @import("std");
const support_sort = @import("../../../../../support/sort.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const actions = @import("../../../../platform/actions/common/actions.zig");
const Action2 = actions.Action2;
const ServicesAccessor = @import("../../../../platform/instantiation/common/instantiation.zig").ServicesAccessor;
const quick = @import("../../../../platform/quickinput/common/quickInput.zig");
const IQuickInputService = quick.IQuickInputService;
const quick_input_service_id = quick.quick_input_service_id;
const Button = quick.Button;
const QuickPickItem = quick.QuickPickItem;
const SessionOptions = quick.SessionOptions;
const SessionCallbacks = quick.SessionCallbacks;
const preferences_mod = @import("../../../services/preferences/common/preferences.zig");
const IPreferencesService = preferences_mod.IPreferencesService;
const preferences_service_id = preferences_mod.preferences_service_id;
const configuration = @import("../../../../platform/configuration/common/configuration.zig");
const IConfigurationService = configuration.IConfigurationService;
const configuration_service_id = configuration.configuration_service_id;
const notification = @import("../../../../platform/notification/common/notification.zig");
const INotificationService = notification.INotificationService;
const notification_service_id = notification.notification_service_id;
const Severity = @import("../../../../base/common/severity.zig").Severity;
const keybindings = @import("../../../../platform/keybinding/common/keybindingsRegistry.zig");
const key_codes = @import("../../../../base/common/keyCodes.zig");
const theme_mod = @import("../../../../platform/theme/common/theme.zig");
const ColorScheme = theme_mod.ColorScheme;
const themes_mod = @import("../../../services/themes/browser/workbenchThemeService.zig");
const ThemeService = themes_mod.ThemeService;
const ThemeSettingTarget = themes_mod.ThemeSettingTarget;
const ThemeSettingDefaults = themes_mod.ThemeSettingDefaults;
const ThemeSettings = themes_mod.ThemeSettings;
const WorkbenchTheme = themes_mod.WorkbenchTheme;
const DeadlineTimer = @import("../../../../base/common/deadlineTimer.zig").DeadlineTimer;
const dispatch = @import("../../../../base/common/windowDispatch.zig");

pub const SELECT_COLOR_THEME_ID = "workbench.action.selectTheme";
pub const SELECT_FILE_ICON_THEME_ID = "workbench.action.selectIconTheme";
pub const SELECT_PRODUCT_ICON_THEME_ID = "workbench.action.selectProductIconTheme";
pub const TOGGLE_LIGHT_DARK_THEMES_ID = "workbench.action.toggleLightDarkThemes";
pub const TRY_NEW_DEFAULT_THEMES_ID = "workbench.action.tryNewDefaultThemes";
pub const BROWSE_COLOR_THEMES_IN_MARKETPLACE_ID = "workbench.action.browseColorThemesInMarketplace";

/// Upstream pseudo-item ids for the "None"/"Default" entries.
pub const NONE_FILE_ICON_ITEM_ID = "__none";
pub const DEFAULT_PRODUCT_ICON_ITEM_ID = "__default";
pub const INSTALL_THEME_ITEM_ID = "__install";

const PREVIEW_DELAY_MS = 200;

const manage_button: Button = .{ .handle = 0, .tooltip = "Manage Extension", .glyph = '⚙' };

pub const PickerKind = enum { color, file_icon, product_icon };

const select_theme_keybinding = keybindings.IKeybindingRule{
    .id = SELECT_COLOR_THEME_ID,
    .weight = @backingInt(keybindings.KeybindingWeight.WorkbenchContrib),
    .bindings = .{ .primary = key_codes.KeyChord(
        key_codes.KeyMod.CtrlCmd | @backingInt(key_codes.KeyCode.KeyK),
        key_codes.KeyMod.CtrlCmd | @backingInt(key_codes.KeyCode.KeyT),
    ) },
};

/// Terminal capabilities the contribution needs from its owner. The portable
/// theme service itself lives in `services/themes`; the host only ensures it
/// exists (after configuration startup) and can open the Extensions view.
pub const Host = struct {
    context: *anyopaque,
    ensure_theme_service: *const fn (*anyopaque) anyerror!*ThemeService,
    open_extension_search_context: ?*anyopaque = null,
    open_extension_search: ?*const fn (*anyopaque, query: []const u8) anyerror!void = null,
};

pub const ThemesActions = struct {
    allocator: Allocator = undefined,
    io: Io = undefined,
    host: ?Host = null,
    queue: ?*dispatch.Queue = null,
    picker: ?*Picker = null,
    default_picker: ?*DefaultThemesPicker = null,
    /// Preferences service captured by the latest command run. It lives for
    /// the workbench lifetime and is used after the action's accessor scope
    /// ends (picker configure button and the toggle prompt choice).
    preferences: ?*IPreferencesService = null,

    pub fn setup(self: *ThemesActions, allocator: Allocator, io: Io, host: Host, queue: *dispatch.Queue) void {
        self.* = .{ .allocator = allocator, .io = io, .host = host, .queue = queue };
    }

    /// Closes an open theme picker (its hide callback frees it) and prevents
    /// a later teardown from touching freed state.
    pub fn deinit(self: *ThemesActions) void {
        self.closePicker();
        self.picker = null;
        self.default_picker = null;
    }

    pub fn descriptors(self: *ThemesActions) [6]Action2 {
        return .{
            .{
                .command = .{ .id = SELECT_COLOR_THEME_ID, .title = "Color Theme", .category = "Preferences" },
                .f1 = true,
                .keybindings = &.{select_theme_keybinding},
                .context = self,
                .run_fn = runSelectColorTheme,
            },
            .{
                .command = .{ .id = SELECT_FILE_ICON_THEME_ID, .title = "File Icon Theme", .category = "Preferences" },
                .f1 = true,
                .context = self,
                .run_fn = runSelectFileIconTheme,
            },
            .{
                .command = .{ .id = SELECT_PRODUCT_ICON_THEME_ID, .title = "Product Icon Theme", .category = "Preferences" },
                .f1 = true,
                .context = self,
                .run_fn = runSelectProductIconTheme,
            },
            .{
                .command = .{ .id = TOGGLE_LIGHT_DARK_THEMES_ID, .title = "Toggle between Light/Dark Themes", .category = "Preferences" },
                .f1 = true,
                .context = self,
                .run_fn = runToggleLightDarkThemes,
            },
            .{
                .command = .{ .id = TRY_NEW_DEFAULT_THEMES_ID, .title = "Try New Default Themes", .category = "Preferences" },
                .f1 = true,
                .context = self,
                .run_fn = runTryNewDefaultThemes,
            },
            .{
                .command = .{ .id = BROWSE_COLOR_THEMES_IN_MARKETPLACE_ID, .title = "Browse Color Themes in Marketplace", .category = "Preferences" },
                .f1 = true,
                .context = self,
                .run_fn = runBrowseColorThemesInMarketplace,
            },
        };
    }

    fn ensureService(self: *ThemesActions) !*ThemeService {
        const host = self.host orelse return error.ThemeServiceUnavailable;
        return host.ensure_theme_service(host.context);
    }

    fn extensionSearchAvailable(self: *ThemesActions) bool {
        const host = self.host orelse return false;
        return host.open_extension_search != null;
    }

    fn openExtensionSearch(self: *ThemesActions, query: []const u8) !void {
        const host = self.host orelse return;
        const search = host.open_extension_search orelse return;
        try search(host.open_extension_search_context orelse host.context, query);
    }

    fn closePicker(self: *ThemesActions) void {
        if (self.picker) |picker| {
            picker.pending = null;
            picker.input.hideSession(picker);
            // If the session was no longer current the hide callback did not
            // run; destroy it here. On the normal path `onHide` already
            // cleared `self.picker` and freed the picker.
            if (self.picker == picker) {
                self.picker = null;
                picker.destroy();
            }
        }
        if (self.default_picker) |picker| {
            picker.input.hideSession(picker);
            if (self.default_picker == picker) {
                self.default_picker = null;
                picker.destroy();
            }
        }
    }

    fn openPicker(self: *ThemesActions, kind: PickerKind, accessor: ServicesAccessor) !void {
        const service = try self.ensureService();
        const input = try accessor.get(quick_input_service_id);
        const preferences = try accessor.get(preferences_service_id);
        self.preferences = preferences;
        self.closePicker();
        const picker = try self.allocator.create(Picker);
        picker.* = .{
            .actions = self,
            .allocator = self.allocator,
            .arena = std.heap.ArenaAllocator.init(self.allocator),
            .kind = kind,
            .service = service,
            .input = input,
            .preferences = preferences,
            .query = .empty,
        };
        errdefer picker.destroy();
        try picker.build();
        self.picker = picker;
        picker.show() catch |err| {
            self.picker = null;
            return err;
        };
    }
};

fn runSelectColorTheme(context: *anyopaque, accessor: ServicesAccessor) !void {
    const self: *ThemesActions = @ptrCast(@alignCast(context));
    try self.openPicker(.color, accessor);
}

fn runSelectFileIconTheme(context: *anyopaque, accessor: ServicesAccessor) !void {
    const self: *ThemesActions = @ptrCast(@alignCast(context));
    try self.openPicker(.file_icon, accessor);
}

fn runSelectProductIconTheme(context: *anyopaque, accessor: ServicesAccessor) !void {
    const self: *ThemesActions = @ptrCast(@alignCast(context));
    try self.openPicker(.product_icon, accessor);
}

fn runBrowseColorThemesInMarketplace(context: *anyopaque, accessor: ServicesAccessor) !void {
    const self: *ThemesActions = @ptrCast(@alignCast(context));
    self.preferences = try accessor.get(preferences_service_id);
    try self.openExtensionSearch("category:themes");
}

fn runToggleLightDarkThemes(context: *anyopaque, accessor: ServicesAccessor) !void {
    const self: *ThemesActions = @ptrCast(@alignCast(context));
    const service = try self.ensureService();
    const config = try accessor.get(configuration_service_id);
    const notifications = try accessor.get(notification_service_id);
    const preferences = try accessor.get(preferences_service_id);
    self.preferences = preferences;

    if (config.getBool(ThemeSettings.DETECT_COLOR_SCHEME, false)) {
        const message = "Cannot toggle between light and dark themes when `" ++ ThemeSettings.DETECT_COLOR_SCHEME ++ "` is enabled in settings.";
        const choice = notification.IPromptChoice{
            .label = "Open Settings",
            .context = self,
            .run_fn = openDetectColorSchemeSettings,
        };
        _ = notifications.prompt(.Info, .{ .text = message }, &.{choice}, null);
        return;
    }

    const current = service.getColorTheme();
    const new_settings_id = switch (current.theme_type) {
        .LIGHT => ThemeSettings.PREFERRED_DARK_THEME,
        .DARK => ThemeSettings.PREFERRED_LIGHT_THEME,
        .HIGH_CONTRAST_LIGHT => ThemeSettings.PREFERRED_HC_DARK_THEME,
        .HIGH_CONTRAST_DARK => ThemeSettings.PREFERRED_HC_LIGHT_THEME,
    };
    const value = config.getString(new_settings_id) orelse return;
    const id = service.findThemeSettingsId(value) orelse return;
    try service.setColorTheme(id, .auto);
}

fn openDetectColorSchemeSettings(context: *anyopaque) void {
    const self: *ThemesActions = @ptrCast(@alignCast(context));
    const preferences = self.preferences orelse return;
    preferences.openSettings(.{ .query = ThemeSettings.DETECT_COLOR_SCHEME }) catch {};
}

fn runTryNewDefaultThemes(context: *anyopaque, accessor: ServicesAccessor) !void {
    const self: *ThemesActions = @ptrCast(@alignCast(context));
    const service = try self.ensureService();
    const input = try accessor.get(quick_input_service_id);
    const config = try accessor.get(configuration_service_id);
    self.preferences = try accessor.get(preferences_service_id);
    self.closePicker();
    const picker = try DefaultThemesPicker.create(self, service, input, config);
    self.default_picker = picker;
    picker.show() catch |err| {
        self.default_picker = null;
        picker.destroy();
        return err;
    };
}

// ---------------------------------------------------------------------------
// Installed-theme picker
// ---------------------------------------------------------------------------

const EntryKind = enum { theme, none_file_icon, default_product_icon, install };

const Entry = struct {
    id: []const u8,
    kind: EntryKind,
    theme: WorkbenchTheme = .{ .id = "", .label = "" },
};

const PendingPreview = union(enum) {
    current,
    entry: Entry,
};

const ItemBuilder = struct {
    allocator: Allocator,
    items: std.ArrayList(QuickPickItem),
    entries: std.ArrayList(Entry),

    fn addSeparator(self: *ItemBuilder, label: []const u8) !void {
        try self.items.append(self.allocator, .{ .separator = .{ .label = label } });
    }

    fn addPlainItem(self: *ItemBuilder, id: []const u8, label: []const u8, description: []const u8, kind: EntryKind, buttons: []const Button) !void {
        try self.items.append(self.allocator, .{ .item = .{
            .id = id,
            .label = label,
            .description = description,
            .buttons = buttons,
        } });
        try self.entries.append(self.allocator, .{ .id = id, .kind = kind });
    }

    fn addTheme(self: *ItemBuilder, theme: WorkbenchTheme) !void {
        const buttons: []const Button = if (theme.extension_id != null) &.{manage_button} else &.{};
        try self.items.append(self.allocator, .{ .item = .{
            .id = theme.id,
            .label = theme.label,
            .description = themeDescription(theme),
            .buttons = buttons,
        } });
        try self.entries.append(self.allocator, .{ .id = theme.id, .kind = .theme, .theme = theme });
    }
};

const Picker = struct {
    actions: *ThemesActions,
    allocator: Allocator,
    arena: std.heap.ArenaAllocator,
    kind: PickerKind,
    service: *ThemeService,
    input: *IQuickInputService,
    preferences: *IPreferencesService,
    items: []const QuickPickItem = &.{},
    entries: []const Entry = &.{},
    buttons: []const Button = &.{},
    placeholder: []const u8 = "",
    /// Picker item id of the currently configured theme ("__none"/"__default"
    /// for the pseudo entries).
    current_id: []const u8 = "",
    /// Settings id of the current theme, or null for the disabled/Default
    /// themes, used to restore the selection on cancel.
    current_setting: ?[]const u8 = null,
    preview_timer: DeadlineTimer = .{},
    pending: ?PendingPreview = null,
    accepted: bool = false,
    /// Live quick-input filter value, needed by the install entry's button
    /// (upstream reads `quickpick.value`).
    query: std.ArrayList(u8),

    fn build(self: *Picker) !void {
        const a = self.arena.allocator();
        var builder = ItemBuilder{ .allocator = a, .items = .empty, .entries = .empty };
        switch (self.kind) {
            .color => {
                const scheme = self.service.getPreferredColorScheme();
                self.placeholder = colorPickerPlaceholder(scheme);
                const themes = try self.service.getColorThemes(a);
                try appendColorGroups(&builder, a, themes, scheme);
                const mode_button = Button{
                    .handle = 0,
                    .tooltip = if (scheme != null)
                        "Detect system color mode enabled. Click to configure."
                    else
                        "Detect system color mode disabled. Click to configure.",
                    .glyph = '⚙',
                    .always_visible = true,
                };
                self.buttons = try a.dupe(Button, &.{mode_button});
                self.current_setting = try a.dupe(u8, self.service.getActiveThemeId());
                self.current_id = self.current_setting.?;
            },
            .file_icon => {
                self.placeholder = "Select File Icon Theme (Up/Down Keys to Preview)";
                try builder.addSeparator("file icon themes");
                try builder.addPlainItem(NONE_FILE_ICON_ITEM_ID, "None", "Disable File Icons", .none_file_icon, &.{});
                const available = try self.service.getFileIconThemes(a);
                const sorted = try a.dupe(WorkbenchTheme, available);
                support_sort.stable(WorkbenchTheme, sorted, {}, themeLessThan);
                for (sorted) |theme| try builder.addTheme(theme);
                if (self.service.getFileIconTheme().settings_id) |id| {
                    self.current_setting = try a.dupe(u8, id);
                    self.current_id = self.current_setting.?;
                } else {
                    self.current_setting = null;
                    self.current_id = NONE_FILE_ICON_ITEM_ID;
                }
            },
            .product_icon => {
                self.placeholder = "Select Product Icon Theme (Up/Down Keys to Preview)";
                try builder.addSeparator("product icon themes");
                try builder.addPlainItem(DEFAULT_PRODUCT_ICON_ITEM_ID, "Default", "", .default_product_icon, &.{});
                const available = try self.service.getProductIconThemes(a);
                const sorted = try a.dupe(WorkbenchTheme, available);
                support_sort.stable(WorkbenchTheme, sorted, {}, themeLessThan);
                for (sorted) |theme| try builder.addTheme(theme);
                self.current_setting = null;
                self.current_id = DEFAULT_PRODUCT_ICON_ITEM_ID;
            },
        }
        if (self.actions.extensionSearchAvailable()) {
            try builder.addSeparator("");
            try builder.addPlainItem(INSTALL_THEME_ITEM_ID, installMessage(self.kind), "", .install, &.{manage_button});
        }
        self.items = try builder.items.toOwnedSlice(a);
        self.entries = try builder.entries.toOwnedSlice(a);
    }

    fn show(self: *Picker) !void {
        if (self.actions.queue) |queue| self.preview_timer.attachWindow(queue);
        try self.input.showSession(.{
            .items = self.items,
            .buttons = self.buttons,
            .placeholder = self.placeholder,
            .active_id = self.current_id,
            .match_on_description = true,
        }, .{
            .context = self,
            .on_accept = onAccept,
            .on_hide = onHide,
            .on_active = onActive,
            .on_button = onButton,
            .on_value = onValue,
        });
    }

    fn destroy(self: *Picker) void {
        self.preview_timer.cancel();
        self.query.deinit(self.allocator);
        self.arena.deinit();
        self.allocator.destroy(self);
    }

    fn hide(self: *Picker) void {
        self.input.hideSession(self);
    }

    fn findEntry(self: *const Picker, id: []const u8) ?*const Entry {
        for (self.entries) |*entry| {
            if (std.mem.eql(u8, entry.id, id)) return entry;
        }
        return null;
    }

    fn report(_: *Picker, err: anyerror) void {
        std.log.scoped(.themes).err("theme picker failed: {s}", .{@errorName(err)});
    }

    fn applyCurrent(self: *Picker, target: ThemeSettingTarget) !void {
        switch (self.kind) {
            .color => if (self.current_setting) |id| try self.service.setColorTheme(id, target),
            .file_icon => try self.service.setFileIconTheme(self.current_setting, target),
            .product_icon => try self.service.setProductIconThemeId(self.current_setting, target),
        }
    }

    fn applyEntry(self: *Picker, entry: *const Entry, target: ThemeSettingTarget) !void {
        switch (entry.kind) {
            .theme => switch (self.kind) {
                .color => try self.service.setColorTheme(entry.theme.id, target),
                .file_icon => try self.service.setFileIconTheme(entry.theme.id, target),
                .product_icon => try self.service.setProductIconThemeId(entry.theme.id, target),
            },
            .none_file_icon => try self.service.setFileIconTheme(null, target),
            .default_product_icon => try self.service.setProductIconThemeId(null, target),
            .install => try self.applyCurrent(target),
        }
    }

    fn applyPending(self: *Picker, pending: PendingPreview) !void {
        switch (pending) {
            .current => try self.applyCurrent(.preview),
            .entry => |entry| try self.applyEntry(&entry, .preview),
        }
    }

    fn openInstallSearch(self: *Picker, value: []const u8) void {
        const query = std.fmt.allocPrint(self.arena.allocator(), "{s} {s}", .{ marketplaceTag(self.kind), value }) catch return;
        self.actions.openExtensionSearch(query) catch |err| self.report(err);
    }

    fn onAccept(context: *anyopaque, value: []const u8, selection: []const []const u8) void {
        const picker: *Picker = @ptrCast(@alignCast(context));
        picker.preview_timer.cancel();
        picker.pending = null;
        if (selection.len == 0) return;
        const entry = picker.findEntry(selection[0]) orelse return;
        if (entry.kind == .install) {
            // Upstream does not mark the picker completed for configure entries:
            // hiding restores the previously active theme.
            picker.openInstallSearch(value);
            picker.hide();
            return;
        }
        picker.accepted = true;
        picker.applyEntry(entry, .auto) catch |err| picker.report(err);
        picker.hide();
    }

    fn onHide(context: *anyopaque) void {
        const picker: *Picker = @ptrCast(@alignCast(context));
        picker.preview_timer.cancel();
        picker.pending = null;
        if (!picker.accepted) picker.applyCurrent(.auto) catch |err| picker.report(err);
        if (picker.actions.picker == picker) picker.actions.picker = null;
        picker.destroy();
    }

    fn onActive(context: *anyopaque, id: ?[]const u8) void {
        const picker: *Picker = @ptrCast(@alignCast(context));
        if (picker.accepted) return;
        picker.pending = if (id) |value| blk: {
            const entry = picker.findEntry(value) orelse break :blk .current;
            if (entry.kind == .install) break :blk .current;
            break :blk .{ .entry = entry.* };
        } else .current;
        picker.preview_timer.schedule(picker.actions.io, PREVIEW_DELAY_MS, firePreview, picker);
    }

    fn onButton(context: *anyopaque, item_id: ?[]const u8, _: Button) void {
        const picker: *Picker = @ptrCast(@alignCast(context));
        if (item_id == null) {
            // Picker-level button: configure system color mode, then hide
            // (upstream hides the picker before opening settings).
            const preferences = picker.preferences;
            picker.hide();
            preferences.openSettings(.{ .query = ThemeSettings.DETECT_COLOR_SCHEME }) catch {};
            return;
        }
        const entry = picker.findEntry(item_id.?) orelse return;
        switch (entry.kind) {
            .theme => if (entry.theme.extension_id) |extension_id| {
                const query = std.fmt.allocPrint(picker.arena.allocator(), "@id:{s}", .{extension_id}) catch return;
                picker.actions.openExtensionSearch(query) catch |err| picker.report(err);
            },
            .install => picker.openInstallSearch(picker.query.items),
            .none_file_icon, .default_product_icon => {},
        }
    }

    fn onValue(context: *anyopaque, value: []const u8) void {
        const picker: *Picker = @ptrCast(@alignCast(context));
        picker.query.clearRetainingCapacity();
        picker.query.appendSlice(picker.allocator, value) catch {};
    }

    fn firePreview(context: *anyopaque) void {
        const picker: *Picker = @ptrCast(@alignCast(context));
        const pending = picker.pending orelse return;
        picker.pending = null;
        picker.applyPending(pending) catch |err| picker.report(err);
    }
};

fn themeLessThan(_: void, a: WorkbenchTheme, b: WorkbenchTheme) bool {
    const a_pinned = isPinnedColorTheme(a.id);
    const b_pinned = isPinnedColorTheme(b.id);
    if (a_pinned != b_pinned) return a_pinned;
    return switch (std.ascii.orderIgnoreCase(a.label, b.label)) {
        .lt => true,
        .gt => false,
        .eq => std.mem.lessThan(u8, a.label, b.label),
    };
}

fn isPinnedColorTheme(id: []const u8) bool {
    return std.mem.eql(u8, id, ThemeSettingDefaults.COLOR_THEME_DARK) or
        std.mem.eql(u8, id, ThemeSettingDefaults.COLOR_THEME_LIGHT);
}

fn themeDescription(theme: WorkbenchTheme) []const u8 {
    if (std.mem.eql(u8, theme.id, ThemeSettingDefaults.COLOR_THEME_DARK)) return "Default Dark";
    if (std.mem.eql(u8, theme.id, ThemeSettingDefaults.COLOR_THEME_LIGHT)) return "Default Light";
    if (theme.description.len > 0) return theme.description;
    if (std.mem.eql(u8, theme.label, theme.id)) return "";
    return theme.id;
}

fn colorPickerPlaceholder(scheme: ?ColorScheme) []const u8 {
    const value = scheme orelse return "Select Color Theme (detect system color mode disabled)";
    return switch (value) {
        .DARK => "Select Color Theme for System Dark Mode",
        .LIGHT => "Select Color Theme for System Light Mode",
        .HIGH_CONTRAST_DARK => "Select Color Theme for High Contrast Dark Mode",
        .HIGH_CONTRAST_LIGHT => "Select Color Theme for High Contrast Light Mode",
    };
}

fn marketplaceTag(kind: PickerKind) []const u8 {
    return switch (kind) {
        .color => "category:themes",
        .file_icon => "tag:icon-theme",
        .product_icon => "tag:product-icon-theme",
    };
}

fn installMessage(kind: PickerKind) []const u8 {
    return switch (kind) {
        .color => "Install Additional Color Themes...",
        .file_icon => "Install Additional File Icon Themes...",
        .product_icon => "Install Additional Product Icon Themes...",
    };
}

fn appendThemeGroup(builder: *ItemBuilder, themes: []const WorkbenchTheme, label: []const u8) !void {
    if (themes.len == 0) return;
    try builder.addSeparator(label);
    for (themes) |theme| try builder.addTheme(theme);
}

fn appendColorGroups(builder: *ItemBuilder, allocator: Allocator, themes: []const WorkbenchTheme, scheme: ?ColorScheme) !void {
    var light: std.ArrayList(WorkbenchTheme) = .empty;
    var dark: std.ArrayList(WorkbenchTheme) = .empty;
    var high_contrast: std.ArrayList(WorkbenchTheme) = .empty;
    for (themes) |theme| switch (theme.theme_type) {
        .LIGHT => try light.append(allocator, theme),
        .DARK => try dark.append(allocator, theme),
        .HIGH_CONTRAST_DARK, .HIGH_CONTRAST_LIGHT => try high_contrast.append(allocator, theme),
    };
    support_sort.stable(WorkbenchTheme, light.items, {}, themeLessThan);
    support_sort.stable(WorkbenchTheme, dark.items, {}, themeLessThan);
    support_sort.stable(WorkbenchTheme, high_contrast.items, {}, themeLessThan);

    const groups = [_]struct { themes: []const WorkbenchTheme, label: []const u8 }{
        .{ .themes = light.items, .label = "light themes" },
        .{ .themes = dark.items, .label = "dark themes" },
        .{ .themes = high_contrast.items, .label = "high contrast themes" },
    };
    const order: [3]usize = if (scheme) |value| switch (value) {
        .DARK => .{ 1, 0, 2 },
        .HIGH_CONTRAST_DARK, .HIGH_CONTRAST_LIGHT => .{ 2, 0, 1 },
        else => .{ 0, 1, 2 },
    } else .{ 0, 1, 2 };
    for (order) |index| try appendThemeGroup(builder, groups[index].themes, groups[index].label);
}

// ---------------------------------------------------------------------------
// Try New Default Themes picker
// ---------------------------------------------------------------------------

const DefaultThemesPicker = struct {
    actions: *ThemesActions,
    allocator: Allocator,
    arena: std.heap.ArenaAllocator,
    service: *ThemeService,
    input: *IQuickInputService,
    configuration: *IConfigurationService,
    items: []const QuickPickItem = &.{},
    themes: []const WorkbenchTheme = &.{},
    previous_id: []const u8 = "",
    previous_type: ColorScheme = .DARK,
    active_id: ?[]const u8 = null,
    accepted: bool = false,

    fn create(owner: *ThemesActions, service: *ThemeService, input: *IQuickInputService, config: *IConfigurationService) !*DefaultThemesPicker {
        const allocator = owner.allocator;
        const picker = try allocator.create(DefaultThemesPicker);
        errdefer allocator.destroy(picker);
        picker.* = .{
            .actions = owner,
            .allocator = allocator,
            .arena = std.heap.ArenaAllocator.init(allocator),
            .service = service,
            .input = input,
            .configuration = config,
        };
        errdefer picker.destroyContents();
        try picker.build();
        return picker;
    }

    fn build(self: *DefaultThemesPicker) !void {
        const a = self.arena.allocator();
        const available = try self.service.getColorThemes(a);
        var themes: std.ArrayList(WorkbenchTheme) = .empty;
        for (available) |theme| {
            if (!isPinnedColorTheme(theme.id)) continue;
            try themes.append(a, theme);
        }
        const sorted = try a.dupe(WorkbenchTheme, themes.items);
        support_sort.stable(WorkbenchTheme, sorted, {}, themeLessThan);
        self.themes = sorted;

        var items: std.ArrayList(QuickPickItem) = .empty;
        for (sorted) |theme| {
            try items.append(a, .{ .item = .{
                .id = theme.id,
                .label = theme.label,
                .description = theme.description,
            } });
        }
        self.items = try items.toOwnedSlice(a);

        self.previous_type = self.service.getColorTheme().theme_type;
        self.previous_id = try a.dupe(u8, self.service.getActiveThemeId());
        const preferred_id = if (self.previous_type == .LIGHT or self.previous_type == .HIGH_CONTRAST_LIGHT)
            ThemeSettingDefaults.COLOR_THEME_LIGHT
        else
            ThemeSettingDefaults.COLOR_THEME_DARK;
        for (sorted) |theme| {
            if (std.mem.eql(u8, theme.id, preferred_id)) {
                self.active_id = theme.id;
                break;
            }
        }
    }

    fn destroyContents(self: *DefaultThemesPicker) void {
        self.arena.deinit();
    }

    fn destroy(self: *DefaultThemesPicker) void {
        self.destroyContents();
        self.allocator.destroy(self);
    }

    fn show(self: *DefaultThemesPicker) !void {
        self.actions.default_picker = self;
        try self.input.showSession(.{
            .items = self.items,
            .placeholder = "Pick a new default theme",
            .active_id = self.active_id,
        }, .{
            .context = self,
            .on_accept = onAccept,
            .on_hide = onHide,
            .on_active = onActive,
        });
    }

    fn themeById(self: *const DefaultThemesPicker, id: []const u8) ?WorkbenchTheme {
        for (self.themes) |theme| {
            if (std.mem.eql(u8, theme.id, id)) return theme;
        }
        return null;
    }

    fn onActive(context: *anyopaque, id: ?[]const u8) void {
        const picker: *DefaultThemesPicker = @ptrCast(@alignCast(context));
        const selected = id orelse return;
        const theme = picker.themeById(selected) orelse return;
        picker.service.setColorTheme(theme.id, .preview) catch |err|
            std.log.scoped(.themes).err("default theme preview failed: {s}", .{@errorName(err)});
    }

    fn onAccept(context: *anyopaque, _: []const u8, selection: []const []const u8) void {
        const picker: *DefaultThemesPicker = @ptrCast(@alignCast(context));
        if (selection.len == 0) return;
        const theme = picker.themeById(selection[0]) orelse return;
        picker.accepted = true;
        picker.service.setColorTheme(theme.id, .auto) catch |err|
            std.log.scoped(.themes).err("default theme selection failed: {s}", .{@errorName(err)});
        picker.configuration.updateResourceValue(ThemeSettings.PREFERRED_LIGHT_THEME, .{ .string = ThemeSettingDefaults.COLOR_THEME_LIGHT }, .{}, null) catch {};
        picker.configuration.updateResourceValue(ThemeSettings.PREFERRED_DARK_THEME, .{ .string = ThemeSettingDefaults.COLOR_THEME_DARK }, .{}, null) catch {};
        picker.input.hideSession(picker);
    }

    fn onHide(context: *anyopaque) void {
        const picker: *DefaultThemesPicker = @ptrCast(@alignCast(context));
        if (!picker.accepted) {
            picker.service.setColorTheme(picker.previous_id, null) catch |err|
                std.log.scoped(.themes).err("default theme restore failed: {s}", .{@errorName(err)});
        }
        if (picker.actions.default_picker == picker) picker.actions.default_picker = null;
        picker.destroy();
    }
};

test "themes contribution: pinned color themes sort first" {
    const themes = [_]WorkbenchTheme{
        .{ .id = "Zeta", .label = "Zeta", .theme_type = .DARK },
        .{ .id = ThemeSettingDefaults.COLOR_THEME_DARK, .label = "Dark 2026", .theme_type = .DARK },
        .{ .id = "Alpha", .label = "Alpha", .theme_type = .DARK },
        .{ .id = ThemeSettingDefaults.COLOR_THEME_LIGHT, .label = "Light 2026", .theme_type = .LIGHT },
    };
    var sorted = themes;
    support_sort.stable(WorkbenchTheme, &sorted, {}, themeLessThan);
    try std.testing.expectEqualStrings(ThemeSettingDefaults.COLOR_THEME_DARK, sorted[0].id);
    try std.testing.expectEqualStrings(ThemeSettingDefaults.COLOR_THEME_LIGHT, sorted[1].id);
    try std.testing.expectEqualStrings("Alpha", sorted[2].id);
    try std.testing.expectEqualStrings("Zeta", sorted[3].id);
}

test "themes contribution: descriptions match upstream defaults" {
    try std.testing.expectEqualStrings("Default Dark", themeDescription(.{ .id = ThemeSettingDefaults.COLOR_THEME_DARK, .label = "Dark 2026" }));
    try std.testing.expectEqualStrings("Default Light", themeDescription(.{ .id = ThemeSettingDefaults.COLOR_THEME_LIGHT, .label = "Light 2026" }));
    try std.testing.expectEqualStrings("", themeDescription(.{ .id = "vs-seti", .label = "vs-seti" }));
    try std.testing.expectEqualStrings("vs-seti", themeDescription(.{ .id = "vs-seti", .label = "Seti (Visual Studio Code)" }));
    try std.testing.expectEqualStrings("A themed description", themeDescription(.{ .id = "custom", .label = "Custom", .description = "A themed description" }));
}
