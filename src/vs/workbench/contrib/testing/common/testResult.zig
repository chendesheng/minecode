// Port of the live result/task/item state ownership in
// src/vs/workbench/contrib/testing/common/testResult.ts.
const std = @import("std");
const types = @import("testTypes.zig");
const test_id = @import("testId.zig");
const Allocator = std.mem.Allocator;
const Value = types.Value;
const State = types.TestResultState;

pub const LiveTestResult = struct {
    arena: std.heap.ArenaAllocator,
    id: []const u8,
    request: Value,
    persist: bool,
    completed_at: ?i64 = null,
    tasks: std.ArrayList(Task) = .empty,
    items: std.StringArrayHashMapUnmanaged(Item) = .empty,
    children: std.StringHashMapUnmanaged(std.ArrayList([]const u8)) = .empty,

    pub const Task = struct {
        id: []const u8,
        name: []const u8,
        controller_id: []const u8,
        running: bool,
        output: std.ArrayList(u8) = .empty,
        other_messages: std.ArrayList(Value) = .empty,
    };

    pub const TaskState = struct {
        state: State = .unset,
        duration: ?i64 = null,
        messages: std.ArrayList(Value) = .empty,
    };

    pub const Item = struct {
        dto: Value,
        id: []const u8,
        tasks: std.ArrayList(TaskState) = .empty,
        own: State = .unset,
        computed: State = .unset,
        own_duration: ?i64 = null,
        duration: ?i64 = null,
        retired: bool = false,
    };

    pub fn init(allocator: Allocator, id: []const u8, request: Value, persist: bool) !LiveTestResult {
        var arena = std.heap.ArenaAllocator.init(allocator);
        errdefer arena.deinit();
        const a = arena.allocator();
        const owned_id = try a.dupe(u8, id);
        const owned_request = try types.clone(a, request);
        return .{ .arena = arena, .id = owned_id, .request = owned_request, .persist = persist };
    }

    pub fn deinit(self: *LiveTestResult) void {
        self.arena.deinit();
    }

    pub fn taskIndex(self: *const LiveTestResult, id: []const u8) ?usize {
        for (self.tasks.items, 0..) |task, index| if (std.mem.eql(u8, task.id, id)) return index;
        return null;
    }

    pub fn addTask(self: *LiveTestResult, dto: Value) !void {
        if (self.completed_at != null) return error.TestRunCompleted;
        const a = self.arena.allocator();
        const id = types.string(dto, "id") orelse return error.InvalidTestRunTask;
        if (self.taskIndex(id) != null) return;
        const task: Task = .{
            .id = try a.dupe(u8, id),
            .name = try a.dupe(u8, types.string(dto, "name") orelse ""),
            .controller_id = try a.dupe(u8, types.string(dto, "ctrlId") orelse ""),
            .running = types.boolean(dto, "running") orelse true,
        };
        try self.tasks.ensureUnusedCapacity(a, 1);
        for (self.items.values()) |*item| try item.tasks.ensureUnusedCapacity(a, 1);
        self.tasks.appendAssumeCapacity(task);
        for (self.items.values()) |*item| item.tasks.appendAssumeCapacity(.{});
    }

    pub fn addTests(self: *LiveTestResult, controller: []const u8, tests: []const Value) !void {
        if (self.completed_at != null) return error.TestRunCompleted;
        const a = self.arena.allocator();
        for (tests) |dto| {
            const raw_id = types.string(dto, "extId") orelse return error.InvalidTestItem;
            if (!std.mem.eql(u8, test_id.root(raw_id), controller)) return error.InvalidTestItem;
            if (self.items.contains(raw_id)) continue;
            const owned = try types.clone(a, dto);
            const id = types.string(owned, "extId").?;
            var item: Item = .{ .dto = owned, .id = id };
            try item.tasks.appendNTimes(a, .{}, self.tasks.items.len);
            try self.items.put(a, id, item);
            if (test_id.parent(id)) |parent| {
                const entry = try self.children.getOrPut(a, parent);
                if (!entry.found_existing) entry.value_ptr.* = .empty;
                try entry.value_ptr.append(a, id);
            }
        }
    }

    pub fn updateState(self: *LiveTestResult, task_id: []const u8, id: []const u8, state: State, duration: ?i64) !void {
        if (self.completed_at != null) return;
        const item = self.items.getPtr(id) orelse return;
        const index = self.taskIndex(task_id) orelse return error.UnknownTestRunTask;
        const task_state = &item.tasks.items[index];
        if (terminalPriority(task_state.state)) |old| {
            if (terminalPriority(state) == null or terminalPriority(state).? < old) return;
        }
        task_state.state = state;
        if (duration) |value| {
            task_state.duration = value;
            item.own_duration = @max(item.own_duration orelse 0, value);
        }
        item.own = .unset;
        for (item.tasks.items) |entry| item.own = maxState(item.own, entry.state);
        self.refreshComputedState(id);
    }

    fn refreshComputedState(self: *LiveTestResult, id: []const u8) void {
        var next: ?[]const u8 = id;
        while (next) |current| : (next = test_id.parent(current)) {
            const item = self.items.getPtr(current) orelse continue;
            var computed = item.own;
            // getComputedState.ts gives a suite's own duration precedence
            // over the sum of timed children, including an explicit zero.
            var duration = item.own_duration;
            if (self.children.get(current)) |kids| {
                for (kids.items) |child_id| {
                    const child = self.items.getPtr(child_id) orelse continue;
                    computed = maxState(computed, child.computed);
                    if (item.own_duration == null) {
                        if (child.duration) |ms| duration = (duration orelse 0) +| ms;
                    }
                }
            }
            const unchanged = computed == item.computed and duration == item.duration;
            item.duration = duration;
            item.computed = computed;
            if (unchanged and !std.mem.eql(u8, current, id)) break;
        }
    }

    pub fn appendMessages(self: *LiveTestResult, task_id: []const u8, id: []const u8, messages: []const Value) !void {
        const item = self.items.getPtr(id) orelse return;
        const index = self.taskIndex(task_id) orelse return error.UnknownTestRunTask;
        const a = self.arena.allocator();
        for (messages) |message| try item.tasks.items[index].messages.append(a, try types.clone(a, message));
    }

    pub fn appendOutput(self: *LiveTestResult, task_id: []const u8, output: []const u8, location: Value, test_ext_id: ?[]const u8) !void {
        const index = self.taskIndex(task_id) orelse return error.UnknownTestRunTask;
        const a = self.arena.allocator();
        const task = &self.tasks.items[index];
        const offset = task.output.items.len;
        try task.output.appendSlice(a, output);
        var message: std.json.ObjectMap = .empty;
        try message.put(a, "type", .{ .integer = 1 }); // TestMessageType.Output
        try message.put(a, "offset", .{ .integer = @intCast(offset) });
        try message.put(a, "length", .{ .integer = @intCast(output.len) });
        try message.put(a, "message", .{ .string = try outputPreview(a, output) });
        if (location != .null) try message.put(a, "location", try types.clone(a, location));
        const value: Value = .{ .object = message };
        if (test_ext_id) |id| {
            if (self.items.getPtr(id)) |item| {
                try item.tasks.items[index].messages.append(a, value);
                return;
            }
        }
        try task.other_messages.append(a, value);
    }

    /// The task keeps raw bytes; only the message's bounded display preview
    /// is converted to valid UTF-8, since the RPC can carry arbitrary bytes.
    fn outputPreview(a: Allocator, output: []const u8) ![]const u8 {
        var preview: std.ArrayList(u8) = .empty;
        const bytes = output[0..@min(output.len, 100)];
        var index: usize = 0;
        while (index < bytes.len) {
            const ch = bytes[index];
            if (ch == 0x1b and index + 1 < bytes.len and bytes[index + 1] == '[') {
                index += 2;
                while (index < bytes.len) {
                    const byte = bytes[index];
                    index += 1;
                    if (byte >= 0x40 and byte <= 0x7e) break;
                }
                continue;
            }
            const length = std.unicode.utf8ByteSequenceLength(ch) catch 0;
            if (length == 0 or index + length > bytes.len or !std.unicode.utf8ValidateSlice(bytes[index..][0..length])) {
                try preview.appendSlice(a, "�");
                index += 1;
                continue;
            }
            try preview.appendSlice(a, bytes[index..][0..length]);
            index += length;
        }
        if (output.len > bytes.len) try preview.appendSlice(a, "…");
        return preview.toOwnedSlice(a);
    }

    pub fn completeTask(self: *LiveTestResult, task_id: []const u8) !void {
        const index = self.taskIndex(task_id) orelse return error.UnknownTestRunTask;
        self.tasks.items[index].running = false;
        for (self.items.values()) |item| {
            const state = item.tasks.items[index].state;
            if (state == .queued or state == .running) try self.updateState(task_id, item.id, .skipped, null);
        }
    }

    pub fn complete(self: *LiveTestResult, timestamp: i64) !void {
        if (self.completed_at != null) return;
        for (self.tasks.items) |task| if (task.running) try self.completeTask(task.id);
        self.completed_at = timestamp;
    }

    pub fn serialize(self: *const LiveTestResult, a: Allocator) !Value {
        var json: std.json.ObjectMap = .empty;
        try json.put(a, "id", .{ .string = self.id });
        try json.put(a, "completedAt", .{ .integer = self.completed_at orelse return error.TestRunNotCompleted });
        try json.put(a, "name", .{ .string = "Test run" });
        try json.put(a, "request", self.request);
        var tasks = std.json.Array.init(a);
        for (self.tasks.items) |task| {
            var entry: std.json.ObjectMap = .empty;
            try entry.put(a, "id", .{ .string = task.id });
            try entry.put(a, "name", .{ .string = task.name });
            try entry.put(a, "ctrlId", .{ .string = task.controller_id });
            try entry.put(a, "hasCoverage", .{ .bool = false });
            try tasks.append(.{ .object = entry });
        }
        try json.put(a, "tasks", .{ .array = tasks });
        var items = std.json.Array.init(a);
        for (self.items.values()) |item| {
            var entry: std.json.ObjectMap = .empty;
            try entry.put(a, "item", item.dto);
            try entry.put(a, "expand", .{ .integer = 0 });
            try entry.put(a, "ownComputedState", .{ .integer = @backingInt(item.own) });
            try entry.put(a, "computedState", .{ .integer = @backingInt(item.computed) });
            var states = std.json.Array.init(a);
            for (item.tasks.items) |state| {
                var value: std.json.ObjectMap = .empty;
                try value.put(a, "state", .{ .integer = @backingInt(state.state) });
                if (state.duration) |duration| try value.put(a, "duration", .{ .integer = duration });
                var messages = std.json.Array.init(a);
                try messages.appendSlice(state.messages.items);
                try value.put(a, "messages", .{ .array = messages });
                try states.append(.{ .object = value });
            }
            try entry.put(a, "tasks", .{ .array = states });
            try items.append(.{ .object = entry });
        }
        try json.put(a, "items", .{ .array = items });
        return .{ .object = json };
    }
};

fn terminalPriority(state: State) ?u8 {
    return switch (state) {
        .passed => 0,
        .skipped => 1,
        .failed => 2,
        .errored => 3,
        else => null,
    };
}

fn maxState(left: State, right: State) State {
    return if (priority(left) >= priority(right)) left else right;
}

pub fn priority(state: State) i32 {
    const priorities = [_]i32{ 0, 3, 6, 2, 4, 1, 5 };
    return priorities[@backingInt(state)];
}

test "LiveTestResult preserves terminal state priority, computes ancestors and completes unfinished tests" {
    var run = try LiveTestResult.init(std.testing.allocator, "run", .null, true);
    defer run.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try run.addTask(try std.json.parseFromSliceLeaky(Value, a,
        \\{"id":"task","ctrlId":"fixture","running":true}
    , .{}));
    const items = try std.json.parseFromSliceLeaky(Value, a,
        \\[{"extId":"fixture","label":"Fixture"},{"extId":"fixture\u0000a","label":"A"},{"extId":"fixture\u0000b","label":"B"}]
    , .{});
    try run.addTests("fixture", items.array.items);
    try run.updateState("task", "fixture\x00a", .failed, 12);
    try run.updateState("task", "fixture\x00a", .passed, 0);
    try run.updateState("task", "fixture\x00b", .running, null);
    try std.testing.expectEqual(State.running, run.items.get("fixture").?.computed);
    try std.testing.expectEqual(12, run.items.get("fixture").?.duration.?);
    try run.updateState("task", "fixture\x00b", .running, 5);
    try std.testing.expectEqual(17, run.items.get("fixture").?.duration.?);
    try run.updateState("task", "fixture", .unset, 0);
    try std.testing.expectEqual(0, run.items.get("fixture").?.duration.?);
    try run.complete(100);
    try std.testing.expectEqual(State.failed, run.items.get("fixture").?.computed);
    try std.testing.expectEqual(State.failed, run.items.get("fixture\x00a").?.tasks.items[0].state);
    try std.testing.expectEqual(State.skipped, run.items.get("fixture\x00b").?.tasks.items[0].state);
    const serialized = try run.serialize(a);
    try std.testing.expectEqual(@as(i64, 100), types.integer(serialized, "completedAt").?);
}

test "LiveTestResult keeps test-scoped output offsets and binary task output" {
    const a = std.testing.allocator;
    var run = try LiveTestResult.init(a, "run", .null, true);
    defer run.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const scratch = arena.allocator();
    const task = try std.json.parseFromSliceLeaky(Value, scratch, "{\"id\":\"task\"}", .{});
    try run.addTask(task);
    const items = try std.json.parseFromSliceLeaky(Value, scratch, "[{\"extId\":\"fixture\",\"label\":\"Fixture\"}]", .{});
    try run.addTests("fixture", items.array.items);
    try run.appendOutput("task", "first\n", .null, null);
    try run.appendOutput("task", "\x1b[31merror\xff", .null, "fixture");
    const output = run.tasks.items[0].output.items;
    try std.testing.expectEqualStrings("first\n\x1b[31merror\xff", output);
    const message = run.items.get("fixture").?.tasks.items[0].messages.items[0];
    try std.testing.expectEqual(@as(i64, 6), types.integer(message, "offset").?);
    try std.testing.expectEqual(@as(i64, 11), types.integer(message, "length").?);
    try std.testing.expectEqualStrings("error�", types.string(message, "message").?);
    try std.testing.expectEqual(@as(usize, 1), run.tasks.items[0].other_messages.items.len);
}
