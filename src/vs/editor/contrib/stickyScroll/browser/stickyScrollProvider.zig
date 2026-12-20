// Port of
// `src/vs/editor/contrib/stickyScroll/browser/stickyScrollProvider.ts`.
//
// Terminal adaptations:
// - a disposable request represents each asynchronous outline or syntax
//   folding computation; the controller supplies the debounce timer through
//   `setUpdateScheduler`;
// - candidate slices are owned by the caller and freed with the provider's
//   allocator;
// - hidden ranges come from the terminal projected view model.
//
// Candidate order matches upstream `StickyModelProvider`: `outlineModel` ->
// `foldingProviderModel` -> `indentationModel`. A provider that returns an
// empty-but-valid result stops the chain; only an absent/invalid result falls
// through. A later or canceled reply can never replace a newer model.

const std = @import("std");
const Allocator = std.mem.Allocator;

const Editor = @import("../../../browser/widget/codeEditor/codeEditorWidgetTerminal.zig").Editor;
const Range = @import("../../../common/core/range.zig").Range;
const Emitter = @import("../../../../base/common/event.zig").Emitter;
const sticky_element = @import("./stickyScrollElement.zig");
const StickyRange = sticky_element.StickyRange;
const StickyModel = sticky_element.StickyModel;
const sticky_model_provider = @import("./stickyScrollModelProvider.zig");
const StickyModelProvider = sticky_model_provider.StickyModelProvider;
const outline_mod = @import("../../documentSymbols/browser/outlineModel.zig");
const ModelProvider = sticky_model_provider.ModelProvider;
const syntax_range_provider = @import("../../folding/browser/syntaxRangeProvider.zig");
const SyntaxRangeProvider = syntax_range_provider.SyntaxRangeProvider;
const FoldingRegions = @import("../../folding/browser/foldingRanges.zig").FoldingRegions;
const languages = @import("../../../common/languages.zig");

/// Port of `StickyLineCandidate`.
pub const StickyLineCandidate = struct {
    start_line_number: usize,
    end_line_number: usize,
    /// Top of the sticky row, in cells, relative to the widget.
    top: usize,
    /// Height of the sticky row, in cells.
    height: usize,
};

/// Port of `IStickyLineCandidateProvider`.
pub const IStickyLineCandidateProvider = struct {
    context: *anyopaque,
    dispose: *const fn (context: *anyopaque) void,
    get_version_id: *const fn (context: *anyopaque) ?u32,
    update: *const fn (context: *anyopaque) anyerror!void,
    get_candidate_sticky_lines_intersecting: *const fn (
        context: *anyopaque,
        allocator: Allocator,
        range: StickyRange,
    ) anyerror![]StickyLineCandidate,

    pub fn disposeProvider(self: IStickyLineCandidateProvider) void {
        self.dispose(self.context);
    }
};

/// Port of `StickyLineCandidateProvider`.
pub const StickyLineCandidateProvider = struct {
    allocator: Allocator,
    editor: *Editor,
    model_provider: StickyModelProvider,
    model: ?*StickyModel = null,
    pending_outline: ?*outline_mod.OutlineRequest = null,
    pending_syntax: ?*SyntaxRangeProvider = null,
    version: u32 = 0,
    default_model: ModelProvider = .outline_model,
    on_did_change: Emitter(void),
    /// Monotonic update id. Every started update increments it; completions
    /// compare their captured id so an old reply is discarded.
    update_serial: u64 = 0,
    outline_serial: u64 = 0,
    syntax_serial: u64 = 0,
    fold_provider_listeners: std.ArrayList(ProviderListener) = .empty,
    update_scheduler: ?UpdateScheduler = null,

    const ProviderListener = struct { event: *Emitter(void), id: usize };

    /// The controller's debounced update entry point. Folding provider change
    /// events schedule through the same path as content changes.
    pub const UpdateScheduler = struct {
        context: *anyopaque,
        schedule: *const fn (*anyopaque) void,
    };

    pub fn init(allocator: Allocator, editor: *Editor) StickyLineCandidateProvider {
        return .{
            .allocator = allocator,
            .editor = editor,
            .model_provider = StickyModelProvider.init(allocator, editor),
            .on_did_change = Emitter(void).init(allocator),
        };
    }

    pub fn setUpdateScheduler(self: *StickyLineCandidateProvider, scheduler: ?UpdateScheduler) void {
        self.update_scheduler = scheduler;
    }

    pub fn reset(self: *StickyLineCandidateProvider) void {
        self.cancelPending();
        self.clearModel();
        self.version = 0;
        self.update_serial +%= 1;
    }

    /// Synchronously detach pending requests and provider change listeners when
    /// the language-feature registry changes, before an unregistered provider
    /// frees its emitter (matching upstream `StickyModelFromCandidateSyntaxFoldingProvider`).
    pub fn onProvidersChanged(self: *StickyLineCandidateProvider) void {
        self.cancelPending();
        self.update_serial +%= 1;
    }

    pub fn dispose(self: *StickyLineCandidateProvider) void {
        self.reset();
        self.model_provider.deinit();
        self.fold_provider_listeners.deinit(self.allocator);
        self.on_did_change.deinit();
    }

    pub fn interface(self: *StickyLineCandidateProvider) IStickyLineCandidateProvider {
        return .{
            .context = self,
            .dispose = disposeInterface,
            .get_version_id = getVersionIdInterface,
            .update = updateInterface,
            .get_candidate_sticky_lines_intersecting = getCandidatesInterface,
        };
    }

    fn disposeInterface(context: *anyopaque) void {
        const self: *StickyLineCandidateProvider = @ptrCast(@alignCast(context));
        self.dispose();
    }

    fn getVersionIdInterface(context: *anyopaque) ?u32 {
        const self: *StickyLineCandidateProvider = @ptrCast(@alignCast(context));
        return self.getVersionId();
    }

    fn updateInterface(context: *anyopaque) anyerror!void {
        const self: *StickyLineCandidateProvider = @ptrCast(@alignCast(context));
        return self.update();
    }

    fn getCandidatesInterface(
        context: *anyopaque,
        allocator: Allocator,
        range: StickyRange,
    ) anyerror![]StickyLineCandidate {
        const self: *StickyLineCandidateProvider = @ptrCast(@alignCast(context));
        return self.getCandidateStickyLinesIntersecting(allocator, range);
    }

    /// Version id of the currently cached sticky model.
    pub fn getVersionId(self: *const StickyLineCandidateProvider) ?u32 {
        return if (self.model) |model| model.version else null;
    }

    /// Cancel the previous update and start the candidate chain for the
    /// configured default model.
    pub fn update(self: *StickyLineCandidateProvider) !void {
        self.cancelPending();
        self.update_serial +%= 1;
        if (!self.editor.hasModel() or self.editor.model.isTooLargeForTokenization()) {
            self.clearModel();
            try self.on_did_change.fire({});
            return;
        }

        switch (self.default_model) {
            .outline_model => try self.startOutline(),
            .folding_provider_model => try self.startFoldingProvider(),
            .indentation_model => try self.publishIndentation(),
        }
    }

    fn startOutline(self: *StickyLineCandidateProvider) !void {
        if (self.editor.language_features) |features| {
            const providers = try features.document_symbol_provider.ordered(
                self.allocator,
                self.editor.model,
                false,
            );
            defer self.allocator.free(providers);
            if (providers.len > 0) {
                self.version = self.editor.model.getVersionId();
                self.outline_serial = self.update_serial;
                self.pending_outline = try outline_mod.OutlineRequest.start(
                    self.allocator,
                    self.editor.model,
                    providers,
                    self,
                    outlineReady,
                );
                return;
            }
        }

        // An absent document symbol provider is an invalid outline candidate.
        try self.startFoldingProvider();
    }

    fn outlineReady(context: *anyopaque, outline: *outline_mod.OutlineModel) void {
        const self: *StickyLineCandidateProvider = @ptrCast(@alignCast(context));
        self.pending_outline = null;
        defer outline.deinit();
        if (self.outline_serial != self.update_serial) return;
        if (!self.editor.hasModel() or self.version != self.editor.model.getVersionId()) return;
        if (outline.roots.len == 0) {
            self.startFoldingProvider() catch self.publishModel(null);
            return;
        }
        const preferred = if (self.model) |previous| previous.outline_provider_id else null;
        const next = self.model_provider.fromOutline(outline, preferred) catch {
            self.publishModel(null);
            return;
        };
        if (next == null) {
            self.startFoldingProvider() catch self.publishModel(null);
            return;
        }
        self.publishModel(next.?);
    }

    fn startFoldingProvider(self: *StickyLineCandidateProvider) !void {
        if (self.editor.language_features) |features| {
            const providers = try features.folding_range_provider.ordered(
                self.allocator,
                self.editor.model,
                false,
            );
            defer self.allocator.free(providers);
            if (providers.len > 0) {
                try self.listenFoldProviders(providers);
                const request = try SyntaxRangeProvider.init(
                    self.allocator,
                    self.editor.model,
                    (FoldingController.get(self.editor) orelse return).maximumFoldingRegions(),
                    .{ .context = self, .complete = syntaxReady },
                );
                self.pending_syntax = request;
                self.syntax_serial = self.update_serial;
                request.compute(providers) catch |err| {
                    if (self.pending_syntax == request) {
                        self.pending_syntax = null;
                        request.deinit();
                    }
                    self.unlistenFoldProviders();
                    return err;
                };
                return;
            }
        }

        // No folding provider registered: the syntax candidate is invalid.
        try self.publishIndentation();
    }

    fn syntaxReady(context: *anyopaque, result: anyerror!?FoldingRegions) void {
        const self: *StickyLineCandidateProvider = @ptrCast(@alignCast(context));
        const request = self.pending_syntax orelse return;
        self.pending_syntax = null;
        defer request.deinit();
        if (self.syntax_serial != self.update_serial) return;
        if (!self.editor.hasModel()) return;

        const regions_opt = result catch {
            // Upstream marks a candidate error as canceled: publish no sticky
            // model instead of falling through to a lower-priority provider.
            self.publishModel(null);
            return;
        };
        if (regions_opt == null) {
            // No provider answered: the candidate is invalid.
            self.publishIndentation() catch self.publishModel(null);
            return;
        }
        var regions = regions_opt.?;
        defer regions.deinit();
        const next = self.model_provider.modelFromFoldingRegions(&regions) catch {
            self.publishModel(null);
            return;
        };
        self.publishModel(next);
    }

    fn publishIndentation(self: *StickyLineCandidateProvider) !void {
        const next = try self.model_provider.modelFromIndentation(self.editor.model);
        self.publishModel(next);
    }

    fn publishModel(self: *StickyLineCandidateProvider, next: ?*StickyModel) void {
        self.clearModel();
        self.model = next;
        self.on_did_change.fire({}) catch {};
    }

    fn listenFoldProviders(self: *StickyLineCandidateProvider, providers: []const languages.FoldingRangeProvider) !void {
        self.unlistenFoldProviders();
        for (providers) |provider| {
            const event = provider.on_did_change orelse continue;
            const id = try event.listen(self, onFoldProviderChanged);
            errdefer event.unlisten(id);
            try self.fold_provider_listeners.append(self.allocator, .{ .event = event, .id = id });
        }
    }

    fn unlistenFoldProviders(self: *StickyLineCandidateProvider) void {
        for (self.fold_provider_listeners.items) |listener| listener.event.unlisten(listener.id);
        self.fold_provider_listeners.clearRetainingCapacity();
    }

    fn onFoldProviderChanged(_: void, self: *StickyLineCandidateProvider) !void {
        if (self.update_scheduler) |scheduler| {
            scheduler.schedule(scheduler.context);
        } else {
            try self.update();
        }
    }

    fn cancelPending(self: *StickyLineCandidateProvider) void {
        if (self.pending_outline) |request| request.cancel();
        self.pending_outline = null;
        if (self.pending_syntax) |request| request.deinit();
        self.pending_syntax = null;
        self.unlistenFoldProviders();
        self.syntax_serial = self.update_serial;
        self.outline_serial = self.update_serial;
    }

    fn clearModel(self: *StickyLineCandidateProvider) void {
        if (self.model) |model| model.deinit();
        self.model = null;
    }

    /// Port of `getCandidateStickyLinesIntersecting`.
    pub fn getCandidateStickyLinesIntersecting(
        self: *StickyLineCandidateProvider,
        allocator: Allocator,
        range: StickyRange,
    ) ![]StickyLineCandidate {
        const model = self.model orelse return try allocator.alloc(StickyLineCandidate, 0);
        const element = model.element orelse return try allocator.alloc(StickyLineCandidate, 0);

        var candidates: std.ArrayList(StickyLineCandidate) = .empty;
        errdefer candidates.deinit(allocator);
        try self.collectCandidates(allocator, range, element, &candidates, 0, 0, null);
        const filtered = try self.filterHiddenRanges(allocator, candidates.items);
        candidates.deinit(allocator);
        return filtered;
    }

    /// Port of `getCandidateStickyLinesIntersectingFromStickyModel`.
    fn collectCandidates(
        self: *StickyLineCandidateProvider,
        allocator: Allocator,
        range: StickyRange,
        outline_element: *sticky_element.StickyElement,
        result: *std.ArrayList(StickyLineCandidate),
        depth: usize,
        top: usize,
        last_start_line_number: ?usize,
    ) !void {
        if (outline_element.children.len == 0) return;

        const children = outline_element.children;
        const start_lines = try self.allocator.alloc(usize, children.len);
        defer self.allocator.free(start_lines);

        var start_line_count: usize = 0;
        for (children) |child| {
            if (child.range) |child_range| {
                start_lines[start_line_count] = child_range.start_line_number;
                start_line_count += 1;
            }
        }

        const lines = start_lines[0..start_line_count];
        const lower_bound = candidateIndex(lines, range.start_line_number);
        const upper_bound = candidateIndex(lines, range.end_line_number);

        var last_line = last_start_line_number;
        var index = lower_bound;
        while (index <= upper_bound) : (index += 1) {
            if (index >= children.len) break;
            const child = children[index];
            const child_range = child.range orelse continue;
            const start_line_number = child_range.start_line_number;
            const end_line_number = child_range.end_line_number;

            if (end_line_number > start_line_number + 1 and
                range.start_line_number <= end_line_number + 1 and
                start_line_number - 1 <= range.end_line_number and
                start_line_number != last_line and
                self.editor.model.isValidRange(Range.init(start_line_number, 1, end_line_number, 1)))
            {
                const height: usize = 1;
                try result.append(allocator, .{
                    .start_line_number = start_line_number,
                    .end_line_number = end_line_number - 1,
                    .top = top,
                    .height = height,
                });
                // Upstream records the last accepted child start line; siblings
                // sharing a start line must not both become candidates.
                last_line = start_line_number;
                try self.collectCandidates(
                    allocator,
                    range,
                    child,
                    result,
                    depth + 1,
                    top + height,
                    last_line,
                );
            }
        }
    }

    /// Port of `filterHiddenRanges`.
    fn filterHiddenRanges(
        self: *StickyLineCandidateProvider,
        allocator: Allocator,
        candidates: []const StickyLineCandidate,
    ) ![]StickyLineCandidate {
        const hidden_ranges = self.editor.view_lines.getHiddenAreas();
        if (hidden_ranges.len == 0) return allocator.dupe(StickyLineCandidate, candidates);

        var result: std.ArrayList(StickyLineCandidate) = .empty;
        errdefer result.deinit(allocator);
        for (candidates) |candidate| {
            var hidden = false;
            for (hidden_ranges) |hidden_range| {
                if (candidate.start_line_number >= hidden_range.startLineNumber and
                    candidate.end_line_number <= hidden_range.endLineNumber + 1)
                {
                    hidden = true;
                    break;
                }
            }
            if (!hidden) try result.append(allocator, candidate);
        }
        return result.toOwnedSlice(allocator);
    }

    /// Use an exact match or the preceding candidate, clamped to the first slot.
    fn candidateIndex(values: []const usize, target: usize) usize {
        var low: usize = 0;
        var high: usize = values.len;
        while (low < high) {
            const mid = low + (high - low) / 2;
            if (target < values[mid]) {
                high = mid;
            } else if (target > values[mid]) {
                low = mid + 1;
            } else {
                return mid;
            }
        }
        return low -| 1;
    }
};

const testing = std.testing;

test "sticky candidate lookup selects an exact or preceding start line" {
    const lookup = StickyLineCandidateProvider.candidateIndex;
    const values = [_]usize{ 2, 5, 9 };
    try testing.expectEqual(0, lookup(&.{}, 1));
    try testing.expectEqual(0, lookup(&values, 1));
    try testing.expectEqual(0, lookup(&values, 2));
    try testing.expectEqual(1, lookup(&values, 5));
    try testing.expectEqual(1, lookup(&values, 7));
    try testing.expectEqual(2, lookup(&values, 10));
}

const FoldingController = @import("../../folding/browser/folding.zig").FoldingController;
