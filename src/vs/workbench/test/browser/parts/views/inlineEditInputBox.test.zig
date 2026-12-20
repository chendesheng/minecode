// Port of `src/vs/workbench/test/browser/parts/views/inlineEditInputBox.test.ts`.
//
// Terminal adaptation: the browser InputBox DOM events are driven through the
// terminal `ui.Window` document. Focus changes commit synchronously in the
// terminal, so the upstream `timeout(0)` awaits are unnecessary. The two
// context-menu focus cases have no terminal input context menu and are omitted.

const std = @import("std");
const ui = @import("ui");
const views = @import("../../../../common/views.zig");
const severity = @import("../../../../../base/common/severity.zig");
const inline_mod = @import("../../../../browser/parts/views/inlineEditInputBox.zig");
const InlineEditInputBox = inline_mod.InlineEditInputBox;

const FinishedEntry = struct {
    value: []u8,
    success: bool,
};

const Recorder = struct {
    const Mode = enum { none, bad_error, info, warning, info_when_empty };

    allocator: std.mem.Allocator,
    mode: Mode = .none,
    finished: std.ArrayList(FinishedEntry) = .empty,

    fn deinit(self: *Recorder) void {
        for (self.finished.items) |entry| self.allocator.free(entry.value);
        self.finished.deinit(self.allocator);
    }

    fn validationMessage(context: *anyopaque, value: []const u8) ?views.EditableMessage {
        const self: *Recorder = @ptrCast(@alignCast(context));
        return switch (self.mode) {
            .none => null,
            .bad_error => if (std.mem.eql(u8, value, "bad"))
                .{ .content = "Error", .severity = .Error }
            else
                null,
            .info => .{ .content = "Info", .severity = .Info },
            .warning => .{ .content = "Warning", .severity = .Warning },
            .info_when_empty => if (std.mem.eql(u8, value, "bad"))
                .{ .content = "Error", .severity = .Error }
            else if (value.len == 0)
                .{ .content = "Info", .severity = .Info }
            else
                null,
        };
    }

    fn onFinish(context: *anyopaque, value: []const u8, success: bool) void {
        const self: *Recorder = @ptrCast(@alignCast(context));
        const copy = self.allocator.dupe(u8, value) catch return;
        self.finished.append(self.allocator, .{ .value = copy, .success = success }) catch {
            self.allocator.free(copy);
        };
    }

    fn data(self: *Recorder, placeholder: ?[]const u8, starting_value: ?[]const u8) views.IEditableData {
        return .{
            .context = self,
            .validation_message = validationMessage,
            .placeholder = placeholder,
            .starting_value = starting_value,
            .on_finish = onFinish,
        };
    }
};

const Fixture = struct {
    allocator: std.mem.Allocator,
    window: *ui.Window,
    root: *ui.Node,
    container: *ui.Node,

    fn init(allocator: std.mem.Allocator) !Fixture {
        const window = try allocator.create(ui.Window);
        errdefer allocator.destroy(window);
        window.* = try ui.Window.init(allocator, .{ .cols = 40, .rows = 6 });
        errdefer window.deinit();
        const doc = window.document();
        const root = try doc.createElement(.div);
        doc.setRoot(root);
        try root.setStyle(.{ .position = .relative, .width = .{ .cells = 40 }, .height = .{ .cells = 6 } });
        const container = try doc.createElement(.div);
        try container.setStyle(.{ .position = .relative, .width = .{ .cells = 30 }, .height = .{ .cells = 6 } });
        _ = try root.appendChild(container);
        return .{ .allocator = allocator, .window = window, .root = root, .container = container };
    }

    fn deinit(self: *Fixture) void {
        self.window.deinit();
        self.allocator.destroy(self.window);
    }

    fn press(self: *Fixture, key: ui.Key) void {
        var event = ui.KeyEvent{ .key = key };
        self.window.document().dispatchEvent(&event);
    }
};

test "InlineEditInputBox initializes the value and selection and accepts on Enter" {
    const allocator = std.testing.allocator;
    var fixture = try Fixture.init(allocator);
    defer fixture.deinit();
    var recorder = Recorder{ .allocator = allocator };
    defer recorder.deinit();

    const edit = try InlineEditInputBox.create(allocator, fixture.container, recorder.data(null, null), .{
        .aria_label = "Rename",
        .value = "file.txt",
        .selection = .{ .start = 0, .end = 4 },
        .width = 24,
    });
    const input = edit.inputElement().?;
    try std.testing.expectEqualStrings("file.txt", edit.getValue());
    const selection = edit.input_box.getSelection().?;
    try std.testing.expectEqual(@as(usize, 0), selection.start);
    try std.testing.expectEqual(@as(usize, 4), selection.end);
    try std.testing.expectEqual(input, fixture.window.document().focusedElement());

    try edit.setValue("other.txt");
    fixture.press(.enter);

    try std.testing.expectEqual(@as(usize, 1), recorder.finished.items.len);
    try std.testing.expectEqualStrings("other.txt", recorder.finished.items[0].value);
    try std.testing.expect(recorder.finished.items[0].success);
    try std.testing.expectEqual(@as(?*ui.Node, null), fixture.container.firstChild());
}

test "InlineEditInputBox keeps editing on Enter with an error and cancels on Escape" {
    const allocator = std.testing.allocator;
    var fixture = try Fixture.init(allocator);
    defer fixture.deinit();
    var recorder = Recorder{ .allocator = allocator, .mode = .bad_error };
    defer recorder.deinit();

    const edit = try InlineEditInputBox.create(allocator, fixture.container, recorder.data(null, null), .{
        .aria_label = "Rename",
        .value = "good",
        .width = 24,
    });
    try edit.setValue("bad");
    fixture.press(.enter);
    try std.testing.expectEqual(@as(usize, 0), recorder.finished.items.len);
    try std.testing.expect(fixture.container.firstChild() != null);
    try std.testing.expectEqualStrings("Error", edit.validationMessage().?.content);

    fixture.press(.escape);
    try std.testing.expectEqual(@as(usize, 1), recorder.finished.items.len);
    try std.testing.expectEqualStrings("bad", recorder.finished.items[0].value);
    try std.testing.expect(!recorder.finished.items[0].success);
    try std.testing.expectEqual(@as(?*ui.Node, null), fixture.container.firstChild());
}

test "InlineEditInputBox accepts values with non-error messages" {
    const allocator = std.testing.allocator;
    var fixture = try Fixture.init(allocator);
    defer fixture.deinit();
    var recorder = Recorder{ .allocator = allocator, .mode = .info };
    defer recorder.deinit();

    const edit = try InlineEditInputBox.create(allocator, fixture.container, recorder.data(null, null), .{
        .aria_label = "Rename",
        .value = "name",
        .width = 24,
    });
    try std.testing.expect(edit.isInputValid());
    try std.testing.expectEqual(severity.Severity.Info, edit.validationMessage().?.severity);
    fixture.press(.enter);

    try std.testing.expectEqual(@as(usize, 1), recorder.finished.items.len);
    try std.testing.expectEqualStrings("name", recorder.finished.items[0].value);
    try std.testing.expect(recorder.finished.items[0].success);
}

test "InlineEditInputBox refreshes messages on value changes without key events" {
    const allocator = std.testing.allocator;
    var fixture = try Fixture.init(allocator);
    defer fixture.deinit();
    var recorder = Recorder{ .allocator = allocator, .mode = .info_when_empty };
    defer recorder.deinit();

    const edit = try InlineEditInputBox.create(allocator, fixture.container, recorder.data(null, null), .{
        .aria_label = "Rename",
        .value = "name",
        .width = 24,
    });
    try std.testing.expect(edit.validationMessage() == null);
    try edit.setValue("");
    try std.testing.expectEqual(severity.Severity.Info, edit.validationMessage().?.severity);
    try edit.setValue("bad");
    try std.testing.expectEqual(severity.Severity.Error, edit.validationMessage().?.severity);
    try edit.setValue("");
    try std.testing.expectEqual(severity.Severity.Info, edit.validationMessage().?.severity);
    try edit.setValue("name");
    try std.testing.expect(edit.validationMessage() == null);

    edit.dispose();
    try std.testing.expectEqual(@as(usize, 0), recorder.finished.items.len);
}

test "InlineEditInputBox accepts valid values and cancels invalid values when focus moves elsewhere" {
    const allocator = std.testing.allocator;
    var fixture = try Fixture.init(allocator);
    defer fixture.deinit();
    var recorder = Recorder{ .allocator = allocator, .mode = .bad_error };
    defer recorder.deinit();

    const elsewhere = try fixture.window.document().createElement(.div);
    elsewhere.setFocusable(true);
    _ = try fixture.root.appendChild(elsewhere);

    _ = try InlineEditInputBox.create(allocator, fixture.container, recorder.data(null, null), .{
        .aria_label = "Rename",
        .value = "good",
        .width = 24,
    });
    _ = elsewhere.focus();
    try std.testing.expectEqual(@as(usize, 1), recorder.finished.items.len);
    try std.testing.expectEqualStrings("good", recorder.finished.items[0].value);
    try std.testing.expect(recorder.finished.items[0].success);

    const invalid = try InlineEditInputBox.create(allocator, fixture.container, recorder.data(null, null), .{
        .aria_label = "Rename",
        .value = "good",
        .width = 24,
    });
    try invalid.setValue("bad");
    _ = elsewhere.focus();
    try std.testing.expectEqual(@as(usize, 2), recorder.finished.items.len);
    try std.testing.expectEqualStrings("bad", recorder.finished.items[1].value);
    try std.testing.expect(!recorder.finished.items[1].success);
}

test "InlineEditInputBox defaults to the starting value and removes the input box without finishing when disposed" {
    const allocator = std.testing.allocator;
    var fixture = try Fixture.init(allocator);
    defer fixture.deinit();
    var recorder = Recorder{ .allocator = allocator };
    defer recorder.deinit();

    const edit = try InlineEditInputBox.create(allocator, fixture.container, recorder.data("Placeholder", "start"), .{
        .aria_label = "Rename",
        .width = 24,
    });
    try std.testing.expectEqualStrings("start", edit.getValue());
    try std.testing.expectEqualStrings("Placeholder", edit.input_box.placeholder);
    const selection = edit.input_box.getSelection().?;
    try std.testing.expectEqual(@as(usize, 0), selection.start);
    try std.testing.expectEqual(@as(usize, 5), selection.end);

    edit.destroy();
    try std.testing.expectEqual(@as(usize, 0), recorder.finished.items.len);
    try std.testing.expectEqual(@as(?*ui.Node, null), fixture.container.firstChild());
}
