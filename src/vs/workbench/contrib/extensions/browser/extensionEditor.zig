// Port of `src/vs/workbench/contrib/extensions/browser/extensionEditor.ts`.
// Terminal adaptation: header, action bar, navbar, feature column and the
// visible Markdown rows are DOM nodes in the owning `ui.Window`; the header
// action bar keeps upstream's `.actions-status-container > .monaco-action-bar
// > .actions-container > .action-item` hierarchy, with `<button>` action labels
// because terminal activation tracking only synthesizes clicks for controls.
// The shared Markdown document layout replaces the README/changelog webviews. Local
// or gallery manifest/README/changelog data is displayed without executing HTML.
// README images are published as replaced `img` elements over the row layout
// through a pane-owned image store; as in the details webview's `renderBody`,
// only `https:` and `data:` sources are displayable.
const std = @import("std");
const codicons = @import("../../../../base/common/codicons.zig");
const icon_presentation = @import("../../../../platform/theme/common/iconPresentation.zig");
const ui = @import("ui");
const model = @import("../common/extensions.zig");
const service_mod = @import("extensionsWorkbenchService.zig");
const input_mod = @import("../common/extensionsInput.zig");
const widgets = @import("extensionsWidgets.zig");
const features = @import("extensionFeaturesTab.zig");
const list = @import("extensionsList.zig");
const markdown = @import("../../../../editor/common/markdown/markdownTerminalRenderer.zig");
const document = @import("../../../../../extensions/markdown-language-features/src/preview/documentRenderer.zig");
const mermaid_renderer = @import("../../../../../extensions/mermaid-markdown-features/preview-src/markdown/index.zig");
const app_theme = @import("../../../../platform/theme/common/theme.zig");
const theme = @import("../../../browser/themeColors.zig");
const SignalSubscription = @import("../../../../base/common/event.zig").SignalSubscription;
const RequestService = @import("../../../../platform/request/node/requestService.zig").RequestService;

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

const dispatch = @import("../../../../base/common/windowDispatch.zig");
const gallery = @import("../../../../platform/extensionManagement/common/extensionGalleryService.zig");
const RemoteAssets = gallery.ExtensionGalleryService.DetailAssets;
const AssetJob = struct {
    pane: *ExtensionEditor,
    completion: dispatch.Task,
    future: std.Io.Future(std.Io.Cancelable!RemoteAssets),
};
fn loadRemote(allocator: std.mem.Allocator, io: std.Io, gallery_url: []const u8, extension: model.IExtension) std.Io.Cancelable!RemoteAssets {
    const service: gallery.ExtensionGalleryService = .{ .allocator = allocator, .io = io, .service_url = gallery_url };
    return service.getDetails(extension.identifier, extension.version, extension.target_platform, .{
        .manifest = extension.manifest_url,
        .readme = extension.readme_url,
        .changelog = extension.changelog_url,
    });
}
fn runAssets(job: *AssetJob) std.Io.Cancelable!RemoteAssets {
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
    arena: std.heap.ArenaAllocator,
    extension: ?model.IExtension = null,
    manifest: std.json.Value = .null,
    feature_tab: features.ExtensionFeaturesTab,
    readme: []const u8 = "No README available.",
    changelog: ?[]const u8 = null,
    tabs: [5]Tab = undefined,
    tab_count: usize = 0,
    active_tab: Tab = .readme,
    content: ?markdown.Content = null,
    layout: ?document.Document = null,
    additional_content: ?markdown.Content = null,
    additional_layout: ?document.Document = null,
    additional_scroll: usize = 0,
    selection: ui.text_selection.Projection = .{},
    selection_area: enum { body, additional } = .body,
    clipboard: ?@import("../../../../platform/clipboard/common/clipboardService.zig").IClipboardService = null,
    scroll: usize = 0,
    viewport: usize = 0,
    width: usize = 0,
    palette: ?*const theme.ThemeColors = null,
    status: []const u8 = "",
    focus_area: enum { body, actions, navbar, feature_list, additional } = .body,
    focused_action: usize = 0,
    action_origin_x: usize = 0,
    action_origin_y: usize = 0,
    action_bindings: [6]ActionBinding = undefined,
    action_nodes: [6]?*ui.Node = @splat(null),
    window: ?*dispatch.Queue = null,
    body: ?*ui.Node = null,
    asset_job: ?*AssetJob = null,
    mermaid: mermaid_renderer.Renderer,
    mermaid_completion: dispatch.Task = .{},
    remote_assets: ?RemoteAssets = null,
    /// The README/changelog webview's `img-src https: data:` policy. Sources
    /// outside it keep their alt text, exactly as the browser webview does.
    images: *ui.ImageStore,
    image_runtime: ?*ui.image.Runtime = null,
    /// Decoded pixel sizes for inline layout. Unresolved sources keep their alt text.
    image_specs: std.array_list.Managed(document.ImageSpec),
    request_service: ?RequestService = null,
    image_changed: bool = false,
    image_completion: dispatch.Task = .{},
    opener: ?*@import("../../../../platform/opener/common/opener.zig").ExternalOpener = null,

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
            .image_specs = std.array_list.Managed(document.ImageSpec).init(allocator),
        };
        self.images = ui.ImageStore.init(allocator, runtime, "") catch |err| {
            self.image_specs.deinit();
            allocator.destroy(self);
            return err;
        };
        errdefer self.deinit();
        self.image_runtime = runtime;
        self.images.setOnChange(.{ .context = self, .notify = onImagesChanged });
        self.images.on_runtime_change = .{ .context = self, .notify = onImageRuntimeChanged };
        if (window) |queue| {
            self.image_completion = .{ .queue = queue, .context = self, .run = onImageCompletion, .progress = true };
            self.mermaid_completion = .{ .queue = queue, .context = self, .run = onMermaidCompletion, .progress = true };
            self.mermaid.io = queue.io;
            self.mermaid.delivery = &self.mermaid_completion;
            self.request_service = RequestService.init(allocator, dispatch.backingIo(io));
            self.images.setRemoteFetch(.{ .context = self, .fetch = fetchRemoteImage });
        }
        self.setThemeColors(null);
        if (input.snapshot.state == .Uninstalled and window != null) try self.requestRemote();
        try self.update();
        self.listener = try service.on_change.listenSignal(self, onChange);
        return self;
    }

    pub fn deinit(self: *ExtensionEditor) void {
        self.selection.clear();
        if (self.listener) |listener| listener.dispose();
        self.cancelRemote();
        self.image_completion.detach();
        self.mermaid_completion.detach();
        self.mermaid.deinit();
        // The store joins in-flight loads; their host fetch borrows the
        // request service, so the store goes first.
        self.images.deinit();
        if (self.request_service) |*service| service.deinit();
        self.request_service = null;
        self.image_specs.deinit();
        if (self.body) |body| {
            body.remove();
            body.release();
        }
        if (self.remote_assets) |*assets| assets.deinit();
        self.clearContent();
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

    fn onImagesChanged(context: *anyopaque) void {
        const self: *ExtensionEditor = @ptrCast(@alignCast(context));
        self.image_changed = true;
        self.image_completion.post();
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
        self.refreshContent() catch {
            self.status = "Unable to render Mermaid diagram.";
        };
        return true;
    }

    fn buildOptions(self: *const ExtensionEditor) document.BuildOptions {
        return .{
            .images = self.image_specs.items,
            .indent_prefixes = true,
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
                    try self.image_specs.append(.{ .url = url, .width = entry.width_px, .height = entry.height_px });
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
            return;
        };
        if (self.width == 0) return;
        const content = if (self.content) |*value| value else return;
        if (self.layout) |*layout| layout.deinit();
        self.layout = null;
        self.layout = document.build(self.allocator, content, self.documentWidth() -| 2, self.buildOptions()) catch null;
        // Inline images can move a selection's columns even when the number
        // of rows stays the same, just as in MarkdownPreview.
        if (self.selection_area == .body) self.selection.clear();
        self.clampScroll();
    }

    fn onImageRuntimeChanged(context: *anyopaque) void {
        const self: *ExtensionEditor = @ptrCast(@alignCast(context));
        self.rebuildDocumentAfterImages();
    }

    fn clearContent(self: *ExtensionEditor) void {
        if (self.selection_area == .body) self.selection.clear();
        if (self.layout) |*layout| layout.deinit();
        self.layout = null;
        if (self.content) |*content| content.deinit();
        self.content = null;
    }

    fn clearAdditionalDetails(self: *ExtensionEditor) void {
        if (self.selection_area == .additional) self.selection.clear();
        if (self.additional_layout) |*layout| layout.deinit();
        self.additional_layout = null;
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
            try self.refreshContent();
        }
    }

    fn refreshAdditionalDetails(self: *ExtensionEditor) !void {
        self.clearAdditionalDetails();
        const extension = self.extension orelse return;
        const remote = self.service.galleryInfo(extension.identifier);
        const source = try renderAdditionalDetails(self.allocator, extension, remote, self.manifest, self.service.gallery_url);
        defer self.allocator.free(source);
        self.additional_content = try markdown.parseDocument(self.allocator, self.io, source, self.markdownOptions());
        const width = self.additionalWidth();
        if (width > 0) self.additional_layout = try document.build(self.allocator, &self.additional_content.?, width -| 2, .{ .indent_prefixes = true });
    }

    fn readFile(self: *ExtensionEditor, location: []const u8, names: []const []const u8) ?[]const u8 {
        const allocator = self.arena.allocator();
        for (names) |name| {
            const path = std.fs.path.join(allocator, &.{ location, name }) catch continue;
            return std.Io.Dir.cwd().readFileAlloc(self.io, path, allocator, .limited(16 * 1024 * 1024)) catch continue;
        }
        return null;
    }

    fn addTab(self: *ExtensionEditor, tab: Tab) void {
        self.tabs[self.tab_count] = tab;
        self.tab_count += 1;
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
        self.tab_count = 0;
        self.addTab(.readme);
        const local = self.service.findLocal(self.input.identifier);
        const extension = local orelse if (self.input.snapshot.state == .Uninstalled) &self.input.snapshot else {
            self.readme = "Extension is no longer installed.";
            self.active_tab = .readme;
            return self.refreshContent();
        };
        const allocator = self.arena.allocator();
        self.extension = try extension.clone(allocator);
        if (local != null) if (self.service.galleryInfo(extension.identifier)) |remote| {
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
        if (self.manifest != .null) self.addTab(.features);
        if (self.changelog != null) self.addTab(.changelog);
        if (hasItems(features.property(self.manifest, "extensionDependencies"))) self.addTab(.dependencies);
        if (hasItems(features.property(self.manifest, "extensionPack"))) self.addTab(.extensionPack);
        for (self.tabs[0..self.tab_count]) |tab| {
            if (tab == self.active_tab) break;
        } else self.active_tab = .readme;
        try self.feature_tab.setManifestWithRuntime(self.manifest, self.service.getRuntimeStatus(self.input.identifier) != null);
        try self.refreshAdditionalDetails();
        try self.refreshContent();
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

    fn refreshContent(self: *ExtensionEditor) !void {
        const source = switch (self.active_tab) {
            .readme => try self.allocator.dupe(u8, self.readme),
            .changelog => try self.allocator.dupe(u8, self.changelog orelse "No changelog available."),
            .features => try self.feature_tab.renderSelectedWithRuntime(self.manifest, self.service.getRuntimeStatus(self.input.identifier)),
            .dependencies => try self.dependencyContent("extensionDependencies"),
            .extensionPack => try self.dependencyContent("extensionPack"),
        };
        defer self.allocator.free(source);
        var content = try markdown.parseDocument(self.allocator, self.io, source, self.markdownOptions());
        if (self.content) |*old| content.restoreDisclosures(old);
        self.clearContent();
        self.content = content;
        try self.syncImages();
        if (self.width > 0) self.layout = try document.build(self.allocator, &self.content.?, self.documentWidth() -| 2, self.buildOptions());
        self.clampScroll();
    }

    pub fn selectTab(self: *ExtensionEditor, tab: Tab) !void {
        for (self.tabs[0..self.tab_count]) |candidate| {
            if (candidate != tab) continue;
            if (self.active_tab == tab) return;
            self.clearContent();
            self.active_tab = tab;
            if (tab != .features and self.focus_area == .feature_list) self.focus_area = .body;
            self.scroll = 0;
            try self.refreshContent();
            return;
        }
    }

    fn clampScroll(self: *ExtensionEditor) void {
        self.scroll = @min(self.scroll, if (self.layout) |*layout| layout.maxScroll(self.viewport, false) else 0);
        self.additional_scroll = @min(self.additional_scroll, if (self.additional_layout) |*layout| layout.maxScroll(self.viewport, false) else 0);
    }

    fn iconText(self: *const ExtensionEditor, value: icon_presentation.Icon) []const u8 {
        return if (self.palette) |palette| palette.icon(value) else value.fallback;
    }

    pub fn setThemeColors(self: *ExtensionEditor, palette: ?*const theme.ThemeColors) void {
        self.palette = palette;
        self.selection.feedback = theme.ThemeColors.flashFeedback(palette, self.window);
        // Merman derives its Mermaid palette from dark/light; drop cached
        // diagrams and the resolved README colors when the theme changes.
        const changed = self.mermaid.setOptions(self.mermaidOptions());
        if (changed and self.content != null and self.window != null) {
            self.refreshContent() catch {
                self.status = "Unable to refresh extension details.";
            };
        }
    }

    fn mermaidOptions(self: *const ExtensionEditor) mermaid_renderer.Options {
        const images = if (self.image_runtime) |runtime| runtime.enabled() else false;
        var diagram_theme: mermaid_renderer.Theme = .dark;
        if (self.palette) |palette| {
            if (!app_theme.isDark(palette.theme.theme_type)) diagram_theme = .default;
        }
        return .{ .images = images, .theme = diagram_theme };
    }

    fn markdownOptions(self: *const ExtensionEditor) markdown.ParseOptions {
        return .{
            .theme_color = if (self.palette) |palette| .{
                .context = @constCast(palette),
                .get = resolveExtensionMarkdownColor,
            } else null,
            .mermaid = .{ .context = @constCast(&self.mermaid), .lookup = mermaid_renderer.Renderer.lookup },
        };
    }

    fn cycleTab(self: *ExtensionEditor, reverse: bool) !void {
        for (self.tabs[0..self.tab_count], 0..) |tab, i| if (tab == self.active_tab) {
            const next = if (reverse) (i + self.tab_count - 1) % self.tab_count else (i + 1) % self.tab_count;
            return self.selectTab(self.tabs[next]);
        };
    }

    pub fn handleKey(self: *ExtensionEditor, event: *const ui.KeyEvent) !bool {
        if (self.clipboard) |clipboard| {
            if (self.selectionDocument()) |layout| {
                if (try self.selection.handleKey(layout.rowSource(), self.allocator, event, .{ .context = clipboard.context, .write = clipboard.write_text })) return true;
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
        return true;
    }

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
                var available: [6]Action = undefined;
                var anchor_x = self.action_origin_x;
                var anchor_y = self.action_origin_y;
                for (self.actions(&available), 0..) |item, index| {
                    if (item != .manage) continue;
                    if (self.action_nodes[index]) |node| {
                        const rect = node.boundingRect();
                        anchor_x = rect.x.snap();
                        anchor_y = rect.y.snap();
                    }
                    break;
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

    pub fn pointerAt(_: *ExtensionEditor, _: usize, y: usize) !?ui.Pointer {
        return if (y == 3 or y == 5) .pointer else .default;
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
    }

    fn selectionDocument(self: *ExtensionEditor) ?*document.Document {
        return switch (self.selection_area) {
            .body => if (self.layout) |*layout| layout else null,
            .additional => if (self.additional_layout) |*layout| layout else null,
        };
    }

    fn selectionViewport(self: *ExtensionEditor) ui.text_selection.Viewport {
        const feature_width = self.featureListWidth();
        const left = if (self.selection_area == .additional) self.bodyWidth() + 1 else if (feature_width > 0) feature_width + 1 else 0;
        return .{
            .left = left + 1,
            .top = 7,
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
        if (event.kind == .move) if (event.document.?.defaultView()) |window| {
            window.pointer = (self.pointerAt(local.x, local.y) catch null) orelse .default;
        };
        // The virtual document owns text selection, including link activation
        // after a release without a drag. Suppress a second DOM selection.
        event.preventDefault();
        event.stopPropagation();
        _ = self.handleDocumentMouse(&local) catch |err| {
            std.log.warn("Extension editor input failed: {s}", .{@errorName(err)});
        };
    }

    fn handleDocumentMouse(self: *ExtensionEditor, event: *const ui.MouseEvent) !bool {
        if (event.kind == .down and event.button == .left) {
            const area: @TypeOf(self.selection_area) = if (self.additionalWidth() > 0 and event.x > self.bodyWidth()) .additional else .body;
            if (!event.mods.shift or area != self.selection_area) self.selection.clear();
            self.selection_area = area;
        }
        const kind = kind: {
            if (self.selectionDocument()) |layout| {
                switch (try self.selection.handleMouse(layout.rowSource(), self.allocator, self.selectionViewport(), event)) {
                    .ignored => {},
                    .changed => {
                        self.focus_area = if (self.selection_area == .additional) .additional else .body;
                        return true;
                    },
                    .click => {
                        if (event.y < 7) return true;
                        const viewport = self.selectionViewport();
                        const additional = self.selection_area == .additional;
                        const source = if (additional) &self.additional_content else &self.content;
                        if (event.detail <= 1 and !event.mods.shift and event.x >= viewport.left and source.* != null) {
                            const options = if (additional) document.BuildOptions{ .indent_prefixes = true } else self.buildOptions();
                            if (try layout.toggleDisclosure(&source.*.?, options, viewport.first_row + event.y - viewport.top, event.x - viewport.left)) {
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
                if (event.y == 5) {
                    self.focus_area = .navbar;
                    var x: usize = 1;
                    for (self.tabs[0..self.tab_count]) |tab| {
                        const end = x + tab.label().len + 2;
                        if (event.x >= x and event.x < end) return blk: {
                            try self.selectTab(tab);
                            break :blk true;
                        };
                        x = end;
                    }
                } else if (event.y >= 7 and event.x >= 1) {
                    if (self.additionalWidth() > 0 and event.x > self.bodyWidth()) {
                        self.focus_area = .additional;
                        if (self.additional_layout) |*layout| if (layout.linkAt(self.additional_scroll + event.y - 7, event.x -| (self.bodyWidth() + 2))) |href| {
                            if (std.mem.startsWith(u8, href, "minecode-extension-category:")) {
                                const category = href["minecode-extension-category:".len..];
                                const query = try std.fmt.allocPrint(self.allocator, "@category:\"{s}\"", .{category});
                                defer self.allocator.free(query);
                                try self.service.openSearch(query);
                            } else if (std.mem.startsWith(u8, href, "https://") or std.mem.startsWith(u8, href, "http://")) {
                                if (self.opener) |opener| opener.requestOpen(href) catch {};
                            }
                        };
                        return true;
                    }
                    const feature_width = self.featureListWidth();
                    if (feature_width > 0 and event.x < feature_width) {
                        self.focus_area = .feature_list;
                        try self.selectFeature(event.y - 7);
                        return true;
                    }
                    self.focus_area = .body;
                    const document_x = if (feature_width > 0) feature_width + 1 else 0;
                    if (self.layout) |*layout| if (layout.linkAt(self.scroll + event.y - 7, event.x -| (document_x + 1))) |href| {
                        if ((self.active_tab == .dependencies or self.active_tab == .extensionPack) and std.mem.startsWith(u8, href, "minecode-extension-id:")) {
                            const identifier = href["minecode-extension-id:".len..];
                            try self.service.open(identifier);
                        } else if (std.mem.startsWith(u8, href, "#")) {
                            if (layout.anchorElement(href)) |target| self.scroll = @intFromFloat(@max(0, target.top));
                        } else if (std.mem.startsWith(u8, href, "https://") or std.mem.startsWith(u8, href, "http://")) {
                            if (self.opener) |opener| opener.requestOpen(href) catch {};
                        }
                    };
                }
            },
            else => return false,
        }
        self.clampScroll();
        return true;
    }

    fn onKeyDown(context: ?*anyopaque, event: *ui.KeyEvent) void {
        if (event.default_prevented) return;
        const self: *ExtensionEditor = @ptrCast(@alignCast(context.?));
        if (self.handleKey(event) catch false) {
            event.preventDefault();
            event.stopPropagation();
        }
    }

    pub fn mount(self: *ExtensionEditor, parent: *ui.Node) !void {
        if (self.body) |body| {
            if (body.parent != parent) _ = try parent.appendChild(body);
            return;
        }
        const body = try parent.ownerDocument().createElement(.div);
        try body.addEventListener(.{
            .context = self,
            .key_down = onKeyDown,
            .mouse_down = onMouse,
            .mouse_move = onMouse,
            .mouse_up = onMouse,
            .click = onMouse,
            .wheel = onMouse,
        });
        _ = try parent.appendChild(body);
        self.body = body.retain();
    }

    pub fn paint(self: *ExtensionEditor, x: usize, y: usize, w: usize, h: usize) !void {
        if (w == 0 or h == 0) return;
        self.action_origin_x = x;
        self.action_origin_y = y + 3;
        const colors = list.colors(self.palette);
        const bg = if (self.palette) |p| p.colorOr("editor.background", colors.background) else colors.background;
        const fg = if (self.palette) |p| p.colorOr("editor.foreground", colors.foreground) else colors.foreground;
        if (self.width != w) {
            self.selection.clear();
            if (self.layout) |*layout| layout.deinit();
            self.layout = null;
            self.width = w;
            if (self.content) |*content| self.layout = try document.build(self.allocator, content, self.documentWidth() -| 2, self.buildOptions());
            if (self.additional_layout) |*layout| layout.deinit();
            self.additional_layout = null;
            if (self.additionalWidth() > 0) if (self.additional_content) |*content| {
                self.additional_layout = try document.build(self.allocator, content, self.additionalWidth() -| 2, .{ .indent_prefixes = true });
            };
            if (self.additionalWidth() == 0 and self.focus_area == .additional) self.focus_area = .body;
        }
        self.viewport = h -| 7;
        self.clampScroll();
        const body = self.body orelse return;
        try body.setStyle(.{ .position = .absolute, .width = .{ .cells = @floatFromInt(w) }, .height = .{ .cells = @floatFromInt(h) }, .background = bg, .overflow = .hidden });
        body.clearChildren();
        try self.renderDom(body, w, h, fg, bg, colors);
    }

    /// Builds the editor body from the existing header/markdown layout. The
    /// header rows, action bar, tabs, feature column, dividers and document
    /// lines become absolutely positioned nodes in the retained body surface;
    /// the cell geometry (columns, widths, scroll offsets and truncation) is
    /// unchanged. Mouse handling still uses the owner's coordinate formulas.
    fn renderDom(self: *ExtensionEditor, root: *ui.Node, width: usize, height: usize, foreground: ui.Color, background: ui.Color, colors: list.Colors) !void {
        const doc = root.ownerDocument();
        const header_height = @min(height, 6);
        const header = try doc.createElement(.div);
        try header.setStyle(.{
            .position = .absolute,
            .left = .{ .cells = 0 },
            .top = .{ .cells = 0 },
            .width = .{ .cells = @floatFromInt(width) },
            .height = .{ .cells = @floatFromInt(header_height) },
            .overflow = .hidden,
        });
        _ = try root.appendChild(header);

        const strong = TextStyle{ .color = foreground, .bold = true };
        const normal = TextStyle{ .color = foreground };
        const dim = TextStyle{ .color = colors.dim };
        // Upstream marks the focused action button with a `focusBorder`
        // outline. Cell text spans cannot draw an outline, so the terminal
        // uses that color as the focused action's background instead of an
        // underline (which reads as a link decoration).
        const focus_background = if (self.palette) |palette|
            palette.colorOr("focusBorder", .{ .r = 0, .g = 127, .b = 212 })
        else
            ui.Color{ .r = 0, .g = 127, .b = 212 };
        if (self.extension) |extension| {
            _ = try appendEllipsizedText(doc, header, 0, 0, 1, self.iconText(icon_presentation.codicon(codicons.Codicon.extensions, "X")), strong);
            _ = try appendEllipsizedText(doc, header, 2, 0, width -| 2, extension.display_name, strong);
            var info_buffer: [512]u8 = undefined;
            var count_buffer: [32]u8 = undefined;
            var rating_buffer: [32]u8 = undefined;
            const installs = widgets.InstallCountWidget.getInstallLabel(extension, false, &count_buffer);
            const rating = widgets.RatingsWidget.getRatingLabelWith(extension, false, &rating_buffer, if (self.palette) |palette| palette.icons else null);
            const verified = if (extension.publisher_verified) self.iconText(icon_presentation.codicon(codicons.Codicon.verifiedFilled, "✓")) else "";
            const download = if (installs != null) self.iconText(icon_presentation.codicon(codicons.Codicon.cloudDownload, "↓")) else "";
            const info = std.fmt.bufPrint(&info_buffer, "{s}{s}  v{s}  {s}{s}{s}{s}{s}", .{ verified, extension.publisher, extension.version, if (extension.is_pre_release) "Pre-Release" else if (extension.state == .Uninstalled) "Marketplace" else if (extension.is_builtin) "Built-in" else "Installed", download, installs orelse "", if (rating != null) "  " else "", rating orelse "" }) catch extension.publisher;
            if (height > 1) _ = try appendEllipsizedText(doc, header, 1, 1, width -| 1, info, dim);
            if (height > 2) _ = try appendEllipsizedText(doc, header, 1, 2, width -| 1, extension.description, normal);
        } else _ = try appendEllipsizedText(doc, header, 0, 0, width, self.input.base.getName(), strong);

        if (height > 3) {
            const actions_status = try doc.createElement(.div);
            try actions_status.setStyle(.{
                .position = .absolute,
                .left = .{ .cells = 1 },
                .top = .{ .cells = 3 },
                .width = .{ .cells = @floatFromInt(width -| 1) },
                .height = .{ .cells = 1 },
                .overflow = .hidden,
            });
            _ = try header.appendChild(actions_status);
            const action_bar = try doc.createElement(.div);
            try action_bar.setStyle(.{
                .position = .absolute,
                .left = .{ .cells = 0 },
                .top = .{ .cells = 0 },
                .width = .{ .percent = 100 },
                .height = .{ .cells = 1 },
                .overflow = .hidden,
            });
            _ = try actions_status.appendChild(action_bar);
            const action_list = try doc.createElement(.ul);
            try action_list.setAttribute("role", "toolbar");
            try action_list.setStyle(.{
                .display = .flex,
                .flex_direction = .row,
                .align_items = .center,
                .gap = .{ .column = 1 },
                .margin = .all(0),
                .padding = .all(0),
                .width = .{ .percent = 100 },
                .height = .{ .cells = 1 },
                .white_space = .nowrap,
                .overflow = .hidden,
            });
            _ = try action_bar.appendChild(action_list);
            var available: [6]Action = undefined;
            for (self.actions(&available), 0..) |action, i| {
                const action_text = if (action == .manage)
                    self.iconText(icon_presentation.codicon(codicons.Codicon.gear, "⚙"))
                else
                    action.label();
                const focused = self.focus_area == .actions and self.focused_action == i;
                self.action_bindings[i] = .{ .editor = self, .action = action, .index = i };
                self.action_nodes[i] = null;
                const action_item = try doc.createElement(.li);
                try action_item.setAttribute("role", "presentation");
                try action_item.setStyle(.{
                    .display = .block,
                    .flex_shrink = 0,
                    .overflow = .hidden,
                });
                _ = try action_list.appendChild(action_item);
                const button = try doc.createElement(.button);
                try button.setAttribute("type", "button");
                try button.setAttribute("aria-label", action_text);
                try button.setStyle(.{
                    .display = .flex,
                    .align_items = .center,
                    .height = .{ .cells = 1 },
                    .padding = .{ .left = 1, .right = 1 },
                    .white_space = .pre,
                    .overflow = .hidden,
                    .user_select = .none,
                    .pointer = .pointer,
                    .color = colors.selection_foreground,
                    .background = if (focused) focus_background else colors.active_selection,
                });
                try button.setTextContent(action_text);
                try button.addEventListener(.{ .context = &self.action_bindings[i], .click = onActionClick });
                _ = try action_item.appendChild(button);
                self.action_nodes[i] = button;
            }
        }
        if (height > 4) _ = try appendEllipsizedText(doc, header, 1, 4, width -| 1, if (self.service.management_error != null) "Extension management operation failed." else if (self.service.runtimeState(self.input.identifier)) |action| switch (action) {
            .RestartExtensions => "Restart Extensions to apply the change.",
        } else self.status, dim);
        if (height > 5) {
            var col: usize = 1;
            for (self.tabs[0..self.tab_count]) |tab| {
                if (col >= width) break;
                const style = if (tab == self.active_tab) strong else dim;
                _ = try appendEllipsizedText(doc, header, col, 5, width - col, tab.label(), style);
                col += tab.label().len + 2;
            }
        }

        if (height <= 7) return;
        const body = try doc.createElement(.div);
        try body.setStyle(.{
            .position = .absolute,
            .left = .{ .cells = 0 },
            .top = .{ .cells = 7 },
            .width = .{ .cells = @floatFromInt(width) },
            .height = .{ .cells = @floatFromInt(height - 7) },
            .overflow = .hidden,
        });
        _ = try root.appendChild(body);

        const feature_width = self.featureListWidth();
        if (feature_width > 0) {
            for (self.feature_tab.available[0..@min(self.feature_tab.available.len, self.viewport)], 0..) |feature, index| {
                const selected = index == self.feature_tab.selected;
                const focused = selected and self.focus_area == .feature_list;
                const row = try doc.createElement(.div);
                try row.setStyle(.{
                    .position = .absolute,
                    .left = .{ .cells = 0 },
                    .top = .{ .cells = @floatFromInt(index) },
                    .width = .{ .cells = @floatFromInt(feature_width) },
                    .height = .{ .cells = 1 },
                    .overflow = .hidden,
                    // Upstream's list keeps the selected row on
                    // `list.activeSelectionBackground` while the list owns the
                    // focus and falls back to the inactive color otherwise.
                    .background = if (selected)
                        (if (focused) colors.active_selection else colors.inactive_selection)
                    else
                        background,
                });
                _ = try body.appendChild(row);
                _ = try appendEllipsizedText(doc, row, 1, 0, feature_width -| 1, feature.label, .{
                    .color = if (selected) colors.selection_foreground else foreground,
                });
            }
            for (0..self.viewport) |row| try appendGlyph(doc, body, feature_width, row, '│', dim);
        }
        const document_x = if (feature_width > 0) feature_width + 1 else 0;
        if (self.layout) |*layout| {
            try renderSelectedDocumentDom(doc, body, layout, self.scroll, self.viewport, document_x, 0, self.documentWidth(), foreground, colors.dim, if (self.selection_area == .body) &self.selection else &.{}, colors.active_selection);
            // Publish the visible images over their measured inline rectangles.
            try self.appendImageNodes(doc, body, layout, self.scroll, self.viewport, document_x);
        }
        if (self.additional_layout) |*layout| {
            const left = self.bodyWidth();
            for (0..self.viewport) |row| try appendGlyph(doc, body, left, row, '│', dim);
            try renderSelectedDocumentDom(doc, body, layout, self.additional_scroll, self.viewport, left + 1, 0, self.additionalWidth(), foreground, colors.dim, if (self.selection_area == .additional) &self.selection else &.{}, colors.active_selection);
        }
    }

    /// Publishes every displayable README image intersecting the viewport as a
    /// replaced `img` element positioned over its reserved `cols x rows` grid.
    /// The store owns the kitty upload/placement; an unresolved source keeps
    /// the alt text the row projection already laid out.
    fn appendImageNodes(self: *ExtensionEditor, doc: *ui.Document, parent: *ui.Node, layout: *const document.Document, scroll: usize, viewport: usize, left: usize) !void {
        const viewport_end = scroll + viewport;
        for (layout.images) |placement| {
            if (placement.row + placement.rows <= scroll or placement.row >= viewport_end) continue;
            const node = try doc.createElement(.img);
            if (placement.url.len > 0) try node.setAttribute("src", placement.url);
            if (placement.alt.len > 0) try node.setAttribute("alt", placement.alt);
            try node.setStyle(.{
                .position = .absolute,
                .display = .block,
                .left = .{ .cells = @floatFromInt(left + 1 + placement.col) },
                .top = .{ .cells = @floatCast(@as(f64, @floatFromInt(placement.row)) - @as(f64, @floatFromInt(scroll))) },
                .width = .{ .cells = @floatFromInt(placement.cols) },
                .height = .{ .cells = @floatFromInt(placement.rows) },
                .pointer = if (placement.href != null) .pointer else null,
            });
            if (self.images.entryForSrc(placement.url)) |entry| {
                const id = try self.images.ensureUploaded(entry);
                if (id != 0) {
                    try self.images.ensurePlaced(entry, placement.cols, placement.rows);
                    try node.setImage(.{ .image_id = id, .width = placement.cols, .height = placement.rows });
                }
            }
            _ = try parent.appendChild(node);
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

const ActionBinding = struct {
    editor: *ExtensionEditor,
    action: ExtensionEditor.Action,
    index: usize,
};

fn resolveExtensionMarkdownColor(context: *anyopaque, id: []const u8) ?ui.Color {
    const palette: *const theme.ThemeColors = @ptrCast(@alignCast(context));
    return palette.colorOptional(id);
}

/// Mount visible Markdown blocks using the same UI table geometry, inline
/// formatting and selection columns as the file preview.
pub fn renderDocumentDom(doc: *ui.Document, parent: *ui.Node, layout: *const document.Document, scroll: usize, viewport: usize, left: usize, top: usize, width: usize, foreground: ui.Color, dim: ui.Color) !void {
    return renderSelectedDocumentDom(doc, parent, layout, scroll, viewport, left, top, width, foreground, dim, &.{}, .{ .r = 38, .g = 79, .b = 120 });
}

fn renderSelectedDocumentDom(doc: *ui.Document, parent: *ui.Node, layout: *const document.Document, scroll: usize, viewport: usize, left: usize, top: usize, width: usize, foreground: ui.Color, dim: ui.Color, selection: *const ui.text_selection.Projection, selection_color: ui.Color) !void {
    std.debug.assert(parent.ownerDocument() == doc);
    if (width == 0 or viewport == 0) return;
    const start = @min(scroll, layout.rows.len);
    const end = @min(layout.rows.len, start + viewport);
    var renderer: markdown.Dom = .{};
    for (layout.rows[start..end], 0..) |row, index| {
        const row_start = 1 + row.indent;
        if (row_start >= width) continue;
        const available = width -| row_start -| 1;
        const mounted = try renderer.mount(parent, row, row.spans, .{
            .position = .absolute,
            .left = .{ .cells = @floatFromInt(left + row_start) },
            .top = .{ .cells = @floatFromInt(top + index) },
            .width = .{ .cells = @floatFromInt(available) },
            .height = .{ .cells = 1 },
            .white_space = .pre,
            .overflow = .hidden,
            .text_overflow = .ellipsis,
            .text_align = row.text_align,
            .color = foreground,
            .background = row.background,
            .user_select = .text,
        }, dim);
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

/// AdditionalDetailsWidget in extensionEditor.ts. Values come from the same
/// local/gallery inventory as the header; resource links are offered only
/// when the manifest or configured gallery actually exposes them.
pub fn renderAdditionalDetails(allocator: std.mem.Allocator, extension: model.IExtension, remote: ?*const model.IExtension, manifest: std.json.Value, gallery_url: ?[]const u8) ![]u8 {
    var output: std.Io.Writer.Allocating = .init(allocator);
    defer output.deinit();
    const writer = &output.writer;
    if (extension.state == .Installed) {
        try writer.print("### Installation\n\nIdentifier\n`{s}`\n\n", .{extension.identifier});
        if (!extension.is_builtin) try writer.print("Version\n`{s}`\n\n", .{extension.version});
        if (extension.installed_timestamp) |timestamp| try writeDate(writer, "Last Updated", timestamp);
        if (extension.source) |source| {
            if (!std.mem.eql(u8, source, "gallery")) try writer.print("Source\n{s}\n\n", .{if (std.mem.eql(u8, source, "vsix")) "VSIX" else "Local"});
        }
        if (extension.pinned) try writer.writeAll("Auto Update\nPinned version\n\n");
    }
    if (remote != null or extension.state == .Uninstalled) {
        const gallery_extension = remote orelse &extension;
        try writer.writeAll("### Marketplace\n\n");
        if (extension.state == .Uninstalled) try writer.print("Identifier\n`{s}`\n\nVersion\n`{s}`\n\n", .{ extension.identifier, extension.version });
        if (gallery_extension.release_date) |timestamp| try writeDate(writer, "Published", timestamp);
        if (gallery_extension.last_updated) |timestamp| try writeDate(writer, "Last Released", timestamp);
    }
    if (extension.categories.len > 0) {
        try writer.writeAll("### Categories\n\n");
        for (extension.categories) |category| {
            if (std.mem.indexOfAny(u8, category, "<>\r\n\"") != null) continue;
            try writer.print("- [{s}](<minecode-extension-category:{s}>)\n", .{ category, category });
        }
        try writer.writeAll("\n");
    }
    try writer.writeAll("### Resources\n\n");
    const repository = features.property(manifest, "repository");
    const bugs = features.property(manifest, "bugs");
    try writeLink(writer, "Repository", if (repository == .object) features.property(repository, "url") else repository);
    try writeLink(writer, "Issues", if (bugs == .object) features.property(bugs, "url") else bugs);
    try writeLink(writer, "Homepage", features.property(manifest, "homepage"));
    if (extension.publisher_domain) |domain| try writeLink(writer, "Publisher", .{ .string = domain });
    if (gallery_url) |value| {
        const url = std.mem.trimEnd(u8, value, "/");
        if (std.mem.endsWith(u8, url, "/vscode/gallery")) if (std.mem.indexOfScalar(u8, extension.identifier, '.')) |dot| {
            const link = try std.fmt.allocPrint(allocator, "{s}/extension/{s}/{s}", .{ url[0 .. url.len - "/vscode/gallery".len], extension.identifier[0..dot], extension.identifier[dot + 1 ..] });
            defer allocator.free(link);
            try writeLink(writer, "Marketplace", .{ .string = link });
        };
    }
    return output.toOwnedSlice();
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
    try writer.print("{s}\n{d}-{d:0>2}-{d:0>2}\n\n", .{ label, year.year, month.month.numeric(), @as(u8, month.day_index) + 1 });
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
    var control = pane_mod.RegisteredPane.init(pane);
    control.editor_control = pane;
    control.release_input = releaseInput;
    return pane_mod.Tab.initRegisteredPane(opening.view_factory, opening.allocator, opening.io, base, placement.width, placement.height, input.resource, true, control);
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
