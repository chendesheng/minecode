// Adapted quick-access cases from
// `src/vs/workbench/test/browser/quickAccess.test.ts` for the terminal
// controller: provider registry, prefix switching, value refresh, no-results
// and accept/hide.

const std = @import("std");
const cancellation = @import("../../../base/common/cancellation.zig");
const quick_input = @import("../../../platform/quickinput/common/quickInput.zig");
const quick_access = @import("../../../platform/quickinput/common/quickAccess.zig");
const controller_mod = @import("../../../platform/quickinput/browser/quickAccess.zig");
const QuickPick = @import("../../../platform/quickinput/browser/quickInput.zig").QuickPick;
const picker_mod = @import("../../../platform/quickinput/browser/pickerQuickAccess.zig");

const TestProvider = struct {
    picks: []const quick_input.QuickPickItem = &.{},
    provides: usize = 0,
    refreshes: usize = 0,
    accepts: usize = 0,

    prefix: []const u8 = "",
    fn descriptor(self: *TestProvider, prefix: []const u8) quick_access.ProviderDescriptor {
        self.prefix = prefix;
        return .{ .context = self, .prefix = prefix, .ctor = create };
    }

    fn create(context: *anyopaque, _: std.mem.Allocator) !quick_access.Provider {
        const self: *TestProvider = @ptrCast(@alignCast(context));
        const prefix = self.prefix;
        return .{
            .context = self,
            .prefix = prefix,
            .provide = provideFn,
            .refresh = refreshFn,
            .accept = acceptFn,
        };
    }

    fn provideFn(context: *anyopaque, picker: *QuickPick, _: cancellation.CancellationToken) anyerror!void {
        const self: *TestProvider = @ptrCast(@alignCast(context));
        self.provides += 1;
        try picker.setItems(self.picks);
    }

    fn refreshFn(context: *anyopaque, picker: *QuickPick) anyerror!void {
        const self: *TestProvider = @ptrCast(@alignCast(context));
        self.refreshes += 1;
        try picker.setItems(self.picks);
    }

    fn acceptFn(context: *anyopaque, _: *QuickPick) anyerror!void {
        const self: *TestProvider = @ptrCast(@alignCast(context));
        self.accepts += 1;
    }
};

const TestPresenter = struct {
    shows: usize = 0,
    hides: usize = 0,

    fn presenter(self: *TestPresenter) controller_mod.Presenter {
        return .{
            .context = self,
            .show = showFn,
            .hide = hideFn,
        };
    }

    fn showFn(context: *anyopaque, _: *QuickPick) anyerror!void {
        const self: *TestPresenter = @ptrCast(@alignCast(context));
        self.shows += 1;
    }

    fn hideFn(context: *anyopaque) void {
        const self: *TestPresenter = @ptrCast(@alignCast(context));
        self.hides += 1;
    }
};

test "quickAccess: registry prefers the longest prefix and falls back to default" {
    var registry = quick_access.Registry.init(std.testing.allocator);
    defer registry.deinit();

    var default = TestProvider{};
    var short = TestProvider{};
    var long = TestProvider{};
    _ = try registry.registerQuickAccessProvider(default.descriptor(""));
    _ = try registry.registerQuickAccessProvider(short.descriptor("ext"));
    _ = try registry.registerQuickAccessProvider(long.descriptor("ext install"));

    try std.testing.expectEqualStrings("", registry.getQuickAccessProvider("anything").?.prefix);
    try std.testing.expectEqualStrings("ext", registry.getQuickAccessProvider("ext foo").?.prefix);
    try std.testing.expectEqualStrings("ext install", registry.getQuickAccessProvider("ext install foo").?.prefix);
}

test "quickAccess: controller switches providers on the typed prefix" {
    var registry = quick_access.Registry.init(std.testing.allocator);
    defer registry.deinit();

    const file_items = [_]quick_input.QuickPickItem{
        .{ .item = .{ .id = "file", .label = "file.txt" } },
    };
    const command_items = [_]quick_input.QuickPickItem{
        .{ .item = .{ .id = "save", .label = "Save" } },
    };
    var files = TestProvider{ .picks = &file_items };
    var commands = TestProvider{ .picks = &command_items };
    _ = try registry.registerQuickAccessProvider(files.descriptor(""));
    _ = try registry.registerQuickAccessProvider(commands.descriptor(">"));

    var presenter = TestPresenter{};
    const controller = try controller_mod.QuickAccessController.init(
        std.testing.allocator,
        std.testing.io,
        &registry,
        presenter.presenter(),
    );
    defer controller.deinit();

    try controller.show("", .{});
    try std.testing.expectEqualStrings("file.txt", controller.picker.activeItem().?.label);
    try std.testing.expectEqual(@as(usize, 1), files.provides);

    try controller.picker.setValue(">");
    try std.testing.expectEqualStrings(">", controller.active_prefix);
    try std.testing.expectEqualStrings("Save", controller.picker.activeItem().?.label);

    try controller.picker.setValue(">sa");
    try std.testing.expectEqual(@as(usize, 1), commands.refreshes);

    controller.picker.accept();
    try std.testing.expectEqual(@as(usize, 1), commands.accepts);

    controller.hide();
    try std.testing.expect(!controller.isVisible());
    try std.testing.expectEqual(@as(usize, 1), presenter.hides);
}

test "quickAccess: picker provider adds the no-results pick and preserves the active item" {
    const State = struct {
        filter: []const u8 = "",
        items: [2]quick_input.QuickPickItem = .{
            .{ .item = .{ .id = "a", .label = "Alpha" } },
            .{ .item = .{ .id = "b", .label = "Beta" } },
        },
        empty: [0]quick_input.QuickPickItem = .{},
        fn getPicks(context: *anyopaque, filter: []const u8, _: std.mem.Allocator) anyerror!?[]quick_input.QuickPickItem {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.filter = filter;
            if (std.mem.eql(u8, filter, "none")) return self.empty[0..];
            return self.items[0..];
        }
    };
    var state = State{};
    var picker = try QuickPick.init(std.testing.allocator, std.testing.io);
    defer picker.deinit();

    var source = try cancellation.CancellationTokenSource.init(std.testing.allocator);
    defer source.deinit();
    const token = try source.token();

    const options = picker_mod.PickerOptions{
        .prefix = "",
        .no_results_pick = .{ .item = .{ .label = "No matching results" } },
    };
    const impl = picker_mod.PickerImpl{ .context = &state, .get_picks = State.getPicks };

    picker.show();
    try picker_mod.provide(impl, options, &picker, token);
    try std.testing.expectEqualStrings("a", picker.activeItem().?.id);
    picker.focusNext();
    try std.testing.expectEqualStrings("b", picker.activeItem().?.id);

    try picker.setValue("none");
    try picker_mod.refresh(impl, options, &picker);
    try std.testing.expectEqualStrings("none", state.filter);
    try std.testing.expectEqualStrings("No matching results", picker.activeItem().?.label);
}

const RegisteredFind = @import("../../../editor/contrib/find/browser/findController.zig").FindController;
const Io = std.Io;
const ui = @import("ui");
const PROBLEMS_CONTAINER_ID = @import("../../contrib/markers/common/markers.zig").Markers.MARKERS_CONTAINER_ID;
const time_compat = @import("../../../base/common/timeCompat.zig");
const seedFile = window_fixture.seedFile;
const window_fixture = @import("workbenchTestServices.zig");

pub fn MountedTests(comptime Desktop: type, comptime createView: anytype, comptime native: type) type {
    const TestWindow = window_fixture.TestWindow(Desktop.TerminalWorkbench, createView);
    const renderFrame = Desktop.renderFrame;
    const cursorCell = Desktop.cursorCell;
    const Workbench = Desktop.TerminalWorkbench;
    const frameText = native.frameText;
    const pumpSidebarForTests = native.pumpSidebarForTests;
    return struct {
        fn findQuickPart(node: *ui.Node, part: []const u8, index_value: ?usize) ?*ui.Node {
            if (node.getAttribute("data-part")) |value| {
                if (std.mem.eql(u8, value, part)) {
                    if (index_value) |wanted| {
                        const raw = node.getAttribute("data-action-index") orelse node.getAttribute("data-button-index");
                        if (raw) |text| {
                            if ((std.fmt.parseInt(usize, text, 10) catch return null) == wanted) return node;
                        }
                    } else return node;
                }
            }
            var child = node.firstChild();
            while (child) |current| : (child = current.nextSibling()) {
                if (findQuickPart(current, part, index_value)) |found| return found;
            }
            return null;
        }

        fn clickQuickPart(workbench: *Workbench, out: *std.Io.Writer.Allocating, quick: anytype, part: []const u8, index_value: ?usize) !ui.MouseEvent {
            try renderFrame(workbench, &out.writer);
            out.clearRetainingCapacity();
            const root = quick.widget.controller.container.?;
            const node = findQuickPart(root, part, index_value) orelse return error.MissingQuickPart;
            const rect = node.boundingRect();
            // Mouse coordinates are cells: a one-cell-high box's top row is its cell,
            // and a 3-cell action's middle cell is x + 1.
            return .{
                .kind = .down,
                .button = .left,
                .x = ui.cell.snap(rect.floatX() + (rect.floatW() - 1) / 2),
                .y = rect.y.snap(),
            };
        }

        test "Workbench: command labels honor overrides before the first key and after invalidation" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const path = try seedFile(allocator, io, &tmp, "keybindings.json",
                \\[{"key":"ctrl+alt+b","command":"workbench.action.splitEditor"}]
            );
            defer allocator.free(path);
            const window = try TestWindow.init(allocator, io, &.{}, 90, 24);
            defer window.deinit();
            const wb = window.workbench;
            try wb.setKeybindingsPaths(&.{path});
            const labels = wb.keybinding_labels;
            const command = "workbench.action.splitEditor";
            try std.testing.expectEqualStrings("Ctrl+Alt+B", labels.lookup(labels.context, command) orelse "");
            try wb.window_keybindings.updateResolver();
            try std.testing.expect(wb.window_keybindings.current == null);
            try std.testing.expectEqualStrings("Ctrl+Alt+B", labels.lookup(labels.context, command) orelse "");
            const menu = wb.menu_service.keybindings.?;
            try std.testing.expectEqualStrings("Ctrl+Alt+B", menu.lookup(menu.context, command) orelse "");
            try std.testing.expect(labels.lookup(labels.context, "missing.command") == null);
        }

        test "Workbench: quick access row buttons open to the side, configure shortcuts and remove history" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const file = try seedFile(allocator, io, &tmp, "CPU.hs", "");
            defer allocator.free(file);
            const bindings = try seedFile(allocator, io, &tmp, "keybindings.json",
                \\[{"key":"ctrl+alt+b","command":"workbench.action.splitEditor"}]
            );
            defer allocator.free(bindings);
            const workbench_window = try TestWindow.init(allocator, io, &.{}, 90, 24);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();
            try workbench.setKeybindingsPaths(&.{bindings});
            try workbench.openPath(file);
            const quick = workbench.quick_access;
            var out: std.Io.Writer.Allocating = .init(allocator);
            defer out.deinit();
            try quick.showFilePicker();
            var open_click = try clickQuickPart(workbench, &out, quick, "action", 0);
            workbench.ui_window.document().dispatchMouse(workbench.ui_window.document().root.?, &open_click);
            try std.testing.expect(open_click.default_prevented);
            try std.testing.expect(!quick.isOpen());
            try std.testing.expectEqual(@as(usize, 2), workbench.groupCount());
            try std.testing.expectEqualStrings("CPU.hs", workbench.activeTab().?.input.getName());

            try quick.showFilePicker();
            var remove_click = try clickQuickPart(workbench, &out, quick, "action", 1);
            workbench.ui_window.document().dispatchMouse(workbench.ui_window.document().root.?, &remove_click);
            try std.testing.expect(remove_click.default_prevented);
            try std.testing.expect(quick.isOpen());
            try std.testing.expectEqual(@as(usize, 0), workbench.history.getHistory().len);
            try std.testing.expectEqual(@as(usize, 0), quick.controller.pickerRef().rows.items.len);

            const command = "workbench.action.splitEditor";
            try (try quick.commandsProvider()).base.history.push(command);
            try quick.showCommandPicker();
            const picker = quick.controller.pickerRef();
            try picker.setValue(">" ++ command);
            var configure_click = try clickQuickPart(workbench, &out, quick, "action", 1);
            try renderFrame(workbench, &out.writer);
            const first_key = findQuickPart(quick.widget.controller.container.?, "keycap", null) orelse return error.MissingQuickPart;
            const key_text = try first_key.textContentAlloc(allocator);
            defer allocator.free(key_text);
            const mac = @import("../../../base/common/platform.zig").OS == .Macintosh;
            try std.testing.expectEqualStrings(if (mac) "⌃" else "Ctrl", key_text);
            const shortcut = try first_key.parent.?.textContentAlloc(allocator);
            defer allocator.free(shortcut);
            try std.testing.expectEqualStrings(if (mac) "⌃⌥B" else "Ctrl+Alt+B", shortcut);
            workbench.ui_window.document().dispatchMouse(workbench.ui_window.document().root.?, &configure_click);
            try std.testing.expect(configure_click.default_prevented);
            try std.testing.expect(quick.isOpen());
            try std.testing.expectEqual(@as(?usize, null), (try quick.commandsProvider()).base.history.rank(command));
            try renderFrame(workbench, &out.writer);
            var tab_key = ui.KeyEvent{ .key = .tab };
            var enter = ui.KeyEvent{ .key = .enter };
            workbench.ui_window.document().dispatchEvent(&tab_key);
            try std.testing.expect(tab_key.default_prevented);
            workbench.ui_window.document().dispatchEvent(&enter);
            try std.testing.expect(enter.default_prevented);
            try std.testing.expect(!quick.isOpen());
            try std.testing.expectEqualStrings("keybindings.json", workbench.activeTab().?.input.getName());
            try std.testing.expectEqualStrings(command, workbench.activeTab().?.editor.getContribution(RegisteredFind).?.state.search_string);
        }

        test "Workbench: quick open dismisses suggestions on blur and returns text focus" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const path = try seedFile(allocator, io, &tmp, "words.txt", "alpha\nal");
            defer allocator.free(path);
            const window = try TestWindow.init(allocator, io, &.{path}, 90, 24);
            defer window.deinit();
            const wb = window.workbench;
            const tab = wb.activeTab().?;
            try tab.ensureControllers();
            wb.focusEditor();
            var out: std.Io.Writer.Allocating = .init(allocator);
            defer out.deinit();
            try renderFrame(wb, &out.writer);
            const SuggestController = @import("../../../editor/contrib/suggest/browser/suggestController.zig").SuggestController;
            const suggest = tab.editor.getContribution(SuggestController).?;
            try tab.editor.setCursorPosition(@import("../../../editor/common/core/position.zig").Position.init(2, 3));
            try suggest.triggerSuggest(0);
            try std.testing.expect(suggest.isOpen());
            try std.testing.expect(tab.editor.hasTextFocus());

            const doc = wb.ui_window.document();
            _ = try wb.window_keybindings.get();
            var open = ui.KeyEvent{ .key = .{ .char = 'p' }, .mods = .{ .ctrl = true } };
            doc.dispatchEvent(&open);
            try std.testing.expect(wb.isQuickAccessOpen());
            try std.testing.expect(!tab.editor.hasTextFocus());
            try std.testing.expect(!suggest.isOpen());
            try std.testing.expect(!suggest.model.hasPendingTrigger());

            var escape = ui.KeyEvent{ .key = .escape };
            doc.dispatchEvent(&escape);
            try std.testing.expect(!wb.isQuickAccessOpen());
            try std.testing.expect(tab.editor.hasTextFocus());
            try std.testing.expect(!suggest.isOpen());
        }

        test "Workbench: quick open renders and an outside click only closes it" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();

            var file = try tmp.dir.createFile(io, "outside.txt", .{});
            try file.writeStreamingAll(io, "outside");
            file.close(io);

            const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
            defer allocator.free(root);

            const workbench_window = try TestWindow.init(allocator, io, &.{}, 60, 10);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();
            try workbench.setWorkspaceFolders(&.{root});

            var ctrl_p = ui.KeyEvent{ .key = .{ .char = 'p' }, .mods = .{ .ctrl = true } };
            _ = try workbench.window_keybindings.get();
            workbench.ui_window.document().dispatchEvent(&ctrl_p);
            try std.testing.expect(ctrl_p.default_prevented);

            var out: std.Io.Writer.Allocating = .init(allocator);
            defer out.deinit();
            try renderFrame(workbench, &out.writer);
            const frame = try frameText(allocator, workbench.ui_window.grid());
            defer allocator.free(frame);
            try std.testing.expect(std.mem.indexOf(u8, frame, "Search files") != null);
            const caret = cursorCell(workbench) orelse return error.MissingInputCursor;
            const grid = workbench.ui_window.grid();
            try std.testing.expectEqual(@as(u32, 'S'), grid.cluster[grid.index(caret.col, caret.row)]);

            var click = ui.MouseEvent{ .kind = .down, .x = 0, .y = 9 };
            workbench.ui_window.document().dispatchMouse(workbench.ui_window.document().root.?, &click);
            try std.testing.expect(click.default_prevented);
            try std.testing.expect(!workbench.isQuickAccessOpen());
            try std.testing.expectEqual(@as(usize, 0), workbench.tabCount());
        }

        test "Quick Input falls back to the primary component when the invoking element disappears" {
            const window = try TestWindow.init(std.testing.allocator, std.testing.io, &.{}, 80, 24);
            defer window.deinit();
            const wb = window.workbench;
            try std.testing.expect(try wb.openPanelContainer(PROBLEMS_CONTAINER_ID));
            const doc = wb.ui_window.document();
            const parent = wb.layout_api.base.activeContainer() orelse return error.MissingContainer;
            for ([_]bool{ false, true }) |maximized| {
                if (maximized) try wb.layout.toggleMaximizedPanel();
                wb.focusStatusBar();
                const invoking = try parent.appendChild(try doc.createElement(.div));
                invoking.setFocusable(true);
                try std.testing.expect(invoking.focus());
                try wb.quick_access.showCommandPicker();
                invoking.remove();
                var escape = ui.KeyEvent{ .key = .escape };
                try std.testing.expect(ui.event.dispatchEventInFocusScope(doc, &escape, null));
                try std.testing.expect(!wb.quick_access.isOpen());
                try std.testing.expect(wb.layout_api.hasFocus(if (maximized) .panel else .editor));
            }
        }

        test "Workbench: quick pick input is painted with the side bar hidden" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();

            var file = try tmp.dir.createFile(io, "first.txt", .{});
            try file.writeStreamingAll(io, "first");
            file.close(io);
            file = try tmp.dir.createFile(io, "second.txt", .{});
            try file.writeStreamingAll(io, "second");
            file.close(io);
            const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
            defer allocator.free(root);

            const workbench_window = try TestWindow.init(allocator, io, &.{}, 70, 14);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();
            try workbench.setWorkspaceFolders(&.{root});
            try workbench.initSidebar(root);
            pumpSidebarForTests(workbench);

            var out: std.Io.Writer.Allocating = .init(allocator);
            defer out.deinit();
            try renderFrame(workbench, &out.writer);
            try workbench.toggleSidebar();
            try renderFrame(workbench, &out.writer);
            try std.testing.expect(!workbench.geometry().sidebarShown());

            var ctrl_p = ui.KeyEvent{ .key = .{ .char = 'p' }, .mods = .{ .ctrl = true } };
            _ = try workbench.window_keybindings.get();
            workbench.ui_window.document().dispatchEvent(&ctrl_p);
            try std.testing.expect(ctrl_p.default_prevented);
            try std.testing.expect(workbench.isQuickAccessOpen());
            const picker = workbench.quick_access.controller.pickerRef();
            try picker.setValue("second.txt");
            var guard: usize = 0;
            while (picker.rows.items.len == 0 and guard < 2000) : (guard += 1) {
                _ = workbench.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
                if (picker.rows.items.len == 0) time_compat.sleepMillis(std.testing.io, 1);
            }
            try renderFrame(workbench, &out.writer);

            // Hiding the side bar widens the editor but must not move the picker's
            // input row above the overlay's rounded frame.
            const layout = workbench.quick_access.widget.layout;
            const input_row_index = layout.y + layout.inset + layout.header_rows;
            const input_row = try workbench.ui_window.grid().rowText(allocator, input_row_index);
            defer allocator.free(input_row);
            try std.testing.expect(std.mem.indexOf(u8, input_row, "second.txt") != null);
        }
    };
}
