//! Fullscreen gallery for the UI examples: a side navigation list on the left
//! and the selected example in the content area. Up/Down (and PageUp/PageDown,
//! Home/End) change the selection; hover/click a sidebar item; wheel moves the
//! selection. Mouse events over the content go to the example.
//!
//! Run with `cd ui && zig build examples`.

const std = @import("std");
const ui = @import("ui");
const common = @import("common.zig");

const hello = @import("hello.zig");
const list = @import("list.zig");
const icons = @import("icons.zig");
const layout = @import("layout.zig");
const flex = @import("flex.zig");
const flex_toolbar = @import("flex_toolbar.zig");
const flex_cards = @import("flex_cards.zig");
const flex_columns = @import("flex_columns.zig");
const flex_reverse = @import("flex_reverse.zig");
const width_bounds = @import("width_bounds.zig");
const flex_bounds = @import("flex_bounds.zig");
const overflow = @import("overflow.zig");
const wrap = @import("wrap.zig");
const borders = @import("borders.zig");
const table = @import("table.zig");
const markdown = @import("markdown.zig");
const image = @import("image.zig");
const tree = @import("tree.zig");
const styling = @import("styling.zig");
const css = @import("css.zig");
const focus = @import("focus.zig");
const mouse = @import("mouse.zig");
const mouse_events = @import("mouse_events.zig");
const todo = @import("todo.zig");
const inputbox = @import("inputbox.zig");
const context_menu = @import("context_menu.zig");
const select = @import("select.zig");
const spinner = @import("spinner.zig");

const sidebar_width = 16;
const items_top = 2;
const Allocator = std.mem.Allocator;

const Entry = struct {
    title: []const u8,
    open: *const fn (Allocator) anyerror!common.Example,
};

const entries = [_]Entry{
    .{ .title = "hello", .open = hello.helloExample },
    .{ .title = "list", .open = list.listExample },
    .{ .title = "icons", .open = icons.iconsExample },
    .{ .title = "layout", .open = layout.layoutExample },
    .{ .title = "flex", .open = flex.flexExample },
    .{ .title = "flex toolbar", .open = flex_toolbar.flexToolbarExample },
    .{ .title = "flex cards", .open = flex_cards.flexCardsExample },
    .{ .title = "flex columns", .open = flex_columns.flexColumnsExample },
    .{ .title = "flex reverse", .open = flex_reverse.flexReverseExample },
    .{ .title = "width bounds", .open = width_bounds.widthBoundsExample },
    .{ .title = "flex bounds", .open = flex_bounds.flexBoundsExample },
    .{ .title = "overflow", .open = overflow.overflowExample },
    .{ .title = "wrap", .open = wrap.wrapExample },
    .{ .title = "borders", .open = borders.bordersExample },
    .{ .title = "table", .open = table.tableExample },
    .{ .title = "markdown", .open = markdown.markdownExample },
    .{ .title = "image", .open = image.imageExample },
    .{ .title = "tree", .open = tree.treeExample },
    .{ .title = "styling", .open = styling.stylingExample },
    .{ .title = "css", .open = css.cssExample },
    .{ .title = "focus", .open = focus.focusExample },
    .{ .title = "mouse", .open = mouse.mouseExample },
    .{ .title = "mouse events", .open = mouse_events.mouseEventsExample },
    .{ .title = "todo", .open = todo.todoGalleryExample },
    .{ .title = "inputbox", .open = inputbox.inputboxExample },
    .{ .title = "context menu", .open = context_menu.contextMenuExample },
    .{ .title = "select", .open = select.selectExample },
    .{ .title = "spinner", .open = spinner.spinnerExample },
};

const sidebar_background = common.rgb(22, 22, 30);
const content_background = common.rgb(16, 16, 22);
const foreground = common.rgb(220, 220, 235);
const dim = common.rgb(140, 140, 160);
const selected_background = common.rgb(62, 82, 132);
const hover_background = common.rgb(38, 38, 50);

pub fn main(init: std.process.Init) !void {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    var wake = try common.WakePipe.init();
    defer wake.deinit(init.io);
    var worker_io = try ui.WorkerIo.init(allocator, init.io, .{
        .wake = .{ .context = &wake, .notify = common.WakePipe.notify },
    });
    defer worker_io.deinit();

    var surface = try common.fullscreenSurface(allocator);
    defer surface.deinit();

    var app = Gallery{
        .allocator = allocator,
        .surface = &surface,
        .worker_io = &worker_io,
        .wake = &wake,
        .placeholder_hint = common.terminalPlaceholderHint(init.environ_map),
    };
    defer app.deinit();
    surface.setAnimationScheduler(.{ .context = &app, .schedule = Gallery.scheduleAnimation });

    try app.openSelected();
    try app.present(init.io);
}

const Gallery = struct {
    allocator: Allocator,
    surface: *ui.Window,
    /// Owner-thread WorkerIo for scene image loads (`Example.provide_io`) and its
    /// wake pipe, so a download never blocks the gallery loop.
    worker_io: *ui.WorkerIo,
    wake: *common.WakePipe,
    animation_timer: ui.WorkerIo.Timer = .{},
    animation_due: bool = false,
    selected: usize = 0,
    scroll: usize = 0,
    hovered: ?usize = null,
    scene: ?common.Example = null,
    item_nodes: [entries.len]?*ui.Node = @splat(null),
    item_indices: [entries.len]?usize = @splat(null),
    router: common.MouseRouter = .{},
    quit: bool = false,
    /// Kitty image capability probed once after entering raw mode. Scenes
    /// that publish `img` elements receive it in `prepareScene`.
    placeholder_hint: bool = false,
    image_capability: ui.image.Capability = .none,
    image_cell: ui.image.CellSize = ui.image.fallback_cell_size,
    /// A scene replaced by a selection change. It is shut down and destroyed
    /// on the next frame, when the output stream is available to flush the
    /// image deletion its shutdown hook queued.
    previous: ?common.Example = null,

    fn deinit(self: *Gallery) void {
        // Drop the store's runtime references while the scene runtimes are
        // still alive; the surface itself is owned by `main`.
        self.surface.setAnimationScheduler(null);
        _ = self.animation_timer.cancel();
        self.surface.setImageRuntime(null);
        if (self.previous) |previous| {
            if (previous.deinit) |destroy| destroy(previous.context);
        }
        self.previous = null;
        if (self.scene) |scene| {
            if (scene.deinit) |destroy| destroy(scene.context);
        }
    }

    fn scheduleAnimation(context: *anyopaque, delay_ms: ?u64) void {
        const self: *Gallery = @ptrCast(@alignCast(context));
        _ = self.animation_timer.cancel();
        const delay = delay_ms orelse return;
        const io = self.worker_io.io();
        const now = std.Io.Clock.awake.now(io).toNanoseconds();
        const deadline = now + @as(i96, @intCast(delay)) * std.time.ns_per_ms;
        self.animation_timer.startWithNow(io, deadline, now, self, animationDeadline) catch {};
    }

    fn animationDeadline(context: *anyopaque) void {
        const self: *Gallery = @ptrCast(@alignCast(context));
        self.animation_due = true;
    }

    fn tickAnimation(self: *Gallery) bool {
        if (!self.animation_due) return false;
        self.animation_due = false;
        self.surface.tickAnimations();
        return true;
    }

    fn openSelected(self: *Gallery) !void {
        // The surface image store must stop pointing at the outgoing scene's
        // runtime before that scene is destroyed.
        self.surface.setImageRuntime(null);
        if (self.previous) |previous| {
            if (previous.deinit) |destroy| destroy(previous.context);
        }
        if (self.scene) |scene| self.previous = scene;
        self.scene = null;
        self.scene = try entries[self.selected].open(self.allocator);
        if (self.scene) |scene| {
            if (scene.provide_io) |provide| provide(scene.context, self.worker_io.io());
        }
        try self.prepareScene();
        self.ensureVisible();
        try self.rebuild();
    }

    /// Applies the host's probed image capability and cell pixel size to the
    /// selected scene's own image runtime so its build can publish payloads.
    fn prepareScene(self: *Gallery) !void {
        if (self.scene) |*scene| {
            scene.placeholder_hint = self.placeholder_hint;
            const images = scene.images orelse return;
            images.setProtocol(self.image_capability);
            images.setCellSize(self.image_cell.width_px, self.image_cell.height_px);
            // `Node.setSrc` uploads through the surface store's runtime.
            self.surface.setImageRuntime(images);
        }
    }

    /// Flushes a replaced scene's queued image deletion (and frees it) while
    /// the output stream is available.
    fn flushPrevious(self: *Gallery, out: *std.Io.Writer) !void {
        const previous = self.previous orelse return;
        self.previous = null;
        if (previous.shutdown) |shutdown| shutdown(previous.context);
        if (previous.images) |images| try images.flush(out);
        if (previous.deinit) |destroy| destroy(previous.context);
    }

    /// Queues the current scene's image deletion and flushes it before the
    /// alternate screen is left.
    fn finishScene(self: *Gallery, out: *std.Io.Writer) void {
        const scene = self.scene orelse return;
        if (scene.images == null) return;
        self.surface.setImageRuntime(null);
        if (scene.shutdown) |shutdown| shutdown(scene.context);
        if (scene.images) |images| images.flush(out) catch return;
        out.flush() catch {};
    }

    fn visibleRows(self: *const Gallery) usize {
        const rows = self.surface.document().rows;
        return (rows -| items_top) -| 1;
    }

    fn ensureVisible(self: *Gallery) void {
        const visible = self.visibleRows();
        if (self.selected < self.scroll) self.scroll = self.selected;
        if (visible > 0 and self.selected >= self.scroll + visible) {
            self.scroll = self.selected - visible + 1;
        }
    }

    /// Resizes the surface and rebuilds the sidebar and the selected scene when
    /// the terminal viewport changed.
    fn resizeIfNeeded(self: *Gallery) !bool {
        const size = common.terminalSize();
        const doc = self.surface.document();
        if (size.width == doc.cols and size.height == doc.rows and std.meta.eql(self.image_cell, size.cell)) return false;
        self.image_cell = size.cell;
        try self.prepareScene();
        try self.surface.resize(size.width, size.height);
        self.ensureVisible();
        try self.rebuild();
        return true;
    }

    fn sidebarCells(self: *const Gallery) usize {
        return @min(sidebar_width, self.surface.document().cols);
    }

    fn itemStyle(self: *const Gallery, index: usize) ui.Style {
        return .{
            .position = .absolute,
            .left = .{ .cells = 0 },
            .top = .{ .cells = 0 },
            .width = .{ .cells = @floatFromInt(self.sidebarCells() -| 1) },
            .height = .{ .cells = 1 },
            .padding = .{ .left = 1 },
            .overflow = .hidden,
            .background = if (index == self.selected)
                selected_background
            else if (index == self.hovered)
                hover_background
            else
                null,
            .color = if (index == self.selected or index == self.hovered) foreground else dim,
        };
    }

    fn applyItemStyles(self: *Gallery) void {
        for (self.item_nodes, 0..) |maybe_node, slot| {
            const node = maybe_node orelse continue;
            const index = self.item_indices[slot] orelse continue;
            var style = node.style();
            style.background = if (index == self.selected)
                selected_background
            else if (index == self.hovered)
                hover_background
            else
                null;
            style.color = if (index == self.selected or index == self.hovered) foreground else dim;
            node.setStyle(style) catch {};
        }
    }

    fn rebuild(self: *Gallery) !void {
        const doc = self.surface.document();
        doc.clear();
        self.item_nodes = @splat(null);
        self.item_indices = @splat(null);

        const cols = doc.cols;
        const rows = doc.rows;
        const sidebar = self.sidebarCells();
        const content_width = cols -| sidebar;

        const root = try doc.createElement(.div);
        try root.setStyle(.{
            .position = .absolute,
            .left = .{ .cells = 0 },
            .top = .{ .cells = 0 },
            .width = .{ .percent = 100 },
            .height = .{ .percent = 100 },
            .background = content_background,
        });
        doc.setRoot(root);

        const nav = try common.addBox(doc, root, .{
            .position = .absolute,
            .left = .{ .cells = 0 },
            .top = .{ .cells = 0 },
            .width = .{ .cells = @floatFromInt(sidebar) },
            .height = .{ .percent = 100 },
            .overflow = .hidden,
            .background = sidebar_background,
        });
        _ = try common.addLabel(doc, nav, "examples", .{
            .position = .absolute,
            .left = .{ .cells = 1 },
            .top = .{ .cells = 0 },
            .width = .{ .cells = @floatFromInt(sidebar -| 2) },
            .height = .{ .cells = 1 },
            .overflow = .hidden,
        }, .{
            .color = foreground,
            .bold = true,
        });

        const visible = self.visibleRows();
        var slot: usize = 0;
        while (slot < visible and self.scroll + slot < entries.len) : (slot += 1) {
            const index = self.scroll + slot;
            var style = self.itemStyle(index);
            style.top = .{ .cells = @floatFromInt(items_top + slot) };
            const item = try common.addBox(doc, nav, style);
            _ = try common.addText(doc, item, entries[index].title, .{});
            self.item_nodes[slot] = item;
            self.item_indices[slot] = index;
        }

        if (rows > 1) {
            const hint = if (self.scene) |scene|
                if (scene.wants_keys) "alt-up/dn ^Q" else "up/down q quit"
            else
                "up/down q quit";
            _ = try common.addLabel(doc, nav, hint, .{
                .position = .absolute,
                .left = .{ .cells = 1 },
                .top = .{ .cells = @floatFromInt(rows - 1) },
                .width = .{ .cells = @floatFromInt(sidebar -| 2) },
                .height = .{ .cells = 1 },
                .overflow = .hidden,
            }, .{ .color = dim });
        }

        if (content_width > 0) {
            const content = try common.addBox(doc, root, .{
                .position = .absolute,
                .left = .{ .cells = @floatFromInt(sidebar) },
                .top = .{ .cells = 0 },
                .width = .{ .cells = @floatFromInt(content_width) },
                .height = .{ .percent = 100 },
                .overflow = .hidden,
                .background = content_background,
            });
            if (self.scene) |scene| {
                try scene.build(scene.context, doc, content, .{
                    .width = content_width,
                    .height = rows,
                });
            }
        }

        self.applyItemStyles();
    }

    fn itemAt(self: *const Gallery, x: usize, y: usize) ?usize {
        if (x >= self.sidebarCells()) return null;
        const rows = self.surface.document().rows;
        if (y < items_top or y >= rows -| 1) return null;
        const slot = y - items_top;
        if (slot >= self.visibleRows()) return null;
        const index = self.scroll + slot;
        if (index >= entries.len) return null;
        return index;
    }

    fn select(self: *Gallery, index: usize) !void {
        const next = @min(index, entries.len - 1);
        if (next == self.selected) return;
        self.selected = next;
        self.hovered = null;
        try self.openSelected();
    }

    fn handleKey(self: *Gallery, event: *ui.KeyEvent) !bool {
        const ctrl_q = event.mods.ctrl and switch (event.key) {
            .char => |ch| ch == 'q',
            else => false,
        };
        if (ctrl_q) {
            self.quit = true;
            return false;
        }

        // Native overlays (the context menu) own input while they are open.
        if (self.scene) |scene| {
            if (scene.overlay) |overlay| {
                if (overlay.key_down) |handler| {
                    if (handler(overlay.context, event)) return true;
                }
            }
        }

        // Scenes with their own keyboard focus (currently TodoMVC) receive the
        // key before the gallery's scene navigation. Alt+Up/Down still switches
        // scenes so the keyboard is not trapped by a text input.
        const alt_nav = event.mods.alt and switch (event.key) {
            .up, .down, .page_up, .page_down, .home, .end => true,
            else => false,
        };
        if (self.scene) |scene| {
            if ((scene.wants_keys and !alt_nav) or ui.text_selection.isCopyKey(event)) {
                self.surface.document().dispatchEvent(event);
                if (scene.rebuild_after_event) try self.rebuild();
                return true;
            }
        }

        switch (event.key) {
            .text => |text| {
                if (std.mem.eql(u8, text, "q")) {
                    self.quit = true;
                    return false;
                }
            },
            .char => |ch| {
                if (ch == 'q') {
                    self.quit = true;
                    return false;
                }
            },
            else => {},
        }

        const page = self.visibleRows();
        const last = entries.len - 1;
        const next = switch (event.key) {
            .up => self.selected -| 1,
            .down => @min(self.selected + 1, last),
            .page_up => self.selected -| page,
            .page_down => @min(self.selected + page, last),
            .home => 0,
            .end => last,
            else => self.selected,
        };
        if (next == self.selected) return false;
        try self.select(next);
        return true;
    }

    fn handleMouse(self: *Gallery, event: *ui.MouseEvent) !bool {
        if (self.scene) |scene| {
            if (scene.overlay) |overlay| {
                if (overlay.mouse) |handler| {
                    if (handler(overlay.context, event)) return true;
                }
            }
        }
        const dragging = self.surface.document().text_selection.selection.dragging;
        if (event.x < self.sidebarCells() and !(dragging and (event.kind == .move or event.kind == .up))) {
            switch (event.kind) {
                .move => {
                    // The sidebar handles its own moves, so send the scene its
                    // mouseleave before processing the navigation highlight.
                    ui.event.updateMouseTarget(self.surface.document(), null, event);
                    const hovered = self.itemAt(event.x, event.y);
                    if (hovered == self.hovered) return false;
                    self.hovered = hovered;
                    self.applyItemStyles();
                    return true;
                },
                .down => {
                    if (event.button != .left) return false;
                    if (self.itemAt(event.x, event.y)) |index| try self.select(index);
                    return true;
                },
                .wheel => {
                    if (event.delta_y == 0) return false;
                    const next = if (event.delta_y > 0)
                        @min(self.selected + 1, entries.len - 1)
                    else
                        self.selected -| 1;
                    if (next == self.selected) return false;
                    try self.select(next);
                    return true;
                },
                else => return false,
            }
        }

        try self.router.dispatch(self.surface, event);
        if (self.scene) |scene| {
            if (scene.rebuild_after_event and event.kind != .move) try self.rebuild();
        }
        return true;
    }

    fn presentFrame(self: *Gallery, out: *std.Io.Writer) !void {
        try self.flushPrevious(out);
        var overlay: ?ui.Overlay = null;
        if (self.scene) |scene| {
            if (scene.overlay) |value| {
                overlay = .{ .context = value.context, .paint = value.paint };
            }
        }
        try self.surface.renderWithOverlay(out, .{}, overlay);
    }

    fn present(self: *Gallery, io: std.Io) !void {
        var buffer: [16384]u8 = undefined;
        var stdout = std.Io.File.stdout().writer(io, &buffer);
        const out = &stdout.interface;
        self.surface.document().selection_clipboard = common.terminalClipboard(out);
        defer self.surface.document().selection_clipboard = null;

        try out.writeAll("\x1b[?1049h\x1b[?25l\x1b[?1003h\x1b[?1006h");
        defer {
            out.writeAll("\x1b[?1006l\x1b[?1003l\x1b[?25h\x1b[?1049l") catch {};
            out.flush() catch {};
        }

        const orig_termios = common.enableRawMode(io);
        defer {
            if (orig_termios) |orig| common.disableRawMode(orig) catch {};
        }
        defer self.finishScene(out);

        // Probe once inside the alternate screen so image scenes can publish
        // their payloads, then apply the answer to the current scene.
        self.image_capability = common.probeImageCapability(
            self.allocator,
            io,
            out,
            self.placeholder_hint,
        );
        self.image_cell = common.terminalSize().cell;
        if (self.scene != null and self.scene.?.images != null) {
            try self.prepareScene();
            try self.rebuild();
        }

        try self.presentFrame(out);
        try out.flush();

        const resize_fd = try common.resizeWatcherFd();
        var fds = [_]std.posix.pollfd{
            .{ .fd = std.posix.STDIN_FILENO, .events = std.posix.POLL.IN, .revents = 0 },
            .{ .fd = resize_fd, .events = std.posix.POLL.IN, .revents = 0 },
            .{ .fd = self.wake.read_fd, .events = std.posix.POLL.IN, .revents = 0 },
        };
        while (!self.quit) {
            const timeout_ms = self.worker_io.nextTimeoutMs(-1) orelse -1;
            const polled = std.posix.poll(&fds, timeout_ms) catch continue;
            const stdin_ready =
                (fds[0].revents & (std.posix.POLL.IN | std.posix.POLL.HUP)) != 0;

            if ((fds[1].revents & std.posix.POLL.IN) != 0) {
                common.drainResizeWatcher(resize_fd);
                if (try self.resizeIfNeeded()) {
                    self.hovered = null;
                    self.router = .{};
                    try self.presentFrame(out);
                    try out.flush();
                }
            }

            if (polled == 0 or (fds[2].revents & std.posix.POLL.IN) != 0) {
                if ((fds[2].revents & std.posix.POLL.IN) != 0) self.wake.drain();
                while (self.worker_io.dispatch()) {}
                if (!self.tickAnimation()) {
                    // Image loads complete on the window thread; rebuild the scene
                    // so captions follow the load state and repaint.
                    try self.rebuild();
                }
                try self.presentFrame(out);
                try out.flush();
            }

            if (!stdin_ready) continue;

            var bytes: [1024]u8 = undefined;
            const n = std.posix.read(std.posix.STDIN_FILENO, &bytes) catch 0;
            if (n == 0) return;

            var items = try ui.input.decode(self.allocator, bytes[0..n]);
            defer items.deinit(self.allocator);

            for (items.items) |*item| {
                switch (item.*) {
                    .focus => {},
                    .key => |*key| _ = try self.handleKey(key),
                    .mouse => |*event| {
                        self.router.clicks.stamp(std.Io.Timestamp.now(io, .awake).toMilliseconds(), event);
                        _ = try self.handleMouse(event);
                    },
                }
                if (self.quit) return;
            }

            try self.presentFrame(out);
            try out.flush();
        }
    }
};
