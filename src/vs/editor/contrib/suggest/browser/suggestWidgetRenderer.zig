// Port of `src/vs/editor/contrib/suggest/browser/suggestWidgetRenderer.ts`.
// The retained ListView supplies the DOM template and its cell geometry.
// Product icons use the terminal presenter. UTF-8 byte matches stay on
// code point boundaries when constructing highlighted label spans.
const std = @import("std");
const ui = @import("ui");
const css = @import("media/suggest_css.zig");
const filters = @import("../../../../base/common/filters.zig");
const codicons = @import("../../../../base/common/codicons.zig");
const icon_presentation = @import("../../../../platform/theme/common/iconPresentation.zig");
const completion = @import("../../../common/languages/completion.zig");
const editor_theme = @import("../../../common/editorTheme.zig");
const languages = @import("../../../common/languages.zig");
const SuggestWidget = @import("suggestWidget.zig").SuggestWidget;
const details = @import("suggestWidgetDetails.zig");

pub const ItemRenderer = struct {
    widget: *SuggestWidget,

    pub fn interface(self: *ItemRenderer) ui.RowRenderer {
        return .{ .context = self, .render_template = renderTemplate, .render_element = renderElement, .dispose_template = disposeTemplate };
    }

    const Template = struct {
        widget: *SuggestWidget,
        index: usize = 0,
        root: *ui.Node,
        icon: *ui.Node,
        left: *ui.Node,
        right: *ui.Node,
        label: *ui.Node,
        signature: *ui.Node,
        detail: *ui.Node,
        read_more: *ui.Node,
    };

    fn renderTemplate(context: *anyopaque, root: *ui.Node) !*anyopaque {
        const self: *ItemRenderer = @ptrCast(@alignCast(context));
        const t = try self.widget.allocator.create(Template);
        errdefer self.widget.allocator.destroy(t);
        try root.addClass(css.Class.row);
        try root.setHoverStyle(.{ .visibility = .visible });
        const icon = try css.append(root, .div, .icon);
        try icon.addClass(css.Class.hidden);
        const contents = try css.append(root, .div, .contents);
        const main = try css.append(contents, .div, .main);
        const symbol = try css.append(main, .div, .suggest_icon);
        const left = try css.append(main, .span, .left);
        const right = try css.append(main, .span, .right);
        const label = try css.append(left, .span, .monaco_icon_label);
        const signature = try css.append(left, .span, .signature_label);
        _ = try css.append(left, .span, .qualifier_label);
        const detail = try css.append(right, .span, .details_label);
        const more = try css.append(right, .span, .read_more);
        t.* = .{ .widget = self.widget, .root = root, .icon = symbol, .left = left, .right = right, .label = label, .signature = signature, .detail = detail, .read_more = more };
        try root.addEventListener(.{ .context = t, .mouse_down = onMouseDown, .wheel = onWheel });
        try more.addEventListener(.{ .context = self.widget, .mouse_down = details.stop, .click = toggle });
        return t;
    }

    fn disposeTemplate(context: *anyopaque, template: *anyopaque) void {
        const self: *ItemRenderer = @ptrCast(@alignCast(context));
        const t: *Template = @ptrCast(@alignCast(template));
        self.widget.allocator.destroy(t);
    }

    fn renderElement(context: *anyopaque, element: *const anyopaque, index: usize, template: *anyopaque, state: ui.RowDetails) !void {
        const self: *ItemRenderer = @ptrCast(@alignCast(context));
        const widget = self.widget;
        const t: *Template = @ptrCast(@alignCast(template));
        const item: *const completion.CompletionItem = @ptrCast(@alignCast(element));
        t.index = index;
        const focused = state.selected;
        const string_label = !item.structured_label and item.label_detail == null and item.label_description == null;
        try css.set(t.root, .focused, focused);
        try css.set(t.root, .string_label, string_label);
        try css.set(t.icon, .focused_icon, focused);
        try css.set(t.icon, .hidden, !widget.show_icons);
        const icon = kindIcon(item.kind);
        var icon_style = t.icon.style();
        icon_style.color = if (focused) null else symbolIconColor(widget, icon);
        try t.icon.setStyle(icon_style);
        try t.icon.setTextContent(if (widget.theme.icons) |icons| icons.resolveIcon(icon) else icon.fallback);
        const prefix = if (widget.model.completionModel()) |model| model.prefix else "";
        try css.set(t.label, .deprecated, item.deprecated);
        try renderLabel(widget.allocator, t.label, item.label, if (item.deprecated) "" else prefix, focused);
        try setSingleLine(widget.allocator, t.signature, item.label_detail orelse "");
        const detail = if (string_label) item.detail else item.label_description;
        try setSingleLine(widget.allocator, t.detail, detail orelse "");
        const visible = widget.show_inline_details and (!string_label or (focused and !widget.details.isVisible()));
        try css.set(t.detail, .hidden, !visible or detail == null);
        try css.set(t.left, .fit_left, widget.fit_width_to_details);
        try css.set(t.right, .fit_right, widget.fit_width_to_details);
        const expandable = details.canExpandCompletionItem(item);
        try css.set(t.right, .can_expand_details, expandable);
        try css.set(t.read_more, .hidden, !focused or !expandable or widget.show_status_bar or widget.details.isVisible());
        const chevron = icon_presentation.codicon(codicons.Codicon.chevronRight, "›");
        try t.read_more.setTextContent(if (widget.theme.icons) |icons| icons.resolveIcon(chevron) else chevron.fallback);
    }

    fn setSingleLine(allocator: std.mem.Allocator, node: *ui.Node, value: []const u8) !void {
        if (std.mem.indexOfAny(u8, value, "\r\n") == null) return node.setTextContent(value);
        const tmp = try allocator.alloc(u8, value.len);
        defer allocator.free(tmp);
        var count: usize = 0;
        for (value) |ch| {
            if (ch == '\r' or ch == '\n') continue;
            tmp[count] = ch;
            count += 1;
        }
        try node.setTextContent(tmp[0..count]);
    }

    fn renderLabel(allocator: std.mem.Allocator, parent: *ui.Node, value: []const u8, prefix: []const u8, focused: bool) !void {
        if (prefix.len == 0) return setSingleLine(allocator, parent, value);
        const match = try filters.fuzzyScoreWithPositions(allocator, prefix, value) orelse return setSingleLine(allocator, parent, value);
        defer match.deinit(allocator);
        parent.clearChildren();
        const doc = parent.ownerDocument();
        var last: usize = 0;
        for (match.positions) |pos| {
            if (pos < last or pos >= value.len or value[pos] & 0xc0 == 0x80) continue;
            if (pos > last) _ = try parent.appendChild(try doc.createText(value[last..pos]));
            var end = pos + 1;
            while (end < value.len and value[end] & 0xc0 == 0x80) end += 1;
            const span = try css.append(parent, .span, if (focused) .focus_highlight else .highlight);
            try span.setTextContent(value[pos..end]);
            last = end;
        }
        if (last < value.len) _ = try parent.appendChild(try doc.createText(value[last..]));
    }

    fn onMouseDown(context: ?*anyopaque, event: *ui.MouseEvent) void {
        const t: *Template = @ptrCast(@alignCast(context orelse return));
        details.stop(null, event);
        if (event.button == .left) t.widget.select(t.index);
    }

    fn toggle(context: ?*anyopaque, event: *ui.MouseEvent) void {
        const widget: *SuggestWidget = @ptrCast(@alignCast(context orelse return));
        details.stop(null, event);
        widget.toggleDetails();
    }

    fn onWheel(context: ?*anyopaque, event: *ui.MouseEvent) void {
        const t: *Template = @ptrCast(@alignCast(context orelse return));
        t.widget.scrollBy(if (event.delta_y > 0) 3 else -3);
        details.stop(null, event);
    }
};

/// A completion row's icon uses its symbol-kind color, except that the
/// focused row's icon keeps `editorSuggestWidget.selectedIconForeground`
/// (the browser's more specific `.focused .codicon` rule).
fn symbolIconColor(widget: *const SuggestWidget, icon: icon_presentation.Icon) ?ui.Color {
    const color_theme = widget.theme.color_theme orelse return null;
    const color_id = languages.SymbolIconColors.foregroundForIcon(icon.theme_icon) orelse return null;
    const color = color_theme.getColor(color_id, true) orelse return null;
    return editor_theme.compositeOver(color, widget.theme.background);
}

/// Upstream kind-to-codicon mapping plus the terminal fallback for each kind.
fn kindIcon(kind: completion.CompletionItemKind) icon_presentation.Icon {
    return switch (kind) {
        .Method => icon_presentation.codicon(codicons.Codicon.symbolMethod, "M"),
        .Function => icon_presentation.codicon(codicons.Codicon.symbolMethod, "ƒ"),
        .Constructor => icon_presentation.codicon(codicons.Codicon.symbolMethod, "C"),
        .Field => icon_presentation.codicon(codicons.Codicon.symbolField, "F"),
        .Variable => icon_presentation.codicon(codicons.Codicon.symbolVariable, "V"),
        .Class => icon_presentation.codicon(codicons.Codicon.symbolClass, "C"),
        .Struct => icon_presentation.codicon(codicons.Codicon.symbolStructure, "S"),
        .Interface => icon_presentation.codicon(codicons.Codicon.symbolInterface, "I"),
        .Module => icon_presentation.codicon(codicons.Codicon.symbolNamespace, "N"),
        .Property => icon_presentation.codicon(codicons.Codicon.symbolProperty, "P"),
        .Event => icon_presentation.codicon(codicons.Codicon.symbolEvent, "E"),
        .Operator => icon_presentation.codicon(codicons.Codicon.symbolOperator, "O"),
        .Unit => icon_presentation.codicon(codicons.Codicon.symbolRuler, "U"),
        .Value => icon_presentation.codicon(codicons.Codicon.symbolEnum, "V"),
        .Constant => icon_presentation.codicon(codicons.Codicon.symbolConstant, "C"),
        .Enum => icon_presentation.codicon(codicons.Codicon.symbolEnum, "E"),
        .EnumMember => icon_presentation.codicon(codicons.Codicon.symbolEnumMember, "E"),
        .Keyword => icon_presentation.codicon(codicons.Codicon.symbolKeyword, "K"),
        .Text => icon_presentation.codicon(codicons.Codicon.symbolKey, "T"),
        .Color => icon_presentation.codicon(codicons.Codicon.symbolColor, "C"),
        .File => icon_presentation.codicon(codicons.Codicon.symbolFile, "F"),
        .Reference => icon_presentation.codicon(codicons.Codicon.goToFile, "R"),
        .Customcolor => icon_presentation.codicon(codicons.Codicon.symbolColor, "C"),
        .Folder => icon_presentation.codicon(codicons.Codicon.folder, "D"),
        .TypeParameter => icon_presentation.codicon(codicons.Codicon.symbolParameter, "T"),
        .User => icon_presentation.codicon(codicons.Codicon.account, "U"),
        .Issue => icon_presentation.codicon(codicons.Codicon.issues, "!"),
        .Tool => icon_presentation.codicon(codicons.Codicon.tools, "T"),
        .Snippet => icon_presentation.codicon(codicons.Codicon.symbolSnippet, "S"),
    };
}

fn kindLetter(kind: completion.CompletionItemKind) []const u8 {
    return switch (kind) {
        .Method => "M",
        .Function => "ƒ",
        .Constructor => "C",
        .Field => "F",
        .Variable => "V",
        .Class => "C",
        .Struct => "S",
        .Interface => "I",
        .Module => "N",
        .Property => "P",
        .Event => "E",
        .Operator => "O",
        .Unit => "U",
        .Value => "V",
        .Constant => "C",
        .Enum => "E",
        .EnumMember => "E",
        .Keyword => "K",
        .Text => "T",
        .Color => "C",
        .File => "F",
        .Reference => "R",
        .Customcolor => "C",
        .Folder => "D",
        .TypeParameter => "T",
        .User => "U",
        .Issue => "!",
        .Tool => "T",
        .Snippet => "S",
    };
}

test "suggestWidget: kind letters" {
    try std.testing.expectEqualStrings("M", kindLetter(.Method));
    try std.testing.expectEqualStrings("K", kindLetter(.Keyword));
    try std.testing.expectEqualStrings("M", kindIcon(.Method).fallback);
    try std.testing.expectEqualStrings("ƒ", kindIcon(.Function).fallback);
    try std.testing.expectEqualStrings("C", kindIcon(.Class).fallback);
    try std.testing.expectEqualStrings("S", kindIcon(.Snippet).fallback);
    try std.testing.expectEqualStrings("symbol-method", kindIcon(.Method).theme_icon.id);
}
