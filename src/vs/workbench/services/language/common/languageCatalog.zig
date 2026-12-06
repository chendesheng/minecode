// Workbench-owned language catalog.
//
// Terminal adaptation for the editor/workbench boundary: upstream registers
// built-in and contributed language extension points in
// `WorkbenchLanguageService` and loads every `language-configuration.json`
// through `languageConfigurationExtensionPoint.ts`. The terminal port keeps
// one `LanguageService` per shared editor document, so this owner prepares the
// catalog data once and the document applies it through the narrow
// `LanguageCatalog` contract in `editor/common/services/languageCatalog.zig`.
//
// The catalog also registers contributed TextMate grammars with the workbench
// tokenization feature (migration order 1 moved grammar ownership here), so
// the editor never reads extension manifests, grammar files or language
// configuration files.
//
// Lifetime: configurations live in the window catalog arena. Installed
// language definitions are replaced through the extension point; consumers
// copy their registrations during the synchronous change event before the
// previous definition arena is released.
const std = @import("std");
const Allocator = std.mem.Allocator;

const editor_catalog = @import("../../../../editor/common/services/languageCatalog.zig");
const language_configuration = @import("../../../../editor/common/languages/languageConfiguration.zig");
const LanguageConfiguration = language_configuration.LanguageConfiguration;
const languages = @import("../../../../editor/common/languages/language.zig");
const ILanguageExtensionPoint = languages.ILanguageExtensionPoint;
const LanguageService = @import("../../../../editor/common/services/languageService.zig").LanguageService;
const extensions_registry = @import("../../extensions/common/extensionsRegistry.zig");
const language_config_point = @import("languageConfigurationExtensionPoint.zig");
const bundled = @import("bundledLanguages.zig");
const text_mate = @import("../../textMate/browser/textMateTokenizationFeature.zig");

pub const WorkbenchLanguageCatalog = struct {
    allocator: Allocator,
    io: std.Io,
    arena: std.heap.ArenaAllocator,
    registry: ?*const extensions_registry.Registry = null,
    installed_languages: ?[]const extensions_registry.Language = null,
    installed_arena: std.heap.ArenaAllocator,
    languages_handler: @import("../../../../base/common/lifecycle.zig").IDisposable = .none,
    on_did_change: @import("../../../../base/common/event.zig").Emitter(void),
    on_will_dispose: @import("../../../../base/common/event.zig").Emitter(void),
    grammar_point: text_mate.GrammarExtensionPoint,
    bundled_languages: []const ILanguageExtensionPoint = &.{},
    contributed_languages: []const ILanguageExtensionPoint = &.{},
    configurations: []const ConfigurationEntry = &.{},
    interface_value: editor_catalog.LanguageCatalog = undefined,

    const ConfigurationSource = union(enum) {
        /// JSONC text loaded from a contributed `language-configuration.json`
        /// or the embedded bundled asset.
        text: []const u8,
        /// Configurations synthesized for languages without an upstream
        /// configuration file (comment tokens, brackets, folding rules).
        value: LanguageConfiguration,
    };

    const ConfigurationEntry = struct {
        language_id: []const u8,
        source: ConfigurationSource,
    };

    pub fn create(allocator: Allocator, io: std.Io) !*WorkbenchLanguageCatalog {
        const self = try allocator.create(WorkbenchLanguageCatalog);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .io = io,
            .arena = std.heap.ArenaAllocator.init(allocator),
            .installed_arena = .init(allocator),
            .on_did_change = .init(allocator),
            .on_will_dispose = .init(allocator),
            .grammar_point = .init(allocator, io),
        };
        errdefer self.arena.deinit();
        errdefer self.installed_arena.deinit();
        errdefer self.on_did_change.deinit();
        errdefer self.on_will_dispose.deinit();
        errdefer self.grammar_point.deinit();
        const arena = self.arena.allocator();
        const registrations = try arena.alloc(ILanguageExtensionPoint, bundled.bundled_languages.len);
        for (bundled.bundled_languages, registrations) |language, *registration| {
            registration.* = .{
                .id = language.id,
                .aliases = language.names,
                .extensions = language.extensions,
            };
        }
        self.bundled_languages = registrations;
        try self.rebuildConfigurations();
        self.interface_value = .{
            .context = self,
            .on_did_change = &self.on_did_change,
            .on_will_dispose = &self.on_will_dispose,
            .register_languages = registerLanguages,
            .configure_language = configureLanguage,
        };
        return self;
    }

    pub fn deinit(self: *WorkbenchLanguageCatalog) void {
        self.languages_handler.dispose();
        self.on_will_dispose.fire({}) catch {};
        self.on_will_dispose.deinit();
        self.grammar_point.deinit();
        self.on_did_change.deinit();
        self.installed_arena.deinit();
        self.arena.deinit();
        self.allocator.destroy(self);
    }

    /// The catalog interface handed to editor documents. Its address is stable
    /// for the lifetime of the catalog.
    pub fn interface(self: *WorkbenchLanguageCatalog) *const editor_catalog.LanguageCatalog {
        return &self.interface_value;
    }

    pub fn languageDefinitions(self: *const WorkbenchLanguageCatalog) []const extensions_registry.Language {
        return self.installed_languages orelse if (self.registry) |registry| registry.languages else &.{};
    }

    /// Applies a declarative extension scan. The catalog keeps every string in
    /// its arena because open documents may still reference the previous
    /// entries.
    pub fn setDeclarative(self: *WorkbenchLanguageCatalog, registry: *const extensions_registry.Registry) !void {
        self.registry = registry;
        self.grammar_point.setBaseCatalog(registry);
        try self.applyLanguages(self.installed_languages orelse registry.languages);
    }

    pub fn registerExtensionPoints(self: *WorkbenchLanguageCatalog, points: *extensions_registry.ExtensionsRegistry) !void {
        const languages_point = try points.registerExtensionPoint("languages");
        self.languages_handler = try languages_point.setHandler(.{ .context = self, .handle = acceptLanguages });
        try self.grammar_point.registerExtensionPoint(points);
    }

    fn acceptLanguages(context: *anyopaque, users: []const extensions_registry.ExtensionPointUser, _: extensions_registry.ExtensionPointUserDelta) !void {
        const self: *WorkbenchLanguageCatalog = @ptrCast(@alignCast(context));
        var next = std.heap.ArenaAllocator.init(self.allocator);
        errdefer next.deinit();
        const a = next.allocator();
        var definitions: std.ArrayList(extensions_registry.Language) = .empty;
        for (users) |user| {
            if (self.registry) |registry| {
                if (registry.hasWorkspaceExtension(user.description.identifier)) continue;
            }
            try definitions.appendSlice(a, try extensions_registry.collectLanguages(a, user.description.location, user.value));
        }
        if (self.registry) |registry| {
            for (registry.languages) |language| {
                const extension = registry.extensionForRoot(language.root) orelse continue;
                if (extension.is_workspace) try definitions.append(a, language);
            }
        }
        const previous_definitions = self.installed_languages;
        const previous_languages = self.contributed_languages;
        const previous_configurations = self.configurations;
        errdefer {
            self.installed_languages = previous_definitions;
            self.contributed_languages = previous_languages;
            self.configurations = previous_configurations;
        }
        self.installed_languages = definitions.items;
        try self.applyLanguages(definitions.items);
        self.installed_arena.deinit();
        self.installed_arena = next;
    }

    fn applyLanguages(self: *WorkbenchLanguageCatalog, definitions: []const extensions_registry.Language) !void {
        const arena = self.arena.allocator();
        const contributions = try arena.alloc(ILanguageExtensionPoint, definitions.len);
        for (definitions, contributions) |contribution, *registration| {
            registration.* = .{
                .id = contribution.id,
                .aliases = if (contribution.aliases.len > 0) contribution.aliases else null,
                .extensions = if (contribution.extensions.len > 0) contribution.extensions else null,
                .filenames = if (contribution.filenames.len > 0) contribution.filenames else null,
                .filenamePatterns = if (contribution.filename_patterns.len > 0) contribution.filename_patterns else null,
                .firstLine = contribution.first_line,
                .mimetypes = if (contribution.mimetypes.len > 0) contribution.mimetypes else null,
            };
        }
        self.contributed_languages = contributions;
        try self.rebuildConfigurations();
        self.on_did_change.fire({}) catch {};
    }

    fn rebuildConfigurations(self: *WorkbenchLanguageCatalog) !void {
        const arena = self.arena.allocator();
        var entries: std.array_list.Managed(ConfigurationEntry) = .init(arena);
        for (self.bundled_languages) |language| {
            if (try self.configurationEntry(language.id)) |entry| try entries.append(entry);
        }
        for (self.contributed_languages) |language| {
            var seen = false;
            for (self.bundled_languages) |existing| {
                if (std.mem.eql(u8, existing.id, language.id)) {
                    seen = true;
                    break;
                }
            }
            if (seen) continue;
            if (try self.configurationEntry(language.id)) |entry| try entries.append(entry);
        }
        self.configurations = try entries.toOwnedSlice();
    }

    /// Mirrors the editor's former lookup order: the extension's
    /// `language-configuration.json` first, then the bundled embedded asset,
    /// then the synthesized terminal fallback.
    fn configurationEntry(self: *WorkbenchLanguageCatalog, language_id: []const u8) !?ConfigurationEntry {
        const arena = self.arena.allocator();
        if (self.installed_languages) |definitions| {
            for (definitions) |definition| {
                if (!std.mem.eql(u8, definition.id, language_id)) continue;
                if (definition.configuration) |path| {
                    if (try self.readConfiguration(definition.root, path)) |text| {
                        return .{ .language_id = try arena.dupe(u8, language_id), .source = .{ .text = text } };
                    }
                }
            }
        } else if (self.registry) |registry| {
            if (registry.language(language_id)) |definition| {
                if (definition.configuration) |path| {
                    if (try self.readConfiguration(definition.root, path)) |text| {
                        return .{ .language_id = try arena.dupe(u8, language_id), .source = .{ .text = text } };
                    }
                }
            }
        }
        if (bundled.bundledLanguageConfiguration(language_id)) |text| {
            return .{ .language_id = try arena.dupe(u8, language_id), .source = .{ .text = text } };
        }
        if (fallbackConfiguration(language_id)) |value| {
            return .{ .language_id = try arena.dupe(u8, language_id), .source = .{ .value = value } };
        }
        return null;
    }

    fn readConfiguration(self: *WorkbenchLanguageCatalog, root: []const u8, relative_path: []const u8) !?[]const u8 {
        const arena = self.arena.allocator();
        const path = try std.fs.path.join(arena, &.{ root, relative_path });
        const text = std.Io.Dir.cwd().readFileAlloc(self.io, path, arena, .unlimited) catch return null;
        return text;
    }

    fn configurationFor(self: *const WorkbenchLanguageCatalog, language_id: []const u8) ?ConfigurationEntry {
        for (self.configurations) |entry| {
            if (std.mem.eql(u8, entry.language_id, language_id)) return entry;
        }
        return null;
    }

    fn registerLanguages(context: *anyopaque, language_service: *LanguageService) anyerror!void {
        const self: *WorkbenchLanguageCatalog = @ptrCast(@alignCast(context));
        try language_service.setDynamicLanguages(self.bundled_languages, self.contributed_languages);
    }

    fn configureLanguage(context: *anyopaque, arena: Allocator, language_id: []const u8) anyerror!?LanguageConfiguration {
        const self: *WorkbenchLanguageCatalog = @ptrCast(@alignCast(context));
        try self.grammar_point.recordLanguage(language_id);
        if (self.grammar_point.hasLiveCatalog()) {
            text_mate.ensureTokenizer(self.io, language_id);
        } else if (self.registry) |registry| {
            if (registry.grammarForLanguage(language_id)) |grammar| self.registerGrammar(grammar);
        }
        const entry = self.configurationFor(language_id) orelse return null;
        return switch (entry.source) {
            .text => |text| language_config_point.loadText(arena, text) catch null,
            .value => |value| value,
        };
    }

    /// Registers a contributed grammar unless the fixed catalog already owns
    /// the same scope from the same location.
    fn registerGrammar(self: *WorkbenchLanguageCatalog, grammar: extensions_registry.Grammar) void {
        if (text_mate.hasCatalogGrammar(grammar.location, grammar.scope)) return;
        const path = std.fs.path.join(self.allocator, &.{ grammar.root, grammar.path }) catch return;
        defer self.allocator.free(path);
        const data = std.Io.Dir.cwd().readFileAlloc(self.io, path, self.allocator, .unlimited) catch return;
        defer self.allocator.free(data);
        text_mate.registerGrammar(self.io, grammar.language, grammar.scope, data);
        // Installs the tokenizer for the contributed grammar in the editor
        // registry, matching the former editor-side registration path.
        text_mate.ensureTokenizer(self.io, grammar.language);
    }
};

fn fallbackConfiguration(language_id: []const u8) ?LanguageConfiguration {
    var config = language_configuration.empty();
    config.comments = bundled.commentRuleFor(language_id);
    config.brackets = bundled.bracketsFor(language_id);
    config.folding = bundled.foldingRulesFor(language_id);
    if (config.comments == null and config.brackets == null and config.folding == null) return null;
    return config;
}
