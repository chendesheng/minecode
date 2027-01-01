// Port of jschardet 3.1.4 codingstatemachine, escprober, mbcsgroupprober,
// utf8prober, chardistribution and jpcntx. LGPL-2.1-or-later.
const tables = @import("tables.zig");
const Result = @import("index.zig").Result;
const Kind = enum { utf8, sjis, eucjp, gb2312, euckr, big5, euctw };

fn number(n: usize) f64 {
    return @floatFromInt(n);
}

const Machine = struct {
    state: usize = 0,
    length: usize = 0,

    fn next(self: *Machine, model: tables.Machine, byte: u8) usize {
        const class = model.classes[byte];
        if (self.state == 0) self.length = model.lengths[class];
        self.state = model.states[self.state * model.factor + class];
        return self.state;
    }
};

pub fn escape(bytes: []const u8) ?Result {
    var machines: [tables.escape.len]Machine = @splat(.{});
    for (bytes) |byte| {
        for (tables.escape, &machines) |model, *machine| {
            if (machine.state == 1) continue;
            if (machine.next(model, byte) == 2) return .{ .encoding = model.name, .confidence = 0.99 };
        }
    }
    return null;
}

fn order(kind: Kind, a: usize, b: usize) ?usize {
    switch (kind) {
        .utf8 => return null,
        .sjis => {
            if (b < 0x40 or b == 0x7f or b > 0xfc) return null;
            const row = switch (a) {
                0x81...0x9f => a - 0x81,
                0xe0...0xef => a - 0xe0 + 31,
                else => return null,
            };
            return 188 * row + b - 0x40;
        },
        .big5 => {
            if (a < 0xa4 or b < 0x40) return null;
            return 157 * (a - 0xa4) + (if (b >= 0xa1) b - 0xa1 + 63 else b - 0x40);
        },
        .eucjp, .euckr, .gb2312, .euctw => {
            const base: usize = switch (kind) {
                .eucjp => 0xa1,
                .euctw => 0xc4,
                else => 0xb0,
            };
            if (a < base or b < 0xa1) return null;
            return 94 * (a - base) + b - 0xa1;
        },
    }
}

const Context = struct {
    last: ?usize = null,
    total: usize = 0,
    unlikely: usize = 0,
    skip: usize = 0,

    fn feed(self: *Context, kind: Kind, pair: [2]u8, len: usize) void {
        if (self.total > 1000) return;
        var i = self.skip;
        while (i < len) {
            const a = if (i < 2) pair[i] else 0;
            const b = if (i == 0) pair[1] else 0;
            const sjis = kind == .sjis;
            const double = if (sjis) (a >= 0x81 and a <= 0x9f) or (a >= 0xe0 and a <= 0xfc) else a >= 0x8e;
            i += if (double) @as(usize, 2) else 1;
            if (i > len) {
                self.skip = i - len;
                self.last = null;
                continue;
            }
            const current: ?usize = if (sjis and a == 0x82 and b >= 0x9f and b <= 0xf1)
                b - 0x9f
            else if (!sjis and a == 0xa4 and b >= 0xa1 and b <= 0xf3)
                b - 0xa1
            else
                null;
            if (self.last != null and current != null) {
                self.total += 1;
                if (self.total > 1000) return;
                if (tables.jp_context[self.last.? * 83 + current.?] == 0) self.unlikely += 1;
            }
            self.last = current;
        }
    }
};

pub fn probe(bytes: []const u8) ?Result {
    var best: ?Result = null;
    models: for (tables.multi, 0..) |model, index| {
        const kind: Kind = @fromBackingInt(@intCast(index));
        var machine: Machine = .{};
        var total: usize = 0;
        var frequent: usize = 0;
        var context: Context = .{};
        var ascii: usize = 0;
        var multibyte: usize = 0;
        var found = false;
        for (bytes, 0..) |byte, i| {
            switch (machine.next(model, byte)) {
                1 => continue :models,
                2 => {
                    found = true;
                    break;
                },
                0 => {},
                else => continue,
            }
            const len = machine.length;
            if (kind == .utf8) {
                if (len >= 2) {
                    total += 1;
                    multibyte += len;
                } else if (byte < 128) ascii += 1;
                continue;
            }
            const previous = if (i == 0) 0 else bytes[i - 1];
            if (kind == .sjis or kind == .eucjp) {
                const pair = if (kind == .sjis and len == 1) [2]u8{ byte, 0 } else [2]u8{ previous, byte };
                context.feed(kind, pair, len);
            }
            if (len == 2) {
                const pos = order(kind, previous, byte) orelse continue;
                total += 1;
                if (pos < model.frequent.len) frequent += model.frequent[pos];
            }
        }
        var score: f64 = 0.01;
        if (kind == .utf8) {
            score = if (total < 6 and number(multibyte) <= 0.6 * number(bytes.len - ascii))
                1 - 0.99 / number(@as(usize, 1) << @intCast(total))
            else
                0.99;
            found = found or score > 0.95;
        } else {
            if (frequent > 3) score = if (frequent == total) 0.99 else @min(0.99, number(frequent) / (number(total - frequent) * model.ratio));
            if (context.total > 4) score = @max(score, number(context.total - context.unlikely) / number(context.total));
            const enough = if (kind == .sjis or kind == .eucjp) context.total > 100 else total > 1024;
            found = found or (enough and score > 0.95);
        }
        if (best == null or score > best.?.confidence) best = .{ .encoding = model.name, .confidence = score };
        if (found) break;
    }
    return best;
}
