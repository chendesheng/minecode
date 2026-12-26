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
const keybinding_parser = @import("../../../../base/common/keybindingParser.zig");
const configuration = @import("../../../../platform/configuration/common/configuration.zig");
const extension_points = @import("../../extensions/common/extensionsRegistry.zig");
const support_sort = @import("../../../../../support/sort.zig");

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
    wildcard_dispatch_depth: u32 = 0,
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
            .dispatch_wildcard = dispatchWildcardEditor,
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

    fn isReservedModalWindowCommand(command_id: []const u8) bool {
        return std.mem.eql(u8, command_id, "workbench.action.quit") or
            std.mem.eql(u8, command_id, "workbench.action.quickOpen") or
            std.mem.eql(u8, command_id, "workbench.action.showCommands");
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
            .executor = .{
                .context = self,
                .execute = executeCommand,
                .execute_with_args = executeWithArgs,
                .execute_with_wildcard = executeWithWildcard,
            },
            .context = self.context_keys,
            .overrides = overrides,
        });
        self.current = service;
        return service;
    }

    fn isKnownCommand(ctx: *anyopaque, id: []const u8) bool {
        const self: *WindowKeybindings = @ptrCast(@alignCast(ctx));
        if (self.commands.get(id) != null) return true;
        for (self.commands.bindings.extension_items.items) |item| if (item.command) |command| {
            if (std.mem.eql(u8, command, id)) return true;
        };
        for (self.commands.bindings.builtin_extension_items.items) |item| if (item.command) |command| {
            if (std.mem.eql(u8, command, id)) return true;
        };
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

    fn executeWithWildcard(ctx: *anyopaque, id: []const u8, args: ?*const std.json.Value, payload: ?*const anyopaque) !bool {
        const self: *WindowKeybindings = @ptrCast(@alignCast(ctx));
        const command = self.commands.get(id) orelse return false;
        const trigger = @import("../../../../platform/commands/common/commands.zig").KeybindingTrigger{
            .event = payload,
            .args = args,
        };
        if (command.run_with_keybinding_trigger) |run| return run(command.context, trigger);
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const wrapper = try wildcardTriggerJson(arena.allocator(), payload, args);
        try command.executeJson(arena.allocator(), &.{wrapper});
        return true;
    }

    fn dispatchWildcardEditor(ctx: *anyopaque, _: *anyopaque, event: input.KeyEvent) bool {
        const self: *WindowKeybindings = @ptrCast(@alignCast(ctx));
        if (self.wildcard_dispatch_depth != 0) return false;
        self.wildcard_dispatch_depth += 1;
        defer self.wildcard_dispatch_depth -|= 1;
        const service = self.get() catch |err| {
            self.report_failure(self.context, err);
            return false;
        };
        return service.dispatchWildcard(event);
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
        const was_in_chord = service.inChordMode();
        if (!was_in_chord) {
            const active = self.editors.getFocusedCodeEditor() orelse self.editors.getActiveCodeEditor();
            if (active) |control| if (Editor.fromInterface(control)) |editor| {
                const captures_next_key = switch (self.context_keys.getValue("keybindingCaptureNextKey")) {
                    .boolean => |value| value,
                    else => false,
                };
                if (editor.hasTextFocus() and captures_next_key) {
                    // A modal prefix/argument owns this key. Keep the
                    // workbench's reserved window escapes reachable.
                    if (service.softDispatch(event.*).commandId) |id| {
                        if (isReservedModalWindowCommand(id)) {
                            if (service.dispatch(event.*)) event.preventDefault();
                            return;
                        }
                    }
                    return;
                }
            };
        }
        const consumed = service.dispatch(event.*);
        // Canceling a pending chord consumes the terminating key; it must not
        // fall through to editor defaults or modal extension keymaps.
        if (consumed or was_in_chord) event.preventDefault();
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
        const DefaultSource = struct {
            keybinding: key_bindings.Keybinding,
            command: ?[]const u8,
            command_args: ?*const std.json.Value,
            when: ?*const contextkey.Expr,
            weight1: i64,
            weight2: i64,
            extension_id: ?[]const u8,
            is_builtin_extension: bool,
        };
        var sources: std.ArrayList(DefaultSource) = .empty;
        defer sources.deinit(allocator);
        for (registry_items) |item| {
            const keybinding = item.keybinding orelse continue;
            try sources.append(allocator, .{
                .keybinding = keybinding,
                .command = item.command,
                .command_args = item.commandArgs,
                .when = item.when,
                .weight1 = item.weight1,
                .weight2 = item.weight2,
                .extension_id = item.extensionId,
                .is_builtin_extension = item.isBuiltinExtension,
            });
        }
        if (options.contributions) |contributions| {
            for (contributions.extension_items.items) |item| {
                const keybinding = item.keybinding orelse continue;
                try sources.append(allocator, .{
                    .keybinding = keybinding,
                    .command = item.command,
                    .command_args = item.commandArgs,
                    .when = item.when,
                    .weight1 = item.weight1,
                    .weight2 = item.weight2,
                    .extension_id = item.extensionId,
                    .is_builtin_extension = item.isBuiltinExtension,
                });
            }
            for (contributions.builtin_extension_items.items) |item| {
                const keybinding = item.keybinding orelse continue;
                try sources.append(allocator, .{
                    .keybinding = keybinding,
                    .command = item.command,
                    .command_args = item.commandArgs,
                    .when = item.when,
                    .weight1 = item.weight1,
                    .weight2 = item.weight2,
                    .extension_id = item.extensionId,
                    .is_builtin_extension = item.isBuiltinExtension,
                });
            }
        }
        support_sort.stable(DefaultSource, sources.items, {}, struct {
            fn lessThan(_: void, a: DefaultSource, b: DefaultSource) bool {
                if (a.weight1 != b.weight1) return a.weight1 < b.weight1;
                if (a.command != null and b.command != null) {
                    const order = std.mem.order(u8, a.command.?, b.command.?);
                    if (order != .eq) return order == .lt;
                }
                if (a.weight2 != b.weight2) return a.weight2 < b.weight2;
                return false;
            }
        }.lessThan);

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

        for (sources.items) |item| {
            const entry = try allocator.create(ResolvedKeybindingItem);
            if (item.keybinding.chords.len == 1 and item.keybinding.chords[0] == .any) {
                entry.* = try ResolvedKeybindingItem.initWildcard(
                    allocator,
                    item.command,
                    item.command_args,
                    item.when,
                    true,
                    item.extension_id,
                    item.is_builtin_extension,
                );
                try self.items.append(self.allocator, entry);
                continue;
            }
            const resolved_value = (try USLayoutResolvedKeybinding.resolveKeybinding(allocator, item.keybinding, bindingOS())) orelse {
                allocator.destroy(entry);
                continue;
            };
            const held = try allocator.create(USLayoutResolvedKeybinding);
            held.* = resolved_value;
            try self.resolved.append(self.allocator, held);
            entry.* = try ResolvedKeybindingItem.init(
                allocator,
                held.interface(),
                item.command,
                item.command_args,
                item.when,
                true,
                item.extension_id,
                item.is_builtin_extension,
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
            .{
                .context = self,
                .execute = executeCommand,
                .execute_with_args = executeWithArgs,
                .execute_with_wildcard = executeWithWildcardService,
            },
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

    /// Dispatches a Minecode-only `<any>` wildcard binding after editor
    /// contributions and concrete keybindings have declined the key.
    pub fn dispatchWildcard(self: *KeybindingService, event: input.KeyEvent) bool {
        self.references += 1;
        defer self.deinit();
        if (event.from_paste) return false;
        const keyboard = keyboard_event.StandardKeyboardEvent.init(event.asKeyboardEvent());
        if (keyboard.key_code == .KEY_IN_COMPOSITION or key_codes.isModifierKey(keyboard.key_code)) return false;
        if (self.service.inChordMode()) return false;
        var key = event;
        self.last_command = null;
        return self.service.dispatchWildcardEvent(getContext(self.context, event.target), @ptrCast(&key));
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

fn executeWithWildcardService(context: *anyopaque, id: []const u8, args: ?*const std.json.Value, payload: ?*const anyopaque) !bool {
    const self: *KeybindingService = @ptrCast(@alignCast(context));
    self.last_command = id;
    const execute = self.commands.execute_with_wildcard orelse return false;
    return execute(self.commands.context, id, args, payload);
}

/// JSON contract for ordinary (non-built-in) commands matched by an `<any>`
/// binding: one object containing the binding's static args and decoded key.
pub fn wildcardTriggerJson(allocator: Allocator, payload: ?*const anyopaque, args: ?*const std.json.Value) !std.json.Value {
    var object = std.json.ObjectMap{};
    try object.put(allocator, "args", if (args) |value| try configuration.cloneValue(allocator, value.*) else .null);
    const key_object = if (payload) |opaque_payload| blk: {
        const event: *const input.KeyEvent = @ptrCast(@alignCast(opaque_payload));
        var key = std.json.ObjectMap{};
        try key.put(allocator, "key", .{ .string = @tagName(event.key) });
        switch (event.key) {
            .char => |codepoint| {
                var buffer: [4]u8 = undefined;
                const encoded_len = std.unicode.utf8Encode(codepoint, &buffer) catch 0;
                try key.put(allocator, "char", .{ .string = try allocator.dupe(u8, buffer[0..encoded_len]) });
            },
            .text => |text| try key.put(allocator, "text", .{ .string = text }),
            else => {},
        }
        var mods = std.json.ObjectMap{};
        try mods.put(allocator, "ctrl", .{ .bool = event.mods.ctrl });
        try mods.put(allocator, "shift", .{ .bool = event.mods.shift });
        try mods.put(allocator, "alt", .{ .bool = event.mods.alt });
        try key.put(allocator, "mods", .{ .object = mods });
        try key.put(allocator, "from_paste", .{ .bool = event.from_paste });
        break :blk std.json.Value{ .object = key };
    } else std.json.Value.null;
    try object.put(allocator, "key", key_object);
    return .{ .object = object };
}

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

/// Extension point handler for manifest `contributes.keybindings`.
///
/// Mirrors `WorkbenchKeybindingService`'s keybindings extension point:
/// built-in extensions receive `BuiltinExtension + index`, other extensions
/// `ExternalExtension + index`, command preconditions are combined with the
/// manifest `when` clause, and replacing the user snapshot rebuilds the
/// window resolver.
pub const ExtensionKeybindings = struct {
    allocator: Allocator,
    commands: *@import("../../../browser/commands.zig").CommandRegistry,
    window_keybindings: *WindowKeybindings,
    arena: std.heap.ArenaAllocator,

    pub fn init(
        allocator: Allocator,
        commands: *@import("../../../browser/commands.zig").CommandRegistry,
        window_keybindings: *WindowKeybindings,
    ) ExtensionKeybindings {
        return .{
            .allocator = allocator,
            .commands = commands,
            .window_keybindings = window_keybindings,
            .arena = std.heap.ArenaAllocator.init(allocator),
        };
    }

    pub fn deinit(self: *ExtensionKeybindings) void {
        self.arena.deinit();
    }

    pub fn register(self: *ExtensionKeybindings, points: *extension_points.ExtensionsRegistry) !@import("../../../../base/common/lifecycle.zig").IDisposable {
        const point = points.getExtensionPoint("keybindings") orelse try points.registerExtensionPoint("keybindings");
        return point.setHandler(.{ .context = self, .handle = handleExtensionKeybindings });
    }

    fn handleExtensionKeybindings(context: *anyopaque, users: []const extension_points.ExtensionPointUser, _: extension_points.ExtensionPointUserDelta) !void {
        const self: *ExtensionKeybindings = @ptrCast(@alignCast(context));
        var new_arena = std.heap.ArenaAllocator.init(self.allocator);
        const a = new_arena.allocator();
        var committed = false;
        var rules: std.ArrayList(registry_module.IExtensionKeybindingRule) = .empty;
        var parsed_keybindings: std.ArrayList(key_bindings.Keybinding) = .empty;
        const chord_allocator = self.commands.bindings.allocator;
        errdefer if (!committed) {
            for (parsed_keybindings.items) |keybinding| key_bindings.freeChords(chord_allocator, keybinding);
            new_arena.deinit();
        };

        for (users) |user| {
            if (user.value == .array) {
                for (user.value.array.items, 0..) |raw, index| {
                    try self.appendRule(a, chord_allocator, &rules, &parsed_keybindings, user, raw, index + 1);
                }
            } else if (user.value == .object) {
                try self.appendRule(a, chord_allocator, &rules, &parsed_keybindings, user, user.value, 1);
            }
        }

        self.commands.bindings.setExtensionKeybindings(rules.items) catch |err| {
            for (parsed_keybindings.items) |keybinding| key_bindings.freeChords(chord_allocator, keybinding);
            new_arena.deinit();
            return err;
        };
        committed = true;
        const old_arena = self.arena;
        self.arena = new_arena;
        self.window_keybindings.updateResolver() catch |err| {
            old_arena.deinit();
            return err;
        };
        old_arena.deinit();
    }

    fn appendRule(
        self: *ExtensionKeybindings,
        scratch: Allocator,
        chord_allocator: Allocator,
        rules: *std.ArrayList(registry_module.IExtensionKeybindingRule),
        parsed_keybindings: *std.ArrayList(key_bindings.Keybinding),
        user: extension_points.ExtensionPointUser,
        raw: std.json.Value,
        index: usize,
    ) !void {
        if (raw != .object) return;
        const object = raw.object;
        const command_value = object.get("command") orelse return;
        if (command_value != .string or command_value.string.len == 0) return;

        const platform_key = switch (@import("builtin").os.tag) {
            .macos => "mac",
            .windows => "win",
            else => "linux",
        };
        var key_value: ?[]const u8 = null;
        if (object.get(platform_key)) |specific| {
            if (specific == .string and specific.string.len > 0) key_value = specific.string;
        }
        if (key_value == null) {
            if (object.get("key")) |key| {
                if (key == .string and key.string.len > 0) key_value = key.string;
            }
        }
        const key_string = key_value orelse return;
        const keybinding = (try keybinding_parser.KeybindingParser.parseKeybinding(chord_allocator, key_string)) orelse return;
        errdefer key_bindings.freeChords(chord_allocator, keybinding);

        const command = try scratch.dupe(u8, command_value.string);
        const extension_id = try scratch.dupe(u8, user.description.identifier);
        var args: ?*const std.json.Value = null;
        if (object.get("args")) |raw_args| {
            const copy = try scratch.create(std.json.Value);
            copy.* = try configuration.cloneValue(scratch, raw_args);
            args = copy;
        }
        var when: ?*const contextkey.Expr = null;
        if (object.get("when")) |raw_when| {
            if (raw_when == .string and raw_when.string.len > 0) {
                const text = try scratch.dupe(u8, raw_when.string);
                var parser = contextkey.Parser.init(scratch, .{});
                defer parser.deinit();
                when = parser.parse(text) catch null;
            }
        }
        if (self.commands.menus.getCommand(command)) |descriptor| {
            if (descriptor.precondition) |precondition| {
                if (when) |manifest_when| {
                    const combined = try scratch.create(contextkey.Expr);
                    const terms = try scratch.alloc(*const contextkey.Expr, 2);
                    terms[0] = precondition;
                    terms[1] = manifest_when;
                    combined.* = .{ .And = terms };
                    when = combined;
                } else {
                    when = precondition;
                }
            }
        }
        const base_weight: i64 = @backingInt(if (user.description.is_builtin)
            registry_module.KeybindingWeight.BuiltinExtension
        else
            registry_module.KeybindingWeight.ExternalExtension);
        try rules.append(scratch, .{
            .keybinding = keybinding,
            .id = command,
            .args = args,
            .weight = base_weight + @as(i64, @intCast(index)),
            .when = when,
            .extension_id = extension_id,
            .is_builtin_extension = user.description.is_builtin,
        });
        try parsed_keybindings.append(scratch, keybinding);
    }
};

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
