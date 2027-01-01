# chardet

Native Zig port of the byte-buffer detection API from
[jschardet 3.1.4](https://github.com/aadsm/jschardet), pinned by VS Code.
It runs the escape, multibyte, single-byte and Latin-1 probers on one
sample. The result holds a static encoding name and a confidence score.

```zig
const chardet = @import("chardet");
const result = try chardet.detect(bytes, .{
    .detect_encodings = &.{ "UTF-8", "SHIFT_JIS", "EUC-JP" },
});
```

Omit the options fields to use all probers and the default threshold of
0.20. An explicit candidate list lowers the default threshold to zero.
Unsupported candidates return `error.UnsupportedEncoding`. Insufficient
evidence returns `null`. Callers choose the sample size and fallback.
This package implements `detect`. It does not expose the JavaScript
incremental detector, debug logger or ranked `detectAll` API.

Run `zig build chardet-test` at the checkout root. The model data is
checked in. To regenerate it, unpack the jschardet 3.1.4 npm tarball,
verify the integrity against `vscode/pnpm-lock.yaml`, then run
`node chardet/generate.cjs /path/to/unpacked/package`.

## Attribution

This Zig adaptation and the derived tables are distributed under the
GNU Lesser General Public License version 2.1 or later. See LICENSE.
The original code is the Mozilla Universal charset detector.
Portions copyright (C) 2001 Netscape Communications Corporation.
All rights reserved. Contributors include Shy Shalom (original C code),
Mark Pilgrim (Python port), António Afonso (JavaScript port),
Markus Ast, Leon and Jérôme Desboeufs.
