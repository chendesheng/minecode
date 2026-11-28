// Port of src/vs/platform/extensionManagement/test/common/extensionNls.test.ts.
const std = @import("std");
const nls = @import("../../common/extensionNls.zig");
const Value = std.json.Value;
const a = std.testing.allocator;
const source =
    \\{"name":"test","publisher":"test","version":"1.0.0","engines":{"vscode":"*"},"contributes":{
    \\"commands":[{"command":"test.command","title":"%test.command.title%","category":"%test.command.category%"}],
    \\"authentication":[{"id":"test.authentication","label":"%test.authentication.label%"}],
    \\"configuration":{"title":"%test.configuration.title%","properties":{"test.configuration":{"type":"string","description":"not important"}}}}}
;
const english =
    \\{"test.command.title":"Test Command","test.command.category":"Test Category","test.authentication.label":"Test Authentication","test.configuration.title":{"message":"Test Configuration","comment":["fixture"]}}
;
const Fixture = struct {
    arena: std.heap.ArenaAllocator = .init(a),
    manifest: Value = .null,
    fallback: Value = .null,

    fn setup(self: *Fixture) !void {
        const scratch = self.arena.allocator();
        self.manifest = try std.json.parseFromSliceLeaky(Value, scratch, source, .{});
        self.fallback = try std.json.parseFromSliceLeaky(Value, scratch, english, .{});
    }
    fn deinit(self: *Fixture) void {
        self.arena.deinit();
    }
    fn command(self: *Fixture) Value {
        return self.manifest.object.get("contributes").?.object.get("commands").?.array.items[0];
    }
    fn auth(self: *Fixture) Value {
        return self.manifest.object.get("contributes").?.object.get("authentication").?.array.items[0];
    }
    fn config(self: *Fixture) Value {
        return self.manifest.object.get("contributes").?.object.get("configuration").?;
    }
    fn expectEnglish(self: *Fixture) !void {
        try std.testing.expectEqualStrings("Test Command", self.command().object.get("title").?.string);
        try std.testing.expectEqualStrings("Test Category", self.command().object.get("category").?.string);
        try std.testing.expectEqualStrings("Test Authentication", self.auth().object.get("label").?.string);
        try std.testing.expectEqualStrings("Test Configuration", self.config().object.get("title").?.string);
    }
};

test "replaces template strings" {
    var fixture: Fixture = .{};
    defer fixture.deinit();
    try fixture.setup();
    try nls.localizeManifest(fixture.arena.allocator(), &fixture.manifest, fixture.fallback, null);
    try fixture.expectEnglish();
}

test "replaces template strings with fallback if not found in translations" {
    var fixture: Fixture = .{};
    defer fixture.deinit();
    try fixture.setup();
    try nls.localizeManifest(fixture.arena.allocator(), &fixture.manifest, .{ .object = .empty }, fixture.fallback);
    try fixture.expectEnglish();
}

test "replaces template strings - command title & categories become ILocalizedString" {
    var fixture: Fixture = .{};
    defer fixture.deinit();
    try fixture.setup();
    const translation = try std.json.parseFromSliceLeaky(Value, fixture.arena.allocator(),
        \\{"test.command.title":"Befehl test","test.command.category":"Testkategorie","test.authentication.label":"Testauthentifizierung","test.configuration.title":"Testkonfiguration"}
    , .{});
    try nls.localizeManifest(fixture.arena.allocator(), &fixture.manifest, translation, fixture.fallback);
    const title = fixture.command().object.get("title").?.object;
    const category = fixture.command().object.get("category").?.object;
    try std.testing.expectEqualStrings("Befehl test", title.get("value").?.string);
    try std.testing.expectEqualStrings("Test Command", title.get("original").?.string);
    try std.testing.expectEqualStrings("Testkategorie", category.get("value").?.string);
    try std.testing.expectEqualStrings("Test Category", category.get("original").?.string);
    try std.testing.expectEqualStrings("Testauthentifizierung", fixture.auth().object.get("label").?.string);
    try std.testing.expectEqualStrings("Testkonfiguration", fixture.config().object.get("title").?.string);
}

test "replaces template strings - is best effort #164630" {
    var fixture: Fixture = .{};
    defer fixture.deinit();
    try fixture.setup();
    const value = fixture.manifest.object.getPtr("contributes").?.object.getPtr("authentication").?;
    value.array.items[0].object.getPtr("label").?.* = .{ .string = "%doesnotexist%" };
    try nls.localizeManifest(fixture.arena.allocator(), &fixture.manifest, fixture.fallback, null);
    try std.testing.expectEqualStrings("Test Command", fixture.command().object.get("title").?.string);
    try std.testing.expectEqualStrings("Test Category", fixture.command().object.get("category").?.string);
    try std.testing.expectEqualStrings("%doesnotexist%", fixture.auth().object.get("label").?.string);
}
