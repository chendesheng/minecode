//! Disposable workspace, isolated profile and real installed CLI.
const std = @import("std");
const builtin = @import("builtin");
const dsl = @import("dsl.zig");
const Str = dsl.Str;
const mem = std.mem;
const Allocator = mem.Allocator;
const Io = std.Io;
const cwd = Io.Dir.cwd;
const path = std.fs.path;
const join = path.join;
const Env = std.process.Environ.Map;
const fmt = std.fmt.allocPrint;
const windows = builtin.os.tag == .windows;
pub fn now(io: Io) i64 {
    return Io.Timestamp.now(io, .awake).toMilliseconds();
}
pub fn temp(a: Allocator, io: Io, env: *const Env, kind: Str) !Str {
    const parent = env.get(if (windows) "TEMP" else "TMPDIR") orelse if (windows) return error.MissingTemp else "/tmp";
    var rand: [12]u8 = undefined;
    try io.randomSecure(&rand);
    const name = try fmt(a, "minecode-{s}-{s}", .{ kind, std.fmt.bytesToHex(rand, .lower) });
    const dir = try join(a, &.{ parent, name });
    try cwd().createDir(io, dir, if (windows) .default_dir else .fromMode(0o700));
    return cwd().realPathFileAlloc(io, dir, a);
}
fn within(parent: Str, child: Str) bool {
    return child.len > parent.len and path.isSep(child[parent.len]) and if (windows) std.ascii.eqlIgnoreCase(parent, child[0..parent.len]) else dsl.starts(child, parent);
}
pub fn installation(a: Allocator, io: Io, prefix: Str, staged: bool, native_only: bool) !Str {
    const root = try cwd().realPathFileAlloc(io, prefix, a);
    const bin = try join(a, &.{ root, "bin", if (windows) "minecode.exe" else "minecode" });
    const exe = cwd().realPathFileAlloc(io, bin, a) catch |err| if (windows and err == error.FileNotFound) try cwd().realPathFileAlloc(io, bin[0 .. bin.len - 4], a) else return err;
    const package = path.dirname(path.dirname(exe) orelse return error.InvalidLauncher) orelse return error.InvalidLauncher;
    if (staged) {
        if (!dsl.eq(root, package)) return error.LauncherOutsidePackage;
    } else if (!within(try join(a, &.{ root, "opt", "minecode" }), package)) return error.LauncherOutsideInstallation;
    try cwd().access(io, try join(a, &.{ package, "share/minecode/extensions" }), .{});
    const host = try join(a, &.{ package, "lib/minecode/extensionHost.mjs" });
    if (native_only) {
        if (cwd().access(io, host, .{})) |_| return error.UnexpectedExtensionHost else |err| if (err != error.FileNotFound) return err;
    } else try cwd().access(io, host, .{});
    if (!windows) try cwd().access(io, exe, .{ .execute = true });
    return exe;
}
pub fn write(io: Io, file: Str, bytes: Str) !void {
    if (path.dirname(file)) |parent| try cwd().createDirPath(io, parent);
    try cwd().writeFile(io, .{ .sub_path = file, .data = bytes });
}
pub fn read(a: Allocator, io: Io, file: Str) !?Str {
    return cwd().readFileAlloc(io, file, a, .limited(128 * 1024 * 1024)) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
}
pub fn checked(a: Allocator, io: Io, base: Str, name: Str) !Str {
    try dsl.pathName(name);
    const result = try join(a, &.{ base, name });
    // Never follow a link introduced by a workspace, extension or shell step.
    var parts = mem.tokenizeAny(u8, result[base.len..], "/\\");
    while (parts.next()) |part| {
        const end = @intFromPtr(part.ptr) + part.len - @intFromPtr(result.ptr);
        const stat = cwd().statFile(io, result[0..end], .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => break,
            else => return err,
        };
        if (stat.kind != .directory and stat.kind != .file) return error.UnsafeFixturePath;
    }
    return result;
}
const defaults =
    \\{"workbench.iconMode":"plain","files.autoSave":"off","editor.quickSuggestions":false,
    \\ "editor.wordBasedSuggestions":"off","extensions.autoCheckUpdates":false,"extensions.autoUpdate":false,
    \\ "files.eol":"\n","terminal.integrated.defaultProfile.linux":"bash","terminal.integrated.defaultProfile.osx":"bash"}
;
pub const Fixture = struct {
    a: Allocator,
    io: Io,
    root: Str,
    launcher: Str,
    workspace: Str,
    env: Env,
    launcher_path: ?Str = null,
    profile: Str,
    extensions: Str,
    artifacts: Str,
    shell: Str,
    proposals: std.ArrayList(Str) = .empty,
    // Keep the setup shell unchanged. The application and its Git children
    // get a PATH without JavaScript runtimes, including system installs.
    pub fn excludeJavascriptRuntimesFromLauncherPath(f: *Fixture) !void {
        const search = f.env.get("PATH") orelse return error.MissingPath;
        var dirs = mem.tokenizeScalar(u8, search, path.delimiter);
        var allowed: std.ArrayList(Str) = .empty;
        while (dirs.next()) |dir| {
            var contains_runtime = false;
            for ([_]Str{ if (windows) "node.exe" else "node", if (windows) "bun.exe" else "bun" }) |runtime| {
                const executable = try join(f.a, &.{ dir, runtime });
                if (cwd().access(f.io, executable, .{})) |_| {
                    contains_runtime = true;
                    break;
                } else |_| {}
            }
            if (contains_runtime) continue;
            try allowed.append(f.a, dir);
        }
        if (!windows) {
            // The sync case runs a shell hook containing sleep.
            for ([_]Str{ "git", "sh", "sleep" }) |tool| {
                var original = mem.tokenizeScalar(u8, search, path.delimiter);
                while (original.next()) |dir| {
                    const source = try join(f.a, &.{ dir, tool });
                    cwd().access(f.io, source, .{ .execute = true }) catch continue;
                    for (allowed.items) |kept| {
                        if (mem.eql(u8, dir, kept)) break;
                    } else try cwd().symLink(f.io, source, try join(f.a, &.{ f.root, "bin", tool }), .{});
                    break;
                } else return error.MissingNativeTool;
            }
        }
        f.launcher_path = try mem.join(f.a, &.{path.delimiter}, allowed.items);
    }

    pub fn init(a: Allocator, io: Io, env: *const Env, root: Str, launcher: Str, artifacts: Str) !Fixture {
        const home = try join(a, &.{ root, "home" });
        const helpers = try join(a, &.{ root, "bin" });
        var f: Fixture = .{ .a = a, .io = io, .root = root, .launcher = launcher, .artifacts = artifacts, .workspace = try join(a, &.{ root, "workspace" }), .profile = try join(a, &.{ root, "profile" }), .extensions = try join(a, &.{ root, "extensions" }), .env = Env.init(a), .shell = "/bin/bash" };
        for ([_]Str{ "workspace", "profile/User", "profile/logs", "home", "extensions", "tmp", "bin" }) |d| try cwd().createDirPath(io, try join(a, &.{ root, d }));
        try write(io, try join(a, &.{ f.profile, "User/settings.json" }), defaults);
        const e = &f.env;
        try e.put("HOME", home);
        try e.put("MINECODE_E2E_OPEN_LOG", try f.file(a, "logs/external-opens.log"));
        try e.put("MINECODE_E2E_TESTIDS", "1");
        try e.put("TERM", "xterm-256color");
        try e.put("COLORTERM", "truecolor");
        try e.put("LANG", "en_US.UTF-8");
        try e.put("GIT_CONFIG_NOSYSTEM", "1");
        try e.put("GIT_TERMINAL_PROMPT", "0");
        var paths: std.ArrayList(Str) = .empty;
        try paths.append(a, helpers);
        if (windows) {
            for ([_]Str{ "SystemRoot", "windir", "COMSPEC", "PATHEXT", "PROCESSOR_ARCHITECTURE", "PROCESSOR_ARCHITEW6432", "NUMBER_OF_PROCESSORS", "OS", "PROGRAMDATA", "PROGRAMFILES", "PROGRAMFILES(X86)", "PROGRAMW6432", "USERNAME", "USERDOMAIN" }) |k| {
                if (env.get(k)) |v| try e.put(k, v);
            }
            for ([_]Str{ "open.cmd", "xdg-open.cmd" }) |name| try write(io, try join(a, &.{ helpers, name }), "@echo off\r\necho ^<%~1^> >> \"%MINECODE_E2E_OPEN_LOG%\"\r\n");
            const git = try join(a, &.{ env.get("ProgramFiles") orelse "C:\\Program Files", "Git" });
            for ([_]Str{ "usr/bin", "mingw64/bin", "cmd", "bin" }) |dir| try paths.append(a, try join(a, &.{ git, dir }));
            f.shell = try join(a, &.{ git, "bin/bash.exe" });
            try e.put("USERPROFILE", home);
            try e.put("APPDATA", try join(a, &.{ home, "AppData/Roaming" }));
            try e.put("LOCALAPPDATA", try join(a, &.{ home, "AppData/Local" }));
            for ([_]Str{ "APPDATA", "LOCALAPPDATA" }) |k| try cwd().createDirPath(io, e.get(k).?);
            for ([_]Str{ "TEMP", "TMP" }) |k| try e.put(k, try join(a, &.{ root, "tmp" }));
        } else {
            const opener = try join(a, &.{ helpers, if (builtin.os.tag == .macos) "open" else "xdg-open" });
            try cwd().writeFile(io, .{ .sub_path = opener, .flags = .{ .permissions = .executable_file }, .data = "#!/bin/sh\n[ \"$#\" -eq 1 ] || exit 1\nprintf '<%s>\\n' \"$1\" >> \"$MINECODE_E2E_OPEN_LOG\"\n" });
            try e.put("BASH_SILENCE_DEPRECATION_WARNING", "1");
            try e.put("XDG_CONFIG_HOME", try join(a, &.{ home, "config" }));
            try e.put("XDG_DATA_HOME", try join(a, &.{ home, "data" }));
            try e.put("XDG_CACHE_HOME", try join(a, &.{ home, "cache" }));
            if (env.get("TMPDIR")) |v| try e.put("TMPDIR", v);
        }
        try paths.append(a, env.get("PATH") orelse return error.MissingPath);
        try e.put("PATH", try mem.join(a, &.{path.delimiter}, paths.items));
        try e.put("SHELL", f.shell);
        return f;
    }
    pub fn file(f: *Fixture, a: Allocator, name: Str) !Str {
        if (dsl.starts(name, "logs/") or dsl.starts(name, "logs\\")) {
            const rest = name["logs/".len..];
            if (rest.len == 0) return error.InvalidFixturePath;
            var parts: std.ArrayList(Str) = .empty;
            try parts.append(a, "logs");
            var tokens = mem.tokenizeAny(u8, rest, "/\\");
            while (tokens.next()) |part| try parts.append(a, part);
            if (parts.items.len < 2) return error.InvalidFixturePath;
            return checked(a, f.io, f.profile, try join(a, parts.items));
        }
        return checked(a, f.io, f.workspace, name);
    }
    pub fn settings(f: *Fixture, raw: Str) !void {
        const target = try checked(f.a, f.io, f.profile, "User/settings.json");
        var values = try std.json.parseFromSliceLeaky(std.json.Value, f.a, (try read(f.a, f.io, target)) orelse "{}", .{});
        const updates = try std.json.parseFromSliceLeaky(std.json.Value, f.a, raw, .{});
        if (values != .object or updates != .object) return error.InvalidSettings;
        var it = updates.object.iterator();
        while (it.next()) |item| try values.object.put(f.a, item.key_ptr.*, item.value_ptr.*);
        try write(f.io, target, try std.json.Stringify.valueAlloc(f.a, values, .{}));
    }
    pub fn command(f: *Fixture, a: Allocator, args: []const Str, timeout: f64) !Str {
        const res = std.process.run(a, f.io, .{ .argv = args, .cwd = .{ .path = f.workspace }, .environ_map = &f.env, .timeout = .{ .duration = .{ .clock = .awake, .raw = .fromMilliseconds(@intFromFloat(timeout * 1000)) } } }) catch |err| switch (err) {
            error.Timeout => {
                try write(f.io, try join(a, &.{ f.artifacts, "command.txt" }), try fmt(a, "{s} timed out after {d} ms\n", .{ args[0], @as(i64, @intFromFloat(timeout * 1000)) }));
                return error.CommandTimeout;
            },
            else => return err,
        };
        if (res.term != .exited or res.term.exited != 0) {
            std.debug.print("{s} failed: {s}\n{s}\n", .{ args[0], res.stdout, res.stderr });
            try write(f.io, try join(a, &.{ f.artifacts, "command.txt" }), try mem.concat(a, u8, &.{ res.stdout, res.stderr }));
            return error.CommandFailed;
        }
        return if (windows) try mem.replaceOwned(u8, a, res.stdout, "\r\n", "\n") else res.stdout;
    }
    pub fn cli(f: *Fixture) !std.ArrayList(Str) {
        var args: std.ArrayList(Str) = .empty;
        try args.appendSlice(f.a, &.{ f.launcher, "--user-data-dir", f.profile, "--extensions-dir", f.extensions });
        try args.appendSlice(f.a, f.proposals.items);
        return args;
    }
    pub fn package(f: *Fixture, name: Str, target: Str, timeout: f64) !void {
        try cwd().createDirPath(f.io, path.dirname(target).?);
        const builder = try cwd().realPathFileAlloc(f.io, "host/package-fixture.mjs", f.a);
        _ = try f.command(f.a, &.{ "bun", builder, name, target }, timeout);
    }
    pub fn install(f: *Fixture, raw_spec: Str, proposed: bool, timeout_s: ?f64, remaining: f64) !void {
        const a = f.a;
        const timeout = @min(timeout_s orelse 120, remaining);
        var spec = raw_spec;
        var parts = mem.splitScalar(u8, spec, '@');
        var id = parts.first();
        var version = parts.next();
        if (mem.endsWith(u8, spec, ".vsix")) {
            spec = try f.file(a, spec);
            if (dsl.eq(path.dirname(spec).?, try f.file(a, "fixtures"))) {
                cwd().access(f.io, spec, .{}) catch |err| {
                    if (err != error.FileNotFound) return err;
                    try f.package(path.stem(spec), spec, timeout);
                };
            }
            const m = try manifest(a, f.io, spec);
            id = try fmt(a, "{s}.{s}", .{ m.publisher, m.name });
            version = m.version;
        }
        var args = try f.cli();
        try args.appendSlice(a, &.{ "--install-extension", spec });
        const output = try f.command(a, args.items, timeout);
        // A bundled extension may result in a successful no-op. Verify the
        // requested version is present in the isolated user installation.
        var list = try f.cli();
        try list.appendSlice(a, &.{ "--list-extensions", "--show-versions" });
        const inventory = try f.command(a, list.items, timeout);
        var lines = mem.tokenizeAny(u8, inventory, "\r\n");
        while (lines.next()) |entry| {
            const sep = mem.findScalarLast(u8, entry, '@') orelse continue;
            if (!std.ascii.eqlIgnoreCase(entry[0..sep], id)) continue;
            if (version) |v| if (!dsl.eq(v, "prerelease") and !dsl.eq(v, entry[sep + 1 ..])) continue;
            if (proposed) try f.proposals.append(a, try fmt(a, "--enable-proposed-api={s}", .{id}));
            return;
        }
        std.debug.print("{s} missing from user inventory: {s}\n", .{ spec, output });
        return error.MissingInstalledExtension;
    }
};
const Manifest = struct { publisher: Str, name: Str, version: Str };
fn manifest(a: Allocator, io: Io, file: Str) !Manifest {
    const archive = try cwd().openFile(io, file, .{});
    defer archive.close(io);
    var buffer: [8192]u8 = undefined;
    var reader = archive.reader(io, &buffer);
    var iterator = try std.zip.Iterator.init(&reader);
    var filename: [std.fs.max_path_bytes]u8 = undefined;
    while (try iterator.next()) |entry| {
        if (!dsl.eq(try entry.getFilename(&reader, &filename, .{}), "extension/package.json")) continue;
        if (entry.uncompressed_size > 16 * 1024 * 1024) return error.InvalidManifest;
        const data = try a.alloc(u8, @intCast(entry.uncompressed_size));
        var writer: Io.Writer = .fixed(data);
        try entry.extractTo(&reader, &writer);
        if (writer.end != data.len or std.hash.Crc32.hash(data) != entry.crc32) return error.InvalidManifest;
        return std.json.parseFromSliceLeaky(Manifest, a, data, .{ .ignore_unknown_fields = true });
    }
    return error.MissingManifest;
}

test "workspace paths reject traversal and intermediate or dangling symlinks" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    _ = try checked(a, io, root, "new/example.txt");
    try std.testing.expectError(error.InvalidFixturePath, checked(a, io, root, "new/../unsafe"));
    try std.testing.expectError(error.InvalidFixturePath, checked(a, io, root, "C:\\unsafe"));
    if (windows) return;
    try tmp.dir.symLink(io, "..", "link", .{ .is_directory = true });
    try tmp.dir.symLink(io, "missing", "dangling", .{});
    try std.testing.expectError(error.UnsafeFixturePath, checked(a, io, root, "link/file"));
    try std.testing.expectError(error.UnsafeFixturePath, checked(a, io, root, "dangling"));
}

test "logs paths resolve under the profile logs directory" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const workspace = try join(a, &.{ root, "workspace" });
    const profile = try join(a, &.{ root, "profile" });
    try cwd().createDirPath(io, workspace);
    try cwd().createDirPath(io, try join(a, &.{ profile, "logs" }));
    var f: Fixture = .{
        .a = a,
        .io = io,
        .root = root,
        .launcher = "launcher",
        .workspace = workspace,
        .env = Env.init(a),
        .profile = profile,
        .extensions = try join(a, &.{ root, "extensions" }),
        .artifacts = try join(a, &.{ root, "artifacts" }),
        .shell = "/bin/sh",
    };
    try std.testing.expectEqualStrings(try join(a, &.{ profile, "logs", "main.log" }), try f.file(a, "logs/main.log"));
    try std.testing.expectEqualStrings(try join(a, &.{ profile, "logs", "vendor", "server.log" }), try f.file(a, "logs/vendor/server.log"));
    try std.testing.expectEqualStrings(try join(a, &.{ workspace, "main.log" }), try f.file(a, "main.log"));
    try std.testing.expectError(error.InvalidFixturePath, f.file(a, "logs/../main.log"));
    try std.testing.expectError(error.InvalidFixturePath, f.file(a, "logs/"));
}
