// Process-wide log bridge for the terminal host. This is a terminal
// adaptation: `std.log` diagnostics (including the embedded terminal engine)
// must never paint over the alternate screen. The executable installs
// `logStd` as `std_options.logFn`; the application routes diagnostics into the
// workbench file logger while the TUI owns the terminal.
const std = @import("std");
const log_module = @import("log.zig");

pub var std_log_sink: ?log_module.ILogger = null;
pub var screen_owns_terminal: bool = false;

pub fn logStd(
    comptime level: std.log.Level,
    comptime scope: @EnumLiteral(),
    comptime format: []const u8,
    args: anytype,
) void {
    const mapped: log_module.LogLevel = switch (level) {
        .debug => .debug,
        .info => .info,
        .warn => .warning,
        .err => .err,
    };
    if (std_log_sink) |sink| {
        if (!log_module.canLog(sink.getLevel(), mapped)) return;
        var buffer: [4096]u8 = undefined;
        const scoped_format: []const u8 = if (scope == .default)
            format
        else
            @tagName(scope) ++ ": " ++ format;
        const text = std.fmt.bufPrint(&buffer, scoped_format, args) catch return;
        log_module.log(sink, mapped, text) catch {};
        return;
    }
    if (screen_owns_terminal) return;
    std.log.defaultLog(level, scope, format, args);
}

pub fn report(log_service: ?log_module.ILogger, comptime fmt: []const u8, args: anytype) void {
    var buffer: [1024]u8 = undefined;
    const text = std.fmt.bufPrint(&buffer, fmt, args) catch return;
    reportText(log_service, text);
}

pub fn reportText(log_service: ?log_module.ILogger, text: []const u8) void {
    if (!screen_owns_terminal) std.debug.print("{s}\n", .{text});
    const logger_value = log_service orelse return;
    logger_value.err(.{ .string = text }, &.{}) catch {};
}

pub fn infoLog(log_service: ?log_module.ILogger, comptime fmt: []const u8, args: anytype) void {
    const logger_value = log_service orelse return;
    var buffer: [1024]u8 = undefined;
    const text = std.fmt.bufPrint(&buffer, fmt, args) catch return;
    logger_value.info(text, &.{}) catch {};
}
