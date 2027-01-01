//! Terminal adaptation of the Markdown preview contribution.
//!
//! Async terminal adaptation: local image reads/decodes and remote http(s)
//! fetches run on the workbench `async_io` as per-preview jobs; the preview
//! only publishes loaded entries and keeps alt text until the completion callback
//! applies a result. Remote image requests use the ported `RequestService`
//! (30 s deadline, 32 MiB cap) and are only issued while the preview exists.
//!
//! The portable behavior is ported from
//! `vscode/extensions/markdown-language-features/src/preview/preview.ts`,
//! `preview-src/index.ts` and `preview-src/scroll-sync.ts`. The webview/DOM
//! layer delegates pointer input on the mounted body. Keybindings resolve
//! before native scrolling. Both paths use the same preview scroll monitor.
//! Virtual rows use
//! cells relative to that body for selection, scrolling and links. The body
//! scrolls through a retained `ui.ScrollView` (the terminal counterpart of the
//! browser webview's native document scrollbar). Overflowing unwrapped pre
//! elements use nested horizontal ScrollViews for markdown.css overflow:auto. The
//! renderer and scroll model live under
//! `src/vs/editor/common/markdown` and
//! `src/extensions/markdown-language-features`. Displayable images are published as
//! `ui` `img` elements inside that tab, so the ui layout/paint pipeline
//! owns their placeholder cells and alt-text fallback.
//!
//! Webview APIs (`WebviewPanel.webview.html`, `postMessage`/
//! `onDidReceiveMessage`, serialization and script execution) are unavailable
//! in the terminal and are isolated at the `PanelInput`/`PreviewSurface`
//! boundary below. The preview itself is the DOM projection in
//! `documentRenderer.zig` and this file's mounted rows; there is no simulated
//! webview or secondary window.
//!
//! Terminal adaptation: each visible code block mounts inside a padded
//! container with a copy control at its top-right corner (the upstream
//! `.code-block-copy-button`). The control uses the hover popup's copy glyph
//! and the preview's shared `SelectionFlash` feedback instead of a
//! checkmark/copied state; like upstream it is only painted while its code
//! block is hovered.
//! Minecode adds a wrap button immediately left of Copy. Like the editor's
//! transient toggle, it switches between an override and the saved setting.
//! The override belongs to one preview and covers all its code blocks.
//!
//! Mermaid fences render as centered SVG diagrams inside a padded code-block
//! background card. Each diagram is mounted in a clipped viewport with
//! upstream-style zoom controls, Ctrl/Alt+wheel zoom, Alt+click zoom and
//! primary-button panning.
//!
//! Terminal adaptation: right-clicking the rendered body opens the upstream
//! `WebviewContext` menu. `data-vscode-context` metadata on images and Mermaid
//! wrappers supplies the markdown/mermaid context sections; the menu handler
//! dispatches clipboard copy over native DOM selection (or the virtual
//! projection when present) and the markdown image/mermaid commands directly.
//! Right-clicking an anchor also adds TUI-specific "Open Link" and
//! "Copy Link" entries before the clipboard entries.
//! The mermaid "Open Diagram in Editor" item is registered from the upstream
//! contribution; its dedicated mermaid preview panel is not ported, so that
//! one command remains a no-op.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const ui = @import("ui");
const theme_colors_mod = @import("../../../../vs/workbench/browser/themeColors.zig");
const Editor = @import("../../../../vs/editor/browser/widget/codeEditor/codeEditorWidgetTerminal.zig").Editor;
const Position = @import("../../../../vs/editor/common/core/position.zig").Position;
const time_compat = @import("../../../../vs/base/common/timeCompat.zig");
const dispatch = @import("../../../../vs/base/common/windowDispatch.zig");
const editor_input = @import("../../../../vs/workbench/common/editor/editorInput.zig");
const WebviewInput = @import("../../../../vs/workbench/contrib/webviewPanel/browser/webviewEditorInput.zig").WebviewInput;
const DeadlineTimer = @import("../../../../vs/base/common/deadlineTimer.zig").DeadlineTimer;
const find_widget_mod = @import("../../../../vs/workbench/contrib/webview/browser/webviewFindWidget.zig");
const simple_find = @import("../../../../vs/workbench/contrib/codeEditor/browser/find/simpleFindWidget.zig");
const regexp = @import("regexp");
const strings = @import("../../../../vs/base/common/strings.zig");
/// Type-erased editor input for a dynamic preview tab. The workbench tab
/// stores only the common input contract and the lifecycle callbacks.
pub const PanelInput = struct {
    input: *editor_input.EditorInput,
    /// Webview resource string, borrowed from the input.
    resource_path: []const u8,
    context: *anyopaque,
    dispose: *const fn (*anyopaque) void,
    set_title: *const fn (*anyopaque, []const u8) anyerror!void,
};

pub fn createPanelInput(allocator: Allocator, title: []const u8) !PanelInput {
    const input = try WebviewInput.init(allocator, "markdown.preview", title);
    return .{
        .input = &input.base,
        .resource_path = input.resource,
        .context = input,
        .dispose = disposePanelInput,
        .set_title = setPanelTitle,
    };
}

fn disposePanelInput(context: *anyopaque) void {
    const input: *WebviewInput = @ptrCast(@alignCast(context));
    input.deinit();
}

fn setPanelTitle(context: *anyopaque, title: []const u8) anyerror!void {
    const input: *WebviewInput = @ptrCast(@alignCast(context));
    try input.setWebviewTitle(title);
}

const ModelContentChanged = @import("../../../../vs/editor/common/textModelEvents.zig").InternalModelContentChangeEvent;
const viewEvents = @import("../../../../vs/editor/common/viewEvents.zig");
const ViewEventHandler = @import("../../../../vs/editor/common/viewEventHandler.zig").ViewEventHandler;
const editor_theme = @import("../../../../vs/editor/common/editorTheme.zig");
const markdown = @import("../../../../vs/editor/common/markdown/markdownTerminalRenderer.zig");
const markdown_dom = @import("../../../../vs/editor/common/markdown/markdownDomRenderer.zig");
const markdown_css = @import("../../../../vs/editor/common/markdown/markdown_css.zig");
const mermaid_renderer = @import("../../../mermaid-markdown-features/preview-src/markdown/index.zig");
const diagram_zoom = @import("../../../mermaid-markdown-features/preview-src/shared/diagramZoom.zig");
const app_theme = @import("../../../../vs/platform/theme/common/theme.zig");
const icon_presentation = @import("../../../../vs/platform/theme/common/iconPresentation.zig");
const Codicon = @import("../../../../vs/base/common/codicons.zig").Codicon;
const preview_doc = @import("documentRenderer.zig");
const preview_dom = @import("../../preview-src/index.zig");
const scroll_sync = @import("../../preview-src/scroll-sync.zig");
const topmost = @import("topmostLineMonitor.zig");
const scrolling = @import("scrolling.zig");
const preview_config = @import("previewConfig.zig");
const text_mate = @import("../../../../vs/workbench/services/textMate/browser/textMateTokenizationFeature.zig");
const TokenizationRegistry = @import("../../../../vs/editor/common/tokenizationRegistry.zig").TokenizationRegistry;
const TokenizationSupportChangedEvent = @import("../../../../vs/editor/common/languages.zig").TokenizationSupportChangedEvent;
const RequestService = @import("../../../../vs/platform/request/node/requestService.zig").RequestService;
const IClipboardService = @import("../../../../vs/platform/clipboard/common/clipboardService.zig").IClipboardService;
const context_menus = @import("../../../../vs/platform/contextview/browser/contextMenuService.zig");
const webview_context = @import("../../../../vs/workbench/contrib/webview/browser/webviewContext.zig");
const commands_mod = @import("../../../../vs/platform/commands/common/commands.zig");

const base_preview_background = ui.Color{ .r = 30, .g = 30, .b = 33 };
const base_preview_foreground = ui.Color{ .r = 204, .g = 204, .b = 204 };
const base_code_background = ui.Color{ .r = 30, .g = 30, .b = 30 };
const base_active_line_background = ui.Color{ .r = 70, .g = 76, .b = 84 };
const base_divider_color = ui.Color{ .r = 70, .g = 70, .b = 70 };

const EditorDocument = @import("../../../../vs/editor/common/services/editorDocument.zig").EditorDocument;
pub const Click = union(enum) { show_source: usize, open_link: []const u8 };

const Manager = @import("previewManager.zig").MarkdownPreviewManager;

const FindSpan = struct {
    row: usize,
    start: usize,
    end: usize,
};

const FindMatch = struct {
    spans: []const FindSpan,
};

const FindSegment = struct {
    row: usize,
    text: []const u8,
    text_start: usize,
    text_end: usize,
};

const MermaidDrag = struct {
    block_id: u32,
    start_x: i64,
    start_y: i64,
    center_x: f64,
    center_y: f64,
    moved: bool = false,
};

const MermaidHit = struct {
    index: usize,
    x: f64,
    y: f64,
};

pub const FindStateCallback = struct {
    context: *anyopaque,
    notify: *const fn (*anyopaque) void,
};

pub const MarkdownPreview = struct {
    pending_link: ?@import("../../../../vs/base/common/lifecycle.zig").IDisposable = null,
    mermaid: mermaid_renderer.Renderer,
    /// Zoom state keyed by the diagram's SVG data URL. Keys are owned so the
    /// state survives unrelated Markdown reparses (for example a math render
    /// completion) and document reprojections.
    mermaid_zooms: std.StringHashMapUnmanaged(diagram_zoom.State) = .empty,
    mermaid_drag: ?MermaidDrag = null,
    mermaid_wheel_node: ?*ui.Node = null,
    mermaid_suppress_click: bool = false,
    math: @import("markdownRenderWorker.zig").Renderer,
    allocator: Allocator,
    editor: ?*Editor,
    source_document: *EditorDocument,
    editor_dispose_listener: usize,
    runtime: ?*ui.image.Runtime = null,
    base_dir: []u8 = &.{},
    /// Io used by the worker scripts and the remote image transport. The
    /// preview's image store performs the actual reads and fetches.
    async_io: ?Io = null,
    request_service: ?RequestService = null,
    /// Sizes of the images the preview's image store has resolved. The row
    /// projection reserves rows for these; unresolved sources keep alt text.
    image_specs: std.ArrayList(preview_doc.ImageSpec),
    /// The window queue and its WorkerIo. `Node.setSrc` loads images on the
    /// window thread and the store's completion rebuilds the row projection.
    window: ?*dispatch.Queue = null,
    image_changed: bool = false,
    body: @import("../../../../vs/base/browser/ui/viewBody.zig").ViewBody = .{},
    images: *ui.ImageStore,
    content: ?markdown.Content = null,
    document: ?preview_doc.Document = null,
    mounted: ?markdown_dom.MountedDocument = null,
    dom_geometry: ?scroll_sync.DomDocument = null,
    dom_content_height: usize = 0,
    width: usize = 0,
    height: usize = 0,
    /// Zero until `resize` supplies a real pane size; `open()` defers document
    /// wrapping until then so a 1-column throwaway layout is never built.
    content_width: usize = 0,
    pending_start_line: ?f64 = null,
    scroll: usize = 0,
    visible: bool = false,
    dirty: bool = true,
    active_block: u32 = 0,
    last_version: u32 = 0,
    options: preview_config.MarkdownPreviewConfig = .{},
    word_wrap_override: ?bool = null,

    first_update: bool = true,
    force_next_update: bool = false,
    is_scrolling: bool = false,
    scroll_disabled: bool = false,
    pending_reveal: bool = false,
    selection: ui.text_selection.Projection = .{},
    flashed_code_block: ?usize = null,
    copy_feedback: ui.CopyButton.State = .{ .theme = editor_theme.copyButtonTheme(null) },

    monitor: topmost.TopmostLineMonitor = .{},
    monitor_task: dispatch.Task = .{},
    render_completion: dispatch.Task = .{},
    image_completion: dispatch.Task = .{},

    refresh_timer: DeadlineTimer = .{},
    scrolling_timer: DeadlineTimer = .{},
    scroll_disabled_timer: DeadlineTimer = .{},
    reveal_timer: DeadlineTimer = .{},
    find_widget: ?*find_widget_mod.WebviewFindWidget = null,
    find_debounce_timer: DeadlineTimer = .{},
    find_arena: std.heap.ArenaAllocator,
    find_matches: std.ArrayList(FindMatch) = .empty,
    find_query: std.ArrayList(u8) = .empty,
    find_current: ?usize = null,
    find_started: bool = false,
    find_selection_owned: bool = false,
    find_state_callback: ?FindStateCallback = null,
    content_root: ?*ui.Node = null,
    scroll_view: ?*ui.ScrollView = null,
    clipboard: ?IClipboardService = null,
    manager: ?*Manager = null,
    menu_tab: ?*Tab = null,
    view_handler: ViewEventHandler = .{},
    content_listener: usize,
    tokenization_listener: usize,
    last_error: ?anyerror = null,
    theme: ?*const theme_colors_mod.ThemeColors = null,

    pub fn init(allocator: Allocator, editor: *Editor, window: ?*dispatch.Queue) !*MarkdownPreview {
        return initFromDocument(allocator, editor.document, editor, window);
    }

    fn initFromDocument(allocator: Allocator, source: *EditorDocument, editor: ?*Editor, window: ?*dispatch.Queue) !*MarkdownPreview {
        const self = try allocator.create(MarkdownPreview);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .editor = editor,
            .images = undefined,
            .source_document = source,
            .editor_dispose_listener = undefined,
            .content_listener = undefined,
            .tokenization_listener = undefined,
            .image_specs = .empty,
            .window = window,
            .mermaid = .{ .allocator = allocator },
            .math = .{ .allocator = allocator, .script_name = "render-math.mjs" },
            .find_arena = std.heap.ArenaAllocator.init(allocator),
        };
        self.selection.feedback = theme_colors_mod.ThemeColors.flashFeedback(null, window);
        self.selection.repaint_rows = .{ .context = self, .notify = flashChanged };
        errdefer self.image_specs.deinit(self.allocator);
        if (window) |queue| {
            self.monitor_task = .{ .queue = queue, .context = self, .run = onMonitorDeadline };
            self.render_completion = .{ .queue = queue, .context = self, .run = onRenderCompletion, .progress = true };
            self.image_completion = .{ .queue = queue, .context = self, .run = onImageCompletion, .progress = true };
            self.refresh_timer.attachWindow(queue);
            self.scrolling_timer.attachWindow(queue);
            self.scroll_disabled_timer.attachWindow(queue);
            self.reveal_timer.attachWindow(queue);
            self.find_debounce_timer.attachWindow(queue);
            self.mermaid.delivery = &self.render_completion;
            self.math.delivery = &self.render_completion;
        }
        self.base_dir = try documentBaseDir(allocator, source.io, source.path);
        errdefer allocator.free(self.base_dir);
        self.images = try ui.ImageStore.init(allocator, null, self.base_dir);
        errdefer self.images.deinit();
        self.images.setOnChange(.{ .context = self, .notify = onImagesChanged });
        self.images.setOnAnimationFrame(.{ .context = self, .notify = onAnimationFrame });
        self.images.on_runtime_change = .{ .context = self, .notify = onImageRuntimeChanged };
        self.view_handler = ViewEventHandler.init(self, .{
            .onScrollChanged = onScrollChanged,
            .onCursorStateChanged = onCursorStateChanged,
        });
        self.content_listener = try source.model.onDidChangeContentWithContextId(self, onSourceContentChanged);
        errdefer source.model.removeDidChangeContentListener(self.content_listener);
        self.tokenization_listener = try TokenizationRegistry.instance.onDidChange(self, onTokenizationChanged);
        errdefer TokenizationRegistry.instance.unsubscribe(self.tokenization_listener);
        if (editor) |view| {
            self.editor_dispose_listener = try view.on_will_dispose.listen(self, onEditorDispose);
            view.addViewEventHandler(&self.view_handler);
        }
        source.retain();
        self.last_version = source.model.getVersionId();
        self.find_widget = try find_widget_mod.WebviewFindWidget.init(allocator, .{
            .context = self,
            .check_ime_completion_state = true,
            .find = findDelegateFind,
            .update_find = findDelegateUpdate,
            .stop_find = findDelegateStop,
            .focus = findDelegateFocus,
        }, .{ .context = self, .changed = onFindWidgetChanged }, simple_find.Theme.resolve(null));
        errdefer {
            if (self.find_widget) |widget| widget.deinit();
            self.find_widget = null;
        }
        self.find_widget.?.layout(self.width);
        return self;
    }

    /// Attaches the workbench's terminal image runtime. Called once when the
    /// tab is created; a preview created without it keeps alt-text rendering.
    /// The preview's image store uploads and places the images.
    fn surfaceInterface(self: *MarkdownPreview, delegate: *Manager, owner: *Tab) pane_mod.PreviewSurface {
        self.clipboard = delegate.clipboard;
        const Surface = struct {
            fn get(ctx: *anyopaque) *MarkdownPreview {
                return @ptrCast(@alignCast(ctx));
            }
            fn destroy(ctx: *anyopaque) void {
                get(ctx).deinit();
            }
            fn onPaint(ctx: *anyopaque, x: usize, y: usize, w: usize, h: usize) !void {
                try get(ctx).onPaint(x, y, w, h);
            }
            fn resize(ctx: *anyopaque, w: usize, h: usize) !void {
                try get(ctx).resize(w, h);
            }
            fn cancel(ctx: *anyopaque) void {
                get(ctx).cancelImageLoads();
            }
            fn theme(ctx: *anyopaque, palette: ?*const theme_colors_mod.ThemeColors) void {
                get(ctx).setThemeColors(palette);
            }
            // The browser scrolls the focused webview. The terminal body
            // supplies those defaults and copies from the virtual selection.
            fn onKeyDown(ctx: ?*anyopaque, event: *ui.KeyEvent) void {
                if (event.default_prevented) return;
                const tab: *Tab = @ptrCast(@alignCast(ctx.?));
                const surface = tab.markdown_preview orelse return;
                const manager: *Manager = @ptrCast(@alignCast(surface.delegate));
                if (surface.body.element) |body| {
                    const doc = body.ownerDocument();
                    if (ui.text_selection.isCopyKey(event) and doc.text_selection.hasSelectionWithin(body)) {
                        if (doc.text_selection.handleKey(doc, event, .{
                            .context = manager.clipboard.context,
                            .write = manager.clipboard.write_text,
                        })) return;
                    }
                }
                const preview = get(surface.context);
                if (preview.selectionKey(event, manager.clipboard) catch false) {
                    event.preventDefault();
                    event.stopPropagation();
                }
            }
            // Like preview.ts onDidReceiveMessage, resolve the current
            // resource when the gesture completes. Opening it may close
            // this panel or replace its preview synchronously.
            fn onMouse(ctx: ?*anyopaque, event: *ui.MouseEvent) void {
                if (event.default_prevented) return;
                const tab: *Tab = @ptrCast(@alignCast(ctx.?));
                const surface = tab.markdown_preview orelse return;
                const body = surface.body.element orelse return;
                if (event.current_target != body) return;
                const origin = body.boundingRect();
                var local = event.*;
                local.x -|= origin.x.snap();
                local.y -|= origin.y.snap();
                if (event.kind == .move) tab.hideEditorHovers();
                const preview = get(surface.context);
                if (preview.handleMermaidPointer(&local)) {
                    event.preventDefault();
                    event.stopPropagation();
                    return;
                }
                if (event.kind == .wheel) {
                    if (preview.handleMermaidWheel(&local)) {
                        event.preventDefault();
                        event.stopPropagation();
                        return;
                    }
                    if (preview.scroll_view) |view| {
                        if (view.handleWheel(&local)) {
                            event.preventDefault();
                            event.stopPropagation();
                            return;
                        }
                    }
                    preview.scrollBy(local.delta_y);
                    event.preventDefault();
                    event.stopPropagation();
                    return;
                }
                if (event.kind == .down and event.button == .right) {
                    const inside_find = if (preview.find_widget) |w|
                        if (w.rootNode()) |root|
                            if (event.target) |t| root.contains(t) else false
                        else
                            false
                    else
                        false;
                    if (!inside_find and body.ownerDocument().focusedElement() != body) {
                        _ = @import("../../../../vs/base/browser/ui/viewBody.zig").ViewBody.focusElement(body);
                    }
                    const manager: *Manager = @ptrCast(@alignCast(surface.delegate));
                    const target = preview.contextHitNode(event);
                    const link = if (target) |node| MarkdownPreview.ancestorHref(node) else null;
                    preview.showContextMenu(manager, tab, target, link, context_menus.Anchor.mouse(event));
                    event.preventDefault();
                    event.stopPropagation();
                    return;
                }
                if (event.kind == .down and event.button == .left) {
                    if (preview.selection.selection.nonempty()) {
                        preview.selection.clear();
                        preview.clearMountedSelection();
                        preview.requestFindFrame();
                    }
                    const inside_find = if (preview.find_widget) |w|
                        if (w.rootNode()) |root|
                            if (event.target) |t| root.contains(t) else false
                        else
                            false
                    else
                        false;
                    if (!inside_find and body.ownerDocument().focusedElement() != body) {
                        _ = @import("../../../../vs/base/browser/ui/viewBody.zig").ViewBody.focusElement(body);
                    }
                    // Let ui.Document's native DOM text selection own dragging
                    // directly on the semantic Markdown DOM.
                    return;
                }
                if (event.kind == .move) return;
                if (event.kind == .up or event.kind == .click) {
                    if (event.kind == .up and event.button != .left) return;
                    const doc = body.ownerDocument();
                    if (doc.text_selection.suppress_click) return;
                    const click = preview.handleDomClick(&local) orelse return;
                    doc.text_selection.clear();
                    if (event.kind == .up) doc.text_selection.suppress_click = true;
                    event.preventDefault();
                    event.stopPropagation();
                    const manager: *Manager = @ptrCast(@alignCast(surface.delegate));
                    manager.handlePreviewClick(tab, click) catch |err| manager.reportLinkError(err);
                }
            }
            fn setIo(ctx: *anyopaque, io: Io) void {
                get(ctx).setAsyncIo(io);
            }
            fn changed(ctx: *anyopaque, path: []const u8) void {
                const preview = get(ctx);
                if (preview.usesImagePath(path)) preview.refresh(false);
            }
            fn keyDefault(ctx: *anyopaque, event: *const ui.KeyEvent) bool {
                return get(ctx).handleKey(event);
            }
            fn showFind(ctx: *anyopaque) void {
                get(ctx).showFind();
            }
            fn hideFind(ctx: *anyopaque) void {
                get(ctx).hideFind();
            }
            fn runFind(ctx: *anyopaque, previous: bool) void {
                get(ctx).runFindAction(previous);
            }
        };
        return .{
            .delegate = delegate,
            .custom_editor_view_type = if (owner.file_input != null) Manager.custom_editor_view_type else null,
            .resolve_copy = if (owner.file_input != null) Manager.resolveCustomTextEditor else null,
            .body = &self.body,
            .listener = .{
                .context = owner,
                .key_down = Surface.onKeyDown,
                .mouse_down = Surface.onMouse,
                .mouse_move = Surface.onMouse,
                .mouse_up = Surface.onMouse,
                .click = Surface.onMouse,
                .wheel = Surface.onMouse,
            },
            .key_default = Surface.keyDefault,
            .theme = Surface.theme,
            .cancel_images = Surface.cancel,
            .context = self,
            .destroy = Surface.destroy,
            .on_paint = Surface.onPaint,
            .resize = Surface.resize,
            .set_async_io = Surface.setIo,
            .resource_changed = Surface.changed,
            .find = .{
                .context = self,
                .show = Surface.showFind,
                .hide = Surface.hideFind,
                .run = Surface.runFind,
            },
        };
    }

    pub fn setImageRuntime(self: *MarkdownPreview, runtime: ?*ui.image.Runtime) void {
        const changed = self.runtime != runtime;
        self.runtime = runtime;
        if (changed) self.images.setRuntime(runtime);
        self.dirty = true;
        // A different runtime may change whether Mermaid can publish images,
        // and even the same runtime may just have changed its protocol.
        self.force_next_update = true;
        if (self.content != null) self.refresh(false);
    }

    fn supportsImages(self: *const MarkdownPreview) bool {
        if (self.runtime) |runtime| {
            if (runtime.enabled()) return true;
        }
        if (self.body.element) |holder| {
            if (holder.ownerDocument().supportsImages()) return true;
        }
        return false;
    }

    fn mermaidOptions(self: *const MarkdownPreview) mermaid_renderer.Options {
        const images = self.supportsImages();
        var theme: mermaid_renderer.Theme = .dark;
        if (self.theme) |palette| {
            if (!app_theme.isDark(palette.theme.theme_type)) theme = .default;
        }
        return .{ .images = images, .theme = theme };
    }

    /// The window-owned Io (`ui.WorkerIo`). Image sources load as fibers on the
    /// window thread; previews without a window (unit tests) keep alt text.
    fn imageIo(self: *const MarkdownPreview) ?Io {
        const window = self.window orelse return null;
        const scheduler = window.scheduler orelse return null;
        return scheduler.io();
    }

    /// Routes a host image fetch through the ported request service, keeping
    /// the proxy settings and the 30 s deadline at the platform boundary. The
    /// status and headers travel with the body so the surface's HTTP cache can
    /// apply WebKit's store/reuse policy; revalidation headers from the cache
    /// are forwarded on the request.
    fn fetchRemoteImage(
        context: *anyopaque,
        allocator: Allocator,
        _: Io,
        request: ui.HttpRequest,
    ) anyerror!ui.HttpResponse {
        const self: *MarkdownPreview = @ptrCast(@alignCast(context));
        const service = if (self.request_service) |*value| value else return error.NoRequestService;
        const request_types = @import("../../../../vs/base/parts/request/common/request.zig");
        var headers = request_types.IHeaders.init(allocator);
        defer headers.deinit();
        for (request.headers) |header| try headers.append(header.name, header.value);
        const options = request_types.IRequestOptions{
            .url = request.url,
            .headers = &headers,
            .call_site = "markdownPreview.image",
            .timeout = 30_000,
        };
        var request_context = service.request(options) catch return error.FetchFailed;
        defer request_context.deinit();
        var response_headers = ui.http_cache.HeaderList.init(allocator);
        errdefer response_headers.deinit();
        for (request_context.headers.items.items) |header| {
            try response_headers.append(header.name, header.value);
        }
        const status = request_context.status_code orelse return error.FetchFailed;
        const body = try allocator.dupe(u8, request_context.body.bytes);
        return .{ .status = status, .headers = response_headers, .body = body };
    }

    fn onImageRuntimeChanged(context: *anyopaque) void {
        const self: *MarkdownPreview = @ptrCast(@alignCast(context));
        self.dirty = true;
        // A protocol change also affects whether Mermaid produces images.
        self.forceRefresh() catch |err| {
            self.last_error = err;
        };
    }

    fn onImagesChanged(context: *anyopaque) void {
        const self: *MarkdownPreview = @ptrCast(@alignCast(context));
        self.image_changed = true;
        self.image_completion.post();
    }

    fn onAnimationFrame(context: *anyopaque) void {
        const self: *MarkdownPreview = @ptrCast(@alignCast(context));
        self.requestFindFrame();
    }

    fn onImageCompletion(context: *anyopaque, _: i64, _: bool) bool {
        const self: *MarkdownPreview = @ptrCast(@alignCast(context));
        if (!self.image_changed) return false;
        self.image_changed = false;
        self.rebuildDocumentAfterImages();
        return true;
    }

    /// Enables asynchronous local image reads and remote image requests.
    /// Called by the workbench when it creates the preview.
    pub fn setAsyncIo(self: *MarkdownPreview, io: Io) void {
        if (self.async_io != null) return;
        self.async_io = io;
        self.mermaid.io = io;
        self.math.io = io;
        self.request_service = RequestService.init(self.allocator, dispatch.backingIo(io));
        self.images.setRemoteFetch(.{ .context = self, .fetch = fetchRemoteImage });
    }

    pub fn setThemeColors(self: *MarkdownPreview, palette: ?*const theme_colors_mod.ThemeColors) void {
        self.theme = palette;
        self.copy_feedback.theme = editor_theme.copyButtonTheme(if (palette) |colors| colors.interface() else null);
        self.selection.feedback = theme_colors_mod.ThemeColors.flashFeedback(palette, self.window);
        if (self.find_widget) |widget| widget.setTheme(simple_find.Theme.resolve(palette));
        self.dirty = true;
        // Raw HTML `var(--vscode-*)`, `<kbd>` colors and the Mermaid image
        // theme are resolved while the lines are parsed, unlike paint-time row
        // colors.
        self.force_next_update = true;
        if (self.content != null) self.refresh(false);
    }

    fn onEditorDispose(_: void, self: *MarkdownPreview) anyerror!void {
        self.editor.?.removeViewEventHandler(&self.view_handler);
        self.editor = null;
    }

    pub fn setFindStateCallback(self: *MarkdownPreview, callback: ?FindStateCallback) void {
        self.find_state_callback = callback;
    }

    pub fn findWidgetVisible(self: *const MarkdownPreview) bool {
        const widget = self.find_widget orelse return false;
        return widget.isVisible();
    }

    pub fn findWidgetFocused(self: *const MarkdownPreview) bool {
        const widget = self.find_widget orelse return false;
        return widget.isFocused();
    }

    fn notifyFindState(self: *const MarkdownPreview) void {
        if (self.find_state_callback) |callback| callback.notify(callback.context);
    }

    fn requestFindFrame(self: *const MarkdownPreview) void {
        if (self.body.element) |element| {
            if (element.ownerDocument().defaultView()) |window| window.requestPresentation();
        }
    }

    fn onFindWidgetChanged(context: *anyopaque) void {
        const self: *MarkdownPreview = @ptrCast(@alignCast(context));
        self.notifyFindState();
        self.requestFindFrame();
    }

    fn ensureFindWidgetMounted(self: *MarkdownPreview) !void {
        const widget = self.find_widget orelse return;
        const holder = self.body.element orelse return;
        try widget.mount(holder);
        widget.layout(self.width);
        if (widget.rootNode()) |root| {
            if (root.parent == holder and root.nextSibling() != null) {
                _ = try holder.appendChild(root);
            }
        }
    }

    pub fn showFind(self: *MarkdownPreview) void {
        const widget = self.find_widget orelse return;
        widget.setTheme(simple_find.Theme.resolve(self.theme));
        widget.reveal(null, true);
        self.ensureFindWidgetMounted() catch |err| {
            self.last_error = err;
            return;
        };
        widget.focusFindBox();
        self.notifyFindState();
        self.requestFindFrame();
    }

    pub fn hideFind(self: *MarkdownPreview) void {
        const widget = self.find_widget orelse return;
        widget.hide(true);
        self.notifyFindState();
        self.requestFindFrame();
    }

    pub fn runFindAction(self: *MarkdownPreview, previous: bool) void {
        const widget = self.find_widget orelse return;
        widget.find(previous);
    }

    pub fn suspendFind(self: *MarkdownPreview) void {
        const widget = self.find_widget orelse return;
        if (!widget.isVisible() and !widget.isFocused() and self.find_matches.items.len == 0) return;
        widget.suspendFind(true);
        self.notifyFindState();
    }

    fn findDelegateFind(context: *anyopaque, value: []const u8, previous: bool) void {
        const self: *MarkdownPreview = @ptrCast(@alignCast(context));
        if (!self.find_started) {
            findDelegateUpdate(context, value);
            return;
        }
        if (self.find_matches.items.len == 0) return;
        const current = self.find_current orelse 0;
        const count = self.find_matches.items.len;
        const next = if (previous)
            (if (current == 0) count - 1 else current - 1)
        else
            (current + 1) % count;
        self.selectFindMatch(next);
    }

    fn findDelegateUpdate(context: *anyopaque, value: []const u8) void {
        const self: *MarkdownPreview = @ptrCast(@alignCast(context));
        self.find_query.clearRetainingCapacity();
        self.find_query.appendSlice(self.allocator, value) catch |err| {
            self.last_error = err;
            return;
        };
        if (self.find_selection_owned) {
            self.selection.selection.clear();
            self.find_selection_owned = false;
        }
        if (self.window != null) {
            self.find_debounce_timer.schedule(self.clockIo(), 200, onFindDebounce, self);
        } else {
            self.runFindNow() catch |err| {
                self.last_error = err;
            };
        }
    }

    fn findDelegateStop(context: *anyopaque, keep_selection: bool) void {
        const self: *MarkdownPreview = @ptrCast(@alignCast(context));
        self.stopFind(keep_selection);
    }

    fn findDelegateFocus(context: *anyopaque) void {
        const self: *MarkdownPreview = @ptrCast(@alignCast(context));
        if (self.body.element) |element| _ = @import("../../../../vs/base/browser/ui/viewBody.zig").ViewBody.focusElement(element);
    }

    fn onFindDebounce(context: *anyopaque) void {
        const self: *MarkdownPreview = @ptrCast(@alignCast(context));
        self.runFindNow() catch |err| {
            self.last_error = err;
        };
    }

    fn clearFindMatches(self: *MarkdownPreview) void {
        _ = self.find_arena.reset(.retain_capacity);
        self.find_matches.clearRetainingCapacity();
        self.find_current = null;
    }

    fn stopFind(self: *MarkdownPreview, keep_selection: bool) void {
        self.find_debounce_timer.cancel();
        var retained: ?struct { anchor: ui.text_selection.Position, head: ui.text_selection.Position } = null;
        if (keep_selection) {
            if (self.find_current) |index| {
                if (index < self.find_matches.items.len) {
                    const match = self.find_matches.items[index];
                    if (match.spans.len > 0) {
                        retained = .{
                            .anchor = .{ .row = match.spans[0].row, .column = match.spans[0].start },
                            .head = .{
                                .row = match.spans[match.spans.len - 1].row,
                                .column = match.spans[match.spans.len - 1].end,
                            },
                        };
                    }
                }
            }
        }
        const had_matches = self.find_matches.items.len > 0;
        const active = self.find_started or had_matches or self.find_selection_owned;
        self.clearFindMatches();
        self.find_started = false;
        self.find_debounce_timer.cancel();
        if (retained) |range| {
            self.selection.selection.anchor = range.anchor;
            self.selection.selection.head = range.head;
            self.selection.selection.dragging = false;
            self.selection.selection.unit = null;
            self.selection.selection.moved = false;
            self.find_selection_owned = true;
        } else if (!keep_selection and self.find_selection_owned) {
            self.selection.selection.clear();
            self.find_selection_owned = false;
        }
        if (active) {
            self.dirty = true;
            self.requestFindFrame();
        }
        if (self.find_widget) |widget| widget.onDidStopFind();
    }

    fn stopFindOnContentChange(self: *MarkdownPreview) void {
        if (self.find_started or self.find_matches.items.len > 0 or self.find_selection_owned) {
            self.stopFind(false);
        }
    }

    fn runFindNow(self: *MarkdownPreview) !void {
        self.find_debounce_timer.cancel();
        if (self.find_query.items.len == 0) {
            self.clearFindMatches();
            self.find_started = false;
            if (self.find_widget) |widget| widget.onDidStopFind();
            self.dirty = true;
            self.requestFindFrame();
            return;
        }
        try self.computeFindMatches(self.find_query.items);
        self.find_started = true;
        if (self.find_matches.items.len == 0) {
            self.find_current = null;
            self.dirty = true;
            if (self.find_widget) |widget| widget.setHasFindResult(false);
            self.requestFindFrame();
            return;
        }
        const anchor_row = if (self.selection.selection.anchor) |position|
            position.row
        else
            self.scroll;
        var chosen: usize = 0;
        for (self.find_matches.items, 0..) |match, index| {
            if (match.spans.len == 0) continue;
            if (match.spans[0].row >= anchor_row) {
                chosen = index;
                break;
            }
        }
        self.selectFindMatch(chosen);
    }

    fn selectFindMatch(self: *MarkdownPreview, index: usize) void {
        if (index >= self.find_matches.items.len) return;
        self.find_current = index;
        const match = self.find_matches.items[index];
        if (match.spans.len > 0) self.revealFindRow(match.spans[0].row);
        self.dirty = true;
        if (self.find_widget) |widget| widget.setHasFindResult(true);
        self.requestFindFrame();
    }

    fn revealFindRow(self: *MarkdownPreview, row: usize) void {
        if (self.height == 0) return;
        if (row < self.scroll or row >= self.scroll + self.height) {
            const centered = row -| (self.height / 2);
            self.setScroll(centered, .preview);
        }
    }

    fn recomputeFindAfterLayout(self: *MarkdownPreview) void {
        if (!self.find_started or self.find_query.items.len == 0) {
            self.clearFindMatches();
            return;
        }
        const previous_row = if (self.find_current) |index|
            if (index < self.find_matches.items.len and self.find_matches.items[index].spans.len > 0)
                self.find_matches.items[index].spans[0].row
            else
                self.scroll
        else
            self.scroll;
        self.computeFindMatches(self.find_query.items) catch |err| {
            self.last_error = err;
            return;
        };
        if (self.find_matches.items.len == 0) {
            self.find_current = null;
            if (self.find_widget) |widget| widget.refreshHasFindResult(false);
            self.dirty = true;
            self.requestFindFrame();
            return;
        }
        var chosen: usize = 0;
        for (self.find_matches.items, 0..) |match, index| {
            if (match.spans.len == 0) continue;
            if (match.spans[0].row >= previous_row) {
                chosen = index;
                break;
            }
        }
        self.find_current = chosen;
        self.dirty = true;
        if (self.find_widget) |widget| widget.refreshHasFindResult(true);
        self.requestFindFrame();
    }

    fn computeFindMatches(self: *MarkdownPreview, query: []const u8) !void {
        self.clearFindMatches();
        if (query.len == 0) return;
        const document = if (self.document) |*value| value else return;
        var regex = strings.createRegExp(self.allocator, query, false, false, .{ .ignore_case = true }) catch return;
        defer regex.deinit();

        var scratch = std.heap.ArenaAllocator.init(self.allocator);
        defer scratch.deinit();
        const sa = scratch.allocator();
        var row: usize = 0;
        while (row < document.rows.len) {
            var text: std.ArrayList(u8) = .empty;
            var segments: std.ArrayList(FindSegment) = .empty;
            while (row < document.rows.len) {
                const info = document.rows[row];
                if (segments.items.len > 0 and info.copy_info.join == .newline) break;
                if (segments.items.len > 0 and info.copy_info.join == .space) try text.append(sa, ' ');
                const row_text = try document.rowText(sa, row);
                const start = text.items.len;
                try text.appendSlice(sa, row_text);
                const end = text.items.len;
                try segments.append(sa, .{ .row = row, .text = row_text, .text_start = start, .text_end = end });
                row += 1;
            }
            if (text.items.len == 0) continue;
            var iterator = regex.searchIterator(text.items, 0);
            while (iterator.next()) |result| {
                const length = result.length();
                if (length == 0) continue;
                const match_start = result.index();
                const match_end = match_start + length;
                var spans: std.ArrayList(FindSpan) = .empty;
                for (segments.items) |segment| {
                    if (segment.text_end <= match_start) continue;
                    if (segment.text_start >= match_end) break;
                    const from = @max(match_start, segment.text_start) - segment.text_start;
                    const to = @min(match_end, segment.text_end) - segment.text_start;
                    if (to <= from) continue;
                    const start_col = markdown.textWidth(segment.text[0..from]);
                    const end_col = markdown.textWidth(segment.text[0..to]);
                    if (end_col <= start_col) continue;
                    try spans.append(sa, .{ .row = segment.row, .start = start_col, .end = end_col });
                }
                if (spans.items.len == 0) continue;
                const owned = try self.find_arena.allocator().dupe(FindSpan, spans.items);
                try self.find_matches.append(self.allocator, .{ .spans = owned });
            }
        }
    }

    fn findMatchBackground(self: *const MarkdownPreview, current: bool) ui.Color {
        const fallback: ui.Color = if (current) .{ .r = 200, .g = 120, .b = 0 } else .{ .r = 80, .g = 70, .b = 20 };
        if (self.theme) |palette| {
            return palette.colorOr(if (current) "editor.findMatchBackground" else "editor.findMatchHighlightBackground", fallback);
        }
        return fallback;
    }

    fn findMatchForeground(self: *const MarkdownPreview, current: bool) ?ui.Color {
        if (self.theme) |palette| {
            return palette.colorOptional(if (current) "editor.findMatchForeground" else "editor.findMatchHighlightForeground");
        }
        return null;
    }

    fn applyDomFindHighlights(self: *MarkdownPreview, root: *ui.Node) !void {
        if (!self.find_started or self.find_query.items.len == 0 or self.find_matches.items.len == 0) return;
        var regex = strings.createRegExp(self.allocator, self.find_query.items, false, false, .{ .ignore_case = true }) catch return;
        defer regex.deinit();
        var match_index: usize = 0;
        try self.highlightFindNode(root, &regex, &match_index);
    }

    fn highlightFindNode(self: *MarkdownPreview, node: *ui.Node, regex: anytype, match_index: *usize) !void {
        if (node.isElement()) {
            if (node.computedUserSelect() == .none) return;
            if (node.isTag(.button) or node.isTag(.img)) return;
            var child = node.firstChild();
            while (child) |current| {
                const next = current.nextSibling();
                try self.highlightFindNode(current, regex, match_index);
                child = next;
            }
            return;
        }
        const text = node.textData();
        if (text.len == 0) return;
        const parent = node.parent orelse return;
        const doc = node.ownerDocument();
        var iterator = regex.searchIterator(text, 0);
        const first = iterator.next() orelse return;
        if (first.length() == 0) return;

        const base_paint = node.paintStyle().?.*;
        const base_style = ui.Style{
            .color = base_paint.color,
            .background = base_paint.background,
            .bold = base_paint.bold,
            .italic = base_paint.italic,
            .underline = base_paint.underline,
            .underline_style = if (base_paint.underline == true) base_paint.underline_style else null,
            .strikethrough = base_paint.strikethrough,
            .dim = base_paint.dim,
            .reverse = base_paint.reverse,
        };
        var cursor: usize = 0;
        var maybe_match: ?@TypeOf(first) = first;
        while (maybe_match) |m| : (maybe_match = iterator.next()) {
            const len = m.length();
            if (len == 0) continue;
            const start = m.index();
            const end = start + len;
            if (start > cursor) {
                const before = try doc.createText(text[cursor..start]);
                try before.setStyle(base_style);
                _ = try parent.insertBefore(before, node);
            }
            const is_current = self.find_current != null and match_index.* == self.find_current.?;
            match_index.* += 1;
            const mark = try doc.createElement(.mark);
            var mark_style = base_style;
            mark_style.background = self.findMatchBackground(is_current);
            if (self.findMatchForeground(is_current)) |fg| mark_style.color = fg;
            try mark.setStyle(mark_style);
            _ = try mark.appendText(text[start..end]);
            _ = try parent.insertBefore(mark, node);
            cursor = end;
        }
        if (cursor < text.len) {
            const after = try doc.createText(text[cursor..]);
            try after.setStyle(base_style);
            _ = try parent.insertBefore(after, node);
        }
        _ = parent.removeChild(node);
    }

    fn clearMountedSelection(self: *MarkdownPreview) void {
        const mounted = if (self.mounted) |*m| m else return;
        for (mounted.blocks.items) |blk| {
            if (blk.content_node.isTag(.table)) {
                var section = blk.content_node.firstChild();
                while (section) |sec| : (section = sec.nextSibling()) {
                    var tr = sec.firstChild();
                    while (tr) |row_node| : (tr = row_node.nextSibling()) {
                        if (row_node.isTag(.tr)) row_node.setTextSelection(null);
                    }
                }
            } else if (blk.content_node.isTag(.code)) {
                var ln = blk.content_node.firstChild();
                while (ln) |line_node| : (ln = line_node.nextSibling()) line_node.setTextSelection(null);
            } else {
                blk.content_node.setTextSelection(null);
            }
        }
    }

    fn setCodeFlash(code_node: *ui.Node, flash: ?ui.text_selection.Paint) void {
        var child = code_node.firstChild();
        if (child == null) {
            code_node.setTextFlash(flash);
            return;
        }
        while (child) |line_node| : (child = line_node.nextSibling()) {
            line_node.setTextFlash(flash);
        }
    }

    fn applyDomSelectionAndFlash(self: *MarkdownPreview, body_wrap: *ui.Node) void {
        const mounted = if (self.mounted) |*m| m else return;
        for (mounted.code_blocks.items) |cb| setCodeFlash(cb.code, null);
        if (self.selection.flash.effect.active()) {
            if (self.flashed_code_block) |idx| {
                if (idx < mounted.code_blocks.items.len) {
                    const colors = if (self.selection.feedback) |fb| fb.colors else ui.SelectionFlash.Colors{};
                    const code_node = mounted.code_blocks.items[idx].code;
                    setCodeFlash(code_node, .{
                        .range = .{ .start = 0, .end = std.math.maxInt(usize) },
                        .background = colors.background,
                        .foreground = colors.foreground,
                    });
                }
            }
        } else {
            self.flashed_code_block = null;
        }
        if (!self.selection.selection.nonempty()) return;
        const wrap_top = body_wrap.boundingRect().floatY();
        const bg = if (self.theme) |palette|
            palette.colorOr("editor.selectionBackground", (ui.text_selection.Paint{ .range = .{ .start = 0, .end = 0 } }).background)
        else
            (ui.text_selection.Paint{ .range = .{ .start = 0, .end = 0 } }).background;
        for (mounted.blocks.items) |blk| {
            if (blk.content_node.isTag(.table)) {
                var section = blk.content_node.firstChild();
                while (section) |sec| : (section = sec.nextSibling()) {
                    var tr = sec.firstChild();
                    while (tr) |row_node| : (tr = row_node.nextSibling()) {
                        if (!row_node.isTag(.tr)) continue;
                        const row_y: usize = @intFromFloat(@max(0, @round(row_node.boundingRect().floatY() - wrap_top)));
                        if (self.selection.selection.rowRange(row_y)) |range| {
                            row_node.setTextSelection(.{
                                .range = range,
                                .background = bg,
                            });
                        }
                    }
                }
                continue;
            }
            if (blk.content_node.isTag(.code)) {
                var ln = blk.content_node.firstChild();
                while (ln) |line_node| : (ln = line_node.nextSibling()) {
                    const row_y: usize = @intFromFloat(@max(0, @round(line_node.boundingRect().floatY() - wrap_top)));
                    if (self.selection.selection.rowRange(row_y)) |range| {
                        line_node.setTextSelection(.{
                            .range = range,
                            .background = bg,
                        });
                    }
                }
                continue;
            }
            const rect = blk.content_node.boundingRect();
            const start_row: usize = @intFromFloat(@max(0, @round(rect.floatY() - wrap_top)));
            const end_row = start_row + @max(rect.h.snap(), 1);
            var row = start_row;
            while (row < end_row) : (row += 1) {
                if (self.selection.selection.rowRange(row)) |range| {
                    blk.content_node.setTextSelection(.{
                        .range = range,
                        .background = bg,
                    });
                    break;
                }
            }
        }
    }

    fn clockIo(self: *const MarkdownPreview) Io {
        return if (self.window) |window| window.io else self.source_document.io;
    }

    pub fn deinit(self: *MarkdownPreview) void {
        if (self.pending_link) |pending| pending.dispose();
        self.selection.clear();
        TokenizationRegistry.instance.unsubscribe(self.tokenization_listener);
        self.releaseMermaidDrag();
        self.clearMermaidZooms();
        self.mermaid_zooms.deinit(self.allocator);
        self.mermaid.deinit();
        self.math.deinit();
        self.render_completion.schedule(null);
        self.monitor_task.schedule(null);
        if (self.request_service) |*service| service.deinit();
        self.request_service = null;
        self.image_specs.deinit(self.allocator);
        if (self.base_dir.len > 0) self.allocator.free(self.base_dir);
        self.source_document.model.removeDidChangeContentListener(self.content_listener);
        if (self.editor) |editor| {
            editor.on_will_dispose.unlisten(self.editor_dispose_listener);
            editor.removeViewEventHandler(&self.view_handler);
        }
        self.source_document.release();
        self.refresh_timer.cancel();
        self.scrolling_timer.cancel();
        self.scroll_disabled_timer.cancel();
        self.reveal_timer.cancel();
        self.find_debounce_timer.cancel();
        if (self.find_widget) |widget| {
            widget.deinit();
            self.find_widget = null;
        }
        self.find_matches.deinit(self.allocator);
        self.find_query.deinit(self.allocator);
        self.find_arena.deinit();
        self.clearMountedDom();
        if (self.document) |*document| document.deinit();
        if (self.content) |*content| content.deinit();
        if (self.scroll_view) |view| self.allocator.destroy(view);
        self.scroll_view = null;
        self.body.deinit();
        self.images.deinit();
        self.allocator.destroy(self);
    }

    /// Cancels in-flight image loads on host shutdown.
    pub fn cancelImageLoads(self: *MarkdownPreview) void {
        self.images.cancelPending();
    }

    /// Drops the terminal image data/placements while keeping the decoded
    /// payload; the next paint re-uploads it. Used after a protocol or terminal
    /// resize cleared the screen.
    fn invalidateImages(self: *MarkdownPreview) void {
        self.images.invalidateTerminal();
        self.dirty = true;
    }

    pub fn setConfig(self: *MarkdownPreview, config: preview_config.MarkdownPreviewConfig) void {
        if (preview_config.MarkdownPreviewConfig.eql(self.options, config)) return;
        const render_changed = self.options.preview_breaks != config.preview_breaks or self.options.math_enabled != config.math_enabled;
        const selection_changed = self.options.mark_editor_selection != config.mark_editor_selection;
        if (self.options.word_wrap != config.word_wrap) self.word_wrap_override = null;
        self.options = config;
        if (render_changed) {
            self.forceRefresh() catch {};
        } else if (selection_changed) {
            self.updateActiveBlock();
            self.dirty = true;
        }
    }

    pub fn resize(self: *MarkdownPreview, width: usize, height: usize) !void {
        if (self.width == width and self.height == height) return;
        self.width = width;
        self.height = height;
        if (width == 0 or height == 0) {
            self.dirty = true;
            return;
        }
        const next_content_width = @max(width -| 2, 1);
        const width_changed = self.content_width != next_content_width;
        if (width_changed) {
            self.releaseMermaidDrag();
            self.clearMermaidZooms();
        }
        self.content_width = next_content_width;
        self.invalidateImages();
        if (self.content) |*content| {
            if (self.document == null or width_changed) {
                if (self.document) |*document| {
                    document.deinit();
                    self.document = null;
                }
                self.document = try self.buildDocument(content);
                self.selection.clear();
                self.recomputeFindAfterLayout();
                if (self.pending_start_line) |line| {
                    self.pending_start_line = null;
                    self.scrollToSourceLine(line);
                }
                self.updateActiveBlock();
            }
            self.clampScroll();
        }
        if (self.find_widget) |widget| widget.layout(width);
        self.dirty = true;
    }

    pub fn openFromEditor(self: *MarkdownPreview, editor: *Editor) !void {
        return self.open(topmost.getVisibleLine(editor));
    }

    pub fn open(self: *MarkdownPreview, start_line: ?f64) !void {
        self.visible = true;
        if (self.content == null or self.force_next_update or self.last_version != self.source_document.model.getVersionId()) {
            try self.updatePreview(self.force_next_update);
            self.force_next_update = false;
        }
        self.first_update = false;
        if (self.document != null) {
            self.pending_start_line = null;
            if (start_line) |line| self.scrollToSourceLine(line);
        } else {
            self.pending_start_line = start_line;
        }
        self.dirty = true;
    }

    pub fn close(self: *MarkdownPreview) void {
        self.copy_feedback.copied = null;
        self.selection.clear();
        self.releaseMermaidDrag();
        self.mermaid_suppress_click = false;
        self.visible = false;
        self.refresh_timer.cancel();
    }

    pub fn refresh(self: *MarkdownPreview, force: bool) void {
        if (force) self.force_next_update = true;
        if (!self.visible) {
            self.dirty = true;
            return;
        }
        if (self.first_update or self.content == null) {
            self.updatePreview(force) catch |err| {
                self.last_error = err;
            };
            self.first_update = false;
            return;
        }
        if (!self.refresh_timer.isScheduled()) {
            self.refresh_timer.schedule(self.clockIo(), 300, refreshDue, self);
        }
        self.first_update = false;
    }

    pub fn forceRefresh(self: *MarkdownPreview) !void {
        self.refresh_timer.cancel();
        self.force_next_update = false;
        try self.updatePreview(true);
    }

    fn clearMountedDom(self: *MarkdownPreview) void {
        if (self.dom_geometry) |*geom| geom.deinit();
        self.dom_geometry = null;
        if (self.mounted) |*m| m.deinit();
        self.mounted = null;
        self.dom_content_height = 0;
    }

    pub fn scrollToSourceLine(self: *MarkdownPreview, line: f64) void {
        if (self.is_scrolling) return;
        const target = if (self.dom_geometry) |*geom|
            scroll_sync.scrollToRevealSourceLine(geom, line, @floatFromInt(self.scroll))
        else if (self.document) |*doc|
            scroll_sync.scrollToRevealSourceLine(doc, line, @floatFromInt(self.scroll))
        else
            return;
        const value = target orelse return;
        self.setScroll(@intFromFloat(@floor(@max(value, 0))), .editor);
    }

    pub fn scrollToAnchor(self: *MarkdownPreview, fragment: []const u8) bool {
        if (self.dom_geometry) |*geom| {
            const element = geom.anchorElement(fragment) orelse return false;
            self.setScroll(@intFromFloat(@floor(@max(element.top, 0))), .preview);
            return true;
        }
        const document = if (self.document) |*value| value else return false;
        const element = document.anchorElement(fragment) orelse return false;
        self.setScroll(@intFromFloat(@floor(@max(element.top, 0))), .preview);
        return true;
    }

    fn onRenderCompletion(context: *anyopaque, _: i64, _: bool) bool {
        const self: *MarkdownPreview = @ptrCast(@alignCast(context));
        const math_updated = self.math.poll();
        const mermaid_updated = self.mermaid.poll();
        if (!math_updated and !mermaid_updated) return false;
        self.updatePreview(false) catch |err| {
            self.last_error = err;
        };
        return true;
    }

    fn onMonitorDeadline(context: *anyopaque, now: i64, _: bool) bool {
        const self: *MarkdownPreview = @ptrCast(@alignCast(context));
        const line = self.monitor.poll(now) orelse return false;
        if (!self.visible or self.is_scrolling) return false;
        self.scrollToSourceLine(line);
        return true;
    }

    pub fn onPaint(self: *MarkdownPreview, x: usize, y: usize, w: usize, h: usize) !void {
        if (!self.visible or w == 0 or h == 0) return;
        if (self.content_width == 0) try self.resize(w, h);
        const body = try self.body.layout(x, y, w, h, null);
        try body.setTestId("markdown.preview");
        if (self.dirty) try self.buildNodes();
    }

    /// The pointer shape under a preview-relative cell. The content root is
    /// text; link spans and the scrollbar track override it.
    pub fn pointerAt(self: *MarkdownPreview, x: usize, y: usize) !?ui.Pointer {
        if (!self.visible) return null;
        if (self.dirty) try self.buildNodes();
        const root = self.body.element orelse return null;
        const origin = root.boundingRect();
        return root.ownerDocument().defaultView().?.pointerAt(x + origin.x.snap(), y + origin.y.snap());
    }

    fn flashChanged(context: *anyopaque) void {
        const self: *MarkdownPreview = @ptrCast(@alignCast(context));
        self.dirty = true;
    }

    /// Native webviews scroll the focused document with navigation keys.
    /// Vim-style preview navigation (`j`/`k`, `Ctrl-D`/`Ctrl-U`, `/`) is a
    /// terminal product addition, always on like Vim list navigation.
    fn selectionKey(self: *MarkdownPreview, event: *const ui.KeyEvent, clipboard: IClipboardService) !bool {
        if (self.document) |*document| {
            if (try self.selection.handleKey(document.rowSource(), self.allocator, event, .{ .context = clipboard.context, .write = clipboard.write_text })) return true;
        }
        return false;
    }

    fn handleKey(self: *MarkdownPreview, event: *const ui.KeyEvent) bool {
        if (event.mods.alt or event.mods.ctrl) return false;
        const movement: Movement = switch (event.key) {
            .up => .scrollUp,
            .down => .scrollDown,
            .page_up => .pageUp,
            .page_down => .pageDown,
            .home => .scrollToTop,
            .end => .scrollToBottom,
            else => return false,
        };
        self.navigate(movement, 1);
        return true;
    }

    // The terminal webview exposes browser scroll operations to Action2.
    pub const Movement = enum { scrollUp, scrollDown, halfPageUp, halfPageDown, pageUp, pageDown, scrollToTop, scrollToBottom };

    pub fn navigate(self: *MarkdownPreview, movement: Movement, count: usize) void {
        const half_page = @max(self.height / 2, 1) *| count;
        const page = self.height *| count;
        self.setScroll(switch (movement) {
            .scrollUp => self.scroll -| count,
            .scrollDown => self.scroll +| count,
            .halfPageUp => self.scroll -| half_page,
            .halfPageDown => self.scroll +| half_page,
            .pageUp => self.scroll -| page,
            .pageDown => self.scroll +| page,
            .scrollToTop => 0,
            .scrollToBottom => self.maxScroll(),
        }, .preview);
    }

    fn clearMermaidZooms(self: *MarkdownPreview) void {
        var iterator = self.mermaid_zooms.iterator();
        while (iterator.next()) |entry| self.allocator.free(entry.key_ptr.*);
        self.mermaid_zooms.clearRetainingCapacity();
    }

    fn mermaidZoomState(self: *const MarkdownPreview, url: []const u8) diagram_zoom.State {
        return self.mermaid_zooms.get(url) orelse .{};
    }

    fn setMermaidZoomState(self: *MarkdownPreview, url: []const u8, state: diagram_zoom.State) !void {
        if (std.meta.eql(state, diagram_zoom.State{})) {
            self.removeMermaidZoom(url);
            return;
        }
        if (self.mermaid_zooms.getPtr(url)) |current| {
            current.* = state;
            return;
        }
        const key = try self.allocator.dupe(u8, url);
        errdefer self.allocator.free(key);
        try self.mermaid_zooms.put(self.allocator, key, state);
    }

    fn removeMermaidZoom(self: *MarkdownPreview, url: []const u8) void {
        if (self.mermaid_zooms.fetchRemove(url)) |entry| self.allocator.free(entry.key);
    }

    fn mermaidPlacementIndex(self: *const MarkdownPreview, block_id: u32) ?usize {
        const document = if (self.document) |*value| value else return null;
        for (document.images, 0..) |placement, index| {
            if (placement.mermaid and placement.block_id == block_id) return index;
        }
        return null;
    }

    fn mermaidBase(placement: preview_doc.ImagePlacement) diagram_zoom.Size {
        return .{ .cols = placement.cols, .rows = placement.rows };
    }

    fn mermaidContainer(self: *const MarkdownPreview, placement: preview_doc.ImagePlacement) diagram_zoom.Size {
        return .{
            .cols = if (placement.container_cols > 0) placement.container_cols else @max(self.content_width, 1),
            .rows = placement.rows,
        };
    }

    fn mermaidHitAt(self: *const MarkdownPreview, row: usize, content_x: usize) ?MermaidHit {
        const document = if (self.document) |*value| value else return null;
        for (document.images, 0..) |placement, index| {
            if (!placement.mermaid) continue;
            const top = placement.row -| placement.padding;
            const bottom = placement.row +| placement.rows +| placement.padding;
            if (row < top or row >= bottom) continue;
            const inner_width = if (placement.container_cols > 0) placement.container_cols else self.content_width;
            const left = placement.container_col -| placement.padding;
            const width = inner_width + 2 * placement.padding;
            if (content_x < left or content_x >= left +| width) continue;
            return .{
                .index = index,
                .x = @as(f64, @floatFromInt(content_x)) - @as(f64, @floatFromInt(placement.container_col)),
                .y = @as(f64, @floatFromInt(row)) - @as(f64, @floatFromInt(placement.row)),
            };
        }
        return null;
    }

    fn mermaidHitFromPointer(self: *const MarkdownPreview, event: *const ui.MouseEvent) ?MermaidHit {
        if (event.x == 0 or event.y >= self.height) return null;
        return self.mermaidHitAt(self.scroll +| event.y, event.x - 1);
    }

    fn zoomMermaidAt(self: *MarkdownPreview, index: usize, factor: f64, x: f64, y: f64) bool {
        const document = if (self.document) |*value| value else return false;
        if (index >= document.images.len) return false;
        const placement = document.images[index];
        if (!placement.mermaid) return false;
        var state = self.mermaidZoomState(placement.url);
        if (!diagram_zoom.zoomAt(&state, mermaidBase(placement), self.mermaidContainer(placement), factor, x, y)) return false;
        self.setMermaidZoomState(placement.url, state) catch |err| {
            self.last_error = err;
            return false;
        };
        self.dirty = true;
        self.requestFindFrame();
        return true;
    }

    fn handleMermaidWheel(self: *MarkdownPreview, event: *ui.MouseEvent) bool {
        if (!event.mods.ctrl and !event.mods.alt) return false;
        if (event.delta_y == 0) return false;
        const hit = self.mermaidHitFromPointer(event) orelse return false;
        _ = self.zoomMermaidAt(hit.index, diagram_zoom.wheelFactor(event.delta_y), hit.x, hit.y);
        return true;
    }

    fn releaseMermaidDrag(self: *MarkdownPreview) void {
        if (self.body.element) |body| body.releasePointerCapture();
        self.mermaid_drag = null;
    }

    /// Applies the upstream DiagramElement click/wheel/drag actions. Returns
    /// true when the preview pointer path consumed the event.
    fn handleMermaidPointer(self: *MarkdownPreview, event: *ui.MouseEvent) bool {
        if (event.kind == .down) self.mermaid_suppress_click = false;
        if (event.kind == .click and self.mermaid_suppress_click) {
            self.mermaid_suppress_click = false;
            return true;
        }
        if (self.mermaid_drag) |*drag| {
            switch (event.kind) {
                .move => {
                    const dx = @as(i64, @intCast(event.x)) - drag.start_x;
                    const dy = @as(i64, @intCast(event.y)) - drag.start_y;
                    if (dx != 0 or dy != 0) drag.moved = true;
                    if (self.mermaidPlacementIndex(drag.block_id)) |index| {
                        const placement = self.document.?.images[index];
                        if (self.mermaid_zooms.getPtr(placement.url)) |state| {
                            state.center_x = drag.center_x + @as(f64, @floatFromInt(dx));
                            state.center_y = drag.center_y + @as(f64, @floatFromInt(dy));
                            self.dirty = true;
                            self.requestFindFrame();
                        }
                    }
                    return true;
                },
                .up, .click, .cancel => {
                    const moved = drag.moved;
                    self.releaseMermaidDrag();
                    self.mermaid_suppress_click = moved and event.kind != .click;
                    return true;
                },
                .down => return true,
                else => return false,
            }
        }
        if (event.mods.alt and
            (event.kind == .down or event.kind == .up or event.kind == .click or event.kind == .dblclick or event.kind == .cancel))
        {
            if (self.mermaidHitFromPointer(event)) |hit| {
                if (event.kind == .click and event.detail <= 1) {
                    const factor: f64 = if (event.mods.shift) diagram_zoom.zoom_out_factor else diagram_zoom.zoom_in_factor;
                    _ = self.zoomMermaidAt(hit.index, factor, hit.x, hit.y);
                }
                return true;
            }
        }
        if (event.kind == .down and event.button == .left and !event.mods.alt) {
            if (self.mermaidHitFromPointer(event)) |hit| {
                const placement = self.document.?.images[hit.index];
                const state = self.mermaidZoomState(placement.url);
                if (!std.meta.eql(state, diagram_zoom.State{})) {
                    self.mermaid_drag = .{
                        .block_id = placement.block_id,
                        .start_x = @intCast(event.x),
                        .start_y = @intCast(event.y),
                        .center_x = state.center_x,
                        .center_y = state.center_y,
                    };
                    if (self.body.element) |body| body.setPointerCapture() catch {};
                    self.selection.clear();
                    return true;
                }
            }
        }
        return false;
    }

    fn activateMermaidZoom(self: *MarkdownPreview, block_id: u32, action: []const u8) void {
        const index = self.mermaidPlacementIndex(block_id) orelse return;
        const placement = self.document.?.images[index];
        if (std.mem.eql(u8, action, "reset")) {
            self.removeMermaidZoom(placement.url);
            self.releaseMermaidDrag();
            self.dirty = true;
            self.requestFindFrame();
            return;
        }
        const factor: f64 = if (std.mem.eql(u8, action, "in"))
            diagram_zoom.zoom_in_factor
        else if (std.mem.eql(u8, action, "out"))
            diagram_zoom.zoom_out_factor
        else
            return;
        const container = self.mermaidContainer(placement);
        _ = self.zoomMermaidAt(
            index,
            factor,
            @as(f64, @floatFromInt(container.cols)) / 2.0,
            @as(f64, @floatFromInt(placement.rows)) / 2.0,
        );
    }

    fn activateMermaidZoomButton(self: *MarkdownPreview, button: *ui.Node) void {
        const action = button.getAttribute("data-mermaid-zoom") orelse return;
        const block_text = button.getAttribute("data-mermaid-block") orelse return;
        const block_id = std.fmt.parseInt(u32, block_text, 10) catch return;
        self.activateMermaidZoom(block_id, action);
    }

    fn attachMermaidWheel(self: *MarkdownPreview, root: *ui.Node) !void {
        if (self.mermaid_wheel_node == root) return;
        try root.addEventListener(.{
            .context = self,
            .capture = true,
            .wheel = onPreviewWheelCapture,
        });
        self.mermaid_wheel_node = root;
    }

    fn handleDomClick(self: *MarkdownPreview, event: *const ui.MouseEvent) ?Click {
        if (!self.visible) return null;
        const row = self.scroll + event.y;
        const dom_link = self.domLinkAt(event);
        const link = dom_link orelse if (self.document) |*doc| doc.linkAt(row, event.x -| 1) else null;
        if (event.detail <= 1) {
            if (link) |href| {
                self.selection.clear();
                return .{ .open_link = href };
            }
        }
        if (event.detail == 2 and self.options.double_click_to_switch_to_editor) {
            if (link != null) return null;
            self.selection.clear();
            return .{ .show_source = self.sourceLineAt(row) orelse return null };
        }
        return null;
    }

    /// Translate the virtual preview viewport to the UI selection provider.
    /// The browser expands the selection to a word or paragraph on the press;
    /// completed clicks then resolve links and the upstream double-click
    /// switch-to-editor setting. Only completed clicks reach those actions.
    pub fn handleMouse(self: *MarkdownPreview, event: *ui.MouseEvent) ?Click {
        if (!self.visible) return null;
        if (self.handleMermaidPointer(event)) return null;
        if (event.kind == .wheel) {
            if (self.handleMermaidWheel(event)) return null;
            if (self.scroll_view) |view| {
                if (view.handleWheel(event)) return null;
            }
            self.scrollBy(event.delta_y);
            return null;
        }
        const document = if (self.document) |*doc| doc else return null;
        const row = self.scroll + event.y;
        // A selecting drag is not a click: it must not open a link or switch
        // to the source editor on release.
        if ((event.kind == .up or event.kind == .click) and !self.selection.selection.moved) {
            const dom_link = self.domLinkAt(event);
            const link = dom_link orelse document.linkAt(row, event.x -| 1);
            // Multi-click selection wins over link navigation, as before;
            // only a plain click follows a link.
            if (event.detail <= 1) {
                if (link) |href| {
                    self.selection.clear();
                    self.dirty = true;
                    return .{ .open_link = href };
                }
                if (self.mounted == null and event.button == .left and event.x > 0 and !event.mods.shift and
                    (event.kind == .click or self.selection.selection.dragging))
                {
                    if (self.content) |*content| {
                        const changed = document.toggleDisclosure(content, self.buildOptions(), row, event.x - 1) catch |err| {
                            self.last_error = err;
                            return null;
                        };
                        if (changed) {
                            self.selection.clear();
                            self.clampScroll();
                            self.updateActiveBlock();
                            self.dirty = true;
                            return null;
                        }
                    }
                }
            }
            if (event.detail == 2 and self.options.double_click_to_switch_to_editor) {
                // Upstream ignores the double-click switch on links.
                if (link != null) return null;
                self.selection.clear();
                self.dirty = true;
                return .{ .show_source = self.sourceLineAt(row) orelse return null };
            }
        }
        switch (self.selection.handleMouse(document.rowSource(), self.allocator, .{
            .left = 1,
            .width = self.content_width,
            .height = self.height,
            .first_row = self.scroll,
        }, event) catch .ignored) {
            .ignored => return null,
            .changed, .click => {
                self.dirty = true;
                self.requestFindFrame();
                return null;
            },
        }
    }

    fn updatePreview(self: *MarkdownPreview, force: bool) !void {
        _ = force;
        self.stopFindOnContentChange();
        if (self.mermaid_drag != null) self.releaseMermaidDrag();
        self.mermaid_suppress_click = false;
        const previous_line = self.currentTopLine();
        var saved_disclosures = if (self.content) |*old|
            try old.captureDisclosures(self.allocator)
        else
            markdown.Content.SavedDisclosures{};
        defer saved_disclosures.deinit(self.allocator);

        var value = try self.source_document.model.getValue(.TextDefined, false);
        defer value.deinit();

        // Release old layout and parsed content before rebuilding so peak
        // memory stays at 1x instead of 2x during refreshes.
        if (self.document) |*old| {
            old.deinit();
            self.document = null;
        }
        if (self.content) |*old| {
            old.deinit();
            self.content = null;
        }

        _ = self.mermaid.setOptions(self.mermaidOptions());
        self.mermaid.reset(self.source_document.model.getVersionId());
        self.math.reset(self.source_document.model.getVersionId());
        var content = try markdown.parseDocument(self.allocator, self.clockIo(), value.items, .{
            .request_tokenizer = text_mate.requestTokenizer,
            .mermaid = .{ .context = &self.mermaid, .lookup = mermaid_renderer.Renderer.lookup },
            .math = if (self.options.math_enabled) .{ .context = &self.math, .lookup = @import("markdownRenderWorker.zig").Renderer.lookup } else null,
            .preview_breaks = self.options.preview_breaks,
            .theme_color = if (self.theme) |palette| .{
                .context = @constCast(palette),
                .get = resolveMarkdownColor,
            } else null,
        });
        errdefer content.deinit();

        content.restoreCapturedDisclosures(&saved_disclosures);
        self.content = content;
        self.selection.clear();
        self.last_version = self.source_document.model.getVersionId();
        self.last_error = null;

        if (self.content_width > 0) {
            self.document = try self.buildDocument(&self.content.?);
            const target_line = previous_line orelse self.pending_start_line;
            self.pending_start_line = null;
            if (target_line) |line| {
                if (self.document) |*doc| {
                    if (scroll_sync.scrollToRevealSourceLine(doc, line, 0)) |target| {
                        self.scroll = @intFromFloat(@floor(@max(target, 0)));
                    }
                }
            }
            self.clampScroll();
            self.updateActiveBlock();
        }
        self.first_update = false;
        self.dirty = true;
    }

    fn currentTopLine(self: *const MarkdownPreview) ?f64 {
        if (self.dom_geometry) |*geom| {
            return scroll_sync.getEditorLineNumberForPageOffset(geom, @floatFromInt(self.scroll), @floatFromInt(self.scroll));
        }
        const document = if (self.document) |*value| value else return null;
        return scroll_sync.getEditorLineNumberForPageOffset(document, @floatFromInt(self.scroll), @floatFromInt(self.scroll));
    }

    fn clampScroll(self: *MarkdownPreview) void {
        self.scroll = @min(self.scroll, self.maxScroll());
    }

    fn maxScroll(self: *const MarkdownPreview) usize {
        if (self.mounted != null) return self.dom_content_height -| self.height;
        const document = self.document orelse return 0;
        return document.maxScroll(self.height, false);
    }

    fn setScroll(self: *MarkdownPreview, value: usize, source: ScrollSource) void {
        const clamped = @min(value, self.maxScroll());
        if (clamped == self.scroll) return;
        self.copy_feedback.copied = null;
        self.scroll = clamped;
        if (self.scroll_view) |view| {
            _ = view.scrollTo(clamped);
        } else {
            self.dirty = true;
        }
        switch (source) {
            .editor => {
                self.scroll_disabled = true;
                self.scroll_disabled_timer.schedule(self.clockIo(), 50, clearScrollDisabled, self);
            },
            .preview => {
                if (!self.scroll_disabled and self.options.scroll_editor_with_preview) {
                    if (!self.reveal_timer.isScheduled()) {
                        self.applyReveal(time_compat.milliTimestamp(self.clockIo()));
                        self.reveal_timer.schedule(self.clockIo(), 50, flushReveal, self);
                    } else {
                        self.pending_reveal = true;
                    }
                }
            },
        }
    }

    fn scrollBy(self: *MarkdownPreview, delta: i32) void {
        if (delta == 0) return;
        const target: isize = @as(isize, @intCast(self.scroll)) + delta;
        self.setScroll(@intCast(@max(target, 0)), .preview);
    }

    fn applyReveal(self: *MarkdownPreview, now_ms: i64) void {
        _ = now_ms;
        const line = self.currentTopLine() orelse return;
        self.monitor.setPreviousLine(line);
        scrolling.scrollEditorToLine(line, self.editor orelse return);
        self.is_scrolling = true;
        self.scrolling_timer.schedule(self.clockIo(), 200, clearScrolling, self);
    }

    fn sourceLineAt(self: *MarkdownPreview, row: usize) ?usize {
        const line = (if (self.dom_geometry) |*geom|
            scroll_sync.getEditorLineNumberForPageOffset(geom, @floatFromInt(row), @floatFromInt(self.scroll))
        else if (self.document) |*doc|
            scroll_sync.getEditorLineNumberForPageOffset(doc, @floatFromInt(row), @floatFromInt(self.scroll))
        else
            return null) orelse return null;
        if (std.math.isNan(line)) return null;
        const line_count = self.source_document.model.getLineCount();
        return @min(line_count, @max(1, @as(usize, @intFromFloat(@floor(line))) + 1));
    }

    fn updateActiveBlock(self: *MarkdownPreview) void {
        const position = (self.editor orelse {
            self.active_block = 0;
            return;
        }).modelCursorPosition();
        const line = @as(f64, @floatFromInt(position.lineNumber -| 1));
        if (self.dom_geometry) |*geom| {
            const found = scroll_sync.getElementsForSourceLine(geom, line);
            self.active_block = if (found.previous) |element| element.block_id else 0;
            return;
        }
        const document = if (self.document) |*value| value else {
            self.active_block = 0;
            return;
        };
        const found = scroll_sync.getElementsForSourceLine(document, line);
        self.active_block = if (found.previous) |element| element.block_id else 0;
    }

    fn documentBaseDir(allocator: Allocator, io: Io, path: []const u8) ![]u8 {
        var cwd_buffer: [Io.Dir.max_path_bytes]u8 = undefined;
        const cwd_length = Io.Dir.cwd().realPathFile(io, ".", &cwd_buffer) catch 0;
        const absolute = try std.fs.path.resolve(allocator, &.{ cwd_buffer[0..cwd_length], path });
        defer allocator.free(absolute);
        const directory = std.fs.path.dirname(absolute) orelse ".";
        return allocator.dupe(u8, directory);
    }

    fn rebuildDocumentAfterImages(self: *MarkdownPreview) void {
        if (self.content_width == 0) return;
        const content = if (self.content) |*value| value else return;
        self.stopFindOnContentChange();
        if (self.document) |*document| {
            document.deinit();
            self.document = null;
        }
        self.document = self.buildDocument(content) catch |err| {
            self.last_error = err;
            return;
        };
        self.selection.clear();
        self.clampScroll();
        self.dirty = true;
    }

    fn buildDocument(self: *MarkdownPreview, content: *const markdown.Content) !preview_doc.Document {
        try self.syncImages(content);
        return preview_doc.build(self.allocator, content, self.content_width, self.buildOptions());
    }

    fn buildOptions(self: *const MarkdownPreview) preview_doc.BuildOptions {
        return .{
            .word_wrap = self.word_wrap_override orelse self.options.word_wrap,
            .images = self.image_specs.items,
            .cell = if (self.runtime) |runtime| runtime.cellSize() else ui.image.fallback_cell_size,
        };
    }

    /// Queries the preview's image store for the images the row projection can
    /// display. Unknown sources start a ui image load; until it completes the
    /// renderer keeps the alt text and the completion rebuilds the rows.
    fn syncImages(self: *MarkdownPreview, content: *const markdown.Content) !void {
        self.image_specs.clearRetainingCapacity();
        if (!self.supportsImages()) return;
        const store = self.images;
        const io = self.imageIo();
        var seen = std.StringHashMap(void).init(self.allocator);
        defer seen.deinit();
        for (content.lines) |line| {
            for (line.spans) |span| {
                const image = span.image orelse continue;
                const url = std.mem.trim(u8, image.url, " \t\r\n");
                if (url.len == 0) continue;
                if (seen.contains(url)) continue;
                try seen.put(url, {});
                if (store.entryForSrc(url)) |entry| {
                    try self.appendSpec(url, entry.width_px, entry.height_px);
                    continue;
                }
                if (store.statusForSrc(url) != .unknown) continue;
                if (io) |value| _ = store.request(url, value);
            }
        }
    }

    fn appendSpec(self: *MarkdownPreview, url: []const u8, width: usize, height: usize) !void {
        try self.image_specs.append(self.allocator, .{ .url = url, .width = width, .height = height });
    }

    /// The workbench calls this for changed files; a changed image source is
    /// invalidated so the rebuilt rows read it again.
    pub fn usesImagePath(self: *MarkdownPreview, path: []const u8) bool {
        const store = self.images;
        if (!store.hasKey(path)) return false;
        store.invalidateSrc(path);
        return true;
    }

    fn buildNodes(self: *MarkdownPreview) !void {
        var preview_background = base_preview_background;
        var preview_foreground = base_preview_foreground;
        var code_background = base_code_background;
        var active_line_background = base_active_line_background;
        var divider_color = base_divider_color;
        if (self.theme) |palette| {
            preview_background = palette.colorOr("editor.background", base_preview_background);
            preview_foreground = palette.colorOr("editor.foreground", base_preview_foreground);
            code_background = palette.colorOr("textCodeBlock.background", base_code_background);
            active_line_background = palette.colorOr("editor.lineHighlightBackground", base_active_line_background);
            divider_color = palette.colorOr("editorWidget.border", base_divider_color);
        }
        const button_hover_background = if (self.theme) |palette| palette.colorOptional("toolbar.hoverBackground") else null;
        const holder = self.body.element orelse return;
        const doc = holder.ownerDocument();
        if (self.runtime == null) {
            if (doc.imageRuntime()) |runtime| self.setImageRuntime(runtime);
        }
        _ = try doc.registerSheet(markdown_css.sheet);
        const estimated_height = if (self.dom_content_height > 0) self.dom_content_height else self.height;
        const scrollbar = theme_colors_mod.scrollbarStyle(self.theme);
        const options: ui.ScrollViewOptions = .{
            .left = 0,
            .top = 0,
            .width = self.width,
            .height = self.height,
            .content_height = estimated_height,
            .initial_scroll = self.scroll,
            .scrollbar = true,
            .vertical_visibility = .auto,
            .handle_mouse_wheel = true,
            .wheel_scroll_scale = 1,
            .always_consume_mouse_wheel = true,
            .scroll_by_page = false,
            .background = preview_background,
            .track_color = scrollbar.track,
            .thumb_color = scrollbar.thumb,
            .thumb_hover_color = scrollbar.hover,
            .thumb_active_color = scrollbar.active,
            .on_scroll = .{ .context = self, .callback = onPreviewScroll },
        };
        if (self.scroll_view) |view| {
            if (view.doc == doc) {
                if (view.root.parent != holder) _ = try holder.appendChild(view.root);
                view.contentNode().clearChildren();
                try view.reconfigure(options);
                self.placeScrollRoot(holder, view.root);
            } else {
                self.allocator.destroy(view);
                self.scroll_view = null;
                self.mermaid_wheel_node = null;
            }
        }
        if (self.scroll_view == null) {
            const view = try self.allocator.create(ui.ScrollView);
            errdefer self.allocator.destroy(view);
            try view.init(doc, holder, options);
            self.scroll_view = view;
            self.placeScrollRoot(holder, view.root);
        }
        const scroll = self.scroll_view.?;
        try self.attachMermaidWheel(scroll.root);
        const root = scroll.contentNode();
        var content_style = root.style();
        content_style.pointer = .text;
        content_style.user_select = .none;
        root.setStyle(content_style) catch {};
        self.content_root = root;
        self.clearMountedDom();
        const content = if (self.content) |*value| value else {
            scroll.setContentSize(scroll.viewportWidth(), 0);
            self.dirty = false;
            return;
        };

        const body_wrap = try doc.createElement(.div);
        try body_wrap.setStyle(.{
            .padding = .{ .left = 1, .right = 1 },
            .color = preview_foreground,
            .pointer = .text,
            .user_select = .text,
        });
        _ = try root.appendChild(body_wrap);

        const wrapped = self.buildOptions().word_wrap;
        self.mounted = try markdown_dom.renderContent(self.allocator, doc, body_wrap, content, .{
            .word_wrap = wrapped,
            .foreground = preview_foreground,
            .divider = divider_color,
            .code_background = code_background,
            .checkbox_theme = theme_colors_mod.checkboxTheme(self.theme),
            .active_block_id = if (self.options.mark_editor_selection) self.active_block else 0,
            .active_line_border = if (self.options.mark_editor_selection) active_line_background else null,
            .toggle_handler = .{ .context = self, .toggled = onDisclosureToggled },
            .copy_button = .{
                .action = .{ .context = self, .callback = copyCodeBlock },
                .hover_background = button_hover_background,
                .feedback = &self.copy_feedback,
            },
            .image_resolver = .{ .context = self, .attach = attachPreviewImage },
            .mermaid = .{ .context = self, .mount = mountMermaidBlock },
            .mount_closed_details = true,
        });

        if (self.mounted) |*m| {
            try self.annotateWebviewContext(m);
            try self.applyDomFindHighlights(m.root);
            for (m.code_blocks.items) |block| {
                const copy = block.code.nextSibling() orelse continue;
                try preview_dom.addCodeBlockWrapButton(copy, wrapped, if (self.theme) |palette| palette.icons else null, .{
                    .context = self,
                    .mouse_down = stopWrapSelection,
                    .mouse_up = stopWrapSelection,
                    .click = onToggleCodeWrap,
                });
            }
        }

        if (doc.defaultView()) |win| {
            try win.ensureLayout();
            var measured = body_wrap.boundingRect().h.snap();
            var updated = options;
            updated.content_height = measured;
            try scroll.reconfigure(updated);
            try win.ensureLayout();
            if (!wrapped) {
                try self.mountCodeScrollViews();
                try win.ensureLayout();
            }
            measured = body_wrap.boundingRect().h.snap();
            self.dom_content_height = measured;
            updated.content_height = measured;
            updated.initial_scroll = @min(self.scroll, measured -| self.height);
            try scroll.reconfigure(updated);
            self.clampScroll();
            _ = scroll.scrollTo(self.scroll);
            try win.ensureLayout();
            self.dom_geometry = try scroll_sync.DomDocument.fromMounted(self.allocator, &self.mounted.?);
            if (self.options.mark_editor_selection and self.active_block != 0) {
                const origin_y = body_wrap.boundingRect().floatY();
                for (self.mounted.?.blocks.items) |blk| {
                    if (blk.block.id != self.active_block) continue;
                    const rect = blk.node.boundingRect();
                    if (rect.floatH() <= 0) continue;
                    const marker = try doc.createElement(.div);
                    try marker.setStyle(.{
                        .position = .absolute,
                        .left = .{ .cells = 0 },
                        .top = .{ .cells = @floatCast(@max(rect.floatY() - origin_y, 0)) },
                        .width = .{ .cells = 1 },
                        .height = .{ .cells = @floatCast(rect.floatH()) },
                        .background = active_line_background,
                        .pointer_events = .none,
                        .user_select = .none,
                    });
                    _ = try root.appendChild(marker);
                }
            }
            self.applyDomSelectionAndFlash(body_wrap);
        }

        self.dirty = false;
    }

    fn domLinkAt(self: *const MarkdownPreview, event: *const ui.MouseEvent) ?[]const u8 {
        if (event.target) |target| {
            if (ancestorHref(target)) |href| return href;
        }
        const body = self.body.element orelse return null;
        const win = body.ownerDocument().defaultView() orelse return null;
        const origin = body.boundingRect();
        const hit = (win.elementFromPoint(origin.x.snap() + event.x, origin.y.snap() + event.y) catch null) orelse return null;
        return ancestorHref(hit);
    }

    fn contextHitNode(self: *const MarkdownPreview, event: *const ui.MouseEvent) ?*ui.Node {
        const body = self.body.element orelse return null;
        if (event.target) |target| {
            if (body.contains(target)) return target;
        }
        const win = body.ownerDocument().defaultView() orelse return null;
        const origin = body.boundingRect();
        return win.elementFromPoint(origin.x.snap() + event.x, origin.y.snap() + event.y) catch null;
    }

    fn annotateWebviewContext(self: *MarkdownPreview, mounted: *markdown_dom.MountedDocument) !void {
        var index: usize = 0;
        try annotateImageNodes(self.allocator, mounted.root, self.source_document.path, &index);
    }

    fn annotateImageNodes(allocator: Allocator, node: *ui.Node, resource: []const u8, index: *usize) !void {
        if (node.isElement() and node.tag() == .img and !insideMermaid(node)) {
            const source = node.getAttribute("data-src") orelse node.getAttribute("src") orelse "";
            if (source.len > 0) {
                var id_buffer: [32]u8 = undefined;
                const id = try std.fmt.bufPrint(&id_buffer, "image-{d}", .{index.*});
                index.* += 1;
                try node.setAttribute("id", id);
                const is_local = !std.ascii.startsWithIgnoreCase(source, "http://") and !std.ascii.startsWithIgnoreCase(source, "https://");
                const raw = try std.json.Stringify.valueAlloc(allocator, .{
                    .webviewSection = if (is_local) "localImage" else "image",
                    .id = id,
                    .preventDefaultContextMenuItems = true,
                    .resource = resource,
                    .imageSource = source,
                }, .{});
                defer allocator.free(raw);
                try node.setAttribute("data-vscode-context", raw);
            }
        }
        var child = node.firstChild();
        while (child) |next| : (child = next.nextSibling()) try annotateImageNodes(allocator, next, resource, index);
    }

    fn insideMermaid(node: *const ui.Node) bool {
        var current: ?*const ui.Node = node;
        while (current) |candidate| : (current = candidate.parent) {
            if (candidate.getAttribute("data-mermaid-diagram") != null) return true;
        }
        return false;
    }

    pub fn ancestorHref(node: *ui.Node) ?[]const u8 {
        var cur: ?*ui.Node = node;
        while (cur) |n| : (cur = n.parent) {
            if (n.isTag(.a)) {
                if (n.getAttribute("href")) |href| {
                    if (href.len > 0) return href;
                }
            }
        }
        return null;
    }

    // Measure after the document scrollbar has claimed its column. Each
    // overflowing pre keeps its actions fixed and uses its bottom padding
    // for the track so the source-line geometry stays unchanged.
    fn mountCodeScrollViews(self: *MarkdownPreview) !void {
        const mounted = if (self.mounted) |*m| m else return;
        const scrollbar = theme_colors_mod.scrollbarStyle(self.theme);
        for (mounted.code_blocks.items) |*block| {
            if (block.unwrapped_width == 0 or block.scroll_view != null) continue;
            const doc = block.pre.ownerDocument();
            const viewport = block.pre.boundingRect().w.sub(block.pre.computedStyle().padding.horizontal());
            const width = viewport.div(doc.viewport.cell_width).snap();
            const height = block.code.boundingRect().h.div(doc.viewport.cell_height).snap();
            if (width == 0 or height == 0 or block.unwrapped_width <= width) continue;

            const view = try mounted.allocator.create(ui.ScrollView);
            block.scroll_view = view;
            try view.init(doc, block.pre, .{
                .width = width,
                .height = height + 1,
                .content_width = block.unwrapped_width,
                .content_height = height,
                .scrollbar = false,
                .horizontal_scrollbar = true,
                .track_color = scrollbar.track,
                .thumb_color = scrollbar.thumb,
                .thumb_hover_color = scrollbar.hover,
                .thumb_active_color = scrollbar.active,
                .on_scroll = .{ .context = doc, .callback = onCodeScroll },
            });
            var style = block.pre.style();
            style.padding = .{ .bottom = 0 };
            try block.pre.setStyle(style);
            var root_style = view.root.style();
            root_style.position = .relative;
            try view.root.setStyle(root_style);
            _ = try block.pre.insertBefore(view.root, block.code);
            _ = try view.contentNode().appendChild(block.code);
        }
    }

    fn onCodeScroll(context: ?*anyopaque, _: usize, _: usize) void {
        const doc: *ui.Document = @ptrCast(@alignCast(context orelse return));
        if (doc.defaultView()) |window| window.requestPresentation();
    }

    fn onDisclosureToggled(context: ?*anyopaque, _: *markdown.Details, _: bool) void {
        const self: *MarkdownPreview = @ptrCast(@alignCast(context orelse return));
        const body = self.body.element orelse return;
        const win = body.ownerDocument().defaultView() orelse return;
        win.ensureLayout() catch return;
        if (!self.buildOptions().word_wrap) {
            self.mountCodeScrollViews() catch return;
            win.ensureLayout() catch return;
        }
        if (self.mounted) |*m| {
            if (m.root.parent) |wrap| {
                self.dom_content_height = wrap.boundingRect().h.snap();
                if (self.scroll_view) |scroll| {
                    scroll.setContentSize(scroll.viewportWidth(), self.dom_content_height);
                }
            }
            if (self.dom_geometry) |*old| old.deinit();
            self.dom_geometry = scroll_sync.DomDocument.fromMounted(self.allocator, m) catch null;
        }
        self.clampScroll();
        self.updateActiveBlock();
        win.requestPresentation();
    }

    fn attachPreviewImage(context: *anyopaque, node: *ui.Node, img: markdown.Image) !void {
        const self: *MarkdownPreview = @ptrCast(@alignCast(context));
        const url = std.mem.trim(u8, img.url, " \t\r\n");
        if (url.len == 0) return;
        const runtime = self.runtime orelse return;
        if (!runtime.enabled()) return;
        if (self.images.entryForSrc(url)) |entry| {
            const cells = img.size.fit(entry.width_px, entry.height_px, runtime.cellSize(), @max(self.content_width, 1));
            const id = try self.images.ensureUploaded(entry);
            if (id != 0) {
                try self.images.ensurePlaced(entry, cells.width, cells.height);
                try node.setImage(.{ .image_id = id, .width = cells.width, .height = cells.height });
            }
            return;
        }
        if (self.images.statusForSrc(url) == .unknown) {
            if (self.imageIo()) |io| _ = self.images.request(url, io);
        }
    }

    fn mountMermaidBlock(
        context: *anyopaque,
        parent: *ui.Node,
        block: markdown.BlockInfo,
        img: markdown.Image,
        gap_top: bool,
    ) !markdown_dom.MermaidNodes {
        const self: *MarkdownPreview = @ptrCast(@alignCast(context));
        const doc = parent.ownerDocument();
        const runtime = self.runtime;
        const entry = if (runtime != null and runtime.?.enabled()) self.images.entryForSrc(img.url) else null;
        const available = @max(self.content_width -| 2 * preview_doc.code_block_padding, 1);
        const fitted = if (entry) |e|
            img.size.fit(e.width_px, e.height_px, runtime.?.cellSize(), available)
        else
            ui.image.FittedCells{ .width = available, .height = 1 };
        const base = diagram_zoom.Size{ .cols = fitted.width, .rows = fitted.height };
        const container = diagram_zoom.Size{ .cols = available, .rows = fitted.height };
        const state = self.mermaidZoomState(img.url);
        const zoomed = diagram_zoom.placementFor(state, base, container);

        var foreground = base_preview_foreground;
        var widget_background = base_preview_background;
        var button_hover = base_active_line_background;
        var code_background = base_code_background;
        if (self.theme) |palette| {
            foreground = palette.colorOr("editor.foreground", foreground);
            widget_background = palette.colorOr("editorWidget.background", widget_background);
            button_hover = palette.colorOptional("toolbar.hoverBackground") orelse button_hover;
            code_background = palette.colorOr("textCodeBlock.background", code_background);
        }

        const wrapper = try doc.createElement(.div);
        try wrapper.addClass(markdown_css.Class.markdown_mermaid_wrapper);
        try wrapper.setAttribute("data-mermaid-diagram", "true");
        try wrapper.setAttribute("role", "group");
        try wrapper.setAttribute("aria-label", "Mermaid diagram");
        const context_json = try std.json.Stringify.valueAlloc(self.allocator, .{
            .webviewSection = "mermaid",
            .mermaidSource = img.source orelse "",
            .preventDefaultContextMenuItems = true,
        }, .{});
        defer self.allocator.free(context_json);
        try wrapper.setAttribute("data-vscode-context", context_json);
        var wrap_style: ui.Style = .{
            .height = .{ .cells = @floatFromInt(fitted.height) },
            .color = foreground,
            .background = code_background,
        };
        if (gap_top) wrap_style.margin = .{ .top = .{ .cells = 1 } };
        try wrapper.setStyle(wrap_style);
        try wrapper.setHoverStyle(.{ .visibility = .visible });
        _ = try parent.appendChild(wrapper);

        const image = try doc.createElement(.img);
        if (img.url.len > 0) try image.setAttribute("src", img.url);
        if (img.alt.len > 0) try image.setAttribute("alt", img.alt);
        if (!std.meta.eql(state, diagram_zoom.State{})) {
            try image.setStyle(.{
                .position = .absolute,
                .left = .{ .cells = @floatCast(zoomed.left + @as(f64, @floatFromInt(preview_doc.code_block_padding))) },
                .top = .{ .cells = @floatCast(zoomed.top + @as(f64, @floatFromInt(preview_doc.code_block_padding))) },
                .width = .{ .cells = @floatFromInt(zoomed.cols) },
                .height = .{ .cells = @floatFromInt(zoomed.rows) },
                .pointer = .default,
                .user_select = .none,
            });
        } else {
            try image.setStyle(.{
                .width = .{ .cells = @floatFromInt(zoomed.cols) },
                .height = .{ .cells = @floatFromInt(zoomed.rows) },
                .pointer = .default,
                .user_select = .none,
            });
        }
        if (entry) |e| {
            const id = try self.images.ensureUploaded(e);
            if (id != 0) {
                try self.images.ensurePlaced(e, zoomed.cols, zoomed.rows);
                try image.setImage(.{ .image_id = id, .width = zoomed.cols, .height = zoomed.rows });
            }
        }
        _ = try wrapper.appendChild(image);

        const controls_bar = try doc.createElement(.div);
        try controls_bar.addClass(markdown_css.Class.markdown_mermaid_controls);
        _ = try wrapper.appendChild(controls_bar);

        const zoom_out_label = if (self.theme) |palette|
            palette.icon(icon_presentation.codicon(Codicon.zoomOut, "-"))
        else
            "-";
        const zoom_in_label = if (self.theme) |palette|
            palette.icon(icon_presentation.codicon(Codicon.zoomIn, "+"))
        else
            "+";
        var percent_buffer: [24]u8 = undefined;
        const percent: i64 = @intFromFloat(@round(state.scale * 100.0));
        const percent_label = std.fmt.bufPrint(&percent_buffer, "{d}%", .{percent}) catch unreachable;
        const Control = struct { action: []const u8, label: []const u8, aria: []const u8 };
        const controls = [_]Control{
            .{ .action = "out", .label = zoom_out_label, .aria = "Zoom out Mermaid diagram" },
            .{ .action = "reset", .label = percent_label, .aria = "Reset Mermaid diagram zoom" },
            .{ .action = "in", .label = zoom_in_label, .aria = "Zoom in Mermaid diagram" },
        };
        var block_buffer: [16]u8 = undefined;
        const block_id = std.fmt.bufPrint(&block_buffer, "{d}", .{block.id}) catch unreachable;
        for (controls) |control| {
            const button = try doc.createElement(.button);
            try button.addClass(markdown_css.Class.markdown_mermaid_button);
            try button.setAttribute("type", "button");
            try button.setAttribute("role", "button");
            try button.setAttribute("aria-label", control.aria);
            try button.setAttribute("title", control.aria);
            try button.setAttribute("data-mermaid-zoom", control.action);
            try button.setAttribute("data-mermaid-block", block_id);
            button.setFocusable(true);
            try button.setStyle(.{
                .color = foreground,
                .background = widget_background,
            });
            try button.setHoverStyle(.{ .background = button_hover });
            _ = try ui.Icon.create(button, control.label, .{});
            try button.addEventListener(.{
                .context = self,
                .click = onMermaidZoomClick,
                .key_down = onMermaidZoomKey,
                .mouse_down = onMermaidZoomMouse,
                .mouse_up = onMermaidZoomMouse,
                .mouse_move = onMermaidZoomMouse,
            });
            _ = try controls_bar.appendChild(button);
        }
        return .{ .outer = wrapper, .content = image };
    }

    fn stopWrapSelection(_: ?*anyopaque, event: *ui.MouseEvent) void {
        event.stopPropagation();
    }

    fn onToggleCodeWrap(context: ?*anyopaque, event: *ui.MouseEvent) void {
        event.preventDefault();
        event.stopPropagation();
        const self: *MarkdownPreview = @ptrCast(@alignCast(context orelse return));
        const content = if (self.content) |*value| value else return;
        const top_line = self.currentTopLine();
        var options = self.buildOptions();
        options.word_wrap = !options.word_wrap;
        const layout = preview_doc.build(self.allocator, content, self.content_width, options) catch |err| {
            self.last_error = err;
            return;
        };
        self.word_wrap_override = if (self.word_wrap_override == null) options.word_wrap else null;
        if (self.document) |*old| old.deinit();
        self.document = layout;
        // Earlier code blocks can change height too. Keep the same source
        // location at the top of a scrolled preview, as on content refresh.
        if (self.scroll > 0) {
            if (top_line) |line| {
                if (scroll_sync.scrollToRevealSourceLine(&self.document.?, line, 0)) |target| {
                    self.scroll = @intFromFloat(@floor(@max(target, 0)));
                }
            }
        }
        self.selection.clear();
        self.recomputeFindAfterLayout();
        self.dirty = true;
        if (self.body.element) |body| if (body.ownerDocument().defaultView()) |window| window.requestPresentation();
    }

    fn copyCodeBlock(context: ?*anyopaque, button: *ui.CopyButton) void {
        const self: *MarkdownPreview = @ptrCast(@alignCast(context.?));
        const clipboard = self.clipboard orelse return;
        if (self.mounted) |*m| {
            const text = m.codeBlockText(button.index) orelse return;
            clipboard.writeText(text) catch return;
            self.flashed_code_block = button.index;
            if (self.document) |*layout| {
                if (button.index < layout.code_blocks.len) {
                    const blk = layout.code_blocks[button.index];
                    self.selection.flashRows(blk.content_start_row, blk.content_end_row);
                } else {
                    self.selection.flashRows(0, 1);
                }
            } else {
                self.selection.flashRows(0, 1);
            }
            self.dirty = true;
            button.didCopy();
            return;
        }
        const layout = if (self.document) |*value| value else return;
        preview_dom.copyCodeBlock(layout, clipboard, &self.selection, button);
    }

    pub fn copySelection(self: *MarkdownPreview, clipboard: IClipboardService) bool {
        if (self.body.element) |body| {
            const doc = body.ownerDocument();
            if (doc.text_selection.hasSelectionWithin(body)) {
                if (doc.text_selection.copyTo(doc, .{
                    .context = clipboard.context,
                    .write = clipboard.write_text,
                }) catch false) {
                    doc.text_selection.showCopyFeedback(doc);
                    return true;
                }
            }
        }
        if (self.document) |*document_layout| {
            if (self.selection.selection.nonempty()) {
                const value = self.selection.copyText(document_layout.rowSource(), self.allocator) catch return false;
                defer self.allocator.free(value);
                clipboard.writeText(value) catch return false;
                self.selection.flash.start(self.selection.selection, self.selection.feedback, self.selection.repaint_rows);
                self.dirty = true;
                self.requestFindFrame();
                return true;
            }
        }
        return false;
    }

    pub fn showContextMenu(self: *MarkdownPreview, manager: *Manager, tab: *Tab, source: ?*const ui.Node, link: ?[]const u8, anchor: context_menus.Anchor) void {
        self.manager = manager;
        self.menu_tab = tab;
        const context_menu = manager.context_menu orelse return;
        const parent = if (manager.context_keys) |keys| keys.asContext() else null;
        const webview_id = if (tab.markdown_panel != null) "markdown.preview" else Manager.custom_editor_view_type;
        webview_context.show(.{
            .allocator = manager.allocator,
            .menu_service = manager.menu_service,
            .context_menu = context_menu,
            .parent = parent,
            .webview_id = webview_id,
            .source = source,
            .link = link,
            .anchor = anchor,
            .handler = .{ .context = self, .run = runMenuCommand },
        }) catch |err| manager.reportLinkError(err);
    }

    fn runMenuCommand(context: *anyopaque, command_id: []const u8, data: *const webview_context.Context) anyerror!void {
        const self: *MarkdownPreview = @ptrCast(@alignCast(context));
        const manager = self.manager orelse return;
        const tab = self.menu_tab orelse return;
        if (std.mem.eql(u8, command_id, "editor.action.clipboardCopyAction")) {
            _ = self.copySelection(manager.clipboard);
            return;
        }
        if (std.mem.eql(u8, command_id, "editor.action.clipboardCutAction") or
            std.mem.eql(u8, command_id, "editor.action.clipboardPasteAction")) return;
        if (std.mem.eql(u8, command_id, webview_context.open_link_command_id)) {
            const href = data.string(webview_context.link_context) orelse return;
            manager.handlePreviewClick(tab, .{ .open_link = href }) catch |err| manager.reportLinkError(err);
            return;
        }
        if (std.mem.eql(u8, command_id, webview_context.copy_link_command_id)) {
            const href = data.string(webview_context.link_context) orelse return;
            try manager.clipboard.writeText(href);
            return;
        }
        if (std.mem.eql(u8, command_id, "_markdown.copyImage")) {
            const source = data.string("imageSource") orelse return;
            try manager.clipboard.writeText(source);
            return;
        }
        if (std.mem.eql(u8, command_id, "_markdown.openImage")) {
            const source = data.string("imageSource") orelse return;
            @import("preview.zig").openLink(manager, tab, source) catch |err| manager.reportLinkError(err);
            return;
        }
        if (std.mem.eql(u8, command_id, "_markdown.openFrontMatterSettings")) {
            var query: []const u8 = "@id:markdown.preview.frontMatter";
            _ = manager.link_host.commands.executeWithArgument("workbench.action.openSettings", commands_mod.CommandArgument.from([]const u8, &query)) catch return;
            return;
        }
        if (std.mem.eql(u8, command_id, "_mermaid-markdown.copySource")) {
            const source = data.string("mermaidSource") orelse return;
            try manager.clipboard.writeText(source);
            return;
        }
        if (std.mem.eql(u8, command_id, "_mermaid-markdown.openInEditor")) return;
    }

    fn placeScrollRoot(self: *MarkdownPreview, holder: *ui.Node, root: *ui.Node) void {
        if (self.find_widget) |widget| {
            if (widget.rootNode()) |widget_root| {
                if (widget_root.parent == holder and root.nextSibling() != widget_root) {
                    _ = holder.insertBefore(root, widget_root) catch {};
                }
            }
        }
    }

    fn onPreviewScroll(context: ?*anyopaque, _: usize, top: usize) void {
        const self: *MarkdownPreview = @ptrCast(@alignCast(context orelse return));
        const clamped = @min(top, self.maxScroll());
        if (clamped != self.scroll) {
            self.setScroll(clamped, .preview);
        } else {
            self.dirty = true;
        }
        if (self.body.element) |body| if (body.ownerDocument().defaultView()) |window| window.requestPresentation();
    }

    fn onSourceContentChanged(_: ModelContentChanged, self: *MarkdownPreview) anyerror!void {
        self.copy_feedback.copied = null;
        self.refresh(false);
    }

    fn onTokenizationChanged(event: TokenizationSupportChangedEvent, self: *MarkdownPreview) anyerror!void {
        const content = self.content orelse return;
        if (content.fence_languages.count() == 0) return;
        if (!event.changedColorMap) {
            for (event.changedLanguages) |language| {
                if (content.fence_languages.contains(language)) break;
            } else return;
        }
        self.refresh(true);
    }

    fn onScrollChanged(context: *anyopaque, event: *const viewEvents.ViewScrollChangedEvent) bool {
        const self: *MarkdownPreview = @ptrCast(@alignCast(context));
        if (!event.scrollTopChanged or !self.visible) return false;
        if (topmost.getVisibleLine(self.editor orelse return false)) |line| {
            self.monitor.updateLine(line, time_compat.milliTimestamp(self.clockIo()));
            self.monitor_task.schedule(self.monitor.due_ms);
        }
        return false;
    }

    fn onCursorStateChanged(context: *anyopaque, _: *const viewEvents.ViewCursorStateChangedEvent) bool {
        const self: *MarkdownPreview = @ptrCast(@alignCast(context));
        const old = self.active_block;
        self.updateActiveBlock();
        if (old != self.active_block) self.dirty = true;
        return false;
    }

    fn refreshDue(context: *anyopaque) void {
        const self: *MarkdownPreview = @ptrCast(@alignCast(context));
        const force = self.force_next_update;
        self.force_next_update = false;
        self.updatePreview(force) catch |err| {
            self.last_error = err;
        };
    }

    fn clearScrolling(context: *anyopaque) void {
        const self: *MarkdownPreview = @ptrCast(@alignCast(context));
        self.is_scrolling = false;
    }

    fn clearScrollDisabled(context: *anyopaque) void {
        const self: *MarkdownPreview = @ptrCast(@alignCast(context));
        self.scroll_disabled = false;
    }

    fn flushReveal(context: *anyopaque) void {
        const self: *MarkdownPreview = @ptrCast(@alignCast(context));
        if (self.pending_reveal) {
            self.pending_reveal = false;
            self.applyReveal(time_compat.milliTimestamp(self.clockIo()));
        }
    }
};

fn onPreviewWheelCapture(context: ?*anyopaque, event: *ui.MouseEvent) void {
    const self: *MarkdownPreview = @ptrCast(@alignCast(context orelse return));
    const body = self.body.element orelse return;
    const origin = body.boundingRect();
    var local = event.*;
    local.x -|= origin.x.snap();
    local.y -|= origin.y.snap();
    if (self.handleMermaidWheel(&local)) {
        event.preventDefault();
        event.stopPropagation();
    }
}

fn onMermaidZoomClick(context: ?*anyopaque, event: *ui.MouseEvent) void {
    event.preventDefault();
    event.stopPropagation();
    const self: *MarkdownPreview = @ptrCast(@alignCast(context orelse return));
    const button = event.current_target orelse return;
    self.activateMermaidZoomButton(button);
}

fn onMermaidZoomMouse(_: ?*anyopaque, event: *ui.MouseEvent) void {
    // Zoom controls own their mouse sequence. In particular, the preview
    // surface must not see a mousedown as diagram drag/selection start: that
    // would capture the pointer or rebuild the button before the click fires.
    event.stopPropagation();
}

fn onMermaidZoomKey(context: ?*anyopaque, event: *ui.KeyEvent) void {
    switch (event.key) {
        .enter => {},
        .char => |ch| if (ch != ' ') return,
        .text => |text| if (!std.mem.eql(u8, text, " ")) return,
        else => return,
    }
    event.preventDefault();
    event.stopPropagation();
    const self: *MarkdownPreview = @ptrCast(@alignCast(context orelse return));
    const button = event.current_target orelse return;
    self.activateMermaidZoomButton(button);
}

const ScrollSource = enum { editor, preview };

test "markdownPreview: opening Markdown first highlights fences when the grammar arrives" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var window = dispatch.Queue{ .io = io };
    text_mate.setGrammarCatalog(&.{});
    defer text_mate.setGrammarCatalog(&.{});
    text_mate.attachAsyncLoader(io, &window);
    defer text_mate.detachAsyncLoader();

    const editor = try Editor.createFromText(allocator, io,
        \\```zig
        \\const save = try doc.createElement(.div);
        \\```
    , "readme.md", 60, 10);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    const preview = try MarkdownPreview.init(allocator, editor, &window);
    defer preview.deinit();
    try preview.open(null);
    try std.testing.expect(text_mate.hasPendingLoads());
    const plain = preview.content.?.lines[0].spans;
    try std.testing.expectEqual(2, plain.len);
    try std.testing.expect(plain[0].role == .indent);
    try std.testing.expectEqualStrings("const save = try doc.createElement(.div);", plain[1].text);

    const deadline = time_compat.milliTimestamp(io) + 5000;
    while (text_mate.hasPendingLoads() and time_compat.milliTimestamp(io) < deadline) {
        _ = window.dispatch(time_compat.milliTimestamp(io));
        time_compat.sleepMillis(io, 2);
    }
    try std.testing.expect(!text_mate.hasPendingLoads());
    try std.testing.expect(preview.refresh_timer.isScheduled());
    _ = window.dispatch(preview.refresh_timer.pending.?.deadline_ms);
    const spans = preview.content.?.lines[0].spans;
    try std.testing.expect(spans.len > 2);
    try std.testing.expectEqualStrings("const", spans[1].text);
}

test "markdownPreview: image sources load through the surface store" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "image.png", .data = &async_png_1x1 });
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(io, &path_buffer);
    const base = path_buffer[0..length];
    const markdown_path = try std.fs.path.resolve(allocator, &.{ base, "readme.md" });
    defer allocator.free(markdown_path);
    const image_path = try std.fs.path.resolve(allocator, &.{ base, "image.png" });
    defer allocator.free(image_path);

    var io_state = try ui.WorkerIo.init(allocator, io, .{});
    defer io_state.deinit();
    var window = dispatch.Queue.initWithWorkerIo(&io_state);

    var runtime = ui.image.Runtime.init(allocator);
    defer runtime.deinit();
    runtime.setProtocol(.unicode_placeholders);
    runtime.setCellSize(8, 16);

    const editor = try Editor.createFromText(allocator, io, "![shot](image.png)", markdown_path, 40, 10);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    const preview = try MarkdownPreview.init(allocator, editor, &window);
    defer preview.deinit();
    preview.setImageRuntime(&runtime);
    preview.setAsyncIo(window.io);
    try preview.resize(40, 10);
    try preview.open(null);

    const store = preview.images;
    try std.testing.expectEqual(ui.ImageStatus.loading, store.statusForSrc("image.png"));

    var waits: usize = 0;
    while (store.statusForSrc("image.png") != .ready and waits < 4000) : (waits += 1) {
        _ = window.dispatch(time_compat.milliTimestamp(io));
        io.sleep(.fromMilliseconds(1), .awake) catch {};
    }
    try std.testing.expectEqual(ui.ImageStatus.ready, store.statusForSrc("image.png"));
    try std.testing.expect(store.hasKey(image_path));
    // A changed file invalidates the cached source so the rows re-read it.
    try std.testing.expect(preview.usesImagePath(image_path));
}

test "markdownPreview: Mermaid fence renders an image with merman" {
    if (std.c.getenv("MINECODE_MERMAN_TEST") == null) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    try std.testing.expect(mermanAvailableForTest());

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(io, &path_buffer);
    const markdown_path = try std.fs.path.resolve(allocator, &.{ path_buffer[0..length], "readme.md" });
    defer allocator.free(markdown_path);

    var io_state = try ui.WorkerIo.init(allocator, io, .{});
    defer io_state.deinit();
    var window = dispatch.Queue.initWithWorkerIo(&io_state);

    var runtime = ui.image.Runtime.init(allocator);
    defer runtime.deinit();
    runtime.setProtocol(.unicode_placeholders);
    runtime.setCellSize(8, 16);

    const editor = try Editor.createFromText(allocator, io, "```mermaid\nflowchart LR\n A-->B\n```", markdown_path, 80, 20);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    const preview = try MarkdownPreview.init(allocator, editor, &window);
    defer preview.deinit();
    preview.setImageRuntime(&runtime);
    preview.setAsyncIo(window.io);
    try preview.resize(80, 20);
    try preview.open(null);

    var image_url: ?[]const u8 = null;
    var waits: usize = 0;
    while (image_url == null and waits < 10000) : (waits += 1) {
        _ = window.dispatch(time_compat.milliTimestamp(io));
        if (preview.content) |content| {
            for (content.lines) |line| {
                for (line.spans) |span| {
                    if (span.image) |image| {
                        if (std.mem.startsWith(u8, image.url, "data:image/svg+xml;base64,")) image_url = image.url;
                    }
                }
            }
        }
        if (image_url == null) io.sleep(.fromMilliseconds(1), .awake) catch {};
    }
    const url = try allocator.dupe(u8, image_url orelse return error.MermaidImageMissing);
    defer allocator.free(url);
    try std.testing.expect(std.mem.startsWith(u8, url, "data:image/svg+xml;base64,"));
    waits = 0;
    while (preview.images.statusForSrc(url) != .ready and waits < 4000) : (waits += 1) {
        _ = window.dispatch(time_compat.milliTimestamp(io));
        io.sleep(.fromMilliseconds(1), .awake) catch {};
    }
    try std.testing.expectEqual(ui.ImageStatus.ready, preview.images.statusForSrc(url));
}

test "markdownPreview: Mermaid diagrams are centered and zoom in place" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const svg_url = "data:image/svg+xml;base64,PHN2ZyB4bWxucz0iaHR0cDovL3d3dy53My5vcmcvMjAwMC9zdmciIHdpZHRoPSI4MCIgaGVpZ2h0PSI0MCI+PHJlY3QgeD0iMTAiIHk9IjUiIHdpZHRoPSI2MCIgaGVpZ2h0PSIzMCIgZmlsbD0iI2FhYmJjYyIvPjwvc3ZnPg==";
    const renderer = struct {
        fn lookup(_: *anyopaque, source: []const u8) ?markdown.Rendered {
            return if (std.mem.eql(u8, source, "A --> B")) .{ .image = svg_url } else null;
        }
    };
    const Surface = struct {
        fn onMouse(context: ?*anyopaque, event: *ui.MouseEvent) void {
            if (event.default_prevented) return;
            const preview: *MarkdownPreview = @ptrCast(@alignCast(context orelse return));
            const body = preview.body.element orelse return;
            if (event.current_target != body) return;
            const origin = body.boundingRect();
            var local = event.*;
            local.x -|= origin.x.snap();
            local.y -|= origin.y.snap();
            event.preventDefault();
            event.stopPropagation();
            _ = preview.handleMouse(&local);
        }
    };
    const color_utils = @import("../../../../vs/platform/theme/common/colorUtils.zig");
    const color_theme = @import("../../../../vs/workbench/services/themes/common/colorThemeData.zig");
    const icon_registry = @import("../../../../vs/platform/theme/common/iconRegistry.zig");
    const browser_icon_presentation = @import("../../../../vs/workbench/services/themes/browser/iconPresentation.zig");

    var color_registry = color_utils.ColorRegistry.init(allocator);
    defer color_registry.deinit();
    const theme = try color_theme.ColorThemeData.createUnloadedTheme(allocator, &color_registry, "mermaid-zoom-test", &.{});
    defer theme.deinit();
    var icon_registry_instance = icon_registry.IconRegistry.init(allocator);
    defer icon_registry_instance.deinit();
    try icon_registry_instance.seedCatalog();
    var icon_presenter = browser_icon_presentation.IconPresentation{
        .registry = &icon_registry_instance,
        .font_mode = .nerd,
    };
    const palette = theme_colors_mod.ThemeColors.init(theme).withIcons(icon_presenter.interface());

    var ui_window = try ui.Window.init(allocator, .{ .cols = 40, .rows = 12 });
    defer ui_window.deinit();
    const parent = try ui_window.document().createElement(.div);
    ui_window.document().setRoot(parent);

    var runtime = ui.image.Runtime.init(allocator);
    defer runtime.deinit();
    runtime.setProtocol(.unicode_placeholders);
    runtime.setCellSize(8, 16);

    const editor = try Editor.createFromText(allocator, io, "placeholder", "/tmp/docs/mermaid.md", 40, 12);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    const preview = try MarkdownPreview.init(allocator, editor, null);
    defer preview.deinit();
    preview.setImageRuntime(&runtime);
    preview.setThemeColors(&palette);
    try preview.body.mountWithListener(parent, .{
        .context = preview,
        .mouse_down = Surface.onMouse,
        .mouse_move = Surface.onMouse,
        .mouse_up = Surface.onMouse,
        .click = Surface.onMouse,
        .wheel = Surface.onMouse,
    });
    try std.testing.expectEqual(ui.ImageStatus.ready, preview.images.request(svg_url, io));

    preview.content = try markdown.parseDocument(allocator, io, "```mermaid\nA --> B\n```", .{
        .mermaid = .{ .context = undefined, .lookup = renderer.lookup },
    });
    try preview.resize(40, 12);
    preview.visible = true;
    try preview.onPaint(0, 0, 40, 12);

    const layout = &preview.document.?;
    try std.testing.expectEqual(@as(usize, 0), layout.code_blocks.len);
    try std.testing.expectEqual(@as(usize, 1), layout.images.len);
    const placement = layout.images[0];
    try std.testing.expect(placement.mermaid);
    try std.testing.expectEqual(@as(usize, 1), placement.row);
    try std.testing.expectEqual(@as(usize, 14), placement.col);
    try std.testing.expectEqual(@as(usize, 10), placement.cols);
    try std.testing.expectEqual(@as(usize, 3), placement.rows);
    try std.testing.expectEqual(@as(usize, 1), placement.container_col);
    try std.testing.expectEqual(@as(usize, 36), placement.container_cols);
    try std.testing.expectEqual(@as(usize, 1), placement.padding);

    const root = preview.scroll_view.?.contentNode();
    const wrapper = findPreviewNode(root, "data-mermaid-diagram", "true") orelse return error.MissingMermaidWrapper;
    const context_json = wrapper.getAttribute("data-vscode-context") orelse return error.MissingMermaidContext;
    try std.testing.expect(std.mem.indexOf(u8, context_json, "\"webviewSection\":\"mermaid\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, context_json, "\"mermaidSource\":\"A --> B\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, context_json, "\"preventDefaultContextMenuItems\":true") != null);
    try std.testing.expectEqual(ui.Overflow.hidden, wrapper.computedStyle().overflow);
    const wrapper_rect = wrapper.boundingRect();
    try std.testing.expectEqual(@as(f64, 0), wrapper_rect.floatY());
    try std.testing.expectEqual(@as(f64, 38), wrapper_rect.floatW());
    try std.testing.expectEqual(@as(f64, 5), wrapper_rect.floatH());
    try std.testing.expectEqual(base_code_background, wrapper.style().background.?);
    try std.testing.expectEqual(ui.Visibility.visible, wrapper.hoverStyle().?.visibility.?);
    try std.testing.expect(findPreviewNode(root, "data-code-block-copy", "true") == null);

    var image = findPreviewNode(wrapper, "alt", "Mermaid diagram") orelse return error.MissingMermaidImage;
    try std.testing.expectEqual(@as(f32, 10), image.style().width.?.cells);
    try std.testing.expectEqual(@as(f32, 3), image.style().height.?.cells);
    const image_rect = image.boundingRect();
    try std.testing.expectEqual(@as(f64, 1), image_rect.floatY() - wrapper_rect.floatY());
    try std.testing.expectApproxEqAbs(@as(f64, 14), image_rect.floatX() - wrapper_rect.floatX(), 0.5);
    const zoom_out = findPreviewNode(wrapper, "data-mermaid-zoom", "out") orelse return error.MissingZoomOut;
    const zoom_percent = findPreviewNode(wrapper, "data-mermaid-zoom", "reset") orelse return error.MissingZoomReset;
    const zoom_in = findPreviewNode(wrapper, "data-mermaid-zoom", "in") orelse return error.MissingZoomIn;
    try std.testing.expectEqual(ui.Visibility.hidden, zoom_in.computedStyle().visibility);
    const out_label = try zoom_out.textContentAlloc(allocator);
    defer allocator.free(out_label);
    const percent_label = try zoom_percent.textContentAlloc(allocator);
    defer allocator.free(percent_label);
    const in_label = try zoom_in.textContentAlloc(allocator);
    defer allocator.free(in_label);
    try std.testing.expectEqualStrings("\u{eb82}", out_label);
    try std.testing.expectEqualStrings("100%", percent_label);
    try std.testing.expectEqualStrings("\u{eb81}", in_label);
    try std.testing.expectEqual(@as(f64, 1), zoom_out.boundingRect().floatY() - wrapper_rect.floatY());
    try std.testing.expectEqual(@as(f64, 1), zoom_percent.boundingRect().floatY() - wrapper_rect.floatY());
    try std.testing.expectEqual(@as(f64, 1), zoom_in.boundingRect().floatY() - wrapper_rect.floatY());
    try std.testing.expect(zoom_out.boundingRect().floatX() < zoom_percent.boundingRect().floatX());
    try std.testing.expect(zoom_percent.boundingRect().floatX() < zoom_in.boundingRect().floatX());

    // Clicking + must work through the real preview mouse surface from the
    // initial 100% state; its mousedown must not turn into diagram drag or
    // selection that rebuilds the button before the click fires.
    try clickMermaidZoomButton(&ui_window, preview, "in");
    try std.testing.expectApproxEqAbs(@as(f64, 1.25), preview.mermaid_zooms.get(svg_url).?.scale, 1e-9);
    try std.testing.expect(preview.mermaid_drag == null);
    image = findPreviewNode(preview.scroll_view.?.contentNode(), "alt", "Mermaid diagram") orelse return error.MissingMermaidImage;
    try std.testing.expectEqual(@as(f32, 13), image.style().width.?.cells);
    try std.testing.expectEqual(@as(f32, 4), image.style().height.?.cells);
    const percent_125 = findPreviewNode(preview.scroll_view.?.contentNode(), "data-mermaid-zoom", "reset") orelse return error.MissingZoomReset;
    const percent_125_label = try percent_125.textContentAlloc(allocator);
    defer allocator.free(percent_125_label);
    try std.testing.expectEqualStrings("125%", percent_125_label);
    try std.testing.expect(percent_125.boundingRect().floatW() >= 4);

    try clickMermaidZoomButton(&ui_window, preview, "out");
    try std.testing.expect(preview.mermaid_zooms.get(svg_url) == null);
    image = findPreviewNode(preview.scroll_view.?.contentNode(), "alt", "Mermaid diagram") orelse return error.MissingMermaidImage;
    try std.testing.expectEqual(@as(f32, 10), image.style().width.?.cells);
    try clickMermaidZoomButton(&ui_window, preview, "in");
    try std.testing.expectApproxEqAbs(@as(f64, 1.25), preview.mermaid_zooms.get(svg_url).?.scale, 1e-9);
    try clickMermaidZoomButton(&ui_window, preview, "reset");
    try std.testing.expect(preview.mermaid_zooms.get(svg_url) == null);
    image = findPreviewNode(preview.scroll_view.?.contentNode(), "alt", "Mermaid diagram") orelse return error.MissingMermaidImage;
    try std.testing.expectEqual(@as(f32, 10), image.style().width.?.cells);
    const reset_label = try (findPreviewNode(preview.scroll_view.?.contentNode(), "data-mermaid-zoom", "reset") orelse return error.MissingZoomReset).textContentAlloc(allocator);
    defer allocator.free(reset_label);
    try std.testing.expectEqualStrings("100%", reset_label);

    // Ctrl/Alt+wheel zooms around the pointer. One wheel notch is three lines
    // and one upstream 1.25 zoom-in step.
    var wheel = ui.MouseEvent{ .kind = .wheel, .mods = .{ .ctrl = true }, .x = 20, .y = 1, .delta_y = -3 };
    _ = try ui_window.dispatchMouseAt(&wheel);
    try std.testing.expect(wheel.default_prevented);
    try std.testing.expectApproxEqAbs(@as(f64, 1.25), preview.mermaid_zooms.get(svg_url).?.scale, 1e-9);
    try preview.onPaint(0, 0, 40, 12);

    // Upstream quick zoom: Alt+click zooms in; Alt+Shift+click zooms out.
    preview.activateMermaidZoom(placement.block_id, "reset");
    try preview.onPaint(0, 0, 40, 12);
    var alt_click = ui.MouseEvent{ .kind = .click, .button = .left, .mods = .{ .alt = true }, .x = 20, .y = 1, .detail = 1 };
    _ = preview.handleMouse(&alt_click);
    try std.testing.expectApproxEqAbs(@as(f64, 1.25), preview.mermaid_zooms.get(svg_url).?.scale, 1e-9);
    preview.activateMermaidZoom(placement.block_id, "reset");
    try preview.onPaint(0, 0, 40, 12);

    // Plain primary-button dragging pans a zoomed diagram. The release/click
    // pair is consumed so it cannot also select text or activate a link.
    preview.activateMermaidZoom(placement.block_id, "in");
    preview.activateMermaidZoom(placement.block_id, "in");
    try std.testing.expectApproxEqAbs(@as(f64, 1.5625), preview.mermaid_zooms.get(svg_url).?.scale, 1e-9);
    var down = ui.MouseEvent{ .kind = .down, .button = .left, .x = 20, .y = 1 };
    _ = preview.handleMouse(&down);
    try std.testing.expect(preview.mermaid_drag != null);
    var motion = ui.MouseEvent{ .kind = .move, .button = .left, .x = 22, .y = 2 };
    _ = preview.handleMouse(&motion);
    try std.testing.expectApproxEqAbs(@as(f64, 2), preview.mermaid_zooms.get(svg_url).?.center_x, 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 1), preview.mermaid_zooms.get(svg_url).?.center_y, 1e-9);
    var up = ui.MouseEvent{ .kind = .up, .button = .left, .x = 22, .y = 2 };
    _ = preview.handleMouse(&up);
    try std.testing.expect(preview.mermaid_drag == null);
    try std.testing.expect(preview.mermaid_suppress_click);
    var release_click = ui.MouseEvent{ .kind = .click, .button = .left, .x = 22, .y = 2, .detail = 1 };
    _ = preview.handleMouse(&release_click);
    try std.testing.expect(!preview.mermaid_suppress_click);
}

fn clickMermaidZoomButton(window: *ui.Window, preview: *MarkdownPreview, action: []const u8) !void {
    var hover = ui.MouseEvent{ .kind = .move, .x = 10, .y = 1 };
    _ = try window.dispatchMouseAt(&hover);
    const root = preview.scroll_view.?.contentNode();
    const wrapper = findPreviewNode(root, "data-mermaid-diagram", "true") orelse return error.MissingMermaidWrapper;
    const button = findPreviewNode(wrapper, "data-mermaid-zoom", action) orelse return error.MissingZoomControl;
    const rect = button.boundingRect();
    const x: usize = rect.x.snap();
    const y: usize = rect.y.snap();
    var hovered: ?*ui.Node = window.document().elementFromPoint(x, y) orelse return error.MissingHoveredZoomControl;
    var action_found = false;
    while (hovered) |node| : (hovered = node.parent) {
        if (node.getAttribute("data-mermaid-zoom")) |found| {
            action_found = std.mem.eql(u8, found, action);
            break;
        }
    }
    if (!action_found) return error.ZoomControlNotHit;

    var down = ui.MouseEvent{ .kind = .down, .button = .left, .x = x, .y = y, .detail = 1 };
    _ = try window.dispatchMouseAt(&down);
    // The host presents dirty preview state before the next mouse event. If
    // mousedown fell through to preview drag/selection, this rebuild would
    // replace the pressed button and suppress its click.
    if (preview.dirty) try preview.onPaint(0, 0, preview.width, preview.height);
    var up = ui.MouseEvent{ .kind = .up, .button = .left, .x = x, .y = y, .detail = 1 };
    _ = try window.dispatchMouseAt(&up);
    try preview.onPaint(0, 0, preview.width, preview.height);
}

fn findPreviewNode(node: *ui.Node, attribute: []const u8, value: []const u8) ?*ui.Node {
    if (node.getAttribute(attribute)) |actual| {
        if (std.mem.eql(u8, actual, value)) return node;
    }
    var child = node.firstChild();
    while (child) |current| : (child = current.nextSibling()) {
        if (findPreviewNode(current, attribute, value)) |found| return found;
    }
    return null;
}

fn mermanAvailableForTest() bool {
    var child = std.process.spawn(std.testing.io, .{
        .argv = &.{ "merman-cli", "--version" },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    }) catch return false;
    const term = child.wait(std.testing.io) catch return false;
    return term == .exited and term.exited == 0;
}

test "markdownPreview: task inputs survive wrapping and inline images" {
    const allocator = std.testing.allocator;
    var content = try markdown.parseDocument(allocator, std.testing.io,
        \\- [x] [done](https://example.org) today
        \\- [ ] ![icon](icon.png) todo
    , .{});
    defer content.deinit();
    var layout = try preview_doc.build(allocator, &content, 10, .{ .images = &.{
        .{ .url = "icon.png", .width = 8, .height = 16 },
    } });
    defer layout.deinit();
    try std.testing.expectEqual(3, layout.rowCount());
    try std.testing.expectEqualStrings("https://example.org", layout.linkAt(0, 2) orelse return error.MissingLink);
    try std.testing.expectEqual(1, layout.images.len);
    try std.testing.expectEqual(2, layout.images[0].col);
    const continuation = try layout.rowText(allocator, 1);
    defer allocator.free(continuation);
    try std.testing.expectEqualStrings("  today", continuation);

    var doc = try ui.Document.init(allocator, .{ .cols = 10, .rows = 3 });
    defer doc.deinit();
    const root = try doc.createElement(.div);
    doc.setRoot(root);
    var renderer: markdown.Dom = .{};
    for ([_]usize{ 0, 2 }) |index| {
        const row = layout.rows[index];
        const mounted = try renderer.mount(root, row, row.spans, .{}, .{ .r = 90, .g = 90, .b = 90 });
        try mounted.append();
        const checkbox = mounted.body.firstChild().?;
        try std.testing.expect(checkbox.isCheckbox() and checkbox.isDisabled());
        try std.testing.expectEqual(index == 0, checkbox.isChecked());
    }
}

test "markdownPreview: task checkboxes use the palette's Nerd Font glyphs" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const color_utils = @import("../../../../vs/platform/theme/common/colorUtils.zig");
    const color_theme = @import("../../../../vs/workbench/services/themes/common/colorThemeData.zig");
    const icon_registry = @import("../../../../vs/platform/theme/common/iconRegistry.zig");
    const browser_icon_presentation = @import("../../../../vs/workbench/services/themes/browser/iconPresentation.zig");

    var color_registry = color_utils.ColorRegistry.init(allocator);
    defer color_registry.deinit();
    const theme = try color_theme.ColorThemeData.createUnloadedTheme(allocator, &color_registry, "markdown-task-test", &.{});
    defer theme.deinit();
    var registry = icon_registry.IconRegistry.init(allocator);
    defer registry.deinit();
    try registry.seedCatalog();
    var icons = browser_icon_presentation.IconPresentation{ .registry = &registry, .font_mode = .nerd };
    const palette = theme_colors_mod.ThemeColors.init(theme).withIcons(icons.interface());

    var ui_window = try ui.Window.init(allocator, .{ .cols = 40, .rows = 6 });
    defer ui_window.deinit();
    const parent = try ui_window.document().createElement(.div);
    ui_window.document().setRoot(parent);
    const editor = try Editor.createFromText(allocator, io, "- [x] done\n- [ ] todo", "/tmp/docs/tasks.md", 40, 6);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    const preview = try MarkdownPreview.init(allocator, editor, null);
    defer preview.deinit();
    try preview.body.mount(parent);
    preview.setThemeColors(&palette);
    try preview.resize(40, 6);
    try preview.open(null);
    try preview.onPaint(0, 0, 40, 6);
    try ui_window.paintFrame();

    try expectPreviewGlyphs(allocator, &ui_window, "\u{f0135}", "\u{f0131}");

    // The same palette's icon presentation decides the plain text fallback.
    icons.font_mode = .plain;
    try preview.forceRefresh();
    try preview.onPaint(0, 0, 40, 6);
    try ui_window.paintFrame();
    try expectPreviewGlyphs(allocator, &ui_window, "☑", "☐");
}

fn expectPreviewGlyphs(allocator: Allocator, window: *ui.Window, checked: []const u8, unchecked: []const u8) !void {
    var saw_checked = false;
    var saw_unchecked = false;
    for (0..window.grid().rows) |row| {
        const text = try window.grid().rowText(allocator, row);
        defer allocator.free(text);
        if (std.mem.indexOf(u8, text, checked) != null) saw_checked = true;
        if (std.mem.indexOf(u8, text, unchecked) != null) saw_unchecked = true;
    }
    try std.testing.expect(saw_checked);
    try std.testing.expect(saw_unchecked);
}

test "markdownPreview: links request the pointer shape" {
    const allocator = std.testing.allocator;
    var ui_window = try ui.Window.init(allocator, .{ .cols = 40, .rows = 4 });
    defer ui_window.deinit();
    const parent = try ui_window.document().createElement(.div);
    ui_window.document().setRoot(parent);
    const io = std.testing.io;
    const editor = try Editor.createFromText(
        allocator,
        io,
        "See [link](https://example.com)\n\ntext\n\ntext\n\ntext\n\ntext",
        "/tmp/docs/readme.md",
        40,
        4,
    );
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    const preview = try MarkdownPreview.init(allocator, editor, null);
    defer preview.deinit();
    try preview.body.mount(parent);

    try preview.resize(40, 4);
    try preview.open(null);
    try preview.onPaint(0, 0, 40, 4);
    try ui_window.paintFrame();

    // The line node starts after the one-cell content margin: "See " is text,
    // "link" is an inline link element with the hand shape.
    try std.testing.expectEqual(ui.Pointer.text, (try preview.pointerAt(1, 0)).?);
    try std.testing.expectEqual(ui.Pointer.pointer, (try preview.pointerAt(5, 0)).?);

    // The overflowing document paints a scrollbar in the last column; it is
    // chrome, not text.
    try std.testing.expectEqual(ui.Pointer.default, (try preview.pointerAt(39, 0)).?);
}

test "markdownPreview: scroll, source edits and disposal update the mounted window" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var ui_window = try ui.Window.init(allocator, .{ .cols = 40, .rows = 6 });
    defer ui_window.deinit();
    const parent = try ui_window.document().createElement(.div);
    ui_window.document().setRoot(parent);
    const editor = try Editor.createFromText(
        allocator,
        io,
        "# First\n\nParagraph one\n\nParagraph two\n\nParagraph three\n\nParagraph four\n\nParagraph five",
        "/tmp/docs/window.md",
        40,
        6,
    );
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    const preview = try MarkdownPreview.init(allocator, editor, null);
    var disposed = false;
    defer if (!disposed) preview.deinit();
    try preview.body.mount(parent);
    try preview.resize(40, 6);
    try preview.open(null);
    try preview.onPaint(0, 0, 40, 6);
    try ui_window.paintFrame();
    const initial = try ui_window.grid().rowText(allocator, 0);
    defer allocator.free(initial);
    try std.testing.expect(std.mem.indexOf(u8, initial, "First") != null);

    var wheel = ui.MouseEvent{ .kind = .wheel, .delta_y = 2 };
    _ = preview.handleMouse(&wheel);
    try std.testing.expect(preview.scroll > 0);
    try preview.onPaint(0, 0, 40, 6);
    try ui_window.paintFrame();
    const scrolled = try ui_window.grid().rowText(allocator, 0);
    defer allocator.free(scrolled);
    try std.testing.expect(!std.mem.eql(u8, initial, scrolled));

    // Rapid wheel input is applied to the retained DOM and every repaint
    // presents a fresh grid.
    var rapid_wheel = ui.MouseEvent{ .kind = .wheel, .delta_y = 1 };
    for (0..3) |_| {
        _ = preview.handleMouse(&rapid_wheel);
        try preview.onPaint(0, 0, 40, 6);
        try ui_window.paintFrame();
        try std.testing.expectEqual(@as(usize, 40), ui_window.grid().cols);
    }

    // A source edit triggers the upstream content listener and debounced
    // refresh timer; the next paint updates the mounted document rows.
    try editor.document.applyFileOperationContents("# Second\n\nUpdated body.", false);
    _ = preview.refresh_timer.tick(time_compat.milliTimestamp(preview.clockIo()) + 1000);
    preview.scroll = 0;
    preview.dirty = true;
    try preview.onPaint(0, 0, 40, 6);
    try ui_window.paintFrame();
    const updated = try ui_window.grid().rowText(allocator, 0);
    defer allocator.free(updated);
    try std.testing.expect(std.mem.indexOf(u8, updated, "Second") != null);
    try std.testing.expect(std.mem.indexOf(u8, updated, "First") == null);

    preview.deinit();
    disposed = true;
    try ui_window.paintFrame();
    for (0..6) |row| {
        const text = try ui_window.grid().rowText(allocator, row);
        defer allocator.free(text);
        try std.testing.expectEqual(@as(usize, 0), std.mem.trim(u8, text, " ").len);
    }
}

/// A 1x1 PNG fixture for the preview's image-source test.
const async_png_1x1 = [_]u8{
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

const pane_mod = @import("../../../../vs/workbench/browser/parts/editor/editorPane.zig");
const Tab = pane_mod.Tab;
const EditorViewFactory = pane_mod.EditorViewFactory;
const FileEditorInput = @import("../../../../vs/workbench/common/editor.zig").IFileEditorInput;
const MarkdownPreviewConfig = preview_config.MarkdownPreviewConfig;
const groups = @import("../../../../vs/workbench/services/editor/common/editorGroupsService.zig");

pub fn fromTab(tab: *const Tab) ?*MarkdownPreview {
    const surface = tab.markdown_preview orelse return null;
    return @ptrCast(@alignCast(surface.context));
}

/// Port of DynamicMarkdownPreview.create in the Markdown extension. A
/// WebviewInput gives the preview its own tab and normal group lifecycle.
fn resolveMarkdownColor(context: *anyopaque, id: []const u8) ?ui.Color {
    const palette: *const theme_colors_mod.ThemeColors = @ptrCast(@alignCast(context));
    return palette.colorOptional(id);
}

pub fn initMarkdownPanel(manager: *Manager, factory: EditorViewFactory, allocator: Allocator, source: *FileEditorInput, source_editor: *Editor, group: *groups.EditorGroup, config: MarkdownPreviewConfig, palette: ?*const theme_colors_mod.ThemeColors, runtime: *ui.image.Runtime, async_io: ?Io, window: *@import("../../../../vs/base/common/windowDispatch.zig").Queue) !*Tab {
    const self = try allocator.create(Tab);
    errdefer allocator.destroy(self);
    const title = try std.fmt.allocPrint(allocator, "Preview {s}", .{source.base.getName()});
    defer allocator.free(title);
    const panel_input = try createPanelInput(allocator, title);
    errdefer panel_input.dispose(panel_input.context);
    const editor = try Editor.createFromText(allocator, source.document.io, "", panel_input.resource_path, 1, 1);
    errdefer {
        editor.deinit();
        allocator.destroy(editor);
    }
    editor.setReadOnly(true);
    const view = try factory(allocator, editor);
    errdefer view.deinit();
    self.* = .{ .allocator = allocator, .editor = editor, .view = view, .file_input = null, .input = panel_input.input, .image_runtime = runtime, .async_io = async_io, .window = window };
    const preview = try createMarkdownPreview(self, manager, source.document, source_editor, config, palette);
    errdefer preview.deinit();
    self.markdown_panel = .{ .input = panel_input.input, .context = panel_input.context, .dispose = panel_input.dispose, .set_title = panel_input.set_title, .source = source.retain(), .source_group = group.id };
    self.markdown_preview = preview.surfaceInterface(manager, self);
    return self;
}

fn createMarkdownPreview(self: *Tab, manager: *Manager, source: *EditorDocument, editor: ?*Editor, config: MarkdownPreviewConfig, palette: ?*const theme_colors_mod.ThemeColors) !*MarkdownPreview {
    const preview = try MarkdownPreview.initFromDocument(self.allocator, source, editor, self.window);
    errdefer preview.deinit();
    preview.manager = manager;
    preview.menu_tab = self;
    preview.clipboard = manager.clipboard;
    preview.setFindStateCallback(.{ .context = manager, .notify = Manager.onFindStateChanged });
    preview.setImageRuntime(self.image_runtime);
    if (self.async_io) |io| preview.setAsyncIo(io);
    preview.setConfig(config);
    preview.setThemeColors(palette);
    try preview.resize(self.last_width, self.last_height);
    try preview.open(if (editor) |view| topmost.getVisibleLine(view) else null);
    return preview;
}

pub fn updateMarkdownPanel(self: *Tab, source: *FileEditorInput, source_editor: ?*Editor) !void {
    const panel = &self.markdown_panel.?;
    if (panel.source == source and fromTab(self).?.editor == source_editor) return;
    const manager: *Manager = @ptrCast(@alignCast(self.markdown_preview.?.delegate));
    const old = fromTab(self).?;
    const preview = try createMarkdownPreview(self, manager, source.document, source_editor, manager.getConfiguration(source.document.path), old.theme);
    errdefer preview.deinit();
    const title = try std.fmt.allocPrint(self.allocator, "Preview {s}", .{source.base.getName()});
    defer self.allocator.free(title);
    const surface = preview.surfaceInterface(manager, self);
    var had_focus = false;
    if (old.body.element) |body| if (body.parent) |parent| {
        had_focus = body.contains(body.ownerDocument().focusedElement());
        try surface.body.mountWithListener(parent, surface.listener);
    };
    try panel.set_title(panel.context, title);
    old.deinit();
    panel.source.deinit();
    panel.source = source.retain();
    self.markdown_preview = surface;
    if (had_focus) self.focusEditor();
}

pub fn toggleMarkdownEditor(manager: *Manager, self: *Tab, config: MarkdownPreviewConfig, palette: ?*const theme_colors_mod.ThemeColors) !void {
    if (fromTab(self)) |preview| {
        preview.deinit();
        self.markdown_preview = null;
        if (self.file_input != null) self.input.editor_id = "default";
    } else {
        const preview = try createMarkdownPreview(self, manager, self.editor.document, self.editor, config, palette);
        errdefer preview.deinit();
        const surface = preview.surfaceInterface(manager, self);
        if (self.element) |parent| try surface.body.mountWithListener(parent, surface.listener);
        self.markdown_preview = surface;
        if (self.file_input != null) self.input.editor_id = Manager.custom_editor_view_type;
        self.view.detach();
    }
    self.layoutCells(self.last_width, self.last_height);
}

test "markdownPreview: summary clicks reflow Markdown and dragging selects without toggling" {
    const t = std.testing;
    const editor = try Editor.createFromText(t.allocator, t.io,
        \\<details>
        \\<summary>More</summary>
        \\
        \\[Inside](https://example.org)
        \\
        \\</details>
        \\
        \\After
    , "/tmp/docs/disclosure.md", 40, 10);
    defer {
        editor.deinit();
        t.allocator.destroy(editor);
    }
    const preview = try MarkdownPreview.init(t.allocator, editor, null);
    defer preview.deinit();
    try preview.resize(40, 10);
    try preview.open(null);
    const closed_rows = preview.document.?.rowCount();
    const closed = try preview.document.?.rowText(t.allocator, 0);
    defer t.allocator.free(closed);
    try t.expectEqualStrings("▸ More", closed);
    try t.expectEqual(0, preview.document.?.links.len);

    var event = ui.MouseEvent{ .kind = .down, .button = .left, .x = 1, .y = 0 };
    _ = preview.handleMouse(&event);
    event.kind = .up;
    _ = preview.handleMouse(&event);
    try t.expect(preview.document.?.rowCount() > closed_rows);
    try t.expectEqual(1, preview.document.?.links.len);
    try preview.resize(32, 10);
    try preview.updatePreview(true);
    const opened = try preview.document.?.rowText(t.allocator, 0);
    defer t.allocator.free(opened);
    try t.expectEqualStrings("▾ More", opened);
    event.x = 3;
    event.kind = .down;
    _ = preview.handleMouse(&event);
    event.kind = .move;
    event.x = 6;
    _ = preview.handleMouse(&event);
    event.kind = .up;
    _ = preview.handleMouse(&event);
    try t.expect(preview.selection.selection.nonempty());
    try t.expectEqual(1, preview.document.?.links.len);
    event.kind = .down;
    _ = preview.handleMouse(&event);
    event.kind = .up;
    _ = preview.handleMouse(&event);
    try t.expectEqual(closed_rows, preview.document.?.rowCount());
    try t.expectEqual(0, preview.document.?.links.len);
    try t.expect(!preview.selection.selection.nonempty());
}

test "markdownPreview: double and triple click select word and paragraph units" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try Editor.createFromText(
        allocator,
        io,
        "alpha beta gamma. Second sentence.",
        "/tmp/docs/selection.md",
        40,
        10,
    );
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    const preview = try MarkdownPreview.init(allocator, editor, null);
    defer preview.deinit();
    try preview.resize(40, 10);
    try preview.open(null);
    preview.options.double_click_to_switch_to_editor = false;

    var down = ui.MouseEvent{ .kind = .down, .button = .left, .x = 7, .y = 0, .detail = 2 };
    var up = down;
    up.kind = .up;
    try std.testing.expect(preview.handleMouse(&down) == null);
    try std.testing.expect(preview.handleMouse(&up) == null);
    const word = try preview.selection.copyText(preview.document.?.rowSource(), allocator);
    defer allocator.free(word);
    try std.testing.expectEqualStrings("beta", word);

    down.detail = 3;
    down.x = 7;
    up.detail = 3;
    up.x = 7;
    _ = preview.handleMouse(&down);
    _ = preview.handleMouse(&up);
    const paragraph = try preview.selection.copyText(preview.document.?.rowSource(), allocator);
    defer allocator.free(paragraph);
    try std.testing.expectEqualStrings("alpha beta gamma. Second sentence.", paragraph);

    preview.options.double_click_to_switch_to_editor = true;
    down.detail = 2;
    up.detail = 2;
    _ = preview.handleMouse(&down);
    const action = preview.handleMouse(&up) orelse return error.ExpectedShowSource;
    try std.testing.expect(action == .show_source);
    try std.testing.expect(!preview.selection.selection.nonempty());
}

test "markdownPreview: selecting a table neither highlights nor copies its border" {
    const t = std.testing;
    const editor = try Editor.createFromText(
        t.allocator,
        t.io,
        "| Path | Role |\n| --- | --- |\n| alpha | one |\n| beta | two |",
        "/tmp/docs/table-selection.md",
        32,
        12,
    );
    defer {
        editor.deinit();
        t.allocator.destroy(editor);
    }
    const preview = try MarkdownPreview.init(t.allocator, editor, null);
    defer preview.deinit();
    try preview.resize(32, 12);
    try preview.open(null);
    const document = &preview.document.?;

    const grid_row = try document.rowText(t.allocator, 0);
    defer t.allocator.free(grid_row);
    try t.expect(document.rows[0].table_row.?.kind == .top);
    try t.expect(std.mem.indexOfAny(u8, grid_row, "┌┬┐├┼┤└┴┘─│") == null);

    preview.selection.selection.begin(.{ .row = 0, .column = 0 }, false);
    preview.selection.selection.update(.{ .row = document.rows.len - 1, .column = std.math.maxInt(usize) });
    const copied = try preview.selection.copyText(document.rowSource(), t.allocator);
    defer t.allocator.free(copied);
    try t.expect(std.mem.indexOfAny(u8, copied, "┌┬┐├┼┤└┴┘─│") == null);
    try t.expect(std.mem.indexOf(u8, copied, "Path") != null);
    try t.expect(std.mem.indexOf(u8, copied, "Role") != null);
    try t.expect(std.mem.indexOf(u8, copied, "alpha") != null);
    try t.expect(std.mem.indexOf(u8, copied, "two") != null);
    try t.expectEqual(@as(usize, 2), std.mem.count(u8, copied, "\n"));
}

test "markdownPreview: table border stays unhighlighted while cells select" {
    const t = std.testing;
    var ui_window = try ui.Window.init(t.allocator, .{ .cols = 32, .rows = 12 });
    defer ui_window.deinit();
    const parent = try ui_window.document().createElement(.div);
    ui_window.document().setRoot(parent);
    const editor = try Editor.createFromText(
        t.allocator,
        t.io,
        "| Path | Role |\n| --- | --- |\n| alpha | one |\n| beta | two |",
        "/tmp/docs/table-paint.md",
        32,
        12,
    );
    defer {
        editor.deinit();
        t.allocator.destroy(editor);
    }
    const preview = try MarkdownPreview.init(t.allocator, editor, null);
    defer preview.deinit();
    try preview.body.mount(parent);
    try preview.resize(32, 12);
    try preview.open(null);
    try preview.onPaint(0, 0, 32, 12);
    try ui_window.paintFrame();

    const document = &preview.document.?;
    preview.selection.selection.begin(.{ .row = 0, .column = 0 }, false);
    preview.selection.selection.update(.{ .row = document.rows.len - 1, .column = std.math.maxInt(usize) });
    preview.dirty = true;
    try preview.onPaint(0, 0, 32, 12);
    try ui_window.paintFrame();

    const selected = ui.cell.packColor(.{ .r = 38, .g = 79, .b = 120 });
    const grid = ui_window.grid();
    var saw_border = false;
    var saw_selected_text = false;
    for (0..grid.rows) |y| {
        for (0..grid.cols) |x| {
            const cell = grid.cluster[grid.index(x, y)];
            switch (cell) {
                '┌', '┬', '┐', '├', '┼', '┤', '└', '┴', '┘', '─', '│' => {
                    saw_border = true;
                    try t.expect(grid.bg[grid.index(x, y)] != selected);
                },
                'a'...'z' => {
                    saw_selected_text = true;
                    try t.expectEqual(selected, grid.bg[grid.index(x, y)]);
                },
                else => {},
            }
        }
    }
    try t.expect(saw_border);
    try t.expect(saw_selected_text);
}

test "markdownPreview: opening at 0x0 defers layout until resize and avoids duplicate same-width layout" {
    const t = std.testing;
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(t.allocator);
    for (0..30) |i| {
        try body.print(t.allocator, "## Section {d}\n\nParagraph {d} with words that wrap across columns.\n\n", .{ i, i });
    }
    const editor = try Editor.createFromText(t.allocator, t.io, body.items, "/tmp/docs/deferred.md", 80, 20);
    defer {
        editor.deinit();
        t.allocator.destroy(editor);
    }

    const preview = try MarkdownPreview.init(t.allocator, editor, null);
    defer preview.deinit();

    // Opening before the pane assigns real dimensions parses `content` (so
    // async grammar loads start) but defers building `document` instead of
    // laying out at width 1.
    try preview.resize(0, 0);
    try preview.open(40.0);
    try t.expect(preview.content != null);
    try t.expect(preview.document == null);
    try t.expectEqual(@as(?f64, 40.0), preview.pending_start_line);

    // First real resize lays out once at `width - 2` and applies pending_start_line.
    try preview.resize(65, 20);
    try t.expect(preview.document != null);
    try t.expectEqual(@as(usize, 63), preview.document.?.width);
    try t.expectEqual(@as(?f64, null), preview.pending_start_line);
    try t.expect(preview.scroll > 0);
    const first_arena = preview.document.?.arena;

    // A height-only resize keeps the same `content_width` and reuses `document`.
    try preview.resize(65, 25);
    try t.expectEqual(first_arena, preview.document.?.arena);
}
