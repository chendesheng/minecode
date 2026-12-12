// Port of `vscode/extensions/json-language-features/server/src/languageModelCache.ts`.
//
// Stores refcounted immutable document snapshots (`DocumentSnapshot`) keyed by
// URI with lazy parsed `JSONDocument` caching, LRU eviction (`max_entries`),
// and server-owned deadline expiration (`pruneExpired`) — no polling.

const std = @import("std");
const Allocator = std.mem.Allocator;
const ls_mod = @import("../vscode-json-languageservice/src/jsonLanguageService.zig");

pub const TextDocument = ls_mod.TextDocument;
pub const JSONDocument = ls_mod.JSONDocument;
pub const LanguageService = ls_mod.LanguageService;

/// Refcounted snapshot of a document's UTF-8 text and lazily-parsed JSON AST.
/// All operations occur on the single server OS thread, so `refs` is non-atomic.
/// While `refs > 1` (an in-flight fiber is suspended in schema I/O), document
/// updates copy-on-write into a new `DocumentSnapshot` so suspended fibers
/// continue reading their captured version safely.
pub const DocumentSnapshot = struct {
    allocator: Allocator,
    refs: usize = 1,
    text_doc: TextDocument,
    json_doc: ?JSONDocument = null,

    pub fn create(allocator: Allocator, text_doc: TextDocument) Allocator.Error!*DocumentSnapshot {
        const snap = try allocator.create(DocumentSnapshot);
        snap.* = .{
            .allocator = allocator,
            .refs = 1,
            .text_doc = text_doc,
            .json_doc = null,
        };
        return snap;
    }

    pub fn retain(self: *DocumentSnapshot) *DocumentSnapshot {
        self.refs += 1;
        return self;
    }

    pub fn release(self: *DocumentSnapshot) void {
        std.debug.assert(self.refs > 0);
        self.refs -= 1;
        if (self.refs == 0) {
            if (self.json_doc) |*jd| jd.deinit();
            self.text_doc.deinit();
            self.allocator.destroy(self);
        }
    }

    pub fn getJSONDocument(self: *DocumentSnapshot, ls: *LanguageService) !*const JSONDocument {
        if (self.json_doc == null) {
            self.json_doc = try ls.parseJSONDocument(&self.text_doc);
        }
        return &self.json_doc.?;
    }

    pub fn invalidateParsed(self: *DocumentSnapshot) void {
        if (self.json_doc) |*jd| {
            jd.deinit();
            self.json_doc = null;
        }
    }
};

const CacheEntry = struct {
    version: i64,
    language_id: []u8,
    c_time_ms: i64,
    snapshot: *DocumentSnapshot,
};

pub const LanguageModelCache = struct {
    allocator: Allocator,
    max_entries: usize,
    cleanup_interval_ms: i64,
    entries: std.StringHashMapUnmanaged(CacheEntry) = .empty,

    pub fn init(allocator: Allocator, max_entries: usize, cleanup_interval_sec: u32) LanguageModelCache {
        return .{
            .allocator = allocator,
            .max_entries = max_entries,
            .cleanup_interval_ms = @as(i64, cleanup_interval_sec) * 1000,
        };
    }

    pub fn deinit(self: *LanguageModelCache) void {
        var it = self.entries.iterator();
        while (it.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            self.allocator.free(entry.value_ptr.language_id);
            entry.value_ptr.snapshot.release();
        }
        self.entries.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn get(self: *LanguageModelCache, ls: *LanguageService, snap: *DocumentSnapshot, now_ms: i64) !*const JSONDocument {
        const uri = snap.text_doc.uri;
        const version = snap.text_doc.version;
        const lang = snap.text_doc.language_id;

        if (self.entries.getPtr(uri)) |existing| {
            if (existing.version == version and std.mem.eql(u8, existing.language_id, lang)) {
                existing.c_time_ms = now_ms;
                return existing.snapshot.getJSONDocument(ls);
            }
            const parsed = try snap.getJSONDocument(ls);
            const new_lang = try self.allocator.dupe(u8, lang);
            self.allocator.free(existing.language_id);
            existing.snapshot.release();
            existing.* = .{
                .version = version,
                .language_id = new_lang,
                .c_time_ms = now_ms,
                .snapshot = snap.retain(),
            };
            return parsed;
        }

        const parsed = try snap.getJSONDocument(ls);
        const key = try self.allocator.dupe(u8, uri);
        errdefer self.allocator.free(key);
        const lang_copy = try self.allocator.dupe(u8, lang);
        errdefer self.allocator.free(lang_copy);
        try self.entries.put(self.allocator, key, .{
            .version = version,
            .language_id = lang_copy,
            .c_time_ms = now_ms,
            .snapshot = snap.retain(),
        });

        if (self.entries.count() > self.max_entries) {
            self.evictOldest();
        }
        return parsed;
    }

    pub fn holdsSnapshot(self: *const LanguageModelCache, uri: []const u8, snap: *const DocumentSnapshot) bool {
        const entry = self.entries.get(uri) orelse return false;
        return entry.snapshot == snap;
    }

    pub fn onDocumentRemoved(self: *LanguageModelCache, uri: []const u8) void {
        if (self.entries.fetchRemove(uri)) |removed| {
            self.allocator.free(removed.key);
            self.allocator.free(removed.value.language_id);
            removed.value.snapshot.release();
        }
    }

    /// Removes entries older than `cleanup_interval_ms` relative to `now_ms`.
    /// Called by the server thread's deadline timer when entries exist.
    pub fn pruneExpired(self: *LanguageModelCache, now_ms: i64) void {
        if (self.cleanup_interval_ms <= 0) return;
        const cutoff = now_ms - self.cleanup_interval_ms;

        var expired: std.ArrayListUnmanaged([]const u8) = .empty;
        defer expired.deinit(self.allocator);

        var it = self.entries.iterator();
        while (it.next()) |entry| {
            if (entry.value_ptr.c_time_ms < cutoff) {
                expired.append(self.allocator, entry.key_ptr.*) catch break;
            }
        }
        for (expired.items) |uri| {
            self.onDocumentRemoved(uri);
        }
    }

    pub fn count(self: *const LanguageModelCache) usize {
        return self.entries.count();
    }

    fn evictOldest(self: *LanguageModelCache) void {
        var oldest_time: i64 = std.math.maxInt(i64);
        var oldest_uri: ?[]const u8 = null;
        var it = self.entries.iterator();
        while (it.next()) |entry| {
            if (entry.value_ptr.c_time_ms < oldest_time) {
                oldest_time = entry.value_ptr.c_time_ms;
                oldest_uri = entry.key_ptr.*;
            }
        }
        if (oldest_uri) |uri| {
            self.onDocumentRemoved(uri);
        }
    }
};
