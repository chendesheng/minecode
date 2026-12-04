// Port of `vscode-markdown-languageservice/src/types/documentLink.ts`.
//
// Native adaptation: all values borrow from the computation arena. `URI` is the
// service's arena-backed value type instead of `vscode-uri`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const uri_mod = @import("../util/uri.zig");
const URI = uri_mod.URI;
const position_mod = @import("position.zig");
const Position = position_mod.Position;
const range_mod = @import("range.zig");
const Range = range_mod.Range;
const slugify_mod = @import("../../../../../../../../editor/common/markdown/slugify.zig");

pub const HrefKind = enum { external, internal, reference };

pub const ExternalHref = struct {
    uri: URI,
};

pub const InternalHref = struct {
    path: URI,
    fragment: []const u8,
};

pub const ReferenceHref = struct {
    ref: []const u8,
};

pub const LinkHref = union(HrefKind) {
    external: ExternalHref,
    internal: InternalHref,
    reference: ReferenceHref,
};

pub const MdLinkSource = struct {
    /// Full range of the link.
    range: Range,
    /// File where the link is defined.
    resource: URI,
    /// Range of the entire link target, including delimiters.
    target_range: Range,
    /// Original href text (without angle brackets).
    href_text: []const u8,
    /// Original path portion of the href, without the fragment.
    href_path_text: []const u8,
    /// Range of the href path plus fragment.
    href_range: Range,
    /// Range of the fragment text after `#`, when present.
    href_fragment_range: ?Range = null,
    is_angle_bracket_link: bool = false,
    is_html_link: bool = false,
    title_range: ?Range = null,
};

pub const MdLinkKind = enum { link, definition, auto_link };

pub const MdInlineLink = struct {
    source: MdLinkSource,
    href: LinkHref,
};

pub const MdLinkDefinition = struct {
    source: MdLinkSource,
    ref_text: []const u8,
    ref_range: Range,
    href: LinkHref,
};

pub const MdAutoLink = struct {
    source: MdLinkSource,
    href: ExternalHref,
};

pub const MdLink = union(MdLinkKind) {
    link: MdInlineLink,
    definition: MdLinkDefinition,
    auto_link: MdAutoLink,

    pub fn kind(self: MdLink) MdLinkKind {
        return std.meta.activeTag(self);
    }

    pub fn source(self: *const MdLink) *const MdLinkSource {
        return switch (self.*) {
            .link => |*value| &value.source,
            .definition => |*value| &value.source,
            .auto_link => |*value| &value.source,
        };
    }
};

/// Normalize a reference label for case-insensitive lookup.
pub fn normalizeReference(arena: Allocator, ref: []const u8) ![]const u8 {
    const trimmed = std.mem.trim(u8, ref, " \t\r\n");
    return slugify_mod.lowercase(arena, trimmed);
}

pub const LinkDefinitionSet = struct {
    allocator: Allocator,
    map: std.StringHashMapUnmanaged(*const MdLinkDefinition) = .empty,

    pub fn init(allocator: Allocator) LinkDefinitionSet {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *LinkDefinitionSet) void {
        var key_iterator = self.map.keyIterator();
        while (key_iterator.next()) |key| self.allocator.free(key.*);
        self.map.deinit(self.allocator);
    }

    pub fn add(self: *LinkDefinitionSet, definition: *const MdLinkDefinition) !void {
        const key = try normalizeReference(self.allocator, definition.ref_text);
        errdefer self.allocator.free(key);
        const entry = try self.map.getOrPut(self.allocator, key);
        if (entry.found_existing) {
            self.allocator.free(key);
        } else {
            entry.value_ptr.* = definition;
        }
    }

    pub fn lookup(self: *const LinkDefinitionSet, ref: []const u8) ?*const MdLinkDefinition {
        const trimmed = std.mem.trim(u8, ref, " \t\r\n");
        if (trimmed.len <= 256) {
            var buf: [256]u8 = undefined;
            var all_ascii = true;
            for (trimmed, 0..) |byte, index| {
                if (byte >= 0x80) {
                    all_ascii = false;
                    break;
                }
                buf[index] = std.ascii.toLower(byte);
            }
            if (all_ascii) return self.map.get(buf[0..trimmed.len]);
        }
        var key_iterator = self.map.keyIterator();
        while (key_iterator.next()) |key| {
            if (slugify_mod.eqlIgnoreCase(key.*, trimmed)) return self.map.get(key.*);
        }
        return null;
    }

    pub fn iterator(self: *const LinkDefinitionSet) std.StringHashMapUnmanaged(*const MdLinkDefinition).ValueIterator {
        return self.map.valueIterator();
    }
};

const testing = @import("std").testing;

test "link definitions: normalized lookup keeps the first definition" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var set = LinkDefinitionSet.init(arena_state.allocator());
    defer set.deinit();
    const first = MdLinkDefinition{
        .source = undefined,
        .ref_text = "Cat",
        .ref_range = Range.create(0, 1, 0, 4),
        .href = .{ .external = .{ .uri = .{ .scheme = "https", .path = "/x" } } },
    };
    const second = MdLinkDefinition{
        .source = undefined,
        .ref_text = "cat",
        .ref_range = Range.create(1, 1, 1, 4),
        .href = .{ .external = .{ .uri = .{ .scheme = "https", .path = "/y" } } },
    };
    try set.add(&first);
    try set.add(&second);
    try testing.expect(set.lookup("  CAT ") == &first);
}
