// Port of `vscode-json-languageservice/src/utils/glob.ts`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const strings = @import("strings.zig");

pub const GlobOptions = struct {
    extended: bool = false,
    globstar: bool = false,
    flags: []const u8 = "",
};

pub fn createRegexPattern(allocator: Allocator, glob: []const u8, opts: GlobOptions) Allocator.Error![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(allocator);

    var in_group = false;
    var i: usize = 0;
    while (i < glob.len) : (i += 1) {
        const c = glob[i];
        switch (c) {
            '/', '$', '^', '+', '.', '(', ')', '=', '!', '|' => {
                try out.append(allocator, '\\');
                try out.append(allocator, c);
            },
            '?' => {
                if (opts.extended) {
                    try out.append(allocator, '.');
                } else {
                    try out.append(allocator, c);
                }
            },
            '[', ']' => {
                if (opts.extended) {
                    try out.append(allocator, c);
                } else {
                    try out.append(allocator, '\\');
                    try out.append(allocator, c);
                }
            },
            '{' => {
                if (opts.extended) {
                    in_group = true;
                    try out.append(allocator, '(');
                } else {
                    try out.append(allocator, c);
                }
            },
            '}' => {
                if (opts.extended) {
                    in_group = false;
                    try out.append(allocator, ')');
                } else {
                    try out.append(allocator, c);
                }
            },
            ',' => {
                if (in_group) {
                    try out.append(allocator, '|');
                } else {
                    try out.append(allocator, '\\');
                    try out.append(allocator, c);
                }
            },
            '*' => {
                const prev_char: ?u8 = if (i > 0) glob[i - 1] else null;
                var star_count: usize = 1;
                while (i + 1 < glob.len and glob[i + 1] == '*') {
                    star_count += 1;
                    i += 1;
                }
                const next_char: ?u8 = if (i + 1 < glob.len) glob[i + 1] else null;

                if (!opts.globstar) {
                    try out.appendSlice(allocator, ".*");
                } else {
                    const prev_ok = prev_char == null or prev_char.? == '/' or prev_char.? == '{' or prev_char.? == ',';
                    const next_ok = next_char == null or next_char.? == '/' or next_char.? == ',' or next_char.? == '}';
                    const is_globstar = star_count > 1 and prev_ok and next_ok;

                    if (is_globstar) {
                        if (next_char != null and next_char.? == '/') {
                            i += 1;
                        } else if (prev_char != null and prev_char.? == '/' and std.mem.endsWith(u8, out.items, "\\/")) {
                            out.shrinkRetainingCapacity(out.items.len - 2);
                        }
                        try out.appendSlice(allocator, "((?:[^/]*(?:/|$))*)");
                    } else {
                        try out.appendSlice(allocator, "([^/]*)");
                    }
                }
            },
            else => {
                try out.append(allocator, c);
            },
        }
    }

    const has_g = std.mem.indexOfScalar(u8, opts.flags, 'g') != null;
    if (!has_g) {
        const body = try out.toOwnedSlice(allocator);
        defer allocator.free(body);
        return std.mem.concat(allocator, u8, &.{ "^", body, "$" });
    }
    return out.toOwnedSlice(allocator);
}

pub fn createRegex(allocator: Allocator, glob: []const u8, opts: GlobOptions) ?strings.JsRegExp {
    const pattern = createRegexPattern(allocator, glob, opts) catch return null;
    defer allocator.free(pattern);
    const ignore_case = std.mem.indexOfScalar(u8, opts.flags, 'i') != null;
    return strings.compileJsRegExp(allocator, pattern, .{ .ignore_case = ignore_case });
}
