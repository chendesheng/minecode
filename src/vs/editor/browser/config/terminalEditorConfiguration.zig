//! Resolves the `editor.*` settings the terminal renderer can express into
//! the ported `ComputedEditorOptions` and text-model options.
//!
//! Upstream `browser/config/editorConfiguration.ts` reads the configuration
//! service through the `EditorOptions` descriptor registry. The terminal can
//! only express a subset of those options (cells, no fonts, pixels, minimap or
//! smooth scrolling), so this module maps that subset explicitly instead of
//! porting every descriptor. `README.md` lists the options that stay
//! terminal defaults.
//!
//! The reader returns values borrowed from the configuration service. Values
//! are consumed immediately; the returned pointer may be invalidated by the
//! next read (language overrides are merged in the service's scratch arena).
const std = @import("std");
const configuration = @import("../../../platform/configuration/common/configuration.zig");
const editorOptions = @import("../../common/config/editorOptions.zig");
const scrollable = @import("../../../base/common/scrollable.zig");
const browser_config = @import("./editorConfiguration.zig");
const text_model_mod = @import("../../common/model/textModel.zig");
const CompletionItemKind = @import("../../common/languages/completion.zig").CompletionItemKind;
const GuideSetting = editorOptions.GuideSetting;
const SnippetSuggestions = editorOptions.SnippetSuggestions;

const Value = configuration.Value;
const EditorOption = editorOptions.EditorOption;
const MatchBrackets = editorOptions.MatchBrackets;
const RenderLineHighlight = editorOptions.RenderLineHighlight;
const RenderWhitespace = editorOptions.RenderWhitespace;
const RenderFinalNewline = editorOptions.RenderFinalNewline;
const RenderLineNumbersType = editorOptions.RenderLineNumbersType;
const MultiCursorModifier = editorOptions.MultiCursorModifier;
const TextEditorCursorBlinkingStyle = editorOptions.TextEditorCursorBlinkingStyle;
const TextEditorCursorStyle = editorOptions.TextEditorCursorStyle;
const ComputedEditorOptions = browser_config.ComputedEditorOptions;

/// Number of `EditorOption` values, used for the `ConfigurationChangedEvent`
/// flags array.
pub const option_count = @typeInfo(EditorOption).@"enum".field_names.len;
pub const ChangeSet = [option_count]bool;

/// A configuration-service view. `language_id` selects `[language]` override
/// blocks; `resource` selects the workspace-folder scope for the open file.
pub const Reader = struct {
    context: *anyopaque,
    get_value: *const fn (
        context: *anyopaque,
        key: []const u8,
        language_id: ?[]const u8,
        resource: ?[]const u8,
    ) ?*const Value,
};

pub fn readBool(reader: Reader, key: []const u8, language_id: ?[]const u8, resource: ?[]const u8) ?bool {
    const value = reader.get_value(reader.context, key, language_id, resource) orelse return null;
    return switch (value.*) {
        .bool => |inner| inner,
        else => null,
    };
}

/// Reads `editor.rulers` columns (numbers or `{ "column": N }` objects) into
/// `out`. Per-ruler colors are not resolved yet.
pub fn readRulerColumns(
    reader: Reader,
    language_id: ?[]const u8,
    resource: ?[]const u8,
    out: []editorOptions.IRulerOption,
) usize {
    const value = reader.get_value(reader.context, "editor.rulers", language_id, resource) orelse return 0;
    if (value.* != .array) return 0;
    var count: usize = 0;
    for (value.array.items) |entry| {
        if (count >= out.len) break;
        const number: ?f64 = switch (entry) {
            .integer => |v| @floatFromInt(v),
            .float => |v| v,
            .object => |object| blk: {
                const column = object.get("column") orelse break :blk null;
                break :blk switch (column) {
                    .integer => |v| @floatFromInt(v),
                    .float => |v| v,
                    else => null,
                };
            },
            else => null,
        };
        if (number) |column| {
            if (column > 0) {
                out[count] = .{ .column = column, .color = null };
                count += 1;
            }
        }
    }
    return count;
}

/// `editor.suggest.show*` kind filters. All kinds are enabled by default.
pub const SuggestSelection = enum { first, always, never, trigger, quick };

pub fn readSuggestShowStatusBar(reader: Reader, language_id: ?[]const u8, resource: ?[]const u8) bool {
    return readBool(reader, "editor.suggest.showStatusBar", language_id, resource) orelse false;
}

pub fn readSuggestRememberSelection(reader: Reader, language_id: ?[]const u8, resource: ?[]const u8) bool {
    const strategy = readString(reader, "editor.suggestSelection", language_id, resource) orelse return false;
    return std.mem.eql(u8, strategy, "recentlyUsed") or std.mem.eql(u8, strategy, "recentlyUsedByPrefix");
}

pub fn readSuggestShowInlineDetails(reader: Reader, language_id: ?[]const u8, resource: ?[]const u8) bool {
    return readBool(reader, "editor.suggest.showInlineDetails", language_id, resource) orelse true;
}

pub fn readSuggestShowIcons(reader: Reader, language_id: ?[]const u8, resource: ?[]const u8) bool {
    return readBool(reader, "editor.suggest.showIcons", language_id, resource) orelse true;
}

pub fn readSuggestFitWidthToDetails(reader: Reader, language_id: ?[]const u8, resource: ?[]const u8) bool {
    return readBool(reader, "editor.suggest.fitWidthToDetails", language_id, resource) orelse false;
}

pub fn readSuggestSelection(reader: Reader, language_id: ?[]const u8, resource: ?[]const u8) SuggestSelection {
    // Retain the older Minecode spelling for existing JSON profiles.
    if (readString(reader, "editor.suggestSelection", language_id, resource)) |legacy| {
        if (std.mem.eql(u8, legacy, "never")) return .never;
        if (std.mem.eql(u8, legacy, "always")) return .always;
        if (std.mem.eql(u8, legacy, "trigger")) return .trigger;
    }
    const text = readString(reader, "editor.suggest.selectionMode", language_id, resource) orelse return .first;
    if (std.mem.eql(u8, text, "never")) return .never;
    if (std.mem.eql(u8, text, "whenTriggerCharacter")) return .trigger;
    if (std.mem.eql(u8, text, "whenQuickSuggestion")) return .quick;
    return .always;
}

pub const SuggestFilters = struct {
    enabled: [29]bool = @splat(true),

    pub fn allows(self: SuggestFilters, kind: CompletionItemKind) bool {
        return self.enabled[@backingInt(kind)];
    }
};

pub fn readSuggestFilters(reader: Reader, language_id: ?[]const u8, resource: ?[]const u8) SuggestFilters {
    const keys = [_]struct { key: []const u8, kind: CompletionItemKind }{
        .{ .key = "editor.suggest.showMethods", .kind = .Method },
        .{ .key = "editor.suggest.showFunctions", .kind = .Function },
        .{ .key = "editor.suggest.showConstructors", .kind = .Constructor },
        .{ .key = "editor.suggest.showFields", .kind = .Field },
        .{ .key = "editor.suggest.showVariables", .kind = .Variable },
        .{ .key = "editor.suggest.showClasses", .kind = .Class },
        .{ .key = "editor.suggest.showStructs", .kind = .Struct },
        .{ .key = "editor.suggest.showInterfaces", .kind = .Interface },
        .{ .key = "editor.suggest.showModules", .kind = .Module },
        .{ .key = "editor.suggest.showProperties", .kind = .Property },
        .{ .key = "editor.suggest.showEvents", .kind = .Event },
        .{ .key = "editor.suggest.showOperators", .kind = .Operator },
        .{ .key = "editor.suggest.showUnits", .kind = .Unit },
        .{ .key = "editor.suggest.showValues", .kind = .Value },
        .{ .key = "editor.suggest.showConstants", .kind = .Constant },
        .{ .key = "editor.suggest.showEnums", .kind = .Enum },
        .{ .key = "editor.suggest.showEnumMembers", .kind = .EnumMember },
        .{ .key = "editor.suggest.showKeywords", .kind = .Keyword },
        .{ .key = "editor.suggest.showColors", .kind = .Color },
        .{ .key = "editor.suggest.showFiles", .kind = .File },
        .{ .key = "editor.suggest.showReferences", .kind = .Reference },
        .{ .key = "editor.suggest.showFolders", .kind = .Folder },
        .{ .key = "editor.suggest.showTypeParameters", .kind = .TypeParameter },
        .{ .key = "editor.suggest.showIssues", .kind = .Issue },
        .{ .key = "editor.suggest.showUsers", .kind = .User },
        .{ .key = "editor.suggest.showSnippets", .kind = .Snippet },
    };
    var filters = SuggestFilters{};
    for (keys) |entry| {
        if (readBool(reader, entry.key, language_id, resource)) |value| {
            filters.enabled[@backingInt(entry.kind)] = value;
        }
    }
    return filters;
}

/// Both modes overwrite the typed prefix. Replace additionally uses the
/// provider's replace end to overwrite the suffix.
pub fn readSuggestInsertMode(reader: Reader, language_id: ?[]const u8, resource: ?[]const u8) bool {
    const text = readString(reader, "editor.suggest.insertMode", language_id, resource) orelse return false;
    return std.mem.eql(u8, text, "replace");
}

pub fn readInt(reader: Reader, key: []const u8, language_id: ?[]const u8, resource: ?[]const u8) ?i64 {
    const value = reader.get_value(reader.context, key, language_id, resource) orelse return null;
    return switch (value.*) {
        .integer => |inner| inner,
        else => null,
    };
}

fn paddingValue(input: ?*const Value, default: f64) f64 {
    const value = input orelse return default;
    const number: f64 = switch (value.*) {
        .integer => |v| @floatFromInt(v),
        .float => |v| v,
        .number_string => |v| std.fmt.parseFloat(f64, v) catch return default,
        else => return default,
    };
    if (!std.math.isFinite(number) or number < 0) return default;
    return @min(number, 1000);
}

pub fn readString(reader: Reader, key: []const u8, language_id: ?[]const u8, resource: ?[]const u8) ?[]const u8 {
    const value = reader.get_value(reader.context, key, language_id, resource) orelse return null;
    return switch (value.*) {
        .string => |inner| inner,
        else => null,
    };
}

// Mirrors the boolean and stringSet validation in EditorFind.validate.
fn findBoolean(value: ?*const Value, default: bool) bool {
    return switch ((value orelse return default).*) {
        .null => false,
        .bool => |v| v,
        .integer => |v| v != 0,
        .float => |v| v != 0,
        .number_string => |v| (std.fmt.parseFloat(f64, v) catch return true) != 0,
        .string => |v| v.len != 0 and !std.mem.eql(u8, v, "false"),
        .array, .object => true,
    };
}

fn findMode(comptime T: type, value: ?*const Value, default: T) T {
    return switch ((value orelse return default).*) {
        .string => |v| std.meta.stringToEnum(T, v) orelse default,
        .bool => |v| if (T == editorOptions.EditorFindOptions.History) default else if (v) .always else .never,
        else => default,
    };
}

fn readFindOptions(reader: Reader, language_id: ?[]const u8, resource: ?[]const u8) editorOptions.EditorFindOptions {
    const defaults: editorOptions.EditorFindOptions = .{};
    const value = reader.get_value(reader.context, "editor.find", language_id, resource) orelse return defaults;
    if (value.* != .object) return defaults;
    const input = value.object;
    return .{
        .cursor_move_on_type = findBoolean(input.getPtr("cursorMoveOnType"), defaults.cursor_move_on_type),
        .find_on_type = findBoolean(input.getPtr("findOnType"), defaults.find_on_type),
        .seed_search_string_from_selection = findMode(editorOptions.EditorFindOptions.SeedSearchString, input.getPtr("seedSearchStringFromSelection"), defaults.seed_search_string_from_selection),
        .auto_find_in_selection = findMode(editorOptions.EditorFindOptions.AutoFindInSelection, input.getPtr("autoFindInSelection"), defaults.auto_find_in_selection),
        .global_find_clipboard = findBoolean(input.getPtr("globalFindClipboard"), defaults.global_find_clipboard),
        .add_extra_space_on_top = findBoolean(input.getPtr("addExtraSpaceOnTop"), defaults.add_extra_space_on_top),
        .loop = findBoolean(input.getPtr("loop"), defaults.loop),
        .close_on_result = findBoolean(input.getPtr("closeOnResult"), defaults.close_on_result),
        .history = findMode(editorOptions.EditorFindOptions.History, input.getPtr("history"), defaults.history),
        .replace_history = findMode(editorOptions.EditorFindOptions.History, input.getPtr("replaceHistory"), defaults.replace_history),
    };
}

fn occurrencesHighlight(reader: Reader, language_id: ?[]const u8, resource: ?[]const u8) editorOptions.OccurrencesHighlight {
    const value = readString(reader, "editor.occurrencesHighlight", language_id, resource) orelse return .single_file;
    if (std.mem.eql(u8, value, "off")) return .off;
    if (std.mem.eql(u8, value, "multiFile")) return .multi_file;
    return .single_file;
}

fn occurrencesDelay(reader: Reader, language_id: ?[]const u8, resource: ?[]const u8) i32 {
    return clampedInt(reader.get_value(reader.context, "editor.occurrencesHighlightDelay", language_id, resource), 0, 0, 2000);
}

const clampedInt = editorOptions.clampedInt;

fn readHoverOptions(reader: Reader, language_id: ?[]const u8, resource: ?[]const u8) editorOptions.EditorHoverOptions {
    const defaults: editorOptions.EditorHoverOptions = .{};
    const enabled = readString(reader, "editor.hover.enabled", language_id, resource) orelse "on";
    return .{
        .enabled = if (std.mem.eql(u8, enabled, "off")) .off else if (std.mem.eql(u8, enabled, "onKeyboardModifier")) .on_keyboard_modifier else .on,
        .delay = clampedInt(reader.get_value(reader.context, "editor.hover.delay", language_id, resource), defaults.delay, 0, 10000),
        .hiding_delay = clampedInt(reader.get_value(reader.context, "editor.hover.hidingDelay", language_id, resource), defaults.hiding_delay, 0, 600000),
        .sticky = findBoolean(reader.get_value(reader.context, "editor.hover.sticky", language_id, resource), defaults.sticky),
        .above = findBoolean(reader.get_value(reader.context, "editor.hover.above", language_id, resource), defaults.above),
        .show_long_line_warning = findBoolean(reader.get_value(reader.context, "editor.hover.showLongLineWarning", language_id, resource), defaults.show_long_line_warning),
    };
}

/// Upstream's validated per-resource tabFocusMode option. The global
/// TabFocus service is ORed with this value by the editor configuration.
pub fn tabFocusModeSetting(reader: Reader, language_id: ?[]const u8, resource: ?[]const u8) bool {
    return readBool(reader, "editor.tabFocusMode", language_id, resource) orelse false;
}

/// Resolves `editor.lineNumbers` for one editor. Zen mode calls this after
/// clearing its temporary override to restore the configured value, matching
/// upstream `setLineNumbers()` reading the setting per visible editor.
pub fn lineNumbersSetting(
    reader: Reader,
    language_id: ?[]const u8,
    resource: ?[]const u8,
) ?RenderLineNumbersType {
    const text = readString(reader, "editor.lineNumbers", language_id, resource) orelse return null;
    return parseLineNumbers(text);
}

fn autoIndent(value: []const u8) editorOptions.EditorAutoIndentStrategy {
    if (std.mem.eql(u8, value, "none")) return .None;
    if (std.mem.eql(u8, value, "keep")) return .Keep;
    if (std.mem.eql(u8, value, "brackets")) return .Brackets;
    if (std.mem.eql(u8, value, "advanced")) return .Advanced;
    return .Full;
}

pub fn applyContributionSettings(options: *ComputedEditorOptions, reader: Reader, language_id: ?[]const u8, resource: ?[]const u8, changed: *ChangeSet) bool {
    var any = false;
    const defaults = ComputedEditorOptions.init();
    if (readBool(reader, "editor.inlineSuggest.syntaxHighlightingEnabled", language_id, resource)) |value| {
        if (options.inline_suggest_syntax_highlighting_enabled != value) {
            options.inline_suggest_syntax_highlighting_enabled = value;
            any = true;
        }
    }
    inline for (.{
        .dragAndDrop,                 .linkedEditing,         .renameOnType,  .colorDecorators,   .colorDecoratorsLimit,          .unusualLineTerminators,    .defaultColorDecorators, .colorDecoratorsActivatedOn, .columnSelection,      .scrollOnMiddleClick, .stopRenderingLineAfter,
        .formatOnType,                .formatOnPaste,         .autoIndent,    .autoIndentOnPaste, .autoIndentOnPasteWithinString, .definitionLinkOpensInPeek, .contextmenu,            .multiCursorModifier,        .occurrencesHighlight, .selectionHighlight,  .selectionHighlightMultiline,
        .selectionHighlightMaxLength, .selectedTextMatchMode, .matchBrackets,
    }) |id| {
        const key = "editor." ++ @tagName(id);
        const value = switch (id) {
            .colorDecoratorsLimit => @as(usize, @intCast(std.math.clamp(readInt(reader, key, language_id, resource) orelse 500, 1, 1000000))),
            .stopRenderingLineAfter => @as(i32, @intCast(std.math.clamp(readInt(reader, key, language_id, resource) orelse 10000, -1, 1073741823))),
            .defaultColorDecorators, .colorDecoratorsActivatedOn, .unusualLineTerminators => std.meta.stringToEnum(@TypeOf(defaults.get(id)), readString(reader, key, language_id, resource) orelse "") orelse defaults.get(id),
            .matchBrackets => parseMatchBrackets(readString(reader, key, language_id, resource) orelse "") orelse defaults.get(id),
            .autoIndent => autoIndent(readString(reader, key, language_id, resource) orelse "full"),
            .occurrencesHighlight => occurrencesHighlight(reader, language_id, resource),
            .selectionHighlightMaxLength => @as(usize, @intCast(std.math.clamp(readInt(reader, key, language_id, resource) orelse 200, 0, 1073741823))),
            .multiCursorModifier => parseMultiCursorModifier(readString(reader, key, language_id, resource) orelse "alt") orelse .alt_key,
            .selectedTextMatchMode => std.meta.stringToEnum(ComputedEditorOptions.SelectedTextMatchMode, readString(reader, key, language_id, resource) orelse "") orelse .findOptions,
            else => readBool(reader, key, language_id, resource) orelse defaults.get(id),
        };
        if (options.get(id) != value) {
            mark(changed, id, true);
            any = true;
            options.set(id, value);
        }
    }
    return any;
}

fn mark(changed: *ChangeSet, comptime option: EditorOption, is_changed: bool) void {
    if (is_changed) changed[@backingInt(option)] = true;
}

/// Applies the view-level settings to `options` and fills `changed` with the
/// `EditorOption` entries that differ from the previous values. Returns true
/// when at least one mapped option changed.
fn readGuideSetting(reader: Reader, key: []const u8, language_id: ?[]const u8, resource: ?[]const u8) ?editorOptions.GuideSetting {
    if (readBool(reader, key, language_id, resource)) |value| return if (value) .on else .off;
    const text = readString(reader, key, language_id, resource) orelse return null;
    if (std.mem.eql(u8, text, "active")) return .active;
    if (std.mem.eql(u8, text, "true")) return .on;
    if (std.mem.eql(u8, text, "false")) return .off;
    return null;
}

fn readGuideHighlight(reader: Reader, key: []const u8, language_id: ?[]const u8, resource: ?[]const u8) ?editorOptions.GuideHighlightSetting {
    if (readBool(reader, key, language_id, resource)) |value| return if (value) .on else .off;
    const text = readString(reader, key, language_id, resource) orelse return null;
    if (std.mem.eql(u8, text, "always")) return .always;
    if (std.mem.eql(u8, text, "true")) return .on;
    if (std.mem.eql(u8, text, "false")) return .off;
    return null;
}

fn quickValueEnabled(value: std.json.Value) bool {
    return switch (value) {
        .bool => |inner| inner,
        .string => |inner| !std.mem.eql(u8, inner, "off"),
        else => false,
    };
}

pub fn applyViewSettings(
    options: *ComputedEditorOptions,
    reader: Reader,
    language_id: ?[]const u8,
    resource: ?[]const u8,
    changed: *ChangeSet,
) bool {
    @memset(changed, false);
    const find = readFindOptions(reader, language_id, resource);
    var any = !std.meta.eql(options.get(.find), find);
    mark(changed, .find, any);
    options.set(.find, find);
    const hover = readHoverOptions(reader, language_id, resource);
    const hover_changed = !std.meta.eql(options.get(.hover), hover);
    mark(changed, .hover, hover_changed);
    any = any or hover_changed;
    options.set(.hover, hover);
    const lightbulb_value = readString(reader, "editor.lightbulb.enabled", language_id, resource) orelse "onCode";
    const lightbulb: editorOptions.EditorLightbulbOptions = .{ .enabled = if (std.mem.eql(u8, lightbulb_value, "off")) .off else if (std.mem.eql(u8, lightbulb_value, "on")) .on else .on_code };
    const lightbulb_changed = !std.meta.eql(options.get(.lightbulb), lightbulb);
    mark(changed, .lightbulb, lightbulb_changed);
    any = any or lightbulb_changed;
    options.set(.lightbulb, lightbulb);

    inline for (.{
        .{ .option = EditorOption.occurrencesHighlightDelay, .value = occurrencesDelay(reader, language_id, resource) },
        .{ .option = EditorOption.occurrencesHighlightFromAllProviders, .value = findBoolean(reader.get_value(reader.context, "editor.occurrencesHighlightFromAllProviders", language_id, resource), false) },
    }) |setting| {
        const previous = options.get(setting.option);
        mark(changed, setting.option, previous != setting.value);
        any = any or previous != setting.value;
        options.set(setting.option, setting.value);
    }

    inline for (.{ .{ .key = "editor.glyphMargin", .option = EditorOption.glyphMargin }, .{ .key = "editor.codeLens", .option = EditorOption.codeLens } }) |setting| {
        if (readBool(reader, setting.key, language_id, resource)) |enabled| {
            const previous = options.get(setting.option);
            mark(changed, setting.option, previous != enabled);
            any = any or previous != enabled;
            options.set(setting.option, enabled);
        }
    }

    const strategy: editorOptions.FoldingStrategy = if (std.mem.eql(u8, readString(reader, "editor.foldingStrategy", language_id, resource) orelse "auto", "indentation")) .indentation else .auto;
    inline for (.{
        .{ .option = EditorOption.foldingStrategy, .value = strategy },
        .{ .option = EditorOption.foldingHighlight, .value = readBool(reader, "editor.foldingHighlight", language_id, resource) orelse true },
        .{ .option = EditorOption.foldingImportsByDefault, .value = readBool(reader, "editor.foldingImportsByDefault", language_id, resource) orelse false },
        .{ .option = EditorOption.foldingMaximumRegions, .value = @as(i32, @intCast(std.math.clamp(readInt(reader, "editor.foldingMaximumRegions", language_id, resource) orelse 5000, 10, 65000))) },
    }) |setting| {
        const previous = options.get(setting.option);
        mark(changed, setting.option, previous != setting.value);
        any = any or previous != setting.value;
        options.set(setting.option, setting.value);
    }

    const hints: editorOptions.InternalParameterHintOptions = .{
        .enabled = readBool(reader, "editor.parameterHints.enabled", language_id, resource) orelse true,
        .cycle = readBool(reader, "editor.parameterHints.cycle", language_id, resource) orelse true,
    };
    const hints_changed = !std.meta.eql(options.get(.parameterHints), hints);
    mark(changed, .parameterHints, hints_changed);
    any = any or hints_changed;
    options.set(.parameterHints, hints);

    const inlay_enabled = readString(reader, "editor.inlayHints.enabled", language_id, resource) orelse "on";
    const inlay: editorOptions.EditorInlayHintsOptions = .{
        .enabled = std.meta.stringToEnum(editorOptions.InlayHintsEnabled, inlay_enabled) orelse .on,
        .padding = readBool(reader, "editor.inlayHints.padding", language_id, resource) orelse false,
        .maximum_length = @intCast(@max(0, readInt(reader, "editor.inlayHints.maximumLength", language_id, resource) orelse 43)),
    };
    const inlay_changed = !std.meta.eql(options.get(.inlayHints), inlay);
    mark(changed, .inlayHints, inlay_changed);
    any = any or inlay_changed;
    options.set(.inlayHints, inlay);

    // The terminal has no variable row geometry; the option is still mapped so
    // the ported configuration surface and tests see the user's value.
    if (readBool(reader, "editor.allowVariableLineHeights", language_id, resource)) |value| {
        const previous = options.get(.allowVariableLineHeights);
        mark(changed, .allowVariableLineHeights, previous != value);
        any = any or previous != value;
        options.set(.allowVariableLineHeights, value);
    }

    any = applyContributionSettings(options, reader, language_id, resource, changed) or any;

    if (readInt(reader, "editor.overviewRulerLanes", language_id, resource)) |value| {
        const clamped: i32 = @intCast(std.math.clamp(value, 0, 3));
        const previous = options.get(.overviewRulerLanes);
        mark(changed, .overviewRulerLanes, previous != clamped);
        any = any or previous != clamped;
        options.set(.overviewRulerLanes, clamped);
    }
    if (readBool(reader, "editor.hideCursorInOverviewRuler", language_id, resource)) |value| {
        const previous = options.get(.hideCursorInOverviewRuler);
        mark(changed, .hideCursorInOverviewRuler, previous != value);
        any = any or previous != value;
        options.set(.hideCursorInOverviewRuler, value);
    }
    if (readBool(reader, "editor.scrollbar.useShadows", language_id, resource)) |value| {
        var scrollbar = options.get(.scrollbar);
        if (scrollbar.use_shadows != value) {
            scrollbar.use_shadows = value;
            mark(changed, .scrollbar, true);
            any = true;
            options.set(.scrollbar, scrollbar);
        }
    }
    if (readInt(reader, "editor.scrollbar.verticalScrollbarSize", language_id, resource)) |value| {
        const size: f64 = @floatFromInt(std.math.clamp(value, 0, 1000));
        var scrollbar = options.get(.scrollbar);
        if (scrollbar.vertical_scrollbar_size != size) {
            scrollbar.vertical_scrollbar_size = size;
            mark(changed, .scrollbar, true);
            any = true;
            options.set(.scrollbar, scrollbar);
        }
    }
    if (readString(reader, "editor.scrollbar.vertical", language_id, resource)) |text| {
        const visibility: ?scrollable.ScrollbarVisibility =
            if (std.mem.eql(u8, text, "visible")) .Visible else if (std.mem.eql(u8, text, "hidden")) .Hidden else if (std.mem.eql(u8, text, "auto")) .Auto else null;
        if (visibility) |value| {
            var scrollbar = options.get(.scrollbar);
            if (scrollbar.vertical != value) {
                scrollbar.vertical = value;
                mark(changed, .scrollbar, true);
                any = true;
                options.set(.scrollbar, scrollbar);
            }
        }
    }
    if (readString(reader, "editor.scrollbar.horizontal", language_id, resource)) |text| {
        const visibility: ?scrollable.ScrollbarVisibility =
            if (std.mem.eql(u8, text, "visible")) .Visible else if (std.mem.eql(u8, text, "hidden")) .Hidden else if (std.mem.eql(u8, text, "auto")) .Auto else null;
        if (visibility) |value| {
            var scrollbar = options.get(.scrollbar);
            if (scrollbar.horizontal != value) {
                scrollbar.horizontal = value;
                mark(changed, .scrollbar, true);
                any = true;
                options.set(.scrollbar, scrollbar);
            }
        }
    }
    if (readInt(reader, "editor.scrollbar.horizontalScrollbarSize", language_id, resource)) |value| {
        const size: f64 = @floatFromInt(std.math.clamp(value, 0, 1000));
        var scrollbar = options.get(.scrollbar);
        if (scrollbar.horizontal_scrollbar_size != size) {
            scrollbar.horizontal_scrollbar_size = size;
            mark(changed, .scrollbar, true);
            any = true;
            options.set(.scrollbar, scrollbar);
        }
    }
    if (readBool(reader, "editor.scrollbar.scrollByPage", language_id, resource)) |value| {
        var scrollbar = options.get(.scrollbar);
        if (scrollbar.scroll_by_page != value) {
            scrollbar.scroll_by_page = value;
            mark(changed, .scrollbar, true);
            any = true;
            options.set(.scrollbar, scrollbar);
        }
    }
    if (readInt(reader, "editor.lineDecorationsWidth", language_id, resource)) |value| {
        const width: f64 = @floatFromInt(std.math.clamp(value, 0, 200));
        const previous = options.get(.lineDecorationsWidth);
        mark(changed, .lineDecorationsWidth, previous != width);
        any = any or previous != width;
        options.set(.lineDecorationsWidth, width);
    }
    if (readInt(reader, "editor.lineNumbersMinChars", language_id, resource)) |value| {
        const clamped: i32 = @intCast(std.math.clamp(value, 1, 40));
        const previous = options.get(.lineNumbersMinChars);
        mark(changed, .lineNumbersMinChars, previous != clamped);
        any = any or previous != clamped;
        options.set(.lineNumbersMinChars, clamped);
    }
    if (readBool(reader, "editor.folding", language_id, resource)) |value| {
        const previous = options.get(.folding);
        mark(changed, .folding, previous != value);
        any = any or previous != value;
        options.set(.folding, value);
    }
    {
        var guides = options.get(.guides);
        const before = guides;
        if (readGuideSetting(reader, "editor.guides.bracketPairs", language_id, resource)) |value| guides.bracket_pairs = value;
        if (readGuideSetting(reader, "editor.guides.bracketPairsHorizontal", language_id, resource)) |value| guides.bracket_pairs_horizontal = value;
        if (readBool(reader, "editor.guides.highlightActiveBracketPair", language_id, resource)) |value| guides.highlight_active_bracket_pair = value;
        if (readBool(reader, "editor.guides.indentation", language_id, resource)) |value| guides.indentation = value;
        if (readGuideHighlight(reader, "editor.guides.highlightActiveIndentation", language_id, resource)) |value| guides.highlight_active_indentation = value;
        if (!std.meta.eql(before, guides)) {
            options.set(.guides, guides);
            mark(changed, .guides, true);
            any = true;
        }
    }
    if (readBool(reader, "editor.suggest.showDeprecated", language_id, resource)) |value| {
        const previous = options.get(.showDeprecated);
        mark(changed, .showDeprecated, previous != value);
        any = any or previous != value;
        options.set(.showDeprecated, value);
    }
    if (readString(reader, "editor.showFoldingControls", language_id, resource)) |text| {
        if (std.meta.stringToEnum(editorOptions.ShowFoldingControls, text)) |value| {
            const previous = options.get(.showFoldingControls);
            mark(changed, .showFoldingControls, previous != value);
            any = any or previous != value;
            options.set(.showFoldingControls, value);
        }
    }
    if (readString(reader, "editor.snippetSuggestions", language_id, resource)) |text| {
        if (std.meta.stringToEnum(editorOptions.SnippetSuggestions, text)) |value| {
            const previous = options.get(.snippetSuggestions);
            mark(changed, .snippetSuggestions, previous != value);
            any = any or previous != value;
            options.set(.snippetSuggestions, value);
        }
    }
    if (readString(reader, "editor.lineNumbers", language_id, resource)) |text| {
        if (parseLineNumbers(text)) |value| {
            const previous = options.get(.lineNumbers).render_type;
            mark(changed, .lineNumbers, previous != value);
            any = any or previous != value;
            options.set(.lineNumbers, .{ .render_type = value, .render_fn = null });
        }
    }
    if (readString(reader, "editor.renderWhitespace", language_id, resource)) |text| {
        if (parseRenderWhitespace(text)) |value| {
            const previous = options.get(.renderWhitespace);
            mark(changed, .renderWhitespace, previous != value);
            any = any or previous != value;
            options.set(.renderWhitespace, value);
        }
    }
    if (readString(reader, "editor.wordWrap", language_id, resource)) |text| {
        if (parseWordWrap(text)) |value| {
            const previous = options.get(.wordWrap);
            mark(changed, .wordWrap, previous != value);
            any = any or previous != value;
            options.set(.wordWrap, value);
        }
    }
    if (readInt(reader, "editor.wordWrapColumn", language_id, resource)) |value| {
        const clamped: i32 = @intCast(std.math.clamp(value, 1, std.math.maxInt(i32)));
        const previous = options.get(.wordWrapColumn);
        mark(changed, .wordWrapColumn, previous != clamped);
        any = any or previous != clamped;
        options.set(.wordWrapColumn, clamped);
    }
    if (readString(reader, "editor.wrappingIndent", language_id, resource)) |text| {
        if (parseWrappingIndent(text)) |value| {
            const previous = options.get(.wrappingIndent);
            mark(changed, .wrappingIndent, previous != value);
            any = any or previous != value;
            options.set(.wrappingIndent, value);
        }
    }
    if (readString(reader, "editor.renderValidationDecorations", language_id, resource)) |text| {
        if (parseRenderValidationDecorations(text)) |value| {
            const previous = options.get(.renderValidationDecorations);
            mark(changed, .renderValidationDecorations, previous != value);
            any = any or previous != value;
            options.set(.renderValidationDecorations, value);
        }
    }
    if (readInt(reader, "editor.stopRenderingLineAfter", language_id, resource)) |value| {
        const clamped: i32 = @intCast(std.math.clamp(value, -1, std.math.maxInt(i32)));
        const previous = options.get(.stopRenderingLineAfter);
        mark(changed, .stopRenderingLineAfter, previous != clamped);
        any = any or previous != clamped;
        options.set(.stopRenderingLineAfter, clamped);
    }
    {
        // `editor.quickSuggestions` accepts a boolean, a global string, or a
        // per-token object; the terminal has no inline-completions mode, so
        // `inline`/`offWhenInlineCompletions` keep the suggest widget enabled.
        var quick = options.get(.quickSuggestions);
        if (readBool(reader, "editor.quickSuggestions", language_id, resource)) |value| {
            quick = .{ .other = value, .comments = value, .strings = value };
        } else if (reader.get_value(reader.context, "editor.quickSuggestions", language_id, resource)) |value| {
            if (value.* == .string) {
                const enabled = quickValueEnabled(value.*);
                quick = .{ .other = enabled, .comments = enabled, .strings = enabled };
            } else if (value.* == .object) {
                quick = .{};
                for ([_]struct { key: []const u8, field: *bool }{
                    .{ .key = "other", .field = &quick.other },
                    .{ .key = "comments", .field = &quick.comments },
                    .{ .key = "strings", .field = &quick.strings },
                }) |entry| {
                    const raw = value.object.get(entry.key) orelse continue;
                    entry.field.* = quickValueEnabled(raw);
                }
            }
        }
        if (!std.meta.eql(quick, options.get(.quickSuggestions))) {
            options.set(.quickSuggestions, quick);
            mark(changed, .quickSuggestions, true);
            any = true;
        }
    }
    if (readInt(reader, "editor.quickSuggestionsDelay", language_id, resource)) |value| {
        const delay: i32 = @intCast(std.math.clamp(value, 0, 10000));
        if (delay != options.get(.quickSuggestionsDelay)) {
            options.set(.quickSuggestionsDelay, delay);
            mark(changed, .quickSuggestionsDelay, true);
            any = true;
        }
    }
    if (readBool(reader, "editor.suggestOnTriggerCharacters", language_id, resource)) |value| {
        if (value != options.get(.suggestOnTriggerCharacters)) {
            options.set(.suggestOnTriggerCharacters, value);
            mark(changed, .suggestOnTriggerCharacters, true);
            any = true;
        }
    }
    if (readBool(reader, "editor.acceptSuggestionOnCommitCharacter", language_id, resource)) |value| {
        if (value != options.get(.acceptSuggestionOnCommitCharacter)) {
            options.set(.acceptSuggestionOnCommitCharacter, value);
            mark(changed, .acceptSuggestionOnCommitCharacter, true);
            any = true;
        }
    }
    if (reader.get_value(reader.context, "editor.acceptSuggestionOnEnter", language_id, resource)) |value| {
        const accept = switch (value.*) {
            .bool => |flag| flag,
            .string => |text| !std.mem.eql(u8, text, "off"),
            else => options.get(.acceptSuggestionOnEnter),
        };
        if (accept != options.get(.acceptSuggestionOnEnter)) {
            options.set(.acceptSuggestionOnEnter, accept);
            mark(changed, .acceptSuggestionOnEnter, true);
            any = true;
        }
    }
    if (readBool(reader, "editor.wordWrapIndicator", language_id, resource)) |value| {
        const previous = options.get(.wordWrapIndicator);
        mark(changed, .wordWrapIndicator, previous != value);
        any = any or previous != value;
        options.set(.wordWrapIndicator, value);
    }
    if (readBool(reader, "editor.renderControlCharacters", language_id, resource)) |value| {
        const previous = options.get(.renderControlCharacters);
        mark(changed, .renderControlCharacters, previous != value);
        any = any or previous != value;
        options.set(.renderControlCharacters, value);
    }
    if (readString(reader, "editor.renderFinalNewline", language_id, resource)) |text| {
        if (parseRenderFinalNewline(text)) |value| {
            const previous = options.get(.renderFinalNewline);
            mark(changed, .renderFinalNewline, previous != value);
            any = any or previous != value;
            options.set(.renderFinalNewline, value);
        }
    }
    if (readString(reader, "editor.renderLineHighlight", language_id, resource)) |text| {
        if (parseRenderLineHighlight(text)) |value| {
            const previous = options.get(.renderLineHighlight);
            mark(changed, .renderLineHighlight, previous != value);
            any = any or previous != value;
            options.set(.renderLineHighlight, value);
        }
    }
    if (readBool(reader, "editor.renderLineHighlightOnlyWhenFocus", language_id, resource)) |value| {
        const previous = options.get(.renderLineHighlightOnlyWhenFocus);
        mark(changed, .renderLineHighlightOnlyWhenFocus, previous != value);
        any = any or previous != value;
        options.set(.renderLineHighlightOnlyWhenFocus, value);
    }
    if (readBool(reader, "editor.scrollBeyondLastLine", language_id, resource)) |value| {
        const previous = options.get(.scrollBeyondLastLine);
        mark(changed, .scrollBeyondLastLine, previous != value);
        any = any or previous != value;
        options.set(.scrollBeyondLastLine, value);
    }
    if (readInt(reader, "editor.scrollBeyondLastColumn", language_id, resource)) |value| {
        const clamped: i32 = @intCast(std.math.clamp(value, 0, std.math.maxInt(i32)));
        const previous = options.get(.scrollBeyondLastColumn);
        mark(changed, .scrollBeyondLastColumn, previous != clamped);
        any = any or previous != clamped;
        options.set(.scrollBeyondLastColumn, clamped);
    }
    if (reader.get_value(reader.context, "editor.padding", language_id, resource)) |value| {
        if (value.* == .object) {
            const object = value.object;
            const previous = options.get(.padding);
            const next = editorOptions.InternalEditorPaddingOptions{
                .top = paddingValue(object.getPtr("top"), previous.top),
                .bottom = paddingValue(object.getPtr("bottom"), previous.bottom),
            };
            mark(changed, .padding, !std.meta.eql(previous, next));
            any = any or !std.meta.eql(previous, next);
            options.set(.padding, next);
        }
    }
    if (readBool(reader, "editor.roundedSelection", language_id, resource)) |value| {
        const previous = options.get(.roundedSelection);
        mark(changed, .roundedSelection, previous != value);
        any = any or previous != value;
        options.set(.roundedSelection, value);
    }
    if (readString(reader, "editor.cursorBlinking", language_id, resource)) |text| {
        if (parseCursorBlinking(text)) |value| {
            const previous = options.get(.cursorBlinking);
            mark(changed, .cursorBlinking, previous != value);
            any = any or previous != value;
            options.set(.cursorBlinking, value);
        }
    }
    if (readString(reader, "editor.cursorStyle", language_id, resource)) |text| {
        if (parseCursorStyle(text)) |value| {
            const previous = options.get(.cursorStyle);
            mark(changed, .cursorStyle, previous != value);
            any = any or previous != value;
            options.set(.cursorStyle, value);
            // The terminal has no platform cursor override; the effective
            // style follows the configured one.
            const previous_effective = options.get(.effectiveCursorStyle);
            mark(changed, .effectiveCursorStyle, previous_effective != value);
            options.set(.effectiveCursorStyle, value);
        }
    }
    if (readBool(reader, "editor.selectOnLineNumbers", language_id, resource)) |value| {
        const previous = options.get(.selectOnLineNumbers);
        mark(changed, .selectOnLineNumbers, previous != value);
        any = any or previous != value;
        options.set(.selectOnLineNumbers, value);
    }
    if (readBool(reader, "editor.doubleClickSelectsBlock", language_id, resource)) |value| {
        const previous = options.get(.doubleClickSelectsBlock);
        mark(changed, .doubleClickSelectsBlock, previous != value);
        any = any or previous != value;
        options.set(.doubleClickSelectsBlock, value);
    }
    if (readBool(reader, "editor.columnSelection", language_id, resource)) |value| {
        const previous = options.get(.columnSelection);
        mark(changed, .columnSelection, previous != value);
        any = any or previous != value;
        options.set(.columnSelection, value);
    }
    if (readString(reader, "editor.matchBrackets", language_id, resource)) |text| {
        if (parseMatchBrackets(text)) |value| {
            const previous = options.get(.matchBrackets);
            mark(changed, .matchBrackets, previous != value);
            any = any or previous != value;
            options.set(.matchBrackets, value);
        }
    }

    var sticky = options.get(.stickyScroll);
    var sticky_changed = false;
    if (readBool(reader, "editor.stickyScroll.enabled", language_id, resource)) |value| {
        if (sticky.enabled != value) {
            sticky.enabled = value;
            sticky_changed = true;
        }
    }
    if (readInt(reader, "editor.stickyScroll.maxLineCount", language_id, resource)) |value| {
        const clamped: f64 = @floatFromInt(std.math.clamp(value, 1, 20));
        if (sticky.max_line_count != clamped) {
            sticky.max_line_count = clamped;
            sticky_changed = true;
        }
    }
    if (readString(reader, "editor.stickyScroll.defaultModel", language_id, resource)) |text| {
        if (parseStickyDefaultModel(text)) |value| {
            if (sticky.default_model != value) {
                sticky.default_model = value;
                sticky_changed = true;
            }
        }
    }
    if (readBool(reader, "editor.stickyScroll.scrollWithEditor", language_id, resource)) |value| {
        if (sticky.scroll_with_editor != value) {
            sticky.scroll_with_editor = value;
            sticky_changed = true;
        }
    }
    if (sticky_changed) {
        options.set(.stickyScroll, sticky);
        mark(changed, .stickyScroll, true);
        any = true;
    }

    return any;
}

/// Applies the model-level indentation and bracket settings. Detection stays a
/// creation-time decision like upstream: when `editor.detectIndentation` is
/// true the text model keeps the indentation it guessed on open (or was
/// changed to explicitly by the user).
pub fn applyModelSettings(model: *text_model_mod.TextModel, reader: Reader, language_id: ?[]const u8, resource: ?[]const u8) bool {
    var changed = false;
    const detect_indentation = readBool(reader, "editor.detectIndentation", language_id, resource) orelse true;
    if (!detect_indentation) {
        const tab_size = readInt(reader, "editor.tabSize", language_id, resource) orelse 4;
        const indent_size = readInt(reader, "editor.indentSize", language_id, resource) orelse tab_size;
        const insert_spaces = readBool(reader, "editor.insertSpaces", language_id, resource) orelse true;
        const resolved = model.getOptions();
        const next_tab: usize = @intCast(@max(tab_size, 1));
        const next_indent: usize = @intCast(@max(indent_size, 1));
        if (next_tab != resolved.tabSize or next_indent != resolved.indentSize or insert_spaces != resolved.insertSpaces) {
            model.updateOptions(.{
                .tabSize = next_tab,
                .indentSize = .{ .number = @intCast(@min(next_indent, 255)) },
                .insertSpaces = insert_spaces,
                .trimAutoWhitespace = null,
                .bracketColorizationOptions = null,
            });
            changed = true;
        }
    }

    const colorization = model.getOptions().bracketPairColorizationOptions;
    const colorization_enabled = readBool(reader, "editor.bracketPairColorization.enabled", language_id, resource) orelse colorization.enabled;
    const independent_pool = readBool(reader, "editor.bracketPairColorization.independentColorPoolPerBracketType", language_id, resource) orelse colorization.independentColorPoolPerBracketType;
    if (colorization.enabled != colorization_enabled or colorization.independentColorPoolPerBracketType != independent_pool) {
        model.updateOptions(.{
            .tabSize = null,
            .indentSize = null,
            .insertSpaces = null,
            .trimAutoWhitespace = null,
            .bracketColorizationOptions = .{
                .enabled = colorization_enabled,
                .independentColorPoolPerBracketType = independent_pool,
            },
        });
        changed = true;
    }

    return changed;
}

fn parseWordWrap(text: []const u8) ?editorOptions.WordWrap {
    if (std.mem.eql(u8, text, "off")) return .off;
    if (std.mem.eql(u8, text, "on")) return .on;
    if (std.mem.eql(u8, text, "wordWrapColumn")) return .word_wrap_column;
    if (std.mem.eql(u8, text, "bounded")) return .bounded;
    return null;
}

fn parseWrappingIndent(text: []const u8) ?editorOptions.WrappingIndent {
    if (std.mem.eql(u8, text, "none")) return .None;
    if (std.mem.eql(u8, text, "same")) return .Same;
    if (std.mem.eql(u8, text, "indent")) return .Indent;
    if (std.mem.eql(u8, text, "deepIndent")) return .DeepIndent;
    return null;
}

fn parseLineNumbers(text: []const u8) ?RenderLineNumbersType {
    if (std.mem.eql(u8, text, "on")) return .On;
    if (std.mem.eql(u8, text, "off")) return .Off;
    if (std.mem.eql(u8, text, "relative")) return .Relative;
    if (std.mem.eql(u8, text, "interval")) return .Interval;
    return null;
}

fn parseRenderWhitespace(text: []const u8) ?RenderWhitespace {
    if (std.mem.eql(u8, text, "none")) return .none;
    if (std.mem.eql(u8, text, "boundary")) return .boundary;
    if (std.mem.eql(u8, text, "selection")) return .selection;
    if (std.mem.eql(u8, text, "trailing")) return .trailing;
    if (std.mem.eql(u8, text, "all")) return .all;
    return null;
}

fn parseRenderValidationDecorations(text: []const u8) ?editorOptions.RenderValidationDecorations {
    return std.meta.stringToEnum(editorOptions.RenderValidationDecorations, text);
}

fn parseRenderFinalNewline(text: []const u8) ?RenderFinalNewline {
    if (std.mem.eql(u8, text, "off")) return .off;
    if (std.mem.eql(u8, text, "on")) return .on;
    if (std.mem.eql(u8, text, "dimmed")) return .dimmed;
    return null;
}

fn parseRenderLineHighlight(text: []const u8) ?RenderLineHighlight {
    if (std.mem.eql(u8, text, "none")) return .none;
    if (std.mem.eql(u8, text, "gutter")) return .gutter;
    if (std.mem.eql(u8, text, "line")) return .line;
    if (std.mem.eql(u8, text, "all")) return .all;
    return null;
}

fn parseCursorBlinking(text: []const u8) ?TextEditorCursorBlinkingStyle {
    if (std.mem.eql(u8, text, "blink")) return .Blink;
    if (std.mem.eql(u8, text, "smooth")) return .Smooth;
    if (std.mem.eql(u8, text, "phase")) return .Phase;
    if (std.mem.eql(u8, text, "expand")) return .Expand;
    if (std.mem.eql(u8, text, "solid")) return .Solid;
    return null;
}

fn parseCursorStyle(text: []const u8) ?TextEditorCursorStyle {
    if (std.mem.eql(u8, text, "line")) return .Line;
    if (std.mem.eql(u8, text, "block")) return .Block;
    if (std.mem.eql(u8, text, "underline")) return .Underline;
    if (std.mem.eql(u8, text, "line-thin")) return .LineThin;
    if (std.mem.eql(u8, text, "block-outline")) return .BlockOutline;
    if (std.mem.eql(u8, text, "underline-thin")) return .UnderlineThin;
    return null;
}

fn parseMultiCursorModifier(text: []const u8) ?MultiCursorModifier {
    if (std.mem.eql(u8, text, "alt")) return .alt_key;
    if (std.mem.eql(u8, text, "ctrlCmd") or std.mem.eql(u8, text, "ctrl")) return .ctrl_key;
    if (std.mem.eql(u8, text, "meta")) return .meta_key;
    return null;
}

fn parseStickyDefaultModel(text: []const u8) ?editorOptions.StickyScrollDefaultModel {
    if (std.mem.eql(u8, text, "outlineModel")) return .outline_model;
    if (std.mem.eql(u8, text, "foldingProviderModel")) return .folding_provider_model;
    if (std.mem.eql(u8, text, "indentationModel")) return .indentation_model;
    return null;
}

fn parseMatchBrackets(text: []const u8) ?MatchBrackets {
    if (std.mem.eql(u8, text, "always")) return .always;
    if (std.mem.eql(u8, text, "near")) return .near;
    if (std.mem.eql(u8, text, "never")) return .never;
    return null;
}

const TestModel = @import("../../test/common/port/testSupport.zig").TestModel;

const FakeSettings = struct {
    allocator: std.mem.Allocator,
    values: std.StringHashMap(*Value),

    fn init(allocator: std.mem.Allocator) FakeSettings {
        return .{ .allocator = allocator, .values = std.StringHashMap(*Value).init(allocator) };
    }

    fn deinit(self: *FakeSettings) void {
        var iterator = self.values.valueIterator();
        while (iterator.next()) |entry| {
            self.allocator.destroy(entry.*);
        }
        self.values.deinit();
    }

    fn set(self: *FakeSettings, key: []const u8, value: Value) !void {
        if (self.values.get(key)) |stored| {
            stored.* = value;
            return;
        }
        const stored = try self.allocator.create(Value);
        stored.* = value;
        try self.values.put(key, stored);
    }

    fn get(context: *anyopaque, key: []const u8, _: ?[]const u8, _: ?[]const u8) ?*const Value {
        const self: *FakeSettings = @ptrCast(@alignCast(context));
        return self.values.get(key);
    }

    fn reader(self: *FakeSettings) Reader {
        return .{ .context = self, .get_value = get };
    }
};

test "terminalEditorConfiguration: view settings map onto computed options" {
    const allocator = std.testing.allocator;
    var settings = FakeSettings.init(allocator);
    defer settings.deinit();
    try settings.set("editor.lineNumbers", .{ .string = "relative" });
    try settings.set("editor.lineDecorationsWidth", .{ .integer = 7 });
    try settings.set("editor.guides.bracketPairs", .{ .bool = true });
    try settings.set("editor.snippetSuggestions", .{ .string = "top" });
    try settings.set("editor.guides.indentation", .{ .bool = false });
    try settings.set("editor.renderWhitespace", .{ .string = "trailing" });
    try settings.set("editor.renderControlCharacters", .{ .bool = false });
    try settings.set("editor.renderFinalNewline", .{ .string = "off" });
    try settings.set("editor.renderLineHighlight", .{ .string = "none" });
    try settings.set("editor.roundedSelection", .{ .bool = false });
    try settings.set("editor.cursorStyle", .{ .string = "underline" });
    try settings.set("editor.multiCursorModifier", .{ .string = "ctrlCmd" });
    try settings.set("editor.selectOnLineNumbers", .{ .bool = false });
    try settings.set("editor.doubleClickSelectsBlock", .{ .bool = false });
    try settings.set("editor.matchBrackets", .{ .string = "never" });
    try settings.set("editor.wordWrap", .{ .string = "bounded" });
    try settings.set("editor.wordWrapColumn", .{ .integer = 120 });
    try settings.set("editor.wrappingIndent", .{ .string = "deepIndent" });
    try settings.set("editor.allowVariableLineHeights", .{ .bool = false });
    try settings.set("editor.scrollBeyondLastLine", .{ .bool = false });
    try settings.set("editor.scrollBeyondLastColumn", .{ .integer = 3 });
    try settings.set("editor.scrollbar.horizontal", .{ .string = "hidden" });
    try settings.set("editor.scrollbar.horizontalScrollbarSize", .{ .integer = 0 });
    try settings.set("editor.scrollbar.scrollByPage", .{ .bool = true });
    try settings.set("editor.quickSuggestions", .{ .bool = false });
    try settings.set("editor.inlayHints.maximumLength", .{ .integer = 30 });
    try settings.set("editor.quickSuggestionsDelay", .{ .integer = 250 });
    try settings.set("editor.suggestOnTriggerCharacters", .{ .bool = false });
    try settings.set("editor.acceptSuggestionOnEnter", .{ .string = "off" });
    try settings.set("editor.acceptSuggestionOnCommitCharacter", .{ .bool = false });

    var options = ComputedEditorOptions.init();
    var changed: ChangeSet = undefined;
    const any = applyViewSettings(&options, settings.reader(), null, null, &changed);
    try std.testing.expect(any);
    try std.testing.expectEqual(RenderLineNumbersType.Relative, options.get(.lineNumbers).render_type);
    try std.testing.expectEqual(@as(f64, 7), options.get(.lineDecorationsWidth));
    try std.testing.expectEqual(GuideSetting.on, options.get(.guides).bracket_pairs);
    try std.testing.expectEqual(SnippetSuggestions.top, options.get(.snippetSuggestions));
    try std.testing.expect(!options.get(.guides).indentation);
    try std.testing.expectEqual(RenderWhitespace.trailing, options.get(.renderWhitespace));
    try std.testing.expect(!options.get(.renderControlCharacters));
    try std.testing.expectEqual(RenderFinalNewline.off, options.get(.renderFinalNewline));
    try std.testing.expectEqual(RenderLineHighlight.none, options.get(.renderLineHighlight));
    try std.testing.expect(!options.get(.roundedSelection));
    try std.testing.expectEqual(TextEditorCursorStyle.Underline, options.get(.cursorStyle));
    try std.testing.expectEqual(TextEditorCursorStyle.Underline, options.get(.effectiveCursorStyle));
    try std.testing.expectEqual(MultiCursorModifier.ctrl_key, options.get(.multiCursorModifier));
    try std.testing.expect(!options.get(.selectOnLineNumbers));
    try std.testing.expect(!options.get(.doubleClickSelectsBlock));
    try std.testing.expect(changed[@backingInt(EditorOption.doubleClickSelectsBlock)]);
    try std.testing.expect(changed[@backingInt(EditorOption.selectOnLineNumbers)]);
    try std.testing.expectEqual(MatchBrackets.never, options.get(.matchBrackets));
    try std.testing.expectEqual(editorOptions.WordWrap.bounded, options.get(.wordWrap));
    try std.testing.expectEqual(@as(i32, 120), options.get(.wordWrapColumn));
    try std.testing.expectEqual(editorOptions.WrappingIndent.DeepIndent, options.get(.wrappingIndent));
    try std.testing.expect(changed[@backingInt(EditorOption.wordWrap)]);
    try std.testing.expect(changed[@backingInt(EditorOption.wordWrapColumn)]);
    try std.testing.expect(changed[@backingInt(EditorOption.wrappingIndent)]);
    try std.testing.expect(changed[@backingInt(EditorOption.lineNumbers)]);
    try std.testing.expect(changed[@backingInt(EditorOption.matchBrackets)]);
    try std.testing.expect(!options.get(.allowVariableLineHeights));
    try std.testing.expect(!options.get(.scrollBeyondLastLine));
    try std.testing.expectEqual(@as(i32, 3), options.get(.scrollBeyondLastColumn));
    try std.testing.expectEqual(scrollable.ScrollbarVisibility.Hidden, options.get(.scrollbar).horizontal);
    try std.testing.expectEqual(@as(f64, 0), options.get(.scrollbar).horizontal_scrollbar_size);
    try std.testing.expect(options.get(.scrollbar).scroll_by_page);
    try std.testing.expect(changed[@backingInt(EditorOption.scrollbar)]);
    try std.testing.expect(changed[@backingInt(EditorOption.allowVariableLineHeights)]);
    try std.testing.expect(changed[@backingInt(EditorOption.scrollBeyondLastLine)]);
    try std.testing.expect(changed[@backingInt(EditorOption.scrollBeyondLastColumn)]);
    try std.testing.expect(!options.get(.quickSuggestions).other);
    try std.testing.expect(!options.get(.quickSuggestions).comments);
    try std.testing.expect(!options.get(.quickSuggestions).strings);
    try std.testing.expectEqual(@as(i32, 250), options.get(.quickSuggestionsDelay));
    try std.testing.expect(!options.get(.suggestOnTriggerCharacters));
    try std.testing.expect(!options.get(.acceptSuggestionOnEnter));
    try std.testing.expect(!options.get(.acceptSuggestionOnCommitCharacter));
    try std.testing.expect(changed[@backingInt(EditorOption.quickSuggestions)]);
    try std.testing.expect(changed[@backingInt(EditorOption.quickSuggestionsDelay)]);
    try std.testing.expect(changed[@backingInt(EditorOption.suggestOnTriggerCharacters)]);
    try std.testing.expect(changed[@backingInt(EditorOption.acceptSuggestionOnEnter)]);
    try std.testing.expect(changed[@backingInt(EditorOption.acceptSuggestionOnCommitCharacter)]);

    try settings.set("editor.suggest.showMethods", .{ .bool = false });
    const filters = readSuggestFilters(settings.reader(), null, null);
    try std.testing.expect(!filters.allows(.Method));
    try std.testing.expect(filters.allows(.Function));

    // Re-applying the same values reports no change, so a settings reload does
    // not force a pointless view rebuild.
    var unchanged: ChangeSet = undefined;
    try std.testing.expect(!applyViewSettings(&options, settings.reader(), null, null, &unchanged));
    try std.testing.expect(!unchanged[@backingInt(EditorOption.lineNumbers)]);
}

test "terminalEditorConfiguration: sticky scroll settings map and clamp" {
    const allocator = std.testing.allocator;
    var settings = FakeSettings.init(allocator);
    defer settings.deinit();
    try settings.set("editor.stickyScroll.enabled", .{ .bool = false });
    try settings.set("editor.stickyScroll.maxLineCount", .{ .integer = 100 });
    try settings.set("editor.stickyScroll.defaultModel", .{ .string = "indentationModel" });
    try settings.set("editor.stickyScroll.scrollWithEditor", .{ .bool = false });

    var options = ComputedEditorOptions.init();
    var changed: ChangeSet = undefined;
    try std.testing.expect(applyViewSettings(&options, settings.reader(), null, null, &changed));
    const sticky = options.get(.stickyScroll);
    try std.testing.expect(!sticky.enabled);
    try std.testing.expectEqual(@as(f64, 20), sticky.max_line_count);
    try std.testing.expectEqual(editorOptions.StickyScrollDefaultModel.indentation_model, sticky.default_model);
    try std.testing.expect(!sticky.scroll_with_editor);
    try std.testing.expect(changed[@backingInt(EditorOption.stickyScroll)]);
}

test "terminalEditorConfiguration: absent settings keep upstream defaults" {
    const allocator = std.testing.allocator;
    var settings = FakeSettings.init(allocator);
    defer settings.deinit();

    var options = ComputedEditorOptions.init();
    var changed: ChangeSet = undefined;
    try std.testing.expect(!applyViewSettings(&options, settings.reader(), null, null, &changed));
    // `null` from the reader means "not configured": the computed default is
    // untouched, including the upstream `selection` whitespace mode.
    try std.testing.expectEqual(RenderWhitespace.selection, options.get(.renderWhitespace));
    try std.testing.expectEqual(RenderLineNumbersType.On, options.get(.lineNumbers).render_type);
}

test "terminalEditorConfiguration: model indentation and bracket colorization" {
    const allocator = std.testing.allocator;
    var settings = FakeSettings.init(allocator);
    defer settings.deinit();
    try settings.set("editor.detectIndentation", .{ .bool = false });
    try settings.set("editor.tabSize", .{ .integer = 2 });
    try settings.set("editor.insertSpaces", .{ .bool = false });
    try settings.set("editor.bracketPairColorization.enabled", .{ .bool = false });

    var model = try TestModel.init(allocator, "line\n", "plaintext");
    defer model.deinit();

    try std.testing.expect(applyModelSettings(model.model, settings.reader(), null, null));
    try std.testing.expectEqual(@as(usize, 2), model.model.getOptions().tabSize);
    try std.testing.expect(!model.model.getOptions().insertSpaces);
    try std.testing.expect(!model.model.getOptions().bracketPairColorizationOptions.enabled);

    // Idempotent: the same values no longer change the model.
    try std.testing.expect(!applyModelSettings(model.model, settings.reader(), null, null));

    // Detection enabled leaves the model's guessed indentation alone.
    try settings.set("editor.detectIndentation", .{ .bool = true });
    try settings.set("editor.tabSize", .{ .integer = 8 });
    try std.testing.expect(!applyModelSettings(model.model, settings.reader(), null, null));
    try std.testing.expectEqual(@as(usize, 2), model.model.getOptions().tabSize);

    // Both colorization options apply independently.
    try settings.set("editor.bracketPairColorization.enabled", .{ .bool = true });
    try settings.set("editor.bracketPairColorization.independentColorPoolPerBracketType", .{ .bool = true });
    try std.testing.expect(applyModelSettings(model.model, settings.reader(), null, null));
    try std.testing.expect(model.model.getOptions().bracketPairColorizationOptions.enabled);
    try std.testing.expect(model.model.getOptions().bracketPairColorizationOptions.independentColorPoolPerBracketType);

    // Removing the independent-pool setting keeps the model's last value.
    try settings.set("editor.bracketPairColorization.independentColorPoolPerBracketType", .{ .null = {} });
    try std.testing.expect(!applyModelSettings(model.model, settings.reader(), null, null));
    try std.testing.expect(model.model.getOptions().bracketPairColorizationOptions.independentColorPoolPerBracketType);
}

test "terminalEditorConfiguration: hover options validate and reset to pinned defaults" {
    const allocator = std.testing.allocator;
    var settings = FakeSettings.init(allocator);
    defer settings.deinit();
    try settings.set("editor.hover.enabled", .{ .string = "onKeyboardModifier" });
    try settings.set("editor.hover.delay", .{ .string = "20000ms" });
    try settings.set("editor.hover.hidingDelay", .{ .integer = -20 });
    try settings.set("editor.hover.sticky", .{ .bool = false });
    try settings.set("editor.hover.above", .{ .bool = false });
    try settings.set("editor.hover.showLongLineWarning", .{ .bool = false });
    var options = ComputedEditorOptions.init();
    var changes: ChangeSet = undefined;
    try std.testing.expect(applyViewSettings(&options, settings.reader(), "typescript", "/workspace/file.ts", &changes));
    try std.testing.expect(changes[@backingInt(EditorOption.hover)]);
    try std.testing.expectEqual(editorOptions.EditorHoverOptions{ .enabled = .on_keyboard_modifier, .delay = 10000, .hiding_delay = 0, .sticky = false, .above = false, .show_long_line_warning = false }, options.get(.hover));
    var absent = FakeSettings.init(allocator);
    defer absent.deinit();
    try std.testing.expect(applyViewSettings(&options, absent.reader(), "typescript", "/workspace/file.ts", &changes));
    try std.testing.expectEqual(editorOptions.EditorHoverOptions{}, options.get(.hover));
}

test "terminalEditorConfiguration: renderValidationDecorations maps and filters" {
    const allocator = std.testing.allocator;
    var settings = FakeSettings.init(allocator);
    defer settings.deinit();
    var options = ComputedEditorOptions.init();
    var changes: ChangeSet = undefined;

    try settings.set("editor.renderValidationDecorations", .{ .string = "on" });
    try std.testing.expect(applyViewSettings(&options, settings.reader(), null, null, &changes));
    try std.testing.expect(changes[@backingInt(EditorOption.renderValidationDecorations)]);
    try std.testing.expectEqual(editorOptions.RenderValidationDecorations.on, options.get(.renderValidationDecorations));
    try std.testing.expect(!editorOptions.filterValidationDecorations(options.interface()));

    try settings.set("editor.renderValidationDecorations", .{ .string = "off" });
    try std.testing.expect(applyViewSettings(&options, settings.reader(), null, null, &changes));
    try std.testing.expect(editorOptions.filterValidationDecorations(options.interface()));

    // `editable` filters exactly when the editor is read-only.
    try settings.set("editor.renderValidationDecorations", .{ .string = "editable" });
    try std.testing.expect(applyViewSettings(&options, settings.reader(), null, null, &changes));
    try std.testing.expect(!editorOptions.filterValidationDecorations(options.interface()));
    options.set(.readOnly, true);
    try std.testing.expect(editorOptions.filterValidationDecorations(options.interface()));
}

const UnicodeOptions = @import("../../common/services/unicodeTextModelHighlighter.zig").UnicodeHighlighterOptions;
// The workbench currently reports trusted workspaces and an English UI.
pub const default_unicode_options = UnicodeOptions{ .nonBasicASCII = false, .ambiguousCharacters = true, .invisibleCharacters = true, .includeComments = false, .includeStrings = true, .allowedLocales = &.{"en"} };
pub fn readUnicode(a: std.mem.Allocator, reader: Reader, language: ?[]const u8, resource: ?[]const u8) !UnicodeOptions {
    var result = default_unicode_options;
    inline for (.{ "nonBasicASCII", "ambiguousCharacters", "invisibleCharacters", "includeComments", "includeStrings" }) |name| {
        const key = "editor.unicodeHighlight." ++ name;
        if (readBool(reader, key, language, resource)) |v| {
            @field(result, name) = v;
        } else if (readString(reader, key, language, resource)) |v| {
            // The native workspace trust service currently trusts every workspace.
            if (std.mem.eql(u8, v, "inUntrustedWorkspace")) @field(result, name) = false;
        }
    }
    if (reader.get_value(reader.context, "editor.unicodeHighlight.allowedCharacters", language, resource)) |value| if (value.* == .object) {
        var points: std.ArrayList(u32) = .empty;
        var it = value.object.iterator();
        while (it.next()) |entry| {
            if (entry.value_ptr.* != .bool or !entry.value_ptr.bool) continue;
            const key = entry.key_ptr.*;
            if (key.len == 0) continue;
            const len = std.unicode.utf8ByteSequenceLength(key[0]) catch continue;
            if (len > key.len) continue;
            try points.append(a, std.unicode.utf8Decode(key[0..len]) catch continue);
        }
        result.allowedCodePoints = points.items;
    };
    if (reader.get_value(reader.context, "editor.unicodeHighlight.allowedLocales", language, resource)) |value| if (value.* == .object) {
        var locales: std.ArrayList([]const u8) = .empty;
        var it = value.object.iterator();
        while (it.next()) |entry| {
            if (entry.value_ptr.* != .bool or !entry.value_ptr.bool) continue;
            const name = entry.key_ptr.*;
            try locales.append(a, if (std.mem.eql(u8, name, "_os") or std.mem.eql(u8, name, "_vscode")) "en" else try a.dupe(u8, name));
        }
        result.allowedLocales = locales.items;
    };
    return result;
}
pub fn sameUnicode(a: UnicodeOptions, b: UnicodeOptions) bool {
    inline for (.{ "nonBasicASCII", "ambiguousCharacters", "invisibleCharacters", "includeComments", "includeStrings" }) |name| if (@field(a, name) != @field(b, name)) return false;
    if (!std.mem.eql(u32, a.allowedCodePoints, b.allowedCodePoints) or a.allowedLocales.len != b.allowedLocales.len) return false;
    for (a.allowedLocales, b.allowedLocales) |left, right| if (!std.mem.eql(u8, left, right)) return false;
    return true;
}
