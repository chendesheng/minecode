//! Build-local backports for Zig 0.17.1's Windows Threaded process launcher
//! and batch cancellation. Apply only to the exact matching implementation;
//! never modify the SDK.
const std = @import("std");

const Edit = struct { before: []const u8, after: []const u8 };
const edits = [_]Edit{
    .{
        .before = "fn processSpawnWindows(userdata: ?*anyopaque, options: process.SpawnOptions) process.SpawnError!process.Child {",
        .after =
        \\const SpawnStartupInfoEx = extern struct {
        \\    startup_info: windows.STARTUPINFOW,
        \\    attribute_list: ?*anyopaque,
        \\};
        \\extern "kernel32" fn InitializeProcThreadAttributeList(?*anyopaque, windows.DWORD, windows.DWORD, *usize) callconv(.winapi) windows.BOOL;
        \\extern "kernel32" fn UpdateProcThreadAttribute(*anyopaque, windows.DWORD, usize, *const anyopaque, usize, ?*anyopaque, ?*usize) callconv(.winapi) windows.BOOL;
        \\extern "kernel32" fn DeleteProcThreadAttributeList(*anyopaque) callconv(.winapi) void;
        \\extern "kernel32" fn DuplicateHandle(windows.HANDLE, windows.HANDLE, windows.HANDLE, *windows.HANDLE, windows.DWORD, windows.BOOL, windows.DWORD) callconv(.winapi) windows.BOOL;
        \\
        \\pub const minecode_explicit_spawn_handles = true;
        \\
        \\fn processSpawnWindows(userdata: ?*anyopaque, options: process.SpawnOptions) process.SpawnError!process.Child {
        ,
    },
    .{
        .before =
        \\    const flags: windows.CreateProcessFlags = .{
        \\        .create_suspended = options.start_suspended,
        \\        .create_unicode_environment = true,
        \\        .create_no_window = options.create_no_window,
        \\    };
        ,
        .after =
        \\    var flags: windows.CreateProcessFlags = .{
        \\        .create_suspended = options.start_suspended,
        \\        .create_unicode_environment = true,
        \\        .create_no_window = options.create_no_window,
        \\    };
        ,
    },
    .{
        .before = "    var piProcInfo: windows.PROCESS.INFORMATION = undefined;\n\n    const env_block = env_block: {",
        .after =
        \\    // Duplicate inherited standard streams locally. They need not be
        \\    // inheritable in the parent, and we must not change their flags.
        \\    const handles = [_]*?windows.HANDLE{ &siStartInfo.hStdInput, &siStartInfo.hStdOutput, &siStartInfo.hStdError };
        \\    const streams = [_]process.SpawnOptions.StdIo{ options.stdin, options.stdout, options.stderr };
        \\    var duplicates: [3]?windows.HANDLE = @splat(null);
        \\    defer for (duplicates) |duplicate| if (duplicate) |handle| windows.CloseHandle(handle);
        \\    for (handles, streams, &duplicates) |slot, stream, *duplicate| {
        \\        const handle = slot.* orelse continue;
        \\        if (handle == windows.INVALID_HANDLE_VALUE) {
        \\            slot.* = null;
        \\            continue;
        \\        }
        \\        if (stream != .inherit) continue;
        \\        var copy: windows.HANDLE = undefined;
        \\        const current = windows.GetCurrentProcess();
        \\        if (!DuplicateHandle(current, handle, current, &copy, 0, .TRUE, 2).toBool())
        \\            return windows.unexpectedError(windows.GetLastError());
        \\        duplicate.* = copy;
        \\        slot.* = copy;
        \\    }
        \\
        \\    // Include only the requested stdio, progress, and explicitly inherited
        \\    // file/directory handles. Never inherit another thread's pipes.
        \\    var inherit_handles: std.ArrayList(windows.HANDLE) = .empty;
        \\    for (handles) |slot| if (slot.*) |handle| {
        \\        if (std.mem.indexOfScalar(windows.HANDLE, inherit_handles.items, handle) == null)
        \\            try inherit_handles.append(arena, handle);
        \\    };
        \\    if (options.progress_node.index != .none)
        \\        try inherit_handles.append(arena, prog_pipe[1]);
        \\    for (options.inherit_dirs) |dir| {
        \\        if (std.mem.indexOfScalar(windows.HANDLE, inherit_handles.items, dir.handle) == null)
        \\            try inherit_handles.append(arena, dir.handle);
        \\    }
        \\    for (options.inherit_files) |file| {
        \\        if (std.mem.indexOfScalar(windows.HANDLE, inherit_handles.items, file.handle) == null)
        \\            try inherit_handles.append(arena, file.handle);
        \\    }
        \\    var startup_ex: SpawnStartupInfoEx = .{ .startup_info = siStartInfo, .attribute_list = null };
        \\    defer if (startup_ex.attribute_list) |list| DeleteProcThreadAttributeList(list);
        \\    if (inherit_handles.items.len != 0) {
        \\        var size: usize = 0;
        \\        _ = InitializeProcThreadAttributeList(null, 1, 0, &size);
        \\        if (size == 0) return error.SystemResources;
        \\        const storage = try arena.alignedAlloc(u8, .of(usize), size);
        \\        if (!InitializeProcThreadAttributeList(storage.ptr, 1, 0, &size).toBool())
        \\            return windows.unexpectedError(windows.GetLastError());
        \\        startup_ex.attribute_list = storage.ptr;
        \\        const handle_list_attribute = 0x00020002; // PROC_THREAD_ATTRIBUTE_HANDLE_LIST
        \\        if (!UpdateProcThreadAttribute(storage.ptr, 0, handle_list_attribute, @ptrCast(inherit_handles.items.ptr), inherit_handles.items.len * @sizeOf(windows.HANDLE), null, null).toBool())
        \\            return windows.unexpectedError(windows.GetLastError());
        \\        startup_ex.startup_info.cb = @sizeOf(SpawnStartupInfoEx);
        \\        flags.extended_startupinfo_present = true;
        \\    }
        \\    const startup_info = if (flags.extended_startupinfo_present) &startup_ex.startup_info else &siStartInfo;
        \\    var piProcInfo: windows.PROCESS.INFORMATION = undefined;
        \\
        \\    const env_block = env_block: {
        ,
    },
    .{ .before = "            &siStartInfo,\n            &piProcInfo,", .after = "            startup_info,\n            &piProcInfo," },
    .{ .before = "                    &siStartInfo,\n                    &piProcInfo,", .after = "                    startup_info,\n                    &piProcInfo," },
    .{
        .before = "            .TRUE,\n            flags,\n            if (env_block) |block| block.slice.ptr else null,",
        .after = "            if (flags.extended_startupinfo_present) .TRUE else .FALSE,\n            flags,\n            if (env_block) |block| block.slice.ptr else null,",
    },
    .{
        .before =
        \\fn batchCancel(userdata: ?*anyopaque, b: *Io.Batch) void {
        \\    const t: *Threaded = @ptrCast(@alignCast(userdata));
        \\    if (is_windows) {
        \\        if (b.pending.head == .none) return;
        \\        waitForApcOrAlert();
        \\        var index = b.pending.head;
        ,
        .after =
        \\fn batchCancel(userdata: ?*anyopaque, b: *Io.Batch) void {
        \\    const t: *Threaded = @ptrCast(@alignCast(userdata));
        \\    if (is_windows) {
        \\        if (b.pending.head == .none) return;
        \\        // Cancel outstanding reads before waiting for APCs. Waiting
        \\        // first blocks forever when no I/O has completed yet, turning
        \\        // an I/O timeout into a wait for the child to close its pipes.
        \\        var index = b.pending.head;
        ,
    },
};

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 3) return error.InvalidArguments;
    var source = try std.Io.Dir.cwd().readFileAlloc(init.io, args[1], arena, .unlimited);
    // The downloaded SDK may use CRLF on Windows.
    source = try std.mem.replaceOwned(u8, arena, source, "\r\n", "\n");
    for (edits) |edit| {
        if (std.mem.count(u8, source, edit.before) != 1) {
            std.debug.print("Zig Windows backport no longer matches SDK: {s}\n", .{edit.before});
            return error.IncompatibleZigSdk;
        }
        source = try std.mem.replaceOwned(u8, arena, source, edit.before, edit.after);
    }
    try std.Io.Dir.cwd().writeFile(init.io, .{ .sub_path = args[2], .data = source });
}
