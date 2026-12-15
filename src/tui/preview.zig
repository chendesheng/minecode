//! Standalone read-only `--preview` terminal viewer.
//!
//! Mounts a single `View` directly on the terminal surface without launching
//! the full workbench, supporting keyboard/wheel scrolling, optional JSON
//! diagnostics refresh, and the configured quit keybinding.
const std = @import("std");
const Io = std.Io;
const ui = @import("ui");
const tui = ui.tty;
const input = ui.input;

const Editor = @import("../vs/editor/browser/widget/codeEditor/codeEditorWidgetTerminal.zig").Editor;
const View = @import("../vs/editor/standalone/browser/terminalEditorView.zig").View;
const desktop = @import("../vs/workbench/electron-browser/desktop.contribution.zig");
const KeybindingService = @import("../vs/workbench/services/keybinding/browser/keybindingService.zig").KeybindingService;
const UserKeybindings = @import("../vs/workbench/services/keybinding/browser/userKeybindings.zig").UserKeybindings;
const ResolvedKeybindingItem = @import("../vs/platform/keybinding/common/resolvedKeybindingItem.zig").ResolvedKeybindingItem;
const JsonLanguageFeatures = @import("../vs/workbench/services/language/common/jsonLanguageFeatures.zig").JsonLanguageFeatures;

pub fn isJsonPath(path: []const u8) bool {
    return std.ascii.endsWithIgnoreCase(path, ".json") or
        std.ascii.endsWithIgnoreCase(path, ".jsonc") or
        std.ascii.endsWithIgnoreCase(path, ".code-snippets");
}

pub fn run(
    allocator: std.mem.Allocator,
    io: Io,
    out: *Io.Writer,
    editor: *Editor,
    initial_size: tui.Size,
    json_features: ?*JsonLanguageFeatures,
    keybindings_paths: []const []const u8,
) !void {
    const overrides = try UserKeybindings.load(allocator, io, keybindings_paths);
    defer overrides.deinit();
    const items = try std.mem.concat(allocator, *const ResolvedKeybindingItem, &.{ overrides.userItems(), overrides.removals() });
    defer allocator.free(items);
    var quit_requested = false;
    const bindings = try KeybindingService.initWithOptions(allocator, .{
        .rules = desktop.quit_action.keybindings,
        .overrides = items,
        .executor = .{ .context = &quit_requested, .execute = executePreviewCommand },
    });
    defer bindings.deinit();
    const quit_binding = try bindings.service.lookupKeybinding(allocator, desktop.quit_id, true);
    const quit_label = if (quit_binding) |binding| binding.getLabel() else null;
    var size = initial_size;
    try tui.hideCursor(out);
    defer tui.showCursor(out) catch {};

    const view = try View.init(allocator, editor);
    defer view.deinit();
    try view.setScrollbarWidth(0);
    // The preview is its own focused editor surface; without the focus event
    // the view cursors stay hidden and `--preview` never shows a caret.
    _ = view.setFocused(true);
    try setPreviewStatus(editor, view, quit_label);
    // The preview owns the whole terminal surface, so it can emit OSC 22
    // directly from `View.render`.
    view.setPointerShapes(true);

    try view.renderAnsi(out);
    try syncCursor(out, view);
    try out.flush();

    var input_buffer = try std.ArrayList(u8).initCapacity(allocator, 256);
    defer input_buffer.deinit(allocator);

    while (true) {
        const ready = try tui.pollInput(250);
        if (json_features) |features| {
            if (features.dispatchResponses(false)) {
                try setPreviewStatus(editor, view, quit_label);
                try view.renderAnsi(out);
                try syncCursor(out, view);
                try out.flush();
            }
        }

        if (try tui.resizedSize()) |new_size| {
            size = new_size;
            editor.setViewport(size.width, size.height);
            view.invalidate();
            try tui.clearScreen(out);
            try view.renderAnsi(out);
            try syncCursor(out, view);
            try out.flush();
            continue;
        }

        if (!ready) continue;

        const bytes = try tui.readFd(allocator, io, 0, &input_buffer);
        const decoded = try ui.input.decodeWithRemainder(allocator, bytes);
        var events = decoded.items;
        defer events.deinit(allocator);
        const consumed = decoded.consumed;

        var redraw = false;
        for (events.items) |*item| {
            switch (item.*) {
                .focus => {},
                .key => |event| {
                    _ = bindings.dispatch(event);
                    if (quit_requested) return;
                    if (handlePreviewKey(editor, view, event)) redraw = true;
                },
                .mouse => |event| {
                    if (event.kind == .move) {
                        const shape = view.pointerAt(event.x, event.y) catch .default;
                        if (view.setPointer(shape)) redraw = true;
                    }
                    if (handlePreviewMouse(editor, view, event)) redraw = true;
                },
            }
        }
        if (consumed < input_buffer.items.len) {
            const remainder = input_buffer.items.len - consumed;
            std.mem.copyForwards(u8, input_buffer.items[0..remainder], input_buffer.items[consumed..]);
            input_buffer.shrinkRetainingCapacity(remainder);
        } else {
            input_buffer.clearRetainingCapacity();
        }
        if (redraw) {
            try view.renderAnsi(out);
            try syncCursor(out, view);
            try out.flush();
        }
    }
}

/// Hides the hardware cursor when it has no cell, otherwise moves it to the
/// view's caret and shows it.
fn syncCursor(out: *Io.Writer, view: *View) !void {
    if (view.surface.textCursor() != null) return; // Surface.render positioned the input cursor.
    if (view.cursorPresentation()) |cursor| {
        try tui.moveCursor(out, .{ .row = cursor.cell.row + 1, .col = cursor.cell.col + 1 });
        try ui.screen.setCursorStyle(out, cursor.shape, cursor.blinking);
        try tui.showCursor(out);
    } else {
        try tui.hideCursor(out);
    }
}

/// Fills the view's fallback status row with the read-only preview text.
fn setPreviewStatus(editor: *Editor, view: *View, quit_label: ?[]const u8) !void {
    const position = editor.modelCursorPosition();
    var status_buf: [1024]u8 = undefined;
    const status = std.fmt.bufPrint(
        &status_buf,
        " {s}{s}  Ln {d}, Col {d}  {s}  PREVIEW  wheel/Up/Down scroll{s}{s}{s}{s}{s}",
        .{
            editor.path,
            if (editor.isDirty()) "*" else "",
            position.lineNumber,
            position.column,
            editor.languageId(),
            if (quit_label != null) "  " else "",
            quit_label orelse "",
            if (quit_label != null) " quit" else "",
            if (editor.message().len > 0) "  " else "",
            editor.message(),
        },
    ) catch status_buf[0..0];
    view.setStatusText(status, "");
    try view.refresh();
}

fn executePreviewCommand(context: *anyopaque, command: []const u8) !void {
    if (std.mem.eql(u8, command, desktop.quit_id)) {
        const requested: *bool = @ptrCast(@alignCast(context));
        requested.* = true;
    }
}

fn handlePreviewKey(editor: *Editor, view: *View, event: input.KeyEvent) bool {
    if (event.mods.ctrl or event.mods.alt) return false;

    const page = editor.textHeight();
    const maximum = editor.viewLineCount() -| page;
    const changed = switch (event.key) {
        .up => editor.scrollViewLines(-1),
        .down => editor.scrollViewLines(1),
        .page_up => editor.scrollViewLines(-@as(isize, @intCast(page))),
        .page_down => editor.scrollViewLines(@intCast(page)),
        .home => editor.setTopViewLine(1),
        .end => editor.setTopViewLine(maximum + 1),
        else => false,
    };
    if (changed) view.refresh() catch return false;
    return changed;
}

fn handlePreviewMouse(editor: *Editor, view: *View, event: ui.MouseEvent) bool {
    if (event.kind != .wheel or event.default_prevented) return false;
    if (event.y >= editor.textHeight()) return false;
    var changed = false;
    if (event.delta_x != 0) changed = editor.scrollColumns(event.delta_x) or changed;
    if (event.delta_y != 0) changed = editor.scrollViewLines(event.delta_y) or changed;
    if (!changed) return false;
    view.refresh() catch return false;
    return true;
}
