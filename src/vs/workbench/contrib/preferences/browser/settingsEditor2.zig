// Port of `src/vs/workbench/contrib/preferences/browser/settingsEditor2.ts`.
// The terminal replaces the browser split view and list delegates with cell
// geometry. The category navigator, search results and non-collapsible list
// have separate selection and visibility. Category counts stay visible while
// browsing as well as searching in the terminal. Structured values use terminal
// list/object editors and default settings use a read-only JSONC pane. Focus
// restoration follows upstream SettingsEditor2.focus; the shared settings body
// stands in for the browser settings-tree and table-of-contents focus targets.
const std = @import("std");
const support_sort = @import("../../../../../support/sort.zig");
const workspace_config = @import("../../../services/configuration/common/configuration.zig");
const Allocator = std.mem.Allocator;
const ui = @import("ui");
const theme_colors = @import("../../../browser/themeColors.zig");
const preferences = @import("../../../services/preferences/common/preferences.zig");
const commands = @import("../common/preferences.zig");
const icons = @import("preferencesIcons.zig");
const FilterDropdown = @import("settingsSearchMenu.zig").SettingsSearchFilterDropdownMenuActionViewItem;
const preferencesModels = @import("../../../services/preferences/common/preferencesModels.zig");
const preferencesEditorInput = @import("../../../services/preferences/common/preferencesEditorInput.zig");
const treeModels = @import("./settingsTreeModels.zig");
const TOCTree = @import("./tocTree.zig").TOCTree;
const row_colors = @import("../common/settingsEditorColorRegistry.zig");
const settingsCss = @import("media/settingsEditor2_css.zig");
const Toggle = @import("../../../../base/browser/ui/toggle/toggle.zig").Toggle;
const settingsTree = @import("./settingsTree.zig");
const Row = settingsTree.Row;
const markdown = @import("../../../../editor/common/markdown/markdownTerminalRenderer.zig");
const windowDispatch = @import("../../../../base/common/windowDispatch.zig");
const contextMenuHandler = @import("../../../../platform/contextview/browser/contextMenuHandler.zig");
const DeadlineTimer = @import("../../../../base/common/deadlineTimer.zig").DeadlineTimer;
const settingsWidgets = @import("./settingsWidgets.zig");
const configuration = @import("../../../../platform/configuration/common/configuration.zig");

pub const SettingsEditor2 = struct {
    pub const ID = "workbench.editor.settings2";

    allocator: Allocator,
    input: *preferencesEditorInput.SettingsEditor2Input,
    factory: ?*PaneFactory = null,
    catalog: *preferencesModels.Settings2EditorModel,
    tree: *treeModels.SettingsTreeModel,
    arena: std.heap.ArenaAllocator,
    search_box: ui.InputBox,
    edit_box: ui.InputBox,
    query: std.ArrayList(u8) = .empty,
    rows: std.ArrayList(Row) = .empty,
    toc: TOCTree,
    row_arena: std.heap.ArenaAllocator,
    io: std.Io,
    content_height: usize = 0,
    hide_search_toc: bool = false,
    origin_x: usize = 0,
    origin_y: usize = 0,
    results_view: ?ui.ScrollView = null,
    toc_view: ?ui.ScrollView = null,
    drag: ?struct { toc: bool, grab: usize } = null,
    enum_controls: std.AutoHashMapUnmanaged(usize, *ui.Select) = .empty,
    checkboxes: std.AutoHashMapUnmanaged(usize, *Toggle) = .empty,
    open_enum_on_paint: bool = false,
    selected_row: usize = 0,
    scroll_top: usize = 0,
    selected_toc: usize = 0,
    target: preferences.SettingsTarget = .user,
    /// The focused settings region. Mirrors upstream
    /// `SettingsEditor2._currentFocusContext`.
    current_focus_context: FocusContext = .search,
    editing_row: ?usize = null,
    editing_json: bool = false,
    list_widget: ?settingsWidgets.ListSettingWidget = null,
    status_message: ?[]const u8 = null,
    settings_count: usize = 0,
    width: usize = 0,
    height: usize = 0,
    palette: ?*const theme_colors.ThemeColors = null,
    body: ?*ui.Node = null,
    search_container: ?*ui.Node = null,
    request_search_focus: bool = true,
    render_arena: std.heap.ArenaAllocator,
    rendered_inputs: std.ArrayList(*ui.InputBox) = .empty,
    rendered_selects: std.ArrayList(*ui.Select) = .empty,
    window: ?*@import("../../../../base/common/windowDispatch.zig").Queue = null,
    configuration_listener: ?@import("../../../../base/common/event.zig").SignalSubscription = null,
    writing_setting: bool = false,
    search_timer: DeadlineTimer = .{},
    pending_query: std.ArrayList(u8) = .empty,
    suggestion_arena: std.heap.ArenaAllocator,
    suggestion_matches: []const []const u8 = &.{},
    suggestion_visible: bool = false,
    suggestion_index: usize = 0,
    suggestion_token_start: usize = 0,
    show_defaults: bool = false,
    defaults_text: ?[]u8 = null,
    defaults_scroll: usize = 0,

    pub const FocusContext = enum { search, table_of_contents, setting_tree, setting_control };
    const suggestions = [_][]const u8{
        "@modified",         "@tag:notebookLayout",     "@tag:notebookOutputLayout", "@tag:requireTrustedWorkspace", "@tag:workspaceTrust",
        "@tag:sync",         "@tag:usesOnlineServices", "@tag:telemetry",            "@tag:accessibility",           "@tag:preview",
        "@tag:experimental", "@tag:expassigned",        "@tag:agentMerge",           "@tag:chatPermissions",         "@tag:advanced",
        "@id:",              "@ext:",                   "@feature:scm",              "@feature:explorer",            "@feature:search",
        "@feature:debug",    "@feature:extensions",     "@feature:terminal",         "@feature:task",                "@feature:problems",
        "@feature:output",   "@feature:comments",       "@feature:remote",           "@feature:timeline",            "@feature:notebook",
        "@feature:chat",     "@hasPolicy",              "@lang:",
    };
    pub fn init(
        allocator: Allocator,
        io: std.Io,
        input: *preferencesEditorInput.SettingsEditor2Input,
        window: ?*@import("../../../../base/common/windowDispatch.zig").Queue,
    ) !*SettingsEditor2 {
        const self = try allocator.create(SettingsEditor2);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .input = input,
            .catalog = input.model,
            .tree = try treeModels.SettingsTreeModel.init(allocator, input.configuration),
            .arena = std.heap.ArenaAllocator.init(allocator),
            .suggestion_arena = .init(allocator),
            .search_box = ui.InputBox.init(allocator),
            .edit_box = ui.InputBox.init(allocator),
            .toc = TOCTree.init(allocator),
            .io = io,
            .render_arena = std.heap.ArenaAllocator.init(allocator),
            .row_arena = std.heap.ArenaAllocator.init(allocator),
            .window = window,
        };
        errdefer self.deinitFields();
        if (window) |queue| self.search_timer.attachWindow(queue);
        if (input.configuration.on_did_change_configuration) |changes| self.configuration_listener = try changes.listenDisposable(self, onConfigurationChanged);
        self.focus();
        self.search_box.placeholder = "Search settings";
        self.search_box.placeholder_when_focused = true;
        if (input.pending_query) |pending| try self.setQuery(pending);
        self.target = input.pending_target;
        try self.rebuild();
        if (self.query.items.len == 0 and self.toc.rows.items.len > 0) try self.chooseCategory(0);
        return self;
    }

    pub fn deinit(self: *SettingsEditor2) void {
        self.deinitFields();
        self.allocator.destroy(self);
    }

    fn deinitFields(self: *SettingsEditor2) void {
        if (self.configuration_listener) |listener| listener.dispose();
        if (self.window) |window| window.releasePointer(self);
        self.checkboxes.deinit(self.allocator);
        self.enum_controls.deinit(self.allocator);
        self.toc.deinit();
        self.row_arena.deinit();
        self.rows.deinit(self.allocator);
        self.query.deinit(self.allocator);
        self.pending_query.deinit(self.allocator);
        self.suggestion_arena.deinit();
        self.search_timer.cancel();
        if (self.defaults_text) |text| self.allocator.free(text);
        self.search_box.deinit();
        self.edit_box.deinit();
        self.closeListWidget();
        self.tree.deinit();
        self.disposeRenderedControls();
        self.render_arena.deinit();
        self.rendered_inputs.deinit(self.allocator);
        self.rendered_selects.deinit(self.allocator);
        if (self.body) |body| {
            body.remove();
            body.release();
        }
        self.arena.deinit();
    }

    pub fn setThemeColors(self: *SettingsEditor2, palette: ?*const theme_colors.ThemeColors) void {
        self.palette = palette;
    }

    pub fn setOptions(self: *SettingsEditor2, query: ?[]const u8, target: preferences.SettingsTarget) void {
        if (query) |value| {
            self.setSuggestionVisible(false);
            self.search_timer.cancel();
            self.pending_query.clearRetainingCapacity();
            self.pending_query.appendSlice(self.allocator, value) catch return;
            self.setQuery(value) catch return;
            self.contextChanged();
        }
        self.target = target;
        self.rebuild() catch {};
    }

    fn setQuery(self: *SettingsEditor2, value: []const u8) !void {
        try self.query.resize(self.allocator, value.len);
        @memcpy(self.query.items, value);
        if (!std.mem.eql(u8, self.search_box.getValue(), value)) try self.search_box.setValue(value);
        self.toc.resetSearch(value.len != 0);
        self.hide_search_toc = value.len != 0 and std.mem.eql(u8, self.input.configuration.getString("workbench.settings.settingsSearchTocBehavior") orelse "filter", "hide");
        self.selected_row = 0;
        self.selected_toc = 0;
        self.scroll_top = 0;
    }

    /// Port of `SettingsEditor2.currentFocusContext`.
    pub fn currentFocusContext(self: *const SettingsEditor2) FocusContext {
        return self.current_focus_context;
    }

    /// Port of `SettingsEditor2.focus`: restore focus to the region that was
    /// focused before the pane lost focus.
    pub fn focus(self: *SettingsEditor2) void {
        switch (self.current_focus_context) {
            .search => self.focusSearch(),
            .setting_control => {
                if (self.focusedSettingControl()) |control| {
                    _ = control.focus();
                    return;
                }
            },
            .setting_tree => self.focusSettings(false),
            .table_of_contents => self.focusTOC(),
        }
    }

    pub fn focusSettings(self: *SettingsEditor2, focus_setting_input: bool) void {
        if (self.rows.items.len != 0 and self.selected_row >= self.rows.items.len) self.selected_row = 0;
        self.focusBody();
        self.setFocus(.setting_tree);
        if (focus_setting_input) {
            if (self.focusedSettingControl()) |control| _ = control.focus();
        }
    }

    pub fn focusTOC(self: *SettingsEditor2) void {
        self.focusBody();
        self.setFocus(.table_of_contents);
    }

    fn focusBody(self: *SettingsEditor2) void {
        const body = self.body orelse return;
        if (!body.isFocusableFlag()) {
            body.setFocusable(true);
            body.setTabIndex(-1) catch {};
        }
        _ = body.focus();
        self.search_box.focused = false;
        self.request_search_focus = false;
    }

    /// The control in the focused setting row. Upstream finds the control
    /// inside the focused setting's DOM element; the terminal renderer keeps
    /// the mounted controls in its control maps.
    fn focusedSettingControl(self: *SettingsEditor2) ?*ui.Node {
        if (self.selected_row >= self.rows.items.len) return null;
        if (self.rows.items[self.selected_row].kind != .setting) return null;
        if (self.enum_controls.get(self.selected_row)) |control| return control.currentElement();
        if (self.checkboxes.get(self.selected_row)) |toggle| return toggle.node;
        if (self.editing_row == self.selected_row) return self.edit_box.currentNode();
        if (self.list_widget) |*widget| {
            if (widget.activeInput()) |input| return input.currentNode();
        }
        return null;
    }

    fn focusedSettingSelect(self: *SettingsEditor2) ?*ui.Select {
        if (self.current_focus_context != .setting_control) return null;
        const control = self.enum_controls.get(self.selected_row) orelse return null;
        const element = control.currentElement() orelse return null;
        if (element.ownerDocument().focusedElement() != element) return null;
        return control;
    }

    fn onSettingControlFocus(self: *SettingsEditor2, row: usize) void {
        if (row < self.rows.items.len) self.selected_row = row;
        self.setFocus(.setting_control);
    }

    fn listenSettingControlFocus(self: *SettingsEditor2, node: *ui.Node, row: usize) !void {
        const binding = try self.render_arena.allocator().create(SettingFocusBinding);
        binding.* = .{ .pane = self, .row = row };
        try node.addEventListener(.{ .context = binding, .focus = SettingFocusBinding.onFocus });
    }

    pub fn focusSearch(self: *SettingsEditor2) void {
        self.request_search_focus = true;
        if (self.search_box.currentNode()) |node| {
            if (node.focus()) self.request_search_focus = false;
        } else {
            // The pane can receive a queued keystroke before its first mount.
            self.search_box.focused = true;
        }
        self.setFocus(.search);
    }

    fn onKeyDown(context: ?*anyopaque, event: *ui.KeyEvent) void {
        if (event.default_prevented) return;
        const self: *SettingsEditor2 = @ptrCast(@alignCast(context.?));
        if (self.handleKey(event) catch false) {
            event.preventDefault();
            event.stopPropagation();
        }
    }

    pub fn mount(self: *SettingsEditor2, parent: *ui.Node) !void {
        if (self.body) |body| {
            if (body.parent != parent) _ = try parent.appendChild(body);
            return;
        }
        // Higher-numbered workbench sheets leave empty entries in the style
        // table. A non-null classStyle alone cannot prove registration.
        _ = try parent.ownerDocument().registerSheet(settingsCss.sheet);
        const body = try parent.ownerDocument().createElement(.div);
        _ = try parent.appendChild(body);
        errdefer body.remove();
        // The Settings search and edit controls own their editing commands
        // before the underlying input applies its ordinary text defaults.
        try body.addEventListener(.{ .context = self, .capture = true, .key_down = onKeyDown });
        try body.addEventListener(.{ .context = self, .mouse_down = onMouse, .mouse_up = onMouse, .mouse_move = onMouse, .wheel = onMouse });
        self.body = body.retain();
    }

    fn disposeRenderedControls(self: *SettingsEditor2) void {
        for (self.rendered_inputs.items) |input| input.deinit();
        for (self.rendered_selects.items) |control| control.deinit();
        self.rendered_inputs.clearRetainingCapacity();
        self.rendered_selects.clearRetainingCapacity();
    }

    // ---- model rebuild -------------------------------------------------

    fn refreshSuggestions(self: *SettingsEditor2, query: []const u8) !void {
        self.suggestion_matches = &.{};
        defer self.setSuggestionVisible(self.suggestion_matches.len != 0);
        _ = self.suggestion_arena.reset(.retain_capacity);
        const arena = self.suggestion_arena.allocator();
        const start = if (std.mem.lastIndexOfAny(u8, query, " \t")) |i| i + 1 else 0;
        const token = query[start..];
        if (!std.mem.startsWith(u8, token, "@")) return;

        var matches: std.ArrayList([]const u8) = .empty;
        if (std.mem.startsWith(u8, token, "@lang:") or std.mem.startsWith(u8, token, "@ext:")) {
            var ids: std.StringHashMapUnmanaged(void) = .empty;
            const language = std.mem.startsWith(u8, token, "@lang:");
            if (language) {
                if (self.tree.languages) |languages| {
                    for (try languages.getRegisteredLanguageIds(arena)) |id| try ids.put(arena, id, {});
                }
            } else {
                for (self.catalog.settingsGroups()) |group| {
                    for (group.sections) |section| for (section.settings) |setting| {
                        if (setting.extension_info) |info| try ids.put(arena, info.id, {});
                    };
                }
            }
            var it = ids.keyIterator();
            while (it.next()) |id| {
                const item = try std.mem.concat(arena, u8, &.{ if (language) "@lang:" else "@ext:", id.* });
                if (std.ascii.startsWithIgnoreCase(item, token) and std.mem.indexOf(u8, query[0..start], item) == null) try matches.append(arena, item);
            }
            support_sort.unstable([]const u8, matches.items, {}, struct {
                fn less(_: void, a: []const u8, b: []const u8) bool {
                    return std.mem.lessThan(u8, a, b);
                }
            }.less);
        } else {
            for (suggestions) |item| {
                if (std.ascii.startsWithIgnoreCase(item, token) and std.mem.indexOf(u8, query, item) == null) try matches.append(arena, item);
            }
        }
        self.suggestion_matches = matches.items;
        self.suggestion_token_start = start;
        self.suggestion_index = 0;
    }

    fn suggestionWindow(self: *const SettingsEditor2) []const []const u8 {
        const count = @min(self.suggestion_matches.len, self.height -| 4);
        const first = self.suggestion_index + 1 -| count;
        return self.suggestion_matches[first..][0..count];
    }

    fn applySuggestion(self: *SettingsEditor2) !void {
        if (!self.suggestion_visible or self.suggestion_matches.len == 0) return;
        const suggestion = self.suggestion_matches[self.suggestion_index];
        var updated: std.ArrayList(u8) = .empty;
        const current = self.search_box.getValue();
        const prefix_end = @min(self.suggestion_token_start, current.len);
        try updated.appendSlice(self.arena.allocator(), current[0..prefix_end]);
        try updated.appendSlice(self.arena.allocator(), suggestion);
        if (!std.mem.endsWith(u8, suggestion, ":")) try updated.append(self.arena.allocator(), ' ');
        try self.replaceSearch(updated.items, false);
    }

    fn renderSuggestions(self: *SettingsEditor2, fg: ui.Color, selection: ui.Color, dim: ui.Color) !void {
        if (self.suggestion_matches.len == 0) return;
        const width = self.suggestionWidth();
        const visible = self.suggestionWindow();
        const height = visible.len + 2;
        const x: usize = 1;
        const y: usize = 2;
        try addBox(self.body.?, x, y, width, height, selection);
        for (visible, 0..) |item, position| {
            const selected = position == @min(self.suggestion_index, visible.len -| 1);
            try addText(self.body.?, x + 2, y + 1 + position, width -| 3, item, .{ .color = if (selected) fg else dim, .bold = selected });
        }
    }

    fn suggestionWidth(self: *const SettingsEditor2) usize {
        var width: usize = 0;
        for (self.suggestion_matches) |item| width = @max(width, markdown.textWidth(item));
        return @min(self.width -| 2, width + 4);
    }

    fn scheduleSearch(self: *SettingsEditor2, query: []const u8) !void {
        if ((self.pending_query.items.len == 0) != (query.len == 0)) self.contextChanged();
        try self.pending_query.resize(self.allocator, query.len);
        @memcpy(self.pending_query.items, query);
        if (self.window) |window| {
            self.search_timer.schedule(window.io, 200, applyPendingSearch, self);
            return;
        }
        try self.flushSearch();
    }

    /// Applies the debounced query immediately. Enter/Tab/Down and the test
    /// harness flush so navigation never acts on stale rows.
    pub fn flushSearch(self: *SettingsEditor2) !void {
        self.search_timer.cancel();
        if (std.mem.eql(u8, self.pending_query.items, self.query.items)) return;
        try self.setQuery(self.pending_query.items);
        try self.rebuild();
    }

    fn applyPendingSearch(context: *anyopaque) void {
        const self: *SettingsEditor2 = @ptrCast(@alignCast(context));
        self.flushSearch() catch {};
    }

    fn rebuild(self: *SettingsEditor2) !void {
        self.closeListWidget();
        self.status_message = null;
        if (self.current_focus_context == .setting_control) self.setFocus(.setting_tree);
        _ = self.arena.reset(.free_all);
        self.rows.clearRetainingCapacity();
        self.toc.rows.clearRetainingCapacity();
        self.settings_count = 0;
        self.editing_row = null;

        const arena = self.arena.allocator();
        const parsed = try treeModels.parseQuery(arena, self.query.items);
        self.tree.view_state = .{
            .settings_target = self.target,
            .query = self.query.items,
            .tag_filters = parsed.tag_filters,
            .extension_filters = parsed.extension_filters,
            .feature_filters = parsed.feature_filters,
            .id_filters = parsed.id_filters,
            .language_filter = parsed.language_filter,
        };
        try self.tree.updateFromGroups(self.catalog.settingsGroups(), parsed.text);
        if (self.tree.root) |root| {
            try self.toc.refresh(root);
            if (self.toc.selected) |id| {
                if (findGroup(root, id) == null) self.toc.clearSelection();
            }
        }
        try self.refreshRows();
    }

    fn refreshRows(self: *SettingsEditor2) !void {
        // A resize remeasures the display list, including its merged patterns.
        // Keep the active draft and rebind its items to the new row storage.
        const editing_setting = if (self.list_widget) |widget| widget.items.setting else null;
        errdefer self.closeListWidget();
        self.open_enum_on_paint = false;
        self.enum_controls.clearRetainingCapacity();
        self.checkboxes.clearRetainingCapacity();
        _ = self.row_arena.reset(.retain_capacity);
        self.rows.clearRetainingCapacity();
        self.content_height = 0;
        const root = self.tree.root orelse {
            self.closeListWidget();
            return;
        };
        const selected = if (self.toc.selected) |id| findGroup(root, id) else null;
        if (self.tree.search_root) |matches| {
            self.settings_count = matches.count;
            for (matches.children) |child| {
                if (selected) |group| if (!containsSetting(group, child.id)) continue;
                try self.appendRow(child);
            }
        } else {
            self.settings_count = self.tree.elements_by_key.count();
            try self.appendGroups(root, selected);
        }
        self.selected_row = @min(self.selected_row, self.rows.items.len -| 1);
        if (editing_setting) |setting| {
            if (self.currentRow()) |row| {
                if (row.element.setting == setting and row.items != null) {
                    const widget = &self.list_widget.?;
                    widget.items = row.items.?;
                    widget.selected = @min(widget.selected, widget.items.count());
                } else self.closeListWidget();
            } else self.closeListWidget();
        }
        self.selected_toc = @min(self.selected_toc, self.toc.rows.items.len -| 1);
        self.clampScroll();
    }

    fn findGroup(group: *treeModels.SettingsTreeElement, id: []const u8) ?*treeModels.SettingsTreeElement {
        if (std.mem.eql(u8, group.id, id)) return group;
        for (group.children) |child| {
            if (child.kind == .group) if (findGroup(child, id)) |found| return found;
        }
        return null;
    }

    fn containsSetting(group: *const treeModels.SettingsTreeElement, key: []const u8) bool {
        for (group.children) |child| {
            if (child.kind == .group) {
                if (containsSetting(child, key)) return true;
            } else if (std.mem.eql(u8, child.id, key)) return true;
        }
        return false;
    }

    fn isAncestor(ancestor: *const treeModels.SettingsTreeElement, child: *const treeModels.SettingsTreeElement) bool {
        var node: ?*const treeModels.SettingsTreeElement = child;
        while (node) |element| : (node = element.parent) if (element == ancestor) return true;
        return false;
    }

    fn appendGroups(self: *SettingsEditor2, group: *treeModels.SettingsTreeElement, selected: ?*treeModels.SettingsTreeElement) !void {
        const inside = if (selected) |category| isAncestor(category, group) else true;
        if (!inside and !isAncestor(group, selected.?)) return;
        if (group.parent != null) try self.appendRow(group);
        for (group.children) |child| {
            if (child.kind == .group) {
                try self.appendGroups(child, selected);
            } else if (inside) try self.appendRow(child);
        }
    }

    fn appendRow(self: *SettingsEditor2, element: *treeModels.SettingsTreeElement) !void {
        const width = if (self.width == 0) 80 else self.width;
        const row = try Row.measure(self.row_arena.allocator(), self.io, element, self.content_height, width -| (self.listX() + 2));
        try self.rows.append(self.allocator, row);
        self.content_height += row.height;
    }

    fn tocWidth(self: *const SettingsEditor2) usize {
        return if (self.width >= 88 and !self.hide_search_toc) 24 else 0;
    }

    fn listX(self: *const SettingsEditor2) usize {
        const toc = self.tocWidth();
        return if (toc == 0) 0 else toc + 1;
    }

    fn bodyTop(self: *const SettingsEditor2) usize {
        return if (self.status_message == null) 2 else 3;
    }

    fn listHeight(self: *const SettingsEditor2) usize {
        return self.height -| self.bodyTop();
    }

    fn clampScroll(self: *SettingsEditor2) void {
        const row = self.currentRow() orelse {
            self.scroll_top = 0;
            return;
        };
        const viewport = self.listHeight();
        if (row.top < self.scroll_top) self.scroll_top = row.top;
        if (row.top + row.height > self.scroll_top + viewport) self.scroll_top = @min(row.top, row.top + row.height -| viewport);
        self.scroll_top = @min(self.scroll_top, self.content_height -| viewport);
    }

    // ---- paint ---------------------------------------------------------

    pub fn paint(self: *SettingsEditor2, x: usize, y: usize, w: usize, h: usize) !void {
        const body = self.body orelse return;
        const doc = body.ownerDocument();
        if (w == 0 or h == 0) return;
        if (self.width == w and self.height == h and self.activeSelect() != null) {
            self.origin_x = x;
            self.origin_y = y;
            return;
        }
        self.enum_controls.clearRetainingCapacity();
        self.checkboxes.clearRetainingCapacity();
        self.results_view = null;
        self.toc_view = null;
        const resized = self.width != w;
        self.width = w;
        self.height = h;
        self.origin_x = x;
        self.origin_y = y;
        if (resized) {
            try self.refreshRows();
            self.revealListItem();
        }
        const palette = self.palette;
        const bg = if (palette) |p| p.colorOr("editor.background", p.background) else ui.Color{ .r = 30, .g = 30, .b = 33 };
        const fg = if (palette) |p| p.colorOr("editor.foreground", p.foreground) else ui.Color{ .r = 204, .g = 204, .b = 204 };
        const dim = if (palette) |p| p.color("disabledForeground", .{ 128, 128, 128 }) else ui.Color{ .r = 128, .g = 128, .b = 128 };
        const selection = if (palette) |p| p.color("list.activeSelectionBackground", .{ 4, 57, 94 }) else ui.Color{ .r = 4, .g = 57, .b = 94 };
        const border = if (palette) |p| p.color("settings.headerBorder", .{ 60, 60, 60 }) else ui.Color{ .r = 60, .g = 60, .b = 60 };
        const accent = if (palette) |p| p.color("focusBorder", .{ 0, 127, 212 }) else ui.Color{ .r = 0, .g = 127, .b = 212 };

        // Keep the active row input connected while its scroll and row containers change.
        const editing: ?*ui.InputBox = if (self.editing_row != null) &self.edit_box else if (self.list_widget) |*widget| widget.activeInput() else null;
        const field = if (editing) |input| input.currentNode() else null;
        if (field) |node| if (node.parent != null) {
            _ = try body.appendChild(node);
        };
        defer if (field) |node| {
            if (node.parent == body) node.remove();
        };
        // SelectBoxCustom.hideSelectDropDown(true) returns focus to the
        // select. A terminal settings row is remounted on a value change,
        // so preserve that focus across replacement of its DOM node.
        const restore_select = if (doc.focusedElement()) |target| target.isSelect() and body.contains(target) else false;
        self.disposeRenderedControls();
        var child = body.firstChild();
        while (child) |node| {
            child = node.next;
            if (node != self.search_container and node != field) node.remove();
        }
        _ = self.render_arena.reset(.retain_capacity);
        try body.setStyle(.{
            .position = .absolute,
            .left = .{ .cells = 0 },
            .top = .{ .cells = 0 },
            .width = .{ .cells = @floatFromInt(w) },
            .height = .{ .cells = @floatFromInt(h) },
            .overflow = .hidden,
            .background = bg,
        });
        if (self.search_box.copy_support) |support| doc.copy_support = support;
        self.search_box.color = if (palette) |p| p.colorOr("input.foreground", fg) else fg;
        const input_bg = self.themeColor("input.background", .{ 60, 60, 60 });
        self.search_box.background = input_bg;
        self.search_box.focus_background = input_bg;
        self.search_box.placeholder_color = if (palette) |p| p.colorOr("input.placeholderForeground", dim) else dim;
        if (self.show_defaults) {
            try self.renderDefaultSettings(doc, fg, dim, selection, border);
            if (self.search_container) |container| try container.setStyle(.{ .display = .none });
            return;
        }
        try self.renderHeader(doc, fg, dim);
        try self.renderBody(doc, fg, selection, accent);
        if (restore_select and doc.focusedElement() == null) {
            if (self.enum_controls.get(self.selected_row)) |control| {
                if (control.currentElement()) |node| _ = node.focus();
            }
        }
        if (self.suggestion_visible) try self.renderSuggestions(fg, selection, dim);
        if (self.open_enum_on_paint) {
            self.open_enum_on_paint = false;
            if (self.enum_controls.get(self.selected_row)) |control| {
                if (doc.defaultView()) |window| try window.ensureLayout();
                openSelect(control);
            }
        }
    }

    /// Enters the read-only default-settings view generated from the
    /// `DefaultSettings` model. Passing null returns to the Settings UI.
    pub fn setDefaultSettings(self: *SettingsEditor2, defaults: ?*@import("../../../services/preferences/common/preferencesModels.zig").DefaultSettings) void {
        defer self.contextChanged();
        self.open_enum_on_paint = false;
        if (self.activeSelect()) |control| control.closePopup();
        if (defaults) |model| {
            self.closeListWidget();
            if (self.defaults_text) |text| self.allocator.free(text);
            self.defaults_text = model.toJsonText(self.allocator) catch null;
            self.defaults_scroll = 0;
            self.show_defaults = self.defaults_text != null;
            self.setFocus(.setting_tree);
            self.status_message = null;
        } else {
            self.show_defaults = false;
            if (self.defaults_text) |text| self.allocator.free(text);
            self.defaults_text = null;
            self.defaults_scroll = 0;
        }
    }

    fn handleDefaultSettingsKey(self: *SettingsEditor2, event: *const ui.KeyEvent) bool {
        switch (event.key) {
            .escape => self.setDefaultSettings(null),
            .down => self.defaults_scroll +|= 1,
            .up => self.defaults_scroll -|= 1,
            .page_down => self.defaults_scroll +|= 10,
            .page_up => self.defaults_scroll -|= 10,
            .home => self.defaults_scroll = 0,
            .end => self.defaults_scroll = std.math.maxInt(usize),
            else => {},
        }
        return true;
    }

    fn renderDefaultSettings(self: *SettingsEditor2, doc: *ui.Document, fg: ui.Color, dim: ui.Color, selection: ui.Color, border: ui.Color) !void {
        _ = selection;
        try addText(self.body.?, 1, 0, self.width -| 2, "Default Settings (read-only)  Esc close", .{ .color = fg, .bold = true });
        try addText(self.body.?, 1, 1, self.width -| 2, "Generated from the configuration registry catalog.", .{ .color = dim });
        const text = self.defaults_text orelse return;
        var total: usize = 0;
        var count = std.mem.splitScalar(u8, text, '\n');
        while (count.next()) |_| total += 1;
        const visible = self.height -| 3;
        if (visible == 0) return;
        self.results_view = try self.createScrollView(doc, 0, 2, self.width, visible, total, self.defaults_scroll);
        const view = &self.results_view.?;
        self.defaults_scroll = view.scrollTop();
        var lines = std.mem.splitScalar(u8, text, '\n');
        var index: usize = 0;
        var row: usize = 0;
        while (lines.next()) |line| : (index += 1) {
            if (index < self.defaults_scroll) continue;
            if (row >= visible) break;
            var number_buf: [16]u8 = undefined;
            const number = std.fmt.bufPrint(&number_buf, "{d:>5} ", .{index + 1}) catch "";
            try addText(view.contentNode(), 0, index, 6, number, .{ .color = dim });
            try addText(view.contentNode(), 6, index, view.viewportWidth() -| 6, line, .{ .color = fg });
            row += 1;
        }
        _ = border;
    }

    const SearchAction = enum { clear, filter };
    const SearchActionRect = struct {
        x: usize,
        width: usize,

        fn contains(self: SearchActionRect, x: usize) bool {
            return x >= self.x and x < self.x + self.width;
        }
    };

    fn searchActionRect(self: *const SettingsEditor2, action: SearchAction) SearchActionRect {
        const width: usize = @min(3, self.width / 2);
        return .{ .x = self.width - (if (action == .clear) 2 * width else width), .width = width };
    }

    fn renderSearchAction(self: *SettingsEditor2, action: SearchAction, fg: ui.Color, dim: ui.Color) !void {
        const rect = self.searchActionRect(action);
        if (rect.width == 0) return;
        const clear = action == .clear;
        const enabled = !clear or self.search_box.getValue().len != 0;
        const icon = if (clear) icons.preferencesClearInputIcon else icons.preferencesFilterIcon;
        const glyph = if (self.palette) |p| p.icon(icon) else icon.fallback;
        const title = if (clear) "Clear Settings Search Input" else "Filter Settings";
        const node = try self.body.?.ownerDocument().createElement(.div);
        try node.addClass(settingsCss.Class.search_action_label);
        try node.setAttribute("role", "button");
        try node.setAttribute("title", title);
        try node.setAttribute("aria-label", title);
        try node.setAttribute("aria-disabled", if (enabled) "false" else "true");
        try node.setAttribute("data-action-id", if (clear) commands.SETTINGS_EDITOR_COMMAND_CLEAR_SEARCH_RESULTS else commands.SETTINGS_EDITOR_COMMAND_SUGGEST_FILTERS);
        if (!clear) try node.setAttribute("aria-haspopup", "menu");
        try node.setStyle(.{
            .left = .{ .cells = @floatFromInt(rect.x) },
            .width = .{ .cells = @floatFromInt(rect.width) },
            .color = if (enabled) fg else dim,
            .background = self.search_box.background,
            .pointer = if (enabled) .pointer else .default,
        });
        if (enabled) try node.setHoverStyle(.{ .background = self.themeColor("toolbar.hoverBackground", .{ 80, 80, 80 }) });
        _ = try node.appendText(glyph);
        _ = try self.body.?.appendChild(node);
    }

    const no_results = "No Settings Found";
    const clear_filters = "Clear Filters";

    fn clearFiltersRect(self: *const SettingsEditor2) ?struct { x: usize, y: usize } {
        if (self.settings_count != 0 or self.tree.view_state.tag_filters.len == 0) return null;
        const x = 1 + no_results.len + " - ".len;
        if (self.width < x + clear_filters.len) return .{ .x = 1, .y = self.bodyTop() + 1 };
        return .{ .x = x, .y = self.bodyTop() };
    }

    fn hitsClearFilters(self: *const SettingsEditor2, x: usize, y: usize) bool {
        const link = self.clearFiltersRect() orelse return false;
        return y == link.y and x >= link.x and x < link.x + clear_filters.len;
    }

    fn renderHeader(self: *SettingsEditor2, doc: *ui.Document, fg: ui.Color, dim: ui.Color) !void {
        const width = self.width;
        const search_x: usize = 1;
        const actions_x = self.searchActionRect(.clear).x;
        const count_width: usize = if (self.query.items.len != 0 and width > 42) 20 else 0;
        const search_width = actions_x -| (search_x + count_width);
        if (search_width > 4) {
            const container = self.search_container orelse try doc.createElement(.div);
            try container.setStyle(.{
                .position = .absolute,
                .left = .{ .cells = @floatFromInt(search_x) },
                .top = .{ .cells = 0 },
                .width = .{ .cells = @floatFromInt(search_width) },
                .height = .{ .cells = 1 },
                .background = null,
            });
            if (self.search_container == null) {
                _ = try self.body.?.appendChild(container);
                self.search_container = container;
                const search_node = try self.search_box.build(doc, search_width);
                try search_node.addEventListener(.{ .context = self, .focus = onSearchFocus });
                _ = try container.appendChild(search_node);
            } else {
                try self.search_box.render(search_width);
            }
            if (self.request_search_focus and self.current_focus_context == .search) {
                self.request_search_focus = !self.search_box.currentNode().?.focus();
            }
        } else if (self.search_container) |container| {
            try container.setStyle(.{ .display = .none });
        }
        if (count_width > 0) {
            const count = self.settings_count;
            const message = if (count == 0) "No Settings Found" else if (count == 1) "1 Setting Found" else try std.fmt.allocPrint(self.render_arena.allocator(), "{d} Settings Found", .{count});
            try addText(self.body.?, actions_x -| count_width, 0, count_width, message, .{ .color = dim, .background = self.search_box.background });
        }
        try self.renderSearchAction(.clear, fg, dim);
        try self.renderSearchAction(.filter, fg, dim);
        try addText(self.body.?, 1, 1, 5, "User", .{ .color = fg, .bold = self.target == .user, .underline = self.target == .user });
        if (self.input.workspace) |workspace| {
            if (workspace.getWorkbenchState() != .EMPTY) {
                try addText(self.body.?, 8, 1, 10, "Workspace", .{ .color = fg, .bold = self.target == .workspace, .underline = self.target == .workspace });
            }
            if (workspace.getWorkbenchState() == .WORKSPACE and workspace.getWorkspace().folders.items.len != 0) {
                const label = if (self.target == .folder) std.fs.path.basename(self.target.folder) else "Folder";
                try addText(self.body.?, 20, 1, width -| 20, label, .{ .color = fg, .bold = self.target == .folder, .underline = self.target == .folder });
            }
        }
        if (self.status_message) |message| try addText(self.body.?, 1, 2, width -| 2, message, .{ .color = dim });
    }

    fn createScrollView(self: *SettingsEditor2, doc: *ui.Document, x: usize, y: usize, w: usize, h: usize, content: usize, offset: usize) !ui.ScrollView {
        var view: ui.ScrollView = undefined;
        const thumb = ui.scroll_view.default_thumb_color;
        try view.init(doc, self.body.?, .{
            .left = @floatFromInt(x),
            .top = @floatFromInt(y),
            .width = w,
            .height = h,
            .content_height = content,
            .initial_scroll = offset,
            .handle_mouse_wheel = false,
            .handle_scrollbar = false,
            .track_color = null,
            .thumb_color = if (self.palette) |palette| palette.colorOr("scrollbarSlider.background", thumb) else thumb,
        });
        return view;
    }

    fn renderBody(self: *SettingsEditor2, doc: *ui.Document, fg: ui.Color, selection: ui.Color, accent: ui.Color) !void {
        const start = self.bodyTop();
        if (self.query.items.len != 0 and self.settings_count == 0) {
            const link = self.clearFiltersRect();
            const message = if (link != null and link.?.y == start) no_results ++ " - " else no_results;
            try addText(self.body.?, 1, start, self.width -| 1, message, .{ .color = fg });
            if (link) |pos| try addTextWithClass(self.body.?, pos.x, pos.y, @min(clear_filters.len, self.width -| pos.x), .{ .text = clear_filters }, .{
                .color = self.themeColor("textLink.foreground", .{ 55, 148, 255 }),
                .bold = self.current_focus_context == .setting_tree,
            }, .clear_search_filters);
            return;
        }
        if (self.listHeight() == 0) return;
        const toc_width = self.tocWidth();
        if (toc_width > 0) {
            self.toc_view = try self.createScrollView(doc, 0, start, toc_width, self.listHeight(), self.toc.rows.items.len, self.toc.scroll);
            const view = &self.toc_view.?;
            self.toc.scroll = view.scrollTop();
            for (self.toc.rows.items[@min(self.toc.scroll, self.toc.rows.items.len)..], 0..) |entry, index| {
                if (index >= view.viewport_height) break;
                const y = self.toc.scroll + index;
                const x = entry.depth * 2;
                const selected = self.toc.isSelected(entry.group.id);
                if (selected) try addBox(view.contentNode(), 0, y, view.viewportWidth(), 1, selection);
                if (entry.collapsible) try addText(view.contentNode(), x, y, 1, theme_colors.treeTwistie(self.palette, entry.expanded), .{ .color = fg });
                const count = try std.fmt.allocPrint(self.render_arena.allocator(), " ({d})", .{entry.group.count});
                const label_x = x + 2;
                const label_width = @min(doc.measureText(entry.group.label), view.viewportWidth() -| (label_x + count.len));
                try addText(view.contentNode(), label_x, y, label_width, entry.group.label, .{ .color = fg, .bold = selected, .text_overflow = .ellipsis });
                try addText(view.contentNode(), label_x + label_width, y, count.len, count, .{ .color = fg });
            }
        }
        const list_width = self.width -| self.listX();
        self.results_view = try self.createScrollView(doc, self.listX(), start, list_width, self.listHeight(), self.content_height, self.scroll_top);
        const view = &self.results_view.?;
        self.scroll_top = view.scrollTop();
        const x = 1;
        const width = list_width -| 2;
        const heading = if (self.palette) |p| p.colorOr(row_colors.headerForeground, fg) else ui.Color{ .r = 231, .g = 231, .b = 231 };
        const hovered_bg: ?ui.Color = if (self.palette) |p| if (p.rawColor(row_colors.rowHoverBackground)) |color| p.compositeColor(color) else null else .{ .r = 34, .g = 35, .b = 37 };
        const focused_bg: ?ui.Color = if (self.palette) |p| if (p.rawColor(row_colors.focusedRowBackground)) |color| p.compositeColor(color) else null else .{ .r = 37, .g = 39, .b = 41 };
        for (self.rows.items, 0..) |row, index| {
            if (row.top + row.height <= self.scroll_top) continue;
            if (row.top >= self.scroll_top + self.listHeight()) break;
            const first = self.scroll_top -| row.top;
            const last = @min(row.height, self.scroll_top + self.listHeight() - row.top);
            const selected = index == self.selected_row and (self.current_focus_context == .setting_tree or self.current_focus_context == .setting_control);
            const parent = try doc.createElement(.div);
            try parent.addClass(settingsCss.Class.settings_row_inner_container);
            try parent.setStyle(.{
                .left = .{ .cells = 0 },
                .top = .{ .cells = @floatFromInt(row.top) },
                .width = .{ .cells = @floatFromInt(view.viewportWidth()) },
                .height = .{ .cells = @floatFromInt(row.height) },
                .background = if (selected) focused_bg else null,
            });
            if (!selected) if (hovered_bg) |color| try parent.setHoverStyle(.{ .background = color });
            _ = try view.contentNode().appendChild(parent);
            if (row.element.is_configured) {
                const marker = try doc.createElement(.div);
                try marker.addClass(settingsCss.Class.setting_item_modified_indicator);
                try marker.setAttribute("title", "The setting has been configured in the current scope.");
                try marker.setStyle(.{
                    .height = .{ .cells = @floatFromInt(row.height -| 1) },
                    .border_color = if (self.palette) |p| p.color(row_colors.modifiedItemIndicator, .{ 12, 125, 157 }) else .{ .r = 12, .g = 125, .b = 157 },
                });
                _ = try parent.appendChild(marker);
            }
            for (first..last) |line| {
                const y = line;
                if (line < row.title.len) {
                    try addSpans(parent, x, y, width, row.title[line], if (row.kind == .group) heading else fg, if (row.kind == .group) .settings_group_title_label else .setting_item_label);
                    continue;
                }
                const description_line = line - row.title.len;
                if (description_line < row.description.len) {
                    const inset = row.descriptionInset();
                    try addSpans(parent, x + inset, y, width -| inset, row.description[description_line], fg, .setting_item_description);
                }
                const warning_start = row.height - 1 - row.deprecation.len;
                if (line >= warning_start and line - warning_start < row.deprecation.len) {
                    const info = std.mem.eql(u8, row.element.setting.?.deprecation_message_severity orelse "", "info");
                    const color = if (info) fg else self.themeColor("errorForeground", .{ 244, 135, 113 });
                    if (line == warning_start) try addText(parent, x, y, 1, if (info) "ⓘ" else "⚠", .{ .color = color });
                    try addSpans(parent, x + 2, y, width -| 2, row.deprecation[line - warning_start], color, .setting_item_description);
                    continue;
                }
                if (row.items) |items| {
                    if (items.hasHeader() and line + 1 == row.control_line) {
                        try renderColumns(parent, x, y, width, "Item", "Value", fg, true);
                    }
                    if (line >= row.control_line and line <= row.control_line + items.count()) {
                        try self.renderListItem(parent, items, line - row.control_line, index, x, y, width, fg, accent, selection);
                    }
                } else if (line == row.control_line and row.element.setting != null) {
                    if (self.editing_row == index) {
                        try self.renderInput(parent, &self.edit_box, null, x, y, fieldWidth(row, width), fg, isNumber(row));
                    } else try self.renderControl(parent, index, row, y, x, width, fg, accent);
                }
            }
        }
    }

    fn renderControl(self: *SettingsEditor2, parent: *ui.Node, index: usize, row: Row, y: usize, x: usize, width: usize, fg: ui.Color, accent: ui.Color) !void {
        const kind = row.element.setting.?.value_type;
        const value = try valueText(self.render_arena.allocator(), row.element.value);
        switch (kind) {
            .string, .multiline_string, .integer, .number, .nullable_integer, .nullable_number => {
                const input = try self.render_arena.allocator().create(ui.InputBox);
                input.* = ui.InputBox.init(self.render_arena.allocator());
                try self.rendered_inputs.append(self.allocator, input);
                try input.setValue(value);
                try self.renderInput(parent, input, index, x, y, fieldWidth(row, width), fg, isNumber(row));
                return;
            },
            else => {},
        }
        const text = switch (kind) {
            .boolean => {
                const toggle = try settingsTree.SettingBoolRenderer.render(self.render_arena.allocator(), parent, row, x, y, accent, self.palette, .{ .context = self, .update = onSettingChange });
                try self.listenSettingControlFocus(toggle.node, index);
                try self.checkboxes.put(self.allocator, index, toggle);
                return;
            },
            .enum_value => {
                const select = try settingsTree.SettingEnumRenderer.render(self.render_arena.allocator(), self.io, parent, row, x, y, width, fg, self.palette, .{ .context = self, .update = onSettingChange });
                if (select.currentElement()) |node| try self.listenSettingControlFocus(node, index);
                self.rendered_selects.append(self.allocator, select) catch |err| {
                    select.deinit();
                    return err;
                };
                try self.enum_controls.put(self.allocator, index, select);
                return;
            },
            .array, .object, .boolean_object, .exclude, .include => "Edit in settings.json",
            .complex, .language_tag, .extension_toggle => "Edit in settings.json",
            .complex_object => "Edit JSON",
            else => value,
        };
        try addText(parent, x, y, width, text, .{ .color = if (row.boolean) accent else fg });
    }

    fn renderListItem(self: *SettingsEditor2, parent: *ui.Node, items: settingsWidgets.Items, item: usize, row: usize, x: usize, y: usize, width: usize, fg: ui.Color, accent: ui.Color, selection: ui.Color) !void {
        const doc = parent.ownerDocument();
        const current = row == self.selected_row;
        if (current) {
            if (self.list_widget) |*widget| {
                if (widget.selected == item) {
                    if (widget.activeInput()) |input| {
                        try self.renderInput(parent, input, null, x, y, width, fg, false);
                        return;
                    }
                    try addBox(parent, x, y, width, 1, selection);
                }
            }
        }
        if (item == items.count()) {
            const binding = try self.render_arena.allocator().create(AddItemAction);
            binding.* = .{ .pane = self, .row = row };
            const label = items.addLabel();
            const button_width = @min(width, doc.measureText(label) + 2);
            const button = try ui.Button.create(parent, label, .{
                .position = .absolute,
                .left = .{ .cells = @floatFromInt(x) },
                .top = .{ .cells = @floatFromInt(y) },
                .width = .{ .cells = @floatFromInt(button_width -| 2) },
                .height = .{ .cells = 1 },
                .padding = .{ .left = 1, .right = 1 },
                .overflow = .hidden,
                .white_space = .pre,
                .pointer = .pointer,
                .background = self.themeColor("button.background", .{ 14, 99, 156 }),
                .color = self.themeColor("button.foreground", .{ 255, 255, 255 }),
            }, self.themeColor("button.hoverBackground", .{ 17, 119, 187 }), .{ .context = binding, .click = AddItemAction.run });
            try button.setAttribute("id", items.setting.key);
            return;
        }
        const can_remove = current and item < items.count() and width > 16 and self.current_focus_context != .search;
        const available = width -| (if (can_remove) @as(usize, 8) else 0);
        if (items.hasHeader()) {
            try renderColumns(parent, x, y, width, items.key(item), try items.itemValueText(self.render_arena.allocator(), item), fg, false);
        } else {
            try addText(parent, x, y, available, try items.label(self.render_arena.allocator(), item), .{ .color = fg });
        }
        if (can_remove) try addText(parent, x + width - 8, y, 8, "[Remove]", .{ .color = accent });
    }

    const AddItemAction = struct {
        pane: *SettingsEditor2,
        row: usize,

        fn run(ctx: ?*anyopaque, event: *ui.MouseEvent) void {
            const action: *@This() = @ptrCast(@alignCast(ctx.?));
            event.preventDefault();
            event.stopPropagation();
            const pane = action.pane;
            if (action.row >= pane.rows.items.len) return;
            const items = pane.rows.items[action.row].items orelse return;
            pane.cancelEdit();
            pane.selected_row = action.row;
            pane.beginEdit() catch return;
            if (pane.list_widget) |*widget| {
                widget.edit(items.count()) catch return;
                pane.revealListItem();
            }
        }
    };

    fn renderColumns(parent: *ui.Node, x: usize, y: usize, width: usize, key: []const u8, value: []const u8, fg: ui.Color, bold: bool) !void {
        const split = width * 2 / 5;
        try addText(parent, x, y, split -| 1, key, .{ .color = fg, .bold = bold });
        try addText(parent, x + split, y, width - split, value, .{ .color = fg, .bold = bold });
    }

    fn themeColor(self: *const SettingsEditor2, id: []const u8, fallback: [3]u8) ui.Color {
        return if (self.palette) |p| p.color(id, fallback) else .{ .r = fallback[0], .g = fallback[1], .b = fallback[2] };
    }

    fn isNumber(row: Row) bool {
        return switch (row.element.setting.?.value_type) {
            .integer, .number, .nullable_integer, .nullable_number => true,
            else => false,
        };
    }

    fn fieldWidth(row: Row, width: usize) usize {
        return @min(width, if (isNumber(row)) @as(usize, 25) else 52);
    }

    fn renderInput(self: *SettingsEditor2, parent: *ui.Node, input: *ui.InputBox, setting_row: ?usize, x: usize, y: usize, width: usize, fg: ui.Color, number: bool) !void {
        const doc = parent.ownerDocument();
        const editing = input == &self.edit_box or self.list_widget != null and self.list_widget.?.activeInput() == input;
        const current = input.currentNode();
        const focus_on_mount = editing and (current == null or current.?.parent == null);
        const bg = self.themeColor("input.background", .{ 60, 60, 60 });
        input.color = if (self.palette) |p| p.colorOr(if (number) row_colors.settingsNumberInputForeground else row_colors.settingsTextInputForeground, p.colorOr("input.foreground", fg)) else fg;
        input.background = if (self.palette) |p| p.colorOr(if (number) row_colors.settingsNumberInputBackground else row_colors.settingsTextInputBackground, bg) else bg;
        input.focus_background = input.background;
        input.borderless = true;
        const container = try doc.createElement(.div);
        try container.setStyle(.{
            .position = .absolute,
            .left = .{ .cells = @floatFromInt(x) },
            .top = .{ .cells = @floatFromInt(y) },
            .width = .{ .cells = @floatFromInt(width) },
            .height = .{ .cells = 1 },
        });
        _ = try parent.appendChild(container);
        const node = current orelse built: {
            const built_node = try input.build(doc, width);
            if (setting_row) |row_index| try self.listenSettingControlFocus(built_node, row_index);
            break :built built_node;
        };
        _ = try container.appendChild(node);
        if (focus_on_mount) _ = node.focus();
        if (current != null or focus_on_mount) try input.render(width);
    }

    fn valueText(allocator: Allocator, value: ?*const std.json.Value) ![]const u8 {
        const raw = value orelse return "";
        return switch (raw.*) {
            .string => |text| text,
            .bool => |inner| if (inner) "true" else "false",
            .integer => |inner| try std.fmt.allocPrint(allocator, "{d}", .{inner}),
            .float => |inner| try std.fmt.allocPrint(allocator, "{d}", .{inner}),
            .number_string => |text| text,
            .null => "",
            .array => |items| try std.fmt.allocPrint(allocator, "[{d} items]", .{items.items.len}),
            .object => |entries| try std.fmt.allocPrint(allocator, "{d} entries", .{entries.count()}),
        };
    }

    // ---- input ---------------------------------------------------------

    pub fn handleKey(self: *SettingsEditor2, event: *const ui.KeyEvent) !bool {
        var key = event.*;
        const mutable = &key;
        if (self.show_defaults) return self.handleDefaultSettingsKey(event);
        if (self.activeSelect()) |control| {
            const handled = control.handleKey(mutable);
            if (handled or control.isOpen()) return true;
        }
        if (self.focusedSettingSelect()) |control| {
            const handled = control.handleKey(mutable);
            if (handled or control.isOpen()) return true;
        }
        if (self.list_widget) |*widget| {
            try self.applyListAction(try widget.handleKey(mutable));
            return true;
        }
        if (event.mods.ctrl) {
            const character = event.asKeyboardEvent().key;
            if (std.mem.eql(u8, character, "f")) {
                self.focusSearch();
                return true;
            }
            if (std.mem.eql(u8, character, "j")) {
                try self.openJsonForSetting();
                return true;
            }
        }
        switch (self.current_focus_context) {
            .search => return self.handleSearchKey(mutable),
            .table_of_contents => return self.handleTocKey(mutable),
            .setting_control => return self.handleControlKey(mutable),
            .setting_tree => return self.handleTreeKey(mutable),
        }
    }

    fn handleSearchKey(self: *SettingsEditor2, event: *ui.KeyEvent) !bool {
        if (self.suggestion_visible) {
            switch (event.key) {
                .down => {
                    if (self.suggestion_index + 1 < self.suggestion_matches.len) self.suggestion_index += 1;
                    return true;
                },
                .up => {
                    self.suggestion_index = self.suggestion_index -| 1;
                    return true;
                },
                .enter, .tab => {
                    try self.applySuggestion();
                    return true;
                },
                .escape => {
                    self.setSuggestionVisible(false);
                    return true;
                },
                else => {},
            }
        }
        switch (event.key) {
            .escape => {
                if (self.search_box.getValue().len > 0 or self.query.items.len > 0) {
                    try self.clearSearchResults();
                    return true;
                }
                return false;
            },
            .down, .enter, .tab => {
                try self.flushSearch();
                self.focusSettings(false);
                return true;
            },
            .up => return false,
            else => {},
        }
        if (!self.search_box.handleKey(event)) return false;
        const after = self.search_box.getValue();
        try self.refreshSuggestions(after);
        try self.scheduleSearch(after);
        return true;
    }

    fn handleTocKey(self: *SettingsEditor2, event: *ui.KeyEvent) !bool {
        switch (event.key) {
            .up, .down => {
                const index = if (event.key == .up) self.selected_toc -| 1 else @min(self.selected_toc + 1, self.toc.rows.items.len -| 1);
                try self.chooseCategory(index);
                return true;
            },
            .right, .left, .enter => {
                if (self.selected_toc >= self.toc.rows.items.len) return true;
                const row = self.toc.rows.items[self.selected_toc];
                if (row.collapsible and (event.key == .enter or (event.key == .right) != row.expanded)) {
                    try self.toc.toggle(row);
                    try self.toc.refresh(self.tree.root.?);
                } else if (event.key == .right and row.expanded) {
                    try self.chooseCategory(self.selected_toc + 1);
                } else if (event.key == .left and row.depth > 0) {
                    var index = self.selected_toc;
                    while (index > 0 and self.toc.rows.items[index].depth >= row.depth) index -= 1;
                    try self.chooseCategory(index);
                } else if (event.key == .enter) self.setFocus(.setting_tree);
                return true;
            },
            .f9 => {
                if (!event.mods.shift) return false;
                const row = self.currentRow() orelse return false;
                if (row.kind != .setting) return false;
                self.showRowContextMenu(row.element.setting.?, self.rowAnchor(row));
                return true;
            },
            .escape => {
                self.focusSearch();
                return true;
            },
            .tab => {
                self.setFocus(.setting_tree);
                return true;
            },
            else => return false,
        }
    }

    fn handleTreeKey(self: *SettingsEditor2, event: *ui.KeyEvent) !bool {
        if (event.key == .enter and self.clearFiltersRect() != null) {
            try self.clearSearchFilters();
            return true;
        }
        switch (event.key) {
            .up => {
                self.selected_row = self.selected_row -| 1;
                self.clampScroll();
                return true;
            },
            .down => {
                if (self.selected_row + 1 < self.rows.items.len) self.selected_row += 1;
                self.clampScroll();
                return true;
            },
            .page_up => {
                self.selected_row = self.selected_row -| 10;
                self.clampScroll();
                return true;
            },
            .page_down => {
                self.selected_row = @min(self.rows.items.len -| 1, self.selected_row + 10);
                self.clampScroll();
                return true;
            },
            .home => {
                self.selected_row = 0;
                self.clampScroll();
                return true;
            },
            .end => {
                self.selected_row = self.rows.items.len -| 1;
                self.clampScroll();
                return true;
            },
            .right, .enter => {
                try self.beginEdit();
                return true;
            },
            .left => {
                if (self.tocWidth() > 0) self.setFocus(.table_of_contents);
                return true;
            },
            .char => |ch| {
                if (ch != ' ') return false;
                if (self.currentRow()) |row| if (row.boolean) try self.toggleCurrent();
                return true;
            },
            .text => |text| {
                if (!std.mem.eql(u8, text, " ")) return false;
                if (self.currentRow()) |row| if (row.boolean) try self.toggleCurrent();
                return true;
            },
            .f9 => {
                if (!event.mods.shift) return false;
                const row = self.currentRow() orelse return false;
                if (row.kind != .setting) return false;
                self.showRowContextMenu(row.element.setting.?, self.rowAnchor(row));
                return true;
            },
            .escape => {
                self.focusSearch();
                return true;
            },
            .tab => {
                if (self.tocWidth() > 0) {
                    self.setFocus(.table_of_contents);
                } else {
                    self.focusSearch();
                }
                return true;
            },
            else => return false,
        }
    }

    fn handleControlKey(self: *SettingsEditor2, event: *ui.KeyEvent) !bool {
        if (event.key == .f9 and event.mods.shift) {
            const row = self.currentRow() orelse return false;
            if (row.kind != .setting) return false;
            self.showRowContextMenu(row.element.setting.?, self.rowAnchor(row));
            return true;
        }
        if (self.editing_row == null) return false;
        switch (event.key) {
            .escape => {
                self.cancelEdit();
                return true;
            },
            .enter => {
                try self.commitEdit();
                return true;
            },
            .tab => {
                try self.commitEdit();
                self.setFocus(.setting_tree);
                return true;
            },
            else => {},
        }
        if (!self.edit_box.handleKey(event)) return false;
        return true;
    }

    const RowActionKind = enum { reset, copy_id, copy_json, copy_url, open_json };
    const RowAction = struct {
        pane: *SettingsEditor2,
        key: []const u8,
        kind: RowActionKind,

        pub fn run(action: *@This()) !void {
            try action.pane.runRowAction(action.kind, action.key);
        }
    };

    fn setFocus(self: *SettingsEditor2, context: FocusContext) void {
        const was_search = self.current_focus_context == .search;
        self.current_focus_context = context;
        if (was_search != (context == .search)) self.contextChanged();
    }

    fn setSuggestionVisible(self: *SettingsEditor2, visible: bool) void {
        if (self.suggestion_visible == visible) return;
        self.suggestion_visible = visible;
        self.contextChanged();
    }

    fn contextChanged(self: *SettingsEditor2) void {
        if (self.factory) |factory| if (factory.activePane() == self) factory.update(self);
    }

    pub fn searchFocused(self: *const SettingsEditor2) bool {
        return !self.show_defaults and self.current_focus_context == .search;
    }

    pub fn clearSearchResults(self: *SettingsEditor2) !void {
        try self.replaceSearch("", false);
        self.focusSearch();
    }

    fn clearSearchFilters(self: *SettingsEditor2) !void {
        var words = std.mem.tokenizeScalar(u8, self.search_box.getValue(), ' ');
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(self.allocator);
        while (words.next()) |word| {
            if (isFilter(word)) continue;
            if (text.items.len > 0) try text.append(self.allocator, ' ');
            try text.appendSlice(self.allocator, word);
        }
        try self.replaceSearch(text.items, false);
    }

    fn isFilter(word: []const u8) bool {
        for (suggestions) |prefix| {
            if (std.mem.startsWith(u8, word, prefix)) return true;
        }
        return false;
    }

    // A programmatic action replaces any not-yet-applied text, including
    // the case where the new value already matches the displayed results.
    fn replaceSearch(self: *SettingsEditor2, value: []const u8, suggest: bool) !void {
        try self.search_box.setValue(value);
        try self.scheduleSearch(value);
        try self.flushSearch();
        if (suggest) try self.refreshSuggestions(value) else self.setSuggestionVisible(false);
    }

    fn showFilterMenu(self: *SettingsEditor2, rect: SearchActionRect) !void {
        const service = self.input.context_menu orelse return;
        self.setSuggestionVisible(false);
        const menu = FilterDropdown{
            .allocator = self.allocator,
            .widget = self,
            .get_value = struct {
                fn get(ptr: *anyopaque) []const u8 {
                    const pane: *SettingsEditor2 = @ptrCast(@alignCast(ptr));
                    return pane.search_box.getValue();
                }
            }.get,
            .set_and_focus = struct {
                fn set(ptr: *anyopaque, value: []const u8, suggest: bool) !void {
                    const pane: *SettingsEditor2 = @ptrCast(@alignCast(ptr));
                    try pane.replaceSearch(value, suggest);
                    pane.focusSearch();
                }
            }.set,
        };
        try menu.show(service, .{ .x = self.origin_x + rect.x, .y = self.origin_y, .width = rect.width, .height = 1, .opening_press = true });
    }

    fn showRowContextMenu(self: *SettingsEditor2, setting: *const preferences.ISetting, anchor: contextMenuHandler.Anchor) void {
        const service = self.input.context_menu orelse {
            self.status_message = "The context menu service is unavailable.";
            return;
        };
        const menu = contextMenuHandler.Menu.init(self.allocator, @as(u8, 0), struct {
            fn run(_: *u8, _: []const u8) !void {}
        }.run) catch return;
        menu.addAction("settings.resetSetting", "Reset Setting", null, RowAction{ .pane = self, .key = setting.key, .kind = .reset }) catch return;
        menu.separator() catch return;
        menu.addAction("settings.copySettingId", "Copy Setting ID", null, RowAction{ .pane = self, .key = setting.key, .kind = .copy_id }) catch return;
        menu.addAction("settings.copySettingAsJSON", "Copy Setting as JSON", null, RowAction{ .pane = self, .key = setting.key, .kind = .copy_json }) catch return;
        menu.addAction("settings.copySettingAsURL", "Copy Setting as URL", null, RowAction{ .pane = self, .key = setting.key, .kind = .copy_url }) catch return;
        menu.separator() catch return;
        menu.addAction("settings.editInSettingsJson", "Edit in settings.json", null, RowAction{ .pane = self, .key = setting.key, .kind = .open_json }) catch return;
        service.showContextMenu(menu, anchor) catch {
            menu.deinit();
        };
    }

    fn runRowAction(self: *SettingsEditor2, kind: RowActionKind, key: []const u8) !void {
        switch (kind) {
            .reset => try self.resetValue(key),
            .copy_id => if (self.input.clipboard) |clipboard| {
                clipboard.writeText(key) catch {};
                self.status_message = "Copied the setting ID.";
            },
            .copy_json => if (self.input.clipboard) |clipboard| {
                const value = self.tree.getElementsByName(key);
                const json = if (value) |element| if (element.value) |raw|
                    std.json.Stringify.valueAlloc(self.arena.allocator(), raw.*, .{}) catch "null"
                else
                    "null" else "null";
                const text = std.fmt.allocPrint(self.arena.allocator(), "\"{s}\": {s}", .{ key, json }) catch return;
                clipboard.writeText(text) catch {};
                self.status_message = "Copied the setting as JSON.";
            },
            .copy_url => if (self.input.clipboard) |clipboard| {
                const url = std.fmt.allocPrint(self.arena.allocator(), "vscode://settings/{s}", .{key}) catch return;
                clipboard.writeText(url) catch {};
                self.status_message = "Copied the setting URL.";
            },
            .open_json => try self.openJsonForSetting(),
        }
    }

    fn resetValue(self: *SettingsEditor2, key: []const u8) !void {
        const overrides = configuration.Overrides{
            .resource = switch (self.target) {
                .folder => |folder| folder,
                else => null,
            },
            .override_identifier = self.tree.view_state.language_filter,
        };
        self.writing_setting = true;
        defer self.writing_setting = false;
        self.input.configuration.updateResourceValue(key, null, overrides, self.target.configurationTarget()) catch {
            self.status_message = "The setting could not be reset.";
            return;
        };
        try self.rebuild();
        self.status_message = "Reset the setting.";
    }

    fn currentRow(self: *SettingsEditor2) ?Row {
        if (self.selected_row >= self.rows.items.len) return null;
        return self.rows.items[self.selected_row];
    }

    fn beginEdit(self: *SettingsEditor2) !void {
        const row = self.currentRow() orelse return;
        if (row.kind != .setting) return;
        const setting = row.element.setting.?;
        switch (setting.value_type) {
            .boolean => try self.toggleCurrent(),
            .enum_value => {
                if (self.enum_controls.get(self.selected_row)) |control| {
                    openSelect(control);
                } else {
                    const line = row.top + row.control_line;
                    self.scroll_top = @min(line, @max(self.scroll_top, line + 1 -| self.listHeight()));
                    self.open_enum_on_paint = true;
                }
            },
            .integer, .number, .nullable_integer, .nullable_number, .string, .multiline_string => {
                self.editing_row = self.selected_row;
                self.editing_json = false;
                const text = valueText(self.arena.allocator(), row.element.value) catch "";
                try self.edit_box.setValue(text);
                self.edit_box.focused = true;
                self.setFocus(.setting_control);
            },
            .array, .object, .boolean_object, .include, .exclude => {
                const items = row.items orelse return self.openJsonForSetting();
                self.closeListWidget();
                self.list_widget = settingsWidgets.ListSettingWidget.init(self.allocator, items);
                self.setFocus(.setting_control);
                self.revealListItem();
            },
            .complex_object => try self.beginJsonEdit(row),
            else => try self.openJsonForSetting(),
        }
    }

    fn beginJsonEdit(self: *SettingsEditor2, row: Row) !void {
        const arena = self.arena.allocator();
        const text = if (row.element.value) |value|
            try std.json.Stringify.valueAlloc(arena, value.*, .{})
        else
            "null";
        self.editing_row = self.selected_row;
        self.editing_json = true;
        try self.edit_box.setValue(text);
        self.edit_box.focused = true;
        self.setFocus(.setting_control);
        self.status_message = "Editing the value as JSON. Enter commits; Escape cancels. Ctrl+J opens the file.";
    }

    fn closeListWidget(self: *SettingsEditor2) void {
        if (self.list_widget) |*widget| {
            widget.deinit();
            self.list_widget = null;
            self.setFocus(.setting_tree);
        }
    }

    fn revealListItem(self: *SettingsEditor2) void {
        const widget = self.list_widget orelse return;
        const row = self.currentRow() orelse return;
        const line = row.top + row.control_line + widget.selected;
        self.scroll_top = @min(line, @max(self.scroll_top, line + 1 -| self.listHeight()));
    }

    fn applyListAction(self: *SettingsEditor2, action: settingsWidgets.ListSettingWidget.Action) !void {
        switch (action) {
            .none => self.revealListItem(),
            .cancel => {
                self.closeListWidget();
                self.status_message = null;
            },
            .accept, .toggle, .remove => {
                const widget = &self.list_widget.?;
                var scratch = std.heap.ArenaAllocator.init(self.allocator);
                defer scratch.deinit();
                const arena = scratch.allocator();
                const value = widget.changedValue(arena, action) catch |err| switch (err) {
                    error.InvalidItem => {
                        self.status_message = "Enter a value of the required type.";
                        return;
                    },
                    error.InvalidKey => {
                        self.status_message = "Enter a unique, non-empty key.";
                        return;
                    },
                    else => return err,
                };
                const key = try arena.dupe(u8, widget.items.setting.key);
                if (widget.items.patterns() and value.object.count() == 0) {
                    try self.resetValue(key);
                } else try self.updateValue(key, try configuration.cloneValue(arena, value));
            },
        }
    }

    fn openJsonForSetting(self: *SettingsEditor2) !void {
        const arena = self.arena.allocator();
        const path = switch (self.target) {
            .user => self.input.settingsPath(),
            .workspace => blk: {
                if (self.input.workspace) |workspace| {
                    if (workspace.getWorkspace().configuration) |settings_file| break :blk settings_file;
                    if (workspace.getWorkspace().folders.items.len > 0) {
                        break :blk try workspace_config.folderSettingsPath(arena, workspace.getWorkspace().folders.items[0].resource);
                    }
                }
                break :blk self.input.settingsPath();
            },
            .folder => |folder| try workspace_config.folderSettingsPath(arena, folder),
        } orelse {
            self.status_message = "No settings file is available for this target.";
            return;
        };
        try self.input.editor_service.openEditor(path, .{ .preferred_group = .source, .force_text = true });
        self.status_message = "Opened the settings file for this value.";
    }

    fn cancelEdit(self: *SettingsEditor2) void {
        self.editing_row = null;
        self.editing_json = false;
        self.setFocus(.setting_tree);
        self.edit_box.focused = false;
    }

    fn commitEdit(self: *SettingsEditor2) !void {
        const index = self.editing_row orelse {
            self.setFocus(.setting_tree);
            return;
        };
        if (index >= self.rows.items.len) return;
        const row = self.rows.items[index];
        const setting = row.element.setting.?;
        const text = self.edit_box.getValue();
        if (self.editing_json) {
            var parsed = std.json.parseFromSlice(std.json.Value, self.allocator, text, .{}) catch {
                self.status_message = "Invalid JSON value.";
                return;
            };
            defer parsed.deinit();
            try self.updateValue(setting.key, parsed.value);
            if (self.status_message != null) return;
            self.editing_row = null;
            self.editing_json = false;
            self.edit_box.focused = false;
            self.setFocus(.setting_tree);
            return;
        }
        var value: std.json.Value = undefined;
        switch (setting.value_type) {
            .integer, .nullable_integer => {
                const parsed = std.fmt.parseInt(i64, std.mem.trim(u8, text, " "), 10) catch {
                    self.status_message = "Enter a whole number.";
                    return;
                };
                value = .{ .integer = parsed };
            },
            .number, .nullable_number => {
                const parsed = std.fmt.parseFloat(f64, std.mem.trim(u8, text, " ")) catch {
                    self.status_message = "Enter a number.";
                    return;
                };
                value = .{ .float = parsed };
            },
            else => value = .{ .string = try self.arena.allocator().dupe(u8, text) },
        }
        try self.updateValue(setting.key, value);
        if (self.status_message != null) return;
        self.editing_row = null;
        self.editing_json = false;
        self.edit_box.focused = false;
        self.setFocus(.setting_tree);
    }

    fn onConfigurationChanged(change: configuration.Change, self: *SettingsEditor2) !void {
        if (self.writing_setting) return;
        if (change.source == .DEFAULT and change.keys.len == 0) return self.rebuild();
        for (change.keys) |key| {
            if (self.catalog.getSetting(key) != null) return self.rebuild();
        }
        if (change.overrides.len != 0) try self.rebuild();
    }

    fn onSettingChange(context: *anyopaque, key: []const u8, value: std.json.Value) void {
        const self: *SettingsEditor2 = @ptrCast(@alignCast(context));
        for (self.rows.items, 0..) |row, index| {
            if (row.kind == .setting and std.mem.eql(u8, row.element.id, key)) {
                self.selected_row = index;
                self.setFocus(.setting_tree);
                break;
            }
        }
        self.updateValue(key, value) catch {};
    }

    fn toggleCurrent(self: *SettingsEditor2) !void {
        const row = self.currentRow() orelse return;
        if (self.checkboxes.get(self.selected_row)) |toggle| return toggle.activate();
        const current = if (row.element.value) |value| (value.* == .bool and value.bool) else false;
        try self.updateValue(row.element.setting.?.key, .{ .bool = !current });
    }

    fn activeSelect(self: *SettingsEditor2) ?*ui.Select {
        const control = self.enum_controls.get(self.selected_row) orelse return null;
        return if (control.isOpen()) control else null;
    }

    fn openSelect(control: *ui.Select) void {
        if (control.currentElement()) |node| _ = node.focus();
        _ = control.openPopup();
    }

    fn rowAnchor(self: *SettingsEditor2, row: Row) contextMenuHandler.Anchor {
        return .{ .x = self.origin_x + self.listX() + 1, .y = self.origin_y + self.bodyTop() + ((row.top + row.control_line) -| self.scroll_top) };
    }

    pub fn updateValue(self: *SettingsEditor2, key: []const u8, value: std.json.Value) !void {
        self.status_message = null;
        if (self.tree.getElementsByName(key)) |element| {
            if (element.setting) |setting| {
                if (setting.validator) |validator| {
                    if (try validator.validate(self.arena.allocator(), value)) |message| {
                        self.status_message = message;
                        return;
                    }
                }
            }
        }
        const overrides = configuration.Overrides{
            .resource = switch (self.target) {
                .folder => |folder| folder,
                else => null,
            },
            .override_identifier = self.tree.view_state.language_filter,
        };
        self.writing_setting = true;
        defer self.writing_setting = false;
        self.input.configuration.updateResourceValue(key, value, overrides, self.target.configurationTarget()) catch |err| {
            self.status_message = switch (err) {
                error.UnsupportedConfigurationTarget => "This setting cannot be written to the selected target.",
                error.NoWritableUserSettings => "No writable user settings file.",
                error.NoWorkspaceFolder => "No workspace folder is open.",
                error.InvalidConfiguration => "The settings file contains invalid JSON.",
                else => "The setting could not be updated.",
            };
            return;
        };
        try self.rebuild();
    }

    fn chooseCategory(self: *SettingsEditor2, index: usize) !void {
        if (index >= self.toc.rows.items.len) return;
        self.selected_toc = index;
        try self.toc.select(self.toc.rows.items[index].group.id);
        self.selected_row = 0;
        self.scroll_top = 0;
        self.toc.scroll = @min(index, @max(self.toc.scroll, index + 1 -| self.listHeight()));
        self.editing_row = null;
        try self.refreshRows();
    }

    fn settingLinkAt(self: *SettingsEditor2, row: Row, line: usize, x: usize) ?[]const u8 {
        if (line < row.title.len or line - row.title.len >= row.description.len) return null;
        var column = self.listX() + 1 + row.descriptionInset();
        if (x < column) return null;
        for (row.description[line - row.title.len]) |span| {
            column += markdown.textWidth(span.text);
            if (x < column) {
                const link = span.link orelse return null;
                return if (link.len > 1 and link[0] == '#') link[1..] else null;
            }
        }
        return null;
    }

    fn revealSetting(self: *SettingsEditor2, key: []const u8) !void {
        // Rebuilding the list releases the wrapped span containing the link.
        const id = try self.allocator.dupe(u8, key);
        defer self.allocator.free(id);
        for (0..3) |attempt| {
            for (self.rows.items, 0..) |row, i| {
                if (row.kind == .setting and std.mem.eql(u8, row.element.id, id)) {
                    self.selected_row = i;
                    self.setFocus(.setting_tree);
                    self.clampScroll();
                    return;
                }
            }
            if (attempt == 0 and self.toc.selected != null) {
                self.toc.clearSelection();
                try self.refreshRows();
            } else if (attempt != 2) {
                const query = try std.fmt.allocPrint(self.allocator, "@id:{s}", .{id});
                defer self.allocator.free(query);
                self.setOptions(query, self.target);
            }
        }
    }

    pub fn pointerAt(self: *SettingsEditor2, x: usize, y: usize) !?ui.Pointer {
        if (y == 0) {
            if (self.searchActionRect(.filter).contains(x)) return .pointer;
            if (self.searchActionRect(.clear).contains(x)) return if (self.search_box.getValue().len != 0) .pointer else .default;
            return .text;
        }
        if (self.hitsClearFilters(x, y)) return .pointer;
        if (self.settings_count == 0 and y >= self.bodyTop()) return .default;
        if (y == 1 or x < self.tocWidth()) return .pointer;
        if (self.rowAt(y)) |hit| if (self.isControlHit(self.rows.items[hit.index], hit.line, x) or self.settingLinkAt(self.rows.items[hit.index], hit.line, x) != null) return .pointer;
        return .default;
    }

    fn rowAt(self: *SettingsEditor2, y: usize) ?struct { index: usize, line: usize } {
        if (y < self.bodyTop() or y >= self.height) return null;
        const line = self.scroll_top + y - self.bodyTop();
        for (self.rows.items, 0..) |row, index| {
            if (line < row.top + row.height) return .{ .index = index, .line = line - row.top };
        }
        return null;
    }

    fn isControlHit(self: *SettingsEditor2, row: Row, line: usize, x: usize) bool {
        if (row.kind == .group or x < self.listX() + 1) return false;
        if (row.element.setting.?.value_type == .enum_value and x >= self.listX() + 1 + settingsTree.SettingEnumRenderer.max_width) return false;
        if (isNumber(row) or row.element.setting.?.value_type == .string or row.element.setting.?.value_type == .multiline_string) {
            if (x >= self.listX() + 1 + fieldWidth(row, self.width -| (self.listX() + 2))) return false;
        }
        return if (row.boolean or row.items != null) line >= row.control_line and line < row.height - 1 - row.deprecation.len else line == row.control_line;
    }

    fn scrollView(self: *SettingsEditor2, toc: bool) ?*ui.ScrollView {
        const view = if (toc) &self.toc_view else &self.results_view;
        return if (view.*) |*v| v else null;
    }

    fn saveScroll(self: *SettingsEditor2, toc: bool, view: *const ui.ScrollView) void {
        if (toc) self.toc.scroll = view.scrollTop() else if (self.show_defaults) self.defaults_scroll = view.scrollTop() else self.scroll_top = view.scrollTop();
    }

    fn dragScroll(self: *SettingsEditor2, y: usize) void {
        const drag = self.drag orelse return;
        const view = self.scrollView(drag.toc) orelse return;
        view.scrollThumbTo((y + self.origin_y) -| ui.cell.snap(view.root.boundingRect().floatY()), drag.grab);
        self.saveScroll(drag.toc, view);
    }

    fn capturedScroll(ctx: *anyopaque, input: windowDispatch.PointerInput) bool {
        const self: *SettingsEditor2 = @ptrCast(@alignCast(ctx));
        self.dragScroll(input.y -| self.origin_y);
        if (input.kind != .move) self.drag = null;
        return true;
    }

    fn cancelScroll(ctx: *anyopaque) void {
        const self: *SettingsEditor2 = @ptrCast(@alignCast(ctx));
        self.drag = null;
    }

    fn handleScrollMouse(self: *SettingsEditor2, event: *const ui.MouseEvent) bool {
        if (self.drag != null and (event.kind == .move or event.kind == .up)) {
            self.dragScroll(event.y);
            if (event.kind == .up) {
                self.drag = null;
                if (self.window) |window| window.releasePointer(self);
            }
            return true;
        }
        const toc = !self.show_defaults and event.x < self.tocWidth();
        const view = self.scrollView(toc) orelse return false;
        var rect = view.root.boundingRect();
        rect.x = rect.x.sub(ui.LayoutUnit.fromUsize(self.origin_x));
        rect.y = rect.y.sub(ui.LayoutUnit.fromUsize(self.origin_y));
        if (event.x < rect.x.snap() or event.x >= rect.right().snap() or event.y < rect.y.snap() or event.y >= rect.bottom().snap()) return false;
        if (event.kind == .wheel) {
            _ = view.scrollBy(event.delta_y);
            self.saveScroll(toc, view);
            return true;
        }
        if (!view.hasVerticalScrollbar() or event.x < rect.x.snap() + view.viewportWidth()) return false;
        if (event.kind == .down and event.button == .left) {
            const row = event.y - rect.y.snap();
            const thumb = view.verticalThumbTop();
            const on_thumb = row >= thumb and row < thumb + view.thumb_height;
            if (!on_thumb and self.input.configuration.getBool("workbench.list.scrollByPage", false)) {
                const page: i32 = @intCast(view.viewport_height);
                _ = view.scrollBy(if (row < thumb) -page else page);
                self.saveScroll(toc, view);
                return true;
            }
            const grab = if (on_thumb) row - thumb else view.thumb_height / 2;
            self.drag = .{ .toc = toc, .grab = grab };
            self.dragScroll(event.y);
            if (self.window) |window| window.capturePointer(.{ .context = self, .dispatch = capturedScroll, .cancel = cancelScroll });
        }
        return true;
    }

    // Controls receive the original window event. Only uncanceled presses
    // and scrolling bubble to the settings tree and query actions.
    fn onMouse(context: ?*anyopaque, event: *ui.MouseEvent) void {
        const self: *SettingsEditor2 = @ptrCast(@alignCast(context.?));
        if (event.default_prevented) return;
        var local = event.*;
        local.x -|= self.origin_x;
        local.y -|= self.origin_y;
        if (event.kind == .move) if (event.document.?.defaultView()) |window| {
            window.pointer = (self.pointerAt(local.x, local.y) catch null) orelse .default;
        };
        const handled = self.handleMouseDefault(&local) catch |err| {
            std.log.warn("Settings input failed: {s}", .{@errorName(err)});
            return;
        };
        if (handled) {
            // The search toolbar places focus itself (clearSearchResults).
            // Tree presses still need the document's normal blur and focus.
            if (event.kind == .down and local.y == 0) event.preventDefault();
            event.stopPropagation();
        }
    }

    fn handleMouseDefault(self: *SettingsEditor2, event: *const ui.MouseEvent) !bool {
        const toc_width = self.tocWidth();
        if (self.handleScrollMouse(event)) return true;
        if (self.show_defaults) return false;
        if (event.kind != .down) return false;
        // The window activates buttons and checkboxes on matching release.
        if (event.button == .left and ui.Window.activationControl(event.target.?) != null) return false;
        if (self.suggestion_visible and event.y >= 3 and event.y - 3 < self.suggestionWindow().len and event.x >= 1 and event.x < 1 + self.suggestionWidth()) {
            self.suggestion_index = (self.suggestion_index + 1 -| self.suggestionWindow().len) + event.y - 3;
            try self.applySuggestion();
            return true;
        }
        if (event.y != 0) self.setSuggestionVisible(false);
        if (self.list_widget != null) {
            if (self.rowAt(event.y)) |hit| {
                const row = self.rows.items[hit.index];
                const widget = &self.list_widget.?;
                if (hit.index == self.selected_row and self.isControlHit(row, hit.line, event.x) and hit.line - row.control_line == widget.selected) {
                    if (widget.activeInput() != null) return true;
                }
            }
            self.closeListWidget();
        }
        if (self.editing_row) |index| {
            if (self.rowAt(event.y)) |hit| {
                if (hit.index == index and self.isControlHit(self.rows.items[index], hit.line, event.x)) {
                    return true;
                }
            }
            self.cancelEdit();
        }
        const anchor = contextMenuHandler.Anchor{ .x = self.origin_x + event.x, .y = self.origin_y + event.y, .opening_press = true };
        if (event.y == 0) {
            const filter = self.searchActionRect(.filter);
            if (filter.contains(event.x)) {
                if (event.button == .left) try self.showFilterMenu(filter);
            } else if (self.searchActionRect(.clear).contains(event.x)) {
                if (event.button == .left and self.search_box.getValue().len > 0) try self.clearSearchResults();
            } else self.focusSearch();
            return true;
        }
        if (event.y == 1) {
            if (event.x >= 1 and event.x < 6) {
                self.target = .user;
            } else if (self.input.workspace) |workspace| {
                if (event.x >= 8 and event.x < 18 and workspace.getWorkbenchState() != .EMPTY) {
                    self.target = .workspace;
                } else if (event.x >= 20 and workspace.getWorkbenchState() == .WORKSPACE) {
                    try self.showFolderMenu(anchor);
                    return true;
                } else return false;
            } else return false;
            try self.rebuild();
            return true;
        }
        if (event.button == .left and self.hitsClearFilters(event.x, event.y)) {
            try self.clearSearchFilters();
            return true;
        }
        if (event.y < self.bodyTop()) return false;
        if (event.x < toc_width) {
            const index = self.toc.scroll + event.y - self.bodyTop();
            if (index >= self.toc.rows.items.len) return false;
            const row = self.toc.rows.items[index];
            if (row.collapsible and event.x < row.depth * 2 + 2) {
                try self.toc.toggle(row);
                try self.toc.refresh(self.tree.root.?);
            }
            try self.chooseCategory(index);
            self.setFocus(.table_of_contents);
            return true;
        }
        const hit = self.rowAt(event.y) orelse return false;
        const row = self.rows.items[hit.index];
        const was_selected = self.selected_row == hit.index and self.current_focus_context != .search;
        self.selected_row = hit.index;
        self.setFocus(.setting_tree);
        if (event.button == .right and row.kind == .setting) {
            self.showRowContextMenu(row.element.setting.?, anchor);
        } else if (self.settingLinkAt(row, hit.line, event.x)) |key| {
            try self.revealSetting(key);
        } else if (self.isControlHit(row, hit.line, event.x)) {
            if (row.element.setting.?.value_type == .enum_value) {
                self.setFocus(.setting_control);
                return true;
            }
            if (row.items) |items| if (hit.line == row.control_line + items.count()) return true;
            try self.beginEdit();
            if (self.list_widget) |*widget| {
                const item = hit.line - row.control_line;
                widget.selected = item;
                const width = self.width -| (self.listX() + 2);
                if (was_selected and width > 16 and event.x >= self.width -| 9 and item < widget.items.count()) {
                    try self.applyListAction(.remove);
                } else {
                    try widget.edit(item);
                    self.revealListItem();
                }
            }
        }
        return true;
    }

    fn showFolderMenu(self: *SettingsEditor2, anchor: contextMenuHandler.Anchor) !void {
        const service = self.input.context_menu orelse return;
        const workspace = self.input.workspace orelse return;
        const Action = struct {
            pane: *SettingsEditor2,
            index: usize,
            pub fn run(action: *@This()) !void {
                const folders = action.pane.input.workspace.?.getWorkspace().folders.items;
                if (action.index >= folders.len) return;
                action.pane.target = .{ .folder = folders[action.index].resource };
                try action.pane.rebuild();
            }
        };
        const menu = try contextMenuHandler.Menu.init(self.allocator, @as(u8, 0), struct {
            fn run(_: *u8, _: []const u8) !void {}
        }.run);
        errdefer menu.deinit();
        for (workspace.getWorkspace().folders.items, 0..) |folder, i|
            try menu.addAction(folder.resource, folder.name, null, Action{ .pane = self, .index = i });
        try service.showContextMenu(menu, anchor);
    }
};

const SettingFocusBinding = struct {
    pane: *SettingsEditor2,
    row: usize,

    fn onFocus(context: ?*anyopaque, _: *ui.event.FocusEvent) void {
        const self: *@This() = @ptrCast(@alignCast(context orelse return));
        self.pane.onSettingControlFocus(self.row);
    }
};

fn onSearchFocus(context: ?*anyopaque, _: *ui.event.FocusEvent) void {
    const self: *SettingsEditor2 = @ptrCast(@alignCast(context orelse return));
    self.setFocus(.search);
}

fn addText(parent: *ui.Node, x: usize, y: usize, width: usize, text: []const u8, style: ui.Style) !void {
    try addTextWithClass(parent, x, y, width, .{ .text = text }, style, null);
}

fn addTextWithClass(parent: *ui.Node, x: usize, y: usize, width: usize, span: markdown.Span, style: ui.Style, class: ?settingsCss.Class) !void {
    const doc = parent.ownerDocument();
    const node = try doc.createElement(.div);
    if (class) |id| try node.addClass(id);
    try node.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = @floatFromInt(x) },
        .top = .{ .cells = @floatFromInt(y) },
        .width = .{ .cells = @floatFromInt(width) },
        .height = .{ .cells = 1 },
        .overflow = .hidden,
        .white_space = .pre,
        .text_overflow = style.text_overflow,
        .color = style.color,
        .background = style.background,
        .bold = style.bold,
        .italic = style.italic,
        .underline = style.underline,
        .dim = style.dim,
    });
    if (span.text.len > 0) _ = try node.appendChild(try span.createNode(doc));
    _ = try parent.appendChild(node);
}

fn addSpans(parent: *ui.Node, x: usize, y: usize, width: usize, spans: []const markdown.Span, fg: ui.Color, class: settingsCss.Class) !void {
    const doc = parent.ownerDocument();
    var column: usize = 0;
    for (spans) |span| {
        if (column >= width) break;
        const cells = doc.measureText(span.text);
        var style = span.style.toUiStyle();
        style.color = style.color orelse fg;
        try addTextWithClass(parent, x + column, y, @min(width - column, cells), span, style, class);
        column += cells;
    }
}

fn addBox(parent: *ui.Node, x: usize, y: usize, width: usize, height: usize, color: ui.Color) !void {
    const doc = parent.ownerDocument();
    const node = try doc.createElement(.div);
    try node.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = @floatFromInt(x) },
        .top = .{ .cells = @floatFromInt(y) },
        .width = .{ .cells = @floatFromInt(width) },
        .height = .{ .cells = @floatFromInt(height) },
        .background = color,
    });
    _ = try parent.appendChild(node);
}

const pane_mod = @import("../../../browser/parts/editor/editorPane.zig");
const EditorInput = @import("../../../common/editor/editorInput.zig").EditorInput;

pub fn fromTab(tab: *pane_mod.Tab) ?*SettingsEditor2 {
    if (!std.mem.eql(u8, tab.input.type_id, preferencesEditorInput.SettingsEditor2Input.ID)) return null;
    return @ptrCast(@alignCast((tab.registered_pane orelse return null).context));
}

const contextkeys = @import("../../../../platform/contextkey/common/contextkey.zig");

// The terminal shares a command context across editor groups. Project the
// active pane's keys when switching editors, including between two Settings
// panes. Hidden panes must not publish pending search changes into this scope.
pub const PaneFactory = struct {
    opening: *@import("../../../services/editor/browser/editorService.zig").EditorOpening,
    editors: @import("../../../services/editor/common/editorService.zig").IEditorService,
    keys: contextkeys.IContextKeyService,
    in_editor: contextkeys.IContextKey = undefined,
    search_focus: contextkeys.IContextKey = undefined,
    has_value: contextkeys.IContextKey = undefined,
    suggest_visible: contextkeys.IContextKey = undefined,
    editor_listener: ?@import("../../../../base/common/event.zig").SignalSubscription = null,
    focus_listener: ?usize = null,

    fn activePane(self: *PaneFactory) ?*SettingsEditor2 {
        const pane = self.editors.activeEditorPane() orelse return null;
        return fromTab(pane_mod.Tab.fromInterface(pane) orelse return null);
    }

    fn update(self: *PaneFactory, pane: ?*SettingsEditor2) void {
        self.in_editor.set(.{ .boolean = if (pane) |p| !p.show_defaults else false });
        self.has_value.set(.{ .boolean = if (pane) |p| p.search_box.getValue().len != 0 else false });
        self.suggest_visible.set(.{ .boolean = if (pane) |p| p.suggestion_visible else false });
        self.updateFocus(pane);
    }

    fn updateFocus(self: *PaneFactory, pane: ?*SettingsEditor2) void {
        const focused = self.keys.getContextKeyValue("editorFocus");
        self.search_focus.set(.{ .boolean = focused == .boolean and focused.boolean and pane != null and pane.?.searchFocused() });
    }

    fn onActiveEditorChanged(self: *PaneFactory) !void {
        self.update(self.activePane());
    }

    fn onContextChanged(event: contextkeys.ContextKeyChangeEvent, context: *anyopaque) !void {
        if (!event.affectsSome(&.{"editorFocus"})) return;
        const self: *PaneFactory = @ptrCast(@alignCast(context));
        self.updateFocus(self.activePane());
    }

    pub fn dispose(self: *PaneFactory) void {
        if (self.editor_listener) |listener| listener.dispose();
        if (self.focus_listener) |listener| self.keys.unlisten(listener);
    }

    pub fn register(self: *PaneFactory, registry: *@import("../../../browser/parts/editor/editorPaneRegistry.zig").Registry, icon_registry: *@import("../../../../platform/theme/common/iconRegistry.zig").IconRegistry) !void {
        self.in_editor = try self.keys.createKey(preferences.CONTEXT_SETTINGS_EDITOR, .{ .boolean = false });
        self.search_focus = try self.keys.createKey(preferences.CONTEXT_SETTINGS_SEARCH_FOCUS, .{ .boolean = false });
        self.has_value = try self.keys.createKey("settingsSearchHasValue", .{ .boolean = false });
        self.suggest_visible = try self.keys.createKey("suggestWidgetVisible", .{ .boolean = false });
        self.editor_listener = try self.editors.on_did_active_editor_change.listenSignal(self, onActiveEditorChanged);
        self.focus_listener = try self.keys.listen(.{ .context = self, .callback = onContextChanged });
        try icons.register(icon_registry);
        try registry.registerEditorPane(.{ .id = SettingsEditor2.ID, .input_type_id = preferencesEditorInput.SettingsEditor2Input.ID, .context = self, .create = createTab });
    }
};

fn createTab(context: *anyopaque, input: *EditorInput, placement: @import("../../../browser/parts/editor/editorPaneRegistry.zig").PanePlacement) !*pane_mod.Tab {
    const factory: *PaneFactory = @ptrCast(@alignCast(context));
    const opening = factory.opening;
    const settings: *preferencesEditorInput.SettingsEditor2Input = @ptrCast(@alignCast(input.impl orelse return error.InvalidEditorInput));
    const pane = try SettingsEditor2.init(opening.allocator, opening.io, settings, opening.window_events);
    pane.search_box.copy_support = opening.copy_support;
    pane.edit_box.copy_support = opening.copy_support;
    if (opening.theme_palette) |palette| pane.setThemeColors(palette.*);
    var control = pane_mod.RegisteredPane.init(pane);
    control.focus = struct {
        fn focus(ctx: *anyopaque) void {
            const editor: *SettingsEditor2 = @ptrCast(@alignCast(ctx));
            editor.focus();
        }
    }.focus;
    control.set_input_options = setInputOptions;
    const tab = pane_mod.Tab.initRegisteredPane(opening.view_factory, opening.allocator, opening.io, input, placement.width, placement.height, "Settings", false, control) catch |err| {
        pane.deinit();
        return err;
    };
    errdefer tab.deinit();
    if (opening.code_editor.language_catalog.*) |catalog| try tab.editor.applyLanguageCatalog(catalog);
    pane.tree.languages = tab.editor.language_service;
    setInputOptions(pane, input);
    pane.factory = factory;
    return tab;
}

fn setInputOptions(context: *anyopaque, input: *EditorInput) void {
    const pane: *SettingsEditor2 = @ptrCast(@alignCast(context));
    const settings: *preferencesEditorInput.SettingsEditor2Input = @ptrCast(@alignCast(input.impl.?));
    pane.setOptions(settings.pending_query, settings.pending_target);
    if (settings.show_defaults or pane.show_defaults) pane.setDefaultSettings(if (settings.show_defaults) settings.defaults else null);
}
