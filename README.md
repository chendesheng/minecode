<div align="center">

<img src="docs/images/logo.jpg" alt="minecode" width="300">

**VSCode editor in terminal.**

[![CI](https://img.shields.io/github/actions/workflow/status/chendesheng/minecode/ci.yml?style=flat-square&logo=githubactions&logoColor=white)](https://github.com/chendesheng/minecode/actions/workflows/ci.yml)
[![Release](https://img.shields.io/github/v/release/chendesheng/minecode?style=flat-square)](https://github.com/chendesheng/minecode/releases)
[![Live demo](https://img.shields.io/badge/live_demo-open-2ea44f?style=flat-square)](https://chendesheng.github.io/minecode/)
[![Zig](https://img.shields.io/badge/zig-0.17-f7a41d?style=flat-square&logo=zig&logoColor=white)](https://ziglang.org/)
[![License: MIT](https://img.shields.io/badge/license-MIT-blue?style=flat-square)](LICENSE)
[![Platforms](https://img.shields.io/badge/platform-linux_%7C_macos_%7C_windows-lightgrey?style=flat-square)](https://github.com/chendesheng/minecode/releases)

</div>

**minecode** ports VSCode into native Zig
> **Live demo** — [try minecode in your browser](https://chendesheng.github.io/minecode/)
> (native aarch64 binary on Linux via unkernel + Ghostty, with live GitHub repository cloning).

## Quick start

**Install**

```sh
# macOS Apple Silicon, Linux x86_64/ARM64, or Windows x86_64 in Git Bash
curl --proto '=https' --tlsv1.2 -fsSL https://raw.githubusercontent.com/chendesheng/minecode/main/scripts/install.sh | sh

```

```sh
# nightly build
curl --proto '=https' --tlsv1.2 -fsSL https://raw.githubusercontent.com/chendesheng/minecode/main/scripts/install.sh | sh -s -- --prerelease
```

**Build from source** (requires Zig 0.17+):

```sh
git clone https://github.com/chendesheng/minecode.git
cd minecode
git submodule update --init --depth 1 vscode third_party/oniguruma ui/third_party/ImageMagick ui/third_party/zlib ui/third_party/libpng ui/third_party/libjpeg-turbo ui/third_party/libtiff ui/third_party/lunasvg
scripts/install.sh --local                     # install ReleaseFast without debug info to ~/.local
```

## Usage
`minecode --help`

If an open text file is deleted, its tab name appears crossed out in the
theme’s error color. Saving or recreating the file clears the decoration.
Set `workbench.editor.decorations.colors` to `false` to keep the original
tab color. Strikethrough requires terminal support.

## License

[MIT](LICENSE). Upstream VS Code is MIT licensed; bundled third-party licenses
are listed in [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md). Independent
port, not affiliated with Microsoft.

<div align="center">
<sub>Built on pinned VS Code 1.147.0. VS Code is a trademark of Microsoft.</sub>
</div>
