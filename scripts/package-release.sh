#!/usr/bin/env bash
# Package an installed minecode tree for a release.
#
# Usage: scripts/package-release.sh <version> <target> [output-dir] [product-version]
# MINECODE_INSTALL_ROOT can select a separate Zig install prefix.
#
# The executable resolves its runtime assets relative to its own directory:
#   <prefix>/bin/minecode
#   <prefix>/share/minecode/extensions   (built-in declarative catalog)
#   <prefix>/lib/minecode                (optional extension host)
# Keeping those directories together is required for the full editor.
set -euo pipefail

if [ "$#" -lt 2 ]; then
    echo "usage: $0 <version> <target> [output-dir] [product-version]" >&2
    exit 2
fi

version=${1#v}
target=$2
root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
out=${3:-"$root/dist"}
product_version=${4:-"$version"}
install_root=${MINECODE_INSTALL_ROOT:-"$root/zig-out"}

case "$version" in
    ""|*[!A-Za-z0-9._-]*)
        echo "invalid version: $version" >&2
        exit 2
        ;;
esac
case "$target" in
    ""|*[!A-Za-z0-9._-]*)
        echo "invalid target: $target" >&2
        exit 2
        ;;
esac

stage_name="minecode-$version-$target"
stage="$out/$stage_name"

# Refuse to remove anything outside the requested output directory.
case "$stage" in
    "$out"/?*) ;;
    *)
        echo "refusing to stage outside $out: $stage" >&2
        exit 2
        ;;
esac

binary=""
for candidate in "$install_root/bin/minecode" "$install_root/bin/minecode.exe"; do
    if [ -f "$candidate" ]; then
        binary=$candidate
        break
    fi
done
if [ -z "$binary" ]; then
    echo "missing installed binary; run 'zig build' first" >&2
    exit 1
fi
if [ ! -d "$install_root/share/minecode/extensions" ]; then
    echo "missing built-in extension catalog; run 'zig build' first" >&2
    exit 1
fi

rm -rf "$stage"
mkdir -p "$stage/bin" "$stage/share" "$stage/lib" "$stage/licenses"

cp "$binary" "$stage/bin/$(basename -- "$binary")"
chmod 0755 "$stage/bin/$(basename -- "$binary")" 2>/dev/null || true

cp -R "$install_root/share/minecode" "$stage/share/minecode"

# Staging is the release boundary even if zig-out contains older full-build
# artifacts. Remove only the optional packages from this disposable copy;
# the installed development tree is left untouched.
while IFS= read -r name; do
    [ -n "$name" ] || continue
    rm -rf "$stage/share/minecode/extensions/$name"
done < "$root/src/vs/platform/product/common/galleryExtensions.txt"

lib_src="$install_root/lib/minecode"
if [ -d "$lib_src" ]; then
    mkdir -p "$stage/lib/minecode"
    for item in extensionHost.mjs render-math.mjs product.json extensions; do
        if [ -e "$lib_src/$item" ]; then
            cp -R "$lib_src/$item" "$stage/lib/minecode/$item"
        fi
    done
    for required in extensionHost.mjs product.json extensions; do
        if [ ! -e "$stage/lib/minecode/$required" ]; then
            echo "missing extension host runtime asset: $required; run 'zig build host' first" >&2
            exit 1
        fi
    done
    while IFS= read -r name; do
        [ -n "$name" ] || continue
        rm -rf "$stage/lib/minecode/extensions/$name"
    done < "$root/src/vs/platform/product/common/galleryExtensions.txt"
    rm -rf "$stage/lib/minecode/extensions/node_modules/typescript"
    # Install only the runtime manifest. Build-only packages stay in
    # host/package.json and never enter the archive. Select the target's
    # optional native packages even when this runs on a cross-compiling host.
    runtime_os=""
    runtime_cpu=""
    case "$target" in
        linux-x86_64) runtime_os=linux; runtime_cpu=x64 ;;
        linux-aarch64-musl) runtime_os=linux; runtime_cpu=arm64 ;;
        macos-arm64) runtime_os=darwin; runtime_cpu=arm64 ;;
        windows-x86_64) runtime_os=win32; runtime_cpu=x64 ;;
    esac
    runtime_tmp=$(mktemp -d)
    bun "$root/host/runtime/stage.mjs" "$root/host/runtime/package.json" \
        "$root/host/runtime/bun.lock" "${runtime_os:-$(bun -p process.platform)}" \
        "${runtime_cpu:-$(bun -p process.arch)}" "$runtime_tmp"
    mv "$runtime_tmp/node_modules" "$stage/lib/minecode/node_modules"
    rm -rf "$runtime_tmp"
fi

cp "$root/README.md" "$stage/README.md"
if [ -f "$root/THIRD_PARTY_NOTICES.md" ]; then
    cp "$root/THIRD_PARTY_NOTICES.md" "$stage/THIRD_PARTY_NOTICES.md"
fi
printf '%s\n' "$product_version" > "$stage/VERSION"

copy_license() {
    source=$1
    destination=$2
    if [ -f "$source" ]; then
        cp "$source" "$stage/licenses/$destination"
    fi
}
copy_license "$root/chardet/LICENSE" "chardet-LICENSE"
mkdir -p "$stage/licenses/chardet"
cp -R "$root/chardet/src" "$root/chardet/test" "$stage/licenses/chardet/"
cp "$root/chardet/build.zig" "$root/chardet/build.zig.zon" "$root/chardet/generate.cjs" \
    "$root/chardet/LICENSE" "$root/chardet/README.md" "$stage/licenses/chardet/"
copy_license "$root/iconv-lite/LICENSE" "iconv-lite-LICENSE"
copy_license "$root/vscode/LICENSE.txt" "vscode-LICENSE.txt"
cp "$root/textmate/LICENSE.md" "$stage/licenses/vscode-textmate-LICENSE.md"
copy_license "$root/third_party/pcre2/LICENCE.md" "pcre2-LICENCE.md"
copy_license "$root/third_party/zlob/LICENSE" "zlob-LICENSE"
copy_license "$root/third_party/oniguruma/COPYING" "oniguruma-COPYING"
copy_license "$root/ui/third_party/ImageMagick/LICENSE" "ImageMagick-LICENSE"
copy_license "$root/ui/third_party/libjpeg-turbo/LICENSE.md" "libjpeg-turbo-LICENSE.md"
copy_license "$root/ui/third_party/libpng/LICENSE" "libpng-LICENSE"
copy_license "$root/ui/third_party/libtiff/LICENSE.md" "libtiff-LICENSE.md"
copy_license "$root/ui/third_party/libwebp/COPYING" "libwebp-COPYING"
copy_license "$root/ui/third_party/libwebp/PATENTS" "libwebp-PATENTS"
copy_license "$root/ui/third_party/lunasvg/LICENSE" "LunaSVG-LICENSE"
copy_license "$root/ui/third_party/lunasvg/plutovg/LICENSE" "PlutoVG-LICENSE"
copy_license "$root/ui/third_party/zlib/LICENSE" "zlib-LICENSE"
copy_license "$root/json-language-server/licenses/node-jsonc-parser-LICENSE.md" "node-jsonc-parser-LICENSE.md"
copy_license "$root/json-language-server/licenses/vscode-json-languageservice-LICENSE.md" "vscode-json-languageservice-LICENSE.md"
copy_license "$root/json-language-server/licenses/json-schema-test-suite-LICENSE" "json-schema-test-suite-LICENSE"
copy_license "$root/markdown-language-server/licenses/vscode-markdown-languageserver-LICENSE.md" "vscode-markdown-languageserver-LICENSE.md"
copy_license "$root/markdown-language-server/licenses/vscode-markdown-languageservice-LICENSE.md" "vscode-markdown-languageservice-LICENSE.md"

mkdir -p "$out"
archive_name=""
archive_path=""
if [ "${OS:-}" = "Windows_NT" ] && command -v 7z >/dev/null 2>&1; then
    archive_name="$stage_name.zip"
    archive_path="$out/$archive_name"
    rm -f "$archive_path"
    (cd "$out" && 7z a -tzip -mx=9 "$archive_name" "$stage_name" >/dev/null)
else
    archive_name="$stage_name.tar.gz"
    archive_path="$out/$archive_name"
    rm -f "$archive_path"
    tar -C "$out" -czf "$archive_path" "$stage_name"
fi

if command -v sha256sum >/dev/null 2>&1; then
    (cd "$out" && sha256sum "$archive_name" > "$archive_name.sha256")
else
    (cd "$out" && shasum -a 256 "$archive_name" > "$archive_name.sha256")
fi

echo "packaged $archive_path"
echo "checksum $out/$archive_name.sha256"
