// Port of `src/vs/platform/keybinding/common/abstractKeybindingService.ts`.
//
// Terminal adaptations:
// - The browser adapter resolves the event target to an IContext before
//   dispatch. Calls without a target use the service context.
// - Window deadlines replace browser timers. Native extensions can observe
//   the same pending chords as the status message, including timeout and
//   cancellation. IME enable/disable stays with the terminal.
// - Telemetry is not ported.
const std = @import("std");
const Allocator = std.mem.Allocator;
const key_codes = @import("../../../base/common/keyCodes.zig");
const key_bindings = @import("../../../base/common/keybindings.zig");
const time_compat = @import("../../../base/common/timeCompat.zig");
const window_dispatch = @import("../../../base/common/windowDispatch.zig");
const contextkey = @import("../../contextkey/common/contextkey.zig");
const log_mod = @import("../../log/common/log.zig");
const notification_mod = @import("../../notification/common/notification.zig");
const keybinding_mod = @import("./keybinding.zig");
const resolver_mod = @import("./keybindingResolver.zig");
const item_mod = @import("./resolvedKeybindingItem.zig");
const emitter = @import("../../../base/common/event.zig");

const KeyCode = key_codes.KeyCode;
const ResolvedKeybinding = key_bindings.ResolvedKeybinding;
const SingleModifierChord = key_bindings.SingleModifierChord;
const IContextKeyService = contextkey.IContextKeyService;
const INotificationService = notification_mod.INotificationService;
const IStatusHandle = notification_mod.IStatusHandle;
const IKeyboardEvent = keybinding_mod.IKeyboardEvent;
const ResolutionResult = resolver_mod.ResolutionResult;
const ResultKind = resolver_mod.ResultKind;
const KeybindingResolver = resolver_mod.KeybindingResolver;
const ResolvedKeybindingItem = item_mod.ResolvedKeybindingItem;

pub const CurrentChord = struct {
    keypress: []const u8,
    label: ?[]const u8,
};

const ModifierSet = struct {
    ctrl: bool = false,
    shift: bool = false,
    alt: bool = false,
    meta: bool = false,

    fn fromChord(chord: ?key_bindings.ResolvedChord) ModifierSet {
        const value = chord orelse return .{};
        return .{ .ctrl = value.ctrl_key, .shift = value.shift_key, .alt = value.alt_key, .meta = value.meta_key };
    }

    fn has(self: ModifierSet, modifier: SingleModifierChord) bool {
        return switch (modifier) {
            .ctrl => self.ctrl,
            .shift => self.shift,
            .alt => self.alt,
            .meta => self.meta,
        };
    }
};

pub const CommandExecutor = struct {
    context: *anyopaque,
    execute: *const fn (context: *anyopaque, command_id: []const u8) anyerror!void,
    /// Optional arg-aware variant. User keybindings may carry `args`; hosts
    /// that do not consume arguments keep using `execute`.
    execute_with_args: ?*const fn (context: *anyopaque, command_id: []const u8, command_args: ?*const std.json.Value) anyerror!void = null,
};

pub const AbstractKeybindingService = struct {
    allocator: Allocator,
    arena: std.heap.ArenaAllocator,
    context_key_service: IContextKeyService,
    command_service: CommandExecutor,
    notification_service: INotificationService,
    resolver: *KeybindingResolver,
    resolve_keyboard_event_fn: *const fn (context: *anyopaque, allocator: Allocator, event: IKeyboardEvent) anyerror!?ResolvedKeybinding,
    resolve_keybinding_fn: *const fn (context: *anyopaque, allocator: Allocator, keybinding: key_bindings.Keybinding) anyerror![]ResolvedKeybinding,
    resolve_user_binding_fn: *const fn (context: *anyopaque, allocator: Allocator, label: []const u8) anyerror![]ResolvedKeybinding,
    document_has_focus_fn: *const fn (context: *anyopaque) bool,
    listener_context: *anyopaque,

    current_chords: std.ArrayList(CurrentChord),
    /// Borrowed from the window. Chord strings are valid during delivery.
    on_did_change_chords: ?*emitter.Emitter([]const CurrentChord) = null,
    current_chord_status: ?IStatusHandle = null,
    window_queue: ?*window_dispatch.Queue = null,
    chord_checker: ?window_dispatch.Task = null,
    chord_last_interacted_ms: i64 = 0,
    single_modifier_timer: ?window_dispatch.Task = null,
    ignore_single_modifiers: ModifierSet = .{},
    current_single_modifier: ?SingleModifierChord = null,
    logging: bool = false,
    log_service: ?log_mod.ILogger = null,
    currently_dispatching: ?[]const u8 = null,
    custom_keybindings_count: usize = 0,
    onDidUpdateKeybindings: emitter.Emitter(void),

    pub fn init(
        allocator: Allocator,
        context_key_service: IContextKeyService,
        command_service: CommandExecutor,
        notification_service: INotificationService,
        resolver: *KeybindingResolver,
        listener_context: *anyopaque,
        resolve_keyboard_event_fn: *const fn (context: *anyopaque, allocator: Allocator, event: IKeyboardEvent) anyerror!?ResolvedKeybinding,
        resolve_keybinding_fn: *const fn (context: *anyopaque, allocator: Allocator, keybinding: key_bindings.Keybinding) anyerror![]ResolvedKeybinding,
        resolve_user_binding_fn: *const fn (context: *anyopaque, allocator: Allocator, label: []const u8) anyerror![]ResolvedKeybinding,
        document_has_focus_fn: *const fn (context: *anyopaque) bool,
    ) AbstractKeybindingService {
        return .{
            .allocator = allocator,
            .arena = std.heap.ArenaAllocator.init(allocator),
            .context_key_service = context_key_service,
            .command_service = command_service,
            .notification_service = notification_service,
            .resolver = resolver,
            .resolve_keyboard_event_fn = resolve_keyboard_event_fn,
            .resolve_keybinding_fn = resolve_keybinding_fn,
            .resolve_user_binding_fn = resolve_user_binding_fn,
            .document_has_focus_fn = document_has_focus_fn,
            .listener_context = listener_context,
            .current_chords = .empty,
            .onDidUpdateKeybindings = emitter.Emitter(void).init(allocator),
        };
    }

    pub fn attachWindowQueue(self: *AbstractKeybindingService, queue: *window_dispatch.Queue) void {
        self.cancelTimers();
        self.window_queue = queue;
        self.chord_checker = .{ .queue = queue, .context = self, .run = onChordCheckDeadline };
        self.single_modifier_timer = .{ .queue = queue, .context = self, .run = onSingleModifierClearDeadline };
    }

    fn cancelTimers(self: *AbstractKeybindingService) void {
        if (self.chord_checker) |*task| task.detach();
        if (self.single_modifier_timer) |*task| task.detach();
    }

    pub fn deinit(self: *AbstractKeybindingService) void {
        self.leaveChordMode();
        self.cancelTimers();
        self.current_chords.deinit(self.allocator);
        self.onDidUpdateKeybindings.deinit();
        self.arena.deinit();
    }

    fn log(self: *const AbstractKeybindingService, comptime fmt: []const u8, args: anytype) void {
        if (!self.logging) return;
        const logger = self.log_service orelse return;
        var buf: [256]u8 = undefined;
        const msg = std.fmt.bufPrint(&buf, "[KeybindingService]: " ++ fmt, args) catch return;
        logger.info(msg, &.{}) catch {};
    }

    pub fn inChordMode(self: *const AbstractKeybindingService) bool {
        return self.current_chords.items.len > 0;
    }

    pub fn toggleLogging(self: *AbstractKeybindingService) bool {
        self.logging = !self.logging;
        return self.logging;
    }

    pub fn getDefaultKeybindings(self: *const AbstractKeybindingService) resolver_mod.ItemList {
        return self.resolver.getDefaultKeybindings();
    }

    pub fn getKeybindings(self: *const AbstractKeybindingService) resolver_mod.ItemList {
        return self.resolver.getKeybindings();
    }

    pub fn customKeybindingsCount(self: *const AbstractKeybindingService) usize {
        return self.custom_keybindings_count;
    }

    pub fn resolveKeyboardEvent(self: *AbstractKeybindingService, event: IKeyboardEvent) !?ResolvedKeybinding {
        return self.resolve_keyboard_event_fn(self.listener_context, self.allocator, event);
    }

    pub fn resolveKeybinding(self: *AbstractKeybindingService, keybinding: key_bindings.Keybinding) ![]ResolvedKeybinding {
        return self.resolve_keybinding_fn(self.listener_context, self.allocator, keybinding);
    }

    pub fn resolveUserBinding(self: *AbstractKeybindingService, label: []const u8) ![]ResolvedKeybinding {
        return self.resolve_user_binding_fn(self.listener_context, self.allocator, label);
    }

    pub fn lookupKeybindings(self: *AbstractKeybindingService, allocator: Allocator, command_id: []const u8) ![]ResolvedKeybinding {
        const items = try self.resolver.lookupKeybindings(allocator, command_id);
        defer allocator.free(items);
        var result: std.ArrayList(ResolvedKeybinding) = .empty;
        errdefer result.deinit(allocator);
        for (items) |item| {
            if (item.resolvedKeybinding) |resolved| try result.append(allocator, resolved);
        }
        return result.toOwnedSlice(allocator);
    }

    pub fn lookupKeybinding(self: *AbstractKeybindingService, allocator: Allocator, command_id: []const u8, enforce_context_check: bool) !?ResolvedKeybinding {
        _ = allocator;
        return self.lookupKeybindingInContext(command_id, self.context_key_service.getContext(), enforce_context_check);
    }

    pub fn lookupKeybindingInContext(self: *const AbstractKeybindingService, command_id: []const u8, context: contextkey.IContext, enforce_context_check: bool) ?ResolvedKeybinding {
        const item = self.resolver.lookupPrimaryKeybinding(command_id, context, enforce_context_check) orelse return null;
        return item.resolvedKeybinding;
    }

    pub fn dispatchEvent(self: *AbstractKeybindingService, event: IKeyboardEvent) bool {
        return self.dispatchEventInContext(event, self.context_key_service.getContext());
    }

    pub fn dispatchEventInContext(self: *AbstractKeybindingService, event: IKeyboardEvent, context: contextkey.IContext) bool {
        if (isKeyInComposition(event)) return false;
        const keybinding = self.resolveKeyboardEvent(event) catch return false;
        const resolved = keybinding orelse return false;
        return self.doDispatch(resolved, false, context);
    }

    /// Dispatches an already-resolved single-chord keyboard event (e.g. a
    /// stack-allocated `USLayoutResolvedKeybinding.StackSingleChord`) without
    /// heap-allocating through `resolveKeyboardEvent`.
    pub fn dispatchResolvedEvent(self: *AbstractKeybindingService, resolved: ResolvedKeybinding, context: contextkey.IContext) bool {
        return self.doDispatch(resolved, false, context);
    }

    pub fn softDispatch(self: *AbstractKeybindingService, allocator: Allocator, event: IKeyboardEvent) !ResolutionResult {
        if (isKeyInComposition(event)) return resolver_mod.no_matching_kb;
        const keybinding = (try self.resolveKeyboardEvent(event)) orelse return resolver_mod.no_matching_kb;
        if (keybinding.hasMultipleChords()) return resolver_mod.no_matching_kb;
        const dispatch_chords = keybinding.getDispatchChords();
        if (dispatch_chords.len == 0) return resolver_mod.no_matching_kb;
        return self.softDispatchChord(allocator, dispatch_chords[0] orelse return resolver_mod.no_matching_kb);
    }

    /// Resolve a decoded dispatch chord without entering chord mode or executing a command.
    pub fn softDispatchChord(self: *AbstractKeybindingService, allocator: Allocator, first: []const u8) !ResolutionResult {
        return self.softDispatchChordInContext(allocator, first, self.context_key_service.getContext());
    }

    pub fn softDispatchChordInContext(self: *AbstractKeybindingService, allocator: Allocator, first: []const u8, context: contextkey.IContext) !ResolutionResult {
        var stack_chords: [8][]const u8 = undefined;
        var heap_chords: ?[]const []const u8 = null;
        defer if (heap_chords) |holder| allocator.free(holder);
        const current: []const []const u8 = if (self.current_chords.items.len == 0)
            &.{}
        else if (self.current_chords.items.len <= stack_chords.len) blk: {
            for (self.current_chords.items, 0..) |chord, index| stack_chords[index] = chord.keypress;
            break :blk stack_chords[0..self.current_chords.items.len];
        } else blk: {
            const holder = try self.currentChordKeys(allocator);
            heap_chords = holder;
            break :blk holder;
        };
        var result = self.resolver.resolve(context, current, first);
        result.inChordMode = self.inChordMode();
        return result;
    }

    pub fn dispatchByUserSettingsLabel(self: *AbstractKeybindingService, label: []const u8) !void {
        const bindings = try self.resolveUserBinding(label);
        defer self.allocator.free(bindings);
        if (bindings.len == 0) return;
        _ = self.doDispatch(bindings[0], false, self.context_key_service.getContext());
    }

    pub fn singleModifierDispatch(self: *AbstractKeybindingService, event: IKeyboardEvent) bool {
        if (isKeyInComposition(event)) return false;
        const keybinding = self.resolveKeyboardEvent(event) catch return false;
        const resolved = keybinding orelse return false;
        const singles = resolved.getSingleModifierDispatchChords();
        const single = if (singles.len > 0) singles[0] else null;
        if (single) |modifier| {
            if (self.ignore_single_modifiers.has(modifier)) {
                self.ignore_single_modifiers = .{};
                self.cancelSingleModifierTimer();
                self.current_single_modifier = null;
                return false;
            }
            self.ignore_single_modifiers = .{};
            if (self.current_single_modifier == null) {
                self.current_single_modifier = modifier;
                self.scheduleSingleModifierClear();
                return false;
            }
            if (self.current_single_modifier.? == modifier) {
                self.cancelSingleModifierTimer();
                self.current_single_modifier = null;
                return self.doDispatch(resolved, true, self.context_key_service.getContext());
            }
            self.cancelSingleModifierTimer();
            self.current_single_modifier = null;
            return false;
        }
        const chords = resolved.getChords();
        self.ignore_single_modifiers = ModifierSet.fromChord(if (chords.len > 0) chords[0] else null);
        self.cancelSingleModifierTimer();
        self.current_single_modifier = null;
        return false;
    }

    pub fn appendKeybinding(self: *AbstractKeybindingService, allocator: Allocator, label: []const u8, command_id: ?[]const u8, enforce_context_check: bool) ![]u8 {
        if (command_id) |id| {
            if (id.len > 0) {
                if (try self.lookupKeybinding(allocator, id, enforce_context_check)) |resolved| {
                    if (resolved.getLabel()) |keybinding_label| {
                        return std.fmt.allocPrint(allocator, "{s} ({s})", .{ label, keybinding_label });
                    }
                }
            }
        }
        return allocator.dupe(u8, label);
    }

    pub fn mightProducePrintableCharacter(_: *AbstractKeybindingService, event: IKeyboardEvent) bool {
        return keybinding_mod.mightProducePrintableCharacter(event);
    }

    fn doDispatch(self: *AbstractKeybindingService, user_keypress: ResolvedKeybinding, is_single_modifier_chord: bool, context: contextkey.IContext) bool {
        if (user_keypress.hasMultipleChords()) return false;

        var user_pressed_chord: ?[]const u8 = null;
        var stack_chords: [8][]const u8 = undefined;
        var current_chords: []const []const u8 = &.{};
        var current_holder: ?[]const []const u8 = null;
        defer if (current_holder) |holder| self.allocator.free(holder);

        if (is_single_modifier_chord) {
            const singles = user_keypress.getSingleModifierDispatchChords();
            const single = if (singles.len > 0) singles[0] else null;
            if (single) |modifier| {
                user_pressed_chord = singleModifierName(modifier);
                stack_chords[0] = user_pressed_chord.?;
                current_chords = stack_chords[0..1];
            }
        } else {
            const dispatch_chords = user_keypress.getDispatchChords();
            user_pressed_chord = if (dispatch_chords.len > 0) dispatch_chords[0] else null;
            if (self.current_chords.items.len == 0) {
                current_chords = &.{};
            } else if (self.current_chords.items.len <= stack_chords.len) {
                for (self.current_chords.items, 0..) |chord, index| stack_chords[index] = chord.keypress;
                current_chords = stack_chords[0..self.current_chords.items.len];
            } else {
                const holder = self.currentChordKeys(self.allocator) catch return false;
                current_holder = holder;
                current_chords = holder;
            }
        }

        const keypress = user_pressed_chord orelse return false;
        const result = self.resolver.resolve(context, current_chords, keypress);

        switch (result.kind) {
            .NoMatchingKb => {
                self.log("No matching keybinding for {s}", .{keypress});
                if (self.inChordMode()) {
                    self.reportMissingChord(user_keypress.getLabel());
                    self.leaveChordMode();
                    return true;
                }
                return false;
            },
            .MoreChordsNeeded => {
                self.log("More chords needed after {s}", .{keypress});
                self.expectAnotherChord(keypress, user_keypress.getLabel());
                return true;
            },
            .KbFound => {
                const command_id = result.commandId;
                if (command_id == null or command_id.?.len == 0) {
                    if (self.inChordMode()) {
                        self.reportMissingChord(user_keypress.getLabel());
                        self.leaveChordMode();
                        return true;
                    }
                    return false;
                }
                self.log("Invoking command {s} for {s}", .{ command_id.?, keypress });
                if (self.inChordMode()) self.leaveChordMode();
                const prevent_default = !result.isBubble;
                self.currently_dispatching = command_id;
                if (self.command_service.execute_with_args) |execute_with_args| {
                    execute_with_args(self.command_service.context, command_id.?, result.commandArgs) catch |err| {
                        self.notification_service.warn(.{ .error_message = @errorName(err) });
                    };
                } else {
                    self.command_service.execute(self.command_service.context, command_id.?) catch |err| {
                        self.notification_service.warn(.{ .error_message = @errorName(err) });
                    };
                }
                self.currently_dispatching = null;
                return prevent_default;
            },
        }
    }

    fn currentChordKeys(self: *AbstractKeybindingService, allocator: Allocator) ![]const []const u8 {
        const keys = try allocator.alloc([]const u8, self.current_chords.items.len);
        for (self.current_chords.items, 0..) |chord, index| keys[index] = chord.keypress;
        return keys;
    }

    fn scheduleLeaveChordMode(self: *AbstractKeybindingService) void {
        const queue = self.window_queue orelse return;
        const checker = &(self.chord_checker orelse return);
        const now = time_compat.milliTimestamp(queue.io);
        self.chord_last_interacted_ms = now;
        checker.schedule(now + 500);
    }

    fn onChordCheckDeadline(ctx: *anyopaque, now_ms: i64, _: bool) bool {
        const self: *AbstractKeybindingService = @ptrCast(@alignCast(ctx));
        if (!self.inChordMode()) return false;
        if (!self.document_has_focus_fn(self.listener_context)) {
            self.leaveChordMode();
            return true;
        }
        if (now_ms - self.chord_last_interacted_ms > 5000) {
            self.leaveChordMode();
            return true;
        }
        if (self.chord_checker) |*checker| checker.schedule(now_ms + 500);
        return false;
    }

    fn scheduleSingleModifierClear(self: *AbstractKeybindingService) void {
        const queue = self.window_queue orelse return;
        const timer = &(self.single_modifier_timer orelse return);
        timer.schedule(time_compat.milliTimestamp(queue.io) + 300);
    }

    fn cancelSingleModifierTimer(self: *AbstractKeybindingService) void {
        if (self.single_modifier_timer) |*timer| timer.schedule(null);
    }

    fn onSingleModifierClearDeadline(ctx: *anyopaque, _: i64, _: bool) bool {
        const self: *AbstractKeybindingService = @ptrCast(@alignCast(ctx));
        self.current_single_modifier = null;
        return false;
    }

    fn expectAnotherChord(self: *AbstractKeybindingService, first_chord: []const u8, keypress_label: ?[]const u8) void {
        const arena = self.arena.allocator();
        const owned_chord = arena.dupe(u8, first_chord) catch return;
        const owned_label: ?[]const u8 = if (keypress_label) |value| (arena.dupe(u8, value) catch return) else null;
        self.current_chords.append(self.allocator, .{ .keypress = owned_chord, .label = owned_label }) catch return;
        const label = owned_label orelse "";
        const message = if (self.current_chords.items.len == 1)
            std.fmt.allocPrint(arena, "({s}) was pressed. Waiting for second key of chord...", .{label}) catch return
        else
            std.fmt.allocPrint(arena, "({s}) was pressed. Waiting for next key of chord...", .{self.joinedLabels()}) catch return;
        if (self.current_chord_status) |status| {
            status.close();
            status.release();
        }
        self.current_chord_status = self.notification_service.status(.{ .text = message }, null);
        self.scheduleLeaveChordMode();
        if (self.on_did_change_chords) |event| event.fire(self.current_chords.items) catch {};
    }

    fn joinedLabels(self: *AbstractKeybindingService) []const u8 {
        var out: std.Io.Writer.Allocating = .init(self.arena.allocator());
        for (self.current_chords.items, 0..) |chord, index| {
            if (index != 0) out.writer.writeAll(", ") catch {};
            out.writer.writeAll(chord.label orelse "") catch {};
        }
        return out.written();
    }

    fn reportMissingChord(self: *AbstractKeybindingService, keypress_label: ?[]const u8) void {
        const message = std.fmt.allocPrint(
            self.arena.allocator(),
            "The key combination ({s}, {s}) is not a command.",
            .{ self.joinedLabels(), keypress_label orelse "" },
        ) catch return;
        const handle = self.notification_service.status(.{ .text = message }, .{ .hide_after = 10 * 1000 });
        handle.release();
    }

    pub fn leaveChordMode(self: *AbstractKeybindingService) void {
        if (self.chord_checker) |*checker| checker.schedule(null);
        if (self.current_chord_status) |status| {
            status.close();
            status.release();
            self.current_chord_status = null;
        }
        const was_pending = self.inChordMode();
        self.current_chords.clearRetainingCapacity();
        _ = self.arena.reset(.retain_capacity);
        if (was_pending) if (self.on_did_change_chords) |event| event.fire(&.{}) catch {};
    }
};

fn singleModifierName(modifier: SingleModifierChord) []const u8 {
    return switch (modifier) {
        .ctrl => "ctrl",
        .shift => "shift",
        .alt => "alt",
        .meta => "meta",
    };
}

fn isKeyInComposition(event: IKeyboardEvent) bool {
    return event.key_code == .KEY_IN_COMPOSITION;
}

const test_util = @import("../test/common/keybindingsTestUtils.zig");
const contextkey_service = contextkey.ContextKeyService;

const TestState = struct {
    executed: std.ArrayList([]const u8),
    statuses: std.ArrayList([]const u8),
    warnings: usize = 0,
    status_closed: usize = 0,

    fn execute(context: *anyopaque, command_id: []const u8) anyerror!void {
        const self: *TestState = @ptrCast(@alignCast(context));
        try self.executed.append(std.testing.allocator, command_id);
    }

    fn notify(_: *anyopaque, _: notification_mod.INotification) notification_mod.INotificationHandle {
        return noop_handle;
    }
    fn ignored(_: *anyopaque, _: notification_mod.NotificationMessage) void {}
    fn warn(context: *anyopaque, _: notification_mod.NotificationMessage) void {
        const self: *TestState = @ptrCast(@alignCast(context));
        self.warnings += 1;
    }
    fn prompt(_: *anyopaque, _: Severity, _: notification_mod.NotificationMessage, _: []const notification_mod.IPromptChoice, _: ?notification_mod.IPromptOptions) notification_mod.INotificationHandle {
        return noop_handle;
    }
    fn status(context: *anyopaque, message: notification_mod.NotificationMessage, _: ?notification_mod.IStatusMessageOptions) notification_mod.IStatusHandle {
        const self: *TestState = @ptrCast(@alignCast(context));
        switch (message) {
            .text => |text| self.statuses.append(std.testing.allocator, text) catch {},
            else => {},
        }
        return .{ .context = context, .close_fn = closeStatus };
    }
    fn closeStatus(context: *anyopaque) void {
        const self: *TestState = @ptrCast(@alignCast(context));
        self.status_closed += 1;
    }
};

const Severity = @import("../../../base/common/severity.zig").Severity;

var noop_notification: notification_mod.NoOpNotification = .{};
var noop_handle = noop_notification.interface();

test "abstract service dispatches matched keybindings and tracks chord mode" {
    const allocator = std.testing.allocator;
    var state = TestState{
        .executed = .empty,
        .statuses = .empty,
    };
    defer state.executed.deinit(std.testing.allocator);
    defer state.statuses.deinit(std.testing.allocator);

    var context_service = contextkey_service.init(allocator);
    defer context_service.deinit();

    var resolved = (try test_util.createUSLayoutResolvedKeybinding(allocator, key_codes.KeyMod.CtrlCmd | @backingInt(KeyCode.KeyA), .Linux)).?;
    defer resolved.deinit();
    var item = try ResolvedKeybindingItem.init(allocator, resolved.interface(), "test.command", null, null, true, null, false, false);
    defer item.deinit(allocator);

    var resolver = try KeybindingResolver.init(allocator, &.{&item}, &.{});
    defer resolver.deinit();

    const notification = notification_mod.INotificationService{
        .context = &state,
        .notify_fn = TestState.notify,
        .info_fn = TestState.ignored,
        .warn_fn = TestState.warn,
        .error_fn = TestState.ignored,
        .prompt_fn = TestState.prompt,
        .status_fn = TestState.status,
    };

    const CallbackCtx = struct {
        resolved: *@TypeOf(resolved),

        fn resolveEvent(context: *anyopaque, _: Allocator, event: IKeyboardEvent) anyerror!?ResolvedKeybinding {
            const self: *@This() = @ptrCast(@alignCast(context));
            if (event.ctrl and !event.shift and !event.alt and !event.meta and event.key_code == .KeyA) {
                return self.resolved.interface();
            }
            return null;
        }
        fn resolveBinding(_: *anyopaque, _: Allocator, _: key_bindings.Keybinding) anyerror![]ResolvedKeybinding {
            return &.{};
        }
        fn resolveUser(_: *anyopaque, _: Allocator, _: []const u8) anyerror![]ResolvedKeybinding {
            return &.{};
        }
        fn hasFocus(_: *anyopaque) bool {
            return true;
        }
    };
    var callback_context = CallbackCtx{ .resolved = &resolved };

    var service = AbstractKeybindingService.init(
        allocator,
        context_service.interface(),
        .{ .context = &state, .execute = TestState.execute },
        notification,
        &resolver,
        &callback_context,
        CallbackCtx.resolveEvent,
        CallbackCtx.resolveBinding,
        CallbackCtx.resolveUser,
        CallbackCtx.hasFocus,
    );
    defer service.deinit();

    const event = IKeyboardEvent{ .ctrl = true, .shift = false, .alt = false, .meta = false, .key_code = .KeyA };
    try std.testing.expect(service.dispatchEvent(event));
    try std.testing.expectEqual(@as(usize, 1), state.executed.items.len);
    try std.testing.expectEqualStrings("test.command", state.executed.items[0]);

    const soft = try service.softDispatch(allocator, event);
    try std.testing.expectEqual(ResultKind.KbFound, soft.kind);
    try std.testing.expectEqualStrings("test.command", soft.commandId.?);

    const no_match = IKeyboardEvent{ .ctrl = true, .shift = false, .alt = false, .meta = false, .key_code = .KeyB };
    try std.testing.expect(!service.dispatchEvent(no_match));
}
