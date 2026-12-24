// Terminal external-open boundary for `src/vs/platform/opener/common/opener.ts`.
// There is no browser navigation window. External web links go to the system
// browser using an argv call; file and command links are handled by registered
// workbench openers.
const std = @import("std");
const builtin = @import("builtin");
const components = @import("../../../base/common/stdUri.zig").Components;
const dispatch = @import("../../../base/common/windowDispatch.zig");
const ITextEditorSelection = @import("../../editor/common/editor.zig").ITextEditorSelection;

pub const opener_service_id = @import("../../instantiation/common/instantiation.zig").ServiceIdentifier(IOpenerService, "openerService");

pub const OpenOptions = struct {
    open_to_side: bool = false,
    editor_options: struct { preserve_focus: bool = false } = .{},
    allow_commands: bool = false,
};

/// URI and editor options subset of the upstream IOpenerService. The host
/// owns URI resolution, dispatch and the external-browser boundary. Selection
/// coordinates are those of the target URI (one-based UTF-16).
pub const IOpenerService = struct {
    context: *anyopaque,
    open_resource: ?*const fn (*anyopaque, components, ?ITextEditorSelection) void = null,
    open_url: ?*const fn (*anyopaque, []const u8, OpenOptions) anyerror!void = null,

    pub fn openUrl(self: IOpenerService, url: []const u8, options: OpenOptions) !void {
        const handle = self.open_url orelse return error.OpenerUnavailable;
        try handle(self.context, url, options);
    }

    pub fn open(self: IOpenerService, resource: components, selection: ?ITextEditorSelection) void {
        if (self.open_resource) |handle| handle(self.context, resource, selection);
    }
};
/// Port of upstream extractSelection: line and optional column/range
/// fragments (#L73,84-L83,52) are consumed before opening a text resource.
pub fn extractSelection(resource: components) struct { resource: components, selection: ?ITextEditorSelection } {
    var fragment = resource.fragment;
    if (fragment.len > 0 and fragment[0] == 'L') fragment = fragment[1..];
    const line = consumeNumber(&fragment) orelse return .{ .resource = resource, .selection = null };
    var selection = ITextEditorSelection.point(line, consumeColumn(&fragment));
    if (fragment.len > 0 and fragment[0] == '-') {
        fragment = fragment[1..];
        if (fragment.len > 0 and fragment[0] == 'L') fragment = fragment[1..];
        if (consumeNumber(&fragment)) |end| {
            selection.end_line_number = end;
            selection.end_column = consumeColumn(&fragment);
        }
    }
    var target = resource;
    target.fragment = "";
    return .{ .resource = target, .selection = selection };
}

fn consumeNumber(fragment: *[]const u8) ?usize {
    var length: usize = 0;
    while (length < fragment.*.len and std.ascii.isDigit(fragment.*[length])) : (length += 1) {}
    if (length == 0) return null;
    const number = std.fmt.parseInt(usize, fragment.*[0..length], 10) catch return null;
    fragment.* = fragment.*[length..];
    return number;
}

fn consumeColumn(fragment: *[]const u8) usize {
    if (fragment.*.len == 0 or fragment.*[0] != ',') return 1;
    var rest = fragment.*[1..];
    const number = consumeNumber(&rest) orelse return 1;
    fragment.* = rest;
    return number;
}

/// Supported desktop URI handlers. Never treat a Markdown href as a command
/// line or pass a relative path to the operating system.
pub fn isExternalLink(url: []const u8) bool {
    const uri = std.Uri.parse(url) catch return false;
    for ([_][]const u8{ "https", "http", "mailto", "vscode", "vscode-insiders" }) |scheme| {
        if (std.ascii.eqlIgnoreCase(uri.scheme, scheme)) return true;
    }
    return false;
}

extern "shell32" fn ShellExecuteW(?*anyopaque, ?[*:0]const u16, [*:0]const u16, ?[*:0]const u16, ?[*:0]const u16, i32) callconv(.winapi) isize;

pub fn openExternal(allocator: std.mem.Allocator, io: std.Io, url: []const u8) !bool {
    if (!isExternalLink(url)) return false;
    if (builtin.os.tag == .windows) {
        const wide = try std.unicode.wtf8ToWtf16LeAllocZ(allocator, url);
        defer allocator.free(wide);
        return ShellExecuteW(null, null, wide.ptr, null, null, 1) > 32;
    }
    const name = switch (builtin.os.tag) {
        .macos => "open",
        .linux => "xdg-open",
        else => return false,
    };
    const found = try @import("../../terminal/node/terminalProfiles.zig").findTerminalExecutable(allocator, io, name);
    defer if (found) |path| allocator.free(path);
    const opener = found orelse if (builtin.os.tag == .macos) "/usr/bin/open" else return false;
    const result = try std.process.run(allocator, io, .{ .argv = &.{ opener, url }, .stdout_limit = .limited(4096), .stderr_limit = .limited(4096), .timeout = .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } } });
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    return result.term.success();
}

/// Opens a local path with the operating system's default application.
/// This is the `window.openExternal(Uri.file(...))` boundary: unlike
/// `openExternal`, a local path is not a markdown-safe external link, so it
/// deliberately has its own narrow entry point.
pub fn openExternalPath(allocator: std.mem.Allocator, io: std.Io, path: []const u8) !bool {
    if (builtin.os.tag == .windows) {
        const wide = try std.unicode.wtf8ToWtf16LeAllocZ(allocator, path);
        defer allocator.free(wide);
        return ShellExecuteW(null, null, wide.ptr, null, null, 1) > 32;
    }
    const name = switch (builtin.os.tag) {
        .macos => "open",
        .linux => "xdg-open",
        else => return false,
    };
    const found = try @import("../../terminal/node/terminalProfiles.zig").findTerminalExecutable(allocator, io, name);
    defer if (found) |executable| allocator.free(executable);
    const opener = found orelse if (builtin.os.tag == .macos) "/usr/bin/open" else return false;
    const result = try std.process.run(allocator, io, .{ .argv = &.{ opener, path }, .stdout_limit = .limited(4096), .stderr_limit = .limited(4096), .timeout = .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } } });
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    return result.term.success();
}

/// Native counterpart of OpenerService's asynchronous external opener. The
/// request owns the URL and only the subprocess work runs on the worker.
pub const ExternalOpener = struct {
    allocator: std.mem.Allocator,
    window: *dispatch.Queue,
    io: std.Io,
    jobs: std.Io.Group = .init,

    pub fn open(self: *ExternalOpener, url: []const u8) !bool {
        return dispatch.workerCall(self.window.io, openExternal, .{ self.allocator, self.io, url });
    }

    pub fn requestOpen(self: *ExternalOpener, url: []const u8) !void {
        const owned = try self.allocator.dupe(u8, url);
        errdefer self.allocator.free(owned);
        try self.jobs.concurrent(self.window.io, run, .{ self, owned });
    }

    fn run(self: *ExternalOpener, url: []u8) void {
        defer self.allocator.free(url);
        _ = self.open(url) catch false;
    }

    pub fn cancel(self: *ExternalOpener) void {
        self.jobs.cancel(self.window.io);
    }
};
