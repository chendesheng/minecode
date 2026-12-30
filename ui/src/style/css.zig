//! Class styles for the terminal UI.
//!
//! There is no CSS parser and no selector engine. A class name is an integer
//! index into the document's array-backed stylesheet; `addClass` passes only
//! that name. A `*_css.zig` port defines an enum of class IDs plus the style
//! declarations for them and registers the sheet on the document.

const std = @import("std");
const style_mod = @import("style.zig");

pub const Style = style_mod.Style;
pub const ComputedStyle = style_mod.ComputedStyle;

/// A batch of class styles. Styles are copied into the document; the slice may
/// be temporary (for example a themed stack array). With a `base`, the styles
/// occupy `base .. base + styles.len`; without one they are appended.
pub const Sheet = struct {
    base: ?u16 = null,
    styles: []const Style,
};

/// The document stylesheet: a dense array where the class ID is the index.
/// Lookup is one bounds-checked index; there is no hash map. Each entry stores
/// a packed `StoredStyle` alongside its precomputed `StyleMask` so cascade
/// skips untouched property groups on every class application.
pub const StyleTable = struct {
    styles: std.ArrayList(style_mod.StoredStyle) = .empty,
    masks: std.ArrayList(style_mod.StyleMask) = .empty,

    pub fn deinit(self: *StyleTable, allocator: std.mem.Allocator) void {
        self.styles.deinit(allocator);
        self.masks.deinit(allocator);
    }

    /// Appends one style and returns its class ID.
    pub fn addStyle(self: *StyleTable, allocator: std.mem.Allocator, style: Style) !u16 {
        var one = [_]Style{style};
        return self.register(allocator, .{ .styles = &one });
    }

    /// Copies a sheet into the array and returns its base class ID. Without a
    /// base the sheet is appended; with a base it overwrites that range and
    /// grows with empty declarations when needed.
    pub fn register(self: *StyleTable, allocator: std.mem.Allocator, sheet: Sheet) !u16 {
        const start: usize = if (sheet.base) |base| base else self.styles.items.len;
        const end = start + sheet.styles.len;
        if (end > @as(usize, std.math.maxInt(u16)) + 1) return error.ClassIdOverflow;

        try self.styles.ensureTotalCapacity(allocator, end);
        try self.masks.ensureTotalCapacity(allocator, end);
        while (self.styles.items.len < end) {
            self.styles.appendAssumeCapacity(.{});
            self.masks.appendAssumeCapacity(.{});
        }
        for (sheet.styles, 0..) |decl, i| {
            self.styles.items[start + i] = style_mod.StoredStyle.fromStyle(decl);
            self.masks.items[start + i] = decl.computeMask();
        }
        return @intCast(start);
    }

    /// The declaration for `id`, or null when no class occupies that index.
    pub fn get(self: *const StyleTable, id: u16) ?Style {
        if (id >= self.styles.items.len) return null;
        return self.styles.items[id].toStyle();
    }

    pub inline fn getStored(self: *const StyleTable, id: u16) ?struct { style: *const style_mod.StoredStyle, mask: style_mod.StyleMask } {
        if (id >= self.styles.items.len) return null;
        return .{ .style = &self.styles.items[id], .mask = self.masks.items[id] };
    }
};

/// Converts a class name enum (or a plain integer) to its stored ID.
pub fn classId(value: anytype) u16 {
    return switch (@typeInfo(@TypeOf(value))) {
        .@"enum" => @intCast(@backingInt(value)),
        .int, .comptime_int => @intCast(value),
        else => @compileError("class name must be an enum or integer"),
    };
}

/// Merges class declarations in list order, skipping IDs with no rule.
pub fn mergeClasses(table: *const StyleTable, classes: anytype) Style {
    var result = Style{};
    for (classes) |class| {
        const id = classId(class);
        if (table.get(id)) |declaration| result = Style.merge(result, declaration);
    }
    return result;
}

/// Cascade for one element: classes in order, inline declaration last, then
/// resolve inherited and initial values against the parent.
pub fn resolveElementStyle(
    parent: ComputedStyle,
    table: *const StyleTable,
    classes: anytype,
    inline_style: Style,
    default_display: style_mod.Display,
) ComputedStyle {
    return resolveElementStylePtr(&parent, table, classes, &inline_style, default_display);
}

/// Pointer-based element cascade avoiding intermediate `Style.merge` copies.
pub fn resolveElementStylePtr(
    parent: *const ComputedStyle,
    table: *const StyleTable,
    classes: anytype,
    inline_style: *const Style,
    default_display: style_mod.Display,
) ComputedStyle {
    return resolveElementStyleMasked(
        parent,
        table,
        classes,
        inline_style,
        inline_style.computeMask(),
        default_display,
    );
}

/// Element cascade using an optional inline style pointer and precomputed group mask.
pub fn resolveElementStyleMasked(
    parent: *const ComputedStyle,
    table: *const StyleTable,
    classes: anytype,
    inline_style: ?*const Style,
    mask: style_mod.StyleMask,
    default_display: style_mod.Display,
) ComputedStyle {
    const initial = ComputedStyle.initialFromParent(parent, default_display);
    return applyElementStyle(initial, table, classes, inline_style, mask);
}

/// Cascade class styles over the user-agent defaults for an element.
pub fn applyClasses(initial: ComputedStyle, table: *const StyleTable, classes: anytype) ComputedStyle {
    return applyClassesWithMetrics(initial, table, classes, .{});
}

pub fn applyClassesWithMetrics(initial: ComputedStyle, table: *const StyleTable, classes: anytype, metrics: style_mod.ViewportMetrics) ComputedStyle {
    var result = initial;
    for (classes) |class| {
        const id = classId(class);
        if (table.getStored(id)) |entry| entry.style.applyToMaskedWithMetrics(entry.mask, &result, metrics);
    }
    return result;
}

/// Cascade authored styles over the user-agent defaults for an element.
pub fn applyElementStyle(initial: ComputedStyle, table: *const StyleTable, classes: anytype, inline_style: ?*const Style, mask: style_mod.StyleMask) ComputedStyle {
    var result = applyClasses(initial, table, classes);
    if (inline_style) |style_ptr| style_ptr.applyToMasked(mask, &result);
    return result;
}

/// Lightweight single-property `display` resolution (non-inherited).
pub fn resolveDisplay(
    table: *const StyleTable,
    classes: []const u16,
    inline_style: *const Style,
    default_display: style_mod.Display,
) style_mod.Display {
    return resolveDisplayFrom(table, classes, inline_style.display, default_display);
}

pub inline fn resolveDisplayFrom(
    table: *const StyleTable,
    classes: []const u16,
    inline_display: ?style_mod.Display,
    default_display: style_mod.Display,
) style_mod.Display {
    if (inline_display) |display| return display;
    if (classes.len == 0) return default_display;
    var i = classes.len;
    while (i > 0) {
        i -= 1;
        if (table.getStored(classes[i])) |entry| {
            if (entry.mask.display) {
                if (entry.style.declaredDisplay()) |display| return display;
            }
        }
    }
    return default_display;
}

/// Lightweight single-property `visibility` lookup for one element (returns
/// null when unspecified so the caller inherits from the parent).
pub fn resolveOwnVisibility(
    table: *const StyleTable,
    classes: []const u16,
    inline_style: *const Style,
) ?style_mod.Visibility {
    return resolveOwnVisibilityFrom(table, classes, inline_style.visibility);
}

pub inline fn resolveOwnVisibilityFrom(
    table: *const StyleTable,
    classes: []const u16,
    inline_visibility: ?style_mod.Visibility,
) ?style_mod.Visibility {
    if (inline_visibility) |visibility| return visibility;
    if (classes.len == 0) return null;
    var i = classes.len;
    while (i > 0) {
        i -= 1;
        if (table.getStored(classes[i])) |entry| {
            if (entry.mask.display) {
                if (entry.style.declaredVisibility()) |visibility| return visibility;
            }
        }
    }
    return null;
}

/// Lightweight single-property `user-select` lookup for one element (returns
/// null when unspecified so the caller inherits from the parent).
pub inline fn resolveOwnUserSelect(
    table: *const StyleTable,
    classes: []const u16,
    inline_user_select: ?style_mod.UserSelect,
) ?style_mod.UserSelect {
    if (inline_user_select) |user_select| return user_select;
    if (classes.len == 0) return null;
    var i = classes.len;
    while (i > 0) {
        i -= 1;
        if (table.getStored(classes[i])) |entry| {
            if (entry.mask.other) {
                if (entry.style.declaredUserSelect()) |user_select| return user_select;
            }
        }
    }
    return null;
}
