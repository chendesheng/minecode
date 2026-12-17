// Port of the editor pane and Action2 registration in
// `src/vs/workbench/contrib/multiDiffEditor/browser/multiDiffEditor.contribution.ts`.
const CommandRegistry = @import("../../../browser/commands.zig").CommandRegistry;
const InstantiationService = @import("../../../../platform/instantiation/common/instantiationService.zig").InstantiationService;

pub fn registerActions(commands: *CommandRegistry, instantiation: *InstantiationService) !void {
    for (@import("actions.zig").editor_actions) |action| try commands.registerAction(instantiation, action);
    try commands.registerAction(instantiation, @import("scmMultiDiffSourceResolver.zig").OpenScmGroupAction.action);
}

const std = @import("std");
const editor_mod = @import("../../../../editor/browser/widget/codeEditor/codeEditorWidgetTerminal.zig");
const Editor = editor_mod.Editor;
const FileEditorInput = @import("../../../common/editor.zig").IFileEditorInput;
const TextModelResolverService = @import("../../../services/textmodelResolver/common/textModelResolverService.zig").TextModelResolverService;
const editor_pane = @import("../../../browser/parts/editor/editorPane.zig");
const Tab = editor_pane.Tab;
const GroupView = @import("../../../browser/parts/editor/editorGroupView.zig").EditorGroupView(*Tab);
const text_diff_editor_mod = @import("../../../browser/parts/editor/textDiffEditor.zig");
const IConfigurationService = @import("../../../../platform/configuration/common/configuration.zig").IConfigurationService;
const FileIconThemeData = @import("../../../services/themes/browser/fileIconThemeData.zig").FileIconThemeData;
const GroupIdentifier = @import("../../../common/editor.zig").GroupIdentifier;

const multi_diff_input = @import("multiDiffEditorInput.zig");
const multi_source = @import("multiDiffSourceResolverService.zig");
const multi_editor = @import("multiDiffEditor.zig");
const service = @import("../../../services/editor/browser/editorService.zig");
const EditorService = service.EditorService;
const registry = @import("../../../browser/parts/editor/editorPaneRegistry.zig");
const BaseInput = @import("../../../common/editor/editorInput.zig").EditorInput;

pub const MultiDiffEditorOpening = struct {
    opening: *service.EditorOpening,
    next_multi_diff_source: usize = 0,
    context: multi_editor.MultiDiffContext = .{},
    services: struct {
        configuration: ?*const IConfigurationService,
        file_icons: *const FileIconThemeData = &.{},
        resolver: multi_source.IMultiDiffSourceResolverService,
        storage: ?*const @import("../../../../platform/storage/common/storage.zig").IStorageService = null,
        workspace: ?*@import("../../../services/workspaces/common/workspaceContextService.zig").WorkspaceContextService = null,
        lists: ?*@import("../../../../platform/list/browser/listService.zig").ListService = null,
        menus: ?*@import("../../../../platform/actions/common/menuService.zig").MenuService = null,
        context_keys: ?*const @import("../../../../platform/contextkey/common/contextkey.zig").IContextKeyService = null,
        context_menu: ?*const @import("../../../../platform/contextview/browser/contextMenuService.zig").IContextMenuService = null,
    },

    pub fn interface(self: *MultiDiffEditorOpening) service.MultiDiffOpening {
        return .{ .context = self, .open_source = openSource, .open_resources = openResources, .bind_restored = bindRestored };
    }

    fn get(context: *anyopaque) *MultiDiffEditorOpening {
        return @ptrCast(@alignCast(context));
    }
    fn openSource(context: *anyopaque, source_uri: []const u8, label: []const u8) !void {
        const self = get(context);
        const services = self.services;
        try self.openMultiDiffSource(if (services.configuration) |configuration| configuration.* else null, services.resolver, source_uri, label);
    }
    fn openResources(context: *anyopaque, input: @import("../../../common/editor.zig").IResourceMultiDiffEditorInput) !void {
        return get(context).openMultiDiffResources(input);
    }
    fn bindRestored(context: *anyopaque, tab: *Tab) !void {
        const self = get(context);
        const services = self.services;
        const input = multi_diff_input.MultiDiffEditorInput.is(tab.input) orelse return error.InvalidEditorInput;
        try self.bindMultiDiffInput(input, if (services.configuration) |configuration| configuration.* else null, services.resolver);
    }

    pub fn register(self: *MultiDiffEditorOpening, panes: *registry.Registry, editors: @import("../../../services/editor/common/editorService.zig").IEditorService) !void {
        try panes.registerEditorPane(self.descriptor());
        if (self.services.context_keys) |keys| try self.context.bind(keys.*, editors);
    }

    pub fn descriptor(self: *MultiDiffEditorOpening) registry.Descriptor {
        return .{ .id = multi_editor.ID, .input_type_id = multi_diff_input.ID, .context = self, .create = createPaneAt };
    }
    fn createPaneAt(context: *anyopaque, base: *BaseInput, placement: registry.PanePlacement) !*Tab {
        const input = multi_diff_input.MultiDiffEditorInput.is(base) orelse return error.InvalidEditorInput;
        const tab = try get(context).createMultiDiffTab(input, placement.width, placement.height, placement.preserve_focus);
        // The composite has retained the input. A restored group transfers its
        // deserialized reference to the pane.
        if (placement.restoring) input.destroy();
        return tab;
    }

    fn findMultiDiffTab(self: *MultiDiffEditorOpening, source_uri: []const u8) ?struct { pane: *GroupView, tab: *Tab } {
        for (self.opening.part.group_views.items) |pane| {
            for (pane.tabs.items) |tab| {
                const multi = multi_editor.fromTab(tab) orelse continue;
                if (std.mem.eql(u8, multi.input.source_uri, source_uri)) return .{ .pane = pane, .tab = tab };
            }
        }
        return null;
    }

    /// Opens the registered composite input through the normal group model.
    /// The input retains its document references for the pane's lifetime.
    fn openMultiDiffInput(self: *MultiDiffEditorOpening, input: *multi_diff_input.MultiDiffEditorInput, target: ?GroupIdentifier, preserve_focus: bool) !void {
        if (self.findMultiDiffTab(input.source_uri)) |existing| {
            try existing.pane.activateTab(existing.tab);
            self.opening.part.service.activateGroup(existing.pane.group);
            if (!preserve_focus) {
                existing.tab.focusEditor();
                self.opening.host.focus_editor(self.opening.host.context);
            }
            return;
        }
        const group = if (target) |id| self.opening.part.service.getGroup(id) orelse return error.GroupPaneMissing else self.opening.part.service.activeGroup();
        const pane = self.opening.part.viewForGroup(group) orelse return error.GroupPaneMissing;
        const dims = pane.contentDimensions();
        const tab = try pane.createPaneAt(input.interface(), .{ .width = dims.width, .height = dims.height, .preserve_focus = preserve_focus });
        var tab_owned = true;
        errdefer if (tab_owned) tab.deinit();
        try pane.tabs.ensureUnusedCapacity(pane.allocator, 1);
        var added_model = false;
        errdefer if (added_model) {
            _ = pane.group.model.closeEditor(tab.input, .UNKNOWN, true) catch {};
            pane.syncActivePane();
        };
        const opened = try self.opening.part.service.openEditor(tab.input, group, .{ .open = .{ .pinned = true, .active = true } });
        if (!opened.result.is_new) {
            tab.deinit();
            tab_owned = false;
            if (pane.tabForInput(opened.result.editor)) |existing| try pane.activateTab(existing);
            return;
        }
        added_model = true;
        try pane.addTab(tab);
        tab_owned = false;
        added_model = false;
        self.opening.host.configure_tab(self.opening.host.context, tab);
        self.opening.host.register_working_copy(self.opening.host.context, tab);
        tab.layoutCells(dims.width, dims.height);
        if (!preserve_focus) {
            tab.focusEditor();
            self.opening.host.focus_editor(self.opening.host.context);
        }
        self.opening.host.request_frame(self.opening.host.context);
    }

    pub fn setMultiDiffWorkspace(self: *MultiDiffEditorOpening, workspace: *@import("../../../services/workspaces/common/workspaceContextService.zig").WorkspaceContextService) void {
        self.services.workspace = workspace;
        for (self.opening.part.group_views.items) |pane| for (pane.tabs.items) |tab| {
            if (multi_editor.fromTab(tab)) |multi| multi.setWorkspace(workspace) catch {};
        };
    }

    /// Fresh and restored multi-diff inputs mount the same pane and worker.
    fn createMultiDiffTab(self: *MultiDiffEditorOpening, input: *multi_diff_input.MultiDiffEditorInput, width: usize, height: usize, preserve_focus: bool) !*Tab {
        const services = self.services;
        const document = (self.opening.part.base.parent orelse return error.ViewNotMounted).ownerDocument();
        const instance = try Tab.createElement(document);
        errdefer instance.release();
        const multi = try multi_editor.MultiDiffEditor.create(self.opening.allocator, self.opening.io, input, self.opening.window_events, .{
            .context = self,
            .parent = instance,
            .view_factory = self.opening.view_factory,
            .resource_label = resourceLabel,
            .configure_diff = configureMultiDiffWidget,
            .dispose_diff = disposeMultiDiffWidget,
            .open_file = openMultiDiffFile,
            .open_binary_diff = openMultiDiffBinary,
            .file_toolbar = blk: {
                const menus = services.menus orelse break :blk null;
                const keys = services.context_keys orelse break :blk null;
                break :blk .{ .menus = menus, .parent_context = keys, .context_menu_service = if (services.context_menu) |menu| menu.* else null };
            },
        }, .{ .worker = try self.opening.ensureDiffWorker(), .cache = &self.opening.diff_cache }, width, height, preserve_focus, blk: {
            const config = services.configuration orelse break :blk null;
            const store = services.storage orelse break :blk null;
            break :blk .{ .configuration_service = config.*, .storage_service = store.*, .workspace = services.workspace, .lists = services.lists, .file_icons = services.file_icons };
        });
        errdefer multi.destroy();
        try self.context.observe(multi);
        const tab = try Tab.initMultiDiff(self.opening.view_factory, self.opening.allocator, self.opening.io, input.interface(), multi_editor.control(multi), instance);
        return tab;
    }

    // MultiDiffEditor's ResourceLabel.setFile uses the workbench file theme
    // and the same workspace-relative directory as the changed-files list.
    fn resourceLabel(context: *anyopaque, arena: std.mem.Allocator, path: []const u8) !multi_editor.MultiDiffEditor.Host.ResourceLabel {
        const self = get(context);
        const name = std.fs.path.basename(path);
        const list = @import("multiDiffEditorFileList.zig").MultiDiffEditorFileList;
        const description = try list.fileDescription(self.services.workspace, arena, path);
        return .{
            .name = name,
            .description = if (std.mem.eql(u8, description, "/")) "" else description,
            .icon = if (self.services.file_icons.forFile(name, null)) |icon| .{ .glyph = icon.glyph, .color = icon.color } else null,
        };
    }

    fn configureMultiDiffWidget(context: *anyopaque, widget: *editor_pane.DiffWidget) !void {
        const self: *MultiDiffEditorOpening = @ptrCast(@alignCast(context));
        self.opening.host.configure_editor(self.opening.host.context, widget.original_editor);
        self.opening.host.configure_editor(self.opening.host.context, widget.modified_editor);
        if (self.opening.host.configure_diff_widget) |configure| try configure(self.opening.host.context, widget);
    }

    fn disposeMultiDiffWidget(context: *anyopaque, widget: *editor_pane.DiffWidget) void {
        const self: *MultiDiffEditorOpening = @ptrCast(@alignCast(context));
        if (self.opening.host.dispose_diff_widget) |dispose| dispose(self.opening.host.context, widget);
    }

    fn openMultiDiffFile(context: *anyopaque, uri: std.Uri) !void {
        const self: *MultiDiffEditorOpening = @ptrCast(@alignCast(context));
        var arena = std.heap.ArenaAllocator.init(self.opening.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var target = uri;
        var label: ?[]const u8 = null;
        var selection: ?@import("../../../../editor/common/core/selection.zig").Selection = null;
        const current = (EditorService{ .part = self.opening.part }).activeEditorPane();
        if (current) |tab| if (multi_editor.fromTab(tab)) |multi| {
            if (try multi.input.findDocumentDiffItem(uri)) |found| {
                if (found.entry.go_to_file_uri) |encoded| target = try std.Uri.parse(try a.dupe(u8, encoded));
                if (found.entry.go_to_file_title) |title| label = try a.dupe(u8, title);
                if (multi.widget.getViewModel()) |vm| for (vm.items()) |item| {
                    if (item.documentDiffItem != found.entry.item) continue;
                    if (multi.widget.impl.bindingFor(item)) |binding| if (binding.editor) |widget| {
                        const editor = if (found.is_original) widget.original_editor else widget.modified_editor;
                        const selections = try editor.getSelections();
                        defer editor.allocator.free(selections);
                        if (selections.len != 0) selection = selections[0];
                    };
                    break;
                };
            }
        };
        try self.openMultiDiffTarget(target, label);
        if (selection) |value| {
            const tab = (EditorService{ .part = self.opening.part }).activeEditorPane() orelse return;
            try tab.editor.setSelections(&.{value});
            _ = tab.editor.revealRange(.init(value.startLineNumber, value.startColumn, value.endLineNumber, value.endColumn), .CenterIfOutsideViewport);
        }
    }

    fn openMultiDiffTarget(self: *MultiDiffEditorOpening, uri: std.Uri, label: ?[]const u8) !void {
        const std_uri = @import("../../../../base/common/stdUri.zig");
        var arena = std.heap.ArenaAllocator.init(self.opening.allocator);
        defer arena.deinit();
        if (std.mem.eql(u8, uri.scheme, "file")) return self.opening.openPathWithOptions(try std_uri.fsPath(uri, arena.allocator()), .{});
        const key = try std_uri.resourceKey(arena.allocator(), uri);
        for (self.opening.part.group_views.items) |pane| {
            for (pane.tabs.items) |tab| {
                if (multi_editor.fromTab(tab)) |multi| for (multi.input.entries) |entry| {
                    for ([_]?text_diff_editor_mod.SideInput{ entry.original, entry.modified }) |side| {
                        if (side) |source| {
                            if (source == .resource and std.mem.eql(u8, source.resource.key, key)) {
                                if (label) |name| try source.resource.setPreferredName(name);
                                return self.opening.openTextResourceInput(source.resource);
                            }
                        }
                    }
                };
            }
        }
        return error.DiffResourceUnavailable;
    }

    fn openMultiDiffBinary(context: *anyopaque, original: std.Uri, modified: std.Uri) !void {
        const self: *MultiDiffEditorOpening = @ptrCast(@alignCast(context));
        if (std.mem.eql(u8, modified.scheme, "file")) return openMultiDiffFile(context, modified);
        if (std.mem.eql(u8, original.scheme, "file")) return openMultiDiffFile(context, original);
        self.opening.setStatusHint("No binary comparison editor for this resource", .{});
    }

    /// Source resolution belongs to the input, not the transient open-editor
    /// request. A late SCM provider or a changed group can update the same
    /// pane even after another editor is opened.
    fn openMultiDiffSource(self: *MultiDiffEditorOpening, configuration: ?IConfigurationService, resolver: multi_source.IMultiDiffSourceResolverService, source_uri: []const u8, label: []const u8) !void {
        self.opening.cancelPendingOpen();
        self.opening.cancelPendingDiff();
        if (self.findMultiDiffTab(source_uri)) |existing| {
            try self.openMultiDiffInput(multi_editor.fromTab(existing.tab).?.input, existing.pane.group.id, false);
            return;
        }
        const input = try multi_diff_input.MultiDiffEditorInput.create(self.opening.allocator, source_uri, label, false);
        defer input.destroy();
        try self.bindMultiDiffInput(input, configuration, resolver);
        try self.openMultiDiffInput(input, null, false);
    }

    fn openMultiDiffResources(self: *MultiDiffEditorOpening, options: @import("../../../common/editor.zig").IResourceMultiDiffEditorInput) !void {
        if (options.multiDiffSource == null and options.resources == null) return error.InvalidMultiDiffSource;
        const services = self.services;
        self.opening.cancelPendingOpen();
        self.opening.cancelPendingDiff();
        const uri = if (options.multiDiffSource) |source|
            try std.fmt.allocPrint(self.opening.allocator, "{f}", .{source})
        else blk: {
            self.next_multi_diff_source += 1;
            // Unique within this window, including inputs restored from an
            // earlier native session.
            const now = @import("../../../../base/common/timeCompat.zig").milliTimestamp(self.opening.window_events.io);
            break :blk try std.fmt.allocPrint(self.opening.allocator, "multi-diff-editor:{d}-{d}", .{ now, self.next_multi_diff_source });
        };
        defer self.opening.allocator.free(uri);
        if (self.findMultiDiffTab(uri)) |existing| {
            try self.openMultiDiffInput(multi_editor.fromTab(existing.tab).?.input, existing.pane.group.id, options.options.preserveFocus);
            try multi_editor.fromTab(existing.tab).?.setOptions(options.options);
            return;
        }
        const input = try multi_diff_input.MultiDiffEditorInput.create(self.opening.allocator, uri, options.label, options.isTransient);
        defer input.destroy();
        if (options.resources) |resources| {
            const items = try self.opening.allocator.alloc(multi_source.MultiDiffEditorItem, resources.len);
            defer self.opening.allocator.free(items);
            for (resources, items) |resource, *item| item.* = .{
                .originalUri = resource.original,
                .modifiedUri = resource.modified,
                .goToFileUri = resource.goToFileResource,
            };
            try input.setInitialResources(items);
        }
        try self.bindMultiDiffInput(input, if (services.configuration) |configuration| configuration.* else null, services.resolver);
        try self.openMultiDiffInput(input, null, options.options.preserveFocus);
        if (self.findMultiDiffTab(uri)) |opened| try multi_editor.fromTab(opened.tab).?.setOptions(options.options);
    }

    fn bindMultiDiffInput(self: *MultiDiffEditorOpening, input: *multi_diff_input.MultiDiffEditorInput, configuration: ?IConfigurationService, resolver: multi_source.IMultiDiffSourceResolverService) !void {
        if (input.source_binding != null) return;
        const source = try input.resolveSource(resolver);
        _ = try SourceBinding.create(self.opening, input, source, configuration);
    }

    const SourceBinding = struct {
        opening: *service.EditorOpening,
        input: *multi_diff_input.MultiDiffEditorInput,
        configuration: ?IConfigurationService,

        fn create(opening: *service.EditorOpening, input: *multi_diff_input.MultiDiffEditorInput, source: multi_source.IResolvedMultiDiffSource, configuration: ?IConfigurationService) !*SourceBinding {
            const binding = opening.allocator.create(SourceBinding) catch |err| {
                source.dispose(source.context);
                return err;
            };
            binding.* = .{ .opening = opening, .input = input, .configuration = configuration };
            try input.attachResolvedSource(source, .{ .context = binding, .resolve_resources = refresh, .report_failure = reportFailure, .dispose = dispose });
            return binding;
        }
        fn reportFailure(context: *anyopaque, err: anyerror) void {
            const self: *SourceBinding = @ptrCast(@alignCast(context));
            self.opening.setStatusHint("Open changes failed: {s}", .{@errorName(err)});
        }
        fn refresh(context: *anyopaque, resources: []const multi_source.MultiDiffEditorItem) !void {
            const self: *SourceBinding = @ptrCast(@alignCast(context));
            try self.input.resolveResourceModels(self.opening.text_model_resolver.interface(), resources, .{ .context = self, .run = resolved });
        }
        fn resolved(context: *anyopaque, resources: []const multi_diff_input.ResolvedResourceItem) !void {
            const self: *SourceBinding = @ptrCast(@alignCast(context));
            const opening = self.opening;
            const input = self.input;
            try self.applyResolved(resources);
            if (input.last_resolution_failure) |failure| opening.setStatusHint("Some changed files could not be resolved: {s}", .{@errorName(failure)}) else opening.clearStatusHint();
            opening.host.request_frame(opening.host.context);
        }
        fn applyResolved(self: *SourceBinding, resources: []const multi_diff_input.ResolvedResourceItem) !void {
            const opening = self.opening;
            const change = opening.host.change_working_copy orelse return self.input.publishResolvedResources(resources, self.resourceModelAdapter());
            // Retain the old file inputs until their registration delta is
            // applied. Unchanged file identities do not unregister/re-register.
            var previous: std.ArrayList(*FileEditorInput) = .empty;
            defer {
                for (previous.items) |file| file.deinit();
                previous.deinit(opening.allocator);
            }
            for (self.input.entries) |entry| for ([_]?text_diff_editor_mod.SideInput{ entry.original, entry.modified }) |side| {
                if (side) |value| if (value.fileInput()) |file| {
                    try previous.append(opening.allocator, file);
                    _ = file.retain();
                };
            };
            var delta: std.AutoHashMap(*editor_mod.EditorDocument, isize) = .init(opening.allocator);
            defer delta.deinit();
            for (previous.items) |file| {
                const entry = try delta.getOrPut(file.document);
                if (!entry.found_existing) entry.value_ptr.* = 0;
                entry.value_ptr.* -= 1;
            }
            const result = self.input.publishResolvedResources(resources, self.resourceModelAdapter());
            for (self.input.entries) |entry| for ([_]?text_diff_editor_mod.SideInput{ entry.original, entry.modified }) |side| {
                if (side) |value| if (value.fileInput()) |file| {
                    const counter = try delta.getOrPut(file.document);
                    if (!counter.found_existing) counter.value_ptr.* = 0;
                    counter.value_ptr.* += 1;
                };
            };
            var iterator = delta.iterator();
            while (iterator.next()) |entry| {
                const count = entry.value_ptr.*;
                for (0..@abs(count)) |_| change(opening.host.context, entry.key_ptr.*, count > 0);
            }
            try result;
        }
        fn resourceModelAdapter(self: *SourceBinding) multi_diff_input.ResourceModelAdapter {
            return .{ .context = self, .create_side = createSide, .compute_options = computeOptions };
        }
        fn createSide(context: *anyopaque, side: multi_diff_input.ResolvedResourceSide, existing: ?text_diff_editor_mod.SideInput, label: []const u8) !multi_diff_input.ResolvedSide {
            const self: *SourceBinding = @ptrCast(@alignCast(context));
            const opening = self.opening;
            const uri = side.uri.?;
            const reference = side.reference() orelse return error.UnableToResolveResource;
            const document = TextModelResolverService.documentOf(reference);
            if (existing) |input| {
                if (input.resolve() == document) return .{ .uri = uri, .input = switch (input) {
                    .file => |file| .{ .file = file.retain() },
                    .resource => |resource| .{ .resource = resource.retain() },
                } };
            }
            if (std.mem.eql(u8, uri.scheme, "file")) {
                const editors = EditorService{ .part = opening.part };
                if (editors.findOpenFileInput(opening.io, document.path)) |file| {
                    if (file.document != document) return error.ModelAlreadyRegistered;
                    return .{ .uri = uri, .input = .{ .file = file.retain() } };
                }
                const input = try (opening.part.file_editor_factory orelse return error.MissingFileEditorFactory).createFileEditor(opening.allocator, document);
                return .{ .uri = uri, .input = .{ .file = input } };
            }
            const owned_reference = try opening.text_model_resolver.acquireModelReference(uri);
            const input = try text_diff_editor_mod.TextResourceEditorInput.initFromReference(opening.allocator, owned_reference, label);
            return .{ .uri = uri, .input = .{ .resource = input } };
        }
        fn computeOptions(context: *anyopaque, uri: std.Uri, original: ?multi_diff_input.ResolvedSide, modified: ?multi_diff_input.ResolvedSide) !text_diff_editor_mod.Options {
            const self: *SourceBinding = @ptrCast(@alignCast(context));
            var scratch = std.heap.ArenaAllocator.init(self.opening.allocator);
            defer scratch.deinit();
            const language = if (modified) |side| if (side.input) |input| input.resolve().model.getLanguageId() else null else null;
            const side = modified orelse original.?;
            const path = if (side.input) |input| input.resolve().path else try @import("../../../../base/common/stdUri.zig").fsPath(uri, scratch.allocator());
            return text_diff_editor_mod.computeConfigurationForResource(self.configuration, .{ .resource = path, .override_identifier = language });
        }
        fn dispose(context: *anyopaque) void {
            const self: *SourceBinding = @ptrCast(@alignCast(context));
            self.opening.allocator.destroy(self);
        }
    };
};
