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
const std_uri = @import("../../../../base/common/stdUri.zig");
const Mode = @import("../../../services/output/common/output.zig").OutputChannelUpdateMode;
const Allocator = std.mem.Allocator;

pub const FileOutputChannelModel = struct {
    allocator: Allocator,
    io: ?std.Io = null,
    files_service: ?files.IFileService = null,
    source: ?std.Uri = null,
    start_offset: usize = 0,
    /// Byte offset in `source` through which `buffer` is already populated.
    read_offset: usize = 0,
    /// Incremented whenever the prefix changes (clear, replace, or file shrink)
    /// so `OutputService` can append deltas in O(delta) without `getValue()`.
    replace_gen: u64 = 0,
    buffer: std.ArrayList(u8) = .empty,
    content: []u8 = &.{},

    pub fn init(allocator: Allocator, service: files.IFileService, source: std.Uri) FileOutputChannelModel {
        return .{ .allocator = allocator, .files_service = service, .source = source };
    }

    pub fn initBuffer(allocator: Allocator) FileOutputChannelModel {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *FileOutputChannelModel) void {
        self.buffer.deinit(self.allocator);
        self.content = &.{};
    }

    pub fn update(self: *FileOutputChannelModel, mode: Mode, till: ?usize) !void {
        const source = self.source orelse {
            if (mode == .Clear) self.clear();
            return;
        };
        const service = self.files_service orelse return;
        const stat_size: ?usize = blk: {
            const stat = service.stat(source) catch |err| switch (err) {
                error.FileNotFound => break :blk null,
                else => return err,
            };
            break :blk std.math.cast(usize, stat.size) orelse return error.FileTooLarge;
        };
        if (mode != .Append) {
            self.start_offset = till orelse (stat_size orelse 0);
            self.read_offset = self.start_offset;
            self.buffer.clearRetainingCapacity();
            self.content = self.buffer.items;
            self.replace_gen +%= 1;
        }
        if (mode == .Clear) {
            self.clear();
            return;
        }
        const file_size = stat_size orelse return;
        // Rotation can make the file shorter than a previously cleared or read range.
        if (file_size < self.start_offset or file_size < self.read_offset) {
            self.start_offset = 0;
            self.read_offset = 0;
            self.buffer.clearRetainingCapacity();
            self.content = self.buffer.items;
            self.replace_gen +%= 1;
        }
        if (mode == .Append and file_size == self.read_offset) return;

        // Incremental positional read for local `file:` logs avoids O(N^2)
        // full-file reads on every append notification.
        if (self.io) |io| {
            if (std.mem.eql(u8, source.scheme, "file")) {
                if (try self.readFileTail(io, source, file_size)) return;
            }
        }

        const bytes = service.readFile(self.allocator, source) catch |err| switch (err) {
            error.FileNotFound => return,
            else => return err,
        };
        defer self.allocator.free(bytes);
        if (bytes.len < self.start_offset or bytes.len < self.read_offset) {
            self.start_offset = 0;
            self.read_offset = 0;
            self.buffer.clearRetainingCapacity();
            self.replace_gen +%= 1;
        }
        const from = @max(self.start_offset, self.read_offset);
        if (bytes.len > from) {
            try self.buffer.appendSlice(self.allocator, bytes[from..]);
            self.read_offset = bytes.len;
            self.content = self.buffer.items;
        }
    }

    fn readFileTail(self: *FileOutputChannelModel, io: std.Io, source: std.Uri, file_size: usize) !bool {
        const from = @max(self.start_offset, self.read_offset);
        if (file_size <= from) return true;
        var scratch = std.heap.ArenaAllocator.init(self.allocator);
        defer scratch.deinit();
        const path = std_uri.fsPath(source, scratch.allocator()) catch return false;
        const file = std.Io.Dir.cwd().openFile(io, path, .{}) catch |err| switch (err) {
            error.FileNotFound => return true,
            else => return false,
        };
        defer file.close(io);
        const to_read = file_size - from;
        const old_len = self.buffer.items.len;
        try self.buffer.resize(self.allocator, old_len + to_read);
        const count = file.readPositionalAll(io, self.buffer.items[old_len..], from) catch {
            self.buffer.shrinkRetainingCapacity(old_len);
            return false;
        };
        self.buffer.shrinkRetainingCapacity(old_len + count);
        self.read_offset = from + count;
        self.content = self.buffer.items;
        return true;
    }

    pub fn clear(self: *FileOutputChannelModel) void {
        self.buffer.clearRetainingCapacity();
        self.content = self.buffer.items;
        self.replace_gen +%= 1;
    }

    /// Appends to a source-less channel with geometric buffer growth.
    pub fn append(self: *FileOutputChannelModel, bytes: []const u8) !void {
        if (bytes.len == 0) return;
        try self.buffer.appendSlice(self.allocator, bytes);
        self.content = self.buffer.items;
    }

    /// Replaces a source-less channel's content.
    pub fn replace(self: *FileOutputChannelModel, bytes: []const u8) !void {
        self.buffer.clearRetainingCapacity();
        try self.buffer.appendSlice(self.allocator, bytes);
        self.content = self.buffer.items;
        self.replace_gen +%= 1;
    }
};
