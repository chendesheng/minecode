#!/usr/bin/env bash
# Test the real bundled editor, PTY and Ghostty renderer using an isolated profile.
set -euo pipefail
cd "$(dirname "$0")/../.."
temp=$(mktemp -d /private/tmp/minecode-test.XXXXXXXX)
trap 'rm -rf -- "${temp:?}"' EXIT
app="$temp/Smoke.app"
cp -cR dist/Minecode.app "$app"
executable="$app/Contents/MacOS/Minecode"
[[ -x "$executable" && ! -e "$app/Contents/Resources/editor/bin" ]]
[[ ! -e "$app/Contents/Resources/ghostty/themes" && -d "$app/Contents/Resources/terminfo" ]]
[[ -z "$(find "$app" -type f \( -iname bun -o -iname minecode \) ! -path "$executable" -print)" ]]
host="$app/Contents/lib/minecode"
[[ ! -e "$app/Contents/share/minecode/extensions/microsoft-authentication" ]]
[[ ! -e "$host/extensions/microsoft-authentication" ]]
[[ -f "$host/extensions/github-authentication/dist/extension.js" ]]
[[ -z "$(find "$host/node_modules/@vscode" -name 'ripgrep*' -o -name spdlog)" ]]
[[ ! -e "$host/node_modules/katex" && ! -e "$host/node_modules/parse5" ]]
for js in bun node; do
    if command -v "$js" >/dev/null; then
        [[ "$(printf '%s' '\frac{1}{2}+x^2' | "$js" "$host/render-math.mjs")" == '1/2+x²' ]]
    fi
done
[[ "$("$executable" --version | sed -n '2p')" == "$(plutil -extract MinecodeRevision raw "$app/Contents/Info.plist")" ]]
variant=linked-release
if [[ ${1:-} == --debug ]]; then variant=linked-debug; fi
link="$PWD/.zig-cache/mac-app/$variant/macos-editor"
[[ ! -e "$link/libghostty_vt_shim.a" ]]
# Both APIs must come from the same Zig compilation unit in GhosttyKit.
ghostty_version=$(cat macos/ghostty-version)
kit="$PWD/.zig-cache/mac-app/ghostty-$ghostty_version/minecode-out"
nm -AgU "$kit/lib/libghostty-internal.a" | awk '
    $NF == "_ghostty_surface_new" { surface = $1 }
    $NF == "_minecode_vt_create" { terminal = $1 }
    END { exit !(surface != "" && surface == terminal) }
'
macos/compile.sh "$executable" "$link" -DMINECODE_SMOKE macos/Tests/Smoke.swift
codesign --force --sign - "$app"

export MINECODE_PORTABLE="$temp/profile" VSCODE_APPDATA="$temp/profile"
export MINECODE_SMOKE_GHOSTTY_VERSION="$ghostty_version"
mkdir -p "$MINECODE_PORTABLE/user-data/User" "$MINECODE_PORTABLE/workspace"
cd "$MINECODE_PORTABLE"
echo '{"editor.fontFamily":"Menlo","editor.fontSize":16}' >user-data/User/settings.json
printf '%s\n' 'Minecode desktop smoke test' 'Hello 世界' 'Right click for context menu' >"Roy's desktop.txt"
cp "Roy's desktop.txt" workspace/desktop.txt
cp "$OLDPWD/macos/Minecode.png" logo.png
# Simulate the limited PATH inherited from Finder.
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
MINECODE_SMOKE_TARGET="$PWD/Roy's desktop.txt" "$executable"
echo '{"terminal.integrated.defaultProfile.osx":"bash"}' >user-data/User/settings.json
MINECODE_SMOKE_TARGET="$PWD/workspace" "$executable"
MINECODE_SMOKE_TARGET="$PWD/logo.png" "$executable"
