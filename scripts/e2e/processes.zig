//! Track only descendants of the disposable PTY. Keep creation time and
//! last known arguments so a reparented server remains observable after quit.
const std = @import("std");
const windows = @import("builtin").os.tag == .windows;
const dsl = @import("dsl.zig");
const Str = dsl.Str;
const mem = std.mem;
const Process = struct {
    pid: u32,
    parent: u32,
    stopped: bool,
    started: Str,
    command: Str,
    fn parse(line: Str) ?Process {
        var fields = mem.tokenizeAny(u8, line, " \t\r");
        const pid = std.fmt.parseInt(u32, fields.next() orelse return null, 10) catch return null;
        const parent = std.fmt.parseInt(u32, fields.next() orelse return null, 10) catch return null;
        const state = fields.next() orelse return null;
        if (state[0] == 'Z') return null;
        const start = fields.index;
        for (0..if (windows) @as(usize, 1) else 5) |_| _ = fields.next() orelse return null;
        return .{ .pid = pid, .parent = parent, .started = dsl.trim(line[start..fields.index]), .stopped = state[0] == 'T', .command = dsl.trim(fields.rest()) };
    }
    fn matches(p: Process, needle: Str) bool {
        return commandMatches(p.command, needle, windows);
    }
    fn commandMatches(command: Str, needle: Str, windows_paths: bool) bool {
        var args = mem.tokenizeAny(u8, command, " \t\"");
        while (args.next()) |arg| {
            if (windows_paths and std.ascii.endsWithIgnoreCase(arg, ".exe")) {
                const base = if (mem.findScalarLast(u8, arg, '\\')) |i| arg[i + 1 ..] else arg;
                if (std.ascii.eqlIgnoreCase(std.fs.path.stem(base), needle)) return true;
            }
            if (arg.len < needle.len) continue;
            const at = arg.len - needle.len;
            if (at > 0 and arg[at - 1] != '/' and arg[at - 1] != '\\') continue;
            if (!windows_paths and dsl.eq(arg[at..], needle)) return true;
            if (windows_paths) {
                for (arg[at..], needle) |c, n| {
                    if (std.ascii.toLower(if (c == '\\') '/' else c) != std.ascii.toLower(n)) break;
                } else return true;
            }
        }
        return false;
    }
};
test "process names match complete path components with Windows executable suffixes" {
    const command = "\"C:\\Program Files\\node\\Node.EXE\" foo\\lib\\server.js";
    try std.testing.expect(Process.commandMatches(command, "node", true));
    try std.testing.expect(Process.commandMatches(command, "lib/server.js", true));
    try std.testing.expect(!Process.commandMatches(command, "ode", true));
    try std.testing.expect(!Process.commandMatches("/bin/node.exe", "node", false));
}
pub const Tree = struct {
    root: u32,
    arena: mem.Allocator,
    known: std.AutoHashMapUnmanaged(u32, Process) = .empty,
    job: ?u32 = null,
    pub fn observe(t: *Tree, io: std.Io, root_alive: bool) !void {
        var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const args: []const Str = if (windows) &.{
            "powershell.exe", "-NoProfile", "-NonInteractive", "-Command",
            \\Get-CimInstance Win32_Process | Where-Object CreationDate | ForEach-Object { "$($_.ProcessId) $($_.ParentProcessId) R $($_.CreationDate.Ticks) $($_.CommandLine)" }
        } else &.{ "/bin/ps", "-axww", "-o", "pid=,ppid=,state=,lstart=,command=" };
        const result = try std.process.run(a, io, .{ .argv = args });
        if (result.term != .exited or result.term.exited != 0) return error.ProcessListFailed;
        try t.update(a, result.stdout, root_alive);
    }
    fn update(t: *Tree, a: mem.Allocator, listing: Str, root_alive: bool) !void {
        var all: std.AutoHashMapUnmanaged(u32, Process) = .empty;
        var lines = mem.splitScalar(u8, listing, '\n');
        while (lines.next()) |line| if (Process.parse(line)) |p| try all.put(a, p.pid, p);
        var old = t.known.valueIterator();
        while (old.next()) |prev| {
            if (all.get(prev.pid)) |p| {
                if (dsl.eq(p.started, prev.started)) {
                    prev.stopped = p.stopped;
                    prev.parent = p.parent;
                    if (p.command.len != 0 and !dsl.eq(p.command, prev.command)) prev.command = try t.arena.dupe(u8, p.command);
                    continue;
                }
            }
            prev.pid = 0;
        }
        var changed = true;
        while (changed) {
            changed = false;
            var it = all.valueIterator();
            while (it.next()) |p| {
                if (t.known.contains(p.pid)) continue;
                if (p.parent == t.root and root_alive) {
                    if (t.job == null) t.job = p.pid;
                } else if (t.known.get(p.parent)) |parent| {
                    if (parent.pid == 0) continue;
                } else continue;
                var copy = p.*;
                copy.started = try t.arena.dupe(u8, p.started);
                copy.command = try t.arena.dupe(u8, p.command);
                try t.known.put(t.arena, p.pid, copy);
                changed = true;
            }
        }
    }
    pub fn running(t: *Tree, needle: ?Str) bool {
        var it = t.known.valueIterator();
        while (it.next()) |p| {
            if (p.pid != 0 and (needle == null or p.matches(needle.?))) return true;
        }
        return false;
    }
    pub fn jobState(t: *Tree) ?bool {
        const p = t.known.get(t.job orelse return null) orelse return null;
        return if (p.pid == 0) null else p.stopped;
    }
    pub fn cleanup(t: *Tree, io: std.Io) void {
        // ConPTY owns a kill-on-close job. On POSIX recheck identity after
        // reaping the PTY leader before killing any remaining descendants.
        if (windows or !t.running(null)) return;
        t.observe(io, false) catch return;
        var it = t.known.valueIterator();
        while (it.next()) |p| {
            if (p.pid > 1) _ = std.c.kill(@intCast(p.pid), .KILL);
        }
    }
};

test "reparented child survives quit observation, reused pid does not" {
    if (windows) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tree = Tree{ .arena = a, .root = 23 };
    try tree.update(a, "42 25 R Tue Jun 2 09:10 2026 node /a/server.js\n25 23 S Tue Jun 2 09:09 2026 host", true);
    try tree.update(a, "42 1 R Tue Jun 2 09:10 2026", false);
    try std.testing.expect(tree.running("server.js"));
    try tree.update(a, "42 1 R Tue Jun 2 09:11 2026 node /a/server.js", false);
    try std.testing.expect(!tree.running(null));
}
