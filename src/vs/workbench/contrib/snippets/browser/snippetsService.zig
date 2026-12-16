// Port of src/vs/workbench/contrib/snippets/browser/snippetsService.ts.
// The embedded extension catalog is available during startup. Extension
// point updates begin at Restored. A file service read can suspend a window
// fiber. Detach outstanding reads before freeing their catalog and parsed
// results. User and workspace files remain unported.
const std = @import("std");
const Allocator = std.mem.Allocator;
const completion = @import("../../../../editor/common/languages/completion.zig");

const lifecycle_mod = @import("../../../services/lifecycle/common/lifecycle.zig");
const Loader = @import("../../../../platform/extensionResourceLoader/common/extensionResourceLoader.zig").IExtensionResourceLoaderService;
const registry = @import("../../../services/extensions/common/extensionsRegistry.zig");
const config = @import("../../../../platform/configuration/common/configurationModels.zig");
const snippets_file = @import("snippetsFile.zig");

pub const SnippetsService = struct {
    const PendingRead = struct {
        node: std.DoublyLinkedList.Node = .{},
        cancelled: bool = false,
    };

    pending: std.DoublyLinkedList = .{},
    loader: Loader,
    api: @import("snippets.zig").ISnippetsService = undefined,
    lifecycle: ?lifecycle_mod.ILifecycleService = null,
    point: ?*registry.ExtensionPoint = null,
    arena: std.heap.ArenaAllocator,
    contributions: std.heap.ArenaAllocator,
    installed_files: ?[]const registry.Snippet = null,
    handler: @import("../../../../base/common/lifecycle.zig").IDisposable = .none,
    catalog: ?*const registry.Registry = null,
    catalog_listener: ?@import("../../../../base/common/event.zig").SignalSubscription = null,
    languages: std.StringHashMapUnmanaged([]const completion.CompletionItem) = .empty,

    pub fn init(allocator: Allocator, loader: Loader) SnippetsService {
        return .{ .loader = loader, .arena = .init(allocator), .contributions = .init(allocator) };
    }

    pub fn interface(self: *SnippetsService) @import("snippets.zig").ISnippetsService {
        return .{ .context = self, .get_snippets = getSnippetsImpl };
    }

    fn getSnippetsImpl(context: *anyopaque, language: []const u8) ![]const completion.CompletionItem {
        const self: *SnippetsService = @ptrCast(@alignCast(context));
        return self.getSnippets(language);
    }

    pub fn deinit(self: *SnippetsService) void {
        if (self.lifecycle) |service| service.cancelWhen(.Restored, self.whenRestored());
        self.handler.dispose();
        if (self.catalog_listener) |listener| listener.dispose();
        self.cancelPendingReads();
        self.contributions.deinit();
        self.arena.deinit();
    }

    pub fn start(self: *SnippetsService, points: *registry.ExtensionsRegistry, lifecycle: lifecycle_mod.ILifecycleService) !void {
        self.point = points.getExtensionPoint("snippets") orelse return error.MissingSnippetExtensionPoint;
        self.catalog = points.catalog;
        self.catalog_listener = try points.on_did_change_catalog.listenDisposable(self, onDidChangeCatalog);
        self.lifecycle = lifecycle;
        try lifecycle.when(.Restored, self.whenRestored());
    }

    fn whenRestored(self: *SnippetsService) lifecycle_mod.Continuation {
        return .{ .context = self, .run = initExtensionSnippets };
    }

    fn initExtensionSnippets(ctx: *anyopaque) !void {
        const self: *SnippetsService = @ptrCast(@alignCast(ctx));
        self.handler = try self.point.?.setHandler(.{ .context = self, .handle = acceptUsers });
    }

    fn acceptUsers(context: *anyopaque, users: []const registry.ExtensionPointUser, _: registry.ExtensionPointUserDelta) !void {
        const self: *SnippetsService = @ptrCast(@alignCast(context));
        var next = std.heap.ArenaAllocator.init(self.contributions.child_allocator);
        errdefer next.deinit();
        const a = next.allocator();
        var files: std.ArrayList(registry.Snippet) = .empty;
        for (users) |user| {
            if (self.catalog) |catalog| {
                if (catalog.hasWorkspaceExtension(user.description.identifier)) continue;
            }
            try files.appendSlice(a, try registry.collectSnippets(a, user.description.location, user.value));
        }
        const next_files = try files.toOwnedSlice(a);
        self.resetSnippets();
        self.contributions.deinit();
        self.contributions = next;
        self.installed_files = next_files;
    }

    fn onDidChangeCatalog(catalog: *const registry.Registry, self: *SnippetsService) !void {
        if (self.catalog == catalog) return;
        self.resetSnippets();
        self.catalog = catalog;
    }

    fn cancelPendingReads(self: *SnippetsService) void {
        while (self.pending.popFirst()) |node| {
            const request: *PendingRead = @fieldParentPtr("node", node);
            request.cancelled = true;
        }
    }

    fn resetSnippets(self: *SnippetsService) void {
        self.cancelPendingReads();
        _ = self.arena.reset(.free_all);
        self.languages = .empty;
    }

    pub fn getSnippets(self: *SnippetsService, language: []const u8) ![]const completion.CompletionItem {
        if (self.languages.get(language)) |items| return items;
        var request: PendingRead = .{};
        self.pending.append(&request.node);
        defer if (!request.cancelled) self.pending.remove(&request.node);

        const allocator = self.arena.child_allocator;
        const arena = self.arena.allocator();
        const key = try arena.dupe(u8, language);
        var items: std.ArrayList(completion.CompletionItem) = .empty;
        const catalog_files = if (self.catalog) |catalog| catalog.snippets else &.{};
        for ([_][]const registry.Snippet{ catalog_files, self.installed_files orelse &.{} }, 0..) |files, index| for (files) |file| {
            // Workspace-only declarative packages are not loaded into Node's
            // description registry. Keep their startup contributions.
            if (index == 0 and self.installed_files != null) {
                const extension = self.catalog.?.extensionForRoot(file.root) orelse continue;
                if (!extension.is_workspace) continue;
            }
            if (!std.mem.eql(u8, key, file.language)) continue;
            // Only the path and returned bytes cross the suspension point.
            // stripJsonc copies the data into the current result arena.
            const path = try std.fs.path.join(allocator, &.{ file.root, file.path });
            defer allocator.free(path);
            const data = self.loader.readExtensionResource(allocator, .{ .scheme = "file", .path = .{ .raw = path } }) catch {
                if (request.cancelled) return &.{};
                continue;
            };
            defer allocator.free(data);
            if (request.cancelled) return &.{};
            const sanitized = try config.stripJsonc(arena, data);
            const value = std.json.parseFromSliceLeaky(std.json.Value, arena, sanitized, .{}) catch continue;
            if (value != .object) continue;
            var entries = value.object.iterator();
            while (entries.next()) |entry| {
                if (entry.value_ptr.* != .object) continue;
                if (entry.value_ptr.object.contains("body")) {
                    try snippets_file.addSnippet(arena, &items, entry.key_ptr.*, entry.value_ptr.*);
                } else {
                    var nested = entry.value_ptr.object.iterator();
                    while (nested.next()) |child| try snippets_file.addSnippet(arena, &items, child.key_ptr.*, child.value_ptr.*);
                }
            }
        };
        const result = try items.toOwnedSlice(arena);
        try self.languages.put(arena, key, result);
        return result;
    }
};
test "snippet completion: scoped upstream array prefixes and multiline bodies" {
    const io = std.testing.io;
    const root = "vscode/extensions/markdown-basics";
    std.Io.Dir.cwd().access(io, root, .{}) catch return error.SkipZigTest;
    var catalog = try registry.scan(std.testing.allocator, std.testing.io, &.{root});
    defer catalog.deinit();
    const allocator = std.testing.allocator;
    var files = @import("../../../../platform/files/common/fileService.zig").ProviderFileService.init(allocator);
    defer files.deinit();
    var disk = @import("../../../../platform/files/node/diskFileSystemProvider.zig").DiskFileSystemProvider.init(allocator, io);
    defer disk.deinit();
    const registration = try files.interface().registerProvider("file", disk.interface());
    defer registration.dispose();
    var loader: @import("../../../../platform/extensionResourceLoader/common/extensionResourceLoaderService.zig").ExtensionResourceLoaderService = .{ .file_service = files.interface() };
    var provider = SnippetsService.init(allocator, loader.interface());
    defer provider.deinit();
    try SnippetsService.onDidChangeCatalog(&catalog, &provider);
    const service = provider.interface();
    try std.testing.expectEqual(@as(usize, 0), (try service.getSnippets("go")).len);
    const items = try service.getSnippets("markdown");
    for (items) |item| {
        if (std.mem.eql(u8, item.label, "fenced math")) {
            try std.testing.expectEqualStrings("$$\n${1:${TM_SELECTED_TEXT}}\n$$", item.insert_text);
            try std.testing.expectEqual(completion.CompletionItemKind.Snippet, item.kind);
            return;
        }
    }
    return error.TestExpectedEqual;
}
