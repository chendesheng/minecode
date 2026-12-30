// Built-in Vim extension adapter.
//
// This is the only layer that knows both the Vim engine and the built-in
// extension API. The workbench core never imports it; the product composition
// root registers the descriptor.
const preview = @import("../../modal/src/preview.zig");
const std = @import("std");
const Allocator = std.mem.Allocator;
const extension_api = @import("../../../vs/workbench/api/common/extensionApi.zig");
const modal_adapter = @import("../../../vs/workbench/api/browser/modalHostAdapter.zig");
const vim_engine = @import("../../../vs/editor/contrib/vim/browser/vimEngine.zig");
const VimEngine = vim_engine.VimEngine;
const Registers = vim_engine.Registers;
const TextModel = @import("../../../vs/editor/common/model/textModel.zig").TextModel;
const IExtensionContext = extension_api.IExtensionContext;
const ITextEditor = extension_api.ITextEditor;

const EngineEntry = struct {
    allocator: Allocator,
    state: *VimExtensionState,
    model: *TextModel,
    engine: *VimEngine,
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

const VimExtensionState = struct {
    allocator: Allocator,
    context: IExtensionContext,
    status: ?extension_api.IStatusEntry = null,
    preview_commands: ?preview.Preview = null,
    pending: ?extension_api.IStatusEntry = null,
    prompt_engine: ?*VimEngine = null,
    engines: std.AutoHashMap(*const anyopaque, *EngineEntry),
    registers: Registers,
    active: bool = false,
    mode_key: ?extension_api.IContextKey = null,

    fn init(allocator: Allocator) VimExtensionState {
        return .{
            .allocator = allocator,
            .context = undefined,
            .engines = std.AutoHashMap(*const anyopaque, *EngineEntry).init(allocator),
            .registers = Registers.init(allocator),
        };
    }

    fn evictEngine(self: *VimExtensionState, model: *TextModel, unlisten: bool) void {
        const key: *const anyopaque = @ptrCast(model);
        const removed = self.engines.fetchRemove(key) orelse return;
        const entry = removed.value;
        if (unlisten) entry.model.unlistenWillDispose(entry.dispose_listener);
        if (self.prompt_engine == entry.engine) {
            entry.engine.cancelCommandLine();
            self.prompt_engine = null;
        }
        entry.disposed = true;
        if (entry.active_calls == 0) {
            entry.engine.deinit();
            self.allocator.destroy(entry);
        }
    }

    fn deinit(self: *VimExtensionState) void {
        if (self.active) {
            self.active = false;
            if (self.context.editors.activeTextEditor()) |editor| {
                editor.commitUndoGroup();
                editor.setSearchHighlights(&.{}, null);
            }
            if (self.preview_commands) |*controller| controller.deinit();
            if (self.mode_key) |key| {
                key.reset();
                key.dispose();
            }
            if (self.context.keybindings) |keybindings| keybindings.setKeyCapture(self, null);
            if (self.status) |status| status.setText("");
            self.context.editors.setActiveCursorStyle(null) catch {};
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

    fn acquireEntry(self: *VimExtensionState, editor: ITextEditor) !*EngineEntry {
        const key: *const anyopaque = @ptrCast(editor.model);
        if (self.engines.get(key)) |entry| {
            entry.engine.editor = editor;
            entry.active_calls += 1;
            return entry;
        }
        const entry = try self.allocator.create(EngineEntry);
        errdefer self.allocator.destroy(entry);
        const engine = try VimEngine.init(self.allocator, editor, modal_adapter.window(self.context.window), modal_adapter.commands(self.context.commands), &self.registers);
        errdefer engine.deinit();
        engine.setHistoryService(modal_adapter.history(self.context.history));
        engine.setClipboardService(self.context.clipboard);
        entry.* = .{
            .allocator = self.allocator,
            .state = self,
            .model = editor.model,
            .engine = engine,
        };
        entry.dispose_listener = try editor.model.listenWillDispose(entry, EngineEntry.onModelWillDispose);
        errdefer editor.model.unlistenWillDispose(entry.dispose_listener);
        try self.engines.put(key, entry);
        entry.active_calls += 1;
        return entry;
    }

    fn updateStatus(self: *VimExtensionState) void {
        if (!self.active) return;
        const status = self.status orelse return;
        const pending = self.pending orelse return;
        const active_editor = self.context.editors.activeTextEditor();
        if (self.prompt_engine) |previous| {
            if (active_editor == null or previous.editor.context != active_editor.?.context) previous.cancelCommandLine();
            self.prompt_engine = null;
        }
        const editor = active_editor orelse {
            if (self.mode_key) |key| key.reset();
            if (self.context.keybindings) |keybindings| keybindings.setKeyCapture(self, null);
            status.setText("");
            pending.setText("");
            self.context.editors.setActiveCursorStyle(null) catch {};
            return;
        };
        // Active-editor events can arrive while an engine is executing a
        // command that switches panes. Read its mode without rebinding it.
        const engine = if (self.engines.get(@ptrCast(editor.model))) |entry| entry.engine else null;
        if (self.mode_key) |key| key.set(.{ .string = if (engine) |value| @tagName(value.mode) else "normal" });
        if (self.context.keybindings) |keybindings| {
            const capturing = if (engine) |value| value.isCommandPrefix() else false;
            keybindings.setKeyCapture(self, if (capturing) .{ .context = self, .handle = handleKey } else null);
        }
        self.context.editors.setActiveCursorStyle(switch (if (engine) |value| value.mode else .normal) {
            .insert => .Line,
            .replace => .Underline,
            else => .Block,
        }) catch |err| std.log.warn("Vim cursor style: {s}", .{@errorName(err)});
        if (engine) |value| {
            if (value.mode == .command_line) {
                self.prompt_engine = value;
                status.setInput(value.statusText(), &value.command_line.input);
            } else {
                status.setText(value.statusText());
            }
            pending.setText(value.pendingStatus());
        } else {
            status.setText("-- NORMAL --");
            pending.setText("");
        }
    }
};

pub fn create(allocator: Allocator) !extension_api.IBuiltinExtension {
    const state = try allocator.create(VimExtensionState);
    state.* = VimExtensionState.init(allocator);
    return .{
        .context = state,
        .id = "minecode.vim",
        .display_name = "Vim",
        .version = "0.1.0",
        .activate_fn = activate,
        .deactivate_fn = deactivate,
    };
}

fn stateFrom(context: *anyopaque) *VimExtensionState {
    return @ptrCast(@alignCast(context));
}

const VimKeySpec = struct {
    key: []const u8,
    arg: []const u8,
    when: []const u8,
};

const vim_when_any = "editorTextFocus && !suggestWidgetVisible && !inlineSuggestionVisible && !editorHoverFocused && !inSnippetMode";
const vim_when_insert_nav = "editorTextFocus && (vim.mode == 'insert' || vim.mode == 'replace') && !suggestWidgetVisible && !inlineSuggestionVisible && !editorHoverFocused && !inSnippetMode";
const vim_when_insert_ctrl = "editorTextFocus && (vim.mode == 'insert' || vim.mode == 'replace') && !suggestWidgetVisible && !editorHoverFocused";
const vim_when_normal = "editorTextFocus && vim.mode != 'insert' && vim.mode != 'replace'";

const vim_keybindings = [_]VimKeySpec{
    // Mode-agnostic editing & navigation keys (handled across normal/visual/insert/replace)
    .{ .key = "escape", .arg = "escape", .when = vim_when_any },
    .{ .key = "enter", .arg = "enter", .when = vim_when_any },
    .{ .key = "backspace", .arg = "backspace", .when = vim_when_any },
    .{ .key = "delete", .arg = "delete", .when = vim_when_any },
    .{ .key = "left", .arg = "left", .when = vim_when_any },
    .{ .key = "right", .arg = "right", .when = vim_when_any },
    .{ .key = "up", .arg = "up", .when = vim_when_any },
    .{ .key = "down", .arg = "down", .when = vim_when_any },
    .{ .key = "home", .arg = "home", .when = vim_when_any },
    .{ .key = "end", .arg = "end", .when = vim_when_any },
    .{ .key = "pageup", .arg = "pageup", .when = vim_when_any },
    .{ .key = "pagedown", .arg = "pagedown", .when = vim_when_any },
    // Insert & replace mode keys
    .{ .key = "tab", .arg = "tab", .when = vim_when_insert_nav },
    .{ .key = "shift+tab", .arg = "shift+tab", .when = vim_when_insert_nav },
    .{ .key = "ctrl+w", .arg = "ctrl+w", .when = vim_when_insert_ctrl },
    .{ .key = "ctrl+u", .arg = "ctrl+u", .when = vim_when_insert_ctrl },
    .{ .key = "ctrl+r", .arg = "ctrl+r", .when = vim_when_insert_ctrl },
    .{ .key = "ctrl+[", .arg = "ctrl+[", .when = vim_when_insert_ctrl },
    // Normal / visual / operator-pending Ctrl motions & commands
    .{ .key = "ctrl+r", .arg = "ctrl+r", .when = vim_when_normal },
    .{ .key = "ctrl+w", .arg = "ctrl+w", .when = vim_when_normal },
    .{ .key = "ctrl+d", .arg = "ctrl+d", .when = vim_when_normal },
    .{ .key = "ctrl+u", .arg = "ctrl+u", .when = vim_when_normal },
    .{ .key = "ctrl+f", .arg = "ctrl+f", .when = vim_when_normal },
    .{ .key = "ctrl+b", .arg = "ctrl+b", .when = vim_when_normal },
    .{ .key = "ctrl+e", .arg = "ctrl+e", .when = vim_when_normal },
    .{ .key = "ctrl+y", .arg = "ctrl+y", .when = vim_when_normal },
    .{ .key = "ctrl+]", .arg = "ctrl+]", .when = vim_when_normal },
    .{ .key = "ctrl+o", .arg = "ctrl+o", .when = vim_when_normal },
    .{ .key = "ctrl+i", .arg = "ctrl+i", .when = vim_when_normal },
    .{ .key = "ctrl+v", .arg = "ctrl+v", .when = vim_when_normal },
    .{ .key = "ctrl+a", .arg = "ctrl+a", .when = vim_when_normal },
    .{ .key = "ctrl+x", .arg = "ctrl+x", .when = vim_when_normal },
};

fn activate(context: *anyopaque, api: *const IExtensionContext) anyerror!void {
    const state = stateFrom(context);
    state.context = api.*;
    state.active = true;
    if (api.context_keys) |keys| {
        state.mode_key = try keys.createKey("vim.mode", null);
    }
    api.disposables.add(try api.commands.register("type", "", .{
        .context = state,
        .run = noopCommand,
        .run_with_argument = handleTypeCommand,
        .show_in_palette = false,
    }));
    api.disposables.add(try api.commands.register("vim.key", "Vim: Key", .{
        .category = "Vim",
        .context = state,
        .run = noopCommand,
        .run_with_argument = handleKeyCommand,
    }));
    const status = try api.window.createStatusEntry("vim.status", "Vim", .{
        .key_handler = .{ .context = state, .handle = handleKey, .reset = resetInteraction },
    });
    state.status = status;
    api.disposables.add(status.disposable());
    state.preview_commands = preview.Preview.init(.vim, api, status);
    try state.preview_commands.?.register(.vim, api);
    const pending = try api.window.createStatusEntry("vim.pending", "Vim Pending Keys", .{ .priority = 49 });
    state.pending = pending;
    api.disposables.add(pending.disposable());
    if (api.keybindings) |keybindings| {
        var rules: [vim_keybindings.len]extension_api.KeybindingRule = undefined;
        for (vim_keybindings, 0..) |spec, index| {
            rules[index] = .{
                .command = "vim.key",
                .key = spec.key,
                .when = spec.when,
                .args = .{ .string = spec.arg },
            };
        }
        api.disposables.add(try keybindings.registerMany(state.allocator, &rules));
    }
    api.disposables.add(try api.editors.onDidChangeActiveEditor(.{
        .context = state,
        .callback = activeEditorChanged,
    }));
    state.updateStatus();
}

fn activeEditorChanged(context: *anyopaque, _: ?ITextEditor) void {
    const state = stateFrom(context);
    if (state.preview_commands) |*controller| controller.cancel();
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
        const msg = std.fmt.bufPrint(&buffer, "Vim: {s}", .{@errorName(err)}) catch "Vim error";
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
        const text = std.fmt.bufPrint(&buffer, "Vim: {s}", .{@errorName(err)}) catch "Vim error";
        state.context.window.setMessage(text);
        state.updateStatus();
        return false;
    };
    state.updateStatus();
    return consumed;
}
