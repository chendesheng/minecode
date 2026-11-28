// Port of src/vs/workbench/contrib/testing/browser/testResultsView/testResultsSubject.ts.
// Subjects retain the result/task/test identity instead of referencing movable
// item arrays. The terminal content renderer resolves the same raw output range.
const std = @import("std");
const types = @import("../../common/testTypes.zig");
const LiveTestResult = @import("../../common/testResult.zig").LiveTestResult;

pub const TaskSubject = struct { result: *LiveTestResult, task_index: usize };
pub const TestOutputSubject = struct { result: *LiveTestResult, task_index: usize, test_id: []const u8 };
pub const MessageSubject = struct { result: *LiveTestResult, task_index: usize, test_id: []const u8, message_index: usize };

pub const InspectSubject = union(enum) {
    task: TaskSubject,
    test_output: TestOutputSubject,
    message: MessageSubject,

    pub fn output(self: InspectSubject, a: std.mem.Allocator) ![]const u8 {
        switch (self) {
            .task => |subject| return subject.result.tasks.items[subject.task_index].output.items,
            .test_output => |subject| {
                const item = subject.result.items.get(subject.test_id) orelse return "";
                const task = subject.result.tasks.items[subject.task_index];
                var output_bytes: std.ArrayList(u8) = .empty;
                for (item.tasks.items[subject.task_index].messages.items) |message| {
                    if (types.integer(message, "type") != 1) continue;
                    const offset = std.math.cast(usize, types.integer(message, "offset") orelse continue) orelse continue;
                    const length = std.math.cast(usize, types.integer(message, "length") orelse continue) orelse continue;
                    if (offset > task.output.items.len or length > task.output.items.len - offset) continue;
                    try output_bytes.appendSlice(a, task.output.items[offset..][0..length]);
                }
                return output_bytes.toOwnedSlice(a);
            },
            .message => |subject| {
                const item = subject.result.items.get(subject.test_id) orelse return "";
                const message = item.tasks.items[subject.task_index].messages.items[subject.message_index];
                if (types.integer(message, "type") == 1) {
                    const offset = std.math.cast(usize, types.integer(message, "offset") orelse return "") orelse return "";
                    const length = std.math.cast(usize, types.integer(message, "length") orelse return "") orelse return "";
                    const bytes = subject.result.tasks.items[subject.task_index].output.items;
                    if (offset > bytes.len or length > bytes.len - offset) return "";
                    return bytes[offset..][0..length];
                }
                const raw = types.field(message, "message");
                const body = if (raw == .string) raw.string else types.string(raw, "value") orelse "";
                var text: std.ArrayList(u8) = .empty;
                try text.appendSlice(a, body);
                if (types.string(message, "expected")) |expected| {
                    try text.appendSlice(a, "\n\nExpected:\n");
                    try text.appendSlice(a, expected);
                }
                if (types.string(message, "actual")) |actual| {
                    try text.appendSlice(a, "\n\nActual:\n");
                    try text.appendSlice(a, actual);
                }
                const stack = types.field(message, "stackTrace");
                if (stack == .array and stack.array.items.len > 0) {
                    try text.appendSlice(a, "\n\nStack Trace:");
                    for (stack.array.items) |frame| {
                        try text.append(a, '\n');
                        try text.appendSlice(a, types.string(frame, "label") orelse "");
                    }
                }
                return text.toOwnedSlice(a);
            },
        }
    }

    pub fn title(self: InspectSubject) []const u8 {
        return switch (self) {
            .task => |subject| subject.result.tasks.items[subject.task_index].name,
            .test_output => |subject| label(subject.result, subject.test_id),
            .message => |subject| label(subject.result, subject.test_id),
        };
    }
};

pub fn label(result: *LiveTestResult, test_id: []const u8) []const u8 {
    const item = result.items.get(test_id) orelse return test_id;
    return types.string(item.dto, "label") orelse test_id;
}
