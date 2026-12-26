// Port of the editor-action subset of
// `src/vs/workbench/services/keybinding/test/browser/keybindingService.test.ts`.
//
// The terminal workbench owns keybinding service creation (including user
// keybinding overrides) and resolves the editor action rules in the shared tab
// service. This test exercises that contract with an editor target instead of
// a DOM workbench.
const editor_all = @import("../../../../../editor/editor.all.zig");
const std = @import("std");
const testing = std.testing;

const key_codes = @import("../../../../../base/common/keyCodes.zig");
const key_bindings = @import("../../../../../base/common/keybindings.zig");
const item_module = @import("../../../../../platform/keybinding/common/resolvedKeybindingItem.zig");
const us_module = @import("../../../../../platform/keybinding/common/usLayoutResolvedKeybinding.zig");
const keybinding_mod = @import("../../browser/keybindingService.zig");
const editor_mod = @import("../../../../../editor/browser/widget/codeEditor/codeEditorWidgetTerminal.zig");
const Editor = editor_mod.Editor;

const KeybindingService = keybinding_mod.KeybindingService;
const ResolvedKeybindingItem = item_module.ResolvedKeybindingItem;
const USLayoutResolvedKeybinding = us_module.USLayoutResolvedKeybinding;
const keybindings_registry = @import("../../../../../platform/keybinding/common/keybindingsRegistry.zig");

const contextkey = @import("../../../../../platform/contextkey/common/contextkey.zig");

/// Focus keys the shared workbench context sets while an editor owns text
/// focus. The keybinding service evaluates the `when` clauses against it.
fn editorContext(allocator: std.mem.Allocator) !*contextkey.ContextKeyService {
    const context = try allocator.create(contextkey.ContextKeyService);
    context.* = contextkey.ContextKeyService.init(allocator);
    const text_focus = try context.createKey("textInputFocus", .{ .boolean = false });
    text_focus.set(.{ .boolean = true });
    const editor_focus = try context.createKey("editorTextFocus", .{ .boolean = false });
    editor_focus.set(.{ .boolean = true });
    return context;
}

/// The built-in editor defaults declared next to their commands.
fn editorDefaultRules(allocator: std.mem.Allocator) !keybindings_registry.KeybindingsRegistry {
    var registry = keybindings_registry.KeybindingsRegistry.init(allocator);
    errdefer registry.deinit();
    try editor_all.registerShortcutKeybindings(&registry);
    return registry;
}

/// Owns one override item and the resolved keybinding it borrows.
const Override = struct {
    allocator: std.mem.Allocator,
    resolved: *USLayoutResolvedKeybinding,
    item: *ResolvedKeybindingItem,

    fn create(allocator: std.mem.Allocator, encoded: u32, command: []const u8) !Override {
        const decoded = (try key_bindings.decodeKeybinding(allocator, .{ .single = encoded }, keybinding_mod.bindingOS())).?;
        defer key_bindings.freeChords(allocator, decoded);
        const resolved_value = (try USLayoutResolvedKeybinding.resolveKeybinding(allocator, decoded, keybinding_mod.bindingOS())).?;
        const resolved = try allocator.create(USLayoutResolvedKeybinding);
        errdefer allocator.destroy(resolved);
        resolved.* = resolved_value;
        errdefer resolved.deinit();
        const item = try allocator.create(ResolvedKeybindingItem);
        errdefer allocator.destroy(item);
        item.* = try ResolvedKeybindingItem.init(allocator, resolved.interface(), command, null, null, false, null, false, false);
        return .{ .allocator = allocator, .resolved = resolved, .item = item };
    }

    fn deinit(self: *Override) void {
        self.item.deinit(self.allocator);
        self.allocator.destroy(self.item);
        self.resolved.deinit();
        self.allocator.destroy(self.resolved);
    }
};

fn executeOnEditor(context: *anyopaque, command_id: []const u8) anyerror!void {
    const editor: *Editor = @ptrCast(@alignCast(context));
    _ = try editor.executeShortcutCommand(command_id);
}

const Host = struct {
    service: *KeybindingService,

    fn dispatchKey(context: *anyopaque, _: *anyopaque, event: @import("ui").KeyEvent) !bool {
        const self: *Host = @ptrCast(@alignCast(context));
        return self.service.dispatch(event);
    }

    fn lookupKey(context: *anyopaque, allocator: std.mem.Allocator, command_id: []const u8) !?@import("../../../../../base/common/keybindings.zig").ResolvedKeybinding {
        const self: *Host = @ptrCast(@alignCast(context));
        return self.service.service.lookupKeybinding(allocator, command_id, false);
    }
};

test "keybindingService: user overrides remove and add editor action bindings" {
    const allocator = testing.allocator;
    const editor = try editor_all.createFromText(allocator, testing.io, "abc", "test.txt", 40, 8);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    // `-undo` removes the default Ctrl+Z binding; Ctrl+U is a user addition.
    var removal = try Override.create(allocator, key_codes.KeyMod.CtrlCmd | @backingInt(key_codes.KeyCode.KeyZ), "-undo");
    defer removal.deinit();
    var addition = try Override.create(allocator, key_codes.KeyMod.CtrlCmd | @backingInt(key_codes.KeyCode.KeyU), "undo");
    defer addition.deinit();
    const overrides = [_]*const ResolvedKeybindingItem{ removal.item, addition.item };

    var rules = try editorDefaultRules(allocator);
    defer rules.deinit();
    const context = try editorContext(allocator);
    defer {
        context.deinit();
        allocator.destroy(context);
    }
    const service = try KeybindingService.initWithOptions(allocator, .{
        .rules = &.{},
        .contributions = &rules,
        .context = context,
        .executor = .{ .context = editor, .execute = executeOnEditor },
        .overrides = &overrides,
    });
    defer service.deinit();
    var host: Host = .{ .service = service };
    editor.attachKeybindingDispatch(.{ .context = &host, .dispatch = Host.dispatchKey, .lookup = Host.lookupKey });
    defer editor.attachKeybindingDispatch(null);

    try editor.insertText("X");
    {
        const value = try editor.model.getValue(.TextDefined, false);
        defer value.deinit();
        try testing.expectEqualStrings("Xabc", value.items);
    }

    // The removed default no longer resolves or executes undo.
    const ctrl_z = @import("ui").input.KeyEvent{ .key = .{ .char = 'z' }, .mods = .{ .ctrl = true } };
    try testing.expect(!service.dispatch(ctrl_z));
    {
        const value = try editor.model.getValue(.TextDefined, false);
        defer value.deinit();
        try testing.expectEqualStrings("Xabc", value.items);
    }

    // The user-added Ctrl+U runs the same editor command.
    const ctrl_u = @import("ui").input.KeyEvent{ .key = .{ .char = 'u' }, .mods = .{ .ctrl = true } };
    try testing.expect(service.dispatch(ctrl_u));
    {
        const value = try editor.model.getValue(.TextDefined, false);
        defer value.deinit();
        try testing.expectEqualStrings("abc", value.items);
    }

    // Editing keys still resolve through the same shared service.
    const backspace = @import("ui").input.KeyEvent{ .key = .backspace };
    try editor.setCursorPosition(.{ .lineNumber = 1, .column = 4 });
    try testing.expect(service.dispatch(backspace));
    {
        const value = try editor.model.getValue(.TextDefined, false);
        defer value.deinit();
        try testing.expectEqualStrings("ab", value.items);
    }
}

test "keybindingService: editor action rules execute on the targeted editor" {
    const allocator = testing.allocator;
    var catalog = try @import("../../../language/common/languageCatalog.zig").WorkbenchLanguageCatalog.create(allocator, testing.io);
    defer catalog.deinit();
    const editor = try editor_all.createWithLanguageCatalog(allocator, testing.io, "test.zig", 40, 8, catalog.interface());
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    var rules = try editorDefaultRules(allocator);
    defer rules.deinit();
    const context = try editorContext(allocator);
    defer {
        context.deinit();
        allocator.destroy(context);
    }
    const service = try KeybindingService.initWithOptions(allocator, .{ .rules = &.{}, .contributions = &rules, .context = context, .executor = .{ .context = editor, .execute = executeOnEditor } });
    defer service.deinit();
    var host: Host = .{ .service = service };
    editor.attachKeybindingDispatch(.{ .context = &host, .dispatch = Host.dispatchKey, .lookup = Host.lookupKey });
    defer editor.attachKeybindingDispatch(null);

    // Ctrl+A selects all, Ctrl+/ toggles the line comment through the editor
    // action table.
    const ctrl_a = @import("ui").input.KeyEvent{ .key = .{ .char = 'a' }, .mods = .{ .ctrl = true } };
    try testing.expect(service.dispatch(ctrl_a));
    const selections = try editor.getSelections();
    defer allocator.free(selections);
    try testing.expectEqual(@as(usize, 1), selections[0].endColumn);
    try editor.setCursorPosition(.{ .lineNumber = 1, .column = 1 });
    const ctrl_slash = @import("ui").input.KeyEvent{ .key = .{ .char = '/' }, .mods = .{ .ctrl = true } };
    try testing.expect(service.dispatch(ctrl_slash));
    const line = try editor.model.getLineContent(1);
    defer line.deinit();
    try testing.expectEqualStrings("// ", line.items);
}

test "KeybindingService: soft and real dispatch share the original event target" {
    const ui = @import("ui");
    const Counter = struct {
        calls: usize = 0,

        fn execute(ctx: *anyopaque, _: []const u8) !void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.calls += 1;
        }
    };
    var counter = Counter{};
    var window = try ui.Window.init(testing.allocator, .{ .cols = 10, .rows = 2 });
    defer window.deinit();
    const doc = window.document();
    const search = try doc.createElement(.div);
    const field = try search.appendChild(try doc.createElement(.div));
    const outside = try doc.createElement(.div);
    const when = contextkey.Expr{ .Defined = "localKey" };
    const service = try KeybindingService.init(testing.allocator, &.{.{
        .id = "local",
        .when = &when,
        .weight = 200,
        .bindings = .{ .primary = key_codes.KeyMod.Alt | @backingInt(key_codes.KeyCode.KeyD) },
    }}, .{ .context = &counter, .execute = Counter.execute });
    defer service.deinit();
    const scope = try service.context.interface().createScoped(search);
    defer scope.deinit();
    scope.setValue("localKey", .{ .boolean = true });
    var key = ui.KeyEvent{ .key = .{ .char = 'd' }, .mods = .{ .alt = true }, .target = field, .current_target = outside };
    try testing.expectEqual(.KbFound, service.softDispatch(key).kind);
    try testing.expectEqual(0, counter.calls);
    try testing.expect(service.dispatch(key));
    key.target = outside;
    key.current_target = search;
    try testing.expectEqual(.NoMatchingKb, service.softDispatch(key).kind);
    try testing.expect(!service.dispatch(key));
    try testing.expectEqual(1, counter.calls);
}

test "keybindingService: bubbling (^command) runs without preventing default" {
    const ui = @import("ui");
    const Counter = struct {
        calls: usize = 0,
        fn execute(ctx: *anyopaque, _: []const u8) !void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.calls += 1;
        }
    };
    var counter = Counter{};
    const service = try KeybindingService.init(testing.allocator, &.{.{
        .id = "^spy.command",
        .weight = 200,
        .bindings = .{ .primary = key_codes.KeyMod.CtrlCmd | @backingInt(key_codes.KeyCode.KeyK) },
    }}, .{ .context = &counter, .execute = Counter.execute });
    defer service.deinit();

    const key = ui.KeyEvent{ .key = .{ .char = 'k' }, .mods = .{ .ctrl = true } };
    try testing.expect(!service.dispatch(key));
    try testing.expectEqual(@as(usize, 1), counter.calls);
    try testing.expectEqualStrings("spy.command", service.lastCommand().?);
}

test "keybindingService: resolveUserBinding, aliases, and zero-leak dispatch" {
    const ui = @import("ui");
    const Counter = struct {
        last: ?[]const u8 = null,
        calls: usize = 0,
        fn execute(ctx: *anyopaque, id: []const u8) !void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.last = id;
            self.calls += 1;
        }
    };
    var counter = Counter{};
    var registry = keybindings_registry.KeybindingsRegistry.initForOS(testing.allocator, keybinding_mod.bindingOS());
    defer registry.deinit();
    _ = try registry.registerKeybindingRule(.{
        .id = "source.cmd",
        .weight = 200,
        .bindings = .{ .primary = key_codes.KeyMod.CtrlCmd | @backingInt(key_codes.KeyCode.KeyL) },
    });
    const alias_when = contextkey.Expr{ .Defined = "aliasActive" };
    try registry.registerKeybindingAlias(.{
        .command = "alias.cmd",
        .source = "source.cmd",
        .when = &alias_when,
    });

    const service = try KeybindingService.initWithOptions(testing.allocator, .{
        .rules = &.{},
        .contributions = &registry,
        .executor = .{ .context = &counter, .execute = Counter.execute },
    });
    defer service.deinit();

    // Alias resolves when its condition holds and falls back to source otherwise.
    const ctrl_l = ui.KeyEvent{ .key = .{ .char = 'l' }, .mods = .{ .ctrl = true } };
    try testing.expect(service.dispatch(ctrl_l));
    try testing.expectEqualStrings("source.cmd", counter.last.?);
    const alias_key = try service.context.createKey("aliasActive", .{ .boolean = true });
    alias_key.set(.{ .boolean = true });
    try testing.expect(service.dispatch(ctrl_l));
    try testing.expectEqualStrings("alias.cmd", counter.last.?);

    // dispatchByUserSettingsLabel resolves via resolveUserBinding.
    try service.service.dispatchByUserSettingsLabel("ctrl+l");
    try testing.expectEqual(@as(usize, 3), counter.calls);

    // Repeated dispatch and softDispatch do not grow the service arena.
    const before_arena = service.arena.queryCapacity();
    const unmatched = ui.KeyEvent{ .key = .{ .char = 'x' } };
    for (0..256) |_| {
        try testing.expect(!service.dispatch(unmatched));
        try testing.expectEqual(.NoMatchingKb, service.softDispatch(unmatched).kind);
    }
    try testing.expectEqual(before_arena, service.arena.queryCapacity());
}
