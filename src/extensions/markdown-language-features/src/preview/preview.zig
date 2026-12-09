// Port of the openLink message in preview-src/index.ts and
// extensions/markdown-language-features/src/preview/preview.ts.
// The terminal preview owns cancellation across link and model resolution.
const std = @import("std");
const language = @import("../../../../vs/workbench/services/language/common/markdownLanguageClient.zig");
const models = @import("../../../../vs/editor/common/services/resolverService.zig");
const TextModelResolverService = @import("../../../../vs/workbench/services/textmodelResolver/common/textModelResolverService.zig").TextModelResolverService;
const terminal = @import("../../../../vs/workbench/contrib/markdown/browser/markdownPreview.zig");
const pane_mod = @import("../../../../vs/workbench/browser/parts/editor/editorPane.zig");
const FileEditorInput = @import("../../../../vs/workbench/common/editor/fileEditorInput.zig").FileEditorInput;
const editors = @import("../../../../vs/workbench/services/editor/common/editorService.zig");
const EditorService = @import("../../../../vs/workbench/services/editor/browser/editorService.zig").EditorService;
const commands = @import("../../../../vs/platform/commands/common/commands.zig");
const Manager = @import("previewManager.zig").MarkdownPreviewManager;
const links = @import("../util/openDocumentLink.zig");
const markdown_path = @import("../../../../vs/workbench/services/language/common/markdownLanguageService/vscode-markdown-languageservice/src/util/path.zig");
const std_uri = @import("../../../../vs/base/common/stdUri.zig");

pub const Host = struct {
    context: *anyopaque,
    get_client: *const fn (*anyopaque) anyerror!*language.Client,
    open_external: *const fn (*anyopaque, []const u8) anyerror!void,
    commands: *commands.CommandRegistry,
    models: models.ITextModelService,
    editors: *const editors.IEditorService,
};

pub fn openLink(manager: *Manager, tab: *pane_mod.Tab, href: []const u8) !void {
    const preview = terminal.fromTab(tab) orelse return;
    if (preview.pending_link) |pending| {
        preview.pending_link = null;
        pending.dispose();
    }
    var scratch = std.heap.ArenaAllocator.init(manager.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    if (std.mem.startsWith(u8, href, "#")) {
        _ = preview.scrollToAnchor(links.decodeUriComponent(arena, href[1..]) catch href[1..]);
        return;
    }
    if (try links.getAbsoluteUri(arena, href) != null) {
        if (@import("../../../../vs/platform/opener/common/opener.zig").isExternalLink(href))
            try manager.link_host.open_external(manager.link_host.context, href);
        return;
    }
    const client = try manager.link_host.get_client(manager.link_host.context);
    const source = try std_uri.encodedResource(arena, preview.source_document.model.uri());
    const request = try manager.allocator.create(Pending);
    errdefer manager.allocator.destroy(request);
    request.* = .{ .manager = manager, .tab = tab, .preview = preview, .client = client, .arena = .init(manager.allocator) };
    request.link_request = try client.resolveLinkTarget(source, href, .{ .context = request, .complete = Pending.linkResolved });
    preview.pending_link = .{ .context = request, .disposeFn = Pending.cancel };
}

const Pending = struct {
    manager: *Manager,
    tab: *pane_mod.Tab,
    preview: *terminal.MarkdownPreview,
    client: *language.Client,
    arena: std.heap.ArenaAllocator,
    link_request: ?u32 = null,
    model_request: ?models.ModelReferenceRequest = null,
    path: []const u8 = "",
    fragment: []const u8 = "",
    options: editors.OpenOptions = .{},

    fn cancel(context: *anyopaque) void {
        const self: *Pending = @ptrCast(@alignCast(context));
        if (self.link_request) |id| self.client.cancel(id);
        if (self.model_request) |request| request.cancel();
        self.destroy();
    }

    fn destroy(self: *Pending) void {
        self.arena.deinit();
        self.manager.allocator.destroy(self);
    }

    fn reportError(self: *Pending, err: anyerror) void {
        const pane = self.manager.part.activeView() orelse return;
        if (pane.activeTab()) |tab| tab.editor.setMessage("Cannot open link: {s}", .{@errorName(err)});
    }

    fn setting(self: *Pending, key: []const u8, value: []const u8) bool {
        const configuration = self.manager.configuration.* orelse return false;
        const setting_value = configuration.getValue(key, .{ .resource = self.preview.source_document.path }) orelse return false;
        return setting_value.* == .string and std.mem.eql(u8, setting_value.string, value);
    }

    fn linkResolved(context: *anyopaque, target: ?language.ResolvedLink) void {
        const self: *Pending = @ptrCast(@alignCast(context));
        self.link_request = null;
        // Opening an editor can synchronously replace and dispose the preview.
        self.preview.pending_link = null;
        defer if (self.model_request == null) self.destroy();
        self.follow(target orelse return) catch |err| self.reportError(err);
    }

    fn follow(self: *Pending, target: language.ResolvedLink) !void {
        const arena = self.arena.allocator();
        self.path = try arena.dupe(u8, target.path);
        self.fragment = try arena.dupe(u8, target.fragment);
        const resource = std.Uri{ .scheme = "file", .path = .{ .raw = self.path } };
        if (target.folder) {
            _ = try self.manager.link_host.commands.executeWithArgument("revealInExplorer", commands.CommandArgument.from(std.Uri, &resource));
            return;
        }
        if (target.selection) |range| editors.applyTextEditorSelection(&self.options, .{
            .start_line_number = range.start.line + 1,
            .start_column = range.start.character + 1,
            .end_line_number = range.end.line + 1,
            .end_column = range.end.character + 1,
        });
        if (self.setting("markdown.preview.openMarkdownLinks", "inEditor")) return self.openInEditor();
        self.model_request = try self.manager.link_host.models.createModelReference(resource, .{ .context = self, .complete = modelResolved });
        self.preview.pending_link = .{ .context = self, .disposeFn = cancel };
    }

    fn modelResolved(context: *anyopaque, result: models.ModelReferenceResult) void {
        const self: *Pending = @ptrCast(@alignCast(context));
        self.model_request = null;
        self.preview.pending_link = null;
        defer self.destroy();
        self.openTarget(result) catch |err| self.reportError(err);
    }

    fn openTarget(self: *Pending, result: models.ModelReferenceResult) !void {
        var reference = switch (result) {
            .resolved => |ref| ref,
            .failure => return self.openInEditor(),
        };
        defer reference.dispose();
        if (!pane_mod.Tab.isMarkdownLanguage(reference.object.getLanguageId())) return self.openInEditor();
        const service = EditorService{ .part = self.manager.part };
        const source = service.findOpenFileTab(self.preview.source_document.io, self.path);
        const target = if (self.tab.markdown_panel != null) blk: {
            const input = if (source) |tab| tab.file_input.?.retain() else try FileEditorInput.init(self.manager.allocator, TextModelResolverService.documentOf(reference));
            defer input.deinit();
            try terminal.updateMarkdownPanel(self.tab, input, if (source) |tab| tab.editor else null);
            break :blk self.tab;
        } else blk: {
            const pane = self.manager.part.activeView() orelse return;
            if (pane.activeTab() != self.tab) return;
            // An explicit webview column wins over revealing a source already
            // open in another group. Share its document with the new view.
            if (source) |existing| {
                const local = try pane.copyEditor(existing, .{ .active = true, .pinned = true }, self.manager.copy_host);
                try pane.activateTab(local);
                try self.manager.setPreviewMode(pane, local, true);
                break :blk local;
            }
            // The reference already pins the resolved text, so openWith can
            // mount the custom editor in the current group without a disk read.
            try self.manager.link_host.editors.openEditor(self.path, .{ .override_editor_id = Manager.custom_editor_view_type });
            break :blk pane.activeTab() orelse return;
        };
        if (terminal.fromTab(target)) |preview| {
            if (self.fragment.len > 0) _ = preview.scrollToAnchor(self.fragment);
        }
    }

    fn openInEditor(self: *Pending) !void {
        // MdLinkOpener first reveals an existing text tab, then applies
        // markdown.links.openLocation for resources without an editor.
        const pane = self.manager.part.activeView() orelse return;
        if (pane.activeTab() != self.tab) return;
        const service = EditorService{ .part = self.manager.part };
        var beside = self.setting("markdown.links.openLocation", "beside");
        if (self.setting("markdown.preview.openMarkdownLinks", "inEditor") and
            markdown_path.looksLikeMarkdownFilePath(&.{}, self.path))
            self.options.override_editor_id = "default";
        if (service.findOpenFileTab(self.preview.source_document.io, self.path)) |existing| {
            beside = false;
            if (existing.markdown_preview != null) self.options.override_editor_id = "default";
        }
        try self.manager.link_host.editors.requestOpenEditor(self.path, self.options, if (beside) .side else .active);
    }
};
