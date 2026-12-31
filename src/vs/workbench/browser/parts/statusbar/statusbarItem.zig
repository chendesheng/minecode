// Port of the portable presentation in
// `src/vs/workbench/browser/parts/statusbar/statusbarItem.ts`.
//
// The browser item owns a DOM container, an icon label, hover listeners and a
// managed hover. The terminal item builds the equivalent `ui` subtree: an item
// container, a flex label and its text. Hover/pinning/command listeners remain
// in the part because the TUI has no managed hover service.
//
// Terminal adaptation: progress/beak icons resolve through the terminal icon
// presentation into a leading glyph (or a `ui` `<spinner>` element for active
// progress), CSS `text-overflow: ellipsis` becomes the clipping line's ellipsis,
// and the focus outline becomes an underline. `~spin` markers become retained
// animated `<spinner>` elements rather than CSS-rotated codicon glyphs. The
// label's padding and margins are cell approximations of the upstream pixel
// values. Item-kind and hover colors come from the terminal `Theme` resolved by
// the part from the `statusBarItem.*` ids. Upstream paints the hover background
// on the padded label anchor; a cell grid cannot split that 5-8px padding, so
// the terminal hover surface is the label content only and the padding stays as
// layout spacing (otherwise a whole inert cell highlights beside a one-cell icon).

const std = @import("std");
const Allocator = std.mem.Allocator;
const ui = @import("ui");

const codicons = @import("../../../../base/common/codicons.zig");
const themables = @import("../../../../base/common/themables.zig");
const icon_presentation = @import("../../../../platform/theme/common/iconPresentation.zig");
const statusbar = @import("../../../services/statusbar/browser/statusbar.zig");
const StatusbarEntry = statusbar.StatusbarEntry;
const StatusbarEntryKind = statusbar.StatusbarEntryKind;
const StatusbarProgress = statusbar.StatusbarProgress;

pub const KindColors = struct {
    background: ui.Color,
    foreground: ui.Color,
    hover_background: ui.Color,
    hover_foreground: ui.Color,
};

/// Terminal colors for the status-bar item kinds. The workbench resolves the
/// `statusBarItem.*` ids and passes this bundle; the defaults keep the item
/// usable in isolation and in tests.
pub const Theme = struct {
    /// Terminal icon resolver. Null keeps plain-mode fallbacks (used by tests
    /// and before a theme palette exists).
    icons: ?icon_presentation.IIconPresenter = null,
    standard_hover_background: ui.Color = .{ .r = 55, .g = 55, .b = 55 },
    compact_hover_background: ui.Color = .{ .r = 75, .g = 75, .b = 75 },
    prominent: KindColors = .{
        .background = .{ .r = 0, .g = 61, .b = 102 },
        .foreground = .{ .r = 255, .g = 255, .b = 255 },
        .hover_background = .{ .r = 0, .g = 91, .b = 132 },
        .hover_foreground = .{ .r = 255, .g = 255, .b = 255 },
    },
    warning: KindColors = .{
        .background = .{ .r = 90, .g = 74, .b = 0 },
        .foreground = .{ .r = 255, .g = 255, .b = 255 },
        .hover_background = .{ .r = 120, .g = 104, .b = 30 },
        .hover_foreground = .{ .r = 255, .g = 255, .b = 255 },
    },
    @"error": KindColors = .{
        .background = .{ .r = 90, .g = 29, .b = 29 },
        .foreground = .{ .r = 255, .g = 255, .b = 255 },
        .hover_background = .{ .r = 120, .g = 59, .b = 59 },
        .hover_foreground = .{ .r = 255, .g = 255, .b = 255 },
    },
    remote: KindColors = .{
        .background = .{ .r = 0, .g = 122, .b = 204 },
        .foreground = .{ .r = 255, .g = 255, .b = 255 },
        .hover_background = .{ .r = 30, .g = 152, .b = 234 },
        .hover_foreground = .{ .r = 255, .g = 255, .b = 255 },
    },
    offline: KindColors = .{
        .background = .{ .r = 108, .g = 23, .b = 23 },
        .foreground = .{ .r = 255, .g = 255, .b = 255 },
        .hover_background = .{ .r = 138, .g = 53, .b = 53 },
        .hover_foreground = .{ .r = 255, .g = 255, .b = 255 },
    },

    pub fn colors(self: Theme, kind: StatusbarEntryKind) KindColors {
        return switch (kind) {
            .standard => self.remote,
            .prominent => self.prominent,
            .warning => self.warning,
            .@"error" => self.@"error",
            .remote => self.remote,
            .offline => self.offline,
        };
    }

    pub fn dark() Theme {
        return .{};
    }
};

pub const ItemOptions = struct {
    input: ?*ui.InputBox = null,
    /// Terminal equivalent of `max-width: 40vw`, computed from the status bar
    /// width. Zero means no bound.
    max_width_cells: usize = 0,
    first_visible: bool = false,
    last_visible: bool = false,
    compact_left: bool = false,
    compact_right: bool = false,
    has_background: bool = false,
};

pub const ItemState = struct {
    hovered: bool = false,
    /// True when this entry belongs to the same compact group as the hovered
    /// entry (both the hovered entry itself and its compact partners).
    compact_hovered: bool = false,
    focused: bool = false,
};

pub const ItemNodes = struct {
    container: *ui.Node,
    label: *ui.Node,
    /// Label content without the layout padding. The terminal paints the
    /// hover/compact surface here so the highlight does not include an inert
    /// padding cell next to a one-cell icon.
    content: *ui.Node,
    /// Main entry text node (the last text run of the label). Spin markers add
    /// sibling `<spinner>` elements inside `content`.
    text: *ui.Node,

    /// Command listeners live with the label. Replacing the item removes
    /// its listeners together with its DOM subtree.
    pub fn bindCommand(self: ItemNodes, context: anytype, comptime activate: *const fn (@TypeOf(context), *ui.Node) void) !void {
        const Listener = struct {
            fn onClick(ctx: ?*anyopaque, event: *ui.MouseEvent) void {
                activate(@ptrCast(@alignCast(ctx.?)), event.current_target.?);
            }

            fn onKeyDown(ctx: ?*anyopaque, event: *ui.KeyEvent) void {
                if (event.mods.ctrl or event.mods.alt or event.mods.shift) return;
                switch (event.key) {
                    .enter => {},
                    .char => |ch| if (ch != ' ') return,
                    else => return,
                }
                event.preventDefault();
                event.stopPropagation();
                activate(@ptrCast(@alignCast(ctx.?)), event.current_target.?);
            }
        };
        try self.label.addEventListener(.{ .context = context, .click = Listener.onClick, .key_down = Listener.onKeyDown });
    }
};

pub const CommandServices = struct {
    commands: @import("../../../../editor/common/languages.zig").CommandHost,
    notifications: @import("../../../../platform/notification/common/notification.zig").INotificationService,
};

pub const StatusbarItem = struct {
    entry: StatusbarEntry,
    theme: Theme = Theme.dark(),

    pub fn init(entry: StatusbarEntry) StatusbarItem {
        return .{ .entry = entry };
    }

    pub fn setTheme(self: *StatusbarItem, theme: Theme) void {
        self.theme = theme;
    }

    pub fn update(self: *StatusbarItem, entry: StatusbarEntry) void {
        self.entry = entry;
    }

    pub fn name(self: *const StatusbarItem) []const u8 {
        return self.entry.name;
    }

    pub fn text(self: *const StatusbarItem) []const u8 {
        return self.entry.text;
    }

    pub fn hasCommand(self: *const StatusbarItem) bool {
        return self.entry.command != null;
    }

    pub fn command(self: *const StatusbarItem) ?statusbar.StatusbarCommand {
        return self.entry.command;
    }

    pub fn executeCommand(self: *const StatusbarItem, services: CommandServices) bool {
        const value = self.command() orelse return false;
        // The part owns the terminal tooltip. Never send its sentinel
        // commands to the registry. Execution can remove this item.
        if (!statusbar.isTooltipCommand(value)) {
            services.commands.execute(services.commands.context, value) catch |err| {
                services.notifications.err(.{ .error_message = @errorName(err) });
            };
        }
        return true;
    }

    pub fn kind(self: *const StatusbarItem) StatusbarEntryKind {
        return self.entry.kind;
    }

    pub fn tooltip(self: *const StatusbarItem) ?[]const u8 {
        return self.entry.tooltip;
    }

    pub fn showBeak(self: *const StatusbarItem) bool {
        return self.entry.show_beak;
    }

    pub fn showProgress(self: *const StatusbarItem) StatusbarProgress {
        return self.entry.show_progress;
    }

    /// Terminal replacement for the progress codicon / notification beak. The
    /// beak is a prefix because an absolutely positioned beak above the
    /// one-row status surface would be clipped. The builder appends the space.
    pub fn leadingGlyph(self: *const StatusbarItem) ?[]const u8 {
        const icon: icon_presentation.Icon = switch (self.entry.show_progress) {
            .off => if (self.entry.show_beak)
                icon_presentation.codicon(codicons.Codicon.triangleUp, "▴")
            else
                return null,
            .loading => icon_presentation.codicon(codicons.Codicon.loading, "⟳"),
            .syncing => icon_presentation.codicon(codicons.Codicon.sync, "↻"),
        };
        return if (self.theme.icons) |icons| icons.resolveIcon(icon) else icon.fallback;
    }

    pub fn labelBackground(self: *const StatusbarItem, hovered: bool) ui.Color {
        if (self.entry.kind == .standard) {
            return self.theme.standard_hover_background;
        }
        const colors = self.theme.colors(self.entry.kind);
        return if (hovered) colors.hover_background else colors.background;
    }

    pub fn foreground(self: *const StatusbarItem, hovered: bool) ui.Color {
        if (self.entry.kind == .standard) {
            return self.theme.standard_hover_background;
        }
        const colors = self.theme.colors(self.entry.kind);
        return if (hovered) colors.hover_foreground else colors.foreground;
    }

    /// Builds the terminal item container and label. `max_width_cells` bounds
    /// the item; text is truncated before the node is created so the label
    /// carries an ellipsis like the browser's `text-overflow`.
    pub fn build(
        self: *const StatusbarItem,
        doc: *ui.Document,
        options: ItemOptions,
        state: ItemState,
    ) !ItemNodes {
        const standard = self.entry.kind == .standard;
        const container = try doc.createElement(.div);
        try container.setStyle(.{
            .display = if (options.input != null) .flex else .inline_block,
            .flex_grow = if (options.input != null) 1 else 0,
            .flex_shrink = if (options.input != null) 1 else 0,
            .min_width = if (options.input != null) .{ .cells = 0 } else .auto,
            .overflow = if (options.input != null) .hidden else .visible,
            .height = .{ .percent = 100 },
            .max_width = if (options.max_width_cells > 0)
                .{ .cells = @floatFromInt(options.max_width_cells) }
            else
                .auto,
            // Entry kinds paint the whole item, like the upstream CSS applied
            // to `.statusbar-item.<kind>`.
            .background = if (standard) null else self.labelBackground(state.hovered),
            .color = if (standard) null else self.foreground(state.hovered),
        });

        const is_gui = doc.viewport.mode == .gui;
        const padding = labelPadding(options);
        const hover_bg: ?ui.Color = if (!standard)
            null
        else if (state.hovered and state.compact_hovered)
            self.theme.compact_hover_background
        else if (state.hovered or state.compact_hovered)
            self.theme.standard_hover_background
        else
            null;

        const actionable = self.command() != null and options.input == null;
        const label = try doc.createElement(if (actionable) .button else .span);
        label.setFocusable(true);
        try label.setTabIndex(-1);
        try label.setAttribute("aria-label", self.entry.name);
        try label.setStyle(.{
            .pointer = if (actionable) .pointer else .default,
            .display = .flex,
            .flex_shrink = if (options.input != null) 0 else 1,
            .align_items = .center,
            .height = .{ .percent = 100 },
            .white_space = .pre,
            .overflow = .hidden,
            .padding = if (is_gui)
                .{ .left = 6, .right = if (options.input != null) 0 else 6, .unit = .px }
            else
                .{ .left = padding.left, .right = if (options.input != null) 0 else padding.right },
            .background = if (is_gui) hover_bg else null,
            .underline = state.focused,
        });

        // Upstream paints the standard hover background on the label anchor,
        // where its 5-8px horizontal padding is part of the highlight. A cell
        // grid cannot express that sub-cell padding: a whole padding cell next
        // to a one-cell icon reads as a misplaced, too-wide background. Paint
        // the content instead in TUI mode; GUI mode paints the padded anchor
        // directly like upstream `statusbarpart.css`.
        const content = try doc.createElement(.span);
        try content.setStyle(.{
            .display = if (is_gui) .flex else .block,
            .align_items = if (is_gui) .center else null,
            .flex_shrink = 1,
            .min_width = .{ .cells = 0 },
            .height = .{ .percent = 100 },
            .white_space = .pre,
            .overflow = .hidden,
            .text_overflow = .ellipsis,
            .background = if (is_gui) null else hover_bg,
        });

        const item_fg: ?ui.Color = if (standard) null else self.foreground(state.hovered);
        var scratch = std.heap.ArenaAllocator.init(doc.allocator);
        defer scratch.deinit();
        const scratch_allocator = scratch.allocator();
        if (self.entry.show_progress != .off) {
            const spinner = try doc.createElement(.spinner);
            _ = try content.appendChild(spinner);
            try spinner.setSpinnerVariant(.circle);
            try spinner.setAnimate(true);
            _ = try content.appendChild(try doc.createText(" "));
        } else if (self.leadingGlyph()) |value| {
            if (is_gui and try ui.Icon.appendSvg(content, value, item_fg, 13)) {
                _ = try content.appendChild(try doc.createText(" "));
            } else {
                _ = try content.appendChild(try doc.createText(value));
                _ = try content.appendChild(try doc.createText(" "));
            }
        }

        var text_node: ?*ui.Node = null;
        try self.appendLabelNodes(doc, content, scratch_allocator, &text_node, item_fg);
        const label_text_node = text_node orelse blk: {
            const trailing = try doc.createText("");
            _ = try content.appendChild(trailing);
            break :blk trailing;
        };
        _ = try label.appendChild(content);
        _ = try container.appendChild(label);
        if (options.input) |box| {
            // InputBox occupies its containing block. Let flex layout give it
            // the cells remaining after the non-editable label.
            const field = try doc.createElement(.div);
            try field.setStyle(.{
                .position = .relative,
                .height = .{ .cells = 1 },
                .flex_grow = 1,
                .flex_shrink = 1,
                .min_width = .{ .cells = 0 },
                .overflow = .hidden,
            });
            _ = try field.appendChild(box.currentNode() orelse try box.build(doc, 1));
            _ = try container.appendChild(field);
        }

        return .{ .container = container, .label = label, .content = content, .text = label_text_node };
    }

    fn appendLabelNodes(
        self: *const StatusbarItem,
        doc: *ui.Document,
        parent: *ui.Node,
        scratch: Allocator,
        last_text: *?*ui.Node,
        icon_color: ?ui.Color,
    ) !void {
        const raw = self.entry.text;
        const is_gui = doc.viewport.mode == .gui;
        var pending: std.ArrayList(u8) = .empty;
        defer pending.deinit(scratch);

        var offset: usize = 0;
        while (std.mem.indexOfPos(u8, raw, offset, "$(")) |open| {
            const close = std.mem.indexOfScalarPos(u8, raw, open + 2, ')') orelse break;
            const token = raw[open + 2 .. close];
            const parsed = themables.parseIconName(token) orelse {
                try pending.appendSlice(scratch, raw[offset .. open + 2]);
                offset = open + 2;
                continue;
            };

            const escaped = open > offset and raw[open - 1] == '\\';
            if (escaped) {
                try pending.appendSlice(scratch, raw[offset .. open - 1]);
                try pending.appendSlice(scratch, raw[open .. close + 1]);
                offset = close + 1;
                continue;
            }

            try pending.appendSlice(scratch, raw[offset..open]);
            if (parsed.modifier) |modifier| {
                if (std.mem.eql(u8, modifier, "spin")) {
                    if (pending.items.len > 0) try appendLabelText(doc, parent, scratch, &pending, last_text);
                    const spinner = try doc.createElement(.spinner);
                    _ = try parent.appendChild(spinner);
                    try spinner.setSpinnerVariant(.circle);
                    try spinner.setAnimate(true);
                    offset = close + 1;
                    continue;
                }
            }

            const resolved = self.resolveInlineIcon(parsed.name);
            if (is_gui) {
                const svg_text = icon_presentation.codiconTextForId(parsed.name) orelse resolved;
                if (ui.Icon.canRenderSvg(doc, svg_text)) {
                    if (pending.items.len > 0) try appendLabelText(doc, parent, scratch, &pending, last_text);
                    _ = try ui.Icon.appendSvg(parent, svg_text, icon_color, 13);
                    offset = close + 1;
                    continue;
                }
            }
            if (resolved.len != 0) {
                try pending.appendSlice(scratch, resolved);
            } else if (close + 1 < raw.len and raw[close + 1] == ' ') {
                offset = close + 2;
                continue;
            }
            offset = close + 1;
        }

        try pending.appendSlice(scratch, raw[offset..]);
        try appendLabelText(doc, parent, scratch, &pending, last_text);
    }

    /// Terminal equivalent of upstream `StatusBarCodiconLabel` ->
    /// `renderLabelWithIcons`: expands `$(icon)` and `$(icon~modifier)` markers
    /// through the active `IIconPresenter` (or plain fallbacks when absent) and
    /// unescapes `\$(...)` to `$(...)`.
    pub fn renderLabelText(self: *const StatusbarItem, allocator: Allocator, raw: []const u8) ![]const u8 {
        if (std.mem.indexOf(u8, raw, "$(") == null) return raw;

        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);

        var offset: usize = 0;
        while (std.mem.indexOfPos(u8, raw, offset, "$(")) |open| {
            const close = std.mem.indexOfScalarPos(u8, raw, open + 2, ')') orelse break;
            const token = raw[open + 2 .. close];
            const parsed = themables.parseIconName(token) orelse {
                try out.appendSlice(allocator, raw[offset .. open + 2]);
                offset = open + 2;
                continue;
            };

            const escaped = open > offset and raw[open - 1] == '\\';
            if (escaped) {
                try out.appendSlice(allocator, raw[offset .. open - 1]);
                try out.appendSlice(allocator, raw[open .. close + 1]);
            } else {
                try out.appendSlice(allocator, raw[offset..open]);
                const resolved = self.resolveInlineIcon(parsed.name);
                try out.appendSlice(allocator, resolved);
                if (resolved.len == 0 and close + 1 < raw.len and raw[close + 1] == ' ') {
                    offset = close + 2;
                    continue;
                }
            }
            offset = close + 1;
        }

        try out.appendSlice(allocator, raw[offset..]);
        return out.toOwnedSlice(allocator);
    }

    fn resolveInlineIcon(self: *const StatusbarItem, id: []const u8) []const u8 {
        const icon = inlineIconPresentation(id);
        return if (self.theme.icons) |icons| icons.resolveIcon(icon) else icon.fallback;
    }
};

const InlineIconSpec = struct {
    id: []const u8,
    fallback: []const u8,
    /// Optional Nerd Font artwork override for Codicons added after U+EC1E so
    /// older Nerd Fonts still draw a crisp single-cell Codicon glyph instead
    /// of falling back to an unrelated font. Product icon themes still take
    /// precedence via `IconPresentation.resolve`.
    nerd: ?[]const u8 = null,
};

const inline_icon_specs = [_]InlineIconSpec{
    .{ .id = "repo", .fallback = "\u{25a3}" },
    .{ .id = "repo-pinned", .fallback = "\u{25a3}*", .nerd = "\u{eba0}" },
    .{ .id = "git-branch", .fallback = "\u{2387}", .nerd = "\u{ea68}" },
    .{ .id = "git-branch-changes", .fallback = "\u{2387}*", .nerd = "\u{ea68}" },
    .{ .id = "git-branch-staged-changes", .fallback = "\u{2387}+", .nerd = "\u{ea68}" },
    .{ .id = "git-branch-conflicts", .fallback = "\u{2387}!", .nerd = "\u{ea68}" },
    .{ .id = "tag", .fallback = "\u{2302}" },
    .{ .id = "cloud", .fallback = "\u{2601}" },
    .{ .id = "git-commit", .fallback = "\u{25cf}" },
    .{ .id = "sync", .fallback = "\u{21bb}" },
    .{ .id = "cloud-upload", .fallback = "\u{21e7}" },
    .{ .id = "lock", .fallback = "\u{26bf}" },
    .{ .id = "loading", .fallback = "\u{25cc}" },
    .{ .id = "remote", .fallback = "><" },
    .{ .id = "error", .fallback = "\u{2716}" },
    .{ .id = "warning", .fallback = "\u{26a0}" },
    .{ .id = "info", .fallback = "\u{2139}" },
    .{ .id = "check", .fallback = "\u{2713}" },
    .{ .id = "close", .fallback = "\u{00d7}" },
    .{ .id = "bell", .fallback = "\u{1f514}" },
    .{ .id = "bell-dot", .fallback = "\u{1f514}\u{2022}" },
    .{ .id = "bell-slash", .fallback = "\u{1f515}" },
    .{ .id = "bell-slash-dot", .fallback = "\u{1f515}\u{2022}" },
    .{ .id = "arrow-up", .fallback = "\u{2191}" },
    .{ .id = "arrow-down", .fallback = "\u{2193}" },
    .{ .id = "download", .fallback = "\u{2193}", .nerd = "\u{eac2}" },
    .{ .id = "clockface", .fallback = "\u{25f7}", .nerd = "\u{ea82}" },
    .{ .id = "skip", .fallback = "\u{2212}", .nerd = "\u{ead6}" },
    .{ .id = "lightbulb-empty", .fallback = "\u{00b7}", .nerd = "\u{ea61}" },
    .{ .id = "lightbulb-sparkle", .fallback = "\u{2727}", .nerd = "\u{ec10}" },
    .{ .id = "sparkle-filled", .fallback = "\u{2726}", .nerd = "\u{ec10}" },
};

fn inlineIconPresentation(id: []const u8) icon_presentation.Icon {
    for (inline_icon_specs) |spec| {
        if (std.mem.eql(u8, spec.id, id)) {
            return .{
                .theme_icon = .{ .id = id },
                .fallback = spec.fallback,
                .nerd = spec.nerd,
            };
        }
    }
    return .{ .theme_icon = .{ .id = id }, .fallback = "" };
}

/// Upstream `statusbarpart.css` keeps padding inside every item's hover
/// surface (even for compact neighbors) and only collapses the outer margin
/// at the far-left (`.left.first-visible-item`) and far-right
/// (`.right.last-visible-item`) corners of the bar.
fn labelPadding(options: ItemOptions) struct { left: f32, right: f32 } {
    return .{
        .left = if (options.first_visible) 0 else 1,
        .right = if (options.last_visible) 0 else 1,
    };
}

fn appendLabelText(
    doc: *ui.Document,
    parent: *ui.Node,
    scratch: Allocator,
    pending: *std.ArrayList(u8),
    last_text: *?*ui.Node,
) !void {
    const rendered = try singleLineText(scratch, pending.items);
    const node = try doc.createText(rendered);
    _ = try parent.appendChild(node);
    last_text.* = node;
    pending.clearRetainingCapacity();
}

/// Turns a status entry into one line: C0 controls and DEL become spaces so a
/// newline cannot break the item; the clipping line draws any ellipsis.
fn singleLineText(allocator: Allocator, text: []const u8) ![]const u8 {
    var sanitized: std.ArrayList(u8) = .empty;
    errdefer sanitized.deinit(allocator);

    var offset: usize = 0;
    var buffer: [4]u8 = undefined;
    while (offset < text.len) {
        const decoded = ui.dom.decodeAt(text, offset);
        var cp = decoded.cp;
        if (cp < 0x20 or cp == 0x7f) cp = ' ';
        const len = std.unicode.utf8Encode(cp, &buffer) catch {
            offset += if (decoded.len == 0) 1 else decoded.len;
            continue;
        };
        try sanitized.appendSlice(allocator, buffer[0..len]);
        offset += if (decoded.len == 0) 1 else decoded.len;
    }
    return sanitized.toOwnedSlice(allocator);
}

test "StatusbarItem: builds a label, clips and renders progress" {
    const allocator = std.testing.allocator;
    var window = try ui.Window.init(allocator, .{ .cols = 12, .rows = 1 });
    defer window.deinit();
    const doc = window.document();

    var item = StatusbarItem.init(.{
        .name = "Language",
        .text = "a very long language name",
        .show_progress = .loading,
        .kind = .prominent,
    });
    const nodes = try item.build(doc, .{ .max_width_cells = 12 }, .{ .hovered = true });
    try std.testing.expectEqualStrings("\u{27F3}", item.leadingGlyph().?);
    const leading = nodes.content.firstChild().?;
    try std.testing.expect(leading.isSpinner());
    try std.testing.expectEqual(ui.SpinnerVariant.circle, leading.spinnerVariant());
    try std.testing.expect(leading.isAnimated());
    // The label keeps the full entry text; the clipping line draws the marker.
    try std.testing.expectEqualStrings("a very long language name", nodes.text.textData());
    try std.testing.expect(nodes.label.style().display == .flex);
    try std.testing.expect(nodes.content.style().display == .block);
    try std.testing.expect(nodes.content.style().text_overflow == .ellipsis);
    const max_width = switch (nodes.container.style().max_width.?) {
        .cells => |value| value,
        else => 0,
    };
    try std.testing.expectEqual(@as(f64, 12), max_width);

    doc.setRoot(nodes.container);
    try window.paintFrame();
    const row = try window.grid().rowText(allocator, 0);
    defer allocator.free(row);
    try std.testing.expect(std.mem.indexOf(u8, row, "\u{2026}") != null);

    item.update(.{ .name = "Language", .text = "zig" });
    const short = try item.build(doc, .{}, .{});
    try std.testing.expectEqualStrings("zig", short.text.textData());
    try std.testing.expect(!item.hasCommand());
}

test "StatusbarItem: theme controls kind and hover colors" {
    var item = StatusbarItem.init(.{
        .name = "Problems",
        .text = "2",
        .kind = .warning,
    });
    const theme = Theme{
        .warning = .{
            .background = .{ .r = 10, .g = 20, .b = 30 },
            .foreground = .{ .r = 40, .g = 50, .b = 60 },
            .hover_background = .{ .r = 70, .g = 80, .b = 90 },
            .hover_foreground = .{ .r = 100, .g = 110, .b = 120 },
        },
        .standard_hover_background = .{ .r = 130, .g = 140, .b = 150 },
    };
    item.setTheme(theme);

    try std.testing.expect(item.labelBackground(false).eql(theme.warning.background));
    try std.testing.expect(item.foreground(false).eql(theme.warning.foreground));
    try std.testing.expect(item.labelBackground(true).eql(theme.warning.hover_background));
    try std.testing.expect(item.foreground(true).eql(theme.warning.hover_foreground));

    var standard = StatusbarItem.init(.{ .name = "Ready", .text = "" });
    standard.setTheme(theme);
    try std.testing.expect(standard.labelBackground(true).eql(theme.standard_hover_background));
}

test "StatusbarItem: compact hover highlights hovered item brighter than partners" {
    const allocator = std.testing.allocator;
    var doc = try ui.Document.init(allocator, .{ .cols = 20, .rows = 1 });
    defer doc.deinit();

    var item = StatusbarItem.init(.{ .name = "Ready", .text = "ready" });
    item.setTheme(.{
        .standard_hover_background = .{ .r = 3, .g = 4, .b = 5 },
        .compact_hover_background = .{ .r = 9, .g = 8, .b = 7 },
    });
    const hovered_nodes = try item.build(&doc, .{}, .{ .hovered = true, .compact_hovered = true });
    try std.testing.expect(hovered_nodes.content.style().background.?.eql(.{ .r = 9, .g = 8, .b = 7 }));

    const partner_nodes = try item.build(&doc, .{}, .{ .hovered = false, .compact_hovered = true });
    try std.testing.expect(partner_nodes.content.style().background.?.eql(.{ .r = 3, .g = 4, .b = 5 }));

    const standalone_nodes = try item.build(&doc, .{}, .{ .hovered = true, .compact_hovered = false });
    try std.testing.expect(standalone_nodes.content.style().background.?.eql(.{ .r = 3, .g = 4, .b = 5 }));
}

test "StatusbarItem: hover background covers the content, not the label padding" {
    const allocator = std.testing.allocator;
    var doc = try ui.Document.init(allocator, .{ .cols = 20, .rows = 1 });
    defer doc.deinit();

    var item = StatusbarItem.init(.{ .name = "Notifications", .text = "B" });
    item.setTheme(.{ .standard_hover_background = .{ .r = 50, .g = 50, .b = 51 } });
    const nodes = try item.build(&doc, .{}, .{ .hovered = true });

    // The label keeps its spacing padding, but the interactive background is
    // only the content: a padded hover surface would add a whole inert cell
    // beside a one-cell icon.
    try std.testing.expectEqual(@as(f32, 1), nodes.label.style().padding.?.left.?);
    try std.testing.expect(nodes.label.style().background == null);
    try std.testing.expect(nodes.container.style().background == null);
    try std.testing.expect(nodes.content.style().background.?.eql(.{ .r = 50, .g = 50, .b = 51 }));
}
