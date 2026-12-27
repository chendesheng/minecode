#!/usr/bin/env bash
# Pre-populate Zig's global package cache (`$ZIG_GLOBAL_CACHE_DIR/p/<hash>.tar.gz`)
# using curl with retries and local `zig fetch` verification.
#
# Zig 0.17.1's concurrent HTTP fetcher in `maker` can fail with
# `HttpConnectionClosing` on macOS or crash with a general protection fault on
# x86_64 Linux/Windows when remote package hosts reset connections. Fetching
# the pinned archives via curl and importing them from disk keeps `zig build`
# completely offline during package resolution while still verifying every Zig
# multihash.
set -euo pipefail

global_cache="${ZIG_GLOBAL_CACHE_DIR:-.zig-cache}"
tmp_dir=".zig-cache/prefetch"
mkdir -p "$tmp_dir"
trap 'rm -rf "$tmp_dir"' EXIT

prefetch() {
  local expected_hash="$1"
  local url="$2"

  if [ -d "zig-pkg/$expected_hash" ] || [ -f "$global_cache/p/$expected_hash.tar.gz" ]; then
    return 0
  fi

  local ext=".tar.gz"
  case "$url" in
    *.zip) ext=".zip" ;;
    *.tar.xz) ext=".tar.xz" ;;
    *.tar.zst) ext=".tar.zst" ;;
  esac

  local archive="$tmp_dir/$expected_hash$ext"
  echo "Prefetching $expected_hash"
  curl -fsSL --retry 5 --retry-delay 2 --retry-all-errors --connect-timeout 15 --max-time 90 -o "$archive" "$url"

  local actual_hash
  actual_hash=$(zig fetch "$archive" | tr -d '\r\n')
  rm -f "$archive"

  if [ "$actual_hash" != "$expected_hash" ]; then
    echo "Hash mismatch for $url: expected $expected_hash, got $actual_hash" >&2
    exit 1
  fi
}

# Direct dependencies from build.zig.zon and ui/build.zig.zon
prefetch "zlob-1.8.1-zzE2lXdIDACRbkktU6jk-YcM-GDtXJ27V6xjM4g3YUfw" \
  "https://github.com/dmtrKovalenko/zlob/archive/refs/tags/v1.8.1.tar.gz"
prefetch "markdown_zig-0.1.0-CgtizKttDgCpgI50MVPx17vN9PdqTPRuKy-Z4uBQ8A-2" \
  "https://github.com/taggon/markdown-zig/archive/85bcc67eecc51253c75b0e92eddaedc6b2b2676d.tar.gz"
prefetch "ghostty-1.4.1-dev-5UdBC7mPUgFIzAVXNJOixiryPYogwYwnmN0zZWud4iSr" \
  "https://release.files.ghostty.org/libghostty-vt/1.0.1/libghostty-vt-1.0.1.tar.gz"
prefetch "sqlite-3.48.0-F2R_azOoDgB4eu7BHE5c8WtBnKufFQnhD1xqD5TgTxg4" \
  "https://github.com/vrischmann/zig-sqlite/archive/1eba1e490629897e71dc3a23aad6fe9a319e0c82.tar.gz"
prefetch "translate_c-2.0.2-Q_BUWvBNBwDnyehSiuAJmdFcMYHYGA-Jc3KiYdrV2Dqx" \
  "https://codeberg.org/ziglang/translate-c/archive/cfac21f3199b2b02ce3fd7db652aa456421fe4ab.tar.gz"
prefetch "aro-0.0.0-JSD1QvCRNwC2O1Jkop9TO6sXb1U1vhrH8FnYK1VdEMKn" \
  "https://codeberg.org/ziglang/arocc/archive/630d99ed60fe61ccabe721f1af60881f8b2adde3.tar.gz"

# Transitive and lazy dependencies required by ghostty (+kitty-graphics) and sqlite
prefetch "uucode-0.2.0-ZZjBPm6FVgBcY-79AHV8ckQj86z0JwOyVyj89VeZrEiv" \
  "https://deps.files.ghostty.org/uucode-1fb73433bba5d93366c57f23ff2e9d7939746500.tar.gz"
prefetch "translate_c-2.0.0-Q_BUWltOBwBYABF84EUL208pIFeUIwbBs29FmVBaafN5" \
  "https://deps.files.ghostty.org/translate_c-02ff0c523fb92a38939b04d0145c4a9602a74d56.tar.gz"
prefetch "aro-0.0.0-JSD1QtuBNwCASyBtNF3pqTl_W3oAJQGEVyFAtrBSE_Pa" \
  "https://deps.files.ghostty.org/aro-d0c8c4d9c55daa7ef6e40cf0f630a5b5e900989b.tar.gz"
prefetch "N-V-__8AAP5JWgCGP_AD0teWpa4krRvE9VPZzvviGdbmN4jI" \
  "https://deps.files.ghostty.org/wuffs-7411f488fe2e2c205c3d3b3d28638b7356522930.tar.gz"
prefetch "N-V-__8AAGmZhABbsPJLfbqrh6JTHsXhY6qCaLAQyx25e0XE" \
  "https://deps.files.ghostty.org/highway-66486a10623fa0d72fe91260f96c892e41aceb06.tar.gz"
prefetch "N-V-__8AAH-mpwB7g3MnqYU-ooUBF1t99RP27dZ9addtMVXD" \
  "https://www.sqlite.org/2025/sqlite-amalgamation-3490200.zip"
