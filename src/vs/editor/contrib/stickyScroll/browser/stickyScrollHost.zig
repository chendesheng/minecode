// Terminal adaptation of the view-model and editor dependencies of
// `src/vs/editor/contrib/stickyScroll/browser/stickyScrollWidget.ts`.
// The contribution reads the ported TerminalViewHost and Editor. The
// cell-painter supplies only resolved theme/style and focus/frame callbacks.

const TerminalViewHost = @import("../../../browser/widget/codeEditor/terminalViewHost.zig").TerminalViewHost;
const ViewLine = @import("../../../browser/viewParts/viewLines/viewLine.zig").ViewLine;
const Position = @import("../../../common/core/position.zig").Position;
const editor_options = @import("../../../common/config/editorOptions.zig");
const sticky_widget = @import("stickyScrollWidget.zig");
const sticky_controller = @import("stickyScrollController.zig");

const StickyScrollController = sticky_controller.StickyScrollController;
const Colors = sticky_widget.Colors;
const Host = sticky_widget.Host;

pub const ViewCallbacks = struct {
    context: *anyopaque,
    style_fn: ViewLine.PartStyleFn,
    decoration_bits_fn: ?*const fn ([]const u8) u32,
    colors: *const fn (*anyopaque) Colors,
    focus_editor: *const fn (*anyopaque) void,
};

pub const StickyScrollHost = struct {
    view_model: *TerminalViewHost,
    view_callbacks: ViewCallbacks,
    controller: ?*StickyScrollController = null,

    pub fn init(view_model: *TerminalViewHost, view_callbacks: ViewCallbacks) StickyScrollHost {
        return .{ .view_model = view_model, .view_callbacks = view_callbacks };
    }

    pub fn attach(self: *StickyScrollHost, controller: *StickyScrollController) void {
        self.controller = controller;
    }

    pub fn interface(self: *StickyScrollHost) Host {
        return .{
            .context = self,
            .view_context = viewContext,
            .view_model = viewModel,
            .view_line_options = viewLineOptions,
            .style_fn = self.view_callbacks.style_fn,
            .decoration_bits_fn = self.view_callbacks.decoration_bits_fn,
            .line_numbers = lineNumbers,
            .cursor_model_line = cursorModelLine,
            .folding_model = foldingModel,
            .options = options,
            .colors = colors,
            .gutter_width = gutterWidth,
            .fold_cell_column = foldCellColumn,
            .show_folding_controls = showFoldingControls,
            .view_line_count = viewLineCount,
            .view_line_for_model_line = viewLineForModelLine,
            .position_at_cell = positionAtCell,
            .is_model_line_visible = isModelLineVisible,
            .available_width = availableWidth,
            .scroll_left = scrollLeft,
            .request_frame = requestFrame,
            .remove_widget = removeWidget,
            .on_sticky_click = onStickyClick,
            .reveal_position = revealPosition,
            .reveal_line_centered = revealLineCentered,
            .toggle_fold = toggleFold,
            .focus_editor = focusEditor,
            .set_show_end_for_line = setShowEndForLine,
            .focus_next = focusNext,
            .focus_previous = focusPrevious,
            .go_to_focused = goToFocused,
            .select_editor = selectEditor,
            .show_context_menu = showContextMenu,
            .on_definition_hover = onDefinitionHover,
        };
    }

    fn selfFrom(context: *anyopaque) *StickyScrollHost {
        return @ptrCast(@alignCast(context));
    }

    fn onDefinitionHover(context: *anyopaque, index: usize, position: ?Position, mods: @import("ui").Modifiers) void {
        if (selfFrom(context).controller) |controller| controller.onDefinitionHover(index, position, mods);
    }

    fn showContextMenu(context: *anyopaque, x: usize, y: usize) void {
        const self = selfFrom(context);
        if (self.controller) |controller| controller.onContextMenu(x, y) catch {};
    }

    fn viewContext(context: *anyopaque) *@import("../../../common/viewModel/viewContext.zig").ViewContext {
        return &selfFrom(context).view_model.context;
    }

    fn viewModel(context: *anyopaque) @import("../../../common/viewModel.zig").IViewModel {
        return selfFrom(context).view_model.viewModelInterface();
    }

    fn viewLineOptions(context: *anyopaque) @import("../../../browser/viewParts/viewLines/viewLineOptions.zig").ViewLineOptions {
        return selfFrom(context).view_model.viewLineOptions();
    }

    fn lineNumbers(context: *anyopaque) editor_options.InternalEditorRenderLineNumbersOptions {
        return selfFrom(context).view_model.options.get(.lineNumbers);
    }

    fn cursorModelLine(context: *anyopaque) usize {
        return selfFrom(context).view_model.editor.modelCursorPosition().lineNumber;
    }

    fn foldingModel(context: *anyopaque) ?*@import("../../../contrib/folding/browser/foldingModel.zig").FoldingModel {
        const contribution = FoldingController.get(selfFrom(context).view_model.editor) orelse return null;
        return contribution.foldingModel();
    }

    fn options(context: *anyopaque) editor_options.EditorStickyScrollOptions {
        return selfFrom(context).view_model.options.get(.stickyScroll);
    }

    fn colors(context: *anyopaque) Colors {
        const self = selfFrom(context);
        return self.view_callbacks.colors(self.view_callbacks.context);
    }

    fn gutterWidth(context: *anyopaque) usize {
        return selfFrom(context).view_model.editor.gutterWidth();
    }

    fn scrollLeft(context: *anyopaque) usize {
        return selfFrom(context).view_model.editor.scrollLeft();
    }

    fn foldCellColumn(context: *anyopaque) usize {
        return selfFrom(context).view_model.editor.foldCellColumn();
    }

    fn showFoldingControls(context: *anyopaque) editor_options.ShowFoldingControls {
        return selfFrom(context).view_model.options.get(.showFoldingControls);
    }

    fn viewLineCount(context: *anyopaque) usize {
        return selfFrom(context).view_model.editor.viewLineCount();
    }

    fn positionAtCell(context: *anyopaque, model_line: usize, offset: usize) ?Position {
        const self = selfFrom(context);
        const view_line = viewLineForModelLine(context, model_line);
        if (view_line == 0) return null;
        return self.view_model.editor.positionAtViewPoint(view_line, offset) catch null;
    }

    fn viewLineForModelLine(context: *anyopaque, model_line: usize) usize {
        const self = selfFrom(context);
        const line_count = self.view_model.editor.model.getLineCount();
        if (model_line < 1 or model_line > line_count) return 0;
        return self.view_model.editor.viewPositionOfModelPosition(Position.init(model_line, 1)).lineNumber;
    }

    fn isModelLineVisible(context: *anyopaque, model_line: usize) bool {
        return selfFrom(context).view_model.editor.isModelLineVisible(model_line);
    }

    fn availableWidth(context: *anyopaque, cols: usize) usize {
        const self = selfFrom(context);
        return cols -| self.view_model.editor.scrollbar_width;
    }

    fn removeWidget(context: *anyopaque) void {
        const self = selfFrom(context);
        _ = self.view_model.viewRef().removeOverlayWidget("editor.contrib.stickyScrollWidget");
        self.controller = null;
    }

    fn requestFrame(context: *anyopaque) void {
        const self = selfFrom(context);
        const controller = self.controller orelse return;
        self.view_model.viewRef().layoutOverlayWidget(controller.widget.interface());
    }

    fn onStickyClick(context: *anyopaque, click: sticky_widget.StickyClick) void {
        const self = selfFrom(context);
        if (self.controller) |controller| controller.onMouseClick(click);
    }

    /// StickyScrollController._revealInEditor: reveal the *model* position
    /// through ViewLines before setting the selection and returning focus.
    /// Normal clicks request horizontal reveal; shift-click reveals just the
    /// line vertically, as CodeEditorWidget.revealLineInCenterIfOutsideViewport.
    fn revealInEditor(self: *StickyScrollHost, position: Position, vertical_type: @import("../../../common/viewEvents.zig").VerticalRevealType, reveal_horizontal: bool) void {
        const editor = self.view_model.editor;
        const validated = editor.model.validatePosition(position);
        const view_position = editor.viewPositionOfModelPosition(validated);
        editor.emitViewEvent(.{ .ViewRevealRangeRequest = .{
            .source = "api",
            .minimalReveal = false,
            .range = @import("../../../common/core/range.zig").Range.fromPositions(view_position, view_position),
            .selections = null,
            .verticalType = vertical_type,
            .revealHorizontal = reveal_horizontal,
            .scrollType = .Smooth,
        } });
        editor.setPosition(validated) catch return;
        self.view_callbacks.focus_editor(self.view_callbacks.context);
    }

    fn revealPosition(context: *anyopaque, position: Position) void {
        selfFrom(context).revealInEditor(position, .Simple, true);
    }

    fn revealLineCentered(context: *anyopaque, line: usize) void {
        selfFrom(context).revealInEditor(Position.init(line, 1), .CenterIfOutsideViewport, false);
    }

    fn toggleFold(context: *anyopaque, model_line: usize) void {
        const self = selfFrom(context);
        const contribution = FoldingController.get(self.view_model.editor) orelse return;
        _ = contribution.toggleFoldAtModelLine(model_line) catch {};
    }

    fn focusEditor(context: *anyopaque) void {
        const self = selfFrom(context);
        self.view_callbacks.focus_editor(self.view_callbacks.context);
    }

    fn setShowEndForLine(context: *anyopaque, index: ?usize) void {
        const self = selfFrom(context);
        if (self.controller) |controller| controller.setShowEndForLine(index);
    }

    fn focusNext(context: *anyopaque) void {
        const self = selfFrom(context);
        if (self.controller) |controller| controller.focusNext();
    }

    fn focusPrevious(context: *anyopaque) void {
        const self = selfFrom(context);
        if (self.controller) |controller| controller.focusPrevious();
    }

    fn goToFocused(context: *anyopaque) void {
        const self = selfFrom(context);
        if (self.controller) |controller| controller.goToFocused();
    }

    fn selectEditor(context: *anyopaque) void {
        const self = selfFrom(context);
        if (self.controller) |controller| controller.selectEditor();
    }
};

test "sticky host ignores navigation after controller detachment" {
    var dummy: TerminalViewHost = undefined;
    var host = StickyScrollHost.init(&dummy, undefined);
    onDetachedClick(&host);
    try @import("std").testing.expect(host.controller == null);
}

fn onDetachedClick(host: *StickyScrollHost) void {
    const iface = host.interface();
    iface.on_sticky_click(host, .{ .model_line = 1, .position = .init(1, 1), .end_line = 1, .folding_icon = false, .mods = .{ .ctrl = true }, .button = .left });
    iface.on_definition_hover.?(host, 0, .init(1, 1), .{ .ctrl = true });
}

const FoldingController = @import("../../folding/browser/folding.zig").FoldingController;
