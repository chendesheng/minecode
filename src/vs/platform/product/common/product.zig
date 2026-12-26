// Port of the build-supplied product configuration used by
// `src/vs/platform/product/common/product.ts` and
// `src/vs/platform/product/common/productService.ts`.
//
// `dataFolderName` is a product input, not editor logic: Stable builds use
// `.vscode`, Insiders `.vscode-insiders`, the OSS build `.vscode-oss`, and the
// server products use their `serverDataFolderName`. Minecode owns a separate
// extension directory so Open VSX installs and updates do not modify VS Code.
// The upstream explicit directory and portable-mode overrides still apply.
const std = @import("std");

pub const data_folder_name = ".minecode";

// Open VSX provides the Code - OSS-compatible extension gallery API.
pub const extension_gallery_service_url = "https://open-vsx.org/vscode/gallery";
pub const extension_gallery_item_url = "https://open-vsx.org/vscode/item";
pub const extension_engine_version = "1.147.0";

/// Build-supplied identity for `--version`. `build.zig` may override these
/// through the `build_options` module; direct module tests fall back to the
/// package version.
const build_options = @import("build_options");

pub const name_long = "Minecode";
pub const application_name = "minecode";
pub const version = if (@hasDecl(build_options, "version")) build_options.version else "0.12.0";
pub const commit = if (@hasDecl(build_options, "commit")) build_options.commit else "Unknown commit";

/// Product additions that Minecode layers over the pinned `product.json`.
/// The upstream product file is unmodified; the entries mirror Microsoft's
/// shipping product.json for the GitHub.copilot Marketplace extension
/// (proposed API authorization and trusted GitHub auth access).
const product_overrides_json = @embedFile("productOverrides.json");

/// Parses the installed product.json and merges the Minecode product overlay.
/// Objects merge recursively and string arrays append unique entries so the
/// overlay extends upstream lists such as `trustedExtensionAuthAccess`.
pub fn parseProductConfig(allocator: std.mem.Allocator, bytes: []const u8) !std.json.Parsed(std.json.Value) {
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const a = scratch.allocator();
    var base = try std.json.parseFromSliceLeaky(std.json.Value, a, bytes, .{ .allocate = .alloc_always });
    if (base != .object) return std.json.parseFromSlice(std.json.Value, allocator, bytes, .{ .allocate = .alloc_always });
    const overlay = try std.json.parseFromSliceLeaky(std.json.Value, a, product_overrides_json, .{ .allocate = .alloc_always });
    try mergeProductValue(a, &base, overlay);
    const serialized = try std.json.Stringify.valueAlloc(a, base, .{});
    return std.json.parseFromSlice(std.json.Value, allocator, serialized, .{ .allocate = .alloc_always });
}

fn mergeProductValue(allocator: std.mem.Allocator, target: *std.json.Value, source: std.json.Value) !void {
    if (target.* == .object and source == .object) {
        var iterator = source.object.iterator();
        while (iterator.next()) |entry| {
            if (target.object.getPtr(entry.key_ptr.*)) |existing| {
                try mergeProductValue(allocator, existing, entry.value_ptr.*);
            } else {
                try target.object.put(allocator, entry.key_ptr.*, entry.value_ptr.*);
            }
        }
        return;
    }
    if (target.* == .array and source == .array) {
        for (source.array.items) |item| {
            if (item == .string) {
                var present = false;
                for (target.array.items) |existing| {
                    if (existing == .string and std.mem.eql(u8, existing.string, item.string)) {
                        present = true;
                        break;
                    }
                }
                if (present) continue;
            }
            try target.array.append(item);
        }
        return;
    }
    target.* = source;
}

test "product config merges Minecode extension overlays over upstream product.json" {
    const allocator = std.testing.allocator;
    const base =
        \\{"trustedExtensionAuthAccess":{"github":["GitHub.copilot-chat"],"microsoft":["vscode.github-authentication"]}}
    ;
    var parsed = try parseProductConfig(allocator, base);
    defer parsed.deinit();
    const proposals = parsed.value.object.get("extensionEnabledApiProposals").?.object.get("GitHub.copilot").?;
    try std.testing.expectEqual(@as(usize, 2), proposals.array.items.len);
    try std.testing.expectEqualStrings("inlineCompletionsAdditions", proposals.array.items[0].string);
    try std.testing.expectEqualStrings("devDeviceId", proposals.array.items[1].string);
    const github = parsed.value.object.get("trustedExtensionAuthAccess").?.object.get("github").?;
    try std.testing.expectEqual(@as(usize, 2), github.array.items.len);
    try std.testing.expectEqualStrings("GitHub.copilot-chat", github.array.items[0].string);
    try std.testing.expectEqualStrings("github.copilot", github.array.items[1].string);
    const microsoft = parsed.value.object.get("trustedExtensionAuthAccess").?.object.get("microsoft").?;
    try std.testing.expectEqualStrings("vscode.github-authentication", microsoft.array.items[0].string);
}
