// Terminal adaptation of src/vs/workbench/browser/parts/editor/editorPane.ts.
// Mounted controls receive DOM events. A local pointer sample goes to the
// pane's own control, including the text editor contribution input binding.
// One terminal editor tab: an `Editor`, its `View`, the `FileEditorInput`
// that represents it in the ported `EditorGroupModel`, and the editor
// contributions that live on that view.
//
// Controllers are created lazily when a tab is first activated. That keeps
// opening N files cheap and avoids constructing hover/suggest/find widgets for
// tabs that were never shown, while the view/widget instances stay stable for
// the lifetime of the tab (unlike re-creating them on every switch).

const ViewBinding = @import("../../../../editor/browser/widget/codeEditor/terminalEditorView.zig").ViewBinding;
const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const ui = @import("ui");
const Editor = @import("../../../../editor/browser/widget/codeEditor/codeEditorWidgetTerminal.zig").Editor;
const editor_view = @import("../../../../editor/browser/widget/codeEditor/terminalEditorView.zig");
const View = editor_view.IEditorView;
const Cell = editor_view.Cell;
pub const EditorViewFactory = editor_view.EditorViewFactory;
const ModelDecorationSink = @import("../../../../editor/browser/widget/codeEditor/terminalModelDecorations.zig").ModelDecorationSink;
const editor_input_dispatch = @import("../../../../editor/browser/widget/codeEditor/codeEditorWidgetTerminalInput.zig");
const FileEditorInput = @import("../../../common/editor.zig").IFileEditorInput;
const EditorInput = @import("../../../common/editor/editorInput.zig").EditorInput;
const TextResourceEditorInput = @import("../../../common/editor/textResourceEditorInput.zig").TextResourceEditorInput;
pub const DiffView = @import("./textDiffEditor.zig").DiffView;
pub const MultiDiffControl = struct {
    context: *anyopaque,
    widget: *@import("../../../../editor/browser/widget/multiDiffEditor/multiDiffEditorWidget.zig").MultiDiffEditorWidget,
    resources_changed: *@import("../../../../base/common/event.zig").Emitter(void),
    documents_changed: *@import("../../../../base/common/event.zig").Emitter(void),
    source_uri: []const u8,
    title: @import("editorTitleControl.zig").MultiDiffView,
    file_list: editor_common.IMultiDiffEditorFileListHost,
    vtable: *const VTable,

    pub const Entry = struct {
        item: *@import("../../../../editor/browser/widget/multiDiffEditor/model.zig").IDocumentDiffItem,
        original: ?@import("textDiffEditor.zig").SideInput,
        modified: ?@import("textDiffEditor.zig").SideInput,
    };
    pub const VTable = struct {
        count: *const fn (*anyopaque) usize,
        entry: *const fn (*anyopaque, usize) Entry,
        detach: *const fn (*anyopaque) void,
        cursor: *const fn (*anyopaque) ?Cell,
        paint: *const fn (*anyopaque, usize, usize, usize, usize) anyerror!void,
        layout: *const fn (*anyopaque, usize, usize) void,
        set_theme_colors: *const fn (*anyopaque, ?*const theme_colors_mod.ThemeColors) void,
        pointer_at: *const fn (*anyopaque, usize, usize) anyerror!ui.Pointer,
        focus: *const fn (*anyopaque) anyerror!void,
        set_focused: *const fn (*anyopaque, bool) anyerror!void,
        focus_tab_edge: *const fn (*anyopaque, ui.dom.FocusDirection) anyerror!bool,
        dispatch_tab_focus: *const fn (*anyopaque, *ui.KeyEvent, ui.dom.FocusDirection) anyerror!bool,
        dispatch_key: *const fn (*anyopaque, *ui.KeyEvent) anyerror!bool,
        dispatch_mouse: *const fn (*anyopaque, *ui.MouseEvent) anyerror!bool,
        compute_editor_view_state: *const fn (*anyopaque, std.mem.Allocator) anyerror![]u8,
        restore_editor_view_state: *const fn (*anyopaque, []const u8) anyerror!void,
        destroy: *const fn (*anyopaque) void,
    };
};
pub const DiffWidget = @import("../../../../editor/browser/widget/diffEditor/diffEditorWidget.zig").DiffEditorWidget;
const editorBrowser = @import("../../../../editor/browser/editorBrowser.zig");
const Position = @import("../../../../editor/common/core/position.zig").Position;
const Range = @import("../../../../editor/common/core/range.zig").Range;
const Selection = @import("../../../../editor/common/core/selection.zig").Selection;
const editor_common = @import("../../../common/editor.zig");
const ViewEventHandler = @import("../../../../editor/common/viewEventHandler.zig").ViewEventHandler;
const view_events = @import("../../../../editor/common/viewEvents.zig");
const text_editor_selection = @import("editor.zig");
const time_compat = @import("../../../../base/common/timeCompat.zig");
const theme_colors_mod = @import("../../themeColors.zig");
const languages = @import("../../../../editor/common/languages.zig");
const groups = @import("../../../services/editor/common/editorGroupsService.zig");
const sash = @import("../../../../base/browser/ui/sash/sash.zig");
pub const TextEditorHeader = struct {
    context: *anyopaque,
    rows: *const fn (*anyopaque) usize,
    set_focused: *const fn (*anyopaque, bool) bool,
    configure: *const fn (*anyopaque, *@import("../../../services/configuration/browser/configurationService.zig").ConfigurationService) void,
    dispose: *const fn (*anyopaque) void,
    set_theme: ?*const fn (*anyopaque, ?*const theme_colors_mod.ThemeColors) void = null,
    paint: ?*const fn (*anyopaque, *ui.Node, usize, usize, usize, usize) anyerror!void = null,
    element: ?*const fn (*anyopaque) ?*ui.Node = null,
    trigger_action: ?*const fn (*anyopaque) void = null,
};
pub const TerminalControl = struct {
    listener: ui.Listener,
    instance: *anyopaque,
    layout: *const fn (*anyopaque, usize, usize) void,
    render: *const fn (*anyopaque, *ui.Node, usize, usize) anyerror!void,
    cursor: *const fn (*anyopaque, usize, usize) ?Cell,
    release_input: *const fn (*EditorInput) void,
};

/// EditorMemento from editorPane.ts. The terminal keeps open pane controls
/// alive until close; shutdown captures their view state into a bounded
/// group/resource map. Session storage is an explicit host file rather than
/// the browser's workspace storage database.
pub const EditorMemento = struct {
    allocator: Allocator,
    entries: std.ArrayList(groups.SerializedEditorViewState) = .empty,
    const limit = 100;

    pub fn deinit(self: *EditorMemento) void {
        for (self.entries.items) |entry| entry.deinit(self.allocator);
        self.entries.deinit(self.allocator);
    }

    /// Takes ownership of resource/state on success.
    pub fn saveEditorState(self: *EditorMemento, entry: groups.SerializedEditorViewState) !void {
        try self.entries.ensureUnusedCapacity(self.allocator, 1);
        var i: usize = 0;
        // Touch every state of the resource as one LRU key, preserving the
        // relative order of its other groups.
        var end = self.entries.items.len;
        while (i < end) {
            const old = self.entries.items[i];
            if (!std.mem.eql(u8, old.resource, entry.resource)) {
                i += 1;
                continue;
            }
            _ = self.entries.orderedRemove(i);
            end -= 1;
            if (old.group == entry.group) old.deinit(self.allocator) else self.entries.appendAssumeCapacity(old);
        }
        self.entries.appendAssumeCapacity(entry);
        // Upstream bounds the number of resource keys, not the number of
        // groups within a key. Dispose the oldest complete key when needed.
        var resources: usize = 0;
        for (self.entries.items, 0..) |candidate, index| {
            for (self.entries.items[0..index]) |previous| {
                if (std.mem.eql(u8, candidate.resource, previous.resource)) break;
            } else resources += 1;
        }
        if (resources > limit) {
            const oldest = self.entries.orderedRemove(0);
            defer oldest.deinit(self.allocator);
            i = 0;
            while (i < self.entries.items.len) {
                if (std.mem.eql(u8, oldest.resource, self.entries.items[i].resource)) self.entries.orderedRemove(i).deinit(self.allocator) else i += 1;
            }
        }
    }

    pub fn loadEditorState(entries: []const groups.SerializedEditorViewState, group: u32, resource: []const u8, shared: bool) ?[]const u8 {
        var fallback: ?[]const u8 = null;
        for (entries) |entry| {
            if (!std.mem.eql(u8, resource, entry.resource)) continue;
            if (entry.group == group) return entry.state;
            if (shared) fallback = entry.state;
        }
        return fallback;
    }
};

pub const ResourceInput = @import("editor.zig").ResourceInput;

/// Native rendering and invalidation hooks for the Markdown preview.
pub const PreviewSurface = struct {
    /// The webview's input delegate stays bound when a panel changes source.
    delegate: *anyopaque,
    body: *@import("../../../../base/browser/ui/viewBody.zig").ViewBody,
    listener: ui.Listener,
    mouse: *const fn (*anyopaque, *Tab, *ui.MouseEvent) void,
    theme: *const fn (*anyopaque, ?*const theme_colors_mod.ThemeColors) void,
    cancel_images: *const fn (*anyopaque) void,
    context: *anyopaque,
    destroy: *const fn (*anyopaque) void,
    paint: *const fn (*anyopaque, usize, usize, usize, usize) anyerror!void,
    pointer_at: *const fn (*anyopaque, usize, usize) anyerror!?ui.Pointer,
    resize: *const fn (*anyopaque, usize, usize) anyerror!void,
    invalidate_images: *const fn (*anyopaque) void,
    set_async_io: *const fn (*anyopaque, Io) void,
    resource_changed: *const fn (*anyopaque, []const u8) void,
};

/// A contribution supplies its native pane and may retain ownership of its
/// input. The tab releases pane-owned inputs after disposing the native view.
pub const RegisteredPane = struct {
    context: *anyopaque,
    /// Control exposed by the pane in place of the tab's text editor.
    editor_control: ?*anyopaque = null,
    paint: *const fn (*anyopaque, usize, usize, usize, usize) anyerror!void,
    pointer: *const fn (*anyopaque, usize, usize) anyerror!ui.Pointer,
    theme: *const fn (*anyopaque, ?*const theme_colors_mod.ThemeColors) void,
    destroy: *const fn (*anyopaque) void,
    release_input: ?*const fn (*EditorInput) void = null,
    focus: ?*const fn (*anyopaque) void = null,
    set_input_options: ?*const fn (*anyopaque, *EditorInput) void = null,
    /// Borrowed from the pane. The body takes focus before its first paint.
    body: *const ?*ui.Node,
    /// Whether the press had to activate the editor before delivery.
    mouse: ?*const fn (*anyopaque, *const ui.MouseEvent, bool) anyerror!bool = null,
    layout: ?*const fn (*anyopaque, usize, usize) anyerror!void = null,
    redraw: ?*const fn (*anyopaque) void = null,
    reload: ?*const fn (*anyopaque) void = null,

    mount: ?*const fn (*anyopaque, *ui.Node) anyerror!void = null,
    /// Drops terminal image data after a protocol or cell-size change. Only
    /// panes that publish images opt in.
    invalidate_images: ?*const fn (*anyopaque) void = null,
    cancel_images: ?*const fn (*anyopaque) void = null,

    pub fn init(pane: anytype) RegisteredPane {
        const T = @TypeOf(pane);
        const Adapter = struct {
            fn get(context: *anyopaque) T {
                return @ptrCast(@alignCast(context));
            }
            fn paint(context: *anyopaque, x: usize, y: usize, w: usize, h: usize) !void {
                try get(context).paint(x, y, w, h);
            }
            fn pointer(context: *anyopaque, x: usize, y: usize) !ui.Pointer {
                return (try get(context).pointerAt(x, y)) orelse .default;
            }
            fn theme(context: *anyopaque, palette: ?*const theme_colors_mod.ThemeColors) void {
                get(context).setThemeColors(palette);
            }
            fn destroy(context: *anyopaque) void {
                get(context).deinit();
            }
            fn mount(context: *anyopaque, parent: *ui.Node) !void {
                try get(context).mount(parent);
            }
            fn mouse(context: *anyopaque, event: *const ui.MouseEvent, _: bool) !bool {
                return get(context).handleMouse(event);
            }
            fn invalidateImages(context: *anyopaque) void {
                get(context).invalidateImages();
            }
        };
        return .{ .context = pane, .paint = Adapter.paint, .pointer = Adapter.pointer, .theme = Adapter.theme, .destroy = Adapter.destroy, .body = &pane.body, .mouse = if (@hasDecl(@typeInfo(T).pointer.child, "handleMouse")) Adapter.mouse else null, .mount = if (@hasDecl(@typeInfo(T).pointer.child, "mount")) Adapter.mount else null, .invalidate_images = if (@hasDecl(@typeInfo(T).pointer.child, "invalidateImages")) Adapter.invalidateImages else null };
    }
};

pub const Tab = struct {
    allocator: Allocator,
    /// Modified/first editor. For a diff tab this is the modified pane.
    editor: *Editor,
    /// Modified/first view. For a diff tab this is the modified pane.
    view: *View,
    element: ?*ui.Node = null,
    /// File input for a normal tab; null for a diff tab.
    file_input: ?*FileEditorInput,
    text_resource_input: ?*TextResourceEditorInput = null,
    pane_id: ?[]const u8 = null,
    /// The group-model input (a `FileEditorInput` or a `DiffEditorInput`).
    input: *EditorInput,
    /// Upstream `EditorPane.options`: the options of the active input.
    options: ?editor_common.EditorOptions = null,
    /// Upstream `Composite.isVisible`. A pane starts hidden like a composite.
    visible: bool = false,
    /// Upstream `EditorPane` boundary-sash hook payload, last set by the group.
    boundary_sashes: ?sash.IBoundarySashes = null,
    controllers: ?*Controllers = null,
    original_controllers: ?*Controllers = null,
    sticky_menu_services: ?StickyMenuServices = null,
    sticky_definition_host: ?StickyDefinitionHost = null,
    diff: ?*DiffView = null,
    multi_diff: ?MultiDiffControl = null,
    merge_editor: ?editor_common.IMergeEditor = null,
    multi_diff_listener: ?usize = null,
    multi_diff_resources_listener: ?usize = null,
    multi_diff_documents_listener: ?usize = null,
    on_did_change_control: ?@import("../../../../base/common/event.zig").Emitter(void) = null,
    control_change_service: ?*groups.EditorGroupsService = null,
    markdown_preview: ?PreviewSurface = null,
    window: ?*@import("../../../../base/common/windowDispatch.zig").Queue = null,
    // Dynamic previews are singleton webview inputs. In-place previews keep
    // the file input so edits, dirty state and undo survive switching back.
    markdown_panel: ?struct {
        input: *@import("../../../common/editor/editorInput.zig").EditorInput,
        context: *anyopaque,
        dispose: *const fn (*anyopaque) void,
        set_title: *const fn (*anyopaque, []const u8) anyerror!void,
        source: *FileEditorInput,
        source_group: u32,
    } = null,
    image_input: ?ResourceInput = null,
    registered_pane: ?RegisteredPane = null,
    terminal_control: ?TerminalControl = null,
    text_editor_header: ?TextEditorHeader = null,
    image_runtime: ?*ui.image.Runtime = null,
    /// Io handed over by the workbench for async preview/image loads.
    async_io: ?Io = null,
    last_width: usize = 0,
    last_height: usize = 0,
    top_view_zone_rows: usize = 0,
    on_will_dispose: ?@import("../../../../base/common/event.zig").Emitter(void) = null,
    selection_listeners: ?*std.ArrayList(SelectionListener) = null,
    selection_handler: ViewEventHandler = .{},
    selection_handler_added: bool = false,

    pub fn init(files_factory: editor_common.IFileEditorFactory, factory: EditorViewFactory, allocator: Allocator, io: Io, path: []const u8, width: usize, height: usize) !*Tab {
        return initWithLanguageCatalog(files_factory, factory, allocator, io, path, width, height, null);
    }

    pub fn initWithLanguageCatalog(
        files_factory: editor_common.IFileEditorFactory,
        factory: EditorViewFactory,
        allocator: Allocator,
        io: Io,
        path: []const u8,
        width: usize,
        height: usize,
        catalog: ?*const @import("../../../../editor/common/services/languageCatalog.zig").LanguageCatalog,
    ) !*Tab {
        const self = try allocator.create(Tab);
        errdefer allocator.destroy(self);

        // File resolution belongs to the workbench: resolve and decode before
        // the editor is constructed, then hand it the resolved text.
        const text_files = @import("../../../services/textfile/common/textFileService.zig");
        var files = @import("../../../../platform/files/common/fileService.zig").DiskFileService.init(allocator, io);
        defer files.deinit();
        var service = text_files.TextFileService.init(allocator, &files);
        defer service.deinit();
        var loaded = try service.resolve(path, true);
        defer loaded.deinit(allocator);
        const resolved: @import("../../../../editor/browser/widget/codeEditor/codeEditorWidgetTerminal.zig").LoadedText = .{
            .text = loaded.text,
            .encoding_name = @tagName(loaded.encoding),
            .absolute_path = loaded.absolute_path,
            .disk_version = loaded.disk_version,
        };
        const editor = try Editor.createWithLanguageCatalogFromLoadedText(allocator, io, &resolved, path, width, height, catalog, .{ .reserve_scrollbar = true });
        errdefer {
            editor.deinit();
            allocator.destroy(editor);
        }

        const view = try factory(allocator, editor);
        errdefer view.deinit();

        const input = try files_factory.createFileEditor(allocator, editor.document);
        errdefer input.deinit();

        self.* = .{
            .allocator = allocator,
            .editor = editor,
            .view = view,
            .file_input = input,
            .input = &input.base,
        };
        return self;
    }

    /// On success, the pane takes ownership of both the input and the mounted editor.
    pub fn initFromInput(factory: EditorViewFactory, allocator: Allocator, input: *FileEditorInput, editor: *Editor) !*Tab {
        const self = try allocator.create(Tab);
        errdefer allocator.destroy(self);

        const view = try factory(allocator, editor);
        errdefer view.deinit();

        self.* = .{
            .allocator = allocator,
            .editor = editor,
            .view = view,
            .file_input = input,
            .input = &input.base,
        };
        return self;
    }

    /// Opens a virtual TextResourceEditorInput in its own code editor. The
    /// input's model remains shared with any comparison already displaying it.
    pub fn initResourceFromInput(factory: EditorViewFactory, allocator: Allocator, input: *TextResourceEditorInput, width: usize, height: usize) !*Tab {
        const self = try allocator.create(Tab);
        errdefer allocator.destroy(self);
        const editor = try Editor.createViewFromDocument(input.resolve(), width, height, .{ .reserve_scrollbar = true });
        errdefer {
            const editor_allocator = editor.allocator;
            editor.deinit();
            editor_allocator.destroy(editor);
        }
        editor.setReadOnly(input.base.isReadonly());
        const view = try factory(allocator, editor);
        errdefer view.deinit();
        self.* = .{
            .allocator = allocator,
            .editor = editor,
            .view = view,
            .file_input = null,
            .text_resource_input = input.retain(),
            .input = input.interface(),
        };
        return self;
    }

    pub fn hasCustomControl(self: *const Tab) bool {
        return self.registered_pane != null;
    }

    pub fn initRegisteredPane(factory: EditorViewFactory, allocator: Allocator, io: Io, input: *EditorInput, width: usize, height: usize, path: []const u8, hide_status: bool, pane: ?RegisteredPane) !*Tab {
        const self = try allocator.create(Tab);
        errdefer allocator.destroy(self);
        const editor = try Editor.createFromText(allocator, io, "", path, width, height);
        errdefer {
            editor.deinit();
            allocator.destroy(editor);
        }
        editor.setReadOnly(true);
        const view = try factory(allocator, editor);
        errdefer view.deinit();
        if (hide_status) try view.setStatusBarVisible(false);
        self.* = .{ .allocator = allocator, .editor = editor, .view = view, .file_input = null, .input = input, .registered_pane = pane };
        return self;
    }

    pub fn terminalInstance(self: *const Tab) ?*anyopaque {
        return if (self.terminal_control) |control| control.instance else null;
    }

    /// Builds a diff tab around an already created `DiffView`.
    pub fn initDiff(allocator: Allocator, diff: *DiffView) !*Tab {
        const self = try allocator.create(Tab);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .editor = diff.widget.modified_editor,
            .view = diff.widget.modified_view,
            .file_input = null,
            .input = diff.input(),
            .diff = diff,
        };
        _ = try diff.widget.on_did_change_focused_side.listen(self, onDiffFocusedSideChanged);
        diff.on_control_changed = .{ .context = self, .run = onDiffControlChanged };
        return self;
    }

    /// Mounts a composite multi-file editor. The placeholder is only the
    /// stable legacy tab adapter; actual text controls belong to the visible
    /// item bindings and are resolved through activeDiffWidget.
    pub fn initMultiDiff(factory: EditorViewFactory, allocator: Allocator, io: Io, input: *EditorInput, pane: MultiDiffControl, element: *ui.Node) !*Tab {
        const self = try allocator.create(Tab);
        errdefer allocator.destroy(self);
        const editor = try Editor.createFromText(allocator, io, "", "Multi Diff Editor", 1, 1);
        errdefer {
            editor.deinit();
            allocator.destroy(editor);
        }
        editor.setReadOnly(true);
        const view = try factory(allocator, editor);
        errdefer view.deinit();
        self.* = .{ .allocator = allocator, .editor = editor, .view = view, .file_input = null, .input = input, .multi_diff = pane, .element = element };
        try element.setKeyDefaultAction(.{ .context = self, .run = onPaneInput });
        errdefer element.clearKeyDefaultAction();
        self.multi_diff_listener = try pane.title.changed.listen(self, onMultiDiffChanged);
        errdefer pane.title.changed.unlisten(self.multi_diff_listener.?);
        self.multi_diff_resources_listener = try pane.resources_changed.listen(self, onMultiDiffResourcesChanged);
        errdefer pane.resources_changed.unlisten(self.multi_diff_resources_listener.?);
        self.multi_diff_documents_listener = try pane.documents_changed.listen(self, onMultiDiffChanged);
        return self;
    }

    fn onMultiDiffChanged(_: void, self: *Tab) !void {
        if (self.on_did_change_control) |*changed| try changed.fire({});
        if (self.control_change_service) |service| try service.on_did_visible_editors_change.fire({});
    }

    fn onMultiDiffResourcesChanged(_: void, self: *Tab) !void {
        if (self.control_change_service) |service| try service.on_did_change_input_resources.fire(self.input);
    }

    fn detachMultiDiffListeners(self: *Tab, pane: MultiDiffControl) void {
        if (self.multi_diff_listener) |id| pane.title.changed.unlisten(id);
        if (self.multi_diff_resources_listener) |id| pane.resources_changed.unlisten(id);
        if (self.multi_diff_documents_listener) |id| pane.documents_changed.unlisten(id);
        self.multi_diff_listener = null;
        self.multi_diff_resources_listener = null;
        self.multi_diff_documents_listener = null;
    }

    pub fn activeDiffWidget(self: *Tab) ?*DiffWidget {
        if (self.diff) |diff| return diff.widget;
        if (self.multi_diff) |multi| return multi.widget.activeControl();
        return null;
    }

    /// Creates the editor contributions on first activation. The tab must have
    /// been attached to a view before any key/mouse event is routed to it.
    pub fn attachWindow(self: *Tab, window: *@import("../../../../base/common/windowDispatch.zig").Queue) void {
        self.window = window;
        if (self.diff) |diff| diff.widget.attachWindow(window) else self.editor.attachWindow(window);
        if (self.controllers) |controllers| controllers.attachWindow(window);
        if (self.original_controllers) |controllers| controllers.attachWindow(window);
    }

    pub fn attachDiffActionServices(self: *Tab, clipboard: @import("../../../../platform/clipboard/common/clipboardService.zig").IClipboardService, menu: @import("../../../../platform/contextview/browser/contextMenuService.zig").IContextMenuService) void {
        if (self.diff) |diff| diff.widget.attachActionServices(clipboard, menu);
    }

    pub fn saveEditorViewState(self: *Tab, allocator: Allocator, group: u32) !?groups.SerializedEditorViewState {
        if (self.multi_diff) |multi| {
            const resource = try allocator.dupe(u8, multi.source_uri);
            errdefer allocator.free(resource);
            return .{ .group = group, .resource = resource, .state = try multi.vtable.compute_editor_view_state(multi.context, allocator) };
        }
        const diff = self.diff orelse return null;
        const resource = try diff.viewStateResource(allocator);
        errdefer allocator.free(resource);
        return .{ .group = group, .resource = resource, .state = try diff.computeEditorViewState(allocator) };
    }

    pub fn attachStickyDefinitionHost(self: *Tab, host: StickyDefinitionHost) void {
        if (self.hasCustomControl() or self.terminal_control != null or self.markdown_panel != null or self.multi_diff != null) return;
        self.sticky_definition_host = host;
        if (self.controllers) |controllers| controllers.attachStickyDefinitionHost(host);
    }

    pub fn attachStickyMenuServices(self: *Tab, services: StickyMenuServices) void {
        if (self.hasCustomControl() or self.terminal_control != null or self.markdown_panel != null or self.multi_diff != null) return;
        self.sticky_menu_services = services;
        if (self.controllers) |controllers| controllers.attachStickyMenuServices(services);
    }

    pub fn detachDiffBreadcrumbs(self: *Tab) void {
        if (self.diff) |diff| diff.widget.detachBreadcrumbs();
    }

    pub fn attachDiffGutterServices(self: *Tab, menus: *@import("../../../../platform/actions/common/menuService.zig").MenuService, context: @import("../../../../platform/contextkey/common/contextkey.zig").IContext, menu: @import("../../../../platform/contextview/browser/contextMenuService.zig").IContextMenuService) void {
        if (self.diff) |diff| diff.widget.attachGutterServices(menus, context, menu) catch {};
    }

    /// Multi-diff templates may have subscribed to shared services after the
    /// pane was first mounted. Release them before window service teardown.
    pub fn detachMultiDiffControls(self: *Tab) void {
        const multi = self.multi_diff orelse return;
        self.detachMultiDiffListeners(multi);
        multi.vtable.detach(multi.context);
    }

    pub fn detachDiffGutterServices(self: *Tab) void {
        if (self.diff) |diff| diff.widget.detachGutterServices();
    }

    pub fn ensureControllers(self: *Tab) !void {
        if (self.hasCustomControl() or self.markdown_preview != null or self.terminal_control != null or self.multi_diff != null) return;
        if (self.controllers == null) {
            self.controllers = try self.createControllers(self.editor, self.view);
        }
        if (self.diff) |diff| {
            if (self.original_controllers == null) self.original_controllers = try self.createControllers(diff.widget.original_editor, diff.widget.original_view);
        }
    }

    fn createControllers(self: *Tab, control: *Editor, view: *View) !*Controllers {
        const controllers = try Controllers.init(self.allocator, control, view);
        errdefer controllers.deinit();
        if (self.window) |window| controllers.attachWindow(window);
        if (self.sticky_menu_services) |services| controllers.attachStickyMenuServices(services);
        if (self.sticky_definition_host) |host| controllers.attachStickyDefinitionHost(host);
        return controllers;
    }

    /// A modal input handler can consume keydown before the normal editor
    /// defaults. Notify the focused text control's contributions first.
    pub fn prepareTextInput(self: *Tab, event: *ui.KeyEvent) bool {
        if (self.codeEditorControl() == null) return false;
        if (self.isDiff() or self.isMultiDiff()) {
            const diff = self.activeDiffWidget() orelse return false;
            const view = diff.focusedView();
            if (diff.accessible_viewer.visible() or !view.isFocused() or !view.hasEditorFocus()) return false;
            diff.focusedEditor().onBeforeInteractionEvent();
            return true;
        }
        self.ensureControllers() catch return false;
        const controllers = self.controllers orelse return false;
        controllers.editor.onBeforeInteractionEvent();
        if (ViewBinding.input(controllers.editor)) |input| input.before_key(controllers.editor, event);
        return controllers.view.hasEditorFocus();
    }

    pub fn revealTextInput(self: *Tab) void {
        if (self.multi_diff) |multi| multi.widget.impl.syncScrollAfterInput() catch {};
    }

    pub fn dispatchPaneMouse(self: *Tab, event: *ui.MouseEvent, focus_gained: bool) !bool {
        if (self.registered_pane) |pane| {
            const mouse = pane.mouse orelse return false;
            _ = try mouse(pane.context, event, focus_gained);
        } else if (self.markdown_preview) |preview| {
            if (event.kind == .move) self.hideEditorHovers();
            preview.mouse(preview.delegate, self, event);
        } else if (self.isDiff() or self.isMultiDiff()) {
            _ = self.handleDiffMouse(event) catch false;
        } else {
            try self.ensureControllers();
            if (self.controllers == null) return false;
            _ = editor_input_dispatch.handleViewMouse(self.editor, self.view, event) catch |err| {
                self.editor.setMessage("mouse failed: {s}", .{@errorName(err)});
                return true;
            };
        }
        return true;
    }

    pub fn handleEditorKey(self: *Tab, event: *ui.KeyEvent, now_ms: i64, fallback: ?ui.KeyEvent) !void {
        if (self.isDiff() or self.isMultiDiff()) {
            if (fallback == null) {
                _ = self.handleDiffKey(event);
                return;
            }
            const widget = self.activeDiffWidget() orelse return;
            return editor_input_dispatch.handleViewKey(widget.focusedEditor(), widget.focusedView(), event, now_ms, fallback);
        }
        try self.ensureControllers();
        if (self.controllers == null) return;
        return editor_input_dispatch.handleViewKey(self.editor, self.view, event, now_ms, fallback);
    }

    pub fn setThemeColors(self: *Tab, palette: ?*const @import("../../themeColors.zig").ThemeColors) void {
        if (self.registered_pane) |pane| {
            pane.theme(pane.context, palette);
            return;
        }
        if (self.markdown_preview) |preview| preview.theme(preview.context, palette);
        if (self.multi_diff) |multi| {
            multi.vtable.set_theme_colors(multi.context, palette);
        } else if (self.diff) |diff| {
            diff.setThemeColors(palette);
        } else self.view.setThemeColors(if (palette) |value| value.interface() else null);
        if (self.text_editor_header) |header| {
            if (header.set_theme) |set_theme| set_theme(header.context, palette);
        }
    }

    pub fn refresh(self: *Tab) !void {
        // A registered pane paints its own surface on the next workbench frame.
        if (self.registered_pane) |pane| {
            if (pane.redraw) |redraw| redraw(pane.context);
            return;
        }
        if (self.markdown_preview != null) return;
        if (self.terminal_control != null) return;
        if (self.multi_diff) |multi| {
            for (multi.widget.impl.manager.items) |managed| if (managed.binding()) |binding| if (binding.editor) |widget| {
                widget.original_view.invalidate();
                widget.modified_view.invalidate();
            };
            return;
        }
        if (self.diff) |diff| {
            diff.widget.original_view.invalidate();
            diff.widget.modified_view.invalidate();
            return;
        }
        try self.view.refresh();
    }

    /// A comparison contributes writable file and untitled working copies.
    /// Immutable virtual resources never register as working copies.
    pub fn workingCopyCount(self: *const Tab) usize {
        if (self.multi_diff) |multi| return multi.vtable.count(multi.context) * 2;
        return 2;
    }

    pub fn workingCopyAt(self: *Tab, index: usize) ?*@import("../../../../editor/common/services/editorDocument.zig").EditorDocument {
        if (self.multi_diff) |multi| {
            if (index / 2 >= multi.vtable.count(multi.context)) return null;
            const entry = multi.vtable.entry(multi.context, index / 2);
            const side = (if (index % 2 == 0) entry.original else entry.modified) orelse return null;
            return writableWorkingCopy(side);
        }
        if (self.diff) |diff| {
            const side = switch (index) {
                0 => diff.original_input,
                1 => diff.modified_input,
                else => return null,
            };
            return writableWorkingCopy(side);
        }
        if (index != 0) return null;
        if (self.file_input != null) return self.editor.document;
        if (self.text_resource_input) |resource| {
            if (!resource.base.isReadonly() and std.mem.eql(u8, resource.document.model.uri().scheme, "untitled")) return resource.document;
        }
        return null;
    }

    fn writableWorkingCopy(side: @import("textDiffEditor.zig").SideInput) ?*@import("../../../../editor/common/services/editorDocument.zig").EditorDocument {
        if (side.fileInput()) |input| return input.document;
        const resource = side.resolve();
        if (!side.interface().isReadonly() and std.mem.eql(u8, resource.model.uri().scheme, "untitled")) return resource;
        return null;
    }

    pub fn isDiff(self: *const Tab) bool {
        return self.diff != null;
    }

    pub fn isMultiDiff(self: *const Tab) bool {
        return self.multi_diff != null;
    }

    pub fn isImage(self: *const Tab) bool {
        return self.image_input != null;
    }

    pub fn setImageRuntime(self: *Tab, runtime: *ui.image.Runtime) void {
        self.image_runtime = runtime;
    }

    pub fn setControlChangeService(self: *Tab, service: ?*groups.EditorGroupsService) void {
        self.control_change_service = service;
    }

    fn onDiffFocusedSideChanged(_: @import("../../../../editor/browser/widget/diffEditor/diffEditorWidget.zig").Side, self: *Tab) !void {
        if (self.on_did_change_control) |*changed| try changed.fire({});
        if (self.control_change_service) |service| try service.on_did_visible_editors_change.fire({});
    }

    fn onDiffControlChanged(context: *anyopaque) void {
        const self: *Tab = @ptrCast(@alignCast(context));
        self.syncDiffViews();
    }

    /// Refreshes the cached modified editor/view after a `DiffView` replaced
    /// its widget (a `Refresh Diff` or a re-open of the same ref pair).
    pub fn syncDiffViews(self: *Tab) void {
        const diff = self.diff orelse return;
        const changed = self.editor != diff.widget.modified_editor;
        const had_controllers = self.controllers != null or self.original_controllers != null;
        if (changed) {
            if (self.editor == diff.widget.original_editor) {
                std.mem.swap(?*Controllers, &self.controllers, &self.original_controllers);
            } else {
                if (self.controllers) |controllers| controllers.deinit();
                if (self.original_controllers) |controllers| controllers.deinit();
                self.controllers = null;
                self.original_controllers = null;
            }
        }
        if (changed and self.selection_handler_added) self.editor.removeViewEventHandler(&self.selection_handler);
        self.editor = diff.widget.modified_editor;
        self.view = diff.widget.modified_view;
        if (changed and self.selection_handler_added) self.editor.addViewEventHandler(&self.selection_handler);
        if (self.window) |window| diff.widget.attachWindow(window);
        if (changed and had_controllers) self.ensureControllers() catch {};
        if (changed) if (self.on_did_change_control) |*event| {
            event.fire({}) catch {};
        };
        if (changed) if (self.control_change_service) |service| {
            service.on_did_change_input_resources.fire(self.input) catch {};
            service.on_did_visible_editors_change.fire({}) catch {};
        };
    }

    pub fn createElement(doc: *ui.Document) !*ui.Node {
        const node = try doc.createElement(.div);
        try node.addClass(@import("../../workbenchCss.zig").editor_group.Class.editor_instance);
        try node.setStyle(.{ .position = .relative, .width = .{ .percent = 100 } });
        return node.retain();
    }

    /// Mounts the visible editor instance inside its group. The terminal
    /// emulator and preview renderers also get a container for hit testing.
    pub fn mount(self: *Tab, container: *ui.Node, x: usize, y: usize, w: usize, h: usize) !void {
        const doc = container.ownerDocument();
        const element = self.element orelse created: {
            const node = try createElement(doc);
            errdefer node.release();
            if (self.terminal_control) |control| {
                try node.addEventListener(control.listener);
            } else if (self.registered_pane == null) {
                try node.setKeyDefaultAction(.{ .context = self, .run = onPaneInput });
            }
            self.element = node;
            break :created node;
        };
        if (element.parent != container) {
            if (container.firstChild()) |old| old.remove();
            _ = try container.appendChild(element);
        }
        if (self.registered_pane) |pane| {
            if (pane.mount) |mount_pane| try mount_pane(pane.context, element);
            return;
        }
        if (self.markdown_preview) |preview| return preview.body.mountWithListener(element, preview.listener);
        if (self.terminal_control != null or self.multi_diff != null) return;
        if (self.last_width != w or self.last_height != h) self.layoutCells(w, h);
        if (self.diff) |diff| {
            try diff.widget.mount(element, x, y);
        } else {
            self.view.dom_mouse = self.text_editor_header == null;
            try self.view.mountInto(element, x, y, 0);
        }
    }

    /// Prepares shared editor elements and paints preview and terminal cells.
    pub fn paint(self: *Tab, x: usize, y: usize, w: usize, h: usize) !void {
        if (self.registered_pane) |pane| {
            if (pane.layout) |layout| {
                if (self.last_width != w or self.last_height != h) {
                    try layout(pane.context, w, h);
                    self.last_width = w;
                    self.last_height = h;
                }
            }
            return pane.paint(pane.context, x, y, w, h);
        }
        if (self.terminal_control) |control| return control.render(control.instance, self.element.?, w, h);
        const zone_rows = self.editorTopInset();
        if (zone_rows != self.top_view_zone_rows and self.last_width > 0 and self.last_height > 0) {
            self.layoutCells(self.last_width, self.last_height);
        }
        if (self.multi_diff) |multi| {
            try multi.vtable.paint(multi.context, x, y, w, h);
            return;
        }
        if (self.diff) |diff| {
            try diff.paint(x, y, w, h);
            return;
        }
        if (self.last_width != w or self.last_height != h) self.layoutCells(w, h);
        if (self.markdown_preview) |preview| return preview.paint(preview.context, x, y, w, h);
        try self.view.paint();
        if (self.text_editor_header) |header| {
            if (header.paint) |paint_header| {
                if (self.element) |parent| {
                    try paint_header(header.context, parent, x, y, w, h);
                }
            }
        }
    }

    // TextAreaEditContextInput delivers input after uncanceled keydown.
    // The terminal has no separate browser input event, so apply the
    // decoded text or editing command as the control's native default.
    fn onPaneInput(context: *anyopaque, event: *ui.KeyEvent) bool {
        const self: *Tab = @ptrCast(@alignCast(context));
        // The enclosing editor container owns sequential focus traversal.
        if (event.key == .tab or event.key == .backtab) return false;
        if (!self.hasNativeKeyFocus(event.target orelse return false)) return false;
        return self.applyEditorInput(event);
    }

    pub fn applyEditorInput(self: *Tab, event: *ui.KeyEvent) bool {
        if (self.isDiff() or self.isMultiDiff()) return self.handleDiffKey(event);
        if (!self.view.hasEditorFocus()) return false;
        self.handleEditorKey(event, time_compat.milliTimestamp(self.editor.clockIo()), null) catch |err| {
            self.editor.setMessage("input failed: {s}", .{@errorName(err)});
        };
        return true;
    }

    pub fn hasNativeKeyFocus(self: *const Tab, target: *ui.Node) bool {
        if (self.terminal_control != null or self.markdown_preview != null or self.registered_pane != null) return false;
        const element = self.element orelse return false;
        if (!element.contains(target)) return false;
        if (self.headerElement()) |header| if (header.contains(target)) return false;
        return true;
    }

    /// A pane that accepts window coordinates can receive pointer events
    /// directly from the box tree without the editor cell conversion.
    pub fn pointerElement(self: *const Tab, kind: ui.MouseKind) ?*ui.Node {
        if (self.registered_pane) |pane| if (pane.mouse == null) return self.element;
        if (self.terminal_control != null or self.view.dom_mouse) return self.element;
        // The results editor still owns scrolling over the query form.
        return if (kind == .wheel) null else self.headerElement();
    }

    pub fn headerElement(self: *const Tab) ?*ui.Node {
        const header = self.text_editor_header orelse return null;
        const get_element = header.element orelse return null;
        return get_element(header.context);
    }

    pub fn triggerHeaderAction(self: *Tab) bool {
        const header = self.text_editor_header orelse return false;
        const trigger = header.trigger_action orelse return false;
        trigger(header.context);
        return true;
    }

    /// The pointer shape under a pane-relative cell. The tab resolves the
    /// Markdown preview, the image pane and the diff
    /// widget; every surface answers from its own style tree.
    pub fn pointerAt(self: *Tab, x: usize, y: usize) !ui.Pointer {
        if (self.registered_pane) |pane| return pane.pointer(pane.context, x, y);
        if (self.terminal_control != null) return .text;
        if (self.multi_diff) |multi| return multi.vtable.pointer_at(multi.context, x, y);
        if (self.diff) |diff| return diff.widget.pointerAt(x, y);
        if (self.markdown_preview) |preview| return (try preview.pointer_at(preview.context, x, y)) orelse .default;
        return self.view.pointerAt(x, y);
    }

    pub fn cursorCell(self: *Tab) ?Cell {
        if (self.terminal_control) |control| return control.cursor(control.instance, self.last_width, self.last_height);
        if (self.hasCustomControl() or self.markdown_preview != null) return null;
        if (self.multi_diff) |multi| {
            const cell = multi.vtable.cursor(multi.context) orelse return null;
            return .{ .row = cell.row, .col = cell.col };
        }
        if (self.diff) |diff| {
            const cell = diff.cursorCell() orelse return null;
            return .{ .row = cell.row, .col = cell.col };
        }
        return self.view.cursorCell();
    }

    pub fn focusEditor(self: *Tab) void {
        if (self.registered_pane) |pane| {
            if (pane.focus) |focus| focus(pane.context);
            return self.setEditorFocused(true);
        }
        if (self.markdown_preview != null or self.terminal_control != null) return self.setEditorFocused(true);
        if (self.multi_diff) |multi| {
            multi.vtable.focus(multi.context) catch {};
            return;
        }
        if (self.diff) |diff| {
            diff.focus();
            return;
        }
        self.view.focusEditor();
    }

    pub fn nextDiffChange(self: *Tab) bool {
        if (self.multi_diff) |multi| {
            multi.widget.goToNextChange() catch return false;
            return true;
        }
        const diff = self.diff orelse return false;
        return diff.nextChange();
    }

    pub fn previousDiffChange(self: *Tab) bool {
        if (self.multi_diff) |multi| {
            multi.widget.goToPreviousChange() catch return false;
            return true;
        }
        const diff = self.diff orelse return false;
        return diff.previousChange();
    }

    pub fn swapDiffSides(self: *Tab) void {
        if (self.diff) |diff| {
            diff.swapSides();
            self.syncDiffViews();
        }
    }

    pub fn handleDiffMouse(self: *Tab, event: *ui.MouseEvent) !bool {
        if (self.multi_diff) |multi| return multi.vtable.dispatch_mouse(multi.context, event);
        const diff = self.diff orelse return false;
        try self.ensureControllers();
        return diff.widget.dispatchMouseWith(event, .{ .context = self, .dispatch = dispatchDiffPaneMouse, .leave = leaveDiffPaneMouse });
    }

    fn dispatchDiffPaneMouse(context: *anyopaque, side: @import("../../../../editor/browser/widget/diffEditor/diffEditorWidget.zig").Side, view: *View, event: *ui.MouseEvent) !bool {
        const self: *Tab = @ptrCast(@alignCast(context));
        const controllers = (if (side == .original) self.original_controllers else self.controllers) orelse return view.dispatchMouse(event);
        if (event.kind == .move) {
            const other = if (side == .original) self.controllers else self.original_controllers;
            if (other) |inactive| inactive.hideHovers();
        }
        return editor_input_dispatch.handleViewMouse(controllers.editor, view, event);
    }

    fn leaveDiffPaneMouse(context: *anyopaque) void {
        const self: *Tab = @ptrCast(@alignCast(context));
        self.hideEditorHovers();
    }

    pub fn focusedControllers(self: *Tab) ?*Controllers {
        if (self.diff) |diff| if (diff.widget.focused == .original) return self.original_controllers;
        return self.controllers;
    }

    pub fn hideEditorHovers(self: *Tab) void {
        if (self.controllers) |controllers| controllers.hideHovers();
        if (self.original_controllers) |controllers| controllers.hideHovers();
        if (self.multi_diff) |multi| multi.widget.impl.leaveEditorHover();
    }

    pub fn cancelEditorPopups(self: *Tab) void {
        self.hideEditorHovers();
        if (self.controllers) |controllers| if (ViewBinding.input(controllers.editor)) |input| input.cancel_suggestions(controllers.editor);
        if (self.original_controllers) |controllers| if (ViewBinding.input(controllers.editor)) |input| input.cancel_suggestions(controllers.editor);
    }

    pub fn focusTabEdge(self: *Tab, direction: ui.dom.FocusDirection) void {
        if (self.multi_diff) |multi| {
            _ = multi.vtable.focus_tab_edge(multi.context, direction) catch false;
        } else if (self.diff) |diff| {
            diff.widget.focusTabEdge(direction);
        } else {
            self.focusEditor();
            self.view.focusTabEdge(direction);
        }
    }

    pub fn dispatchTabFocus(self: *Tab, event: *ui.KeyEvent, direction: ui.dom.FocusDirection) bool {
        if (self.multi_diff) |multi| return multi.vtable.dispatch_tab_focus(multi.context, event, direction) catch false;
        if (self.diff) |diff| return diff.widget.dispatchTabFocus(event, direction);
        return self.view.dispatchTabFocus(event, direction);
    }

    pub fn handleDiffKey(self: *Tab, event: *ui.KeyEvent) bool {
        if (self.multi_diff) |multi| return multi.vtable.dispatch_key(multi.context, event) catch false;
        const diff = self.diff orelse return false;
        if (diff.widget.accessible_viewer.visible()) return diff.handleKey(event);
        if (diff.widget.handleDeletedSelectionKey(event)) return true;
        self.ensureControllers() catch return diff.handleKey(event);
        const controllers = (if (diff.widget.focused == .original) self.original_controllers else self.controllers) orelse return diff.handleKey(event);
        editor_input_dispatch.handleViewKey(controllers.editor, controllers.view, event, time_compat.milliTimestamp(controllers.editor.clockIo()), null) catch return false;
        // A window binding can synchronously close this pane during keydown.
        if (!event.default_prevented) diff.widget.syncScrollAfterInput();
        return true;
    }

    pub fn setEditorFocused(self: *Tab, focused: bool) void {
        if (self.terminal_control != null or self.markdown_preview != null or self.registered_pane != null) {
            const element = (if (self.registered_pane) |pane|
                pane.body.*
            else if (self.markdown_preview) |preview|
                preview.body.element
            else
                self.element) orelse return;
            if (focused) {
                _ = @import("../../../../base/browser/ui/viewBody.zig").ViewBody.focusElement(element);
            } else if (element.contains(element.ownerDocument().focusedElement())) element.ownerDocument().blur();
            return;
        }
        if (self.multi_diff) |multi| {
            multi.vtable.set_focused(multi.context, focused) catch {};
        } else if (self.diff) |diff| {
            diff.widget.setEditorFocused(focused);
        } else if (self.text_editor_header) |header| {
            const in_header = header.set_focused(header.context, focused);
            _ = self.view.setFocused(focused and !in_header);
        } else _ = self.view.setFocused(focused);
    }

    /// The tab's entry in the ported `EditorGroupModel`; the group view maps
    /// model editors to tab views through this accessor.
    pub fn interface(self: *Tab) editor_common.IVisibleEditorPane {
        if (self.on_will_dispose == null) self.on_will_dispose = .init(self.allocator);
        if (self.on_did_change_control == null) self.on_did_change_control = .init(self.allocator);
        return .{
            .on_will_dispose = &self.on_will_dispose.?,
            .on_did_change_control = &self.on_did_change_control.?,
            .context = self,
            .input = self.input,
            .options = self.options,
            .id = self.pane_id orelse self.input.editor_id orelse self.input.type_id,
            .merge_editor = self.merge_editor,
            .multi_diff_file_list_host = if (self.multi_diff) |multi| multi.file_list else null,
            .get_control_fn = struct {
                fn get(context: *anyopaque) ?*anyopaque {
                    const tab: *Tab = @ptrCast(@alignCast(context));
                    if (tab.registered_pane) |pane| return pane.editor_control;
                    if (tab.markdown_preview) |pane| return pane.context;
                    if (tab.multi_diff) |multi| return multi.widget;
                    if (tab.diff) |diff| return diff.widget;
                    if (tab.terminalInstance()) |instance| return instance;
                    return tab.editor;
                }
            }.get,
        };
    }

    pub fn editorInput(self: *Tab) *EditorInput {
        return self.input;
    }

    /// Upstream `EditorPane.setOptions`.
    pub fn setOptions(self: *Tab, options: ?editor_common.EditorOptions) void {
        self.options = options;
    }

    /// Upstream `EditorPane.setVisible`: store the composite visibility and
    /// call the `setEditorVisible` hook.
    pub fn setVisible(self: *Tab, visible: bool) void {
        self.visible = visible;
        self.setEditorVisible(visible);
    }

    /// Upstream `TextCodeEditor`/`TextDiffEditor.setEditorVisible`: forward
    /// the pane's visibility to its code editor control. The terminal `Tab`
    /// is the shared pane implementation, so the concrete control is selected
    /// here instead of by subclasses.
    fn setEditorVisible(self: *Tab, visible: bool) void {
        if (self.hasCustomControl() or self.terminal_control != null or self.markdown_preview != null or self.multi_diff != null) return;
        if (self.diff) |diff| {
            if (visible) diff.widget.onVisible() else diff.widget.onHide();
            return;
        }
        if (visible) self.editor.onVisible() else self.editor.onHide();
    }

    /// Upstream `EditorPane.setBoundarySashes`.
    pub fn setBoundarySashes(self: *Tab, sashes: sash.IBoundarySashes) void {
        self.boundary_sashes = sashes;
    }

    /// Type-erased multi-diff state for the editor title control. The title
    /// bar lives in `workbench/browser` and must not name the contribution's
    /// pane, widget, file-list or context-key types.
    pub fn multiDiffTitleView(self: *Tab) ?@import("./editorTitleControl.zig").MultiDiffView {
        return if (self.multi_diff) |pane| pane.title else null;
    }

    /// getCodeEditor(activeEditorPane.getControl()) in the single-window
    /// terminal. A diff exposes its modified text control.
    pub fn codeEditorControl(self: *Tab) ?*Editor {
        if (self.hasCustomControl() or self.terminal_control != null or self.markdown_preview != null) return null;
        if (self.multi_diff) |multi| return if (multi.widget.activeControl()) |editor| editor.modified_editor else null;
        if (self.diff) |diff| return diff.widget.modified_editor;
        return self.editor;
    }

    pub fn reloadImage(self: *Tab) void {
        if (self.registered_pane) |pane| if (pane.reload) |reload| reload(pane.context);
    }

    pub fn cancelImageLoads(self: *Tab) void {
        if (self.markdown_preview) |preview| preview.cancel_images(preview.context);
        if (self.registered_pane) |pane| if (pane.cancel_images) |cancel| cancel(pane.context);
    }

    pub fn invalidateImages(self: *Tab) void {
        if (self.markdown_preview) |preview| preview.invalidate_images(preview.context);
        if (self.registered_pane) |pane| if (pane.invalidate_images) |invalidate| invalidate(pane.context);
    }

    pub fn imagePath(self: *const Tab) ?[]const u8 {
        return if (self.image_input) |input| input.path else null;
    }

    fn editorTopInset(self: *Tab) usize {
        if (self.diff != null or self.multi_diff != null) return 0;
        const query_rows = if (self.text_editor_header) |header| header.rows(header.context) else 0;
        return query_rows;
    }

    pub fn layoutCells(self: *Tab, width: usize, height: usize) void {
        self.last_width = width;
        self.last_height = height;
        if (self.terminal_control) |control| return control.layout(control.instance, width, height);
        if (self.registered_pane) |pane| {
            if (pane.layout) |layout| {
                layout(pane.context, width, height) catch {};
                return;
            }
        }
        if (self.multi_diff) |multi| {
            multi.vtable.layout(multi.context, width, height);
            return;
        }
        if (self.diff) |diff| {
            diff.layout(@max(width, 1), @max(height, 1));
            return;
        }
        if (self.markdown_preview) |preview| {
            preview.resize(preview.context, width, height) catch {};
            return;
        }
        const zone_rows = self.editorTopInset();
        self.top_view_zone_rows = zone_rows;
        self.editor.setViewport(@max(width, 1), @max(height, 1));
        self.editor.setTopInset(zone_rows);
        self.view.setTopInset(zone_rows);
        self.view.invalidate();
    }

    pub fn isMarkdown(self: *const Tab) bool {
        return self.file_input != null and isMarkdownLanguage(self.editor.languageId());
    }

    // extensions/markdown-language-features/src/util/file.ts
    pub fn isMarkdownLanguage(id: []const u8) bool {
        for ([_][]const u8{ "markdown", "prompt", "instructions", "chatagent", "skill" }) |language| {
            if (std.mem.eql(u8, id, language)) return true;
        }
        return false;
    }

    /// Stores the workbench's async Io so previews created later can read
    /// images off the TUI thread. Called by the workbench when it creates a tab.
    pub fn setAsyncIo(self: *Tab, io: Io) void {
        self.async_io = io;
        if (self.markdown_preview) |preview| preview.set_async_io(preview.context, io);
    }

    const NavigationPane = @import("../../../services/editor/common/editorService.zig").NavigationPane;
    pub const SelectionListener = NavigationPane.SelectionListener;

    pub fn navigationPane(self: *Tab) NavigationPane {
        return .{
            .context = self,
            .path = self.editor.path,
            .top_line = self.editor.topViewLine(),
            .selection = navigationSelection,
            .subscribe = subscribeNavigation,
            .unsubscribe = unsubscribeNavigation,
            .restore = restoreNavigation,
            .report_error = navigationError,
            .focus = focusNavigation,
        };
    }

    fn fromNavigation(context: *anyopaque) *Tab {
        return @ptrCast(@alignCast(context));
    }

    fn navigationSelection(context: *anyopaque, allocator: Allocator, text_only: bool) !?editor_common.IEditorPaneSelection {
        const self = fromNavigation(context);
        if (text_only) return self.getTextSelection(allocator);
        return self.getSelection(allocator);
    }

    fn subscribeNavigation(context: *anyopaque, selection: SelectionListener, content: NavigationPane.ContentListener) !void {
        const self = fromNavigation(context);
        try self.addSelectionListener(selection);
        self.editor.addWorkingCopyContentListener(content);
    }

    fn unsubscribeNavigation(context: *anyopaque, selection: SelectionListener, content: NavigationPane.ContentListener) void {
        const self = fromNavigation(context);
        self.removeSelectionListener(selection);
        self.editor.removeWorkingCopyContentListener(content);
    }

    fn restoreNavigation(context: *anyopaque, options: ?editor_common.EditorOptions, top_line: usize) void {
        const self = fromNavigation(context);
        if (options) |value| if (value.selection) |restored| {
            self.editor.setTextEditorSelectionSource(.PROGRAMMATIC);
            self.editor.setSelections(&.{restored}) catch {};
        };
        _ = self.editor.setTopViewLine(top_line);
    }

    fn navigationError(context: *anyopaque, err: anyerror) void {
        fromNavigation(context).editor.setMessage("navigation restore failed: {s}", .{@errorName(err)});
    }

    fn focusNavigation(context: *anyopaque) void {
        fromNavigation(context).focusEditor();
    }

    fn onSelectionEvent(context: *anyopaque, event: *const view_events.ViewCursorStateChangedEvent) bool {
        const self: *Tab = @ptrCast(@alignCast(context));
        const reason: editor_common.EditorPaneSelectionChangeReason = switch (event.source) {
            .PROGRAMMATIC => .PROGRAMMATIC,
            .NAVIGATION => .NAVIGATION,
            .JUMP => .JUMP,
            .USER => .USER,
        };
        if (self.selection_listeners) |listeners| {
            for (listeners.items) |listener| listener.callback(listener.context, reason);
        }
        return false;
    }

    pub fn getSelection(self: *Tab, allocator: Allocator) !?editor_common.IEditorPaneSelection {
        if (self.hasCustomControl()) return null;
        return self.getTextSelection(allocator);
    }

    fn getTextSelection(self: *Tab, allocator: Allocator) !?editor_common.IEditorPaneSelection {
        const selections = try self.editor.getSelections();
        defer self.editor.allocator.free(selections);
        if (selections.len == 0) return null;
        const snapshot = try text_editor_selection.TextEditorPaneSelection.create(allocator, selections[0]);
        return snapshot.interface();
    }

    pub fn addSelectionListener(self: *Tab, listener: SelectionListener) !void {
        if (self.selection_listeners == null) {
            const listeners = try self.allocator.create(std.ArrayList(SelectionListener));
            listeners.* = .empty;
            self.selection_listeners = listeners;
        }
        try self.selection_listeners.?.append(self.allocator, listener);
        if (!self.selection_handler_added) {
            self.selection_handler = ViewEventHandler.init(self, .{ .onCursorStateChanged = onSelectionEvent });
            self.editor.addViewEventHandler(&self.selection_handler);
            self.selection_handler_added = true;
        }
    }

    pub fn removeSelectionListener(self: *Tab, listener: SelectionListener) void {
        if (self.selection_listeners) |listeners| {
            for (listeners.items, 0..) |item, index| {
                if (item.context == listener.context and item.callback == listener.callback) {
                    _ = listeners.orderedRemove(index);
                    break;
                }
            }
        }
        if (self.selection_handler_added and (self.selection_listeners == null or self.selection_listeners.?.items.len == 0)) {
            self.editor.removeViewEventHandler(&self.selection_handler);
            self.selection_handler_added = false;
        }
    }

    pub fn listenWillDispose(self: *Tab, ctx: anytype, callback: fn (void, @TypeOf(ctx)) anyerror!void) !usize {
        if (self.on_will_dispose == null) self.on_will_dispose = .init(self.allocator);
        return self.on_will_dispose.?.listen(ctx, callback);
    }
    pub fn unlistenWillDispose(self: *Tab, id: usize) void {
        if (self.on_will_dispose) |*event| event.unlisten(id);
    }

    pub fn deinit(self: *Tab) void {
        // Upstream `EditorPane.dispose` clears the options (and input) before
        // disposing the composite. The tab's input pointer must stay valid for
        // onWillDispose consumers, but the lifecycle fields clear first.
        self.options = null;
        self.boundary_sashes = null;
        self.visible = false;
        self.setEditorVisible(false);
        // Disposable.onWillDispose: detach consumers while the code editor's
        // event handlers and its model still exist.
        if (self.on_will_dispose) |*event| {
            event.fire({}) catch {};
            event.deinit();
            self.on_will_dispose = null;
        }
        if (self.on_did_change_control) |*event| event.deinit();
        self.on_did_change_control = null;
        const instance_element = self.element;
        if (instance_element) |element| {
            element.clearKeyDefaultAction();
            if (self.terminal_control) |control| _ = element.removeEventListener(control.listener);
        }
        defer if (instance_element) |element| {
            element.remove();
            element.release();
        };
        if (self.selection_handler_added) {
            self.editor.removeViewEventHandler(&self.selection_handler);
            self.selection_handler_added = false;
        }
        if (self.selection_listeners) |listeners| {
            listeners.deinit(self.allocator);
            self.allocator.destroy(listeners);
            self.selection_listeners = null;
        }
        if (self.registered_pane) |pane| {
            pane.destroy(pane.context);
        }
        if (self.markdown_preview) |preview| {
            preview.destroy(preview.context);
            self.markdown_preview = null;
        }
        if (self.controllers) |controllers| {
            controllers.deinit();
            self.controllers = null;
        }
        if (self.original_controllers) |controllers| {
            controllers.deinit();
            self.original_controllers = null;
        }
        if (self.diff) |diff| {
            self.diff = null;
            diff.destroy();
            self.allocator.destroy(self);
            return;
        }
        self.view.deinit();
        if (self.multi_diff) |multi| {
            self.detachMultiDiffListeners(multi);
            multi.vtable.destroy(multi.context);
            self.editor.deinit();
            self.allocator.destroy(self.editor);
        } else if (self.registered_pane) |pane| {
            self.editor.deinit();
            self.allocator.destroy(self.editor);
            if (pane.release_input) |release| release(self.input);
        } else if (self.markdown_panel) |panel| {
            panel.dispose(panel.context);
            panel.source.deinit();
            self.editor.deinit();
            self.allocator.destroy(self.editor);
        } else if (self.terminal_control) |control| {
            self.editor.deinit();
            self.allocator.destroy(self.editor);
            control.release_input(self.input);
        } else if (self.file_input) |input| {
            self.editor.deinit();
            self.allocator.destroy(self.editor);
            input.deinit();
        } else if (self.text_resource_input) |input| {
            const allocator = self.editor.allocator;
            self.editor.deinit();
            allocator.destroy(self.editor);
            input.destroy();
        } else if (self.text_editor_header) |header| {
            header.dispose(header.context);
        }
        self.allocator.destroy(self);
    }
};

pub const StickyMenuServices = struct {
    menu: @import("../../../../platform/contextview/browser/contextMenuService.zig").IContextMenuService,
    commands: @import("../../../../editor/common/languages.zig").CommandHost,
};

pub const StickyDefinitionHost = struct {
    context: *anyopaque,
    go: *const fn (*anyopaque, @import("../../../../editor/common/core/position.zig").Position) void,
    has: ?*const fn (*anyopaque, @import("../../../../editor/common/core/position.zig").Position) bool = null,
};

pub const Controllers = struct {
    allocator: Allocator,
    editor: *Editor,
    search_highlight_sink: ModelDecorationSink,
    view: *View,

    pub fn init(allocator: Allocator, editor: *Editor, view: *View) !*Controllers {
        const self = try allocator.create(Controllers);
        errdefer allocator.destroy(self);
        self.* = .{ .allocator = allocator, .editor = editor, .view = view, .search_highlight_sink = ModelDecorationSink.incrementalSearch(editor.model) };
        editor.setSearchHighlightSink(.{ .context = self.search_highlight_sink.context(), .set = ModelDecorationSink.set });
        errdefer editor.setSearchHighlightSink(null);
        errdefer ViewBinding.setView(editor, null) catch {};
        try ViewBinding.setView(editor, view);
        return self;
    }
    pub fn hideHovers(self: *Controllers) void {
        if (ViewBinding.input(self.editor)) |input| input.hide_hovers(self.editor);
    }

    pub fn attachStickyMenuServices(self: *Controllers, services: StickyMenuServices) void {
        self.view.attachStickyMenuServices(services.menu, services.commands);
    }

    pub fn attachStickyDefinitionHost(self: *Controllers, host: StickyDefinitionHost) void {
        self.view.attachStickyDefinition(host.context, host.go, host.has);
    }

    fn attachWindow(self: *Controllers, window: *@import("../../../../base/common/windowDispatch.zig").Queue) void {
        self.editor.attachContributionWindow(window);
    }

    pub fn deinit(self: *Controllers) void {
        ViewBinding.setView(self.editor, null) catch {};
        // The sink context points at this controller; detach before it dies.
        self.editor.setSearchHighlightSink(null);
        self.allocator.destroy(self);
    }
};

/// The same editor contributions used by single diff tabs, but lifetime is
/// that of a virtualized diff binding rather than the composite Tab.
pub const MultiDiffBindingServices = struct {
    allocator: Allocator,
    widget: *DiffWidget,
    original: *Controllers,
    modified: *Controllers,

    pub fn create(allocator: Allocator, widget: *DiffWidget, window: *@import("../../../../base/common/windowDispatch.zig").Queue) !DiffWidget.NativeInputServices {
        const self = try allocator.create(MultiDiffBindingServices);
        errdefer allocator.destroy(self);
        const original = try Controllers.init(allocator, widget.original_editor, widget.original_view);
        errdefer original.deinit();
        original.attachWindow(window);
        const modified = try Controllers.init(allocator, widget.modified_editor, widget.modified_view);
        errdefer modified.deinit();
        modified.attachWindow(window);
        self.* = .{ .allocator = allocator, .widget = widget, .original = original, .modified = modified };
        return self.interface();
    }
    pub fn interface(self: *MultiDiffBindingServices) DiffWidget.NativeInputServices {
        return .{
            .context = self,
            .handle_key = handleKey,
            .mouse_target = .{ .context = self, .dispatch = handleMouse, .leave = leaveMouse },
            .dispose = dispose,
        };
    }
    fn handleKey(context: *anyopaque, event: *ui.KeyEvent) !bool {
        const self: *MultiDiffBindingServices = @ptrCast(@alignCast(context));
        const controllers = if (self.widget.focused == .original) self.original else self.modified;
        try editor_input_dispatch.handleViewKey(controllers.editor, controllers.view, event, time_compat.milliTimestamp(controllers.editor.clockIo()), null);
        return true;
    }
    fn handleMouse(context: *anyopaque, side: @import("../../../../editor/browser/widget/diffEditor/diffEditorWidget.zig").Side, view: *View, event: *ui.MouseEvent) !bool {
        const self: *MultiDiffBindingServices = @ptrCast(@alignCast(context));
        const controllers = if (side == .original) self.original else self.modified;
        const other = if (side == .original) self.modified else self.original;
        if (event.kind == .move) other.hideHovers();
        return editor_input_dispatch.handleViewMouse(controllers.editor, view, event);
    }
    fn leaveMouse(context: *anyopaque) void {
        const self: *MultiDiffBindingServices = @ptrCast(@alignCast(context));
        self.original.hideHovers();
        self.modified.hideHovers();
    }
    fn dispose(context: *anyopaque) void {
        const self: *MultiDiffBindingServices = @ptrCast(@alignCast(context));
        self.original.deinit();
        self.modified.deinit();
        self.allocator.destroy(self);
    }
};

test "Tab: options, visibility and boundary sashes clear on dispose" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var input = EditorInput.init(allocator, "test.editorPaneLifecycle");
    defer input.deinit();
    var marker: u8 = 0;
    const Pane = struct {
        fn paint(_: *anyopaque, _: usize, _: usize, _: usize, _: usize) anyerror!void {}
        fn pointer(_: *anyopaque, _: usize, _: usize) anyerror!ui.Pointer {
            return .default;
        }
        fn theme(_: *anyopaque, _: ?*const @import("../../themeColors.zig").ThemeColors) void {}
        fn destroy(_: *anyopaque) void {}
        fn mouse(_: *anyopaque, _: *const ui.MouseEvent, _: bool) anyerror!bool {
            return false;
        }
    };
    const tab = try Tab.initRegisteredPane(@import("../../../../editor/standalone/browser/terminalEditorView.zig").View.createHandle, allocator, io, &input, 20, 5, "test-lifecycle", false, .{
        .context = &marker,
        .paint = Pane.paint,
        .pointer = Pane.pointer,
        .theme = Pane.theme,
        .destroy = Pane.destroy,
        .body = &@as(?*ui.Node, null),
        .mouse = Pane.mouse,
    });
    try std.testing.expect(!tab.visible);
    try std.testing.expect(tab.options == null);

    tab.setOptions(.{
        .pinned = true,
        .selection = @import("../../../../editor/common/core/selection.zig").Selection.init(1, 2, 1, 4),
    });
    try std.testing.expect(tab.options.?.pinned.?);
    try std.testing.expect(tab.interface().options != null);

    tab.setVisible(true);
    try std.testing.expect(tab.visible);
    tab.setVisible(false);
    try std.testing.expect(!tab.visible);
    tab.setVisible(true);

    tab.setBoundarySashes(.{ .top = &marker });
    try std.testing.expectEqual(@intFromPtr(&marker), @intFromPtr(tab.boundary_sashes.?.top.?));

    const Observer = struct {
        tab: *Tab,
        options_cleared: bool = false,
        visibility_cleared: bool = false,
        sashes_cleared: bool = false,

        fn onWillDispose(_: void, self: *@This()) !void {
            self.options_cleared = self.tab.options == null;
            self.visibility_cleared = !self.tab.visible;
            self.sashes_cleared = self.tab.boundary_sashes == null;
        }
    };
    var observer = Observer{ .tab = tab };
    _ = try tab.listenWillDispose(&observer, Observer.onWillDispose);

    tab.deinit();
    try std.testing.expect(observer.options_cleared);
    try std.testing.expect(observer.visibility_cleared);
    try std.testing.expect(observer.sashes_cleared);
}

test "Tab: visibility forwards to the text editor and clears on dispose" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const input = try TextResourceEditorInput.init(allocator, io, "visibility.txt", "Visibility", "one\ntwo", try std.Uri.parse("test:/visibility.txt"));
    defer input.destroy();
    const tab = try Tab.initResourceFromInput(@import("../../../../editor/standalone/browser/terminalEditorView.zig").View.createHandle, allocator, input, 20, 5);
    try tab.ensureControllers();
    try std.testing.expect(!tab.visible);
    try std.testing.expect(tab.editor.isVisible());

    tab.setVisible(true);
    try std.testing.expect(tab.visible);
    try std.testing.expect(tab.editor.isVisible());
    tab.setVisible(false);
    try std.testing.expect(!tab.visible);
    try std.testing.expect(!tab.editor.isVisible());
    tab.setVisible(true);
    try std.testing.expect(tab.editor.isVisible());

    const Observer = struct {
        tab: *Tab,
        visibility_cleared: bool = false,
        editor_hidden: bool = false,

        fn onWillDispose(_: void, self: *@This()) !void {
            self.visibility_cleared = !self.tab.visible;
            self.editor_hidden = !self.tab.editor.isVisible();
        }
    };
    var observer: Observer = .{ .tab = tab };
    _ = try tab.listenWillDispose(&observer, Observer.onWillDispose);

    tab.deinit();
    try std.testing.expect(observer.visibility_cleared);
    try std.testing.expect(observer.editor_hidden);
}
