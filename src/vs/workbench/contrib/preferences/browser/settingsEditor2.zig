// Port of the `SettingsEditor2` settings pane from
// `src/vs/workbench/contrib/preferences/browser/settingsEditor2.ts`.
//
// The browser pane builds a DOM header, a TOC `WorkbenchObjectTree` and a
// settings `WorkbenchObjectTree` with per-type renderers. The terminal pane
// keeps the same models and state machine but renders a cell-sized DOM through
// `BodySurface`: a search header, a category TOC, flat group/setting rows with
// two lines per setting (label/control and description), and inline controls.
//
// Terminal adaptations:
// - rows are measured in cells, not pixels; the TOC is hidden below 88 cells
//   (upstream's 700px narrow threshold at 8px/cell);
// - enum controls cycle/accept typed values instead of opening a native
//   select popup; text/number controls use the shared `ui.InputBox`;
// - descriptions are clipped to one row and markdown is rendered as plain
//   text spans (the shared markdown renderer is used by hovers, not rows);
// - the search debounce is immediate plus a deadline-driven refresh when the
//   pane is hosted by a window queue (the host calls `onDeadline`).
const std = @import("std");
const Allocator = std.mem.Allocator;
const ui = @import("ui");
const domViewSurface = @import("../../../../base/browser/ui/domViewSurface.zig");
const theme_colors = @import("../../../browser/themeColors.zig");
const preferences = @import("../../../services/preferences/common/preferences.zig");
const preferencesModels = @import("../../../services/preferences/common/preferencesModels.zig");
const preferencesEditorInput = @import("../../../services/preferences/common/preferencesEditorInput.zig");
const treeModels = @import("./settingsTreeModels.zig");
const settingsLayout = @import("./settingsLayout.zig");
const search = @import("./preferencesSearch.zig");
const indicators = @import("./settingsEditorSettingIndicators.zig");
const contextMenuHandler = @import("../../../../platform/contextview/browser/contextMenuHandler.zig");
const DeadlineTimer = @import("../../../../base/common/deadlineTimer.zig").DeadlineTimer;
const settingsWidgets = @import("./settingsWidgets.zig");
const configuration = @import("../../../../platform/configuration/common/configuration.zig");

pub const SettingsEditor2 = struct {
    pub const ID = "workbench.editor.settings2";

    allocator: Allocator,
    input: *preferencesEditorInput.SettingsEditor2Input,
    catalog: *preferencesModels.Settings2EditorModel,
    tree: *treeModels.SettingsTreeModel,
    arena: std.heap.ArenaAllocator,
    search_box: ui.InputBox,
    edit_box: ui.InputBox,
    query: std.ArrayList(u8) = .empty,
    rows: std.ArrayList(Row) = .empty,
    toc: std.ArrayList(TocRow) = .empty,
    selected_row: usize = 0,
    scroll_row: usize = 0,
    selected_toc: usize = 0,
    target: preferences.SettingsTarget = .user,
    target_label: []const u8 = "User",
    active_category: ?[]const u8 = null,
    focus: Focus = .search,
    editing_row: ?usize = null,
    editing_json: bool = false,
    array_editor: ?*settingsWidgets.ArrayEditor = null,
    object_editor: ?*settingsWidgets.ObjectEditor = null,
    status_message: ?[]const u8 = null,
    settings_count: usize = 0,
    width: usize = 0,
    height: usize = 0,
    palette: ?*const theme_colors.ThemeColors = null,
    dom_body: ?domViewSurface.BodySurface = null,
    collapsed: std.StringHashMap(void),
    window: ?*@import("../../../../base/common/windowDispatch.zig").Queue = null,
    search_timer: DeadlineTimer = .{},
    pending_query: std.ArrayList(u8) = .empty,
    suggestion_matches: std.ArrayList(usize) = .empty,
    suggestion_visible: bool = false,
    suggestion_index: usize = 0,
    suggestion_token_start: usize = 0,
    show_defaults: bool = false,
    defaults_text: ?[]u8 = null,
    defaults_scroll: usize = 0,

    const Focus = enum { search, toc, tree, control };
    const suggestions = [_][]const u8{ "@modified", "@tag:", "@id:", "@lang:", "@ext:", "@feature:" };
    const RowKind = enum { group, setting };
    const Row = struct {
        kind: RowKind,
        element: *treeModels.SettingsTreeElement,
        depth: usize,
        height: usize,
    };
    const TocRow = struct {
        id: []const u8,
        label: []const u8,
        count: usize,
    };

    pub fn init(
        allocator: Allocator,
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
            .search_box = ui.InputBox.init(allocator),
            .edit_box = ui.InputBox.init(allocator),
            .collapsed = std.StringHashMap(void).init(allocator),
            .window = window,
        };
        self.search_box.placeholder = "Search settings";
        self.search_box.placeholder_when_focused = true;
        if (input.pending_query) |pending| try self.setQuery(pending);
        self.target = input.pending_target;
        self.rebuild() catch {};
        return self;
    }

    pub fn deinit(self: *SettingsEditor2) void {
        self.clearCollapsed();
        self.collapsed.deinit();
        self.rows.deinit(self.allocator);
        self.toc.deinit(self.allocator);
        self.query.deinit(self.allocator);
        self.pending_query.deinit(self.allocator);
        self.suggestion_matches.deinit(self.allocator);
        self.search_timer.cancel();
        if (self.defaults_text) |text| self.allocator.free(text);
        self.search_box.deinit();
        self.edit_box.deinit();
        self.closeArrayEditor();
        self.closeObjectEditor();
        self.tree.deinit();
        if (self.dom_body) |*body| body.deinit();
        self.arena.deinit();
        self.allocator.destroy(self);
    }

    pub fn setThemeColors(self: *SettingsEditor2, palette: ?*const theme_colors.ThemeColors) void {
        self.palette = palette;
    }

    pub fn setOptions(self: *SettingsEditor2, query: ?[]const u8, target: preferences.SettingsTarget) void {
        if (query) |value| self.setQuery(value) catch {};
        self.target = target;
        self.rebuild() catch {};
    }

    fn setQuery(self: *SettingsEditor2, value: []const u8) !void {
        try self.query.resize(self.allocator, value.len);
        @memcpy(self.query.items, value);
        self.search_box.setValue(value) catch {};
    }

    pub fn focusPane(self: *SettingsEditor2) void {
        self.focus = .search;
        self.search_box.focused = true;
        self.edit_box.focused = false;
    }

    // ---- model rebuild -------------------------------------------------

    fn refreshSuggestions(self: *SettingsEditor2, query: []const u8) void {
        self.suggestion_visible = false;
        self.suggestion_matches.clearRetainingCapacity();
        if (query.len == 0) return;
        var token_start = query.len;
        while (token_start > 0 and query[token_start - 1] != ' ' and query[token_start - 1] != '\t') token_start -= 1;
        if (token_start >= query.len or query[token_start] != '@') return;
        const token = query[token_start..];
        for (suggestions, 0..) |suggestion, index| {
            if (token.len <= suggestion.len and std.ascii.eqlIgnoreCase(suggestion[0..token.len], token)) {
                self.suggestion_matches.append(self.allocator, index) catch return;
            }
        }
        if (self.suggestion_matches.items.len == 0) return;
        self.suggestion_visible = true;
        self.suggestion_token_start = token_start;
        if (self.suggestion_index >= self.suggestion_matches.items.len) self.suggestion_index = 0;
    }

    fn applySuggestion(self: *SettingsEditor2) !void {
        if (!self.suggestion_visible or self.suggestion_matches.items.len == 0) return;
        const suggestion = suggestions[self.suggestion_matches.items[self.suggestion_index]];
        var updated: std.ArrayList(u8) = .empty;
        const current = self.search_box.getValue();
        const prefix_end = @min(self.suggestion_token_start, current.len);
        try updated.appendSlice(self.arena.allocator(), current[0..prefix_end]);
        try updated.appendSlice(self.arena.allocator(), suggestion);
        self.suggestion_visible = false;
        try self.scheduleSearch(updated.items);
        try self.flushSearch();
        self.suggestion_visible = false;
    }

    fn renderSuggestions(self: *SettingsEditor2, doc: *ui.Document, fg: ui.Color, selection: ui.Color, dim: ui.Color) !void {
        if (self.suggestion_matches.items.len == 0) return;
        var width: usize = 0;
        for (self.suggestion_matches.items) |index| width = @max(width, suggestions[index].len);
        width = @min(self.width -| 2, width + 4);
        const height = self.suggestion_matches.items.len + 2;
        const x: usize = @min(self.widget_width() -| 1, 1);
        const y: usize = 2;
        try addBox(doc, x, y, width, height, selection);
        for (self.suggestion_matches.items, 0..) |index, position| {
            if (position + 2 >= height + 1) break;
            const selected = position == self.suggestion_index;
            try addText(doc, x + 2, y + 1 + position, width -| 3, suggestions[index], .{ .color = if (selected) fg else dim, .bold = selected });
        }
    }

    fn widget_width(self: *const SettingsEditor2) usize {
        return self.width;
    }

    fn scheduleSearch(self: *SettingsEditor2, query: []const u8) !void {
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
        self.refreshSuggestions(self.query.items);
        try self.rebuild();
    }

    fn applyPendingSearch(context: *anyopaque) void {
        const self: *SettingsEditor2 = @ptrCast(@alignCast(context));
        self.flushSearch() catch {};
    }

    fn rebuild(self: *SettingsEditor2) !void {
        self.closeArrayEditor();
        self.closeObjectEditor();
        _ = self.arena.reset(.free_all);
        self.rows.clearRetainingCapacity();
        self.toc.clearRetainingCapacity();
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
            .category_filter = self.active_category,
        };
        if (parsed.text.len > 0) {
            const filtered = try search.filterGroups(arena, self.catalog.settingsGroups(), parsed.text);
            try self.tree.updateFromGroups(filtered);
        } else {
            try self.tree.updateFromGroups(self.catalog.settingsGroups());
        }
        self.target_label = switch (self.target) {
            .user => "User",
            .workspace => "Workspace",
            .folder => "Folder",
        };
        if (self.tree.root) |root| {
            for (root.children) |child| {
                if (child.kind == .group) try self.appendRows(child, 0);
            }
            try self.buildToc(root);
        }
        if (self.selected_row >= self.rows.items.len) self.selected_row = self.rows.items.len -| 1;
        self.clampScroll();
    }

    fn appendRows(self: *SettingsEditor2, group: *treeModels.SettingsTreeElement, depth: usize) !void {
        try self.rows.append(self.allocator, .{ .kind = .group, .element = group, .depth = depth, .height = 1 });
        if (self.collapsed.contains(group.id)) return;
        for (group.children) |child| {
            switch (child.kind) {
                .group => try self.appendRows(child, depth + 1),
                .setting => {
                    try self.rows.append(self.allocator, .{ .kind = .setting, .element = child, .depth = depth + 1, .height = 2 });
                    self.settings_count += 1;
                },
            }
        }
    }

    fn buildToc(self: *SettingsEditor2, root: *treeModels.SettingsTreeElement) !void {
        for (settingsLayout.tocData.children) |entry| {
            if (entry.hide) continue;
            var count: usize = 0;
            for (root.children) |candidate| {
                if (std.mem.eql(u8, candidate.id, entry.id)) count = countSettings(candidate);
            }
            try self.toc.append(self.allocator, .{
                .id = entry.id,
                .label = entry.label,
                .count = count,
            });
        }
    }

    fn countSettings(element: *const treeModels.SettingsTreeElement) usize {
        var count: usize = if (element.kind == .setting) 1 else 0;
        for (element.children) |child| count += countSettings(child);
        return count;
    }

    fn clampScroll(self: *SettingsEditor2) void {
        if (self.rows.items.len == 0) {
            self.scroll_row = 0;
            return;
        }
        if (self.scroll_row >= self.rows.items.len) self.scroll_row = self.rows.items.len - 1;
        if (self.selected_row < self.scroll_row) self.scroll_row = self.selected_row;
        while (self.scroll_row < self.selected_row and !self.rowVisibleFrom(self.scroll_row, self.selected_row)) : (self.scroll_row += 1) {}
    }

    fn rowVisibleFrom(self: *SettingsEditor2, start: usize, target: usize) bool {
        var lines: usize = 0;
        var index = start;
        while (index <= target and index < self.rows.items.len) : (index += 1) {
            lines += self.rows.items[index].height;
        }
        return lines <= self.listHeight();
    }

    fn listHeight(self: *SettingsEditor2) usize {
        return self.height -| 3;
    }

    // ---- paint ---------------------------------------------------------

    pub fn paint(self: *SettingsEditor2, frame: *ui.Frame, x: usize, y: usize, w: usize, h: usize) !void {
        if (w == 0 or h == 0) return;
        self.width = w;
        self.height = h;
        const palette = self.palette;
        const bg = if (palette) |p| p.colorOr("editor.background", p.background) else ui.Color{ .r = 30, .g = 30, .b = 33 };
        const fg = if (palette) |p| p.colorOr("editor.foreground", p.foreground) else ui.Color{ .r = 204, .g = 204, .b = 204 };
        const dim = if (palette) |p| p.color("disabledForeground", .{ 128, 128, 128 }) else ui.Color{ .r = 128, .g = 128, .b = 128 };
        const selection = if (palette) |p| p.color("settings.focusedRowBackground", .{ 4, 57, 94 }) else ui.Color{ .r = 4, .g = 57, .b = 94 };
        const border = if (palette) |p| p.color("settings.headerBorder", .{ 60, 60, 60 }) else ui.Color{ .r = 60, .g = 60, .b = 60 };
        const accent = if (palette) |p| p.color("focusBorder", .{ 0, 127, 212 }) else ui.Color{ .r = 0, .g = 127, .b = 212 };

        const body = self.bodySurface();
        const doc = (try body.begin(w, h, bg)) orelse return;
        self.search_box.focused = self.focus == .search;
        self.search_box.color = fg;
        self.search_box.background = null;
        self.search_box.focus_background = selection;
        self.search_box.placeholder_color = dim;
        if (self.show_defaults) {
            try self.renderDefaultSettings(doc, fg, dim, selection, border);
            try body.finish(&frame.next, x, y, w, h);
            return;
        }
        try self.renderHeader(doc, fg, dim, border, accent);
        try self.renderBody(doc, fg, dim, selection, border, accent);
        if (self.array_editor) |editor| {
            try editor.render(doc, w, h, fg, bg, dim, selection);
        }
        if (self.object_editor) |editor| {
            try editor.render(doc, w, h, fg, bg, dim, selection);
        }
        if (self.suggestion_visible) try self.renderSuggestions(doc, fg, selection, dim);
        try body.finish(&frame.next, x, y, w, h);
    }

    fn bodySurface(self: *SettingsEditor2) *domViewSurface.BodySurface {
        if (self.dom_body == null) self.dom_body = domViewSurface.BodySurface.init(self.allocator);
        return &self.dom_body.?;
    }

    /// Enters the read-only default-settings view generated from the
    /// `DefaultSettings` model. `null` leaves the current mode unchanged.
    pub fn setDefaultSettings(self: *SettingsEditor2, defaults: ?*@import("../../../services/preferences/common/preferencesModels.zig").DefaultSettings) void {
        if (defaults) |model| {
            self.closeArrayEditor();
            self.closeObjectEditor();
            if (self.defaults_text) |text| self.allocator.free(text);
            self.defaults_text = model.toJsonText(self.allocator) catch null;
            self.defaults_scroll = 0;
            self.show_defaults = self.defaults_text != null;
            self.focus = .tree;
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
        try addText(doc, 1, 0, self.width -| 2, "Default Settings (read-only)  Esc close", .{ .color = fg, .bold = true });
        try addText(doc, 1, 1, self.width -| 2, "Generated from the configuration registry catalog.", .{ .color = dim });
        const text = self.defaults_text orelse return;
        var total: usize = 0;
        var count = std.mem.splitScalar(u8, text, '\n');
        while (count.next()) |_| total += 1;
        const visible = self.height -| 3;
        if (self.defaults_scroll > total -| visible) self.defaults_scroll = total -| visible;
        var lines = std.mem.splitScalar(u8, text, '\n');
        var index: usize = 0;
        var row: usize = 0;
        while (lines.next()) |line| : (index += 1) {
            if (index < self.defaults_scroll) continue;
            if (row >= visible) break;
            var number_buf: [16]u8 = undefined;
            const number = std.fmt.bufPrint(&number_buf, "{d:>5} ", .{index + 1}) catch "";
            try addText(doc, 0, 2 + row, 6, number, .{ .color = dim });
            try addText(doc, 6, 2 + row, self.width -| 6, line, .{ .color = fg });
            row += 1;
        }
        _ = border;
    }

    fn renderHeader(self: *SettingsEditor2, doc: *ui.Document, fg: ui.Color, dim: ui.Color, border: ui.Color, accent: ui.Color) !void {
        _ = accent;
        _ = border;
        const width = self.width;
        const search_x: usize = 1;
        const target_width: usize = 18;
        const filter_width: usize = 8;
        const count_width: usize = 14;
        const search_width = width -| (search_x + target_width + filter_width + count_width + 2);
        if (search_width > 4) {
            const container = try doc.createElement(.div);
            container.setStyle(.{
                .position = .absolute,
                .left = .{ .cells = @floatFromInt(search_x) },
                .top = .{ .cells = 0 },
                .width = .{ .cells = @floatFromInt(search_width) },
                .height = .{ .cells = 1 },
                .background = null,
            });
            const node = try self.search_box.build(doc, search_width);
            _ = try container.appendChild(node);
            if (doc.root) |root| _ = try root.appendChild(container);
        }
        var count_buf: [48]u8 = undefined;
        const count_text = std.fmt.bufPrint(&count_buf, "{d} Settings", .{self.settings_count}) catch "";
        try addText(doc, width -| (target_width + filter_width + count_width), 0, count_width, count_text, .{ .color = dim });
        const filter_x = width -| (target_width + filter_width);
        try addText(doc, filter_x, 0, filter_width, "[Filter]", .{ .color = fg, .bold = true });
        const target_text = std.fmt.bufPrint(&count_buf, "{s} v", .{self.target_label}) catch "";
        try addText(doc, width -| target_width, 0, target_width, target_text, .{ .color = fg, .bold = true });
        try addText(doc, 0, 1, width, if (self.status_message) |message| message else "Ctrl+, Settings  |  @modified  @tag:  @id:  @lang:", .{ .color = if (self.status_message != null) .{ .r = 220, .g = 120, .b = 120 } else dim });
    }

    fn renderBody(self: *SettingsEditor2, doc: *ui.Document, fg: ui.Color, dim: ui.Color, selection: ui.Color, border: ui.Color, accent: ui.Color) !void {
        const width = self.width;
        const height = self.height;
        if (height <= 3) return;
        const toc_width: usize = if (width >= 88) 24 else 0;
        if (toc_width > 0) {
            try addText(doc, toc_width, 2, 1, "", .{});
            for (self.toc.items, 0..) |entry, index| {
                if (2 + index >= height) break;
                var label_buf: [64]u8 = undefined;
                const label = std.fmt.bufPrint(&label_buf, "{s} ({d})", .{ entry.label, entry.count }) catch entry.label;
                const selected = self.active_category != null and std.mem.eql(u8, self.active_category.?, entry.id);
                if (selected) {
                    try addBox(doc, 0, 2 + index, toc_width, 1, selection);
                }
                try addText(doc, 1, 2 + index, toc_width -| 2, label, .{ .color = if (selected) fg else dim });
            }
        }
        const list_x = if (toc_width > 0) toc_width + 1 else 0;
        const list_width = width -| list_x;
        var line: usize = 0;
        var index = self.scroll_row;
        while (index < self.rows.items.len and 2 + line < height) : (index += 1) {
            const row = self.rows.items[index];
            if (line + row.height > height - 2) break;
            const row_y = 2 + line;
            const selected = index == self.selected_row;
            if (selected and self.focus != .search) try addBox(doc, list_x, row_y, list_width, row.height, selection);
            switch (row.kind) {
                .group => {
                    const arrow = if (self.collapsed.contains(row.element.id)) ">" else "v";
                    var label_buf: [128]u8 = undefined;
                    const label = std.fmt.bufPrint(&label_buf, "{s} {s}", .{ arrow, row.element.label }) catch row.element.label;
                    try addText(doc, list_x + row.depth * 2, row_y, list_width -| row.depth * 2, label, .{ .color = fg, .bold = true });
                    var count_buf: [32]u8 = undefined;
                    const count = std.fmt.bufPrint(&count_buf, "{d}", .{row.element.count}) catch "";
                    try addText(doc, width -| 6, row_y, 5, count, .{ .color = dim });
                },
                .setting => {
                    if (row.element.is_configured) try addText(doc, list_x, row_y, 1, "*", .{ .color = accent });
                    const setting = row.element.setting.?;
                    const label = setting.key;
                    try addText(doc, list_x + 2, row_y, list_width -| 28, label, .{ .color = fg });
                    try self.renderControl(doc, row, row_y, list_x, list_width, fg, dim, accent);
                    if (self.editing_row != null and self.editing_row.? == index) {
                        try self.renderEditBox(doc, row_y, list_x, list_width, fg, dim, selection);
                    }
                    const indicator_label = indicators.SettingsTreeIndicatorsLabel.label(self.arena.allocator(), row.element) catch "";
                    if (row.element.description.len > 0) {
                        const suffix_width = if (indicator_label.len > 0) indicator_label.len + 3 else 0;
                        try addText(doc, list_x + 2, row_y + 1, list_width -| (3 + suffix_width), row.element.description[0], .{ .color = dim });
                    }
                    if (indicator_label.len > 0) {
                        try addText(doc, width -| (indicator_label.len + 1), row_y + 1, indicator_label.len, indicator_label, .{ .color = accent });
                    }
                },
            }
            line += row.height;
        }
        if (self.rows.items.len == 0) {
            try addText(doc, list_x + 1, 3, list_width -| 2, "No settings found", .{ .color = dim });
        }
        _ = border;
    }

    fn renderControl(self: *SettingsEditor2, doc: *ui.Document, row: Row, y: usize, list_x: usize, list_width: usize, fg: ui.Color, dim: ui.Color, accent: ui.Color) !void {
        _ = list_x;
        const setting = row.element.setting.?;
        const value = self.valueText(row.element.value) catch "";
        const control_x = self.width -| 26;
        switch (setting.value_type) {
            .boolean => {
                const checked = if (row.element.value) |v| (v.* == .bool and v.bool) else false;
                try addText(doc, control_x, y, 4, if (checked) "[x]" else "[ ]", .{ .color = accent });
            },
            .enum_value => try addText(doc, control_x, y, 24, value, .{ .color = fg }),
            .integer, .number, .nullable_integer, .nullable_number, .string, .multiline_string => try addText(doc, control_x, y, 24, value, .{ .color = dim }),
            .array, .object, .complex, .complex_object, .boolean_object, .exclude, .include, .language_tag, .extension_toggle => try addText(doc, control_x, y, 24, "Edit in JSON", .{ .color = dim }),
            else => try addText(doc, control_x, y, 24, value, .{ .color = dim }),
        }
        _ = list_width;
    }

    fn renderEditBox(self: *SettingsEditor2, doc: *ui.Document, y: usize, list_x: usize, list_width: usize, fg: ui.Color, dim: ui.Color, selection: ui.Color) !void {
        _ = list_x;
        _ = list_width;
        const control_x = self.width -| 26;
        const width: usize = 24;
        self.edit_box.focused = self.focus == .control;
        self.edit_box.color = fg;
        self.edit_box.background = selection;
        self.edit_box.borderless = true;
        const container = try doc.createElement(.div);
        container.setStyle(.{
            .position = .absolute,
            .left = .{ .cells = @floatFromInt(control_x) },
            .top = .{ .cells = @floatFromInt(y) },
            .width = .{ .cells = @floatFromInt(width) },
            .height = .{ .cells = 1 },
        });
        const node = try self.edit_box.build(doc, width);
        _ = try container.appendChild(node);
        if (doc.root) |root| _ = try root.appendChild(container);
        _ = dim;
    }

    fn valueText(self: *SettingsEditor2, value: ?*const std.json.Value) ![]const u8 {
        const raw = value orelse return "";
        return switch (raw.*) {
            .string => |text| text,
            .bool => |inner| if (inner) "true" else "false",
            .integer => |inner| try std.fmt.allocPrint(self.arena.allocator(), "{d}", .{inner}),
            .float => |inner| try std.fmt.allocPrint(self.arena.allocator(), "{d}", .{inner}),
            .number_string => |text| text,
            .null => "",
            .array => |items| try std.fmt.allocPrint(self.arena.allocator(), "[{d} items]", .{items.items.len}),
            .object => |entries| try std.fmt.allocPrint(self.arena.allocator(), "{d} entries", .{entries.count()}),
        };
    }

    // ---- input ---------------------------------------------------------

    pub fn handleKey(self: *SettingsEditor2, event: *const ui.KeyEvent) !bool {
        const mutable = @constCast(event);
        if (self.show_defaults) return self.handleDefaultSettingsKey(event);
        if (self.object_editor) |editor| {
            const action = try editor.handleKey(event);
            switch (action) {
                .none => {},
                .close => self.closeObjectEditor(),
                .save => {
                    const value = try editor.toJson(self.arena.allocator());
                    const key = editor.key;
                    self.closeObjectEditor();
                    try self.updateValue(key, value);
                },
            }
            return true;
        }
        if (self.array_editor) |editor| {
            const action = try editor.handleKey(event);
            switch (action) {
                .none => {},
                .close => self.closeArrayEditor(),
                .save => {
                    const numbers = if (editor.items.items.len > 0 and editor.key.len > 0) blk: {
                        const setting = if (self.currentRow()) |row| row.element.setting else null;
                        break :blk if (setting) |value| value.array_item_type != null and
                            (std.mem.eql(u8, value.array_item_type.?, "integer") or std.mem.eql(u8, value.array_item_type.?, "number")) else false;
                    } else false;
                    const value = try editor.toJson(self.arena.allocator(), numbers);
                    const key = editor.key;
                    self.closeArrayEditor();
                    try self.updateValue(key, value);
                },
            }
            return true;
        }
        if (event.mods.ctrl) {
            const character = switch (event.key) {
                .text => |text| text,
                else => "",
            };
            if (std.mem.eql(u8, character, "f")) {
                self.focus = .search;
                self.search_box.focused = true;
                return true;
            }
            if (std.mem.eql(u8, character, "j")) {
                try self.openJsonForSetting();
                return true;
            }
        }
        switch (self.focus) {
            .search => return self.handleSearchKey(mutable),
            .toc => return self.handleTocKey(mutable),
            .control => return self.handleControlKey(mutable),
            .tree => return self.handleTreeKey(mutable),
        }
    }

    fn handleSearchKey(self: *SettingsEditor2, event: *ui.KeyEvent) !bool {
        if (self.suggestion_visible) {
            switch (event.key) {
                .down => {
                    if (self.suggestion_index + 1 < self.suggestion_matches.items.len) self.suggestion_index += 1;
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
                    self.suggestion_visible = false;
                    return true;
                },
                else => {},
            }
        }
        switch (event.key) {
            .escape => {
                if (self.query.items.len > 0) {
                    self.search_timer.cancel();
                    self.pending_query.clearRetainingCapacity();
                    self.query.clearRetainingCapacity();
                    self.search_box.setValue("") catch {};
                    try self.rebuild();
                    return true;
                }
                return false;
            },
            .down, .enter, .tab => {
                try self.flushSearch();
                self.focus = .tree;
                self.search_box.focused = false;
                return true;
            },
            .up => return false,
            else => {},
        }
        if (!self.search_box.handleKey(event)) return false;
        const after = self.search_box.getValue();
        self.refreshSuggestions(after);
        if (!std.mem.eql(u8, after, self.query.items)) {
            try self.scheduleSearch(after);
        }
        return true;
    }

    fn handleTocKey(self: *SettingsEditor2, event: *ui.KeyEvent) !bool {
        switch (event.key) {
            .up => {
                self.selected_toc = self.selected_toc -| 1;
                return true;
            },
            .down => {
                if (self.selected_toc + 1 < self.toc.items.len) self.selected_toc += 1;
                return true;
            },
            .enter => {
                try self.chooseCategory(self.selected_toc);
                self.focus = .tree;
                return true;
            },
            .f9 => {
                if (!event.mods.shift) return false;
                const row = self.currentRow() orelse return false;
                if (row.kind != .setting) return false;
                self.showRowContextMenu(row.element.setting.?, .{ .x = 2, .y = 3 + self.selected_row });
                return true;
            },
            .escape => {
                self.focus = .search;
                return true;
            },
            .tab => {
                self.focus = .tree;
                return true;
            },
            else => return false,
        }
    }

    fn handleTreeKey(self: *SettingsEditor2, event: *ui.KeyEvent) !bool {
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
            .right => {
                const row = self.currentRow() orelse return false;
                if (row.kind == .group) {
                    _ = self.collapsed.remove(row.element.id);
                    try self.rebuild();
                } else {
                    try self.beginEdit();
                }
                return true;
            },
            .left => {
                const row = self.currentRow() orelse return false;
                if (row.kind == .group) {
                    const key = try self.allocator.dupe(u8, row.element.id);
                    try self.collapsed.put(key, {});
                    try self.rebuild();
                } else {
                    self.focus = .toc;
                }
                return true;
            },
            .enter, .text => {
                const is_space = switch (event.key) {
                    .text => |text| std.mem.eql(u8, text, " "),
                    else => false,
                };
                if (std.meta.activeTag(event.key) == .text and !is_space) return false;
                const row = self.currentRow() orelse return false;
                if (row.kind == .group) {
                    if (self.collapsed.contains(row.element.id)) {
                        _ = self.collapsed.remove(row.element.id);
                    } else {
                        const key = try self.allocator.dupe(u8, row.element.id);
                        try self.collapsed.put(key, {});
                    }
                    try self.rebuild();
                } else if (std.meta.activeTag(event.key) == .enter) {
                    try self.beginEdit();
                } else {
                    try self.toggleCurrent();
                }
                return true;
            },
            .f9 => {
                if (!event.mods.shift) return false;
                const row = self.currentRow() orelse return false;
                if (row.kind != .setting) return false;
                self.showRowContextMenu(row.element.setting.?, .{ .x = 2, .y = 3 + self.selected_row });
                return true;
            },
            .escape => {
                self.focus = .search;
                return true;
            },
            .tab => {
                self.focus = .toc;
                return true;
            },
            else => return false,
        }
    }

    fn handleControlKey(self: *SettingsEditor2, event: *ui.KeyEvent) !bool {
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
                self.focus = .tree;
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

    const FilterAction = struct {
        pane: *SettingsEditor2,
        token: []const u8,

        pub fn run(action: *@This()) !void {
            try action.pane.applyFilterToken(action.token);
        }
    };

    fn showFilterMenu(self: *SettingsEditor2, anchor: contextMenuHandler.Anchor) void {
        const service = self.input.context_menu orelse return;
        const menu = contextMenuHandler.Menu.init(self.allocator, @as(u8, 0), struct {
            fn run(_: *u8, _: []const u8) !void {}
        }.run) catch return;
        const items = [_]struct { label: []const u8, token: []const u8 }{
            .{ .label = "Modified", .token = "@modified" },
            .{ .label = "Advanced", .token = "@tag:advanced" },
            .{ .label = "Experimental", .token = "@tag:experimental" },
            .{ .label = "Setting ID...", .token = "@id:" },
            .{ .label = "Language...", .token = "@lang:" },
            .{ .label = "Extension...", .token = "@ext:" },
        };
        for (items) |item| {
            menu.addAction(item.token, item.label, null, FilterAction{ .pane = self, .token = item.token }) catch return;
        }
        service.showContextMenu(menu, anchor) catch {
            menu.deinit();
        };
    }

    /// Appends a filter token to the current query. Tokens ending in `:` leave
    /// focus in the search box so the user can finish the id/language/extension.
    pub fn applyFilterToken(self: *SettingsEditor2, token: []const u8) !void {
        const current = self.search_box.getValue();
        var query: std.ArrayList(u8) = .empty;
        if (current.len > 0) {
            try query.appendSlice(self.arena.allocator(), current);
            if (current[current.len - 1] != ' ') try query.append(self.arena.allocator(), ' ');
        }
        try query.appendSlice(self.arena.allocator(), token);
        try self.scheduleSearch(query.items);
        try self.flushSearch();
        if (token.len > 0 and token[token.len - 1] == ':') {
            self.focus = .search;
            self.search_box.focused = true;
        } else {
            self.focus = .tree;
            self.search_box.focused = false;
        }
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
        self.input.configuration.updateResourceValue(key, null, overrides, self.target.configurationTarget()) catch {
            self.status_message = "The setting could not be reset.";
            return;
        };
        self.status_message = "Reset the setting.";
        try self.rebuild();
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
            .enum_value => try self.cycleEnum(row),
            .integer, .number, .nullable_integer, .nullable_number, .string, .multiline_string => {
                self.editing_row = self.selected_row;
                self.editing_json = false;
                const text = self.valueText(row.element.value) catch "";
                try self.edit_box.setValue(text);
                self.edit_box.focused = true;
                self.focus = .control;
            },
            .array => try self.openArrayEditor(row),
            .object, .boolean_object, .include, .exclude => self.openObjectEditor(row) catch |err| switch (err) {
                error.UnsupportedObject => try self.beginJsonEdit(row),
                else => return err,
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
        self.focus = .control;
        self.status_message = "Editing the value as JSON. Enter commits; Escape cancels. Ctrl+J opens the file.";
    }

    fn openObjectEditor(self: *SettingsEditor2, row: Row) !void {
        self.closeObjectEditor();
        const setting = row.element.setting.?;
        self.object_editor = try settingsWidgets.ObjectEditor.init(self.allocator, setting.key, row.element.value, setting.value_type == .exclude or setting.value_type == .include);
        self.focus = .control;
        self.edit_box.focused = false;
        self.status_message = "Editing object values. Ctrl+Enter saves.";
    }

    fn closeObjectEditor(self: *SettingsEditor2) void {
        if (self.object_editor) |editor| {
            editor.deinit();
            self.object_editor = null;
        }
    }

    fn openArrayEditor(self: *SettingsEditor2, row: Row) !void {
        self.closeArrayEditor();
        const setting = row.element.setting.?;
        self.array_editor = try settingsWidgets.ArrayEditor.init(self.allocator, setting.key, row.element.value);
        self.focus = .control;
        self.edit_box.focused = false;
        self.status_message = "Editing list values. Ctrl+Enter saves.";
    }

    fn closeArrayEditor(self: *SettingsEditor2) void {
        if (self.array_editor) |editor| {
            editor.deinit();
            self.array_editor = null;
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
                        break :blk try std.fs.path.join(arena, &.{ workspace.getWorkspace().folders.items[0].resource, ".vscode", "settings.json" });
                    }
                }
                break :blk self.input.settingsPath();
            },
            .folder => |folder| try std.fs.path.join(arena, &.{ folder, ".vscode", "settings.json" }),
        } orelse {
            self.status_message = "No settings file is available for this target.";
            return;
        };
        try self.input.editor_service.openEditor(path, .{});
        self.status_message = "Opened the settings file for this value.";
    }

    fn cancelEdit(self: *SettingsEditor2) void {
        self.editing_row = null;
        self.editing_json = false;
        self.focus = .tree;
        self.edit_box.focused = false;
    }

    fn commitEdit(self: *SettingsEditor2) !void {
        const index = self.editing_row orelse {
            self.focus = .tree;
            return;
        };
        if (index >= self.rows.items.len) return;
        const row = self.rows.items[index];
        const setting = row.element.setting.?;
        const text = self.edit_box.getValue();
        if (self.editing_json) {
            var parsed = std.json.parseFromSlice(std.json.Value, self.arena.allocator(), text, .{}) catch {
                self.status_message = "Invalid JSON value.";
                return;
            };
            defer parsed.deinit();
            try self.updateValue(setting.key, parsed.value);
            self.editing_row = null;
            self.editing_json = false;
            self.edit_box.focused = false;
            self.focus = .tree;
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
        self.editing_row = null;
        self.editing_json = false;
        self.edit_box.focused = false;
        self.focus = .tree;
    }

    fn toggleCurrent(self: *SettingsEditor2) !void {
        const row = self.currentRow() orelse return;
        const current = if (row.element.value) |value| (value.* == .bool and value.bool) else false;
        try self.updateValue(row.element.setting.?.key, .{ .bool = !current });
    }

    fn cycleEnum(self: *SettingsEditor2, row: Row) !void {
        const setting = row.element.setting.?;
        const values = setting.enum_values orelse return;
        if (values.len == 0) return;
        const current = if (row.element.value) |value| (if (value.* == .string) value.string else "") else "";
        var next: usize = 0;
        for (values, 0..) |candidate, index| {
            if (std.mem.eql(u8, candidate, current)) {
                next = (index + 1) % values.len;
                break;
            }
        }
        try self.updateValue(setting.key, .{ .string = values[next] });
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
        if (index >= self.toc.items.len) return;
        const id = self.toc.items[index].id;
        if (self.active_category) |current| {
            if (std.mem.eql(u8, current, id)) {
                self.active_category = null;
            } else {
                self.active_category = id;
            }
        } else {
            self.active_category = id;
        }
        try self.rebuild();
    }

    pub fn pointerAt(self: *SettingsEditor2, x: usize, y: usize) !?ui.Pointer {
        if (y == 0) return .text;
        if (y == 1) return .default;
        const toc_width: usize = if (self.width >= 88) 24 else 0;
        if (toc_width > 0 and x < toc_width) return .pointer;
        if (x + 26 >= self.width) return .pointer;
        return .default;
    }

    pub fn handleMouse(self: *SettingsEditor2, event: *const ui.MouseEvent) !bool {
        if (self.array_editor != null or self.object_editor != null) return true;
        if (event.kind != .down) return false;
        const width = self.width;
        const height = self.height;
        if (event.y == 0) {
            if (event.x >= width -| 18) {
                try self.cycleTarget();
                return true;
            }
            if (event.x >= width -| 26 and event.x < width -| 18) {
                self.showFilterMenu(.{ .x = event.x, .y = event.y, .opening_press = true });
                return true;
            }
            self.focus = .search;
            self.search_box.focused = true;
            return true;
        }
        if (event.y == 1) return true;
        const toc_width: usize = if (width >= 88) 24 else 0;
        if (toc_width > 0 and event.x < toc_width and event.y >= 2) {
            const index = event.y - 2;
            if (index < self.toc.items.len) {
                self.selected_toc = index;
                try self.chooseCategory(index);
                self.focus = .tree;
                return true;
            }
        }
        const list_x = if (toc_width > 0) toc_width + 1 else 0;
        if (event.x < list_x or event.y < 2) return false;
        var line: usize = 0;
        var index = self.scroll_row;
        while (index < self.rows.items.len) : (index += 1) {
            const row = self.rows.items[index];
            if (event.y >= 2 + line and event.y < 2 + line + row.height) {
                self.selected_row = index;
                self.focus = .tree;
                if (event.button == .right and row.kind == .setting) {
                    self.showRowContextMenu(row.element.setting.?, .mouse(event));
                    self.clampScroll();
                    return true;
                }
                if (row.kind == .group) {
                    try self.toggleGroup(row);
                } else if (event.x >= width -| 26) {
                    try self.beginEdit();
                }
                self.clampScroll();
                return true;
            }
            line += row.height;
            if (2 + line >= height) break;
        }
        return false;
    }

    fn toggleGroup(self: *SettingsEditor2, row: Row) !void {
        const key = try self.allocator.dupe(u8, row.element.id);
        if (self.collapsed.contains(row.element.id)) {
            _ = self.collapsed.remove(row.element.id);
            self.allocator.free(key);
        } else {
            try self.collapsed.put(key, {});
        }
        try self.rebuild();
    }

    fn cycleTarget(self: *SettingsEditor2) !void {
        const host = self.input.workspace;
        const has_workspace = if (host) |workspace| workspace.getWorkbenchState() != .EMPTY else false;
        const folder = if (host) |workspace| if (workspace.getWorkspace().folders.items.len > 0) workspace.getWorkspace().folders.items[0].resource else null else null;
        self.target = switch (self.target) {
            .user => if (has_workspace) .workspace else .user,
            .workspace => if (folder) |resource| .{ .folder = resource } else .user,
            .folder => .user,
        };
        try self.rebuild();
    }

    fn clearCollapsed(self: *SettingsEditor2) void {
        var iterator = self.collapsed.keyIterator();
        while (iterator.next()) |key| self.allocator.free(key.*);
        self.collapsed.clearRetainingCapacity();
    }
};

fn addText(doc: *ui.Document, x: usize, y: usize, width: usize, text: []const u8, style: ui.Style) !void {
    const node = try doc.createElement(.div);
    node.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = @floatFromInt(x) },
        .top = .{ .cells = @floatFromInt(y) },
        .width = .{ .cells = @floatFromInt(width) },
        .height = .{ .cells = 1 },
        .overflow = .hidden,
        .white_space = .pre,
        .color = style.color,
        .background = style.background,
        .bold = style.bold,
        .dim = style.dim,
    });
    if (text.len > 0) _ = try node.appendChild(try doc.createText(text));
    if (doc.root) |root| _ = try root.appendChild(node);
}

fn addBox(doc: *ui.Document, x: usize, y: usize, width: usize, height: usize, color: ui.Color) !void {
    const node = try doc.createElement(.div);
    node.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = @floatFromInt(x) },
        .top = .{ .cells = @floatFromInt(y) },
        .width = .{ .cells = @floatFromInt(width) },
        .height = .{ .cells = @floatFromInt(height) },
        .background = color,
    });
    if (doc.root) |root| _ = try root.appendChild(node);
}

const pane_mod = @import("../../../browser/parts/editor/editorPane.zig");
const EditorInput = @import("../../../common/editor/editorInput.zig").EditorInput;

pub fn fromTab(tab: *pane_mod.Tab) ?*SettingsEditor2 {
    if (!std.mem.eql(u8, tab.input.type_id, preferencesEditorInput.SettingsEditor2Input.ID)) return null;
    return @ptrCast(@alignCast((tab.registered_pane orelse return null).context));
}

pub fn descriptor(opening: *@import("../../../services/editor/browser/editorService.zig").EditorOpening) @import("../../../browser/parts/editor/editorPaneRegistry.zig").Descriptor {
    return .{ .id = SettingsEditor2.ID, .input_type_id = preferencesEditorInput.SettingsEditor2Input.ID, .context = opening, .create = createTab };
}

fn createTab(context: *anyopaque, input: *EditorInput, placement: @import("../../../browser/parts/editor/editorPaneRegistry.zig").PanePlacement) !*pane_mod.Tab {
    const opening: *@import("../../../services/editor/browser/editorService.zig").EditorOpening = @ptrCast(@alignCast(context));
    const settings: *preferencesEditorInput.SettingsEditor2Input = @ptrCast(@alignCast(input.impl orelse return error.InvalidEditorInput));
    const pane = try SettingsEditor2.init(opening.allocator, settings, opening.window_events);
    errdefer pane.deinit();
    var control = pane_mod.RegisteredPane.init(pane);
    control.focus = struct {
        fn focus(ctx: *anyopaque) void {
            const editor: *SettingsEditor2 = @ptrCast(@alignCast(ctx));
            editor.focusPane();
        }
    }.focus;
    control.set_input_options = setInputOptions;
    setInputOptions(pane, input);
    return pane_mod.Tab.initRegisteredPane(opening.view_factory, opening.allocator, opening.io, input, placement.width, placement.height, "Settings", false, control);
}

fn setInputOptions(context: *anyopaque, input: *EditorInput) void {
    const pane: *SettingsEditor2 = @ptrCast(@alignCast(context));
    const settings: *preferencesEditorInput.SettingsEditor2Input = @ptrCast(@alignCast(input.impl.?));
    pane.setOptions(settings.pending_query, settings.pending_target);
    if (settings.show_defaults) pane.setDefaultSettings(settings.defaults);
}
