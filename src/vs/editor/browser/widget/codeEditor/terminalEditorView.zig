// Terminal view boundary for the workbench editor pane and diff widget.
// Zig adaptation of the editor control/view contract. The concrete retained
// cell view, input and painting live in src/tui; the host supplies its factory.
// The handle borrows the editor and view-model host for the lifetime of the view.
const std = @import("std");
const ui = @import("ui");
const Editor = @import("./codeEditorWidgetTerminal.zig").Editor;
const TerminalViewHost = @import("./terminalViewHost.zig").TerminalViewHost;
const editorBrowser = @import("../../editorBrowser.zig");
const ViewLine = @import("../../viewParts/viewLines/viewLine.zig").ViewLine;
const editor_options = @import("../../../common/config/editorOptions.zig");
const terminal_editor_config = @import("../../config/terminalEditorConfiguration.zig");
const Position = @import("../../../common/core/position.zig").Position;
const Range = @import("../../../common/core/range.zig").Range;
const theme_service = @import("../../../../platform/theme/common/themeService.zig");

/// Terminal contribution callback for `View.applyEditorSettings`.
pub const ConfigurationListener = struct {
    context: *anyopaque,
    notify: *const fn (context: *anyopaque, event: editor_options.ConfigurationChangedEvent) void,
};

/// A cell position, 0-based, ready for `tui.moveCursor` after adding one.
pub const Cell = struct {
    row: usize,
    col: usize,
};

/// Hardware-cursor shape and blink state exposed to the workbench cursor sync.
pub const CursorStyle = struct {
    shape: ui.screen.CursorShape,
    blinking: bool,
};

pub const EditorViewFactory = *const fn (std.mem.Allocator, *Editor) anyerror!*IEditorView;

/// The mounted document and native origin used by an embedded editor.
pub const SurfaceContext = struct { surface: *ui.Surface, x: usize, y: usize };

/// The inline-completion ghost text surface used by the editor view. The
/// browser editor exposes this narrow interface so the workbench API layer
/// does not import the inline-completions contribution.
pub const IGhostText = struct {
    context: *anyopaque,
    vtable: *const VTable,

    pub const Mode = enum { completion, edit };

    pub const VTable = struct {
        is_visible: *const fn (*anyopaque) bool,
        mode: *const fn (*anyopaque) Mode,
        range: *const fn (*anyopaque) ?Range,
        jump: *const fn (*anyopaque) anyerror!bool,
        jump_position: *const fn (*anyopaque) ?Position,
        set_jump_position: *const fn (*anyopaque, ?Position) void,
        text: *const fn (*anyopaque) ?[]const u8,
        clear: *const fn (*anyopaque) void,
        show: *const fn (*anyopaque, Range, []const u8) anyerror!bool,
        show_edit: *const fn (*anyopaque, Range, []const u8) anyerror!bool,
        accept: *const fn (*anyopaque) anyerror!bool,
    };

    pub fn isVisible(self: IGhostText) bool {
        return self.vtable.is_visible(self.context);
    }

    pub fn mode(self: IGhostText) Mode {
        return self.vtable.mode(self.context);
    }

    pub fn range(self: IGhostText) ?Range {
        return self.vtable.range(self.context);
    }

    pub fn jump(self: IGhostText) anyerror!bool {
        return self.vtable.jump(self.context);
    }

    pub fn jumpPosition(self: IGhostText) ?Position {
        return self.vtable.jump_position(self.context);
    }

    pub fn setJumpPosition(self: IGhostText, position: ?Position) void {
        self.vtable.set_jump_position(self.context, position);
    }

    pub fn text(self: IGhostText) ?[]const u8 {
        return self.vtable.text(self.context);
    }

    pub fn clear(self: IGhostText) void {
        self.vtable.clear(self.context);
    }

    pub fn show(self: IGhostText, target: Range, proposed: []const u8) anyerror!bool {
        return self.vtable.show(self.context, target, proposed);
    }

    pub fn showEdit(self: IGhostText, target: Range, proposed: []const u8) anyerror!bool {
        return self.vtable.show_edit(self.context, target, proposed);
    }

    pub fn accept(self: IGhostText) anyerror!bool {
        return self.vtable.accept(self.context);
    }
};

pub const IEditorView = struct {
    context: *anyopaque,
    editor: *Editor,
    terminal_view_host: *TerminalViewHost,
    ghost_text: IGhostText,
    vtable: *const VTable,

    const VTable = struct {
        deinit: *const fn (*anyopaque) void,
        refresh: *const fn (*anyopaque) anyerror!void,
        paint: *const fn (*anyopaque) anyerror!void,
        mountInto: *const fn (*anyopaque, *ui.Surface, *ui.Node, usize, usize, usize) anyerror!void,
        detach: *const fn (*anyopaque) void,
        unmountSurface: *const fn (*anyopaque) void,
        surfaceContext: *const fn (*anyopaque) SurfaceContext,
        isMounted: *const fn (*anyopaque) bool,
        grid: *const fn (*anyopaque) *const ui.CellGrid,
        pointerAt: *const fn (*anyopaque, usize, usize) anyerror!ui.Pointer,
        cursorCell: *const fn (*anyopaque) ?Cell,
        cursorStyle: *const fn (*anyopaque) ?CursorStyle,
        cellBorders: *const fn (*anyopaque) bool,
        setStatusBarVisible: *const fn (*anyopaque, bool) anyerror!void,
        attachStickyMenuServices: *const fn (*anyopaque, @import("../../../../platform/contextview/browser/contextMenuService.zig").IContextMenuService, @import("../../../common/languages.zig").CommandHost) void,
        attachStickyDefinition: *const fn (*anyopaque, *anyopaque, *const fn (*anyopaque, @import("../../../common/core/position.zig").Position) void, ?*const fn (*anyopaque, @import("../../../common/core/position.zig").Position) bool) void,
        invalidate: *const fn (*anyopaque) void,
        dispatchMouse: *const fn (*anyopaque, *ui.MouseEvent) anyerror!bool,
        dispatchKey: *const fn (*anyopaque, *ui.KeyEvent) bool,
        dispatchTabFocus: *const fn (*anyopaque, *ui.KeyEvent, ui.dom.FocusDirection) bool,
        focusTabEdge: *const fn (*anyopaque, ui.dom.FocusDirection) void,
        focusEditor: *const fn (*anyopaque) void,
        isFocused: *const fn (*anyopaque) bool,
        setFocused: *const fn (*anyopaque, bool) bool,
        hasEditorFocus: *const fn (*anyopaque) bool,
        addOverlayWidget: *const fn (*anyopaque, editorBrowser.IOverlayWidget) anyerror!void,
        addContentWidget: *const fn (*anyopaque, editorBrowser.IContentWidget) anyerror!void,
        removeOverlayWidget: *const fn (*anyopaque, []const u8) anyerror!void,
        removeContentWidget: *const fn (*anyopaque, []const u8) anyerror!void,
        mouseTargetAt: *const fn (*anyopaque, usize, usize) anyerror!editorBrowser.MouseTarget,
        setTopInset: *const fn (*anyopaque, usize) void,
        applyEditorSettings: *const fn (*anyopaque, terminal_editor_config.Reader, ?[]const u8, ?[]const u8) anyerror!bool,
        bindTabFocus: *const fn (*anyopaque, *@import("../../config/tabFocus.zig").TabFocus) anyerror!void,
        applySubEditorOptionOverrides: *const fn (*anyopaque, ?bool, ?bool, ?bool) void,
        inheritEmbeddedOptions: *const fn (*anyopaque, *const TerminalViewHost) void,
        applyLineNumbersOverride: *const fn (*anyopaque, editor_options.RenderLineNumbersType) anyerror!void,
        setAriaLabel: *const fn (*anyopaque, []const u8) anyerror!void,
        setThemeColors: *const fn (*anyopaque, ?theme_service.IColorTheme) void,
        setMarkerSelectionHighlights: *const fn (*anyopaque, []const editorBrowser.Decoration) anyerror!void,
        setSearchHighlights: *const fn (*anyopaque, []const editorBrowser.Decoration) anyerror!void,
        addConfigurationListener: *const fn (*anyopaque, ConfigurationListener) anyerror!void,
        removeConfigurationListener: *const fn (*anyopaque, ConfigurationListener) void,
        visibleRowOf: *const fn (*anyopaque, Position) ?usize,
        stickyScrollHost: *const fn (*anyopaque) *const anyopaque,
        interface: *const fn (*anyopaque) editorBrowser.IEditorKeyTarget,
        themeColors: *const fn (*anyopaque) ?theme_service.IColorTheme,
        lineStyleFunction: *const fn (*anyopaque) ViewLine.PartStyleFn,
        decorationBitsFunction: *const fn (*anyopaque) *const fn ([]const u8) u32,
    };

    pub fn deinit(self: *IEditorView) void {
        return self.vtable.deinit(self.context);
    }

    pub fn refresh(self: *IEditorView) anyerror!void {
        return self.vtable.refresh(self.context);
    }

    pub fn paint(self: *IEditorView) anyerror!void {
        return self.vtable.paint(self.context);
    }

    pub fn mountInto(self: *IEditorView, surface: *ui.Surface, parent: *ui.Node, x: usize, y: usize, left: usize) anyerror!void {
        return self.vtable.mountInto(self.context, surface, parent, x, y, left);
    }

    pub fn detach(self: *IEditorView) void {
        return self.vtable.detach(self.context);
    }

    pub fn unmountSurface(self: *IEditorView) void {
        self.vtable.unmountSurface(self.context);
    }

    pub fn surfaceContext(self: *IEditorView) SurfaceContext {
        return self.vtable.surfaceContext(self.context);
    }

    pub fn isMounted(self: *IEditorView) bool {
        return self.vtable.isMounted(self.context);
    }

    pub fn grid(self: *IEditorView) *const ui.CellGrid {
        return self.vtable.grid(self.context);
    }

    pub fn pointerAt(self: *IEditorView, x: usize, y: usize) anyerror!ui.Pointer {
        return self.vtable.pointerAt(self.context, x, y);
    }

    pub fn cursorCell(self: *IEditorView) ?Cell {
        return self.vtable.cursorCell(self.context);
    }

    pub fn cursorStyle(self: *IEditorView) ?CursorStyle {
        return self.vtable.cursorStyle(self.context);
    }

    /// Whether the mounted terminal surface paints cell borders (layout-free).
    pub fn cellBorders(self: *IEditorView) bool {
        return self.vtable.cellBorders(self.context);
    }

    pub fn setStatusBarVisible(self: *IEditorView, visible: bool) anyerror!void {
        return self.vtable.setStatusBarVisible(self.context, visible);
    }

    pub fn attachStickyMenuServices(
        self: *IEditorView,
        menu: @import("../../../../platform/contextview/browser/contextMenuService.zig").IContextMenuService,
        commands: @import("../../../common/languages.zig").CommandHost,
    ) void {
        self.vtable.attachStickyMenuServices(self.context, menu, commands);
    }

    pub fn attachStickyDefinition(
        self: *IEditorView,
        context: *anyopaque,
        go: *const fn (*anyopaque, @import("../../../common/core/position.zig").Position) void,
        has: ?*const fn (*anyopaque, @import("../../../common/core/position.zig").Position) bool,
    ) void {
        self.vtable.attachStickyDefinition(self.context, context, go, has);
    }

    pub fn invalidate(self: *IEditorView) void {
        return self.vtable.invalidate(self.context);
    }

    pub fn dispatchMouse(self: *IEditorView, event: *ui.MouseEvent) anyerror!bool {
        return self.vtable.dispatchMouse(self.context, event);
    }

    pub fn dispatchKey(self: *IEditorView, event: *ui.KeyEvent) bool {
        return self.vtable.dispatchKey(self.context, event);
    }

    pub fn dispatchTabFocus(self: *IEditorView, event: *ui.KeyEvent, direction: ui.dom.FocusDirection) bool {
        return self.vtable.dispatchTabFocus(self.context, event, direction);
    }

    pub fn focusTabEdge(self: *IEditorView, direction: ui.dom.FocusDirection) void {
        self.vtable.focusTabEdge(self.context, direction);
    }

    pub fn focusEditor(self: *IEditorView) void {
        return self.vtable.focusEditor(self.context);
    }

    pub fn isFocused(self: *IEditorView) bool {
        return self.vtable.isFocused(self.context);
    }

    pub fn setFocused(self: *IEditorView, focused: bool) bool {
        return self.vtable.setFocused(self.context, focused);
    }

    pub fn hasEditorFocus(self: *IEditorView) bool {
        return self.vtable.hasEditorFocus(self.context);
    }

    pub fn viewZones(self: *IEditorView) *@import("../../viewParts/viewZones/viewZones.zig").ViewZones {
        return &self.terminal_view_host.viewRef().view_zones;
    }

    pub fn addOverlayWidget(self: *IEditorView, widget: editorBrowser.IOverlayWidget) anyerror!void {
        return self.vtable.addOverlayWidget(self.context, widget);
    }

    pub fn addContentWidget(self: *IEditorView, widget: editorBrowser.IContentWidget) anyerror!void {
        return self.vtable.addContentWidget(self.context, widget);
    }

    pub fn removeOverlayWidget(self: *IEditorView, id: []const u8) !void {
        return self.vtable.removeOverlayWidget(self.context, id);
    }
    pub fn removeContentWidget(self: *IEditorView, id: []const u8) !void {
        return self.vtable.removeContentWidget(self.context, id);
    }
    pub fn mouseTargetAt(self: *IEditorView, x: usize, y: usize) !editorBrowser.MouseTarget {
        return self.vtable.mouseTargetAt(self.context, x, y);
    }
    pub fn setTopInset(self: *IEditorView, rows: usize) void {
        return self.vtable.setTopInset(self.context, rows);
    }

    pub fn bindTabFocus(self: *IEditorView, mode: *@import("../../config/tabFocus.zig").TabFocus) anyerror!void {
        return self.vtable.bindTabFocus(self.context, mode);
    }

    pub fn applyEditorSettings(self: *IEditorView, reader: terminal_editor_config.Reader, language_id: ?[]const u8, resource: ?[]const u8) anyerror!bool {
        return self.vtable.applyEditorSettings(self.context, reader, language_id, resource);
    }

    pub fn applySubEditorOptionOverrides(self: *IEditorView, glyph_margin: ?bool, sticky_scroll: ?bool, code_lens: ?bool) void {
        self.vtable.applySubEditorOptionOverrides(self.context, glyph_margin, sticky_scroll, code_lens);
    }

    pub fn inheritEmbeddedOptions(self: *IEditorView, parent: *const TerminalViewHost) void {
        self.vtable.inheritEmbeddedOptions(self.context, parent);
    }

    pub fn applyLineNumbersOverride(self: *IEditorView, render_type: editor_options.RenderLineNumbersType) anyerror!void {
        return self.vtable.applyLineNumbersOverride(self.context, render_type);
    }

    pub fn setAriaLabel(self: *IEditorView, label: []const u8) !void {
        try self.vtable.setAriaLabel(self.context, label);
    }

    pub fn setThemeColors(self: *IEditorView, palette: ?theme_service.IColorTheme) void {
        return self.vtable.setThemeColors(self.context, palette);
    }

    pub fn setMarkerSelectionHighlights(self: *IEditorView, decorations: []const editorBrowser.Decoration) anyerror!void {
        return self.vtable.setMarkerSelectionHighlights(self.context, decorations);
    }

    pub fn setSearchHighlights(self: *IEditorView, decorations: []const editorBrowser.Decoration) anyerror!void {
        return self.vtable.setSearchHighlights(self.context, decorations);
    }

    pub fn addConfigurationListener(self: *IEditorView, listener: ConfigurationListener) anyerror!void {
        return self.vtable.addConfigurationListener(self.context, listener);
    }

    pub fn removeConfigurationListener(self: *IEditorView, listener: ConfigurationListener) void {
        return self.vtable.removeConfigurationListener(self.context, listener);
    }

    pub fn visibleRowOf(self: *IEditorView, position: Position) ?usize {
        return self.vtable.visibleRowOf(self.context, position);
    }

    /// Opaque `StickyScrollHost` value owned by the concrete view; the
    /// workbench casts it at the composition root without the browser view
    /// importing the contribution.
    pub fn stickyScrollHost(self: *IEditorView) *const anyopaque {
        return self.vtable.stickyScrollHost(self.context);
    }

    pub fn interface(self: *IEditorView) editorBrowser.IEditorKeyTarget {
        return self.vtable.interface(self.context);
    }

    pub fn themeColors(self: *IEditorView) ?theme_service.IColorTheme {
        return self.vtable.themeColors(self.context);
    }

    pub fn lineStyleFunction(self: *IEditorView) ViewLine.PartStyleFn {
        return self.vtable.lineStyleFunction(self.context);
    }

    pub fn decorationBitsFunction(self: *IEditorView) *const fn ([]const u8) u32 {
        return self.vtable.decorationBitsFunction(self.context);
    }

    /// Constructs a borrowed handle. The native view owns this handle and
    /// all pointers remain valid until deinit destroys the native view.
    pub fn bind(native: anytype) IEditorView {
        const Native = @TypeOf(native.*);
        const Adapter = struct {
            fn deinit(context: *anyopaque) void {
                const view: *Native = @ptrCast(@alignCast(context));
                return view.deinit();
            }
            fn refresh(context: *anyopaque) anyerror!void {
                const view: *Native = @ptrCast(@alignCast(context));
                return view.refresh();
            }
            fn paint(context: *anyopaque) anyerror!void {
                const view: *Native = @ptrCast(@alignCast(context));
                return view.paint();
            }
            fn mountInto(context: *anyopaque, surface: *ui.Surface, parent: *ui.Node, x: usize, y: usize, left: usize) anyerror!void {
                const view: *Native = @ptrCast(@alignCast(context));
                return view.mountInto(surface, parent, x, y, left);
            }
            fn detach(context: *anyopaque) void {
                const view: *Native = @ptrCast(@alignCast(context));
                return view.detach();
            }
            fn unmountSurface(context: *anyopaque) void {
                const view: *Native = @ptrCast(@alignCast(context));
                view.unmountSurface();
            }
            fn surfaceContext(context: *anyopaque) SurfaceContext {
                const view: *Native = @ptrCast(@alignCast(context));
                return view.surfaceContext();
            }
            fn isMounted(context: *anyopaque) bool {
                const view: *Native = @ptrCast(@alignCast(context));
                return view.isMounted();
            }
            fn grid(context: *anyopaque) *const ui.CellGrid {
                const view: *Native = @ptrCast(@alignCast(context));
                return view.grid();
            }
            fn pointerAt(context: *anyopaque, x: usize, y: usize) anyerror!ui.Pointer {
                const view: *Native = @ptrCast(@alignCast(context));
                return view.pointerAt(x, y);
            }
            fn cursorCell(context: *anyopaque) ?Cell {
                const view: *Native = @ptrCast(@alignCast(context));
                return view.cursorCell();
            }
            fn cursorStyle(context: *anyopaque) ?CursorStyle {
                const view: *Native = @ptrCast(@alignCast(context));
                const presentation = view.cursorPresentation() orelse return null;
                return .{ .shape = presentation.shape, .blinking = presentation.blinking };
            }
            fn cellBorders(context: *anyopaque) bool {
                const view: *Native = @ptrCast(@alignCast(context));
                return view.cellBorders();
            }
            fn setStatusBarVisible(context: *anyopaque, visible: bool) anyerror!void {
                const view: *Native = @ptrCast(@alignCast(context));
                return view.setStatusBarVisible(visible);
            }
            fn attachStickyMenuServices(
                context: *anyopaque,
                menu: @import("../../../../platform/contextview/browser/contextMenuService.zig").IContextMenuService,
                commands: @import("../../../common/languages.zig").CommandHost,
            ) void {
                const view: *Native = @ptrCast(@alignCast(context));
                view.attachStickyMenuServices(menu, commands);
            }
            fn attachStickyDefinition(
                context: *anyopaque,
                target: *anyopaque,
                go: *const fn (*anyopaque, @import("../../../common/core/position.zig").Position) void,
                has: ?*const fn (*anyopaque, @import("../../../common/core/position.zig").Position) bool,
            ) void {
                const view: *Native = @ptrCast(@alignCast(context));
                view.attachStickyDefinition(target, go, has);
            }
            fn invalidate(context: *anyopaque) void {
                const view: *Native = @ptrCast(@alignCast(context));
                return view.invalidate();
            }
            fn dispatchMouse(context: *anyopaque, event: *ui.MouseEvent) anyerror!bool {
                const view: *Native = @ptrCast(@alignCast(context));
                return view.dispatchMouse(event);
            }
            fn dispatchKey(context: *anyopaque, event: *ui.KeyEvent) bool {
                const view: *Native = @ptrCast(@alignCast(context));
                return view.dispatchKey(event);
            }
            fn dispatchTabFocus(context: *anyopaque, event: *ui.KeyEvent, direction: ui.dom.FocusDirection) bool {
                const view: *Native = @ptrCast(@alignCast(context));
                return view.dispatchTabFocus(event, direction);
            }
            fn focusTabEdge(context: *anyopaque, direction: ui.dom.FocusDirection) void {
                const view: *Native = @ptrCast(@alignCast(context));
                view.focusTabEdge(direction);
            }
            fn focusEditor(context: *anyopaque) void {
                const view: *Native = @ptrCast(@alignCast(context));
                return view.focusEditor();
            }
            fn isFocused(context: *anyopaque) bool {
                const view: *Native = @ptrCast(@alignCast(context));
                return view.isFocused();
            }
            fn setFocused(context: *anyopaque, focused: bool) bool {
                const view: *Native = @ptrCast(@alignCast(context));
                return view.setFocused(focused);
            }
            fn hasEditorFocus(context: *anyopaque) bool {
                const view: *Native = @ptrCast(@alignCast(context));
                return view.hasEditorFocus();
            }
            fn addOverlayWidget(context: *anyopaque, widget: editorBrowser.IOverlayWidget) anyerror!void {
                const view: *Native = @ptrCast(@alignCast(context));
                return view.addOverlayWidget(widget);
            }
            fn addContentWidget(context: *anyopaque, widget: editorBrowser.IContentWidget) anyerror!void {
                const view: *Native = @ptrCast(@alignCast(context));
                return view.addContentWidget(widget);
            }
            fn removeOverlayWidget(context: *anyopaque, id: []const u8) anyerror!void {
                const view: *Native = @ptrCast(@alignCast(context));
                return view.removeOverlayWidget(id);
            }
            fn removeContentWidget(context: *anyopaque, id: []const u8) anyerror!void {
                const view: *Native = @ptrCast(@alignCast(context));
                return view.removeContentWidget(id);
            }
            fn mouseTargetAt(context: *anyopaque, x: usize, y: usize) anyerror!editorBrowser.MouseTarget {
                const view: *Native = @ptrCast(@alignCast(context));
                return view.mouseTargetAt(x, y);
            }
            fn setTopInset(context: *anyopaque, rows: usize) void {
                const view: *Native = @ptrCast(@alignCast(context));
                return view.setTopInset(rows);
            }
            fn bindTabFocus(context: *anyopaque, mode: *@import("../../config/tabFocus.zig").TabFocus) anyerror!void {
                const view: *Native = @ptrCast(@alignCast(context));
                return view.bindTabFocus(mode);
            }
            fn applyEditorSettings(context: *anyopaque, reader: terminal_editor_config.Reader, language_id: ?[]const u8, resource: ?[]const u8) anyerror!bool {
                const view: *Native = @ptrCast(@alignCast(context));
                return view.applyEditorSettings(reader, language_id, resource);
            }
            fn applySubEditorOptionOverrides(context: *anyopaque, glyph_margin: ?bool, sticky_scroll: ?bool, code_lens: ?bool) void {
                const view: *Native = @ptrCast(@alignCast(context));
                view.applySubEditorOptionOverrides(glyph_margin, sticky_scroll, code_lens);
            }
            fn inheritEmbeddedOptions(context: *anyopaque, parent: *const TerminalViewHost) void {
                const view: *Native = @ptrCast(@alignCast(context));
                view.inheritEmbeddedOptions(parent);
            }
            fn applyLineNumbersOverride(context: *anyopaque, render_type: editor_options.RenderLineNumbersType) anyerror!void {
                const view: *Native = @ptrCast(@alignCast(context));
                return view.applyLineNumbersOverride(render_type);
            }
            fn setAriaLabel(context: *anyopaque, label: []const u8) !void {
                const view: *Native = @ptrCast(@alignCast(context));
                try view.setAriaLabel(label);
            }
            fn setThemeColors(context: *anyopaque, palette: ?theme_service.IColorTheme) void {
                const view: *Native = @ptrCast(@alignCast(context));
                return view.setThemeColors(palette);
            }
            fn setMarkerSelectionHighlights(context: *anyopaque, decorations: []const editorBrowser.Decoration) anyerror!void {
                const view: *Native = @ptrCast(@alignCast(context));
                return view.setMarkerSelectionHighlights(decorations);
            }
            fn setSearchHighlights(context: *anyopaque, decorations: []const editorBrowser.Decoration) anyerror!void {
                const view: *Native = @ptrCast(@alignCast(context));
                return view.setSearchHighlights(decorations);
            }
            fn addConfigurationListener(context: *anyopaque, listener: ConfigurationListener) anyerror!void {
                const view: *Native = @ptrCast(@alignCast(context));
                return view.addConfigurationListener(listener);
            }
            fn removeConfigurationListener(context: *anyopaque, listener: ConfigurationListener) void {
                const view: *Native = @ptrCast(@alignCast(context));
                return view.removeConfigurationListener(listener);
            }
            fn visibleRowOf(context: *anyopaque, position: Position) ?usize {
                const view: *Native = @ptrCast(@alignCast(context));
                return view.visibleRowOf(position);
            }
            fn stickyScrollHost(context: *anyopaque) *const anyopaque {
                const view: *Native = @ptrCast(@alignCast(context));
                return view.stickyScrollHostPtr();
            }
            fn interface(context: *anyopaque) editorBrowser.IEditorKeyTarget {
                const view: *Native = @ptrCast(@alignCast(context));
                return view.interface();
            }
            fn themeColors(context: *anyopaque) ?theme_service.IColorTheme {
                const view: *Native = @ptrCast(@alignCast(context));
                return view.themeColors();
            }
            fn lineStyleFunction(context: *anyopaque) ViewLine.PartStyleFn {
                const view: *Native = @ptrCast(@alignCast(context));
                return view.lineStyleFunction();
            }
            fn decorationBitsFunction(context: *anyopaque) *const fn ([]const u8) u32 {
                const view: *Native = @ptrCast(@alignCast(context));
                return view.decorationBitsFunction();
            }
            const vtable: VTable = .{
                .deinit = @This().deinit,
                .refresh = @This().refresh,
                .paint = @This().paint,
                .mountInto = @This().mountInto,
                .detach = @This().detach,
                .unmountSurface = @This().unmountSurface,
                .surfaceContext = @This().surfaceContext,
                .isMounted = @This().isMounted,
                .grid = @This().grid,
                .pointerAt = @This().pointerAt,
                .cursorCell = @This().cursorCell,
                .cursorStyle = @This().cursorStyle,
                .cellBorders = @This().cellBorders,
                .setStatusBarVisible = @This().setStatusBarVisible,
                .attachStickyMenuServices = @This().attachStickyMenuServices,
                .attachStickyDefinition = @This().attachStickyDefinition,
                .invalidate = @This().invalidate,
                .dispatchMouse = @This().dispatchMouse,
                .dispatchKey = @This().dispatchKey,
                .dispatchTabFocus = @This().dispatchTabFocus,
                .focusTabEdge = @This().focusTabEdge,
                .focusEditor = @This().focusEditor,
                .isFocused = @This().isFocused,
                .setFocused = @This().setFocused,
                .hasEditorFocus = @This().hasEditorFocus,
                .addOverlayWidget = @This().addOverlayWidget,
                .addContentWidget = @This().addContentWidget,
                .removeOverlayWidget = @This().removeOverlayWidget,
                .removeContentWidget = @This().removeContentWidget,
                .mouseTargetAt = @This().mouseTargetAt,
                .setTopInset = @This().setTopInset,
                .applyEditorSettings = @This().applyEditorSettings,
                .bindTabFocus = @This().bindTabFocus,
                .applySubEditorOptionOverrides = @This().applySubEditorOptionOverrides,
                .inheritEmbeddedOptions = @This().inheritEmbeddedOptions,
                .applyLineNumbersOverride = @This().applyLineNumbersOverride,
                .setAriaLabel = @This().setAriaLabel,
                .setThemeColors = @This().setThemeColors,
                .setMarkerSelectionHighlights = @This().setMarkerSelectionHighlights,
                .setSearchHighlights = @This().setSearchHighlights,
                .addConfigurationListener = @This().addConfigurationListener,
                .removeConfigurationListener = @This().removeConfigurationListener,
                .visibleRowOf = @This().visibleRowOf,
                .stickyScrollHost = @This().stickyScrollHost,
                .interface = @This().interface,
                .themeColors = @This().themeColors,
                .lineStyleFunction = @This().lineStyleFunction,
                .decorationBitsFunction = @This().decorationBitsFunction,
            };
        };
        return .{
            .context = native,
            .editor = native.editor,
            .terminal_view_host = native.terminal_view_host,
            .ghost_text = native.ghost_text.interface(),
            .vtable = &Adapter.vtable,
        };
    }
};
