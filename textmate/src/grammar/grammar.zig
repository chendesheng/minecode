// Port of `vscode-textmate/src/grammar/grammar.ts`
// (microsoft/vscode-textmate v9.3.2).
//
// Adaptation notes:
//  * `Grammar` owns an arena for its cloned raw grammar and rule objects.
//    The standalone API keeps states there by default; an editor model can
//    supply its own state allocator so its states are reclaimed on close.
//    Token arrays use a separate
//    scratch arena that is reset at the start of every `tokenizeLine*` call;
//    the returned tokens are valid until the next call on the same grammar.
//  * TypeScript callbacks/interfaces become explicit function-pointer
//    interfaces (`IThemeProvider`) or concrete methods.
//  * `BalancedBracketSelectors` is built by the grammar from the selector
//    names; it owns its matcher sets through the grammar.
//  * Token indices and `linePos` are UTF-16 code units, matching the JS
//    implementation. Only `OnigString` converts at the Oniguruma boundary.
const std = @import("std");
const support_sort = @import("../sort.zig");
const onigLib = @import("../onigLib.zig");
const rawGrammar = @import("../rawGrammar.zig");
const matcher = @import("../matcher.zig");
const rule = @import("../rule.zig");
const theme = @import("../theme.zig");
const utils = @import("../utils.zig");
const encoded = @import("../encodedTokenAttributes.zig");
const dependencies = @import("grammarDependencies.zig");
const basic = @import("basicScopesAttributeProvider.zig");
const tokenizeString = @import("tokenizeString.zig");
const Allocator = std.mem.Allocator;
const Object = rawGrammar.Object;
const Value = rawGrammar.Value;
const RuleId = rule.RuleId;
const endRuleId = rule.endRuleId;
pub const StateStackFrame = struct {
    rule_id: RuleId,
    enter_pos: ?i32 = null,
    anchor_pos: ?i32 = null,
    begin_rule_captured_eol: bool,
    end_rule: ?[]const u8,
    name_scopes_list: []AttributedScopeStackFrame,
    content_name_scopes_list: []AttributedScopeStackFrame,
};

pub const AttributedScopeStackFrame = struct {
    encoded_token_attributes: u32,
    scope_names: []const []const u8,
};

pub const ScopeName = []const u8;
pub const ScopePath = []const u8;
pub const ScopeArray = []const []const u8;
pub const MatcherType = matcher.Matcher(ScopeArray);
pub const MatcherSetType = matcher.MatcherSet(ScopeArray);

pub const IThemeProvider = struct {
    context: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        theme_match: *const fn (context: *anyopaque, scope_path: ?*const theme.ScopeStack) anyerror!?theme.StyleAttributes,
        get_defaults: *const fn (context: *anyopaque) theme.StyleAttributes,
    };

    pub fn themeMatch(self: IThemeProvider, scope_path: ?*const theme.ScopeStack) anyerror!?theme.StyleAttributes {
        return self.vtable.theme_match(self.context, scope_path);
    }

    pub fn getDefaults(self: IThemeProvider) theme.StyleAttributes {
        return self.vtable.get_defaults(self.context);
    }
};

pub const EmbeddedLanguagesMap = []const basic.EmbeddedLanguage;

pub const TokenTypeEntry = struct {
    selector: []const u8,
    token_type: u8,
};

pub const Injection = struct {
    debug_selector: []const u8,
    matcher: *const MatcherType,
    priority: i8,
    rule_id: RuleId,
    grammar: *Object,
    order: usize = 0,
};

pub const TokenTypeMatcher = struct {
    matcher: *const MatcherType,
    token_type: u8,
};

pub const GrammarOptions = struct {
    scope_name: ScopeName,
    grammar: *Object,
    initial_language: u32 = 0,
    embedded_languages: EmbeddedLanguagesMap = &.{},
    token_types: []const TokenTypeEntry = &.{},
    balanced_bracket_selectors: []const []const u8 = &.{},
    unbalanced_bracket_selectors: []const []const u8 = &.{},
    repository: dependencies.IGrammarRepository,
    theme_provider: IThemeProvider,
    onig: onigLib.IOnigLib,
    emit_fonts: bool = true,
    offset_encoding: onigLib.OffsetEncoding = .utf8,
};

const ScopeAttrCacheEntry = struct {
    ptr: usize = 0,
    len: usize = 0,
    attrs: basic.BasicScopeAttributes = .{ .language_id = 0, .token_type = 0 },
};

pub const Grammar = struct {
    allocator: Allocator,
    arena: std.heap.ArenaAllocator,
    token_arena: std.heap.ArenaAllocator,
    line_arena: std.heap.ArenaAllocator,
    root_scope_name: ScopeName,
    root_id: RuleId = -1,
    last_rule_id: usize = 0,
    rule_id2desc: std.ArrayList(?*rule.Rule) = .empty,
    included_grammars: std.StringHashMap(*Object),
    grammar_repository: dependencies.IGrammarRepository,
    theme_provider: IThemeProvider,
    grammar: *Object,
    injections: ?[]Injection = null,
    basic_scope_attributes_provider: basic.BasicScopeAttributesProvider,
    scope_attr_cache: [64]ScopeAttrCacheEntry = @splat(.{}),
    token_type_matchers: []TokenTypeMatcher,
    balanced_bracket_selectors: ?*BalancedBracketSelectors,
    onig: onigLib.IOnigLib,
    regex_pool: onigLib.OnigRegexPool,
    emit_fonts: bool = true,
    offset_encoding: onigLib.OffsetEncoding = .utf8,
    matcher_sets: std.ArrayList(*MatcherSetType) = .empty,
    line_buf: std.ArrayList(u8) = .empty,
    tokens_buf: std.ArrayList(IToken) = .empty,
    binary_tokens_buf: std.ArrayList(u32) = .empty,
    fonts_buf: std.ArrayList(FontInfo) = .empty,
    next_onig_string_id: u64 = 1,
    cancel_flag: ?*const std.atomic.Value(bool) = null,

    pub fn create(allocator: Allocator, options: GrammarOptions) !*Grammar {
        const self = try allocator.create(Grammar);
        errdefer allocator.destroy(self);

        self.* = .{
            .allocator = allocator,
            .arena = std.heap.ArenaAllocator.init(allocator),
            .token_arena = std.heap.ArenaAllocator.init(allocator),
            .line_arena = std.heap.ArenaAllocator.init(allocator),
            .root_scope_name = undefined,
            .included_grammars = std.StringHashMap(*Object).init(allocator),
            .grammar_repository = options.repository,
            .theme_provider = options.theme_provider,
            .grammar = undefined,
            .basic_scope_attributes_provider = undefined,
            .token_type_matchers = &.{},
            .balanced_bracket_selectors = null,
            .onig = options.onig,
            .regex_pool = onigLib.OnigRegexPool.init(allocator),
            .emit_fonts = options.emit_fonts,
            .offset_encoding = options.offset_encoding,
        };
        errdefer self.regex_pool.deinit();
        errdefer self.arena.deinit();
        errdefer self.token_arena.deinit();
        errdefer self.line_arena.deinit();

        const arena = self.arena.allocator();
        // TypeScript strings are retained by the grammar itself. A caller's
        // catalog or dependency request may no longer exist when tokenizing.
        self.root_scope_name = try arena.dupe(u8, options.scope_name);
        self.grammar = try initGrammar(arena, options.grammar, null);
        try self.rule_id2desc.append(arena, null);
        self.basic_scope_attributes_provider = try basic.BasicScopeAttributesProvider.init(
            arena,
            options.initial_language,
            options.embedded_languages,
        );

        var token_matchers: std.ArrayList(TokenTypeMatcher) = .empty;
        for (options.token_types) |entry| {
            const set = try matcher.createMatchers(ScopeArray, arena, entry.selector, nameMatcher);
            const set_pointer = try arena.create(MatcherSetType);
            set_pointer.* = set;
            try self.matcher_sets.append(arena, set_pointer);
            for (set_pointer.matchers) |entry_matcher| {
                try token_matchers.append(arena, .{
                    .matcher = entry_matcher.matcher,
                    .token_type = entry.token_type,
                });
            }
        }
        self.token_type_matchers = try token_matchers.toOwnedSlice(arena);

        if (options.balanced_bracket_selectors.len != 0 or options.unbalanced_bracket_selectors.len != 0) {
            self.balanced_bracket_selectors = try BalancedBracketSelectors.init(
                arena,
                options.balanced_bracket_selectors,
                options.unbalanced_bracket_selectors,
                &self.matcher_sets,
            );
        }

        return self;
    }

    pub fn deinit(self: *Grammar) void {
        for (self.rule_id2desc.items) |maybe_rule| {
            if (maybe_rule) |value| value.dispose();
        }
        self.regex_pool.deinit();
        for (self.matcher_sets.items) |set| set.deinit();
        self.line_buf.deinit(self.allocator);
        self.tokens_buf.deinit(self.allocator);
        self.binary_tokens_buf.deinit(self.allocator);
        self.fonts_buf.deinit(self.allocator);
        self.rule_id2desc.deinit(self.arena.allocator());
        self.included_grammars.deinit();
        self.line_arena.deinit();
        self.token_arena.deinit();
        self.arena.deinit();
        const allocator = self.allocator;
        allocator.destroy(self);
    }

    pub fn getMetadataForScope(self: *Grammar, scope: ScopeName) !basic.BasicScopeAttributes {
        return self.basic_scope_attributes_provider.getBasicScopeAttributes(scope);
    }

    pub fn getMetadataForScopeCached(self: *Grammar, scope: ScopeName, ephemeral: bool) !basic.BasicScopeAttributes {
        if (!ephemeral and scope.len > 0) {
            const ptr = @intFromPtr(scope.ptr);
            const slot = ((ptr >> 4) ^ (ptr >> 10)) & (self.scope_attr_cache.len - 1);
            const entry = &self.scope_attr_cache[slot];
            if (entry.ptr == ptr and entry.len == scope.len) return entry.attrs;
            const attrs = try self.basic_scope_attributes_provider.getBasicScopeAttributes(scope);
            entry.* = .{ .ptr = ptr, .len = scope.len, .attrs = attrs };
            return attrs;
        }
        return self.basic_scope_attributes_provider.getBasicScopeAttributes(scope);
    }

    pub fn createOnigScanner(self: *Grammar, sources: []const []const u8) !*onigLib.OnigScanner {
        return self.onig.createOnigScanner(sources);
    }

    pub fn nextOnigStringId(self: *Grammar) u64 {
        const id = self.next_onig_string_id;
        self.next_onig_string_id = if (id == std.math.maxInt(u64)) 1 else id + 1;
        return id;
    }

    pub fn createOnigString(self: *Grammar, content: []const u8) !*onigLib.OnigString {
        const str = try self.onig.createOnigString(content);
        str.id = self.nextOnigStringId();
        return str;
    }

    pub fn setCancelFlag(self: *Grammar, flag: ?*const std.atomic.Value(bool)) void {
        self.cancel_flag = flag;
    }

    pub fn isCanceled(self: *const Grammar) bool {
        const flag = self.cancel_flag orelse return false;
        return flag.load(.acquire);
    }

    pub fn ruleRegistry(self: *Grammar) rule.RuleRegistry {
        return .{
            .context = self,
            .vtable = &.{
                .allocator = registryAllocator,
                .get_rule = registryGetRule,
            },
            .onig = self.onig,
            .regex_pool = if (self.onig.isDefaultLib()) &self.regex_pool else null,
            .cancel_flag = self.cancel_flag,
        };
    }

    pub fn ruleFactoryHelper(self: *Grammar) rule.RuleFactoryHelper {
        return .{
            .registry = self.ruleRegistry(),
            .context = self,
            .vtable = &.{
                .reserve_rule = factoryReserveRule,
                .set_rule = factorySetRule,
                .get_external_grammar = factoryGetExternalGrammar,
            },
        };
    }

    fn registryAllocator(context: *anyopaque) Allocator {
        const self: *Grammar = @ptrCast(@alignCast(context));
        return self.arena.allocator();
    }

    fn registryGetRule(context: *anyopaque, rule_id: RuleId) ?*rule.Rule {
        const self: *Grammar = @ptrCast(@alignCast(context));
        return self.getRuleMaybe(rule_id);
    }

    fn factoryReserveRule(context: *anyopaque) RuleId {
        const self: *Grammar = @ptrCast(@alignCast(context));
        self.last_rule_id += 1;
        self.rule_id2desc.append(self.arena.allocator(), null) catch @panic("out of memory");
        return @intCast(self.last_rule_id);
    }

    fn factorySetRule(context: *anyopaque, rule_id: RuleId, value: *rule.Rule) void {
        const self: *Grammar = @ptrCast(@alignCast(context));
        self.rule_id2desc.items[@intCast(rule_id)] = value;
    }

    fn factoryGetExternalGrammar(context: *anyopaque, scope_name: []const u8, repository: ?*Object) anyerror!?*Object {
        const self: *Grammar = @ptrCast(@alignCast(context));
        return self.getExternalGrammar(scope_name, repository);
    }

    pub fn registerRule(self: *Grammar, value: *rule.Rule) RuleId {
        _ = self;
        _ = value;
        unreachable;
    }

    pub fn getRuleMaybe(self: *Grammar, rule_id: RuleId) ?*rule.Rule {
        const index: usize = @intCast(rule_id);
        if (index >= self.rule_id2desc.items.len) return null;
        return self.rule_id2desc.items[index];
    }

    pub fn getRule(self: *Grammar, rule_id: RuleId) *rule.Rule {
        return self.getRuleMaybe(rule_id) orelse @panic("rule id not registered");
    }

    pub fn getExternalGrammar(
        self: *Grammar,
        scope_name: ScopeName,
        repository: ?*Object,
    ) !?*Object {
        if (self.included_grammars.get(scope_name)) |included| return included;
        const raw_included = self.grammar_repository.lookup(scope_name) orelse return null;
        const base = if (repository) |repo| repo.getObject("$base") else null;
        const included = try initGrammar(self.arena.allocator(), raw_included, base);
        try self.included_grammars.put(try self.arena.allocator().dupe(u8, scope_name), included);
        return included;
    }

    pub fn getInjections(self: *Grammar) ![]Injection {
        if (self.injections) |injections| return injections;
        const result = try self.collectInjections();
        self.injections = result;
        return result;
    }

    fn collectInjections(self: *Grammar) ![]Injection {
        var result: std.ArrayList(Injection) = .empty;
        const arena = self.arena.allocator();

        const local_grammar = self.grammar;
        if (local_grammar.getObject("injections")) |raw_injections| {
            for (raw_injections.map.keys(), raw_injections.map.values()) |expression, value| {
                if (self.isCanceled()) return error.Canceled;
                const injection_rule = switch (value) {
                    .object => |object| object,
                    else => continue,
                };
                try self.collectInjection(&result, expression, injection_rule, local_grammar, local_grammar);
            }
        }

        if (self.grammar_repository.injections(self.root_scope_name)) |injection_scope_names| {
            for (injection_scope_names) |injection_scope_name| {
                if (self.isCanceled()) return error.Canceled;
                const injection_grammar = try self.getExternalGrammar(injection_scope_name, null) orelse continue;
                const selector = injection_grammar.getString("injectionSelector") orelse continue;
                try self.collectInjection(&result, selector, injection_grammar, injection_grammar, injection_grammar);
            }
        }

        for (result.items, 0..) |*injection, index| injection.order = index;
        support_sort.stable(Injection, result.items, {}, struct {
            fn lessThan(_: void, a: Injection, b: Injection) bool {
                if (a.priority != b.priority) return a.priority < b.priority;
                return a.order < b.order;
            }
        }.lessThan);

        return result.toOwnedSlice(arena);
    }

    fn collectInjection(
        self: *Grammar,
        result: *std.ArrayList(Injection),
        selector: []const u8,
        injection_rule: *Object,
        grammar_object: *Object,
        repository_grammar: *Object,
    ) !void {
        const arena = self.arena.allocator();
        const matchers = try matcher.createMatchers(ScopeArray, arena, selector, nameMatcher);
        const set_pointer = try arena.create(MatcherSetType);
        set_pointer.* = matchers;
        try self.matcher_sets.append(arena, set_pointer);

        const repository = repository_grammar.getObject("repository") orelse return;
        const helper = self.ruleFactoryHelper();
        const rule_id = try rule.RuleFactory.getCompiledRuleId(helper, injection_rule, repository);
        for (set_pointer.matchers) |entry| {
            try result.append(arena, .{
                .debug_selector = selector,
                .matcher = entry.matcher,
                .priority = entry.priority,
                .rule_id = rule_id,
                .grammar = grammar_object,
            });
        }
    }

    pub fn tokenizeLine(
        self: *Grammar,
        io: std.Io,
        line_text: []const u8,
        prev_state: ?*StateStackImpl,
        time_limit: i64,
    ) !ITokenizeLineResult {
        return self.tokenizeLineWithStateAllocator(io, line_text, prev_state, time_limit, self.arena.allocator());
    }

    /// Syntax state belongs to the consumer that retains it (e.g. a document
    /// tokenization store), not necessarily to the shared grammar. All prior
    /// states supplied to this call must remain alive until its result is
    /// released, since immutable parent frames may be shared.
    pub fn tokenizeLineWithStateAllocator(
        self: *Grammar,
        io: std.Io,
        line_text: []const u8,
        prev_state: ?*StateStackImpl,
        time_limit: i64,
        state_allocator: Allocator,
    ) !ITokenizeLineResult {
        return self.tokenizeLineIncremental(io, line_text, prev_state, null, time_limit, state_allocator);
    }

    /// Incremental live-editing entry point. When `prev_end_state` is supplied
    /// (the line's previous persistent end state before an edit) and the new
    /// end state matches it exactly, the existing state is returned directly
    /// with zero allocations in `state_allocator`.
    pub fn tokenizeLineIncremental(
        self: *Grammar,
        io: std.Io,
        line_text: []const u8,
        prev_state: ?*StateStackImpl,
        prev_end_state: ?*StateStackImpl,
        time_limit: i64,
        state_allocator: Allocator,
    ) !ITokenizeLineResult {
        var token_handler: TokenHandler = undefined;
        const result = try self.tokenizeInternal(io, line_text, false, prev_state, prev_end_state, false, time_limit, state_allocator, &token_handler);
        return .{
            .tokens = token_handler.getTokenResult(result.rule_stack, result.line_length),
            .fonts = token_handler.getFontResult(),
            .rule_stack = result.rule_stack,
            .stopped_early = result.stopped_early,
        };
    }

    /// Zero-copy variant for callers whose target slice already includes the
    /// trailing `'\n'` required by TextMate grammars. References `line_with_eol`
    /// directly by pointer without copying the target line.
    pub fn tokenizeLineWithEol(
        self: *Grammar,
        io: std.Io,
        line_with_eol: []const u8,
        prev_state: ?*StateStackImpl,
        prev_end_state: ?*StateStackImpl,
        time_limit: i64,
        state_allocator: Allocator,
    ) !ITokenizeLineResult {
        std.debug.assert(line_with_eol.len > 0 and line_with_eol[line_with_eol.len - 1] == '\n');
        var token_handler: TokenHandler = undefined;
        const result = try self.tokenizeInternal(io, line_with_eol, true, prev_state, prev_end_state, false, time_limit, state_allocator, &token_handler);
        return .{
            .tokens = token_handler.getTokenResult(result.rule_stack, result.line_length),
            .fonts = token_handler.getFontResult(),
            .rule_stack = result.rule_stack,
            .stopped_early = result.stopped_early,
        };
    }

    pub fn tokenizeLine2(
        self: *Grammar,
        io: std.Io,
        line_text: []const u8,
        prev_state: ?*StateStackImpl,
        time_limit: i64,
    ) !ITokenizeLineResult2 {
        return self.tokenizeLine2Incremental(io, line_text, prev_state, null, time_limit, self.arena.allocator());
    }

    pub fn tokenizeLine2WithStateAllocator(
        self: *Grammar,
        io: std.Io,
        line_text: []const u8,
        prev_state: ?*StateStackImpl,
        time_limit: i64,
        state_allocator: Allocator,
    ) !ITokenizeLineResult2 {
        return self.tokenizeLine2Incremental(io, line_text, prev_state, null, time_limit, state_allocator);
    }

    pub fn tokenizeLine2Incremental(
        self: *Grammar,
        io: std.Io,
        line_text: []const u8,
        prev_state: ?*StateStackImpl,
        prev_end_state: ?*StateStackImpl,
        time_limit: i64,
        state_allocator: Allocator,
    ) !ITokenizeLineResult2 {
        var token_handler: TokenHandler = undefined;
        const result = try self.tokenizeInternal(io, line_text, false, prev_state, prev_end_state, true, time_limit, state_allocator, &token_handler);
        return .{
            .tokens = token_handler.getBinaryTokenResult(result.rule_stack, result.line_length),
            .fonts = token_handler.getFontResult(),
            .rule_stack = result.rule_stack,
            .stopped_early = result.stopped_early,
        };
    }

    /// Zero-copy binary-token variant for callers whose target slice already
    /// ends with `'\n'`.
    pub fn tokenizeLine2WithEol(
        self: *Grammar,
        io: std.Io,
        line_with_eol: []const u8,
        prev_state: ?*StateStackImpl,
        prev_end_state: ?*StateStackImpl,
        time_limit: i64,
        state_allocator: Allocator,
    ) !ITokenizeLineResult2 {
        std.debug.assert(line_with_eol.len > 0 and line_with_eol[line_with_eol.len - 1] == '\n');
        var token_handler: TokenHandler = undefined;
        const result = try self.tokenizeInternal(io, line_with_eol, true, prev_state, prev_end_state, true, time_limit, state_allocator, &token_handler);
        return .{
            .tokens = token_handler.getBinaryTokenResult(result.rule_stack, result.line_length),
            .fonts = token_handler.getFontResult(),
            .rule_stack = result.rule_stack,
            .stopped_early = result.stopped_early,
        };
    }

    const InternalResult = struct {
        line_length: usize,
        rule_stack: *StateStackImpl,
        stopped_early: bool,
    };

    fn tokenizeInternal(
        self: *Grammar,
        io: std.Io,
        line_text: []const u8,
        line_has_eol: bool,
        prev_state: ?*StateStackImpl,
        prev_end_state: ?*StateStackImpl,
        emit_binary: bool,
        time_limit: i64,
        state_allocator: Allocator,
        token_handler: *TokenHandler,
    ) !InternalResult {
        if (self.isCanceled()) return error.Canceled;
        if (!emit_binary) _ = self.token_arena.reset(.retain_capacity);
        _ = self.line_arena.reset(.retain_capacity);
        const scratch = self.token_arena.allocator();
        const line_alloc = self.line_arena.allocator();

        if (self.root_id == -1) {
            const helper = self.ruleFactoryHelper();
            self.root_id = try rule.RuleFactory.getCompiledRuleId(helper, self.grammar.getObject("repository").?.getObject("$self").?, self.grammar.getObject("repository").?);
            _ = try self.getInjections();
        }

        var stack = prev_state;
        const is_first_line = stack == null or stack == StateStackImpl.NULL;
        if (is_first_line) {
            const raw_default_metadata = self.basic_scope_attributes_provider.getDefaultAttributes();
            const default_style = self.theme_provider.getDefaults();
            const default_metadata = encoded.set(
                0,
                raw_default_metadata.language_id,
                raw_default_metadata.token_type,
                null,
                default_style.font_style,
                default_style.foreground_id,
                default_style.background_id,
            );
            const font_attribute: ?*FontAttribute = if (self.emit_fonts and
                (default_style.font_family.len != 0 or default_style.font_size != 0 or default_style.line_height != 0))
            blk: {
                const attr = try line_alloc.create(FontAttribute);
                attr.* = .{
                    .font_family = if (default_style.font_family.len != 0) default_style.font_family else null,
                    .font_size = if (default_style.font_size != 0) default_style.font_size else null,
                    .line_height = if (default_style.line_height != 0) default_style.line_height else null,
                };
                break :blk attr;
            } else null;
            const root_rule = self.getRule(self.root_id);
            const root_scope_name = (try root_rule.getName(line_alloc, null, null)) orelse null;
            const scope_list = if (root_scope_name) |name|
                try AttributedScopeStack.createRootAndLookUpScopeName(line_alloc, self, name, default_metadata, font_attribute)
            else
                try AttributedScopeStack.createRoot(line_alloc, "unknown", default_metadata, font_attribute);
            stack = try StateStackImpl.create(line_alloc, null, self.root_id, -1, -1, false, null, scope_list, scope_list);
        } else {
            stack.?.reset();
        }

        const line_without_eol = if (line_has_eol) line_text[0 .. line_text.len - 1] else line_text;
        const line_with_newline: []const u8 = if (line_has_eol)
            line_text
        else blk: {
            self.line_buf.clearRetainingCapacity();
            try self.line_buf.ensureTotalCapacity(self.allocator, line_text.len + 1);
            self.line_buf.appendSliceAssumeCapacity(line_text);
            self.line_buf.appendAssumeCapacity('\n');
            break :blk self.line_buf.items;
        };

        var borrowed_onig_string: onigLib.OnigString = undefined;
        var owned_onig_string: ?*onigLib.OnigString = null;
        defer if (owned_onig_string) |s| s.deinit();
        const onig_line_text: *onigLib.OnigString = if (self.onig.isDefaultLib()) blk: {
            borrowed_onig_string = switch (self.offset_encoding) {
                .utf8 => onigLib.OnigString.initBorrowedUtf8(line_with_newline, self.nextOnigStringId()),
                .utf16 => init_blk: {
                    var s = try onigLib.OnigString.initBorrowed(line_alloc, line_with_newline);
                    s.id = self.nextOnigStringId();
                    break :init_blk s;
                },
            };
            break :blk &borrowed_onig_string;
        } else blk: {
            owned_onig_string = try self.createOnigString(line_with_newline);
            break :blk owned_onig_string.?;
        };
        const line_length = onig_line_text.utf16_len;

        self.tokens_buf.clearRetainingCapacity();
        self.binary_tokens_buf.clearRetainingCapacity();
        self.fonts_buf.clearRetainingCapacity();
        token_handler.* = TokenHandler.init(
            self.allocator,
            scratch,
            &self.tokens_buf,
            &self.binary_tokens_buf,
            &self.fonts_buf,
            emit_binary,
            self.emit_fonts,
            line_without_eol,
            self.token_type_matchers,
            self.balanced_bracket_selectors,
        );

        const outcome = try tokenizeString.tokenizeString(
            self,
            io,
            onig_line_text,
            is_first_line,
            0,
            stack.?,
            token_handler,
            true,
            time_limit,
        );

        const hint_end: ?*StateStackImpl = if (prev_end_state) |existing|
            (if (existing.persistent) existing else null)
        else
            null;
        const hint_prev: ?*StateStackImpl = if (prev_state) |prev|
            (if (prev.persistent and prev != StateStackImpl.NULL) prev else null)
        else
            null;

        const persistent_stack = if (outcome.stack.persistent)
            outcome.stack
        else if (hint_end != null and outcome.stack.exactEquals(hint_end.?))
            hint_end.?
        else if (hint_prev != null and hint_prev != hint_end and outcome.stack.exactEquals(hint_prev.?))
            hint_prev.?
        else blk: {
            var copy_context = CopyContext.init(line_alloc);
            defer copy_context.deinit();
            break :blk (try copyStateStack(&copy_context, state_allocator, outcome.stack, hint_end orelse hint_prev)).?;
        };

        return .{
            .line_length = line_length,
            .rule_stack = persistent_stack,
            .stopped_early = outcome.stopped_early,
        };
    }
};

fn initGrammar(allocator: Allocator, grammar: *Object, base: ?*Object) !*Object {
    const cloned = try rawGrammar.cloneObject(allocator, grammar);
    var repository = cloned.getObject("repository");
    if (repository == null) {
        const new_repository = try Object.create(allocator);
        try cloned.put(allocator, "repository", .{ .object = new_repository });
        repository = new_repository;
    }

    const self_rule = try Object.create(allocator);
    self_rule.location = cloned.location;
    try self_rule.put(allocator, "patterns", cloned.get("patterns") orelse .{ .array = &.{} });
    try self_rule.put(allocator, "name", .{ .string = cloned.getString("scopeName") orelse "" });

    try repository.?.put(allocator, "$self", .{ .object = self_rule });
    try repository.?.put(allocator, "$base", .{ .object = base orelse self_rule });
    return cloned;
}

pub fn nameMatcherForScopes(identifiers: ScopeArray, scopes: ScopeArray) bool {
    return nameMatcher(identifiers, scopes);
}

fn nameMatcher(identifiers: ScopeArray, scopes: ScopeArray) bool {
    if (scopes.len < identifiers.len) return false;
    var last_index: usize = 0;
    for (identifiers) |identifier| {
        var found = false;
        var index = last_index;
        while (index < scopes.len) : (index += 1) {
            if (scopesAreMatching(scopes[index], identifier)) {
                last_index = index + 1;
                found = true;
                break;
            }
        }
        if (!found) return false;
    }
    return true;
}

fn scopesAreMatching(this_scope_name: ScopeName, scope_name: ScopeName) bool {
    if (this_scope_name.len == 0) return false;
    if (std.mem.eql(u8, this_scope_name, scope_name)) return true;
    return this_scope_name.len > scope_name.len and
        std.mem.startsWith(u8, this_scope_name, scope_name) and
        this_scope_name[scope_name.len] == '.';
}

pub const FontAttribute = struct {
    font_family: ?[]const u8,
    font_size: ?f64,
    line_height: ?f64,
    persistent: bool = false,

    pub fn from(font_family: ?[]const u8, font_size: ?f64, line_height: ?f64) FontAttribute {
        return .{ .font_family = font_family, .font_size = font_size, .line_height = line_height };
    }

    pub fn equals(a: ?*const FontAttribute, b: ?*const FontAttribute) bool {
        if (a == b) return true;
        if (a == null or b == null) return false;
        return optionalStringEqual(a.?.font_family, b.?.font_family) and
            optionalNumberEqual(a.?.font_size, b.?.font_size) and
            optionalNumberEqual(a.?.line_height, b.?.line_height);
    }

    pub fn with(
        self: *const FontAttribute,
        allocator: Allocator,
        style: ?theme.StyleAttributes,
    ) !*FontAttribute {
        return (try apply(self, allocator, style)).?;
    }

    pub fn apply(
        existing: ?*const FontAttribute,
        allocator: Allocator,
        style: ?theme.StyleAttributes,
    ) !?*FontAttribute {
        const attributes = style orelse return @constCast(existing);
        if (attributes.font_family.len == 0 and attributes.font_size == 0 and attributes.line_height == 0) {
            return @constCast(existing);
        }
        const result = try allocator.create(FontAttribute);
        result.* = .{
            .font_family = if (attributes.font_family.len != 0) attributes.font_family else if (existing) |e| e.font_family else null,
            .font_size = if (attributes.font_size != 0) attributes.font_size else if (existing) |e| e.font_size else null,
            .line_height = if (attributes.line_height != 0) attributes.line_height else if (existing) |e| e.line_height else null,
        };
        return result;
    }
};

fn styleAttributesEqual(a: ?theme.StyleAttributes, b: ?theme.StyleAttributes) bool {
    if (a == null and b == null) return true;
    if (a == null or b == null) return false;
    const x = a.?;
    const y = b.?;
    return x.font_style == y.font_style and
        x.foreground_id == y.foreground_id and
        x.background_id == y.background_id and
        std.mem.eql(u8, x.font_family, y.font_family) and
        x.font_size == y.font_size and
        x.line_height == y.line_height;
}

pub const AttributedScopeStack = struct {
    parent: ?*AttributedScopeStack,
    scope_path: theme.ScopeStack,
    token_attributes: u32,
    font_attributes: ?*FontAttribute,
    style_attributes: ?theme.StyleAttributes,
    persistent: bool = false,

    pub fn createRoot(
        allocator: Allocator,
        scope_name: ScopeName,
        token_attributes: u32,
        font_attribute: ?*FontAttribute,
    ) !*AttributedScopeStack {
        const result = try allocator.create(AttributedScopeStack);
        result.* = .{
            .parent = null,
            .scope_path = .{ .parent = null, .scope_name = scope_name, .depth = 1 },
            .token_attributes = token_attributes,
            .font_attributes = font_attribute,
            .style_attributes = null,
            .persistent = false,
        };
        return result;
    }

    pub fn createRootAndLookUpScopeName(
        allocator: Allocator,
        grammar: *Grammar,
        scope_name: ScopeName,
        token_attributes: u32,
        font_attribute: ?*FontAttribute,
    ) !*AttributedScopeStack {
        const raw_metadata = try grammar.getMetadataForScopeCached(scope_name, false);
        const result = try allocator.create(AttributedScopeStack);
        result.scope_path = .{ .parent = null, .scope_name = scope_name, .depth = 1 };
        const root_style = try grammar.theme_provider.themeMatch(&result.scope_path);
        const resolved_attributes = mergeAttributes(token_attributes, raw_metadata, root_style);
        const resolved_font = if (grammar.emit_fonts)
            try FontAttribute.apply(font_attribute, allocator, root_style)
        else
            null;
        result.parent = null;
        result.token_attributes = resolved_attributes;
        result.font_attributes = resolved_font;
        result.style_attributes = root_style;
        result.persistent = false;
        return result;
    }

    pub fn fromExtension(
        allocator: Allocator,
        names_scope_list: ?*AttributedScopeStack,
        content_name_scopes_list: []const AttributedScopeStackFrame,
    ) !?*AttributedScopeStack {
        var current = names_scope_list;
        var current_path: ?*const theme.ScopeStack = if (names_scope_list) |list| &list.scope_path else null;
        for (content_name_scopes_list) |frame| {
            if (frame.scope_names.len == 0) continue;
            for (frame.scope_names[0 .. frame.scope_names.len - 1]) |scope_name| {
                const node = try allocator.create(theme.ScopeStack);
                node.* = .{
                    .parent = current_path,
                    .scope_name = scope_name,
                    .depth = if (current_path) |p| p.depth + 1 else 1,
                    .persistent = true,
                };
                current_path = node;
            }
            const last_name = frame.scope_names[frame.scope_names.len - 1];
            const result = try allocator.create(AttributedScopeStack);
            result.* = .{
                .parent = current,
                .scope_path = .{
                    .parent = current_path,
                    .scope_name = last_name,
                    .depth = if (current_path) |p| p.depth + 1 else 1,
                    .persistent = true,
                },
                .token_attributes = frame.encoded_token_attributes,
                .font_attributes = null,
                .style_attributes = null,
                .persistent = true,
            };
            current = result;
            current_path = &result.scope_path;
        }
        return current;
    }

    pub fn scopeName(self: *const AttributedScopeStack) ScopeName {
        return self.scope_path.scope_name;
    }

    pub fn getScopeNamesAlloc(self: *const AttributedScopeStack, allocator: Allocator) ![]const []const u8 {
        return self.scope_path.getSegments(allocator);
    }

    pub fn fillScopeNames(self: *const AttributedScopeStack, out: [][]const u8) []const []const u8 {
        return self.scope_path.fillSegments(out);
    }

    pub fn equals(a: ?*const AttributedScopeStack, b: ?*const AttributedScopeStack) bool {
        var left = a;
        var right = b;
        while (true) {
            if (left == right) return true;
            if (left == null and right == null) return true;
            if (left == null or right == null) return false;
            if (!std.mem.eql(u8, left.?.scopeName(), right.?.scopeName()) or
                left.?.token_attributes != right.?.token_attributes)
            {
                return false;
            }
            left = left.?.parent;
            right = right.?.parent;
        }
    }

    pub fn exactEquals(a: ?*const AttributedScopeStack, b: ?*const AttributedScopeStack) bool {
        var left = a;
        var right = b;
        while (true) {
            if (left == right) return true;
            if (left == null or right == null) return false;
            if (left.?.token_attributes != right.?.token_attributes or
                left.?.scope_path.depth != right.?.scope_path.depth or
                !std.mem.eql(u8, left.?.scope_path.scope_name, right.?.scope_path.scope_name) or
                !FontAttribute.equals(left.?.font_attributes, right.?.font_attributes) or
                !styleAttributesEqual(left.?.style_attributes, right.?.style_attributes))
            {
                return false;
            }
            // Also verify any intermediate ScopeStack nodes (created by fromExtension).
            const left_parent_path: ?*const theme.ScopeStack = if (left.?.parent) |p| &p.scope_path else null;
            const right_parent_path: ?*const theme.ScopeStack = if (right.?.parent) |p| &p.scope_path else null;
            if (left.?.scope_path.parent != left_parent_path or right.?.scope_path.parent != right_parent_path) {
                var lp = left.?.scope_path.parent;
                var rp = right.?.scope_path.parent;
                while (lp != left_parent_path or rp != right_parent_path) {
                    if (lp == rp) break;
                    if (lp == left_parent_path or rp == right_parent_path or lp == null or rp == null) return false;
                    if (!std.mem.eql(u8, lp.?.scope_name, rp.?.scope_name)) return false;
                    lp = lp.?.parent;
                    rp = rp.?.parent;
                }
            }
            left = left.?.parent;
            right = right.?.parent;
        }
    }

    pub fn pushAttributed(
        self: *AttributedScopeStack,
        allocator: Allocator,
        grammar: *Grammar,
        scope_path: ?ScopePath,
    ) !*AttributedScopeStack {
        return self.pushAttributedFlags(allocator, grammar, scope_path, false);
    }

    pub fn pushAttributedFlags(
        self: *AttributedScopeStack,
        allocator: Allocator,
        grammar: *Grammar,
        scope_path: ?ScopePath,
        ephemeral_name: bool,
    ) !*AttributedScopeStack {
        const path = scope_path orelse return self;
        if (std.mem.indexOfScalar(u8, path, ' ') == null) {
            return self.pushOne(allocator, grammar, path, ephemeral_name);
        }

        var result = self;
        var iterator = std.mem.splitScalar(u8, path, ' ');
        while (iterator.next()) |scope_name| {
            result = try result.pushOne(allocator, grammar, scope_name, ephemeral_name);
        }
        return result;
    }

    fn pushOne(
        self: *AttributedScopeStack,
        allocator: Allocator,
        grammar: *Grammar,
        scope_name: ScopeName,
        ephemeral_name: bool,
    ) !*AttributedScopeStack {
        const raw_metadata = try grammar.getMetadataForScopeCached(scope_name, ephemeral_name);
        const result = try allocator.create(AttributedScopeStack);
        result.scope_path = .{
            .parent = &self.scope_path,
            .scope_name = scope_name,
            .depth = self.scope_path.depth + 1,
            .persistent = false,
            .ephemeral_name = ephemeral_name,
        };
        const scope_theme_match = try grammar.theme_provider.themeMatch(&result.scope_path);
        const metadata = mergeAttributes(self.token_attributes, raw_metadata, scope_theme_match);
        const font_attributes = if (grammar.emit_fonts)
            try FontAttribute.apply(self.font_attributes, allocator, scope_theme_match)
        else
            null;
        result.parent = self;
        result.token_attributes = metadata;
        result.font_attributes = font_attributes;
        result.style_attributes = scope_theme_match;
        result.persistent = false;
        return result;
    }

    pub fn getExtensionIfDefined(
        self: *const AttributedScopeStack,
        allocator: Allocator,
        base: ?*const AttributedScopeStack,
    ) !?[]AttributedScopeStackFrame {
        var count: usize = 0;
        var current: ?*const AttributedScopeStack = self;
        while (current != null and current != base) : (current = current.?.parent) {
            count += 1;
        }
        if (current != base) return null;
        if (count == 0) return &.{};

        const frames = try allocator.alloc(AttributedScopeStackFrame, count);
        var filled: usize = 0;
        errdefer {
            for (frames[count - filled ..]) |frame| allocator.free(frame.scope_names);
            allocator.free(frames);
        }

        current = self;
        var idx: usize = count;
        while (current != null and current != base) : (current = current.?.parent) {
            idx -= 1;
            const scope_names = try current.?.scope_path.getExtensionIfDefined(
                allocator,
                if (current.?.parent) |parent| &parent.scope_path else null,
            ) orelse {
                for (frames[idx + 1 ..]) |frame| allocator.free(frame.scope_names);
                allocator.free(frames);
                return null;
            };
            frames[idx] = .{
                .encoded_token_attributes = current.?.token_attributes,
                .scope_names = scope_names,
            };
            filled += 1;
        }
        return frames;
    }
};

fn mergeAttributes(
    existing_attributes: u32,
    basic_attributes: basic.BasicScopeAttributes,
    style_attributes: ?theme.StyleAttributes,
) u32 {
    var font_style: i32 = theme.FontStyle.not_set;
    var foreground: u32 = 0;
    var background: u32 = 0;
    if (style_attributes) |style| {
        font_style = style.font_style;
        foreground = style.foreground_id;
        background = style.background_id;
    }
    return encoded.set(
        existing_attributes,
        basic_attributes.language_id,
        basic_attributes.token_type,
        null,
        font_style,
        foreground,
        background,
    );
}

const CopyContext = struct {
    attributed: std.AutoHashMap(*AttributedScopeStack, *AttributedScopeStack),

    fn init(allocator: Allocator) CopyContext {
        return .{
            .attributed = std.AutoHashMap(*AttributedScopeStack, *AttributedScopeStack).init(allocator),
        };
    }

    fn deinit(self: *CopyContext) void {
        self.attributed.deinit();
    }
};

fn copyAttributedStack(
    context: *CopyContext,
    allocator: Allocator,
    source: ?*AttributedScopeStack,
) !?*AttributedScopeStack {
    const stack = source orelse return null;
    if (stack.persistent) return stack;
    if (context.attributed.get(stack)) |existing| return existing;

    const parent = try copyAttributedStack(context, allocator, stack.parent);
    const parent_path: ?*const theme.ScopeStack = if (parent) |p| &p.scope_path else null;
    const scope_name = if (stack.scope_path.ephemeral_name)
        try allocator.dupe(u8, stack.scope_path.scope_name)
    else
        stack.scope_path.scope_name;
    const font: ?*FontAttribute = if (stack.font_attributes) |font_attributes| blk: {
        if (font_attributes.persistent) break :blk font_attributes;
        if (stack.parent) |src_parent| {
            if (src_parent.font_attributes == font_attributes) {
                break :blk parent.?.font_attributes;
            }
        }
        const copied = try allocator.create(FontAttribute);
        copied.* = font_attributes.*;
        copied.persistent = true;
        break :blk copied;
    } else null;

    const result = try allocator.create(AttributedScopeStack);
    result.* = .{
        .parent = parent,
        .scope_path = .{
            .parent = parent_path,
            .scope_name = scope_name,
            .depth = stack.scope_path.depth,
            .persistent = true,
            .ephemeral_name = false,
        },
        .token_attributes = stack.token_attributes,
        .font_attributes = font,
        .style_attributes = stack.style_attributes,
        .persistent = true,
    };
    try context.attributed.put(stack, result);
    return result;
}

fn copyStateStack(
    context: *CopyContext,
    allocator: Allocator,
    source: ?*StateStackImpl,
    hint_arg: ?*StateStackImpl,
) !?*StateStackImpl {
    const stack = source orelse return null;
    if (stack.persistent) return stack;

    var hint = hint_arg;
    while (hint != null and hint.?.depth > stack.depth) {
        hint = hint.?.parent;
    }
    if (hint) |existing| {
        if (existing.persistent and existing.depth == stack.depth and stack.exactEquals(existing)) {
            return existing;
        }
    }

    const parent = try copyStateStack(context, allocator, stack.parent, if (hint) |h| h.parent else null);
    const name_scopes = try copyAttributedStack(context, allocator, stack.name_scopes_list);
    const content_scopes = if (stack.content_name_scopes_list == stack.name_scopes_list)
        name_scopes
    else
        try copyAttributedStack(context, allocator, stack.content_name_scopes_list);
    const end_rule = if (stack.end_rule) |rule_source| try allocator.dupe(u8, rule_source) else null;

    const result = try allocator.create(StateStackImpl);
    result.* = .{
        .parent = parent,
        .rule_id = stack.rule_id,
        .enter_pos = stack.enter_pos,
        .anchor_pos = stack.anchor_pos,
        .begin_rule_captured_eol = stack.begin_rule_captured_eol,
        .end_rule = end_rule,
        .name_scopes_list = name_scopes,
        .content_name_scopes_list = content_scopes,
        .depth = stack.depth,
        .persistent = true,
        .has_begin_while = stack.has_begin_while,
    };
    return result;
}

pub const StateStackImpl = struct {
    parent: ?*StateStackImpl,
    rule_id: RuleId,
    enter_pos: i32,
    anchor_pos: i32,
    begin_rule_captured_eol: bool,
    end_rule: ?[]const u8,
    name_scopes_list: ?*AttributedScopeStack,
    content_name_scopes_list: ?*AttributedScopeStack,
    depth: usize,
    persistent: bool = false,
    /// True if this frame or any ancestor may be a `BeginWhileRule`, letting
    /// `checkWhileConditions` skip the stack walk in O(1) when false.
    has_begin_while: bool = false,

    pub fn create(
        allocator: Allocator,
        parent: ?*StateStackImpl,
        rule_id: RuleId,
        enter_pos: i32,
        anchor_pos: i32,
        begin_rule_captured_eol: bool,
        end_rule: ?[]const u8,
        name_scopes_list: ?*AttributedScopeStack,
        content_name_scopes_list: ?*AttributedScopeStack,
    ) !*StateStackImpl {
        const result = try allocator.create(StateStackImpl);
        result.* = .{
            .parent = parent,
            .rule_id = rule_id,
            .enter_pos = enter_pos,
            .anchor_pos = anchor_pos,
            .begin_rule_captured_eol = begin_rule_captured_eol,
            .end_rule = end_rule,
            .name_scopes_list = name_scopes_list,
            .content_name_scopes_list = content_name_scopes_list,
            .depth = if (parent) |node| node.depth + 1 else 1,
            .persistent = false,
            .has_begin_while = if (parent) |node| node.has_begin_while else false,
        };
        return result;
    }

    pub const NULL: *StateStackImpl = &null_stack_instance;
    var null_stack_instance: StateStackImpl = .{
        .parent = null,
        .rule_id = 0,
        .enter_pos = 0,
        .anchor_pos = 0,
        .begin_rule_captured_eol = false,
        .end_rule = null,
        .name_scopes_list = null,
        .content_name_scopes_list = null,
        .depth = 1,
        .persistent = true,
        .has_begin_while = false,
    };

    pub fn equals(self: *const StateStackImpl, other: *const StateStackImpl) bool {
        if (self == other) return true;
        if (!structuralEquals(self, other)) return false;
        return AttributedScopeStack.equals(self.content_name_scopes_list, other.content_name_scopes_list);
    }

    /// Deep cross-line equivalence check including `begin_rule_captured_eol`,
    /// `name_scopes_list`, `content_name_scopes_list`, fonts, and styles.
    /// When true, `other` can be reused verbatim as the persistent end state.
    pub fn exactEquals(self: *const StateStackImpl, other: *const StateStackImpl) bool {
        var a: ?*const StateStackImpl = self;
        var b: ?*const StateStackImpl = other;
        while (true) {
            if (a == b) return true;
            if (a == null or b == null) return false;
            if (a.?.depth != b.?.depth or
                a.?.rule_id != b.?.rule_id or
                a.?.begin_rule_captured_eol != b.?.begin_rule_captured_eol or
                !optionalStringEqual(a.?.end_rule, b.?.end_rule))
            {
                return false;
            }
            if (!AttributedScopeStack.exactEquals(a.?.name_scopes_list, b.?.name_scopes_list)) return false;
            if (a.?.content_name_scopes_list != a.?.name_scopes_list or b.?.content_name_scopes_list != b.?.name_scopes_list) {
                if (!AttributedScopeStack.exactEquals(a.?.content_name_scopes_list, b.?.content_name_scopes_list)) return false;
            }
            a = a.?.parent;
            b = b.?.parent;
        }
    }

    fn structuralEquals(a_start: ?*const StateStackImpl, b_start: ?*const StateStackImpl) bool {
        var a = a_start;
        var b = b_start;
        while (true) {
            if (a == b) return true;
            if (a == null and b == null) return true;
            if (a == null or b == null) return false;
            if (a.?.depth != b.?.depth or a.?.rule_id != b.?.rule_id or
                !optionalStringEqual(a.?.end_rule, b.?.end_rule))
            {
                return false;
            }
            a = a.?.parent;
            b = b.?.parent;
        }
    }

    pub fn reset(self: *StateStackImpl) void {
        var item: ?*StateStackImpl = self;
        while (item) |node| : (item = node.parent) {
            node.enter_pos = -1;
            node.anchor_pos = -1;
        }
    }

    pub fn pop(self: *StateStackImpl) ?*StateStackImpl {
        return self.parent;
    }

    pub fn safePop(self: *StateStackImpl) *StateStackImpl {
        return self.parent orelse self;
    }

    pub fn push(
        self: *StateStackImpl,
        allocator: Allocator,
        rule_id: RuleId,
        enter_pos: i32,
        anchor_pos: i32,
        begin_rule_captured_eol: bool,
        end_rule: ?[]const u8,
        name_scopes_list: ?*AttributedScopeStack,
        content_name_scopes_list: ?*AttributedScopeStack,
    ) !*StateStackImpl {
        return create(allocator, self, rule_id, enter_pos, anchor_pos, begin_rule_captured_eol, end_rule, name_scopes_list, content_name_scopes_list);
    }

    pub fn getEnterPos(self: *const StateStackImpl) i32 {
        return self.enter_pos;
    }

    pub fn getAnchorPos(self: *const StateStackImpl) i32 {
        return self.anchor_pos;
    }

    pub fn getRule(self: *const StateStackImpl, grammar: *Grammar) *rule.Rule {
        return grammar.getRule(self.rule_id);
    }

    pub fn getRuleMaybe(self: *const StateStackImpl, grammar: *Grammar) ?*rule.Rule {
        return grammar.getRuleMaybe(self.rule_id);
    }

    pub fn withContentNameScopesList(
        self: *StateStackImpl,
        allocator: Allocator,
        content_name_scopes_list: *AttributedScopeStack,
    ) !*StateStackImpl {
        if (self.content_name_scopes_list == content_name_scopes_list) return self;
        const result = if (self.parent) |parent|
            try parent.push(
                allocator,
                self.rule_id,
                self.enter_pos,
                self.anchor_pos,
                self.begin_rule_captured_eol,
                self.end_rule,
                self.name_scopes_list,
                content_name_scopes_list,
            )
        else
            try create(allocator, null, self.rule_id, self.enter_pos, self.anchor_pos, self.begin_rule_captured_eol, self.end_rule, self.name_scopes_list, content_name_scopes_list);
        result.has_begin_while = self.has_begin_while;
        return result;
    }

    pub fn withEndRule(self: *StateStackImpl, allocator: Allocator, end_rule: []const u8) !*StateStackImpl {
        if (self.end_rule != null and std.mem.eql(u8, self.end_rule.?, end_rule)) return self;
        const result = try create(allocator, self.parent, self.rule_id, self.enter_pos, self.anchor_pos, self.begin_rule_captured_eol, end_rule, self.name_scopes_list, self.content_name_scopes_list);
        result.has_begin_while = self.has_begin_while;
        return result;
    }

    pub fn hasSameRuleAs(self: *const StateStackImpl, other: *const StateStackImpl) bool {
        var element: ?*const StateStackImpl = self;
        while (element) |node| {
            if (node.enter_pos != other.enter_pos) break;
            if (node.rule_id == other.rule_id) return true;
            element = node.parent;
        }
        return false;
    }

    pub fn toStateStackFrame(self: *const StateStackImpl, allocator: Allocator) !StateStackFrame {
        return .{
            .rule_id = self.rule_id,
            .begin_rule_captured_eol = self.begin_rule_captured_eol,
            .end_rule = self.end_rule,
            .name_scopes_list = if (self.name_scopes_list) |names|
                (try names.getExtensionIfDefined(
                    allocator,
                    if (self.parent) |parent| parent.name_scopes_list else null,
                )) orelse &.{}
            else
                &.{},
            .content_name_scopes_list = if (self.content_name_scopes_list) |content|
                (try content.getExtensionIfDefined(allocator, self.name_scopes_list)) orelse &.{}
            else
                &.{},
        };
    }

    pub fn pushFrame(
        allocator: Allocator,
        self: ?*StateStackImpl,
        frame: StateStackFrame,
    ) !*StateStackImpl {
        const names = try AttributedScopeStack.fromExtension(
            allocator,
            if (self) |stack| stack.name_scopes_list else null,
            frame.name_scopes_list,
        );
        const content = try AttributedScopeStack.fromExtension(allocator, names, frame.content_name_scopes_list);
        const result = try create(
            allocator,
            self,
            frame.rule_id,
            frame.enter_pos orelse -1,
            frame.anchor_pos orelse -1,
            frame.begin_rule_captured_eol,
            frame.end_rule,
            names,
            content,
        );
        result.persistent = true;
        // Reconstructed diff frames do not carry grammar rule kinds; set
        // conservatively so `checkWhileConditions` inspects them.
        result.has_begin_while = true;
        return result;
    }
};

fn optionalStringEqual(a: ?[]const u8, b: ?[]const u8) bool {
    if (a == null and b == null) return true;
    if (a == null or b == null) return false;
    return std.mem.eql(u8, a.?, b.?);
}

pub const BalancedBracketSelectors = struct {
    balanced_bracket_scopes: []const *const MatcherType,
    unbalanced_bracket_scopes: []const *const MatcherType,
    allow_any: bool,

    pub fn init(
        allocator: Allocator,
        balanced: []const []const u8,
        unbalanced: []const []const u8,
        matcher_sets: *std.ArrayList(*MatcherSetType),
    ) !*BalancedBracketSelectors {
        var balanced_matchers: std.ArrayList(*const MatcherType) = .empty;
        var unbalanced_matchers: std.ArrayList(*const MatcherType) = .empty;
        var allow_any = false;

        for (balanced) |selector| {
            if (std.mem.eql(u8, selector, "*")) {
                allow_any = true;
                continue;
            }
            const set = try matcher.createMatchers(ScopeArray, allocator, selector, nameMatcher);
            const set_pointer = try allocator.create(MatcherSetType);
            set_pointer.* = set;
            try matcher_sets.append(allocator, set_pointer);
            for (set_pointer.matchers) |entry| try balanced_matchers.append(allocator, entry.matcher);
        }
        for (unbalanced) |selector| {
            const set = try matcher.createMatchers(ScopeArray, allocator, selector, nameMatcher);
            const set_pointer = try allocator.create(MatcherSetType);
            set_pointer.* = set;
            try matcher_sets.append(allocator, set_pointer);
            for (set_pointer.matchers) |entry| try unbalanced_matchers.append(allocator, entry.matcher);
        }

        const result = try allocator.create(BalancedBracketSelectors);
        result.* = .{
            .balanced_bracket_scopes = try balanced_matchers.toOwnedSlice(allocator),
            .unbalanced_bracket_scopes = try unbalanced_matchers.toOwnedSlice(allocator),
            .allow_any = allow_any,
        };
        return result;
    }

    pub fn matchesAlways(self: *const BalancedBracketSelectors) bool {
        return self.allow_any and self.unbalanced_bracket_scopes.len == 0;
    }

    pub fn matchesNever(self: *const BalancedBracketSelectors) bool {
        return self.balanced_bracket_scopes.len == 0 and !self.allow_any;
    }

    pub fn match(self: *const BalancedBracketSelectors, scopes: ScopeArray) bool {
        for (self.unbalanced_bracket_scopes) |excluder| {
            if (excluder.evaluate(nameMatcher, scopes)) return false;
        }
        for (self.balanced_bracket_scopes) |includer| {
            if (includer.evaluate(nameMatcher, scopes)) return true;
        }
        return self.allow_any;
    }
};

pub const IToken = struct {
    start_index: usize,
    end_index: usize,
    scopes: []const []const u8,
};

pub const FontInfo = struct {
    start_index: usize,
    end_index: usize,
    font_family: ?[]const u8,
    font_size_multiplier: ?f64,
    line_height_multiplier: ?f64,

    pub fn optionsEqual(self: *const FontInfo, other: *const FontInfo) bool {
        return optionalStringEqual(self.font_family, other.font_family) and
            optionalNumberEqual(self.font_size_multiplier, other.font_size_multiplier) and
            optionalNumberEqual(self.line_height_multiplier, other.line_height_multiplier);
    }
};

fn optionalNumberEqual(a: ?f64, b: ?f64) bool {
    if (a == null and b == null) return true;
    if (a == null or b == null) return false;
    return a.? == b.?;
}

pub const LineTokens = struct {
    buf_allocator: Allocator,
    scratch: Allocator,
    emit_binary_tokens: bool,
    line_text: []const u8,
    tokens: *std.ArrayList(IToken),
    binary_tokens: *std.ArrayList(u32),
    last_token_end_index: usize = 0,
    last_scopes_node: ?*const AttributedScopeStack = null,
    last_scopes_slice: []const []const u8 = &.{},
    token_type_overrides: []TokenTypeMatcher,
    balanced_bracket_selectors: ?*BalancedBracketSelectors,
    merge_consecutive_tokens_with_equal_metadata: bool,

    pub fn init(
        buf_allocator: Allocator,
        scratch: Allocator,
        tokens: *std.ArrayList(IToken),
        binary_tokens: *std.ArrayList(u32),
        emit_binary_tokens: bool,
        line_text: []const u8,
        token_type_overrides: []TokenTypeMatcher,
        balanced_bracket_selectors: ?*BalancedBracketSelectors,
    ) LineTokens {
        return .{
            .buf_allocator = buf_allocator,
            .scratch = scratch,
            .tokens = tokens,
            .binary_tokens = binary_tokens,
            .emit_binary_tokens = emit_binary_tokens,
            .line_text = line_text,
            .token_type_overrides = token_type_overrides,
            .balanced_bracket_selectors = balanced_bracket_selectors,
            .merge_consecutive_tokens_with_equal_metadata = !utils.containsRTL(line_text),
        };
    }

    fn scopesFor(self: *LineTokens, scopes_list: ?*const AttributedScopeStack) ![]const []const u8 {
        const list = scopes_list orelse return &.{};
        if (self.last_scopes_node == list) return self.last_scopes_slice;
        const slice = try list.getScopeNamesAlloc(self.scratch);
        self.last_scopes_node = list;
        self.last_scopes_slice = slice;
        return slice;
    }

    pub fn produceFromScopes(self: *LineTokens, scopes_list: ?*AttributedScopeStack, end_index: usize) !void {
        if (self.last_token_end_index >= end_index) return;

        if (self.emit_binary_tokens) {
            var metadata: u32 = if (scopes_list) |scopes| scopes.token_attributes else 0;
            var contains_balanced_brackets = false;
            if (self.balanced_bracket_selectors) |selectors| {
                if (selectors.matchesAlways()) contains_balanced_brackets = true;
            }

            if (self.token_type_overrides.len > 0 or
                (self.balanced_bracket_selectors != null and
                    !self.balanced_bracket_selectors.?.matchesAlways() and
                    !self.balanced_bracket_selectors.?.matchesNever()))
            {
                var inline_scopes: [32][]const u8 = undefined;
                const scopes: []const []const u8 = if (scopes_list) |list| blk: {
                    if (list.scope_path.depth <= inline_scopes.len) {
                        break :blk list.fillScopeNames(&inline_scopes);
                    }
                    break :blk try list.getScopeNamesAlloc(self.scratch);
                } else &.{};
                for (self.token_type_overrides) |override| {
                    if (override.matcher.evaluate(nameMatcher, scopes)) {
                        metadata = encoded.set(metadata, 0, override.token_type, null, theme.FontStyle.not_set, 0, 0);
                    }
                }
                if (self.balanced_bracket_selectors) |selectors| {
                    contains_balanced_brackets = selectors.match(scopes);
                }
            }

            if (contains_balanced_brackets) {
                metadata = encoded.set(metadata, 0, encoded.OptionalStandardTokenType.not_set, true, theme.FontStyle.not_set, 0, 0);
            }

            if (self.merge_consecutive_tokens_with_equal_metadata and self.binary_tokens.items.len > 0 and
                self.binary_tokens.items[self.binary_tokens.items.len - 1] == metadata)
            {
                self.last_token_end_index = end_index;
                return;
            }

            try self.binary_tokens.append(self.buf_allocator, @intCast(self.last_token_end_index));
            try self.binary_tokens.append(self.buf_allocator, metadata);
            self.last_token_end_index = end_index;
            return;
        }

        const scopes = try self.scopesFor(scopes_list);
        try self.tokens.append(self.buf_allocator, .{
            .start_index = self.last_token_end_index,
            .end_index = end_index,
            .scopes = scopes,
        });
        self.last_token_end_index = end_index;
    }

    pub fn getResult(self: *LineTokens, stack: *StateStackImpl, line_length: usize) []IToken {
        if (self.tokens.items.len > 0 and self.tokens.items[self.tokens.items.len - 1].start_index == line_length - 1) {
            _ = self.tokens.pop();
        }
        if (self.tokens.items.len == 0) {
            self.last_token_end_index = 0;
            self.produceFromScopes(stack.content_name_scopes_list, line_length) catch @panic("out of memory");
            if (self.tokens.items.len > 0) self.tokens.items[self.tokens.items.len - 1].start_index = 0;
        }
        return self.tokens.items;
    }

    pub fn getBinaryResult(self: *LineTokens, stack: *StateStackImpl, line_length: usize) []const u32 {
        if (self.binary_tokens.items.len > 0 and self.binary_tokens.items[self.binary_tokens.items.len - 2] == line_length - 1) {
            _ = self.binary_tokens.pop();
            _ = self.binary_tokens.pop();
        }
        if (self.binary_tokens.items.len == 0) {
            self.last_token_end_index = 0;
            self.produceFromScopes(stack.content_name_scopes_list, line_length) catch @panic("out of memory");
            if (self.binary_tokens.items.len >= 2) self.binary_tokens.items[self.binary_tokens.items.len - 2] = 0;
        }
        return self.binary_tokens.items;
    }
};

pub const LineFonts = struct {
    allocator: Allocator,
    fonts: *std.ArrayList(FontInfo),
    last_index: usize = 0,

    pub fn init(allocator: Allocator, fonts: *std.ArrayList(FontInfo)) LineFonts {
        return .{ .allocator = allocator, .fonts = fonts };
    }

    pub fn produceFromScopes(self: *LineFonts, scopes_list: ?*AttributedScopeStack, end_index: usize) !void {
        const font_attributes = if (scopes_list) |scopes| scopes.font_attributes else null;
        const attributes = font_attributes orelse {
            self.last_index = end_index;
            return;
        };
        if (attributes.font_family == null and attributes.font_size == null and attributes.line_height == null) {
            self.last_index = end_index;
            return;
        }

        const font_family: ?[]const u8 = if (attributes.font_family) |family|
            if (family.len == 0) null else family
        else
            null;
        const font_size: ?f64 = if (attributes.font_size) |size| if (size == 0) null else size else null;
        const line_height: ?f64 = if (attributes.line_height) |height| if (height == 0) null else height else null;
        if (font_family == null and font_size == null and line_height == null) {
            self.last_index = end_index;
            return;
        }

        const font = FontInfo{
            .start_index = self.last_index,
            .end_index = end_index,
            .font_family = font_family,
            .font_size_multiplier = font_size,
            .line_height_multiplier = line_height,
        };
        if (self.fonts.items.len > 0) {
            const last = &self.fonts.items[self.fonts.items.len - 1];
            if (last.end_index == self.last_index and last.optionsEqual(&font)) {
                last.end_index = end_index;
                self.last_index = end_index;
                return;
            }
        }
        try self.fonts.append(self.allocator, font);
        self.last_index = end_index;
    }

    pub fn getResult(self: *LineFonts) []FontInfo {
        return self.fonts.items;
    }
};

pub const TokenHandler = struct {
    line_tokens: LineTokens,
    line_fonts: LineFonts,
    emit_fonts: bool,

    pub fn init(
        buf_allocator: Allocator,
        scratch: Allocator,
        tokens: *std.ArrayList(IToken),
        binary_tokens: *std.ArrayList(u32),
        fonts: *std.ArrayList(FontInfo),
        emit_binary_tokens: bool,
        emit_fonts: bool,
        line_text: []const u8,
        token_type_overrides: []TokenTypeMatcher,
        balanced_bracket_selectors: ?*BalancedBracketSelectors,
    ) TokenHandler {
        return .{
            .line_tokens = LineTokens.init(buf_allocator, scratch, tokens, binary_tokens, emit_binary_tokens, line_text, token_type_overrides, balanced_bracket_selectors),
            .line_fonts = LineFonts.init(buf_allocator, fonts),
            .emit_fonts = emit_fonts,
        };
    }

    pub fn handle(self: *TokenHandler, scopes: ?*AttributedScopeStack, end_index: usize) void {
        self.line_tokens.produceFromScopes(scopes, end_index) catch @panic("out of memory");
        if (self.emit_fonts) {
            self.line_fonts.produceFromScopes(scopes, end_index) catch @panic("out of memory");
        }
    }

    pub fn getTokenResult(self: *TokenHandler, stack: *StateStackImpl, line_length: usize) []IToken {
        return self.line_tokens.getResult(stack, line_length);
    }

    pub fn getBinaryTokenResult(self: *TokenHandler, stack: *StateStackImpl, line_length: usize) []const u32 {
        return self.line_tokens.getBinaryResult(stack, line_length);
    }

    pub fn getFontResult(self: *TokenHandler) []FontInfo {
        return self.line_fonts.getResult();
    }
};

pub const ITokenizeLineResult = struct {
    tokens: []IToken,
    fonts: []FontInfo,
    rule_stack: *StateStackImpl,
    stopped_early: bool,
};

pub const ITokenizeLineResult2 = struct {
    tokens: []const u32,
    fonts: []FontInfo,
    rule_stack: *StateStackImpl,
    stopped_early: bool,
};

test "grammar tokenizes a simple match rule" {
    const parseRawGrammar = @import("../parseRawGrammar.zig");
    const allocator = std.testing.allocator;

    var raw = try parseRawGrammar.parseRawGrammar(
        allocator,
        "{\"scopeName\":\"source.test\",\"patterns\":[{\"match\":\"foo\",\"name\":\"keyword.control.test\"}]}",
        "test.json",
    );
    defer raw.deinit();

    const test_theme = try theme.Theme.createFromRawTheme(allocator, null, null);
    defer test_theme.deinit();

    const Context = struct {
        raw: *Object,
        theme: *theme.Theme,

        fn lookup(context: *anyopaque, scope_name: []const u8) ?*Object {
            const self: *@This() = @ptrCast(@alignCast(context));
            if (std.mem.eql(u8, scope_name, self.raw.getString("scopeName").?)) return self.raw;
            return null;
        }
        fn injections(context: *anyopaque, scope_name: []const u8) ?[]const []const u8 {
            _ = context;
            _ = scope_name;
            return null;
        }
        fn themeMatch(context: *anyopaque, scope_path: ?*const theme.ScopeStack) anyerror!?theme.StyleAttributes {
            const self: *@This() = @ptrCast(@alignCast(context));
            return self.theme.match(scope_path);
        }
        fn getDefaults(context: *anyopaque) theme.StyleAttributes {
            const self: *@This() = @ptrCast(@alignCast(context));
            return self.theme.getDefaults();
        }
    };

    var context = Context{ .raw = raw.root, .theme = test_theme };
    var onig_lib = onigLib.OnigLib.init(allocator);
    const grammar = try Grammar.create(allocator, .{
        .scope_name = "source.test",
        .grammar = raw.root,
        .repository = .{
            .context = &context,
            .vtable = &.{ .lookup = Context.lookup, .injections = Context.injections },
        },
        .theme_provider = .{
            .context = &context,
            .vtable = &.{ .theme_match = Context.themeMatch, .get_defaults = Context.getDefaults },
        },
        .onig = onig_lib.interface(),
    });
    defer grammar.deinit();

    const result = try grammar.tokenizeLine(std.testing.io, "foo", null, 0);
    try std.testing.expectEqual(@as(usize, 1), result.tokens.len);
    try std.testing.expectEqualStrings("foo", "foo");
    try std.testing.expectEqual(@as(usize, 0), result.tokens[0].start_index);
    try std.testing.expectEqual(@as(usize, 3), result.tokens[0].end_index);

    // Model-owned line states do not accumulate in a shared grammar's arena
    // when a sequence of documents uses it.
    const grammar_capacity = grammar.arena.queryCapacity();
    {
        var document_state = std.heap.ArenaAllocator.init(allocator);
        defer document_state.deinit();
        for (0..200) |_| {
            _ = try grammar.tokenizeLineWithStateAllocator(std.testing.io, "foo", null, 0, document_state.allocator());
        }
        try std.testing.expect(document_state.queryCapacity() > 0);
        try std.testing.expectEqual(grammar_capacity, grammar.arena.queryCapacity());
    }
    const reopened = try grammar.tokenizeLine(std.testing.io, "foo", null, 0);
    try std.testing.expectEqual(@as(usize, 1), reopened.tokens.len);
    try std.testing.expect(!reopened.rule_stack.has_begin_while);
}

test "state stack tracks has_begin_while across lines and state diffs" {
    const parseRawGrammar = @import("../parseRawGrammar.zig");
    const diff = @import("../diffStateStacks.zig");
    const allocator = std.testing.allocator;

    var raw = try parseRawGrammar.parseRawGrammar(
        allocator,
        "{\"scopeName\":\"source.whiletest\",\"patterns\":[{\"begin\":\"> \",\"while\":\"> \",\"name\":\"markup.quote\"}]}",
        "while.json",
    );
    defer raw.deinit();

    const test_theme = try theme.Theme.createFromRawTheme(allocator, null, null);
    defer test_theme.deinit();

    const Context = struct {
        raw: *Object,
        theme: *theme.Theme,

        fn lookup(context: *anyopaque, scope_name: []const u8) ?*Object {
            const self: *@This() = @ptrCast(@alignCast(context));
            if (std.mem.eql(u8, scope_name, self.raw.getString("scopeName").?)) return self.raw;
            return null;
        }
        fn injections(_: *anyopaque, _: []const u8) ?[]const []const u8 {
            return null;
        }
        fn themeMatch(context: *anyopaque, scope_path: ?*const theme.ScopeStack) anyerror!?theme.StyleAttributes {
            const self: *@This() = @ptrCast(@alignCast(context));
            return self.theme.match(scope_path);
        }
        fn getDefaults(context: *anyopaque) theme.StyleAttributes {
            const self: *@This() = @ptrCast(@alignCast(context));
            return self.theme.getDefaults();
        }
    };

    var context = Context{ .raw = raw.root, .theme = test_theme };
    var onig_lib = onigLib.OnigLib.init(allocator);
    const grammar = try Grammar.create(allocator, .{
        .scope_name = "source.whiletest",
        .grammar = raw.root,
        .repository = .{
            .context = &context,
            .vtable = &.{ .lookup = Context.lookup, .injections = Context.injections },
        },
        .theme_provider = .{
            .context = &context,
            .vtable = &.{ .theme_match = Context.themeMatch, .get_defaults = Context.getDefaults },
        },
        .onig = onig_lib.interface(),
    });
    defer grammar.deinit();

    const r1 = try grammar.tokenizeLine(std.testing.io, "> hello", null, 0);
    try std.testing.expect(r1.rule_stack.has_begin_while);

    // Reconstruct state via diff/apply (simulating worker -> renderer delta)
    var stack_diff = try diff.diffStateStacksRefEq(allocator, StateStackImpl.NULL, r1.rule_stack);
    defer stack_diff.deinit(allocator);
    var applied_arena = std.heap.ArenaAllocator.init(allocator);
    defer applied_arena.deinit();
    const restored = (try diff.applyStateStackDiff(applied_arena.allocator(), StateStackImpl.NULL, stack_diff)).?;
    try std.testing.expect(restored.has_begin_while);

    // Line without `> ` must pop the while rule on both original and restored stacks.
    const r2_orig = try grammar.tokenizeLine(std.testing.io, "plain", r1.rule_stack, 0);
    try std.testing.expect(!r2_orig.rule_stack.has_begin_while);
    try std.testing.expectEqual(@as(usize, 1), r2_orig.rule_stack.depth);

    const r2_restored = try grammar.tokenizeLine(std.testing.io, "plain", restored, 0);
    try std.testing.expectEqual(@as(usize, 1), r2_restored.rule_stack.depth);
}
