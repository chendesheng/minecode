// Controller-aware editor input handling (hover, suggest, snippet and word
// highlight) for the terminal editor. The browser dispatcher keeps the generic
// key/paste/text routing; this contribution-level module owns the encoded
// contribution interactions.
const ViewBinding = @import("../browser/widget/codeEditor/terminalEditorView.zig").ViewBinding;
const std = @import("std");
const input = @import("ui").input;
const Editor = @import("../browser/widget/codeEditor/codeEditorWidgetTerminal.zig").Editor;
const IEditorKeyTarget = @import("../browser/editorBrowser.zig").IEditorKeyTarget;
const ContentHoverController = @import("./hover/browser/contentHoverController.zig").ContentHoverController;
const GlyphHoverController = @import("./hover/browser/glyphHoverController.zig").GlyphHoverController;
const WordHighlighterContribution = @import("./wordHighlighter/browser/wordHighlighter.zig").WordHighlighterContribution;
const hoverTypes = @import("./hover/browser/hoverTypes.zig");
const SuggestController = @import("./suggest/browser/suggestController.zig").SuggestController;
const SnippetController2 = @import("./snippet/browser/snippetController2.zig").SnippetController2;
const dispatchMod = @import("../browser/widget/codeEditor/codeEditorWidgetTerminalInput.zig");
const dispatch = dispatchMod.dispatch;

/// Runs the editor contributions and editor command for a decoded key.
/// The result is false: host quit is handled before this editor dispatch.
pub fn handleKeyEvent(
    view: IEditorKeyTarget,
    initial_hover: ?*ContentHoverController,
    initial_word_highlighter: ?*WordHighlighterContribution,
    initial_suggest: ?*SuggestController,
    editor: *Editor,
    event: *input.KeyEvent,
    is_pasting: *bool,
    now_ms: i64,
    fallback: ?input.KeyEvent,
) !bool {
    editor.onBeforeInteractionEvent();
    const hover = initial_hover orelse editor.getInstantiatedContribution(ContentHoverController);
    const glyph_hover = editor.getInstantiatedContribution(@import("./hover/browser/glyphHoverController.zig").GlyphHoverController);
    const suggest = initial_suggest orelse editor.getInstantiatedContribution(SuggestController);
    if (glyph_hover) |controller| controller.onKeyDown(event);
    if (suggest) |controller| {
        if (try controller.handleKey(event, now_ms)) return false;
    }
    if (hover) |controller| if (controller.onKeyDown(event)) return false;
    if (editor.getInstantiatedContribution(@import("./snippet/browser/snippetController2.zig").SnippetController2)) |controller| {
        if (controller.isInSnippet()) {
            switch (event.key) {
                .tab => if (try controller.next()) return false,
                .backtab => if (try controller.previous()) return false,
                .escape => {
                    controller.cancel(true);
                    return false;
                },
                else => {},
            }
        }
    }
    if (initial_word_highlighter orelse editor.getInstantiatedContribution(WordHighlighterContribution)) |highlighter| {
        if (highlighter.handleKey(event)) return false;
    }
    if (view.dispatchKey(event)) return false;
    return dispatch(editor, fallback orelse event.*, is_pasting);
}

pub fn handleMouseEvent(
    view: anytype,
    initial_hover: ?*ContentHoverController,
    initial_suggest: ?*SuggestController,
    editor: *Editor,
    event: *input.MouseEvent,
) !bool {
    editor.onBeforeInteractionEvent();
    const hover = initial_hover orelse editor.getInstantiatedContribution(ContentHoverController);
    const glyph_hover = editor.getInstantiatedContribution(@import("./hover/browser/glyphHoverController.zig").GlyphHoverController);
    const suggest = initial_suggest orelse editor.getInstantiatedContribution(SuggestController);
    if (event.kind != .move) {
        editor.clearMessage();
    }

    const target = try view.mouseTargetAt(event.x, event.y);
    const hover_event = hoverTypes.EditorMouseEvent{
        .target = target,
        .x = event.x,
        .y = event.y,
        .mods = event.mods,
        .button = event.button,
    };
    if (glyph_hover) |controller| switch (event.kind) {
        .down => controller.onMouseDown(hover_event),
        .up => controller.onMouseUp(),
        .move => switch (target.type) {
            .status, .unknown, .textarea, .outside_editor => controller.onEditorMouseLeave(hover_event),
            else => controller.onMouseMove(hover_event),
        },
        .wheel, .click, .dblclick => {},
    };
    if (hover) |controller| switch (event.kind) {
        .down => controller.onMouseDown(hover_event),
        .up => controller.onMouseUp(),
        .move => switch (target.type) {
            // The gutter and overlay widgets are inside the editor area in
            // VS Code, so they produce a mouse move (with no anchor) and the
            // sticky hover gets its grace period. The status row is outside
            // the editor, so it is a mouse leave.
            .content_text, .content_empty, .content_widget, .gutter_line_numbers, .gutter_glyph_margin, .gutter_line_decorations, .gutter_view_zone, .content_view_zone, .scrollbar, .overview_ruler, .overlay_widget => controller.onMouseMove(hover_event),
            .status, .unknown, .textarea, .outside_editor => controller.onEditorMouseLeave(hover_event),
        },
        .wheel, .click, .dblclick => {},
    };

    if (event.kind == .down and target.type != .content_widget) {
        if (suggest) |controller| {
            if (!controller.widget.details.contains(target.element)) controller.cancel();
        }
    }
    if (event.kind == .down and event.button == .right and editor.in_diff_editor) {
        if (editor.contribution_services) |services| {
            const surface = view.surfaceContext();
            if (try services.invokeFunction(@import("contextmenu/browser/contextmenu.zig").showDiffEditorMenu, .{
                editor, target,
                @import("../../platform/contextview/browser/contextMenuService.zig").Anchor{
                    .x = surface.x + event.x,
                    .y = surface.y + event.y,
                    .opening_press = true,
                },
            })) return true;
        }
    }
    return view.dispatchMouse(event);
}

pub fn cancelSuggestions(editor: *Editor) void {
    if (editor.getInstantiatedContribution(SuggestController)) |suggest| suggest.cancel();
}

pub fn hideHovers(editor: *Editor) void {
    if (editor.getInstantiatedContribution(ContentHoverController)) |hover| hover.hideContentHover();
    if (editor.getInstantiatedContribution(@import("hover/browser/glyphHoverController.zig").GlyphHoverController)) |glyph| glyph.hideGlyphHover();
}

const View = @import("../browser/widget/codeEditor/terminalEditorView.zig").IEditorView;
pub const view_input = ViewBinding.ContributionInput{ .key = onKey, .mouse = onMouse, .hide_hovers = hideHovers, .cancel_suggestions = cancelSuggestions };
fn onKey(view: *View, event: *input.KeyEvent, pasting: *bool, now_ms: i64, fallback: ?input.KeyEvent) !bool {
    return handleKeyEvent(view.interface(), null, null, null, view.editor, event, pasting, now_ms, fallback);
}
fn onMouse(view: *View, event: *input.MouseEvent) !bool {
    return handleMouseEvent(view, null, null, view.editor, event);
}
