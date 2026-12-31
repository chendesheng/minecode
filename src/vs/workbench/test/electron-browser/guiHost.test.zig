//! Headless GUI workbench integration tests (runs cross-platform on
//! `ui.HeadlessPlatform` without requiring AppKit/Metal).

const std = @import("std");
const ui = @import("ui");
const desktop_main = @import("../../electron-browser/desktop.main.zig");
const gui_host = @import("../../electron-browser/guiHost.zig");

test "guiHost: workbench mounts on GuiHost, renders DisplayList, resizes, and vetoes dirty close" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const Host = ui.GuiHost(ui.HeadlessPlatform);
    const host = try Host.create(allocator, .{
        .title = "Minecode",
        .width = 960.0,
        .height = 640.0,
        .cell_width_px = 8.0,
        .cell_height_px = 16.0,
    });
    defer host.destroy();
    try gui_host.initGuiDocument(host.document(), gui_host.DefaultFontSizePx, .{ .r = 30, .g = 30, .b = 33 });

    const workbench = try desktop_main.startWorkbenchWithOptions(allocator, io, host.window(), &.{}, null, .{
        .pty_host = false,
        .watch_user_files = false,
    });
    defer workbench.deinit();

    const native = workbench.native_window.?;
    var gui_loop = gui_host.GuiHostLoop(ui.HeadlessPlatform).init(workbench, host, &native.shutdown.requested);
    try gui_loop.attach(null);
    defer gui_loop.deinit();

    try gui_loop.renderFrame();
    try std.testing.expectEqual(@as(usize, 1), host.renderer.submitted_frames);
    try std.testing.expect(host.renderer.last_command_count > 0);
    try std.testing.expect(workbench.part.cell_borders);
    try std.testing.expectEqual(@as(usize, 0), workbench.part.activeView().?.rect.y.snap());
    try std.testing.expectEqual(@as(usize, 120), workbench.cols);
    try std.testing.expectEqual(@as(usize, 40), workbench.rows);

    // Resize updates viewport, renderer, and workbench grid without touching TUI Frame.
    const resized = ui.ViewportMetrics.gui(1200.0, 800.0, 2.0, 8.0, 16.0);
    host.dispatchOsEvent(.{ .resize = resized });
    try std.testing.expectEqual(@as(usize, 150), workbench.cols);
    try std.testing.expectEqual(@as(usize, 50), workbench.rows);
    try std.testing.expectEqual(@as(u32, 2400), host.renderer.width_px);
    try std.testing.expectEqual(@as(u32, 1600), host.renderer.height_px);

    // Close request executes workbench.action.quit and stops cleanly when nothing is dirty.
    host.dispatchOsEvent(.close_requested);
    try std.testing.expect(native.shutdown.requested);
    try std.testing.expect(host.closed);
}

test "guiHost: native clipboard transport and macOS Cmd keybindings" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const Host = ui.GuiHost(ui.HeadlessPlatform);
    const host = try Host.create(allocator, .{ .width = 800.0, .height = 600.0 });
    defer host.destroy();
    try gui_host.initGuiDocument(host.document(), gui_host.DefaultFontSizePx, .{ .r = 30, .g = 30, .b = 33 });

    const workbench = try desktop_main.startWorkbenchWithOptions(allocator, io, host.window(), &.{}, null, .{
        .pty_host = false,
        .watch_user_files = false,
    });
    defer workbench.deinit();

    const native = workbench.native_window.?;
    var gui_loop = gui_host.GuiHostLoop(ui.HeadlessPlatform).init(workbench, host, &native.shutdown.requested);
    try gui_loop.attach(null);
    defer gui_loop.deinit();

    // ClipboardService writes/reads through the native GUI clipboard transport.
    try workbench.clipboard_api.writeText("gui-clipboard-value");
    try std.testing.expectEqualStrings("gui-clipboard-value", host.app.clipboard.?);
    try host.clipboardWrite("from-os-pasteboard");
    const pasted = try workbench.clipboard_api.readText(allocator);
    defer allocator.free(pasted);
    try std.testing.expectEqualStrings("from-os-pasteboard", pasted);

    // Terminal readiness is attached to the GUI FdWatcher.
    try std.testing.expect(workbench.terminal_controller.readiness != null);
    try std.testing.expectEqual(@as(*anyopaque, &host.app), workbench.terminal_controller.readiness.?.loop.context);

    // StandardKeyboardEvent maps Cmd (meta) to CtrlCmd on Macintosh GUI.
    const kb_event = @import("../../../base/browser/keyboardEvent.zig");
    const key_codes = @import("../../../base/common/keyCodes.zig");
    const cmd_p = ui.KeyEvent{
        .key = .{ .char = 'p' },
        .mods = .{ .meta = true },
    };
    const mac_ev = kb_event.StandardKeyboardEvent.initForOs(cmd_p.asKeyboardEvent(), .Macintosh);
    try std.testing.expect(mac_ev.equals(key_codes.KeyMod.CtrlCmd | @backingInt(key_codes.KeyCode.KeyP)));
    const linux_ev = kb_event.StandardKeyboardEvent.initForOs(cmd_p.asKeyboardEvent(), .Linux);
    try std.testing.expect(linux_ev.equals(key_codes.KeyMod.WinCtrl | @backingInt(key_codes.KeyCode.KeyP)));

    // KeybindingService in Macintosh mode dispatches CtrlCmd rules via Cmd (meta).
    const keybinding_service = @import("../../services/keybinding/browser/keybindingService.zig");
    const registry_mod = @import("../../../platform/keybinding/common/keybindingsRegistry.zig");
    const Probe = struct {
        ran: bool = false,
        fn exec(ctx: *anyopaque, id: []const u8) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (std.mem.eql(u8, id, "test.cmd")) self.ran = true;
        }
    };
    var probe = Probe{};
    const rules = [_]registry_mod.IKeybindingRule{.{
        .id = "test.cmd",
        .weight = 200,
        .bindings = .{ .primary = key_codes.KeyMod.CtrlCmd | @backingInt(key_codes.KeyCode.KeyP) },
    }};
    const svc = try keybinding_service.KeybindingService.initWithOptions(allocator, .{
        .rules = &rules,
        .executor = .{ .context = &probe, .execute = Probe.exec },
        .os = .Macintosh,
    });
    defer svc.deinit();
    try std.testing.expect(svc.dispatch(cmd_p));
    try std.testing.expect(probe.ran);
}

test "guiHost: editor IME composition commits cleanly in one undo step" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const Host = ui.GuiHost(ui.HeadlessPlatform);
    const host = try Host.create(allocator, .{ .width = 800.0, .height = 600.0 });
    defer host.destroy();
    try gui_host.initGuiDocument(host.document(), gui_host.DefaultFontSizePx, .{ .r = 30, .g = 30, .b = 33 });

    const workbench = try desktop_main.startWorkbenchWithOptions(allocator, io, host.window(), &.{}, null, .{
        .pty_host = false,
        .watch_user_files = false,
    });
    defer workbench.deinit();

    try workbench.commands.execute("workbench.action.files.newUntitledFile");
    const native = workbench.native_window.?;
    var gui_loop = gui_host.GuiHostLoop(ui.HeadlessPlatform).init(workbench, host, &native.shutdown.requested);
    try gui_loop.attach(null);
    defer gui_loop.deinit();

    try gui_loop.renderFrame();
    const tab = workbench.activeTab().?;
    try std.testing.expect(tab.editor.hasTextFocus());

    // Simulate macOS Pinyin IME: start -> "ni" -> "nihao" -> commit "你好".
    host.dispatchOsEvent(.{ .composition = .{ .kind = .start } });
    host.dispatchOsEvent(.{ .composition = .{ .kind = .update, .data = "ni" } });
    {
        var line = try tab.editor.model.getLineContent(1);
        defer line.deinit();
        try std.testing.expectEqualStrings("ni", line.items);
    }
    host.dispatchOsEvent(.{ .composition = .{ .kind = .update, .data = "nihao" } });
    {
        var line = try tab.editor.model.getLineContent(1);
        defer line.deinit();
        try std.testing.expectEqualStrings("nihao", line.items);
    }
    host.dispatchOsEvent(.{ .composition = .{ .kind = .end, .data = "你好" } });
    {
        var line = try tab.editor.model.getLineContent(1);
        defer line.deinit();
        try std.testing.expectEqualStrings("你好", line.items);
    }
    try std.testing.expect(!tab.editor.composition_in_progress);

    // One undo reverts the entire composition session.
    try tab.editor.undo();
    {
        var line = try tab.editor.model.getLineContent(1);
        defer line.deinit();
        try std.testing.expectEqualStrings("", line.items);
    }
}

test "guiHost: ImagePreviewPane renders GUI image node without kitty runtime" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const ImagePreviewPane = @import("../../contrib/mediaPreview/browser/imagePreviewPane.zig").ImagePreviewPane;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // Minimal valid 1x1 RGBA PNG.
    const png_1x1 = [_]u8{
        0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a, 0x00, 0x00, 0x00, 0x0d,
        0x49, 0x48, 0x44, 0x52, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01,
        0x08, 0x06, 0x00, 0x00, 0x00, 0x1f, 0x15, 0xc4, 0x89, 0x00, 0x00, 0x00,
        0x0d, 0x49, 0x44, 0x41, 0x54, 0x78, 0x9c, 0x63, 0xf8, 0xcf, 0xc0, 0xf0,
        0x1f, 0x00, 0x05, 0x00, 0x01, 0xff, 0x89, 0x99, 0x3d, 0x1d, 0x00, 0x00,
        0x00, 0x00, 0x49, 0x45, 0x4e, 0x44, 0xae, 0x42, 0x60, 0x82,
    };
    try tmp.dir.writeFile(io, .{ .sub_path = "dot.png", .data = &png_1x1 });
    const path = try tmp.dir.realPathFileAlloc(io, "dot.png", allocator);
    defer allocator.free(path);

    const Host = ui.GuiHost(ui.HeadlessPlatform);
    const host = try Host.create(allocator, .{ .width = 640.0, .height = 480.0 });
    defer host.destroy();
    try gui_host.initGuiDocument(host.document(), gui_host.DefaultFontSizePx, .{ .r = 30, .g = 30, .b = 33 });

    // Kitty runtime stays disabled (default `.none`); GUI ImageSink drives images.
    var disabled_kitty = ui.image.Runtime.init(allocator);
    defer disabled_kitty.deinit();
    try std.testing.expect(!disabled_kitty.enabled());

    const pane = try ImagePreviewPane.init(allocator, io, &disabled_kitty, path);
    defer pane.deinit();
    try pane.body.mount(host.document().root.?);
    try pane.paint(0, 0, 40, 20);

    const list = try host.renderFrame();
    var saw_image = false;
    for (list.items()) |cmd| {
        if (cmd == .draw_image) saw_image = true;
    }
    try std.testing.expect(saw_image);
}

test "guiHost: menu commands, window title sync, and dynamic font metrics" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const Host = ui.GuiHost(ui.HeadlessPlatform);
    const host = try Host.create(allocator, .{
        .width = 960.0,
        .height = 640.0,
        .cell_width_px = 8.0,
        .cell_height_px = 16.0,
    });
    defer host.destroy();
    try gui_host.initGuiDocument(host.document(), gui_host.DefaultFontSizePx, .{ .r = 30, .g = 30, .b = 33 });

    const workbench = try desktop_main.startWorkbenchWithOptions(allocator, io, host.window(), &.{}, null, .{
        .pty_host = false,
        .watch_user_files = false,
    });
    defer workbench.deinit();

    const native = workbench.native_window.?;
    var gui_loop = gui_host.GuiHostLoop(ui.HeadlessPlatform).init(workbench, host, &native.shutdown.requested);
    try gui_loop.attach(null);
    defer gui_loop.deinit();

    try std.testing.expect(host.app.menu_installed);
    try std.testing.expectEqualStrings("Minecode", host.native_window.title);

    // Menu command 10 (File -> New File) opens an untitled editor and updates title.
    host.dispatchOsEvent(.{ .menu_command = 10 });
    try std.testing.expectEqual(@as(usize, 1), workbench.tabCount());
    try std.testing.expect(std.mem.indexOf(u8, host.native_window.title, "Untitled-1") != null);

    // Increasing monospace font size reduces available cols/rows and reflows layout.
    const cols_before = workbench.cols;
    const rows_before = workbench.rows;
    gui_loop.applyMonospaceFont(.monospace, 24.0);
    try std.testing.expect(workbench.cols < cols_before);
    try std.testing.expect(workbench.rows < rows_before);

    // Dual-font split: workbench chrome uses proportional `.system_ui` while
    // `.monaco-editor` uses the configured monospace font size, and floating
    // surfaces receive GUI corner radii + elevation shadows.
    const workbench_css = @import("../../browser/workbenchCss.zig");
    const editor_css = @import("../../../editor/browser/editorCss.zig");
    const quick_input_css = @import("../../../platform/quickinput/browser/media/quickInput_css.zig");
    const wb_style = host.document().classStyle(@backingInt(workbench_css.workbench.Class.monaco_workbench)).?;
    try std.testing.expectEqual(ui.FontFamilyId.system_ui, wb_style.font_family.?);
    const ed_style = host.document().classStyle(@backingInt(editor_css.code_editor.Class.monaco_editor)).?;
    try std.testing.expectEqual(ui.FontFamilyId.monospace, ed_style.font_family.?);
    try std.testing.expectApproxEqAbs(@as(f32, 24.0), ed_style.font_size.?, 0.01);
    const hover_style = host.document().classStyle(@backingInt(editor_css.hover_widget.Class.monaco_hover)).?;
    try std.testing.expect(hover_style.box_shadow != null);
    try std.testing.expect(hover_style.border_radius != null);
    const qi_style = host.document().classStyle(@backingInt(quick_input_css.Class.widget)).?;
    try std.testing.expect(qi_style.box_shadow != null);
    try std.testing.expect(qi_style.border_radius != null);
}

test "guiHost: editor indent guides render as 1px CSS borders instead of box-drawing glyphs" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const Host = ui.GuiHost(ui.HeadlessPlatform);
    const host = try Host.create(allocator, .{ .width = 800.0, .height = 480.0 });
    defer host.destroy();
    try gui_host.initGuiDocument(host.document(), gui_host.DefaultFontSizePx, .{ .r = 30, .g = 30, .b = 33 });

    const workbench = try desktop_main.startWorkbenchWithOptions(allocator, io, host.window(), &.{}, null, .{
        .pty_host = false,
        .watch_user_files = false,
    });
    defer workbench.deinit();

    try workbench.commands.execute("workbench.action.files.newUntitledFile");
    const native = workbench.native_window.?;
    var gui_loop = gui_host.GuiHostLoop(ui.HeadlessPlatform).init(workbench, host, &native.shutdown.requested);
    try gui_loop.attach(null);
    defer gui_loop.deinit();

    const tab = workbench.activeTab().?;
    try tab.editor.insertText("fn main() {\n    const x = 1;\n}\n");
    try gui_loop.renderFrame();
    const list = try host.renderFrame();
    var saw_css_guide = false;
    var saw_pipe_glyph = false;
    for (list.items()) |cmd| {
        switch (cmd) {
            .stroke_border => |b| {
                if (b.widths.left.toFloat() >= 0.9 and @abs(b.rect.floatW() - 1.0) <= 0.5) {
                    saw_css_guide = true;
                }
            },
            .draw_text => |t| {
                if (std.mem.indexOf(u8, t.text, "\u{2502}") != null) saw_pipe_glyph = true;
            },
            else => {},
        }
    }
    try std.testing.expect(saw_css_guide);
    try std.testing.expect(!saw_pipe_glyph);
    // Activity bar, tabs, and statusbar codicons render as SVG images in GUI mode.
    try std.testing.expect(list.countKind(.draw_image) > 0);

    // Status bar is full-width with 1px top border and 12px UI font in GUI mode.
    const sb_root = workbench.statusbar.main_part.element.?;
    const sb_style = sb_root.style();
    try std.testing.expectEqual(@as(?f32, 12.0), sb_style.font_size);
    try std.testing.expect(sb_style.border != null and sb_style.border.?.top.? == 1.0);
    try std.testing.expectApproxEqAbs(@as(f64, 800.0), sb_root.boundingRect().floatW(), 1.0);
}
