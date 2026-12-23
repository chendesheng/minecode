// Port of `src/vs/workbench/contrib/output/browser/outputView.ts`.
//
// The terminal Output panel renders its channel through the same read-only
// `Editor`/`IEditorView` pipeline as file editors. The active output channel
// owns the `EditorDocument`; `OutputEditor` binds that document to the embedded
// editor view, applies the upstream `OutputEditor` option overrides and
// language/tokenization configuration, and mirrors upstream scroll lock
// (`outputView.scrollLock` / `output.smartScroll.enabled`). `FilterController`
// applies the Output filter through hidden areas and find-match decorations.
// Smart scrolling follows upstream's cursor-position lock and also locks when
// the viewport is scrolled away from the bottom, since terminal wheel and
// scrollbar scrolling leave the editor cursor in place.
//
// The FilterViewPane filter widget is mounted in the panel title toolbar by
// `PanelPart` through `CompositeBody.header_filter`, and the ViewTitle menu
// supplies the channel select control, Clear Output, Toggle Auto Scrolling,
// Set Log Level..., More Actions and the panel controls. The body starts
// directly with the editor; there is no in-body channel row. Terminal
// adaptations: the filter lives in the one-row title bar at a fixed cell width
// instead of switching between header and body; Ctrl+F focuses it (the
// terminal counterpart of clicking the title filter), Enter opens the channel
// picker and Left/Right cycle channels when unmodified; clickable `file:line`
// paths are mapped through the editor mouse target instead of the unported
// OutputLinkProvider/underlines. The line-decorations width converts
// upstream's 20px to two terminal cells and the minimap override is stored but
// has no raster renderer.
const std = @import("std");
const ui = @import("ui");
const editor = @import("../../../services/editor/common/editorService.zig");
const workspace_context = @import("../../../services/workspaces/common/workspaceContextService.zig");
const output = @import("../../../services/output/common/output.zig");
const OutputService = @import("outputServices.zig").OutputService;
const outputServices = @import("outputServices.zig");
const actions = @import("../../../../platform/actions/common/actions.zig");
const contextkey = @import("../../../../platform/contextkey/common/contextkey.zig");
const menu_service_mod = @import("../../../../platform/actions/common/menuService.zig");
const context_menu_mod = @import("../../../../platform/contextview/browser/contextMenuService.zig");
const FilterWidget = @import("../../../browser/parts/views/viewFilter.zig").FilterWidget;
const IQuickInputService = @import("../../../../platform/quickinput/common/quickInput.zig").IQuickInputService;
const ThemeColors = @import("../../../browser/themeColors.zig").ThemeColors;
const ViewBody = @import("../../../../base/browser/ui/viewBody.zig").ViewBody;
const dispatch = @import("../../../../base/common/windowDispatch.zig");
const SignalSubscription = @import("../../../../base/common/event.zig").SignalSubscription;
const time_compat = @import("../../../../base/common/timeCompat.zig");
const config = @import("../../../../platform/configuration/common/configuration.zig");
const TabFocus = @import("../../../../editor/browser/config/tabFocus.zig").TabFocus;
const editor_pane = @import("../../../browser/parts/editor/editorPane.zig");
const text_code_editor = @import("../../../browser/parts/editor/textCodeEditor.zig");
const Editor = @import("../../../../editor/browser/widget/codeEditor/codeEditorWidgetTerminal.zig").Editor;
const EditorDocument = @import("../../../../editor/common/services/editorDocument.zig").EditorDocument;
const terminal_editor_view = @import("../../../../editor/browser/widget/codeEditor/terminalEditorView.zig");
const editor_input = @import("../../../../editor/browser/widget/codeEditor/codeEditorWidgetTerminalInput.zig");
const IEditorView = terminal_editor_view.IEditorView;
const EditorViewFactory = terminal_editor_view.EditorViewFactory;
const editorBrowser = @import("../../../../editor/browser/editorBrowser.zig");
const Range = @import("../../../../editor/common/core/range.zig").Range;
const ICursorPositionChangedEvent = @import("../../../../editor/common/cursorEvents.zig").ICursorPositionChangedEvent;
const IScrollEvent = @import("../../../../editor/common/editorCommon.zig").IScrollEvent;
const ModelContentChangedEvent = @import("../../../../editor/common/textModelEvents.zig").ModelContentChangedEvent;
const terminal_editor_config = @import("../../../../editor/browser/config/terminalEditorConfiguration.zig");
const LanguageFeaturesService = @import("../../../../editor/common/services/languageFeaturesService.zig").LanguageFeaturesService;
const MarkerService = @import("../../../../platform/markers/common/markerService.zig").MarkerService;
const text_mate = @import("../../../services/textMate/browser/textMateTokenizationFeature.zig");
const FindMatch = @import("../../../../editor/common/model.zig").FindMatch;

pub const OutputViewPane = struct {
    pub const ID = output.OUTPUT_VIEW_ID;
    pub const title_menu_id = actions.menu_ids.ViewTitle;
    service: *OutputService,
    editors: *const editor.IEditorService,
    workspace: *workspace_context.WorkspaceContextService,
    quick_input: ?IQuickInputService = null,
    io: std.Io = undefined,
    view_factory: ?EditorViewFactory = null,
    window: ?*dispatch.Queue = null,
    configuration: ?*const config.IConfigurationService = null,
    tab_focus: ?*TabFocus = null,
    code_editor: ?*const text_code_editor.CodeEditorServices = null,
    language_features: ?*const ?*LanguageFeaturesService = null,
    marker_service: ?*MarkerService = null,
    install_contributions: ?Editor.InstallContributions = null,
    /// Mirrors upstream `CONTEXT_OUTPUT_SCROLL_LOCK`. Bound to the context key
    /// service when one is supplied by the workbench.
    scroll_lock: bool = false,
    scroll_lock_context_key: ?@import("../../../../platform/contextkey/common/contextkey.zig").IContextKey = null,
    body: ViewBody = .{},
    filter_widget: ?*FilterWidget = null,
    editor_container: ?*ui.Node = null,
    output_editor: ?*OutputEditor = null,
    model_listener: ?usize = null,
    active_listener: ?usize = null,
    visible_listener: ?usize = null,
    context_keys: ?@import("../../../../platform/contextkey/common/contextkey.zig").IContextKeyService = null,
    last_theme: ?*const ThemeColors = null,
    key_default_installed: bool = false,

    pub const Options = struct {
        service: *OutputService,
        io: std.Io = undefined,
        view_factory: ?EditorViewFactory = null,
        window: ?*dispatch.Queue = null,
        configuration: ?*const config.IConfigurationService = null,
        tab_focus: ?*TabFocus = null,
        code_editor: ?*const text_code_editor.CodeEditorServices = null,
        language_features: ?*const ?*LanguageFeaturesService = null,
        marker_service: ?*MarkerService = null,
        install_contributions: ?Editor.InstallContributions = null,
        context_keys: ?@import("../../../../platform/contextkey/common/contextkey.zig").IContextKeyService = null,
    };

    pub fn createView(accessor: @import("../../../../platform/instantiation/common/instantiation.zig").ServicesAccessor, self: *OutputViewPane, options: Options) !void {
        const context_keys: ?@import("../../../../platform/contextkey/common/contextkey.zig").IContextKeyService =
            if (accessor.get(@import("../../../../platform/contextkey/common/contextkey.zig").context_key_service_id)) |pointer| pointer.* else |_| null;
        self.* = .{
            .service = options.service,
            .editors = try accessor.get(editor.editor_service_id),
            .workspace = try accessor.get(workspace_context.workspace_context_service_id),
            .quick_input = (try accessor.get(@import("../../../../platform/quickinput/common/quickInput.zig").quick_input_service_id)).*,
            .io = options.io,
            .view_factory = options.view_factory,
            .window = options.window,
            .configuration = options.configuration,
            .tab_focus = options.tab_focus,
            .code_editor = options.code_editor,
            .language_features = options.language_features,
            .marker_service = options.marker_service,
            .install_contributions = options.install_contributions,
            .context_keys = options.context_keys orelse context_keys,
        };
        errdefer self.deinit();
        try self.attach();
        try self.createFilterWidget(accessor);
    }

    /// Mirrors upstream `FilterViewPane`'s filter widget, mounted by the panel
    /// title toolbar when the view is merged with its container.
    fn createFilterWidget(self: *OutputViewPane, accessor: @import("../../../../platform/instantiation/common/instantiation.zig").ServicesAccessor) !void {
        const keys = self.context_keys orelse return;
        const window = self.window orelse return;
        const focus_key = try keys.createKey(output.OUTPUT_FILTER_FOCUS_CONTEXT, .{ .boolean = false });
        const widget = try self.service.allocator.create(FilterWidget);
        errdefer self.service.allocator.destroy(widget);
        widget.* = FilterWidget.init(self.service.allocator, focus_key, window);
        errdefer widget.deinit();
        widget.compact = true;
        widget.always_visible = true;
        widget.setPlaceholder("Filter (e.g. text, !excludeText, text1,text2)");
        const menus = accessor.get(menu_service_mod.menu_service_id) catch null;
        const popup = accessor.get(context_menu_mod.context_menu_service_id) catch null;
        if (menus != null and popup != null) {
            widget.toolbar_services = .{
                .menu = menus.?,
                .popup = popup.?.*,
                .keys = keys,
                .view_id = output.OUTPUT_VIEW_ID,
            };
        }
        widget.restoreText(self.service.filterText() orelse "") catch {};
        _ = widget.on_did_change_filter_text.listen(self, onFilterTextChanged) catch {};
        _ = widget.on_did_accept_filter_text.listen(self, onFilterAccepted) catch {};
        self.filter_widget = widget;
        self.updateMoreFilters();
    }

    pub fn headerFilterWidget(self: *OutputViewPane) ?*FilterWidget {
        return self.filter_widget;
    }

    pub fn shouldShowFilterInHeader(self: *const OutputViewPane) bool {
        return self.filter_widget != null;
    }

    fn attach(self: *OutputViewPane) !void {
        self.model_listener = try self.service.on_did_change.listen(self, onChanged);
        self.active_listener = try self.service.on_active_output_channel.listen(self, onActiveChanged);
        self.visible_listener = try self.service.on_visible_channel.listen(self, onVisibleChanged);
        if (self.context_keys) |keys| {
            self.scroll_lock_context_key = try keys.createKey(output.CONTEXT_OUTPUT_SCROLL_LOCK, .{ .boolean = false });
            self.scroll_lock_context_key.?.set(.{ .boolean = self.scroll_lock });
        }
    }

    pub fn deinit(self: *OutputViewPane) void {
        if (self.model_listener) |id| self.service.on_did_change.unlisten(id);
        if (self.active_listener) |id| self.service.on_active_output_channel.unlisten(id);
        if (self.visible_listener) |id| self.service.on_visible_channel.unlisten(id);
        if (self.scroll_lock_context_key) |key| {
            key.dispose();
            self.scroll_lock_context_key = null;
        }
        if (self.output_editor) |value| {
            value.deinit();
            self.service.allocator.destroy(value);
            self.output_editor = null;
        }
        if (self.filter_widget) |widget| {
            widget.deinit();
            self.service.allocator.destroy(widget);
            self.filter_widget = null;
        }
        if (self.editor_container) |node| {
            node.remove();
            node.release();
            self.editor_container = null;
        }
        self.body.deinit();
    }

    fn ensureOutputEditor(self: *OutputViewPane) !*OutputEditor {
        if (self.output_editor) |value| return value;
        const value = try self.service.allocator.create(OutputEditor);
        errdefer self.service.allocator.destroy(value);
        value.* = .{ .owner = self };
        self.output_editor = value;
        return value;
    }

    fn requestRender(self: *OutputViewPane) void {
        const element = self.body.element orelse return;
        if (element.ownerDocument().defaultView()) |window| window.requestPresentation();
    }

    fn onChanged(_: void, self: *OutputViewPane) !void {
        self.updateMoreFilters();
        if (self.output_editor) |value| value.syncFilterState() catch {};
        self.requestRender();
    }

    fn updateMoreFilters(self: *OutputViewPane) void {
        const widget = self.filter_widget orelse return;
        widget.checkMoreFilters(!self.service.filter_trace or !self.service.filter_debug or
            !self.service.filter_info or !self.service.filter_warning or !self.service.filter_error);
    }

    fn onFilterTextChanged(_: []const u8, self: *OutputViewPane) !void {
        if (self.filter_widget) |widget| try self.service.setFilterText(widget.getFilterText());
    }

    fn onFilterAccepted(_: void, self: *OutputViewPane) !void {
        if (self.filter_widget) |widget| if (widget.getFilterText().len == 0) try self.service.setFilterText("");
        self.focus();
    }

    fn onActiveChanged(_: void, self: *OutputViewPane) !void {
        if (self.output_editor) |value| {
            value.bindActive() catch |err| std.log.scoped(.output).warn("output channel bind failed: {s}", .{@errorName(err)});
        }
        self.requestRender();
    }

    fn onVisibleChanged(_: void, self: *OutputViewPane) !void {
        if (self.output_editor) |value| {
            value.setVisible(self.service.visible) catch {};
        }
        self.requestRender();
    }

    pub fn setScrollLock(self: *OutputViewPane, locked: bool) void {
        if (self.scroll_lock == locked) return;
        self.scroll_lock = locked;
        if (self.scroll_lock_context_key) |key| key.set(.{ .boolean = locked });
        self.requestRender();
    }

    fn onKeyDown(ctx: ?*anyopaque, event: *ui.KeyEvent) void {
        const self: *OutputViewPane = @ptrCast(@alignCast(ctx.?));
        if (event.default_prevented) return;
        if (self.handleKey(event) catch false) {
            event.preventDefault();
            event.stopPropagation();
        }
    }

    fn onMouseDown(ctx: ?*anyopaque, event: *ui.MouseEvent) void {
        const self: *OutputViewPane = @ptrCast(@alignCast(ctx.?));
        if (event.default_prevented or event.kind != .down or event.button != .left) return;
        const value = self.output_editor orelse return;
        if (value.handleLinkClick(event)) {
            event.preventDefault();
            event.stopPropagation();
        }
    }

    fn onKeyDefault(ctx: *anyopaque, event: *ui.KeyEvent) bool {
        const self: *OutputViewPane = @ptrCast(@alignCast(ctx));
        if (event.key == .tab or event.key == .backtab) return false;
        const value = self.output_editor orelse return false;
        const control = value.editor orelse return false;
        const view = value.view orelse return false;
        if (!view.hasWidgetFocus()) return false;
        editor_input.handleViewKey(control, view, event, time_compat.milliTimestamp(control.clockIo()), null) catch return false;
        return true;
    }

    /// Terminal-specific Output shortcuts. Editor navigation, selection, copy
    /// and scrolling use the embedded editor's own input/default-action path.
    pub fn handleKey(self: *OutputViewPane, event: *const ui.KeyEvent) !bool {
        if (event.key == .enter) {
            const input = self.quick_input orelse return false;
            try @import("output.contribution.zig").pickChannel(self.service.interface(), input, true);
            return true;
        }
        if (event.key == .char and event.key.char == 'f' and event.mods.ctrl and !event.mods.alt) {
            try self.startFilter();
            return true;
        }
        if (event.key == .escape and self.service.filterText() != null) {
            try self.clearFilterText();
            self.requestRender();
            return true;
        }
        if (event.mods.ctrl or event.mods.alt or event.mods.shift) return false;
        switch (event.key) {
            .left => try self.service.cycleChannels(true),
            .right => try self.service.cycleChannels(false),
            else => return false,
        }
        self.requestRender();
        return true;
    }

    fn startFilter(self: *OutputViewPane) !void {
        if (self.filter_widget) |widget| return widget.focus();
        const input = self.quick_input orelse return;
        const placeholder = self.service.filterText() orelse "";
        try input.input(placeholder, filterAccepted, self);
    }

    pub fn focusFilter(self: *OutputViewPane) void {
        if (self.filter_widget) |widget| widget.focus();
    }

    pub fn clearFilterText(self: *OutputViewPane) !void {
        if (self.filter_widget) |widget| try widget.clearFilterText();
        try self.service.setFilterText("");
    }

    fn filterAccepted(context: *anyopaque, value: ?[]const u8) !void {
        const self: *OutputViewPane = @ptrCast(@alignCast(context));
        try self.service.setFilterText(value orelse "");
        self.requestRender();
    }

    pub fn mount(self: *OutputViewPane, parent: *ui.Node) !void {
        if (self.output_editor == null) _ = try self.ensureOutputEditor();
        try self.body.mountWithListener(parent, .{
            .context = self,
            .capture = true,
            .key_down = onKeyDown,
            .mouse_down = onMouseDown,
        });
        try self.body.element.?.setAttribute("role", "document");
        if (!self.key_default_installed) {
            try self.body.element.?.setKeyDefaultAction(.{ .context = self, .run = onKeyDefault });
            self.key_default_installed = true;
        }
    }

    pub fn focus(self: *OutputViewPane) void {
        _ = ViewBody.focusElement(self.body.element orelse return);
        if (self.output_editor) |value| value.focus();
    }

    pub fn setFocus(self: *OutputViewPane, focused: bool) void {
        if (self.output_editor) |value| value.setFocused(focused);
    }

    fn openLink(self: *OutputViewPane, path: []const u8) !void {
        if (std.fs.path.isAbsolute(path)) return self.editors.openEditor(path, .{ .force_text = true });
        const folders = self.workspace.getWorkspace().folders.items;
        if (folders.len == 0) return;
        const allocator = self.service.allocator;
        const full = try std.fs.path.join(allocator, &.{ folders[0].resource, path });
        defer allocator.free(full);
        try self.editors.openEditor(full, .{ .force_text = true });
    }

    fn ensureDom(self: *OutputViewPane, root: *ui.Node) !void {
        const doc = root.ownerDocument();
        if (self.editor_container == null) {
            const container = try doc.createElement(.div);
            _ = try root.appendChild(container);
            self.editor_container = container.retain();
        }
    }

    pub fn toggleAutoScroll(self: *OutputViewPane) void {
        self.setScrollLock(!self.scroll_lock);
        if (!self.scroll_lock) {
            if (self.output_editor) |value| value.revealLastLine();
            self.requestRender();
        }
    }

    pub fn render(self: *OutputViewPane, rect: ui.Rect, focused: bool, theme: ?*const ThemeColors) void {
        const x = rect.x.snap();
        const y = rect.y.snap();
        const width = rect.w.snap();
        const height = rect.h.snap();
        if (width == 0 or height == 0) return;
        self.last_theme = theme;
        const fg = if (theme) |p| p.colorOr("editor.foreground", .{ .r = 210, .g = 210, .b = 210 }) else ui.Color{ .r = 210, .g = 210, .b = 210 };
        const bg = if (theme) |p| p.colorOr("outputView.background", p.colorOr("panel.background", .{ .r = 30, .g = 30, .b = 33 })) else ui.Color{ .r = 30, .g = 30, .b = 33 };
        self.renderBody(x, y, width, height, focused, fg, bg, theme) catch |err|
            std.log.scoped(.output).warn("output view render failed: {s}", .{@errorName(err)});
    }

    fn renderBody(
        self: *OutputViewPane,
        x: usize,
        y: usize,
        width: usize,
        height: usize,
        focused: bool,
        fg: ui.Color,
        bg: ui.Color,
        theme: ?*const ThemeColors,
    ) !void {
        _ = fg;
        const root = try self.body.layout(x, y, width, height, bg);
        try self.ensureDom(root);
        const container = self.editor_container orelse return;
        const editor_height = height;
        if (self.service.active == null or editor_height == 0 or !self.service.visible) {
            try container.setStyle(.{ .position = .absolute, .left = .{ .cells = 0 }, .top = .{ .cells = 0 }, .width = .{ .cells = @floatFromInt(width) }, .height = .{ .cells = 0 }, .display = .none });
            if (self.output_editor) |value| value.clearInput() catch {};
            return;
        }
        try container.setStyle(.{
            .position = .absolute,
            .left = .{ .cells = 0 },
            .top = .{ .cells = 0 },
            .width = .{ .cells = @floatFromInt(width) },
            .height = .{ .cells = @floatFromInt(editor_height) },
            .overflow = .hidden,
        });
        const value = try self.ensureOutputEditor();
        value.setVisible(true) catch {};
        try value.bindActive();
        try value.render(x, y, width, editor_height, theme);
        if (value.view) |view| {
            if (focused) {
                const doc = root.ownerDocument();
                const active = doc.focusedElement();
                if (!view.hasWidgetFocus() and (active == null or self.body.element.?.contains(active))) {
                    value.focus();
                }
            } else if (view.hasWidgetFocus()) {
                value.setFocused(false);
            }
        }
    }
};

const FilterSnapshot = struct {
    text: ?[]u8 = null,
    trace: bool = true,
    debug: bool = true,
    info: bool = true,
    warning: bool = true,
    error_level: bool = true,

    fn deinit(self: *FilterSnapshot, allocator: std.mem.Allocator) void {
        if (self.text) |text| allocator.free(text);
        self.text = null;
    }

    fn matches(self: *const FilterSnapshot, service: *const OutputService) bool {
        if (self.trace != service.filter_trace or self.debug != service.filter_debug or
            self.info != service.filter_info or self.warning != service.filter_warning or
            self.error_level != service.filter_error) return false;
        const current = service.filterText();
        if (self.text == null and current == null) return true;
        if (self.text == null or current == null) return false;
        return std.mem.eql(u8, self.text.?, current.?);
    }

    fn update(self: *FilterSnapshot, allocator: std.mem.Allocator, service: *const OutputService) !void {
        if (self.text) |text| allocator.free(text);
        self.text = if (service.filterText()) |text| try allocator.dupe(u8, text) else null;
        self.trace = service.filter_trace;
        self.debug = service.filter_debug;
        self.info = service.filter_info;
        self.warning = service.filter_warning;
        self.error_level = service.filter_error;
    }
};

const OutputEditor = struct {
    owner: *OutputViewPane,
    editor: ?*Editor = null,
    view: ?*IEditorView = null,
    controllers: ?*editor_pane.Controllers = null,
    document: ?*EditorDocument = null,
    decorations: ?@import("../../../../editor/browser/widget/codeEditor/codeEditorWidgetTerminal.zig").EditorDecorationsCollection = null,
    hidden_areas: std.ArrayList(Range) = .empty,
    filter_matches: std.ArrayList(editorBrowser.Decoration) = .empty,
    filter_end_line: usize = 0,
    filter_snapshot: FilterSnapshot = .{},
    content_listener: ?usize = null,
    cursor_listener: ?usize = null,
    scroll_listener: ?usize = null,
    config_listener: ?SignalSubscription = null,
    mounted: bool = false,
    editor_x: usize = 0,
    editor_y: usize = 0,
    width: usize = 0,
    height: usize = 0,
    last_theme: ?*const ThemeColors = null,
    theme_set: bool = false,
    // Stable configuration values returned by the output override reader.
    value_word_wrap_on: config.Value = .{ .string = "on" },
    value_line_numbers_off: config.Value = .{ .string = "off" },
    value_false: config.Value = .{ .bool = false },
    value_true: config.Value = .{ .bool = true },
    value_line_decorations_width: config.Value = .{ .integer = 2 },
    value_render_line_highlight_none: config.Value = .{ .string = "none" },
    value_render_validation_editable: config.Value = .{ .string = "editable" },
    value_rulers_empty: config.Value = .null,
    rulers_initialized: bool = false,

    fn allocator(self: *const OutputEditor) std.mem.Allocator {
        return self.owner.service.allocator;
    }

    fn deinit(self: *OutputEditor) void {
        self.clearInput() catch {};
        self.hidden_areas.deinit(self.allocator());
        self.filter_matches.deinit(self.allocator());
        self.filter_snapshot.deinit(self.allocator());
        if (self.rulers_initialized) {
            self.value_rulers_empty.array.deinit();
            self.rulers_initialized = false;
        }
        if (self.config_listener) |listener| listener.dispose();
        self.config_listener = null;
        if (self.editor) |control| {
            if (self.content_listener) |id| control.on_did_change_model_content.unlisten(id);
            if (self.cursor_listener) |id| control.on_did_change_cursor_position.unlisten(id);
            if (self.scroll_listener) |id| control.on_did_scroll_change.unlisten(id);
            control.deinit();
            self.allocator().destroy(control);
            self.editor = null;
        }
    }

    fn ensureEditor(self: *OutputEditor) !*Editor {
        if (self.editor) |control| return control;
        const a = self.allocator();
        if (!self.rulers_initialized) {
            self.value_rulers_empty = .{ .array = std.json.Array.init(a) };
            self.rulers_initialized = true;
        }
        const contributions: Editor.ContributionsMode = if (self.owner.install_contributions) |installer|
            .{ .custom = installer }
        else
            .none;
        const control = try Editor.createDetached(a, self.owner.io, 1, 1, .{
            .window = self.owner.window,
            .reserve_scrollbar = true,
            .contributions = contributions,
        });
        errdefer {
            control.deinit();
            a.destroy(control);
        }
        control.setReadOnly(true);
        control.setStatusRow(false);
        control.disableFolding();
        control.setGlyphMarginWidth(0);
        control.setLineDecorationsWidth(2);
        control.setGutterOptions(false, 1, false);
        if (self.owner.window) |window| {
            control.attachWindow(window);
            control.attachContributionWindow(window);
        }
        self.attachLanguageServices(control);
        self.content_listener = try control.on_did_change_model_content.listen(self, onModelContentChanged);
        self.cursor_listener = try control.on_did_change_cursor_position.listen(self, onCursorPositionChanged);
        self.scroll_listener = try control.on_did_scroll_change.listen(self, onScrollChanged);
        if (self.owner.configuration) |configuration| {
            if (configuration.on_did_change_configuration) |changes| {
                self.config_listener = try changes.listenDisposable(self, onConfigurationChanged);
            }
        }
        self.editor = control;
        return control;
    }

    fn attachLanguageServices(self: *OutputEditor, control: *Editor) void {
        const features: ?*LanguageFeaturesService = if (self.owner.language_features) |pointer| pointer.* else null;
        control.attachLanguageServices(features, self.owner.marker_service, null);
    }

    fn setVisible(self: *OutputEditor, visible: bool) !void {
        if (visible) return;
        // The upstream view clears its editor input when the pane hides.
        try self.clearInput();
    }

    fn bindActive(self: *OutputEditor) !void {
        if (!self.owner.service.visible) {
            try self.clearInput();
            return;
        }
        const channel = self.owner.service.active orelse {
            try self.clearInput();
            return;
        };
        if (self.document == channel.document and self.view != null) return;
        const control = try self.ensureEditor();
        if (self.view != null or self.controllers != null) self.detachView() catch {};
        try self.clearFilterDecorations();
        self.attachLanguageServices(control);
        try control.setModel(channel.document);
        self.document = channel.document;
        if (self.owner.code_editor) |services| {
            services.attach(control) catch |err| std.log.scoped(.output).warn("output editor services attach failed: {s}", .{@errorName(err)});
        }
        const view = (self.owner.view_factory orelse return)(self.allocator(), control) catch |err| {
            control.setModel(null) catch {};
            self.document = null;
            return err;
        };
        errdefer view.deinit();
        view.dom_mouse = true;
        try view.setStatusBarVisible(false);
        view.applySubEditorOptionOverrides(false, false, false);
        view.applyLineNumbersOverride(.Off) catch {};
        const controllers = try editor_pane.Controllers.init(self.allocator(), control, view);
        errdefer controllers.deinit();
        if (self.owner.window) |window| control.attachContributionWindow(window);
        self.view = view;
        self.controllers = controllers;
        errdefer {
            self.view = null;
            self.controllers = null;
            self.document = null;
            control.setModel(null) catch {};
        }
        self.decorations = control.createDecorationsCollection();
        self.mounted = false;
        try self.applyConfiguration();
        self.filter_end_line = 0;
        try self.filter_snapshot.update(self.allocator(), self.owner.service);
        try self.applyFilters(true, 1);
        self.revealLastLine();
        self.owner.requestRender();
    }

    fn detachView(self: *OutputEditor) !void {
        try self.clearFilterDecorations();
        if (self.controllers) |controllers| {
            controllers.deinit();
            self.controllers = null;
        }
        if (self.view) |view| {
            view.deinit();
            self.view = null;
        }
        self.mounted = false;
    }

    fn clearInput(self: *OutputEditor) !void {
        if (self.editor == null and self.document == null) return;
        try self.detachView();
        if (self.editor) |control| {
            control.setModel(null) catch {};
        }
        self.document = null;
        self.owner.requestRender();
    }

    fn clearFilterDecorations(self: *OutputEditor) !void {
        if (self.decorations) |*collection| {
            if (self.editor) |control| if (control.hasModel()) collection.clear() catch {};
        }
        self.decorations = null;
        self.hidden_areas.clearRetainingCapacity();
        self.filter_matches.clearRetainingCapacity();
        self.filter_end_line = 0;
        if (self.editor) |control| {
            if (control.hasModel()) control.setHiddenAreas(&.{}) catch {};
        }
    }

    fn onConfigurationChanged(change: config.Change, self: *OutputEditor) !void {
        if (change.source == .DEFAULT and change.keys.len == 0 or
            config.affectsConfiguration(change, "editor") or
            config.affectsConfiguration(change, "output.smartScroll"))
        {
            try self.applyConfiguration();
            self.owner.requestRender();
        }
    }

    fn readSetting(context: *anyopaque, key: []const u8, language_id: ?[]const u8, resource: ?[]const u8) ?*const config.Value {
        const self: *OutputEditor = @ptrCast(@alignCast(context));
        if (std.mem.eql(u8, key, "editor.wordWrap")) {
            if (self.logOverrideValue("editor.wordWrap")) |value| {
                if (value.* == .string and isWordWrap(value.string)) return value;
            }
            return &self.value_word_wrap_on;
        }
        if (std.mem.eql(u8, key, "editor.lineNumbers")) return &self.value_line_numbers_off;
        if (std.mem.eql(u8, key, "editor.glyphMargin")) return &self.value_false;
        if (std.mem.eql(u8, key, "editor.lineDecorationsWidth")) return &self.value_line_decorations_width;
        if (std.mem.eql(u8, key, "editor.rulers")) return &self.value_rulers_empty;
        if (std.mem.eql(u8, key, "editor.folding")) return &self.value_false;
        if (std.mem.eql(u8, key, "editor.scrollBeyondLastLine")) return &self.value_false;
        if (std.mem.eql(u8, key, "editor.renderLineHighlight")) return &self.value_render_line_highlight_none;
        if (std.mem.eql(u8, key, "editor.renderValidationDecorations")) return &self.value_render_validation_editable;
        if (std.mem.eql(u8, key, "editor.colorDecorators")) return &self.value_false;
        if (std.mem.eql(u8, key, "editor.readOnly")) return &self.value_true;
        if (std.mem.eql(u8, key, "editor.roundedSelection")) return &self.value_false;
        if (std.mem.eql(u8, key, "editor.minimap.enabled")) {
            if (self.logOverrideValue("editor.minimap.enabled")) |value| {
                if (value.* == .bool and value.bool) return &self.value_true;
            }
            return &self.value_false;
        }
        if (std.mem.eql(u8, key, "editor.unicodeHighlight.nonBasicASCII") or
            std.mem.eql(u8, key, "editor.unicodeHighlight.invisibleCharacters") or
            std.mem.eql(u8, key, "editor.unicodeHighlight.ambiguousCharacters") or
            std.mem.eql(u8, key, "editor.unicodeHighlight.includeComments") or
            std.mem.eql(u8, key, "editor.unicodeHighlight.includeStrings"))
        {
            return &self.value_false;
        }
        const configuration = self.owner.configuration orelse return null;
        return configuration.getValueWithOverrides(key, .{ .override_identifier = language_id, .resource = resource });
    }

    /// Upstream reads the `[Log]` configuration block for word wrap and the
    /// minimap. `getValueWithOverrides` includes the base value when no
    /// language override exists, so inspect the explicit override value.
    fn logOverrideValue(self: *OutputEditor, key: []const u8) ?*const config.Value {
        const configuration = self.owner.configuration orelse return null;
        const inspected = configuration.inspect(key, .{ .override_identifier = "Log" });
        for ([_]*const config.InspectValue{
            &inspected.user_inspect,
            &inspected.workspace_inspect,
            &inspected.workspace_folder_inspect,
            &inspected.user_local_inspect,
            &inspected.user_remote_inspect,
            &inspected.default_inspect,
            &inspected.application_inspect,
            &inspected.memory_inspect,
        }) |scope| {
            if (scope.override_value) |value| return value;
        }
        return null;
    }

    fn reader(self: *OutputEditor) terminal_editor_config.Reader {
        return .{ .context = self, .get_value = readSetting };
    }

    fn isWordWrap(value: []const u8) bool {
        return std.mem.eql(u8, value, "off") or std.mem.eql(u8, value, "on") or
            std.mem.eql(u8, value, "wordWrapColumn") or std.mem.eql(u8, value, "bounded");
    }

    fn applyConfiguration(self: *OutputEditor) !void {
        const control = self.editor orelse return;
        const view = self.view orelse return;
        if (!control.hasModel()) return;
        const language = control.languageId();
        const settings_reader = self.reader();
        if (self.owner.tab_focus) |mode| view.bindTabFocus(mode) catch {};
        _ = control.applyEditorSettings(settings_reader, language, null) catch false;
        _ = view.applyEditorSettings(settings_reader, language, null) catch false;
        view.applySubEditorOptionOverrides(false, false, false);
        view.applyLineNumbersOverride(.Off) catch {};
        control.setReadOnly(true);
        control.disableFolding();
        control.setGlyphMarginWidth(0);
        control.setLineDecorationsWidth(2);
        // Tokenization is requested by the workbench owner like file editors.
        if (language.len > 0) {
            text_mate.requestTokenizer(self.owner.io, language);
            const limit = terminal_editor_config.readInt(settings_reader, "editor.maxTokenizationLineLength", language, null) orelse @as(i64, text_mate.default_limit);
            _ = text_mate.setLanguageLineLimit(language, @intCast(@max(limit, 0)));
        }
        self.last_theme = self.owner.last_theme;
        self.theme_set = true;
        view.setThemeColors(if (self.owner.last_theme) |palette| palette.interface() else null);
    }

    fn layoutAndPaint(self: *OutputEditor, x: usize, y: usize, width: usize, height: usize, theme: ?*const ThemeColors) !void {
        const control = self.editor orelse return;
        const view = self.view orelse return;
        const container = self.owner.editor_container orelse return;
        if (self.width != width or self.height != height) {
            control.setViewport(@max(width, 1), @max(height, 1));
            self.width = width;
            self.height = height;
        }
        self.editor_x = x;
        self.editor_y = y;
        try view.mountInto(container, x, y, 0);
        self.mounted = true;
        if (!self.theme_set or self.last_theme != theme) {
            self.last_theme = theme;
            self.theme_set = true;
            view.setThemeColors(if (theme) |palette| palette.interface() else null);
        }
        try view.paint();
    }

    fn focus(self: *OutputEditor) void {
        if (self.view) |view| {
            view.focusEditor();
        }
    }

    fn setFocused(self: *OutputEditor, focused: bool) void {
        if (self.view) |view| _ = view.setFocused(focused);
    }

    fn render(self: *OutputEditor, x: usize, y: usize, width: usize, height: usize, theme: ?*const ThemeColors) !void {
        try self.layoutAndPaint(x, y, width, height, theme);
    }

    fn revealLastLine(self: *OutputEditor) void {
        const control = self.editor orelse return;
        if (!control.hasModel()) return;
        const line_count = control.model.getLineCount();
        if (line_count == 0) return;
        _ = control.revealLine(line_count, .Simple);
        self.owner.requestRender();
    }

    fn handleLinkClick(self: *OutputEditor, event: *const ui.MouseEvent) bool {
        const control = self.editor orelse return false;
        if (!control.hasModel()) return false;
        const view = self.view orelse return false;
        if (event.x < self.editor_x or event.y < self.editor_y) return false;
        if (event.x >= self.editor_x +| self.width or event.y >= self.editor_y +| self.height) return false;
        const local_x = event.x -| self.editor_x;
        const local_y = event.y -| self.editor_y;
        const target = view.mouseTargetAt(local_x, local_y) catch return false;
        const position = target.position orelse return false;
        const line = control.document.model.getLineContent(position.lineNumber) catch return false;
        defer line.deinit();
        const value = linkTarget(std.mem.trimEnd(u8, line.items, "\r")) orelse return false;
        self.owner.openLink(value) catch return false;
        return true;
    }

    fn onCursorPositionChanged(event: ICursorPositionChangedEvent, self: *OutputEditor) !void {
        if (event.reason != .Explicit) return;
        if (self.owner.configuration) |configuration| {
            if (!configuration.getBool("output.smartScroll.enabled", true)) return;
        }
        const control = self.editor orelse return;
        if (!control.hasModel()) return;
        const last_line = control.model.getLineCount();
        self.owner.setScrollLock(last_line != event.position.lineNumber);
    }

    fn onScrollChanged(event: IScrollEvent, self: *OutputEditor) !void {
        if (!event.scrollTopChanged) return;
        if (self.owner.configuration) |configuration| {
            if (!configuration.getBool("output.smartScroll.enabled", true)) return;
        }
        const control = self.editor orelse return;
        const viewport_height: f64 = @floatFromInt(control.textHeight());
        const at_bottom = event.scrollTop + viewport_height >= event.scrollHeight;
        self.owner.setScrollLock(!at_bottom);
    }

    fn onModelContentChanged(event: ModelContentChangedEvent, self: *OutputEditor) !void {
        var full = event.changes.items.len == 0;
        for (event.changes.items) |change| {
            if (change.range.startLineNumber <= self.filter_end_line) {
                full = true;
                break;
            }
        }
        if (full) {
            try self.applyFilters(true, 1);
        } else {
            try self.applyFilters(false, self.filter_end_line + 1);
        }
        if (!self.owner.scroll_lock) self.revealLastLine();
        self.owner.requestRender();
    }

    fn syncFilterState(self: *OutputEditor) !void {
        if (self.editor == null or self.document == null) return;
        if (self.filter_snapshot.matches(self.owner.service)) return;
        try self.filter_snapshot.update(self.allocator(), self.owner.service);
        try self.applyFilters(true, 1);
        self.owner.requestRender();
    }

    fn computeEndLine(model: anytype) usize {
        const line_count = model.getLineCount();
        if (line_count > 1 and model.getLineMaxColumn(line_count) == 1) return line_count - 1;
        return line_count;
    }

    fn currentFilters(self: *const OutputEditor) outputServices.OutputFilters {
        return .{
            .text = self.owner.service.filterText(),
            .trace = self.owner.service.filter_trace,
            .debug = self.owner.service.filter_debug,
            .info = self.owner.service.filter_info,
            .warning = self.owner.service.filter_warning,
            .error_level = self.owner.service.filter_error,
        };
    }

    fn filterActive(filters: outputServices.OutputFilters) bool {
        return (filters.text != null and filters.text.?.len > 0) or
            !filters.trace or !filters.debug or !filters.info or !filters.warning or !filters.error_level;
    }

    fn applyFilters(self: *OutputEditor, full: bool, from_line: usize) !void {
        const control = self.editor orelse return;
        if (!control.hasModel()) return;
        const model = control.model;
        const filters = self.currentFilters();
        // Match computeEndLineNumber: a trailing empty line produced by a
        // final newline is not a filterable content line. Keeping it outside
        // the hidden areas also keeps incremental append filtering stable.
        const line_count = computeEndLine(model);
        if (full) {
            self.hidden_areas.clearRetainingCapacity();
            self.filter_matches.clearRetainingCapacity();
            if (self.decorations) |*collection| collection.clear() catch {};
        }
        const start_line = @max(from_line, 1);
        if (filterActive(filters) and start_line <= line_count) {
            var line_number = start_line;
            while (line_number <= line_count) : (line_number += 1) {
                const line = try model.getLineContent(line_number);
                defer line.deinit();
                const trimmed = std.mem.trimEnd(u8, line.items, "\r");
                if (!outputServices.matchesOutputFilters(filters, trimmed)) {
                    try self.hidden_areas.append(self.allocator(), Range.init(line_number, 1, line_number, model.getLineMaxColumn(line_number)));
                    continue;
                }
                if (filters.text) |text| try self.collectMatches(model, line_number, text);
            }
        }
        control.setHiddenAreas(self.hidden_areas.items) catch {};
        if (self.decorations) |*collection| {
            if (self.filter_matches.items.len > 0) {
                collection.set(self.filter_matches.items) catch {};
            } else {
                collection.clear() catch {};
            }
        }
        self.filter_end_line = computeEndLine(model);
    }

    fn collectMatches(self: *OutputEditor, model: anytype, line_number: usize, filter_text: []const u8) !void {
        var terms = std.mem.splitScalar(u8, filter_text, ',');
        while (terms.next()) |raw| {
            const term = std.mem.trim(u8, raw, " \t");
            if (term.len == 0 or term[0] == '!') continue;
            const range = Range.init(line_number, 1, line_number, model.getLineMaxColumn(line_number));
            var line_scope = [_]Range{range};
            var found = try model.findMatches(term, line_scope[0..], false, false, null, false, std.math.maxInt(usize));
            defer FindMatch.freeList(&found, model.getAllocator());
            for (found.items) |match| {
                try self.filter_matches.append(self.allocator(), .{
                    .range = match.range,
                    .kind = .find_match,
                    .show_in_overview_ruler = true,
                });
            }
        }
    }
};

/// Extracts the leading `path:line[:col]` or `path(line,col)` target from an
/// output line. Only path-shaped tokens are returned so ordinary log text
/// remains non-clickable.
pub fn linkTarget(line: []const u8) ?[]const u8 {
    const trimmed = std.mem.trimStart(u8, line, " \t");
    if (trimmed.len == 0) return null;
    const colon_start: usize = if (trimmed.len > 2 and std.ascii.isAlphabetic(trimmed[0]) and trimmed[1] == ':') 2 else 0;
    const colon = std.mem.indexOfScalarPos(u8, trimmed, colon_start, ':');
    const paren = std.mem.indexOfScalar(u8, trimmed, '(');
    const split = if (colon) |c| if (paren) |p| @min(c, p) else c else paren orelse return null;
    var candidate = std.mem.trim(u8, trimmed[0..split], " \t\"'`()[]");
    if (std.mem.lastIndexOfScalar(u8, candidate, ' ')) |space| candidate = candidate[space + 1 ..];
    if (candidate.len == 0) return null;
    if (std.mem.indexOfScalar(u8, candidate, '.') == null and std.mem.indexOfScalar(u8, candidate, '/') == null) return null;
    if (std.fs.path.isAbsolute(candidate) or std.mem.startsWith(u8, candidate, ".")) return candidate;
    return candidate;
}

const testing_helpers = struct {
    const file_service = @import("../../../../platform/files/common/fileService.zig");
    const FileLoggerService = @import("../../../../platform/log/common/fileLog.zig").FileLoggerService;
    const StandaloneView = @import("../../../../editor/standalone/browser/terminalEditorView.zig").View;

    const Host = struct {
        opens: usize = 0,
        last: ?[]u8 = null,
        allocator: std.mem.Allocator,

        fn open(context: *anyopaque, path: []const u8, _: editor.OpenOptions) !void {
            const self: *Host = @ptrCast(@alignCast(context));
            self.opens += 1;
            if (self.last) |last| self.allocator.free(last);
            self.last = try self.allocator.dupe(u8, path);
        }
    };

    const Context = struct {
        allocator: std.mem.Allocator,
        files: file_service.ProviderFileService,
        loggers: FileLoggerService,
        output: OutputService,
        workspace: *workspace_context.WorkspaceContextService,
        host: Host,
        editors: editor.IEditorService,
        window: ui.Window,
        view: *OutputViewPane,

        fn init(allocator: std.mem.Allocator, width: usize, height: usize) !*Context {
            const ctx = try allocator.create(Context);
            errdefer allocator.destroy(ctx);
            ctx.allocator = allocator;
            ctx.files = file_service.ProviderFileService.init(allocator);
            errdefer ctx.files.deinit();
            ctx.loggers = FileLoggerService.init(allocator, std.testing.io, ctx.files.interface());
            errdefer ctx.loggers.deinit();
            ctx.output = OutputService.init(allocator, std.testing.io, ctx.files.interface(), &ctx.loggers);
            errdefer ctx.output.deinit();
            try ctx.output.attach();
            ctx.workspace = try workspace_context.WorkspaceContextService.initEmpty(allocator, "output-test");
            errdefer ctx.workspace.deinit();
            ctx.host = .{ .allocator = allocator };
            ctx.editors = undefined;
            ctx.editors.context = &ctx.host;
            ctx.editors.open_editor_fn = Host.open;
            ctx.window = try ui.Window.init(allocator, .{ .cols = width, .rows = height });
            errdefer ctx.window.deinit();
            const root = try ctx.window.document().createElement(.div);
            try root.setStyle(.{
                .position = .absolute,
                .left = .{ .cells = 0 },
                .top = .{ .cells = 0 },
                .width = .{ .cells = @floatFromInt(width) },
                .height = .{ .cells = @floatFromInt(height) },
            });
            ctx.window.document().setRoot(root);
            ctx.view = try allocator.create(OutputViewPane);
            ctx.view.* = .{
                .service = &ctx.output,
                .editors = &ctx.editors,
                .workspace = ctx.workspace,
                .io = std.testing.io,
                .view_factory = StandaloneView.createWorkbenchHandle,
            };
            errdefer allocator.destroy(ctx.view);
            errdefer ctx.view.deinit();
            try ctx.view.mount(root);
            try ctx.view.attach();
            return ctx;
        }

        fn deinit(ctx: *Context) void {
            ctx.view.deinit();
            ctx.allocator.destroy(ctx.view);
            if (ctx.host.last) |last| ctx.allocator.free(last);
            ctx.output.deinit();
            ctx.loggers.deinit();
            ctx.files.deinit();
            ctx.workspace.deinit();
            ctx.window.deinit();
            ctx.allocator.destroy(ctx);
        }

        fn render(ctx: *Context, width: usize, height: usize, focused: bool) !void {
            ctx.view.render(ui.Rect.fromFloats(0, 0, @floatFromInt(width), @floatFromInt(height)), focused, null);
            try ctx.window.paintFrame();
        }

        fn editorParts(ctx: *Context) !struct { editor: *Editor, document: *EditorDocument } {
            const output_editor = ctx.view.output_editor orelse return error.TestExpectedOutputEditor;
            return .{
                .editor = output_editor.editor orelse return error.TestExpectedOutputEditor,
                .document = output_editor.document orelse return error.TestExpectedOutputEditor,
            };
        }
    };
};

test "Output view: editor renders channel content and highlights log output" {
    const ctx = try testing_helpers.Context.init(std.testing.allocator, 60, 10);
    defer ctx.deinit();
    _ = try ctx.output.registerChannel(.{ .id = "log", .label = "Log Channel", .log = true });
    try std.testing.expect(try ctx.output.setActiveChannel("log"));
    ctx.output.setVisible(true);
    const sample = "2026-01-01T12:34:56.789Z [info] started\n";
    try ctx.output.append("log", sample);
    try ctx.render(60, 10, true);

    const parts = try ctx.editorParts();
    try std.testing.expect(parts.editor.hasModel());
    try std.testing.expectEqualStrings("log", parts.editor.languageId());
    try std.testing.expect(ctx.view.body.element != null);
    try std.testing.expectEqual(ctx.view.editor_container.?, ctx.view.body.element.?.firstChild().?);
    try std.testing.expect(ctx.view.output_editor.?.view != null);

    const grammar = @import("../../../../editor/common/tokenizationRegistry.zig").TokenizationRegistry;
    try std.testing.expect(grammar.instance.get("log") != null);
    parts.editor.model.forceTokenization(1);
    var tokens = try parts.editor.model.tokenization().getLineTokens(1);
    defer tokens.deinit();
    try std.testing.expect(tokens.getCount() > 1);
    var saw_color = false;
    for (0..tokens.getCount()) |index| {
        if (tokens.getForeground(index) != @import("../../../../editor/common/encodedTokenAttributes.zig").ColorId.DefaultForeground) {
            saw_color = true;
            break;
        }
    }
    try std.testing.expect(saw_color);

    const grid = ctx.window.grid();
    var found = false;
    for (0..grid.rows) |row| {
        const line = try grid.rowText(std.testing.allocator, row);
        defer std.testing.allocator.free(line);
        if (std.mem.indexOf(u8, line, "started") != null or std.mem.indexOf(u8, line, "Log Channel") != null) found = true;
    }
    try std.testing.expect(found);
}

test "Output view: plain and custom channel languages, read-only and config overrides" {
    const ctx = try testing_helpers.Context.init(std.testing.allocator, 60, 10);
    defer ctx.deinit();
    _ = try ctx.output.registerChannel(.{ .id = "plain", .label = "Plain" });
    _ = try ctx.output.registerChannel(.{ .id = "custom", .label = "Custom", .language_id = "json" });
    try std.testing.expect(try ctx.output.setActiveChannel("plain"));
    ctx.output.setVisible(true);
    try ctx.output.append("plain", "first line\nsecond line\n");
    try ctx.render(60, 10, true);
    var parts = try ctx.editorParts();
    try std.testing.expectEqualStrings("Log", parts.editor.languageId());
    try std.testing.expectEqual(@as(usize, 0), parts.editor.gutterNumberWidth());
    try std.testing.expectEqual(@as(usize, 0), parts.editor.gutterGlyphWidth());
    try std.testing.expectEqual(@as(usize, 2), parts.editor.lineDecorationsWidth());
    try std.testing.expect(parts.editor.isReadOnly());
    try std.testing.expectError(error.ReadOnly, parts.editor.typeCharacter("x"));
    try std.testing.expectEqualStrings("first line\nsecond line\n", ctx.output.getChannel("plain").?.model.content);

    _ = try ctx.output.setActiveChannel("custom");
    try ctx.render(60, 10, true);
    parts = try ctx.editorParts();
    try std.testing.expectEqualStrings("json", parts.editor.languageId());
}

test "Output view: filtering hides lines through editor hidden areas and decorates matches" {
    const ctx = try testing_helpers.Context.init(std.testing.allocator, 60, 10);
    defer ctx.deinit();
    _ = try ctx.output.registerChannel(.{ .id = "filter", .label = "Filter" });
    _ = try ctx.output.setActiveChannel("filter");
    ctx.output.setVisible(true);
    try ctx.output.append("filter", "keep one\nskip two\nkeep three\n[trace] hidden trace\n");
    try ctx.render(60, 10, true);

    try ctx.output.setFilterText("keep");
    const selection = ctx.view.output_editor.?;
    try std.testing.expectEqual(@as(usize, 2), selection.hidden_areas.items.len);
    const editor_control = selection.editor orelse return error.TestExpectedOutputEditor;
    // The trailing empty line remains visible; the two hidden content lines
    // leave three visible view lines.
    try std.testing.expectEqual(@as(usize, 3), editor_control.viewLineCount());
    try std.testing.expect(selection.filter_matches.items.len >= 2);

    ctx.output.setFilterLevel(.trace, false);
    try std.testing.expectEqual(@as(usize, 2), selection.hidden_areas.items.len);
    try ctx.output.setFilterText("");
    try std.testing.expectEqual(@as(usize, 1), selection.hidden_areas.items.len);
    ctx.output.setFilterLevel(.trace, true);
    try std.testing.expectEqual(@as(usize, 0), selection.hidden_areas.items.len);
    try std.testing.expectEqual(@as(usize, 0), selection.filter_matches.items.len);
}

test "Output view: smart scroll follows content and explicit cursor moves" {
    const ctx = try testing_helpers.Context.init(std.testing.allocator, 40, 8);
    defer ctx.deinit();
    _ = try ctx.output.registerChannel(.{ .id = "scroll", .label = "Scroll" });
    _ = try ctx.output.setActiveChannel("scroll");
    ctx.output.setVisible(true);
    var clean = std.ArrayList(u8).empty;
    defer clean.deinit(std.testing.allocator);
    var line_buffer: [32]u8 = undefined;
    for (0..30) |index| try clean.appendSlice(std.testing.allocator, try std.fmt.bufPrint(&line_buffer, "line {d}\n", .{index}));
    try ctx.output.append("scroll", clean.items);
    try ctx.render(40, 8, true);
    const parts = try ctx.editorParts();
    try std.testing.expect(parts.editor.topViewLine() > 1);
    try std.testing.expect(!ctx.view.scroll_lock);

    _ = try parts.editor.updateSelectionsWithReason(&.{@import("../../../../editor/common/core/selection.zig").Selection.init(10, 1, 10, 1)}, .Explicit);
    try std.testing.expect(ctx.view.scroll_lock);
    try ctx.render(40, 8, true);
    const top_before = parts.editor.topViewLine();

    try ctx.output.append("scroll", "new line\n");
    try ctx.render(40, 8, true);
    try std.testing.expectEqual(top_before, parts.editor.topViewLine());
    try std.testing.expect(ctx.view.scroll_lock);

    ctx.view.toggleAutoScroll();
    try std.testing.expect(!ctx.view.scroll_lock);
    try ctx.render(40, 8, true);
    try std.testing.expect(parts.editor.topViewLine() > top_before);

    _ = try ctx.output.showChannel("scroll", false);
    try ctx.render(40, 8, true);
    try std.testing.expect(!ctx.view.scroll_lock);
}

test "Output view: smart scroll locks on wheel scroll and unlocks at the bottom" {
    const ctx = try testing_helpers.Context.init(std.testing.allocator, 40, 8);
    defer ctx.deinit();
    _ = try ctx.output.registerChannel(.{ .id = "scroll", .label = "Scroll" });
    _ = try ctx.output.setActiveChannel("scroll");
    ctx.output.setVisible(true);
    var clean = std.ArrayList(u8).empty;
    defer clean.deinit(std.testing.allocator);
    var line_buffer: [32]u8 = undefined;
    for (0..30) |index| try clean.appendSlice(std.testing.allocator, try std.fmt.bufPrint(&line_buffer, "line {d}\n", .{index}));
    try ctx.output.append("scroll", clean.items);
    try ctx.render(40, 8, true);
    const parts = try ctx.editorParts();
    try std.testing.expect(parts.editor.topViewLine() > 1);
    try std.testing.expect(!ctx.view.scroll_lock);

    var wheel_up = ui.MouseEvent{ .kind = .wheel, .x = 2, .y = 2, .delta_y = -2 };
    _ = try ctx.window.dispatchMouseAt(&wheel_up);
    try ctx.render(40, 8, true);
    const top_after_scroll = parts.editor.topViewLine();
    try std.testing.expect(top_after_scroll < 30);
    try std.testing.expect(ctx.view.scroll_lock);

    try ctx.output.append("scroll", "new line\n");
    try ctx.render(40, 8, true);
    try std.testing.expectEqual(top_after_scroll, parts.editor.topViewLine());
    try std.testing.expect(ctx.view.scroll_lock);

    var wheel_down = ui.MouseEvent{ .kind = .wheel, .x = 2, .y = 2, .delta_y = 100 };
    _ = try ctx.window.dispatchMouseAt(&wheel_down);
    try ctx.render(40, 8, true);
    try std.testing.expect(!ctx.view.scroll_lock);
    const bottom_before = parts.editor.topViewLine();
    try ctx.output.append("scroll", "last line\n");
    try ctx.render(40, 8, true);
    try std.testing.expect(parts.editor.topViewLine() > bottom_before);
}

test "Output view: no-channel empty state and channel switch update the editor" {
    const ctx = try testing_helpers.Context.init(std.testing.allocator, 50, 6);
    defer ctx.deinit();
    ctx.output.setVisible(true);
    try ctx.render(50, 6, false);
    try std.testing.expect(ctx.view.output_editor == null or ctx.view.output_editor.?.view == null);
    try std.testing.expectEqual(ctx.view.editor_container.?, ctx.view.body.element.?.firstChild().?);
    const first_row = try ctx.window.grid().rowText(std.testing.allocator, 0);
    defer std.testing.allocator.free(first_row);
    try std.testing.expectEqualStrings("", std.mem.trimEnd(u8, first_row, " "));

    const first = try ctx.output.registerChannel(.{ .id = "first", .label = "First" });
    const second = try ctx.output.registerChannel(.{ .id = "second", .label = "Second", .log = true });
    try std.testing.expectEqual(first, ctx.output.active.?);
    try ctx.output.append("first", "first output\n");
    try ctx.output.append("second", "second output\n");
    try ctx.render(50, 6, true);
    var parts = try ctx.editorParts();
    try std.testing.expectEqualStrings("Log", parts.editor.languageId());
    try std.testing.expectEqual(first.document, parts.document);

    _ = try ctx.output.setActiveChannel("second");
    try ctx.render(50, 6, true);
    parts = try ctx.editorParts();
    try std.testing.expectEqualStrings("log", parts.editor.languageId());
    try std.testing.expectEqual(second.document, parts.document);

    ctx.output.removeChannel("second");
    try ctx.render(50, 6, true);
    parts = try ctx.editorParts();
    try std.testing.expectEqual(first.document, parts.document);
}

test "Output view: filtering updates incrementally on append and resets on replace" {
    const ctx = try testing_helpers.Context.init(std.testing.allocator, 60, 10);
    defer ctx.deinit();
    _ = try ctx.output.registerChannel(.{ .id = "inc", .label = "Inc" });
    _ = try ctx.output.setActiveChannel("inc");
    ctx.output.setVisible(true);
    try ctx.output.append("inc", "keep one\nskip two\n");
    try ctx.render(60, 10, true);
    try ctx.output.setFilterText("keep");
    const selection = ctx.view.output_editor.?;
    try std.testing.expectEqual(@as(usize, 1), selection.hidden_areas.items.len);
    try std.testing.expectEqual(@as(usize, 1), selection.filter_matches.items.len);
    try ctx.output.append("inc", "keep three\nskip four\n");
    try std.testing.expectEqual(@as(usize, 2), selection.hidden_areas.items.len);
    try std.testing.expectEqual(@as(usize, 2), selection.filter_matches.items.len);
    try ctx.output.replace("inc", "skip only\n");
    try std.testing.expectEqual(@as(usize, 1), selection.hidden_areas.items.len);
    try std.testing.expectEqual(@as(usize, 0), selection.filter_matches.items.len);
    try ctx.output.replace("inc", "keep final\n");
    try std.testing.expectEqual(@as(usize, 0), selection.hidden_areas.items.len);
    try std.testing.expectEqual(@as(usize, 1), selection.filter_matches.items.len);
}

test "Output view: keyboard shortcuts and editor default path work through focus" {
    const ctx = try testing_helpers.Context.init(std.testing.allocator, 60, 10);
    defer ctx.deinit();
    _ = try ctx.output.registerChannel(.{ .id = "keys", .label = "Keys" });
    _ = try ctx.output.setActiveChannel("keys");
    ctx.output.setVisible(true);
    var lines: std.ArrayList(u8) = .empty;
    defer lines.deinit(std.testing.allocator);
    var buffer: [32]u8 = undefined;
    for (0..20) |index| try lines.appendSlice(std.testing.allocator, try std.fmt.bufPrint(&buffer, "line {d}\n", .{index}));
    try ctx.output.append("keys", lines.items);
    try ctx.render(60, 10, true);
    ctx.view.focus();
    try ctx.render(60, 10, true);
    const parts = try ctx.editorParts();
    try std.testing.expect(ctx.view.output_editor.?.view.?.hasWidgetFocus());
    const before = parts.editor.topViewLine();
    var key: ui.KeyEvent = .{ .key = .page_up };
    _ = ctx.window.document().dispatchEvent(&key);
    try ctx.render(60, 10, true);
    try std.testing.expect(parts.editor.topViewLine() < before);

    var ctrl_f: ui.KeyEvent = .{ .key = .{ .char = 'f' }, .mods = .{ .ctrl = true } };
    _ = ctx.window.document().dispatchEvent(&ctrl_f);
    try std.testing.expect(ctrl_f.default_prevented);
}

test "Output view: rapid channel switches keep only the final document bound" {
    const ctx = try testing_helpers.Context.init(std.testing.allocator, 50, 6);
    defer ctx.deinit();
    const first = try ctx.output.registerChannel(.{ .id = "rapid-a", .label = "A" });
    const second = try ctx.output.registerChannel(.{ .id = "rapid-b", .label = "B", .log = true });
    _ = try ctx.output.setActiveChannel("rapid-a");
    ctx.output.setVisible(true);
    try ctx.output.append("rapid-a", "alpha\n");
    try ctx.output.append("rapid-b", "beta\n");
    _ = try ctx.output.setActiveChannel("rapid-b");
    _ = try ctx.output.setActiveChannel("rapid-a");
    _ = try ctx.output.setActiveChannel("rapid-b");
    _ = try ctx.output.setActiveChannel("rapid-a");
    try ctx.render(50, 6, true);
    var parts = try ctx.editorParts();
    try std.testing.expectEqual(first.document, parts.document);
    const content = try parts.editor.document.model.getValue(.TextDefined, true);
    defer content.deinit();
    try std.testing.expectEqualStrings("alpha\n", content.items);
    _ = try ctx.output.setActiveChannel("rapid-b");
    _ = try ctx.output.setActiveChannel("rapid-a");
    _ = try ctx.output.setActiveChannel("rapid-b");
    try ctx.render(50, 6, true);
    parts = try ctx.editorParts();
    try std.testing.expectEqual(second.document, parts.document);
    try std.testing.expectEqualStrings("log", parts.editor.languageId());
}
