// Port of `vscode-textmate/src/diffStateStacks.ts`
// (microsoft/vscode-textmate v9.3.2).
const std = @import("std");
const grammar = @import("grammar/grammar.zig");
const Allocator = std.mem.Allocator;

pub const StackDiff = struct {
    pops: usize,
    new_frames: []grammar.StateStackFrame,

    pub fn deinit(self: *StackDiff, allocator: Allocator) void {
        for (self.new_frames) |frame| {
            for (frame.name_scopes_list) |scope_frame| allocator.free(scope_frame.scope_names);
            for (frame.content_name_scopes_list) |scope_frame| allocator.free(scope_frame.scope_names);
            allocator.free(frame.name_scopes_list);
            allocator.free(frame.content_name_scopes_list);
        }
        allocator.free(self.new_frames);
    }
};

pub fn diffStateStacksRefEq(
    allocator: Allocator,
    first: *grammar.StateStackImpl,
    second: *grammar.StateStackImpl,
) !StackDiff {
    var pops: usize = 0;
    var push_count: usize = 0;

    var cur_first: ?*grammar.StateStackImpl = first;
    var cur_second: ?*grammar.StateStackImpl = second;

    while (cur_first != cur_second) {
        if (cur_first != null and (cur_second == null or cur_first.?.depth >= cur_second.?.depth)) {
            pops += 1;
            cur_first = cur_first.?.parent;
        } else {
            push_count += 1;
            cur_second = cur_second.?.parent;
        }
    }

    if (push_count == 0) {
        return .{ .pops = pops, .new_frames = &.{} };
    }

    const new_frames = try allocator.alloc(grammar.StateStackFrame, push_count);
    var filled: usize = 0;
    errdefer {
        for (new_frames[push_count - filled ..]) |frame| {
            for (frame.name_scopes_list) |scope_frame| allocator.free(scope_frame.scope_names);
            for (frame.content_name_scopes_list) |scope_frame| allocator.free(scope_frame.scope_names);
            allocator.free(frame.name_scopes_list);
            allocator.free(frame.content_name_scopes_list);
        }
        allocator.free(new_frames);
    }

    var node: ?*grammar.StateStackImpl = second;
    var idx: usize = push_count;
    while (idx > 0) {
        idx -= 1;
        new_frames[idx] = try node.?.toStateStackFrame(allocator);
        filled += 1;
        node = node.?.parent;
    }

    return .{ .pops = pops, .new_frames = new_frames };
}

pub fn applyStateStackDiff(
    allocator: Allocator,
    stack: ?*grammar.StateStackImpl,
    diff: StackDiff,
) !?*grammar.StateStackImpl {
    var current = stack;
    var i: usize = 0;
    while (i < diff.pops) : (i += 1) {
        current = current.?.parent;
    }
    for (diff.new_frames) |frame| {
        current = try grammar.StateStackImpl.pushFrame(allocator, current, frame);
    }
    return current;
}
