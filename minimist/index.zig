//! Standalone Zig port of `minimist` 1.2.8, the argument parser locked by
//! VS Code's `pnpm-lock.yaml` and imported by
//! `src/vs/platform/environment/node/argv.ts`.
//!
//! Upstream: https://github.com/minimistjs/minimist/blob/v1.2.8/index.js
//! License: MIT. See `README.md` for the source map, adaptations and test
//! instructions; `test/reference/` vendors the exact JavaScript release and
//! the shared conformance vectors.
//!
//! ```zig
//! var parsed = try minimist.parse(allocator, args, .{ .boolean = &.{"help"} });
//! defer parsed.deinit();
//! const help = parsed.get("help");
//! ```

const parser = @import("src/parser.zig");

/// Parses `args` with minimist 1.2.8 semantics.
pub const parse = parser.parse;

/// Parser options (`opts` in upstream `index.js`).
pub const Options = parser.Options;

/// `opts.alias` entry.
pub const Alias = parser.Alias;

/// `opts.default` entry.
pub const Default = parser.Default;

/// Context-carrying `opts.unknown` callback.
pub const Unknown = parser.Unknown;

/// Owned parse result with an internal arena and a `deinit` that frees it.
pub const Parsed = parser.Parsed;

/// Alias for `Parsed`.
pub const Result = parser.Result;

/// Parsed value tree (`boolean`, `number`, `string`, `null`, `array`, `object`).
pub const Value = parser.Value;

/// Ordered object node used by `Value.object`.
pub const Object = parser.Object;

/// Upstream `isNumber` predicate for string arguments.
pub const isNumberString = parser.isNumberString;
