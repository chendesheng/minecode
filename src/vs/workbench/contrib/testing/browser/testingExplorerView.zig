// Port of the Test Explorer tree and run/refresh interactions from
// src/vs/workbench/contrib/testing/browser/testingExplorerView.ts.
// The shared ObjectTree supplies selection, collapse, scrolling and pointer
// behavior. Terminal cells replace the browser icon/label widgets.
const std = @import("std");
const ui = @import("ui");
const types = @import("../common/testTypes.zig");
const test_id = @import("../common/testId.zig");
const TestService = @import("../common/testServiceImpl.zig").TestService;
const projection = @import("explorerProjections/treeProjection.zig");
const Pane = @import("../../../browser/parts/views/viewPaneContainer.zig").Pane;
const Row = @import("../../../../base/browser/ui/list/list.zig").Row;
const views = @import("../../../common/views.zig");
const Subscription = @import("../../../../base/common/event.zig").SignalSubscription;
const Window = @import("../../../../base/common/windowDispatch.zig").Queue;
const Allocator = std.mem.Allocator;
const Value = types.Value;
const quick_input = @import("../../../../platform/quickinput/common/quickInput.zig");
const TestProfileService = @import("../common/testProfileService.zig").TestProfileService;
const Profile = TestProfileService.Profile;

pub const Host = struct {
    context: *anyopaque,
    changed: *const fn (*anyopaque) void,
    open_test: *const fn (*anyopaque, Value) anyerror!void,
};

pub const TestingExplorerView = struct {
    pub const ID = "workbench.view.testing";
    allocator: Allocator,
    service: *TestService,
    window: *Window,
    host: Host,
    tree: *projection.Tree,
    projection: projection.TreeProjection,
    collection_listener: ?Subscription = null,
    result_listener: ?Subscription = null,
    profile_listener: ?Subscription = null,
    quick_input_service: ?quick_input.IQuickInputService = null,
    profile_picker: ?*ProfilePicker = null,
    show_output: ?struct { context: *anyopaque, run: *const fn (*anyopaque) anyerror!void } = null,

    pub fn create(a: Allocator, service: *TestService, window: *Window, host: Host) !*TestingExplorerView {
        const self = try a.create(TestingExplorerView);
        errdefer a.destroy(self);
        self.* = .{ .allocator = a, .service = service, .window = window, .host = host, .tree = undefined, .projection = .{ .allocator = a } };
        self.tree = try projection.Tree.init(a, ID, .{ .context = self, .render = renderRow }, false, .{});
        errdefer {
            self.tree.deinit();
            self.projection.deinit();
        }
        self.tree.view.setActivateHandler(self, activate);
        self.collection_listener = try service.collection.on_did_change.listenSignal(self, collectionChanged);
        errdefer self.collection_listener.?.dispose();
        self.result_listener = try service.results.on_did_change.listenSignal(self, resultsChanged);
        errdefer self.result_listener.?.dispose();
        self.profile_listener = try service.profiles.on_did_change.listenSignal(self, resultsChanged);
        errdefer self.profile_listener.?.dispose();
        try self.projection.apply(self.tree, &service.collection);
        return self;
    }

    pub fn deinit(self: *TestingExplorerView) void {
        if (self.profile_picker) |picker| picker.owner = null;
        if (self.profile_listener) |listener| listener.dispose();
        if (self.collection_listener) |listener| listener.dispose();
        if (self.result_listener) |listener| listener.dispose();
        self.tree.deinit();
        self.projection.deinit();
        self.allocator.destroy(self);
    }

    fn collectionChanged(self: *TestingExplorerView) !void {
        try self.projection.apply(self.tree, &self.service.collection);
        self.host.changed(self.host.context);
    }

    fn resultsChanged(self: *TestingExplorerView) !void {
        self.host.changed(self.host.context);
    }

    pub fn pane(self: *TestingExplorerView) Pane {
        return .{
            .id = ID,
            .title = "Test Explorer",
            .context = self,
            .render_body = renderBody,
            .handle_key = handleKey,
            .handle_mouse = handleMouse,
            .set_focused = setFocused,
            .set_body_visible = setBodyVisible,
            .title_actions = titleActions,
            .run_title_action = runTitleAction,
        };
    }

    fn setFocused(context: *anyopaque, focused: bool) void {
        const self: *TestingExplorerView = @ptrCast(@alignCast(context));
        self.tree.setFocus(focused);
    }

    fn setBodyVisible(context: *anyopaque, visible: bool) void {
        if (!visible) return;
        const self: *TestingExplorerView = @ptrCast(@alignCast(context));
        for (self.service.collection.items.keys()) |id| {
            if (test_id.parent(id) != null) continue;
            const item = self.service.collection.getItem(id) orelse continue;
            if (item.expand == .expandable) self.service.expand(id, 0) catch {};
        }
    }

    fn renderBody(context: *anyopaque, grid: *ui.CellGrid, rect: ui.Rect, _: bool) !void {
        const self: *TestingExplorerView = @ptrCast(@alignCast(context));
        self.tree.render(grid, rect);
    }

    fn maybeExpand(self: *TestingExplorerView, previous: ?*projection.Element, was_collapsed: bool) void {
        const element = previous orelse return;
        if (!was_collapsed or self.tree.isCollapsed(element)) return;
        const item = self.service.collection.getItem(element.id) orelse return;
        if (item.expand == .expandable) self.service.expand(element.id, 0) catch {};
    }

    fn handleKey(context: *anyopaque, event: *ui.KeyEvent) !bool {
        const self: *TestingExplorerView = @ptrCast(@alignCast(context));
        if (event.key == .char and event.key.char == ' ') {
            if (self.tree.view.selectedElement()) |element| try self.startRun(.selected, element.id);
            return true;
        }
        const previous = self.tree.view.selectedElement();
        const was_collapsed = if (previous) |element| self.tree.isCollapsed(element) else false;
        const consumed = self.tree.handleKey(event);
        self.maybeExpand(previous, was_collapsed);
        return consumed;
    }

    fn handleMouse(context: *anyopaque, event: *const ui.MouseEvent, _: ui.Rect) !bool {
        const self: *TestingExplorerView = @ptrCast(@alignCast(context));
        const previous = self.tree.view.selectedElement();
        const was_collapsed = if (previous) |element| self.tree.isCollapsed(element) else false;
        const consumed = self.tree.handleMouse(event);
        self.maybeExpand(previous, was_collapsed);
        return consumed;
    }

    fn activate(context: ?*anyopaque, element: *projection.Element) void {
        const self: *TestingExplorerView = @ptrCast(@alignCast(context orelse return));
        const item = self.service.collection.getItem(element.id) orelse return;
        if (types.field(item.item(), "uri") != .null) {
            self.host.open_test(self.host.context, item.item()) catch {};
        } else if (self.tree.isCollapsed(element)) {
            _ = self.tree.setCollapsed(element, false, false) catch false;
            self.maybeExpand(element, true);
        }
    }

    fn titleActions(context: *anyopaque) []const views.TitleAction {
        const self: *TestingExplorerView = @ptrCast(@alignCast(context));
        if (self.service.refreshing_count > 0) return &.{
            .{ .id = "testing.runAll", .label = "Run All Tests", .glyph = '▶' },
            .{ .id = "testing.cancelTestRefresh", .label = "Cancel Test Refresh", .glyph = '■' },
            .{ .id = "testing.cancelRun", .label = "Cancel Test Run", .glyph = '■' },
            .{ .id = "testing.showMostRecentOutput", .label = "Show Output", .glyph = 0xea85 },
            .{ .id = "testing.collapseAll", .label = "Collapse All", .glyph = 0xeac5 },
        };
        for (self.service.profiles.profiles.items) |profile| {
            if (profile.group == .run and !profile.is_default) return &.{
                .{ .id = "testing.runAll", .label = "Run All Tests", .glyph = '▶' },
                .{ .id = "testing.runUsing", .label = "Execute Using Profile...", .glyph = 0xeae8 },
                .{ .id = "testing.refreshTests", .label = "Refresh Tests", .glyph = '↻' },
                .{ .id = "testing.cancelRun", .label = "Cancel Test Run", .glyph = '■' },
                .{ .id = "testing.showMostRecentOutput", .label = "Show Output", .glyph = 0xea85 },
                .{ .id = "testing.collapseAll", .label = "Collapse All", .glyph = 0xeac5 },
            };
        }
        return &.{
            .{ .id = "testing.runAll", .label = "Run All Tests", .glyph = '▶' },
            .{ .id = "testing.refreshTests", .label = "Refresh Tests", .glyph = '↻' },
            .{ .id = "testing.cancelRun", .label = "Cancel Test Run", .glyph = '■' },
            .{ .id = "testing.showMostRecentOutput", .label = "Show Output", .glyph = 0xea85 },
            .{ .id = "testing.collapseAll", .label = "Collapse All", .glyph = 0xeac5 },
        };
    }

    fn runTitleAction(context: *anyopaque, id: []const u8) void {
        const self: *TestingExplorerView = @ptrCast(@alignCast(context));
        self.runAction(id) catch |err| std.log.scoped(.testing).warn("Testing action failed: {s}", .{@errorName(err)});
    }

    pub fn runAction(self: *TestingExplorerView, id: []const u8) !void {
        if (std.mem.eql(u8, id, "testing.showMostRecentOutput")) {
            if (self.show_output) |callback| try callback.run(callback.context);
            return;
        }
        if (std.mem.eql(u8, id, "testing.runUsing")) return self.chooseProfile();
        if (std.mem.eql(u8, id, "testing.runAll")) return self.startRun(.all, null);
        if (std.mem.eql(u8, id, "testing.runSelected") or std.mem.eql(u8, id, "testing.run")) {
            if (self.tree.view.selectedElement()) |element| try self.startRun(.selected, element.id);
            return;
        }
        if (std.mem.eql(u8, id, "testing.reRunFailedFromLastRun") or std.mem.eql(u8, id, "testing.reRunFailTests")) return self.startRun(.failed, null);
        if (std.mem.eql(u8, id, "testing.refreshTests")) {
            for (self.service.controllers.values()) |controller| {
                if (controller.capabilities & 2 != 0) try self.service.refresh(self.window, controller.id);
            }
        } else if (std.mem.eql(u8, id, "testing.cancelTestRefresh")) {
            self.service.cancelRefreshTests();
        } else if (std.mem.eql(u8, id, "testing.cancelRun")) {
            for (self.service.results.runs.values()) |run| if (run.completed_at == null) try self.service.cancel(run.id);
        } else if (std.mem.eql(u8, id, "testing.collapseAll")) {
            for (self.service.collection.items.keys()) |test_key| {
                if (test_id.parent(test_key) != null) continue;
                if (self.projection.nodes.get(test_key)) |element| _ = try self.tree.setCollapsed(element, true, true);
            }
        }
        self.host.changed(self.host.context);
    }

    const ProfilePicker = struct {
        owner: ?*TestingExplorerView,
        allocator: Allocator,
        arena: std.heap.ArenaAllocator,
        test_id_value: []const u8,

        fn dispose(self: *ProfilePicker) void {
            self.arena.deinit();
            self.allocator.destroy(self);
        }

        fn selected(context: *anyopaque, item: ?*const quick_input.Item) !void {
            const self: *ProfilePicker = @ptrCast(@alignCast(context));
            defer self.dispose();
            const owner = self.owner orelse return;
            owner.profile_picker = null;
            const choice = item orelse return;
            const profile_id = try std.fmt.parseInt(i64, choice.id, 10);
            const profile = owner.service.profiles.get(test_id.root(self.test_id_value), profile_id) orelse return;
            if (!owner.canUseProfile(profile, self.test_id_value)) return;
            var arena = std.heap.ArenaAllocator.init(owner.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            var ids = std.json.Array.init(a);
            try ids.append(.{ .string = self.test_id_value });
            var targets = std.json.Array.init(a);
            try appendTarget(a, &targets, profile, ids);
            try owner.scheduleTargets(a, profile.group, targets);
        }
    };

    fn canUseProfile(self: *TestingExplorerView, profile: *const Profile, id: []const u8) bool {
        if (profile.group != .run) return false;
        const item = self.service.collection.getItem(id) orelse return false;
        return TestProfileService.canUseProfileWithTest(profile, id, item.item());
    }

    // Port of RunUsingProfileAction / vscode.pickTestProfile. Non-debug
    // run profiles are exposed through the native Testing title action.
    fn chooseProfile(self: *TestingExplorerView) !void {
        const input = self.quick_input_service orelse return;
        if (self.profile_picker != null) return;
        const element = self.tree.view.selectedElement() orelse return;
        const session = try self.allocator.create(ProfilePicker);
        session.* = .{ .owner = self, .allocator = self.allocator, .arena = .init(self.allocator), .test_id_value = undefined };
        var adopted = false;
        defer if (!adopted) session.dispose();
        const a = session.arena.allocator();
        session.test_id_value = try a.dupe(u8, element.id);
        var items: std.ArrayList(quick_input.QuickPickItem) = .empty;
        for (self.service.profiles.profiles.items) |*profile| {
            if (!self.canUseProfile(profile, element.id)) continue;
            try items.append(a, .{ .item = .{ .id = try std.fmt.allocPrint(a, "{d}", .{profile.id}), .label = try a.dupe(u8, profile.label) } });
        }
        if (items.items.len == 0) return;
        self.profile_picker = session;
        errdefer self.profile_picker = null;
        try input.pick(items.items, .{ .placeholder = "Select a test profile" }, ProfilePicker.selected, session);
        adopted = true;
    }

    fn appendTarget(a: Allocator, targets: *std.json.Array, profile: *const Profile, ids: std.json.Array) !void {
        var target: std.json.ObjectMap = .empty;
        try target.put(a, "controllerId", .{ .string = try a.dupe(u8, profile.controller_id) });
        try target.put(a, "profileId", .{ .integer = profile.id });
        try target.put(a, "testIds", .{ .array = ids });
        try targets.append(.{ .object = target });
    }

    fn scheduleTargets(self: *TestingExplorerView, a: Allocator, group: types.TestRunProfileBitset, targets: std.json.Array) !void {
        if (targets.items.len == 0) return;
        var value: std.json.ObjectMap = .empty;
        try value.put(a, "group", .{ .integer = @backingInt(group) });
        try value.put(a, "targets", .{ .array = targets });
        try value.put(a, "exclude", .{ .array = std.json.Array.init(a) });
        try self.service.scheduleRun(self.window, .{ .object = value });
    }

    const RunKind = enum { all, selected, failed };
    fn startRun(self: *TestingExplorerView, kind: RunKind, selected: ?[]const u8) !void {
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var targets = std.json.Array.init(a);
        for (self.service.controllers.keys()) |controller| {
            const profile = self.service.profiles.defaultFor(controller, .run) orelse continue;
            var ids = std.json.Array.init(a);
            switch (kind) {
                .all => try ids.append(.{ .string = try a.dupe(u8, controller) }),
                .selected => {
                    const selected_id = selected orelse continue;
                    if (!std.mem.eql(u8, controller, test_id.root(selected_id))) continue;
                    try ids.append(.{ .string = try a.dupe(u8, selected_id) });
                },
                .failed => {
                    const runs = self.service.results.runs.values();
                    if (runs.len == 0) continue;
                    const last = runs[runs.len - 1];
                    for (last.items.values()) |item| {
                        if (item.own != .failed and item.own != .errored) continue;
                        if (!std.mem.eql(u8, test_id.root(item.id), controller)) continue;
                        if (!self.service.collection.items.contains(item.id)) continue;
                        try ids.append(.{ .string = try a.dupe(u8, item.id) });
                    }
                },
            }
            if (ids.items.len == 0) continue;
            try appendTarget(a, &targets, profile, ids);
        }
        try self.scheduleTargets(a, .run, targets);
    }

    fn renderRow(context: *anyopaque, row: *const Row, node: *const projection.Tree.Model.Node) void {
        const self: *TestingExplorerView = @ptrCast(@alignCast(context));
        const element = node.element orelse return;
        const item = self.service.collection.getItem(element.id) orelse return;
        const bg: ui.Color = if (row.selected) if (row.focused_selection) .{ .r = 4, .g = 57, .b = 94 } else .{ .r = 55, .g = 55, .b = 61 } else if (row.hovered) .{ .r = 42, .g = 45, .b = 46 } else .{ .r = 30, .g = 30, .b = 33 };
        const style: ui.cell.PaintStyle = .{ .fg = ui.cell.packColor(.{ .r = 204, .g = 204, .b = 204 }), .bg = ui.cell.packColor(bg) };
        row.grid.fillRect(@floatFromInt(row.x), @floatFromInt(row.y), @floatFromInt(row.width), 1, style);
        const right = row.x + row.width;
        var x = @min(right, row.x + 1);
        for (0..node.depth -| 1) |_| {
            if (x >= right) break;
            if (row.render_indent_guides) row.grid.putCodepoint(x, row.y, '│', 1, style);
            x = @min(right, x + 2);
        }
        if (x >= right) return;
        if (node.collapsible) row.grid.putCodepoint(x, row.y, if (node.collapsed) '▸' else '▾', 1, style);
        x += 2;
        if (x >= right) return;
        const state = self.service.results.stateById(element.id);
        const glyph: u21 = switch (state) {
            .passed => '✓',
            .failed, .errored => '×',
            .running => '▶',
            .queued => '◷',
            .skipped => '−',
            .unset => '○',
        };
        const color: ui.Color = switch (state) {
            .passed => .{ .r = 89, .g = 196, .b = 102 },
            .failed, .errored => .{ .r = 242, .g = 109, .b = 109 },
            else => .{ .r = 170, .g = 170, .b = 170 },
        };
        row.grid.putCodepoint(x, row.y, glyph, 1, .{ .fg = ui.cell.packColor(color), .bg = style.bg });
        x += 2;
        if (x < right) drawText(row.grid, x, row.y, right - x, item.label, style);
    }
};

fn drawText(grid: *ui.CellGrid, x: usize, y: usize, width: usize, text: []const u8, style: ui.cell.PaintStyle) void {
    var column: usize = 0;
    var offset: usize = 0;
    while (offset < text.len and column < width) {
        const length = std.unicode.utf8ByteSequenceLength(text[offset]) catch 1;
        if (offset + length > text.len) break;
        const codepoint = std.unicode.utf8Decode(text[offset..][0..length]) catch '?';
        const cp = if (codepoint == '\n' or codepoint == '\r' or codepoint == '\t') ' ' else codepoint;
        const size = ui.dom.defaultMeasureWidth(cp);
        if (column + size > width) break;
        grid.putCodepoint(x + column, y, cp, size, style);
        column += size;
        offset += length;
    }
}
