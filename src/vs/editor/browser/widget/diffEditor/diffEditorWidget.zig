// Port of the terminal orchestration of
// `src/vs/editor/browser/widget/diffEditor/diffEditorWidget.ts`.
//
// Terminal adaptation: both editors retain their real resource models in every
// view mode. The shared ViewZones part aligns changes and wrapped/foreign-zone
// heights, and inserts the original's deleted code above modified lines in
// inline mode. The gutters use vertical-layout offsets and the combined
// overview ruler reserves one cell per lane. The diff gutter, gutter toolbar,
// moved-block connectors and overview ruler mount under the same container
// as the two editor views. The accessible viewer mounts there when opened.
// True-inline text uses shared injected-text projection. The two sibling DOM
// containers upstream share an owning window. The terminal supplies that
// window’s dispatcher when constructing each inner editor. Unlike the browser,
// the terminal releases temporary inline mode when a smooth resize ends so
// automatic layout follows the final column count in both directions.
const ICodeEditor = @import("../../editorBrowser.zig").ICodeEditor;
const std = @import("std");
const editor_view = @import("../codeEditor/terminalEditorView.zig");
const View = editor_view.IEditorView;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const ui = @import("ui");
const sash_css = @import("../../../../base/browser/ui/sash/sash_css.zig");
const String = @import("../../../../base/common/strings.zig").String;

const Editor = @import("../codeEditor/codeEditorWidgetTerminal.zig").Editor;
const EditorDocument = @import("../codeEditor/codeEditorWidgetTerminal.zig").EditorDocument;
const TextEdit = @import("../codeEditor/codeEditorWidgetTerminal.zig").TextEdit;
const terminal_input = @import("../codeEditor/codeEditorWidgetTerminalInput.zig");
const diff_view_model = @import("./diffEditorViewModel.zig");
const runOnChangeModule = @import("../../../../base/common/observableInternal/utils/runOnChange.zig");
const observableModule = @import("../../../../base/common/observableInternal/observables/observableValue.zig");
const derivedModule = @import("../../../../base/common/observableInternal/observables/derived.zig");
const diff_editor_options = @import("./diffEditorOptions.zig");
const diff_editor_editors = @import("./components/diffEditorEditors.zig");
const accessible_module = @import("./components/accessibleDiffViewer.zig");
const moved_feature = @import("./features/movedBlocksLinesFeature.zig");
const hide_unchanged_feature = @import("./features/hideUnchangedRegionsFeature.zig");
const gutter_feature = @import("./features/gutterFeature.zig");
const revert_feature = @import("./features/revertButtonsFeature.zig");
const overview_feature = @import("./features/overviewRulerFeature.zig");
const diff_chrome = @import("./diffEditorChromeSurface.zig");
const sash_mod = @import("./components/diffEditorSash.zig");
const view_model = diff_view_model;
const view_zones = @import("./components/diffEditorViewZones/diffEditorViewZones.zig");
const inline_margin = @import("./components/diffEditorViewZones/inlineDiffDeletedCodeMargin.zig");
const Clipboard = @import("../../../../platform/clipboard/common/clipboardService.zig").IClipboardService;
const ContextMenu = @import("../../../../platform/contextview/browser/contextMenuService.zig").IContextMenuService;
const decorations_mod = @import("./components/diffEditorDecorations.zig");
const Range = @import("../../../common/core/range.zig").Range;
const LineRange = @import("../../../common/core/ranges/lineRange.zig").LineRange;

pub const DiffEditorViewModel = diff_view_model.DiffEditorViewModel;
pub const DiffState = diff_view_model.DiffState;
pub const IDocumentDiff = diff_view_model.IDocumentDiff;
pub const DiffAlgorithmName = diff_editor_options.DiffAlgorithmName;
pub const DiffEditorDecorations = decorations_mod.DiffEditorDecorations;

pub const Options = diff_editor_options.Options;

pub const Side = enum { original, modified };

/// The upstream diff-editor context keys are derived from the current model,
/// display options and width layout, and notify title/menu consumers on change.
pub const ContextState = struct {
    has_changes: bool = false,
    inline_mode: bool = false,
    automatic_side_by_side: bool = false,
    temporary_inline_mode: bool = false,
    render_side_by_side: bool = true,
    auto_inline: bool = true,
    ignore_whitespace: bool = true,
    hide_unchanged: bool = false,
    accessible_viewer_visible: bool = false,
    show_moves: bool = false,
};

const Emitter = @import("../../../../base/common/event.zig").Emitter;

const window_dispatch = @import("../../../../base/common/windowDispatch.zig");
const SignalSubscription = @import("../../../../base/common/event.zig").SignalSubscription;
const milliTimestamp = @import("../../../../base/common/timeCompat.zig").milliTimestamp;

/// The widget's upstream width observer recognizes a smooth resize from a
/// captured pointer gesture or consecutive window resize events. The native
/// event queue replaces its 200 ms RunOnceScheduler; layout is still the
/// trigger for deciding the start width.
const SmoothResize = struct {
    start_width: ?usize = null,
    window_resize_count: usize = 0,
    was_pointer_driven: bool = false,
    pointer_down: bool = false,
    scheduler: window_dispatch.Task = .{},
    subscription: ?window_dispatch.WindowEventSubscription = null,

    fn attach(self: *SmoothResize, queue: *window_dispatch.Queue) !void {
        if (self.scheduler.queue == queue) return;
        self.deinit();
        const emitter = if (queue.window_events) |*e| e else return;
        self.subscription = try emitter.listenDisposable(self, onWindowEvent);
        self.scheduler = .{ .queue = queue, .context = self, .run = finishScheduled };
    }

    fn deinit(self: *SmoothResize) void {
        self.scheduler.schedule(null);
        if (self.subscription) |subscription| subscription.dispose();
        self.* = .{};
    }

    fn schedule(self: *SmoothResize, now: i64) void {
        self.scheduler.schedule(now +| 200);
    }

    fn onWindowEvent(event: window_dispatch.WindowEvent, self: *SmoothResize) !void {
        switch (event) {
            .resize => {
                self.window_resize_count +|= 1;
                self.schedule(milliTimestamp(self.scheduler.queue.?.io));
            },
            .pointer_down => self.pointer_down = true,
            .pointer_up => {
                if (!self.pointer_down) return;
                self.pointer_down = false;
                self.scheduler.schedule(null);
                _ = self.finish(milliTimestamp(self.scheduler.queue.?.io));
            },
        }
    }

    fn finish(self: *SmoothResize, now: i64) bool {
        if (self.pointer_down) {
            self.schedule(now);
            return false;
        }
        self.start_width = null;
        self.window_resize_count = 0;
        self.was_pointer_driven = false;

        const widget: *DiffEditorWidget = @fieldParentPtr("smooth_resize", self);
        if (!widget.width_based_layout.temporaryInlineMode()) return false;
        widget.resetWidthBasedLayout();
        return true;
    }

    fn finishScheduled(context: *anyopaque, now: i64, _: bool) bool {
        const self: *SmoothResize = @ptrCast(@alignCast(context));
        return self.finish(now);
    }

    fn widthChanged(self: *SmoothResize, previous: usize, width: usize) ?usize {
        if (self.scheduler.queue == null or previous == 0 or previous == width) return null;
        if (self.start_width == null) self.start_width = previous;
        self.was_pointer_driven = self.was_pointer_driven or self.pointer_down;
        self.schedule(milliTimestamp(self.scheduler.queue.?.io));
        return if (self.was_pointer_driven or self.window_resize_count > 1) self.start_width else null;
    }
};

/// Terminal adapter type is supplied by the editor composition root. The
/// diff widget owns both editors and their upstream layout/selection flow.
const CodeEditorViewState = @import("../codeEditor/codeEditorWidgetTerminal.zig").ICodeEditorViewState;

pub const IDiffEditorViewState = struct {
    original: CodeEditorViewState,
    modified: CodeEditorViewState,
    modelState: ?DiffEditorViewModel.SerializedState = null,

    pub fn deinit(self: *IDiffEditorViewState, allocator: Allocator) void {
        self.original.deinit(allocator);
        self.modified.deinit(allocator);
        if (self.modelState) |*state| state.deinit(allocator);
        self.modelState = null;
    }
};

const contextkey = @import("../../../../platform/contextkey/common/contextkey.zig");

/// Browser context keys are scoped to the widget DOM. One terminal command
/// scope follows the active standalone or embedded control. The context
/// service retains the URI strings independently of gutter menu attachment.
pub const DiffEditorContextKeys = struct {
    widget: ?*DiffEditorWidget = null,
    comparing: contextkey.IContextKey,
    original: contextkey.IContextKey,
    modified: contextkey.IContextKey,

    pub fn init(keys: contextkey.IContextKeyService) !@This() {
        return .{
            .comparing = try keys.createKey("comparingMovedCode", .{ .boolean = false }),
            .original = try keys.createKey("diffEditorOriginalUri", .{ .string = "" }),
            .modified = try keys.createKey("diffEditorModifiedUri", .{ .string = "" }),
        };
    }

    pub fn activate(self: *@This(), widget: ?*DiffEditorWidget) void {
        if (self.widget == widget) return;
        if (self.widget) |previous| previous.command_context = null;
        self.widget = widget;
        const current = widget orelse return self.clear();
        current.command_context = self;
        self.update(current);
    }

    fn clear(self: *@This()) void {
        self.original.reset();
        self.modified.reset();
        self.comparing.reset();
    }

    fn update(self: *@This(), widget: *DiffEditorWidget) void {
        const allocator = widget.allocator;
        const model = widget.getViewModel() orelse return self.clear();
        self.comparing.set(.{ .boolean = model.movedTextToCompare() != null });
        setUri(allocator, self.original, widget.original_editor.model.uri());
        setUri(allocator, self.modified, widget.modified_editor.model.uri());
    }

    fn setUri(allocator: Allocator, key: contextkey.IContextKey, value: std.Uri) void {
        var uri = @import("../../../../base/common/uri.zig").URI.fromStd(allocator, value) catch return;
        defer uri.deinit();
        const encoded = uri.toStringEncoded(allocator) catch return;
        defer allocator.free(encoded);
        key.set(.{ .string = encoded });
    }
};

pub const DiffEditorWidget = struct {
    const Self = @This();
    allocator: Allocator,
    io: Io,
    view_factory: *const fn (Allocator, *Editor) anyerror!*View,
    model_attached: bool = false,
    command_context: ?*DiffEditorContextKeys = null,
    original_path: []u8,
    modified_path: []u8,
    original_label: []u8,
    modified_label: []u8,
    options_observable: *observableModule.ObservableValue(Options, void),
    accessibility_help_keybinding: ?[]u8 = null,
    inline_mode_observable: *observableModule.ObservableValue(bool, void),
    side_by_side_observable: *derivedModule.Derived(bool, void, void),
    show_moves_observable: *derivedModule.Derived(bool, void, void),
    use_true_inline_view_observable: *derivedModule.Derived(bool, void, void),
    width_based_layout: *diff_editor_options.WidthBasedLayout,
    smooth_resize: SmoothResize = .{},

    view_model: *DiffEditorViewModel,
    owns_view_model: bool,
    zones: view_zones.DiffEditorViewZones = undefined,
    decorations: *DiffEditorDecorations,
    overview: overview_feature.OverviewRulerFeature = undefined,
    hide_unchanged: hide_unchanged_feature.HideUnchangedRegionsFeature = undefined,
    breadcrumbs_factory: ?hide_unchanged_feature.BreadcrumbsSourceFactory = null,
    original_scroll_anchor: ?hide_unchanged_feature.EditorScrollAnchor = null,
    modified_scroll_anchor: ?hide_unchanged_feature.EditorScrollAnchor = null,
    accessible_viewer: accessible_module.AccessibleDiffViewer,
    accessible_viewer_should_be_visible: bool = false,
    moved_blocks: moved_feature.MovedBlocksLinesFeature = undefined,
    inline_margin_menu: inline_margin.MenuController,
    gutter_toolbar: gutter_feature.DiffGutterToolbar = undefined,
    /// Mounted gutter, toolbar, moved-block connectors and overview ruler.
    chrome: diff_chrome.Chrome,
    input_container: ?*ui.Node = null,
    revert_buttons: revert_feature.RevertButtonsFeature = undefined,
    screen_x: usize = 0,
    screen_y: usize = 0,
    move_listener: ?*runOnChangeModule.RunOnChange(?usize, void) = null,
    compare_listener: ?*runOnChangeModule.RunOnChange(?usize, void) = null,
    diff_listener: ?*runOnChangeModule.RunOnChange(void, void) = null,
    reveal_boundary_listener: ?SignalSubscription = null,
    reveal_last: bool = false,
    context_state: ContextState = .{},
    on_did_change_model: Emitter(void),
    on_did_change_context: Emitter(void),
    on_did_change_focused_side: Emitter(Side),
    on_did_update_diff: Emitter(void),
    contributions: std.ArrayList(@import("../../editorExtensions.zig").DiffEditorContribution) = .empty,
    code_editor_service: ?@import("../../services/codeEditorService.zig").ICodeEditorService = null,
    native_input_services: ?NativeInputServices = null,

    laying_out: bool = false,
    layout_pending: bool = false,

    editors: diff_editor_editors.DiffEditorEditors,
    original_editor: *Editor,
    modified_editor: *Editor,
    original_view: *View,
    modified_view: *View,

    sash_layout: sash_mod.SashLayout = .{},
    sash: sash_mod.DiffEditorSash = .{},
    focused: Side = .modified,
    current_change: ?usize = null,
    /// Keep the focused vertical position through a pane layout change.
    sync_top_line: bool = true,
    message: ?[]u8 = null,
    width_observable: *observableModule.ObservableValue(usize, void),
    height_observable: *observableModule.ObservableValue(usize, void),

    pub const NativeInputServices = struct {
        context: *anyopaque,
        handle_key: *const fn (*anyopaque, *ui.KeyEvent) anyerror!bool,
        mouse_target: MouseTarget,
        dispose: *const fn (*anyopaque) void,
    };

    /// Match the native adapter before accessing terminal-only view parts.
    pub fn fromInterface(editor: @import("../../editorBrowser.zig").IDiffEditor) ?*Self {
        if (editor.get_original_editor != &getOriginalEditor) return null;
        return @ptrCast(@alignCast(editor.context));
    }

    pub fn interface(self: *Self) @import("../../editorBrowser.zig").IDiffEditor {
        return .{
            .context = self,
            .switch_side = CommandAdapter.call(switchSide),
            .map_to_other_side = mapSelectionToOtherSide,
            .exit_compare_move = CommandAdapter.call(exitCompareMove),
            .revert_focused = CommandAdapter.call(revertFocusedRangeMappings),
            .revert_ranges = revertToolbarRanges,
            .get_original_editor = getOriginalEditor,
            .delegated_editor = @import("delegatingEditorImpl.zig").forTarget(self, getModifiedEditor),
            .collapse_all = CommandAdapter.call(collapseAllUnchangedRegions),
            .show_all = CommandAdapter.call(showAllUnchangedRegions),
            .accessible_next = CommandAdapter.call(accessibleDiffViewerNext),
            .accessible_previous = CommandAdapter.call(accessibleDiffViewerPrev),
            .run_gutter_hunk = runGutterHunk,
            .on_did_update_diff = &self.on_did_update_diff,
            .on_did_change_model = &self.on_did_change_model,
            .render_side_by_side = isRenderSideBySide,
            .refresh_word_wrap = CommandAdapter.call(refreshWordWrapLayout),
            .get_computation_result = getDiffComputationResult,
            .get_modified_control = getModifiedControl,
            .get_max_computation_time = getMaxComputationTime,
            .focus_modified = focusModifiedControl,
            .set_accessibility_help_keybinding = setHelpKeybinding,
            .is_embedded = self.currentOptions().is_in_embedded_editor,
        };
    }

    fn getOriginalEditor(context: *anyopaque) ?ICodeEditor {
        const self: *Self = @ptrCast(@alignCast(context));
        return self.original_editor.interface();
    }
    fn getModifiedEditor(context: *anyopaque) ?ICodeEditor {
        const self: *Self = @ptrCast(@alignCast(context));
        return self.modified_editor.interface();
    }
    fn isRenderSideBySide(context: *anyopaque) bool {
        const self: *Self = @ptrCast(@alignCast(context));
        return self.sideBySide();
    }
    fn refreshWordWrapLayout(self: *Self) !void {
        if (!self.hasModel()) return;
        self.layout(self.currentWidth(), self.currentHeight());
    }
    fn mapSelectionToOtherSide(context: *anyopaque) ?Range {
        const self: *Self = @ptrCast(@alignCast(context));
        if (self.state() == null) return null;
        return self.mapToOtherSide();
    }

    fn revertToolbarRanges(context: *anyopaque, mappings: []const view_model.RangeMapping) !void {
        const self: *Self = @ptrCast(@alignCast(context));
        if (self.hasModel()) try self.revertRangeMappings(mappings);
    }

    /// Register the stable widget, not its model-bound child Views.
    pub fn attachCodeEditorService(self: *Self, service: @import("../../services/codeEditorService.zig").ICodeEditorService) !void {
        if (self.code_editor_service) |previous| {
            if (previous.context == service.context) return;
            previous.removeDiffEditor(self.interface());
        }
        self.code_editor_service = null;
        try service.addDiffEditor(self.interface());
        self.code_editor_service = service;
    }

    fn setHelpKeybinding(context: *anyopaque, label: ?[]const u8) !void {
        const self: *Self = @ptrCast(@alignCast(context));
        const copy = if (label) |value| try self.allocator.dupe(u8, value) else null;
        if (self.accessibility_help_keybinding) |old| self.allocator.free(old);
        self.accessibility_help_keybinding = copy;
        try self.updateAriaLabels();
    }

    fn updateAriaLabels(self: *Self) !void {
        if (!self.hasModel()) return;
        const label = try diff_editor_editors.updateAriaLabel(self.allocator, "Editor content", self.currentOptions().accessibility_verbose, self.accessibility_help_keybinding);
        defer self.allocator.free(label);
        try self.original_view.setAriaLabel(label);
        try self.modified_view.setAriaLabel(label);
    }

    fn focusModifiedControl(context: *anyopaque) void {
        const self: *Self = @ptrCast(@alignCast(context));
        self.setFocus(.modified);
        self.modified_view.focusEditor();
        self.setEditorFocused(true);
    }

    fn getDiffComputationResult(context: *anyopaque) ?@import("../../editorBrowser.zig").DiffComputationResult {
        const self: *Self = @ptrCast(@alignCast(context));
        const value = self.state() orelse return null;
        return .{ .up_to_date = self.view_model.isDiffUpToDate(), .identical = value.identical, .quit_early = value.quit_early, .changes2 = value.mappings };
    }

    fn getMaxComputationTime(context: *anyopaque) i64 {
        const self: *Self = @ptrCast(@alignCast(context));
        return self.currentOptions().max_computation_time_ms;
    }

    fn getModifiedControl(context: *anyopaque) @import("../../editorBrowser.zig").ModifiedDiffControl {
        const self: *Self = @ptrCast(@alignCast(context));
        const Adapter = struct {
            fn add(ctx: *anyopaque, widget: @import("../../editorBrowser.zig").IOverlayWidget) !void {
                const view: *View = @ptrCast(@alignCast(ctx));
                try view.addOverlayWidget(widget);
            }
            fn remove(ctx: *anyopaque, id: []const u8) !void {
                const view: *View = @ptrCast(@alignCast(ctx));
                try view.removeOverlayWidget(id);
            }
            fn color(ctx: *anyopaque, id: []const u8, fallback: [3]u8) ui.Color {
                const view: *View = @ptrCast(@alignCast(ctx));
                return @import("../../../common/editorTheme.zig").resolveColor(view.themeColors(), id, fallback);
            }
            fn invalidate(ctx: *anyopaque) void {
                const view: *View = @ptrCast(@alignCast(ctx));
                view.invalidate();
            }
        };
        return .{ .editor = self.modified_editor.interface(), .overlays = .{ .context = self.modified_view, .add = Adapter.add, .remove = Adapter.remove, .color = Adapter.color, .invalidate = Adapter.invalidate } };
    }

    const Accessor = @import("../../../../platform/instantiation/common/instantiation.zig").ServicesAccessor;

    /// The workbench supplies the registered descriptors at composition.
    /// Resolve each instance in the pane scope, including recycled templates.
    pub const ContributionRegistry = struct {
        registrations: []const @import("../../editorExtensions.zig").DiffEditorContributionRegistration,
        attach_breadcrumbs: *const fn (Accessor, *Self) anyerror!void,
    };

    pub fn attachServices(accessor: Accessor, widget: *Self, registry: ContributionRegistry) !void {
        try widget.attachCodeEditorService((try accessor.get(@import("../../services/codeEditorService.zig").code_editor_service_id)).*);
        try widget.attachContributions(registry.registrations, accessor);
        try registry.attach_breadcrumbs(accessor, widget);
        try widget.attachMenuServices(accessor);
    }

    pub fn attachContributions(self: *Self, registrations: []const @import("../../editorExtensions.zig").DiffEditorContributionRegistration, accessor: @import("../../../../platform/instantiation/common/instantiation.zig").ServicesAccessor) !void {
        for (registrations) |registration| {
            for (self.contributions.items) |existing| {
                if (std.mem.eql(u8, existing.id, registration.id)) break;
            } else {
                if (try registration.create(self.allocator, self.interface(), accessor)) |contribution| {
                    errdefer contribution.dispose();
                    try self.contributions.append(self.allocator, contribution);
                }
            }
        }
    }

    pub fn detachContributions(self: *Self) void {
        for (self.contributions.items) |contribution| contribution.dispose();
        self.contributions.clearRetainingCapacity();
    }

    fn runGutterHunk(context: *anyopaque, id: []const u8) !void {
        const self: *Self = @ptrCast(@alignCast(context));
        if (self.focused != .modified) return;
        if (!try self.gutter_toolbar.runCurrentHunk(id)) self.modified_editor.setMessage("No hunk found at cursor position.", .{});
    }

    const CommandAdapter = struct {
        fn call(comptime command: fn (*Self) anyerror!void) *const fn (*anyopaque) anyerror!void {
            return struct {
                fn run(context: *anyopaque) anyerror!void {
                    const widget: *Self = @ptrCast(@alignCast(context));
                    try command(widget);
                }
            }.run;
        }
    };

    pub fn create(
        install: ?Editor.InstallContributions,
        factory: *const fn (Allocator, *Editor) anyerror!*View,
        allocator: Allocator,
        io: Io,
        original_path: []const u8,
        modified_path: []const u8,
        original_text: []const u8,
        modified_text: []const u8,
        original_label: []const u8,
        modified_label: []const u8,
        width: usize,
        height: usize,
        options: Options,
    ) !*Self {
        return createWithDiff(install, factory, allocator, io, original_path, modified_path, original_text, modified_text, original_label, modified_label, width, height, options, null);
    }

    pub fn createWithDiff(
        install: ?Editor.InstallContributions,
        factory: *const fn (Allocator, *Editor) anyerror!*View,
        allocator: Allocator,
        io: Io,
        original_path: []const u8,
        modified_path: []const u8,
        original_text: []const u8,
        modified_text: []const u8,
        original_label: []const u8,
        modified_label: []const u8,
        width: usize,
        height: usize,
        options: Options,
        computed: ?IDocumentDiff,
    ) !*Self {
        return createWithModelSources(.{ .install_contributions = install, .view_factory = factory }, allocator, io, original_path, modified_path, original_text, modified_text, original_label, modified_label, width, height, options, .{}, computed);
    }

    /// Create independently owned inner editor views over resolved model
    /// sources. The documents remain owned by their inputs; a snapshot
    /// without a resolved model uses the provided immutable text.
    pub const ModelSources = struct {
        original: ?*EditorDocument = null,
        modified: ?*EditorDocument = null,
        /// A multi-diff item owns its model independently of a bound view.
        view_model: ?*DiffEditorViewModel = null,
    };

    pub const Host = struct {
        view_factory: editor_view.EditorViewFactory,
        window: ?*window_dispatch.Queue = null,
        install_contributions: ?Editor.InstallContributions = null,
    };

    pub fn createWithModelSources(
        host: Host,
        allocator: Allocator,
        io: Io,
        original_path: []const u8,
        modified_path: []const u8,
        original_text: []const u8,
        modified_text: []const u8,
        original_label: []const u8,
        modified_label: []const u8,
        width: usize,
        height: usize,
        options: Options,
        sources: ModelSources,
        computed: ?IDocumentDiff,
    ) !*Self {
        const original_document = sources.original orelse try EditorDocument.createFromText(allocator, io, original_path, original_text, null);
        defer if (sources.original == null) original_document.release();
        const modified_document = sources.modified orelse try EditorDocument.createFromText(allocator, io, modified_path, modified_text, null);
        defer if (sources.modified == null) modified_document.release();
        const self = try createDetached(host, allocator, io, width, height, options);
        errdefer self.destroy();
        try self.setDiffModel(.{
            .original = original_document,
            .modified = modified_document,
            .original_path = original_path,
            .modified_path = modified_path,
            .original_label = original_label,
            .modified_label = modified_label,
            .options = options,
            .width = width,
            .height = height,
            .view_model = sources.view_model,
            .computed = computed,
        });
        return self;
    }

    /// DiffEditorWidget owns its two CodeEditorWidgets independently of
    /// the currently attached diff model. The native View/feature
    /// registrations have the shorter model attachment lifetime.
    pub fn createDetached(
        host: Host,
        allocator: Allocator,
        io: Io,
        width: usize,
        height: usize,
        options: Options,
    ) !*Self {
        const self = try allocator.create(Self);
        errdefer allocator.destroy(self);
        const inner_options: Editor.CreateOptions = .{
            .in_diff_editor = true,
            .window = host.window,
            .contributions = if (host.install_contributions) |callback| .{ .custom = callback } else .registered,
        };
        const original = try Editor.createDetached(allocator, io, width, height, inner_options);
        errdefer destroyEditor(original);
        const modified = try Editor.createDetached(allocator, io, width, height, inner_options);
        errdefer destroyEditor(modified);
        const options_observable = try observableModule.observableValue(Options, void, allocator, "DiffEditorWidget.options", options.normalize(), null);
        errdefer options_observable.destroy();
        const width_observable = try observableModule.observableValue(usize, void, allocator, "DiffEditorWidget.width", @max(width, 1), null);
        errdefer width_observable.destroy();
        const height_observable = try observableModule.observableValue(usize, void, allocator, "DiffEditorWidget.height", @max(height, 1), null);
        errdefer height_observable.destroy();
        const inline_mode_observable = try observableModule.observableValue(bool, void, allocator, "DiffEditorWidget.inlineMode", false, null);
        errdefer inline_mode_observable.destroy();
        const width_based_layout = try diff_editor_options.WidthBasedLayout.init(allocator);
        errdefer width_based_layout.deinit();
        const side_by_side_observable = try derivedModule.derivedOpts(bool, allocator, .{ .debug_name = "DiffEditorWidget.sideBySide" }, inline_mode_observable, computeSideBySide, null);
        errdefer side_by_side_observable.destroy();
        const show_moves_observable = try derivedModule.derivedOpts(bool, allocator, .{ .debug_name = "DiffEditorWidget.showMoves" }, self, computeShowMoves, null);
        errdefer show_moves_observable.destroy();
        const use_true_inline_view_observable = try derivedModule.derivedOpts(bool, allocator, .{ .debug_name = "DiffEditorWidget.useTrueInlineView" }, self, computeUseTrueInlineView, null);
        errdefer use_true_inline_view_observable.destroy();
        self.* = .{
            .allocator = allocator,
            .io = io,
            .view_factory = host.view_factory,
            .original_path = &.{},
            .modified_path = &.{},
            .original_label = &.{},
            .modified_label = &.{},
            .options_observable = options_observable,
            .view_model = undefined,
            .owns_view_model = false,
            .decorations = undefined,
            .on_did_change_model = .init(allocator),
            .on_did_change_context = .init(allocator),
            .on_did_change_focused_side = .init(allocator),
            .on_did_update_diff = .init(allocator),
            .accessible_viewer = accessible_module.AccessibleDiffViewer.init(allocator),
            .inline_margin_menu = .{ .allocator = allocator },
            .chrome = diff_chrome.Chrome.init(allocator),
            .editors = .init(allocator, original, modified),
            .original_editor = original,
            .modified_editor = modified,
            .original_view = undefined,
            .modified_view = undefined,
            .width_observable = width_observable,
            .height_observable = height_observable,
            .inline_mode_observable = inline_mode_observable,
            .width_based_layout = width_based_layout,
            .side_by_side_observable = side_by_side_observable,
            .show_moves_observable = show_moves_observable,
            .use_true_inline_view_observable = use_true_inline_view_observable,
        };
        if (host.window) |window| self.bindWindowFeatures(window);
        return self;
    }

    pub const ModelBinding = struct {
        original: *EditorDocument,
        modified: *EditorDocument,
        original_path: []const u8,
        modified_path: []const u8,
        original_label: []const u8 = "Original",
        modified_label: []const u8 = "Modified",
        options: Options,
        width: usize,
        height: usize,
        view_model: ?*DiffEditorViewModel = null,
        computed: ?IDocumentDiff = null,
    };

    pub fn onDidContentSizeChange(self: *Self) *Emitter(@import("../../../common/viewModelEventDispatcher.zig").ContentSizeChangedEvent) {
        return &self.editors.on_did_content_size_change;
    }

    pub fn getContentHeight(self: *const Self) f64 {
        return if (self.hasModel()) self.editors.getContentHeight() else 0;
    }

    pub fn hasModel(self: *const Self) bool {
        return self.model_attached;
    }

    pub fn getViewModel(self: *const Self) ?*DiffEditorViewModel {
        return if (self.hasModel()) self.view_model else null;
    }

    pub fn setDiffModel(self: *Self, binding: ?ModelBinding) !void {
        const had_model = self.hasModel();
        if (binding) |value| {
            if (value.view_model) |vm| {
                if (vm.model.original != value.original.model or vm.model.modified != value.modified.model) return error.DiffModelMismatch;
                if (had_model and vm == self.view_model) return;
            }
            // The caller may refer to the outgoing documents and labels.
            // Keep them alive until the next attachment has taken ownership.
            value.original.retain();
            defer value.original.release();
            value.modified.retain();
            defer value.modified.release();
            var next = value;
            var scratch = std.heap.ArenaAllocator.init(self.allocator);
            defer scratch.deinit();
            if (had_model) {
                const a = scratch.allocator();
                next.original_path = try a.dupe(u8, next.original_path);
                next.modified_path = try a.dupe(u8, next.modified_path);
                next.original_label = try a.dupe(u8, next.original_label);
                next.modified_label = try a.dupe(u8, next.modified_label);
            }
            var retained = self.detachModel(next);
            self.attachModel(next, &retained) catch |err| {
                retained.dispose();
                self.original_editor.setModel(null) catch {};
                self.modified_editor.setModel(null) catch {};
                self.width_based_layout.resetWidthBasedLayout();
                if (had_model) self.emitModelChanged();
                return err;
            };
        } else {
            if (!had_model) return;
            _ = self.detachModel(null);
            self.on_did_change_context.fire({}) catch {};
        }
        self.emitModelChanged();
    }

    fn emitModelChanged(self: *Self) void {
        if (self.command_context) |keys| keys.update(self);
        self.on_did_change_model.fire({}) catch {};
        self.on_did_update_diff.fire({}) catch {};
    }

    const RetainedViews = struct {
        original: ?*View = null,
        modified: ?*View = null,
        was_focused: bool = false,
        focus: Side = .modified,

        fn dispose(self: *RetainedViews) void {
            if (self.original) |view| view.deinit();
            if (self.modified) |view| view.deinit();
            self.* = .{};
        }
    };

    fn attachModel(self: *Self, binding: ModelBinding, retained: *RetainedViews) !void {
        std.debug.assert(!self.hasModel());
        errdefer self.accessible_viewer.close();
        const allocator = self.allocator;
        const options = binding.options;
        const normalized_options = options.normalize();
        const width = binding.width;
        const height = binding.height;
        const computed = binding.computed;
        const original_path_copy = try allocator.dupe(u8, binding.original_path);
        errdefer allocator.free(original_path_copy);
        const modified_path_copy = try allocator.dupe(u8, binding.modified_path);
        errdefer allocator.free(modified_path_copy);
        const original_label_copy = try allocator.dupe(u8, binding.original_label);
        errdefer allocator.free(original_label_copy);
        const modified_label_copy = try allocator.dupe(u8, binding.modified_label);
        errdefer allocator.free(modified_label_copy);
        const is_inline = !normalized_options.renderSideBySide(width);
        const original_editor = self.original_editor;
        const modified_editor = self.modified_editor;
        // DiffEditorEditors constructs both CodeEditorWidgets with the
        // adjusted options before setModel. In particular an explicit
        // diff wordWrap override must be in effect before the initial
        // view-model projection, not only during the first layout.
        diff_editor_editors.applyWordWrap(original_editor, modified_editor, normalized_options.diff_word_wrap, !is_inline);
        original_editor.setReadOnly(!normalized_options.original_editable);
        modified_editor.setReadOnly(normalized_options.read_only);
        original_editor.setStatusRow(false);
        modified_editor.setStatusRow(false);
        original_editor.setLineDecorationsWidth(if (normalized_options.render_indicators) 1 else 0);
        modified_editor.setLineDecorationsWidth(if (normalized_options.render_indicators) 1 else 0);
        original_editor.disableFolding();
        modified_editor.disableFolding();
        original_editor.setViewport(@max(width, 1), @max(height, 1));
        modified_editor.setViewport(@max(width, 1), @max(height, 1));
        try original_editor.setModel(binding.original);
        try modified_editor.setModel(binding.modified);

        const owns_view_model = binding.view_model == null;
        const diff_model = binding.view_model orelse try allocator.create(DiffEditorViewModel);
        if (owns_view_model) diff_model.* = try DiffEditorViewModel.init(allocator, original_editor.model, modified_editor.model, diff_view_model.Options.fromEditor(normalized_options, !is_inline));
        errdefer if (owns_view_model) {
            diff_model.deinit();
            allocator.destroy(diff_model);
        };
        if (diff_model.model.original != original_editor.model or diff_model.model.modified != modified_editor.model) return error.DiffModelMismatch;
        if (owns_view_model) {
            if (computed) |result| try diff_model.applyComputedDiff(result) else try diff_model.compute();
        } else if (computed != null) return error.SharedDiffModelAlreadyComputed;
        const diff_state = diff_model.stateRef() orelse return error.DiffUnavailable;

        const original_view = retained.original orelse try self.view_factory(allocator, original_editor);
        retained.original = null;
        errdefer original_view.deinit();
        const modified_view = retained.modified orelse try self.view_factory(allocator, modified_editor);
        retained.modified = null;
        errdefer modified_view.deinit();

        original_view.setStatusBarVisible(false) catch {};
        modified_view.setStatusBarVisible(false) catch {};

        // The model decorations store pointers into the options structs owned
        // by `DiffEditorDecorations`, so it must live at a stable address
        // before the first update (a by-value field would be moved during the
        // struct assignment below).
        const decorations = try allocator.create(DiffEditorDecorations);
        errdefer allocator.destroy(decorations);
        decorations.* = try DiffEditorDecorations.init(
            allocator,
            original_editor.model,
            modified_editor.model,
            1000,
            1001,
            .{
                .render_indicators = options.render_indicators,
                .show_empty_decorations = normalized_options.show_empty_decorations,
                .use_true_inline_view = normalized_options.use_true_inline_view and is_inline,
                // The diff owns its combined overview ruler, not the
                // individual editors' decoration rulers.
                .render_overview_ruler = false,
            },
        );
        errdefer decorations.deinit();
        try decorations.update(diff_state, normalized_options.show_moves and !is_inline);

        self.original_path = original_path_copy;
        self.modified_path = modified_path_copy;
        self.original_label = original_label_copy;
        self.modified_label = modified_label_copy;
        self.options_observable.set(normalized_options, null, null);
        self.inline_mode_observable.set(is_inline, null, null);
        self.focused = retained.focus;
        if (is_inline) self.focused = .modified;
        self.view_model = diff_model;
        self.owns_view_model = owns_view_model;
        self.decorations = decorations;
        self.original_view = original_view;
        self.modified_view = modified_view;
        self.model_attached = true;
        errdefer self.model_attached = false;
        try self.editors.attach();
        errdefer self.editors.detach();
        self.gutter_toolbar = .{ .allocator = allocator, .model = self.view_model, .original = original_editor, .modified = modified_editor };
        errdefer self.gutter_toolbar.deinit();
        if (owns_view_model) self.view_model.setHideUnchangedRegions(normalized_options.hide_unchanged_regions);
        try self.overview.init(allocator, original_editor, modified_editor);
        errdefer self.overview.deinit(original_editor, modified_editor);
        try self.zones.init(allocator, original_editor, original_view.viewZones(), modified_editor, modified_view.viewZones(), modified_view.terminal_view_host, modified_view.lineStyleFunction(), modified_view.decorationBitsFunction(), normalized_options.render_indicators, self.state().?.mappings);
        self.zones.setRevertHandler(self, revertZoneArrow);
        errdefer self.zones.deinit();
        try self.hide_unchanged.init(allocator, self.view_model, &self.zones, original_editor, original_view.viewZones(), modified_editor, modified_view.viewZones(), normalized_options);
        errdefer self.hide_unchanged.deinit();
        if (self.original_editor.window_queue) |window| self.attachModelPointerCapture(window);
        try self.revert_buttons.init(allocator, self.view_model, modified_editor, modified_view.terminal_view_host, .{ .context = self, .revert = revertMarginChange });
        errdefer self.revert_buttons.deinit();
        try self.moved_blocks.init(allocator, self.view_model, &self.zones, original_editor, original_view.viewZones(), modified_editor, modified_view.viewZones(), self, onMoveWidthChanged, onCompareMove);
        errdefer self.moved_blocks.deinit();
        self.move_listener = try runOnChangeModule.runOnChange(?usize, void, allocator, self.view_model.activeMovedTextObservable(), self, onActiveMoveChanged);
        errdefer self.move_listener.?.destroy();
        self.compare_listener = try runOnChangeModule.runOnChange(?usize, void, allocator, self.view_model.movedTextToCompareObservable(), self, onCompareChanged);
        errdefer self.compare_listener.?.destroy();
        self.diff_listener = try runOnChangeModule.runOnChange(void, void, allocator, self.view_model.diffChangedObservable(), self, onDiffChanged);
        errdefer self.diff_listener.?.destroy();
        try self.view_model.startListening();
        try self.updateAccessibleGroups();
        // Keep the line views alive for layout changes and recomputation.
        self.layout(width, height);
        if (retained.was_focused) {
            self.focusedView().focusEditor();
            self.setEditorFocused(true);
        }
        try self.updateAccessibleViewerVisibility();
        if (self.accessibility_help_keybinding != null) try self.updateAriaLabels();
        self.view_model.mounted_view_count += 1;
    }

    fn destroyEditor(editor: *Editor) void {
        const allocator = editor.allocator;
        editor.deinit();
        allocator.destroy(editor);
    }

    pub fn destroy(self: *Self) void {
        if (self.command_context) |keys| keys.activate(null);
        const allocator = self.allocator;
        if (self.code_editor_service) |service| service.removeDiffEditor(self.interface());
        self.code_editor_service = null;
        _ = self.detachModel(null);
        self.options_observable.destroy();
        self.width_observable.destroy();
        self.height_observable.destroy();
        self.inline_mode_observable.destroy();
        self.side_by_side_observable.destroy();
        self.show_moves_observable.destroy();
        self.use_true_inline_view_observable.destroy();
        self.width_based_layout.deinit();
        self.contributions.deinit(allocator);
        self.smooth_resize.deinit();
        self.chrome.deinit();
        self.on_did_change_model.deinit();
        self.on_did_change_context.deinit();
        self.on_did_change_focused_side.deinit();
        self.on_did_update_diff.deinit();
        self.editors.deinit();
        destroyEditor(self.original_editor);
        destroyEditor(self.modified_editor);
        if (self.accessibility_help_keybinding) |key| allocator.free(key);
        allocator.destroy(self);
    }

    /// Dispose the model-specific bindings before detaching either
    /// CodeEditorWidget. An unbound template retains only widget-level
    /// state (options, event emitters and native resize subscription).
    fn detachModel(self: *Self, next: ?ModelBinding) RetainedViews {
        if (next == null) self.detachPointer();
        if (!self.hasModel()) return .{};
        const allocator = self.allocator;
        const retain_original = if (next) |binding| binding.original == self.original_editor.document else false;
        const retain_modified = if (next) |binding| binding.modified == self.modified_editor.document else false;
        const retained: RetainedViews = .{
            .original = if (retain_original) self.original_view else null,
            .modified = if (retain_modified) self.modified_view else null,
            .was_focused = if (next != null) self.focusedView().isFocused() else false,
            .focus = self.focused,
        };
        if (self.native_input_services) |services| {
            self.native_input_services = null;
            services.dispose(services.context);
        }
        self.detachContributions();
        self.editors.detach();
        self.sash.cancelDrag();
        self.gutter_toolbar.deinit();
        self.revert_buttons.deinit();
        // The accessible viewer is owned by the widget. A direct model
        // replacement only updates the groups in its existing view model.
        if (next == null) {
            self.accessible_viewer_should_be_visible = false;
            self.accessible_viewer.close();
            self.accessible_viewer.can_close = true;
        }
        self.inline_margin_menu.deinit();
        if (self.reveal_boundary_listener) |listener| listener.dispose();
        self.reveal_boundary_listener = null;
        if (self.diff_listener) |listener| listener.destroy();
        if (self.move_listener) |listener| listener.destroy();
        if (self.compare_listener) |listener| listener.destroy();
        self.diff_listener = null;
        self.move_listener = null;
        self.moved_blocks.deinit();
        self.detachBreadcrumbs();
        self.hide_unchanged.deinit();
        self.zones.deinit();
        self.overview.deinit(self.original_editor, self.modified_editor);
        self.decorations.deinit();
        allocator.destroy(self.decorations);
        self.view_model.mounted_view_count -= 1;
        if (self.owns_view_model) {
            self.view_model.deinit();
            allocator.destroy(self.view_model);
        }
        if (!retain_original) self.original_view.deinit();
        if (!retain_modified) self.modified_view.deinit();
        self.model_attached = false;
        if (next == null) {
            self.original_editor.setModel(null) catch {};
            self.modified_editor.setModel(null) catch {};
        }
        allocator.free(self.original_path);
        allocator.free(self.modified_path);
        allocator.free(self.original_label);
        allocator.free(self.modified_label);
        self.original_path = &.{};
        self.modified_path = &.{};
        self.original_label = &.{};
        self.modified_label = &.{};
        self.view_model = undefined;
        self.owns_view_model = false;
        self.width_based_layout.modelChanged();
        self.original_scroll_anchor = null;
        self.modified_scroll_anchor = null;
        self.inline_margin_menu = .{ .allocator = allocator };
        self.focused = .modified;
        self.current_change = null;
        self.screen_x = 0;
        self.screen_y = 0;
        if (!retain_original or !retain_modified) self.width_based_layout.resetWidthBasedLayout();
        self.sash = .{};
        if (self.message) |message| allocator.free(message);
        self.message = null;
        self.context_state = .{};
        return retained;
    }

    pub fn updateOptions(self: *Self, raw_options: Options) !bool {
        return self.updateOptionsWithDiff(raw_options, null);
    }

    pub fn updateOptionsWithDiff(self: *Self, raw_options: Options, computed: ?IDocumentDiff) !bool {
        const options = raw_options.normalize();
        const old = self.currentOptions();
        if (std.meta.eql(old, options) and computed == null) return false;
        if (!self.hasModel()) {
            if (computed != null) return error.DiffUnavailable;
            self.width_based_layout.updateOptions(old, options);
            self.options_observable.set(options, null, null);
            self.original_editor.setReadOnly(!options.original_editable);
            self.modified_editor.setReadOnly(options.read_only);
            return true;
        }
        self.width_based_layout.updateOptions(old, options);
        self.options_observable.set(options, null, null);
        const side_by_side = self.width_based_layout.renderSideBySide(options, false, self.isSimpleDiff());
        const next_base = if (self.owns_view_model) diff_view_model.Options.fromEditor(options, side_by_side) else self.view_model.options();
        const needs_compute = !std.meta.eql(self.view_model.options(), next_base);
        if (!options.enable_split_view_resizing) self.sash.cancelDrag();
        if (!options.render_overview_ruler) self.overview.cancelDrag();
        if (old.accessibility_verbose != options.accessibility_verbose) try self.updateAriaLabels();
        self.original_editor.setReadOnly(!options.original_editable);
        self.modified_editor.setReadOnly(options.read_only);
        if (old.read_only != options.read_only) try self.gutter_toolbar.refreshMenus();
        if (self.owns_view_model) self.view_model.setOptions(next_base);
        self.original_editor.setLineDecorationsWidth(if (options.render_indicators) 1 else 0);
        self.modified_editor.setLineDecorationsWidth(if (options.render_indicators) 1 else 0);
        self.zones.setRenderIndicators(options.render_indicators);
        try self.hide_unchanged.updateOptions(options);
        if (self.owns_view_model) self.view_model.setHideUnchangedRegions(options.hide_unchanged_regions);
        if (computed) |diff| {
            try self.view_model.applyComputedDiff(diff);
        } else if (needs_compute and self.view_model.worker == null) {
            try self.view_model.compute();
        } else {
            if (needs_compute) self.view_model.requestRecompute(0);
            self.zones.beginBatch();
            defer self.zones.endBatch();
            try self.updateDiffDecorations();
        }
        self.layout(self.currentWidth(), self.currentHeight());
        try self.updateAccessibleViewerVisibility();
        return true;
    }

    fn updateDiffDecorations(self: *Self) !void {
        var config = self.decorations.currentConfig();
        config.render_indicators = self.currentOptions().render_indicators;
        config.show_empty_decorations = self.currentOptions().show_empty_decorations;
        config.use_true_inline_view = self.useTrueInlineView();
        const show_moves = self.showMoves();
        const compare = if (show_moves) self.view_model.movedTextToCompare() else null;
        self.zones.setCompareMove(if (compare) |index| &self.state().?.moved_texts[index] else null, self.focused == .original);
        try self.decorations.setConfigWithMoveState(config, self.state().?, show_moves, self.view_model.activeMovedText(), compare);
        self.original_view.invalidate();
        self.modified_view.invalidate();
    }

    fn onDiffChanged(self: *Self, _: void, _: void, _: []const void) anyerror!void {
        try onDiffStateChanged({}, self);
    }

    fn onDiffStateChanged(_: void, self: *Self) anyerror!void {
        self.zones.beginBatch();
        errdefer {
            self.zones.endBatch();
            self.layout(self.currentWidth(), self.currentHeight());
        }
        try self.zones.replaceMappings(self.state().?.mappings);
        try self.moved_blocks.onDiffChanged();
        try self.updateDiffDecorations();
        if (self.current_change) |index| {
            if (index >= self.changeCount()) self.current_change = if (self.changeCount() > 0) self.changeCount() - 1 else null;
        }
        self.overview.invalidate();
        try self.gutter_toolbar.updateSelection();
        try self.revert_buttons.update();
        try self.updateAccessibleGroups();
        self.zones.endBatch();
        self.layout(self.currentWidth(), self.currentHeight());
        self.on_did_update_diff.fire({}) catch {};
    }

    pub fn currentOptions(self: *const Self) Options {
        return self.options_observable.get();
    }

    pub fn currentWidth(self: *const Self) usize {
        return self.width_observable.get();
    }

    pub fn widthObservable(self: *Self) @import("../../../../base/common/observableInternal/base.zig").Observable(usize) {
        return self.width_observable.observable();
    }

    pub fn currentHeight(self: *const Self) usize {
        return self.height_observable.get();
    }

    pub fn heightObservable(self: *Self) @import("../../../../base/common/observableInternal/base.zig").Observable(usize) {
        return self.height_observable.observable();
    }

    pub fn inlineMode(self: *const Self) bool {
        return self.inline_mode_observable.get();
    }

    pub fn inlineModeObservable(self: *Self) @import("../../../../base/common/observableInternal/base.zig").Observable(bool) {
        return self.inline_mode_observable.observable();
    }

    pub fn sideBySideObservable(self: *Self) @import("../../../../base/common/observableInternal/base.zig").Observable(bool) {
        return self.side_by_side_observable.observable();
    }

    pub fn state(self: *const Self) ?*const DiffState {
        return if (self.hasModel()) self.view_model.stateRef() else null;
    }

    pub fn lineCount(self: *Self) usize {
        return self.modified_editor.viewLineCount();
    }

    pub fn sideBySide(self: *const Self) bool {
        return self.side_by_side_observable.get();
    }

    fn computeSideBySide(inline_mode: *observableModule.ObservableValue(bool, void), reader: *derivedModule.DerivedReader(void)) anyerror!bool {
        return !reader.read(bool, inline_mode.observable());
    }

    pub fn showMoves(self: *const Self) bool {
        return self.show_moves_observable.get();
    }

    pub fn showMovesObservable(self: *const Self) @import("../../../../base/common/observableInternal/base.zig").Observable(bool) {
        return self.show_moves_observable.observable();
    }

    fn computeShowMoves(self: *Self, reader: *derivedModule.DerivedReader(void)) anyerror!bool {
        const options = reader.read(Options, self.options_observable.observable());
        return options.show_moves and reader.read(bool, self.side_by_side_observable.observable());
    }

    pub fn useTrueInlineView(self: *const Self) bool {
        return self.use_true_inline_view_observable.get();
    }

    pub fn useTrueInlineViewObservable(self: *const Self) @import("../../../../base/common/observableInternal/base.zig").Observable(bool) {
        return self.use_true_inline_view_observable.observable();
    }

    fn computeUseTrueInlineView(self: *Self, reader: *derivedModule.DerivedReader(void)) anyerror!bool {
        const options = reader.read(Options, self.options_observable.observable());
        return options.use_true_inline_view and reader.read(bool, self.inline_mode_observable.observable());
    }

    fn setInlineMode(self: *Self, inline_mode: bool) !void {
        if (self.inlineMode() == inline_mode) return;
        self.inline_mode_observable.set(inline_mode, null, null);
        if (inline_mode) {
            self.sash.cancelDrag();
            self.view_model.setMovedTextToCompare(null);
            self.view_model.setMovedTextFromCursor(null);
            self.setFocus(.modified);
            self.original_view.detach();
        } else {
            // Leaving inline mode removes the forced left-hand wordWrapOverride2='off'
            // so ToggleWordWrapController can restore any transient model state.
            self.original_editor.setWordWrapOverride2(.inherit);
        }
        var config = self.decorations.currentConfig();
        config.use_true_inline_view = self.useTrueInlineView();
        try self.decorations.setConfig(config, self.state().?, self.showMoves());
        // The standalone view model observes this widget's derived showMoves.
        // A multi-diff document owns a separate options instance.
        if (self.owns_view_model and self.view_model.options().show_moves != self.showMoves()) {
            self.view_model.setOptions(diff_view_model.Options.fromEditor(self.currentOptions(), self.sideBySide()));
            self.view_model.requestRecompute(0);
        }
    }

    pub fn attachWindow(self: *Self, window: *window_dispatch.Queue) void {
        if (self.sash.capture_window == window) return;
        self.original_editor.attachWindow(window);
        self.modified_editor.attachWindow(window);
        self.bindWindowFeatures(window);
    }

    fn bindWindowFeatures(self: *Self, window: *window_dispatch.Queue) void {
        self.smooth_resize.attach(window) catch {};
        self.sash.attachWindow(window, .{ .context = self, .layout = &self.sash_layout, .geometry = captureSashGeometry, .changed = capturedSashChanged });
        if (self.hasModel()) self.attachModelPointerCapture(window);
    }

    fn attachModelPointerCapture(self: *Self, window: *window_dispatch.Queue) void {
        self.hide_unchanged.attachWindow(window);
        self.zones.attachWindow(window, .{ .context = self, .invalidate = capturedDeletedSelectionChanged });
        self.overview.attachWindow(window, .{ .context = self, .editor = self.modified_editor, .scrolled = capturedOverviewScrolled });
    }

    fn captureSashGeometry(context: *anyopaque) sash_mod.DiffEditorSash.Geometry {
        const self: *Self = @ptrCast(@alignCast(context));
        const widths = self.paneWidths();
        return .{
            .sash_left = widths.original,
            .content_width = self.currentWidth() -| widths.overview -| widths.gutter -| widths.moves -| widths.toolbar,
            .enabled = self.hasModel() and self.sideBySide() and self.currentOptions().enable_split_view_resizing,
        };
    }

    fn capturedSashChanged(context: *anyopaque) void {
        const self: *Self = @ptrCast(@alignCast(context));
        self.layout(self.currentWidth(), self.currentHeight());
    }

    fn capturedDeletedSelectionChanged(context: *anyopaque) void {
        const self: *Self = @ptrCast(@alignCast(context));
        if (self.hasModel()) self.modified_view.invalidate();
    }

    fn capturedOverviewScrolled(context: *anyopaque) void {
        const self: *Self = @ptrCast(@alignCast(context));
        if (self.hasModel() and self.sideBySide()) self.syncScrollFromPane(.modified);
    }

    pub fn layout(self: *Self, width: usize, height: usize) void {
        self.layoutWithResizeStart(width, height, null);
    }

    /// A host can pass the initial width of a continuous resize gesture.
    pub fn layoutWithResizeStart(self: *Self, width: usize, height: usize, smooth_resize_start_width: ?usize) void {
        if (!self.hasModel()) {
            self.width_observable.set(@max(width, 1), null, null);
            self.height_observable.set(@max(height, 1), null, null);
            return;
        }
        if (self.laying_out) {
            self.layout_pending = true;
            return;
        }
        self.laying_out = true;
        defer {
            self.laying_out = false;
            if (self.layout_pending) {
                self.layout_pending = false;
                self.layoutWithResizeStart(self.currentWidth(), self.currentHeight(), smooth_resize_start_width);
            }
        }
        self.zones.beginBatch();
        const smart_inline = self.isSimpleDiff();
        const resize_start = smooth_resize_start_width orelse self.smooth_resize.widthChanged(self.currentWidth(), width);
        self.width_based_layout.setWidth(self.currentOptions(), width, resize_start, false, smart_inline);
        const inline_mode = !self.width_based_layout.renderSideBySide(self.currentOptions(), false, smart_inline);
        if (self.inlineMode() != inline_mode) {
            self.setInlineMode(inline_mode) catch |err| {
                self.modified_editor.setMessage("diff layout failed: {s}", .{@errorName(err)});
            };
        }
        self.gutter_toolbar.setInlineMode(self.inlineMode()) catch {};
        self.hide_unchanged.setSideBySide(self.sideBySide());
        self.width_observable.set(@max(width, 1), null, null);
        self.height_observable.set(@max(height, 1), null, null);
        self.moved_blocks.setEnabled(self.showMoves()) catch {};
        self.revert_buttons.setEnabled(self.currentOptions().render_margin_revert_icon and self.sideBySide() and !self.currentOptions().read_only and !self.currentOptions().render_gutter_menu) catch {};
        self.moved_blocks.recomputeGeometry() catch {};
        diff_editor_editors.applyWordWrap(self.original_editor, self.modified_editor, self.currentOptions().diff_word_wrap, self.sideBySide());
        diff_editor_editors.applySubEditorOptions(self.original_view, self.modified_view, self.sideBySide(), self.currentOptions().hide_unchanged_regions or self.currentOptions().sticky_scroll_enabled == false, self.currentOptions().diff_code_lens);
        const widths = self.paneWidths();
        self.original_editor.setViewport(widths.original, self.currentHeight());
        self.modified_editor.setViewport(widths.modified, self.currentHeight());
        self.zones.use_true_inline_view = self.currentOptions().use_true_inline_view;
        self.zones.setMode(if (self.sideBySide()) .side_by_side else .inline_view);
        self.zones.endBatch();
        self.moved_blocks.recomputeGeometry() catch {};
        self.original_view.invalidate();
        self.modified_view.invalidate();
        self.overview.invalidate();
        self.accessible_viewer.layout(self.currentWidth(), self.currentHeight()) catch {};
        if (self.sync_top_line) self.syncTopLines();
        self.updateContextState(smart_inline);
    }

    fn updateContextState(self: *Self, smart_inline: bool) void {
        const next: ContextState = .{
            .has_changes = self.changeCount() > 0,
            .inline_mode = self.inlineMode(),
            .automatic_side_by_side = self.width_based_layout.renderSideBySideInAutomaticMode(self.currentOptions(), false, smart_inline),
            .temporary_inline_mode = self.width_based_layout.temporaryInlineMode(),
            .render_side_by_side = self.currentOptions().render_side_by_side,
            .auto_inline = self.currentOptions().use_inline_view_when_space_is_limited,
            .ignore_whitespace = self.currentOptions().ignore_trim_whitespace,
            .hide_unchanged = self.currentOptions().hide_unchanged_regions,
            .accessible_viewer_visible = self.accessible_viewer.visible(),
            .show_moves = self.currentOptions().show_moves,
        };
        if (std.meta.eql(self.context_state, next)) return;
        self.context_state = next;
        self.on_did_change_context.fire({}) catch {};
    }

    fn isSimpleDiff(self: *Self) bool {
        // initializeEmptyState provides a layout placeholder until the
        // first worker publication. Smart mode uses the first real diff.
        if (!self.hasModel() or self.view_model.regionsState() == null) return false;
        return self.width_based_layout.shouldRenderInlineViewInSmartMode(self.currentOptions(), self.state());
    }

    pub fn resetWidthBasedLayout(self: *Self) void {
        self.width_based_layout.resetWidthBasedLayout();
        self.layout(self.currentWidth(), self.currentHeight());
    }

    pub const PaneWidths = diff_editor_editors.PaneWidths;

    pub fn paneWidths(self: *const Self) PaneWidths {
        const overview = if (self.currentOptions().render_overview_ruler and self.currentWidth() >= (if (self.sideBySide()) @as(usize, 3) else 1) + overview_feature.width) overview_feature.width else 0;
        const minimum: usize = if (self.sideBySide()) 3 else 1;
        const toolbar = if (self.currentOptions().render_gutter_menu and self.gutter_toolbar.hasActions() and self.currentWidth() >= overview + minimum + gutter_feature.toolbar_width) gutter_feature.toolbar_width else 0;
        const moved_width = if (self.sideBySide()) @min(self.moved_blocks.width(), self.currentWidth() -| overview -| toolbar -| 3) else 0;
        var result = diff_editor_editors.computePaneWidths(
            self.currentWidth() - overview - moved_width - toolbar,
            self.sideBySide(),
            self.sash_layout.getRatio(self.currentOptions().split_view_default_ratio, self.currentOptions().enable_split_view_resizing),
            self.currentOptions().split_view_default_ratio,
            3,
        );
        if (!self.sideBySide() and !self.currentOptions().hide_original_line_numbers and !self.currentOptions().compact_mode) {
            // Inline mode retains the original editor up to decorationsLeft.
            // Clip to a whole number of cells and preserve one modified cell.
            result.original = @min(@max(@as(usize, 1), self.original_editor.gutterGlyphWidth() + self.original_editor.gutterNumberWidth()), result.modified -| 1);
            result.modified -= result.original;
        }
        result.overview = overview;
        result.moves = moved_width;
        result.toolbar = toolbar;
        return result;
    }

    /// Synchronize the two editors on the common vertical layout axis.
    pub fn syncTopLines(self: *Self) void {
        self.syncScrollFromPane(self.focused);
        self.original_view.invalidate();
        self.modified_view.invalidate();
    }

    pub fn saveViewState(self: *Self, allocator: Allocator) !IDiffEditorViewState {
        var original = try self.original_editor.saveViewState(allocator);
        errdefer original.deinit(allocator);
        var modified = try self.modified_editor.saveViewState(allocator);
        errdefer modified.deinit(allocator);
        return .{ .original = original, .modified = modified, .modelState = try self.view_model.serializeState(allocator) };
    }

    pub fn restoreViewState(self: *Self, saved: IDiffEditorViewState) !void {
        try self.original_editor.restoreViewState(saved.original);
        try self.modified_editor.restoreViewState(saved.modified);
        if (saved.modelState) |model_state| {
            try self.view_model.restoreSerializedState(model_state);
            // Collapsed view zones may have changed while restoring the
            // model state. Re-evaluate the saved model position against
            // the final layout rather than retaining a projected offset.
            self.original_editor.restoreScrollState(saved.original.viewState);
            self.modified_editor.restoreScrollState(saved.modified.viewState);
        }
        self.original_view.invalidate();
        self.modified_view.invalidate();
    }

    pub fn focusedEditor(self: *Self) *Editor {
        return if (self.focused == .original) self.original_editor else self.modified_editor;
    }

    pub fn focusedView(self: *Self) *View {
        return if (self.focused == .original) self.original_view else self.modified_view;
    }

    pub fn setFocus(self: *Self, side: Side) void {
        if (side == .original and !self.sideBySide()) return;
        if (self.focused == side) return;
        const was_focused = self.focusedView().isFocused();
        _ = self.focusedView().setFocused(false);
        self.focused = side;
        self.focusedView().focusEditor();
        if (was_focused) _ = self.focusedView().setFocused(true);
        self.on_did_change_focused_side.fire(side) catch {};
    }

    pub fn setEditorFocused(self: *Self, focused: bool) void {
        if (!self.hasModel()) return;
        _ = self.original_view.setFocused(focused and self.focused == .original and self.sideBySide());
        _ = self.modified_view.setFocused(focused and (self.focused == .modified or !self.sideBySide()));
    }

    /// Port of `DiffEditorWidget.onVisible`: the original side is notified
    /// before the modified side, matching upstream.
    pub fn onVisible(self: *Self) void {
        self.original_editor.onVisible();
        self.modified_editor.onVisible();
    }

    pub fn onHide(self: *Self) void {
        self.original_editor.onHide();
        self.modified_editor.onHide();
    }

    pub fn syncScrollAfterInput(self: *Self) void {
        if (self.sideBySide()) self.syncScrollFromPane(self.focused);
    }

    /// The caller requests navigation after choosing whether to restore
    /// state. A pending diff resumes on publication, never on a later model.
    pub fn revealFirstDiff(self: *Self) !void {
        try self.revealDiffBoundary(false);
    }

    /// Helix also needs the last mapping. Both endpoints use the same
    /// waitForDiff lifetime and _goTo path as VS Code's revealFirstDiff.
    pub fn revealDiffBoundary(self: *Self, last: bool) !void {
        if (!self.hasModel()) return;
        self.reveal_last = last;
        if (!self.view_model.isDiffUpToDate()) {
            if (self.reveal_boundary_listener == null)
                self.reveal_boundary_listener = try self.on_did_update_diff.listenDisposable(self, onDiffBoundary);
            return;
        }
        self.goToDiffBoundary();
    }

    fn onDiffBoundary(_: void, self: *Self) !void {
        if (self.view_model.isDiffUpToDate()) self.goToDiffBoundary();
    }

    fn goToDiffBoundary(self: *Self) void {
        if (self.reveal_boundary_listener) |listener| listener.dispose();
        self.reveal_boundary_listener = null;
        const diff_state = self.state() orelse return;
        if (diff_state.mappings.len == 0) return;
        const index = if (self.reveal_last) diff_state.mappings.len - 1 else 0;
        self.current_change = index;
        self.revealChange(index);
    }

    pub fn changeCount(self: *const Self) usize {
        const diff_state = self.state() orelse return 0;
        return diff_state.mappings.len;
    }

    pub fn nextChange(self: *Self) bool {
        const count = self.changeCount();
        if (count == 0) return false;
        const cursor = self.modified_editor.modelCursorPosition().lineNumber;
        var next: usize = 0;
        if (cursor != self.modified_editor.model.getLineCount()) {
            for (0..count) |index| {
                if (self.changeStart(index) > cursor) {
                    next = index;
                    break;
                }
            }
        }
        self.current_change = next;
        self.revealChange(next);
        return true;
    }

    pub fn previousChange(self: *Self) bool {
        const count = self.changeCount();
        if (count == 0) return false;
        const cursor = self.modified_editor.modelCursorPosition().lineNumber;
        var previous = count - 1;
        var index = count;
        while (index > 0) {
            index -= 1;
            if (self.changeStart(index) < cursor) {
                previous = index;
                break;
            }
        }
        self.current_change = previous;
        self.revealChange(previous);
        return true;
    }

    fn changeStart(self: *Self, index: usize) usize {
        return self.state().?.mappings[index].line_range_mapping.modified.startLineNumber;
    }

    fn revealChange(self: *Self, index: usize) void {
        if (index >= self.changeCount()) return;
        const mapping = self.state().?.mappings[index].line_range_mapping.modified;
        self.modified_editor.setPosition(.{
            .lineNumber = @min(mapping.startLineNumber, self.modified_editor.model.getLineCount()),
            .column = 1,
        }) catch {};
        // Upstream _goTo reveals the entire modified exclusive range
        // in the center. ViewLayout accounts for wrapped/zone rows.
        _ = self.modified_editor.revealRange(self.modified_editor.model.validateRange(mapping.toExclusiveRange()), .Center);
        _ = self.original_editor.setScrollTop(self.modified_editor.scrollTop());
        self.original_view.invalidate();
        self.modified_view.invalidate();
    }

    pub fn swapSides(self: *Self) void {
        self.swapSidesInternal() catch |err| self.modified_editor.setMessage("swap diff failed: {s}", .{@errorName(err)});
    }

    fn swapSidesInternal(self: *Self) !void {
        if (!self.owns_view_model) return error.SharedDiffModelCannotSwap;
        self.sash.cancelDrag();
        self.overview.cancelDrag();
        self.inline_margin_menu.deinit();
        const was_focused = self.focusedView().isFocused();
        const accessible = self.accessible_viewer.visible();
        self.accessible_viewer.close();
        self.revert_buttons.deinit();
        self.moved_blocks.deinit();
        self.hide_unchanged.deinit();
        self.zones.deinit();
        self.decorations.detach();

        self.editors.detach();
        std.mem.swap(*Editor, &self.original_editor, &self.modified_editor);
        std.mem.swap(*Editor, &self.editors.original, &self.editors.modified);
        try self.editors.attach();
        std.mem.swap(*View, &self.original_view, &self.modified_view);
        self.original_editor.setReadOnly(!self.currentOptions().original_editable);
        self.modified_editor.setReadOnly(self.currentOptions().read_only);
        std.mem.swap([]u8, &self.original_label, &self.modified_label);
        std.mem.swap([]u8, &self.original_path, &self.modified_path);
        self.view_model.swapModels();
        const diff_state = self.view_model.stateRef() orelse unreachable;
        for (diff_state.mappings) |*mapping| flipMapping(&mapping.line_range_mapping);
        for (diff_state.moved_texts) |*moved| {
            moved.lineRangeMapping = moved.lineRangeMapping.flip();
            for (@constCast(moved.changes)) |*change| flipMapping(change);
        }
        self.decorations.original_model = self.original_editor.model;
        self.decorations.modified_model = self.modified_editor.model;
        try self.zones.init(self.allocator, self.original_editor, self.original_view.viewZones(), self.modified_editor, self.modified_view.viewZones(), self.modified_view.terminal_view_host, self.modified_view.lineStyleFunction(), self.modified_view.decorationBitsFunction(), self.currentOptions().render_indicators, diff_state.mappings);
        self.zones.setRevertHandler(self, revertZoneArrow);
        try self.hide_unchanged.init(self.allocator, self.view_model, &self.zones, self.original_editor, self.original_view.viewZones(), self.modified_editor, self.modified_view.viewZones(), self.currentOptions());
        if (self.original_editor.window_queue) |window| self.attachModelPointerCapture(window);
        self.hide_unchanged.setScrollAnchors(self.original_scroll_anchor, self.modified_scroll_anchor);
        if (self.breadcrumbs_factory) |factory| try self.hide_unchanged.attachBreadcrumbs(factory);
        try self.revert_buttons.init(self.allocator, self.view_model, self.modified_editor, self.modified_view.terminal_view_host, .{ .context = self, .revert = revertMarginChange });
        try self.moved_blocks.init(self.allocator, self.view_model, &self.zones, self.original_editor, self.original_view.viewZones(), self.modified_editor, self.modified_view.viewZones(), self, onMoveWidthChanged, onCompareMove);
        self.applyZoneTheme(self.modified_view.themeColors());
        self.focused = .modified;
        try onMoveStateChanged({}, self);
        _ = self.original_view.setFocused(false);
        _ = self.modified_view.setFocused(was_focused);
        if (was_focused) self.modified_view.focusEditor();
        if (self.inlineMode()) self.original_view.detach();
        if (self.command_context) |keys| keys.update(self);
        try self.gutter_toolbar.setEditors(self.original_editor, self.modified_editor);
        self.layout(self.currentWidth(), self.currentHeight());
        if (self.current_change) |index| self.revealChange(index);
        if (accessible) try self.openAccessibleViewer();
        if (!self.view_model.isDiffUpToDate()) self.view_model.requestRecompute(0);
        self.on_did_update_diff.fire({}) catch {};
    }

    fn applyZoneTheme(self: *Self, palette: ?@import("../../../../platform/theme/common/themeService.zig").IColorTheme) void {
        self.hide_unchanged.disclosure_theme = palette;
        if (palette) |colors| {
            self.hide_unchanged.setRegionColors(
                @import("../../../common/editorTheme.zig").resolveColor(colors, "diffEditor.unchangedRegionBackground", .{ 45, 45, 48 }),
                @import("../../../common/editorTheme.zig").resolveColor(colors, "diffEditor.unchangedRegionForeground", .{ 204, 204, 204 }),
            );
            self.zones.setColors(.{
                .filler = @import("../../../common/editorTheme.zig").resolveColor(colors, "diffEditor.diagonalFill", .{ 40, 42, 44 }),
                .removed_line = @import("../../../common/editorTheme.zig").resolveColor(colors, "diffEditor.removedLineBackground", .{ 75, 24, 24 }),
                .removed_text = @import("../../../common/editorTheme.zig").resolveColor(colors, "diffEditor.removedTextBackground", .{ 92, 30, 30 }),
                .indicator = @import("../../../common/editorTheme.zig").resolveColor(colors, "editorGutter.deletedBackground", .{ 158, 93, 80 }),
                .removed_gutter = @import("../../../common/editorTheme.zig").optionalColor(colors, "diffEditorGutter.removedLineBackground"),
                .unchanged_region_background = @import("../../../common/editorTheme.zig").resolveColor(colors, "diffEditor.unchangedRegionBackground", .{ 45, 45, 48 }),
                .unchanged_region_foreground = @import("../../../common/editorTheme.zig").resolveColor(colors, "diffEditor.unchangedRegionForeground", .{ 204, 204, 204 }),
            });
        } else {
            self.hide_unchanged.setRegionColors(.{ .r = 45, .g = 45, .b = 48 }, .{ .r = 204, .g = 204, .b = 204 });
            self.zones.setColors(.{});
        }
    }

    pub fn attachNativeInputServices(self: *Self, services: NativeInputServices) void {
        if (self.native_input_services) |old| old.dispose(old.context);
        self.native_input_services = services;
    }

    pub fn setThemeColors(self: *Self, palette: ?@import("../../../../platform/theme/common/themeService.zig").IColorTheme) void {
        self.overview.setBackground(if (palette) |colors| @import("../../../common/editorTheme.zig").resolveColorOr(colors, "editorOverviewRuler.background", @import("../../../common/editorTheme.zig").resolveBackground(colors)) else null);
        if (!self.hasModel()) return;
        self.original_view.setThemeColors(palette);
        self.modified_view.setThemeColors(palette);
        self.applyZoneTheme(palette);
        self.accessible_viewer.setTheme(palette) catch {};
    }

    pub fn mount(self: *Self, container: *ui.Node, x: usize, y: usize) !void {
        if (self.input_container != container) {
            self.detachPointer();
            try container.addEventListener(self.pointerListener());
            self.input_container = container.retain();
        }
        self.original_view.dom_mouse = true;
        self.modified_view.dom_mouse = true;
        self.screen_x = x;
        self.screen_y = y;
        try self.chrome.body.mount(container);
        if (self.accessible_viewer.visible()) {
            self.chrome.clearParts();
            try self.accessible_viewer.mount(container);
            self.original_view.detach();
            self.modified_view.detach();
            return;
        }
        if (self.sideBySide()) {
            const widths = self.paneWidths();
            const offset = widths.modifiedLeft();
            try self.original_view.mountInto(container, x, y, 0);
            try self.modified_view.mountInto(container, x + offset, y, offset);
        } else {
            const widths = self.paneWidths();
            if (widths.original > 0) {
                try self.original_view.mountInto(container, x + widths.toolbar, y, widths.toolbar);
            } else self.original_view.detach();
            try self.modified_view.mountInto(container, x + widths.modifiedLeft(), y, widths.modifiedLeft());
        }
    }

    /// Prepares both editor views and the center gutter. The mounted DOM
    /// surface is painted by the owning `ui.Window`.
    pub fn paint(self: *Self, x: usize, y: usize, w: usize, h: usize) !void {
        self.screen_x = x;
        self.screen_y = y;
        if (w == 0 or h == 0) return;
        if (self.currentWidth() != w or self.currentHeight() != h) self.layout(w, h);
        if (self.accessible_viewer.visible()) {
            try self.accessible_viewer.layoutAt(x, y);
            return;
        }
        const widths = self.paneWidths();
        const palette = self.modified_view.themeColors();
        // ViewLines measures the text width during paint. Let it reserve or
        // release the horizontal scrollbar row before laying out the overview.
        if (self.sideBySide() or widths.original > 0) try self.original_view.paint();
        try self.modified_view.paint();
        // Build this frame's bounded chrome window (gutter, moved-block
        // connectors, toolbar and overview ruler) on the widget's retained
        // DOM surface, then composite only the cells those parts painted.
        var chrome_canvas = try self.chrome.begin(x, y, w, h);
        if (chrome_canvas) |*canvas| {
            if (self.sideBySide()) {
                try self.renderGutterDom(canvas, widths.original, 0, h);
                if (widths.moves > 0) {
                    const normal = if (palette) |colors| @import("../../../common/editorTheme.zig").resolveColor(colors, @import("registrations.contribution.zig").diffMoveBorder, .{ 139, 139, 139 }) else ui.Color{ .r = 139, .g = 139, .b = 139 };
                    const active = if (palette) |colors| @import("../../../common/editorTheme.zig").resolveColor(colors, @import("registrations.contribution.zig").diffMoveBorderActive, .{ 255, 165, 0 }) else ui.Color{ .r = 255, .g = 165, .b = 0 };
                    try self.moved_blocks.renderDom(canvas, widths.original + widths.gutter, 0, widths.moves, h, normal, active);
                }
            }
            if (widths.toolbar > 0) {
                const normal = if (palette) |colors| @import("../../../common/editorTheme.zig").resolveColorOr(colors, "editorGutter.itemGlyphForeground", @import("../../../common/editorTheme.zig").resolveColor(colors, "disabledForeground", .{ 110, 110, 110 })) else ui.Color{ .r = 110, .g = 110, .b = 110 };
                const active = if (palette) |colors| @import("../../../common/editorTheme.zig").resolveForeground(colors) else ui.Color{ .r = 220, .g = 220, .b = 220 };
                const pill = if (palette) |colors| @import("../../../common/editorTheme.zig").resolveColorOr(colors, "editorGutter.itemBackground", @import("../../../common/editorTheme.zig").resolveColor(colors, "list.inactiveSelectionBackground", .{ 55, 55, 61 })) else ui.Color{ .r = 55, .g = 55, .b = 61 };
                try self.gutter_toolbar.renderDom(canvas, widths.toolbarLeft(self.sideBySide()), 0, widths.toolbar, h, normal, active, pill);
            }
            if (widths.overview > 0) {
                try self.overview.prepareRender(
                    self.state().?.mappings,
                    self.original_editor,
                    self.modified_editor,
                    h,
                );
                const removed = if (palette) |colors| @import("../../../common/editorTheme.zig").resolveColor(colors, "diffEditorOverview.removedForeground", overview_feature.removed_foreground) else ui.Color{ .r = overview_feature.removed_foreground[0], .g = overview_feature.removed_foreground[1], .b = overview_feature.removed_foreground[2] };
                const inserted = if (palette) |colors| @import("../../../common/editorTheme.zig").resolveColor(colors, "diffEditorOverview.insertedForeground", overview_feature.inserted_foreground) else ui.Color{ .r = overview_feature.inserted_foreground[0], .g = overview_feature.inserted_foreground[1], .b = overview_feature.inserted_foreground[2] };
                const thumb_id = if (self.overview.drag != null)
                    "scrollbarSlider.activeBackground"
                else if (self.overview.hovered)
                    "scrollbarSlider.hoverBackground"
                else
                    "scrollbarSlider.background";
                const thumb = if (palette) |colors| @import("../../../common/editorTheme.zig").resolveColor(colors, thumb_id, .{ 60, 60, 60 }) else ui.Color{ .r = 60, .g = 60, .b = 60 };
                try self.overview.renderDom(canvas, w - widths.overview, 0, self.modified_editor, removed, inserted, thumb);
            }
            try canvas.finish();
        }
    }

    /// The pointer shape under a pane-relative cell: text from the side that
    /// owns the cell, the split-view resize cursor over the center gutter.
    pub fn pointerAt(self: *Self, x: usize, y: usize) !ui.Pointer {
        if (self.accessible_viewer.visible()) return .default;
        const widths = self.paneWidths();
        if (widths.overview > 0 and x >= self.currentWidth() - widths.overview) return .default;
        const toolbar_left = widths.toolbarLeft(self.sideBySide());
        if (x >= toolbar_left and x < toolbar_left + widths.toolbar) return self.gutter_toolbar.pointerAt(x - toolbar_left, y, self.currentHeight());
        if (self.sideBySide()) {
            if (x < widths.original) return self.original_view.pointerAt(x, y);
            if (x < widths.original + widths.gutter) return if (self.currentOptions().enable_split_view_resizing) sash_css.pointer(.vertical) else .default;
            if (x < widths.original + widths.gutter + widths.moves) return .default;
            return self.modified_view.pointerAt(x -| widths.modifiedLeft(), y);
        }
        if (x < widths.modifiedLeft()) return .default;
        const modified_x = x - widths.modifiedLeft();
        if (self.inline_margin_menu.available() and modified_x + 1 == self.modified_editor.gutterWidth() and (try self.zones.deletedAtViewportRow(y)) != null) return .pointer;
        return self.modified_view.pointerAt(modified_x, y);
    }

    /// Both the standalone diff pane and embedded Multi Diff templates use
    /// the widget's instantiation scope for clipboard and gutter actions.
    fn attachMenuServices(self: *Self, accessor: Accessor) !void {
        const clipboard = try accessor.get(@import("../../../../platform/clipboard/common/clipboardService.zig").clipboard_service_id);
        const menu = try accessor.get(@import("../../../../platform/contextview/browser/contextMenuService.zig").context_menu_service_id);
        const menus = try accessor.get(@import("../../../../platform/actions/common/menuService.zig").menu_service_id);
        const keys = try accessor.get(@import("../../../../platform/contextkey/common/contextkey.zig").context_key_service_id);
        self.attachActionServices(clipboard.*, menu.*);
        try self.attachGutterServices(menus, keys.getContext(), menu.*);
    }

    pub fn attachActionServices(self: *Self, clipboard: Clipboard, menu: ContextMenu) void {
        self.inline_margin_menu.attach(clipboard, menu);
    }

    /// Upstream IDiffEditorWidgetOptions scroll-anchor callbacks.
    pub fn setScrollAnchors(self: *Self, original: ?hide_unchanged_feature.EditorScrollAnchor, modified: ?hide_unchanged_feature.EditorScrollAnchor) void {
        self.original_scroll_anchor = original;
        self.modified_scroll_anchor = modified;
        self.hide_unchanged.setScrollAnchors(original, modified);
    }

    pub fn attachBreadcrumbs(self: *Self, factory: hide_unchanged_feature.BreadcrumbsSourceFactory) !void {
        if (self.breadcrumbs_factory != null) {
            factory.dispose();
            return;
        }
        errdefer factory.dispose();
        try self.hide_unchanged.attachBreadcrumbs(factory);
        self.breadcrumbs_factory = factory;
    }

    pub fn detachBreadcrumbs(self: *Self) void {
        self.hide_unchanged.detachBreadcrumbs();
        if (self.breadcrumbs_factory) |factory| factory.dispose();
        self.breadcrumbs_factory = null;
    }

    pub fn attachGutterServices(self: *Self, menus: *@import("../../../../platform/actions/common/menuService.zig").MenuService, parent_context: @import("../../../../platform/contextkey/common/contextkey.zig").IContext, menu: ContextMenu) !void {
        try self.gutter_toolbar.attach(.{ .menus = menus, .parent_context = parent_context, .context_menu = menu, .context = self, .changed = onGutterChange });
    }

    pub fn detachGutterServices(self: *Self) void {
        self.gutter_toolbar.deinit();
    }

    fn onGutterChange(context: *anyopaque, layout_changed: bool) void {
        const self: *Self = @ptrCast(@alignCast(context));
        if (layout_changed) self.layout(self.currentWidth(), self.currentHeight());
        self.modified_view.invalidate();
    }

    fn revertMarginChange(context: *anyopaque, change: revert_feature.RevertChange, original_version: u32, modified_version: u32) !void {
        const self: *Self = @ptrCast(@alignCast(context));
        if (self.originalModel().getVersionId() != original_version or self.modifiedModel().getVersionId() != modified_version) return;
        switch (change) {
            .hunk => |mapping| try self.revert(mapping),
            .selection => |mappings| try self.revertRangeMappings(mappings),
        }
    }

    fn revertZoneArrow(context: ?*anyopaque, mapping: *const view_model.DetailedLineRangeMapping) !void {
        const self: *Self = @ptrCast(@alignCast(context orelse return));
        try self.revert(mapping.*);
    }

    fn revertDeletedCode(context: *anyopaque, mapping: view_model.DetailedLineRangeMapping, original_version: u32, modified_version: u32) !void {
        const self: *Self = @ptrCast(@alignCast(context));
        if (self.originalModel().getVersionId() != original_version or self.modifiedModel().getVersionId() != modified_version) return;
        try self.revert(mapping);
    }

    /// Builds the one-cell diff gutter: the vertical border plus the marker
    /// glyph of every visible change, with the current change highlighted.
    fn renderGutterDom(self: *Self, canvas: *diff_chrome.Canvas, x: usize, y: usize, height: usize) !void {
        const palette = self.modified_view.themeColors();
        const normal = if (palette) |colors| @import("../../../common/editorTheme.zig").resolveColor(colors, "diffEditor.border", .{ 80, 80, 80 }) else ui.Color{ .r = 80, .g = 80, .b = 80 };
        const current_fg = if (palette) |colors| @import("../../../common/editorTheme.zig").resolveForeground(colors) else ui.Color{ .r = 220, .g = 220, .b = 220 };
        const current_bg = if (palette) |colors| @import("../../../common/editorTheme.zig").resolveColor(colors, "editor.lineHighlightBackground", .{ 60, 60, 64 }) else ui.Color{ .r = 60, .g = 60, .b = 64 };
        const mappings = self.state().?.mappings;
        const cursor_line = self.focusedEditor().modelCursorPosition().lineNumber;
        const current_mapping = gutter_feature.mappingIndexAtModelLine(mappings, self.focused == .original, cursor_line) orelse self.current_change;
        const scroll_top = self.modified_editor.scrollTop();
        _ = try canvas.part("diff-gutter", x, y, 1, height);
        for (0..height) |row| try canvas.cell(0, row, '│', normal, null, .default);
        const provider: gutter_feature.DiffEditorGutter = .{ .mappings = mappings, .original = self.original_editor, .modified = self.modified_editor };
        var items = provider.render(scroll_top, height);
        while (items.next()) |item| {
            const is_current = current_mapping == item.index;
            for (item.visible.startLineNumber..item.visible.endLineNumberExclusive) |offset| {
                const row = offset -| scroll_top;
                if (row >= height) break;
                const glyph = if (offset == item.bounds.startLineNumber) gutter_feature.markerForMapping(mappings[item.index].line_range_mapping) else '│';
                try canvas.cell(
                    0,
                    row,
                    glyph,
                    if (is_current) current_fg else normal,
                    if (is_current) current_bg else null,
                    .default,
                );
            }
        }
    }

    pub fn cursorCell(self: *Self) ?struct { row: usize, col: usize } {
        if (self.accessible_viewer.visible()) return null;
        const widths = self.paneWidths();
        if (self.sideBySide() and self.focused == .original) {
            const cell = self.original_view.cursorCell() orelse return null;
            return .{ .row = cell.row, .col = cell.col };
        }
        const cell = self.modified_view.cursorCell() orelse return null;
        return .{ .row = cell.row, .col = cell.col + widths.modifiedLeft() };
    }

    /// The browser normally traverses its two inner editors in DOM order.
    /// The terminal's editor text has no DOM focus node, so the composite
    /// crosses that native boundary explicitly.
    pub fn focusTabEdge(self: *Self, direction: ui.dom.FocusDirection) void {
        self.setFocus(if (direction == .forward and self.sideBySide()) .original else .modified);
        self.focusedView().focusTabEdge(direction);
    }

    pub fn dispatchTabFocus(self: *Self, event: *ui.KeyEvent, direction: ui.dom.FocusDirection) bool {
        if (self.accessible_viewer.visible()) return self.dispatchAccessibleKey(event);
        const view = self.focusedView();
        if (view.dispatchTabFocus(event, direction)) return true;
        if (!self.sideBySide()) return false;
        const next: Side = if (direction == .forward) .modified else .original;
        if (self.focused == next) return false;
        self.setFocus(next);
        self.focusedView().focusTabEdge(direction);
        return true;
    }

    /// Routes a key event to the focused inner editor.
    pub fn dispatchKey(self: *Self, event: *ui.KeyEvent) bool {
        if (self.accessible_viewer.visible()) return self.dispatchAccessibleKey(event);
        if (self.handleDeletedSelectionKey(event)) return true;
        if (self.native_input_services) |services| {
            const handled = services.handle_key(services.context, event) catch false;
            // A canceled keydown can have disposed this editor.
            if (!event.default_prevented) self.syncScrollAfterInput();
            return handled;
        }
        if (self.focusedView().dispatchKey(event)) return true;
        terminal_input.dispatch(self.focusedEditor(), event.*);
        if (self.sideBySide()) self.syncScrollFromPane(self.focused);
        return true;
    }

    /// A deleted-code zone has its own native selection, like the
    /// browser DOM range. Copy reads the original model, not the
    /// modified editor's unrelated cursor selection.
    pub fn handleDeletedSelectionKey(self: *Self, event: *ui.KeyEvent) bool {
        if (self.inline_margin_menu.clipboard) |clipboard| {
            if (ui.text_selection.isCopyKey(event)) {
                if (self.zones.copyDeletedSelection(clipboard) catch false) return true;
            }
        }
        if (event.key == .escape and self.zones.clearDeletedSelection()) {
            self.modified_view.invalidate();
            return true;
        }
        return false;
    }

    // Both CodeEditors are mounted in the same document. Intercept the
    // diff controls in capture and let the original event reach the editor.
    fn pointerListener(self: *Self) ui.Listener {
        return .{ .context = self, .capture = true, .mouse_down = onMouse, .mouse_move = onMouse, .mouse_up = onMouse, .click = onMouse, .dblclick = onMouse, .wheel = onMouse };
    }

    fn detachPointer(self: *Self) void {
        const container = self.input_container orelse return;
        _ = container.removeEventListener(self.pointerListener());
        container.release();
        self.input_container = null;
    }

    fn onMouse(context: ?*anyopaque, event: *ui.MouseEvent) void {
        const self: *Self = @ptrCast(@alignCast(context.?));
        if (!event.is_trusted or event.default_prevented or !self.hasModel()) return;
        const container = event.current_target orelse return;
        if (container != self.input_container) return;
        const bounds = container.boundingRect();
        var local = event.*;
        local.x = ui.cell.snap(@as(f64, @floatFromInt(event.x)) - bounds.floatX());
        local.y = ui.cell.snap(@as(f64, @floatFromInt(event.y)) - bounds.floatY());
        if (event.kind == .move) if (container.ownerDocument().defaultView()) |window| {
            window.pointer = self.pointerAt(local.x, local.y) catch .default;
        };
        if (self.hide_unchanged.dispatchDrag(event) or (self.handleMouse(&local, null, true) catch |err| {
            std.log.warn("Diff mouse input failed: {s}", .{@errorName(err)});
            return;
        })) {
            event.preventDefault();
            event.stopPropagation();
        }
    }

    // Local delivery for embedders without a mounted event path.
    pub const MouseTarget = struct {
        context: *anyopaque,
        dispatch: *const fn (*anyopaque, Side, *View, *ui.MouseEvent) anyerror!bool,
        leave: ?*const fn (*anyopaque) void = null,
    };

    pub fn leaveEditorHover(self: *Self) void {
        if (self.native_input_services) |services| if (services.mouse_target.leave) |leave| leave(services.mouse_target.context);
    }

    pub fn dispatchMouse(self: *Self, event: *ui.MouseEvent) !bool {
        if (self.hide_unchanged.dispatchDrag(event)) return true;
        defer if (event.kind == .down) self.hide_unchanged.captureDragStart(event.y);
        return self.handleMouse(event, if (self.native_input_services) |services| services.mouse_target else null, false);
    }

    fn handleMouse(self: *Self, event: *ui.MouseEvent, target: ?MouseTarget, mounted: bool) !bool {
        var dispatched = false;
        defer if (!dispatched and event.kind == .move) if (target) |handler| if (handler.leave) |leave| leave(handler.context);
        if (self.accessible_viewer.visible()) {
            if (event.kind == .down and event.button == .left) {
                if (event.y == 0 and event.x >= self.currentWidth() -| 3 and self.currentWidth() >= 3 and self.accessible_viewer.can_close) {
                    self.closeAccessibleViewer(false);
                } else {
                    try self.accessible_viewer.selectAtRow(event.y);
                    self.syncAccessibleSelection();
                }
                return true;
            }
            if (event.kind == .wheel) {
                try self.accessible_viewer.scrollBy(event.delta_y);
                return true;
            }
            return false;
        }
        const widths = self.paneWidths();
        if (self.overview.drag != null or (widths.overview > 0 and event.x >= self.currentWidth() - widths.overview and self.sash.drag == null)) {
            if (self.overview.dispatchMouse(self.modified_editor, event)) {
                if (self.sideBySide()) self.syncScrollFromPane(.modified);
                return true;
            }
            return false;
        }
        if (event.kind == .move) self.overview.hovered = false;
        const toolbar_left = widths.toolbarLeft(self.sideBySide());
        const over_toolbar = widths.toolbar > 0 and event.x >= toolbar_left and event.x < toolbar_left + widths.toolbar;
        _ = self.gutter_toolbar.setHovered(over_toolbar);
        if (over_toolbar and self.sash.drag == null) {
            if (event.kind == .wheel) {
                _ = self.modified_editor.setScrollTop(@intCast(@max(0, @as(i64, @intCast(self.modified_editor.scrollTop())) + event.delta_y)));
                return true;
            }
            if (event.kind == .down) self.setFocus(.modified);
            return self.gutter_toolbar.dispatch(event, event.x - toolbar_left, self.currentHeight(), .{ .x = self.screen_x + event.x, .y = self.screen_y + event.y });
        }
        if (event.kind == .up) self.gutter_toolbar.pressed = null;
        if (self.sideBySide() or self.sash.drag != null) {
            switch (self.sash.dispatchMouse(&self.sash_layout, event, widths.original, self.currentWidth() -| widths.overview -| widths.gutter -| widths.moves -| widths.toolbar, self.sideBySide() and self.currentOptions().enable_split_view_resizing, @import("../../../../base/common/timeCompat.zig").milliTimestamp(self.modified_editor.clockIo()))) {
                .changed => {
                    self.layout(self.currentWidth(), self.currentHeight());
                    return true;
                },
                .handled => return true,
                .none => {},
            }
        }

        if (self.sideBySide()) {
            if (event.x >= widths.original + widths.gutter and event.x < widths.original + widths.gutter + widths.moves) {
                if (event.kind == .wheel) {
                    _ = self.modified_editor.setScrollTop(@intCast(@max(0, @as(i64, @intCast(self.modified_editor.scrollTop())) + event.delta_y)));
                    self.syncScrollFromPane(.modified);
                    return true;
                }
                return false;
            }
            const side: Side = if (event.x < widths.original) .original else .modified;
            if (event.kind == .down) self.setFocus(side);
            const view = if (side == .original) self.original_view else self.modified_view;
            var adjusted = event.*;
            if (side == .modified) adjusted.x -|= widths.modifiedLeft();
            if (adjusted.kind == .up and adjusted.x < view.editor.gutterGlyphWidth()) {
                if (try self.dispatchFoldGlyph(side == .original, view, &adjusted)) return true;
            }
            if (mounted) return false;
            dispatched = true;
            const handled = if (target) |handler| try handler.dispatch(handler.context, side, view, &adjusted) else try view.dispatchMouse(&adjusted);
            self.syncScrollFromPane(side);
            return handled;
        }
        // The original editor remains mounted as a line-number margin. Its
        // content is clipped; wheel events use the modified viewport.
        if (event.x < widths.modifiedLeft() and event.kind != .wheel and !self.zones.draggingDeletedSelection()) {
            const changed = self.zones.updateDeletedHover(null);
            if (changed) self.modified_view.invalidate();
            return mounted or changed;
        }
        if (mounted and event.kind == .wheel and event.x < widths.modifiedLeft()) {
            _ = self.modified_editor.setScrollTop(@intCast(@max(0, @as(i64, @intCast(self.modified_editor.scrollTop())) + event.delta_y)));
            return true;
        }
        var adjusted = event.*;
        adjusted.x -|= widths.modifiedLeft();
        var hover_changed = false;
        if (self.inline_margin_menu.available() and (event.kind == .move or event.kind == .down or event.kind == .up or event.kind == .click)) {
            const mouse_target = try self.modified_view.mouseTargetAt(adjusted.x, event.y);
            const deleted = if (mouse_target.type == .content_view_zone or mouse_target.type == .gutter_view_zone) try self.zones.deletedAtViewportRow(event.y) else null;
            hover_changed = self.zones.updateDeletedHover(deleted);
            if (hover_changed) self.modified_view.invalidate();
            const gutter = self.modified_editor.gutterWidth();
            if (self.zones.draggingDeletedSelection() and (event.kind == .move or event.kind == .up or event.kind == .click)) {
                if (deleted) |hit| if (try self.zones.extendDeletedSelection(hit, adjusted.x -| gutter)) self.modified_view.invalidate();
                if (event.kind == .up or event.kind == .click) self.zones.finishDeletedSelection();
                return true;
            }
            if (event.kind == .down and event.button == .left) {
                if (deleted) |hit| {
                    if (mouse_target.type == .content_view_zone) {
                        self.setFocus(.modified);
                        try self.zones.beginDeletedSelection(hit, adjusted.x -| gutter);
                        self.zones.captureDeletedSelectionStart(hit, adjusted.x, event.y);
                        self.modified_view.invalidate();
                        return true;
                    }
                }
                if (self.zones.clearDeletedSelection()) self.modified_view.invalidate();
            }
            if (deleted) |hit| {
                if (event.kind == .down and event.button == .left and adjusted.x + 1 == gutter) {
                    self.setFocus(.modified);
                    return self.inline_margin_menu.show(self.originalModel(), self.modifiedModel(), hit.mapping, hit.line, !self.modified_editor.isReadOnly(), self.canRevert(), .{ .context = self, .run = revertDeletedCode }, .{ .x = self.screen_x + event.x, .y = self.screen_y + event.y, .opening_press = true });
                }
            }
        }
        if (event.kind == .down) self.setFocus(.modified);
        if (event.kind == .up and adjusted.x < self.modified_editor.gutterGlyphWidth()) {
            if (try self.dispatchFoldGlyph(false, self.modified_view, &adjusted)) return true;
        }
        if (mounted) return false;
        dispatched = true;
        const handled = if (target) |handler| try handler.dispatch(handler.context, .modified, self.modified_view, &adjusted) else try self.modified_view.dispatchMouse(&adjusted);
        return handled or hover_changed;
    }

    fn dispatchFoldGlyph(self: *Self, original: bool, view: *View, event: *ui.MouseEvent) !bool {
        const mouse = try view.mouseTargetAt(event.x, event.y);
        if (mouse.type != .gutter_glyph_margin or event.x >= 3) return false;
        _ = mouse.position orelse return false;
        const view_line = view.editor.viewLineAtViewportRow(event.y) orelse return false;
        const slot = view.terminal_view_host.glyphMargin().renderedLine(view_line).lanes[event.x] orelse return false;
        if (slot.glyph.interactive or std.mem.indexOf(u8, slot.glyph.class_name, "fold-unchanged") == null) return false;
        return self.hide_unchanged.dispatchFoldGlyph(original, event, mouse);
    }

    fn onMoveWidthChanged(context: *anyopaque) void {
        const self: *Self = @ptrCast(@alignCast(context));
        if (self.laying_out) {
            self.layout_pending = true;
        } else {
            self.layout(self.currentWidth(), self.currentHeight());
        }
    }

    fn onCompareMove(context: *anyopaque, original: bool, index: usize) void {
        const self: *Self = @ptrCast(@alignCast(context));
        self.setFocus(if (original) .original else .modified);
        self.view_model.setMovedTextToCompare(if (self.view_model.movedTextToCompare() == index) null else index);
    }

    fn onActiveMoveChanged(self: *Self, _: ?usize, _: ?usize, _: []const void) anyerror!void {
        try onMoveStateChanged({}, self);
    }

    fn onCompareChanged(self: *Self, _: ?usize, _: ?usize, _: []const void) anyerror!void {
        if (self.command_context) |keys| keys.comparing.set(.{ .boolean = self.view_model.movedTextToCompare() != null });
        try onMoveStateChanged({}, self);
    }

    fn onMoveStateChanged(_: void, self: *Self) anyerror!void {
        const enabled = self.showMoves();
        const compare = if (enabled) self.view_model.movedTextToCompare() else null;
        self.zones.setCompareMove(if (compare) |index| &self.state().?.moved_texts[index] else null, self.focused == .original);
        try self.decorations.updateWithMoveState(self.state().?, enabled, self.view_model.activeMovedText(), compare);
        try self.revert_buttons.update();
        self.original_view.invalidate();
        self.modified_view.invalidate();
    }

    pub fn exitCompareMove(self: *Self) !void {
        self.view_model.setMovedTextToCompare(null);
    }

    pub fn mapToOtherSide(self: *Self) Range {
        const selection = self.focusedEditor().modelSelection();
        const flip = self.focused == .modified;
        const mappings = self.state().?.mappings;
        const utils = @import("./utils.zig");
        const first = utils.translatePosition(selection.getStartPosition(), mappings, flip);
        const last = utils.translatePosition(selection.getEndPosition(), mappings, flip);
        return Range.plusRange(&first, &last);
    }

    pub fn switchSide(self: *Self) !void {
        if (!self.hasModel()) return;
        const selection = if (self.state() != null) self.mapToOtherSide() else null;
        const target_side: Side = if (self.focused == .modified) .original else .modified;
        const editor = if (target_side == .original) self.original_editor else self.modified_editor;
        self.setFocus(target_side);
        if (selection) |range| try editor.setSelection(editor.model.validateRange(range));
    }

    fn canRevert(self: *Self) bool {
        return self.view_model.isDiffUpToDate() and !self.modified_editor.isReadOnly();
    }

    /// DiffEditorWidget.revert: the whole hunk is one undoable edit.
    pub fn revert(self: *Self, mapping: view_model.DetailedLineRangeMapping) !void {
        if (!self.canRevert()) return;
        try self.revertRangeMappings(&.{.{
            .originalRange = mapping.original.toExclusiveRange(),
            .modifiedRange = mapping.modified.toExclusiveRange(),
        }});
    }

    /// DiffEditorWidget.revertRangeMappings: collect the original text
    /// before applying edits, as the model event can replace the diff.
    pub fn revertRangeMappings(self: *Self, mappings: []const view_model.RangeMapping) !void {
        if (!self.canRevert() or mappings.len == 0) return;
        var edits: std.ArrayList(TextEdit) = .empty;
        defer edits.deinit(self.allocator);
        var texts: std.ArrayList(String) = .empty;
        defer {
            for (texts.items) |text| text.deinit();
            texts.deinit(self.allocator);
        }
        try edits.ensureTotalCapacity(self.allocator, mappings.len);
        try texts.ensureTotalCapacity(self.allocator, mappings.len);
        for (mappings) |mapping| {
            const text = try self.originalModel().getValueInRange(mapping.originalRange, null);
            texts.appendAssumeCapacity(text);
            edits.appendAssumeCapacity(.{
                .range = self.modifiedModel().validateRange(mapping.modifiedRange),
                .text = text.items,
            });
        }
        self.modified_editor.beginUndoGroup();
        defer self.modified_editor.endUndoGroup();
        try self.modified_editor.applyTextEdits(edits.items, &.{});
    }

    pub fn revertFocusedRangeMappings(self: *Self) !void {
        if (!self.hasModel() or !self.canRevert() or !self.modified_view.isFocused()) return;
        const state_value = self.state() orelse return;
        const selection = self.modified_editor.modelSelection();
        const selected_range = LineRange.init(selection.startLineNumber, selection.endLineNumber);
        var mappings: std.ArrayList(view_model.RangeMapping) = .empty;
        defer mappings.deinit(self.allocator);
        for (state_value.mappings) |mapping| {
            const change = mapping.line_range_mapping;
            if (change.modified.intersect(selected_range) == null) continue;
            try mappings.append(self.allocator, .{
                .originalRange = change.original.toExclusiveRange(),
                .modifiedRange = change.modified.toExclusiveRange(),
            });
        }
        try self.revertRangeMappings(mappings.items);
    }

    pub fn collapseAllUnchangedRegions(self: *Self) !void {
        for (self.view_model.unchangedRegions()) |*region| region.collapseAll();
        try self.view_model.notifyUnchangedRegions();
    }

    pub fn showAllUnchangedRegions(self: *Self) !void {
        for (self.view_model.unchangedRegions()) |*region| region.showAll();
        try self.view_model.notifyUnchangedRegions();
    }

    fn updateAccessibleGroups(self: *Self) !void {
        if (!self.accessible_viewer.visible()) return;
        try self.accessible_viewer.updateGroups(self.state().?.mappings);
        self.syncAccessibleSelection();
    }

    fn updateAccessibleViewerVisibility(self: *Self) !void {
        const forced = self.currentOptions().only_show_accessible_diff_viewer;
        try self.accessible_viewer.setCanClose(!forced);
        if (forced or self.accessible_viewer_should_be_visible) {
            if (!self.accessible_viewer.visible()) try self.openAccessibleViewer();
        } else if (self.accessible_viewer.visible()) {
            self.closeAccessibleViewer(false);
        }
    }

    fn openAccessibleViewer(self: *Self) !void {
        const state_value = self.state() orelse return;
        const paint_args: @import("./components/diffEditorViewZones/renderLines.zig").PaintOptions = .{
            .colors = .{ .line_background = .{ .r = 30, .g = 30, .b = 30 }, .text_background = .{ .r = 30, .g = 30, .b = 30 } },
            .style_fn = self.modified_view.lineStyleFunction(),
            .decoration_bits_fn = self.modified_view.decorationBitsFunction(),
        };
        try self.accessible_viewer.show(state_value.mappings, self.original_editor, self.modified_editor, self.currentWidth(), self.currentHeight(), !self.currentOptions().only_show_accessible_diff_viewer, paint_args, self.modified_view.themeColors());
        if (self.chrome.body.element) |node| if (node.parent) |parent| try self.mount(parent, self.screen_x, self.screen_y);
        self.original_view.detach();
        self.modified_view.detach();
        self.updateContextState(self.isSimpleDiff());
    }

    pub fn accessibleDiffViewerNext(self: *Self) !void {
        const was_visible = self.accessible_viewer.visible();
        self.accessible_viewer_should_be_visible = true;
        try self.updateAccessibleViewerVisibility();
        if (was_visible) try self.accessible_viewer.nextGroup();
        self.syncAccessibleSelection();
    }

    pub fn accessibleDiffViewerPrev(self: *Self) !void {
        self.accessible_viewer_should_be_visible = true;
        try self.updateAccessibleViewerVisibility();
        try self.accessible_viewer.previousGroup();
        self.syncAccessibleSelection();
    }

    fn syncAccessibleSelection(self: *Self) void {
        const item = self.accessible_viewer.selectedLine() orelse return;
        if (item.type == .header) return;
        const line = item.modified_line_number orelse self.state().?.mappings[item.diff_index.?].line_range_mapping.modified.startLineNumber;
        const position = self.modified_editor.model.validatePosition(.{ .lineNumber = line, .column = 1 });
        self.modified_editor.setPosition(position) catch {};
    }

    fn closeAccessibleViewer(self: *Self, reveal: bool) void {
        if (!self.accessible_viewer.can_close) return;
        self.accessible_viewer_should_be_visible = false;
        const selected = self.accessible_viewer.selectedLine();
        self.accessible_viewer.close();
        self.setFocus(.modified);
        if (reveal) if (selected) |item| {
            if (item.type != .header) {
                const deleted = item.type == .deleted;
                const editor = if (deleted) self.original_editor else self.modified_editor;
                const line = if (deleted) item.original_line_number.? else item.modified_line_number.?;
                _ = editor.revealRange(Range.init(line, 1, line, 1), .Simple);
                editor.setPosition(.{ .lineNumber = line, .column = 1 }) catch {};
                if (deleted) self.setFocus(.original);
            }
        };
        self.focusedView().focusEditor();
        self.original_view.invalidate();
        self.modified_view.invalidate();
        self.updateContextState(self.isSimpleDiff());
    }

    fn dispatchAccessibleKey(self: *Self, event: *ui.KeyEvent) bool {
        const mods = event.mods;
        const plain = mods.eql(.{});
        const arrow_modifiers = plain or mods.eql(.{ .ctrl = true }) or mods.eql(.{ .alt = true });
        switch (event.key) {
            .up, .down => if (!arrow_modifiers) return false,
            .escape => if (!arrow_modifiers and !mods.eql(.{ .shift = true })) return false,
            else => if (!plain) return false,
        }
        switch (event.key) {
            .up, .down => self.accessible_viewer.moveLine(event.key == .down) catch {},
            .escape => self.closeAccessibleViewer(false),
            .enter => self.closeAccessibleViewer(true),
            .char => |c| if (c == ' ') self.closeAccessibleViewer(true) else return false,
            .text => |text| if (std.mem.eql(u8, text, " ")) self.closeAccessibleViewer(true) else return false,
            else => return false,
        }
        if (self.accessible_viewer.visible()) self.syncAccessibleSelection();
        event.preventDefault();
        return true;
    }

    fn syncScrollFromPane(self: *Self, side: Side) void {
        const source = if (side == .original) self.original_editor else self.modified_editor;
        const other = if (side == .original) self.modified_editor else self.original_editor;
        const top = source.scrollTop();
        if (other.scrollTop() != top) _ = other.setScrollTop(top);
    }

    pub fn originalModel(self: *Self) *@import("../../../common/model/textModel.zig").TextModel {
        return self.original_editor.model;
    }

    pub fn modifiedModel(self: *Self) *@import("../../../common/model/textModel.zig").TextModel {
        return self.modified_editor.model;
    }
};

fn flipMapping(mapping: *view_model.DetailedLineRangeMapping) void {
    std.mem.swap(LineRange, &mapping.original, &mapping.modified);
    if (mapping.inner_changes) |inner| {
        for (@constCast(inner)) |*change| {
            std.mem.swap(Range, &change.originalRange, &change.modifiedRange);
        }
    }
}
