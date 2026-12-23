// Network-dependent baseline for the frozen Open VSX qualification inventory.
// Installation is necessary but not sufficient for workflow qualification.
const std = @import("std");
const qualification = @import("galleryQualification.zig");
const gallery = @import("../../common/extensionGalleryService.zig");
const scanner = @import("../../common/extensionsScannerService.zig");
const management = @import("../../node/extensionManagementService.zig");
const product = @import("../../../product/common/product.zig");

fn checkInstall(id: []const u8) !void {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var parsed = try qualification.loadLock(allocator);
    defer parsed.deinit();
    try std.testing.expectEqualStrings(product.extension_engine_version, parsed.value.engine);
    const platform = qualification.findPlatform(parsed.value, gallery.currentTargetPlatform()) orelse return error.UnlockedPlatform;
    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();
    try temp.dir.createDirPath(io, "extensions 漢字");
    const location = try temp.dir.realPathFileAlloc(io, "extensions 漢字", allocator);
    defer allocator.free(location);

    // Use the same installation transaction (including dependency/pack
    // resolution, profile registration and signature validation) as the
    // normal gallery. Only the package source is pinned by the test lock.
    try qualification.install(allocator, io, platform, location, null, id);
    var inventory = try scanner.scanAllExtensions(allocator, io, null, location);
    defer inventory.deinit(allocator);
    var visited: std.StringHashMapUnmanaged(void) = .empty;
    defer visited.deinit(allocator);
    try qualification.verifyInventory(platform, inventory, id, &visited, allocator);
    try std.testing.expectEqual(visited.count(), inventory.all.len);

    // Remove the whole transaction as one profile change; some dependencies
    // and packs contain cycles. Rescan just like a fresh window would.
    const identifiers = try allocator.alloc([]const u8, inventory.all.len);
    defer allocator.free(identifiers);
    for (inventory.all, identifiers) |item, *identifier| identifier.* = item.identifier;
    try management.uninstallMany(allocator, io, location, identifiers);
    var after = try scanner.scanAllExtensions(allocator, io, null, location);
    defer after.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 0), after.all.len);
}

test "Gallery install: meta.pyrefly" {
    try checkInstall(qualification.targets[0]);
}

test "Gallery install: ms-python.python" {
    try checkInstall(qualification.targets[1]);
}

test "Gallery install: ms-python.vscode-python-envs" {
    try checkInstall(qualification.targets[2]);
}

test "Gallery install: magicstack.MagicPython" {
    try checkInstall(qualification.targets[3]);
}

test "Gallery install: EricSia.pythonsnippets3" {
    try checkInstall(qualification.targets[4]);
}

test "Gallery install: redhat.java" {
    try checkInstall(qualification.targets[5]);
}

test "Gallery install: vscjava.vscode-java-dependency" {
    try checkInstall(qualification.targets[6]);
}

test "Gallery install: vscjava.vscode-maven" {
    try checkInstall(qualification.targets[7]);
}

test "Gallery install: vscjava.vscode-java-test" {
    try checkInstall(qualification.targets[8]);
}

test "Gallery install: vscjava.vscode-gradle" {
    try checkInstall(qualification.targets[9]);
}

test "Gallery install: vscjava.vscode-java-pack" {
    try checkInstall(qualification.targets[10]);
}

test "Gallery install: devsense.composer-php-vscode" {
    try checkInstall(qualification.targets[11]);
}

test "Gallery install: devsense.phptools-vscode" {
    try checkInstall(qualification.targets[12]);
}

test "Gallery install: Shopify.ruby-lsp" {
    try checkInstall(qualification.targets[13]);
}

test "Gallery install: golang.Go" {
    try checkInstall(qualification.targets[14]);
}

test "Gallery install: llvm-vs-code-extensions.vscode-clangd" {
    try checkInstall(qualification.targets[15]);
}

test "Gallery install: Vue.volar" {
    try checkInstall(qualification.targets[16]);
}

test "Gallery install: esbenp.prettier-vscode" {
    try checkInstall(qualification.targets[17]);
}

test "Gallery install: redhat.vscode-yaml" {
    try checkInstall(qualification.targets[18]);
}

test "Gallery install: rust-lang.rust-analyzer" {
    try checkInstall(qualification.targets[19]);
}

test "Gallery install: muhammad-sammy.csharp" {
    try checkInstall(qualification.targets[20]);
}

test "Gallery install: haskell.haskell" {
    try checkInstall(qualification.targets[21]);
}

test "Gallery install: swiftlang.swift-vscode" {
    try checkInstall(qualification.targets[22]);
}

test "Gallery install: Elmtooling.elm-ls-vscode" {
    try checkInstall(qualification.targets[23]);
}

test "Gallery install: gleam.gleam" {
    try checkInstall(qualification.targets[24]);
}

test "Gallery install: christian-kohler.path-intellisense" {
    try checkInstall(qualification.targets[25]);
}

test "Gallery install: ionutvmi.path-autocomplete" {
    try checkInstall(qualification.targets[26]);
}
