// Terminal subset of `src/vs/workbench/services/textfile/common/textFileService.ts`:
// The terminal disk provider decodes files and resolves editor inputs
// to filesystem paths. Native readers replace browser streams.
const std = @import("std");
const Io = std.Io;
const dispatch = @import("../../../../base/common/windowDispatch.zig");
const Allocator = std.mem.Allocator;
const file_service = @import("../../../../platform/files/common/fileService.zig");
const buffer_mod = @import("../../../../base/common/buffer.zig");
const encoding_mod = @import("./encoding.zig");
const DiskFileService = file_service.DiskFileService;
const VSBuffer = buffer_mod.VSBuffer;

const FileVersion = @import("../../../../platform/files/common/files.zig").FileVersion;

pub const ReadWithEncodingResult = struct {
    disk_version: FileVersion = .{},
    text: []u8,
    encoding: encoding_mod.Encoding,

    pub fn deinit(self: *@This(), allocator: Allocator) void {
        allocator.free(self.text);
    }
};

/// Resolved editor input. The terminal document uses a canonical filesystem
/// path for its model URI. The caller owns the decoded text and the path.
pub const ResolvedTextFile = struct {
    disk_version: FileVersion,
    text: []u8,
    encoding: encoding_mod.Encoding,
    absolute_path: []u8,

    pub fn deinit(self: *ResolvedTextFile, allocator: Allocator) void {
        allocator.free(self.text);
        allocator.free(self.absolute_path);
    }
};

/// Returns the filesystem path used as the editor model URI.
pub fn absolutePath(allocator: Allocator, io: Io, path: []const u8) ![]u8 {
    if (std.fs.path.isAbsolute(path)) return std.fs.path.resolve(allocator, &.{path});
    var buffer: [Io.Dir.max_path_bytes]u8 = undefined;
    if (Io.Dir.cwd().realPathFile(io, path, &buffer)) |length| {
        return try allocator.dupe(u8, buffer[0..length]);
    } else |_| {}
    var cwd_buffer: [Io.Dir.max_path_bytes]u8 = undefined;
    const cwd_length = try Io.Dir.cwd().realPathFile(io, ".", &cwd_buffer);
    return std.fs.path.resolve(allocator, &.{ cwd_buffer[0..cwd_length], path });
}

/// URI identity at the terminal filesystem boundary. Existing paths use
/// realpath (including symlinks); missing files are normalized lexically.
pub fn canonicalPath(allocator: Allocator, io: Io, path: []const u8) ![]const u8 {
    var buffer: [Io.Dir.max_path_bytes]u8 = undefined;
    if (Io.Dir.cwd().realPathFile(io, path, &buffer)) |length| {
        return allocator.dupe(u8, buffer[0..length]);
    } else |_| {}
    var cwd_buffer: [Io.Dir.max_path_bytes]u8 = undefined;
    const cwd_length = try Io.Dir.cwd().realPathFile(io, ".", &cwd_buffer);
    return std.fs.path.resolve(allocator, &.{ cwd_buffer[0..cwd_length], path });
}

pub fn samePath(allocator: Allocator, io: Io, left: []const u8, right: []const u8) bool {
    if (std.mem.eql(u8, left, right)) return true;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const resolved_left = canonicalPath(arena.allocator(), io, left) catch return false;
    const resolved_right = canonicalPath(arena.allocator(), io, right) catch return false;
    return std.mem.eql(u8, resolved_left, resolved_right);
}

pub const SaveParticipant = struct {
    context: *anyopaque,
    participate: *const fn (context: *anyopaque, model: *anyopaque) anyerror!void,
};

/// Real text-editor model save participant. The terminal working copy owns
/// the model, so the participant runs before the working copy snapshots it.
pub const DocumentSaveParticipant = struct {
    context: *anyopaque,
    participate: *const fn (*anyopaque, *@import("../../../../editor/common/model/textModel.zig").TextModel, Io) anyerror!void,
};

pub const SaveCompletion = @import("../../workingCopy/common/workingCopy.zig").SaveCompletion;

const Encoding = encoding_mod.Encoding;
const IConfigurationService = @import("../../../../platform/configuration/common/configuration.zig").IConfigurationService;

/// Snapshot the resource setting on the window thread before dispatching I/O.
/// Mirrors EncodingOracle.getPreferredReadEncoding in browser/textFileService.ts.
pub const ReadEncoding = struct {
    configured: Encoding = .utf8,
    preferred: ?Encoding = null,
    auto_guess: bool = false,
    candidates: encoding_mod.Candidates = .{},

    pub fn forResource(config: ?IConfigurationService, path: ?[]const u8) ReadEncoding {
        const service = config orelse return .{};
        var options: ReadEncoding = .{};
        if (service.getValueWithOverrides("files.encoding", .{ .resource = path })) |v| {
            if (v.* == .string) options.configured = Encoding.fromId(v.string) orelse .utf8;
        }
        if (service.getValueWithOverrides("files.autoGuessEncoding", .{ .resource = path })) |v| {
            options.auto_guess = v.* == .bool and v.bool;
        }
        if (service.getValueWithOverrides("files.candidateGuessEncodings", .{ .resource = path })) |v| {
            if (v.* == .array) for (v.array.items) |item| {
                if (item != .string) continue;
                options.candidates.insert(encoding_mod.guessableEncoding(item.string) orelse continue);
            };
        }
        return options;
    }

    pub fn select(self: ReadEncoding, allocator: Allocator, bytes: []const u8) !Encoding {
        const detected = try encoding_mod.detectEncodingFromBuffer(allocator, bytes, self.auto_guess, self.candidates);
        if (self.preferred) |preferred| {
            if (preferred == .utf8 and detected.encoding == .utf8_with_bom) return .utf8_with_bom;
            return preferred;
        }
        if (detected.encoding) |encoding| return encoding;
        return if (self.configured == .utf8_with_bom) .utf8 else self.configured;
    }
};

pub const TextFileService = struct {
    configuration: ?IConfigurationService = null,
    allocator: Allocator,
    files: *DiskFileService,
    notifications: ?@import("../../../../platform/notification/common/notification.zig").INotificationService = null,
    save_participants: std.ArrayList(SaveParticipant),
    document_save_participants: std.ArrayList(DocumentSaveParticipant) = .empty,

    pub fn init(allocator: Allocator, files: *DiskFileService) TextFileService {
        return .{
            .allocator = allocator,
            .files = files,
            .save_participants = .empty,
        };
    }

    pub fn deinit(self: *TextFileService) void {
        self.save_participants.deinit(self.allocator);
        self.document_save_participants.deinit(self.allocator);
    }

    pub fn addSaveParticipant(self: *TextFileService, context: *anyopaque, callback: *const fn (context: *anyopaque, model: *anyopaque) anyerror!void) !void {
        try self.save_participants.append(self.allocator, .{ .context = context, .participate = callback });
    }

    pub fn removeSaveParticipant(self: *TextFileService, context: *anyopaque) void {
        var index: usize = 0;
        while (index < self.save_participants.items.len) : (index += 1) {
            if (self.save_participants.items[index].context == context) {
                _ = self.save_participants.orderedRemove(index);
                return;
            }
        }
    }

    pub fn addDocumentSaveParticipant(self: *TextFileService, participant: DocumentSaveParticipant) !void {
        try self.document_save_participants.append(self.allocator, participant);
    }

    pub fn removeDocumentSaveParticipant(self: *TextFileService, context: *anyopaque) void {
        for (self.document_save_participants.items, 0..) |participant, i| {
            if (participant.context == context) {
                _ = self.document_save_participants.orderedRemove(i);
                return;
            }
        }
    }

    pub fn participateInDocumentSave(self: *TextFileService, model: *@import("../../../../editor/common/model/textModel.zig").TextModel, executor: Io) !void {
        var i: usize = 0;
        while (i < self.document_save_participants.items.len) {
            const participant = self.document_save_participants.items[i];
            // Upstream reports participant failure but continues saving.
            participant.participate(participant.context, model, executor) catch |err| {
                if (err == error.Canceled or err == error.CancellationError) return err;
                std.log.warn("Save participant failed: {s}", .{@errorName(err)});
            };
            try executor.checkCancel();
            if (i < self.document_save_participants.items.len and self.document_save_participants.items[i].context == participant.context) i += 1;
        }
    }

    pub fn exists(self: *TextFileService, path: []const u8) bool {
        return self.files.exists(path);
    }

    /// Reads the file as UTF-8 text; the caller owns the returned bytes.
    pub fn read(self: *TextFileService, path: []const u8, allocator: Allocator) ![]u8 {
        var data = try self.files.readFile(path);
        defer data.deinit(self.allocator);
        return data.toString(allocator);
    }

    pub fn readEncoding(self: *TextFileService, path: []const u8, preferred: ?Encoding) ReadEncoding {
        var options = ReadEncoding.forResource(self.configuration, path);
        options.preferred = preferred;
        return options;
    }

    /// The caller owns the decoded text.
    pub fn readWithEncoding(self: *TextFileService, path: []const u8, allocator: Allocator) !ReadWithEncodingResult {
        return self.readWithOptions(path, allocator, self.readEncoding(path, null));
    }

    /// ChangeEncodingAction needs just the encoding from readStream.
    /// Stop after the detection prefix, before materializing any text.
    pub fn guessEncoding(self: *TextFileService, path: []const u8, options: ReadEncoding) !Encoding {
        var stream = DecodedStream{ .allocator = self.allocator, .options = options, .out = null };
        stream.options.auto_guess = true;
        _ = try self.files.readFileStream(path, &stream);
        return stream.encoding;
    }

    const DecodedStream = struct {
        options: ReadEncoding,
        allocator: Allocator,
        out: ?*Io.Writer,
        encoding: Encoding = .utf8,

        pub fn consume(self: *DecodedStream, source: *Io.Reader) !void {
            self.encoding = encoding_mod.toDecodeStream(self.allocator, source, self.out, self.options) catch |err| switch (err) {
                error.WriteFailed => return error.OutOfMemory,
                else => return err,
            };
        }
    };

    pub fn readWithOptions(self: *TextFileService, path: []const u8, allocator: Allocator, options: ReadEncoding) !ReadWithEncodingResult {
        var out = Io.Writer.Allocating.init(allocator);
        defer out.deinit();
        var stream: DecodedStream = .{ .allocator = allocator, .options = options, .out = &out.writer };
        const version = try self.files.readFileStream(path, &stream);
        return .{ .disk_version = version, .text = try out.toOwnedSlice(), .encoding = stream.encoding };
    }

    pub fn resolve(self: *TextFileService, path: []const u8, allow_missing: bool) !ResolvedTextFile {
        return self.resolveWithOptions(path, allow_missing, self.readEncoding(path, null));
    }

    fn resolveWithOptions(self: *TextFileService, path: []const u8, allow_missing: bool, options: ReadEncoding) !ResolvedTextFile {
        const loaded = self.readWithOptions(path, self.allocator, options) catch |err| switch (err) {
            error.FileNotFound => if (allow_missing)
                ReadWithEncodingResult{ .text = try self.allocator.alloc(u8, 0), .encoding = options.preferred orelse options.configured }
            else
                return err,
            else => return err,
        };
        errdefer self.allocator.free(loaded.text);
        return .{
            .text = loaded.text,
            .disk_version = loaded.disk_version,
            .encoding = loaded.encoding,
            .absolute_path = try absolutePath(self.allocator, self.files.io, path),
        };
    }

    /// Encodes `text` with `encoding` (including a BOM for the BOM variants)
    /// and writes it, creating parent directories.
    pub fn writeWithEncoding(self: *TextFileService, path: []const u8, text: []const u8, encoding: encoding_mod.Encoding) !void {
        const bytes = try encoding_mod.encode(self.allocator, text, encoding);
        defer self.allocator.free(bytes);
        const data = VSBuffer{ .bytes = bytes };
        try self.files.writeFileEnsuringParents(path, data);
    }

    pub fn write(self: *TextFileService, path: []const u8, text: []const u8) !void {
        var data = try VSBuffer.fromString(self.allocator, text);
        defer data.deinit(self.allocator);
        try self.files.writeFileEnsuringParents(path, data);
    }
};

/// The window owns the async read; the blocking read and decode remain one
/// detached operation. The caller joins/cancels it before releasing the path.
pub const TextFileRead = struct {
    allocator: Allocator,
    service: *TextFileService,
    path: []u8,
    allow_missing: bool,
    options: ReadEncoding,
    executor: Io,
    future: Io.Future(anyerror!ResolvedTextFile),
    completion: @import("../../../../base/common/windowDispatch.zig").Task,
    listener: ?Listener,

    pub const Listener = struct {
        context: *anyopaque,
        queue: *@import("../../../../base/common/windowDispatch.zig").Queue,
        run: *const fn (*anyopaque, *TextFileRead) bool,
    };

    pub fn start(service: *TextFileService, path: []const u8, allow_missing: bool) !*TextFileRead {
        return startWithListener(service, path, allow_missing, null);
    }

    pub fn startWithListener(service: *TextFileService, path: []const u8, allow_missing: bool, listener: ?Listener) !*TextFileRead {
        return startWithEncoding(service, path, allow_missing, null, listener);
    }

    pub fn startWithEncoding(service: *TextFileService, path: []const u8, allow_missing: bool, preferred: ?Encoding, listener: ?Listener) !*TextFileRead {
        const allocator = service.allocator;
        const self = try allocator.create(TextFileRead);
        errdefer allocator.destroy(self);
        const executor = if (listener) |l| if (l.queue.scheduler != null) l.queue.io else service.files.io else service.files.io;
        self.* = .{ .allocator = allocator, .service = service, .executor = executor, .path = try allocator.dupe(u8, path), .allow_missing = allow_missing, .options = service.readEncoding(path, preferred), .future = undefined, .listener = listener, .completion = .{ .queue = if (listener) |l| l.queue else null, .context = self, .run = complete, .progress = true } };
        self.future = executor.async(run, .{self});
        return self;
    }

    fn run(self: *TextFileRead) anyerror!ResolvedTextFile {
        defer self.completion.post();
        return dispatch.workerCall(self.executor, TextFileService.resolveWithOptions, .{ self.service, self.path, self.allow_missing, self.options });
    }

    fn complete(context: *anyopaque, _: i64, _: bool) bool {
        const self: *TextFileRead = @ptrCast(@alignCast(context));
        const listener = self.listener.?;
        return listener.run(listener.context, self);
    }

    pub fn awaitResult(self: *TextFileRead) !ResolvedTextFile {
        return self.future.await(self.executor);
    }

    pub fn destroy(self: *TextFileRead) void {
        self.completion.schedule(null);
        self.allocator.free(self.path);
        self.allocator.destroy(self);
    }

    pub fn cancel(self: *TextFileRead) void {
        self.completion.detach();
        if (self.future.cancel(self.executor)) |value| {
            var loaded = value;
            loaded.deinit(self.allocator);
        } else |_| {}
        self.destroy();
    }
};

test "an interactive read may create a missing buffer while a reload preserves the missing-file error" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(dir);
    const path = try std.fs.path.join(allocator, &.{ dir, "missing.txt" });
    defer allocator.free(path);
    var files = DiskFileService.init(allocator, io);
    defer files.deinit();
    var service = TextFileService.init(allocator, &files);
    defer service.deinit();

    const open = try TextFileRead.start(&service, path, true);
    defer open.destroy();
    var empty = try open.awaitResult();
    defer empty.deinit(allocator);
    try std.testing.expectEqualStrings("", empty.text);
    try std.testing.expectEqualStrings(path, empty.absolute_path);
    try std.testing.expectEqual(encoding_mod.Encoding.utf8, empty.encoding);

    const reload = try TextFileRead.start(&service, path, false);
    defer reload.destroy();
    try std.testing.expectError(error.FileNotFound, reload.awaitResult());

    try tmp.dir.writeFile(io, .{ .sub_path = "missing.txt", .data = &.{ 0xff, 0xfe, 'A', 0 } });
    const existing = try TextFileRead.start(&service, path, false);
    defer existing.destroy();
    var loaded = try existing.awaitResult();
    defer loaded.deinit(allocator);
    try std.testing.expectEqualStrings("A", loaded.text);
    try std.testing.expectEqual(encoding_mod.Encoding.utf16le_with_bom, loaded.encoding);
}

test "TextFileService reads and writes text files" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &buffer);
    const root = buffer[0..root_len];
    const path = try std.fs.path.join(allocator, &.{ root, "nested", "file.txt" });
    defer allocator.free(path);

    var files = DiskFileService.init(allocator, io);
    defer files.deinit();
    var text_file_service = TextFileService.init(allocator, &files);
    try std.testing.expect(!text_file_service.exists(path));
    try text_file_service.write(path, "hello\nworld");
    try std.testing.expect(text_file_service.exists(path));
    const text = try text_file_service.read(path, allocator);
    defer allocator.free(text);
    try std.testing.expectEqualStrings("hello\nworld", text);
}

/// Empty-file encoding used by workspace create edits whose contents were not
/// supplied as already-encoded bytes.
pub fn getEncodedReadable(allocator: Allocator, config: ?IConfigurationService) ![]u8 {
    return encoding_mod.encode(allocator, "", ReadEncoding.forResource(config, null).configured);
}

test "encoding: explicit choice, BOM and configuration precedence" {
    const options: ReadEncoding = .{ .configured = .gb18030 };
    try std.testing.expectEqual(Encoding.gb18030, try options.select(std.testing.allocator, "\xd0\xf2"));
    try std.testing.expectEqual(Encoding.utf8_with_bom, try options.select(std.testing.allocator, &encoding_mod.UTF8_BOM));
    var explicit: ReadEncoding = .{ .preferred = .gb18030 };
    try std.testing.expectEqual(Encoding.gb18030, try explicit.select(std.testing.allocator, &encoding_mod.UTF8_BOM));
    explicit.preferred = .utf8;
    try std.testing.expectEqual(Encoding.utf8_with_bom, try explicit.select(std.testing.allocator, &encoding_mod.UTF8_BOM));
    try std.testing.expectEqual(Encoding.utf8, try (ReadEncoding{ .configured = .utf8_with_bom }).select(std.testing.allocator, "text"));
}
