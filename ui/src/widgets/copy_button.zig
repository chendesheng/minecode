//! Copy control for a positioned container. Hover reveals the button without
//! changing layout. The check lasts until the pointer leaves the container
//! or a keyboard user moves focus away.
const dom = @import("../dom/dom.zig");
const style = @import("../style/style.zig");
const Button = @import("button.zig").Button;

pub const CopyButton = struct {
    pub const width = 2;

    pub const Theme = struct {
        copy: []const u8 = "\u{ebcc}", // nf-cod-copy
        check: []const u8 = "\u{eab2}",
        passed: style.Color = .{ .r = 0x73, .g = 0xc9, .b = 0x91 },
    };

    /// Virtual views retain this across remounts, never a pointer to an old node.
    pub const State = struct {
        copied: ?usize = null,
        theme: Theme = .{},
    };

    pub const Options = struct {
        label: []const u8 = "Copy",
        left: ?usize = null,
        cells: usize = width,
        visible: bool = false,
        focus_on_press: bool = true,
        foreground: ?style.Color = null,
        hover_background: ?style.Color = null,
        state: ?*State = null,
        index: usize = 0,
    };

    pub const Action = struct {
        context: ?*anyopaque = null,
        /// Call didCopy after a successful write and before remounting the view.
        callback: *const fn (?*anyopaque, *CopyButton) void,
    };

    node: *dom.Node,
    index: usize,
    state: *State,
    action: Action,

    pub fn create(parent: *dom.Node, options: Options, action: Action) !*dom.Node {
        const arena = parent.ownerDocument().arena.allocator();
        const self = try arena.create(CopyButton);
        const state = options.state orelse blk: {
            const local = try arena.create(State);
            local.* = .{};
            break :blk local;
        };
        var hover = parent.hoverStyle() orelse dom.HoverStyle{};
        hover.visibility = .visible;
        try parent.setHoverStyle(hover);
        // The container can survive a button remount. Listen once and keep
        // child pointers out of the container's listener.
        for (parent.listenerItems()) |entry| {
            if (!entry.removed and entry.listener.mouse_leave == onLeave) break;
        } else try parent.addEventListener(.{ .mouse_leave = onLeave });
        const node = try Button.createWithText(parent, options.label, state.theme.copy, .{
            .position = .absolute,
            // Absolute layout resolves left/top. Anchor the default at the
            // parent's right edge, inset by the button width and one cell.
            .left = if (options.left) |left| .{ .cells = @floatFromInt(left) } else .{ .percent = 100 },
            .translate_x = if (options.left == null) -@as(f32, @floatFromInt(options.cells)) - 1 else null,
            .top = .{ .cells = 0 },
            .width = .{ .cells = @floatFromInt(options.cells) },
            .height = .{ .cells = 1 },
            .visibility = if (options.visible) .visible else .hidden,
            .pointer = .pointer,
            .user_select = .none,
            .text_align = .center,
            .color = options.foreground,
        }, options.hover_background, .{
            .context = self,
            .mouse_down = if (options.focus_on_press) stopSelection else preventFocus,
            .mouse_up = stopSelection,
            .click = onClick,
            .blur = onBlur,
        });
        self.* = .{ .node = node, .state = state, .index = options.index, .action = action };
        try node.setAttribute("type", "button");
        if (state.copied == options.index) try self.showCheck();
        return node;
    }

    pub fn didCopy(self: *CopyButton) void {
        self.state.copied = self.index;
        self.showCheck() catch {};
    }

    fn showCheck(self: *CopyButton) !void {
        try self.node.setTextContent(self.state.theme.check);
        try self.node.setAttribute("data-copied", "true");
        if (self.node.firstChild()) |glyph| try glyph.setStyle(.{ .color = self.state.theme.passed });
    }

    fn reset(self: *CopyButton) void {
        if (!self.node.hasAttribute("data-copied")) return;
        if (self.state.copied == self.index) self.state.copied = null;
        self.node.removeAttribute("data-copied");
        self.node.setTextContent(self.state.theme.copy) catch {};
    }

    fn stopSelection(_: ?*anyopaque, event: *dom.MouseEvent) void {
        event.stopPropagation();
    }

    fn preventFocus(_: ?*anyopaque, event: *dom.MouseEvent) void {
        event.preventDefault();
    }

    fn onClick(context: ?*anyopaque, event: *dom.MouseEvent) void {
        event.preventDefault();
        event.stopPropagation();
        const self: *CopyButton = @ptrCast(@alignCast(context.?));
        self.action.callback(self.action.context, self);
    }

    fn onLeave(_: ?*anyopaque, event: *dom.MouseEvent) void {
        const parent = event.current_target orelse return;
        var child = parent.firstChild();
        while (child) |node| : (child = node.nextSibling()) {
            if (!node.isTag(.button) or !node.hasAttribute("data-copied")) continue;
            for (node.listenerItems()) |entry| {
                if (entry.removed or entry.listener.click != onClick) continue;
                const self: *CopyButton = @ptrCast(@alignCast(entry.listener.context.?));
                self.reset();
                break;
            }
        }
    }

    fn onBlur(context: ?*anyopaque, _: *dom.FocusEvent) void {
        const self: *CopyButton = @ptrCast(@alignCast(context.?));
        if (self.node.parent) |parent| if (parent.isHovered()) return;
        self.reset();
    }
};
