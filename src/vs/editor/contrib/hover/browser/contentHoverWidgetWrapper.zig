// Port of `src/vs/editor/contrib/hover/browser/contentHoverWidgetWrapper.ts`.
//
// The wrapper owns the hover operation, the anchor candidates and the terminal
// content widget. Mouse/keyboard routing stays in `contentHoverController.zig`.
// Async hover computation is synchronous in this port, so the "Loading..."
// message path never produces a visible row.
const std = @import("std");
const support_sort = @import("../../../../../support/sort.zig");
const Allocator = std.mem.Allocator;

const Range = @import("../../../common/core/range.zig").Range;
const TextModel = @import("../../../common/model/textModel.zig").TextModel;
const CancellationToken = @import("../../../../base/common/cancellation.zig").CancellationToken;

const hoverTypes = @import("./hoverTypes.zig");
const EditorMouseEvent = hoverTypes.EditorMouseEvent;
const HoverAnchor = hoverTypes.HoverAnchor;
const HoverRangeAnchor = hoverTypes.HoverRangeAnchor;
const HoverStartSource = hoverTypes.HoverStartSource;
const IHoverPart = hoverTypes.IHoverPart;
const IEditorHoverParticipant = hoverTypes.IEditorHoverParticipant;
const ContentHoverResult = @import("./contentHoverTypes.zig").ContentHoverResult;
const ContentHoverComputer = @import("./contentHoverComputer.zig").ContentHoverComputer;
const ContentHoverComputerOptions = @import("./contentHoverComputer.zig").ContentHoverComputerOptions;
const hoverOperation = @import("./hoverOperation.zig");
const HoverOperation = hoverOperation.HoverOperation;
const HoverStartMode = hoverOperation.HoverStartMode;
const HoverResult = hoverOperation.HoverResult;
const RenderedContentHover = @import("./contentHoverRendered.zig").RenderedContentHover;
const HoverCoordinatesHost = @import("./contentHoverRendered.zig").HoverCoordinatesHost;
const RenderHost = @import("./contentHoverRendered.zig").RenderHost;
const ContentHoverWidget = @import("./contentHoverWidget.zig").ContentHoverWidget;
const editorBrowser = @import("../../../browser/editorBrowser.zig");
const ContentHoverWidgetHost = @import("./contentHoverWidget.zig").ContentHoverWidgetHost;

pub const HoverWidgetWrapperHost = struct {
    context: *anyopaque,
    /// Facts about the editor the widget needs (height, visible rows).
    widget: ContentHoverWidgetHost,
    coordinates: HoverCoordinatesHost,
    /// Repaint request; the TUI event loop owns when a frame is drawn.
    request_frame: *const fn (context: *anyopaque) void,
    /// Hides through the controller so its current result is cleared too.
    hide: *const fn (context: *anyopaque) void,
    /// Restores editor focus after a focused hover is dismissed.
    focus_editor: *const fn (context: *anyopaque) void,
    /// Publishes or clears the `hoverHighlight` model decoration.
    set_hover_decoration: *const fn (context: *anyopaque, range: ?Range) void,
    contents_changed: ?*const fn (context: *anyopaque) void = null,
    clipboard: ?@import("../../../../platform/clipboard/common/clipboardService.zig").IClipboardService = null,
    keybinding_label: ?*const fn (context: ?*anyopaque, command_id: []const u8) ?[]const u8 = null,
    keybinding_context: ?*anyopaque = null,
};

pub const ContentHoverWidgetWrapper = struct {
    allocator: Allocator,
    model: *TextModel,
    model_attached: bool = true,
    participants: []IEditorHoverParticipant,
    host: HoverWidgetWrapperHost,
    sticky: bool,
    widget: *ContentHoverWidget,
    copy_feedback: @import("ui").CopyButton.State = .{ .theme = @import("../../../common/editorTheme.zig").copyButtonTheme(null) },
    computer: ContentHoverComputer,
    operation: HoverOperation(ContentHoverComputerOptions, IHoverPart),
    current_result: ?ContentHoverResult = null,

    pub fn init(
        allocator: Allocator,
        model: *TextModel,
        participants: []const IEditorHoverParticipant,
        host: HoverWidgetWrapperHost,
        sticky: bool,
        operation_timer: hoverOperation.Timer,
    ) !*ContentHoverWidgetWrapper {
        const self = try allocator.create(ContentHoverWidgetWrapper);
        errdefer allocator.destroy(self);

        const sorted = try allocator.dupe(IEditorHoverParticipant, participants);
        errdefer allocator.free(sorted);
        support_sort.stable(IEditorHoverParticipant, sorted, {}, lessThanOrdinal);

        self.* = .{
            .allocator = allocator,
            .model = model,
            .participants = sorted,
            .host = host,
            .sticky = sticky,
            .widget = undefined,
            .computer = ContentHoverComputer.init(allocator, model, sorted),
            .operation = undefined,
            .current_result = null,
        };
        errdefer self.computer.deinit();

        self.widget = try ContentHoverWidget.init(allocator, host.widget);
        errdefer self.widget.deinit();

        self.operation = HoverOperation(ContentHoverComputerOptions, IHoverPart).init(
            allocator,
            .{
                .context = self,
                .request_async = requestAsyncOperation,
                .compute_sync = computeSyncOperation,
            },
            operation_timer,
            onOperationResult,
            self,
        );
        return self;
    }

    pub fn setTheme(self: *ContentHoverWidgetWrapper, theme: @import("./contentHoverWidget.zig").Theme) void {
        self.widget.setTheme(theme);
    }

    /// The hover wrapper and its content widget belong to the code editor.
    /// Cancel old computations before the model and native participants leave.
    pub fn detachModel(self: *ContentHoverWidgetWrapper) void {
        if (!self.model_attached) return;
        self.hide();
        self.model_attached = false;
        self.computer.deinit();
        self.allocator.free(self.participants);
        self.participants = &.{};
        self.widget.root = null;
        self.widget.focused = false;
    }

    pub fn attachModel(self: *ContentHoverWidgetWrapper, model: *TextModel, participants: []const IEditorHoverParticipant, host: HoverWidgetWrapperHost, sticky: bool) !void {
        std.debug.assert(!self.model_attached);
        const sorted = try self.allocator.dupe(IEditorHoverParticipant, participants);
        support_sort.stable(IEditorHoverParticipant, sorted, {}, lessThanOrdinal);
        self.model = model;
        self.participants = sorted;
        self.host = host;
        self.widget.host = host.widget;
        self.sticky = sticky;
        self.computer = ContentHoverComputer.init(self.allocator, model, sorted);
        self.model_attached = true;
    }

    pub fn deinit(self: *ContentHoverWidgetWrapper) void {
        self.detachModel();
        self.operation.deinit();
        self.widget.deinit();
        self.allocator.destroy(self);
    }

    fn lessThanOrdinal(_: void, left: IEditorHoverParticipant, right: IEditorHoverParticipant) bool {
        return left.hover_ordinal < right.hover_ordinal;
    }

    fn requestAsyncOperation(context: *anyopaque, options: *const ContentHoverComputerOptions, token: CancellationToken, sink: hoverOperation.AsyncResultSink(IHoverPart)) !?@import("../../../../base/common/lifecycle.zig").IDisposable {
        const self: *ContentHoverWidgetWrapper = @ptrCast(@alignCast(context));
        return self.computer.requestAsync(options.*, token, sink);
    }

    fn computeSyncOperation(context: *anyopaque, options: *const ContentHoverComputerOptions) anyerror![]const IHoverPart {
        const self: *ContentHoverWidgetWrapper = @ptrCast(@alignCast(context));
        return self.computer.computeSync(options.*);
    }

    fn onOperationResult(context: *anyopaque, result: HoverResult(ContentHoverComputerOptions, IHoverPart)) void {
        const self: *ContentHoverWidgetWrapper = @ptrCast(@alignCast(context));
        self.withResult(result);
    }

    fn withResult(self: *ContentHoverWidgetWrapper, result: HoverResult(ContentHoverComputerOptions, IHoverPart)) void {
        var parts = result.value;
        var loaded: ?[]IHoverPart = null;
        defer if (loaded) |owned| self.allocator.free(owned);
        if (result.has_loading_message) {
            for (self.participants) |participant| {
                const create = participant.create_loading_message orelse continue;
                const message = create(participant.context, &result.options.anchor) orelse continue;
                const messages = self.allocator.alloc(IHoverPart, parts.len + 1) catch break;
                @memcpy(messages[0..parts.len], parts);
                messages[parts.len] = message;
                loaded = messages;
                parts = messages;
                break;
            }
        }
        const previous_visible_complete = self.current_result != null and
            self.current_result.?.is_complete and
            self.widget.isVisible();
        var applied = false;
        if (!previous_visible_complete) {
            self.setCurrentResult(parts, result.is_complete, result.options);
            applied = true;
        }
        if (!result.is_complete) return;
        if (parts.len == 0 and result.options.insist_on_keeping_hover_visible) return;
        // Upstream compares the result by identity; a result that was already
        // applied above must not be rendered twice (that would reset scroll and
        // focus on every frame of a single-timer result).
        if (!applied) self.setCurrentResult(parts, result.is_complete, result.options);
    }

    fn setCurrentResult(
        self: *ContentHoverWidgetWrapper,
        parts: []const IHoverPart,
        is_complete: bool,
        options: ContentHoverComputerOptions,
    ) void {
        self.clearCurrentResult();
        if (parts.len == 0) {
            // An empty incomplete result is not cancellation: keep the
            // computation and participant payloads until the async stream ends.
            if (is_complete) {
                self.hideHover();
            } else {
                self.widget.hide();
                self.host.set_hover_decoration(self.host.context, null);
            }
            return;
        }
        const result = ContentHoverResult.init(self.allocator, parts, is_complete, options) catch {
            self.hideHover();
            return;
        };
        self.current_result = result;
        self.showHover();
    }

    fn clearCurrentResult(self: *ContentHoverWidgetWrapper) void {
        if (self.current_result) |*result| {
            result.deinit();
            self.current_result = null;
        }
    }

    fn showHover(self: *ContentHoverWidgetWrapper) void {
        const result = &(self.current_result orelse return);
        self.copy_feedback.copied = null;
        const render_host = RenderHost{
            .context = self,
            .hide = renderHide,
            .on_contents_changed = renderContentsChanged,
            .set_minimum_dimensions = renderSetMinimumDimensions,
            .focus = renderFocus,
            .copy_button = if (self.host.clipboard) |clipboard| .{ .clipboard = clipboard, .feedback = &self.copy_feedback } else null,
            .keybinding_label = self.host.keybinding_label,
            .keybinding_context = self.host.keybinding_context,
        };
        const rendered = RenderedContentHover.init(
            self.allocator,
            result,
            self.participants,
            self.host.coordinates,
            render_host,
        ) catch {
            self.hideHover();
            return;
        };
        if (!rendered.hasContent()) {
            rendered.deinit();
            self.hideHover();
            return;
        }
        self.host.set_hover_decoration(self.host.context, rendered.highlight);
        self.widget.show(rendered);
        if (rendered.should_focus) self.widget.focus();
        if (self.host.contents_changed) |changed| changed(self.host.context);
    }

    fn hideHover(self: *ContentHoverWidgetWrapper) void {
        const was_visible = self.widget.isVisible();
        self.widget.hide();
        self.host.set_hover_decoration(self.host.context, null);
        for (self.participants) |participant| {
            if (participant.handle_hide) |handle| handle(participant.context);
        }
        if (was_visible) if (self.host.contents_changed) |changed| changed(self.host.context);
    }

    fn renderHide(context: ?*anyopaque) void {
        const self: *ContentHoverWidgetWrapper = @ptrCast(@alignCast(context orelse return));
        self.host.hide(self.host.context);
    }

    fn renderContentsChanged(context: ?*anyopaque) void {
        const self: *ContentHoverWidgetWrapper = @ptrCast(@alignCast(context orelse return));
        self.host.request_frame(self.host.context);
        if (self.host.contents_changed) |changed| changed(self.host.context);
    }

    fn renderSetMinimumDimensions(context: ?*anyopaque, width: usize, height: usize) void {
        const self: *ContentHoverWidgetWrapper = @ptrCast(@alignCast(context orelse return));
        self.widget.setMinimumDimensions(width, height);
    }

    fn renderFocus(context: ?*anyopaque) void {
        const self: *ContentHoverWidgetWrapper = @ptrCast(@alignCast(context orelse return));
        self.widget.focus();
    }

    /// Returns true when the hover shows now or will show after the delay.
    pub fn showsOrWillShow(self: *ContentHoverWidgetWrapper, mouse_event: EditorMouseEvent) bool {
        if (!self.model_attached) return false;
        const anchor = self.findHoverAnchor(mouse_event);
        if (anchor) |value| {
            var hover_anchor = value;
            return self.startShowingOrUpdateHover(&hover_anchor, .delayed, .mouse, false, mouse_event);
        }
        return self.startShowingOrUpdateHover(null, .delayed, .mouse, false, mouse_event);
    }

    fn findHoverAnchor(self: *ContentHoverWidgetWrapper, mouse_event: EditorMouseEvent) ?HoverAnchor {
        var selected: ?HoverAnchor = null;
        for (self.participants) |participant| if (participant.suggest_hover_anchor) |suggest| {
            if (suggest(participant.context, mouse_event)) |anchor| {
                if (selected == null or anchor.getPriority() > selected.?.getPriority()) selected = anchor;
            }
        };
        if (selected) |anchor| return anchor;
        const target = mouse_event.target;
        switch (target.type) {
            .content_text => {
                const range = target.range orelse return null;
                return .{ .range = HoverRangeAnchor.init(0, range) };
            },
            .content_empty => {
                const detail = switch (target.detail orelse return null) {
                    .content_empty => |value| value,
                    .view_zone, .glyph_margin, .content_text => return null,
                };
                // Upstream accepts an empty-area hover when the pointer is
                // within half a character of the text. Cells are whole units,
                // so only a zero-cell distance can qualify.
                if (detail.is_after_lines or detail.horizontal_distance_to_text != 0) return null;
                const range = target.range orelse return null;
                return .{ .range = HoverRangeAnchor.init(0, range) };
            },
            else => return null,
        }
    }

    fn startShowingOrUpdateHover(
        self: *ContentHoverWidgetWrapper,
        anchor: ?*const HoverAnchor,
        mode: HoverStartMode,
        source: HoverStartSource,
        should_focus: bool,
        mouse_event: ?EditorMouseEvent,
    ) bool {
        const visible = self.widget.isVisible() and self.current_result != null;
        if (!visible) {
            if (anchor) |value| {
                self.startHoverOperationIfNecessary(value, mode, source, should_focus, false);
                return true;
            }
            return false;
        }

        const is_mouse_getting_closer = mouse_event != null and
            mouse_event.?.target.type == .content_widget;
        if (self.sticky and is_mouse_getting_closer) {
            if (anchor) |value| {
                self.startHoverOperationIfNecessary(value, mode, source, should_focus, true);
            }
            return true;
        }

        const value = anchor orelse {
            self.clearCurrentResult();
            self.hideHover();
            return false;
        };

        const current_result = &(self.current_result.?);
        const current_anchor = &current_result.options.anchor;
        if (current_anchor.equals(value)) return true;

        const show_at = self.widget.position() orelse value.getRange().getStartPosition();
        if (!value.canAdoptVisibleHover(current_anchor, show_at)) {
            self.clearCurrentResult();
            self.hideHover();
            self.startHoverOperationIfNecessary(value, mode, source, should_focus, false);
            return true;
        }

        // Keep the parts that still apply to the new anchor. `filter` consumes
        // the previous result and returns the replacement.
        const filtered = current_result.filter(value) catch return true;
        self.current_result = filtered;
        self.showHover();
        self.startHoverOperationIfNecessary(value, mode, source, should_focus, false);
        return true;
    }

    fn startHoverOperationIfNecessary(
        self: *ContentHoverWidgetWrapper,
        anchor: *const HoverAnchor,
        mode: HoverStartMode,
        source: HoverStartSource,
        should_focus: bool,
        insist_on_keeping_hover_visible: bool,
    ) void {
        if (self.operation.options) |*current| {
            if (current.anchor.equals(anchor)) return;
        }
        self.operation.cancel();
        self.computer.beginComputation();
        self.operation.start(mode, .{
            .anchor = anchor.*,
            .source = source,
            .should_focus = should_focus,
            .insist_on_keeping_hover_visible = insist_on_keeping_hover_visible,
        });
    }

    pub fn startShowingAtRange(self: *ContentHoverWidgetWrapper, range: Range, mode: HoverStartMode, source: HoverStartSource, should_focus: bool) void {
        if (!self.model_attached) return;
        var anchor = HoverAnchor{ .range = HoverRangeAnchor.init(0, range) };
        _ = self.startShowingOrUpdateHover(&anchor, mode, source, should_focus, null);
    }

    pub fn hide(self: *ContentHoverWidgetWrapper) void {
        if (!self.model_attached) return;
        self.operation.cancel();
        self.clearCurrentResult();
        self.hideHover();
        self.widget.hide();
    }

    /// The content widget contract registered with the TUI view.
    pub fn contentWidget(self: *ContentHoverWidgetWrapper) editorBrowser.IContentWidget {
        return self.widget.interface();
    }

    pub fn isVisible(self: *const ContentHoverWidgetWrapper) bool {
        return self.widget.isVisible();
    }

    pub fn isFocused(self: *const ContentHoverWidgetWrapper) bool {
        return self.widget.isFocused();
    }

    pub fn isVisibleFromKeyboard(self: *const ContentHoverWidgetWrapper) bool {
        return self.widget.isVisibleFromKeyboard();
    }

    pub fn focusedHoverPartIndex(self: *const ContentHoverWidgetWrapper) ?usize {
        return self.widget.focusedHoverPartIndex();
    }

    pub fn getWidgetContent(self: *const ContentHoverWidgetWrapper) ?[]const u8 {
        return self.widget.widgetContent();
    }

    pub fn getAccessibleWidgetContentAtIndex(self: *const ContentHoverWidgetWrapper, index: usize) ?[]const u8 {
        const rendered = self.widget.rendered orelse return null;
        if (index >= rendered.parts.len) return null;
        return rendered.parts[index].accessible_content;
    }

    pub fn doesHoverAtIndexSupportVerbosityAction(self: *const ContentHoverWidgetWrapper, index: usize, action: hoverTypes.HoverVerbosityAction) bool {
        const rendered = self.widget.rendered orelse return false;
        if (index >= rendered.parts.len) return false;
        const part = rendered.parts[index];
        return switch (action) {
            .Increase => part.can_increase_verbosity,
            .Decrease => part.can_decrease_verbosity,
        };
    }

    pub fn focusHoverPartWithIndex(self: *ContentHoverWidgetWrapper, index: usize) void {
        const rendered = self.widget.rendered orelse return;
        if (index >= rendered.parts.len) return;
        self.widget.setFocusedPart(index);
        self.widget.focused_action = null;
        self.widget.focused_copy = false;
        self.widget.focused_marker_link = null;
        self.widget.focused_markdown_link = null;
        self.widget.focused_status_action = null;
        self.widget.focus();
    }

    pub fn focus(self: *ContentHoverWidgetWrapper) void {
        self.widget.focus();
    }

    pub fn scrollUp(self: *ContentHoverWidgetWrapper) void {
        self.widget.scrollUp();
    }

    pub fn scrollDown(self: *ContentHoverWidgetWrapper) void {
        self.widget.scrollDown();
    }

    pub fn pageUp(self: *ContentHoverWidgetWrapper) void {
        self.widget.pageUp();
    }

    pub fn pageDown(self: *ContentHoverWidgetWrapper) void {
        self.widget.pageDown();
    }

    pub fn goToTop(self: *ContentHoverWidgetWrapper) void {
        self.widget.goToTop();
    }

    pub fn goToBottom(self: *ContentHoverWidgetWrapper) void {
        self.widget.goToBottom();
    }

    pub fn updateHoverVerbosityLevel(self: *ContentHoverWidgetWrapper, action: hoverTypes.HoverVerbosityAction, index: ?usize, should_focus: bool) void {
        const rendered = self.widget.rendered orelse return;
        const start = index orelse 0;
        if (start >= rendered.parts.len) return;
        const end = if (index != null) start + 1 else rendered.parts.len;
        const snapshot = self.allocator.alloc(IHoverPart, end - start) catch return;
        defer self.allocator.free(snapshot);
        for (rendered.parts[start..end], snapshot) |part, *copy| copy.* = part.hover_part;
        for (snapshot) |part| {
            const current = self.current_result orelse return;
            var still_present = false;
            for (current.hover_parts) |item| if (item.data == part.data and item.owner == part.owner) {
                still_present = true;
                break;
            };
            if (!still_present) continue;
            for (self.participants) |participant| {
                if (participant.context != part.owner) continue;
                const supports = participant.supports_verbosity orelse break;
                const update = participant.update_verbosity orelse break;
                if (supports(participant.context, part, action)) update(participant.context, part, action, should_focus, .{ .context = self, .complete = updateVerbosityResult }) catch {};
                break;
            }
        }
    }

    fn updateVerbosityResult(context: *anyopaque, previous: IHoverPart, replacement: IHoverPart, should_focus: bool) void {
        const self: *ContentHoverWidgetWrapper = @ptrCast(@alignCast(context));
        if (!self.model_attached) return;
        const current = &(self.current_result orelse return);
        for (current.hover_parts) |*part| {
            if (part.owner != previous.owner or part.data != previous.data) continue;
            part.* = replacement;
            const scroll = self.widget.scroll_top;
            self.showHover();
            self.widget.scroll_top = scroll;
            if (should_focus) self.widget.focus();
            return;
        }
    }

    pub fn hasPendingOperation(self: *ContentHoverWidgetWrapper) bool {
        return !self.operation.isIdle();
    }
};
