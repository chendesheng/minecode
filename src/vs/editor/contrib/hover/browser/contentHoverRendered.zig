// Port of `src/vs/editor/contrib/hover/browser/contentHoverRendered.ts`.
//
// Terminal adaptation: a rendered hover is a list of participant parts that
// append rows to the hover content column, plus the status bar row. The
// browser version builds DOM elements directly; the terminal needs the natural
// width and height before it can place and clip the box, hence `measure` and
// `heightAt`.
//
// The hover highlight decoration (`hoverHighlight`) is exposed as a model
// range; the TUI view paints it through the same line-decoration path as find
// and bracket highlights.
const std = @import("std");
const Allocator = std.mem.Allocator;

const ui = @import("ui");

const Position = @import("../../../common/core/position.zig").Position;
const Range = @import("../../../common/core/range.zig").Range;

const hoverTypes = @import("./hoverTypes.zig");
const HoverStartSource = hoverTypes.HoverStartSource;
const IHoverPart = hoverTypes.IHoverPart;
const IRenderedHoverPart = hoverTypes.IRenderedHoverPart;
const IEditorHoverParticipant = hoverTypes.IEditorHoverParticipant;
const IEditorHoverRenderContext = hoverTypes.IEditorHoverRenderContext;
const ContentHoverResult = @import("./contentHoverTypes.zig").ContentHoverResult;
const HoverCopyButton = @import("hoverCopyButton.zig").HoverCopyButton;
const EditorHoverStatusBar = @import("./contentHoverStatusBar.zig").EditorHoverStatusBar;
const IDisposable = @import("../../../../base/common/cancellation.zig").IDisposable;

/// Coordinates conversion used by `computeHoverPositions`. Upstream asks the
/// editor's view model for the model column at the start of the anchor's view
/// line (word wrap may start a view line mid-model-line).
pub const HoverCoordinatesHost = struct {
    context: *anyopaque,
    /// The first model column of the view line that contains `position`.
    /// Word wrap can start a view line mid-model-line, so the position (not
    /// only its model line) selects the segment.
    model_column_at_view_line_start: *const fn (context: *anyopaque, position: Position) usize,
};

/// Callbacks a rendered participant may use (upstream `IEditorHoverContext`).
pub const RenderHost = struct {
    context: ?*anyopaque = null,
    hide: ?*const fn (context: ?*anyopaque) void = null,
    on_contents_changed: ?*const fn (context: ?*anyopaque) void = null,
    set_minimum_dimensions: ?*const fn (context: ?*anyopaque, width: usize, height: usize) void = null,
    focus: ?*const fn (context: ?*anyopaque) void = null,
    clipboard: ?@import("../../../../platform/clipboard/common/clipboardService.zig").IClipboardService = null,
    keybinding_label: ?*const fn (context: ?*anyopaque, command_id: []const u8) ?[]const u8 = null,
    keybinding_context: ?*anyopaque = null,
};

pub const HoverPositions = struct {
    show_at_position: Position,
    show_at_secondary_position: Position,
};

pub const RenderedContentHover = struct {
    allocator: Allocator,
    parts: []const IRenderedHoverPart,
    status_bar: *EditorHoverStatusBar,
    status_bar_interface: hoverTypes.IEditorHoverStatusBar,
    disposables: std.ArrayList(IDisposable) = .empty,
    show_at_position: Position,
    show_at_secondary_position: Position,
    should_focus: bool,
    source: HoverStartSource,
    should_appear_before_content: bool,
    initial_mouse_pos_x: ?f64,
    initial_mouse_pos_y: ?f64,
    /// Union of the hover part ranges, painted as `hoverHighlight`.
    highlight: ?Range,
    accessible_text: []const u8,
    minimum_width: usize = 1,
    minimum_height: usize = 1,
    host: RenderHost,
    hide_requested: bool = false,

    pub fn init(
        allocator: Allocator,
        result: *const ContentHoverResult,
        participants: []const IEditorHoverParticipant,
        coordinates: ?HoverCoordinatesHost,
        host: RenderHost,
    ) !*RenderedContentHover {
        const status_bar = try allocator.create(EditorHoverStatusBar);
        status_bar.* = EditorHoverStatusBar.init(allocator);
        status_bar.setKeybindingResolver(host.keybinding_context, host.keybinding_label);
        const self = allocator.create(RenderedContentHover) catch |err| {
            status_bar.deinit();
            allocator.destroy(status_bar);
            return err;
        };
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .parts = &.{},
            .status_bar = status_bar,
            .status_bar_interface = status_bar.interface(),
            .show_at_position = result.options.anchor.getRange().getStartPosition(),
            .show_at_secondary_position = result.options.anchor.getRange().getStartPosition(),
            .should_focus = result.options.should_focus,
            .source = result.options.source,
            .should_appear_before_content = false,
            .initial_mouse_pos_x = initialMouseX(result.options.anchor),
            .initial_mouse_pos_y = initialMouseY(result.options.anchor),
            .highlight = null,
            .accessible_text = "",
            .host = host,
        };
        errdefer self.deinitParts();

        var rendered: std.ArrayList(IRenderedHoverPart) = .empty;
        errdefer rendered.deinit(allocator);
        const render_context = IEditorHoverRenderContext{
            .context = self,
            .fragment = null,
            .status_bar = &self.status_bar_interface,
            .hide = renderHide,
            .on_contents_changed = renderOnContentsChanged,
            .set_minimum_dimensions = renderSetMinimumDimensions,
            .focus = renderFocus,
            .add_disposable = addDisposable,
        };

        for (participants) |participant| {
            var owned: std.ArrayList(IHoverPart) = .empty;
            defer owned.deinit(allocator);
            for (result.hover_parts) |part| {
                if (part.owner != participant.context) continue;
                try owned.append(allocator, part);
            }
            if (owned.items.len == 0) continue;
            const render = participant.render_hover_parts orelse continue;
            const parts = try render(participant.context, &render_context, owned.items);
            for (parts) |part| {
                var rendered_part = part;
                rendered_part.can_copy = host.clipboard != null and participant.hide_copy_button != true;
                try rendered.append(allocator, rendered_part);
            }
        }
        self.parts = try rendered.toOwnedSlice(allocator);

        const positions = computeHoverPositions(coordinates, result.options.anchor.getRange(), result.hover_parts);
        self.show_at_position = positions.show_at_position;
        self.show_at_secondary_position = positions.show_at_secondary_position;

        for (result.hover_parts) |part| {
            if (part.is_before_content) self.should_appear_before_content = true;
            self.highlight = if (self.highlight) |highlight|
                Range.plusRange(&highlight, &part.range)
            else
                part.range;
        }

        var accessible: std.ArrayList(u8) = .empty;
        errdefer accessible.deinit(allocator);
        for (self.parts, 0..) |part, index| {
            if (index > 0) try accessible.appendSlice(allocator, "\n\n");
            try accessible.appendSlice(allocator, part.accessible_content);
        }
        if (self.status_bar.actions.items.len > 0) {
            try accessible.appendSlice(allocator, "\n\n");
            const description = try self.status_bar.accessibleDescription(allocator);
            defer allocator.free(description);
            try accessible.appendSlice(allocator, description);
        }
        self.accessible_text = try accessible.toOwnedSlice(allocator);

        return self;
    }

    fn deinitParts(self: *RenderedContentHover) void {
        for (self.disposables.items) |disposable| disposable.dispose();
        self.disposables.deinit(self.allocator);
        if (self.parts.len > 0) self.allocator.free(self.parts);
        self.parts = &.{};
        if (self.accessible_text.len > 0) self.allocator.free(self.accessible_text);
        self.accessible_text = "";
        self.status_bar.deinit();
        self.allocator.destroy(self.status_bar);
    }

    pub fn deinit(self: *RenderedContentHover) void {
        self.deinitParts();
        self.allocator.destroy(self);
    }

    pub fn hasContent(self: *const RenderedContentHover) bool {
        return self.parts.len > 0 or self.status_bar.hasContent();
    }

    fn verbosityWidth(part: IRenderedHoverPart, width: usize) usize {
        return if (width >= 3 and (part.can_increase_verbosity or part.can_decrease_verbosity)) 2 else 0;
    }

    fn copyWidth(part: IRenderedHoverPart, width: usize) usize {
        return if (part.can_copy and width -| verbosityWidth(part, width) >= 3) HoverCopyButton.width else 0;
    }

    pub fn measureWidth(self: *const RenderedContentHover, max_width: usize) usize {
        var width: usize = 1;
        for (self.parts) |part| {
            const actions_width = verbosityWidth(part, max_width) + copyWidth(part, max_width);
            width = @max(width, part.measure(part.context, max_width -| actions_width) + actions_width);
        }
        return @min(@max(width, self.status_bar.measureWidth()), max_width);
    }

    pub fn heightAt(self: *const RenderedContentHover, width: usize) usize {
        var rows: usize = 0;
        for (self.parts) |part| {
            if (rows > 0) rows += 1;
            const actions_width = verbosityWidth(part, width);
            rows += @max(part.height(part.context, width -| actions_width -| copyWidth(part, width)), if (actions_width > 0) @as(usize, 2) else 1);
        }
        rows += self.status_bar.heightAt(width);
        return @max(rows, 1);
    }

    pub fn build(self: *const RenderedContentHover, doc: *ui.Document, parent: *ui.Node, width: usize, top: usize, focused_part: ?usize) !usize {
        const hover_css = @import("hover_css.zig");
        var row = top;
        for (self.parts, 0..) |part, index| {
            if (row > top) row += 1;
            const actions_width = verbosityWidth(part, width);
            const copy_width = copyWidth(part, width);
            const content_width = width -| actions_width -| copy_width;
            const height = @max(part.height(part.context, content_width), if (actions_width > 0) @as(usize, 2) else 1);
            const element = try doc.createElement(.div);
            _ = try parent.appendChild(element);
            element.setFocusable(true);
            var index_buffer: [32]u8 = undefined;
            try element.setAttribute("data-hover-part", try std.fmt.bufPrint(&index_buffer, "{d}", .{index}));
            try element.setStyle(.{ .position = .absolute, .left = .{ .cells = 0 }, .top = .{ .cells = @floatFromInt(row) }, .width = .{ .cells = @floatFromInt(width) }, .height = .{ .cells = @floatFromInt(height) }, .overflow = .hidden });
            const contents = try doc.createElement(.div);
            _ = try element.appendChild(contents);
            try contents.setStyle(.{ .position = .absolute, .left = .{ .cells = @floatFromInt(actions_width) }, .top = .{ .cells = 0 }, .width = .{ .cells = @floatFromInt(content_width) }, .height = .{ .cells = @floatFromInt(height) } });
            _ = try part.build(part.context, doc, contents, content_width, 0);
            if (actions_width > 0) {
                const actions = try doc.createElement(.div);
                try actions.addClass(hover_css.Class.verbosity_actions);
                _ = try element.appendChild(actions);
                try actions.setStyle(.{ .left = .{ .cells = 0 }, .top = .{ .cells = 0 }, .width = .{ .cells = 2 }, .height = .{ .cells = 2 } });
                for ([_]bool{ part.can_increase_verbosity, part.can_decrease_verbosity }, 0..) |enabled, action_index| {
                    const button = try doc.createElement(.button);
                    try button.setAttribute("type", "button");
                    try button.setAttribute("role", "button");
                    try button.addClass(hover_css.Class.verbosity_action);
                    if (!enabled) try button.addClass(hover_css.Class.verbosity_action_disabled);
                    _ = try actions.appendChild(button);
                    try button.setStyle(.{ .position = .absolute, .left = .{ .cells = 0 }, .top = .{ .cells = @floatFromInt(action_index) }, .width = .{ .cells = 1 }, .height = .{ .cells = 1 } });
                    button.setFocusable(enabled);
                    if (enabled) try button.setAttribute("data-hover-verbosity", if (action_index == 0) "increase" else "decrease");
                    try button.setAttribute("aria-label", if (action_index == 0) "Increase Hover Verbosity Level" else "Decrease Hover Verbosity Level");
                    _ = try button.appendChild(try doc.createText(if (action_index == 0) "+" else "−"));
                }
            }
            if (copy_width > 0) {
                try HoverCopyButton.build(doc, element, width - copy_width, focused_part == index, self.host.clipboard, part.accessible_content);
            }
            row += height;
        }
        row += try self.status_bar.build(doc, parent, width, row);
        return row - top;
    }

    pub fn getWidgetContent(self: *const RenderedContentHover) []const u8 {
        return self.accessible_text;
    }

    fn renderHide(context: *anyopaque) void {
        const self: *RenderedContentHover = @ptrCast(@alignCast(context));
        self.hide_requested = true;
        if (self.host.hide) |hide| hide(self.host.context);
    }

    fn addDisposable(context: *anyopaque, disposable: IDisposable) !void {
        const self: *RenderedContentHover = @ptrCast(@alignCast(context));
        try self.disposables.append(self.allocator, disposable);
    }

    fn renderOnContentsChanged(context: *anyopaque) void {
        const self: *RenderedContentHover = @ptrCast(@alignCast(context));
        if (self.host.on_contents_changed) |callback| callback(self.host.context);
    }

    fn renderSetMinimumDimensions(context: *anyopaque, width: usize, height: usize) void {
        const self: *RenderedContentHover = @ptrCast(@alignCast(context));
        self.minimum_width = @max(self.minimum_width, width);
        self.minimum_height = @max(self.minimum_height, height);
        if (self.host.set_minimum_dimensions) |callback| callback(self.host.context, width, height);
    }

    fn renderFocus(context: *anyopaque) void {
        const self: *RenderedContentHover = @ptrCast(@alignCast(context));
        self.should_focus = true;
        if (self.host.focus) |callback| callback(self.host.context);
    }
};

fn initialMouseX(anchor: hoverTypes.HoverAnchor) ?f64 {
    return switch (anchor) {
        .range => |value| value.initial_mouse_pos_x,
        .foreign_element => |value| value.initial_mouse_pos_x,
    };
}

fn initialMouseY(anchor: hoverTypes.HoverAnchor) ?f64 {
    return switch (anchor) {
        .range => |value| value.initial_mouse_pos_y,
        .foreign_element => |value| value.initial_mouse_pos_y,
    };
}

/// Port of `RenderedContentHover.computeHoverPositions`. The anchor range is
/// always on a single line. `startColumnBoundary` is the first model column of
/// the anchor's view line.
pub fn computeHoverPositions(
    coordinates: ?HoverCoordinatesHost,
    anchor_range: Range,
    hover_parts: []const IHoverPart,
) HoverPositions {
    var start_column_boundary: usize = 1;
    if (coordinates) |host| {
        start_column_boundary = host.model_column_at_view_line_start(host.context, anchor_range.getStartPosition());
    }

    const anchor_start_line = anchor_range.startLineNumber;
    var secondary_position_column = anchor_range.startColumn;
    var force_show_at_range: ?*const Range = null;

    for (hover_parts) |*part| {
        const part_range = part.range;
        const on_anchor_line = part_range.startLineNumber == anchor_start_line and
            part_range.endLineNumber == anchor_start_line;
        if (on_anchor_line) {
            const min_secondary = @min(secondary_position_column, part_range.startColumn);
            secondary_position_column = @max(min_secondary, start_column_boundary);
        }
        if (part.force_show_at_range) force_show_at_range = &part.range;
    }

    if (force_show_at_range) |range| {
        const position = range.getStartPosition();
        return .{ .show_at_position = position, .show_at_secondary_position = position };
    }
    return .{
        .show_at_position = anchor_range.getStartPosition(),
        .show_at_secondary_position = Position.init(anchor_start_line, secondary_position_column),
    };
}
