// Terminal adapter for IClipboardService. OSC 52 delivers user-invoked text
// copies to the outer terminal's clipboard; the in-memory value retains the
// copied bytes for terminals that do not support clipboard escape sequences.
// Reading the system clipboard is intentionally not emulated with OSC queries.
//
// Terminal adaptation: a terminal clipboard carries `text/plain` only. VS Code
// writes additional in-memory formats (`application/vnd.code.copymetadata` and
// provider copy metadata) into the native clipboard and reads them back from
// the paste event's `DataTransfer`. The TUI cannot round-trip those formats
// through OSC 52, so they are retained here and handed to the in-process paste
// boundary. `metadataFor` only exposes formats for the text they were written
// with, matching `InMemoryClipboardMetadataManager.get`.
const std = @import("std");
const clipboard = @import("../vs/platform/clipboard/common/clipboardService.zig");
const IClipboardService = clipboard.IClipboardService;

pub const ClipboardService = struct {
    allocator: std.mem.Allocator,
    native_io: ?std.Io = null,
    text: ?[]u8 = null,
    linewise: bool = false,
    segments: []const []const u8 = &.{},
    output: ?*std.Io.Writer = null,
    /// In-memory clipboard formats keyed by mime type. Values are owned.
    metadata: std.StringHashMapUnmanaged([]u8) = .empty,

    pub fn init(allocator: std.mem.Allocator) ClipboardService {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *ClipboardService) void {
        self.clear();
        self.metadata.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn attachOutput(self: *ClipboardService, output: ?*std.Io.Writer) void {
        self.output = output;
    }

    pub fn interface(self: *ClipboardService) IClipboardService {
        return .{ .context = self, .write_text = writeText, .read_text = readText, .write_editor_text = writeEditorText, .read_editor_text = readEditorText };
    }

    fn readText(context: *anyopaque, a: std.mem.Allocator) ![]u8 {
        const self: *ClipboardService = @ptrCast(@alignCast(context));
        if (self.native_io) |io| {
            const commands: []const []const []const u8 = switch (@import("builtin").os.tag) {
                .macos => &.{&.{"pbpaste"}},
                .windows => &.{&.{ "powershell.exe", "-NoProfile", "-NonInteractive", "-Command", "[Console]::OutputEncoding = [Text.UTF8Encoding]::new($false); [Console]::Write((Get-Clipboard -Raw))" }},
                .linux, .freebsd => &.{ &.{ "wl-paste", "--no-newline" }, &.{ "xclip", "-selection", "clipboard", "-out" } },
                else => &.{},
            };
            for (commands) |argv| {
                const result = std.process.run(a, io, .{ .argv = argv }) catch continue;
                defer a.free(result.stderr);
                if (result.term == .exited and result.term.exited == 0) return result.stdout;
                a.free(result.stdout);
            }
        }
        return a.dupe(u8, self.text orelse "");
    }

    fn writeText(context: *anyopaque, text: []const u8) !void {
        return writeEditorText(context, .{ .text = text });
    }

    fn clear(self: *ClipboardService) void {
        if (self.text) |old| self.allocator.free(old);
        for (self.segments) |segment| self.allocator.free(segment);
        self.allocator.free(self.segments);
        self.text = null;
        self.segments = &.{};
        self.linewise = false;
        self.clearMetadata();
    }

    fn readEditorText(context: *anyopaque) ?clipboard.ClipboardText {
        const self: *ClipboardService = @ptrCast(@alignCast(context));
        return .{ .text = self.text orelse return null, .linewise = self.linewise, .multicursor_text = self.segments };
    }

    fn writeEditorText(context: *anyopaque, value: clipboard.ClipboardText) !void {
        const self: *ClipboardService = @ptrCast(@alignCast(context));
        const copy = try self.allocator.dupe(u8, value.text);
        errdefer self.allocator.free(copy);
        const segments = try self.allocator.alloc([]const u8, value.multicursor_text.len);
        errdefer self.allocator.free(segments);
        var initialized: usize = 0;
        errdefer for (segments[0..initialized]) |segment| self.allocator.free(segment);
        for (value.multicursor_text, segments) |segment, *slot| {
            slot.* = try self.allocator.dupe(u8, segment);
            initialized += 1;
        }
        if (self.output) |writer| {
            const encoder = std.base64.standard.Encoder;
            const encoded = try self.allocator.alloc(u8, encoder.calcSize(copy.len));
            defer self.allocator.free(encoded);
            _ = encoder.encode(encoded, copy);
            try writer.print("\x1b]52;c;{s}\x1b\\", .{encoded});
            try writer.flush();
        }
        self.clear();
        self.text = copy;
        self.linewise = value.linewise;
        self.segments = segments;
    }

    /// Stores one in-memory clipboard format. Mirrors writing a non-text format
    /// to the browser clipboard: the value belongs to the current text and is
    /// replaced when the same format is written again.
    pub fn writeMetadata(self: *ClipboardService, mime: []const u8, value: []const u8) !void {
        const owned_value = try self.allocator.dupe(u8, value);
        errdefer self.allocator.free(owned_value);
        if (self.metadata.fetchRemove(mime)) |removed| {
            self.allocator.free(removed.key);
            self.allocator.free(removed.value);
        }
        const owned_mime = try self.allocator.dupe(u8, mime);
        errdefer self.allocator.free(owned_mime);
        try self.metadata.put(self.allocator, owned_mime, owned_value);
    }

    /// Borrowed format value, present only while `pasted_text` is still the
    /// text the formats were written with.
    pub fn metadataFor(self: *const ClipboardService, pasted_text: []const u8, mime: []const u8) ?[]const u8 {
        const text = self.text orelse return null;
        if (!std.mem.eql(u8, text, pasted_text)) return null;
        return self.metadata.get(mime);
    }

    pub fn clearMetadata(self: *ClipboardService) void {
        var iterator = self.metadata.iterator();
        while (iterator.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            self.allocator.free(entry.value_ptr.*);
        }
        self.metadata.clearRetainingCapacity();
    }
};

test "clipboardService: explicit text copy emits OSC 52 and retains exact bytes" {
    const allocator = std.testing.allocator;
    var service = ClipboardService.init(allocator);
    defer service.deinit();
    var output: std.Io.Writer.Allocating = .init(allocator);
    defer output.deinit();
    service.attachOutput(&output.writer);
    try service.interface().writeText("a\n");
    try std.testing.expectEqualStrings("a\n", service.text.?);
    try std.testing.expectEqualStrings("\x1b]52;c;YQo=\x1b\\", output.written());
    service.attachOutput(null);
    try service.interface().writeText("b");
    try std.testing.expectEqualStrings("b", service.text.?);
}

test "clipboardService: in-memory formats follow the copied text" {
    const allocator = std.testing.allocator;
    var service = ClipboardService.init(allocator);
    defer service.deinit();

    try service.interface().writeText("copied");
    try service.writeMetadata("application/vnd.code.copymetadata", "{\"id\":\"x\"}");
    try std.testing.expectEqualStrings("{\"id\":\"x\"}", service.metadataFor("copied", "application/vnd.code.copymetadata").?);
    // A different paste (external clipboard contents) must not receive them.
    try std.testing.expect(service.metadataFor("other", "application/vnd.code.copymetadata") == null);
    // The next copy replaces the formats.
    try service.interface().writeText("next");
    try std.testing.expect(service.metadataFor("next", "application/vnd.code.copymetadata") == null);
}
