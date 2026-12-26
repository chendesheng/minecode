// Port of `src/vs/editor/contrib/suggest/browser/media/suggest.css`.
// Terminal cells replace pixel padding, fixed font metrics and icon glyphs.
// A 1px outline does not consume a text row. Shadows, radii, opacity,
// pseudo-elements and selectors are omitted. The renderer attaches state
// classes explicitly and uses the DOM hover chain for the chevron.
// A non-shrinking final flex cell reserves the right-aligned chevron,
// since the grid cannot overlay a glyph on part of the preceding cell.
const ui = @import("ui");
const IColorTheme = @import("../../../../../platform/theme/common/themeService.zig").IColorTheme;

pub const Theme = struct {
    background: ui.Color = .{ .r = 30, .g = 31, .b = 38 },
    foreground: ui.Color = .{ .r = 220, .g = 220, .b = 220 },
    dim_foreground: ui.Color = .{ .r = 140, .g = 142, .b = 150 },
    selected_background: ui.Color = .{ .r = 58, .g = 62, .b = 82 },
    selected_foreground: ui.Color = .{ .r = 255, .g = 255, .b = 255 },
    scrollbar_foreground: ui.Color = .{ .r = 160, .g = 160, .b = 170 },
    icons: ?@import("../../../../../platform/theme/common/iconPresentation.zig").IIconPresenter = null,
    color_theme: ?IColorTheme = null,
    border: ui.Color = .{ .r = 69, .g = 69, .b = 69 },
    focus_border: ui.Color = .{ .r = 0, .g = 122, .b = 204 },
    selected_icon: ui.Color = .{ .r = 255, .g = 255, .b = 255 },
    status_foreground: ui.Color = .{ .r = 204, .g = 204, .b = 204 },
    highlight: ui.Color = .{ .r = 140, .g = 142, .b = 150 },
    focus_highlight: ui.Color = .{ .r = 140, .g = 142, .b = 150 },
};

pub const base: u16 = 0x0220;
pub const Class = enum(u16) {
    suggest_widget = base,
    message,
    tree,
    monaco_list,
    row,
    focused,
    icon,
    contents,
    main,
    suggest_icon,
    left,
    right,
    monaco_icon_label,
    signature_label,
    qualifier_label,
    details_label,
    highlight,
    focus_highlight,
    deprecated,
    read_more,
    hidden,
    suggest_status_bar,
    with_status_bar,
    action_label,
    suggest_details_container,
    suggest_details,
    body,
    header,
    close,
    type_label,
    docs,
    markdown_docs,
    focused_icon,
    string_label,
    can_expand_details,
    shows_details,
    no_type,
    detail_and_doc,
    fit_width_to_details,
    fit_left,
    fit_right,
    no_icons,
    status_actions,
};

const full: ui.Dimension = .{ .percent = 100 };
const one: ui.Dimension = .{ .cells = 1 };

fn rules(t: Theme) [@backingInt(Class.status_actions) - base + 1]ui.Style {
    return .{
        .{ .width = full, .height = full, .display = .flex, .flex_direction = .column, .background = t.background, .color = t.foreground, .user_select = .none, .overflow = .hidden, .z_index = 40 },
        .{ .padding = .{ .left = 2 }, .white_space = .pre, .height = one },
        .{ .width = full, .flex_grow = 1, .overflow = .hidden },
        .{ .position = .relative, .width = full, .height = full, .user_select = .none },
        .{ .display = .flex, .white_space = .nowrap, .pointer = .pointer },
        .{ .background = t.selected_background, .color = t.selected_foreground },
        .{ .width = .{ .cells = 2 }, .height = one },
        .{ .flex_grow = 1, .height = full, .overflow = .hidden },
        .{ .display = .flex, .width = full, .height = one, .overflow = .hidden, .white_space = .pre, .justify_content = .space_between },
        .{ .width = .{ .cells = 3 }, .height = one, .padding = .{ .left = 1 }, .flex_shrink = 0, .color = t.dim_foreground },
        .{ .display = .flex, .flex_grow = 1, .flex_shrink = 1, .overflow = .hidden },
        .{ .display = .flex, .flex_shrink = 4, .max_width = .{ .percent = 70 }, .overflow = .hidden },
        .{ .overflow = .hidden, .text_overflow = .ellipsis, .white_space = .pre },
        .{ .overflow = .hidden, .text_overflow = .ellipsis, .dim = true },
        .{ .overflow = .hidden, .text_overflow = .ellipsis, .dim = true },
        .{ .white_space = .nowrap, .padding = .{ .left = 1 }, .overflow = .hidden, .text_overflow = .ellipsis },
        .{ .bold = true, .color = t.highlight },
        .{ .bold = true, .color = t.focus_highlight },
        .{ .strikethrough = true, .dim = true },
        .{ .flex_shrink = 0, .width = one, .height = one, .pointer = .pointer, .visibility = .hidden },
        .{ .display = .none },
        .{ .display = .none, .height = one, .width = full, .flex_shrink = 0, .justify_content = .space_between, .overflow = .hidden, .white_space = .pre },
        .{ .display = .flex },
        .{ .color = t.status_foreground, .pointer = .pointer, .white_space = .pre },
        .{ .width = full, .height = full, .z_index = 41 },
        .{ .display = .flex, .flex_direction = .column, .background = t.background, .color = t.foreground, .width = full, .height = full, .user_select = .text, .overflow = .hidden, .pointer = .default },
        .{ .width = full, .height = full, .position = .relative, .overflow = .hidden },
        .{ .flex_shrink = 0, .white_space = .pre_wrap },
        .{ .position = .absolute, .top = .{ .cells = 0 }, .height = one, .width = .{ .cells = 2 }, .text_align = .center, .pointer = .pointer, .user_select = .none, .z_index = 1 },
        .{ .padding = .{ .left = 1, .right = 2 }, .white_space = .pre_wrap, .overflow_wrap = .break_word },
        .{ .padding = .{ .left = 1, .right = 1 }, .white_space = .pre_wrap, .overflow_wrap = .break_word },
        .{ .display = .flex, .flex_direction = .column, .width = full, .flex_shrink = 0 },
        .{ .color = t.selected_icon },
        .{},
        .{},
        .{},
        .{},
        .{},
        .{},
        .{ .flex_shrink = 0 },
        .{ .max_width = full },
        .{},
        .{ .display = .flex, .flex_shrink = 0 },
    };
}

const styles = rules(.{});
pub const sheet = ui.css.Sheet{ .base = base, .styles = &styles };

pub fn registerTheme(doc: *ui.Document, theme: Theme) !void {
    const themed = rules(theme);
    _ = try doc.registerSheet(.{ .base = base, .styles = &themed });
}

pub fn append(parent: *ui.Node, tag: ui.dom.Tag, class: Class) !*ui.Node {
    const node = try parent.ownerDocument().createElement(tag);
    try node.addClass(class);
    return parent.appendChild(node);
}

pub fn set(node: *ui.Node, class: Class, enabled: bool) !void {
    if (enabled) {
        try node.addClass(class);
    } else node.removeClass(class);
}
