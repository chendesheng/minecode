// Port of `src/vs/editor/contrib/hover/browser/markdownHoverParticipant.ts`.
//
// Terminal adaptation: hover contents are parsed by the pinned `markdown-zig`
// CommonMark + GFM package and rendered to `ui` nodes by
// `markdownTerminalRenderer.zig` instead of the DOM markdown renderer. Providers
// stream their results through the cancellable `getHover.zig` aggregation.
//
// Not ported, because the corresponding infrastructure does not exist in the
// TUI (documented in `README.md` and `docs/terminal-ui.md`):
//  * the accessible view and screen-reader announcements,
//  * hover images (this participant uses alt text).
const std = @import("std");
const support_sort = @import("../../../../../support/sort.zig");
const Allocator = std.mem.Allocator;
const ArrayList = std.ArrayList;

const ui = @import("ui");
const theme_mod = @import("../../../common/editorTheme.zig");
const theme_service = @import("../../../../platform/theme/common/themeService.zig");
const Theme = theme_service.IColorTheme;

const Range = @import("../../../common/core/range.zig").Range;
const ModelDecoration = @import("../../../common/model.zig").ModelDecoration;
const TextModel = @import("../../../common/model/textModel.zig").TextModel;
const languages = @import("../../../common/languages.zig");
const IMarkdownString = languages.IMarkdownString;
const Hover = languages.Hover;
const HoverProvider = languages.HoverProvider;
const cancellation = @import("../../../../base/common/cancellation.zig");
const CancellationToken = cancellation.CancellationToken;
const Disposable = cancellation.IDisposable;

const hoverTypes = @import("./hoverTypes.zig");
const HoverAnchor = hoverTypes.HoverAnchor;
const HoverAnchorType = hoverTypes.HoverAnchorType;
const HoverStartSource = hoverTypes.HoverStartSource;
const IHoverPart = hoverTypes.IHoverPart;
const IRenderedHoverPart = hoverTypes.IRenderedHoverPart;
const IEditorHoverParticipant = hoverTypes.IEditorHoverParticipant;
const IEditorHoverRenderContext = hoverTypes.IEditorHoverRenderContext;
const getHover = @import("./getHover.zig");
const markdown = @import("../../../common/markdown/markdownTerminalRenderer.zig");
const opener_mod = @import("../../../../platform/opener/common/opener.zig");
const std_uri = @import("../../../../base/common/stdUri.zig");
const URI = @import("../../../../base/common/uri.zig").URI;
const Opener = opener_mod.IOpenerService;

/// VS Code's defaults for `editor.stopRenderingLineAfter` and
/// `editor.maxTokenizationLineLength`. The TUI has no configuration service
/// yet, so the two long-line guards use the upstream defaults.
const stop_rendering_line_after: usize = 10000;
const max_tokenization_line_length: usize = 20000;

const long_line_warning = "Rendering paused for long line for performance reasons. This can be configured via `editor.stopRenderingLineAfter`. [Don't Show Again](command:editor.action.hideLongLineWarningHover)";
const long_tokenization_warning = "Tokenization is skipped for long lines for performance reasons. This can be configured via `editor.maxTokenizationLineLength`. [Don't Show Again](command:editor.action.hideLongLineWarningHover)";

const rule_color = ui.Color{ .r = 90, .g = 90, .b = 90 };

/// Port of `MarkdownHover`. The `IHoverPart`'s `data` points at this value.
const HoverSource = struct {
    provider: HoverProvider,
    hover: Hover,
    position: @import("../../../common/core/position.zig").Position,
    registration_time: ?u64 = null,
};

pub const MarkdownHover = struct {
    range: Range,
    contents: []const IMarkdownString,
    ordinal: usize,
    is_before_content: bool,
    source: ?HoverSource = null,
};

pub const MarkdownHoverParticipant = struct {
    allocator: Allocator,
    model: *TextModel,
    providers: []const HoverProvider,
    registry: ?*@import("../../../common/languageFeatureRegistry.zig").LanguageFeatureRegistry(HoverProvider) = null,
    hover_ordinal: i32 = 3,
    opener: ?Opener = null,
    show_long_line_warning: bool = true,
    /// Theme-resolved `textCodeBlock.background`. Null leaves fenced code
    /// transparent so the hover widget background shows through.
    code_background: ?ui.Color = null,
    /// Active color theme for raw HTML `var(--vscode-*)` values and `<kbd>`.
    theme: ?Theme = null,

    /// Payloads of the current computation (parts and copied markdown). Reset
    /// at the start of each async pass, which is the first pass of a cycle.
    parts_arena: std.heap.ArenaAllocator,
    /// Parsed markdown of the currently rendered hover.
    rendered_arena: std.heap.ArenaAllocator,
    rendered: []const IRenderedHoverPart = &.{},
    async_sink: ?@import("hoverOperation.zig").AsyncResultSink(IHoverPart) = null,
    async_anchor: Range = Range.init(1, 1, 1, 1),
    ongoing_verbosity: std.ArrayList(*VerbosityRequest) = .empty,

    pub fn init(allocator: Allocator, model: *TextModel, providers: []const HoverProvider) MarkdownHoverParticipant {
        return initWithRegistry(allocator, model, providers, null);
    }

    pub fn initWithRegistry(allocator: Allocator, model: *TextModel, providers: []const HoverProvider, registry: ?*@import("../../../common/languageFeatureRegistry.zig").LanguageFeatureRegistry(HoverProvider)) MarkdownHoverParticipant {
        return .{
            .allocator = allocator,
            .model = model,
            .providers = providers,
            .registry = registry,
            .parts_arena = std.heap.ArenaAllocator.init(allocator),
            .rendered_arena = std.heap.ArenaAllocator.init(allocator),
        };
    }

    pub fn setCodeBackground(self: *MarkdownHoverParticipant, background: ?ui.Color) void {
        self.code_background = background;
    }

    pub fn setTheme(self: *MarkdownHoverParticipant, theme: ?Theme) void {
        self.theme = theme;
    }

    pub fn deinit(self: *MarkdownHoverParticipant) void {
        self.cancelVerbosity();
        self.ongoing_verbosity.deinit(self.allocator);
        self.parts_arena.deinit();
        self.rendered_arena.deinit();
    }

    pub fn interface(self: *MarkdownHoverParticipant) IEditorHoverParticipant {
        return .{
            .context = self,
            .hover_ordinal = self.hover_ordinal,
            .compute_sync = computeSync,
            .compute_async = computeAsync,
            .request_async = requestAsync,
            .create_loading_message = createLoadingMessage,
            .render_hover_parts = renderHoverParts,
            .get_accessible_content = getAccessibleContent,
            .handle_hide = handleHide,
            .supports_verbosity = supportsVerbosity,
            .update_verbosity = updateVerbosity,
        };
    }

    fn createLoadingMessage(context: *anyopaque, anchor: *const HoverAnchor) ?IHoverPart {
        const self: *MarkdownHoverParticipant = @ptrCast(@alignCast(context));
        return self.createMarkdownHover(self.parts_arena.allocator(), anchor.getRange(), &.{"Loading..."}, false, 2000) catch null;
    }

    fn computeSync(
        context: *anyopaque,
        anchor: *const HoverAnchor,
        line_decorations: []const ModelDecoration,
        source: HoverStartSource,
    ) []const IHoverPart {
        _ = source;
        const self: *MarkdownHoverParticipant = @ptrCast(@alignCast(context));
        return self.computeSyncParts(anchor, line_decorations) catch &.{};
    }

    fn computeSyncParts(
        self: *MarkdownHoverParticipant,
        anchor: *const HoverAnchor,
        line_decorations: []const ModelDecoration,
    ) ![]const IHoverPart {
        if (anchor.getType() != .range) return &.{};

        const allocator = self.parts_arena.allocator();
        var result: std.ArrayList(IHoverPart) = .empty;

        const anchor_range = anchor.getRange();
        const line_number = anchor_range.startLineNumber;
        if (line_number > self.model.getLineCount()) return &.{};
        const max_column = self.model.getLineMaxColumn(line_number);
        const line_length = self.model.getLineLength(line_number);

        var index: usize = 1000;
        var stop_rendering_message = false;
        if (line_length > stop_rendering_line_after and anchor_range.startColumn >= stop_rendering_line_after) {
            stop_rendering_message = true;
            if (self.show_long_line_warning) {
                try result.append(allocator, try self.createMarkdownHover(
                    allocator,
                    anchor_range,
                    &.{long_line_warning},
                    false,
                    index,
                ));
                index += 1;
            }
        }
        if (!stop_rendering_message and line_length >= max_tokenization_line_length) {
            if (self.show_long_line_warning) {
                try result.append(allocator, try self.createMarkdownHover(
                    allocator,
                    anchor_range,
                    &.{long_tokenization_warning},
                    false,
                    index,
                ));
                index += 1;
            }
        }

        var is_before_content = false;
        for (line_decorations) |decoration| {
            const start_column = if (decoration.range.startLineNumber == line_number) decoration.range.startColumn else 1;
            const end_column = if (decoration.range.endLineNumber == line_number) decoration.range.endColumn else max_column;

            const hover_message = decoration.options.hoverMessage orelse continue;
            if (isEmptyMarkdownString(hover_message)) continue;

            if (decoration.options.beforeContentClassName != null) {
                is_before_content = true;
            }

            const range = Range.init(anchor_range.startLineNumber, start_column, anchor_range.startLineNumber, end_column);
            try result.append(allocator, try self.createMarkdownHover(
                allocator,
                range,
                &.{hover_message},
                is_before_content,
                index,
            ));
            index += 1;
        }

        return try result.toOwnedSlice(self.parts_arena.allocator());
    }

    fn requestAsync(context: *anyopaque, anchor: *const HoverAnchor, _: []const ModelDecoration, _: HoverStartSource, token: CancellationToken, sink: @import("hoverOperation.zig").AsyncResultSink(IHoverPart)) !?@import("../../../../base/common/lifecycle.zig").IDisposable {
        const self: *MarkdownHoverParticipant = @ptrCast(@alignCast(context));
        if (anchor.getType() != .range) {
            sink.complete(sink.context);
            return null;
        }
        self.async_sink = sink;
        self.async_anchor = anchor.getRange();
        const source: getHover.ProviderSource = if (self.registry) |registry| .{ .registry = registry } else .{ .providers = self.providers };
        return getHover.requestHoverProviderResults(self.allocator, source, self.model, self.async_anchor.getStartPosition(), token, null, false, .{ .context = self, .emit = onProviderResult, .complete = onProvidersComplete });
    }

    fn onProviderResult(context: *anyopaque, item: getHover.HoverProviderResult) void {
        const self: *MarkdownHoverParticipant = @ptrCast(@alignCast(context));
        const sink = self.async_sink orelse return;
        if (isEmptyHover(item.hover)) return;
        const part = self.createMarkdownHoverFromHover(self.parts_arena.allocator(), item.hover.range orelse self.async_anchor, item, self.async_anchor.getStartPosition(), false) catch return;
        sink.emit(sink.context, &.{part});
    }

    fn onProvidersComplete(context: *anyopaque) void {
        const self: *MarkdownHoverParticipant = @ptrCast(@alignCast(context));
        const sink = self.async_sink orelse return;
        self.async_sink = null;
        sink.complete(sink.context);
    }

    fn computeAsync(
        context: *anyopaque,
        anchor: *const HoverAnchor,
        line_decorations: []const ModelDecoration,
        source: HoverStartSource,
        token: CancellationToken,
    ) []const IHoverPart {
        const self: *MarkdownHoverParticipant = @ptrCast(@alignCast(context));
        _ = line_decorations;
        _ = source;
        return self.computeAsyncParts(anchor, token) catch &.{};
    }

    fn computeAsyncParts(
        self: *MarkdownHoverParticipant,
        anchor: *const HoverAnchor,
        token: CancellationToken,
    ) ![]const IHoverPart {
        // The arena is not reset per computation: a visible result may be
        // filtered and re-rendered while a new computation is in flight, and
        // its part payloads must stay valid until the hover is hidden.
        if (anchor.getType() != .range) return &.{};
        const providers = if (self.registry) |registry|
            registry.ordered(self.parts_arena.allocator(), self.model, false) catch &.{}
        else
            self.providers;
        if (providers.len == 0) return &.{};

        const anchor_range = anchor.getRange();
        const position = anchor_range.getStartPosition();
        const results = try getHover.getHoverProviderResults(
            self.parts_arena.allocator(),
            providers,
            self.model,
            position,
            token,
            null,
        );

        var result: std.ArrayList(IHoverPart) = .empty;
        for (results) |item| {
            if (isEmptyHover(item.hover)) continue;
            const range = item.hover.range orelse anchor_range;
            try result.append(self.parts_arena.allocator(), try self.createMarkdownHoverFromHover(
                self.parts_arena.allocator(),
                range,
                item,
                position,
                false,
            ));
        }
        return try result.toOwnedSlice(self.parts_arena.allocator());
    }

    pub fn createMarkdownHover(
        self: *MarkdownHoverParticipant,
        allocator: Allocator,
        range: Range,
        contents: []const []const u8,
        is_before_content: bool,
        ordinal: usize,
    ) !IHoverPart {
        return self.createMarkdownHoverWithTrust(allocator, range, contents, is_before_content, ordinal, false);
    }

    pub fn createMarkdownHoverWithTrust(
        self: *MarkdownHoverParticipant,
        allocator: Allocator,
        range: Range,
        contents: []const []const u8,
        is_before_content: bool,
        ordinal: usize,
        is_trusted: bool,
    ) !IHoverPart {
        const hover = try allocator.create(MarkdownHover);
        const markdown_strings = try allocator.alloc(IMarkdownString, contents.len);
        for (contents, 0..) |content, index| {
            markdown_strings[index] = .{ .value = try allocator.dupe(u8, content), .is_trusted = if (is_trusted) true else null };
        }
        hover.* = .{
            .range = range,
            .contents = markdown_strings,
            .ordinal = ordinal,
            .is_before_content = is_before_content,
        };
        return .{
            .owner = self,
            .range = range,
            .is_before_content = is_before_content,
            .data = hover,
            .is_valid_for_hover_anchor = isValidForHoverAnchor,
        };
    }

    fn createMarkdownHoverFromHover(
        self: *MarkdownHoverParticipant,
        allocator: Allocator,
        range: Range,
        item: getHover.HoverProviderResult,
        position: @import("../../../common/core/position.zig").Position,
        is_before_content: bool,
    ) !IHoverPart {
        const hover = item.hover;
        const markdown_hover = try allocator.create(MarkdownHover);
        const markdown_strings = try allocator.alloc(IMarkdownString, hover.contents.len);
        for (hover.contents, 0..) |content, index| {
            markdown_strings[index] = .{
                .value = try allocator.dupe(u8, content.value),
                .is_trusted = content.is_trusted,
                .support_theme_icons = content.support_theme_icons,
                .support_html = content.support_html,
            };
        }
        markdown_hover.* = .{
            .range = range,
            .contents = markdown_strings,
            .ordinal = item.ordinal,
            .is_before_content = is_before_content,
            .source = .{ .provider = item.provider, .hover = hover, .position = position, .registration_time = item.registration_time },
        };
        markdown_hover.source.?.hover.contents = markdown_strings;
        return .{
            .owner = self,
            .range = range,
            .is_before_content = is_before_content,
            .data = markdown_hover,
            .is_valid_for_hover_anchor = isValidForHoverAnchor,
        };
    }

    fn isValidForHoverAnchor(part: *const IHoverPart, anchor: *const HoverAnchor) bool {
        // Only the range is needed; `part.data` may already belong to an older
        // computation by the time the wrapper filters an adopted hover.
        if (anchor.getType() != .range) return false;
        const anchor_range = anchor.getRange();
        return part.range.startColumn <= anchor_range.startColumn and
            part.range.endColumn >= anchor_range.endColumn;
    }

    fn renderHoverParts(
        context: *anyopaque,
        render_context: *const IEditorHoverRenderContext,
        hover_parts: []const IHoverPart,
    ) ![]const IRenderedHoverPart {
        const self: *MarkdownHoverParticipant = @ptrCast(@alignCast(context));
        // A newly adopted or computed result disposes obsolete per-part
        // verbosity work, but keeps a request for a part that survived filtering.
        var request_index = self.ongoing_verbosity.items.len;
        while (request_index > 0) {
            request_index -= 1;
            const request = self.ongoing_verbosity.items[request_index];
            var retained = false;
            for (hover_parts) |part| if (part.data == request.old_part.data and part.owner == request.old_part.owner) {
                retained = true;
                break;
            };
            if (!retained) request.cancel();
        }
        _ = self.rendered_arena.reset(.retain_capacity);
        const allocator = self.rendered_arena.allocator();

        const sorted = try allocator.dupe(IHoverPart, hover_parts);
        support_sort.stable(IHoverPart, sorted, {}, lessThanOrdinal);

        var rendered: std.ArrayList(IRenderedHoverPart) = .empty;
        errdefer rendered.deinit(allocator);
        for (sorted) |part| {
            const hover: *const MarkdownHover = @ptrCast(@alignCast(part.data orelse continue));
            var contents: ArrayList(markdown.Content) = .empty;
            for (hover.contents) |content| {
                if (isEmptyMarkdownString(content.value)) continue;
                try contents.append(allocator, try markdown.parseWithOptions(allocator, self.model.clockIo(), content.value, .{
                    .code_fence_fallback_language = self.model.getLanguageId(),
                    .code_background = self.code_background,
                    .hover_link_labels_only = true,
                    .is_trusted = content.is_trusted orelse false,
                    .theme_color = if (self.theme != null) .{ .context = self, .get = resolveHoverColor } else null,
                }));
            }
            if (contents.items.len == 0) continue;

            const state = try allocator.create(RenderedMarkdownHover);
            state.* = .{
                .hover_part = part,
                .contents = try contents.toOwnedSlice(allocator),
                .allocator = self.allocator,
                .opener = self.opener,
                .on_toggle = .{ .context = render_context.context, .changed = render_context.on_contents_changed },
            };
            state.accessible = try accessibleText(allocator, state.contents);

            try rendered.append(allocator, .{
                .hover_part = part,
                .context = state,
                .measure = measureRenderedMarkdown,
                .height = heightRenderedMarkdown,
                .build = buildRenderedMarkdown,
                .accessible_content = state.accessible,
                .can_increase_verbosity = supportsVerbosity(self, part, .Increase),
                .can_decrease_verbosity = supportsVerbosity(self, part, .Decrease),
            });
        }
        self.rendered = try rendered.toOwnedSlice(allocator);
        return self.rendered;
    }

    fn sourceIsRegistered(self: *MarkdownHoverParticipant, source: HoverSource) bool {
        if (source.registration_time) |identity| return if (self.registry) |registry| registry.hasRegistration(identity) else false;
        return true;
    }

    fn supportsVerbosity(context: *anyopaque, part: IHoverPart, action: hoverTypes.HoverVerbosityAction) bool {
        const self: *MarkdownHoverParticipant = @ptrCast(@alignCast(context));
        const payload: *const MarkdownHover = @ptrCast(@alignCast(part.data orelse return false));
        const source = payload.source orelse return false;
        if (!self.sourceIsRegistered(source)) return false;
        return switch (action) {
            .Increase => source.hover.can_increase_verbosity orelse false,
            .Decrease => source.hover.can_decrease_verbosity orelse false,
        };
    }

    const VerbosityRequest = struct {
        owner: *MarkdownHoverParticipant,
        arena: std.heap.ArenaAllocator,
        source: HoverSource,
        old_part: IHoverPart,
        delta: i32,
        token: cancellation.CancellationTokenSource,
        listener: hoverTypes.HoverVerbosityListener,
        focus: bool,
        pending: ?Disposable = null,
        starting: bool = true,
        completed: bool = false,
        canceled: bool = false,

        fn ready(context: *anyopaque, result: anyerror!?Hover) void {
            const self: *VerbosityRequest = @ptrCast(@alignCast(context));
            if (self.completed or self.canceled) return;
            self.completed = true;
            self.pending = null;
            self.unlink();
            if (result catch null) |hover| {
                const payload: *const MarkdownHover = @ptrCast(@alignCast(self.old_part.data.?));
                if (self.owner.createMarkdownHoverFromHover(self.owner.parts_arena.allocator(), payload.range, .{ .provider = self.source.provider, .hover = hover, .ordinal = payload.ordinal, .registration_time = self.source.registration_time }, self.source.position, payload.is_before_content)) |updated| {
                    self.listener.complete(self.listener.context, self.old_part, updated, self.focus);
                } else |_| {}
            }
            if (!self.starting) self.dispose();
        }

        fn start(self: *VerbosityRequest) void {
            const source = self.source;
            const ctx: languages.HoverContext = .{ .verbosity_request = .{ .verbosity_delta = self.delta, .previous_hover = source.hover } };
            const token = self.token.token() catch {
                self.dispose();
                return;
            };
            if (source.provider.request_hover) |request| {
                const pending = request(source.provider.context, self.arena.allocator(), self.owner.model.interface(), source.position, token, &ctx, .{ .context = self, .complete = ready }) catch |err| blk: {
                    ready(self, err);
                    break :blk null;
                };
                if (self.canceled) {
                    if (pending) |handle| handle.dispose();
                } else if (!self.completed) {
                    self.pending = pending;
                    if (pending == null) ready(self, null);
                }
            } else ready(self, source.provider.provide_hover(source.provider.context, self.owner.model.interface(), source.position, token, &ctx));
            self.starting = false;
            if (self.completed or self.canceled) self.dispose();
        }

        fn cancel(self: *VerbosityRequest) void {
            self.canceled = true;
            self.unlink();
            self.token.cancel();
            if (self.pending) |pending| pending.dispose();
            self.pending = null;
            if (!self.starting) self.dispose();
        }

        fn unlink(self: *VerbosityRequest) void {
            const owner = self.owner;
            for (owner.ongoing_verbosity.items, 0..) |candidate, index| {
                if (candidate != self) continue;
                _ = owner.ongoing_verbosity.swapRemove(index);
                break;
            }
        }

        fn dispose(self: *VerbosityRequest) void {
            self.unlink();
            self.token.deinit();
            self.arena.deinit();
            self.owner.allocator.destroy(self);
        }
    };

    fn updateVerbosity(context: *anyopaque, part: IHoverPart, action: hoverTypes.HoverVerbosityAction, focus: bool, listener: hoverTypes.HoverVerbosityListener) !void {
        const self: *MarkdownHoverParticipant = @ptrCast(@alignCast(context));
        if (!supportsVerbosity(context, part, action)) return;
        const payload: *const MarkdownHover = @ptrCast(@alignCast(part.data.?));
        const source = payload.source.?;
        var delta: i32 = if (action == .Increase) 1 else -1;
        for (self.ongoing_verbosity.items) |request| {
            if (request.source.provider.context != source.provider.context) continue;
            delta += request.delta;
            request.cancel();
            break;
        }
        const request = try self.allocator.create(VerbosityRequest);
        errdefer self.allocator.destroy(request);
        var token = try cancellation.CancellationTokenSource.init(self.allocator);
        errdefer token.deinit();
        request.* = .{ .owner = self, .source = source, .old_part = part, .delta = delta, .token = token, .arena = .init(self.allocator), .focus = focus, .listener = listener };
        try self.ongoing_verbosity.append(self.allocator, request);
        request.start();
    }

    fn cancelVerbosity(self: *MarkdownHoverParticipant) void {
        while (self.ongoing_verbosity.items.len > 0) self.ongoing_verbosity.items[self.ongoing_verbosity.items.len - 1].cancel();
    }

    fn handleHide(context: *anyopaque) void {
        const self: *MarkdownHoverParticipant = @ptrCast(@alignCast(context));
        self.cancelVerbosity();
        _ = self.parts_arena.reset(.retain_capacity);
        _ = self.rendered_arena.reset(.retain_capacity);
        self.rendered = &.{};
    }

    fn getAccessibleContent(context: *anyopaque, hover_part: *const IHoverPart) []const u8 {
        const self: *MarkdownHoverParticipant = @ptrCast(@alignCast(context));
        for (self.rendered) |rendered| {
            if (rendered.hover_part.range.equalsRange(hover_part.range)) {
                return rendered.accessible_content;
            }
        }
        return "";
    }
};

const RenderedMarkdownHover = struct {
    hover_part: IHoverPart,
    contents: []markdown.Content,
    allocator: Allocator,
    accessible: []const u8 = "",
    opener: ?Opener = null,
    on_toggle: markdown.Dom.Toggle,
};

fn lessThanOrdinal(_: void, left: IHoverPart, right: IHoverPart) bool {
    const left_hover: *const MarkdownHover = @ptrCast(@alignCast(left.data orelse return false));
    const right_hover: *const MarkdownHover = @ptrCast(@alignCast(right.data orelse return true));
    return left_hover.ordinal < right_hover.ordinal;
}

fn measureRenderedMarkdown(context: *const anyopaque, max_width: usize) usize {
    const state: *const RenderedMarkdownHover = @ptrCast(@alignCast(context));
    return measureMarkdownContents(state.contents, max_width);
}

pub fn measureMarkdownContents(contents: []const markdown.Content, max_width: usize) usize {
    var width: usize = 1;
    for (contents) |content| width = @max(width, @min(content.maxLineWidth(), max_width));
    return width;
}

fn heightRenderedMarkdown(context: *const anyopaque, width: usize) usize {
    const state: *const RenderedMarkdownHover = @ptrCast(@alignCast(context));
    return heightMarkdownContents(state.allocator, state.contents, width);
}

pub fn heightMarkdownContents(allocator: Allocator, contents: []const markdown.Content, width: usize) usize {
    var rows: usize = 0;
    for (contents, 0..) |content, content_index| {
        if (content_index > 0) rows += 1;
        for (content.lines) |line| {
            if (!line.visible()) continue;
            if (line.rule or line.no_wrap) {
                rows += 1;
                continue;
            }
            var scratch = std.heap.ArenaAllocator.init(allocator);
            defer scratch.deinit();
            const wrapped = markdown.wrapLine(scratch.allocator(), line, width) catch {
                rows += 1;
                continue;
            };
            rows += wrapped.len;
        }
    }
    return @max(rows, 1);
}

fn buildRenderedMarkdown(
    context: *const anyopaque,
    doc: *ui.Document,
    parent: *ui.Node,
    width: usize,
    top: usize,
) !usize {
    const state: *const RenderedMarkdownHover = @ptrCast(@alignCast(context));
    return buildMarkdownContentsWithLinks(state.contents, doc, parent, width, top, state.opener, state.on_toggle);
}

pub fn buildMarkdownContents(contents: []const markdown.Content, doc: *ui.Document, parent: *ui.Node, width: usize, top: usize) !usize {
    return buildMarkdownContentsWithLinks(contents, doc, parent, width, top, null, null);
}

pub fn buildMarkdownContentsWithLinks(contents: []const markdown.Content, doc: *ui.Document, parent: *ui.Node, width: usize, top: usize, opener: ?Opener, on_toggle: ?markdown.Dom.Toggle) !usize {
    var scratch = std.heap.ArenaAllocator.init(doc.allocator);
    defer scratch.deinit();
    const allocator = scratch.allocator();

    var row = top;
    var links: LinkRenderer = .{ .opener = opener };
    for (contents, 0..) |content, content_index| {
        if (content_index > 0) row += 1; // blank separator between hover rows
        var renderer: markdown.Dom = .{ .on_toggle = on_toggle };
        for (content.lines) |line| {
            if (!line.visible()) continue;
            links.previous_target = null;
            var joins: std.ArrayList(ui.text_selection.Join) = .empty;
            const rows: []const []const markdown.Span = if (line.rule or line.no_wrap)
                &.{line.spans}
            else
                try markdown.wrapLineWithJoins(allocator, line, width, &joins);
            for (rows, 0..) |wrapped, index| {
                const spans = if (index == 0) wrapped else try std.mem.concat(allocator, markdown.Span, &.{ line.continuation, wrapped });
                const mounted = try renderer.mount(parent, line, spans, rowStyle(row, line), rule_color);
                row += 1;
                if (line.rule) continue;
                try mounted.markSelectable(spans, .{
                    .join = if (index < joins.items.len) joins.items[index] else .newline,
                    .synthetic_prefix = if (index == 0) 0 else line.indent,
                });
                links.node = null;
                var inlines: markdown.Mounted.Inlines = .{};
                for (mounted.spans) |span| {
                    const dest = try inlines.destination(mounted, span) orelse continue;
                    if (links.node != null and links.node.?.parent != dest) links.node = null;
                    try links.append(doc, dest, span);
                }
            }
        }
    }
    return row - top;
}

// Like the browser markdown renderer, link labels carry their destination
// independently of text layout. The terminal uses a focusable anchor,
// with a single keyboard stop for a link that wraps onto multiple rows.
const LinkRenderer = struct {
    opener: ?Opener,
    previous_target: ?[]const u8 = null,
    node: ?*ui.Node = null,
    index: usize = 0,

    fn append(self: *LinkRenderer, doc: *ui.Document, row: *ui.Node, span: markdown.Span) !void {
        if (span.text.len == 0 and span.role != .break_) return;
        if (self.opener) |opener| if (span.link) |target| {
            // Hover parsing only attaches link metadata to actionable links,
            // so a command target here has already passed the trust check.
            if (markdown.isActionableHoverLink(target, true)) {
                const same = if (self.previous_target) |last| std.mem.eql(u8, last, target) else false;
                if (!same or self.node == null) {
                    if (!same) self.index += 1;
                    const link = try doc.createElement(.a);
                    try link.setAttribute("href", target);
                    var buffer: [32]u8 = undefined;
                    try link.setAttribute("data-markdown-hover-link", try std.fmt.bufPrint(&buffer, "{d}", .{self.index}));
                    try link.setStyle(.{ .pointer = .pointer });
                    link.setFocusable(!same);
                    const arena = doc.arena.allocator();
                    const action = try arena.create(OpenMarkdownLink);
                    action.* = .{ .opener = opener, .target = try arena.dupe(u8, target) };
                    try link.addEventListener(.{ .context = action, .click = OpenMarkdownLink.click, .key_down = OpenMarkdownLink.key });
                    _ = try row.appendChild(link);
                    self.node = link;
                }
                _ = try self.node.?.appendChild(try span.createContent(doc));
                self.previous_target = target;
                return;
            }
        };
        _ = try row.appendChild(try span.createNode(doc));
        self.previous_target = null;
        self.node = null;
    }
};

const OpenMarkdownLink = struct {
    opener: Opener,
    target: []const u8,

    fn click(context: ?*anyopaque, event: *ui.MouseEvent) void {
        const self: *OpenMarkdownLink = @ptrCast(@alignCast(context orelse return));
        event.preventDefault();
        event.stopPropagation();
        self.open(event.target orelse return);
    }

    fn key(context: ?*anyopaque, event: *ui.KeyEvent) void {
        if (event.key != .enter and !(event.key == .char and event.key.char == ' ')) return;
        const self: *OpenMarkdownLink = @ptrCast(@alignCast(context orelse return));
        event.preventDefault();
        event.stopPropagation();
        self.open(event.target orelse return);
    }

    fn open(self: *const OpenMarkdownLink, node: *ui.Node) void {
        const command_prefix = "command:";
        if (self.target.len >= command_prefix.len and std.ascii.eqlIgnoreCase(self.target[0..command_prefix.len], command_prefix)) {
            self.opener.openUrl(self.target, .{ .allow_commands = true }) catch {};
            return;
        }
        var parsed = URI.parse(node.ownerDocument().allocator, self.target, true) catch return;
        defer parsed.deinit();
        const resource: std_uri.Components = .{
            .scheme = parsed.scheme,
            .authority = parsed.authority,
            .path = parsed.path,
            .query = parsed.query,
            .fragment = parsed.fragment,
        };
        if (std.mem.eql(u8, resource.scheme, "file")) {
            const extracted = opener_mod.extractSelection(resource);
            self.opener.open(extracted.resource, extracted.selection);
        } else self.opener.open(resource, null);
    }
};

fn rowStyle(row: usize, line: markdown.Line) ui.Style {
    return .{
        .position = .absolute,
        .left = .{ .cells = 0 },
        .top = .{ .cells = @floatFromInt(row) },
        .width = .{ .percent = 100 },
        .height = .{ .cells = 1 },
        .white_space = .pre,
        .overflow = .hidden,
        .text_align = line.text_align,
        .background = line.background,
    };
}

fn resolveHoverColor(context: *anyopaque, id: []const u8) ?ui.Color {
    const participant: *MarkdownHoverParticipant = @ptrCast(@alignCast(context));
    const theme = participant.theme orelse return null;
    return theme_mod.optionalColor(theme, id);
}

fn accessibleText(allocator: Allocator, contents: []const markdown.Content) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (contents, 0..) |content, content_index| {
        if (content_index > 0) try out.append(allocator, '\n');
        for (content.lines) |line| {
            if (line.rule) {
                try out.appendSlice(allocator, "---");
            } else {
                for (line.spans) |span| try out.appendSlice(allocator, span.text);
            }
            try out.append(allocator, '\n');
        }
    }
    return try out.toOwnedSlice(allocator);
}

fn isEmptyMarkdownString(value: []const u8) bool {
    return std.mem.trim(u8, value, " \t\r\n").len == 0;
}

fn isEmptyHover(hover: Hover) bool {
    for (hover.contents) |content| {
        if (!isEmptyMarkdownString(content.value)) return false;
    }
    return true;
}

test "markdown hover: rows carry HTML alignment and background" {
    const testing = std.testing;
    var window = try ui.Window.init(testing.allocator, .{ .cols = 24, .rows = 2 });
    defer window.deinit();
    const doc = window.document();
    const parent = try doc.createElement(.div);
    const line = markdown.Line{ .text_align = .center, .background = .{ .r = 1, .g = 2, .b = 3 } };
    var renderer: markdown.Dom = .{};
    const row = (try renderer.mount(parent, line, &.{}, rowStyle(0, line), rule_color)).outer;
    try testing.expectEqual(ui.TextAlign.center, row.style().text_align.?);
    try testing.expectEqual(ui.Color{ .r = 1, .g = 2, .b = 3 }, row.style().background.?);
}

test "markdown hover: ordered and nested list items own their rows" {
    const testing = std.testing;
    var content = try markdown.parse(testing.allocator, testing.io, "9. first\n   - nested\n10. second");
    defer content.deinit();
    var window = try ui.Window.init(testing.allocator, .{ .cols = 24, .rows = 5 });
    defer window.deinit();
    const doc = window.document();
    const parent = try doc.createElement(.div);
    _ = try buildMarkdownContents(&.{content}, doc, parent, 24, 0);
    const ol = parent.firstChild().?;
    try testing.expect(ol.tag() == .ol);
    try testing.expectEqualStrings("9", ol.getAttribute("start").?);
    const first = ol.firstChild().?;
    try testing.expect(first.tag() == .li);
    const nested = first.firstChild().?.nextSibling().?;
    try testing.expect(nested.tag() == .ul);
    try testing.expect(nested.firstChild().?.tag() == .li);
    const second = first.nextSibling().?;
    try testing.expect(second.tag() == .li);
    try testing.expectEqualStrings("10", second.getAttribute("value").?);
}

fn descendant(node: *ui.Node, tag: ui.dom.Tag) ?*ui.Node {
    var child = node.firstChild();
    while (child) |current| : (child = current.nextSibling()) {
        if (current.isTag(tag)) return current;
        if (descendant(current, tag)) |match| return match;
    }
    return null;
}

test "markdown hover: generated table columns are selectable without becoming DOM text" {
    const t = std.testing;
    var content = try markdown.parseWithOptions(t.allocator, t.io,
        \\| Name | Value |
        \\| --- | ---: |
        \\| [alpha](https://example.org) | 32 |
    , .{ .hover_link_labels_only = true });
    defer content.deinit();
    var window = try ui.Window.init(t.allocator, .{ .cols = 32, .rows = 6 });
    defer window.deinit();
    const doc = window.document();
    const root = try doc.createElement(.div);
    doc.setRoot(root);
    try root.setStyle(.{ .user_select = .text });
    try t.expectEqual(5, try buildMarkdownContents(&.{content}, doc, root, 32, 0));
    try window.paintFrame();
    const table = descendant(root, .table).?;
    const header = descendant(table, .thead).?.firstChild().?;
    try t.expect(header.isTag(.tr) and header.firstChild().?.isTag(.th));
    const body = descendant(table, .tbody).?.firstChild().?;
    try t.expect(body.isTag(.tr) and body.firstChild().?.isTag(.td));
    try t.expectEqualStrings("https://example.org", descendant(body, .a).?.getAttribute("href").?);
    const raw = try table.textContentAlloc(t.allocator);
    defer t.allocator.free(raw);
    try t.expectEqualStrings("NameValuealpha32", raw);
    const grid = window.grid();
    try t.expectEqual(@as(u32, '│'), grid.cluster[grid.index(0, 3)]);
    try t.expectEqual(@as(u32, 'a'), grid.cluster[grid.index(2, 3)]);
    try t.expectEqual(@as(u32, '│'), grid.cluster[grid.index(8, 3)]);
    try t.expectEqual(@as(u32, '3'), grid.cluster[grid.index(13, 3)]);
    try t.expectEqual(@as(u32, '│'), grid.cluster[grid.index(16, 3)]);
    const selected = try ui.text_selection.copy(root, .{
        .anchor = .{ .row = 1, .column = 2 },
        .head = .{ .row = 1, .column = 7 },
    }, t.allocator);
    defer t.allocator.free(selected);
    try t.expectEqualStrings("alpha", selected);
}

test "markdown hover: semantic blocks and inline boxes survive mixed styling and wrapping" {
    const t = std.testing;
    var content = try markdown.parse(t.allocator, t.io,
        \\# Title
        \\
        \\> Press <kbd>Ctrl</kbd> then <q>one **two** three</q>
        \\
        \\*italic*<br>next
        \\
        \\---
        \\
        \\    example
        \\
        \\<details><summary>More</summary><p>Body</p></details>
        \\
        \\<dl><dt>Term</dt><dd>Meaning</dd></dl>
    );
    defer content.deinit();
    var window = try ui.Window.init(t.allocator, .{ .cols = 20, .rows = 30 });
    defer window.deinit();
    const doc = window.document();
    const root = try doc.createElement(.div);
    doc.setRoot(root);
    const count = try buildMarkdownContents(&.{content}, doc, root, 20, 0);
    try window.paintFrame();
    for ([_]ui.dom.Tag{ .h1, .blockquote, .kbd, .p, .q, .strong, .em, .br, .hr, .pre, .code, .details, .summary, .dl, .dt, .dd }) |tag| {
        if (descendant(root, tag) == null) {
            std.debug.print("missing element {s}\n", .{@tagName(tag)});
            return error.TestUnexpectedResult;
        }
    }
    var open: usize = 0;
    var close: usize = 0;
    for (0..count) |y| {
        const label = try window.grid().rowText(t.allocator, y);
        defer t.allocator.free(label);
        open += std.mem.count(u8, label, "“");
        close += std.mem.count(u8, label, "”");
    }
    try t.expectEqual(1, open);
    try t.expectEqual(1, close);
}
