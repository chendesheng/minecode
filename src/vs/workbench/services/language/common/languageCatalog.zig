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
// Lifetime: every string handed to a document is owned by this catalog's
// arena. Rebuilding the catalog after a late extension scan appends to the
// same arena, so configurations that are still referenced by open documents
// stay valid for the lifetime of the catalog.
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
        };
        errdefer self.arena.deinit();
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
            .register_languages = registerLanguages,
            .configure_language = configureLanguage,
        };
        return self;
    }

    pub fn deinit(self: *WorkbenchLanguageCatalog) void {
        self.arena.deinit();
        self.allocator.destroy(self);
    }

    /// The catalog interface handed to editor documents. Its address is stable
    /// for the lifetime of the catalog.
    pub fn interface(self: *WorkbenchLanguageCatalog) *const editor_catalog.LanguageCatalog {
        return &self.interface_value;
    }

    /// Applies a declarative extension scan. The catalog keeps every string in
    /// its arena because open documents may still reference the previous
    /// entries.
    pub fn setDeclarative(self: *WorkbenchLanguageCatalog, registry: *const extensions_registry.Registry) !void {
        self.registry = registry;
        const arena = self.arena.allocator();
        const contributions = try arena.alloc(ILanguageExtensionPoint, registry.languages.len);
        for (registry.languages, contributions) |contribution, *registration| {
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
        if (self.registry) |registry| {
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
        for (self.bundled_languages) |language| try language_service.registerLanguage(language);
        for (self.contributed_languages) |language| try language_service.registerLanguage(language);
    }

    fn configureLanguage(context: *anyopaque, arena: Allocator, language_id: []const u8) anyerror!?LanguageConfiguration {
        const self: *WorkbenchLanguageCatalog = @ptrCast(@alignCast(context));
        if (self.registry) |registry| {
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
