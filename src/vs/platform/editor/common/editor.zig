// Port of the text-editor selection contract from
// `src/vs/platform/editor/common/editor.ts`.
//
// Selection coordinates are one-based UTF-16 line/column values, matching the
// opener contract. Consumers convert them to editor coordinates after the
// target model resolves.
pub const ITextEditorSelection = struct {
    start_line_number: usize,
    start_column: usize,
    end_line_number: ?usize = null,
    end_column: ?usize = null,

    pub fn point(line: usize, column: usize) ITextEditorSelection {
        return .{ .start_line_number = line, .start_column = column };
    }

    pub fn isRange(self: ITextEditorSelection) bool {
        return self.end_line_number != null and self.end_column != null;
    }
};
