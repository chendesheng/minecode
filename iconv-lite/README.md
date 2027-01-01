# iconv-lite for Zig

This standalone Zig 0.17 package implements buffer and stream conversion for
VS Code's file encoding picker. It has no runtime dependencies. The supported
set includes UTF-8, UTF-16 LE/BE, all 45 legacy encodings in the picker, and
their aliases. VS Code handles `utf8bom` as UTF-8 with the BOM option enabled.

## Use

Import the `iconv_lite` module from this package. Strings are UTF-8. The
caller owns each successful conversion and frees it with the same allocator.

```zig
const iconv = @import("iconv_lite");

const text = try iconv.decode(allocator, "\xd0\xf2\xc4\xbb", "gb18030");
defer allocator.free(text);
const bytes = try iconv.encode(allocator, text, "GB18030");
defer allocator.free(bytes);
```

Use `encodingExists(name)` to check a name. An unsupported name returns
`error.UnknownEncoding` from either conversion. Decoding strips a matching
UTF BOM. Use `encodeWithBOM(allocator, text, name, true)` to write one.
Legacy codecs follow iconv-lite's replacement behavior for unmappable text.
Automatic encoding detection and codecs outside the VS Code set are out
of scope.

## Streaming

Use `getDecoder` or `getEncoder` for incremental conversion. Each call writes
completed characters immediately to a caller-owned `std.Io.Writer`. Call
`end` once after the last chunk. A converter holds at most three unfinished
bytes and one pending Big5-HKSCS starter between writes. It owns no heap
memory. The caller flushes the destination writer.

```zig
var decoder = try iconv.getDecoder("gb18030", .{});
try decoder.write("\xd0", writer);
try decoder.write("\xf2\xc4\xbb", writer);
try decoder.end(writer); // 序幕
```

Use `decodeStream(reader, writer, name, .{})` or
`encodeStream(reader, writer, name, .{})` to consume a `std.Io.Reader`
through EOF. A converter's `stream(reader, writer)` can also finish a
partially written stream. Read and write failures propagate to the caller.
Discard the converter after an error. Incomplete encoded input is finalized
by the selected decoder. Encoders require valid UTF-8 by end of input.

The decoder strips one initial UTF BOM unless given `.{ .strip_bom = false }`.
With `.{ .add_bom = true }`, an encoder emits a UTF BOM on its first
`write`, even when the chunk is empty. A stream that receives no writes
emits no BOM. Minecode explicitly writes an empty chunk for empty snapshots
that require a BOM.

Zig emits complete UTF-8 scalars. In the pinned JavaScript bundle the output
buffer can truncate a GB18030 surrogate pair or a Big5-HKSCS sequence when
the last byte arrives alone. The Zig decoder preserves the complete result
across those splits, matching the reference's whole-buffer conversion.

## Source and tests

The reference is [iconv-lite 0.7.0](https://github.com/ashtuchkin/iconv-lite/tree/v0.7.0)
as bundled in [@vscode/iconv-lite-umd 0.7.1](https://github.com/microsoft/vscode-iconv-lite-umd).
See [LICENSE](LICENSE) for both MIT notices.

- `src/index.zig` handles names and the public API.
- `src/streams.zig` handles incremental input, UTF conversion and BOM options.
- `src/iconv.zig` ports the single-byte and multibyte codecs, including
  Big5-HKSCS character pairs and GB18030 four-byte ranges.
- `generate.cjs` serializes the reference library's initialized tables and
  aliases. The binary stores little-endian 32-bit words. Page directories
  contain word offsets into shared 256-entry pages. This avoids mutable
  global caches and a JavaScript dependency at startup.

From the Minecode checkout run `zig build iconv-lite-test`. Inside this
directory use `zig build test --cache-dir ../.zig-cache`. Tests compare
against the pinned JavaScript library's outputs, including a GB18030 sweep
of every Unicode scalar. The encoded and decoded hashes are independent
because a character can have multiple representations.

To regenerate tables and test vectors from the checkout root, run
`node iconv-lite/generate.cjs` with the pinned VS Code dependencies installed,
or pass the unpacked package path as the first argument. For example, in a
temporary directory run `npm pack @vscode/iconv-lite-umd@0.7.1 --ignore-scripts`
and unpack the tarball. Then run the following from the checkout root.

```sh
node iconv-lite/generate.cjs /path/to/unpacked/package
zig build iconv-lite-test
```
