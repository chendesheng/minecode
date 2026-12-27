//! Setup for optional installed host smoke tests. Their input and assertions
//! go through the same script parser and terminal driver as ordinary cases.
const std = @import("std");
const fixture = @import("fixture.zig");
const dsl = @import("dsl.zig");
const Io = std.Io;
const mem = std.mem;
const Str = dsl.Str;
const eq = dsl.eq;
const join = std.fs.path.join;
const fmt = std.fmt.allocPrint;
const Allocator = mem.Allocator;
pub const Generated = std.StringArrayHashMapUnmanaged(Str);

const Sample = struct { file: Str, language: Str, code: Str };
const Theme = struct { id: Str, path: Str, uiTheme: Str };
pub fn languages(a: Allocator, io: Io, launcher: ?Str) !Generated {
    var tests: Generated = .empty;
    const samples = try std.json.parseFromSliceLeaky([]Sample, a, @embedFile("smoke/languages.json"), .{});
    for (samples) |sample| {
        const name = try fmt(a, "language-{s}.e2e", .{sample.file});
        try tests.put(a, name, try probe(a, sample, "Dark+", "1e1e1e"));
    }
    const exe = launcher orelse return tests;
    const catalog = try join(a, &.{ std.fs.path.dirname(std.fs.path.dirname(exe).?).?, "share/minecode/extensions" });
    var dir = try Io.Dir.cwd().openDir(io, catalog, .{ .iterate = true });
    defer dir.close(io);
    var iter = dir.iterate();
    const Manifest = struct { contributes: struct { themes: []const Theme = &.{} } };
    while (try iter.next(io)) |entry| {
        if (!dsl.starts(entry.name, "theme-")) continue;
        const base = try join(a, &.{ catalog, entry.name });
        const data = (try fixture.read(a, io, try join(a, &.{ base, "package.json" }))) orelse return error.MissingThemeManifest;
        const m = try std.json.parseFromSliceLeaky(Manifest, a, data, .{ .ignore_unknown_fields = true });
        for (m.contributes.themes) |theme| {
            if (mem.findAny(u8, theme.id, "/\\:") != null) return error.InvalidTheme;
            const name = try fmt(a, "theme-{s}.e2e", .{theme.id});
            const color = try background(a, io, try join(a, &.{ base, theme.path }), theme.uiTheme, 0);
            try tests.put(a, name, try probe(a, .{ .file = "example.py", .language = "Python", .code = "# Marker" }, theme.id, color));
        }
    }
    return tests;
}
fn probe(a: Allocator, s: Sample, theme: Str, color: Str) !Str {
    const token = if (mem.endsWith(u8, s.file, ".log")) @as(Str, "TRACE") else "Marker";
    return fmt(a,
        \\file {s} "\n{f}\n"
        \\settings {{"workbench.colorTheme":"{f}"}}
        \\launch {s} --rows 30
        \\expect-all --timeout 30
        \\    expect screen(.status, on-row="LF") " {s} "
        \\    expect screen(.editor) "{s}" --bg "#{s}"
        \\{s}
        \\end
        \\type "x" Ctrl+S
        \\expect file("{s}") equals "x\n{f}\n"
        \\
    , .{ s.file, std.zig.fmtString(s.code), std.zig.fmtString(theme), s.file, s.language, token, color, if (eq(theme, "Dark+")) try fmt(a, "    expect-not screen(.editor) \"{s}\" --fg \"#d4d4d4\"", .{token}) else "", s.file, std.zig.fmtString(s.code) });
}
// Built-in themes are JSONC. Only the editor background and the inherited
// theme file determine this assertion.
fn background(a: Allocator, io: Io, path: Str, kind: Str, depth: usize) !Str {
    if (depth > 16) return error.RecursiveTheme;
    const source = (try fixture.read(a, io, path)) orelse return error.MissingTheme;
    var parent: ?Str = null;
    var lines = mem.splitScalar(u8, source, '\n');
    while (lines.next()) |line| {
        const s = dsl.trim(line);
        if (!dsl.starts(s, "\"editor.background\"") and !dsl.starts(s, "\"include\"")) continue;
        const i = mem.findScalar(u8, s, ':') orelse continue;
        const v = mem.trim(u8, s[i + 1 ..], " \",\t");
        if (dsl.starts(s, "\"include\"")) parent = v else if (v.len == 7 and v[0] == '#') return v[1..];
    }
    if (parent) |name| return background(a, io, try join(a, &.{ std.fs.path.dirname(path).?, name }), kind, depth + 1);
    return if (eq(kind, "vs") or eq(kind, "hc-light")) "ffffff" else if (eq(kind, "hc-black")) "000000" else "1e1e1e";
}

pub const Site = struct {
    server: Io.net.Server,
    task: Io.Future(void),
    pub fn start(self: *Site, f: *fixture.Fixture, steps: []const dsl.Step) !void {
        const addr = Io.net.IpAddress{ .ip4 = .loopback(0) };
        self.server = try addr.listen(f.io, .{});
        errdefer self.server.deinit(f.io);
        const url = try fmt(f.a, "http://127.0.0.1:{d}/", .{self.server.socket.address.getPort()});
        try f.env.put("NO_PROXY", "127.0.0.1");
        try f.env.put("no_proxy", "127.0.0.1");
        for (steps) |step| {
            if (step.cmd == .type and eq(step.args[0], "$SITE")) step.args[0] = url;
        }
        self.task = try f.io.concurrent(serve, .{ &self.server, f.io });
    }
    pub fn stop(self: *Site, io: Io) void {
        self.task.cancel(io);
        self.server.deinit(io);
    }
    fn serve(server: *Io.net.Server, io: Io) void {
        while (true) {
            const conn = server.accept(io) catch return;
            defer conn.close(io);
            var buf: [8192]u8 = undefined;
            var reader = conn.reader(io, &buf);
            const request = (reader.interface.takeDelimiter('\n') catch return) orelse continue;
            const first = dsl.starts(request, "GET / ");
            while (reader.interface.takeDelimiter('\n') catch return) |line| if (dsl.trim(line).len == 0) break;
            const page: Str = if (first) "<h1>BrowserFirstPage</h1><a href=\"/next\">Visit next page</a>" else "<h1>BrowserSecondPage</h1>";
            var writer = conn.writer(io, &buf);
            writer.interface.print("HTTP/1.0 200 OK\r\nContent-Type: text/html\r\nContent-Length: {d}\r\n\r\n{s}", .{ page.len, page }) catch return;
            writer.interface.flush() catch return;
        }
    }
};

pub fn taskProvider(name: Str) bool {
    return eq(name, "grunt") or eq(name, "gulp") or eq(name, "jake");
}
pub fn setup(f: *fixture.Fixture, name: Str, dependencies: ?Str) !void {
    if (eq(name, "syntax-highlighting")) {
        const sample = @embedFile("syntax/heredoc-languages.e2e");
        try fixture.write(f.io, try f.file(f.a, "heredoc-languages.e2e"), sample);
        const extension_files = [_]struct { source: Str, target: Str }{
            .{ .source = ".minecode/extensions/minecode-e2e/package.json", .target = ".minecode/extensions/minecode-e2e/package.json" },
            .{ .source = ".minecode/extensions/minecode-e2e/language-configuration.json", .target = ".minecode/extensions/minecode-e2e/language-configuration.json" },
            .{ .source = ".minecode/extensions/minecode-e2e/syntaxes/minecode-e2e.tmLanguage.json", .target = ".minecode/extensions/minecode-e2e/syntaxes/minecode-e2e.tmLanguage.json" },
        };
        for (extension_files) |entry| {
            const data = (try fixture.read(f.a, f.io, entry.source)) orelse return error.MissingE2eGrammar;
            try fixture.write(f.io, try f.file(f.a, entry.target), data);
        }
    } else if (eq(name, "copilot-inline")) {
        const events = try f.file(f.a, "logs/copilot-events");
        try fixture.write(f.io, events, "");
        try f.env.put("COPILOT_TEST_EVENTS", events);
        try f.env.put("MINECODE_COPILOT_SERVER", try Io.Dir.cwd().realPathFileAlloc(f.io, "host/test-fixtures/copilot-server.cjs", f.a));
    } else if (taskProvider(name)) {
        const root = try Io.Dir.cwd().realPathFileAlloc(f.io, dependencies orelse return error.MissingTaskDependencies, f.a);
        try Io.Dir.cwd().access(f.io, try join(f.a, &.{ root, "node_modules" }), .{});
        try f.env.put("MINECODE_E2E_TASK_DEPENDENCIES", root);
    }
}
