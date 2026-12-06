// Port of the text replacement flow in
// `src/vs/workbench/contrib/search/browser/replaceService.ts`.
// A disposable completion replaces the upstream Promise. Submit one workspace
// edit, then wait for all affected text working copies to finish saving.

const std = @import("std");
const bulk = @import("../../../../editor/browser/services/bulkEditService.zig");
const WorkingCopyService = @import("../../../services/workingCopy/common/workingCopyService.zig").WorkingCopyService;
const SaveCompletion = @import("../../../services/workingCopy/common/workingCopy.zig").SaveCompletion;
const text_file = @import("../../../services/textfile/common/textFileEditorModel.zig");
const Disposable = @import("../../../../base/common/lifecycle.zig").IDisposable;
const tree = @import("searchTreeModel/searchTreeCommon.zig");
const ReplacePattern = @import("../../../services/search/common/replace.zig").ReplacePattern;

pub const ReplaceService = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    bulk_edit: bulk.IBulkEditService,
    working_copies: *WorkingCopyService,
    version_context: *anyopaque,
    model_version: *const fn (*anyopaque, []const u8) ?u32,

    pub fn requestFiles(self: *ReplaceService, files: []const *tree.FileMatch, pattern: *const ReplacePattern, preserve_case: bool, completion: SaveCompletion) !?Disposable {
        const batch = try Batch.create(self, completion);
        errdefer batch.destroy();
        for (files) |file| {
            for (file.matches()) |match| try batch.add(match, pattern, preserve_case);
        }
        return batch.start();
    }

    pub fn requestMatches(self: *ReplaceService, matches: []const *tree.Match, pattern: *const ReplacePattern, preserve_case: bool, completion: SaveCompletion) !?Disposable {
        const batch = try Batch.create(self, completion);
        errdefer batch.destroy();
        for (matches) |match| try batch.add(match, pattern, preserve_case);
        return batch.start();
    }

    const Batch = struct {
        const File = struct { absolute: []const u8, version: ?u32 };

        arena: std.heap.ArenaAllocator,
        service: *ReplaceService,
        completion: ?SaveCompletion,
        edits: std.ArrayList(bulk.ResourceEdit) = .empty,
        // Search may carry a relative workspace path. Resource edits always
        // use the absolute model URI, while an open working copy can retain
        // the original display path.
        files: std.StringArrayHashMapUnmanaged(File) = .empty,
        pending: ?Disposable = null,
        remaining: usize = 1,
        result: anyerror!bool = true,

        fn create(service: *ReplaceService, completion: SaveCompletion) !*Batch {
            const self = try service.allocator.create(Batch);
            self.* = .{ .arena = .init(service.allocator), .service = service, .completion = completion };
            return self;
        }

        fn destroy(self: *Batch) void {
            const allocator = self.arena.child_allocator;
            self.arena.deinit();
            allocator.destroy(self);
        }

        fn add(self: *Batch, match: *tree.Match, pattern: *const ReplacePattern, preserve_case: bool) !void {
            const a = self.arena.allocator();
            const path = match.parent_file.path;
            const entry = try self.files.getOrPut(a, path);
            if (!entry.found_existing) {
                entry.key_ptr.* = try a.dupe(u8, path);
                entry.value_ptr.* = .{
                    .absolute = try @import("../../../services/textfile/common/textFileService.zig").absolutePath(a, self.service.io, path),
                    .version = self.service.model_version(self.service.version_context, path),
                };
            }
            try self.edits.append(a, .{ .text = .{
                .resource = .{ .scheme = "file", .path = .{ .raw = entry.value_ptr.absolute } },
                .range = match.range(),
                .text = try match.replaceString(a, pattern, preserve_case),
                .version_id = entry.value_ptr.version,
            } });
        }

        fn start(self: *Batch) !?Disposable {
            // Hold a reference across apply: both model resolution and saves
            // can complete inline, including the last one.
            self.remaining += 1;
            self.pending = try self.service.bulk_edit.apply(.{ .edits = self.edits.items }, .{ .label = "Search and Replace" }, .{ .context = self, .complete = applied });
            const waiting = self.remaining > 1;
            self.release();
            return if (waiting) Disposable.from(Batch, self, detach) else null;
        }

        fn detach(self: *Batch) void {
            self.completion = null;
            if (self.pending) |handle| {
                handle.dispose();
                self.release();
            }
        }

        fn release(self: *Batch) void {
            self.remaining -= 1;
            if (self.remaining != 0) return;
            const completion = self.completion;
            const result = self.result;
            self.destroy();
            if (completion) |listener| listener.complete(listener.context, result);
        }

        fn applied(context: *anyopaque, result: anyerror!bulk.IBulkEditResult) void {
            const self: *Batch = @ptrCast(@alignCast(context));
            self.pending = null;
            defer self.release();
            const reply = result catch |err| {
                self.result = err;
                return;
            };
            if (!reply.is_applied) {
                self.result = false;
                return;
            }
            for (self.files.keys(), self.files.values()) |path, file| {
                const copy = self.service.working_copies.get(.{ .resource = path, .type_id = text_file.TYPE_ID }) orelse
                    self.service.working_copies.get(.{ .resource = file.absolute, .type_id = text_file.TYPE_ID }) orelse continue;
                self.remaining += 1;
                copy.requestSave(.{ .context = self, .complete = saved }) catch |err| saved(self, err);
            }
        }

        fn saved(context: *anyopaque, result: anyerror!bool) void {
            const self: *Batch = @ptrCast(@alignCast(context));
            if (self.result catch false) self.result = result;
            self.release();
        }
    };
};
