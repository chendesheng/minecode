// Port of `src/vs/workbench/contrib/bulkEdit/browser/preview/bulkEditPane.ts`.
// The pane chrome (empty message, status line and Apply/Discard row) is a
// `ui` DOM subtree; the converted tree paints the body above the footer. Model
// selection and checked-state changes remain owned by the preview session.
const std = @import("std");
const ui = @import("ui");
const preview = @import("bulkEditPreview.zig");
const tree = @import("bulkEditTree.zig");
const ViewBody = @import("../../../../../base/browser/ui/viewBody.zig").ViewBody;
const bulk = @import("../../../../../editor/browser/services/bulkEditService.zig");
const models = @import("../../../../../editor/common/services/modelService.zig");
const resolver = @import("../../../../../editor/common/services/resolverService.zig");
const files = @import("../../../../../platform/files/common/files.zig");
const dispatch = @import("../../../../../base/common/windowDispatch.zig");
const Disposable = @import("../../../../../base/common/lifecycle.zig").IDisposable;
const contextkey = @import("../../../../../platform/contextkey/common/contextkey.zig");
const editor_service = @import("../../../../services/editor/common/editorService.zig");
const storage = @import("../../../../../platform/storage/common/storage.zig");
const dialogs = @import("../../../../../platform/dialogs/common/dialogs.zig");
const actions = @import("../../../../../platform/actions/common/actions.zig");
const menus = @import("../../../../../platform/actions/common/menuService.zig");
const context_menus = @import("../../../../../platform/contextview/browser/contextMenuService.zig");
const ThemeColors = @import("../../../../browser/themeColors.zig").ThemeColors;
const Allocator = std.mem.Allocator;

pub const BulkEditPane = struct {
    pub const ID = "refactorPreview";
    pub const Schema = "vscode-bulkeditpreview-multieditor";
    pub const title_menu_id = actions.menu_ids.BulkEditTitle;
    pub const Services = struct {
        files: files.IFileService,
        models: models.IModelService,
        text: resolver.ITextModelService,
        editors: editor_service.IEditorService,
        window: *dispatch.Queue,
        dialogs: dialogs.IDialogService,
        storage: ?storage.IStorageService = null,
        menus: *menus.MenuService,
        context_menu: context_menus.IContextMenuService,
    };
    allocator: Allocator,
    services: Services,
    /// Settling setInput also runs the contribution's finally block on
    /// cancellation, even if the caller detached its result listener.
    on_did_finish: @import("../../../../../base/common/event.zig").Emitter(void),
    session: ?*Session = null,
    group_by_file: bool = true,
    focused: bool = false,
    status: []const u8 = "",
    menu_context: ?contextkey.IContext = null,
    context_categories: ?contextkey.IContextKey = null,
    context_checked: ?contextkey.IContextKey = null,
    context_grouping: ?contextkey.IContextKey = null,
    /// The pane chrome (background, status/message and action row) is a DOM
    /// subtree alongside the tree body.
    body: ViewBody = .{},
    chrome_root: ?*ui.Node = null,

    const Session = struct {
        owner: *BulkEditPane,
        listener: bulk.PreviewListener,
        operations: *preview.BulkFileOperations,
        provider: *preview.BulkEditPreviewProvider,
        tree_view: ?*tree.BulkEditTree = null,
        tree_view_states: [2]?tree.BulkEditTree.ViewState = .{ null, null },
        ready_listener: ?usize = null,
        checked_listener: ?usize = null,
        conflict_dialog: ?dialogs.IDialogHandle = null,
        fn dispose(self: *Session) void {
            if (self.conflict_dialog) |handle| handle.cancel();
            if (self.ready_listener) |id| self.provider.on_did_ready.unlisten(id);
            if (self.checked_listener) |id| self.operations.checked.on_did_change.unlisten(id);
            if (self.tree_view) |value| value.dispose();
            for (&self.tree_view_states) |*state| if (state.*) |*value| value.deinit();
            self.provider.dispose();
            self.operations.dispose();
            self.owner.allocator.destroy(self);
        }
        fn cancel(self: *Session) void {
            if (self.owner.session == self) self.owner.finish(false, false);
        }
        fn ready(_: void, self: *Session) !void {
            self.owner.createTree(self);
        }
        fn checked(_: usize, self: *Session) !void {
            self.owner.updateContexts();
            self.owner.requestPresentation();
        }
        fn conflictClosed(context: *anyopaque, _: ?usize) void {
            const self: *Session = @ptrCast(@alignCast(context));
            self.conflict_dialog = null;
            self.owner.finish(false, true);
        }
    };

    pub const Options = struct {
        allocator: Allocator,
        window: *dispatch.Queue,
    };

    pub fn createView(accessor: @import("../../../../../platform/instantiation/common/instantiation.zig").ServicesAccessor, self: *BulkEditPane, options: Options) !void {
        self.* = init(options.allocator, .{
            .files = (try accessor.get(files.file_service_id)).*,
            .models = (try accessor.get(models.model_service_id)).*,
            .text = (try accessor.get(resolver.text_model_service_id)).*,
            .editors = (try accessor.get(editor_service.editor_service_id)).*,
            .window = options.window,
            .dialogs = (try accessor.get(dialogs.dialog_service_id)).*,
            .storage = (try accessor.get(storage.storage_service_id)).*,
            .menus = try accessor.get(menus.menu_service_id),
            .context_menu = (try accessor.get(context_menus.context_menu_service_id)).*,
        });
        errdefer self.deinit();
        try self.bindContextKeys((try accessor.get(contextkey.context_key_service_id)).*);
    }

    pub fn init(a: Allocator, services: Services) BulkEditPane {
        const grouping = if (services.storage) |value| if (value.get("refactorPreview.groupByFile", .profile, null)) |stored| !std.mem.eql(u8, stored, "false") else true else true;
        return .{ .allocator = a, .services = services, .on_did_finish = .init(a), .group_by_file = grouping };
    }
    pub fn deinit(self: *BulkEditPane) void {
        self.finish(false, true);
        self.on_did_finish.deinit();
        self.body.deinit();
        for ([_]?contextkey.IContextKey{ self.context_categories, self.context_checked, self.context_grouping }) |key| if (key) |value| value.dispose();
    }
    pub fn bindContextKeys(self: *BulkEditPane, service: contextkey.IContextKeyService) !void {
        self.menu_context = service.getContext();
        self.context_categories = try service.createKey("refactorPreview.hasCategories", .{ .boolean = false });
        self.context_checked = try service.createKey("refactorPreview.hasCheckedChanges", .{ .boolean = false });
        self.context_grouping = try service.createKey("refactorPreview.groupByFile", .{ .boolean = self.group_by_file });
        self.updateContexts();
    }
    fn updateContexts(self: *BulkEditPane) void {
        const session = self.session;
        if (self.context_categories) |key| key.set(.{ .boolean = if (session) |value| value.operations.categories.items.len > 1 else false });
        if (self.context_checked) |key| key.set(.{ .boolean = if (session) |value| value.operations.checked.checked_count > 0 else false });
        if (self.context_grouping) |key| key.set(.{ .boolean = self.group_by_file });
    }
    fn requestPresentation(self: *BulkEditPane) void {
        const element = self.body.element orelse return;
        if (ui.Window.windowOf(element.ownerDocument())) |window| window.requestPresentation();
    }

    pub fn setFocus(self: *BulkEditPane, focused: bool) void {
        self.focused = focused;
        if (self.session) |session| if (session.tree_view) |view| view.setFocus(focused);
    }
    pub fn hasInput(self: *const BulkEditPane) bool {
        return self.session != null;
    }

    pub fn setInput(self: *BulkEditPane, edits: []const bulk.ResourceEdit, listener: bulk.PreviewListener) !Disposable {
        if (self.session != null) return error.PreviewAlreadyActive;
        const operations = try preview.BulkFileOperations.create(self.allocator, self.services.files, self.services.models, edits);
        errdefer operations.dispose();
        const provider = try preview.BulkEditPreviewProvider.create(self.allocator, operations, self.services.text, self.services.models, self.services.window);
        errdefer provider.dispose();
        const session = try self.allocator.create(Session);
        errdefer self.allocator.destroy(session);
        session.* = .{ .owner = self, .listener = listener, .operations = operations, .provider = provider };
        session.ready_listener = try provider.on_did_ready.listen(session, Session.ready);
        errdefer provider.on_did_ready.unlisten(session.ready_listener.?);
        session.checked_listener = try operations.checked.on_did_change.listen(session, Session.checked);
        self.session = session;
        self.status = "Loading refactoring preview...";
        if (operations.categories.items.len < 2) self.group_by_file = true;
        self.updateContexts();
        if (provider.remaining == 0) self.createTree(session);
        self.requestPresentation();
        return Disposable.from(Session, session, Session.cancel);
    }
    fn createTree(self: *BulkEditPane, session: *Session) void {
        if (self.session != session or session.tree_view != null) return;
        if (!session.provider.ready) {
            self.status = "Unable to prepare refactoring preview";
        } else {
            session.tree_view = tree.BulkEditTree.create(self.allocator, session.operations, self.services.models, self.group_by_file) catch {
                self.status = "Unable to prepare refactoring preview";
                self.requestPresentation();
                return;
            };
            session.tree_view.?.setActivateHandler(self, activate);
            session.tree_view.?.setFocus(self.focused);
            self.status = "";
        }
        self.requestPresentation();
    }
    pub fn accept(self: *BulkEditPane) !void {
        const session = self.session orelse return;
        if (session.provider.failure != null) return;
        if (session.operations.checked.checked_count == 0) return;
        if (session.operations.conflicts) |conflicts| if (conflicts.hasConflicts()) {
            if (session.conflict_dialog != null) return;
            var scratch = std.heap.ArenaAllocator.init(self.allocator);
            defer scratch.deinit();
            const a = scratch.allocator();
            const message = if (conflicts.list().len == 1) try std.fmt.allocPrint(a, "Cannot apply refactoring because '{s}' has changed in the meantime.", .{try @import("../../../../../base/common/stdUri.zig").fsPath(conflicts.list()[0], a)}) else try std.fmt.allocPrint(a, "Cannot apply refactoring because {d} other files have changed in the meantime.", .{conflicts.list().len});
            session.conflict_dialog = try self.services.dialogs.prompt(.{ .message = message, .buttons = &.{"OK"}, .severity = .Warning }, .{ .context = session, .complete = Session.conflictClosed });
            return;
        };
        self.finish(true, true);
    }
    pub fn discard(self: *BulkEditPane) void {
        self.finish(false, true);
    }
    fn finish(self: *BulkEditPane, accepted: bool, notify: bool) void {
        const session = self.session orelse return;
        self.session = null;
        const allocator = self.allocator;
        const listener = session.listener;
        const selection: preview.BulkFileOperations.WorkspaceSelection = if (accepted) session.operations.getWorkspaceEdit(allocator) catch .{ .edits = &.{}, .owned = false } else .{ .edits = &.{}, .owned = false };
        self.updateContexts();
        self.on_did_finish.fire({}) catch {};
        session.dispose();
        self.requestPresentation();
        if (notify) listener.complete(listener.context, selection.edits);
        if (selection.owned) allocator.free(selection.edits);
    }
    pub fn toggleChecked(self: *BulkEditPane) void {
        if (self.session) |session| if (session.tree_view) |value| value.toggleChecked();
    }
    pub fn groupByFile(self: *BulkEditPane) !void {
        try self.setGrouping(true);
    }
    pub fn groupByType(self: *BulkEditPane) !void {
        try self.setGrouping(false);
    }
    pub fn toggleGrouping(self: *BulkEditPane) !void {
        if (self.session == null or self.session.?.tree_view == null) return;
        try self.setGrouping(!self.group_by_file);
    }

    fn setGrouping(self: *BulkEditPane, by_file: bool) !void {
        if (self.group_by_file == by_file) return;
        if (self.session) |session| if (session.tree_view) |value| {
            const old_index = @intFromBool(self.group_by_file);
            const old_state = try value.getViewState();
            if (session.tree_view_states[old_index]) |*saved| saved.deinit();
            session.tree_view_states[old_index] = old_state;
            const new_index = @intFromBool(by_file);
            try value.setGrouping(by_file, if (session.tree_view_states[new_index]) |*saved| saved else null);
        };
        self.group_by_file = by_file;
        if (self.services.storage) |service| try service.store("refactorPreview.groupByFile", .{ .boolean = by_file }, .profile, .user);
        self.updateContexts();
        self.requestPresentation();
    }
    fn activate(context: ?*anyopaque, element: *tree.Element) void {
        const self: *BulkEditPane = @ptrCast(@alignCast(context orelse return));
        self.openElement(element) catch |err| {
            std.log.warn("Unable to open refactoring preview: {s}", .{@errorName(err)});
            self.status = "Unable to open refactoring preview";
            self.requestPresentation();
        };
    }
    fn openElement(self: *BulkEditPane, element: *tree.Element) !void {
        const session = self.session orelse return;
        const selected = element.fileOperation() orelse return;
        const operation = for (session.operations.file_operations.items) |item| {
            if (std.mem.eql(u8, item.key, selected.key)) break item;
        } else return;
        const resource = session.provider.resourceFor(operation) orelse return;
        const resources = try session.provider.resources(self.allocator);
        defer self.allocator.free(resources);
        try self.services.editors.openMultiDiffResources(.{ .multiDiffSource = .{ .scheme = Schema, .path = .{ .raw = "" } }, .label = "Refactor Preview", .resources = resources, .isTransient = true, .options = .{ .viewState = .{ .revealData = .{ .resource = .{ .original = resource.original, .modified = resource.modified }, .range = element.range() } } } });
    }
    /// Builds the pane chrome as DOM (`content` root plus the message/status
    /// span and the buttons row), paints it, then lets the converted tree
    /// paint its own body into the rows above the footer.
    pub fn render(self: *BulkEditPane, rect: ui.Rect, focused: bool, palette: ?*const ThemeColors) void {
        const height = rect.h.snap();
        const width = rect.w.snap();
        const x = rect.x.snap();
        const y = rect.y.snap();
        if (height == 0 or width == 0) return;
        const bg: ui.Color = if (palette) |colors| colors.color("editor.background", .{ 30, 30, 33 }) else .{ .r = 30, .g = 30, .b = 33 };
        const fg: ui.Color = if (palette) |colors| colors.color("editor.foreground", .{ 204, 204, 204 }) else .{ .r = 204, .g = 204, .b = 204 };
        self.renderDomChrome(x, y, width, height, fg, bg, palette) catch |err| {
            std.log.scoped(.bulk_edit).err("bulk edit pane render failed: {s}", .{@errorName(err)});
        };
        const session = self.session orelse return;
        if (session.tree_view) |view| {
            view.body.mountWithListener(self.body.element orelse return, .{
                .context = self,
                .mouse_down = onTreeMouse,
                .mouse_up = onTreeMouse,
                .mouse_move = onTreeMouse,
                .wheel = onTreeMouse,
            }) catch return;
            view.render(ui.Rect.fromFloats(rect.floatX(), rect.floatY(), rect.floatW(), @max(0, rect.floatH() - 1)), focused, palette) catch |err| {
                std.log.scoped(.bulk_edit).err("bulk edit tree render failed: {s}", .{@errorName(err)});
            };
        }
    }

    fn renderDomChrome(
        self: *BulkEditPane,
        x: usize,
        y: usize,
        width: usize,
        height: usize,
        fg: ui.Color,
        bg: ui.Color,
        palette: ?*const ThemeColors,
    ) !void {
        const root = try self.body.layout(x, y, width, height, bg);
        const doc = root.ownerDocument();
        const chrome = if (self.chrome_root) |existing|
            if (existing.ownerDocument() == doc) existing else blk: {
                const node = try doc.createElement(.div);
                _ = try root.appendChild(node);
                self.chrome_root = node;
                break :blk node;
            }
        else blk: {
            const node = try doc.createElement(.div);
            _ = try root.appendChild(node);
            self.chrome_root = node;
            break :blk node;
        };
        try chrome.setStyle(.{
            .position = .absolute,
            .left = .{ .cells = 0 },
            .top = .{ .cells = 0 },
            .width = .{ .percent = 100 },
            .height = .{ .percent = 100 },
            .display = .flex,
            .flex_direction = .column,
            .padding = .{ .left = 1 },
            .pointer_events = .none,
        });
        chrome.clearChildren();
        if (self.session) |session| {
            if (session.tree_view == null) {
                try appendStatusLine(doc, chrome, self.status, fg);
            }
            const footer = try doc.createElement(.div);
            try footer.setStyle(.{
                .display = .flex,
                .align_items = .center,
                .gap = .{ .column = 2 },
                .height = .{ .cells = 1 },
                .margin = .{ .top = .auto },
                .pointer_events = .none,
            });
            _ = try chrome.appendChild(footer);
            const enabled = session.operations.checked.checked_count > 0 and session.provider.failure == null;
            const button_bg: ui.Color = if (palette) |colors| colors.color("button.background", .{ 0, 122, 204 }) else .{ .r = 0, .g = 122, .b = 204 };
            try appendActionButton(doc, footer, self, true, " Apply ", fg, button_bg, !enabled);
            try appendActionButton(doc, footer, self, false, " Discard ", fg, null, false);
        } else {
            try appendStatusLine(doc, chrome, "Invoke a refactoring to preview changes.", fg);
        }
    }

    fn showContextMenu(self: *BulkEditPane, anchor: context_menus.Anchor) !void {
        const Context = struct {
            fn run(_: *@This(), _: []const u8) !void {}
        };
        const menu = try context_menus.Menu.init(self.allocator, Context{}, Context.run);
        errdefer menu.deinit();
        try menu.appendMenuActions(self.services.menus, actions.menu_ids.BulkEditContext, self.menu_context orelse return error.NoContextKeys, false);
        try self.services.context_menu.showContextMenu(menu, anchor);
    }

    pub fn mount(self: *BulkEditPane, parent: *ui.Node) !void {
        try self.body.mountWithListener(parent, .{ .context = self, .key_down = onKeyDown });
    }

    fn onKeyDown(ctx: ?*anyopaque, event: *ui.KeyEvent) void {
        const self: *BulkEditPane = @ptrCast(@alignCast(ctx.?));
        if (event.default_prevented) return;
        if (self.handleKey(event)) {
            event.preventDefault();
            event.stopPropagation();
        }
    }

    pub fn handleKey(self: *BulkEditPane, event: *const ui.KeyEvent) bool {
        const session = self.session orelse return false;
        if (event.key == .f10 and event.mods.shift) {
            if (session.tree_view) |value| if (value.selectedAnchor()) |anchor| self.showContextMenu(anchor) catch {};
            return true;
        }
        if (event.key == .enter and event.mods.ctrl) {
            self.accept() catch {};
            return true;
        }
        return if (session.tree_view) |value| value.handleKey(event) else false;
    }
    fn onTreeMouse(context: ?*anyopaque, event: *ui.MouseEvent) void {
        const self: *BulkEditPane = @ptrCast(@alignCast(context.?));
        const session = self.session orelse return;
        const tree_view = session.tree_view orelse return;
        if (event.kind == .down and event.button == .right) {
            if (tree_view.selectElementAt(event)) self.showContextMenu(.mouse(event)) catch {};
        } else if (!tree_view.handleMouse(event)) return;
        event.preventDefault();
        event.stopPropagation();
    }

    fn onButtonClick(context: ?*anyopaque, event: *ui.MouseEvent) void {
        const self: *BulkEditPane = @ptrCast(@alignCast(context.?));
        const button = event.current_target.?;
        event.preventDefault();
        event.stopPropagation();
        if (button.isDisabled()) return;
        if (std.mem.eql(u8, button.getAttribute("id").?, "refactorPreview.apply")) {
            self.accept() catch {};
        } else self.discard();
    }
};

fn appendStatusLine(doc: *ui.Document, parent: *ui.Node, text: []const u8, color: ui.Color) !void {
    if (text.len == 0) return;
    const span = try doc.createElement(.span);
    try span.setStyle(.{
        .height = .{ .cells = 1 },
        .white_space = .pre,
        .overflow = .hidden,
        .text_overflow = .ellipsis,
        .color = color,
    });
    _ = try span.appendText(text);
    _ = try parent.appendChild(span);
}

fn appendActionButton(
    doc: *ui.Document,
    parent: *ui.Node,
    pane: *BulkEditPane,
    apply: bool,
    text: []const u8,
    color: ui.Color,
    background: ?ui.Color,
    dim: bool,
) !void {
    const button = try doc.createElement(.button);
    try button.setAttribute("id", if (apply) "refactorPreview.apply" else "refactorPreview.discard");
    try button.setDisabled(dim);
    try button.addEventListener(.{ .context = pane, .click = BulkEditPane.onButtonClick });
    try button.setStyle(.{
        .flex_shrink = 0,
        .height = .{ .cells = 1 },
        .white_space = .pre,
        .overflow = .hidden,
        .pointer = if (!dim) .pointer else null,
        .pointer_events = .auto,
        .color = color,
        .background = background,
        .dim = dim,
    });
    _ = try button.appendText(text);
    _ = try parent.appendChild(button);
}
