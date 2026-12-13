//! Terminal cell-width measurement and streaming UAX #29 grapheme segmentation.
//!
//! Pure-Zig implementation of the `wcwidth` reference policy (Unicode 18.0.0)
//! backed by the 2-level paged tables in `text_width_tables.zig`:
//! - East Asian Wide and Fullwidth scalars occupy two columns,
//! - East Asian Ambiguous scalars stay narrow (1 column),
//! - combining and format scalars add no column,
//! - printable scalars occupy one column,
//! - multi-codepoint clusters (combining sequences, variation selectors VS15/VS16,
//!   regional-indicator flag pairs, Fitzpatrick skin tones, virama conjuncts,
//!   spacing marks, and emoji ZWJ sequences) fold into one terminal glyph with
//!   zero heap allocations and single-pass UTF-8 decoding.
//!
//! Icon controls reserve their own width through `iconWidth`. Nerd Fonts and
//! Codicons map icon artwork to private-use scalars and the patched fonts draw
//! those glyphs at their em size (two terminal cells), while general text keeps
//! the reference policy.

const std = @import("std");
const tables = @import("text_width_tables.zig");

const Gcb = tables.Gcb;

/// Display columns of one codepoint in isolation: 0, 1 or 2.
///
/// A non-printable control character is not a cell and measures zero; callers
/// that need to distinguish controls from zero-width combiners inspect the
/// codepoint first. Prefer `Iterator` for text.
pub inline fn codepoint(cp: u21) u2 {
    if (cp < 0x80) return @intFromBool(cp >= 0x20 and cp < 0x7f);
    return switch (tables.widthClass(cp)) {
        .zero, .control => 0,
        .narrow => 1,
        .wide => 2,
    };
}

/// Display columns of `text`, grapheme-cluster aware.
///
/// Control characters and terminal sequences are parsed like the reference
/// `width()` function: tabs advance to the configured tab stop and cursor
/// movement is tracked, so plain labels measure exactly their visible cells.
pub fn text(bytes: []const u8) usize {
    return textWithTabSize(bytes, 8);
}

/// `text` with an explicit tab size for the control-sequence parser.
pub fn textWithTabSize(bytes: []const u8, tab_size: usize) usize {
    if (bytes.len == 0) return 0;
    // Printable ASCII is always one cell per byte.
    for (bytes) |byte| {
        if (byte < 0x20 or byte >= 0x7f) break;
    } else return bytes.len;

    const tab = @max(tab_size, 1);
    var current_col: usize = 0;
    var max_col: usize = 0;
    var offset: usize = 0;

    while (offset < bytes.len) {
        const b0 = bytes[offset];
        if (b0 == 0x1b) {
            const esc = parseEscape(bytes, offset);
            switch (esc.kind) {
                .none => {
                    offset += 1;
                },
                .ignore => {
                    offset += esc.len;
                },
                .cuf => {
                    current_col +|= esc.param;
                    max_col = @max(max_col, current_col);
                    offset += esc.len;
                },
                .cub => {
                    current_col -|= esc.param;
                    offset += esc.len;
                },
                .hpa => {
                    current_col = esc.param -| 1;
                    max_col = @max(max_col, current_col);
                    offset += esc.len;
                },
            }
            continue;
        }
        if (b0 < 0x20 or b0 == 0x7f) {
            switch (b0) {
                0x09 => { // TAB
                    current_col += tab - (current_col % tab);
                    max_col = @max(max_col, current_col);
                },
                0x08 => { // BS
                    current_col -|= 1;
                },
                0x0d => { // CR
                    current_col = 0;
                },
                else => {},
            }
            offset += 1;
            continue;
        }

        // Scan up to the next ESC or C0/DEL control byte so grapheme clusters
        // (and combining marks) stay intact inside printable/Unicode spans.
        const seg_start = offset;
        offset += 1;
        while (offset < bytes.len) {
            const b = bytes[offset];
            if (b < 0x20 or b == 0x7f) break;
            offset += 1;
        }
        var it = iterator(bytes[seg_start..offset]);
        while (true) {
            const ascii = it.takeAsciiRun();
            if (ascii.len > 0) {
                current_col += ascii.len;
                max_col = @max(max_col, current_col);
                continue;
            }
            const cluster = it.next() orelse break;
            current_col += cluster.columns;
            max_col = @max(max_col, current_col);
        }
    }
    return max_col;
}

/// One extended grapheme cluster of a text run.
pub const Cluster = struct {
    /// The cluster's original UTF-8 bytes.
    bytes: []const u8,
    /// Terminal columns: 0, 1 or 2.
    columns: u2,
};

const Decoded = struct {
    cp: u21,
    len: usize,
    invalid: bool = false,
};

inline fn decodeScalar(bytes: []const u8) Decoded {
    const b0 = bytes[0];
    if (b0 < 0x80) return .{ .cp = b0, .len = 1 };
    const seq_len = std.unicode.utf8ByteSequenceLength(b0) catch return .{ .cp = b0, .len = 1, .invalid = true };
    if (seq_len > bytes.len) return .{ .cp = b0, .len = 1, .invalid = true };
    const cp = std.unicode.utf8Decode(bytes[0..seq_len]) catch return .{ .cp = b0, .len = 1, .invalid = true };
    return .{ .cp = cp, .len = seq_len };
}

const Gb11State = enum(u2) {
    none,
    ext_pict,
    zwj,
};

const BreakState = struct {
    prev_cp: u21,
    prev_gcb: Gcb,
    ri_odd: bool,
    gb11: Gb11State,
    incb_linked: bool,

    inline fn init(cp: u21) BreakState {
        const gcb = tables.gcbClass(cp);
        return .{
            .prev_cp = cp,
            .prev_gcb = gcb,
            .ri_odd = gcb == .regional_indicator,
            .gb11 = if (tables.isExtendedPictographic(cp)) .ext_pict else .none,
            .incb_linked = tables.isIncbLinker(cp),
        };
    }

    /// Evaluates UAX #29 GB3–GB999 for the boundary before `cp`. When no break
    /// occurs, advances `self` in place and returns `false`; on a break,
    /// returns `true`.
    inline fn shouldBreakAndAdvance(self: *BreakState, cp: u21) bool {
        // Fast path: below U+0300 the only joining rule is GB3 (CR x LF).
        if (cp < 0x300 and self.prev_cp < 0x300) {
            if (self.prev_cp == 0x0d and cp == 0x0a) {
                self.prev_cp = cp;
                self.prev_gcb = .lf;
                self.ri_odd = false;
                self.gb11 = .none;
                self.incb_linked = false;
                return false;
            }
            return true;
        }

        const prev_gcb = self.prev_gcb;
        const curr_gcb = tables.gcbClass(cp);

        // GB4: (Control|CR|LF) ÷
        if (prev_gcb == .control or prev_gcb == .cr or prev_gcb == .lf) return true;
        // GB5: ÷ (Control|CR|LF)
        if (curr_gcb == .control or curr_gcb == .cr or curr_gcb == .lf) return true;

        var join = false;
        var next_ri_odd = false;

        // GB6: L x (L|V|LV|LVT)
        if (prev_gcb == .l and (curr_gcb == .l or curr_gcb == .v or curr_gcb == .lv or curr_gcb == .lvt)) {
            join = true;
        }
        // GB7: (LV|V) x (V|T)
        else if ((prev_gcb == .lv or prev_gcb == .v) and (curr_gcb == .v or curr_gcb == .t)) {
            join = true;
        }
        // GB8: (LVT|T) x T
        else if ((prev_gcb == .lvt or prev_gcb == .t) and curr_gcb == .t) {
            join = true;
        }
        // GB9: x (Extend|ZWJ)
        else if (curr_gcb == .extend or curr_gcb == .zwj) {
            join = true;
        }
        // GB9a: x SpacingMark
        else if (curr_gcb == .spacing_mark) {
            join = true;
        }
        // GB9b: Prepend x
        else if (prev_gcb == .prepend) {
            join = true;
            next_ri_odd = curr_gcb == .regional_indicator;
        }
        // GB9c (Unicode 18.0): InCB=Linker InCB=Extend* x InCB=Consonant
        else if (self.incb_linked and tables.isIncbConsonant(cp)) {
            join = true;
        }
        // GB11: ExtPict Extend* ZWJ x ExtPict
        else if (self.gb11 == .zwj and tables.isExtendedPictographic(cp)) {
            join = true;
        }
        // GB12/GB13: RI x RI (pair matching)
        else if (prev_gcb == .regional_indicator and curr_gcb == .regional_indicator and self.ri_odd) {
            join = true;
            next_ri_odd = false;
        }

        if (!join) return true;

        // Advance streaming DFA state for the next boundary inside this cluster.
        const ext_pict = tables.isExtendedPictographic(cp);
        const next_gb11: Gb11State = if (ext_pict)
            .ext_pict
        else if (self.gb11 == .ext_pict and curr_gcb == .extend)
            .ext_pict
        else if (self.gb11 == .ext_pict and curr_gcb == .zwj)
            .zwj
        else
            .none;

        const next_incb = tables.isIncbLinker(cp) or (self.incb_linked and tables.isIncbExtend(cp));

        self.prev_cp = cp;
        self.prev_gcb = curr_gcb;
        self.ri_odd = next_ri_odd;
        self.gb11 = next_gb11;
        self.incb_linked = next_incb;
        return false;
    }
};

/// Inline cluster-width accumulator mirroring `wcswidth` rules for multi-scalar
/// grapheme clusters without re-decoding UTF-8.
const ClusterWidth = struct {
    total_width: i32 = 0,
    cluster_width: i32 = 0,
    last_measured_valid: bool = false,
    last_measured_ucs: u21 = 0,
    last_measured_w: i32 = 0,
    prev_was_virama: bool = false,
    ri_unpaired: bool = false,
    zwj_skip_next: bool = false,
    invalid_ctrl: bool = false,

    inline fn init(first: u21) ClusterWidth {
        var cw = ClusterWidth{};
        cw.feed(first);
        return cw;
    }

    fn feed(self: *ClusterWidth, ucs: u21) void {
        if (self.invalid_ctrl) return;
        if (self.zwj_skip_next) {
            self.zwj_skip_next = false;
            return;
        }
        const ri_unpaired_before = self.ri_unpaired;
        self.ri_unpaired = false;

        // ZWJ (U+200D): consumed without contributing width; skips following scalar
        // unless preceded by a virama (Indic conjunct).
        if (ucs == 0x200d) {
            if (!self.prev_was_virama) {
                self.last_measured_w = 0;
                self.prev_was_virama = false;
                self.zwj_skip_next = true;
            }
            return;
        }

        // VS16 (U+FE0F): widens eligible narrow base to 2 cells.
        if (ucs == 0xfe0f and self.last_measured_valid) {
            if (tables.isVs16NarrowToWide(self.last_measured_ucs)) {
                self.cluster_width = 2;
            }
            self.last_measured_valid = false;
            return;
        }

        // VS15 (U+FE0E): narrows eligible wide base from 2 cells to 1.
        if (ucs == 0xfe0e and self.last_measured_valid) {
            if (tables.isVs15WideToNarrow(self.last_measured_ucs) and self.last_measured_w == 2) {
                self.total_width -= 1;
            }
            self.last_measured_valid = false;
            return;
        }

        // Regional Indicator pairs & Fitzpatrick skin-tone modifiers (above BMP).
        if (ucs > 0xffff) {
            if (tables.isRegionalIndicator(ucs)) {
                self.ri_unpaired = !ri_unpaired_before;
                if (ri_unpaired_before) {
                    self.last_measured_ucs = ucs;
                    return;
                }
            } else if (tables.isFitzpatrick(ucs) and self.last_measured_ucs != 0 and
                tables.isEmojiZwjSet(self.last_measured_ucs))
            {
                return;
            }
        }

        const cls = tables.widthClass(ucs);
        if (cls == .control) {
            self.invalid_ctrl = true;
            return;
        }
        const w: i32 = switch (cls) {
            .zero => 0,
            .narrow => 1,
            .wide => 2,
            .control => unreachable,
        };
        if (w > 0) {
            if (self.prev_was_virama) {
                self.cluster_width = 2;
            } else if (self.cluster_width != 0) {
                self.total_width += self.cluster_width;
                self.cluster_width = w;
            } else {
                self.cluster_width = w;
            }
            self.last_measured_valid = true;
            self.last_measured_ucs = ucs;
            self.last_measured_w = w;
            self.prev_was_virama = false;
        } else if (tables.isVirama(ucs)) {
            self.prev_was_virama = true;
        } else if (self.last_measured_valid and tables.isCategoryMc(ucs)) {
            self.cluster_width = 2;
            self.last_measured_valid = false;
            self.prev_was_virama = false;
        } else {
            self.prev_was_virama = false;
        }
    }

    inline fn finish(self: *const ClusterWidth) u2 {
        if (self.invalid_ctrl) return 0;
        const total = self.total_width + self.cluster_width;
        if (total <= 0) return 0;
        return @intCast(@min(total, 2));
    }
};

/// Zero-allocation streaming grapheme cluster iterator over a borrowed UTF-8 buffer.
/// Adjacent printable ASCII characters always have a grapheme boundary between
/// them, so callers may consume ASCII prefixes in bulk via `takeAsciiRun()`.
pub const Iterator = struct {
    remaining: []const u8,

    /// Take printable ASCII whose individual grapheme boundaries are known.
    /// Keeps the last byte before Unicode or a control in the next cluster so a
    /// following combining mark (e.g. `e\u{0301}`) still attaches to it.
    pub fn takeAsciiRun(self: *Iterator) []const u8 {
        const bytes = self.remaining;
        var end: usize = 0;
        while (end < bytes.len and printableAscii(bytes[end])) : (end += 1) {}
        if (end < bytes.len) end -|= 1;
        self.remaining = bytes[end..];
        return bytes[0..end];
    }

    /// Returns the next extended grapheme cluster and its terminal column width.
    /// Infallible and allocation-free.
    pub fn next(self: *Iterator) ?Cluster {
        const bytes = self.remaining;
        if (bytes.len == 0) return null;

        // Fast path: printable ASCII followed by EOF or another printable ASCII.
        if (printableAscii(bytes[0]) and (bytes.len == 1 or printableAscii(bytes[1]))) {
            self.remaining = bytes[1..];
            return .{ .bytes = bytes[0..1], .columns = 1 };
        }

        const first = decodeScalar(bytes);
        if (first.len == bytes.len) {
            self.remaining = &.{};
            return .{ .bytes = bytes, .columns = if (first.invalid) 1 else codepoint(first.cp) };
        }

        // Fast path for single ASCII control bytes (except CR before LF).
        if (bytes[0] < 0x20 or bytes[0] == 0x7f) {
            if (bytes[0] == 0x0d and bytes[1] == 0x0a) {
                self.remaining = bytes[2..];
                return .{ .bytes = bytes[0..2], .columns = 0 };
            }
            self.remaining = bytes[1..];
            return .{ .bytes = bytes[0..1], .columns = 0 };
        }

        var state = BreakState.init(first.cp);
        var pos = first.len;
        const second = decodeScalar(bytes[pos..]);
        if (state.shouldBreakAndAdvance(second.cp)) {
            self.remaining = bytes[pos..];
            return .{ .bytes = bytes[0..pos], .columns = if (first.invalid) 1 else codepoint(first.cp) };
        }

        // Multi-scalar cluster: track width inline without re-decoding UTF-8.
        var cw = ClusterWidth.init(if (first.invalid) 0xfffd else first.cp);
        cw.feed(if (second.invalid) 0xfffd else second.cp);
        pos += second.len;

        while (pos < bytes.len) {
            const next_scalar = decodeScalar(bytes[pos..]);
            if (state.shouldBreakAndAdvance(next_scalar.cp)) break;
            cw.feed(if (next_scalar.invalid) 0xfffd else next_scalar.cp);
            pos += next_scalar.len;
        }

        self.remaining = bytes[pos..];
        return .{ .bytes = bytes[0..pos], .columns = cw.finish() };
    }

    pub fn deinit(self: *Iterator) void {
        self.remaining = &.{};
    }
};

inline fn printableAscii(byte: u8) bool {
    return byte >= 0x20 and byte < 0x7f;
}

const EscapeResult = struct {
    kind: enum { none, ignore, cuf, cub, hpa },
    len: usize,
    param: usize = 0,
};

fn parseEscape(bytes: []const u8, start: usize) EscapeResult {
    if (start + 1 >= bytes.len) return .{ .kind = .none, .len = 1 };
    const next_b = bytes[start + 1];
    // CSI: ESC [ <param>* <inter>* <final>
    if (next_b == '[') {
        var i = start + 2;
        var param: usize = 0;
        var has_digit = false;
        var multi_param = false;
        while (i < bytes.len and bytes[i] >= 0x30 and bytes[i] <= 0x3f) : (i += 1) {
            const ch = bytes[i];
            if (ch >= '0' and ch <= '9') {
                if (!multi_param) {
                    param = param *| 10 +| (ch - '0');
                    has_digit = true;
                }
            } else {
                multi_param = true;
            }
        }
        while (i < bytes.len and bytes[i] >= 0x20 and bytes[i] <= 0x2f) : (i += 1) {}
        if (i < bytes.len and bytes[i] >= 0x40 and bytes[i] <= 0x7e) {
            const final_b = bytes[i];
            const len = (i + 1) - start;
            const n = if (has_digit) @max(param, 1) else 1;
            return switch (final_b) {
                'C' => .{ .kind = .cuf, .len = len, .param = n },
                'D' => .{ .kind = .cub, .len = len, .param = n },
                'G' => .{ .kind = .hpa, .len = len, .param = n },
                else => .{ .kind = .ignore, .len = len },
            };
        }
        return .{ .kind = .none, .len = 1 };
    }
    // OSC / DCS / APC / PM / SOS: terminated by BEL (0x07) or ST (ESC \).
    if (next_b == ']' or next_b == 'P' or next_b == '_' or next_b == '^' or next_b == 'X') {
        var i = start + 2;
        while (i < bytes.len) : (i += 1) {
            if (bytes[i] == 0x07) return .{ .kind = .ignore, .len = (i + 1) - start };
            if (bytes[i] == 0x1b and i + 1 < bytes.len and bytes[i + 1] == '\\') {
                return .{ .kind = .ignore, .len = (i + 2) - start };
            }
        }
        return .{ .kind = .ignore, .len = bytes.len - start };
    }
    // 2-byte escape sequence (e.g. Fe/Fp/Fs).
    if (next_b >= 0x20 and next_b <= 0x7e) {
        var i = start + 1;
        while (i < bytes.len and bytes[i] >= 0x20 and bytes[i] <= 0x2f) : (i += 1) {}
        if (i < bytes.len and bytes[i] >= 0x30 and bytes[i] <= 0x7e) {
            return .{ .kind = .ignore, .len = (i + 1) - start };
        }
    }
    return .{ .kind = .none, .len = 1 };
}

/// Whether `cp` is in a Unicode private-use area.
///
/// These scalars carry Nerd Font/Codicon artwork, painted at the glyph's em
/// size; an icon control reserves two cells for them.
pub fn isPrivateUse(cp: u21) bool {
    return (cp >= 0xE000 and cp <= 0xF8FF) or
        (cp >= 0xF0000 and cp <= 0xFFFFD) or
        (cp >= 0x100000 and cp <= 0x10FFFD);
}

/// Display columns an icon control reserves for `text`.
///
/// This is `text` with private-use clusters counted as two cells. The regular
/// `text` measurement keeps the reference wcwidth policy because a terminal
/// advances text by the font's own cells; icon controls need the wider box to
/// contain the em-square artwork and its background.
pub fn iconWidth(bytes: []const u8) usize {
    const parsed = text(bytes);
    if (!hasPrivateUse(bytes)) return parsed;

    var extra: usize = 0;
    var clusters = iterator(bytes);
    while (clusters.next()) |cluster| {
        const cp = firstCodepoint(cluster.bytes) orelse continue;
        if (!isPrivateUse(cp)) continue;
        extra += 2 -| cluster.columns;
    }
    return parsed + extra;
}

/// Decodes the first scalar of `bytes`, or null when it is not valid UTF-8.
fn firstCodepoint(bytes: []const u8) ?u21 {
    if (bytes.len == 0) return null;
    if (bytes[0] < 0x80) return bytes[0];
    const length = std.unicode.utf8ByteSequenceLength(bytes[0]) catch return null;
    if (length > bytes.len) return null;
    return std.unicode.utf8Decode(bytes[0..length]) catch null;
}

/// Whether `text` contains a private-use scalar.
fn hasPrivateUse(bytes: []const u8) bool {
    var index: usize = 0;
    while (index < bytes.len) {
        const length = std.unicode.utf8ByteSequenceLength(bytes[index]) catch {
            index += 1;
            continue;
        };
        if (index + length > bytes.len) return false;
        if (length > 1) {
            if (std.unicode.utf8Decode(bytes[index..][0..length]) catch null) |cp| {
                if (isPrivateUse(cp)) return true;
            }
        }
        index += length;
    }
    return false;
}

pub fn iterator(bytes: []const u8) Iterator {
    return .{ .remaining = bytes };
}

/// Whether `text` contains a non-ASCII byte; the renderer paints ASCII runs
/// with allocation-free fast paths.
pub fn hasNonAscii(bytes: []const u8) bool {
    for (bytes) |byte| {
        if (byte >= 0x80) return true;
    }
    return false;
}
