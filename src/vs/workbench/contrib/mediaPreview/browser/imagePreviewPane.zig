//! View adaptation of imagePreviewEditor.ts and imageViewer.ts.
//!
//! The browser view (`imageViewer.ts` + `imagePreviewEditor.ts` + their CSS) is
//! replaced by DOM for the message/background chrome mounted under the owning
//! `ui.Window`, and by kitty Unicode placeholder cells for the image itself.
//! The portable state and load/reload controller live in
//! `src/vs/workbench/contrib/mediaPreview/browser/`; this file owns painting,
//! hit testing, scroll/zoom input and the terminal image handle. Viewer
//! keyboard defaults run after workbench shortcuts, including chord suffixes.
//! For a non-button surface the terminal reports down/up separately.
//! The viewer captures focus and modifiers on down and zooms on release.
//!
//! Async terminal adaptation: `initAsync` starts the read/decode on the
//! window worker pool. Completion applies the result and uploads the terminal
//! image on the TUI thread. The synchronous `init`/`reload` path remains for
//! startup and tests. Both startup and interactive previews use the
//! window's WorkerIo for GIF playback and request a presentation on each
//! ready frame, without rebuilding the viewer or changing zoom.
//!
//! A decoded image is placed as a `cols x rows` virtual grid. When it is larger
//! than the pane, only the visible sub-rect is written: the placeholder's
//! row/column indices address the full virtual grid, so clipping and scrolling
//! stay pixel-correct without re-uploading the image.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const ui = @import("ui");
const theme_colors_mod = @import("../../../browser/themeColors.zig");
const media_preview = @import("../common/mediaPreview.zig");
const mediaImage = @import("../common/mediaImage.zig");
const image_preview_editor = @import("imagePreviewEditor.zig");
const viewer_mod = @import("imageViewer.zig");
const media_status = @import("mediaPreviewStatusBar.zig");
const TerminalImage = @import("terminalImage.zig").TerminalImage;

const ImagePreviewEditor = image_preview_editor.ImagePreviewEditor;
const ImageViewer = viewer_mod.ImageViewer;

pub const message_graphics_unsupported =
    "Image preview needs a terminal with kitty graphics support (kitty or Ghostty).";

const fallback_background = ui.Color{ .r = 30, .g = 30, .b = 33 };
const fallback_foreground = ui.Color{ .r = 204, .g = 204, .b = 204 };
const fallback_button_background = ui.Color{ .r = 0, .g = 122, .b = 204 };
const fallback_button_foreground = ui.Color{ .r = 255, .g = 255, .b = 255 };
const fallback_button_border = ui.Color{ .r = 70, .g = 70, .b = 70 };

/// What the pane wants the workbench to do after an input event.
pub const Action = enum { none, changed, open_text };

const dispatch = @import("../../../../base/common/windowDispatch.zig");
const ImageLoadJob = struct {
    pane: *ImagePreviewPane,
    future: Io.Future(image_preview_editor.LoadedImage),
    completion: dispatch.Task,
    load_id: u32,
    path: []u8,
};

fn runImageLoad(job: *ImageLoadJob) image_preview_editor.LoadedImage {
    defer job.completion.post();
    const io = job.pane.window.?.io;
    return dispatch.workerCall(io, ImagePreviewEditor.loadContent, .{ job.pane.allocator, dispatch.backingIo(io), job.path });
}

pub const ImagePreviewPane = struct {
    status_info_cache: media_status.Info = .{},
    allocator: Allocator,
    io: Io,
    /// Io used for interactive/reload loads. Null keeps the synchronous
    /// host-read path used by startup and tests.
    window: ?*dispatch.Queue = null,
    load_job: ?*ImageLoadJob = null,
    runtime: *ui.image.Runtime,
    editor: *ImagePreviewEditor,
    binding: ?struct { input: *BaseInput, editors: IEditorService } = null,
    terminal_image: ?*TerminalImage = null,
    body: @import("../../../../base/browser/ui/viewBody.zig").ViewBody = .{},
    width: usize = 0,
    height: usize = 0,
    dirty: bool = true,
    focused: bool = false,
    button_node: ?*ui.Node = null,
    pending_zoom: ?enum { zoom_in, zoom_out } = null,
    theme: ?*const theme_colors_mod.ThemeColors = null,

    pub fn init(
        allocator: Allocator,
        io: Io,
        runtime: *ui.image.Runtime,
        path: []const u8,
    ) !*ImagePreviewPane {
        const self = try allocator.create(ImagePreviewPane);
        errdefer allocator.destroy(self);
        self.* = .{ .allocator = allocator, .io = io, .runtime = runtime, .editor = undefined };
        self.editor = try ImagePreviewEditor.initDeferred(allocator, .{
            .context = self,
            .read = hostRead,
            .show = hostShow,
            .clear = hostClear,
        }, path);
        self.editor.load(false);
        return self;
    }

    /// Creates a pane whose image is read and decoded on `async_io` instead of
    /// on the TUI thread. The placeholder is rendered until the window applies the
    /// result.
    pub fn initAsync(
        allocator: Allocator,
        io: Io,
        window: *dispatch.Queue,
        runtime: *ui.image.Runtime,
        path: []const u8,
    ) !*ImagePreviewPane {
        const self = try allocator.create(ImagePreviewPane);
        errdefer allocator.destroy(self);
        self.* = .{ .allocator = allocator, .io = io, .window = window, .runtime = runtime, .editor = undefined };
        self.editor = try ImagePreviewEditor.initDeferred(allocator, .{
            .context = self,
            .read = hostRead,
            .show = hostShow,
            .clear = hostClear,
        }, path);
        self.requestLoad(false);
        return self;
    }

    pub fn deinit(self: *ImagePreviewPane) void {
        self.cancelLoad();
        self.editor.deinit();
        if (self.body.element) |body| body.clearKeyDefaultAction();
        self.body.deinit();
        self.allocator.destroy(self);
    }

    pub fn hasPendingLoad(self: *const ImagePreviewPane) bool {
        return self.load_job != null;
    }

    /// Starts an async load (or falls back to the synchronous path when the
    /// pane has no async Io). Stale results are discarded by load id.
    pub fn requestLoad(self: *ImagePreviewPane, preserve_view_state: bool) void {
        const window = self.window orelse {
            if (preserve_view_state) self.editor.reload() else self.editor.load(false);
            self.dirty = true;
            return;
        };
        self.cancelLoad();
        const load_id = self.editor.beginLoad(preserve_view_state);
        const path = self.allocator.dupe(u8, self.editor.path) catch return;
        const job = self.allocator.create(ImageLoadJob) catch {
            self.allocator.free(path);
            return;
        };
        job.* = .{ .pane = self, .completion = .{ .queue = window, .context = self, .run = applyLoaded, .progress = true }, .future = undefined, .load_id = load_id, .path = path };
        job.future = window.io.async(runImageLoad, .{job});
        self.load_job = job;
        self.editor.message = image_preview_editor.message_loading;
        self.fileSizeChanged();
    }

    /// Drains a completed async load on the TUI thread. Returns true when the
    /// pane changed and needs a repaint.
    fn applyLoaded(context: *anyopaque, _: i64, _: bool) bool {
        const self: *ImagePreviewPane = @ptrCast(@alignCast(context));
        const job = self.load_job.?;
        const async_io = self.window.?.io;
        const loaded = job.future.await(async_io);
        self.load_job = null;
        const load_id = job.load_id;
        self.allocator.free(job.path);
        self.allocator.destroy(job);
        self.editor.applyLoaded(load_id, loaded);
        self.dirty = true;
        return true;
    }

    fn fileSizeChanged(self: *ImagePreviewPane) void {
        self.dirty = true;
    }

    pub fn cancelLoad(self: *ImagePreviewPane) void {
        const job = self.load_job orelse return;
        self.load_job = null;
        const async_io = self.window.?.io;
        job.completion.detach();
        const loaded = job.future.cancel(async_io);
        if (loaded == .image) {
            var decoded = loaded.image.decoded;
            decoded.deinit(self.allocator);
        }
        self.allocator.free(job.path);
        self.allocator.destroy(job);
        self.dirty = true;
    }

    pub fn setThemeColors(self: *ImagePreviewPane, palette: ?*const theme_colors_mod.ThemeColors) void {
        self.theme = palette;
        self.dirty = true;
    }

    pub fn setFocused(self: *ImagePreviewPane, focused: bool) void {
        self.focused = focused;
    }

    pub fn layout(self: *ImagePreviewPane, width: usize, height: usize) !void {
        if (self.width == width and self.height == height) return;
        self.width = width;
        self.height = height;
        // A resize can clear the terminal, including image data and virtual
        // placements. Re-upload and re-place on the next paint.
        if (self.terminal_image) |image| image.invalidate();
        self.dirty = true;
    }

    pub fn reload(self: *ImagePreviewPane) void {
        if (self.window != null) {
            self.requestLoad(true);
            return;
        }
        self.editor.reload();
        self.dirty = true;
    }

    /// The store invalidates the upload. Rebuild the placement with the
    /// new protocol and physical cell size on the next paint.
    fn onImageRuntimeChanged(context: *anyopaque) void {
        const self: *ImagePreviewPane = @ptrCast(@alignCast(context));
        self.dirty = true;
    }

    pub fn zoomIn(self: *ImagePreviewPane) void {
        const viewport = viewer_mod.CellRect{ .cols = self.width, .rows = self.height };
        self.editor.zoomIn(viewport, self.cellSize());
        self.dirty = true;
    }

    pub fn zoomOut(self: *ImagePreviewPane) void {
        const viewport = viewer_mod.CellRect{ .cols = self.width, .rows = self.height };
        self.editor.zoomOut(viewport, self.cellSize());
        self.dirty = true;
    }

    pub fn setScale(self: *ImagePreviewPane, scale: viewer_mod.Scale) void {
        const viewport = viewer_mod.CellRect{ .cols = self.width, .rows = self.height };
        self.editor.setScale(scale, viewport, self.cellSize());
        self.dirty = true;
    }

    pub fn currentScale(self: *const ImagePreviewPane) viewer_mod.Scale {
        return self.editor.viewer.scale;
    }

    /// Opaque-friendly accessor for the editor pane, which must not import
    /// this contribution's status type.
    pub fn statusInfoPtr(self: *ImagePreviewPane) *const media_status.Info {
        self.status_info_cache = self.statusInfo();
        return &self.status_info_cache;
    }

    pub fn statusInfo(self: *const ImagePreviewPane) media_status.Info {
        if (self.editor.hasImage()) {
            return .{
                .scale = self.editor.viewer.scale,
                .dimensions = self.editor.naturalSize(),
                .file_size = self.editor.file_size,
            };
        }
        return .{ .file_size = self.editor.file_size };
    }

    pub fn paint(self: *ImagePreviewPane, x: usize, y: usize, w: usize, h: usize) !void {
        if (w == 0 or h == 0) return;
        try self.layout(w, h);
        _ = try self.body.layout(x, y, w, h, null);
        if (self.dirty) try self.buildNodes();
    }

    /// The pointer shape under a pane-relative cell. The message area keeps
    /// the terminal default; the "Open in Text Editor" button is clickable.
    pub fn pointerAt(self: *ImagePreviewPane, x: usize, y: usize) !?ui.Pointer {
        if (self.dirty) try self.buildNodes();
        const root = self.body.element orelse return null;
        const origin = root.boundingRect();
        return root.ownerDocument().defaultView().?.pointerAt(x + origin.x.snap(), y + origin.y.snap());
    }

    fn supportsGuiImages(self: *const ImagePreviewPane) bool {
        const holder = self.body.element orelse return false;
        return holder.ownerDocument().supportsImages();
    }

    fn imageVisible(self: *const ImagePreviewPane) bool {
        if (!self.editor.hasImage()) return false;
        if (self.runtime.enabled() and self.terminal_image != null) return true;
        return self.supportsGuiImages();
    }

    fn cellSize(self: *const ImagePreviewPane) viewer_mod.CellSize {
        if (self.body.element) |holder| {
            const vp = holder.ownerDocument().viewport;
            if (vp.mode == .gui) {
                return .{
                    .width_px = @max(1, @as(usize, @intFromFloat(@round(vp.cell_width.toFloat())))),
                    .height_px = @max(1, @as(usize, @intFromFloat(@round(vp.cell_height.toFloat())))),
                };
            }
        }
        return .{
            .width_px = @max(self.runtime.cell_width_px, 1),
            .height_px = @max(self.runtime.cell_height_px, 1),
        };
    }

    fn appendImage(self: *ImagePreviewPane, root: *ui.Node) !void {
        const viewport = viewer_mod.CellRect{ .cols = self.width, .rows = self.height };
        self.editor.applyPendingViewState(viewport, self.cellSize());
        const rendered = self.editor.viewer.renderedCells(viewport, self.cellSize());
        if (rendered.cols == 0 or rendered.rows == 0) return;

        const doc = root.ownerDocument();
        const node = try doc.createElement(.img);
        try node.setStyle(.{
            .position = .absolute,
            .display = .block,
            .left = .{ .cells = if (rendered.cols <= self.width) @floatFromInt((self.width - rendered.cols) / 2) else -@as(f32, @floatFromInt(self.editor.viewer.scroll_left)) },
            .top = .{ .cells = if (rendered.rows <= self.height) @floatFromInt((self.height - rendered.rows) / 2) else -@as(f32, @floatFromInt(self.editor.viewer.scroll_top)) },
            .width = .{ .cells = @floatFromInt(rendered.cols) },
            .height = .{ .cells = @floatFromInt(rendered.rows) },
        });
        if (self.runtime.enabled() and self.terminal_image != null) {
            const image = self.terminal_image.?;
            try image.ensurePlacement(rendered.cols, rendered.rows);
            try node.setImage(.{ .image_id = image.entry.image_id, .width = rendered.cols, .height = rendered.rows });
        } else if (doc.supportsImages()) {
            const image_io = if (self.window) |window| window.io else self.io;
            try node.setSrc(self.editor.path, image_io);
        } else {
            return;
        }
        _ = try root.appendChild(node);
    }

    fn buildNodes(self: *ImagePreviewPane) !void {
        const holder = self.body.element orelse return;
        var background = fallback_background;
        var foreground = fallback_foreground;
        var button_background = fallback_button_background;
        var button_foreground = fallback_button_foreground;
        var button_border = fallback_button_border;
        if (self.theme) |palette| {
            background = palette.colorOr("editor.background", fallback_background);
            foreground = palette.colorOr("editor.foreground", fallback_foreground);
            button_background = palette.colorOr("button.background", fallback_button_background);
            button_foreground = palette.colorOr("button.foreground", fallback_button_foreground);
            button_border = palette.colorOr("button.border", fallback_button_border);
        }

        const doc = holder.ownerDocument();
        holder.clearChildren();
        const root = try doc.createElement(.div);
        try root.setStyle(.{
            .position = .absolute,
            .left = .{ .cells = 0 },
            .top = .{ .cells = 0 },
            .width = .{ .cells = @floatFromInt(self.width) },
            .height = .{ .cells = @floatFromInt(self.height) },
            .background = background,
        });
        _ = try holder.appendChild(root);
        if (self.imageVisible()) try self.appendImage(root);
        self.button_node = null;

        const message = self.displayMessage() orelse {
            self.dirty = false;
            return;
        };

        const container = try doc.createElement(.div);
        try container.setStyle(.{
            .position = .absolute,
            .left = .{ .cells = 0 },
            .top = .{ .cells = 0 },
            .width = .{ .cells = @floatFromInt(self.width) },
            .height = .{ .cells = @floatFromInt(self.height) },
            .display = .flex,
            .flex_direction = .column,
            .justify_content = .center,
            .align_items = .center,
            .gap = .{ .row = 1 },
            .padding = .{ .top = 1, .right = 2, .bottom = 1, .left = 2 },
        });
        _ = try root.appendChild(container);

        const text = try doc.createText(message);
        try text.setStyle(.{ .color = foreground, .text_align = .center });
        _ = try container.appendChild(text);

        const button = try doc.createElement(.button);
        try button.setStyle(.{
            .padding = .{ .top = 0, .right = 1, .bottom = 0, .left = 1 },
            .background = button_background,
            .border = .{ .top = 1, .right = 1, .bottom = 1, .left = 1 },
            .border_color = button_border,
            .pointer = .pointer,
        });
        _ = try container.appendChild(button);
        const label = try doc.createText("Open in Text Editor");
        try label.setStyle(.{ .color = button_foreground });
        _ = try button.appendChild(label);
        self.button_node = button;

        self.dirty = false;
    }

    fn displayMessage(self: *const ImagePreviewPane) ?[]const u8 {
        if (self.editor.message) |text| return text;
        if (self.editor.hasImage() and !self.runtime.enabled() and !self.supportsGuiImages()) return message_graphics_unsupported;
        if (!self.editor.hasImage()) return image_preview_editor.message_corrupt;
        return null;
    }

    pub fn handleKey(self: *ImagePreviewPane, event: *const ui.KeyEvent) Action {
        const viewport = viewer_mod.CellRect{ .cols = self.width, .rows = self.height };
        const cell = self.cellSize();
        if (self.displayMessage() != null and event.key == .enter) return .open_text;
        if (event.mods.ctrl or event.mods.alt) return .none;
        switch (event.key) {
            .char => |ch| switch (ch) {
                '+', '=' => {
                    if (!self.editor.hasImage()) return .none;
                    self.editor.zoomIn(viewport, cell);
                    self.dirty = true;
                    return .changed;
                },
                '-' => {
                    if (!self.editor.hasImage()) return .none;
                    self.editor.zoomOut(viewport, cell);
                    self.dirty = true;
                    return .changed;
                },
                '0' => {
                    if (!self.editor.hasImage()) return .none;
                    self.editor.setScale(.fit, viewport, cell);
                    self.dirty = true;
                    return .changed;
                },
                else => return .none,
            },
            .up => return self.navigate(.scrollUp, 1),
            .down => return self.navigate(.scrollDown, 1),
            .left => return self.navigate(.scrollLeft, 1),
            .right => return self.navigate(.scrollRight, 1),
            .page_up => return self.navigate(.pageUp, 1),
            .page_down => return self.navigate(.pageDown, 1),
            .home => return self.navigate(.scrollToTop, 1),
            .end => return self.navigate(.scrollToBottom, 1),
            else => return .none,
        }
    }

    pub const Movement = enum { scrollUp, scrollDown, scrollLeft, scrollRight, halfPageUp, halfPageDown, pageUp, pageDown, scrollToTop, scrollToBottom };

    pub fn navigate(self: *ImagePreviewPane, movement: Movement, count: usize) Action {
        const steps: i64 = @intCast(count);
        const page = @as(i64, @intCast(@max(self.height, 1))) *| steps;
        const half = @as(i64, @intCast(@max(self.height / 2, 1))) *| steps;
        return switch (movement) {
            .scrollUp => self.scrollKey(0, -steps),
            .scrollDown => self.scrollKey(0, steps),
            .scrollLeft => self.scrollKey(-steps, 0),
            .scrollRight => self.scrollKey(steps, 0),
            .pageUp => self.scrollKey(0, -page),
            .pageDown => self.scrollKey(0, page),
            .halfPageUp => self.scrollKey(0, -half),
            .halfPageDown => self.scrollKey(0, half),
            .scrollToTop, .scrollToBottom => {
                if (!self.editor.hasImage() or self.editor.viewer.scale == .fit) return .none;
                self.editor.viewer.scroll_top = if (movement == .scrollToTop) 0 else std.math.maxInt(usize);
                self.editor.viewer.clampScroll(.{ .cols = self.width, .rows = self.height }, self.cellSize());
                self.dirty = true;
                return .changed;
            },
        };
    }

    fn scrollKey(self: *ImagePreviewPane, dx: i64, dy: i64) Action {
        if (!self.editor.hasImage() or self.editor.viewer.scale == .fit) return .none;
        const viewport = viewer_mod.CellRect{ .cols = self.width, .rows = self.height };
        const cell = self.cellSize();
        const before_left = self.editor.viewer.scroll_left;
        const before_top = self.editor.viewer.scroll_top;
        self.editor.viewer.scrollBy(dx, dy, viewport, cell);
        if (before_left == self.editor.viewer.scroll_left and before_top == self.editor.viewer.scroll_top) return .none;
        self.dirty = true;
        return .changed;
    }

    fn onMouse(context: ?*anyopaque, event: *ui.MouseEvent) void {
        if (event.default_prevented) return;
        const self = control(context.?);
        const body = self.body.element orelse return;
        const zoom_modifier = if (@import("builtin").os.tag == .macos) event.mods.alt else event.mods.ctrl;
        switch (event.kind) {
            .wheel => {
                if (event.mods.ctrl) event.preventDefault();
                if (!self.editor.hasImage()) return;
                if (zoom_modifier or event.mods.ctrl) {
                    event.preventDefault();
                    if (event.delta_y == 0) return;
                    const viewport = viewer_mod.CellRect{ .cols = self.width, .rows = self.height };
                    const scale = self.editor.viewer.currentNumericScale(viewport, self.cellSize());
                    const delta: f64 = if (event.delta_y > 0) 1 else -1;
                    self.setScale(.{ .number = scale * (1 - delta * viewer_mod.SCALE_PINCH_FACTOR) });
                } else {
                    _ = self.scrollKey(event.delta_x, event.delta_y);
                }
            },
            .down => {
                if (event.button != .left) return;
                self.pending_zoom = null;
                if (!body.contains(body.ownerDocument().focusedElement())) return;
                if (self.button_node) |button| if (button.contains(event.target)) return;
                self.pending_zoom = if (zoom_modifier) .zoom_out else .zoom_in;
            },
            .up => {
                const zoom = self.pending_zoom orelse return;
                self.pending_zoom = null;
                if (event.button != .left or !self.imageVisible()) return;
                if (zoom == .zoom_out) self.zoomOut() else self.zoomIn();
            },
            .click => {
                const button = self.button_node orelse return;
                if (event.button != .left or !button.contains(event.target)) return;
                event.preventDefault();
                event.stopPropagation();
                _ = applyAction(self, .open_text) catch |err| {
                    std.log.warn("Image editor input failed: {s}", .{@errorName(err)});
                };
            },
            else => {},
        }
    }

    fn cancelPress(context: ?*anyopaque, _: *ui.MouseEvent) void {
        control(context.?).pending_zoom = null;
    }

    fn hostRead(context: *anyopaque, allocator: Allocator, path: []const u8) anyerror!image_preview_editor.FileContent {
        const self: *ImagePreviewPane = @ptrCast(@alignCast(context));
        const bytes = try Io.Dir.cwd().readFileAlloc(self.io, path, allocator, .limited(mediaImage.max_file_bytes));
        return .{ .bytes = bytes, .size = bytes.len };
    }

    fn hostShow(context: *anyopaque, decoded: mediaImage.Decoded) anyerror!void {
        const self: *ImagePreviewPane = @ptrCast(@alignCast(context));
        if (self.terminal_image) |image| {
            image.deinit();
            self.terminal_image = null;
        }
        const io = if (self.window) |window| window.io else self.io;
        const image = TerminalImage.init(self.allocator, self.runtime, io, self.editor.path, decoded) catch |err| {
            var owned = decoded;
            owned.deinit(self.allocator);
            return err;
        };
        image.store.on_runtime_change = .{ .context = self, .notify = onImageRuntimeChanged };
        image.store.setOnAnimationFrame(.{ .context = self, .notify = onAnimationFrame });
        self.terminal_image = image;
        self.dirty = true;
    }

    fn onAnimationFrame(context: *anyopaque) void {
        const self: *ImagePreviewPane = @ptrCast(@alignCast(context));
        const body = self.body.element orelse return;
        if (body.ownerDocument().defaultView()) |window| window.requestPresentation();
    }

    fn hostClear(context: *anyopaque) void {
        const self: *ImagePreviewPane = @ptrCast(@alignCast(context));
        if (self.terminal_image) |image| {
            image.deinit();
            self.terminal_image = null;
        }
        self.dirty = true;
    }

    pub fn usesPath(self: *const ImagePreviewPane, path: []const u8) bool {
        return std.mem.eql(u8, self.editor.path, path);
    }

    pub fn imagePath(self: *const ImagePreviewPane) []const u8 {
        return self.editor.path;
    }
};

test "imagePreview: unsupported terminal shows the message and button" {
    const allocator = std.testing.allocator;
    var ui_window = try ui.Window.init(allocator, .{ .cols = 40, .rows = 10 });
    defer ui_window.deinit();
    const parent = try ui_window.document().createElement(.div);
    ui_window.document().setRoot(parent);
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "image.png", .data = &png_1x1 });
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPathFile(io, "image.png", &path_buffer);
    const path = path_buffer[0..length];

    var runtime = ui.image.Runtime.init(allocator);
    defer runtime.deinit();
    const pane = try ImagePreviewPane.init(allocator, io, &runtime, path);
    defer pane.deinit();
    try pane.body.mount(parent);

    try pane.paint(0, 0, 40, 10);
    try ui_window.paintFrame();
    const grid = ui_window.grid();

    var found = false;
    var row: usize = 0;
    while (row < 10) : (row += 1) {
        const text = try grid.rowText(allocator, row);
        defer allocator.free(text);
        if (std.mem.indexOf(u8, text, "kitty graphics") != null) found = true;
    }
    try std.testing.expect(found);
    try std.testing.expect(pane.button_node != null);
    try std.testing.expectEqual(Action.open_text, pane.handleKey(&.{ .key = .enter }));
}

test "imagePreview: capable terminal paints placeholders and zooms" {
    const allocator = std.testing.allocator;
    var ui_window = try ui.Window.init(allocator, .{ .cols = 40, .rows = 10 });
    defer ui_window.deinit();
    const parent = try ui_window.document().createElement(.div);
    ui_window.document().setRoot(parent);
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "image.png", .data = &png_1x1 });
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPathFile(io, "image.png", &path_buffer);
    const path = path_buffer[0..length];

    var runtime = ui.image.Runtime.init(allocator);
    defer runtime.deinit();
    runtime.setProtocol(.unicode_placeholders);
    runtime.setCellSize(8, 16);

    const pane = try ImagePreviewPane.init(allocator, io, &runtime, path);
    defer pane.deinit();
    try pane.body.mount(parent);

    try pane.paint(0, 0, 40, 10);
    try ui_window.paintFrame();
    const grid = ui_window.grid();
    var saw_placeholder = false;
    var row: usize = 0;
    while (row < 10) : (row += 1) {
        var col: usize = 0;
        while (col < 40) : (col += 1) {
            if (grid.cluster[grid.index(col, row)] == ui.image.placeholder_codepoint) saw_placeholder = true;
        }
    }
    try std.testing.expect(saw_placeholder);
    try std.testing.expect(pane.button_node == null);
    try std.testing.expect(!pane.dirty);
    runtime.setCellSize(9, 18);
    try std.testing.expect(pane.dirty);
    try pane.paint(0, 0, 40, 10);
    try std.testing.expect(!pane.dirty);
    runtime.setCellSize(9, 18);
    try std.testing.expect(!pane.dirty);

    const viewport = viewer_mod.CellRect{ .cols = 40, .rows = 10 };
    const before = pane.editor.viewer.currentNumericScale(viewport, pane.cellSize());
    const action = pane.handleKey(&.{ .key = .{ .char = '+' } });
    try std.testing.expectEqual(Action.changed, action);
    try std.testing.expect(pane.editor.viewer.currentNumericScale(viewport, pane.cellSize()) >= before);
}

test "imagePreview: async load reads and decodes off the caller thread" {
    const allocator = std.testing.allocator;
    var ui_window = try ui.Window.init(allocator, .{ .cols = 40, .rows = 10 });
    defer ui_window.deinit();
    const parent = try ui_window.document().createElement(.div);
    ui_window.document().setRoot(parent);
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "image.png", .data = &png_1x1 });
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPathFile(io, "image.png", &path_buffer);
    const path = path_buffer[0..length];

    var io_state = try ui.WorkerIo.init(allocator, std.testing.io, .{});
    defer io_state.deinit();

    var runtime = ui.image.Runtime.init(allocator);
    defer runtime.deinit();
    runtime.setProtocol(.unicode_placeholders);
    runtime.setCellSize(8, 16);

    var window = dispatch.Queue.initWithWorkerIo(&io_state);
    const pane = try ImagePreviewPane.initAsync(allocator, io, &window, &runtime, path);
    defer pane.deinit();
    try pane.body.mount(parent);
    try std.testing.expect(pane.hasPendingLoad());

    var waited: usize = 0;
    while (!window.dispatch(@import("../../../../base/common/timeCompat.zig").milliTimestamp(std.testing.io)) and waited < 2000) : (waited += 1) {
        std.testing.io.sleep(.fromMilliseconds(1), .awake) catch {};
    }
    try std.testing.expect(pane.editor.hasImage());
    try std.testing.expect(!pane.hasPendingLoad());

    try pane.paint(0, 0, 40, 10);
    try ui_window.paintFrame();
    const grid = ui_window.grid();
    var saw_placeholder = false;
    var row: usize = 0;
    while (row < 10) : (row += 1) {
        var col: usize = 0;
        while (col < 40) : (col += 1) {
            if (grid.cluster[grid.index(col, row)] == ui.image.placeholder_codepoint) saw_placeholder = true;
        }
    }
    try std.testing.expect(saw_placeholder);
}

fn gridHasPlaceholder(window: *ui.Window) bool {
    const grid = window.grid();
    for (0..grid.rows) |row| {
        for (0..grid.cols) |col| {
            if (grid.cluster[grid.index(col, row)] == ui.image.placeholder_codepoint) return true;
        }
    }
    return false;
}

test "imagePreview: zoom, scroll and disposal repaint through the owning window" {
    const allocator = std.testing.allocator;
    var ui_window = try ui.Window.init(allocator, .{ .cols = 10, .rows = 4 });
    defer ui_window.deinit();
    const parent = try ui_window.document().createElement(.div);
    ui_window.document().setRoot(parent);
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "image.png", .data = &png_1x1 });
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPathFile(io, "image.png", &path_buffer);
    const path = path_buffer[0..length];

    var runtime = ui.image.Runtime.init(allocator);
    defer runtime.deinit();
    runtime.setProtocol(.unicode_placeholders);
    runtime.setCellSize(1, 1);

    const pane = try ImagePreviewPane.init(allocator, io, &runtime, path);
    var disposed = false;
    defer if (!disposed) pane.deinit();
    try pane.body.mount(parent);

    try pane.paint(0, 0, 10, 4);
    try ui_window.paintFrame();
    try std.testing.expect(gridHasPlaceholder(&ui_window));

    // Zooming to a grid larger than the viewport starts a clamped scroll;
    // each input change is applied through the mounted window, not a frame.
    pane.setScale(.{ .number = 20 });
    try pane.paint(0, 0, 10, 4);
    try ui_window.paintFrame();
    try std.testing.expect(pane.editor.viewer.scroll_top > 0);
    const before_scroll = pane.editor.viewer.scroll_top;
    try std.testing.expectEqual(Action.changed, pane.handleKey(&.{ .key = .up }));
    try std.testing.expect(pane.editor.viewer.scroll_top < before_scroll);
    try pane.paint(0, 0, 10, 4);
    try ui_window.paintFrame();
    try std.testing.expect(gridHasPlaceholder(&ui_window));

    for (0..4) |_| {
        _ = pane.handleKey(&.{ .key = .up });
        try pane.paint(0, 0, 10, 4);
        try ui_window.paintFrame();
        try std.testing.expect(gridHasPlaceholder(&ui_window));
    }

    // Disposal detaches the pane DOM; the next presented frame no longer has
    // the pane's placeholders.
    pane.deinit();
    disposed = true;
    try ui_window.paintFrame();
    try std.testing.expect(!gridHasPlaceholder(&ui_window));
}

const png_1x1 = [_]u8{
    0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A,
    0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52,
    0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01,
    0x08, 0x02, 0x00, 0x00, 0x00, 0x90, 0x77, 0x53,
    0xDE, 0x00, 0x00, 0x00, 0x0C, 0x49, 0x44, 0x41,
    0x54, 0x08, 0xD7, 0x63, 0xF8, 0xCF, 0xC0, 0x00,
    0x00, 0x03, 0x01, 0x01, 0x00, 0x18, 0xDD, 0x8D,
    0xB0, 0x00, 0x00, 0x00, 0x00, 0x49, 0x45, 0x4E,
    0x44, 0xAE, 0x42, 0x60, 0x82,
};

const editor_pane = @import("../../../browser/parts/editor/editorPane.zig");
const pane_registry = @import("../../../browser/parts/editor/editorPaneRegistry.zig");
const Opening = @import("../../../services/editor/browser/editorService.zig").EditorOpening;
const Input = @import("imagePreviewEditorInput.zig").ImagePreviewEditorInput;
const BaseInput = @import("../../../common/editor/editorInput.zig").EditorInput;
const IDisposable = @import("../../../../base/common/lifecycle.zig").IDisposable;
const resolver_common = @import("../../../services/editor/common/editorResolverService.zig");
const DEFAULT_EDITOR_ASSOCIATION = @import("../../../common/editor.zig").DEFAULT_EDITOR_ASSOCIATION;

const IEditorService = @import("../../../services/editor/common/editorService.zig").IEditorService;

pub const PaneFactory = struct {
    opening: *Opening,
    editors: IEditorService,

    pub fn descriptor(self: *PaneFactory) pane_registry.Descriptor {
        return .{
            .id = ImagePreviewEditor.ID,
            .input_type_id = Input.ID,
            .context = self,
            .create = createPaneAt,
            .resource_input = .{ .editor_id = media_preview.IMAGE_PREVIEW_EDITOR_ID, .matches = media_preview.opensInImagePreview, .create = createInput },
        };
    }

    /// Port of the image preview registration in
    /// `MediaPreviewEditorResolverContribution`. Text-only builds keep SVG
    /// source available by declining resources the decoder cannot render.
    pub fn registerResolver(self: *PaneFactory, resolver: resolver_common.IEditorResolverService) !IDisposable {
        return resolver.registerEditor(media_preview.IMAGE_PREVIEW_FILE_PATTERN, .{
            .id = media_preview.IMAGE_PREVIEW_EDITOR_ID,
            .label = "Image Preview",
            .detail = DEFAULT_EDITOR_ASSOCIATION.provider_display_name,
            .priority = resolver_common.toRegisteredEditorPriorityInfo(.builtin),
        }, .{ .context = self, .can_support_resource = canSupportResource }, false);
    }
};

fn canSupportResource(_: ?*anyopaque, resource: []const u8) bool {
    return media_preview.opensInImagePreview(resource);
}

fn createInput(allocator: Allocator, path: []const u8) !editor_pane.ResourceInput {
    return imageHandle(try Input.init(allocator, path));
}

fn imageHandle(input: *Input) editor_pane.ResourceInput {
    return .{ .base = &input.base, .path = input.path, .context = input, .dispose = disposeInput, .create = createInput };
}

fn disposeInput(context: *anyopaque) void {
    const input: *Input = @ptrCast(@alignCast(context));
    input.deinit();
}

pub fn fromTab(tab: *editor_pane.Tab) ?*ImagePreviewPane {
    if (!tab.isImage()) return null;
    return control((tab.registered_pane orelse return null).context);
}

fn control(context: *anyopaque) *ImagePreviewPane {
    return @ptrCast(@alignCast(context));
}

fn createPaneAt(context: *anyopaque, base: *BaseInput, placement: pane_registry.PanePlacement) !*editor_pane.Tab {
    const factory: *PaneFactory = @ptrCast(@alignCast(context));
    const opening = factory.opening;
    const input: *Input = @ptrCast(@alignCast(base.impl orelse return error.InvalidEditorInput));
    const pane = if (placement.window) |events|
        try ImagePreviewPane.initAsync(opening.allocator, opening.io, events, opening.images, input.path)
    else
        try ImagePreviewPane.init(opening.allocator, opening.window_events.io, opening.images, input.path);
    errdefer pane.deinit();
    pane.binding = .{ .input = base, .editors = factory.editors };
    const tab = try editor_pane.Tab.initRegisteredPane(opening.view_factory, opening.allocator, opening.io, base, placement.width, placement.height, input.path, false, .{
        .context = pane,
        .editor_control = pane,
        .mount = mountControl,
        .paint = paintControl,
        .layout = layoutControl,
        .theme = themeControl,
        .focus = focusControl,
        .redraw = redrawControl,
        .reload = reloadControl,
        .cancel_images = cancelControl,
        .destroy = destroyControl,
        .release_input = releaseInput,
        .body = &pane.body.element,
        .focus_after_press = true,
    });
    tab.image_input = imageHandle(input);
    tab.image_runtime = opening.images;
    return tab;
}

fn releaseInput(base: *BaseInput) void {
    disposeInput(base.impl.?);
}

// The message button owns Enter, including synthetic activation on an
// inactive pane. Its action can dispose the pane during keydown.
fn onKeyDown(context: ?*anyopaque, event: *ui.KeyEvent) void {
    if (event.default_prevented or event.key != .enter) return;
    const pane = control(context.?);
    if (applyAction(pane, pane.handleKey(event)) catch false) {
        event.preventDefault();
        event.stopPropagation();
    }
}

fn onKeyDefault(context: *anyopaque, event: *ui.KeyEvent) bool {
    if (event.key == .enter) return false;
    return control(context).handleKey(event) == .changed;
}

fn applyAction(pane: *ImagePreviewPane, action: Action) !bool {
    switch (action) {
        .none => return false,
        .changed => return true,
        .open_text => {
            // ImagePreviewEditor binds the message button to its own input.
            // Replacement can dispose this pane before the call returns.
            const binding = pane.binding orelse return false;
            try @import("mediaPreviewErrors.zig").reopenInTextEditor(binding.input, binding.editors);
            return true;
        },
    }
}

fn paintControl(context: *anyopaque, x: usize, y: usize, w: usize, h: usize) !void {
    try control(context).paint(x, y, w, h);
}
fn mountControl(context: *anyopaque, parent: *ui.Node) !void {
    const body = &control(context).body;
    try body.mountWithListener(parent, .{
        .context = context,
        .key_down = onKeyDown,
        .mouse_down = ImagePreviewPane.onMouse,
        .mouse_up = ImagePreviewPane.onMouse,
        .mouse_leave = ImagePreviewPane.cancelPress,
        .click = ImagePreviewPane.onMouse,
        .wheel = ImagePreviewPane.onMouse,
    });
    try body.element.?.setKeyDefaultAction(.{ .context = context, .run = onKeyDefault });
}

fn layoutControl(context: *anyopaque, w: usize, h: usize) !void {
    try control(context).layout(@max(w, 1), @max(h, 1));
}
fn themeControl(context: *anyopaque, palette: ?*const theme_colors_mod.ThemeColors) void {
    control(context).setThemeColors(palette);
}
fn focusControl(context: *anyopaque) void {
    control(context).setFocused(true);
}
fn redrawControl(context: *anyopaque) void {
    control(context).dirty = true;
}
fn reloadControl(context: *anyopaque) void {
    control(context).reload();
}
fn cancelControl(context: *anyopaque) void {
    const pane = control(context);
    pane.cancelLoad();
    if (pane.terminal_image) |image| image.store.cancelPending();
}
fn destroyControl(context: *anyopaque) void {
    control(context).deinit();
}
