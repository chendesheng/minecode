// Port of the single-window editor service, editor opening, visibleEditorPanes
// and onDidVisibleEditorsChange in
// src/vs/workbench/services/editor/browser/editorService.ts.
// Terminal groups retain one pane per tab and expose their mounted pane.
const std = @import("std");
const DiffModelResolution = @import("../../../common/editor/diffEditorInput.zig").DiffEditorInput.ModelResolution;
const resource_uri = @import("../../../../base/common/stdUri.zig");
const ui = @import("ui");
const editor_mod = @import("../../../../editor/browser/widget/codeEditor/codeEditorWidgetTerminal.zig");
const Editor = editor_mod.Editor;
const FileEditorInput = @import("../../../common/editor.zig").IFileEditorInput;
const text_files = @import("../../textfile/common/textFileService.zig");
const text_file_model = @import("../../textfile/common/textFileEditorModel.zig");
const TextModelResolverService = @import("../../textmodelResolver/common/textModelResolverService.zig").TextModelResolverService;
const editor_pane = @import("../../../browser/parts/editor/editorPane.zig");
const editor_pane_registry = @import("../../../browser/parts/editor/editorPaneRegistry.zig");
const Tab = editor_pane.Tab;
const Selection = @import("../../../../editor/common/core/selection.zig").Selection;
const GroupView = @import("../../../browser/parts/editor/editorGroupView.zig").EditorGroupView(*Tab);
const EditorPart = @import("../../../browser/parts/editor/editorPart.zig").EditorPart(GroupView);
const EditorGroup = @import("../common/editorGroupsService.zig").EditorGroup;
const text_diff_editor_mod = @import("../../../browser/parts/editor/textDiffEditor.zig");
const IConfigurationService = @import("../../../../platform/configuration/common/configuration.zig").IConfigurationService;
const EditorInput = @import("../../../common/editor/editorInput.zig").EditorInput;
const EditorResourceAccessor = @import("../../../common/editor.zig").EditorResourceAccessor;
const IEditorService = @import("../common/editorService.zig").IEditorService;
const IVisibleEditorPane = @import("../../../common/editor.zig").IVisibleEditorPane;
const file_types = @import("../../../../platform/files/common/files.zig");
const WorkspaceContextService = @import("../../workspaces/common/workspaceContextService.zig").WorkspaceContextService;
const Subscription = @import("../../../../base/common/event.zig").SignalSubscription;
const Event = @import("../../../../base/common/event.zig").Emitter(void);
const TextEditorSelectionSource = @import("../../../../editor/common/cursorEvents.zig").TextEditorSelectionSource;
const DEFAULT_EDITOR_ASSOCIATION = @import("../../../common/editor.zig").DEFAULT_EDITOR_ASSOCIATION;

pub const OpenOptions = @import("../common/editorService.zig").OpenOptions;
const EditorTarget = @import("../common/editorService.zig").EditorTarget;
const EditorReplacement = @import("../common/editorService.zig").EditorReplacement;
const IEditorIdentifier = @import("../common/editorService.zig").IEditorIdentifier;
const GroupIdentifier = @import("../../../common/editor.zig").GroupIdentifier;
const GroupActions = @import("../../../browser/parts/editor/editorActions.zig").GroupActions;

pub const OpenedTextEditor = struct {
    pane: *GroupView,
    tab: ?*Tab,
    is_new: bool,
};

/// Project the opening options onto the pane's ported `IEditorOptions` subset.
fn paneOptions(options: OpenOptions) @import("../../../common/editor.zig").EditorOptions {
    var result: @import("../../../common/editor.zig").EditorOptions = .{
        .pinned = options.pinned,
        .selection_source = options.selection_source,
    };
    if (options.selection_model) |range| {
        result.selection = Selection.init(range.startLineNumber, range.startColumn, range.endLineNumber, range.endColumn);
    }
    return result;
}

fn revealUtf16Position(editor: *Editor, position: @import("../../../../editor/common/core/position.zig").Position) !void {
    const line_number = std.math.clamp(position.lineNumber, 1, editor.model.getLineCount());
    var line = try editor.model.getLineContent(line_number);
    defer line.deinit();
    const column = @import("../../../../base/common/utf16Position.zig").columnForUtf16Offset(line.items, position.column);
    try editor.setCursorPosition(.init(line_number, column));
}

pub fn revealUtf16Range(editor: *Editor, range: @import("../../../../editor/common/core/range.zig").Range) !void {
    const Range = @import("../../../../editor/common/core/range.zig").Range;
    const converter = @import("../../../../base/common/utf16Position.zig");
    const first = std.math.clamp(range.startLineNumber, 1, editor.model.getLineCount());
    const last = std.math.clamp(range.endLineNumber, 1, editor.model.getLineCount());
    const first_text = try editor.model.getLineContent(first);
    defer first_text.deinit();
    const last_text = try editor.model.getLineContent(last);
    defer last_text.deinit();
    try editor.setSelection(Range.init(first, converter.columnForUtf16Offset(first_text.items, range.startColumn), last, converter.columnForUtf16Offset(last_text.items, range.endColumn)));
}

/// Selection portion of upstream `applyTextEditorOptions`. Applied while the
/// target editor is prepared so the active-editor change observes the final
/// selection (and its source) as a single history entry.
fn applyTextEditorOptions(options: OpenOptions, editor: *Editor) !void {
    const source = options.selection_source orelse @as(TextEditorSelectionSource, .NAVIGATION);
    if (options.selection_utf16) |position| {
        editor.setTextEditorSelectionSource(source);
        try revealUtf16Position(editor, position);
    }
    if (options.selection_model) |selection| {
        editor.setTextEditorSelectionSource(source);
        try editor.setSelection(selection);
        // applyTextEditorOptions defaults to revealRangeInCenter.
        _ = editor.revealRange(selection, .Center);
    }
    if (options.selection_range_utf16) |selection| {
        editor.setTextEditorSelectionSource(source);
        try revealUtf16Range(editor, selection);
    }
}

pub const EditorService = struct {
    part: *EditorPart,
    opening: ?*EditorOpening = null,

    watches: ?*VisibleEditorWatches = null,

    const VisibleEditorWatches = struct {
        files: file_types.IFileService,
        workspace: *WorkspaceContextService,
        active: std.StringArrayHashMapUnmanaged(file_types.FileWatch) = .empty,
        visible_listener: ?Subscription = null,
        folders_listener: ?Subscription = null,
    };

    pub fn watchVisibleEditors(self: *EditorService, file_service: file_types.IFileService, workspace: *WorkspaceContextService) !void {
        const state = try self.part.allocator.create(VisibleEditorWatches);
        state.* = .{ .files = file_service, .workspace = workspace };
        self.watches = state;
        errdefer self.disposeVisibleEditorWatches();
        state.visible_listener = try self.onDidVisibleEditorsChange().listenSignal(self, handleVisibleEditorsChange);
        state.folders_listener = try workspace.on_did_change_workspace_folders.listenSignal(self, handleVisibleEditorsChange);
        try self.handleVisibleEditorsChange();
    }

    pub fn disposeVisibleEditorWatches(self: *EditorService) void {
        const state = self.watches orelse return;
        if (state.visible_listener) |listener| listener.dispose();
        if (state.folders_listener) |listener| listener.dispose();
        const a = self.part.allocator;
        for (state.active.keys(), state.active.values()) |key, watch| {
            watch.dispose();
            a.free(key);
        }
        state.active.deinit(a);
        a.destroy(state);
        self.watches = null;
    }

    fn handleVisibleEditorsChange(self: *EditorService) !void {
        const state = self.watches.?;
        const a = self.part.allocator;
        var scratch = std.heap.ArenaAllocator.init(a);
        defer scratch.deinit();
        const arena = scratch.allocator();
        var visible: std.StringArrayHashMapUnmanaged(VisibleResource) = .empty;
        var panes = self.visibleEditorPanes();
        while (panes.next()) |tab| {
            const input = tab.editorInput();
            const sides: [2]?*EditorInput = if (@import("../../../common/editor/diffEditorInput.zig").is(input)) |diff|
                .{ diff.modified, diff.original }
            else if (@import("../../../common/editor/sideBySideEditorInput.zig").is(input)) |side|
                .{ side.primary, side.secondary }
            else
                .{ input, null };
            for (sides) |side| {
                const resource = (try self.canonicalResource(arena, side orelse continue, tab.imagePath())) orelse continue;
                const uri = resource.uri;
                if (!state.files.hasProvider(uri)) continue;
                if (std.mem.eql(u8, uri.scheme, "file") and state.workspace.isInsideWorkspace(try resource_uri.fsPath(uri, arena))) continue;
                try visible.put(arena, try resource_uri.encodedResource(arena, uri), resource);
            }
        }
        var i = state.active.count();
        while (i > 0) {
            i -= 1;
            const key = state.active.keys()[i];
            if (visible.contains(key)) continue;
            const removed = state.active.fetchSwapRemove(key).?;
            removed.value.dispose();
            a.free(removed.key);
        }
        for (visible.keys(), visible.values()) |key, resource| {
            if (state.active.contains(key)) continue;
            try state.active.ensureUnusedCapacity(a, 1);
            const owned = try a.dupe(u8, key);
            errdefer a.free(owned);
            state.active.putAssumeCapacity(owned, try state.files.watch(resource.uri, .{ .initial_version = resource.version }));
        }
    }

    const VisibleResource = struct {
        uri: std.Uri,
        version: ?file_types.FileVersion = null,
    };

    fn canonicalResource(self: *EditorService, arena: Allocator, input: *EditorInput, image_path: ?[]const u8) !?VisibleResource {
        if (std.mem.eql(u8, input.type_id, FileEditorInput.TYPE_ID)) {
            const file: *FileEditorInput = @ptrCast(@alignCast(input.impl orelse return null));
            return .{ .uri = file.document.model.uri(), .version = file.document.disk_version };
        }
        if (std.mem.eql(u8, input.type_id, text_diff_editor_mod.TextResourceEditorInput.ID)) {
            const resource: *text_diff_editor_mod.TextResourceEditorInput = @ptrCast(@alignCast(input.impl orelse return null));
            const document = resource.resolve();
            return .{ .uri = document.model.uri(), .version = document.disk_version };
        }
        const path = input.resource orelse return null;
        if (std.fs.path.isAbsolute(path)) return .{ .uri = .{ .scheme = "file", .path = .{ .raw = path } } };
        if (image_path) |image| {
            return .{ .uri = .{ .scheme = "file", .path = .{ .raw = try text_files.absolutePath(arena, self.opening.?.io, image) } } };
        }
        return .{ .uri = std.Uri.parse(path) catch return null };
    }

    /// Upstream saveAll saves the modified editors of all groups, once per
    /// actual document. Await each document's normal save-participant and
    /// disk-write completion on the window fiber (never on the UI thread).
    pub fn saveAll(self: EditorService, window: *@import("../../../../base/common/windowDispatch.zig").Queue, include_untitled: bool) !bool {
        const Document = @import("../../../../editor/browser/widget/codeEditor/codeEditorWidgetTerminal.zig").EditorDocument;
        const a = self.part.allocator;
        var documents: std.ArrayList(*Document) = .empty;
        defer {
            for (documents.items) |document| document.release();
            documents.deinit(a);
        }
        const Collector = struct {
            fn add(list: *std.ArrayList(*Document), allocator: std.mem.Allocator, document: *Document, include: bool) !void {
                if (!document.isDirty()) return;
                if (!include and std.mem.eql(u8, document.model.uri().scheme, "untitled")) return;
                if (std.mem.indexOfScalar(*Document, list.items, document) != null) return;
                try list.append(allocator, document);
                document.retain();
            }
        };
        for (self.part.group_views.items) |pane| for (pane.tabs.items) |tab| {
            if (tab.multi_diff) |multi| {
                for (0..multi.vtable.count(multi.context)) |entry_index| if (multi.vtable.entry(multi.context, entry_index).modified) |side| {
                    if (side.fileInput()) |input| try Collector.add(&documents, a, input.document, include_untitled);
                };
            } else if (tab.file_input != null or tab.diff != null or tab.text_resource_input != null) {
                if (!tab.editor.read_only) try Collector.add(&documents, a, tab.editor.document, include_untitled);
            }
        };
        const SaveWait = struct {
            io: std.Io,
            event: std.Io.Event = .unset,
            success: bool = false,
            fn completed(context: *anyopaque, result: anyerror!bool) void {
                const state: *@This() = @ptrCast(@alignCast(context));
                state.success = result catch false;
                state.event.set(state.io);
            }
        };
        var success = true;
        for (documents.items) |document| {
            if (!document.isDirty()) continue;
            // There is no native Save As target selection for an untitled
            // document yet. Do not report it as saved or invent a file path.
            if (std.mem.eql(u8, document.model.uri().scheme, "untitled")) {
                success = false;
                continue;
            }
            var wait: SaveWait = .{ .io = window.io };
            document.requestSave(.{ .context = &wait, .complete = SaveWait.completed }) catch {
                success = false;
                continue;
            };
            wait.event.wait(window.io) catch |err| {
                document.cancelPendingSave();
                return err;
            };
            success = success and wait.success;
        }
        return success;
    }

    /// Resolves an already-open input from the groups before opening a second
    /// model or reading the resource. The URI identity boundary is shared.
    pub fn findOpenFileInput(self: EditorService, io: std.Io, path: []const u8) ?*FileEditorInput {
        const tab = self.findOpenFileTab(io, path) orelse return null;
        return tab.file_input;
    }

    pub fn findOpenFileTab(self: EditorService, io: std.Io, path: []const u8) ?*Tab {
        for (self.part.group_views.items) |pane| {
            for (pane.tabs.items) |tab| {
                const input = tab.file_input orelse continue;
                if (!text_files.samePath(self.part.allocator, io, input.document.path, path)) continue;
                if (!pane.group.model.contains(.{ .input = &input.base }, .{})) continue;
                return tab;
            }
        }
        return null;
    }

    /// Resolve a file input already held by a normal pane or by either side
    /// of an open comparison. Both use the same working document.
    pub fn findResolvedFileInput(self: EditorService, io: std.Io, path: []const u8) ?*FileEditorInput {
        if (self.findOpenFileInput(io, path)) |input| return input;
        for (self.part.group_views.items) |pane| {
            for (pane.tabs.items) |tab| {
                if (tab.multi_diff) |multi| {
                    for (0..multi.vtable.count(multi.context)) |entry_index| {
                        const entry = multi.vtable.entry(multi.context, entry_index);
                        for ([_]?text_diff_editor_mod.SideInput{ entry.original, entry.modified }) |maybe_side| {
                            const side = maybe_side orelse continue;
                            const input = side.fileInput() orelse continue;
                            if (text_files.samePath(self.part.allocator, io, input.document.path, path)) return input;
                        }
                    }
                } else if (tab.diff) |diff| {
                    for ([_]text_diff_editor_mod.SideInput{ diff.original_input, diff.modified_input }) |side| {
                        const input = side.fileInput() orelse continue;
                        if (text_files.samePath(self.part.allocator, io, input.document.path, path)) return input;
                    }
                }
            }
        }
        return null;
    }

    const DiffResources = struct {
        original: ?diff_provider.SnapshotSource.Resource = null,
        modified: ?diff_provider.SnapshotSource.Resource = null,
    };

    fn matchesResolvedSide(self: EditorService, io: std.Io, side: text_diff_editor_mod.SideInput, resource: ?diff_provider.SnapshotSource.Resource) bool {
        const resolved = resource orelse return true;
        if (resolved.is_working_file) {
            const file = side.fileInput() orelse return false;
            return text_files.samePath(self.part.allocator, io, file.document.path, resolved.path);
        }
        if (side.fileInput() != null) return false;
        const key = @import("../../../../base/common/stdUri.zig").resourceKey(self.part.allocator, resolved.uri) catch return false;
        defer self.part.allocator.free(key);
        return std.mem.eql(u8, side.interface().resource orelse return false, key);
    }

    fn findResolvedDiffTab(self: EditorService, io: std.Io, path: []const u8, left: []const u8, right: []const u8, resources: DiffResources) ?struct { pane: *GroupView, tab: *Tab } {
        for (self.part.group_views.items) |pane| {
            for (pane.tabs.items) |tab| {
                const diff = tab.diff orelse continue;
                if (!diff.matches(path, left, right)) continue;
                if (!self.matchesResolvedSide(io, diff.original_input, resources.original)) continue;
                if (!self.matchesResolvedSide(io, diff.modified_input, resources.modified)) continue;
                return .{ .pane = pane, .tab = tab };
            }
        }
        return null;
    }

    fn resolveDiffSide(self: EditorService, io: std.Io, resource: ?diff_provider.SnapshotSource.Resource, text: []const u8, created: *?*FileEditorInput) !text_diff_editor_mod.SideSource {
        const resolver = if (self.opening) |opening| opening.text_model_resolver else null;
        const resolved = resource orelse return .{ .resolver = resolver };
        if (!resolved.is_working_file) return .{ .resource = resolved.uri, .encoding = resolved.encoding, .resolver = resolver };
        if (self.findResolvedFileInput(io, resolved.path)) |input| return .{ .file = input, .resolver = resolver };
        const document = if (self.opening) |opening|
            try opening.resolveFileDocument(resolved, text)
        else
            try editor_mod.EditorDocument.createFromText(self.part.allocator, io, resolved.path, text, null);
        defer document.release();
        const input = try (self.part.file_editor_factory orelse return error.MissingFileEditorFactory).createFileEditor(self.part.allocator, document);
        created.* = input;
        return .{ .file = input, .resolver = resolver };
    }

    pub fn findOpenImageInput(self: EditorService, io: std.Io, path: []const u8) ?editor_pane.ResourceInput {
        for (self.part.group_views.items) |pane| {
            for (pane.tabs.items) |tab| {
                const handle = tab.image_input orelse continue;
                if (!text_files.samePath(self.part.allocator, io, handle.path, path)) continue;
                if (!pane.group.model.contains(.{ .input = handle.base }, .{})) continue;
                return handle;
            }
        }
        return null;
    }

    pub fn openExistingFileInput(self: EditorService, input: *FileEditorInput, options: OpenOptions, preferred_group: ?*EditorGroup) !OpenedTextEditor {
        const opened = try self.part.service.openEditor(&input.base, preferred_group, .{ .reveal_if_visible = options.reveal_if_visible, .open = .{ .pinned = options.pinned, .active = true, .preserve_focus = options.preserve_focus and options.preferred_group == .side } });
        const pane = self.part.viewForGroup(opened.group) orelse return error.GroupPaneMissing;
        const tab = pane.tabForInput(opened.result.editor);
        if (tab) |value| {
            value.setOptions(paneOptions(options));
            try applyTextEditorOptions(options, value.editor);
            try pane.activateTab(value);
        }
        return .{ .pane = pane, .tab = tab, .is_new = false };
    }

    /// Shared openEditor path for both a synchronously resolved text model and
    /// an asynchronous TextFileService read. Consumes the new editor on all
    /// outcomes. Input/pane ownership changes exactly once.
    pub fn openTextEditor(self: EditorService, factory: editor_pane.EditorViewFactory, editor: *Editor, options: OpenOptions, images: *ui.image.Runtime, preferred_group: ?*EditorGroup) !OpenedTextEditor {
        const allocator = self.part.allocator;
        var editor_owned = true;
        defer if (editor_owned) {
            editor.deinit();
            allocator.destroy(editor);
        };
        const input = try (self.part.file_editor_factory orelse return error.MissingFileEditorFactory).createFileEditor(allocator, editor.document);
        var input_owned = true;
        defer if (input_owned) input.deinit();
        const opened = try self.part.service.openEditor(&input.base, preferred_group, .{ .reveal_if_visible = options.reveal_if_visible, .open = .{ .pinned = options.pinned, .active = true, .preserve_focus = options.preserve_focus and preferred_group != null } });
        if (!opened.result.is_new) {
            const pane = self.part.viewForGroup(opened.group) orelse return error.GroupPaneMissing;
            const tab = pane.tabForInput(opened.result.editor);
            if (tab) |value| {
                value.setOptions(paneOptions(options));
                try applyTextEditorOptions(options, value.editor);
                try pane.activateTab(value);
            }
            return .{ .pane = pane, .tab = tab, .is_new = false };
        }

        var owned_tab: ?*Tab = null;
        errdefer {
            _ = opened.group.model.closeEditor(&input.base, .UNKNOWN, true) catch null;
            if (owned_tab) |tab| tab.deinit();
        }
        const pane = self.part.viewForGroup(opened.group) orelse return error.GroupPaneMissing;
        const tab = try Tab.initFromInput(factory, allocator, input, editor);
        editor_owned = false;
        input_owned = false;
        owned_tab = tab;
        tab.setOptions(paneOptions(options));
        try applyTextEditorOptions(options, tab.editor);
        tab.setImageRuntime(images);
        try tab.view.setStatusBarVisible(false);
        try pane.addTab(tab);
        owned_tab = null;
        return .{ .pane = pane, .tab = tab, .is_new = true };
    }

    fn openUntitled(context: *anyopaque, language: ?[]const u8) !void {
        const self: *EditorService = @ptrCast(@alignCast(context));
        const opening = self.opening orelse return error.EditorOpeningUnavailable;
        const reference = try opening.untitled.create(opening.allocator, opening.text_model_resolver.interface(), "", language);
        const input = try text_diff_editor_mod.TextResourceEditorInput.initFromReference(opening.allocator, reference, "");
        defer input.destroy();
        try opening.openTextResourceInput(input, .{});
    }

    fn openResourceDiff(context: *anyopaque, original: DiffOperand, modified: DiffOperand) !void {
        const self: *EditorService = @ptrCast(@alignCast(context));
        const opening = self.opening orelse return error.EditorOpeningUnavailable;
        const source = try ResourceDiff.create(opening, original, modified);
        const resources = [2]?std.Uri{ source.left.unresolved, source.right.unresolved };
        if (resources[0] == null and resources[1] == null) return source.open(opening);

        errdefer ResourceDiff.destroy(source);
        const previous = opening.takePendingOpen(opening.part.service.activeGroup().id);
        defer if (previous) |read| read.cancel();
        opening.cancelPendingDiff();
        opening.pending_diff_models = .{
            .source = source,
            .resolution = .{ .context = opening, .complete = EditorOpening.diffModelsResolved },
        };
        errdefer opening.pending_diff_models = null;
        try opening.pending_diff_models.?.resolution.start(opening.text_model_resolver.interface(), resources);
    }

    pub fn openDiffSide(self: EditorService, input: text_diff_editor_mod.SideInput) !void {
        const opening = self.opening orelse return error.EditorOpeningUnavailable;
        switch (input) {
            .file => |file| try opening.openPathWithOptions(file.document.path, .{ .force_text = true }),
            .resource => |resource| try opening.openTextResourceInput(resource, .{}),
        }
    }

    pub fn openSnapshotDiff(
        self: EditorService,
        factory: editor_pane.EditorViewFactory,
        io: std.Io,
        configuration: ?IConfigurationService,
        path: []const u8,
        original_text: []const u8,
        modified_text: []const u8,
        left_label: []const u8,
        right_label: []const u8,
    ) !void {
        try self.openSnapshotDiffWithDiff(factory, io, path, original_text, modified_text, left_label, right_label, text_diff_editor_mod.computeConfigurationForResource(configuration, .{ .resource = path }), null, null, .{});
    }

    fn openSnapshotDiffWithDiff(
        self: EditorService,
        factory: editor_pane.EditorViewFactory,
        io: std.Io,
        path: []const u8,
        original_text: []const u8,
        modified_text: []const u8,
        left_label: []const u8,
        right_label: []const u8,
        options: text_diff_editor_mod.Options,
        computed: ?text_diff_editor_mod.IDocumentDiff,
        target: ?GroupIdentifier,
        resources: DiffResources,
    ) !void {
        if (self.findResolvedDiffTab(io, path, left_label, right_label, resources)) |existing| {
            const tab = existing.tab;
            const dims = existing.pane.contentDimensions();
            if (!tab.diff.?.matchesSnapshot(original_text, modified_text, options) or !tab.diff.?.widget.view_model.isDiffUpToDate()) {
                try tab.diff.?.replaceWithDiff(original_text, modified_text, dims.width, dims.height, options, computed);
            }
            if (resources.original) |resource| if (!resource.is_working_file) if (resource.encoding) |name| tab.diff.?.original_input.resolve().setEncoding(name);
            if (resources.modified) |resource| if (!resource.is_working_file) if (resource.encoding) |name| tab.diff.?.modified_input.resolve().setEncoding(name);
            if (self.opening) |opening| {
                try opening.configureSingleDiff(tab.diff.?.widget);
                opening.configureTab(tab);
            }
            tab.syncDiffViews();
            try existing.pane.activateTab(tab);
            self.part.service.activateGroup(existing.pane.group);
            tab.layoutCells(dims.width, dims.height);
            existing.pane.focus();
            return;
        }

        const pane = if (target) |id| self.part.viewForGroup(self.part.service.getGroup(id) orelse return error.GroupPaneMissing) orelse return error.GroupPaneMissing else self.part.activeView() orelse return error.GroupPaneMissing;
        const dims = pane.contentDimensions();
        const tab = blk: {
            var created_original: ?*FileEditorInput = null;
            defer if (created_original) |input| input.deinit();
            var created_modified: ?*FileEditorInput = null;
            defer if (created_modified) |input| input.deinit();
            const original = try self.resolveDiffSide(io, resources.original, original_text, &created_original);
            const modified = if (original.file) |file| blk_side: {
                if (resources.modified) |resolved| {
                    if (resolved.is_working_file and text_files.samePath(self.part.allocator, io, file.document.path, resolved.path)) break :blk_side text_diff_editor_mod.SideSource{ .file = file, .resolver = original.resolver };
                }
                break :blk_side try self.resolveDiffSide(io, resources.modified, modified_text, &created_modified);
            } else try self.resolveDiffSide(io, resources.modified, modified_text, &created_modified);
            const view = try editor_pane.DiffView.createWithSources(
                .{ .view_factory = factory, .window = self.part.window },
                self.part.allocator,
                io,
                .{
                    .original_path = if (resources.original) |resource| resource.path else path,
                    .modified_path = if (resources.modified) |resource| resource.path else path,
                    .original_label = left_label,
                    .modified_label = right_label,
                },
                original_text,
                modified_text,
                dims.width,
                dims.height,
                options,
                .{ .original = original, .modified = modified },
                computed,
            );
            errdefer view.destroy();
            break :blk try Tab.initDiff(self.part.allocator, view);
        };
        var registered = false;
        defer if (!registered) tab.deinit();
        if (self.opening) |opening| try opening.configureSingleDiff(tab.diff.?.widget);

        try pane.tabs.ensureUnusedCapacity(pane.allocator, 1);
        errdefer if (pane.group.model.indexOfExact(tab.input) != null) {
            _ = pane.group.model.closeEditor(tab.input, .UNKNOWN, true) catch {};
            pane.syncActivePane();
        };
        const opened = try self.part.service.openEditor(
            tab.input,
            pane.group,
            .{ .open = .{ .pinned = true, .active = true } },
        );
        if (!opened.result.is_new) {
            pane.syncActivePane();
            if (pane.tabForInput(opened.result.editor) != null) pane.focus();
            return;
        }

        try pane.addTab(tab);
        registered = true;
        if (self.opening) |opening| {
            opening.configureNewTab(tab);
        }
        tab.layoutCells(dims.width, dims.height);
        pane.focus();
    }

    pub fn findDiffTab(self: EditorService, path: []const u8, left_label: []const u8, right_label: []const u8) ?struct { pane: *GroupView, tab: *Tab } {
        for (self.part.group_views.items) |pane| {
            for (pane.tabs.items) |tab| {
                const diff = tab.diff orelse continue;
                if (diff.matches(path, left_label, right_label)) return .{ .pane = pane, .tab = tab };
            }
        }
        return null;
    }

    pub fn interface(self: *EditorService) IEditorService {
        return .{
            .context = self,
            .active_text_editor_control_fn = struct {
                fn get(context: *anyopaque) ?@import("../common/editorService.zig").TextEditorControl {
                    const service: *EditorService = @ptrCast(@alignCast(context));
                    const pane = service.activeEditorPane() orelse return null;
                    if (pane.diff) |diff| return .{ .diff = diff.widget.interface() };
                    const control = pane.codeEditorControl() orelse return null;
                    if (pane.isMultiDiff() or pane.merge_editor != null) return .{ .composite = control.interface() };
                    return .{ .code = control.interface() };
                }
            }.get,
            .active_editor_pane_fn = struct {
                fn get(context: *anyopaque) ?IVisibleEditorPane {
                    const service: *EditorService = @ptrCast(@alignCast(context));
                    const pane = service.activeEditorPane() orelse return null;
                    return pane.interface();
                }
            }.get,
            .active_editor_fn = struct {
                fn get(context: *anyopaque) ?*EditorInput {
                    const service: *EditorService = @ptrCast(@alignCast(context));
                    return service.part.service.activeGroup().model.activeEditor();
                }
            }.get,
            .new_untitled_fn = openUntitled,
            .open_diff_fn = openResourceDiff,
            .open_editor_fn = struct {
                fn open(context: *anyopaque, resource: []const u8, options: OpenOptions) !void {
                    const service: *EditorService = @ptrCast(@alignCast(context));
                    const opening = service.opening orelse return error.EditorOpeningUnavailable;
                    try opening.openPathWithOptions(resource, options);
                }
            }.open,
            .open_editor_input_fn = struct {
                fn open(context: *anyopaque, input: *EditorInput, options: OpenOptions) !void {
                    const service: *EditorService = @ptrCast(@alignCast(context));
                    const opening = service.opening orelse return error.EditorOpeningUnavailable;
                    try opening.openInputEditor(input, options);
                }
            }.open,
            .save_all_fn = struct {
                fn save(context: *anyopaque, window: *@import("../../../../base/common/windowDispatch.zig").Queue, include_untitled: bool) !bool {
                    const service: *EditorService = @ptrCast(@alignCast(context));
                    return service.saveAll(window, include_untitled);
                }
            }.save,
            .request_open_resource_uri_fn = struct {
                fn open(context: *anyopaque, resource: std.Uri, label: []const u8) !void {
                    const service: *EditorService = @ptrCast(@alignCast(context));
                    const opening = service.opening orelse return error.EditorOpeningUnavailable;
                    try opening.requestOpenResourceUri(resource, label);
                }
            }.open,
            .open_text_resource_fn = struct {
                fn open(context: *anyopaque, input: *text_diff_editor_mod.TextResourceEditorInput, target: EditorTarget) !void {
                    const service: *EditorService = @ptrCast(@alignCast(context));
                    const opening = service.opening orelse return error.EditorOpeningUnavailable;
                    if (target == .auxiliary_window) return error.AuxiliaryWindowUnavailable;
                    if (target == .side) {
                        const source = opening.part.activeView() orelse return error.GroupPaneMissing;
                        const direction = opening.group_actions.preferredSideBySideDirection();
                        const destination = try opening.part.findGroup(.{ .direction = direction }, source, false) orelse try opening.group_actions.newEmptyGroup(direction);
                        destination.focus();
                    }
                    try opening.openTextResourceInput(input, .{});
                }
            }.open,
            .open_multi_diff_source_fn = struct {
                fn open(context: *anyopaque, source_uri: []const u8, label: []const u8) !void {
                    const service: *EditorService = @ptrCast(@alignCast(context));
                    const opening = service.opening orelse return error.EditorOpeningUnavailable;
                    const multi = opening.multi_diff_opener orelse return error.MultiDiffUnavailable;
                    try multi.open_source(multi.context, source_uri, label);
                }
            }.open,
            .open_multi_diff_resources_fn = struct {
                fn open(context: *anyopaque, input: @import("../../../common/editor.zig").IResourceMultiDiffEditorInput) !void {
                    const service: *EditorService = @ptrCast(@alignCast(context));
                    const opening = service.opening orelse return error.EditorOpeningUnavailable;
                    const multi = opening.multi_diff_opener orelse return error.MultiDiffUnavailable;
                    try multi.open_resources(multi.context, input);
                }
            }.open,
            .request_close_editor = struct {
                fn close(context: *anyopaque, group: GroupIdentifier, input: *EditorInput, preserve_focus: bool) !void {
                    const service: *EditorService = @ptrCast(@alignCast(context));
                    const opening = service.opening orelse return error.EditorClosingUnavailable;
                    try opening.closeEditor(group, input, preserve_focus);
                }
            }.close,
            .request_open_editor = struct {
                fn open(context: *anyopaque, resource: []const u8, options: OpenOptions, target: EditorTarget) !void {
                    const service: *EditorService = @ptrCast(@alignCast(context));
                    const opening = service.opening orelse return error.EditorOpeningUnavailable;
                    try opening.requestOpenEditor(resource, options, target);
                }
            }.open,
            .get_editors = struct {
                fn get(context: *anyopaque, allocator: std.mem.Allocator) ![]IEditorIdentifier {
                    const service: *EditorService = @ptrCast(@alignCast(context));
                    return service.getEditors(allocator);
                }
            }.get,
            .next_visible_editor = struct {
                fn next(context: *anyopaque, index: *usize) ?*EditorInput {
                    const service: *EditorService = @ptrCast(@alignCast(context));
                    const groups = service.part.group_views.items;
                    while (index.* < groups.len) {
                        const group = groups[index.*];
                        index.* += 1;
                        if (group.activeEditor()) |input| return input;
                    }
                    return null;
                }
            }.next,
            .get_visible_text_resources = struct {
                fn get(context: *anyopaque, allocator: std.mem.Allocator) ![]std.Uri {
                    const service: *EditorService = @ptrCast(@alignCast(context));
                    return service.getVisibleTextResources(allocator);
                }
            }.get,
            .replace_editors = struct {
                fn replace(context: *anyopaque, replacements: []const EditorReplacement, group_id: GroupIdentifier) !void {
                    const service: *EditorService = @ptrCast(@alignCast(context));
                    const opening = service.opening orelse return error.EditorOpeningUnavailable;
                    try opening.replaceEditors(replacements, group_id);
                }
            }.replace,
            .on_did_active_editor_change = self.onDidActiveEditorChange(),
            .on_did_visible_editors_change = self.onDidVisibleEditorsChange(),
            .on_did_close_editor = &self.part.on_did_close_editor,
        };
    }

    pub fn getEditors(self: EditorService, allocator: std.mem.Allocator) ![]IEditorIdentifier {
        const views = try self.part.orderedViews(allocator);
        defer allocator.free(views);
        var result: std.ArrayList(IEditorIdentifier) = .empty;
        errdefer result.deinit(allocator);
        for (views) |pane| {
            for (0..pane.group.model.count()) |index| {
                try result.append(allocator, .{ .editor = pane.group.model.getEditorByIndex(index).?, .group_id = pane.group.id });
            }
        }
        return result.toOwnedSlice(allocator);
    }

    pub fn tabCount(self: EditorService) usize {
        var count: usize = 0;
        for (self.part.group_views.items) |pane| count += pane.tabs.items.len;
        return count;
    }

    /// Only a regular tab supplies the terminal editor shortcut scope.
    /// Diff editors use the workbench bindings even with a focused child.
    pub fn lookupShortcut(context: *anyopaque, id: []const u8) !?@import("../../../../base/common/keybindings.zig").ResolvedKeybinding {
        const self: *const EditorService = @ptrCast(@alignCast(context));
        const group = self.part.activeView() orelse return null;
        const tab = group.activeTab() orelse return null;
        if (tab.isDiff() or tab.isMultiDiff()) return null;
        return tab.editor.lookupShortcut(id);
    }

    pub fn activeEditorPane(self: EditorService) ?*Tab {
        const group = self.part.activeView() orelse return null;
        return group.panes.activePane();
    }

    pub fn onDidActiveEditorChange(self: EditorService) *@import("../../../../base/common/event.zig").Emitter(?*EditorInput) {
        return &self.part.service.on_did_active_editor_change;
    }

    pub fn onDidVisibleEditorsChange(self: EditorService) *Event {
        return &self.part.service.on_did_visible_editors_change;
    }

    pub fn visibleEditorPanes(self: EditorService) VisibleEditorPanes {
        return .{ .groups = self.part.group_views.items };
    }

    pub fn getVisibleTextResources(self: EditorService, allocator: std.mem.Allocator) ![]std.Uri {
        var result: std.ArrayList(std.Uri) = .empty;
        errdefer result.deinit(allocator);
        var panes = self.visibleEditorPanes();
        while (panes.next()) |tab| {
            if (tab.isImage() or tab.markdown_preview != null or tab.terminalInstance() != null) continue;
            if (tab.multi_diff) |multi| {
                try multi.widget.collectVisibleTextResources(allocator, &result);
            } else if (tab.diff) |diff| {
                try result.append(allocator, diff.widget.original_editor.model.uri());
                try result.append(allocator, diff.widget.modified_editor.model.uri());
            } else {
                try result.append(allocator, tab.editor.model.uri());
            }
        }
        return result.toOwnedSlice(allocator);
    }

    pub const VisibleEditorPanes = struct {
        groups: []const *GroupView,

        pub fn next(self: *VisibleEditorPanes) ?*Tab {
            while (self.groups.len > 0) {
                const group = self.groups[0];
                self.groups = self.groups[1..];
                if (group.panes.activePane()) |pane| return pane;
            }
            return null;
        }
    };
};

const Allocator = std.mem.Allocator;
const TextFileRead = text_files.TextFileRead;
const LanguageFeaturesService = @import("../../../../editor/common/services/languageFeaturesService.zig").LanguageFeaturesService;
const HistoryService = @import("../../history/browser/historyService.zig").HistoryService;

/// Native asynchronous editor opening adapter. EditorService owns editor
/// model/view construction and this companion owns the outstanding file
/// resolve/reload jobs. The window provides the document surface and
/// notification callbacks; completions are posted to its input/event queue.
const diff_provider = @import("../../../../editor/browser/widget/diffEditor/diffProviderFactoryService.zig");
const DiffProvider = diff_provider.WorkerBasedDocumentDiffProvider;
const DiffWorker = @import("../../../../editor/browser/services/editorWorkerService.zig").EditorWorkerService;
const WindowTask = @import("../../../../base/common/windowDispatch.zig").Task;

pub const MultiDiffOpening = struct {
    context: *anyopaque,
    open_source: *const fn (*anyopaque, []const u8, []const u8) anyerror!void,
    open_resources: *const fn (*anyopaque, @import("../../../common/editor.zig").IResourceMultiDiffEditorInput) anyerror!void,
    bind_restored: *const fn (*anyopaque, *Tab) anyerror!void,
};

pub const EditorOpening = struct {
    copy_support: *const ui.text_selection.CopySupport = &.{},
    configuration: ?*IConfigurationService = null,
    menu_service: ?*@import("../../../../platform/actions/common/menuService.zig").MenuService = null,
    context_menu: ?@import("../../../../platform/contextview/browser/contextMenuService.zig").IContextMenuService = null,
    context_keys: ?@import("../../../../platform/contextkey/common/contextkey.zig").IContextKeyService = null,
    allocator: Allocator,
    part: *EditorPart,
    group_actions: *GroupActions,
    working_copies: *@import("../../workingCopy/common/workingCopyService.zig").WorkingCopyService,
    io: std.Io,
    external_opener: ?*@import("../../../../platform/opener/common/opener.zig").ExternalOpener = null,
    view_factory: editor_pane.EditorViewFactory,
    images: *ui.image.Runtime,
    window_events: *@import("../../../../base/common/windowDispatch.zig").Queue,
    theme_palette: ?*const ?*@import("../../../browser/themeColors.zig").ThemeColors = null,
    panes: ?*editor_pane_registry.Registry = null,
    editor_resolver: ?@import("../common/editorResolverService.zig").IEditorResolverService = null,
    text_file_service: *text_files.TextFileService,
    text_model_resolver: *TextModelResolverService,
    statusbar: *const @import("../../statusbar/browser/statusbar.zig").IStatusbarService,
    history: *HistoryService,
    code_editor: @import("../../../browser/parts/editor/textCodeEditor.zig").CodeEditorServices,
    editor_configuration: *@import("../../../browser/parts/editor/textEditor.zig").TextEditorConfiguration,
    diff_editor_registry: editor_pane.DiffWidget.ContributionRegistry,
    language_features: *const ?*LanguageFeaturesService,
    ui_window: *ui.Window,
    multi_diff_opener: ?MultiDiffOpening = null,
    untitled: @import("../../untitled/common/untitledTextEditorService.zig").UntitledTextEditorService = .{},
    clipboard_comparisons: usize = 0,
    // EditorService.openEditor resolves the group before awaiting its pane.
    // Only a replacement in that group can supersede the pending file read.
    pending_opens: std.ArrayList(struct { group: GroupIdentifier, read: *TextFileRead, options: OpenOptions }) = .empty,
    /// Explicit group resolved by `findGroup` for this opening operation.
    /// Required when a side group must be opened without making it active.
    opening_group: ?*EditorGroup = null,
    pending_resource_open: ?struct {
        request: @import("../../../../editor/common/services/resolverService.zig").ModelReferenceRequest,
        label: []u8,
        options: OpenOptions = .{},
    } = null,
    pending_link_open: ?struct {
        encoded_uri: []u8,
        selection: ?@import("../../../../platform/editor/common/editor.zig").ITextEditorSelection,
    } = null,
    link_open_task: WindowTask = .{},
    diff_worker: ?*DiffWorker = null,
    diff_cache: diff_provider.Cache = .{},
    pending_diff_models: ?struct {
        source: *ResourceDiff,
        resolution: DiffModelResolution,
    } = null,
    pending_diff: ?struct {
        request: *DiffProvider.Request,
        options: text_diff_editor_mod.Options,
        path: []u8,
        left: []u8,
        right: []u8,
        group: GroupIdentifier,
    } = null,
    diff_progress: WindowTask = .{},
    reload_jobs: std.ArrayList(ReloadJob),
    pending_save_reloads: std.ArrayList(*PendingSaveReload) = .empty,
    file_changes_listener: ?@import("../../../../base/common/event.zig").SignalSubscription = null,
    working_copy_file_listener: ?@import("../../../../base/common/event.zig").SignalSubscription = null,
    file_operation_service: ?@import("../../../../platform/files/common/files.zig").IFileService = null,
    pending_file_operations: std.ArrayList(*PendingFileOperation) = .empty,

    /// Port of `TextFileEditorModelManager.queueModelReload`: keep at most one
    /// running reload and one queued follow-up reload per path so a change
    /// arriving during an in-flight read is never dropped.
    const ReloadJob = struct {
        read: *TextFileRead,
        rerun: bool = false,
    };

    /// Defers a reload requested while an async save is still settling on the
    /// window so an external write immediately following a save is not lost
    /// when `markSaved` clears the dirty flag.
    const PendingSaveReload = struct {
        allocator: Allocator,
        owner: ?*EditorOpening,
        path: []u8,

        fn complete(context: *anyopaque, result: anyerror!bool) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            defer {
                self.allocator.free(self.path);
                self.allocator.destroy(self);
            }
            const owner = self.owner orelse return;
            if (std.mem.indexOfScalar(*@This(), owner.pending_save_reloads.items, self)) |idx| {
                _ = owner.pending_save_reloads.swapRemove(idx);
            }
            const clean = result catch return;
            if (!clean) return;
            if (owner.findOpenInput(self.path)) |input| {
                if (!input.document.isDirty()) owner.requestFileReload(self.path);
            }
        }
    };

    const PendingFileOperation = struct {
        owner: *EditorOpening,
        arena: std.heap.ArenaAllocator,
        operation: @import("../../../../platform/files/common/files.zig").FileOperation,
        pairs: []const @import("../../workingCopy/common/workingCopyFileService.zig").SourceTargetPair,
        leases: std.ArrayList(@import("../../../../editor/common/services/resolverService.zig").ModelReference) = .empty,
        task: WindowTask = .{},

        fn dispose(self: *PendingFileOperation) void {
            self.task.schedule(null);
            for (self.leases.items) |*reference| reference.dispose();
            const owner = self.owner;
            for (owner.pending_file_operations.items, 0..) |item, i| if (item == self) {
                _ = owner.pending_file_operations.orderedRemove(i);
                break;
            };
            self.arena.deinit();
            owner.allocator.destroy(self);
        }
        fn run(context: *anyopaque, _: i64, _: bool) bool {
            const self: *PendingFileOperation = @ptrCast(@alignCast(context));
            const owner = self.owner;
            defer self.dispose();
            for (self.pairs) |pair| {
                if (self.operation == .MOVE) {
                    if (pair.source) |source| {
                        owner.handleMovedFile(source, pair.target) catch {};
                        owner.handleDeletedFile(source, pair.target) catch {};
                    }
                } else owner.handleDeletedFile(pair.target, null) catch {};
            }
            owner.ui_window.requestPresentation();
            return true;
        }
    };

    pub fn bindWorkingCopyFileService(self: *EditorOpening, service: @import("../../workingCopy/common/workingCopyFileService.zig").IWorkingCopyFileService, files: @import("../../../../platform/files/common/files.zig").IFileService) !void {
        self.unbindWorkingCopyFileService();
        errdefer self.unbindWorkingCopyFileService();
        self.file_operation_service = files;
        self.file_changes_listener = try files.on_did_files_change.listenDisposable(self, onDidFilesChange);
        self.working_copy_file_listener = try service.on_did_run.listenDisposable(self, onDidRunFileOperation);
    }
    pub fn unbindWorkingCopyFileService(self: *EditorOpening) void {
        if (self.working_copy_file_listener) |listener| listener.dispose();
        self.working_copy_file_listener = null;
        if (self.file_changes_listener) |listener| listener.dispose();
        self.file_changes_listener = null;
        self.file_operation_service = null;
        while (self.pending_file_operations.items.len > 0) self.pending_file_operations.items[0].dispose();
        self.pending_file_operations.clearAndFree(self.allocator);
    }
    fn onDidFilesChange(event: file_types.FileChangesEvent, self: *EditorOpening) !void {
        var scratch = std.heap.ArenaAllocator.init(self.allocator);
        defer scratch.deinit();
        self.handleFileChanges(try event.nativeFileChanges(scratch.allocator()));
    }

    fn onDidRunFileOperation(event: @import("../../workingCopy/common/workingCopyFileService.zig").WorkingCopyFileEvent, self: *EditorOpening) !void {
        if (event.operation != .MOVE and event.operation != .DELETE) return;
        // The upstream listener awaits replacement; native provider mutations
        // complete synchronously. Deliver the immutable operation at the next
        // window turn, so a file undo cannot destroy its initiating editor
        // while that editor's undo/redo or code-action call is on the stack.
        const pending = try self.allocator.create(PendingFileOperation);
        errdefer self.allocator.destroy(pending);
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        errdefer arena.deinit();
        const a = arena.allocator();
        const pairs = try a.alloc(@import("../../workingCopy/common/workingCopyFileService.zig").SourceTargetPair, event.files.len);
        for (event.files, pairs) |pair, *owned| owned.* = .{ .source = if (pair.source) |source| try resource_uri.clone(a, source) else null, .target = try resource_uri.clone(a, pair.target) };
        pending.* = .{ .owner = self, .arena = arena, .operation = event.operation, .pairs = pairs };
        errdefer for (pending.leases.items) |*reference| reference.dispose();
        // Keep restored target models alive through the deferred editor
        // replacement, including clean copies otherwise eligible for disposal.
        if (event.operation == .MOVE) for (self.part.group_views.items) |pane| for (pane.tabs.items) |tab| {
            if (tab.file_input == null) continue;
            const resource = tab.editor.model.uri();
            for (pairs) |pair| if (pair.source) |source| {
                const moved = (try resource_uri.mapMovedResource(a, resource, source, pair.target, self.ignoresFilePathCasing(resource))) orelse continue;
                if (try self.text_model_resolver.acquireExisting(moved)) |reference| {
                    var owned = reference;
                    errdefer owned.dispose();
                    try pending.leases.append(a, owned);
                }
            };
        };
        // ArrayList allocations above belong to the local arena which is
        // transferred together with the pending operation.
        pending.arena = arena;
        try self.pending_file_operations.append(self.allocator, pending);
        pending.task = .{ .queue = self.window_events, .context = pending, .run = PendingFileOperation.run, .progress = true };
        pending.task.post();
    }

    fn ignoresFilePathCasing(self: *const EditorOpening, resource: std.Uri) bool {
        const files = self.file_operation_service orelse return false;
        return !files.hasCapability(resource, @import("../../../../platform/files/common/files.zig").FileSystemProviderCapabilities.PathCaseSensitive);
    }

    fn handleMovedFile(self: *EditorOpening, source: std.Uri, target: std.Uri) !void {
        var scratch = std.heap.ArenaAllocator.init(self.allocator);
        defer scratch.deinit();
        const a = scratch.allocator();
        const active_group_id = self.part.service.activeGroup().id;
        defer if (self.part.service.getGroup(active_group_id)) |restored| self.part.service.activateGroup(restored);
        const group_ids = try a.alloc(GroupIdentifier, self.part.group_views.items.len);
        for (self.part.group_views.items, group_ids) |pane, *id| id.* = pane.group.id;
        const Item = struct { replacement: EditorReplacement, view_state: @import("../../../../editor/browser/widget/codeEditor/codeEditorWidgetTerminal.zig").ICodeEditorViewState };
        for (group_ids) |id| {
            const group = self.part.service.getGroup(id) orelse continue;
            const pane = self.part.viewForGroup(group) orelse continue;
            const active = group.model.activeEditor();
            var active_replacement: ?[]const u8 = null;
            var replacements: std.ArrayList(Item) = .empty;
            for (pane.tabs.items) |tab| {
                const resource = EditorResourceAccessor.getOriginalUri(tab.input, .{}) orelse continue;
                const moved = (try resource_uri.mapMovedResource(a, resource, source, target, self.ignoresFilePathCasing(resource))) orelse continue;
                const result = (try tab.input.rename(group.id, moved)) orelse continue;
                const path = try resource_uri.fsPath(result.resource, a);
                try replacements.append(a, .{ .replacement = .{ .editor = tab.input, .resource = path, .options = .{ .pinned = group.model.isPinned(.{ .editor = tab.input }), .preserve_focus = true } }, .view_state = try tab.editor.saveViewState(a) });
                if (active == tab.input) active_replacement = path;
            }
            for (replacements.items) |item| {
                try self.replaceEditors(&.{item.replacement}, id);
                for (pane.tabs.items) |tab| if (self.tabMatchesPath(tab, item.replacement.resource)) {
                    if (tab.file_input != null) try tab.editor.restoreViewState(item.view_state);
                    break;
                };
            }
            // Rename of an inactive tab must not make it active, and moving
            // the active tab restores the same group-specific selection.
            if (active_replacement) |path| {
                for (pane.tabs.items) |tab| if (self.tabMatchesPath(tab, path)) {
                    try pane.activateTab(tab);
                    break;
                };
            } else if (active) |input| if (pane.tabForInput(input)) |tab| try pane.activateTab(tab);
        }
    }

    fn deletedResourceMatches(self: *EditorOpening, a: Allocator, resource: std.Uri, source: std.Uri, moved_to: ?std.Uri) !bool {
        const ignore_case = self.ignoresFilePathCasing(resource);
        if (moved_to) |target| if (try resource_uri.isEqualOrParent(resource, target, a, ignore_case)) return false;
        return resource_uri.isEqualOrParent(resource, source, a, ignore_case);
    }

    // TextFileEditorModel registers once per model in VS Code. Terminal
    // panes and resolver entries share an EditorDocument and each holds
    // a reference to its single registration until it releases the input.
    pub fn acquireWorkingDocument(self: *EditorOpening, document: *editor_mod.EditorDocument) void {
        if (self.text_file_service.notifications) |service| document.undo_redo.setNotificationService(service);
        self.working_copies.acquireWorkingCopy(text_file_model.workingCopyInterface(document)) catch {};
    }

    pub fn releaseWorkingDocument(self: *EditorOpening, document: *editor_mod.EditorDocument) void {
        _ = self.working_copies.releaseWorkingCopy(text_file_model.workingCopyInterface(document));
    }

    pub fn attachDiffServices(self: *EditorOpening, widget: *editor_pane.DiffWidget) !void {
        try self.code_editor.instantiation.invokeFunction(editor_pane.DiffWidget.attachServices, .{ widget, self.diff_editor_registry });
    }

    fn configureTab(self: *EditorOpening, tab: *Tab) void {
        self.editor_configuration.applyToTab(tab);
        if (tab.diff) |diff| self.attachDiffServices(diff.widget) catch {};
    }

    /// A new mounted pane takes one reference to each writable document.
    /// Updating a comparison in place only refreshes its contribution bindings.
    pub fn configureNewTab(self: *EditorOpening, tab: *Tab) void {
        self.configureTab(tab);
        self.registerWorkingCopy(tab);
    }

    pub fn paneRegistration(self: *EditorOpening) GroupView.PaneLifecycle.Registration {
        const Registration = struct {
            fn configure(context: *anyopaque, tab: *Tab) void {
                const opening: *EditorOpening = @ptrCast(@alignCast(context));
                opening.configureNewTab(tab);
            }

            fn release(context: *anyopaque, tab: *Tab) void {
                const opening: *EditorOpening = @ptrCast(@alignCast(context));
                opening.unregisterWorkingCopy(tab);
            }
        };
        return .{ .context = self, .configure = Registration.configure, .release = Registration.release };
    }

    pub fn registerWorkingCopy(self: *EditorOpening, tab: *Tab) void {
        for (0..tab.workingCopyCount()) |index| {
            const document = tab.workingCopyAt(index) orelse continue;
            self.acquireWorkingDocument(document);
        }
    }

    pub fn unregisterWorkingCopy(self: *EditorOpening, tab: *Tab) void {
        for (0..tab.workingCopyCount()) |index| {
            const document = tab.workingCopyAt(index) orelse continue;
            self.releaseWorkingDocument(document);
        }
    }

    /// EditorService.closeEditor targets the requested group even when a
    /// different group has focus. The group handles dirty confirmation.
    fn closeEditor(self: *EditorOpening, group_id: GroupIdentifier, input: *EditorInput, preserve_focus: bool) !void {
        const group = self.part.service.getGroup(group_id) orelse return;
        const pane = self.part.viewForGroup(group) orelse return;
        const tab = pane.tabForInput(input) orelse return;
        const actions = self.group_actions;
        try pane.closeEditorsWithOptions(&.{tab}, actions.dialog_service.*, actions.closeContext(), .{ .preserve_focus = preserve_focus });
    }

    fn handleDeletedFile(self: *EditorOpening, source: std.Uri, moved_to: ?std.Uri) !void {
        var scratch = std.heap.ArenaAllocator.init(self.allocator);
        defer scratch.deinit();
        const a = scratch.allocator();
        var to_close: std.ArrayList(struct { group: GroupIdentifier, input: *EditorInput }) = .empty;
        for (self.part.group_views.items) |pane| for (pane.tabs.items) |tab| {
            if (tab.input.isDirty()) continue;
            var matches = false;
            if (tab.file_input != null) matches = try self.deletedResourceMatches(a, tab.editor.model.uri(), source, moved_to) else if (tab.diff) |diff| {
                for ([_]text_diff_editor_mod.SideInput{ diff.original_input, diff.modified_input }) |side| {
                    if (side != .file) continue;
                    if (try self.deletedResourceMatches(a, side.resolve().model.uri(), source, moved_to)) matches = true;
                }
            }
            if (matches) try to_close.append(a, .{ .group = pane.group.id, .input = tab.input });
        };
        for (to_close.items) |item| try self.closeEditor(item.group, item.input, true);
    }

    pub fn cancel(self: *EditorOpening) void {
        self.link_open_task.schedule(null);
        if (self.pending_link_open) |pending| self.allocator.free(pending.encoded_uri);
        self.pending_link_open = null;
        while (self.pending_opens.pop()) |job| job.read.cancel();
        self.cancelPendingResourceOpen();
        self.cancelPendingDiff();
        self.cancelReloadJobs();
    }

    pub fn deinit(self: *EditorOpening) void {
        self.unbindWorkingCopyFileService();
        for (self.pending_save_reloads.items) |entry| entry.owner = null;
        self.pending_save_reloads.deinit(self.allocator);
        self.cancel();
        if (self.diff_worker) |worker| {
            worker.deinit();
            self.allocator.destroy(worker);
        }
        self.diff_cache.deinit();
        self.pending_opens.deinit(self.allocator);
        self.reload_jobs.deinit(self.allocator);
    }

    pub fn ensureDiffWorker(self: *EditorOpening) !*DiffWorker {
        if (self.diff_worker) |worker| return worker;
        const instance = try self.allocator.create(DiffWorker);
        instance.* = DiffWorker.init();
        instance.attachWindow(self.window_events);
        self.diff_worker = instance;
        return instance;
    }

    /// Restored panes take the same configuration, language, worker and
    /// working-copy registration path as fresh panes after mounting.
    pub fn configureRestoredTab(self: *EditorOpening, tab: *Tab) !void {
        if (tab.isMultiDiff()) {
            const multi = self.multi_diff_opener orelse return error.MultiDiffUnavailable;
            try multi.bind_restored(multi.context, tab);
        } else if (tab.diff) |diff| {
            for ([_]text_diff_editor_mod.SideInput{ diff.original_input, diff.modified_input }) |side| try self.text_model_resolver.registerDocument(side.resolve(), side.interface().isReadonly());
            try self.configureSingleDiff(diff.widget);
        } else {
            try self.code_editor.attach(tab.editor);
            if (tab.file_input != null) try self.text_model_resolver.registerDocument(tab.editor.document, false);
        }
        self.configureNewTab(tab);
    }

    /// Fresh, restored and refreshed diff panes configure both actual
    /// sub-editors through the ordinary code-editor service binding.
    fn configureSingleDiff(self: *EditorOpening, widget: *editor_pane.DiffWidget) !void {
        try self.code_editor.attach(widget.original_editor);
        try self.code_editor.attach(widget.modified_editor);
        try self.attachDiffModel(widget.view_model);
    }

    fn attachDiffModel(self: *EditorOpening, model: *@import("../../../../editor/browser/widget/diffEditor/diffEditorViewModel.zig").DiffEditorViewModel) !void {
        model.attachWorker(try self.ensureDiffWorker(), &self.diff_cache, self.window_events);
    }

    fn resolveFileDocument(self: *EditorOpening, resource: diff_provider.SnapshotSource.Resource, text: []const u8) !*editor_mod.EditorDocument {
        const existing = try self.text_model_resolver.acquireExisting(resource.uri);
        var reference = existing orelse try self.text_model_resolver.createResolvedModelReference(resource.uri, resource.path, text, false);
        defer reference.dispose();
        const document = TextModelResolverService.documentOf(reference);
        if (existing == null) {
            if (resource.encoding) |name| document.setEncoding(name);
        }
        document.retain();
        return document;
    }

    /// Consumes the provider's virtual document source on all outcomes.
    /// Opens two file operands as one diff editor, preserving original/modified
    /// order (`code --diff original modified`). The snapshot source reads both
    /// files and marks them as working-file resources; the existing diff pane
    /// owns the side order and labels.
    pub fn openFileDiff(self: *EditorOpening, original_path: []const u8, modified_path: []const u8) !void {
        const DiffSource = struct {
            allocator: Allocator,
            io: std.Io,
            original_path: []u8,
            modified_path: []u8,

            fn read(context: *anyopaque, allocator: Allocator) anyerror!diff_provider.SnapshotSource.Texts {
                const state: *@This() = @ptrCast(@alignCast(context));
                const original = try std.Io.Dir.cwd().readFileAlloc(state.io, state.original_path, allocator, .limited(256 * 1024 * 1024));
                errdefer allocator.free(original);
                const modified = try std.Io.Dir.cwd().readFileAlloc(state.io, state.modified_path, allocator, .limited(256 * 1024 * 1024));
                errdefer allocator.free(modified);
                const original_resource = try allocator.dupe(u8, state.original_path);
                errdefer allocator.free(original_resource);
                const modified_resource = try allocator.dupe(u8, state.modified_path);
                return .{
                    .original = original,
                    .modified = modified,
                    .original_resource = .{
                        .path = original_resource,
                        .uri = .{ .scheme = "file", .path = .{ .raw = original_resource } },
                        .is_working_file = true,
                    },
                    .modified_resource = .{
                        .path = modified_resource,
                        .uri = .{ .scheme = "file", .path = .{ .raw = modified_resource } },
                        .is_working_file = true,
                    },
                };
            }

            fn destroy(context: *anyopaque) void {
                const state: *@This() = @ptrCast(@alignCast(context));
                state.allocator.free(state.original_path);
                state.allocator.free(state.modified_path);
                state.allocator.destroy(state);
            }
        };

        const source = try self.allocator.create(DiffSource);
        errdefer self.allocator.destroy(source);
        const original_copy = try self.allocator.dupe(u8, original_path);
        errdefer self.allocator.free(original_copy);
        const modified_copy = try self.allocator.dupe(u8, modified_path);
        errdefer self.allocator.free(modified_copy);
        source.* = .{
            .allocator = self.allocator,
            .io = self.io,
            .original_path = original_copy,
            .modified_path = modified_copy,
        };
        try self.requestOpenSnapshotDiff(
            if (self.configuration) |config| config.* else null,
            modified_copy,
            .{ .context = source, .read = DiffSource.read, .destroy = DiffSource.destroy },
            std.fs.path.basename(original_copy),
            std.fs.path.basename(modified_copy),
        );
    }

    pub fn hasSnapshotDiff(self: *EditorOpening, path: []const u8, left: []const u8, right: []const u8) bool {
        return (EditorService{ .part = self.part }).findDiffTab(path, left, right) != null;
    }

    /// Terminal comparisons capture the shared working document on the
    /// window thread. An unmounted document can still have a live reference.
    /// Fall back to the editor service's file identity for path aliases.
    pub fn snapshotWorkingText(self: *EditorOpening, path: []const u8) !?@import("../../../../base/common/strings.zig").String {
        if (try self.text_model_resolver.acquireExisting(.{ .scheme = "file", .path = .{ .raw = path } })) |reference| {
            var owned = reference;
            defer owned.dispose();
            return try owned.object.textEditorModel.getValue(.TextDefined, true);
        }
        const input = self.findOpenInput(path) orelse return null;
        return try input.document.model.getValue(.TextDefined, true);
    }

    pub fn requestOpenSnapshotDiff(self: *EditorOpening, configuration: ?IConfigurationService, path: []const u8, source: diff_provider.SnapshotSource, left: []const u8, right: []const u8) !void {
        return self.requestOpenSnapshotDiffInGroup(configuration, path, source, left, right, self.part.service.activeGroup().id);
    }

    fn requestOpenSnapshotDiffInGroup(self: *EditorOpening, configuration: ?IConfigurationService, path: []const u8, source: diff_provider.SnapshotSource, left: []const u8, right: []const u8, group: GroupIdentifier) !void {
        var source_owned = true;
        errdefer if (source_owned) source.destroy(source.context);
        const previous_read = self.takePendingOpen(group);
        defer if (previous_read) |read| read.cancel();
        self.cancelPendingDiff();
        const options = text_diff_editor_mod.computeConfigurationForResource(configuration, .{ .resource = path });
        const worker = try self.ensureDiffWorker();
        const path_copy = try self.allocator.dupe(u8, path);
        errdefer self.allocator.free(path_copy);
        const left_copy = try self.allocator.dupe(u8, left);
        errdefer self.allocator.free(left_copy);
        const right_copy = try self.allocator.dupe(u8, right);
        errdefer self.allocator.free(right_copy);
        const now = @import("../../../../base/common/timeCompat.zig").milliTimestamp(self.window_events.io);
        // The snapshot worker runs before a DiffEditorWidget exists. Pass
        // the layout's effective showMoves to the provider, keeping the
        // configured value for the widget when its group is resized.
        var computation = options;
        if (self.part.activeView()) |pane| computation.show_moves = options.show_moves and options.renderSideBySide(pane.contentDimensions().width);
        source_owned = false;
        const request = try DiffProvider.computeResolvedDiff(worker, &self.diff_cache, source, computation, .{
            .context = self,
            .run = diffCompleted,
        }, now);
        self.pending_diff = .{
            .request = request,
            .options = options,
            .path = path_copy,
            .left = left_copy,
            .right = right_copy,
            .group = group,
        };
        self.diff_progress = .{ .queue = self.window_events, .context = self, .run = showDiffProgress };
        self.diff_progress.schedule(now + 1000);
    }

    fn showDiffProgress(context: *anyopaque, _: i64, _: bool) bool {
        const self: *EditorOpening = @ptrCast(@alignCast(context));
        const pending = self.pending_diff orelse return false;
        self.setStatusHint("Computing diff for {s}...", .{std.fs.path.basename(pending.path)});
        return true;
    }

    fn diffModelsResolved(context: *anyopaque, failure: ?anyerror) void {
        const self: *EditorOpening = @ptrCast(@alignCast(context));
        var pending = self.pending_diff_models.?;
        self.pending_diff_models = null;
        defer self.ui_window.requestPresentation();
        defer pending.resolution.dispose();
        const source = pending.source;
        source.finishResolution(self, &pending.resolution, failure) catch |err| {
            self.setStatusHint("Open diff failed: {s}", .{@errorName(err)});
        };
    }

    pub fn isResolvingDiff(self: *const EditorOpening) bool {
        return self.pending_diff_models != null or self.pending_diff != null;
    }

    pub fn cancelPendingDiff(self: *EditorOpening) void {
        if (self.pending_diff_models) |pending| {
            self.pending_diff_models = null;
            var resolution = pending.resolution;
            resolution.dispose();
            ResourceDiff.destroy(pending.source);
        }
        const pending = self.pending_diff orelse return;
        self.pending_diff = null;
        pending.request.cancel();
        self.diff_progress.schedule(null);
        self.allocator.free(pending.path);
        self.allocator.free(pending.left);
        self.allocator.free(pending.right);
    }

    fn diffCompleted(context: *anyopaque, request: *DiffProvider.Request, result: ?text_diff_editor_mod.IDocumentDiff) bool {
        const self: *EditorOpening = @ptrCast(@alignCast(context));
        const pending = self.pending_diff orelse return false;
        if (pending.request != request) return false;
        self.pending_diff = null;
        self.diff_progress.schedule(null);
        defer {
            self.allocator.free(pending.path);
            self.allocator.free(pending.left);
            self.allocator.free(pending.right);
        }
        const computed = result orelse {
            if (request.failure) |err| self.setStatusHint("Open diff failed: {s}", .{@errorName(err)}) else self.setStatusHint("Diff computation failed", .{});
            return true;
        };
        const group = self.part.service.getGroup(pending.group) orelse return false;
        const pane = self.part.viewForGroup(group) orelse return false;
        const show_moves = pending.options.show_moves and pending.options.renderSideBySide(pane.contentDimensions().width);
        const editors = EditorService{ .part = self.part, .opening = self };
        editors.openSnapshotDiffWithDiff(self.view_factory, self.io, pending.path, request.original, request.modified, pending.left, pending.right, pending.options, if (show_moves == request.options.show_moves) computed else null, pending.group, .{ .original = request.original_resource, .modified = request.modified_resource }) catch |err| {
            self.setStatusHint("Open diff failed: {s}", .{@errorName(err)});
            return true;
        };
        self.clearStatusHint();
        return true;
    }

    fn samePath(self: *EditorOpening, left: []const u8, right: []const u8) bool {
        return text_files.samePath(self.allocator, self.io, left, right);
    }

    fn tabMatchesPath(self: *EditorOpening, tab: *Tab, path: []const u8) bool {
        if (tab.file_input) |input| if (self.samePath(input.document.path, path)) return true;
        if (tab.image_input) |input| if (self.samePath(input.path, path)) return true;
        return false;
    }

    fn findOpenInput(self: *EditorOpening, path: []const u8) ?*FileEditorInput {
        return (EditorService{ .part = self.part }).findResolvedFileInput(self.io, path);
    }

    fn findOpenImageInput(self: *EditorOpening, path: []const u8) ?editor_pane.ResourceInput {
        return (EditorService{ .part = self.part }).findOpenImageInput(self.io, path);
    }

    pub fn setStatusHint(self: *EditorOpening, comptime fmt: []const u8, args: anytype) void {
        var buffer: [256]u8 = undefined;
        const message = std.fmt.bufPrint(&buffer, fmt, args) catch return;
        self.statusbar.showHint(message);
    }

    pub fn clearStatusHint(self: *EditorOpening) void {
        self.statusbar.showHint("");
    }

    fn openExistingImageInput(
        self: *EditorOpening,
        path: []const u8,
        existing: editor_pane.ResourceInput,
        options: OpenOptions,
    ) !void {
        if (try self.copyToSide(existing.base, options)) |opened| {
            const tab = opened.tab.?;
            tab.setOptions(paneOptions(options));
            tab.setImageRuntime(self.images);
            if (!options.preserve_focus) opened.pane.focus();
            try self.history.add(path);
            self.pruneTabs(opened.pane.group.id);
            return;
        }
        const opened = try self.part.service.openEditor(
            existing.base,
            self.opening_group,
            .{ .reveal_if_visible = options.reveal_if_visible, .open = .{ .pinned = options.pinned, .active = true, .preserve_focus = options.preserve_focus and options.preferred_group == .side } },
        );
        const pane = self.part.viewForGroup(opened.group) orelse return error.GroupPaneMissing;
        if (pane.tabForInput(opened.result.editor)) |tab| {
            tab.setOptions(paneOptions(options));
            try pane.activateTab(tab);
            tab.setImageRuntime(self.images);
            if (!options.preserve_focus) tab.focusEditor();
        }
        try self.history.add(path);
        self.pruneTabs(pane.group.id);
    }

    fn findGroup(self: *EditorOpening, options: OpenOptions) !void {
        self.opening_group = try @import("../common/editorGroupFinder.zig").findGroup(self.group_actions, self.configuration, options);
    }

    fn targetView(self: *EditorOpening) ?*GroupView {
        return self.viewForTarget(self.opening_group);
    }

    fn viewForTarget(self: *EditorOpening, target: ?*EditorGroup) ?*GroupView {
        if (target) |group| return self.part.viewForGroup(group);
        return self.part.activeView();
    }

    fn restoreModalFocus(self: *EditorOpening, options: OpenOptions) void {
        if (!options.preserve_focus) return;
        if (self.part.modal.view) |view| self.part.service.activateGroup(view.group);
    }

    fn closeEmptyModal(self: *EditorOpening) void {
        const view = self.part.modal.view orelse return;
        if (view.group.model.count() == 0) self.part.collapseGroup(view, self.group_actions.transfer);
    }

    /// Opens an input kept alive by its owning service. Preferences keeps
    /// its singleton input across closing and reopening the Settings pane.
    pub fn openInputEditor(self: *EditorOpening, input: *EditorInput, options: OpenOptions) !void {
        if (std.mem.eql(u8, input.type_id, FileEditorInput.TYPE_ID)) {
            const file: *FileEditorInput = @ptrCast(@alignCast(input.impl.?));
            return self.openExistingInput(file.document.path, file, options);
        }
        if (std.mem.eql(u8, input.type_id, text_diff_editor_mod.TextResourceEditorInput.ID)) {
            const resource: *text_diff_editor_mod.TextResourceEditorInput = @ptrCast(@alignCast(input.impl.?));
            return self.openTextResourceInput(resource, options);
        }
        var consumed = false;
        return self.mountInput(input, options, &consumed);
    }

    /// Takes ownership of a newly created input, including when a matching
    /// editor is already mounted or pane construction fails.
    pub fn openOwnedInput(self: *EditorOpening, input: *EditorInput, options: OpenOptions, release: *const fn (*EditorInput) void) !void {
        var consumed = false;
        defer if (!consumed) release(input);
        try self.mountInput(input, options, &consumed);
    }

    fn mountInput(self: *EditorOpening, input: *EditorInput, options: OpenOptions, consumed: *bool) !void {
        const registry = self.panes orelse return error.EditorPaneRegistryUnavailable;
        const descriptor = registry.getEditorPane(input.type_id) orelse return error.UnsupportedEditorInput;
        try self.findGroup(options);
        defer self.restoreModalFocus(options);
        errdefer self.closeEmptyModal();
        const opened = try self.part.service.openEditor(input, self.opening_group, .{ .reveal_if_visible = options.reveal_if_visible, .open = .{ .pinned = options.pinned, .active = true, .preserve_focus = options.preserve_focus and options.preferred_group == .side } });
        // Roll the group back before destroying a partially mounted tab.
        var owned_tab: ?*Tab = null;
        var mounted = false;
        errdefer if (opened.result.is_new and !mounted) {
            _ = opened.group.model.closeEditor(input, .UNKNOWN, true) catch {};
            if (owned_tab) |tab| tab.deinit();
        };
        const pane = self.part.viewForGroup(opened.group) orelse return error.GroupPaneMissing;
        if (!opened.result.is_new) {
            if (input == opened.result.editor) consumed.* = true;
            if (pane.tabForInput(opened.result.editor)) |tab| {
                tab.setOptions(paneOptions(options));
                if (tab.registered_pane) |control| {
                    if (control.set_input_options) |apply| apply(control.context, input);
                }
                try pane.activateTab(tab);
                if (!options.preserve_focus) pane.focus();
            }
            self.pruneTabs(pane.group.id);
            return;
        }
        const dims = pane.contentDimensions();
        const tab = try descriptor.createPane(input, .{ .width = dims.width, .height = dims.height, .window = self.window_events, .preserve_focus = options.preserve_focus });
        tab.setOptions(paneOptions(options));
        consumed.* = true;
        owned_tab = tab;
        try pane.addTab(tab);
        mounted = true;
        owned_tab = null;
        try pane.activateTab(tab);
        if (!options.preserve_focus) pane.focus();
        self.pruneTabs(pane.group.id);
    }

    fn openResourcePane(self: *EditorOpening, factory: editor_pane_registry.ResourceInputFactory, path: []const u8, options: OpenOptions, window: ?*@import("../../../../base/common/windowDispatch.zig").Queue) !void {
        const handle = try factory.create(self.allocator, path);
        var input_owned = true;
        defer if (input_owned) handle.dispose(handle.context);

        const opened = try self.part.service.openEditor(
            handle.base,
            self.opening_group,
            .{ .reveal_if_visible = options.reveal_if_visible, .open = .{ .pinned = options.pinned, .active = true, .preserve_focus = options.preserve_focus and options.preferred_group == .side } },
        );
        var owned_tab: ?*Tab = null;
        var mounted = false;
        errdefer if (opened.result.is_new and !mounted) {
            _ = opened.group.model.closeEditor(handle.base, .UNKNOWN, true) catch {};
            if (owned_tab) |tab| tab.deinit();
        };
        const pane = self.part.viewForGroup(opened.group) orelse return error.GroupPaneMissing;
        if (!opened.result.is_new) {
            if (pane.tabForInput(opened.result.editor)) |tab| {
                tab.setOptions(paneOptions(options));
                try pane.activateTab(tab);
                tab.setImageRuntime(self.images);
                if (!options.preserve_focus) tab.focusEditor();
            }
            try self.history.add(path);
            self.pruneTabs(pane.group.id);
            return;
        }

        const dimensions = pane.contentDimensions();
        const tab = try pane.createPaneAt(handle.base, .{ .width = dimensions.width, .height = dimensions.height, .window = window });
        tab.setOptions(paneOptions(options));
        input_owned = false;
        owned_tab = tab;
        try tab.view.setStatusBarVisible(false);
        try pane.addTab(tab);
        owned_tab = null;
        mounted = true;
        self.configureTab(tab);
        try pane.activateTab(tab);
        if (!options.preserve_focus) pane.focus();
        try self.history.add(path);
        self.pruneTabs(pane.group.id);
    }

    pub fn openTextResourceInput(self: *EditorOpening, input: *text_diff_editor_mod.TextResourceEditorInput, options: OpenOptions) !void {
        try self.text_model_resolver.registerDocument(input.document, input.base.isReadonly());
        const previous_read = self.takePendingOpen(self.part.service.activeGroup().id);
        defer if (previous_read) |read| read.cancel();
        self.cancelPendingDiff();
        const opened = try self.part.service.openEditor(input.interface(), null, .{ .open = .{ .pinned = true, .active = true } });
        const pane = self.part.viewForGroup(opened.group) orelse return error.GroupPaneMissing;
        if (!opened.result.is_new) {
            if (pane.tabForInput(opened.result.editor)) |tab| {
                tab.setOptions(paneOptions(options));
                try applyTextEditorOptions(options, tab.editor);
                try pane.activateTab(tab);
                pane.focus();
            }
            return;
        }
        var mounted = false;
        errdefer if (!mounted) {
            _ = opened.group.model.closeEditor(input.interface(), .UNKNOWN, true) catch null;
            pane.syncActivePane();
        };
        const dimensions = pane.contentDimensions();
        const tab = try Tab.initResourceFromInput(self.view_factory, self.allocator, input, dimensions.width, dimensions.height);
        var tab_owned = true;
        errdefer if (tab_owned) tab.deinit();
        tab.setOptions(paneOptions(options));
        try applyTextEditorOptions(options, tab.editor);
        try self.code_editor.attach(tab.editor);
        try tab.view.setStatusBarVisible(false);
        tab.setImageRuntime(self.images);
        try pane.addTab(tab);
        tab_owned = false;
        mounted = true;
        self.configureNewTab(tab);
        tab.ensureControllers() catch {};
        pane.focus();
    }

    // The group finder has already chosen the neighbour. Reuse a mounted
    // tab there or copy the control with its view state into that group.
    fn copyToSide(self: *EditorOpening, input: *EditorInput, options: OpenOptions) !?OpenedTextEditor {
        if (options.preferred_group != .side) return null;
        const destination = self.targetView() orelse return error.GroupPaneMissing;
        const Prepare = struct {
            options: OpenOptions,
            fn apply(context: *anyopaque, tab: *Tab) anyerror!void {
                const prepare: *@This() = @ptrCast(@alignCast(context));
                tab.setOptions(paneOptions(prepare.options));
                try applyTextEditorOptions(prepare.options, tab.editor);
            }
        };
        var prepare = Prepare{ .options = options };
        var host = self.group_actions.transfer.copy;
        host.prepare = .{ .context = &prepare, .run = Prepare.apply };
        for (self.part.group_views.items) |pane| {
            const tab = pane.tabForInput(input) orelse continue;
            const copy = if (pane == destination) tab else try destination.copyEditor(tab, .{ .pinned = options.pinned, .active = true, .preserve_focus = options.preserve_focus }, host);
            copy.setOptions(paneOptions(options));
            try applyTextEditorOptions(options, copy.editor);
            try destination.activateTab(copy);
            return .{ .pane = destination, .tab = copy, .is_new = false };
        }
        return null;
    }

    fn openExistingInput(self: *EditorOpening, path: []const u8, existing: *FileEditorInput, options: OpenOptions) !void {
        const service = EditorService{ .part = self.part };
        if (service.findOpenFileInput(self.io, path)) |mounted| {
            if (try self.copyToSide(&mounted.base, options)) |opened| return self.finishTextEditorOpen(path, opened, options);
            const target_missing_view = if (self.opening_group) |group| blk: {
                const pane = self.part.viewForGroup(group) orelse break :blk true;
                break :blk pane.tabForInput(&mounted.base) == null;
            } else false;
            if ((self.part.modal.view != null and !self.part.service.activeGroup().model.contains(.{ .input = &mounted.base }, .{})) or target_missing_view) {
                const size = (self.targetView() orelse return error.GroupPaneMissing).contentDimensions();
                const editor = try Editor.createViewFromDocument(mounted.document, size.width, size.height, .{ .reserve_scrollbar = true });
                return self.openCreatedTextEditor(path, editor, options, self.opening_group);
            }
            try self.finishTextEditorOpen(path, try service.openExistingFileInput(mounted, options, self.opening_group), options);
        } else {
            const size = (self.targetView() orelse return error.GroupPaneMissing).contentDimensions();
            const editor = try Editor.createViewFromDocument(existing.document, size.width, size.height, .{ .reserve_scrollbar = true });
            try self.openCreatedTextEditor(path, editor, options, self.opening_group);
        }
    }

    fn openCreatedTextEditor(self: *EditorOpening, path: []const u8, editor: *Editor, options: OpenOptions, group: ?*EditorGroup) !void {
        var actual = editor;
        var owned = true;
        defer if (owned) {
            actual.deinit();
            self.allocator.destroy(actual);
        };
        if (try self.text_model_resolver.acquireExisting(editor.model.uri())) |value| {
            var reference = value;
            defer reference.dispose();
            const document = TextModelResolverService.documentOf(reference);
            if (document != editor.document) {
                const size = (self.viewForTarget(group) orelse return error.GroupPaneMissing).contentDimensions();
                actual = try Editor.createViewFromDocument(document, size.width, size.height, .{ .reserve_scrollbar = true });
                editor.deinit();
                self.allocator.destroy(editor);
            }
        } else try self.text_model_resolver.registerDocument(editor.document, false);
        try self.code_editor.attach(actual);
        const service = EditorService{ .part = self.part };
        owned = false; // openTextEditor consumes the editor on all outcomes
        try self.finishTextEditorOpen(path, try service.openTextEditor(self.view_factory, actual, options, self.images, group), options);
    }

    fn finishTextEditorOpen(self: *EditorOpening, path: []const u8, opened: OpenedTextEditor, options: OpenOptions) !void {
        if (opened.tab) |tab| {
            tab.setOptions(paneOptions(options));
            tab.setImageRuntime(self.images);
            if (opened.is_new) {
                self.configureNewTab(tab);
            }
            try tab.ensureControllers();
            if (self.editor_resolver) |resolver| {
                if (options.override_editor_id) |override_id| {
                    try resolver.resolveTextEditor(opened.pane.group.id, tab.input, override_id);
                } else if (!options.force_text and opened.is_new) {
                    const resolved_id = try resolver.resolveDefaultEditorId(self.allocator, path, false);
                    defer self.allocator.free(resolved_id);
                    if (!std.mem.eql(u8, resolved_id, "default")) {
                        try resolver.resolveTextEditor(opened.pane.group.id, tab.input, resolved_id);
                    }
                }
            }
            // EditorPanes.doOpenEditor hands focus to the pane after setInput.
            // Group focus also notifies the terminal workbench where to route keys.
            if (!options.preserve_focus) opened.pane.focus();
        }
        try self.history.add(path);
        const group_id = opened.pane.group.id;
        if (opened.tab) |tab| if (options.on_text_editor_opened) |callback| callback.complete(tab.editor.interface());
        self.pruneTabs(group_id);
    }

    fn resourceInputFactory(self: *const EditorOpening, path: []const u8, options: OpenOptions) ?editor_pane_registry.ResourceInputFactory {
        if (options.force_text) return null;
        const factory = (self.panes orelse return null).resourceInputFor(path) orelse return null;
        if (factory.editor_id.len == 0) return factory;
        if (options.override_editor_id) |id| {
            return if (std.mem.eql(u8, id, factory.editor_id)) factory else null;
        }
        const resolver = self.editor_resolver orelse return factory;
        const default_id = resolver.resolveDefaultEditorId(self.allocator, path, false) catch return factory;
        defer self.allocator.free(default_id);
        return if (std.mem.eql(u8, default_id, factory.editor_id)) factory else null;
    }

    fn resourceInputForEditor(self: *const EditorOpening, path: []const u8, editor_id: []const u8) ?editor_pane_registry.ResourceInputFactory {
        const factory = (self.panes orelse return null).resourceInputFor(path) orelse return null;
        if (!std.mem.eql(u8, factory.editor_id, editor_id)) return null;
        return factory;
    }

    pub fn openPathWithOptions(self: *EditorOpening, path: []const u8, options: OpenOptions) !void {
        try self.findGroup(options);
        defer self.restoreModalFocus(options);
        errdefer self.closeEmptyModal();
        self.cancelPendingDiff();
        self.history.recordActiveNavigation(.USER);
        if (self.resourceInputFactory(path, options)) |factory| {
            if (self.findOpenImageInput(path)) |existing| {
                return self.openExistingImageInput(path, existing, options);
            }
            return self.openResourcePane(factory, path, options, null);
        }
        if (self.findOpenInput(path)) |existing| {
            return self.openExistingInput(path, existing, options);
        }
        const size = (self.targetView() orelse return error.GroupPaneMissing).contentDimensions();
        const resource: std.Uri = .{ .scheme = "file", .path = .{ .raw = path } };
        if (try self.text_model_resolver.acquireExisting(resource)) |reference| {
            var held = reference;
            defer held.dispose();
            const editor = try Editor.createViewFromDocument(TextModelResolverService.documentOf(held), size.width, size.height, .{ .reserve_scrollbar = true });
            return self.openCreatedTextEditor(path, editor, options, self.opening_group);
        }
        var loaded = try self.text_file_service.resolve(path, true);
        defer loaded.deinit(self.allocator);
        try self.openLoadedTextEditor(path, &loaded, options, self.opening_group);
    }

    /// Portable resource replacement for the default text-editor override.
    /// Open the replacement in the nominated group before closing the old
    /// input, preserving its sequential index and REPLACE close context.
    pub fn replaceEditors(self: *EditorOpening, replacements: []const EditorReplacement, group_id: GroupIdentifier) !void {
        const group = self.part.service.getGroup(group_id) orelse return;
        const destination = self.part.viewForGroup(group) orelse return;
        for (replacements) |item| {
            const old = destination.tabForInput(item.editor) orelse continue;
            var options = item.options;
            if (options.override_editor_id) |id| {
                if (!self.samePath(item.resource, item.editor.resource orelse continue)) return error.ReplacementNotSupported;
                if (old.isImage()) {
                    // Image previews are separate resource-backed inputs.
                    // Reopening one as text replaces it like the failed-load
                    // button and the working-copy rename path.
                    if (!std.mem.eql(u8, id, DEFAULT_EDITOR_ASSOCIATION.id)) continue;
                    options.override_editor_id = null;
                    options.force_text = true;
                } else if (self.resourceInputForEditor(item.resource, id)) |factory| {
                    try self.replaceWithResourceInput(destination, group, old, item, factory, options);
                    continue;
                } else {
                    // A text-backed custom editor shares the original input. Keep
                    // its working copy, selection, preview and sticky state intact.
                    const resolver = self.editor_resolver orelse return error.ReplacementNotSupported;
                    try resolver.resolveTextEditor(group_id, old.input, id);
                    self.ui_window.requestPresentation();
                    continue;
                }
            }
            const index = group.model.indexOf(.{ .input = item.editor }) orelse continue;
            const sticky = group.model.isSticky(.{ .editor = item.editor });
            self.part.service.activateGroup(group);
            const wants_resource_input = self.resourceInputFactory(item.resource, options) != null;
            var replacement: ?*Tab = null;
            // A resolved input may already be open in another group.
            // Copy its mounted view, not the input pointer without a pane.
            outer: for (self.part.group_views.items) |pane| {
                for (pane.tabs.items) |tab| {
                    if (wants_resource_input) {
                        const input = tab.image_input orelse continue;
                        if (!self.samePath(input.path, item.resource)) continue;
                    } else {
                        const input = tab.file_input orelse continue;
                        if (!self.samePath(input.document.path, item.resource)) continue;
                    }
                    replacement = if (pane == destination) tab else try destination.copyEditor(tab, .{ .pinned = options.pinned, .active = true }, self.group_actions.transfer.copy);
                    break :outer;
                }
            }
            const already_open = replacement != null;
            if (replacement) |tab| {
                try destination.activateTab(tab);
                if (options.pinned) _ = try group.model.pin(tab.input);
                try self.history.add(item.resource);
            } else {
                // Keep the source preview alive until its explicit REPLACE
                // close. Opening another unpinned preview would otherwise
                // dispose the source before this transaction can use it.
                var open_options = options;
                open_options.pinned = true;
                open_options.preferred_group = .source;
                try self.openPathWithOptions(item.resource, open_options);
                replacement = destination.activeTab();
            }
            const tab = replacement orelse return error.EditorOpeningUnavailable;
            if (tab == old or tab.input == old.input) return error.ReplacementNotSupported;
            try self.part.closeEditorWithContext(destination, old, .REPLACE, self.group_actions.transfer);
            if (sticky) _ = try group.model.stick(tab.input) else if (!options.pinned and !already_open and !tab.input.isDirty()) _ = try group.model.unpin(tab.input);
            _ = try group.model.moveEditor(tab.input, @intCast(index));
            destination.syncActivePane();
            if (!options.preserve_focus) destination.focus();
        }
    }

    fn replaceWithResourceInput(
        self: *EditorOpening,
        destination: *GroupView,
        group: *EditorGroup,
        old: *Tab,
        item: EditorReplacement,
        factory: editor_pane_registry.ResourceInputFactory,
        options: OpenOptions,
    ) !void {
        const index = group.model.indexOf(.{ .input = old.input }) orelse return;
        const sticky = group.model.isSticky(.{ .editor = old.input });
        const pinned = group.model.isPinned(.{ .editor = old.input });
        self.part.service.activateGroup(group);

        var replacement: ?*Tab = null;
        if (self.findOpenImageInput(item.resource)) |existing| {
            if (destination.tabForInput(existing.base)) |tab| replacement = tab;
        }
        if (replacement) |tab| {
            try destination.activateTab(tab);
            if (pinned) _ = try group.model.pin(tab.input);
            try self.history.add(item.resource);
        } else {
            var open_options = options;
            open_options.preferred_group = .source;
            open_options.pinned = true;
            open_options.preserve_focus = true;
            open_options.force_text = false;
            open_options.override_editor_id = factory.editor_id;
            // Opening the path through the normal resource editor path keeps
            // the pane, terminal image and serializer ownership in one place.
            const existing = self.findOpenImageInput(item.resource);
            if (existing != null) {
                const previous_group = self.opening_group;
                self.opening_group = group;
                defer self.opening_group = previous_group;
                try self.openResourcePane(factory, item.resource, open_options, null);
            } else {
                try self.openPathWithOptions(item.resource, open_options);
            }
            replacement = destination.activeTab();
        }
        const tab = replacement orelse return error.EditorOpeningUnavailable;
        if (tab == old or tab.input == old.input or tab.image_input == null) return error.ReplacementNotSupported;
        try self.part.closeEditorWithContext(destination, old, .REPLACE, self.group_actions.transfer);
        if (sticky) _ = try group.model.stick(tab.input);
        if (!pinned) _ = try group.model.unpin(tab.input);
        _ = try group.model.moveEditor(tab.input, @intCast(index));
        destination.syncActivePane();
        if (!options.preserve_focus) destination.focus();
    }

    /// The quick access SIDE_GROUP target uses the configured split direction,
    /// reuses an existing group when available, then opens there. An already
    /// resolved input shares its model via EditorGroupView.copyEditor.
    pub fn requestOpenEditor(self: *EditorOpening, path: []const u8, options: OpenOptions, target: EditorTarget) !void {
        var resolved = options;
        switch (target) {
            .active => {},
            .side => resolved.preferred_group = .side,
            .auxiliary_window => return error.AuxiliaryWindowUnavailable,
        }
        try self.requestOpenPath(path, resolved);
    }

    pub fn requestOpenPathWithOptions(self: *EditorOpening, path: []const u8, options: OpenOptions) void {
        self.requestOpenPath(path, options) catch |err| self.setStatusHint("Open failed: {s}", .{@errorName(err)});
    }

    fn requestOpenPath(self: *EditorOpening, path: []const u8, options: OpenOptions) !void {
        try self.findGroup(options);
        defer self.restoreModalFocus(options);
        const group = self.opening_group orelse self.part.service.activeGroup();
        const previous_read = self.takePendingOpen(group.id);
        defer if (previous_read) |read| read.cancel();
        self.cancelPendingDiff();
        self.clearStatusHint();
        // Image tabs load their payload through `ImagePreviewPane.initAsync`;
        // constructing the tab itself does no file I/O.
        if (self.resourceInputFactory(path, options)) |factory| {
            if (self.findOpenImageInput(path)) |existing| {
                self.history.recordActiveNavigation(.USER);
                self.openExistingImageInput(path, existing, options) catch |err| {
                    self.setStatusHint("Open failed: {s}", .{@errorName(err)});
                };
                return;
            }
            self.history.recordActiveNavigation(.USER);
            self.openResourcePane(factory, path, options, self.window_events) catch |err| {
                self.setStatusHint("Open failed: {s}", .{@errorName(err)});
            };
            return;
        }
        if (self.findOpenInput(path)) |existing| {
            self.history.recordActiveNavigation(.USER);
            self.openExistingInput(path, existing, options) catch |err| {
                self.setStatusHint("Open failed: {s}", .{@errorName(err)});
            };
            return;
        }

        const read = TextFileRead.startWithListener(self.text_file_service, path, true, .{ .context = self, .queue = self.window_events, .run = openReadCompleted }) catch |err| {
            self.setStatusHint("Open failed: {s}", .{@errorName(err)});
            return;
        };
        self.pending_opens.append(self.allocator, .{ .group = group.id, .read = read, .options = options }) catch |err| {
            read.cancel();
            self.setStatusHint("Open failed: {s}", .{@errorName(err)});
            return;
        };
        self.setStatusHint("Opening {s}...", .{std.fs.path.basename(path)});
    }

    pub fn requestOpenResourceUri(self: *EditorOpening, resource: std.Uri, label: []const u8) !void {
        try self.requestOpenResourceUriAt(resource, label, null);
    }

    /// IOpenerService adapter. Defer the actual editor activation until the
    /// current DOM event has returned, since opening a preview can dispose
    /// the code editor and hover that initiated it.
    pub const OpenerAdapter = struct {
        opening: *EditorOpening,
        pub fn interface(self: OpenerAdapter) @import("../../../../platform/opener/common/opener.zig").IOpenerService {
            return .{ .context = self.opening, .open_resource = open };
        }
        fn open(context: *anyopaque, resource: resource_uri.Components, selection: ?@import("../../../../platform/editor/common/editor.zig").ITextEditorSelection) void {
            const self: *EditorOpening = @ptrCast(@alignCast(context));
            var uri = @import("../../../../base/common/uri.zig").URI.from(self.allocator, .{ .scheme = resource.scheme, .authority = resource.authority, .path = resource.path, .query = resource.query, .fragment = resource.fragment }, false) catch return;
            defer uri.deinit();
            const encoded = uri.toStringEncoded(self.allocator) catch return;
            if (self.pending_link_open) |pending| self.allocator.free(pending.encoded_uri);
            self.pending_link_open = .{ .encoded_uri = encoded, .selection = selection };
            if (self.link_open_task.queue == null) self.link_open_task = .{ .queue = self.window_events, .context = self, .run = run, .progress = true };
            self.link_open_task.post();
        }
        fn run(context: *anyopaque, _: i64, _: bool) bool {
            const self: *EditorOpening = @ptrCast(@alignCast(context));
            const pending = self.pending_link_open orelse return false;
            self.pending_link_open = null;
            defer self.allocator.free(pending.encoded_uri);
            const resource = std.Uri.parse(pending.encoded_uri) catch return false;
            if (std.mem.eql(u8, resource.scheme, "http") or std.mem.eql(u8, resource.scheme, "https")) {
                if (self.external_opener) |opener| {
                    opener.requestOpen(pending.encoded_uri) catch {};
                } else _ = @import("../../../../platform/opener/common/opener.zig").openExternal(self.allocator, self.io, pending.encoded_uri) catch false;
            } else if (!std.mem.eql(u8, resource.scheme, "command")) {
                var scratch = std.heap.ArenaAllocator.init(self.allocator);
                defer scratch.deinit();
                const path = resource_uri.path(resource, scratch.allocator()) catch return false;
                self.requestOpenResourceUriAt(resource, std.fs.path.basename(path), pending.selection) catch |err| self.setStatusHint("Open failed: {s}", .{@errorName(err)});
            }
            self.ui_window.requestPresentation();
            return true;
        }
    };

    /// Shared opener path: files use their normal editable input, while
    /// virtual resources resolve through ITextModelService in the same way
    /// as opening the original side of a diff.
    pub fn requestOpenResourceUriAt(self: *EditorOpening, resource: std.Uri, label: []const u8, selection: ?@import("../../../../platform/editor/common/editor.zig").ITextEditorSelection) !void {
        var options = OpenOptions{ .force_text = selection != null };
        if (selection) |text_selection| @import("../common/editorService.zig").applyTextEditorSelection(&options, text_selection);
        try self.requestOpenResourceUriWithOptions(resource, label, options);
    }

    pub fn requestOpenCodeEditor(context: *anyopaque, request: @import("../../../../editor/browser/services/codeEditorService.zig").OpenCodeEditorOptions) !void {
        const self: *EditorOpening = @ptrCast(@alignCast(context));
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const path = try resource_uri.path(request.resource, a);
        const options = OpenOptions{
            .pinned = request.pinned,
            .preserve_focus = request.preserve_focus,
            .force_text = true,
            .selection_model = if (request.selection_utf16 == null) request.selection else null,
            .selection_range_utf16 = request.selection_utf16,
            .selection_source = request.selection_source,
            .on_text_editor_opened = request.on_opened,
        };
        if (request.side_by_side) {
            if (std.mem.eql(u8, request.resource.scheme, "file")) {
                try self.requestOpenEditor(try resource_uri.fsPath(request.resource, a), options, .side);
                return;
            }
            const source = self.part.activeView() orelse return;
            const direction = self.group_actions.preferredSideBySideDirection();
            const destination = try self.part.findGroup(.{ .direction = direction }, source, false) orelse try self.group_actions.newEmptyGroup(direction);
            destination.focus();
        }
        try self.requestOpenResourceUriWithOptions(request.resource, std.fs.path.basename(path), options);
    }

    fn requestOpenResourceUriWithOptions(self: *EditorOpening, resource: std.Uri, label: []const u8, options: OpenOptions) !void {
        const previous_read = self.takePendingOpen(self.part.service.activeGroup().id);
        defer if (previous_read) |read| read.cancel();
        self.cancelPendingDiff();
        if (std.mem.eql(u8, resource.scheme, "file")) {
            var arena = std.heap.ArenaAllocator.init(self.allocator);
            defer arena.deinit();
            const path = try @import("../../../../base/common/stdUri.zig").fsPath(resource, arena.allocator());
            self.requestOpenPathWithOptions(path, options);
            return;
        }
        const owned_label = try self.allocator.dupe(u8, label);
        errdefer self.allocator.free(owned_label);
        const request = try self.text_model_resolver.createModelReference(resource, .{ .context = self, .complete = resourceOpenCompleted });
        self.pending_resource_open = .{ .request = request, .label = owned_label, .options = options };
        self.setStatusHint("Opening {s}...", .{label});
    }

    fn resourceOpenCompleted(context: *anyopaque, result: @import("../../../../editor/common/services/resolverService.zig").ModelReferenceResult) void {
        const self: *EditorOpening = @ptrCast(@alignCast(context));
        const pending = self.pending_resource_open orelse {
            if (result == .resolved) {
                var reference = result.resolved;
                reference.dispose();
            }
            return;
        };
        self.pending_resource_open = null;
        defer self.allocator.free(pending.label);
        self.clearStatusHint();
        self.finishResourceOpen(result, pending.label, pending.options) catch |err| self.setStatusHint("Open failed: {s}", .{@errorName(err)});
        self.ui_window.requestPresentation();
    }

    fn finishResourceOpen(self: *EditorOpening, result: @import("../../../../editor/common/services/resolverService.zig").ModelReferenceResult, label: []const u8, options: OpenOptions) !void {
        const reference = switch (result) {
            .resolved => |value| value,
            .failure => |err| return err,
        };
        const input = try text_diff_editor_mod.TextResourceEditorInput.initFromReference(self.allocator, reference, label);
        defer input.destroy();
        try self.openTextResourceInput(input, options);
        if (self.part.activeView()) |pane| if (pane.activeTab()) |tab| {
            if (options.on_text_editor_opened) |callback| callback.complete(tab.editor.interface());
        };
    }

    pub fn cancelPendingOpen(self: *EditorOpening) void {
        if (self.takePendingOpen(self.part.service.activeGroup().id)) |read| read.cancel();
    }

    // A replacement publishes its own request before it waits for the
    // retired read. No callback can observe that read as the new request.
    fn takePendingOpen(self: *EditorOpening, group: GroupIdentifier) ?*TextFileRead {
        const read = for (self.pending_opens.items, 0..) |job, i| {
            if (job.group == group) break self.pending_opens.swapRemove(i).read;
        } else null;
        if (read) |old| old.completion.detach();
        self.cancelPendingResourceOpen();
        return read;
    }

    fn cancelPendingResourceOpen(self: *EditorOpening) void {
        if (self.pending_resource_open) |pending| {
            self.pending_resource_open = null;
            pending.request.cancel();
            self.allocator.free(pending.label);
        }
    }

    /// Starts one external-change reload per path and queues at most one
    /// follow-up reload if another change arrives while a read is in flight
    /// (matching upstream `TextFileEditorModelManager.queueModelReload`).
    fn requestFileReload(self: *EditorOpening, path: []const u8) void {
        for (self.reload_jobs.items) |*job| {
            if (self.samePath(job.read.path, path)) {
                job.rerun = true;
                return;
            }
        }
        const input = self.findOpenInput(path) orelse return;
        const model = text_file_model.TextFileEditorModel.fromDocument(input.document);
        const preferred = if (model) |file| file.preferred_encoding else null;
        const read = TextFileRead.startWithEncoding(self.text_file_service, path, false, preferred, .{ .context = self, .queue = self.window_events, .run = reloadCompleted }) catch return;
        self.reload_jobs.append(self.allocator, .{ .read = read }) catch read.cancel();
    }

    fn scheduleReloadAfterSave(self: *EditorOpening, document: *editor_mod.EditorDocument, path: []const u8) void {
        for (self.pending_save_reloads.items) |entry| {
            if (self.samePath(entry.path, path)) return;
        }
        const model = text_file_model.TextFileEditorModel.fromDocument(document) orelse return;
        const entry = self.allocator.create(PendingSaveReload) catch return;
        const owned_path = self.allocator.dupe(u8, path) catch {
            self.allocator.destroy(entry);
            return;
        };
        entry.* = .{ .allocator = self.allocator, .owner = self, .path = owned_path };
        self.pending_save_reloads.append(self.allocator, entry) catch {
            self.allocator.free(owned_path);
            self.allocator.destroy(entry);
            return;
        };
        model.joinPendingSave(.{ .context = entry, .complete = PendingSaveReload.complete }) catch {
            if (std.mem.indexOfScalar(*PendingSaveReload, self.pending_save_reloads.items, entry)) |idx| {
                _ = self.pending_save_reloads.swapRemove(idx);
            }
            self.allocator.free(owned_path);
            self.allocator.destroy(entry);
        };
    }

    fn reloadCompleted(context: *anyopaque, job: *TextFileRead) bool {
        const self: *EditorOpening = @ptrCast(@alignCast(context));
        const index = for (self.reload_jobs.items, 0..) |entry, i| {
            if (entry.read == job) break i;
        } else unreachable;
        var rerun = self.reload_jobs.swapRemove(index).rerun;
        defer job.destroy();
        defer if (rerun) {
            if (self.findOpenInput(job.path)) |input| {
                if (!input.document.isDirty()) {
                    self.requestFileReload(job.path);
                } else {
                    if (input.document.hasPendingSave()) {
                        self.scheduleReloadAfterSave(input.document, job.path);
                    }
                    var saved_uri = input.document.model.uri();
                    saved_uri.scheme = "showModifications";
                    if (self.text_model_resolver.acquireExisting(saved_uri) catch null) |reference| {
                        var owned = reference;
                        defer owned.dispose();
                        self.requestFileReload(job.path);
                    }
                }
            }
        };
        var content = job.awaitResult() catch |err| {
            const input = self.findOpenInput(job.path) orelse return false;
            if (input.document.isDirty()) return false;
            const model = text_file_model.TextFileEditorModel.fromDocument(input.document) orelse return false;
            model.setOrphaned(err == error.FileNotFound);
            return false;
        };
        defer content.deinit(self.allocator);
        const input = self.findOpenInput(job.path) orelse return false;
        if (text_file_model.TextFileEditorModel.fromDocument(input.document)) |model| {
            if (model.preferred_encoding != job.options.preferred) {
                rerun = true;
                return false;
            }
        }
        var saved_uri = input.document.model.uri();
        saved_uri.scheme = "showModifications";
        if (self.text_model_resolver.acquireExisting(saved_uri) catch null) |reference| {
            var owned = reference;
            defer owned.dispose();
            _ = TextModelResolverService.documentOf(owned).replaceGeneratedContents(content.text) catch {};
        }
        if (input.document.isDirty()) {
            if (input.document.hasPendingSave()) {
                self.scheduleReloadAfterSave(input.document, job.path);
            } else {
                input.document.markConflict();
            }
        } else {
            if (text_file_model.TextFileEditorModel.fromDocument(input.document)) |model| {
                model.resolveFromContent(content.text, content.encoding, content.disk_version, false) catch {};
            }
        }
        return true;
    }

    fn cancelReloadJobs(self: *EditorOpening) void {
        while (self.reload_jobs.pop()) |job| job.read.cancel();
    }

    fn openLoadedTextEditor(self: *EditorOpening, path: []const u8, loaded: *const text_files.ResolvedTextFile, options: OpenOptions, group: ?*EditorGroup) !void {
        const size = (self.viewForTarget(group) orelse return error.GroupPaneMissing).contentDimensions();
        const resolved: editor_mod.LoadedText = .{
            .text = loaded.text,
            .encoding_name = @tagName(loaded.encoding),
            .absolute_path = loaded.absolute_path,
            .disk_version = loaded.disk_version,
        };
        const editor = try Editor.createWithLanguageCatalogFromLoadedText(
            self.allocator,
            self.io,
            &resolved,
            path,
            size.width,
            size.height,
            self.code_editor.language_catalog.*,
            .{ .reserve_scrollbar = true, .undo_store = try self.text_model_resolver.undoRedoStore() },
        );
        try self.openCreatedTextEditor(path, editor, options, group);
    }

    /// Drains completed async reads on the TUI thread. Returns true when a
    /// result was applied and a repaint is needed.
    fn openReadCompleted(context: *anyopaque, read: *TextFileRead) bool {
        const self: *EditorOpening = @ptrCast(@alignCast(context));
        const job = for (self.pending_opens.items, 0..) |pending, i| {
            if (pending.read == read) break self.pending_opens.swapRemove(i);
        } else unreachable;
        defer read.destroy();
        const group = self.part.service.getGroup(job.group) orelse return false;
        var options = job.options;
        if (group != self.part.service.activeGroup()) options.preserve_focus = true;
        defer self.closeEmptyModal();
        defer self.restoreModalFocus(options);
        var loaded = read.awaitResult() catch |err| {
            self.setStatusHint("Open failed: {s}", .{@errorName(err)});
            return true;
        };
        defer loaded.deinit(self.allocator);
        self.history.recordActiveNavigation(.USER);
        self.openLoadedTextEditor(read.path, &loaded, options, group) catch |err| {
            self.setStatusHint("Open failed: {s}", .{@errorName(err)});
            return true;
        };
        self.clearStatusHint();
        return true;
    }

    /// Handles external file changes: clean open editors are reloaded, dirty
    /// ones keep the user's in-memory content (upstream marks the conflict).
    fn handleFileChanges(self: *EditorOpening, changes: []const @import("../../../../platform/files/common/files.zig").FileChange) void {
        for (changes) |change| {
            if (change.type == .DELETED) continue;
            // FSEvents can report a pre-existing path as ADDED on its first
            // event because it has no initial directory snapshot. For an open
            // editor that is a content change just like UPDATED.
            self.ui_window.requestPresentation();
            for (self.part.group_views.items) |pane| {
                for (pane.tabs.items) |tab| {
                    if (tab.isImage()) {
                        const image_path = tab.imagePath() orelse continue;
                        if (self.samePath(image_path, change.resource)) tab.reloadImage();
                        continue;
                    }
                    if (tab.markdown_preview) |preview| {
                        preview.resource_changed(preview.context, change.resource);
                    }
                }
            }
            if (self.findOpenInput(change.resource)) |input| {
                if (input.document.isDirty()) {
                    if (input.document.hasPendingSave()) {
                        self.scheduleReloadAfterSave(input.document, change.resource);
                    } else {
                        input.document.markConflict();
                    }
                    var saved_uri = input.document.model.uri();
                    saved_uri.scheme = "showModifications";
                    if (self.text_model_resolver.acquireExisting(saved_uri) catch null) |reference| {
                        var owned = reference;
                        defer owned.dispose();
                        self.requestFileReload(change.resource);
                    }
                } else {
                    self.requestFileReload(change.resource);
                }
            }
        }
    }

    /// Removes tab views whose input the group model no longer contains. This
    /// is needed when a preview editor is replaced by the next preview.
    fn pruneTabs(self: *EditorOpening, id: GroupIdentifier) void {
        // Disposing a replaced preview can yield to another editor
        // operation, including closing the group.
        while (self.part.service.getGroup(id)) |group| {
            const view = self.part.viewForGroup(group) orelse return;
            var index = view.tabs.items.len;
            while (index > 0) {
                index -= 1;
                const tab = view.tabs.items[index];
                if (view.group.model.contains(.{ .input = tab.input }, .{})) continue;
                const active = view.activeTab() == tab;
                _ = view.removeTab(tab);
                if (active) view.syncActivePane();
                self.group_actions.transfer.copy.lifecycle.discard(tab);
                break;
            } else return;
        }
    }
};

const DiffOperand = @import("../common/editorService.zig").DiffOperand;
const ResourceDiff = struct {
    group: GroupIdentifier,
    arena: std.heap.ArenaAllocator,
    io: std.Io,
    left: Side,
    right: Side,

    const Side = struct {
        resource: diff_provider.SnapshotSource.Resource,
        label: []const u8,
        text: ?[]const u8,
        unresolved: ?std.Uri,
        encoding: text_files.ReadEncoding,
        untitled: ?@import("../../../../editor/common/services/resolverService.zig").ModelReference,

        const Loaded = struct { text: []const u8, resource: diff_provider.SnapshotSource.Resource };

        fn read(self: Side, io: std.Io, a: std.mem.Allocator) !Loaded {
            if (self.text) |value| return .{ .text = value, .resource = self.resource };
            const bytes = try std.Io.Dir.cwd().readFileAlloc(io, self.resource.path, a, .unlimited);
            defer a.free(bytes);
            const decoded = try @import("../../textfile/common/encoding.zig").decodeTextWithEncoding(a, bytes, try self.encoding.select(a, bytes)) orelse return error.BinaryFile;
            var resource = self.resource;
            resource.encoding = @tagName(decoded.encoding);
            return .{ .text = decoded.text, .resource = resource };
        }
    };

    fn create(opening: *EditorOpening, lhs: DiffOperand, rhs: DiffOperand) !*ResourceDiff {
        const self = try opening.allocator.create(ResourceDiff);
        errdefer opening.allocator.destroy(self);
        self.* = .{
            .group = opening.part.service.activeGroup().id,
            .arena = .init(opening.allocator),
            .io = @import("../../../../base/common/windowDispatch.zig").backingIo(opening.io),
            .left = undefined,
            .right = undefined,
        };
        errdefer self.arena.deinit();
        self.left = try self.side(opening, lhs);
        errdefer if (self.left.untitled) |*ref| ref.dispose();
        self.right = try self.side(opening, rhs);
        return self;
    }

    fn side(self: *ResourceDiff, opening: *EditorOpening, operand: DiffOperand) !Side {
        const a = self.arena.allocator();
        const models = opening.text_model_resolver.interface();
        var untitled = if (operand == .untitled) try opening.untitled.create(a, models, "", null) else null;
        errdefer if (untitled) |*ref| ref.dispose();
        const uri = switch (operand) {
            .resource, .saved => |uri| uri,
            .labeled_resource => |value| value.resource,
            .clipboard => |clip| clip.resource,
            .untitled => untitled.?.object.textEditorModel.uri(),
        };
        const path = try a.dupe(u8, if (std.mem.eql(u8, uri.scheme, "file")) try resource_uri.fsPath(uri, a) else try uri.path.toRawMaybeAlloc(a));
        var identity = try resource_uri.clone(a, uri);
        var label: []const u8 = std.fs.path.basename(path);
        var text: ?[]const u8 = null;
        switch (operand) {
            .saved => {
                identity.scheme = "showModifications";
                label = try std.fmt.allocPrint(a, "{s} (in file)", .{label});
            },
            .clipboard => |clip| {
                identity.scheme = try std.fmt.allocPrint(a, "clipboardCompare{d}", .{opening.clipboard_comparisons});
                opening.clipboard_comparisons += 1;
                label = "Clipboard";
                text = try a.dupe(u8, clip.text);
            },
            .untitled => text = "",
            .resource, .labeled_resource => {
                if (operand == .labeled_resource) label = try a.dupe(u8, operand.labeled_resource.label);
                if (models.acquireModelReference(uri)) |value| {
                    var ref = value;
                    defer ref.dispose();
                    var contents = try ref.object.textEditorModel.getValue(null, false);
                    defer contents.deinit();
                    text = try a.dupe(u8, contents.items);
                } else |err| if (err != error.UnableToResolveResource) return err;
            },
        }
        const working = std.mem.eql(u8, identity.scheme, "file");
        var encoding: text_files.ReadEncoding = .{};
        if (text == null and (working or operand == .saved)) {
            const input = opening.findOpenInput(path);
            const file = if (input) |active| text_file_model.TextFileEditorModel.fromDocument(active.document) else null;
            encoding = opening.text_file_service.readEncoding(path, if (file) |model| model.currentEncoding() else null);
        }
        return .{
            .untitled = untitled,
            .encoding = encoding,
            .resource = .{ .path = path, .uri = identity, .is_working_file = working },
            .label = label,
            .text = text,
            .unresolved = if (operand != .saved and !working and text == null) identity else null,
        };
    }

    fn finishResolution(self: *ResourceDiff, opening: *EditorOpening, resolution: *const DiffModelResolution, failure: ?anyerror) !void {
        {
            errdefer destroy(self);
            if (failure) |err| return err;
            for ([_]*Side{ &self.left, &self.right }, resolution.references) |operand, reference| {
                const ref = reference orelse continue;
                var contents = try ref.object.textEditorModel.getValue(null, false);
                defer contents.deinit();
                operand.text = try self.arena.allocator().dupe(u8, contents.items);
            }
        }
        try self.open(opening);
    }

    fn open(self: *ResourceDiff, opening: *EditorOpening) !void {
        try opening.requestOpenSnapshotDiffInGroup(if (opening.configuration) |service| service.* else null, self.right.resource.path, .{ .context = self, .read = read, .destroy = destroy }, self.left.label, self.right.label, self.group);
    }

    fn read(ctx: *anyopaque, a: std.mem.Allocator) anyerror!diff_provider.SnapshotSource.Texts {
        const self: *ResourceDiff = @ptrCast(@alignCast(ctx));
        const left = try self.left.read(self.io, a);
        const right = try self.right.read(self.io, a);
        return .{ .original = left.text, .modified = right.text, .original_resource = left.resource, .modified_resource = right.resource };
    }

    fn destroy(ctx: *anyopaque) void {
        const self: *ResourceDiff = @ptrCast(@alignCast(ctx));
        const a = self.arena.child_allocator;
        if (self.left.untitled) |*ref| ref.dispose();
        if (self.right.untitled) |*ref| ref.dispose();
        self.arena.deinit();
        a.destroy(self);
    }
};
