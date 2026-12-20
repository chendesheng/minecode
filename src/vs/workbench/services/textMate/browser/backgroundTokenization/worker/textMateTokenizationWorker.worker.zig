// Port of
// `src/vs/workbench/services/textMate/browser/backgroundTokenization/worker/textMateTokenizationWorker.worker.ts`.
//
// The worker owns one mirror/tokenizer per controller id and streams
// serialized token updates plus state-stack diffs back to the renderer.
//
// Adaptation: upstream receives `grammarDefinitions` and the oniguruma WASM
// blob through `$init`; the terminal worker builds the same per-worker
// registry from the bundled `vscode_syntax` data in `textMateTokenizer`.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const AutoHashMap = std.AutoHashMap;
const textMateTokenizer = @import("../../textMateTokenizationFeature.zig");
const protocol = @import("./workerProtocol.zig");
const Tokenizer = @import("./textMateWorkerTokenizer.zig").Tokenizer;
const time_compat = @import("../../../../../../base/common/timeCompat.zig");

pub const Worker = struct {
    allocator: Allocator,
    registry: ?textMateTokenizer.WorkerRegistry = null,
    tokenizers: AutoHashMap(u64, *Tokenizer),

    pub fn init(allocator: Allocator, stop_requested: *const std.atomic.Value(bool)) !*Worker {
        const self = try allocator.create(Worker);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .tokenizers = AutoHashMap(u64, *Tokenizer).init(allocator),
        };
        self.registry = textMateTokenizer.WorkerRegistry.init(allocator) catch null;
        if (self.registry) |*reg| reg.loader.canceled = stop_requested;
        return self;
    }

    pub fn deinit(self: *Worker) void {
        var iterator = self.tokenizers.valueIterator();
        while (iterator.next()) |tokenizer| tokenizer.*.deinit();
        self.tokenizers.deinit();
        if (self.registry) |*registry| registry.deinit();
        self.allocator.destroy(self);
    }

    fn processCommand(self: *Worker, command: protocol.Command, io: Io) void {
        var owned = command;
        defer owned.deinit(self.allocator);
        self.handleCommand(&owned, io);
    }

    pub fn run(
        self: *Worker,
        io: Io,
        parent_port: protocol.ParentPort,
        pending_commands: *std.atomic.Value(usize),
        stop_requested: *const std.atomic.Value(bool),
    ) void {
        var port = parent_port;
        var buffer: [64]protocol.Command = undefined;
        var received: usize = 0;
        while (!stop_requested.load(.acquire)) {
            // Drain everything currently queued before deciding whether the
            // worker is idle or has tokenization work to do.
            while (!stop_requested.load(.acquire)) {
                const maybe_command = port.tryReceive(io) catch |err| switch (err) {
                    error.Closed => return,
                };
                const command = maybe_command orelse break;
                received += 1;
                self.processCommand(command, io);
            }
            if (stop_requested.load(.acquire)) return;

            const now = time_compat.milliTimestamp(io);
            var next_deadline: ?i64 = null;
            var ids = self.tokenizers.keyIterator();
            while (ids.next()) |id| {
                if (stop_requested.load(.acquire)) return;
                const tokenizer = self.tokenizers.get(id.*) orelse continue;
                if (!tokenizer.hasPendingWork()) continue;

                if (now >= tokenizer.nextDeadline()) {
                    if (tokenizer.tokenizeBatch()) |result| {
                        var owned = result;
                        owned.controller_id = id.*;
                        _ = port.postMessageOrDrop(io, owned);
                    }
                }
                if (stop_requested.load(.acquire)) return;
                if (tokenizer.hasPendingWork()) {
                    const deadline = @max(tokenizer.nextDeadline(), now);
                    next_deadline = if (next_deadline) |current| @min(current, deadline) else deadline;
                }
            }

            if (next_deadline) |deadline| {
                // Pending tokenization: wait for the debounce deadline, but
                // wake immediately when the renderer posts an edit.
                const remaining = deadline - time_compat.milliTimestamp(io);
                const wait_ms = @max(@min(remaining, 20), 0);
                if (wait_ms > 0) {
                    const maybe_command = port.receiveTimeout(io, .fromMilliseconds(wait_ms)) catch |err| switch (err) {
                        error.Timeout => null,
                        error.Closed, error.Canceled => return,
                    };
                    if (maybe_command) |command| {
                        if (stop_requested.load(.acquire)) {
                            var owned = command;
                            owned.deinit(self.allocator);
                            return;
                        }
                        received += 1;
                        self.processCommand(command, io);
                    }
                }
                continue;
            }

            // Idle: block until the renderer posts another command.
            // Acknowledge only this worker's completed commands, after posting
            // their results. A concurrent enqueue must keep the factory busy.
            if (received != 0) _ = pending_commands.fetchSub(received, .release);
            const count = port.receiveBatch(io, &buffer) catch return;
            received = count;
            for (buffer[0..count]) |*command| {
                if (stop_requested.load(.acquire)) {
                    command.deinit(self.allocator);
                    continue;
                }
                self.processCommand(command.*, io);
            }
        }
    }

    fn handleCommand(self: *Worker, command: *protocol.Command, io: Io) void {
        switch (command.*) {
            .accept_new_model => |*data| self.acceptNewModel(data, io),
            .accept_model_changed => |*event| {
                if (self.tokenizers.get(event.controller_id)) |tokenizer| tokenizer.acceptChange(event);
            },
            .retokenize => |event| {
                if (self.tokenizers.get(event.controller_id)) |tokenizer| {
                    tokenizer.retokenize(event.start_line_number, event.end_line_number_exclusive);
                }
            },
            .accept_language_changed => |*event| {
                if (self.tokenizers.get(event.controller_id)) |tokenizer| {
                    tokenizer.onLanguageId(event.language_id, event.encoded_language_id);
                }
            },
            .accept_removed_model => |controller_id| self.removeModel(controller_id),
            .accept_max_tokenization_line_length => |event| {
                if (self.tokenizers.get(event.controller_id)) |tokenizer| {
                    tokenizer.acceptMaxTokenizationLineLength(event.value);
                }
            },
            .accept_theme => |snapshot| {
                if (self.registry) |*registry| {
                    if (snapshot) |active| {
                        registry.setTheme(active.get()) catch return;
                    } else {
                        registry.setTheme(null) catch return;
                    }
                    var iter = self.tokenizers.valueIterator();
                    while (iter.next()) |tokenizer| tokenizer.*.onDidChangeTheme();
                }
            },
        }
    }

    fn acceptNewModel(self: *Worker, data: *const protocol.RawModelData, io: Io) void {
        const registry = if (self.registry) |*value| value else return;
        self.removeModel(data.controller_id);

        const tokenizer = Tokenizer.init(self.allocator, registry, io, data) catch return;
        self.tokenizers.put(data.controller_id, tokenizer) catch {
            tokenizer.deinit();
            return;
        };
    }

    fn removeModel(self: *Worker, controller_id: u64) void {
        if (self.tokenizers.fetchRemove(controller_id)) |entry| {
            entry.value.deinit();
        }
    }
};
