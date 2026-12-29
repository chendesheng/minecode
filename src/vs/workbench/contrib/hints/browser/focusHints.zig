// Minecode workbench focus-hints contribution (`F4` window-wide DOM hints and
// editor word-hint presentation). This is a Minecode-specific workbench feature
// built on `ui.hint_overlay` and `src/vs/editor/contrib/hints/browser/wordHints.zig`.
const std = @import("std");
const ui = @import("ui");
const tree_css = @import("../../../../base/browser/ui/tree/media/tree_css.zig");
const Range = @import("../../../../editor/common/core/range.zig").Range;
const word_hints = @import("../../../../editor/contrib/hints/browser/wordHints.zig");
const IEditorView = @import("../../../../editor/browser/widget/codeEditor/terminalEditorView.zig").IEditorView;

pub const Area = enum { activitybar, sidebar, editor, panel, statusbar };

pub const Action = union(enum) {
    none,
    area: Area,
    click: ui.Rect,
    dom: struct { rect: ui.Rect, focusable: bool },
    // The overlay can outlive a tab. Resolve the identity against the
    // mounted views again before touching the chosen editor.
    word: struct { view: *IEditorView, range: Range, version: u32 },
};

pub const HintNode = ui.hint_overlay.HintNode(Action);
pub const Overlay = ui.hint_overlay.Overlay(Action);

fn isTreeRow(node: *const ui.Node) bool {
    return node.hasClass(tree_css.Class.monaco_tl_row);
}

/// Build one flat level containing every visible focusable/interactive DOM
/// node in `viewport` (including workbench tree rows).
pub fn buildFlatTargets(allocator: std.mem.Allocator, doc: *ui.Document, viewport: ui.Rect) ![]const *HintNode {
    const candidates = try ui.hint_overlay.collectDomTargets(allocator, doc, viewport, isTreeRow);
    defer allocator.free(candidates);
    if (candidates.len == 0) return &.{};
    const result = try allocator.alloc(*HintNode, candidates.len);
    for (candidates, 0..) |candidate, index| {
        const node = try allocator.create(HintNode);
        node.* = .{
            .rect = candidate.rect,
            .action = .{ .dom = .{ .rect = candidate.rect, .focusable = candidate.focusable } },
        };
        result[index] = node;
    }
    return result;
}

/// Include controls whose activation is delegated to the containing part.
/// Use the same ancestor clips as the DOM pass, including status bar groups.
pub const Chrome = struct {
    panel: *const @import("../../../browser/parts/panel/panelPart.zig").PanelPart,
    sidebar: *const @import("../../../browser/parts/sidebar/sidebarPart.zig").SidebarPart,
    statusbar: *const @import("../../../browser/parts/statusbar/statusbarPart.zig").StatusbarPart,

    pub fn appendTargets(self: Chrome, targets: *std.ArrayList(*HintNode), allocator: std.mem.Allocator, viewport: ui.Rect) !void {
        const visible = ui.hint_overlay.visibleTargetRect;
        for (self.panel.title_nodes.items) |tab| try appendClickHint(targets, allocator, visible(tab.node, viewport));
        for (self.panel.title_action_nodes.items) |action| try appendClickHint(targets, allocator, visible(action.node, viewport));
        for (self.sidebar.title_nodes.items) |tab| try appendClickHint(targets, allocator, visible(tab.node, viewport));
        for (self.sidebar.bar_nodes.items) |button| try appendClickHint(targets, allocator, visible(button.node, viewport));
        for (self.statusbar.nodes.items) |entry| try appendClickHint(targets, allocator, visible(entry.label_node, viewport));
    }
};

pub fn appendClickHint(targets: *std.ArrayList(*HintNode), allocator: std.mem.Allocator, rect: ui.Rect) !void {
    if (rect.floatW() <= 0 or rect.floatH() <= 0) return;
    const x = rect.x.snap();
    const y = rect.y.snap();
    for (targets.items) |existing| {
        if (existing.rect.x.snap() == x and existing.rect.y.snap() == y) return;
    }
    const node = try allocator.create(HintNode);
    node.* = .{ .rect = rect, .action = .{ .click = rect } };
    try targets.append(allocator, node);
}

pub fn buildWordHintTargets(
    allocator: std.mem.Allocator,
    view: *IEditorView,
) ![]const *HintNode {
    const surface = view.surfaceContext();
    const version = view.editor.model.getVersionId();
    const words = try word_hints.visibleWordRects(allocator, view);
    if (words.len == 0) return &.{};
    const nodes = try allocator.alloc(*HintNode, words.len);
    for (words, 0..) |word, index| {
        const node = try allocator.create(HintNode);
        node.* = .{
            .rect = ui.Rect.fromFloats(
                @as(f64, @floatFromInt(surface.x)) + @as(f64, @floatFromInt(word.cell.col)),
                @as(f64, @floatFromInt(surface.y)) + @as(f64, @floatFromInt(word.cell.row)),
                1,
                1,
            ),
            .action = .{ .word = .{ .view = view, .range = word.range, .version = version } },
        };
        nodes[index] = node;
    }
    return nodes;
}
