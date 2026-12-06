//! Intrusive 6x64 hierarchical XOR timing wheel (1 ms base tick, ~2.18-year
//! range plus overflow bucket) with O(1) insert/cancel, @ctz slot skipping,
//! cached earliest-deadline tracking, and cancel-safe firing list.
//!
//! Standalone runtime primitive depending only on `std`.

const std = @import("std");

pub const tick_ns: i96 = std.time.ns_per_ms;
pub const num_levels: usize = 6;
pub const slots_per_level: usize = 64;
const slot_bits: u6 = 6;
const total_bits: u6 = num_levels * slot_bits; // 36 bits -> ~2.18 years at 1 ms/tick
const max_exact_scan: usize = 64;

const loc_overflow: u16 = num_levels * slots_per_level; // 384
const loc_firing: u16 = loc_overflow + 1; // 385
const loc_idle: u16 = std.math.maxInt(u16);

const NodeType = struct {
    deadline_ns: i96 align(8) = 0,
    prev: ?*NodeType = null,
    next: ?*NodeType = null,
    location: u16 = loc_idle,

    pub inline fn isActive(self: *const NodeType) bool {
        return self.location != loc_idle;
    }
};

const Bucket = struct {
    first: ?*NodeType = null,
    last: ?*NodeType = null,

    inline fn isEmpty(self: *const Bucket) bool {
        return self.first == null;
    }

    inline fn append(self: *Bucket, node: *NodeType) void {
        node.prev = self.last;
        node.next = null;
        if (self.last) |last| {
            last.next = node;
        } else {
            self.first = node;
        }
        self.last = node;
    }

    inline fn remove(self: *Bucket, node: *NodeType) void {
        if (node.prev) |prev| {
            prev.next = node.next;
        } else {
            self.first = node.next;
        }
        if (node.next) |next| {
            next.prev = node.prev;
        } else {
            self.last = node.prev;
        }
        node.prev = null;
        node.next = null;
    }

    inline fn popFirst(self: *Bucket) ?*NodeType {
        const node = self.first orelse return null;
        self.first = node.next;
        if (self.first) |next| {
            next.prev = null;
        } else {
            self.last = null;
        }
        node.prev = null;
        node.next = null;
        return node;
    }

    inline fn takeAll(self: *Bucket) ?*NodeType {
        const head = self.first;
        self.first = null;
        self.last = null;
        return head;
    }
};

const Level = struct {
    occupied: u64 = 0,
    slots: [slots_per_level]Bucket = @splat(.{}),
};

pub const TimerWheel = struct {
    pub const Node = NodeType;

    levels: [num_levels]Level = @splat(.{}),
    overflow: Bucket = .{},
    firing: Bucket = .{},
    epoch_ns: i96 = 0,
    current_tick: u64 = 0,
    count: usize = 0,
    min_node: ?*Node = null,
    min_dirty: bool = false,

    pub fn init() TimerWheel {
        return .{};
    }

    pub inline fn isEmpty(self: *const TimerWheel) bool {
        return self.count == 0;
    }

    pub inline fn len(self: *const TimerWheel) usize {
        return self.count;
    }

    pub inline fn hasFiring(self: *const TimerWheel) bool {
        return !self.firing.isEmpty();
    }

    pub fn insert(self: *TimerWheel, node: *Node, deadline_ns: i96, now_hint_ns: ?i96) void {
        std.debug.assert(node.location == loc_idle);
        if (self.count == 0) {
            self.epoch_ns = now_hint_ns orelse deadline_ns;
            self.current_tick = 0;
            self.min_node = null;
            self.min_dirty = false;
        }
        node.deadline_ns = deadline_ns;
        self.insertNode(node);
        self.count += 1;
        if (!self.min_dirty) {
            if (self.min_node == null or deadline_ns < self.min_node.?.deadline_ns) {
                self.min_node = node;
            }
        }
    }

    pub fn cancel(self: *TimerWheel, node: *Node) bool {
        const loc = node.location;
        if (loc == loc_idle) return false;
        if (loc == loc_firing) {
            self.firing.remove(node);
        } else if (loc == loc_overflow) {
            self.overflow.remove(node);
        } else {
            const level: usize = loc / slots_per_level;
            const slot: u6 = @intCast(loc % slots_per_level);
            var lvl = &self.levels[level];
            lvl.slots[slot].remove(node);
            if (lvl.slots[slot].isEmpty()) {
                lvl.occupied &= ~(@as(u64, 1) << slot);
            }
        }
        node.location = loc_idle;
        self.count -= 1;
        if (self.count == 0) {
            self.min_node = null;
            self.min_dirty = false;
        } else if (self.min_node == node) {
            self.min_node = null;
            self.min_dirty = true;
        }
        return true;
    }

    pub fn prepareExpired(self: *TimerWheel, now_ns: i96) usize {
        if (self.count == 0) return 0;
        if (self.firing.isEmpty() and !self.min_dirty) {
            if (self.min_node) |m| {
                if (m.deadline_ns > now_ns) return 0;
            }
        }

        var moved: usize = 0;
        if (now_ns < self.epoch_ns) {
            const cur_slot: u6 = @intCast(self.current_tick & 63);
            var lvl0 = &self.levels[0];
            if ((lvl0.occupied & (@as(u64, 1) << cur_slot)) != 0) {
                var head = lvl0.slots[cur_slot].takeAll();
                var any_kept = false;
                while (head) |node| {
                    head = node.next;
                    node.prev = null;
                    node.next = null;
                    if (node.deadline_ns <= now_ns) {
                        self.pushToFiring(node);
                        moved += 1;
                    } else {
                        lvl0.slots[cur_slot].append(node);
                        any_kept = true;
                    }
                }
                if (!any_kept) {
                    lvl0.occupied &= ~(@as(u64, 1) << cur_slot);
                }
            }
            if (moved > 0) {
                self.min_node = null;
                self.min_dirty = (self.count > 0);
            }
            return moved;
        }

        const rel_ns = std.math.sub(i96, now_ns, self.epoch_ns) catch std.math.maxInt(i96);
        const ticks_i96 = @divTrunc(rel_ns, tick_ns);
        const target_tick: u64 = if (ticks_i96 >= @as(i96, std.math.maxInt(u64)))
            std.math.maxInt(u64)
        else
            @intCast(ticks_i96);

        while (true) {
            if (self.earliestOccupiedLevel()) |level| {
                const slot: u6 = @intCast(@ctz(self.levels[level].occupied));
                const start_tick = slotStartTick(self.current_tick, level, slot);
                if (start_tick > target_tick) {
                    if (target_tick > self.current_tick) self.current_tick = target_tick;
                    break;
                }
                if (level == 0) {
                    if (start_tick > self.current_tick) self.current_tick = start_tick;
                    var lvl0 = &self.levels[0];
                    var head = lvl0.slots[slot].takeAll();
                    lvl0.occupied &= ~(@as(u64, 1) << slot);
                    if (start_tick < target_tick) {
                        while (head) |node| {
                            head = node.next;
                            self.pushToFiring(node);
                            moved += 1;
                        }
                    } else {
                        var any_kept = false;
                        while (head) |node| {
                            head = node.next;
                            node.prev = null;
                            node.next = null;
                            if (node.deadline_ns <= now_ns) {
                                self.pushToFiring(node);
                                moved += 1;
                            } else {
                                lvl0.slots[slot].append(node);
                                any_kept = true;
                            }
                        }
                        if (any_kept) {
                            lvl0.occupied |= (@as(u64, 1) << slot);
                        }
                        break;
                    }
                } else {
                    self.current_tick = start_tick;
                    var lvl = &self.levels[level];
                    var head = lvl.slots[slot].takeAll();
                    lvl.occupied &= ~(@as(u64, 1) << slot);
                    while (head) |node| {
                        head = node.next;
                        node.prev = null;
                        node.next = null;
                        node.location = loc_idle;
                        if (node.deadline_ns <= now_ns) {
                            self.pushToFiring(node);
                            moved += 1;
                        } else {
                            self.insertNode(node);
                        }
                    }
                }
            } else {
                if (!self.overflow.isEmpty()) {
                    if ((target_tick >> total_bits) > (self.current_tick >> total_bits)) {
                        self.current_tick = target_tick;
                        var head = self.overflow.takeAll();
                        while (head) |node| {
                            head = node.next;
                            node.prev = null;
                            node.next = null;
                            node.location = loc_idle;
                            if (node.deadline_ns <= now_ns) {
                                self.pushToFiring(node);
                                moved += 1;
                            } else {
                                self.insertNode(node);
                            }
                        }
                        continue;
                    }
                }
                if (target_tick > self.current_tick) self.current_tick = target_tick;
                break;
            }
        }

        if (moved > 0) {
            self.min_node = null;
            self.min_dirty = (self.count > 0);
        }
        return moved;
    }

    pub fn popFiring(self: *TimerWheel) ?*Node {
        const node = self.firing.popFirst() orelse return null;
        node.location = loc_idle;
        self.count -= 1;
        if (self.count == 0) {
            self.min_node = null;
            self.min_dirty = false;
        } else if (self.min_node == node) {
            self.min_node = null;
            self.min_dirty = true;
        }
        return node;
    }

    pub fn hasExpired(self: *TimerWheel, now_ns: i96) bool {
        if (self.count == 0) return false;
        if (!self.firing.isEmpty()) return true;
        if (!self.min_dirty) {
            if (self.min_node) |m| return m.deadline_ns <= now_ns;
        }

        if (self.earliestOccupiedLevel()) |level| {
            const slot: u6 = @intCast(@ctz(self.levels[level].occupied));
            const start_tick = slotStartTick(self.current_tick, level, slot);
            const start_ns = tickToNs(self.epoch_ns, start_tick);
            if (now_ns < start_ns) return false;
            const span_ticks: u64 = @as(u64, 1) << (@as(u6, level) * slot_bits);
            const end_tick = start_tick +| span_ticks;
            const end_ns = tickToNs(self.epoch_ns, end_tick);
            if (now_ns >= end_ns) return true;
            return self.bucketHasExpired(&self.levels[level].slots[slot], now_ns);
        }

        const next_epoch_tick = nextEpochTick(self.current_tick);
        const next_epoch_ns = tickToNs(self.epoch_ns, next_epoch_tick);
        if (now_ns < next_epoch_ns) return false;
        return self.bucketHasExpired(&self.overflow, now_ns);
    }

    pub fn earliestDeadlineNs(self: *TimerWheel, now_ns: i96) ?i96 {
        if (self.count == 0) return null;
        if (!self.firing.isEmpty()) return now_ns;
        if (!self.min_dirty) {
            if (self.min_node) |m| return m.deadline_ns;
        }

        if (self.earliestOccupiedLevel()) |level| {
            const slot: u6 = @intCast(@ctz(self.levels[level].occupied));
            const start_tick = slotStartTick(self.current_tick, level, slot);
            const is_current_ms_slot = (level == 0 and start_tick == self.current_tick);
            const scan_limit: usize = if (is_current_ms_slot) std.math.maxInt(usize) else max_exact_scan;
            if (scanBucketMin(&self.levels[level].slots[slot], scan_limit)) |best| {
                self.min_node = best;
                self.min_dirty = false;
                return best.deadline_ns;
            }
            return tickToNs(self.epoch_ns, start_tick);
        }

        if (scanBucketMin(&self.overflow, max_exact_scan)) |best| {
            self.min_node = best;
            self.min_dirty = false;
            return best.deadline_ns;
        }
        const next_epoch_tick = nextEpochTick(self.current_tick);
        return tickToNs(self.epoch_ns, next_epoch_tick);
    }

    pub fn nextTimeoutMs(self: *TimerWheel, now_ns: i96, max_ms: i32) ?i32 {
        if (self.count == 0) return null;
        if (!self.firing.isEmpty()) return 0;
        if (!self.min_dirty) {
            if (self.min_node) |m| return diffToMs(m.deadline_ns, now_ns, max_ms);
        }

        if (self.earliestOccupiedLevel()) |level| {
            const slot: u6 = @intCast(@ctz(self.levels[level].occupied));
            const start_tick = slotStartTick(self.current_tick, level, slot);
            const start_ns = tickToNs(self.epoch_ns, start_tick);
            if (max_ms >= 0 and start_ns > now_ns and diffToMs(start_ns, now_ns, max_ms) == max_ms) {
                return max_ms;
            }

            var best: ?*Node = null;
            var cur = self.levels[level].slots[slot].first;
            var scanned: usize = 0;
            var truncated = false;
            while (cur) |node| : (cur = node.next) {
                if (best == null or node.deadline_ns < best.?.deadline_ns) {
                    best = node;
                }
                scanned += 1;
                if (scanned >= max_exact_scan and node.next != null) {
                    truncated = true;
                    break;
                }
            }
            if (!truncated) {
                if (best) |b| {
                    self.min_node = b;
                    self.min_dirty = false;
                    return diffToMs(b.deadline_ns, now_ns, max_ms);
                }
            }
            if (level == 0 and start_tick == self.current_tick) {
                if (best) |b| {
                    if (b.deadline_ns <= now_ns) return 0;
                }
                return if (max_ms >= 0) @min(@as(i32, 1), max_ms) else 1;
            }
            return diffToMs(start_ns, now_ns, max_ms);
        }

        const next_epoch_tick = nextEpochTick(self.current_tick);
        const next_epoch_ns = tickToNs(self.epoch_ns, next_epoch_tick);
        if (max_ms >= 0 and next_epoch_ns > now_ns and diffToMs(next_epoch_ns, now_ns, max_ms) == max_ms) {
            return max_ms;
        }
        if (scanBucketMin(&self.overflow, max_exact_scan)) |best| {
            self.min_node = best;
            self.min_dirty = false;
            return diffToMs(best.deadline_ns, now_ns, max_ms);
        }
        return diffToMs(next_epoch_ns, now_ns, max_ms);
    }

    fn insertNode(self: *TimerWheel, node: *Node) void {
        if (node.deadline_ns <= self.epoch_ns) {
            self.pushToSlot(0, @intCast(self.current_tick & 63), node);
            return;
        }
        const rel_ns = std.math.sub(i96, node.deadline_ns, self.epoch_ns) catch {
            self.pushToOverflow(node);
            return;
        };
        const ticks_i96 = @divTrunc(rel_ns, tick_ns);
        if (ticks_i96 <= @as(i96, self.current_tick)) {
            self.pushToSlot(0, @intCast(self.current_tick & 63), node);
            return;
        }
        if (ticks_i96 > @as(i96, std.math.maxInt(u64))) {
            self.pushToOverflow(node);
            return;
        }
        const deadline_tick: u64 = @intCast(ticks_i96);
        const xor = deadline_tick ^ self.current_tick;
        if ((xor >> total_bits) != 0) {
            self.pushToOverflow(node);
            return;
        }
        const msb: u6 = @intCast(63 - @clz(xor));
        const level: u3 = @intCast(msb / slot_bits);
        const slot: u6 = @intCast((deadline_tick >> (@as(u6, level) * slot_bits)) & 63);
        self.pushToSlot(level, slot, node);
    }

    inline fn pushToSlot(self: *TimerWheel, level: u3, slot: u6, node: *Node) void {
        var lvl = &self.levels[level];
        lvl.slots[slot].append(node);
        lvl.occupied |= (@as(u64, 1) << slot);
        node.location = @as(u16, level) * @as(u16, slots_per_level) + slot;
    }

    inline fn pushToOverflow(self: *TimerWheel, node: *Node) void {
        self.overflow.append(node);
        node.location = loc_overflow;
    }

    inline fn pushToFiring(self: *TimerWheel, node: *Node) void {
        self.firing.append(node);
        node.location = loc_firing;
    }

    inline fn earliestOccupiedLevel(self: *const TimerWheel) ?u3 {
        inline for (0..num_levels) |lvl| {
            if (self.levels[lvl].occupied != 0) return @intCast(lvl);
        }
        return null;
    }

    inline fn slotStartTick(current_tick: u64, level: u3, slot: u6) u64 {
        const shift: u6 = @as(u6, level) * slot_bits;
        const mask: u64 = (@as(u64, 1) << (shift + slot_bits)) - 1;
        return (current_tick & ~mask) | (@as(u64, slot) << shift);
    }

    inline fn nextEpochTick(current_tick: u64) u64 {
        const epoch = current_tick >> total_bits;
        const max_epoch: u64 = (@as(u64, 1) << (64 - @as(u7, total_bits))) - 1;
        return if (epoch >= max_epoch) std.math.maxInt(u64) else (epoch + 1) << total_bits;
    }

    inline fn tickToNs(epoch_ns: i96, tick: u64) i96 {
        const delta = std.math.mul(i96, @as(i96, tick), tick_ns) catch return std.math.maxInt(i96);
        return std.math.add(i96, epoch_ns, delta) catch return std.math.maxInt(i96);
    }

    fn bucketHasExpired(self: *TimerWheel, bucket: *const Bucket, now_ns: i96) bool {
        var best: ?*Node = null;
        var cur = bucket.first;
        while (cur) |node| : (cur = node.next) {
            if (node.deadline_ns <= now_ns) return true;
            if (best == null or node.deadline_ns < best.?.deadline_ns) {
                best = node;
            }
        }
        if (best) |b| {
            self.min_node = b;
            self.min_dirty = false;
        }
        return false;
    }

    fn scanBucketMin(bucket: *const Bucket, limit: usize) ?*Node {
        var best: ?*Node = null;
        var cur = bucket.first;
        var scanned: usize = 0;
        while (cur) |node| : (cur = node.next) {
            if (best == null or node.deadline_ns < best.?.deadline_ns) {
                best = node;
            }
            scanned += 1;
            if (scanned >= limit and node.next != null) return null;
        }
        return best;
    }

    fn diffToMs(deadline_ns: i96, now_ns: i96, max_ms: i32) i32 {
        if (deadline_ns <= now_ns) return 0;
        const max_i32: i32 = if (max_ms >= 0) max_ms else std.math.maxInt(i32);
        const max_ns: i96 = @as(i96, max_i32) * tick_ns;
        const diff_ns = std.math.sub(i96, deadline_ns, now_ns) catch return max_i32;
        if (diff_ns >= max_ns) return max_i32;
        return @intCast(@divTrunc(diff_ns + tick_ns - 1, tick_ns));
    }
};
