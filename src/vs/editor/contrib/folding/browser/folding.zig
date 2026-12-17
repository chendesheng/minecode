// Terminal-facing core of
// `src/vs/editor/contrib/folding/browser/folding.ts`.
//
// The controller owns syntax providers, range computation, collapse actions
// and hidden-area projection. The registered widget contribution binds
// each attached model and updates the terminal margin and projected lines.
// FoldingModel.updatePost replaces browser decorations even for expanded
// regions. The cell gutter reads ranges directly, so provider completion
// emits ViewDecorationsChanged separately from hidden-range projection.
const ICodeEditor = @import("../../../browser/editorBrowser.zig").ICodeEditor;
const std = @import("std");
const support_sort = @import("../../../../../support/sort.zig");
const Allocator = std.mem.Allocator;

const Selection = @import("../../../common/core/selection.zig").Selection;
const Range = @import("../../../common/core/range.zig").Range;
const TextModel = @import("../../../common/model/textModel.zig").TextModel;
const FoldingRules = @import("../../../common/languages/languageConfiguration.zig").FoldingRules;
const ProjectedViewModelLines = @import("../../../common/viewModel/viewModelLines.zig").ProjectedViewModelLines;
const FoldingModel = @import("./foldingModel.zig").FoldingModel;
const FoldingRegion = @import("./foldingModel.zig").FoldingRegion;
const FoldRange = @import("./foldingRanges.zig").FoldRange;
const FoldSource = @import("./foldingRanges.zig").FoldSource;
const HiddenRangeModel = @import("./hiddenRangeModel.zig").HiddenRangeModel;
const languages = @import("../../../common/languages.zig");
const Registry = @import("../../../common/languageFeatureRegistry.zig").LanguageFeatureRegistry(languages.FoldingRangeProvider);
const FoldingRegions = @import("foldingRanges.zig").FoldingRegions;
const SyntaxRangeProvider = @import("syntaxRangeProvider.zig").SyntaxRangeProvider;
const time = @import("../../../../base/common/timeCompat.zig");
const Emitter = @import("../../../../base/common/event.zig").Emitter;
const indent_range_provider = @import("./indentRangeProvider.zig");

pub const FoldState = @import("../../../browser/viewParts/margin/foldingDecorations.zig").FoldIcon;

pub const Direction = enum { up, down };

pub const FoldingStateMemento = struct {
    collapsedRegions: []@import("./foldingModel.zig").ILineMemento = &.{},
    lineCount: usize = 0,
    foldedImports: bool = false,

    pub fn deinit(self: *FoldingStateMemento, allocator: Allocator) void {
        allocator.free(self.collapsedRegions);
        self.collapsedRegions = &.{};
    }
};

pub const Controller = struct {
    allocator: Allocator,
    model: *TextModel,
    lines: *ProjectedViewModelLines,
    folding_model: *FoldingModel,
    hidden_model: *HiddenRangeModel,
    rules: FoldingRules = .{ .offSide = null, .markers = null },
    maximum_regions: usize = indent_range_provider.MAX_FOLDING_REGIONS_FOR_INDENT_DEFAULT,
    use_syntax: bool = true,
    fold_imports_by_default: bool = false,
    folded_imports: bool = false,
    registry: ?*Registry = null,
    registry_listener: ?usize = null,
    provider_listeners: std.ArrayList(ProviderListener) = .empty,
    syntax_request: ?*SyntaxRangeProvider = null,
    syntax_started: i64 = 0,
    host: ?Host = null,

    const ProviderListener = struct { event: *Emitter(void), id: usize };
    pub const Host = struct {
        context: *anyopaque,
        changed: *const fn (*anyopaque) void,
        complete: *const fn (*anyopaque, anyerror!?FoldingRegions, i64) void,
    };

    pub fn init(
        allocator: Allocator,
        model: *TextModel,
        lines: *ProjectedViewModelLines,
    ) !*Controller {
        const self = try allocator.create(Controller);
        errdefer allocator.destroy(self);

        const folding_model = try allocator.create(FoldingModel);
        errdefer allocator.destroy(folding_model);
        folding_model.* = FoldingModel.init(allocator, model);
        errdefer folding_model.deinit();

        const hidden_model = try allocator.create(HiddenRangeModel);
        errdefer allocator.destroy(hidden_model);
        hidden_model.* = HiddenRangeModel.init(allocator, folding_model);
        errdefer hidden_model.deinit();
        hidden_model.listen();

        self.* = .{
            .allocator = allocator,
            .model = model,
            .lines = lines,
            .folding_model = folding_model,
            .hidden_model = hidden_model,
        };
        return self;
    }

    pub fn deinit(self: *Controller) void {
        self.cancelPending();
        self.unlistenProviders();
        self.provider_listeners.deinit(self.allocator);
        if (self.registry_listener) |id| self.registry.?.on_did_change.unlisten(id);
        self.hidden_model.deinit();
        self.allocator.destroy(self.hidden_model);
        self.folding_model.deinit();
        self.allocator.destroy(self.folding_model);
        self.allocator.destroy(self);
    }

    pub fn bindRegistry(self: *Controller, registry: ?*Registry, host: Host) !void {
        self.host = host;
        if (self.registry == registry) return;
        self.cancelPending();
        self.unlistenProviders();
        if (self.registry_listener) |id| self.registry.?.on_did_change.unlisten(id);
        self.registry_listener = null;
        self.registry = registry;
        if (registry) |value| self.registry_listener = try value.on_did_change.listen(self, registryChanged);
        try self.updateProviders();
        host.changed(host.context);
    }

    fn unlistenProviders(self: *Controller) void {
        for (self.provider_listeners.items) |listener| listener.event.unlisten(listener.id);
        self.provider_listeners.clearRetainingCapacity();
    }

    pub fn updateProviders(self: *Controller) !void {
        self.unlistenProviders();
        const registry = self.registry orelse return;
        const providers = try registry.ordered(self.allocator, self.model, false);
        defer self.allocator.free(providers);
        for (providers) |provider| {
            const event = provider.on_did_change orelse continue;
            const id = try event.listen(self, providerChanged);
            errdefer event.unlisten(id);
            try self.provider_listeners.append(self.allocator, .{ .event = event, .id = id });
        }
    }

    fn registryChanged(_: usize, self: *Controller) !void {
        self.cancelPending();
        try self.updateProviders();
        if (self.host) |host| host.changed(host.context);
    }

    fn providerChanged(_: void, self: *Controller) !void {
        self.cancelPending();
        if (self.host) |host| host.changed(host.context);
    }

    pub fn cancelPending(self: *Controller) void {
        if (self.syntax_request) |request| request.deinit();
        self.syntax_request = null;
    }

    pub fn requestSyntax(self: *Controller) !bool {
        const registry = self.registry orelse return false;
        if (!self.use_syntax) return false;
        if (self.host == null) return false;
        self.cancelPending();
        const providers = try registry.ordered(self.allocator, self.model, false);
        defer self.allocator.free(providers);
        if (providers.len == 0) return false;
        const request = try SyntaxRangeProvider.init(self.allocator, self.model, self.maximum_regions, .{ .context = self, .complete = syntaxReady });
        self.syntax_request = request;
        self.syntax_started = time.milliTimestamp(self.model.clockIo());
        errdefer self.cancelPending();
        try request.compute(providers);
        return true;
    }

    fn syntaxReady(context: *anyopaque, result: anyerror!?FoldingRegions) void {
        const self: *Controller = @ptrCast(@alignCast(context));
        const request = self.syntax_request orelse return;
        self.syntax_request = null;
        defer request.deinit();
        if (self.host) |host| host.complete(host.context, result, time.milliTimestamp(self.model.clockIo()) - self.syntax_started) else if (result) |maybe| {
            if (maybe) |regions| {
                var owned = regions;
                owned.deinit();
            }
        } else |_| {}
    }

    pub fn updateSyntax(self: *Controller, regions: FoldingRegions, selections: ?[]const Selection) !void {
        var incoming = regions;
        if (self.fold_imports_by_default and !self.folded_imports) self.folded_imports = incoming.setCollapsedAllOfType("imports", true);
        try self.folding_model.updateWithSelection(incoming, selections);
    }

    pub fn saveViewState(self: *Controller, allocator: Allocator) !FoldingStateMemento {
        return .{ .collapsedRegions = try self.folding_model.getMemento(allocator), .lineCount = self.model.getLineCount(), .foldedImports = self.folded_imports };
    }

    pub fn restoreViewState(self: *Controller, state: FoldingStateMemento) !void {
        self.folded_imports = state.foldedImports;
        if (state.collapsedRegions.len != 0) {
            try self.folding_model.applyMemento(state.collapsedRegions);
        }
    }

    pub fn setFoldingRules(self: *Controller, rules: FoldingRules) void {
        self.rules = rules;
    }

    /// Recomputes provider ranges and preserves folded/manual ranges. The
    /// caller supplies the current selections, matching
    /// `FoldingController.triggerFoldingModelChanged`.
    pub fn refresh(self: *Controller, selections: ?[]const Selection) !void {
        var reporter = indent_range_provider.FoldingLimitReporter{ .limit = self.maximum_regions };
        const ranges = try indent_range_provider.computeRanges(
            self.allocator,
            self.model,
            self.rules.offSide orelse false,
            self.rules.markers,
            &reporter,
        );
        try self.folding_model.updateWithSelection(ranges, selections);
    }

    pub fn foldStateAtLine(self: *Controller, line: usize) FoldState {
        const region = self.regionStartingAt(line) orelse return .none;
        return if (region.isCollapsed) .collapsed else .expanded;
    }

    pub fn regionStartingAt(self: *Controller, line: usize) ?FoldingRegion {
        const region = self.folding_model.getRegionAtLine(line) orelse return null;
        if (region.startLineNumber != line) return null;
        return region;
    }

    pub fn hasHiddenRanges(self: *const Controller) bool {
        return self.hidden_model.hasRanges();
    }

    pub fn hiddenRanges(self: *const Controller) []const Range {
        return self.hidden_model.hidden_ranges.items;
    }

    pub fn adjustSelections(self: *Controller, selections: []Selection) bool {
        return self.hidden_model.adjustSelections(selections);
    }

    /// Gutter click: toggles the region that starts on `line`.
    pub fn toggleAtLine(self: *Controller, line: usize) bool {
        const region = self.regionStartingAt(line) orelse return false;
        self.folding_model.toggleCollapseState(&[_]usize{region.regionIndex});
        return true;
    }

    /// Port of `toggleCollapseState(foldingModel, levels, lineNumbers)`.
    pub fn toggleLine(self: *Controller, line: usize, levels: usize) !void {
        const region = self.folding_model.getRegionAtLine(line) orelse return;
        const do_collapse = !region.isCollapsed;
        var indexes: std.ArrayList(usize) = .empty;
        defer indexes.deinit(self.allocator);
        try indexes.append(self.allocator, region.regionIndex);
        if (levels > 1) {
            const inside = try self.folding_model.getRegionsInside(region, levels - 1);
            defer self.allocator.free(inside);
            for (inside) |child| {
                if (child.isCollapsed != do_collapse) try indexes.append(child.regionIndex);
            }
        }
        self.folding_model.toggleCollapseState(indexes.items);
    }

    /// Port of `setCollapseStateUp`: folds the innermost region at the line,
    /// or the first expanded parent when that region is already collapsed.
    pub fn foldLine(self: *Controller, line: usize) !void {
        const regions = try self.folding_model.getAllRegionsAtLine(line);
        defer self.allocator.free(regions);
        for (regions) |region| {
            if (!region.isCollapsed) {
                self.folding_model.setCollapsed(&[_]usize{region.regionIndex}, true);
                return;
            }
        }
    }

    /// Port of `setCollapseStateLevelsDown(..., false, 1, lineNumbers)`.
    pub fn unfoldLine(self: *Controller, line: usize) void {
        const region = self.folding_model.getRegionAtLine(line) orelse return;
        if (!region.isCollapsed) return;
        self.folding_model.setCollapsed(&[_]usize{region.regionIndex}, false);
    }

    /// Port of the `editor.fold` command with optional `levels`/`direction`.
    /// With neither argument, upstream uses `setCollapseStateUp`.
    pub fn foldLevels(self: *Controller, line: usize, levels: ?usize, direction: ?Direction) !void {
        if (levels == null and direction == null) {
            try self.folding_model.setCollapseStateUp(true, &[_]usize{line});
        } else if (direction == .up) {
            try self.folding_model.setCollapseStateLevelsUp(true, levels orelse 1, &[_]usize{line});
        } else {
            try self.folding_model.setCollapseStateLevelsDown(true, levels orelse 1, &[_]usize{line});
        }
    }

    /// Port of the `editor.unfold` command with optional `levels`/`direction`.
    pub fn unfoldLevels(self: *Controller, line: usize, levels: ?usize, direction: ?Direction) !void {
        if (direction == .up) {
            try self.folding_model.setCollapseStateLevelsUp(false, levels orelse 1, &[_]usize{line});
        } else {
            try self.folding_model.setCollapseStateLevelsDown(false, levels orelse 1, &[_]usize{line});
        }
    }

    pub fn toggleLevels(self: *Controller, line: usize, levels: usize) !void {
        try self.folding_model.toggleCollapseStateLevels(levels, &[_]usize{line});
    }

    /// Port of `FoldRangeFromSelectionAction`: create collapsed user-defined
    /// ranges from multi-line selections and move each cursor to line start.
    pub fn createManualRanges(self: *Controller, selections: []const Selection) !void {
        var ranges: std.ArrayList(FoldRange) = .empty;
        defer ranges.deinit(self.allocator);
        for (selections) |selection| {
            var end_line = selection.endLineNumber;
            if (selection.endColumn == 1 and end_line > 1) end_line -= 1;
            if (end_line <= selection.startLineNumber) continue;
            try ranges.append(self.allocator, .{
                .startLineNumber = selection.startLineNumber,
                .endLineNumber = end_line,
                .isCollapsed = true,
                .source = .user_defined,
            });
        }
        if (ranges.items.len == 0) return;
        support_sort.stable(FoldRange, ranges.items, {}, struct {
            fn lessThan(_: void, a: FoldRange, b: FoldRange) bool {
                return a.startLineNumber < b.startLineNumber;
            }
        }.lessThan);
        try self.folding_model.addManualRanges(ranges.items);
    }

    pub fn removeManualRanges(self: *Controller, selections: []const Selection) !void {
        try self.folding_model.removeManualRanges(selections);
    }

    pub fn foldRecursively(self: *Controller, line: usize) !void {
        const region = self.folding_model.getRegionAtLine(line) orelse return;
        var indexes: std.ArrayList(usize) = .empty;
        defer indexes.deinit(self.allocator);
        try indexes.append(self.allocator, region.regionIndex);
        const inside = try self.folding_model.getRegionsInside(region, std.math.maxInt(usize));
        defer self.allocator.free(inside);
        for (inside) |child| try indexes.append(self.allocator, child.regionIndex);
        self.folding_model.setCollapsed(indexes.items, true);
    }

    pub fn unfoldRecursively(self: *Controller, line: usize) !void {
        const region = self.folding_model.getRegionAtLine(line) orelse return;
        var indexes: std.ArrayList(usize) = .empty;
        defer indexes.deinit(self.allocator);
        try indexes.append(self.allocator, region.regionIndex);
        const inside = try self.folding_model.getRegionsInside(region, std.math.maxInt(usize));
        defer self.allocator.free(inside);
        for (inside) |child| try indexes.append(self.allocator, child.regionIndex);
        self.folding_model.setCollapsed(indexes.items, false);
    }

    pub fn foldAll(self: *Controller) void {
        self.folding_model.collapseAll();
    }

    pub fn unfoldAll(self: *Controller) void {
        self.folding_model.expandAll();
    }

    pub fn toggleAll(self: *Controller) void {
        const length = self.folding_model.length();
        var indexes: std.ArrayList(usize) = .empty;
        defer indexes.deinit(self.allocator);
        for (0..length) |index| indexes.append(self.allocator, index) catch return;
        self.folding_model.toggleCollapseState(indexes.items);
    }
};

const ActionEditor = @import("../../../browser/widget/codeEditor/codeEditorWidgetTerminal.zig").Editor;
const ActionCommand = @import("../../../browser/editorExtensions.zig").EditorCommand;
const action_registry = @import("../../../../platform/actions/common/actions.zig");

// Fold and Unfold accept the optional FoldingArguments object. Other
// folding actions use the editor selections even for RPC invocations.
fn foldingAction(comptime collapse: bool) action_registry.Action2 {
    var action = ActionCommand.action(.{
        .id = if (collapse) "editor.fold" else "editor.unfold",
        .title = if (collapse) "Fold" else "Unfold",
        .category = "Editor",
    }, false, editorAction(if (collapse) "foldAtCursor" else "unfoldAtCursor"));
    action.run_with_argument_fn = struct {
        fn run(_: *anyopaque, accessor: @import("../../../../platform/instantiation/common/instantiation.zig").ServicesAccessor, argument: @import("../../../../platform/commands/common/commands.zig").CommandArgument) !void {
            const args = argument.jsonArguments() orelse return error.InvalidCommandArgument;
            const service = try accessor.get(@import("../../../browser/services/codeEditorService.zig").code_editor_service_id);
            const editor = service.getFocusedCodeEditor() orelse service.getActiveCodeEditor() orelse return;
            const controller = FoldingController.get(editor) orelse return;
            try controller.runFoldingAction(collapse, args);
        }
    }.run;
    return action;
}

pub const editor_actions = [_]action_registry.Action2{
    foldingAction(true),
    foldingAction(false),
    ActionCommand.action(.{ .id = "editor.toggleFold", .title = "Toggle Fold", .category = "Editor" }, false, editorAction("toggleFoldAtCursor")),
    ActionCommand.action(.{ .id = "editor.foldRecursively", .title = "Fold Recursively", .category = "Editor" }, false, editorAction("foldRecursivelyAtCursor")),
    ActionCommand.action(.{ .id = "editor.unfoldRecursively", .title = "Unfold Recursively", .category = "Editor" }, false, editorAction("unfoldRecursivelyAtCursor")),
    ActionCommand.action(.{ .id = "editor.foldAll", .title = "Fold All", .category = "Editor" }, false, editorAction("foldAll")),
    ActionCommand.action(.{ .id = "editor.unfoldAll", .title = "Unfold All", .category = "Editor" }, false, editorAction("unfoldAll")),
    foldAction("editor.toggleFoldRecursively", "Toggle Fold Recursively", editorAction("toggleFoldRecursively"), .KeyL, true),
    foldAction("editor.foldAllBlockComments", "Fold All Block Comments", editorAction("foldAllBlockComments"), .Slash, false),
    foldAction("editor.foldAllMarkerRegions", "Fold All Regions", foldOperation(FoldingController.foldAllMarkerRegions, true), .Digit8, false),
    foldAction("editor.unfoldAllMarkerRegions", "Unfold All Regions", foldOperation(FoldingController.foldAllMarkerRegions, false), .Digit9, false),
    foldAction("editor.foldAllExcept", "Fold All Except Selected", foldOperation(FoldingController.foldAllExcept, true), .Minus, false),
    foldAction("editor.unfoldAllExcept", "Unfold All Except Selected", foldOperation(FoldingController.foldAllExcept, false), .Equal, false),
    foldAction("editor.gotoParentFold", "Go to Parent Fold", foldOperation(FoldingController.gotoFold, FoldingController.FoldNavigation.parent), null, false),
    foldAction("editor.gotoPreviousFold", "Go to Previous Folding Range", foldOperation(FoldingController.gotoFold, FoldingController.FoldNavigation.previous), null, false),
    foldAction("editor.gotoNextFold", "Go to Next Folding Range", foldOperation(FoldingController.gotoFold, FoldingController.FoldNavigation.next), null, false),
    foldAction("editor.createFoldingRangeFromSelection", "Create Folding Range from Selection", editorAction("createFoldingRangeFromSelection"), .Comma, false),
    foldAction("editor.removeManualFoldingRanges", "Remove Manual Folding Ranges", editorAction("removeManualFoldingRanges"), .Period, false),
    foldAction("editor.toggleImportFold", "Toggle Import Fold", editorAction("toggleImportFold"), null, false),
    foldAction("editor.foldLevel1", "Fold Level 1", foldOperation(FoldingController.foldAtLevel, @as(usize, 1)), .Digit1, false),
    foldAction("editor.foldLevel2", "Fold Level 2", foldOperation(FoldingController.foldAtLevel, @as(usize, 2)), .Digit2, false),
    foldAction("editor.foldLevel3", "Fold Level 3", foldOperation(FoldingController.foldAtLevel, @as(usize, 3)), .Digit3, false),
    foldAction("editor.foldLevel4", "Fold Level 4", foldOperation(FoldingController.foldAtLevel, @as(usize, 4)), .Digit4, false),
    foldAction("editor.foldLevel5", "Fold Level 5", foldOperation(FoldingController.foldAtLevel, @as(usize, 5)), .Digit5, false),
    foldAction("editor.foldLevel6", "Fold Level 6", foldOperation(FoldingController.foldAtLevel, @as(usize, 6)), .Digit6, false),
    foldAction("editor.foldLevel7", "Fold Level 7", foldOperation(FoldingController.foldAtLevel, @as(usize, 7)), .Digit7, false),
};

const codes = @import("../../../../base/common/keyCodes.zig");
const bindings = @import("../../../../platform/keybinding/common/keybindingsRegistry.zig");
const contextkey = @import("../../../../platform/contextkey/common/contextkey.zig");
const text_focus = contextkey.Expr{ .Defined = "editorTextFocus" };

fn foldOperation(comptime operation: anytype, comptime argument: anytype) fn (ICodeEditor) anyerror!void {
    return struct {
        fn run(editor: ICodeEditor) !void {
            const controller = FoldingController.get(editor) orelse return;
            try operation(controller, argument);
        }
    }.run;
}

fn foldAction(comptime id: []const u8, comptime title: []const u8, comptime operation: anytype, comptime key: ?codes.KeyCode, comptime shift: bool) action_registry.Action2 {
    var action = ActionCommand.action(.{ .id = id, .title = title, .category = "Editor" }, false, operation);
    action.keybindings = if (key) |value| &.{.{
        .id = id,
        .weight = @backingInt(bindings.KeybindingWeight.EditorContrib),
        .when = &text_focus,
        .bindings = .{ .primary = codes.KeyChord(codes.KeyMod.CtrlCmd | @backingInt(codes.KeyCode.KeyK), codes.KeyMod.CtrlCmd | (if (shift) codes.KeyMod.Shift else 0) | @backingInt(value)) },
    }} else &.{};
    return action;
}

const window_dispatch = @import("../../../../base/common/windowDispatch.zig");
const Position = @import("../../../common/core/position.zig").Position;
const view_events = @import("../../../common/viewEvents.zig");
const model_events = @import("../../../common/textModelEvents.zig");
const countEOL = @import("../../../common/core/misc/eolCounter.zig").countEOL;
const LanguageFeaturesService = @import("../../../common/services/languageFeaturesService.zig").LanguageFeaturesService;
const ModelChange = @import("../../../common/editorCommon.zig").IModelChangedEvent;

/// Widget lifetime follows the editor. The model, listeners and pending
/// range request are replaced together whenever the widget switches models.
pub const FoldingController = struct {
    pub const ID = "editor.contrib.folding";

    editor: *ActionEditor,
    state: ?*Controller = null,
    folding_dirty: bool = false,
    folding_delay_ms: i64 = folding_debounce_min_ms,
    folding_task: window_dispatch.Task = .{},
    will_change: usize,
    did_change: usize,
    features_changed: usize,
    window_changed: usize,
    content_listener: usize = undefined,
    language_listener: usize = undefined,

    pub fn get(editor: anytype) ?*FoldingController {
        const contribution = editor.getInstantiatedContribution(FoldingController) orelse return null;
        return if (contribution.state != null) contribution else null;
    }

    pub fn create(editor: *ActionEditor) !*FoldingController {
        const self = try editor.allocator.create(FoldingController);
        errdefer editor.allocator.destroy(self);
        const will = try editor.on_will_change_model.listen(self, willChange);
        errdefer editor.on_will_change_model.unlisten(will);
        const did = try editor.on_did_change_model.listen(self, didChange);
        errdefer editor.on_did_change_model.unlisten(did);
        const features = try editor.on_did_change_language_features.listen(self, featuresChanged);
        errdefer editor.on_did_change_language_features.unlisten(features);
        const window = try editor.on_did_change_window.listen(self, windowChanged);
        errdefer editor.on_did_change_window.unlisten(window);
        self.* = .{ .editor = editor, .will_change = will, .did_change = did, .features_changed = features, .window_changed = window };
        try self.bindModel();
        if (editor.window_queue) |queue| try windowChanged(queue, self);
        editor.folding_controls = .{ .context = self, .state = marginState, .toggle = marginToggle, .refresh = marginRefresh, .configure = configure, .disable = disable };
        return self;
    }

    pub fn dispose(self: *FoldingController) void {
        self.detachModel();
        const editor = self.editor;
        editor.folding_controls = null;
        editor.on_will_change_model.unlisten(self.will_change);
        editor.on_did_change_model.unlisten(self.did_change);
        editor.on_did_change_language_features.unlisten(self.features_changed);
        editor.on_did_change_window.unlisten(self.window_changed);
        editor.allocator.destroy(self);
    }

    fn willChange(_: ModelChange, self: *FoldingController) !void {
        self.detachModel();
    }

    fn didChange(_: ModelChange, self: *FoldingController) !void {
        try self.bindModel();
    }

    fn bindModel(self: *FoldingController) !void {
        const model = self.editor.getModel() orelse return;
        const controller = try Controller.init(self.editor.allocator, model, &self.editor.view_lines);
        errdefer controller.deinit();
        self.state = controller;
        errdefer self.state = null;
        try self.refreshFoldingRules();
        self.content_listener = try model.onDidChangeContentWithContextId(self, contentChanged);
        errdefer model.removeDidChangeContentListener(self.content_listener);
        self.language_listener = try model.listenDidChangeLanguageConfiguration(self, languageChanged);
        errdefer model.removeDidChangeLanguageConfigurationListener(self.language_listener);
        try featuresChanged(self.editor.language_features, self);
        self.triggerFoldingUpdate(time.milliTimestamp(self.editor.clockIo()));
    }

    fn detachModel(self: *FoldingController) void {
        self.folding_task.schedule(null);
        const controller = self.state orelse return;
        controller.model.removeDidChangeContentListener(self.content_listener);
        controller.model.removeDidChangeLanguageConfigurationListener(self.language_listener);
        controller.deinit();
        self.state = null;
        self.folding_dirty = false;
        self.folding_delay_ms = folding_debounce_min_ms;
    }

    fn featuresChanged(features: ?*LanguageFeaturesService, self: *FoldingController) !void {
        const controller = self.state orelse return;
        try controller.bindRegistry(if (features) |service| &service.folding_range_provider else null, .{ .context = self, .changed = foldingProvidersChanged, .complete = foldingSyntaxCompleted });
    }

    fn windowChanged(window: *window_dispatch.Queue, self: *FoldingController) !void {
        self.folding_task.schedule(null);
        self.folding_task = .{ .queue = window, .context = self, .run = onFoldingDeadline };
        if (self.folding_dirty) self.triggerFoldingUpdate(time.milliTimestamp(self.editor.clockIo()));
    }

    fn languageChanged(_: model_events.ModelLanguageConfigurationChangedEvent, self: *FoldingController) !void {
        try self.refreshFoldingRules();
        try self.state.?.updateProviders();
        self.triggerFoldingUpdate(time.milliTimestamp(self.editor.clockIo()));
    }

    fn contentChanged(event: model_events.InternalModelContentChangeEvent, self: *FoldingController) !void {
        var has_line_changes = false;
        for (event.contentChangedEvent.changes.items) |change| {
            if (change.range.endLineNumber != change.range.startLineNumber or countEOL(change.text.items).eolCount != 0) {
                has_line_changes = true;
                break;
            }
        }
        self.state.?.hidden_model.notifyChangeModelContent(has_line_changes);
        self.triggerFoldingUpdate(time.milliTimestamp(self.editor.clockIo()));
    }

    fn cast(ctx: *anyopaque) *FoldingController {
        return @ptrCast(@alignCast(ctx));
    }

    fn marginState(ctx: *anyopaque, line: usize) FoldState {
        const self = cast(ctx);
        if (self.state == null) return .none;
        return self.foldStateAtModelLine(line);
    }

    fn marginToggle(ctx: *anyopaque, line: usize) !bool {
        const self = cast(ctx);
        if (self.state == null or self.editor.folding_override == false) return false;
        return self.toggleFoldAtViewLine(line);
    }

    fn marginRefresh(ctx: *anyopaque) void {
        cast(ctx).refreshFoldingIfDirty();
    }

    fn configure(ctx: *anyopaque, use_syntax: bool, maximum_regions: usize, fold_imports_by_default: bool) void {
        const self = cast(ctx);
        const state = self.state orelse return;
        if (state.use_syntax == use_syntax and state.maximum_regions == maximum_regions and state.fold_imports_by_default == fold_imports_by_default) return;
        state.use_syntax = use_syntax;
        state.maximum_regions = maximum_regions;
        state.fold_imports_by_default = fold_imports_by_default;
        self.triggerFoldingUpdate(time.milliTimestamp(self.editor.clockIo()));
    }

    fn disable(ctx: *anyopaque) void {
        const self = cast(ctx);
        if (self.state) |state| state.cancelPending();
        self.folding_dirty = false;
        self.folding_task.schedule(null);
    }

    pub fn saveViewState(self: *FoldingController, allocator: Allocator) !?FoldingStateMemento {
        if (self.editor.folding_override == false) return null;
        const controller = self.state orelse return null;
        return try controller.saveViewState(allocator);
    }

    pub fn restoreViewState(self: *FoldingController, memento: FoldingStateMemento) !void {
        if (self.editor.folding_override == false) return;
        const controller = self.state orelse return;
        if (self.folding_dirty) try self.refreshFolding();
        try controller.restoreViewState(memento);
        try self.applyFoldingVisibility();
    }

    /// Reads the language's folding rules into the folding controller. This
    /// deliberately reads the language service directly: promoting the config
    /// into the shared registry here would cache it before a later language
    /// contribution (for example a test's indentation rules) is registered.
    pub fn refreshFoldingRules(self: *FoldingController) !void {
        var rules = FoldingRules{ .offSide = null, .markers = null };
        if (self.editor.language_service.getLanguageConfiguration(self.editor.languageId())) |config| {
            if (config.folding) |folding_rules| rules = folding_rules;
        }
        self.state.?.setFoldingRules(rules);
    }

    /// Recomputes the provider ranges and applies the resulting hidden areas.
    fn refreshFolding(self: *FoldingController) !void {
        if (self.editor.folding_override == false) return;
        self.folding_task.schedule(null);
        const start_us = std.Io.Timestamp.now(self.editor.clockIo(), .awake).toMicroseconds();
        // A line-count change may leave the wrapping model one change behind;
        // rebuild it before a hidden range can point past its projections.
        self.editor.ensureTokensVisible();
        self.folding_dirty = false;
        if (try self.state.?.requestSyntax()) return;
        try self.applyFoldingRanges(null);
        const elapsed_ms: i64 = @intCast(@divTrunc(std.Io.Timestamp.now(self.editor.clockIo(), .awake).toMicroseconds() - start_us, 1000));
        if (elapsed_ms > 0) {
            self.folding_delay_ms = @max(folding_debounce_min_ms, @min(elapsed_ms, folding_debounce_max_ms));
        }
    }

    fn foldingProvidersChanged(context: *anyopaque) void {
        const self: *FoldingController = @ptrCast(@alignCast(context));
        self.triggerFoldingUpdate(time.milliTimestamp(self.editor.clockIo()));
    }

    fn foldingSyntaxCompleted(context: *anyopaque, result: anyerror!?FoldingRegions, elapsed_ms: i64) void {
        const self: *FoldingController = @ptrCast(@alignCast(context));
        const regions = result catch null;
        self.applyFoldingRanges(regions) catch |err| self.editor.setMessage("folding failed: {s}", .{@errorName(err)});
        if (elapsed_ms > 0) self.folding_delay_ms = @max(folding_debounce_min_ms, @min(elapsed_ms, folding_debounce_max_ms));
    }

    fn applyFoldingRanges(self: *FoldingController, regions: ?FoldingRegions) !void {
        const selections = self.editor.getSelections() catch |err| {
            if (regions) |provided| {
                var owned = provided;
                owned.deinit();
            }
            return err;
        };
        defer self.editor.allocator.free(selections);
        if (regions) |provided| try self.state.?.updateSyntax(provided, selections) else try self.state.?.refresh(selections);
        try self.applyFoldingVisibility();
        // The provider can change gutter controls without altering hidden
        // areas. Deliver the folding decoration update on completion.
        self.editor.emitViewEvent(.{ .ViewDecorationsChanged = view_events.ViewDecorationsChangedEvent.init(null) });
    }

    /// Applies the fold controller's hidden ranges to the view model and keeps
    /// selections out of them, mirroring `onHiddenRangesChanges`.
    fn applyFoldingVisibility(self: *FoldingController) !void {
        if (self.editor.folding_override == false) return;
        // Keep the model line at the top of the viewport stable across the
        // mapping change. Revealing the cursor here would jump a scrolled
        // viewport back to the cursor whenever a fold is toggled.
        const top_model_line = self.editor.modelLineNumber(self.editor.topViewLine());
        const selections = try self.editor.getSelections();
        defer self.editor.allocator.free(selections);
        const adjusted = self.state.?.adjustSelections(selections);
        const changed = try self.editor.view_lines.setHiddenAreas(self.state.?.hiddenRanges());
        if (changed) {
            // Port of the event emission in `ViewModelImpl.setHiddenAreas`.
            // `ViewLines.onFlushed` drops its rendered-line window and
            // `onLineMappingChanged` resets the decoration resolver.
            self.editor.emitViewEvent(.{ .ViewFlushed = .{} });
            self.editor.emitViewEvent(.{ .ViewLineMappingChanged = .{} });
            self.editor.emitViewEvent(.{ .ViewDecorationsChanged = view_events.ViewDecorationsChangedEvent.init(null) });
        }
        if (changed or adjusted) {
            try self.editor.updateSelections(selections);
        }
        if (changed) {
            const top_position = self.editor.viewPositionOfModelPosition(Position.init(top_model_line, 1));
            _ = self.editor.setTopViewLine(top_position.lineNumber);
        }
        if (adjusted) self.editor.ensureCursorVisible();
    }

    const folding_debounce_min_ms: i64 = 200;
    const folding_debounce_max_ms: i64 = 40_000;
    /// Content and language changes reset the folding model update deadline.
    pub fn triggerFoldingUpdate(self: *FoldingController, now_ms: i64) void {
        if (self.editor.folding_override == false) return;
        self.state.?.cancelPending();
        self.folding_dirty = true;
        self.folding_task.schedule(now_ms + self.folding_delay_ms);
    }

    fn onFoldingDeadline(context: *anyopaque, _: i64, _: bool) bool {
        const self: *FoldingController = @ptrCast(@alignCast(context));
        self.refreshFoldingIfDirty();
        return true;
    }

    pub fn refreshFoldingIfDirty(self: *FoldingController) void {
        if (!self.folding_dirty) return;
        self.refreshFolding() catch |err| {
            self.folding_dirty = false;
            self.editor.setMessage("folding failed: {s}", .{@errorName(err)});
        };
    }

    pub fn foldStateAtModelLine(self: *FoldingController, line: usize) FoldState {
        if (self.editor.folding_override == false) return .none;
        return self.state.?.foldStateAtLine(line);
    }

    /// Port of the folding-model access used by the sticky-scroll widget.
    pub fn foldingModel(self: *FoldingController) *FoldingModel {
        return self.state.?.folding_model;
    }

    /// Folding rules currently applied to this editor.
    pub fn foldingRules(self: *const FoldingController) FoldingRules {
        return self.state.?.rules;
    }

    /// Port of `RangesLimitReporter.limit`, which reads
    /// `EditorOption.foldingMaximumRegions` for the editor.
    pub fn maximumFoldingRegions(self: *const FoldingController) usize {
        return self.state.?.maximum_regions;
    }

    /// Port of the sticky-scroll fold-toggle path: toggle the region starting
    /// at a model line and update the projected view model.
    pub fn toggleFoldAtModelLine(self: *FoldingController, line: usize) !bool {
        self.refreshFoldingIfDirty();
        if (!self.state.?.toggleAtLine(line)) return false;
        try self.applyFoldingVisibility();
        return true;
    }

    /// Gutter fold control for a view line. Only the first output line of a
    /// wrapped model line owns the control.
    pub fn toggleFoldAtViewLine(self: *FoldingController, view_line: usize) !bool {
        self.refreshFoldingIfDirty();
        if (view_line < 1 or view_line > self.editor.viewLineCount()) return false;
        if (self.editor.outputLineIndex(view_line) != 0) return false;
        const line = self.editor.modelLineNumber(view_line);
        if (!self.state.?.toggleAtLine(line)) return false;
        try self.applyFoldingVisibility();
        return true;
    }

    pub fn foldAtCursor(self: *FoldingController) !void {
        try self.runFoldingAction(true, &.{});
    }

    pub fn unfoldAtCursor(self: *FoldingController) !void {
        try self.runFoldingAction(false, &.{});
    }

    pub fn toggleFoldAtCursor(self: *FoldingController) !void {
        self.refreshFoldingIfDirty();
        const lines = try self.selectedFoldLines();
        defer self.editor.allocator.free(lines);
        try self.foldingModel().toggleCollapseStateLevels(1, lines);
        try self.applyFoldingVisibility();
    }

    /// Adds collapsed user-defined folding ranges; used by the diff editor's
    /// hide-unchanged regions.
    pub fn addFoldingRanges(
        self: *FoldingController,
        ranges: []const FoldRange,
    ) !void {
        self.refreshFoldingIfDirty();
        try self.foldingModel().addManualRanges(ranges);
        try self.applyFoldingVisibility();
    }

    fn runFoldingAction(self: *FoldingController, collapse: bool, args: []const std.json.Value) !void {
        const core = @import("../../../browser/coreCommands.zig");
        const object = if (args.len == 0) null else core.commandObject(args) orelse return error.InvalidCommandArgument;
        var levels: ?usize = null;
        var direction: ?Direction = null;
        if (object) |options| {
            if (options.contains("levels")) levels = core.objectUsize(options, "levels") orelse return error.InvalidCommandArgument;
            if (options.contains("direction")) {
                const name = core.objectString(options, "direction") orelse return error.InvalidCommandArgument;
                direction = if (std.mem.eql(u8, name, "up")) .up else .down;
            }
        }
        const lines = try self.getLineNumbers(if (object) |options| options.get("selectionLines") else null);
        defer self.editor.allocator.free(lines);
        self.refreshFoldingIfDirty();
        const model = self.foldingModel();
        const count = @max(1, levels orelse 1);
        if (collapse and levels == null and direction == null) {
            try model.setCollapseStateUp(true, lines);
        } else if (direction == .up) {
            try model.setCollapseStateLevelsUp(collapse, count, lines);
        } else {
            try model.setCollapseStateLevelsDown(collapse, count, lines);
        }
        try self.applyFoldingVisibility();
    }

    // selectionLines are zero-based. An explicit empty array selects no
    // regions. An omitted array uses all current selection starts.
    fn getLineNumbers(self: *FoldingController, requested: ?std.json.Value) ![]usize {
        const value = requested orelse return self.selectedFoldLines();
        if (value != .array) return error.InvalidCommandArgument;
        const lines = try self.editor.allocator.alloc(usize, value.array.items.len);
        errdefer self.editor.allocator.free(lines);
        for (value.array.items, lines) |item, *line| {
            if (item != .integer) return error.InvalidCommandArgument;
            const index = std.math.cast(usize, item.integer) orelse return error.InvalidCommandArgument;
            line.* = index +| 1;
        }
        return lines;
    }

    pub fn createFoldingRangeFromSelection(self: *FoldingController) !void {
        self.refreshFoldingIfDirty();
        const selections = try self.editor.getModelSelections();
        defer self.editor.allocator.free(selections);
        try self.state.?.createManualRanges(selections);
        // FoldRangeFromSelectionAction selects each valid range's start; the
        // final valid selection is the one retained by ICodeEditor.setSelection.
        for (selections) |selection| {
            const end_line = selection.endLineNumber -| @as(usize, @intFromBool(selection.endColumn == 1));
            if (end_line > selection.startLineNumber) try self.editor.setPosition(Position.init(selection.startLineNumber, 1));
        }
        try self.applyFoldingVisibility();
    }

    pub fn removeManualFoldingRanges(self: *FoldingController) !void {
        const selections = try self.editor.getModelSelections();
        defer self.editor.allocator.free(selections);
        try self.state.?.removeManualRanges(selections);
        // Upstream calls `triggerFoldingModelChanged` after removing manual
        // ranges; recompute provider ranges so a manual range that shadowed a
        // provider range does not leave the region absent.
        try self.refreshFolding();
        try self.applyFoldingVisibility();
    }

    pub fn toggleFoldRecursively(self: *FoldingController) !void {
        self.refreshFoldingIfDirty();
        const lines = try self.selectedFoldLines();
        defer self.editor.allocator.free(lines);
        try self.foldingModel().toggleCollapseStateLevels(std.math.maxInt(usize), lines);
        try self.applyFoldingVisibility();
    }

    fn selectedFoldLines(self: *FoldingController) ![]usize {
        const selections = try self.editor.getModelSelections();
        defer self.editor.allocator.free(selections);
        const lines = try self.editor.allocator.alloc(usize, selections.len);
        for (selections, lines) |selection, *line| line.* = selection.startLineNumber;
        return lines;
    }

    pub fn foldAtLevel(self: *FoldingController, level: usize) !void {
        self.refreshFoldingIfDirty();
        const lines = try self.selectedFoldLines();
        defer self.editor.allocator.free(lines);
        try self.foldingModel().setCollapseStateAtLevel(level, true, lines);
        try self.applyFoldingVisibility();
    }

    pub fn foldAllExcept(self: *FoldingController, collapse: bool) !void {
        self.refreshFoldingIfDirty();
        const lines = try self.selectedFoldLines();
        defer self.editor.allocator.free(lines);
        try self.foldingModel().setCollapseStateForRest(collapse, lines);
        try self.applyFoldingVisibility();
    }

    pub const FoldNavigation = enum { parent, previous, next };

    pub fn gotoFold(self: *FoldingController, direction: FoldNavigation) !void {
        self.refreshFoldingIfDirty();
        const line = self.editor.getSelection().startLineNumber;
        const model = self.foldingModel();
        const target = switch (direction) {
            .parent => model.getParentFoldLine(line),
            .previous => model.getAdjacentFoldLine(line, true),
            .next => model.getAdjacentFoldLine(line, false),
        } orelse return;
        try self.editor.setCursorPosition(Position.init(target, 1));
    }

    pub fn toggleImportFold(self: *FoldingController) !void {
        self.refreshFoldingIfDirty();
        try self.foldingModel().toggleCollapseStateForType("imports");
        try self.applyFoldingVisibility();
        self.triggerFoldingUpdate(time.milliTimestamp(self.editor.clockIo()));
    }

    pub fn foldAllMarkerRegions(self: *FoldingController, collapse: bool) !void {
        self.refreshFoldingIfDirty();
        const model = self.foldingModel();
        if (model.regions) |*regions| {
            if (regions.hasTypes()) {
                try model.setCollapseStateForType("region", collapse);
            } else if (self.foldingRules().markers) |markers| {
                var indexes: std.ArrayList(usize) = .empty;
                defer indexes.deinit(self.editor.allocator);
                for (0..model.length()) |index| {
                    const region = model.getRegion(index) orelse continue;
                    if (region.isCollapsed == collapse) continue;
                    const content = try self.editor.model.getLineContent(region.startLineNumber);
                    defer content.deinit();
                    if (markers.start.search(content.items)) |matched| {
                        matched.deinit();
                        try indexes.append(self.editor.allocator, index);
                    }
                }
                model.setCollapsed(indexes.items, collapse);
            }
        }
        try self.applyFoldingVisibility();
    }

    pub fn foldAllBlockComments(self: *FoldingController) !void {
        self.refreshFoldingIfDirty();
        const model = self.foldingModel();
        if (model.regions) |*regions| {
            if (regions.hasTypes()) {
                try model.setCollapseStateForType("comment", true);
            } else if (self.editor.commentRule()) |rule| {
                if (rule.blockComment) |pair| {
                    var indexes: std.ArrayList(usize) = .empty;
                    defer indexes.deinit(self.editor.allocator);
                    for (0..model.length()) |index| {
                        const region = model.getRegion(index) orelse continue;
                        if (region.isCollapsed) continue;
                        const content = try self.editor.model.getLineContent(region.startLineNumber);
                        defer content.deinit();
                        if (std.mem.startsWith(u8, std.mem.trimStart(u8, content.items, " \t"), pair[0])) try indexes.append(self.editor.allocator, index);
                    }
                    model.setCollapsed(indexes.items, true);
                }
            }
        }
        try self.applyFoldingVisibility();
    }

    pub fn foldRecursivelyAtCursor(self: *FoldingController) !void {
        self.refreshFoldingIfDirty();
        const lines = try self.selectedFoldLines();
        defer self.editor.allocator.free(lines);
        try self.foldingModel().setCollapseStateLevelsDown(true, std.math.maxInt(usize), lines);
        try self.applyFoldingVisibility();
    }

    pub fn unfoldRecursivelyAtCursor(self: *FoldingController) !void {
        self.refreshFoldingIfDirty();
        const lines = try self.selectedFoldLines();
        defer self.editor.allocator.free(lines);
        try self.foldingModel().setCollapseStateLevelsDown(false, std.math.maxInt(usize), lines);
        try self.applyFoldingVisibility();
    }

    pub fn foldAll(self: *FoldingController) !void {
        self.refreshFoldingIfDirty();
        self.state.?.foldAll();
        try self.applyFoldingVisibility();
    }

    pub fn unfoldAll(self: *FoldingController) !void {
        self.refreshFoldingIfDirty();
        self.state.?.unfoldAll();
        try self.applyFoldingVisibility();
    }
};

fn editorAction(comptime name: []const u8) fn (ICodeEditor) anyerror!void {
    return struct {
        fn run(editor: ICodeEditor) !void {
            const controller = FoldingController.get(editor) orelse return;
            try @field(FoldingController, name)(controller);
        }
    }.run;
}

pub const shortcuts = [_]ActionEditor.ShortcutAction{
    ActionEditor.ShortcutAction.initWithKeybindings("editor.fold", editorAction("foldAtCursor"), &.{
        .{ .weight = @backingInt(bindings.KeybindingWeight.EditorContrib), .when = &text_focus, .bindings = .{ .primary = codes.KeyMod.CtrlCmd | codes.KeyMod.Shift | @backingInt(codes.KeyCode.BracketLeft) } },
    }),
    ActionEditor.ShortcutAction.initWithKeybindings("editor.unfold", editorAction("unfoldAtCursor"), &.{
        .{ .weight = @backingInt(bindings.KeybindingWeight.EditorContrib), .when = &text_focus, .bindings = .{ .primary = codes.KeyMod.CtrlCmd | codes.KeyMod.Shift | @backingInt(codes.KeyCode.BracketRight) } },
    }),
    ActionEditor.ShortcutAction.initWithKeybindings("editor.toggleFold", editorAction("toggleFoldAtCursor"), &.{
        .{ .weight = @backingInt(bindings.KeybindingWeight.EditorContrib), .when = &text_focus, .bindings = .{ .primary = codes.KeyChord(codes.KeyMod.CtrlCmd | @backingInt(codes.KeyCode.KeyK), codes.KeyMod.CtrlCmd | @backingInt(codes.KeyCode.KeyL)) } },
    }),
    ActionEditor.ShortcutAction.initWithKeybindings("editor.foldAll", editorAction("foldAll"), &.{
        .{ .weight = @backingInt(bindings.KeybindingWeight.EditorContrib), .when = &text_focus, .bindings = .{ .primary = codes.KeyChord(codes.KeyMod.CtrlCmd | @backingInt(codes.KeyCode.KeyK), codes.KeyMod.CtrlCmd | @backingInt(codes.KeyCode.Digit0)) } },
    }),
    ActionEditor.ShortcutAction.initWithKeybindings("editor.unfoldAll", editorAction("unfoldAll"), &.{
        .{ .weight = @backingInt(bindings.KeybindingWeight.EditorContrib), .when = &text_focus, .bindings = .{ .primary = codes.KeyChord(codes.KeyMod.CtrlCmd | @backingInt(codes.KeyCode.KeyK), codes.KeyMod.CtrlCmd | @backingInt(codes.KeyCode.KeyJ)) } },
    }),
    ActionEditor.ShortcutAction.initWithKeybindings("editor.foldRecursively", editorAction("foldRecursivelyAtCursor"), &.{
        .{ .weight = @backingInt(bindings.KeybindingWeight.EditorContrib), .when = &text_focus, .bindings = .{ .primary = codes.KeyChord(codes.KeyMod.CtrlCmd | @backingInt(codes.KeyCode.KeyK), codes.KeyMod.CtrlCmd | @backingInt(codes.KeyCode.BracketLeft)) } },
    }),
    ActionEditor.ShortcutAction.initWithKeybindings("editor.unfoldRecursively", editorAction("unfoldRecursivelyAtCursor"), &.{
        .{ .weight = @backingInt(bindings.KeybindingWeight.EditorContrib), .when = &text_focus, .bindings = .{ .primary = codes.KeyChord(codes.KeyMod.CtrlCmd | @backingInt(codes.KeyCode.KeyK), codes.KeyMod.CtrlCmd | @backingInt(codes.KeyCode.BracketRight)) } },
    }),
};
