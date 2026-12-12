// Terminal-only stdin pager. Git supplies the text, including all patch
// metadata. The controlling terminal is exclusively for UI input.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const patch = @import("pagerDiff.zig");
const ModelReference = @import("../vs/editor/common/services/resolverService.zig").ModelReference;
const EditorInput = @import("../vs/workbench/common/editor/editorInput.zig").EditorInput;
const windows = std.os.windows;
const is_windows = @import("builtin").os.tag == .windows;
const TextResourceEditorInput = @import("../vs/workbench/common/editor/textResourceEditorInput.zig").TextResourceEditorInput;
const ITextModelService = @import("../vs/editor/common/services/resolverService.zig").ITextModelService;
const IEditorService = @import("../vs/workbench/services/editor/common/editorService.zig").IEditorService;
const EditorInvocation = @import("../vs/workbench/electron-browser/window.zig").EditorInvocation;
const dispatch = @import("../vs/base/common/windowDispatch.zig");
const strings = @import("../vs/base/common/strings.zig");
const tokenizer = @import("../vs/workbench/services/textMate/browser/textMateTokenizationFeature.zig");

extern "kernel32" fn CreateFileW([*:0]const u16, u32, u32, ?*anyopaque, u32, u32, ?windows.HANDLE) callconv(.winapi) windows.HANDLE;

extern "c" fn ttyname_r(fd: c_int, buf: [*]u8, len: usize) c_int;
extern "c" fn tcgetpgrp(fd: c_int) c_int;

fn openKeyboard(io: Io) !Io.File {
    if (!is_windows) {
        const tty = try Io.Dir.openFileAbsolute(io, "/dev/tty", .{ .mode = .read_write });
        if (@import("builtin").os.tag != .macos) return tty;
        // Darwin poll(2) returns POLLNVAL on the /dev/tty alias. Reopen
        // the actual terminal after verifying it is the controlling one.
        defer tty.close(io);
        const output = Io.File.stdout().handle;
        var path: [std.Io.Dir.max_path_bytes]u8 = undefined;
        if (ttyname_r(output, &path, path.len) != 0 or tcgetpgrp(output) != tcgetpgrp(tty.handle)) return error.NoConsole;
        return Io.Dir.openFileAbsolute(io, std.mem.sliceTo(&path, 0), .{ .mode = .read_write });
    }
    const handle = CreateFileW(std.unicode.utf8ToUtf16LeStringLiteral("CONIN$"), 0xc0000000, 3, null, 3, 0, null);
    if (handle == windows.INVALID_HANDLE_VALUE) return error.NoConsole;
    return .{ .handle = handle, .flags = .{ .nonblocking = false } };
}

fn read(io: Io, stream: Io.File, buffer: []u8) !usize {
    return stream.readStreaming(io, &.{buffer}) catch |err| switch (err) {
        error.EndOfStream => 0,
        else => return err,
    };
}

pub const Input = struct {
    keyboard: Io.File,
    buffer: []u8,
    first: usize,

    pub fn open(a: Allocator, io: Io) !?Input {
        if (try Io.File.stdin().isTty(io)) return null;
        const buffer = try a.alloc(u8, 64 * 1024);
        var owned = true;
        defer if (owned) a.free(buffer);
        var count = try read(io, .stdin(), buffer);
        if (count == 0) return null;
        if (try Io.File.stdout().isTty(io)) {
            if (openKeyboard(io)) |keyboard| {
                owned = false;
                return .{ .keyboard = keyboard, .buffer = buffer, .first = count };
            } else |_| {}
        }
        while (count > 0) : (count = try read(io, .stdin(), buffer))
            try Io.File.stdout().writeStreamingAll(io, buffer[0..count]);
        return null;
    }

    pub fn deinit(self: *Input, a: Allocator, io: Io) void {
        self.keyboard.close(io);
        a.free(self.buffer);
    }
};

const Text = struct {
    decoder: strings.AnsiDecoder = .{},
    output: std.ArrayList(u8) = .empty,
    cr: bool = false,

    fn decode(self: *Text, a: Allocator, bytes: []const u8) ![]const u8 {
        self.output.clearRetainingCapacity();
        try self.decoder.append(a, &self.output, bytes);
        if (bytes.len == 0) try self.decoder.finish(a, &self.output);
        // Normalize line endings across reads, and keep terminal control
        // bytes out of the model. UTF-8 continuation bytes are left intact.
        var n: usize = 0;
        for (self.output.items) |c| {
            const skip = self.cr and c == '\n';
            self.cr = c == '\r';
            if (skip or (c < 32 and c != '\t' and c != '\n' and c != '\r') or c == 127) continue;
            self.output.items[n] = if (self.cr) '\n' else c;
            n += 1;
        }
        return self.output.items[0..n];
    }
};

// A TextMate region delegates patch lines to VS Code's bundled Diff grammar.
// The outer scope stays plain for log headers, commit messages and --stat.
const grammar =
    \\{"scopeName":"text.minecode-pager","patterns":[
    \\  {"begin":"^(?=diff --(?:git|cc|combined) |--- |@@+ -)",
    \\   "end":"^(?!(?:[ +@-]|diff --|index |(?:old|new|deleted) |(?:dis)?similarity index |(?:rename|copy) (?:from|to) |Binary files |GIT binary patch|\\\\ ))",
    \\   "patterns":[{"include":"source.diff"}]}
    \\]}
;

/// Owns the provider's reference until after the last read completes.
/// The workbench owns the editor, cursor, keybindings and view as usual.
pub const Page = struct {
    allocator: Allocator,
    io: Io,
    buffer: []u8,
    text: Text,
    input: *TextResourceEditorInput,
    invocation: EditorInvocation,
    stream: Io.File = undefined,
    task: dispatch.Task = .{},
    pending: ?Io.Future(anyerror!usize) = null,
    failure: *?anyerror = undefined,
    models: ITextModelService,
    editors: IEditorService,
    comparison: ?Io.Future(anyerror!patch.Patch) = null,
    patch_text: ?strings.String = null,
    scratch: std.heap.ArenaAllocator,
    refs: std.ArrayList(ModelReference) = .empty,
    target: ?[]const u8 = null,
    keep_stream: bool = false,
    activation: ?@import("../vs/base/common/event.zig").SignalSubscription = null,
    close_task: dispatch.Task = .{},

    pub fn open(a: Allocator, io: Io, source: *Input, models: ITextModelService, editors: IEditorService) !Page {
        var text: Text = .{};
        errdefer text.output.deinit(a);
        const first = try text.decode(a, source.buffer[0..source.first]);
        tokenizer.registerGrammar(io, "minecode-pager", "text.minecode-pager", grammar);
        tokenizer.ensureTokenizer(io, "minecode-pager");
        const resource = try std.Uri.parse("minecode-pager:/stdin");
        const reference = try models.createModelFromText(resource, "stdin", first, null, true);
        const input = try TextResourceEditorInput.initFromReference(a, reference, "Standard input");
        errdefer input.destroy();
        var invocation = try EditorInvocation.init(a, &.{input.key});
        errdefer invocation.deinit(a);
        try editors.openTextResource(input, .active);
        // Mounting the editor attaches the language catalog and infers a
        // language from its name. Apply the stream grammar after that step.
        try input.document.setLanguage("minecode-pager");
        return .{
            .allocator = a,
            .io = io,
            .buffer = source.buffer,
            .text = text,
            .input = input,
            .invocation = invocation,
            .editors = editors,
            .models = models,
            .scratch = .init(a),
        };
    }

    pub fn deinit(self: *Page) void {
        for (self.refs.items) |*ref| ref.dispose();
        self.refs.deinit(self.allocator);
        self.scratch.deinit();
        if (self.patch_text) |value| value.deinit();
        if (self.target) |value| self.allocator.free(value);
        self.invocation.deinit(self.allocator);
        self.input.destroy();
        self.text.output.deinit(self.allocator);
    }

    // Only one pending read. The dispatcher consumes the buffer before the
    // producer can reuse it, even when Git outpaces the renderer.
    pub fn start(self: *Page, stream: Io.File, queue: *dispatch.Queue, failure: *?anyerror) !void {
        self.stream = stream;
        self.task = .{ .queue = queue, .context = self, .run = complete };
        self.close_task = .{ .queue = queue, .context = self, .run = closeStream };
        self.failure = failure;
        self.pending = try Io.concurrent(self.io, readNext, .{self});
    }

    fn readNext(self: *Page) anyerror!usize {
        defer self.task.post();
        return read(self.io, self.stream, self.buffer);
    }

    fn complete(context: *anyopaque, _: i64, _: bool) bool {
        const self: *Page = @ptrCast(@alignCast(context));
        self.consume() catch |err| {
            self.failure.* = err;
        };
        return true;
    }

    fn consume(self: *Page) !void {
        if (self.comparison) |*future| {
            const result = future.await(self.io);
            self.comparison = null;
            defer {
                self.patch_text.?.deinit();
                self.patch_text = null;
                _ = self.scratch.reset(.free_all);
            }
            const parsed = result catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => return, // The original output remains available as text.
            };
            if (parsed.files.len > 0 and self.editors.activeEditor() == self.input.interface())
                try self.openComparison(parsed);
            return;
        }
        const result = self.pending.?.await(self.io);
        self.pending = null;
        const count = try result;
        try self.input.document.appendGeneratedContents(try self.text.decode(self.allocator, self.buffer[0..count]));
        if (count != 0) {
            self.pending = try Io.concurrent(self.io, readNext, .{self});
            return;
        }
        const model = self.input.document.model;
        const first = try model.getLineContent(1);
        defer first.deinit();
        if (!patch.isCandidate(first.items)) return;
        self.patch_text = try model.getValue(.LF, false);
        self.comparison = try Io.concurrent(self.io, prepareComparison, .{self});
    }

    fn prepareComparison(self: *Page) anyerror!patch.Patch {
        defer self.task.post();
        return patch.parse(self.scratch.allocator(), self.io, self.patch_text.?.items);
    }

    fn snapshot(self: *Page, path: []const u8, text: []const u8) !std.Uri {
        const a = self.scratch.allocator();
        const uri: std.Uri = .{
            .scheme = "minecode-pager",
            .path = .{ .raw = try std.mem.concat(a, u8, &.{ "/", path }) },
            .query = .{ .raw = try std.fmt.allocPrint(a, "{d}", .{self.refs.items.len}) },
        };
        const ref = try self.models.createModelFromText(uri, path, text, null, true);
        self.refs.appendAssumeCapacity(ref);
        return ref.object.textEditorModel.uri();
    }

    // Keep the streamed text visible until the regular diff pane is mounted.
    // The single-diff service computes its comparison asynchronously.
    fn openComparison(self: *Page, parsed: patch.Patch) !void {
        const files = parsed.files;
        self.keep_stream = parsed.commit_label != null;
        const resources = try self.scratch.allocator().alloc(@import("../vs/workbench/common/editor.zig").IMultiDiffEditorResource, files.len);
        try self.refs.ensureUnusedCapacity(self.allocator, files.len * 2);
        for (files, resources) |file, *resource| {
            resource.* = .{
                .original = try self.snapshot(file.original_path, file.original),
                .modified = try self.snapshot(file.modified_path, file.modified),
            };
        }
        const multi_source = "multi-diff-editor:git-pager";
        self.target = if (files.len == 1)
            try @import("../vs/base/common/stdUri.zig").resourceKey(self.allocator, resources[0].modified.?)
        else
            try self.allocator.dupe(u8, multi_source);
        self.activation = try self.editors.on_did_active_editor_change.listenDisposable(self, onActive);
        if (files.len == 1) {
            try self.editors.openDiff(.{ .resource = resources[0].original.? }, .{ .resource = resources[0].modified.? });
        } else {
            try self.editors.openMultiDiffResources(.{
                .multiDiffSource = try std.Uri.parse(multi_source),
                .label = parsed.commit_label orelse "Git Diff",
                .resources = resources,
                .isTransient = true,
            });
        }
    }

    fn onActive(active: ?*EditorInput, self: *Page) !void {
        const editor = active orelse return;
        const diff = @import("../vs/workbench/common/editor/diffEditorInput.zig").is(editor);
        const key = (if (diff) |pair| pair.modified else editor).resource orelse return;
        if (!std.mem.eql(u8, key, self.target.?)) return;
        self.invocation.resources[0].path = self.target.?;
        self.close_task.post();
    }

    fn closeStream(context: *anyopaque, _: i64, _: bool) bool {
        const self: *Page = @ptrCast(@alignCast(context));
        self.activation.?.dispose();
        self.activation = null;
        // git show keeps the message and rename metadata in the previous
        // editor. Closing the comparison still returns control to Git.
        if (self.keep_stream) return false;
        const entries = self.editors.getEditors(self.allocator) catch return false;
        defer self.allocator.free(entries);
        for (entries) |item| {
            if (item.editor == self.input.interface())
                self.editors.requestCloseEditor(item.group_id, item.editor, true) catch return false;
        }
        return true;
    }

    pub fn stop(self: *Page) void {
        self.task.detach();
        self.close_task.detach();
        if (self.activation) |sub| sub.dispose();
        if (self.comparison) |*future| _ = future.cancel(self.io) catch {};
        if (self.pending) |*future| _ = future.cancel(self.io) catch {};
    }
};

test "app: pager joins split UTF-8, CRLF and escape sequences" {
    const a = std.testing.allocator;
    var text: Text = .{};
    defer text.output.deinit(a);
    try std.testing.expectEqualStrings("a\n", try text.decode(a, "a\r"));
    try std.testing.expectEqualStrings("", try text.decode(a, "\n\x1b[38;5;"));
    try std.testing.expectEqualStrings("+", try text.decode(a, "8m+\xe6\x9d"));
    try std.testing.expectEqualStrings("東\t!", try text.decode(a, "\xb1\t\x00!\xf0"));
    try std.testing.expectEqualStrings("�", try text.decode(a, ""));
}

test "app: pager keeps surrounding text plain and tokenizes streamed patch lines" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    const syntax_theme = @import("../vs/workbench/services/themes/browser/syntaxTheme.zig");
    // The Diff extension ships in the install tree. Use its pinned source
    // directly so this test also runs before the first install.
    const path = "vscode/extensions/diff/syntaxes/diff.tmLanguage.json";
    std.Io.Dir.cwd().access(io, path, .{}) catch |err| switch (err) {
        error.FileNotFound => return error.SkipZigTest,
        else => return err,
    };
    tokenizer.setGrammarCatalog(&.{.{ .root = "", .language = "diff", .scope = "source.diff", .path = path, .location = path, .inject_to = &.{} }});
    defer tokenizer.setGrammarCatalog(&.{});
    var syntax: syntax_theme.SyntaxTheme = undefined;
    try syntax.init(a, io);
    defer syntax_theme.deinit(&syntax);
    tokenizer.registerGrammar(io, "minecode-pager", "text.minecode-pager", grammar);
    tokenizer.ensureTokenizer(io, "minecode-pager");
    const editor = try @import("../vs/editor/editor.all.zig").createFromText(a, io, "commit 123\n+plain\ndiff --git a/x b/x\n--- a/x\n+++ b/x\n@@ -1 +1 @@\n-old", "stdin", 80, 12);
    defer {
        editor.deinit();
        a.destroy(editor);
    }
    try editor.setLanguage("minecode-pager");
    try editor.document.appendGeneratedContents("\n+new\ncommit 456\n-plain");
    editor.model.forceTokenization(10);
    var colors: [10]u9 = undefined;
    for (&colors, 1..) |*color, line| {
        var tokens = try editor.model.tokenization().getLineTokens(line);
        defer tokens.deinit();
        color.* = tokens.getForeground(0);
    }
    try std.testing.expectEqual(colors[0], colors[1]);
    try std.testing.expectEqual(colors[0], colors[9]);
    try std.testing.expect(colors[6] != colors[7]);
    try std.testing.expect(colors[6] != colors[0] and colors[7] != colors[0]);
}
