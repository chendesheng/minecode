// Port of jschardet 3.1.4 sbcsgroupprober, sbcharsetprober,
// hebrewprober and latin1prober. LGPL-2.1-or-later.
const std = @import("std");
const tables = @import("tables.zig");
const Result = @import("index.zig").Result;

fn number(n: usize) f64 {
    return @floatFromInt(n);
}

fn hebrewName(bytes: []const u8, difference: f64) []const u8 {
    var distance: isize = 0;
    var before: u8 = ' ';
    var prev: u8 = ' ';
    for (bytes) |b| {
        const cur = if (b < 128) ' ' else b;
        if (cur == ' ' and prev == ' ') continue;
        const final = std.mem.indexOfScalar(u8, "\xea\xed\xef\xf3\xf5", prev) != null;
        if (cur == ' ' and before != ' ') {
            if (final) distance += 1 else if (std.mem.indexOfScalar(u8, "\xeb\xee\xf0\xf4", prev) != null) distance -= 1;
        } else if (cur != ' ' and before == ' ' and final) distance -= 1;
        before = prev;
        prev = cur;
    }
    const visual = if (@abs(distance) >= 5 or @abs(difference) <= 0.01) distance < 0 else difference < 0;
    return if (visual) "ISO-8859-8" else "windows-1255";
}

pub fn probe(bytes: []const u8) ?Result {
    var best: ?Result = null;
    var logical: f64 = 0;
    var visual: f64 = 0;
    for (tables.single) |m| {
        var prev: usize = 255;
        var total: usize = 0;
        var frequent: usize = 0;
        var sequences: usize = 0;
        var positive: usize = 0;
        var in_word = false;
        for (bytes) |byte| {
            const filter = !m.english and std.ascii.isAlphabetic(byte);
            if (filter and in_word) continue;
            in_word = filter;
            const current: usize = m.order[if (filter) ' ' else byte];
            if (current < 250) total += 1;
            if (current < 64) {
                frequent += 1;
                if (prev < 64) {
                    sequences += 1;
                    const index = if (m.reversed) current * 64 + prev else prev * 64 + current;
                    if (m.matrix[index] == 3) positive += 1;
                }
            }
            prev = current;
        }
        var score: f64 = 0.01;
        if (sequences > 0) {
            score = number(positive) / number(sequences) / m.ratio * (number(frequent) / number(total));
            if (score >= 1) score = 0.99;
        }
        if (m.reversed) visual = score else logical = score;
        if (sequences > 1024 and score < 0.05) continue;
        if (score > 0 and (best == null or score > best.?.confidence)) best = .{ .encoding = m.name, .confidence = score };
    }
    if (best) |*result| {
        if (std.mem.eql(u8, result.encoding, "windows-1255")) result.encoding = hebrewName(bytes, logical - visual);
    }
    return best;
}

const Latin1 = struct {
    last: usize = 1,
    counts: [4]usize = @splat(0),

    fn feed(self: *Latin1, bytes: []const u8) bool {
        for (bytes) |byte| {
            const class = tables.latin_classes[byte];
            const freq = tables.latin_matrix[self.last * 8 + class];
            if (freq == 0) return false;
            self.counts[freq] += 1;
            self.last = class;
        }
        return true;
    }
};

pub fn latin1(bytes: []const u8) f64 {
    // removeXmlTags preserves PHP tags. Feed runs directly to the model.
    var state: Latin1 = .{};
    var start: usize = 0;
    var in_tag = false;
    for (bytes, 0..) |b, i| {
        if (b == '>' and (i == 0 or bytes[i - 1] != '?')) {
            start = i + 1;
            in_tag = false;
        } else if (b == '<' and (i + 1 == bytes.len or bytes[i + 1] != '?')) {
            if (i > start and !in_tag and (!state.feed(bytes[start..i]) or !state.feed(" "))) return 0.01;
            in_tag = true;
        }
    }
    if (!in_tag and !state.feed(bytes[start..])) return 0.01;
    const c = state.counts;
    const total = number(c[1] + c[2] + c[3]);
    if (total == 0) return 0;
    return @max(0, number(c[3]) / total - number(c[1]) * 20 / total) * 0.95;
}
