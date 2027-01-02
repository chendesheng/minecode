// Terminal application integration tests: CLI path classification, startup
// rendering, modal runtimes, shutdown/reload lifecycle, external editor mode,
// and pager integration.
const std = @import("std");
const Io = std.Io;
const ui = @import("ui");
const input = ui.input;
const View = @import("../vs/editor/standalone/browser/terminalEditorView.zig").View;
const stdin = @import("../vs/platform/environment/node/stdin.zig");
const pager = @import("../vs/workbench/contrib/files/browser/pager.zig");
const terminal_workbench = @import("../vs/workbench/electron-browser/terminalHost.zig");
const TerminalHostLoop = terminal_workbench.TerminalHostLoop;
const Workbench = terminal_workbench.TerminalWorkbench;
const TestWindow = @import("../vs/workbench/test/browser/workbenchTestServices.zig").TestWindow(
    Workbench,
    @import("../vs/editor/standalone/browser/terminalEditorView.zig").View.createWorkbenchHandle,
);
const desktop = @import("../vs/workbench/electron-browser/desktop.contribution.zig");
const desktop_main = @import("../vs/workbench/electron-browser/desktop.main.zig");
const native_window = @import("../vs/workbench/electron-browser/window.zig");
const cli_mod = @import("../vs/code/node/cli.zig");
const time_compat = @import("../vs/base/common/timeCompat.zig");
const ITextModel = @import("../vs/editor/common/model.zig").ITextModel;
const Position = @import("../vs/editor/common/core/position.zig").Position;
const Range = @import("../vs/editor/common/core/range.zig").Range;
const Selection = @import("../vs/editor/common/core/selection.zig").Selection;
const languages = @import("../vs/editor/common/languages.zig");
const session = @import("../vs/workbench/browser/parts/editor/editorSession.zig");
const FileEditorInput = @import("../vs/workbench/contrib/files/browser/editors/fileEditorInputTerminal.zig").FileEditorInput;
const FileEditorSerializer = @import("../vs/workbench/contrib/files/browser/editors/fileEditorInputTerminal.zig").FileEditorSerializer;
const EditorFactoryRegistry = @import("../vs/workbench/common/editor/editorFactory.zig").EditorFactoryRegistry;
const BackupService = @import("../vs/workbench/services/workingCopy/common/workingCopyBackupService.zig").WorkingCopyBackupService;
const WillShutdownEvent = @import("../vs/workbench/services/lifecycle/common/lifecycle.zig").WillShutdownEvent;
const ModalExtensions = @import("../vs/workbench/workbench.desktop.main.zig").ModalExtensions;
const VimRuntime = @import("../extensions/vim/src/vimRuntime.zig").VimRuntime;
const HelixRuntime = @import("../extensions/helix/src/helixRuntime.zig").HelixRuntime;
const terminal_markdown_preview = @import("../extensions/markdown-language-features/src/preview/previewTerminal.zig");

const reload_status = desktop_main.reload_status;
const ReloadState = desktop_main.ReloadState;
const SessionOnShutdown = desktop_main.SessionOnShutdown(std.meta.Child(@FieldType(Workbench, "part")));

test "app: first frame renders an SVG image preview without a mounted text view" {
    if (!ui.image_decode.magickwand_available) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{
        .sub_path = "badge.svg",
        .data = "<svg width='24' height='16'><rect width='24' height='16' fill='green'/></svg>",
    });
    var path: [Io.Dir.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPathFile(io, "badge.svg", &path);
    const window = try TestWindow.init(allocator, io, &.{path[0..len]}, 80, 20);
    defer window.deinit();
    const workbench = window.workbench;
    terminal_workbench.setImageProtocol(workbench, .unicode_placeholders);
    terminal_workbench.setCellPixelSize(workbench, 8, 16);
    try std.testing.expect(workbench.activeTab().?.isImage());
    var out: Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    var host = try TerminalHostLoop.init(workbench, &out.writer, null, null);
    try host.attachReadiness();
    defer host.deinit();
    try host.render();
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "\x1b_Ga=t,f=100") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "\u{10EEEE}") != null);
}

const TestHoverProvider = struct {
    fn provide(_: *anyopaque, _: @import("../vs/editor/common/model.zig").ITextModel, _: Position, _: @import("../vs/base/common/cancellation.zig").CancellationToken, _: ?*const languages.HoverContext) !?languages.Hover {
        return .{ .range = Range.init(1, 7, 1, 12), .contents = &.{.{ .value = "**value**" }} };
    }
};

test "app: quick input owns keyboard focus with an empty editor and extension host" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const window = try TestWindow.init(allocator, io, &.{}, 90, 24);
    defer window.deinit();
    const workbench = window.workbench;
    workbench.focusEditor();
    try std.testing.expectEqual(.editor, workbench.focus);
    try std.testing.expect(workbench.activeTab() == null);

    _ = try workbench.window_keybindings.get();
    const doc = workbench.ui_window.document();
    const listeners = doc.document_listeners.items.len;

    // A file picker is opened from the watermark/empty editor group. Merely
    // having a live extension host must not swallow typed characters.
    var open = ui.KeyEvent{ .key = .{ .char = 'p' }, .mods = .{ .ctrl = true } };
    workbench.ui_window.pointer = .text;
    _ = doc.setHoverTarget(doc.activeElement());
    try std.testing.expect(doc.hoverTarget() != null);
    doc.dispatchEvent(&open);
    try std.testing.expect(open.default_prevented);
    try std.testing.expect(doc.hoverTarget() == null);
    try std.testing.expectEqual(ui.Pointer.default, workbench.ui_window.pointer);
    try std.testing.expect(workbench.isQuickAccessOpen());
    try std.testing.expectEqual(listeners, doc.document_listeners.items.len);
    for ("tests") |ch| {
        var typed = ui.KeyEvent{ .key = .{ .char = ch } };
        doc.dispatchEvent(&typed);
        try std.testing.expect(typed.default_prevented);
    }
    try std.testing.expectEqualStrings("tests", workbench.quick_access.controller.pickerRef().value.items);

    var tab = ui.KeyEvent{ .key = .tab };
    doc.dispatchEvent(&tab);
    try std.testing.expect(tab.default_prevented);
    var escape = ui.KeyEvent{ .key = .escape };
    doc.dispatchEvent(&escape);
    try std.testing.expect(escape.default_prevented);
    try std.testing.expect(!workbench.isQuickAccessOpen());

    try std.testing.expectEqual(listeners, doc.document_listeners.items.len);
    var typed = ui.KeyEvent{ .key = .{ .char = 'x' } };
    doc.dispatchEvent(&typed);
    try std.testing.expect(!typed.default_prevented);
    const bindings = try workbench.window_keybindings.get();
    try std.testing.expect(bindings.softDispatch(tab).commandId == null);
    try std.testing.expect(bindings.softDispatch(escape).commandId == null);

    // A real editor has focus again. While the picker owns focus, Escape
    // closes it rather than rejecting a pending inline suggestion.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "inline.txt", .data = "sample" });
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPathFile(io, "inline.txt", &path_buffer);
    try workbench.openPath(path_buffer[0..path_len]);
    workbench.focusEditor();
    const editor_tab = workbench.activeTab().?;
    try std.testing.expect(editor_tab.view.isFocused());
    const Probe = struct {
        pending: bool = false,
        accepts: usize = 0,
        fn get(context: *anyopaque) *@This() {
            return @ptrCast(@alignCast(context));
        }
        fn enabled(_: *anyopaque) bool {
            return true;
        }
        fn request(context: *anyopaque, _: i64) !void {
            get(context).pending = true;
        }
        fn cancel(context: *anyopaque, _: bool) void {
            get(context).pending = false;
        }
        fn accepted(context: *anyopaque) !void {
            get(context).accepts += 1;
        }
        fn hasRequest(context: *anyopaque) bool {
            return get(context).pending;
        }
        fn noop(_: *anyopaque) void {}
    };
    var probe = Probe{};
    const Inline = @import("../vs/editor/contrib/inlineCompletions/browser/controller/inlineCompletionsController.zig").InlineCompletionsController;
    const Keys = @import("../vs/editor/contrib/inlineCompletions/browser/controller/inlineCompletionContextKeys.zig").InlineCompletionContextKeys;
    const context_keys = &workbench.context_keys;
    var keys = try Keys.init(context_keys.interface());
    defer keys.deinit();
    const ctrl = editor_tab.editor.getContribution(Inline).?;
    ctrl.bind(.{ .context = &probe, .window = &workbench.window_events, .keys = &keys, .has_request = Probe.hasRequest, .enabled = Probe.enabled, .request = Probe.request, .cancel = Probe.cancel, .accepted = Probe.accepted, .refresh = Probe.noop, .detach = Probe.noop });
    defer ctrl.unbind();
    doc.dispatchEvent(&open);
    try std.testing.expect(open.default_prevented);
    try std.testing.expect(!editor_tab.view.isFocused());
    try ctrl.trigger();
    try std.testing.expect(probe.pending);
    doc.dispatchEvent(&escape);
    try std.testing.expect(escape.default_prevented);
    try std.testing.expect(!workbench.isQuickAccessOpen());
    try std.testing.expect(probe.pending);
    try std.testing.expect(editor_tab.view.isFocused());
    try std.testing.expectEqual(listeners, doc.document_listeners.items.len);
    try std.testing.expect(ctrl.show(.init(1, 1, 1, 1), "new ", false, null));
    try std.testing.expectEqualStrings("editor.action.inlineSuggest.commit", bindings.softDispatch(tab).commandId orelse "");
    try workbench.commands.execute("editor.action.toggleTabFocusMode");
    try std.testing.expect(bindings.softDispatch(tab).commandId == null);
    try workbench.commands.execute("editor.action.toggleTabFocusMode");
    try std.testing.expectEqualStrings("editor.action.inlineSuggest.hide", bindings.softDispatch(escape).commandId orelse "");
    doc.dispatchEvent(&escape);
    try std.testing.expect(escape.default_prevented and !probe.pending);
    try std.testing.expect(!editor_tab.view.ghost_text.isVisible());

    try ctrl.trigger();
    try std.testing.expect(ctrl.show(.init(1, 1, 1, 1), "\tindent", false, null));
    try std.testing.expect(context_keys.getValue("inlineSuggestionHasIndentation").boolean);
    try std.testing.expect(!context_keys.getValue("inlineSuggestionHasIndentationLessThanTabSize").boolean);
    try std.testing.expectEqualStrings("tab", bindings.softDispatch(tab).commandId orelse "");
    doc.dispatchEvent(&escape);

    try ctrl.trigger();
    try std.testing.expect(ctrl.show(.init(1, 5, 1, 6), "z", true, .init(1, 5)));
    try std.testing.expectEqualStrings("editor.action.inlineSuggest.jump", bindings.softDispatch(tab).commandId orelse "");
    doc.dispatchEvent(&tab);
    try std.testing.expectEqual(5, editor_tab.editor.modelCursorPosition().column);
    try std.testing.expectEqual(0, probe.accepts);
    try std.testing.expectEqualStrings("editor.action.inlineSuggest.commit", bindings.softDispatch(tab).commandId orelse "");
    doc.dispatchEvent(&tab);
    try std.testing.expectEqual(1, probe.accepts);
    try std.testing.expect(!editor_tab.view.ghost_text.isVisible());
    const content = try editor_tab.editor.model.getLineContent(1);
    defer content.deinit();
    try std.testing.expectEqualStrings("sampze", content.items);

    // A request may still need cancellation with no visible ghost text.
    try ctrl.trigger();
    var pending_escape = ui.KeyEvent{ .key = .escape };
    try editor_tab.handleEditorKey(&pending_escape, 0, null);
    try std.testing.expect(pending_escape.default_prevented);
    try std.testing.expect(!probe.pending);
}

test "app: Helix insert mode yields Tab to a visible inline suggestion" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "helix-inline.txt", .data = "hello" });
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPathFile(io, "helix-inline.txt", &path_buffer);
    const window = try TestWindow.init(allocator, io, &.{path_buffer[0..path_len]}, 80, 20);
    defer window.deinit();
    const workbench = window.workbench;
    const helix = try HelixRuntime.init(allocator, workbench.builtin_host);
    defer helix.deinit();
    try helix.enable();
    workbench.focusEditor();
    var out: Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try terminal_workbench.renderFrame(workbench, &out.writer);

    const editor_tab = workbench.activeTab().?;
    const editor = editor_tab.editor;
    const doc = workbench.ui_window.document();
    var append = ui.KeyEvent{ .key = .{ .char = 'A' } };
    doc.dispatchEvent(&append);
    try std.testing.expect(append.default_prevented);
    try std.testing.expectEqual(Position.init(1, 6), editor.modelCursorPosition());

    const Probe = struct {
        accepts: usize = 0,
        fn enabled(_: *anyopaque) bool {
            return true;
        }
        fn request(_: *anyopaque, _: i64) !void {}
        fn cancel(_: *anyopaque, _: bool) void {}
        fn accepted(context: *anyopaque) !void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.accepts += 1;
        }
        fn hasRequest(_: *anyopaque) bool {
            return false;
        }
        fn noop(_: *anyopaque) void {}
    };
    var probe = Probe{};
    const Inline = @import("../vs/editor/contrib/inlineCompletions/browser/controller/inlineCompletionsController.zig").InlineCompletionsController;
    const Keys = @import("../vs/editor/contrib/inlineCompletions/browser/controller/inlineCompletionContextKeys.zig").InlineCompletionContextKeys;
    var keys = try Keys.init(workbench.context_keys.interface());
    defer keys.deinit();
    const ctrl = editor.getContribution(Inline).?;
    ctrl.bind(.{
        .context = &probe,
        .window = &workbench.window_events,
        .keys = &keys,
        .has_request = Probe.hasRequest,
        .enabled = Probe.enabled,
        .request = Probe.request,
        .cancel = Probe.cancel,
        .accepted = Probe.accepted,
        .refresh = Probe.noop,
        .detach = Probe.noop,
    });
    defer ctrl.unbind();
    try ctrl.trigger();
    try std.testing.expect(ctrl.show(Range.init(1, 1, 1, 6), "hello world", false, null));

    var tab = ui.KeyEvent{ .key = .tab };
    doc.dispatchEvent(&tab);
    try std.testing.expect(tab.default_prevented);
    try std.testing.expectEqual(@as(usize, 1), probe.accepts);
    const line = try editor.model.getLineContent(1);
    defer line.deinit();
    try std.testing.expectEqualStrings("hello world", line.items);

    // Accepting the suggestion moves the insert cursor to the new line end.
    // Escape must enter normal mode without reverting to the pre-suggestion
    // cursor position.
    try std.testing.expectEqual(Position.init(1, 12), editor.modelCursorPosition());
    var escape = ui.KeyEvent{ .key = .escape };
    doc.dispatchEvent(&escape);
    try std.testing.expect(escape.default_prevented);
    try std.testing.expectEqualStrings("normal", workbench.context_keys.getValue("helix.mode").string);
    try std.testing.expectEqual(Position.init(1, 12), editor.modelCursorPosition());
    const status_text = workbench.statusbar.main_part.model.findEntry("helix.status").?.item.text();
    try std.testing.expectEqualStrings("NOR", status_text);
}

test "app: extension contributed keybindings resolve ahead of modal keymaps" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "extension-keys.txt", .data = "hello" });
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPathFile(io, "extension-keys.txt", &path_buffer);
    const window = try TestWindow.init(allocator, io, &.{path_buffer[0..path_len]}, 80, 20);
    defer window.deinit();
    const workbench = window.workbench;
    workbench.focusEditor();
    var out: Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try terminal_workbench.renderFrame(workbench, &out.writer);

    const State = struct {
        calls: usize = 0,
        arg: []const u8 = "",
        fn run(context: *anyopaque) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.calls += 1;
        }
        fn runWithArgument(context: *anyopaque, argument: @import("../vs/platform/commands/common/commands.zig").CommandArgument) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(context));
            const args = argument.jsonArguments() orelse return error.InvalidArgument;
            if (args.len == 0 or args[0] != .object) return error.InvalidArgument;
            const source = args[0].object.get("source") orelse return error.InvalidArgument;
            if (source != .string) return error.InvalidArgument;
            self.calls += 1;
            self.arg = source.string;
        }
    };
    var state = State{};
    const command_id = "fixture.extension.echo";
    try workbench.commands.registerCommand(
        .{ .id = command_id, .context = &state, .run = State.run, .run_with_argument = State.runWithArgument },
        .{ .id = command_id, .title = "Extension Echo" },
        .{},
    );

    var parsed = try std.json.parseFromSlice(std.json.Value, allocator,
        \\[{"command":"fixture.extension.echo","key":"ctrl+shift+e","when":"editorTextFocus","args":{"source":"extension"}}]
    , .{});
    defer parsed.deinit();
    const point = workbench.extension_points.getExtensionPoint("keybindings") orelse return error.MissingKeybindingsExtensionPoint;
    try point.acceptUsers(&.{.{
        .description = .{ .identifier = "pub.fixture", .location = "/fixture", .version = "1.0.0" },
        .value = parsed.value,
    }});

    const helix = try HelixRuntime.init(allocator, workbench.builtin_host);
    defer helix.deinit();
    try helix.enable();

    const bindings = try workbench.window_keybindings.get();
    var chord = ui.KeyEvent{ .key = .{ .char = 'e' }, .mods = .{ .ctrl = true, .shift = true } };
    try std.testing.expectEqualStrings(command_id, bindings.softDispatch(chord).commandId orelse "");
    workbench.ui_window.document().dispatchEvent(&chord);
    try std.testing.expectEqual(@as(usize, 1), state.calls);
    try std.testing.expectEqualStrings("extension", state.arg);

    var insert = ui.KeyEvent{ .key = .{ .char = 'i' } };
    workbench.ui_window.document().dispatchEvent(&insert);
    try std.testing.expectEqualStrings("insert", workbench.context_keys.getValue("helix.mode").string);
    workbench.ui_window.document().dispatchEvent(&chord);
    try std.testing.expectEqual(@as(usize, 2), state.calls);
    try std.testing.expectEqualStrings("extension", state.arg);
    var text = ui.KeyEvent{ .key = .{ .text = "x" } };
    workbench.ui_window.document().dispatchEvent(&text);
    const line = try workbench.activeTab().?.editor.model.getLineContent(1);
    defer line.deinit();
    // Helix still receives the unbound insert text after the extension
    // keybinding won resolution.
    try std.testing.expect(std.mem.indexOf(u8, line.items, "xhello") != null);

    // Compiled built-in extensions register through the same core keybinding
    // registry and can dispose their bindings on deactivation.
    const builtin_registration = try workbench.builtin_host.context.keybindings.?.register(.{
        .command = command_id,
        .key = "ctrl+shift+b",
        .when = "editorTextFocus",
    });
    var builtin_chord = ui.KeyEvent{ .key = .{ .char = 'b' }, .mods = .{ .ctrl = true, .shift = true } };
    const refreshed = try workbench.window_keybindings.get();
    try std.testing.expectEqualStrings(command_id, refreshed.softDispatch(builtin_chord).commandId orelse "");
    workbench.ui_window.document().dispatchEvent(&builtin_chord);
    try std.testing.expectEqual(@as(usize, 3), state.calls);
    builtin_registration.dispose();
    const after_dispose = try workbench.window_keybindings.get();
    try std.testing.expect(!std.mem.eql(u8, after_dispose.softDispatch(builtin_chord).commandId orelse "", command_id));
}

test "app: inline edit alternative action and preview-editor Tab bindings" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "alt.txt", .data = "sample" });
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPathFile(io, "alt.txt", &path_buffer);
    const window = try TestWindow.init(allocator, io, &.{path_buffer[0..path_len]}, 80, 20);
    defer window.deinit();
    const workbench = window.workbench;
    workbench.focusEditor();
    var out: Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try terminal_workbench.renderFrame(workbench, &out.writer);

    const editor_tab = workbench.activeTab().?;
    const editor = editor_tab.editor;
    const doc = workbench.ui_window.document();
    const Probe = struct {
        accepts: usize = 0,
        alternatives: usize = 0,
        fn enabled(_: *anyopaque) bool {
            return true;
        }
        fn request(_: *anyopaque, _: i64) !void {}
        fn cancel(_: *anyopaque, _: bool) void {}
        fn accepted(context: *anyopaque) !void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.accepts += 1;
        }
        fn acceptedAlternative(context: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.alternatives += 1;
        }
        fn hasRequest(_: *anyopaque) bool {
            return false;
        }
        fn noop(_: *anyopaque) void {}
    };
    var probe = Probe{};
    const Inline = @import("../vs/editor/contrib/inlineCompletions/browser/controller/inlineCompletionsController.zig").InlineCompletionsController;
    const Keys = @import("../vs/editor/contrib/inlineCompletions/browser/controller/inlineCompletionContextKeys.zig").InlineCompletionContextKeys;
    const Alt = @import("../vs/editor/contrib/inlineCompletions/browser/model/inlineSuggestAlternativeAction.zig").InlineSuggestAlternativeAction;
    var keys = try Keys.init(workbench.context_keys.interface());
    defer keys.deinit();
    const ctrl = editor.getContribution(Inline).?;
    ctrl.bind(.{
        .context = &probe,
        .window = &workbench.window_events,
        .keys = &keys,
        .has_request = Probe.hasRequest,
        .enabled = Probe.enabled,
        .request = Probe.request,
        .cancel = Probe.cancel,
        .accepted = Probe.accepted,
        .accepted_alternative_action = Probe.acceptedAlternative,
        .refresh = Probe.noop,
        .detach = Probe.noop,
    });
    defer ctrl.unbind();
    try ctrl.trigger();
    const alternative = Alt{ .label = "Rename", .command = .{ .id = "test.renameSymbol", .title = "Rename" } };
    try std.testing.expect(ctrl.showWithAlternativeAction(Range.init(1, 5, 1, 6), "z", true, .init(1, 5), alternative));
    try std.testing.expect(workbench.context_keys.getValue("inlineEditIsVisible").boolean);
    try std.testing.expect(workbench.context_keys.getValue("inlineSuggestionAlternativeActionVisible").boolean);

    const bindings = try workbench.window_keybindings.get();
    var shift_tab = ui.KeyEvent{ .key = .backtab };
    try std.testing.expectEqualStrings(
        "editor.action.inlineSuggest.commitAlternativeAction",
        bindings.softDispatch(shift_tab).commandId orelse "",
    );
    doc.dispatchEvent(&shift_tab);
    try std.testing.expect(shift_tab.default_prevented);
    try std.testing.expectEqual(@as(usize, 1), probe.alternatives);
    try std.testing.expectEqual(@as(usize, 0), probe.accepts);
    try std.testing.expect(!editor_tab.view.ghost_text.isVisible());
    try std.testing.expect(!workbench.context_keys.getValue("inlineSuggestionAlternativeActionVisible").boolean);
    const unchanged = try editor.model.getLineContent(1);
    defer unchanged.deinit();
    try std.testing.expectEqualStrings("sample", unchanged.items);

    // A preview-editor scope raises Tab/Shift+Tab to the weight 202/203 raw
    // rules even when the normal editor action conditions do not match.
    try std.testing.expect(!workbench.context_keys.getValue("inInlineEditsPreviewEditor").boolean);
    try ctrl.trigger();
    try std.testing.expect(ctrl.show(Range.init(1, 1, 1, 1), "new ", false, null));
    try workbench.commands.execute("editor.action.toggleTabFocusMode");
    const tab = ui.KeyEvent{ .key = .tab };
    try std.testing.expect(bindings.softDispatch(tab).commandId == null);
    var preview_key = try workbench.context_keys.createKey("inInlineEditsPreviewEditor", .{ .boolean = false });
    defer {
        preview_key.set(.{ .boolean = false });
        preview_key.dispose();
    }
    preview_key.set(.{ .boolean = true });
    try std.testing.expectEqualStrings("editor.action.inlineSuggest.commit", bindings.softDispatch(tab).commandId orelse "");
    try std.testing.expectEqualStrings("editor.action.inlineSuggest.commitAlternativeAction", bindings.softDispatch(shift_tab).commandId orelse "");
    preview_key.set(.{ .boolean = false });
    try workbench.commands.execute("editor.action.toggleTabFocusMode");
}

test "app: Find takes focus before the next decoded key in a batch" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "find.txt", .data = "alpha needle\nbravo needle" });
    var path: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPathFile(io, "find.txt", &path);
    const window = try TestWindow.init(allocator, io, &.{path[0..n]}, 96, 18);
    defer window.deinit();
    const wb = window.workbench;
    const editor = wb.activeTab().?.editor;
    var out: Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    var host = try TerminalHostLoop.init(wb, &out.writer, null, null);
    defer host.deinit();
    host.scheduleFrames();
    defer wb.window_events.joinHandlers();
    var keys = try input.decodeKeys(allocator, "\x06\x01needle");
    defer keys.deinit(allocator);
    for (keys.items) |key| {
        try host.dispatchInput(.{ .key = key }, 0);
        if (host.failure) |err| return err;
    }
    const find = editor.getContribution(@import("../vs/editor/contrib/find/browser/findController.zig").FindController).?;
    try std.testing.expectEqualStrings("needle", find.state.search_string);
    try std.testing.expectEqual(2, find.state.matches_count);
    const line = try editor.model.getLineContent(1);
    defer line.deinit();
    try std.testing.expectEqualStrings("alpha needle", line.items);
}

test "app: decoded window blur resets a sequence of pointer presses" {
    const window = try TestWindow.init(std.testing.allocator, std.testing.io, &.{}, 80, 20);
    defer window.deinit();
    const wb = window.workbench;
    var out: Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    var host = try TerminalHostLoop.init(wb, &out.writer, null, null);
    defer host.deinit();
    host.scheduleFrames();
    defer wb.window_events.joinHandlers();
    try host.render();
    const down = input.Item{ .mouse = .{ .kind = .down, .button = .left, .x = 55, .y = 15 } };
    const up = input.Item{ .mouse = .{ .kind = .up, .button = .left, .x = 55, .y = 15 } };
    try host.dispatchInput(down, 0);
    try host.dispatchInput(up, 1);
    try host.dispatchInput(down, 2);
    try host.dispatchInput(up, 3);
    try std.testing.expectEqual(2, host.click_tracker.current());
    try host.dispatchInput(.{ .focus = false }, 4);
    try std.testing.expect(!wb.host_api.hasFocus());
    try std.testing.expectEqual(0, host.click_tracker.current());
    try host.dispatchInput(.{ .focus = true }, 5);
    try std.testing.expect(wb.host_api.hasFocus());
    try host.dispatchInput(down, 6);
    try host.dispatchInput(up, 7);
    if (host.failure) |err| return err;
    try std.testing.expectEqual(1, host.click_tracker.current());
    try std.testing.expect(host.frame_requested);
    try std.testing.expect(wb.window_events.inputContext().source == null);
}

test "app: decoded editor keydown can cancel a window shortcut before dispatch" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "delivery.txt", .data = "test" });
    var path: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPathFile(io, "delivery.txt", &path);
    const window = try TestWindow.init(a, io, &.{path[0..n]}, 80, 20);
    defer window.deinit();
    const wb = window.workbench;
    var out: Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    var host = try TerminalHostLoop.init(wb, &out.writer, null, null);
    defer host.deinit();
    host.scheduleFrames();
    defer wb.window_events.joinHandlers();
    const editor = wb.activeTab().?.editor;
    var count: usize = 0;
    const listener = try editor.on_did_key_down.listen(&count, struct {
        fn cancelFirst(key: *ui.KeyEvent, calls: *usize) !void {
            calls.* += 1;
            if (calls.* == 1) key.preventDefault();
        }
    }.cancelFirst);
    defer editor.on_did_key_down.unlisten(listener);
    var keys = try input.decodeKeys(a, "\x10x\x10");
    defer keys.deinit(a);
    try host.dispatchInput(.{ .key = keys.items[0] }, 0);
    if (host.failure) |err| return err;
    try std.testing.expect(host.frame_requested);
    try std.testing.expectEqual(1, count);
    try std.testing.expect(!wb.quick_access.isOpen());
    try host.dispatchInput(.{ .focus = false }, 1);
    try host.dispatchInput(.{ .focus = true }, 2);
    try host.dispatchInput(.{ .key = keys.items[1] }, 3);
    if (host.failure) |err| return err;
    try std.testing.expectEqual(2, count);
    const typed = try editor.model.getLineContent(1);
    defer typed.deinit();
    try std.testing.expectEqualStrings("xtest", typed.items);
    try host.dispatchInput(.{ .key = keys.items[2] }, 4);
    if (host.failure) |err| return err;
    try std.testing.expectEqual(3, count);
    try std.testing.expect(wb.quick_access.isOpen());
}

test "app: vim motions reach the hover before the extension key handler" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "hover-vim.txt", .data = "const value = 1;\n" });
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPathFile(io, "hover-vim.txt", &path_buffer);

    const workbench_window = try TestWindow.init(allocator, io, &.{path_buffer[0..path_len]}, 80, 20);
    const workbench = workbench_window.workbench;
    defer workbench_window.deinit();
    const tab = workbench.activeTab().?;
    try workbench.language_extensions.enable();
    var context: u8 = 0;
    const registration = try workbench.language_extensions.features.?.hover_provider.register(.{ .language = "*" }, .{ .context = &context, .provide_hover = TestHoverProvider.provide });
    defer registration.dispose();
    try tab.editor.setCursorPosition(Position.init(1, 7));
    try std.testing.expect(try workbench.commands.platform.execute("editor.action.showHover"));
    try std.testing.expect(tab.editor.getInstantiatedContribution(@import("../vs/editor/contrib/hover/browser/contentHoverController.zig").ContentHoverController).?.isVisible());

    const FakeHost = struct {
        calls: usize = 0,

        fn run(_: *anyopaque) !void {}
        fn handleType(context_ptr: *anyopaque, argument: @import("../vs/workbench/api/common/extensionApi.zig").CommandArgument) !void {
            const self: *@This() = @ptrCast(@alignCast(context_ptr));
            const text = @import("../vs/workbench/api/browser/modalHostAdapter.zig").typeTextFromArgument(argument) orelse return;
            if (std.mem.eql(u8, text, "j")) self.calls += 1;
        }
    };
    var host = FakeHost{};
    const command = try workbench.builtin_host.context.commands.register("type", "", .{
        .context = &host,
        .run = FakeHost.run,
        .run_with_argument = FakeHost.handleType,
        .show_in_palette = false,
    });
    defer command.dispose();
    var open = ui.KeyEvent{ .key = .{ .char = 'p' }, .mods = .{ .ctrl = true } };
    try tab.editor.on_did_key_down.fire(&open);
    try std.testing.expect(!open.default_prevented);
    var quit = ui.KeyEvent{ .key = .{ .char = 'q' }, .mods = .{ .alt = true } };
    try tab.editor.on_did_key_down.fire(&quit);
    try std.testing.expect(!quit.default_prevented);
    try std.testing.expectEqual(@as(usize, 0), host.calls);
    var motion = ui.KeyEvent{ .key = .{ .char = 'j' } };

    // `gh` opened this hover from the keyboard. The motion key reaches the
    // hover contribution before Vim, so the popup disappears while Vim still
    // receives the key and moves the cursor.
    workbench.ui_window.document().dispatchEvent(&motion);
    try std.testing.expect(motion.default_prevented);
    try std.testing.expectEqual(@as(usize, 1), host.calls);
    try std.testing.expect(!tab.editor.getInstantiatedContribution(@import("../vs/editor/contrib/hover/browser/contentHoverController.zig").ContentHoverController).?.isVisible());

    // A focused hover owns the keyboard: the extension handler is skipped and
    // the normal view dispatch gives the key to the hover box.
    try std.testing.expect(try workbench.commands.platform.execute("editor.action.showHover"));
    try std.testing.expect(try workbench.commands.platform.execute("editor.action.showHover"));
    try std.testing.expect(tab.editor.getInstantiatedContribution(@import("../vs/editor/contrib/hover/browser/contentHoverController.zig").ContentHoverController).?.isFocused());
    host.calls = 0;
    workbench.ui_window.document().dispatchEvent(&motion);
    try std.testing.expectEqual(@as(usize, 0), host.calls);
    try std.testing.expect(tab.editor.getInstantiatedContribution(@import("../vs/editor/contrib/hover/browser/contentHoverController.zig").ContentHoverController).?.isVisible());
}

test "app: async keyboard hover paints after an extension-style task redraw" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "hover.txt", .data = "const value = 1;\n" });
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPathFile(io, "hover.txt", &path_buffer);
    const window = try TestWindow.init(allocator, io, &.{path_buffer[0..path_len]}, 80, 24);
    defer window.deinit();
    const workbench = window.workbench;
    const helix = try HelixRuntime.init(allocator, workbench.builtin_host);
    defer helix.deinit();
    try helix.enable();
    try workbench.language_extensions.enable();

    const AsyncHover = struct {
        callback: ?languages.HoverCallback = null,
        canceled: bool = false,

        fn provide(_: *anyopaque, _: @import("../vs/editor/common/model.zig").ITextModel, _: Position, _: @import("../vs/base/common/cancellation.zig").CancellationToken, _: ?*const languages.HoverContext) !?languages.Hover {
            return error.MustUseAsync;
        }

        fn request(context: *anyopaque, _: std.mem.Allocator, _: @import("../vs/editor/common/model.zig").ITextModel, _: Position, _: @import("../vs/base/common/cancellation.zig").CancellationToken, _: ?*const languages.HoverContext, callback: languages.HoverCallback) !?@import("../vs/base/common/lifecycle.zig").IDisposable {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.callback = callback;
            return @import("../vs/base/common/lifecycle.zig").IDisposable.from(@This(), self, cancel);
        }

        fn cancel(self: *@This()) void {
            self.canceled = true;
            self.callback = null;
        }

        fn resolve(self: *@This(), text: []const u8) void {
            const callback = self.callback orelse return;
            self.callback = null;
            callback.complete(callback.context, .{
                .range = Range.init(1, 7, 1, 12),
                .contents = &.{.{ .value = text }},
            });
        }
    };

    var provider = AsyncHover{};
    const registration = try workbench.language_extensions.features.?.hover_provider.register(.{ .language = "*" }, .{
        .context = &provider,
        .provide_hover = AsyncHover.provide,
        .request_hover = AsyncHover.request,
    });
    defer registration.dispose();

    var out: Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    var host = try TerminalHostLoop.init(workbench, &out.writer, null, null);
    defer host.deinit();
    host.scheduleFrames();
    defer workbench.window_events.joinHandlers();
    try host.render();

    const editor = workbench.activeTab().?.editor;
    try editor.setCursorPosition(Position.init(1, 7));
    var keys = try input.decodeKeys(allocator, " k");
    defer keys.deinit(allocator);
    for (keys.items) |key| {
        try host.dispatchInput(.{ .key = key }, time_compat.milliTimestamp(io));
        if (host.failure) |err| return err;
    }
    try std.testing.expect(provider.callback != null and !provider.canceled);
    try host.render();
    while (host.frame_requested) try host.render();

    const ResolveHover = struct {
        provider: *AsyncHover,
        fn run(context: *anyopaque, _: i64, _: bool) bool {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.provider.resolve("**async hover**");
            // Extension RPC dispatch reports that it processed a frame.
            return true;
        }
    };
    var resolve = ResolveHover{ .provider = &provider };
    var task = ui.WindowEventTask{ .queue = &workbench.window_events, .context = &resolve, .run = ResolveHover.run };
    const now = time_compat.milliTimestamp(io);
    task.schedule(now);
    for (0..16) |_| {
        if (provider.callback == null) break;
        if (try workbench.window_events.dispatchChecked(now)) workbench.ui_window.requestPresentation();
    }
    try std.testing.expect(provider.callback == null);
    try std.testing.expect(host.frame_requested);
    try host.render();
    try std.testing.expect(!host.frame_requested);

    const HoverController = @import("../vs/editor/contrib/hover/browser/contentHoverController.zig").ContentHoverController;
    try std.testing.expect(editor.getInstantiatedContribution(HoverController).?.isVisible());
    var painted = false;
    for (0..24) |row| {
        const text = try workbench.ui_window.grid().rowText(allocator, row);
        defer allocator.free(text);
        if (std.mem.indexOf(u8, text, "async hover") != null) painted = true;
    }
    try std.testing.expect(painted);
}

test "app: Helix mouse reset keeps wrapped sticky header and body click targets" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    // Keep the sticky parent on line 81. The body fits in 50 model lines
    // but overflows the viewport once its indented calls wrap at 60 columns.
    var source: std.ArrayList(u8) = .empty;
    defer source.deinit(allocator);
    for (0..80) |_| try source.appendSlice(allocator, "// preceding code\n");
    try source.appendSlice(allocator, "function buildHost() {\n");
    for (0..32) |_| try source.appendSlice(allocator, "    bundle.add('extensions/language-features/client/dist/node/extension.js');\n");
    try source.appendSlice(allocator, "}\n");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "build.js", .data = source.items });
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPathFile(io, "build.js", &path_buffer);
    const window = try TestWindow.init(allocator, io, &.{path_buffer[0..path_len]}, 92, 53);
    defer window.deinit();
    const workbench = window.workbench;
    const tab = workbench.activeTab().?;
    const editor = tab.editor;
    const view = View.nativeView(tab.view);
    const helix = try HelixRuntime.init(allocator, workbench.builtin_host);
    defer helix.deinit();
    try helix.enable();
    editor.setWordWrapOverride(.on);
    editor.setViewport(60, 50);
    // This test pins the wrapped-row sticky targets; scroll-beyond would let
    // the viewport start past the last sticky parent.
    editor.viewLayout().configure(false, 0, 0, 0);

    const Sticky = @import("../vs/editor/contrib/stickyScroll/browser/stickyScrollController.zig").StickyScrollController;
    const sticky = editor.getContribution(Sticky).?;
    sticky.getStickyScrollCandidateProvider().default_model = .indentation_model;
    try sticky.getStickyScrollCandidateProvider().update();

    // External cursor change, then wheel scroll away from that old caret.
    try editor.setPosition(Position.init(1, 12));
    _ = editor.setTopViewLine(editor.viewLineCount());
    try view.refresh();
    try view.paint();
    try std.testing.expectEqual(@as(usize, 81), sticky.widget.getLineNumberAt(0).?);
    const top = editor.scrollTop();
    // Same modal reset that app invokes before the mouse-down is delivered.
    workbench.builtin_host.resetKeyInput();
    try std.testing.expectEqual(top, editor.scrollTop());
    const x = editor.gutterWidth() + 12;
    var down = ui.MouseEvent{ .kind = .down, .x = x, .y = 0, .button = .left };
    _ = try view.dispatchMouse(&down);
    var up = ui.MouseEvent{ .kind = .up, .x = x, .y = 0, .button = .left };
    _ = try view.dispatchMouse(&up);
    try std.testing.expectEqual(@as(usize, 81), editor.modelCursorPosition().lineNumber);

    // Repeat after sticky navigation: body selection must resolve the visible
    // wrapped row and keep the viewport at the same scroll offset.
    _ = editor.setTopViewLine(editor.viewLineCount());
    try view.refresh();
    try view.paint();
    const body_y = sticky.getStickyScrollWidgetHeight() + 3;
    const target = try view.mouseTargetAt(x, body_y);
    const expected = target.position.?;
    const body_top = editor.scrollTop();
    workbench.builtin_host.resetKeyInput();
    try std.testing.expectEqual(body_top, editor.scrollTop());
    down = .{ .kind = .down, .x = x, .y = body_y, .button = .left };
    _ = try view.dispatchMouse(&down);
    up = .{ .kind = .up, .x = x, .y = body_y, .button = .left };
    _ = try view.dispatchMouse(&up);
    try std.testing.expectEqual(expected, editor.modelCursorPosition());
    try std.testing.expectEqual(body_top, editor.scrollTop());
}

test "app: registering an activity preserves Vim prompt focus between frames" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "modal.txt", .data = "ModalText\n" });
    var path: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPathFile(io, "modal.txt", &path);
    const window = try TestWindow.init(allocator, io, &.{path[0..len]}, 140, 40);
    defer window.deinit();
    const workbench = window.workbench;
    const vim = try VimRuntime.init(allocator, workbench.builtin_host);
    defer vim.deinit();
    try vim.enable();
    const host = workbench.builtin_host;
    var out: Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try terminal_workbench.renderFrame(workbench, &out.writer);
    var keys = try input.decodeKeys(allocator, ":e 猫x\x1b[D\x7f");
    defer keys.deinit(allocator);
    const backspace = keys.items.len - 1;
    for (keys.items[0..backspace]) |*key| try std.testing.expect(host.dispatchKey(key));
    try terminal_workbench.renderFrame(workbench, &out.writer);
    const box = workbench.statusbar.main_part.activeInput() orelse return error.MissingPrompt;
    const node = box.currentNode() orelse return error.MissingPromptNode;
    try std.testing.expect(node.ownerDocument().focusedElement() == node);
    try std.testing.expectEqualStrings("e 猫x", box.getValue());

    // The extension host can contribute a view after the prompt is painted
    // and before the next key. No intervening render should be necessary.
    try workbench.activity_bar_part.addActivity(.{ .id = "test.view", .name = "Test View" });
    node.ownerDocument().dispatchEvent(&keys.items[backspace]);
    try std.testing.expect(keys.items[backspace].default_prevented);
    try std.testing.expectEqualStrings("e x", box.getValue());
    try std.testing.expect(node.ownerDocument().focusedElement() == node);
}

test "app: Helix pattern prompts mount an editable status input and release focus" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "prompt.txt", .data = "hello world" });
    var path: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPathFile(io, "prompt.txt", &path);
    const window = try TestWindow.init(allocator, io, &.{path[0..len]}, 92, 24);
    defer window.deinit();
    const workbench = window.workbench;
    const helix = try HelixRuntime.init(allocator, workbench.builtin_host);
    defer helix.deinit();
    try helix.enable();
    const host = workbench.builtin_host;
    const part = workbench.statusbar.main_part;
    var out: Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    for ("/?sS", [_][]const u8{ "NOR search:", "NOR search:", "NOR select:", "NOR split:" }) |key, label| {
        try std.testing.expect(host.dispatchKey(&.{ .key = .{ .char = key } }));
        const document = workbench.ui_window.document();
        const before_paint = part.activeInput().?.currentNode() orelse return error.MissingPromptNode;
        try std.testing.expectEqual(before_paint, document.focusedElement().?);
        // Paste can follow the opening key in the same read.
        var paste = ui.KeyEvent{ .key = .{ .text = "h猫" } };
        try std.testing.expect(ui.event.dispatchEventInFocusScope(workbench.ui_window.document(), &paste, null));
        try std.testing.expect(paste.default_prevented and paste.propagation_stopped);
        try terminal_workbench.renderFrame(workbench, &out.writer);
        const box = part.activeInput() orelse return error.MissingPrompt;
        const node = box.currentNode() orelse return error.MissingPromptNode;
        try std.testing.expect(node.ownerDocument().focusedElement() == node);
        try std.testing.expectEqual(before_paint, node);
        try std.testing.expectEqualStrings(label, part.model.findEntry("helix.status").?.item.text());
        try std.testing.expectEqualStrings("h猫", box.getValue());
        _ = document.dispatchKey(.left, .{});
        _ = document.dispatchKey(.delete, .{});
        try terminal_workbench.renderFrame(workbench, &out.writer);
        try std.testing.expectEqualStrings("h", box.getValue());
        try std.testing.expect(box.focused);
        if (key == '/') {
            var outside = ui.MouseEvent{ .kind = .down, .button = .left, .x = 0, .y = 0 };
            _ = try workbench.ui_window.dispatchMouseAt(&outside);
        } else {
            const escape = document.dispatchKey(.escape, .{});
            try std.testing.expect(escape.default_prevented);
        }
        try std.testing.expect(part.activeInput() == null);
    }
}

test "app: modal activation gives Helix precedence and releases the window keys" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "settings.json", .data =
        \\{"vim.enabled": true, "helix.enabled": true}
    });
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = buffer[0..try tmp.dir.realPathFile(io, "settings.json", &buffer)];
    const window = try TestWindow.init(allocator, io, &.{}, 80, 24);
    defer window.deinit();
    const workbench = window.workbench;
    try workbench.setUserSettingsPaths(&.{path});
    const host = workbench.builtin_host;
    {
        const modal = try ModalExtensions.activate(host);
        defer modal.deinit();
        try std.testing.expect(modal.helix.isEnabled());
        try std.testing.expect(!modal.vim.isEnabled());
        try std.testing.expect(host.hasKeyHandlers());
    }
    try std.testing.expect(!host.hasKeyHandlers());
}

test "app: Helix and Vim modal runtimes disable each other" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "modal.txt", .data = "hello\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "settings.json", .data = "{}\n" });
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const relative_len = try tmp.dir.realPathFile(io, "modal.txt", &path_buffer);
    const relative = path_buffer[0..relative_len];
    var settings_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const settings_len = try tmp.dir.realPathFile(io, "settings.json", &settings_buffer);
    const settings_path = settings_buffer[0..settings_len];

    const workbench_window = try TestWindow.init(allocator, io, &.{relative}, 80, 24);
    const workbench = workbench_window.workbench;
    defer workbench_window.deinit();
    try workbench.setUserSettingsPaths(&.{settings_path});

    const modal = try ModalExtensions.activate(workbench.builtin_host);
    defer modal.deinit();
    const vim = modal.vim;
    const helix = modal.helix;
    try std.testing.expect(!vim.isEnabled() and !helix.isEnabled());

    const Persistence = struct {
        fn wait(wb: *Workbench) !void {
            const service = wb.configuration orelse return error.ConfigurationUnavailable;
            for (0..5000) |_| {
                if (service.update_group.token.load(.acquire) == null) return;
                _ = wb.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
                std.testing.io.sleep(.fromMilliseconds(1), .awake) catch {};
            }
            return error.ConfigurationUpdateTimedOut;
        }
    };
    const part = workbench.statusbar.main_part;
    const selection_id = "status.editor.selection";
    const handle = part.model.findHandle(selection_id) orelse return error.MissingSelection;
    try workbench.commands.execute("vim.enable");
    try std.testing.expect(vim.isEnabled());
    try std.testing.expect(!helix.isEnabled());

    try workbench.commands.execute("helix.enable");
    try std.testing.expect(helix.isEnabled());
    try std.testing.expect(!vim.isEnabled());
    try Persistence.wait(workbench);
    try std.testing.expect(!workbench.configuration.?.getBool("vim.enabled", true));
    try std.testing.expectEqualStrings("1 sel  Ln 1, Col 1", part.model.findByHandle(handle).?.item.text());

    // Disabling the extension while a prompt is mounted must release DOM
    // focus and restore the existing editor entry without a cursor motion.
    var open = ui.KeyEvent{ .key = .{ .char = ':' } };
    try std.testing.expect(workbench.builtin_host.dispatchKey(&open));
    var out: Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try terminal_workbench.renderFrame(workbench, &out.writer);
    const box = part.activeInput() orelse return error.MissingPrompt;
    const node = box.currentNode() orelse return error.MissingPromptNode;
    try std.testing.expect(node.ownerDocument().focusedElement() == node);
    var paste = ui.KeyEvent{ .key = .{ .text = "e 猫x" } };
    try std.testing.expect(workbench.builtin_host.dispatchKey(&paste));
    try terminal_workbench.renderFrame(workbench, &out.writer);
    try std.testing.expectEqualStrings("e 猫x", box.getValue());
    const rect = box.currentNode().?.boundingRect();
    var press = ui.MouseEvent{
        .kind = .down,
        .button = .left,
        .x = rect.x.snap() + 2,
        .y = rect.y.snap(),
    };
    _ = try workbench.ui_window.dispatchMouseAt(&press);
    try std.testing.expectEqual(2, box.cursor);

    try workbench.commands.execute("vim.enable");
    try std.testing.expect(vim.isEnabled());
    try std.testing.expect(!helix.isEnabled());
    try Persistence.wait(workbench);
    try std.testing.expect(!workbench.configuration.?.getBool("helix.enabled", true));
    try std.testing.expect(part.activeInput() == null);
    try std.testing.expect(part.model.findEntry("helix.pending") == null);
    try std.testing.expectEqualStrings("Ln 1, Col 1", part.model.findByHandle(handle).?.item.text());
    try terminal_workbench.renderFrame(workbench, &out.writer);
    const doc = workbench.ui_window.document();
    try std.testing.expect(workbench.activeTab().?.view.hasWidgetFocus());
    try std.testing.expectEqual(doc.focusedElement().?, doc.text_cursor.?.owner);
    try std.testing.expectEqual(ui.screen.CursorShape.block, workbench.ui_window.grid().text_cursor.?.shape);
}

test "app: shutdown writes the current editor groups before didShutdown" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "one.txt", .data = "one" });
    try tmp.dir.writeFile(io, .{ .sub_path = "two.txt", .data = "two" });
    var root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root_buffer);
    const root = root_buffer[0..root_len];
    const one = try std.fs.path.join(allocator, &.{ root, "one.txt" });
    defer allocator.free(one);
    const two = try std.fs.path.join(allocator, &.{ root, "two.txt" });
    defer allocator.free(two);
    const path = try std.fs.path.join(allocator, &.{ root, "session.json" });
    defer allocator.free(path);
    const workbench_window = try TestWindow.init(allocator, io, &.{one}, 60, 20);
    const workbench = workbench_window.workbench;
    defer workbench_window.deinit();
    var serializers = EditorFactoryRegistry.init(allocator);
    defer serializers.deinit();
    var file = TestWindow.createFileSerializer(workbench);
    defer file.deinit();
    try serializers.registerEditorSerializer(FileEditorInput.TYPE_ID, file.interface());
    var writer = SessionOnShutdown{ .allocator = workbench.allocator, .io = workbench.io, .part = workbench.part, .registry = &serializers, .path = path, .log = null };
    _ = try workbench.core.on_will_shutdown.listen(&writer, SessionOnShutdown.save);
    const DidShutdown = struct {
        writer: *SessionOnShutdown,
        will_calls: u8 = 0,
        calls: u8 = 0,
        fn will(event: WillShutdownEvent, self: *@This()) !void {
            try std.testing.expectEqual(.quit, event.reason);
            self.will_calls += 1;
        }
        fn check(_: void, self: *@This()) !void {
            try std.testing.expectEqual(@as(u8, 1), self.will_calls);
            var restored = (try session.loadPart(self.writer.allocator, self.writer.io, self.writer.path)).?;
            defer restored.deinit(self.writer.allocator);
            try std.testing.expectEqual(@as(usize, 2), restored.groups[0].editors.len);
            self.calls += 1;
        }
    };
    var did = DidShutdown{ .writer = &writer };
    _ = try workbench.core.on_will_shutdown.listen(&did, DidShutdown.will);
    _ = try workbench.core.on_did_shutdown.listen(&did, DidShutdown.check);
    try workbench.openPath(two);
    try std.testing.expect((try session.loadPart(allocator, io, path)) == null);
    workbench.lifecycle.shutdown(.quit);
    workbench.lifecycle.shutdown(.quit);
    try std.testing.expectEqual(@as(u8, 1), did.calls);
}

test "app: shutdown completion exits the host after Save All" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "quit.txt", .data = "alpha" });
    var root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root_buffer);
    const path = try std.fs.path.join(allocator, &.{ root_buffer[0..root_len], "quit.txt" });
    defer allocator.free(path);

    const workbench_window = try TestWindow.init(allocator, io, &.{path}, 40, 9);
    const workbench = workbench_window.workbench;
    defer workbench_window.deinit();
    try workbench.activeTab().?.ensureControllers();
    try workbench.activeTab().?.editor.insertText("x");

    const exit = &workbench.native_window.?.shutdown;

    // The lifecycle veto accepts Save All; the dialog closes before the save
    // completes on the worker, so the host only sees the shutdown after the
    // completion is dispatched.
    try workbench.commands.execute(desktop.quit_id);
    try std.testing.expect(workbench.isDialogOpen());
    try std.testing.expect(!exit.requested);
    var enter = ui.KeyEvent{ .key = .enter };
    workbench.ui_window.document().dispatchEvent(&enter);
    try std.testing.expect(enter.default_prevented);

    const deadline = time_compat.milliTimestamp(io) + 5000;
    while (!exit.requested) {
        if (time_compat.milliTimestamp(io) >= deadline) return error.QuitTimeout;
        _ = workbench.window_events.dispatch(time_compat.milliTimestamp(io));
        std.testing.io.sleep(.fromMilliseconds(1), .awake) catch {};
    }
    // Upstream closes the window, not the editors.
    try std.testing.expectEqual(@as(usize, 1), workbench.tabCount());
    try std.testing.expect(!workbench.activeTab().?.editor.isDirty());
}

test "app: reload flushes dirty file and untitled backups and restores both editors" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "reload.txt", .data = "original\r\n" });
    const path = try tmp.dir.realPathFileAlloc(io, "reload.txt", a);
    defer a.free(path);
    var backups = BackupService.init(a);
    defer backups.deinit();
    var file = FileEditorSerializer.init(a, io);
    defer file.deinit();
    file.backups = &backups;
    var untitled: @import("../vs/workbench/common/editor/textResourceEditorInput.zig").UntitledSerializer = .{ .allocator = a, .backups = &backups };
    var registry = EditorFactoryRegistry.init(a);
    defer registry.deinit();
    try registry.registerEditorSerializer(FileEditorInput.TYPE_ID, file.interface());
    try registry.registerEditorSerializerFactory(@import("../vs/workbench/common/editor/textResourceEditorInput.zig").TextResourceEditorInput.ID, .{ .context = &untitled, .create = @TypeOf(untitled).create });

    var reload_state: ReloadState = .{};
    defer reload_state.deinit(a);
    {
        const window = try TestWindow.initWithOptions(a, io, &.{path}, 70, 20, .{ .working_copy_backups = &backups }, .{ .registry = &registry });
        defer window.deinit();
        const wb = window.workbench;
        try wb.activeTab().?.editor.insertText("dirty ");
        try wb.commands.execute("workbench.action.files.newUntitledFile");
        try wb.activeTab().?.editor.insertText("untitled backup");
        try wb.commands.execute("workbench.action.reloadWindow");
        try std.testing.expectEqual(.reload, wb.lifecycle.shutdown_reason);
        try std.testing.expect(wb.lifecycle.will_shutdown);
        try std.testing.expect(!wb.isDialogOpen());
        try std.testing.expectEqual(@as(usize, 2), backups.backupCount());
        try std.testing.expectEqual(reload_status, try desktop_main.finishWindow(wb.lifecycle.shutdown_reason, wb.workspace, wb.working_copy_backups, wb.layout, wb.part, &registry, &reload_state, a));
    }
    // An external change while the old window was closed must not become
    // the saved version of the restored dirty buffer.
    try tmp.dir.writeFile(io, .{ .sub_path = "reload.txt", .data = "externally changed\r\n" });
    // The factory is window-bound. Rebuild it just as the host does on reload.
    var restored_registry = EditorFactoryRegistry.init(a);
    defer restored_registry.deinit();
    try restored_registry.registerEditorSerializer(FileEditorInput.TYPE_ID, file.interface());
    try restored_registry.registerEditorSerializerFactory(@import("../vs/workbench/common/editor/textResourceEditorInput.zig").TextResourceEditorInput.ID, .{ .context = &untitled, .create = @TypeOf(untitled).create });
    const window = try TestWindow.initWithOptions(a, io, &.{}, 70, 20, .{ .working_copy_backups = &backups }, .{ .registry = &restored_registry, .data = reload_state.part });
    defer window.deinit();
    file.clearResolvedDocuments();
    const wb = window.workbench;
    try std.testing.expectEqual(@as(usize, 2), wb.tabCount());
    try std.testing.expect(wb.activeTab().?.editor.document.isDirty());
    var content = try wb.activeTab().?.editor.model.getValue(.TextDefined, true);
    defer content.deinit();
    try std.testing.expectEqualStrings("untitled backup", content.items);
    const input_file = wb.findOpenInput(path) orelse return error.FileNotRestored;
    try std.testing.expect(input_file.document.isDirty());
    var file_content = try input_file.document.model.getValue(.TextDefined, true);
    defer file_content.deinit();
    try std.testing.expectEqualStrings("dirty original\r\n", file_content.items);
    try std.testing.expectError(error.FileModifiedSince, input_file.document.save());
    try std.testing.expect(input_file.document.isDirty());
    const on_disk = try tmp.dir.readFileAlloc(io, "reload.txt", a, .unlimited);
    defer a.free(on_disk);
    try std.testing.expectEqualStrings("externally changed\r\n", on_disk);
}

test "app: reload with Hot Exit disabled can be cancelled" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "reload.txt", .data = "original" });
    try tmp.dir.writeFile(io, .{ .sub_path = "settings.json", .data = "{\"files.hotExit\":\"off\"}" });
    const path = try tmp.dir.realPathFileAlloc(io, "reload.txt", a);
    defer a.free(path);
    const settings = try tmp.dir.realPathFileAlloc(io, "settings.json", a);
    defer a.free(settings);
    var backups = BackupService.init(a);
    defer backups.deinit();
    const window = try TestWindow.initWithOptions(a, io, &.{path}, 60, 20, .{ .working_copy_backups = &backups, .initial_user_settings_paths = &.{settings} }, null);
    defer window.deinit();
    const wb = window.workbench;
    try wb.activeTab().?.editor.insertText("dirty ");
    try wb.commands.execute("workbench.action.reloadWindow");
    try std.testing.expect(wb.isDialogOpen());
    var escape = ui.KeyEvent{ .key = .escape };
    wb.ui_window.document().dispatchEvent(&escape);
    try std.testing.expect(escape.default_prevented);
    try std.testing.expect(!wb.lifecycle.will_shutdown);
    try std.testing.expect(wb.activeTab().?.editor.isDirty());
    // Let the scheduled background backup complete before explicitly discarding.
    for (0..100) |_| {
        _ = wb.window_events.dispatch(time_compat.milliTimestamp(io) + 2000);
        if (backups.backupCount() == 1) break;
    }
    try std.testing.expectEqual(@as(usize, 1), backups.backupCount());
    try wb.commands.execute("workbench.action.reloadWindow");
    var down = ui.KeyEvent{ .key = .down };
    var enter = ui.KeyEvent{ .key = .enter };
    wb.ui_window.document().dispatchEvent(&down);
    try std.testing.expect(down.default_prevented);
    wb.ui_window.document().dispatchEvent(&enter);
    try std.testing.expect(enter.default_prevented);
    try std.testing.expect(wb.lifecycle.will_shutdown);
    try std.testing.expectEqual(@as(usize, 0), backups.backupCount());
}

test "app: reload joins configured autosave before taking backups" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "auto.txt", .data = "original" });
    try tmp.dir.writeFile(io, .{ .sub_path = "settings.json", .data = "{\"files.autoSave\":\"afterDelay\"}" });
    const path = try tmp.dir.realPathFileAlloc(io, "auto.txt", a);
    defer a.free(path);
    const settings = try tmp.dir.realPathFileAlloc(io, "settings.json", a);
    defer a.free(settings);
    var backups = BackupService.init(a);
    defer backups.deinit();
    const window = try TestWindow.initWithOptions(a, io, &.{path}, 60, 20, .{ .working_copy_backups = &backups, .initial_user_settings_paths = &.{settings} }, null);
    defer window.deinit();
    const wb = window.workbench;
    try wb.activeTab().?.editor.insertText("saved ");
    try wb.commands.execute("workbench.action.reloadWindow");
    const deadline = time_compat.milliTimestamp(io) + 5000;
    while (!wb.lifecycle.will_shutdown) {
        if (time_compat.milliTimestamp(io) >= deadline) return error.ReloadTimedOut;
        _ = wb.window_events.dispatch(time_compat.milliTimestamp(io));
        std.testing.io.sleep(.fromMilliseconds(1), .awake) catch {};
    }
    try std.testing.expectEqual(@as(usize, 0), backups.backupCount());
    try std.testing.expect(!wb.activeTab().?.editor.isDirty());
    const contents = try tmp.dir.readFileAlloc(io, "auto.txt", a, .unlimited);
    defer a.free(contents);
    try std.testing.expectEqualStrings("saved original", contents);
}

test "app: launch operands open once after restoration and are skipped on reload" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "app-launch-a.txt", .data = "alpha" });
    try tmp.dir.writeFile(io, .{ .sub_path = "app-launch-b.txt", .data = "beta" });
    const path_a = try tmp.dir.realPathFileAlloc(io, "app-launch-a.txt", a);
    defer a.free(path_a);
    const path_b = try tmp.dir.realPathFileAlloc(io, "app-launch-b.txt", a);
    defer a.free(path_b);
    const window = try TestWindow.init(a, io, &.{path_a}, 70, 14);
    defer window.deinit();
    const wb = window.workbench;
    const restored_tab = wb.activeTab().?;
    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const request = try @import("../vs/platform/windows/electron-main/windowsMainService.zig").PathsToOpen.extractPathsFromCLI(
        arena_state.allocator(),
        io,
        &.{path_b},
        .{},
    );
    var merge_editor = @import("../vs/workbench/contrib/mergeEditor/browser/view/mergeEditor.zig").MergeEditor{};
    defer merge_editor.deinit();
    try desktop_main.openLaunchEditors(wb, request, &merge_editor, false);
    try std.testing.expectEqual(@as(usize, 2), wb.tabCount());
    try std.testing.expect(wb.activeTab().? != restored_tab);
    try std.testing.expect(std.mem.endsWith(u8, wb.activeTab().?.input.getName(), "app-launch-b.txt"));

    // A reload already carries the restored serialized layout, so the same
    // launch operands must not be opened a second time.
    const count_after_launch = wb.tabCount();
    const active_after_launch = wb.activeTab().?;
    try desktop_main.openLaunchEditors(wb, request, &merge_editor, true);
    try std.testing.expectEqual(count_after_launch, wb.tabCount());
    try std.testing.expectEqual(active_after_launch, wb.activeTab().?);
}

test "app: standalone preview is absent from help and treated as an unknown option" {
    const a = std.testing.allocator;
    var stdout = Io.Writer.Allocating.init(a);
    defer stdout.deinit();
    var stderr = Io.Writer.Allocating.init(a);
    defer stderr.deinit();
    const streams = cli_mod.Streams{ .stdout = &stdout.writer, .stderr = &stderr.writer };
    const result = try cli_mod.dispatch(a, std.testing.io, &.{ "--help", "--preview" }, .{}, streams, true);
    try std.testing.expectEqual(@as(u8, 0), result.handled);
    try std.testing.expect(std.mem.indexOf(u8, stdout.written(), "--preview") == null);
    try std.testing.expect(std.mem.indexOf(u8, stdout.written(), "--pager") != null);
    try std.testing.expect(std.mem.indexOf(u8, stderr.written(), "'preview' is not in the list of known options") != null);
}

test "app: external editor flags preserve literal filenames and reject incompatible launches" {
    const a = std.testing.allocator;
    var buffer: [4096]u8 = undefined;
    var writer = Io.Writer.fixed(&buffer);
    const streams = cli_mod.Streams{ .stdout = &writer, .stderr = &writer };
    const result = try cli_mod.dispatch(a, std.testing.io, &.{ "--editor", "--zen", "--", "a b", "--diff" }, .{}, streams, true);
    var args = result.launch;
    defer args.deinit();
    try std.testing.expect(args.editor and args.zen and !args.diff);
    try std.testing.expectEqual(@as(usize, 2), args.positionals.len);
    try std.testing.expectEqualStrings("a b", args.positionals[0]);
    try std.testing.expectEqualStrings("--diff", args.positionals[1]);
    var zen = (try cli_mod.dispatch(a, std.testing.io, &.{"--zen"}, .{}, streams, true)).launch;
    defer zen.deinit();
    try std.testing.expect(zen.zen and !zen.editor);
    for ([_][]const []const u8{
        &.{"--editor"},
        &.{ "--editor", "--session", "state", "file" },
        &.{ "--editor", "--diff", "a", "b" },
        &.{ "--editor", "--merge", "a", "b", "c", "d" },
    }) |invalid| {
        const rejected = try cli_mod.dispatch(a, std.testing.io, invalid, .{}, streams, true);
        try std.testing.expectEqual(@as(u8, 1), rejected.handled);
    }
}

fn expectExternalEditorShutdown(wb: *Workbench) !void {
    const exit = &wb.native_window.?.shutdown;
    const deadline = time_compat.milliTimestamp(std.testing.io) + 5000;
    while (!exit.requested) {
        const now = time_compat.milliTimestamp(std.testing.io);
        if (now >= deadline) return error.QuitTimeout;
        _ = try wb.window_events.dispatchChecked(now);
        if (!exit.requested) try std.testing.io.sleep(.fromMilliseconds(1), .awake);
    }
}

test "app: external editor waits for all requested files and remembers discard after cancel" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "first.txt", .data = "one" });
    try tmp.dir.writeFile(io, .{ .sub_path = "second.txt", .data = "two" });
    const first = try tmp.dir.realPathFileAlloc(io, "first.txt", a);
    defer a.free(first);
    const second = try tmp.dir.realPathFileAlloc(io, "second.txt", a);
    defer a.free(second);
    const paths = &[_][]const u8{ first, second };
    const window = try TestWindow.init(a, io, paths, 80, 20);
    defer window.deinit();
    const wb = window.workbench;
    var invocation = try native_window.EditorInvocation.init(a, paths);
    defer invocation.deinit(a);
    const native = wb.native_window.?;
    try native.trackClosedWaitFiles(&invocation, io, &wb.window_events, &wb.working_copy_service);
    defer native.stopTracking();
    try std.testing.expectError(error.AlreadyTrackingWaitFiles, native.trackClosedWaitFiles(&invocation, io, &wb.window_events, &wb.working_copy_service));
    try wb.activeTab().?.editor.insertText("extra");
    try wb.commands.execute("workbench.action.closeActiveEditor");
    try std.testing.expect(wb.isDialogOpen());
    var escape = ui.KeyEvent{ .key = .escape };
    wb.ui_window.document().dispatchEvent(&escape);
    try std.testing.expect(escape.default_prevented);
    try std.testing.expect(!invocation.discarded and wb.tabCount() == 2);
    try wb.commands.execute("workbench.action.closeActiveEditor");
    var down = ui.KeyEvent{ .key = .down };
    var enter = ui.KeyEvent{ .key = .enter };
    wb.ui_window.document().dispatchEvent(&down);
    try std.testing.expect(down.default_prevented);
    wb.ui_window.document().dispatchEvent(&enter);
    try std.testing.expect(enter.default_prevented);
    _ = wb.window_events.dispatch(time_compat.milliTimestamp(io));
    try std.testing.expect(invocation.discarded and !wb.lifecycle.will_shutdown);
    try std.testing.expectEqual(@as(usize, 1), wb.tabCount());
    try wb.commands.execute("workbench.action.closeActiveEditor");
    try std.testing.expect(native.wait_window.?.shutdown.at != null);
    try expectExternalEditorShutdown(wb);
    try std.testing.expectEqual(@as(u8, 1), invocation.exitStatus());
}

test "app: external editor waits for a dirty working copy after its tab closes" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "pending.txt", .data = "old" });
    const path = try tmp.dir.realPathFileAlloc(io, "pending.txt", a);
    defer a.free(path);
    const window = try TestWindow.init(a, io, &.{path}, 80, 20);
    defer window.deinit();
    const wb = window.workbench;
    const editor = wb.activeTab().?.editor;
    try editor.insertText("new");
    var invocation = try native_window.EditorInvocation.init(a, &.{path});
    defer invocation.deinit(a);
    // Model the interval after the last close but before auto-save completes.
    invocation.resources[0].closed = true;
    const native = wb.native_window.?;
    try native.trackClosedWaitFiles(&invocation, io, &wb.window_events, &wb.working_copy_service);
    defer native.stopTracking();
    try std.testing.expect(native.wait_window.?.shutdown.at == null);
    try editor.save();
    try std.testing.expect(native.wait_window.?.shutdown.at != null);
    try expectExternalEditorShutdown(wb);
    try std.testing.expect(!wb.isDialogOpen());
    try std.testing.expectEqual(@as(u8, 0), invocation.exitStatus());
}

test "app: pager takes stdin exclusively" {
    const a = std.testing.allocator;
    var buffer: [4096]u8 = undefined;
    var writer = Io.Writer.fixed(&buffer);
    const streams = cli_mod.Streams{ .stdout = &writer, .stderr = &writer };
    var args = (try cli_mod.dispatch(a, std.testing.io, &.{"--pager"}, .{}, streams, true)).launch;
    defer args.deinit();
    try std.testing.expect(args.pager);
    for ([_][]const []const u8{
        &.{ "--pager", "file" },
        &.{ "--pager", "--editor" },
        &.{ "--pager", "--zen" },
        &.{ "--pager", "--diff", "a", "b" },
        &.{ "--pager", "--session", "state" },
        &.{ "--pager", "--list-extensions" },
    }) |invalid| {
        const rejected = try cli_mod.dispatch(a, std.testing.io, invalid, .{}, streams, true);
        try std.testing.expectEqual(@as(u8, 1), rejected.handled);
    }
}

test "app: pager opens a focused read-only workbench editor with modal cursor motions" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    inline for (.{ HelixRuntime, VimRuntime }) |Runtime| {
        const window = try TestWindow.init(a, io, &.{}, 100, 22);
        defer window.deinit();
        const wb = window.workbench;
        var bytes = "first\nsecond\nthird\nfourth".*;
        var source = stdin.Input{ .keyboard = .stdin(), .buffer = &bytes, .first = bytes.len };
        var page = try pager.Page.open(a, io, &source, wb.text_model_api, wb.editor_api);
        defer page.deinit();
        const runtime = try Runtime.init(a, wb.builtin_host);
        defer runtime.deinit();
        try runtime.enable();
        try wb.layout_api.toggleZenMode();
        const native = wb.native_window.?;
        try native.trackClosedWaitFiles(&page.invocation, io, &wb.window_events, &wb.working_copy_service);
        defer native.stopTracking();
        const tab = wb.activeTab().?;
        try std.testing.expect(tab.input.isReadonly() and tab.editor.isReadOnly());
        try std.testing.expectEqualStrings("minecode-pager", tab.editor.languageId());
        try std.testing.expect(wb.focus == .editor);
        var out: Io.Writer.Allocating = .init(a);
        defer out.deinit();
        try terminal_workbench.renderFrame(wb, &out.writer);
        const start = terminal_workbench.cursorCell(wb) orelse return error.ExpectedCursor;
        for ([_][]const u8{ "2", "j" }) |key| {
            var event = ui.KeyEvent{ .key = .{ .text = key } };
            wb.ui_window.document().dispatchEvent(&event);
            try std.testing.expect(event.default_prevented);
        }
        try std.testing.expectEqual(3, tab.editor.modelCursorPosition().lineNumber);
        try std.testing.expectError(error.ReadOnly, tab.editor.insertText("X"));
        try page.input.?.document.appendGeneratedContents("\nfifth");
        try std.testing.expectEqual(5, tab.editor.model.getLineCount());
        try std.testing.expect(!tab.editor.isDirty());
        try terminal_workbench.renderFrame(wb, &out.writer);
        const moved = terminal_workbench.cursorCell(wb) orelse return error.ExpectedCursor;
        try std.testing.expectEqual(start.row + 2, moved.row);
        try wb.commands.execute("workbench.action.closeActiveEditor");
        try std.testing.expect(!wb.isDialogOpen());
        try expectExternalEditorShutdown(wb);
    }
}

test "app: a late pager comparison leaves the newly focused editor alone" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "eof", .data = "" });
    const stream = try tmp.dir.openFile(io, "eof", .{});
    defer stream.close(io);
    const window = try TestWindow.init(a, io, &.{}, 100, 22);
    defer window.deinit();
    const wb = window.workbench;
    var bytes = "diff --git a/x b/x\n--- a/x\n+++ b/x\n@@ -1 +1 @@\n-old\n+new\n".*;
    const source = stdin.Input{ .keyboard = .stdin(), .buffer = &bytes, .first = bytes.len };
    var page = try pager.Page.open(a, io, &source, wb.text_model_api, wb.editor_api);
    defer page.deinit();
    var failure: ?anyerror = null;
    try page.start(stream, &wb.window_events, &failure);
    defer page.stop();

    // Switch before delivering EOF. Even an already completed read must
    // pass through the window queue before the parser can open a diff.
    try wb.commands.execute("workbench.action.files.newUntitledFile");
    const active = wb.editor_api.activeEditor().?;
    try std.testing.expect(active != page.input.?.interface());
    const deadline = time_compat.milliTimestamp(io) + 6000;
    while (page.pending != null or page.comparison != null) {
        const now = time_compat.milliTimestamp(io);
        if (now >= deadline) return error.ComparisonTimeout;
        _ = try wb.window_events.dispatchChecked(now);
        if (failure) |err| return err;
        if (page.pending != null or page.comparison != null) try io.sleep(.fromMilliseconds(1), .awake);
    }
    try std.testing.expect(page.target == null and page.refs.items.len == 0);
    try std.testing.expect(wb.editor_api.activeEditor() == active);
    try std.testing.expectEqual(2, wb.tabCount());
}

test "app: pager opens streamed git diff and git show in the native read-only comparison and closes with it" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    const multi_diff = @import("../vs/workbench/contrib/multiDiffEditor/browser/multiDiffEditor.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "settings.json", .data = "{\"zenMode.hideLineNumbers\":false}" });
    const settings = try tmp.dir.realPathFileAlloc(io, "settings.json", a);
    defer a.free(settings);
    const first = "git a/x b/x\n--- a/x\n+++ b/x\n@@ -1 +1 @@\n-old\n+new\n";
    const second = "diff --git a/y b/y\n--- /dev/null\n+++ b/y\n@@ -0,0 +1 @@\n+added\n";
    const show = "aeeaa5717f7ded56fde6641de802f9d1b1e70148\x1b[m\nAuthor: Example\nDate:   today\n\n    subject\n\ndiff --" ++ first ++
        "diff --git a/old b/new\nsimilarity index 100%\nrename from old\nrename to new\n";
    for ([_][]const u8{ first, first ++ second, show, show ++ second }) |data| {
        const commit = std.mem.startsWith(u8, data, "aeeaa57");
        // git show includes a commit message before even a single file.
        const file_count: usize = if (std.mem.endsWith(u8, data, second)) 2 else 1;
        const item_count = file_count + @intFromBool(commit);
        const multiple = item_count > 1;
        try tmp.dir.writeFile(io, .{ .sub_path = "patch", .data = data });
        const stream = try tmp.dir.openFile(io, "patch", .{});
        defer stream.close(io);
        const window = try TestWindow.init(a, io, &.{}, 120, 25);
        defer window.deinit();
        const wb = window.workbench;
        try wb.setUserSettingsPaths(&.{settings});
        var bytes = if (commit) "commit ".* else "diff --".*;
        var source = stdin.Input{ .keyboard = .stdin(), .buffer = &bytes, .first = bytes.len };
        var page = try pager.Page.open(a, io, &source, wb.text_model_api, wb.editor_api);
        defer page.deinit();
        try wb.layout_api.toggleZenMode();
        const native = wb.native_window.?;
        try native.trackClosedWaitFiles(&page.invocation, io, &wb.window_events, &wb.working_copy_service);
        defer native.stopTracking();
        var failure: ?anyerror = null;
        try page.start(stream, &wb.window_events, &failure);
        defer page.stop();
        const deadline = time_compat.milliTimestamp(io) + 6000;
        while (true) {
            const now = time_compat.milliTimestamp(io);
            if (now >= deadline) return error.ComparisonTimeout;
            _ = try wb.window_events.dispatchChecked(now);
            if (failure) |err| return err;
            if (wb.activeTab()) |tab| {
                if (wb.tabCount() == @as(usize, if (commit) 2 else 1)) {
                    if (multiple) {
                        if (multi_diff.fromTab(tab)) |multi| {
                            if (multi.widget.getViewModel()) |vm| {
                                if (!vm.isLoading()) break;
                            }
                        }
                    } else if (tab.isDiff()) break;
                }
            }
            try io.sleep(.fromMilliseconds(1), .awake);
        }
        const tab = wb.activeTab().?;
        if (multiple) {
            try std.testing.expect(wb.breadcrumbs.activeControl() == null);
        } else {
            const breadcrumbs = wb.breadcrumbs.activeControl() orelse return error.ExpectedBreadcrumbs;
            try std.testing.expectEqual(@as(usize, 1), breadcrumbs.widget.items.items.len);
            try std.testing.expectEqualStrings("x", breadcrumbs.widget.items.items[0].label);
            try std.testing.expectEqual(@as(usize, 2), wb.activePane().?.chromeHeight());
        }
        if (multiple) {
            const multi = multi_diff.fromTab(tab).?;
            const items = multi.widget.getViewModel().?.items();
            try std.testing.expectEqual(item_count, items.len);
            for (items, 0..) |item, i| {
                try std.testing.expectEqual(commit and i == 0, item.documentDiffItem.is_preamble);
            }
            if (commit) {
                const message = items[0].documentDiffItem.modified.?.textModel.?;
                const subject = try message.model.getLineContent(5);
                defer subject.deinit();
                try std.testing.expectEqualStrings("    subject", subject.items);
            }
            const control = multi.widget.activeControl() orelse return error.ExpectedDiffControl;
            try std.testing.expect(control.original_editor.isReadOnly() and control.modified_editor.isReadOnly());
            var out: Io.Writer.Allocating = .init(a);
            defer out.deinit();
            var loop = try terminal_workbench.TerminalHostLoop.init(wb, &out.writer, null, null);
            try loop.attachReadiness();
            defer loop.deinit();
            try loop.render();
            // The first synchronized frame shows the cursor before ending the update.
            try std.testing.expect(std.mem.endsWith(u8, out.written(), "\x1b[?25h\x1b[?2026l"));
            const start = terminal_workbench.cursorCell(wb) orelse return error.ExpectedCursor;
            var arrow = ui.KeyEvent{ .key = .right };
            try std.testing.expect(tab.handleDiffKey(&arrow));
            try terminal_workbench.renderFrame(wb, &out.writer);
            const moved = terminal_workbench.cursorCell(wb) orelse return error.ExpectedCursor;
            try std.testing.expectEqual(start.col + 1, moved.col);
            try std.testing.expect(control.modified_editor.gutterNumberWidth() > 0);
            inline for (.{ HelixRuntime, VimRuntime }) |Runtime| {
                const runtime = try Runtime.init(a, wb.builtin_host);
                defer runtime.deinit();
                try runtime.enable();
                try control.modified_editor.setCursorPosition(.{ .lineNumber = 1, .column = 1 });
                var motion = ui.KeyEvent{ .key = .{ .text = "l" } };
                wb.ui_window.document().dispatchEvent(&motion);
                try std.testing.expect(motion.default_prevented);
                try loop.render();
                const after = terminal_workbench.cursorCell(wb) orelse return error.ExpectedCursor;
                try std.testing.expectEqual(start.col + 1, after.col);
            }
        } else {
            const widget = tab.diff.?.widget;
            try std.testing.expect(widget.original_editor.isReadOnly() and widget.modified_editor.isReadOnly());
            const original = try widget.original_editor.model.getLineContent(1);
            defer original.deinit();
            const modified = try widget.modified_editor.model.getLineContent(1);
            defer modified.deinit();
            try std.testing.expectEqualStrings("old", original.items);
            try std.testing.expectEqualStrings("new", modified.items);
        }
        if (commit) {
            try wb.commands.execute("workbench.action.previousEditor");
            try std.testing.expect(wb.editor_api.activeEditor() == page.input.?.interface());
            const stream_text = try page.input.?.document.model.getValue(.LF, false);
            defer stream_text.deinit();
            try std.testing.expect(std.mem.indexOf(u8, stream_text.items, "    subject") != null);
            try std.testing.expect(std.mem.indexOf(u8, stream_text.items, "rename to new") != null);
            try wb.commands.execute("workbench.action.nextEditor");
            try std.testing.expect(wb.editor_api.activeEditor() != page.input.?.interface());
        }
        try wb.commands.execute("workbench.action.closeActiveEditor");
        try std.testing.expect(!wb.isDialogOpen());
        try expectExternalEditorShutdown(wb);
    }
}

test "app: pager preserves raw escape bytes in streamed and prefetched patch snapshots" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const original = "\x1b[31mold\x1b[m";
    const modified = "\x1b[32mnew\x1b[m";
    const body = "git a/ansi.txt b/ansi.txt\n--- a/ansi.txt\n+++ b/ansi.txt\n@@ -1 +1 @@\n-" ++ original ++ "\n+" ++ modified ++ "\n";
    const full = "diff --" ++ body;

    inline for (.{ .stream, .prefetch }) |mode| {
        try tmp.dir.writeFile(io, .{ .sub_path = "patch", .data = if (mode == .stream) body else "" });
        const stream = try tmp.dir.openFile(io, "patch", .{});
        defer stream.close(io);

        var owned: ?[]u8 = null;
        defer if (owned) |buffer| a.free(buffer);
        var prefix = "diff --".*;
        var source = if (mode == .prefetch) blk: {
            owned = try a.dupe(u8, full);
            break :blk stdin.Input{ .keyboard = .stdin(), .buffer = owned.?, .first = owned.?.len };
        } else stdin.Input{ .keyboard = .stdin(), .buffer = &prefix, .first = prefix.len };

        var prefetch: ?*pager.Prefetch = null;
        if (mode == .prefetch) {
            prefetch = try pager.Prefetch.start(a, io, &source, stream);
            try std.testing.expect(prefetch != null);
            const deadline = time_compat.milliTimestamp(io) + 5000;
            while (!prefetch.?.eof.load(.acquire)) {
                if (time_compat.milliTimestamp(io) >= deadline) return error.PrefetchTimeout;
                try io.sleep(.fromMilliseconds(1), .awake);
            }
        }

        const window = try TestWindow.init(a, io, &.{}, 120, 25);
        defer window.deinit();
        const wb = window.workbench;
        var page = try pager.Page.openWithPrefetch(a, io, &source, &prefetch, wb.text_model_api, wb.editor_api);
        defer page.deinit();
        const native = wb.native_window.?;
        try native.trackClosedWaitFiles(&page.invocation, io, &wb.window_events, &wb.working_copy_service);
        defer native.stopTracking();
        var failure: ?anyerror = null;
        try page.start(stream, &wb.window_events, &failure);
        defer page.stop();

        const deadline = time_compat.milliTimestamp(io) + 5000;
        while (true) {
            const now = time_compat.milliTimestamp(io);
            if (now >= deadline) return error.ComparisonTimeout;
            _ = try wb.window_events.dispatchChecked(now);
            if (failure) |err| return err;
            if (wb.activeTab()) |tab| {
                if (tab.isDiff()) break;
            }
            try io.sleep(.fromMilliseconds(1), .awake);
        }
        const widget = wb.activeTab().?.diff.?.widget;
        const original_line = try widget.original_editor.model.getLineContent(1);
        defer original_line.deinit();
        const modified_line = try widget.modified_editor.model.getLineContent(1);
        defer modified_line.deinit();
        try std.testing.expectEqualStrings(original, original_line.items);
        try std.testing.expectEqualStrings(modified, modified_line.items);
        try wb.commands.execute("workbench.action.closeActiveEditor");
        try expectExternalEditorShutdown(wb);
    }
}

test "app: pager prefetch opens git diff directly without raw stdin tab and keeps git show stream" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const one_file = "diff --git a/x b/x\n--- a/x\n+++ b/x\n@@ -1 +1 @@\n-old\n+new\n";
    const two_files = one_file ++ "diff --git a/y b/y\n--- /dev/null\n+++ b/y\n@@ -0,0 +1 @@\n+added\n";
    const show = "commit aeeaa5717f7ded56fde6641de802f9d1b1e70148\nAuthor: Example\nDate:   today\n\n    subject\n\n" ++ one_file;

    for ([_]struct { data: []const u8, expect_tabs: usize, direct_diff: bool }{
        .{ .data = one_file, .expect_tabs = 1, .direct_diff = true },
        .{ .data = two_files, .expect_tabs = 1, .direct_diff = true },
        .{ .data = show, .expect_tabs = 2, .direct_diff = false },
    }) |case| {
        try tmp.dir.writeFile(io, .{ .sub_path = "eof", .data = "" });
        const stream = try tmp.dir.openFile(io, "eof", .{});
        defer stream.close(io);

        const buf = try a.dupe(u8, case.data);
        defer a.free(buf);
        const source = stdin.Input{ .keyboard = .stdin(), .buffer = buf, .first = buf.len };
        var prefetch = try pager.Prefetch.start(a, io, &source, stream);
        defer if (prefetch) |pf| pf.deinit();
        try std.testing.expect(prefetch != null);

        // Wait for EOF on the background prefetch (simulating overlap with workbench startup).
        const deadline = time_compat.milliTimestamp(io) + 5000;
        while (!prefetch.?.eof.load(.acquire)) {
            if (time_compat.milliTimestamp(io) >= deadline) return error.PrefetchTimeout;
            try io.sleep(.fromMilliseconds(1), .awake);
        }

        const window = try TestWindow.init(a, io, &.{}, 120, 25);
        defer window.deinit();
        const wb = window.workbench;

        var page = try pager.Page.openWithPrefetch(a, io, &source, &prefetch, wb.text_model_api, wb.editor_api);
        defer page.deinit();
        try std.testing.expect(prefetch == null);
        if (case.direct_diff) {
            try std.testing.expect(page.input == null);
        } else {
            try std.testing.expect(page.input != null);
        }

        const native = wb.native_window.?;
        try native.trackClosedWaitFiles(&page.invocation, io, &wb.window_events, &wb.working_copy_service);
        defer native.stopTracking();
        var failure: ?anyerror = null;
        try page.start(stream, &wb.window_events, &failure);
        defer page.stop();

        // `openDiff` mounts asynchronously after its worker diff completes.
        const open_deadline = time_compat.milliTimestamp(io) + 5000;
        while (wb.tabCount() < case.expect_tabs) {
            const now = time_compat.milliTimestamp(io);
            if (now >= open_deadline) return error.ComparisonTimeout;
            _ = try wb.window_events.dispatchChecked(now);
            if (failure) |err| return err;
            if (wb.tabCount() < case.expect_tabs) try io.sleep(.fromMilliseconds(1), .awake);
        }
        try std.testing.expectEqual(case.expect_tabs, wb.tabCount());

        try wb.commands.execute("workbench.action.closeActiveEditor");
        try std.testing.expect(!wb.isDialogOpen());
        try expectExternalEditorShutdown(wb);
    }

    // Non-patch input must not start prefetching.
    var plain = "hello world\nsecond line\n".*;
    const plain_source = stdin.Input{ .keyboard = .stdin(), .buffer = &plain, .first = plain.len };
    try std.testing.expect((try pager.Prefetch.start(a, io, &plain_source, .stdin())) == null);
}

const preview_fixture = @import("../vs/workbench/test/browser/workbenchTestServices.zig");
fn previewKeys(wb: *Workbench, keys: []const u8) !void {
    for (keys) |ch| {
        if (!TestWindow.dispatchWindowKey(wb, &.{ .key = .{ .char = ch } })) {
            std.debug.print("unhandled preview key {c} in {s}\n", .{ ch, keys });
            return error.UnhandledPreviewKey;
        }
    }
}

fn expectHelixRow(wb: *Workbench, row: usize, expected: []const u8) !void {
    const text = try wb.ui_window.grid().rowText(std.testing.allocator, row);
    defer std.testing.allocator.free(text);
    if (std.mem.indexOf(u8, text, expected) == null) {
        std.debug.print("row {d}: expected '{s}' in '{s}'\n", .{ row, expected, text });
        return error.MissingHelixInfo;
    }
}

fn emptyHelixPicker(key: u8) !void {
    const allocator = std.testing.allocator;
    const window = try TestWindow.init(allocator, std.testing.io, &.{}, 100, 40);
    defer window.deinit();
    const wb = window.workbench;
    const modal = try ModalExtensions.activate(wb.builtin_host);
    defer modal.deinit();
    try modal.helix.enable();
    var out: Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try terminal_workbench.renderFrame(wb, &out.writer);
    try std.testing.expectEqual(wb.activePane().?.dom.?.group, wb.ui_window.document().focusedElement().?);
    try previewKeys(wb, &.{ ' ', key });
    try std.testing.expectEqual(0, wb.tabCount());
    if (key == 'f') {
        try std.testing.expect(wb.isQuickAccessOpen());
    } else {
        try std.testing.expectEqualStrings("explorer", wb.activity_bar_part.active_id.?);
        try std.testing.expect(wb.explorer.view != null);
    }
}

test "app: Helix empty group Space f opens Quick Open" {
    try emptyHelixPicker('f');
}

test "app: Helix empty group Space e opens Explorer" {
    try emptyHelixPicker('e');
}

test "app: Helix empty group limits hints to workbench chords and cancels on focus change" {
    const allocator = std.testing.allocator;
    const window = try TestWindow.init(allocator, std.testing.io, &.{}, 100, 40);
    defer window.deinit();
    const wb = window.workbench;
    const modal = try ModalExtensions.activate(wb.builtin_host);
    defer modal.deinit();
    try modal.helix.enable();
    var out: Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try terminal_workbench.renderFrame(wb, &out.writer);
    const group = wb.activePane().?.dom.?.group;
    const doc = wb.ui_window.document();
    try previewKeys(wb, " ");
    try terminal_workbench.renderFrame(wb, &out.writer);
    try std.testing.expectEqual(group, doc.focusedElement().?);
    try expectHelixRow(wb, 25, "┌Space");
    try expectHelixRow(wb, 26, "f  Open file picker");
    try expectHelixRow(wb, 28, "e  Open file explorer");
    try expectHelixRow(wb, 37, "?  Open command palette");
    try previewKeys(wb, "w");
    try terminal_workbench.renderFrame(wb, &out.writer);
    try expectHelixRow(wb, 22, "┌Window");
    try expectHelixRow(wb, 23, "Jump to left split");
    try std.testing.expect(TestWindow.dispatchWindowKey(wb, &.{ .key = .escape }));
    try expectNoHelixInfo(wb);
    // Isolate the real chord deadline from earlier pending startup tasks.
    var deadlines: ui.window_queue.Queue = .{ .io = std.testing.io };
    const service = try wb.window_keybindings.get();
    service.service.attachWindowQueue(&deadlines);
    try previewKeys(wb, "g");
    try terminal_workbench.renderFrame(wb, &out.writer);
    try expectHelixRow(wb, 37, "w  Show Focus Hints");
    try std.testing.expect(try deadlines.dispatchChecked(service.service.chord_last_interacted_ms + 5001));
    service.service.attachWindowQueue(&wb.window_events);
    try std.testing.expect(!wb.window_keybindings.inChordMode());
    try expectNoHelixInfo(wb);

    try previewKeys(wb, " ");
    const row = wb.activePane().?.watermark.?.shortcuts.?.firstChild().?;
    try std.testing.expect(row.focus());
    try std.testing.expect(!wb.window_keybindings.inChordMode());
    try expectNoHelixInfo(wb);
    try previewKeys(wb, " ");
    try std.testing.expect(wb.isQuickAccessOpen());
    try std.testing.expect(!wb.window_keybindings.inChordMode());
    _ = TestWindow.dispatchWindowKey(wb, &.{ .key = .escape });
    try std.testing.expect(group.focus());
    try previewKeys(wb, " ");
    modal.helix.disable();
    try expectNoHelixInfo(wb);
    try std.testing.expect(!wb.window_keybindings.inChordMode());
    try modal.vim.enable();
    _ = TestWindow.dispatchWindowKey(wb, &.{ .key = .{ .char = ' ' } });
    try std.testing.expect(!wb.window_keybindings.inChordMode());
}

test "app: Helix empty group split navigation, prompt, close and quit" {
    const allocator = std.testing.allocator;
    const window = try TestWindow.init(allocator, std.testing.io, &.{}, 120, 36);
    defer window.deinit();
    const wb = window.workbench;
    const modal = try ModalExtensions.activate(wb.builtin_host);
    defer modal.deinit();
    try modal.helix.enable();
    var out: Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try terminal_workbench.renderFrame(wb, &out.writer);
    const original = wb.activePane().?;
    try previewKeys(wb, " wv");
    try std.testing.expectEqual(2, wb.groupCount());
    try std.testing.expectEqual(0, wb.tabCount());
    try std.testing.expect(original != wb.activePane().?);
    try terminal_workbench.renderFrame(wb, &out.writer);
    try previewWindowChord(wb, 'h', false);
    try std.testing.expectEqual(original, wb.activePane().?);
    try previewKeys(wb, " ww");
    try std.testing.expect(original != wb.activePane().?);
    try previewKeys(wb, ":q!");
    try std.testing.expect(TestWindow.dispatchWindowKey(wb, &.{ .key = .enter }));
    try std.testing.expectEqual(original, wb.activePane().?);
    try std.testing.expectEqual(1, wb.groupCount());
    try std.testing.expect(!wb.lifecycle.will_shutdown);
    try previewKeys(wb, ":sp");
    try std.testing.expect(TestWindow.dispatchWindowKey(wb, &.{ .key = .enter }));
    try std.testing.expectEqual(2, wb.groupCount());
    try previewWindowChord(wb, 'q', false);
    try std.testing.expectEqual(1, wb.groupCount());
    try std.testing.expect(!wb.lifecycle.will_shutdown);
    try previewKeys(wb, ":q");
    try std.testing.expect(TestWindow.dispatchWindowKey(wb, &.{ .key = .enter }));
    try std.testing.expect(wb.lifecycle.will_shutdown);
}

test "app: Helix empty group restores bindings after file close and picker dismissal" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try preview_fixture.seedFile(allocator, io, &tmp, "sample.txt", "text");
    defer allocator.free(path);
    const window = try TestWindow.init(allocator, io, &.{}, 100, 40);
    defer window.deinit();
    const wb = window.workbench;
    const modal = try ModalExtensions.activate(wb.builtin_host);
    defer modal.deinit();
    try modal.helix.enable();
    var out: Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try terminal_workbench.renderFrame(wb, &out.writer);
    try previewKeys(wb, ":e ");
    try std.testing.expect(TestWindow.dispatchWindowKey(wb, &.{ .key = .{ .text = path } }));
    try std.testing.expect(TestWindow.dispatchWindowKey(wb, &.{ .key = .enter }));
    try std.testing.expectEqual(1, wb.tabCount());
    try std.testing.expect(!wb.context_keys.getValue("activeEditorGroupEmpty").boolean);
    try std.testing.expect(!wb.context_keys.getValue("emptyEditorGroupFocus").boolean);
    const original = wb.activeTab().?;
    try wb.commands.execute("workbench.action.newGroupRight");
    try terminal_workbench.renderFrame(wb, &out.writer);
    try std.testing.expect(wb.activeTab() == null);
    try previewKeys(wb, " b");
    try std.testing.expect(wb.quick_access.isPickOpen());
    try std.testing.expect(TestWindow.dispatchWindowKey(wb, &.{ .key = .enter }));
    try std.testing.expectEqual(original, wb.activeTab());
    try wb.commands.execute("workbench.action.joinAllGroups");
    _ = try wb.closeActive();
    try terminal_workbench.renderFrame(wb, &out.writer);
    try std.testing.expect(wb.context_keys.getValue("activeEditorGroupEmpty").boolean);
    try std.testing.expect(wb.context_keys.getValue("emptyEditorGroupFocus").boolean);
    const resolver = &(try wb.window_keybindings.get()).resolver;
    const context = wb.context_keys.asContext();
    try std.testing.expectEqualStrings("workbench.action.navigateBack", resolver.resolve(context, &.{}, "ctrl+O").commandId.?);
    try std.testing.expectEqualStrings("workbench.action.navigateForward", resolver.resolve(context, &.{}, "ctrl+I").commandId.?);
    for ([_][]const u8{ "shift+E", ".", "D", "S", "K" }) |key|
        try std.testing.expect(resolver.resolve(context, &.{"Space"}, key).commandId == null);
    for ("bjg'f") |key| {
        try previewKeys(wb, &.{ ' ', key });
        try std.testing.expect(wb.isQuickAccessOpen());
        try std.testing.expect(!wb.context_keys.getValue("emptyEditorGroupFocus").boolean);
        try expectNoHelixInfo(wb);
        _ = TestWindow.dispatchWindowKey(wb, &.{ .key = .escape });
        try std.testing.expect(wb.context_keys.getValue("emptyEditorGroupFocus").boolean);
    }

    const overrides = try preview_fixture.seedFile(allocator, io, &tmp, "keybindings.json",
        \\[{"key":"space f","command":"workbench.view.explorer","when":"helix.active && emptyEditorGroupFocus"}]
    );
    defer allocator.free(overrides);
    try wb.setKeybindingsPaths(&.{overrides});
    try previewKeys(wb, " f");
    try std.testing.expect(!wb.isQuickAccessOpen());
    try std.testing.expectEqualStrings("explorer", wb.activity_bar_part.active_id.?);
    try std.testing.expect(!wb.context_keys.getValue("emptyEditorGroupFocus").boolean);
}

test "app: Helix Space info covers splits and panel without taking focus or pointer hits" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try preview_fixture.seedFile(allocator, io, &tmp, "info.txt", "hello world\n");
    defer allocator.free(path);
    const window = try TestWindow.init(allocator, io, &.{path}, 100, 40);
    defer window.deinit();
    const wb = window.workbench;
    const modal = try ModalExtensions.activate(wb.builtin_host);
    defer modal.deinit();
    try modal.helix.enable();
    var out: Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try wb.commands.execute("workbench.action.splitEditorRight");
    try wb.commands.execute("workbench.action.navigateLeft");
    _ = try wb.openPanelContainer(@import("../vs/workbench/contrib/markers/common/markers.zig").Markers.MARKERS_CONTAINER_ID);
    wb.focusEditor();
    try terminal_workbench.renderFrame(wb, &out.writer);
    const focus = wb.ui_window.document().focusedElement();
    const points = [_][2]usize{ .{ 47, 10 }, .{ 70, 11 }, .{ 99, 12 }, .{ 90, 38 } };
    var targets: [points.len]?*ui.Node = undefined;
    for (points, &targets) |p, *target| target.* = try wb.ui_window.elementFromPoint(p[0], p[1]);
    try previewKeys(wb, " ");
    try terminal_workbench.renderFrame(wb, &out.writer);
    try expectHelixRow(wb, 10, "┌Space");
    try expectHelixRow(wb, 11, "│ f    Open file picker");
    try expectHelixRow(wb, 14, "│ .    Open file explorer at current buffer's directory │");
    try expectHelixRow(wb, 36, "│ A-c  Line comment/uncomment selections");
    try expectHelixRow(wb, 37, "│ ?    Open command palette");
    try expectHelixRow(wb, 38, "─┘");
    const grid = wb.ui_window.grid();
    try std.testing.expectEqual(@as(u32, '┘'), grid.cluster[grid.index(99, 38)]);
    try std.testing.expectEqual(ui.cell.packColor(.{ .r = 0xeb, .g = 0xdb, .b = 0xb2 }), grid.fg[grid.index(70, 14)]);
    try std.testing.expectEqual(ui.cell.packColor(wb.quick_access.widget.styles.background), grid.bg[grid.index(98, 12)]);
    try std.testing.expectEqual(focus, wb.ui_window.document().focusedElement());
    for (points, targets) |p, target| try std.testing.expectEqual(target, try wb.ui_window.elementFromPoint(p[0], p[1]));
    try previewKeys(wb, "w");
    try terminal_workbench.renderFrame(wb, &out.writer);
    try expectHelixRow(wb, 20, "┌Window");
    try expectHelixRow(wb, 21, "h     Jump to left split");
    try expectHelixRow(wb, 25, "w, W  Goto next window");
    try expectHelixRow(wb, 38, "─┘");
    try std.testing.expect(TestWindow.dispatchWindowKey(wb, &.{ .key = .escape }));
    try expectNoHelixInfo(wb);
    try std.testing.expect(TestWindow.dispatchWindowKey(wb, &.{ .key = .{ .char = 'w' }, .mods = .{ .ctrl = true } }));
    try terminal_workbench.renderFrame(wb, &out.writer);
    try expectHelixRow(wb, 20, "┌Window");
    try previewKeys(wb, "l");
    try expectNoHelixInfo(wb);
    try wb.resize(36, 10);
    try previewKeys(wb, "v ");
    try terminal_workbench.renderFrame(wb, &out.writer);
    try expectHelixRow(wb, 0, "┌Space");
    try expectHelixRow(wb, 8, "─┘");
    const small = wb.ui_window.grid();
    try std.testing.expectEqual(@as(u32, '│'), small.cluster[small.index(35, 4)]);
    try wb.resize(100, 40);
    try terminal_workbench.renderFrame(wb, &out.writer);
    try expectHelixRow(wb, 10, "┌Space");
    try std.testing.expect(TestWindow.dispatchWindowKey(wb, &.{ .key = .escape }));
    try std.testing.expectEqualStrings("select", wb.context_keys.getValue("helix.mode").string);
    try previewKeys(wb, " x");
    try expectNoHelixInfo(wb);
    try previewKeys(wb, " ");
    try wb.commands.execute("workbench.action.navigateLeft");
    try expectNoHelixInfo(wb);
    try wb.commands.execute("workbench.action.navigateRight");
    try expectNoHelixInfo(wb);
}

fn expectNoHelixInfo(wb: *Workbench) !void {
    var out: Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try terminal_workbench.renderFrame(wb, &out.writer);
    for (0..wb.rows) |row| {
        const text = try wb.ui_window.grid().rowText(std.testing.allocator, row);
        defer std.testing.allocator.free(text);
        try std.testing.expect(std.mem.indexOf(u8, text, "Open file picker") == null);
        try std.testing.expect(std.mem.indexOf(u8, text, "Jump to left split") == null);
        try std.testing.expect(std.mem.indexOf(u8, text, "Goto definition") == null);
        try std.testing.expect(std.mem.indexOf(u8, text, "┌Goto") == null);
        try std.testing.expect(std.mem.indexOf(u8, text, "┌Match") == null);
        try std.testing.expect(std.mem.indexOf(u8, text, "┌View") == null);
        try std.testing.expect(std.mem.indexOf(u8, text, " bracket─") == null);
        try std.testing.expect(std.mem.indexOf(u8, text, "Parentheses") == null);
    }
}

test "app: Helix info follows Quick Access background while open and across menus" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var registry = @import("../vs/platform/theme/common/colorUtils.zig").ColorRegistry.init(allocator);
    defer registry.deinit();
    const theme = try @import("../vs/workbench/services/themes/common/colorThemeData.zig").ColorThemeData.createUnloadedTheme(allocator, &registry, "vs-dark", &.{
        .{ "quickInput.background", "#123456" },
        .{ "input.background", "#222222" },
    });
    defer theme.deinit();
    var palette = @import("../vs/workbench/browser/themeColors.zig").ThemeColors.init(theme);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try preview_fixture.seedFile(allocator, io, &tmp, "theme.txt", "text");
    defer allocator.free(path);
    const window = try TestWindow.init(allocator, io, &.{path}, 100, 40);
    defer window.deinit();
    const wb = window.workbench;
    const modal = try ModalExtensions.activate(wb.builtin_host);
    defer modal.deinit();
    try modal.helix.enable();
    var out: Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try terminal_workbench.renderFrame(wb, &out.writer);
    try previewKeys(wb, " ");
    try terminal_workbench.renderFrame(wb, &out.writer);
    const changes = &wb.theme_controller.on_did_change_colors;
    const original = wb.theme_controller.theme_palette;
    wb.theme_controller.theme_palette = &palette;
    defer wb.theme_controller.theme_palette = original;
    try changes.fire(&palette);
    try terminal_workbench.renderFrame(wb, &out.writer);
    const themed = ui.cell.packColor(wb.quick_access.widget.styles.background);
    try std.testing.expectEqual(ui.cell.packColor(.{ .r = 0x12, .g = 0x34, .b = 0x56 }), themed);
    const grid = wb.ui_window.grid();
    try std.testing.expectEqual(themed, grid.bg[grid.index(47, 10)]);
    try std.testing.expectEqual(themed, grid.bg[grid.index(98, 12)]);
    try previewKeys(wb, "w");
    try terminal_workbench.renderFrame(wb, &out.writer);
    try std.testing.expectEqual(themed, wb.ui_window.grid().bg[wb.ui_window.grid().index(98, 22)]);
    wb.theme_controller.theme_palette = original;
    try changes.fire(original);
    try terminal_workbench.renderFrame(wb, &out.writer);
    try std.testing.expectEqual(ui.cell.packColor(wb.quick_access.widget.styles.background), wb.ui_window.grid().bg[wb.ui_window.grid().index(98, 22)]);
}

test "app: Helix Match, View and bracket info follows pending keys" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try preview_fixture.seedFile(allocator, io, &tmp, "prefix.txt", "(one)\ntwo\n\nthree\n");
    defer allocator.free(path);
    const window = try TestWindow.init(allocator, io, &.{path}, 100, 40);
    defer window.deinit();
    const wb = window.workbench;
    const modal = try ModalExtensions.activate(wb.builtin_host);
    defer modal.deinit();
    try modal.helix.enable();
    var out: Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try terminal_workbench.renderFrame(wb, &out.writer);
    const focus = wb.ui_window.document().focusedElement();
    try previewKeys(wb, "m");
    try terminal_workbench.renderFrame(wb, &out.writer);
    try expectHelixRow(wb, 31, "┌Match─");
    try expectHelixRow(wb, 32, "m  Goto matching bracket");
    try expectHelixRow(wb, 37, "i  Select inside object");
    try previewKeys(wb, "i");
    try terminal_workbench.renderFrame(wb, &out.writer);
    try expectHelixRow(wb, 26, "┌Match inside");
    try expectHelixRow(wb, 27, "w  Word");
    try previewKeys(wb, "w");
    try expectNoHelixInfo(wb);
    for ([_]struct { []const u8, usize, []const u8 }{
        .{ "ma", 26, "┌Match around" },
        .{ "ms", 32, "┌Surround selections with" },
        .{ "md", 31, "┌Delete surrounding pair of" },
        .{ "mr", 31, "┌Replace surrounding pair of" },
        .{ "mr(", 32, "┌Replace with a pair of" },
    }) |case| {
        try previewKeys(wb, case[0]);
        try terminal_workbench.renderFrame(wb, &out.writer);
        try expectHelixRow(wb, case[1], case[2]);
        try std.testing.expect(TestWindow.dispatchWindowKey(wb, &.{ .key = .escape }));
        try expectNoHelixInfo(wb);
    }
    try previewKeys(wb, "z");
    try terminal_workbench.renderFrame(wb, &out.writer);
    try expectHelixRow(wb, 27, "┌View─");
    try expectHelixRow(wb, 28, "z, c");
    try expectHelixRow(wb, 36, "C-u, backspace");
    try expectHelixRow(wb, 37, "C-d, space");
    try previewKeys(wb, "t");
    try expectNoHelixInfo(wb);
    for ("Ztj") |ch| {
        try std.testing.expect(TestWindow.dispatchWindowKey(wb, &.{ .key = .{ .char = ch } }));
        try terminal_workbench.renderFrame(wb, &out.writer);
        try expectHelixRow(wb, 27, "┌View─");
    }
    try std.testing.expect(TestWindow.dispatchWindowKey(wb, &.{ .key = .escape }));
    try expectNoHelixInfo(wb);
    for ("[]", 0..) |ch, index| {
        try std.testing.expect(TestWindow.dispatchWindowKey(wb, &.{ .key = .{ .char = ch } }));
        try terminal_workbench.renderFrame(wb, &out.writer);
        try expectHelixRow(wb, 25, if (index == 0) "┌Left bracket" else "┌Right bracket");
        try expectHelixRow(wb, 26, if (index == 0) "Goto previous diagnostic" else "Goto next diagnostic");
        try expectHelixRow(wb, 30, if (index == 0) "Goto previous function" else "Goto next function");
        try expectHelixRow(wb, 37, if (index == 0) "space  Add newline above" else "space  Add newline below");
        try std.testing.expectEqual(focus, wb.ui_window.document().focusedElement());
        try previewKeys(wb, "p");
        try expectNoHelixInfo(wb);
    }
}

test "app: Helix Goto info follows normal and select bindings and closes with its prefix" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try preview_fixture.seedFile(allocator, io, &tmp, "goto.txt", "one\ntwo\nthree\n");
    defer allocator.free(path);
    const window = try TestWindow.init(allocator, io, &.{path}, 100, 40);
    defer window.deinit();
    const wb = window.workbench;
    const modal = try ModalExtensions.activate(wb.builtin_host);
    defer modal.deinit();
    try modal.helix.enable();
    var out: Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try terminal_workbench.renderFrame(wb, &out.writer);
    const focus = wb.ui_window.document().focusedElement();
    try previewKeys(wb, "2g");
    try terminal_workbench.renderFrame(wb, &out.writer);
    try expectHelixRow(wb, 13, "┌Goto");
    try expectHelixRow(wb, 14, "│ g  Goto line number");
    try expectHelixRow(wb, 21, "│ d  Goto definition");
    try expectHelixRow(wb, 31, "│ n  Goto next buffer");
    try expectHelixRow(wb, 36, "│ w  Show Focus Hints");
    try expectHelixRow(wb, 37, "│ v  Restore previous selections");
    try std.testing.expectEqual(focus, wb.ui_window.document().focusedElement());
    try previewKeys(wb, "g");
    try expectNoHelixInfo(wb);
    try std.testing.expectEqual(2, wb.activeTab().?.editor.modelCursorPosition().lineNumber);
    try previewKeys(wb, "vg");
    try terminal_workbench.renderFrame(wb, &out.writer);
    try expectHelixRow(wb, 14, "│ g  Extend to line number");
    try expectHelixRow(wb, 16, "│ e  Extend to last line");
    try expectHelixRow(wb, 21, "│ d  Goto definition");
    try expectHelixRow(wb, 36, "│ w  Extend to a word hint");
    try std.testing.expect(TestWindow.dispatchWindowKey(wb, &.{ .key = .escape }));
    try expectNoHelixInfo(wb);
    try std.testing.expectEqualStrings("select", wb.context_keys.getValue("helix.mode").string);
    try previewKeys(wb, "gx");
    try expectNoHelixInfo(wb);
    try previewKeys(wb, "g");
    try wb.commands.execute("workbench.action.splitEditorRight");
    try expectNoHelixInfo(wb);
}

test "app: Helix info allows scrolling and dragging through its text and is disposed on disable" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try preview_fixture.seedFile(allocator, io, &tmp, "scroll.txt", comptime blk: {
        var body: []const u8 = "";
        for (0..80) |_| body = body ++ "select this text with the mouse\n";
        break :blk body;
    });
    defer allocator.free(path);
    const window = try TestWindow.init(allocator, io, &.{path}, 60, 24);
    defer window.deinit();
    const wb = window.workbench;
    const modal = try ModalExtensions.activate(wb.builtin_host);
    defer modal.deinit();
    try modal.helix.enable();
    var out: Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    wb.setCellBorders(true);
    try terminal_workbench.renderFrame(wb, &out.writer);
    try previewKeys(wb, " ");
    try terminal_workbench.renderFrame(wb, &out.writer);
    try expectHelixRow(wb, 0, "Space");
    try expectHelixRow(wb, 1, "f    Open file picker");
    const editor = wb.activeTab().?.editor;
    const before = editor.scrollTop();
    try TestWindow.dispatchWindowPointer(wb, .{ .kind = .wheel, .x = 17, .y = 10, .delta_y = 3 });
    try std.testing.expect(editor.scrollTop() > before);
    try terminal_workbench.renderFrame(wb, &out.writer);
    try expectHelixRow(wb, 1, "Open file picker");
    try TestWindow.dispatchWindowPointer(wb, .{ .kind = .down, .button = .left, .x = 17, .y = 10 });
    try TestWindow.dispatchWindowPointer(wb, .{ .kind = .move, .button = .left, .x = 22, .y = 10 });
    try TestWindow.dispatchWindowPointer(wb, .{ .kind = .up, .button = .left, .x = 22, .y = 10 });
    const selection = editor.modelSelection();
    try std.testing.expectEqual(5, selection.endColumn - selection.startColumn);
    try expectNoHelixInfo(wb);
    try previewKeys(wb, "i ");
    try expectNoHelixInfo(wb);
    try std.testing.expect(TestWindow.dispatchWindowKey(wb, &.{ .key = .escape }));
    try previewKeys(wb, " ");
    try terminal_workbench.renderFrame(wb, &out.writer);
    try expectHelixRow(wb, 1, "Open file picker");
    modal.helix.disable();
    try wb.resize(80, 24);
    try expectNoHelixInfo(wb);
    try modal.vim.enable();
    _ = TestWindow.dispatchWindowKey(wb, &.{ .key = .{ .char = ' ' } });
    try expectNoHelixInfo(wb);
}

test "app: modal preview Markdown navigation, picker and command line" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try preview_fixture.seedFile(allocator, io, &tmp, "preview.md", comptime blk: {
        var body: []const u8 = "";
        for (0..40) |_| body = body ++ "# Heading\n\nParagraph.\n\n";
        break :blk body;
    });
    defer allocator.free(path);
    const window = try TestWindow.init(allocator, io, &.{path}, 82, 18);
    defer window.deinit();
    const wb = window.workbench;
    const modal = try ModalExtensions.activate(wb.builtin_host);
    defer modal.deinit();
    try modal.helix.enable();
    var out: Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try wb.commands.execute("markdown.reopenAsPreview");
    try terminal_workbench.renderFrame(wb, &out.writer);
    const preview = terminal_markdown_preview.fromTab(wb.activeTab().?).?;
    try previewKeys(wb, "10j3k");
    try std.testing.expectEqual(7, preview.scroll);
    try previewKeys(wb, "5");
    _ = TestWindow.dispatchWindowKey(wb, &.{ .key = .escape });
    try previewKeys(wb, "j");
    try std.testing.expectEqual(8, preview.scroll);
    try previewKeys(wb, "ge");
    const bottom = preview.scroll;
    try std.testing.expect(bottom > preview.height);
    try previewKeys(wb, "gg");
    _ = TestWindow.dispatchWindowKey(wb, &.{ .key = .{ .char = 'G' } });
    try std.testing.expectEqual(0, preview.scroll);
    try previewKeys(wb, " f");
    try std.testing.expect(wb.isQuickAccessOpen());
    try std.testing.expectEqual(0, preview.scroll);
    _ = TestWindow.dispatchWindowKey(wb, &.{ .key = .escape });
    try previewKeys(wb, " '");
    try std.testing.expect(wb.isQuickAccessOpen());
    _ = TestWindow.dispatchWindowKey(wb, &.{ .key = .escape });
    try previewKeys(wb, ":e test");
    try std.testing.expectEqualStrings("e test", wb.statusbar.main_part.activeInput().?.getValue());
    _ = TestWindow.dispatchWindowKey(wb, &.{ .key = .escape });
    try std.testing.expect(wb.statusbar.main_part.activeInput() == null);
    try previewKeys(wb, "j");
    try std.testing.expectEqual(1, preview.scroll);
    try previewKeys(wb, "g");
    try std.testing.expect(wb.window_keybindings.inChordMode());
    _ = TestWindow.dispatchWindowKey(wb, &.{ .key = .escape });
    try std.testing.expect(!wb.window_keybindings.inChordMode());
    try previewKeys(wb, "gg");
    for ("dufb", [_]usize{ preview.height / 2, 0, preview.height, 0 }) |key, expected| {
        try std.testing.expect(TestWindow.dispatchWindowKey(wb, &.{ .key = .{ .char = key }, .mods = .{ .ctrl = true } }));
        try std.testing.expectEqual(expected, preview.scroll);
    }
    try previewKeys(wb, "g");
    try wb.commands.execute("editor.action.webvieweditor.showFind");
    try std.testing.expect(!wb.window_keybindings.inChordMode());
    _ = TestWindow.dispatchWindowKey(wb, &.{ .key = .escape });
    try previewKeys(wb, "8/");
    try std.testing.expect(preview.findWidgetFocused());
    for ("gej:") |ch| _ = TestWindow.dispatchWindowKey(wb, &.{ .key = .{ .char = ch } });
    try std.testing.expectEqualStrings("gej:", preview.find_widget.?.inputValue());
    _ = TestWindow.dispatchWindowKey(wb, &.{ .key = .escape });
    try std.testing.expect(!preview.findWidgetVisible());
    try previewKeys(wb, "j");
    try std.testing.expectEqual(1, preview.scroll);

    const keymap = try preview_fixture.seedFile(allocator, io, &tmp, "keybindings.json",
        \\[{"key":"j","command":"markdown.preview.scrollToBottom","when":"helix.active && markdownPreviewFocus"}]
    );
    defer allocator.free(keymap);
    try wb.setKeybindingsPaths(&.{keymap});
    try previewKeys(wb, "j");
    try std.testing.expectEqual(bottom, preview.scroll);
    try previewKeys(wb, "gg");
    modal.helix.disable();
    try previewKeys(wb, "j");
    try std.testing.expectEqual(1, preview.scroll);
    try modal.vim.enable();
    try previewKeys(wb, "G");
    try std.testing.expectEqual(bottom, preview.scroll);
    try previewKeys(wb, "gg");
    try std.testing.expectEqual(0, preview.scroll);
    try wb.commands.execute("markdown.reopenAsSource");
    try wb.commands.execute("markdown.showPreviewToSide");
    try terminal_workbench.renderFrame(wb, &out.writer);
    const side = terminal_markdown_preview.fromTab(wb.activeTab().?).?;
    try previewKeys(wb, "G");
    try std.testing.expect(side.scroll > 0);
    try previewKeys(wb, ":bd");
    try std.testing.expect(TestWindow.dispatchWindowKey(wb, &.{ .key = .enter }));
    try std.testing.expect(wb.activeTab().?.markdown_preview == null);
}

test "app: modal preview image uses viewer scrolling and group commands" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try preview_fixture.seedBinary(allocator, io, &tmp, "preview.png", &preview_fixture.test_png_1x1);
    defer allocator.free(path);
    const window = try TestWindow.init(allocator, io, &.{path}, 16, 12);
    defer window.deinit();
    const wb = window.workbench;
    try TestWindow.restoreContributions(wb);
    terminal_workbench.setImageProtocol(wb, .unicode_placeholders);
    terminal_workbench.setCellPixelSize(wb, 1, 1);
    const modal = try ModalExtensions.activate(wb.builtin_host);
    defer modal.deinit();
    try modal.vim.enable();
    var out: Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try terminal_workbench.renderFrame(wb, &out.writer);
    const image = @import("../vs/workbench/contrib/mediaPreview/browser/imagePreviewPane.zig").fromTab(wb.activeTab().?).?;
    const viewer = &image.editor.viewer;
    try previewKeys(wb, "Gjl");
    try std.testing.expectEqual(0, viewer.scroll_top);
    try std.testing.expectEqual(0, viewer.scroll_left);
    image.setScale(.{ .number = 20 });
    const left = viewer.scroll_left;
    try previewKeys(wb, "h");
    try std.testing.expectEqual(left - 1, viewer.scroll_left);
    try previewKeys(wb, "l");
    try std.testing.expectEqual(left, viewer.scroll_left);
    try previewKeys(wb, "gg");
    try std.testing.expectEqual(0, viewer.scroll_top);
    try previewKeys(wb, "5j3k");
    try std.testing.expectEqual(2, viewer.scroll_top);
    try previewKeys(wb, "99999999999999999999999j");
    const limit = viewer.scroll_top;
    try previewKeys(wb, "10h3l");
    try std.testing.expectEqual(3, viewer.scroll_left);
    try previewKeys(wb, "G");
    const bottom = viewer.scroll_top;
    try std.testing.expect(bottom > 1);
    try std.testing.expectEqual(limit, bottom);
    try previewKeys(wb, "0");
    try std.testing.expect(viewer.scale == .fit);
    image.setScale(.{ .number = 20 });
    modal.vim.disable();
    try modal.helix.enable();
    try previewKeys(wb, "ggge");
    try std.testing.expectEqual(bottom, viewer.scroll_top);
    try previewKeys(wb, " f");
    try std.testing.expect(wb.isQuickAccessOpen());
    _ = TestWindow.dispatchWindowKey(wb, &.{ .key = .escape });
    try std.testing.expect(TestWindow.dispatchWindowKey(wb, &.{ .key = .{ .char = 'w' }, .mods = .{ .ctrl = true } }));
    try std.testing.expect(wb.window_keybindings.inChordMode());
    _ = TestWindow.dispatchWindowKey(wb, &.{ .key = .escape });
    try previewKeys(wb, ":");
    try std.testing.expect(wb.statusbar.main_part.activeInput() != null);
    modal.helix.disable();
    try std.testing.expect(wb.statusbar.main_part.activeInput() == null);
}

test "app: modal preview split respects singleton Markdown panels" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try preview_fixture.seedFile(allocator, io, &tmp, "side.md", "# Side");
    defer allocator.free(path);
    const window = try TestWindow.init(allocator, io, &.{path}, 120, 25);
    defer window.deinit();
    const wb = window.workbench;
    const modal = try ModalExtensions.activate(wb.builtin_host);
    defer modal.deinit();
    try modal.helix.enable();
    try wb.commands.execute("markdown.showPreviewToSide");
    var out: Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try terminal_workbench.renderFrame(wb, &out.writer);
    const panel = wb.activeTab().?;
    try std.testing.expect(panel.markdown_panel != null);
    try previewKeys(wb, " wv");
    try std.testing.expectEqual(3, wb.groupCount());
    try std.testing.expect(wb.activeTab() == null);
    try std.testing.expect(panel.markdown_panel != null);
}

fn previewWindowChord(wb: *Workbench, suffix: u21, ctrl: bool) !void {
    try std.testing.expect(TestWindow.dispatchWindowKey(wb, &.{ .key = .{ .char = 'w' }, .mods = .{ .ctrl = true } }));
    try std.testing.expect(wb.window_keybindings.inChordMode());
    try std.testing.expect(TestWindow.dispatchWindowKey(wb, &.{ .key = .{ .char = suffix }, .mods = .{ .ctrl = ctrl } }));
    try std.testing.expect(!wb.window_keybindings.inChordMode());
}

fn expectPreviewBindings(wb: *Workbench, helix: bool) !void {
    const service = try wb.window_keybindings.get();
    const ctx = wb.context_keys.asContext();
    const Binding = struct { []const []const u8, []const u8, []const u8 };
    const windows = [_]Binding{
        .{ &.{"ctrl+W"}, "H", "workbench.action.navigateLeft" },
        .{ &.{"ctrl+W"}, "L", "workbench.action.navigateRight" },
        .{ &.{"ctrl+W"}, "J", "workbench.action.navigateDown" },
        .{ &.{"ctrl+W"}, "K", "workbench.action.navigateUp" },
        .{ &.{"ctrl+W"}, "W", "workbench.action.navigateEditorGroups" },
        .{ &.{"ctrl+W"}, "S", "workbench.action.splitEditorDown" },
        .{ &.{"ctrl+W"}, "V", "workbench.action.splitEditorRight" },
        .{ &.{"ctrl+W"}, "Q", if (helix) "helix.closeGroup" else "vim.closeGroup" },
        .{ &.{"ctrl+W"}, "C", if (helix) "helix.closeGroup" else "vim.closeGroup" },
        .{ &.{"G"}, if (helix) "N" else "T", if (helix) "helix.nextTab" else "vim.nextTab" },
        .{ &.{"G"}, if (helix) "P" else "shift+T", if (helix) "helix.previousTab" else "vim.previousTab" },
        .{ &.{}, "ctrl+O", "workbench.action.navigateBack" },
        .{ &.{}, "ctrl+I", "workbench.action.navigateForward" },
    };
    const extras = [_]Binding{
        .{ &.{"Space"}, "F", "helix.file_picker" },
        .{ &.{"Space"}, "B", "helix.buffer_picker" },
        .{ &.{"Space"}, "shift+F", "helix.file_picker_in_current_directory" },
        .{ &.{"Space"}, "shift+E", "helix.file_explorer_in_current_buffer_directory" },
        .{ &.{"Space"}, ".", "helix.file_explorer_in_current_buffer_directory" },
        .{ &.{"Space"}, "E", "helix.file_explorer" },
        .{ &.{"Space"}, "J", "helix.jumplist_picker" },
        .{ &.{"Space"}, "G", "helix.changed_file_picker" },
        .{ &.{"Space"}, "shift+S", "helix.workspace_symbol_picker" },
        .{ &.{"Space"}, "shift+D", "helix.workspace_diagnostics_picker" },
        .{ &.{"Space"}, "shift+/", "helix.command_palette" },
        .{ &.{"Space"}, "/", "helix.global_search" },
        .{ &.{"Space"}, "'", "helix.last_picker" },
        .{ &.{"G"}, "A", "helix.goto_last_accessed_file" },
        .{ &.{"G"}, "M", "helix.goto_last_modified_file" },
        .{ &.{ "Space", "W" }, "T", "helix.transpose_view" },
        .{ &.{ "Space", "W" }, "O", "workbench.action.joinAllGroups" },
        .{ &.{"ctrl+W"}, "shift+H", "workbench.action.moveActiveEditorGroupLeft" },
        .{ &.{"ctrl+W"}, "shift+J", "workbench.action.moveActiveEditorGroupDown" },
        .{ &.{"ctrl+W"}, "shift+K", "workbench.action.moveActiveEditorGroupUp" },
        .{ &.{"ctrl+W"}, "shift+L", "workbench.action.moveActiveEditorGroupRight" },
        .{ &.{"ctrl+W"}, "=", "workbench.action.evenEditorWidths" },
    };
    for (windows) |binding| {
        const result = service.service.resolver.resolve(ctx, binding[0], binding[1]);
        try std.testing.expectEqualStrings(binding[2], result.commandId orelse "");
    }
    for (extras) |binding| {
        const result = service.service.resolver.resolve(ctx, binding[0], binding[1]);
        if (helix) try std.testing.expectEqualStrings(binding[2], result.commandId orelse "") else try std.testing.expect(!std.mem.eql(u8, binding[2], result.commandId orelse ""));
    }
}

test "app: modal preview window chords split, focus, rotate and close both viewer types" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const md = try preview_fixture.seedFile(allocator, io, &tmp, "windows.md", "# Windows");
    defer allocator.free(md);
    const png = try preview_fixture.seedBinary(allocator, io, &tmp, "windows.png", &preview_fixture.test_png_1x1);
    defer allocator.free(png);
    for ([_]bool{ false, true }) |image| {
        const window = try TestWindow.init(allocator, io, &.{if (image) png else md}, 128, 36);
        defer window.deinit();
        const wb = window.workbench;
        try TestWindow.restoreContributions(wb);
        if (!image) try wb.commands.execute("markdown.reopenAsPreview");
        const modal = try ModalExtensions.activate(wb.builtin_host);
        defer modal.deinit();
        var out: Io.Writer.Allocating = .init(allocator);
        defer out.deinit();
        try terminal_workbench.renderFrame(wb, &out.writer);
        const original = wb.activeTab().?;
        for ([_]bool{ false, true }) |helix| {
            if (helix) try modal.helix.enable() else try modal.vim.enable();
            defer if (helix) modal.helix.disable() else modal.vim.disable();
            try expectPreviewBindings(wb, helix);
            for ([_]bool{ false, true }) |vertical| {
                try previewWindowChord(wb, if (vertical) 'v' else 's', helix);
                try std.testing.expectEqual(2, wb.groupCount());
                try terminal_workbench.renderFrame(wb, &out.writer);
                const copy = wb.activeTab().?;
                try std.testing.expect(copy != original);
                try std.testing.expect(if (image) copy.isImage() else copy.markdown_preview != null);
                try previewWindowChord(wb, if (vertical) 'h' else 'k', false);
                try std.testing.expect(wb.activeTab() == original);
                try previewWindowChord(wb, 'w', helix);
                try std.testing.expect(wb.activeTab() == copy);
                try previewWindowChord(wb, if (vertical) 'q' else 'c', false);
                try std.testing.expectEqual(1, wb.groupCount());
                try std.testing.expect(wb.activeTab() == original);
            }
        }
    }
}
