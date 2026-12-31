//! Interactive native context-menu example.
//!
//! The menu is not a DOM node: it paints over the scene and the host routes
//! keys/mouse to it while it is open. The scene mirrors the VS Code Search
//! context menu from the reference screenshots.
//!
//! Run with `cd ui && zig build example-context-menu`.
//! `m`, the `...` button, or Enter/Space on it opens the menu. Arrow keys
//! navigate, Right/Enter opens a submenu, Escape closes one level and then the
//! menu. Ctrl-Q quits.

const std = @import("std");
const ui = @import("ui");
const common = @import("common.zig");

const Allocator = std.mem.Allocator;

const background = common.rgb(30, 30, 30);
const chrome = common.rgb(37, 37, 38);
const panel_background = common.rgb(37, 37, 38);
const foreground = common.rgb(204, 204, 204);
const dim = common.rgb(140, 140, 150);
const accent = common.rgb(230, 200, 120);
const button_background = common.rgb(61, 61, 66);
const button_foreground = common.rgb(255, 255, 255);

const Choice = struct {
    app: *App,
    label: []const u8,
};

const App = struct {
    allocator: Allocator,
    menu: ?*ui.ContextMenu = null,
    button: ?*ui.Node = null,
    status: ?*ui.Node = null,
    choices: [14]Choice = undefined,

    fn initChoices(self: *App) void {
        self.choices = .{
            .{ .app = self, .label = "View as Tree" },
            .{ .app = self, .label = "Pull" },
            .{ .app = self, .label = "Push" },
            .{ .app = self, .label = "Clone" },
            .{ .app = self, .label = "Fetch" },
            .{ .app = self, .label = "Commit" },
            .{ .app = self, .label = "Changes" },
            .{ .app = self, .label = "Branch" },
            .{ .app = self, .label = "Show Git Output" },
            .{ .app = self, .label = "View as List" },
            .{ .app = self, .label = "View as Tree" },
            .{ .app = self, .label = "Sort Changes by Name" },
            .{ .app = self, .label = "Sort Changes by Path" },
            .{ .app = self, .label = "Sort Changes by Status" },
        };
    }

    fn destroyMenu(self: *App) void {
        if (self.menu) |menu| menu.deinit();
        self.menu = null;
    }

    fn openMenu(self: *App) void {
        self.openMenuAt(null);
    }

    fn openMenuAt(self: *App, click_px: ?ui.contextmenu.Options.AnchorPx) void {
        self.destroyMenu();
        const button = self.button orelse return;
        const doc = button.ownerDocument();
        const is_gui = doc.viewport.mode == .gui;
        const rect = button.boundingRect();
        var x = ui.cell.snap(rect.floatX());
        var y = ui.cell.snap(rect.floatY() + rect.floatH());
        if (rect.floatW() <= 0 or rect.floatH() <= 0) {
            x = 2;
            y = 5;
        }
        const anchor_px: ?ui.contextmenu.Options.AnchorPx = if (is_gui)
            (click_px orelse .{
                .x = @floatCast(rect.floatX()),
                .y = @floatCast(rect.floatBottom() + 4.0),
            })
        else
            null;

        const submenu = [_]ui.ContextMenuItem{
            .{
                .label = "View as List",
                .type = .checkbox,
                .checked = true,
                .click = .{ .context = &self.choices[9], .callback = onItemClick },
            },
            .{
                .label = "View as Tree",
                .click = .{ .context = &self.choices[10], .callback = onItemClick },
            },
            .{ .type = .separator },
            .{
                .label = "Sort Changes by Name",
                .click = .{ .context = &self.choices[11], .callback = onItemClick },
            },
            .{
                .label = "Sort Changes by Path",
                .type = .checkbox,
                .checked = true,
                .click = .{ .context = &self.choices[12], .callback = onItemClick },
            },
            .{
                .label = "Sort Changes by Status",
                .click = .{ .context = &self.choices[13], .callback = onItemClick },
            },
        };

        const items = [_]ui.ContextMenuItem{
            .{
                .label = "View as Tree",
                .click = .{ .context = &self.choices[0], .callback = onItemClick },
            },
            .{
                .label = "View & Sort",
                .type = .submenu,
                .submenu = &submenu,
            },
            .{ .type = .separator },
            .{
                .label = "Pull",
                .accelerator = "Ctrl+P",
                .click = .{ .context = &self.choices[1], .callback = onItemClick },
            },
            .{
                .label = "Push",
                .accelerator = "Ctrl+Shift+P",
                .click = .{ .context = &self.choices[2], .callback = onItemClick },
            },
            .{ .label = "Clone", .enabled = false },
            .{
                .label = "Fetch",
                .click = .{ .context = &self.choices[4], .callback = onItemClick },
            },
            .{ .type = .separator },
            .{
                .label = "Commit",
                .click = .{ .context = &self.choices[5], .callback = onItemClick },
            },
            .{
                .label = "Changes",
                .type = .checkbox,
                .checked = true,
                .click = .{ .context = &self.choices[6], .callback = onItemClick },
            },
            .{
                .label = "Branch",
                .click = .{ .context = &self.choices[7], .callback = onItemClick },
            },
            .{
                .label = "Show Git Output",
                .click = .{ .context = &self.choices[8], .callback = onItemClick },
            },
        };

        self.menu = ui.contextmenu.popup(
            self.allocator,
            &items,
            .{
                .x = x,
                .y = y,
                .anchor_px = anchor_px,
                .min_width = 24,
                .max_width = 48,
            },
            .{ .context = self, .callback = onHide },
        ) catch null;
        if (is_gui) {
            if (self.menu) |menu| {
                menu.mount(doc) catch {};
                if (doc.defaultView()) |win| win.requestPresentation();
            }
        }
    }
};

fn onItemClick(context: ?*anyopaque, event: ui.ContextMenuEvent) void {
    const choice: *Choice = @ptrCast(@alignCast(context orelse return));
    if (choice.app.status) |status_node| {
        var buffer: [160]u8 = undefined;
        const suffix = if (event.ctrl_key)
            " (Ctrl)"
        else if (event.shift_key)
            " (Shift)"
        else
            "";
        const text = std.fmt.bufPrint(&buffer, "Selected: {s}{s}", .{ choice.label, suffix }) catch return;
        status_node.setTextContent(text) catch {};
    }
}

fn onHide(context: ?*anyopaque) void {
    const app: *App = @ptrCast(@alignCast(context orelse return));
    if (app.status) |status_node| {
        status_node.setTextContent("Menu closed") catch {};
    }
}

fn paintOverlay(context: ?*anyopaque, grid: *ui.CellGrid) void {
    const app: *App = @ptrCast(@alignCast(context orelse return));
    const menu = app.menu orelse return;
    if (!menu.isOpen()) return;
    menu.renderWithBorderCapabilities(grid, .{});
}

fn keyOverlay(context: ?*anyopaque, event: *ui.KeyEvent) bool {
    const app: *App = @ptrCast(@alignCast(context orelse return false));
    const menu = app.menu orelse return false;
    if (!menu.isOpen()) {
        app.destroyMenu();
        return false;
    }
    _ = menu.handleKey(event);
    if (!menu.isOpen()) app.destroyMenu();
    return true;
}

fn mouseOverlay(context: ?*anyopaque, event: *ui.MouseEvent) bool {
    const app: *App = @ptrCast(@alignCast(context orelse return false));
    const menu = app.menu orelse return false;
    if (!menu.isOpen()) {
        app.destroyMenu();
        return false;
    }
    _ = menu.handleMouse(event);
    if (!menu.isOpen()) app.destroyMenu();
    return true;
}

fn onButtonClick(context: ?*anyopaque, event: *ui.MouseEvent) void {
    if (event.button != .left) return;
    const app: *App = @ptrCast(@alignCast(context orelse return));
    if (app.menu == null) app.openMenu();
    event.stopPropagation();
    event.preventDefault();
}

fn onButtonKey(context: ?*anyopaque, event: *ui.KeyEvent) void {
    const app: *App = @ptrCast(@alignCast(context orelse return));
    if (app.menu != null) return;
    if (!isActivationKey(event)) return;
    app.openMenu();
    event.stopPropagation();
    event.preventDefault();
}

fn onRootMouseDown(context: ?*anyopaque, event: *ui.MouseEvent) void {
    if (event.button != .right) return;
    const app: *App = @ptrCast(@alignCast(context orelse return));
    if (event.has_client_coords) {
        app.openMenuAt(.{ .x = event.client_x, .y = event.client_y });
    } else {
        app.openMenu();
    }
    event.stopPropagation();
    event.preventDefault();
}

fn onRootKey(context: ?*anyopaque, event: *ui.KeyEvent) void {
    const app: *App = @ptrCast(@alignCast(context orelse return));
    if (app.menu != null) return;
    const is_menu_key = switch (event.key) {
        .char => |ch| ch == 'm',
        .text => |text| std.mem.eql(u8, text, "m"),
        else => false,
    };
    if (!is_menu_key or event.mods.ctrl or event.mods.alt) return;
    app.openMenu();
    event.stopPropagation();
    event.preventDefault();
}

fn isActivationKey(event: *const ui.KeyEvent) bool {
    return switch (event.key) {
        .enter => true,
        .char => |ch| ch == ' ',
        .text => |text| std.mem.eql(u8, text, " "),
        else => false,
    };
}

pub fn main(init: std.process.Init) !void {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    const example = try contextMenuExample(allocator);
    defer if (example.deinit) |deinit| deinit(example.context);
    try common.runInteractive(allocator, init.io, example);
}

pub fn contextMenuExample(allocator: Allocator) !common.Example {
    const app = try allocator.create(App);
    errdefer allocator.destroy(app);
    app.* = .{ .allocator = allocator };
    app.initChoices();

    return .{
        .title = "context menu",
        .context = app,
        .build = build,
        .deinit = galleryDeinit,
        .wants_keys = true,
        .overlay = .{
            .context = app,
            .paint = paintOverlay,
            .key_down = keyOverlay,
            .mouse = mouseOverlay,
        },
    };
}

fn galleryDeinit(context: ?*anyopaque) void {
    const app: *App = @ptrCast(@alignCast(context orelse return));
    const allocator = app.allocator;
    app.destroyMenu();
    allocator.destroy(app);
}

fn build(
    context: ?*anyopaque,
    doc: *ui.Document,
    parent: *ui.Node,
    size: common.Size,
) !void {
    const app: *App = @ptrCast(@alignCast(context orelse return));
    app.destroyMenu();
    app.button = null;
    app.status = null;

    if (doc.viewport.mode == .gui) {
        try buildGui(app, doc, parent);
        return;
    }

    const root = try common.addBox(doc, parent, .{
        .position = .absolute,
        .left = .{ .cells = 0 },
        .top = .{ .cells = 0 },
        .width = .{ .percent = 100 },
        .height = .{ .percent = 100 },
        .background = background,
        .overflow = .hidden,
    });
    try root.addEventListener(.{ .context = app, .key_down = onRootKey, .mouse_down = onRootMouseDown });

    _ = try common.addBox(doc, root, .{
        .position = .absolute,
        .left = .{ .cells = 0 },
        .top = .{ .cells = 0 },
        .width = .{ .percent = 100 },
        .height = .{ .cells = 1 },
        .background = chrome,
    });
    _ = try common.addLabel(doc, root, " Search: test   ×", .{
        .position = .absolute,
        .left = .{ .cells = 2 },
        .top = .{ .cells = 0 },
        .width = .{ .cells = @floatFromInt(size.width -| 4) },
        .height = .{ .cells = 1 },
        .overflow = .hidden,
    }, .{ .color = foreground });

    const is_gui = doc.viewport.mode == .gui;
    const button = try common.addBox(doc, root, if (is_gui) ui.Style{
        .position = .absolute,
        .left = .{ .cells = 2 },
        .top = .{ .cells = 2 },
        .width = .{ .px = 38 },
        .height = .{ .px = 26 },
        .display = .flex,
        .align_items = .center,
        .justify_content = .center,
        .border = ui.EdgeDecl.allPx(1),
        .border_color = common.rgb(86, 86, 98),
        .border_radius = ui.style.CornerRadiiDecl.all(6),
        .background = button_background,
        .pointer = .pointer,
    } else ui.Style{
        .position = .absolute,
        .left = .{ .cells = 2 },
        .top = .{ .cells = 2 },
        .width = .{ .cells = 3 },
        .height = .{ .cells = 1 },
        .background = button_background,
        .pointer = .pointer,
    });
    button.setFocusable(true);
    try button.setTabIndex(0);
    _ = try common.addText(doc, button, "...", .{
        .color = button_foreground,
        .bold = true,
    });
    try button.addEventListener(.{
        .context = app,
        .click = onButtonClick,
        .key_down = onButtonKey,
    });
    app.button = button;

    if (size.height >= 12 and size.width > 20) {
        const panel_width = @min(size.width -| 4, 62);
        const panel_height = @min(size.height -| 10, 12);
        const panel = try common.addBox(doc, root, .{
            .position = .absolute,
            .left = .{ .cells = 2 },
            .top = .{ .cells = 4 },
            .width = .{ .cells = @floatFromInt(panel_width) },
            .height = .{ .cells = @floatFromInt(panel_height) },
            .padding = ui.EdgeDecl.all(1),
            .border = ui.EdgeDecl.all(1),
            .border_style = .rounded,
            .border_color = common.rgb(69, 69, 69),
            .background = panel_background,
            .overflow = .hidden,
        });
        _ = try common.addLabel(doc, panel, "test — 7 files", .{
            .position = .absolute,
            .left = .{ .cells = 1 },
            .top = .{ .cells = 0 },
            .width = .{ .cells = @floatFromInt(panel_width -| 4) },
            .height = .{ .cells = 1 },
            .overflow = .hidden,
        }, .{ .color = accent, .bold = true });
        const rows = [_][]const u8{
            "http-proxy.js:",
            "  84  let path",
            "index.ts:",
            "  12  export const",
            "contextmenu.zig:",
            "  1  const std = @import",
        };
        for (rows, 0..) |line, index| {
            _ = try common.addLabel(doc, panel, line, .{
                .position = .absolute,
                .left = .{ .cells = 1 },
                .top = .{ .cells = @floatFromInt(2 + index) },
                .width = .{ .cells = @floatFromInt(panel_width -| 4) },
                .height = .{ .cells = 1 },
                .overflow = .hidden,
            }, .{ .color = if (std.mem.endsWith(u8, line, ":")) foreground else dim });
        }
    }

    if (size.height >= 3) {
        const status = try common.addBox(doc, root, .{
            .position = .absolute,
            .left = .{ .cells = 2 },
            .top = .{ .cells = @floatFromInt(size.height - 2) },
            .width = .{ .cells = @floatFromInt(size.width -| 4) },
            .height = .{ .cells = 1 },
            .overflow = .hidden,
        });
        app.status = try common.addText(doc, status, "Selected: none", .{
            .color = accent,
            .bold = true,
        });

        const hint = if (is_gui)
            "right-click / m / ... menu   ↑↓  →  ←  enter  esc   Cmd+Q quit"
        else
            "m / ... menu   ↑↓  →  ←  enter  esc   Ctrl-Q quit";
        _ = try common.addLabel(doc, root, hint, .{
            .position = .absolute,
            .left = .{ .cells = 2 },
            .top = .{ .cells = @floatFromInt(size.height - 1) },
            .width = .{ .cells = @floatFromInt(size.width -| 4) },
            .height = .{ .cells = 1 },
            .overflow = .hidden,
        }, .{ .color = dim });
    }

    _ = button.focus();
}

fn buildGui(
    app: *App,
    doc: *ui.Document,
    parent: *ui.Node,
) !void {
    const in_gallery = parent.getAttribute("data-gallery-chrome") != null;
    const gui_bg = common.rgb(18, 18, 22);
    const gui_card_bg = common.rgb(24, 24, 30);
    const gui_border = common.rgb(46, 46, 56);
    const gui_divider = common.rgb(42, 42, 52);
    const gui_surface = common.rgb(28, 28, 36);
    const gui_text = common.rgb(232, 234, 244);
    const gui_muted = common.rgb(148, 152, 170);
    const gui_accent = common.rgb(86, 156, 246);

    const root = try common.addBox(doc, parent, .{
        .position = .absolute,
        .left = .{ .px = 0 },
        .top = .{ .px = 0 },
        .width = .{ .percent = 100 },
        .height = .{ .percent = 100 },
        .display = .flex,
        .flex_direction = .column,
        .background = gui_bg,
        .font_family = .system_ui,
        .font_size = 13.5,
        .overflow = .hidden,
    });
    try root.addEventListener(.{ .context = app, .key_down = onRootKey, .mouse_down = onRootMouseDown });

    const page = try common.addBox(doc, root, .{
        .display = .flex,
        .flex_direction = .column,
        .flex_grow = 1,
        .padding = .{ .top = if (in_gallery) 20 else 24, .right = 28, .bottom = 20, .left = 28, .unit = .px },
        .overflow = .hidden,
    });

    if (!in_gallery) {
        const title = try doc.createElement(.h1);
        try title.setStyle(.{
            .margin = .{ .bottom = .{ .px = 4 } },
            .color = common.rgb(242, 242, 248),
            .font_family = .system_ui,
            .flex_shrink = 0,
        });
        _ = try title.appendText("Context Menu");
        _ = try page.appendChild(title);

        const sub = try doc.createElement(.h3);
        try sub.setStyle(.{
            .margin = .{ .bottom = .{ .px = 16 } },
            .color = gui_muted,
            .font_family = .system_ui,
            .font_size = 13.5,
            .font_weight = .normal,
            .bold = false,
            .flex_shrink = 0,
        });
        _ = try sub.appendText("Native-styled popup menus, submenus, and shortcuts");
        _ = try page.appendChild(sub);
    }

    const card = try common.addBox(doc, page, .{
        .display = .flex,
        .flex_direction = .column,
        .max_width = .{ .px = 580 },
        .padding = .{ .top = 18, .right = 20, .bottom = 18, .left = 20, .unit = .px },
        .border = ui.EdgeDecl.allPx(1),
        .border_style = .rounded,
        .border_color = gui_border,
        .border_radius = ui.style.CornerRadiiDecl.all(10),
        .box_shadow = .{
            .offset_y = 4.0,
            .blur_radius = 18.0,
            .color = .{ .r = 0, .g = 0, .b = 0, .a = 90 },
        },
        .background = gui_card_bg,
        .flex_shrink = 0,
    });

    const toolbar = try common.addBox(doc, card, .{
        .display = .flex,
        .flex_direction = .row,
        .align_items = .center,
        .justify_content = .space_between,
        .margin = .{ .bottom = .{ .px = 14 } },
        .flex_shrink = 0,
    });
    _ = try common.addText(doc, toolbar, "Right-click anywhere or open from the button", .{
        .color = gui_text,
    });

    const button = try common.addBox(doc, toolbar, .{
        .padding = .{ .top = 5, .right = 12, .bottom = 5, .left = 12, .unit = .px },
        .display = .flex,
        .align_items = .center,
        .justify_content = .center,
        .border = ui.EdgeDecl.allPx(1),
        .border_color = common.rgb(72, 74, 88),
        .border_radius = ui.style.CornerRadiiDecl.all(6),
        .background = common.rgb(36, 37, 48),
        .font_family = .system_ui,
        .font_size = 13.0,
        .pointer = .pointer,
        .flex_shrink = 0,
    });
    button.setFocusable(true);
    try button.setTabIndex(0);
    _ = try common.addText(doc, button, "Actions  ···", .{
        .color = gui_text,
        .bold = true,
        .white_space = .nowrap,
    });
    try button.addEventListener(.{
        .context = app,
        .click = onButtonClick,
        .key_down = onButtonKey,
    });
    app.button = button;

    const target_area = try common.addBox(doc, card, .{
        .height = .{ .px = 180 },
        .display = .flex,
        .flex_direction = .column,
        .align_items = .center,
        .justify_content = .center,
        .gap = ui.GapDecl.allPx(6),
        .border = ui.EdgeDecl.allPx(1),
        .border_style = .dashed,
        .border_color = common.rgb(60, 62, 76),
        .border_radius = ui.style.CornerRadiiDecl.all(8),
        .background = gui_surface,
        .flex_shrink = 0,
    });
    _ = try common.addText(doc, target_area, "Right-click anywhere in this area", .{
        .color = gui_muted,
    });
    const status_box = try common.addBox(doc, target_area, .{
        .font_family = .system_ui,
        .font_size = 12.5,
        .flex_shrink = 0,
    });
    app.status = try common.addText(doc, status_box, "Selected: none", .{
        .color = gui_accent,
        .bold = true,
    });

    const status_bar = try common.addBox(doc, root, .{
        .height = .{ .px = 28 },
        .display = .flex,
        .flex_direction = .row,
        .align_items = .center,
        .padding = .{ .left = 16, .right = 16, .unit = .px },
        .border = .{ .top = 1, .unit = .px },
        .border_color = gui_divider,
        .background = common.rgb(22, 22, 28),
        .font_family = .system_ui,
        .font_size = 12.0,
        .flex_shrink = 0,
    });
    _ = try common.addText(doc, status_bar, "Right-click / m / Actions button  ·  ↑↓ → ← navigate  ·  Enter select  ·  Esc close", .{
        .color = common.rgb(164, 164, 180),
        .white_space = .nowrap,
    });

    _ = button.focus();
}
