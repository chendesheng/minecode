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
    configuration_cache: std.StringHashMapUnmanaged(?ConfigurationEntry) = .empty,
    runtime_configs: std.AutoHashMapUnmanaged(u32, RuntimeConfig) = .empty,
    interface_value: editor_catalog.LanguageCatalog = undefined,

    pub const WordDefinition = struct {
        source: []const u8,
        flags: []const u8,
    };

    const RuntimeConfig = struct {
        language_id: []u8,
        json_text: []u8,
        word_source: ?[]u8 = null,
        word_flags: ?[]u8 = null,

        fn deinit(self: *RuntimeConfig, allocator: Allocator) void {
            allocator.free(self.language_id);
            allocator.free(self.json_text);
            if (self.word_source) |source| allocator.free(source);
            if (self.word_flags) |flags| allocator.free(flags);
        }
    };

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
                .mimetypes = if (language.mimetypes.len > 0) language.mimetypes else null,
            };
        }
        self.bundled_languages = registrations;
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
        var runtime_it = self.runtime_configs.valueIterator();
        while (runtime_it.next()) |entry| entry.deinit(self.allocator);
        self.runtime_configs.deinit(self.allocator);
        self.configuration_cache.deinit(self.allocator);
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
        errdefer {
            self.installed_languages = previous_definitions;
            self.contributed_languages = previous_languages;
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
        self.configuration_cache.clearRetainingCapacity();
        self.on_did_change.fire({}) catch {};
    }

    fn isKnownLanguage(self: *const WorkbenchLanguageCatalog, language_id: []const u8) bool {
        for (self.bundled_languages) |language| {
            if (std.mem.eql(u8, language.id, language_id)) return true;
        }
        for (self.contributed_languages) |language| {
            if (std.mem.eql(u8, language.id, language_id)) return true;
        }
        return false;
    }

    fn getOrLoadConfiguration(self: *WorkbenchLanguageCatalog, language_id: []const u8) !?ConfigurationEntry {
        if (self.configuration_cache.get(language_id)) |cached| return cached;
        if (!self.isKnownLanguage(language_id)) return null;
        const entry = try self.configurationEntry(language_id);
        const key = if (entry) |loaded| loaded.language_id else try self.arena.allocator().dupe(u8, language_id);
        try self.configuration_cache.put(self.allocator, key, entry);
        return entry;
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

    fn registerLanguages(context: *anyopaque, language_service: *LanguageService) anyerror!void {
        const self: *WorkbenchLanguageCatalog = @ptrCast(@alignCast(context));
        try language_service.setDynamicLanguages(self.bundled_languages, self.contributed_languages);
    }

    /// Registers a runtime language configuration override (from
    /// `MainThreadLanguageFeatures.$setLanguageConfiguration`), firing
    /// `on_did_change` so open documents and word definitions refresh.
    pub fn setRuntimeConfiguration(
        self: *WorkbenchLanguageCatalog,
        handle: u32,
        language_id: []const u8,
        json_text: []const u8,
        word_source: ?[]const u8,
        word_flags: ?[]const u8,
    ) !void {
        const owned_lang = try self.allocator.dupe(u8, language_id);
        errdefer self.allocator.free(owned_lang);
        const owned_json = try self.allocator.dupe(u8, json_text);
        errdefer self.allocator.free(owned_json);
        const owned_source = if (word_source) |s| try self.allocator.dupe(u8, s) else null;
        errdefer if (owned_source) |s| self.allocator.free(s);
        const owned_flags = if (word_flags) |f| try self.allocator.dupe(u8, f) else null;
        errdefer if (owned_flags) |f| self.allocator.free(f);

        const gop = try self.runtime_configs.getOrPut(self.allocator, handle);
        if (gop.found_existing) gop.value_ptr.deinit(self.allocator);
        gop.value_ptr.* = .{
            .language_id = owned_lang,
            .json_text = owned_json,
            .word_source = owned_source,
            .word_flags = owned_flags,
        };
        try self.on_did_change.fire({});
    }

    pub fn removeRuntimeConfiguration(self: *WorkbenchLanguageCatalog, handle: u32) void {
        if (self.runtime_configs.fetchRemove(handle)) |entry| {
            var value = entry.value;
            value.deinit(self.allocator);
            self.on_did_change.fire({}) catch {};
        }
    }

    pub fn isRegisteredLanguageId(self: *const WorkbenchLanguageCatalog, language_id: []const u8) bool {
        if (std.mem.eql(u8, language_id, "plaintext")) return true;
        for (self.bundled_languages) |lang| if (std.mem.eql(u8, lang.id, language_id)) return true;
        for (self.contributed_languages) |lang| if (std.mem.eql(u8, lang.id, language_id)) return true;
        return false;
    }

    pub fn getRegisteredLanguageIds(self: *const WorkbenchLanguageCatalog, arena: Allocator) ![]const []const u8 {
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        var ids: std.ArrayList([]const u8) = .empty;
        try seen.put(arena, "plaintext", {});
        try ids.append(arena, "plaintext");
        for (self.bundled_languages) |lang| {
            if (!seen.contains(lang.id)) {
                try seen.put(arena, lang.id, {});
                try ids.append(arena, lang.id);
            }
        }
        for (self.contributed_languages) |lang| {
            if (!seen.contains(lang.id)) {
                try seen.put(arena, lang.id, {});
                try ids.append(arena, lang.id);
            }
        }
        return ids.toOwnedSlice(arena);
    }

    /// Resolves the JS-compatible word-definition regex for `language_id`.
    /// Checks runtime overrides first (highest handle wins), then declarative
    /// `language-configuration.json` files, falling back to VS Code's default
    /// word pattern.
    pub fn getWordDefinition(self: *WorkbenchLanguageCatalog, arena: Allocator, language_id: []const u8) !WordDefinition {
        const default_source = @import("../../../../editor/common/core/wordHelper.zig").default_word_pattern_source;
        var best_handle: ?u32 = null;
        var best_runtime: ?*const RuntimeConfig = null;
        var it = self.runtime_configs.iterator();
        while (it.next()) |entry| {
            if (!std.mem.eql(u8, entry.value_ptr.language_id, language_id)) continue;
            if (entry.value_ptr.word_source == null) continue;
            if (best_handle == null or entry.key_ptr.* > best_handle.?) {
                best_handle = entry.key_ptr.*;
                best_runtime = entry.value_ptr;
            }
        }
        if (best_runtime) |rt| {
            return .{
                .source = try arena.dupe(u8, rt.word_source.?),
                .flags = try arena.dupe(u8, rt.word_flags orelse "g"),
            };
        }
        if (try self.getOrLoadConfiguration(language_id)) |entry| {
            switch (entry.source) {
                .text => |text| {
                    var parsed = language_config_point.loadText(arena, text) catch null;
                    if (parsed) |*cfg| {
                        defer cfg.deinit();
                        if (cfg.wordPatternSource) |source| {
                            return .{
                                .source = source,
                                .flags = cfg.wordPatternFlags orelse "g",
                            };
                        }
                    }
                },
                .value => |val| {
                    if (val.wordPatternSource) |source| {
                        return .{
                            .source = source,
                            .flags = val.wordPatternFlags orelse "g",
                        };
                    }
                },
            }
        }
        return .{ .source = default_source, .flags = "g" };
    }

    fn configureLanguage(context: *anyopaque, arena: Allocator, language_id: []const u8) anyerror!?LanguageConfiguration {
        const self: *WorkbenchLanguageCatalog = @ptrCast(@alignCast(context));
        try self.grammar_point.recordLanguage(language_id);
        if (self.grammar_point.hasLiveCatalog()) {
            text_mate.requestTokenizer(self.io, language_id);
        } else if (self.registry) |registry| {
            if (registry.grammarForLanguage(language_id)) |grammar| self.registerGrammar(grammar);
        }
        var best_handle: ?u32 = null;
        var best_json: ?[]const u8 = null;
        var it = self.runtime_configs.iterator();
        while (it.next()) |entry| {
            if (!std.mem.eql(u8, entry.value_ptr.language_id, language_id)) continue;
            if (best_handle == null or entry.key_ptr.* > best_handle.?) {
                best_handle = entry.key_ptr.*;
                best_json = entry.value_ptr.json_text;
            }
        }
        if (best_json) |json_text| {
            if (language_config_point.loadText(arena, json_text) catch null) |cfg| return cfg;
        }
        const entry = (try self.getOrLoadConfiguration(language_id)) orelse return null;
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
        text_mate.requestTokenizer(self.io, grammar.language);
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

test "WorkbenchLanguageCatalog lazily loads and caches language configurations on demand" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "lang-a.json", .data = "{\"comments\":{\"lineComment\":\"//\"}}" });
    const root = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(root);

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const langs = [_]extensions_registry.Language{
        .{ .root = root, .id = "lazy-lang-a", .aliases = &.{}, .extensions = &.{}, .filenames = &.{}, .filename_patterns = &.{}, .configuration = "lang-a.json" },
        .{ .root = root, .id = "lazy-lang-missing", .aliases = &.{}, .extensions = &.{}, .filenames = &.{}, .filename_patterns = &.{}, .configuration = "does-not-exist.json" },
    };
    const decl = extensions_registry.Registry{
        .allocator = allocator,
        .arena = arena,
        .extensions = &.{},
        .languages = &langs,
        .grammars = &.{},
        .themes = &.{},
        .snippets = &.{},
    };
    // `arena` is owned by `decl` only if deinit is called; keep `decl` non-owning.
    _ = &decl;

    const catalog = try WorkbenchLanguageCatalog.create(allocator, io);
    defer catalog.deinit();
    try std.testing.expectEqual(@as(usize, 0), catalog.configuration_cache.count());

    try catalog.setDeclarative(&decl);
    try std.testing.expectEqual(@as(usize, 0), catalog.configuration_cache.count());

    var cfg_arena = std.heap.ArenaAllocator.init(allocator);
    defer cfg_arena.deinit();
    const loaded = (try catalog.interface().configure_language(catalog.interface().context, cfg_arena.allocator(), "lazy-lang-a")).?;
    try std.testing.expectEqualStrings("//", loaded.comments.?.lineComment.?.comment);
    try std.testing.expectEqual(@as(usize, 1), catalog.configuration_cache.count());
    try std.testing.expect((try catalog.interface().configure_language(catalog.interface().context, cfg_arena.allocator(), "no-such-language")) == null);
    try std.testing.expectEqual(@as(usize, 1), catalog.configuration_cache.count());
    try std.testing.expect((try catalog.interface().configure_language(catalog.interface().context, cfg_arena.allocator(), "lazy-lang-missing")) != null);
    try std.testing.expectEqual(@as(usize, 2), catalog.configuration_cache.count());
}
