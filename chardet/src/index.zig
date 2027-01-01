// Port of jschardet 3.1.4 detect() and universaldetector.js.
// LGPL-2.1-or-later. A single byte slice replaces the JS binary string.
const std = @import("std");
const tables = @import("tables.zig");
const multi = @import("multibyte.zig");
const single = @import("singlebyte.zig");

pub const Result = struct { encoding: []const u8, confidence: f64 };
const boms = [_]struct { []const u8, []const u8 }{
    .{ "\xef\xbb\xbf", "UTF-8" },
    .{ "\xff\xfe\x00\x00", "UTF-32LE" },
    .{ "\x00\x00\xfe\xff", "UTF-32BE" },
    .{ "\xfe\xff\x00\x00", "X-ISO-10646-UCS-4-3412" },
    .{ "\x00\x00\xff\xfe", "X-ISO-10646-UCS-4-2143" },
    .{ "\xff\xfe", "UTF-16LE" },
    .{ "\xfe\xff", "UTF-16BE" },
};

fn matches(candidate: []const u8, name: []const u8) bool {
    if (std.ascii.eqlIgnoreCase(candidate, name)) return true;
    var i: usize = 0;
    for (name) |byte| {
        if (byte == '-') continue;
        if (i == candidate.len or std.ascii.toLower(candidate[i]) != std.ascii.toLower(byte)) return false;
        i += 1;
    }
    return i == candidate.len;
}

fn supported(candidate: []const u8) bool {
    for (boms) |bom| if (matches(candidate, bom[1])) return true;
    inline for (.{ tables.multi, tables.escape, tables.single }) |group| {
        for (group) |model| if (matches(candidate, model.name)) return true;
    }
    return matches(candidate, "windows-1252");
}

pub const Options = struct {
    detect_encodings: ?[]const []const u8 = null,
    minimum_threshold: ?f64 = null,

    fn allows(self: Options, name: []const u8) bool {
        const list = self.detect_encodings orelse return true;
        for (list) |candidate| if (std.ascii.eqlIgnoreCase(candidate, name)) return true;
        return false;
    }

    fn consider(self: Options, best: *?Result, candidate: Result) void {
        if (self.allows(candidate.encoding) and (best.* == null or best.*.?.confidence < candidate.confidence)) best.* = candidate;
    }
};

/// The returned name is static. Like UniversalDetector.close, filter each
/// group's winner, not its individual probers, and prefer earlier ties.
pub fn detect(bytes: []const u8, options: Options) error{UnsupportedEncoding}!?Result {
    if (options.detect_encodings) |names| {
        for (names) |name| if (!supported(name)) return error.UnsupportedEncoding;
    }
    if (bytes.len == 0) return null;
    for (boms) |bom| {
        if (std.mem.startsWith(u8, bytes, bom[0]) and options.allows(bom[1])) return .{ .encoding = bom[1], .confidence = 1 };
    }
    for (bytes) |b| {
        if (b >= 128) break;
    } else {
        if (std.mem.indexOfScalar(u8, bytes, 0x1b) != null or std.mem.indexOf(u8, bytes, "~{") != null) {
            const escaped = multi.escape(bytes) orelse return null;
            return if (options.allows(escaped.encoding)) escaped else null;
        }
        return if (options.allows("ascii")) .{ .encoding = "ascii", .confidence = 1 } else null;
    }

    var best: ?Result = null;
    if (multi.probe(bytes)) |result| options.consider(&best, result);
    const sb = single.probe(bytes);
    if (sb) |result| options.consider(&best, result);
    const latin = single.latin1(bytes);
    options.consider(&best, .{ .encoding = "windows-1252", .confidence = latin });
    if (latin > 0 and options.allows("windows-1250") and (sb == null or !std.mem.eql(u8, sb.?.encoding, "windows-1250"))) {
        // UniversalDetector ranks 1250 just below 1252, based on the
        // length of the decimal representation of its confidence.
        var buf: [64]u8 = undefined;
        const decimal = std.fmt.bufPrint(&buf, "{d}", .{latin}) catch unreachable;
        const delta = std.math.pow(f64, 0.5, @floatFromInt(decimal.len - 1));
        options.consider(&best, .{ .encoding = "windows-1250", .confidence = latin - delta });
    }
    const threshold = options.minimum_threshold orelse (if (options.detect_encodings != null) @as(f64, 0) else 0.2);
    return if (best != null and best.?.confidence >= threshold) best else null;
}
