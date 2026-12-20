# Runtime extension-host dependencies

`host/package.json` installs everything needed to **build** the pinned
extension host and its bundled extensions. `host/runtime/package.json` is the
smaller set that local builds and release archives install beside `lib/minecode/extensionHost.mjs`.

Runtime staging uses Bun 1.5+ (Node.js can still run `extensionHost.mjs` when
Bun is not installed):

```sh
bun install --production --ignore-scripts --frozen-lockfile
```

from this directory into the staged `lib/minecode`. Packages that only exist to
bundle `host/dist` or `host/dist/extensions` are deliberately absent:

- `esbuild` and `@esbuild/*` are the bundler.
- `@microsoft/*`, `@azure/*`, `@nevware21/*`, `@vscode/extension-telemetry` and
  `vscode-tas-client` are build inputs for bundled telemetry/authentication
  code. The native MSAL binaries are copied into the authentication extension.
- `@vscode/emmet-helper`, `emmet` and `@emmetio/*` are bundled into the pinned
  development Emmet fixture.
- `typescript` is a development build input; the released TypeScript and
  HTML language-feature packages are user downloads from Open VSX with their
  own SDKs. The shared TypeScript SDK is not installed in the archive.

Swift 2.18.1 loads `node-pty` from the application directory during activation.
Its npm tarball contains binaries for every platform. After Bun installs it,
`stage.mjs` keeps the license, package manifest, runtime JavaScript and
prebuilt files for the requested OS and CPU. This includes `spawn-helper`
on macOS and the ConPTY binaries on Windows. When updating `node-pty`,
check the file lists in `stage.mjs` against the new package.

Keep the runtime package versions in sync with the corresponding versions in
`host/package.json`, then regenerate this directory's `package-lock.json` with
`npm install --package-lock-only --ignore-scripts` (Bun consumes the same
lockfile).
