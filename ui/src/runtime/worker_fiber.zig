// Terminal adaptation: stackful, thread-affine contexts for WorkerIo. On POSIX
// use a guarded stack and Zig's fiber context (with a System V ABI switch on
// x86_64); on Windows use native fibers, which maintain the stack bounds.
const std = @import("std");
const builtin = @import("builtin");
const windows = builtin.os.tag == .windows;
const Entry = *const fn (*anyopaque) noreturn;
// These fibers run the same editor/service call chains as native threads.
// In particular Windows' maximum-path buffers are much larger than POSIX
// ones. Reserve the standard Zig thread stack size (virtual memory; pages
// are committed as used), while retaining the OS guard page.
const stack_size = std.Thread.SpawnConfig.default_stack_size;
const fiber_flag_float_switch = 1;

extern "kernel32" fn ConvertThreadToFiberEx(?*anyopaque, u32) callconv(.winapi) ?*anyopaque;
extern "kernel32" fn IsThreadAFiber() callconv(.winapi) std.os.windows.BOOL;
extern "kernel32" fn ConvertFiberToThread() callconv(.winapi) std.os.windows.BOOL;
extern "kernel32" fn CreateFiberEx(usize, usize, u32, *const fn (?*anyopaque) callconv(.winapi) void, ?*anyopaque) callconv(.winapi) ?*anyopaque;
extern "kernel32" fn SwitchToFiber(*anyopaque) callconv(.winapi) void;
extern "kernel32" fn DeleteFiber(*anyopaque) callconv(.winapi) void;

pub const Context = if (windows) *anyopaque else std.Io.fiber.Context;

pub fn initRoot() !Context {
    // Windows converts only around a dispatch, not for the entire owner
    // lifetime. Multiple runtimes can therefore share a native thread.
    if (windows) return undefined;
    return std.mem.zeroes(Context);
}

pub fn deinitRoot(_: *Context) void {}

pub fn enterRoot(context: *Context) bool {
    if (!windows) return false;
    if (IsThreadAFiber() != .FALSE) {
        context.* = std.os.windows.teb().NtTib.DUMMYUNIONNAME.FiberData;
        return false;
    }
    context.* = ConvertThreadToFiberEx(null, fiber_flag_float_switch) orelse @panic("Could not convert the owner thread to a fiber");
    return true;
}

pub fn leaveRoot(owns_conversion: bool) void {
    if (windows and owns_conversion) {
        if (ConvertFiberToThread() == .FALSE) @panic("Could not convert the owner fiber back to a thread");
    }
}

// For AArch64 and RISC-V, instantiate the context switch at the switch site.
// Its asm clobbers the
// callee-saved registers (and AArch64 LR), so the compiler spills the current
// fiber's live values to that fiber's stack and reloads them when it resumes.
// A noinline wrapper hides those clobbers from the caller: under optimization
// the caller's x19-x28 are then left in the resumed context, which is how the
// unkernel demo resumed an Explorer load fiber with a code address for its
// current task and faulted.
pub inline fn switchTo(from: *Context, to: *Context) void {
    if (windows) {
        SwitchToFiber(to.*);
    } else if (builtin.cpu.arch == .x86_64) {
        // Use the System V ABI at the switch boundary. Zig 0.17.1's inline
        // std.Io.fiber.contextSwitch ties its message input/output to RSI;
        // optimized callers can omit loading RSI after a preceding call.
        const switch_context: *const fn (*Context, *Context) callconv(.c) void = @ptrCast(&switchX86);
        switch_context(from, to);
    } else {
        const message: std.Io.fiber.Switch = .{ .old = from, .new = to };
        _ = std.Io.fiber.contextSwitch(&message);
    }
}

// Called with the POSIX x86_64 C ABI (RDI = from, RSI = to). Save the
// callee-saved registers on the outgoing fiber's own stack. A new fiber
// starts at posixEntry; a suspended fiber resumes at the local label and
// restores those registers before returning to its caller.
fn switchX86() callconv(.naked) void {
    asm volatile (
        \\ pushq %%rbx
        \\ pushq %%r12
        \\ pushq %%r13
        \\ pushq %%r14
        \\ pushq %%r15
        \\ subq $8, %%rsp
        \\ stmxcsr 0(%%rsp)
        \\ fnstcw 4(%%rsp)
        \\ movq %%rsp, 0(%%rdi)
        \\ movq %%rbp, 8(%%rdi)
        \\ leaq 0f(%%rip), %%rax
        \\ movq %%rax, 16(%%rdi)
        \\ movq 0(%%rsi), %%rsp
        \\ movq 8(%%rsi), %%rbp
        \\ jmpq *16(%%rsi)
        \\ 0:
        \\ ldmxcsr 0(%%rsp)
        \\ fldcw 4(%%rsp)
        \\ addq $8, %%rsp
        \\ popq %%r15
        \\ popq %%r14
        \\ popq %%r13
        \\ popq %%r12
        \\ popq %%rbx
        \\ retq
    );
}

pub const Stack = if (windows) void else []align(std.heap.page_size_min) u8;

pub fn allocStack() !Stack {
    if (windows) return;
    const page = std.heap.pageSize();
    const mapping = try std.posix.mmap(null, stack_size + page, .{ .READ = true, .WRITE = true }, .{ .TYPE = .PRIVATE, .ANONYMOUS = true }, -1, 0);
    errdefer std.posix.munmap(mapping);
    if (std.c.mprotect(@ptrCast(@alignCast(mapping.ptr)), page, .{}) != 0) return error.FiberInitializationFailed;
    return mapping;
}

pub fn freeStack(stack: Stack) void {
    if (!windows) std.posix.munmap(stack);
}

pub const Fiber = struct {
    context: Context,
    entry: Entry,
    argument: *anyopaque,
    mapping: Stack,

    pub fn init(self: *Fiber, entry: Entry, argument: *anyopaque, cached_stack: ?Stack) !void {
        self.entry = entry;
        self.argument = argument;
        if (windows) {
            self.mapping = {};
            self.context = CreateFiberEx(0, stack_size, fiber_flag_float_switch, windowsEntry, self) orelse return error.FiberInitializationFailed;
            return;
        }
        const mapping = cached_stack orelse try allocStack();
        self.mapping = mapping;
        const top = @intFromPtr(mapping.ptr) + mapping.len;
        if (builtin.cpu.arch == .x86_64) {
            // Reused stacks may retain non-zero bytes in the sentinel return
            // address slot; clear it so debug unwinders stop at the fiber base.
            @as(*u64, @ptrFromInt(top - 8)).* = 0;
        }
        self.context = switch (builtin.cpu.arch) {
            .aarch64, .riscv64 => .{ .sp = top, .fp = @intFromPtr(self), .pc = @intFromPtr(&posixEntry) },
            .x86_64 => .{ .rsp = top - 8, .rbp = @intFromPtr(self), .rip = @intFromPtr(&posixEntry) },
            else => @compileError("WorkerIo fiber architecture is not implemented"),
        };
    }

    pub fn deinit(self: *Fiber, keep_stack: bool) ?Stack {
        if (windows) {
            DeleteFiber(self.context);
            return null;
        }
        if (keep_stack) return self.mapping;
        freeStack(self.mapping);
        return null;
    }

    fn windowsEntry(argument: ?*anyopaque) callconv(.winapi) void {
        run(@ptrCast(@alignCast(argument.?)));
    }

    // A new fiber has no caller. Clear both the frame pointer and the
    // return address so debug allocators cannot unwind into the root stack.
    fn posixEntry() callconv(.naked) void {
        switch (builtin.cpu.arch) {
            .aarch64 => asm volatile ("mov x0, fp\nmov fp, #0\nmov lr, #0\nb %[entry]"
                :
                : [entry] "X" (&run),
            ),
            .x86_64 => asm volatile ("movq %%rbp, %%rdi\nxorq %%rbp, %%rbp\njmp %[entry:P]"
                :
                : [entry] "X" (&run),
            ),
            .riscv64 => asm volatile ("mv a0, fp\nli fp, 0\nli ra, 0\ntail %[entry]@plt"
                :
                : [entry] "X" (&run),
            ),
            else => unreachable,
        }
    }

    fn run(self: *Fiber) callconv(.c) noreturn {
        self.entry(self.argument);
    }
};
