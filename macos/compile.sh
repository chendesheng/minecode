#!/usr/bin/env bash
# Run from the repository root after building GhosttyKit. The app build and
# smoke test both use the same headers, static library and target.
set -euo pipefail
cache="$PWD/.zig-cache/mac-app"
kit="$cache/ghostty-$(cat macos/ghostty-version)/minecode-out"
output=$1
link=$2
shift 2
xcrun swiftc -parse-as-library -module-name Minecode -module-cache-path "$cache/modules" \
    -target "arm64-apple-macos$(sw_vers -productVersion)" \
    -I "$kit/include" "$@" macos/{main,WindowChannel,TitlebarControls,TerminalView,Input}.swift \
    "$link"/*.a "$kit/lib/libghostty-internal.a" -Xlinker -dead_strip \
    -lc++ -framework CoreServices -framework Metal -framework QuartzCore \
    -framework CoreText -framework CoreGraphics -framework Carbon -framework IOSurface \
    -framework IOKit -o "$output"
