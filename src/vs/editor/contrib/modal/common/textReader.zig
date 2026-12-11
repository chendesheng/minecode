// Native modal engine helper (not a VS Code upstream port).
// A command-local, read-only view of the model. Do not retain this view across
// editor callbacks or edits.
const std = @import("std");
const String = @import("../../../../base/common/strings.zig").String;
const TextModel = @import("../../../common/model/textModel.zig").TextModel;
const Position = @import("../../../common/core/position.zig").Position;

pub const TextReader = struct {
    model: *TextModel,
    len: usize,
    // Non-LF models are materialized once as native text (real CRLF line
    // endings), so the reader's offsets match the model offsets the Helix
    // engine uses. The cluster-local grapheme helpers treat CRLF as one
    // grapheme cluster. This fallback is command-local and not retained.
    flat: ?String = null,
    line_storage: String = String.Empty,
    line: ?Line = null,

    pub const Line = struct {
        start: usize,
        bytes: []const u8,
    };

    pub fn init(model: *TextModel) !TextReader {
        if (model.getEOL() != .LF) {
            const value = try model.getValue(null, false);
            return .{ .model = model, .len = value.items.len, .flat = value };
        }
        return .{ .model = model, .len = model.getValueLength(null, false) };
    }

    pub fn deinit(self: *TextReader) void {
        if (self.flat) |value| value.deinit();
        self.line_storage.deinit();
    }

    // A read line excludes its terminating LF. At the line end the
    // reader synthesizes that byte, unless this is the end of the document.
    pub fn lineAt(self: *TextReader, offset: usize) !Line {
        std.debug.assert(offset <= self.len);
        if (self.flat) |value| return .{ .start = 0, .bytes = value.items };
        if (self.line) |line| {
            if (offset >= line.start and offset - line.start <= line.bytes.len) return line;
        }
        const position = self.model.getPositionAt(offset);
        const start = self.model.getOffsetAt(Position.init(position.lineNumber, 1));
        const content = try self.model.getLineContent(position.lineNumber);
        self.line_storage.deinit();
        self.line_storage = content;
        self.line = .{ .start = start, .bytes = self.line_storage.items };
        return self.line.?;
    }

    pub fn byteAt(self: *TextReader, offset: usize) !u8 {
        std.debug.assert(offset < self.len);
        const line = try self.lineAt(offset);
        const index = offset - line.start;
        return if (index < line.bytes.len) line.bytes[index] else '\n';
    }
};
