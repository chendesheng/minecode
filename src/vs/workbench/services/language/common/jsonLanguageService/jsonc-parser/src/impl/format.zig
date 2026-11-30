// Port of `node-jsonc-parser/src/impl/format.ts`.
//
// All offsets and lengths are 0-based UTF-8 byte counts.

const std = @import("std");
const Allocator = std.mem.Allocator;
const main = @import("../main.zig");
const Range = main.Range;
const FormattingOptions = main.FormattingOptions;
const Edit = main.Edit;
const SyntaxKind = main.SyntaxKind;
const ScanError = main.ScanError;
const scanner_mod = @import("scanner.zig");
const intern = @import("../stringIntern.zig");

pub fn format(allocator: Allocator, document_text: []const u8, range: ?Range, options: FormattingOptions) ![]Edit {
    var initial_indent_level: usize = 0;
    var format_text: []const u8 = undefined;
    var format_text_start: usize = 0;
    var range_start: usize = 0;
    var range_end: usize = 0;

    if (range) |r| {
        range_start = r.offset;
        range_end = range_start + r.length;

        format_text_start = range_start;
        while (format_text_start > 0 and !isEOL(document_text, format_text_start - 1)) {
            format_text_start -= 1;
        }
        var end_offset = range_end;
        while (end_offset < document_text.len and !isEOL(document_text, end_offset)) {
            end_offset += 1;
        }
        format_text = document_text[format_text_start..end_offset];
        initial_indent_level = computeIndentLevel(format_text, options);
    } else {
        format_text = document_text;
        initial_indent_level = 0;
        format_text_start = 0;
        range_start = 0;
        range_end = document_text.len;
    }

    const eol = getEOL(options, document_text);
    const supported_eol = intern.SupportedEOL.fromSlice(eol);

    var number_line_breaks: usize = 0;
    var indent_level: isize = 0;

    const tab_size = if (options.tab_size) |ts| (if (ts == 0) 4 else ts) else 4;
    var owned_indent: ?[]u8 = null;
    defer if (owned_indent) |buf| allocator.free(buf);
    const indent_value: []const u8 = if (options.insert_spaces) blk: {
        if (tab_size < intern.cached_spaces.len) {
            break :blk intern.cached_spaces[tab_size];
        } else {
            owned_indent = try repeat(allocator, " ", tab_size);
            break :blk owned_indent.?;
        }
    } else "\t";
    const indent_type: intern.IndentType = if (std.mem.eql(u8, indent_value, "\t")) .tab else .space;

    var sc = scanner_mod.createScanner(allocator, format_text, false);
    defer sc.deinit();
    var has_error = false;

    var edit_operations: std.ArrayListUnmanaged(Edit) = .empty;
    errdefer {
        for (edit_operations.items) |e| allocator.free(e.content);
        edit_operations.deinit(allocator);
    }

    const Helper = struct {
        fn newLinesAndIndent(
            alloc: Allocator,
            n_breaks: usize,
            eol_str: []const u8,
            sup_eol: ?intern.SupportedEOL,
            ind_type: intern.IndentType,
            ind_val: []const u8,
            init_level: usize,
            cur_level: isize,
        ) ![]u8 {
            const total_level: usize = if (cur_level + @as(isize, @intCast(init_level)) > 0)
                @intCast(cur_level + @as(isize, @intCast(init_level)))
            else
                0;
            if (n_breaks > 1) {
                var out: std.ArrayListUnmanaged(u8) = .empty;
                errdefer out.deinit(alloc);
                for (0..n_breaks) |_| try out.appendSlice(alloc, eol_str);
                for (0..total_level) |_| try out.appendSlice(alloc, ind_val);
                return out.toOwnedSlice(alloc);
            }
            const amount = ind_val.len * total_level;
            if (amount == 0) return alloc.dupe(u8, eol_str);
            if (sup_eol) |se| {
                if (intern.cached_break_lines_with_spaces.get(ind_type, se, amount)) |cached| {
                    return alloc.dupe(u8, cached);
                }
            }
            var out: std.ArrayListUnmanaged(u8) = .empty;
            errdefer out.deinit(alloc);
            try out.appendSlice(alloc, eol_str);
            for (0..total_level) |_| try out.appendSlice(alloc, ind_val);
            return out.toOwnedSlice(alloc);
        }

        fn scanNext(sc_ptr: *scanner_mod.JSONScanner, keep_lines: bool, n_breaks: *usize, err_flag: *bool) SyntaxKind {
            var token = sc_ptr.scan();
            n_breaks.* = 0;
            while (token == .Trivia or token == .LineBreakTrivia) {
                if (token == .LineBreakTrivia and keep_lines) {
                    n_breaks.* += 1;
                } else if (token == .LineBreakTrivia) {
                    n_breaks.* = 1;
                }
                token = sc_ptr.scan();
            }
            err_flag.* = token == .Unknown or sc_ptr.getTokenError() != .None;
            return token;
        }

        fn addEdit(
            alloc: Allocator,
            ops: *std.ArrayListUnmanaged(Edit),
            doc: []const u8,
            err_flag: bool,
            has_range: bool,
            r_start: usize,
            r_end: usize,
            text: []const u8,
            start_offset: usize,
            end_offset: usize,
        ) !void {
            if (!err_flag and (!has_range or (start_offset < r_end and end_offset > r_start)) and !std.mem.eql(u8, doc[start_offset..end_offset], text)) {
                try ops.append(alloc, .{
                    .offset = start_offset,
                    .length = end_offset - start_offset,
                    .content = try alloc.dupe(u8, text),
                });
            }
        }
    };

    var first_token = Helper.scanNext(&sc, options.keep_lines, &number_line_breaks, &has_error);
    if (options.keep_lines and number_line_breaks > 0) {
        const breaks = try repeat(allocator, eol, number_line_breaks);
        defer allocator.free(breaks);
        try Helper.addEdit(allocator, &edit_operations, document_text, has_error, range != null, range_start, range_end, breaks, 0, 0);
    }

    if (first_token != .EOF) {
        const first_token_start = sc.getTokenOffset() + format_text_start;
        if (options.insert_spaces and indent_value.len * initial_indent_level < intern.cached_spaces.len) {
            try Helper.addEdit(allocator, &edit_operations, document_text, has_error, range != null, range_start, range_end, intern.cached_spaces[indent_value.len * initial_indent_level], format_text_start, first_token_start);
        } else {
            const initial_indent = try repeat(allocator, indent_value, initial_indent_level);
            defer allocator.free(initial_indent);
            try Helper.addEdit(allocator, &edit_operations, document_text, has_error, range != null, range_start, range_end, initial_indent, format_text_start, first_token_start);
        }
    }

    while (first_token != .EOF) {
        var first_token_end = sc.getTokenOffset() + sc.getTokenLength() + format_text_start;
        var second_token = Helper.scanNext(&sc, options.keep_lines, &number_line_breaks, &has_error);
        var replace_owned: ?[]u8 = null;
        defer if (replace_owned) |buf| allocator.free(buf);
        var replace_content: []const u8 = "";
        var needs_line_break = false;

        while (number_line_breaks == 0 and (second_token == .LineCommentTrivia or second_token == .BlockCommentTrivia)) {
            const comment_token_start = sc.getTokenOffset() + format_text_start;
            try Helper.addEdit(allocator, &edit_operations, document_text, has_error, range != null, range_start, range_end, intern.cached_spaces[1], first_token_end, comment_token_start);
            first_token_end = sc.getTokenOffset() + sc.getTokenLength() + format_text_start;
            needs_line_break = second_token == .LineCommentTrivia;
            if (replace_owned) |buf| {
                allocator.free(buf);
                replace_owned = null;
            }
            if (needs_line_break) {
                replace_owned = try Helper.newLinesAndIndent(allocator, number_line_breaks, eol, supported_eol, indent_type, indent_value, initial_indent_level, indent_level);
                replace_content = replace_owned.?;
            } else {
                replace_content = "";
            }
            second_token = Helper.scanNext(&sc, options.keep_lines, &number_line_breaks, &has_error);
        }

        if (second_token == .CloseBraceToken) {
            if (first_token != .OpenBraceToken) indent_level -= 1;
            if ((options.keep_lines and number_line_breaks > 0) or (!options.keep_lines and first_token != .OpenBraceToken)) {
                if (replace_owned) |buf| allocator.free(buf);
                replace_owned = try Helper.newLinesAndIndent(allocator, number_line_breaks, eol, supported_eol, indent_type, indent_value, initial_indent_level, indent_level);
                replace_content = replace_owned.?;
            } else if (options.keep_lines) {
                replace_content = intern.cached_spaces[1];
            }
        } else if (second_token == .CloseBracketToken) {
            if (first_token != .OpenBracketToken) indent_level -= 1;
            if ((options.keep_lines and number_line_breaks > 0) or (!options.keep_lines and first_token != .OpenBracketToken)) {
                if (replace_owned) |buf| allocator.free(buf);
                replace_owned = try Helper.newLinesAndIndent(allocator, number_line_breaks, eol, supported_eol, indent_type, indent_value, initial_indent_level, indent_level);
                replace_content = replace_owned.?;
            } else if (options.keep_lines) {
                replace_content = intern.cached_spaces[1];
            }
        } else {
            switch (first_token) {
                .OpenBracketToken, .OpenBraceToken => {
                    indent_level += 1;
                    if ((options.keep_lines and number_line_breaks > 0) or !options.keep_lines) {
                        if (replace_owned) |buf| allocator.free(buf);
                        replace_owned = try Helper.newLinesAndIndent(allocator, number_line_breaks, eol, supported_eol, indent_type, indent_value, initial_indent_level, indent_level);
                        replace_content = replace_owned.?;
                    } else {
                        replace_content = intern.cached_spaces[1];
                    }
                },
                .CommaToken => {
                    if ((options.keep_lines and number_line_breaks > 0) or !options.keep_lines) {
                        if (replace_owned) |buf| allocator.free(buf);
                        replace_owned = try Helper.newLinesAndIndent(allocator, number_line_breaks, eol, supported_eol, indent_type, indent_value, initial_indent_level, indent_level);
                        replace_content = replace_owned.?;
                    } else {
                        replace_content = intern.cached_spaces[1];
                    }
                },
                .LineCommentTrivia => {
                    if (replace_owned) |buf| allocator.free(buf);
                    replace_owned = try Helper.newLinesAndIndent(allocator, number_line_breaks, eol, supported_eol, indent_type, indent_value, initial_indent_level, indent_level);
                    replace_content = replace_owned.?;
                },
                .BlockCommentTrivia => {
                    if (number_line_breaks > 0) {
                        if (replace_owned) |buf| allocator.free(buf);
                        replace_owned = try Helper.newLinesAndIndent(allocator, number_line_breaks, eol, supported_eol, indent_type, indent_value, initial_indent_level, indent_level);
                        replace_content = replace_owned.?;
                    } else if (!needs_line_break) {
                        replace_content = intern.cached_spaces[1];
                    }
                },
                .ColonToken => {
                    if (options.keep_lines and number_line_breaks > 0) {
                        if (replace_owned) |buf| allocator.free(buf);
                        replace_owned = try Helper.newLinesAndIndent(allocator, number_line_breaks, eol, supported_eol, indent_type, indent_value, initial_indent_level, indent_level);
                        replace_content = replace_owned.?;
                    } else if (!needs_line_break) {
                        replace_content = intern.cached_spaces[1];
                    }
                },
                .StringLiteral => {
                    if (options.keep_lines and number_line_breaks > 0) {
                        if (replace_owned) |buf| allocator.free(buf);
                        replace_owned = try Helper.newLinesAndIndent(allocator, number_line_breaks, eol, supported_eol, indent_type, indent_value, initial_indent_level, indent_level);
                        replace_content = replace_owned.?;
                    } else if (second_token == .ColonToken and !needs_line_break) {
                        replace_content = "";
                    }
                },
                .NullKeyword, .TrueKeyword, .FalseKeyword, .NumericLiteral, .CloseBraceToken, .CloseBracketToken => {
                    if (options.keep_lines and number_line_breaks > 0) {
                        if (replace_owned) |buf| allocator.free(buf);
                        replace_owned = try Helper.newLinesAndIndent(allocator, number_line_breaks, eol, supported_eol, indent_type, indent_value, initial_indent_level, indent_level);
                        replace_content = replace_owned.?;
                    } else {
                        if ((second_token == .LineCommentTrivia or second_token == .BlockCommentTrivia) and !needs_line_break) {
                            replace_content = intern.cached_spaces[1];
                        } else if (second_token != .CommaToken and second_token != .EOF) {
                            has_error = true;
                        }
                    }
                },
                .Unknown => {
                    has_error = true;
                },
                else => {},
            }
            if (number_line_breaks > 0 and (second_token == .LineCommentTrivia or second_token == .BlockCommentTrivia)) {
                if (replace_owned) |buf| allocator.free(buf);
                replace_owned = try Helper.newLinesAndIndent(allocator, number_line_breaks, eol, supported_eol, indent_type, indent_value, initial_indent_level, indent_level);
                replace_content = replace_owned.?;
            }
        }
        if (second_token == .EOF) {
            if (options.keep_lines and number_line_breaks > 0) {
                if (replace_owned) |buf| allocator.free(buf);
                replace_owned = try Helper.newLinesAndIndent(allocator, number_line_breaks, eol, supported_eol, indent_type, indent_value, initial_indent_level, indent_level);
                replace_content = replace_owned.?;
            } else {
                replace_content = if (options.insert_final_newline) eol else "";
            }
        }
        const second_token_start = sc.getTokenOffset() + format_text_start;
        try Helper.addEdit(allocator, &edit_operations, document_text, has_error, range != null, range_start, range_end, replace_content, first_token_end, second_token_start);
        first_token = second_token;
    }

    return edit_operations.toOwnedSlice(allocator);
}

fn repeat(allocator: Allocator, s: []const u8, count: usize) ![]u8 {
    var out = try allocator.alloc(u8, s.len * count);
    var offset: usize = 0;
    for (0..count) |_| {
        @memcpy(out[offset .. offset + s.len], s);
        offset += s.len;
    }
    return out;
}

fn computeIndentLevel(content: []const u8, options: FormattingOptions) usize {
    var i: usize = 0;
    var n_chars: usize = 0;
    const tab_size = if (options.tab_size) |ts| (if (ts == 0) 4 else ts) else 4;
    while (i < content.len) : (i += 1) {
        const ch = content[i];
        if (ch == ' ') {
            n_chars += 1;
        } else if (ch == '\t') {
            n_chars += tab_size;
        } else {
            break;
        }
    }
    return n_chars / tab_size;
}

fn getEOL(options: FormattingOptions, text: []const u8) []const u8 {
    for (text, 0..) |ch, i| {
        if (ch == '\r') {
            if (i + 1 < text.len and text[i + 1] == '\n') {
                return "\r\n";
            }
            return "\r";
        } else if (ch == '\n') {
            return "\n";
        }
    }
    return options.eol orelse "\n";
}

pub fn isEOL(text: []const u8, offset: usize) bool {
    if (offset >= text.len) return false;
    return text[offset] == '\r' or text[offset] == '\n';
}
