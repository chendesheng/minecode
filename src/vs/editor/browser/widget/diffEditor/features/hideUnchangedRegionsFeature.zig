// Port of src/vs/editor/browser/widget/diffEditor/features/hideUnchangedRegionsFeature.ts.
// The terminal displays the disclosure controls in a single cell row, attached
// to the same model-anchored view zones as the upstream overlay widgets.
// Native view-zone input delivers mouse-down with a click count. The unfold
// icon is a "Show all" button and the count label requires a double click.
const std = @import("std");
const icon_presentation = @import("../../../../../platform/theme/common/iconPresentation.zig");
const window_dispatch = @import("../../../../../base/common/windowDispatch.zig");
const ui = @import("ui");
const css = @import("../style_css.zig");
const vm = @import("../diffEditorViewModel.zig");
const runOnChangeModule = @import("../../../../../base/common/observableInternal/utils/runOnChange.zig");
const Options = @import("../diffEditorOptions.zig").Options;
const Alignment = @import("../components/diffEditorViewZones/diffEditorViewZones.zig").DiffEditorViewZones;
const Editor = @import("../../codeEditor/codeEditorWidgetTerminal.zig").Editor;
const ViewZones = @import("../../../viewParts/viewZones/viewZones.zig").ViewZones;
const browser = @import("../../../editorBrowser.zig");
const model_mod = @import("../../../../common/model.zig");
const LineRange = @import("../../../../common/core/ranges/lineRange.zig").LineRange;
const TextModel = @import("../../../../common/model/textModel.zig").TextModel;
const languages = @import("../../../../common/languages.zig");
const Range = @import("../../../../common/core/range.zig").Range;
const ICursorPositionChangedEvent = @import("../../../../common/cursorEvents.zig").ICursorPositionChangedEvent;
const SignalSubscription = @import("../../../../../base/common/event.zig").SignalSubscription;

pub const BreadcrumbItem = struct {
    name: []const u8,
    kind: u32,
    start_line_number: usize,
};

pub const BreadcrumbsListener = struct {
    context: *anyopaque,
    changed: *const fn (*anyopaque) void,
};

/// The contribution returns owned lists whose labels borrow the current outline.
pub const IDiffEditorBreadcrumbsSource = struct {
    context: *anyopaque,
    get_breadcrumb_items: *const fn (*anyopaque, std.mem.Allocator, LineRange) anyerror![]BreadcrumbItem,
    get_at: *const fn (*anyopaque, std.mem.Allocator, usize) anyerror![]BreadcrumbItem,
    dispose_fn: *const fn (*anyopaque) void,

    pub fn dispose(self: IDiffEditorBreadcrumbsSource) void {
        self.dispose_fn(self.context);
    }
};

/// The upstream contribution supplies a factory through instantiation; the
/// terminal composition passes that same factory explicitly to the widget.
pub const BreadcrumbsSourceFactory = struct {
    context: *anyopaque,
    create_source: *const fn (*anyopaque, *TextModel, BreadcrumbsListener) anyerror!IDiffEditorBreadcrumbsSource,
    dispose_fn: *const fn (*anyopaque) void,

    pub fn dispose(self: BreadcrumbsSourceFactory) void {
        self.dispose_fn(self.context);
    }
};

/// Optional outer-scroll owner supplied by a virtualized diff item.
pub const ScrollAnchorUpdate = struct {
    context: *anyopaque,
    run: *const fn (*anyopaque) anyerror!void,
};
pub const EditorScrollAnchor = struct {
    context: *anyopaque,
    run: *const fn (*anyopaque, usize, ScrollAnchorUpdate) anyerror!void,
};
pub const HideUnchangedRegionsFeature = struct {
    allocator: std.mem.Allocator,
    model: *vm.DiffEditorViewModel,
    alignment: *Alignment,
    original: Pane,
    modified: Pane,
    options: Options,
    subscription: ?*runOnChangeModule.RunOnChange(void, vm.UnchangedRegionsChange) = null,
    initialized: bool = true,
    updating: bool = false,
    drag: ?Drag = null,
    capture_window: ?*window_dispatch.Queue = null,
    breadcrumbs_source: ?IDiffEditorBreadcrumbsSource = null,
    side_by_side: bool = true,
    original_scroll_anchor: ?EditorScrollAnchor = null,
    modified_scroll_anchor: ?EditorScrollAnchor = null,
    unchanged_region_background: ui.Color = .{ .r = 45, .g = 45, .b = 48 },
    unchanged_region_foreground: ui.Color = .{ .r = 204, .g = 204, .b = 204 },
    disclosure_theme: ?@import("../../../../../platform/theme/common/themeService.zig").IColorTheme = null,

    unchanged_decoration: model_mod.ModelDecorationOptions = blk: {
        var options = model_mod.ModelDecorationOptions.init("unchanged lines", .AlwaysGrowsWhenTypingAtEdges);
        options.className = "diff-unchanged-lines";
        options.isWholeLine = true;
        break :blk options;
    },
    fold_decoration: model_mod.ModelDecorationOptions = blk: {
        var options = model_mod.ModelDecorationOptions.init("Fold Unchanged", .AlwaysGrowsWhenTypingAtEdges);
        options.glyphMarginClassName = "fold-unchanged codicon codicon-fold";
        options.glyphMarginHoverMessage = &.{"Fold Unchanged Region"};
        options.zIndex = 10001;
        break :blk options;
    },

    pub fn setRegionColors(self: *HideUnchangedRegionsFeature, background: ui.Color, foreground: ui.Color) void {
        self.unchanged_region_background = background;
        self.unchanged_region_foreground = foreground;
    }

    const Drag = struct {
        binding: *Binding,
        top: bool,
        start_y: ?usize = null,
        initial_count: usize,
        moved: bool = false,
    };

    const Pane = struct {
        owner: *HideUnchangedRegionsFeature,
        original: bool,
        editor: *Editor,
        zones: *ViewZones,
        cursor_listener: ?SignalSubscription = null,
        bindings: []Binding = &.{},
        decoration_ids: []u64 = &.{},
    };
    const Binding = struct {
        pane: *Pane,
        index: usize,
        id: ?[]const u8 = null,

        fn region(self: *Binding) *vm.UnchangedRegion {
            return &self.pane.owner.model.unchangedRegions()[self.index];
        }

        fn build(context: ?*anyopaque, doc: *ui.Document, info: browser.IViewZone.RenderInfo) anyerror!*ui.Node {
            const self: *Binding = @ptrCast(@alignCast(context.?));
            const node = try doc.createElement(.div);
            try node.addEventListener(.{ .context = self, .mouse_down = onCompactMouse, .key_down = onCompactKey });
            try update(context, node, info);
            return node;
        }

        fn appendLabel(node: *ui.Node, label: []const u8) !*ui.Node {
            const child = try node.ownerDocument().createElement(.span);
            try child.setTextContent(label);
            _ = try node.appendChild(child);
            return child;
        }

        fn appendControl(self: *Binding, node: *ui.Node, top: bool) !void {
            const button = try appendLabel(node, if (top) "↑" else "↓");
            try button.addClass(if (top) css.Class.top else css.Class.bottom);
            try button.setAttribute("aria-label", if (top) "Click or drag to show more above" else "Click or drag to show more below");
            try button.addEventListener(.{ .context = self, .mouse_down = if (top) onTop else onBottom });
        }

        fn update(context: ?*anyopaque, node: *ui.Node, _: browser.IViewZone.RenderInfo) anyerror!void {
            const self: *Binding = @ptrCast(@alignCast(context.?));
            const r = self.region();
            const count = r.getHiddenModifiedRange().length();
            const options = self.pane.owner.options;
            const hidden_original = self.pane.original and !self.pane.owner.side_by_side;
            const compact = options.variant == .compact;
            const compact_mode = !compact and options.compact_mode;
            var buffer: [128]u8 = undefined;
            const disclosure = icon_presentation.disclosureIcon(count == 0);
            const glyph = if (self.pane.owner.disclosure_theme) |theme| theme.icon(disclosure) else disclosure.fallback;
            const label = if (compact)
                if (count == 0)
                    try std.fmt.bufPrint(&buffer, "{s} Collapse {d} unchanged lines", .{ glyph, r.line_count })
                else
                    try std.fmt.bufPrint(&buffer, "{s} Show {d} unchanged lines", .{ glyph, count })
            else
                try std.fmt.bufPrint(&buffer, "{d} hidden lines", .{count});
            try node.addClass(css.Class.diff_hidden_lines);
            if (compact_mode) try node.addClass(css.Class.diff_hidden_lines_compact) else node.removeClass(css.Class.diff_hidden_lines_compact);
            node.setFocusable(compact and !hidden_original);
            try node.setTabIndex(if (node.isFocusableFlag()) 0 else -1);
            try node.setAttribute("class", if (compact) "disclosure-toggle" else "diff-hidden-lines");
            var index_buffer: [32]u8 = undefined;
            const region_index = try std.fmt.bufPrint(&index_buffer, "{d}", .{self.index});
            try node.setAttribute("data-region-index", region_index);
            if (node.isFocusableFlag()) try node.setAttribute("role", "button") else node.removeAttribute("role");
            node.clearChildren();
            if (hidden_original) {
                node.removeAttribute("aria-label");
                node.removeAttribute("aria-expanded");
                return;
            }
            if (!compact_mode) try self.appendControl(node, true);
            const center = try appendLabel(node, label);
            try center.addClass(css.Class.center);
            try center.setStyle(.{
                .background = self.pane.owner.unchanged_region_background,
                .color = self.pane.owner.unchanged_region_foreground,
            });
            if (!compact and !compact_mode) {
                try center.setAttribute("title", "Double click to unfold");
                try center.addEventListener(.{ .context = self, .mouse_down = onCountMouse, .dblclick = onMouse });
                const button = try appendLabel(node, "Show all");
                try button.addClass(css.Class.default_control);
                try button.setAttribute("class", "default-control");
                try button.setAttribute("role", "button");
                try button.setAttribute("aria-label", "Show Unchanged Region");
                try button.setAttribute("data-region-index", region_index);
                button.setFocusable(true);
                try button.setTabIndex(0);
                try button.addEventListener(.{ .context = self, .mouse_down = onMouse, .key_down = onKey });
            }
            if (!compact_mode and count != 0) try self.appendBreadcrumbs(node, compact, r.getHiddenModifiedRange());
            if (!compact_mode) try self.appendControl(node, false);
            if (compact) {
                var action: [64]u8 = undefined;
                try node.setAttribute("aria-label", if (count == 0) "Collapse unchanged lines" else try std.fmt.bufPrint(&action, "Show {d} hidden lines", .{count}));
                try node.setAttribute("aria-expanded", if (count == 0) "true" else "false");
            } else {
                node.removeAttribute("aria-expanded");
                try node.setAttribute("aria-label", label);
            }
        }

        fn appendBreadcrumbs(self: *Binding, node: *ui.Node, compact: bool, range: LineRange) !void {
            const source = self.pane.owner.breadcrumbs_source orelse return;
            const allocator = self.pane.owner.allocator;
            const items = try source.get_breadcrumb_items(source.context, allocator, range);
            defer allocator.free(items);
            if (items.len == 0) return;
            _ = try appendLabel(node, if (compact) "·" else "|");
            for (items, 0..) |item, i| {
                const button = try appendLabel(node, "");
                try button.addClass(css.Class.breadcrumb_item);
                const title = try std.fmt.allocPrint(allocator, "{s} {s}{s}", .{ languages.SymbolKinds.terminalGlyph(item.kind), item.name, if (i + 1 < items.len) " ›" else "" });
                defer allocator.free(title);
                try button.setTextContent(title);
                var buffer: [32]u8 = undefined;
                try button.setAttribute("data-breadcrumb-line", try std.fmt.bufPrint(&buffer, "{d}", .{item.start_line_number}));
                const aria_label = try std.fmt.allocPrint(allocator, "Go to {s}", .{item.name});
                defer allocator.free(aria_label);
                try button.setAttribute("aria-label", aria_label);
                try button.addEventListener(.{ .context = self, .mouse_down = onBreadcrumbMouse, .key_down = onBreadcrumbKey });
                if (compact) {
                    button.setFocusable(true);
                    try button.setTabIndex(0);
                    try button.setAttribute("role", "button");
                }
            }
        }

        fn revealBreadcrumb(self: *Binding, target: *ui.Node) void {
            const line = std.fmt.parseInt(usize, target.getAttribute("data-breadcrumb-line") orelse return, 10) catch return;
            const model = self.pane.owner.model;
            if (model.ensureLineVisibleWithPreference(false, line, .from_bottom)) model.notifyUnchangedRegions() catch |err| self.pane.editor.setMessage("unchanged regions: {s}", .{@errorName(err)});
        }

        fn onBreadcrumbMouse(context: ?*anyopaque, event: *ui.MouseEvent) void {
            if (event.button != .left) return;
            const self: *Binding = @ptrCast(@alignCast(context.?));
            const target = event.current_target orelse return;
            event.preventDefault();
            event.stopPropagation();
            self.revealBreadcrumb(target);
        }

        fn onBreadcrumbKey(context: ?*anyopaque, event: *ui.KeyEvent) void {
            switch (event.key) {
                .enter => {},
                .char => |c| if (c != ' ') return,
                .text => |text| if (!std.mem.eql(u8, text, " ")) return,
                else => return,
            }
            const self: *Binding = @ptrCast(@alignCast(context.?));
            const target = event.current_target orelse return;
            event.preventDefault();
            event.stopPropagation();
            self.revealBreadcrumb(target);
        }

        fn toggle(self: *Binding) void {
            const r = self.region();
            if (self.pane.owner.options.variant == .compact and r.getHiddenModifiedRange().isEmpty()) r.collapseAll() else r.showAll();
            self.pane.owner.model.notifyUnchangedRegions() catch |err| self.pane.editor.setMessage("unchanged regions: {s}", .{@errorName(err)});
        }

        fn beginDrag(self: *Binding, event: *ui.MouseEvent, top: bool) void {
            if (event.button != .left) return;
            event.preventDefault();
            event.stopPropagation();
            self.pane.owner.cancelDrag(true);
            const r = self.region();
            r.is_dragged = if (top) .top else .bottom;
            self.pane.owner.drag = .{ .binding = self, .top = top, .initial_count = if (top) r.visible_line_count_top else r.visible_line_count_bottom };
            if (event.is_trusted) self.pane.owner.captureDragStart(event.y);
        }

        fn onTop(context: ?*anyopaque, event: *ui.MouseEvent) void {
            const self: *Binding = @ptrCast(@alignCast(context.?));
            self.beginDrag(event, true);
        }

        fn onBottom(context: ?*anyopaque, event: *ui.MouseEvent) void {
            const self: *Binding = @ptrCast(@alignCast(context.?));
            self.beginDrag(event, false);
        }

        fn onCountMouse(context: ?*anyopaque, event: *ui.MouseEvent) void {
            if (event.detail >= 2 and event.detail % 2 == 0) onMouse(context, event);
        }

        fn onCompactMouse(context: ?*anyopaque, event: *ui.MouseEvent) void {
            const self: *Binding = @ptrCast(@alignCast(context.?));
            if (self.pane.owner.options.variant == .compact) onMouse(context, event);
        }

        fn onCompactKey(context: ?*anyopaque, event: *ui.KeyEvent) void {
            const self: *Binding = @ptrCast(@alignCast(context.?));
            if (self.pane.owner.options.variant == .compact) onKey(context, event);
        }

        fn onMouse(context: ?*anyopaque, event: *ui.MouseEvent) void {
            if (event.button != .left) return;
            const self: *Binding = @ptrCast(@alignCast(context.?));
            if (event.current_target) |target| _ = target.focus();
            event.preventDefault();
            event.stopPropagation();
            self.toggle();
        }

        fn onKey(context: ?*anyopaque, event: *ui.KeyEvent) void {
            switch (event.key) {
                .enter => {},
                .char => |c| if (c != ' ') return,
                .text => |s| if (!std.mem.eql(u8, s, " ")) return,
                else => return,
            }
            event.preventDefault();
            event.stopPropagation();
            const self: *Binding = @ptrCast(@alignCast(context.?));
            self.toggle();
        }
    };

    /// The first down is routed through the pane DOM; subsequent drag
    /// motion/release is captured by the diff widget even outside that pane.
    pub fn attachWindow(self: *HideUnchangedRegionsFeature, window: *window_dispatch.Queue) void {
        if (self.capture_window == window) return;
        self.cancelDrag(true);
        self.capture_window = window;
    }

    pub fn captureDragStart(self: *HideUnchangedRegionsFeature, y: usize) void {
        if (self.drag) |*drag| if (drag.start_y == null) {
            if (self.capture_window) |window| if (window.inputContext().pointer) |input| {
                if (input.kind == .down) {
                    drag.start_y = input.y;
                    window.capturePointer(.{ .context = self, .dispatch = capturedPointer, .cancel = cancelCapturedPointer });
                    return;
                }
            };
            // Isolated widget tests/embedders can still use local coordinates
            // for the same gesture when not routed by a native window.
            drag.start_y = y;
        };
    }

    fn capturedPointer(context: *anyopaque, input: window_dispatch.PointerInput) bool {
        const self: *HideUnchangedRegionsFeature = @ptrCast(@alignCast(context));
        var event: ui.MouseEvent = .{ .kind = switch (input.kind) {
            .move => .move,
            .up => .up,
            .click => .click,
            else => return false,
        }, .button = .left, .x = input.x, .y = input.y };
        return self.dispatchDrag(&event);
    }

    fn cancelCapturedPointer(context: *anyopaque) void {
        const self: *HideUnchangedRegionsFeature = @ptrCast(@alignCast(context));
        const active = self.drag != null;
        self.cancelDrag(true);
        if (active) self.model.notifyUnchangedRegions() catch {};
    }

    fn cancelDrag(self: *HideUnchangedRegionsFeature, current_region: bool) void {
        if (self.capture_window) |window| window.releasePointer(self);
        if (current_region) if (self.drag) |drag| {
            drag.binding.region().is_dragged = null;
        };
        self.drag = null;
    }

    /// CollapsedCodeOverlayWidget._runWithLowerScrollAnchor: bottom-edge
    /// reveal keeps the first line below the unchanged region stationary.
    /// Layout offsets are cells; the content-height fallback covers EOF.
    const LowerScrollAnchor = struct {
        editor: *Editor,
        line: usize,
        scroll_top: usize,
        top: f64,

        fn capture(binding: *Binding) LowerScrollAnchor {
            const r = binding.region();
            const range = if (binding.pane.original) r.originalUnchangedRange() else r.modifiedUnchangedRange();
            const editor = binding.pane.editor;
            return .{ .editor = editor, .line = range.endLineNumberExclusive, .scroll_top = editor.scrollTop(), .top = topForLine(editor, range.endLineNumberExclusive) };
        }

        fn topForLine(editor: *Editor, line: usize) f64 {
            if (line > editor.model.getLineCount()) return editor.viewLayout().getContentHeight();
            const pos = editor.viewPositionOfModelPosition(.{ .lineNumber = line, .column = 1 });
            return editor.viewLayout().getVerticalOffsetForLineNumber(pos.lineNumber, false);
        }

        fn restore(self: LowerScrollAnchor) void {
            const delta = topForLine(self.editor, self.line) - self.top;
            _ = self.editor.setScrollTop(@intFromFloat(@max(0, @as(f64, @floatFromInt(self.scroll_top)) + delta)));
        }
    };

    const DragUpdate = struct {
        owner: *HideUnchangedRegionsFeature,
        binding: *Binding,
        operation: union(enum) {
            none,
            set_counts: struct { top: usize, bottom: usize },
            collapse_all,
            show_above,
            show_below,
        },
        release_drag: bool = false,

        fn apply(context: *anyopaque) !void {
            const self: *DragUpdate = @ptrCast(@alignCast(context));
            const r = self.binding.region();
            if (self.release_drag) {
                self.owner.cancelDrag(true);
            }
            switch (self.operation) {
                .none => {},
                .set_counts => |counts| r.setState(counts.top, counts.bottom),
                .collapse_all => r.collapseAll(),
                .show_above => r.showMoreAbove(self.owner.options.hide_unchanged_regions_reveal_line_count),
                .show_below => r.showMoreBelow(self.owner.options.hide_unchanged_regions_reveal_line_count),
            }
            try self.owner.model.notifyUnchangedRegions();
        }
    };

    pub fn setScrollAnchors(self: *HideUnchangedRegionsFeature, original: ?EditorScrollAnchor, modified: ?EditorScrollAnchor) void {
        self.original_scroll_anchor = original;
        self.modified_scroll_anchor = modified;
    }

    fn runWithLowerScrollAnchor(self: *HideUnchangedRegionsFeature, binding: *Binding, update: ScrollAnchorUpdate) !void {
        const r = binding.region();
        const range = if (binding.pane.original) r.originalUnchangedRange() else r.modifiedUnchangedRange();
        if (if (binding.pane.original) self.original_scroll_anchor else self.modified_scroll_anchor) |anchor| {
            try anchor.run(anchor.context, range.endLineNumberExclusive, update);
            return;
        }
        const local = LowerScrollAnchor.capture(binding);
        try update.run(update.context);
        local.restore();
    }

    pub fn dispatchDrag(self: *HideUnchangedRegionsFeature, event: *ui.MouseEvent) bool {
        const drag = if (self.drag) |*value| value else return false;
        const start = drag.start_y orelse return false;
        const r = drag.binding.region();
        var change: DragUpdate = .{ .owner = self, .binding = drag.binding, .operation = .none };
        var anchored = false;
        if (event.kind == .move) {
            const delta = @as(i64, @intCast(event.y)) - @as(i64, @intCast(start));
            if (delta != 0) drag.moved = true;
            const initial: i64 = @intCast(drag.initial_count);
            const value: usize = @intCast(@max(0, initial + if (drag.top) delta else -delta));
            if (drag.top) {
                const next = @min(value, r.getMaxVisibleLineCountTop());
                if (next == r.visible_line_count_top) return true;
                change.operation = .{ .set_counts = .{ .top = next, .bottom = r.visible_line_count_bottom } };
            } else {
                const next = @min(value, r.getMaxVisibleLineCountBottom());
                if (next == r.visible_line_count_bottom) return true;
                change.operation = .{ .set_counts = .{ .top = r.visible_line_count_top, .bottom = next } };
                anchored = true;
            }
        } else if (event.kind == .up or event.kind == .click) {
            change.release_drag = true;
            if (!drag.moved) {
                if (self.options.variant == .compact and r.getHiddenModifiedRange().isEmpty()) {
                    change.operation = .collapse_all;
                } else if (drag.top) {
                    change.operation = .show_above;
                } else {
                    change.operation = .show_below;
                    anchored = true;
                }
            }
        } else return false;
        const update: ScrollAnchorUpdate = .{ .context = &change, .run = DragUpdate.apply };
        const result = if (anchored) self.runWithLowerScrollAnchor(change.binding, update) else update.run(update.context);
        result catch |err| self.modified.editor.setMessage("unchanged regions: {s}", .{@errorName(err)});
        return true;
    }

    pub fn init(self: *HideUnchangedRegionsFeature, allocator: std.mem.Allocator, model: *vm.DiffEditorViewModel, alignment: *Alignment, original: *Editor, original_zones: *ViewZones, modified: *Editor, modified_zones: *ViewZones, options: Options) !void {
        self.* = .{
            .allocator = allocator,
            .model = model,
            .alignment = alignment,
            .options = options,
            .original = .{ .owner = self, .original = true, .editor = original, .zones = original_zones },
            .modified = .{ .owner = self, .original = false, .editor = modified, .zones = modified_zones },
        };
        errdefer self.deinit();
        // A newly attached view replays its cursor state on first paint.
        // Only a model cursor change should reveal hidden lines.
        for ([_]*Pane{ &self.original, &self.modified }) |pane| {
            pane.cursor_listener = try pane.editor.on_did_change_cursor_position.listenDisposable(pane, onCursorPositionChanged);
        }
        self.subscription = try runOnChangeModule.runOnChange(void, vm.UnchangedRegionsChange, allocator, model.unchangedRegionsChangedObservable(), self, onRegionsChanged);
        try self.apply();
    }

    pub fn deinit(self: *HideUnchangedRegionsFeature) void {
        if (!self.initialized) return;
        self.initialized = false;
        self.cancelDrag(true);
        self.capture_window = null;
        self.detachBreadcrumbs();
        if (self.subscription) |listener| listener.destroy();
        self.alignment.beginBatch();
        defer self.alignment.endBatch();
        for ([_]*Pane{ &self.original, &self.modified }) |pane| {
            if (pane.cursor_listener) |listener| listener.dispose();
            _ = pane.zones.changeViewZones(pane, removeZones) catch {};
            self.allocator.free(pane.bindings);
            const ids = pane.editor.model.deltaDecorations(pane.decoration_ids, &.{}, if (pane.original) 1002 else 1003) catch &.{};
            self.allocator.free(ids);
            self.allocator.free(pane.decoration_ids);
        }
    }

    pub fn attachBreadcrumbs(self: *HideUnchangedRegionsFeature, factory: BreadcrumbsSourceFactory) !void {
        self.detachBreadcrumbs();
        self.breadcrumbs_source = try factory.create_source(factory.context, self.modified.editor.model, .{ .context = self, .changed = onBreadcrumbsChanged });
        self.invalidateBreadcrumbs();
    }

    pub fn detachBreadcrumbs(self: *HideUnchangedRegionsFeature) void {
        if (self.breadcrumbs_source) |source| source.dispose();
        self.breadcrumbs_source = null;
    }

    pub fn setSideBySide(self: *HideUnchangedRegionsFeature, side_by_side: bool) void {
        if (self.side_by_side == side_by_side) return;
        self.side_by_side = side_by_side;
        self.invalidateBreadcrumbs();
    }

    fn onBreadcrumbsChanged(context: *anyopaque) void {
        const self: *HideUnchangedRegionsFeature = @ptrCast(@alignCast(context));
        self.invalidateBreadcrumbs();
    }

    fn invalidateBreadcrumbs(self: *HideUnchangedRegionsFeature) void {
        for ([_]*Pane{ &self.original, &self.modified }) |pane| {
            for (pane.bindings) |binding| if (binding.id) |id| pane.zones.invalidateZoneContent(id);
            pane.editor.emitViewEvent(.{ .ViewZonesChanged = .{} });
        }
    }

    pub fn updateOptions(self: *HideUnchangedRegionsFeature, options: Options) !void {
        const changed = self.options.variant != options.variant or self.options.compact_mode != options.compact_mode;
        self.options = options;
        if (changed) {
            self.cancelDrag(true);
            try self.apply();
        }
    }

    fn removeZones(pane: *Pane, accessor: browser.IViewZoneChangeAccessor) anyerror!void {
        for (pane.bindings) |*binding| {
            if (binding.id) |id| try accessor.removeZone(id);
            binding.id = null;
        }
    }

    fn onRegionsChanged(self: *HideUnchangedRegionsFeature, _: void, _: void, deltas: []const vm.UnchangedRegionsChange) anyerror!void {
        const change = if (deltas.len > 0) deltas[deltas.len - 1] else .visibility;
        try onModelChanged(change, self);
    }

    fn onModelChanged(change: vm.UnchangedRegionsChange, self: *HideUnchangedRegionsFeature) anyerror!void {
        if (change == .replaced) {
            // The upstream derivedDisposable owns each region's gesture
            // listeners. A new collection disposes the old bindings even
            // when it contains the same number of ranges.
            self.cancelDrag(false);
            self.alignment.beginBatch();
            defer self.alignment.endBatch();
            for ([_]*Pane{ &self.original, &self.modified }) |pane| {
                _ = try pane.zones.changeViewZones(pane, removeZones);
                self.allocator.free(pane.bindings);
                pane.bindings = &.{};
            }
            try self.apply();
        } else try self.apply();
    }

    fn onCursorPositionChanged(event: ICursorPositionChangedEvent, pane: *Pane) !void {
        if (event.reason == .ContentFlush) return;
        const self = pane.owner;
        const selections = try pane.editor.getSelections();
        defer pane.editor.allocator.free(selections);
        var changed = false;
        for (selections) |selection| {
            if (self.model.ensureLineVisible(pane.original, selection.startLineNumber)) changed = true;
            if (self.model.ensureLineVisible(pane.original, selection.endLineNumber)) changed = true;
        }
        if (changed) self.model.notifyUnchangedRegions() catch |err| pane.editor.setMessage("unchanged regions: {s}", .{@errorName(err)});
    }

    fn regionCount(self: *HideUnchangedRegionsFeature) usize {
        const regions = self.model.unchangedRegions();
        if (regions.len == 1 and regions[0].modified_line_number == 1 and regions[0].line_count == self.modified.editor.model.getLineCount()) return 0;
        return regions.len;
    }

    fn apply(self: *HideUnchangedRegionsFeature) !void {
        if (self.updating) return;
        self.updating = true;
        defer self.updating = false;
        self.alignment.beginBatch();
        defer self.alignment.endBatch();
        const count = self.regionCount();
        for ([_]*Pane{ &self.original, &self.modified }) |pane| {
            if (pane.bindings.len != count) {
                _ = try pane.zones.changeViewZones(pane, removeZones);
                const bindings = try self.allocator.alloc(Binding, count);
                self.allocator.free(pane.bindings);
                pane.bindings = bindings;
                for (bindings, 0..) |*binding, i| binding.* = .{ .pane = pane, .index = i };
            }
            var hidden: std.ArrayList(Range) = .empty;
            defer hidden.deinit(self.allocator);
            for (self.model.unchangedRegions()[0..count]) |r| {
                const range = if (pane.original) r.getHiddenOriginalRange() else r.getHiddenModifiedRange();
                if (range.toInclusiveRange()) |inclusive| try hidden.append(self.allocator, inclusive);
            }
            try pane.editor.setHiddenAreas(hidden.items);
            _ = try pane.zones.changeViewZones(pane, updateZones);
            try self.updateDecorations(pane);
        }
    }

    fn updateDecorations(self: *HideUnchangedRegionsFeature, pane: *Pane) !void {
        var decorations: std.ArrayList(model_mod.ModelDeltaDecoration) = .empty;
        defer decorations.deinit(self.allocator);
        for (pane.bindings) |*binding| {
            const r = binding.region();
            const range = if (pane.original) r.originalUnchangedRange() else r.modifiedUnchangedRange();
            if (range.toInclusiveRange()) |inclusive| {
                try decorations.append(self.allocator, .{ .range = inclusive, .options = &self.unchanged_decoration });
            }
            if (self.options.variant != .compact and r.shouldHideControls()) {
                const line = range.startLineNumber;
                try decorations.append(self.allocator, .{ .range = Range.init(line, 1, line, 1), .options = &self.fold_decoration });
            }
        }
        const ids = try pane.editor.model.deltaDecorations(pane.decoration_ids, decorations.items, if (pane.original) 1002 else 1003);
        self.allocator.free(pane.decoration_ids);
        pane.decoration_ids = ids;
    }

    /// Upstream's editor mouse-up listener reacts only to the fold-unchanged
    /// glyph. Terminal glyphs own the left margin cell rather than icon DOM.
    pub fn dispatchFoldGlyph(self: *HideUnchangedRegionsFeature, original: bool, event: *ui.MouseEvent, target: browser.MouseTarget) bool {
        if (event.kind != .up or event.button == .right or self.options.variant == .compact or target.type != .gutter_glyph_margin) return false;
        const pane = if (original) &self.original else &self.modified;
        const line = pane.editor.modelLineNumber((target.position orelse return false).lineNumber);
        for (pane.bindings) |*binding| {
            const region = binding.region();
            if (region.shouldHideControls() and line == (if (original) region.original_line_number else region.modified_line_number)) {
                region.collapseAll();
                self.model.notifyUnchangedRegions() catch |err| pane.editor.setMessage("unchanged regions: {s}", .{@errorName(err)});
                event.preventDefault();
                event.stopPropagation();
                return true;
            }
        }
        return false;
    }

    fn updateZones(pane: *Pane, accessor: browser.IViewZoneChangeAccessor) anyerror!void {
        const options = pane.owner.options;
        for (pane.bindings) |*binding| {
            const r = binding.region();
            const compact = options.variant == .compact;
            const hide = (!compact and r.shouldHideControls()) or (!compact and options.compact_mode and (binding.index == 0 or binding.index + 1 == pane.bindings.len));
            if (hide) {
                if (binding.id) |id| try accessor.removeZone(id);
                binding.id = null;
                continue;
            }
            const range = if (pane.original) r.getHiddenOriginalRange() else r.getHiddenModifiedRange();
            const delegate: browser.IViewZone = .{
                .after_line_number = range.startLineNumber - 1,
                .height_in_lines = 1,
                .show_in_hidden_areas = true,
                .suppress_mouse_down = true,
                .context = binding,
                .build = Binding.build,
                .update = Binding.update,
            };
            if (binding.id) |id| try accessor.layoutZone(id, delegate) else binding.id = try accessor.addZone(delegate);
        }
    }
};
