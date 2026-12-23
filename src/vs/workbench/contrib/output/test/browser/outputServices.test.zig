// Output filter text matching used by the terminal Output view.
const std = @import("std");
const output_services = @import("../../browser/outputServices.zig");
const output = @import("../../../../services/output/common/output.zig");

test "Output filters: include and exclude terms are case insensitive" {
    try std.testing.expect(output_services.matchesOutputFilter(null, "anything"));
    try std.testing.expect(output_services.matchesOutputFilter("error", "Compile ERROR here"));
    try std.testing.expect(!output_services.matchesOutputFilter("error", "Compile warning here"));
    try std.testing.expect(output_services.matchesOutputFilter("error, !trace", "error: bad"));
    try std.testing.expect(!output_services.matchesOutputFilter("error, !trace", "error: trace detail"));
    try std.testing.expect(output_services.matchesOutputFilter(" !debug ,, ", "info line"));
    try std.testing.expect(!output_services.matchesOutputFilter(" !debug ", "debug line"));
}

test "Output filters: log levels hide tagged lines" {
    try std.testing.expect(output_services.matchesOutputFilters(.{}, " [trace] detail"));
    try std.testing.expect(!output_services.matchesOutputFilters(.{ .trace = false }, " [trace] detail"));
    try std.testing.expect(output_services.matchesOutputFilters(.{ .trace = false }, " [info] detail"));
    try std.testing.expect(!output_services.matchesOutputFilters(.{ .warning = false }, " [warning] detail"));
    try std.testing.expect(output_services.matchesOutputFilters(.{}, "plain task output"));
    try std.testing.expectEqual(output_services.OutputLogLevel.warning, output_services.lineLogLevel(" [warning] w").?);
}

test "Output modes: descriptor language selection matches upstream" {
    try std.testing.expectEqualStrings("Log", output.outputLanguageId(.{ .id = "out", .label = "Out" }));
    try std.testing.expectEqualStrings("log", output.outputLanguageId(.{ .id = "log", .label = "Log", .log = true }));
    try std.testing.expectEqualStrings("json", output.outputLanguageId(.{ .id = "custom", .label = "Custom", .language_id = "json", .log = true }));
}

test "Output: log level accessors mirror log channel descriptors" {
    const a = std.testing.allocator;
    const file_service = @import("../../../../../platform/files/common/fileService.zig");
    const FileLoggerService = @import("../../../../../platform/log/common/fileLog.zig").FileLoggerService;
    const log = @import("../../../../../platform/log/common/log.zig");
    var files = file_service.ProviderFileService.init(a);
    defer files.deinit();
    var loggers = FileLoggerService.init(a, std.testing.io, files.interface());
    defer loggers.deinit();
    var service = output_services.OutputService.init(a, std.testing.io, files.interface(), &loggers);
    defer service.deinit();
    try service.attach();
    _ = try service.registerChannel(.{ .id = "plain", .label = "Plain" });
    const resource = try std.Uri.parse("file:///tmp/minecode-output-services-test.log");
    _ = try loggers.registerLogger(resource, .{ .id = "ext-log", .name = "Ext Log", .level = .info });
    const descriptor = service.getChannelDescriptor("ext-log").?;
    try std.testing.expect(service.canSetLogLevel(descriptor));
    try std.testing.expectEqual(log.LogLevel.info, service.getLogLevel(descriptor).?);
    service.setLogLevel(descriptor, .warning);
    try std.testing.expectEqual(log.LogLevel.warning, service.getLogLevel(descriptor).?);
    const plain = service.getChannelDescriptor("plain").?;
    try std.testing.expect(!service.canSetLogLevel(plain));
    try std.testing.expect(service.getLogLevel(plain) == null);
    const telemetry: output.IOutputChannelDescriptor = .{ .id = "telemetry", .label = "Telemetry", .log = true };
    try std.testing.expect(!service.canSetLogLevel(telemetry));
    try std.testing.expect(service.getLogLevel(telemetry) == null);
}
