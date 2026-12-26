// Port of ApiProposalsMarkdowneRenderer in
// `src/vs/workbench/services/extensions/common/extensionsProposedApi.ts`.
// The policy governs host descriptions; the feature view remains descriptive.
// Minecode runs as a built product and requires explicit environment grants.
const std = @import("std");
const proposal_inventory = @import("../../../../platform/extensions/common/extensionsApiProposals.zig");
const features = @import("../../extensionManagement/common/extensionFeatures.zig");

pub const Policy = struct {
    /// Product-supplied authorizations override the manifest and environment.
    product: std.json.Value = .null,
    enabled_extensions: []const []const u8 = &.{},
    enable_all: bool = false,

    fn known(name: []const u8) bool {
        for (proposal_inventory.names) |proposal| if (std.mem.eql(u8, proposal, name)) return true;
        return false;
    }

    fn filter(allocator: std.mem.Allocator, identifier: []const u8, declared: std.json.Value) !std.json.Value {
        var list = std.json.Array.init(allocator);
        for (features.items(declared)) |proposal| {
            if (proposal != .string) continue;
            if (known(proposal.string)) {
                try list.append(proposal);
            } else std.log.warn("{s}: unknown API proposal {s}", .{ identifier, proposal.string });
        }
        return .{ .array = list };
    }

    fn productProposals(self: Policy, identifier: []const u8) ?std.json.Value {
        const map = features.property(self.product, "extensionEnabledApiProposals");
        if (map != .object) return null;
        var iterator = map.object.iterator();
        while (iterator.next()) |entry| if (std.ascii.eqlIgnoreCase(identifier, entry.key_ptr.*)) return entry.value_ptr.*;
        return null;
    }

    fn enabled(self: Policy, identifier: []const u8) bool {
        if (self.enable_all) return true;
        for (self.enabled_extensions) |id| if (std.ascii.eqlIgnoreCase(id, identifier)) return true;
        return false;
    }

    /// Apply ExtensionsProposedApi.doUpdateEnabledApiProposals to the owned
    /// host description only. Never mutate the installed user manifest.
    pub fn update(self: Policy, allocator: std.mem.Allocator, description: *std.json.ObjectMap, identifier: []const u8, is_builtin: bool, explicit_grant: bool) !void {
        const declared = description.get("enabledApiProposals") orelse .null;
        if (declared == .null and self.productProposals(identifier) == null) return;
        const validated = try filter(allocator, identifier, declared);
        const allowed = if (self.productProposals(identifier)) |product| blk: {
            const validated_product = try filter(allocator, identifier, product);
            for (validated.array.items) |item| {
                const present = for (validated_product.array.items) |candidate| {
                    if (std.mem.eql(u8, item.string, candidate.string)) break true;
                } else false;
                if (!present) std.log.warn("{s}: product authorization excludes {s}", .{ identifier, item.string });
            }
            break :blk validated_product;
        } else if (is_builtin or explicit_grant or self.enabled(identifier))
            validated
        else blk: {
            if (validated.array.items.len != 0) std.log.warn("{s}: proposed APIs require explicit authorization", .{identifier});
            break :blk std.json.Value{ .array = std.json.Array.init(allocator) };
        };
        try description.put(allocator, "enabledApiProposals", allowed);
    }
};

fn shouldRender(manifest: std.json.Value) bool {
    return features.items(features.property(manifest, "originalEnabledApiProposals")).len > 0 or features.items(features.property(manifest, "enabledApiProposals")).len > 0;
}
fn render(allocator: std.mem.Allocator, manifest: std.json.Value) ![]u8 {
    const original = features.property(manifest, "originalEnabledApiProposals");
    const proposals = if (original != .null) original else features.property(manifest, "enabledApiProposals");
    var output: std.Io.Writer.Allocating = .init(allocator);
    defer output.deinit();
    for (features.items(proposals)) |proposal| if (proposal == .string) try output.writer.print("- `{s}`\n", .{proposal.string});
    return output.toOwnedSlice();
}
pub const proposals_feature: features.Descriptor = .{ .id = "enabledApiProposals", .label = "API Proposals", .should_render = shouldRender, .render = render };

test "ExtensionsProposedApi: deny undeclared authorization, validate known names, product overrides environment" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const text =
        \\{"enabledApiProposals":["multiDocumentHighlightProvider","quickDiffProvider","noSuchProposal"]}
    ;
    const original = try std.json.parseFromSliceLeaky(std.json.Value, allocator, text, .{});
    var denied = try original.object.clone(allocator);
    try (Policy{}).update(allocator, &denied, "Pub.Example", false, false);
    try std.testing.expectEqual(@as(usize, 0), denied.get("enabledApiProposals").?.array.items.len);

    var granted = try original.object.clone(allocator);
    try (Policy{ .enabled_extensions = &.{"pub.example"} }).update(allocator, &granted, "Pub.Example", false, false);
    const validated = granted.get("enabledApiProposals").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), validated.len);
    try std.testing.expectEqualStrings("multiDocumentHighlightProvider", validated[0].string);
    try std.testing.expectEqualStrings("quickDiffProvider", validated[1].string);

    const product = try std.json.parseFromSliceLeaky(std.json.Value, allocator,
        \\{"extensionEnabledApiProposals":{"PUB.EXAMPLE":["quickDiffProvider","invalidProductProposal"]}}
    , .{});
    var overridden = try original.object.clone(allocator);
    try (Policy{ .product = product, .enable_all = true }).update(allocator, &overridden, "pub.example", false, false);
    const allowed = overridden.get("enabledApiProposals").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), allowed.len);
    try std.testing.expectEqualStrings("quickDiffProvider", allowed[0].string);

    var builtin = try original.object.clone(allocator);
    try (Policy{}).update(allocator, &builtin, "pub.example", true, false);
    try std.testing.expectEqual(@as(usize, 2), builtin.get("enabledApiProposals").?.array.items.len);
    try std.testing.expectEqual(@as(usize, 3), original.object.get("enabledApiProposals").?.array.items.len);
}

test "ExtensionsProposedApi: Minecode product overlay authorizes GitHub.copilot proposals" {
    const allocator = std.testing.allocator;
    var product = try @import("../../../../platform/product/common/product.zig").parseProductConfig(allocator, "{}");
    defer product.deinit();
    var description = try std.json.parseFromSlice(std.json.Value, allocator,
        \\{"enabledApiProposals":["inlineCompletionsAdditions","devDeviceId"]}
    , .{});
    defer description.deinit();
    try (Policy{ .product = product.value }).update(description.arena.allocator(), &description.value.object, "GitHub.copilot", false, false);
    const allowed = description.value.object.get("enabledApiProposals").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), allowed.len);
    try std.testing.expectEqualStrings("inlineCompletionsAdditions", allowed[0].string);
    try std.testing.expectEqualStrings("devDeviceId", allowed[1].string);
}
