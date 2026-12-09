#!/bin/sh
# Install Minecode for the current user.
#
# Usage:
#   scripts/install.sh             install the latest stable release
#   scripts/install.sh --prerelease install the latest published main build
#   scripts/install.sh --local     build this checkout with ReleaseFast and
#                                  install that build instead
#
# --local must run from the repository root. All modes install the launcher at
# <output-dir>/bin/minecode and the package under <output-dir>/opt/minecode.
# The default output directory is ~/.local.
set -eu

fail() {
    printf '%s\n' "$*" >&2
    exit 1
}

# Extract a release zip. Git Bash resolves a PATH `tar.exe` to GNU tar, which
# cannot read zip archives. Prefer unzip; on Windows fall back to the system
# bsdtar (System32) by absolute path, then to PowerShell's Expand-Archive.
extract_zip() {
    if command -v unzip >/dev/null 2>&1; then
        unzip -q "$1"
        return
    fi
    if [ -n "${SYSTEMROOT:-}" ] && command -v cygpath >/dev/null 2>&1; then
        win_tar=$(cygpath -u "$SYSTEMROOT\\System32\\tar.exe" 2>/dev/null || true)
        if [ -n "$win_tar" ] && [ -x "$win_tar" ]; then
            "$win_tar" -xf "$1"
            return
        fi
    fi
    if command -v powershell.exe >/dev/null 2>&1; then
        powershell.exe -NoLogo -NoProfile -NonInteractive -Command \
            "Expand-Archive -LiteralPath '$1' -DestinationPath . -Force"
    elif command -v pwsh.exe >/dev/null 2>&1; then
        pwsh.exe -NoLogo -NoProfile -NonInteractive -Command \
            "Expand-Archive -LiteralPath '$1' -DestinationPath . -Force"
    else
        fail "unzip, Windows tar or PowerShell is required to extract $1"
    fi
}

usage() {
    cat <<'EOF'
Usage: scripts/install.sh [--local | --prerelease] [--output-dir DIR]

Install Minecode for the current user.

  (no option)  Download and install the latest stable release.
  --prerelease Install the newest published main-branch build (requires jq
               or Python 3 to read the release metadata).
  --local      Build the current checkout with -Doptimize=ReleaseFast and
               install it to <output-dir>/opt/minecode/minecode-local-<target>.
               Run this from the repository root.
  --output-dir DIR
               Install under DIR instead of ~/.local.

All modes install the launcher under <output-dir>/bin/minecode.
EOF
}

mode=download
output_dir=
while [ "$#" -gt 0 ]; do
    case "$1" in
        --local)
            [ "$mode" = download ] || fail "--local and --prerelease cannot be combined or repeated"
            mode=local ;;
        --prerelease)
            [ "$mode" = download ] || fail "--local and --prerelease cannot be combined or repeated"
            mode=prerelease ;;
        --output-dir)
            [ -z "$output_dir" ] || fail "Duplicate --output-dir"
            [ "$#" -ge 2 ] && [ -n "$2" ] || fail "--output-dir requires a directory"
            case "$2" in --*) fail "--output-dir requires a directory" ;; esac
            output_dir=$2
            shift ;;
        -h|--help) usage; exit 0 ;;
        *) usage >&2; fail "Unknown argument: $1" ;;
    esac
    shift
done

case "$(uname -s)-$(uname -m)" in
    Darwin-arm64) target=macos-arm64 ;;
    Linux-x86_64) target=linux-x86_64 ;;
    Linux-aarch64) target=linux-aarch64-musl ;;
    MINGW*-x86_64|MSYS*-x86_64) target=windows-x86_64 ;;
    *) fail "No shell installer for this platform. See https://github.com/chendesheng/minecode/releases" ;;
esac

executable=minecode
if [ "$target" = windows-x86_64 ]; then
    executable=minecode.exe
fi
if [ -n "$output_dir" ]; then
    mkdir -p -- "$output_dir"
    output_dir=$(unset CDPATH; cd -- "$output_dir" && pwd -P)
else
    output_dir=${HOME:?}/.local
fi
root=$output_dir/opt/minecode
bin=$output_dir/bin
launcher=$bin/minecode
mkdir -p "$root" "$bin"

work=
lock=
rollback=
package=
cleanup() {
    # Restore a previous local build if publishing failed after moving it aside.
    if [ -n "${rollback:-}" ] && [ -n "${package:-}" ] && [ -d "$rollback" ]; then
        rm -rf "$root/${package:?}"
        mv "$rollback" "$root/$package" 2>/dev/null || true
    fi
    if [ -n "${work:-}" ]; then
        rm -rf "$work"
    fi
    if [ -n "${lock:-}" ]; then
        rmdir "$lock" 2>/dev/null || true
    fi
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM

# The rolling nightly release title identifies the published commit. Select
# only its checksum-paired archive, even while a new set is being uploaded.
pick_prerelease() {
    if command -v jq >/dev/null 2>&1; then
        parser=jq
    elif command -v python3 >/dev/null 2>&1; then
        parser=python3
    elif command -v python >/dev/null 2>&1 && python -c 'import sys; sys.exit(sys.version_info.major != 3)'; then
        parser=python
    else
        fail "--prerelease requires jq or Python 3"
    fi

    # CI runners share unauthenticated API rate limits. Authenticate only
    # the metadata request when explicitly supplied a read-only token.
    set --
    if [ -n "${MINECODE_GITHUB_TOKEN:-}" ]; then
        set -- -H "Authorization: Bearer $MINECODE_GITHUB_TOKEN"
    fi
    curl -fLSs --retry 2 "$@" -o nightly.json \
        "https://api.github.com/repos/chendesheng/minecode/releases/tags/nightly" ||
        fail "Could not fetch Minecode nightly prerelease metadata"

    if [ "$parser" = jq ]; then
        jq -er --arg target "$target" --arg ext "$extension" '
            select(.tag_name == "nightly" and .prerelease == true and
                   .draft == false and .published_at != null)
            | select(.name | test("^Main build [0-9a-f]{40}$"))
            | .name[11:] as $sha
            | $sha[0:12] as $short
            | [.assets[] | select(.state == "uploaded") | .name] as $names
            | [ $names[] as $file
                | select($file | test("^[A-Za-z0-9._-]+$") and startswith("minecode-")
                          and endswith("-g" + $short + "-" + $target + "." + $ext))
                | select($names | index($file + ".sha256") != null)
                | $file ]
            | select(length == 1) | [$sha, .[0]] | join(" ")
        ' nightly.json
    else
        "$parser" -c '
import json, re, sys

target, extension = sys.argv[1:3]
with open("nightly.json", encoding="utf-8") as response:
    release = json.load(response)
match = re.fullmatch(r"Main build ([0-9a-f]{40})", release["name"])
if not (release["tag_name"] == "nightly" and release["prerelease"]
        and not release["draft"] and release["published_at"] and match):
    sys.exit(1)
sha = match[1]
suffix = "-g" + sha[:12] + "-" + target + "." + extension
assets = {a["name"] for a in release["assets"] if a["state"] == "uploaded"}
candidates = [name for name in assets
              if re.fullmatch(r"[A-Za-z0-9._-]+", name)
              and name.startswith("minecode-") and name.endswith(suffix)
              and name + ".sha256" in assets]
if len(candidates) != 1:
    sys.exit(1)
print(sha, candidates[0])
' "$target" "$extension"
    fi
}

if [ "$mode" = local ]; then
    repo_root=
    if [ -f build.zig ] && [ -f src/main.zig ]; then
        repo_root=$(pwd)
    else
        script_dir=$(unset CDPATH; cd -- "$(dirname -- "$0")" 2>/dev/null && pwd) || script_dir=
        if [ -n "${script_dir:-}" ] && [ -f "$script_dir/../build.zig" ]; then
            repo_root=$(unset CDPATH; cd -- "$script_dir/.." && pwd)
        fi
    fi
    [ -n "$repo_root" ] || fail "Cannot find the Minecode checkout. Run from the repository root: ./scripts/install.sh --local"
    command -v zig >/dev/null 2>&1 || fail "zig is not on PATH; install Zig 0.17 first"

    missing=
    for required in vscode/src/vs vscode-textmate/package.json third_party/oniguruma/src ui/third_party/libwcwidth; do
        if [ ! -e "$repo_root/$required" ]; then
            missing=$required
            break
        fi
    done
    if [ -n "$missing" ]; then
        fail "Missing $missing. Initialize the submodules first: git submodule update --init --depth 1 vscode vscode-textmate third_party/oniguruma ui/third_party/libwcwidth"
    fi

    version=local
    # A native Linux/arm64 build is glibc, not the musl release target.
    local_target=$target
    if [ "$target" = linux-aarch64-musl ]; then
        local_target=linux-aarch64
    fi
    package=minecode-$version-$local_target
    work=$(mktemp -d "$root/.install.XXXXXXXX")
    # Always stage from scratch. An incremental zig-out may still contain
    # language servers or build dependencies from an earlier full fixture.
    set -- install
    if [ -f "$repo_root/zig-out/lib/minecode/extensionHost.mjs" ]; then
        set -- "$@" host
    fi
    printf 'Building Minecode with ReleaseFast in %s...\n' "$repo_root"
    (cd "$repo_root" && zig build "$@" -Doptimize=ReleaseFast --prefix "$work/$package")
    [ -x "$work/$package/bin/$executable" ] || fail "Build did not stage the Minecode executable"
    [ -d "$work/$package/share/minecode/extensions" ] || fail "Build did not stage the built-in extension catalog"
    cd "$work"
else
    releases=https://github.com/chendesheng/minecode/releases
    extension=tar.gz
    if [ "$target" = windows-x86_64 ]; then
        extension=zip
    fi
    work=$(mktemp -d "$root/.install.XXXXXXXX")
    cd "$work"

    if [ "$mode" = prerelease ]; then
        printf 'Looking up the nightly release...\n' >&2
        selection=$(pick_prerelease) || fail "No complete published main-branch prerelease found for $target"
        IFS=' ' read -r sha archive <<EOF
$selection
EOF
        # Revalidate the commit and archive at the shell/download boundary.
        tag=nightly
        [ "${#sha}" -eq 40 ] || fail "Invalid nightly commit: $sha"
        case "$sha" in *[!0-9a-f]*) fail "Invalid nightly commit: $sha" ;; esac
        short_commit=$(printf '%s' "$sha" | cut -c1-12)
        case "$archive" in *[!A-Za-z0-9._-]*) fail "Invalid prerelease archive: $archive" ;; esac
        case "$archive" in
            minecode-*-g"$short_commit"-"$target"."$extension") ;;
            *) fail "Unexpected prerelease archive: $archive" ;;
        esac
        package=${archive%.$extension}
        version=${package#minecode-}
        version=${version%-$target}
    else
        printf 'Looking up the latest stable release...\n' >&2
        latest=$(curl -fsSLI -o /dev/null -w '%{url_effective}' "$releases/latest")
        tag=${latest##*/}
        version=${tag#v}
        case "$tag" in v?*) ;; *) fail "Unexpected release URL: $latest" ;; esac
        case "$version" in *[!A-Za-z0-9._-]*) fail "Invalid release tag: $tag" ;; esac
        package=minecode-$version-$target
        archive=$package.$extension
    fi

    if [ ! -d "$root/$package" ]; then
        printf 'Downloading %s...\n' "$archive" >&2
        # Keep the byte-based progress bar on the terminal, not in CI logs.
        # stderr remains a terminal even when the installer is piped into sh.
        if [ -t 2 ]; then
            curl -fL --progress-bar --retry 2 -o "$archive" "$releases/download/$tag/$archive"
        else
            curl -fLSs --retry 2 -o "$archive" "$releases/download/$tag/$archive"
        fi
        printf 'Verifying checksum...\n' >&2
        curl -fLSs --retry 2 -o "$archive.sha256" "$releases/download/$tag/$archive.sha256"
        if command -v sha256sum >/dev/null 2>&1; then
            sha256sum -c "$archive.sha256"
        else
            shasum -a 256 -c "$archive.sha256"
        fi
        printf 'Extracting %s...\n' "$archive" >&2
        case "$archive" in
            *.zip) extract_zip "$archive" ;;
            *) tar -xzf "$archive" ;;
        esac
        [ -x "$package/bin/$executable" ] && [ -d "$package/share/minecode/extensions" ] || fail "Incomplete release in $archive"
    else
        printf 'Reusing installed package %s...\n' "$package" >&2
    fi
fi

printf 'Installing launcher...\n' >&2
# Serialize publishing so simultaneous installers cannot nest package directories.
lock_dir=$root/.publish-lock
mkdir "$lock_dir" 2>/dev/null || fail "Another install is publishing in $root. Retry shortly."
lock=$lock_dir

marker='# Minecode Git Bash launcher (generated by scripts/install.sh)'
if [ "$target" = windows-x86_64 ] && [ -e "$launcher.exe" ]; then
    fail "Existing executable at $launcher.exe. Move it before running the installer."
fi
if [ -L "$launcher" ]; then
    case "$(readlink "$launcher")" in
        "$root"/minecode-*/bin/minecode) ;;
        *) fail "Existing launcher belongs to another installation: $launcher" ;;
    esac
elif [ -e "$launcher" ]; then
    if [ "$target" != windows-x86_64 ] || [ ! -f "$launcher" ] || [ "$(sed -n '2{p;q;}' "$launcher")" != "$marker" ]; then
        fail "Existing file at $launcher. Move it before running the installer."
    fi
fi

if [ "$mode" = local ]; then
    # Replace the previous local build; cleanup restores it if publishing fails.
    if [ -d "$root/$package" ]; then
        rollback=$work/previous
        rm -rf "$rollback"
        mv "$root/$package" "$rollback" || fail "Could not move the existing $root/$package aside"
    fi
    mv "$package" "$root/$package" || fail "Could not install $root/$package"
elif [ ! -d "$root/$package" ]; then
    mv "$package" "$root/$package"
fi

program=$root/$package/bin/$executable
[ -x "$program" ] && [ -d "$root/$package/share/minecode/extensions" ] || fail "Incomplete installation in $root/$package"

if [ "$target" = windows-x86_64 ]; then
    # Git Bash can emulate symlinks by copying the exe away from its runtime assets.
    {
        printf '%s\n' '#!/bin/sh' "$marker"
        printf '%s\n' 'prefix=$(unset CDPATH; cd -- "$(dirname -- "$0")/.." && pwd)'
        printf 'exec "$prefix/opt/minecode/%s/bin/minecode.exe" "$@"\n' "$package"
    } > "$work/minecode"
    chmod +x "$work/minecode"
else
    ln -s "$program" "$work/minecode"
fi
mv -f "$work/minecode" "$launcher" || fail "Could not install launcher at $launcher"

if [ "$mode" = local ] && [ -n "$rollback" ]; then
    old_build=$rollback
    rollback=
    rm -rf "$old_build"
fi

if [ "$mode" = local ]; then
    printf 'Installed locally built Minecode (ReleaseFast) at %s\n' "$launcher"
    if [ ! -d "$root/$package/lib/minecode" ]; then
        printf '%s\n' 'Note: the Node extension host was not installed (run "zig build host" before this script to include it).'
    fi
else
    printf 'Installed Minecode %s at %s\n' "$version" "$launcher"
fi
case ":${PATH:-}:" in
    *":$bin:"*) ;;
    *) printf 'Add this directory to PATH to use minecode from your shell: %s\n' "$bin" ;;
esac
