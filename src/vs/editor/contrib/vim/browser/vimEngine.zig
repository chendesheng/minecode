// Native Vim editing engine.
//
// Deliberate Zig addition, not a VS Code upstream port. The engine receives the
// built-in extension interfaces and owns Vim's command state only: pending
// count/operator, registers, search pattern and mode. Neovim keeps inclusive
// Visual endpoints (VIsual and w_cursor). Project them to the editor’s
// directed half-open ranges, including one range per row of a block.
const std = @import("std");
const Allocator = std.mem.Allocator;
const ArrayList = std.ArrayList;
const Position = @import("../../../common/core/position.zig").Position;
const Range = @import("../../../common/core/range.zig").Range;
const Selection = @import("../../../common/core/selection.zig").Selection;
const bracket_text_objects = @import("../../../common/model/bracketPairsTextModelPart/bracketTextObjects.zig");
const TextReader = @import("../../modal/common/textReader.zig").TextReader;
const TextModel = @import("../../../common/model/textModel.zig").TextModel;
const CommandLine = @import("../../modal/common/commandLine.zig").CommandLine;
const modal_host = @import("../../modal/common/modalHost.zig");
const clipboard = @import("../../../../platform/clipboard/common/clipboardService.zig");
const ui = @import("ui");

const ITextEditor = modal_host.ITextEditor;
const IWindowService = modal_host.IWindowService;
const ICommandService = modal_host.ICommandService;
const KeyInputEvent = modal_host.KeyInputEvent;

/// Matches highlighted while a search is active or previewed. Mirrors the find
/// contribution's result cap so a pathological pattern cannot build an
/// unbounded decoration list.
const SEARCH_HIGHLIGHT_LIMIT: usize = 999;

pub const Mode = enum {
    normal,
    insert,
    replace,
    visual,
    visual_line,
    visual_block,
    operator_pending,
    command_line,
    search_forward,
    search_backward,
};

const Operator = enum { none, delete, change, yank, indent, outdent };

const Find = struct { char: u21, forward: bool, till: bool };
const CursorColumns = @import("../../../common/core/cursorColumns.zig").CursorColumns;

pub const VisualSelection = struct {
    mode: Mode,
    anchor: Position,
    cursor: Position,
    desired_column: ?usize = null,
    to_eol: bool = false,
};
const RecordedKey = struct { key: ui.Key, mods: ui.Modifiers };
const LineUndo = struct { line: usize, text: []u8 };
/// Vim's defaults used by the reference recordings: 'shiftwidth' and
/// 'tabstop' are 8 and 'expandtab' is off. Shift operations rebuild the
/// leading whitespace with tabs, as Vim does with noexpandtab.
const VIM_SHIFT_WIDTH: usize = 8;
const VIM_TAB_STOP: usize = 8;
// Neovim normal.c bounds both typed counts and operator products.
const VIM_MAX_COUNT: usize = 999_999_999;
const IndentInfo = struct { width: usize, prefix_len: usize };
/// One character replaced in Replace mode, with the text it replaced. `text`
/// is empty when the typed character was appended at the end of the line.
const ReplaceUndo = struct { position: Position, text: []u8 };
const CountedInsert = enum { none, insert, append, line_start, line_end, open_above, open_below, replace };

const Register = struct {
    text: []u8,
    linewise: bool,
};

pub const Registers = struct {
    allocator: Allocator,
    unnamed: ?Register = null,
    named: std.AutoHashMap(u8, Register),

    pub fn init(allocator: Allocator) Registers {
        return .{ .allocator = allocator, .named = std.AutoHashMap(u8, Register).init(allocator) };
    }

    pub fn deinit(self: *Registers) void {
        if (self.unnamed) |*register| self.allocator.free(register.text);
        var iterator = self.named.valueIterator();
        while (iterator.next()) |register| self.allocator.free(register.text);
        self.named.deinit();
    }

    fn setUnnamed(self: *Registers, text: []const u8, linewise: bool) !void {
        if (self.unnamed) |*old| self.allocator.free(old.text);
        self.unnamed = .{ .text = try self.allocator.dupe(u8, text), .linewise = linewise };
    }

    fn set(self: *Registers, name: u8, text: []const u8, linewise: bool) !void {
        // The blackhole register discards writes and always reads back empty.
        if (name == '_') return;
        if (name == 0 or name == '"') return self.setUnnamed(text, linewise);
        const entry = try self.named.getOrPut(name);
        if (entry.found_existing) self.allocator.free(entry.value_ptr.text);
        entry.value_ptr.* = .{ .text = try self.allocator.dupe(u8, text), .linewise = linewise };
    }

    fn get(self: *Registers, name: u8) ?Register {
        if (name == '_') return null;
        if (name == 0 or name == '"') return self.unnamed;
        return self.named.get(name);
    }
};

/// Vim's system clipboard registers. `+` is the system clipboard and `*` the
/// primary selection; a terminal exposes one clipboard, so both use the host
/// clipboard service.
fn isSystemRegister(name: u8) bool {
    return name == '+' or name == '*';
}

fn hasTrailingLineEnding(text: []const u8) bool {
    return std.mem.endsWith(u8, text, "\n") or std.mem.endsWith(u8, text, "\r");
}

pub const VimEngine = struct {
    allocator: Allocator,
    editor: ITextEditor,
    window: IWindowService,
    commands: ICommandService,
    mode: Mode = .normal,
    count: usize = 0,
    count_active: bool = false,
    operator: Operator = .none,
    operator_count: ?usize = null,
    /// Register selected with `"x`, consumed by the next register command.
    pending_register: ?u8 = null,
    /// `"` was typed and the next key names the register.
    pending_register_name: bool = false,
    /// The current key named the register; keep it until the command follows.
    register_name_this_key: bool = false,
    pending_text_object: ?bool = null,
    pending_visual_text_object: ?bool = null,
    pending_g: bool = false,
    pending_z: bool = false,
    pending_window: bool = false,
    pending_find: ?Find = null,
    pending_replace: bool = false,
    last_find: ?Find = null,
    insert_group: bool = false,
    insert_register: bool = false,
    command_line: CommandLine,
    search_buffer: std.ArrayList(u8),
    last_search: std.ArrayList(u8),
    search_forward: bool = true,
    search_is_regex: bool = true,
    last_search_match: ?Range = null,
    /// Vim's `no_hlsearch`: `:noh` clears the painted highlight but keeps the
    /// pattern. A committed `/`/`?`, `*`/`#` or `n`/`N` resets the flag and
    /// paints the matches again.
    hlsearch_disabled: bool = false,
    /// Cursor position when the `/` or `?` prompt opened. Incremental previews
    /// always search from here, and Escape restores it.
    search_origin: ?Position = null,
    /// Count typed before `/` or `?` (`3/foo`), applied when the search is
    /// committed.
    search_count: usize = 1,
    last_visual: ?VisualSelection = null,
    shift_width: usize = VIM_SHIFT_WIDTH,
    last_insert_position: ?Position = null,
    line_undo: ?LineUndo = null,
    /// Replace-mode characters that can be restored by <BS>, newest last.
    replace_undo: ArrayList(ReplaceUndo),
    /// Vim places the cursor at the start of the redone change; the editor's
    /// redo restores its end-of-edit selection, so remember where undo left it.
    redo_cursor: ?Position = null,
    /// Entry command for a counted insert/session. Vim repeats the entered
    /// text [count] times when leaving Insert or Replace mode.
    counted_insert: CountedInsert = .none,
    counted_insert_count: usize = 1,
    counted_insert_start: Position = Position.init(1, 1),
    /// Count tokens in a recorded change are skipped while `.` supplies its
    /// own replacement count.
    skip_count_digits: bool = false,
    /// A normal-mode motion could not move. The cassette recorder feeds a whole
    /// case as one `:normal!` batch, which stops at the first failed command;
    /// replay uses this to reproduce that batch.
    motion_failed: bool = false,
    visual: ?VisualSelection = null,
    block_insert: bool = false,
    marks: [26]?Position = std.mem.zeroes([26]?Position),
    pending_mark_set: bool = false,
    pending_mark_jump_exact: ?bool = null,
    pending_keys: ArrayList(RecordedKey),
    last_change: ArrayList(RecordedKey),
    replaying: bool = false,
    did_change: bool = false,
    registers: *Registers,
    owns_registers: bool = false,
    pending_buf: [96]u8 = undefined,
    status_buf: [192]u8 = undefined,
    ignore_case: bool = false,
    history: ?modal_host.IHistoryService = null,
    /// System clipboard used by the `+`/`*` registers. Null when the host
    /// offers no clipboard service; the internal registers keep working.
    clipboard: ?clipboard.IClipboardService = null,
    macros: [26]?ArrayList(RecordedKey) = std.mem.zeroes([26]?ArrayList(RecordedKey)),
    macro_register: ?usize = null,
    pending_macro_record: bool = false,
    pending_macro_play: bool = false,
    last_macro: ?usize = null,
    macro_depth: usize = 0,

    pub fn init(
        allocator: Allocator,
        editor: ITextEditor,
        window: IWindowService,
        commands: ICommandService,
        shared_registers: ?*Registers,
    ) !*VimEngine {
        const self = try allocator.create(VimEngine);
        errdefer allocator.destroy(self);
        const registers = if (shared_registers) |shared| shared else blk: {
            const owned = try allocator.create(Registers);
            owned.* = Registers.init(allocator);
            break :blk owned;
        };
        self.* = .{
            .allocator = allocator,
            .editor = editor,
            .window = window,
            .commands = commands,
            .command_line = CommandLine.init(allocator),
            .search_buffer = .empty,
            .last_search = .empty,
            .pending_keys = .empty,
            .last_change = .empty,
            .replace_undo = .empty,
            .registers = registers,
            .owns_registers = shared_registers == null,
        };
        return self;
    }

    pub fn deinit(self: *VimEngine) void {
        // The owner closes any open editor undo group before destroying the
        // editor; deinit must not touch an editor that may already be gone.
        self.command_line.input.deinit();
        self.search_buffer.deinit(self.allocator);
        self.last_search.deinit(self.allocator);
        for (&self.macros) |*macro| {
            if (macro.*) |*list| {
                self.clearRecorded(list);
                list.deinit(self.allocator);
                macro.* = null;
            }
        }
        self.clearRecorded(&self.pending_keys);
        self.clearRecorded(&self.last_change);
        self.pending_keys.deinit(self.allocator);
        self.last_change.deinit(self.allocator);
        if (self.line_undo) |*undo| self.allocator.free(undo.text);
        for (self.replace_undo.items) |entry| self.allocator.free(entry.text);
        self.replace_undo.deinit(self.allocator);
        if (self.owns_registers) {
            self.registers.deinit();
            self.allocator.destroy(self.registers);
        }
        self.allocator.destroy(self);
    }

    pub fn statusText(self: *VimEngine) []const u8 {
        return switch (self.mode) {
            .insert => "-- INSERT --",
            .replace => "-- REPLACE --",
            .visual => "-- VISUAL --",
            .visual_line => "-- VISUAL LINE --",
            .visual_block => "-- VISUAL BLOCK --",
            .command_line => "-- NORMAL -- :",
            .search_forward => std.fmt.bufPrint(&self.status_buf, "/{s}", .{self.search_buffer.items}) catch "/",
            .search_backward => std.fmt.bufPrint(&self.status_buf, "?{s}", .{self.search_buffer.items}) catch "?",
            .operator_pending, .normal => "-- NORMAL --",
        };
    }

    pub fn pendingStatus(self: *VimEngine) []const u8 {
        if (self.mode == .command_line) return "";
        var out = std.Io.Writer.fixed(&self.pending_buf);
        if (self.pending_register_name) out.writeByte('"') catch return "";
        if (self.pending_register) |name| out.print("\"{c}", .{name}) catch return "";
        if (self.operator_count) |count| out.print("{d}", .{count}) catch return "";
        out.writeAll(switch (self.operator) {
            .none => "",
            .delete => "d",
            .change => "c",
            .yank => "y",
            .indent => ">",
            .outdent => "<",
        }) catch return "";
        if (self.count_active) out.print("{d}", .{self.count}) catch return "";
        if (self.pending_g) out.writeByte('g') catch return "";
        if (self.pending_z) out.writeByte('z') catch return "";
        if (self.pending_window) out.writeAll("<C-w>") catch return "";
        if (self.pending_replace) out.writeByte('r') catch return "";
        if (self.pending_text_object orelse self.pending_visual_text_object) |around| out.writeByte(if (around) 'a' else 'i') catch return "";
        if (self.pending_mark_set) out.writeByte('m') catch return "";
        if (self.pending_mark_jump_exact) |exact| out.writeByte(if (exact) '`' else '\'') catch return "";
        if (self.pending_macro_record) out.writeByte('q') catch return "";
        if (self.pending_macro_play) out.writeByte('@') catch return "";
        if (self.pending_find) |find| {
            const ch: u8 = if (find.till) (if (find.forward) 't' else 'T') else (if (find.forward) 'f' else 'F');
            out.writeByte(ch) catch return "";
        }
        return out.buffered();
    }

    pub fn setHistoryService(self: *VimEngine, history: modal_host.IHistoryService) void {
        self.history = history;
    }

    pub fn setClipboardService(self: *VimEngine, service: ?clipboard.IClipboardService) void {
        self.clipboard = service;
    }

    fn recordJump(self: *VimEngine) void {
        if (self.history) |history| history.recordNavigation();
    }

    /// True while Vim owns the next key as a pending operator, count,
    /// register, find/replace argument, or prompt. User and extension
    /// keybindings yield during these states so the modal command receives
    /// its argument.
    pub fn isCommandPrefix(self: *const VimEngine) bool {
        return switch (self.mode) {
            .command_line, .search_forward, .search_backward, .operator_pending => true,
            else => false,
        } or self.operator != .none or
            self.pending_register_name or self.pending_register != null or
            self.pending_text_object != null or self.pending_visual_text_object != null or
            self.pending_g or self.pending_z or self.pending_window or
            self.pending_find != null or self.pending_replace or
            self.pending_mark_set or self.pending_mark_jump_exact != null or
            self.pending_macro_record or self.pending_macro_play or
            self.insert_register;
    }

    pub fn handleKey(self: *VimEngine, event: *const KeyInputEvent) !bool {
        self.motion_failed = false;
        self.register_name_this_key = false;
        if (!self.replaying) {
            if (self.macro_register != null and !isMacroStopKey(event, self.mode)) {
                try self.recordMacroKey(event);
            }
            if (isDotCommand(event) and self.mode == .normal and self.operator == .none and
                self.pending_find == null and self.pending_register == null and !self.pending_g and
                !self.pending_z and !self.pending_window)
            {
                const dot_count: ?usize = if (self.count_active) self.takeCount() else null;
                return self.repeatLastChange(dot_count);
            }
            try self.recordKey(event);
        }
        const consumed = try self.dispatchKey(event);
        self.dropUnusedRegister();
        if (!self.replaying) try self.finishRecording();
        return consumed;
    }

    /// A `"x` prefix applies only to the command that follows it. Keep it
    /// while a count, operator or other multi-key command is still pending and
    /// otherwise drop it, so it cannot attach to a later register command.
    fn dropUnusedRegister(self: *VimEngine) void {
        if (self.pending_register == null) return;
        if (self.register_name_this_key) return;
        if (self.mode == .operator_pending) return;
        if (self.mode == .insert or self.mode == .replace) return;
        if (self.count_active or self.pending_g or self.pending_z or self.pending_window or
            self.pending_find != null or self.pending_replace or self.pending_text_object != null)
        {
            return;
        }
        self.pending_register = null;
    }

    fn dispatchKey(self: *VimEngine, event: *const KeyInputEvent) !bool {
        switch (self.mode) {
            .insert, .replace => return self.handleInsert(event),
            .command_line => return self.handleCommandLine(event),
            .search_forward, .search_backward => return self.handleSearchInput(event),
            else => return self.handleNormal(event),
        }
    }

    fn isMacroStopKey(event: *const KeyInputEvent, mode: Mode) bool {
        if (mode != .normal) return false;
        return switch (event.key) {
            .char => |char| char == 'q',
            .text => |text| text.len == 1 and text[0] == 'q',
            else => false,
        };
    }

    fn recordMacroKey(self: *VimEngine, event: *const KeyInputEvent) !void {
        const index = self.macro_register orelse return;
        if (self.macros[index] == null) self.macros[index] = .empty;
        try self.recordKeyInto(&self.macros[index].?, event);
    }

    fn recordKeyInto(self: *VimEngine, list: *ArrayList(RecordedKey), event: *const KeyInputEvent) !void {
        var recorded = RecordedKey{ .key = event.key, .mods = event.mods };
        if (event.key == .text) {
            const copy = try self.allocator.dupe(u8, event.key.text);
            errdefer self.allocator.free(copy);
            recorded.key = .{ .text = copy };
        }
        try list.append(self.allocator, recorded);
    }

    fn startMacro(self: *VimEngine, index: usize) void {
        if (self.macros[index]) |*list| {
            self.clearRecorded(list);
        } else {
            self.macros[index] = .empty;
        }
        self.macro_register = index;
        self.last_macro = index;
        self.pending_macro_record = false;
    }

    fn replayMacro(self: *VimEngine, index: usize, count: usize) !void {
        if (self.macro_depth >= 100) return;
        const list = self.macros[index] orelse return;
        self.macro_depth += 1;
        defer self.macro_depth -= 1;
        var remaining = @max(count, 1);
        while (remaining > 0) : (remaining -= 1) {
            for (list.items) |recorded| {
                var event = KeyInputEvent{ .key = recorded.key, .mods = recorded.mods };
                _ = try self.dispatchKey(&event);
            }
        }
        self.last_macro = index;
    }

    fn isDotCommand(event: *const KeyInputEvent) bool {
        return switch (event.key) {
            .char => |char| char == '.',
            .text => |text| text.len == 1 and text[0] == '.',
            else => false,
        };
    }

    fn recordKey(self: *VimEngine, event: *const KeyInputEvent) !void {
        var recorded = RecordedKey{ .key = event.key, .mods = event.mods };
        if (event.key == .text) {
            const copy = try self.allocator.dupe(u8, event.key.text);
            errdefer self.allocator.free(copy);
            recorded.key = .{ .text = copy };
        }
        try self.pending_keys.append(self.allocator, recorded);
    }

    fn clearRecorded(self: *VimEngine, keys: *ArrayList(RecordedKey)) void {
        for (keys.items) |recorded| {
            if (recorded.key == .text) self.allocator.free(recorded.key.text);
        }
        keys.clearRetainingCapacity();
    }

    fn finishRecording(self: *VimEngine) !void {
        if (self.did_change and self.mode == .normal and self.operator == .none and
            self.pending_find == null and self.pending_replace == false and
            self.pending_register == null and !self.pending_g and !self.pending_z and
            !self.pending_window and self.visual == null and !self.count_active and
            !self.pending_macro_record and !self.pending_macro_play)
        {
            self.clearRecorded(&self.last_change);
            const old_pending = self.pending_keys;
            self.pending_keys = self.last_change;
            self.last_change = old_pending;
            self.did_change = false;
            return;
        }
        if (self.mode == .normal and !self.did_change and self.operator == .none and
            self.pending_find == null and self.pending_replace == false and
            self.pending_register == null and !self.pending_g and !self.pending_z and
            !self.pending_window and self.visual == null and !self.count_active and
            !self.pending_macro_record and !self.pending_macro_play)
        {
            self.clearRecorded(&self.pending_keys);
        }
    }

    fn repeatLastChange(self: *VimEngine, override_count: ?usize) !bool {
        if (self.last_change.items.len == 0) return true;
        self.replaying = true;
        defer self.replaying = false;
        self.did_change = false;
        self.clearRecorded(&self.pending_keys);
        if (override_count) |count| {
            self.count = @max(count, 1);
            self.count_active = true;
            self.skip_count_digits = true;
        }
        defer if (override_count != null) {
            self.skip_count_digits = false;
            self.count = 0;
            self.count_active = false;
        };
        for (self.last_change.items) |recorded| {
            var event = KeyInputEvent{ .key = recorded.key, .mods = recorded.mods };
            _ = try self.dispatchKey(&event);
        }
        self.did_change = false;
        return true;
    }

    fn handleNormal(self: *VimEngine, event: *const KeyInputEvent) !bool {
        if (self.visual != null) {
            switch (event.key) {
                .up => return self.handleChar('k'),
                .down => return self.handleChar('j'),
                .left => return self.handleChar('h'),
                .right => return self.handleChar('l'),
                else => {},
            }
        }
        switch (event.key) {
            .text => |text| {
                // The terminal decoder emits printable runs as `.text` (not
                // one `.char` per key). Normal mode must interpret each
                // codepoint as a Vim key; bracketed paste bypasses Vim in the
                // app so it still inserts text.
                var view = std.unicode.Utf8View.init(text) catch return false;
                var iterator = view.iterator();
                var consumed = false;
                while (iterator.i < text.len) {
                    if (self.mode == .insert or self.mode == .replace) {
                        var remaining = event.*;
                        remaining.key = .{ .text = text[iterator.i..] };
                        return (try self.handleInsert(&remaining)) or consumed;
                    }
                    consumed = (try self.handleChar(iterator.nextCodepoint().?)) or consumed;
                }
                return consumed;
            },
            .char => |char| {
                if (event.mods.ctrl) return self.handleCtrl(char);
                if (event.mods.alt) return false;
                return self.handleChar(char);
            },
            .escape => {
                self.resetPending();
                if (self.visual != null) try self.leaveVisual();
                self.mode = .normal;
                return true;
            },
            .enter => {
                self.resetPending();
                const position = self.editor.cursorPosition();
                if (position.lineNumber < self.editor.model.getLineCount()) {
                    try self.editor.setCursor(self.firstNonBlank(position.lineNumber + 1));
                }
                return true;
            },
            .backspace => {
                try self.moveLeft(1, false);
                return true;
            },
            .delete => return self.deleteChars(1, false),
            .left => {
                try self.moveLeft(self.takeCount(), self.visual != null);
                return true;
            },
            .right => {
                try self.moveRight(self.takeCount(), self.visual != null);
                return true;
            },
            .up => {
                try self.moveLogicalLine(false, self.visual != null, self.takeCount());
                if (self.mode == .normal) try self.clampNormal();
                return true;
            },
            .down => {
                try self.moveLogicalLine(true, self.visual != null, self.takeCount());
                if (self.mode == .normal) try self.clampNormal();
                return true;
            },
            .home => {
                try self.editor.setCursor(Position.init(self.editor.cursorPosition().lineNumber, 1));
                return true;
            },
            .end => {
                try self.editor.setCursor(self.lineEndPosition(self.editor.cursorPosition().lineNumber, true));
                return true;
            },
            .page_up => {
                _ = self.editor.scrollViewLines(-@as(isize, @intCast(self.editor.textHeight())));
                return true;
            },
            .page_down => {
                _ = self.editor.scrollViewLines(@intCast(self.editor.textHeight()));
                return true;
            },
            .insert => return false,
            .f1, .f2, .f3, .f4, .f5, .f6, .f7, .f8, .f9, .f10, .f11, .f12 => return false,
            .tab => return false,
            .backtab => return false,
            .paste_start, .paste_end => return false,
        }
    }

    fn handleChar(self: *VimEngine, char: u21) !bool {
        if (self.pending_visual_text_object) |around| {
            self.pending_visual_text_object = null;
            try self.selectVisualObject(around, char, self.takeCount());
            return true;
        }
        if (self.pending_macro_record) {
            self.pending_macro_record = false;
            if (char >= 'a' and char <= 'z') self.startMacro(char - 'a');
            return true;
        }
        if (self.pending_macro_play) {
            self.pending_macro_play = false;
            const count = self.takeCount();
            if (char == '@') {
                if (self.last_macro) |index| try self.replayMacro(index, count);
            } else if (char >= 'a' and char <= 'z') {
                try self.replayMacro(char - 'a', count);
            }
            return true;
        }
        if (self.pending_register_name) {
            self.pending_register_name = false;
            self.register_name_this_key = true;
            self.pending_register = @intCast(char);
            return true;
        }
        if (self.pending_replace) {
            self.pending_replace = false;
            try self.replaceChars(char, self.takeCount());
            return true;
        }
        if (self.pending_find) |find| {
            self.pending_find = null;
            self.last_find = .{ .char = char, .forward = find.forward, .till = find.till };
            if (self.operator != .none) {
                const operator = self.operator;
                const count = self.takeOperatorCount();
                const found = try self.findCharPosition(char, find.forward, find.till, count) orelse return true;
                const cursor = self.editor.cursorPosition();
                const range = if (find.forward)
                    Range.fromPositions(cursor, try self.afterPosition(found))
                else
                    Range.fromPositions(found, cursor);
                try self.applyOperator(operator, range, false);
                return true;
            }
            try self.findChar(char, find.forward, find.till, self.takeCount());
            return true;
        }
        if (self.pending_text_object) |around| {
            self.pending_text_object = null;
            try self.applyTextObject(around, char);
            return true;
        }
        if (self.pending_g) {
            if (self.operator != .none) {
                if (char == 'g') return self.handleOperatorKey(char);
                self.resetPending();
                return true;
            }
            self.pending_g = false;
            if (char == 'g') {
                self.recordJump();
                const line = self.takeCount();
                if (self.visual != null) {
                    try self.visualLine(line);
                } else {
                    try self.gotoAbsoluteLine(line);
                }
            } else if (char == 'n' or char == 'N') {
                try self.selectSearchMatch(char == 'n', self.takeCount());
            } else if (char == 'f') {
                self.recordJump();
                try self.gotoFileUnderCursor();
            } else if (char == 'd') {
                self.recordJump();
                _ = try self.commands.execute("editor.action.revealDefinition");
            } else if (char == 'h') {
                _ = try self.commands.execute("editor.action.showHover");
            } else if (char == 'O') {
                _ = try self.commands.execute("outline.focus");
            } else if (char == 't') {
                try self.window.switchTab(1);
            } else if (char == 'T') {
                try self.window.switchTab(-1);
            } else if (char == 'v') {
                try self.reselectVisual();
            } else if (char == 'i') {
                try self.gotoLastInsert();
            } else if (char == 'j' or char == 'k') {
                if (self.visual) |v| try self.editor.setCursor(v.cursor);
                try self.editor.moveWrappedLine(char == 'j', false, self.takeCount());
                if (self.visual != null) try self.extendSelection(self.editor.cursorPosition()) else try self.clampNormal();
            } else if (char == '_') {
                const line = @min(
                    self.editor.cursorPosition().lineNumber + self.takeCount() - 1,
                    self.editor.model.getLineCount(),
                );
                try self.editor.setCursor(self.lastNonBlank(line));
            } else if (char == '0' or char == '^') {
                try self.editor.setCursor(self.firstNonBlank(self.editor.cursorPosition().lineNumber));
            } else if (char == '$') {
                try self.editor.setCursor(self.lineEndPosition(self.editor.cursorPosition().lineNumber, true));
            } else if (char == 'J') {
                try self.joinLines(self.takeCount(), "");
            }
            return true;
        }
        if (self.pending_z) {
            self.pending_z = false;
            return self.handleZ(char);
        }
        if (self.pending_window) {
            self.pending_window = false;
            return self.handleWindowCommand(char);
        }
        if (self.pending_mark_set or self.pending_mark_jump_exact != null) {
            if (char < 'a' or char > 'z') {
                self.pending_mark_set = false;
                self.pending_mark_jump_exact = null;
                return true;
            }
            const index: usize = char - 'a';
            if (self.pending_mark_set) {
                self.pending_mark_set = false;
                self.marks[index] = self.editor.cursorPosition();
                return true;
            }
            const exact = self.pending_mark_jump_exact.?;
            self.pending_mark_jump_exact = null;
            const mark = self.marks[index] orelse return true;
            self.recordJump();
            try self.editor.setCursor(if (exact) mark else self.firstNonBlank(mark.lineNumber));
            return true;
        }
        // Counts can precede both the operator and the motion (2d3d).
        if (char >= '0' and char <= '9' and (char != '0' or self.count_active)) {
            if (self.skip_count_digits) return true;
            self.count = @min(VIM_MAX_COUNT, self.count *| 10 +| (char - '0'));
            self.count_active = true;
            return true;
        }
        if (self.operator != .none) return self.handleOperatorKey(char);
        if (self.visual) |v| {
            switch (char) {
                'd', 'x', 'c', 'y', '>', '<' => {
                    const levels = self.takeCount();
                    const op: Operator = switch (char) {
                        'd', 'x' => .delete,
                        'c' => .change,
                        'y' => .yank,
                        '>' => .indent,
                        else => .outdent,
                    };
                    if (v.mode == .visual_block and op != .indent and op != .outdent) return self.applyBlockOperator(op);
                    return self.applyVisualOperator(op, levels);
                },
                'I', 'A' => {
                    _ = self.takeCount();
                    if (v.mode == .visual_block) return self.startBlockInsert(char == 'A');
                    return false;
                },
                '~' => {
                    _ = self.takeCount();
                    return self.toggleVisualCase();
                },
                'i', 'a' => self.pending_visual_text_object = char == 'a',
                'o', 'O' => {
                    _ = self.takeCount();
                    if (char == 'O' and v.mode == .visual_block) {
                        const a = try self.visibleColumn(v.anchor);
                        const b = try self.visibleColumn(v.cursor);
                        self.visual.?.anchor = try self.positionAtVisibleColumn(v.anchor.lineNumber, b);
                        self.visual.?.cursor = try self.positionAtVisibleColumn(v.cursor.lineNumber, a);
                    } else std.mem.swap(Position, &self.visual.?.anchor, &self.visual.?.cursor);
                    self.visual.?.desired_column = null;
                    try self.projectVisual();
                },
                '0' => try self.extendSelection(Position.init(v.cursor.lineNumber, 1)),
                '^' => {
                    const line = v.cursor.lineNumber;
                    const col = try self.editor.model.getLineFirstNonWhitespaceColumn(line);
                    try self.extendSelection(if (col == 0) self.lineEndPosition(line, true) else Position.init(line, col));
                },
                '$' => {
                    self.visual.?.cursor = self.lineEndPosition(v.cursor.lineNumber, v.mode == .visual_line);
                    self.visual.?.to_eol = true;
                    try self.projectVisual();
                },
                'G' => try self.visualLine(if (self.count_active) self.takeCount() else self.editor.model.getLineCount()),
                '%' => if (self.count_active) {
                    const percent = self.takeCount();
                    if (percent <= 100) try self.visualLine((self.editor.model.getLineCount() * percent + 99) / 100);
                } else if (try self.matchBracketTarget()) |target| {
                    try self.extendSelection(target);
                },
                else => return self.handleMotionOrCommand(char),
            }
            return true;
        }
        return self.handleMotionOrCommand(char);
    }

    fn handleMotionOrCommand(self: *VimEngine, char: u21) !bool {
        switch (char) {
            '0' => try self.editor.setCursor(Position.init(self.editor.cursorPosition().lineNumber, 1)),
            '^' => {
                const line = self.editor.cursorPosition().lineNumber;
                const column = try self.editor.model.getLineFirstNonWhitespaceColumn(line);
                try self.editor.setCursor(if (column == 0) self.lineEndPosition(line, true) else Position.init(line, column));
            },
            '$' => try self.editor.setCursor(self.lineEndPosition(self.editor.cursorPosition().lineNumber, true)),
            'h' => try self.moveLeftOnLine(self.takeCount(), self.visual != null),
            'l' => try self.moveRightOnLine(self.takeCount(), self.visual != null),
            'j' => {
                try self.moveLogicalLine(true, self.visual != null, self.takeCount());
                if (self.mode == .normal) try self.clampNormal();
            },
            'k' => {
                try self.moveLogicalLine(false, self.visual != null, self.takeCount());
                if (self.mode == .normal) try self.clampNormal();
            },
            'w', 'W' => try self.moveWord(char, self.takeCount(), self.visual != null),
            'b', 'B' => try self.moveWordBack(char, self.takeCount(), self.visual != null),
            'e', 'E' => try self.moveWordEnd(char, self.takeCount(), self.visual != null),
            'f' => self.pending_find = .{ .char = 0, .forward = true, .till = false },
            'F' => self.pending_find = .{ .char = 0, .forward = false, .till = false },
            't' => self.pending_find = .{ .char = 0, .forward = true, .till = true },
            'T' => self.pending_find = .{ .char = 0, .forward = false, .till = true },
            ';' => {
                if (self.last_find) |find| try self.findChar(find.char, find.forward, find.till, self.takeCount());
            },
            ',' => {
                if (self.last_find) |find| try self.findChar(find.char, !find.forward, find.till, self.takeCount());
            },
            'g' => self.pending_g = true,
            'z' => self.pending_z = true,
            'G' => {
                self.recordJump();
                const line = if (self.count_active) self.takeCount() else self.editor.model.getLineCount();
                try self.gotoAbsoluteLine(line);
            },
            '%' => {
                self.recordJump();
                if (self.count_active) {
                    const percent = self.takeCount();
                    const lines = self.editor.model.getLineCount();
                    const target = @min(@max((lines *| percent +| 99) / 100, 1), lines);
                    try self.gotoLine(target);
                } else {
                    try self.matchBracketMotion();
                }
            },
            '{' => {
                self.recordJump();
                try self.moveParagraph(false, self.takeCount(), self.visual != null);
            },
            '}' => {
                self.recordJump();
                try self.moveParagraph(true, self.takeCount(), self.visual != null);
            },
            '+' => try self.gotoLine(@min(self.editor.cursorPosition().lineNumber + self.takeCount(), self.editor.model.getLineCount())),
            '-' => try self.gotoLine(self.editor.cursorPosition().lineNumber -| self.takeCount()),
            '_' => try self.editor.setCursor(self.firstNonBlank(@min(self.editor.cursorPosition().lineNumber + self.takeCount() - 1, self.editor.model.getLineCount()))),
            'm' => self.pending_mark_set = true,
            '\'' => self.pending_mark_jump_exact = false,
            '`' => self.pending_mark_jump_exact = true,
            '(' => {
                self.recordJump();
                try self.moveSentence(false, self.takeCount(), self.visual != null);
            },
            ')' => {
                self.recordJump();
                try self.moveSentence(true, self.takeCount(), self.visual != null);
            },
            'H' => {
                self.recordJump();
                try self.moveToScreenLine(.top, self.takeCount());
            },
            'M' => {
                self.recordJump();
                _ = self.takeCount();
                try self.moveToScreenLine(.middle, 1);
            },
            'L' => {
                self.recordJump();
                try self.moveToScreenLine(.bottom, self.takeCount());
            },
            '*' => {
                self.recordJump();
                try self.searchWord(true, self.takeCount());
            },
            '#' => {
                self.recordJump();
                try self.searchWord(false, self.takeCount());
            },
            'd' => self.startOperator(.delete),
            'c' => self.startOperator(.change),
            'y' => self.startOperator(.yank),
            '>' => self.startOperator(.indent),
            '<' => self.startOperator(.outdent),
            'U' => {
                _ = self.takeCount();
                try self.undoLine();
            },
            'x' => _ = try self.deleteChars(self.takeCount(), false),
            'X' => _ = try self.deleteChars(self.takeCount(), true),
            's' => try self.changeChars(self.takeCount()),
            'S' => try self.changeLines(self.editor.cursorPosition().lineNumber, self.takeCount()),
            'D' => try self.deleteToLineEnd(self.takeCount()),
            'C' => try self.changeToLineEnd(self.takeCount()),
            'Y' => try self.yankLines(self.editor.cursorPosition().lineNumber, self.takeCount()),
            'p' => try self.put(false, self.takeCount()),
            'P' => try self.put(true, self.takeCount()),
            'i' => try self.enterCountedInsert(.insert, self.takeCount()),
            'I' => {
                const count = self.takeCount();
                try self.editor.setCursor(self.firstNonBlank(self.editor.cursorPosition().lineNumber));
                try self.enterCountedInsert(.line_start, count);
            },
            'a' => try self.enterAppend(self.takeCount()),
            'A' => {
                const count = self.takeCount();
                const line = self.editor.cursorPosition().lineNumber;
                try self.editor.setCursor(self.lineEndPosition(line, false));
                try self.enterCountedInsert(.line_end, count);
            },
            'o' => try self.openLine(false, self.takeCount()),
            'O' => try self.openLine(true, self.takeCount()),
            'u' => {
                try self.undoChanges(self.takeCount());
            },
            'r' => self.pending_replace = true,
            '~' => try self.toggleCase(self.takeCount()),
            'J' => try self.joinLines(self.takeCount(), " "),
            'v' => try self.startVisual(.visual),
            'V' => try self.startVisual(.visual_line),
            'R' => try self.startReplaceMode(self.takeCount()),
            'q' => {
                if (self.macro_register != null) {
                    self.macro_register = null;
                } else {
                    self.pending_macro_record = true;
                }
            },
            '@' => self.pending_macro_play = true,
            ':' => {
                self.command_line.begin();
                self.mode = .command_line;
            },
            '/' => self.beginSearch(true),
            '?' => self.beginSearch(false),
            'n' => {
                self.recordJump();
                try self.searchAgain(self.takeCount(), self.search_forward);
            },
            'N' => {
                self.recordJump();
                try self.searchAgain(self.takeCount(), !self.search_forward);
            },
            '"' => self.pending_register_name = true,
            else => return false,
        }
        return true;
    }

    fn handleCtrl(self: *VimEngine, char: u21) !bool {
        if (self.visual != null and (char == 'a' or char == 'x')) {
            const progressive = self.pending_g;
            self.pending_g = false;
            try self.shiftVisualNumbers(char == 'x', progressive, self.takeCount());
            return true;
        }
        switch (char) {
            'r' => try self.redoChanges(self.takeCount()),
            'w' => self.pending_window = true,
            'd' => try self.scrollHalfPage(true, self.takeOptionalCount()),
            'u' => try self.scrollHalfPage(false, self.takeOptionalCount()),
            'f' => try self.scrollPage(true, self.takeOptionalCount()),
            'b' => try self.scrollPage(false, self.takeOptionalCount()),
            'e' => try self.scrollLines(true, self.takeCount()),
            'y' => try self.scrollLines(false, self.takeCount()),
            ']' => {
                self.recordJump();
                _ = try self.commands.execute("editor.action.revealDefinition");
            },
            'o' => {
                if (!try self.historySteps(false, self.takeCount())) return false;
            },
            'i' => {
                if (!try self.historySteps(true, self.takeCount())) return false;
            },
            'v' => try self.startVisual(.visual_block),
            'a' => try self.shiftNumber(false, self.takeCount()),
            'x' => try self.shiftNumber(true, self.takeCount()),
            else => return false,
        }
        return true;
    }

    fn startOperator(self: *VimEngine, operator: Operator) void {
        self.operator = operator;
        self.operator_count = if (self.count_active) self.takeCount() else null;
        self.mode = .operator_pending;
    }

    fn takeOperatorCount(self: *VimEngine) usize {
        const count = (self.operator_count orelse 1) *| self.takeCount();
        self.operator = .none;
        self.operator_count = null;
        self.mode = .normal;
        return @min(count, VIM_MAX_COUNT);
    }

    fn handleOperatorKey(self: *VimEngine, char: u21) !bool {
        if (char == 'f' or char == 'F' or char == 't' or char == 'T') {
            self.pending_find = .{
                .char = 0,
                .forward = char == 'f' or char == 't',
                .till = char == 't' or char == 'T',
            };
            return true;
        }
        if (char == 'i' or char == 'a') {
            self.pending_text_object = char == 'a';
            return true;
        }
        if (char == 'g' and !self.pending_g) {
            self.pending_g = true;
            return true;
        }
        self.pending_g = false;
        const counted = self.count_active or self.operator_count != null;
        const operator = self.operator;
        const count = self.takeOperatorCount();

        // Neovim nv_up/down and nv_goto use inclusive, linewise motions.
        const line = self.editor.cursorPosition().lineNumber;
        const last = self.editor.model.getLineCount();
        const target_line = switch (char) {
            'j' => @min(line +| count, last),
            'k' => @max(line -| count, 1),
            'G', 'g' => if (counted) @min(count, last) else if (char == 'G') last else 1,
            'd', 'c', 'y', '>', '<' => @min(line +| (count - 1), last),
            else => null,
        };
        if (target_line) |target| {
            if ((char == 'j' or char == 'k') and target == line) {
                self.motion_failed = true;
                return true;
            }
            const first = @min(line, target);
            const lines = @max(line, target) - first + 1;
            switch (operator) {
                .delete => try self.deleteLines(first, lines),
                .change => try self.changeLines(first, lines),
                .yank => try self.yankLines(first, lines),
                .indent, .outdent => try self.indentLines(first, lines, operator == .indent),
                .none => unreachable,
            }
            return true;
        }
        if (operator == .change and (char == 'w' or char == 'W')) {
            const target = try self.changeWordTarget(count, char == 'W');
            if (target) |range| try self.applyOperator(operator, range, false);
            return true;
        }
        const target = try self.motionTarget(char, count);
        if (target == null) return false;
        try self.applyOperator(operator, target.?, false);
        return true;
    }

    /// Vim's `cw`/`cW` special case. On a word it changes through the end of
    /// the `count`-th word, without the trailing whitespace that plain `w`
    /// would consume; on a blank it changes the blank run. `ce` is not the
    /// same motion: on a one-character word it would cross into the next word.
    fn changeWordTarget(self: *VimEngine, count: usize, big: bool) !?Range {
        var value = try TextReader.init(self.editor.model);
        defer value.deinit();
        const classifier: *const fn (u8) u8 = if (big) wordClassBig else wordClass;
        const start = self.editor.model.getOffsetAt(self.editor.cursorPosition());
        if (start >= value.len) return null;
        var end = start;
        var range_end_offset = start;
        if (classifier((try value.byteAt(start))) == 0) {
            while (end < value.len and (try value.byteAt(end)) != '\n' and classifier((try value.byteAt(end))) == 0) end += 1;
            // `end` is the first non-blank after the blank run.
            range_end_offset = end;
        } else {
            const cls = classifier((try value.byteAt(start)));
            while (end + 1 < value.len and classifier((try value.byteAt(end + 1))) == cls) end += 1;
            var remaining = @max(count, 1) - 1;
            while (remaining > 0) : (remaining -= 1) {
                var next = end + 1;
                while (next < value.len and classifier((try value.byteAt(next))) == 0) next += 1;
                if (next >= value.len) break;
                const next_cls = classifier((try value.byteAt(next)));
                end = next;
                while (end + 1 < value.len and classifier((try value.byteAt(end + 1))) == next_cls) end += 1;
            }
            // `end` is the last character of the changed words.
            range_end_offset = end + 1;
        }
        const range_end = self.editor.model.getPositionAt(@min(range_end_offset, value.len));
        return Range.fromPositions(self.editor.model.getPositionAt(start), range_end);
    }

    fn motionTarget(self: *VimEngine, char: u21, count: usize) !?Range {
        const cursor = self.editor.cursorPosition();
        switch (char) {
            'h' => {
                const position = try self.leftPositionOnLine(cursor, count);
                if (position.equals(cursor)) return null;
                return Range.fromPositions(position, cursor);
            },
            'l' => {
                const position = try self.rightPositionOnLine(cursor, count);
                if (position.equals(cursor)) return null;
                return Range.fromPositions(cursor, position);
            },
            'w', 'W' => {
                var position = try self.wordPosition(cursor, count, char == 'W', .start);
                // Vim's exclusive-motion rule: when the word motion ends in
                // column 1, the operator stops at the end of the previous line
                // instead of taking the line break (`dw` on a last word).
                if (position.lineNumber > cursor.lineNumber and position.column == 1) {
                    position = Position.init(position.lineNumber - 1, self.lineMaxColumn(position.lineNumber - 1));
                }
                return Range.fromPositions(cursor, position);
            },
            'b', 'B' => {
                const position = try self.wordPosition(cursor, count, char == 'B', .back);
                return Range.fromPositions(position, cursor);
            },
            'e', 'E' => {
                const position = try self.wordPosition(cursor, count, char == 'E', .end);
                return Range.fromPositions(cursor, try self.afterPosition(position));
            },
            '(', ')' => {
                const target = try self.sentenceTarget(char == ')', count);
                return if (char == ')') Range.fromPositions(cursor, target) else Range.fromPositions(target, cursor);
            },
            '{', '}' => {
                const target_line = try self.paragraphTarget(char == '}', count);
                if (char == '}') return Range.fromPositions(Position.init(cursor.lineNumber, 1), Position.init(target_line, 1));
                return Range.fromPositions(Position.init(target_line, 1), Position.init(cursor.lineNumber, 1));
            },
            '%' => {
                const target = try self.matchBracketTarget() orelse return null;
                // `%` is inclusive: an operator takes the matched bracket too.
                if (target.isBefore(cursor)) {
                    return Range.fromPositions(target, try self.afterPosition(cursor));
                }
                return Range.fromPositions(cursor, try self.afterPosition(target));
            },
            '0' => return Range.fromPositions(Position.init(cursor.lineNumber, 1), cursor),
            '^' => return Range.fromPositions(self.firstNonBlank(cursor.lineNumber), cursor),
            '$' => return Range.fromPositions(cursor, Position.init(cursor.lineNumber, self.lineMaxColumn(cursor.lineNumber))),
            else => return null,
        }
    }

    fn rememberLine(self: *VimEngine, line: usize) !void {
        if (self.line_undo) |undo| {
            if (undo.line == line) return;
            self.allocator.free(undo.text);
            self.line_undo = null;
        }
        var content = try self.editor.model.getLineContent(line);
        defer content.deinit();
        self.line_undo = .{ .line = line, .text = try self.allocator.dupe(u8, content.items) };
    }

    fn undoLine(self: *VimEngine) !void {
        const undo = self.line_undo orelse return;
        self.did_change = true;
        const line = undo.line;
        self.editor.beginUndoGroup();
        defer self.editor.endUndoGroup();
        try self.editor.setCursor(Position.init(line, 1));
        try self.editor.applyEdits(
            &[_]modal_host.ITextEdit{.{ .range = Range.init(line, 1, line, self.lineMaxColumn(line)), .text = undo.text }},
            &[_]Position{Position.init(line, 1)},
        );
        self.allocator.free(undo.text);
        self.line_undo = null;
        try self.editor.setCursor(self.firstNonBlank(line));
    }

    fn indentLines(self: *VimEngine, line: usize, count: usize, indent: bool) !void {
        const range = self.linewiseRange(line, count);
        try self.applyOperator(if (indent) .indent else .outdent, range, true);
    }

    fn matchBracketTarget(self: *VimEngine) !?Position {
        const model = self.editor.model;
        const cursor = self.motionCursor();
        if (model.bracketPairs().matchBracket(cursor, null)) |pair| {
            return oppositeBracketPosition(pair, cursor);
        }
        // Vim's `%` searches forward on the cursor's line when it is not on a
        // bracket. `findNextBracket` supplies the next bracket token (skipping
        // brackets inside comments/strings and unexpected closers).
        const next = model.bracketPairs().findNextBracket(cursor) orelse return null;
        if (next.range.startLineNumber != cursor.lineNumber) return null;
        const bracket_position = next.range.getStartPosition();
        const pair = model.bracketPairs().matchBracket(bracket_position, null) orelse return null;
        return oppositeBracketPosition(pair, bracket_position);
    }

    fn matchBracketMotion(self: *VimEngine) !void {
        if (try self.matchBracketTarget()) |position| {
            try self.editor.setCursor(position);
            try self.clampNormal();
        }
    }

    fn sentenceTarget(self: *VimEngine, forward: bool, count: usize) !Position {
        const model = self.editor.model;
        var value = try model.getValue(.LF, false);
        defer value.deinit();
        var offset = model.getOffsetAt(self.motionCursor());
        var remaining = @max(count, 1);
        while (remaining > 0) : (remaining -= 1) {
            if (forward) {
                var index = @min(offset + 1, value.items.len);
                var found = false;
                while (index < value.items.len) : (index += 1) {
                    const byte = value.items[index];
                    if (byte == '.' or byte == '!' or byte == '?') {
                        const next = if (index + 1 < value.items.len) value.items[index + 1] else ' ';
                        if (std.ascii.isWhitespace(next)) {
                            var target = index + 1;
                            while (target < value.items.len and std.ascii.isWhitespace(value.items[target])) target += 1;
                            offset = @min(target, value.items.len -| 1);
                            found = true;
                            break;
                        }
                    }
                }
                if (!found) offset = value.items.len -| 1;
            } else {
                const original = offset;
                var index = offset;
                offset = 0;
                while (index > 0) {
                    index -= 1;
                    const byte = value.items[index];
                    if (byte == '.' or byte == '!' or byte == '?') {
                        var target = index + 1;
                        while (target < value.items.len and std.ascii.isWhitespace(value.items[target])) target += 1;
                        if (target == original) continue;
                        offset = target;
                        break;
                    }
                }
            }
        }
        return model.getPositionAt(offset);
    }

    fn moveSentence(self: *VimEngine, forward: bool, count: usize, select: bool) !void {
        const target = try self.sentenceTarget(forward, count);
        if (select) try self.extendSelection(target) else try self.editor.setCursor(target);
        if (!select) try self.clampNormal();
    }

    // Neovim op_addsub changes the first number inside each selected
    // line. With a g prefix only successful replacements advance the step.
    fn shiftVisualNumbers(self: *VimEngine, decrement: bool, progressive: bool, count: usize) !void {
        const selections = try self.editor.getSelections(self.allocator);
        defer self.allocator.free(selections);
        var edits: std.ArrayList(modal_host.ITextEdit) = .empty;
        defer {
            for (edits.items) |edit| self.allocator.free(edit.text);
            edits.deinit(self.allocator);
        }
        var step: u64 = count;
        for (selections) |selection| {
            var row = selection.startLineNumber;
            while (row <= selection.endLineNumber) : (row += 1) {
                const line = try self.editor.model.getLineContent(row);
                defer line.deinit();
                const start = if (row == selection.startLineNumber) selection.startColumn - 1 else 0;
                const end = if (row == selection.endLineNumber) selection.endColumn - 1 else line.items.len;
                const slice = line.items[start..end];
                const number = VimNumber.find(slice, 0) orelse continue;
                try edits.ensureUnusedCapacity(self.allocator, 1);
                edits.appendAssumeCapacity(.{
                    .range = Range.init(row, start + number.start + 1, row, start + number.end + 1),
                    .text = try number.shift(self.allocator, slice, decrement, step),
                });
                if (progressive) step +%= count;
            }
        }
        try self.applyVisualEdits(edits.items, selections[0].getStartPosition());
    }

    fn applyVisualEdits(self: *VimEngine, edits: []const modal_host.ITextEdit, first: Position) !void {
        self.finishVisual();
        if (edits.len == 0) return self.editor.setCursor(first);
        try self.rememberLine(first.lineNumber);
        self.did_change = true;
        self.editor.beginUndoGroup();
        defer self.editor.endUndoGroup();
        try self.editor.applyEdits(edits, &.{first});
    }

    // Neovim ops.c do_addsub with the default nrformats=bin,hex.
    fn shiftNumber(self: *VimEngine, decrement: bool, count: usize) !void {
        const cursor = self.editor.cursorPosition();
        const line = try self.editor.model.getLineContent(cursor.lineNumber);
        defer line.deinit();
        const number = VimNumber.find(line.items, cursor.column - 1) orelse {
            self.motion_failed = true;
            return;
        };
        const replacement = try number.shift(self.allocator, line.items, decrement, count);
        defer self.allocator.free(replacement);
        try self.rememberLine(cursor.lineNumber);
        self.did_change = true;
        self.editor.beginUndoGroup();
        defer self.editor.endUndoGroup();
        const range = Range.init(cursor.lineNumber, number.start + 1, cursor.lineNumber, number.end + 1);
        try self.editor.applyEdits(&[_]modal_host.ITextEdit{.{ .range = range, .text = replacement }}, &[_]Position{Position.init(cursor.lineNumber, number.start + replacement.len)});
    }

    fn paragraphTarget(self: *VimEngine, forward: bool, count: usize) !usize {
        const line_count = self.editor.model.getLineCount();
        var line = self.motionCursor().lineNumber;
        var remaining = @max(count, 1);
        while (remaining > 0) : (remaining -= 1) {
            if (forward) {
                line += 1;
                while (line <= line_count and !try self.isBlankLine(line)) : (line += 1) {}
                if (line > line_count) return line_count;
            } else {
                line -|= 1;
                while (line > 1 and !try self.isBlankLine(line)) : (line -= 1) {}
                if (line == 0) return 1;
            }
        }
        return line;
    }

    fn isBlankLine(self: *VimEngine, line: usize) !bool {
        var content = try self.editor.model.getLineContent(line);
        defer content.deinit();
        for (content.items) |byte| {
            if (byte != ' ' and byte != '\t') return false;
        }
        return true;
    }

    fn moveParagraph(self: *VimEngine, forward: bool, count: usize, select: bool) !void {
        const target = Position.init(try self.paragraphTarget(forward, count), 1);
        if (select) try self.extendSelection(target) else try self.editor.setCursor(target);
    }

    fn moveToScreenLine(self: *VimEngine, where: enum { top, middle, bottom }, count: usize) !void {
        const height = self.editor.textHeight();
        const top = self.editor.topViewLine();
        const max_view = self.editor.viewLineCount();
        const last_view = @min(top +| (height -| 1), max_view);
        const target_view = switch (where) {
            .top => @min(top +| (count -| 1), last_view),
            .middle => top + (last_view -| top) / 2,
            .bottom => last_view -| (count -| 1),
        };
        const line = @min(self.editor.modelLineNumber(target_view), self.editor.model.getLineCount());
        try self.editor.setCursor(self.firstNonBlank(line));
    }

    fn searchWord(self: *VimEngine, forward: bool, count: usize) !void {
        const cursor = self.editor.cursorPosition();
        var line = try self.editor.model.getLineContent(cursor.lineNumber);
        defer line.deinit();
        var start = @min(cursor.column - 1, line.items.len);
        while (start > 0 and isWordByte(line.items[start - 1])) start -= 1;
        var end = @min(cursor.column - 1, line.items.len);
        while (end < line.items.len and isWordByte(line.items[end])) end += 1;
        if (end <= start) return;
        self.last_search.clearRetainingCapacity();
        try self.last_search.appendSlice(self.allocator, line.items[start..end]);
        self.last_search_match = null;
        const was_regex = self.search_is_regex;
        self.search_is_regex = false;
        defer self.search_is_regex = was_regex;
        try self.searchAgain(@max(count, 1), forward);
    }

    fn lastNonBlank(self: *VimEngine, line: usize) Position {
        const content = self.editor.model.getLineContent(line) catch return Position.init(line, 1);
        var mutable = content;
        defer mutable.deinit();
        var index = mutable.items.len;
        while (index > 0) : (index -= 1) {
            if (mutable.items[index - 1] != ' ' and mutable.items[index - 1] != '\t') break;
        }
        return Position.init(line, if (index == 0) 1 else index);
    }

    fn applyOperator(self: *VimEngine, operator: Operator, range: Range, linewise: bool) !void {
        if (operator == .indent or operator == .outdent) {
            try self.applyIndent(operator, range, linewise, 1);
            return;
        }
        const register = self.selectedRegister();
        const text = try self.rangeText(range);
        defer self.allocator.free(text);
        // A linewise register always ends in a line break, including when
        // the last selected line is the final line of the model.
        if (linewise) {
            const lines = try std.mem.concat(self.allocator, u8, &.{ text, "\n" });
            defer self.allocator.free(lines);
            try self.writeRegister(register, lines, true);
        } else {
            try self.writeRegister(register, text, false);
        }
        if (operator == .yank) {
            if (register != '_') self.editor.flashRanges(&.{range});
            if (!linewise) try self.editor.setCursor(range.startPosition());
            return;
        }
        try self.rememberLine(range.startLineNumber);
        self.did_change = true;
        self.editor.beginUndoGroup();
        var keep_group = false;
        defer if (!keep_group) self.editor.endUndoGroup();
        // Only deletion consumes a separator. At EOF that separator
        // precedes the block and must stay out of the register.
        var edit = range;
        if (linewise and operator == .delete) {
            if (range.endLineNumber < self.editor.model.getLineCount()) {
                edit = Range.init(range.startLineNumber, 1, range.endLineNumber + 1, 1);
            } else if (range.startLineNumber > 1) {
                const previous = range.startLineNumber - 1;
                edit = Range.init(previous, self.lineMaxColumn(previous), range.endLineNumber, range.endColumn);
            }
        }
        try self.editor.setCursor(edit.startPosition());
        try self.editor.applyEdits(&[_]modal_host.ITextEdit{.{ .range = edit, .text = "" }}, &[_]Position{edit.startPosition()});
        if (operator == .change) {
            keep_group = true;
            try self.enterInsert(true);
        } else {
            try self.clampNormal();
        }
    }

    fn applyIndent(self: *VimEngine, operator: Operator, range: Range, linewise: bool, levels: usize) !void {
        const start_line = range.startLineNumber;
        var end_line = range.endLineNumber;
        if (!linewise and end_line > start_line and range.endColumn == 1) end_line -= 1;
        try self.rememberLine(start_line);
        self.did_change = true;
        self.editor.beginUndoGroup();
        defer self.editor.endUndoGroup();
        var line = start_line;
        while (line <= end_line) : (line += 1) {
            for (0..@max(levels, 1)) |_| {
                try self.shiftLine(line, operator == .indent);
            }
        }
        // Vim leaves the cursor in the first column of the first line.
        try self.editor.setCursor(Position.init(start_line, 1));
    }

    fn shiftLine(self: *VimEngine, line_number: usize, indent: bool) !void {
        const content = try self.editor.model.getLineContent(line_number);
        defer content.deinit();
        // Vim leaves truly empty lines unchanged.
        if (content.items.len == 0) return;
        const info = indentInfo(content.items);
        const target = if (indent) info.width + self.shift_width else info.width -| self.shift_width;
        var prefix: std.ArrayList(u8) = .empty;
        defer prefix.deinit(self.allocator);
        try prefix.appendNTimes(self.allocator, '\t', target / VIM_TAB_STOP);
        try prefix.appendNTimes(self.allocator, ' ', target % VIM_TAB_STOP);
        try self.editor.applyEdits(
            &[_]modal_host.ITextEdit{.{ .range = Range.init(line_number, 1, line_number, 1 + info.prefix_len), .text = prefix.items }},
            &[_]Position{Position.init(line_number, 1)},
        );
    }

    fn changeChars(self: *VimEngine, count: usize) !void {
        const cursor = self.editor.cursorPosition();
        const end = try self.rightPositionOnLine(cursor, count);
        if (cursor.equals(end)) return;
        self.editor.beginUndoGroup();
        try self.applyChangeRange(Range.fromPositions(cursor, end));
    }

    fn changeLines(self: *VimEngine, line: usize, count: usize) !void {
        try self.applyOperator(.change, self.linewiseRange(line, count), true);
    }

    fn changeToLineEnd(self: *VimEngine, count: usize) !void {
        const cursor = self.editor.cursorPosition();
        const target_line = @min(cursor.lineNumber +| (count -| 1), self.editor.model.getLineCount());
        const end = Position.init(target_line, self.lineMaxColumn(target_line));
        if (cursor.equals(end)) return;
        self.editor.beginUndoGroup();
        try self.applyChangeRange(Range.fromPositions(cursor, end));
    }

    /// Deletes `range` and enters insert mode inside the already-open undo
    /// group. The group closes when insert mode is left.
    fn applyChangeRange(self: *VimEngine, range: Range) !void {
        try self.rememberLine(range.startLineNumber);
        self.did_change = true;
        const text = try self.rangeText(range);
        defer self.allocator.free(text);
        try self.writeRegister(self.selectedRegister(), text, false);
        try self.editor.setCursor(range.startPosition());
        try self.editor.applyEdits(&[_]modal_host.ITextEdit{.{ .range = range, .text = "" }}, &[_]Position{range.startPosition()});
        self.insert_group = true;
        self.mode = .insert;
        self.counted_insert = .none;
        self.counted_insert_count = 1;
        self.resetPending();
    }

    fn deleteChars(self: *VimEngine, count: usize, backward: bool) !bool {
        const cursor = self.editor.cursorPosition();
        const start = if (backward) try self.leftPositionOnLine(cursor, count) else cursor;
        const end = if (backward) cursor else try self.rightPositionOnLine(cursor, count);
        if (start.equals(end)) return true;
        try self.applyOperator(.delete, Range.fromPositions(start, end), false);
        return true;
    }

    fn deleteToLineEnd(self: *VimEngine, count: usize) !void {
        const cursor = self.editor.cursorPosition();
        const target_line = @min(cursor.lineNumber +| (count -| 1), self.editor.model.getLineCount());
        const end = Position.init(target_line, self.lineMaxColumn(target_line));
        try self.applyOperator(.delete, Range.fromPositions(cursor, end), false);
    }

    fn deleteLines(self: *VimEngine, line: usize, count: usize) !void {
        const cursor = self.editor.cursorPosition();
        const range = self.linewiseRange(line, count);
        try self.applyOperator(.delete, range, true);
        // Vim keeps the cursor line and column on the line that takes the
        // deleted block's place; past EOF that is the new last line.
        const line_count = self.editor.model.getLineCount();
        const target_line = @min(@max(line, 1), line_count);
        const last = self.lineEndPosition(target_line, true);
        try self.editor.setCursor(Position.init(target_line, @min(cursor.column, last.column)));
    }

    fn yankLines(self: *VimEngine, line: usize, count: usize) !void {
        const range = self.linewiseRange(line, count);
        try self.applyOperator(.yank, range, true);
        // Normal-mode yanks keep the desired column on the first yanked line.
        try self.gotoAbsoluteLine(range.startLineNumber);
    }

    /// Contents of the selected lines, excluding the final separator.
    fn linewiseRange(self: *VimEngine, line: usize, count: usize) Range {
        const line_count = self.editor.model.getLineCount();
        const start = @min(@max(line, 1), line_count);
        const end = @min(start +| (count -| 1), line_count);
        return Range.init(start, 1, end, self.lineMaxColumn(end));
    }

    fn enterAppend(self: *VimEngine, count: usize) !void {
        const cursor = self.editor.cursorPosition();
        const line = try self.editor.model.getLineContent(cursor.lineNumber);
        defer line.deinit();
        if (line.items.len > 0) {
            try self.editor.setCursor(try self.rightPosition(cursor, 1));
        }
        try self.enterCountedInsert(.append, count);
    }

    fn startReplaceMode(self: *VimEngine, count: usize) !void {
        self.clearReplaceUndo();
        try self.enterCountedInsert(.replace, count);
        self.mode = .replace;
    }

    fn clearReplaceUndo(self: *VimEngine) void {
        for (self.replace_undo.items) |entry| self.allocator.free(entry.text);
        self.replace_undo.clearRetainingCapacity();
    }

    fn replaceAtCursor(self: *VimEngine, char: u21) !void {
        self.did_change = true;
        const cursor = self.editor.cursorPosition();
        const line = try self.editor.model.getLineContent(cursor.lineNumber);
        defer line.deinit();
        var buffer: [4]u8 = undefined;
        const len = std.unicode.utf8Encode(char, &buffer) catch return;
        if (cursor.column <= line.items.len) {
            const end_column = try self.nextColumn(cursor.lineNumber, cursor.column);
            const range = Range.init(cursor.lineNumber, cursor.column, cursor.lineNumber, end_column);
            var original = try self.editor.model.getValueInRange(range, .LF);
            defer original.deinit();
            try self.replace_undo.append(self.allocator, .{
                .position = cursor,
                .text = try self.allocator.dupe(u8, original.items),
            });
            try self.editor.applyEdits(
                &[_]modal_host.ITextEdit{.{ .range = range, .text = buffer[0..len] }},
                &[_]Position{Position.init(cursor.lineNumber, cursor.column + len)},
            );
        } else {
            try self.replace_undo.append(self.allocator, .{
                .position = cursor,
                .text = try self.allocator.dupe(u8, ""),
            });
            try self.editor.insertText(buffer[0..len]);
        }
    }

    /// Replace-mode <BS> restores the character (or the appended position) it
    /// replaced and leaves the cursor on the restored character.
    fn replaceBackspace(self: *VimEngine) !void {
        self.did_change = true;
        if (self.replace_undo.pop()) |entry| {
            defer self.allocator.free(entry.text);
            const range = Range.init(
                entry.position.lineNumber,
                entry.position.column,
                entry.position.lineNumber,
                try self.nextColumn(entry.position.lineNumber, entry.position.column),
            );
            try self.editor.applyEdits(
                &[_]modal_host.ITextEdit{.{ .range = range, .text = entry.text }},
                &[_]Position{entry.position},
            );
            try self.editor.setCursor(entry.position);
            return;
        }
        try self.editor.deleteLeft();
    }

    fn enterInsert(self: *VimEngine, group_active: bool) !void {
        try self.rememberLine(self.editor.cursorPosition().lineNumber);
        self.last_insert_position = self.editor.cursorPosition();
        if (!group_active) self.editor.beginUndoGroup();
        self.insert_group = true;
        self.mode = .insert;
        self.counted_insert = .none;
        self.counted_insert_count = 1;
        self.resetPending();
    }

    fn enterCountedInsert(self: *VimEngine, kind: CountedInsert, count: usize) !void {
        try self.enterInsert(false);
        self.counted_insert = kind;
        self.counted_insert_count = @max(count, 1);
        self.counted_insert_start = self.editor.cursorPosition();
    }

    fn openLine(self: *VimEngine, above: bool, count: usize) !void {
        const copies = @max(count, 1);
        self.did_change = true;
        const cursor = self.editor.cursorPosition();
        try self.rememberLine(cursor.lineNumber);
        self.editor.beginUndoGroup();
        errdefer self.editor.endUndoGroup();
        if (above) {
            try self.editor.insertLineBefore();
        } else {
            try self.editor.insertLineAfter();
        }
        self.insert_group = true;
        self.mode = .insert;
        self.counted_insert = if (above) .open_above else .open_below;
        self.counted_insert_count = copies;
        self.counted_insert_start = self.editor.cursorPosition();
        self.resetPending();
    }

    fn finishInsert(self: *VimEngine) !void {
        if (self.mode == .insert) self.editor.cancelEditorSuggestions();
        const counted_kind = self.counted_insert;
        const counted_count = self.counted_insert_count;
        const counted_start = self.counted_insert_start;
        self.counted_insert = .none;
        self.counted_insert_count = 1;
        if (counted_count > 1) {
            try self.applyCountedInsert(counted_kind, counted_count, counted_start);
        }
        if (self.mode == .replace) self.clearReplaceUndo();
        self.last_insert_position = self.editor.cursorPosition();
        if (self.insert_group) {
            self.editor.endUndoGroup();
            self.insert_group = false;
        }
        self.mode = .normal;
        if (self.block_insert) {
            self.block_insert = false;
            const first = self.editor.getSelection().getPosition();
            try self.editor.setSelections(&[_]Selection{Selection.init(first.lineNumber, first.column, first.lineNumber, first.column)});
        }
        // Neovim ins_esc backs up only when there is a character to the left.
        try self.moveLeftOnLine(1, false);
    }

    fn applyCountedInsert(self: *VimEngine, kind: CountedInsert, count: usize, start: Position) !void {
        if (kind == .none) return;
        const model = self.editor.model;
        const cursor = self.editor.cursorPosition();
        switch (kind) {
            .insert, .append, .line_start, .line_end => {
                const start_offset = model.getOffsetAt(start);
                const end_offset = model.getOffsetAt(cursor);
                if (end_offset <= start_offset) return;
                const text = try self.rangeText(Range.fromPositions(start, cursor));
                defer self.allocator.free(text);
                if (text.len == 0) return;
                var extra: std.ArrayList(u8) = .empty;
                defer extra.deinit(self.allocator);
                try extra.ensureTotalCapacity(self.allocator, text.len * (count - 1));
                for (1..count) |_| try extra.appendSlice(self.allocator, text);
                if (extra.items.len == 0) return;
                try self.editor.applyEdits(
                    &[_]modal_host.ITextEdit{.{ .range = Range.fromPositions(cursor, cursor), .text = extra.items }},
                    &[_]Position{cursor},
                );
                const desired = start_offset + text.len * count;
                try self.editor.setCursor(model.getPositionAt(desired));
            },
            .replace => {
                const start_offset = model.getOffsetAt(start);
                const end_offset = model.getOffsetAt(cursor);
                if (end_offset <= start_offset) return;
                const text = try self.rangeText(Range.fromPositions(start, cursor));
                defer self.allocator.free(text);
                if (text.len == 0) return;
                var repeated: std.ArrayList(u8) = .empty;
                defer repeated.deinit(self.allocator);
                try repeated.ensureTotalCapacity(self.allocator, text.len * count);
                for (0..count) |_| try repeated.appendSlice(self.allocator, text);
                const doc_length = model.getValueLength(null, false);
                const target_end = @min(start_offset + text.len * count, doc_length);
                try self.editor.applyEdits(
                    &[_]modal_host.ITextEdit{.{
                        .range = Range.fromPositions(start, model.getPositionAt(target_end)),
                        .text = repeated.items,
                    }},
                    &[_]Position{cursor},
                );
                const desired = @min(start_offset + repeated.items.len, model.getValueLength(null, false));
                try self.editor.setCursor(model.getPositionAt(desired));
            },
            .open_above, .open_below => {
                const line_start = Position.init(start.lineNumber, 1);
                const line_start_offset = model.getOffsetAt(line_start);
                const end_offset = model.getOffsetAt(cursor);
                if (end_offset < line_start_offset) return;
                const text = try self.rangeText(Range.fromPositions(line_start, cursor));
                defer self.allocator.free(text);
                var extra: std.ArrayList(u8) = .empty;
                defer extra.deinit(self.allocator);
                for (1..count) |_| {
                    try extra.append(self.allocator, '\n');
                    try extra.appendSlice(self.allocator, text);
                }
                if (extra.items.len > 0) {
                    try self.editor.applyEdits(
                        &[_]modal_host.ITextEdit{.{
                            .range = Range.fromPositions(cursor, cursor),
                            .text = extra.items,
                        }},
                        &[_]Position{cursor},
                    );
                    try self.editor.setCursor(model.getPositionAt(end_offset + extra.items.len));
                }
            },
            .none => {},
        }
    }

    fn handleInsert(self: *VimEngine, event: *const KeyInputEvent) !bool {
        const editor_key = switch (event.key) {
            .text => !self.insert_register,
            .char => !event.mods.ctrl and !event.mods.alt and !self.insert_register,
            .enter, .tab, .backtab, .backspace, .delete, .up, .down, .left, .right, .home, .end, .page_up, .page_down => true,
            else => false,
        };
        if (self.mode == .insert and editor_key) {
            self.editor.dispatchEditorKey(event);
            switch (event.key) {
                .text, .char, .enter, .tab, .backtab, .backspace, .delete => self.did_change = true,
                else => {},
            }
            return true;
        }

        switch (event.key) {
            .text => |text| {
                if (self.insert_register) {
                    self.insert_register = false;
                    try self.insertRegister(text);
                    return true;
                }
                self.did_change = true;
                if (self.mode == .replace) {
                    var view = std.unicode.Utf8View.init(text) catch return false;
                    var iterator = view.iterator();
                    while (iterator.nextCodepoint()) |codepoint| try self.replaceAtCursor(codepoint);
                    return true;
                }
                try self.editor.insertText(text);
                return true;
            },
            .char => |char| {
                if (self.insert_register and !event.mods.alt) {
                    self.insert_register = false;
                    try self.insertRegisterAt(char);
                    return true;
                }
                if (event.mods.ctrl) {
                    switch (char) {
                        'w' => try self.deleteWordBefore(),
                        'u' => try self.deleteToLineStart(),
                        'r' => self.insert_register = true,
                        '[' => try self.finishInsert(),
                        else => return false,
                    }
                    return true;
                }
                if (event.mods.alt) return false;
                if (self.mode == .replace) {
                    try self.replaceAtCursor(char);
                    return true;
                }
                self.did_change = true;
                var buffer: [4]u8 = undefined;
                const len = std.unicode.utf8Encode(char, &buffer) catch return false;
                try self.editor.insertText(buffer[0..len]);
                return true;
            },
            .escape => try self.finishInsert(),
            .enter => {
                self.did_change = true;
                try self.editor.newline();
            },
            .tab => {
                self.did_change = true;
                try self.editor.insertTab();
            },
            .backtab => {
                self.did_change = true;
                try self.editor.outdent();
            },
            .backspace => {
                self.did_change = true;
                if (self.mode == .replace) try self.replaceBackspace() else try self.editor.deleteLeft();
            },
            .delete => {
                self.did_change = true;
                try self.editor.deleteRight();
            },
            .up => try self.moveLogicalLine(false, false, 1),
            .down => try self.moveLogicalLine(true, false, 1),
            .left => try self.moveLeft(1, false),
            .right => try self.moveRight(1, false),
            .home => try self.editor.setCursor(Position.init(self.editor.cursorPosition().lineNumber, 1)),
            .end => try self.editor.setCursor(self.lineEndPosition(self.editor.cursorPosition().lineNumber, false)),
            .insert => {},
            .f1, .f2, .f3, .f4, .f5, .f6, .f7, .f8, .f9, .f10, .f11, .f12 => return false,
            .page_up => _ = self.editor.scrollViewLines(-@as(isize, @intCast(self.editor.textHeight()))),
            .page_down => _ = self.editor.scrollViewLines(@intCast(self.editor.textHeight())),
            .paste_start, .paste_end => return false,
        }
        return true;
    }

    pub fn cancelCommandLine(self: *VimEngine) void {
        if (self.mode != .command_line) return;
        self.command_line.input.focused = false;
        self.mode = .normal;
    }

    fn handleCommandLine(self: *VimEngine, event: *const KeyInputEvent) !bool {
        const action = self.command_line.handleKey(event, .vim);
        if (action == .editing) return true;
        self.cancelCommandLine();
        if (action == .accept) try self.executeCommandLine();
        return true;
    }

    fn handleSearchInput(self: *VimEngine, event: *const KeyInputEvent) !bool {
        switch (event.key) {
            .escape => {
                try self.cancelSearchPreview();
                self.mode = if (self.visual) |v| v.mode else .normal;
                if (self.visual != null) try self.projectVisual();
                self.search_buffer.clearRetainingCapacity();
                // Vim restores the previous pattern's hlsearch, not the
                // abandoned preview.
                try self.refreshCommittedHighlight();
            },
            .enter => {
                const forward = self.mode == .search_forward;
                if (self.search_buffer.items.len > 0) {
                    self.last_search.clearRetainingCapacity();
                    try self.last_search.appendSlice(self.allocator, self.search_buffer.items);
                }
                self.mode = .normal;
                self.recordJump();
                // Search from the pre-prompt cursor so the committed match is
                // the one that was previewed (or the count-th one).
                try self.restoreSearchOrigin();
                self.search_origin = null;
                const count = self.search_count;
                self.search_count = 1;
                self.last_search_match = null;
                if (self.visual) |v| {
                    self.mode = v.mode;
                    try self.projectVisual();
                }
                try self.searchAgain(count, forward);
            },
            .backspace => {
                if (self.search_buffer.items.len > 0) self.search_buffer.items.len -= 1;
                try self.updateSearchPreview();
            },
            .text => |text| {
                try self.search_buffer.appendSlice(self.allocator, text);
                try self.updateSearchPreview();
            },
            .char => |char| {
                if (event.mods.ctrl) return false;
                var buffer: [4]u8 = undefined;
                const len = std.unicode.utf8Encode(char, &buffer) catch return false;
                try self.search_buffer.appendSlice(self.allocator, buffer[0..len]);
                try self.updateSearchPreview();
            },
            else => return false,
        }
        return true;
    }

    fn beginSearch(self: *VimEngine, forward: bool) void {
        self.search_origin = self.motionCursor();
        self.search_count = self.takeCount();
        self.search_buffer.clearRetainingCapacity();
        self.search_forward = forward;
        self.mode = if (forward) .search_forward else .search_backward;
    }

    fn restoreSearchOrigin(self: *VimEngine) !void {
        const origin = self.search_origin orelse return;
        try self.editor.setCursor(origin);
        try self.editor.clampNormal();
        self.editor.revealRange(Range.init(origin.lineNumber, origin.column, origin.lineNumber, origin.column));
    }

    fn cancelSearchPreview(self: *VimEngine) !void {
        try self.restoreSearchOrigin();
        self.search_origin = null;
        self.search_count = 1;
    }

    /// Vim's `incsearch`: while the prompt is edited, move the cursor to the
    /// first match after the pre-search cursor and highlight every match of
    /// the pattern being typed. An empty pattern or no match restores the
    /// cursor and the committed highlights.
    fn updateSearchPreview(self: *VimEngine) !void {
        const origin = self.search_origin orelse return;
        if (self.search_buffer.items.len == 0) {
            try self.restoreSearchOrigin();
            try self.refreshCommittedHighlight();
            return;
        }

        const forward = self.mode == .search_forward;
        const pattern = self.search_buffer.items;
        const found = try self.searchFrom(pattern, origin, forward) orelse {
            try self.restoreSearchOrigin();
            self.editor.setSearchHighlights(&.{}, null);
            return;
        };

        try self.editor.setCursor(found.startPosition());
        try self.editor.clampNormal();
        self.editor.revealRange(found);
        try self.refreshSearchHighlights(pattern, self.search_is_regex, found);
    }

    /// Repaints the highlights for the committed pattern and current match.
    /// `:noh` keeps the pattern but suppresses the paint until a new search
    /// runs again, like Vim's `no_hlsearch`.
    fn refreshCommittedHighlight(self: *VimEngine) !void {
        if (self.hlsearch_disabled) {
            self.editor.setSearchHighlights(&.{}, null);
            return;
        }
        try self.refreshSearchHighlights(self.last_search.items, self.search_is_regex, self.last_search_match);
    }

    /// Highlights every match of `pattern` with the find-match colors and
    /// `current` with the current-find-match color, exactly like Ctrl+F.
    fn refreshSearchHighlights(self: *VimEngine, pattern: []const u8, is_regex: bool, current: ?Range) !void {
        if (pattern.len == 0) {
            self.editor.setSearchHighlights(&.{}, null);
            return;
        }

        var matches = try self.editor.model.findMatches(
            pattern,
            null,
            is_regex,
            !self.ignore_case,
            null,
            false,
            SEARCH_HIGHLIGHT_LIMIT,
        );
        defer matches.deinit(self.editor.model.getAllocator());

        var ranges: std.ArrayList(Range) = .empty;
        defer ranges.deinit(self.allocator);
        for (matches.items) |match| try ranges.append(self.allocator, match.range);
        if (current) |range| {
            var included = false;
            for (ranges.items) |match| {
                if (Range.equalsRange(match, range)) {
                    included = true;
                    break;
                }
            }
            if (!included) try ranges.append(self.allocator, range);
        }
        self.editor.setSearchHighlights(ranges.items, current);
    }

    fn executeCommandLine(self: *VimEngine) !void {
        const command = std.mem.trim(u8, self.command_line.input.getValue(), " \t");
        if (command.len == 0) return;
        if (std.mem.eql(u8, command, "w")) {
            _ = try self.commands.execute("workbench.action.files.save");
        } else if (std.mem.eql(u8, command, "q")) {
            try self.window.closeActiveGroup();
        } else if (std.mem.eql(u8, command, "q!")) {
            try self.window.forceCloseActiveGroup();
        } else if (std.mem.eql(u8, command, "wq")) {
            _ = try self.commands.execute("workbench.action.files.save");
            try self.window.closeActiveGroup();
        } else if (std.mem.eql(u8, command, "bn")) {
            try self.window.switchTab(1);
        } else if (std.mem.eql(u8, command, "bp")) {
            try self.window.switchTab(-1);
        } else if (std.mem.eql(u8, command, "bd")) {
            _ = try self.commands.execute("workbench.action.closeActiveEditor");
        } else if (std.mem.eql(u8, command, "sp")) {
            _ = try self.commands.execute("workbench.action.splitEditorDown");
        } else if (std.mem.eql(u8, command, "vsp")) {
            _ = try self.commands.execute("workbench.action.splitEditorRight");
        } else if (isNohlsearchCommand(command)) {
            // `:noh` is only the shortest abbreviation of `:nohlsearch`; Vim
            // keeps the pattern and clears the painted highlight until the
            // next search runs.
            self.hlsearch_disabled = true;
            self.editor.setSearchHighlights(&.{}, null);
        } else if (std.mem.eql(u8, command, "$")) {
            try self.editor.setCursor(self.firstNonBlank(self.editor.model.getLineCount()));
        } else if (std.mem.eql(u8, command, "set ignorecase")) {
            self.ignore_case = true;
        } else if (std.mem.eql(u8, command, "set noignorecase")) {
            self.ignore_case = false;
        } else if (std.mem.eql(u8, command, "set regex")) {
            self.search_is_regex = true;
        } else if (std.mem.eql(u8, command, "set noregex")) {
            self.search_is_regex = false;
        } else if (std.mem.startsWith(u8, command, "e ")) {
            try self.window.openPath(std.mem.trim(u8, command[2..], " "));
        } else if (std.fmt.parseInt(usize, command, 10)) |line| {
            try self.editor.setCursor(self.firstNonBlank(@min(line, self.editor.model.getLineCount())));
        } else |_| {
            self.window.setMessage("Vim: unsupported command");
        }
    }

    // TextModel.findPreviousMatch truncates the current line at the cursor.
    // Vim compares match *starts*, so a match spanning that point counts too.
    fn matchAt(self: *VimEngine, pattern: []const u8, cursor: Position) !?Range {
        const model = self.editor.model;
        var scope = [_]Range{Range.init(cursor.lineNumber, 1, cursor.lineNumber, self.lineMaxColumn(cursor.lineNumber))};
        var matches = try model.findMatches(pattern, &scope, self.search_is_regex, !self.ignore_case, null, false, std.math.maxInt(usize));
        defer matches.deinit(model.getAllocator());
        for (matches.items) |match| {
            if (cursor.isBefore(match.range.startPosition())) break;
            if (cursor.isBefore(match.range.endPosition())) return match.range;
        }
        return null;
    }

    fn searchFrom(self: *VimEngine, pattern: []const u8, cursor: Position, forward: bool) !?Range {
        if (!forward) {
            if (try self.matchAt(pattern, cursor)) |r| {
                if (r.startPosition().isBefore(cursor)) return r;
            }
        }
        const model = self.editor.model;
        const match = if (forward)
            try model.findNextMatch(pattern, try self.afterPosition(cursor), self.search_is_regex, !self.ignore_case, null, false)
        else
            try model.findPreviousMatch(pattern, cursor, self.search_is_regex, !self.ignore_case, null, false);
        return if (match) |m| m.range else null;
    }

    fn searchTarget(self: *VimEngine, forward: bool, count: usize, include_current: bool) !?Range {
        const pattern = self.last_search.items;
        if (pattern.len == 0) return null;
        const cursor = self.motionCursor();
        var found = if (include_current) try self.matchAt(pattern, cursor) else null;
        var remaining = count;
        if (found != null) {
            remaining -= 1;
        } else if (self.last_search_match) |last| {
            if (last.containsPosition(&cursor) and cursor.isBefore(last.endPosition())) found = last;
        }
        while (remaining > 0) : (remaining -= 1) {
            // Start n after the entire previous match, including when the
            // suffix of a regex match would itself match the pattern.
            const from = if (found) |r|
                if (forward and !r.isEmpty()) try self.leftPosition(r.endPosition(), 1) else r.startPosition()
            else
                cursor;
            found = try self.searchFrom(pattern, from, forward) orelse return null;
        }
        return found;
    }

    // Neovim current_search: gn/gN select a match containing the cursor,
    // then extend from the original anchor on consecutive commands.
    fn selectSearchMatch(self: *VimEngine, forward: bool, count: usize) !void {
        const range = try self.searchTarget(forward, count, self.visual == null) orelse return;
        const first = range.startPosition();
        const last = if (range.isEmpty()) first else try self.leftPosition(range.endPosition(), 1);
        const anchor = if (self.visual) |v| v.anchor else if (forward) first else last;
        self.mode = .visual;
        self.visual = .{ .mode = .visual, .anchor = anchor, .cursor = if (forward) last else first };
        self.last_search_match = range;
        try self.projectVisual();
        try self.refreshSearchHighlights(self.last_search.items, self.search_is_regex, range);
    }

    fn searchAgain(self: *VimEngine, count: usize, forward: bool) !void {
        const range = try self.searchTarget(forward, count, false) orelse return;
        self.last_search_match = range;
        self.hlsearch_disabled = false;
        if (self.visual != null) {
            try self.extendSelection(range.startPosition());
        } else {
            try self.editor.setCursor(range.startPosition());
            try self.clampNormal();
        }
        self.editor.revealRange(range);
        try self.refreshSearchHighlights(self.last_search.items, self.search_is_regex, range);
    }

    // Neovim's default nostartofline keeps the desired column on G/gg.
    fn gotoAbsoluteLine(self: *VimEngine, line: usize) !void {
        const current = self.editor.cursorPosition().lineNumber;
        const target = @min(line, self.editor.model.getLineCount());
        if (current == target) return;
        try self.moveLogicalLine(target > current, false, @max(current, target) - @min(current, target));
        try self.clampNormal();
    }

    fn gotoLine(self: *VimEngine, line: usize) !void {
        try self.editor.setCursor(self.firstNonBlank(@min(line, self.editor.model.getLineCount())));
    }

    fn gotoFileUnderCursor(self: *VimEngine) !void {
        const position = self.editor.cursorPosition();
        const line = try self.editor.model.getLineContent(position.lineNumber);
        defer line.deinit();
        var start = @min(position.column - 1, line.items.len);
        while (start > 0 and isWordByte(line.items[start - 1])) start -= 1;
        var end = @min(position.column - 1, line.items.len);
        while (end < line.items.len and isWordByte(line.items[end])) end += 1;
        if (end <= start) return;
        try self.window.openPath(line.items[start..end]);
    }

    fn handleZ(self: *VimEngine, char: u21) !bool {
        if (self.count_active) {
            const target = @min(self.takeCount(), self.editor.model.getLineCount());
            try self.editor.setCursor(self.firstNonBlank(target));
        }
        const height = self.editor.textHeight();
        const cursor_view = self.editor.cursorViewLine();
        const view_count = self.editor.viewLineCount();
        switch (char) {
            'z' => _ = self.editor.setTopViewLine(@min(cursor_view -| ((height -| 1) / 2), view_count)),
            't' => _ = self.editor.setTopViewLine(@min(cursor_view, view_count)),
            'b' => _ = self.editor.setTopViewLine(@min(cursor_view -| (height -| 1), view_count)),
            'a' => _ = try self.commands.execute("editor.toggleFold"),
            'c' => _ = try self.commands.execute("editor.fold"),
            'o' => _ = try self.commands.execute("editor.unfold"),
            'M' => _ = try self.commands.execute("editor.foldAll"),
            'R' => _ = try self.commands.execute("editor.unfoldAll"),
            else => return false,
        }
        return true;
    }

    fn scrollHalfPage(self: *VimEngine, down: bool, count: ?usize) !void {
        const delta: usize = count orelse @max(self.editor.textHeight() / 2, 1);
        const step = @max(delta, 1);
        const top = self.editor.topViewLine();
        const max_top = @max(1, self.editor.viewLineCount() -| self.editor.textHeight() + 1);
        const new_top = if (down) @min(top + step, max_top) else @max(top -| step, 1);
        // Moving the cursor through the editor reveals it and can move the
        // viewport, so set the command's viewport after the motion.
        if (self.visual != null) {
            try self.moveLogicalLine(down, true, step);
        } else try self.editor.moveWrappedLine(down, false, step);
        _ = self.editor.setTopViewLine(new_top);
        if (self.visual == null) self.editor.ensureCursorVisible();
    }

    fn scrollPage(self: *VimEngine, down: bool, pages: ?usize) !void {
        // Vim scrolls a page by two fewer lines than the window height.
        const delta: usize = @max(self.editor.textHeight() -| 2, 1) *| (pages orelse 1);
        const top = self.editor.topViewLine();
        const view_count = self.editor.viewLineCount();
        const new_top = if (down) @min(top +| delta, view_count) else @max(top -| delta, 1);
        if (self.visual != null) {
            try self.moveLogicalLine(down, true, delta);
            _ = self.editor.setTopViewLine(new_top);
            return;
        }
        const height = self.editor.textHeight();
        const cursor_view = self.editor.cursorViewLine();
        if (down) {
            if (cursor_view < new_top) try self.setCursorOnViewLine(new_top);
        } else {
            const new_bottom = @min(new_top +| (height -| 1), view_count);
            if (cursor_view > new_bottom) try self.setCursorOnViewLine(new_bottom);
        }
        _ = self.editor.setTopViewLine(new_top);
        self.editor.ensureCursorVisible();
    }

    fn setCursorOnViewLine(self: *VimEngine, view_line: usize) !void {
        const line = @min(
            self.editor.modelLineNumber(@min(view_line, self.editor.viewLineCount())),
            self.editor.model.getLineCount(),
        );
        const column = @min(self.editor.cursorPosition().column, self.lineMaxColumn(line));
        try self.editor.setCursor(Position.init(line, column));
    }

    fn scrollLines(self: *VimEngine, down: bool, count: usize) !void {
        const steps = @max(count, 1);
        const height = self.editor.textHeight();
        const view_count = self.editor.viewLineCount();
        const max_top = @max(1, view_count -| height +| 1);
        const top = self.editor.topViewLine();
        const new_top = if (down) @min(top +| steps, max_top) else @max(top -| steps, 1);
        if (down) {
            if (self.editor.cursorViewLine() < new_top) try self.setCursorOnViewLine(new_top);
        } else {
            const new_bottom = @min(new_top +| (height -| 1), view_count);
            if (self.editor.cursorViewLine() > new_bottom) try self.setCursorOnViewLine(new_bottom);
        }
        _ = self.editor.setTopViewLine(new_top);
        self.editor.ensureCursorVisible();
    }

    fn takeOptionalCount(self: *VimEngine) ?usize {
        if (!self.count_active) return null;
        return self.takeCount();
    }

    fn undoChanges(self: *VimEngine, count: usize) !void {
        var remaining = @max(count, 1);
        while (remaining > 0) : (remaining -= 1) {
            const version = self.editor.model.getVersionId();
            try self.editor.undo();
            if (self.editor.model.getVersionId() == version) break;
            // Vim puts the cursor at the start of the undone change, which
            // is where redo must put it again.
            self.redo_cursor = self.editor.cursorPosition();
        }
    }

    fn redoChanges(self: *VimEngine, count: usize) !void {
        const version = self.editor.model.getVersionId();
        const target = self.redo_cursor;
        var remaining = @max(count, 1);
        while (remaining > 0) : (remaining -= 1) {
            const before = self.editor.model.getVersionId();
            try self.editor.redo();
            if (self.editor.model.getVersionId() == before) break;
        }
        if (self.editor.model.getVersionId() != version) {
            if (target) |position| try self.editor.setCursor(position);
        }
        self.redo_cursor = null;
    }

    fn historySteps(self: *VimEngine, forward: bool, count: usize) !bool {
        const history = self.history orelse return false;
        var moved = false;
        var remaining = @max(count, 1);
        while (remaining > 0) : (remaining -= 1) {
            const ok = if (forward) try history.goForward() else try history.goBack();
            if (!ok) break;
            moved = true;
        }
        return moved;
    }

    fn handleWindowCommand(self: *VimEngine, char: u21) !bool {
        switch (char) {
            'h' => _ = try self.commands.execute("workbench.action.navigateLeft"),
            'l' => _ = try self.commands.execute("workbench.action.navigateRight"),
            'j' => _ = try self.commands.execute("workbench.action.navigateDown"),
            'k' => _ = try self.commands.execute("workbench.action.navigateUp"),
            'w' => _ = try self.commands.execute("workbench.action.navigateEditorGroups"),
            's' => _ = try self.commands.execute("workbench.action.splitEditorDown"),
            'v' => _ = try self.commands.execute("workbench.action.splitEditorRight"),
            'c', 'q' => try self.window.closeActiveGroup(),
            else => return false,
        }
        return true;
    }

    pub fn visualSelection(self: *const VimEngine) ?VisualSelection {
        return self.visual;
    }

    fn motionCursor(self: *VimEngine) Position {
        return if (self.visual) |v| v.cursor else self.editor.cursorPosition();
    }

    fn startVisual(self: *VimEngine, mode: Mode) !void {
        if (self.mode == mode) return self.leaveVisual();
        const cursor = self.motionCursor();
        if (self.visual) |*v| {
            v.mode = mode;
        } else {
            self.visual = .{ .mode = mode, .anchor = cursor, .cursor = cursor };
        }
        self.mode = mode;
        try self.projectVisual();
    }

    fn finishVisual(self: *VimEngine) void {
        self.last_visual = self.visual;
        self.visual = null;
        self.mode = .normal;
    }

    fn leaveVisual(self: *VimEngine) !void {
        const cursor = self.visual.?.cursor;
        self.finishVisual();
        try self.editor.setCursor(cursor);
        try self.clampNormal();
    }

    fn reselectVisual(self: *VimEngine) !void {
        var saved = self.last_visual orelse return;
        if (self.visual) |current| self.last_visual = current;
        saved.anchor = self.editor.model.validatePosition(saved.anchor);
        saved.cursor = self.editor.model.validatePosition(saved.cursor);
        self.visual = saved;
        self.mode = saved.mode;
        try self.projectVisual();
    }

    fn projectVisual(self: *VimEngine) !void {
        const v = self.visual.?;
        if (v.mode == .visual_block) return self.applyBlockSelections();
        const reverse = v.cursor.isBefore(v.anchor);
        var first = if (reverse) v.cursor else v.anchor;
        var last = if (reverse) v.anchor else v.cursor;
        if (v.mode == .visual_line) {
            first.column = 1;
            last.column = self.lineMaxColumn(last.lineNumber);
        }
        last = try self.afterPosition(last);
        if (reverse) std.mem.swap(Position, &first, &last);
        try self.editor.setSelections(&.{Selection.init(first.lineNumber, first.column, last.lineNumber, last.column)});
    }

    fn visibleColumn(self: *VimEngine, pos: Position) !usize {
        const line = try self.editor.model.getLineContent(pos.lineNumber);
        defer line.deinit();
        return CursorColumns.visibleColumnFromColumn(line.items, pos.column, VIM_TAB_STOP);
    }

    fn positionAtVisibleColumn(self: *VimEngine, row: usize, wanted: usize) !Position {
        const line = try self.editor.model.getLineContent(row);
        defer line.deinit();
        return Position.init(row, CursorColumns.columnFromVisibleColumn(line.items, wanted, VIM_TAB_STOP));
    }

    fn visualLine(self: *VimEngine, target: usize) !void {
        const v = &self.visual.?;
        const row = @min(target, self.editor.model.getLineCount());
        const wanted = v.desired_column orelse try self.visibleColumn(v.cursor);
        v.desired_column = wanted;
        v.cursor = if (v.to_eol) self.lineEndPosition(row, v.mode == .visual_line) else try self.positionAtVisibleColumn(row, wanted);
        try self.projectVisual();
    }

    fn gotoLastInsert(self: *VimEngine) !void {
        const position = self.last_insert_position orelse return;
        try self.editor.setCursor(position);
        try self.enterInsert(false);
    }

    fn visualOperatorRange(self: *VimEngine) Range {
        const v = self.visual.?;
        if (v.mode == .visual_line or v.mode == .visual_block) {
            // A selection ending at column one alone cannot tell whether
            // the empty final line was included. Use both inclusive rows.
            const first = @min(v.anchor.lineNumber, v.cursor.lineNumber);
            const last = @max(v.anchor.lineNumber, v.cursor.lineNumber);
            return self.linewiseRange(first, last - first + 1);
        }
        const s = self.editor.getSelection();
        return Range.fromPositions(s.getStartPosition(), s.getEndPosition());
    }

    fn applyVisualOperator(self: *VimEngine, operator: Operator, levels: usize) !bool {
        const linewise = self.mode != .visual;
        const range = self.visualOperatorRange();
        self.finishVisual();
        if (operator == .indent or operator == .outdent) {
            try self.applyIndent(operator, range, linewise, levels);
            return true;
        }
        if (linewise and operator == .delete) {
            try self.deleteLines(range.startLineNumber, range.endLineNumber - range.startLineNumber + 1);
            return true;
        }
        try self.applyOperator(operator, range, linewise);
        if (linewise and operator == .yank) try self.editor.setCursor(range.startPosition());
        return true;
    }

    const BlockBounds = struct {
        start_line: usize,
        end_line: usize,
        left: usize,
        right: usize,
        reverse: bool,
        fn range(bounds: BlockBounds, engine: *VimEngine, row: usize) !Range {
            const line = try engine.editor.model.getLineContent(row);
            defer line.deinit();
            const first = CursorColumns.columnFromVisibleColumn(line.items, bounds.left, VIM_TAB_STOP);
            const end = if (bounds.right == std.math.maxInt(usize)) line.items.len + 1 else CursorColumns.columnFromVisibleColumn(line.items, bounds.right, VIM_TAB_STOP);
            return Range.init(row, first, row, end);
        }
    };

    fn blockBounds(self: *VimEngine) !BlockBounds {
        const v = self.visual.?;
        const a = try self.visibleColumn(v.anchor);
        const b = try self.visibleColumn(v.cursor);
        const far = if (a > b) v.anchor else v.cursor;
        return .{
            .start_line = @min(v.anchor.lineNumber, v.cursor.lineNumber),
            .end_line = @max(v.anchor.lineNumber, v.cursor.lineNumber),
            .left = @min(a, b),
            .right = if (v.to_eol) std.math.maxInt(usize) else @max(@max(a, b) + 1, try self.visibleColumn(try self.rightPositionOnLine(far, 1))),
            .reverse = b < a,
        };
    }

    fn applyBlockSelections(self: *VimEngine) !void {
        const bounds = try self.blockBounds();
        const selections = try self.allocator.alloc(Selection, bounds.end_line - bounds.start_line + 1);
        defer self.allocator.free(selections);
        for (selections, bounds.start_line..) |*selection, row| {
            const range = try bounds.range(self, row);
            selection.* = if (bounds.reverse) Selection.init(row, range.endColumn, row, range.startColumn) else Selection.init(row, range.startColumn, row, range.endColumn);
        }
        try self.editor.setSelections(selections);
    }

    fn startBlockInsert(self: *VimEngine, append: bool) !bool {
        const bounds = try self.blockBounds();
        self.last_visual = self.visual;
        const selections = try self.allocator.alloc(Selection, bounds.end_line - bounds.start_line + 1);
        defer self.allocator.free(selections);
        var line = bounds.start_line;
        while (line <= bounds.end_line) : (line += 1) {
            const range = try bounds.range(self, line);
            const column = if (append) range.endColumn else range.startColumn;
            selections[line - bounds.start_line] = Selection.init(line, column, line, column);
        }
        try self.rememberLine(bounds.start_line);
        self.editor.beginUndoGroup();
        try self.editor.setSelections(selections);
        self.insert_group = true;
        self.block_insert = true;
        self.counted_insert = .none;
        self.counted_insert_count = 1;
        self.last_insert_position = Position.init(bounds.start_line, selections[0].positionColumn);
        self.mode = .insert;
        self.visual = null;
        self.resetPending();
        return true;
    }

    fn applyBlockOperator(self: *VimEngine, operator: Operator) !bool {
        const bounds = try self.blockBounds();
        self.last_visual = self.visual;
        const start = (try bounds.range(self, bounds.start_line)).startPosition();
        if (operator == .yank) {
            var ranges: std.ArrayList(Range) = .empty;
            defer ranges.deinit(self.allocator);
            // Feedback is optional even if snapshot allocation fails.
            const can_flash = if (ranges.ensureTotalCapacity(self.allocator, bounds.end_line - bounds.start_line + 1)) true else |_| false;
            var register_text: std.ArrayList(u8) = .empty;
            defer register_text.deinit(self.allocator);
            var line = bounds.start_line;
            while (line <= bounds.end_line) : (line += 1) {
                const range = try bounds.range(self, line);
                const text = try self.rangeText(range);
                defer self.allocator.free(text);
                if (can_flash) ranges.appendAssumeCapacity(range);
                if (line != bounds.start_line) try register_text.append(self.allocator, '\n');
                try register_text.appendSlice(self.allocator, text);
            }
            const register = self.selectedRegister();
            try self.writeRegister(register, register_text.items, false);
            if (register != '_') self.editor.flashRanges(ranges.items);
            self.mode = .normal;
            self.visual = null;
            try self.editor.setCursor(start);
            return true;
        }

        var edits: ArrayList(modal_host.ITextEdit) = .empty;
        defer edits.deinit(self.allocator);
        var line = bounds.start_line;
        while (line <= bounds.end_line) : (line += 1) {
            try edits.append(self.allocator, .{
                .range = try bounds.range(self, line),
                .text = "",
            });
        }
        try self.rememberLine(bounds.start_line);
        self.did_change = true;
        self.editor.beginUndoGroup();
        var keep_group = false;
        defer if (!keep_group) self.editor.endUndoGroup();
        try self.editor.setCursor(start);
        try self.editor.applyEdits(edits.items, &[_]Position{start});
        self.mode = .normal;
        self.visual = null;
        if (operator == .change) {
            keep_group = true;
            try self.enterInsert(true);
        }
        return true;
    }

    fn selectVisualObject(self: *VimEngine, around: bool, char: u21, count: usize) !void {
        const v = &self.visual.?;
        if (char == 'p') return self.selectParagraph(around, count);
        const extending = !v.anchor.equals(v.cursor);
        const reverse = v.cursor.isBefore(v.anchor);
        if (char == 's') {
            const target = try self.sentenceTarget(!reverse, count);
            try self.extendSelection(if (reverse) target else try self.leftPosition(target, 1));
            return;
        }
        const word = char == 'w' or char == 'W';
        if (word) {
            var remaining = count;
            if (!extending) {
                const range = try self.wordObject(around, char == 'W');
                if (range.isEmpty()) return;
                v.anchor = range.startPosition();
                v.cursor = try self.leftPosition(range.endPosition(), 1);
                remaining -= 1;
            }
            while (remaining > 0) : (remaining -= 1) {
                const before = v.cursor;
                const range = try self.wordObject(around, char == 'W');
                if (reverse) {
                    if (v.cursor.equals(range.startPosition())) v.cursor = try self.leftPosition(v.cursor, 1);
                    v.cursor = (try self.wordObject(around, char == 'W')).startPosition();
                } else {
                    if ((try self.afterPosition(v.cursor)).equals(range.endPosition())) v.cursor = try self.afterPosition(v.cursor);
                    const next = try self.wordObject(around, char == 'W');
                    if (next.isEmpty()) break;
                    v.cursor = try self.leftPosition(next.endPosition(), 1);
                }
                if (v.cursor.equals(before)) break;
            }
            return self.extendSelection(v.cursor);
        }
        const range = try self.textObjectRange(around, char) orelse return;
        if (range.isEmpty()) return;
        v.anchor = range.startPosition();
        v.cursor = try self.leftPosition(range.endPosition(), 1);
        v.desired_column = null;
        v.to_eol = false;
        self.mode = .visual;
        v.mode = self.mode;
        try self.projectVisual();
    }

    // current_par treats a run of blank lines as an inner paragraph.
    // Around includes adjacent blank lines, preferring the following run.
    fn selectParagraph(self: *VimEngine, around: bool, count: usize) !void {
        const v = &self.visual.?;
        const last = self.editor.model.getLineCount();
        var first = v.cursor.lineNumber;
        const blank = try self.isBlankLine(first);
        while (first > 1 and try self.isBlankLine(first - 1) == blank) first -= 1;
        var end = first;
        while (end < last and try self.isBlankLine(end + 1) == blank) end += 1;
        var runs = if (around) count * 2 - 1 else count - 1;
        while (runs > 0 and end < last) : (runs -= 1) {
            end += 1;
            const next_blank = try self.isBlankLine(end);
            while (end < last and try self.isBlankLine(end + 1) == next_blank) end += 1;
        }
        if (around and !blank and !try self.isBlankLine(end)) {
            while (first > 1 and try self.isBlankLine(first - 1)) first -= 1;
        }
        if (v.anchor.lineNumber != first) v.anchor = Position.init(first, 1);
        v.mode = .visual_line;
        self.mode = .visual_line;
        try self.extendSelection(Position.init(end, 1));
    }

    fn applyTextObject(self: *VimEngine, around: bool, char: u21) !void {
        const operator = self.operator;
        _ = self.takeOperatorCount();
        const range = try self.textObjectRange(around, char) orelse return;
        try self.applyOperator(operator, range, false);
    }

    fn textObjectRange(self: *VimEngine, around: bool, char: u21) !?Range {
        return switch (char) {
            'w' => try self.wordObject(around, false),
            'W' => try self.wordObject(around, true),
            'b', '(', ')' => try self.bracketObject(around, "(", ")"),
            '[', ']' => try self.bracketObject(around, "[", "]"),
            '{', '}' => try self.bracketObject(around, "{", "}"),
            '<', '>' => try self.bracketObject(around, "<", ">"),
            '"', '\'', '`' => try self.quoteObject(around, @intCast(char)),
            else => null,
        };
    }

    fn bracketObject(self: *VimEngine, around: bool, open_text: []const u8, close_text: []const u8) !?Range {
        const cursor = self.motionCursor();
        var pair = try bracket_text_objects.ofType(self.editor.model, cursor, open_text, close_text) orelse return null;
        if (self.visual) |v| {
            const current = Range.fromPositions(v.anchor, v.cursor);
            while (true) {
                const range = if (around) pair.around() else pair.inside();
                if (range.startPosition().isBefore(current.startPosition()) or (try self.afterPosition(current.endPosition())).isBefore(range.endPosition())) break;
                const open = pair.open.startPosition();
                const outside = try self.leftPosition(open, 1);
                if (open.equals(outside)) break;
                const outer = try bracket_text_objects.ofType(self.editor.model, outside, open_text, close_text) orelse break;
                if (!outer.open.startPosition().isBefore(open)) break;
                pair = outer;
            }
        }
        return if (around) pair.around() else pair.inside();
    }

    fn quoteObject(self: *VimEngine, around: bool, quote: u8) !?Range {
        const cursor = self.motionCursor();
        var line = try self.editor.model.getLineContent(cursor.lineNumber);
        defer line.deinit();
        if (line.items.len == 0) return null;
        const position = @min(cursor.column - 1, line.items.len -| 1);
        var opening: ?usize = null;
        for (line.items, 0..) |ch, index| {
            if (ch != quote or isEscaped(line.items, index)) continue;
            const open = opening orelse {
                opening = index;
                continue;
            };
            opening = null;
            if (index < position) continue;
            var start = if (around) open else open + 1;
            var end = if (around) index + 1 else index;
            if (around) {
                while (end < line.items.len and std.ascii.isWhitespace(line.items[end])) end += 1;
                if (end == index + 1) {
                    while (start > 0 and std.ascii.isWhitespace(line.items[start - 1])) start -= 1;
                }
            }
            return Range.init(cursor.lineNumber, start + 1, cursor.lineNumber, end + 1);
        }
        return null;
    }

    fn isEscaped(line: []const u8, index: usize) bool {
        var backslashes: usize = 0;
        var i = index;
        while (i > 0 and line[i - 1] == '\\') : (i -= 1) backslashes += 1;
        return backslashes % 2 == 1;
    }

    fn wordObject(self: *VimEngine, around: bool, big: bool) !Range {
        const cursor = self.motionCursor();
        const line = try self.editor.model.getLineContent(cursor.lineNumber);
        defer line.deinit();
        if (cursor.column > line.items.len) return Range.fromPositions(cursor, try self.afterPosition(cursor));
        const word: *const fn (u8) u8 = if (big) wordClassBig else wordClass;
        const cls = word(line.items[cursor.column - 1]);
        var start = cursor.column - 1;
        var end = start + 1;
        while (start > 0 and word(line.items[start - 1]) == cls) start -= 1;
        while (end < line.items.len and word(line.items[end]) == cls) end += 1;
        if (around and end < line.items.len) {
            const next = word(line.items[end]);
            if (cls == 0 or next == 0) {
                while (end < line.items.len and word(line.items[end]) == next) end += 1;
            }
        } else if (around and cls != 0) {
            while (start > 0 and word(line.items[start - 1]) == 0) start -= 1;
        }
        return Range.init(cursor.lineNumber, start + 1, cursor.lineNumber, end + 1);
    }

    fn put(self: *VimEngine, before: bool, count: usize) !void {
        const register = (try self.readRegister(self.pending_register orelse 0)) orelse return;
        defer self.allocator.free(register.text);
        self.did_change = true;
        self.pending_register = null;
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(self.allocator);
        var i: usize = 0;
        while (i < count) : (i += 1) try text.appendSlice(self.allocator, register.text);

        const cursor = self.editor.cursorPosition();
        try self.rememberLine(cursor.lineNumber);
        if (register.linewise) {
            const line = if (before) cursor.lineNumber else cursor.lineNumber + 1;
            const position = if (line > self.editor.model.getLineCount()) blk: {
                // At EOF the new separator belongs before the pasted block.
                const eol_len: usize = if (std.mem.endsWith(u8, text.items, "\r\n")) 2 else 1;
                std.mem.rotate(u8, text.items, text.items.len - eol_len);
                break :blk self.lineEndPosition(cursor.lineNumber, false);
            } else Position.init(line, 1);
            try self.editor.setCursor(position);
            self.editor.beginUndoGroup();
            defer self.editor.endUndoGroup();
            try self.editor.applyEdits(&[_]modal_host.ITextEdit{.{ .range = Range.fromPositions(position, position), .text = text.items }}, &[_]Position{Position.init(line, 1)});
            // Vim leaves the cursor on the first non-blank of the first
            // pasted line.
            try self.editor.setCursor(self.firstNonBlank(@min(line, self.editor.model.getLineCount())));
        } else {
            const position = if (before) cursor else try self.rightPosition(cursor, 1);
            try self.editor.setCursor(position);
            self.editor.beginUndoGroup();
            defer self.editor.endUndoGroup();
            try self.editor.applyEdits(&[_]modal_host.ITextEdit{.{ .range = Range.fromPositions(position, position), .text = text.items }}, &[_]Position{position});
            // Vim leaves the cursor on the last character of the pasted text.
            if (text.items.len > 0) {
                const end_offset = self.editor.model.getOffsetAt(position) + text.items.len - 1;
                try self.editor.setCursor(self.editor.model.getPositionAt(end_offset));
                try self.clampNormal();
            }
        }
    }

    fn joinLines(self: *VimEngine, count: usize, separator: []const u8) !void {
        self.did_change = true;
        const cursor = self.editor.cursorPosition();
        try self.rememberLine(cursor.lineNumber);
        const line_count = self.editor.model.getLineCount();
        if (cursor.lineNumber >= line_count) return;
        // [count] is the number of lines to join, with a minimum of two.
        const join_lines = @min(@max(count, 2), line_count - cursor.lineNumber + 1);
        const boundaries = join_lines - 1;
        self.editor.beginUndoGroup();
        defer self.editor.endUndoGroup();
        for (0..boundaries) |_| {
            const start = Position.init(cursor.lineNumber, self.editor.model.getLineMaxColumn(cursor.lineNumber));
            const end = Position.init(cursor.lineNumber + 1, 1);
            try self.editor.applyEdits(
                &[_]modal_host.ITextEdit{.{ .range = Range.fromPositions(start, end), .text = separator }},
                &[_]Position{start},
            );
        }
        // The join point is the end of the first line; when the second line is
        // empty that is the last character, not the position after it.
        try self.clampNormal();
    }

    fn toggleCase(self: *VimEngine, count: usize) !void {
        const cursor = self.editor.cursorPosition();
        const end = try self.rightPositionOnLine(cursor, count);
        if (cursor.equals(end)) return;
        self.did_change = true;
        try self.rememberLine(cursor.lineNumber);
        const range = Range.fromPositions(cursor, end);
        const text = try self.rangeText(range);
        defer self.allocator.free(text);
        toggleAsciiCase(text);
        self.editor.beginUndoGroup();
        defer self.editor.endUndoGroup();
        try self.editor.applyEdits(&[_]modal_host.ITextEdit{.{ .range = range, .text = text }}, &[_]Position{cursor});
        // Vim advances over the toggled characters and stops on the last
        // character when the count reaches the end of the line.
        var next = end;
        const last = self.lineEndPosition(cursor.lineNumber, true);
        if (next.lineNumber == cursor.lineNumber and next.column > last.column) next = last;
        try self.editor.setCursor(next);
    }

    fn toggleVisualCase(self: *VimEngine) !bool {
        // Use the projected ranges so a block only changes selected columns.
        const selections = try self.editor.getSelections(self.allocator);
        defer self.allocator.free(selections);
        const first = selections[0].getStartPosition();
        var edits: std.ArrayList(modal_host.ITextEdit) = .empty;
        defer {
            for (edits.items) |edit| self.allocator.free(edit.text);
            edits.deinit(self.allocator);
        }
        try edits.ensureTotalCapacity(self.allocator, selections.len);
        for (selections) |selection| {
            const range = Range.fromPositions(selection.getStartPosition(), selection.getEndPosition());
            if (range.isEmpty()) continue;
            const text = try self.rangeText(range);
            toggleAsciiCase(text);
            edits.appendAssumeCapacity(.{ .range = range, .text = text });
        }
        try self.applyVisualEdits(edits.items, first);
        return true;
    }

    fn replaceChars(self: *VimEngine, char: u21, count: usize) !void {
        self.did_change = true;
        const cursor = self.editor.cursorPosition();
        const end = try self.rightPosition(cursor, count);
        if (cursor.equals(end)) return;
        try self.rememberLine(cursor.lineNumber);
        var buffer: [4]u8 = undefined;
        const len = std.unicode.utf8Encode(char, &buffer) catch return;
        var replacement: std.ArrayList(u8) = .empty;
        defer replacement.deinit(self.allocator);
        var remaining = count;
        while (remaining > 0) : (remaining -= 1) try replacement.appendSlice(self.allocator, buffer[0..len]);
        self.editor.beginUndoGroup();
        defer self.editor.endUndoGroup();
        try self.editor.applyEdits(
            &[_]modal_host.ITextEdit{.{ .range = Range.fromPositions(cursor, end), .text = replacement.items }},
            &[_]Position{cursor},
        );
    }

    fn findCharPosition(self: *VimEngine, char: u21, forward: bool, till: bool, count: usize) !?Position {
        const cursor = self.motionCursor();
        var line = try self.editor.model.getLineContent(cursor.lineNumber);
        defer line.deinit();
        // Search strictly beyond the current character. An exclusive
        // backward bound also handles the first column and empty lines.
        var bytes: [4]u8 = undefined;
        const len = std.unicode.utf8Encode(char, &bytes) catch return null;
        const needle = bytes[0..len];
        var index = @min(cursor.column - 1, line.items.len);
        for (0..count) |_| {
            if (forward) {
                if (index >= line.items.len) return null;
                index = std.mem.findPos(u8, line.items, index + 1, needle) orelse return null;
            } else {
                index = std.mem.findLast(u8, line.items[0..index], needle) orelse return null;
            }
        }
        const column = if (!till) index + 1 else if (forward)
            try self.prevColumn(cursor.lineNumber, index + 1)
        else
            index + len + 1;
        return Position.init(cursor.lineNumber, column);
    }

    fn findChar(self: *VimEngine, char: u21, forward: bool, till: bool, count: usize) !void {
        if (try self.findCharPosition(char, forward, till, count)) |position| {
            if (self.visual != null) {
                try self.extendSelection(position);
            } else {
                try self.editor.setCursor(position);
            }
        }
    }

    fn deleteWordBefore(self: *VimEngine) !void {
        const cursor = self.editor.cursorPosition();
        const start = try self.wordPosition(cursor, 1, false, .back);
        try self.applyOperator(.delete, Range.fromPositions(start, cursor), false);
    }

    fn deleteToLineStart(self: *VimEngine) !void {
        const cursor = self.editor.cursorPosition();
        try self.applyOperator(.delete, Range.fromPositions(Position.init(cursor.lineNumber, 1), cursor), false);
    }

    fn insertRegister(self: *VimEngine, text: []const u8) !void {
        if (text.len == 0) return;
        self.did_change = true;
        const name = text[0];
        const register = (try self.readRegister(name)) orelse return;
        defer self.allocator.free(register.text);
        try self.editor.insertText(register.text);
    }

    fn insertRegisterAt(self: *VimEngine, char: u21) !void {
        if (char > 0xff) return;
        self.did_change = true;
        const register = (try self.readRegister(@intCast(char))) orelse return;
        defer self.allocator.free(register.text);
        try self.editor.insertText(register.text);
    }

    fn selectedRegister(self: *VimEngine) u8 {
        const register = self.pending_register orelse 0;
        self.pending_register = null;
        return register;
    }

    /// Stores a register value. A system register also writes the text to the
    /// host clipboard; linewise text already carries its trailing line break,
    /// matching what `p` inserts.
    fn writeRegister(self: *VimEngine, name: u8, text: []const u8, linewise: bool) !void {
        if (isSystemRegister(name)) {
            if (self.clipboard) |service| try service.writeText(text);
        }
        try self.registers.set(name, text, linewise);
    }

    /// Reads a register as an owned copy. System registers read the clipboard
    /// so external copies are visible to `p`; an unsupported read falls back
    /// to the last value written through the register.
    fn readRegister(self: *VimEngine, name: u8) !?Register {
        if (isSystemRegister(name)) {
            if (self.clipboard) |service| {
                if (service.readText(self.allocator)) |contents| {
                    return .{ .text = contents, .linewise = hasTrailingLineEnding(contents) };
                } else |_| {}
            }
        }
        const register = self.registers.get(name) orelse return null;
        return .{ .text = try self.allocator.dupe(u8, register.text), .linewise = register.linewise };
    }

    fn rangeText(self: *VimEngine, range: Range) ![]u8 {
        var value = try self.editor.model.getValueInRange(range, .LF);
        defer value.deinit();
        return self.allocator.dupe(u8, value.items);
    }

    fn moveLeft(self: *VimEngine, count: usize, select: bool) !void {
        const cursor = self.editor.cursorPosition();
        const target = try self.leftPosition(cursor, count);
        if (select) {
            try self.extendSelection(target);
        } else {
            try self.editor.setCursor(target);
        }
    }

    fn moveRight(self: *VimEngine, count: usize, select: bool) !void {
        const cursor = self.editor.cursorPosition();
        const target = try self.rightPosition(cursor, count);
        if (select) {
            try self.extendSelection(target);
        } else {
            try self.editor.setCursor(target);
        }
    }

    fn moveLeftOnLine(self: *VimEngine, count: usize, select: bool) !void {
        const cursor = self.motionCursor();
        const target = try self.leftPositionOnLine(cursor, count);
        if (select) try self.extendSelection(target) else try self.editor.setCursor(target);
    }

    fn moveRightOnLine(self: *VimEngine, count: usize, select: bool) !void {
        const cursor = self.motionCursor();
        const target = try self.rightPositionOnLine(cursor, count);
        if (select) return self.extendSelection(target);
        const last = self.lineEndPosition(cursor.lineNumber, true);
        if (cursor.column >= last.column) {
            self.motion_failed = true;
            return;
        }
        try self.editor.setCursor(if (target.column > last.column) last else target);
    }

    fn leftPositionOnLine(self: *VimEngine, position: Position, count: usize) !Position {
        var column = position.column;
        var remaining = count;
        while (remaining > 0 and column > 1) : (remaining -= 1) {
            column = try self.prevColumn(position.lineNumber, column);
        }
        return Position.init(position.lineNumber, column);
    }

    fn rightPositionOnLine(self: *VimEngine, position: Position, count: usize) !Position {
        var column = position.column;
        var remaining = count;
        while (remaining > 0) : (remaining -= 1) {
            if (column >= self.lineMaxColumn(position.lineNumber)) break;
            const next = try self.nextColumn(position.lineNumber, column);
            if (next == column) break;
            column = next;
        }
        return Position.init(position.lineNumber, column);
    }

    fn extendSelection(self: *VimEngine, target: Position) !void {
        const v = &self.visual.?;
        v.cursor = target;
        v.desired_column = null;
        v.to_eol = false;
        try self.projectVisual();
    }

    fn moveWord(self: *VimEngine, char: u21, count: usize, select: bool) !void {
        const target = try self.wordPosition(self.motionCursor(), count, char == 'W', .start);
        if (select) try self.extendSelection(target) else try self.editor.setCursor(target);
    }

    fn moveWordBack(self: *VimEngine, char: u21, count: usize, select: bool) !void {
        const target = try self.wordPosition(self.motionCursor(), count, char == 'B', .back);
        if (select) try self.extendSelection(target) else try self.editor.setCursor(target);
    }

    fn moveWordEnd(self: *VimEngine, char: u21, count: usize, select: bool) !void {
        const target = try self.wordPosition(self.motionCursor(), count, char == 'E', .end);
        if (select) try self.extendSelection(target) else try self.editor.setCursor(target);
    }

    const WordDirection = enum { start, back, end };

    fn wordPosition(self: *VimEngine, start: Position, count: usize, big: bool, direction: WordDirection) !Position {
        var value = try TextReader.init(self.editor.model);
        defer value.deinit();
        const classifier: *const fn (u8) u8 = if (big) wordClassBig else wordClass;
        var offset = self.editor.model.getOffsetAt(start);
        if (value.len == 0) return start;
        offset = @min(offset, value.len);
        var remaining = @max(count, 1);
        while (remaining > 0) : (remaining -= 1) {
            switch (direction) {
                .start => {
                    if (offset >= value.len) break;
                    if (classifier((try value.byteAt(offset))) != 0) {
                        const cls = classifier((try value.byteAt(offset)));
                        while (offset < value.len and classifier((try value.byteAt(offset))) == cls) offset += 1;
                    }
                    while (offset < value.len and classifier((try value.byteAt(offset))) == 0) offset += 1;
                },
                .back => {
                    if (offset > 0) offset -= 1;
                    while (offset > 0 and classifier((try value.byteAt(offset))) == 0) offset -= 1;
                    const cls = classifier((try value.byteAt(offset)));
                    while (offset > 0 and classifier((try value.byteAt(offset - 1))) == cls) offset -= 1;
                },
                .end => {
                    if (offset < value.len) offset += 1;
                    while (offset < value.len and classifier((try value.byteAt(offset))) == 0) offset += 1;
                    if (offset >= value.len) break;
                    const cls = classifier((try value.byteAt(offset)));
                    while (offset + 1 < value.len and classifier((try value.byteAt(offset + 1))) == cls) offset += 1;
                },
            }
        }
        return self.editor.model.getPositionAt(@min(offset, value.len));
    }

    fn leftPosition(self: *VimEngine, position: Position, count: usize) !Position {
        var line_number = position.lineNumber;
        var column = position.column;
        var remaining = count;
        while (remaining > 0) : (remaining -= 1) {
            if (column > 1) {
                column = try self.prevColumn(line_number, column);
            } else if (line_number > 1) {
                line_number -= 1;
                column = self.lineMaxColumn(line_number);
            } else break;
        }
        return Position.init(line_number, column);
    }

    fn rightPosition(self: *VimEngine, position: Position, count: usize) !Position {
        var line_number = position.lineNumber;
        var column = position.column;
        var remaining = count;
        while (remaining > 0) : (remaining -= 1) {
            if (column < self.lineMaxColumn(line_number)) {
                column = try self.nextColumn(line_number, column);
            } else if (line_number < self.editor.model.getLineCount()) {
                line_number += 1;
                column = 1;
            } else break;
        }
        return Position.init(line_number, column);
    }

    fn afterPosition(self: *VimEngine, position: Position) !Position {
        return self.rightPosition(position, 1);
    }

    fn prevColumn(self: *VimEngine, line_number: usize, column: usize) !usize {
        const line = try self.editor.model.getLineContent(line_number);
        defer line.deinit();
        var last: usize = 1;
        var index: usize = 0;
        while (index < line.items.len and index + 1 < column) {
            last = index + 1;
            index += std.unicode.utf8ByteSequenceLength(line.items[index]) catch 1;
        }
        return last;
    }

    fn nextColumn(self: *VimEngine, line_number: usize, column: usize) !usize {
        const line = try self.editor.model.getLineContent(line_number);
        defer line.deinit();
        if (column > line.items.len) return column;
        const len = std.unicode.utf8ByteSequenceLength(line.items[column - 1]) catch 1;
        return @min(column + len, line.items.len + 1);
    }

    fn lineMaxColumn(self: *VimEngine, line_number: usize) usize {
        return self.editor.model.getLineMaxColumn(@min(@max(line_number, 1), self.editor.model.getLineCount()));
    }

    fn lineEndPosition(self: *VimEngine, line_number: usize, normal: bool) Position {
        const line = self.editor.model.getLineContent(line_number) catch return Position.init(line_number, 1);
        defer line.deinit();
        if (line.items.len == 0) return Position.init(line_number, 1);
        if (!normal) return Position.init(line_number, line.items.len + 1);
        var last: usize = 1;
        var index: usize = 0;
        while (index < line.items.len) {
            last = index + 1;
            index += std.unicode.utf8ByteSequenceLength(line.items[index]) catch 1;
        }
        return Position.init(line_number, last);
    }

    fn firstNonBlank(self: *VimEngine, line_number: usize) Position {
        return Position.init(line_number, self.editor.model.getLineFirstNonWhitespaceColumn(line_number) catch 1);
    }

    /// Vim `j`/`k` and the `<Down>`/`<Up>` keys move one logical line.
    /// VSCodeVim's `MoveUp`/`MoveDown` return the current position when the
    /// line cannot change and clamp a count to the lines that are left, which
    /// keeps `vimState.desiredColumn` untouched. The editor's
    /// `moveLogicalLine` instead clamps to the first/last column and resets
    /// `leftoverVisibleColumns` there, losing the remembered column after `k`
    /// on the first line and pulling the caret to the line end after `j` on
    /// the last one.
    fn moveLogicalLine(self: *VimEngine, down: bool, select: bool, count: usize) !void {
        const line_number = self.motionCursor().lineNumber;
        const line_count = self.editor.model.getLineCount();
        if (select) {
            const row = if (down) @min(line_number +| count, line_count) else @max(1, line_number -| count);
            if (row == line_number) {
                self.motion_failed = true;
                return;
            }
            return self.visualLine(row);
        }
        if (down) {
            if (line_number >= line_count) {
                self.motion_failed = true;
                return;
            }
            try self.editor.moveLogicalLine(true, select, @min(count, line_count - line_number));
        } else {
            if (line_number <= 1) {
                self.motion_failed = true;
                return;
            }
            try self.editor.moveLogicalLine(false, select, @min(count, line_number - 1));
        }
    }

    fn clampNormal(self: *VimEngine) !void {
        try self.editor.clampNormal();
    }

    /// External actions (pointer click, tab switch) invalidate a pending
    /// operator/count and end visual mode without touching the selection the
    /// editor is about to apply.
    pub fn resetInteractionState(self: *VimEngine) void {
        self.cancelCommandLine();
        self.resetPending();
        if (self.mode == .search_forward or self.mode == .search_backward) {
            self.search_origin = null;
            self.search_count = 1;
            self.search_buffer.clearRetainingCapacity();
        }
        if (self.visual != null) {
            self.mode = .normal;
            self.visual = null;
        }
    }

    fn resetPending(self: *VimEngine) void {
        self.count = 0;
        self.count_active = false;
        self.operator = .none;
        self.operator_count = null;
        self.pending_register = null;
        self.pending_register_name = false;
        self.pending_text_object = null;
        self.pending_visual_text_object = null;
        self.pending_g = false;
        self.pending_z = false;
        self.pending_window = false;
        self.pending_find = null;
        self.pending_replace = false;
        self.pending_macro_record = false;
        self.pending_macro_play = false;
    }

    fn takeCount(self: *VimEngine) usize {
        const count = if (self.count_active) @max(self.count, 1) else 1;
        self.count = 0;
        self.count_active = false;
        return count;
    }
};

/// Byte bounds of a Normal-mode Ctrl-A/Ctrl-X target. The sign belongs
/// to decimal numbers only. A base prefix belongs to the replacement.
const VimNumber = struct {
    start: usize,
    digits: usize,
    end: usize,
    base: u8,

    fn find(line: []const u8, cursor: usize) ?VimNumber {
        if (cursor >= line.len) return null;
        // Check for a prefix to the left before scanning for a decimal
        // digit. The cursor can be on the prefix or a hexadecimal letter.
        var start = cursor;
        while (start > 0 and std.ascii.isHex(line[start])) start -= 1;
        if (start > 0 and line[start - 1] == '0' and std.ascii.toLower(line[start]) == 'x' and
            start + 1 < line.len and std.ascii.isHex(line[start + 1]))
        {
            start -= 1;
        } else {
            start = cursor;
            while (start > 0 and std.ascii.isDigit(line[start])) start -= 1;
            if (start > 0 and line[start - 1] == '0' and std.ascii.toLower(line[start]) == 'b' and
                start + 1 < line.len and isBinary(line[start + 1]))
            {
                start -= 1;
            } else {
                start = cursor;
                while (start < line.len and !std.ascii.isDigit(line[start])) start += 1;
                if (start == line.len) return null;
                while (start > 0 and std.ascii.isDigit(line[start - 1])) start -= 1;
            }
        }
        var base: u8 = 10;
        if (line[start] == '0' and start + 2 < line.len) {
            const prefix = std.ascii.toLower(line[start + 1]);
            if (prefix == 'x' and std.ascii.isHex(line[start + 2])) base = 16;
            if (prefix == 'b' and isBinary(line[start + 2])) base = 2;
        }
        const digits = if (base == 10) start else start + 2;
        if (base == 10 and start > 0 and line[start - 1] == '-') start -= 1;
        var end = digits;
        while (end < line.len) : (end += 1) {
            const valid = switch (base) {
                2 => isBinary(line[end]),
                16 => std.ascii.isHex(line[end]),
                else => std.ascii.isDigit(line[end]),
            };
            if (!valid) break;
        }
        return .{ .start = start, .digits = digits, .end = end, .base = base };
    }

    fn isBinary(byte: u8) bool {
        return byte == '0' or byte == '1';
    }

    fn shift(self: VimNumber, allocator: Allocator, line: []const u8, decrement: bool, count: u64) ![]u8 {
        const digits = line[self.digits..self.end];
        var negative = line[self.start] == '-';
        // Neovim clamps oversized input before doing any arithmetic.
        // Valid operands wrap at 64 bits, with a sign flip for decimal.
        const parsed = std.fmt.parseInt(u64, digits, self.base);
        const value: u64 = if (parsed) |old| blk: {
            const subtract = decrement != negative;
            const next = if (subtract) old -% count else old +% count;
            if (self.base == 10 and (if (subtract) next > old else next < old)) {
                negative = !negative;
                break :blk if (subtract) 0 -% next else ~next;
            }
            break :blk next;
        } else |err| switch (err) {
            error.Overflow => std.math.maxInt(u64),
            else => return err,
        };
        if (value == 0) negative = false;

        // The last alphabetic character, including the x in 0x, decides
        // whether hexadecimal digits are printed in upper or lower case.
        const prefix = if (self.base != 10) line[self.start..self.digits] else if (negative) "-" else "";
        var uppercase = false;
        if (self.base == 16) {
            for (line[self.start..self.end]) |ch| {
                if (std.ascii.isAlphabetic(ch)) uppercase = std.ascii.isUpper(ch);
            }
        }
        var buf: [64]u8 = undefined;
        const formatted = switch (self.base) {
            2 => try std.fmt.bufPrint(&buf, "{b}", .{value}),
            10 => try std.fmt.bufPrint(&buf, "{d}", .{value}),
            16 => if (uppercase) try std.fmt.bufPrint(&buf, "{X}", .{value}) else try std.fmt.bufPrint(&buf, "{x}", .{value}),
            else => unreachable,
        };
        const width = if (self.base != 10 or digits[0] == '0') @max(digits.len, formatted.len) else formatted.len;
        const result = try allocator.alloc(u8, prefix.len + width);
        @memcpy(result[0..prefix.len], prefix);
        @memset(result[prefix.len..][0 .. width - formatted.len], '0');
        @memcpy(result[result.len - formatted.len ..], formatted);
        return result;
    }
};

fn indentInfo(line: []const u8) IndentInfo {
    var width: usize = 0;
    var index: usize = 0;
    while (index < line.len) : (index += 1) {
        if (line[index] == '\t') {
            width = (width / VIM_TAB_STOP + 1) * VIM_TAB_STOP;
        } else if (line[index] == ' ') {
            width += 1;
        } else break;
    }
    return .{ .width = width, .prefix_len = index };
}

fn toggleAsciiCase(bytes: []u8) void {
    for (bytes) |*byte| {
        if (std.ascii.isLower(byte.*)) {
            byte.* = std.ascii.toUpper(byte.*);
        } else if (std.ascii.isUpper(byte.*)) {
            byte.* = std.ascii.toLower(byte.*);
        }
    }
}

/// Vim accepts any unambiguous prefix of `:nohlsearch`; `noh` is the
/// shortest form users type, while `:nohl`, `:nohlse` and the full name are
/// equally valid.
fn isNohlsearchCommand(command: []const u8) bool {
    const name = "nohlsearch";
    return command.len >= "noh".len and
        command.len <= name.len and
        std.mem.startsWith(u8, name, command);
}

fn oppositeBracketPosition(pair: [2]Range, position: Position) Position {
    return if (pair[0].containsPosition(&position)) pair[1].startPosition() else pair[0].startPosition();
}

fn wordClass(byte: u8) u8 {
    if (byte == ' ' or byte == '\t' or byte == '\n' or byte == '\r') return 0;
    if (std.ascii.isAlphanumeric(byte) or byte == '_' or byte >= 128) return 1;
    return 2;
}

fn wordClassBig(byte: u8) u8 {
    if (byte == ' ' or byte == '\t' or byte == '\n' or byte == '\r') return 0;
    return 1;
}

fn isWordByte(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '_' or byte == '/' or byte == '.' or byte == '-';
}

fn findForward(haystack: []const u8, start: usize, needle: []const u8, ignore_case: bool) ?usize {
    if (needle.len == 0 or start >= haystack.len) return null;
    if (!ignore_case) return std.mem.indexOfPos(u8, haystack, start, needle);
    var index = start;
    while (index + needle.len <= haystack.len) : (index += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[index .. index + needle.len], needle)) return index;
    }
    return null;
}

fn findBackward(haystack: []const u8, start: usize, needle: []const u8, ignore_case: bool) ?usize {
    if (needle.len == 0 or haystack.len < needle.len or start == 0) return null;
    var index = @min(start, haystack.len - needle.len + 1);
    while (index > 0) {
        index -= 1;
        const candidate = haystack[index .. index + needle.len];
        if (if (ignore_case) std.ascii.eqlIgnoreCase(candidate, needle) else std.mem.eql(u8, candidate, needle)) return index;
    }
    return null;
}
