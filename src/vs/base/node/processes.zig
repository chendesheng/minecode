// Port of `src/vs/base/node/processes.ts`.
//
// Windows adaptation: Zig's `CreateProcessW` path passes bInheritHandles=TRUE
// and does not restrict it with a handle list, so a child inherits every
// inheritable handle in this process, not only the handles installed as its
// stdio. A long-lived Git child (or a hook it spawned) can therefore keep the
// window or test host's protocol pipes open after this process exits. The
// process-tree behavior of upstream `killTree` is not ported yet; this module
// currently owns the spawn boundary needed by the Git adapter.
const std = @import("std");
const builtin = @import("builtin");

const windows = std.os.windows;
const inherit_flag: windows.DWORD = 1;
const max_handle_value: usize = 0x10000;

extern "kernel32" fn GetHandleInformation(hObject: windows.HANDLE, lpdwFlags: *windows.DWORD) callconv(.winapi) windows.BOOL;
extern "kernel32" fn SetHandleInformation(hObject: windows.HANDLE, dwMask: windows.DWORD, dwFlags: windows.DWORD) callconv(.winapi) windows.BOOL;

/// Process-wide guard for the Windows handle table. Suspending inheritance is
/// only meaningful while no other thread creates a child, so spawns that use
/// this module are serialized. The lock is an OS boundary primitive, not
/// service or editor state.
var inheritance_mutex: std.Io.Mutex = .init;

const SavedInheritance = struct {
    handle: windows.HANDLE,
    flags: windows.DWORD,
};

/// Clears the inheritance flag on every inheritable handle owned by this
/// process. New handles created by `std.process.spawn` (the child's stdio
/// pipes and files) are created inheritable and are still delivered to the
/// child. `restore` puts the original flags back and releases the spawn lock.
pub const InheritanceGuard = struct {
    io: std.Io,
    saved: std.array_list.Managed(SavedInheritance),
    locked: bool,
    restored: bool = false,

    pub fn restore(self: *InheritanceGuard) void {
        if (self.restored) return;
        self.restored = true;
        if (self.locked) {
            for (self.saved.items) |item| {
                _ = SetHandleInformation(item.handle, inherit_flag, item.flags & inherit_flag);
            }
            inheritance_mutex.unlock(self.io);
        }
        self.saved.deinit();
    }
};

pub fn suspendInheritance(io: std.Io) !InheritanceGuard {
    var guard = InheritanceGuard{
        .io = io,
        .saved = std.array_list.Managed(SavedInheritance).init(std.heap.page_allocator),
        .locked = builtin.os.tag == .windows,
    };
    if (!guard.locked) return guard;
    inheritance_mutex.lockUncancelable(io);
    errdefer guard.restore();
    var value: usize = 4;
    while (value < max_handle_value) : (value += 4) {
        const handle: windows.HANDLE = @ptrFromInt(value);
        var flags: windows.DWORD = 0;
        if (!GetHandleInformation(handle, &flags).toBool()) continue;
        if (flags & inherit_flag == 0) continue;
        if (!SetHandleInformation(handle, inherit_flag, 0).toBool()) continue;
        try guard.saved.append(.{ .handle = handle, .flags = flags });
    }
    return guard;
}

/// Spawns a child without leaking this process's unrelated inheritable
/// handles into it. On POSIX this is `std.process.spawn`.
pub fn spawn(io: std.Io, options: std.process.SpawnOptions) !std.process.Child {
    if (builtin.os.tag != .windows) return std.process.spawn(io, options);
    var guard = try suspendInheritance(io);
    defer guard.restore();
    return std.process.spawn(io, options);
}

test "processes: suspendInheritance clears and restores a handle flag" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var file = try tmp.dir.createFile(io, "inheritance.tmp", .{ .truncate = true });
    defer file.close(io);
    try std.testing.expect(SetHandleInformation(file.handle, inherit_flag, inherit_flag).toBool());

    var flags_before: windows.DWORD = 0;
    try std.testing.expect(GetHandleInformation(file.handle, &flags_before).toBool());
    try std.testing.expect(flags_before & inherit_flag != 0);

    var guard = try suspendInheritance(io);
    var flags_suspended: windows.DWORD = 0;
    try std.testing.expect(GetHandleInformation(file.handle, &flags_suspended).toBool());
    try std.testing.expect(flags_suspended & inherit_flag == 0);
    guard.restore();

    var flags_after: windows.DWORD = 0;
    try std.testing.expect(GetHandleInformation(file.handle, &flags_after).toBool());
    try std.testing.expect(flags_after & inherit_flag != 0);
}
