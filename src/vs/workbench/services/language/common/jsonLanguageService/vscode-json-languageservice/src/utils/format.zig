// Port of `vscode-json-languageservice/src/utils/format.ts`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const jsonc = @import("../../../jsonc-parser/src/main.zig");
const types = @import("../jsonLanguageTypes.zig");
const TextDocument = @import("../textDocument.zig").TextDocument;

pub fn format(allocator: Allocator, document_to_format: *TextDocument, formatting_options: types.FormattingOptions, formatting_range: ?types.Range) ![]types.TextEdit {
    var range: ?jsonc.Range = null;
    if (formatting_range) |r| {
        const offset = document_to_format.offsetAt(r.start);
        const end = document_to_format.offsetAt(r.end);
        range = .{ .offset = offset, .length = if (end >= offset) end - offset else 0 };
    }
    const raw_edits = try jsonc.format(allocator, document_to_format.getText(), range, .{
        .tab_size = formatting_options.tab_size,
        .insert_spaces = formatting_options.insert_spaces,
        .insert_final_newline = formatting_options.insert_final_newline,
        .eol = "\n",
        .keep_lines = formatting_options.keep_lines,
    });
    defer jsonc.freeEdits(allocator, raw_edits);

    var result = try allocator.alloc(types.TextEdit, raw_edits.len);
    var built: usize = 0;
    errdefer {
        for (result[0..built]) |*e| e.deinit(allocator);
        allocator.free(result);
    }
    for (raw_edits, 0..) |e, i| {
        result[i] = types.TextEdit.replace(
            types.Range.create(document_to_format.positionAt(e.offset), document_to_format.positionAt(e.offset + e.length)),
            try allocator.dupe(u8, e.content),
        );
        built = i + 1;
    }
    return result;
}
