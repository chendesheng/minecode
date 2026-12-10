// Port of the msCompile suite in `src/vs/workbench/contrib/tasks/test/common/problemMatcher.test.ts`.
const std = @import("std");
const ProblemMatcher = @import("../../common/problemMatcher.zig").ProblemMatcher;
const Severity = @import("../../../../../platform/markers/common/markers.zig").MarkerSeverity;

test "ProblemPatternRegistry - msCompile: upstream single-line diagnostics" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var matcher = try ProblemMatcher.microsoftCompiler();
    defer matcher.deinit();
    const cases = [_]struct { line: []const u8, code: ?[]const u8, message: []const u8, severity: u32 }{
        .{ .line = "    /workspace/app.cs(5,10): error CS1001: Sample message", .code = "CS1001", .message = "Sample message", .severity = Severity.Error },
        .{ .line = "/workspace/app.cs(3,7): warning : Message without code", .code = null, .message = "Message without code", .severity = Severity.Warning },
        .{ .line = "Main.cs: warning CS0168: The variable 'x' is declared but never used", .code = "CS0168", .message = "The variable 'x' is declared but never used", .severity = Severity.Warning },
        .{ .line = "  1>c:/workspace/app.cs(12): fatal error C1002: Fatal diagnostics", .code = "C1002", .message = "Fatal diagnostics", .severity = Severity.Error },
        .{ .line = "2>/workspace/app.cs(20,5): info INF1001: Informational diagnostics", .code = "INF1001", .message = "Informational diagnostics", .severity = Severity.Info },
        .{ .line = "Main.cs(17,20): subcategory warning CS0168: The variable 'x' is declared but never used", .code = "CS0168", .message = "The variable 'x' is declared but never used", .severity = Severity.Warning },
        .{ .line = "  12>c:/workspace/Main.cs(42,7,43,2): subcategory fatal error CS9999: Complex diagnostics", .code = "CS9999", .message = "Complex diagnostics", .severity = Severity.Error },
    };
    for (cases, 0..) |case, index| {
        const result = (try matcher.match(arena.allocator(), case.line, "/workspace")) orelse return error.MissingMatch;
        try std.testing.expectEqualStrings(case.message, result.marker.message);
        try std.testing.expectEqual(case.severity, result.marker.severity);
        if (case.code) |code| try std.testing.expectEqualStrings(code, result.marker.code.?) else try std.testing.expectEqual(@as(?[]const u8, null), result.marker.code);
        if (index == cases.len - 1) {
            try std.testing.expectEqual(@as(u32, 42), result.marker.start_line_number);
            try std.testing.expectEqual(@as(u32, 7), result.marker.start_column);
            try std.testing.expectEqual(@as(u32, 43), result.marker.end_line_number);
            try std.testing.expectEqual(@as(u32, 2), result.marker.end_column);
        }
    }
    try std.testing.expect((try matcher.match(arena.allocator(), "warning: The variable 'x' is declared but never used", null)) == null);
}
