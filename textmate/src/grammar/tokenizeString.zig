// Port of `vscode-textmate/src/grammar/tokenizeString.ts`
// (microsoft/vscode-textmate v9.3.2).
//
// All positions are UTF-16 code units. Capture slices returned by an
// `OnigScanner` are owned and freed as soon as a rule has consumed them.
const std = @import("std");
const grammar = @import("grammar.zig");
const onigLib = @import("../onigLib.zig");
const rule = @import("../rule.zig");
const theme = @import("../theme.zig");
const Allocator = std.mem.Allocator;
const CaptureIndex = onigLib.CaptureIndex;
const OnigString = onigLib.OnigString;
const RuleId = rule.RuleId;

pub const TokenizeStringResult = struct {
    stack: *grammar.StateStackImpl,
    stopped_early: bool,
};

pub const MatchMeta = struct {
    matched_rule_id: RuleId,
    priority_match: bool = false,
};

fn nowMillis(io: std.Io) i64 {
    return std.Io.Timestamp.now(io, .real).toMilliseconds();
}

pub fn tokenizeString(
    g: *grammar.Grammar,
    io: std.Io,
    line_text: *OnigString,
    is_first_line_arg: bool,
    line_pos_arg: usize,
    stack_arg: *grammar.StateStackImpl,
    token_handler: *grammar.TokenHandler,
    check_while_conditions: bool,
    time_limit: i64,
) anyerror!TokenizeStringResult {
    const allocator = g.line_arena.allocator();
    const line_length = line_text.utf16_len;

    var stack = stack_arg;
    var line_pos = line_pos_arg;
    var is_first_line = is_first_line_arg;
    var anchor_position: ?usize = null;

    if (check_while_conditions) {
        const while_result = try checkWhileConditions(g, io, line_text, is_first_line, line_pos, stack, token_handler);
        stack = while_result.stack;
        line_pos = while_result.line_pos;
        is_first_line = while_result.is_first_line;
        anchor_position = while_result.anchor_position;
    }

    const start_time = if (time_limit != 0) nowMillis(io) else 0;
    var step: u32 = 0;
    var capture_buf = onigLib.CaptureBuffer{};
    defer capture_buf.deinit(g.onig.allocator);

    while (true) {
        if (g.isCanceled()) return error.Canceled;
        if (time_limit != 0 and (step & 15) == 15 and nowMillis(io) - start_time > time_limit) {
            return .{ .stack = stack, .stopped_early = true };
        }
        step +%= 1;

        const maybe_result = try matchRuleOrInjections(g, line_text, is_first_line, line_pos, stack, anchor_position, &capture_buf);
        if (maybe_result == null) {
            token_handler.handle(stack.content_name_scopes_list, line_length);
            return .{ .stack = stack, .stopped_early = false };
        }
        const result = maybe_result.?;
        const capture_indices = capture_buf.slice;
        if (capture_indices.len == 0) {
            token_handler.handle(stack.content_name_scopes_list, line_length);
            return .{ .stack = stack, .stopped_early = false };
        }

        const has_advanced = capture_indices[0].end > line_pos;
        if (result.matched_rule_id == rule.endRuleId) {
            const popped_rule = stack.getRule(g);
            const end_captures = switch (popped_rule.*) {
                .begin_end => |*value| value.end_captures,
                else => &.{},
            };

            token_handler.handle(stack.content_name_scopes_list, capture_indices[0].start);
            const name_scopes = stack.name_scopes_list orelse stack.content_name_scopes_list.?;
            var popped_copy = stack.*;
            const capture_stack: *grammar.StateStackImpl = if (stack.content_name_scopes_list == name_scopes)
                stack
            else blk: {
                popped_copy.content_name_scopes_list = name_scopes;
                popped_copy.persistent = false;
                break :blk &popped_copy;
            };
            try handleCaptures(g, io, line_text, is_first_line, capture_stack, token_handler, end_captures, capture_indices);
            token_handler.handle(capture_stack.content_name_scopes_list, capture_indices[0].end);

            const popped = stack;
            stack = stack.parent orelse stack;
            anchor_position = if (popped.getAnchorPos() < 0) null else @intCast(popped.getAnchorPos());

            if (!has_advanced and popped.getEnterPos() == @as(i32, @intCast(line_pos))) {
                stack = if (capture_stack == &popped_copy)
                    try popped.withContentNameScopesList(allocator, name_scopes)
                else
                    popped;
                token_handler.handle(stack.content_name_scopes_list, line_length);
                return .{ .stack = stack, .stopped_early = false };
            }
        } else {
            const matched_rule = g.getRule(result.matched_rule_id);
            token_handler.handle(stack.content_name_scopes_list, capture_indices[0].start);

            const before_push = stack;
            const scope_name = try matched_rule.getName(allocator, line_text, capture_indices);
            const name_scopes_list = try stack.content_name_scopes_list.?.pushAttributedFlags(allocator, g, scope_name, matched_rule.base().name_is_capturing);
            const anchor_i32: i32 = if (anchor_position) |anchor| @intCast(anchor) else -1;

            switch (matched_rule.*) {
                .match => |*matching_rule| {
                    if (matching_rule.captures.len > 0) {
                        var match_stack = grammar.StateStackImpl{
                            .parent = before_push,
                            .rule_id = result.matched_rule_id,
                            .enter_pos = @intCast(line_pos),
                            .anchor_pos = anchor_i32,
                            .begin_rule_captured_eol = capture_indices[0].end == line_length,
                            .end_rule = null,
                            .name_scopes_list = name_scopes_list,
                            .content_name_scopes_list = name_scopes_list,
                            .depth = before_push.depth + 1,
                            .persistent = false,
                        };
                        try handleCaptures(g, io, line_text, is_first_line, &match_stack, token_handler, matching_rule.captures, capture_indices);
                    }
                    token_handler.handle(name_scopes_list, capture_indices[0].end);

                    if (!has_advanced) {
                        stack = before_push.safePop();
                        token_handler.handle(stack.content_name_scopes_list, line_length);
                        return .{ .stack = stack, .stopped_early = false };
                    }
                },
                .begin_end => |*pushed_rule| {
                    stack = try before_push.push(
                        allocator,
                        result.matched_rule_id,
                        @intCast(line_pos),
                        anchor_i32,
                        capture_indices[0].end == line_length,
                        null,
                        name_scopes_list,
                        name_scopes_list,
                    );
                    try handleCaptures(g, io, line_text, is_first_line, stack, token_handler, pushed_rule.begin_captures, capture_indices);
                    token_handler.handle(stack.content_name_scopes_list, capture_indices[0].end);
                    anchor_position = capture_indices[0].end;

                    const content_name = try rule.beginEndGetContentName(pushed_rule, allocator, line_text, capture_indices);
                    const content_name_scopes_list = try name_scopes_list.pushAttributedFlags(allocator, g, content_name, pushed_rule.base.content_name_is_capturing);
                    // `stack` was freshly allocated in `line_arena` above and has no external aliases.
                    stack.content_name_scopes_list = content_name_scopes_list;

                    if (pushed_rule.end_has_back_references) {
                        const end_rule = try rule.beginEndGetEndWithResolvedBackReferences(pushed_rule, allocator, line_text, capture_indices);
                        stack.end_rule = end_rule;
                    }

                    if (!has_advanced and before_push.hasSameRuleAs(stack)) {
                        stack = stack.parent orelse stack;
                        token_handler.handle(stack.content_name_scopes_list, line_length);
                        return .{ .stack = stack, .stopped_early = false };
                    }
                },
                .begin_while => |*pushed_rule| {
                    stack = try before_push.push(
                        allocator,
                        result.matched_rule_id,
                        @intCast(line_pos),
                        anchor_i32,
                        capture_indices[0].end == line_length,
                        null,
                        name_scopes_list,
                        name_scopes_list,
                    );
                    stack.has_begin_while = true;
                    try handleCaptures(g, io, line_text, is_first_line, stack, token_handler, pushed_rule.begin_captures, capture_indices);
                    token_handler.handle(stack.content_name_scopes_list, capture_indices[0].end);
                    anchor_position = capture_indices[0].end;

                    const content_name = try rule.beginWhileGetContentName(pushed_rule, allocator, line_text, capture_indices);
                    const content_name_scopes_list = try name_scopes_list.pushAttributedFlags(allocator, g, content_name, pushed_rule.base.content_name_is_capturing);
                    stack.content_name_scopes_list = content_name_scopes_list;

                    if (pushed_rule.while_has_back_references) {
                        const while_source = try rule.beginWhileGetWhileWithResolvedBackReferences(pushed_rule, allocator, line_text, capture_indices);
                        stack.end_rule = while_source;
                    }

                    if (!has_advanced and before_push.hasSameRuleAs(stack)) {
                        stack = stack.parent orelse stack;
                        token_handler.handle(stack.content_name_scopes_list, line_length);
                        return .{ .stack = stack, .stopped_early = false };
                    }
                },
                else => unreachable,
            }
        }

        if (capture_indices[0].end > line_pos) {
            line_pos = capture_indices[0].end;
            is_first_line = false;
        }
    }
}

const WhileCheckResult = struct {
    stack: *grammar.StateStackImpl,
    line_pos: usize,
    anchor_position: ?usize,
    is_first_line: bool,
};

const WhileRuleEntry = struct {
    stack: *grammar.StateStackImpl,
    rule_value: *rule.BeginWhileRule,
};

fn checkWhileConditions(
    g: *grammar.Grammar,
    io: std.Io,
    line_text: *OnigString,
    is_first_line_arg: bool,
    line_pos_arg: usize,
    stack_arg: *grammar.StateStackImpl,
    token_handler: *grammar.TokenHandler,
) anyerror!WhileCheckResult {
    var stack = stack_arg;
    var line_pos = line_pos_arg;
    var is_first_line = is_first_line_arg;
    var anchor_position: ?usize = if (stack.begin_rule_captured_eol) 0 else null;

    if (!stack.has_begin_while) {
        return .{
            .stack = stack,
            .line_pos = line_pos,
            .anchor_position = anchor_position,
            .is_first_line = is_first_line,
        };
    }

    var inline_while_rules: [8]WhileRuleEntry = undefined;
    var inline_count: usize = 0;
    var overflow_while_rules: std.ArrayList(WhileRuleEntry) = .empty;
    const overflow_alloc = g.line_arena.allocator();

    var node: ?*grammar.StateStackImpl = stack;
    while (node) |current| : (node = current.pop()) {
        const current_rule = current.getRule(g);
        if (current_rule.* == .begin_while) {
            const entry = WhileRuleEntry{ .stack = current, .rule_value = &current_rule.begin_while };
            if (inline_count < inline_while_rules.len) {
                inline_while_rules[inline_count] = entry;
                inline_count += 1;
            } else {
                try overflow_while_rules.append(overflow_alloc, entry);
            }
        }
    }

    if (inline_count == 0) {
        return .{
            .stack = stack,
            .line_pos = line_pos,
            .anchor_position = anchor_position,
            .is_first_line = is_first_line,
        };
    }

    var capture_buf = onigLib.CaptureBuffer{};
    defer capture_buf.deinit(g.onig.allocator);

    while (inline_count > 0 or overflow_while_rules.items.len > 0) {
        const while_rule = if (overflow_while_rules.items.len > 0)
            overflow_while_rules.pop().?
        else blk: {
            inline_count -= 1;
            break :blk inline_while_rules[inline_count];
        };

        const rule_scanner = try rule.beginWhileCompileWhileAG(
            while_rule.rule_value,
            g.ruleRegistry(),
            while_rule.stack.end_rule,
            is_first_line,
            line_pos == (anchor_position orelse std.math.maxInt(usize)),
        );
        const maybe_rule_id = try rule_scanner.findNextMatchSyncInto(line_text, line_pos, onigLib.FindOption.none, &capture_buf);
        if (maybe_rule_id) |matched_rule_id| {
            if (matched_rule_id != rule.whileRuleId) {
                stack = while_rule.stack.pop() orelse while_rule.stack;
                break;
            }
            if (capture_buf.slice.len > 0) {
                const captures = capture_buf.slice;
                token_handler.handle(while_rule.stack.content_name_scopes_list, captures[0].start);
                try handleCaptures(g, io, line_text, is_first_line, while_rule.stack, token_handler, while_rule.rule_value.while_captures, captures);
                token_handler.handle(while_rule.stack.content_name_scopes_list, captures[0].end);
                anchor_position = captures[0].end;
                if (captures[0].end > line_pos) {
                    line_pos = captures[0].end;
                    is_first_line = false;
                }
            }
        } else {
            stack = while_rule.stack.pop() orelse while_rule.stack;
            break;
        }
    }

    return .{
        .stack = stack,
        .line_pos = line_pos,
        .anchor_position = anchor_position,
        .is_first_line = is_first_line,
    };
}

fn matchRuleOrInjections(
    g: *grammar.Grammar,
    line_text: *OnigString,
    is_first_line: bool,
    line_pos: usize,
    stack: *grammar.StateStackImpl,
    anchor_position: ?usize,
    out_captures: *onigLib.CaptureBuffer,
) anyerror!?MatchMeta {
    const match_result = try matchRule(g, line_text, is_first_line, line_pos, stack, anchor_position, out_captures);

    const injections = try g.getInjections();
    if (injections.len == 0) return match_result;

    var inj_captures = onigLib.CaptureBuffer{};
    defer inj_captures.deinit(g.onig.allocator);
    const injection_result = try matchInjections(injections, g, line_text, is_first_line, line_pos, stack, anchor_position, &inj_captures);
    if (injection_result == null) return match_result;
    if (match_result == null) {
        try out_captures.copyFrom(g.onig.allocator, inj_captures.slice);
        return injection_result;
    }

    const match_score = out_captures.slice[0].start;
    const injection_score = inj_captures.slice[0].start;
    if (injection_score < match_score or (injection_result.?.priority_match and injection_score == match_score)) {
        try out_captures.copyFrom(g.onig.allocator, inj_captures.slice);
        return injection_result;
    }
    return match_result;
}

fn matchRule(
    g: *grammar.Grammar,
    line_text: *OnigString,
    is_first_line: bool,
    line_pos: usize,
    stack: *grammar.StateStackImpl,
    anchor_position: ?usize,
    out_captures: *onigLib.CaptureBuffer,
) anyerror!?MatchMeta {
    const current_rule = stack.getRule(g);
    const registry = g.ruleRegistry();
    const scanner = try current_rule.compileAG(registry, stack.end_rule, is_first_line, line_pos == (anchor_position orelse std.math.maxInt(usize)));
    const maybe_rule_id = try scanner.findNextMatchSyncInto(line_text, line_pos, onigLib.FindOption.none, out_captures);
    if (maybe_rule_id) |rule_id| {
        return .{ .matched_rule_id = rule_id };
    }
    return null;
}

fn matchInjections(
    injections: []grammar.Injection,
    g: *grammar.Grammar,
    line_text: *OnigString,
    is_first_line: bool,
    line_pos: usize,
    stack: *grammar.StateStackImpl,
    anchor_position: ?usize,
    out_captures: *onigLib.CaptureBuffer,
) anyerror!?MatchMeta {
    var best_rating: usize = std.math.maxInt(usize);
    var has_best = false;
    var best_rule_id: RuleId = 0;
    var best_priority: i8 = 0;

    var cand_captures = onigLib.CaptureBuffer{};
    defer cand_captures.deinit(g.onig.allocator);

    const scopes_list = stack.content_name_scopes_list.?;
    var inline_scopes: [32][]const u8 = undefined;
    const scopes: []const []const u8 = if (scopes_list.scope_path.depth <= inline_scopes.len)
        scopes_list.fillScopeNames(&inline_scopes)
    else
        try scopes_list.getScopeNamesAlloc(g.line_arena.allocator());
    for (injections) |injection| {
        if (!injection.matcher.evaluate(grammar.nameMatcherForScopes, scopes)) continue;
        const injection_rule = g.getRule(injection.rule_id);
        const scanner = try injection_rule.compileAG(g.ruleRegistry(), null, is_first_line, line_pos == (anchor_position orelse std.math.maxInt(usize)));
        const maybe_rule_id = try scanner.findNextMatchSyncInto(line_text, line_pos, onigLib.FindOption.none, &cand_captures);
        if (maybe_rule_id == null) continue;

        const rating = cand_captures.slice[0].start;
        if (rating >= best_rating) continue;

        try out_captures.copyFrom(g.onig.allocator, cand_captures.slice);
        has_best = true;
        best_rating = rating;
        best_rule_id = maybe_rule_id.?;
        best_priority = injection.priority;

        if (best_rating == line_pos) break;
    }

    if (has_best) {
        return .{
            .priority_match = best_priority == -1,
            .matched_rule_id = best_rule_id,
        };
    }
    return null;
}

const LocalStackElement = struct {
    scopes: *grammar.AttributedScopeStack,
    end_pos: usize,
};

fn handleCaptures(
    g: *grammar.Grammar,
    io: std.Io,
    line_text: *OnigString,
    is_first_line: bool,
    stack: *grammar.StateStackImpl,
    token_handler: *grammar.TokenHandler,
    captures: []const ?*rule.CaptureRule,
    capture_indices: []CaptureIndex,
) anyerror!void {
    if (captures.len == 0) return;

    const allocator = g.line_arena.allocator();
    const len = @min(captures.len, capture_indices.len);
    var inline_stack: [16]LocalStackElement = undefined;
    var inline_len: usize = 0;
    var overflow_stack: std.ArrayList(LocalStackElement) = .empty;
    const max_end = capture_indices[0].end;

    var i: usize = 0;
    while (i < len) : (i += 1) {
        const capture_rule = captures[i] orelse continue;
        const capture_index = capture_indices[i];
        if (capture_index.length == 0) continue;
        if (capture_index.start > max_end) break;

        while (true) {
            const top: LocalStackElement = if (overflow_stack.items.len > 0)
                overflow_stack.items[overflow_stack.items.len - 1]
            else if (inline_len > 0)
                inline_stack[inline_len - 1]
            else
                break;
            if (top.end_pos > capture_index.start) break;
            if (overflow_stack.items.len > 0) {
                _ = overflow_stack.pop();
            } else {
                inline_len -= 1;
            }
            token_handler.handle(top.scopes, top.end_pos);
        }

        if (overflow_stack.items.len > 0) {
            token_handler.handle(overflow_stack.items[overflow_stack.items.len - 1].scopes, capture_index.start);
        } else if (inline_len > 0) {
            token_handler.handle(inline_stack[inline_len - 1].scopes, capture_index.start);
        } else {
            token_handler.handle(stack.content_name_scopes_list, capture_index.start);
        }

        if (capture_rule.retokenize_captured_with_rule_id != 0) {
            const scope_name = try rule.getNameForBase(allocator, &capture_rule.base, line_text, capture_indices);
            const name_scopes_list = try stack.content_name_scopes_list.?.pushAttributedFlags(allocator, g, scope_name, capture_rule.base.name_is_capturing);
            const content_name = try rule.getContentNameForBase(allocator, &capture_rule.base, line_text, capture_indices);
            const content_name_scopes_list = try name_scopes_list.pushAttributedFlags(allocator, g, content_name, capture_rule.base.content_name_is_capturing);

            var stack_clone = grammar.StateStackImpl{
                .parent = stack,
                .rule_id = capture_rule.retokenize_captured_with_rule_id,
                .enter_pos = @intCast(capture_index.start),
                .anchor_pos = -1,
                .begin_rule_captured_eol = false,
                .end_rule = null,
                .name_scopes_list = name_scopes_list,
                .content_name_scopes_list = content_name_scopes_list,
                .depth = stack.depth + 1,
                .persistent = false,
            };
            if (g.onig.isDefaultLib()) {
                var sub_string = line_text.prefixUtf16(capture_index.end, g.nextOnigStringId());
                _ = try tokenizeString(
                    g,
                    io,
                    &sub_string,
                    is_first_line and capture_index.start == 0,
                    capture_index.start,
                    &stack_clone,
                    token_handler,
                    false,
                    0,
                );
            } else {
                const sub_string = try g.createOnigString(line_text.sliceUtf16(0, capture_index.end));
                defer sub_string.deinit();
                _ = try tokenizeString(
                    g,
                    io,
                    sub_string,
                    is_first_line and capture_index.start == 0,
                    capture_index.start,
                    &stack_clone,
                    token_handler,
                    false,
                    0,
                );
            }
            continue;
        }

        const capture_scope_name = try rule.getNameForBase(allocator, &capture_rule.base, line_text, capture_indices);
        if (capture_scope_name) |scope_name| {
            const base = if (overflow_stack.items.len > 0)
                overflow_stack.items[overflow_stack.items.len - 1].scopes
            else if (inline_len > 0)
                inline_stack[inline_len - 1].scopes
            else
                stack.content_name_scopes_list.?;
            const capture_scopes = try base.pushAttributedFlags(allocator, g, scope_name, capture_rule.base.name_is_capturing);
            const element = LocalStackElement{ .scopes = capture_scopes, .end_pos = capture_index.end };
            if (overflow_stack.items.len == 0 and inline_len < inline_stack.len) {
                inline_stack[inline_len] = element;
                inline_len += 1;
            } else {
                try overflow_stack.append(allocator, element);
            }
        }
    }

    while (overflow_stack.items.len > 0) {
        const element = overflow_stack.pop().?;
        token_handler.handle(element.scopes, element.end_pos);
    }
    while (inline_len > 0) {
        inline_len -= 1;
        token_handler.handle(inline_stack[inline_len].scopes, inline_stack[inline_len].end_pos);
    }
}
