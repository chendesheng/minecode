// Files-contribution ownership of Minecode's streamed pager session (product
// behavior with no upstream VS Code equivalent). Generic piped stdin lives in
// platform/environment/node/stdin.zig and patch interpretation in the built-in
// Git extension; this owner binds the session to text model, editor and
// window-queue services. The controlling terminal is exclusively for UI input.
// Only the virtual commit preamble uses the bundled Git Show display grammar.
const std = @import("std");
const stdin = @import("../../../../platform/environment/node/stdin.zig");
const file_types = @import("../../../../platform/files/common/files.zig");
const IDisposable = @import("../../../../base/common/lifecycle.zig").IDisposable;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const patch = @import("../../../../../extensions/git/src/patch.zig");
const ModelReference = @import("../../../../editor/common/services/resolverService.zig").ModelReference;
const EditorInput = @import("../../../common/editor/editorInput.zig").EditorInput;
const TextResourceEditorInput = @import("../../../common/editor/textResourceEditorInput.zig").TextResourceEditorInput;
const ITextModelService = @import("../../../../editor/common/services/resolverService.zig").ITextModelService;
const IEditorService = @import("../../../services/editor/common/editorService.zig").IEditorService;
const EditorInvocation = @import("../../../electron-browser/window.zig").EditorInvocation;
const dispatch = @import("../../../../base/common/windowDispatch.zig");
const strings = @import("../../../../base/common/strings.zig");
const tokenizer = @import("../../../services/textMate/browser/textMateTokenizationFeature.zig");

/// Pager snapshots live under the virtual `minecode-pager` scheme, backed by
/// text models rather than disk files. Registering a read-only provider makes
/// upstream consumers that require a file service provider—such as breadcrumbs'
/// `_canShowBreadcrumbsFor`—accept snapshot resources. Snapshot content is
/// created through the model resolver, so filesystem operations are unavailable
/// and watches never emit changes.
pub const ResourceProvider = struct {
    pub fn interface(self: *ResourceProvider) file_types.IFileSystemProvider {
        return .{
            .context = self,
            .capabilities = capabilities,
            .stat = stat,
            .mkdir = mkdir,
            .readdir = readdir,
            .delete = delete,
            .rename = rename,
            .read_file = readFile,
            .write_file = writeFile,
            .open = open,
            .close = close,
            .read = read,
            .write = write,
            .watch = watch,
            .add_change_listener = addChangeListener,
            .remove_change_listener = removeChangeListener,
        };
    }

    fn capabilities(_: *anyopaque) u32 {
        return file_types.FileSystemProviderCapabilities.Readonly | file_types.FileSystemProviderCapabilities.PathCaseSensitive;
    }
    fn stat(_: *anyopaque, _: []const u8) file_types.FileSystemProviderError!file_types.IStat {
        return error.Unavailable;
    }
    fn mkdir(_: *anyopaque, _: []const u8) file_types.FileSystemProviderError!void {
        return error.Unavailable;
    }
    fn readdir(_: *anyopaque, _: []const u8) file_types.FileSystemProviderError![]file_types.DirectoryEntry {
        return error.Unavailable;
    }
    fn delete(_: *anyopaque, _: []const u8, _: file_types.IFileDeleteOptions) file_types.FileSystemProviderError!void {
        return error.Unavailable;
    }
    fn rename(_: *anyopaque, _: []const u8, _: []const u8, _: file_types.IFileOverwriteOptions) file_types.FileSystemProviderError!void {
        return error.Unavailable;
    }
    fn readFile(_: *anyopaque, _: []const u8) file_types.FileSystemProviderError![]u8 {
        return error.Unavailable;
    }
    fn writeFile(_: *anyopaque, _: []const u8, _: []const u8, _: file_types.IFileWriteOptions) file_types.FileSystemProviderError!void {
        return error.Unavailable;
    }
    fn open(_: *anyopaque, _: []const u8, _: file_types.IFileOpenOptions) file_types.FileSystemProviderError!u32 {
        return error.Unavailable;
    }
    fn close(_: *anyopaque, _: u32) file_types.FileSystemProviderError!void {
        return error.Unavailable;
    }
    fn read(_: *anyopaque, _: u32, _: usize, _: []u8, _: usize, _: usize) file_types.FileSystemProviderError!usize {
        return error.Unavailable;
    }
    fn write(_: *anyopaque, _: u32, _: usize, _: []const u8, _: usize, _: usize) file_types.FileSystemProviderError!usize {
        return error.Unavailable;
    }
    fn watch(_: *anyopaque, _: []const u8, _: file_types.IWatchOptions) file_types.FileSystemProviderError!IDisposable {
        return IDisposable.fromFunction(noop);
    }
    fn noop() void {}
    fn addChangeListener(_: *anyopaque, _: file_types.IFileChangeListener) void {}
    fn removeChangeListener(_: *anyopaque, _: file_types.IFileChangeListener) void {}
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

const patch_probe_bytes = 512;

fn isPatchCandidatePrefix(allocator: Allocator, raw: []const u8) bool {
    const sample = raw[0..@min(raw.len, patch_probe_bytes)];
    var probe: Text = .{};
    defer probe.output.deinit(allocator);
    const clean = probe.decode(allocator, sample) catch return false;
    const first_line = std.mem.sliceTo(clean, '\n');
    return patch.isCandidate(first_line);
}

// Patch parsing needs the unmodified hunk contents (control bytes and escape
// sequences are data in files such as ANSI snapshots), while the streamed text
// model strips them for terminal display. Keep line-ending normalization in
// sync with Text so patches from CRLF files still match Git's blobs.
const RawText = struct {
    output: std.ArrayList(u8) = .empty,
    cr: bool = false,

    fn append(self: *RawText, a: Allocator, bytes: []const u8) !void {
        for (bytes) |c| {
            const skip = self.cr and c == '\n';
            self.cr = c == '\r';
            if (skip) continue;
            try self.output.append(a, if (self.cr) '\n' else c);
        }
    }

    fn appendNormalized(self: *RawText, a: Allocator, bytes: []const u8, cr_after: bool) !void {
        try self.output.appendSlice(a, bytes);
        self.cr = cr_after;
    }
};

const RawCapture = struct {
    raw: RawText = .{},
    state: enum { undecided, tracking, dropped } = .undecided,

    fn append(self: *RawCapture, a: Allocator, bytes: []const u8) !void {
        if (self.state == .dropped) return;
        try self.raw.append(a, bytes);
        try self.decide(a);
    }

    fn appendNormalized(self: *RawCapture, a: Allocator, bytes: []const u8, cr_after: bool) !void {
        if (self.state == .dropped) return;
        try self.raw.appendNormalized(a, bytes, cr_after);
        try self.decide(a);
    }

    fn decide(self: *RawCapture, a: Allocator) !void {
        if (self.state != .undecided) return;
        if (self.raw.output.items.len < patch_probe_bytes and
            std.mem.indexOfScalar(u8, self.raw.output.items, '\n') == null) return;
        if (isPatchCandidatePrefix(a, self.raw.output.items)) {
            self.state = .tracking;
        } else {
            self.drop(a);
        }
    }

    fn finish(self: *RawCapture, a: Allocator) void {
        if (self.state != .undecided) return;
        if (isPatchCandidatePrefix(a, self.raw.output.items)) {
            self.state = .tracking;
        } else {
            self.drop(a);
        }
    }

    fn drop(self: *RawCapture, a: Allocator) void {
        self.release(a);
    }

    fn release(self: *RawCapture, a: Allocator) void {
        self.raw.output.clearAndFree(a);
        self.raw.cr = false;
        self.state = .dropped;
    }

    fn patchBytes(self: *const RawCapture) ?[]const u8 {
        return if (self.state == .tracking) self.raw.output.items else null;
    }

    fn deinit(self: *RawCapture, a: Allocator) void {
        self.raw.output.deinit(a);
    }
};

fn parsePatch(a: Allocator, io: Io, raw: ?[]const u8, decoded: []const u8) !patch.Patch {
    if (raw) |bytes| {
        if (patch.parse(a, io, bytes)) |parsed| {
            return parsed;
        } else |err| switch (err) {
            error.OutOfMemory, error.Canceled => return err,
            else => {},
        }
    }
    return patch.parse(a, io, decoded);
}

// A TextMate region delegates patch lines to VS Code's bundled Diff grammar.
// The outer scope stays plain for log headers, commit messages and --stat.
const grammar =
    \\{"scopeName":"text.minecode-pager","patterns":[
    \\  {"begin":"^(?=diff --(?:git|cc|combined) |--- |@@+ -)",
    \\   "end":"^(?!(?:[ +@-]|diff --|index |(?:old|new|deleted) |(?:dis)?similarity index |(?:rename|copy) (?:from|to) |Binary files |GIT binary patch|\\\\ ))",
    \\   "patterns":[{"include":"source.diff"}]}
    \\]}
;

/// Background stdin drain + patch/blob prefetch that overlaps `git cat-file --batch`
/// with workbench startup when piped stdin begins with a `git diff` or `git show`
/// candidate header. If stdin is still streaming when the workbench is ready to
/// paint, the prefetch stops cleanly after its in-flight read and hands off to
/// live streaming without losing bytes or blocking the first frame.
pub const Prefetch = struct {
    const max_prefetch_bytes: usize = 4 * 1024 * 1024;

    allocator: Allocator,
    io: Io,
    stream: Io.File,
    first_bytes: []const u8,
    text: Text = .{},
    decoded: std.ArrayList(u8) = .empty,
    raw: RawText = .{},
    first_raw_len: usize = 0,
    first_decoded_len: usize = 0,
    scratch: std.heap.ArenaAllocator,
    parsed: ?patch.Patch = null,
    eof: std.atomic.Value(bool) = .init(false),
    stop_requested: std.atomic.Value(bool) = .init(false),
    future: ?Io.Future(anyerror!void) = null,
    mutex: Io.Mutex = .init,
    done: bool = false,
    wake_task: ?*dispatch.Task = null,

    pub fn start(allocator: Allocator, io: Io, source: *const stdin.Input, stream: Io.File) !?*Prefetch {
        const first_bytes = source.buffer[0..source.first];
        if (!isPatchCandidatePrefix(allocator, first_bytes)) return null;

        const self = try allocator.create(Prefetch);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .io = io,
            .stream = stream,
            .first_bytes = first_bytes,
            .scratch = .init(allocator),
        };
        self.future = Io.concurrent(io, run, .{self}) catch {
            self.scratch.deinit();
            allocator.destroy(self);
            return null;
        };
        return self;
    }

    fn run(self: *Prefetch) anyerror!void {
        defer self.markDone();
        const first_clean = try self.text.decode(self.allocator, self.first_bytes);
        try self.decoded.appendSlice(self.allocator, first_clean);
        self.first_decoded_len = self.decoded.items.len;
        try self.raw.append(self.allocator, self.first_bytes);
        self.first_raw_len = self.raw.output.items.len;

        var chunk: [64 * 1024]u8 = undefined;
        while (!self.stop_requested.load(.acquire)) {
            const count = try stdin.read(self.io, self.stream, &chunk);
            const piece = try self.text.decode(self.allocator, chunk[0..count]);
            try self.decoded.appendSlice(self.allocator, piece);
            try self.raw.append(self.allocator, chunk[0..count]);
            if (count == 0) {
                self.eof.store(true, .release);
                self.parsed = parsePatch(self.scratch.allocator(), self.io, self.raw.output.items, self.decoded.items) catch |err| switch (err) {
                    error.OutOfMemory, error.Canceled => return err,
                    else => null,
                };
                return;
            }
            if (self.decoded.items.len >= max_prefetch_bytes) return;
        }
    }

    fn markDone(self: *Prefetch) void {
        self.mutex.lockUncancelable(self.io);
        self.done = true;
        const task = self.wake_task;
        self.mutex.unlock(self.io);
        if (task) |t| t.post();
    }

    fn attachWake(self: *Prefetch, task: *dispatch.Task) void {
        self.mutex.lockUncancelable(self.io);
        self.wake_task = task;
        const already_done = self.done;
        self.mutex.unlock(self.io);
        if (already_done) task.post();
    }

    fn detachWake(self: *Prefetch) void {
        self.mutex.lockUncancelable(self.io);
        self.wake_task = null;
        self.mutex.unlock(self.io);
    }

    pub fn deinit(self: *Prefetch) void {
        self.detachWake();
        self.stop_requested.store(true, .release);
        if (self.future) |*future| {
            _ = future.cancel(self.io) catch {};
            self.future = null;
        }
        self.scratch.deinit();
        self.decoded.deinit(self.allocator);
        self.raw.output.deinit(self.allocator);
        self.text.output.deinit(self.allocator);
        self.allocator.destroy(self);
    }
};

/// Owns the provider's reference until after the last read completes.
/// The workbench owns the editor, cursor, keybindings and view as usual.
pub const Page = struct {
    allocator: Allocator,
    io: Io,
    buffer: []u8,
    text: Text,
    input: ?*TextResourceEditorInput,
    invocation: EditorInvocation,
    stream: Io.File = undefined,
    task: dispatch.Task = .{},
    pending: ?Io.Future(anyerror!usize) = null,
    inflight_prefetch: ?*Prefetch = null,
    finished: bool = false,
    failure: *?anyerror = undefined,
    models: ITextModelService,
    editors: IEditorService,
    comparison: ?Io.Future(anyerror!patch.Patch) = null,
    patch_text: ?strings.String = null,
    raw: RawCapture = .{},
    scratch: std.heap.ArenaAllocator,
    refs: std.ArrayList(ModelReference) = .empty,
    target: ?[]const u8 = null,
    keep_stream: bool = false,
    activation: ?@import("../../../../base/common/event.zig").SignalSubscription = null,
    close_task: dispatch.Task = .{},

    pub fn open(a: Allocator, io: Io, source: *const stdin.Input, models: ITextModelService, editors: IEditorService) !Page {
        var text: Text = .{};
        var text_owned = true;
        errdefer if (text_owned) text.output.deinit(a);
        const first = try text.decode(a, source.buffer[0..source.first]);
        var raw: RawCapture = .{};
        errdefer raw.deinit(a);
        try raw.append(a, source.buffer[0..source.first]);
        text_owned = false;
        return openStreamText(a, io, source.buffer, text, first, raw, models, editors);
    }

    /// Consumes `prefetch.*` if non-null. When stdin already hit EOF during
    /// workbench startup and parsed as a `git diff`, opens the native diff /
    /// multi-diff editor directly without compiling the raw pager grammar or
    /// flashing raw unified diff text.
    pub fn openWithPrefetch(
        a: Allocator,
        io: Io,
        source: *const stdin.Input,
        prefetch_slot: *?*Prefetch,
        models: ITextModelService,
        editors: IEditorService,
    ) !Page {
        const pf = prefetch_slot.* orelse return open(a, io, source, models, editors);
        if (pf.eof.load(.acquire)) {
            prefetch_slot.* = null;
            defer pf.deinit();
            if (pf.future) |*future| {
                const res = future.await(io);
                pf.future = null;
                res catch |err| switch (err) {
                    error.OutOfMemory, error.Canceled => return err,
                    else => {},
                };
            }
            if (pf.parsed) |parsed| {
                if (parsed.files.len > 0) {
                    if (parsed.commit == null) {
                        var page: Page = .{
                            .allocator = a,
                            .io = io,
                            .buffer = source.buffer,
                            .text = .{},
                            .input = null,
                            .invocation = undefined,
                            .finished = true,
                            .editors = editors,
                            .models = models,
                            .scratch = .init(a),
                        };
                        errdefer {
                            for (page.refs.items) |*ref| ref.dispose();
                            page.refs.deinit(a);
                            page.scratch.deinit();
                            if (page.target) |value| a.free(value);
                        }
                        try page.openDirectComparison(parsed);
                        return page;
                    }
                    var page = try openStreamText(a, io, source.buffer, .{}, pf.decoded.items, .{}, models, editors);
                    errdefer page.deinit();
                    page.finished = true;
                    try page.openComparison(parsed, false);
                    return page;
                }
            }
            var page = try openStreamText(a, io, source.buffer, .{}, pf.decoded.items, .{}, models, editors);
            page.finished = true;
            return page;
        }

        // Slow streaming input: stop prefetching after its current read and
        // render the first chunk immediately so first-frame is never blocked.
        pf.stop_requested.store(true, .release);
        var page = try open(a, io, source, models, editors);
        prefetch_slot.* = null;
        page.inflight_prefetch = pf;
        return page;
    }

    fn openStreamText(
        a: Allocator,
        io: Io,
        buffer: []u8,
        text_in: Text,
        initial_text: []const u8,
        raw: RawCapture,
        models: ITextModelService,
        editors: IEditorService,
    ) !Page {
        var text = text_in;
        errdefer text.output.deinit(a);
        tokenizer.registerGrammar(io, "minecode-pager", "text.minecode-pager", grammar);
        tokenizer.ensureTokenizer(io, "minecode-pager");
        const resource = try std.Uri.parse("minecode-pager:/stdin");
        const reference = try models.createModelFromText(resource, "stdin", initial_text, null, true);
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
            .buffer = buffer,
            .text = text,
            .input = input,
            .invocation = invocation,
            .editors = editors,
            .models = models,
            .raw = raw,
            .scratch = .init(a),
        };
    }

    fn openDirectComparison(self: *Page, parsed: patch.Patch) !void {
        const files = parsed.files;
        const resources = try self.scratch.allocator().alloc(@import("../../../common/editor.zig").IMultiDiffEditorResource, files.len);
        try self.refs.ensureUnusedCapacity(self.allocator, files.len * 2);
        for (files, resources) |file, *resource| {
            resource.* = .{
                .original = try self.snapshot(file.original_path, file.original, null),
                .modified = try self.snapshot(file.modified_path, file.modified, null),
            };
        }
        const multi_source = "multi-diff-editor:git-pager";
        self.target = if (files.len == 1)
            try @import("../../../../base/common/stdUri.zig").resourceKey(self.allocator, resources[0].modified.?)
        else
            try self.allocator.dupe(u8, multi_source);
        self.invocation = try EditorInvocation.init(self.allocator, &.{self.target.?});
        errdefer self.invocation.deinit(self.allocator);
        if (files.len == 1) {
            try self.editors.openDiff(.{ .resource = resources[0].original.? }, .{ .resource = resources[0].modified.? });
        } else {
            try self.editors.openMultiDiffResources(.{
                .multiDiffSource = try std.Uri.parse(multi_source),
                .label = "Git Diff",
                .resources = resources,
                .isTransient = true,
            });
        }
        _ = self.scratch.reset(.free_all);
    }

    pub fn deinit(self: *Page) void {
        if (self.inflight_prefetch) |pf| {
            pf.deinit();
            self.inflight_prefetch = null;
        }
        for (self.refs.items) |*ref| ref.dispose();
        self.refs.deinit(self.allocator);
        self.scratch.deinit();
        if (self.patch_text) |value| value.deinit();
        self.raw.deinit(self.allocator);
        if (self.target) |value| self.allocator.free(value);
        self.invocation.deinit(self.allocator);
        if (self.input) |input| input.destroy();
        self.text.output.deinit(self.allocator);
    }

    // Only one pending read. The dispatcher consumes the buffer before the
    // producer can reuse it, even when Git outpaces the renderer.
    pub fn start(self: *Page, stream: Io.File, queue: *dispatch.Queue, failure: *?anyerror) !void {
        self.stream = stream;
        self.task = .{ .queue = queue, .context = self, .run = complete, .progress = true };
        self.close_task = .{ .queue = queue, .context = self, .run = closeStream, .progress = true };
        self.failure = failure;
        if (self.target != null and self.activation == null and self.input != null) {
            self.activation = try self.editors.on_did_active_editor_change.listenDisposable(self, onActive);
            try onActive(self.editors.activeEditor(), self);
        }
        if (self.finished) return;
        if (self.inflight_prefetch) |pf| {
            pf.attachWake(&self.task);
            return;
        }
        self.pending = try Io.concurrent(self.io, readNext, .{self});
    }

    fn readNext(self: *Page) anyerror!usize {
        defer self.task.post();
        return stdin.read(self.io, self.stream, self.buffer);
    }

    fn complete(context: *anyopaque, _: i64, _: bool) bool {
        const self: *Page = @ptrCast(@alignCast(context));
        self.consume() catch |err| {
            self.failure.* = err;
        };
        return true;
    }

    fn consume(self: *Page) !void {
        if (self.inflight_prefetch) |pf| {
            self.inflight_prefetch = null;
            defer pf.deinit();
            if (pf.future) |*future| {
                const res = future.await(self.io);
                pf.future = null;
                try res;
            }
            const input = self.input orelse return;
            if (pf.decoded.items.len > pf.first_decoded_len) {
                try input.document.appendGeneratedContents(pf.decoded.items[pf.first_decoded_len..]);
            }
            self.text.decoder = pf.text.decoder;
            self.text.cr = pf.text.cr;
            const raw_prefix = @min(pf.first_raw_len, pf.raw.output.items.len);
            try self.raw.appendNormalized(self.allocator, pf.raw.output.items[raw_prefix..], pf.raw.cr);
            if (pf.eof.load(.acquire)) {
                self.finished = true;
                if (pf.parsed) |parsed| {
                    if (parsed.files.len > 0 and self.editors.activeEditor() == input.interface()) {
                        try self.openComparison(parsed, true);
                    }
                }
                return;
            }
            self.pending = try Io.concurrent(self.io, readNext, .{self});
            return;
        }
        if (self.comparison) |*future| {
            const result = future.await(self.io);
            self.comparison = null;
            defer {
                self.patch_text.?.deinit();
                self.patch_text = null;
                self.raw.release(self.allocator);
                _ = self.scratch.reset(.free_all);
            }
            const parsed = result catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => return, // The original output remains available as text.
            };
            const input = self.input orelse return;
            if (parsed.files.len > 0 and self.editors.activeEditor() == input.interface())
                try self.openComparison(parsed, true);
            return;
        }
        const pending = &(self.pending orelse return);
        const result = pending.await(self.io);
        self.pending = null;
        const count = try result;
        const input = self.input orelse return;
        try input.document.appendGeneratedContents(try self.text.decode(self.allocator, self.buffer[0..count]));
        try self.raw.append(self.allocator, self.buffer[0..count]);
        if (count != 0) {
            self.pending = try Io.concurrent(self.io, readNext, .{self});
            return;
        }
        self.finished = true;
        self.raw.finish(self.allocator);
        const model = input.document.model;
        const first = try model.getLineContent(1);
        defer first.deinit();
        if (!patch.isCandidate(first.items)) return;
        self.patch_text = try model.getValue(.LF, false);
        self.comparison = try Io.concurrent(self.io, prepareComparison, .{self});
    }

    fn prepareComparison(self: *Page) anyerror!patch.Patch {
        defer self.task.post();
        return parsePatch(self.scratch.allocator(), self.io, self.raw.patchBytes(), self.patch_text.?.items);
    }

    fn snapshot(self: *Page, path: []const u8, text: []const u8, language_id: ?[]const u8) !std.Uri {
        const a = self.scratch.allocator();
        const uri: std.Uri = .{
            .scheme = "minecode-pager",
            .path = .{ .raw = try std.mem.concat(a, u8, &.{ "/", path }) },
            .query = .{ .raw = try std.fmt.allocPrint(a, "{d}", .{self.refs.items.len}) },
        };
        const ref = try self.models.createModelFromText(uri, path, text, language_id, true);
        self.refs.appendAssumeCapacity(ref);
        return ref.object.textEditorModel.uri();
    }

    // Keep the streamed text visible until the regular diff pane is mounted.
    // The single-diff service computes its comparison asynchronously.
    fn openComparison(self: *Page, parsed: patch.Patch, attach_listener: bool) !void {
        const files = parsed.files;
        self.keep_stream = parsed.commit != null;
        const offset = @intFromBool(parsed.commit != null);
        const resources = try self.scratch.allocator().alloc(@import("../../../common/editor.zig").IMultiDiffEditorResource, files.len + offset);
        try self.refs.ensureUnusedCapacity(self.allocator, resources.len * 2);
        if (parsed.commit) |commit| {
            // Keep raw hunk bytes for reconstruction, but apply the same
            // terminal control filtering as the retained stdin editor here.
            var text: Text = .{};
            const preamble = try text.decode(self.scratch.allocator(), commit.preamble);
            resources[0] = .{
                .original = try self.snapshot("Commit Message", preamble, "git-show"),
                .modified = try self.snapshot("Commit Message", preamble, "git-show"),
                .is_preamble = true,
            };
        }
        for (files, resources[offset..]) |file, *resource| {
            resource.* = .{
                .original = try self.snapshot(file.original_path, file.original, null),
                .modified = try self.snapshot(file.modified_path, file.modified, null),
            };
        }
        const multi_source = "multi-diff-editor:git-pager";
        self.target = if (resources.len == 1)
            try @import("../../../../base/common/stdUri.zig").resourceKey(self.allocator, resources[0].modified.?)
        else
            try self.allocator.dupe(u8, multi_source);
        if (attach_listener) {
            self.activation = try self.editors.on_did_active_editor_change.listenDisposable(self, onActive);
        }
        if (resources.len == 1) {
            try self.editors.openDiff(.{ .resource = resources[0].original.? }, .{ .resource = resources[0].modified.? });
        } else {
            try self.editors.openMultiDiffResources(.{
                .multiDiffSource = try std.Uri.parse(multi_source),
                .label = if (parsed.commit) |commit| commit.label else "Git Diff",
                .resources = resources,
                .isTransient = true,
            });
        }
    }

    fn onActive(active: ?*EditorInput, self: *Page) !void {
        const editor = active orelse return;
        const diff = @import("../../../common/editor/diffEditorInput.zig").is(editor);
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
        const input = self.input orelse return false;
        const entries = self.editors.getEditors(self.allocator) catch return false;
        defer self.allocator.free(entries);
        for (entries) |item| {
            if (item.editor == input.interface())
                self.editors.requestCloseEditor(item.group_id, item.editor, true) catch return false;
        }
        return true;
    }

    pub fn stop(self: *Page) void {
        self.task.detach();
        self.close_task.detach();
        if (self.activation) |sub| sub.dispose();
        if (self.inflight_prefetch) |pf| {
            pf.detachWake();
            pf.stop_requested.store(true, .release);
            if (pf.future) |*future| {
                _ = future.cancel(self.io) catch {};
                pf.future = null;
            }
        }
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
    const syntax_theme = @import("../../../services/themes/browser/syntaxTheme.zig");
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
    const editor = try @import("../../../../editor/editor.all.zig").createFromText(a, io, "commit 123\n+plain\ndiff --git a/x b/x\n--- a/x\n+++ b/x\n@@ -1 +1 @@\n-old", "stdin", 80, 12);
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
