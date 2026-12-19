// Port of `src/vs/editor/contrib/gotoSymbol/browser/peek/referencesWidget.ts`.
//
// Terminal adaptation: the browser `ReferenceWidget`'s split view, preview
// `EmbeddedCodeEditorWidget` and `WorkbenchAsyncDataTree` become the shared
// terminal SplitView, a mounted embedded terminal editor and the shared
// AsyncDataTree. The tree uses one combined DOM row renderer because the
// terminal tree registers a single renderer; both upstream templates
// (`FileReferencesRenderer`/`OneReferenceRenderer`) are represented by its
// file and reference row layouts. Browser drag-and-drop, pixel dimensions and
// CSS variables are omitted; theme colors are resolved at the widget boundary.
const std = @import("std");
const ui = @import("ui");
const browser = @import("../../../../browser/editorBrowser.zig");
const references_model = @import("../referencesModel.zig");
const references_tree = @import("referencesTree.zig");
const ReferencesModel = references_model.ReferencesModel;
const FileReferences = references_model.FileReferences;
const OneReference = references_model.OneReference;
const FilePreview = references_model.FilePreview;
const TreeElement = references_model.TreeElement;
const ReferencesTree = references_tree.ReferencesTree;
const TreeInput = references_tree.TreeInput;
const resolver = @import("../../../../common/services/resolverService.zig");
const label_mod = @import("../../../../../platform/label/common/label.zig");
const contextkey = @import("../../../../../platform/contextkey/common/contextkey.zig");
const editor_theme = @import("../../../../common/editorTheme.zig");
const base_color = @import("../../../../../base/common/color.zig");
const theme_service = @import("../../../../../platform/theme/common/themeService.zig");
const PeekViewWidget = @import("../../../peekView/browser/peekView.zig").PeekViewWidget;
const EmbeddedCodeEditorWidget = @import("../../../../browser/widget/codeEditor/embeddedCodeEditorWidget.zig").EmbeddedCodeEditorWidget;
const ViewBinding = @import("../../../../browser/widget/codeEditor/terminalEditorView.zig").ViewBinding;
const Editor = @import("../../../../browser/widget/codeEditor/codeEditorWidgetTerminal.zig").Editor;
const EditorDocument = @import("../../../../browser/widget/codeEditor/codeEditorWidgetTerminal.zig").EditorDocument;
const IEditorView = @import("../../../../browser/widget/codeEditor/terminalEditorView.zig").IEditorView;
const RenderInfo = browser.IViewZone.RenderInfo;
const splitview = @import("../../../../../base/browser/ui/splitview/splitview.zig");
const list = @import("../../../../../base/browser/ui/list/list.zig");
const async_tree = @import("../../../../../base/browser/ui/tree/asyncDataTree.zig");
const lifecycle = @import("../../../../../base/common/lifecycle.zig");
const Emitter = @import("../../../../../base/common/event.zig").Emitter;
const Range = @import("../../../../common/core/range.zig").Range;
const Position = @import("../../../../common/core/position.zig").Position;
const TextModel = @import("../../../../common/model/textModel.zig").TextModel;
const model_mod = @import("../../../../common/model.zig");
const uri_util = @import("../../../../../base/common/stdUri.zig");
const css = @import("referencesWidget_css.zig");
const icon_presentation = @import("../../../../../platform/theme/common/iconPresentation.zig");

pub const LayoutData = struct {
    ratio: f64 = 0.7,
    height_in_lines: usize = 18,

    pub fn fromJSON(raw: []const u8) LayoutData {
        var result = LayoutData{};
        const parsed = std.json.parseFromSlice(std.json.Value, std.heap.page_allocator, raw, .{ .ignore_unknown_fields = true }) catch return result;
        defer parsed.deinit();
        if (parsed.value != .object) return result;
        if (parsed.value.object.get("ratio")) |value| {
            const number: ?f64 = switch (value) {
                .integer => |v| @floatFromInt(v),
                .float => |v| v,
                .number_string => |text| std.fmt.parseFloat(f64, text) catch null,
                else => null,
            };
            if (number) |ratio| if (ratio > 0) {
                result.ratio = @min(ratio, 1.0);
            };
        }
        if (parsed.value.object.get("heightInLines")) |value| {
            const number: ?f64 = switch (value) {
                .integer => |v| @floatFromInt(v),
                .float => |v| v,
                .number_string => |text| std.fmt.parseFloat(f64, text) catch null,
                else => null,
            };
            if (number) |height| if (height >= 1) {
                result.height_in_lines = @intFromFloat(height);
            };
        }
        return result;
    }

    pub fn toJSON(self: LayoutData, allocator: std.mem.Allocator) ![]u8 {
        return std.fmt.allocPrint(allocator, "{{\"ratio\":{d},\"heightInLines\":{d}}}", .{ self.ratio, self.height_in_lines });
    }
};

pub const Services = struct {
    text_model: ?resolver.ITextModelService = null,
    labels: ?label_mod.ILabelService = null,
    configuration: ?@import("../../../../../platform/configuration/common/configuration.zig").IConfigurationService = null,
    context_keys: ?contextkey.IContextKeyService = null,
};

pub const Host = struct {
    context: *anyopaque,
    request_close: *const fn (*anyopaque) void,
};

pub const SelectionKind = enum { goto, show, side, open };
pub const SelectionSource = enum { editor, tree, title };
pub const LocationRef = struct { uri: []const u8, range: Range };
pub const SelectionEvent = struct {
    element: ?*const OneReference = null,
    location: ?LocationRef = null,
    kind: SelectionKind,
    source: SelectionSource,
};

/// A theme view over the parent editor theme that supplies the peek editor
/// background and gutter colors, mirroring the upstream CSS overrides.
const PreviewTheme = struct {
    parent: ?theme_service.IColorTheme = null,
    background: ui.Color = .{ .r = 0, .g = 31, .b = 51 },
    gutter_background: ui.Color = .{ .r = 0, .g = 31, .b = 51 },

    pub fn init(theme: ?theme_service.IColorTheme) PreviewTheme {
        var self = PreviewTheme{};
        self.refresh(theme);
        return self;
    }

    pub fn refresh(self: *PreviewTheme, theme: ?theme_service.IColorTheme) void {
        self.parent = theme;
        const editor_bg = editor_theme.resolveBackground(theme);
        self.background = editor_theme.resolveColorOver(theme, "peekViewEditor.background", .{ 0, 31, 51 }, editor_bg);
        self.gutter_background = editor_theme.resolveColorOver(theme, "peekViewEditorGutter.background", .{ self.background.r, self.background.g, self.background.b }, editor_bg);
    }

    fn colorFromUi(value: ui.Color) base_color.Color {
        return .{ .r = value.r, .g = value.g, .b = value.b, .a = 1 };
    }

    pub fn interface(self: *PreviewTheme) theme_service.IColorTheme {
        const parent = self.parent;
        return .{
            .theme_type = if (parent) |value| value.theme_type else .DARK,
            .label = if (parent) |value| value.label else "peek",
            .tokenColorMap = if (parent) |value| value.tokenColorMap else &.{},
            .tokenFontMap = if (parent) |value| value.tokenFontMap else &.{},
            .semanticHighlighting = if (parent) |value| value.semanticHighlighting else false,
            .context = self,
            .vtable = &vtable,
        };
    }

    fn vtable_getColor(context: *anyopaque, color_id: []const u8, use_default: bool) ?base_color.Color {
        const self: *PreviewTheme = @ptrCast(@alignCast(context));
        if (std.mem.eql(u8, color_id, "editor.background")) return colorFromUi(self.background);
        if (std.mem.eql(u8, color_id, "editorGutter.background")) return colorFromUi(self.gutter_background);
        if (self.parent) |*parent| return parent.getColor(color_id, use_default);
        return null;
    }

    fn vtable_defines(context: *anyopaque, color_id: []const u8) bool {
        const self: *PreviewTheme = @ptrCast(@alignCast(context));
        if (std.mem.eql(u8, color_id, "editor.background") or std.mem.eql(u8, color_id, "editorGutter.background")) return true;
        if (self.parent) |*parent| return parent.defines(color_id);
        return false;
    }

    fn vtable_getTokenColor(context: *anyopaque, index: u32) ?base_color.Color {
        const self: *PreviewTheme = @ptrCast(@alignCast(context));
        if (self.parent) |*parent| return parent.getTokenColor(index);
        return null;
    }

    fn vtable_getTokenStyleMetadata(context: *anyopaque, token_type: []const u8, modifiers: []const []const u8, language: []const u8) ?theme_service.ITokenStyle {
        const self: *PreviewTheme = @ptrCast(@alignCast(context));
        if (self.parent) |*parent| return parent.getTokenStyleMetadata(token_type, modifiers, language);
        return null;
    }

    fn vtable_getRawColor(context: *anyopaque, color_id: []const u8) ?base_color.Color {
        const self: *PreviewTheme = @ptrCast(@alignCast(context));
        if (std.mem.eql(u8, color_id, "editor.background")) return colorFromUi(self.background);
        if (std.mem.eql(u8, color_id, "editorGutter.background")) return colorFromUi(self.gutter_background);
        if (self.parent) |*parent| return parent.getRawColor(color_id);
        return null;
    }

    fn vtable_iconPresenter(context: *anyopaque) ?icon_presentation.IIconPresenter {
        const self: *PreviewTheme = @ptrCast(@alignCast(context));
        if (self.parent) |*parent| return parent.iconPresenter();
        return null;
    }

    const vtable = theme_service.IColorTheme.VTable{
        .getColor = vtable_getColor,
        .defines = vtable_defines,
        .getTokenColor = vtable_getTokenColor,
        .getTokenStyleMetadata = vtable_getTokenStyleMetadata,
        .get_raw_color = vtable_getRawColor,
        .icon_presenter = vtable_iconPresenter,
    };
};

/// Port of `DecorationsManager` from referencesWidget.ts.
const DecorationsManager = struct {
    allocator: std.mem.Allocator,
    editor: *Editor,
    model: *ReferencesModel,
    options: model_mod.ModelDecorationOptions,
    decorations: std.AutoHashMapUnmanaged(u64, *OneReference) = .empty,
    decoration_ignore_set: std.AutoHashMapUnmanaged(usize, void) = .empty,
    editor_listener: usize,
    model_listener: ?usize = null,
    attached_model: ?*TextModel = null,
    owner_id: usize,

    pub fn create(allocator: std.mem.Allocator, editor: *Editor, model: *ReferencesModel) !*DecorationsManager {
        const self = try allocator.create(DecorationsManager);
        errdefer allocator.destroy(self);
        var options = model_mod.ModelDecorationOptions.init("reference-decoration", .NeverGrowsWhenTypingAtEdges);
        options.className = "reference-decoration";
        self.* = .{
            .allocator = allocator,
            .editor = editor,
            .model = model,
            .options = options,
            .editor_listener = undefined,
            .owner_id = @intFromPtr(self),
        };
        self.editor_listener = try editor.on_did_change_model.listen(self, onModelChanged);
        errdefer editor.on_did_change_model.unlisten(self.editor_listener);
        self.attachToCurrentModel();
        return self;
    }

    pub fn deinit(self: *DecorationsManager) void {
        self.editor.on_did_change_model.unlisten(self.editor_listener);
        self.detachModel();
        self.decorations.deinit(self.allocator);
        self.decoration_ignore_set.deinit(self.allocator);
        self.allocator.destroy(self);
    }

    pub fn refresh(self: *DecorationsManager) void {
        self.attachToCurrentModel();
    }

    fn detachModel(self: *DecorationsManager) void {
        if (self.model_listener) |listener| {
            if (self.attached_model) |model| model.removeDidChangeDecorationsListener(listener);
            self.model_listener = null;
        }
        self.removeDecorations();
        self.attached_model = null;
    }

    fn onModelChanged(e: @import("../../../../common/editorCommon.zig").IModelChangedEvent, self: *DecorationsManager) !void {
        _ = e;
        self.attachToCurrentModel();
    }

    fn attachToCurrentModel(self: *DecorationsManager) void {
        self.detachModel();
        const editor_model = self.editor.getModel() orelse return;
        self.attached_model = editor_model;
        const key = uri_util.resourceKey(self.allocator, editor_model.uri()) catch return;
        defer self.allocator.free(key);
        for (self.model.references) |*reference| {
            if (std.mem.eql(u8, reference.uri(), key)) {
                self.addDecorations(reference.parent) catch {};
                return;
            }
        }
    }

    fn addDecorations(self: *DecorationsManager, reference: *FileReferences) !void {
        const editor_model = self.editor.getModel() orelse return;
        if (self.attached_model != editor_model) return;
        self.model_listener = try editor_model.onDidChangeDecorationsWithContextId(self, onDecorationChanged);
        errdefer {
            if (self.model_listener) |listener| editor_model.removeDidChangeDecorationsListener(listener);
            self.model_listener = null;
        }
        const key = uri_util.resourceKey(self.allocator, editor_model.uri()) catch return;
        defer self.allocator.free(key);

        var deltas: std.ArrayListUnmanaged(model_mod.ModelDeltaDecoration) = .empty;
        defer deltas.deinit(self.allocator);
        var references: std.ArrayListUnmanaged(*OneReference) = .empty;
        defer references.deinit(self.allocator);
        for (reference.children) |*child| {
            if (self.decoration_ignore_set.contains(child.id)) continue;
            if (!std.mem.eql(u8, child.uri(), key)) continue;
            try deltas.append(self.allocator, .{ .range = child.range(), .options = &self.options });
            try references.append(self.allocator, child);
        }
        if (deltas.items.len == 0) return;
        const ids = try editor_model.deltaDecorations(&.{}, deltas.items, self.owner_id);
        defer editor_model.getAllocator().free(ids);
        for (ids, 0..) |id, index| {
            if (index < references.items.len) try self.decorations.put(self.allocator, id, references.items[index]);
        }
    }

    fn onDecorationChanged(_: @import("../../../../common/textModelEvents.zig").ModelDecorationsChangedEvent, self: *DecorationsManager) !void {
        const editor_model = self.editor.getModel() orelse return;
        const model = self.attached_model orelse return;
        if (editor_model != model) return;
        var remove_ids: std.ArrayListUnmanaged(u64) = .empty;
        defer remove_ids.deinit(self.allocator);
        var iterator = self.decorations.iterator();
        while (iterator.next()) |entry| {
            const decoration_id = entry.key_ptr.*;
            const reference = entry.value_ptr.*;
            const new_range = model.getDecorationRange(decoration_id) orelse continue;
            if (Range.equalsRange(new_range, reference.range())) continue;
            var ignore = false;
            if (range_spans_multiple_lines(&new_range)) {
                ignore = true;
            } else {
                const current = reference.range();
                const line_length = current.endColumn -| current.startColumn;
                const new_line_length = new_range.endColumn -| new_range.startColumn;
                if (line_length != new_line_length) ignore = true;
            }
            if (ignore) {
                try self.decoration_ignore_set.put(self.allocator, reference.id, {});
                try remove_ids.append(self.allocator, decoration_id);
            } else {
                reference.setRange(new_range);
            }
        }
        for (remove_ids.items) |id| _ = self.decorations.remove(id);
        if (remove_ids.items.len > 0) {
            const allocated = model.deltaDecorations(remove_ids.items, &.{}, self.owner_id) catch return;
            model.getAllocator().free(allocated);
        }
    }

    fn removeDecorations(self: *DecorationsManager) void {
        if (self.attached_model) |model| {
            if (self.decorations.count() > 0) {
                var ids: std.ArrayListUnmanaged(u64) = .empty;
                defer ids.deinit(self.allocator);
                var iterator = self.decorations.keyIterator();
                while (iterator.next()) |id| ids.append(self.allocator, id.*) catch {};
                if (ids.items.len > 0) {
                    const allocated = model.deltaDecorations(ids.items, &.{}, self.owner_id) catch &.{};
                    model.getAllocator().free(allocated);
                }
            }
        }
        self.decorations.clearRetainingCapacity();
    }
};

fn range_spans_multiple_lines(range: *const Range) bool {
    return range.startLineNumber != range.endLineNumber;
}

const RowTemplate = struct {
    surface: *ui.Node,
    file_surface: *ui.Node,
    file_indent: *ui.Node,
    twistie: *ui.Node,
    filename: *ui.Node,
    dirname: *ui.Node,
    count: *ui.Node,
    ref_surface: *ui.Node,
    before: *ui.Node,
    inside: *ui.Node,
    after: *ui.Node,
};

const SplitViewKind = enum { preview, tree };
const SplitLayoutView = struct {
    widget: *ReferenceWidget,
    kind: SplitViewKind,
    minimum: usize = 4,
    maximum: usize = std.math.maxInt(usize),

    pub fn interface(self: *SplitLayoutView) splitview.SplitView(usize).View {
        return .{
            .context = self,
            .get_minimum_size = struct {
                fn get(context: *anyopaque) usize {
                    const view: *SplitLayoutView = @ptrCast(@alignCast(context));
                    return view.minimum;
                }
            }.get,
            .get_maximum_size = struct {
                fn get(context: *anyopaque) usize {
                    const view: *SplitLayoutView = @ptrCast(@alignCast(context));
                    return view.maximum;
                }
            }.get,
            .get_on_did_change = struct {
                fn get(context: *anyopaque) *splitview.ChangeEmitter {
                    const view: *SplitLayoutView = @ptrCast(@alignCast(context));
                    return &view.widget.layout_change;
                }
            }.get,
            .layout_fn = struct {
                fn layout(context: *anyopaque, size: usize, offset: usize, _: ?usize) void {
                    const view: *SplitLayoutView = @ptrCast(@alignCast(context));
                    switch (view.kind) {
                        .preview => {
                            view.widget.preview_width = size;
                            view.widget.preview_offset = offset;
                        },
                        .tree => {
                            view.widget.tree_width = size;
                            view.widget.tree_offset = offset;
                        },
                    }
                }
            }.layout,
            .set_visible = null,
        };
    }
};

pub const ReferenceWidget = struct {
    allocator: std.mem.Allocator,
    editor: *Editor,
    view: *IEditorView,
    services: Services,
    host: Host,
    peek: PeekViewWidget = undefined,
    actions: [1]PeekViewWidget.Action = undefined,
    on_did_select_reference: Emitter(SelectionEvent),
    layout_data: LayoutData,
    layout_change: splitview.ChangeEmitter,
    preview: EmbeddedCodeEditorWidget = undefined,
    preview_theme: PreviewTheme,
    preview_not_available: ?resolver.ModelReference = null,
    preview_model_reference: ?resolver.ModelReference = null,
    preview_request: ?resolver.ModelReferenceRequest = null,
    preview_request_state: ?*PreviewRequestState = null,
    preview_request_generation: u64 = 0,
    preview_pending_reference: ?*const OneReference = null,
    tree: ?*ReferencesTree = null,
    data_source: references_tree.DataSource = .{},
    split_views: [2]SplitLayoutView = undefined,
    split: splitview.SplitView(usize) = undefined,
    model: ?*ReferencesModel = null,
    model_listener: ?@import("../../../../../base/common/event.zig").SignalSubscription = null,
    decorations: ?*DecorationsManager = null,
    theme_listener: ?usize = null,
    preview_focus_listener: usize = 0,
    preview_mouse_listener: usize = 0,
    in_reference_search_key: ?contextkey.IContextKey = null,
    reference_tree_focus_key: ?contextkey.IContextKey = null,
    revealed_reference: ?*const OneReference = null,
    pending_selection: ?*const OneReference = null,
    pending_reveal: ?*const OneReference = null,
    suppress_tree_callback: bool = false,
    closing: bool = false,
    focus_target: enum { tree, preview } = .tree,
    focus_pending: bool = true,
    tree_has_focus: bool = false,
    preview_width: usize = 0,
    preview_offset: usize = 0,
    tree_width: usize = 0,
    tree_offset: usize = 0,
    body_height: usize = 0,
    body_width: usize = 0,
    body_node: ?*ui.Node = null,
    message_node: ?*ui.Node = null,
    preview_node: ?*ui.Node = null,
    tree_node: ?*ui.Node = null,
    sash_node: ?*ui.Node = null,
    message_visible: bool = false,
    has_layout: bool = false,
    last_left: usize = 0,
    last_width: usize = 0,
    last_origin_x: usize = 0,
    last_origin_y: usize = 0,
    last_top_inset: usize = 0,
    viewport_top: f64 = 0,
    tree_rect: ui.Rect = .{},
    render_arena: std.heap.ArenaAllocator,
    sash_drag: ?struct { start_x: usize, start_preview: usize, total: usize } = null,
    last_sash_click: i64 = 0,

    const PreviewRequestState = struct {
        allocator: std.mem.Allocator,
        widget: *ReferenceWidget,
        generation: u64,
        reference: *const OneReference,
    };

    pub fn create(allocator: std.mem.Allocator, editor: *Editor, view: *IEditorView, services: Services, host: Host, layout_data: LayoutData) !*ReferenceWidget {
        const self = try allocator.create(ReferenceWidget);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .editor = editor,
            .view = view,
            .services = services,
            .host = host,
            .on_did_select_reference = Emitter(SelectionEvent).init(allocator),
            .layout_data = layout_data,
            .layout_change = splitview.ChangeEmitter.init(allocator),
            .preview_theme = PreviewTheme.init(view.themeColors()),
            .render_arena = std.heap.ArenaAllocator.init(allocator),
        };
        var cleanup_emitter = true;
        errdefer if (cleanup_emitter) self.on_did_select_reference.deinit();
        var cleanup_layout = true;
        errdefer if (cleanup_layout) self.layout_change.deinit();
        var cleanup_preview = false;
        errdefer if (cleanup_preview) self.preview.deinit();
        var cleanup_tree = false;
        errdefer if (cleanup_tree) if (self.tree) |tree| tree.deinit();
        var cleanup_split = false;
        errdefer if (cleanup_split) self.split.deinit();
        errdefer self.render_arena.deinit();
        errdefer if (self.decorations) |decorations| decorations.deinit();
        errdefer if (self.preview_model_reference) |*reference| reference.dispose();
        errdefer if (self.preview_not_available) |*reference| reference.dispose();
        errdefer if (self.model_listener) |listener| listener.dispose();
        errdefer if (self.in_reference_search_key) |*key| key.dispose();
        errdefer if (self.reference_tree_focus_key) |*key| key.dispose();

        self.preview = try EmbeddedCodeEditorWidget.init(editor, 20, 4);
        cleanup_preview = true;
        if (self.preview.view) |preview_view| preview_view.setThemeColors(self.preview_theme.interface());
        if (services.text_model) |text_model| {
            self.preview_not_available = text_model.createSyntheticDocument("no preview available", "plaintext") catch null;
        }
        self.data_source = .{ .resolver = services.text_model };
        self.tree = try ReferencesTree.init(allocator, "ReferencesWidget", self.data_source.interface(), .{
            .compression_enabled = false,
            .indent = 2,
            .render_indent_guides = .none,
            .enable_sticky_scroll = false,
        });
        cleanup_tree = true;
        const tree = self.tree.?;
        tree.on_change = .{ .context = self, .callback = onTreeChanged };
        tree.setDomRenderer(self.rowRenderer());
        tree.setActivateHandler(self, onTreeActivate);
        tree.tree.view.widget.selection_context = self;
        tree.tree.view.widget.on_selection = onTreeSelection;

        self.split = splitview.SplitView(usize).init(allocator);
        cleanup_split = true;
        self.split_views[0] = .{ .widget = self, .kind = .preview, .minimum = 25 };
        self.split_views[1] = .{ .widget = self, .kind = .tree, .minimum = 13 };
        try self.split.addView(self.split_views[0].interface(), .distribute, null, true);
        try self.split.addView(self.split_views[1].interface(), .distribute, null, true);

        self.actions = .{.{
            .id = "peekview.close",
            .label = "Close",
            .glyph = "×",
            .context = self,
            .run = requestClose,
        }};
        try self.peek.init(allocator, view, &self.actions, .{
            .context = self,
            .layout = layoutBody,
            .remove = removeBody,
            .position = positionBody,
        });
        errdefer self.peek.deinit();
        self.peek.setTitleClickHandler(self, onTitleClick);
        self.theme_listener = try editor.on_did_change_color_theme.listen(self, onThemeChanged);
        errdefer if (self.theme_listener) |listener| editor.on_did_change_color_theme.unlisten(listener);
        self.preview_focus_listener = try self.preview.editor.on_did_change_text_focus.listen(self, onPreviewTextFocus);
        errdefer self.preview.editor.on_did_change_text_focus.unlisten(self.preview_focus_listener);
        self.preview_mouse_listener = try self.preview.editor.on_did_mouse_event.listen(self, onPreviewMouseEvent);
        errdefer self.preview.editor.on_did_mouse_event.unlisten(self.preview_mouse_listener);
        if (services.context_keys) |keys| {
            self.in_reference_search_key = keys.createKey("inReferenceSearchEditor", .{ .boolean = false }) catch null;
            self.reference_tree_focus_key = keys.createKey("referenceTreeFocus", .{ .boolean = false }) catch null;
        }
        self.applyTheme();
        cleanup_emitter = false;
        cleanup_layout = false;
        return self;
    }

    fn requestClose(context: *anyopaque) void {
        const self: *ReferenceWidget = @ptrCast(@alignCast(context));
        self.host.request_close(self.host.context);
    }

    pub fn deinit(self: *ReferenceWidget) void {
        if (self.closing) return;
        self.closing = true;
        if (ViewBinding.currentView(self.editor) == null) self.peek.zone.abandonView();
        self.setModel(null);
        if (self.theme_listener) |listener| {
            self.editor.on_did_change_color_theme.unlisten(listener);
            self.theme_listener = null;
        }
        self.preview.editor.on_did_change_text_focus.unlisten(self.preview_focus_listener);
        self.preview.editor.on_did_mouse_event.unlisten(self.preview_mouse_listener);
        if (self.tree) |tree| {
            tree.deinit();
            self.tree = null;
        }
        self.split.deinit();
        self.layout_change.deinit();
        self.peek.deinit();
        if (self.preview_model_reference) |*reference| reference.dispose();
        self.preview_model_reference = null;
        if (self.preview_request) |request| request.cancel();
        self.preview_request = null;
        self.preview.deinit();
        if (self.preview_not_available) |*reference| reference.dispose();
        self.preview_not_available = null;
        if (self.in_reference_search_key) |*key| {
            key.reset();
            key.dispose();
            self.in_reference_search_key = null;
        }
        if (self.reference_tree_focus_key) |*key| {
            key.reset();
            key.dispose();
            self.reference_tree_focus_key = null;
        }
        self.on_did_select_reference.deinit();
        self.render_arena.deinit();
        self.model = null;
        self.allocator.destroy(self);
    }

    pub fn setTitle(self: *ReferenceWidget, title: []const u8, detail: []const u8) void {
        self.peek.setTitle(title, detail) catch {};
    }

    pub fn setMetaTitle(self: *ReferenceWidget, value: []const u8) void {
        self.peek.setMetaTitle(value) catch {};
    }

    pub fn show(self: *ReferenceWidget, where: Range) void {
        self.peek.show(where.getStartPosition(), self.layout_data.height_in_lines) catch |err| {
            std.log.scoped(.references).warn("Cannot show reference peek: {s}", .{@errorName(err)});
        };
    }

    pub fn hide(self: *ReferenceWidget) void {
        self.peek.zone.hide();
    }

    pub fn position(self: *ReferenceWidget) ?Position {
        return self.peek.zone.position();
    }

    pub fn isVisible(self: *const ReferenceWidget) bool {
        return self.peek.zone.zone_id != null;
    }

    fn setInReferenceSearchEditor(self: *ReferenceWidget, active: bool) void {
        if (self.in_reference_search_key) |key| {
            key.set(.{ .boolean = active });
        }
    }

    fn setReferenceTreeFocus(self: *ReferenceWidget, active: bool) void {
        if (self.reference_tree_focus_key) |key| {
            key.set(.{ .boolean = active });
        }
    }

    fn applyTheme(self: *ReferenceWidget) void {
        const theme = self.view.themeColors();
        const border = editor_theme.resolveColor(theme, "peekView.border", .{ 0, 122, 204 });
        self.peek.style(border);
        self.peek.setHeaderBackground(editor_theme.resolveColor(theme, "peekViewTitle.background", .{ 37, 37, 38 }));
        self.preview_theme.refresh(theme);
        if (self.preview.view) |preview_view| preview_view.setThemeColors(self.preview_theme.interface());
        self.invalidate();
    }

    fn onThemeChanged(_: ?theme_service.IColorTheme, self: *ReferenceWidget) !void {
        self.applyTheme();
    }

    fn color(self: *const ReferenceWidget, id: []const u8, fallback: [3]u8) ui.Color {
        return editor_theme.resolveColor(self.view.themeColors(), id, fallback);
    }

    fn colorOver(self: *const ReferenceWidget, id: []const u8, fallback: [3]u8, background: ui.Color) ui.Color {
        return editor_theme.resolveColorOver(self.view.themeColors(), id, fallback, background);
    }

    fn editorBackground(self: *const ReferenceWidget) ui.Color {
        return editor_theme.resolveBackground(self.view.themeColors());
    }

    fn parentModelUri(self: *const ReferenceWidget, allocator: std.mem.Allocator) ?[]u8 {
        if (!self.editor.hasModel()) return null;
        return uri_util.resourceKey(allocator, self.editor.model.uri()) catch null;
    }

    pub fn setModel(self: *ReferenceWidget, new_model: ?*ReferencesModel) void {
        if (self.model_listener) |listener| listener.dispose();
        self.model_listener = null;
        if (self.decorations) |decorations| {
            decorations.deinit();
            self.decorations = null;
        }
        self.cancelPreviewRequest();
        self.model = new_model;
        self.revealed_reference = null;
        self.pending_selection = null;
        self.pending_reveal = null;
        if (self.preview_model_reference) |*reference| reference.dispose();
        self.preview_model_reference = null;
        if (self.tree) |tree| {
            tree.clearHover();
            if (new_model) |model| {
                self.model_listener = model.on_did_change_reference_range.listenDisposable(self, onReferenceRangeChanged) catch null;
                if (!model.isEmpty()) {
                    self.decorations = DecorationsManager.create(self.allocator, self.preview.editor, model) catch null;
                    _ = tree.setInput(if (model.groups.len == 1) TreeInput{ .file = &model.groups[0] } else TreeInput{ .model = model }) catch false;
                    self.focusOnReferenceTree();
                } else {
                    self.peek.setTitle("", "") catch {};
                    _ = tree.setInput(null) catch false;
                }
            } else {
                _ = tree.setInput(null) catch false;
            }
        }
        self.invalidate();
    }

    fn onReferenceRangeChanged(reference: *OneReference, self: *ReferenceWidget) !void {
        _ = reference;
        if (self.tree) |tree| {
            tree.tree.view.widget.rerender() catch {};
            tree.tree.view.refresh() catch {};
        }
        self.invalidate();
    }

    fn cancelPreviewRequest(self: *ReferenceWidget) void {
        self.preview_request_generation += 1;
        if (self.preview_request) |request| request.cancel();
        self.preview_request = null;
        self.preview_pending_reference = null;
        if (self.preview_request_state) |state| {
            self.allocator.destroy(state);
            self.preview_request_state = null;
        }
    }

    fn setMissingPreview(self: *ReferenceWidget) void {
        if (self.preview_not_available) |*reference| {
            const document: ?*EditorDocument = reference.object.document;
            if (document) |doc| {
                self.preview.editor.setModel(doc) catch {};
                if (self.decorations) |decorations| decorations.refresh();
                self.preview.paint();
                return;
            }
        }
        if (self.editor.hasModel()) self.preview.editor.setModel(self.editor.document) catch {};
        if (self.decorations) |decorations| decorations.refresh();
        self.preview.paint();
    }

    fn startPreviewRequest(self: *ReferenceWidget, reference: *const OneReference) void {
        self.cancelPreviewRequest();
        const generation = self.preview_request_generation;
        self.preview_pending_reference = reference;
        if (self.services.text_model) |text_model| {
            const uri = std.Uri.parse(reference.uri()) catch {
                self.setMissingPreview();
                return;
            };
            const state = self.allocator.create(PreviewRequestState) catch {
                self.setMissingPreview();
                return;
            };
            state.* = .{
                .allocator = self.allocator,
                .widget = self,
                .generation = generation,
                .reference = reference,
            };
            const request = text_model.createModelReference(uri, .{ .context = state, .complete = previewResolved }) catch {
                self.allocator.destroy(state);
                self.setMissingPreview();
                return;
            };
            self.preview_request = request;
            self.preview_request_state = state;
            return;
        }
        // Without a resolver only a reference in the active document can be
        // previewed.
        const key = self.parentModelUri(self.allocator) orelse {
            self.setMissingPreview();
            return;
        };
        defer self.allocator.free(key);
        if (std.mem.eql(u8, key, reference.uri())) {
            self.preview.editor.setModel(self.editor.document) catch {};
        } else {
            self.setMissingPreview();
        }
    }

    fn previewResolved(context: *anyopaque, result: resolver.ModelReferenceResult) void {
        const state: *PreviewRequestState = @ptrCast(@alignCast(context));
        const allocator = state.allocator;
        defer allocator.destroy(state);
        const self = state.widget;
        if (self.preview_request_state == state) {
            self.preview_request_state = null;
            self.preview_request = null;
            self.preview_pending_reference = null;
        }
        if (self.closing or self.model == null or state.generation != self.preview_request_generation) {
            switch (result) {
                .resolved => |reference| {
                    var mutable = reference;
                    mutable.dispose();
                },
                .failure => {},
            }
            return;
        }
        const reference = state.reference;
        switch (result) {
            .resolved => |resolved| {
                if (self.preview_model_reference) |*old| old.dispose();
                self.preview_model_reference = resolved;
                const document: ?*EditorDocument = resolved.object.document;
                if (document) |doc| {
                    const target_range = reference.range();
                    const same_model = if (self.preview.editor.getModel()) |current| current == doc.model else false;
                    _ = same_model;
                    self.preview.editor.setModel(doc) catch {
                        self.setMissingPreview();
                        return;
                    };
                    if (self.decorations) |decorations| decorations.refresh();
                    const selection = Range.init(target_range.startLineNumber, target_range.startColumn, target_range.startLineNumber, target_range.startColumn);
                    self.preview.editor.setSelection(selection) catch {};
                    _ = self.preview.editor.revealRange(selection, .Center);
                    self.preview.invalidate();
                    self.preview.paint();
                } else {
                    self.setMissingPreview();
                }
            },
            .failure => {
                self.setMissingPreview();
            },
        }
    }

    fn onPreviewTextFocus(focused: bool, self: *ReferenceWidget) !void {
        if (self.closing) return;
        if (focused) {
            self.focus_target = .preview;
            self.focus_pending = false;
            self.tree_has_focus = false;
            if (self.tree) |tree| tree.setFocus(false);
            if (ViewBinding.get(self.editor)) |binding| {
                if (self.preview.view) |preview_view| {
                    if (binding.focused_embedded == null or binding.focused_embedded.?.view != preview_view) {
                        binding.setEmbeddedFocus(.{ .view = preview_view });
                    }
                }
            }
            self.setInReferenceSearchEditor(true);
        } else {
            if (self.focus_target == .preview) {
                if (ViewBinding.get(self.editor)) |binding| {
                    if (binding.focused_embedded) |old| {
                        if (self.preview.view != null and old.view == self.preview.view.?) binding.setEmbeddedFocus(null);
                    }
                }
                if (!self.tree_has_focus) self.setInReferenceSearchEditor(false);
            }
        }
        self.invalidate();
    }

    fn onPreviewMouseEvent(event: browser.EditorMouseEvent, self: *ReferenceWidget) !void {
        if (self.closing or event.event.kind != .down or event.event.detail != 2) return;
        const reference = self.focusedReference() orelse return;
        const range = event.target.range orelse reference.range();
        event.event.preventDefault();
        try self.on_did_select_reference.fire(.{
            .element = reference,
            .location = .{ .uri = reference.uri(), .range = range },
            .kind = if (event.event.mods.ctrl or event.event.mods.alt) .side else .open,
            .source = .editor,
        });
    }

    pub fn focusedReference(self: *ReferenceWidget) ?*const OneReference {
        if (self.pending_selection) |selection| return selection;
        const tree = self.tree orelse return null;
        if (tree.tree.view.focusedElement()) |compressed| {
            if (compressed.elements.len > 0) {
                const async_node = compressed.elements[compressed.elements.len - 1];
                if (async_node.element) |element| switch (element.*) {
                    .reference => |reference| return reference,
                    .file => |file| if (file.children.len > 0) return &file.children[0],
                };
            }
        }
        if (tree.selectionElement()) |element| switch (element.*) {
            .reference => |reference| return reference,
            .file => |file| if (file.children.len > 0) return &file.children[0],
        };
        return null;
    }

    pub fn selectFromTree(self: *ReferenceWidget, reference: *const OneReference) void {
        self.revealReferenceInternal(reference, false);
        self.on_did_select_reference.fire(.{ .element = reference, .kind = .show, .source = .tree }) catch {};
    }

    pub fn revealReference(self: *ReferenceWidget, reference: *const OneReference) void {
        self.revealReferenceInternal(reference, false);
        self.on_did_select_reference.fire(.{ .element = reference, .kind = .goto, .source = .tree }) catch {};
    }

    fn revealReferenceInternal(self: *ReferenceWidget, reference: *const OneReference, reveal_parent: bool) void {
        if (self.revealed_reference == reference) return;
        self.revealed_reference = reference;
        self.updateTitle(reference);
        self.startPreviewRequest(reference);
        if (self.tree) |tree| {
            if (tree.getInput()) |input| {
                switch (input) {
                    .file => |file| {
                        if (file == reference.parent) {
                            if (tree.hasNode(reference.tree_element)) {
                                tree.revealElement(reference.tree_element);
                                self.pending_reveal = null;
                            } else {
                                self.pending_reveal = reference;
                            }
                        } else {
                            self.expandParentInTree(tree, reference, reveal_parent);
                        }
                    },
                    .model => self.expandParentInTree(tree, reference, reveal_parent),
                }
            }
            _ = self.applyPendingTreeState();
        }
        self.invalidate();
    }

    fn expandParentInTree(self: *ReferenceWidget, tree: *ReferencesTree, reference: *const OneReference, reveal_parent: bool) void {
        const parent_element = reference.parent.tree_element;
        if (tree.hasNode(parent_element)) {
            _ = tree.expand(parent_element, false);
            if (reveal_parent) tree.revealElement(parent_element);
        }
        self.pending_reveal = reference;
    }

    fn updateTitle(self: *ReferenceWidget, reference: *const OneReference) void {
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const parsed = std.Uri.parse(reference.uri()) catch {
            self.peek.setTitle("References", "") catch {};
            return;
        };
        if (std.mem.eql(u8, parsed.scheme, "inmemory")) {
            self.peek.setTitle("References", "") catch {};
            return;
        }
        const basename = references_tree.resourceBasename(a, reference.uri()) catch "";
        const dirname_label = self.uriDirectoryLabel(a, reference.uri()) catch "";
        self.peek.setTitle(basename, dirname_label) catch {};
    }

    fn uriDirectoryLabel(self: *ReferenceWidget, allocator: std.mem.Allocator, uri_text: []const u8) ![]u8 {
        if (self.services.labels) |labels| {
            if (std.Uri.parse(uri_text)) |parsed| {
                const path = if (std.mem.eql(u8, parsed.scheme, "file"))
                    try uri_util.fsPath(parsed, allocator)
                else
                    try uri_util.path(parsed, allocator);
                if (std.fs.path.dirname(path)) |dir| {
                    var dir_uri = parsed;
                    dir_uri.path = .{ .raw = dir };
                    dir_uri.query = null;
                    dir_uri.fragment = null;
                    if (labels.getUriLabel(allocator, dir_uri, .{})) |label| return label else |_| {}
                }
            } else |_| {}
        }
        return references_tree.resourceDirname(allocator, uri_text);
    }

    fn uriRelativeDirectory(self: *ReferenceWidget, allocator: std.mem.Allocator, uri_text: []const u8) ![]u8 {
        if (self.services.labels) |labels| {
            if (std.Uri.parse(uri_text)) |parsed| {
                const path = if (std.mem.eql(u8, parsed.scheme, "file"))
                    try uri_util.fsPath(parsed, allocator)
                else
                    try uri_util.path(parsed, allocator);
                if (std.fs.path.dirname(path)) |dir| {
                    var dir_uri = parsed;
                    dir_uri.path = .{ .raw = dir };
                    dir_uri.query = null;
                    dir_uri.fragment = null;
                    if (labels.getUriLabel(allocator, dir_uri, .{ .relative = true })) |label| return label else |_| {}
                }
            } else |_| {}
        }
        return references_tree.resourceDirname(allocator, uri_text);
    }

    pub fn setSelection(self: *ReferenceWidget, selection: *const OneReference) void {
        self.revealReferenceInternal(selection, true);
        self.pending_selection = selection;
        _ = self.applyPendingTreeState();
    }

    fn renderedElementIndex(tree: *ReferencesTree, element: *TreeElement) ?usize {
        var index: usize = 0;
        while (tree.renderedItem(index)) |item| : (index += 1) {
            if (item == element) return index;
        }
        return null;
    }

    fn applyPendingTreeState(self: *ReferenceWidget) bool {
        const tree = self.tree orelse return false;
        var changed = false;
        if (self.pending_selection) |selection| {
            if (renderedElementIndex(tree, selection.tree_element) != null) {
                self.suppress_tree_callback = true;
                tree.setSelectionElement(selection.tree_element);
                self.pending_selection = null;
                self.suppress_tree_callback = false;
                tree.revealElement(selection.tree_element);
                changed = true;
            }
        }
        if (self.pending_reveal) |reference| {
            if (renderedElementIndex(tree, reference.tree_element) != null) {
                tree.revealElement(reference.tree_element);
                self.pending_reveal = null;
                changed = true;
            }
        }
        return changed;
    }

    fn onTreeChanged(context: *anyopaque) void {
        const self: *ReferenceWidget = @ptrCast(@alignCast(context));
        if (self.closing) return;
        _ = self.applyPendingTreeState();
        self.invalidate();
    }

    fn onTreeActivate(context: ?*anyopaque, element: *TreeElement) void {
        const self: *ReferenceWidget = @ptrCast(@alignCast(context orelse return));
        if (self.closing) return;
        switch (element.*) {
            .reference => |reference| self.revealReference(reference),
            .file => {
                if (self.tree) |tree| {
                    if (tree.isCollapsed(element)) _ = tree.expand(element, false) else _ = tree.collapse(element, false);
                    self.invalidate();
                }
            },
        }
    }

    fn onTreeSelection(context: ?*anyopaque, index: ?usize) void {
        const self: *ReferenceWidget = @ptrCast(@alignCast(context orelse return));
        if (self.closing or self.suppress_tree_callback) return;
        if (self.pending_selection != null) return;
        _ = index;
        const tree = self.tree orelse return;
        const element = tree.selectionElement() orelse return;
        switch (element.*) {
            .reference => |reference| {
                if (self.revealed_reference == reference) return;
                self.selectFromTree(reference);
            },
            .file => {},
        }
    }

    pub fn handleTreeKey(self: *ReferenceWidget, event: *const ui.KeyEvent) bool {
        const tree = self.tree orelse return false;
        return tree.handleKey(event);
    }

    pub fn focusedTreeReference(self: *ReferenceWidget) ?*const OneReference {
        const tree = self.tree orelse return null;
        if (tree.selectionElement()) |element| switch (element.*) {
            .reference => |reference| return reference,
            .file => {},
        };
        return null;
    }

    pub fn handleTreeMouse(self: *ReferenceWidget, event: *const ui.MouseEvent) bool {
        const tree = self.tree orelse return false;
        if (!self.has_layout) return false;
        const suppress = event.kind == .down and event.button == .left;
        const previous_suppress = self.suppress_tree_callback;
        if (suppress) self.suppress_tree_callback = true;
        const handled = tree.handleMouse(event);
        if (suppress) self.suppress_tree_callback = previous_suppress;
        if (!handled) return false;
        if (event.kind == .down and event.button == .left) {
            if (tree.selectionElement()) |element| switch (element.*) {
                .file => {
                    const depth = tree.selectionDepth() orelse 1;
                    const indent = (depth -| 1) * tree.options.indent;
                    const twistie_x = self.tree_rect.x.snap() + indent;
                    if (event.x == twistie_x or event.x == twistie_x + 1) {
                        if (tree.isCollapsed(element)) _ = tree.expand(element, false) else _ = tree.collapse(element, false);
                    }
                },
                .reference => |reference| {
                    if (event.mods.ctrl or event.mods.alt) {
                        self.revealReferenceInternal(reference, false);
                        self.on_did_select_reference.fire(.{ .element = reference, .kind = .side, .source = .tree }) catch {};
                    } else if (event.detail >= 2) {
                        self.revealReference(reference);
                    } else {
                        self.selectFromTree(reference);
                    }
                },
            };
        }
        self.invalidate();
        return true;
    }

    pub fn handleTreeDoubleClick(self: *ReferenceWidget) void {
        const tree = self.tree orelse return;
        const element = tree.selectionElement() orelse return;
        switch (element.*) {
            .reference => |reference| self.revealReference(reference),
            .file => {
                if (tree.isCollapsed(element)) _ = tree.expand(element, false) else _ = tree.collapse(element, false);
                self.invalidate();
            },
        }
    }

    pub fn handleTreeWheel(self: *ReferenceWidget, event: *const ui.MouseEvent) bool {
        const tree = self.tree orelse return false;
        const handled = tree.handleMouse(event);
        if (handled) self.invalidate();
        return handled;
    }

    pub fn focusOnReferenceTree(self: *ReferenceWidget) void {
        if (self.closing) return;
        self.focus_target = .tree;
        self.focus_pending = true;
        self.tree_has_focus = true;
        if (self.tree) |tree| tree.setFocus(true);
        if (self.preview.view) |preview_view| {
            if (ViewBinding.get(self.editor)) |binding| {
                if (binding.focused_embedded) |old| {
                    if (old.view == preview_view) binding.setEmbeddedFocus(null);
                }
            }
        }
        if (self.tree_node) |node| {
            node.setFocusable(true);
            if (node.focus()) {
                self.focus_pending = false;
            }
        }
        self.setInReferenceSearchEditor(false);
        self.setReferenceTreeFocus(true);
        self.invalidate();
    }

    pub fn focusOnPreviewEditor(self: *ReferenceWidget) void {
        if (self.closing) return;
        self.focus_target = .preview;
        self.focus_pending = true;
        self.tree_has_focus = false;
        if (self.tree) |tree| tree.setFocus(false);
        if (self.preview.view) |preview_view| {
            if (ViewBinding.get(self.editor)) |binding| {
                binding.setEmbeddedFocus(.{ .view = preview_view });
            }
            preview_view.focusEditor();
            if (self.preview.editor.hasTextFocus()) self.focus_pending = false;
        }
        self.setInReferenceSearchEditor(true);
        self.setReferenceTreeFocus(false);
        self.invalidate();
    }

    pub fn isPreviewEditorFocused(self: *const ReferenceWidget) bool {
        return self.preview.editor.hasTextFocus();
    }

    pub fn hasTreeFocus(self: *const ReferenceWidget) bool {
        if (!self.tree_has_focus) return false;
        if (self.isPreviewEditorFocused()) return false;
        return true;
    }

    fn onTitleClick(context: *anyopaque, event: *ui.MouseEvent) void {
        const self: *ReferenceWidget = @ptrCast(@alignCast(context));
        if (!self.preview.editor.hasModel()) return;
        const reference = self.focusedReference() orelse return;
        self.on_did_select_reference.fire(.{
            .element = reference,
            .kind = if (event.mods.ctrl or event.mods.alt) .side else .open,
            .source = .title,
        }) catch {};
    }

    fn invalidate(self: *ReferenceWidget) void {
        if (self.closing) return;
        if (self.peek.zone.zone_id) |id| self.view.viewZones().invalidateZoneContent(id);
        self.view.invalidate();
    }

    fn ensureBodyNodes(self: *ReferenceWidget, body: *ui.Node) !void {
        if (self.body_node == body) return;
        self.unmountPreview();
        self.body_node = body;
        const doc = body.ownerDocument();
        try body.addClass(css.Class.reference_zone_widget);

        const message = try doc.createElement(.div);
        try message.addClass(css.Class.messages);
        try message.setAttribute("role", "status");
        _ = try body.appendChild(message);
        self.message_node = message;

        const preview = try doc.createElement(.div);
        try preview.addClass(css.Class.preview);
        _ = try body.appendChild(preview);
        self.preview_node = preview;

        const sash = try doc.createElement(.div);
        try sash.addClass(css.Class.sash);
        _ = try body.appendChild(sash);
        self.sash_node = sash;

        const tree_node = try doc.createElement(.div);
        try tree_node.addClass(css.Class.ref_tree);
        tree_node.setFocusable(true);
        try tree_node.addEventListener(.{ .context = self, .wheel = onTreeWheelListener, .dblclick = onTreeDoubleClickListener, .focus = onTreeFocusListener, .blur = onTreeBlurListener });
        _ = try body.appendChild(tree_node);
        self.tree_node = tree_node;
    }

    fn onTreeWheelListener(context: ?*anyopaque, event: *ui.MouseEvent) void {
        const self: *ReferenceWidget = @ptrCast(@alignCast(context orelse return));
        if (self.handleTreeWheel(event)) {
            event.preventDefault();
            event.stopPropagation();
        }
    }

    fn onTreeDoubleClickListener(context: ?*anyopaque, event: *ui.MouseEvent) void {
        const self: *ReferenceWidget = @ptrCast(@alignCast(context orelse return));
        if (event.button != .left) return;
        event.preventDefault();
        event.stopPropagation();
        self.handleTreeDoubleClick();
    }

    fn onTreeFocusListener(context: ?*anyopaque, _: *ui.FocusEvent) void {
        const self: *ReferenceWidget = @ptrCast(@alignCast(context orelse return));
        if (self.closing) return;
        self.focus_target = .tree;
        self.tree_has_focus = true;
        self.focus_pending = false;
        if (self.tree) |tree| tree.setFocus(true);
        if (ViewBinding.get(self.editor)) |binding| {
            if (binding.focused_embedded != null) binding.setEmbeddedFocus(null);
        }
        self.setInReferenceSearchEditor(false);
        self.setReferenceTreeFocus(true);
        self.invalidate();
    }

    fn onTreeBlurListener(context: ?*anyopaque, _: *ui.FocusEvent) void {
        const self: *ReferenceWidget = @ptrCast(@alignCast(context orelse return));
        if (self.closing) return;
        self.setReferenceTreeFocus(false);
    }

    fn unmountPreview(self: *ReferenceWidget) void {
        self.preview.unmount();
    }

    fn removeBody(context: *anyopaque) void {
        const self: *ReferenceWidget = @ptrCast(@alignCast(context));
        self.unmountPreview();
        self.body_node = null;
        self.message_node = null;
        self.preview_node = null;
        self.tree_node = null;
        self.sash_node = null;
        self.has_layout = false;
        self.tree_has_focus = false;
    }

    fn layoutBody(context: *anyopaque, body: *ui.Node, info: RenderInfo, height: usize) !void {
        const self: *ReferenceWidget = @ptrCast(@alignCast(context));
        if (self.closing) return;
        try self.ensureBodyNodes(body);
        self.has_layout = true;
        self.last_left = info.left;
        self.last_width = info.width;
        self.body_width = info.width;
        self.body_height = height;
        self.layout_data.height_in_lines = info.height;
        self.viewport_top = info.viewport_top;
        const origin = self.view.surfaceContext();
        self.last_origin_x = origin.x;
        self.last_origin_y = origin.y;
        self.last_top_inset = self.editor.top_inset_rows;

        const empty = self.model == null or self.model.?.isEmpty();
        const loaded = self.model != null and !empty;
        if (self.message_node) |node| {
            const message_visible = self.model != null and empty;
            self.message_visible = message_visible;
            try node.setStyle(.{
                .position = .absolute,
                .left = .{ .cells = 0 },
                .top = .{ .cells = 0 },
                .width = .{ .cells = @floatFromInt(self.body_width) },
                .height = .{ .cells = @floatFromInt(@max(height, 1)) },
                .display = if (message_visible) .block else .none,
                .color = self.color("peekViewResult.lineForeground", .{ 187, 187, 187 }),
                .background = self.color("peekViewResult.background", .{ 37, 37, 38 }),
            });
            if (message_visible) {
                try node.setTextContent("No results");
            }
        }
        const preview_node = self.preview_node orelse return;
        const tree_node = self.tree_node orelse return;
        const sash_node = self.sash_node orelse return;
        if (!loaded) {
            try preview_node.setStyle(.{ .display = .none });
            try tree_node.setStyle(.{ .display = .none });
            try sash_node.setStyle(.{ .display = .none });
            self.unmountPreview();
            return;
        }
        try preview_node.setStyle(.{ .display = .block });
        try tree_node.setStyle(.{ .display = .block });
        try sash_node.setStyle(.{ .display = .block });

        const result_bg = self.colorOver("peekViewResult.background", .{ 37, 37, 38 }, self.editorBackground());
        const editor_bg = self.color("peekViewEditor.background", .{ 0, 31, 51 });

        // Split view layout mirrors `_doLayoutBody`: lay out, then resize the
        // preview view to the persisted ratio.
        const available = self.body_width -| 1;
        if (available > 0) {
            _ = self.split.layout(available, height) catch {};
            const target_width: usize = @intFromFloat(@round(@as(f64, @floatFromInt(available)) * std.math.clamp(self.layout_data.ratio, 0.0, 1.0)));
            const upper = if (available > 1) available - 1 else available;
            const lower = @min(@as(usize, 1), upper);
            _ = self.split.resizeView(0, std.math.clamp(target_width, lower, upper)) catch {};
            const preview_size = self.split.getViewSize(0) orelse self.preview_width;
            const tree_size = self.split.getViewSize(1) orelse (available -| preview_size);
            self.preview_width = preview_size;
            self.tree_width = tree_size;
            self.tree_offset = self.split.getViewOffset(1) orelse preview_size;
        } else {
            self.preview_width = self.body_width;
            self.tree_width = 0;
            self.tree_offset = self.preview_width;
        }

        try preview_node.setStyle(.{
            .position = .absolute,
            .left = .{ .cells = 0 },
            .top = .{ .cells = 0 },
            .width = .{ .cells = @floatFromInt(self.preview_width) },
            .height = .{ .cells = @floatFromInt(height) },
            .display = .block,
            .overflow = .hidden,
            .background = editor_bg,
        });
        try sash_node.setStyle(.{
            .position = .absolute,
            .left = .{ .cells = @floatFromInt(self.preview_width) },
            .top = .{ .cells = 0 },
            .width = .{ .cells = 1 },
            .height = .{ .cells = @floatFromInt(height) },
            .display = if (self.tree_width > 0 and self.preview_width > 0) .block else .none,
            .background = self.color("peekView.border", .{ 0, 122, 204 }),
        });
        const tree_left = self.preview_width + 1;
        try tree_node.setStyle(.{
            .position = .absolute,
            .left = .{ .cells = @floatFromInt(tree_left) },
            .top = .{ .cells = 0 },
            .width = .{ .cells = @floatFromInt(self.tree_width) },
            .height = .{ .cells = @floatFromInt(height) },
            .display = if (self.tree_width > 0) .block else .none,
            .overflow = .hidden,
            .background = result_bg,
        });

        self.mountPreviewAt(info.viewport_top);
        if (self.tree_width > 0) {
            if (self.tree) |tree| {
                self.renderTreePanel(tree, tree_node, height, result_bg, true);
                if (self.applyPendingTreeState()) {
                    self.renderTreePanel(tree, tree_node, height, result_bg, false);
                }
            }
        }
        self.applyPendingFocus();
    }

    fn renderTreePanel(self: *ReferenceWidget, tree: *ReferencesTree, tree_node: *ui.Node, height: usize, result_bg: ui.Color, reset_arena: bool) void {
        const tree_left = self.preview_width + 1;
        const x_win = self.last_origin_x + self.last_left + tree_left;
        const y_win: usize = self.last_origin_y + self.last_top_inset + 1 + @as(usize, @intFromFloat(@max(0, @floor(self.viewport_top))));
        self.tree_rect = ui.Rect.fromFloats(@floatFromInt(x_win), @floatFromInt(y_win), @floatFromInt(self.tree_width), @floatFromInt(height));
        if (reset_arena) _ = self.render_arena.reset(.retain_capacity);
        if (tree_node.ownerDocument().defaultView()) |win| win.ensureLayout() catch {};
        const parent_rect = tree_node.boundingRect();
        var render_rect = ui.Rect.fromFloats(0, 0, @floatFromInt(@max(self.tree_width, 1)), @floatFromInt(@max(height, 1)));
        render_rect.x = parent_rect.x;
        render_rect.y = parent_rect.y;
        tree.renderDom(tree_node.ownerDocument(), tree_node, render_rect, result_bg) catch {};
        tree.tree.view.widget.view.last_render_rect = self.tree_rect;
    }

    fn mountPreviewAt(self: *ReferenceWidget, zone_top: f64) void {
        const preview_node = self.preview_node orelse return;
        if (self.preview_width == 0 or self.body_height == 0) {
            self.unmountPreview();
            return;
        }
        const x = self.last_origin_x + self.last_left;
        const y: usize = self.last_origin_y + self.last_top_inset + 1 + @as(usize, @intFromFloat(@max(0, @floor(zone_top))));
        self.preview.mount(preview_node, x, y, self.preview_width, self.body_height) catch {};
        // The tree's DOM rect follows the zone when the editor scrolls.
        if (self.tree_width > 0 and self.body_node != null) {
            const tree_left = self.preview_width + 1;
            const x_win = self.last_origin_x + self.last_left + tree_left;
            const y_win = y;
            self.tree_rect = ui.Rect.fromFloats(@floatFromInt(x_win), @floatFromInt(y_win), @floatFromInt(self.tree_width), @floatFromInt(self.body_height));
            if (self.tree) |tree| {
                tree.tree.view.widget.view.last_render_rect = self.tree_rect;
            }
        }
    }

    fn applyPendingFocus(self: *ReferenceWidget) void {
        if (!self.focus_pending) return;
        switch (self.focus_target) {
            .tree => {
                if (self.tree_node) |node| {
                    node.setFocusable(true);
                    if (node.focus()) self.focus_pending = false;
                }
            },
            .preview => {
                if (self.preview.isMounted()) {
                    if (self.preview.view) |preview_view| {
                        if (ViewBinding.get(self.editor)) |binding| binding.setEmbeddedFocus(.{ .view = preview_view });
                        preview_view.focusEditor();
                        if (self.preview.editor.hasTextFocus()) self.focus_pending = false;
                    }
                }
            },
        }
    }

    fn positionBody(context: *anyopaque, top: f64) void {
        const self: *ReferenceWidget = @ptrCast(@alignCast(context));
        if (self.closing or !self.has_layout or top < -100000) return;
        if (self.model == null or self.model.?.isEmpty()) return;
        const previous = self.viewport_top;
        self.viewport_top = top;
        if (@abs(previous - top) < 0.001 and self.preview.isMounted()) return;
        self.mountPreviewAt(top);
    }

    pub fn mouseEventAt(self: *ReferenceWidget, event: *ui.MouseEvent, delivered: bool) bool {
        if (!self.has_layout or self.body_node == null) return false;
        {
            var local = event.*;
            local.y -|= self.last_top_inset;
            if (self.peek.zone.handleResize(&local) catch false) {
                self.layout_data.height_in_lines = self.peek.zone.height;
                event.preventDefault();
                return true;
            }
        }
        if (self.model == null or self.model.?.isEmpty()) return false;
        if (self.sash_drag) |drag| {
            switch (event.kind) {
                .move => {
                    self.dragSashTo(event.x, drag);
                    event.preventDefault();
                    return true;
                },
                .up, .click, .cancel => {
                    self.sash_drag = null;
                    event.preventDefault();
                    return true;
                },
                else => {},
            }
        }
        const local_y = event.y -| self.last_top_inset;
        const row = self.peek.zone.relativeRow(event.x, local_y) orelse return false;
        if (row == 0 or row + 1 >= self.peek.zone.height) return false;
        const body_row = row - 1;
        if (body_row >= self.body_height) return false;
        const x_in_zone = event.x -| self.peek.zone.left;
        const preview_w = self.preview_width;
        if (x_in_zone < preview_w) {
            if (event.kind == .down and event.button == .left) self.focusOnPreviewEditor();
            if (!delivered) {
                var local = event.*;
                local.x = x_in_zone;
                local.y = body_row;
                local.current_target = null;
                _ = self.preview.dispatchMouse(&local) catch {};
            }
            event.preventDefault();
            return true;
        }
        if (x_in_zone == preview_w and preview_w > 0 and self.tree_width > 0) {
            switch (event.kind) {
                .down => {
                    if (event.button != .left) return false;
                    const total = preview_w + self.tree_width;
                    self.sash_drag = .{ .start_x = x_in_zone, .start_preview = preview_w, .total = total };
                    event.preventDefault();
                    return true;
                },
                .dblclick => {
                    self.layout_data.ratio = 0.7;
                    self.sash_drag = null;
                    self.invalidate();
                    event.preventDefault();
                    return true;
                },
                .move, .up, .click => {
                    event.preventDefault();
                    return true;
                },
                else => return false,
            }
        }
        if (x_in_zone > preview_w and x_in_zone < preview_w + 1 + self.tree_width) {
            if (event.kind == .down and event.button == .left) self.focusOnReferenceTree();
            var window_event = event.*;
            window_event.x = self.last_origin_x + event.x;
            window_event.y = self.last_origin_y + event.y;
            const handled = self.handleTreeMouse(&window_event);
            if (handled) {
                event.preventDefault();
                return true;
            }
            // Even when no row was hit, the pointer is inside the reference
            // tree and must not act on the editor underneath.
            event.preventDefault();
            return true;
        }
        return false;
    }

    fn dragSashTo(self: *ReferenceWidget, x_in_zone: usize, drag: @TypeOf(self.sash_drag.?)) void {
        const delta: isize = @as(isize, @intCast(x_in_zone)) - @as(isize, @intCast(drag.start_x));
        var desired: isize = @as(isize, @intCast(drag.start_preview)) + delta;
        const min_preview: isize = @min(4, @as(isize, @intCast(drag.total -| 1)));
        const min_tree: isize = @min(3, @as(isize, @intCast(drag.total -| 1)));
        desired = std.math.clamp(desired, min_preview, @max(min_preview, @as(isize, @intCast(drag.total)) - min_tree));
        const preview_size: usize = @intCast(@max(desired, 1));
        if (drag.total > 0) {
            self.layout_data.ratio = @as(f64, @floatFromInt(preview_size)) / @as(f64, @floatFromInt(drag.total));
        }
        self.invalidate();
    }

    pub fn layoutDataJSON(self: *const ReferenceWidget) ![]u8 {
        return self.layout_data.toJSON(self.allocator);
    }

    fn rowRenderer(self: *ReferenceWidget) list.DomRenderer {
        return .{
            .context = @ptrCast(self),
            .template_id = 0,
            .render_template = renderRowTemplate,
            .render_element = renderRowElement,
            .dispose_template = disposeRowTemplate,
        };
    }

    fn renderRowTemplate(context: *anyopaque, container: *ui.Node) anyerror!*anyopaque {
        _ = context;
        const doc = container.ownerDocument();
        const template = try doc.allocator.create(RowTemplate);
        errdefer doc.allocator.destroy(template);
        const surface = try createRowDiv(doc, container);
        try surface.setStyle(.{ .position = .absolute, .left = .{ .cells = 0 }, .top = .{ .cells = 0 }, .width = .{ .percent = 100 }, .height = .{ .percent = 100 }, .overflow = .hidden });
        const file_surface = try createRowDiv(doc, surface);
        try file_surface.addClass(css.Class.reference_file);
        try file_surface.setStyle(.{ .position = .absolute, .left = .{ .cells = 0 }, .top = .{ .cells = 0 }, .width = .{ .percent = 100 }, .height = .{ .percent = 100 }, .display = .none });
        const file_indent = try createRowDiv(doc, file_surface);
        const twistie = try createRowSpan(doc, file_surface);
        const filename = try createRowSpan(doc, file_surface);
        const dirname = try createRowSpan(doc, file_surface);
        const count = try createRowSpan(doc, file_surface);
        const ref_surface = try createRowDiv(doc, surface);
        try ref_surface.addClass(css.Class.reference);
        try ref_surface.setStyle(.{ .position = .absolute, .left = .{ .cells = 0 }, .top = .{ .cells = 0 }, .width = .{ .percent = 100 }, .height = .{ .percent = 100 }, .display = .none });
        const before = try createRowSpan(doc, ref_surface);
        const inside = try createRowSpan(doc, ref_surface);
        const after = try createRowSpan(doc, ref_surface);
        try inside.addClass(css.Class.highlight);
        try hideNode(file_indent);
        try hideNode(twistie);
        try hideNode(filename);
        try hideNode(dirname);
        try hideNode(count);
        template.* = .{
            .surface = surface,
            .file_surface = file_surface,
            .file_indent = file_indent,
            .twistie = twistie,
            .filename = filename,
            .dirname = dirname,
            .count = count,
            .ref_surface = ref_surface,
            .before = before,
            .inside = inside,
            .after = after,
        };
        return @ptrCast(template);
    }

    fn disposeRowTemplate(_: *anyopaque, template_ptr: *anyopaque) void {
        const template: *RowTemplate = @ptrCast(@alignCast(template_ptr));
        template.surface.ownerDocument().allocator.destroy(template);
    }

    fn renderRowElement(context: *anyopaque, element: list.Element, index: usize, template_ptr: *anyopaque, details: ui.RowDetails) anyerror!void {
        const self: *ReferenceWidget = @ptrCast(@alignCast(context));
        const template: *RowTemplate = @ptrCast(@alignCast(template_ptr));
        const tree = self.tree orelse return;
        const NodeType = ReferencesTree.Tree.Node;
        const model_node: *const NodeType = @ptrCast(@alignCast(element));
        const compressed = model_node.element orelse return;
        if (compressed.elements.len == 0) return;
        const async_node = compressed.elements[compressed.elements.len - 1];
        const item = async_node.element orelse return;
        const rendered = tree.renderedRow(index);
        const depth = if (rendered) |row| row.depth else 1;
        const collapsed = if (rendered) |row| row.collapsed else true;
        const theme = self.view.themeColors();
        const parent_bg = self.editorBackground();
        const result_bg = self.colorOver("peekViewResult.background", .{ 37, 37, 38 }, parent_bg);
        const file_fg = self.color("peekViewResult.fileForeground", .{ 255, 255, 255 });
        const line_fg = self.color("peekViewResult.lineForeground", .{ 187, 187, 187 });
        const selection_bg = self.colorOver("peekViewResult.selectionBackground", .{ 40, 61, 81 }, result_bg);
        const selection_fg = self.color("peekViewResult.selectionForeground", .{ 255, 255, 255 });
        const inactive_selection_bg = self.colorOver("list.inactiveSelectionBackground", .{ 55, 55, 61 }, result_bg);
        const hover_bg = self.colorOver("list.hoverBackground", .{ 42, 45, 46 }, result_bg);
        const row_bg = if (details.selected)
            (if (details.focused) selection_bg else inactive_selection_bg)
        else if (details.hovered)
            hover_bg
        else
            result_bg;
        const row_fg = if (details.selected) selection_fg else line_fg;
        const width = if (self.tree_width > 0) self.tree_width else 40;
        try template.surface.setStyle(.{
            .position = .absolute,
            .left = .{ .cells = 0 },
            .top = .{ .cells = 0 },
            .width = .{ .percent = 100 },
            .height = .{ .percent = 100 },
            .overflow = .hidden,
            .background = row_bg,
            .pointer = .pointer,
        });
        const indent_width = (depth -| 1) * tree.options.indent;
        switch (item.*) {
            .file => |file| {
                try template.file_surface.setStyle(.{ .display = .flex });
                try template.ref_surface.setStyle(.{ .display = .none });
                const indent_cells = @min(indent_width, width);
                try hideNode(template.file_indent);
                const glyph = icon_presentation.disclosureGlyph(if (theme) |t| t.iconPresenter() else null, !collapsed);
                try setRun(template.twistie, indent_cells, @min(1, width -| indent_cells), glyph, row_fg, false, false, null);
                const name = references_tree.resourceBasename(self.render_arena.allocator(), file.uri) catch "";
                const dir_label = self.uriRelativeDirectory(self.render_arena.allocator(), file.uri) catch "";
                const digits = countDigits(file.children.len);
                const badge_w = digits + 2;
                const badge_x = if (width > badge_w + 1) width - badge_w - 1 else 0;
                const count_visible = width >= badge_w + 3;
                const name_x = indent_cells +| 2;
                if (name_x >= width) {
                    try hideNode(template.filename);
                    try hideNode(template.dirname);
                    try hideNode(template.count);
                    return;
                }
                const dir_text = if (dir_label.len > 0) dir_label else "";
                const dir_w = if (dir_text.len > 0) @max(ui.text.width(dir_text), 1) else 0;
                const name_room = (if (count_visible) badge_x -| 1 else width) -| name_x;
                const name_w = @min(@max(ui.text.width(name), 1), name_room);
                try setRun(template.filename, name_x, name_w, name, row_fg, false, false, null);
                if (dir_w > 0) {
                    const dir_x = name_x + name_w + 1;
                    const dir_room = (if (count_visible) badge_x -| 1 else width) -| dir_x;
                    if (dir_room > 0) {
                        try setRun(template.dirname, dir_x, @min(dir_w, dir_room), dir_text, if (details.selected) selection_fg else self.color("peekViewResult.lineForeground", .{ 140, 140, 140 }), false, false, null);
                    } else try hideNode(template.dirname);
                } else try hideNode(template.dirname);
                if (count_visible) {
                    const badge_fg = self.color("badge.foreground", .{ 255, 255, 255 });
                    const badge_bg = self.colorOver("badge.background", .{ 77, 77, 77 }, result_bg);
                    var count_buf: [32]u8 = undefined;
                    const count_text = std.fmt.bufPrint(&count_buf, " {d} ", .{file.children.len}) catch " ";
                    try setRun(template.count, badge_x, badge_w, count_text, badge_fg, false, false, badge_bg);
                } else try hideNode(template.count);
            },
            .reference => |reference| {
                try template.file_surface.setStyle(.{ .display = .none });
                try template.ref_surface.setStyle(.{
                    .position = .absolute,
                    .left = .{ .cells = 0 },
                    .top = .{ .cells = 0 },
                    .width = .{ .percent = 100 },
                    .height = .{ .percent = 100 },
                    .display = .block,
                    .background = row_bg,
                });
                const x = @min(indent_width, width);
                const available = width -| x;
                if (available == 0) {
                    try hideNode(template.before);
                    try hideNode(template.inside);
                    try hideNode(template.after);
                    return;
                }
                const preview = if (reference.parent.getPreview(reference)) |file_preview|
                    file_preview.preview(self.render_arena.allocator(), reference.range(), 8) catch null
                else
                    null;
                if (preview) |value| {
                    if (value.value.len > 0) {
                        const sanitized = sanitizePreview(self.render_arena.allocator(), value.value) catch value.value;
                        const highlight = value.highlight;
                        const start = @min(highlight.start, sanitized.len);
                        const end = @min(@max(highlight.end, start), sanitized.len);
                        const before_text = sanitized[0..start];
                        const inside_text = sanitized[start..end];
                        const after_text = sanitized[end..];
                        const before_w = ui.text.width(before_text);
                        const inside_w = ui.text.width(inside_text);
                        const after_w = ui.text.width(after_text);
                        const match_bg = self.colorOver("peekViewResult.matchHighlightBackground", .{ 97, 54, 26 }, row_bg);
                        const match_fg = file_fg;
                        var cursor = x;
                        var remaining = available;
                        if (before_text.len > 0 and remaining > 0) {
                            const w = @min(before_w, remaining);
                            try setRun(template.before, cursor, w, before_text, row_fg, false, false, null);
                            cursor += before_w;
                            remaining -|= before_w;
                        } else try hideNode(template.before);
                        if (inside_text.len > 0 and remaining > 0) {
                            const w = @min(inside_w, remaining);
                            try setRun(template.inside, cursor, w, inside_text, if (details.selected) match_fg else match_fg, true, false, match_bg);
                            cursor += inside_w;
                            remaining -|= inside_w;
                        } else try hideNode(template.inside);
                        if (after_text.len > 0 and remaining > 0) {
                            const w = @min(after_w, remaining);
                            try setRun(template.after, cursor, w, after_text, row_fg, false, false, null);
                        } else try hideNode(template.after);
                        return;
                    }
                }
                const name = references_tree.resourceBasename(self.render_arena.allocator(), reference.uri()) catch "";
                var label_buf: [256]u8 = undefined;
                const range = reference.range();
                const label = std.fmt.bufPrint(&label_buf, "{s}:{d}:{d}", .{ name, range.startLineNumber + 1, range.startColumn + 1 }) catch name;
                try hideNode(template.before);
                try hideNode(template.inside);
                try hideNode(template.after);
                try setRun(template.inside, x, available, label, row_fg, false, false, null);
            },
        }
    }
};

fn setRun(node: *ui.Node, left: usize, width: usize, text: []const u8, color: ui.Color, bold: bool, dim: bool, background: ?ui.Color) !void {
    if (width == 0 or text.len == 0) {
        try hideNode(node);
        return;
    }
    try node.setStyle(.{
        .display = .block,
        .position = .absolute,
        .left = .{ .cells = @floatFromInt(left) },
        .top = .{ .cells = 0 },
        .width = .{ .cells = @floatFromInt(width) },
        .height = .{ .cells = 1 },
        .white_space = .pre,
        .overflow = .hidden,
        .text_overflow = .ellipsis,
        .color = color,
        .bold = bold,
        .dim = dim,
        .background = background,
    });
    const text_node = node.firstChild() orelse return;
    try text_node.setTextContent(text);
}

fn hideNode(node: *ui.Node) !void {
    try node.setStyle(.{ .display = .none });
}

fn sanitizePreview(allocator: std.mem.Allocator, value: []const u8) ![]u8 {
    const result = try allocator.dupe(u8, value);
    for (result) |*byte| {
        if (byte.* == '\n' or byte.* == '\r' or byte.* == '\t') byte.* = ' ';
    }
    return result;
}

fn countDigits(value: usize) usize {
    var count: usize = 1;
    var remaining = value;
    while (remaining >= 10) : (remaining /= 10) count += 1;
    return count;
}

fn createRowDiv(doc: *ui.Document, parent: *ui.Node) !*ui.Node {
    const node = try doc.createElement(.div);
    _ = try parent.appendChild(node);
    return node;
}

fn createRowSpan(doc: *ui.Document, parent: *ui.Node) !*ui.Node {
    const node = try doc.createElement(.span);
    try node.setStyle(.{
        .position = .absolute,
        .top = .{ .cells = 0 },
        .height = .{ .cells = 1 },
        .white_space = .pre,
        .overflow = .hidden,
    });
    _ = try node.appendChild(try doc.createText(""));
    _ = try parent.appendChild(node);
    return node;
}
