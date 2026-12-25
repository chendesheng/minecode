//! Port of
//! `vscode/extensions/markdown-language-features/preview-src/scroll-sync.ts`.
//!
//! Upstream reads DOM rectangles in CSS pixels and `window.scrollY`. The
//! terminal preview stores `Element` geometry in cell rows and passes its
//! current scroll row as `scroll_y`, so the same arithmetic is preserved.

const std = @import("std");
const preview = @import("../src/preview/documentRenderer.zig");
const markdown_dom = @import("../../../vs/editor/common/markdown/markdownDomRenderer.zig");
const SourceLineMap = @import("../src/util/sourceLineMap.zig").SourceLineMap;
const Document = preview.Document;
const Element = preview.Element;

pub const DomDocument = struct {
    allocator: std.mem.Allocator,
    elements: []const markdown_dom.BlockGeometry,
    source_map: SourceLineMap(markdown_dom.BlockGeometry),

    pub fn fromMounted(allocator: std.mem.Allocator, mounted: *const markdown_dom.MountedDocument) !DomDocument {
        const elements = try mounted.collectGeometry(allocator);
        return .{
            .allocator = allocator,
            .elements = elements,
            .source_map = SourceLineMap(markdown_dom.BlockGeometry).init(elements),
        };
    }

    pub fn deinit(self: *DomDocument) void {
        self.allocator.free(self.elements);
    }

    pub fn anchorElement(self: *const DomDocument, fragment: []const u8) ?*const markdown_dom.BlockGeometry {
        const value = if (fragment.len > 0 and fragment[0] == '#') fragment[1..] else fragment;
        if (value.len == 0) return null;
        for (self.elements) |*element| {
            if (element.anchor) |anchor| {
                if (std.ascii.eqlIgnoreCase(anchor, value)) return element;
            }
        }
        return null;
    }
};

pub fn FoundOf(comptime E: type) type {
    return struct {
        previous: ?*const E,
        next: ?*const E = null,
    };
}

pub const Found = FoundOf(Element);

fn ElementOf(comptime DocPtr: type) type {
    const Doc = @typeInfo(DocPtr).pointer.child;
    return std.meta.Elem(@FieldType(Doc, "elements"));
}

pub fn getElementsForSourceLine(document: anytype, target_line: f64) FoundOf(ElementOf(@TypeOf(document))) {
    const result = document.source_map.getElementsForSourceLine(target_line);
    return .{ .previous = result.previous, .next = result.next };
}

pub fn getElementsForSourceLineRange(document: *Document, start_line: f64, end_line: f64) []const *const Element {
    const range_start = @floor(start_line);
    const range_end = @max(range_start + 1, @ceil(end_line));
    var result: std.ArrayList(*const Element) = .empty;
    const lines = document.elements[0..];
    for (lines, 0..) |*element, index| {
        if (element.line < 0) continue;
        const next = if (index + 1 < lines.len) &lines[index + 1] else null;
        const element_start = element.line;
        const element_end = if (element.source_end_line > element.line)
            element.source_end_line + 1
        else if (next != null and next.?.line > element.line)
            next.?.line
        else
            element.line + 1;
        if (rangesIntersect(range_start, range_end, element_start, element_end)) {
            result.append(document.arena.allocator(), element) catch return &.{};
        }
    }
    return result.toOwnedSlice(document.arena.allocator()) catch &.{};
}

fn rangesIntersect(start_a: f64, end_a: f64, start_b: f64, end_b: f64) bool {
    return start_a < end_b and start_b < end_a;
}

/// Finds the elements at a viewport-relative page offset. `offset` is the
/// absolute page offset; `scroll_y` is the preview's top row.
pub fn getLineElementsAtPageOffset(document: anytype, offset: f64, scroll_y: f64) FoundOf(ElementOf(@TypeOf(document))) {
    const lines = document.elements;
    if (lines.len == 0) return .{ .previous = null };
    const position = offset - scroll_y;
    var lo: usize = 0;
    var hi = lines.len - 1;
    while (lo < hi) {
        const mid = lo + (hi - lo - 1) / 2;
        const bounds = getElementBounds(&lines[mid], scroll_y);
        if (bounds.top + bounds.height >= position) {
            hi = mid;
        } else {
            lo = mid + 1;
        }
    }
    const hi_element = &lines[hi];
    const hi_bounds = getElementBounds(hi_element, scroll_y);
    if (hi >= 1 and hi_bounds.top > position) {
        return .{ .previous = &lines[hi - 1], .next = hi_element };
    }
    if (hi > 1 and hi + 1 < lines.len and hi_bounds.top + hi_bounds.height > position) {
        return .{ .previous = hi_element, .next = &lines[hi + 1] };
    }
    return .{ .previous = hi_element };
}

const Bounds = struct { top: f64, height: f64, padding_top: f64 = 0, padding_bottom: f64 = 0 };

fn getElementBounds(element: anytype, scroll_y: f64) Bounds {
    return .{ .top = element.top - scroll_y, .height = element.height };
}

fn getContentBounds(element: anytype, scroll_y: f64) Bounds {
    return .{
        .top = element.content_top - scroll_y,
        .height = element.content_height,
    };
}

/// Returns the absolute scroll offset that reveals `line`.
pub fn scrollToRevealSourceLine(document: anytype, line: f64, scroll_y: f64) ?f64 {
    if (line <= 0) return 0;
    if (std.math.isNan(line)) return null;
    const found = getElementsForSourceLine(document, line);
    const previous = found.previous orelse return null;
    const rect = getElementBounds(previous, scroll_y);
    const previous_top = rect.top;
    const source_end = previous.source_end_line;

    if (source_end > previous.line) {
        if (line < source_end) {
            const content = getContentBounds(previous, scroll_y);
            const progress = (line - previous.line) / (source_end - previous.line);
            return scroll_y + content.top + content.height * progress;
        } else if (found.next) |next| {
            if (next.line != previous.line) {
                const progress = (line - source_end) / (next.line - source_end);
                const element_end = scroll_y + previous_top + rect.height;
                const next_top = next.top;
                return element_end + progress * (next_top - element_end);
            }
        }
        return scroll_y + previous_top + rect.height;
    }

    if (found.next) |next| {
        if (next.line != previous.line) {
            const progress = (line - previous.line) / (next.line - previous.line);
            const element_end = scroll_y + previous_top + rect.height;
            const next_top = next.top;
            return element_end + progress * (next_top - element_end);
        }
    }

    const progress = line - @floor(line);
    return scroll_y + previous_top + rect.height * progress;
}

/// Returns a fractional 0-based source line for an absolute page offset.
pub fn getEditorLineNumberForPageOffset(document: anytype, offset: f64, scroll_y: f64) ?f64 {
    const found = getLineElementsAtPageOffset(document, offset, scroll_y);
    const previous = found.previous orelse return null;
    if (previous.line < 0) return 0;
    const previous_bounds = getElementBounds(previous, scroll_y);
    const offset_from_previous = offset - scroll_y - previous_bounds.top;

    if (previous.source_end_line > previous.line) {
        const content = getContentBounds(previous, scroll_y);
        const offset_from_content = offset - scroll_y - content.top;
        if (offset_from_content >= 0 and offset_from_content <= content.height) {
            const progress = offset_from_content / content.height;
            return previous.line + progress * (previous.source_end_line - previous.line);
        } else if (found.next) |next| {
            if (offset_from_content > content.height) {
                const gap_offset = offset_from_content - content.height;
                const next_bounds = getElementBounds(next, scroll_y);
                const content_end = content.top + content.height;
                const gap_height = next_bounds.top - content_end;
                const progress = if (gap_height == 0) 0 else gap_offset / gap_height;
                return previous.source_end_line + progress * (next.line - previous.source_end_line);
            }
        }
    }

    if (found.next) |next| {
        const next_bounds = getElementBounds(next, scroll_y);
        const denominator = next_bounds.top - previous_bounds.top;
        const progress = if (denominator == 0) 0 else offset_from_previous / denominator;
        return previous.line + progress * (next.line - previous.line);
    }
    const progress = if (previous_bounds.height == 0) 0 else offset_from_previous / previous_bounds.height;
    return previous.line + progress;
}

pub fn getLineElementForFragment(document: anytype, fragment: []const u8) ?*const ElementOf(@TypeOf(document)) {
    return document.anchorElement(fragment);
}

test "scrollSync: source line mapping uses block boundaries" {
    var content = try @import("../../../vs/editor/common/markdown/markdownTerminalRenderer.zig").parseDocument(
        std.testing.allocator,
        std.testing.io,
        "# one\n\ntwo\n\n### three",
        .{},
    );
    defer content.deinit();
    var document = try preview.build(std.testing.allocator, &content, 40, .{});
    defer document.deinit();

    const first = getElementsForSourceLine(&document, 0);
    try std.testing.expect(first.previous != null);
    try std.testing.expectEqual(@as(f64, 0), first.previous.?.line);
    const later = getElementsForSourceLine(&document, 3);
    try std.testing.expect(later.previous.?.line <= 3);
}

test "scrollSync: anchors and multi-line code blocks map" {
    var content = try @import("../../../vs/editor/common/markdown/markdownTerminalRenderer.zig").parseDocument(
        std.testing.allocator,
        std.testing.io,
        "# One\n\n```zig\nconst a = 1;\nconst b = 2;\n```\n\n## Two",
        .{},
    );
    defer content.deinit();
    var document = try preview.build(std.testing.allocator, &content, 40, .{});
    defer document.deinit();

    const two = getLineElementForFragment(&document, "two");
    try std.testing.expect(two != null);
    try std.testing.expectEqual(@as(f64, 7), two.?.line);

    const code = getElementsForSourceLine(&document, 3);
    try std.testing.expect(code.previous != null);
    try std.testing.expect(code.previous.?.code);
    const target = scrollToRevealSourceLine(&document, 4, 0);
    try std.testing.expect(target != null);
    try std.testing.expect(target.? > 0);
}

test "scrollSync: page offset maps back to a fractional line" {
    var content = try @import("../../../vs/editor/common/markdown/markdownTerminalRenderer.zig").parseDocument(
        std.testing.allocator,
        std.testing.io,
        "# one\n\nparagraph\n\n## two",
        .{},
    );
    defer content.deinit();
    var document = try preview.build(std.testing.allocator, &content, 40, .{});
    defer document.deinit();

    const line = getEditorLineNumberForPageOffset(&document, 0, 0);
    try std.testing.expect(line != null);
    try std.testing.expectEqual(@as(f64, 0), line.?);
    const target = scrollToRevealSourceLine(&document, 4, 0);
    try std.testing.expect(target != null);
}

test "scrollSync: DomDocument computes geometry from live UI layout boxes" {
    const ui = @import("ui");
    const markdown_css = @import("../../../vs/editor/common/markdown/markdown_css.zig");
    const allocator = std.testing.allocator;
    var content = try @import("../../../vs/editor/common/markdown/markdownTerminalRenderer.zig").parseDocument(
        allocator,
        std.testing.io,
        "# One\n\n```zig\nconst a = 1;\nconst b = 2;\n```\n\n## Two",
        .{},
    );
    defer content.deinit();

    var window = try ui.Window.init(allocator, .{ .cols = 40, .rows = 20 });
    defer window.deinit();
    const doc = window.document();
    _ = try doc.registerSheet(markdown_css.sheet);
    const root = try doc.createElement(.div);
    try root.setStyle(.{ .width = .{ .percent = 100 }, .height = .{ .percent = 100 } });
    doc.setRoot(root);

    var mounted = try markdown_dom.renderContent(allocator, doc, root, &content, .{});
    defer mounted.deinit();
    try window.ensureLayout();

    var dom_doc = try DomDocument.fromMounted(allocator, &mounted);
    defer dom_doc.deinit();

    const two = getLineElementForFragment(&dom_doc, "two");
    try std.testing.expect(two != null);
    try std.testing.expectEqual(@as(f64, 7), two.?.line);
    const target = scrollToRevealSourceLine(&dom_doc, 7, 0);
    try std.testing.expect(target != null);
    try std.testing.expect(target.? > 0);
}
