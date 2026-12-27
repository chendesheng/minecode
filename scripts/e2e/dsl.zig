//! Parser for installed Minecode workflows. The caller owns a script arena.
//! Parse and validate the complete selection before doing any fixture I/O.
const std = @import("std");
const re = @import("pcre2");
const Allocator = std.mem.Allocator;
const mem = std.mem;
pub const Str = []const u8;
pub fn eq(x: Str, y: Str) bool {
    return mem.eql(u8, x, y);
}
pub fn starts(x: Str, y: Str) bool {
    return mem.startsWith(u8, x, y);
}
pub fn trim(s: Str) Str {
    return mem.trim(u8, s, " \t\r\n");
}

pub fn matches(pattern: Str, text: Str) !bool {
    var err: c_int = 0;
    var off: usize = 0;
    const code = re.pcre2_compile_8(pattern.ptr, pattern.len, re.PCRE2_UTF, &err, &off, null) orelse return error.InvalidPattern;
    defer re.pcre2_code_free_8(code);
    const data = re.pcre2_match_data_create_from_pattern_8(code, null) orelse return error.OutOfMemory;
    defer re.pcre2_match_data_free_8(data);
    const n = re.pcre2_match_8(code, text.ptr, text.len, 0, 0, data, null);
    if (n == re.PCRE2_ERROR_NOMATCH) return false;
    if (n < 0) return error.MatchFailed;
    return true;
}

fn keyBytes(a: Allocator, name: Str) !Str {
    const key = try std.ascii.allocLowerString(a, name);
    const named = std.StaticStringMap(Str).initComptime(.{
        .{ "enter", "\r" }, .{ "escape", "\x1b" }, .{ "esc", "\x1b" }, .{ "tab", "\t" }, .{ "backspace", "\x7f" }, .{ "space", " " }, .{ "ctrl+space", "\x00" }, .{ "shift+tab", "\x1b[Z" },
    });
    if (named.get(key)) |v| return v;
    if (key.len == 6 and starts(key, "ctrl+") and std.ascii.isAlphabetic(key[5])) return a.dupe(u8, &.{key[5] - 96});
    if (key.len == 5 and starts(key, "alt+") and std.ascii.isAlphanumeric(key[4])) return a.dupe(u8, &.{ 27, key[4] });
    var parts = mem.splitScalar(u8, key, '+');
    var mods: u8 = 0;
    var base = parts.first();
    while (parts.next()) |part| {
        const bit: u8 = if (eq(base, "shift")) 1 else if (eq(base, "alt")) 2 else if (eq(base, "ctrl")) 4 else return error.UnknownKey;
        if (mods & bit != 0) return error.UnknownKey;
        mods |= bit;
        base = part;
    }
    const suffix = if (mods == 0) "" else try std.fmt.allocPrint(a, ";{d}", .{1 + mods});
    for ([_]Str{ "up", "down", "right", "left", "home", "end" }, "ABCDHF") |k, c| {
        if (eq(base, k)) return std.fmt.allocPrint(a, "\x1b[{s}{s}{c}", .{ if (mods == 0) @as(Str, "") else "1", suffix, c });
    }
    for ([_]Str{ "insert", "delete", "pageup", "pagedown", "f1", "f2", "f3", "f4", "f5", "f6", "f7", "f8", "f9", "f10", "f11", "f12" }, [_]u8{ 2, 3, 5, 6, 11, 12, 13, 14, 15, 17, 18, 19, 20, 21, 23, 24 }) |k, n| {
        if (eq(base, k)) return std.fmt.allocPrint(a, "\x1b[{d}{s}~", .{ n, suffix });
    }
    return error.UnknownKey;
}

pub fn pathName(name: Str) !void {
    if (name.len == 0 or name[0] == '/' or name[0] == '\\' or mem.findAny(u8, name, "\x00:") != null) return error.InvalidFixturePath;
    var parts = mem.tokenizeAny(u8, name, "/\\");
    var ok = false;
    while (parts.next()) |part| {
        if (eq(part, "..")) return error.InvalidFixturePath;
        if (!eq(part, ".")) ok = true;
    }
    if (!ok) return error.InvalidFixturePath;
}

fn positive(s: Str) !usize {
    const n = try std.fmt.parseInt(usize, s, 10);
    if (n == 0) return error.ExpectedPositiveInteger;
    return n;
}
fn size(s: Str) !u16 {
    return std.math.cast(u16, try positive(s)) orelse error.InvalidSize;
}
fn row(s: Str) !usize {
    return if (eq(s, "last")) last else positive(s);
}
pub const last = std.math.maxInt(usize);
pub const Locator = struct {
    /// Built-in `data-testid` value; null means the whole screen.
    test_id: ?Str = null,
    row_number: ?usize = null,
    left: usize = 1,
    top: usize = 1,
    right: usize = last,
    bottom: usize = last,
    on_row: ?Str = null,
    exclude_row: ?Str = null,
    text: ?Str = null,
    fn locatorName(l: *Locator, s: Str) !void {
        var parts = mem.splitScalar(u8, s, ':');
        const reg = parts.first();
        if (reg.len > 0) {
            if (reg[0] != '.') return error.InvalidRegion;
            const name = reg[1..];
            if (name.len == 0) return error.InvalidRegion;
            for (name) |c| {
                if (!(std.ascii.isAlphanumeric(c) or c == '_' or c == '-' or c == '.')) return error.InvalidRegion;
            }
            if (!eq(name, "screen")) l.test_id = name;
        }
        if (parts.next()) |r| l.row_number = try row(r);
        if (parts.next() != null or s.len == 0) return error.InvalidRegion;
    }
    fn bounds(l: *Locator, s: Str) !void {
        if (s.len < 2 or s[0] != '[' or s[s.len - 1] != ']') return error.InvalidBounds;
        var parts = mem.splitScalar(u8, s[1 .. s.len - 1], ',');
        var any = false;
        for ([_]*usize{ &l.left, &l.top, &l.right, &l.bottom }, 0..) |p, i| {
            const v = trim(parts.next() orelse return error.InvalidBounds);
            if (v.len == 0) continue;
            if (i % 2 == 1 and l.row_number != null) return error.ConflictingRow;
            p.* = try positive(v);
            any = true;
        }
        if (!any or parts.next() != null or l.left > l.right or l.top > l.bottom) return error.InvalidBounds;
    }
};
const Token = struct { value: Str, quoted: bool = false };
const Lexer = struct {
    a: Allocator,
    rest: Str,
    fn skip(self: *Lexer) void {
        self.rest = mem.trimStart(u8, self.rest, " \t");
    }
    fn take(self: *Lexer, c: u8) bool {
        if (self.rest.len == 0 or self.rest[0] != c) return false;
        self.rest = self.rest[1..];
        return true;
    }
    fn token(self: *Lexer, subject: bool) !Token {
        self.skip();
        const s = self.rest;
        if (s.len == 0) return error.MissingArgument;
        var end: usize = 0;
        var quoted = false;
        if (s[0] == '"') {
            quoted = true;
            end = 1;
            while (end < s.len and s[end] != '"') : (end += 1) {
                if (s[end] == '\\') end += 1;
            }
            if (end >= s.len) return error.UnterminatedString;
            end += 1;
        } else if (subject and s[0] == '[') {
            end = (mem.findScalar(u8, s, ']') orelse return error.UnterminatedBounds) + 1;
        } else {
            end = mem.findAny(u8, s, if (subject) " \t(),\"" else " \t") orelse s.len;
            if (end == 0 or mem.findScalar(u8, s[0..end], '"') != null) return error.InvalidArgument;
        }
        self.rest = s[end..];
        if (!subject) try self.space();
        return .{ .value = if (quoted) try std.json.parseFromSliceLeaky(Str, self.a, s[0..end], .{}) else s[0..end], .quoted = quoted };
    }
    fn space(self: *Lexer) !void {
        if (self.rest.len != 0 and !std.ascii.isWhitespace(self.rest[0])) return error.ExpectedWhitespace;
        self.skip();
    }
    fn locator(self: *Lexer, loc: *Locator, enclosed: bool) !void {
        var rect = false;
        if (enclosed and starts(self.rest, ")")) return;
        if (starts(self.rest, ".") or starts(self.rest, ":")) {
            try loc.locatorName((try self.token(true)).value);
            self.skip();
            if (!self.take(',')) return;
        }
        while (true) {
            self.skip();
            const end = mem.findAny(u8, self.rest, "= \t") orelse return error.InvalidLocator;
            const key = self.rest[0..end];
            self.rest = self.rest[end..];
            self.skip();
            if (!self.take('=')) return error.InvalidLocator;
            const v = (try self.token(true)).value;
            if (eq(key, "ltrb") and !rect) {
                try loc.bounds(v);
                rect = true;
            } else if (eq(key, "text") and loc.text == null and v.len != 0) {
                loc.text = v;
            } else if (eq(key, "on-row") and loc.on_row == null) {
                loc.on_row = v;
            } else if (eq(key, "exclude-row") and loc.exclude_row == null) {
                loc.exclude_row = v;
            } else return error.UnknownOrDuplicateFilter;
            const before = self.rest.len;
            self.skip();
            if (!self.take(',')) {
                if (!enclosed and self.rest.len != 0 and self.rest.len == before) return error.ExpectedWhitespace;
                return;
            }
        }
    }
};
pub const Command = enum {
    launch,
    file,
    sh,
    settings,
    fswatch,
    end,
    @"install-extension",
    @"package-fixture",
    crash,
    type,
    resize,
    click,
    hover,
    drag,
    scroll,
    @"remember-row",
    @"expect-all",
    screen,
    cursor,
    app,
    process,
    children,
    @"extension-host",
    file_check,
    row_check,
    clipboard_check,
    pub fn assertion(c: Command) bool {
        return @backingInt(c) >= @backingInt(Command.screen);
    }
};
pub const Step = struct {
    line: usize,
    source: Str,
    cmd: Command,
    args: []Str = &.{},
    loc: Locator = .{},
    negated: bool = false,
    timeout: ?f64 = null,
    fg: ?u32 = null,
    bg: ?u32 = null,
    right_of: ?Str = null,
    count: ?usize = null,
    right: bool = false,
    session: bool = false,
    no_workspace: bool = false,
    shell: bool = false,
    git_pager: ?enum { diff, show } = null,
    proposed: bool = false,
    cols: u16 = 140,
    rows: u16 = 40,
    group_end: usize = 0,
    pub fn running(self: Step) bool {
        return eq(self.args[1], "running") != self.negated;
    }
    fn option(self: *Step, lex: *Lexer, key: Str) !void {
        const c = self.cmd;
        if (c == .launch) {
            if (eq(key, "session")) {
                self.session = true;
                return;
            }
            if (eq(key, "no-workspace")) {
                self.no_workspace = true;
                return;
            }
            if (eq(key, "shell")) {
                self.shell = true;
                return;
            }
        }
        if (c == .click and eq(key, "right")) {
            self.right = true;
            return;
        }
        if (c == .@"install-extension" and eq(key, "proposed-api")) {
            self.proposed = true;
            return;
        }
        const tok = try lex.token(false);
        const v = tok.value;
        if (!tok.quoted and starts(v, "--")) return error.MissingOptionValue;
        if (c == .launch and eq(key, "cols")) {
            self.cols = try size(v);
        } else if (c == .launch and eq(key, "git-pager")) {
            self.git_pager = if (eq(v, "diff")) .diff else if (eq(v, "show")) .show else return error.InvalidGitPager;
        } else if (c == .launch and eq(key, "rows")) {
            self.rows = try size(v);
        } else if (eq(key, "timeout") and (c.assertion() or switch (c) {
            .click, .hover, .drag, .scroll, .@"remember-row", .@"install-extension", .@"expect-all" => true,
            else => false,
        })) {
            const n = try std.fmt.parseFloat(f64, v);
            if (!std.math.isFinite(n) or n <= 0 or n > std.math.maxInt(i64) / 2000) return error.InvalidTimeout;
            self.timeout = n;
        } else if ((c == .screen or c == .click) and eq(key, "count")) {
            self.count = if (c == .click) try positive(v) else try std.fmt.parseInt(usize, v, 10);
        } else if (c == .screen and eq(key, "right-of") and v.len != 0) {
            self.right_of = v;
        } else if (c == .screen and (eq(key, "fg") or eq(key, "bg"))) {
            if (!try matches("^#[a-fA-F0-9]{6}$", v)) return error.InvalidColor;
            const color = try std.fmt.parseInt(u32, v[1..], 16);
            if (eq(key, "fg")) self.fg = color else self.bg = color;
        } else return error.InvalidOption;
    }
};
fn parseSubject(lex: *Lexer, step: *Step, args: *std.ArrayList(Str)) !void {
    const i = mem.findScalar(u8, lex.rest, '(') orelse return error.ExpectedSubject;
    const name = lex.rest[0..i];
    lex.rest = lex.rest[i + 1 ..];
    lex.skip();
    const names = std.StaticStringMap(Command).initComptime(.{
        .{ "screen", .screen },             .{ "file", .file_check },                  .{ "row", .row_check },
        .{ "clipboard", .clipboard_check }, .{ "app", .app },                          .{ "children", .children },
        .{ "process", .process },           .{ "extension-host", .@"extension-host" },
    });
    step.cmd = names.get(name) orelse return error.UnknownSubject;
    switch (step.cmd) {
        .screen => try lex.locator(&step.loc, true),
        .file_check, .row_check, .process => try args.append(lex.a, (try lex.token(true)).value),
        else => {},
    }
    lex.skip();
    if (!lex.take(')')) return error.ExpectedClosingParenthesis;
    try lex.space();
    if (step.cmd == .screen) {
        var probe = lex.*;
        const t = try probe.token(false);
        if (!t.quoted and eq(t.value, "has-cursor")) {
            step.cmd = .cursor;
            lex.* = probe;
        } else if (step.loc.text != null) return error.ExpectedHasCursor;
    }
}

fn parseLine(a: Allocator, source: Str, line: usize) !Step {
    var lex = Lexer{ .a = a, .rest = source };
    const cmd = (try lex.token(false)).value;
    var step = Step{ .line = line, .source = source, .cmd = undefined, .negated = eq(cmd, "expect-not") };
    var args: std.ArrayList(Str) = .empty;
    if (eq(cmd, "expect") or step.negated) try parseSubject(&lex, &step, &args) else {
        step.cmd = std.meta.stringToEnum(Command, cmd) orelse return error.UnknownCommand;
        if (step.cmd.assertion()) return error.ExpectedSubject;
    }
    switch (step.cmd) {
        .settings => {
            const value = try std.json.parseFromSliceLeaky(std.json.Value, a, lex.rest, .{});
            if (value != .object) return error.ExpectedSettingsObject;
            try args.append(a, lex.rest);
            lex.rest = "";
        },
        .click, .hover, .drag, .scroll => {
            try lex.locator(&step.loc, false);
            if (step.loc.text == null) return error.ExpectedMouseTarget;
        },
        else => {},
    }
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    while (lex.rest.len > 0) {
        const t = try lex.token(false);
        if (!t.quoted and starts(t.value, "--")) {
            if ((try seen.getOrPut(a, t.value)).found_existing) return error.DuplicateOption;
            try step.option(&lex, t.value[2..]);
        } else try args.append(a, if (step.cmd == .type and !t.quoted) try keyBytes(a, t.value) else t.value);
    }
    const v = args.items;
    const n = v.len;
    const valid = switch (step.cmd) {
        .type => n > 0,
        .launch => true,
        .fswatch, .file, .process, .resize, .@"remember-row" => n == 2,
        .screen, .settings, .@"install-extension", .@"package-fixture", .sh, .app, .children, .@"extension-host" => n == 1,
        .file_check => n >= 2,
        .row_check => n == 3,
        .clipboard_check => n >= 2,
        .cursor => n <= 1,
        .scroll => n == 1 or n == 2,
        else => n == 0,
    };
    if (!valid) return error.WrongNumberOfArguments;
    switch (step.cmd) {
        .launch => {
            if (step.git_pager != null and (step.shell or step.session or step.no_workspace or n != 0)) return error.InvalidGitPager;
            for (v) |s| try pathName(s);
        },
        .fswatch => for (v) |s| try pathName(s),
        .file => try pathName(v[0]),
        .file_check => {
            try pathName(v[0]);
            if (eq(v[1], "exists")) {
                if (n != 2) return error.InvalidFileCheck;
            } else if (eq(v[1], "equals")) {
                if (n != 3) return error.InvalidFileCheck;
            } else if (eq(v[1], "contains")) {
                if (n < 3) return error.InvalidFileCheck;
            } else if (eq(v[1], "matches")) {
                if (n < 3) return error.InvalidFileCheck;
                for (v[2..]) |p| _ = try matches(p, "");
            } else return error.InvalidFileCheck;
        },
        .clipboard_check => {
            if (eq(v[0], "equals")) {
                if (n != 2) return error.InvalidClipboardCheck;
            } else if (eq(v[0], "contains")) {
                if (n < 2) return error.InvalidClipboardCheck;
            } else if (eq(v[0], "matches")) {
                if (n < 2) return error.InvalidClipboardCheck;
                for (v[1..]) |p| _ = try matches(p, "");
            } else return error.InvalidClipboardCheck;
        },
        .@"package-fixture" => if (!try matches("^[a-z0-9-]+$", v[0])) return error.InvalidFixture,
        .@"install-extension" => {
            if (mem.endsWith(u8, v[0], ".vsix")) try pathName(v[0]) else if (!try matches("^[A-Za-z0-9][A-Za-z0-9-]*\\.[A-Za-z0-9][A-Za-z0-9-]*(?:@(?:[0-9]+\\.[0-9]+\\.[0-9]+(?:-[A-Za-z0-9.-]+)?|prerelease))?$", v[0])) return error.InvalidExtension;
        },
        .screen => if (v[0].len == 0) return error.EmptyScreenText,
        .process => if (v[0].len == 0 or !(eq(v[1], "running") or eq(v[1], "absent"))) return error.InvalidProcess,
        .app => if (step.negated or !(eq(v[0], "suspended") or eq(v[0], "running") or eq(v[0], "stopped"))) return error.InvalidAppState,
        .children => if (!eq(v[0], "stopped")) return error.ExpectedStopped,
        .@"extension-host" => if (!eq(v[0], "ready")) return error.ExpectedReady,
        .cursor => if (n == 1 and !try matches("^\\.(?:default|(?:(?:steady|blinking)-)?(?:block|underline|bar))$", v[0])) return error.InvalidCursorStyle,
        .resize => {
            step.cols = try size(v[0]);
            step.rows = try size(v[1]);
        },
        .scroll => {
            if (!try matches("^(up|down|left|right)$", v[0])) return error.InvalidDirection;
            if (n == 2) step.count = try positive(v[1]);
        },
        .row_check => {
            try step.loc.locatorName(v[0]);
            const status = if (step.loc.test_id) |id| eq(id, "status") else false;
            if ((step.loc.row_number == null and !status) or !eq(v[1], "equals")) return error.ExpectedSingleRow;
        },
        .@"remember-row" => {
            if (!try matches("^[A-Za-z_][A-Za-z0-9_-]*$", v[0])) return error.InvalidRowName;
            step.loc.row_number = try row(v[1]);
        },
        else => {},
    }
    step.args = v;
    return step;
}

fn dedent(a: Allocator, body: Str) !Str {
    var lines = mem.splitScalar(u8, body, '\n');
    var prefix: ?Str = null;
    while (lines.next()) |line| {
        if (trim(line).len == 0) continue;
        const indent = line[0..mem.findNone(u8, line, " \t").?];
        prefix = if (prefix) |old| old[0..(mem.findDiff(u8, old, indent) orelse old.len)] else indent;
    }
    const strip = prefix orelse return body;
    if (strip.len == 0) return body;
    var result: std.ArrayList(u8) = .empty;
    lines.reset();
    while (lines.next()) |line| {
        try result.appendSlice(a, if (starts(line, strip)) line[strip.len..] else line);
        if (lines.index != null) try result.append(a, '\n');
    }
    return result.items;
}
pub const Location = struct { line: usize = 0, source: Str = "" };
pub fn parse(a: Allocator, raw: Str, at: *Location) ![]Step {
    if (!std.unicode.utf8ValidateSlice(raw)) return error.InvalidUtf8;
    const source = try mem.replaceOwned(u8, a, raw, "\r\n", "\n");
    var lines = mem.splitScalar(u8, source, '\n');
    var steps: std.ArrayList(Step) = .empty;
    var group: ?usize = null;
    var watching = false;
    var launched = false;
    var active = false;
    var remembered: std.StringHashMapUnmanaged(void) = .empty;
    var number: usize = 0;
    while (lines.next()) |raw_line| {
        number += 1;
        const s = trim(raw_line);
        if (s.len == 0 or s[0] == '#') continue;
        at.* = .{ .line = number, .source = s };
        var step = try parseLine(a, s, number);
        const cmd = step.cmd;
        if ((cmd == .file or cmd == .sh) and s[s.len - 1] != '"') {
            const content = &step.args[step.args.len - 1];
            if (starts(content.*, "<<")) {
                const delimiter = content.*[2..];
                if (!try matches("^[a-zA-Z_][a-zA-Z0-9_]*$", delimiter)) return error.InvalidDelimiter;
                const start = lines.index orelse return error.UnterminatedHeredoc;
                while (lines.index) |end| {
                    number += 1;
                    const line = lines.next().?;
                    if (eq(if (cmd == .sh) trim(line) else line, delimiter)) {
                        const body = source[start..end];
                        content.* = if (cmd == .sh) try dedent(a, body) else body;
                        break;
                    }
                } else return error.UnterminatedHeredoc;
            }
        }
        if (cmd == .row_check and !remembered.contains(step.args[2])) return error.UnknownRow;
        if (group) |g| {
            if (cmd == .end) {
                if (g + 1 == steps.items.len) return error.EmptyGroup;
                steps.items[g].group_end = steps.items.len;
                group = null;
                continue;
            }
            if (!cmd.assertion() or step.timeout != null or cmd == .children or cmd == .app) return error.ExpectedGroupAssertion;
        } else switch (cmd) {
            .end => {
                if (!watching) return error.UnexpectedEnd;
                watching = false;
            },
            .fswatch => {
                if (watching) return error.NestedWatch;
                watching = true;
            },
            .launch => {
                if (active) return error.ActiveSession;
                active = true;
                launched = true;
            },
            .crash, .app => {
                if (!active) return error.NoActiveSession;
                if (cmd == .crash or eq(step.args[0], "stopped")) active = false;
            },
            .children => if (active or !launched) return error.RequiresAppExit,
            .process => if (!active and (!launched or step.running())) return error.NoActiveSession,
            .settings, .@"install-extension", .@"package-fixture" => if (active) return error.ActiveSession,
            .file, .sh, .file_check => {},
            else => {
                if (!active) return error.NoActiveSession;
                if (cmd == .@"remember-row") try remembered.put(a, step.args[0], {});
                if (cmd == .@"expect-all") group = steps.items.len;
            },
        }
        try steps.append(a, step);
    }
    if (group != null or watching) return error.MissingEnd;
    if (!launched) return error.MissingLaunch;
    return steps.items;
}

test "preserve JSON escapes, literal heredocs, shell indentation and key sequences" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var at: Location = .{};
    const steps = try parse(arena.allocator(),
        \\file path <<EOF
        \\  raw
        \\EOF
        \\sh <<RUN
        \\    true
        \\    RUN
        \\launch path --cols 72 --session
        \\type "x\n" Ctrl+Shift+Right F12
        \\expect-all
        \\  expect screen(.editor, on-row="x", ltrb=[2,,,]) "x" --bg "#ABC123"
        \\  expect-not screen(:last) "oops"
        \\end
        \\expect app() stopped
        \\expect children() stopped
        \\launch
    , &at);
    try std.testing.expectEqualStrings("  raw\n", steps[0].args[1]);
    try std.testing.expectEqualStrings("true\n", steps[1].args[0]);
    try std.testing.expect(steps[2].session and steps[2].cols == 72);
    try std.testing.expectEqualStrings("x\n", steps[3].args[0]);
    try std.testing.expectEqualStrings("\x1b[1;6C", steps[3].args[1]);
    try std.testing.expectEqualStrings("\x1b[24~", steps[3].args[2]);
    try std.testing.expect(steps[4].group_end == 7 and steps[5].bg == 0xabc123 and steps[6].negated);
}
test "file assertions cover workspace files and logs paths" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var at: Location = .{};
    const steps = try parse(arena.allocator(),
        \\launch
        \\expect file("notes.txt") exists
        \\expect file("notes.txt") equals "hello"
        \\expect file("logs/main.log") contains "one" "two"
        \\expect-not file("logs/main.log") matches "bad" "worse" --timeout 5
    , &at);
    try std.testing.expectEqual(@as(usize, 5), steps.len);
    try std.testing.expect(steps[1].cmd == .file_check and eq(steps[1].args[1], "exists") and steps[1].args.len == 2);
    try std.testing.expect(steps[2].cmd == .file_check and eq(steps[2].args[1], "equals") and eq(steps[2].args[2], "hello"));
    try std.testing.expect(steps[3].cmd == .file_check and eq(steps[3].args[1], "contains") and steps[3].args.len == 4);
    try std.testing.expect(steps[4].negated and steps[4].cmd == .file_check and eq(steps[4].args[0], "logs/main.log") and
        eq(steps[4].args[1], "matches") and steps[4].args.len == 4 and steps[4].timeout.? == 5);
}
test "clipboard assertions mirror file matchers and validation" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var at: Location = .{};
    const steps = try parse(arena.allocator(),
        \\launch
        \\expect clipboard() equals "hello"
        \\expect-not clipboard() contains "bad"
        \\expect clipboard() matches "^https://" --timeout 5
    , &at);
    try std.testing.expectEqual(@as(usize, 4), steps.len);
    try std.testing.expect(steps[1].cmd == .clipboard_check and eq(steps[1].args[0], "equals") and eq(steps[1].args[1], "hello"));
    try std.testing.expect(steps[2].negated and steps[2].cmd == .clipboard_check and eq(steps[2].args[0], "contains") and eq(steps[2].args[1], "bad"));
    try std.testing.expect(steps[3].cmd == .clipboard_check and eq(steps[3].args[0], "matches") and steps[3].timeout.? == 5);
}
test "reject malformed commands and invalid session transitions before launch" {
    for ([_]Str{
        "launch\ninstall-extension pub.name\n",
        "install-extension ../evil.vsix\nlaunch\n",
        "install-extension pub.name@\nlaunch\n",
        "launch\nexpect children() stopped\n",
        "launch\nexpect-not app() suspended\n",
        "expect app() suspended\nlaunch\n",
        "launch\nexpect all()\n",
        "expect-not process(\"tsserver.js\") running\nlaunch\n",
        "launch\nunknown-command\n",
        "launch\nexpect file \"x\" equals \"text\"\n",
        "launch\nexpect .status \"TypeScript\"\n",
        "launch\nexpect-not \"error\"\n",
        "launch\nclick on-row=\"stockCount\", text=\"42\"--timeout 1\n",
        "launch\nexpect file() equals \"text\"\n",
        "launch\nexpect file(\"x\") contains\n",
        "launch\nexpect file(\"x\" equals \"text\"\n",
        "launch\nexpect file(\"x\", \"y\") equals \"text\"\n",
        "launch\nexpect file(\"x\")equals \"text\"\n",
        "launch\nexpect children(\"x\") stopped\n",
        "launch\nexpect unknown() \"text\"\n",
        "launch\nclick file(\"x\") \"text\"\n",
        "launch\nclick \"Ready\"\n",
        "launch\nclick .picker \"Open\"\n",
        "launch\nclick on-row=\"a\", text=\"b\", text=\"c\"\n",
        "launch\nclick text=\"\"\n",
        "launch\nexpect screen(text=\"a\") \"b\"\n",
        "launch\nexpect-file x \"text\"\n",
        "launch\nexpect file(\"x\") exists \"extra\"\n",
        "launch\nexpect file(\"x\") equals \"a\" \"b\"\n",
        "launch\nexpect file(\"x\") matches \"[\"\n",
        "launch\nexpect clipboard() equals \"a\" \"b\"\n",
        "launch\nexpect clipboard() contains\n",
        "launch\nexpect clipboard() matches \"[\"\n",
        "launch\nexpect clipboard(\"extra\") equals \"a\"\n",
        "launch\nexpect log(\"x\") equals \"text\"\n",
        "launch\nexpect screen(.sidepanel!scm) wrong\n",
        "launch\nexpect process(\"tsserver.js\") idle\n",
        "launch\nexpect row(.picker) equals saved\n",
        "launch\npress Enter\n",
        "launch\ncommand \"Save\"\n",
        "launch\nquick-open file.txt\n",
        "launch\ntype \"text\" Ctrl+Unsupported\n",
        "launch\nexpect screen() \"unterminated\n",
        "launch\nexpect screen() \"x\" --timeout nan\n",
        "launch --cols 0\n",
        "launch --git-pager log\n",
        "launch --git-pager diff --session\n",
        "launch --git-pager show --shell\n",
        "launch --git-pager diff --no-workspace\n",
        "launch --git-pager show file.txt\n",
        "launch\nexpect screen(:0) x\n",
        "launch\nclick .bad!, text=\"x\"\n",
        "launch\nexpect screen(.picker:abc) x\n",
        "launch\nexpect screen() x --count -1\n",
        "launch\nexpect screen(from-row=2) x\n",
        "launch\nexpect screen(from-col=2) x\n",
        "launch\nexpect screen(max-col=10) x\n",
        "launch\nscroll text=\"Parent\" sideways\n",
        "launch\nscroll text=\"Parent\" down 0\n",
        "launch\nscroll text=\"Parent\" down --count 3\n",
        "launch\nscroll text=\"Parent\" down 1 2\n",
        "launch\nscroll text=\"\" down\n",
        "launch\nscroll text=\"Parent\"\n",
        "launch\nscroll \"Ready\" down\n",
        "launch\nscroll ltrb=[,4,68,] \"## Section 01\" down\n",
        "launch\nexpect screen(ltrb=[1,2,3]) x\n",
        "launch\nexpect screen(ltrb=[,,,]) x\n",
        "launch\nexpect screen(ltrb=[5,1,3,2]) x\n",
        "launch\nexpect screen(ltrb=[1,4,5,2]) x\n",
        "launch\nexpect screen(ltrb=[1,2,3,4) x\n",
        "launch\nexpect screen(ltrb=1,2,3,4) x\n",
        "launch\nexpect screen(:2, ltrb=[1,2,3,4]) x\n",
        "launch\nclick on-row=\"a\", on-row=\"b\", text=\"x\"\n",
        "launch\nexpect screen(unknown=\"a\") x\n",
        "launch\nclick unknown=\"a\", text=\"x\"\n",
        "launch\nclick text=\"x\" --on-row \"a\"\n",
        "launch\nclick text=\"x\" --count 0\n",
        "launch\nclick text=\"x\" --count nope\n",
        "launch\nclick text=\"x\" --count\n",
        "launch\nexpect screen() x --unknown 1\n",
        "launch\nexpect screen() x --timeout\n",
        "launch\nexpect screen() x --timeout 1 --timeout 2\n",
        "file ../outside \"bad\"\nlaunch\n",
        "launch /tmp/outside\n",
        "file x <<EOF\nabc\nlaunch\n",
        "settings []\nlaunch\n",
        "type Enter\nlaunch\n",
        "launch\nlaunch\n",
        "quit\nlaunch\n",
        "launch\nsettings {}\n",
        "launch\nend\n",
        "launch\nexpect-all\nend\n",
        "launch\nexpect-all\nexpect screen() x\n",
        "launch\nexpect-all\ntype Enter\nend\n",
        "launch\nexpect-all\nexpect screen() x --timeout 1\nend\n",
        "launch\nexpect row(:2) equals unknown\n",
        "file x \"data\"\n",
        "fswatch workspace f\nlaunch",
        "launch\nexpect log(x) matches \"[\"",
        "launch\nfswatch a b\nfswatch a c\nend\nend",
    }) |s| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var at: Location = .{};
        if (parse(arena.allocator(), s, &at)) |_| {
            std.debug.print("accepted {s}\n", .{s});
            return error.AcceptedInvalidScript;
        } else |_| {}
    }
}
