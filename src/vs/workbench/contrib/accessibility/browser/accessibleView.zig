// Port of the AccessibleView/AccessibleViewService used by
// `src/vs/workbench/contrib/accessibility/browser/accessibleView.ts`.
// The terminal mounts the caption and a read-only editor in a viewport
// overlay. Its DOM key listener handles the toolbar, copy and Escape.
// Resolved shortcuts bubble to the window. The editor owns wrapped rows,
// caret and selection. There is no native browser accessibility tree.
const Editor = @import("../../../../editor/browser/widget/codeEditor/codeEditorWidgetTerminal.zig").Editor;
const std = @import("std");
const ui = @import("ui");
const api = @import("../../../../platform/accessibility/browser/accessibleView.zig");
const context_view = @import("../../../../platform/contextview/browser/contextView.zig");
const registry_mod = @import("../../../../platform/accessibility/browser/accessibleViewRegistry.zig");
const instantiation = @import("../../../../platform/instantiation/common/instantiation.zig");
const config = @import("../../../../platform/configuration/common/configuration.zig");
const contextkey = @import("../../../../platform/contextkey/common/contextkey.zig");
const editor_service = @import("../../../services/editor/common/editorService.zig");
const EditorInput = @import("../../../common/editor/editorInput.zig").EditorInput;
const editor_mod = @import("../../../../editor/browser/widget/codeEditor/codeEditorWidgetTerminal.zig");
const terminal_input = @import("../../../../editor/browser/widget/codeEditor/codeEditorWidgetTerminalInput.zig");
const views = @import("../../../../editor/browser/widget/codeEditor/terminalEditorView.zig");
const Range = @import("../../../../editor/common/core/range.zig").Range;
const Clipboard = @import("../../../../platform/clipboard/common/clipboardService.zig").IClipboardService;
const theme_mod = @import("../../../browser/themeColors.zig");
const resolver = @import("accessibleViewKeybindingResolver.zig");

pub const AccessibleView = struct {
    allocator: std.mem.Allocator,
    provider: api.AccessibleContentProvider,
    editor: *editor_mod.Editor,
    view: *views.IEditorView,
    bounds: ui.Rect = .{},
    focused_action: ?usize = null,
    showing_custom_help: bool = false,
    layer: ?*ui.Node = null,
    container: ?*ui.Node = null,
    caption: ?*ui.Node = null,
    editor_container: ?*ui.Node = null,
    editor_paint: ?ui.Window.BeforePaintRegistration = null,

    fn create(allocator: std.mem.Allocator, io: std.Io, factory: views.EditorViewFactory, provider: api.AccessibleContentProvider, content: []const u8, theme: ?*const theme_mod.ThemeColors, window: ?*@import("../../../../base/common/windowDispatch.zig").Queue) !AccessibleView {
        const path = try std.fmt.allocPrint(allocator, "accessible-view-{s}", .{api.providerIdString(provider.id)});
        defer allocator.free(path);
        const document = try editor_mod.EditorDocument.createFromText(allocator, io, path, content, std.Uri{ .scheme = "accessible-view", .path = .{ .raw = path } });
        defer document.release();
        if (provider.language) |language| try document.setLanguage(language);
        const editor = try Editor.createViewFromDocument(document, 80, 20, .{ .window = window });
        errdefer {
            editor.deinit();
            allocator.destroy(editor);
        }
        editor.setReadOnly(true);
        editor.setStatusRow(false);
        editor.disableFolding();
        editor.setGutterOptions(false, 1, false);
        editor.setGlyphMarginWidth(0);
        editor.setLineDecorationsWidth(0);
        editor.setWordWrapOverride(.on);
        const view = try factory(allocator, editor);
        errdefer view.deinit();
        try view.setStatusBarVisible(false);
        view.applySubEditorOptionOverrides(false, false, false);
        try view.applyLineNumbersOverride(.Off);
        try view.setAriaLabel(if (provider.kind == .Help) "Accessibility Help" else "Accessible View");
        view.setThemeColors(if (theme) |value| value.interface() else null);
        view.focusEditor();
        return .{ .allocator = allocator, .provider = provider, .editor = editor, .view = view };
    }

    fn deinit(self: *AccessibleView) void {
        if (self.editor_paint) |registration| self.container.?.ownerDocument().defaultView().?.removeBeforePaint(registration);
        self.view.deinit();
        if (self.layer) |node| {
            node.remove();
            node.release();
        }
        self.editor.deinit();
        self.allocator.destroy(self.editor);
        self.provider.deinit();
    }

    fn title(self: *const AccessibleView) []const u8 {
        return if (self.provider.kind == .Help) "Accessibility Help" else "Accessible View";
    }

    fn actionCount(self: *const AccessibleView) usize {
        if (self.provider.kind != .View) return 0;
        return if (self.provider.live) |live| live.action_count else 0;
    }

    fn actionAt(self: *const AccessibleView, index: usize) ?api.ProviderAction {
        if (index >= self.actionCount()) return null;
        const live = self.provider.live.?;
        return (live.get_action orelse return null)(live.context, index);
    }

    fn actionColumn(self: *const AccessibleView, index: usize) usize {
        return self.bounds.w.snap() -| (2 + 4 * (self.actionCount() - index));
    }

    fn runAction(self: *AccessibleView, index: usize) void {
        const action = self.actionAt(index) orelse return;
        if (!action.enabled) return;
        const live = self.provider.live.?;
        if (live.run_action) |run| run(live.context, index);
    }

    fn moveActionFocus(self: *AccessibleView, reverse: bool) void {
        const count = self.actionCount();
        if (count == 0) return;
        var index: isize = if (self.focused_action) |current| @intCast(current) else if (reverse) @as(isize, @intCast(count)) else -1;
        const step: isize = if (reverse) -1 else 1;
        index += step;
        while (index >= 0 and index < count) : (index += step) {
            if (self.actionAt(@intCast(index))) |action| if (action.enabled) {
                self.focused_action = @intCast(index);
                if (self.caption) |caption| _ = caption.focus();
                return;
            };
        }
        self.focusContent();
    }

    fn focusContent(self: *AccessibleView) void {
        self.focused_action = null;
        self.view.focusEditor();
    }

    fn mount(self: *AccessibleView, parent: *ui.Node) !void {
        if (self.container != null) return;
        const doc = parent.ownerDocument();
        const layer = try doc.createElement(.div);
        errdefer layer.remove();
        try layer.setStyle(.{ .position = .absolute, .left = .{ .cells = 0 }, .top = .{ .cells = 0 }, .width = .{ .percent = 100 }, .height = .{ .percent = 100 } });
        layer.setPointerEvents(true);
        const container = try doc.createElement(.div);
        _ = try layer.appendChild(container);
        const caption = try doc.createElement(.div);
        _ = try container.appendChild(caption);
        caption.setFocusable(true);
        try caption.setTabIndex(-1);
        try caption.setStyle(.{ .position = .absolute, .width = .{ .percent = 100 }, .height = .{ .cells = 1 } });
        const editor = try doc.createElement(.div);
        _ = try container.appendChild(editor);
        try editor.setStyle(.{ .position = .absolute, .top = .{ .cells = 1 }, .width = .{ .percent = 100 } });
        _ = try parent.appendChild(layer);
        self.layer = layer.retain();
        self.container = container;
        self.caption = caption;
        self.editor_container = editor;
    }

    fn layout(self: *AccessibleView, parent: *ui.Node, theme: ?*const theme_mod.ThemeColors) !void {
        if (parent.ownerDocument().cols < 3 or parent.ownerDocument().rows < 4) return;
        const width = @min(@as(usize, 80), parent.ownerDocument().cols - 2);
        const height = @min(@as(usize, 20), parent.ownerDocument().rows - 3);
        const x = (parent.ownerDocument().cols - width) / 2;
        const y: usize = 1;
        self.bounds = ui.Rect.fromFloats(@floatFromInt(x), @floatFromInt(y), @floatFromInt(width), @floatFromInt(height));
        if (self.editor.screen_width != width or self.editor.screen_height != height - 1) self.editor.setViewport(width, height - 1);
        const bg = if (theme) |colors| colors.color("editorWidget.background", .{ 37, 37, 38 }) else ui.Color{ .r = 37, .g = 37, .b = 38 };
        const container = self.container.?;
        try container.setStyle(.{
            .position = .absolute,
            .top = .{ .cells = @floatFromInt(y) },
            .left = .{ .cells = @floatFromInt(x) },
            .width = .{ .cells = @floatFromInt(width) },
            .height = .{ .cells = @floatFromInt(height) },
            .background = bg,
            .overflow = .hidden,
        });
        try self.updateToolbar(theme);
        try self.view.mountInto(self.editor_container.?, x, y + 1, 0);
    }

    fn updateToolbar(self: *AccessibleView, theme: ?*const theme_mod.ThemeColors) !void {
        const caption = self.caption orelse return;
        if (self.bounds.w.snap() == 0) return;
        const fg = if (theme) |colors| colors.color("editorWidget.foreground", .{ 204, 204, 204 }) else ui.Color{ .r = 204, .g = 204, .b = 204 };
        caption.clearChildren();
        try self.buildCaptionDom(caption, self.bounds.w.snap(), fg);
    }

    /// Builds the upstream caption row: the title, the close button and the
    /// provider actions. Positions come from the owner's existing action
    /// columns; the row is presentation only.
    fn buildCaptionDom(self: *AccessibleView, root: *ui.Node, width: usize, fg: ui.Color) !void {
        const doc = root.ownerDocument();
        const caption = self.title();
        const caption_width = width -| 2;
        try appendTextSpan(doc, root, 1, 0, caption_width, caption[0..@min(caption.len, caption_width)], fg, .{ .bold = true });
        try appendTextSpan(doc, root, width -| 1, 0, 1, "×", fg, .{ .bold = true, .pointer = .pointer });
        for (0..self.actionCount()) |index| {
            const action = self.actionAt(index) orelse continue;
            const column = self.actionColumn(index);
            if (column <= caption.len or column + 2 >= width - 1) continue;
            const glyphs = [_]u8{ '[', action.icon, ']' };
            try appendTextSpan(doc, root, column, 0, 3, &glyphs, fg, .{
                .bold = true,
                .dim = !action.enabled,
                .reverse = self.focused_action == index,
                .pointer = if (action.enabled) .pointer else .default,
            });
        }
    }
};

const SpanStyle = struct {
    bold: bool = false,
    dim: bool = false,
    reverse: bool = false,
    pointer: ui.Pointer = .default,
};

/// Appends one absolutely positioned caption/action span. Text nodes cannot be
/// positioned themselves, so the span carries the absolute row cell and the
/// text child carries the paint style.
fn appendTextSpan(doc: *ui.Document, parent: *ui.Node, left: usize, top: usize, width: usize, value: []const u8, fg: ui.Color, options: SpanStyle) !void {
    if (width == 0) return;
    const span = try doc.createElement(.span);
    try span.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = @floatFromInt(left) },
        .top = .{ .cells = @floatFromInt(top) },
        .width = .{ .cells = @floatFromInt(width) },
        .height = .{ .cells = 1 },
        .white_space = .nowrap,
        .overflow = .hidden,
        .pointer = options.pointer,
    });
    const text = try doc.createText(value);
    try text.setStyle(.{ .color = fg, .bold = options.bold, .dim = options.dim, .reverse = options.reverse });
    _ = try span.appendChild(text);
    _ = try parent.appendChild(span);
}

pub const AccessibleViewService = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    factory: views.EditorViewFactory,
    host: Host,
    registry: registry_mod.AccessibleViewRegistry,
    current: ?AccessibleView = null,
    theme: ?*const theme_mod.ThemeColors = null,
    configuration: ?config.IConfigurationService = null,
    editors: ?editor_service.IEditorService = null,
    clipboard: ?Clipboard = null,
    context: ?contextkey.IContextKeyService = null,
    help_shown: ?contextkey.IContextKey = null,
    view_shown: ?contextkey.IContextKey = null,
    verbosity: ?contextkey.IContextKey = null,
    provider_id: ?contextkey.IContextKey = null,
    config_listener: ?usize = null,
    editor_listener: ?usize = null,
    context_view_service: ?context_view.IContextViewService = null,

    pub const Host = struct {
        context: *anyopaque,
        request_frame: *const fn (*anyopaque) void,
        window: ?*@import("../../../../base/common/windowDispatch.zig").Queue = null,
        visibility_changed: *const fn (*anyopaque) void,
        resolve_key: *const fn (*anyopaque, ui.KeyEvent) ?@import("../../../../platform/keybinding/common/keybindingResolver.zig").ResultKind,
        lookup_keybinding: *const fn (*anyopaque, std.mem.Allocator, []const u8) anyerror!?[]const u8,
    };

    pub fn init(allocator: std.mem.Allocator, io: std.Io, factory: views.EditorViewFactory, host: Host) AccessibleViewService {
        return .{ .allocator = allocator, .io = io, .factory = factory, .host = host, .registry = .init(allocator) };
    }

    pub fn bindServices(self: *AccessibleViewService, configuration: config.IConfigurationService, editors: editor_service.IEditorService, clipboard: Clipboard) !void {
        self.configuration = configuration;
        self.editors = editors;
        self.clipboard = clipboard;
        if (configuration.on_did_change_configuration) |event| self.config_listener = try event.listen(self, onConfigurationChanged);
        self.editor_listener = try editors.on_did_active_editor_change.listen(self, onActiveEditorChanged);
    }

    pub fn bindContextKeys(self: *AccessibleViewService, context: contextkey.IContextKeyService) !void {
        const help = try context.createKey("accessibilityHelpIsShown", .{ .boolean = false });
        errdefer help.dispose();
        const view = try context.createKey("accessibleViewIsShown", .{ .boolean = false });
        errdefer view.dispose();
        const verbosity = try context.createKey("accessibleViewVerbosityEnabled", .{ .boolean = false });
        errdefer verbosity.dispose();
        const provider = try context.createKey("accessibleViewCurrentProviderId", null);
        self.context = context;
        self.help_shown = help;
        self.view_shown = view;
        self.verbosity = verbosity;
        self.provider_id = provider;
    }

    fn renderContext(context: *anyopaque, parent: *ui.Node) !void {
        const self: *AccessibleViewService = @ptrCast(@alignCast(context));
        const view = if (self.current) |*value| value else return;
        try view.mount(parent);
        const container = view.container.?;
        try view.layer.?.addEventListener(.{
            .context = self,
            .mouse_down = onMouse,
            .mouse_move = onMouse,
            .mouse_up = onMouse,
        });
        try container.addEventListener(.{ .context = self, .key_down = onKeyDown });
        container.setFocusable(true);
        try container.setTabIndex(-1);
        _ = container.focus();
        try view.layout(parent, self.theme);
        // Only the embedded editor participates in subsequent frame flushes.
        // The caption follows layout, theme, actions and provider changes.
        const win = parent.ownerDocument().defaultView() orelse return;
        view.editor_paint = try win.addBeforePaint(.{ .context = view.view, .run = paintEditor, .order = 86 });
    }

    fn paintEditor(context: *anyopaque) !void {
        const view: *views.IEditorView = @ptrCast(@alignCast(context));
        if (view.isMounted()) try view.paint();
    }

    fn layoutContext(context: *anyopaque, parent: *ui.Node) !void {
        const self: *AccessibleViewService = @ptrCast(@alignCast(context));
        if (self.current) |*view| try view.layout(parent, self.theme);
    }

    fn onHide(context: *anyopaque) void {
        const self: *AccessibleViewService = @ptrCast(@alignCast(context));
        self.context_view_service = null;
        self.close(false);
    }

    pub fn deinit(self: *AccessibleViewService) void {
        self.close(false);
        if (self.config_listener) |id| self.configuration.?.on_did_change_configuration.?.unlisten(id);
        if (self.editor_listener) |id| self.editors.?.on_did_active_editor_change.unlisten(id);
        for ([_]?contextkey.IContextKey{ self.help_shown, self.view_shown, self.verbosity, self.provider_id }) |key| if (key) |value| value.dispose();
        self.registry.deinit();
    }

    pub fn interface(self: *AccessibleViewService) api.IAccessibleViewService {
        return .{ .context = self, .open_fn = open, .disable_hint_fn = disableHint, .lookup_keybinding_fn = lookupKeybinding };
    }

    fn lookupKeybinding(context: *anyopaque, allocator: std.mem.Allocator, id: []const u8) !?[]const u8 {
        const self: *AccessibleViewService = @ptrCast(@alignCast(context));
        return self.host.lookup_keybinding(self.host.context, allocator, id);
    }

    fn open(context: *anyopaque, accessor: instantiation.ServicesAccessor, kind: api.AccessibleViewType) !void {
        const self: *AccessibleViewService = @ptrCast(@alignCast(context));
        if (kind == .Help) if (self.current) |*current| {
            if (current.provider.kind == .View and current.provider.live != null and current.provider.live.?.custom_help) {
                current.provider.kind = .Help;
                current.showing_custom_help = true;
                current.focusContent();
                try self.refreshContent();
                return;
            }
        };
        const keys = self.context orelse return;
        var provider = (try self.registry.getProvider(kind, keys.getContext(), accessor)) orelse return;
        var provider_owned = true;
        errdefer if (provider_owned) provider.deinit();
        const content = try self.resolveContent(provider);
        defer self.allocator.free(content);
        const view = try AccessibleView.create(self.allocator, self.io, self.factory, provider, content, self.theme, self.host.window);
        self.close(false);
        self.current = view;
        provider_owned = false;
        errdefer self.close(false);
        if (provider.live) |live| try live.connect(live.context, .{ .context = self, .changed = onLiveContentChanged });
        self.updateContextKeys();
        self.host.visibility_changed(self.host.context);
        const service = (try accessor.get(context_view.context_view_service_id)).*;
        self.context_view_service = service;
        try service.showContextView(.{ .context = self, .render = renderContext, .layout = layoutContext, .on_hide = onHide });
        self.host.request_frame(self.host.context);
    }

    fn resolveContent(self: *AccessibleViewService, provider: api.AccessibleContentProvider) ![]u8 {
        const enabled = self.verbosityEnabled(provider);
        var content: std.ArrayList(u8) = .empty;
        defer content.deinit(self.allocator);
        if (provider.live) |live| {
            const value = try live.provide_content(live.context, self.allocator, provider.kind);
            defer self.allocator.free(value);
            try content.appendSlice(self.allocator, value);
        } else try content.appendSlice(self.allocator, provider.content);
        if (provider.kind == .Help and enabled) try content.appendSlice(self.allocator, "\nDisable accessibility verbosity for this feature<keybinding:editor.action.accessibleViewDisableHint>.\nExit this dialog (Escape).");
        return resolver.resolveContent(self.allocator, content.items, .{ .context = self.host.context, .get = self.host.lookup_keybinding });
    }

    fn verbosityEnabled(self: *AccessibleViewService, provider: api.AccessibleContentProvider) bool {
        return if (self.configuration) |configuration| configuration.getBool(provider.verbosity_setting_key, false) else false;
    }

    fn updateContextKeys(self: *AccessibleViewService) void {
        if (self.help_shown) |key| key.set(.{ .boolean = if (self.current) |view| view.provider.kind == .Help else false });
        if (self.view_shown) |key| key.set(.{ .boolean = if (self.current) |view| view.provider.kind == .View else false });
        if (self.verbosity) |key| key.set(.{ .boolean = if (self.current) |view| self.verbosityEnabled(view.provider) else false });
        if (self.provider_id) |key| if (self.current) |view| {
            key.set(.{ .string = api.providerIdString(view.provider.id) });
        } else key.reset();
    }

    fn onConfigurationChanged(change: config.Change, self: *AccessibleViewService) !void {
        const view = if (self.current) |*value| value else return;
        if (!config.affectsConfiguration(change, view.provider.verbosity_setting_key)) return;
        try self.refreshContent();
    }

    fn onLiveContentChanged(context: *anyopaque, available: bool) void {
        const self: *AccessibleViewService = @ptrCast(@alignCast(context));
        if (!available) {
            self.close(false);
            return;
        }
        self.refreshContent() catch {};
    }

    fn refreshContent(self: *AccessibleViewService) !void {
        const view = if (self.current) |*value| value else return;
        const content = try self.resolveContent(view.provider);
        defer self.allocator.free(content);
        try view.editor.replaceGeneratedContents(content, false);
        if (view.focused_action) |index| if (view.actionAt(index)) |action| {
            if (!action.enabled) view.focusContent();
        };
        try view.updateToolbar(self.theme);
        self.updateContextKeys();
        self.host.request_frame(self.host.context);
    }
    fn onActiveEditorChanged(_: ?*EditorInput, self: *AccessibleViewService) !void {
        self.close(false);
    }
    fn disableHint(context: *anyopaque) !void {
        const self: *AccessibleViewService = @ptrCast(@alignCast(context));
        const view = self.current orelse return;
        const configuration = self.configuration orelse return;
        try configuration.requestUpdateValue(view.provider.verbosity_setting_key, .{ .bool = false }, .USER);
    }

    pub fn close(self: *AccessibleViewService, restore_focus: bool) void {
        if (restore_focus) if (self.current) |*view| {
            if (view.showing_custom_help) {
                view.showing_custom_help = false;
                view.provider.kind = .View;
                self.refreshContent() catch {};
                return;
            }
        };
        var view = self.current orelse return;
        self.current = null;
        if (self.context_view_service) |service| service.hideContextView();
        self.context_view_service = null;
        self.updateContextKeys();
        self.host.visibility_changed(self.host.context);
        if (restore_focus) if (view.provider.on_close) |callback| callback.run(callback.context);
        view.deinit();
        self.host.request_frame(self.host.context);
    }

    pub fn visible(self: *const AccessibleViewService) bool {
        return self.current != null;
    }
    pub fn setThemeColors(self: *AccessibleViewService, theme: ?*const theme_mod.ThemeColors) void {
        self.theme = theme;
        if (self.current) |*view| {
            view.view.setThemeColors(if (theme) |value| value.interface() else null);
            if (view.layer) |layer| if (layer.parent) |parent| view.layout(parent, theme) catch {};
        }
    }
    fn onKeyDown(context: ?*anyopaque, event: *ui.KeyEvent) void {
        const self: *AccessibleViewService = @ptrCast(@alignCast(context.?));
        if (event.default_prevented or self.current == null) return;
        if (event.key != .escape) {
            if (self.host.resolve_key(self.host.context, event.*)) |kind| {
                if (kind != .NoMatchingKb) return;
            }
        }
        if (self.handleKey(event) catch true) {
            event.preventDefault();
            event.stopPropagation();
        }
    }

    fn handleKey(self: *AccessibleViewService, event: *ui.KeyEvent) !bool {
        const view = if (self.current) |*value| value else return false;
        if (event.key == .escape) {
            self.close(true);
            return true;
        }
        if (view.actionCount() > 0 and (event.key == .tab or event.key == .backtab)) {
            view.moveActionFocus(event.key == .backtab or event.mods.shift);
            try view.updateToolbar(self.theme);
            self.host.request_frame(self.host.context);
            return true;
        }
        if (view.focused_action) |index| {
            if (event.key == .enter or (event.key == .char and event.key.char == ' ')) view.runAction(index);
            self.host.request_frame(self.host.context);
            return true;
        }
        if (terminal_input.isCtrlChar(event.*, 'a')) {
            try view.editor.setSelection(view.editor.model.getFullModelRange());
        } else if (ui.text_selection.isCopyKey(event)) {
            if (self.clipboard) |clipboard| {
                const selection = view.editor.modelSelection();
                const range = if (selection.isEmpty()) Range.init(selection.startLineNumber, 1, selection.startLineNumber, view.editor.model.getLineMaxColumn(selection.startLineNumber)) else Range.init(selection.startLineNumber, selection.startColumn, selection.endLineNumber, selection.endColumn);
                var text = try view.editor.model.getValueInRange(range, null);
                defer text.deinit();
                try clipboard.writeText(text.items);
                view.editor.flashRanges(&.{range});
            }
        } else {
            // The editor's focused node already received this event.
            terminal_input.dispatch(view.editor, event.*);
        }
        self.host.request_frame(self.host.context);
        return true;
    }

    fn onMouse(context: ?*anyopaque, event: *ui.MouseEvent) void {
        const self: *AccessibleViewService = @ptrCast(@alignCast(context.?));
        const container = (self.current orelse return).container orelse return;
        const window = container.ownerDocument().defaultView() orelse return;
        if (self.handleMouse(event, &window.pointer) catch true) {
            event.preventDefault();
            event.stopPropagation();
        }
    }

    fn handleMouse(self: *AccessibleViewService, event: *const ui.MouseEvent, pointer: *ui.Pointer) !bool {
        const view = if (self.current) |*value| value else return false;
        const bounds = view.bounds;
        if (event.x < bounds.x.snap() or event.x >= bounds.right().snap() or event.y < bounds.y.snap() or event.y >= bounds.bottom().snap()) {
            pointer.* = .default;
            if (event.kind == .down) self.close(true);
            return true;
        }
        const x = event.x -| bounds.x.snap();
        const y = event.y -| bounds.y.snap();
        if (y == 0) {
            const close_button = x + 1 >= bounds.w.snap();
            pointer.* = if (close_button) .pointer else .default;
            if (close_button and event.kind == .down and event.button == .left) self.close(true);
            if (!close_button) for (0..view.actionCount()) |index| {
                const column = view.actionColumn(index);
                if (x < column or x >= column + 3) continue;
                const action = view.actionAt(index) orelse continue;
                if (!action.enabled) break;
                pointer.* = .pointer;
                if (event.kind == .down and event.button == .left) view.runAction(index);
                break;
            };
            return true;
        }
        if (event.kind == .down and view.focused_action != null) {
            view.focusContent();
            try view.updateToolbar(self.theme);
        }
        pointer.* = try view.view.pointerAt(x, y - 1);
        var local = event.*;
        local.x = x;
        local.y = y - 1;
        _ = try view.view.dispatchMouse(&local);
        self.host.request_frame(self.host.context);
        return true;
    }
};
