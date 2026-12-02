// Port of
// `src/vs/editor/contrib/inlineCompletions/browser/model/textModelValueReference.ts`.
//
// An immutable view of a model at a snapshot version. Upstream logs (and will
// eventually throw) when the underlying model changes; the terminal keeps the
// log-only behavior so stale inline-completion data is reported without
// crashing the session.
const std = @import("std");
const TextModel = @import("../../../../common/model/textModel.zig").TextModel;
const Position = @import("../../../../common/core/position.zig").Position;
const Range = @import("../../../../common/core/range.zig").Range;
const TextLength = @import("../../../../common/core/text/textLength.zig").TextLength;
const String = @import("../../../../../base/common/strings.zig").String;

pub const TextModelValueReference = struct {
    model: *TextModel,
    version: u32,

    pub fn snapshot(model: *TextModel) TextModelValueReference {
        return .{ .model = model, .version = model.getVersionId() };
    }

    pub fn uri(self: TextModelValueReference) std.Uri {
        return self.model.uri();
    }

    pub fn targets(self: TextModelValueReference, other: *TextModel) bool {
        return sameUri(self.model.uri(), other.uri());
    }

    pub fn getValueOfRange(self: TextModelValueReference, range: Range) !String {
        self.assertValid();
        return self.model.getValueInRange(range, null);
    }

    pub fn getLineLength(self: TextModelValueReference, line_number: usize) usize {
        self.assertValid();
        return self.model.getLineLength(line_number);
    }

    pub fn length(self: TextModelValueReference) TextLength {
        self.assertValid();
        const last_line = self.model.getLineCount();
        return .{ .lineCount = last_line - 1, .columnCount = self.model.getLineLength(last_line) };
    }

    pub fn getEOL(self: TextModelValueReference) @import("../../../../common/core/misc/eolCounter.zig").EOL {
        self.assertValid();
        return self.model.getEOL();
    }

    pub fn getPositionAt(self: TextModelValueReference, offset: usize) Position {
        self.assertValid();
        return self.model.getPositionAt(offset);
    }

    pub fn getValueInRange(self: TextModelValueReference, range: Range) !String {
        self.assertValid();
        return self.model.getValueInRange(range, null);
    }

    pub fn getVersionId(self: TextModelValueReference) u32 {
        return self.version;
    }

    pub fn dangerouslyGetUnderlyingModel(self: TextModelValueReference) *TextModel {
        return self.model;
    }

    fn assertValid(self: TextModelValueReference) void {
        const current = self.model.getVersionId();
        if (current != self.version) {
            std.log.scoped(.inline_completions).warn("text model changed: expected version {d}, got {d}", .{ self.version, current });
        }
    }
};

fn sameUri(a: std.Uri, b: std.Uri) bool {
    if (!std.ascii.eqlIgnoreCase(a.scheme, b.scheme)) return false;
    if ((a.host == null) != (b.host == null)) return false;
    if (a.host) |host| if (!std.ascii.eqlIgnoreCase(componentText(host), componentText(b.host.?))) return false;
    return std.mem.eql(u8, componentText(a.path), componentText(b.path)) and
        sameOptionalComponent(a.query, b.query) and
        sameOptionalComponent(a.fragment, b.fragment);
}

fn componentText(component: std.Uri.Component) []const u8 {
    return switch (component) {
        .raw, .percent_encoded => |text| text,
    };
}

fn sameOptionalComponent(a: ?std.Uri.Component, b: ?std.Uri.Component) bool {
    if ((a == null) != (b == null)) return false;
    if (a) |left| return std.mem.eql(u8, componentText(left), componentText(b.?));
    return true;
}

test "text model value reference snapshots values and targets" {
    const test_support = @import("../../../../test/common/port/testSupport.zig");
    var ctx = try test_support.TestModel.init(std.testing.allocator, "hello\nworld", "nullLanguage");
    defer ctx.deinit();
    const reference = TextModelValueReference.snapshot(ctx.model);
    try std.testing.expect(reference.targets(ctx.model));
    try std.testing.expectEqual(reference.getVersionId(), ctx.model.getVersionId());
    try std.testing.expectEqual(@as(usize, 1), reference.length().lineCount);
    try std.testing.expectEqual(@as(usize, 5), reference.length().columnCount);
    const value = try reference.getValueInRange(Range.init(1, 1, 1, 6));
    defer value.deinit();
    try std.testing.expectEqualStrings("hello", value.items);
    try std.testing.expectEqualStrings("hello", (try reference.getValueOfRange(Range.init(1, 1, 1, 6))).items);
}
