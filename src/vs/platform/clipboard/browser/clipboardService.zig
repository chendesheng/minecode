// Port of `src/vs/platform/clipboard/browser/clipboardService.ts` adapted to
// the terminal `ui.clipboard` transport.
//
// OSC 52 delivers user-invoked text copies to the outer terminal's clipboard;
// the in-memory value retains the copied bytes for terminals that do not
// support clipboard escape sequences. Reading the system clipboard delegates
// to `ui.clipboard.readSystemText` and falls back to the in-memory copy.
//
// Terminal adaptation: a terminal clipboard carries `text/plain` only. VS Code
// writes additional in-memory formats (`application/vnd.code.copymetadata` and
// provider copy metadata) into the native clipboard and reads them back from
// the paste event's `DataTransfer`. Those formats are retained in-memory here
// and exposed by `metadataFor` only while the pasted text matches the text
// they were written with, matching `InMemoryClipboardMetadataManager.get`.
// Explorer file cut/copy also retains an in-memory resource list for paste
// (`writeResources`/`readResources`/`hasResources`); writing text clears it.
const std = @import("std");
const ui = @import("ui");
const clipboard = @import("../common/clipboardService.zig");
const std_uri = @import("../../../base/common/stdUri.zig");
const IClipboardService = clipboard.IClipboardService;

pub const NativeClipboard = struct {
    context: *anyopaque,
    read_text: *const fn (context: *anyopaque, allocator: std.mem.Allocator) anyerror!?[]u8,
    write_text: *const fn (context: *anyopaque, text: []const u8) anyerror!void,
};

pub const ClipboardService = struct {
    allocator: std.mem.Allocator,
    native_io: ?std.Io = null,
    native_clipboard: ?NativeClipboard = null,
    text: ?[]u8 = null,
    linewise: bool = false,
    segments: []const []const u8 = &.{},
    output: ?*std.Io.Writer = null,
    /// In-memory clipboard formats keyed by mime type. Values are owned.
    metadata: std.StringHashMapUnmanaged([]u8) = .empty,
    /// In-memory Explorer resource clipboard. Upstream keeps this alongside
    /// the browser clipboard's custom resource format.
    resources: []std.Uri = &.{},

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

    pub fn attachNativeClipboard(self: *ClipboardService, native: ?NativeClipboard) void {
        self.native_clipboard = native;
    }

    pub fn interface(self: *ClipboardService) IClipboardService {
        return .{
            .context = self,
            .write_text = writeText,
            .read_text = readText,
            .write_editor_text = writeEditorText,
            .read_editor_text = readEditorText,
            .write_metadata = writeFormat,
            .metadata_for = readFormat,
            .write_resources = writeResources,
            .read_resources = readResources,
            .has_resources = hasResources,
        };
    }

    fn freeResources(self: *ClipboardService) void {
        for (self.resources) |resource| freeUri(self.allocator, resource);
        self.allocator.free(self.resources);
        self.resources = &.{};
    }

    fn freeUri(allocator: std.mem.Allocator, uri: std.Uri) void {
        allocator.free(uri.scheme);
        if (uri.user) |component| freeComponent(allocator, component);
        if (uri.password) |component| freeComponent(allocator, component);
        if (uri.host) |component| freeComponent(allocator, component);
        freeComponent(allocator, uri.path);
        if (uri.query) |component| freeComponent(allocator, component);
        if (uri.fragment) |component| freeComponent(allocator, component);
    }

    fn freeComponent(allocator: std.mem.Allocator, component: std.Uri.Component) void {
        switch (component) {
            .raw => |value| allocator.free(value),
            .percent_encoded => |value| allocator.free(value),
        }
    }

    fn writeResources(context: *anyopaque, resources: []const std.Uri) !void {
        const self: *ClipboardService = @ptrCast(@alignCast(context));
        const owned = try self.allocator.alloc(std.Uri, resources.len);
        var initialized: usize = 0;
        errdefer {
            for (owned[0..initialized]) |resource| freeUri(self.allocator, resource);
            self.allocator.free(owned);
        }
        for (resources, owned) |resource, *slot| {
            slot.* = try std_uri.clone(self.allocator, resource);
            initialized += 1;
        }
        self.freeResources();
        self.resources = owned;
    }

    fn readResources(context: *anyopaque, allocator: std.mem.Allocator) ![]std.Uri {
        const self: *ClipboardService = @ptrCast(@alignCast(context));
        const result = try allocator.alloc(std.Uri, self.resources.len);
        var initialized: usize = 0;
        errdefer {
            for (result[0..initialized]) |resource| freeUri(allocator, resource);
            allocator.free(result);
        }
        for (self.resources, result) |resource, *slot| {
            slot.* = try std_uri.clone(allocator, resource);
            initialized += 1;
        }
        return result;
    }

    fn hasResources(context: *anyopaque) bool {
        const self: *ClipboardService = @ptrCast(@alignCast(context));
        return self.resources.len > 0;
    }

    fn writeFormat(context: *anyopaque, mime: []const u8, value: []const u8) !void {
        const self: *ClipboardService = @ptrCast(@alignCast(context));
        try self.writeMetadata(mime, value);
    }

    fn readFormat(context: *anyopaque, text: []const u8, mime: []const u8) ?[]const u8 {
        const self: *ClipboardService = @ptrCast(@alignCast(context));
        return self.metadataFor(text, mime);
    }

    fn readText(context: *anyopaque, a: std.mem.Allocator) ![]u8 {
        const self: *ClipboardService = @ptrCast(@alignCast(context));
        if (self.native_clipboard) |native| {
            if (try native.read_text(native.context, a)) |text| return text;
        }
        if (self.native_io) |io| {
            if (ui.clipboard.readSystemText(a, io)) |text| return text;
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
        self.freeResources();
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
        if (self.native_clipboard) |native| {
            try native.write_text(native.context, copy);
        } else if (self.output) |writer| {
            try ui.clipboard.writeOsc52(self.allocator, writer, copy);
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

    const api = service.interface();
    try api.writeText("copied");
    try api.writeMetadata("application/vnd.code.copymetadata", "{\"id\":\"x\"}");
    try std.testing.expectEqualStrings("{\"id\":\"x\"}", api.metadataFor("copied", "application/vnd.code.copymetadata").?);
    try std.testing.expect(api.metadataFor("other", "application/vnd.code.copymetadata") == null);
    try api.writeText("next");
    try std.testing.expect(api.metadataFor("next", "application/vnd.code.copymetadata") == null);
}
