# minimist 1.2.8 — Zig port

Standalone Zig port of [`minimist` 1.2.8](https://github.com/minimistjs/minimist/tree/v1.2.8),
the argument parser locked by the desktop CLI's `pnpm-lock.yaml` and imported by
[`src/vs/platform/environment/node/argv.ts`](../vscode/src/vs/platform/environment/node/argv.ts).

This package is outside `src/` and has no filesystem, editor or terminal
dependencies. It only needs an allocator, argument strings and parser options.

## Upstream and license

- Upstream release: `minimist@1.2.8` (npm `index.js`).
- Upstream source: <https://github.com/minimistjs/minimist/blob/v1.2.8/index.js>
- License: MIT, Copyright (c) 2013 James Halliday (mail@substack.net). See
  [`test/reference/LICENSE`](test/reference/LICENSE).
- The exact JavaScript implementation is vendored as
  [`test/reference/minimist.js`](test/reference/minimist.js) (release body with
  an MIT attribution header prepended) and is the conformance oracle for the
  Zig port. `THIRD_PARTY_NOTICES.md` at the repository root should record the
  same pin and attribution when the lead wires this package.

## Public API

The package root (`minimist/index.zig`) exports:

```zig
pub fn parse(allocator: Allocator, args: []const []const u8, options: Options) Allocator.Error!Parsed;

pub const Options = struct {
    string: []const []const u8 = &.{},          // opts.string (single or list upstream)
    boolean: []const []const u8 = &.{},         // opts.boolean (list form)
    all_boolean: bool = false,                  // opts.boolean === true
    alias: []const Alias = &.{},                // opts.alias
    default: []const Default = &.{},            // opts.default
    unknown: ?*const fn (arg: []const u8) bool = null,   // opts.unknown
    unknown_context: ?Unknown = null,           // context-carrying opts.unknown
    stop_early: bool = false,                   // opts.stopEarly
    double_dash: bool = false,                  // opts['--']
};

pub const Alias = struct { name: []const u8, aliases: []const []const u8 };
pub const Default = struct { key: []const u8, value: Value };
pub const Unknown = struct {
    context: ?*anyopaque = null,
    callback: *const fn (context: ?*anyopaque, arg: []const u8) bool,
    pub fn call(self: Unknown, arg: []const u8) bool;
};

pub const Value = union(enum) {
    null,
    boolean: bool,
    number: f64,
    string: []const u8,
    array: []const Value,
    object: *Object,

    pub fn get(self: Value, key: []const u8) ?Value;
    pub fn isArray(self: Value) bool;
    pub fn toStrings(self: Value, allocator: Allocator) ![]const []const u8;
    pub fn eql(a: Value, b: Value) bool;
    pub fn jsonStringify(self: Value, jws: anytype) !void;
};

pub const Object = struct {
    entries: std.ArrayList(Entry) = .empty,
    pub const Entry = struct { key: []const u8, value: Value };
    pub fn get(self: *const Object, key: []const u8) ?Value;
    pub fn getPtr(self: *Object, key: []const u8) ?*Value;
    pub fn count(self: *const Object) usize;
};

pub const Parsed = struct {
    pub fn deinit(self: *Parsed) void;
    pub fn value(self: *const Parsed) Value;       // top-level argv object
    pub fn object(self: *const Parsed) *Object;
    pub fn get(self: *const Parsed, key: []const u8) ?Value;
    pub fn positionals(self: *const Parsed, allocator: Allocator) ![]const []const u8;
    pub fn topLevelKeys(self: *const Parsed, allocator: Allocator) ![]const []const u8;
    pub fn setBoolean(self: *Parsed, key: []const u8, value: bool) !void;
};
pub const Result = Parsed;                          // alias
pub fn isNumberString(string: []const u8) bool;     // upstream isNumber for strings
```

`Parsed` owns an internal arena. `deinit` frees every key, string, array and
object reachable from `value()`; arguments and option slices are only borrowed
for the duration of `parse`. A `Parsed` must not be copied (one `deinit` per
`parse`).

`Options.unknown` is the plain minimist callback; `unknown_context` is an
additional form that carries a context pointer (the conformance tests use it to
record calls). When both are set, `unknown_context` wins. A callback returning
`false` drops the argument, exactly like upstream.

The result accessors go beyond upstream `index.js` and exist for the VS Code
`argv.ts` port: `positionals` stringifies `_` (mapping numbers the way
JavaScript `String()` does), `topLevelKeys` exposes the own keys for unknown
option reporting, and `setBoolean` reproduces the `parsedArgs[noKey] = true`
assignment VS Code performs after extracting declared `--no-*` booleans.

## Source map

| Upstream `index.js` | Zig |
| --- | --- |
| `hasKey` | `Parser.hasKey` |
| `isNumber` | `isNumberString` + `isDecimalNumber` / `isHexString` |
| `isConstructorOrProto` | `isPrototypeKey` |
| `setKey` | `Parser.setKey` |
| `setArg` | `Parser.setArg` |
| alias table construction | `Parser.init` |
| boolean pre-seeding (`Object.keys(flags.bools).forEach`) | `Parser.init` |
| short-flag loop (`/-?\d+.../`, `\W`, `-f-`, `-f=`, `-f123`) | `Parser.runShort` |
| inline / `--no-` / long / positional branches | `Parser.run` |
| defaults loop | `Parser.run` |
| `--` split and `opts['--']` | `Parser.run` |
| `opts.unknown` callback | `Options.unknown`, `Options.unknown_context` |

## Tests

From the repository root:

```sh
zig build minimist-test --summary all
node minimist/test/reference/run.mjs
```

- `test/tests.zig` is the aggregator registered in `build.zig`; every upstream
  `test/*.js` basename has a matching `.test.zig` file (`all_bool`, `bool`,
  `dash`, `default_bool`, `dotted`, `kv_short`, `long`, `num`, `parse`,
  `parse_modified`, `proto`, `short`, `stop_early`, `unknown`, `whitespace`).
- `test/cases.zig` converts the expected JSON object into the port's `Value`
  tree and provides the `unknown` recorder.
- `test/conformance.test.zig` embeds `test/reference/cases.json` with
  `@embedFile` and replays all 138 shared vectors.
- `test/reference/run.mjs` executes the same `cases.json` through the vendored
  JavaScript release. `node test/reference/run.mjs --update` regenerates the
  expected values from that release.
- `test/parser.test.zig` and `test/result.test.zig` cover the parser number
  rules, `String()` formatting and the integration helpers.

All tests use `std.testing.allocator`; every `Parsed` is deinit'ed, so the
build reports leaks as failures.

## Deliberate adaptations and remaining gaps

The parser is a line-for-line port otherwise. These are the intentional
differences, with their behavioral impact:

1. **Typed tree instead of JavaScript objects.** `Value` only represents
   `null`, booleans, numbers, strings, arrays and objects. There is no
   `undefined`, function, `Date` or class value. Defaults are restricted to
   those JSON-compatible values. Numbers that are non-finite are kept in the
   tree (`NaN`/`Infinity`) but cannot be represented in `cases.json`.
2. **Prototype-free dotted keys.** `setKey` ignores path segments named
   `__proto__` or `constructor`, which is what upstream's
   `isConstructorOrProto` guard does for every object/array/primitive value
   minimist can create. The upstream `test/proto.js` expectations are ported
   as whole-tree assertions and the same vectors appear in `cases.json`.
   JavaScript's inherited `Object.prototype` members therefore cannot leak
   into the result.
3. **No JavaScript exceptions for malformed writes.** When a dotted path would
   descend through a scalar, `null`, or an array, upstream either throws a
   `TypeError` or attaches an expando property to an array; the Zig port stops
   the assignment and keeps the tree that was built so far. The JSON-visible
   result of the prototype tests is identical, but a caller that relies on the
   exception (or on array expando properties) will see different behavior. The
   same applies to malformed inline forms such as `--=x`, which upstream throws
   on.
4. **`hasKey` checks own keys only.** Upstream's `hasKey` uses JavaScript's
   `in`, so a `default` named `toString`, `valueOf`, `hasOwnProperty` (or
   another inherited `Object.prototype` member) is considered present and
   skipped. The Zig port would write such a default. Defaults through arrays
   are not indexed either. No supported CLI flag uses those names; the
   upstream tests do not cover them.
5. **Arguments are strings.** Upstream also accepts numbers in its argument
   array (the `already a number` test). This port's input is
   `[]const []const u8`, so that test uses the equivalent string spellings;
   both take the same `isNumber` coercion path.
6. **Ordering.** Objects preserve insertion order. JavaScript additionally
   sorts integer-like keys first (`{"2":...,"10":...}` order); comparisons in
   the shared conformance test are order-insensitive, and no parser decision
   depends on object key order.
7. **Byte-oriented flag scanning.** Short flags, the "last character", `\W` and
   the unanchored numeric suffix are evaluated on UTF-8 bytes; upstream uses
   UTF-16 code units. All real CLI flags are ASCII. Flag names containing
   newlines are treated as ordinary bytes, while upstream's regexes stop at a
   newline; this only affects malformed input.
8. **Defaults are copied, not shared.** Upstream assigns the same object/array
   reference to the option and every alias; this port clones the value for each
   insertion. Since the parser only mutates values it created itself, the
   visible result is the same, but post-parse mutation of a default array in
   JavaScript would affect aliases while it cannot here.
9. **Extra API surface for the argv port.** `all_boolean` maps
   `opts.boolean === true`, `double_dash` maps `opts['--']`,
   `unknown_context` carries callback state, and the `Parsed` helpers above are
   integration conveniences rather than upstream API.
10. **`String()` formatting of numbers in `toStrings`.** The helper emits the
    shortest round-tripping decimal, uses exponent form below `1e-6` and at
    `1e21`, and prints `"Infinity"`/`"-Infinity"`/`"NaN"`. Extreme values may
    differ from V8 in the last digit.

## Root build wiring

This package is self-contained and must not be added to `src/`. When the lead
wires it, the intended root changes are:

- `build.zig.zon`: add `.minimist = .{ .path = "minimist" }` to
  `.dependencies`.
- `build.zig`: create the module with the package's `index.zig` root and import
  it as `minimist` into the argv/CLI modules:
  `const minimist = b.dependency("minimist", .{ .target = target, .optimize = optimize }).module("minimist");`
  then `module.addImport("minimist", minimist);`.
- Run the port's tests from the normal test target by adding a test artifact
  whose module root is `minimist/test/tests.zig` and which imports the
  `minimist` module built above. The package's own `zig build test` runs the
  same aggregator (`test/tests.zig`).
