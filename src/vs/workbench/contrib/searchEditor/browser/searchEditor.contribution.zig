// Port of the editor creation and command registration in
// src/vs/workbench/contrib/searchEditor/browser/searchEditor.contribution.ts.
// Native search editors mount into an existing editor group using the same
// search service, result snapshot and window completion queue as the Search view.
const std = @import("std");
const ui = @import("ui");
const Allocator = std.mem.Allocator;
const search_editor = @import("searchEditor.zig");
const search_view_mod = @import("../../search/browser/searchViewTerminal.zig");
const ThemeColors = @import("../../../browser/themeColors.zig").ThemeColors;
const search_editor_serialization = @import("searchEditorSerialization.zig");
const search_editor_input_mod = @import("searchEditorInput.zig");
const SearchEditorInput = search_editor_input_mod.SearchEditorInput;
const Tab = @import("../../../browser/parts/editor/editorPane.zig").Tab;
const GroupView = @import("../../../browser/parts/editor/editorGroupView.zig").EditorGroupView(*Tab);
const EditorPart = @import("../../../browser/parts/editor/editorPart.zig").EditorPart(GroupView);
const WorkspaceContextService = @import("../../../services/workspaces/common/workspaceContextService.zig").WorkspaceContextService;
const ConfigurationService = @import("../../../services/configuration/browser/configurationService.zig").ConfigurationService;
const search_types = @import("../../../services/search/common/search.zig");
const Range = @import("../../../../editor/common/core/range.zig").Range;
const actions = @import("../../../../platform/actions/common/actions.zig");
const keys = @import("../../../../base/common/keyCodes.zig");
const Expr = @import("../../../../platform/contextkey/common/contextkey.zig").Expr;
const search_editor_id = "workbench.editor.searchEditor";
const active_search_editor = Expr{ .Equals = .{ .key = "activeEditor", .value = .{ .string = search_editor_id } } };
// The terminal dispatches shortcuts in window scope. Restrict the editor
// binding to focus in the Search Editor, including its query controls.
const in_search_editor = Expr{ .And = @constCast(&[_]*const Expr{ &active_search_editor, &.{ .Defined = "editorFocus" } }) };
const ServicesAccessor = @import("../../../../platform/instantiation/common/instantiation.zig").ServicesAccessor;

const EditorOpening = @import("../../../services/editor/browser/editorService.zig").EditorOpening;
const pane_registry = @import("../../../browser/parts/editor/editorPaneRegistry.zig");
const EditorInput = @import("../../../common/editor/editorInput.zig").EditorInput;
const IconRegistry = @import("../../../../platform/theme/common/iconRegistry.zig").IconRegistry;

pub fn registerPane(opening: *EditorOpening, panes: *pane_registry.Registry, icons: *IconRegistry) !void {
    _ = try icons.registerIcon(SearchEditorInput.icon_id, .{ .theme_icon = @import("../../../../base/common/codicons.zig").Codicon.search }, "Icon of the search editor label.");
    try panes.registerEditorPane(.{ .id = search_editor_id, .input_type_id = SearchEditorInput.ID, .context = opening, .create = createPane });
}

fn createPane(context: *anyopaque, base: *EditorInput, _: pane_registry.PanePlacement) !*Tab {
    const opening: *EditorOpening = @ptrCast(@alignCast(context));
    const input = SearchEditorInput.fromBase(base) orelse return error.InvalidEditorInput;
    const tab = try opening.allocator.create(Tab);
    errdefer opening.allocator.destroy(tab);
    input.search_editor.form.setCopySupport(opening.copy_support);
    Header.setTheme(input, if (opening.theme_palette) |palette| palette.* else null);
    const height_listener = try input.search_editor.form.on_did_height_change.listenSignal(tab, Header.reLayout);
    errdefer height_listener.dispose();
    const focus_listener = try input.search_editor.on_did_change_query_focus.listenSignal(tab, Header.onQueryFocusChanged);
    errdefer focus_listener.dispose();
    tab.* = .{
        .allocator = opening.allocator,
        .editor = input.editor,
        .view = try opening.view_factory(opening.allocator, input.editor),
        .file_input = null,
        .input = base,
        .text_editor_header = .{
            .context = input,
            .rows = Header.rows,
            .height_listener = height_listener,
            .focus_listener = focus_listener,
            .set_focused = Header.setFocused,
            .configure = Header.configure,
            .dispose = Header.dispose,
            .set_theme = Header.setTheme,
            .layout = Header.layout,
            .element = Header.element,
        },
    };
    return tab;
}

const Header = struct {
    fn input(ctx: *anyopaque) *SearchEditorInput {
        return @ptrCast(@alignCast(ctx));
    }
    fn reLayout(tab: *Tab) !void {
        if (tab.last_width > 0 and tab.last_height > 0) tab.layoutCells(tab.last_width, tab.last_height);
    }
    fn rows(ctx: *anyopaque) usize {
        return input(ctx).search_editor.headerRows();
    }
    fn onQueryFocusChanged(tab: *Tab) !void {
        // A completed search in an inactive group changes its next focus
        // target without taking focus away from the current editor.
        const query = input(tab.text_editor_header.?.context).search_editor;
        if (query.form.focused or tab.view.hasWidgetFocus()) tab.setEditorFocused(true);
    }
    fn setFocused(ctx: *anyopaque, active: bool) bool {
        const query = input(ctx).search_editor;
        query.form.setFocused(active and query.query_focused);
        return query.form.focused;
    }
    fn setTheme(ctx: *anyopaque, palette: ?*const ThemeColors) void {
        const query = input(ctx).search_editor;
        const bg = if (palette) |colors| colors.colorOr("editor.background", .{ .r = 30, .g = 30, .b = 33 }) else ui.Color{ .r = 30, .g = 30, .b = 33 };
        const fg = if (palette) |colors| colors.colorOr("editor.foreground", .{ .r = 210, .g = 210, .b = 210 }) else ui.Color{ .r = 210, .g = 210, .b = 210 };
        query.form.colors = search_view_mod.resolveWidgetColors(palette, bg, fg);
        if (palette) |colors| query.form.colors.border = colors.colorOr("searchEditor.textInputBorder", query.form.colors.border);
    }
    fn layout(ctx: *anyopaque, parent: *ui.Node, width: usize, height: usize) anyerror!void {
        const query = input(ctx).search_editor;
        if (parent.ownerDocument().defaultView()) |window| query.form.cell_borders = window.cellBorders();
        // The query is positioned in the editor instance's coordinate space.
        try query.renderForm(parent, 0, 0, width, height);
    }
    fn element(ctx: *anyopaque) ?*ui.Node {
        return input(ctx).search_editor.form.element;
    }
    fn configure(ctx: *anyopaque, service: *ConfigurationService) void {
        input(ctx).search_editor.configure(service);
    }
    fn dispose(ctx: *anyopaque) void {
        input(ctx).deinit();
    }
};

pub const SearchEditorFactory = struct {
    allocator: Allocator,
    io: std.Io,
    part: *EditorPart,
    workspace: *WorkspaceContextService,
    configuration: *const ?*ConfigurationService,
    window: *@import("../../../../base/common/windowDispatch.zig").Queue,
    host: struct {
        context: *anyopaque,
        start_search: *const fn (*anyopaque, *const search_types.TextQuery) anyerror!search_types.ISearchJob,
        extra_files: *const fn (*anyopaque, Allocator) anyerror![][]u8,
        ensure_configuration: *const fn (*anyopaque) anyerror!void,
        configure_tab: *const fn (*anyopaque, *Tab) void,
        layout: *const fn (*anyopaque) void,
        focus_editor: *const fn (*anyopaque) void,
        open_match: *const fn (*anyopaque, []const u8, ?Range) anyerror!void,
    },

    fn startSearchEditorJob(context: *anyopaque, query: *const search_types.TextQuery) !search_types.ISearchJob {
        const self: *SearchEditorFactory = @ptrCast(@alignCast(context));
        return self.host.start_search(self.host.context, query);
    }

    fn searchEditorEnvironment(context: *anyopaque) ?search_editor_input_mod.Environment {
        const self: *SearchEditorFactory = @ptrCast(@alignCast(context));
        return .{ .workspace = self.workspace, .configuration = self.configuration.* orelse return null };
    }

    fn searchExtraFiles(context: *anyopaque, allocator: Allocator) ![][]u8 {
        const self: *SearchEditorFactory = @ptrCast(@alignCast(context));
        return self.host.extra_files(self.host.context, allocator);
    }

    fn searchFreePaths(_: *anyopaque, allocator: Allocator, paths: [][]u8) void {
        for (paths) |path| allocator.free(path);
        allocator.free(paths);
    }

    pub fn actionDescriptors(self: *SearchEditorFactory) [2]actions.Action2 {
        return .{
            .{ .command = .{ .id = "search.action.openNewEditor", .title = "Open New Search Editor", .category = "Search" }, .f1 = true, .context = self, .run_fn = openNewSearchEditor },
            .{
                .command = .{ .id = "rerunSearchEditorSearch", .title = "Search Again", .category = "Search Editor", .icon = "search-refresh" },
                .menus = &.{
                    .{ .id = actions.menu_ids.EditorTitle, .group = "navigation", .when = &active_search_editor },
                    .{ .id = actions.menu_ids.CommandPalette, .when = &active_search_editor },
                },
                .keybindings = &.{.{
                    .id = "rerunSearchEditorSearch",
                    .weight = @backingInt(@import("../../../../platform/keybinding/common/keybindingsRegistry.zig").KeybindingWeight.EditorContrib),
                    .when = &in_search_editor,
                    .bindings = .{ .primary = keys.KeyMod.CtrlCmd | keys.KeyMod.Shift | @backingInt(keys.KeyCode.KeyR) },
                }},
                .context = self,
                .run_fn = rerunSearchEditor,
            },
        };
    }

    fn openNewSearchEditor(context: *anyopaque, _: ServicesAccessor) !void {
        const self: *SearchEditorFactory = @ptrCast(@alignCast(context));
        try self.openResults(.{}, .{ .text = "", .match_ranges = &.{} });
    }

    fn rerunSearchEditor(_: *anyopaque, accessor: ServicesAccessor) !void {
        const editors = try accessor.get(@import("../../../services/editor/common/editorService.zig").editor_service_id);
        const input = SearchEditorInput.fromBase(editors.activeEditor() orelse return) orelse return;
        input.search_editor.triggerSearch(0, false);
    }

    pub fn openResults(self: *SearchEditorFactory, config: search_editor.Config, snapshot: search_editor_serialization.Snapshot) !void {
        const pane = self.part.activeView() orelse return error.GroupPaneMissing;
        try self.host.ensure_configuration(self.host.context);
        const configuration = self.configuration.*.?;
        const dims = pane.contentDimensions();
        const query = try search_editor.SearchEditor.init(self.allocator, self.window.io, .{ .context = self, .start_text_search = startSearchEditorJob }, config, configuration);
        const input = SearchEditorInput.init(self.allocator, self.io, config.query, query, snapshot.text, dims.width, dims.height) catch |err| {
            query.deinit();
            return err;
        };
        const tab = pane.createPaneAt(&input.base, .{ .width = dims.width, .height = dims.height }) catch |err| {
            input.deinit();
            return err;
        };
        errdefer tab.deinit();
        try tab.view.setStatusBarVisible(false);
        try query.registerEditorListeners(tab.editor, self.host.context, self.host.open_match);
        try input.setMatchRanges(snapshot.match_ranges);
        try query.setLocations(snapshot.files);
        input.attach(self.window, .{ .context = self, .environment = searchEditorEnvironment, .extra_files = searchExtraFiles, .free_paths = searchFreePaths });
        try pane.tabs.ensureUnusedCapacity(pane.allocator, 1);
        _ = try pane.group.model.openEditor(tab.input, .{ .pinned = true, .active = true });
        errdefer _ = pane.group.model.closeEditor(tab.input, .UNKNOWN, true) catch {};
        try pane.addTab(tab);
        self.host.configure_tab(self.host.context, tab);
        self.host.layout(self.host.context);
        self.host.focus_editor(self.host.context);
        if (config.query.len > 0 and query.form.contextLines() > 0) query.triggerSearch(0, true);
    }
};
