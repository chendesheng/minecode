// Built-in Vim extension adapter.
//
// This is the only layer that knows both the Vim engine and the built-in
// extension API. The workbench core never imports it; the product composition
// root registers the descriptor.
const std = @import("std");
const Allocator = std.mem.Allocator;
const extension_api = @import("../../../vs/workbench/api/common/extensionApi.zig");
const modal_adapter = @import("../../../vs/workbench/api/browser/modalHostAdapter.zig");
const vim_engine = @import("../../../vs/editor/contrib/vim/browser/vimEngine.zig");
const VimEngine = vim_engine.VimEngine;
const Registers = vim_engine.Registers;
const IExtensionContext = extension_api.IExtensionContext;
const ITextEditor = extension_api.ITextEditor;

const VimExtensionState = struct {
    allocator: Allocator,
    context: IExtensionContext,
    status: ?extension_api.IStatusEntry = null,
    pending: ?extension_api.IStatusEntry = null,
    prompt_engine: ?*VimEngine = null,
    engines: std.AutoHashMap(*const anyopaque, *VimEngine),
    registers: Registers,
    active: bool = false,
    mode_key: ?extension_api.IContextKey = null,
    capture_key: ?extension_api.IContextKey = null,

    fn init(allocator: Allocator) VimExtensionState {
        return .{
            .allocator = allocator,
            .context = undefined,
            .engines = std.AutoHashMap(*const anyopaque, *VimEngine).init(allocator),
            .registers = Registers.init(allocator),
        };
    }

    fn deinit(self: *VimExtensionState) void {
        if (self.active) {
            self.active = false;
            if (self.mode_key) |key| {
                key.reset();
                key.dispose();
            }
            if (self.capture_key) |key| {
                key.reset();
                key.dispose();
            }
            if (self.status) |status| status.setText("");
            self.context.editors.setActiveCursorStyle(null) catch {};
        }
        var iterator = self.engines.valueIterator();
        while (iterator.next()) |engine| {
            engine.*.deinit();
        }
        self.engines.deinit();
        self.registers.deinit();
        self.status = null;
    }

    fn engineFor(self: *VimExtensionState, editor: ITextEditor) !*VimEngine {
        const key: *const anyopaque = @ptrCast(editor.model);
        if (self.engines.get(key)) |engine| {
            engine.editor = editor;
            return engine;
        }
        const engine = try VimEngine.init(self.allocator, editor, modal_adapter.window(self.context.window), modal_adapter.commands(self.context.commands), &self.registers);
        errdefer engine.deinit();
        engine.setHistoryService(modal_adapter.history(self.context.history));
        engine.setClipboardService(self.context.clipboard);
        try self.engines.put(key, engine);
        return engine;
    }

    fn updateStatus(self: *VimExtensionState) void {
        if (!self.active) return;
        const status = self.status orelse return;
        const pending = self.pending orelse return;
        const active_editor = self.context.editors.activeTextEditor();
        if (self.prompt_engine) |previous| {
            if (active_editor == null or previous.editor.model != active_editor.?.model) previous.cancelCommandLine();
            self.prompt_engine = null;
        }
        const editor = active_editor orelse {
            if (self.mode_key) |key| key.reset();
            if (self.capture_key) |key| key.set(.{ .boolean = false });
            status.setText("");
            pending.setText("");
            self.context.editors.setActiveCursorStyle(null) catch {};
            return;
        };
        // Active-editor events can arrive while an engine is executing a
        // command that switches panes. Read its mode without rebinding it.
        const engine = self.engines.get(@ptrCast(editor.model));
        if (self.mode_key) |key| key.set(.{ .string = if (engine) |value| @tagName(value.mode) else "normal" });
        if (self.capture_key) |key| key.set(.{ .boolean = if (engine) |value| value.isCommandPrefix() else false });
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

fn activate(context: *anyopaque, api: *const IExtensionContext) anyerror!void {
    const state = stateFrom(context);
    state.context = api.*;
    state.active = true;
    if (api.context_keys) |keys| {
        state.mode_key = try keys.createKey("vim.mode", null);
        state.capture_key = try keys.createKey("keybindingCaptureNextKey", .{ .boolean = false });
    }
    api.disposables.add(try api.commands.register("vim.key", "Vim: Key", .{
        .category = "Vim",
        .context = state,
        .run = noopCommand,
        .run_with_key_event = handleWildcardKey,
    }));
    const status = try api.window.createStatusEntry("vim.status", "Vim", .{
        .key_handler = .{ .context = state, .handle = handleKey, .reset = resetInteraction },
    });
    state.status = status;
    api.disposables.add(status.disposable());
    const pending = try api.window.createStatusEntry("vim.pending", "Vim Pending Keys", .{ .priority = 49 });
    state.pending = pending;
    api.disposables.add(pending.disposable());
    if (api.keybindings) |keybindings| {
        api.disposables.add(try keybindings.register(.{ .command = "vim.key", .key = "<any>" }));
    }
    api.disposables.add(try api.editors.onDidChangeActiveEditor(.{
        .context = state,
        .callback = activeEditorChanged,
    }));
    state.updateStatus();
}

fn activeEditorChanged(context: *anyopaque, _: ?ITextEditor) void {
    stateFrom(context).updateStatus();
}

fn deactivate(context: *anyopaque) void {
    const state = stateFrom(context);
    state.deinit();
    state.allocator.destroy(state);
}

fn resetInteraction(context: *anyopaque) void {
    const state = stateFrom(context);
    const editor = state.context.editors.activeTextEditor() orelse return;
    const engine = state.engineFor(editor) catch return;
    engine.resetInteractionState();
    state.updateStatus();
}

fn noopCommand(_: *anyopaque) anyerror!void {}

fn handleWildcardKey(context: *anyopaque, event: *const extension_api.KeyInputEvent, _: ?*const std.json.Value) anyerror!bool {
    return handleKey(context, event);
}

fn handleKey(context: *anyopaque, event: *const extension_api.KeyInputEvent) anyerror!bool {
    const state = stateFrom(context);
    const editor = state.context.editors.activeTextEditor() orelse return false;
    const engine = try state.engineFor(editor);
    const consumed = engine.handleKey(event) catch |err| {
        var buffer: [128]u8 = undefined;
        const text = std.fmt.bufPrint(&buffer, "Vim: {s}", .{@errorName(err)}) catch "Vim error";
        state.context.window.setMessage(text);
        state.updateStatus();
        return false;
    };
    state.updateStatus();
    return consumed;
}
