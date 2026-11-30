// Port of
// `src/vs/workbench/services/textMate/browser/backgroundTokenization/worker/textMateTokenizationWorker.workerMain.ts`.
// The web-worker bootstrap is a dedicated `ui.Worker` thread entry point here.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const protocol = @import("./workerProtocol.zig");
const Worker = @import("./textMateTokenizationWorker.worker.zig").Worker;

/// Shared with the renderer. The worker sets it while it is actively
/// tokenizing or applying commands; the renderer's `hasPendingWork()` polls it
/// alongside the channel counters.
pub const Context = struct {
    allocator: Allocator,
    working: *std.atomic.Value(bool),
};

pub const Hooks = struct {
    pub const State = struct {
        allocator: Allocator,
        working: *std.atomic.Value(bool),
        worker: *Worker = undefined,
        io: Io = undefined,
        port: protocol.ParentPort = undefined,
    };

    pub fn setup(state: *State, context: Context, io: Io, port: protocol.ParentPort) !void {
        state.allocator = context.allocator;
        state.working = context.working;
        state.io = io;
        state.port = port;
        state.worker = try Worker.init(context.allocator);
    }

    pub fn run(state: *State) void {
        state.worker.run(state.io, state.port, state.working);
    }

    pub fn teardown(state: *State) void {
        state.worker.deinit();
    }
};
