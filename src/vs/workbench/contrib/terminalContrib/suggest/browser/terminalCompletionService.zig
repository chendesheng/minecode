// Port of the explicitly invoked completion path of
// src/vs/workbench/contrib/terminalContrib/suggest/browser/terminalCompletionService.ts.
// The provider completes on the terminal event loop. Reply items are borrowed
// for the duration of the callback. cancel drops any outstanding reply.
const TerminalInstance = @import("../../../terminal/browser/terminalInstance.zig").TerminalInstance;

pub const Completion = struct {
    label: []const u8,
    replacement_range: [2]usize,
};

pub const Results = struct {
    context: *anyopaque,
    accept: *const fn (*anyopaque, []const Completion) void,
};

pub const ITerminalCompletionService = struct {
    context: *anyopaque,
    provide: *const fn (*anyopaque, *TerminalInstance, []const u8, usize, Results) anyerror!void,
    cancel_fn: *const fn (*anyopaque) void,

    pub fn provideCompletions(self: ITerminalCompletionService, terminal: *TerminalInstance, line: []const u8, cursor_index: usize, results: Results) !void {
        try self.provide(self.context, terminal, line, cursor_index, results);
    }

    pub fn cancel(self: ITerminalCompletionService) void {
        self.cancel_fn(self.context);
    }
};

const event = @import("../../../../../base/common/event.zig");
const IDisposable = @import("../../../../../base/common/lifecycle.zig").IDisposable;

// The native bridge holds one cancellable RPC session per requesting terminal.
// A provider can disappear before a terminal closes (extension host restart).
pub const Provider = struct {
    context: *anyopaque,
    create: *const fn (*anyopaque) anyerror!Session,
};
pub const Session = struct {
    service: ITerminalCompletionService,
    disposable: IDisposable,
};
pub const TerminalCompletionService = struct {
    provider: ?Provider = null,
    on_did_unregister_provider: event.Emitter(void),

    pub fn init(allocator: @import("std").mem.Allocator) TerminalCompletionService {
        return .{ .on_did_unregister_provider = .init(allocator) };
    }
    pub fn registerTerminalCompletionProvider(self: *TerminalCompletionService, provider: Provider) !IDisposable {
        if (self.provider != null) return error.DuplicateTerminalCompletionProvider;
        self.provider = provider;
        return .{ .context = self, .disposeFn = unregister };
    }
    fn unregister(ctx: *anyopaque) void {
        const self: *TerminalCompletionService = @ptrCast(@alignCast(ctx));
        self.provider = null;
        self.on_did_unregister_provider.fire({}) catch {};
    }
    pub fn deinit(self: *TerminalCompletionService) void {
        if (self.provider != null) unregister(self);
        self.on_did_unregister_provider.deinit();
    }
};
