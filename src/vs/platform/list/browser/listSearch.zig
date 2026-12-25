// Terminal type-navigation (`/`) controller for registered `WorkbenchListWidget`s.
// Mirrors upstream `TypeNavigationController.onInput` in
// `src/vs/base/browser/ui/list/listWidget.ts`.
//
// Two modes mirror upstream `workbench.list.typeNavigationMode`: `automatic`
// also starts from a printable key when no keybinding matches, while `trigger`
// only starts via `list.triggerTypeNavigation` (or the Explorer `/` binding).
// Type navigation selects a matching row; it is not tree find's filter/highlight
// mode and never changes row visibility or decorations. The terminal shows the
// query in the sidebar title because upstream's type-ahead is invisible.
const std = @import("std");
const ui = @import("ui");
const list_service = @import("listService.zig");
const contextkey = @import("../../contextkey/common/contextkey.zig");
const keybinding_resolver = @import("../../keybinding/common/keybindingResolver.zig");

pub const ListSearch = struct {
    active: bool = false,
    query: [128]u8 = undefined,
    query_len: usize = 0,
    /// Visible index selected when the input opened; Escape restores it.
    origin: ?usize = null,
    widget: ?list_service.WorkbenchListWidget = null,
    /// Equivalent of TypeNavigationController's per-list `inMultiChord`
    /// filter state. The first chord prefix suppresses automatic type
    /// navigation; the following key (even if printable) is not treated as
    /// type-navigation input.
    in_chord: bool = false,

    pub fn start(self: *ListSearch, widget: list_service.WorkbenchListWidget, sidebar_shown: bool) bool {
        const navigation = widget.type_navigation orelse return false;
        if (self.active) return false;
        if (!widget.focus.focused or !sidebar_shown) return false;
        self.* = .{
            .active = true,
            .widget = widget,
            .origin = navigation.selected_index(navigation.context),
        };
        return true;
    }

    pub fn stop(self: *ListSearch, restore: bool) bool {
        if (!self.active) return false;
        if (restore) if (self.widget) |widget| if (widget.type_navigation) |navigation| {
            if (self.origin) |index| navigation.select_index(navigation.context, index);
        };
        self.* = .{};
        return true;
    }

    pub const KeyOutcome = enum { unhandled, updated, closed };

    /// Routes one key to the `/` input. Returns `.unhandled` for keys the input
    /// does not own so regular sidebar handling continues.
    pub fn handleKey(self: *ListSearch, event: *const ui.KeyEvent) KeyOutcome {
        if (!self.active) return .unhandled;
        switch (event.key) {
            .escape => {
                _ = self.stop(true);
                return .closed;
            },
            .enter => {
                _ = self.stop(false);
                return .closed;
            },
            .backspace => {
                self.removeCodepoint();
                self.apply();
                return .updated;
            },
            .char => |codepoint| {
                if (event.mods.ctrl or event.mods.alt) return .unhandled;
                self.append(codepoint);
                self.apply();
                return .updated;
            },
            // Terminal printable input arrives as a text run, not one char event.
            .text => |text| {
                if (event.mods.ctrl or event.mods.alt) return .unhandled;
                var index: usize = 0;
                while (index < text.len) {
                    const len = std.unicode.utf8ByteSequenceLength(text[index]) catch break;
                    if (index + len > text.len) break;
                    const codepoint = std.unicode.utf8Decode(text[index..][0..len]) catch break;
                    self.append(codepoint);
                    index += len;
                }
                self.apply();
                return .updated;
            },
            else => return .unhandled,
        }
    }

    fn append(self: *ListSearch, codepoint: u21) void {
        var buffer: [4]u8 = undefined;
        const len = std.unicode.utf8Encode(codepoint, &buffer) catch return;
        if (self.query_len + len > self.query.len) return;
        @memcpy(self.query[self.query_len..][0..len], buffer[0..len]);
        self.query_len += len;
    }

    fn removeCodepoint(self: *ListSearch) void {
        if (self.query_len == 0) return;
        var index = self.query_len - 1;
        while (index > 0 and (self.query[index] & 0xC0) == 0x80) index -= 1;
        self.query_len = index;
    }

    /// Prefix match over the focused list's visible labels, starting at the
    /// current selection and wrapping once.
    fn apply(self: *ListSearch) void {
        const widget = self.widget orelse return;
        const navigation = widget.type_navigation orelse return;
        if (self.query_len == 0) return;
        const count = navigation.count(navigation.context);
        if (count == 0) return;
        const query = self.query[0..self.query_len];
        const start_index = navigation.selected_index(navigation.context) orelse 0;
        for (0..count) |offset| {
            const index = (start_index + offset) % count;
            const label = navigation.label(navigation.context, index) orelse continue;
            if (label.len < query.len) continue;
            if (!std.ascii.eqlIgnoreCase(label[0..query.len], query)) continue;
            navigation.select_index(navigation.context, index);
            return;
        }
    }
};

/// Terminal input overlay for the tree find/widget search. TreeFind owns the
/// pattern, matches, filtering and match navigation; this state mirrors the
/// input query and routes typing, Enter/Shift+Enter and Escape to that owner.
pub const TreeFindInput = struct {
    active: bool = false,
    query: [256]u8 = undefined,
    query_len: usize = 0,
    widget: ?list_service.WorkbenchListWidget = null,

    pub fn start(self: *TreeFindInput, widget: list_service.WorkbenchListWidget) bool {
        if (self.active) return false;
        const tree_find = widget.tree_find orelse return false;
        self.setPattern(tree_find.get_pattern(tree_find.context));
        self.active = true;
        self.widget = widget;
        return true;
    }

    fn setPattern(self: *TreeFindInput, pattern: []const u8) void {
        var len = @min(pattern.len, self.query.len);
        while (len > 0 and len < pattern.len and (pattern[len] & 0xc0) == 0x80) len -= 1;
        @memcpy(self.query[0..len], pattern[0..len]);
        self.query_len = len;
    }

    pub fn stop(self: *TreeFindInput) void {
        self.* = .{};
    }

    pub const KeyOutcome = enum { unhandled, updated, closed };

    pub fn handleKey(self: *TreeFindInput, event: *const ui.KeyEvent) KeyOutcome {
        if (!self.active) return .unhandled;
        const widget = self.widget orelse return .unhandled;
        const tree_find = widget.tree_find orelse return .unhandled;
        switch (event.key) {
            .escape => {
                tree_find.close(tree_find.context);
                return .closed;
            },
            .enter => {
                _ = tree_find.find_next(tree_find.context, event.mods.shift);
                return .updated;
            },
            .backspace => {
                self.removeCodepoint();
                self.apply();
                return .updated;
            },
            .char => |codepoint| {
                if (event.mods.ctrl or event.mods.alt) return .unhandled;
                self.append(codepoint);
                self.apply();
                return .updated;
            },
            .text => |text| {
                if (event.mods.ctrl or event.mods.alt) return .unhandled;
                var index: usize = 0;
                while (index < text.len) {
                    const len = std.unicode.utf8ByteSequenceLength(text[index]) catch break;
                    if (index + len > text.len) break;
                    const codepoint = std.unicode.utf8Decode(text[index..][0..len]) catch break;
                    self.append(codepoint);
                    index += len;
                }
                self.apply();
                return .updated;
            },
            else => return .unhandled,
        }
    }

    fn append(self: *TreeFindInput, codepoint: u21) void {
        var buffer: [4]u8 = undefined;
        const len = std.unicode.utf8Encode(codepoint, &buffer) catch return;
        if (self.query_len + len > self.query.len) return;
        @memcpy(self.query[self.query_len..][0..len], buffer[0..len]);
        self.query_len += len;
    }

    fn removeCodepoint(self: *TreeFindInput) void {
        if (self.query_len == 0) return;
        var index = self.query_len - 1;
        while (index > 0 and (self.query[index] & 0xC0) == 0x80) index -= 1;
        self.query_len = index;
    }

    fn apply(self: *TreeFindInput) void {
        const widget = self.widget orelse return;
        const tree_find = widget.tree_find orelse return;
        tree_find.set_pattern(tree_find.context, self.query[0..self.query_len]) catch {};
    }
};

fn isPrintableCodepoint(codepoint: u21) bool {
    return codepoint > ' ' and codepoint != 0x7f and !(codepoint >= 0x80 and codepoint <= 0x9f);
}

/// Terminal counterpart of the workbench `keyboardNavigationDelegate` /
/// printable-character check. Printable text runs are ordered; modifiers and
/// paste input are not type-ahead input.
pub fn isPrintableInput(event: *const ui.KeyEvent) bool {
    if (event.from_paste or event.mods.ctrl or event.mods.alt) return false;
    switch (event.key) {
        .char => |codepoint| return isPrintableCodepoint(codepoint),
        .text => |text| {
            if (text.len == 0) return false;
            var index: usize = 0;
            while (index < text.len) {
                const len = std.unicode.utf8ByteSequenceLength(text[index]) catch return false;
                if (index + len > text.len) return false;
                const codepoint = std.unicode.utf8Decode(text[index..][0..len]) catch return false;
                if (!isPrintableCodepoint(codepoint)) return false;
                index += len;
            }
            return true;
        },
        else => return false,
    }
}

/// Workbench window adapter for the terminal type-navigation and tree-find
/// inputs. The list owner keeps both input states and their key handling;
/// the adapter supplies key resolution. Focus follows the input element.
pub const Host = struct {
    context: *anyopaque,
    lists: *list_service.ListService,
    window: *ui.Window,
    resolve_key: *const fn (*anyopaque, ui.KeyEvent) ?keybinding_resolver.ResultKind,
    context_keys: *contextkey.ContextKeyService,
};

pub const Controller = struct {
    host: Host,
    list_search: ListSearch = .{},
    tree_find: TreeFindInput = .{},
    find_input_listener: ?@import("../../../base/common/event.zig").SignalSubscription = null,
    title_bar: ?*ui.Node = null,
    prefix_node: ?*ui.Node = null,
    input_node: ?*ui.Node = null,
    status_node: ?*ui.Node = null,
    title_layout: ?TitleLayout = null,
    find_render_listener: ?@import("../../../base/common/event.zig").SignalSubscription = null,
    previous_focus: ?*ui.Node = null,

    pub fn interface(self: *Controller) list_service.IListSearchService {
        return .{ .context = self, .start_fn = struct {
            fn startSearch(context: *anyopaque, widget: list_service.WorkbenchListWidget) !void {
                const controller: *Controller = @ptrCast(@alignCast(context));
                _ = controller.start(widget);
            }
        }.startSearch };
    }

    fn requestFrame(self: *Controller) void {
        self.host.window.requestPresentation();
    }

    pub fn registerListeners(self: *Controller) !void {
        self.find_input_listener = try self.host.lists.on_did_change_find_input.listenSignal(self, onFindInputChanged);
        try self.onFindInputChanged();
    }

    pub fn blur(self: *Controller) void {
        self.list_search.in_chord = false;
        self.stopListSearch(false);
    }

    fn onFindInputChanged(self: *Controller) !void {
        const widget = self.host.lists.lastFocusedList();
        const focused = widget != null and widget.?.focus.focused;
        const open = focused and self.host.lists.treeFindOpen();
        // ListService also fires for focus changes and unregistration.
        // Drop the borrowed navigation callbacks before the list goes away.
        if (self.list_search.widget) |active| {
            if (!focused or open or active.focus != widget.?.focus) self.blur();
        }
        if (self.tree_find.widget) |current| {
            if (open and current.focus == widget.?.focus) {
                const find = widget.?.tree_find orelse return;
                self.tree_find.setPattern(find.get_pattern(find.context));
                self.requestFrame();
                return;
            }
            self.stopTreeFind();
        } else if (!open) return;
        if (open and self.tree_find.start(widget.?)) {
            errdefer self.stopTreeFind();
            self.find_render_listener = try widget.?.tree_find.?.on_did_render_find.listenSignal(self, renderTitle);
        }
        try self.renderTitle();
        if (open) _ = self.focusInput();
        self.requestFrame();
    }

    fn inputElement(self: *const Controller) ?*ui.Node {
        return self.input_node;
    }

    /// Like AbstractTree's FindWidget, focus the input on open and return
    /// focus to the tree on close. Layout alone must not steal overlay focus.
    pub fn focusInput(self: *Controller) bool {
        if (!self.tree_find.active and !self.list_search.active) return false;
        const parent = (self.title_layout orelse return false).parent;
        const input = self.inputElement() orelse return false;
        const doc = input.ownerDocument();
        if (doc.focusedElement()) |current| {
            if (current != input and parent.contains(current) and self.previous_focus == null)
                self.previous_focus = current.retain();
        }
        if (!@import("../../../base/browser/ui/viewBody.zig").ViewBody.focusElement(input)) return false;
        self.publishCaret();
        return true;
    }

    fn publishCaret(self: *Controller) void {
        const input = self.inputElement() orelse return;
        const doc = input.ownerDocument();
        if (doc.focusedElement() != input) return;
        const query = if (self.tree_find.active)
            self.tree_find.query[0..self.tree_find.query_len]
        else
            self.list_search.query[0..self.list_search.query_len];
        doc.setTextCaret(input, .{ .column = ui.text.width(query) });
    }

    fn hideTitle(self: *Controller, restore: bool) void {
        const previous = self.previous_focus;
        self.previous_focus = null;
        defer if (previous) |node| node.release();
        if (self.title_bar) |bar| {
            if (bar.parent != null and bar.style().display != .none) bar.setStyleField(.display, .none) catch {};
        }
        const input = self.inputElement() orelse return;
        const doc = input.ownerDocument();
        doc.clearTextCursor(input);
        if (doc.focusedElement() != input) return;
        if (restore) {
            if (previous) |node| if (node.focus()) return;
        }
        input.blur();
        if (restore) {
            if (self.title_layout) |layout| layout.focus_body(layout.context);
        }
    }

    pub fn deinit(self: *Controller) void {
        if (self.find_input_listener) |listener| listener.dispose();
        self.find_input_listener = null;
        self.stopTreeFind();
        self.detachTitle();
        self.releaseTitleBar();
    }

    fn releaseTitleBar(self: *Controller) void {
        if (self.title_bar) |bar| {
            bar.remove();
            bar.release();
            self.title_bar = null;
        }
        self.prefix_node = null;
        self.input_node = null;
        self.status_node = null;
    }

    fn updateTitleBar(
        self: *Controller,
        parent: *ui.Node,
        bounds: ui.Rect,
        x: usize,
        y: usize,
        width: usize,
        background: ui.Color,
        foreground: ui.Color,
        prefix_text: []const u8,
        query: []const u8,
        status_text: []const u8,
    ) !void {
        const doc = parent.ownerDocument();
        var bar: *ui.Node = undefined;
        var created = false;
        if (self.title_bar) |existing| {
            if (existing.parent == parent) {
                bar = existing;
            } else {
                self.releaseTitleBar();
                bar = try doc.createElement(.div);
                created = true;
            }
        } else {
            bar = try doc.createElement(.div);
            created = true;
        }
        errdefer if (created) bar.remove();
        try bar.setStyle(.{
            .position = .absolute,
            .left = .{ .cells = @floatFromInt(x -| bounds.x.snap()) },
            .top = .{ .cells = @floatFromInt(y -| bounds.y.snap()) },
            .width = .{ .cells = @floatFromInt(width -| 1) },
            .height = .{ .cells = 1 },
            .display = .flex,
            .align_items = .center,
            .padding = .{ .left = 1 },
            .overflow = .hidden,
            .background = background,
        });
        if (created) {
            const prefix_node = try doc.createElement(.div);
            _ = try prefix_node.appendChild(try doc.createText(""));
            const input_node = try doc.createElement(.input);
            _ = try input_node.appendChild(try doc.createText(""));
            const status_node = try doc.createElement(.div);
            _ = try status_node.appendChild(try doc.createText(""));
            _ = try bar.appendChild(prefix_node);
            _ = try bar.appendChild(input_node);
            _ = try bar.appendChild(status_node);
            _ = try parent.appendChild(bar);
            self.title_bar = bar.retain();
            self.prefix_node = prefix_node;
            self.input_node = input_node;
            self.status_node = status_node;
        }
        const prefix_node = self.prefix_node.?;
        try prefix_node.setStyle(.{
            .flex_shrink = 0,
            .white_space = .pre,
            .color = foreground,
        });
        try prefix_node.firstChild().?.setTextContent(prefix_text);

        const input_node = self.input_node.?;
        const caret_width = ui.text.width(query) + 1;
        try input_node.setStyle(.{
            .width = .{ .cells = @floatFromInt(caret_width) },
            .flex_shrink = 0,
            .min_width = .{ .cells = 0 },
            .height = .{ .cells = 1 },
            .white_space = .pre,
            .overflow = .hidden,
            .color = foreground,
        });
        try input_node.firstChild().?.setTextContent(query);

        const status_node = self.status_node.?;
        if (status_text.len > 0) {
            try status_node.setStyle(.{
                .flex_shrink = 1,
                .min_width = .{ .cells = 0 },
                .padding = .{ .left = 1 },
                .white_space = .pre,
                .overflow = .hidden,
                .color = .{ .r = 150, .g = 150, .b = 150 },
            });
            try status_node.firstChild().?.setTextContent(status_text);
        } else {
            try status_node.setStyle(.{ .display = .none });
            try status_node.firstChild().?.setTextContent("");
        }
    }

    fn stopTreeFind(self: *Controller) void {
        if (self.find_render_listener) |listener| listener.dispose();
        self.find_render_listener = null;
        self.tree_find.stop();
    }

    pub const TitleLayout = struct {
        parent: *ui.Node,
        bounds: ui.Rect,
        title: ui.Rect,
        foreground: ui.Color,
        background: ui.Color,
        context: *anyopaque,
        focus_body: *const fn (*anyopaque) void,
    };

    pub fn layoutTitle(self: *Controller, placement: TitleLayout) void {
        self.title_layout = placement;
        self.renderTitle() catch {};
    }

    pub fn detachTitle(self: *Controller) void {
        self.title_layout = null;
        self.hideTitle(false);
    }

    fn renderTitle(self: *Controller) !void {
        const placement = self.title_layout orelse return;
        const parent = placement.parent;
        const bounds = placement.bounds;
        const title = placement.title;
        const foreground = placement.foreground;
        const background = placement.background;
        if (title.floatH() == 0 or title.w.snap() == 0) {
            self.hideTitle(true);
            return;
        }
        const x = title.x.snap();
        const y = title.y.snap();
        const width = title.w.snap();
        if (self.tree_find.active) {
            const widget = self.tree_find.widget orelse {
                self.hideTitle(true);
                return;
            };
            const tree_find = widget.tree_find orelse {
                self.hideTitle(true);
                return;
            };
            const query = self.tree_find.query[0..self.tree_find.query_len];
            var status_buffer: [96]u8 = undefined;
            var status: []const u8 = "";
            if (query.len > 0) {
                const match_count = tree_find.get_match_count(tree_find.context);
                const current = tree_find.get_current_match(tree_find.context);
                const filter = tree_find.get_mode(tree_find.context) == .filter;
                if (match_count == 0) {
                    status = if (filter) "  filter 0" else "  no results";
                } else if (current > 0) {
                    status = std.fmt.bufPrint(&status_buffer, "  {d}/{d}{s}", .{ current, match_count, if (filter) " filter" else "" }) catch "";
                } else {
                    status = std.fmt.bufPrint(&status_buffer, "  {d}{s}", .{ match_count, if (filter) " filter" else "" }) catch "";
                }
            }
            try self.updateTitleBar(parent, bounds, x, y, width, background, foreground, "Find: ", query, status);
            self.publishCaret();
            return;
        }
        if (self.list_search.active) {
            const query = self.list_search.query[0..self.list_search.query_len];
            try self.updateTitleBar(parent, bounds, x, y, width, background, foreground, "/", query, "");
            self.publishCaret();
            return;
        }
        self.hideTitle(true);
    }

    pub fn start(self: *Controller, widget: list_service.WorkbenchListWidget) bool {
        if (!self.list_search.start(widget, self.title_layout != null)) return false;
        self.renderTitle() catch {};
        _ = self.focusInput();
        self.requestFrame();
        return true;
    }

    pub fn typeNavigationMode(self: *const Controller) list_service.TypeNavigationMode {
        const keys = self.host.context_keys;
        return self.host.lists.typeNavigationMode(
            keys.getValue(list_service.list_type_navigation_mode_context_key),
            keys.getValue(list_service.list_automatic_keyboard_navigation_context_key),
        );
    }

    /// TypeNavigationController observes the mounted list's keydown. The
    /// terminal query and tree find share the composite's input scope.
    pub fn onKeyDown(context: ?*anyopaque, event: *ui.KeyEvent) void {
        const self: *Controller = @ptrCast(@alignCast(context.?));
        if (event.default_prevented) return;
        if (!self.handleTreeFindKey(event) and !self.handleListSearchKey(event)) {
            const kind = self.host.resolve_key(self.host.context, event.*) orelse return;
            if (!self.maybeStartAutomaticListSearch(event, kind)) return;
        }
        event.preventDefault();
        event.stopImmediatePropagation();
    }

    /// Upstream `TypeNavigationController` automatically captures printable
    /// keydown input when `typeNavigationMode` is Automatic, unless the key
    /// matches a keybinding/chord or focus is in an input.
    pub fn maybeStartAutomaticListSearch(
        self: *Controller,
        event: *const ui.KeyEvent,
        resolution_kind: keybinding_resolver.ResultKind,
    ) bool {
        if (self.typeNavigationMode() != .automatic) {
            self.list_search.in_chord = false;
            return false;
        }
        const widget = self.host.lists.lastFocusedList() orelse return false;
        if (!widget.focus.focused or widget.type_navigation == null) return false;
        switch (self.host.context_keys.getValue("inputFocus")) {
            .boolean => |focused| if (focused) return false,
            else => {},
        }
        if (event.from_paste) return false;

        // Port of `createKeyboardNavigationEventFilter`: keybindings win over
        // automatic type navigation, and the second key of a chord must not
        // start a type-ahead query.
        if (self.list_search.in_chord) {
            self.list_search.in_chord = false;
            return false;
        }
        switch (resolution_kind) {
            .NoMatchingKb => {},
            .MoreChordsNeeded => {
                self.list_search.in_chord = true;
                return false;
            },
            .KbFound => return false,
        }
        if (!isPrintableInput(event)) return false;
        if (!self.start(widget)) return false;
        _ = self.handleListSearchKey(event);
        return true;
    }

    pub fn listSearchActive(self: *const Controller) bool {
        return self.list_search.active;
    }

    pub fn treeFindInputActive(self: *const Controller) bool {
        return self.tree_find.active;
    }

    pub fn handleTreeFindKey(self: *Controller, event: *const ui.KeyEvent) bool {
        switch (self.tree_find.handleKey(event)) {
            .unhandled => return false,
            .updated => {
                self.requestFrame();
                return true;
            },
            // The tree's close event already released the input.
            .closed => return true,
        }
    }

    pub fn handleListSearchKey(self: *Controller, event: *const ui.KeyEvent) bool {
        switch (self.list_search.handleKey(event)) {
            .unhandled => return false,
            .updated => {
                self.renderTitle() catch {};
                self.requestFrame();
                return true;
            },
            .closed => {
                self.renderTitle() catch {};
                self.requestFrame();
                return true;
            },
        }
    }

    pub fn stopListSearch(self: *Controller, restore: bool) void {
        if (!self.list_search.stop(restore)) return;
        self.renderTitle() catch {};
        self.requestFrame();
    }
};
