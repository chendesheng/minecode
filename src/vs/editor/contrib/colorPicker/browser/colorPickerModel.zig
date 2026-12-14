// Port of `src/vs/editor/contrib/colorPicker/browser/colorPickerModel.ts`.
const std = @import("std");
const Editor = @import("../../../browser/widget/codeEditor/codeEditorWidgetTerminal.zig").Editor;

const Emitter = @import("../../../../base/common/event.zig").Emitter;
const Color = @import("../../../../base/common/color.zig").Color;
const Presentation = @import("../../../common/languages.zig").IColorPresentation;
pub const ColorPickerModel = struct {
    original_color: Color,
    color: Color,
    color_presentations: []const Presentation,
    presentation_index: usize,
    on_color_flushed: Emitter(Color),
    on_did_change_color: Emitter(Color),
    on_did_change_presentation: Emitter(?Presentation),
    pub fn init(a: std.mem.Allocator, color: Color, items: []const Presentation, index: usize) @This() {
        return .{ .color = color, .original_color = color, .color_presentations = items, .presentation_index = index, .on_color_flushed = .init(a), .on_did_change_color = .init(a), .on_did_change_presentation = .init(a) };
    }
    pub fn deinit(self: *@This()) void {
        self.on_color_flushed.deinit();
        self.on_did_change_color.deinit();
        self.on_did_change_presentation.deinit();
    }
    pub fn presentation(self: *const @This()) ?Presentation {
        if (self.presentation_index >= self.color_presentations.len) return null;
        return self.color_presentations[self.presentation_index];
    }
    pub fn setColor(self: *@This(), c: Color) !void {
        if (std.meta.eql(self.color, c)) return;
        self.color = c;
        try self.on_did_change_color.fire(c);
    }
    pub fn setColorPresentations(self: *@This(), items: []const Presentation) !void {
        self.color_presentations = items;
        if (self.presentation_index >= items.len) self.presentation_index = 0;
        try self.on_did_change_presentation.fire(self.presentation());
    }
    pub fn guessColorPresentation(self: *@This(), text: []const u8) !void {
        const prefix = text[0 .. std.mem.indexOfScalar(u8, text, '(') orelse text.len];
        var match: ?usize = null;
        for (self.color_presentations, 0..) |p, i| {
            if (std.ascii.eqlIgnoreCase(text, p.label)) {
                match = i;
                break;
            }
            if (match == null and std.ascii.startsWithIgnoreCase(p.label, prefix)) match = i;
        }
        const index = match orelse return;
        if (index == self.presentation_index) return;
        self.presentation_index = index;
        try self.on_did_change_presentation.fire(self.presentation());
    }
    pub fn selectNextColorPresentation(self: *@This()) !void {
        if (self.color_presentations.len == 0) return;
        self.presentation_index = (self.presentation_index + 1) % self.color_presentations.len;
        try self.flushColor();
        try self.on_did_change_presentation.fire(self.presentation());
    }
    pub fn flushColor(self: *@This()) !void {
        try self.on_color_flushed.fire(self.color);
    }
};
