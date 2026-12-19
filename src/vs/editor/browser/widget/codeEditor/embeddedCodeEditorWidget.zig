// Port of `src/vs/editor/browser/widget/codeEditor/embeddedCodeEditorWidget.ts`.
//
// Terminal adaptation: the embedded widget owns a mounted terminal view of its
// own and inherits the parent editor's options and theme, like the browser
// widget. The reference widget mounts this view inside its peek body.
const std = @import("std");
const ui = @import("ui");
const widget = @import("codeEditorWidgetTerminal.zig");
const Editor = widget.Editor;
const editor_view = @import("terminalEditorView.zig");
const ViewBinding = editor_view.ViewBinding;
const IEditorView = editor_view.IEditorView;
const editor_input = @import("codeEditorWidgetTerminalInput.zig");
const ConfigurationChangedEvent = @import("../../../common/config/editorOptions.zig").ConfigurationChangedEvent;
const time_compat = @import("../../../../base/common/timeCompat.zig");

pub const EmbeddedCodeEditorWidget = struct {
    allocator: std.mem.Allocator,
    editor: *Editor,
    view: ?*IEditorView = null,
    configuration: usize = 0,
    width: usize,
    height: usize,

    pub fn init(parent: *Editor, width: usize, height: usize) !@This() {
        const allocator = parent.allocator;
        const child = try Editor.createDetached(allocator, parent.clockIo(), width, height, .{
            .embedded_parent = parent,
            .window = parent.window_queue,
            .contributions = if (parent.install_contributions) |installer| .{ .custom = installer } else .registered,
        });
        errdefer {
            child.deinit();
            allocator.destroy(child);
        }
        child.contribution_options = parent.contribution_options;
        child.read_only = parent.read_only;
        child.setStatusRow(false);
        if (parent.hasModel()) try child.setModel(parent.document);
        if (parent.code_editor_service) |service| try child.attachCodeEditorService(service, parent.contribution_services);
        child.attachLanguageServices(parent.language_features, parent.marker_service, parent.marker_decorations);
        if (parent.window_queue) |queue| child.attachContributionWindow(queue);

        const factory = ViewBinding.factory(parent) orelse @import("../../../standalone/browser/terminalEditorView.zig").View.createWorkbenchHandle;
        const view = try factory(allocator, child);
        errdefer view.deinit();
        try ViewBinding.setView(child, view);
        errdefer ViewBinding.setView(child, null) catch {};
        try view.setStatusBarVisible(false);
        if (ViewBinding.currentView(parent)) |parent_view| {
            view.inheritEmbeddedOptions(parent_view.terminal_view_host);
            view.setThemeColors(parent_view.themeColors());
        }
        view.applySubEditorOptionOverrides(false, false, false);
        view.setTopInset(0);

        const listener = try parent.on_did_change_configuration.listen(child, configurationChanged);
        return .{
            .allocator = allocator,
            .editor = child,
            .view = view,
            .configuration = listener,
            .width = width,
            .height = height,
        };
    }

    fn configurationChanged(e: ConfigurationChangedEvent, child: *Editor) !void {
        const parent = child.embedded_parent.?;
        child.contribution_options = parent.contribution_options;
        if (ViewBinding.currentView(parent)) |parent_view| {
            if (ViewBinding.currentView(child)) |child_view| {
                child_view.inheritEmbeddedOptions(parent_view.terminal_view_host);
                child_view.setThemeColors(parent_view.themeColors());
                child_view.invalidate();
            }
        }
        try child.on_did_change_configuration.fire(e);
    }

    pub fn getParentEditor(self: @This()) *Editor {
        return self.editor.embedded_parent.?;
    }

    pub fn mount(self: *@This(), node: *ui.Node, x: usize, y: usize, width: usize, height: usize) !void {
        const view = self.view orelse return;
        const next_width = @max(width, 1);
        const next_height = @max(height, 1);
        if (self.width != next_width or self.height != next_height) {
            self.width = next_width;
            self.height = next_height;
            self.editor.setViewport(next_width, next_height);
            view.setTopInset(0);
        }
        view.mountInto(node, x, y, 0) catch |err| return err;
        try view.paint();
    }

    pub fn unmount(self: *@This()) void {
        if (self.view) |view| view.unmountSurface();
    }

    pub fn isMounted(self: *const @This()) bool {
        return if (self.view) |view| view.isMounted() else false;
    }

    pub fn focusEditor(self: *@This()) void {
        if (self.view) |view| view.focusEditor();
    }

    pub fn setFocused(self: *@This(), focused: bool) void {
        if (self.view) |view| _ = view.setFocused(focused);
    }

    pub fn hasTextFocus(self: *const @This()) bool {
        return self.editor.hasTextFocus();
    }

    pub fn hasWidgetFocus(self: *const @This()) bool {
        return if (self.view) |view| view.hasWidgetFocus() else false;
    }

    pub fn handleKey(self: *@This(), event: *ui.KeyEvent) void {
        const view = self.view orelse return;
        editor_input.handleViewKey(self.editor, view, event, time_compat.milliTimestamp(self.editor.clockIo()), event.*) catch {};
    }

    pub fn dispatchMouse(self: *@This(), event: *ui.MouseEvent) !bool {
        const view = self.view orelse return false;
        return view.dispatchMouse(event);
    }

    pub fn pointerAt(self: *const @This(), x: usize, y: usize) !ui.Pointer {
        const view = self.view orelse return .default;
        return view.pointerAt(x, y);
    }

    pub fn invalidate(self: *@This()) void {
        if (self.view) |view| view.invalidate();
    }

    pub fn paint(self: *@This()) void {
        if (self.view) |view| view.paint() catch {};
    }

    pub fn deinit(self: *@This()) void {
        const parent = self.getParentEditor();
        parent.on_did_change_configuration.unlisten(self.configuration);
        if (self.view) |view| {
            if (view.isMounted()) view.unmountSurface();
            ViewBinding.setView(self.editor, null) catch {};
            view.deinit();
            self.view = null;
        }
        const allocator = self.editor.allocator;
        self.editor.deinit();
        allocator.destroy(self.editor);
    }
};
