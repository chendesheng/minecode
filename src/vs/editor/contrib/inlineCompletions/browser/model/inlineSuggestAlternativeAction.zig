// Port of
// `src/vs/editor/contrib/inlineCompletions/browser/model/InlineSuggestAlternativeAction.ts`.
//
// Theme icons are presentation data; the portable contract keeps the label and
// command identity used by the action and by telemetry/toString.
const std = @import("std");

pub const Command = struct {
    id: []const u8,
    title: []const u8 = "",
};

pub const InlineSuggestAlternativeAction = struct {
    label: []const u8,
    command: Command,
    /// The browser action resolves this asynchronously; callers that only need
    /// the label may leave it unresolved.
    count: ?usize = null,
};

pub fn toString(action: ?InlineSuggestAlternativeAction) ?[]const u8 {
    const value = action orelse return null;
    return value.command.id;
}

test "alternative action stringifies by command id" {
    const action = InlineSuggestAlternativeAction{ .label = "Accept word", .command = .{ .id = "editor.action.inlineSuggest.acceptNextWord" } };
    try std.testing.expectEqualStrings("editor.action.inlineSuggest.acceptNextWord", toString(action).?);
    try std.testing.expect(toString(null) == null);
}
