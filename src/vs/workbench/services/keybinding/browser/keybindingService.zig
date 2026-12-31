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

/// Operating system used to resolve bindings for a given UI backend mode.
/// Native GUI windows receive Cmd (`meta`) on macOS, so `.gui` restores
/// upstream `platform.OS` semantics while `.tui` keeps Ctrl as `CtrlCmd`.
pub fn bindingOSForMode(mode: ui.BackendMode) platform.OperatingSystem {
    return switch (mode) {
        .gui => platform.OS,
        .tui => bindingOS(),
    };
}

pub const Options = struct {
    rules: []const registry_module.IKeybindingRule,
    contributions: ?*registry_module.KeybindingsRegistry = null,
    executor: abstract_mod.CommandExecutor,
    os: platform.OperatingSystem = bindingOS(),
    /// Shared workbench context key service. When null the service owns one
    /// (tests and standalone hosts).
    context: ?*contextkey.ContextKeyService = null,
    /// User-keybinding overrides, including `-command` removal entries. The
    /// resolver borrows the items (not the pointer slice) for its lifetime.
    overrides: []const *const ResolvedKeybindingItem = &.{},
    /// Optional notification service for chord status messages and command
    /// execution warnings. Defaults to a no-op service in standalone hosts.
    notification_service: ?notification_mod.INotificationService = null,
    /// Optional window deadline queue for upstream 500 ms / 5 s chord timeout
    /// and 300 ms single-modifier timeout.
    window_queue: ?*@import("../../../../base/common/windowDispatch.zig").Queue = null,
};

pub const KeyCaptureHandler = struct {
    context: *anyopaque,
    handle: *const fn (context: *anyopaque, event: *const ui.KeyEvent) anyerror!bool,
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
    notification_service: ?notification_mod.INotificationService = null,
    window_queue: ?*@import("../../../../base/common/windowDispatch.zig").Queue = null,
    is_composing_key: ?contextkey.IContextKey = null,
    target: ?*Editor = null,
    key_capture: ?KeyCaptureHandler = null,
    user_listener: ?event_mod.SignalSubscription = null,
    on_did_update_keybindings: event_mod.Emitter(void),
    on_did_dispatch: event_mod.Emitter(void),
    on_did_change_chords: event_mod.Emitter([]const abstract_mod.CurrentChord),

    pub fn registerKeyListeners(self: *WindowKeybindings) !void {
        if (self.is_composing_key == null) {
            self.is_composing_key = try self.context_keys.createKey("inComposition", .{ .boolean = false });
        }
        _ = try self.on_did_update_keybindings.listen(self.window, onDidUpdateKeybindings);
        self.user_listener = try self.users.on_did_change.listenDisposable(self, onUserKeybindingsChanged);
        try self.window.addEventListener(.{ .context = self, .key_down = onKeyDown });
    }

    pub fn deinit(self: *WindowKeybindings) void {
        _ = self.window.removeEventListener(.{ .context = self, .key_down = onKeyDown });
        if (self.user_listener) |listener| listener.dispose();
        if (self.is_composing_key) |key| key.dispose();
        self.on_did_dispatch.deinit();
        self.on_did_update_keybindings.deinit();
        self.clearResolvers();
        self.on_did_change_chords.deinit();
    }

    fn onDidUpdateKeybindings(_: void, window: *ui.Window) !void {
        window.requestPresentation();
    }

    fn onUserKeybindingsChanged(_: void, self: *WindowKeybindings) !void {
        try self.updateResolver();
    }

    pub fn setNotificationService(self: *WindowKeybindings, service: ?notification_mod.INotificationService) void {
        if (service == null) {
            if (self.current) |current| current.service.leaveChordMode();
        }
        self.notification_service = service;
        if (self.current) |current| {
            current.service.notification_service = service orelse notificationService(current);
        }
    }

    pub fn updateResolver(self: *WindowKeybindings) !void {
        self.clearResolvers();
        try self.on_did_update_keybindings.fire({});
    }

    fn clearResolvers(self: *WindowKeybindings) void {
        if (self.current) |service| service.deinit();
        self.current = null;
    }

    pub fn interface(self: *WindowKeybindings) KeybindingDispatch {
        return .{
            .context = self,
            .dispatch = null,
            .soft_dispatch = softDispatchEditor,
            .execute_type = executeTypeEditor,
            .lookup = lookupGlobal,
        };
    }

    fn executeTypeEditor(ctx: *anyopaque, target: *anyopaque, text: []const u8) !bool {
        const self: *WindowKeybindings = @ptrCast(@alignCast(ctx));
        const commands_mod = @import("../../../../platform/commands/common/commands.zig");
        const previous = self.target;
        self.target = @ptrCast(@alignCast(target));
        defer self.target = previous;
        const overridden = self.commands.platform.hasStackedOverride("type");
        const args = commands_mod.TypeCommandArgs{ .text = text };
        if (!try self.commands.platform.executeWithArgument("type", .from(commands_mod.TypeCommandArgs, &args))) {
            const editor: *Editor = @ptrCast(@alignCast(target));
            try editor.typeText(text);
            return false;
        }
        return overridden;
    }

    fn lookupGlobal(ctx: *anyopaque, allocator: Allocator, command_id: []const u8) !?key_bindings.ResolvedKeybinding {
        const self: *WindowKeybindings = @ptrCast(@alignCast(ctx));
        return self.lookupKeybinding(allocator, command_id);
    }

    /// Labels borrow the resolved binding until the next resolver update,
    /// including user overrides and removals.
    pub fn lookupKeybinding(self: *WindowKeybindings, allocator: Allocator, id: []const u8) !?key_bindings.ResolvedKeybinding {
        const bindings = try self.get();
        return bindings.service.lookupKeybinding(allocator, id, false);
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

    /// Installs or clears an owner-scoped editor key-capture handler. Clearing
    /// an older owner's capture never removes a newer owner's handler.
    pub fn setKeyCapture(self: *WindowKeybindings, owner: *const anyopaque, handler: ?KeyCaptureHandler) void {
        if (handler) |value| {
            self.key_capture = value;
        } else if (self.key_capture) |current| {
            if (current.context == owner) self.key_capture = null;
        }
    }

    fn isReservedCaptureWindowCommand(command_id: []const u8) bool {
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

    pub fn customKeybindingsCount(self: *const WindowKeybindings) usize {
        return self.users.itemCount();
    }

    pub fn get(self: *WindowKeybindings) !*KeybindingService {
        if (self.current) |service| return service;
        const overrides = try self.users.allOverrides();
        defer self.users.allocator.free(overrides);
        const service = try KeybindingService.initWithOptions(self.allocator, .{
            .rules = self.defaults,
            .contributions = &self.commands.bindings,
            .executor = .{
                .context = self,
                .execute = executeCommand,
                .execute_with_args = executeWithArgs,
            },
            .os = bindingOSForMode(self.window.backendMode()),
            .context = self.context_keys,
            .overrides = overrides,
            .notification_service = self.notification_service,
            .window_queue = self.window_queue,
        });
        service.service.on_did_change_chords = &self.on_did_change_chords;
        self.current = service;
        return service;
    }

    fn executeCommand(ctx: *anyopaque, id: []const u8) !void {
        const self: *WindowKeybindings = @ptrCast(@alignCast(ctx));
        if (self.commands.get(id) != null) return self.commands.execute(id);
        if (self.target orelse Editor.fromInterface(self.editors.getFocusedCodeEditor() orelse self.editors.getActiveCodeEditor())) |editor| {
            if (try editor.executeShortcutCommand(id)) return;
        }
        try self.commands.execute(id);
    }

    fn executeWithArgs(ctx: *anyopaque, id: []const u8, args: ?*const std.json.Value) !void {
        const self: *WindowKeybindings = @ptrCast(@alignCast(ctx));
        const value = args orelse return executeCommand(ctx, id);
        const command = self.commands.get(id) orelse return error.UnknownCommand;
        const slice: []const std.json.Value = &.{value.*};
        try command.executeWithArgument(.from([]const std.json.Value, &slice));
    }

    /// Upstream `WorkbenchKeybindingService.getDefaultKeybindingsContent`.
    pub fn defaultKeybindingsContent(ctx: *anyopaque, allocator: Allocator) ![]u8 {
        const self: *WindowKeybindings = @ptrCast(@alignCast(ctx));
        const global = try self.get();
        return global.getDefaultKeybindingsContent(allocator);
    }

    fn onKeyDown(ctx: ?*anyopaque, event: *ui.KeyEvent) void {
        if (event.default_prevented or event.from_paste) return;
        const self: *WindowKeybindings = @ptrCast(@alignCast(ctx.?));
        const service = self.get() catch |err| return self.report_failure(self.context, err);
        if (self.is_composing_key) |composing| composing.set(.{ .boolean = event.asKeyboardEvent().is_composing });
        defer if (self.is_composing_key) |composing| composing.set(.{ .boolean = false });
        const was_in_chord = service.inChordMode();
        const active = self.editors.getFocusedCodeEditor() orelse self.editors.getActiveCodeEditor();
        const active_editor = if (active) |control| Editor.fromInterface(control) else null;
        if (!was_in_chord) {
            if (active_editor) |editor| {
                if (editor.hasTextFocus()) {
                    if (self.key_capture) |capture| {
                        // A pending capture session owns this key. Keep
                        // reserved window escapes reachable and hand every
                        // other key directly to the capture handler without
                        // firing user overrides or unrelated defaults.
                        const result = service.softDispatch(event.*);
                        if (result.commandId) |id| {
                            if (isReservedCaptureWindowCommand(id)) {
                                if (service.dispatch(event.*)) event.preventDefault();
                                return;
                            }
                        }
                        const consumed = capture.handle(capture.context, event) catch |err| blk: {
                            self.report_failure(self.context, err);
                            break :blk true;
                        };
                        if (consumed) event.preventDefault();
                        return;
                    }
                    if (event.key != .escape) {
                        const ViewBinding = @import("../../../../editor/browser/widget/codeEditor/terminalEditorView.zig").ViewBinding;
                        if (ViewBinding.input(editor)) |handler| handler.before_key(editor, event);
                    }
                }
            }
        }
        const consumed = service.dispatch(event.*);
        self.on_did_dispatch.fire({}) catch |err| self.report_failure(self.context, err);
        // Canceling a pending chord consumes the terminating key; it must not
        // fall through to editor defaults or modal extension keymaps.
        if (consumed or was_in_chord) event.preventDefault();
    }
};

pub const KeybindingService = struct {
    allocator: Allocator,
    arena: std.heap.ArenaAllocator,
    os: platform.OperatingSystem,
    context: *contextkey.ContextKeyService,
    owns_context: bool,
    noop_notification: notification_mod.NoOpNotification = .{},
    commands: abstract_mod.CommandExecutor,
    items: std.ArrayList(*ResolvedKeybindingItem),
    resolved: std.ArrayList(*USLayoutResolvedKeybinding),
    aliases: ?resolver_module.Aliases = null,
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

        const target_os = options.os;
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

        var decoded_temp: std.ArrayList(key_bindings.Keybinding) = .empty;
        defer {
            for (decoded_temp.items) |kb| key_bindings.freeChords(allocator, kb);
            decoded_temp.deinit(allocator);
        }
        var extra_os_items: ?[]const registry_module.IKeybindingItem = null;
        defer if (extra_os_items) |items| registry_module.deinitKeybindings(allocator, items);

        var sources: std.ArrayList(DefaultSource) = .empty;
        defer sources.deinit(allocator);

        const appendRuleForOS = struct {
            fn call(
                alloc: Allocator,
                list: *std.ArrayList(DefaultSource),
                owned: *std.ArrayList(key_bindings.Keybinding),
                rule: registry_module.IKeybindingRule,
                os: platform.OperatingSystem,
            ) !void {
                const platform_binding: ?registry_module.PlatformBinding = switch (os) {
                    .Windows => rule.bindings.win,
                    .Macintosh => rule.bindings.mac,
                    .Linux => rule.bindings.linux,
                };
                const primary = if (platform_binding) |b| b.primary else rule.bindings.primary;
                const secondary = if (platform_binding) |b| b.secondary else rule.bindings.secondary;
                if (primary) |encoded| {
                    if (try key_bindings.decodeKeybinding(alloc, .{ .single = encoded }, os)) |kb| {
                        try owned.append(alloc, kb);
                        try list.append(alloc, .{
                            .keybinding = kb,
                            .command = rule.id,
                            .command_args = rule.args,
                            .when = rule.when,
                            .weight1 = rule.weight,
                            .weight2 = 0,
                            .extension_id = null,
                            .is_builtin_extension = false,
                        });
                    }
                }
                if (secondary) |sec| {
                    for (sec, 0..) |encoded, index| {
                        if (try key_bindings.decodeKeybinding(alloc, .{ .single = encoded }, os)) |kb| {
                            try owned.append(alloc, kb);
                            try list.append(alloc, .{
                                .keybinding = kb,
                                .command = rule.id,
                                .command_args = rule.args,
                                .when = rule.when,
                                .weight1 = rule.weight,
                                .weight2 = -@as(i64, @intCast(index)) - 1,
                                .extension_id = null,
                                .is_builtin_extension = false,
                            });
                        }
                    }
                }
            }
        }.call;

        for (options.rules) |rule| {
            try appendRuleForOS(allocator, &sources, &decoded_temp, rule, target_os);
        }

        var already_sorted = false;
        if (options.contributions) |contributions| {
            if (contributions.target_os == target_os) {
                const cached = try contributions.getDefaultKeybindingsBorrowed();
                try sources.ensureUnusedCapacity(allocator, cached.len);
                for (cached) |item| {
                    const keybinding = item.keybinding orelse continue;
                    sources.appendAssumeCapacity(.{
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
                already_sorted = options.rules.len == 0;
            } else {
                const os_items = try contributions.getDefaultKeybindingsForOS(allocator, target_os);
                extra_os_items = os_items;
                try sources.ensureUnusedCapacity(allocator, os_items.len + contributions.extension_items.items.len + contributions.builtin_extension_items.items.len);
                for (os_items) |item| {
                    const keybinding = item.keybinding orelse continue;
                    sources.appendAssumeCapacity(.{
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
                for (contributions.extension_items.items) |item| {
                    const keybinding = item.keybinding orelse continue;
                    sources.appendAssumeCapacity(.{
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
                    sources.appendAssumeCapacity(.{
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
        }
        if (!already_sorted) {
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
        }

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
            .os = target_os,
            .context = context,
            .owns_context = options.context == null,
            .commands = options.executor,
            .items = .empty,
            .resolved = .empty,
            .aliases = null,
            .resolver = undefined,
            .service = undefined,
        };

        try self.items.ensureTotalCapacity(self.allocator, sources.items.len);
        for (sources.items) |item| {
            const entry = try allocator.create(ResolvedKeybindingItem);
            const resolved_value = (try USLayoutResolvedKeybinding.resolveKeybinding(allocator, item.keybinding, target_os)) orelse {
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
            self.items.appendAssumeCapacity(entry);
        }
        const item_ptrs = try self.arena.allocator().alloc(*const ResolvedKeybindingItem, self.items.items.len);
        for (self.items.items, 0..) |item, index| item_ptrs[index] = item;

        const alias_rules = if (options.contributions) |contributions| contributions.getKeybindingAliases() else &.{};
        if (alias_rules.len > 0) {
            var aliased = try resolver_module.KeybindingResolver.applyAliases(allocator, item_ptrs, options.overrides, alias_rules);
            errdefer aliased.deinit(allocator);
            self.resolver = try resolver_module.KeybindingResolver.init(allocator, aliased.defaults, aliased.overrides);
            self.aliases = aliased;
        } else {
            self.resolver = try resolver_module.KeybindingResolver.init(allocator, item_ptrs, options.overrides);
        }

        self.service = AbstractKeybindingService.init(
            allocator,
            self.context.interface(),
            .{
                .context = self,
                .execute = executeCommand,
                .execute_with_args = executeWithArgs,
            },
            options.notification_service orelse notificationService(self),
            &self.resolver,
            self,
            resolveEvent,
            resolveKeybinding,
            resolveUserBinding,
            hasFocus,
        );
        self.service.custom_keybindings_count = options.overrides.len;
        if (options.window_queue) |queue| self.service.attachWindowQueue(queue);
        return self;
    }

    pub fn deinit(self: *KeybindingService) void {
        self.references -= 1;
        if (self.references != 0) return;
        self.service.deinit();
        self.resolver.deinit();
        if (self.aliases) |*aliased| aliased.deinit(self.allocator);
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

    /// Dispatches a decoded terminal key. Returns whether the key was consumed
    /// (preventDefault). Bubbling (`^command`) bindings execute without
    /// consuming the event, matching upstream `AbstractKeybindingService`.
    pub fn dispatch(self: *KeybindingService, event: input.KeyEvent) bool {
        self.references += 1;
        defer self.deinit();
        self.last_command = null;
        // Paste content is text input, never a key press.
        if (event.from_paste) return false;
        const keyboard = keyboard_event.StandardKeyboardEvent.initForOs(event.asKeyboardEvent(), self.os);
        if (keyboard.key_code == .KEY_IN_COMPOSITION) return false;
        var resolved = USLayoutResolvedKeybinding.StackSingleChord.init(self.os, keyboard.toKeyCodeChord());
        return self.service.dispatchResolvedEvent(resolved.interface(), getContext(self.context, event.target));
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
        const keyboard = keyboard_event.StandardKeyboardEvent.initForOs(event.asKeyboardEvent(), self.os);
        if (keyboard.key_code == .KEY_IN_COMPOSITION or key_codes.isModifierKey(keyboard.key_code)) return resolver.no_matching_kb;
        var chord_buf: [64]u8 = undefined;
        const chord = USLayoutResolvedKeybinding.formatDispatchStr(&chord_buf, keyboard.toKeyCodeChord()) orelse return resolver.no_matching_kb;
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
        const resolved = (try USLayoutResolvedKeybinding.resolveKeybinding(allocator, .{ .chords = &.{.{ .key_code = .{
            .ctrl_key = event.ctrl,
            .shift_key = event.shift,
            .alt_key = event.alt,
            .meta_key = event.meta,
            .key_code = event.key_code,
        } }} }, self.os)) orelse return null;
        const held = try allocator.create(USLayoutResolvedKeybinding);
        held.* = resolved;
        return held.interface();
    }

    fn resolveKeybinding(context: *anyopaque, out_allocator: Allocator, keybinding: key_bindings.Keybinding) anyerror![]key_bindings.ResolvedKeybinding {
        const self: *KeybindingService = @ptrCast(@alignCast(context));
        const arena = self.arena.allocator();
        const resolved = (try USLayoutResolvedKeybinding.resolveKeybinding(arena, keybinding, self.os)) orelse return &.{};
        const held = try arena.create(USLayoutResolvedKeybinding);
        held.* = resolved;
        const result = try out_allocator.alloc(key_bindings.ResolvedKeybinding, 1);
        result[0] = held.interface();
        return result;
    }

    fn resolveUserBinding(context: *anyopaque, out_allocator: Allocator, label: []const u8) anyerror![]key_bindings.ResolvedKeybinding {
        const self: *KeybindingService = @ptrCast(@alignCast(context));
        const parsed = (try keybinding_parser.KeybindingParser.parseKeybinding(out_allocator, label)) orelse return &.{};
        defer key_bindings.freeChords(out_allocator, parsed);
        return resolveKeybinding(self, out_allocator, parsed);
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

        const platform_key = switch (bindingOSForMode(self.window_keybindings.window.backendMode())) {
            .Macintosh => "mac",
            .Windows => "win",
            .Linux => "linux",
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
