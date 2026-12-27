//! Entry point for the Minecode E2E DSL: lexer -> parser -> static checker.
//! The caller owns a script arena. Parse and validate the complete script
//! before performing any fixture I/O.
const std = @import("std");
const Allocator = std.mem.Allocator;
const mem = std.mem;

pub const ast = @import("dsl/ast.zig");
pub const lexer = @import("dsl/lexer.zig");
pub const parser = @import("dsl/parser.zig");
pub const check = @import("dsl/check.zig");
pub const util = @import("dsl/util.zig");

pub const Str = ast.Str;
pub const last = ast.last;
pub const Locator = ast.Locator;
pub const Script = ast.Script;
pub const Stmt = ast.Stmt;
pub const Expr = ast.Expr;
pub const Location = lexer.Location;

pub const eq = util.eq;
pub const starts = util.starts;
pub const trim = util.trim;
pub const matches = util.matches;
pub const pathName = util.pathName;
pub const keyBytes = util.keyBytes;

pub fn parse(a: Allocator, raw: Str, at: *Location) !Script {
    if (!std.unicode.utf8ValidateSlice(raw)) return error.InvalidUtf8;
    const source = try mem.replaceOwned(u8, a, raw, "\r\n", "\n");
    const tokens = try lexer.tokenize(a, source, at);
    var script = try parser.parse(a, source, tokens, at);
    try check.check(a, &script, at);
    return script;
}

test {
    _ = ast;
    _ = lexer;
    _ = parser;
    _ = check;
    _ = util;
}

test "parse full script with fenced strings, settings map, keys, screen filters, and blocks" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var at: Location = .{};
    const script = try parse(arena.allocator(),
        \\file("path").write(```
        \\  raw
        \\```)
        \\sh(```sh
        \\    true
        \\    ```)
        \\app.setSettings({
        \\    "editor.tabSize": 4,
        \\    "editor.stickyScroll.enabled": true,
        \\})
        \\app.launch("path", cols=72, session=true)
        \\app.type("x\n", key("Ctrl+Shift+Right"), key("F12"))
        \\expect {
        \\    screen(.editor, onRow="x", left=2, bg="#ABC123") contains "x"
        \\    screen(:last) not contains "oops"
        \\}
        \\expect app.stopped
        \\expect app.children.stopped
        \\app.launch()
    , &at);
    try std.testing.expectEqual(@as(usize, 9), script.stmts.len);
    try std.testing.expect(script.track_processes);
    const write_arg = script.stmts[0].call.pos_args[0].literal.value.string;
    try std.testing.expectEqualStrings("  raw\n", write_arg);
    const sh_arg = script.stmts[1].call.pos_args[0].literal.value.string;
    try std.testing.expectEqualStrings("true\n", sh_arg);
    try std.testing.expectEqual(@as(usize, 2), script.stmts[5].expect.exprs.len);
    try std.testing.expectEqual(ast.AppState.stopped, script.stmts[6].expect.app_wait_state.?);
    try std.testing.expect(script.stmts[7].expect.children_stopped);
}

test "parse file, clipboard, screen, snapshot, highlights, cursor, and spatial comparisons" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var at: Location = .{};
    const script = try parse(arena.allocator(),
        \\app.launch()
        \\expect file("notes.txt").exists
        \\expect file("notes.txt").text == "hello"
        \\expect file("logs/main.log").text contains "one" and file("logs/main.log").text contains "two"
        \\expect(timeout=5s) file("logs/main.log").text not matches "bad"
        \\expect clipboard.text == "hello"
        \\expect clipboard.text not contains "bad"
        \\expect(timeout=5s) clipboard.text matches "^https://"
        \\expect screen(.editor.tabs:1).snapshot == file("../snapshots/resize-row.ansi").text
        \\expect file("../snapshots/resize-row.ansi").text == screen(.editor.tabs:1).snapshot
        \\expect screen(.editor.content).highlights == file("../syntax/heredoc-languages.snapshot.json").text
        \\expect file("../syntax/heredoc-languages.snapshot.json").text == screen(.editor.content).highlights
        \\expect screen().col("leaf.txt") > screen().col("deeper")
        \\expect screen(.sidepanel.scm).count("hunks.txt") == 2
        \\expect screen(.editor, text="needle").cursor.style == "steady-underline"
        \\expect screen(text="alpha").cursor.shape == "block"
        \\expect not cursor.visible
        \\expect cursor.col == 40 and cursor.row == 4
        \\expect app.extensionHost.ready
        \\expect(for=2s) not process("tsserver.js").running
        \\app.press("Alt+Q")
        \\expect app.state == "stopped"
        \\expect not process("tsserver.js").running
        \\expect app.children.stopped
    , &at);
    try std.testing.expectEqual(@as(usize, 24), script.stmts.len);
    try std.testing.expectEqual(@as(?u64, 5000), script.stmts[4].expect.timeout_ms);
    try std.testing.expect(script.stmts[18].expect.extension_host_ready);
    try std.testing.expectEqual(@as(?u64, 2000), script.stmts[19].expect.hold_ms);
    try std.testing.expectEqual(ast.AppState.stopped, script.stmts[21].expect.app_wait_state.?);
}

test "reject malformed syntax, invalid types, and illegal session transitions" {
    for ([_]Str{
        // Lifecycle transitions
        "app.launch()\napp.installExtension(\"pub.name\")\n",
        "app.installExtension(\"../evil.vsix\")\napp.launch()\n",
        "app.installExtension(\"pub.name@\")\napp.launch()\n",
        "app.launch()\nexpect app.children.stopped\n",
        "app.launch()\nexpect not app.suspended\n",
        "expect app.suspended\napp.launch()\n",
        "expect not process(\"tsserver.js\").running\napp.launch()\n",
        "app.launch()\nexpect app.stopped\nexpect process(\"tsserver.js\").running\n",
        "app.type(\"x\")\napp.launch()\n",
        "app.launch()\napp.launch()\n",
        "app.launch()\napp.setSettings({})\n",
        "file(\"x\").write(\"data\")\n",
        "fswatch(\"workspace\", \"f\") {\napp.launch()\n",
        "app.launch()\nfswatch(\"a\", \"b\") {\n  fswatch(\"a\", \"c\") {}\n}\n",
        // Unknown identifiers/functions/methods/properties
        "app.launch()\nunknown()\n",
        "app.launch()\nexpect unknown().text == \"x\"\n",
        "app.launch()\nexpect screen(.editor).bogus == \"x\"\n",
        "app.launch()\nscreen(.editor).bogus(\"x\")\n",
        "app.launch()\nexpect screen(.editor)\n",
        "app.launch()\nscreen(.editor)\n",
        // Bad arguments, options, and literals
        "app.launch(cols=0)\n",
        "app.launch(gitPager=\"log\")\n",
        "app.launch(gitPager=\"diff\", session=true)\n",
        "app.launch(gitPager=\"show\", shell=true)\n",
        "app.launch(gitPager=\"diff\", noWorkspace=true)\n",
        "app.launch(\"file.txt\", gitPager=\"show\")\n",
        "app.launch()\napp.type(\"text\", key(\"Ctrl+Unsupported\"))\n",
        "app.launch()\napp.press(\"Ctrl+Unsupported\")\n",
        "app.launch()\nexpect screen(:0) contains \"x\"\n",
        "app.launch()\nexpect screen(.bad!) contains \"x\"\n",
        "app.launch()\nexpect screen(.picker:abc) contains \"x\"\n",
        "app.launch()\nexpect screen(left=5, right=3) contains \"x\"\n",
        "app.launch()\nexpect screen(top=5, bottom=2) contains \"x\"\n",
        "app.launch()\nexpect screen(:2, top=1) contains \"x\"\n",
        "app.launch()\nexpect screen(col=2, left=1) contains \"x\"\n",
        "app.launch()\nexpect screen(row=2, bottom=4) contains \"x\"\n",
        "app.launch()\nexpect screen(fg=\"red\") contains \"x\"\n",
        "app.launch()\nexpect screen(onRow=\"a\", onRow=\"b\") contains \"x\"\n",
        "app.launch()\nexpect screen(unknown=\"a\") contains \"x\"\n",
        "app.launch()\nscreen(.editor).click()\n",
        "app.launch()\nscreen(.editor).click(\"\")\n",
        "app.launch()\nscreen(.editor, text=\"a\").click(\"b\")\n",
        "app.launch()\nscreen(.editor).click(\"x\", count=0)\n",
        "app.launch()\nscreen(.editor).click(\"x\", button=\"middle\")\n",
        "app.launch()\nscreen(.editor).scroll(\"x\", \"sideways\")\n",
        "app.launch()\nscreen(.editor).scroll(\"x\", \"down\", 0)\n",
        "app.launch()\nscreen(.editor).scroll(\"x\")\n",
        "app.launch()\nexpect(timeout=5s, for=2s) screen() contains \"x\"\n",
        "app.launch()\nexpect(for=0s) screen() contains \"x\"\n",
        "app.launch()\nexpect(timeout=1s, timeout=2s) screen() contains \"x\"\n",
        "app.launch()\nexpect(unknown=1s) screen() contains \"x\"\n",
        "app.launch()\nexpect {}\n",
        "app.launch()\nexpect {\n  app.press(\"Enter\")\n}\n",
        "app.launch()\nexpect {\n  app.stopped\n}\n",
        "app.launch()\nexpect file(\"x\").text matches \"[\"\n",
        "app.launch()\nexpect clipboard.text matches \"[\"\n",
        "app.launch()\nexpect screen(.editor.content).highlights != file(\"snap.json\").text\n",
        "app.launch()\nexpect screen(.editor.content).highlights contains \"x\"\n",
        "app.launch()\nexpect file(\"/abs/path\").exists\n",
        "file(\"../outside\").write(\"bad\")\napp.launch()\n",
        "app.launch(\"/tmp/outside\")\n",
        "app.setSettings([])\napp.launch()\n",
        "app.launch()\nexpect screen() contains \"unterminated\n",
        "file(\"x\").write(```txt\nabc\napp.launch()\n",
    }) |s| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var at: Location = .{};
        if (parse(arena.allocator(), s, &at)) |_| {
            std.debug.print("accepted invalid script:\n{s}\n", .{s});
            return error.AcceptedInvalidScript;
        } else |_| {}
    }
}
