// Port of `src/vs/workbench/browser/parts/views/inlineEditInputBox.ts`.
//
// Terminal adaptation: the browser `InputBox` (an `<input>` element with a
// context-view validation message) is replaced by the terminal `ui.InputBox`.
// Validation messages are stored on this widget and rendered by the owning
// view; the terminal has no context-view menu and no separate window blur
// event, so an explicit document focus change commits synchronously instead of
// through a `timeout(0)` turn, and keeping editing while an input context menu
// is open has no terminal counterpart.

const std = @import("std");
const Allocator = std.mem.Allocator;
const ui = @import("ui");
const views = @import("../../../common/views.zig");
const severity = @import("../../../../base/common/severity.zig");

pub const InlineEditInputBox = struct {
    pub const Options = struct {
        /// The aria label of the input box. Kept for upstream parity; terminal
        /// input elements do not expose ARIA attributes.
        aria_label: []const u8 = "",
        /// The initial value. Defaults to `data.starting_value`.
        value: ?[]const u8 = null,
        /// The initially selected range. Defaults to the whole value.
        selection: ?ui.InputBox.Range = null,
        /// Available cells for the inline field. Updated when the row resizes.
        width: usize = 1,
        /// Terminal projection of `defaultInputBoxStyles`.
        background: ?ui.Color = null,
        foreground: ?ui.Color = null,
        selection_background: ?ui.Color = null,
        selection_foreground: ?ui.Color = null,
        placeholder_color: ?ui.Color = null,
    };

    pub const ChangedCallback = struct {
        context: *anyopaque,
        callback: *const fn (context: *anyopaque, widget: *InlineEditInputBox, value: []const u8) void,
    };

    pub const DisposedCallback = struct {
        context: *anyopaque,
        callback: *const fn (context: *anyopaque, widget: *InlineEditInputBox, finished: bool) void,
    };

    allocator: Allocator,
    container: *ui.Node,
    data: views.IEditableData,
    input_box: ui.InputBox,
    aria_label: []const u8 = "",
    message_content: std.ArrayList(u8) = .empty,
    message_severity: ?severity.Severity = null,
    has_error: bool = false,
    disposed: bool = false,
    finished: bool = false,
    last_width: usize = 0,
    on_did_change: ?ChangedCallback = null,
    on_disposed: ?DisposedCallback = null,

    pub fn create(
        allocator: Allocator,
        container: *ui.Node,
        data: views.IEditableData,
        options: Options,
    ) !*InlineEditInputBox {
        const self = try allocator.create(InlineEditInputBox);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .container = container,
            .data = data,
            .input_box = ui.InputBox.init(allocator),
            .aria_label = options.aria_label,
        };
        errdefer self.message_content.deinit(allocator);
        errdefer self.input_box.deinit();

        self.input_box.placeholder = data.placeholder orelse "";
        self.input_box.placeholder_when_focused = true;
        self.input_box.color = options.foreground;
        self.input_box.background = options.background;
        self.input_box.focus_background = options.background;
        self.input_box.selection_background = options.selection_background;
        self.input_box.selection_foreground = options.selection_foreground;
        self.input_box.placeholder_color = options.placeholder_color;

        const initial = options.value orelse data.starting_value orelse "";
        try self.input_box.setValue(initial);
        const width = @max(options.width, 1);
        self.last_width = width;
        const doc = container.ownerDocument();
        const node = try self.input_box.build(doc, width);
        errdefer node.remove();
        _ = try container.appendChild(node);
        try node.addEventListener(.{ .context = self, .blur = onBlur });

        self.input_box.callback_context = self;
        self.input_box.on_change = onInputChanged;
        self.input_box.on_enter = onEnter;
        self.input_box.on_escape = onEscape;

        _ = node.focus();
        self.input_box.select(options.selection orelse .{ .start = 0, .end = initial.len });

        // Mirror the browser InputBox constructor: an explicit starting value
        // runs validation, while the default empty value leaves the input in
        // its initial idle state (no error shown before the first edit).
        if (initial.len > 0) {
            self.refreshValidation();
        } else {
            self.showMessage();
        }
        return self;
    }

    pub fn validate(self: *InlineEditInputBox) ?severity.Severity {
        const result = self.data.validation_message(self.data.context, self.input_box.getValue());
        if (result) |message| {
            self.setMessage(message);
            self.has_error = message.severity == .Error;
            if (self.has_error) return message.severity;
            return null;
        }
        self.clearMessage();
        self.has_error = false;
        return null;
    }

    pub fn isInputValid(self: *const InlineEditInputBox) bool {
        const result = self.data.validation_message(self.data.context, self.input_box.getValue());
        if (result) |message| return message.severity != .Error;
        return true;
    }

    pub fn validationMessage(self: *const InlineEditInputBox) ?views.EditableMessage {
        const message_severity = self.message_severity orelse return null;
        return .{ .content = self.message_content.items, .severity = message_severity };
    }

    pub fn getValue(self: *const InlineEditInputBox) []const u8 {
        return self.input_box.getValue();
    }

    pub fn inputElement(self: *const InlineEditInputBox) ?*ui.Node {
        return self.input_box.currentNode();
    }

    pub fn focus(self: *InlineEditInputBox) bool {
        const node = self.input_box.currentNode() orelse return false;
        return node.focus();
    }

    pub fn isFocused(self: *const InlineEditInputBox) bool {
        const node = self.input_box.currentNode() orelse return false;
        return node.ownerDocument().focusedElement() == node;
    }

    pub fn setValue(self: *InlineEditInputBox, new_value: []const u8) !void {
        try self.input_box.setValue(new_value);
    }

    pub fn select(self: *InlineEditInputBox, range: ?ui.InputBox.Range) void {
        self.input_box.select(range);
    }

    pub fn resize(self: *InlineEditInputBox, width: usize) !void {
        if (self.disposed) return;
        const clamped = @max(width, 1);
        if (clamped == self.last_width) return;
        self.last_width = clamped;
        try self.input_box.render(clamped);
    }

    /// Disposes the input box without calling `data.on_finish`. The owner may
    /// keep using `destroy` as an alias for call sites that pair allocation
    /// with destruction; both release the widget and its DOM node.
    pub fn dispose(self: *InlineEditInputBox) void {
        self.disposeWithFinished(false);
    }

    pub fn destroy(self: *InlineEditInputBox) void {
        self.dispose();
    }

    fn finish(self: *InlineEditInputBox, success: bool) void {
        if (self.disposed or self.finished) return;
        self.finished = true;
        const allocator = self.allocator;
        const value_copy = allocator.dupe(u8, self.input_box.getValue()) catch {
            self.disposeWithFinished(true);
            return;
        };
        defer allocator.free(value_copy);
        const data = self.data;
        self.disposeWithFinished(true);
        data.on_finish(data.context, value_copy, success);
    }

    fn disposeWithFinished(self: *InlineEditInputBox, finished: bool) void {
        if (self.disposed) return;
        self.disposed = true;
        if (self.input_box.currentNode()) |node| {
            node.remove();
        }
        self.input_box.releaseNode();
        if (self.on_disposed) |callback| {
            callback.callback(callback.context, self, finished);
        }
        const allocator = self.allocator;
        self.input_box.deinit();
        self.message_content.deinit(allocator);
        allocator.destroy(self);
    }

    fn showMessage(self: *InlineEditInputBox) void {
        const result = self.data.validation_message(self.data.context, self.input_box.getValue());
        if (result) |message| {
            if (message.severity == .Error) return;
            self.setMessage(message);
            self.has_error = false;
        } else {
            self.clearMessage();
            self.has_error = false;
        }
    }

    fn refreshValidation(self: *InlineEditInputBox) void {
        const result = self.data.validation_message(self.data.context, self.input_box.getValue());
        if (result) |message| {
            self.setMessage(message);
            self.has_error = message.severity == .Error;
        } else {
            self.clearMessage();
            self.has_error = false;
        }
    }

    fn setMessage(self: *InlineEditInputBox, message: views.EditableMessage) void {
        self.message_content.clearRetainingCapacity();
        self.message_content.appendSlice(self.allocator, message.content) catch {
            self.message_severity = null;
            return;
        };
        self.message_severity = message.severity;
    }

    fn clearMessage(self: *InlineEditInputBox) void {
        self.message_content.clearRetainingCapacity();
        self.message_severity = null;
    }

    fn requestPresentation(self: *InlineEditInputBox) void {
        const node = self.input_box.currentNode() orelse return;
        if (node.ownerDocument().defaultView()) |window| window.requestPresentation();
    }

    fn onInputChanged(context: ?*anyopaque, _: []const u8) void {
        const self: *InlineEditInputBox = @ptrCast(@alignCast(context orelse return));
        self.refreshValidation();
        if (self.on_did_change) |callback| {
            callback.callback(callback.context, self, self.input_box.getValue());
        }
        self.requestPresentation();
    }

    fn onEnter(context: ?*anyopaque) void {
        const self: *InlineEditInputBox = @ptrCast(@alignCast(context orelse return));
        if (self.disposed) return;
        if (self.validate() != null) {
            self.requestPresentation();
            return;
        }
        self.finish(true);
    }

    fn onEscape(context: ?*anyopaque) void {
        const self: *InlineEditInputBox = @ptrCast(@alignCast(context orelse return));
        self.finish(false);
    }

    fn onBlur(context: ?*anyopaque, _: *ui.FocusEvent) void {
        const self: *InlineEditInputBox = @ptrCast(@alignCast(context orelse return));
        if (self.disposed) return;
        self.finish(self.isInputValid());
    }
};
