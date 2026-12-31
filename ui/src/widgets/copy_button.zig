//! Copy control for a positioned container. Hover reveals the button without
//! changing layout. The check lasts until the pointer leaves the container
//! or a keyboard user moves focus away.
const dom = @import("../dom/dom.zig");
const image_decode = @import("../image/decode.zig");
const style = @import("../style/style.zig");
const Button = @import("button.zig").Button;

// Crisp 2x Retina (28x28 -> 14x14pt) SVG icons for GUI mode.
const gui_copy_svg =
    "data:image/svg+xml,<svg xmlns='http://www.w3.org/2000/svg' width='28' height='28' viewBox='0 0 24 24' fill='none' stroke='%23b2b2c0' stroke-width='2' stroke-linecap='round' stroke-linejoin='round'>" ++
    "<rect x='9' y='9' width='13' height='13' rx='2' ry='2'/>" ++
    "<path d='M5 15H4a2 2 0 0 1-2-2V4a2 2 0 0 1 2-2h9a2 2 0 0 1 2 2v1'/></svg>";

const gui_check_svg =
    "data:image/svg+xml,<svg xmlns='http://www.w3.org/2000/svg' width='28' height='28' viewBox='0 0 24 24' fill='none' stroke='%2373c991' stroke-width='2.5' stroke-linecap='round' stroke-linejoin='round'>" ++
    "<polyline points='20 6 9 17 4 12'/></svg>";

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
    icon_node: ?*dom.Node = null,
    label_node: ?*dom.Node = null,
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
        const doc = parent.ownerDocument();
        const is_gui = doc.viewport.mode == .gui;
        const use_svg = is_gui and image_decode.magickwand_available and doc.supportsImages();
        const gui_inner_w: f32 = if (use_svg) 70.0 else 56.0;
        const gui_outer_w: f32 = gui_inner_w + 2.0; // +1px border on left and right
        const gui_inset: f32 = 8.0;
        const gui_cell_w: f32 = @max(1.0, @as(f32, @floatCast(doc.viewport.cell_width.toFloat())));
        const initial_text = if (use_svg) "" else if (is_gui) "Copy" else state.theme.copy;
        const node = try Button.createWithText(parent, options.label, initial_text, .{
            .position = .absolute,
            .display = if (is_gui) .flex else null,
            .flex_direction = if (is_gui) .row else null,
            .align_items = if (is_gui) .center else null,
            .justify_content = if (is_gui) .center else null,
            .gap = if (use_svg) style.GapDecl.allPx(5) else null,
            // Absolute layout resolves left/top. Anchor the default at the
            // parent's right edge, inset equally from top and right borders.
            .left = if (options.left) |left| .{ .cells = @floatFromInt(left) } else .{ .percent = 100 },
            .translate_x = if (options.left == null)
                (if (is_gui) -(gui_outer_w + gui_inset) / gui_cell_w else -@as(f32, @floatFromInt(options.cells)) - 1)
            else
                null,
            .top = if (is_gui) .{ .px = gui_inset } else .{ .cells = 0 },
            .width = if (is_gui) .{ .px = gui_inner_w } else .{ .cells = @floatFromInt(options.cells) },
            .height = if (is_gui) .{ .px = 24 } else .{ .cells = 1 },
            .border = if (is_gui) style.EdgeDecl.allPx(1) else null,
            .border_style = if (is_gui) .rounded else null,
            .border_color = if (is_gui) .{ .r = 62, .g = 62, .b = 74 } else null,
            .border_radius = if (is_gui) style.CornerRadiiDecl.all(5) else null,
            .background = if (is_gui) .{ .r = 34, .g = 34, .b = 42 } else null,
            .font_family = if (is_gui) .system_ui else null,
            .font_size = if (is_gui) 12.0 else null,
            .line_height = if (is_gui) .normal else null,
            .visibility = if (options.visible) .visible else .hidden,
            .pointer = .pointer,
            .user_select = .none,
            .text_align = .center,
            .color = options.foreground orelse if (is_gui) style.Color{ .r = 178, .g = 178, .b = 192 } else null,
        }, options.hover_background, .{
            .context = self,
            .mouse_down = if (options.focus_on_press) stopSelection else preventFocus,
            .mouse_up = stopSelection,
            .click = onClick,
            .blur = onBlur,
        });
        var icon_node: ?*dom.Node = null;
        var label_node: ?*dom.Node = null;
        if (use_svg) {
            node.clearChildren();
            const img = try doc.createElement(.img);
            try img.setStyle(.{
                .display = .block,
                .width = .{ .px = 13 },
                .height = .{ .px = 13 },
                .flex_shrink = 0,
            });
            try img.setDataUrlSrc(gui_copy_svg);
            _ = try node.appendChild(img);
            const label = try doc.createElement(.span);
            try label.setTextContent("Copy");
            _ = try node.appendChild(label);
            icon_node = img;
            label_node = label;
        }
        self.* = .{
            .node = node,
            .icon_node = icon_node,
            .label_node = label_node,
            .state = state,
            .index = options.index,
            .action = action,
        };
        try node.setAttribute("type", "button");
        if (state.copied == options.index) try self.showCheck();
        return node;
    }

    pub fn didCopy(self: *CopyButton) void {
        self.state.copied = self.index;
        self.showCheck() catch {};
    }

    fn showCheck(self: *CopyButton) !void {
        if (self.icon_node) |img| {
            try img.setDataUrlSrc(gui_check_svg);
            if (self.label_node) |label| {
                try label.setTextContent("Copied");
                try label.setStyle(.{ .color = self.state.theme.passed });
            }
            try self.node.setAttribute("data-copied", "true");
            return;
        }
        const is_gui = self.node.ownerDocument().viewport.mode == .gui;
        try self.node.setTextContent(if (is_gui) "✓ Done" else self.state.theme.check);
        try self.node.setAttribute("data-copied", "true");
        if (self.node.firstChild()) |glyph| try glyph.setStyle(.{ .color = self.state.theme.passed });
    }

    fn reset(self: *CopyButton) void {
        if (!self.node.hasAttribute("data-copied")) return;
        if (self.state.copied == self.index) self.state.copied = null;
        self.node.removeAttribute("data-copied");
        if (self.icon_node) |img| {
            img.setDataUrlSrc(gui_copy_svg) catch {};
            if (self.label_node) |label| {
                label.setTextContent("Copy") catch {};
                label.setStyle(.{}) catch {};
            }
            return;
        }
        const is_gui = self.node.ownerDocument().viewport.mode == .gui;
        self.node.setTextContent(if (is_gui) "Copy" else self.state.theme.copy) catch {};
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
