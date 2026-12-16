// Port of the text clipboard contract in
// src/vs/platform/clipboard/common/clipboardService.ts.
const instantiation = @import("../../instantiation/common/instantiation.zig");

pub const clipboard_service_id = instantiation.ServiceIdentifier(IClipboardService, "clipboardService");

/// Synchronously borrowed native clipboard text with terminal-local metadata.
pub const ClipboardText = struct {
    text: []const u8,
    linewise: bool = false,
    multicursor_text: []const []const u8 = &.{},
};

pub const IClipboardService = struct {
    context: *anyopaque,
    write_text: *const fn (*anyopaque, []const u8) anyerror!void,
    write_editor_text: ?*const fn (*anyopaque, ClipboardText) anyerror!void = null,
    read_editor_text: ?*const fn (*anyopaque) ?ClipboardText = null,

    read_text: ?*const fn (*anyopaque, @import("std").mem.Allocator) anyerror![]u8 = null,

    /// Optional terminal-local formats. The returned metadata is borrowed
    /// until the next write and is valid only for matching clipboard text.
    write_metadata: ?*const fn (*anyopaque, []const u8, []const u8) anyerror!void = null,
    metadata_for: ?*const fn (*anyopaque, []const u8, []const u8) ?[]const u8 = null,

    pub fn writeMetadata(self: IClipboardService, mime: []const u8, value: []const u8) !void {
        if (self.write_metadata) |write| try write(self.context, mime, value);
    }

    pub fn metadataFor(self: IClipboardService, text: []const u8, mime: []const u8) ?[]const u8 {
        const read = self.metadata_for orelse return null;
        return read(self.context, text, mime);
    }

    pub fn readText(self: IClipboardService, allocator: @import("std").mem.Allocator) ![]u8 {
        if (self.read_text) |read| return read(self.context, allocator);
        const value = self.readEditorText();
        return allocator.dupe(u8, if (value) |clip| clip.text else "");
    }

    pub fn writeEditorText(self: IClipboardService, value: ClipboardText) !void {
        if (self.write_editor_text) |write| return write(self.context, value);
        return self.writeText(value.text);
    }

    pub fn readEditorText(self: IClipboardService) ?ClipboardText {
        const read = self.read_editor_text orelse return null;
        return read(self.context);
    }

    pub fn writeText(self: IClipboardService, text: []const u8) !void {
        try self.write_text(self.context, text);
    }
};
