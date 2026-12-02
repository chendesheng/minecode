// Port of `src/vs/platform/theme/common/iconRegistry.ts`.
//
// Terminal adaptation: the JSON-schema contributions, the platform registry
// singleton and the localized common-icon registrations are not ported. What
// remains is the owned registry every contribution receives explicitly:
// catalog seeding, duplicate-registration semantics, lookup/enumeration,
// deregistration, icon fonts and the change event.
//
// Ownership: registration IDs and descriptions are copied into the registry.
// Icon definitions borrow their font character (the generated catalog and the
// active product icon theme own those strings), matching upstream, which keeps
// the definition value in the contribution.

const std = @import("std");
const Allocator = std.mem.Allocator;

const Emitter = @import("../../../base/common/event.zig").Emitter;
const themables = @import("../../../base/common/themables.zig");
const codicons = @import("../../../base/common/codicons.zig");

pub const ThemeIcon = themables.ThemeIcon;

pub const IconFontSource = struct {
    location: []const u8,
    format: []const u8,
};

pub const IconFontDefinition = struct {
    weight: ?[]const u8 = null,
    style: ?[]const u8 = null,
    src: []const IconFontSource = &.{},
};

pub const IconFont = struct {
    id: []const u8,
    definition: IconFontDefinition,
};

pub const IconDefinition = struct {
    /// Null means the default codicon font, like upstream.
    font: ?IconFont = null,
    /// The upstream CSS escape (for example `\ea61`). Product icon themes use
    /// the same representation, so the registry keeps it as text.
    font_character: []const u8,
};

pub const IconDefaults = union(enum) {
    theme_icon: ThemeIcon,
    definition: IconDefinition,
};

pub const IconContribution = struct {
    id: []const u8,
    description: ?[]const u8,
    defaults: IconDefaults,

    /// Upstream `IconContribution.getDefinition`: follow `ThemeIcon` defaults
    /// until a concrete `IconDefinition` is reached. A missing reference yields
    /// no definition.
    pub fn getDefinition(contribution: *const IconContribution, registry: *const IIconRegistry) ?IconDefinition {
        var defaults = contribution.defaults;
        while (true) {
            switch (defaults) {
                .definition => |definition| return definition,
                .theme_icon => |icon| {
                    const referenced = registry.get_icon(registry.context, icon.id) orelse return null;
                    defaults = referenced.defaults;
                },
            }
        }
    }
};

pub const IIconRegistry = struct {
    context: *anyopaque,
    on_did_change: *const fn (context: *anyopaque) *Emitter(void),
    register_icon: *const fn (context: *anyopaque, id: []const u8, defaults: IconDefaults, description: ?[]const u8) anyerror!ThemeIcon,
    deregister_icon: *const fn (context: *anyopaque, id: []const u8) anyerror!void,
    get_icons: *const fn (context: *anyopaque) []const *IconContribution,
    get_icon: *const fn (context: *anyopaque, id: []const u8) ?*const IconContribution,
    register_icon_font: *const fn (context: *anyopaque, id: []const u8, definition: IconFontDefinition) anyerror!*const IconFont,
    deregister_icon_font: *const fn (context: *anyopaque, id: []const u8) void,
    get_icon_font: *const fn (context: *anyopaque, id: []const u8) ?*const IconFont,
};

pub const IconRegistry = struct {
    allocator: Allocator,
    icons_by_id: std.StringHashMap(*IconContribution),
    icon_order: std.array_list.Managed(*IconContribution),
    icon_fonts_by_id: std.StringHashMap(*IconFont),
    on_did_change: Emitter(void),

    pub fn init(allocator: Allocator) IconRegistry {
        return .{
            .allocator = allocator,
            .icons_by_id = std.StringHashMap(*IconContribution).init(allocator),
            .icon_order = std.array_list.Managed(*IconContribution).init(allocator),
            .icon_fonts_by_id = std.StringHashMap(*IconFont).init(allocator),
            .on_did_change = Emitter(void).init(allocator),
        };
    }

    pub fn deinit(self: *IconRegistry) void {
        for (self.icon_order.items) |contribution| {
            self.allocator.free(contribution.id);
            if (contribution.description) |description| self.allocator.free(description);
            self.allocator.destroy(contribution);
        }
        self.icon_order.deinit();
        self.icons_by_id.deinit();
        var fonts = self.icon_fonts_by_id.valueIterator();
        while (fonts.next()) |font| {
            self.allocator.free(font.*.id);
            self.allocator.destroy(font.*);
        }
        self.icon_fonts_by_id.deinit();
        self.on_did_change.deinit();
    }

    pub fn interface(self: *IconRegistry) IIconRegistry {
        return .{
            .context = self,
            .on_did_change = struct {
                fn run(context: *anyopaque) *Emitter(void) {
                    const registry: *IconRegistry = @ptrCast(@alignCast(context));
                    return &registry.on_did_change;
                }
            }.run,
            .register_icon = struct {
                fn run(context: *anyopaque, id: []const u8, defaults: IconDefaults, description: ?[]const u8) anyerror!ThemeIcon {
                    const registry: *IconRegistry = @ptrCast(@alignCast(context));
                    return registry.registerIcon(id, defaults, description);
                }
            }.run,
            .deregister_icon = struct {
                fn run(context: *anyopaque, id: []const u8) anyerror!void {
                    const registry: *IconRegistry = @ptrCast(@alignCast(context));
                    return registry.deregisterIcon(id);
                }
            }.run,
            .get_icons = struct {
                fn run(context: *anyopaque) []const *IconContribution {
                    const registry: *IconRegistry = @ptrCast(@alignCast(context));
                    return registry.getIcons();
                }
            }.run,
            .get_icon = struct {
                fn run(context: *anyopaque, id: []const u8) ?*const IconContribution {
                    const registry: *IconRegistry = @ptrCast(@alignCast(context));
                    return registry.getIcon(id);
                }
            }.run,
            .register_icon_font = struct {
                fn run(context: *anyopaque, id: []const u8, definition: IconFontDefinition) anyerror!*const IconFont {
                    const registry: *IconRegistry = @ptrCast(@alignCast(context));
                    return registry.registerIconFont(id, definition);
                }
            }.run,
            .deregister_icon_font = struct {
                fn run(context: *anyopaque, id: []const u8) void {
                    const registry: *IconRegistry = @ptrCast(@alignCast(context));
                    registry.deregisterIconFont(id);
                }
            }.run,
            .get_icon_font = struct {
                fn run(context: *anyopaque, id: []const u8) ?*const IconFont {
                    const registry: *IconRegistry = @ptrCast(@alignCast(context));
                    return registry.getIconFont(id);
                }
            }.run,
        };
    }

    /// Upstream `registerIcon`. A duplicate registration returns the existing
    /// icon and keeps its original defaults; a missing description is filled
    /// and announced with the change event.
    pub fn registerIcon(
        self: *IconRegistry,
        id: []const u8,
        defaults: IconDefaults,
        description: ?[]const u8,
    ) !ThemeIcon {
        if (self.icons_by_id.get(id)) |existing| {
            if (description) |new_description| {
                if (existing.description == null) {
                    existing.description = try self.allocator.dupe(u8, new_description);
                    try self.on_did_change.fire({});
                }
            }
            return .{ .id = existing.id };
        }

        const contribution = try self.allocator.create(IconContribution);
        errdefer self.allocator.destroy(contribution);
        const id_copy = try self.allocator.dupe(u8, id);
        errdefer self.allocator.free(id_copy);
        const description_copy = if (description) |value| try self.allocator.dupe(u8, value) else null;
        errdefer if (description_copy) |value| self.allocator.free(value);
        contribution.* = .{
            .id = id_copy,
            .description = description_copy,
            .defaults = defaults,
        };
        try self.icons_by_id.put(contribution.id, contribution);
        errdefer _ = self.icons_by_id.remove(contribution.id);
        try self.icon_order.append(contribution);
        errdefer _ = self.icon_order.pop();
        try self.on_did_change.fire({});
        return .{ .id = contribution.id };
    }

    pub fn deregisterIcon(self: *IconRegistry, id: []const u8) !void {
        if (self.icons_by_id.fetchRemove(id)) |entry| {
            const contribution = entry.value;
            for (self.icon_order.items, 0..) |item, index| {
                if (item == contribution) {
                    _ = self.icon_order.orderedRemove(index);
                    break;
                }
            }
            self.allocator.free(contribution.id);
            if (contribution.description) |description| self.allocator.free(description);
            self.allocator.destroy(contribution);
        }
        try self.on_did_change.fire({});
    }

    pub fn getIcons(self: *const IconRegistry) []const *IconContribution {
        return self.icon_order.items;
    }

    pub fn getIcon(self: *const IconRegistry, id: []const u8) ?*const IconContribution {
        return self.icons_by_id.get(id);
    }

    /// Upstream `IconRegistry.registerIconFont`: an existing ID wins.
    pub fn registerIconFont(self: *IconRegistry, id: []const u8, definition: IconFontDefinition) !*const IconFont {
        if (self.icon_fonts_by_id.get(id)) |existing| return existing;
        const font = try self.allocator.create(IconFont);
        errdefer self.allocator.destroy(font);
        const id_copy = try self.allocator.dupe(u8, id);
        errdefer self.allocator.free(id_copy);
        font.* = .{ .id = id_copy, .definition = definition };
        try self.icon_fonts_by_id.put(font.id, font);
        errdefer _ = self.icon_fonts_by_id.remove(font.id);
        try self.on_did_change.fire({});
        return font;
    }

    /// Upstream `deregisterIconFont` does not fire the change event.
    pub fn deregisterIconFont(self: *IconRegistry, id: []const u8) void {
        if (self.icon_fonts_by_id.fetchRemove(id)) |entry| {
            self.allocator.free(entry.value.id);
            self.allocator.destroy(entry.value);
        }
    }

    pub fn getIconFont(self: *const IconRegistry, id: []const u8) ?*const IconFont {
        return self.icon_fonts_by_id.get(id);
    }

    /// Upstream `initialize`: seed every codicon (library and derived) in the
    /// font-character table as an icon contribution. Features can then refer to
    /// a codicon by ID as their default.
    pub fn seedCatalog(self: *IconRegistry) !void {
        for (codicons.getCodiconFontCharacters()) |entry| {
            _ = try self.registerIcon(entry.id, .{ .definition = .{ .font_character = entry.text } }, null);
        }
    }
};

/// Decodes an upstream font character. Codicons and product icon themes use a
/// CSS escape such as `\ea61`; a literal character is also accepted. Returns
/// null for a malformed escape or invalid UTF-8.
pub fn parseFontCharacter(font_character: []const u8) ?u21 {
    if (font_character.len == 0) return null;
    if (font_character[0] == '\\') {
        const hex = font_character[1..];
        if (hex.len == 0 or hex.len > 6) return null;
        const codepoint = std.fmt.parseInt(u21, hex, 16) catch return null;
        return if (std.unicode.utf8ValidCodepoint(codepoint)) codepoint else null;
    }
    var view = std.unicode.Utf8View.init(font_character) catch return null;
    var iterator = view.iterator();
    const first = iterator.nextCodepoint() orelse return null;
    if (iterator.nextCodepoint() != null) return null;
    return first;
}
