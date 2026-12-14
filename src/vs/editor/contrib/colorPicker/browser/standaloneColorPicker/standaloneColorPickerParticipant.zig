// Port of `src/vs/editor/contrib/colorPicker/browser/standaloneColorPicker/standaloneColorPickerParticipant.ts`.
const std = @import("std");
const Editor = @import("../../../../browser/widget/codeEditor/codeEditorWidgetTerminal.zig").Editor;

const colors = @import("../color.zig");
const Token = @import("../../../../../base/common/cancellation.zig").CancellationToken;
pub const StandaloneColorPickerParticipant = struct {
    pub fn createColorHover(a: std.mem.Allocator, e: *Editor, fallback: colors.IColorData, t: Token) !?colors.IColorData {
        const features = e.language_features orelse return null;
        const data = try colors.getColors(a, &features.color_provider, e.model, t, .auto);
        var found: ?colors.IColorData = null;
        for (data) |d| if (d.color_info.range.containsRange(&fallback.color_info.range)) {
            found = d;
        };
        return found;
    }
};
