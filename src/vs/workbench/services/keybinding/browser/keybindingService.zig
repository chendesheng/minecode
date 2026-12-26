//! Port of `src/vs/workbench/services/keybinding/browser/keybindingService.ts`.
//! Terminal keybinding service on top of the ported
//! `AbstractKeybindingService` (P3 wiring).
//!
//! The workbench-global shortcuts now go through the upstream dispatch path
//! (resolver + context + notification + command execution) instead of the
//! `TuiKeybindings` id-dispatch host. Terminal adaptations: the shared root
//! and scoped context key services, a no-op notification service (no status bar for chord hints
//! here), `Ctrl` as the command modifier on every host (terminals never
//! deliver Cmd, so `CtrlCmd` rules resolve as Ctrl even on macOS), `Alt` as the
//! only meta-like modifier, and no timers. Keys arrive as browser-shaped
//! `KeyboardEvent`s and go through the ported `StandardKeyboardEvent`; paste
//! text bypasses keybinding dispatch.
const std = @import("std");
const Allocator = std.mem.Allocator;
const ui = @import("ui");
const input = ui.input;
const event_mod = @import("../../../../base/common/event.zig");
const Editor = @import("../../../../editor/browser/widget/codeEditor/codeEditorWidgetTerminal.zig").Editor;
const KeybindingDispatch = @import("../../../../editor/browser/services/keybindingDispatch.zig").KeybindingDispatch;
const CodeEditors = @import("../../../../editor/browser/services/codeEditorService.zig").ICodeEditorService;
const UserKeybindingsLoader = @import("userKeybindings.zig").UserKeybindingsLoader;
const keyboard_event = @import("../../../../base/browser/keyboardEvent.zig");
const getContext = @import("../../../../platform/contextkey/browser/contextKeyService.zig").getContext;
const platform = @import("../../../../base/common/platform.zig");
const key_codes = @import("../../../../base/common/keyCodes.zig");
const key_bindings = @import("../../../../base/common/keybindings.zig");
const contextkey = @import("../../../../platform/contextkey/common/contextkey.zig");
const registry_module = @import("../../../../platform/keybinding/common/keybindingsRegistry.zig");
const resolver_module = @import("../../../../platform/keybinding/common/keybindingResolver.zig");
const keybinding_io = @import("../common/keybindingIO.zig");
const item_module = @import("../../../../platform/keybinding/common/resolvedKeybindingItem.zig");
const us_module = @import("../../../../platform/keybinding/common/usLayoutResolvedKeybinding.zig");
const notification_mod = @import("../../../../platform/notification/common/notification.zig");
const abstract_mod = @import("../../../../platform/keybinding/common/abstractKeybindingService.zig");
const keybinding_mod = @import("../../../../platform/keybinding/common/keybinding.zig");

const ResolvedKeybindingItem = item_module.ResolvedKeybindingItem;
const USLayoutResolvedKeybinding = us_module.USLayoutResolvedKeybinding;
const AbstractKeybindingService = abstract_mod.AbstractKeybindingService;

/// Operating system used to resolve bindings inside the terminal host.
///
/// Upstream maps `CtrlCmd` to Meta on macOS, which is right for the browser
/// workbench but unreachable from a terminal: terminals only deliver Ctrl
/// (Alt arrives as an ESC prefix, never Cmd). Resolving with Linux semantics
/// on macOS keeps every `CtrlCmd` rule on Ctrl, matching the shortcuts the TUI
/// documents. The registry also selects platform-specific rule variants from
/// this value, so macOS uses the Ctrl-based (Linux) variants too.
pub fn bindingOS() platform.OperatingSystem {
    return switch (platform.OS) {
        .Macintosh => .Linux,
        else => platform.OS,
    };
}

pub const Options = struct {
    rules: []const registry_module.IKeybindingRule,
    contributions: ?*const registry_module.KeybindingsRegistry = null,
    executor: abstract_mod.CommandExecutor,
    /// Shared workbench context key service. When null the service owns one
    /// (tests and standalone hosts).
    context: ?*contextkey.ContextKeyService = null,
    /// User-keybinding overrides, including `-command` removal entries. The
    /// resolver borrows the items (not the pointer slice) for its lifetime.
    overrides: []const *const ResolvedKeybindingItem = &.{},
};

/// Port of _registerKeyListeners and _getResolver. The window subscription
/// survives user keybinding changes. The terminal caches the resolved items
/// together with their dispatch service because they share arena storage.
pub const WindowKeybindings = struct {
    window: *ui.Window,
    context: *anyopaque,
    defaults: []const registry_module.IKeybindingRule,
    report_failure: *const fn (*anyopaque, anyerror) void,
    current: ?*KeybindingService = null,
    allocator: Allocator,
    users: *UserKeybindingsLoader,
    context_keys: *contextkey.ContextKeyService,
    commands: *@import("../../../browser/commands.zig").CommandRegistry,
    editors: *const CodeEditors,
    editor_shortcuts: ?struct {
        context: *anyopaque,
        lookup: *const fn (*anyopaque, []const u8) anyerror!?key_bindings.ResolvedKeybinding,
    } = null,
    editor_defaults: registry_module.KeybindingsRegistry,
    editor_resolver: ?*KeybindingService = null,
    target: ?*Editor = null,
    command_listener: ?event_mod.SignalSubscription = null,
    user_listener: ?event_mod.SignalSubscription = null,
    on_did_update_keybindings: event_mod.Emitter(void),

    pub fn registerKeyListeners(self: *WindowKeybindings) !void {
        _ = try self.on_did_update_keybindings.listen(self.window, onDidUpdateKeybindings);
        self.user_listener = try self.users.on_did_change.listenDisposable(self, onUserKeybindingsChanged);
        try self.window.addEventListener(.{ .context = self, .key_down = onKeyDown });
    }

    pub fn deinit(self: *WindowKeybindings) void {
        _ = self.window.removeEventListener(.{ .context = self, .key_down = onKeyDown });
        if (self.command_listener) |listener| listener.dispose();
        if (self.user_listener) |listener| listener.dispose();
        self.on_did_update_keybindings.deinit();
        self.clearResolvers();
        self.editor_defaults.deinit();
    }

    fn onDidUpdateKeybindings(_: void, window: *ui.Window) !void {
        window.requestPresentation();
    }

    fn onCommandsChanged(id: []const u8, self: *WindowKeybindings) !void {
        if (self.current == null) return;
        const bindings = self.users.current orelse return;
        for (bindings.userItems()) |item| {
            if (std.mem.eql(u8, item.command orelse continue, id)) return self.updateResolver();
        }
    }

    fn onUserKeybindingsChanged(_: void, self: *WindowKeybindings) !void {
        try self.updateResolver();
    }

    pub fn updateResolver(self: *WindowKeybindings) !void {
        self.clearResolvers();
        try self.on_did_update_keybindings.fire({});
    }

    fn clearResolvers(self: *WindowKeybindings) void {
        if (self.current) |service| service.deinit();
        self.current = null;
        if (self.editor_resolver) |service| service.deinit();
        self.editor_resolver = null;
    }

    /// Editor defaults execute against the event target after focused widgets
    /// have had their chance. User additions participate in window dispatch.
    /// Removals also suppress editor defaults in this terminal-specific scope.
    pub fn getEditorResolver(self: *WindowKeybindings) !*KeybindingService {
        if (self.editor_resolver) |service| return service;
        self.users.ensureLoaded() catch {};
        const service = try KeybindingService.initWithOptions(self.allocator, .{
            .rules = &.{},
            .contributions = &self.editor_defaults,
            .context = self.context_keys,
            .executor = .{ .context = self, .execute = executeEditorCommand },
            .overrides = self.users.removals(),
        });
        self.editor_resolver = service;
        return service;
    }

    pub fn interface(self: *WindowKeybindings) KeybindingDispatch {
        return .{
            .context = self,
            .dispatch = dispatchEditor,
            .soft_dispatch = softDispatchEditor,
            .inline_completion_key = dispatchInlineCompletion,
            .lookup = lookupEditor,
        };
    }

    fn executeEditorCommand(ctx: *anyopaque, command_id: []const u8) !void {
        const self: *WindowKeybindings = @ptrCast(@alignCast(ctx));
        const editor = self.target orelse Editor.fromInterface(self.editors.getFocusedCodeEditor()) orelse return;
        if (try editor.executeShortcutCommand(command_id)) return;
        try self.commands.execute(command_id);
    }

    fn dispatchEditor(ctx: *anyopaque, target: *anyopaque, event: input.KeyEvent) !bool {
        const self: *WindowKeybindings = @ptrCast(@alignCast(ctx));
        const previous = self.target;
        self.target = @ptrCast(@alignCast(target));
        defer self.target = previous;
        return (try self.getEditorResolver()).dispatch(event);
    }

    fn lookupEditor(ctx: *anyopaque, allocator: Allocator, command_id: []const u8) !?key_bindings.ResolvedKeybinding {
        const self: *WindowKeybindings = @ptrCast(@alignCast(ctx));
        return (try self.getEditorResolver()).service.lookupKeybinding(allocator, command_id, false);
    }

    /// Both scopes are lazy. Labels borrow the resolved binding until the
    /// next resolver update, including user overrides and removals.
    pub fn lookupKeybinding(self: *WindowKeybindings, allocator: Allocator, id: []const u8) !?key_bindings.ResolvedKeybinding {
        const bindings = try self.get();
        if (try bindings.service.lookupKeybinding(allocator, id, false)) |binding| return binding;
        const shortcuts = self.editor_shortcuts orelse return null;
        return shortcuts.lookup(shortcuts.context, id);
    }

    pub fn commandLabels(self: *WindowKeybindings) keybinding_mod.CommandKeybindingLabels {
        return .{ .context = self, .lookup = lookupCommandLabel };
    }

    fn lookupCommandLabel(context: ?*anyopaque, id: []const u8) ?[]const u8 {
        const self: *WindowKeybindings = @ptrCast(@alignCast(context orelse return null));
        const binding = (self.lookupKeybinding(self.allocator, id) catch return null) orelse return null;
        return binding.getLabel();
    }

    fn softDispatchEditor(ctx: *anyopaque, event: input.KeyEvent) ?resolver_module.ResolutionResult {
        const self: *WindowKeybindings = @ptrCast(@alignCast(ctx));
        return self.softDispatch(event);
    }

    fn isInlineCompletionCommand(command_id: []const u8) bool {
        return std.mem.eql(u8, command_id, "editor.action.inlineSuggest.commit") or
            std.mem.eql(u8, command_id, "editor.action.inlineSuggest.commitAlternativeAction") or
            std.mem.eql(u8, command_id, "editor.action.inlineSuggest.jump");
    }

    fn dispatchInlineCompletion(ctx: *anyopaque, event: input.KeyEvent) bool {
        const self: *WindowKeybindings = @ptrCast(@alignCast(ctx));
        const service = self.get() catch return false;
        const result = service.softDispatch(event);
        const command_id = result.commandId orelse return false;
        if (!isInlineCompletionCommand(command_id)) return false;
        return service.dispatch(event);
    }

    pub fn softDispatch(self: *WindowKeybindings, event: input.KeyEvent) ?resolver_module.ResolutionResult {
        return (self.get() catch return null).softDispatch(event);
    }

    pub fn resolveKey(ctx: *anyopaque, event: input.KeyEvent) ?resolver_module.ResultKind {
        return (softDispatchEditor(ctx, event) orelse return null).kind;
    }

    pub fn inChordMode(self: *WindowKeybindings) bool {
        return (self.get() catch return false).inChordMode();
    }

    pub fn get(self: *WindowKeybindings) !*KeybindingService {
        if (self.current) |service| return service;
        if (self.command_listener == null) {
            self.command_listener = try self.commands.on_did_change_commands.listenDisposable(self, onCommandsChanged);
        }
        const overrides = try self.users.filteredOverrides(self, isKnownCommand);
        defer self.users.allocator.free(overrides);
        const service = try KeybindingService.initWithOptions(self.allocator, .{
            .rules = self.defaults,
            .contributions = &self.commands.bindings,
            .executor = .{ .context = self, .execute = executeCommand, .execute_with_args = executeWithArgs },
            .context = self.context_keys,
            .overrides = overrides,
        });
        self.current = service;
        return service;
    }

    fn isKnownCommand(ctx: *anyopaque, id: []const u8) bool {
        const self: *WindowKeybindings = @ptrCast(@alignCast(ctx));
        if (self.commands.get(id) != null) return true;
        for (self.defaults) |rule| {
            if (std.mem.eql(u8, rule.id, id)) return true;
        }
        return false;
    }

    fn executeCommand(ctx: *anyopaque, id: []const u8) !void {
        const self: *WindowKeybindings = @ptrCast(@alignCast(ctx));
        try self.commands.execute(id);
    }

    fn executeWithArgs(ctx: *anyopaque, id: []const u8, args: ?*const std.json.Value) !void {
        const self: *WindowKeybindings = @ptrCast(@alignCast(ctx));
        const value = args orelse return executeCommand(ctx, id);
        const command = self.commands.get(id) orelse return error.UnknownCommand;
        try command.executeJson(self.allocator, &.{value.*});
    }

    /// The read-only defaults document includes both terminal dispatch scopes.
    pub fn defaultKeybindingsContent(ctx: *anyopaque, allocator: Allocator) ![]u8 {
        const self: *WindowKeybindings = @ptrCast(@alignCast(ctx));
        const global = try self.get();
        const editor = try self.getEditorResolver();
        var items: std.ArrayList(*ResolvedKeybindingItem) = .empty;
        defer items.deinit(allocator);
        try items.appendSlice(allocator, global.items.items);
        try items.appendSlice(allocator, editor.items.items);
        return keybinding_io.writeDefaultKeybindings(allocator, items.items);
    }

    fn onKeyDown(ctx: ?*anyopaque, event: *ui.KeyEvent) void {
        if (event.default_prevented or event.from_paste) return;
        const self: *WindowKeybindings = @ptrCast(@alignCast(ctx.?));
        const service = self.get() catch |err| return self.report_failure(self.context, err);
        if (service.dispatch(event.*)) event.preventDefault();
    }
};

pub const KeybindingService = struct {
    allocator: Allocator,
    arena: std.heap.ArenaAllocator,
    context: *contextkey.ContextKeyService,
    owns_context: bool,
    noop_notification: notification_mod.NoOpNotification = .{},
    commands: abstract_mod.CommandExecutor,
    items: std.ArrayList(*ResolvedKeybindingItem),
    resolved: std.ArrayList(*USLayoutResolvedKeybinding),
    resolver: resolver_module.KeybindingResolver,
    service: AbstractKeybindingService,
    last_command: ?[]const u8 = null,
    // Commands may activate an extension and invalidate this very resolver.
    references: usize = 1,

    pub fn init(allocator: Allocator, rules: []const registry_module.IKeybindingRule, executor: abstract_mod.CommandExecutor) !*KeybindingService {
        return initWithOptions(allocator, .{ .rules = rules, .executor = executor });
    }

    pub fn initWithOptions(allocator: Allocator, options: Options) !*KeybindingService {
        const self = try allocator.create(KeybindingService);
        errdefer allocator.destroy(self);

        var registry = registry_module.KeybindingsRegistry.init(allocator);
        defer registry.deinit();
        for (options.rules) |rule| {
            _ = try registry.registerKeybindingRule(rule);
        }
        if (options.contributions) |contributions| {
            var rules_iter = contributions.rulesIterator();
            while (rules_iter.next()) |entry| _ = try registry.registerKeybindingRule(entry.rule);
        }
        // Decode the rules for the terminal's modifier model, not the host
        // GUI's. `getDefaultKeybindingsForOS` re-decodes the registered rules
        // with the requested OS; the registry's own items are unused here.
        const registry_items = try registry.getDefaultKeybindingsForOS(allocator, bindingOS());
        defer registry_module.deinitKeybindings(allocator, registry_items);

        const context = if (options.context) |shared|
            shared
        else blk: {
            const created = try allocator.create(contextkey.ContextKeyService);
            created.* = contextkey.ContextKeyService.init(allocator);
            break :blk created;
        };
        self.* = .{
            .allocator = allocator,
            .arena = std.heap.ArenaAllocator.init(allocator),
            .context = context,
            .owns_context = options.context == null,
            .commands = options.executor,
            .items = .empty,
            .resolved = .empty,
            .resolver = undefined,
            .service = undefined,
        };

        for (registry_items) |item| {
            const keybinding = item.keybinding orelse continue;
            const resolved_value = (try USLayoutResolvedKeybinding.resolveKeybinding(allocator, keybinding, bindingOS())) orelse continue;
            const held = try allocator.create(USLayoutResolvedKeybinding);
            held.* = resolved_value;
            try self.resolved.append(self.allocator, held);
            const entry = try allocator.create(ResolvedKeybindingItem);
            entry.* = try ResolvedKeybindingItem.init(
                allocator,
                held.interface(),
                item.command,
                item.commandArgs,
                item.when,
                true,
                item.extensionId,
                item.isBuiltinExtension,
                false,
            );
            try self.items.append(self.allocator, entry);
        }
        const item_ptrs = try self.arena.allocator().alloc(*const ResolvedKeybindingItem, self.items.items.len);
        for (self.items.items, 0..) |item, index| item_ptrs[index] = item;
        self.resolver = try resolver_module.KeybindingResolver.init(allocator, item_ptrs, options.overrides);

        self.service = AbstractKeybindingService.init(
            allocator,
            self.context.interface(),
            .{ .context = self, .execute = executeCommand, .execute_with_args = executeWithArgs },
            notificationService(self),
            &self.resolver,
            self,
            resolveEvent,
            resolveKeybinding,
            resolveUserBinding,
            hasFocus,
        );
        return self;
    }

    pub fn deinit(self: *KeybindingService) void {
        self.references -= 1;
        if (self.references != 0) return;
        self.service.deinit();
        self.resolver.deinit();
        for (self.items.items) |item| {
            item.deinit(self.allocator);
            self.allocator.destroy(item);
        }
        self.items.deinit(self.allocator);
        for (self.resolved.items) |resolved| {
            resolved.deinit();
            self.allocator.destroy(resolved);
        }
        self.resolved.deinit(self.allocator);
        if (self.owns_context) {
            self.context.deinit();
            self.allocator.destroy(self.context);
        }
        self.arena.deinit();
        self.allocator.destroy(self);
    }

    /// Dispatches a decoded terminal key. Returns whether the key was consumed.
    pub fn dispatch(self: *KeybindingService, event: input.KeyEvent) bool {
        self.references += 1;
        defer self.deinit();
        self.last_command = null;
        // Paste content is text input, never a key press.
        if (event.from_paste) return false;
        const keyboard = keyboard_event.StandardKeyboardEvent.init(event.asKeyboardEvent());
        const prevented = self.service.dispatchEventInContext(keyboard.interface(), getContext(self.context, event.target));
        return prevented or self.last_command != null or self.service.inChordMode();
    }

    /// True while a multi-chord keybinding is partially typed. Hosts that
    /// forward keys around the service (the breadcrumb picker) use this to let
    /// the service finish or cancel the chord before the widget sees the key.
    pub fn inChordMode(self: *const KeybindingService) bool {
        return self.service.inChordMode();
    }

    /// Resolve the same key without consuming a chord or executing a command.
    pub fn softDispatch(self: *KeybindingService, event: input.KeyEvent) @import("../../../../platform/keybinding/common/keybindingResolver.zig").ResolutionResult {
        const resolver = @import("../../../../platform/keybinding/common/keybindingResolver.zig");
        if (event.from_paste) return resolver.no_matching_kb;
        const keyboard = keyboard_event.StandardKeyboardEvent.init(event.asKeyboardEvent());
        if (keyboard.key_code == .KEY_IN_COMPOSITION or key_codes.isModifierKey(keyboard.key_code)) return resolver.no_matching_kb;
        // A lookup only needs the dispatch string. Keep it local to the event
        // instead of allocating labels and retaining them in the service arena.
        const chord = (USLayoutResolvedKeybinding.getDispatchStr(self.allocator, keyboard.toKeyCodeChord()) catch return resolver.no_matching_kb) orelse return resolver.no_matching_kb;
        defer self.allocator.free(chord);
        return self.service.softDispatchChordInContext(self.allocator, chord, getContext(self.context, event.target)) catch resolver.no_matching_kb;
    }

    /// Upstream `WorkbenchKeybindingService.getDefaultKeybindingsContent` for
    /// this host's defaults. The terminal workbench concatenates the global
    /// and editor hosts before opening the read-only JSON view.
    pub fn getDefaultKeybindingsContent(self: *KeybindingService, allocator: Allocator) ![]u8 {
        const items = try allocator.alloc(*ResolvedKeybindingItem, self.items.items.len);
        defer allocator.free(items);
        for (self.items.items, 0..) |item, index| items[index] = item;
        return keybinding_io.writeDefaultKeybindings(allocator, items);
    }

    pub fn lastCommand(self: *const KeybindingService) ?[]const u8 {
        return self.last_command;
    }

    fn executeWithArgs(context: *anyopaque, id: []const u8, args: ?*const std.json.Value) !void {
        const self: *KeybindingService = @ptrCast(@alignCast(context));
        const execute = self.commands.execute_with_args orelse return executeCommand(context, id);
        self.last_command = id;
        try execute(self.commands.context, id, args);
    }

    fn executeCommand(context: *anyopaque, command_id: []const u8) anyerror!void {
        const self: *KeybindingService = @ptrCast(@alignCast(context));
        self.last_command = command_id;
        try self.commands.execute(self.commands.context, command_id);
    }

    fn resolveEvent(context: *anyopaque, _: Allocator, event: keybinding_mod.IKeyboardEvent) anyerror!?key_bindings.ResolvedKeybinding {
        const self: *KeybindingService = @ptrCast(@alignCast(context));
        const allocator = self.arena.allocator();
        var encoded: u32 = @intCast(@backingInt(event.key_code));
        if (event.ctrl) encoded |= key_codes.KeyMod.CtrlCmd;
        if (event.shift) encoded |= key_codes.KeyMod.Shift;
        if (event.alt) encoded |= key_codes.KeyMod.Alt;
        const resolved = (try USLayoutResolvedKeybinding.resolveKeybinding(allocator, .{ .chords = &.{.{ .key_code = .{
            .ctrl_key = event.ctrl,
            .shift_key = event.shift,
            .alt_key = event.alt,
            .meta_key = false,
            .key_code = event.key_code,
        } }} }, bindingOS())) orelse return null;
        const held = try allocator.create(USLayoutResolvedKeybinding);
        held.* = resolved;
        return held.interface();
    }

    fn resolveKeybinding(context: *anyopaque, _: Allocator, keybinding: key_bindings.Keybinding) anyerror![]key_bindings.ResolvedKeybinding {
        const self: *KeybindingService = @ptrCast(@alignCast(context));
        const allocator = self.arena.allocator();
        var resolved = (try USLayoutResolvedKeybinding.resolveKeybinding(allocator, keybinding, bindingOS())) orelse return &.{};
        const result = try allocator.alloc(key_bindings.ResolvedKeybinding, 1);
        result[0] = resolved.interface();
        return result;
    }

    fn resolveUserBinding(_: *anyopaque, _: Allocator, _: []const u8) anyerror![]key_bindings.ResolvedKeybinding {
        return &.{};
    }

    fn hasFocus(_: *anyopaque) bool {
        return true;
    }
};

// The browser-shaped source event and the faithful `StandardKeyboardEvent`
// live in `src/vs/base/browser/keyboardEvent.zig`; the service above only
// adapts its ported platform event shape.

fn notificationService(service: *KeybindingService) notification_mod.INotificationService {
    return .{
        .context = &service.noop_notification,
        .notify_fn = noopNotify,
        .info_fn = noopMessage,
        .warn_fn = noopMessage,
        .error_fn = noopMessage,
        .prompt_fn = noopPrompt,
        .status_fn = noopStatus,
    };
}

fn noopNotify(context: *anyopaque, _: notification_mod.INotification) notification_mod.INotificationHandle {
    const noop: *notification_mod.NoOpNotification = @ptrCast(@alignCast(context));
    return noop.interface();
}
fn noopMessage(_: *anyopaque, _: notification_mod.NotificationMessage) void {}
fn noopPrompt(context: *anyopaque, _: @import("../../../../base/common/severity.zig").Severity, _: notification_mod.NotificationMessage, _: []const notification_mod.IPromptChoice, _: ?notification_mod.IPromptOptions) notification_mod.INotificationHandle {
    const noop: *notification_mod.NoOpNotification = @ptrCast(@alignCast(context));
    return noop.interface();
}
fn noopStatus(context: *anyopaque, _: notification_mod.NotificationMessage, _: ?notification_mod.IStatusMessageOptions) notification_mod.IStatusHandle {
    return .{ .context = context, .close_fn = noopClose };
}
fn noopClose(_: *anyopaque) void {}

test "keybinding service dispatches single and multi-chord bindings" {
    const allocator = std.testing.allocator;
    const State = struct {
        calls: usize = 0,
        fn execute(context: *anyopaque, _: []const u8) anyerror!void {
            const state: *@This() = @ptrCast(@alignCast(context));
            state.calls += 1;
        }
    };
    var state = State{};

    var registry = @import("../../../../platform/keybinding/common/keybindingsRegistry.zig").KeybindingsRegistry.init(allocator);
    defer registry.deinit();

    const rules = [_]@import("../../../../platform/keybinding/common/keybindingsRegistry.zig").IKeybindingRule{
        .{ .id = "test.single", .weight = 200, .bindings = .{ .primary = key_codes.KeyMod.CtrlCmd | @backingInt(key_codes.KeyCode.KeyA) } },
        .{ .id = "test.chord", .weight = 200, .bindings = .{ .primary = key_codes.KeyChord(key_codes.KeyMod.CtrlCmd | @backingInt(key_codes.KeyCode.KeyK), key_codes.KeyMod.CtrlCmd | @backingInt(key_codes.KeyCode.KeyI)) } },
    };

    const service = try KeybindingService.init(allocator, &rules, .{ .context = &state, .execute = State.execute });
    defer service.deinit();

    const single = input.KeyEvent{ .key = .{ .char = 'a' }, .mods = .{ .ctrl = true } };
    try std.testing.expect(service.dispatch(single));
    try std.testing.expectEqual(@as(usize, 1), state.calls);

    const first = input.KeyEvent{ .key = .{ .char = 'k' }, .mods = .{ .ctrl = true } };
    try std.testing.expect(service.dispatch(first));
    try std.testing.expectEqual(@as(usize, 1), state.calls);
    try std.testing.expect(service.service.inChordMode());

    const second = input.KeyEvent{ .key = .{ .char = 'i' }, .mods = .{ .ctrl = true } };
    try std.testing.expect(service.dispatch(second));
    try std.testing.expectEqual(@as(usize, 2), state.calls);

    const unmatched = input.KeyEvent{ .key = .{ .char = 'j' }, .mods = .{ .ctrl = true } };
    try std.testing.expect(!service.dispatch(unmatched));
}
