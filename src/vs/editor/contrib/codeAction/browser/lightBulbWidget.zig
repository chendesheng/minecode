// Port of `src/vs/editor/contrib/codeAction/browser/lightBulbWidget.ts`.
// The content widget uses one terminal cell; the gutter fallback uses the
// shared glyph-margin widget view part (the native clickable equivalent of
// upstream's decorated glyph lane). Pixel/font geometry is rounded to cells.
const std = @import("std");
const ui = @import("ui");
const codicons = @import("../../../../base/common/codicons.zig");
const icon_presentation = @import("../../../../platform/theme/common/iconPresentation.zig");
const browser = @import("../../../browser/editorBrowser.zig");
const Editor = @import("../../../browser/widget/codeEditor/codeEditorWidgetTerminal.zig").Editor;
const ViewBinding = @import("../../../browser/widget/codeEditor/terminalEditorView.zig").ViewBinding;
const Emitter = @import("../../../../base/common/event.zig").Emitter;
const View = @import("../../../browser/widget/codeEditor/terminalEditorView.zig").IEditorView;
const Position = @import("../../../common/core/position.zig").Position;
const Range = @import("../../../common/core/range.zig").Range;
const TextModel = @import("../../../common/model/textModel.zig").TextModel;
const css = @import("lightBulbWidget_css.zig");
const editor_theme = @import("../../../common/editorTheme.zig");
const codeAction = @import("codeAction.zig");
const model = @import("codeActionModel.zig");
const Anchor = @import("../../../../platform/contextview/browser/contextMenuService.zig").Anchor;
const observableModule = @import("../../../../base/common/observableInternal/observables/observableValue.zig");

pub const LightBulbInfo = struct { icon: icon_presentation.Icon, auto_run: bool, preferred: bool, ai: bool, all_ai: bool };
pub fn computeLightBulbInfo(actions: *const codeAction.ManagedCodeActionSet) ?LightBulbInfo {
    if (actions.valid_actions.len == 0) return null;
    const ai = actions.hasAIFix();
    const all_ai = actions.allAIFixes();
    const icon = if (all_ai)
        icon_presentation.codicon(codicons.Codicon.sparkle, "✦")
    else if (actions.hasAutoFix())
        (if (ai) icon_presentation.codicon(codicons.Codicon.sparkle, "✧") else icon_presentation.codicon(codicons.Codicon.lightbulbAutofix, "◆"))
    else if (ai)
        icon_presentation.codicon(codicons.Codicon.sparkle, "✧")
    else
        icon_presentation.codicon(codicons.Codicon.lightbulb, "◉");
    return .{ .icon = icon, .auto_run = all_ai and actions.valid_actions.len == 1, .preferred = actions.hasAutoFix(), .ai = ai, .all_ai = all_ai };
}

pub const LightBulbWidget = struct {
    pub const ID = "editor.contrib.lightbulbWidget";
    const widget_id = "LightBulbWidget";
    editor: *Editor,
    view: ?*View = null,
    view_listener: ?usize = null,
    on_click: Emitter(Anchor),
    position: ?Position = null,
    gutter_position: ?Position = null,
    info_observable: *observableModule.ObservableValue(?LightBulbInfo, void),
    /// Owned accessible label/tooltip: "Run: X" for an auto-run fix, a
    /// preferred-fix hint, or "Show Code Actions" (keybinding labels are not
    /// available at this terminal layer).
    title: ?[]u8 = null,
    only_with_empty_selection: bool = false,

    pub fn create(editor: *Editor) !*LightBulbWidget {
        const self = try editor.allocator.create(LightBulbWidget);
        errdefer editor.allocator.destroy(self);
        self.* = .{
            .editor = editor,
            .on_click = .init(editor.allocator),
            .info_observable = try observableModule.observableValue(?LightBulbInfo, void, editor.allocator, "LightBulbWidget.info", null, null),
        };
        errdefer self.info_observable.destroy();
        const binding = try ViewBinding.ensure(editor);
        self.view_listener = try binding.changed.listen(self, onView);
        errdefer binding.changed.unlisten(self.view_listener.?);
        try onView(binding.view, self);
        return self;
    }

    pub fn lightBulbInfo(self: *const LightBulbWidget) ?LightBulbInfo {
        return self.info_observable.get();
    }

    pub fn lightBulbInfoObservable(self: *LightBulbWidget) @import("../../../../base/common/observableInternal/base.zig").Observable(?LightBulbInfo) {
        return self.info_observable.observable();
    }

    fn onView(view: ?*View, self: *LightBulbWidget) !void {
        if (self.view == view) return;
        self.hide();
        if (self.view) |old| old.removeContentWidget(widget_id) catch {};
        self.view = null;
        if (view) |next| try next.addContentWidget(self.contentWidget());
        self.view = view;
    }

    pub fn dispose(self: *LightBulbWidget) void {
        if (self.view_listener) |listener| if (ViewBinding.get(self.editor)) |binding| binding.changed.unlisten(listener);
        self.hide();
        if (self.view) |view| view.removeContentWidget(widget_id) catch {};
        self.on_click.deinit();
        self.info_observable.destroy();
        self.editor.allocator.destroy(self);
    }

    pub fn hide(self: *LightBulbWidget) void {
        if (self.gutter_position != null) self.view.?.terminal_view_host.removeGlyphMarginWidget(widget_id);
        const changed = self.position != null or self.gutter_position != null;
        self.position = null;
        self.gutter_position = null;
        self.info_observable.set(null, null, null);
        if (self.title) |title| self.editor.allocator.free(title);
        self.title = null;
        if (changed) self.view.?.layoutContentWidget(self.contentWidget());
    }

    fn emptyOrIndented(text_model: *TextModel, line: usize) bool {
        const contents = text_model.getLineContent(line) catch return false;
        defer contents.deinit();
        return contents.items.len <= 1 or std.ascii.isWhitespace(contents.items[0]);
    }

    fn hasGlyphDecoration(text_model: *TextModel, line: usize) bool {
        const decorations = text_model.getLineDecorations(line, 0, false) catch return false;
        defer text_model.getAllocator().free(decorations);
        for (decorations) |decoration| {
            if (decoration.options.glyphMarginClassName) |class_name| {
                if (std.mem.indexOf(u8, class_name, "codicon-gutter-lightbulb") == null) return true;
            }
        }
        return false;
    }

    pub fn update(self: *LightBulbWidget, actions: *const codeAction.ManagedCodeActionSet, at: Position, enabled: model.LightbulbMode, quick_fix_keybinding: []const u8) void {
        self.hide();
        const info = computeLightBulbInfo(actions) orelse return;
        if (self.view == null or enabled == .off or !self.view.?.isFocused() or !self.view.?.hasEditorFocus()) return;
        if (self.only_with_empty_selection and !self.editor.modelSelection().isEmpty()) return;
        const editor = self.editor;
        const text_model = editor.getModel() orelse return;
        const line = text_model.getLineContent(at.lineNumber) catch return;
        defer line.deinit();
        var indent: usize = 0;
        for (line.items) |c| {
            if (c == ' ') indent += 1 else if (c == '\t') indent += editor.tabSize() - indent % editor.tabSize() else break;
        }
        var effective = at.lineNumber;
        var column: usize = 1;
        var gutter = false;
        if (indent < 3) {
            const line_count = text_model.getLineCount();
            const last = at.lineNumber == line_count;
            const current_empty = emptyOrIndented(text_model, at.lineNumber);
            const previous = at.lineNumber > 1 and emptyOrIndented(text_model, at.lineNumber - 1);
            const next = !last and emptyOrIndented(text_model, at.lineNumber + 1);
            const has_decoration = hasGlyphDecoration(text_model, at.lineNumber);
            if (at.lineNumber > 1 and editor.isModelLineVisible(at.lineNumber - 1)) {
                if (!next and !previous and !has_decoration) {
                    gutter = editor.gutterGlyphWidth() > 0;
                    if (!gutter) return;
                } else if (previous or last) {
                    effective -= 1;
                } else if (next or (!next and !previous and current_empty)) {
                    effective += 1;
                }
            } else if (at.lineNumber == 1 and (last or (!next and !current_empty))) {
                gutter = !has_decoration and editor.gutterGlyphWidth() > 0;
                if (!gutter and !has_decoration) return;
            } else if (!last and editor.isModelLineVisible(at.lineNumber + 1)) {
                effective += 1;
            } else if (at.column <= 2) return;
            const contents = text_model.getLineContent(effective) catch return;
            defer contents.deinit();
            if (contents.items.len > 0 and !std.ascii.isWhitespace(contents.items[0]) and std.mem.trim(u8, contents.items[1..], " \t\r\n").len == 0) column = 2;
        }
        self.info_observable.set(info, null, null);
        const next_title = if (info.auto_run and actions.valid_actions.len > 0)
            std.fmt.allocPrint(self.editor.allocator, "Run: {s}", .{actions.valid_actions[0].action.title}) catch null
        else if (info.preferred and quick_fix_keybinding.len > 0)
            std.fmt.allocPrint(self.editor.allocator, "Show Code Actions. Preferred Quick Fix Available ({s})", .{quick_fix_keybinding}) catch null
        else if (info.preferred)
            self.editor.allocator.dupe(u8, "Show Code Actions. Preferred Quick Fix Available") catch null
        else if (quick_fix_keybinding.len > 0)
            std.fmt.allocPrint(self.editor.allocator, "Show Code Actions ({s})", .{quick_fix_keybinding}) catch null
        else
            self.editor.allocator.dupe(u8, "Show Code Actions") catch null;
        if (self.title) |old| self.editor.allocator.free(old);
        self.title = next_title;
        if (gutter) {
            self.gutter_position = Position.init(effective, 1);
            self.view.?.terminal_view_host.addGlyphMarginWidget(self.gutterWidget()) catch {
                self.gutter_position = null;
                self.info_observable.set(null, null, null);
                return;
            };
        } else self.position = Position.init(effective, column);
        self.view.?.layoutContentWidget(self.contentWidget());
    }

    fn id(_: *anyopaque) []const u8 {
        return widget_id;
    }
    fn positionOf(context: *anyopaque) ?browser.IContentWidgetPosition {
        const self: *LightBulbWidget = @ptrCast(@alignCast(context));
        return if (self.position) |position| .{ .position = position, .preference = &.{.exact} } else null;
    }
    fn width(_: *anyopaque, _: usize) usize {
        return 1;
    }
    fn height(_: *anyopaque) usize {
        return 1;
    }
    fn focusNode(_: *anyopaque) ?*ui.Node {
        return null;
    }
    fn focused(_: *anyopaque) bool {
        return false;
    }
    fn contentWidget(self: *LightBulbWidget) browser.IContentWidget {
        return .{ .context = self, .get_id = id, .get_position = positionOf, .width = width, .height = height, .build = build, .focus_node = focusNode, .is_focused = focused };
    }
    fn color(self: *LightBulbWidget) ui.Color {
        const theme = self.view.?.themeColors();
        const info = self.lightBulbInfo().?;
        const normal = editor_theme.resolveColor(theme, "editorLightBulb.foreground", .{ 235, 200, 62 });
        if (info.all_ai) return editor_theme.resolveColorOr(theme, "editorLightBulbAi.foreground", editor_theme.resolveColorOr(theme, "icon.foreground", editor_theme.resolveForeground(theme)));
        if (info.preferred) return editor_theme.resolveColorOr(theme, "editorLightBulbAutoFix.foreground", normal);
        return normal;
    }
    fn iconText(self: *const LightBulbWidget, value: icon_presentation.Icon) []const u8 {
        return if (self.view.?.themeColors()) |palette| palette.icon(value) else value.fallback;
    }

    fn build(context: *anyopaque, doc: *ui.Document) !*ui.Node {
        const self: *LightBulbWidget = @ptrCast(@alignCast(context));
        const root = try doc.createElement(.div);
        try root.addClass(css.Class.light_bulb_widget);
        try root.addClass(if (self.lightBulbInfo().?.all_ai) css.Class.codicon_sparkle_filled else if (self.lightBulbInfo().?.preferred) css.Class.codicon_lightbulb_autofix else css.Class.codicon_light_bulb);
        try root.setAttribute("role", "listbox");
        try root.setAttribute("aria-label", self.title orelse "Show Code Actions");
        _ = try root.appendChild(try doc.createText(self.iconText(self.lightBulbInfo().?.icon)));
        try root.addEventListener(.{ .context = self, .mouse_down = onDown, .click = onClick });
        return root;
    }
    fn onDown(_: ?*anyopaque, event: *ui.MouseEvent) void {
        event.preventDefault();
        event.stopPropagation();
    }
    fn onClick(context: ?*anyopaque, event: *ui.MouseEvent) void {
        const self: *LightBulbWidget = @ptrCast(@alignCast(context orelse return));
        self.on_click.fire(.{ .x = event.x, .y = event.y + 1 }) catch {};
        event.preventDefault();
        event.stopPropagation();
    }
    fn gutterWidget(self: *LightBulbWidget) browser.IGlyphMarginWidget {
        return .{ .context = self, .get_id = id, .get_position = gutterPosition, .get_presentation = gutterPresentation, .handle_mouse = gutterMouse };
    }
    fn gutterPosition(context: *anyopaque) browser.IGlyphMarginWidgetPosition {
        const self: *LightBulbWidget = @ptrCast(@alignCast(context));
        const position = self.gutter_position.?;
        return .{ .lane = .Left, .range = Range.init(position.lineNumber, 1, position.lineNumber, 1), .zIndex = 0 };
    }
    fn gutterPresentation(context: *anyopaque) browser.IGlyphMarginWidget.Presentation {
        const self: *LightBulbWidget = @ptrCast(@alignCast(context));
        const text = self.iconText(self.lightBulbInfo().?.icon);
        return .{ .codepoint = std.unicode.utf8Decode(text) catch '◉', .color = self.color(), .class_name = "codicon-gutter-lightbulb", .tooltip = self.title orelse "Show Code Actions" };
    }
    fn gutterMouse(context: *anyopaque, event: *ui.MouseEvent) !bool {
        const self: *LightBulbWidget = @ptrCast(@alignCast(context));
        if (event.kind == .down) {
            const mount = self.view.?.surfaceContext();
            try self.on_click.fire(.{ .x = mount.x + event.x, .y = mount.y + event.y + 1, .opening_press = true });
            return true;
        }
        return false;
    }
};
