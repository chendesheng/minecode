// Port of `src/vs/workbench/contrib/extensions/browser/extensionsViews.ts`
// and the list wrapper from `extensionsViewer.ts`.
// The view container owns the common search header, and the shared ListWidget
// renders the current query's rows. Gallery work uses a delayed, cancellable
// worker job; inventory and management events rebuild the list. Local
// enablement filters use persisted state rather than a running-host registry.
// Pages are fetched on scrolling. Search completions and some specialized
// query types remain unported.
const std = @import("std");
const support_sort = @import("../../../../../support/sort.zig");
const codicons = @import("../../../../base/common/codicons.zig");
const icon_presentation = @import("../../../../platform/theme/common/iconPresentation.zig");
const Allocator = std.mem.Allocator;
const ui = @import("ui");
const list_mod = @import("../../../../base/browser/ui/list/list.zig");
const list_widget_mod = @import("../../../../base/browser/ui/list/listWidget.zig");
const list_paging = @import("../../../../base/browser/ui/list/listPaging.zig");
const SignalSubscription = @import("../../../../base/common/event.zig").SignalSubscription;
const views = @import("../../../common/views.zig");
const list_renderer = @import("extensionsList.zig");
const list_service = @import("../../../../platform/list/browser/listService.zig");
const extensions_css = @import("./media/extensionsViewlet_css.zig");
const theme_colors = @import("../../../browser/themeColors.zig");
const widgets = @import("extensionsWidgets.zig");
const ListView = @import("../../../../base/browser/ui/list/listView.zig").ListView;
const ViewBody = @import("../../../../base/browser/ui/viewBody.zig").ViewBody;
const model = @import("../common/extensions.zig");
const gallery = @import("../../../../platform/extensionManagement/common/extensionGalleryService.zig");
const paging = @import("../../../../base/common/paging.zig");
const dispatch = @import("../../../../base/common/windowDispatch.zig");
const time = @import("../../../../base/common/timeCompat.zig");
const quick = @import("../../../../platform/quickinput/common/quickInput.zig");
const query_mod = @import("../common/extensionQuery.zig");
const service_mod = @import("extensionsWorkbenchService.zig");
const IExtension = model.IExtension;
const EnablementState = model.EnablementState;
const IContextMenuService = @import("../../../../platform/contextview/browser/contextMenuService.zig").IContextMenuService;
const Anchor = @import("../../../../platform/contextview/browser/contextMenuService.zig").Anchor;
const Menu = @import("../../../../platform/contextview/browser/contextMenuService.zig").Menu;
const INotificationService = @import("../../../../platform/notification/common/notification.zig").INotificationService;

/// Host capability boundary for opening a typed extension editor by identifier.
pub const Host = struct {
    copy_support: *const ui.text_selection.CopySupport = &.{},
    context: *anyopaque,
    open_extension: *const fn (context: *anyopaque, identifier: []const u8) anyerror!void,
    request_frame: *const fn (context: *anyopaque) void,
    statusbar: ?@import("../../../services/statusbar/browser/statusbar.zig").IStatusbarService = null,
    context_menu: ?IContextMenuService = null,
    notifications: ?INotificationService = null,
    theme: list_renderer.ThemeGetter,
    window: ?*dispatch.Queue = null,
};

pub const refresh_action_id = "workbench.extensions.action.refreshExtension";
pub const clear_search_action_id = "workbench.extensions.action.clearExtensionsSearchResults";

const refresh_action = views.TitleAction{ .id = refresh_action_id, .label = "Refresh", .icon = icon_presentation.codicon(codicons.Codicon.refresh, "↻") };
const title_actions = [_]views.TitleAction{refresh_action};

const GalleryJob = struct {
    view: *ExtensionsListView,
    url: []u8,
    text: []u8,
    names: [][]u8,
    page: usize,
    completion: dispatch.Task,
    future: std.Io.Future(anyerror!gallery.Page),
};

fn runGallery(job: *GalleryJob) anyerror!gallery.Page {
    defer job.completion.post();
    const io = job.view.host.window.?.io;
    return dispatch.workerCall(io, queryGallery, .{ job.view.allocator, dispatch.backingIo(io), job.url, job.text, job.names, job.page });
}

fn queryGallery(allocator: Allocator, io: std.Io, url: []const u8, text: []const u8, names: []const []const u8, page: usize) !gallery.Page {
    var query = try query_mod.Query.parse(allocator, text);
    defer query.deinit(allocator);
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const parsed = try parseFilter(arena.allocator(), query.value);
    var criteria: std.ArrayList(gallery.Criterion) = .empty;
    defer criteria.deinit(allocator);
    if ((parsed.updates or parsed.recommended or parsed.ids.len > 0) and names.len == 0) return gallery.Page.parse(allocator, "{\"results\":[]}");
    for (names) |id| try criteria.append(allocator, .{ .filterType = @backingInt(gallery.FilterType.extension_name), .value = id });
    if (parsed.ids.len == 0) {
        if (parsed.text.len > 0) try criteria.append(allocator, .{ .filterType = @backingInt(gallery.FilterType.search_text), .value = parsed.text });
        for (parsed.included_categories) |category| try criteria.append(allocator, .{ .filterType = @backingInt(gallery.FilterType.category), .value = category });
        for (parsed.tags) |tag| try criteria.append(allocator, .{ .filterType = @backingInt(gallery.FilterType.tag), .value = tag });
    }
    const sort: gallery.SortBy = if (std.ascii.eqlIgnoreCase(query.sort_by, "installs")) .installs else if (std.ascii.eqlIgnoreCase(query.sort_by, "rating")) .rating else if (std.ascii.eqlIgnoreCase(query.sort_by, "name")) .name else if (std.ascii.eqlIgnoreCase(query.sort_by, "publishedDate")) .published else if (parsed.recently_published) .published else if (parsed.popular or query.value.len == 0) .installs else .relevance;
    return (gallery.ExtensionGalleryService{ .allocator = allocator, .io = io, .service_url = url }).query(.{ .criteria = criteria.items, .sort_by = sort, .page = page });
}

pub const BuiltinGroup = enum { all, features, themes, languages };

const ExtensionsPagedList = list_service.WorkbenchPagedList(list_mod.Element);

pub const ExtensionsListView = struct {
    pub const ID = model.VIEW_ID;

    allocator: Allocator,
    service: ?*service_mod.ExtensionsWorkbenchService = null,
    host: Host,
    /// Production consumer of `WorkbenchPagedList`: the paged model resolves
    /// every row in the current gallery page synchronously while the wrapper
    /// owns the list, focus handle and ListService registration.
    paged_list: ?*ExtensionsPagedList = null,
    list: *list_widget_mod.ListWidget,
    input_box: ui.InputBox,
    search_element: ?*ui.Node = null,
    input_holder: ?*ui.Node = null,
    search_button: ?*ui.Node = null,
    empty_body: ViewBody = .{},
    list_body: ViewBody = .{},
    input_focused: bool = true,
    focused: bool = false,
    /// Filtered rows; the list elements point at these entries.
    rows: []const *const IExtension = &.{},
    selected_id: std.ArrayList(u8),
    listener: ?SignalSubscription = null,
    recommendations_listener: ?SignalSubscription = null,
    search_request_listener: ?SignalSubscription = null,
    message_buffer: [256]u8 = undefined,
    search_delayer: dispatch.Task = .{},
    gallery_job: ?*GalleryJob = null,
    gallery_loading: bool = false,
    gallery_error: bool = false,
    gallery_kind: service_mod.GalleryKind = .search,
    gallery_pages: paging.PageIterator = .{ .page_size = 50 },
    initial_gallery_search_started: bool = false,
    suggestion_picker: ?*SuggestionPicker = null,
    builtin_group: BuiltinGroup = .all,
    filter_override: ?[]u8 = null,
    query_changed: ?struct { context: *anyopaque, run: *const fn (*anyopaque) void } = null,

    pub fn init(allocator: Allocator, options: struct { service: ?*service_mod.ExtensionsWorkbenchService = null, host: Host, lists: ?*list_service.ListService = null }) !*ExtensionsListView {
        const self = try allocator.create(ExtensionsListView);
        errdefer allocator.destroy(self);
        var input_box = ui.InputBox.init(allocator);
        errdefer input_box.deinit();
        input_box.copy_support = options.host.copy_support;
        input_box.placeholder = "Search Extensions";
        input_box.placeholder_when_focused = true;
        input_box.callback_context = self;
        input_box.on_change = onInputChange;
        input_box.on_enter = onInputEnter;
        self.* = .{
            .allocator = allocator,
            .service = options.service,
            .host = options.host,
            .paged_list = null,
            .list = undefined,
            .input_box = input_box,
            .selected_id = .empty,
        };
        errdefer self.deinitContents();
        const paged_list = try ExtensionsPagedList.init(
            allocator,
            .{
                .context = self,
                .get_height = delegateHeight,
                .get_template_id = delegateTemplateId,
            },
            &.{extensionsPagedRenderer(self)},
            extensionsPagedModel(self),
            .{
                .paged = .{ .multiple_selection_support = false },
                .selection_navigation = false,
            },
        );
        self.paged_list = paged_list;
        self.list = paged_list.paged.widget();
        self.list.view.setSecondaryScrollObserver(.{ .context = self, .callback = onListViewScroll });
        self.search_delayer = .{ .queue = self.host.window, .context = self, .run = startGallery };
        try self.subscribe();
        if (options.lists) |lists| {
            try lists.register(.{
                .context = self,
                .focus = &paged_list.focus,
                .run = runListCommand,
                .selection_count = listSelectionCount,
                .multiple_selection_support = false,
                .scroll_boundary = listScrollBoundary,
                .clear_selection = clearListSelection,
                .has_focus = listHasFocus,
                .selection_indices = listSelectionIndices,
                .set_selection_indices = setListSelectionIndices,
                .focus_indices = listFocusIndices,
                .set_focus_indices = setListFocusIndices,
            });
            paged_list.service = lists;
        }
        // An empty inventory still opens the view.
        self.rebuild() catch {};
        return self;
    }

    fn extensionsPagedRenderer(view: *ExtensionsListView) list_paging.IPagedRenderer(list_mod.Element) {
        return .{
            .context = view,
            .template_id = 0,
            .render_template = renderExtensionTemplate,
            .render_element = renderExtensionElement,
            .render_placeholder = renderExtensionPlaceholder,
            .dispose_template = disposeExtensionTemplate,
        };
    }

    fn renderExtensionPlaceholder(_: *anyopaque, _: usize, _: *anyopaque) anyerror!void {}

    /// Gallery pages are already appended to `rows` by the view; the paged
    /// model exposes every currently loaded row synchronously to the wrapper.
    fn extensionsPagedModel(view: *ExtensionsListView) list_paging.IPagedModel(list_mod.Element) {
        return .{
            .context = view,
            .length = pagedModelLength,
            .is_resolved = pagedModelIsResolved,
            .get = pagedModelGet,
            .resolve = pagedModelResolve,
        };
    }

    fn pagedModelLength(context: *anyopaque) usize {
        const self: *ExtensionsListView = @ptrCast(@alignCast(context));
        return self.rows.len;
    }

    fn pagedModelIsResolved(context: *anyopaque, index: usize) bool {
        const self: *ExtensionsListView = @ptrCast(@alignCast(context));
        return index < self.rows.len;
    }

    fn pagedModelGet(context: *anyopaque, index: usize) list_mod.Element {
        const self: *ExtensionsListView = @ptrCast(@alignCast(context));
        return @ptrCast(self.rows[index]);
    }

    fn pagedModelResolve(
        context: *anyopaque,
        index: usize,
        token: list_paging.CancellationToken,
        completion: list_paging.ResolveCompletion(list_mod.Element),
    ) anyerror!void {
        _ = token;
        const self: *ExtensionsListView = @ptrCast(@alignCast(context));
        if (index >= self.rows.len) return error.IndexOutOfBounds;
        completion.complete(completion.context, .{ .element = @ptrCast(self.rows[index]) });
    }

    fn listSelectionCount(context: *anyopaque) usize {
        const self: *ExtensionsListView = @ptrCast(@alignCast(context));
        return self.list.getSelection().len;
    }

    fn listHasFocus(context: *anyopaque) bool {
        const self: *ExtensionsListView = @ptrCast(@alignCast(context));
        return self.list.getFocus().len > 0;
    }

    fn listSelectionIndices(context: *anyopaque) []const usize {
        const self: *ExtensionsListView = @ptrCast(@alignCast(context));
        return self.list.getSelection();
    }

    fn setListSelectionIndices(context: *anyopaque, indices: []const usize) void {
        const self: *ExtensionsListView = @ptrCast(@alignCast(context));
        self.list.selectOnlyArray(indices);
    }

    fn listFocusIndices(context: *anyopaque) []const usize {
        const self: *ExtensionsListView = @ptrCast(@alignCast(context));
        return self.list.getFocus();
    }

    fn setListFocusIndices(context: *anyopaque, indices: []const usize) void {
        const self: *ExtensionsListView = @ptrCast(@alignCast(context));
        self.list.setFocusIndices(indices);
    }

    fn listScrollBoundary(context: *anyopaque) list_service.ListScrollBoundary {
        const self: *ExtensionsListView = @ptrCast(@alignCast(context));
        return list_service.scrollBoundaryFor(self.list.view.scroll_top, self.list.view.scrollHeight(), self.list.view.viewport_height);
    }

    fn clearListSelection(context: *anyopaque, use_selection_navigation: bool) void {
        const self: *ExtensionsListView = @ptrCast(@alignCast(context));
        self.list.clearSelection(use_selection_navigation);
        self.paged_list.?.focus.notifySelectionChanged();
    }

    pub fn deinit(self: *ExtensionsListView) void {
        self.deinitContents();

        self.allocator.destroy(self);
    }

    fn deinitContents(self: *ExtensionsListView) void {
        self.cancelGallery();
        if (self.suggestion_picker) |picker| picker.view = null;
        self.suggestion_picker = null;
        self.unsubscribe();
        if (self.filter_override) |query| self.allocator.free(query);
        if (self.paged_list) |paged_list| {
            paged_list.deinit();
            self.paged_list = null;
        }
        self.input_box.deinit();
        if (self.search_element) |element| {
            element.remove();
            element.release();
        }
        self.empty_body.deinit();
        self.list_body.deinit();
        self.allocator.free(self.rows);
        self.rows = &.{};
        self.selected_id.deinit(self.allocator);
    }

    pub fn setService(self: *ExtensionsListView, service: ?*service_mod.ExtensionsWorkbenchService) !void {
        self.cancelGallery();
        self.gallery_loading = false;
        self.gallery_error = false;
        self.gallery_pages = .{ .page_size = 50 };
        self.initial_gallery_search_started = false;
        self.unsubscribe();
        self.service = service;
        try self.subscribe();
        try self.rebuild();
    }

    fn subscribe(self: *ExtensionsListView) !void {
        const service = self.service orelse return;
        self.listener = try service.on_change.listenSignal(self, onServiceChange);
        self.recommendations_listener = try service.on_recommendations_change.listenSignal(self, onRecommendationsChange);
        self.search_request_listener = try service.on_search_request.listenDisposable(self, onSearchRequest);
    }

    fn unsubscribe(self: *ExtensionsListView) void {
        if (self.listener) |listener| listener.dispose();
        self.listener = null;
        if (self.recommendations_listener) |listener| listener.dispose();
        self.recommendations_listener = null;
        if (self.search_request_listener) |listener| listener.dispose();
        self.search_request_listener = null;
    }

    fn onServiceChange(self: *ExtensionsListView) !void {
        if (self.queryText().len == 0 or query_mod.Query.isSortInstalled(self.queryText())) if (self.query_changed) |callback| callback.run(callback.context);
        try self.rebuild();
    }

    fn onSearchRequest(query: []const u8, self: *ExtensionsListView) !void {
        if (self.filter_override != null) return;
        try self.input_box.setValue(query);
        self.setInputFocused(true);
        self.requestFrame();
    }

    fn onRecommendationsChange(self: *ExtensionsListView) !void {
        if (self.gallery_kind == .recommended or (self.filter_override == null and containsIgnoreCase(self.queryText(), "@recommended"))) {
            if (self.initial_gallery_search_started or self.gallery_kind == .search) self.searchChanged();
        }
    }

    const SuggestionPicker = struct {
        view: ?*ExtensionsListView,
        allocator: Allocator,
        arena: std.heap.ArenaAllocator,
        before: []const u8,
        after: []const u8,
        fn dispose(self: *SuggestionPicker) void {
            self.arena.deinit();
            self.allocator.destroy(self);
        }
        fn selected(context: *anyopaque, item: ?*const quick.Item) !void {
            const self: *SuggestionPicker = @ptrCast(@alignCast(context));
            defer self.dispose();
            const view = self.view orelse return;
            view.suggestion_picker = null;
            const choice = item orelse return;
            const value = try std.mem.concat(self.arena.allocator(), u8, &.{ self.before, choice.id, self.after });
            try view.input_box.setValue(value);
            const caret = self.before.len + choice.id.len;
            view.input_box.select(.{ .start = caret, .end = caret });
            view.requestFrame();
        }
    };

    pub fn showSuggestions(self: *ExtensionsListView) !void {
        const service = self.service orelse return;
        const input = service.quick_input orelse return;
        const value = self.input_box.getValue();
        const caret = @min(self.input_box.cursor, value.len);
        var start = caret;
        while (start > 0 and !std.ascii.isWhitespace(value[start - 1])) start -= 1;
        const prefix = if (start < caret and value[start] == '@') value[start..caret] else "";
        if (prefix.len == 0) start = caret;
        var end = caret;
        if (prefix.len > 0) while (end < value.len and !std.ascii.isWhitespace(value[end])) : (end += 1) {};
        const picker = try self.allocator.create(SuggestionPicker);
        picker.* = .{ .view = self, .allocator = self.allocator, .arena = .init(self.allocator), .before = "", .after = "" };
        var adopted = false;
        defer if (!adopted) picker.dispose();
        const allocator = picker.arena.allocator();
        picker.before = try std.mem.concat(allocator, u8, &.{ value[0..start], if (start > 0 and !std.ascii.isWhitespace(value[start - 1])) " " else "" });
        picker.after = try allocator.dupe(u8, value[end..]);
        const query = try std.mem.concat(allocator, u8, &.{ picker.before, picker.after });
        const suggestions = try query_mod.Query.suggestionsWithFeatures(allocator, query, service.gallery_url != null, service.feature_registry.getExtensionFeatures());
        var items: std.ArrayList(quick.QuickPickItem) = .empty;
        for (suggestions) |suggestion| {
            if (prefix.len > 0 and !startsWithIgnoreCase(suggestion, prefix)) continue;
            try items.append(allocator, .{ .item = .{ .id = suggestion, .label = std.mem.trimEnd(u8, suggestion, " ") } });
        }
        if (items.items.len == 0) return;
        if (self.suggestion_picker) |previous| previous.view = null;
        self.suggestion_picker = picker;
        errdefer self.suggestion_picker = null;
        try input.pick(items.items, .{ .placeholder = "Filter Extensions" }, SuggestionPicker.selected, picker);
        adopted = true;
    }

    fn onInputChange(context: ?*anyopaque, _: []const u8) void {
        const self: *ExtensionsListView = @ptrCast(@alignCast(context orelse return));
        self.searchChanged();
        // A fresh @ token opens the terminal's quick-input suggestion list;
        // Ctrl+Space can reopen it when completing a longer token.
        const value = self.input_box.getValue();
        const caret = self.input_box.cursor;
        if (self.input_focused and caret > 0 and value[caret - 1] == '@' and (caret == 1 or std.ascii.isWhitespace(value[caret - 2]))) self.showSuggestions() catch {};
    }

    fn onInputEnter(context: ?*anyopaque) void {
        const self: *ExtensionsListView = @ptrCast(@alignCast(context orelse return));
        self.focusList();
    }

    fn searchesGallery(self: *const ExtensionsListView) bool {
        if (self.filter_override != null and self.gallery_kind == .search) return false;
        const service = self.service orelse return false;
        if (service.gallery_url == null or self.host.window == null) return false;
        const text = std.mem.trim(u8, self.queryText(), " \t");
        if (text.len == 0 or query_mod.Query.isSortInstalled(text)) return false;
        for ([_][]const u8{ "@installed", "@builtin", "@enabled", "@disabled", "@recentlyUpdated", "@updates", "@outdated", "@restartRequired", "@contribute:" }) |token| {
            if (containsIgnoreCase(text, token)) return false;
        }
        return true;
    }

    pub fn showDefaultPopular(self: *const ExtensionsListView) bool {
        const service = self.service orelse return false;
        if (service.gallery_url == null) return false;
        for (service.queryLocal()) |extension| if (!extension.is_builtin) return false;
        return true;
    }

    pub fn ensureGallery(self: *ExtensionsListView) void {
        if (self.initial_gallery_search_started or !self.searchesGallery()) return;
        self.initial_gallery_search_started = true;
        self.searchChanged();
    }

    fn galleryNames(self: *ExtensionsListView, text: []const u8) ![][]u8 {
        const service = self.service orelse return self.allocator.alloc([]u8, 0);
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const filter = try parseFilter(arena.allocator(), text);
        if (filter.recommended) {
            const workspace = service.workspace orelse return self.allocator.alloc([]u8, 0);
            return @import("workspaceRecommendations.zig").read(self.allocator, service.io, workspace.getWorkspace());
        }
        var names: std.ArrayList([]u8) = .empty;
        errdefer {
            for (names.items) |name| self.allocator.free(name);
            names.deinit(self.allocator);
        }
        if (filter.ids.len > 0) {
            for (filter.ids) |id| {
                if (service.findLocal(id) != null) continue;
                const copy = try self.allocator.dupe(u8, id);
                errdefer self.allocator.free(copy);
                try names.append(self.allocator, copy);
            }
            return names.toOwnedSlice(self.allocator);
        }
        if (filter.updates) for (service.queryLocal()) |extension| {
            if (extension.is_builtin) continue;
            const copy = try self.allocator.dupe(u8, extension.identifier);
            errdefer self.allocator.free(copy);
            try names.append(self.allocator, copy);
        };
        return names.toOwnedSlice(self.allocator);
    }

    fn freeNames(self: *ExtensionsListView, names: [][]u8) void {
        for (names) |name| self.allocator.free(name);
        self.allocator.free(names);
    }

    fn searchChanged(self: *ExtensionsListView) void {
        self.cancelGallery();
        self.gallery_error = false;
        self.gallery_pages = .{ .page_size = 50 };
        self.gallery_loading = self.searchesGallery();
        if (containsIgnoreCase(self.queryText(), "@updates") or containsIgnoreCase(self.queryText(), "@outdated")) {
            if (self.service) |service| if (service.gallery_url != null and service.update_job == null) service.checkForUpdates() catch {};
        }
        if (self.query_changed) |callback| callback.run(callback.context);
        self.rebuild() catch {};
        if (self.gallery_loading) self.search_delayer.schedule(time.milliTimestamp(self.host.window.?.workerIo()) + 500);
        self.requestFrame();
    }

    fn cancelGallery(self: *ExtensionsListView) void {
        self.search_delayer.schedule(null);
        const job = self.gallery_job orelse return;
        self.gallery_job = null;
        job.completion.detach();
        const result = job.future.cancel(self.host.window.?.io);
        if (result) |page| {
            var owned = page;
            owned.deinit();
        } else |_| {}
        self.freeNames(job.names);
        self.allocator.free(job.text);
        self.allocator.free(job.url);
        self.allocator.destroy(job);
    }

    fn startGallery(context: *anyopaque, _: i64, _: bool) bool {
        const self: *ExtensionsListView = @ptrCast(@alignCast(context));
        self.startGalleryJob() catch {
            self.gallery_loading = false;
            self.gallery_error = true;
            self.rebuild() catch {};
        };
        return true;
    }

    fn startGalleryJob(self: *ExtensionsListView) !void {
        const service = self.service orelse return error.GalleryUnavailable;
        const window = self.host.window orelse return error.GalleryUnavailable;
        const page = self.gallery_pages.nextPage() orelse return;
        const url = try self.allocator.dupe(u8, service.gallery_url orelse return error.GalleryUnavailable);
        errdefer self.allocator.free(url);
        const text = try self.allocator.dupe(u8, self.queryText());
        errdefer self.allocator.free(text);
        const names = try self.galleryNames(text);
        errdefer self.freeNames(names);
        const job = try self.allocator.create(GalleryJob);
        job.* = .{ .view = self, .url = url, .text = text, .names = names, .page = page, .completion = .{ .queue = window, .context = self, .run = applyGallery, .progress = true }, .future = undefined };
        self.gallery_job = job;
        job.future = window.io.async(runGallery, .{job});
    }

    fn applyGallery(context: *anyopaque, _: i64, _: bool) bool {
        const self: *ExtensionsListView = @ptrCast(@alignCast(context));
        const job = self.gallery_job orelse return false;
        self.gallery_job = null;
        defer self.allocator.destroy(job);
        defer self.allocator.free(job.url);
        defer self.allocator.free(job.text);
        defer self.freeNames(job.names);
        const result = job.future.await(self.host.window.?.io);
        self.gallery_loading = false;
        if (result) |page| {
            const count = page.extensions.len;
            const total = page.total;
            if (self.service) |service| {
                self.gallery_pages.accept(job.page, count, total) catch {};
                service.setGalleryPage(page, job.page > 1, self.gallery_kind) catch {
                    self.gallery_error = true;
                };
            } else {
                var owned = page;
                owned.deinit();
            }
        } else |_| self.gallery_error = true;
        self.rebuild() catch {};
        return true;
    }

    pub fn queryText(self: *const ExtensionsListView) []const u8 {
        return self.filter_override orelse self.input_box.getValue();
    }

    pub fn setFilter(self: *ExtensionsListView, query: []const u8, group: BuiltinGroup) !void {
        const text = try self.allocator.dupe(u8, query);
        if (self.filter_override) |previous| self.allocator.free(previous);
        self.filter_override = text;
        self.builtin_group = group;
        try self.rebuild();
    }

    /// Recomputes the filtered rows and updates the list widget. Selection is
    /// preserved by extension identifier, falling back to the first row.
    pub fn rebuild(self: *ExtensionsListView) !void {
        if (self.list.selection()) |index| {
            if (index < self.rows.len) {
                self.selected_id.clearRetainingCapacity();
                try self.selected_id.appendSlice(self.allocator, self.rows[index].identifier);
            }
        }
        const local = if (self.service) |service| service.queryLocal() else &[_]IExtension{};
        var rows = if (self.searchesGallery()) blk: {
            const entries = if (self.gallery_pages.page == 0) &[_]IExtension{} else self.service.?.galleryExtensionsFor(self.gallery_kind);
            var result: std.ArrayList(*const IExtension) = .empty;
            errdefer result.deinit(self.allocator);
            const updates = containsIgnoreCase(self.queryText(), "@updates") or containsIgnoreCase(self.queryText(), "@outdated");
            const recommended = containsIgnoreCase(self.queryText(), "@recommended");
            var arena = std.heap.ArenaAllocator.init(self.allocator);
            defer arena.deinit();
            const filter = try parseFilter(arena.allocator(), self.queryText());
            if (filter.ids.len > 0) {
                for (local) |*entry| if (matchesId(entry, filter.ids)) try result.append(self.allocator, entry);
            }
            for (entries) |*entry| {
                if (filter.ids.len > 0 and (!matchesId(entry, filter.ids) or self.service.?.findLocal(entry.identifier) != null)) continue;
                if (updates and self.service.?.availableUpdate(entry.identifier) == null) continue;
                if (recommended and self.service.?.findLocal(entry.identifier) != null) continue;
                try result.append(self.allocator, entry);
            }
            break :blk try result.toOwnedSlice(self.allocator);
        } else try filterExtensionsWithService(self.allocator, local, if (self.queryText().len == 0) "@installed" else self.queryText(), self.service);
        errdefer self.allocator.free(rows);
        if (containsIgnoreCase(self.queryText(), "@recentlyUpdated")) {
            const now = if (self.service) |service| time.milliTimestamp(service.io) else 0;
            var filtered: std.ArrayList(*const IExtension) = .empty;
            defer filtered.deinit(self.allocator);
            for (rows) |entry| {
                const timestamp = entry.installed_timestamp orelse continue;
                if (now -| timestamp >= 7 * 24 * 60 * 60 * 1000) continue;
                if (self.service) |service| if (service.availableUpdate(entry.identifier) != null) continue;
                try filtered.append(self.allocator, entry);
            }
            const result = try filtered.toOwnedSlice(self.allocator);
            self.allocator.free(rows);
            rows = result;
        }
        if (self.builtin_group != .all) {
            var filtered: std.ArrayList(*const IExtension) = .empty;
            defer filtered.deinit(self.allocator);
            for (rows) |extension| {
                const is_theme = extension.hasCategory("themes");
                const is_language = extension.hasCategory("programming languages");
                const include = switch (self.builtin_group) {
                    .features => !is_theme and !is_language,
                    .themes => is_theme,
                    .languages => is_language,
                    .all => true,
                };
                if (include) try filtered.append(self.allocator, extension);
            }
            const result = try filtered.toOwnedSlice(self.allocator);
            self.allocator.free(rows);
            rows = result;
        }
        const old_rows = self.rows;
        self.rows = rows;
        errdefer self.rows = old_rows;
        try self.paged_list.?.paged.setModel(extensionsPagedModel(self));
        self.allocator.free(old_rows);

        if (rows.len == 0) {
            self.list.setSelection(null);
        } else {
            var target: ?usize = null;
            if (self.selected_id.items.len > 0) {
                for (rows, 0..) |extension, index| {
                    if (!std.ascii.eqlIgnoreCase(extension.identifier, self.selected_id.items)) continue;
                    target = index;
                    break;
                }
            }
            if (target) |index| self.list.selectOnly(index) else self.list.setSelection(0);
        }
        self.requestFrame();
    }

    pub fn setFocused(self: *ExtensionsListView, focused: bool) void {
        self.focused = focused;
        self.setInputFocused(false);
    }

    pub fn setSearchFocused(self: *ExtensionsListView, focused: bool) void {
        self.focused = focused;
        self.setInputFocused(focused);
        if (focused and self.queryText().len == 0) if (self.query_changed) |callback| callback.run(callback.context);
    }

    pub fn handleSearchKey(self: *ExtensionsListView, event: *ui.KeyEvent) bool {
        if (event.mods.ctrl and event.key == .char and event.key.char == ' ') {
            self.showSuggestions() catch {};
            return true;
        }
        switch (event.key) {
            .down, .enter, .tab, .backtab => return false,
            else => {},
        }
        const handled = self.input_box.handleKey(event);
        if (handled) self.requestFrame();
        return handled;
    }

    pub fn handleSearchMouse(self: *ExtensionsListView, event: *const ui.MouseEvent, rect: ui.Rect) bool {
        const width = rect.w.snap();
        if (width >= 6 and event.x >= rect.x.snap() + width - 3 and event.kind == .down and event.button == .left) {
            self.showSuggestions() catch {};
            return true;
        }
        var local = event.*;
        const handled = self.input_box.handleMouse(&local);
        if (handled) self.requestFrame();
        return handled;
    }

    pub fn mountSearch(self: *ExtensionsListView, parent: *ui.Node) !void {
        if (self.search_element) |element| {
            if (element.parent != parent) _ = try parent.appendChild(element);
            return;
        }
        const doc = parent.ownerDocument();
        const root = try doc.createElement(.div);
        errdefer root.remove();
        const holder = try doc.createElement(.div);
        _ = try root.appendChild(holder);
        const button = try doc.createElement(.span);
        _ = try root.appendChild(button);
        _ = try parent.appendChild(root);
        self.search_element = root.retain();
        self.input_holder = holder;
        self.search_button = button;
    }

    pub fn renderSearch(self: *ExtensionsListView, rect: ui.Rect) !void {
        const width = rect.w.snap();
        const palette = list_renderer.colors(self.theme());
        try self.renderInput(width, palette);
    }

    fn setInputFocused(self: *ExtensionsListView, focused: bool) void {
        self.input_focused = focused;
        if (self.input_box.currentNode()) |input| {
            if (focused and self.focused) {
                _ = input.focus();
            } else input.blur();
        } else self.input_box.focused = focused and self.focused;
        if (self.focused and !focused) {
            if (self.list_body.element) |element| _ = ViewBody.focusElement(element);
        }
        self.paged_list.?.setDomFocus(self.focused and !focused);
        self.requestFrame();
    }

    fn runListCommand(context: *anyopaque, operation: list_service.Navigation) !void {
        const self: *ExtensionsListView = @ptrCast(@alignCast(context));
        _ = try self.handleKey(&.{ .key = operation.key() });
    }

    fn focusList(self: *ExtensionsListView) void {
        self.setInputFocused(false);
        if (self.rows.len > 0) self.list.setSelection(self.list.selection() orelse 0);
    }

    pub fn hasHoveredRow(self: *const ExtensionsListView) bool {
        return self.list.hasHoveredRow();
    }

    pub fn pointerAt(self: *const ExtensionsListView, event: *const ui.MouseEvent, rect: ui.Rect) ui.Pointer {
        _ = event;
        _ = rect;
        if (self.list.hasHoveredRow()) return .pointer;
        return .default;
    }

    /// Returns true when the view consumed Escape (cleared the query or moved
    /// focus back to the search input).
    pub fn handleEscape(self: *ExtensionsListView) bool {
        if (self.input_focused) {
            if (self.input_box.getValue().len == 0) return false;
            self.clearSearch();
            return true;
        }
        self.setInputFocused(true);
        return true;
    }

    pub fn clearSearch(self: *ExtensionsListView) void {
        self.input_box.setValue("") catch {};
        self.setInputFocused(true);
        self.searchChanged();
    }

    pub fn refresh(self: *ExtensionsListView) !void {
        const service = self.service orelse return;
        service.refresh() catch |err| {
            if (self.host.notifications) |notifications| notifications.err(.{ .text = "Unable to refresh extensions." });
            if (self.host.statusbar) |statusbar| statusbar.showHint("Unable to refresh extensions");
            return err;
        };
        self.searchChanged();
    }

    pub fn titleActions(self: *const ExtensionsListView) []const views.TitleAction {
        _ = self;
        return &title_actions;
    }

    fn requestFrame(self: *ExtensionsListView) void {
        self.host.request_frame(self.host.context);
    }

    fn theme(self: *const ExtensionsListView) ?*const @import("../../../browser/themeColors.zig").ThemeColors {
        return self.host.theme.palette();
    }

    // ------------------------------------------------------------------
    // Input
    // ------------------------------------------------------------------

    fn onListViewScroll(context: ?*anyopaque) void {
        const self: *ExtensionsListView = @ptrCast(@alignCast(context orelse return));
        self.resolveVisiblePage();
        self.requestFrame();
    }

    /// PagedList resolves a page when the visible range approaches its end.
    /// Terminal input/scroll events trigger that resolution, never paint.
    fn resolveVisiblePage(self: *ExtensionsListView) void {
        if (!self.searchesGallery() or self.gallery_loading or self.gallery_pages.page == 0 or !self.gallery_pages.hasNextPage()) return;
        const view = &self.list.view;
        if (view.scroll_top + view.viewport_height + 9 < view.range_map.size()) return;
        self.gallery_loading = true;
        self.gallery_error = false;
        self.startGalleryJob() catch {
            self.gallery_loading = false;
            self.gallery_error = true;
        };
    }

    pub fn handleKey(self: *ExtensionsListView, event: *const ui.KeyEvent) !bool {
        if (!self.focused) return false;
        switch (event.key) {
            .tab, .backtab => return false,
            .up => if (self.list.selection() == null or self.list.selection().? == 0) return false,
            .escape => return false,
            .enter => {
                try self.openSelected();
                return true;
            },
            else => {},
        }
        const handled = self.list.handleKey(@constCast(event));
        if (handled) {
            self.resolveVisiblePage();
            self.requestFrame();
        }
        return handled;
    }

    pub fn handleMouse(self: *ExtensionsListView, event: *const ui.MouseEvent, rect: ui.Rect) !bool {
        const x = rect.x.snap();
        const y = rect.y.snap();
        const width = rect.w.snap();
        const height = rect.h.snap();
        if (width == 0 or height == 0) return false;
        if (event.x < x or event.x >= x + width or event.y < y or event.y >= y + height) {
            self.list.clearHover();
            return false;
        }

        const list_top = y;
        const list_height = height;
        const content_rows: usize = @intFromFloat(@max(0, self.list.view.range_map.size()));
        const list_width = ui.ScrollView.contentWidth(width, list_height, content_rows);
        if (event.x >= x + list_width) {
            self.list.clearHover();
            if (event.kind == .wheel) return self.list.handleMouse(event);
            return true;
        }

        if (event.kind == .down and event.button == .right) {
            if (self.list.eventIndex(event)) |index| {
                self.list.setSelection(index);
                try self.showRowMenu(self.rows[index], .mouse(event));
            }
            return true;
        }

        if (event.kind == .down and event.button == .left) {
            self.setInputFocused(false);
            _ = self.list.handleMouse(event);
            const position = self.list.view.scroll_top + @as(f64, @floatFromInt(event.y - list_top));
            if (self.list.eventIndex(event)) |index| {
                const hit: i64 = @intCast(index);
                const extension = self.rows[index];
                const row_top = self.list.view.range_map.positionAt(hit);
                if (position - row_top >= 2 and list_width >= 10) {
                    if (extension.state == .Uninstalled and extension.vsix_url != null and event.x >= x + list_width - 9) {
                        if (self.service) |service| service.install(extension.*) catch {};
                        self.requestFrame();
                        return true;
                    }
                    if (extension.state == .Installed and event.x >= x + list_width - 11 and event.x < x + list_width - 3) {
                        if (self.service) |service| if (service.availableUpdate(extension.identifier)) |update| {
                            try service.install(update.*);
                            self.requestFrame();
                            return true;
                        };
                    }
                    if (extension.state == .Installed and event.x >= x + list_width - 3) {
                        try self.showRowMenu(extension, .mouse(event));
                        return true;
                    }
                }
                try self.openExtension(extension);
            }
            self.resolveVisiblePage();
            self.requestFrame();
            return true;
        }

        const handled = self.list.handleMouse(event);
        if (handled) {
            self.resolveVisiblePage();
            self.requestFrame();
        }
        return handled;
    }

    // ------------------------------------------------------------------
    // Actions
    // ------------------------------------------------------------------

    fn openSelected(self: *ExtensionsListView) !void {
        const index = self.list.selection() orelse return;
        if (index >= self.rows.len) return;
        try self.openExtension(self.rows[index]);
    }

    fn openExtension(self: *ExtensionsListView, extension: *const IExtension) !void {
        try self.host.open_extension(self.host.context, extension.identifier);
    }

    fn showRowMenu(self: *ExtensionsListView, extension: *const IExtension, anchor: Anchor) !void {
        const service = self.host.context_menu orelse return;
        const menu = try Menu.init(self.allocator, @as(u8, 0), struct {
            fn run(_: *u8, _: []const u8) !void {}
        }.run);
        errdefer menu.deinit();
        const workbench_service = self.service orelse return error.ExtensionManagementUnavailable;
        try @import("extensionsActions.zig").addManagementActions(menu, workbench_service, extension, .{ .context = self, .run = rowEnablement });
        const OpenAction = struct {
            view: *ExtensionsListView,
            identifier: []const u8,
            pub fn run(action: *@This()) !void {
                if (action.view.service) |view_service| {
                    if (view_service.find(action.identifier)) |found| try action.view.openExtension(found);
                }
            }
        };
        try menu.addAction("workbench.extensions.action.openExtension", "Open Extension", null, OpenAction{ .view = self, .identifier = try menu.arena.allocator().dupe(u8, extension.identifier) });
        try service.showContextMenu(menu, anchor);
    }

    fn rowEnablement(context: *anyopaque, identifier: []const u8, enable: bool, workspace: bool) !void {
        const self: *ExtensionsListView = @ptrCast(@alignCast(context));
        try self.toggleEnablement(identifier, enable, workspace);
    }

    fn toggleEnablement(self: *ExtensionsListView, identifier: []const u8, enable: bool, workspace: bool) !void {
        const service = self.service orelse return;
        const state: EnablementState = if (workspace) (if (enable) .EnabledWorkspace else .DisabledWorkspace) else if (enable) .EnabledGlobally else .DisabledGlobally;
        const changed = service.requestEnablement(identifier, state) catch {
            if (self.host.notifications) |notifications| notifications.err(.{ .text = "Unable to change extension enablement." });
            if (self.host.statusbar) |statusbar| statusbar.showHint("Unable to change extension enablement");
            return;
        };
        if (!changed) return;
        self.rebuild() catch {};
        const name = if (service.find(identifier)) |extension| extension.display_name else identifier;
        const message = std.fmt.bufPrint(&self.message_buffer, "Extension '{s}' {s}.{s}", .{
            name,
            if (enable) "enabled" else "disabled",
            if (service.runtimeState(identifier)) |action| switch (action) {
                .RestartExtensions => " Restart Extensions to apply the change.",
            } else "",
        }) catch "Extension enablement changed.";
        if (self.host.notifications) |notifications| notifications.info(.{ .text = message });
    }

    // ------------------------------------------------------------------
    // Rendering
    // ------------------------------------------------------------------

    pub fn render(self: *ExtensionsListView, rect: ui.Rect, focused: bool) !void {
        _ = focused;
        const x = rect.x.snap();
        const y = rect.y.snap();
        const width = rect.w.snap();
        const height = rect.h.snap();
        if (width == 0 or height == 0) return;
        const palette = list_renderer.colors(self.theme());

        const list_top = y;
        const list_height = height;
        if (list_height == 0) return;

        if (self.rows.len == 0) {
            var buffer: [256]u8 = undefined;
            const checking = (containsIgnoreCase(self.queryText(), "@updates") or containsIgnoreCase(self.queryText(), "@outdated")) and if (self.service) |service| service.update_job != null else false;
            const message = if (checking) "Checking for updates…" else if (self.gallery_loading) "Searching Marketplace…" else if (self.gallery_error) "Unable to search Marketplace." else if (self.queryText().len == 0)
                "No extensions found."
            else
                std.fmt.bufPrint(&buffer, "No extensions match '{s}'.", .{self.queryText()}) catch "No extensions match.";
            try self.renderEmptyMessage(x, list_top, width, list_height, message, palette);
            return;
        }

        self.list.setFocus(self.focused and !self.input_focused);
        try self.renderDomList(x, list_top, width, list_height, palette);
    }

    pub fn mountList(self: *ExtensionsListView, parent: *ui.Node) !void {
        if (self.rows.len == 0) {
            if (self.list_body.element) |element| element.remove();
            try self.empty_body.mount(parent);
        } else {
            self.empty_body.deinit();
            if (self.list_body.element == null) _ = try parent.ownerDocument().registerSheet(extensions_css.sheet);
            try self.list_body.mount(parent);
        }
    }

    /// The no-results message is body text like a row, so it is built on the
    /// DOM body surface instead of painting the grid directly.
    fn renderEmptyMessage(self: *ExtensionsListView, x: usize, y: usize, width: usize, height: usize, message: []const u8, palette: list_renderer.Colors) !void {
        const root = try self.empty_body.layout(x, y, width, height, palette.background);
        const doc = root.ownerDocument();
        const span = root.firstChild() orelse blk: {
            const created = try doc.createElement(.span);
            _ = try root.appendChild(created);
            break :blk created;
        };
        try span.setStyle(.{
            .position = .absolute,
            .left = .{ .cells = 3 },
            .top = .{ .cells = 0 },
            .width = .{ .cells = @floatFromInt(width -| 3) },
            .height = .{ .cells = 1 },
            .white_space = .pre,
            .overflow = .hidden,
            .text_overflow = .ellipsis,
            .color = palette.dim,
        });
        const text = span.firstChild() orelse blk: {
            const created = try doc.createText(message);
            _ = try span.appendChild(created);
            break :blk created;
        };
        try text.setTextContent(message);
        var extra = span.nextSibling();
        while (extra) |node| : (extra = node.nextSibling()) try node.setStyle(.{ .display = .none });
    }

    /// Renders the virtualized extension list as native DOM rows inside a
    /// `ScrollView`, following the upstream `.extension-list-item` template
    /// (icon container, details column, header, description and footer).
    fn renderDomList(
        self: *ExtensionsListView,
        x: usize,
        y: usize,
        width: usize,
        height: usize,
        palette: list_renderer.Colors,
    ) !void {
        const root = try self.list_body.layout(x, y, width, height, palette.background);
        const doc = root.ownerDocument();
        const style = theme_colors.scrollbarStyle(self.theme());
        self.list.setScrollbarStyle(style.track, style.thumb, style.hover, style.active);
        try self.list.renderDom(doc, root, ui.Rect.fromFloats(@floatFromInt(x), @floatFromInt(y), @floatFromInt(width), @floatFromInt(height)), palette.background);
    }

    const ExtensionDomTemplate = struct {
        row: *ui.Node,
        item: *ui.Node,
        icon_box: *ui.Node,
        icon_text: *ui.Node,
        bookmark: *ui.Node,
        details: *ui.Node,
        header: *ui.Node,
        name: *ui.Node,
        metrics: *ui.Node,
        description: *ui.Node,
        footer: *ui.Node,
        publisher: *ui.Node,
        button: *ui.Node,
        manage: *ui.Node,
    };

    fn disposeExtensionTemplate(context: *anyopaque, ptr: *anyopaque) void {
        const self: *ExtensionsListView = @ptrCast(@alignCast(context));
        const template: *ExtensionDomTemplate = @ptrCast(@alignCast(ptr));
        self.allocator.destroy(template);
    }

    fn renderExtensionTemplate(context: *anyopaque, container: *ui.Node) anyerror!*anyopaque {
        const doc = container.ownerDocument();
        const self: *ExtensionsListView = @ptrCast(@alignCast(context));
        const template = try self.allocator.create(ExtensionDomTemplate);
        errdefer self.allocator.destroy(template);
        const item = try doc.createElement(.div);
        try item.addClass(extensions_css.Class.extension_list_item);
        try item.setStyle(.{
            .position = .absolute,
            .left = .{ .cells = 0 },
            .top = .{ .cells = 0 },
            .width = .{ .percent = 100 },
            .height = .{ .percent = 100 },
            .overflow = .hidden,
        });
        _ = try container.appendChild(item);

        const icon_box = try doc.createElement(.div);
        try icon_box.addClass(extensions_css.Class.icon_container);
        try icon_box.setStyle(.{
            .position = .absolute,
            .left = .{ .cells = 1 },
            .top = .{ .cells = 0 },
            .width = .{ .cells = 2 },
            .height = .{ .percent = 100 },
            // Keep the icon on the first row, matching the cell row painter.
            // The ported `.icon-container` rule centers flex children.
            .align_items = .flex_start,
        });
        _ = try item.appendChild(icon_box);
        const icon_text = try doc.createText("");
        try icon_text.setStyle(.{ .position = .absolute, .left = .{ .cells = 0 }, .top = .{ .cells = 0 } });
        _ = try icon_box.appendChild(icon_text);

        const bookmark = try doc.createElement(.div);
        try bookmark.setStyle(.{
            .position = .absolute,
            .left = .{ .cells = 0 },
            .top = .{ .cells = 1 },
            .display = .none,
        });
        _ = try icon_box.appendChild(bookmark);

        const details = try doc.createElement(.div);
        try details.addClass(extensions_css.Class.details);
        try details.setStyle(.{
            .position = .absolute,
            .left = .{ .cells = 3 },
            .top = .{ .cells = 0 },
            .width = .{ .cells = 0 },
            .height = .{ .percent = 100 },
            .overflow = .hidden,
        });
        _ = try item.appendChild(details);

        const header = try doc.createElement(.div);
        try header.addClass(extensions_css.Class.header_container);
        try header.setStyle(.{
            .position = .absolute,
            .left = .{ .cells = 0 },
            .top = .{ .cells = 0 },
            .width = .{ .cells = 0 },
            .height = .{ .cells = 1 },
            .overflow = .hidden,
        });
        _ = try details.appendChild(header);

        const name = try doc.createElement(.div);
        try name.addClass(extensions_css.Class.name);
        try name.setStyle(.{
            .position = .absolute,
            .left = .{ .cells = 0 },
            .top = .{ .cells = 0 },
            .width = .{ .cells = 0 },
            .height = .{ .cells = 1 },
            .bold = true,
            .white_space = .pre,
            .overflow = .hidden,
        });
        _ = try header.appendChild(name);
        const metrics = try doc.createElement(.div);
        try metrics.setStyle(.{
            .position = .absolute,
            .left = .{ .cells = 0 },
            .top = .{ .cells = 0 },
            .width = .{ .cells = 0 },
            .height = .{ .cells = 1 },
            .text_align = .right,
            .white_space = .pre,
            .overflow = .hidden,
        });
        _ = try header.appendChild(metrics);

        const description = try doc.createElement(.div);
        try description.addClass(extensions_css.Class.description);
        try description.setStyle(.{
            .position = .absolute,
            .left = .{ .cells = 0 },
            .top = .{ .cells = 1 },
            .width = .{ .cells = 0 },
            .height = .{ .cells = 1 },
            .white_space = .pre,
            .overflow = .hidden,
        });
        _ = try details.appendChild(description);

        const footer = try doc.createElement(.div);
        try footer.addClass(extensions_css.Class.footer);
        try footer.setStyle(.{
            .position = .absolute,
            .left = .{ .cells = 0 },
            .top = .{ .cells = 2 },
            .width = .{ .cells = 0 },
            .height = .{ .cells = 1 },
            .overflow = .hidden,
        });
        _ = try details.appendChild(footer);
        const publisher = try doc.createElement(.div);
        try publisher.setStyle(.{
            .position = .absolute,
            .left = .{ .cells = 0 },
            .top = .{ .cells = 0 },
            .width = .{ .cells = 0 },
            .height = .{ .cells = 1 },
            .white_space = .pre,
            .overflow = .hidden,
        });
        _ = try footer.appendChild(publisher);
        const button = try doc.createElement(.div);
        try button.addClass(extensions_css.Class.action);
        try button.setStyle(.{
            .position = .absolute,
            .left = .{ .cells = 0 },
            .top = .{ .cells = 0 },
            .width = .{ .cells = 0 },
            .height = .{ .cells = 1 },
            .text_align = .center,
            .white_space = .pre,
            .display = .none,
        });
        _ = try footer.appendChild(button);
        const manage = try doc.createElement(.div);
        try manage.addClass(extensions_css.Class.action);
        try manage.setStyle(.{
            .position = .absolute,
            .left = .{ .cells = 0 },
            .top = .{ .cells = 0 },
            .width = .{ .cells = 0 },
            .height = .{ .cells = 1 },
            .text_align = .center,
            .white_space = .pre,
            .display = .none,
        });
        _ = try footer.appendChild(manage);

        template.* = .{
            .row = container,
            .item = item,
            .icon_box = icon_box,
            .icon_text = icon_text,
            .bookmark = bookmark,
            .details = details,
            .header = header,
            .name = name,
            .metrics = metrics,
            .description = description,
            .footer = footer,
            .publisher = publisher,
            .button = button,
            .manage = manage,
        };
        return @ptrCast(template);
    }

    fn extensionItemStyle(background: ui.Color, foreground: ui.Color) ui.Style {
        return .{
            .position = .absolute,
            .left = .{ .cells = 0 },
            .top = .{ .cells = 0 },
            .width = .{ .percent = 100 },
            .height = .{ .percent = 100 },
            .overflow = .hidden,
            .background = background,
            .color = foreground,
        };
    }

    fn extensionIconTextStyle(color: ui.Color) ui.Style {
        return .{ .position = .absolute, .left = .{ .cells = 0 }, .top = .{ .cells = 0 }, .color = color };
    }

    fn extensionBookmarkStyle(visible: bool, color: ui.Color) ui.Style {
        return .{
            .position = .absolute,
            .left = .{ .cells = 0 },
            .top = .{ .cells = 1 },
            .display = if (visible) .block else .none,
            .color = color,
        };
    }

    fn extensionDetailsStyle(width: usize) ui.Style {
        return .{
            .position = .absolute,
            .left = .{ .cells = 3 },
            .top = .{ .cells = 0 },
            .width = .{ .cells = @floatFromInt(width) },
            .height = .{ .percent = 100 },
            .overflow = .hidden,
        };
    }

    fn extensionHeaderStyle(width: usize) ui.Style {
        return .{
            .position = .absolute,
            .left = .{ .cells = 0 },
            .top = .{ .cells = 0 },
            .width = .{ .cells = @floatFromInt(width) },
            .height = .{ .cells = 1 },
            .overflow = .hidden,
        };
    }

    fn extensionNameStyle(width: usize, color: ui.Color) ui.Style {
        return .{
            .position = .absolute,
            .left = .{ .cells = 0 },
            .top = .{ .cells = 0 },
            .width = .{ .cells = @floatFromInt(width) },
            .height = .{ .cells = 1 },
            .bold = true,
            .white_space = .pre,
            .overflow = .hidden,
            .text_overflow = .ellipsis,
            .color = color,
        };
    }

    fn extensionMetricsStyle(left: usize, width: usize, visible: bool, color: ui.Color) ui.Style {
        return .{
            .position = .absolute,
            .left = .{ .cells = @floatFromInt(left) },
            .top = .{ .cells = 0 },
            .width = .{ .cells = @floatFromInt(width) },
            .height = .{ .cells = 1 },
            .text_align = .right,
            .white_space = .pre,
            .overflow = .hidden,
            .display = if (visible) .block else .none,
            .color = color,
        };
    }

    fn extensionDescriptionStyle(width: usize, color: ui.Color) ui.Style {
        return .{
            .position = .absolute,
            .left = .{ .cells = 0 },
            .top = .{ .cells = 1 },
            .width = .{ .cells = @floatFromInt(width) },
            .height = .{ .cells = 1 },
            .white_space = .pre,
            .overflow = .hidden,
            .text_overflow = .ellipsis,
            .color = color,
        };
    }

    fn extensionFooterStyle(width: usize) ui.Style {
        return .{
            .position = .absolute,
            .left = .{ .cells = 0 },
            .top = .{ .cells = 2 },
            .width = .{ .cells = @floatFromInt(width) },
            .height = .{ .cells = 1 },
            .overflow = .hidden,
        };
    }

    fn extensionPublisherStyle(width: usize, color: ui.Color) ui.Style {
        return .{
            .position = .absolute,
            .left = .{ .cells = 0 },
            .top = .{ .cells = 0 },
            .width = .{ .cells = @floatFromInt(width) },
            .height = .{ .cells = 1 },
            .white_space = .pre,
            .overflow = .hidden,
            .text_overflow = .ellipsis,
            .color = color,
        };
    }

    fn extensionActionStyle(left: usize, width: usize, visible: bool, color: ui.Color, background: ui.Color) ui.Style {
        return .{
            .position = .absolute,
            .left = .{ .cells = @floatFromInt(left) },
            .top = .{ .cells = 0 },
            .width = .{ .cells = @floatFromInt(width) },
            .height = .{ .cells = 1 },
            .text_align = .center,
            .white_space = .pre,
            .display = if (visible) .block else .none,
            .color = color,
            .background = background,
        };
    }

    fn renderExtensionElement(
        context: *anyopaque,
        element: list_mod.Element,
        _: usize,
        template_ptr: *anyopaque,
        details: list_mod.DomRowDetails,
    ) anyerror!void {
        const self: *ExtensionsListView = @ptrCast(@alignCast(context));
        const template: *ExtensionDomTemplate = @ptrCast(@alignCast(template_ptr));
        const extension: *const IExtension = @ptrCast(@alignCast(element));
        var display = extension.*;
        if (self.service) |service| if (service.operationState(extension.identifier)) |state| {
            display.state = state;
        };
        const actions: list_renderer.RowActions = if (self.service) |service| .{
            .update_available = service.availableUpdate(extension.identifier) != null,
            .restart_required = service.runtimeState(extension.identifier) != null,
        } else .{};
        const palette = list_renderer.colors(self.theme());
        const background = if (details.selected)
            (if (details.focused) palette.active_selection else palette.inactive_selection)
        else if (details.hovered)
            palette.hover
        else
            palette.background;
        const foreground = if (details.selected and details.focused) palette.selection_foreground else if (display.isEnabled()) palette.foreground else palette.disabled;
        const dim = if (details.selected and details.focused) palette.selection_foreground else palette.dim;
        const icon_color = if (display.isEnabled()) palette.icon_foreground else palette.disabled;

        const width_f = template.row.style().width.?.cells;
        const width: usize = @intFromFloat(@max(0, width_f));
        const content_width = width -| 3;
        try template.item.setStyle(extensionItemStyle(background, foreground));

        template.icon_text.setTextContent(self.iconText(icon_presentation.codicon(codicons.Codicon.extensions, "X"))) catch {};
        try template.icon_text.setStyle(extensionIconTextStyle(icon_color));
        if (widgets.PreReleaseBookmarkWidget.shouldShow(display)) {
            try template.bookmark.setTextContent(self.iconText(icon_presentation.codicon(codicons.Codicon.versions, "P")));
            try template.bookmark.setStyle(extensionBookmarkStyle(true, palette.pre_release_foreground));
        } else {
            try template.bookmark.setStyle(extensionBookmarkStyle(false, palette.pre_release_foreground));
        }

        try template.details.setStyle(extensionDetailsStyle(content_width));
        try template.header.setStyle(extensionHeaderStyle(content_width));

        var install_buffer: [32]u8 = undefined;
        var rating_buffer: [32]u8 = undefined;
        var metrics_buffer: [96]u8 = undefined;
        const show_metrics = display.state == .Uninstalled;
        const count = if (show_metrics) widgets.InstallCountWidget.getInstallLabel(display, true, &install_buffer) else null;
        const rating = if (show_metrics) widgets.RatingsWidget.getRatingLabelWith(display, true, &rating_buffer, self.iconPresenter()) else null;
        const metrics = std.fmt.bufPrint(&metrics_buffer, "{s}{s}{s}{s}{s}", .{
            if (actions.restart_required) self.iconText(icon_presentation.codicon(codicons.Codicon.refresh, "↻")) else "",
            if (count != null) self.iconText(icon_presentation.codicon(codicons.Codicon.cloudDownload, "↓")) else "",
            count orelse "",
            if (count != null and rating != null) " " else "",
            rating orelse "",
        }) catch "";
        var metrics_width = if (metrics.len > 0) ui.text.width(metrics) + 1 else 0;
        if (metrics_width + 5 > content_width) metrics_width = 0;
        const name_space = content_width -| metrics_width;
        const disabled_suffix = if (display.state == .Uninstalled or display.isEnabled()) "" else " (disabled)";
        var name_buffer: [256]u8 = undefined;
        const name_text = std.fmt.bufPrint(&name_buffer, "{s}{s}", .{ display.display_name, disabled_suffix }) catch display.display_name;
        try template.name.setTextContent(name_text);
        try template.name.setStyle(extensionNameStyle(name_space, foreground));
        if (metrics_width > 0) {
            try template.metrics.setTextContent(metrics);
            try template.metrics.setStyle(extensionMetricsStyle(name_space, metrics_width, true, dim));
        } else {
            try template.metrics.setStyle(extensionMetricsStyle(name_space, 0, false, dim));
        }

        const detail = if (display.description.len > 0) display.description else display.identifier;
        try template.description.setTextContent(detail);
        try template.description.setStyle(extensionDescriptionStyle(content_width, dim));

        try template.footer.setStyle(extensionFooterStyle(content_width));
        const status = switch (display.state) {
            .Installing => " · Installing…",
            .Uninstalling => " · Uninstalling…",
            else => "",
        };
        var footer_buffer: [256]u8 = undefined;
        const publisher_text = std.fmt.bufPrint(&footer_buffer, "{s}{s}{s}", .{
            if (display.publisher_verified) self.iconText(icon_presentation.codicon(codicons.Codicon.verifiedFilled, "✓")) else "",
            display.publisher,
            status,
        }) catch display.publisher;
        const manage_visible = display.state == .Installed;
        const button_text = if (display.state == .Uninstalled and display.vsix_url != null)
            "Install"
        else if (manage_visible and actions.update_available)
            "Update"
        else
            "";
        const manage_width: usize = if (manage_visible) 3 else 0;
        const button_width = if (button_text.len != 0) ui.text.width(button_text) + 2 else 0;
        const action_width = manage_width + button_width;
        const publisher_width = content_width -| action_width;
        try template.publisher.setTextContent(publisher_text);
        try template.publisher.setStyle(extensionPublisherStyle(publisher_width, dim));
        if (button_width > 0 and content_width >= action_width) {
            try template.button.setTextContent(button_text);
            try template.button.setStyle(extensionActionStyle(content_width -| action_width, button_width, true, palette.selection_foreground, palette.active_selection));
        } else {
            try template.button.setStyle(extensionActionStyle(0, 0, false, palette.selection_foreground, palette.active_selection));
        }
        if (manage_visible and content_width >= manage_width) {
            try template.manage.setTextContent(self.iconText(icon_presentation.codicon(codicons.Codicon.gear, "⚙")));
            try template.manage.setStyle(extensionActionStyle(content_width -| manage_width, manage_width, true, palette.selection_foreground, palette.active_selection));
        } else {
            try template.manage.setStyle(extensionActionStyle(0, 0, false, palette.selection_foreground, palette.active_selection));
        }
    }

    fn iconPresenter(self: *const ExtensionsListView) ?icon_presentation.IIconPresenter {
        return if (self.theme()) |palette| palette.icons else null;
    }

    fn iconText(self: *const ExtensionsListView, value: icon_presentation.Icon) []const u8 {
        return if (self.theme()) |palette| palette.icon(value) else value.fallback;
    }

    fn renderInput(self: *ExtensionsListView, width: usize, palette: list_renderer.Colors) !void {
        if (width == 0) return;
        const root = self.search_element orelse return;
        const doc = root.ownerDocument();
        try root.setStyle(.{
            .position = .absolute,
            .width = .{ .percent = 100 },
            .height = .{ .cells = 1 },
            .overflow = .hidden,
            .background = palette.input_background,
        });
        const show_suggestions = width >= 6;
        const field_width = if (show_suggestions) width - 3 else width;
        const inner = field_width -| 2;
        const holder = self.input_holder.?;
        try holder.setStyle(.{
            .position = .absolute,
            .left = .{ .cells = 1 },
            .top = .{ .cells = 0 },
            .width = .{ .cells = @floatFromInt(inner) },
            .height = .{ .cells = 1 },
        });
        self.input_box.color = palette.input_foreground;
        self.input_box.placeholder_color = palette.input_placeholder;
        self.input_box.selection_background = palette.active_selection;
        self.input_box.selection_foreground = palette.selection_foreground;
        if (self.input_box.currentNode() == null) {
            const node = try self.input_box.build(doc, inner);
            _ = try holder.appendChild(node);
            if (self.input_focused and self.focused) _ = node.focus();
        } else try self.input_box.render(inner);
        const button = self.search_button.?;
        if (show_suggestions) {
            try button.setStyle(.{
                .position = .absolute,
                .left = .{ .cells = @floatFromInt(width - 3) },
                .top = .{ .cells = 0 },
                .width = .{ .cells = 3 },
                .height = .{ .cells = 1 },
                .white_space = .pre,
                .overflow = .hidden,
            });
            const suggestion_icon = icon_presentation.codicon(codicons.Codicon.listFilter, "≡");
            var suggestion_buf: [8]u8 = undefined;
            const suggestion_text = std.fmt.bufPrint(&suggestion_buf, " {s} ", .{self.iconText(suggestion_icon)}) catch " ≡ ";
            try button.setTextContent(suggestion_text);
        } else try button.setStyle(.{ .display = .none });
        if (doc.defaultView()) |window| try window.ensureLayout();
    }

    fn delegateHeight(_: *anyopaque, _: list_mod.Element) f64 {
        return 3;
    }

    fn delegateTemplateId(_: *anyopaque, _: list_mod.Element) usize {
        return 0;
    }
};

const ParsedFilter = struct {
    text: []const u8 = "",
    installed: bool = false,
    builtin: bool = false,
    enabled: bool = false,
    disabled: bool = false,
    updates: bool = false,
    recommended: bool = false,
    popular: bool = false,
    recently_published: bool = false,
    tags: []const []const u8 = &.{},
    sort_update_date: bool = false,
    recently_updated: bool = false,
    restart_required: bool = false,
    feature_id: ?[]const u8 = null,
    ids: []const []const u8 = &.{},
    included_categories: []const []const u8 = &.{},
    excluded_categories: []const []const u8 = &.{},
};

fn parseFilter(arena: Allocator, value: []const u8) !ParsedFilter {
    var result = ParsedFilter{};
    var text: std.ArrayList(u8) = .empty;
    var ids: std.ArrayList([]const u8) = .empty;
    var included: std.ArrayList([]const u8) = .empty;
    var excluded: std.ArrayList([]const u8) = .empty;
    var tags: std.ArrayList([]const u8) = .empty;

    var index: usize = 0;
    while (index < value.len) {
        while (index < value.len and std.ascii.isWhitespace(value[index])) : (index += 1) {}
        if (index >= value.len) break;
        if (startsWithIgnoreCase(value[index..], "category:") or startsWithIgnoreCase(value[index..], "@category:")) {
            if (value[index] == '@') index += 1;
            index += "category:".len;
            var category: []const u8 = "";
            if (index < value.len and value[index] == '"') {
                index += 1;
                const start = index;
                while (index < value.len and value[index] != '"') : (index += 1) {}
                category = value[start..index];
                if (index < value.len) index += 1;
            } else {
                const start = index;
                while (index < value.len and !std.ascii.isWhitespace(value[index])) : (index += 1) {}
                category = value[start..index];
            }
            if (category.len == 0) continue;
            const is_excluded = category[0] == '-';
            const name = if (is_excluded) category[1..] else category;
            const owned = try std.ascii.allocLowerString(arena, name);
            if (is_excluded) {
                try excluded.append(arena, owned);
            } else {
                try included.append(arena, owned);
            }
            continue;
        }
        if (startsWithIgnoreCase(value[index..], "@tag:") or startsWithIgnoreCase(value[index..], "tag:")) {
            if (value[index] == '@') index += 1;
            index += "tag:".len;
            const quoted = index < value.len and value[index] == '"';
            if (quoted) index += 1;
            const start = index;
            while (index < value.len and (if (quoted) value[index] != '"' else !std.ascii.isWhitespace(value[index]))) : (index += 1) {}
            if (index > start) try tags.append(arena, value[start..index]);
            if (quoted and index < value.len) index += 1;
            continue;
        }
        if (startsWithIgnoreCase(value[index..], "@sort:")) {
            // The local update-date sort uses installation metadata. Other
            // sort modifiers are parsed by Query for gallery ordering.
            index += "@sort:".len;
            const start = index;
            while (index < value.len and !std.ascii.isWhitespace(value[index])) : (index += 1) {}
            result.sort_update_date = startsWithIgnoreCase(value[start..index], "updateDate");
            continue;
        }
        if (startsWithIgnoreCase(value[index..], "@contribute:")) {
            index += "@contribute:".len;
            const start = index;
            while (index < value.len and !std.ascii.isWhitespace(value[index])) : (index += 1) {}
            result.feature_id = value[start..index];
            continue;
        }
        if (startsWithIgnoreCase(value[index..], "@id:")) {
            index += "@id:".len;
            const start = index;
            while (index < value.len and !std.ascii.isWhitespace(value[index])) : (index += 1) {}
            if (index > start) try ids.append(arena, try std.ascii.allocLowerString(arena, value[start..index]));
            continue;
        }
        const word_end = blk: {
            var end = index;
            while (end < value.len and !std.ascii.isWhitespace(value[end])) : (end += 1) {}
            break :blk end;
        };
        const word = value[index..word_end];
        index = word_end;
        if (tokenEquals(word, "@installed")) {
            result.installed = true;
            continue;
        }
        if (tokenEquals(word, "@builtin")) {
            result.builtin = true;
            continue;
        }
        if (tokenEquals(word, "@enabled")) {
            result.enabled = true;
            continue;
        }
        if (tokenEquals(word, "@updates") or tokenEquals(word, "@outdated")) {
            result.updates = true;
            continue;
        }
        if (tokenEquals(word, "@recommended")) {
            result.recommended = true;
            continue;
        }
        if (tokenEquals(word, "@recentlyUpdated")) {
            result.recently_updated = true;
            continue;
        }
        if (tokenEquals(word, "@restartRequired")) {
            result.restart_required = true;
            continue;
        }
        if (tokenEquals(word, "@recentlyPublished")) {
            result.recently_published = true;
            continue;
        }
        if (tokenEquals(word, "@popular")) {
            result.popular = true;
            continue;
        }
        if (tokenEquals(word, "@disabled")) {
            result.disabled = true;
            continue;
        }
        if (text.items.len > 0) try text.append(arena, ' ');
        try text.appendSlice(arena, if (startsWithIgnoreCase(word, "@ext:")) word[1..] else word);
    }

    result.text = try std.ascii.allocLowerString(arena, text.items);
    result.tags = try tags.toOwnedSlice(arena);
    if (query_mod.Query.isSortInstalled(value)) result.installed = true;
    result.ids = try ids.toOwnedSlice(arena);
    result.included_categories = try included.toOwnedSlice(arena);
    result.excluded_categories = try excluded.toOwnedSlice(arena);
    return result;
}

fn tokenEquals(word: []const u8, token: []const u8) bool {
    return std.ascii.eqlIgnoreCase(word, token);
}

fn startsWithIgnoreCase(text: []const u8, prefix: []const u8) bool {
    return text.len >= prefix.len and std.ascii.eqlIgnoreCase(text[0..prefix.len], prefix);
}

fn matchesCategories(extension: *const IExtension, included: []const []const u8, excluded: []const []const u8) bool {
    for (excluded) |category| {
        if (extension.hasCategory(category)) return false;
    }
    if (included.len == 0) return true;
    if (extension.categories.len == 0) {
        for (included) |category| {
            if (std.ascii.eqlIgnoreCase(category, "none")) return true;
        }
        return false;
    }
    for (included) |category| {
        if (extension.hasCategory(category)) return true;
    }
    return false;
}

fn matchesId(extension: *const IExtension, ids: []const []const u8) bool {
    if (ids.len == 0) return true;
    for (ids) |id| {
        if (std.ascii.eqlIgnoreCase(extension.identifier, id)) return true;
    }
    return false;
}

fn matchesText(extension: *const IExtension, text: []const u8) bool {
    if (text.len == 0) return true;
    return containsIgnoreCase(extension.name, text) or
        containsIgnoreCase(extension.display_name, text) or
        containsIgnoreCase(extension.description, text);
}

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (haystack.len < needle.len) return false;
    var index: usize = 0;
    while (index + needle.len <= haystack.len) : (index += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[index .. index + needle.len], needle)) return true;
    }
    return false;
}

fn lessThanExtension(_: void, a: *const IExtension, b: *const IExtension) bool {
    if (a.is_builtin != b.is_builtin) return !a.is_builtin;
    const display_order = std.ascii.orderIgnoreCase(a.display_name, b.display_name);
    if (display_order != .eq) return display_order == .lt;
    return std.mem.order(u8, a.identifier, b.identifier) == .lt;
}

fn newerExtension(_: void, a: *const IExtension, b: *const IExtension) bool {
    const a_time = a.installed_timestamp orelse 0;
    const b_time = b.installed_timestamp orelse 0;
    if (a_time != b_time) return a_time > b_time;
    return lessThanExtension({}, a, b);
}

/// Port of the local filtered-query behavior: plain text, `@installed`,
/// `@builtin`, `@enabled`, `@disabled`, `category:` and `@id:` combine as
/// predicates. User-installed extensions sort before built-ins, then by
/// display name. Fixed allocation per call; the returned slice is owned by the
/// caller.
pub fn filterExtensions(allocator: Allocator, local: []const IExtension, query_text: []const u8) ![]const *const IExtension {
    return filterExtensionsWithService(allocator, local, query_text, null);
}

fn filterExtensionsWithService(allocator: Allocator, local: []const IExtension, query_text: []const u8, service: ?*service_mod.ExtensionsWorkbenchService) ![]const *const IExtension {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    const parsed = try parseFilter(scratch, query_text);
    // These queries require gallery/update metadata; an unavailable gallery
    // does not turn them into an unfiltered list of installed extensions.
    if (parsed.recommended or parsed.popular or parsed.recently_published or parsed.tags.len > 0 or ((parsed.updates or parsed.restart_required) and service == null)) return allocator.alloc(*const IExtension, 0);
    var result: std.ArrayList(*const IExtension) = .empty;
    errdefer result.deinit(allocator);
    if (parsed.feature_id) |id| {
        const workbench = service orelse return result.toOwnedSlice(allocator);
        const descriptor = workbench.feature_registry.getExtensionFeature(id) orelse return result.toOwnedSlice(allocator);
        for (local) |*extension| {
            const manifest = workbench.localManifest(extension.identifier) orelse continue;
            if (descriptor.should_render(manifest)) try result.append(allocator, extension);
        }
        return result.toOwnedSlice(allocator);
    }
    for (local) |*extension| {
        if (parsed.updates and service.?.availableUpdate(extension.identifier) == null) continue;
        if (parsed.restart_required and service.?.runtimeState(extension.identifier) == null) continue;
        if (parsed.installed and extension.is_builtin) continue;
        if (parsed.recently_updated and (extension.is_builtin or !extension.updated or extension.installed_timestamp == null)) continue;
        if (parsed.builtin and !extension.is_builtin) continue;
        if (parsed.enabled and !extension.isEnabled()) continue;
        if (parsed.disabled and extension.isEnabled()) continue;
        if (!matchesId(extension, parsed.ids)) continue;
        if (!matchesCategories(extension, parsed.included_categories, parsed.excluded_categories)) continue;
        if (!matchesText(extension, parsed.text)) continue;
        try result.append(allocator, extension);
    }
    if (parsed.recently_updated or parsed.sort_update_date) support_sort.stable(*const IExtension, result.items, {}, newerExtension) else support_sort.stable(*const IExtension, result.items, {}, lessThanExtension);
    return result.toOwnedSlice(allocator);
}
