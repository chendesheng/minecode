// Port of
// `src/vs/workbench/services/textMate/browser/backgroundTokenization/threadedBackgroundTokenizerFactory.ts`.
//
// Upstream creates a web worker and talks to it through `postMessage`. The
// terminal creates one dedicated `ui.Worker` thread; commands and results cross
// through its zero-copy message channel, and each worker result wakes the
// window through the registered wake callback.
const std = @import("std");
const Allocator = std.mem.Allocator;
const AutoHashMap = std.AutoHashMap;
const Io = std.Io;
const ui = @import("ui");
const IBackgroundTokenizer = @import("../../../../../editor/common/languages.zig").IBackgroundTokenizer;
const IBackgroundTokenizerFactory = @import("../../../../../editor/common/languages.zig").IBackgroundTokenizerFactory;
const IBackgroundTokenizationStore = @import("../../../../../editor/common/languages.zig").IBackgroundTokenizationStore;
const ITextModel = @import("../../../../../editor/common/model.zig").ITextModel;
const textMateTokenizer = @import("../textMateTokenizationFeature.zig");
const dispatch = @import("../../../../../base/common/windowDispatch.zig");
const protocol = @import("./worker/workerProtocol.zig");
const Controller = @import("./textMateWorkerTokenizerController.zig").Controller;
const workerMain = @import("./worker/textMateTokenizationWorker.workerMain.zig");

pub const Factory = struct {
    allocator: Allocator,
    io_state: std.Io.Threaded,
    io: Io,
    worker: ?*protocol.Worker = null,
    /// Includes commands being applied and the tokenization they scheduled.
    pending_commands: std.atomic.Value(usize) = .init(0),
    stop_requested: std.atomic.Value(bool) = .init(false),
    delivery: dispatch.Task = .{},
    controllers: AutoHashMap(u64, *Controller),
    current_theme: ?textMateTokenizer.SharedThemeSnapshot = null,
    next_id: u64 = 1,
    disabled: bool = false,

    pub fn init(allocator: Allocator) !*Factory {
        const self = try allocator.create(Factory);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .io_state = std.Io.Threaded.init(allocator, .{}),
            .io = undefined,
            .controllers = AutoHashMap(u64, *Controller).init(allocator),
            .current_theme = textMateTokenizer.currentTheme(),
        };
        self.io = self.io_state.io();
        errdefer self.io_state.deinit();
        errdefer if (self.current_theme) |*snapshot| snapshot.release();
        try textMateTokenizer.addThemeListener(.{ .context = self, .accept_theme = onThemeChanged });
        errdefer textMateTokenizer.removeThemeListener(self);
        try textMateTokenizer.addLineLimitListener(.{ .context = self, .changed = onLineLimitChanged });
        return self;
    }

    fn onThemeChanged(context: *anyopaque, snapshot: ?textMateTokenizer.SharedThemeSnapshot) void {
        const self: *Factory = @ptrCast(@alignCast(context));
        self.acceptTheme(snapshot);
    }

    fn onLineLimitChanged(context: *anyopaque, language_id: []const u8, limit: usize) void {
        const self: *Factory = @ptrCast(@alignCast(context));
        var iterator = self.controllers.valueIterator();
        while (iterator.next()) |controller| {
            if (std.mem.eql(u8, controller.*.model.getLanguageId(), language_id)) controller.*.setMaxTokenizationLineLength(limit);
        }
    }

    /// Port of `ThreadedBackgroundTokenizerFactory.acceptTheme`: remembers the
    /// latest theme for lazy worker startup and forwards a retained handle to a
    /// running worker (zero allocations, zero copies).
    pub fn acceptTheme(self: *Factory, snapshot: ?textMateTokenizer.SharedThemeSnapshot) void {
        const owned: ?textMateTokenizer.SharedThemeSnapshot = if (snapshot) |active| active.retain() else null;
        if (self.current_theme) |*previous| previous.release();
        self.current_theme = owned;
        if (self.worker != null and !self.disabled) {
            const forwarded: ?textMateTokenizer.SharedThemeSnapshot = if (owned) |active| active.retain() else null;
            enqueue(self, .{ .accept_theme = forwarded });
        }
    }

    fn workerWake(self: *Factory) ui.WorkerIo.Wake {
        return .{ .context = self, .notify = onWorkerWake };
    }

    fn onWorkerWake(context: *anyopaque) void {
        const self: *Factory = @ptrCast(@alignCast(context));
        self.delivery.post();
    }

    pub fn attachWindow(self: *Factory, window: *dispatch.Queue) void {
        self.delivery = .{ .queue = window, .context = self, .run = onResults, .progress = true };
        if (self.worker) |worker| {
            worker.setWake(self.io, self.workerWake());
            if (worker.hasPending()) self.delivery.post();
        }
    }

    fn onResults(context: *anyopaque, _: i64, _: bool) bool {
        return pump(context);
    }

    pub fn interface(self: *Factory) IBackgroundTokenizerFactory {
        return .{ .context = self, .create = create };
    }

    pub fn hasPendingWork(self: *Factory) bool {
        return isPending(self);
    }

    pub fn controllerCount(self: *const Factory) usize {
        return self.controllers.count();
    }

    /// Signals the background worker to stop immediately without blocking the
    /// calling thread. Pair with `shutdown()` / `deinit()` to join the thread.
    pub fn beginShutdown(self: *Factory) void {
        self.stop_requested.store(true, .release);
        self.disabled = true;
        self.delivery.schedule(null);
        if (self.worker) |worker| {
            worker.setWake(self.io, null);
            worker.close(self.io);
        }
    }

    /// Stops the worker thread but keeps controller objects alive until their
    /// editor backends are disposed (the workbench does this before tabs).
    pub fn shutdown(self: *Factory) void {
        self.stop_requested.store(true, .release);
        self.disabled = true;
        if (self.worker) |worker| {
            worker.terminate(self.io);
            self.worker = null;
        }
        self.pending_commands.store(0, .release);
        self.delivery.schedule(null);
    }

    pub fn grammarLifecycle(self: *Factory) textMateTokenizer.GrammarExtensionPoint.WorkerLifecycle {
        return .{ .context = self, .stop = stopForGrammarChange, .resume_worker = resumeAfterGrammarChange };
    }

    fn stopForGrammarChange(context: *anyopaque) void {
        const self: *Factory = @ptrCast(@alignCast(context));
        self.shutdown();
    }

    fn resumeAfterGrammarChange(context: *anyopaque) void {
        const self: *Factory = @ptrCast(@alignCast(context));
        self.disabled = false;
    }

    pub fn deinit(self: *Factory) void {
        textMateTokenizer.removeThemeListener(self);
        textMateTokenizer.removeLineLimitListener(self);
        self.shutdown();
        if (self.current_theme) |*snapshot| snapshot.release();
        self.current_theme = null;
        var iterator = self.controllers.valueIterator();
        while (iterator.next()) |controller| controller.*.deinit();
        self.controllers.deinit();
        self.io_state.deinit();
        self.allocator.destroy(self);
    }

    fn startWorker(self: *Factory) !void {
        if (self.worker != null) return;
        self.stop_requested.store(false, .release);
        const context: workerMain.Context = .{
            .allocator = self.allocator,
            .pending_commands = &self.pending_commands,
            .stop_requested = &self.stop_requested,
        };
        const worker = try protocol.Worker.start(workerMain.Hooks, self.allocator, self.io, context);
        self.worker = worker;
        if (self.delivery.queue != null) worker.setWake(self.io, self.workerWake());
        if (self.current_theme) |snapshot| {
            enqueue(self, .{ .accept_theme = snapshot.retain() });
        }
    }

    fn create(context: *anyopaque, model: ITextModel, store: IBackgroundTokenizationStore) ?IBackgroundTokenizer {
        const self: *Factory = @ptrCast(@alignCast(context));
        if (self.disabled or model.isTooLargeForSyncing() or model.isTooLargeForTokenization()) return null;
        if (!textMateTokenizer.hasGrammar(model.clockIo(), model.getLanguageId())) return null;
        self.startWorker() catch return null;

        const id = self.next_id;
        self.next_id += 1;
        const controller = Controller.init(self.allocator, .{
            .context = self,
            .enqueue = enqueue,
            .remove = remove,
            .pump = pump,
            .isPending = isPending,
        }, id, model, store, textMateTokenizer.lineLimitForLanguage(model.getLanguageId())) catch return null;

        self.controllers.put(id, controller) catch {
            controller.deinit();
            return null;
        };
        return controller.backgroundTokenizer();
    }

    fn enqueue(context: *anyopaque, command: protocol.Command) void {
        const self: *Factory = @ptrCast(@alignCast(context));
        if (self.disabled) {
            var owned = command;
            owned.deinit(self.allocator);
            return;
        }
        const worker = self.worker orelse {
            var owned = command;
            owned.deinit(self.allocator);
            return;
        };
        _ = self.pending_commands.fetchAdd(1, .monotonic);
        if (!worker.postMessageOrDrop(self.io, command)) {
            _ = self.pending_commands.fetchSub(1, .release);
        }
    }

    fn remove(context: *anyopaque, controller_id: u64) void {
        const self: *Factory = @ptrCast(@alignCast(context));
        enqueue(self, .{ .accept_removed_model = controller_id });
        if (self.controllers.fetchRemove(controller_id)) |entry| {
            entry.value.deinit();
        }
    }

    fn pump(context: *anyopaque) bool {
        const self: *Factory = @ptrCast(@alignCast(context));
        const worker = self.worker orelse return false;
        var buffer: [64]protocol.TokensAndStates = undefined;
        var changed = false;
        while (true) {
            var count: usize = 0;
            while (count < buffer.len) {
                const maybe_result = worker.tryReceive(self.io) catch break;
                const result = maybe_result orelse break;
                buffer[count] = result;
                count += 1;
            }
            if (count == 0) break;
            for (buffer[0..count]) |*result| {
                if (self.controllers.get(result.controller_id)) |controller| {
                    controller.applyResult(result);
                    changed = true;
                } else {
                    result.deinit(self.allocator);
                }
            }
        }
        return changed;
    }

    fn isPending(context: *anyopaque) bool {
        const self: *Factory = @ptrCast(@alignCast(context));
        const worker = self.worker orelse return false;
        return self.pending_commands.load(.acquire) != 0 or worker.hasPending();
    }
};
