//! Renders Markdown Mermaid fences with the external `merman-cli` renderer.
//!
//! Terminal adaptation of the upstream Mermaid Markdown preview script. The
//! browser preview injects a script that renders SVG into the webview. The
//! terminal has no webview, so the host resolves an installed `merman-cli` and
//! runs it directly. When image placeholders are available it publishes a
//! transparent SVG data URL; the UI image pipeline rasterizes that SVG for
//! kitty/Ghostty placeholder cells. Unicode and ASCII remain the fallback for
//! terminals without image support.
//!
//! The renderer keeps one job per owner. `lookup` starts a job and returns null
//! until `poll` installs the result; the Markdown render then keeps the source
//! fence. Results are cached by fence source until the owner invalidates them
//! (document version, image mode, or theme change).

const std = @import("std");
const builtin = @import("builtin");

const processes = @import("../../../../vs/base/node/processes.zig");
const dispatch = @import("../../../../vs/base/common/windowDispatch.zig");
const markdown = @import("../../../../vs/editor/common/markdown/markdownTerminalRenderer.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const Theme = enum { dark, default };

pub const Options = struct {
    /// Use an SVG image when the terminal supports image placeholders.
    images: bool = false,
    theme: Theme = .dark,
};

/// The same limits as the Markdown preview's worker renderers: a single fence
/// cannot make the preview allocate without bound.
const max_source_bytes = 32 * 1024;
const max_image_bytes = 8 * 1024 * 1024;
const max_text_bytes = 256 * 1024;
const timeout_seconds = 15;

pub const Renderer = struct {
    allocator: Allocator,
    io: ?Io = null,
    delivery: ?*dispatch.Task = null,
    /// The preview resets on every document version; extension details keep a
    /// cache across tab switches and clear it explicitly.
    version: ?u32 = null,
    options: Options = .{},
    command_checked: bool = false,
    command: ?[]u8 = null,
    unavailable: bool = false,
    cache: std.StringHashMapUnmanaged(?markdown.Rendered) = .empty,
    job: ?*Job = null,

    const Kind = enum { svg, unicode, ascii };

    const Job = struct {
        source: []u8,
        command: []const u8,
        options: Options,
        allocator: Allocator,
        io: Io,
        done: std.atomic.Value(bool) = .init(false),
        delivery: ?*dispatch.Task = null,
        missing_command: bool = false,
        future: Io.Future(?markdown.Rendered) = undefined,
    };

    pub fn reset(self: *Renderer, version: u32) void {
        if (self.version == version) return;
        self.clear();
        self.version = version;
    }

    /// Returns true when the options changed and the cached results were
    /// dropped. Callers use the result to refresh their parsed content.
    pub fn setOptions(self: *Renderer, options: Options) bool {
        if (std.meta.eql(self.options, options)) return false;
        self.options = options;
        self.clear();
        return true;
    }

    pub fn deinit(self: *Renderer) void {
        self.clear();
        self.cache.deinit(self.allocator);
        if (self.command) |command| self.allocator.free(command);
    }

    /// Drops cached diagrams and any in-flight job. Used when the owner's
    /// Markdown source is replaced without a version number (extension
    /// details) or a pane is reset.
    pub fn invalidate(self: *Renderer) void {
        self.clear();
    }

    fn clear(self: *Renderer) void {
        if (self.job) |job| {
            self.job = null;
            if (job.future.cancel(job.io)) |rendered| freeRendered(self.allocator, rendered);
            self.allocator.free(job.source);
            self.allocator.destroy(job);
        }
        var entries = self.cache.iterator();
        while (entries.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            if (entry.value_ptr.*) |rendered| freeRendered(self.allocator, rendered);
        }
        self.cache.clearRetainingCapacity();
    }

    pub fn lookup(context: *anyopaque, source: []const u8) ?markdown.Rendered {
        const self: *Renderer = @ptrCast(@alignCast(context));
        if (self.cache.get(source)) |rendered| return rendered;
        if (self.job != null or self.unavailable or source.len > max_source_bytes) return null;
        const io = self.io orelse return null;
        self.resolveCommand(io);

        const job = self.allocator.create(Job) catch return null;
        const owned = self.allocator.dupe(u8, source) catch {
            self.allocator.destroy(job);
            return null;
        };
        job.* = .{
            .source = owned,
            .command = self.command orelse defaultCommand(),
            .options = self.options,
            .allocator = self.allocator,
            .io = io,
            .delivery = self.delivery,
        };
        job.future = io.concurrent(render, .{job}) catch {
            self.allocator.free(owned);
            self.allocator.destroy(job);
            return null;
        };
        self.job = job;
        return null;
    }

    pub fn poll(self: *Renderer) bool {
        const job = self.job orelse return false;
        if (!job.done.load(.acquire)) return false;
        const rendered = job.future.await(job.io);
        if (job.missing_command) self.unavailable = true;
        self.cache.put(self.allocator, job.source, rendered) catch {
            self.allocator.free(job.source);
            if (rendered) |value| freeRendered(self.allocator, value);
        };
        self.allocator.destroy(job);
        self.job = null;
        return true;
    }

    /// Resolves the executable once. `MINECODE_MERMAN_CLI` may be an absolute
    /// path or a command name; the app-installed sibling and PATH follow.
    fn resolveCommand(self: *Renderer, io: Io) void {
        if (self.command_checked) return;
        self.command_checked = true;

        if (std.c.getenv("MINECODE_MERMAN_CLI")) |raw| {
            const value = std.mem.span(raw);
            if (value.len > 0) {
                if (!std.fs.path.isAbsolute(value) and std.mem.indexOfAny(u8, value, "/\\") == null) {
                    self.command = self.allocator.dupe(u8, value) catch return;
                    return;
                }
                if (self.fileAccessible(io, value)) {
                    self.command = self.allocator.dupe(u8, value) catch return;
                    return;
                }
            }
        }

        const backing_io = dispatch.backingIo(io);
        const dir = std.process.executableDirPathAlloc(backing_io, self.allocator) catch return;
        defer self.allocator.free(dir);
        const name = if (builtin.os.tag == .windows) "merman-cli.exe" else "merman-cli";
        const path = std.fs.path.resolveAlloc(self.allocator, &.{ dir, "../lib/minecode", name }) catch return;
        if (self.fileAccessible(io, path)) {
            self.command = path;
        } else {
            self.allocator.free(path);
        }
    }

    fn fileAccessible(self: *const Renderer, io: Io, path: []const u8) bool {
        _ = self;
        Io.Dir.cwd().access(dispatch.backingIo(io), path, .{}) catch return false;
        return true;
    }

    fn render(job: *Job) ?markdown.Rendered {
        defer if (job.delivery) |delivery| delivery.post();
        defer job.done.store(true, .release);
        return dispatch.workerCall(job.io, run, .{job}) catch null;
    }

    fn run(job: *Job) !?markdown.Rendered {
        const io = dispatch.backingIo(job.io);
        const deadline = (Io.Timeout{ .duration = .{ .raw = .fromSeconds(timeout_seconds), .clock = .awake } }).toDeadline(io);

        if (job.options.images) {
            if (try attempt(job, io, .svg, deadline)) |rendered| return rendered;
        }
        if (try attempt(job, io, .unicode, deadline)) |rendered| return rendered;
        if (try attempt(job, io, .ascii, deadline)) |rendered| return rendered;
        return null;
    }

    fn attempt(job: *Job, io: Io, kind: Kind, deadline: Io.Timeout) !?markdown.Rendered {
        const format = switch (kind) {
            .svg => "svg",
            .unicode => "unicode",
            .ascii => "ascii",
        };
        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(job.allocator);
        try argv.appendSlice(job.allocator, &.{ job.command, "render", "-", "--format", format, "--output", "-" });
        if (kind == .svg) {
            try argv.appendSlice(job.allocator, &.{ "--theme", @tagName(job.options.theme), "--background", "transparent" });
        } else {
            try argv.appendSlice(job.allocator, &.{ "--ascii-color", "plain" });
        }

        var child = processes.spawn(io, .{
            .argv = argv.items,
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .ignore,
        }) catch |err| switch (err) {
            error.FileNotFound => {
                job.missing_command = true;
                return error.CommandNotFound;
            },
            else => return err,
        };
        defer child.killAndWait(io);

        try child.stdin.?.writeStreamingAll(io, job.source);
        child.stdin.?.close(io);
        child.stdin = null;

        const max_bytes: usize = if (kind == .svg) max_image_bytes else max_text_bytes;
        const output = (try readStdout(job.allocator, io, child.stdout.?, deadline, max_bytes)) orelse return null;
        const term = child.wait(io) catch |err| {
            job.allocator.free(output);
            return err;
        };
        if (term != .exited or term.exited != 0) {
            job.allocator.free(output);
            return null;
        }

        if (kind == .svg) {
            defer job.allocator.free(output);
            if (!isSvg(output)) return null;
            return try svgResult(job.allocator, output);
        }
        if (output.len == 0) {
            job.allocator.free(output);
            return null;
        }
        return .{ .text = output };
    }

    fn readStdout(allocator: Allocator, io: Io, stdout: Io.File, deadline: Io.Timeout, max_bytes: usize) !?[]u8 {
        var buffer: Io.File.MultiReader.Buffer(1) = undefined;
        var reader: Io.File.MultiReader = undefined;
        reader.init(allocator, io, buffer.toStreams(), &.{stdout});
        defer reader.deinit();
        while (reader.fill(4096, deadline)) |_| {
            if (reader.reader(0).buffered().len > max_bytes) return null;
        } else |err| if (err != error.EndOfStream) return err;
        try reader.checkAnyError();
        if (reader.reader(0).buffered().len == 0) return null;
        return try reader.toOwnedSlice(0);
    }
};

fn defaultCommand() []const u8 {
    return if (builtin.os.tag == .windows) "merman-cli.exe" else "merman-cli";
}

fn isSvg(bytes: []const u8) bool {
    var content = std.mem.trimStart(u8, bytes, " \t\r\n");
    if (std.mem.startsWith(u8, content, "\xef\xbb\xbf")) {
        content = std.mem.trimStart(u8, content["\xef\xbb\xbf".len..], " \t\r\n");
    }
    if (!std.mem.startsWith(u8, content, "<svg") and
        !std.mem.startsWith(u8, content, "<?xml") and
        !std.mem.startsWith(u8, content, "<!DOCTYPE") and
        !std.mem.startsWith(u8, content, "<!--")) return false;
    const svg = std.mem.indexOf(u8, content, "<svg") orelse return false;
    return std.mem.indexOf(u8, content[svg..], "</svg>") != null;
}

fn svgResult(allocator: Allocator, svg: []const u8) !markdown.Rendered {
    const prefix = "data:image/svg+xml;base64,";
    const encoder = std.base64.standard.Encoder;
    const encoded_size = encoder.calcSize(svg.len);
    const url = try allocator.alloc(u8, prefix.len + encoded_size);
    @memcpy(url[0..prefix.len], prefix);
    const encoded = encoder.encode(url[prefix.len..], svg);
    return .{ .image = url[0 .. prefix.len + encoded.len] };
}

fn freeRendered(allocator: Allocator, rendered: markdown.Rendered) void {
    switch (rendered) {
        .text => |value| allocator.free(value),
        .image => |value| allocator.free(value),
    }
}

test "mermaidRenderer: SVG signature and data URL" {
    const svg = "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"4\" height=\"2\"></svg>";
    try std.testing.expect(isSvg(svg));
    try std.testing.expect(isSvg("\xef\xbb\xbf  <svg width=\"4\"></svg>"));
    try std.testing.expect(isSvg("<?xml version=\"1.0\"?><svg width=\"4\"></svg>"));
    try std.testing.expect(!isSvg("<html><svg></svg></html>"));
    try std.testing.expect(!isSvg("<svg width=\"4\">"));

    const rendered = try svgResult(std.testing.allocator, svg);
    defer freeRendered(std.testing.allocator, rendered);
    switch (rendered) {
        .image => |url| {
            try std.testing.expect(std.mem.startsWith(u8, url, "data:image/svg+xml;base64,"));
        },
        .text => return error.TestExpectedImage,
    }
}

test "mermaidRenderer: options invalidation" {
    var renderer = Renderer{ .allocator = std.testing.allocator };
    defer renderer.deinit();
    try std.testing.expect(!renderer.setOptions(.{}));
    try std.testing.expect(renderer.setOptions(.{ .images = true, .theme = .default }));
    try std.testing.expectEqual(Options{ .images = true, .theme = .default }, renderer.options);
    try std.testing.expect(!renderer.setOptions(.{ .images = true, .theme = .default }));
}

test "mermaidRenderer: merman integration" {
    if (std.c.getenv("MINECODE_MERMAN_TEST") == null) return error.SkipZigTest;
    var renderer = Renderer{ .allocator = std.testing.allocator };
    defer renderer.deinit();
    renderer.io = std.testing.io;
    _ = renderer.setOptions(.{ .images = true, .theme = .dark });
    renderer.resolveCommand(std.testing.io);

    const source = try std.testing.allocator.dupe(u8, "flowchart LR\n A-->B");
    defer std.testing.allocator.free(source);
    var job = Renderer.Job{
        .source = source,
        .command = renderer.command orelse defaultCommand(),
        .options = renderer.options,
        .allocator = renderer.allocator,
        .io = std.testing.io,
        .delivery = null,
    };
    const rendered = (Renderer.run(&job) catch return error.SkipZigTest) orelse return error.SkipZigTest;
    defer freeRendered(renderer.allocator, rendered);
    switch (rendered) {
        .image => |url| try std.testing.expect(std.mem.startsWith(u8, url, "data:image/svg+xml;base64,")),
        .text => |text| try std.testing.expect(text.len > 0),
    }

    renderer.options.images = false;
    var text_job = Renderer.Job{
        .source = source,
        .command = renderer.command orelse defaultCommand(),
        .options = renderer.options,
        .allocator = renderer.allocator,
        .io = std.testing.io,
        .delivery = null,
    };
    const text = (Renderer.run(&text_job) catch return error.SkipZigTest) orelse return error.SkipZigTest;
    defer freeRendered(renderer.allocator, text);
    switch (text) {
        .text => |value| try std.testing.expect(value.len > 0),
        .image => return error.TestUnexpectedImage,
    }
}
