// Output filter text matching used by the terminal Output view.
const std = @import("std");
const output_services = @import("../../browser/outputServices.zig");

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
