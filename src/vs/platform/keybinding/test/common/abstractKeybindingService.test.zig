// Port of the dispatch/chord cases of
// `src/vs/platform/keybinding/test/common/abstractKeybindingService.test.ts`.
// The appendKeybinding/single-modifier cases and the remaining chord-sharing
// cases are still to be ported.
const std = @import("std");
const Allocator = std.mem.Allocator;
const key_codes = @import("../../../../base/common/keyCodes.zig");
const key_bindings = @import("../../../../base/common/keybindings.zig");
const severity = @import("../../../../base/common/severity.zig").Severity;
const contextkey = @import("../../../contextkey/common/contextkey.zig");
const notification_mod = @import("../../../notification/common/notification.zig");
const resolver_mod = @import("../../common/keybindingResolver.zig");
const item_mod = @import("../../common/resolvedKeybindingItem.zig");
const abstract_mod = @import("../../common/abstractKeybindingService.zig");
const test_util = @import("./keybindingsTestUtils.zig");

const KeyCode = key_codes.KeyCode;
const IKeyboardEvent = @import("../../common/keybinding.zig").IKeyboardEvent;
const ResolvedKeybinding = key_bindings.ResolvedKeybinding;

const Harness = struct {
    allocator: Allocator,
    arena: std.heap.ArenaAllocator,
    context_service: contextkey.ContextKeyService,
    resolved: std.ArrayList(*@import("../../common/usLayoutResolvedKeybinding.zig").USLayoutResolvedKeybinding),
    items: std.ArrayList(*item_mod.ResolvedKeybindingItem),
    resolver: resolver_mod.KeybindingResolver,
    executed: std.ArrayList([]const u8),
    statuses: std.ArrayList([]const u8),
    statuses_closed: std.ArrayList([]const u8),
    focused: bool = true,
    service: abstract_mod.AbstractKeybindingService,

    fn init(allocator: Allocator, encoded_keybindings: []const u32) !*Harness {
        const self = try allocator.create(Harness);
        self.* = .{
            .allocator = allocator,
            .arena = std.heap.ArenaAllocator.init(allocator),
            .context_service = contextkey.ContextKeyService.init(allocator),
            .resolved = .empty,
            .items = .empty,
            .resolver = undefined,
            .executed = .empty,
            .statuses = .empty,
            .statuses_closed = .empty,
            .service = undefined,
        };
        for (encoded_keybindings, 0..) |encoded, index| {
            const resolved = (try test_util.createUSLayoutResolvedKeybinding(allocator, encoded, .Linux)) orelse continue;
            const held = try allocator.create(@TypeOf(resolved));
            held.* = resolved;
            try self.resolved.append(self.allocator, held);
            const item = try allocator.create(item_mod.ResolvedKeybindingItem);
            item.* = try item_mod.ResolvedKeybindingItem.init(
                allocator,
                held.interface(),
                try std.fmt.allocPrint(allocator, "command{d}", .{index}),
                null,
                null,
                true,
                null,
                false,
                false,
            );
            try self.items.append(self.allocator, item);
        }
        const item_ptrs = try allocator.alloc(*const item_mod.ResolvedKeybindingItem, self.items.items.len);
        for (self.items.items, 0..) |item, index| item_ptrs[index] = item;
        self.resolver = try resolver_mod.KeybindingResolver.init(allocator, item_ptrs, &.{});
        allocator.free(item_ptrs);

        self.service = abstract_mod.AbstractKeybindingService.init(
            allocator,
            self.context_service.interface(),
            .{ .context = self, .execute = executeCommand },
            notificationService(self),
            &self.resolver,
            self,
            resolveEvent,
            resolveBinding,
            resolveUser,
            hasFocus,
        );
        return self;
    }

    fn deinit(self: *Harness) void {
        self.service.deinit();
        self.resolver.deinit();
        for (self.items.items) |item| {
            if (item.command) |command| self.allocator.free(command);
            item.deinit(self.allocator);
            self.allocator.destroy(item);
        }
        self.items.deinit(self.allocator);
        for (self.resolved.items) |resolved| {
            resolved.deinit();
            self.allocator.destroy(resolved);
        }
        self.resolved.deinit(self.allocator);
        self.executed.deinit(self.allocator);
        self.statuses.deinit(self.allocator);
        self.statuses_closed.deinit(self.allocator);
        self.context_service.deinit();
        self.arena.deinit();
        self.allocator.destroy(self);
    }

    fn executeCommand(context: *anyopaque, command_id: []const u8) anyerror!void {
        const self: *Harness = @ptrCast(@alignCast(context));
        try self.executed.append(self.allocator, command_id);
    }

    fn setWhen(self: *Harness, index: usize, when: ?*const contextkey.Expr) void {
        self.items.items[index].when = when;
    }

    fn setContext(self: *Harness, key: []const u8, value: contextkey.ContextKeyValue) !void {
        const handle = try self.context_service.createKey(key, .{ .undefined_value = {} });
        handle.set(value);
    }

    fn setCommand(self: *Harness, index: usize, command: ?[]const u8) !void {
        const item = self.items.items[index];
        if (item.command) |old| self.allocator.free(old);
        if (command) |value| {
            const bubble = value.len > 0 and value[0] == '^';
            item.command = try self.allocator.dupe(u8, if (bubble) value[1..] else value);
            item.bubble = bubble;
        } else {
            item.command = null;
            item.bubble = false;
        }
        try self.rebuildResolver();
    }

    fn rebuildResolver(self: *Harness) !void {
        self.resolver.deinit();
        const item_ptrs = try self.allocator.alloc(*const item_mod.ResolvedKeybindingItem, self.items.items.len);
        defer self.allocator.free(item_ptrs);
        for (self.items.items, 0..) |item, index| item_ptrs[index] = item;
        self.resolver = try resolver_mod.KeybindingResolver.init(self.allocator, item_ptrs, &.{});
        self.service.resolver = &self.resolver;
    }

    fn resolveEvent(context: *anyopaque, _: Allocator, event: IKeyboardEvent) anyerror!?ResolvedKeybinding {
        const self: *Harness = @ptrCast(@alignCast(context));
        const allocator = self.arena.allocator();
        var encoded: u32 = @intCast(@backingInt(event.key_code));
        if (event.ctrl) encoded |= key_codes.KeyMod.CtrlCmd;
        if (event.shift) encoded |= key_codes.KeyMod.Shift;
        if (event.alt) encoded |= key_codes.KeyMod.Alt;
        if (event.meta) encoded |= key_codes.KeyMod.WinCtrl;
        const resolved = (try test_util.createUSLayoutResolvedKeybinding(allocator, encoded, .Linux)) orelse return null;
        const held = try allocator.create(@TypeOf(resolved));
        held.* = resolved;
        return held.interface();
    }

    fn resolveBinding(_: *anyopaque, _: Allocator, _: key_bindings.Keybinding) anyerror![]ResolvedKeybinding {
        return &.{};
    }

    fn resolveUser(_: *anyopaque, _: Allocator, _: []const u8) anyerror![]ResolvedKeybinding {
        return &.{};
    }

    fn hasFocus(context: *anyopaque) bool {
        const self: *Harness = @ptrCast(@alignCast(context));
        return self.focused;
    }
};

fn notificationService(harness: *Harness) notification_mod.INotificationService {
    return .{
        .context = harness,
        .notify_fn = notify,
        .info_fn = ignored,
        .warn_fn = ignored,
        .error_fn = ignored,
        .prompt_fn = prompt,
        .status_fn = status,
    };
}

fn notify(_: *anyopaque, _: notification_mod.INotification) notification_mod.INotificationHandle {
    return noopHandle();
}
fn ignored(_: *anyopaque, _: notification_mod.NotificationMessage) void {}
fn prompt(_: *anyopaque, _: severity, _: notification_mod.NotificationMessage, _: []const notification_mod.IPromptChoice, _: ?notification_mod.IPromptOptions) notification_mod.INotificationHandle {
    return noopHandle();
}
fn status(context: *anyopaque, message: notification_mod.NotificationMessage, _: ?notification_mod.IStatusMessageOptions) notification_mod.IStatusHandle {
    const self: *Harness = @ptrCast(@alignCast(context));
    const text = switch (message) {
        .text => |text| text,
        else => "",
    };
    const copy = self.arena.allocator().dupe(u8, text) catch "";
    self.statuses.append(self.allocator, copy) catch {};
    return .{ .context = self, .close_fn = closeStatus };
}
fn closeStatus(context: *anyopaque) void {
    const self: *Harness = @ptrCast(@alignCast(context));
    if (self.statuses.items.len > 0) {
        const last = self.statuses.items[self.statuses.items.len - 1];
        self.statuses_closed.append(self.allocator, last) catch {};
    }
}

var noop_notification: notification_mod.NoOpNotification = .{};
fn noopHandle() notification_mod.INotificationHandle {
    return noop_notification.interface();
}

fn eventFor(encoded: u32) IKeyboardEvent {
    const key_code: KeyCode = @fromBackingInt(@intCast(@as(u16, @intCast(encoded & 0xFF))));
    return .{
        .ctrl = (encoded & key_codes.KeyMod.CtrlCmd) != 0,
        .shift = (encoded & key_codes.KeyMod.Shift) != 0,
        .alt = (encoded & key_codes.KeyMod.Alt) != 0,
        .meta = (encoded & key_codes.KeyMod.WinCtrl) != 0,
        .key_code = key_code,
    };
}

test "a single-chord keybinding is dispatched correctly" {
    const allocator = std.testing.allocator;
    const harness = try Harness.init(allocator, &.{key_codes.KeyMod.CtrlCmd | @backingInt(KeyCode.KeyK)});
    defer harness.deinit();

    try std.testing.expect(harness.service.dispatchEvent(eventFor(key_codes.KeyMod.CtrlCmd | @backingInt(KeyCode.KeyK))));
    try std.testing.expectEqual(@as(usize, 1), harness.executed.items.len);
    try std.testing.expectEqualStrings("command0", harness.executed.items[0]);
    try std.testing.expectEqual(@as(usize, 0), harness.statuses.items.len);
}

test "a multi-chord keybinding is dispatched correctly" {
    const allocator = std.testing.allocator;
    const encoded = key_codes.KeyChord(key_codes.KeyMod.CtrlCmd | @backingInt(KeyCode.KeyK), key_codes.KeyMod.CtrlCmd | @backingInt(KeyCode.KeyI));
    const harness = try Harness.init(allocator, &.{encoded});
    defer harness.deinit();

    const first = eventFor(key_codes.KeyMod.CtrlCmd | @backingInt(KeyCode.KeyK));
    try std.testing.expect(harness.service.dispatchEvent(first));
    try std.testing.expectEqual(@as(usize, 0), harness.executed.items.len);
    try std.testing.expectEqual(@as(usize, 1), harness.statuses.items.len);
    try std.testing.expect(std.mem.indexOf(u8, harness.statuses.items[0], "Waiting for second key of chord") != null);

    const second = eventFor(key_codes.KeyMod.CtrlCmd | @backingInt(KeyCode.KeyI));
    try std.testing.expect(harness.service.dispatchEvent(second));
    try std.testing.expectEqual(@as(usize, 1), harness.executed.items.len);
    try std.testing.expectEqualStrings("command0", harness.executed.items[0]);
    try std.testing.expectEqual(@as(usize, 1), harness.statuses_closed.items.len);
}

test "chord mode quits for invalid chords" {
    const allocator = std.testing.allocator;
    const encoded = key_codes.KeyChord(key_codes.KeyMod.CtrlCmd | @backingInt(KeyCode.KeyK), key_codes.KeyMod.CtrlCmd | @backingInt(KeyCode.KeyI));
    const harness = try Harness.init(allocator, &.{encoded});
    defer harness.deinit();

    try std.testing.expect(harness.service.dispatchEvent(eventFor(key_codes.KeyMod.CtrlCmd | @backingInt(KeyCode.KeyK))));
    try std.testing.expect(harness.service.dispatchEvent(eventFor(key_codes.KeyMod.CtrlCmd | @backingInt(KeyCode.KeyB))));
    try std.testing.expectEqual(@as(usize, 0), harness.executed.items.len);
    try std.testing.expect(!harness.service.inChordMode());
    try std.testing.expectEqual(@as(usize, 2), harness.statuses.items.len);
    try std.testing.expect(std.mem.indexOf(u8, harness.statuses.items[1], "is not a command") != null);
}

test "a single-chord keybinding with an empty string command ID unbinds it" {
    const allocator = std.testing.allocator;
    const harness = try Harness.init(allocator, &.{key_codes.KeyMod.CtrlCmd | @backingInt(KeyCode.KeyK)});
    defer harness.deinit();
    try harness.setCommand(0, "");

    try std.testing.expect(!harness.service.dispatchEvent(eventFor(key_codes.KeyMod.CtrlCmd | @backingInt(KeyCode.KeyK))));
    try std.testing.expectEqual(@as(usize, 0), harness.executed.items.len);
    try std.testing.expectEqual(@as(usize, 0), harness.statuses.items.len);
}

test "a single-chord keybinding with a null command ID unbinds it" {
    const allocator = std.testing.allocator;
    const harness = try Harness.init(allocator, &.{key_codes.KeyMod.CtrlCmd | @backingInt(KeyCode.KeyK)});
    defer harness.deinit();
    try harness.setCommand(0, null);

    try std.testing.expect(!harness.service.dispatchEvent(eventFor(key_codes.KeyMod.CtrlCmd | @backingInt(KeyCode.KeyK))));
    try std.testing.expectEqual(@as(usize, 0), harness.executed.items.len);
    try std.testing.expectEqual(@as(usize, 0), harness.statuses.items.len);
}

fn twoChordEncoded() u32 {
    return key_codes.KeyChord(key_codes.KeyMod.CtrlCmd | @backingInt(KeyCode.KeyK), key_codes.KeyMod.CtrlCmd | @backingInt(KeyCode.KeyI));
}

test "a multi-chord keybinding with an empty-string command ID keeps the keybinding until the second chord" {
    const allocator = std.testing.allocator;
    const encoded = twoChordEncoded();
    const harness = try Harness.init(allocator, &.{ encoded, encoded });
    defer harness.deinit();
    try harness.setCommand(0, "myCommand");
    try harness.setCommand(1, "");

    try std.testing.expect(harness.service.dispatchEvent(eventFor(key_codes.KeyMod.CtrlCmd | @backingInt(KeyCode.KeyK))));
    try std.testing.expectEqual(@as(usize, 0), harness.executed.items.len);
    try std.testing.expectEqual(@as(usize, 1), harness.statuses.items.len);

    try std.testing.expect(harness.service.dispatchEvent(eventFor(key_codes.KeyMod.CtrlCmd | @backingInt(KeyCode.KeyI))));
    try std.testing.expectEqual(@as(usize, 0), harness.executed.items.len);
    try std.testing.expectEqual(@as(usize, 2), harness.statuses.items.len);
    try std.testing.expect(std.mem.indexOf(u8, harness.statuses.items[1], "is not a command") != null);
    try std.testing.expectEqual(@as(usize, 1), harness.statuses_closed.items.len);
}

test "modifier-only keys are not dispatched" {
    const allocator = std.testing.allocator;
    const harness = try Harness.init(allocator, &.{
        @backingInt(KeyCode.Ctrl), @backingInt(KeyCode.Meta),
        @backingInt(KeyCode.Alt),  @backingInt(KeyCode.Shift),
        key_codes.KeyMod.CtrlCmd,  key_codes.KeyMod.WinCtrl,
        key_codes.KeyMod.Alt,      key_codes.KeyMod.Shift,
    });
    defer harness.deinit();

    try std.testing.expect(!harness.service.dispatchEvent(eventFor(@backingInt(KeyCode.Ctrl))));
    try std.testing.expect(!harness.service.dispatchEvent(eventFor(key_codes.KeyMod.CtrlCmd)));
    try std.testing.expectEqual(@as(usize, 0), harness.executed.items.len);
    try std.testing.expectEqual(@as(usize, 0), harness.statuses.items.len);
}

test "keybindings are not dispatched while an IME composition is in progress" {
    const allocator = std.testing.allocator;
    const harness = try Harness.init(allocator, &.{@backingInt(KeyCode.Enter)});
    defer harness.deinit();

    const composing = IKeyboardEvent{ .ctrl = false, .shift = false, .alt = false, .meta = false, .key_code = .KEY_IN_COMPOSITION };
    try std.testing.expect(!harness.service.dispatchEvent(composing));
    try std.testing.expectEqual(@as(usize, 0), harness.executed.items.len);
    const soft = try harness.service.softDispatch(allocator, composing);
    try std.testing.expectEqual(@import("../../common/keybindingResolver.zig").ResultKind.NoMatchingKb, soft.kind);

    const enter = eventFor(@backingInt(KeyCode.Enter));
    try std.testing.expect(harness.service.dispatchEvent(enter));
    try std.testing.expectEqual(@as(usize, 1), harness.executed.items.len);
    const after = try harness.service.softDispatch(allocator, enter);
    try std.testing.expectEqual(@import("../../common/keybindingResolver.zig").ResultKind.KbFound, after.kind);
}

test "a multi-chord keybinding with a null command ID keeps the keybinding until the second chord" {
    const allocator = std.testing.allocator;
    const encoded = twoChordEncoded();
    const harness = try Harness.init(allocator, &.{ encoded, encoded });
    defer harness.deinit();
    try harness.setCommand(0, "myCommand");
    try harness.setCommand(1, null);

    try std.testing.expect(harness.service.dispatchEvent(eventFor(key_codes.KeyMod.CtrlCmd | @backingInt(KeyCode.KeyK))));
    try std.testing.expectEqual(@as(usize, 0), harness.executed.items.len);
    try std.testing.expect(harness.service.dispatchEvent(eventFor(key_codes.KeyMod.CtrlCmd | @backingInt(KeyCode.KeyI))));
    try std.testing.expectEqual(@as(usize, 0), harness.executed.items.len);
    try std.testing.expectEqual(@as(usize, 2), harness.statuses.items.len);
    try std.testing.expectEqual(@as(usize, 1), harness.statuses_closed.items.len);
}

test "can trigger command that is sharing keybinding with chord" {
    const allocator = std.testing.allocator;
    var factory = contextkey.ContextKeyExpr.init(allocator);
    defer factory.deinit();

    const chord = key_codes.KeyChord(key_codes.KeyMod.CtrlCmd | @backingInt(KeyCode.KeyK), key_codes.KeyMod.CtrlCmd | @backingInt(KeyCode.KeyX));
    const harness = try Harness.init(allocator, &.{ chord, key_codes.KeyMod.CtrlCmd | @backingInt(KeyCode.KeyK) });
    defer harness.deinit();
    try harness.setCommand(0, "chordCommand");
    try harness.setCommand(1, "simpleCommand");
    harness.setWhen(1, try factory.has("key1"));

    try harness.setContext("key1", .{ .boolean = true });
    try std.testing.expect(harness.service.dispatchEvent(eventFor(key_codes.KeyMod.CtrlCmd | @backingInt(KeyCode.KeyK))));
    try std.testing.expectEqual(@as(usize, 1), harness.executed.items.len);
    try std.testing.expectEqualStrings("simpleCommand", harness.executed.items[0]);
    try std.testing.expectEqual(@as(usize, 0), harness.statuses.items.len);
    harness.executed.clearRetainingCapacity();

    try harness.setContext("key1", .{ .undefined_value = {} });
    try std.testing.expect(harness.service.dispatchEvent(eventFor(key_codes.KeyMod.CtrlCmd | @backingInt(KeyCode.KeyK))));
    try std.testing.expectEqual(@as(usize, 0), harness.executed.items.len);
    try std.testing.expectEqual(@as(usize, 1), harness.statuses.items.len);

    try std.testing.expect(harness.service.dispatchEvent(eventFor(key_codes.KeyMod.CtrlCmd | @backingInt(KeyCode.KeyX))));
    try std.testing.expectEqual(@as(usize, 1), harness.executed.items.len);
    try std.testing.expectEqualStrings("chordCommand", harness.executed.items[0]);
    try std.testing.expectEqual(@as(usize, 1), harness.statuses_closed.items.len);
}

test "cannot trigger chord if command is overwriting" {
    const allocator = std.testing.allocator;
    var factory = contextkey.ContextKeyExpr.init(allocator);
    defer factory.deinit();

    const chord = key_codes.KeyChord(key_codes.KeyMod.CtrlCmd | @backingInt(KeyCode.KeyK), key_codes.KeyMod.CtrlCmd | @backingInt(KeyCode.KeyX));
    const harness = try Harness.init(allocator, &.{ chord, key_codes.KeyMod.CtrlCmd | @backingInt(KeyCode.KeyK) });
    defer harness.deinit();
    try harness.setCommand(0, "chordCommand");
    try harness.setCommand(1, "simpleCommand");
    harness.setWhen(0, try factory.has("key1"));

    try harness.setContext("key1", .{ .undefined_value = {} });
    try std.testing.expect(harness.service.dispatchEvent(eventFor(key_codes.KeyMod.CtrlCmd | @backingInt(KeyCode.KeyK))));
    try std.testing.expectEqualStrings("simpleCommand", harness.executed.items[0]);

    try harness.setContext("key1", .{ .boolean = true });
    try std.testing.expect(harness.service.dispatchEvent(eventFor(key_codes.KeyMod.CtrlCmd | @backingInt(KeyCode.KeyK))));
    try std.testing.expectEqual(@as(usize, 2), harness.executed.items.len);
    try std.testing.expectEqualStrings("simpleCommand", harness.executed.items[1]);
    try std.testing.expectEqual(@as(usize, 0), harness.statuses.items.len);

    try std.testing.expect(!harness.service.dispatchEvent(eventFor(key_codes.KeyMod.CtrlCmd | @backingInt(KeyCode.KeyX))));
    try std.testing.expectEqual(@as(usize, 2), harness.executed.items.len);
}

test "can have spying command" {
    const allocator = std.testing.allocator;
    const harness = try Harness.init(allocator, &.{key_codes.KeyMod.CtrlCmd | @backingInt(KeyCode.KeyK)});
    defer harness.deinit();
    try harness.setCommand(0, "^simpleCommand");

    try std.testing.expect(!harness.service.dispatchEvent(eventFor(key_codes.KeyMod.CtrlCmd | @backingInt(KeyCode.KeyK))));
    try std.testing.expectEqual(@as(usize, 1), harness.executed.items.len);
    try std.testing.expectEqualStrings("simpleCommand", harness.executed.items[0]);
    try std.testing.expectEqual(@as(usize, 0), harness.statuses.items.len);
}

fn expectedLabel(allocator: Allocator, encoded: u32) ![]u8 {
    var resolved = (try test_util.createUSLayoutResolvedKeybinding(allocator, encoded, .Linux)).?;
    defer resolved.deinit();
    return allocator.dupe(u8, resolved.base.getLabel().?);
}

test "appendKeybinding appends label when command has a keybinding" {
    const allocator = std.testing.allocator;
    const encoded = key_codes.KeyMod.CtrlCmd | @backingInt(KeyCode.KeyK);
    const harness = try Harness.init(allocator, &.{encoded});
    defer harness.deinit();
    try harness.setCommand(0, "myCommand");

    const label = try expectedLabel(allocator, encoded);
    defer allocator.free(label);
    const result = try harness.service.appendKeybinding(allocator, "My Label", "myCommand", false);
    defer allocator.free(result);
    const expected = try std.fmt.allocPrint(allocator, "My Label ({s})", .{label});
    defer allocator.free(expected);
    try std.testing.expectEqualStrings(expected, result);
}

test "appendKeybinding returns only the label without a keybinding" {
    const allocator = std.testing.allocator;
    const harness = try Harness.init(allocator, &.{});
    defer harness.deinit();

    const result = try harness.service.appendKeybinding(allocator, "My Label", "myCommand", false);
    defer allocator.free(result);
    try std.testing.expectEqualStrings("My Label", result);
}

test "appendKeybinding returns only the label for a null command" {
    const allocator = std.testing.allocator;
    const harness = try Harness.init(allocator, &.{key_codes.KeyMod.CtrlCmd | @backingInt(KeyCode.KeyK)});
    defer harness.deinit();

    const result = try harness.service.appendKeybinding(allocator, "My Label", null, false);
    defer allocator.free(result);
    try std.testing.expectEqualStrings("My Label", result);
}

test "appendKeybinding returns only the label for an undefined command" {
    const allocator = std.testing.allocator;
    const harness = try Harness.init(allocator, &.{key_codes.KeyMod.CtrlCmd | @backingInt(KeyCode.KeyK)});
    defer harness.deinit();

    const result = try harness.service.appendKeybinding(allocator, "My Label", null, false);
    defer allocator.free(result);
    try std.testing.expectEqualStrings("My Label", result);
}

test "appendKeybinding returns only the label for an empty command" {
    const allocator = std.testing.allocator;
    const harness = try Harness.init(allocator, &.{key_codes.KeyMod.CtrlCmd | @backingInt(KeyCode.KeyK)});
    defer harness.deinit();
    try harness.setCommand(0, "myCommand");

    const result = try harness.service.appendKeybinding(allocator, "My Label", "", false);
    defer allocator.free(result);
    try std.testing.expectEqualStrings("My Label", result);
}

test "appendKeybinding appends when the command context matches" {
    const allocator = std.testing.allocator;
    var factory = contextkey.ContextKeyExpr.init(allocator);
    defer factory.deinit();
    const encoded = key_codes.KeyMod.CtrlCmd | @backingInt(KeyCode.KeyK);
    const harness = try Harness.init(allocator, &.{encoded});
    defer harness.deinit();
    try harness.setCommand(0, "myCommand");
    harness.setWhen(0, try factory.has("key1"));
    try harness.setContext("key1", .{ .boolean = true });

    const label = try expectedLabel(allocator, encoded);
    defer allocator.free(label);
    const result = try harness.service.appendKeybinding(allocator, "My Label", "myCommand", false);
    defer allocator.free(result);
    const expected = try std.fmt.allocPrint(allocator, "My Label ({s})", .{label});
    defer allocator.free(expected);
    try std.testing.expectEqualStrings(expected, result);
}

test "appendKeybinding returns only the label when context does not match and is enforced" {
    const allocator = std.testing.allocator;
    var factory = contextkey.ContextKeyExpr.init(allocator);
    defer factory.deinit();
    const harness = try Harness.init(allocator, &.{key_codes.KeyMod.CtrlCmd | @backingInt(KeyCode.KeyK)});
    defer harness.deinit();
    try harness.setCommand(0, "myCommand");
    harness.setWhen(0, try factory.has("key1"));
    try harness.setContext("key1", .{ .undefined_value = {} });

    const result = try harness.service.appendKeybinding(allocator, "My Label", "myCommand", true);
    defer allocator.free(result);
    try std.testing.expectEqualStrings("My Label", result);
}

test "appendKeybinding appends when context does not match but is not enforced" {
    const allocator = std.testing.allocator;
    var factory = contextkey.ContextKeyExpr.init(allocator);
    defer factory.deinit();
    const encoded = key_codes.KeyMod.CtrlCmd | @backingInt(KeyCode.KeyK);
    const harness = try Harness.init(allocator, &.{encoded});
    defer harness.deinit();
    try harness.setCommand(0, "myCommand");
    harness.setWhen(0, try factory.has("key1"));
    try harness.setContext("key1", .{ .undefined_value = {} });

    const label = try expectedLabel(allocator, encoded);
    defer allocator.free(label);
    const result = try harness.service.appendKeybinding(allocator, "My Label", "myCommand", false);
    defer allocator.free(result);
    const expected = try std.fmt.allocPrint(allocator, "My Label ({s})", .{label});
    defer allocator.free(expected);
    try std.testing.expectEqualStrings(expected, result);
}

test "appendKeybinding appends even when the label is empty" {
    const allocator = std.testing.allocator;
    const encoded = key_codes.KeyMod.CtrlCmd | @backingInt(KeyCode.KeyK);
    const harness = try Harness.init(allocator, &.{encoded});
    defer harness.deinit();
    try harness.setCommand(0, "myCommand");

    const label = try expectedLabel(allocator, encoded);
    defer allocator.free(label);
    const result = try harness.service.appendKeybinding(allocator, "", "myCommand", false);
    defer allocator.free(result);
    const expected = try std.fmt.allocPrint(allocator, " ({s})", .{label});
    defer allocator.free(expected);
    try std.testing.expectEqualStrings(expected, result);
}

test "chord mode times out via window deadline queue on blur (500ms) and inactivity (5s)" {
    const allocator = std.testing.allocator;
    const window_dispatch = @import("../../../../base/common/windowDispatch.zig");
    const time_compat = @import("../../../../base/common/timeCompat.zig");
    var queue = window_dispatch.Queue{ .io = std.testing.io };
    defer queue.cancelScheduled();

    const encoded = key_codes.KeyChord(key_codes.KeyMod.CtrlCmd | @backingInt(KeyCode.KeyK), key_codes.KeyMod.CtrlCmd | @backingInt(KeyCode.KeyI));
    const harness = try Harness.init(allocator, &.{encoded});
    defer harness.deinit();
    harness.service.attachWindowQueue(&queue);

    // Entering chord mode schedules the 500ms focus check.
    const start = time_compat.milliTimestamp(std.testing.io);
    try std.testing.expect(harness.service.dispatchEvent(eventFor(key_codes.KeyMod.CtrlCmd | @backingInt(KeyCode.KeyK))));
    try std.testing.expect(harness.service.inChordMode());
    try std.testing.expect(queue.nextTimeout(start, 60_000) <= 600);

    // While focused, firing after 500ms keeps chord mode alive and reschedules the next 500ms check.
    _ = queue.dispatch(start + 600);
    try std.testing.expect(harness.service.inChordMode());
    try std.testing.expect(queue.nextTimeout(start + 600, 60_000) <= 600);

    // Firing after the 5s inactivity deadline leaves chord mode and closes the status message.
    _ = queue.dispatch(start + 6000);
    try std.testing.expect(!harness.service.inChordMode());
    try std.testing.expectEqual(@as(usize, 1), harness.statuses_closed.items.len);

    // When blurred, the 500ms check leaves chord mode immediately.
    const blur_start = time_compat.milliTimestamp(std.testing.io);
    try std.testing.expect(harness.service.dispatchEvent(eventFor(key_codes.KeyMod.CtrlCmd | @backingInt(KeyCode.KeyK))));
    try std.testing.expect(harness.service.inChordMode());
    harness.focused = false;
    _ = queue.dispatch(blur_start + 600);
    try std.testing.expect(!harness.service.inChordMode());
}

test "singleModifierDispatch cancels pending double-tap after 300ms timeout" {
    const allocator = std.testing.allocator;
    const window_dispatch = @import("../../../../base/common/windowDispatch.zig");
    const time_compat = @import("../../../../base/common/timeCompat.zig");
    var queue = window_dispatch.Queue{ .io = std.testing.io };
    defer queue.cancelScheduled();

    const harness = try Harness.init(allocator, &.{});
    defer harness.deinit();
    harness.service.attachWindowQueue(&queue);

    // First Ctrl tap arms the 300ms timer.
    const start = time_compat.milliTimestamp(std.testing.io);
    const ctrl_event = IKeyboardEvent{ .ctrl = true, .shift = false, .alt = false, .meta = false, .key_code = .Ctrl };
    try std.testing.expect(!harness.service.singleModifierDispatch(ctrl_event));
    try std.testing.expect(queue.nextTimeout(start, 60_000) <= 400);

    // After 300ms elapses, the modifier state is cleared so the next tap is a fresh first tap.
    _ = queue.dispatch(start + 500);
    try std.testing.expect(!harness.service.singleModifierDispatch(ctrl_event));
}
