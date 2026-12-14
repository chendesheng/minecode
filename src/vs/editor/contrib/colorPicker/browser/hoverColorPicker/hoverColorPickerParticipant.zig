// Port of `src/vs/editor/contrib/colorPicker/browser/hoverColorPicker/hoverColorPickerParticipant.ts`.
// The terminal hover delegates interactive parts to a positioned content widget.
const std = @import("std");
const Editor = @import("../../../../browser/widget/codeEditor/codeEditorWidgetTerminal.zig").Editor;

const Widget = @import("../colorPickerWidget.zig").ColorPickerWidget;
const Detector = @import("../colorDetector.zig").ColorDetector;
const Range = @import("../../../../common/core/range.zig").Range;
const Source = @import("../../../../contrib/hover/browser/hoverTypes.zig").HoverStartSource;
const Scheduler = @import("../../../../../base/common/async.zig").RunOnceScheduler(*HoverColorPickerParticipant);
pub const HoverColorPickerParticipant = struct {
    pub const hoverOrdinal = 2;
    widget: Widget = undefined,
    scheduler: Scheduler,
    range: ?Range = null,
    pub fn init(self: *@This(), e: *Editor) !void {
        self.* = .{ .scheduler = Scheduler.init(self, computeAsync, 300) };
        try self.widget.init(e, false);
    }
    pub fn deinit(self: *@This()) void {
        self.scheduler.cancel();
        self.widget.deinit();
    }
    pub fn handleHide(self: *@This()) void {
        self.scheduler.cancel();
        self.range = null;
        self.widget.hide() catch {};
    }
    pub fn show(self: *@This(), range: Range, source: Source, delay: u64) bool {
        const e = self.widget.editor;
        const mode = e.contribution_options.color_decorators_activated_on;
        if ((source == .mouse and mode == .click) or (source == .click and mode == .hover)) return false;
        const detector = e.getContribution(Detector) orelse return false;
        const data = detector.getColorData(range.startPosition()) orelse return false;
        if (!detector.hasDecorator(data.color_info.range)) return false;
        if (Range.equalsRange(self.range, data.color_info.range) and (self.widget.visible or (delay != 0 and self.scheduler.isScheduled()))) return true;
        self.handleHide();
        self.range = data.color_info.range;
        if (delay != 0 and e.window_queue != null) {
            self.scheduler.attachWindow(e.window_queue.?);
            self.scheduler.schedule(@import("../../../../../base/common/async.zig").nowMs(e.clockIo()), @intCast(delay));
        } else self.computeAsync();
        return true;
    }
    fn computeAsync(self: *@This()) void {
        const detector = self.widget.editor.getInstantiatedContribution(Detector) orelse return;
        const data = detector.getColorData((self.range orelse return).startPosition()) orelse return;
        if (detector.hasDecorator(data.color_info.range)) self.widget.show(data) catch {};
    }
};
