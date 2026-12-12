// Port of `node-jsonc-parser/src/impl/string-intern.ts`.
// Uses comptime-generated static slices instead of runtime array initialization.

const std = @import("std");

pub const max_cached_spaces = 20;
pub const max_cached_values = 200;

pub const SupportedEOL = enum {
    lf,
    cr,
    crlf,

    pub fn slice(self: SupportedEOL) []const u8 {
        return switch (self) {
            .lf => "\n",
            .cr => "\r",
            .crlf => "\r\n",
        };
    }

    pub fn fromSlice(eol: []const u8) ?SupportedEOL {
        if (std.mem.eql(u8, eol, "\n")) return .lf;
        if (std.mem.eql(u8, eol, "\r")) return .cr;
        if (std.mem.eql(u8, eol, "\r\n")) return .crlf;
        return null;
    }
};

pub const supported_eols = [_][]const u8{ "\n", "\r", "\r\n" };

pub const IndentType = enum {
    space,
    tab,

    pub fn char(self: IndentType) u8 {
        return switch (self) {
            .space => ' ',
            .tab => '\t',
        };
    }
};

const spaces_backing: [max_cached_values]u8 = @splat(' ');
const tabs_backing: [max_cached_values]u8 = @splat('\t');

fn makeBreakBacking(comptime eol: []const u8, comptime ch: u8) [eol.len + max_cached_values]u8 {
    var buf: [eol.len + max_cached_values]u8 = undefined;
    @memcpy(buf[0..eol.len], eol);
    @memset(buf[eol.len..], ch);
    return buf;
}

const lf_spaces_backing = makeBreakBacking("\n", ' ');
const cr_spaces_backing = makeBreakBacking("\r", ' ');
const crlf_spaces_backing = makeBreakBacking("\r\n", ' ');
const lf_tabs_backing = makeBreakBacking("\n", '\t');
const cr_tabs_backing = makeBreakBacking("\r", '\t');
const crlf_tabs_backing = makeBreakBacking("\r\n", '\t');

fn makeCachedSpaces() [max_cached_spaces][]const u8 {
    var result: [max_cached_spaces][]const u8 = undefined;
    for (0..max_cached_spaces) |i| {
        result[i] = spaces_backing[0..i];
    }
    return result;
}

fn makeCachedBreakTable(comptime backing: anytype, comptime eol_len: usize) [max_cached_values][]const u8 {
    var result: [max_cached_values][]const u8 = undefined;
    for (0..max_cached_values) |i| {
        result[i] = backing[0 .. eol_len + i];
    }
    return result;
}

pub const cached_spaces: [max_cached_spaces][]const u8 = makeCachedSpaces();

pub const cached_break_lines_with_spaces = struct {
    pub const space = struct {
        pub const lf: [max_cached_values][]const u8 = makeCachedBreakTable(&lf_spaces_backing, 1);
        pub const cr: [max_cached_values][]const u8 = makeCachedBreakTable(&cr_spaces_backing, 1);
        pub const crlf: [max_cached_values][]const u8 = makeCachedBreakTable(&crlf_spaces_backing, 2);
    };
    pub const tab = struct {
        pub const lf: [max_cached_values][]const u8 = makeCachedBreakTable(&lf_tabs_backing, 1);
        pub const cr: [max_cached_values][]const u8 = makeCachedBreakTable(&cr_tabs_backing, 1);
        pub const crlf: [max_cached_values][]const u8 = makeCachedBreakTable(&crlf_tabs_backing, 2);
    };

    pub fn get(indent_type: IndentType, eol: SupportedEOL, count: usize) ?[]const u8 {
        if (count >= max_cached_values) return null;
        return switch (indent_type) {
            .space => switch (eol) {
                .lf => space.lf[count],
                .cr => space.cr[count],
                .crlf => space.crlf[count],
            },
            .tab => switch (eol) {
                .lf => tab.lf[count],
                .cr => tab.cr[count],
                .crlf => tab.crlf[count],
            },
        };
    }
};
