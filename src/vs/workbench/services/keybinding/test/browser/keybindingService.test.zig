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

test "keybindingService: wildcard dispatch delivers the key event and static args" {
    const ui = @import("ui");
    const Capture = struct {
        calls: usize = 0,
        command: ?[]const u8 = null,
        args: ?*const std.json.Value = null,
        event: ?ui.KeyEvent = null,
        consumed: bool = true,

        fn execute(_: *anyopaque, _: []const u8) !void {}
        fn executeWildcard(ctx: *anyopaque, command_id: []const u8, args: ?*const std.json.Value, payload: ?*const anyopaque) !bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.calls += 1;
            self.command = command_id;
            self.args = args;
            self.event = @as(*const ui.KeyEvent, @ptrCast(@alignCast(payload.?))).*;
            return self.consumed;
        }
    };
    var capture = Capture{};
    var args_value = std.json.Value{ .integer = 1 };
    const allocator = testing.allocator;
    const wildcard = try allocator.create(ResolvedKeybindingItem);
    defer {
        wildcard.deinit(allocator);
        allocator.destroy(wildcard);
    }
    wildcard.* = try ResolvedKeybindingItem.initWildcard(allocator, "wild", &args_value, null, false, null, false);
    const overrides = [_]*const ResolvedKeybindingItem{wildcard};

    const service = try KeybindingService.initWithOptions(allocator, .{
        .rules = &.{},
        .executor = .{
            .context = &capture,
            .execute = Capture.execute,
            .execute_with_wildcard = Capture.executeWildcard,
        },
        .overrides = &overrides,
    });
    defer service.deinit();

    const star = ui.KeyEvent{ .key = .{ .char = '*' }, .mods = .{ .ctrl = true, .shift = true } };
    try testing.expect(service.dispatchWildcard(star));
    try testing.expectEqual(@as(usize, 1), capture.calls);
    try testing.expectEqualStrings("wild", capture.command.?);
    try testing.expect(capture.args == &args_value);
    try testing.expect(capture.event.?.key == .char and capture.event.?.key.char == '*');
    try testing.expect(capture.event.?.mods.ctrl and capture.event.?.mods.shift);

    // A concrete/window dispatch does not run the wildcard phase.
    try testing.expect(!service.dispatch(star));
    try testing.expectEqual(@as(usize, 1), capture.calls);
    try testing.expectEqual(.NoMatchingKb, service.softDispatch(star).kind);

    // A paste event is text input, not a wildcard key.
    var paste = star;
    paste.from_paste = true;
    try testing.expect(!service.dispatchWildcard(paste));
    try testing.expectEqual(@as(usize, 1), capture.calls);

    // Unconsumed wildcard commands let editor defaults handle the key.
    capture.consumed = false;
    try testing.expect(!service.dispatchWildcard(star));
    try testing.expectEqual(@as(usize, 2), capture.calls);
}

test "userKeybindings: <any> entries load as wildcard bindings and removals" {
    const allocator = testing.allocator;
    const io = testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "keybindings.json", .data =
        \\[
        \\  { "key": "<any>", "command": "wild", "when": "editorTextFocus" },
        \\  { "key": "<any>", "command": "-wild" }
        \\]
    });
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPathFile(io, "keybindings.json", &path_buffer);
    const loaded = try @import("../../browser/userKeybindings.zig").UserKeybindings.load(allocator, io, &.{path_buffer[0..path_len]});
    defer loaded.deinit();
    try testing.expectEqual(@as(usize, 1), loaded.userItems().len);
    try testing.expect(loaded.userItems()[0].is_wildcard);
    try testing.expect(loaded.userItems()[0].when != null);
    try testing.expectEqual(@as(usize, 1), loaded.removals().len);
    try testing.expect(loaded.removals()[0].is_wildcard);
    try testing.expectEqualStrings("-wild", loaded.removals()[0].command.?);
}

test "keybindingService: wildcard trigger JSON encodes key and static args" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var static_args = std.json.Value{ .integer = 7 };
    var event = @import("ui").KeyEvent{ .key = .{ .char = '*' }, .mods = .{ .ctrl = true } };
    const trigger = try keybinding_mod.wildcardTriggerJson(allocator, @ptrCast(&event), &static_args);
    const object = trigger.object;
    try testing.expectEqual(@as(i64, 7), object.get("args").?.integer);
    const key = object.get("key").?.object;
    try testing.expectEqualStrings("char", key.get("key").?.string);
    try testing.expectEqualStrings("*", key.get("char").?.string);
    try testing.expect(key.get("mods").?.object.get("ctrl").?.bool);
    try testing.expect(!key.get("mods").?.object.get("alt").?.bool);
}
