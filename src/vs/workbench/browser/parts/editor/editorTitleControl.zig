// Port of the EditorTitleControl menu/toolbar ownership in
// src/vs/workbench/browser/parts/editor/editorTitleControl.ts.
// The terminal draws the primary icon actions and overflow in one title row.
// The retained menu observes registry/context events; the group binds the
// active control and listens to the mounted model for ResourceContextKey
// language changes. Text-backed preview panes keep the model across a switch.
const TextModel = @import("../../../../editor/common/model/textModel.zig").TextModel;
const LanguageChanged = @import("../../../../editor/common/textModelEvents.zig").ModelLanguageChangedEvent;
const std = @import("std");
const codicons = @import("../../../../base/common/codicons.zig");
const icon_presentation = @import("../../../../platform/theme/common/iconPresentation.zig");
const action_mod = @import("../../../../base/common/actions.zig");
const contextkey = @import("../../../../platform/contextkey/common/contextkey.zig");
const actions = @import("../../../../platform/actions/common/actions.zig");
const menus = @import("../../../../platform/actions/common/menuService.zig");
const context_menus = @import("../../../../platform/contextview/browser/contextMenuService.zig");
const View = @import("../../../../editor/browser/widget/codeEditor/terminalEditorView.zig").IEditorView;
const DiffWidget = @import("../../../../editor/browser/widget/diffEditor/diffEditorWidget.zig").DiffEditorWidget;
const event_mod = @import("../../../../base/common/event.zig");

/// Type-erased view of the multi-diff editor owned by the workbench. The
/// browser title control reads context keys through this bundle so it does
/// not name the contribution's pane, widget or file-list types.
pub const MultiDiffView = struct {
    context: *anyopaque,
    changed: *event_mod.Emitter(void),
    pane_id: []const u8,
    active_control: *const fn (*anyopaque) ?*DiffWidget,
    get_context_key: *const fn (*anyopaque, []const u8) ?contextkey.ContextKeyValue,
    all_collapsed: *const fn (*anyopaque) bool,
    render_side_by_side: *const fn (*anyopaque) ?bool,
    file_list_available: *const fn (*anyopaque) bool,
    file_list_enabled: *const fn (*anyopaque) bool,
    file_list_visible: *const fn (*anyopaque) bool,
    file_list_focused: *const fn (*anyopaque) bool,
    file_list_view_mode: *const fn (*anyopaque) []const u8,
    file_list_position: *const fn (*anyopaque) []const u8,
};

pub const Host = struct {
    menus: *menus.MenuService,
    context_keys: *const contextkey.IContextKeyService,
    window: *@import("ui").Window,
    request_update: ?*const fn (context: *anyopaque) void = null,
    update_context: ?*anyopaque = null,
};

/// EditorPane.getActionViewItem may supply a dropdown alongside a primary
/// menu action. Resolve its items on open so current profiles are used.
pub const DropdownWithPrimaryAction = struct {
    action_id: []const u8,
    context: *anyopaque,
    show: *const fn (*anyopaque, @import("../../../common/editor.zig").GroupIdentifier, context_menus.IContextMenuService, context_menus.Anchor) anyerror!void,
};

pub const ToolbarHit = struct {
    dropdown_start: ?usize = null,
    start: usize,
    end: usize,
    id: []const u8,
    enabled: bool,
    include_navigation: bool = false,
};

pub const overflow_id = "editorTitle.overflow";

/// MultiEditorTabsControl.tabLabels belongs to one group. The terminal
/// title control owns the strings across presentations. EditorInput names
/// and descriptions can be released before the next label notification.
pub const TabLabels = struct {
    pub const Label = struct {
        name: []const u8,
        description: []const u8 = "",
        resource: @import("../../labels.zig").ResourceLabel = .{},
    };
    arena: std.heap.ArenaAllocator,
    items: []Label,
};

pub const EditorTitleControl = struct {
    allocator: std.mem.Allocator,
    host: ?Host = null,
    label_format: @import("../../../common/editor.zig").LabelFormat = .default,
    tab_labels: ?TabLabels = null,
    // The terminal shares tab listeners across groups. Keep the selection
    // anchor on the group title, independent of tab labels and drag capture.
    last_single_select_selected_editor: ?*@import("../../../common/editor/editorInput.zig").EditorInput = null,

    menu: ?*menus.Menu = null,
    text: ?struct { model: *TextModel, listener: usize, custom_id: ?[]const u8 } = null,
    webview_id: ?[]const u8 = null,
    custom_editor_id: ?[]const u8 = null,
    pane_id: ?[]const u8 = null,
    resource_scheme: ?[]const u8 = null,
    resource_extname: ?[]const u8 = null,
    widget: ?*DiffWidget = null,
    multi_view: ?MultiDiffView = null,
    widget_listener: ?@import("../../../../base/common/event.zig").SignalSubscription = null,
    focused_side_listener: ?@import("../../../../base/common/event.zig").SignalSubscription = null,

    pub fn clearTabLabels(self: *EditorTitleControl) void {
        if (self.tab_labels) |*labels| labels.arena.deinit();
        self.tab_labels = null;
    }

    pub fn createMenu(self: *EditorTitleControl) !void {
        if (self.menu != null) return;
        const host = self.host orelse return;
        const menu = try host.menus.createMenu(self.allocator, actions.menu_ids.EditorTitle, self.context());
        errdefer {
            menu.deinit();
            self.allocator.destroy(menu);
        }
        _ = try menu.onDidChange.listenSignal(self, onMenuChanged);
        self.menu = menu;
    }

    pub fn deinit(self: *EditorTitleControl) void {
        self.clearTabLabels();
        self.clearEditorActions();
        self.host = null;
    }

    pub fn clearEditorActions(self: *EditorTitleControl) void {
        self.detachWidget();
        if (self.menu) |menu| {
            menu.deinit();
            self.allocator.destroy(menu);
        }
        self.menu = null;
    }

    fn detachWidget(self: *EditorTitleControl) void {
        if (self.text) |text| text.model.removeDidChangeLanguageListener(text.listener);
        self.text = null;
        self.webview_id = null;
        self.custom_editor_id = null;
        self.pane_id = null;
        self.resource_scheme = null;
        self.resource_extname = null;
        if (self.widget_listener) |listener| listener.dispose();
        self.widget_listener = null;
        if (self.focused_side_listener) |listener| listener.dispose();
        self.focused_side_listener = null;
        self.widget = null;
        self.multi_view = null;
    }

    pub fn setActiveText(self: *EditorTitleControl, model: *TextModel, custom_id: ?[]const u8) !void {
        if (self.menu == null) return;
        self.detachWidget();
        self.resource_scheme = model.uri().scheme;
        self.resource_extname = @import("../../../common/contextkeys.zig").ResourceContextKey.extnameFromUri(model.uri());
        self.text = .{ .model = model, .listener = try model.listenDidChangeLanguage(self, onLanguageChanged), .custom_id = custom_id };
        try self.refresh();
    }

    fn onLanguageChanged(_: LanguageChanged, self: *EditorTitleControl) !void {
        try self.refresh();
    }

    pub fn setActiveWebview(self: *EditorTitleControl, id: ?[]const u8) !void {
        if (self.menu == null) return;
        self.detachWidget();
        self.webview_id = id;
        try self.refresh();
    }

    pub fn setActiveEditor(self: *EditorTitleControl, widget: ?*DiffWidget, pane_id: ?[]const u8, input: *@import("../../../common/editor/editorInput.zig").EditorInput) !void {
        if (self.menu == null) return;
        self.detachWidget();
        self.pane_id = pane_id;
        self.custom_editor_id = if (input.resource != null) input.custom_editor_view_type else null;
        const resource_keys = @import("../../../common/contextkeys.zig").ResourceContextKey;
        self.resource_scheme = resource_keys.scheme(input);
        self.resource_extname = resource_keys.extname(input);
        if (widget) |value| {
            self.widget = value;
            errdefer self.detachWidget();
            self.widget_listener = try value.on_did_change_context.listenSignal(self, onWidgetChanged);
            self.focused_side_listener = try value.on_did_change_focused_side.listenSignal(self, onWidgetChanged);
        }
        try self.refresh();
    }

    pub fn setActiveMultiDiff(self: *EditorTitleControl, view: MultiDiffView) !void {
        if (self.menu == null) return;
        if (self.multi_view) |current| {
            if (current.context == view.context) return;
        }
        self.detachWidget();
        self.multi_view = view;
        self.widget_listener = try view.changed.listenSignal(self, onWidgetChanged);
        try self.refresh();
    }

    fn onWidgetChanged(self: *EditorTitleControl) !void {
        try self.refresh();
    }

    fn refresh(self: *EditorTitleControl) !void {
        if (self.menu) |menu| try menu.refresh();
        try onMenuChanged(self);
    }

    /// MultiEditorTabsControl.updateEditorLabel batches all labels because
    /// duplicate descriptions depend on the whole group. The window's
    /// presentation request coalesces the same-turn changes before
    /// computeTabLabels and the active tab layout in renderGroup.
    pub fn updateEditorLabel(self: *EditorTitleControl, _: *@import("../../../common/editor/editorInput.zig").EditorInput) void {
        self.clearTabLabels();
        self.requestUpdate();
    }

    fn onMenuChanged(self: *EditorTitleControl) !void {
        self.requestUpdate();
    }

    fn requestUpdate(self: *EditorTitleControl) void {
        const host = self.host orelse return;
        if (host.request_update) |update| {
            update(host.update_context orelse return);
            return;
        }
        host.window.requestPresentation();
    }

    fn context(self: *EditorTitleControl) contextkey.IContext {
        return self.host.?.context_keys.getContext().overlay(self, getValue);
    }

    fn getValue(ptr: *anyopaque, key: []const u8) contextkey.ContextKeyValue {
        const self: *EditorTitleControl = @ptrCast(@alignCast(ptr));
        const multi_view = self.multi_view;
        const widget = self.widget orelse if (multi_view) |view| view.active_control(view.context) else null;
        if (std.mem.eql(u8, key, "isInDiffEditor") or std.mem.eql(u8, key, "inDiffEditor")) return .{ .boolean = self.widget != null or multi_view != null };
        for ([_][]const u8{ "textCompareEditorActive", "activeCompareEditorCanSwap" }) |name| {
            if (std.mem.eql(u8, key, name)) return .{ .boolean = self.widget != null };
        }
        if (std.mem.eql(u8, key, "activeWebviewPanelId")) return .{ .string = self.webview_id orelse "" };
        if (std.mem.eql(u8, key, "activeCustomEditorId")) return .{ .string = if (self.text) |text| text.custom_id orelse "" else self.custom_editor_id orelse "" };
        if (std.mem.eql(u8, key, "resourceScheme")) return .{ .string = self.resource_scheme orelse return .undefined_value };
        if (std.mem.eql(u8, key, "resourceExtname")) return .{ .string = self.resource_extname orelse return .undefined_value };
        if (std.mem.eql(u8, key, "resourceLangId")) return .{ .string = if (self.text) |text| text.model.getLanguageId() else "" };
        if (std.mem.eql(u8, key, "editorLangId")) {
            const text = self.text orelse return .undefined_value;
            return if (text.custom_id == null) .{ .string = text.model.getLanguageId() } else .undefined_value;
        }
        if (std.mem.eql(u8, key, "activeEditor")) {
            if (self.text) |text| return .{ .string = text.custom_id orelse "workbench.editors.files.textFileEditor" };
            if (multi_view) |view| return .{ .string = view.pane_id };
            return .{ .string = self.pane_id orelse "" };
        }
        if (std.mem.eql(u8, key, "inMultiDiffEditor")) return .{ .boolean = multi_view != null };
        if (std.mem.eql(u8, key, "multiDiffEditorAllCollapsed")) return .{ .boolean = if (multi_view) |view| view.all_collapsed(view.context) else false };
        if (std.mem.eql(u8, key, "multiDiffEditorRenderSideBySide")) return .{ .boolean = if (multi_view) |view| view.render_side_by_side(view.context) orelse true else true };
        if (std.mem.eql(u8, key, "multiDiffEditorFileListAvailable")) return .{ .boolean = if (multi_view) |view| view.file_list_available(view.context) else false };
        if (std.mem.eql(u8, key, "multiDiffEditorFileListEnabled")) return .{ .boolean = if (multi_view) |view| view.file_list_enabled(view.context) else false };
        if (std.mem.eql(u8, key, "multiDiffEditorFileListVisible")) return .{ .boolean = if (multi_view) |view| view.file_list_visible(view.context) else false };
        if (std.mem.eql(u8, key, "multiDiffEditorFileListFocus")) return .{ .boolean = if (multi_view) |view| view.file_list_focused(view.context) else false };
        if (std.mem.eql(u8, key, "multiDiffEditorFileListViewMode")) return .{ .string = if (multi_view) |view| view.file_list_view_mode(view.context) else "list" };
        if (std.mem.eql(u8, key, "multiDiffEditorFileListPosition")) return .{ .string = if (multi_view) |view| view.file_list_position(view.context) else "right" };
        if (std.mem.eql(u8, key, "diffEditorHasChanges")) return .{ .boolean = if (widget) |value| value.context_state.has_changes else false };
        if (std.mem.eql(u8, key, "accessibleDiffViewerVisible")) return .{ .boolean = if (widget) |value| value.context_state.accessible_viewer_visible else false };
        if (std.mem.eql(u8, key, "diffEditorInlineMode")) return .{ .boolean = if (widget) |value| value.context_state.inline_mode else false };
        if (std.mem.eql(u8, key, "diffEditorAutomaticRenderSideBySide")) return .{ .boolean = if (widget) |value| value.context_state.automatic_side_by_side else true };
        if (std.mem.eql(u8, key, "diffEditorTemporaryInlineMode")) return .{ .boolean = if (widget) |value| value.context_state.temporary_inline_mode else false };
        if (widget) |value| {
            if (std.mem.eql(u8, key, "isInDiffRightEditor")) return .{ .boolean = value.focused == .modified };
            if (std.mem.eql(u8, key, "isEmbeddedDiffEditor")) return .{ .boolean = value.interface().is_embedded };
            const state = value.context_state;
            if (std.mem.eql(u8, key, "config.diffEditor.renderSideBySide")) return .{ .boolean = state.render_side_by_side };
            if (std.mem.eql(u8, key, "config.diffEditor.useInlineViewWhenSpaceIsLimited")) return .{ .boolean = state.auto_inline };
            if (std.mem.eql(u8, key, "config.diffEditor.ignoreTrimWhitespace")) return .{ .boolean = state.ignore_whitespace };
            if (std.mem.eql(u8, key, "config.diffEditor.experimental.showMoves")) return .{ .boolean = state.show_moves };
            if (std.mem.eql(u8, key, "config.diffEditor.hideUnchangedRegions.enabled")) return .{ .boolean = state.hide_unchanged };
        }
        if (multi_view) |view| if (view.get_context_key(view.context, key)) |value| return value;
        const host = self.host orelse return .undefined_value;
        return host.context_keys.getContextKeyValue(key);
    }

    pub fn primaryActions(self: *const EditorTitleControl) []const action_mod.IAction {
        const menu = self.menu orelse return &.{};
        for (menu.getActions()) |group| {
            if (std.mem.eql(u8, group.id, "navigation")) return group.actions;
        }
        return &.{};
    }

    pub fn hasSecondaryActions(self: *const EditorTitleControl) bool {
        const menu = self.menu orelse return false;
        for (menu.getActions()) |group| {
            if (!std.mem.eql(u8, group.id, "navigation") and group.actions.len > 0) return true;
        }
        return false;
    }

    pub fn actionVisible(action: action_mod.IAction) bool {
        return if (menus.MenuItemAction.from(action)) |item| !item.hidden else true;
    }

    pub fn glyphIcon(action: action_mod.IAction) icon_presentation.Icon {
        const icon = if (menus.MenuItemAction.from(action)) |item| item.item.icon orelse "" else action.cssClass() orelse "";
        if (std.mem.eql(u8, icon, "plus")) return icon_presentation.codicon(codicons.Codicon.add, "+");
        if (std.mem.eql(u8, icon, "diff-editor-previous-change")) return icon_presentation.codicon(codicons.Codicon.arrowUp, "↑");
        if (std.mem.eql(u8, icon, "diff-editor-next-change")) return icon_presentation.codicon(codicons.Codicon.arrowDown, "↓");
        if (std.mem.eql(u8, icon, "arrow-swap")) return icon_presentation.codicon(codicons.Codicon.arrowSwap, "↔");
        if (std.mem.eql(u8, icon, "diff-editor-toggle-whitespace")) return icon_presentation.codicon(codicons.Codicon.whitespace, "␣");
        if (std.mem.eql(u8, icon, "open-preview")) return icon_presentation.codicon(codicons.Codicon.openPreview, "◫⌕");
        if (std.mem.eql(u8, icon, "search-refresh")) return icon_presentation.codicon(codicons.Codicon.refresh, "↻");
        if (std.mem.eql(u8, icon, "go-to-file")) return icon_presentation.codicon(codicons.Codicon.goToFile, "⇥");
        if (std.mem.eql(u8, icon, "preview")) return icon_presentation.codicon(codicons.Codicon.preview, "◫");
        if (std.mem.eql(u8, icon, "file-code")) return icon_presentation.codicon(codicons.Codicon.fileCode, "<>");
        if (std.mem.eql(u8, icon, "map")) return icon_presentation.codicon(codicons.Codicon.map, "▤");
        if (std.mem.eql(u8, icon, "arrow-up")) return icon_presentation.codicon(codicons.Codicon.arrowUp, "↑");
        if (std.mem.eql(u8, icon, "arrow-down")) return icon_presentation.codicon(codicons.Codicon.arrowDown, "↓");
        if (std.mem.eql(u8, icon, "collapse-all")) return icon_presentation.codicon(codicons.Codicon.collapseAll, "⊟");
        if (std.mem.eql(u8, icon, "expand-all")) return icon_presentation.codicon(codicons.Codicon.expandAll, "⊞");
        if (std.mem.eql(u8, icon, "list-flat")) return icon_presentation.codicon(codicons.Codicon.listFlat, "≡");
        if (std.mem.eql(u8, icon, "word-wrap")) return icon_presentation.codicon(codicons.Codicon.wordWrap, "↩");
        return icon_presentation.codicon(codicons.Codicon.circleSmallFilled, "•");
    }

    pub fn glyph(action: action_mod.IAction) u21 {
        const value = glyphIcon(action);
        if (value.nerd) |artwork| if (artwork.len == 1) {
            const decoded = @import("../../../../base/browser/ui/domText.zig").decodeAt(artwork, 0);
            return decoded.cp;
        };
        return @import("../../../../base/browser/ui/domText.zig").decodeAt(value.fallback, 0).cp;
    }

    pub fn hitAt(hits: []const ToolbarHit, column: usize) ?ToolbarHit {
        for (hits) |hit| {
            if (column >= hit.start and column < hit.end) return hit;
        }
        return null;
    }

    pub fn runAction(self: *EditorTitleControl, hit: ToolbarHit, service: context_menus.IContextMenuService, anchor: context_menus.Anchor, alternate: bool) !void {
        if (!hit.enabled) return;
        if (std.mem.eql(u8, hit.id, overflow_id)) {
            const host = self.host orelse return;
            const Context = struct {
                fn run(_: *@This(), _: []const u8) !void {}
            };
            const menu = try context_menus.Menu.init(self.allocator, Context{}, Context.run);
            errdefer menu.deinit();
            try menu.appendMenuActions(host.menus, actions.menu_ids.EditorTitle, self.context(), !hit.include_navigation);
            try service.showContextMenu(menu, anchor);
            return;
        }
        for (self.primaryActions()) |action| {
            if (!std.mem.eql(u8, action.id(), hit.id)) continue;
            // MenuEntryActionViewItem selects the enabled alternate action
            // on Alt or Shift over the button. Terminal modifiers arrive on click.
            if (alternate) {
                if (action.alt) |alt| if (alt.enabled()) return alt.execute(null);
            }
            if (action.enabled()) try action.execute(null);
            return;
        }
    }
};
