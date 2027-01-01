#!/usr/bin/env bash
# Local Apple Silicon build. See macos/README.md for prerequisites.
set -euo pipefail
cd "$(dirname "$0")/.."
[[ $(uname -s) == Darwin && $(uname -m) == arm64 ]] || { echo "Requires Apple Silicon macOS" >&2; exit 1; }
export ZIG_GLOBAL_CACHE_DIR="$PWD/.zig-cache/global"
cache="$PWD/.zig-cache/mac-app"
mkdir -p "$cache" dist
version=$(cat macos/ghostty-version)
ghostty="$cache/ghostty-$version"
archive="$cache/ghostty.tar.gz"
sha=cb188ac6c3a8278d5fd7bfef15d8c017104c87f638b5560eb38024a71ae0f005
kit="$ghostty/minecode-out"
if [[ ! -f "$ghostty/src/main_c.zig" ]]; then
    xcrun -sdk macosx metal --version || { echo "Run xcodebuild -downloadComponent MetalToolchain" >&2; exit 1; }
    if [[ ! -f "$archive" ]] || ! echo "$sha  $archive" | shasum -a 256 -c - >/dev/null; then
        curl --fail --location --retry 3 "https://release.files.ghostty.org/$version/ghostty-$version.tar.gz" -o "$archive"
    fi
    echo "$sha  $archive" | shasum -a 256 -c -
    tar xzf "$archive" -C "$cache"
fi

# Use the distribution's build modules and dependency manifest, leaving its
# sources intact. Let Zig track changes to the editor's VT adapter as well.
for source in macos/ghostty/minecode{,-build}.zig; do
    cmp -s "$source" "$ghostty/${source##*/}" || cp "$source" "$ghostty/"
done
(root="$PWD"
 export ZIG_LOCAL_CACHE_DIR="$root/.zig-cache"
 cd "$ghostty"
 # Otherwise Ghostty discovers Minecode's Git tag above the extracted archive.
 zig build --build-file minecode-build.zig -Dminecode="$root" \
     -Dversion-string="$version" -Doptimize=ReleaseFast -Demit-themes=false -Di18n=false --prefix "$kit")

revision=$(git rev-parse HEAD)
export ZIG_LOCAL_CACHE_DIR="${ZIG_LOCAL_CACHE_DIR:-$cache/editor-cache}"
if [[ ${1:-} == --debug ]]; then
    prefix="$cache/linked-debug"
    flags=(-Dfast-dev)
else
    prefix="$cache/linked-release"
    flags=(-Doptimize=ReleaseFast -Dstrip=false)
fi
zig build macos-editor builtin-extensions host "${flags[@]}" -Dcommit="$revision" --prefix "$prefix"

# Assemble from a fresh staging directory so removed extensions cannot linger.
stage=$(mktemp -d "$cache/bundle.XXXXXX")
image_root="$stage/image"
app="$image_root/Minecode.app"
contents="$app/Contents"
resources="$contents/Resources"
mkdir -p "$contents/MacOS" "$resources/ghostty" "$stage/Minecode.iconset"
binary="$contents/MacOS/Minecode"
macos/compile.sh "$binary" "$prefix/macos-editor"
product_version=$("$binary" --version | head -n 1)
cp macos/Info.plist "$contents/Info.plist"
minimum=$(xcrun vtool -show-build "$binary" | awk '/minos/ { print $2 }')
plutil -replace LSMinimumSystemVersion -string "${minimum:?}" "$contents/Info.plist"
plutil -insert CFBundleShortVersionString -string "$product_version" "$contents/Info.plist"
plutil -insert MinecodeRevision -string "$revision" "$contents/Info.plist"
# Trim excess transparent margins before scaling to keep the pixel grid square.
side=$(sips -g pixelWidth -g pixelHeight macos/Minecode.png | awk '/pixel(Width|Height):/ { if (!n || $2 < n) n = $2 } END {print n}')
sips -c "$side" "$side" macos/Minecode.png --out "$stage/icon.png" >/dev/null
for size in 16 32 128 256 512; do
    icon="$stage/Minecode.iconset/icon_${size}x${size}"
    sips -z "$size" "$size" "$stage/icon.png" --out "$icon.png" >/dev/null
    sips -z "$((2 * size))" "$((2 * size))" "$stage/icon.png" --out "$icon@2x.png" >/dev/null
done
iconutil -c icns -o "$resources/Minecode.icns" "$stage/Minecode.iconset"
# Keep desktop packaging separate from the shared CLI install.
bun host/package-macos.mjs "$prefix" "$contents"
# Minecode supplies the surface colors, so omit Ghostty's theme library.
cp -R "$kit/share/ghostty/shell-integration" "$resources/ghostty/"
cp -R "$kit/share/terminfo" "$resources/"
cp "$ghostty/LICENSE" "$resources/Ghostty-LICENSE"
cp LICENSE THIRD_PARTY_NOTICES.md "$resources/"

codesign --force --sign - "$app"
codesign --verify --deep --strict "$app"
ln -s /Applications "$image_root/Applications"
hdiutil create -quiet -volname Minecode -fs HFS+ -format UDZO \
    -srcfolder "$image_root" "$stage/Minecode.dmg"
hdiutil verify -quiet "$stage/Minecode.dmg"

# Keep the last good build until both artifacts pass verification.
if [[ -e dist/Minecode.app ]]; then mv dist/Minecode.app "$stage/previous.app"; fi
mv "$app" "$stage/Minecode.dmg" dist/
echo "$PWD/dist/Minecode.app"
echo "$PWD/dist/Minecode.dmg"
