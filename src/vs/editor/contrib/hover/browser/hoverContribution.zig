// Port of `src/vs/editor/contrib/hover/browser/hoverContribution.ts`.
// Native view participants and widget registrations follow the mounted editor.
const std = @import("std");
const Allocator = std.mem.Allocator;
const View = @import("../../../browser/widget/codeEditor/terminalEditorView.zig").IEditorView;
const theme_mod = @import("../../../common/editorTheme.zig");
const Theme = @import("../../../../platform/theme/common/themeService.zig").IColorTheme;
const accessor_mod = @import("../../../../platform/instantiation/common/instantiation.zig");
const labels_mod = @import("../../../../platform/keybinding/common/keybinding.zig");
const Editor = @import("../../../browser/widget/codeEditor/codeEditorWidgetTerminal.zig").Editor;
const ModelDecorationSink = @import("../../../browser/widget/codeEditor/terminalModelDecorations.zig").ModelDecorationSink;
const editorBrowser = @import("../../../browser/editorBrowser.zig");
const Position = @import("../../../common/core/position.zig").Position;
const Range = @import("../../../common/core/range.zig").Range;
const hoverTypes = @import("hoverTypes.zig");
const ContentHoverController = @import("contentHoverController.zig").ContentHoverController;
const InlayHintsHover = @import("../../inlayHints/browser/inlayHintsHover.zig").InlayHintsHover;
const MarkdownHoverParticipant = @import("markdownHoverParticipant.zig").MarkdownHoverParticipant;
const MarkerHoverParticipant = @import("markerHoverParticipant.zig").MarkerHoverParticipant;

pub fn register(editor: *Editor) !void {
    try editor.registerEditorContribution(ContentHoverController, .before_first_interaction);
    try editor.registerEditorContribution(@import("glyphHoverController.zig").GlyphHoverController, .before_first_interaction);
}

pub const MountedHover = struct {
    editor: *Editor,
    view: *View,
    hover_sink: ModelDecorationSink,
    hover_participant: MarkdownHoverParticipant,
    marker_hover_participant: MarkerHoverParticipant,
    inlay_hover_participant: InlayHintsHover,
    unicode_hover_participant: @import("../../unicodeHighlighter/browser/unicodeHighlighter.zig").UnicodeHighlighterHoverParticipant = undefined,
    participants: [4]hoverTypes.IEditorHoverParticipant,
    hover: *ContentHoverController,
    theme_listener: ?usize = null,

    pub fn mount(hover: *ContentHoverController, editor: *Editor, view: *View) !void {
        if (hover.mounted) |mounted| {
            if (mounted.view == view and hover.model == editor.model and hover.isAttached()) {
                try mounted.updateServices();
                return;
            }
            mounted.destroy();
        }
        const allocator = editor.allocator;
        const self = try allocator.create(MountedHover);
        errdefer allocator.destroy(self);
        self.* = .{ .editor = editor, .view = view, .hover_sink = .{ .model = editor.model, .owner = 4 }, .hover_participant = undefined, .marker_hover_participant = undefined, .inlay_hover_participant = undefined, .participants = undefined, .hover = hover };
        self.hover_participant = MarkdownHoverParticipant.init(allocator, editor.model, &.{});
        errdefer self.hover_participant.deinit();
        self.marker_hover_participant = MarkerHoverParticipant.init(
            allocator,
            editor.model,
            editor.marker_decorations,
        );
        errdefer self.marker_hover_participant.deinit();
        self.inlay_hover_participant = InlayHintsHover.init(editor);
        errdefer self.inlay_hover_participant.deinit();
        self.unicode_hover_participant = .{ .editor = editor, .markdown = MarkdownHoverParticipant.init(allocator, editor.model, &.{}) };
        errdefer self.unicode_hover_participant.markdown.deinit();
        self.participants = .{
            self.marker_hover_participant.interface(),
            self.hover_participant.interface(),
            self.inlay_hover_participant.interface(),
            self.unicode_hover_participant.interface(),
        };

        const settings = hoverSettings(view);
        self.hover_participant.show_long_line_warning = settings.show_long_line_warning;
        try hover.bindModel(editor.model, &self.participants, settings, .{
            .context = self,
            .decoration_context = self.hover_sink.context(),
            .text_height = viewTextHeight,
            .visible_row_of = viewVisibleRowOf,
            .request_frame = viewRequestFrame,
            .focus_editor = viewFocusEditor,
            .set_hover_decoration = setHoverModelDecoration,
            .coordinates = .{
                .context = view,
                .model_column_at_view_line_start = viewModelColumnAtViewLineStart,
            },
        });
        errdefer hover.unbindModel();
        try self.updateServices();
        try view.addConfigurationListener(.{ .context = self, .notify = onConfigurationChanged });
        errdefer view.removeConfigurationListener(.{ .context = self, .notify = onConfigurationChanged });
        self.theme_listener = try editor.on_did_change_color_theme.listen(self, onTheme);
        errdefer editor.on_did_change_color_theme.unlisten(self.theme_listener.?);
        try onTheme(view.themeColors(), self);
        try view.addContentWidget(hover.widget().contentWidget());
        hover.mounted = self;
    }

    fn updateServices(self: *MountedHover) !void {
        const features = self.editor.language_features;
        self.hover_participant.registry = if (features) |service| &service.hover_provider else null;
        self.marker_hover_participant.marker_decorations = self.editor.marker_decorations;
        self.marker_hover_participant.code_actions = null;
        if (self.editor.window_queue) |window| {
            self.hover.attachWindow(window);
            if (features) |service| self.marker_hover_participant.code_actions = .{ .editor = self.editor, .registry = &service.code_action_provider, .window = window };
        }
        if (self.editor.contribution_services) |services| try services.invokeFunction(resolveServices, .{self});
    }

    fn resolveServices(accessor: accessor_mod.ServicesAccessor, self: *MountedHover) !void {
        const opener = accessor.get(@import("../../../../platform/opener/common/opener.zig").opener_service_id) catch null;
        self.marker_hover_participant.opener = if (opener) |service| service.* else null;
        self.hover_participant.opener = self.marker_hover_participant.opener;
        self.unicode_hover_participant.markdown.opener = self.hover_participant.opener;
        const menus = accessor.get(@import("../../../../platform/actions/common/menuService.zig").menu_service_id) catch null;
        const keys = accessor.get(@import("../../../../platform/contextkey/common/contextkey.zig").context_key_service_id) catch null;
        self.marker_hover_participant.menus = if (menus != null and keys != null) .{ .menus = menus.?, .parent_context = keys.?.getContext() } else null;
        const clipboard = accessor.get(@import("../../../../platform/clipboard/common/clipboardService.zig").clipboard_service_id) catch null;
        self.hover.setClipboard(if (clipboard) |service| service.* else null);
        const labels = accessor.get(labels_mod.command_labels_id) catch null;
        self.hover.setKeybindingResolver(if (labels) |service| service.context else null, if (labels) |service| service.lookup else null);
    }

    fn onTheme(theme: ?Theme, self: *MountedHover) !void {
        self.marker_hover_participant.setThemeColors(theme);
        self.hover.setTheme(theme_mod.hoverTheme(theme));
        self.hover.widget().copy_feedback.theme = theme_mod.copyButtonTheme(theme);
        const bg = if (theme) |colors| theme_mod.optionalColor(colors, "textCodeBlock.background") else null;
        self.hover_participant.setCodeBackground(bg);
        self.hover_participant.setTheme(theme);
        self.inlay_hover_participant.setCodeBackground(bg);
        self.inlay_hover_participant.setTheme(theme);
        self.unicode_hover_participant.markdown.setTheme(theme);
        self.unicode_hover_participant.markdown.setCodeBackground(bg);
    }

    fn onConfigurationChanged(context: *anyopaque, event: @import("../../../common/config/editorOptions.zig").ConfigurationChangedEvent) void {
        const self: *MountedHover = @ptrCast(@alignCast(context));
        if (event.hasChanged(.hover) or event.hasChanged(.multiCursorModifier)) {
            const settings = hoverSettings(self.view);
            self.hover_participant.show_long_line_warning = settings.show_long_line_warning;
            self.hover.updateSettings(settings);
        }
    }

    pub fn destroy(self: *MountedHover) void {
        self.hover.mounted = null;
        self.view.removeConfigurationListener(.{ .context = self, .notify = onConfigurationChanged });
        if (self.theme_listener) |id| self.editor.on_did_change_color_theme.unlisten(id);
        const widget = self.hover.widget().contentWidget();
        self.view.removeContentWidget(widget.get_id(widget.context)) catch {};
        self.hover.unbindModel();
        self.marker_hover_participant.deinit();
        self.unicode_hover_participant.markdown.deinit();
        self.inlay_hover_participant.deinit();
        self.hover_participant.deinit();
        self.editor.allocator.destroy(self);
    }
};

pub fn hoverSettings(view: *View) @import("contentHoverController.zig").HoverSettings {
    const options = &view.terminal_view_host.options;
    const hover = options.get(.hover);
    return .{
        .enabled = hover.enabled,
        .sticky = hover.sticky,
        .delay = @intCast(hover.delay),
        .hiding_delay = @intCast(hover.hiding_delay),
        .multi_cursor_modifier = switch (options.get(.multiCursorModifier)) {
            .alt_key => .alt,
            .ctrl_key => .ctrl,
            .meta_key => .meta,
        },
        .above = hover.above,
        .show_long_line_warning = hover.show_long_line_warning,
    };
}

fn viewTextHeight(context: *anyopaque) usize {
    const self: *MountedHover = @ptrCast(@alignCast(context));
    return self.view.editor.textHeight();
}

fn viewVisibleRowOf(context: *anyopaque, position: Position) ?usize {
    const self: *MountedHover = @ptrCast(@alignCast(context));
    return self.view.visibleRowOf(position);
}

fn viewRequestFrame(context: *anyopaque) void {
    const self: *MountedHover = @ptrCast(@alignCast(context));
    if (self.hover.mounted != null) self.view.layoutContentWidget(self.hover.widget().contentWidget());
}

fn viewFocusEditor(context: *anyopaque) void {
    const self: *MountedHover = @ptrCast(@alignCast(context));
    self.view.focusEditor();
}

fn setHoverModelDecoration(context: *anyopaque, range: ?Range) void {
    if (range) |value| {
        const decorations = [_]editorBrowser.Decoration{
            .{ .range = value, .kind = .hover_highlight },
        };
        ModelDecorationSink.set(context, &decorations);
    } else {
        ModelDecorationSink.set(context, &.{});
    }
}

fn viewModelColumnAtViewLineStart(context: *anyopaque, position: Position) usize {
    const view: *View = @ptrCast(@alignCast(context));
    const view_position = view.editor.viewPositionOfModelPosition(position);
    const data = view.editor.viewLineData(view_position.lineNumber) catch return 1;
    return view.editor.modelColumnOfViewPosition(view_position.lineNumber, data.minColumn);
}
