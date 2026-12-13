#!/usr/bin/env python3
"""Generate ui/src/text_width_tables.zig (Unicode 18.0.0 display-width and UAX #29 tables).

Produces compact, deduplicated 2-level paged tables (256 codepoints per page):
- `width_class`: 2 bits/cp (`0=zero`, `1=narrow`, `2=wide`, `3=control`)
- `gcb_class`: 4 bits/cp (UAX #29 Grapheme_Cluster_Break classes `0..13`)
- 1-bit paged bitsets for `extended_pictographic`, `incb_consonant`, `incb_extend`,
  `category_mc`, `vs16_narrow_to_wide`, and `vs15_wide_to_narrow`
- Compact sorted interval slices for `incb_linker`, `isc_virama`, and
  `isc_invisible_stacker`

Usage:
    python3 ui/scripts/gen_text_width_tables.py \\
        --from-libwcwidth ui/third_party/libwcwidth/libwcwidth/src/tables \\
        --out ui/src/text_width_tables.zig

    python3 ui/scripts/gen_text_width_tables.py \\
        --from-ucd /path/to/ucd-18.0.0 \\
        --out ui/src/text_width_tables.zig
"""

from __future__ import annotations

import argparse
import pathlib
import re
from typing import Iterable

MAX_CP = 0x10FFFF

GCB_NAMES = [
    ("other", 0),
    ("cr", 1),
    ("lf", 2),
    ("control", 3),
    ("extend", 4),
    ("zwj", 5),
    ("regional_indicator", 6),
    ("prepend", 7),
    ("spacing_mark", 8),
    ("l", 9),
    ("v", 10),
    ("t", 11),
    ("lv", 12),
    ("lvt", 13),
]

GCB_BY_UCD_NAME = {
    "CR": 1,
    "LF": 2,
    "Control": 3,
    "Extend": 4,
    "ZWJ": 5,
    "Regional_Indicator": 6,
    "Prepend": 7,
    "SpacingMark": 8,
    "L": 9,
    "V": 10,
    "T": 11,
    "LV": 12,
    "LVT": 13,
}


def parse_c_intervals(path: pathlib.Path, symbol: str) -> list[tuple[int, int]]:
    text = path.read_text(encoding="utf-8")
    m = re.search(rf"\b{re.escape(symbol)}\s*\[\s*\]\s*=\s*\{{(.*?)\}};", text, re.S)
    if not m:
        raise ValueError(f"Symbol {symbol} not found in {path}")
    body = m.group(1)
    ranges: list[tuple[int, int]] = []
    for lo_s, hi_s in re.findall(r"\{\s*(0x[0-9a-fA-F]+)\s*,\s*(0x[0-9a-fA-F]+)\s*\}", body):
        ranges.append((int(lo_s, 16), int(hi_s, 16)))
    return ranges


def merge_ranges(ranges: Iterable[tuple[int, int]]) -> list[tuple[int, int]]:
    items = sorted(ranges)
    if not items:
        return []
    merged = [items[0]]
    for lo, hi in items[1:]:
        plo, phi = merged[-1]
        if lo <= phi + 1:
            merged[-1] = (plo, max(phi, hi))
        else:
            merged.append((lo, hi))
    return merged


def fill_set(ranges: Iterable[tuple[int, int]]) -> set[int]:
    out: set[int] = set()
    for lo, hi in ranges:
        out.update(range(lo, hi + 1))
    return out


def parse_ucd_ranges(path: pathlib.Path, predicate) -> list[tuple[int, int]]:
    ranges: list[tuple[int, int]] = []
    for raw in path.read_text(encoding="utf-8").splitlines():
        line = raw.split("#", 1)[0].strip()
        if not line:
            continue
        parts = [p.strip() for p in line.split(";")]
        if not predicate(parts):
            continue
        cp_spec = parts[0]
        if ".." in cp_spec:
            lo_s, hi_s = cp_spec.split("..", 1)
            ranges.append((int(lo_s, 16), int(hi_s, 16)))
        else:
            cp = int(cp_spec, 16)
            ranges.append((cp, cp))
    return merge_ranges(ranges)


def load_from_libwcwidth(tables_dir: pathlib.Path) -> dict[str, object]:
    zero = parse_c_intervals(tables_dir / "table_zero.c", "WCWIDTH_ZERO_WIDTH")
    wide = parse_c_intervals(tables_dir / "table_wide.c", "WCWIDTH_WIDE_EASTASIAN")
    cat_mc = parse_c_intervals(tables_dir / "table_mc.c", "WCWIDTH_CATEGORY_MC")
    vs15 = parse_c_intervals(tables_dir / "table_vs15.c", "WCWIDTH_VS15_WIDE_TO_NARROW")
    vs16 = parse_c_intervals(tables_dir / "table_vs16.c", "WCWIDTH_VS16_NARROW_TO_WIDE")

    g_path = tables_dir / "table_grapheme.c"
    gcb_ranges = {
        1: parse_c_intervals(g_path, "WCWIDTH_GRAPHEME_CR"),
        2: parse_c_intervals(g_path, "WCWIDTH_GRAPHEME_LF"),
        3: parse_c_intervals(g_path, "WCWIDTH_GRAPHEME_CONTROL"),
        4: parse_c_intervals(g_path, "WCWIDTH_GRAPHEME_EXTEND"),
        5: parse_c_intervals(g_path, "WCWIDTH_GRAPHEME_ZWJ"),
        6: parse_c_intervals(g_path, "WCWIDTH_GRAPHEME_REGIONAL_INDICATOR"),
        7: parse_c_intervals(g_path, "WCWIDTH_GRAPHEME_PREPEND"),
        8: parse_c_intervals(g_path, "WCWIDTH_GRAPHEME_SPACINGMARK"),
        9: parse_c_intervals(g_path, "WCWIDTH_GRAPHEME_L"),
        10: parse_c_intervals(g_path, "WCWIDTH_GRAPHEME_V"),
        11: parse_c_intervals(g_path, "WCWIDTH_GRAPHEME_T"),
        12: parse_c_intervals(g_path, "WCWIDTH_GRAPHEME_LV"),
        13: parse_c_intervals(g_path, "WCWIDTH_GRAPHEME_LVT"),
    }
    ext_pict = parse_c_intervals(g_path, "WCWIDTH_EXTENDED_PICTOGRAPHIC")
    incb_linker = parse_c_intervals(g_path, "WCWIDTH_INCB_LINKER")
    incb_consonant = parse_c_intervals(g_path, "WCWIDTH_INCB_CONSONANT")
    incb_extend = parse_c_intervals(g_path, "WCWIDTH_INCB_EXTEND")
    isc_virama = parse_c_intervals(g_path, "WCWIDTH_ISC_VIRAMA")
    isc_inv_stacker = parse_c_intervals(g_path, "WCWIDTH_ISC_INVISIBLE_STACKER")

    return {
        "zero": zero,
        "wide": wide,
        "cat_mc": cat_mc,
        "vs15": vs15,
        "vs16": vs16,
        "gcb_ranges": gcb_ranges,
        "ext_pict": ext_pict,
        "incb_linker": merge_ranges(incb_linker),
        "incb_consonant": incb_consonant,
        "incb_extend": incb_extend,
        "isc_virama": merge_ranges(isc_virama),
        "isc_invisible_stacker": merge_ranges(isc_inv_stacker),
    }


def load_from_ucd(ucd_dir: pathlib.Path) -> dict[str, object]:
    eaw = ucd_dir / "EastAsianWidth.txt"
    gc = ucd_dir / "extracted" / "DerivedGeneralCategory.txt"
    if not gc.exists():
        gc = ucd_dir / "DerivedGeneralCategory.txt"
    gbp = ucd_dir / "auxiliary" / "GraphemeBreakProperty.txt"
    if not gbp.exists():
        gbp = ucd_dir / "GraphemeBreakProperty.txt"
    dcp = ucd_dir / "DerivedCoreProperties.txt"
    emoji = ucd_dir / "emoji" / "emoji-data.txt"
    if not emoji.exists():
        emoji = ucd_dir / "emoji-data.txt"
    evs = ucd_dir / "emoji" / "emoji-variation-sequences.txt"
    if not evs.exists():
        evs = ucd_dir / "emoji-variation-sequences.txt"
    isc = ucd_dir / "IndicSyllabicCategory.txt"

    wide = parse_ucd_ranges(eaw, lambda p: len(p) >= 2 and p[1] in ("W", "F"))
    cat_mc = parse_ucd_ranges(gc, lambda p: len(p) >= 2 and p[1] == "Mc")
    # Zero width: Me, Mn, Cf (excluding Arabic formatters that have width in wcwidth),
    # Hangul Jamo V/T, and U+0000.
    zero_raw = parse_ucd_ranges(gc, lambda p: len(p) >= 2 and p[1] in ("Me", "Mn", "Cf"))
    zero_set = fill_set(zero_raw) | {0x0000} | set(range(0x1160, 0x1200))
    for cp in range(0x0600, 0x0606):
        zero_set.discard(cp)
    for cp in (0x06DD, 0x070F, 0x0890, 0x0891, 0x08E2, 0x110BD, 0x110CD):
        zero_set.discard(cp)
    zero = merge_ranges((cp, cp) for cp in zero_set)

    gcb_ranges: dict[int, list[tuple[int, int]]] = {}
    for name, val in GCB_BY_UCD_NAME.items():
        gcb_ranges[val] = parse_ucd_ranges(gbp, lambda p, n=name: len(p) >= 2 and p[1] == n)

    ext_pict = parse_ucd_ranges(emoji, lambda p: len(p) >= 2 and p[1] == "Extended_Pictographic")
    incb_linker = parse_ucd_ranges(dcp, lambda p: len(p) >= 3 and p[1] == "InCB" and p[2] == "Linker")
    incb_consonant = parse_ucd_ranges(dcp, lambda p: len(p) >= 3 and p[1] == "InCB" and p[2] == "Consonant")
    incb_extend = parse_ucd_ranges(dcp, lambda p: len(p) >= 3 and p[1] == "InCB" and p[2] == "Extend")
    isc_virama = parse_ucd_ranges(isc, lambda p: len(p) >= 2 and p[1] == "Virama")
    isc_inv_stacker = parse_ucd_ranges(isc, lambda p: len(p) >= 2 and p[1] == "Invisible_Stacker")

    wide_set = fill_set(wide)
    vs15_cps: set[int] = set()
    vs16_cps: set[int] = set()
    for raw in evs.read_text(encoding="utf-8").splitlines():
        line = raw.split("#", 1)[0].strip()
        if not line:
            continue
        seq = line.split(";", 1)[0].strip().split()
        if len(seq) != 2:
            continue
        base = int(seq[0], 16)
        vs = int(seq[1], 16)
        if vs == 0xFE0E and base in wide_set:
            vs15_cps.add(base)
        elif vs == 0xFE0F and base not in wide_set:
            vs16_cps.add(base)

    return {
        "zero": zero,
        "wide": wide,
        "cat_mc": cat_mc,
        "vs15": merge_ranges((cp, cp) for cp in vs15_cps),
        "vs16": merge_ranges((cp, cp) for cp in vs16_cps),
        "gcb_ranges": gcb_ranges,
        "ext_pict": ext_pict,
        "incb_linker": incb_linker,
        "incb_consonant": incb_consonant,
        "incb_extend": incb_extend,
        "isc_virama": isc_virama,
        "isc_invisible_stacker": isc_inv_stacker,
    }


def build_paged_table(
    values: list[int],
    bits_per_entry: int,
    default_value: int = 0,
) -> tuple[int, int, list[int], list[int]]:
    """Build a 2-level deduplicated 256-entry-per-page table.

    Returns (min_cp, max_cp, index_bytes, pool_bytes).
    """
    assert bits_per_entry in (1, 2, 4)
    entries_per_byte = 8 // bits_per_entry
    page_bytes = 256 // entries_per_byte

    nonzero = [cp for cp, v in enumerate(values) if v != default_value]
    if not nonzero:
        return 0, 0, [0], [0] * page_bytes

    min_cp = nonzero[0]
    max_cp = nonzero[-1]
    base_page = min_cp >> 8
    end_page = max_cp >> 8

    # Page 0 is always the all-default page so untouched pages index 0.
    default_byte = 0
    for shift in range(0, 8, bits_per_entry):
        default_byte |= default_value << shift
    default_page = bytes([default_byte] * page_bytes)

    pool_map: dict[bytes, int] = {default_page: 0}
    pool_pages: list[bytes] = [default_page]
    index: list[int] = []

    for page in range(base_page, end_page + 1):
        start = page << 8
        buf = bytearray(page_bytes)
        for offset in range(256):
            cp = start + offset
            v = values[cp] if cp <= MAX_CP else default_value
            byte_idx = offset // entries_per_byte
            bit_shift = (offset % entries_per_byte) * bits_per_entry
            buf[byte_idx] |= (v & ((1 << bits_per_entry) - 1)) << bit_shift
        page_key = bytes(buf)
        pid = pool_map.get(page_key)
        if pid is None:
            pid = len(pool_pages)
            if pid > 255:
                raise OverflowError(f"Page pool exceeded 256 pages ({pid})")
            pool_map[page_key] = pid
            pool_pages.append(page_key)
        index.append(pid)

    pool_flat = [b for p in pool_pages for b in p]
    return base_page << 8, max_cp, index, pool_flat


def fmt_u8_array(name: str, data: list[int]) -> str:
    lines = [f"const {name} = [_]u8{{"]
    for i in range(0, len(data), 16):
        chunk = ", ".join(f"0x{b:02x}" for b in data[i : i + 16])
        lines.append(f"    {chunk},")
    lines.append("};")
    return "\n".join(lines)


def fmt_ranges(name: str, ranges: list[tuple[int, int]]) -> str:
    lines = [f"const {name} = [_]Range{{"]
    for lo, hi in ranges:
        lines.append(f"    .{{ .lo = 0x{lo:05x}, .hi = 0x{hi:05x} }},")
    lines.append("};")
    return "\n".join(lines)


def emit_zig(data: dict[str, object], out_path: pathlib.Path) -> None:
    # 1. Isolated width class (2-bit paged table):
    #    0 = zero-width, 1 = narrow (default), 2 = wide, 3 = non-printable control
    width_vals = [1] * (MAX_CP + 1)
    for lo, hi in data["wide"]:  # type: ignore[index]
        for cp in range(lo, hi + 1):
            width_vals[cp] = 2
    # ZERO_WIDTH takes precedence over WIDE_EASTASIAN (matches wcwidth.c).
    for lo, hi in data["zero"]:  # type: ignore[index]
        for cp in range(lo, hi + 1):
            width_vals[cp] = 0
    # C0/C1 controls (except NUL) take precedence over ZERO_WIDTH.
    for cp in range(1, 0x20):
        width_vals[cp] = 3
    for cp in range(0x7F, 0xA0):
        width_vals[cp] = 3

    w_min, w_max, w_idx, w_pool = build_paged_table(width_vals, 2, default_value=1)

    # 2. GCB class (4-bit paged table)
    gcb_vals = [0] * (MAX_CP + 1)
    for gcb_id, ranges in data["gcb_ranges"].items():  # type: ignore[union-attr]
        for lo, hi in ranges:
            for cp in range(lo, hi + 1):
                gcb_vals[cp] = gcb_id
    g_min, g_max, g_idx, g_pool = build_paged_table(gcb_vals, 4, default_value=0)

    # 3. 1-bit paged tables
    def build_bitset(key: str) -> tuple[int, int, list[int], list[int]]:
        vals = [0] * (MAX_CP + 1)
        for lo, hi in data[key]:  # type: ignore[index]
            for cp in range(lo, hi + 1):
                vals[cp] = 1
        return build_paged_table(vals, 1, default_value=0)

    bitsets = {
        "ext_pict": build_bitset("ext_pict"),
        "incb_consonant": build_bitset("incb_consonant"),
        "incb_extend": build_bitset("incb_extend"),
        "category_mc": build_bitset("cat_mc"),
        "vs16_narrow_to_wide": build_bitset("vs16"),
        "vs15_wide_to_narrow": build_bitset("vs15"),
    }

    total_bytes = len(w_idx) + len(w_pool) + len(g_idx) + len(g_pool)
    for _, _, idx, pool in bitsets.values():
        total_bytes += len(idx) + len(pool)

    sections: list[str] = [
        """//! Generated Unicode 18.0.0 display-width and UAX #29 grapheme-break tables.
//!
//! Do not edit by hand; regenerate with `ui/scripts/gen_text_width_tables.py`.
//! All hot predicates use O(1) 2-level paged tables (256 codepoints per page)
//! so `text_width.zig` compiles inline with zero C FFI and zero allocations.

pub const WidthClass = enum(u2) {
    zero = 0,
    narrow = 1,
    wide = 2,
    control = 3,
};

pub const Gcb = enum(u4) {
    other = 0,
    cr = 1,
    lf = 2,
    control = 3,
    extend = 4,
    zwj = 5,
    regional_indicator = 6,
    prepend = 7,
    spacing_mark = 8,
    l = 9,
    v = 10,
    t = 11,
    lv = 12,
    lvt = 13,
};

pub const Range = struct {
    lo: u21,
    hi: u21,
};

pub inline fn widthClass(cp: u21) WidthClass {
    if (cp >= 0x20 and cp < 0x7f) return .narrow;
    if (cp < width_min or cp > width_max) return .narrow;
    const page: usize = width_index[(cp - width_min) >> 8];
    const offset: usize = cp & 0xff;
    const byte = width_pool[(page << 6) | (offset >> 2)];
    const shift: u3 = @intCast((offset & 3) << 1);
    return @enumFromInt(@as(u2, @truncate(byte >> shift)));
}

pub inline fn gcbClass(cp: u21) Gcb {
    // Below U+0300 no Extend, ZWJ, Prepend, SpacingMark, Hangul or RI exists.
    if (cp < 0x300) {
        if (cp == 0x0d) return .cr;
        if (cp == 0x0a) return .lf;
        if (cp == 0x00ad) return .control;
        if (cp < 0x20 or (cp >= 0x7f and cp < 0xa0)) return .control;
        return .other;
    }
    if (cp < gcb_min or cp > gcb_max) return .other;
    const page: usize = gcb_index[(cp - gcb_min) >> 8];
    const offset: usize = cp & 0xff;
    const byte = gcb_pool[(page << 7) | (offset >> 1)];
    const shift: u3 = @intCast((offset & 1) << 2);
    return @enumFromInt(@as(u4, @truncate(byte >> shift)));
}

inline fn bitsetGet(
    cp: u21,
    comptime min_cp: u21,
    comptime max_cp: u21,
    index: []const u8,
    pool: []const u8,
) bool {
    if (cp < min_cp or cp > max_cp) return false;
    const page: usize = index[(cp - min_cp) >> 8];
    if (page == 0) return false;
    const offset: usize = cp & 0xff;
    const byte = pool[(page << 5) | (offset >> 3)];
    return ((byte >> @as(u3, @intCast(offset & 7))) & 1) != 0;
}

inline fn rangeContains(ranges: []const Range, cp: u21) bool {
    var lo: usize = 0;
    var hi: usize = ranges.len;
    while (lo < hi) {
        const mid = (lo + hi) >> 1;
        const r = ranges[mid];
        if (cp < r.lo) {
            hi = mid;
        } else if (cp > r.hi) {
            lo = mid + 1;
        } else {
            return true;
        }
    }
    return false;
}

pub inline fn isExtendedPictographic(cp: u21) bool {
    return bitsetGet(cp, ext_pict_min, ext_pict_max, &ext_pict_index, &ext_pict_pool);
}

pub inline fn isIncbConsonant(cp: u21) bool {
    return bitsetGet(cp, incb_consonant_min, incb_consonant_max, &incb_consonant_index, &incb_consonant_pool);
}

pub inline fn isIncbExtend(cp: u21) bool {
    return bitsetGet(cp, incb_extend_min, incb_extend_max, &incb_extend_index, &incb_extend_pool);
}

pub inline fn isIncbLinker(cp: u21) bool {
    if (cp < incb_linker_ranges[0].lo or cp > incb_linker_ranges[incb_linker_ranges.len - 1].hi) return false;
    return rangeContains(&incb_linker_ranges, cp);
}

pub inline fn isCategoryMc(cp: u21) bool {
    return bitsetGet(cp, category_mc_min, category_mc_max, &category_mc_index, &category_mc_pool);
}

pub inline fn isVs16NarrowToWide(cp: u21) bool {
    return bitsetGet(cp, vs16_narrow_to_wide_min, vs16_narrow_to_wide_max, &vs16_narrow_to_wide_index, &vs16_narrow_to_wide_pool);
}

pub inline fn isVs15WideToNarrow(cp: u21) bool {
    return bitsetGet(cp, vs15_wide_to_narrow_min, vs15_wide_to_narrow_max, &vs15_wide_to_narrow_index, &vs15_wide_to_narrow_pool);
}

pub inline fn isVirama(cp: u21) bool {
    const min_lo = @min(isc_virama_ranges[0].lo, isc_invisible_stacker_ranges[0].lo);
    const max_hi = @max(isc_virama_ranges[isc_virama_ranges.len - 1].hi, isc_invisible_stacker_ranges[isc_invisible_stacker_ranges.len - 1].hi);
    if (cp < min_lo or cp > max_hi) return false;
    return rangeContains(&isc_virama_ranges, cp) or rangeContains(&isc_invisible_stacker_ranges, cp);
}

pub inline fn isRegionalIndicator(cp: u21) bool {
    return cp >= 0x1f1e6 and cp <= 0x1f1ff;
}

pub inline fn isEmojiZwjSet(cp: u21) bool {
    return isExtendedPictographic(cp) or isRegionalIndicator(cp);
}

pub inline fn isFitzpatrick(cp: u21) bool {
    return cp >= 0x1f3fb and cp <= 0x1f3ff;
}
"""
    ]

    sections.append(f"const width_min: u21 = 0x{w_min:05x};\nconst width_max: u21 = 0x{w_max:05x};")
    sections.append(fmt_u8_array("width_index", w_idx))
    sections.append(fmt_u8_array("width_pool", w_pool))

    sections.append(f"const gcb_min: u21 = 0x{g_min:05x};\nconst gcb_max: u21 = 0x{g_max:05x};")
    sections.append(fmt_u8_array("gcb_index", g_idx))
    sections.append(fmt_u8_array("gcb_pool", g_pool))

    for name, (b_min, b_max, b_idx, b_pool) in bitsets.items():
        sections.append(f"const {name}_min: u21 = 0x{b_min:05x};\nconst {name}_max: u21 = 0x{b_max:05x};")
        sections.append(fmt_u8_array(f"{name}_index", b_idx))
        sections.append(fmt_u8_array(f"{name}_pool", b_pool))

    sections.append(fmt_ranges("incb_linker_ranges", data["incb_linker"]))  # type: ignore[arg-type]
    sections.append(fmt_ranges("isc_virama_ranges", data["isc_virama"]))  # type: ignore[arg-type]
    sections.append(fmt_ranges("isc_invisible_stacker_ranges", data["isc_invisible_stacker"]))  # type: ignore[arg-type]

    out_path.write_text("\n\n".join(sections) + "\n", encoding="utf-8")
    print(
        f"Generated {out_path} ({total_bytes:,} bytes of paged tables; "
        f"width={len(w_idx)+len(w_pool):,}B, gcb={len(g_idx)+len(g_pool):,}B)"
    )


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    src = parser.add_mutually_exclusive_group(required=True)
    src.add_argument("--from-libwcwidth", type=pathlib.Path, help="Path to libwcwidth/src/tables")
    src.add_argument("--from-ucd", type=pathlib.Path, help="Path to Unicode UCD directory")
    parser.add_argument("--out", type=pathlib.Path, required=True, help="Output Zig file path")
    args = parser.parse_args()

    data = load_from_libwcwidth(args.from_libwcwidth) if args.from_libwcwidth else load_from_ucd(args.from_ucd)
    emit_zig(data, args.out)


if __name__ == "__main__":
    main()
