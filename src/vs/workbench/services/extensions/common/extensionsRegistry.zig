// Declarative extension scanner and contribution registry.
//
// Port of `extensionsRegistry.ts`. The platform scanner
// (`extensionsScannerService.zig`) owns the filesystem and manifest parsing;
// this registry extracts the languages, grammars, themes, icon themes,
// snippets and configuration defaults from those descriptions. The startup
// catalog retains immutable resources for workspace-only packages. The
// extension point registry owns live user snapshots and invokes handlers
// on startup and description deltas. Manifests are JSONC.
const std = @import("std");
const Allocator = std.mem.Allocator;

const Disposable = @import("../../../../base/common/lifecycle.zig").IDisposable;
const configuration = @import("../../../../platform/configuration/common/configuration.zig");

/// Zig ownership adaptation of IExtensionPointUser: retain only the
/// description identity and contribution payload needed by the handler.
/// The description registry can release a removed manifest independently.
pub const ExtensionPointUser = struct {
    description: struct {
        identifier: []const u8,
        location: []const u8,
        version: []const u8,
        display_name: ?[]const u8 = null,
        is_builtin: bool = false,
    },
    value: std.json.Value,

    fn sameExtension(a: ExtensionPointUser, b: ExtensionPointUser) bool {
        return std.ascii.eqlIgnoreCase(a.description.identifier, b.description.identifier) and
            std.mem.eql(u8, a.description.version, b.description.version) and
            std.mem.eql(u8, a.description.location, b.description.location);
    }
};

pub const ExtensionPointUserDelta = struct {
    added: []const ExtensionPointUser,
    removed: []const ExtensionPointUser,

    pub fn compute(a: Allocator, previous: []const ExtensionPointUser, current: []const ExtensionPointUser) !ExtensionPointUserDelta {
        var added: std.ArrayList(ExtensionPointUser) = .empty;
        errdefer added.deinit(a);
        var removed: std.ArrayList(ExtensionPointUser) = .empty;
        errdefer removed.deinit(a);
        for (current) |user| {
            for (previous) |old| {
                if (user.sameExtension(old)) break;
            } else try added.append(a, user);
        }
        for (previous) |user| {
            for (current) |next| {
                if (user.sameExtension(next)) break;
            } else try removed.append(a, user);
        }
        const owned_added = try added.toOwnedSlice(a);
        errdefer a.free(owned_added);
        return .{ .added = owned_added, .removed = try removed.toOwnedSlice(a) };
    }
};

pub const ExtensionPoint = struct {
    allocator: Allocator,
    name: []const u8,
    handler: ?Handler = null,
    users: ?Snapshot = null,
    previous: ?Snapshot = null,

    pub const Handler = struct {
        context: *anyopaque,
        handle: *const fn (*anyopaque, []const ExtensionPointUser, ExtensionPointUserDelta) anyerror!void,
    };

    const Snapshot = struct {
        arena: std.heap.ArenaAllocator,
        users: []const ExtensionPointUser,

        fn init(allocator: Allocator, users: []const ExtensionPointUser) !Snapshot {
            var arena = std.heap.ArenaAllocator.init(allocator);
            errdefer arena.deinit();
            const a = arena.allocator();
            const owned = try a.alloc(ExtensionPointUser, users.len);
            for (users, owned) |user, *copy| {
                copy.* = .{
                    .description = .{
                        .identifier = try a.dupe(u8, user.description.identifier),
                        .location = try a.dupe(u8, user.description.location),
                        .version = try a.dupe(u8, user.description.version),
                        .display_name = if (user.description.display_name) |name| try a.dupe(u8, name) else null,
                        .is_builtin = user.description.is_builtin,
                    },
                    .value = try configuration.cloneValue(a, user.value),
                };
            }
            return .{ .arena = arena, .users = owned };
        }
    };

    pub fn setHandler(self: *ExtensionPoint, handler: Handler) !Disposable {
        if (self.handler != null) return error.HandlerAlreadySet;
        self.handler = handler;
        self.handle();
        return Disposable.from(ExtensionPoint, self, clearHandler);
    }

    fn clearHandler(self: *ExtensionPoint) void {
        self.handler = null;
    }

    pub fn acceptUsers(self: *ExtensionPoint, users: []const ExtensionPointUser) !void {
        const next = try Snapshot.init(self.allocator, users);
        if (self.previous) |*old| old.arena.deinit();
        self.previous = self.users;
        self.users = next;
        self.handle();
    }

    fn handle(self: *ExtensionPoint) void {
        const handler = self.handler orelse return;
        const users = self.users orelse return;
        var scratch = std.heap.ArenaAllocator.init(self.allocator);
        defer scratch.deinit();
        const delta = ExtensionPointUserDelta.compute(scratch.allocator(), if (self.previous) |previous| previous.users else &.{}, users.users) catch |err| {
            std.log.err("Extension point {s}: {s}", .{ self.name, @errorName(err) });
            return;
        };
        handler.handle(handler.context, users.users, delta) catch |err| {
            std.log.err("Extension point {s}: {s}", .{ self.name, @errorName(err) });
        };
    }

    fn deinit(self: *ExtensionPoint) void {
        self.clearHandler();
        if (self.users) |*users| users.arena.deinit();
        if (self.previous) |*previous| previous.arena.deinit();
        self.allocator.free(self.name);
        self.allocator.destroy(self);
    }
};

pub const extensions_registry_id = @import("../../../../platform/instantiation/common/instantiation.zig").ServiceIdentifier(ExtensionsRegistry, "ExtensionsRegistry");

/// Window/host-owned instance of upstream ExtensionsRegistryImpl. Explicit
/// ownership replaces the process-global browser registry. Registration order
/// is significant (e.g. configurationDefaults before configuration).
pub const ExtensionsRegistry = struct {
    allocator: Allocator,
    extension_points: std.ArrayList(*ExtensionPoint) = .empty,

    // Native workspace manifests can be supplied before the extension host
    // exists. Expose their borrowed catalog to late consumers alongside the
    // live description snapshots retained by each point.
    catalog: ?*const Registry = null,
    on_did_change_catalog: @import("../../../../base/common/event.zig").Emitter(*const Registry),

    pub fn init(allocator: Allocator) ExtensionsRegistry {
        return .{ .allocator = allocator, .on_did_change_catalog = .init(allocator) };
    }

    pub fn setCatalog(self: *ExtensionsRegistry, catalog: *const Registry) void {
        if (self.catalog == catalog) return;
        self.catalog = catalog;
        self.on_did_change_catalog.fire(catalog) catch |err| std.log.err("Extension catalog update failed: {s}", .{@errorName(err)});
    }

    pub fn deinit(self: *ExtensionsRegistry) void {
        self.on_did_change_catalog.deinit();
        for (self.extension_points.items) |point| point.deinit();
        self.extension_points.deinit(self.allocator);
    }

    pub fn registerExtensionPoint(self: *ExtensionsRegistry, name: []const u8) !*ExtensionPoint {
        if (self.getExtensionPoint(name) != null) return error.DuplicateExtensionPoint;
        const point = try self.allocator.create(ExtensionPoint);
        errdefer self.allocator.destroy(point);
        point.* = .{ .allocator = self.allocator, .name = try self.allocator.dupe(u8, name) };
        errdefer self.allocator.free(point.name);
        try self.extension_points.append(self.allocator, point);
        return point;
    }

    pub fn getExtensionPoints(self: *const ExtensionsRegistry) []const *ExtensionPoint {
        return self.extension_points.items;
    }

    pub fn getExtensionPoint(self: *const ExtensionsRegistry, name: []const u8) ?*ExtensionPoint {
        for (self.extension_points.items) |point| {
            if (std.mem.eql(u8, point.name, name)) return point;
        }
        return null;
    }
};

test "ExtensionPoint: late handler, delta, replacement and disposal" {
    const a = std.testing.allocator;
    var registry = ExtensionsRegistry.init(a);
    defer registry.deinit();
    const point = try registry.registerExtensionPoint("fixture");
    try std.testing.expectError(error.DuplicateExtensionPoint, registry.registerExtensionPoint("fixture"));
    const Probe = struct {
        calls: usize = 0,
        added: usize = 0,
        removed: usize = 0,
        current: usize = 0,
        fn handle(context: *anyopaque, users: []const ExtensionPointUser, delta: ExtensionPointUserDelta) !void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.calls += 1;
            self.added = delta.added.len;
            self.removed = delta.removed.len;
            self.current = users.len;
        }
    };
    var probe: Probe = .{};
    const first: ExtensionPointUser = .{ .description = .{ .identifier = "Pub.One", .location = "/first", .version = "1" }, .value = .{ .string = "old" } };
    const second: ExtensionPointUser = .{ .description = .{ .identifier = "pub.two", .location = "/second", .version = "1" }, .value = .{ .string = "second" } };
    try point.acceptUsers(&.{first});
    const registration = try point.setHandler(.{ .context = &probe, .handle = Probe.handle });
    try std.testing.expectEqual(@as(usize, 1), probe.added);
    try std.testing.expectEqual(@as(usize, 0), probe.removed);
    try std.testing.expectError(error.HandlerAlreadySet, point.setHandler(.{ .context = &probe, .handle = Probe.handle }));
    var updated = first;
    updated.description.identifier = "pub.one";
    updated.description.version = "2";
    updated.value = .{ .string = "new" };
    try point.acceptUsers(&.{ updated, second });
    try std.testing.expectEqual(@as(usize, 2), probe.added);
    try std.testing.expectEqual(@as(usize, 1), probe.removed);
    try std.testing.expectEqual(@as(usize, 2), probe.current);
    try point.acceptUsers(&.{updated});
    try std.testing.expectEqual(@as(usize, 0), probe.added);
    try std.testing.expectEqual(@as(usize, 1), probe.removed);
    registration.dispose();
    try point.acceptUsers(&.{});
    try std.testing.expectEqual(@as(usize, 3), probe.calls);
}
const time_compat = @import("../../../../base/common/timeCompat.zig");
const configuration_models = @import("../../../../platform/configuration/common/configurationModels.zig");
const product = @import("../../../../platform/product/common/product.zig");
const scanner = @import("../../../../platform/extensionManagement/common/extensionsScannerService.zig");

pub const Language = struct {
    root: []const u8,
    id: []const u8,
    aliases: []const []const u8,
    extensions: []const []const u8,
    filenames: []const []const u8,
    filename_patterns: []const []const u8,
    mimetypes: []const []const u8 = &.{},
    first_line: ?[]const u8 = null,
    /// Path relative to `root`, or null.
    configuration: ?[]const u8,
};

const scopes = @import("../../textMate/common/TMScopeRegistry.zig");
pub const Grammar = scopes.Grammar;

pub const Theme = struct {
    root: []const u8,
    /// The contributed `id` (falls back to the path for unnamed themes).
    id: []const u8,
    /// `id`, else the NLS-resolved label: the value `workbench.colorTheme`
    /// stores, matching upstream `ColorThemeData.settingsId`.
    settings_id: []const u8,
    label: []const u8,
    ui_theme: []const u8,
    path: []const u8,
    /// Upstream `IThemeExtensionPoint.description`; usually absent for the
    /// built-in themes, so the picker falls back to the settings id.
    description: []const u8 = "",
    /// Owning extension identifier (`publisher.name`), matching upstream
    /// `ExtensionData.extensionId`. Used by the picker's manage action.
    extension_id: ?[]const u8 = null,
};

pub const IconTheme = struct {
    root: []const u8 = "",
    id: []const u8,
    /// NLS-resolved label, or the path basename when the contribution has no
    /// label (upstream `FileIconThemeData.fromExtensionTheme`).
    label: []const u8 = "",
    description: []const u8 = "",
    path: []const u8 = "",
    /// Owning extension identifier (`publisher.name`).
    extension_id: ?[]const u8 = null,
    data: ?std.json.Value = null,
};

pub const Snippet = struct {
    root: []const u8,
    language: []const u8,
    path: []const u8,
};

pub const Extension = struct {
    root: []const u8,
    identifier: []const u8,
    is_builtin: bool,
    is_workspace: bool = false,
    configuration_defaults: ?std.json.Value = null,

    pub fn id(self: Extension) []const u8 {
        return self.identifier[0 .. std.mem.lastIndexOfScalar(u8, self.identifier, '@') orelse self.identifier.len];
    }
};

pub const ScanError = error{
    InvalidManifest,
    MissingPackageJson,
};

pub const Registry = struct {
    allocator: Allocator,
    arena: std.heap.ArenaAllocator,
    extensions: []const Extension,
    languages: []const Language,
    grammars: []const Grammar,
    themes: []const Theme,
    icon_themes: []const IconTheme = &.{},
    snippets: []const Snippet,

    pub fn deinit(self: *Registry) void {
        self.arena.deinit();
    }

    /// Returns the primary contribution for `id`. VS Code merges every
    /// contribution with the same language id; the one carrying the
    /// `configuration` file is the primary definition, so it must win even
    /// when an earlier extension (for example the bundled `copilot` manifest)
    /// also contributes the same language without a configuration.
    pub fn language(self: *const Registry, id: []const u8) ?Language {
        var fallback: ?Language = null;
        for (self.languages) |item| {
            if (!std.mem.eql(u8, item.id, id)) continue;
            if (item.configuration != null) return item;
            if (fallback == null) fallback = item;
        }
        return fallback;
    }

    pub fn grammarForLanguage(self: *const Registry, id: []const u8) ?Grammar {
        return scopes.forLanguage(self.grammars, id);
    }

    pub fn theme(self: *const Registry, id: []const u8) ?Theme {
        for (self.themes) |item| {
            if (std.mem.eql(u8, item.id, id) or std.mem.eql(u8, item.label, id)) return item;
        }
        return null;
    }

    pub fn extensionForRoot(self: *const Registry, root: []const u8) ?Extension {
        for (self.extensions) |item| {
            if (std.mem.eql(u8, item.root, root)) return item;
        }
        return null;
    }

    pub fn hasWorkspaceExtension(self: *const Registry, identifier: []const u8) bool {
        const needle = identifier[0 .. std.mem.lastIndexOfScalar(u8, identifier, '@') orelse identifier.len];
        for (self.extensions) |item| {
            if (item.is_workspace and std.ascii.eqlIgnoreCase(item.id(), needle)) return true;
        }
        return false;
    }
};

const Contributions = struct {
    extensions: *std.ArrayList(Extension),
    languages: *std.ArrayList(Language),
    grammars: *std.ArrayList(Grammar),
    themes: *std.ArrayList(Theme),
    icon_themes: *std.ArrayList(IconTheme),
    snippets: *std.ArrayList(Snippet),
};

/// Scans `roots` and extracts their declarative contributions.
///
/// A root that is itself an extension (its `package.json` has `name`,
/// `version` and `engines.vscode`) is scanned as one extension. A root
/// without a valid extension manifest is treated as a directory of
/// extensions, like upstream's location scan: its direct child directories
/// with a `package.json` are scanned in location order. Missing roots and
/// invalid manifests are skipped: a bundled fixture may be absent in a
/// checkout without `vscode`.
///
/// This is a convenience wrapper around the platform scanner for tests and
/// one-off roots. Callers that already own scanned descriptions (the
/// workbench extension service) use `scanDescriptions` so each manifest is
/// parsed once.
pub fn scan(allocator: Allocator, io: std.Io, roots: []const []const u8) !Registry {
    const extensions = try scanner.scanExtensionsFromRoots(allocator, io, roots, .system);
    defer {
        for (extensions) |*extension| extension.deinit(allocator);
        allocator.free(extensions);
    }
    const descriptions = try allocator.alloc(*const scanner.ScannedExtension, extensions.len);
    defer allocator.free(descriptions);
    for (extensions, 0..) |*extension, index| descriptions[index] = extension;
    return scanDescriptions(allocator, io, descriptions);
}

/// Extracts the declarative contributions of already-scanned extensions.
/// Contribution strings are copied into the registry arena; the descriptions
/// are only borrowed for the duration of the call. Invalid manifests are
/// already filtered by the scanner.
pub fn scanDescriptions(
    allocator: Allocator,
    io: std.Io,
    extensions: []const *const scanner.ScannedExtension,
) !Registry {
    return scanWorkspaceDescriptions(allocator, io, extensions, extensions, &.{});
}

fn lowerId(allocator: Allocator, id: []const u8) ![]const u8 {
    const copy = try allocator.alloc(u8, id.len);
    for (id, copy) |ch, *out| out.* = std.ascii.toLower(ch);
    return copy;
}

/// Minecode also discovers declarative extensions in each startup workspace
/// folder. Matching VS Code's `dedupExtensions` (`system < user < workspace`),
/// workspace extensions overwrite enabled installed extensions with the same
/// identifier, while explicitly disabled profile IDs remain disabled. Within
/// the workspace the first folder providing an ID wins.
pub fn scanWorkspaceDescriptions(
    allocator: Allocator,
    io: std.Io,
    enabled: []const *const scanner.ScannedExtension,
    installed: []const *const scanner.ScannedExtension,
    folders: []const []const u8,
) !Registry {
    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    const scratch = arena.allocator();

    var registry_extensions: std.ArrayList(Extension) = .empty;
    var languages: std.ArrayList(Language) = .empty;
    var grammars: std.ArrayList(Grammar) = .empty;
    var themes: std.ArrayList(Theme) = .empty;
    var icon_themes: std.ArrayList(IconTheme) = .empty;
    var snippets: std.ArrayList(Snippet) = .empty;
    const contributions: Contributions = .{
        .extensions = &registry_extensions,
        .languages = &languages,
        .grammars = &grammars,
        .themes = &themes,
        .icon_themes = &icon_themes,
        .snippets = &snippets,
    };

    if (folders.len > 0) {
        var enabled_ids = std.StringHashMap(void).init(scratch);
        for (enabled) |extension| try enabled_ids.put(try lowerId(scratch, extension.identifier), {});

        var disabled_ids = std.StringHashMap(void).init(scratch);
        for (installed) |extension| {
            const key = try lowerId(scratch, extension.identifier);
            if (!enabled_ids.contains(key)) try disabled_ids.put(key, {});
        }

        var workspace_ids = std.StringHashMap(void).init(scratch);
        var workspace_extensions: std.ArrayList(scanner.ScannedExtension) = .empty;
        defer {
            for (workspace_extensions.items) |*extension| extension.deinit(allocator);
            workspace_extensions.deinit(allocator);
        }

        for (folders) |folder| {
            const location = try std.fs.path.join(scratch, &.{ folder, product.data_folder_name, "extensions" });
            const local = try scanner.scanExtensionsFromLocation(allocator, io, location, .user);
            var taken: usize = 0;
            errdefer {
                for (local[taken..]) |*extension| extension.deinit(allocator);
                allocator.free(local);
            }
            for (local) |*extension| {
                const key = try lowerId(scratch, extension.identifier);
                if (disabled_ids.contains(key) or workspace_ids.contains(key)) {
                    extension.deinit(allocator);
                    taken += 1;
                    continue;
                }
                try workspace_extensions.append(allocator, extension.*);
                taken += 1;
                try workspace_ids.put(key, {});
            }
            allocator.free(local);
        }

        for (enabled) |extension| {
            const key = try lowerId(scratch, extension.identifier);
            if (workspace_ids.contains(key)) continue;
            try collectContributions(allocator, io, scratch, extension, contributions, .installed);
        }
        for (workspace_extensions.items) |*extension| {
            try collectContributions(allocator, io, scratch, extension, contributions, .workspace);
        }
    } else {
        for (enabled) |extension| try collectContributions(allocator, io, scratch, extension, contributions, .installed);
    }

    try scopes.resolveInjections(scratch, grammars.items);
    return .{
        .allocator = allocator,
        .arena = arena,
        .extensions = try registry_extensions.toOwnedSlice(scratch),
        .languages = try languages.toOwnedSlice(scratch),
        .grammars = try grammars.toOwnedSlice(scratch),
        .themes = try themes.toOwnedSlice(scratch),
        .icon_themes = try icon_themes.toOwnedSlice(scratch),
        .snippets = try snippets.toOwnedSlice(scratch),
    };
}

fn collectContributions(
    _: Allocator,
    io: std.Io,
    scratch: Allocator,
    extension_description: *const scanner.ScannedExtension,
    contributions: Contributions,
    origin: enum { installed, workspace },
) !void {
    const absolute = extension_description.location;
    const object = switch (extension_description.manifest.value) {
        .object => |object| object,
        else => return,
    };
    const identifier = try std.fmt.allocPrint(scratch, "{s}@{s}", .{ extension_description.identifier, extension_description.version });
    const root_copy = try scratch.dupe(u8, absolute);
    const extension = try contributions.extensions.addOne(scratch);
    extension.* = .{
        .root = root_copy,
        .identifier = identifier,
        .is_builtin = extension_description.extension_type == .system,
        .is_workspace = origin == .workspace,
    };

    const contributes = object.get("contributes") orelse return;
    if (contributes != .object) return;
    const points = contributes.object;
    if (origin == .installed) {
        if (points.get("configurationDefaults")) |defaults| {
            if (defaults == .object)
                extension.configuration_defaults = try @import("../../../../platform/configuration/common/configuration.zig").cloneValue(scratch, defaults);
        }
    }

    if (points.get("languages")) |items| try contributions.languages.appendSlice(scratch, try collectLanguages(scratch, root_copy, items));
    if (points.get("grammars")) |items| try contributions.grammars.appendSlice(scratch, try collectGrammars(scratch, root_copy, items));
    if (points.get("themes")) |items| try contributions.themes.appendSlice(scratch, try collectThemes(scratch, io, root_copy, extension_description.identifier, items));
    if (points.get("iconThemes")) |items| try contributions.icon_themes.appendSlice(scratch, try collectIconThemes(scratch, io, root_copy, extension_description.identifier, items));
    if (points.get("snippets")) |items| try contributions.snippets.appendSlice(scratch, try collectSnippets(scratch, root_copy, items));
}

pub fn collectLanguages(a: Allocator, root: []const u8, items: std.json.Value) ![]const Language {
    var languages: std.ArrayList(Language) = .empty;
    if (items == .array) {
        for (items.array.items) |item| {
            if (item != .object) continue;
            const language = item.object;
            const id = stringField(language, "id") orelse continue;
            try languages.append(a, .{
                .root = try a.dupe(u8, root),
                .id = try a.dupe(u8, id),
                .aliases = try stringArray(a, language, "aliases"),
                .extensions = try stringArray(a, language, "extensions"),
                .filenames = try stringArray(a, language, "filenames"),
                .first_line = if (stringField(language, "firstLine")) |pattern| try a.dupe(u8, pattern) else null,
                .mimetypes = try stringArray(a, language, "mimetypes"),
                .filename_patterns = try stringArray(a, language, "filenamePatterns"),
                .configuration = if (stringField(language, "configuration")) |path| try a.dupe(u8, path) else null,
            });
        }
    }
    return languages.toOwnedSlice(a);
}

// TextMateTokenizationFeatureImpl's asStringArray accepts an explicit empty
// list, but falls back for the entire field if any selector is invalid.
fn bracketSelectors(a: Allocator, grammar: std.json.ObjectMap, name: []const u8, fallback: []const []const u8) ![]const []const u8 {
    const value = grammar.get(name) orelse return fallback;
    if (value != .array) return fallback;
    for (value.array.items) |item| if (item != .string) return fallback;
    return stringArray(a, grammar, name);
}

pub fn collectGrammars(a: Allocator, root: []const u8, items: std.json.Value) ![]const Grammar {
    var grammars: std.ArrayList(Grammar) = .empty;
    if (items == .array) {
        for (items.array.items) |item| {
            if (item != .object) continue;
            const grammar = item.object;
            const language = stringField(grammar, "language") orelse "";
            const scope = stringField(grammar, "scopeName") orelse continue;
            const path = stringField(grammar, "path") orelse continue;
            try grammars.append(a, .{
                .root = try a.dupe(u8, root),
                .language = try a.dupe(u8, language),
                .scope = try a.dupe(u8, scope),
                .location = try std.fs.path.join(a, &.{ root, path }),
                .inject_to = try stringArray(a, grammar, "injectTo"),
                .balanced_bracket_selectors = try bracketSelectors(a, grammar, "balancedBracketScopes", scopes.default_balanced_bracket_selectors),
                .unbalanced_bracket_selectors = try bracketSelectors(a, grammar, "unbalancedBracketScopes", &.{}),
                .path = try a.dupe(u8, path),
            });
        }
    }
    return grammars.toOwnedSlice(a);
}

/// Used by the installed catalog and the live theme registry.
pub fn collectThemes(a: Allocator, io: std.Io, root: []const u8, extension_id: []const u8, items: std.json.Value) ![]const Theme {
    var temporary_arena = std.heap.ArenaAllocator.init(a);
    defer temporary_arena.deinit();
    const temporary = temporary_arena.allocator();
    var themes: std.ArrayList(Theme) = .empty;
    if (items == .array and items.array.items.len > 0) {
        const nls = try loadNlsForLabels(io, temporary, root, items);
        for (items.array.items) |item| {
            if (item != .object) continue;
            const theme = item.object;
            const path = stringField(theme, "path") orelse continue;
            const ui_theme = stringField(theme, "uiTheme") orelse continue;
            const contributed_id = stringField(theme, "id");
            const label = resolveNls(nls, stringField(theme, "label") orelse "");
            try themes.append(a, .{
                .root = try a.dupe(u8, root),
                .id = try a.dupe(u8, contributed_id orelse path),
                .settings_id = try a.dupe(u8, contributed_id orelse if (label.len > 0) label else path),
                .label = try a.dupe(u8, label),
                .ui_theme = try a.dupe(u8, ui_theme),
                .path = try a.dupe(u8, path),
                .description = try a.dupe(u8, stringField(theme, "description") orelse ""),
                .extension_id = if (extension_id.len > 0) try a.dupe(u8, extension_id) else null,
            });
        }
    }
    return themes.toOwnedSlice(a);
}

pub fn collectIconThemes(a: Allocator, io: std.Io, root: []const u8, extension_id: []const u8, items: std.json.Value) ![]const IconTheme {
    var temporary_arena = std.heap.ArenaAllocator.init(a);
    defer temporary_arena.deinit();
    const temporary = temporary_arena.allocator();
    var themes: std.ArrayList(IconTheme) = .empty;
    if (items == .array and items.array.items.len > 0) {
        const nls = try loadNlsForLabels(io, temporary, root, items);
        for (items.array.items) |item| {
            if (item != .object) continue;
            const icon_theme = item.object;
            const id = stringField(icon_theme, "id") orelse continue;
            const relative = stringField(icon_theme, "path") orelse continue;
            const label = blk: {
                const raw = stringField(icon_theme, "label") orelse break :blk std.fs.path.basename(relative);
                const resolved = resolveNls(nls, raw);
                break :blk if (resolved.len > 0) resolved else std.fs.path.basename(relative);
            };
            try themes.append(a, .{
                .root = try a.dupe(u8, root),
                .id = try a.dupe(u8, id),
                .label = try a.dupe(u8, label),
                .description = try a.dupe(u8, stringField(icon_theme, "description") orelse ""),
                .path = try a.dupe(u8, relative),
                .extension_id = if (extension_id.len > 0) try a.dupe(u8, extension_id) else null,
                .data = null,
            });
        }
    }
    return themes.toOwnedSlice(a);
}

pub fn loadIconThemeData(a: Allocator, io: std.Io, theme: IconTheme) ?std.json.Value {
    if (theme.data) |data| return data;
    if (theme.path.len == 0) return null;
    var temporary_arena = std.heap.ArenaAllocator.init(a);
    defer temporary_arena.deinit();
    const temporary = temporary_arena.allocator();
    const path = std.fs.path.join(temporary, &.{ theme.root, theme.path }) catch return null;
    const raw = std.Io.Dir.cwd().readFileAlloc(io, path, temporary, .limited(8 * 1024 * 1024)) catch return null;
    const json = configuration_models.stripJsoncCow(temporary, raw) catch return null;
    const data = std.json.parseFromSliceLeaky(std.json.Value, a, json.slice, .{ .allocate = .alloc_always }) catch return null;
    return if (data == .object) data else null;
}

/// Shared snippet contribution parsing for the startup catalog and the
/// registered snippets extension point.
pub fn collectSnippets(a: Allocator, root: []const u8, items: std.json.Value) ![]const Snippet {
    if (items != .array) return &.{};
    var snippets: std.ArrayList(Snippet) = .empty;
    for (items.array.items) |item| {
        if (item != .object) continue;
        const language = stringField(item.object, "language") orelse continue;
        const path = stringField(item.object, "path") orelse continue;
        try snippets.append(a, .{ .root = try a.dupe(u8, root), .language = try a.dupe(u8, language), .path = try a.dupe(u8, path) });
    }
    return snippets.toOwnedSlice(a);
}

/// Loads `package.nls.json` for a contribution array when any entry's `label`
/// is an NLS key. VS Code manifests store theme and icon-theme labels as
/// `%nlsKey%`; the map is owned by `temporary`.
fn loadNlsForLabels(io: std.Io, temporary: Allocator, root: []const u8, items: std.json.Value) !?std.json.ObjectMap {
    if (items != .array) return null;
    var needs_nls = false;
    for (items.array.items) |item| {
        if (item != .object) continue;
        const raw_label = stringField(item.object, "label") orelse continue;
        if (raw_label.len >= 3 and raw_label[0] == '%' and raw_label[raw_label.len - 1] == '%') {
            needs_nls = true;
            break;
        }
    }
    if (!needs_nls) return null;
    const nls_path = try std.fs.path.join(temporary, &.{ root, "package.nls.json" });
    const nls_text = std.Io.Dir.cwd().readFileAlloc(io, nls_path, temporary, .unlimited) catch return null;
    const nls_value = std.json.parseFromSliceLeaky(std.json.Value, temporary, nls_text, .{}) catch return null;
    return if (nls_value == .object) nls_value.object else null;
}

fn resolveNls(nls: ?std.json.ObjectMap, raw: []const u8) []const u8 {
    if (raw.len < 3 or raw[0] != '%' or raw[raw.len - 1] != '%') return raw;
    const map = nls orelse return raw;
    const key = raw[1 .. raw.len - 1];
    const value = map.get(key) orelse return raw;
    return switch (value) {
        .string => |text| text,
        else => raw,
    };
}

fn stringField(object: std.json.ObjectMap, name: []const u8) ?[]const u8 {
    const value = object.get(name) orelse return null;
    if (value != .string) return null;
    return value.string;
}

fn stringArray(allocator: Allocator, object: std.json.ObjectMap, name: []const u8) ![]const []const u8 {
    var result: std.ArrayList([]const u8) = .empty;
    const value = object.get(name) orelse return &.{};
    if (value != .array) return &.{};
    for (value.array.items) |item| {
        if (item != .string) continue;
        try result.append(allocator, try allocator.dupe(u8, item.string));
    }
    return result.toOwnedSlice(allocator);
}

test "TextMate bracket scope defaults distinguish empty and invalid arrays" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const items = try std.json.parseFromSliceLeaky(std.json.Value, a,
        \\[
        \\  {"scopeName":"source.a","path":"a.json"},
        \\  {"scopeName":"source.b","path":"b.json","balancedBracketScopes":[]},
        \\  {"scopeName":"source.c","path":"c.json","balancedBracketScopes":["a",1],"unbalancedBracketScopes":["b",null]},
        \\  {"scopeName":"source.d","path":"d.json","balancedBracketScopes":"a","unbalancedBracketScopes":true}
        \\]
    , .{});
    const grammars = try collectGrammars(a, "", items);
    try std.testing.expectEqual(4, grammars.len);
    for (grammars, 0..) |grammar, index| {
        try std.testing.expectEqual(0, grammar.unbalanced_bracket_selectors.len);
        if (index == 1) {
            try std.testing.expectEqual(0, grammar.balanced_bracket_selectors.len);
        } else {
            try std.testing.expectEqual(1, grammar.balanced_bracket_selectors.len);
            try std.testing.expectEqualStrings("*", grammar.balanced_bracket_selectors[0]);
        }
    }
}

test "declarative scanner reads markdown-basics and theme-defaults" {
    const allocator = std.testing.allocator;
    var registry = try scan(allocator, std.testing.io, &.{
        "vscode/extensions/markdown-basics",
        "vscode/extensions/theme-defaults",
    });
    defer registry.deinit();
    if (registry.languages.len == 0) return error.SkipZigTest;

    const markdown = registry.language("markdown") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("markdown", markdown.id);
    try std.testing.expect(markdown.configuration != null);
    try std.testing.expect(std.mem.endsWith(u8, markdown.configuration.?, "language-configuration.json"));

    const grammar = registry.grammarForLanguage("markdown") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("text.html.markdown", grammar.scope);

    const theme = registry.theme("Dark+") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("vs-dark", theme.ui_theme);
    try std.testing.expect(std.mem.endsWith(u8, theme.path, "dark_plus.json"));
    try std.testing.expectEqualStrings("vscode.theme-defaults", theme.extension_id.?);

    const icons = registry.icon_themes[0];
    try std.testing.expectEqualStrings("vs-minimal", icons.id);
    try std.testing.expectEqualStrings("Minimal (Visual Studio Code)", icons.label);
    try std.testing.expectEqualStrings("vscode.theme-defaults", icons.extension_id.?);
}

test "declarative scanner resolves theme and icon theme metadata" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "themed");
    try writeTestManifest(&tmp, io, "themed",
        \\{
        \\  "name": "themed",
        \\  "version": "1.0.0",
        \\  "publisher": "example",
        \\  "engines": { "vscode": "*" },
        \\  "contributes": {
        \\    "themes": [
        \\      { "id": "example-dark", "label": "%dark%", "description": "A dark theme", "uiTheme": "vs-dark", "path": "./dark.json" }
        \\    ],
        \\    "iconThemes": [
        \\      { "id": "example-icons", "label": "%icons%", "path": "./icons.json" },
        \\      { "id": "example-unlabeled", "path": "./icons2.json" }
        \\    ]
        \\  }
        \\}
    );
    var nls_file = try tmp.dir.createFile(io, "themed/package.nls.json", .{});
    defer nls_file.close(io);
    try nls_file.writeStreamingAll(io, "{\"dark\":\"Example Dark\",\"icons\":\"Example Icons\"}");

    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &buffer);
    const root = try std.fs.path.join(allocator, &.{ buffer[0..root_len], "themed" });
    defer allocator.free(root);

    var registry = try scan(allocator, io, &.{root});
    defer registry.deinit();

    try std.testing.expectEqual(@as(usize, 1), registry.themes.len);
    const theme = registry.themes[0];
    try std.testing.expectEqualStrings("Example Dark", theme.label);
    try std.testing.expectEqualStrings("example-dark", theme.settings_id);
    try std.testing.expectEqualStrings("A dark theme", theme.description);
    try std.testing.expectEqualStrings("example.themed", theme.extension_id.?);

    try std.testing.expectEqual(@as(usize, 2), registry.icon_themes.len);
    try std.testing.expectEqualStrings("Example Icons", registry.icon_themes[0].label);
    try std.testing.expectEqualStrings("icons2.json", registry.icon_themes[1].label);
    try std.testing.expectEqualStrings("example.themed", registry.icon_themes[0].extension_id.?);
}

test "declarative scanner reads a directory of bundled extensions" {
    const allocator = std.testing.allocator;
    var registry = try scan(allocator, std.testing.io, &.{"vscode/extensions"});
    defer registry.deinit();
    if (registry.extensions.len == 0) return error.SkipZigTest;

    // A full checkout also contains the `copilot` manifest, which contributes
    // `markdown` without a configuration. The scanner must still select the
    // markdown-basics contribution so the language configuration and grammar
    // keep working.
    const markdown = registry.language("markdown") orelse return error.TestUnexpectedResult;
    try std.testing.expect(markdown.configuration != null);
    try std.testing.expect(std.mem.endsWith(u8, markdown.root, "markdown-basics"));

    const grammar = registry.grammarForLanguage("markdown") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("text.html.markdown", grammar.scope);
    try std.testing.expect(std.mem.endsWith(u8, grammar.root, "markdown-basics"));

    const theme = registry.theme("Dark+") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("vs-dark", theme.ui_theme);
}

test "declarative scanner keeps duplicate language contributions and selects the configured one" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "first");
    try tmp.dir.createDirPath(io, "second");
    try tmp.dir.createDirPath(io, "third");
    try writeTestManifest(&tmp, io, "first",
        \\{
        \\  "name": "markdown-copy",
        \\  "version": "1.0.0",
        \\  "publisher": "example",
        \\  "engines": { "vscode": "*" },
        \\  "contributes": {
        \\    "languages": [
        \\      { "id": "markdown", "extensions": [".copy"] }
        \\    ]
        \\  }
        \\}
    );
    try writeTestManifest(&tmp, io, "second",
        \\{
        \\  "name": "markdown-basics",
        \\  "version": "1.0.0",
        \\  "publisher": "example",
        \\  "engines": { "vscode": "*" },
        \\  "contributes": {
        \\    "languages": [
        \\      {
        \\        "id": "markdown",
        \\        "extensions": [".md"],
        \\        "configuration": "./language-configuration.json"
        \\      }
        \\    ]
        \\  }
        \\}
    );
    try writeTestManifest(&tmp, io, "third",
        \\{
        \\  "name": "markdown-grammar",
        \\  "version": "1.0.0",
        \\  "publisher": "example",
        \\  "engines": { "vscode": "*" },
        \\  "contributes": {
        \\    "grammars": [
        \\      {
        \\        "language": "markdown",
        \\        "scopeName": "text.html.markdown",
        \\        "path": "./syntaxes/markdown.tmLanguage.json"
        \\      }
        \\    ]
        \\  }
        \\}
    );

    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPath(io, &path_buffer);
    var registry = try scan(allocator, std.testing.io, &.{path_buffer[0..path_len]});
    defer registry.deinit();

    try std.testing.expectEqual(@as(usize, 3), registry.extensions.len);
    try std.testing.expectEqual(@as(usize, 2), registry.languages.len);

    const markdown = registry.language("markdown") orelse return error.TestUnexpectedResult;
    try std.testing.expect(markdown.configuration != null);
    try std.testing.expect(std.mem.endsWith(u8, markdown.root, "second"));

    // The grammar comes from a third extension. Consumers must resolve its
    // path against `grammar.root`, not the language contribution's root.
    const grammar = registry.grammarForLanguage("markdown") orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.endsWith(u8, grammar.root, "third"));
}

fn writeTestManifest(tmp: *std.testing.TmpDir, io: std.Io, directory: []const u8, text: []const u8) !void {
    const path = try std.fs.path.join(std.testing.allocator, &.{ directory, "package.json" });
    defer std.testing.allocator.free(path);
    var file = try tmp.dir.createFile(io, path, .{});
    defer file.close(io);
    try file.writeStreamingAll(io, text);
}

test "declarative scanner resolves include scopes and Markdown math injections" {
    const roots = &.{ "vscode/extensions/markdown-basics", "vscode/extensions/markdown-math", "vscode/extensions/yaml" };
    std.Io.Dir.cwd().access(std.testing.io, roots[0], .{}) catch return error.SkipZigTest;
    var registry = try scan(std.testing.allocator, std.testing.io, roots);
    defer registry.deinit();
    const included = scopes.forScope(registry.grammars, "source.yaml.1.2") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 0), included.language.len);
    const markdown = registry.grammarForLanguage("markdown") orelse return error.TestUnexpectedResult;
    try std.testing.expect(markdown.injections.len >= 2);
    for (markdown.injections) |scope| try std.testing.expect(scopes.forScope(registry.grammars, scope) != null);
}

test "declarative scanner marks user descriptions and extracts their contributions" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "pub.user-extension-1.0.0");
    var manifest_path: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(std.testing.io, &manifest_path);
    const root = manifest_path[0..length];
    const extension_root = try std.fs.path.join(allocator, &.{ root, "pub.user-extension-1.0.0" });
    defer allocator.free(extension_root);
    try writeTestManifestKind(&tmp, "pub.user-extension-1.0.0",
        \\{
        \\  "name": "user-extension",
        \\  "publisher": "pub",
        \\  "version": "1.0.0",
        \\  "engines": { "vscode": "*" },
        \\  "contributes": {
        \\    "languages": [{ "id": "user-lang", "extensions": [".user"] }],
        \\    "snippets": [{ "language": "user-lang", "path": "./snippets.json" }],
        \\    "configurationDefaults": { "editor.tabSize": 3 }
        \\  }
        \\}
    );

    const scanned = try scanner.scanExtensionsFromRoots(allocator, std.testing.io, &.{extension_root}, .user);
    defer {
        for (scanned) |*extension| extension.deinit(allocator);
        allocator.free(scanned);
    }
    try std.testing.expectEqual(@as(usize, 1), scanned.len);

    const descriptions = try allocator.alloc(*const scanner.ScannedExtension, scanned.len);
    defer allocator.free(descriptions);
    for (scanned, 0..) |*extension, index| descriptions[index] = extension;

    var registry = try scanDescriptions(allocator, std.testing.io, descriptions);
    defer registry.deinit();

    try std.testing.expectEqual(@as(usize, 1), registry.extensions.len);
    try std.testing.expect(!registry.extensions[0].is_builtin);
    try std.testing.expectEqualStrings("pub.user-extension@1.0.0", registry.extensions[0].identifier);
    try std.testing.expect(registry.language("user-lang") != null);
    try std.testing.expectEqual(@as(usize, 1), registry.snippets.len);
    try std.testing.expect(registry.extensions[0].configuration_defaults != null);
}

test "declarative scanner records icon theme paths without parsing JSON eagerly" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "ext/icons");
    try writeTestManifestKind(&tmp, "ext",
        \\{
        \\  "name": "lazy-icons",
        \\  "publisher": "pub",
        \\  "version": "1.0.0",
        \\  "engines": { "vscode": "*" },
        \\  "contributes": {
        \\    "iconThemes": [{ "id": "lazy-icon-theme", "path": "./icons/theme.json" }]
        \\  }
        \\}
    );
    try tmp.dir.writeFile(io, .{
        .sub_path = "ext/icons/theme.json",
        .data = "{ /* comment */ \"iconDefinitions\": { \"_zig\": { \"fontColor\": \"#123456\" } }, \"fileExtensions\": { \"zig\": \"_zig\" } }",
    });

    const ext_root = try tmp.dir.realPathFileAlloc(io, "ext", allocator);
    defer allocator.free(ext_root);
    var registry = try scan(allocator, io, &.{ext_root});
    defer registry.deinit();

    try std.testing.expectEqual(@as(usize, 1), registry.icon_themes.len);
    try std.testing.expectEqualStrings("lazy-icon-theme", registry.icon_themes[0].id);
    try std.testing.expectEqualStrings("./icons/theme.json", registry.icon_themes[0].path);
    try std.testing.expect(registry.icon_themes[0].data == null);

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const loaded = loadIconThemeData(arena.allocator(), io, registry.icon_themes[0]) orelse return error.TestUnexpectedResult;
    try std.testing.expect(loaded == .object);
    try std.testing.expect(loaded.object.get("iconDefinitions") != null);
}

fn writeTestManifestKind(tmp: *std.testing.TmpDir, directory: []const u8, text: []const u8) !void {
    const path = try std.fs.path.join(std.testing.allocator, &.{ directory, "package.json" });
    defer std.testing.allocator.free(path);
    var file = try tmp.dir.createFile(std.testing.io, path, .{});
    defer file.close(std.testing.io);
    try file.writeStreamingAll(std.testing.io, text);
}
