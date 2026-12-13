// Port of vscode/extensions/git/src/ipc/ipcServer.ts. Per-operation sockets
// and a random capability replace Node's shared HTTP server. Only the window
// thread touches Quick Input and editors. The worker owns all stream I/O.
const std = @import("std");
const dispatch = @import("../../../../vs/base/common/windowDispatch.zig");
const ipc = @import("../../../../vs/base/parts/ipc/node/ipc.net.zig");
const client = @import("ipcClient.zig");
const editor = @import("../../../../vs/workbench/services/editor/common/editorService.zig");
const QuickInputService = @import("../../../../vs/platform/quickinput/browser/quickInputService.zig").QuickInputService;
const Subscription = @import("../../../../vs/base/common/event.zig").SignalSubscription;

pub const Host = struct {
    environ: std.process.Environ,
    map: *const std.process.Environ.Map,
    editors: editor.IEditorService,
    input: *QuickInputService,
};

pub const Server = struct {
    host: Host,
    io: std.Io,
    env: std.process.Environ.Map,
    listener: ipc.Server,
    askpass: bool,
    git_dir: ?[]const u8,
    token: [64]u8,
    canceled: std.atomic.Value(bool) = .init(false),
    mutex: std.Io.Mutex = .init,
    active: ?ipc.Connection = null,
    ready: std.Io.Event = .unset,
    task: dispatch.Task,
    future: std.Io.Future(void) = undefined,
    kind: client.Kind = .askpass,
    request: [client.max_size]u8 = undefined,
    text: []const u8 = "",
    response: [client.max_size]u8 = undefined,
    len: usize = 0,
    close_listener: ?Subscription = null,

    const a = std.heap.page_allocator;

    pub fn start(host: Host, window: *dispatch.Queue, askpass: bool, git_dir: ?[]const u8) !*Server {
        const io = window.workerIo();
        const self = try a.create(Server);
        errdefer a.destroy(self);
        var random: [32]u8 = undefined;
        try io.randomSecure(&random);
        var env = try host.map.clone(a);
        errdefer env.deinit();
        var listener = try ipc.Server.listen(a, io, host.environ);
        errdefer listener.deinit(io);
        const token = std.fmt.bytesToHex(random, .lower);
        try env.put("MINECODE_GIT_IPC", listener.path);
        try env.put("MINECODE_GIT_TOKEN", &token);
        const exe = try std.process.executablePathAlloc(io, a);
        defer a.free(exe);
        if (@import("builtin").os.tag == .windows) std.mem.replaceScalar(u8, exe, '\\', '/');
        // Git parses these variables as shell commands, including on Windows.
        const escaped = try std.mem.replaceOwned(u8, a, exe, "'", "'\\''");
        defer a.free(escaped);
        if (askpass) {
            const command = try std.fmt.allocPrint(a, "'{s}' --minecode-git-askpass", .{escaped});
            defer a.free(command);
            try env.put("GIT_ASKPASS", command);
        }
        if (git_dir != null) {
            const command = try std.fmt.allocPrint(a, "'{s}' --minecode-git-editor", .{escaped});
            defer a.free(command);
            try env.put("GIT_EDITOR", command);
        }
        self.* = .{
            .host = host,
            .io = io,
            .listener = listener,
            .env = env,
            .askpass = askpass,
            .git_dir = git_dir,
            .token = token,
            .task = .{ .queue = window, .context = self, .run = present, .progress = true },
        };
        self.future = try window.io.concurrent(run, .{self});
        return self;
    }

    pub fn cancel(self: *Server) void {
        if (self.canceled.swap(true, .acq_rel)) return;
        self.task.detach();
        self.host.input.hideSession(self);
        self.detachEditor();
        self.ready.set(self.io);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.active) |connection| connection.shutdown(self.io);
    }

    pub fn destroy(self: *Server) void {
        self.cancel();
        self.future.await(self.task.queue.?.io);
        self.listener.deinit(self.io);
        self.env.deinit();
        std.crypto.secureZero(u8, &self.response);
        a.destroy(self);
    }

    fn run(self: *Server) void {
        dispatch.workerCall(self.task.queue.?.io, serve, .{self}) catch {};
    }

    fn serve(self: *Server) !void {
        while (!self.canceled.load(.acquire)) {
            const connection = self.listener.acceptCancelable(self.io, std.math.maxInt(u32), &self.canceled) catch |err| switch (err) {
                error.Timeout => continue,
                else => return err,
            };
            self.mutex.lockUncancelable(self.io);
            self.active = connection;
            self.mutex.unlock(self.io);
            if (!self.canceled.load(.acquire)) self.handle(connection) catch {};
            self.mutex.lockUncancelable(self.io);
            self.active = null;
            self.mutex.unlock(self.io);
            connection.close(self.io);
            if (@import("builtin").os.tag == .windows and !self.canceled.load(.acquire))
                self.listener.listener = try @TypeOf(self.listener.listener).listen(self.listener.path, a);
        }
    }

    fn handle(self: *Server, connection: ipc.Connection) !void {
        var header: [65]u8 = undefined;
        try client.read(connection, self.io, &header);
        if (!std.crypto.timing_safe.eql([64]u8, self.token, header[0..64].*)) return;
        self.kind = std.enums.fromInt(client.Kind, header[64]) orelse return;
        self.text = try client.receive(connection, self.io, &self.request);
        if (self.text.len == 0 or std.mem.indexOfAny(u8, self.text, "\x00\r\n\x1b") != null) return;
        switch (self.kind) {
            .askpass => if (!self.askpass) return,
            .editor => {
                const dir = self.git_dir orelse return;
                if (!std.mem.eql(u8, std.fs.path.basename(self.text), "COMMIT_EDITMSG")) return;
                const resolved = try std.Io.Dir.cwd().realPathFileAlloc(self.io, dir, a);
                defer a.free(resolved);
                if (!std.mem.eql(u8, std.fs.path.dirname(self.text) orelse return, resolved)) return;
            },
        }
        self.ready.reset();
        if (self.canceled.load(.acquire)) return;
        self.len = 0;
        self.task.post();
        self.ready.waitUncancelable(self.io);
        defer std.crypto.secureZero(u8, &self.response);
        if (!self.canceled.load(.acquire)) try client.send(connection, self.io, self.response[0..self.len]);
    }

    fn present(context: *anyopaque, _: i64, _: bool) bool {
        const self: *Server = @ptrCast(@alignCast(context));
        switch (self.kind) {
            .askpass => self.host.input.showSession(.{
                .title = "Git",
                .placeholder = self.text,
                .free_input = true,
                .ignore_focus_out = true,
                .password = !std.ascii.startsWithIgnoreCase(self.text, "Username"),
            }, .{ .context = self, .on_accept = accept, .on_hide = hide }) catch self.ready.set(self.io),
            .editor => self.openEditor() catch {
                self.detachEditor();
                self.ready.set(self.io);
            },
        }
        return true;
    }

    fn accept(context: *anyopaque, value: []const u8, _: []const []const u8) void {
        const self: *Server = @ptrCast(@alignCast(context));
        if (value.len <= self.response.len and std.mem.indexOfAny(u8, value, "\r\n") == null) {
            @memcpy(self.response[0..value.len], value);
            self.len = value.len;
        }
        self.host.input.hideSession(self);
    }

    fn hide(context: *anyopaque) void {
        const self: *Server = @ptrCast(@alignCast(context));
        self.ready.set(self.io);
    }

    fn openEditor(self: *Server) !void {
        self.close_listener = try self.host.editors.on_did_close_editor.listenDisposable(self, onClose);
        try self.host.editors.openEditor(self.text, .{ .pinned = true });
    }

    fn detachEditor(self: *Server) void {
        if (self.close_listener) |listener| listener.dispose();
        self.close_listener = null;
    }

    fn onClose(event: editor.IEditorCloseEvent, self: *Server) !void {
        if (!std.mem.eql(u8, event.editor.resource orelse return, self.text)) return;
        self.detachEditor();
        self.response[0] = 1;
        self.len = 1;
        self.ready.set(self.io);
    }
};
