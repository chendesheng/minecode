// Port of `src/vs/base/common/themables.ts`.
//
// Terminal adaptation: the browser builds CSS class names from a `ThemeIcon`
// and lets the codicon stylesheet draw it. The cell renderer has no CSS, so
// only the ID grammar (including `~modifier`) and value equality are kept here;
// the terminal presentation resolves the icon to text.

const std = @import("std");

pub const ColorIdentifier = []const u8;
pub const IconIdentifier = []const u8;

pub const ThemeColor = struct {
    id: ColorIdentifier,
};

pub fn themeColorFromId(id: ColorIdentifier) ThemeColor {
    return .{ .id = id };
}

/// Upstream `ThemeIcon`. `color` is optional; an icon without a color uses the
/// control's foreground, exactly like the browser's inherited `color`.
pub const ThemeIcon = struct {
    id: IconIdentifier,
    color: ?ThemeColor = null,

    pub fn equals(a: ThemeIcon, b: ThemeIcon) bool {
        if (!std.mem.eql(u8, a.id, b.id)) return false;
        if (a.color == null or b.color == null) return a.color == null and b.color == null;
        return std.mem.eql(u8, a.color.?.id, b.color.?.id);
    }
};

/// Upstream `ThemeIcon.iconNameExpression` and
/// `iconModifierExpression`, matched without a regular-expression engine:
/// `[A-Za-z0-9-]+` optionally followed by `~[A-Za-z]+`.
pub const IconName = struct {
    name: []const u8,
    /// Modifier without the leading `~`, or null when absent.
    modifier: ?[]const u8,
};

fn isNameCharacter(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '-';
}

fn isModifierCharacter(c: u8) bool {
    return std.ascii.isAlphabetic(c);
}

/// Parses the upstream icon ID grammar. Returns null when the ID does not
/// match, mirroring the browser's `ThemeIconIdRegex` failure path.
pub fn parseIconName(id: []const u8) ?IconName {
    const tilde = std.mem.indexOfScalar(u8, id, '~');
    const name = if (tilde) |index| id[0..index] else id;
    if (name.len == 0) return null;
    for (name) |c| if (!isNameCharacter(c)) return null;

    if (tilde) |index| {
        const modifier = id[index + 1 ..];
        if (modifier.len == 0) return null;
        for (modifier) |c| if (!isModifierCharacter(c)) return null;
        if (std.mem.indexOfScalar(u8, modifier, '~') != null) return null;
        return .{ .name = name, .modifier = modifier };
    }
    return .{ .name = name, .modifier = null };
}

/// Upstream `ThemeIcon.asClassNameArray`, except that a malformed ID yields the
/// fallback class for `error` without importing the codicon catalog.
pub fn asClassNameArray(allocator: std.mem.Allocator, icon: ThemeIcon) !std.ArrayList([]const u8) {
    var classes: std.ArrayList([]const u8) = .empty;
    errdefer classes.deinit(allocator);
    const parsed = parseIconName(icon.id) orelse {
        try classes.appendSlice(allocator, &.{ "codicon", "codicon-error" });
        return classes;
    };
    try classes.append(allocator, "codicon");
    const name = try std.fmt.allocPrint(allocator, "codicon-{s}", .{parsed.name});
    errdefer allocator.free(name);
    try classes.append(allocator, name);
    if (parsed.modifier) |modifier| {
        const modifier_class = try std.fmt.allocPrint(allocator, "codicon-modifier-{s}", .{modifier});
        errdefer allocator.free(modifier_class);
        try classes.append(allocator, modifier_class);
    }
    return classes;
}

test "parseIconName accepts the upstream grammar" {
    const plain = parseIconName("codicon-lightbulb").?;
    try std.testing.expectEqualStrings("codicon-lightbulb", plain.name);
    try std.testing.expectEqual(@as(?[]const u8, null), plain.modifier);

    const spinning = parseIconName("sync~spin").?;
    try std.testing.expectEqualStrings("sync", spinning.name);
    try std.testing.expectEqualStrings("spin", spinning.modifier.?);
}

test "parseIconName rejects malformed ids" {
    try std.testing.expectEqual(@as(?IconName, null), parseIconName(""));
    try std.testing.expectEqual(@as(?IconName, null), parseIconName("a/b"));
    try std.testing.expectEqual(@as(?IconName, null), parseIconName("a_b"));
    try std.testing.expectEqual(@as(?IconName, null), parseIconName("sync~"));
    try std.testing.expectEqual(@as(?IconName, null), parseIconName("sync~sp1n"));
    try std.testing.expectEqual(@as(?IconName, null), parseIconName("sync~spin~fast"));
}

test "ThemeIcon equality keeps the optional color" {
    const a = ThemeIcon{ .id = "lightbulb" };
    try std.testing.expect(a.equals(.{ .id = "lightbulb" }));
    try std.testing.expect(!a.equals(.{ .id = "lightbulb", .color = themeColorFromId("icon.foreground") }));
    try std.testing.expect((ThemeIcon{ .id = "x", .color = themeColorFromId("a") }).equals(.{ .id = "x", .color = themeColorFromId("a") }));
    try std.testing.expect(!(ThemeIcon{ .id = "x", .color = themeColorFromId("a") }).equals(.{ .id = "x", .color = themeColorFromId("b") }));
}

test "asClassNameArray mirrors the browser classes" {
    var classes = try asClassNameArray(std.testing.allocator, .{ .id = "sync~spin" });
    defer {
        for (classes.items[1..]) |class| std.testing.allocator.free(class);
        classes.deinit(std.testing.allocator);
    }
    try std.testing.expectEqual(@as(usize, 3), classes.items.len);
    try std.testing.expectEqualStrings("codicon", classes.items[0]);
    try std.testing.expectEqualStrings("codicon-sync", classes.items[1]);
    try std.testing.expectEqualStrings("codicon-modifier-spin", classes.items[2]);

    var invalid = try asClassNameArray(std.testing.allocator, .{ .id = "bad/id" });
    defer invalid.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("codicon", invalid.items[0]);
    try std.testing.expectEqualStrings("codicon-error", invalid.items[1]);
}
