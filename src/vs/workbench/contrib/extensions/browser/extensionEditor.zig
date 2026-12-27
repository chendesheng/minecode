// Port of `src/vs/workbench/contrib/extensions/browser/extensionEditor.ts`.
// The upstream ExtensionEditor/NavBar lifecycle is preserved: `createEditor`
// builds the retained template once, `render`/`renderNavbar`/`onNavbarChange`
// and the `open*` tab methods update it from model and service events, and
// `layout` reflows the active contents. There is no per-frame paint callback.
// Terminal adaptations: header, action bar, navbar, feature list and the
// visible Markdown rows are DOM nodes in the owning `ui.Window`. The header
// action bar keeps upstream's `.actions-status-container > .monaco-action-bar
// > .actions-container > .action-item` hierarchy with `<button>` action labels
// and the NavBar renders its actions as buttons. A square image spanning
// four text rows replaces the 128px icon, with a codicon fallback. The
// terminal retains its version and installation state labels. The subtitle
// wraps at widget boundaries and the navbar reserves a row for its border.
// Sponsor and remote badges are not represented by the terminal model.
// The shared Markdown document layout replaces the README/changelog webviews.
// Right-clicking the page opens the upstream webview context menu; copy uses
// the native DOM selection when present and the projected Markdown selection
// otherwise, while cut/paste remain read-only no-ops.
// Anchors add TUI-specific "Open Link" and "Copy Link" entries; opening
// follows the same external/extension/anchor activation path as a left click.
// Minecode also uses the file preview's hover copy button for code blocks
// in the extension document. Upstream's script-free details webview omits it.
// The padded container owns its virtual rows, with list and quote gutters
// extending outside its background.
// Dependencies and extension packs use the same Markdown projection instead
// of browser trees/grids. Terminal view helpers handle Markdown scrolling,
// selection and theme changes. Local or gallery manifest/README/changelog data is displayed without
// executing HTML. README images are published as replaced `img` elements over
// the row layout through a pane-owned image store; as in the details webview's
// `renderBody`, only `https:` and `data:` sources are displayable. The
// body and additional-details panes scroll inside retained `ui.ScrollView`s;
// their ScrollbarElement colors come from the active theme. AdditionalDetailsWidget
// projects sections into Markdown with wrapping rows and UTC dates. Disk/cache
// sizes and native folder links aren't exposed by the terminal inventory.
const std = @import("std");
const codicons = @import("../../../../base/common/codicons.zig");
const icon_presentation = @import("../../../../platform/theme/common/iconPresentation.zig");
const ui = @import("ui");
const model = @import("../common/extensions.zig");
const service_mod = @import("extensionsWorkbenchService.zig");
const input_mod = @import("../common/extensionsInput.zig");
const css = @import("media/extensionEditor_css.zig");
const widgets = @import("extensionsWidgets.zig");
const features = @import("extensionFeaturesTab.zig");
const list = @import("extensionsList.zig");
const editor_theme = @import("../../../../editor/common/editorTheme.zig");
const markdown = @import("../../../../editor/common/markdown/markdownTerminalRenderer.zig");
const markdown_dom = @import("../../../../editor/common/markdown/markdownDomRenderer.zig");
const markdown_css = @import("../../../../editor/common/markdown/markdown_css.zig");
const document = @import("../../../../../extensions/markdown-language-features/src/preview/documentRenderer.zig");
const preview_dom = @import("../../../../../extensions/markdown-language-features/preview-src/index.zig");
const mermaid_renderer = @import("../../../../../extensions/mermaid-markdown-features/preview-src/markdown/index.zig");
const context_menus = @import("../../../../platform/contextview/browser/contextMenuService.zig");
const menu_service_mod = @import("../../../../platform/actions/common/menuService.zig");
const contextkey = @import("../../../../platform/contextkey/common/contextkey.zig");
const webview_context = @import("../../webview/browser/webviewContext.zig");
const app_theme = @import("../../../../platform/theme/common/theme.zig");
const theme = @import("../../../browser/themeColors.zig");
const SignalSubscription = @import("../../../../base/common/event.zig").SignalSubscription;
const RequestService = @import("../../../../platform/request/node/requestService.zig").RequestService;
const text_mate = @import("../../../services/textMate/browser/textMateTokenizationFeature.zig");
const TokenizationRegistry = @import("../../../../editor/common/tokenizationRegistry.zig").TokenizationRegistry;
const TokenizationSupportChangedEvent = @import("../../../../editor/common/languages.zig").TokenizationSupportChangedEvent;
const additionalDetailsText = renderAdditionalDetails;
const base_code_background = ui.Color{ .r = 30, .g = 30, .b = 30 };

pub const Tab = enum {
    readme,
    features,
    changelog,
    dependencies,
    extensionPack,

    pub fn label(self: Tab) []const u8 {
        return switch (self) {
            .readme => "Details",
            .features => "Features",
            .changelog => "Changelog",
            .dependencies => "Dependencies",
            .extensionPack => "Extension Pack",
        };
    }
};

const Action = enum {
    enable,
    disable,
    enable_workspace,
    disable_workspace,
    install,
    uninstall,
    update,
    versions,
    manage,
    restart_extensions,
    installing,
    uninstalling,
    fn label(self: Action) []const u8 {
        return switch (self) {
            .enable => "Enable",
            .disable => "Disable",
            .enable_workspace => "Enable (Workspace)",
            .disable_workspace => "Disable (Workspace)",
            .install => "Install",
            .uninstall => "Uninstall",
            .update => "Update",
            .versions => "Versions…",
            .manage => "⚙",
            .restart_extensions => "Restart Extensions",
            .installing => "Installing…",
            .uninstalling => "Uninstalling…",
        };
    }
};
const action_slot_count = @typeInfo(Action).@"enum".field_names.len;
const tab_slot_count = @typeInfo(Tab).@"enum".field_names.len;

const dispatch = @import("../../../../base/common/windowDispatch.zig");
const gallery = @import("../../../../platform/extensionManagement/common/extensionGalleryService.zig");
const RemoteAssets = gallery.ExtensionGalleryService.DetailAssets;
const RemoteResult = gallery.ExtensionGalleryService.DetailError!RemoteAssets;
const AssetJob = struct {
    pane: *ExtensionEditor,
    completion: dispatch.Task,
    future: std.Io.Future(RemoteResult),
};
fn loadRemote(allocator: std.mem.Allocator, io: std.Io, gallery_url: []const u8, extension: model.IExtension) RemoteResult {
    const service: gallery.ExtensionGalleryService = .{ .allocator = allocator, .io = io, .service_url = gallery_url };
    return service.getDetails(extension.identifier, extension.version, extension.target_platform, .{
        .manifest = extension.manifest_url,
        .readme = extension.readme_url,
        .changelog = extension.changelog_url,
    });
}
fn runAssets(job: *AssetJob) RemoteResult {
    defer job.completion.post();
    const pane = job.pane;
    const io = pane.window.?.io;
    return dispatch.workerCall(io, loadRemote, .{ pane.allocator, dispatch.backingIo(io), pane.service.gallery_url orelse "", pane.input.snapshot });
}

pub const ExtensionEditor = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    service: *service_mod.ExtensionsWorkbenchService,
    input: *input_mod.ExtensionsInput,
    listener: ?SignalSubscription = null,
    tokenization_listener: ?usize = null,
    markdown_parse_in_progress: bool = false,
    arena: std.heap.ArenaAllocator,
    template: ?Template = null,
    extension: ?model.IExtension = null,
    manifest: std.json.Value = .null,
    feature_tab: features.ExtensionFeaturesTab,
    readme: []const u8 = "No README available.",
    changelog: ?[]const u8 = null,
    active_tab: Tab = .readme,
    content: ?markdown.Content = null,
    content_layout: ?document.Document = null,
    body_mounted: ?markdown_dom.MountedDocument = null,
    body_dom_height: usize = 0,
    additional_content: ?markdown.Content = null,
    additional_layout: ?document.Document = null,
    additional_mounted: ?markdown_dom.MountedDocument = null,
    additional_dom_height: usize = 0,
    additional_scroll: usize = 0,
    selection: ui.text_selection.Projection = .{},
    flashed_code_block: ?usize = null,
    copy_feedback: ui.CopyButton.State = .{ .theme = editor_theme.copyButtonTheme(null) },
    selection_area: enum { body, additional } = .body,
    clipboard: ?@import("../../../../platform/clipboard/common/clipboardService.zig").IClipboardService = null,
    context_menu: ?context_menus.IContextMenuService = null,
    menu_service: ?*menu_service_mod.MenuService = null,
    context_keys: ?contextkey.IContextKeyService = null,
    scroll: usize = 0,
    viewport: usize = 0,
    content_top: usize = 0,
    width: usize = 0,
    height: usize = 0,
    palette: ?*const theme.ThemeColors = null,
    status: []const u8 = "",
    focus_area: enum { body, actions, navbar, feature_list, additional } = .body,
    focused_action: usize = 0,
    action_bindings: [action_slot_count]ActionBinding = undefined,
    action_entries: [action_slot_count]ActionEntry = @splat(.{}),
    action_order: [6]Action = undefined,
    action_order_len: usize = 0,
    feature_rows: std.ArrayList(FeatureRow),
    window: ?*dispatch.Queue = null,
    body: ?*ui.Node = null,
    current_identifier: []const u8 = "",
    asset_job: ?*AssetJob = null,
    mermaid: mermaid_renderer.Renderer,
    mermaid_completion: dispatch.Task = .{},
    remote_assets: ?RemoteAssets = null,
    /// The README/changelog webview's `img-src https: data:` policy. Sources
    /// outside it keep their alt text, exactly as the browser webview does.
    images: *ui.ImageStore,
    // A store entry owns a single virtual placement. The README may display
    // the same image at a different size from the header.
    icon_images: ?*ui.ImageStore = null,
    icon_completion: dispatch.Task = .{},
    image_runtime: ?*ui.image.Runtime = null,
    /// Decoded pixel sizes for inline layout. Unresolved sources keep their alt text.
    image_specs: std.ArrayList(document.ImageSpec),
    request_service: ?RequestService = null,
    image_changed: bool = false,
    image_completion: dispatch.Task = .{},
    opener: ?*@import("../../../../platform/opener/common/opener.zig").ExternalOpener = null,
    body_scroll: ?*ui.ScrollView = null,
    body_scroll_root: ?*ui.Node = null,
    body_images: std.ArrayList(MountedBodyImage) = .empty,
    additional_scroll_view: ?*ui.ScrollView = null,
    additional_scroll_view_root: ?*ui.Node = null,

    const MountedBodyImage = struct {
        node: *ui.Node,
        url: []const u8,
        cols: usize,
        rows: usize,
    };

    pub fn init(allocator: std.mem.Allocator, io: std.Io, service: *service_mod.ExtensionsWorkbenchService, input: *input_mod.ExtensionsInput, window: ?*dispatch.Queue, runtime: ?*ui.image.Runtime) !*ExtensionEditor {
        const self = try allocator.create(ExtensionEditor);
        self.* = .{
            .allocator = allocator,
            .io = io,
            .service = service,
            .input = input,
            .arena = std.heap.ArenaAllocator.init(allocator),
            .window = window,
            .feature_tab = features.ExtensionFeaturesTab.init(allocator, &service.feature_registry),
            .mermaid = .{ .allocator = allocator },
            .images = undefined,
            .image_specs = .empty,
            .feature_rows = .empty,
        };
        self.images = ui.ImageStore.init(allocator, runtime, "") catch |err| {
            self.feature_rows.deinit(self.allocator);
            self.image_specs.deinit(self.allocator);
            allocator.destroy(self);
            return err;
        };
        errdefer self.deinit();
        self.image_runtime = runtime;
        if (runtime != null) {
            const icons = try ui.ImageStore.init(allocator, runtime, "");
            self.icon_images = icons;
            icons.setOnChange(.{ .context = self, .notify = onIconChanged });
            icons.setOnAnimationFrame(.{ .context = self, .notify = onAnimationFrame });
            icons.on_runtime_change = .{ .context = self, .notify = onIconRuntimeChanged };
        }
        self.images.setOnChange(.{ .context = self, .notify = onImagesChanged });
        self.images.setOnAnimationFrame(.{ .context = self, .notify = onAnimationFrame });
        self.images.on_runtime_change = .{ .context = self, .notify = onImageRuntimeChanged };
        for (&self.action_bindings, 0..) |*binding, index| {
            binding.* = .{ .editor = self, .action = @fromBackingInt(@intCast(index)), .index = 0 };
        }
        if (window) |queue| {
            self.icon_completion = .{ .queue = queue, .context = self, .run = onIconCompletion, .progress = true };
            self.image_completion = .{ .queue = queue, .context = self, .run = onImageCompletion, .progress = true };
            self.mermaid_completion = .{ .queue = queue, .context = self, .run = onMermaidCompletion, .progress = true };
            self.mermaid.io = queue.io;
            self.mermaid.delivery = &self.mermaid_completion;
            self.request_service = RequestService.init(allocator, dispatch.backingIo(io));
            if (self.icon_images) |icons| icons.setRemoteFetch(.{ .context = self, .fetch = fetchRemoteImage });
            self.images.setRemoteFetch(.{ .context = self, .fetch = fetchRemoteImage });
        }
        self.selection.repaint_rows = .{ .context = self, .notify = flashChanged };
        self.setThemeColors(null);
        if (input.snapshot.state == .Uninstalled and window != null) try self.requestRemote();
        try self.update();
        self.listener = try service.on_change.listenSignal(self, onChange);
        self.tokenization_listener = try TokenizationRegistry.instance.onDidChange(self, onTokenizationChanged);
        return self;
    }

    pub fn deinit(self: *ExtensionEditor) void {
        if (self.listener) |listener| listener.dispose();
        if (self.tokenization_listener) |listener| {
            TokenizationRegistry.instance.unsubscribe(listener);
            self.tokenization_listener = null;
        }
        self.cancelRemote();
        self.icon_completion.detach();
        self.image_completion.detach();
        self.mermaid_completion.detach();
        self.mermaid.deinit();
        // The store joins in-flight loads; their host fetch borrows the
        // request service, so the store goes first.
        if (self.icon_images) |icons| icons.deinit();
        self.images.deinit();
        if (self.request_service) |*service| service.deinit();
        self.request_service = null;
        self.feature_rows.deinit(self.allocator);
        self.image_specs.deinit(self.allocator);
        if (self.template) |*template| {
            template.navbar.deinit();
            self.template = null;
        }
        if (self.body) |body| {
            body.remove();
            body.release();
            self.body = null;
        }
        if (self.body_scroll) |view| self.allocator.destroy(view);
        if (self.body_scroll_root) |root| root.release();
        if (self.additional_scroll_view) |view| self.allocator.destroy(view);
        if (self.additional_scroll_view_root) |root| root.release();
        self.body_scroll = null;
        self.body_scroll_root = null;
        self.additional_scroll_view = null;
        self.additional_scroll_view_root = null;
        if (self.remote_assets) |*assets| assets.deinit();
        self.clearContent();
        self.body_images.deinit(self.allocator);
        self.clearAdditionalDetails();
        self.feature_tab.deinit();
        self.arena.deinit();
        self.allocator.destroy(self);
    }

    fn requestRemote(self: *ExtensionEditor) !void {
        const window = self.window orelse return;
        const job = try self.allocator.create(AssetJob);
        job.* = .{ .pane = self, .completion = .{ .queue = window, .context = self, .run = applyAssets, .progress = true }, .future = undefined };
        self.asset_job = job;
        job.future = window.io.async(runAssets, .{job});
    }

    fn applyAssets(context: *anyopaque, _: i64, _: bool) bool {
        const self: *ExtensionEditor = @ptrCast(@alignCast(context));
        const job = self.asset_job orelse return false;
        self.asset_job = null;
        if (self.remote_assets) |*assets| assets.deinit();
        defer self.allocator.destroy(job);
        self.remote_assets = job.future.await(self.window.?.io) catch null;
        self.update() catch {
            self.status = "Unable to load extension details.";
            self.renderTemplateSafe();
            self.renderActiveViewSafe();
        };
        return true;
    }

    fn cancelRemote(self: *ExtensionEditor) void {
        const job = self.asset_job orelse return;
        self.asset_job = null;
        job.completion.detach();
        if (job.future.cancel(self.window.?.io)) |loaded| {
            var assets = loaded;
            assets.deinit();
        } else |_| {}
        self.allocator.destroy(job);
    }

    fn onChange(self: *ExtensionEditor) !void {
        // A failed detail refresh must not prevent other inventory subscribers
        // from observing the new inventory.
        self.update() catch {
            self.status = "Unable to load extension details.";
            self.renderTemplateSafe();
            self.renderActiveViewSafe();
        };
    }

    /// `renderBody` in extensionEditor.ts serves the Markdown webview with
    /// `img-src https: data:`; every other scheme keeps its alt text.
    fn displayableImageSource(url: []const u8) bool {
        return std.ascii.startsWithIgnoreCase(url, "https://") or std.ascii.startsWithIgnoreCase(url, "data:image/");
    }

    /// The window-owned Io (`ui.WorkerIo`). Image sources load as fibers on the
    /// window thread; a pane without a window keeps the alt text.
    fn imageIo(self: *const ExtensionEditor) ?std.Io {
        const window = self.window orelse return null;
        const scheduler = window.scheduler orelse return null;
        return scheduler.io();
    }

    /// Routes a README image request through the ported request service, so the
    /// same proxy policy and 30 s deadline as the Markdown preview apply. The
    /// status and headers travel with the body for the store's HTTP cache.
    fn fetchRemoteImage(
        context: *anyopaque,
        allocator: std.mem.Allocator,
        _: std.Io,
        request: ui.HttpRequest,
    ) anyerror!ui.HttpResponse {
        const self: *ExtensionEditor = @ptrCast(@alignCast(context));
        const service = if (self.request_service) |*value| value else return error.NoRequestService;
        const request_types = @import("../../../../base/parts/request/common/request.zig");
        var headers = request_types.IHeaders.init(allocator);
        defer headers.deinit();
        for (request.headers) |header| try headers.append(header.name, header.value);
        const options = request_types.IRequestOptions{
            .url = request.url,
            .headers = &headers,
            .call_site = "extensionEditor.image",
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

    fn requestIcon(self: *ExtensionEditor) void {
        const store = self.icon_images orelse return;
        if (!self.image_runtime.?.enabled()) return;
        const extension = self.extension orelse return;
        _ = store.request(extension.icon_url orelse return, self.imageIo() orelse return);
    }

    fn onIconChanged(context: *anyopaque) void {
        const self: *ExtensionEditor = @ptrCast(@alignCast(context));
        self.icon_completion.post();
    }

    fn onIconCompletion(context: *anyopaque, _: i64, _: bool) bool {
        const self: *ExtensionEditor = @ptrCast(@alignCast(context));
        const previous = self.viewport;
        self.renderTemplateSafe();
        if (previous != self.viewport) {
            self.clampScroll();
            self.renderActiveViewSafe();
        }
        self.requestPresentation();
        return true;
    }

    fn onIconRuntimeChanged(context: *anyopaque) void {
        const self: *ExtensionEditor = @ptrCast(@alignCast(context));
        self.requestIcon();
        _ = onIconCompletion(context, 0, false);
    }

    fn onImagesChanged(context: *anyopaque) void {
        const self: *ExtensionEditor = @ptrCast(@alignCast(context));
        self.image_changed = true;
        self.image_completion.post();
    }

    fn onAnimationFrame(context: *anyopaque) void {
        const self: *ExtensionEditor = @ptrCast(@alignCast(context));
        self.requestPresentation();
    }

    fn onImageCompletion(context: *anyopaque, _: i64, _: bool) bool {
        const self: *ExtensionEditor = @ptrCast(@alignCast(context));
        if (!self.image_changed) return false;
        self.image_changed = false;
        self.rebuildDocumentAfterImages();
        return true;
    }

    fn onMermaidCompletion(context: *anyopaque, _: i64, _: bool) bool {
        const self: *ExtensionEditor = @ptrCast(@alignCast(context));
        if (!self.mermaid.poll()) return false;
        // The renderer result changes the parsed content (code fence to image
        // or terminal diagram), unlike an image source that only changes the
        // row projection. Re-parse with the cached result.
        self.reloadMarkdown() catch {
            self.status = "Unable to render Mermaid diagram.";
            self.renderTemplateSafe();
            self.renderActiveViewSafe();
        };
        self.renderActiveViewSafe();
        return true;
    }

    fn buildOptions(self: *const ExtensionEditor) document.BuildOptions {
        return .{
            .images = self.image_specs.items,
            .indent_prefixes = false,
            .cell = if (self.image_runtime) |runtime| runtime.cellSize() else ui.image.fallback_cell_size,
        };
    }

    /// Queries the store for the README images the row projection can display.
    /// Unknown displayable sources start a load; until it completes the
    /// Markdown alt text is laid out. Mirrors `MarkdownPreview.syncImages`.
    fn syncImages(self: *ExtensionEditor) !void {
        self.image_specs.clearRetainingCapacity();
        const runtime = self.image_runtime orelse return;
        if (!runtime.enabled()) return;
        const content = if (self.content) |*value| value else return;
        const io = self.imageIo() orelse return;
        const store = self.images;
        var seen = std.StringHashMap(void).init(self.allocator);
        defer seen.deinit();
        for (content.lines) |line| {
            for (line.spans) |span| {
                const image = span.image orelse continue;
                const url = std.mem.trim(u8, image.url, " \t\r\n");
                if (!displayableImageSource(url)) continue;
                if (seen.contains(url)) continue;
                try seen.put(url, {});
                if (store.entryForSrc(url)) |entry| {
                    try self.image_specs.append(self.allocator, .{ .url = url, .width = entry.width_px, .height = entry.height_px });
                    continue;
                }
                if (store.statusForSrc(url) != .unknown) continue;
                _ = store.request(url, io);
            }
        }
    }

    /// Rebuilds the Markdown row projection after the image store resolved a
    /// source or the terminal image protocol/cell size changed.
    fn rebuildDocumentAfterImages(self: *ExtensionEditor) void {
        self.syncImages() catch {
            self.status = "Unable to load extension details.";
            self.renderTemplateSafe();
            return;
        };
        if (self.width == 0) return;
        const content = if (self.content) |*value| value else return;
        if (self.content_layout) |*document_layout| document_layout.deinit();
        self.content_layout = null;
        self.content_layout = document.build(self.allocator, content, self.documentWidth() -| 2, self.buildOptions()) catch null;
        // Inline images can move a selection's columns even when the number
        // of rows stays the same, just as in MarkdownPreview.
        if (self.selection_area == .body) self.selection.clear();
        self.clampScroll();
        self.renderActiveViewSafe();
    }

    fn onImageRuntimeChanged(context: *anyopaque) void {
        const self: *ExtensionEditor = @ptrCast(@alignCast(context));
        self.rebuildDocumentAfterImages();
    }

    fn clearContent(self: *ExtensionEditor) void {
        self.body_images.clearRetainingCapacity();
        if (self.body_mounted) |*m| m.deinit();
        self.body_mounted = null;
        self.body_dom_height = 0;
        if (self.content_layout) |*document_layout| document_layout.deinit();
        self.content_layout = null;
        // Cancelling a copy flash can synchronously notify the view.
        if (self.selection_area == .body) self.selection.clear();
        if (self.content) |*content| content.deinit();
        self.content = null;
    }

    fn clearAdditionalDetails(self: *ExtensionEditor) void {
        if (self.additional_mounted) |*m| m.deinit();
        self.additional_mounted = null;
        self.additional_dom_height = 0;
        if (self.additional_layout) |*document_layout| document_layout.deinit();
        self.additional_layout = null;
        if (self.selection_area == .additional) self.selection.clear();
        if (self.additional_content) |*content| content.deinit();
        self.additional_content = null;
    }

    fn additionalWidth(self: *const ExtensionEditor) usize {
        // Upstream hides the sidebar below 500 CSS pixels and reserves a
        // quarter of the body otherwise. Use whole-cell geometry in the TUI.
        return if (self.width >= 80 and self.additional_content != null) @max(24, self.width / 4) else 0;
    }

    fn bodyWidth(self: *const ExtensionEditor) usize {
        const additional = self.additionalWidth();
        return self.width -| (if (additional > 0) additional + 1 else 0);
    }

    fn featureListWidth(self: *const ExtensionEditor) usize {
        return if (self.active_tab == .features and self.feature_tab.available.len > 0 and self.bodyWidth() >= 35) @min(24, @max(16, self.bodyWidth() / 3)) else 0;
    }

    fn documentWidth(self: *const ExtensionEditor) usize {
        const feature_width = self.featureListWidth();
        return self.bodyWidth() -| (if (feature_width > 0) feature_width + 1 else 0);
    }

    fn selectFeature(self: *ExtensionEditor, index: usize) !void {
        if (self.feature_tab.select(index)) {
            self.scroll = 0;
            try self.reloadMarkdown();
            self.renderActiveViewSafe();
        }
    }

    fn renderAdditionalDetails(self: *ExtensionEditor, container: *ui.Node, extension: ?*const model.IExtension) !void {
        self.clearAdditionalDetails();
        const template = if (self.template) |*value| value else return;
        const doc = container.ownerDocument();
        const layer = try doc.createElement(.div);
        try layer.setStyle(.{ .position = .absolute, .display = .none });
        _ = try container.appendChild(layer);
        template.additional_layer = layer;
        const extension_value = extension orelse return;
        const local = self.service.findLocal(extension_value.identifier);
        const snapshot = &self.input.snapshot;
        const remote = self.service.galleryInfo(extension_value.identifier) orelse
            if (snapshot.state == .Uninstalled) snapshot else null;
        var details = if (remote) |entry| entry.* else null;
        if (details) |*entry| {
            if (self.remote_assets) |assets| {
                if (std.mem.eql(u8, snapshot.version, entry.version)) {
                    if (assets.categories.len > 0) entry.categories = assets.categories;
                    if (assets.license_url) |url| entry.license_url = url;
                }
            }
        }
        const source = try additionalDetailsText(self.allocator, local, if (details) |*entry| entry else null, self.manifest, self.service.gallery_url);
        defer self.allocator.free(source);
        if (source.len == 0) return;
        self.additional_content = try markdown.parseDocument(self.allocator, self.io, source, self.markdownOptions());
        const width = self.additionalWidth();
        if (width > 0) self.additional_layout = try document.build(self.allocator, &self.additional_content.?, width -| 2, .{ .indent_prefixes = false });
    }

    fn readFile(self: *ExtensionEditor, location: []const u8, names: []const []const u8) ?[]const u8 {
        const allocator = self.arena.allocator();
        for (names) |name| {
            const path = std.fs.path.join(allocator, &.{ location, name }) catch continue;
            return std.Io.Dir.cwd().readFileAlloc(self.io, path, allocator, .limited(16 * 1024 * 1024)) catch continue;
        }
        return null;
    }

    fn hasItems(value: std.json.Value) bool {
        return value == .array and value.array.items.len > 0;
    }

    fn update(self: *ExtensionEditor) !void {
        self.mermaid.invalidate();
        self.clearContent();
        self.clearAdditionalDetails();
        self.arena.deinit();
        self.arena = .init(self.allocator);
        self.extension = null;
        self.manifest = .null;
        self.readme = "No README available.";
        self.changelog = null;
        const local = self.service.findLocal(self.input.identifier);
        const extension = local orelse if (self.input.snapshot.state == .Uninstalled) &self.input.snapshot else {
            self.readme = "Extension is no longer installed.";
            self.active_tab = .readme;
            try self.feature_tab.setManifestWithRuntime(.null, false);
            if (self.template != null) try self.render(false);
            return;
        };
        const allocator = self.arena.allocator();
        self.extension = try extension.clone(allocator);
        if (local != null) if (self.service.galleryInfo(extension.identifier)) |remote| {
            if (remote.icon_url) |url| self.extension.?.icon_url = try allocator.dupe(u8, url);
            self.extension.?.install_count = remote.install_count;
            self.extension.?.rating = remote.rating;
            self.extension.?.rating_count = remote.rating_count;
            self.extension.?.publisher_verified = remote.publisher_verified;
            self.extension.?.publisher = try allocator.dupe(u8, remote.publisher);
            self.extension.?.publisher_domain = if (remote.publisher_domain) |domain| try allocator.dupe(u8, domain) else null;
        };
        if (local != null) {
            if (self.readFile(extension.location, &.{"package.json"})) |raw| {
                self.manifest = std.json.parseFromSliceLeaky(std.json.Value, allocator, raw, .{}) catch .null;
            }
            self.readme = self.readFile(extension.location, &.{ "README.md", "readme.md", "Readme.md", "README" }) orelse "No README available.";
            self.changelog = self.readFile(extension.location, &.{ "CHANGELOG.md", "changelog.md", "Changelog.md", "CHANGELOG" });
        } else if (self.remote_assets) |assets| {
            if (assets.manifest) |raw| self.manifest = std.json.parseFromSliceLeaky(std.json.Value, allocator, raw, .{}) catch .null;
            self.readme = assets.readme orelse "No README available.";
            self.changelog = assets.changelog;
        } else if (self.asset_job != null) {
            self.readme = "Loading extension details…";
        }
        self.extension.?.icon_url = try self.service.iconUrl(allocator, self.extension.?);
        self.requestIcon();
        try self.feature_tab.setManifestWithRuntime(self.manifest, self.service.getRuntimeStatus(self.input.identifier) != null);
        if (self.template != null) try self.render(false);
    }

    fn dependencyContent(self: *ExtensionEditor, key: []const u8) ![]u8 {
        var output: std.Io.Writer.Allocating = .init(self.allocator);
        defer output.deinit();
        const value = features.property(self.manifest, key);
        if (value == .array) for (value.array.items) |entry| {
            if (entry != .string) continue;
            const item = self.service.findLocal(entry.string);
            try output.writer.print("- [{s}](<minecode-extension-id:{s}>){s}\n", .{ if (item) |extension| extension.display_name else entry.string, entry.string, if (item != null) " (Installed)" else "" });
        };
        return output.toOwnedSlice();
    }

    fn activeMarkdownSource(self: *ExtensionEditor) ![]const u8 {
        return switch (self.active_tab) {
            .readme => self.detailsMarkdownSource(),
            .changelog => self.changelog orelse "No changelog available.",
            .features => self.feature_tab.renderSelectedWithRuntime(self.manifest, self.service.getRuntimeStatus(self.input.identifier)),
            .dependencies => self.dependencyContent("extensionDependencies"),
            .extensionPack => self.dependencyContent("extensionPack"),
        };
    }

    fn reloadMarkdown(self: *ExtensionEditor) !void {
        const source = try self.activeMarkdownSource();
        defer switch (self.active_tab) {
            .changelog => {},
            else => self.allocator.free(source),
        };
        try self.renderMarkdown(source);
    }

    /// Upstream `renderMarkdown` renders markdown through the document
    /// renderer and wraps it in a webview. The terminal stores the parsed
    /// document and row layout; `renderBody` mounts the visible rows into the
    /// active document layer.
    fn renderMarkdown(self: *ExtensionEditor, source: []const u8) !void {
        self.markdown_parse_in_progress = true;
        defer self.markdown_parse_in_progress = false;
        var content = try markdown.parseDocument(self.allocator, self.io, source, self.markdownOptions());
        if (self.content) |*old| content.restoreDisclosures(old);
        self.clearContent();
        self.content = content;
        try self.syncImages();
        if (self.width > 0) self.content_layout = try document.build(self.allocator, &self.content.?, self.documentWidth() -| 2, self.buildOptions());
        self.clampScroll();
    }

    fn openMarkdown(self: *ExtensionEditor, source: []const u8, no_content_copy: []const u8, container: *ui.Node) !void {
        const template = if (self.template) |*value| value else return;
        const doc = container.ownerDocument();
        const layer = try doc.createElement(.div);
        try layer.setStyle(.{ .position = .absolute, .display = .none });
        _ = try container.appendChild(layer);
        template.document_layer = layer;
        self.renderMarkdown(source) catch |err| {
            if (err == error.OutOfMemory) return err;
            const message = try doc.createElement(.p);
            try setStyleIfChanged(message, .{
                .position = .absolute,
                .left = cellsDim(1),
                .top = cellsDim(0),
                .color = list.colors(self.palette).dim,
                .user_select = .text,
                .pointer = .text,
            });
            try message.setTextContent(no_content_copy);
            try ui.text_selection.markRow(message);
            _ = try container.appendChild(message);
            return;
        };
        try self.renderBody();
    }

    fn openDetails(self: *ExtensionEditor, extension: ?*const model.IExtension, container: *ui.Node) !void {
        if (self.manifest != .null and hasItems(features.property(self.manifest, "extensionPack")) and self.shallRenderAsExtensionPack(self.manifest)) {
            try self.openExtensionPackReadme(extension, self.manifest, container);
            return;
        }
        try self.openMarkdown(self.readme, "No README available.", container);
    }

    fn shallRenderAsExtensionPack(self: *const ExtensionEditor, manifest: std.json.Value) bool {
        _ = self;
        const categories = features.property(manifest, "categories");
        if (categories != .array) return false;
        for (categories.array.items) |category| {
            if (category == .string and std.ascii.eqlIgnoreCase(category.string, "extension packs")) return true;
        }
        return false;
    }

    fn detailsMarkdownSource(self: *ExtensionEditor) ![]u8 {
        if (self.manifest == .null or !hasItems(features.property(self.manifest, "extensionPack")) or !self.shallRenderAsExtensionPack(self.manifest)) {
            return self.allocator.dupe(u8, self.readme);
        }
        const pack = features.property(self.manifest, "extensionPack");
        var source: std.Io.Writer.Allocating = .init(self.allocator);
        defer source.deinit();
        if (pack == .array) {
            try source.writer.print("Extension Pack ({d})\n\n", .{pack.array.items.len});
            const pack_list = try self.dependencyContent("extensionPack");
            defer self.allocator.free(pack_list);
            try source.writer.writeAll(pack_list);
            try source.writer.writeAll("\n\n");
        }
        try source.writer.writeAll(self.readme);
        return source.toOwnedSlice();
    }

    fn openExtensionPackReadme(self: *ExtensionEditor, extension: ?*const model.IExtension, manifest: std.json.Value, container: *ui.Node) !void {
        _ = extension;
        _ = manifest;
        const source = try self.detailsMarkdownSource();
        defer self.allocator.free(source);
        try self.openMarkdown(source, "No README available.", container);
    }

    fn openChangelog(self: *ExtensionEditor, extension: ?*const model.IExtension, container: *ui.Node) !void {
        _ = extension;
        try self.openMarkdown(self.changelog orelse "No Changelog available.", "No Changelog available.", container);
    }

    fn openFeatures(self: *ExtensionEditor, extension: ?*const model.IExtension, container: *ui.Node) !void {
        _ = extension;
        if (self.manifest == .null) return;
        const template = if (self.template) |*value| value else return;
        const doc = container.ownerDocument();
        const features_layer = try doc.createElement(.div);
        try features_layer.setStyle(.{ .position = .absolute, .display = .none });
        try features_layer.addEventListener(.{ .context = self, .click = onFeatureClick });
        _ = try container.appendChild(features_layer);
        template.feature_layer = features_layer;
        const divider = try doc.createElement(.div);
        try divider.setStyle(.{ .position = .absolute, .display = .none });
        _ = try features_layer.appendChild(divider);
        template.feature_divider = divider;
        const layer = try doc.createElement(.div);
        try layer.setStyle(.{ .position = .absolute, .display = .none });
        _ = try container.appendChild(layer);
        template.document_layer = layer;
        const source = try self.activeMarkdownSource();
        defer self.allocator.free(source);
        try self.renderMarkdown(source);
        try self.renderBody();
    }

    fn openExtensionDependencies(self: *ExtensionEditor, extension: ?*const model.IExtension, container: *ui.Node) !void {
        _ = extension;
        const source = try self.dependencyContent("extensionDependencies");
        defer self.allocator.free(source);
        if (source.len == 0) {
            const message = try container.ownerDocument().createElement(.p);
            try setStyleIfChanged(message, .{
                .position = .absolute,
                .left = cellsDim(1),
                .top = cellsDim(0),
                .color = list.colors(self.palette).dim,
                .user_select = .text,
                .pointer = .text,
            });
            try setTextIfChanged(message, "No Dependencies");
            try ui.text_selection.markRow(message);
            _ = try container.appendChild(message);
            return;
        }
        try self.openMarkdown(source, "No Dependencies", container);
    }

    fn openExtensionPack(self: *ExtensionEditor, extension: ?*const model.IExtension, container: *ui.Node) !void {
        _ = extension;
        if (self.manifest == .null) return;
        const source = try self.dependencyContent("extensionPack");
        defer self.allocator.free(source);
        try self.renderExtensionPack(source, container);
    }

    fn renderExtensionPack(self: *ExtensionEditor, source: []const u8, container: *ui.Node) !void {
        try self.openMarkdown(source, "No extension pack members", container);
    }

    fn onNavbarChangeCallback(context: *anyopaque, id: Tab, focus: bool) void {
        const self: *ExtensionEditor = @ptrCast(@alignCast(context));
        self.onNavbarChange(id, focus) catch |err| {
            std.log.warn("Extension editor tab failed: {s}", .{@errorName(err)});
        };
    }

    fn onNavbarChange(self: *ExtensionEditor, id: Tab, focus: bool) !void {
        _ = focus;
        const template = if (self.template) |*value| value else return;
        self.copy_feedback.copied = null;
        self.clearContent();
        self.clearAdditionalDetails();
        self.feature_rows.clearRetainingCapacity();
        template.details_container = null;
        template.content_container = null;
        template.additional_details_container = null;
        template.feature_layer = null;
        template.feature_divider = null;
        template.document_layer = null;
        template.additional_layer = null;
        template.content.clearChildren();
        self.active_tab = id;
        if (id != .features and self.focus_area == .feature_list) self.focus_area = .body;
        if (id != .readme and id != .features and id != .changelog and id != .dependencies and id != .extensionPack) return;
        try self.open(id);
        try self.renderHeader();
        self.renderActiveViewSafe();
        self.requestPresentation();
    }

    fn open(self: *ExtensionEditor, id: Tab) !void {
        const template = if (self.template) |*value| value else return;
        const doc = template.content.ownerDocument();
        const details = try doc.createElement(.div);
        try details.setStyle(.{ .position = .absolute, .display = .none });
        _ = try template.content.appendChild(details);
        template.details_container = details;
        const content_container = try doc.createElement(.div);
        try content_container.setStyle(.{ .position = .absolute, .display = .none });
        _ = try details.appendChild(content_container);
        template.content_container = content_container;
        const additional_container = try doc.createElement(.div);
        try additional_container.setStyle(.{ .position = .absolute, .display = .none });
        _ = try details.appendChild(additional_container);
        template.additional_details_container = additional_container;
        // Render additional details synchronously to avoid flicker.
        const extension = if (self.extension) |*value| value else null;
        try self.renderAdditionalDetails(additional_container, extension);
        switch (id) {
            .readme => try self.openDetails(extension, content_container),
            .features => try self.openFeatures(extension, content_container),
            .changelog => try self.openChangelog(extension, content_container),
            .dependencies => try self.openExtensionDependencies(extension, content_container),
            .extensionPack => try self.openExtensionPack(extension, content_container),
        }
    }

    pub fn openTab(self: *ExtensionEditor, tab: Tab) !void {
        const template = if (self.template) |*value| value else return;
        if (template.navbar.@"switch"(tab)) {
            self.renderActiveViewSafe();
            return;
        }
        if (tab == .extensionPack) _ = template.navbar.@"switch"(.readme);
    }

    pub fn clearInput(self: *ExtensionEditor) void {
        self.copy_feedback.copied = null;
        self.clearContent();
        self.clearAdditionalDetails();
        self.feature_rows.clearRetainingCapacity();
        if (self.template) |*template| {
            template.navbar.listener = null;
            template.navbar.clear();
            template.content.clearChildren();
            template.details_container = null;
            template.content_container = null;
            template.additional_details_container = null;
            template.feature_layer = null;
            template.feature_divider = null;
            template.document_layer = null;
            template.additional_layer = null;
        }
    }

    fn cycleTab(self: *ExtensionEditor, reverse: bool) !void {
        const template = if (self.template) |*value| value else return;
        if (template.navbar.actions.items.len == 0) return;
        const count = template.navbar.actions.items.len;
        var current: usize = 0;
        for (template.navbar.actions.items, 0..) |action, index| {
            if (action.id == self.active_tab) {
                current = index;
                break;
            }
        }
        const next = if (reverse) (current + count - 1) % count else (current + 1) % count;
        try self.openTab(template.navbar.actions.items[next].id);
    }

    fn clampScroll(self: *ExtensionEditor) void {
        self.scroll = @min(self.scroll, if (self.content_layout) |*document_layout| document_layout.maxScroll(self.viewport, false) else 0);
        self.additional_scroll = @min(self.additional_scroll, if (self.additional_layout) |*document_layout| document_layout.maxScroll(self.viewport, false) else 0);
    }

    fn color(self: *const ExtensionEditor, id: []const u8, fallback: ui.Color) ui.Color {
        return if (self.palette) |palette| palette.colorOr(id, fallback) else fallback;
    }

    fn iconText(self: *const ExtensionEditor, value: icon_presentation.Icon) []const u8 {
        return if (self.palette) |palette| palette.icon(value) else value.fallback;
    }

    pub fn setThemeColors(self: *ExtensionEditor, palette: ?*const theme.ThemeColors) void {
        const palette_changed = self.palette != palette;
        self.palette = palette;
        self.copy_feedback.theme = editor_theme.copyButtonTheme(if (palette) |colors| colors.interface() else null);
        self.selection.feedback = theme.ThemeColors.flashFeedback(palette, self.window);
        // Merman derives its Mermaid palette from dark/light; drop cached
        // diagrams and the resolved README colors when the theme changes.
        const changed = self.mermaid.setOptions(self.mermaidOptions());
        if ((changed or palette_changed) and self.content != null and self.window != null) {
            self.reloadMarkdown() catch {
                self.status = "Unable to refresh extension details.";
            };
        }
        self.renderTemplateSafe();
        self.renderActiveViewSafe();
    }

    fn mermaidOptions(self: *const ExtensionEditor) mermaid_renderer.Options {
        const images = if (self.image_runtime) |runtime| runtime.enabled() else false;
        var diagram_theme: mermaid_renderer.Theme = .dark;
        if (self.palette) |palette| {
            if (!app_theme.isDark(palette.theme.theme_type)) diagram_theme = .default;
        }
        return .{ .images = images, .theme = diagram_theme };
    }

    fn codeBackground(self: *const ExtensionEditor) ui.Color {
        return if (self.palette) |palette| palette.colorOr("textCodeBlock.background", base_code_background) else base_code_background;
    }

    fn markdownOptions(self: *const ExtensionEditor) markdown.ParseOptions {
        return .{
            .request_tokenizer = text_mate.requestTokenizer,
            .code_background = self.codeBackground(),
            .theme_color = if (self.palette) |palette| .{
                .context = @constCast(palette),
                .get = resolveExtensionMarkdownColor,
            } else null,
            .mermaid = .{ .context = @constCast(&self.mermaid), .lookup = mermaid_renderer.Renderer.lookup },
        };
    }

    fn onTokenizationChanged(event: TokenizationSupportChangedEvent, self: *ExtensionEditor) anyerror!void {
        if (self.markdown_parse_in_progress) return;
        const content = if (self.content) |*value| value else return;
        if (content.fence_languages.count() == 0) return;
        if (!event.changedColorMap) {
            for (event.changedLanguages) |language| {
                if (content.fence_languages.contains(language)) break;
            } else return;
        }
        self.reloadMarkdown() catch {
            self.status = "Unable to refresh extension details.";
            self.renderTemplateSafe();
            self.renderActiveViewSafe();
            return;
        };
        self.renderActiveViewSafe();
    }

    pub fn handleKey(self: *ExtensionEditor, event: *const ui.KeyEvent) !bool {
        if (self.clipboard) |clipboard| {
            if (self.selectionDocument()) |document_layout| {
                if (try self.selection.handleKey(document_layout.rowSource(), self.allocator, event, .{ .context = clipboard.context, .write = clipboard.write_text })) {
                    try self.renderActiveView();
                    return true;
                }
            }
        }
        switch (event.key) {
            .tab, .backtab => {
                self.selection.clear();
                const reverse = event.key == .backtab or event.mods.shift;
                const has_features = self.active_tab == .features and self.feature_tab.available.len > 0;
                self.focus_area = switch (self.focus_area) {
                    .body => if (reverse) (if (self.additionalWidth() > 0) .additional else if (has_features) .feature_list else .navbar) else .actions,
                    .actions => if (reverse) .body else .navbar,
                    .navbar => if (reverse) .actions else if (has_features) .feature_list else if (self.additionalWidth() > 0) .additional else .body,
                    .feature_list => if (reverse) .navbar else if (self.additionalWidth() > 0) .additional else .body,
                    .additional => if (reverse) (if (has_features) .feature_list else .navbar) else .body,
                };
                var available: [6]Action = undefined;
                if (self.focus_area == .actions and self.actions(&available).len == 0) self.focus_area = if (reverse) .body else .navbar;
            },
            .left, .right => {
                if (self.focus_area == .actions) {
                    var available: [6]Action = undefined;
                    const count = self.actions(&available).len;
                    if (count == 0) return false;
                    self.focused_action = @min(self.focused_action, count - 1);
                    self.focused_action = if (event.key == .left) (self.focused_action + count - 1) % count else (self.focused_action + 1) % count;
                } else if (self.focus_area == .feature_list and self.feature_tab.available.len > 0) {
                    const count = self.feature_tab.available.len;
                    try self.selectFeature(if (event.key == .left) (self.feature_tab.selected + count - 1) % count else (self.feature_tab.selected + 1) % count);
                } else try self.cycleTab(event.key == .left);
            },
            .enter => {
                if (self.focus_area != .actions) return false;
                var available: [6]Action = undefined;
                const actions_value = self.actions(&available);
                if (actions_value.len == 0) return false;
                self.runAction(actions_value[@min(self.focused_action, actions_value.len - 1)]) catch {
                    self.status = "Unable to manage extension.";
                };
            },
            .up, .down, .page_up, .page_down, .home, .end => {
                if (self.focus_area == .feature_list and self.feature_tab.available.len > 0) {
                    const selected = self.feature_tab.selected;
                    const index = switch (event.key) {
                        .up, .page_up => selected -| 1,
                        .down, .page_down => @min(selected + 1, self.feature_tab.available.len - 1),
                        .home => 0,
                        .end => self.feature_tab.available.len - 1,
                        else => selected,
                    };
                    try self.selectFeature(index);
                    self.renderTemplateSafe();
                    try self.renderActiveView();
                    return true;
                }
                const scroll = if (self.focus_area == .additional) &self.additional_scroll else &self.scroll;
                switch (event.key) {
                    .up => scroll.* -|= 1,
                    .down => scroll.* +|= 1,
                    .page_up => scroll.* -|= self.viewport,
                    .page_down => scroll.* +|= self.viewport,
                    .home => scroll.* = 0,
                    .end => scroll.* = std.math.maxInt(usize),
                    else => unreachable,
                }
            },
            else => return false,
        }
        self.clampScroll();
        self.renderTemplateSafe();
        try self.renderActiveView();
        return true;
    }

    fn actions(self: *ExtensionEditor, result: *[6]Action) []Action {
        const restart = self.service.runtimeState(self.input.identifier) == .RestartExtensions;
        const extension = self.extension orelse {
            if (restart) {
                result[0] = .restart_extensions;
                return result[0..1];
            }
            return result[0..0];
        };
        if (self.service.operationState(self.input.identifier)) |state| {
            result[0] = if (state == .Installing) .installing else .uninstalling;
            return result[0..1];
        }
        if (extension.state == .Uninstalled) {
            if (extension.vsix_url == null) {
                result[0] = .versions;
                return result[0..1];
            }
            result[0] = .install;
            result[1] = if (self.service.context_menu != null) .manage else .versions;
            return result[0..2];
        }
        var count: usize = 0;
        if (restart) {
            result[count] = .restart_extensions;
            count += 1;
        }
        if (self.service.availableUpdate(self.input.identifier) != null) {
            result[count] = .update;
            count += 1;
        }
        result[count] = if (extension.isEnabled()) .disable else .enable;
        count += 1;
        if (!extension.is_builtin) {
            result[count] = .uninstall;
            count += 1;
        }
        if (self.service.context_menu != null) {
            result[count] = .manage;
            count += 1;
        } else if (!extension.is_builtin) {
            result[count] = .versions;
            count += 1;
        }
        return result[0..count];
    }

    fn runAction(self: *ExtensionEditor, action: Action) !void {
        switch (action) {
            .install => if (self.extension) |extension| try self.service.install(extension),
            .update => if (self.service.availableUpdate(self.input.identifier)) |extension| try self.service.install(extension.*),
            .uninstall => try self.service.uninstall(self.input.identifier),
            .versions => try self.service.showVersions(self.input.identifier),
            .manage => {
                const context = self.service.context_menu orelse return;
                const extension = if (self.extension) |*entry| entry else return;
                const menu = try @import("../../../../platform/contextview/browser/contextMenuService.zig").Menu.init(self.allocator, @as(u8, 0), struct {
                    fn run(_: *u8, _: []const u8) !void {}
                }.run);
                errdefer menu.deinit();
                try @import("extensionsActions.zig").addManagementActions(menu, self.service, extension, null);
                var anchor_x: usize = 0;
                var anchor_y: usize = 0;
                if (self.action_entries[@backingInt(Action.manage)].button) |node| {
                    const rect = node.boundingRect();
                    anchor_x = rect.x.snap();
                    anchor_y = rect.y.snap();
                } else if (self.body) |body| {
                    const rect = body.boundingRect();
                    anchor_x = rect.x.snap();
                    anchor_y = rect.y.snap() + 3;
                }
                try context.showContextMenu(menu, .{ .x = @min(anchor_x, self.width -| 1), .y = anchor_y });
            },
            .restart_extensions => try self.service.restartExtensions(),
            .enable, .disable, .enable_workspace, .disable_workspace => {
                _ = try self.service.requestEnablement(self.input.identifier, switch (action) {
                    .enable => .EnabledGlobally,
                    .disable => .DisabledGlobally,
                    .enable_workspace => .EnabledWorkspace,
                    .disable_workspace => .DisabledWorkspace,
                    else => unreachable,
                });
                self.status = "";
            },
            .installing, .uninstalling => {},
        }
    }

    fn onActionClick(context: ?*anyopaque, event: *ui.MouseEvent) void {
        const binding: *ActionBinding = @ptrCast(@alignCast(context.?));
        event.preventDefault();
        event.stopPropagation();
        if (event.button != .left) return;
        const self = binding.editor;
        self.focus_area = .actions;
        self.focused_action = binding.index;
        self.runAction(binding.action) catch {
            self.status = "Unable to manage extension.";
        };
        self.renderTemplateSafe();
        self.renderActiveViewSafe();
    }

    fn flashChanged(context: *anyopaque) void {
        const self: *ExtensionEditor = @ptrCast(@alignCast(context));
        if (self.body_mounted != null or self.additional_mounted != null) {
            self.refreshMountedSelectionAndFlash();
            self.requestPresentation();
            return;
        }
        if (self.selectionDocument() != null) self.renderActiveViewSafe();
    }

    fn copyCodeBlock(context: ?*anyopaque, button: *ui.CopyButton) void {
        const self: *ExtensionEditor = @ptrCast(@alignCast(context.?));
        const clipboard = self.clipboard orelse return;
        if (self.selection_area != .body) {
            self.selection.clear();
            self.selection_area = .body;
        }
        if (self.body_mounted) |*m| {
            const text = m.codeBlockText(button.index) orelse return;
            clipboard.writeText(text) catch return;
            self.flashed_code_block = button.index;
            if (self.content_layout) |*doc_layout| {
                if (button.index < doc_layout.code_blocks.len) {
                    const blk = doc_layout.code_blocks[button.index];
                    self.selection.flashRows(blk.content_start_row, blk.content_end_row);
                } else {
                    self.selection.flashRows(0, 1);
                }
            } else {
                self.selection.flashRows(0, 1);
            }
            button.didCopy();
            self.refreshMountedSelectionAndFlash();
            self.requestPresentation();
            return;
        }
        const document_layout = if (self.content_layout) |*value| value else return;
        preview_dom.copyCodeBlock(document_layout, clipboard, &self.selection, button);
    }

    fn selectionDocument(self: *ExtensionEditor) ?*document.Document {
        return switch (self.selection_area) {
            .body => if (self.content_layout) |*document_layout| document_layout else null,
            .additional => if (self.additional_layout) |*document_layout| document_layout else null,
        };
    }

    fn selectionViewport(self: *ExtensionEditor) ui.text_selection.Viewport {
        const feature_width = self.featureListWidth();
        const left = if (self.selection_area == .additional) self.bodyWidth() + 1 else if (feature_width > 0) feature_width + 1 else 0;
        return .{
            .left = left + 1,
            .top = self.content_top,
            .width = (if (self.selection_area == .additional) self.additionalWidth() else self.documentWidth()) -| 1,
            .height = self.viewport,
            .first_row = if (self.selection_area == .additional) self.additional_scroll else self.scroll,
        };
    }

    fn onMouse(context: ?*anyopaque, event: *ui.MouseEvent) void {
        if (event.default_prevented) return;
        const self: *ExtensionEditor = @ptrCast(@alignCast(context.?));
        const body = self.body orelse return;
        const origin = body.boundingRect();
        var local = event.*;
        local.x -|= origin.x.snap();
        local.y -|= origin.y.snap();
        if (event.kind == .down and event.button == .right) {
            if (body.ownerDocument().focusedElement() != body) {
                _ = @import("../../../../base/browser/ui/viewBody.zig").ViewBody.focusElement(body);
            }
            self.showContextMenu(event, self.linkAt(event, &local));
            event.preventDefault();
            event.stopPropagation();
            return;
        }
        // The header is ordinary retained text, as in extensionEditor.css's
        // `.extension-editor > .header > .details { user-select: text }`.
        // Let the document's selection controller own its pointer input while
        // a body drag still claims moves and releases that leave the content.
        const native_header = local.y < self.content_top;
        const native_message = local.y >= self.content_top and self.content_layout == null and
            (self.additionalWidth() == 0 or local.x <= self.bodyWidth());
        if (local.kind != .wheel and !self.selection.selection.dragging and (native_header or native_message)) {
            if (local.kind == .down and local.button == .left) {
                self.selection.clear();
                self.renderActiveViewSafe();
            }
            return;
        }
        // The virtual document owns text selection, including link activation
        // after a release without a drag. Suppress a second DOM selection.
        event.preventDefault();
        event.stopPropagation();
        const handled = self.handleDocumentMouse(&local) catch |err| {
            std.log.warn("Extension editor input failed: {s}", .{@errorName(err)});
            return;
        };
        if (handled) {
            self.renderTemplateSafe();
            self.renderActiveViewSafe();
        }
    }

    fn showContextMenu(self: *ExtensionEditor, event: *const ui.MouseEvent, link: ?[]const u8) void {
        const context_menu = if (self.context_menu) |menu| menu else (self.service.context_menu orelse return);
        var parent: ?contextkey.IContext = null;
        if (self.context_keys) |keys| parent = keys.getContext();
        webview_context.show(.{
            .allocator = self.allocator,
            .menu_service = self.menu_service,
            .context_menu = context_menu,
            .parent = parent,
            .source = event.target,
            .link = link,
            .anchor = context_menus.Anchor.mouse(event),
            .handler = .{ .context = self, .run = runContextMenuCommand },
        }) catch |err| std.log.warn("Extension editor context menu failed: {s}", .{@errorName(err)});
    }

    fn copySelection(self: *ExtensionEditor) bool {
        const clipboard = self.clipboard orelse return false;
        if (self.body) |body| {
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
        if (self.selectionDocument()) |document_layout| {
            if (self.selection.selection.nonempty()) {
                const value = self.selection.copyText(document_layout.rowSource(), self.allocator) catch return false;
                defer self.allocator.free(value);
                clipboard.writeText(value) catch return false;
                self.selection.flash.start(self.selection.selection, self.selection.feedback, self.selection.repaint_rows);
                self.renderActiveViewSafe();
                return true;
            }
        }
        return false;
    }

    fn runContextMenuCommand(context: *anyopaque, command_id: []const u8, data: *const webview_context.Context) anyerror!void {
        const self: *ExtensionEditor = @ptrCast(@alignCast(context));
        if (std.mem.eql(u8, command_id, "editor.action.clipboardCopyAction")) {
            _ = self.copySelection();
            return;
        }
        if (std.mem.eql(u8, command_id, "editor.action.clipboardCutAction") or
            std.mem.eql(u8, command_id, "editor.action.clipboardPasteAction")) return;
        if (std.mem.eql(u8, command_id, webview_context.open_link_command_id)) {
            const href = data.string(webview_context.link_context) orelse return;
            try self.activateLink(href);
            return;
        }
        if (std.mem.eql(u8, command_id, webview_context.copy_link_command_id)) {
            const href = data.string(webview_context.link_context) orelse return;
            if (self.clipboard) |clipboard| try clipboard.writeText(href);
            return;
        }
    }

    fn ancestorHref(node: ?*ui.Node) ?[]const u8 {
        var current = node;
        while (current) |candidate| : (current = candidate.parent) {
            if (candidate.isTag(.a)) {
                if (candidate.getAttribute("href")) |href| {
                    if (href.len > 0) return href;
                }
            }
        }
        return null;
    }

    fn linkAt(self: *const ExtensionEditor, event: *const ui.MouseEvent, local: *const ui.MouseEvent) ?[]const u8 {
        if (ancestorHref(event.target)) |href| return href;
        if (local.y < self.content_top) return null;
        const row_offset = local.y - self.content_top;
        if (self.additionalWidth() > 0 and local.x > self.bodyWidth()) {
            const document_layout = if (self.additional_layout) |*layout_value| layout_value else return null;
            return document_layout.linkAt(self.additional_scroll + row_offset, local.x -| (self.bodyWidth() + 2));
        }
        const feature_width = self.featureListWidth();
        if (feature_width > 0 and local.x < feature_width) return null;
        const document_layout = if (self.content_layout) |*layout_value| layout_value else return null;
        const document_x = if (feature_width > 0) feature_width + 1 else 0;
        return document_layout.linkAt(self.scroll + row_offset, local.x -| (document_x + 1));
    }

    fn activateLink(self: *ExtensionEditor, href: []const u8) !void {
        if (std.mem.startsWith(u8, href, "minecode-extension-id:")) {
            try self.service.open(href["minecode-extension-id:".len..]);
            return;
        }
        if (std.mem.startsWith(u8, href, "minecode-extension-category:")) {
            const category = href["minecode-extension-category:".len..];
            const query = try std.fmt.allocPrint(self.allocator, "@category:\"{s}\"", .{category});
            defer self.allocator.free(query);
            try self.service.openSearch(query);
            return;
        }
        if (std.mem.startsWith(u8, href, "#")) {
            if (self.content_layout) |*document_layout| {
                if (document_layout.anchorElement(href)) |target| {
                    self.scroll = @intFromFloat(@max(0, target.top));
                    self.clampScroll();
                    if (self.body_scroll) |scroll| _ = scroll.scrollTo(self.scroll);
                    self.renderTemplateSafe();
                    self.renderActiveViewSafe();
                    return;
                }
            }
            if (self.additional_layout) |*document_layout| {
                if (document_layout.anchorElement(href)) |target| {
                    const top: usize = @intFromFloat(@max(0, target.top));
                    const max = if (self.additional_mounted != null) self.additional_dom_height -| self.viewport else document_layout.maxScroll(self.viewport, false);
                    self.additional_scroll = @min(top, max);
                    if (self.additional_scroll_view) |scroll| _ = scroll.scrollTo(self.additional_scroll);
                    self.renderTemplateSafe();
                    self.renderActiveViewSafe();
                    return;
                }
            }
            return;
        }
        if (isExternalHttpOrMailtoLink(href)) {
            if (self.opener) |opener| opener.requestOpen(href) catch {};
        }
    }

    fn handleDocumentMouse(self: *ExtensionEditor, event: *const ui.MouseEvent) !bool {
        if (event.kind == .down and event.button == .left) {
            const area: @TypeOf(self.selection_area) = if (self.additionalWidth() > 0 and event.x > self.bodyWidth()) .additional else .body;
            if (!event.mods.shift or area != self.selection_area) self.selection.clear();
            self.selection_area = area;
        }
        const kind = kind: {
            if (self.selectionDocument()) |document_layout| {
                switch (try self.selection.handleMouse(document_layout.rowSource(), self.allocator, self.selectionViewport(), event)) {
                    .ignored => {},
                    .changed => {
                        self.focus_area = if (self.selection_area == .additional) .additional else .body;
                        return true;
                    },
                    .click => {
                        if (event.y < self.content_top) return true;
                        const viewport = self.selectionViewport();
                        const additional = self.selection_area == .additional;
                        const source = if (additional) &self.additional_content else &self.content;
                        if (event.detail <= 1 and !event.mods.shift and event.x >= viewport.left and source.* != null) {
                            const options = if (additional) document.BuildOptions{ .indent_prefixes = false } else self.buildOptions();
                            if (try document_layout.toggleDisclosure(&source.*.?, options, viewport.first_row + event.y - viewport.top, event.x - viewport.left)) {
                                self.selection.clear();
                                self.clampScroll();
                                return true;
                            }
                        }
                        break :kind .down;
                    },
                }
            }
            break :kind event.kind;
        };
        switch (kind) {
            .wheel => {
                const scroll = if (self.additionalWidth() > 0 and event.x > self.bodyWidth()) &self.additional_scroll else &self.scroll;
                if (event.delta_y < 0) scroll.* -|= @abs(event.delta_y) else scroll.* +|= @intCast(event.delta_y);
            },
            .down => {
                if (event.button != .left) return false;
                if (event.y >= self.content_top and event.x >= 1) {
                    if (self.additionalWidth() > 0 and event.x > self.bodyWidth()) {
                        self.focus_area = .additional;
                        if (self.additional_layout) |*document_layout| {
                            if (document_layout.linkAt(self.additional_scroll + event.y - self.content_top, event.x -| (self.bodyWidth() + 2))) |href| {
                                if (std.mem.startsWith(u8, href, "minecode-extension-category:")) {
                                    const category = href["minecode-extension-category:".len..];
                                    const query = try std.fmt.allocPrint(self.allocator, "@category:\"{s}\"", .{category});
                                    defer self.allocator.free(query);
                                    try self.service.openSearch(query);
                                } else if (isExternalHttpOrMailtoLink(href)) {
                                    if (self.opener) |opener| opener.requestOpen(href) catch {};
                                }
                            }
                        }
                        return true;
                    }
                    const feature_width = self.featureListWidth();
                    if (feature_width > 0 and event.x < feature_width) return true;
                    self.focus_area = .body;
                    const document_x = if (feature_width > 0) feature_width + 1 else 0;
                    if (self.content_layout) |*document_layout| {
                        if (document_layout.linkAt(self.scroll + event.y - self.content_top, event.x -| (document_x + 1))) |href| {
                            if (std.mem.startsWith(u8, href, "minecode-extension-id:")) {
                                const identifier = href["minecode-extension-id:".len..];
                                try self.service.open(identifier);
                            } else if (std.mem.startsWith(u8, href, "#")) {
                                if (document_layout.anchorElement(href)) |target| self.scroll = @intFromFloat(@max(0, target.top));
                            } else if (isExternalHttpOrMailtoLink(href)) {
                                if (self.opener) |opener| opener.requestOpen(href) catch {};
                            }
                        }
                    }
                }
            },
            else => return false,
        }
        self.clampScroll();
        return true;
    }

    /// The extension-details webview accepts http(s) and mailto links; other
    /// schemes stay inert, matching `renderMarkdown`'s allowed link protocols.
    fn isExternalHttpOrMailtoLink(href: []const u8) bool {
        return std.ascii.startsWithIgnoreCase(href, "https://") or
            std.ascii.startsWithIgnoreCase(href, "http://") or
            std.ascii.startsWithIgnoreCase(href, "mailto:");
    }

    fn onKeyDown(context: ?*anyopaque, event: *ui.KeyEvent) void {
        if (event.default_prevented) return;
        const self: *ExtensionEditor = @ptrCast(@alignCast(context.?));
        if (self.handleKey(event) catch false) {
            event.preventDefault();
            event.stopPropagation();
        }
    }

    pub fn createEditor(self: *ExtensionEditor, parent: *ui.Node) !void {
        if (self.body) |body| {
            // Tab.mount can run between mousedown and mouseup. Upstream
            // creates the pane once and rebuilds the navbar on input changes.
            // Reattaching must keep the pressed button alive for the click.
            if (body.parent != parent) _ = try parent.appendChild(body);
            return;
        }
        const doc = parent.ownerDocument();
        _ = try doc.registerSheet(css.sheet);
        const root = try doc.createElement(.div);
        try root.setAttribute("role", "document");
        try root.addEventListener(.{
            .context = self,
            .key_down = onKeyDown,
            .mouse_down = onMouse,
            .mouse_move = onMouse,
            .mouse_up = onMouse,
            .click = onMouse,
            .wheel = onMouse,
        });
        try root.setStyle(.{ .position = .absolute, .overflow = .hidden });
        _ = try parent.appendChild(root);
        self.body = root.retain();
        errdefer {
            root.remove();
            root.release();
            self.body = null;
        }

        const header = try doc.createElement(.div);
        try header.addClass(css.Class.header);
        _ = try root.appendChild(header);
        const icon_container = try doc.createElement(.div);
        try icon_container.addClass(css.Class.icon_container);
        _ = try header.appendChild(icon_container);
        const icon_widget = try widgets.ExtensionIconWidget.init(icon_container);
        const icon = try RetainedText.create(doc, icon_container);
        const details = try doc.createElement(.div);
        try details.addClass(css.Class.details);
        _ = try header.appendChild(details);
        const title = try doc.createElement(.div);
        try title.addClass(css.Class.title);
        _ = try details.appendChild(title);
        const name = try RetainedText.create(doc, title);
        try name.line.addClass(css.Class.name);
        try ui.text_selection.markRow(name.line);
        const version = try RetainedText.create(doc, title);
        try ui.text_selection.markRow(version.line);
        const subtitle = try Subtitle.create(doc, details);
        const description = try RetainedText.create(doc, details);
        const actions_status = try doc.createElement(.div);
        try actions_status.addClass(css.Class.actions_status_container);
        _ = try details.appendChild(actions_status);
        const action_bar = try doc.createElement(.div);
        try setStyleIfChanged(action_bar, .{
            .position = .absolute,
            .left = cellsDim(0),
            .top = cellsDim(0),
            .width = .{ .percent = 100 },
            .height = cellsDim(1),
            .overflow = .hidden,
            .user_select = .none,
        });
        _ = try actions_status.appendChild(action_bar);
        const action_list = try doc.createElement(.ul);
        try action_list.setAttribute("role", "toolbar");
        try setStyleIfChanged(action_list, .{
            .display = .flex,
            .flex_direction = .row,
            .align_items = .center,
            .gap = .{ .column = 1 },
            .margin = .all(0),
            .padding = .all(0),
            .width = .{ .percent = 100 },
            .height = cellsDim(1),
            .white_space = .nowrap,
            .overflow = .hidden,
        });
        _ = try action_bar.appendChild(action_list);
        const status_text = try RetainedText.create(doc, actions_status);

        const body_node = try doc.createElement(.div);
        _ = try root.appendChild(body_node);
        const navbar_element = try doc.createElement(.div);
        try navbar_element.addClass(css.Class.navbar);
        _ = try body_node.appendChild(navbar_element);
        const rule = try doc.createElement(.div);
        try rule.addClass(css.Class.rule);
        _ = try navbar_element.appendChild(rule);
        const content = try doc.createElement(.div);
        _ = try body_node.appendChild(content);

        self.template = .{
            .root = root,
            .header = header,
            .icon_container = icon_container,
            .icon_widget = icon_widget,
            .icon = icon,
            .details = details,
            .title = title,
            .name = name,
            .version = version,
            .subtitle = subtitle,
            .description = description,
            .actions_status_container = actions_status,
            .extension_action_bar = action_bar,
            .action_list = action_list,
            .status_text = status_text,
            .body = body_node,
            .navbar = NavBar.init(self.allocator, self, navbar_element, rule),
            .content = content,
        };
        try self.render(false);
    }

    fn render(self: *ExtensionEditor, preserve_focus: bool) !void {
        const template = if (self.template) |*value| value else return;
        template.extension = self.extension;
        template.manifest = self.manifest;
        try self.renderHeader();
        try self.renderNavbar(preserve_focus);
    }

    fn renderNavbar(self: *ExtensionEditor, preserve_focus: bool) !void {
        const template = if (self.template) |*value| value else return;
        template.navbar.listener = null;
        template.content.clearChildren();
        self.clearContent();
        self.clearAdditionalDetails();
        self.feature_rows.clearRetainingCapacity();
        template.details_container = null;
        template.content_container = null;
        template.additional_details_container = null;
        template.feature_layer = null;
        template.feature_divider = null;
        template.document_layer = null;
        template.additional_layer = null;
        if (!std.mem.eql(u8, self.current_identifier, self.input.identifier)) {
            self.current_identifier = self.input.identifier;
            self.scroll = 0;
            self.additional_scroll = 0;
        }
        template.navbar.clear();
        try template.navbar.push(.readme, "Details", "Extension details, rendered from the extension's 'README.md' file");
        if (self.manifest != .null) {
            try template.navbar.push(.features, "Features", "Lists features contributed by this extension");
        }
        if (self.changelog != null) {
            try template.navbar.push(.changelog, "Changelog", "Extension update history, rendered from the extension's 'CHANGELOG.md' file");
        }
        if (hasItems(features.property(self.manifest, "extensionDependencies"))) {
            try template.navbar.push(.dependencies, "Dependencies", "Lists extensions this extension depends on");
        }
        if (hasItems(features.property(self.manifest, "extensionPack")) and !self.shallRenderAsExtensionPack(self.manifest)) {
            try template.navbar.push(.extensionPack, "Extension Pack", "Lists extensions those will be installed together with this extension");
        }
        if (self.active_tab != .readme) {
            if (!template.navbar.@"switch"(self.active_tab)) self.active_tab = .readme;
        }
        const current = template.navbar.current_id orelse .readme;
        self.active_tab = current;
        try self.renderHeader();
        try self.onNavbarChange(current, !preserve_focus);
        template.navbar.listener = .{ .context = self, .notify = onNavbarChangeCallback };
    }

    fn renderHeader(self: *ExtensionEditor) !void {
        const template = if (self.template) |*value| value else return;
        var scratch = std.heap.ArenaAllocator.init(self.allocator);
        defer scratch.deinit();
        const allocator = scratch.allocator();
        const colors = list.colors(self.palette);
        const bg = if (self.palette) |p| p.colorOr("editor.background", colors.background) else colors.background;
        const fg = if (self.palette) |p| p.colorOr("editor.foreground", colors.foreground) else colors.foreground;
        const width = self.width;
        const height = self.height;
        const visible = width > 0 and height > 0;
        try setStyleIfChanged(template.root, .{
            .position = .absolute,
            .width = cellsDim(width),
            .height = cellsDim(height),
            .background = bg,
            .overflow = .hidden,
        });
        const inset: usize = if (width >= 40) 2 else 0;
        const top: usize = if (height >= 24) 1 else 0;
        const image = try template.icon_widget.render(self.icon_images, if (self.extension) |extension| extension.icon_url else null, width / 4);
        const fallback = self.iconText(icon_presentation.codicon(codicons.Codicon.extensions, "X"));
        const icon_width = if (image) |size| size.width else template.root.ownerDocument().measureText(fallback);
        const show_icon = visible and self.extension != null and width > icon_width + 2;
        const details_left = if (show_icon) icon_width + 2 else 0;
        const details_width = width -| (inset * 2 + details_left);
        if (show_icon) {
            try setStyleIfChanged(template.icon_container, .{
                .left = cellsDim(inset),
                .top = cellsDim(top),
                .width = cellsDim(icon_width),
                .height = cellsDim(if (image) |size| size.height else 1),
            });
        } else try hideNode(template.icon_container);
        try template.icon.set(allocator, 0, 0, if (show_icon and image == null) icon_width else 0, fallback, .{ .color = colors.icon_foreground });

        const normal = TextStyle{ .color = fg, .user_select = .text };
        const dim = TextStyle{ .color = colors.dim, .user_select = .text };
        const name = if (self.extension) |extension| extension.display_name else self.input.base.getName();
        try setTextIfChanged(template.name.text, try singleLineText(allocator, name));
        try setStyleIfChanged(template.title, .{ .width = cellsDim(details_width), .color = fg });
        var subtitle_rows: usize = 1;
        if (self.extension) |extension| {
            const version = try std.fmt.allocPrint(allocator, "v{s}{s}", .{ extension.version, if (extension.is_pre_release) "  pre-release" else "" });
            try setTextIfChanged(template.version.text, try singleLineText(allocator, version));
            try setStyleIfChanged(template.version.line, .{ .color = colors.dim, .white_space = .pre });
            subtitle_rows = try template.subtitle.render(self, allocator, extension, details_width, fg, colors.dim);
            try template.description.set(allocator, 0, 1 + subtitle_rows, details_width, extension.description, normal);
        } else {
            try setTextIfChanged(template.version.text, "");
            try hideNode(template.subtitle.element);
            try hideNode(template.description.line);
        }
        const actions_top = 2 + subtitle_rows;
        const header_height = actions_top + 2;
        try setStyleIfChanged(template.header, .{
            .left = cellsDim(0),
            .top = cellsDim(0),
            .width = cellsDim(width),
            .height = cellsDim(top + header_height),
        });
        try setStyleIfChanged(template.details, .{
            .left = cellsDim(inset + details_left),
            .top = cellsDim(top),
            .width = cellsDim(details_width),
            .height = cellsDim(header_height),
        });
        const status = if (self.service.management_error != null) "Extension management operation failed." else if (self.service.runtimeState(self.input.identifier)) |action| switch (action) {
            .RestartExtensions => "Restart Extensions to apply the change.",
        } else self.status;
        try setStyleIfChanged(template.actions_status_container, .{
            .left = cellsDim(0),
            .top = cellsDim(actions_top),
            .width = cellsDim(details_width),
            .height = cellsDim(2),
        });
        try template.status_text.set(allocator, 0, 1, details_width, status, dim);
        try self.renderActions(colors);
        try setStyleIfChanged(template.body, .{
            .position = .absolute,
            .left = cellsDim(0),
            .top = cellsDim(0),
            .width = cellsDim(width),
            .height = cellsDim(height),
            .overflow = .hidden,
            .pointer_events = .none,
        });
        const navbar_top = top + header_height;
        try setStyleIfChanged(template.navbar.element, .{ .left = cellsDim(0), .top = cellsDim(navbar_top), .width = cellsDim(width) });
        try template.navbar.render(width, inset);
        // renderNavbar also updates this geometry between clearing and
        // reopening a tab. Clamp scroll only with the document mounted.
        self.content_top = navbar_top + 2;
        self.viewport = height -| self.content_top;
        if (visible and self.viewport > 0) {
            try setStyleIfChanged(template.content, .{
                .position = .absolute,
                .left = cellsDim(0),
                .top = cellsDim(self.content_top),
                .width = cellsDim(width),
                .height = cellsDim(self.viewport),
                .overflow = .hidden,
                .pointer_events = .auto,
            });
        } else try hideNode(template.content);
    }

    fn renderActions(self: *ExtensionEditor, colors: list.Colors) !void {
        const template = if (self.template) |*value| value else return;
        const list_node = template.action_list;
        const focus_background = if (self.palette) |palette|
            palette.colorOr("focusBorder", .{ .r = 0, .g = 127, .b = 212 })
        else
            ui.Color{ .r = 0, .g = 127, .b = 212 };
        var available: [6]Action = undefined;
        const current = self.actions(&available);
        var present: [action_slot_count]bool = @splat(false);
        for (current, 0..) |action, visible_index| {
            const index = @backingInt(action);
            present[index] = true;
            const doc = list_node.ownerDocument();
            if (self.action_entries[index].button == null) {
                const item = try doc.createElement(.li);
                try item.setAttribute("role", "presentation");
                const button = try doc.createElement(.button);
                try button.setAttribute("type", "button");
                const text = try doc.createText(action.label());
                _ = try button.appendChild(text);
                try button.addEventListener(.{ .context = &self.action_bindings[index], .click = onActionClick });
                _ = try item.appendChild(button);
                _ = try list_node.appendChild(item);
                self.action_entries[index] = .{ .item = item, .button = button, .text = text };
            }
            const entry = &self.action_entries[index];
            const item = entry.item.?;
            const button = entry.button.?;
            const text = entry.text.?;
            const action_text = if (action == .manage)
                self.iconText(icon_presentation.codicon(codicons.Codicon.gear, "⚙"))
            else
                action.label();
            if (button.getAttribute("aria-label") == null or !std.mem.eql(u8, button.getAttribute("aria-label").?, action_text))
                try button.setAttribute("aria-label", action_text);
            try setTextIfChanged(text, action_text);
            const focused = self.focus_area == .actions and self.focused_action == visible_index;
            try setStyleIfChanged(button, .{
                .display = .flex,
                .align_items = .center,
                .height = cellsDim(1),
                .padding = .{ .left = 1, .right = 1 },
                .white_space = .pre,
                .overflow = .hidden,
                .user_select = .none,
                .pointer = .pointer,
                .color = colors.selection_foreground,
                .background = if (focused) focus_background else colors.active_selection,
            });
            try setStyleIfChanged(item, .{
                .display = .block,
                .flex_shrink = 0,
                .overflow = .hidden,
            });
            self.action_bindings[index].action = action;
            self.action_bindings[index].index = visible_index;
        }
        for (&self.action_entries, 0..) |*entry, index| {
            if (present[index]) continue;
            if (entry.item) |item| try hideNode(item);
        }
        var same_order = self.action_order_len == current.len;
        if (same_order) {
            for (current, 0..) |action, index| {
                if (self.action_order[index] != action) {
                    same_order = false;
                    break;
                }
            }
        }
        if (!same_order) {
            for (current) |action| {
                const item = self.action_entries[@backingInt(action)].item.?;
                _ = try list_node.appendChild(item);
            }
            for (current, 0..) |action, index| self.action_order[index] = action;
            self.action_order_len = current.len;
        }
    }
    fn renderActiveViewSafe(self: *ExtensionEditor) void {
        self.renderActiveView() catch |err| {
            std.log.warn("Extension editor content update failed: {s}", .{@errorName(err)});
        };
        self.requestPresentation();
    }

    fn renderTemplateSafe(self: *ExtensionEditor) void {
        self.renderHeader() catch |err| {
            std.log.warn("Extension editor template update failed: {s}", .{@errorName(err)});
        };
    }

    fn requestPresentation(self: *ExtensionEditor) void {
        const body = self.body orelse return;
        if (body.ownerDocument().defaultView()) |window| window.requestPresentation();
    }

    pub fn layout(self: *ExtensionEditor, w: usize, h: usize) !void {
        if (w == 0 or h == 0) return;
        // Layout can run again at the same size (for example when focus moves
        // into the editor). Keep the retained DOM mounted so an in-flight
        // pointer target stays in the tree.
        if (self.width == w and self.height == h) return;
        const width_changed = self.width != w;
        self.width = w;
        self.height = h;
        if (width_changed) {
            self.selection.clear();
            if (self.content_layout) |*layout_value| layout_value.deinit();
            self.content_layout = null;
            if (self.content) |*content| self.content_layout = try document.build(self.allocator, content, self.documentWidth() -| 2, self.buildOptions());
            if (self.additional_layout) |*layout_value| layout_value.deinit();
            self.additional_layout = null;
            if (self.additionalWidth() > 0) if (self.additional_content) |*content| {
                self.additional_layout = try document.build(self.allocator, content, self.additionalWidth() -| 2, .{ .indent_prefixes = false });
            };
            if (self.additionalWidth() == 0 and self.focus_area == .additional) self.focus_area = .body;
        }
        try self.renderHeader();
        self.clampScroll();
        try self.renderActiveView();
    }

    fn renderActiveView(self: *ExtensionEditor) !void {
        const template = if (self.template) |*value| value else return;
        if (self.width == 0 or self.viewport == 0) return;
        const colors = list.colors(self.palette);
        const bg = if (self.palette) |p| p.colorOr("editor.background", colors.background) else colors.background;
        const fg = if (self.palette) |p| p.colorOr("editor.foreground", colors.foreground) else colors.foreground;
        const viewport = self.viewport;
        const details = template.details_container orelse return;
        try setStyleIfChanged(details, .{
            .position = .absolute,
            .left = cellsDim(0),
            .top = cellsDim(0),
            .width = cellsDim(self.width),
            .height = cellsDim(viewport),
            .overflow = .hidden,
        });
        const content_container = template.content_container orelse return;
        try setStyleIfChanged(content_container, .{
            .position = .absolute,
            .left = cellsDim(0),
            .top = cellsDim(0),
            .width = cellsDim(self.bodyWidth()),
            .height = cellsDim(viewport),
            .overflow = .hidden,
        });
        const additional_container = template.additional_details_container orelse return;
        const additional_width = self.additionalWidth();
        if (additional_width > 0 and self.additional_layout != null and viewport > 0) {
            try setStyleIfChanged(additional_container, .{
                .position = .absolute,
                .left = cellsDim(self.bodyWidth()),
                .top = cellsDim(0),
                .width = cellsDim(additional_width + 1),
                .height = cellsDim(viewport),
                .overflow = .hidden,
            });
        } else try hideNode(additional_container);
        const doc = content_container.ownerDocument();
        const feature_width = self.featureListWidth();
        if (template.feature_layer) |layer| {
            if (feature_width > 0 and viewport > 0) {
                try setStyleIfChanged(layer, .{
                    .position = .absolute,
                    .left = cellsDim(0),
                    .top = cellsDim(0),
                    .width = cellsDim(feature_width + 1),
                    .height = cellsDim(viewport),
                    .overflow = .hidden,
                });
                if (template.feature_divider) |divider| {
                    try setStyleIfChanged(divider, .{
                        .position = .absolute,
                        .left = cellsDim(feature_width),
                        .top = cellsDim(0),
                        .width = cellsDim(1),
                        .height = cellsDim(viewport),
                        .overflow = .hidden,
                    });
                    divider.clearChildren();
                    for (0..viewport) |row| try appendGlyph(doc, divider, 0, row, '│', .{ .color = colors.dim });
                }
                try self.renderFeatureRows(colors, fg, bg, feature_width);
            } else try hideNode(layer);
        }
        try self.renderBody();
        try self.renderAdditionalBody(colors, fg);
        self.requestPresentation();
    }

    fn configureDocumentScroll(
        self: *ExtensionEditor,
        view_slot: *?*ui.ScrollView,
        root_slot: *?*ui.Node,
        doc: *ui.Document,
        parent: *ui.Node,
        left: usize,
        width: usize,
        viewport: usize,
        content_rows: usize,
        initial_scroll: usize,
        colors: list.Colors,
        on_scroll: ui.ScrollCallback,
    ) !*ui.ScrollView {
        const theme_colors = @import("../../../browser/themeColors.zig");
        const style = theme_colors.scrollbarStyle(self.palette);
        const options: ui.ScrollViewOptions = .{
            .left = @floatFromInt(left),
            .top = 0,
            .width = width,
            .height = viewport,
            .content_height = content_rows,
            .initial_scroll = initial_scroll,
            .scrollbar = true,
            .vertical_visibility = .visible,
            .track_color = style.track,
            .thumb_color = style.thumb,
            .thumb_hover_color = style.hover,
            .thumb_active_color = style.active,
            .background = colors.background,
            .handle_mouse_wheel = true,
            .always_consume_mouse_wheel = true,
            .wheel_scroll_scale = 1,
            .on_scroll = on_scroll,
        };
        if (view_slot.*) |view| {
            if (view.doc == doc) {
                if (root_slot.*) |root| {
                    if (root.parent != parent) _ = try parent.appendChild(root);
                }
                view.contentNode().clearChildren();
                try view.reconfigure(options);
                return view;
            }
            self.allocator.destroy(view);
            if (root_slot.*) |root| root.release();
            view_slot.* = null;
            root_slot.* = null;
        }
        const view = try self.allocator.create(ui.ScrollView);
        errdefer self.allocator.destroy(view);
        try view.init(doc, parent, options);
        view_slot.* = view;
        root_slot.* = view.root.retain();
        return view;
    }

    fn onBodyScroll(context: ?*anyopaque, _: usize, top: usize) void {
        const self: *ExtensionEditor = @ptrCast(@alignCast(context orelse return));
        const max = if (self.body_mounted != null)
            self.body_dom_height -| self.viewport
        else if (self.content_layout) |*layout_value|
            layout_value.maxScroll(self.viewport, false)
        else
            0;
        const next = @min(top, max);
        if (next == self.scroll) return;
        self.copy_feedback.copied = null;
        self.scroll = next;
        if (self.body_mounted != null) {
            if (self.body_scroll) |view| _ = view.scrollTo(next);
            self.uploadVisibleBodyImages();
        } else {
            self.renderBody() catch {};
        }
        self.requestPresentation();
    }

    fn onAdditionalScroll(context: ?*anyopaque, _: usize, top: usize) void {
        const self: *ExtensionEditor = @ptrCast(@alignCast(context orelse return));
        const max = if (self.additional_mounted != null)
            self.additional_dom_height -| self.viewport
        else if (self.additional_layout) |*layout_value|
            layout_value.maxScroll(self.viewport, false)
        else
            0;
        const next = @min(top, max);
        if (next == self.additional_scroll) return;
        self.additional_scroll = next;
        if (self.additional_mounted != null) {
            if (self.additional_scroll_view) |view| _ = view.scrollTo(next);
        } else {
            const colors = list.colors(self.palette);
            const fg = if (self.palette) |palette| palette.colorOr("editor.foreground", colors.foreground) else colors.foreground;
            self.renderAdditionalBody(colors, fg) catch {};
        }
        self.requestPresentation();
    }

    fn renderBody(self: *ExtensionEditor) !void {
        const template = if (self.template) |*value| value else return;
        const layer = template.document_layer orelse return;
        const doc = layer.ownerDocument();
        if (self.image_runtime == null) {
            if (doc.imageRuntime()) |runtime| {
                self.image_runtime = runtime;
                self.images.setRuntime(runtime);
            }
        }
        if (self.viewport == 0) {
            layer.clearChildren();
            return;
        }
        const content_value = if (self.content) |*value| value else return;
        const feature_width = self.featureListWidth();
        const document_x = if (feature_width > 0) feature_width + 1 else 0;
        const document_width = self.documentWidth();
        if (document_width == 0) return;
        _ = try doc.registerSheet(markdown_css.sheet);
        const colors = list.colors(self.palette);
        const fg = if (self.palette) |p| p.colorOr("editor.foreground", colors.foreground) else colors.foreground;
        try setStyleIfChanged(layer, .{
            .position = .absolute,
            .left = cellsDim(document_x),
            .top = cellsDim(0),
            .width = cellsDim(document_width),
            .height = cellsDim(self.viewport),
            .overflow = .hidden,
        });
        const estimated_height = @max(self.body_dom_height, self.viewport + 1);
        const scroll = try self.configureDocumentScroll(
            &self.body_scroll,
            &self.body_scroll_root,
            doc,
            layer,
            0,
            document_width,
            self.viewport,
            estimated_height,
            self.scroll,
            colors,
            .{ .context = self, .callback = onBodyScroll },
        );
        const content = scroll.contentNode();
        self.body_images.clearRetainingCapacity();
        if (self.body_mounted) |*m| m.deinit();
        self.body_mounted = null;

        const body_wrap = try doc.createElement(.div);
        try body_wrap.setStyle(.{
            .padding = .{ .left = 1 },
            .color = fg,
            .pointer = .text,
            .user_select = .text,
        });
        _ = try content.appendChild(body_wrap);

        const copy_button: ?markdown_dom.CodeCopyOptions = if (self.clipboard != null) .{
            .action = .{ .context = self, .callback = copyCodeBlock },
            .hover_background = if (self.palette) |palette| palette.colorOptional("toolbar.hoverBackground") else null,
            .feedback = &self.copy_feedback,
        } else null;
        self.body_mounted = try markdown_dom.renderContent(self.allocator, doc, body_wrap, content_value, .{
            .foreground = fg,
            .divider = colors.dim,
            .code_background = self.codeBackground(),
            .checkbox_theme = theme.checkboxTheme(self.palette),
            .copy_button = copy_button,
            .image_resolver = .{ .context = self, .attach = attachExtensionImage },
            .toggle_handler = .{ .context = self, .toggled = onBodyDisclosureToggled },
            .mount_closed_details = true,
        });

        if (doc.defaultView()) |win| {
            try win.ensureLayout();
            self.body_dom_height = body_wrap.boundingRect().h.snap();
            scroll.setContentSize(scroll.viewportWidth(), self.body_dom_height);
            try win.ensureLayout();
            self.body_dom_height = body_wrap.boundingRect().h.snap();
            scroll.setContentSize(scroll.viewportWidth(), self.body_dom_height);
            const max = self.body_dom_height -| self.viewport;
            if (self.scroll > max) self.scroll = max;
            _ = scroll.scrollTo(self.scroll);
            self.uploadVisibleBodyImages();
            self.applyMountedSelectionAndFlash(&self.body_mounted.?, body_wrap, self.selection_area == .body, colors.active_selection);
        }
    }

    fn renderAdditionalBody(self: *ExtensionEditor, colors: list.Colors, foreground: ui.Color) !void {
        const template = if (self.template) |*value| value else return;
        const layer = template.additional_layer orelse return;
        const additional_width = self.additionalWidth();
        if (additional_width == 0 or self.additional_content == null or self.viewport == 0) {
            try hideNode(layer);
            return;
        }
        const doc = layer.ownerDocument();
        _ = try doc.registerSheet(markdown_css.sheet);
        try setStyleIfChanged(layer, .{
            .position = .absolute,
            .left = cellsDim(0),
            .top = cellsDim(0),
            .width = cellsDim(additional_width + 1),
            .height = cellsDim(self.viewport),
            .overflow = .hidden,
        });
        const content_value = &self.additional_content.?;
        const estimated_height = @max(self.additional_dom_height, self.viewport + 1);
        const scroll = try self.configureDocumentScroll(
            &self.additional_scroll_view,
            &self.additional_scroll_view_root,
            doc,
            layer,
            1,
            additional_width,
            self.viewport,
            estimated_height,
            self.additional_scroll,
            colors,
            .{ .context = self, .callback = onAdditionalScroll },
        );
        const scroll_root = self.additional_scroll_view_root;
        var child = layer.firstChild();
        while (child) |node| {
            child = node.next;
            if (node != scroll_root) node.remove();
        }
        for (0..self.viewport) |row| try appendGlyph(doc, layer, 0, row, '│', .{ .color = colors.dim });
        const content = scroll.contentNode();
        if (self.additional_mounted) |*m| m.deinit();
        self.additional_mounted = null;

        const body_wrap = try doc.createElement(.div);
        try body_wrap.setStyle(.{
            .padding = .{ .left = 1, .right = 1 },
            .color = foreground,
            .pointer = .text,
            .user_select = .text,
        });
        _ = try content.appendChild(body_wrap);

        self.additional_mounted = try markdown_dom.renderContent(self.allocator, doc, body_wrap, content_value, .{
            .foreground = foreground,
            .divider = colors.dim,
            .code_background = self.codeBackground(),
            .checkbox_theme = theme.checkboxTheme(self.palette),
            .mount_closed_details = true,
        });

        if (doc.defaultView()) |win| {
            try win.ensureLayout();
            self.additional_dom_height = body_wrap.boundingRect().h.snap();
            scroll.setContentSize(scroll.viewportWidth(), self.additional_dom_height);
            try win.ensureLayout();
            self.additional_dom_height = body_wrap.boundingRect().h.snap();
            scroll.setContentSize(scroll.viewportWidth(), self.additional_dom_height);
            const max = self.additional_dom_height -| self.viewport;
            if (self.additional_scroll > max) self.additional_scroll = max;
            _ = scroll.scrollTo(self.additional_scroll);
            self.applyMountedSelectionAndFlash(&self.additional_mounted.?, body_wrap, self.selection_area == .additional, colors.active_selection);
        }
    }

    fn refreshMountedSelectionAndFlash(self: *ExtensionEditor) void {
        const colors = list.colors(self.palette);
        if (self.body_mounted) |*m| {
            if (m.root.parent) |wrap| {
                self.applyMountedSelectionAndFlash(m, wrap, self.selection_area == .body, colors.active_selection);
            }
        }
        if (self.additional_mounted) |*m| {
            if (m.root.parent) |wrap| {
                self.applyMountedSelectionAndFlash(m, wrap, self.selection_area == .additional, colors.active_selection);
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

    fn applyMountedSelectionAndFlash(
        self: *ExtensionEditor,
        mounted: *const markdown_dom.MountedDocument,
        body_wrap: *ui.Node,
        active_area: bool,
        selection_color: ui.Color,
    ) void {
        for (mounted.code_blocks.items) |cb| setCodeFlash(cb.code, null);
        for (mounted.blocks.items) |blk| {
            if (blk.content_node.isTag(.code)) {
                var ln = blk.content_node.firstChild();
                while (ln) |line_node| : (ln = line_node.nextSibling()) line_node.setTextSelection(null);
            } else {
                blk.content_node.setTextSelection(null);
            }
        }
        if (!active_area) return;
        if (self.selection.flash.effect.active()) {
            if (self.flashed_code_block) |idx| {
                if (idx < mounted.code_blocks.items.len) {
                    const fb = if (self.selection.feedback) |f| f.colors else ui.SelectionFlash.Colors{};
                    setCodeFlash(mounted.code_blocks.items[idx].code, .{
                        .range = .{ .start = 0, .end = std.math.maxInt(usize) },
                        .background = fb.background,
                        .foreground = fb.foreground,
                    });
                }
            }
        } else {
            self.flashed_code_block = null;
        }
        if (!self.selection.selection.nonempty()) return;
        const wrap_top = body_wrap.boundingRect().floatY();
        for (mounted.blocks.items) |blk| {
            if (blk.content_node.isTag(.code)) {
                var ln = blk.content_node.firstChild();
                while (ln) |line_node| : (ln = line_node.nextSibling()) {
                    const row_y: usize = @intFromFloat(@max(0, @round(line_node.boundingRect().floatY() - wrap_top)));
                    if (self.selection.selection.rowRange(row_y)) |range| {
                        line_node.setTextSelection(.{
                            .range = range,
                            .background = selection_color,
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
                        .background = selection_color,
                    });
                    break;
                }
            }
        }
    }

    fn onBodyDisclosureToggled(context: ?*anyopaque, _: *markdown.Details, _: bool) void {
        const self: *ExtensionEditor = @ptrCast(@alignCast(context orelse return));
        const mounted = if (self.body_mounted) |*m| m else return;
        const wrap = mounted.root.parent orelse return;
        const win = wrap.ownerDocument().defaultView() orelse return;
        win.ensureLayout() catch return;
        self.body_dom_height = wrap.boundingRect().h.snap();
        if (self.body_scroll) |scroll| {
            scroll.setContentSize(scroll.viewportWidth(), self.body_dom_height);
            const max = self.body_dom_height -| self.viewport;
            if (self.scroll > max) self.scroll = max;
            _ = scroll.scrollTo(self.scroll);
        }
        self.requestPresentation();
    }

    fn attachExtensionImage(context: *anyopaque, node: *ui.Node, img: markdown.Image) !void {
        const self: *ExtensionEditor = @ptrCast(@alignCast(context));
        const url = std.mem.trim(u8, img.url, " \t\r\n");
        if (!displayableImageSource(url)) return;
        const runtime = self.image_runtime orelse return;
        if (!runtime.enabled()) return;
        if (self.images.entryForSrc(url)) |entry| {
            const avail = @max(self.documentWidth() -| 2, 1);
            const cells = img.size.fit(entry.width_px, entry.height_px, runtime.cellSize(), avail);
            try node.setStyle(.{
                .display = .inline_block,
                .width = .{ .cells = @floatFromInt(cells.width) },
                .height = .{ .cells = @floatFromInt(cells.height) },
                .max_width = .{ .percent = 100 },
            });
            try self.body_images.append(self.allocator, .{
                .node = node,
                .url = url,
                .cols = cells.width,
                .rows = cells.height,
            });
        }
    }

    fn uploadVisibleBodyImages(self: *ExtensionEditor) void {
        if (self.body_images.items.len == 0) return;
        const scroll = self.body_scroll orelse return;
        const runtime = self.image_runtime orelse return;
        if (!runtime.enabled()) return;
        if (scroll.root.ownerDocument().defaultView()) |win| {
            win.ensureLayout() catch return;
        }
        const view_rect = scroll.root.boundingRect();
        const view_top = view_rect.floatY();
        const view_bottom = view_top + view_rect.floatH();
        for (self.body_images.items) |item| {
            if (item.node.imageContent() != null) continue;
            const rect = item.node.boundingRect();
            const top = rect.floatY();
            const bottom = top + rect.floatH();
            if (bottom <= view_top or top >= view_bottom) continue;
            const entry = self.images.entryForSrc(item.url) orelse continue;
            const id = self.images.ensureUploaded(entry) catch continue;
            if (id == 0) continue;
            self.images.ensurePlaced(entry, item.cols, item.rows) catch continue;
            item.node.setImage(.{ .image_id = id, .width = item.cols, .height = item.rows }) catch continue;
        }
    }

    fn renderFeatureRows(self: *ExtensionEditor, colors: list.Colors, foreground: ui.Color, background: ui.Color, feature_width: usize) !void {
        const template = if (self.template) |*value| value else return;
        const layer = template.feature_layer orelse return;
        const doc = layer.ownerDocument();
        const available = self.feature_tab.available;
        while (self.feature_rows.items.len < available.len) {
            const index = self.feature_rows.items.len;
            const button = try doc.createElement(.button);
            try button.setAttribute("type", "button");
            try button.setStyle(.{ .position = .absolute, .display = .none });
            var index_buffer: [32]u8 = undefined;
            const index_text = try std.fmt.bufPrint(&index_buffer, "{d}", .{index});
            try button.setAttribute("data-feature-index", index_text);
            const span = try doc.createElement(.span);
            try span.setStyle(.{
                .position = .absolute,
                .left = cellsDim(1),
                .top = cellsDim(0),
                .width = cellsDim(0),
                .height = cellsDim(1),
                .white_space = .pre,
                .overflow = .hidden,
                .text_overflow = .ellipsis,
                .user_select = .none,
            });
            const text = try doc.createText(available[index].label);
            _ = try span.appendChild(text);
            _ = try button.appendChild(span);
            if (template.feature_divider) |divider| {
                if (divider.parent == layer) _ = layer.insertBefore(button, divider) catch try layer.appendChild(button);
            } else _ = try layer.appendChild(button);
            self.feature_rows.append(self.allocator, .{ .button = button, .span = span, .text = text }) catch |err| {
                button.remove();
                return err;
            };
        }
        for (self.feature_rows.items, 0..) |row, index| {
            if (index >= available.len or index >= self.viewport) {
                try hideNode(row.button);
                continue;
            }
            const selected = index == self.feature_tab.selected;
            const focused = selected and self.focus_area == .feature_list;
            try setStyleIfChanged(row.button, .{
                .position = .absolute,
                .display = .block,
                .left = cellsDim(0),
                .top = cellsDim(index),
                .width = cellsDim(feature_width),
                .height = cellsDim(1),
                .overflow = .hidden,
                .user_select = .none,
                .pointer = .pointer,
                .padding = .all(0),
                .margin = .all(0),
                // Upstream's list keeps the selected row on
                // `list.activeSelectionBackground` while the list owns the
                // focus and falls back to the inactive color otherwise.
                .background = if (selected)
                    (if (focused) colors.active_selection else colors.inactive_selection)
                else
                    background,
            });
            try setStyleIfChanged(row.span, .{
                .position = .absolute,
                .left = cellsDim(1),
                .top = cellsDim(0),
                .width = cellsDim(feature_width -| 1),
                .height = cellsDim(1),
                .white_space = .pre,
                .overflow = .hidden,
                .text_overflow = .ellipsis,
                .user_select = .none,
                .color = if (selected) colors.selection_foreground else foreground,
            });
            try setTextIfChanged(row.text, available[index].label);
        }
    }

    fn onFeatureClick(context: ?*anyopaque, event: *ui.MouseEvent) void {
        const self: *ExtensionEditor = @ptrCast(@alignCast(context.?));
        if (event.button != .left) return;
        const layer = if (self.template) |*template| template.feature_layer else null;
        const feature_layer = layer orelse return;
        var node: ?*ui.Node = event.target;
        while (node) |current| : (node = current.parent) {
            if (current == feature_layer) break;
            const value = current.getAttribute("data-feature-index") orelse continue;
            const index = std.fmt.parseInt(usize, value, 10) catch return;
            event.preventDefault();
            event.stopPropagation();
            self.focus_area = .feature_list;
            self.selectFeature(index) catch {
                self.status = "Unable to show the extension feature.";
            };
            self.renderTemplateSafe();
            self.renderActiveViewSafe();
            return;
        }
    }
};

const TextStyle = struct {
    user_select: ui.UserSelect = .none,
    color: ui.Color,
    background: ?ui.Color = null,
    bold: bool = false,
    italic: bool = false,
    underline: bool = false,
};

const RetainedText = struct {
    line: *ui.Node,
    text: *ui.Node,

    fn create(doc: *ui.Document, parent: *ui.Node) !RetainedText {
        const line = try doc.createElement(.span);
        const text = try doc.createText("");
        _ = try line.appendChild(text);
        _ = try parent.appendChild(line);
        return .{ .line = line, .text = text };
    }

    fn set(self: RetainedText, allocator: std.mem.Allocator, left: usize, top: usize, max_width: usize, value: []const u8, style: TextStyle) !void {
        if (value.len == 0 or max_width == 0) {
            try setStyleIfChanged(self.line, .{ .position = .absolute, .display = .none, .user_select = .none });
            try setTextIfChanged(self.text, "");
            return;
        }
        const sanitized = try singleLineText(allocator, value);
        try setStyleIfChanged(self.line, .{
            .position = .absolute,
            .left = cellsDim(left),
            .top = cellsDim(top),
            .width = cellsDim(max_width),
            .height = cellsDim(1),
            .white_space = .pre,
            .overflow = .hidden,
            .text_overflow = .ellipsis,
            .user_select = style.user_select,
            .pointer = if (style.user_select == .text) .text else null,
            .color = style.color,
            .background = style.background,
            .bold = style.bold,
            .italic = style.italic,
            .underline = style.underline,
        });
        try setTextIfChanged(self.text, sanitized);
        if (style.user_select == .text and !self.line.isSelectableTextRow()) try ui.text_selection.markRow(self.line);
    }
};

const ActionEntry = struct {
    item: ?*ui.Node = null,
    button: ?*ui.Node = null,
    text: ?*ui.Node = null,
};

const ActionBinding = struct {
    editor: *ExtensionEditor,
    action: Action,
    index: usize,
};

const NavAction = struct {
    navbar: *NavBar,
    id: Tab,
    label: []const u8,
    tooltip: []const u8,
    button: *ui.Node,

    fn onClick(context: ?*anyopaque, event: *ui.MouseEvent) void {
        const action: *NavAction = @ptrCast(@alignCast(context.?));
        event.preventDefault();
        event.stopPropagation();
        if (event.button != .left) return;
        action.navbar.editor.focus_area = .navbar;
        _ = action.navbar.@"switch"(action.id);
    }

    fn run(self: *NavAction) void {
        self.navbar.update(self.id, true);
    }
};

/// Port of the `NavBar` class in extensionEditor.ts. Actions are pushed after
/// `clear()` on every navbar render; the first action selects the Readme tab.
const NavBar = struct {
    allocator: std.mem.Allocator,
    editor: *ExtensionEditor,
    element: *ui.Node,
    rule: *ui.Node,
    actions: std.ArrayList(*NavAction) = .empty,
    current_id: ?Tab = null,
    listener: ?TabChangeListener = null,

    const TabChangeListener = struct {
        context: *anyopaque,
        notify: *const fn (*anyopaque, Tab, bool) void,
    };

    fn init(allocator: std.mem.Allocator, editor: *ExtensionEditor, element: *ui.Node, rule: *ui.Node) NavBar {
        return .{ .allocator = allocator, .editor = editor, .element = element, .rule = rule };
    }

    fn deinit(self: *NavBar) void {
        self.clear();
        self.actions.deinit(self.allocator);
    }

    fn push(self: *NavBar, id: Tab, label: []const u8, tooltip: []const u8) !void {
        const action = try self.allocator.create(NavAction);
        errdefer self.allocator.destroy(action);
        const doc = self.element.ownerDocument();
        const button = try doc.createElement(.button);
        errdefer button.remove();
        try button.setAttribute("type", "button");
        try button.setAttribute("aria-label", label);
        try button.addClass(css.Class.action_label);
        const uppercase = try std.ascii.allocUpperString(self.allocator, label);
        defer self.allocator.free(uppercase);
        _ = try button.appendChild(try doc.createText(uppercase));
        action.* = .{
            .navbar = self,
            .id = id,
            .label = label,
            .tooltip = tooltip,
            .button = button,
        };
        try button.addEventListener(.{ .context = action, .click = NavAction.onClick });
        _ = try self.element.appendChild(button);
        try self.actions.append(self.allocator, action);
        if (self.actions.items.len == 1) self.update(id, false);
    }

    fn clear(self: *NavBar) void {
        for (self.actions.items) |action| {
            action.button.remove();
            self.allocator.destroy(action);
        }
        self.actions.clearRetainingCapacity();
    }

    fn @"switch"(self: *NavBar, id: Tab) bool {
        for (self.actions.items) |action| {
            if (action.id == id) {
                action.run();
                return true;
            }
        }
        return false;
    }

    fn update(self: *NavBar, id: Tab, focus: bool) void {
        self.current_id = id;
        if (self.listener) |listener| listener.notify(listener.context, id, focus);
    }

    fn render(self: *NavBar, width: usize, inset: usize) !void {
        const editor = self.editor;
        const colors = list.colors(editor.palette);
        const active_fg = editor.color("panelTitle.activeForeground", editor.color("editor.foreground", colors.foreground));
        const inactive_fg = editor.color("panelTitle.inactiveForeground", colors.dim);
        const active_border = editor.color("panelTitle.activeBorder", editor.color("focusBorder", .{ .r = 0, .g = 127, .b = 212 }));
        try setStyleIfChanged(self.rule, .{ .border_color = editor.color("panelSection.border", editor.color("panel.border", .{ .r = 60, .g = 60, .b = 60 })) });
        var col = inset;
        for (self.actions.items) |action| {
            const active = self.current_id == action.id;
            if (active) try action.button.addClass(css.Class.checked) else action.button.removeClass(css.Class.checked);
            try action.button.setHoverStyle(.{ .color = active_fg });
            const length = action.label.len + 2;
            if (col < width) {
                try setStyleIfChanged(action.button, .{
                    .left = cellsDim(col),
                    .width = cellsDim(@min(width - col, length) -| 2),
                    .color = if (active) active_fg else inactive_fg,
                    .border_color = if (active) active_border else null,
                });
            } else try hideNode(action.button);
            col += length;
        }
    }
};

/// The subtitle has one retained container per widget. Keep a widget together
/// on wrap and paint separators only between populated entries on the same row.
const Subtitle = struct {
    element: *ui.Node,
    publisher: Entry,
    state: Entry,
    installs: Entry,
    rating: Entry,

    const Entry = struct {
        line: *ui.Node,
        divider: *ui.Node,
        primary: RetainedText,
        secondary: RetainedText,

        fn create(doc: *ui.Document, parent: *ui.Node) !Entry {
            const line = try doc.createElement(.div);
            try line.addClass(css.Class.subtitle_entry);
            _ = try parent.appendChild(line);
            const divider = try RetainedText.create(doc, line);
            const primary = try RetainedText.create(doc, line);
            const secondary = try RetainedText.create(doc, line);
            try ui.text_selection.markRow(line);
            return .{ .line = line, .divider = divider.text, .primary = primary, .secondary = secondary };
        }

        fn place(self: Entry, layout: *Layout, label: []const u8, color: ui.Color, extra: []const u8, extra_color: ui.Color) !void {
            if (label.len == 0) return hideNode(self.line);
            const doc = self.line.ownerDocument();
            const length = doc.measureText(label) + doc.measureText(extra);
            const divider = " │ ";
            if (layout.col > 0 and layout.col + doc.measureText(divider) + length > layout.width) {
                layout.row += 1;
                layout.col = 0;
            }
            const separator = if (layout.col == 0) "" else divider;
            const width = @min(length + doc.measureText(separator), layout.width -| layout.col);
            try setTextIfChanged(self.divider, separator);
            try setTextIfChanged(self.primary.text, label);
            try setTextIfChanged(self.secondary.text, extra);
            try setStyleIfChanged(self.primary.line, .{ .color = color });
            try setStyleIfChanged(self.secondary.line, .{ .color = extra_color });
            try setStyleIfChanged(self.line, .{ .left = cellsDim(layout.col), .top = cellsDim(layout.row), .width = cellsDim(width) });
            layout.col += width;
        }
    };

    const Layout = struct { width: usize, col: usize = 0, row: usize = 0 };

    fn create(doc: *ui.Document, parent: *ui.Node) !Subtitle {
        const element = try doc.createElement(.div);
        try element.addClass(css.Class.subtitle);
        _ = try parent.appendChild(element);
        return .{
            .element = element,
            .publisher = try Entry.create(doc, element),
            .state = try Entry.create(doc, element),
            .installs = try Entry.create(doc, element),
            .rating = try Entry.create(doc, element),
        };
    }

    fn render(self: Subtitle, editor: *ExtensionEditor, arena: std.mem.Allocator, extension: model.IExtension, width: usize, fg: ui.Color, dim: ui.Color) !usize {
        var layout = Layout{ .width = width };
        const link = editor.color("textLink.foreground", .{ .r = 55, .g = 148, .b = 255 });
        const verified = if (extension.publisher_verified) blk: {
            const badge = editor.iconText(icon_presentation.codicon(codicons.Codicon.verifiedFilled, "✓"));
            const uri = std.Uri.parse(extension.publisher_domain orelse "") catch break :blk try std.fmt.allocPrint(arena, " {s}", .{badge});
            const host = if (uri.host) |host| try host.toRawMaybeAlloc(arena) else "";
            break :blk try std.fmt.allocPrint(arena, " {s} {s}", .{ badge, if (std.mem.startsWith(u8, host, "www.")) host[4..] else host });
        } else "";
        try self.publisher.place(&layout, try singleLineText(arena, extension.publisher), fg, try singleLineText(arena, verified), link);
        const state = if (extension.is_builtin) "Built-in" else if (extension.state == .Uninstalled) "Marketplace" else "Installed";
        try self.state.place(&layout, state, dim, "", dim);
        var count_buffer: [40]u8 = undefined;
        const count = widgets.InstallCountWidget.getInstallLabel(extension, false, &count_buffer);
        const download = editor.iconText(icon_presentation.codicon(codicons.Codicon.cloudDownload, "↓"));
        try self.installs.place(&layout, if (count != null) download else "", dim, if (count) |value| try std.fmt.allocPrint(arena, " {s}", .{value}) else "", fg);
        var stars_buffer: [64]u8 = undefined;
        const stars = widgets.RatingsWidget.getRatingLabelWith(extension, false, &stars_buffer, if (editor.palette) |palette| palette.icons else null);
        const reviews = extension.rating_count orelse 0;
        const suffix = if (reviews > 0 and std.math.isFinite(reviews)) try std.fmt.allocPrint(arena, " ({d:.0})", .{reviews}) else "";
        try self.rating.place(&layout, stars orelse "", editor.color("extensionIcon.starForeground", .{ .r = 255, .g = 142, .b = 0 }), suffix, fg);
        const rows = layout.row + 1;
        try setStyleIfChanged(self.element, .{ .left = cellsDim(0), .top = cellsDim(1), .width = cellsDim(width), .height = cellsDim(rows), .color = dim });
        return rows;
    }
};

const Template = struct {
    root: *ui.Node,
    header: *ui.Node,
    icon_container: *ui.Node,
    icon_widget: widgets.ExtensionIconWidget,
    icon: RetainedText,
    details: *ui.Node,
    title: *ui.Node,
    name: RetainedText,
    version: RetainedText,
    subtitle: Subtitle,
    description: RetainedText,
    actions_status_container: *ui.Node,
    extension_action_bar: *ui.Node,
    action_list: *ui.Node,
    status_text: RetainedText,
    body: *ui.Node,
    navbar: NavBar,
    content: *ui.Node,
    details_container: ?*ui.Node = null,
    content_container: ?*ui.Node = null,
    additional_details_container: ?*ui.Node = null,
    feature_layer: ?*ui.Node = null,
    feature_divider: ?*ui.Node = null,
    document_layer: ?*ui.Node = null,
    additional_layer: ?*ui.Node = null,
    extension: ?model.IExtension = null,
    gallery: ?model.IExtension = null,
    manifest: std.json.Value = .null,
};

const FeatureRow = struct {
    button: *ui.Node,
    span: *ui.Node,
    text: *ui.Node,
};

fn cellsDim(value: usize) ui.Dimension {
    return .{ .cells = @floatFromInt(value) };
}

fn hideNode(node: *ui.Node) !void {
    try setStyleIfChanged(node, .{ .position = .absolute, .display = .none });
}

fn setStyleIfChanged(node: *ui.Node, style: ui.Style) !void {
    if (std.meta.eql(node.style(), style)) return;
    try node.setStyle(style);
}

fn setTextIfChanged(node: *ui.Node, value: []const u8) !void {
    if (node.kind() != .text) {
        try node.setTextContent(value);
        return;
    }
    if (std.mem.eql(u8, node.textData(), value)) return;
    try node.setTextContent(value);
}

fn resolveExtensionMarkdownColor(context: *anyopaque, id: []const u8) ?ui.Color {
    const palette: *const theme.ThemeColors = @ptrCast(@alignCast(context));
    return palette.colorOptional(id);
}

/// Mount visible Markdown blocks using the same UI table geometry, inline
/// formatting and selection columns as the file preview.
pub fn renderDocumentDom(doc: *ui.Document, parent: *ui.Node, layout: *const document.Document, scroll: usize, viewport: usize, left: usize, top: usize, width: usize, foreground: ui.Color, dim: ui.Color) !void {
    return renderSelectedDocumentDom(doc, parent, layout, scroll, viewport, left, top, width, foreground, dim, null, null, &.{}, .{ .r = 38, .g = 79, .b = 120 });
}

fn renderSelectedDocumentDom(doc: *ui.Document, parent: *ui.Node, layout: *const document.Document, scroll: usize, viewport: usize, left: usize, top: usize, width: usize, foreground: ui.Color, dim: ui.Color, code_background: ?ui.Color, copy_button: ?preview_dom.CopyButton, selection: *const ui.text_selection.Projection, selection_color: ui.Color) !void {
    std.debug.assert(parent.ownerDocument() == doc);
    if (width == 0 or viewport == 0) return;
    const start = @min(scroll, layout.rows.len);
    const end = @min(layout.rows.len, start + viewport);
    var renderer: markdown.Dom = .{};
    var blocks: preview_dom.CodeBlocks = .{
        .left = left + 1,
        .top = top,
        .width = width -| 2,
        .first_row = start,
        .end_row = end,
        .background = code_background,
        .copy_button = copy_button,
    };
    for (layout.rows[start..end], 0..) |row, index| {
        const row_start = 1 + row.indent;
        const code = row.block.kind == .code_block and row.block.id != 0;
        if (!code and row_start >= width) continue;
        const right_padding = if (code) document.code_block_padding else 0;
        const available = width -| row_start -| 1 -| right_padding;
        const style: ui.Style = .{
            .position = .absolute,
            .left = cellsDim(left + row_start),
            .top = cellsDim(top + index),
            .width = cellsDim(available),
            .height = cellsDim(1),
            .white_space = .pre,
            .overflow = .hidden,
            .text_overflow = .ellipsis,
            .text_align = row.text_align,
            .color = foreground,
            .background = if (row.block.kind == .mermaid) code_background else row.background,
            .user_select = .text,
        };
        const mounted = if (code)
            try blocks.mountRow(&renderer, parent, layout, start + index, style, dim) orelse continue
        else
            try renderer.mount(parent, row, row.spans, style, dim);
        if (!row.rule) try selection.paintProjectedRow(mounted.outer, start + index, 0, available, selection_color, row.copy_info);
        try mounted.append();
    }
}

/// One header line: a fixed-width clipping block with the full text; the
/// shared text ellipsis trims it at the line edge.
fn appendEllipsizedText(doc: *ui.Document, parent: *ui.Node, left: usize, top: usize, max_width: usize, value: []const u8, style: TextStyle) !usize {
    if (value.len == 0 or max_width == 0) return 0;
    var scratch = std.heap.ArenaAllocator.init(doc.allocator);
    defer scratch.deinit();
    const text_value = try singleLineText(scratch.allocator(), value);
    const line = try doc.createElement(.span);
    try line.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = @floatFromInt(left) },
        .top = .{ .cells = @floatFromInt(top) },
        .width = .{ .cells = @floatFromInt(max_width) },
        .height = .{ .cells = 1 },
        .white_space = .pre,
        .overflow = .hidden,
        .text_overflow = .ellipsis,
        .user_select = style.user_select,
        .color = style.color,
        .background = style.background,
        .bold = style.bold,
        .italic = style.italic,
        .underline = style.underline,
    });
    _ = try line.appendChild(try doc.createText(text_value));
    _ = try parent.appendChild(line);
    return @min(ui.text.width(text_value), max_width);
}

/// Control characters become spaces so a gallery string cannot break a
/// single-line header block.
fn singleLineText(allocator: std.mem.Allocator, value: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var offset: usize = 0;
    var buffer: [4]u8 = undefined;
    while (offset < value.len) {
        const decoded = ui.dom.decodeAt(value, offset);
        var cp = decoded.cp;
        if (cp < 0x20 or cp == 0x7f) cp = ' ';
        const len = std.unicode.utf8Encode(cp, &buffer) catch {
            offset += if (decoded.len == 0) 1 else decoded.len;
            continue;
        };
        try out.appendSlice(allocator, buffer[0..len]);
        offset += if (decoded.len == 0) 1 else decoded.len;
    }
    return out.toOwnedSlice(allocator);
}

fn appendTextRun(doc: *ui.Document, parent: *ui.Node, left: usize, top: usize, width: usize, value: markdown.Span, style: TextStyle) !*ui.Node {
    const span = try doc.createElement(.span);
    try span.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = @floatFromInt(left) },
        .top = .{ .cells = @floatFromInt(top) },
        .width = .{ .cells = @floatFromInt(width) },
        .height = .{ .cells = 1 },
        .white_space = .pre,
        .user_select = style.user_select,
        .overflow = .hidden,
    });
    var run = value;
    run.style = .{
        .color = style.color,
        .background = style.background,
        .bold = style.bold,
        .italic = style.italic,
        .underline = style.underline,
    };
    _ = try span.appendChild(try run.createNode(doc));
    _ = try parent.appendChild(span);
    return span;
}

fn appendGlyph(doc: *ui.Document, parent: *ui.Node, left: usize, top: usize, glyph: u21, style: TextStyle) !void {
    var buffer: [4]u8 = undefined;
    const length = std.unicode.utf8Encode(glyph, &buffer) catch return;
    _ = try appendTextRun(doc, parent, left, top, 1, .{ .text = buffer[0..length] }, style);
}

/// AdditionalDetailsWidget.render uses the actual local and gallery records.
/// A gallery row can itself have state Installed without containing any local
/// metadata, and can disappear when the user changes the search.
pub fn renderAdditionalDetails(allocator: std.mem.Allocator, local: ?*const model.IExtension, remote: ?*const model.IExtension, manifest: std.json.Value, gallery_url: ?[]const u8) ![]u8 {
    var output: std.Io.Writer.Allocating = .init(allocator);
    defer output.deinit();
    const writer = &output.writer;
    if (local) |extension| try renderInstallInfo(writer, extension);
    if (remote) |extension| try renderMarketplaceInfo(writer, extension, local == null);
    try renderCategories(writer, service_mod.extensionCategories(local, remote), manifest);
    if (local orelse remote) |extension| {
        try renderExtensionResources(allocator, writer, extension.identifier, remote, manifest, gallery_url);
    }
    return output.toOwnedSlice();
}

fn renderInstallInfo(writer: *std.Io.Writer, extension: *const model.IExtension) !void {
    try writer.print("### Installation\n\nIdentifier `{s}`  \n", .{extension.identifier});
    if (!extension.is_builtin) try writer.print("Version `{s}`  \n", .{extension.version});
    if (extension.installed_timestamp) |timestamp| try writeDate(writer, "Last Updated", timestamp);
    const source = extension.source orelse "local";
    if (!extension.is_builtin and !std.mem.eql(u8, source, "gallery")) try writer.print("Source {s}  \n", .{if (std.mem.eql(u8, source, "vsix")) "VSIX" else "Local"});
    if (extension.pinned) try writer.writeAll("Auto Update Pinned version  \n");
    try writer.writeAll("\n");
}

fn renderMarketplaceInfo(writer: *std.Io.Writer, extension: *const model.IExtension, show_identity: bool) !void {
    try writer.writeAll("### Marketplace\n\n");
    if (show_identity) try writer.print("Identifier `{s}`  \nVersion `{s}`  \n", .{ extension.identifier, extension.version });
    if (extension.release_date) |timestamp| try writeDate(writer, "Published", timestamp);
    if (extension.last_updated) |timestamp| try writeDate(writer, "Last Released", timestamp);
    try writer.writeAll("\n");
}

fn renderCategories(writer: *std.Io.Writer, categories: []const []const u8, manifest: std.json.Value) !void {
    var started = false;
    if (categories.len != 0) {
        for (categories) |category| try writeCategory(writer, &started, category);
    } else {
        // Compact search results may only supply categories in package.json.
        const items = features.property(manifest, "categories");
        if (items == .array) for (items.array.items) |item| {
            if (item == .string) try writeCategory(writer, &started, item.string);
        };
    }
    if (started) try writer.writeAll("\n");
}

fn writeCategory(writer: *std.Io.Writer, started: *bool, category: []const u8) !void {
    if (category.len == 0 or std.mem.indexOfAny(u8, category, "[]<>\\\r\n\"") != null) return;
    if (!started.*) try writer.writeAll("### Categories\n\n");
    started.* = true;
    try writer.print("[{s}](<minecode-extension-category:{s}>)  \n", .{ category, category });
}

fn renderExtensionResources(allocator: std.mem.Allocator, output: *std.Io.Writer, identifier: []const u8, remote: ?*const model.IExtension, manifest: std.json.Value, gallery_url: ?[]const u8) !void {
    var links: std.Io.Writer.Allocating = .init(allocator);
    defer links.deinit();
    const writer = &links.writer;
    const repository = features.property(manifest, "repository");
    const bugs = features.property(manifest, "bugs");
    try writeLink(writer, "Repository", if (repository == .object) features.property(repository, "url") else repository);
    try writeLink(writer, "Issues", if (bugs == .object) features.property(bugs, "url") else bugs);
    if (remote) |extension| {
        if (extension.license_url) |url| try writeLink(writer, "License", .{ .string = url });
        if (extension.publisher_domain) |domain| try writeLink(writer, "Publisher", .{ .string = domain });
    }
    try writeLink(writer, "Homepage", features.property(manifest, "homepage"));
    if (gallery_url) |value| {
        const url = std.mem.trimEnd(u8, value, "/");
        if (std.mem.endsWith(u8, url, "/vscode/gallery")) if (std.mem.indexOfScalar(u8, identifier, '.')) |dot| {
            const link = try std.fmt.allocPrint(allocator, "{s}/extension/{s}/{s}", .{ url[0 .. url.len - "/vscode/gallery".len], identifier[0..dot], identifier[dot + 1 ..] });
            defer allocator.free(link);
            try writeLink(writer, "Marketplace", .{ .string = link });
        };
    }
    if (links.written().len != 0) {
        try output.writeAll("### Resources\n\n");
        try output.writeAll(links.written());
    }
}

fn writeLink(writer: *std.Io.Writer, label: []const u8, value: std.json.Value) !void {
    if (value != .string) return;
    const url = value.string;
    if (!std.mem.startsWith(u8, url, "https://") and !std.mem.startsWith(u8, url, "http://")) return;
    if (std.mem.indexOfAny(u8, url, "<>\r\n ") != null) return;
    try writer.print("- [{s}](<{s}>)\n", .{ label, url });
}

fn writeDate(writer: *std.Io.Writer, label: []const u8, timestamp: i64) !void {
    if (timestamp <= 0 or timestamp > 253402300799999) return;
    const epoch: std.time.epoch.EpochSeconds = .{ .secs = @intCast(@divTrunc(timestamp, 1000)) };
    const year = epoch.getEpochDay().calculateYearDay();
    const month = year.calculateMonthDay();
    try writer.print("{s} {d}-{d:0>2}-{d:0>2}  \n", .{ label, year.year, month.month.numeric(), @as(u8, month.day_index) + 1 });
}

const pane_mod = @import("../../../browser/parts/editor/editorPane.zig");
const EditorOpening = @import("../../../services/editor/browser/editorService.zig").EditorOpening;
const EditorInput = @import("../../../common/editor/editorInput.zig").EditorInput;

pub fn openExtension(opening: *EditorOpening, service: *service_mod.ExtensionsWorkbenchService, identifier: []const u8) !void {
    const extension = service.find(identifier) orelse return error.ExtensionNotFound;
    const input = try input_mod.ExtensionsInput.init(opening.allocator, extension);
    try opening.openOwnedInput(input.interface(), .{ .pinned = false, .preserve_focus = true }, releaseInput);
}

fn releaseInput(input: *EditorInput) void {
    const extension: *input_mod.ExtensionsInput = @ptrCast(@alignCast(input.impl.?));
    extension.deinit();
}

pub fn fromTab(tab: *pane_mod.Tab) ?*ExtensionEditor {
    if (!std.mem.eql(u8, tab.input.type_id, input_mod.ExtensionsInput.ID)) return null;
    return @ptrCast(@alignCast((tab.registered_pane orelse return null).context));
}

pub const PaneFactory = struct {
    opening: *EditorOpening,
    service: *const ?*service_mod.ExtensionsWorkbenchService,
    clipboard: ?@import("../../../../platform/clipboard/common/clipboardService.zig").IClipboardService = null,

    pub fn register(self: *PaneFactory, panes: *@import("../../../browser/parts/editor/editorPaneRegistry.zig").Registry, icons: *@import("../../../../platform/theme/common/iconRegistry.zig").IconRegistry) !void {
        _ = try icons.registerIcon(input_mod.ExtensionsInput.icon_id, .{ .theme_icon = @import("../../../../base/common/codicons.zig").Codicon.extensions }, "Icon of the extensions editor label.");
        try panes.registerEditorPane(.{ .id = input_mod.ExtensionsInput.editor_id, .input_type_id = input_mod.ExtensionsInput.ID, .context = self, .create = create });
    }

    fn create(context: *anyopaque, input: *EditorInput, placement: @import("../../../browser/parts/editor/editorPaneRegistry.zig").PanePlacement) !*pane_mod.Tab {
        const self: *PaneFactory = @ptrCast(@alignCast(context));
        return createTab(self.opening, self.service.* orelse return error.ExtensionServiceUnavailable, input, placement, self.clipboard);
    }
};

fn createTab(opening: *EditorOpening, service: *service_mod.ExtensionsWorkbenchService, base: *EditorInput, placement: @import("../../../browser/parts/editor/editorPaneRegistry.zig").PanePlacement, clipboard: ?@import("../../../../platform/clipboard/common/clipboardService.zig").IClipboardService) !*pane_mod.Tab {
    const input: *input_mod.ExtensionsInput = @ptrCast(@alignCast(base.impl orelse return error.InvalidEditorInput));
    const pane = try ExtensionEditor.init(opening.allocator, opening.io, service, input, opening.window_events, opening.images);
    errdefer pane.deinit();
    pane.opener = opening.external_opener;
    pane.clipboard = clipboard;
    pane.context_menu = opening.context_menu;
    pane.menu_service = opening.menu_service;
    pane.context_keys = opening.context_keys;
    var control = pane_mod.RegisteredPane.init(pane);
    control.editor_control = pane;
    control.layout = layoutControl;
    control.redraw = redrawControl;
    control.release_input = releaseInput;
    return pane_mod.Tab.initRegisteredPane(opening.view_factory, opening.allocator, opening.io, base, placement.width, placement.height, input.resource, true, control);
}

fn layoutControl(context: *anyopaque, w: usize, h: usize) !void {
    const pane: *ExtensionEditor = @ptrCast(@alignCast(context));
    try pane.layout(w, h);
}

fn redrawControl(context: *anyopaque) void {
    const pane: *ExtensionEditor = @ptrCast(@alignCast(context));
    pane.renderTemplateSafe();
    pane.renderActiveViewSafe();
}

test "ExtensionEditor: Markdown options include the Mermaid renderer" {
    var editor: ExtensionEditor = undefined;
    editor.palette = null;
    editor.image_runtime = null;
    editor.mermaid = .{ .allocator = std.testing.allocator };
    defer editor.mermaid.deinit();

    const options = editor.markdownOptions();
    try std.testing.expect(options.mermaid != null);
    const diagrams = editor.mermaidOptions();
    try std.testing.expect(!diagrams.images);
    try std.testing.expectEqual(mermaid_renderer.Theme.dark, diagrams.theme);
}
