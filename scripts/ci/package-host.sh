#!/usr/bin/env bash
# Run in a clean producer checkout. Preserve executable bits, dotfiles in
# search fixtures, and the paths used by Zig and the release license collector.
set -euo pipefail
out=dist/ci-host
mkdir -p "$out"

# Match installBuiltinExtensions in build.zig, including the data the unit
# tests scan directly. Bun also resolves its file: keytar mock from this tree.
shopt -s nullglob
tar -czf "$out/editor-assets.tar.gz" \
    vscode/LICENSE.txt vscode/product.json \
    vscode/extensions/*/{package.json,package.nls.json,*configuration.json} \
    vscode/extensions/*/{languages,syntaxes,snippets,themes,icons,fileicons} \
    vscode/extensions/git/resources \
    vscode/extensions/microsoft-authentication/packageMocks/keytar \
    vscode/src/vs/workbench/services/search/test/node/{fixtures,fixtures2} \
    vscode/src/vs/workbench/services/textfile/test/node/encoding/fixtures

bun host/build.js
bun host/build-builtin-extensions.js --portable
bun host/build-builtin-extensions.js --portable --gallery-extensions
# Archive the SDK inside extensions, but never the host/node_modules link
# or the producer's platform-specific development dependencies.
mkdir -p host/dist/msal
cp -R host/node_modules/@azure/msal-node-runtime/dist/{linux,macos,windows} host/dist/msal/
tar -czf "$out/extension-host.tar.gz" -C host/dist \
    extensionHost.mjs product.json extensions gallery-release-extensions msal
