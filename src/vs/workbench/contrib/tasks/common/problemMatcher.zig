// Port of `src/vs/workbench/contrib/tasks/common/problemMatcher.ts`.
// The registry currently provides the built-in single-line msCompile matcher;
// declarative custom, multiline and watching problem matchers remain separate.
const std = @import("std");
const RegExp = @import("../../../../../support/regexp.zig").RegExp;
const markers = @import("../../../../platform/markers/common/markers.zig");

pub const ProblemMatcher = struct {
    owner: []const u8,
    source: []const u8,
    regexp: RegExp,

    pub fn microsoftCompiler() !ProblemMatcher {
        return .{
            .owner = "msCompile",
            .source = "cpp",
            .regexp = try RegExp.init("^\\s*(?:\\s*\\d+>)?(\\S.*?)(?:\\((\\d+|\\d+,\\d+|\\d+,\\d+,\\d+,\\d+)\\))?\\s*:\\s+(?:(\\S+)\\s+)?((?:fatal +)?error|warning|info)\\s+(\\w+\\d+)?\\s*:\\s*(.*)$", .{}),
        };
    }

    pub fn deinit(self: *ProblemMatcher) void {
        self.regexp.deinit();
    }

    pub fn match(self: *const ProblemMatcher, a: std.mem.Allocator, line: []const u8) !?markers.ResourceMarker {
        const matched = self.regexp.search(line) orelse return null;
        defer matched.deinit();
        const filename = matched.groupNOrNull(1) orelse return null;
        const location = matched.groupNOrNull(2);
        var parts = std.mem.splitScalar(u8, location orelse "0", ',');
        const start_line = std.fmt.parseInt(u32, parts.next() orelse return null, 10) catch return null;
        const column = if (parts.next()) |part| std.fmt.parseInt(u32, part, 10) catch return null else null;
        const end_line = if (parts.next()) |part| std.fmt.parseInt(u32, part, 10) catch return null else start_line;
        const end_column = if (parts.next()) |part| std.fmt.parseInt(u32, part, 10) catch return null else if (location == null) 0 else column orelse std.math.maxInt(i32);
        const severity = matched.groupN(4);
        const message = matched.groupN(6);
        if (message.len == 0) return null;
        // msCompile is registered with Absolute fileLocation. Preserve the
        // native file path in the shared markers.Resource representation.
        const path = if (std.fs.path.isAbsolute(filename)) try std.fs.path.resolve(a, &.{filename}) else try std.fs.path.resolve(a, &.{ std.fs.path.sep_str, filename });
        return .{
            .resource = .{ .scheme = "file", .path = path },
            .marker = .{
                .source = self.source,
                .message = try a.dupe(u8, message),
                .code = if (matched.groupNOrNull(5)) |code| try a.dupe(u8, code) else null,
                .severity = if (std.mem.eql(u8, severity, "warning")) markers.MarkerSeverity.Warning else if (std.mem.eql(u8, severity, "info")) markers.MarkerSeverity.Info else markers.MarkerSeverity.Error,
                .start_line_number = start_line,
                .start_column = if (location == null) 0 else column orelse 1,
                .end_line_number = end_line,
                .end_column = end_column,
            },
        };
    }
};
