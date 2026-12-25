// Port of the terminal-supported part of
// `src/vs/workbench/contrib/debug/browser/repl.ts`.
//
// Interactive debugging is not ported (see `debugService.zig`): there is no
// debug-adapter REPL session, evaluation, history, filtering or find. This
// view ports the read-only, no-session shell the Debug Console shows before a
// session starts: an empty tree region and the bottom evaluation prompt with
// the upstream `isReadonly` placeholder when the input has focus.
//
// Terminal adaptation: the upstream `WorkbenchAsyncDataTree` and the REPL
// input `CodeEditorWidget` are replaced by DOM rows painted through
// `ViewBody`; the prompt chevron is resolved through the icon presenter and
// the placeholder uses `descriptionForeground` with the dim attribute instead
// of the browser's 40%-transparent editor foreground. Keyboard input is
// consumed like a focused read-only editor so it cannot leak into the editor
// behind the panel; Ctrl/Alt chords still reach the workbench.
const std = @import("std");
const ui = @import("ui");
const codicons = @import("../../../../base/common/codicons.zig");
const icon_presentation = @import("../../../../platform/theme/common/iconPresentation.zig");
const ViewBody = @import("../../../../base/browser/ui/viewBody.zig").ViewBody;
const ThemeColors = @import("../../../browser/themeColors.zig").ThemeColors;

/// Upstream `REPL_VIEW_ID` (`debug/common/debug.ts`).
pub const repl_view_id = "workbench.panel.repl.view";

pub const placeholder_text = "Please start a debug session to evaluate expressions";

pub const Repl = struct {
    pub const ID = repl_view_id;
    pub const Options = struct {};

    pub fn createView(_: @import("../../../../platform/instantiation/common/instantiation.zig").ServicesAccessor, self: *Repl, _: Options) !void {
        self.* = .{};
    }

    body: ViewBody = .{},

    pub fn deinit(self: *Repl) void {
        self.body.deinit();
    }

    pub fn render(self: *Repl, rect: ui.Rect, focused: bool, theme: ?*const ThemeColors) void {
        const x = rect.x.snap();
        const y = rect.y.snap();
        const width = rect.w.snap();
        const height = rect.h.snap();
        if (width == 0 or height == 0) return;
        const background = if (theme) |palette|
            palette.colorOr("panel.background", .{ .r = 30, .g = 30, .b = 33 })
        else
            ui.Color{ .r = 30, .g = 30, .b = 33 };
        const foreground = if (theme) |palette|
            palette.colorOr("editor.foreground", .{ .r = 210, .g = 210, .b = 210 })
        else
            ui.Color{ .r = 210, .g = 210, .b = 210 };
        const description = if (theme) |palette|
            palette.colorOr("descriptionForeground", .{ .r = 165, .g = 165, .b = 165 })
        else
            ui.Color{ .r = 165, .g = 165, .b = 165 };
        const prompt = if (theme) |palette|
            palette.icon(icon_presentation.codicon(codicons.Codicon.chevronRight, "▸"))
        else
            "▸";
        self.renderDom(x, y, width, height, focused, background, foreground, description, prompt) catch |err|
            std.log.scoped(.debug).warn("debug console render failed: {s}", .{@errorName(err)});
    }

    fn renderDom(
        self: *Repl,
        x: usize,
        y: usize,
        width: usize,
        height: usize,
        focused: bool,
        background: ui.Color,
        foreground: ui.Color,
        description: ui.Color,
        prompt: []const u8,
    ) !void {
        const root = try self.body.layout(x, y, width, height, background);
        const doc = root.ownerDocument();
        const row = height - 1;
        // Upstream `.repl-input-chevron` has 8px/6px horizontal padding; one
        // leading cell and a one-cell gap place the input text at cell 3.
        const bar = root.firstChild() orelse blk: {
            const created = try doc.createElement(.div);
            _ = try root.appendChild(created);
            break :blk created;
        };
        try bar.setStyle(.{
            .position = .absolute,
            .left = .{ .cells = 0 },
            .top = .{ .cells = @floatFromInt(row) },
            .width = .{ .cells = @floatFromInt(width) },
            .height = .{ .cells = 1 },
            .display = .flex,
            .align_items = .center,
            .padding = .{ .left = 1 },
            .gap = .{ .column = 1 },
            .overflow = .hidden,
        });
        const prompt_node = bar.firstChild() orelse blk: {
            const created = try doc.createElement(.span);
            _ = try bar.appendChild(created);
            break :blk created;
        };
        try prompt_node.setStyle(.{
            .flex_shrink = 0,
            .white_space = .pre,
            .color = foreground,
        });
        try prompt_node.setTextContent(prompt);
        const placeholder_node = prompt_node.nextSibling() orelse blk: {
            const created = try doc.createElement(.span);
            _ = try bar.appendChild(created);
            break :blk created;
        };
        if (focused) {
            try placeholder_node.setStyle(.{
                .flex_grow = 1,
                .min_width = .{ .cells = 0 },
                .white_space = .pre,
                .overflow = .hidden,
                .color = description,
                .dim = true,
            });
            try placeholder_node.setTextContent(placeholder_text);
        } else {
            try placeholder_node.setStyle(.{ .display = .none });
        }
    }

    /// A focused read-only editor consumes text input without changing the
    /// model. Return false for workbench chords and Escape so their bindings
    /// and the terminal's escape-to-editor convention still work.
    pub fn mount(self: *Repl, parent: *ui.Node) !void {
        try self.body.mountWithListener(parent, .{ .context = self, .key_down = onKeyDown });
    }

    fn onKeyDown(ctx: ?*anyopaque, event: *ui.KeyEvent) void {
        const self: *Repl = @ptrCast(@alignCast(ctx.?));
        if (event.default_prevented) return;
        if (self.handleKey(event)) {
            event.preventDefault();
            event.stopPropagation();
        }
    }

    pub fn handleKey(_: *Repl, event: *const ui.KeyEvent) bool {
        if (event.mods.ctrl or event.mods.alt) return false;
        if (event.key == .escape) return false;
        return true;
    }
};

test "repl: no-session shell draws the prompt and focused placeholder" {
    const allocator = std.testing.allocator;
    var window = try ui.Window.init(allocator, .{ .cols = 60, .rows = 4 });
    defer window.deinit();
    const doc = window.document();
    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = 0 },
        .top = .{ .cells = 0 },
        .width = .{ .cells = 60 },
        .height = .{ .cells = 4 },
    });
    doc.setRoot(root);

    var repl = Repl{};
    defer repl.deinit();
    try repl.body.mount(root);

    repl.render(ui.Rect.fromFloats(0, 0, 60, 4), true, null);
    try window.paintFrame();

    const row = try window.grid().rowText(allocator, 3);
    defer allocator.free(row);
    try std.testing.expect(std.mem.indexOf(u8, row, "▸") != null);
    try std.testing.expect(std.mem.indexOf(u8, row, placeholder_text) != null);
    const prompt_span = repl.body.element.?.firstChild().?;
    const placeholder_span = prompt_span.nextSibling().?;

    // The empty tree region stays blank above the input row.
    const first = try window.grid().rowText(allocator, 0);
    defer allocator.free(first);
    try std.testing.expect(std.mem.trim(u8, first, " ").len == 0);

    // Without focus the upstream placeholder decoration is not shown.
    repl.render(ui.Rect.fromFloats(0, 0, 60, 4), false, null);
    try window.paintFrame();
    const unfocused = try window.grid().rowText(allocator, 3);
    defer allocator.free(unfocused);
    try std.testing.expect(std.mem.indexOf(u8, unfocused, placeholder_text) == null);
    try std.testing.expect(std.mem.indexOf(u8, unfocused, "▸") != null);
    try std.testing.expectEqual(prompt_span, repl.body.element.?.firstChild().?);
    try std.testing.expectEqual(placeholder_span, prompt_span.nextSibling().?);
    try std.testing.expect(placeholder_span.style().display == .none);

    // Re-focusing reuses the retained prompt and placeholder spans.
    repl.render(ui.Rect.fromFloats(0, 0, 60, 4), true, null);
    try window.paintFrame();
    try std.testing.expectEqual(prompt_span, repl.body.element.?.firstChild().?);
    try std.testing.expectEqual(placeholder_span, prompt_span.nextSibling().?);
    try std.testing.expect(placeholder_span.style().display != .none);
}

test "repl: mounted listener consumes text input but leaves workbench chords" {
    const allocator = std.testing.allocator;
    var window = try ui.Window.init(allocator, .{ .cols = 60, .rows = 4 });
    defer window.deinit();
    const doc = window.document();
    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = 0 },
        .top = .{ .cells = 0 },
        .width = .{ .cells = 60 },
        .height = .{ .cells = 4 },
    });
    doc.setRoot(root);

    var repl = Repl{};
    defer repl.deinit();
    try repl.mount(root);
    repl.render(ui.Rect.fromFloats(0, 0, 60, 4), true, null);
    try window.paintFrame();

    const body = repl.body.element.?;
    // The host routes keys through ViewBody.dispatchKeyTo, which focuses the
    // mounted body before dispatching to its delegated listener.
    var text: ui.KeyEvent = .{ .key = .{ .char = 'a' } };
    try std.testing.expect(repl.body.dispatchKey(&text));
    try std.testing.expectEqual(@as(?*ui.Node, body), doc.focusedElement());

    const focused_text = doc.dispatchKey(.{ .char = 'b' }, .{});
    try std.testing.expectEqual(@as(?*ui.Node, body), focused_text.target);
    try std.testing.expect(focused_text.default_prevented and focused_text.propagation_stopped);

    // Workbench chords and Escape are not claimed by the focused shell.
    const control = doc.dispatchKey(.{ .char = 'c' }, .{ .ctrl = true });
    try std.testing.expect(!control.default_prevented and !control.propagation_stopped);
    const escape = doc.dispatchKey(.escape, .{});
    try std.testing.expect(!escape.default_prevented and !escape.propagation_stopped);
    try std.testing.expectEqual(@as(?*ui.Node, body), doc.focusedElement());
}
