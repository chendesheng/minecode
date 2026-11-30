#!/bin/sh
# Install the latest published Minecode release for the current user.
set -eu

fail() {
    printf '%s\n' "$*" >&2
    exit 1
}

install_minecode() {
    case "$(uname -s)-$(uname -m)" in
        Darwin-arm64) target=macos-arm64 ;;
        Linux-x86_64) target=linux-x86_64 ;;
        Linux-aarch64) target=linux-aarch64-musl ;;
        *) fail "No shell installer for this platform. See https://github.com/chendesheng/minecode/releases" ;;
    esac

    releases=https://github.com/chendesheng/minecode/releases
    latest=$(curl -fsSLI -o /dev/null -w '%{url_effective}' "$releases/latest")
    tag=${latest##*/}
    version=${tag#v}
    case "$tag" in v?*) ;; *) fail "Unexpected release URL: $latest" ;; esac
    case "$version" in *[!A-Za-z0-9._-]*) fail "Invalid release tag: $tag" ;; esac

    package=minecode-$version-$target
    archive=$package.tar.gz
    root=${HOME:?}/.local/opt/minecode
    bin=$HOME/.local/bin
    launcher=$bin/minecode
    mkdir -p "$root" "$bin"
    work=$(mktemp -d "$root/.install.XXXXXXXX")
    trap 'rm -rf "$work"' EXIT
    trap 'exit 1' HUP INT TERM
    cd "$work"

    if [ ! -d "$root/$package" ]; then
        for file in "$archive" "$archive.sha256"; do
            curl -fLSs --retry 2 -o "$file" "$releases/download/$tag/$file"
        done
        if command -v sha256sum >/dev/null 2>&1; then
            sha256sum -c "$archive.sha256"
        else
            shasum -a 256 -c "$archive.sha256"
        fi
        tar -xzf "$archive"
    fi

    # Serialize publishing so simultaneous installers cannot nest package directories.
    mkdir "$root/.publish-lock" 2>/dev/null || fail "Another install is publishing in $root. Retry shortly."
    trap 'rmdir "$root/.publish-lock"; rm -rf "$work"' EXIT

    if [ -L "$launcher" ]; then
        case "$(readlink "$launcher")" in
            "$root"/minecode-*/bin/minecode) ;;
            *) fail "Existing launcher belongs to another installation: $launcher" ;;
        esac
    elif [ -e "$launcher" ]; then
        fail "Existing file at $launcher. Move it before running the installer."
    fi
    if [ ! -d "$root/$package" ]; then
        mv "$package" "$root/$package"
    fi
    program=$root/$package/bin/minecode
    [ -x "$program" ] && [ -d "$root/$package/share/minecode/extensions" ] || fail "Incomplete installation in $root/$package"
    ln -s "$program" "$work/minecode"
    mv -f "$work/minecode" "$launcher"
    printf 'Installed Minecode %s at %s\n' "$version" "$launcher"
    case ":${PATH:-}:" in
        *":$bin:"*) ;;
        *) printf '%s\n' 'To use minecode from your shell, run: export PATH="$HOME/.local/bin:$PATH"' ;;
    esac
}

install_minecode
