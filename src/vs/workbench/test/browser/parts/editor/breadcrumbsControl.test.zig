// Port of the portable visibility/selection cases of
// `src/vs/workbench/test/browser/parts/editor/breadcrumbsControl.test.ts`.
//
// The mounted cases use the workbench document to cover focus, symbol
// filtering across groups and the lifetime of the breadcrumb control.

const std = @import("std");
const WorkspaceContextService = @import("../../../../services/workspaces/common/workspaceContextService.zig").WorkspaceContextService;
const control_mod = @import("../../../../browser/parts/editor/breadcrumbsControl.zig");
const BreadcrumbsControl = control_mod.BreadcrumbsControl;
const Host = control_mod.Host;
const Selection = control_mod.Selection;
const SelectMode = control_mod.SelectMode;
const OutlineEditor = @import("../../../../services/outline/browser/outline.zig").OutlineEditor;
const IOutline = @import("../../../../services/outline/browser/outline.zig").IOutline;
const file_icon = @import("../../../../services/themes/browser/fileIconThemeData.zig");

test "BreadcrumbsControl: labels and item kinds from a path model" {
    const allocator = std.testing.allocator;
    const workspace = try WorkspaceContextService.initWithFolders(allocator, "w", &.{"/repo"});
    defer workspace.deinit();

    const HostImpl = struct {
        var resource: []const u8 = "/repo/src/file.ts";
        fn activeResource(_: *anyopaque) ?control_mod.Resource {
            return .{ .path = resource };
        }
        fn activeLanguage(_: *anyopaque) []const u8 {
            return "typescript";
        }
        fn outlineEditor(_: *anyopaque) ?OutlineEditor {
            return null;
        }
        fn fileIcon(_: *anyopaque) ?file_icon.Icon {
            return (file_icon.FileIconThemeData{}).forFile("file.ts", null);
        }
        fn symbol(_: *anyopaque, _: ?u32) []const u8 {
            return "ƒ";
        }
        fn open(_: *anyopaque, _: Selection, _: SelectMode, _: control_mod.Anchor) !void {}
        fn reveal(_: *anyopaque, _: *IOutline, _: *anyopaque) !void {}
        fn render(_: *anyopaque) void {}
        fn focus(_: *anyopaque) void {}
    };
    var host_context: HostImpl = .{};
    const host = Host{
        .context = @ptrCast(&host_context),
        .active_resource = HostImpl.activeResource,
        .active_language = HostImpl.activeLanguage,
        .outline_editor = HostImpl.outlineEditor,
        .file_icon = HostImpl.fileIcon,
        .symbol_icon = HostImpl.symbol,
        .open_element = HostImpl.open,
        .reveal_element = HostImpl.reveal,
        .request_render = HostImpl.render,
        .focus_editor = HostImpl.focus,
    };
    const control = try BreadcrumbsControl.init(allocator, host, workspace, null, null, null);
    defer control.deinit();

    try std.testing.expect(control.isVisible());
    try std.testing.expectEqual(@as(usize, 2), control.widget.itemCount());
    try std.testing.expectEqualStrings("src", control.widget.items.items[0].label);
    try std.testing.expectEqualStrings("file.ts", control.widget.items.items[1].label);
    const file_icon_item = switch (control.widget.items.items[1].icon) {
        .glyph => |glyph| glyph,
        else => return error.TestUnexpectedResult,
    };
    const expected = (file_icon.FileIconThemeData{}).forFile("file.ts", null).?;
    try std.testing.expectEqual(expected.glyph, file_icon_item.codepoint);
    try std.testing.expectEqual(expected.color, file_icon_item.color);

    const Counter = struct {
        var selected: ?usize = null;
        var focus_changed: ?bool = null;
        fn select(index: usize, ctx: *@This()) !void {
            _ = ctx;
            selected = index;
        }
        fn focus(focused: bool, ctx: *@This()) !void {
            _ = ctx;
            focus_changed = focused;
        }
    };
    var counter: Counter = .{};
    _ = try control.widget.on_did_select_item.listen(&counter, Counter.select);
    _ = try control.widget.on_did_change_focus.listen(&counter, Counter.focus);
    control.setFocused(false);
    try std.testing.expectEqual(@as(?bool, null), Counter.focus_changed);
    _ = try control.selectIndex(0);
    try std.testing.expectEqual(@as(?usize, 0), Counter.selected);
    control.setFocused(true);
    try std.testing.expectEqual(@as(?bool, true), Counter.focus_changed);
    try std.testing.expect(control.escapeFocus());
    try std.testing.expectEqual(@as(?bool, false), Counter.focus_changed);
}

test "BreadcrumbsControl: focus, selection and escape return focus to the editor" {
    const allocator = std.testing.allocator;
    const State = struct {
        var focused_editor: usize = 0;
        var opened: usize = 0;
        fn activeResource(_: *anyopaque) ?control_mod.Resource {
            return .{ .path = "/repo/src/file.ts" };
        }
        fn activeLanguage(_: *anyopaque) []const u8 {
            return "typescript";
        }
        fn outlineEditor(_: *anyopaque) ?OutlineEditor {
            return null;
        }
        fn fileIcon(_: *anyopaque) ?file_icon.Icon {
            return (file_icon.FileIconThemeData{}).forFile("file.ts", null);
        }
        fn symbol(_: *anyopaque, _: ?u32) []const u8 {
            return "ƒ";
        }
        fn open(_: *anyopaque, _: Selection, _: SelectMode, _: control_mod.Anchor) !void {
            opened += 1;
        }
        fn reveal(_: *anyopaque, _: *IOutline, _: *anyopaque) !void {}
        fn render(_: *anyopaque) void {}
        fn focusEditor(_: *anyopaque) void {
            focused_editor += 1;
        }
    };
    var context: u8 = 0;
    var workspace = try WorkspaceContextService.initWithFolders(allocator, "w", &.{"/repo"});
    defer workspace.deinit();
    const host = Host{
        .context = @ptrCast(&context),
        .active_resource = State.activeResource,
        .active_language = State.activeLanguage,
        .outline_editor = State.outlineEditor,
        .file_icon = State.fileIcon,
        .symbol_icon = State.symbol,
        .open_element = State.open,
        .reveal_element = State.reveal,
        .request_render = State.render,
        .focus_editor = State.focusEditor,
    };
    const control = try BreadcrumbsControl.init(allocator, host, workspace, null, null, null);
    defer control.deinit();

    try std.testing.expect(control.focusAndSelect());
    try std.testing.expect(control.isFocused());
    try std.testing.expectEqual(@as(usize, 1), control.widget.getFocused().?);
    try std.testing.expect(control.escapeFocus());
    try std.testing.expect(!control.isFocused());
    try std.testing.expectEqual(@as(usize, 1), State.focused_editor);
}

test "BreadcrumbsControl: editor-type dropdown appears for markdown files and handles hover/click" {
    const allocator = std.testing.allocator;
    const configuration = @import("../../../../../platform/configuration/common/configuration.zig");
    const DEFAULT_EDITOR_ASSOCIATION = @import("../../../../common/editor.zig").DEFAULT_EDITOR_ASSOCIATION;
    const resolver_common = @import("../../../../services/editor/common/editorResolverService.zig");
    const EditorResolverService = @import("../../../../services/editor/browser/editorResolverService.zig").EditorResolverService;
    const editor_type_picker = @import("../../../../browser/parts/editor/editorTypePicker.zig");

    const EmptyConfig = struct {
        fn interface() configuration.IConfigurationService {
            return .{
                .context = @constCast(&{}),
                .get_value = struct {
                    fn get(_: *anyopaque, _: []const u8) ?*const configuration.Value {
                        return null;
                    }
                }.get,
            };
        }
    };
    var resolver = EditorResolverService.init(allocator, EmptyConfig.interface(), null);
    defer resolver.deinit();

    const r0 = try resolver.registerEditor("*", .{
        .id = DEFAULT_EDITOR_ASSOCIATION.id,
        .label = DEFAULT_EDITOR_ASSOCIATION.display_name,
        .detail = DEFAULT_EDITOR_ASSOCIATION.provider_display_name,
        .priority = resolver_common.toRegisteredEditorPriorityInfo(.builtin),
    }, .{}, true);
    defer r0.dispose();
    const r1 = try resolver.registerEditor("*.md", .{
        .id = "vscode.markdown.preview.editor",
        .label = "Markdown Preview",
        .detail = DEFAULT_EDITOR_ASSOCIATION.provider_display_name,
        .priority = resolver_common.toRegisteredEditorPriorityInfo(.option),
    }, .{}, false);
    defer r1.dispose();

    const State = struct {
        resource: []const u8 = "/repo/README.md",
        editor_id: []const u8 = DEFAULT_EDITOR_ASSOCIATION.id,
        opened_anchor_x: ?usize = null,

        fn activeResource(ctx: *anyopaque) ?control_mod.Resource {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return .{ .path = self.resource };
        }
        fn activeLanguage(ctx: *anyopaque) []const u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return if (std.mem.endsWith(u8, self.resource, ".md")) "markdown" else "plaintext";
        }
        fn outlineEditor(_: *anyopaque) ?OutlineEditor {
            return null;
        }
        fn fileIcon(ctx: *anyopaque) ?file_icon.Icon {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return (file_icon.FileIconThemeData{}).forFile(std.fs.path.basename(self.resource), null);
        }
        fn symbol(_: *anyopaque, _: ?u32) []const u8 {
            return "◇";
        }
        fn open(_: *anyopaque, _: Selection, _: SelectMode, _: control_mod.Anchor) !void {}
        fn reveal(_: *anyopaque, _: *IOutline, _: *anyopaque) !void {}
        fn render(_: *anyopaque) void {}
        fn focus(_: *anyopaque) void {}
        fn activeEditorInfo(ctx: *anyopaque) ?editor_type_picker.ActiveEditorInfo {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return .{ .resource = self.resource, .editor_id = self.editor_id };
        }
        fn openEditorTypePicker(ctx: *anyopaque, anchor_x: usize, _: bool) !void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.opened_anchor_x = anchor_x;
        }
    };

    var workspace = try WorkspaceContextService.initWithFolders(allocator, "w", &.{"/repo"});
    defer workspace.deinit();

    var state = State{};
    var surface = try ui.Window.init(allocator, .{ .cols = 60, .rows = 4 });
    defer surface.deinit();
    const control = try BreadcrumbsControl.init(allocator, .{
        .context = &state,
        .active_resource = State.activeResource,
        .active_language = State.activeLanguage,
        .outline_editor = State.outlineEditor,
        .file_icon = State.fileIcon,
        .symbol_icon = State.symbol,
        .open_element = State.open,
        .reveal_element = State.reveal,
        .request_render = State.render,
        .focus_editor = State.focus,
        .active_editor_info = State.activeEditorInfo,
        .open_editor_type_picker = State.openEditorTypePicker,
    }, workspace, null, null, null);
    defer control.deinit();

    control.editor_resolver = resolver.interface();
    try control.updateEditorTypeControl();
    try std.testing.expectEqualStrings("Text Editor", control.editor_type_label.?);

    const doc = surface.document();
    const root = try doc.createElement(.div);
    doc.setRoot(root);

    try control.drawDom(doc, root, 0, 0, 60, true);
    const hit = control.editor_type_hit orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 60), hit.end);
    try std.testing.expect(hit.start > 0 and hit.start < 60);
    // Breadcrumbs item hit stops before the editor-type button.
    try std.testing.expect(control.widget.hitEnd(0).? <= hit.start);

    var motion = ui.MouseEvent{ .kind = .move, .x = hit.start, .y = 0 };
    _ = try surface.dispatchMouseAt(&motion);
    try std.testing.expect(control.editor_type_hovered);
    try std.testing.expect(control.isHoveredItem(hit.start));
    control.clearHover();
    try std.testing.expect(!control.editor_type_hovered);

    var press = ui.MouseEvent{ .kind = .down, .button = .left, .x = hit.start, .y = 0 };
    _ = try surface.dispatchMouseAt(&press);
    try std.testing.expect(press.default_prevented);
    try std.testing.expectEqual(@as(?usize, hit.start), state.opened_anchor_x);

    // A narrow header clips only the editor-type label; the chevron stays.
    try control.drawDom(doc, root, 0, 0, 24, true);
    try surface.paintFrame();
    const narrow_row = try surface.grid().rowText(allocator, 0);
    defer allocator.free(narrow_row);
    try std.testing.expect(std.mem.indexOf(u8, narrow_row, "\u{2026}") != null);
    try std.testing.expect(std.mem.indexOf(u8, narrow_row, "⌄") != null);

    // Hiding via setting removes the dropdown.
    var hidden_settings = control.settings;
    hidden_settings.show_editor_type = false;
    try control.setSettings(hidden_settings);
    try std.testing.expect(control.editor_type_label == null);
    try control.drawDom(doc, root, 0, 0, 60, true);
    try std.testing.expect(control.editor_type_hit == null);

    // Non-markdown files have no dropdown even when show_editor_type is true.
    hidden_settings.show_editor_type = true;
    state.resource = "/repo/notes.txt";
    try control.setSettings(hidden_settings);
    try std.testing.expect(control.editor_type_label == null);
}

test "BreadcrumbsControl: separator hover and click activate its item" {
    const allocator = std.testing.allocator;
    const State = struct {
        opened: usize = 0,
        selected: ?Selection = null,

        fn activeResource(_: *anyopaque) ?control_mod.Resource {
            return .{ .path = "/repo/src/file.ts" };
        }
        fn activeLanguage(_: *anyopaque) []const u8 {
            return "typescript";
        }
        fn outlineEditor(_: *anyopaque) ?OutlineEditor {
            return null;
        }
        fn fileIcon(_: *anyopaque) ?file_icon.Icon {
            return null;
        }
        fn symbol(_: *anyopaque, _: ?u32) []const u8 {
            return "ƒ";
        }
        fn open(context: *anyopaque, selection: Selection, _: SelectMode, _: control_mod.Anchor) !void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.opened += 1;
            self.selected = selection;
        }
        fn reveal(_: *anyopaque, _: *IOutline, _: *anyopaque) !void {}
        fn render(_: *anyopaque) void {}
        fn focus(_: *anyopaque) void {}
    };

    var state: State = .{};
    var workspace = try WorkspaceContextService.initWithFolders(allocator, "w", &.{"/repo"});
    defer workspace.deinit();
    const control = try BreadcrumbsControl.init(allocator, .{
        .context = &state,
        .active_resource = State.activeResource,
        .active_language = State.activeLanguage,
        .outline_editor = State.outlineEditor,
        .file_icon = State.fileIcon,
        .symbol_icon = State.symbol,
        .open_element = State.open,
        .reveal_element = State.reveal,
        .request_render = State.render,
        .focus_editor = State.focus,
    }, workspace, null, null, null);
    try std.testing.expectEqual(@as(usize, 2), control.widget.itemCount());

    var surface = try ui.Window.init(allocator, .{ .cols = 40, .rows = 1 });
    defer surface.deinit();
    defer control.deinit();
    const doc = surface.document();
    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = 0 },
        .top = .{ .cells = 0 },
        .width = .{ .cells = 40 },
        .height = .{ .cells = 1 },
    });
    doc.setRoot(root);
    try control.drawDom(doc, root, 0, 0, 40, true);
    try surface.paintFrame();
    const separator = control.widget.hitEnd(0).? - 1;

    var move = ui.MouseEvent{ .kind = .move, .x = separator, .y = 0 };
    _ = try surface.dispatchMouseAt(&move);
    try std.testing.expectEqual(@as(?usize, 0), control.widget.hovered);

    // The browser's click event only fires for the primary button.
    var right = ui.MouseEvent{ .kind = .down, .button = .right, .x = separator, .y = 0 };
    _ = try surface.dispatchMouseAt(&right);
    try std.testing.expectEqual(@as(usize, 0), state.opened);
    try std.testing.expect(!control.isFocused());

    var press = ui.MouseEvent{ .kind = .down, .button = .left, .x = separator, .y = 0 };
    _ = try surface.dispatchMouseAt(&press);
    try std.testing.expectEqual(@as(usize, 1), state.opened);
    const first = control.model.?.getElements()[0].file;
    try std.testing.expectEqualStrings(first.path, state.selected.?.file.path);
}

const ITextModel = @import("../../../../../editor/common/model.zig").ITextModel;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const ui = @import("ui");
const outline_mod = @import("../../../../services/outline/browser/outline.zig");
const Range = @import("../../../../../editor/common/core/range.zig").Range;
const languages = @import("../../../../../editor/common/languages.zig");
const CancellationToken = @import("../../../../../base/common/cancellation.zig").CancellationToken;
const Position = @import("../../../../../editor/common/core/position.zig").Position;
const seedFile = window_fixture.seedFile;
const window_fixture = @import("../../workbenchTestServices.zig");

pub fn MountedTests(comptime Desktop: type, comptime createView: anytype) type {
    const TestWindow = window_fixture.TestWindow(Desktop.TerminalWorkbench, createView);
    const renderFrame = Desktop.renderFrame;
    const cursorCell = Desktop.cursorCell;
    const eventuallyContributions = TestWindow.eventuallyContributions;
    const dispatchDomPointer = TestWindow.dispatchDomPointer;
    return struct {
        test "Workbench: breadcrumb row shows the workspace-relative path" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();

            const path = try seedFile(allocator, io, &tmp, "crumbs/src/http-proxy.js", "function parseAuthority() {}");
            defer allocator.free(path);
            const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}/crumbs", .{tmp.sub_path});
            defer allocator.free(root);

            const workbench_window = try TestWindow.init(allocator, io, &.{}, 60, 10);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();
            try workbench.setWorkspaceFolders(&.{root});
            try workbench.openPath(path);
            try workbench.activeTab().?.ensureControllers();

            var out: std.Io.Writer.Allocating = .init(allocator);
            defer out.deinit();
            try renderFrame(workbench, &out.writer);

            const pane = workbench.activePane().?;
            try std.testing.expectEqual(@as(usize, 2), pane.chromeHeight());
            const row = try workbench.ui_window.grid().rowText(allocator, 1);
            defer allocator.free(row);
            try std.testing.expect(std.mem.indexOf(u8, row, "src") != null);
            try std.testing.expect(std.mem.indexOf(u8, row, "http-proxy.js") != null);
            try std.testing.expect(std.mem.indexOf(u8, row, ">") != null);
            try std.testing.expectEqual(@as(usize, 2), cursorCell(workbench).?.row);

            // The first breadcrumb item opens the folder picker.
            const control = workbench.breadcrumbs.activeControl().?;
            try std.testing.expect(control.widget.itemCount() >= 2);

            var host = try @import("../../../../electron-browser/terminalHost.zig").TerminalHostLoop.init(workbench, &out.writer, null, null);
            try host.attachReadiness();
            defer host.deinit();
            host.scheduleFrames();
            const model = control.model.?;
            const src = try std.fs.path.join(allocator, &.{ root, "src" });
            defer allocator.free(src);
            try workbench.setWorkspaceFolders(&.{src});
            try std.testing.expectEqual(control, workbench.breadcrumbs.activeControl().?);
            try std.testing.expectEqual(model, control.model.?);
            try std.testing.expectEqual(@as(usize, 1), model.getElements().len);
            try workbench.setWorkspaceFolders(&.{});
            try std.testing.expectEqual(model, control.model.?);
            try std.testing.expect(!model.isRelative());
            try std.testing.expect(std.fs.path.isAbsolute(model.resource.path));
            try workbench.setWorkspaceFolders(&.{root});
            try std.testing.expectEqual(model, control.model.?);
            try std.testing.expectEqual(@as(usize, 2), model.getElements().len);
            try std.testing.expect(host.frame_requested);
            try host.render();

            // The tab header and the breadcrumb file segment use the Explorer's icon.
            const expected_icon = workbench.theme_controller.theme_service.?.getFileIconTheme().forFile("http-proxy.js", "javascript").?;
            const tab_row = pane.rect.y.snap();
            const tab_icon_cell = pane.hits.items[0].start + 1;
            try std.testing.expectEqual(
                @as(u32, expected_icon.glyph),
                workbench.ui_window.grid().cluster[workbench.ui_window.grid().index(tab_icon_cell, tab_row)],
            );
            try std.testing.expectEqual(
                ui.cell.packColor(expected_icon.color),
                workbench.ui_window.grid().fg[workbench.ui_window.grid().index(tab_icon_cell, tab_row)],
            );
            const file_item = control.widget.items.items[control.widget.itemCount() - 1];
            const breadcrumb_icon = switch (file_item.icon) {
                .glyph => |glyph| glyph,
                else => return error.TestUnexpectedResult,
            };
            try std.testing.expectEqual(expected_icon.glyph, breadcrumb_icon.codepoint);
            try std.testing.expectEqual(expected_icon.color, breadcrumb_icon.color);

            const start = control.widget.hitStart(0).?;
            const pane_left = pane.rect.x.snap();
            try std.testing.expectEqual(pane_left + 1, start);
            try std.testing.expect(control.widget.hitAt(pane_left) == null);
            // A model change can publish items before the next frame is drawn.
            try control.rebuildItems();
            var click = ui.MouseEvent{ .kind = .down, .x = start, .y = 1, .button = .left };
            try std.testing.expect(dispatchDomPointer(workbench, &click));
            try std.testing.expect(!workbench.quick_access.inputService().isVisible());
            try std.testing.expect(workbench.breadcrumbs.pickerVisible());
            try std.testing.expect(workbench.breadcrumbs.picker.?.file != null);
            const picker = workbench.breadcrumbs.picker.?.file.?;
            try std.testing.expect(picker.selectedPath() != null);
            const rounded = ui.cell_border.parseReply("\x1bP1+bcell-border;ok;1;pen,rect,round,outside,radius\x1b\\").?;
            for ([_]?ui.cell_border.Capabilities{ null, rounded }) |caps| {
                workbench.setCellBorderCapabilities(caps);
                try renderFrame(workbench, &out.writer);
                const left = picker.rect.x.snap();
                try std.testing.expectEqual(start, left);
                const right = picker.rect.right().snap() - 1;
                const top = picker.rect.y.snap();
                const bottom = picker.rect.bottom().snap() - 1;
                const cells = workbench.ui_window.grid();
                const top_edge = cells.cluster[cells.index(left + 1, top)..cells.index(right, top)];
                try std.testing.expect(std.mem.indexOfScalar(u32, top_edge, '▲') == null);
                if (caps != null) {
                    const joint = ui.cell_border.Joint;
                    try std.testing.expectEqual(joint.top_left, cells.borderSetAt(left, top).joints);
                    try std.testing.expectEqual(joint.top_right, cells.borderSetAt(right, top).joints);
                    try std.testing.expectEqual(joint.bottom_left, cells.borderSetAt(left, bottom).joints);
                    try std.testing.expectEqual(joint.bottom_right, cells.borderSetAt(right, bottom).joints);
                } else {
                    try std.testing.expectEqual(@as(u32, '╭'), cells.cluster[cells.index(left, top)]);
                    try std.testing.expectEqual(@as(u32, '╮'), cells.cluster[cells.index(right, top)]);
                    try std.testing.expectEqual(@as(u32, '╰'), cells.cluster[cells.index(left, bottom)]);
                    try std.testing.expectEqual(@as(u32, '╯'), cells.cluster[cells.index(right, bottom)]);
                }
            }
            var escape = ui.KeyEvent{ .key = .escape };
            try std.testing.expectEqual(picker.rootNode(), workbench.ui_window.document().focusedElement());
            workbench.ui_window.document().dispatchEvent(&escape);
            try std.testing.expect(escape.default_prevented);
            try std.testing.expect(!workbench.breadcrumbs.pickerVisible());
            try std.testing.expect(!picker.rootNode().?.contains(workbench.ui_window.document().focusedElement()));
            // Reopening creates a fresh data tree before reclaiming the old nodes.
            try std.testing.expect(dispatchDomPointer(workbench, &click));
            try std.testing.expect(workbench.breadcrumbs.pickerVisible());
            try std.testing.expect(workbench.breadcrumbs.picker.?.file.?.selectedPath() != null);
            var outside = ui.MouseEvent{ .kind = .down, .button = .left, .x = 0, .y = 0 };
            try std.testing.expect(try TestWindow.dispatchOverlayPointer(workbench, &outside));
            try std.testing.expect(outside.default_prevented);
            try std.testing.expect(!workbench.breadcrumbs.pickerVisible());
            try std.testing.expect(dispatchDomPointer(workbench, &click));
            try std.testing.expect(workbench.breadcrumbs.pickerVisible());
            const other = try workbench.ui_window.document().createElement(.div);
            _ = try workbench.layout.main_container.?.appendChild(other);
            other.setFocusable(true);
            try std.testing.expect(other.focus());
            try std.testing.expect(workbench.ui_window.document().focusedElement() == other);
            try std.testing.expect(!workbench.breadcrumbs.pickerVisible());
            try std.testing.expect(dispatchDomPointer(workbench, &click));
            try std.testing.expect(ui.event.dispatchEventInFocusScope(workbench.ui_window.document(), &escape, null));
            try std.testing.expect(!workbench.breadcrumbs.pickerVisible());
            try workbench.commands.execute("breadcrumbs.focus");
            try std.testing.expectEqual(.breadcrumbs, workbench.focus);
            try std.testing.expectEqual(control.widget.itemCount() - 1, control.widget.getFocused().?);
            try std.testing.expect(!workbench.breadcrumbs.pickerVisible());
            const doc = workbench.ui_window.document();
            try std.testing.expectEqual(control.dom_row, doc.focusedElement());
            const resolver = try workbench.window_keybindings.get();
            var left = ui.KeyEvent{ .key = .left };
            doc.blur();
            try std.testing.expect(resolver.softDispatch(left).commandId == null);
            try workbench.commands.execute("breadcrumbs.focus");
            try std.testing.expectEqualStrings("breadcrumbs.focusPrevious", resolver.softDispatch(left).commandId.?);
            doc.dispatchEvent(&left);
            try std.testing.expect(left.default_prevented);
            try std.testing.expectEqual(control.widget.itemCount() - 2, control.widget.getFocused().?);
            var right = ui.KeyEvent{ .key = .right };
            doc.dispatchEvent(&right);
            try std.testing.expectEqual(control.widget.itemCount() - 1, control.widget.getFocused().?);
            var exit_bar = ui.KeyEvent{ .key = .escape };
            doc.dispatchEvent(&exit_bar);
            try std.testing.expectEqual(.editor, workbench.focus);
            try std.testing.expectEqualStrings("cursorLeft", resolver.softDispatch(.{ .key = .left }).commandId.?);
            try workbench.commands.execute("breadcrumbs.focus");
            var enter = ui.KeyEvent{ .key = .enter };
            doc.dispatchEvent(&enter);
            try std.testing.expect(enter.default_prevented);
            try std.testing.expect(workbench.breadcrumbs.pickerVisible());
            workbench.breadcrumbs.closePicker();
            try workbench.commands.execute("breadcrumbs.focusAndSelect");
            try std.testing.expect(workbench.breadcrumbs.pickerVisible());
            try std.testing.expect(workbench.breadcrumbs.picker.?.file.?.selectedPath() != null);
            workbench.ui_window.document().dispatchEvent(&escape);
        }

        test "Workbench: breadcrumb picker highlights tree find matches" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const path = try seedFile(allocator, io, &tmp, "src/alpha.ts", "alpha");
            defer allocator.free(path);
            const alphabet = try seedFile(allocator, io, &tmp, "src/alphabet.ts", "alphabet");
            defer allocator.free(alphabet);
            const beta = try seedFile(allocator, io, &tmp, "src/beta.ts", "beta");
            defer allocator.free(beta);

            const window = try TestWindow.init(allocator, io, &.{path}, 90, 20);
            defer window.deinit();
            const wb = window.workbench;
            try wb.commands.execute("breadcrumbs.focusAndSelect");
            try std.testing.expect(wb.breadcrumbs.pickerVisible());
            const picker = wb.breadcrumbs.picker.?.file.?;
            const view = picker.tree.tree.view;
            try view.setFindPattern("alpha");
            try std.testing.expectEqual(@as(usize, 2), view.find_match_count);
            try std.testing.expectEqual(@as(usize, 2), view.widget.view.find_matches.len);
            try std.testing.expect(view.widget.view.find_current != null);

            var out: std.Io.Writer.Allocating = .init(allocator);
            defer out.deinit();
            try renderFrame(wb, &out.writer);
            const layer = picker.dom.node orelse return error.TestUnexpectedResult;
            try std.testing.expect(wb.breadcrumbs.pickerVisible());
            try std.testing.expect(wb.ui_window.document().focusedElement() == layer);

            const RowLookup = struct {
                fn find(node: *ui.Node, index: usize) ?*ui.Node {
                    if (node.getAttribute("data-index")) |value| {
                        if (std.fmt.parseInt(usize, value, 10) catch null) |parsed| {
                            if (parsed == index) return node;
                        }
                    }
                    var child = node.firstChild();
                    while (child) |current| : (child = current.nextSibling()) {
                        if (find(current, index)) |found| return found;
                    }
                    return null;
                }
            };

            const current_index = view.widget.view.find_current.?;
            const other_index = for (view.widget.view.find_matches) |index| {
                if (index != current_index) break index;
            } else return error.TestUnexpectedResult;
            var regular_index: usize = 0;
            while (regular_index < picker.count()) : (regular_index += 1) {
                if (std.mem.indexOfScalar(usize, view.widget.view.find_matches, regular_index) == null) break;
            }
            try std.testing.expect(regular_index < picker.count());
            const current_row = RowLookup.find(layer, current_index) orelse return error.TestUnexpectedResult;
            const other_row = RowLookup.find(layer, other_index) orelse return error.TestUnexpectedResult;
            const regular_row = RowLookup.find(layer, regular_index) orelse return error.TestUnexpectedResult;
            const regular_bg = regular_row.style().background orelse return error.TestUnexpectedResult;
            try std.testing.expect(current_row.style().background != null);
            try std.testing.expect(!current_row.style().background.?.eql(regular_bg));
            try std.testing.expect(other_row.style().background != null);
            try std.testing.expect(!other_row.style().background.?.eql(regular_bg));
        }

        test "Workbench: breadcrumb symbols come from a registered outline provider" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();

            const path = try seedFile(allocator, io, &tmp, "symbols/file.ts", "class A {}");
            defer allocator.free(path);

            const Fake = struct {
                var labels = [_][]const u8{ "parseAuthority", "port" };
                var elements: [2]outline_mod.OutlineElement = undefined;
                var outline: outline_mod.IOutline = undefined;

                fn matches(_: *anyopaque, _: OutlineEditor) bool {
                    return true;
                }
                fn create(_: *anyopaque, _: OutlineEditor, _: outline_mod.OutlineTarget) !?*outline_mod.IOutline {
                    return &outline;
                }
                fn getElements(_: *anyopaque) []const outline_mod.OutlineElement {
                    return &elements;
                }
                fn reveal(_: *anyopaque, _: *anyopaque, _: outline_mod.RevealOptions) !void {}
                fn dispose(_: *anyopaque) void {}
            };
            var context: u8 = 0;
            Fake.elements[0] = .{ .element = @ptrCast(@constCast(&Fake.labels[0])), .label = Fake.labels[0], .symbol_kind = 5 };
            Fake.elements[1] = .{ .element = @ptrCast(@constCast(&Fake.labels[1])), .label = Fake.labels[1], .symbol_kind = 4 };
            Fake.outline = .{
                .context = @ptrCast(&context),
                .uri = path,
                .outline_kind = "test",
                .config = .{ .breadcrumbs_data_source = .{
                    .context = @ptrCast(&context),
                    .get_breadcrumb_elements = Fake.getElements,
                } },
                .on_did_change = null,
                .revealFn = Fake.reveal,
                .disposeFn = Fake.dispose,
            };

            // The initial reveal must keep the symbol chain visible even when the
            // absolute file path overflows the breadcrumb row.
            const workbench_window = try TestWindow.init(allocator, io, &.{}, 60, 10);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();
            workbench.theme_controller.applyThemeSettings();
            const outlines = try workbench.instantiation.invokeFunction(outline_mod.getOutlineService, .{});
            const registration = try outlines.registerOutlineCreator(.{
                .context = @ptrCast(&context),
                .matches = Fake.matches,
                .create_outline = Fake.create,
            });
            defer registration.dispose();
            try workbench.openPath(path);
            try workbench.activeTab().?.ensureControllers();

            var out: std.Io.Writer.Allocating = .init(allocator);
            defer out.deinit();
            try renderFrame(workbench, &out.writer);

            const row = try workbench.ui_window.grid().rowText(allocator, 1);
            defer allocator.free(row);
            try std.testing.expect(std.mem.indexOf(u8, row, "parseAuthority") != null);
            try std.testing.expect(std.mem.indexOf(u8, row, "port") != null);

            // Symbol breadcrumbs use the symbol-kind color, not the bar's
            // general foreground.
            const palette = workbench.theme_controller.theme_palette orelse return error.TestUnexpectedResult;
            const symbol_icons = @import("../../../../../editor/contrib/symbolIcons/browser/symbolIcons.zig");
            const active = workbench.breadcrumbs.activeControl() orelse return error.TestUnexpectedResult;
            var saw_method = false;
            var saw_class = false;
            for (active.widget.items.items) |item| {
                if (std.mem.eql(u8, item.label, "parseAuthority")) {
                    try std.testing.expectEqual(palette.color(symbol_icons.method_foreground, .{ 0, 0, 0 }), item.icon_color.?);
                    saw_method = true;
                } else if (std.mem.eql(u8, item.label, "port")) {
                    try std.testing.expectEqual(palette.color(symbol_icons.class_foreground, .{ 0, 0, 0 }), item.icon_color.?);
                    saw_class = true;
                }
            }
            try std.testing.expect(saw_method and saw_class);
        }

        test "Workbench: disabling breadcrumbs removes the row and shifts content" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();

            var settings_file = try tmp.dir.createFile(io, "settings.json", .{});
            try settings_file.writeStreamingAll(io, "{\"breadcrumbs.enabled\":false}");
            settings_file.close(io);
            var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const dir_len = try tmp.dir.realPath(io, &buffer);
            const settings_path = try std.fs.path.join(allocator, &.{ buffer[0..dir_len], "settings.json" });
            defer allocator.free(settings_path);

            const path = try seedFile(allocator, io, &tmp, "no_crumbs.txt", "alpha");
            defer allocator.free(path);

            const workbench_window = try TestWindow.init(allocator, io, &.{path}, 40, 9);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();
            try workbench.setUserSettingsPaths(&.{settings_path});
            try workbench.activeTab().?.ensureControllers();
            var out: std.Io.Writer.Allocating = .init(allocator);
            defer out.deinit();
            try renderFrame(workbench, &out.writer);

            const pane = workbench.activePane().?;
            try std.testing.expectEqual(@as(usize, 1), pane.chromeHeight());
            try std.testing.expectEqual(@as(usize, 1), cursorCell(workbench).?.row);
        }

        test "Workbench: inactive breadcrumbs reuse a persistent control" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();

            const path_a = try seedFile(allocator, io, &tmp, "crumb_a.txt", "alpha");
            defer allocator.free(path_a);
            const path_b = try seedFile(allocator, io, &tmp, "crumb_b.txt", "beta");
            defer allocator.free(path_b);

            const workbench_window = try TestWindow.init(allocator, io, &.{ path_a, path_b }, 60, 10);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();
            // The group factory and model update before any terminal frame is drawn.
            const original = workbench.breadcrumbs.activeControl().?;
            try workbench.group_actions.activateIndex(0);
            try std.testing.expectEqual(original, workbench.breadcrumbs.activeControl().?);
            // A relative launch argument still has an absolute file resource.
            const absolute = try tmp.dir.realPathFileAlloc(io, "crumb_a.txt", allocator);
            defer allocator.free(absolute);
            try std.testing.expectEqualStrings(absolute, original.model.?.resource.path);
            try std.testing.expect(!original.model.?.isRelative());
            try workbench.group_actions.activateIndex(1);
            try workbench.commands.execute("workbench.action.splitEditorRight");
            try std.testing.expectEqual(@as(usize, 2), workbench.groupCount());

            try std.testing.expectEqual(@as(usize, 2), workbench.breadcrumbs.factories.count());
            const inactive = workbench.part.group_views.items[0];
            const first = workbench.breadcrumbs.getControl(inactive).?;
            var out: std.Io.Writer.Allocating = .init(allocator);
            defer out.deinit();
            try renderFrame(workbench, &out.writer);

            try renderFrame(workbench, &out.writer);
            try std.testing.expectEqual(@as(usize, 2), workbench.breadcrumbs.factories.count());
            try std.testing.expectEqual(first, workbench.breadcrumbs.getControl(inactive).?);
        }

        test "Workbench: breadcrumb symbol filtering survives editor group focus changes" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();

            const path = try seedFile(allocator, io, &tmp, "focus.ts", "one\ntwo");
            defer allocator.free(path);
            const settings = try seedFile(allocator, io, &tmp, "settings.json",
                \\{"breadcrumbs.filePath":"off","breadcrumbs.showFunctions":false}
            );
            defer allocator.free(settings);

            const Symbols = struct {
                fn provide(_: *anyopaque, arena: Allocator, _: ITextModel, _: CancellationToken) ![]languages.DocumentSymbol {
                    return arena.dupe(languages.DocumentSymbol, &.{
                        .{ .name = "VisibleClass", .kind = 5, .range = Range.init(1, 1, 1, 4), .selection_range = Range.init(1, 1, 1, 4) },
                        .{ .name = "HiddenFunction", .kind = 12, .range = Range.init(2, 1, 2, 4), .selection_range = Range.init(2, 1, 2, 4) },
                    });
                }
            };

            const workbench_window = try TestWindow.init(allocator, io, &.{path}, 100, 12);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();
            try eventuallyContributions(workbench);
            try workbench.setUserSettingsPaths(&.{settings});
            try workbench.language_extensions.enable();
            const registration = try workbench.language_extensions.features.?.document_symbol_provider.register(.{ .language = "*" }, .{
                .context = workbench,
                .provide_document_symbols = Symbols.provide,
            });
            defer registration.dispose();

            const first = workbench.activePane().?;
            try workbench.commands.execute("workbench.action.splitEditorRight");
            const second = workbench.activePane().?;
            try std.testing.expect(first != second);
            try second.activeTab().?.editor.setCursorPosition(Position.init(2, 1));
            workbench.service.activateGroup(first.group);
            try workbench.commands.execute("workbench.action.focusActiveEditorGroup");

            var out: std.Io.Writer.Allocating = .init(allocator);
            defer out.deinit();
            for ([_]@TypeOf(first){ second, first }) |pane| {
                try workbench.commands.execute("workbench.action.navigateEditorGroups");
                try std.testing.expectEqual(pane, workbench.activePane().?);
                try renderFrame(workbench, &out.writer);
                const row = try workbench.ui_window.grid().rowText(allocator, 1);
                defer allocator.free(row);
                try std.testing.expect(std.mem.indexOf(u8, row, "VisibleClass") != null);
                try std.testing.expect(std.mem.indexOf(u8, row, "HiddenFunction") == null);
            }
        }

        test "Workbench: breadcrumbs hide for multi diff editor resources" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();

            const path = try seedFile(allocator, io, &tmp, "browser/ui/list/row.txt", "row");
            defer allocator.free(path);

            const workbench_window = try TestWindow.init(allocator, io, &.{path}, 90, 12);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();
            const file_pane = workbench.activePane().?;
            try std.testing.expect(workbench.breadcrumbs.activeControl() != null);
            try std.testing.expectEqual(@as(usize, 2), file_pane.chromeHeight());

            // The multi-diff source URI has no file provider, matching
            // upstream's `_canShowBreadcrumbsFor`: the control hides and the
            // breadcrumb row is removed instead of showing a placeholder
            // path whose picker would have no directory to list.
            try workbench.editor_api.openMultiDiffResources(.{
                .multiDiffSource = try std.Uri.parse("multi-diff-editor:breadcrumbs"),
                .resources = &.{},
            });
            try std.testing.expect(workbench.activeTab().?.isMultiDiff());
            const multi_pane = workbench.activePane().?;
            try std.testing.expect(workbench.breadcrumbs.activeControl() == null);
            try std.testing.expect(multi_pane.breadcrumbs_suppressed);
            try std.testing.expectEqual(@as(usize, 1), multi_pane.chromeHeight());
            try workbench.commands.execute("breadcrumbs.focusAndSelect");
            try std.testing.expect(!workbench.breadcrumbs.pickerVisible());

            // Switching back to the file editor restores the row and picker.
            try workbench.group_actions.activateIndex(0);
            try std.testing.expect(workbench.activePane() == file_pane);
            try std.testing.expect(workbench.breadcrumbs.activeControl() != null);
            try std.testing.expect(!file_pane.breadcrumbs_suppressed);
            try std.testing.expectEqual(@as(usize, 2), file_pane.chromeHeight());
        }

        test "Workbench: untitled breadcrumbs follow showInUntitledFiles" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();

            const hidden_window = try TestWindow.init(allocator, io, &.{}, 60, 10);
            const hidden = hidden_window.workbench;
            defer hidden_window.deinit();
            try hidden.editor_api.newUntitled(null);
            try std.testing.expect(hidden.activeTab() != null);
            try std.testing.expect(hidden.breadcrumbs.activeControl() == null);
            try std.testing.expectEqual(@as(usize, 1), hidden.activePane().?.chromeHeight());

            const settings_path = try seedFile(allocator, io, &tmp, "settings.json",
                \\{"breadcrumbs.showInUntitledFiles":true}
            );
            defer allocator.free(settings_path);
            const shown_window = try TestWindow.init(allocator, io, &.{}, 60, 10);
            const shown = shown_window.workbench;
            defer shown_window.deinit();
            try shown.setUserSettingsPaths(&.{settings_path});
            try shown.editor_api.newUntitled(null);
            const control = shown.breadcrumbs.activeControl() orelse return error.TestUnexpectedResult;
            // Upstream untitled models have no file path elements; the row
            // remains visible but disabled until outline symbols arrive.
            try std.testing.expectEqual(@as(usize, 0), control.widget.itemCount());
            try std.testing.expectEqual(@as(usize, 2), shown.activePane().?.chromeHeight());
        }
    };
}
