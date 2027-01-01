// Port of Markdown preview & hover structural CSS rules
// (`vscode/extensions/markdown-language-features/media/markdown.css` and
// `src/vs/base/browser/markdownRenderer.ts` styles).
//
// Browser-only rules omitted: custom properties (`var(--vscode-*)`), font
// families/sizes, box-shadows, border-radius, transitions and descendant
// selectors. The builder applies body.wordWrap pre directly to each pre.
// Theme colors are applied at the host boundary.
const ui = @import("ui");

pub const base: u16 = 0x0330;

pub const Class = enum(u16) {
    markdown_body = base,
    markdown_block,
    markdown_heading,
    markdown_paragraph,
    markdown_code_block,
    markdown_blockquote,
    markdown_list,
    markdown_task_item,
    markdown_link,
    markdown_table,
    markdown_mermaid_wrapper,
    markdown_mermaid_controls,
    markdown_mermaid_button,
    markdown_word_wrap_pre,
};

pub const styles = [_]ui.Style{
    // .markdown-body
    .{
        .display = .block,
        .white_space = .normal,
        .overflow_wrap = .break_word,
        .user_select = .text,
        .pointer = .text,
    },
    // .markdown-block
    .{
        .display = .block,
        .white_space = .normal,
        .overflow_wrap = .break_word,
    },
    // .markdown-heading (h1..h6)
    .{
        .display = .block,
        .white_space = .normal,
        .overflow_wrap = .break_word,
        .bold = true,
    },
    // .markdown-paragraph
    .{
        .display = .block,
        .white_space = .normal,
        .overflow_wrap = .break_word,
    },
    // .markdown-code-block (pre)
    .{
        .position = .relative,
        .display = .block,
        .padding = ui.EdgeDecl.all(1),
        .overflow = .hidden,
    },
    // .markdown-blockquote
    .{
        .display = .block,
        .white_space = .normal,
        .overflow_wrap = .break_word,
    },
    // .markdown-list (ul / ol)
    .{
        .display = .block,
        .white_space = .normal,
        .overflow_wrap = .break_word,
    },
    // .markdown-task-item (li with checkbox replacing bullet)
    .{
        .display = .block,
        .white_space = .normal,
        .overflow_wrap = .break_word,
    },
    // .markdown-link (a)
    .{
        .pointer = .pointer,
        .underline = true,
    },
    // .markdown-table
    .{
        .display = .table,
        .white_space = .normal,
        .overflow_wrap = .break_word,
    },
    // .mermaid-wrapper
    .{
        .position = .relative,
        .display = .flex,
        .justify_content = .center,
        .align_items = .center,
        .overflow = .hidden,
        .padding = ui.EdgeDecl.all(1),
        .pointer = .default,
        .user_select = .none,
    },
    // .mermaid-zoom-controls
    .{
        .position = .absolute,
        .top = .{ .cells = 1 },
        .left = .{ .cells = 0 },
        .display = .flex,
        .flex_direction = .row,
        .justify_content = .flex_end,
        .padding = .{ .right = 1 },
        .gap = .{ .column = 1 },
        .visibility = .hidden,
        .pointer_events = .none,
        .pointer = .default,
        .user_select = .none,
    },
    // .mermaid-zoom-button
    .{
        .height = .{ .cells = 1 },
        .padding = .{ .left = 1, .right = 1 },
        .pointer_events = .auto,
        .pointer = .pointer,
        .user_select = .none,
        .text_align = .center,
    },
    // body.wordWrap pre
    .{ .white_space = .pre_wrap },
};

pub const sheet = ui.css.Sheet{ .base = base, .styles = &styles };
