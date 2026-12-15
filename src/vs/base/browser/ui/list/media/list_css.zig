// Port of the row/layout rules in
// `src/vs/base/browser/ui/list/list.css`.
//
// Browser list.css uses descendant selectors, box-sizing, cursor, touch-action
// and scrollbar z-index. The terminal keeps the row positioning/overflow rules;
// scrolling and the bar are owned by `ui.ScrollView`. Selection/hover colors
// remain inline in the renderer because they are theme values, not class rules.
const ui = @import("ui");

pub const base: u16 = 0x01c0;

pub const Class = enum(u16) {
    /// `.monaco-list`
    monaco_list = base,
    /// `.monaco-list-rows`
    monaco_list_rows,
    /// `.monaco-list-row`
    monaco_list_row,
    /// `.selected` trait class, toggled per row from the selection indexes.
    selected,
};

const styles = [_]ui.Style{
    .{
        .position = .relative,
        .width = .{ .percent = 100 },
        .height = .{ .percent = 100 },
        .white_space = .pre,
        .overflow = .hidden,
    },
    .{
        .position = .relative,
        .width = .{ .percent = 100 },
        .height = .{ .percent = 100 },
        .white_space = .pre,
    },
    .{
        .position = .absolute,
        .width = .{ .percent = 100 },
        .overflow = .hidden,
    },
    .{},
};

pub const sheet = ui.css.Sheet{ .base = base, .styles = &styles };
