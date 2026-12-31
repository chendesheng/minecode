//! Terminal input adapter for CodeEditorWidget.trigger and viewUserInputEvents
//! in `src/vs/editor/browser/widget/codeEditor/codeEditorWidget.ts`.
//!
//! Translates an already-decoded ui KeyEvent into editor commands and type/paste
//! operations. Like TextAreaEditContextInput.onPaste, the paste event
//! carries the entire text. A decoded boundary marker has no payload.
//! Widget dispatch uses the view's explicit key-target interface. Terminal
//! bracketed paste and the legacy navigation fallbacks are adaptations to input
//! with no browser keyboard/composition event source.

const ViewBinding = @import("terminalEditorView.zig").ViewBinding;
const std = @import("std");
const Editor = @import("codeEditorWidgetTerminal.zig").Editor;
const input = @import("ui").input;
const IEditorKeyTarget = @import("../../editorBrowser.zig").IEditorKeyTarget;

pub fn isCtrlChar(event: input.KeyEvent, wanted: u21) bool {
    if (!event.mods.ctrl or event.mods.alt or event.mods.shift) return false;
    return switch (event.key) {
        .char => |ch| ch == wanted,
        else => false,
    };
}

/// Apply a decoded editor event. Only the window lifecycle can request exit.
pub fn dispatch(editor: *Editor, event: input.KeyEvent) void {
    _ = dispatchWithResult(editor, event);
}

/// Apply a decoded editor event, returning true when a stacked `"type"`
/// command override consumed printable text input.
pub fn dispatchWithResult(editor: *Editor, event: input.KeyEvent) bool {
    editor.onBeforeInteractionEvent();
    editor.clearMessage();

    if (event.from_paste) {
        if (event.key == .text and event.key.text.len != 0) {
            editor.pasteText(event.key.text) catch |err| editor.setMessage("edit failed: {s}", .{@errorName(err)});
        }
        return false;
    }

    if (editor.dispatchShortcut(event) catch |err| blk: {
        editor.setMessage("shortcut failed: {s}", .{@errorName(err)});
        break :blk false;
    }) {
        return false;
    }

    switch (event.key) {
        .paste_start, .paste_end => return false,
        .f1, .f2, .f3, .f4, .f5, .f6, .f7, .f8, .f9, .f10, .f11, .f12 => {},
        .text => |text| {
            if (event.mods.ctrl or event.mods.alt or event.mods.meta) return false;
            return editor.dispatchTypeText(text) catch |err| blk: {
                editor.setMessage("edit failed: {s}", .{@errorName(err)});
                break :blk false;
            };
        },
        .char => |ch| {
            if (event.mods.ctrl or event.mods.alt or event.mods.meta) return false;
            var buffer: [4]u8 = undefined;
            const encoded = std.unicode.utf8Encode(ch, &buffer) catch return false;
            return editor.dispatchTypeText(buffer[0..encoded]) catch |err| blk: {
                editor.setMessage("edit failed: {s}", .{@errorName(err)});
                break :blk false;
            };
        },
        .enter => editor.newline() catch |err| editor.setMessage("edit failed: {s}", .{@errorName(err)}),
        .tab => editor.insertTab() catch |err| editor.setMessage("edit failed: {s}", .{@errorName(err)}),
        .backtab => editor.outdent() catch |err| editor.setMessage("edit failed: {s}", .{@errorName(err)}),
        .backspace => editor.deleteLeft() catch |err| editor.setMessage("edit failed: {s}", .{@errorName(err)}),
        .delete => editor.deleteRight() catch |err| editor.setMessage("edit failed: {s}", .{@errorName(err)}),
        .escape => {
            if (editor.cursorCount() > 1) {
                editor.removeSecondaryCursors() catch |err| editor.setMessage("remove cursors failed: {s}", .{@errorName(err)});
            } else {
                editor.cancelSelection() catch |err| editor.setMessage("edit failed: {s}", .{@errorName(err)});
            }
        },
        .left => {
            if (event.mods.alt and event.mods.shift) {
                _ = editor.executeShortcutCommand("editor.action.smartSelect.shrink") catch |err| editor.setMessage("shrink selection failed: {s}", .{@errorName(err)});
            } else if (event.mods.ctrl) {
                editor.moveWordLeft(event.mods.shift) catch |err| editor.setMessage("move failed: {s}", .{@errorName(err)});
            } else {
                editor.moveLeft(event.mods.shift) catch |err| editor.setMessage("move failed: {s}", .{@errorName(err)});
            }
        },
        .right => {
            if (event.mods.alt and event.mods.shift) {
                _ = editor.executeShortcutCommand("editor.action.smartSelect.expand") catch |err| editor.setMessage("expand selection failed: {s}", .{@errorName(err)});
            } else if (event.mods.ctrl) {
                editor.moveWordRight(event.mods.shift) catch |err| editor.setMessage("move failed: {s}", .{@errorName(err)});
            } else {
                editor.moveRight(event.mods.shift) catch |err| editor.setMessage("move failed: {s}", .{@errorName(err)});
            }
        },
        .up => {
            if (event.mods.ctrl and event.mods.alt) {
                _ = editor.executeShortcutCommand("editor.action.insertCursorAbove") catch |err| editor.setMessage("add cursor failed: {s}", .{@errorName(err)});
            } else if (event.mods.alt) {
                if (event.mods.shift) {
                    _ = editor.executeShortcutCommand("editor.action.copyLinesUp") catch |err| editor.setMessage("copy lines failed: {s}", .{@errorName(err)});
                } else {
                    _ = editor.executeShortcutCommand("editor.action.moveLinesUp") catch |err| editor.setMessage("move lines failed: {s}", .{@errorName(err)});
                }
            } else {
                editor.moveUp(event.mods.shift) catch |err| editor.setMessage("move failed: {s}", .{@errorName(err)});
            }
        },
        .down => {
            if (event.mods.ctrl and event.mods.alt) {
                _ = editor.executeShortcutCommand("editor.action.insertCursorBelow") catch |err| editor.setMessage("add cursor failed: {s}", .{@errorName(err)});
            } else if (event.mods.alt) {
                if (event.mods.shift) {
                    _ = editor.executeShortcutCommand("editor.action.copyLinesDown") catch |err| editor.setMessage("copy lines failed: {s}", .{@errorName(err)});
                } else {
                    _ = editor.executeShortcutCommand("editor.action.moveLinesDown") catch |err| editor.setMessage("move lines failed: {s}", .{@errorName(err)});
                }
            } else {
                editor.moveDown(event.mods.shift) catch |err| editor.setMessage("move failed: {s}", .{@errorName(err)});
            }
        },
        .home => {
            if (event.mods.ctrl) {
                editor.moveDocStart(event.mods.shift) catch |err| editor.setMessage("move failed: {s}", .{@errorName(err)});
            } else {
                editor.moveLineStart(event.mods.shift) catch |err| editor.setMessage("move failed: {s}", .{@errorName(err)});
            }
        },
        .end => {
            if (event.mods.ctrl) {
                editor.moveDocEnd(event.mods.shift) catch |err| editor.setMessage("move failed: {s}", .{@errorName(err)});
            } else {
                editor.moveLineEnd(event.mods.shift) catch |err| editor.setMessage("move failed: {s}", .{@errorName(err)});
            }
        },
        .page_up => editor.movePageUp(event.mods.shift) catch |err| editor.setMessage("move failed: {s}", .{@errorName(err)}),
        .page_down => editor.movePageDown(event.mods.shift) catch |err| editor.setMessage("move failed: {s}", .{@errorName(err)}),
        .insert => {},
    }
    return false;
}

const ContributionView = @import("terminalEditorView.zig").IEditorView;
pub fn handleViewKey(editor: *Editor, view: *ContributionView, event: *@import("ui").KeyEvent, now_ms: i64, fallback: ?@import("ui").KeyEvent) !void {
    if (view.interface().dispatchTextSelectionCopy(event)) return;
    if (ViewBinding.input(editor)) |handler| return handler.key(view, event, now_ms, fallback);
    if (view.interface().dispatchKey(event)) return;
    return dispatch(editor, fallback orelse event.*);
}

pub fn handleViewMouse(editor: *Editor, view: *ContributionView, event: *@import("ui").MouseEvent) !bool {
    if (ViewBinding.input(editor)) |handler| return handler.mouse(view, event);
    return view.dispatchMouse(event);
}
