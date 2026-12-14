// Port of `src/vs/editor/contrib/colorPicker/browser/hoverColorPicker/hoverColorPicker.ts`.
const std = @import("std");
const Editor = @import("../../../../browser/widget/codeEditor/codeEditorWidgetTerminal.zig").Editor;

const MouseTarget = @import("../../../../browser/editorBrowser.zig").MouseTarget;
pub fn isOnColorDecorator(target: MouseTarget) bool {
    const detail = target.detail orelse return false;
    if (detail != .content_text) return false;
    const text = detail.content_text.injected_text orelse return false;
    const class = text.options.inlineClassName orelse return false;
    return text.options.attachedData != null and std.mem.endsWith(u8, class, " colorpicker-color-decoration");
}
