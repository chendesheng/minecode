// Port of the data model of
// `src/vs/editor/contrib/inlineCompletions/browser/model/typingSpeed.ts`.
//
// The terminal feeds explicit timestamps and effective character counts; it
// does not depend on event-loop observables. Sessions are finalized with the
// same duration/character thresholds and the average is computed over the
// recent five-minute window, expanding to older sessions until there are at
// least 20 characters.
const std = @import("std");

pub const Result = struct {
    average_interval_ms: u64 = 0,
    character_count: usize = 0,
};

const Session = struct {
    start_time: i64,
    end_time: i64,
    character_count: usize,
};

const max_session_gap_ms: i64 = 3_000;
const min_session_duration_ms: i64 = 1_000;
const session_history_limit = 50;
const typing_speed_window_ms: i64 = 300_000;
const min_chars_for_reliable_speed = 20;

pub const TypingInterval = struct {
    sessions: [session_history_limit]Session = undefined,
    session_count: usize = 0,
    current: ?Session = null,
    last_change_time: i64 = 0,

    pub fn record(self: *TypingInterval, now: i64, characters: usize, user_typing: bool) void {
        if (!user_typing) {
            self.finalize();
            return;
        }
        if (self.current != null and now - self.last_change_time > max_session_gap_ms) self.finalize();
        if (self.current == null) self.current = .{ .start_time = now, .end_time = now, .character_count = 0 };
        self.current.?.end_time = now;
        self.current.?.character_count += characters;
        self.last_change_time = now;
    }

    pub fn result(self: *const TypingInterval, now: i64) Result {
        var total_time: i64 = 0;
        var total_chars: usize = 0;
        if (self.current) |session| {
            if (session.end_time - session.start_time >= min_session_duration_ms and session.character_count > 0) {
                total_time += session.end_time - session.start_time;
                total_chars += session.character_count;
            }
        }
        const cutoff = now - typing_speed_window_ms;
        var index: usize = 0;
        while (index < self.session_count and total_chars < min_chars_for_reliable_speed) : (index += 1) {
            const session = self.sessions[index];
            if (session.end_time <= cutoff) continue;
            total_time += session.end_time - session.start_time;
            total_chars += session.character_count;
        }
        if (total_time == 0 or total_chars <= 1) return .{ .average_interval_ms = 0, .character_count = total_chars };
        const intervals: u64 = @max(1, total_chars - 1);
        return .{ .average_interval_ms = @intCast(@divTrunc(total_time, @as(i64, @intCast(intervals)))), .character_count = total_chars };
    }

    pub fn reset(self: *TypingInterval) void {
        self.session_count = 0;
        self.current = null;
        self.last_change_time = 0;
    }

    fn finalize(self: *TypingInterval) void {
        const session = self.current orelse return;
        self.current = null;
        if (session.end_time - session.start_time < min_session_duration_ms or session.character_count == 0) return;
        if (self.session_count == session_history_limit) {
            std.mem.copyForwards(Session, self.sessions[0 .. session_history_limit - 1], self.sessions[1..]);
            self.session_count -= 1;
        }
        self.sessions[self.session_count] = session;
        self.session_count += 1;
    }
};

test "typing interval is empty without a session" {
    var interval = TypingInterval{};
    try std.testing.expectEqual(@as(usize, 0), interval.result(1_000).character_count);
}

test "typing interval averages a reliable session" {
    var interval = TypingInterval{};
    interval.record(0, 10, true);
    interval.record(1_000, 10, true);
    const result = interval.result(1_000);
    try std.testing.expectEqual(@as(usize, 20), result.character_count);
    try std.testing.expectEqual(@as(u64, 52), result.average_interval_ms);
}

test "typing interval starts a new session after a gap" {
    var interval = TypingInterval{};
    interval.record(0, 10, true);
    interval.record(1_000, 5, true);
    interval.record(5_000, 10, true);
    interval.record(6_000, 5, true);
    const result = interval.result(6_000);
    try std.testing.expectEqual(@as(usize, 30), result.character_count);
    try std.testing.expectEqual(@as(u64, 68), result.average_interval_ms);
}

test "typing interval finalizes on non-typing changes" {
    var interval = TypingInterval{};
    interval.record(0, 10, true);
    interval.record(1_000, 10, true);
    interval.record(1_100, 0, false);
    try std.testing.expect(interval.current == null);
    try std.testing.expectEqual(@as(usize, 1), interval.session_count);
}
