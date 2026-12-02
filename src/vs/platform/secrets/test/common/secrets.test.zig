// Port of the portable cases from
// `src/vs/platform/secrets/test/common/secrets.test.ts`, adapted to the
// terminal file/in-memory backends.
const std = @import("std");
const secrets = @import("../../common/secrets.zig");

test "secret storage set/get/delete and change events" {
    const allocator = std.testing.allocator;
    var memory = secrets.MemoryBackend.init(allocator);
    defer memory.deinit();
    const store = try secrets.SecretStorageService.init(allocator, memory.backend());
    defer store.deinit();

    const Changes = struct {
        count: usize = 0,
        scope: []const u8 = "",
        key: []const u8 = "",
        fn record(change: secrets.Change, self: *@This()) !void {
            self.count += 1;
            self.scope = change.scope;
            self.key = change.key;
        }
    };
    var changes: Changes = .{};
    _ = try store.onDidChangeSecret.listen(&changes, Changes.record);

    try std.testing.expect(store.get("extension:fixture", "token") == null);
    try store.set("extension:fixture", "token", "secret-value");
    try std.testing.expectEqualStrings("secret-value", store.get("extension:fixture", "token").?);
    try std.testing.expectEqual(@as(usize, 1), changes.count);
    try std.testing.expectEqualStrings("extension:fixture", changes.scope);
    try std.testing.expectEqualStrings("token", changes.key);

    const keys = try store.keys(allocator, "extension:fixture");
    defer allocator.free(keys);
    try std.testing.expectEqual(@as(usize, 1), keys.len);
    try std.testing.expectEqualStrings("token", keys[0]);

    // Scopes are isolated.
    try std.testing.expect(store.get("extension:other", "token") == null);

    try store.remove("extension:fixture", "token");
    try std.testing.expect(store.get("extension:fixture", "token") == null);
    try std.testing.expectEqual(@as(usize, 2), changes.count);
}

test "secret storage persists through the backend and reloads" {
    const allocator = std.testing.allocator;
    var memory = secrets.MemoryBackend.init(allocator);
    defer memory.deinit();

    {
        const store = try secrets.SecretStorageService.init(allocator, memory.backend());
        defer store.deinit();
        try store.set("core", "loginAccount", "[\"github\",\"user\"]");
        try store.set("extension:fixture", "session", "{\"token\":\"abc\"}");
    }
    try std.testing.expect(memory.document != null);

    const reloaded = try secrets.SecretStorageService.init(allocator, memory.backend());
    defer reloaded.deinit();
    try std.testing.expectEqualStrings("[\"github\",\"user\"]", reloaded.get("core", "loginAccount").?);
    try std.testing.expectEqualStrings("{\"token\":\"abc\"}", reloaded.get("extension:fixture", "session").?);
    try std.testing.expect(reloaded.get("extension:other", "session") == null);
}

test "secret storage updates an existing key without duplicating it" {
    const allocator = std.testing.allocator;
    var memory = secrets.MemoryBackend.init(allocator);
    defer memory.deinit();
    const store = try secrets.SecretStorageService.init(allocator, memory.backend());
    defer store.deinit();

    try store.set("extension:fixture", "token", "one");
    try store.set("extension:fixture", "token", "two");
    const keys = try store.keys(allocator, "extension:fixture");
    defer allocator.free(keys);
    try std.testing.expectEqual(@as(usize, 1), keys.len);
    try std.testing.expectEqualStrings("two", store.get("extension:fixture", "token").?);
}

test "corrupt persisted state starts empty without deleting the document" {
    const allocator = std.testing.allocator;
    var memory = secrets.MemoryBackend.init(allocator);
    defer memory.deinit();
    memory.document = try allocator.dupe(u8, "not-json");

    const store = try secrets.SecretStorageService.init(allocator, memory.backend());
    defer store.deinit();
    try std.testing.expect(store.get("core", "loginAccount") == null);
    try std.testing.expect(memory.document != null);
    try std.testing.expectEqualStrings("not-json", memory.document.?);
}
