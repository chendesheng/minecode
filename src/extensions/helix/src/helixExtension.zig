// Built-in Helix extension adapter.
//
// This is the only layer that knows both the Helix engine and the built-in
// extension API. The workbench core never imports it; the product composition
// root registers the descriptor.
// Helix's doc_selection_highlights paints the block even when a prompt
// owns the terminal caret. Use the editor's cell cursor for that interval.
const std = @import("std");
const Allocator = std.mem.Allocator;
const extension_api = @import("../../../vs/workbench/api/common/extensionApi.zig");
const modal_adapter = @import("../../../vs/workbench/api/browser/modalHostAdapter.zig");
const helix_engine = @import("../../../vs/editor/contrib/helix/browser/helixEngine.zig");
const HelixEngine = helix_engine.HelixEngine;
const Registers = helix_engine.Registers;
const IExtensionContext = extension_api.IExtensionContext;
const ITextEditor = extension_api.ITextEditor;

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
    pending: ?extension_api.IStatusEntry = null,
    prompt_engine: ?*HelixEngine = null,
    last_engine: ?*HelixEngine = null,
    engines: std.AutoHashMap(*const anyopaque, *HelixEngine),
    registers: Registers,
    active: bool = false,
    mode_key: ?extension_api.IContextKey = null,
    capture_key: ?extension_api.IContextKey = null,

    fn init(allocator: Allocator) HelixExtensionState {
        return .{
            .allocator = allocator,
            .context = undefined,
            .engines = std.AutoHashMap(*const anyopaque, *HelixEngine).init(allocator),
            .registers = Registers.init(allocator),
        };
    }

    fn deinit(self: *HelixExtensionState) void {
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
            self.context.editors.setActiveCursorColors(null) catch {};
        }
        var iterator = self.engines.valueIterator();
        while (iterator.next()) |engine| engine.*.deinit();
        self.engines.deinit();
        self.registers.deinit();
        self.status = null;
    }

    fn engineFor(self: *HelixExtensionState, editor: ITextEditor) !*HelixEngine {
        const key: *const anyopaque = @ptrCast(editor.model);
        if (self.engines.get(key)) |engine| {
            self.last_engine = engine;
            engine.editor = editor;
            return engine;
        }
        const engine = try HelixEngine.init(self.allocator, editor, modal_adapter.window(self.context.window), modal_adapter.commands(self.context.commands), &self.registers);
        errdefer engine.deinit();
        engine.setHistoryService(modal_adapter.history(self.context.history));
        engine.setClipboardService(self.context.clipboard);
        engine.on_structure_message = .{ .context = self, .show = showStructureMessage };
        try self.engines.put(key, engine);
        self.last_engine = engine;
        return engine;
    }

    fn showStructureMessage(context: *anyopaque, message: []const u8) void {
        const self = stateFrom(context);
        if (self.active) if (self.pending) |entry| entry.setText(message);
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
            if (self.mode_key) |key| key.reset();
            if (self.capture_key) |key| key.set(.{ .boolean = false });
            status.setText("");
            pending.setText("");
            self.context.editors.setActiveCursorStyle(null) catch {};
            self.context.editors.setActiveCursorColors(null) catch {};
            return;
        };
        // Active-editor events can arrive while an engine is executing a
        // command that switches panes. Read its mode without rebinding it.
        const engine = self.engines.get(@ptrCast(editor.model));
        const mode = if (engine) |value| value.mode else .normal;
        if (self.mode_key) |key| key.set(.{ .string = if (engine) |value| value.keymapMode() else "normal" });
        if (self.capture_key) |key| key.set(.{ .boolean = if (engine) |value| value.isCommandPrefix() else false });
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

fn activate(context: *anyopaque, api: *const IExtensionContext) anyerror!void {
    const state = stateFrom(context);
    state.context = api.*;
    state.active = true;
    if (api.context_keys) |keys| {
        state.mode_key = try keys.createKey("helix.mode", null);
        state.capture_key = try keys.createKey("keybindingCaptureNextKey", .{ .boolean = false });
    }
    inline for (comptime std.meta.tags(helix_engine.Command)) |command| {
        api.disposables.add(try api.commands.register("helix." ++ @tagName(command), command.label(), .{
            .category = "Helix",
            .context = state,
            .run = struct {
                fn run(ctx: *anyopaque) !void {
                    const extension = stateFrom(ctx);
                    const editor = extension.context.editors.activeTextEditor() orelse return;
                    const engine = try extension.engineFor(editor);
                    defer extension.updateStatus();
                    try engine.executeCommand(command);
                }
            }.run,
        }));
    }
    api.disposables.add(try api.commands.register("helix.key", "Helix: Key", .{
        .category = "Helix",
        .context = state,
        .run = noopCommand,
        .run_with_key_event = handleWildcardKey,
    }));
    const status = try api.window.createStatusEntry("helix.status", "Helix", .{
        .key_handler = .{ .context = state, .handle = handleKey, .reset = resetInteraction },
    });
    state.status = status;
    api.disposables.add(status.disposable());
    const pending = try api.window.createStatusEntry("helix.pending", "Helix Pending Keys", .{ .priority = 49 });
    state.pending = pending;
    api.disposables.add(pending.disposable());
    api.disposables.add(try api.editors.registerSelectionFormatter(formatSelection));
    if (api.keybindings) |keybindings| {
        api.disposables.add(try keybindings.register(.{ .command = "helix.key", .key = "<any>" }));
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
    if (state.last_engine) |engine| {
        if (editor == null or engine.editor.context != editor.?.context) engine.cancelStructure();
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
        const text = std.fmt.bufPrint(&buffer, "Helix: {s}", .{@errorName(err)}) catch "Helix error";
        state.context.window.setMessage(text);
        state.updateStatus();
        return false;
    };
    state.updateStatus();
    return consumed;
}
