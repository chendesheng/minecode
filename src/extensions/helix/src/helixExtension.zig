// Built-in Helix extension adapter.
//
// This is the only layer that knows both the Helix engine and the built-in
// extension API. The workbench core never imports it; the product composition
// root registers the descriptor.
// Empty groups use workbench chords and the shared non-text prompt. Only
// editor-backed input creates an engine and updates its mode and cursor.
// Helix's doc_selection_highlights paints the block even when a prompt
// owns the terminal caret. Use the editor's cell cursor for that interval.
const preview = @import("../../modal/src/preview.zig");
const std = @import("std");
const Allocator = std.mem.Allocator;
const extension_api = @import("../../../vs/workbench/api/common/extensionApi.zig");
const modal_adapter = @import("../../../vs/workbench/api/browser/modalHostAdapter.zig");
const keymap = @import("../../../vs/editor/contrib/modal/common/keymap.zig");
const helix_engine = @import("../../../vs/editor/contrib/helix/browser/helixEngine.zig");
const helix_info = @import("helixInfo.zig");
const helix_pickers = @import("helixPickers.zig");
const HelixEngine = helix_engine.HelixEngine;
const Registers = helix_engine.Registers;
const TextModel = @import("../../../vs/editor/common/model/textModel.zig").TextModel;
const IExtensionContext = extension_api.IExtensionContext;
const ITextEditor = extension_api.ITextEditor;

const EngineEntry = struct {
    allocator: Allocator,
    state: *HelixExtensionState,
    model: *TextModel,
    engine: *HelixEngine,
    dispose_listener: usize = 0,
    active_calls: usize = 0,
    disposed: bool = false,

    fn onModelWillDispose(_: void, self: *EngineEntry) !void {
        self.state.evictEngine(self.model, false);
    }

    fn release(self: *EngineEntry) void {
        self.active_calls -= 1;
        if (self.active_calls == 0 and self.disposed) {
            const allocator = self.allocator;
            self.engine.deinit();
            allocator.destroy(self);
        }
    }
};

// Helix `runtime/themes/gruvbox.toml` (inherited by `gruvbox_dark_hard`):
// `ui.cursor.primary.select` is fg bg1 (#3c3836) on bg orange1 (#fe8019);
// `ui.cursor.select` is fg bg1 on bg orange0 (#d65d0e).
const select_cursor_colors = extension_api.TextEditorCursorColors{
    .primary = .{ .foreground = .{ 0x3c, 0x38, 0x36 }, .background = .{ 0xfe, 0x80, 0x19 } },
    .secondary = .{ .foreground = .{ 0x3c, 0x38, 0x36 }, .background = .{ 0xd6, 0x5d, 0x0e } },
};

// The same theme's ui.cursor.primary.normal and ui.cursor.normal.
const normal_cursor_colors = extension_api.TextEditorCursorColors{
    .primary = .{ .foreground = .{ 0x3c, 0x38, 0x36 }, .background = .{ 0xbd, 0xae, 0x93 } },
    .secondary = .{ .foreground = .{ 0x3c, 0x38, 0x36 }, .background = .{ 0x92, 0x83, 0x74 } },
};

const HelixExtensionState = struct {
    allocator: Allocator,
    context: IExtensionContext,
    status: ?extension_api.IStatusEntry = null,
    preview_commands: ?preview.Preview = null,
    pickers: ?helix_pickers.HelixPickers = null,
    pending: ?extension_api.IStatusEntry = null,
    info: ?struct { menu: helix_info.Menu, overlay: extension_api.IDisposable } = null,
    chord_listener: ?usize = null,
    prompt_engine: ?*HelixEngine = null,
    last_engine: ?*HelixEngine = null,
    engines: std.AutoHashMap(*const anyopaque, *EngineEntry),
    registers: Registers,
    active: bool = false,
    mode_key: ?extension_api.IContextKey = null,

    fn init(allocator: Allocator) HelixExtensionState {
        return .{
            .allocator = allocator,
            .context = undefined,
            .engines = std.AutoHashMap(*const anyopaque, *EngineEntry).init(allocator),
            .registers = Registers.init(allocator),
        };
    }

    fn evictEngine(self: *HelixExtensionState, model: *TextModel, unlisten: bool) void {
        const key: *const anyopaque = @ptrCast(model);
        const removed = self.engines.fetchRemove(key) orelse return;
        const entry = removed.value;
        if (unlisten) entry.model.unlistenWillDispose(entry.dispose_listener);
        if (self.prompt_engine == entry.engine) {
            entry.engine.finishPrompt();
            self.prompt_engine = null;
        }
        if (self.last_engine == entry.engine) self.last_engine = null;
        entry.disposed = true;
        if (entry.active_calls == 0) {
            entry.engine.deinit();
            self.allocator.destroy(entry);
        }
    }

    fn deinit(self: *HelixExtensionState) void {
        if (self.active) {
            self.active = false;
            if (self.context.editors.activeTextEditor()) |editor| {
                editor.commitUndoGroup();
            }
            if (self.chord_listener) |id| self.context.keybindings.?.on_did_change_chords.?.unlisten(id);
            self.updateInfo(null);
            if (self.preview_commands) |*controller| controller.deinit();
            if (self.pickers) |*pickers| pickers.deinit();
            self.pickers = null;
            if (self.mode_key) |key| {
                key.reset();
                key.dispose();
            }
            if (self.context.keybindings) |keybindings| keybindings.setKeyCapture(self, null);
            if (self.status) |status| status.setText("");
            self.context.editors.setActiveCursorStyle(null) catch {};
            self.context.editors.setActiveCursorColors(null) catch {};
        }
        var iterator = self.engines.valueIterator();
        while (iterator.next()) |entry_ptr| {
            const entry = entry_ptr.*;
            entry.model.unlistenWillDispose(entry.dispose_listener);
            entry.disposed = true;
            if (entry.active_calls == 0) {
                entry.engine.deinit();
                self.allocator.destroy(entry);
            }
        }
        self.engines.deinit();
        self.registers.deinit();
        self.status = null;
    }

    fn modalWindow(self: *HelixExtensionState) @import("../../../vs/editor/contrib/modal/common/modalHost.zig").IWindowService {
        var window = modal_adapter.window(self.context.window);
        if (self.pickers) |*pickers| {
            window.modal_action_context = pickers;
            window.modal_action_fn = helix_pickers.HelixPickers.runAction;
        }
        return window;
    }

    fn acquireEntry(self: *HelixExtensionState, editor: ITextEditor) !*EngineEntry {
        const key: *const anyopaque = @ptrCast(editor.model);
        if (self.engines.get(key)) |entry| {
            self.last_engine = entry.engine;
            entry.engine.editor = editor;
            entry.active_calls += 1;
            return entry;
        }
        const entry = try self.allocator.create(EngineEntry);
        errdefer self.allocator.destroy(entry);
        const engine = try HelixEngine.init(self.allocator, editor, self.modalWindow(), modal_adapter.commands(self.context.commands), &self.registers);
        errdefer engine.deinit();
        engine.setHistoryService(modal_adapter.history(self.context.history));
        engine.setClipboardService(self.context.clipboard);
        engine.on_structure_message = .{ .context = self, .show = showStructureMessage };
        entry.* = .{
            .allocator = self.allocator,
            .state = self,
            .model = editor.model,
            .engine = engine,
        };
        entry.dispose_listener = try editor.model.listenWillDispose(entry, EngineEntry.onModelWillDispose);
        errdefer editor.model.unlistenWillDispose(entry.dispose_listener);
        try self.engines.put(key, entry);
        self.last_engine = engine;
        entry.active_calls += 1;
        return entry;
    }

    fn showStructureMessage(context: *anyopaque, message: []const u8) void {
        const self = stateFrom(context);
        if (self.active) if (self.pending) |entry| entry.setText(message);
    }

    fn updateInfo(self: *HelixExtensionState, engine: ?*HelixEngine) void {
        self.showInfo(if (engine) |owner| helix_info.forEngine(owner) else null);
    }

    fn chordsChanged(chords: []const extension_api.CurrentChord, self: *HelixExtensionState) !void {
        const keys = self.context.context_keys orelse return;
        if (keys.contextMatchesRules(&.{ .Defined = "emptyEditorGroupFocus" })) {
            self.showInfo(helix_info.forEmptyGroup(chords));
        } else if (self.info) |info| {
            if (info.menu.isEmptyGroup()) self.showInfo(null);
        }
    }

    fn showInfo(self: *HelixExtensionState, next: ?helix_info.Menu) void {
        if (self.info) |info| {
            if (info.menu == next) return;
            info.overlay.dispose();
            self.info = null;
        }
        const menu = next orelse return;
        const handle = self.context.window.showOverlay(menu.widget()) catch |err| {
            std.log.warn("Helix key information: {s}", .{@errorName(err)});
            return;
        };
        self.info = .{ .menu = menu, .overlay = handle };
    }

    fn updateStatus(self: *HelixExtensionState) void {
        if (!self.active) return;
        const status = self.status orelse return;
        const pending = self.pending orelse return;
        const active_editor = self.context.editors.activeTextEditor();
        if (self.prompt_engine) |previous| {
            if (active_editor == null or previous.editor.context != active_editor.?.context) previous.finishPrompt();
            self.prompt_engine = null;
        }
        const editor = active_editor orelse {
            self.updateInfo(null);
            if (self.mode_key) |key| key.reset();
            if (self.context.keybindings) |keybindings| keybindings.setKeyCapture(self, null);
            status.setText("");
            pending.setText("");
            self.context.editors.setActiveCursorStyle(null) catch {};
            self.context.editors.setActiveCursorColors(null) catch {};
            return;
        };
        // Active-editor events can arrive while an engine is executing a
        // command that switches panes. Read its mode without rebinding it.
        const engine = if (self.engines.get(@ptrCast(editor.model))) |entry| entry.engine else null;
        self.updateInfo(engine);
        const mode = if (engine) |value| value.mode else .normal;
        if (self.mode_key) |key| key.set(.{ .string = if (engine) |value| value.keymapMode() else "normal" });
        if (self.context.keybindings) |keybindings| {
            const capturing = if (engine) |value| value.isCommandPrefix() else false;
            keybindings.setKeyCapture(self, if (capturing) .{ .context = self, .handle = handleKey } else null);
        }
        self.context.editors.setActiveCursor(switch (mode) {
            .insert => .{ .style = .Line },
            else => .{ .style = .Block, .text_selection = HelixEngine.rawSelectionFromDisplay },
        }) catch |err| std.log.warn("Helix cursor style: {s}", .{@errorName(err)});
        var colors: ?extension_api.TextEditorCursorColors = if (mode == .select) select_cursor_colors else null;
        if (engine) |value| {
            if (value.hasPrompt()) {
                colors = if (value.prompt_select) select_cursor_colors else normal_cursor_colors;
                colors.?.paint_when_unfocused = true;
            }
        }
        self.context.editors.setActiveCursorColors(colors) catch |err| std.log.warn("Helix cursor colors: {s}", .{@errorName(err)});
        if (engine) |value| {
            if (value.hasPrompt()) {
                self.prompt_engine = value;
                status.setInput(value.statusText(), &value.command_line.input);
            } else {
                status.setText(value.statusText());
            }
            pending.setText(value.pendingStatus());
        } else {
            status.setText("NOR");
            pending.setText("");
        }
    }
};

pub fn create(allocator: Allocator) !extension_api.IBuiltinExtension {
    const state = try allocator.create(HelixExtensionState);
    state.* = HelixExtensionState.init(allocator);
    return .{
        .context = state,
        .id = "minecode.helix",
        .display_name = "Helix",
        .version = "0.1.0",
        .activate_fn = activate,
        .deactivate_fn = deactivate,
    };
}

fn stateFrom(context: *anyopaque) *HelixExtensionState {
    return @ptrCast(@alignCast(context));
}

const HelixKeySpec = struct {
    key: []const u8,
    arg: []const u8,
    when: []const u8,
};

const helix_when_any = "editorTextFocus && !suggestWidgetVisible && !inlineSuggestionVisible && !editorHoverFocused && !inSnippetMode";
const helix_when_insert_suggest_aware = "editorTextFocus && !inlineSuggestionVisible && !editorHoverFocused && !inSnippetMode";
const helix_when_insert = "editorTextFocus && helix.mode == 'insert' && !suggestWidgetVisible && !inlineSuggestionVisible && !editorHoverFocused && !inSnippetMode";
const helix_when_normal = "editorTextFocus && helix.mode != 'insert'";

const helix_keybindings = [_]HelixKeySpec{
    // Mode-agnostic editing & navigation keys
    // An unfocused hover still owns Escape. In Insert mode finishInsert
    // dismisses the suggestion menu and exits Insert in the same command.
    .{ .key = "escape", .arg = "escape", .when = "editorTextFocus && !editorHoverVisible && !inlineSuggestionVisible && !inSnippetMode && (!suggestWidgetVisible || helix.mode == 'insert')" },
    .{ .key = "enter", .arg = "enter", .when = helix_when_insert_suggest_aware },
    .{ .key = "backspace", .arg = "backspace", .when = helix_when_any },
    .{ .key = "delete", .arg = "delete", .when = helix_when_any },
    .{ .key = "left", .arg = "left", .when = helix_when_any },
    .{ .key = "right", .arg = "right", .when = helix_when_any },
    .{ .key = "up", .arg = "up", .when = helix_when_any },
    .{ .key = "down", .arg = "down", .when = helix_when_any },
    .{ .key = "home", .arg = "home", .when = helix_when_any },
    .{ .key = "end", .arg = "end", .when = helix_when_any },
    .{ .key = "pageup", .arg = "pageup", .when = helix_when_any },
    .{ .key = "pagedown", .arg = "pagedown", .when = helix_when_any },
    .{ .key = "tab", .arg = "tab", .when = helix_when_insert_suggest_aware },
    // Insert mode keys
    .{ .key = "shift+tab", .arg = "shift+tab", .when = helix_when_insert },
    .{ .key = "alt+backspace", .arg = "alt+backspace", .when = helix_when_insert },
    .{ .key = "alt+delete", .arg = "alt+delete", .when = helix_when_insert },
    .{ .key = "ctrl+w", .arg = "ctrl+w", .when = helix_when_insert },
    .{ .key = "ctrl+u", .arg = "ctrl+u", .when = helix_when_insert },
    .{ .key = "ctrl+k", .arg = "ctrl+k", .when = helix_when_insert },
    .{ .key = "ctrl+r", .arg = "ctrl+r", .when = helix_when_insert },
    .{ .key = "ctrl+s", .arg = "ctrl+s", .when = helix_when_insert },
    .{ .key = "ctrl+d", .arg = "ctrl+d", .when = helix_when_insert },
    .{ .key = "ctrl+h", .arg = "ctrl+h", .when = helix_when_insert },
    .{ .key = "ctrl+j", .arg = "ctrl+j", .when = helix_when_insert },
    .{ .key = "ctrl+c", .arg = "ctrl+c", .when = helix_when_insert },
    .{ .key = "ctrl+x", .arg = "ctrl+x", .when = helix_when_insert },
    .{ .key = "alt+d", .arg = "alt+d", .when = helix_when_insert },
    .{ .key = "alt+`", .arg = "alt+`", .when = helix_when_insert },
    // Normal / select / minor-mode Ctrl commands
    .{ .key = "ctrl+w", .arg = "ctrl+w", .when = helix_when_normal },
    .{ .key = "ctrl+z", .arg = "ctrl+z", .when = helix_when_normal },
    .{ .key = "ctrl+s", .arg = "ctrl+s", .when = helix_when_normal },
    .{ .key = "ctrl+c", .arg = "ctrl+c", .when = helix_when_normal },
    .{ .key = "ctrl+r", .arg = "ctrl+r", .when = helix_when_normal },
    .{ .key = "ctrl+o", .arg = "ctrl+o", .when = helix_when_normal },
    .{ .key = "ctrl+i", .arg = "ctrl+i", .when = helix_when_normal },
    .{ .key = "ctrl+a", .arg = "ctrl+a", .when = helix_when_normal },
    .{ .key = "ctrl+x", .arg = "ctrl+x", .when = helix_when_normal },
    .{ .key = "ctrl+d", .arg = "ctrl+d", .when = helix_when_normal },
    .{ .key = "ctrl+u", .arg = "ctrl+u", .when = helix_when_normal },
    .{ .key = "ctrl+f", .arg = "ctrl+f", .when = helix_when_normal },
    .{ .key = "ctrl+b", .arg = "ctrl+b", .when = helix_when_normal },
    // Normal / select Alt arrow & structural/selection commands
    .{ .key = "alt+left", .arg = "alt+left", .when = helix_when_normal },
    .{ .key = "alt+right", .arg = "alt+right", .when = helix_when_normal },
    .{ .key = "alt+up", .arg = "alt+up", .when = helix_when_normal },
    .{ .key = "alt+down", .arg = "alt+down", .when = helix_when_normal },
    .{ .key = "alt+shift+down", .arg = "alt+shift+down", .when = helix_when_normal },
    .{ .key = "alt+.", .arg = "alt+.", .when = helix_when_normal },
    .{ .key = "alt+;", .arg = "alt+;", .when = helix_when_normal },
    .{ .key = "alt+shift+;", .arg = "alt+:", .when = helix_when_normal },
    .{ .key = "alt+u", .arg = "alt+u", .when = helix_when_normal },
    .{ .key = "alt+shift+u", .arg = "alt+U", .when = helix_when_normal },
    .{ .key = "alt+b", .arg = "alt+b", .when = helix_when_normal },
    .{ .key = "alt+e", .arg = "alt+e", .when = helix_when_normal },
    .{ .key = "alt+n", .arg = "alt+n", .when = helix_when_normal },
    .{ .key = "alt+p", .arg = "alt+p", .when = helix_when_normal },
    .{ .key = "alt+a", .arg = "alt+a", .when = helix_when_normal },
    .{ .key = "alt+shift+i", .arg = "alt+I", .when = helix_when_normal },
    .{ .key = "alt+o", .arg = "alt+o", .when = helix_when_normal },
    .{ .key = "alt+i", .arg = "alt+i", .when = helix_when_normal },
    .{ .key = "alt+shift+\\", .arg = "alt+|", .when = helix_when_normal },
    .{ .key = "alt+shift+1", .arg = "alt+!", .when = helix_when_normal },
    .{ .key = "alt+,", .arg = "alt+,", .when = helix_when_normal },
    .{ .key = "alt+shift+c", .arg = "alt+C", .when = helix_when_normal },
    .{ .key = "alt+shift+k", .arg = "alt+K", .when = helix_when_normal },
    .{ .key = "alt+shift+9", .arg = "alt+(", .when = helix_when_normal },
    .{ .key = "alt+shift+0", .arg = "alt+)", .when = helix_when_normal },
    .{ .key = "alt+shift+j", .arg = "alt+J", .when = helix_when_normal },
    .{ .key = "alt+d", .arg = "alt+d", .when = helix_when_normal },
    .{ .key = "alt+c", .arg = "alt+c", .when = helix_when_normal },
    .{ .key = "alt+x", .arg = "alt+x", .when = helix_when_normal },
    .{ .key = "alt+s", .arg = "alt+s", .when = helix_when_normal },
    .{ .key = "alt+-", .arg = "alt+-", .when = helix_when_normal },
    .{ .key = "alt+shift+-", .arg = "alt+_", .when = helix_when_normal },
    .{ .key = "alt+shift+8", .arg = "alt+*", .when = helix_when_normal },
    .{ .key = "alt+`", .arg = "alt+`", .when = helix_when_normal },
};

fn activate(context: *anyopaque, api: *const IExtensionContext) anyerror!void {
    const state = stateFrom(context);
    state.context = api.*;
    state.active = true;
    state.pickers = helix_pickers.HelixPickers.init(state.allocator, state.context);
    if (api.context_keys) |keys| {
        state.mode_key = try keys.createKey("helix.mode", null);
    }
    inline for (comptime std.meta.tags(helix_engine.Command)) |command| {
        api.disposables.add(try api.commands.register("helix." ++ @tagName(command), command.label(), .{
            .category = "Helix",
            .context = state,
            .run = struct {
                fn run(ctx: *anyopaque) !void {
                    const extension = stateFrom(ctx);
                    const editor = extension.context.editors.activeTextEditor() orelse {
                        const keys = extension.context.context_keys orelse return;
                        if (!keys.contextMatchesRules(&.{ .Defined = "markdownPreviewFocus" }) and
                            !keys.contextMatchesRules(&.{ .Defined = "imagePreviewFocus" }) and
                            !keys.contextMatchesRules(&.{ .Defined = "emptyEditorGroupFocus" })) return;
                        if (command == .goto_word) {
                            const mode = std.json.Value{ .string = "select" };
                            _ = try extension.context.commands.executeWithArgument("minecode.action.focusHints", .from(std.json.Value, &mode));
                            return;
                        }
                        const window = extension.context.window;
                        const requested = if (command == .last_picker) extension.registers.last_picker orelse return window.setMessage("Helix: no last picker") else command;
                        if (requested == .symbol_picker or requested == .diagnostics_picker) return window.setMessage("Helix: picker requires a text editor");
                        if (comptime std.meta.stringToEnum(keymap.WindowAction, @tagName(command))) |action| {
                            return action.execute(extension.modalWindow(), modal_adapter.commands(extension.context.commands));
                        }
                        if (try HelixEngine.runWorkbench(&extension.registers, extension.modalWindow(), modal_adapter.commands(extension.context.commands), requested, command == .last_picker)) |message| window.setMessage(message);
                        return;
                    };
                    const entry = try extension.acquireEntry(editor);
                    defer entry.release();
                    defer extension.updateStatus();
                    try entry.engine.executeCommand(command);
                }
            }.run,
        }));
    }
    api.disposables.add(try api.commands.register("type", "", .{
        .context = state,
        .run = noopCommand,
        .run_with_argument = handleTypeCommand,
        .show_in_palette = false,
    }));
    api.disposables.add(try api.commands.register("helix.key", "Helix: Key", .{
        .category = "Helix",
        .context = state,
        .run = noopCommand,
        .run_with_argument = handleKeyCommand,
    }));
    const status = try api.window.createStatusEntry("helix.status", "Helix", .{
        .key_handler = .{ .context = state, .handle = handleKey, .reset = resetInteraction },
    });
    state.status = status;
    api.disposables.add(status.disposable());
    state.preview_commands = preview.Preview.init(.helix, api, status);
    try state.preview_commands.?.register(.helix, api);
    const preview_when = "helix.active && " ++ preview.when_focused;
    const pending = try api.window.createStatusEntry("helix.pending", "Helix Pending Keys", .{ .priority = 49 });
    state.pending = pending;
    api.disposables.add(pending.disposable());
    api.disposables.add(try api.editors.registerSelectionFormatter(formatSelection));
    if (api.keybindings) |keybindings| {
        if (keybindings.on_did_change_chords) |event| state.chord_listener = try event.listen(state, HelixExtensionState.chordsChanged);
        var rules: std.ArrayList(extension_api.KeybindingRule) = .empty;
        defer rules.deinit(state.allocator);
        try rules.append(state.allocator, .{ .key = "ctrl+z", .command = "workbench.action.suspend", .when = preview.helix_workbench_when });
        inline for (helix_engine.goto_workbench_keys) |item| {
            try rules.append(state.allocator, .{ .key = comptime "g " ++ keymap.key(item[0]), .command = "helix." ++ @tagName(item[1]), .when = preview_when });
        }
        inline for (helix_engine.space_bindings) |binding| {
            if (binding.preview) {
                const command = "helix." ++ @tagName(binding.command.?);
                const when = if (binding.availableWithoutBuffer()) preview.helix_workbench_when else preview_when;
                try rules.append(state.allocator, .{ .key = comptime "space " ++ keymap.key(binding.key), .command = command, .when = when });
                if (binding.alias) |alias| try rules.append(state.allocator, .{ .key = comptime "space " ++ keymap.key(alias), .command = command, .when = when });
            }
        }
        for (helix_keybindings) |spec| {
            try rules.append(state.allocator, .{
                .command = "helix.key",
                .key = spec.key,
                .when = spec.when,
                .args = .{ .string = spec.arg },
            });
        }
        api.disposables.add(try keybindings.registerMany(state.allocator, rules.items));
    }
    api.disposables.add(try api.editors.onDidChangeActiveEditor(.{
        .context = state,
        .callback = activeEditorChanged,
    }));
    state.updateStatus();
}

fn formatSelection(buffer: []u8, status: extension_api.SelectionStatus) []const u8 {
    if (status.selections == 1)
        return std.fmt.bufPrint(buffer, "1 sel  Ln {d}, Col {d}", .{ status.line, status.column }) catch "";
    return std.fmt.bufPrint(buffer, "{d}/{d} sels  Ln {d}, Col {d}", .{
        status.primary_index + 1, status.selections, status.line, status.column,
    }) catch "";
}

fn activeEditorChanged(context: *anyopaque, editor: ?ITextEditor) void {
    const state = stateFrom(context);
    if (state.preview_commands) |*controller| controller.cancel();
    if (state.last_engine) |engine| {
        if (editor == null or engine.editor.context != editor.?.context) {
            engine.cancelStructure();
            engine.cancelKeymap();
        }
    }
    state.updateStatus();
}

fn deactivate(context: *anyopaque) void {
    const state = stateFrom(context);
    state.deinit();
    state.allocator.destroy(state);
}

fn resetInteraction(context: *anyopaque) void {
    const state = stateFrom(context);
    if (state.preview_commands) |*controller| controller.cancel();
    const editor = state.context.editors.activeTextEditor() orelse return;
    const entry = state.acquireEntry(editor) catch return;
    defer entry.release();
    entry.engine.resetInteractionState();
    state.updateStatus();
}

fn noopCommand(_: *anyopaque) anyerror!void {}

fn handleTypeCommand(context: *anyopaque, argument: extension_api.CommandArgument) anyerror!void {
    const state = stateFrom(context);
    const text = modal_adapter.typeTextFromArgument(argument) orelse return;
    if (text.len == 0) return;
    const event: extension_api.KeyInputEvent = if (std.unicode.utf8ByteSequenceLength(text[0]) catch 0 == text.len)
        .{ .key = .{ .char = std.unicode.utf8Decode(text) catch return } }
    else
        .{ .key = .{ .text = text } };
    const editor = state.context.editors.activeTextEditor() orelse return;
    const entry = try state.acquireEntry(editor);
    defer entry.release();
    const consumed = entry.engine.handleKey(&event) catch |err| {
        var buffer: [128]u8 = undefined;
        const msg = std.fmt.bufPrint(&buffer, "Helix: {s}", .{@errorName(err)}) catch "Helix error";
        state.context.window.setMessage(msg);
        state.updateStatus();
        return;
    };
    state.updateStatus();
    if (!consumed) {
        _ = try state.context.commands.executeWithArgument("default:type", argument);
    }
}

fn handleKeyCommand(context: *anyopaque, argument: extension_api.CommandArgument) anyerror!void {
    const name = modal_adapter.keyNameFromArgument(argument) orelse return;
    const event = modal_adapter.keyInputEventFromName(name) orelse return;
    _ = try handleKey(context, &event);
}

fn handleKey(context: *anyopaque, event: *const extension_api.KeyInputEvent) anyerror!bool {
    const state = stateFrom(context);
    if (state.preview_commands) |*controller| {
        if (controller.editing) {
            try controller.handleKey(event);
            return true;
        }
    }
    const editor = state.context.editors.activeTextEditor() orelse return false;
    const entry = try state.acquireEntry(editor);
    defer entry.release();
    const consumed = entry.engine.handleKey(event) catch |err| {
        var buffer: [128]u8 = undefined;
        const text = std.fmt.bufPrint(&buffer, "Helix: {s}", .{@errorName(err)}) catch "Helix error";
        state.context.window.setMessage(text);
        state.updateStatus();
        return false;
    };
    state.updateStatus();
    return consumed;
}
