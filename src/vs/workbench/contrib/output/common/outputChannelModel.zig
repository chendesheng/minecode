// Port of FileOutputChannelModel's source/reset behavior from
// `src/vs/workbench/contrib/output/common/outputChannelModel.ts`.
//
// Terminal adaptation: upstream's DelegatedOutputChannelModel writes a
// source-less channel to a delegated log file and reads it back through an
// editor text model. Here file-backed channels keep the existing file slice
// and source-less channels keep the same append/replace/clear/update contract
// in an owned buffer; `OutputService` mirrors both into the channel's shared
// `EditorDocument` for the editor-backed Output view.
const std = @import("std");
const files = @import("../../../../platform/files/common/files.zig");
const Mode = @import("../../../services/output/common/output.zig").OutputChannelUpdateMode;
const Allocator = std.mem.Allocator;

pub const FileOutputChannelModel = struct {
    allocator: Allocator,
    files_service: ?files.IFileService = null,
    source: ?std.Uri = null,
    start_offset: usize = 0,
    content: []u8 = &.{},
    content_owned: bool = false,

    pub fn init(allocator: Allocator, service: files.IFileService, source: std.Uri) FileOutputChannelModel {
        return .{ .allocator = allocator, .files_service = service, .source = source };
    }

    pub fn initBuffer(allocator: Allocator) FileOutputChannelModel {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *FileOutputChannelModel) void {
        if (self.content_owned) self.allocator.free(self.content);
        self.content = &.{};
        self.content_owned = false;
    }

    pub fn update(self: *FileOutputChannelModel, mode: Mode, till: ?usize) !void {
        const source = self.source orelse {
            if (mode == .Clear) self.clear();
            return;
        };
        if (mode != .Append) {
            self.start_offset = till orelse blk: {
                const service = self.files_service orelse return;
                const stat = service.stat(source) catch |err| switch (err) {
                    error.FileNotFound => break :blk 0,
                    else => return err,
                };
                break :blk std.math.cast(usize, stat.size) orelse return error.FileTooLarge;
            };
        }
        if (mode == .Clear) {
            self.clear();
            return;
        }
        const service = self.files_service orelse return;
        const bytes = service.readFile(self.allocator, source) catch |err| switch (err) {
            error.FileNotFound => return,
            else => return err,
        };
        defer self.allocator.free(bytes);
        // Rotation can make the file shorter than a previously cleared range.
        if (bytes.len < self.start_offset) self.start_offset = 0;
        const content = try self.allocator.dupe(u8, bytes[self.start_offset..]);
        if (self.content_owned) self.allocator.free(self.content);
        self.content = content;
        self.content_owned = true;
    }

    pub fn clear(self: *FileOutputChannelModel) void {
        if (self.content_owned) self.allocator.free(self.content);
        self.content = &.{};
        self.content_owned = false;
    }

    /// Appends to a source-less channel. File-backed models receive updates by
    /// re-reading their file through `update(.Append)`, matching upstream.
    pub fn append(self: *FileOutputChannelModel, bytes: []const u8) !void {
        if (bytes.len == 0) return;
        const old_len = self.content.len;
        const combined = try self.allocator.alloc(u8, old_len + bytes.len);
        @memcpy(combined[0..old_len], self.content);
        @memcpy(combined[old_len..], bytes);
        if (self.content_owned) self.allocator.free(self.content);
        self.content = combined;
        self.content_owned = true;
    }

    /// Replaces a source-less channel's content.
    pub fn replace(self: *FileOutputChannelModel, bytes: []const u8) !void {
        const copy = try self.allocator.dupe(u8, bytes);
        if (self.content_owned) self.allocator.free(self.content);
        self.content = copy;
        self.content_owned = true;
    }
};
