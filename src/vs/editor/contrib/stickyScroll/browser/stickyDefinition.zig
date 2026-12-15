// Sticky-scroll definition lookup cache. The terminal window previously kept
// the last position/version/presence fields for its sticky header host; the
// cache now lives alongside the sticky-scroll contribution.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Position = @import("../../../common/core/position.zig").Position;
const symbols = @import("../../gotoSymbol/browser/goToSymbol.zig");

pub const Cache = struct {
    position: ?Position = null,
    version: u64 = std.math.maxInt(u64),
    present: bool = false,

    pub fn hasDefinition(
        self: *Cache,
        allocator: Allocator,
        model: anytype,
        provider: anytype,
        position: Position,
    ) bool {
        const version = model.getVersionId();
        if (self.position) |cached| {
            if (std.meta.eql(cached, position) and self.version == version) return self.present;
        }
        self.position = position;
        self.version = version;
        self.present = false;
        const links = symbols.getDefinitionsAtPosition(allocator, provider, model, position, false, .None) catch return false;
        defer {
            for (links) |link| allocator.free(link.uri);
            allocator.free(links);
        }
        self.present = links.len > 0;
        return self.present;
    }
};
