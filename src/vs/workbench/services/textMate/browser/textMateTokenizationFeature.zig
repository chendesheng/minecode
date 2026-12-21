// Port of `src/vs/workbench/services/textMate/browser/textMateTokenizationFeatureImpl.ts`
// together with `tokenizationSupport/textMateTokenizationSupport.ts`, backed
// by the standalone `vscode_textmate` package. The feature owns grammar
// registration, theming, the line-length policy and the background tokenizer;
// the editor only looks tokenization supports up by language.
//
// Like upstream `TextMateTokenizationSupport.tokenizeEncoded`, a themed
// registry tokenizes with `grammar.tokenizeLine2` and returns the encoded
// metadata produced by `vscode_textmate`'s own `Theme`. The host theme is
// installed through `setTheme(rawTheme, colorMap)` (upstream
// `TMGrammarFactory.setTheme` from `TextMateTokenizationFeature._updateTheme`)
// and forwarded to the background worker (`acceptTheme`). Foreground and
// worker registries use the selected grammar's bracket scope selectors.
//
// Deliberate native UTF-8 / terminal adaptations:
//  * The editor configures `vscode_textmate` with `.offset_encoding = .utf8`
//    so Oniguruma's native UTF-8 byte offsets flow directly into editor tokens
//    without building UTF-8/UTF-16 offset maps or round-trip conversions.
//  * Terminal rendering uses a fixed monospace grid, so `.emit_fonts = false`
//    disables per-token `FontAttribute` / `LineFonts` tracking.
//  * Embedded-language attribution is not ported (single-language terminal tokens).
//  * Before a host theme is installed (headless tests, no theme service),
//    tokens fall back to `tokenizeLine` plus the terminal's scope-prefix palette
//    (`metadataForScope`) or the shared editor `TokenTheme`.
const std = @import("std");
const builtin = @import("builtin");
const ui = @import("ui");
const Allocator = std.mem.Allocator;
const ArrayList = std.ArrayList;
const tm = @import("vscode_textmate");
const tm_main = tm.main;
const tm_raw = tm.rawGrammar;
const tm_theme = tm.theme;
const languages = @import("../../../../editor/common/languages.zig");
const IState = languages.IState;
const ITokenizationSupport = languages.ITokenizationSupport;
const EncodedTokenizationResult = languages.EncodedTokenizationResult;
const TokenPacked = @import("../../../../editor/common/tokens/lineTokens.zig").TokenPacked;
const TokenMetadata = @import("../../../../editor/common/encodedTokenAttributes.zig").TokenMetadata;
const StandardTokenType = @import("../../../../editor/common/encodedTokenAttributes.zig").StandardTokenType;
const tokenization = @import("../../../../editor/common/languages/supports/tokenization.zig");
const toStandardTokenType = tokenization.toStandardTokenType;
const vscode_syntax = @import("vscode-syntax");
const time_compat = @import("../../../../base/common/timeCompat.zig");
const dispatch = @import("../../../../base/common/windowDispatch.zig");
// A grammar owns many small regex/capture and raw-grammar allocations.
// Mapping a whole OS page for each one dominated memory and system calls in
// the native allocation profile. The process-lifetime registry uses the
// platform's general-purpose allocator instead.
const registry_allocator = if (builtin.target.cpu.arch.isWasm()) std.heap.wasm_allocator else std.heap.smp_allocator;

var initialized = false;
var onig_lib: tm_main.OnigLib = undefined;
var registry: ?*tm_main.Registry = null;
var fence_grammar: ?*tm_raw.RawGrammar = null;
const scopes = @import("../common/TMScopeRegistry.zig");
const line_limit = @import("./tokenizationSupport/tokenizationSupportWithLineLimit.zig");
pub const default_limit = line_limit.default_limit;
const LoaderContext = struct {
    allocator: Allocator,
    grammars: []const scopes.Grammar = &.{},
    raw_grammars: std.ArrayList(*tm_raw.RawGrammar) = .empty,
    canceled: ?*const std.atomic.Value(bool) = null,

    fn clear(self: *LoaderContext) void {
        for (self.raw_grammars.items) |raw| {
            raw.deinit();
            self.allocator.destroy(raw);
        }
        self.raw_grammars.deinit(self.allocator);
        self.raw_grammars = .empty;
    }
};
var loader_context: LoaderContext = .{ .allocator = registry_allocator };
var async_loader_io: ?std.Io = null;
var async_loader_window: ?*dispatch.Queue = null;
var catalog_generation: u64 = 0;
var async_registries: std.ArrayList(*WorkerRegistry) = .empty;
var pending_loads: std.ArrayList(*AsyncGrammarJob) = .empty;

const AsyncLoadResult = union(enum) {
    ready: struct {
        worker_registry: *WorkerRegistry,
        grammar: *tm_main.IGrammar,
    },
    empty,
    err: anyerror,
};

const AsyncGrammarJob = struct {
    language_id: []u8,
    scope: []u8,
    generation: u64,
    io: std.Io,
    grammars_arena: std.heap.ArenaAllocator,
    grammars: []const scopes.Grammar,
    theme_snapshot: ?SharedThemeSnapshot,
    canceled: std.atomic.Value(bool) = .init(false),
    completion: dispatch.Task,
    future: std.Io.Future(AsyncLoadResult),
};

/// Bind the immutable installed catalog before creating any models or workers.
/// The composition root releases it after those workers stop.
pub fn setGrammarCatalog(grammars: []const scopes.Grammar) void {
    // The caller stops workers before replacing definitions. Synchronous
    // registry change events detach open model tokenizers before releasing
    // compiled grammars. A registry caches grammars by scope, so retaining it
    // would also retain the previous profile's grammar implementations.
    // The editor's process-wide language registry also caches the
    // TextMateSupport wrappers. They borrow the grammar and must be
    // unregistered before the old registry releases its compiled objects.
    catalog_generation +%= 1;
    cancelPendingLoads();
    @import("../../../../editor/common/tokenizationRegistry.zig").TokenizationRegistry.instance.unregisterMatching(isTextMate);
    if (registry) |active| active.dispose();
    registry = null;
    initialized = false;
    for (async_registries.items) |async_registry| {
        async_registry.deinit();
        registry_allocator.destroy(async_registry);
    }
    async_registries.deinit(registry_allocator);
    async_registries = .empty;
    loader_context.clear();
    loader_context.grammars = grammars;
}

const extension_points = @import("../../extensions/common/extensionsRegistry.zig");

/// Port of TextMateTokenizationFeature._handleGrammarsExtPoint. The native
/// worker borrows the grammar catalog, so stop it before releasing the old
/// factory and resume lazy worker creation before recreating requested modes.
pub const GrammarExtensionPoint = struct {
    allocator: Allocator,
    io: std.Io,
    arena: std.heap.ArenaAllocator,
    base_catalog: ?*const extension_points.Registry = null,
    live_grammars: ?[]const scopes.Grammar = null,
    created_modes: std.StringHashMapUnmanaged(void) = .empty,
    registration: @import("../../../../base/common/lifecycle.zig").IDisposable = .none,
    worker: ?WorkerLifecycle = null,

    pub const WorkerLifecycle = struct {
        context: *anyopaque,
        stop: *const fn (*anyopaque) void,
        resume_worker: *const fn (*anyopaque) void,
    };

    pub fn init(allocator: Allocator, io: std.Io) GrammarExtensionPoint {
        return .{ .allocator = allocator, .io = io, .arena = .init(allocator) };
    }

    pub fn deinit(self: *GrammarExtensionPoint) void {
        self.registration.dispose();
        if (self.live_grammars != null) setGrammarCatalog(&.{});
        self.arena.deinit();
        var iterator = self.created_modes.keyIterator();
        while (iterator.next()) |key| self.allocator.free(key.*);
        self.created_modes.deinit(self.allocator);
    }

    pub fn setBaseCatalog(self: *GrammarExtensionPoint, catalog: *const extension_points.Registry) void {
        self.base_catalog = catalog;
    }

    pub fn hasLiveCatalog(self: *const GrammarExtensionPoint) bool {
        return self.live_grammars != null;
    }

    pub fn recordLanguage(self: *GrammarExtensionPoint, language: []const u8) !void {
        if (self.created_modes.contains(language)) return;
        const key = try self.allocator.dupe(u8, language);
        errdefer self.allocator.free(key);
        try self.created_modes.put(self.allocator, key, {});
    }

    pub fn registerExtensionPoint(self: *GrammarExtensionPoint, registry_: *extension_points.ExtensionsRegistry) !void {
        const point = try registry_.registerExtensionPoint("grammars");
        self.registration = try point.setHandler(.{ .context = self, .handle = acceptUsers });
    }

    fn acceptUsers(context: *anyopaque, users: []const extension_points.ExtensionPointUser, delta: extension_points.ExtensionPointUserDelta) !void {
        const self: *GrammarExtensionPoint = @ptrCast(@alignCast(context));
        if (delta.added.len == 0 and delta.removed.len == 0) return;
        var next = std.heap.ArenaAllocator.init(self.allocator);
        errdefer next.deinit();
        const a = next.allocator();
        var definitions: std.ArrayList(scopes.Grammar) = .empty;
        for (users) |user| {
            if (self.base_catalog) |catalog| {
                if (catalog.hasWorkspaceExtension(user.description.identifier)) continue;
            }
            try definitions.appendSlice(a, try extension_points.collectGrammars(a, user.description.location, user.value));
        }
        if (self.base_catalog) |catalog| {
            for (catalog.grammars) |grammar| {
                const extension = catalog.extensionForRoot(grammar.root) orelse continue;
                if (extension.is_workspace) try definitions.append(a, grammar);
            }
        }
        try scopes.resolveInjections(a, definitions.items);
        const modes = try @import("../../../../editor/common/tokenizationRegistry.zig").TokenizationRegistry.instance.matchingLanguageIds(a, isTextMate);
        for (modes) |mode| try self.recordLanguage(mode);
        if (self.worker) |worker| worker.stop(worker.context);
        setGrammarCatalog(definitions.items);
        self.arena.deinit();
        self.arena = next;
        self.live_grammars = definitions.items;
        if (self.worker) |worker| worker.resume_worker(worker.context);
        var iterator = self.created_modes.keyIterator();
        while (iterator.next()) |mode| requestTokenizer(self.io, mode.*);
    }
};

pub fn hasCatalogGrammar(location: []const u8, scope: []const u8) bool {
    const grammar = scopes.forScope(loader_context.grammars, scope) orelse return false;
    return std.mem.eql(u8, grammar.location, location);
}

fn getInjections(context: *anyopaque, scope: []const u8) ?[]const []const u8 {
    const loader: *LoaderContext = @ptrCast(@alignCast(context));
    const grammar = scopes.forScope(loader.grammars, scope) orelse return null;
    return grammar.injections;
}

const DynamicGrammar = struct {
    language: []const u8,
    scope: []const u8,
    data: []const u8,
};
var dynamic_grammars: ?std.ArrayList(DynamicGrammar) = null;
/// The async TextMate worker loads grammars on its own thread while the
/// renderer may still register declarative grammars. Old grammar data is kept
/// alive on replacement so a lookup racing with registration never observes
/// freed bytes.
var dynamic_grammars_mutex: std.Io.Mutex = .init;
/// Serializes raw-grammar parsing and the lazy markdown fence setup, which
/// share the process-wide `fence_grammar` table.
var grammar_load_mutex: std.Io.Mutex = .init;

fn ensureInitialized() !void {
    if (initialized) return;
    onig_lib = tm_main.OnigLib.init(registry_allocator);
    registry = try tm_main.Registry.init(registry_allocator, .{
        .onig_lib = onig_lib.interface(),
        .emit_fonts = false,
        .context = &loader_context,
        .load_grammar = loadGrammar,
        .get_injections = getInjections,
    });
    initialized = true;
    if (current_theme) |snapshot| {
        registry.?.setTheme(&snapshot.get().raw, snapshot.get().color_map) catch {
            main_theme_target.has_theme = false;
        };
    }
}

/// TMGrammarFactory.createGrammar resolves the definition by scope after
/// mapping the language. Embedded fallbacks have no extension contribution.
fn grammarConfiguration(grammars: []const scopes.Grammar, scope: []const u8) tm_main.IGrammarConfiguration {
    const definition = scopes.forScope(grammars, scope) orelse
        return .{ .balanced_bracket_selectors = scopes.default_balanced_bracket_selectors };
    return .{
        .balanced_bracket_selectors = definition.balanced_bracket_selectors,
        .unbalanced_bracket_selectors = definition.unbalanced_bracket_selectors,
    };
}

/// Whether a registry has received a host theme through `setTheme`. Until
/// then the adapter keeps the terminal's scope-based fallback palette.
pub const ThemeTarget = struct {
    has_theme: bool = false,
};

var main_theme_target: ThemeTarget = .{};

/// An owned `IRawTheme` plus its frozen token color map, as passed to
/// upstream `Registry.setTheme(theme, colorMap)` and `$acceptTheme`.
pub const ThemeSnapshot = struct {
    arena: std.heap.ArenaAllocator,
    raw: tm_theme.RawTheme,
    color_map: []const []const u8,

    pub fn init(allocator: Allocator, raw: *const tm_theme.RawTheme, color_map: []const []const u8) !ThemeSnapshot {
        var self = ThemeSnapshot{
            .arena = std.heap.ArenaAllocator.init(allocator),
            .raw = undefined,
            .color_map = &.{},
        };
        errdefer self.arena.deinit();
        const arena = self.arena.allocator();
        self.raw = try tm_theme.cloneRawTheme(arena, raw);
        const colors = try arena.alloc([]const u8, color_map.len);
        for (color_map, colors) |color, *copy| copy.* = try arena.dupe(u8, color);
        self.color_map = colors;
        return self;
    }

    pub fn deinit(self: *ThemeSnapshot) void {
        self.arena.deinit();
    }
};

/// Immutable, atomically refcounted theme shared with the background worker.
/// One `retain()` forwards the same snapshot to another thread.
pub const SharedThemeSnapshot = ui.Shared(ThemeSnapshot);

/// Upstream `TextMateTokenizationFeature._currentTheme` /
/// `_currentTokenColorMap`.
var current_theme: ?SharedThemeSnapshot = null;

/// Receives theme changes; the background tokenizer factory forwards them to
/// its worker like upstream `ThreadedBackgroundTokenizerFactory.acceptTheme`.
/// The snapshot is borrowed: listeners that store it must `retain()` it.
pub const ThemeListener = struct {
    context: *anyopaque,
    accept_theme: *const fn (context: *anyopaque, snapshot: ?SharedThemeSnapshot) void,
};

var theme_listeners: std.ArrayList(ThemeListener) = .empty;

pub fn addThemeListener(listener: ThemeListener) !void {
    try theme_listeners.append(registry_allocator, listener);
}

pub fn removeThemeListener(context: *anyopaque) void {
    var index: usize = 0;
    while (index < theme_listeners.items.len) {
        if (theme_listeners.items[index].context == context) {
            _ = theme_listeners.orderedRemove(index);
        } else index += 1;
    }
}

/// Returns an owned reference; the caller must `release()` it.
pub fn currentTheme() ?SharedThemeSnapshot {
    if (current_theme) |snapshot| return snapshot.retain();
    return null;
}

/// Port of the TextMate half of `TextMateTokenizationFeature._updateTheme`:
/// `_grammarFactory.setTheme(rawTheme, colorMap)` followed by
/// `_threadedBackgroundTokenizerFactory.acceptTheme(rawTheme, colorMap)`.
/// `color_map[i]` must be the `#RRGGBB` color of the editor color id `i`
/// (index 0 unused), i.e. the map published to `TokenizationRegistry`.
pub fn setTheme(raw: *const tm_theme.RawTheme, color_map: []const []const u8) !void {
    const snapshot = try SharedThemeSnapshot.init(
        registry_allocator,
        try ThemeSnapshot.init(registry_allocator, raw, color_map),
    );
    errdefer {
        var owned = snapshot;
        owned.release();
    }
    if (initialized) try registry.?.setTheme(&snapshot.get().raw, snapshot.get().color_map);
    for (async_registries.items) |async_registry| {
        async_registry.setTheme(snapshot.get()) catch {
            async_registry.theme_target.has_theme = false;
        };
    }
    if (current_theme) |*previous| previous.release();
    current_theme = snapshot;
    main_theme_target.has_theme = true;
    for (theme_listeners.items) |listener| listener.accept_theme(listener.context, snapshot);
}

/// Removes the host theme (theme service disposal); tokenization returns to
/// the fallback palette.
pub fn clearTheme() void {
    if (current_theme) |*previous| previous.release();
    current_theme = null;
    main_theme_target.has_theme = false;
    if (initialized) {
        const empty = tm_theme.RawTheme{};
        registry.?.setTheme(&empty, null) catch {};
    }
    for (async_registries.items) |async_registry| {
        async_registry.setTheme(null) catch {};
    }
    for (theme_listeners.items) |listener| listener.accept_theme(listener.context, null);
}

/// Registers a grammar contributed by a declarative extension. The language
/// and scope mappings take precedence over the bundled grammar table.
pub fn registerGrammar(io: std.Io, language: []const u8, scope: []const u8, data: []const u8) void {
    dynamic_grammars_mutex.lockUncancelable(@import("../../../../base/common/windowDispatch.zig").backingIo(io));
    defer dynamic_grammars_mutex.unlock(@import("../../../../base/common/windowDispatch.zig").backingIo(io));
    if (dynamic_grammars == null) dynamic_grammars = .empty;
    const list = &dynamic_grammars.?;
    for (list.items) |*entry| {
        if (!std.mem.eql(u8, entry.language, language)) continue;
        // Keep the old allocations alive: a worker thread may still be
        // parsing them. Grammar re-registration is rare and process-lifetime.
        entry.scope = registry_allocator.dupe(u8, scope) catch return;
        entry.data = registry_allocator.dupe(u8, data) catch return;
        return;
    }
    const scope_copy = registry_allocator.dupe(u8, scope) catch return;
    const data_copy = registry_allocator.dupe(u8, data) catch return;
    const language_copy = registry_allocator.dupe(u8, language) catch return;
    list.append(registry_allocator, .{ .language = language_copy, .scope = scope_copy, .data = data_copy }) catch {};
}

fn dynamicGrammarForLanguage(io: std.Io, language: []const u8) ?DynamicGrammar {
    dynamic_grammars_mutex.lockUncancelable(@import("../../../../base/common/windowDispatch.zig").backingIo(io));
    defer dynamic_grammars_mutex.unlock(@import("../../../../base/common/windowDispatch.zig").backingIo(io));
    if (dynamic_grammars) |list| {
        for (list.items) |entry| {
            if (std.mem.eql(u8, entry.language, language)) return entry;
        }
    }
    return null;
}

fn dynamicGrammarForScope(io: std.Io, scope: []const u8) ?DynamicGrammar {
    dynamic_grammars_mutex.lockUncancelable(@import("../../../../base/common/windowDispatch.zig").backingIo(io));
    defer dynamic_grammars_mutex.unlock(@import("../../../../base/common/windowDispatch.zig").backingIo(io));
    if (dynamic_grammars) |list| {
        for (list.items) |entry| {
            if (std.mem.eql(u8, entry.scope, scope)) return entry;
        }
    }
    return null;
}

fn loadGrammar(context: *anyopaque, io: std.Io, scope: []const u8) anyerror!?*tm_raw.RawGrammar {
    const loader: *LoaderContext = @ptrCast(@alignCast(context));
    if (loader.canceled) |flag| {
        if (flag.load(.acquire)) return error.Canceled;
    }
    const dynamic_data = if (dynamicGrammarForScope(io, scope)) |entry| entry.data else null;
    const allocator = loader.allocator;
    const grammar = scopes.forScope(loader.grammars, scope);
    // The vendored YAML fallback covers the upstream parser limitation
    // documented alongside the bundled syntax assets.
    const file = if (grammar != null and dynamic_data == null and !std.mem.eql(u8, scope, "source.yaml"))
        std.Io.Dir.cwd().readFileAlloc(dispatch.backingIo(io), grammar.?.location, allocator, .unlimited) catch null
    else
        null;
    defer if (file) |bytes| allocator.free(bytes);
    const data = dynamic_data orelse file orelse vscode_syntax.dataForScope(scope) orelse return null;
    const raw = try allocator.create(tm_raw.RawGrammar);
    errdefer allocator.destroy(raw);
    raw.* = try tm.parseRawGrammar.parseRawGrammar(allocator, data, if (file != null) grammar.?.path else "embedded.json");
    errdefer raw.deinit();
    if (std.mem.eql(u8, scope, "text.html.markdown")) {
        grammar_load_mutex.lockUncancelable(dispatch.backingIo(io));
        defer grammar_load_mutex.unlock(dispatch.backingIo(io));
        try installMarkdownCodeFences(raw);
    }
    // Registry borrows raw grammars; the per-registry loader owns them.
    try loader.raw_grammars.append(allocator, raw);
    return raw;
}

/// Prepend the supported-language fence patterns to VS Code's markdown
/// grammar. The fence grammar is kept alive for the lifetime of the process
/// because its rule objects are linked into the markdown grammar.
fn installMarkdownCodeFences(markdown: *tm_raw.RawGrammar) !void {
    if (fence_grammar == null) {
        const fence_data = vscode_syntax.dataForScope("markdown.code.fences") orelse return;
        const raw = try registry_allocator.create(tm_raw.RawGrammar);
        raw.* = try tm.parseRawGrammar.parseRawGrammar(registry_allocator, fence_data, "embedded.json");
        fence_grammar = raw;
    }

    const fence_patterns = fence_grammar.?.root.getArray("patterns") orelse return;
    const markdown_patterns = markdown.root.getArray("patterns") orelse &.{};
    const allocator = markdown.arena.allocator();
    const combined = try allocator.alloc(tm_raw.Value, fence_patterns.len + markdown_patterns.len);
    @memcpy(combined[0..fence_patterns.len], fence_patterns);
    @memcpy(combined[fence_patterns.len..], markdown_patterns);
    try markdown.root.put(allocator, "patterns", .{ .array = combined });
}

fn grammarScope(io: std.Io, languageId: []const u8) ?[]const u8 {
    return grammarScopeForCatalog(io, loader_context.grammars, languageId);
}
fn grammarScopeForCatalog(io: std.Io, grammars: []const scopes.Grammar, languageId: []const u8) ?[]const u8 {
    if (dynamicGrammarForLanguage(io, languageId)) |entry| return entry.scope;
    if (scopes.forLanguage(grammars, languageId)) |grammar| return grammar.scope;
    if (vscode_syntax.scopeForLanguage(languageId)) |scope| return scope;
    const map = .{
        .{ "zig", "source.zig" },
        .{ "json", "source.json" },
        .{ "jsonc", "source.json.comments" },
        .{ "javascript", "source.js" },
        .{ "javascriptreact", "source.js.jsx" },
        .{ "typescript", "source.ts" },
        .{ "typescriptreact", "source.tsx" },
        .{ "python", "source.python" },
        .{ "rust", "source.rust" },
        .{ "go", "source.go" },
        .{ "c", "source.c" },
        .{ "cpp", "source.cpp" },
        .{ "java", "source.java" },
        .{ "html", "text.html.basic" },
        .{ "css", "source.css" },
        .{ "scss", "source.css.scss" },
        .{ "markdown", "text.html.markdown" },
        .{ "yaml", "source.yaml" },
        .{ "toml", "source.toml" },
        .{ "shellscript", "source.shell" },
        .{ "bash", "source.shell" },
    };
    inline for (map) |entry| {
        if (std.mem.eql(u8, entry[0], languageId)) return entry[1];
    }
    return null;
}

const TextMateState = struct {
    stack: ?*tm_main.StateStack = null,
    first_line: bool,
    pub const vtable = IState.VTable{ .clone = clone, .equals = equals };

    fn clone(ctx: *anyopaque, allocator: Allocator) anyerror!IState {
        const self: *TextMateState = @ptrCast(@alignCast(ctx));
        const result = try allocator.create(TextMateState);
        result.* = .{ .stack = self.stack, .first_line = self.first_line };
        return .{ .context = result, .vtable = &vtable };
    }

    fn equals(ctx: *anyopaque, other: IState) bool {
        const self: *TextMateState = @ptrCast(@alignCast(ctx));
        if (other.vtable != &vtable) return false;
        const b: *TextMateState = @ptrCast(@alignCast(other.context));
        if (self.first_line != b.first_line) return false;
        if (self.stack == null or b.stack == null) return self.stack == null and b.stack == null;
        return self.stack.?.equals(b.stack.?);
    }
};

const TextMateSupport = struct {
    allocator: Allocator,
    grammar: *tm_main.IGrammar,
    language_id: []u8,
    theme_target: *const ThemeTarget,

    pub fn deinit(self: *TextMateSupport) void {
        self.allocator.free(self.language_id);
        self.allocator.destroy(self);
    }

    fn getInitialState(ctx: *anyopaque, allocator: Allocator) anyerror!IState {
        _ = ctx;
        const state = try allocator.create(TextMateState);
        state.* = .{ .stack = null, .first_line = true };
        return .{ .context = state, .vtable = &TextMateState.vtable };
    }

    fn tokenizeEncoded(ctx: *anyopaque, io: std.Io, allocator: Allocator, line: []const u8, hasEOL: bool, state: IState) anyerror!EncodedTokenizationResult {
        const self: *TextMateSupport = @ptrCast(@alignCast(ctx));
        return tokenizeEncodedWithStateAllocator(ctx, io, allocator, self.grammar.arena.allocator(), line, hasEOL, state);
    }

    fn tokenizeEncodedWithStateAllocator(ctx: *anyopaque, io: std.Io, allocator: Allocator, state_allocator: Allocator, line: []const u8, hasEOL: bool, state: IState) anyerror!EncodedTokenizationResult {
        return tokenizeEncodedIncremental(ctx, io, allocator, state_allocator, line, hasEOL, state, null);
    }

    fn wrapEndState(allocator: Allocator, state: IState, prev_end_state: ?IState, rule_stack: *tm_main.StateStack, stopped_early: bool) !IState {
        if (stopped_early) return state;
        if (prev_end_state) |existing| {
            if (existing.vtable == &TextMateState.vtable) {
                const existing_tm: *TextMateState = @ptrCast(@alignCast(existing.context));
                if (!existing_tm.first_line and existing_tm.stack == rule_stack) {
                    return existing;
                }
            }
        }
        const next = try allocator.create(TextMateState);
        next.* = .{ .stack = rule_stack, .first_line = false };
        return .{ .context = next, .vtable = &TextMateState.vtable };
    }

    fn tokenizeEncodedIncremental(ctx: *anyopaque, io: std.Io, allocator: Allocator, state_allocator: Allocator, line: []const u8, hasEOL: bool, state: IState, prev_end_state: ?IState) anyerror!EncodedTokenizationResult {
        _ = hasEOL;
        const self: *TextMateSupport = @ptrCast(@alignCast(ctx));
        const input: ?*TextMateState = if (state.vtable == &TextMateState.vtable)
            @ptrCast(@alignCast(state.context))
        else
            null;
        const previous = if (input) |textmate_state| (if (textmate_state.first_line) null else textmate_state.stack) else null;
        const existing_end_stack: ?*tm_main.StateStack = if (prev_end_state) |existing|
            stackOfState(existing)
        else
            null;
        // Upstream limits a line to 500 ms. A partial tokenization keeps the
        // input state so following lines are not derived from truncated token
        // state.
        if (self.theme_target.has_theme) {
            const result = try self.grammar.tokenizeLine2Incremental(io, line, previous, existing_end_stack, 500, state_allocator);
            const end_state = try wrapEndState(allocator, state, prev_end_state, result.rule_stack, result.stopped_early);
            return .{
                .tokens = try tokensFromBinary(allocator, line, result.tokens),
                .endState = end_state,
            };
        }

        const result = try self.grammar.tokenizeLineIncremental(io, line, previous, existing_end_stack, 500, state_allocator);
        const end_state = try wrapEndState(allocator, state, prev_end_state, result.rule_stack, result.stopped_early);
        const active_theme = tokenization.lockActiveTokenTheme(@import("../../../../base/common/windowDispatch.zig").backingIo(io));
        defer tokenization.unlockActiveTokenTheme(@import("../../../../base/common/windowDispatch.zig").backingIo(io));
        return .{
            .tokens = try tokensFromScopes(
                allocator,
                line,
                result.tokens,
                active_theme,
                self.grammar.balanced_bracket_selectors,
            ),
            .endState = end_state,
        };
    }

    fn dispose(ctx: *anyopaque) void {
        const self: *TextMateSupport = @ptrCast(@alignCast(ctx));
        self.deinit();
    }

    pub const vtable = ITokenizationSupport.VTable{
        .getInitialState = getInitialState,
        .tokenizeEncoded = tokenizeEncoded,
        .tokenizeEncodedWithStateAllocator = tokenizeEncodedWithStateAllocator,
        .tokenizeEncodedIncremental = tokenizeEncodedIncremental,
        .dispose = dispose,
    };
};

// `vscode_textmate`'s `EncodedTokenAttributes` (`u32`) and the editor's
// `TokenMetadata` (`packed struct(u32)`) share the exact upstream bit layout.
comptime {
    const c = tm.encodedTokenAttributes.Constants;
    const probe = tm.encodedTokenAttributes.set(
        0,
        0x5A,
        tm.encodedTokenAttributes.OptionalStandardTokenType.string,
        true,
        tm.encodedTokenAttributes.FontStyle.bold | tm.encodedTokenAttributes.FontStyle.underline,
        0x123,
        0x7E,
    );
    const decoded: TokenMetadata = @bitCast(probe);
    std.debug.assert(decoded.languageId == 0x5A);
    std.debug.assert(decoded.tokenType == .String);
    std.debug.assert(decoded.balancedBrackets == true);
    std.debug.assert(!decoded.fontStyle.italic and decoded.fontStyle.bold and decoded.fontStyle.underline and !decoded.fontStyle.strikethrough);
    std.debug.assert(decoded.foreground == 0x123);
    std.debug.assert(decoded.background == 0x7E);
    std.debug.assert(@bitOffsetOf(TokenMetadata, "languageId") == c.languageid_offset);
    std.debug.assert(@bitOffsetOf(TokenMetadata, "tokenType") == c.token_type_offset);
    std.debug.assert(@bitOffsetOf(TokenMetadata, "balancedBrackets") == c.balanced_brackets_offset);
    std.debug.assert(@bitOffsetOf(TokenMetadata, "fontStyle") == c.font_style_offset);
    std.debug.assert(@bitOffsetOf(TokenMetadata, "foreground") == c.foreground_offset);
    std.debug.assert(@bitOffsetOf(TokenMetadata, "background") == c.background_offset);
}

fn tokensFromBinary(allocator: Allocator, line: []const u8, binary_tokens: []const u32) ![]TokenPacked {
    const count = binary_tokens.len / 2;
    if (count == 0) {
        const result = try allocator.alloc(TokenPacked, 1);
        result[0] = .{ .endOffset = 0, .metadata = defaultMetadata() };
        return result;
    }
    const result = try allocator.alloc(TokenPacked, count);
    for (0..count) |i| {
        const start = @min(binary_tokens[i * 2], line.len);
        const metadata: TokenMetadata = @bitCast(binary_tokens[i * 2 + 1]);
        result[i] = .{ .endOffset = @intCast(start), .metadata = metadata };
    }
    return result;
}

fn defaultMetadata() TokenMetadata {
    var metadata = TokenMetadata.default;
    metadata.languageId = 0;
    metadata.balancedBrackets = true;
    return metadata;
}

pub fn isTextMate(support: ITokenizationSupport) bool {
    return support.vtable == &TextMateSupport.vtable or line_limit.isLimited(support);
}

pub fn create(allocator: Allocator, io: std.Io, languageId: []const u8) !?ITokenizationSupport {
    const scope = grammarScope(io, languageId) orelse return null;
    try ensureInitialized();
    const config = grammarConfiguration(loader_context.grammars, scope);
    const grammar = (try registry.?.loadGrammarWithConfiguration(io, scope, 0, config)) orelse return null;
    return try createFromGrammarWithTheme(allocator, languageId, grammar, &main_theme_target);
}

/// Builds a tokenization support around a grammar owned by the caller. The
/// async worker thread uses this with its own `WorkerRegistry`, matching
/// upstream's per-web-worker grammar registry.
pub fn createFromGrammar(allocator: Allocator, languageId: []const u8, grammar: *tm_main.IGrammar) !ITokenizationSupport {
    return createFromGrammarWithTheme(allocator, languageId, grammar, &main_theme_target);
}

pub fn createFromGrammarWithTheme(allocator: Allocator, languageId: []const u8, grammar: *tm_main.IGrammar, theme_target: *const ThemeTarget) !ITokenizationSupport {
    const context = try allocator.create(TextMateSupport);
    errdefer allocator.destroy(context);
    context.* = .{
        .allocator = allocator,
        .grammar = grammar,
        .language_id = try allocator.dupe(u8, languageId),
        .theme_target = theme_target,
    };
    return .{ .context = context, .vtable = &TextMateSupport.vtable };
}

/// Grammar registry used by the background tokenizer thread. It mirrors the
/// workbench's per-worker `TMGrammarFactory`: a separate Oniguruma/grammar
/// registry so renderer tokenization and worker tokenization never share
/// mutable grammar state.
pub const WorkerRegistry = struct {
    allocator: Allocator,
    onig_lib: *tm_main.OnigLib,
    registry: *tm_main.Registry,
    loader: *LoaderContext,
    theme_target: ThemeTarget = .{},

    pub fn init(allocator: Allocator) !WorkerRegistry {
        return initWithGrammars(allocator, loader_context.grammars);
    }

    pub fn initWithGrammars(allocator: Allocator, grammars: []const scopes.Grammar) !WorkerRegistry {
        const onig = try allocator.create(tm_main.OnigLib);
        errdefer allocator.destroy(onig);
        onig.* = tm_main.OnigLib.init(allocator);
        const loader = try allocator.create(LoaderContext);
        errdefer allocator.destroy(loader);
        loader.* = .{ .allocator = allocator, .grammars = grammars };
        const worker_registry = try tm_main.Registry.init(allocator, .{
            .onig_lib = onig.interface(),
            .emit_fonts = false,
            .context = loader,
            .load_grammar = loadGrammar,
            .get_injections = getInjections,
        });
        return .{ .allocator = allocator, .onig_lib = onig, .registry = worker_registry, .loader = loader };
    }

    pub fn deinit(self: *WorkerRegistry) void {
        self.registry.dispose();
        self.loader.clear();
        self.allocator.destroy(self.loader);
        self.allocator.destroy(self.onig_lib);
    }

    pub fn setTheme(self: *WorkerRegistry, snapshot: ?*const ThemeSnapshot) !void {
        if (snapshot) |active| {
            try self.registry.setTheme(&active.raw, active.color_map);
            self.theme_target.has_theme = true;
        } else {
            const empty = tm_theme.RawTheme{};
            try self.registry.setTheme(&empty, null);
            self.theme_target.has_theme = false;
        }
    }

    pub fn createSupport(self: *const WorkerRegistry, allocator: Allocator, languageId: []const u8, grammar: *tm_main.IGrammar) !ITokenizationSupport {
        return createFromGrammarWithTheme(allocator, languageId, grammar, &self.theme_target);
    }

    pub fn loadGrammarForLanguage(self: *WorkerRegistry, io: std.Io, languageId: []const u8, encodedLanguageId: u32) !?*tm_main.IGrammar {
        const scope = grammarScopeForCatalog(io, self.loader.grammars, languageId) orelse return null;
        return self.loadGrammarForScope(io, scope, encodedLanguageId);
    }

    fn loadGrammarForScope(self: *WorkerRegistry, io: std.Io, scope: []const u8, encodedLanguageId: u32) !?*tm_main.IGrammar {
        const config = grammarConfiguration(self.loader.grammars, scope);
        return self.registry.loadGrammarWithConfiguration(io, scope, encodedLanguageId, config);
    }
};

/// Returns the vscode-textmate state stack wrapped by `state`.
pub fn stackOfState(state: IState) ?*tm_main.StateStack {
    if (state.vtable != &TextMateState.vtable) return null;
    const textmate_state: *TextMateState = @ptrCast(@alignCast(state.context));
    return textmate_state.stack;
}

/// Wraps a vscode-textmate state stack as an `IState` allocated with
/// `allocator`, for applying worker state deltas on the renderer thread.
pub fn stateFromStack(allocator: Allocator, stack: ?*tm_main.StateStack, first_line: bool) !IState {
    const state = try allocator.create(TextMateState);
    state.* = .{ .stack = stack, .first_line = first_line };
    return .{ .context = state, .vtable = &TextMateState.vtable };
}

test "textmate tokenizer: VS Code grammars and fallbacks are available" {
    if (vscode_syntax.scopeForLanguage("jsonc") == null) return error.SkipZigTest;
    try std.testing.expectEqualStrings("source.json.comments", grammarScope(std.testing.io, "jsonc").?);
    try std.testing.expectEqualStrings("source.js.jsx", grammarScope(std.testing.io, "javascriptreact").?);
    try std.testing.expect(vscode_syntax.dataForScope("source.json.comments") != null);
    try std.testing.expect(vscode_syntax.dataForScope("source.zig") != null);
    try ensureInitialized();
}

test "textmate tokenizer: zig grammar produces scopes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const support = (try create(allocator, std.testing.io, "zig")) orelse return error.NoSupport;
    defer support.dispose();
    const state = try support.getInitialState(allocator);
    const result = try support.tokenizeEncoded(std.testing.io, allocator, "const x = 1; // hi", true, state);
    try std.testing.expect(result.tokens.len >= 2);
    try std.testing.expectEqual(StandardTokenType.Comment, result.tokens[result.tokens.len - 1].metadata.tokenType);
}

test "textmate tokenizer: markdown fallback grammar tokenizes headings" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const support = (try create(allocator, std.testing.io, "markdown")) orelse return error.NoSupport;
    defer support.dispose();
    const textmate: *TextMateSupport = @ptrCast(@alignCast(support.context));
    const result = try textmate.grammar.tokenizeLine(std.testing.io, "# Heading", null, 0);

    var saw_heading = false;
    for (result.tokens) |token| {
        for (token.scopes) |scope| {
            if (std.mem.eql(u8, scope, "markup.heading.markdown")) saw_heading = true;
        }
    }
    try std.testing.expect(saw_heading);
}

/// Whether a TextMate grammar scope is known for this language. The async
/// background tokenizer only takes over models with a grammar; all other
/// languages keep the synchronous default background tokenizer.
pub fn hasGrammar(io: std.Io, languageId: []const u8) bool {
    return grammarScope(io, languageId) != null;
}

/// Per-language `editor.maxTokenizationLineLength`, owned by the workbench
/// feature. Registered wrappers hold a stable pointer, so a configuration
/// change does not have to replace the registered tokenization support.
var line_limits: std.StringHashMapUnmanaged(*usize) = .empty;

pub fn lineLimitForLanguage(languageId: []const u8) *const usize {
    const gop = line_limits.getOrPut(registry_allocator, languageId) catch return &fallback_line_limit;
    if (!gop.found_existing) {
        gop.key_ptr.* = registry_allocator.dupe(u8, languageId) catch {
            _ = line_limits.remove(languageId);
            return &fallback_line_limit;
        };
        gop.value_ptr.* = registry_allocator.create(usize) catch {
            registry_allocator.free(gop.key_ptr.*);
            _ = line_limits.remove(languageId);
            return &fallback_line_limit;
        };
        gop.value_ptr.*.* = default_limit;
    }
    return gop.value_ptr.*;
}

var fallback_line_limit: usize = default_limit;

pub const LineLimitListener = struct {
    context: *anyopaque,
    changed: *const fn (context: *anyopaque, languageId: []const u8, limit: usize) void,
};

var line_limit_listeners: std.ArrayList(LineLimitListener) = .empty;

pub fn addLineLimitListener(listener: LineLimitListener) !void {
    try line_limit_listeners.append(registry_allocator, listener);
}

pub fn removeLineLimitListener(context: *anyopaque) void {
    var index: usize = 0;
    while (index < line_limit_listeners.items.len) {
        if (line_limit_listeners.items[index].context == context) {
            _ = line_limit_listeners.orderedRemove(index);
        } else index += 1;
    }
}

/// Applies the language-specific configuration value. Wrappers read the
/// shared value directly; the background workers are notified separately.
pub fn setLanguageLineLimit(languageId: []const u8, limit: usize) bool {
    const pointer = lineLimitForLanguage(languageId);
    if (pointer.* == limit) return false;
    @constCast(pointer).* = limit;
    for (line_limit_listeners.items) |listener| listener.changed(listener.context, languageId, limit);
    return true;
}

/// Registers the bundled or contributed TextMate tokenizer for a language the
/// host is about to tokenize. Replaces the old model-construction hook.
pub fn ensureTokenizer(io: std.Io, languageId: []const u8) void {
    const registry_instance = &@import("../../../../editor/common/tokenizationRegistry.zig").TokenizationRegistry.instance;
    if (registry_instance.get(languageId) != null) return;
    const limit = lineLimitForLanguage(languageId);
    const support = create(registry_allocator, io, languageId) catch return orelse return;
    const limited = registry_allocator.create(line_limit.TokenizationSupportWithLineLimit) catch {
        support.dispose();
        return;
    };
    limited.* = .{
        .allocator = registry_allocator,
        .actual = support,
        .encoded_language_id = .Null,
        .limit = limit,
    };
    registry_instance.register(languageId, limited.interface()) catch limited.interface().dispose();
}

pub fn attachAsyncLoader(io: std.Io, window: *dispatch.Queue) void {
    detachAsyncLoader();
    async_loader_io = io;
    async_loader_window = window;
}

pub fn detachAsyncLoader() void {
    cancelPendingLoads();
    async_loader_io = null;
    async_loader_window = null;
}

pub fn hasPendingLoads() bool {
    return pending_loads.items.len > 0;
}

/// Port of upstream `TokenizationRegistry.registerFactory` / `getOrCreate`:
/// queues grammar loading and initial rule compilation onto the worker pool
/// when an async loader is attached, or falls back to synchronous
/// `ensureTokenizer` in headless unit tests.
pub fn requestTokenizer(io: std.Io, languageId: []const u8) void {
    const registry_instance = &@import("../../../../editor/common/tokenizationRegistry.zig").TokenizationRegistry.instance;
    if (registry_instance.get(languageId) != null) return;
    const loader_io = async_loader_io orelse {
        ensureTokenizer(io, languageId);
        return;
    };
    const window = async_loader_window orelse {
        ensureTokenizer(io, languageId);
        return;
    };
    for (pending_loads.items) |pending| {
        if (std.mem.eql(u8, pending.language_id, languageId)) return;
    }
    const scope = grammarScope(io, languageId) orelse return;
    const job = registry_allocator.create(AsyncGrammarJob) catch return;
    var grammars_arena = std.heap.ArenaAllocator.init(registry_allocator);
    const cloned_grammars = cloneGrammars(grammars_arena.allocator(), loader_context.grammars) catch {
        grammars_arena.deinit();
        registry_allocator.destroy(job);
        return;
    };
    const language_copy = registry_allocator.dupe(u8, languageId) catch {
        grammars_arena.deinit();
        registry_allocator.destroy(job);
        return;
    };
    const scope_copy = registry_allocator.dupe(u8, scope) catch {
        registry_allocator.free(language_copy);
        grammars_arena.deinit();
        registry_allocator.destroy(job);
        return;
    };
    job.* = .{
        .language_id = language_copy,
        .scope = scope_copy,
        .generation = catalog_generation,
        .io = loader_io,
        .grammars_arena = grammars_arena,
        .grammars = cloned_grammars,
        .theme_snapshot = currentTheme(),
        .completion = .{ .queue = window, .context = job, .run = finishGrammarLoadJob, .progress = true },
        .future = undefined,
    };
    pending_loads.append(registry_allocator, job) catch {
        destroyJob(job);
        return;
    };
    job.future = loader_io.async(runGrammarLoadJob, .{job});
}

fn cloneStrings(arena: Allocator, strings: []const []const u8) ![]const []const u8 {
    const copy = try arena.alloc([]const u8, strings.len);
    for (strings, copy) |entry, *out| out.* = try arena.dupe(u8, entry);
    return copy;
}

fn cloneGrammars(arena: Allocator, grammars: []const scopes.Grammar) ![]const scopes.Grammar {
    const copy = try arena.alloc(scopes.Grammar, grammars.len);
    for (grammars, copy) |grammar, *out| {
        out.* = .{
            .root = try arena.dupe(u8, grammar.root),
            .language = try arena.dupe(u8, grammar.language),
            .scope = try arena.dupe(u8, grammar.scope),
            .path = try arena.dupe(u8, grammar.path),
            .location = try arena.dupe(u8, grammar.location),
            .inject_to = try cloneStrings(arena, grammar.inject_to),
            .injections = try cloneStrings(arena, grammar.injections),
            .balanced_bracket_selectors = try cloneStrings(arena, grammar.balanced_bracket_selectors),
            .unbalanced_bracket_selectors = try cloneStrings(arena, grammar.unbalanced_bracket_selectors),
        };
    }
    return copy;
}

fn destroyJob(job: *AsyncGrammarJob) void {
    if (job.theme_snapshot) |*snapshot| snapshot.release();
    job.grammars_arena.deinit();
    registry_allocator.free(job.scope);
    registry_allocator.free(job.language_id);
    registry_allocator.destroy(job);
}

pub fn beginCancelPendingLoads() void {
    for (pending_loads.items) |job| {
        job.canceled.store(true, .release);
        job.completion.detach();
    }
}

fn cancelPendingLoads() void {
    beginCancelPendingLoads();
    for (pending_loads.items) |job| {
        const result = job.future.cancel(job.io);
        switch (result) {
            .ready => |ready| {
                ready.worker_registry.deinit();
                registry_allocator.destroy(ready.worker_registry);
            },
            .empty, .err => {},
        }
        destroyJob(job);
    }
    pending_loads.deinit(registry_allocator);
    pending_loads = .empty;
}

fn runGrammarLoadJob(job: *AsyncGrammarJob) AsyncLoadResult {
    defer job.completion.post();
    if (job.canceled.load(.acquire)) return .{ .err = error.Canceled };
    const backing = dispatch.backingIo(job.io);
    const worker_reg = registry_allocator.create(WorkerRegistry) catch |err| return .{ .err = err };
    worker_reg.* = WorkerRegistry.initWithGrammars(registry_allocator, job.grammars) catch |err| {
        registry_allocator.destroy(worker_reg);
        return .{ .err = err };
    };
    worker_reg.loader.canceled = &job.canceled;
    if (job.theme_snapshot) |snap| {
        worker_reg.setTheme(snap.get()) catch {
            worker_reg.theme_target.has_theme = false;
        };
    }
    const grammar = (worker_reg.loadGrammarForScope(backing, job.scope, 0) catch |err| {
        worker_reg.deinit();
        registry_allocator.destroy(worker_reg);
        return .{ .err = err };
    }) orelse {
        worker_reg.deinit();
        registry_allocator.destroy(worker_reg);
        return .empty;
    };
    worker_reg.loader.canceled = null;
    worker_reg.loader.grammars = &.{};
    if (job.canceled.load(.acquire)) {
        worker_reg.deinit();
        registry_allocator.destroy(worker_reg);
        return .{ .err = error.Canceled };
    }
    // Pre-warm root rule, injections, and root Oniguruma scanner off-thread
    // so the first repaint after registration does not stall the UI thread.
    var warmup = std.heap.ArenaAllocator.init(registry_allocator);
    defer warmup.deinit();
    grammar.setCancelFlag(&job.canceled);
    defer grammar.setCancelFlag(null);
    _ = grammar.tokenizeLine2Incremental(backing, "", null, null, 500, warmup.allocator()) catch |err| {
        if (err == error.Canceled or job.canceled.load(.acquire)) {
            worker_reg.deinit();
            registry_allocator.destroy(worker_reg);
            return .{ .err = error.Canceled };
        }
    };
    if (job.canceled.load(.acquire)) {
        worker_reg.deinit();
        registry_allocator.destroy(worker_reg);
        return .{ .err = error.Canceled };
    }
    return .{ .ready = .{ .worker_registry = worker_reg, .grammar = grammar } };
}

fn finishGrammarLoadJob(context: *anyopaque, _: i64, _: bool) bool {
    const job: *AsyncGrammarJob = @ptrCast(@alignCast(context));
    for (pending_loads.items, 0..) |entry, index| {
        if (entry == job) {
            _ = pending_loads.swapRemove(index);
            break;
        }
    }
    const result = job.future.await(job.io);
    const expected_theme_inner = if (job.theme_snapshot) |snap| snap.inner else null;
    const current_theme_inner = if (current_theme) |cur| cur.inner else null;
    const theme_changed = expected_theme_inner != current_theme_inner;
    const ready = switch (result) {
        .ready => |ready| ready,
        .empty, .err => {
            destroyJob(job);
            return false;
        },
    };
    const registry_instance = &@import("../../../../editor/common/tokenizationRegistry.zig").TokenizationRegistry.instance;
    if (job.generation != catalog_generation or registry_instance.get(job.language_id) != null) {
        ready.worker_registry.deinit();
        registry_allocator.destroy(ready.worker_registry);
        destroyJob(job);
        return false;
    }
    if (theme_changed) {
        ready.worker_registry.setTheme(if (current_theme) |snap| snap.get() else null) catch {
            ready.worker_registry.theme_target.has_theme = false;
        };
    }
    async_registries.append(registry_allocator, ready.worker_registry) catch {
        ready.worker_registry.deinit();
        registry_allocator.destroy(ready.worker_registry);
        destroyJob(job);
        return false;
    };
    const support = createFromGrammarWithTheme(registry_allocator, job.language_id, ready.grammar, &ready.worker_registry.theme_target) catch {
        _ = async_registries.pop();
        ready.worker_registry.deinit();
        registry_allocator.destroy(ready.worker_registry);
        destroyJob(job);
        return false;
    };
    const limited = registry_allocator.create(line_limit.TokenizationSupportWithLineLimit) catch {
        support.dispose();
        _ = async_registries.pop();
        ready.worker_registry.deinit();
        registry_allocator.destroy(ready.worker_registry);
        destroyJob(job);
        return false;
    };
    limited.* = .{
        .allocator = registry_allocator,
        .actual = support,
        .encoded_language_id = .Null,
        .limit = lineLimitForLanguage(job.language_id),
    };
    registry_instance.register(job.language_id, limited.interface()) catch {
        limited.interface().dispose();
        _ = async_registries.pop();
        ready.worker_registry.deinit();
        registry_allocator.destroy(ready.worker_registry);
        destroyJob(job);
        return false;
    };
    destroyJob(job);
    return true;
}

test "textmate tokenizer: integrated through TextModel" {
    ensureTokenizer(std.testing.io, "zig");
    const TestModel = @import("../../../../editor/test/common/port/testSupport.zig").TestModel;
    var ctx = try TestModel.init(std.testing.allocator, "const x = 1; // hi", "zig");
    defer ctx.deinit();
    ctx.model.forceTokenization(1);
    var lineTokens = try ctx.model.tokenization().getLineTokens(1);
    defer lineTokens.deinit();
    var found_comment = false;
    for (0..lineTokens.getCount()) |i| {
        if (lineTokens.getStandardTokenType(i) == .Comment) found_comment = true;
    }
    try std.testing.expect(found_comment);
}

fn tokensFromScopes(
    allocator: Allocator,
    line: []const u8,
    tokens: []const tm_main.IToken,
    theme: ?*tokenization.TokenTheme,
    selectors: ?*const tm.grammar.BalancedBracketSelectors,
) ![]TokenPacked {
    var result: std.ArrayList(TokenPacked) = .empty;
    errdefer result.deinit(allocator);
    const root_rule = if (theme) |active| active._match("") else null;

    for (tokens) |token| {
        if (token.end_index <= token.start_index) continue;
        // Grammar is configured with `.offset_encoding = .utf8`, so token
        // indices are already UTF-8 byte offsets into `line`.
        const start = @min(token.start_index, line.len);
        var metadata = defaultMetadata();
        metadata.balancedBrackets = if (selectors) |matcher| matcher.match(token.scopes) else false;
        for (token.scopes) |scope| {
            const token_type = toStandardTokenType(scope);
            if (token_type != .Other) metadata.tokenType = token_type;
            if (theme) |active| {
                applyThemeRule(&metadata, active, scope, root_rule.?);
            } else {
                metadata = metadataForScope(metadata, scope);
            }
        }
        if (result.items.len > 0 and result.items[result.items.len - 1].metadata == metadata) {
            // Keep the previous token's start offset; conversion extends it.
        } else {
            try result.append(allocator, .{ .endOffset = @intCast(start), .metadata = metadata });
        }
    }
    if (result.items.len == 0) try result.append(allocator, .{ .endOffset = 0, .metadata = defaultMetadata() });
    return result.toOwnedSlice(allocator);
}

fn applyThemeRule(
    metadata: *TokenMetadata,
    theme: *tokenization.TokenTheme,
    scope: []const u8,
    root_rule: *const tokenization.ThemeTrieElementRule,
) void {
    const rule = theme._match(scope);
    if (rule == root_rule) return;

    // Rules inherit their parent's colors, so only apply a color when it
    // differs from the theme default. That keeps an outer scope's color when
    // an inner scope only contributes a font style (or has no rule of its own).
    if (rule.getForeground() != root_rule.getForeground()) metadata.foreground = rule.getForeground();
    const background: u8 = @intCast(rule.getBackground());
    if (background != @as(u8, @intCast(root_rule.getBackground()))) metadata.background = background;

    const font_style = rule.getFontStyle();
    if (font_style.bold or font_style.italic or font_style.underline or font_style.strikethrough) {
        metadata.fontStyle = font_style;
    }
}

fn metadataForScope(metadata_: TokenMetadata, scope: []const u8) TokenMetadata {
    var metadata = metadata_;
    if (std.mem.startsWith(u8, scope, "comment")) {
        metadata.tokenType = .Comment;
        metadata.foreground = 5;
    } else if (std.mem.startsWith(u8, scope, "string")) {
        metadata.tokenType = .String;
        metadata.foreground = 6;
    } else if (std.mem.indexOf(u8, scope, "regexp") != null) {
        metadata.tokenType = .RegEx;
        metadata.foreground = 7;
    } else if (std.mem.startsWith(u8, scope, "invalid")) {
        metadata.foreground = 7;
    } else if (std.mem.startsWith(u8, scope, "markup.inline.raw") or
        std.mem.startsWith(u8, scope, "punctuation.definition.raw"))
    {
        // Dark+ colors inline code with the string color. Backticks have a
        // separate punctuation scope in the grammar, so map both.
        metadata.foreground = 6;
    } else if (std.mem.startsWith(u8, scope, "keyword") or std.mem.startsWith(u8, scope, "storage")) {
        metadata.foreground = 8;
    } else if (std.mem.startsWith(u8, scope, "constant")) {
        metadata.foreground = 9;
    } else if (std.mem.startsWith(u8, scope, "support.function") or
        std.mem.startsWith(u8, scope, "entity.name.function") or
        std.mem.startsWith(u8, scope, "entity.name.section"))
    {
        metadata.foreground = 10;
    } else if (std.mem.startsWith(u8, scope, "support.type") or
        std.mem.startsWith(u8, scope, "support.class") or
        std.mem.startsWith(u8, scope, "entity.name.type") or
        std.mem.startsWith(u8, scope, "entity.name.tag"))
    {
        metadata.foreground = 11;
    } else if (std.mem.startsWith(u8, scope, "variable")) {
        metadata.foreground = 12;
    }
    return metadata;
}

test "textmate tokenizer: state survives lines" {
    if (vscode_syntax.dataForScope("source.c") == null) return error.SkipZigTest;
    ensureTokenizer(std.testing.io, "c");
    const TestModel = @import("../../../../editor/test/common/port/testSupport.zig").TestModel;
    var ctx = try TestModel.init(std.testing.allocator, "/* comment\nstill */ int x = 1;", "c");
    defer ctx.deinit();
    ctx.model.forceTokenization(2);

    var line1 = try ctx.model.tokenization().getLineTokens(1);
    defer line1.deinit();
    try std.testing.expectEqual(StandardTokenType.Comment, line1.getStandardTokenType(0));

    var line2 = try ctx.model.tokenization().getLineTokens(2);
    defer line2.deinit();
    try std.testing.expectEqual(StandardTokenType.Comment, line2.getStandardTokenType(0));
    try std.testing.expect(line2.getCount() > 1);
}

test "textmate tokenizer: token text and foreground stay aligned" {
    ensureTokenizer(std.testing.io, "zig");
    const TestModel = @import("../../../../editor/test/common/port/testSupport.zig").TestModel;
    var ctx = try TestModel.init(std.testing.allocator, "const std = @import(\"std\");", "zig");
    defer ctx.deinit();
    ctx.model.forceTokenization(1);

    var tokens = try ctx.model.tokenization().getLineTokens(1);
    defer tokens.deinit();

    var saw_const = false;
    var saw_std_variable = false;
    var saw_string = false;
    var saw_import = false;
    for (0..tokens.getCount()) |i| {
        const text = tokens.getTokenText(i);
        const fg = tokens.getForeground(i);
        if (std.mem.eql(u8, text, "const")) {
            saw_const = true;
            try std.testing.expectEqual(@as(u9, 8), fg);
        } else if (std.mem.eql(u8, text, "std")) {
            saw_std_variable = true;
            try std.testing.expectEqual(@as(u9, 12), fg);
        } else if (std.mem.eql(u8, text, "\"std\"")) {
            saw_string = true;
            try std.testing.expectEqual(@as(u9, 6), fg);
        } else if (std.mem.eql(u8, text, "@import")) {
            saw_import = true;
            try std.testing.expectEqual(@as(u9, 10), fg);
        }
    }
    try std.testing.expect(saw_const and saw_std_variable and saw_string and saw_import);
}

test "textmate tokenizer: multi-byte UTF-8 token offsets stay aligned without UTF-16 conversion" {
    ensureTokenizer(std.testing.io, "zig");
    const TestModel = @import("../../../../editor/test/common/port/testSupport.zig").TestModel;
    var ctx = try TestModel.init(std.testing.allocator, "const s = \"😀é\"; // hi", "zig");
    defer ctx.deinit();
    ctx.model.forceTokenization(1);

    var tokens = try ctx.model.tokenization().getLineTokens(1);
    defer tokens.deinit();

    var saw_string = false;
    var saw_comment = false;
    for (0..tokens.getCount()) |i| {
        const text = tokens.getTokenText(i);
        if (std.mem.eql(u8, text, "\"😀é\"")) saw_string = true;
        if (tokens.getStandardTokenType(i) == .Comment and std.mem.indexOf(u8, text, "// hi") != null) saw_comment = true;
    }
    try std.testing.expect(saw_string and saw_comment);
}

test "textmate tokenizer: markdown inline raw scopes use the string color" {
    const line = "a `code` span";
    const root_scopes = [_][]const u8{ "text.html.markdown", "meta.paragraph.markdown" };
    const raw_scopes = [_][]const u8{
        "text.html.markdown",
        "meta.paragraph.markdown",
        "markup.inline.raw.string.markdown",
        "punctuation.definition.raw.markdown",
    };
    const segments = [_]tm_main.IToken{
        .{ .start_index = 0, .end_index = 2, .scopes = &root_scopes },
        .{ .start_index = 2, .end_index = 8, .scopes = &raw_scopes },
        .{ .start_index = 8, .end_index = 13, .scopes = &root_scopes },
    };
    const tokens = try tokensFromScopes(std.testing.allocator, line, &segments, null, null);
    defer std.testing.allocator.free(tokens);

    try std.testing.expectEqual(@as(usize, 3), tokens.len);
    try std.testing.expectEqual(@as(u32, 0), tokens[0].endOffset);
    try std.testing.expectEqual(TokenMetadata.default.foreground, tokens[0].metadata.foreground);
    try std.testing.expectEqual(@as(u32, 2), tokens[1].endOffset);
    try std.testing.expectEqual(@as(u9, 6), tokens[1].metadata.foreground);
    try std.testing.expectEqual(@as(u32, 8), tokens[2].endOffset);
    try std.testing.expectEqual(TokenMetadata.default.foreground, tokens[2].metadata.foreground);
}

test "textmate tokenizer: markdown does not break later tokenization" {
    ensureTokenizer(std.testing.io, "html");
    ensureTokenizer(std.testing.io, "markdown");
    ensureTokenizer(std.testing.io, "zig");
    const TestModel = @import("../../../../editor/test/common/port/testSupport.zig").TestModel;

    var html = try TestModel.init(std.testing.allocator, "<div>hi</div>", "html");
    defer html.deinit();
    html.model.forceTokenization(1);
    var html_tokens = try html.model.tokenization().getLineTokens(1);
    defer html_tokens.deinit();
    try std.testing.expect(html_tokens.getCount() > 0);

    var markdown = try TestModel.init(std.testing.allocator, "a `code` span", "markdown");
    defer markdown.deinit();
    markdown.model.forceTokenization(1);
    var markdown_tokens = try markdown.model.tokenization().getLineTokens(1);
    defer markdown_tokens.deinit();

    var zig = try TestModel.init(std.testing.allocator, "const x = 1;", "zig");
    defer zig.deinit();
    zig.model.forceTokenization(1);
    var tokens = try zig.model.tokenization().getLineTokens(1);
    defer tokens.deinit();

    var saw_const = false;
    for (0..tokens.getCount()) |i| {
        if (std.mem.eql(u8, tokens.getTokenText(i), "const")) {
            saw_const = true;
            try std.testing.expectEqual(@as(u9, 8), tokens.getForeground(i));
        }
    }
    try std.testing.expect(saw_const);
}

test "textmate tokenizer: token cache shifts after inserting a line above" {
    ensureTokenizer(std.testing.io, "zig");
    const TestModel = @import("../../../../editor/test/common/port/testSupport.zig").TestModel;
    const Range = @import("../../../../editor/common/core/range.zig").Range;

    var ctx = try TestModel.init(std.testing.allocator, "const a = 1;\n/// comment\npub fn f() void {}\n", "zig");
    defer ctx.deinit();
    ctx.model.forceTokenization(3);

    try ctx.applyEdit(Range.init(1, 1, 1, 1), "\n\n");

    var tokens = try ctx.model.tokenization().getLineTokens(4);
    defer tokens.deinit();
    var found_comment = false;
    for (0..tokens.getCount()) |i| {
        if (tokens.getStandardTokenType(i) == .Comment) found_comment = true;
    }
    try std.testing.expect(found_comment);
}

test "TextMate bracket scope exclusions override inclusions in foreground and worker tokens" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "grammar.json", .data =
        \\{"scopeName":"source.brackets","patterns":[
        \\  {"match":"<","name":"punctuation.generic"},
        \\  {"match":"=>","name":"keyword.operator.arrow"}
        \\]}
    });
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const items = try std.json.parseFromSliceLeaky(std.json.Value, a,
        \\[{"language":"brackets","scopeName":"source.brackets","path":"grammar.json",
        \\  "balancedBracketScopes":["punctuation","keyword"],
        \\  "unbalancedBracketScopes":["keyword.operator.arrow"]}]
    , .{});
    const catalog = try extension_points.collectGrammars(a, root, items);
    setGrammarCatalog(catalog);
    defer setGrammarCatalog(&.{});
    const line = "x<=>";
    const support = (try create(a, io, "brackets")) orelse return error.NoSupport;
    defer support.dispose();
    const state = try support.getInitialState(a);
    const foreground = try support.tokenizeEncoded(io, a, line, true, state);

    var worker = try WorkerRegistry.initWithGrammars(std.testing.allocator, try cloneGrammars(a, catalog));
    defer worker.deinit();
    const grammar = (try worker.loadGrammarForLanguage(io, "brackets", 1)) orelse return error.NoSupport;
    const binary = try grammar.tokenizeLine2(io, line, null, 500);
    for ([_][]const TokenPacked{ foreground.tokens, try tokensFromBinary(a, line, binary.tokens) }) |tokens| {
        try std.testing.expectEqual(3, tokens.len);
        try std.testing.expect(!tokens[0].metadata.balancedBrackets);
        try std.testing.expectEqual(1, tokens[1].endOffset);
        try std.testing.expect(tokens[1].metadata.balancedBrackets);
        try std.testing.expectEqual(2, tokens[2].endOffset);
        try std.testing.expect(!tokens[2].metadata.balancedBrackets);
    }
}

test "textmate tokenizer: a new installed catalog replaces cached scope definitions" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "first.json", .data = "{\"scopeName\":\"source.catalog-fixture\",\"patterns\":[{\"match\":\"probe\",\"name\":\"comment.line.catalog-first\"}]}" });
    try tmp.dir.writeFile(io, .{ .sub_path = "second.json", .data = "{\"scopeName\":\"source.catalog-fixture\",\"patterns\":[{\"match\":\"probe\",\"name\":\"string.quoted.catalog-second\"}]}" });
    const first = try tmp.dir.realPathFileAlloc(io, "first.json", a);
    defer a.free(first);
    const second = try tmp.dir.realPathFileAlloc(io, "second.json", a);
    defer a.free(second);
    defer setGrammarCatalog(&.{});
    for ([_][]const u8{ first, second }, [_][]const u8{ "comment.line.catalog-first", "string.quoted.catalog-second" }) |path, expected| {
        const catalog = [_]scopes.Grammar{.{ .root = "", .language = "catalog-fixture", .scope = "source.catalog-fixture", .path = path, .location = path, .inject_to = &.{} }};
        setGrammarCatalog(&catalog);
        ensureTokenizer(io, "catalog-fixture");
        const support = (try create(a, io, "catalog-fixture")) orelse return error.NoSupport;
        defer support.dispose();
        const textmate: *TextMateSupport = @ptrCast(@alignCast(support.context));
        const result = try textmate.grammar.tokenizeLine(io, "probe", null, 500);
        var found = false;
        for (result.tokens) |token| for (token.scopes) |scope| {
            if (std.mem.eql(u8, scope, expected)) found = true;
        };
        try std.testing.expect(found);
        {
            const TestModel = @import("../../../../editor/test/common/port/testSupport.zig").TestModel;
            var model = try TestModel.init(a, "probe", "catalog-fixture");
            defer model.deinit();
            model.model.forceTokenization(1);
            var tokens = try model.model.tokenization().getLineTokens(1);
            defer tokens.deinit();
            try std.testing.expectEqual(if (std.mem.startsWith(u8, expected, "comment")) StandardTokenType.Comment else StandardTokenType.String, tokens.getStandardTokenType(0));
        }
        var worker = try WorkerRegistry.init(a);
        defer worker.deinit();
        const grammar = (try worker.loadGrammarForLanguage(io, "catalog-fixture", 1)) orelse return error.NoSupport;
        const worker_result = try grammar.tokenizeLine(io, "probe", null, 500);
        found = false;
        for (worker_result.tokens) |token| for (token.scopes) |scope| {
            if (std.mem.eql(u8, scope, expected)) found = true;
        };
        try std.testing.expect(found);
    }
}

test "textmate feature: configured line limit skips long lines and changing it resets tokens" {
    ensureTokenizer(std.testing.io, "zig");
    defer _ = setLanguageLineLimit("zig", default_limit);
    const TestModel = @import("../../../../editor/test/common/port/testSupport.zig").TestModel;
    var ctx = try TestModel.init(std.testing.allocator, "const x = 1; // hi", "zig");
    defer ctx.deinit();

    // 18 ASCII columns: at the cutoff the line is skipped, one column above
    // it tokenizes normally.
    try std.testing.expect(setLanguageLineLimit("zig", 18));
    try std.testing.expect(!setLanguageLineLimit("zig", 18));
    ctx.model.tokenization().resetTokenization();
    ctx.model.forceTokenization(1);
    var skipped = try ctx.model.tokenization().getLineTokens(1);
    defer skipped.deinit();
    try std.testing.expectEqual(@as(usize, 1), skipped.getCount());
    try std.testing.expectEqual(@as(u32, 0), @backingInt(skipped.getStandardTokenType(0)));

    try std.testing.expect(setLanguageLineLimit("zig", 19));
    ctx.model.tokenization().resetTokenization();
    ctx.model.forceTokenization(1);
    var tokens = try ctx.model.tokenization().getLineTokens(1);
    defer tokens.deinit();
    var found_comment = false;
    for (0..tokens.getCount()) |index| {
        if (tokens.getStandardTokenType(index) == .Comment) found_comment = true;
    }
    try std.testing.expect(found_comment);

    // Switching away and back uses the registry rather than model wiring.
    ctx.model.setLanguage("plaintext");
    ctx.model.forceTokenization(1);
    var plain = try ctx.model.tokenization().getLineTokens(1);
    defer plain.deinit();
    for (0..plain.getCount()) |index| try std.testing.expectEqual(.Other, plain.getStandardTokenType(index));
    ctx.model.setLanguage("zig");
    ctx.model.forceTokenization(1);
    var restored = try ctx.model.tokenization().getLineTokens(1);
    defer restored.deinit();
    found_comment = false;
    for (0..restored.getCount()) |index| {
        if (restored.getStandardTokenType(index) == .Comment) found_comment = true;
    }
    try std.testing.expect(found_comment);
}

test "textmate feature: async requestTokenizer loads off-thread and delivers via window queue" {
    const TestModel = @import("../../../../editor/test/common/port/testSupport.zig").TestModel;
    const tokenization_registry = &@import("../../../../editor/common/tokenizationRegistry.zig").TokenizationRegistry.instance;
    const io = std.testing.io;

    setGrammarCatalog(&.{});
    defer setGrammarCatalog(&.{});
    var queue = dispatch.Queue{ .io = io };
    attachAsyncLoader(io, &queue);
    defer detachAsyncLoader();

    try std.testing.expect(tokenization_registry.get("zig") == null);
    var ctx = try TestModel.init(std.testing.allocator, "const x = 1; // async", "zig");
    defer ctx.deinit();

    requestTokenizer(io, "zig");
    try std.testing.expect(hasPendingLoads());
    // Must not block the caller thread or populate synchronously before dispatch.
    try std.testing.expect(tokenization_registry.get("zig") == null);

    const deadline = time_compat.milliTimestamp(io) + 5_000;
    while (hasPendingLoads() and time_compat.milliTimestamp(io) < deadline) {
        _ = queue.dispatch(time_compat.milliTimestamp(io));
        time_compat.sleepMillis(io, 2);
    }
    try std.testing.expect(!hasPendingLoads());
    try std.testing.expect(tokenization_registry.get("zig") != null);

    ctx.model.forceTokenization(1);
    var tokens = try ctx.model.tokenization().getLineTokens(1);
    defer tokens.deinit();
    var found_comment = false;
    for (0..tokens.getCount()) |index| {
        if (tokens.getStandardTokenType(index) == .Comment) found_comment = true;
    }
    try std.testing.expect(found_comment);
}

test "textmate feature: detachAsyncLoader cancels pending grammar loads cleanly" {
    const tokenization_registry = &@import("../../../../editor/common/tokenizationRegistry.zig").TokenizationRegistry.instance;
    const io = std.testing.io;

    setGrammarCatalog(&.{});
    defer setGrammarCatalog(&.{});
    var queue = dispatch.Queue{ .io = io };
    attachAsyncLoader(io, &queue);

    requestTokenizer(io, "markdown");
    try std.testing.expect(hasPendingLoads());
    detachAsyncLoader();
    try std.testing.expect(!hasPendingLoads());
    _ = queue.dispatch(time_compat.milliTimestamp(io));
    try std.testing.expect(tokenization_registry.get("markdown") == null);
}
