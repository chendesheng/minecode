// Test harness for the native Helix engine tests.
// Native Helix engine tests.
const editor_all = @import("../../../../editor.all.zig");
const std = @import("std");
const ui = @import("ui");
const Editor = @import("../../../../browser/widget/codeEditor/codeEditorWidgetTerminal.zig").Editor;
const editorInterface = @import("../../../../browser/widget/codeEditor/codeEditorTextEditorAdapter.zig").editorInterface;
const modal_host = @import("../../../modal/common/modalHost.zig");
const clipboard_mod = @import("../../../../../platform/clipboard/common/clipboardService.zig");
const HelixEngine = @import("../../browser/helixEngine.zig").HelixEngine;
const helixSelection = @import("../../browser/helixSelection.zig");
const Mode = @import("../../browser/helixEngine.zig").Mode;
const Position = @import("../../../../common/core/position.zig").Position;
const Range = @import("../../../../common/core/range.zig").Range;
const Selection = @import("../../../../common/core/selection.zig").Selection;
const editorBrowser = @import("../../../../browser/editorBrowser.zig");

pub const Harness = struct {
    allocator: std.mem.Allocator,
    editor: *Editor,
    engine: *HelixEngine,
    highlights: HighlightRecorder,
    commands: CommandState,
    window: WindowState,
    history: HistoryState,
    clipboard: TestClipboard,

    pub fn init(allocator: std.mem.Allocator, text: []const u8) !*Harness {
        return initWithWidth(allocator, text, 60);
    }

    pub fn initWithWidth(allocator: std.mem.Allocator, text: []const u8, width: usize) !*Harness {
        return initWithSize(allocator, text, width, 12);
    }

    pub fn initWithSize(allocator: std.mem.Allocator, text: []const u8, width: usize, height: usize) !*Harness {
        const io = std.testing.io;
        const self = try allocator.create(Harness);
        errdefer allocator.destroy(self);
        // The editor reserves one row for its statusline; `height` is the
        // number of visible text rows, matching Helix's inner area.
        const editor = try editor_all.createFromText(allocator, io, text, "test.txt", width, height + 1);
        errdefer {
            editor.deinit();
            allocator.destroy(editor);
        }
        self.* = .{
            .allocator = allocator,
            .editor = editor,
            .engine = undefined,
            .highlights = HighlightRecorder.init(allocator),
            .commands = .{},
            .window = .{ .allocator = allocator },
            .history = .{},
            .clipboard = .{ .allocator = allocator },
        };
        editor.setSearchHighlightSink(.{ .context = &self.highlights, .set = HighlightRecorder.set });
        editor.setCursorOverride(self, .{ .style = .Block, .text_selection = HelixEngine.rawSelectionFromDisplay });
        self.engine = try HelixEngine.init(
            allocator,
            editorInterface(editor),
            self.window.interface(),
            self.commands.interface(),
            null,
        );
        self.engine.setHistoryService(self.history.interface());
        self.engine.setClipboardService(self.clipboard.interface());
        return self;
    }

    pub fn deinit(self: *Harness) void {
        self.engine.deinit();
        self.window.deinit();
        self.highlights.deinit();
        self.clipboard.deinit();
        self.editor.deinit();
        self.allocator.destroy(self.editor);
        self.allocator.destroy(self);
    }

    pub fn highlightCount(self: *Harness) usize {
        return self.highlights.decorations.items.len;
    }

    pub fn currentHighlight(self: *Harness) ?Range {
        for (self.highlights.decorations.items) |decoration| {
            if (decoration.kind == .current_find_match) return decoration.range;
        }
        return null;
    }

    pub fn send(self: *Harness, key: ui.Key) !void {
        var event = ui.KeyEvent{ .key = key };
        _ = try self.engine.handleKey(&event);
    }

    pub fn sendChar(self: *Harness, char: u21) !void {
        try self.send(.{ .char = char });
    }

    pub fn sendText(self: *Harness, text: []const u8) !void {
        try self.send(.{ .text = text });
    }

    pub fn sendCtrl(self: *Harness, char: u21) !void {
        var event = ui.KeyEvent{ .key = .{ .char = char }, .mods = .{ .ctrl = true } };
        _ = try self.engine.handleKey(&event);
    }

    pub fn sendAlt(self: *Harness, char: u21) !void {
        var event = ui.KeyEvent{ .key = .{ .char = char }, .mods = .{ .alt = true } };
        _ = try self.engine.handleKey(&event);
    }

    pub fn value(self: *Harness) ![]u8 {
        // Native line endings: the engine's ranges are native model offsets.
        var text = try self.editor.model.getValue(null, false);
        defer text.deinit();
        return self.allocator.dupe(u8, text.items);
    }

    pub fn expectValue(self: *Harness, expected: []const u8) !void {
        const text = try self.value();
        defer self.allocator.free(text);
        try std.testing.expectEqualStrings(expected, text);
    }

    /// Block-cursor position of the primary Helix selection
    /// (`Range::cursor`), which is what the reference records.
    pub fn cursor(self: *Harness) Position {
        const selection = self.primarySelection();
        const text = self.value() catch return self.editor.modelCursorPosition();
        defer self.allocator.free(text);
        const anchor = self.editor.model.getOffsetAt(selection.getSelectionStart());
        const head = self.editor.model.getOffsetAt(selection.getPosition());
        const offset = if (head > anchor) helixSelection.prevGraphemeBoundary(text, head) else head;
        return self.editor.model.getPositionAt(offset);
    }

    pub fn cursors(self: *Harness, allocator: std.mem.Allocator) ![]Position {
        const items = try self.selections();
        defer self.allocator.free(items);
        const result = try allocator.alloc(Position, items.len);
        for (items, 0..) |selection, index| {
            result[index] = selection.getPosition();
        }
        return result;
    }

    /// Helix-visible selections: the mapped insert ranges while insert mode is
    /// active, otherwise the editor selections.
    pub fn selections(self: *Harness) ![]Selection {
        return self.engine.activeSelections(self.allocator);
    }

    pub fn primarySelection(self: *Harness) Selection {
        return self.engine.activePrimarySelection();
    }

    pub fn selectionCount(self: *Harness) !usize {
        const items = try self.selections();
        defer self.allocator.free(items);
        return items.len;
    }

    pub fn firstSelection(self: *Harness) !Selection {
        const items = try self.selections();
        defer self.allocator.free(items);
        return items[0];
    }
    pub fn sendEvent(self: *Harness, event: ui.KeyEvent) !void {
        _ = try self.engine.handleKey(&event);
    }

    pub fn mode(self: *Harness) Mode {
        return self.engine.mode;
    }

    pub const Scroll = struct { top_line: usize, left: usize };

    /// Viewport top-left position. Corpus scroll cases keep lines shorter than
    /// the viewport, so the first visible view line is its model line and the
    /// horizontal offset is in text cells.
    pub fn scroll(self: *Harness) Scroll {
        return .{
            .top_line = self.editor.modelLineNumber(self.editor.topViewLine()),
            .left = self.editor.scrollLeft(),
        };
    }
};

/// Captures the decorations the engine pushes through the editor's search
/// highlight sink. Helix pushes none; the recorder keeps the search tests
/// asserting that no find-match decorations appear.
pub const HighlightRecorder = struct {
    allocator: std.mem.Allocator,
    decorations: std.ArrayList(editorBrowser.Decoration),

    pub fn init(allocator: std.mem.Allocator) HighlightRecorder {
        return .{ .allocator = allocator, .decorations = .empty };
    }

    pub fn deinit(self: *HighlightRecorder) void {
        self.decorations.deinit(self.allocator);
    }

    pub fn set(context: ?*anyopaque, decorations: []const editorBrowser.Decoration) void {
        const self: *HighlightRecorder = @ptrCast(@alignCast(context orelse return));
        self.decorations.clearRetainingCapacity();
        self.decorations.appendSlice(self.allocator, decorations) catch {};
    }
};

pub const CommandState = struct {
    last: ?[]const u8 = null,
    last_arg: ?[]const u8 = null,
    calls: usize = 0,
    ids: [8][]const u8 = undefined,
    count: usize = 0,
    defer_completion: bool = false,
    fail_completion: bool = false,
    pending: ?modal_host.CommandCompletion = null,

    pub fn interface(self: *CommandState) modal_host.ICommandService {
        return .{ .context = self, .execute_fn = execute, .execute_with_argument_fn = executeWithArgument, .execute_with_completion_fn = executeWithCompletion };
    }
    pub fn execute(context: *anyopaque, id: []const u8) anyerror!bool {
        const self: *CommandState = @ptrCast(@alignCast(context));
        self.last = id;
        self.last_arg = null;
        self.calls += 1;
        if (self.count < self.ids.len) {
            self.ids[self.count] = id;
            self.count += 1;
        }
        return true;
    }
    pub fn executeWithArgument(context: *anyopaque, id: []const u8, argument: modal_host.CommandArgument) anyerror!bool {
        const self: *CommandState = @ptrCast(@alignCast(context));
        _ = try execute(context, id);
        if (argument.as(std.json.Value)) |value| {
            if (value.* == .string) self.last_arg = value.string;
        }
        return true;
    }
    pub fn executeWithCompletion(context: *anyopaque, id: []const u8, completion: modal_host.CommandCompletion) anyerror!void {
        const self: *CommandState = @ptrCast(@alignCast(context));
        self.last = id;
        self.calls += 1;
        if (self.count < self.ids.len) {
            self.ids[self.count] = id;
            self.count += 1;
        }
        if (self.defer_completion and self.pending == null) {
            self.pending = completion;
            return;
        }
        completion.finish(completion.context, if (self.fail_completion) error.SaveFailed else null);
    }
};

pub const HistoryState = struct {
    back: usize = 0,
    forward: usize = 0,
    records: usize = 0,

    pub fn interface(self: *HistoryState) modal_host.IHistoryService {
        return .{
            .context = self,
            .go_back_fn = goBack,
            .go_forward_fn = goForward,
            .record_navigation_fn = record,
        };
    }
    pub fn goBack(context: *anyopaque) anyerror!bool {
        const self: *HistoryState = @ptrCast(@alignCast(context));
        self.back += 1;
        return true;
    }
    pub fn goForward(context: *anyopaque) anyerror!bool {
        const self: *HistoryState = @ptrCast(@alignCast(context));
        self.forward += 1;
        return true;
    }
    pub fn record(context: *anyopaque) void {
        const self: *HistoryState = @ptrCast(@alignCast(context));
        self.records += 1;
    }
};

pub const WindowState = struct {
    allocator: std.mem.Allocator = std.testing.allocator,
    message: ?[]const u8 = null,
    closed_group: bool = false,
    forced_close: bool = false,
    forced_group_close: bool = false,
    opened_path: ?[]u8 = null,
    tab_delta: isize = 0,

    pub fn deinit(self: *WindowState) void {
        if (self.opened_path) |path| self.allocator.free(path);
        self.opened_path = null;
    }

    pub fn interface(self: *WindowState) modal_host.IWindowService {
        return .{
            .context = self,
            .set_message_fn = setMessage,
            .close_active_group_fn = closeGroup,
            .force_close_active_group_fn = forceCloseGroup,
            .open_path_fn = openPath,
            .switch_tab_fn = switchTab,
        };
    }
    pub fn setMessage(context: *anyopaque, text: []const u8) void {
        const self: *WindowState = @ptrCast(@alignCast(context));
        self.message = text;
    }
    pub fn closeGroup(context: *anyopaque) anyerror!void {
        const self: *WindowState = @ptrCast(@alignCast(context));
        self.closed_group = true;
    }
    pub fn forceCloseGroup(context: *anyopaque) anyerror!void {
        const self: *WindowState = @ptrCast(@alignCast(context));
        self.forced_group_close = true;
    }
    pub fn openPath(context: *anyopaque, path: []const u8) anyerror!void {
        const self: *WindowState = @ptrCast(@alignCast(context));
        if (self.opened_path) |old| self.allocator.free(old);
        self.opened_path = try self.allocator.dupe(u8, path);
    }
    pub fn switchTab(context: *anyopaque, delta: isize) anyerror!void {
        const self: *WindowState = @ptrCast(@alignCast(context));
        self.tab_delta = delta;
    }
};

/// In-memory stand-in for the terminal clipboard service. The engine's `+`
/// and `*` registers read and write through this interface.
pub const TestClipboard = struct {
    allocator: std.mem.Allocator,
    text: ?[]u8 = null,

    pub fn deinit(self: *TestClipboard) void {
        if (self.text) |text| self.allocator.free(text);
        self.* = undefined;
    }

    pub fn value(self: *const TestClipboard) []const u8 {
        return self.text orelse "";
    }

    pub fn set(self: *TestClipboard, text: []const u8) !void {
        const copy = try self.allocator.dupe(u8, text);
        if (self.text) |old| self.allocator.free(old);
        self.text = copy;
    }

    pub fn interface(self: *TestClipboard) clipboard_mod.IClipboardService {
        return .{ .context = self, .write_text = writeText, .read_text = readText };
    }

    fn writeText(context: *anyopaque, text: []const u8) anyerror!void {
        const self: *TestClipboard = @ptrCast(@alignCast(context));
        try self.set(text);
    }

    fn readText(context: *anyopaque, allocator: std.mem.Allocator) anyerror![]u8 {
        const self: *TestClipboard = @ptrCast(@alignCast(context));
        return allocator.dupe(u8, self.value());
    }
};
