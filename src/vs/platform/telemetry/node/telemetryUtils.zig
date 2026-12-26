// Port of `src/vs/platform/telemetry/node/telemetryUtils.ts` and the
// persisted-id fallback in
// `src/vs/workbench/services/telemetry/browser/workbenchCommonProperties.ts`
// / `src/vs/base/node/id.ts`.
//
// Terminal adaptation: Minecode has no Electron main state service or
// `@vscode/deviceid` native module, so machineId and devDeviceId use the
// upstream persisted-UUID fallback (also used by VS Code for the web) and are
// cached in APPLICATION storage with MACHINE target. SQM id is empty on
// non-Windows platforms like upstream and is not read from the Windows
// registry. The session id follows upstream's `generateUuid() + Date.now()`.
const std = @import("std");
const storage = @import("../../storage/common/storage.zig");
const keys = @import("../common/telemetry.zig");

pub const TelemetryInfo = struct {
    session_id: []const u8 = "",
    machine_id: []const u8 = "",
    sqm_id: []const u8 = "",
    dev_device_id: []const u8 = "",
    first_session_date: []const u8 = "",
    msft_internal: ?bool = null,
};

/// Port of `ApplicationStorageMain.updateTelemetryState`: record the first
/// session date once and roll the last/current session dates on startup.
pub fn updateApplicationTelemetryState(io: std.Io, storage_service: storage.IStorageService) void {
    var first_buffer: [29]u8 = undefined;
    if (storage_service.get(keys.first_session_date_storage_key, .application, null) == null) {
        storage_service.store(keys.first_session_date_storage_key, .{ .string = formatUtcString(io, &first_buffer) }, .application, .machine) catch {};
    }
    var previous_buffer: [29]u8 = undefined;
    var current_buffer: [29]u8 = undefined;
    if (storage_service.get(keys.current_session_date_storage_key, .application, null)) |previous| {
        const copy_length = @min(previous.len, previous_buffer.len);
        @memcpy(previous_buffer[0..copy_length], previous[0..copy_length]);
        storage_service.store(keys.last_session_date_storage_key, .{ .string = previous_buffer[0..copy_length] }, .application, .machine) catch {};
    } else {
        storage_service.remove(keys.last_session_date_storage_key, .application);
    }
    storage_service.store(keys.current_session_date_storage_key, .{ .string = formatUtcString(io, &current_buffer) }, .application, .machine) catch {};
}

/// Resolves the values passed to the extension host as `telemetryInfo`.
pub fn resolveTelemetryInfo(allocator: std.mem.Allocator, io: std.Io, storage_service: storage.IStorageService) !TelemetryInfo {
    const machine_id = try resolveMachineId(allocator, io, storage_service);
    errdefer allocator.free(machine_id);
    const dev_device_id = try resolveDevDeviceId(allocator, io, storage_service);
    errdefer allocator.free(dev_device_id);
    const sqm_id = try resolveSqmId(allocator, storage_service);
    errdefer allocator.free(sqm_id);
    const session_id = try generateSessionId(allocator, io);
    errdefer allocator.free(session_id);
    const first_session_date = try allocator.dupe(u8, storage_service.get(keys.first_session_date_storage_key, .application, null) orelse "");
    errdefer allocator.free(first_session_date);
    return .{
        .session_id = session_id,
        .machine_id = machine_id,
        .sqm_id = sqm_id,
        .dev_device_id = dev_device_id,
        .first_session_date = first_session_date,
    };
}

fn resolveMachineId(allocator: std.mem.Allocator, io: std.Io, storage_service: storage.IStorageService) ![]u8 {
    if (storage_service.get(keys.machine_id_key, .application, null)) |stored| {
        return allocator.dupe(u8, stored);
    }
    var bytes: [16]u8 = undefined;
    io.random(&bytes);
    const id = try uuidString(allocator, bytes);
    errdefer allocator.free(id);
    storage_service.store(keys.machine_id_key, .{ .string = id }, .application, .machine) catch {};
    return id;
}

fn resolveSqmId(allocator: std.mem.Allocator, storage_service: storage.IStorageService) ![]u8 {
    if (storage_service.get(keys.sqm_id_key, .application, null)) |stored| {
        return allocator.dupe(u8, stored);
    }
    storage_service.store(keys.sqm_id_key, .{ .string = "" }, .application, .machine) catch {};
    return allocator.dupe(u8, "");
}

fn resolveDevDeviceId(allocator: std.mem.Allocator, io: std.Io, storage_service: storage.IStorageService) ![]u8 {
    if (storage_service.get(keys.dev_device_id_key, .application, null)) |stored| {
        return allocator.dupe(u8, stripUtf8Bom(stored));
    }
    var bytes: [16]u8 = undefined;
    io.random(&bytes);
    const id = try uuidString(allocator, bytes);
    errdefer allocator.free(id);
    storage_service.store(keys.dev_device_id_key, .{ .string = id }, .application, .machine) catch {};
    return id;
}

fn generateSessionId(allocator: std.mem.Allocator, io: std.Io) ![]u8 {
    var bytes: [16]u8 = undefined;
    io.random(&bytes);
    const uuid = try uuidString(allocator, bytes);
    defer allocator.free(uuid);
    const now = std.Io.Timestamp.now(io, .awake).toMilliseconds();
    return std.fmt.allocPrint(allocator, "{s}{d}", .{ uuid, now });
}

fn uuidString(allocator: std.mem.Allocator, random: [16]u8) ![]u8 {
    var bytes = random;
    bytes[6] = (bytes[6] & 0x0f) | 0x40;
    bytes[8] = (bytes[8] & 0x3f) | 0x80;
    const hex = std.fmt.bytesToHex(bytes, .lower);
    return std.fmt.allocPrint(allocator, "{s}-{s}-{s}-{s}-{s}", .{ hex[0..8], hex[8..12], hex[12..16], hex[16..20], hex[20..] });
}

fn stripUtf8Bom(value: []const u8) []const u8 {
    return if (std.mem.startsWith(u8, value, "\xef\xbb\xbf")) value[3..] else value;
}

fn formatUtcString(io: std.Io, buffer: *[29]u8) []const u8 {
    const seconds = @divFloor(std.Io.Timestamp.now(io, .awake).toMilliseconds(), 1000);
    const epoch_seconds = std.time.epoch.EpochSeconds{ .secs = @intCast(seconds) };
    const epoch_day = epoch_seconds.getEpochDay();
    const day_seconds = epoch_seconds.getDaySeconds();
    const year_day = epoch_day.calculateYearDay();
    const month_day = year_day.calculateMonthDay();
    const weekdays = [_][]const u8{ "Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat" };
    const months = [_][]const u8{ "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" };
    const weekday = weekdays[@intCast(@mod(epoch_day.day + 4, 7))];
    return std.fmt.bufPrint(buffer, "{s}, {d:0>2} {s} {d:0>4} {d:0>2}:{d:0>2}:{d:0>2} GMT", .{
        weekday,
        month_day.day_index + 1,
        months[month_day.month.numeric() - 1],
        year_day.year,
        day_seconds.getHoursIntoDay(),
        day_seconds.getMinutesIntoHour(),
        day_seconds.getSecondsIntoMinute(),
    }) catch "";
}

test "telemetry ids are persisted and session ids are regenerated" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const storage_service = try storage.StorageService.init(allocator);
    defer storage_service.deinit();
    storage_service.initialize();
    updateApplicationTelemetryState(io, storage_service.interface());
    const info = try resolveTelemetryInfo(allocator, io, storage_service.interface());
    defer {
        allocator.free(info.session_id);
        allocator.free(info.machine_id);
        allocator.free(info.sqm_id);
        allocator.free(info.dev_device_id);
        allocator.free(info.first_session_date);
    }
    try std.testing.expectEqual(@as(usize, 36), info.machine_id.len);
    try std.testing.expectEqual(@as(usize, 36), info.dev_device_id.len);
    try std.testing.expect(info.session_id.len > 36);
    try std.testing.expectEqual(@as(usize, 29), info.first_session_date.len);
    try std.testing.expect(std.mem.endsWith(u8, info.first_session_date, " GMT"));

    const second = try resolveTelemetryInfo(allocator, io, storage_service.interface());
    defer {
        allocator.free(second.session_id);
        allocator.free(second.machine_id);
        allocator.free(second.sqm_id);
        allocator.free(second.dev_device_id);
        allocator.free(second.first_session_date);
    }
    try std.testing.expectEqualStrings(info.machine_id, second.machine_id);
    try std.testing.expectEqualStrings(info.dev_device_id, second.dev_device_id);
    try std.testing.expectEqualStrings(info.first_session_date, second.first_session_date);
    try std.testing.expect(!std.mem.eql(u8, info.session_id, second.session_id));
}
