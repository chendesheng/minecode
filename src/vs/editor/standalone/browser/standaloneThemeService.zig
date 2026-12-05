// Editor standalone syntax theme loader.
//
// Loads VS Code's bundled Dark+ token colors into the editor `TokenTheme` and
// publishes its frozen color map to `TokenizationRegistry`. Workbench theme
// discovery, file loading and the TextMate raw theme installation belong to
// `src/vs/workbench/services/themes/browser/syntaxTheme.zig`; this file keeps
// the standalone editor path and its bundled-assets fallback.

const std = @import("std");
const Allocator = std.mem.Allocator;
const assets = @import("vscode-syntax");
const tm_theme = @import("vscode_textmate").theme;
const tokenization = @import("../../common/languages/supports/tokenization.zig");
const TokenTheme = tokenization.TokenTheme;
const ITokenThemeRule = tokenization.ITokenThemeRule;
const stripJsonc = @import("../../../platform/configuration/common/configurationModels.zig").stripJsonc;
const TokenizationRegistry = @import("../../common/tokenizationRegistry.zig").TokenizationRegistry;
const Color = @import("../../../base/common/color.zig").Color;

pub const SyntaxTheme = struct {
    theme: TokenTheme = undefined,
    io: std.Io = undefined,

    pub fn init(self: *SyntaxTheme, allocator: Allocator, io: std.Io) !void {
        self.io = io;
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const scratch = arena.allocator();

        var rules = std.array_list.Managed(ITokenThemeRule).init(scratch);
        var tm_settings = std.array_list.Managed(tm_theme.RawThemeSetting).init(scratch);
        var colors: std.json.ObjectMap = .empty;
        try appendTheme(scratch, "dark_plus.json", &rules, &tm_settings, &colors, 0);

        const foreground = colorString(colors, "editor.foreground") orelse "#D4D4D4";
        const background = colorString(colors, "editor.background") orelse "#1E1E1E";
        try rules.append(.{ .token = "", .foreground = foreground, .background = background });

        try self.installTheme(allocator, scratch, rules.items, &tm_settings);
    }

    fn installTheme(
        self: *SyntaxTheme,
        allocator: Allocator,
        scratch: Allocator,
        rules: []const ITokenThemeRule,
        tm_settings: *std.array_list.Managed(tm_theme.RawThemeSetting),
    ) !void {
        self.theme = try TokenTheme.createFromRawTokenTheme(allocator, rules, &.{});
        errdefer self.theme.deinit();
        try self.publishTheme(scratch, tm_settings);
    }

    fn publishTheme(
        self: *SyntaxTheme,
        scratch: Allocator,
        tm_settings: *std.array_list.Managed(tm_theme.RawThemeSetting),
    ) !void {
        // Ensure every color referenced by TextMate rules is present in the
        // editor's frozen color map so `vscode_textmate` assigns the exact
        // same ColorIds that `TokenizationRegistry` paints.
        for (tm_settings.items) |*setting| {
            if (setting.settings.foreground) |hex| {
                _ = self.theme.addTokenColor(hex) catch {
                    setting.settings.foreground = null;
                };
            }
            if (setting.settings.background) |hex| {
                _ = self.theme.addTokenColor(hex) catch {
                    setting.settings.background = null;
                };
            }
        }
        _ = scratch;
        const colors = self.theme.getColorMap();
        tokenization.setActiveTokenTheme(self.io, &self.theme);
        TokenizationRegistry.instance.setColorMap(colors);
    }

    pub fn deinit(self: *SyntaxTheme) void {
        tokenization.deinitActiveTokenTheme(self.io, &self.theme);
        TokenizationRegistry.instance.clearColorMap();
        self.theme = undefined;
    }
};

fn formatHex6(allocator: Allocator, color: Color) ![]const u8 {
    const digits = "0123456789ABCDEF";
    const result = try allocator.alloc(u8, 7);
    result[0] = '#';
    result[1] = digits[color.r >> 4];
    result[2] = digits[color.r & 0xF];
    result[3] = digits[color.g >> 4];
    result[4] = digits[color.g & 0xF];
    result[5] = digits[color.b >> 4];
    result[6] = digits[color.b & 0xF];
    return result;
}

/// Normalizes `#RGB`, `#RGBA`, `#RRGGBB`, `#RRGGBBAA`, or `RRGGBB` to the
/// 6-digit uppercase `#RRGGBB` format indexed by `TokenTheme`'s color map.
fn normalizeHex6(allocator: Allocator, raw: ?[]const u8) !?[]const u8 {
    const value = raw orelse return null;
    const color = Color.fromHex(value) catch return null;
    return try formatHex6(allocator, color);
}

fn colorString(colors: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const value = colors.get(key) orelse return null;
    if (value != .string) return null;
    return value.string;
}

fn appendTheme(
    allocator: Allocator,
    name: []const u8,
    rules: *std.array_list.Managed(ITokenThemeRule),
    tm_settings: *std.array_list.Managed(tm_theme.RawThemeSetting),
    colors: *std.json.ObjectMap,
    depth: usize,
) !void {
    if (depth > 8) return;
    const data = assets.themeData(name) orelse return;
    const sanitized = try stripJsonc(allocator, data);
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, allocator, sanitized, .{}) catch return;
    if (parsed != .object) return;
    const object = parsed.object;

    if (object.get("include")) |include| {
        if (include == .string) {
            try appendTheme(allocator, std.fs.path.basename(include.string), rules, tm_settings, colors, depth + 1);
        }
    }

    if (object.get("colors")) |value| {
        if (value == .object) {
            var iterator = value.object.iterator();
            while (iterator.next()) |entry| {
                try colors.put(allocator, entry.key_ptr.*, entry.value_ptr.*);
            }
        }
    }

    if (object.get("tokenColors")) |value| {
        if (value == .array) {
            for (value.array.items) |item| try appendRule(allocator, item, rules, tm_settings);
        }
    }
}

fn appendRule(
    allocator: Allocator,
    item: std.json.Value,
    rules: *std.array_list.Managed(ITokenThemeRule),
    tm_settings: *std.array_list.Managed(tm_theme.RawThemeSetting),
) !void {
    if (item != .object) return;
    const object = item.object;
    const settings_value = object.get("settings") orelse return;
    if (settings_value != .object) return;
    const settings = settings_value.object;

    var foreground: ?[]const u8 = null;
    var background: ?[]const u8 = null;
    var font_style: ?[]const u8 = null;
    if (settings.get("foreground")) |value| {
        if (value == .string) foreground = value.string;
    }
    if (settings.get("background")) |value| {
        if (value == .string) background = value.string;
    }
    if (settings.get("fontStyle")) |value| {
        if (value == .string) font_style = value.string;
    }
    const norm_fg = try normalizeHex6(allocator, foreground);
    const norm_bg = try normalizeHex6(allocator, background);

    const scopes_value = object.get("scope") orelse {
        try rules.append(.{
            .token = "",
            .foreground = foreground,
            .background = background,
            .fontStyle = font_style,
        });
        try tm_settings.append(.{
            .scope = null,
            .settings = .{
                .foreground = norm_fg,
                .background = norm_bg,
                .font_style = font_style,
            },
        });
        return;
    };

    switch (scopes_value) {
        .string => |scope| {
            try appendScopes(allocator, scope, rules, foreground, background, font_style);
            try tm_settings.append(.{
                .scope = .{ .single = scope },
                .settings = .{
                    .foreground = norm_fg,
                    .background = norm_bg,
                    .font_style = font_style,
                },
            });
        },
        .array => |array| {
            var scope_list: std.ArrayList([]const u8) = .empty;
            for (array.items) |value| {
                if (value == .string) {
                    try appendScopes(allocator, value.string, rules, foreground, background, font_style);
                    try scope_list.append(allocator, value.string);
                }
            }
            if (scope_list.items.len > 0) {
                try tm_settings.append(.{
                    .scope = .{ .list = try scope_list.toOwnedSlice(allocator) },
                    .settings = .{
                        .foreground = norm_fg,
                        .background = norm_bg,
                        .font_style = font_style,
                    },
                });
            }
        },
        else => {},
    }
}

fn appendScopes(
    allocator: Allocator,
    scopes: []const u8,
    rules: *std.array_list.Managed(ITokenThemeRule),
    foreground: ?[]const u8,
    background: ?[]const u8,
    font_style: ?[]const u8,
) !void {
    var iterator = std.mem.splitScalar(u8, scopes, ',');
    while (iterator.next()) |part| {
        var selector = std.mem.trim(u8, part, " \t\r\n");
        if (selector.len == 0) continue;

        // `target - excluded`: the ported trie has no exclusion support, so
        // keep the target selector.
        if (std.mem.indexOf(u8, selector, " - ")) |index| {
            selector = std.mem.trim(u8, selector[0..index], " \t\r\n");
        }
        // `parent target`: the trie matches one scope, so keep the target.
        if (std.mem.lastIndexOfScalar(u8, selector, ' ')) |index| {
            selector = std.mem.trim(u8, selector[index + 1 ..], " \t\r\n");
        }
        if (selector.len == 0) continue;

        try rules.append(.{
            .token = try allocator.dupe(u8, selector),
            .foreground = foreground,
            .background = background,
            .fontStyle = font_style,
        });
    }
}

test "syntax theme: dark+ token colors resolve" {
    var theme: SyntaxTheme = undefined;
    try theme.init(std.testing.allocator, std.testing.io);
    defer theme.deinit();

    const colors = theme.theme.getColorMap();
    const comment = colors[theme.theme._match("comment.line.double-slash.zig").getForeground()];
    try std.testing.expectEqual(@as(u8, 106), comment.r);
    try std.testing.expectEqual(@as(u8, 153), comment.g);
    try std.testing.expectEqual(@as(u8, 85), comment.b);

    const inline_rule = colors[theme.theme._match("markup.inline.raw.string.markdown").getForeground()];
    try std.testing.expectEqual(@as(u8, 0xCE), inline_rule.r);
    try std.testing.expectEqual(@as(u8, 0x91), inline_rule.g);
    try std.testing.expectEqual(@as(u8, 0x78), inline_rule.b);
}
