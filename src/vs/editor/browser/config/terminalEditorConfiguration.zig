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
const browser_config = @import("./editorConfiguration.zig");
const text_model_mod = @import("../../common/model/textModel.zig");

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

fn readBool(reader: Reader, key: []const u8, language_id: ?[]const u8, resource: ?[]const u8) ?bool {
    const value = reader.get_value(reader.context, key, language_id, resource) orelse return null;
    return switch (value.*) {
        .bool => |inner| inner,
        else => null,
    };
}

pub fn formatOnType(reader: Reader, language_id: ?[]const u8, resource: ?[]const u8) bool {
    return readBool(reader, "editor.formatOnType", language_id, resource) orelse false;
}

pub fn readInt(reader: Reader, key: []const u8, language_id: ?[]const u8, resource: ?[]const u8) ?i64 {
    const value = reader.get_value(reader.context, key, language_id, resource) orelse return null;
    return switch (value.*) {
        .integer => |inner| inner,
        else => null,
    };
}

fn readString(reader: Reader, key: []const u8, language_id: ?[]const u8, resource: ?[]const u8) ?[]const u8 {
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

fn clampedInt(input: ?*const Value, default: i32, minimum: i32, maximum: i32) i32 {
    const value = input orelse return default;
    const number: f64 = switch (value.*) {
        .integer => |v| @floatFromInt(v),
        .float => |v| v,
        .number_string => |v| std.fmt.parseFloat(f64, v) catch return default,
        .string => |v| blk: {
            const trimmed = std.mem.trimStart(u8, v, " \t\r\n");
            if (trimmed.len == 0) return default;
            var end: usize = if (trimmed[0] == '-' or trimmed[0] == '+') 1 else 0;
            const start = end;
            while (end < trimmed.len and std.ascii.isDigit(trimmed[end])) end += 1;
            if (end == start) return default;
            break :blk std.fmt.parseFloat(f64, trimmed[0..end]) catch return default;
        },
        else => return default,
    };
    if (std.math.isNan(number)) return default;
    return @intFromFloat(@max(@as(f64, @floatFromInt(minimum)), @min(@as(f64, @floatFromInt(maximum)), number)));
}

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

fn mark(changed: *ChangeSet, comptime option: EditorOption, is_changed: bool) void {
    if (is_changed) changed[@backingInt(option)] = true;
}

/// Applies the view-level settings to `options` and fills `changed` with the
/// `EditorOption` entries that differ from the previous values. Returns true
/// when at least one mapped option changed.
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
        .{ .option = EditorOption.occurrencesHighlight, .value = occurrencesHighlight(reader, language_id, resource) },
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

    const on_type = formatOnType(reader, language_id, resource);
    const on_type_changed = options.get(.formatOnType) != on_type;
    mark(changed, .formatOnType, on_type_changed);
    any = any or on_type_changed;
    options.set(.formatOnType, on_type);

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
    if (readString(reader, "editor.multiCursorModifier", language_id, resource)) |text| {
        if (parseMultiCursorModifier(text)) |value| {
            const previous = options.get(.multiCursorModifier);
            mark(changed, .multiCursorModifier, previous != value);
            any = any or previous != value;
            options.set(.multiCursorModifier, value);
        }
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

    var options = ComputedEditorOptions.init();
    var changed: ChangeSet = undefined;
    const any = applyViewSettings(&options, settings.reader(), null, null, &changed);
    try std.testing.expect(any);
    try std.testing.expectEqual(RenderLineNumbersType.Relative, options.get(.lineNumbers).render_type);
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
