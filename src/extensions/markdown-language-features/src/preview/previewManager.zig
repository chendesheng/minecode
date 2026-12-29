// Port of the dynamic and static preview lifecycle from
// extensions/markdown-language-features/src/preview/previewManager.ts.
// The native preview store uses the registered editor-group panes rather
// than VS Code webview panels. The pane owns the source document and scroll
// monitor; this manager owns reveal/reuse, refresh, source navigation and
// active-document/configuration events. Browser webview serialization and
// locked preview settings are not implemented by this terminal adapter.
// Control swaps in a retained tab restore editor focus only when the editor
// part already owned focus, matching upstream resolution not moving focus.
// The extension's `webview/context` actions and the mermaid extension's
// diagram actions are contributed to `MenuId.WebviewContext`; the preview
// surface owns their menu command dispatch.
const std = @import("std");
const reopen = @import("../commands/reopenAsPreview.zig");
const keys = @import("../../../../vs/base/common/keyCodes.zig");
const terminal_markdown_preview = @import("previewTerminal.zig");
const editor_pane = @import("../../../../vs/workbench/browser/parts/editor/editorPane.zig");
const Tab = editor_pane.Tab;
const GroupPane = @import("../../../../vs/workbench/browser/parts/editor/editorGroupView.zig").EditorGroupView(*Tab);
const EditorPart = @import("../../../../vs/workbench/browser/parts/editor/editorPart.zig").EditorPart(GroupPane);
const groups = @import("../../../../vs/workbench/services/editor/common/editorGroupsService.zig");
const EditorInput = @import("../../../../vs/workbench/common/editor/editorInput.zig").EditorInput;
const FileEditorInput = @import("../../../../vs/workbench/contrib/files/browser/editors/fileEditorInputTerminal.zig").FileEditorInput;
const IConfigurationService = @import("../../../../vs/platform/configuration/common/configuration.zig").IConfigurationService;
const ThemeColors = @import("../../../../vs/workbench/browser/themeColors.zig").ThemeColors;
const MarkdownPreviewConfig = @import("previewConfig.zig").MarkdownPreviewConfig;
const IDisposable = @import("../../../../vs/base/common/lifecycle.zig").IDisposable;
const DEFAULT_EDITOR_ASSOCIATION = @import("../../../../vs/workbench/common/editor.zig").DEFAULT_EDITOR_ASSOCIATION;
const resolver_common = @import("../../../../vs/workbench/services/editor/common/editorResolverService.zig");
const contextkey = @import("../../../../vs/platform/contextkey/common/contextkey.zig");
const webview = @import("../../../../vs/workbench/contrib/webview/browser/webview.zig");
const actions_mod = @import("../../../../vs/platform/actions/common/actions.zig");
const menu_service_mod = @import("../../../../vs/platform/actions/common/menuService.zig");
const context_menus = @import("../../../../vs/platform/contextview/browser/contextMenuService.zig");
const commands_mod = @import("../../../../vs/platform/commands/common/commands.zig");

const Expr = contextkey.Expr;
const webview_id_panel: Expr = .{ .Equals = .{ .key = "webviewId", .value = .{ .string = "markdown.preview" } } };
const webview_id_editor: Expr = .{ .Equals = .{ .key = "webviewId", .value = .{ .string = MarkdownPreviewManager.custom_editor_view_type } } };
const markdown_preview_webview: Expr = .{ .Or = @constCast(&[_]*const Expr{ &webview_id_panel, &webview_id_editor }) };
const section_image: Expr = .{ .Equals = .{ .key = "webviewSection", .value = .{ .string = "image" } } };
const section_local_image: Expr = .{ .Equals = .{ .key = "webviewSection", .value = .{ .string = "localImage" } } };
const section_front_matter: Expr = .{ .Equals = .{ .key = "webviewSection", .value = .{ .string = "frontMatter" } } };
const section_mermaid: Expr = .{ .Equals = .{ .key = "webviewSection", .value = .{ .string = "mermaid" } } };
const image_sections: Expr = .{ .Or = @constCast(&[_]*const Expr{ &section_image, &section_local_image }) };
const copy_image_when: Expr = .{ .And = @constCast(&[_]*const Expr{ &markdown_preview_webview, &image_sections }) };
const open_image_when: Expr = .{ .And = @constCast(&[_]*const Expr{ &markdown_preview_webview, &section_local_image }) };
const open_front_matter_when: Expr = .{ .And = @constCast(&[_]*const Expr{ &markdown_preview_webview, &section_front_matter }) };
const mermaid_menu_when: Expr = .{ .And = @constCast(&[_]*const Expr{ &markdown_preview_webview, &section_mermaid }) };
const not_mermaid_error: Expr = .{ .Not = "mermaidError" };
const mermaid_webview: Expr = .{ .Or = @constCast(&[_]*const Expr{
    &.{ .Equals = .{ .key = "webviewId", .value = .{ .string = "vscode.mermaid-markdown-features.chatOutputItem" } } },
    &.{ .Equals = .{ .key = "webviewId", .value = .{ .string = "vscode.mermaid-markdown-features.preview" } } },
}) };
const reset_mermaid_zoom_when: Expr = .{ .And = @constCast(&[_]*const Expr{ &not_mermaid_error, &mermaid_webview }) };
const copy_image_menus = [_]actions_mod.MenuRegistration{.{ .id = actions_mod.menu_ids.WebviewContext, .when = &copy_image_when }};
const open_image_menus = [_]actions_mod.MenuRegistration{.{ .id = actions_mod.menu_ids.WebviewContext, .when = &open_image_when }};
const open_front_matter_menus = [_]actions_mod.MenuRegistration{.{ .id = actions_mod.menu_ids.WebviewContext, .when = &open_front_matter_when }};
const open_diagram_menus = [_]actions_mod.MenuRegistration{.{ .id = actions_mod.menu_ids.WebviewContext, .when = &mermaid_menu_when, .group = "navigation", .order = 1 }};
const copy_diagram_menus = [_]actions_mod.MenuRegistration{.{ .id = actions_mod.menu_ids.WebviewContext, .when = &mermaid_menu_when, .group = "navigation", .order = 2 }};
const reset_zoom_menus = [_]actions_mod.MenuRegistration{.{ .id = actions_mod.menu_ids.WebviewContext, .when = &reset_mermaid_zoom_when, .group = "navigation", .order = 3 }};

// Action descriptors borrow this rule until the workbench registers them.
const preview_side_bindings = [_]@import("../../../../vs/platform/keybinding/common/keybindingsRegistry.zig").IKeybindingRule{.{
    .weight = 200,
    .when = &reopen.source_focus,
    .bindings = .{ .primary = keys.KeyChord(keys.KeyMod.CtrlCmd | @backingInt(keys.KeyCode.KeyK), @backingInt(keys.KeyCode.KeyV)) },
}};

pub const MarkdownPreviewManager = struct {
    pub const custom_editor_view_type = "vscode.markdown.preview.editor";
    pub const custom_editor_display_name = "Markdown Preview";
    pub const custom_editor_glob = "*.{md,mkd,mkdn,mdwn,mdown,markdown,markdn,mdtxt,mdtext,litcoffee,ron,ronn,workbook}";

    allocator: std.mem.Allocator,
    part: *EditorPart,
    configuration: IConfigurationService,
    theme_palette: *const ?*ThemeColors,
    copy_host: GroupPane.CopyEditorHost,
    link_host: @import("preview.zig").Host,
    clipboard: @import("../../../../vs/platform/clipboard/common/clipboardService.zig").IClipboardService,
    statusbar: *const @import("../../../../vs/workbench/services/statusbar/browser/statusbar.zig").IStatusbarService,
    layout: *const @import("../../../../vs/workbench/services/layout/browser/layoutService.zig").IWorkbenchLayoutService,
    menu_service: ?*menu_service_mod.MenuService = null,
    context_menu: ?context_menus.IContextMenuService = null,
    custom_editor: IDisposable = .none,
    context_keys: ?*contextkey.ContextKeyService = null,
    find_enabled_key: ?contextkey.IContextKey = null,
    find_visible_key: ?contextkey.IContextKey = null,
    find_focused_key: ?contextkey.IContextKey = null,
    syncing_find: bool = false,
    active_editor_listener: ?usize = null,
    visible_editor_listener: ?usize = null,
    configuration_listener: ?@import("../../../../vs/base/common/event.zig").SignalSubscription = null,

    pub fn reportLinkError(self: *MarkdownPreviewManager, err: anyerror) void {
        var buffer: [256]u8 = undefined;
        self.statusbar.showHint(std.fmt.bufPrint(&buffer, "Cannot open link: {s}", .{@errorName(err)}) catch return);
    }

    // extension.shared.ts subscribes once and lets each preview compare
    // settings for its own resource, including changes to folder overrides.
    fn onConfigurationChanged(_: @import("../../../../vs/platform/configuration/common/configuration.zig").Change, self: *MarkdownPreviewManager) !void {
        self.updateConfiguration();
    }

    pub fn registerListeners(self: *MarkdownPreviewManager) !void {
        if (self.context_keys) |context_keys| {
            const service = context_keys.interface();
            self.find_enabled_key = try service.createKey(webview.KEYBINDING_CONTEXT_WEBVIEW_FIND_WIDGET_ENABLED, .{ .boolean = false });
            self.find_visible_key = try service.createKey(webview.KEYBINDING_CONTEXT_WEBVIEW_FIND_WIDGET_VISIBLE, .{ .boolean = false });
            self.find_focused_key = try service.createKey(webview.KEYBINDING_CONTEXT_WEBVIEW_FIND_WIDGET_FOCUSED, .{ .boolean = false });
        }
        self.active_editor_listener = try self.part.service.on_did_active_editor_change.listen(self, onDidChangeActiveTextEditor);
        errdefer {
            self.part.service.on_did_active_editor_change.unlisten(self.active_editor_listener.?);
            self.active_editor_listener = null;
        }
        self.visible_editor_listener = try self.part.service.on_did_visible_editors_change.listen(self, onDidMountTextEditor);
        self.syncFindContextKeys();
    }

    pub fn deinit(self: *MarkdownPreviewManager) void {
        self.custom_editor.dispose();
        self.custom_editor = .none;
        if (self.configuration_listener) |listener| listener.dispose();
        self.configuration_listener = null;
        if (self.visible_editor_listener) |id| self.part.service.on_did_visible_editors_change.unlisten(id);
        self.visible_editor_listener = null;
        if (self.active_editor_listener) |listener| self.part.service.on_did_active_editor_change.unlisten(listener);
        self.active_editor_listener = null;
        self.setFindContextKeys(false, false, false);
    }

    pub fn onFindStateChanged(context: *anyopaque) void {
        const self: *MarkdownPreviewManager = @ptrCast(@alignCast(context));
        self.syncFindContextKeys();
    }

    fn setFindKey(key: ?contextkey.IContextKey, value: bool) void {
        if (key) |handle| handle.set(.{ .boolean = value });
    }

    fn setFindContextKeys(self: *MarkdownPreviewManager, enabled: bool, visible: bool, focused: bool) void {
        setFindKey(self.find_enabled_key, enabled);
        setFindKey(self.find_visible_key, visible);
        setFindKey(self.find_focused_key, focused);
    }

    pub fn syncFindContextKeys(self: *MarkdownPreviewManager) void {
        if (self.syncing_find) return;
        self.syncing_find = true;
        defer self.syncing_find = false;
        const active_pane = self.part.activeView();
        const active_tab = if (active_pane) |pane| pane.activeTab() else null;
        for (self.part.group_views.items) |pane| {
            for (pane.tabs.items) |tab| {
                if (tab == active_tab) continue;
                const preview = terminal_markdown_preview.fromTab(tab) orelse continue;
                preview.suspendFind();
            }
        }
        const active_preview = if (active_tab) |tab| terminal_markdown_preview.fromTab(tab) else null;
        if (active_preview) |preview| {
            self.setFindContextKeys(
                preview.find_widget != null,
                preview.findWidgetVisible(),
                preview.findWidgetFocused(),
            );
        } else {
            self.setFindContextKeys(false, false, false);
        }
    }

    fn action(self: *MarkdownPreviewManager, id: []const u8, title: []const u8, comptime handler: fn (*anyopaque) anyerror!void) @import("../../../../vs/platform/actions/common/actions.zig").Action2 {
        return .{
            .command = .{ .id = id, .title = title, .category = "Markdown" },
            .f1 = true,
            .context = self,
            .run_fn = struct {
                fn run(context: *anyopaque, _: @import("../../../../vs/platform/instantiation/common/instantiation.zig").ServicesAccessor) !void {
                    try handler(context);
                }
            }.run,
        };
    }

    fn webviewAction(self: *MarkdownPreviewManager, id: []const u8, title: []const u8, category: ?[]const u8, menus: []const actions_mod.MenuRegistration, comptime handler: fn (*anyopaque) anyerror!void) actions_mod.Action2 {
        return .{
            .command = .{ .id = id, .title = title, .category = category },
            .f1 = false,
            .menus = menus,
            .context = self,
            .run_fn = struct {
                fn run(context: *anyopaque, _: @import("../../../../vs/platform/instantiation/common/instantiation.zig").ServicesAccessor) !void {
                    try handler(context);
                }
            }.run,
        };
    }

    fn scrollAction(self: *MarkdownPreviewManager, comptime movement: terminal_markdown_preview.MarkdownPreview.Movement, title: []const u8) actions_mod.Action2 {
        return .{
            .command = .{ .id = "markdown.preview." ++ @tagName(movement), .title = title, .category = "Markdown" },
            .context = self,
            .run_fn = struct {
                fn run(context: *anyopaque, accessor: @import("../../../../vs/platform/instantiation/common/instantiation.zig").ServicesAccessor) !void {
                    const manager: *MarkdownPreviewManager = @ptrCast(@alignCast(context));
                    const group = manager.part.activeView() orelse return;
                    const preview = terminal_markdown_preview.fromTab(group.activeTab() orelse return) orelse return;
                    preview.navigate(movement, try editor_pane.previewScrollCount(accessor));
                }
            }.run,
        };
    }

    pub fn actionDescriptors(self: *MarkdownPreviewManager) [21]actions_mod.Action2 {
        const menu_ids = @import("../../../../vs/platform/actions/common/actions.zig").menu_ids;
        var source = self.action("markdown.showSource", "Show Source", commandShowMarkdownSource);
        source.command.icon = "file-code";
        source.menus = &.{.{ .id = menu_ids.EditorTitle, .when = &reopen.panel_title, .group = "navigation", .order = 3 }};
        var side = self.action("markdown.showPreviewToSide", "Open Preview to the Side", commandShowMarkdownPreview);
        side.command.icon = "open-preview";
        side.menus = &.{.{
            .id = menu_ids.EditorTitle,
            .when = &reopen.side_title,
            .group = "navigation",
            .order = 1,
            .alt = .{ .id = "markdown.showPreview", .title = "Open Preview", .category = "Markdown" },
        }};
        side.keybindings = &preview_side_bindings;
        const editor_actions = reopen.descriptors(self);
        return .{
            source,
            self.action("markdown.showPreview", "Open Preview", commandOpenMarkdownPreview),
            side,
            editor_actions[0],
            editor_actions[1],
            editor_actions[2],
            self.scrollAction(.scrollUp, "Scroll Up"),
            self.scrollAction(.scrollDown, "Scroll Down"),
            self.scrollAction(.halfPageUp, "Scroll Half Page Up"),
            self.scrollAction(.halfPageDown, "Scroll Half Page Down"),
            self.scrollAction(.pageUp, "Page Up"),
            self.scrollAction(.pageDown, "Page Down"),
            self.scrollAction(.scrollToTop, "Scroll to Top"),
            self.scrollAction(.scrollToBottom, "Scroll to Bottom"),
            self.action("markdown.preview.refresh", "Refresh Preview", commandRefreshMarkdownPreview),
            self.webviewAction("_markdown.copyImage", "Copy Image", "Markdown", &copy_image_menus, commandCopyImage),
            self.webviewAction("_markdown.openImage", "Open Image", "Markdown", &open_image_menus, commandOpenImage),
            self.webviewAction("_markdown.openFrontMatterSettings", "Configure Frontmatter Visibility", "Markdown", &open_front_matter_menus, commandOpenFrontMatterSettings),
            self.webviewAction("_mermaid-markdown.openInEditor", "Open Diagram in Editor", null, &open_diagram_menus, commandNoop),
            self.webviewAction("_mermaid-markdown.copySource", "Copy Diagram Source", null, &copy_diagram_menus, commandNoop),
            self.webviewAction("_mermaid-markdown.resetPanZoom", "Reset Pan and Zoom", null, &reset_zoom_menus, commandNoop),
        };
    }

    fn focusPane(pane: *GroupPane) !void {
        if (pane.activeTab()) |tab| try tab.ensureControllers();
        pane.focus();
    }

    pub fn getConfiguration(self: *MarkdownPreviewManager, resource: []const u8) MarkdownPreviewConfig {
        return MarkdownPreviewConfig.load(self.configuration, resource);
    }

    pub fn updateConfiguration(self: *MarkdownPreviewManager) void {
        for (self.part.group_views.items) |pane| {
            for (pane.tabs.items) |tab| {
                const preview = terminal_markdown_preview.fromTab(tab) orelse continue;
                const config = self.getConfiguration(preview.source_document.path);
                if (MarkdownPreviewConfig.eql(preview.options, config)) continue;
                preview.setConfig(config);
                preview.refresh(true);
            }
        }
    }

    pub fn registerCustomEditor(self: *MarkdownPreviewManager, resolver: resolver_common.IEditorResolverService) !void {
        if (self.configuration.on_did_change_configuration) |event| {
            self.configuration_listener = try event.listenDisposable(self, onConfigurationChanged);
        }
        errdefer {
            if (self.configuration_listener) |listener| listener.dispose();
            self.configuration_listener = null;
        }
        self.custom_editor = try resolver.registerEditor(custom_editor_glob, .{
            .id = custom_editor_view_type,
            .label = custom_editor_display_name,
            .detail = DEFAULT_EDITOR_ASSOCIATION.provider_display_name,
            .priority = resolver_common.toRegisteredEditorPriorityInfo(.option),
        }, .{ .context = self, .resolve_custom_text_editor = resolveCustomTextEditor }, false);
    }

    pub fn resolveCustomTextEditor(context: ?*anyopaque, group_id: @import("../../../../vs/workbench/common/editor.zig").GroupIdentifier, input: *EditorInput, preview: bool) !void {
        const self: *MarkdownPreviewManager = @ptrCast(@alignCast(context orelse return));
        const group = self.part.service.getGroup(group_id) orelse return;
        const pane = self.part.viewForGroup(group) orelse return;
        try self.setPreviewMode(pane, pane.tabForInput(input) orelse return, preview);
    }

    pub fn setPreviewMode(self: *MarkdownPreviewManager, pane: *GroupPane, tab: *Tab, preview: bool) !void {
        if (tab.markdown_panel != null) return;
        const active_preview = tab.markdown_preview != null;
        if (active_preview == preview) return;
        if (preview and !tab.isMarkdown()) return;
        // Upstream resolves the custom editor without focusing it; focus only
        // stays in the editor when the editor part already owned focus before
        // the control changed (for example toggling preview from the editor).
        const restore_focus = pane == self.part.activeView() and pane.activeTab() == tab and self.layout.hasFocus(.editor);
        tab.setImageRuntime(self.copy_host.images);
        tab.setAsyncIo(self.copy_host.async_io);
        try terminal_markdown_preview.toggleMarkdownEditor(self, tab, self.getConfiguration(tab.editor.document.path), self.theme_palette.*);
        pane.layout();
        try pane.onDidChangePaneControl(tab);
        if (restore_focus) self.layout.focusPart(.editor);
        self.syncFindContextKeys();
    }

    pub fn togglePreview(self: *MarkdownPreviewManager, pane: *GroupPane) !void {
        const tab = pane.activeTab() orelse return;
        if (tab.markdown_panel != null) return;
        if (!tab.isMarkdown()) {
            tab.editor.setMessage("Markdown preview is available for Markdown files only.", .{});
            return;
        }
        try self.setPreviewMode(pane, tab, tab.markdown_preview == null);
    }

    fn onDidMountTextEditor(_: void, self: *MarkdownPreviewManager) anyerror!void {
        self.syncFindContextKeys();
        const pane = self.part.activeView() orelse return;
        try onDidChangeActiveTextEditor(pane.activeEditor(), self);
    }

    fn onDidChangeActiveTextEditor(active_input: ?*EditorInput, self: *MarkdownPreviewManager) anyerror!void {
        self.syncFindContextKeys();
        const input = active_input orelse return;
        if (!std.mem.eql(u8, input.type_id, FileEditorInput.TYPE_ID)) return;
        const source: *FileEditorInput = @ptrCast(@alignCast(input.impl orelse return));
        if (!Tab.isMarkdownLanguage(source.document.model.getLanguageId())) return;
        const active_pane = self.part.activeView() orelse return;
        const source_tab = active_pane.tabForInput(input) orelse return;
        for (self.part.group_views.items) |pane| {
            for (pane.tabs.items) |tab| {
                if (tab.markdown_panel != null) try terminal_markdown_preview.updateMarkdownPanel(tab, source, source_tab.editor);
            }
        }
        self.syncFindContextKeys();
    }

    pub fn openDynamicPreview(self: *MarkdownPreviewManager, beside: bool) !void {
        const pane = self.part.activeView() orelse return;
        const tab = pane.activeTab() orelse return;
        if (!tab.isMarkdown() or tab.markdown_preview != null) return;
        const source = tab.file_input orelse return;
        const direction = groups.preferredSideBySideGroupDirection(self.configuration);
        self.part.setMaximizedGroup(null);
        if (beside) self.layout.layout();
        const adjacent = if (beside) try self.part.findGroup(.{ .direction = direction }, pane, false) else pane;
        const target = adjacent orelse try self.part.splitGroup(pane, if (direction == .DOWN) .vertical else .horizontal, false);
        errdefer if (adjacent == null and target.isEmpty()) {
            _ = self.part.collapseView(target);
        };
        // An unlocked dynamic preview matches by destination group. Repeated
        // opens reveal the same panel even when the Markdown resource changes.
        for (target.tabs.items) |existing| {
            if (existing.markdown_panel == null) continue;
            try terminal_markdown_preview.updateMarkdownPanel(existing, source, tab.editor);
            try target.activateTab(existing);
            try focusPane(target);
            self.syncFindContextKeys();
            return;
        }
        const preview = try terminal_markdown_preview.initMarkdownPanel(self, self.copy_host.view_factory, self.allocator, source, tab.editor, pane.group, self.getConfiguration(source.document.path), self.theme_palette.*, self.copy_host.images, self.copy_host.async_io, self.copy_host.window);
        {
            errdefer preview.deinit();
            try target.tabs.ensureUnusedCapacity(target.allocator, 1);
            _ = try target.group.model.openEditor(preview.input, .{ .pinned = true, .active = true });
            try target.addTab(preview);
        }
        try focusPane(target);
        self.syncFindContextKeys();
    }

    pub fn handlePreviewClick(self: *MarkdownPreviewManager, tab: *Tab, click: terminal_markdown_preview.Click) !void {
        switch (click) {
            .open_link => |href| try @import("preview.zig").openLink(self, tab, href),
            .show_source => |line| {
                try self.showSource();
                const pane = self.part.activeView() orelse return;
                const source = pane.activeTab() orelse return;
                try source.editor.setSelection(@import("../../../../vs/editor/common/core/range.zig").Range.init(line, 1, line, 1));
                _ = source.editor.revealLine(line, .CenterIfOutsideViewport);
            },
        }
    }

    pub fn showSource(self: *MarkdownPreviewManager) !void {
        const pane = self.part.activeView() orelse return;
        const active = pane.activeTab() orelse return;
        const panel = active.markdown_panel orelse {
            if (active.markdown_preview != null) try self.togglePreview(pane);
            return;
        };
        const target = if (self.part.service.getGroup(panel.source_group)) |group| self.part.viewForGroup(group).? else pane;
        if (target.group.model.findEditor(&panel.source.base, .{})) |match| {
            const source = target.tabForInput(match.editor) orelse return error.EditorNotFound;
            try target.activateTab(source);
            if (source.markdown_preview != null) try self.togglePreview(target);
        } else {
            // showTextDocument may reopen a source whose tab was closed.
            // Reuse the live document, including its unsaved text and undo.
            const input = try panel.source.copyInput();
            const source = blk: {
                errdefer input.deinit();
                const size = target.contentDimensions();
                const editor = try @TypeOf(active.editor.*).createViewFromDocument(input.document, size.width, size.height, .{ .reserve_scrollbar = true });
                errdefer {
                    editor.deinit();
                    self.allocator.destroy(editor);
                }
                break :blk try Tab.initFromInput(self.copy_host.view_factory, self.allocator, input, editor);
            };
            errdefer source.deinit();
            try target.tabs.ensureUnusedCapacity(target.allocator, 1);
            _ = try target.group.model.openEditor(&input.base, .{ .active = true, .pinned = true });
            errdefer _ = target.group.model.closeEditor(&input.base, .UNKNOWN, true) catch {};
            try target.finishCopiedEditor(source, self.copy_host, null);
        }
        try focusPane(target);
    }

    pub fn refresh(self: *MarkdownPreviewManager) void {
        for (self.part.group_views.items) |pane| {
            for (pane.tabs.items) |tab| if (terminal_markdown_preview.fromTab(tab)) |preview| preview.refresh(true);
        }
    }

    fn commandShowMarkdownSource(context: *anyopaque) anyerror!void {
        const self: *MarkdownPreviewManager = @ptrCast(@alignCast(context));
        try self.showSource();
    }

    fn commandOpenMarkdownPreview(context: *anyopaque) anyerror!void {
        const self: *MarkdownPreviewManager = @ptrCast(@alignCast(context));
        try self.openDynamicPreview(false);
    }

    fn commandShowMarkdownPreview(context: *anyopaque) anyerror!void {
        const self: *MarkdownPreviewManager = @ptrCast(@alignCast(context));
        try self.openDynamicPreview(true);
    }

    fn commandRefreshMarkdownPreview(context: *anyopaque) anyerror!void {
        const self: *MarkdownPreviewManager = @ptrCast(@alignCast(context));
        self.refresh();
    }

    fn commandCopyImage(_: *anyopaque) anyerror!void {}
    fn commandOpenImage(_: *anyopaque) anyerror!void {}
    fn commandNoop(_: *anyopaque) anyerror!void {}

    fn commandOpenFrontMatterSettings(context: *anyopaque) anyerror!void {
        const self: *MarkdownPreviewManager = @ptrCast(@alignCast(context));
        var query: []const u8 = "@id:markdown.preview.frontMatter";
        _ = try self.link_host.commands.executeWithArgument("workbench.action.openSettings", commands_mod.CommandArgument.from([]const u8, &query));
    }
};
