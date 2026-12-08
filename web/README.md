# minecode browser workbench

Live: <https://chendesheng.github.io/minecode/>

The demo boots a real Linux kernel using unkernel and runs the **native**
aarch64 minecode executable on a pty. Ghostty (`ghostty-web`) renders the
terminal in the browser. No editor-only WebAssembly build is needed.

The Pages workflow builds minecode with:

```sh
git submodule update --init --depth 1 vscode vscode-textmate third_party/oniguruma
zig build -Dtarget=aarch64-linux-musl -Doptimize=ReleaseSmall -Donig-static=true
```

It prepares `zig-out/pages` with the static page, native executable, pinned
Ghostty bundle, built-in declarative extension catalog (including the Seti
file icon theme), unkernel SDK, a custom Alpine EROFS image with `git` and the
complete Zig 0.17.1 aarch64-linux toolchain, ZLS 0.17.0 and Node.js 24
preinstalled (`web/build-alpine-git.mjs`), the packaged Node extension host,
and the IosevkaTerm Nerd Font.
The pinned Zig release is checksum-verified during the Pages build and
installed at `/opt/zig` with `/usr/bin/zig` on the guest PATH. In the integrated
terminal, run `zig version` or compile and run a Zig file:

```sh
zig build-exe -j1 -target aarch64-linux-musl -O ReleaseSmall hello.zig
./hello
```

Use `-j1` to limit compiler memory use in the 1 GiB VM. Project-specific
dependencies may still require network access.
Quick Open and workspace search use the bundled Zig and PCRE2 search engine;
the demo does not need a ripgrep executable.
The demo installs the executable, catalog and Node extension host runtime
under the same guest prefix as the native distribution. Node.js and ZLS are
on PATH. Installing `ziglang.vscode-zig` from Open VSX activates the Node
extension host with the preconfigured `/usr/bin/zig` and `/usr/bin/zls`
paths; it does not need to download the compiler or language server.
The Zig extension itself is not preinstalled.
See [the Pages workflow](../.github/workflows/pages.yml) for the asset staging
commands. Serve that complete directory over HTTP to run the demo locally:

```sh
python3 -m http.server -d zig-out/pages 8000
```

The Ghostty browser bundle is not checked in. The fetch script verifies the
pinned npm tarball and every extracted file against
[`ghostty-web.lock.json`](ghostty-web.lock.json). All page URLs are relative,
so the same assets work under a GitHub Pages project path.

The Alpine image is split into 8 MiB content-addressed HTTP assets with a
revalidated `alpine.json` manifest. Chunks are fetched and verified
independently with bounded concurrency and retries; the browser exposes them
to unkernel as a read-only in-memory disk. This avoids a large individual
mobile download and stale HTTP Range-request ETags across deployments.

The demo includes the native workbench shell, tabs, quick open, file watcher,
threading, Git Source Control (via the preinstalled `git` binary), Open VSX
gallery search/install (for themes, grammars, and snippets), and integrated
terminal. On startup it connects through a Wisp proxy (allowlisted to GitHub
and Open VSX) and runs a shallow `git clone --depth 1` of
`chendesheng/minecode` (falling back to a local Git-initialized sample
workspace if offline).

Supported URL parameters:
- `?repo=owner/name` or `?repo=owner/name@branch` (or a full `https://github.com/...` URL; `?repo=0` uses the local fallback workspace)
- `?file=path/to/file` — initial file to open in the cloned workspace
- `?wisp=wss://...` — override the Wisp proxy URL (`?wisp=0` or `?net=0` disables networking)

The former `/unkernel/` URL redirects to the Pages root.
