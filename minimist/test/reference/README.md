# minimist 1.2.8 reference

This directory vendors the exact JavaScript implementation used as the
conformance oracle for the Zig port.

| File | Source |
| --- | --- |
| `minimist.js` | `index.js` from the `minimist@1.2.8` npm release with only the MIT attribution comment prepended. Body is byte-identical to npm `index.js` (sha256 `9cf5e83d36697a92d8af11e000f513ac30a3464bbb024850f9ffdeb1edf59848`). |
| `LICENSE` | `LICENSE` from the same release (verbatim). |
| `cases.json` | Shared argv/options vectors and the values produced by `minimist.js`. |
| `run.mjs` | Node runner that checks `minimist.js` against `cases.json`. |

Upstream: <https://github.com/minimistjs/minimist/tree/v1.2.8>.
License: MIT, Copyright (c) 2013 James Halliday (mail@substack.net).

## Running

From the `minimist/` package directory:

```sh
node test/reference/run.mjs
```

The runner reads `cases.json`, executes every case through `minimist.js`, and
fails with a case-by-case report if any parsed value or `unknown` callback call
differs.

`--update` rewrites `expected` and `unknownCalls` from the vendored release:

```sh
node test/reference/run.mjs --update
```

Use it only together with a review of the resulting `cases.json` diff; the Zig
port is compared against those values by `test/conformance.test.zig`.

## Case format

```json
{
  "name": "bool: alias explicit true (short)",
  "argv": ["-h", "true"],
  "options": {
    "boolean": ["h"],
    "string": ["s"],
    "alias": { "h": ["herp"] },
    "default": { "verbose": false, "maybe": null },
    "stopEarly": true,
    "--": true
  },
  "unknown": { "returns": false },
  "unknownCalls": ["--derp"],
  "expected": { "h": true, "herp": true, "_": [] }
}
```

* `boolean` is either `true` for minimist's `boolean: true` (all booleans) or
  an array of names.
* Alias values are always arrays; minimist accepts a single string as well, and
  the normalised form keeps the Zig side simple.
* `default` may hold JSON scalars, arrays and objects. The Zig port copies
  those values into its arena instead of sharing JavaScript references.
* `unknown` is a JSON representation of a callback that records its calls and
  returns `returns`; `unknownCalls` is the expected call log.
* Values are compared through a JSON round-trip, so only JSON-expressible
  results are covered. Upstream's prototype tests create expando properties on
  arrays that JSON cannot represent; the visible tree still matches, and the
  Zig tests spell out the same expectations directly.

`cases.json` was produced by running the vendored release over the vectors
(including every vector in upstream `test/*.js`), not hand-written.
