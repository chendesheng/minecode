# Native In-Process JSON Language Service (Zig Port)

Use the `json_language_server` module with the sibling
[shared request types](../language-server/). Run `zig build json-language-server-test`
from the checkout root or `zig build test --cache-dir ../.zig-cache` here.
The standalone build uses system Oniguruma. Use `-Donig-include` and
`-Donig-lib` for nonstandard locations. The editor supplies its own bindings.

This directory contains the native in-process Zig port of VS Code's JSON language features stack:

- `jsonc-parser` (`4.0.0-next.1`, commit `6b7f476064b1c5b7d2d2a309ce97a4185d15b50c`)
- `vscode-json-languageservice` (`6.0.0-next.4`, commit `ba54161661e8e73b0ca1ba26c5b6bbf14ecd4f2e`)
- `vscode/extensions/json-language-features/server` & `client` behavior (commit `e31c2e52f563620846caab877103f630ea361b9c`)
- `JSON-Schema-Test-Suite` fixtures (commit `f6fd52a0a95472e079cbfc6ef7f089702b80e045`)

## Deliberate Adaptations

1. **Typed LSP requests in process.** The workbench handles request IDs and cancellation. The package needs no JSON-RPC transport or capability negotiation.
2. **UTF-8 everywhere:** All offsets, lengths, and character columns are 0-based UTF-8 byte counts (editor 1-based columns convert with `+1` at the boundary). Unpaired surrogate escapes (`\uD800`..`\uDFFF`) decode to `U+FFFD` (`0xEF 0xBF 0xBD`). Invalid raw UTF-8 produces a syntax/schema diagnostic rather than panicking.
3. **No document file reads:** `JsonService` operates exclusively on editor-handed owned UTF-8 buffers and incremental UTF-8 deltas. Only referenced `$schema` / `json.schemas` resources are loaded through the injected `SchemaRequestService`.
4. **Trust-gated schema fetching:** HTTP(S) schema requests are gated on `json.schemaDownload.enable`, workspace trust, and `json.schemaDownload.trustedDomains` (with upstream defaults). `http.proxy` and `http.proxyAuthorization` are forwarded; `http.proxyStrictSSL` is unsupported by `RequestService`. Unsaved open schema documents are not intercepted for `file:` schema reads.
5. **Runtime model:** Runs on one lazily-started `WorkerIo.Thread` owning a server-local `WorkerIo` backed by the workbench's shared `worker_io`. Blocking schema I/O uses `WorkerIo.workerCall`.

## Source Map

| Zig Path | Upstream Source |
|---|---|
| `jsonc-parser/src/impl/scanner.zig` | `node-jsonc-parser/src/impl/scanner.ts` |
| `jsonc-parser/src/impl/parser.zig` | `node-jsonc-parser/src/impl/parser.ts` |
| `jsonc-parser/src/impl/edit.zig` | `node-jsonc-parser/src/impl/edit.ts` |
| `jsonc-parser/src/impl/format.zig` | `node-jsonc-parser/src/impl/format.ts` |
| `jsonc-parser/src/stringIntern.zig` | `node-jsonc-parser/src/impl/string-intern.ts` |
| `jsonc-parser/src/main.zig` | `node-jsonc-parser/src/main.ts` |
| `vscode-json-languageservice/src/jsonLanguageTypes.zig` | `vscode-json-languageservice/src/jsonLanguageTypes.ts` (native UTF-8 types) |
| `vscode-json-languageservice/src/jsonSchema.zig` | `vscode-json-languageservice/src/jsonSchema.ts` |
| `vscode-json-languageservice/src/jsonContributions.zig` | `vscode-json-languageservice/src/jsonContributions.ts` |
| `vscode-json-languageservice/src/jsonLanguageService.zig` | `vscode-json-languageservice/src/jsonLanguageService.ts` |
| `vscode-json-languageservice/src/textDocument.zig` | Native UTF-8 `TextDocument` |
| `vscode-json-languageservice/src/uri.zig` | Schema URI resolution helpers (`vscode-uri` 3.2.0 semantics over `stdUri`) |
| `vscode-json-languageservice/src/parser/jsonParser.zig` | `vscode-json-languageservice/src/parser/jsonParser.ts` |
| `vscode-json-languageservice/src/services/*.zig` | `vscode-json-languageservice/src/services/*.ts` |
| `vscode-json-languageservice/src/services/schemas/*.zig` | `vscode-json-languageservice/src/services/schemas/*.ts` |
| `vscode-json-languageservice/src/utils/*.zig` | `vscode-json-languageservice/src/utils/*.ts` |
| `server/jsonService.zig` | `vscode/extensions/json-language-features/server/src/jsonServer.ts` |
| `server/languageModelCache.zig` | `vscode/extensions/json-language-features/server/src/languageModelCache.ts` |
| `src/vs/workbench/services/language/common/jsonSchemaRequestService.zig` | `vscode/extensions/json-language-features/client/src/jsonClient.ts` (schema I/O + trust) |
| `src/vs/workbench/services/language/common/jsonLanguageClient.zig` | In-process worker client (`WorkerIo.Thread` server thread + typed queues) |

## Licenses

Upstream MIT licenses are preserved in [`licenses/`](licenses/):
- `licenses/node-jsonc-parser-LICENSE.md`
- `licenses/vscode-json-languageservice-LICENSE.md`
- `licenses/json-schema-test-suite-LICENSE`
