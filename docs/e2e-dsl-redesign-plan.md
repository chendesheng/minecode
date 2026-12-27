# E2E DSL Syntax Redesign Plan

## Goal

Replace the organically grown E2E script syntax (`scripts/e2e/dsl.zig`) with a clean,
consistent, programming-language-like DSL that:

- Stays intentionally simple: straight-line scripts with **no** `if`/`for`/`while`, **no**
  variables, **no** user-defined functions, and **no** arithmetic.
- Has an **unambiguous BNF grammar** and a tiny, fixed AST that requires **zero**
  backtracking or re-parsing.
- Models domain entities as **typed objects** (`app`, `screen`, `cursor`, `file`,
  `clipboard`, `process`, `sh`, `fswatch`), so adding
  new objects, properties, or methods never requires changing the lexer, parser, or AST.
- Eliminates CLI `--flag` soup, unquoted-string ambiguity, and conflated wait/hold timing.
- Preserves 100% of current test capabilities, pre-launch static validation (`--check`),
  and TextMate embedded-language highlighting across all 142 `.e2e` scripts.

---

## 1. Audit of the Current DSL

Across the 142 scripts in `scripts/e2e/` (~1,937 `expect`, ~350 `expect-not`, ~1,144
`type`, ~359 `file`, ~344 `click`, ~187 `expect-all`), five incompatible paradigms coexist:

1. **Shell-CLI commands with `--flags` and unquoted arguments**:
   - `file hello.txt "Hello\n"` (no parens, unquoted path) vs
     `expect file("hello.txt") equals "Hello\n"` (parens, quoted path).
   - `click` takes `--count 2`, while `scroll` rejects `--count` and takes a trailing
     positional integer (`scroll .editor, text="x" down 3`).
2. **Bare comparisons without `expect`**:
   - `parseLine` (`scripts/e2e/dsl.zig:457-472`) makes `expect` optional for
     `file`/`clipboard`/`screen`/`highlights`/`snapshot` comparisons
     (`highlights(.editor.content) equals file("...")`), yet requires `expect` for
     `app()`, `process()`, and `screen(...) "text"`.
3. **Two divergent `screen(...)` code paths**:
   - `expect screen(.editor) "needle" --bg "#345678"` (`cmd == .screen`) and
     `expect screen(.editor) contains "needle"` (`cmd == .compare`) use completely
     different parsers and evaluators; `--bg`, `--fg`, `--count`, and `--right-of` are
     rejected when using `contains` or `matches`.
4. **Inconsistent locators & ad-hoc literals**:
   - `click`/`hover`/`drag`/`scroll` take unparenthesized comma-separated locators
     (`click .sidepanel.scm, on-row="a", text="+" --right`), whereas `screen(...)` wraps
     them in parentheses and forbids `text=` unless followed by `has-cursor`.
   - `ltrb=[,,80,]` uses non-standard empty-slot array syntax (every real usage in the
     repo only sets 1 or 2 bounds, e.g. `ltrb=[7,,7,]`, `ltrb=[,,80,]`, `ltrb=[,4,,]`).
   - `settings {...}` swallows the rest of the line as raw single-line JSON (producing
     400+ character lines in `scripts/e2e/cases/syntax-highlighting.e2e`).
   - `has-cursor .steady-underline` reuses leading `.` syntax that visually collides with
     `.editor` CSS locators and requires lookahead backtracking (`probe = lex.*`).
5. **Parser/AST fragility & hidden special cases**:
   - No real tokenizer or AST: `Lexer` switches between two delimiter modes
     (`token(subject: bool)`), probes prefixes (`starts(rest, "file(")`), backtracks, and
     re-parses entire lines when `parseComparison` returns `error.NotComparison`.
   - One monolithic `Step` struct (`scripts/e2e/dsl.zig:285-306`) holds 20+ unrelated
     fields (`fg`, `bg`, `right_of`, `count`, `right`, `session`, `no_workspace`,
     `shell`, `git_pager`, `proposed`, `cols`, `rows`, `group_end`, ...).
   - `file` heredocs are literal while `sh` heredocs implicitly dedent and trim the
     closing tag (`scripts/e2e/dsl.zig:591-593`).
   - `expect-not file("x") contains "a" "b"` is a De Morgan trap (negates `a AND b`).
   - `runner.zig:375-379` hardcodes a `starts(id, "sidepanel.scm")` branch that alters
     negative-assertion semantics only for SCM test IDs.
   - `smoke.zig:88-90` mutates parsed `Step.args[0]` in-place whenever it equals `"$SITE"`.
   - `end` closes two unrelated constructs: atomic frame assertions (`expect-all`) and
     resource scopes (`fswatch`).
6. **Conflated `--timeout` semantics**:
   - Normally `--timeout N` means "poll/retry until true, up to N seconds".
   - On `expect-not process("tsserver.js") running --timeout 2` while the app is active,
     `--timeout` flips polarity to "must stay false for the entire 2 seconds"
     (`scripts/e2e/runner.zig:167-177`)—and flips *back* after `expect app() stopped`.

---

## 2. Core Design Decisions

### 2.1 Only 3 Statement Kinds & 1 Expression Grammar

- **Action statement**: a call expression returning `Void`
  (`file("a.txt").write("hi")`, `app.launch("a.txt", cols=140)`, `screen(.picker).click("Open")`).
- **Assertion statement**: `expect` with optional policy `expect(timeout=45s)` /
  `expect(for=2s)` and either a single boolean expression or an atomic `{ ... }` block of
  expressions evaluated against the **same completed frame**.
- **Resource block statement**: `fswatch(dir, log) { stmt* }`.

Because `expect { ... }` contains **expressions** rather than statements, nesting blocks,
putting per-child timeouts, or placing actions inside an atomic frame check becomes
syntactically impossible by construction.

### 2.2 How `--fg`, `--bg`, `--count`, `--right-of`, `ltrb`, and `has-cursor` Fit into `expect A op B`

Real tests in this repository show why `--fg`/`--bg` cannot simply be a single-match `.fg`
getter:

- `scripts/e2e/cases/editor-guide-settings.e2e:24-26` asserts three `"│"` glyphs on the
  *same* row with three different foreground colors (`#ab0000`, `#00ab00`, `#0000ab`).
- `scripts/e2e/cases/breadcrumbs.e2e:92` asserts a `" "` space with `bg="#123456"` on a
  row containing many unstyled spaces.
- `scripts/e2e/cases/csharp-sticky-colors.e2e:28` asserts `"{"` has *both*
  `fg="#ffd700"` and `bg="#182736"` on the same cell.
- `scripts/e2e/cases/basic-editing.e2e:79-81` asserts `"sample"` has `bg="#ebbc62"` while
  `" sample"` and `"sample "` do not.

Therefore, **`fg` and `bg` are cell-filter parameters on `screen(...)`**, alongside
`onRow`, `excludeRow`, and spatial bounds:

| Old ad-hoc syntax | New `expect A op B` expression |
|---|---|
| `expect screen(.editor, on-row="DotZLib") "{" --fg "#ffd700" --bg "#182736"` | `expect screen(.editor, onRow="DotZLib", fg="#ffd700", bg="#182736") contains "{"` |
| `expect-not screen(.editor, on-row="copy") " sample" --bg "#ebbc62"` | `expect screen(.editor, onRow="copy", bg="#ebbc62") not contains " sample"` |
| `expect screen(.sidepanel.scm) "hunks.txt" --count 2` | `expect screen(.sidepanel.scm).count("hunks.txt") == 2` |
| `expect screen() "leaf.txt" --right-of "deeper"` | `expect screen().col("leaf.txt") > screen().col("deeper")` |
| `expect screen(:2, ltrb=[90,,90,]) "│"` | `expect screen(:2, col=90) contains "│"` |
| `expect screen(on-row="alphaNew", ltrb=[,,80,]) "alphaOld"` | `expect screen(onRow="alphaNew", right=80) contains "alphaOld"` |
| `expect screen(.editor, text="needle") has-cursor .steady-underline` | `expect screen(.editor, text="needle").cursor.style == "steady-underline"` |
| `expect screen(text="alphaNew") has-cursor .block` | `expect screen(text="alphaNew").cursor.shape == "block"` |
| `expect screen(.editor) has-cursor` | `expect screen(.editor).cursor.visible` |
| `expect-not screen() has-cursor` | `expect not cursor.visible` |
| `expect screen(ltrb=[40,4,40,4]) has-cursor` | `expect cursor.col == 40 and cursor.row == 4` |
| `highlights(.editor.content) equals file("...")` | `expect screen(.editor.content).highlights == file("...").text` |
| `expect snapshot(:2) equals file("...")` | `expect screen(:2).snapshot == file("...").text` |

Non-matching cells break contiguous runs when `fg`/`bg` filters are active, so `" sample"`
never matches when only `"sample"` carries `bg="#ebbc62"`, and `fg`/`bg` automatically
compose with `contains`, `matches`, `.count(...)`, `.col(...)`, `.click(...)`, and future
style attributes (`bold=true`, `italic=true`, `underline=true`).

### 2.3 CSS-Style Screen Locators Without Ambiguity

CSS-like selectors remain concise inside `screen(...)`:
- Region test-id: `.editor`, `.editor.content`, `.sidepanel.scm.changes`, `.context-menu`
- Row pseudo-selector: `:2`, `:last`, `.picker:2`, `.picker:last`
- Whole screen: `screen()` (or `screen(.screen)`)

Keeping selectors inside `screen(...)` (rather than allowing bare `.editor.click(...)`)
makes member access 100% unambiguous: inside `screen(.editor.content)`, `.editor.content`
is one `SELECTOR` token; outside, `.text` / `.click(...)` / `.highlights` is always member
access.

### 2.4 Wait, Retry, and Hold Semantics

- **Default auto-retry**: `expect <expr>` retries against completed frames up to the
  default timeout (`20s`; `45s` for `app.extensionHost.ready`, `15s` for `app`/`children`),
  matching Playwright's `expect` ergonomics so the common async case stays one line.
- **Explicit retry timeout**: `expect(timeout=45s) <expr>` or
  `expect(timeout=45s) { <expr>* }`.
- **Continuous stability hold**: `expect(for=2s) not process("tsserver.js").running`
  observes continuously for `2s` and fails immediately if the expression ever becomes
  `false`.
- **Immediate check (no retry)**: `expect(timeout=0s) <expr>`.
- **Waiting actions**: `screen(.picker).click("Open", timeout=90s)`,
  `app.installExtension("pub.ext", timeout=180s)`.

### 2.5 Keys & Fenced Raw Strings

- **Keys**: `app.press("Ctrl+P", "Escape")` sends named key chords; `app.type("text")`
  sends literal UTF-8 text; `app.type(key("Home"), "New ", key("Ctrl+S"))` mixes both
  unambiguously without unquoted-token hacks.
- **Fenced raw strings** (replacing `<<TAG` heredocs): Markdown-style triple-backtick
  raw string literals with an optional syntax-highlighting language tag
  (`` ```lang ... ``` ``):
  ````text
  file("CircularBuffer.cs").write(```cs
  namespace DotZLib {
      class CircularBuffer {}
  }
  ```)

  sh(```sh
      set -e
      git init -q
      ```)
  ````
  - **Closing `)` goes *after* the string** just like any other string literal.
  - **Verbatim raw content**: no backslash escaping inside the block.
  - **Single indentation rule (closing-fence dedent, like Swift / Java Text Blocks)**:
    the leading whitespace before the closing `` ``` `` is stripped from every non-blank
    body line. Put the closing `` ``` `` at column 0 to keep exact literal indentation;
    indent it to align inside `sh(...)` or `fswatch { ... }` blocks to strip that shared
    prefix. A non-blank body line with less indentation than the closing fence is a
    static parse error.
  - **No delimiter collisions**: open/close with 4+ backticks (`` ````md ... ```` ``) if
    the body itself contains `` ``` `` (CommonMark fence rule).
  - **General TextMate highlighting**: works on any fenced raw string anywhere in a
    script (`file(...).write(```cs ... ```)`, `sh(```sh ... ```)`,
    `expect file("a.txt").text == ``` ... ``` `).

---

## 3. Formal Syntax Specification (BNF)

### 3.1 Lexical Grammar (BNF)

```bnf
<ws>            ::= " " | "\t"
<eol>           ::= "\r\n" | "\n"
<comment>       ::= "#" <not-eol>*
<newline>       ::= ( <ws>* <comment>? <eol> )+

<letter>        ::= "A".."Z" | "a".."z" | "_"
<digit>         ::= "0".."9"
<hex>           ::= <digit> | "A".."F" | "a".."f"

<ident>         ::= <letter> ( <letter> | <digit> )*
<keyword>       ::= "expect" | "fswatch" | "not" | "and" | "or"
                  | "contains" | "matches" | "true" | "false" | "null"

<int>           ::= <digit>+
<float>         ::= <digit>+ "." <digit>+
<duration>      ::= ( <float> | <int> ) ( "ms" | "s" )

<string>        ::= <quoted-string> | <raw-string>

<quoted-string> ::= "\"" <string-char>* "\""
<string-char>   ::= <any-utf8-except-quote-backslash-ctrl>
                  | "\\" ( "\"" | "\\" | "/" | "b" | "f" | "n" | "r" | "t"
                         | "u" <hex> <hex> <hex> <hex> )

<raw-string>    ::= <fence> <lang-tag>? <ws>* <eol> <raw-line>* <ws>* <fence>
<fence>         ::= "`" "`" "`"+
<lang-tag>      ::= <letter> ( <letter> | <digit> | "-" )*
<raw-line>      ::= <not-eol>* <eol>
(* Lexer note: opening and closing <fence> must have the exact same backtick
   count N >= 3. The closing <fence> must appear on its own line preceded only
   by <ws>*. That leading whitespace prefix is stripped from every non-blank
   <raw-line> (0 spaces at column 0 = exact literal content; a non-blank line
   missing the closing prefix is a lex error). <lang-tag> is for editor syntax
   highlighting only and is not part of the string value. *)

<selector>      ::= "." <sel-body> ( ":" <row-sel> )?
                  | ":" <row-sel>
<sel-body>      ::= <sel-char>+
<sel-char>      ::= "A".."Z" | "a".."z" | "0".."9" | "_" | "-" | "."
<row-sel>       ::= "last" | ( "1".."9" <digit>* )
(* Lexer note: <selector> is recognized ONLY in expression-start position —
   immediately after "(", ",", "=", "[", ":", or a prefix/infix operator.
   After an expression-end token (<ident>, ")", "]", literal), "." ALWAYS
   lexes as the member-access token "." and ":" as map-entry ":". *)

<punct>         ::= "(" | ")" | "{" | "}" | "[" | "]" | "," | "." | ":"
<op>            ::= "==" | "!=" | "<=" | ">=" | "<" | ">" | "="
```

**Newline suppression rule**: Inside `(...)` and `[...]`, `<newline>` tokens are suppressed
by the lexer (just like Python/Starlark), allowing multi-line calls, multi-line `screen(...)`
filters, and multi-line `app.setSettings({...})` map literals. Inside top-level scripts and
`{ ... }` statement/assertion blocks, `<newline>` acts as the statement/expression
terminator.

**Metadata header comment**: Leading `# platforms: linux, macos, windows` comments retain
their existing format and are parsed prior to execution.

### 3.2 Syntactic Grammar (BNF)

```bnf
<script>        ::= <newline>* <stmt-list>? <eof>
<stmt-list>     ::= <stmt> ( <newline>+ <stmt> )* <newline>*

<stmt>          ::= <expect-stmt>
                  | <fswatch-stmt>
                  | <call-stmt>

<call-stmt>     ::= <postfix-expr>
(* Static check: <call-stmt> must end in a <call-suffix> whose return type is Void. *)

<expect-stmt>   ::= "expect" <expect-opts>? <expect-body>
<expect-opts>   ::= "(" <kw-arg-list> ")"
<kw-arg-list>   ::= <kw-arg> ( "," <kw-arg> )* ","?
<expect-body>   ::= <expr>
                  | "{" <newline>* <expr-list> "}"
<expr-list>     ::= <expr> ( <newline>+ <expr> )* <newline>*

<fswatch-stmt>  ::= "fswatch" "(" <expr> "," <expr> ","? ")" "{" <newline>* <stmt-list>? "}"

<expr>          ::= <or-expr>
<or-expr>       ::= <and-expr> ( "or" <and-expr> )*
<and-expr>      ::= <not-expr> ( "and" <not-expr> )*
<not-expr>      ::= "not" <not-expr>
                  | <cmp-expr>

<cmp-expr>      ::= <postfix-expr> ( <cmp-op> <postfix-expr> )?
<cmp-op>        ::= "==" | "!=" | "<" | "<=" | ">" | ">="
                  | "contains" | "not" "contains"
                  | "matches"  | "not" "matches"

<postfix-expr>  ::= <primary> <postfix-op>*
<postfix-op>    ::= "." <ident>
                  | <call-suffix>
<call-suffix>   ::= "(" <arg-list>? ")"

<arg-list>      ::= <pos-args> ( "," <kw-args> )? ","?
                  | <kw-args> ","?
<pos-args>      ::= <expr> ( "," <expr> )*
<kw-args>       ::= <kw-arg> ( "," <kw-arg> )*
<kw-arg>        ::= <ident> "=" <expr>

<primary>       ::= <string>
                  | <int>
                  | <float>
                  | <duration>
                  | "true"
                  | "false"
                  | "null"
                  | <selector>
                  | <ident>
                  | <list-lit>
                  | <map-lit>
                  | "(" <expr> ")"

<list-lit>      ::= "[" ( <expr> ( "," <expr> )* ","? )? "]"
<map-lit>       ::= "{" <newline>* ( <map-entry> ( "," <newline>* <map-entry> )* ","? <newline>* )? "}"
<map-entry>     ::= <string> ":" <expr>
```

### 3.3 Unambiguity & Lookahead Proof

Every production in the grammar is deterministic with at most **LL(2)** lookahead and
**zero backtracking**:

1. **Statement dispatch** (LL(1)):
   - `"expect"` -> `<expect-stmt>`
   - `"fswatch"` -> `<fswatch-stmt>`
   - Anything else -> `<call-stmt>` (must be a call expression).
2. **`<expect-opts>` vs parenthesized `<expr>`** (LL(2)):
   - Because there are no variables and no assignment operator `=`, `(` followed by
     `<ident> "="` can **never** begin an `<expr>`.
   - After `"expect"`, peek `(t0, t1, t2)`: if `t0 == "("`, `t1 == <ident>`, `t2 == "="`,
     parse `<expect-opts>`; otherwise parse `<expect-body>`.
3. **`<kw-arg>` vs positional `<expr>` inside `<arg-list>`** (LL(2)):
   - Inside `(...)`, if `t0 == <ident>` and `t1 == "="`, parse `<kw-arg>`; otherwise parse
     positional `<expr>` (and reject positional args after any `<kw-arg>`).
4. **`<selector>` vs member-access `.` / map `:`** (lexer-level, LL(1)):
   - Track one boolean `can_start_expr` in the lexer. `true` at start of line or after
     `(`, `,`, `=`, `[`, `:`, `not`, `and`, `or`, comparison operators; `false` after
     `<ident>`, `)`, `]`, `}`, literals.
   - `screen(.editor.content).highlights` lexes deterministically as
     `ident("screen")`, `(`, `selector(".editor.content")`, `)`, `.`, `ident("highlights")`.
5. **Non-chaining comparisons**:
   - `<cmp-expr>` allows at most one `<cmp-op>`, avoiding `a == b == c` ambiguity.
6. **Map literals `{ "k": v }` vs `{ ... }` blocks**:
   - `<map-lit>` only appears in `<primary>` (expression position), while `{ <expr-list> }`
     only appears directly after `expect`/`<expect-opts>`, and `{ <stmt-list> }` only
     appears directly after `fswatch(...)`. Their contexts never overlap.

---

## 4. Static Type System & Built-in Object Schema

### 4.1 Value Types

| Type | Description |
|---|---|
| `Void` | Action return type (valid only as a `<call-stmt>`) |
| `Bool` | Boolean (`true`, `false`, comparisons, predicates) |
| `Int` | 64-bit signed integer (`cols`, `rows`, `count`, `col`, `row`) |
| `Float` | Floating-point number |
| `Duration` | Time span in milliseconds (`45s`, `500ms`, `2.5s`) |
| `String` | UTF-8 string (quoted literals, fenced raw strings, `.text`, `.snapshot`, `.state`, `.style`) |
| `Key` | Validated terminal key bytes produced by `key("Ctrl+S")` |
| `Selector` | Parsed CSS-like locator (`test_id: ?String`, `row: ?RowIndex`) |
| `Screen` | Screen region + row/rect/color/text filters returned by `screen(...)` |
| `Cursor` | Cursor view (global `cursor` or scoped `screen(...).cursor`) |
| `Highlights` | Rendered syntax-highlight view returned by `screen(...).highlights` |
| `File` | File handle returned by `file(path)` |
| `Process` | Descendant process matcher returned by `process(pattern)` |
| `List` / `Map` | Structured JSON-compatible literals (e.g. `app.setSettings({...})`) |
| `Optional<T>` | Missing/absent value (`null`) for fallible queries (missing file, absent match, hidden cursor) |

### 4.2 Operator Typing & `null` Semantics

| Operator | Allowed Operand Types | Result | `null` Behavior |
|---|---|---|---|
| `==`, `!=` | `T == T` (`String`, `Int`, `Float`, `Bool`, `null`), or `Highlights == String` (symmetric) | `Bool` | `null == x` is `false` (unless `x == null`); `null != x` is `true` (so `file("a").text != "draft"` holds when missing) |
| `<`, `<=`, `>`, `>=` | `Int`/`Float` on both sides | `Bool` | If either side is `null` (e.g. target not yet rendered), evaluates to `false` so `expect` keeps retrying |
| `contains`, `not contains` | `(String \| Screen)` op `String` | `Bool` | `null contains s` -> `false`; `null not contains s` -> `true` |
| `matches`, `not matches` | `(String \| Screen)` op `String` (PCRE2) | `Bool` | `null matches re` -> `false`; `null not matches re` -> `true` |
| `not`, `and`, `or` | `Bool` | `Bool` | Standard short-circuiting boolean logic |

### 4.3 Built-in Objects, Properties & Methods

| Object / Root | Methods (`Void` actions) | Properties & Queries |
|---|---|---|
| **`app`** | `.setSettings(values: Map)`<br>`.installExtension(spec: String, proposedApi: Bool = false, timeout: Duration = 120s)`<br>`.packageFixture(name: String)`<br>`.launch(files: String..., cols: Int = 140, rows: Int = 40, session: Bool = false, noWorkspace: Bool = false, shell: Bool = false, gitPager: ?String = null)`<br>`.type(inputs: (String \| Key)...)`<br>`.press(keys: String...)`<br>`.resize(cols: Int, rows: Int)`<br>`.crash()` | `.state: String` (`"running"`, `"suspended"`, `"stopped"`)<br>`.running: Bool`<br>`.suspended: Bool`<br>`.stopped: Bool`<br>`.extensionHost.ready: Bool`<br>`.children.stopped: Bool` |
| **`screen(sel?: Selector, onRow?: String, excludeRow?: String, col?: Int, row?: Int, left?: Int, top?: Int, right?: Int, bottom?: Int, fg?: String, bg?: String, text?: String)`** | `.click(text?: String, button: String = "left", count: Int = 1, timeout: Duration = 20s)`<br>`.hover(text?: String, timeout: Duration = 20s)`<br>`.drag(text?: String, timeout: Duration = 20s)`<br>`.scroll(text?: String, direction: String, count: Int = 1, timeout: Duration = 20s)` | `.text: ?String` (selected rows trimmed & joined with `\n`)<br>`.snapshot: ?String` (canonical ANSI SGR)<br>`.highlights: Highlights`<br>`.visible: Bool` (test-id/region has visible cells)<br>`.count(text: String): Int`<br>`.col(text: String): ?Int` (1-based column of first hit)<br>`.row(text: String): ?Int` (1-based row of first hit)<br>`.cursor: Cursor` (cursor scoped to locator / `text`) |
| **`cursor`** (and `screen(...).cursor`) | — | `.visible: Bool`<br>`.style: ?String` (`"steady-underline"`, `"blinking-block"`, …)<br>`.shape: ?String` (`"block"`, `"underline"`, `"bar"`, `"default"`)<br>`.blinking: ?Bool`<br>`.col: ?Int`, `.row: ?Int` |
| **`file(path: String)`** | `.write(content: String)` | `.text: ?String` (CRLF normalized to LF)<br>`.exists: Bool` |
| **`clipboard`** | — | `.text: ?String` (last OSC 52 clipboard write) |
| **`process(pattern: String)`** | — | `.running: Bool` |
| **`sh(script: String, timeout: Duration = 30s)`** | Runs POSIX shell in fixture workspace | — (future: `.stdout: String`) |
| **`fswatch(dir: String, log: String) { ... }`** | Scoped recursive filesystem event watcher | — |
| **`key(name: String)`** | — | Returns `Key` (validated key chord) |
| **`env(name: String)`** *(replaces `$SITE` hack)* | — | Returns `?String` from the fixture environment (e.g. `env("SITE")` for `smoke/simple-browser.e2e`) |

### 4.4 Pre-Launch Static Checks (`--check`)

All checks run in `check.zig` before spawning Minecode:
- **Type & schema validation**: unknown objects, properties, methods, keyword arguments,
  duplicate keyword arguments, wrong argument count/types, non-`Void` action statements,
  non-`Bool` `expect` expressions.
- **Literal validation**: `#RRGGBB` hex colors (`fg`/`bg`), valid key chord names
  (`key(...)` / `app.press(...)`), valid PCRE2 regexes (when pattern is a literal string),
  fixture path safety (no `..` traversal, no absolute paths), `cols`/`rows > 0`,
  `gitPager in {"diff", "show"}` and incompatible with `shell`/`session`/`noWorkspace`/files,
  `left <= right`, `top <= bottom`, non-conflicting `row` vs `:N`/`top`/`bottom`, valid
  extension spec (`*.vsix` or `pub.name[@ver]`), positive `timeout`/`for` durations
  (`timeout >= 0s`, `for > 0s`, mutually exclusive `timeout` and `for`).
- **Session lifecycle FSM**:
  - `app.launch`, `app.setSettings`, `app.installExtension`, `app.packageFixture` require
    inactive session.
  - `screen`, `cursor`, `clipboard`, `app.type`, `app.press`, `app.resize`, `app.crash`,
    `app.state`/`running`/`suspended`/`stopped`, `app.extensionHost.ready` require active
    session.
  - `app.crash()` and `expect app.stopped` (or `expect app.state == "stopped"`) transition
    session from active -> inactive.
  - `expect app.children.stopped` requires inactive session after at least one launch.
  - No nested `fswatch`; script must contain at least one `app.launch`.

---

## 5. Before & After Examples

### 5.1 Source Control Workflow (`scripts/e2e/cases/scm-workflow.e2e`)

```text
# Before
file whole.txt "whole before\n"
sh <<SETUP
    set -e
    git init -q
SETUP
settings {"scm.alwaysShowActions":true}
launch whole.txt --cols 180 --rows 45
expect screen(.editor) "whole after"
type Ctrl+P ">Show Source Control"
click .picker, text="Show Source Control"
click .sidepanel.scm, on-row="whole.txt", text="+"
expect-all
    expect screen(.sidepanel.scm.staged) "whole.txt"
    expect screen(.sidepanel.scm.changes) "hunks.txt"
    expect-not screen(.sidepanel.scm.changes) "whole.txt"
end
click .editor, text="leave after" --right
expect screen(.sidepanel.scm) "hunks.txt" --count 2
```

````text
# After
file("whole.txt").write("whole before\n")
sh(```sh
    set -e
    git init -q
    ```)
app.setSettings({ "scm.alwaysShowActions": true })
app.launch("whole.txt", cols=180, rows=45)
expect screen(.editor) contains "whole after"
app.type(key("Ctrl+P"), ">Show Source Control")
screen(.picker).click("Show Source Control")
screen(.sidepanel.scm, onRow="whole.txt").click("+")
expect {
    screen(.sidepanel.scm.staged) contains "whole.txt"
    screen(.sidepanel.scm.changes) contains "hunks.txt"
    screen(.sidepanel.scm.changes).visible
    screen(.sidepanel.scm.changes) not contains "whole.txt"
}
screen(.editor).click("leave after", button="right")
expect screen(.sidepanel.scm).count("hunks.txt") == 2
````

### 5.2 Colors, Scroll, Spatial Layout & Cursor

```text
# Sticky scroll colors (csharp-sticky-colors.e2e)
app.setSettings({
    "workbench.colorTheme": "Dark 2026",
    "editor.stickyScroll.enabled": true,
    "workbench.colorCustomizations": { "editorStickyScroll.background": "#182736" },
})
app.launch("CircularBuffer.cs", cols=120, rows=20)
expect screen(.status) contains "C#"
screen(.editor).scroll("value += 3", "down", 3)
expect {
    screen(.editor, onRow="DotZLib", fg="#ffd700", bg="#182736") contains "{"
    screen(.editor, onRow="CircularBuffer {", fg="#da70d6", bg="#182736") contains "{"
    screen(.editor, onRow="// method", fg="#179fff") contains "}"
}

# Spatial ordering (explorer.e2e — replaces --right-of)
screen(onRow="nested").click("▸")
expect screen() contains "deeper"
expect screen().col("deeper") > screen().col("nested")

# Cursor & copy-flash boundaries (basic-editing.e2e)
expect screen(.editor, text="alpha needle").cursor.style == "steady-underline"
expect {
    screen(.editor, onRow="copy sample here", bg="#ebbc62") contains "sample"
    screen(.editor, onRow="copy sample here", bg="#ebbc62") not contains " sample"
    screen(.editor, onRow="copy sample here", bg="#ebbc62") not contains "sample "
}
```

### 5.3 Snapshots, Highlights, Process Hold & `fswatch`

```text
# Snapshots & syntax highlighting
expect screen(:2).snapshot == file("../snapshots/resize-row.ansi").text
expect screen(.editor.content).highlights == file("../syntax/heredoc-languages.snapshot.json").text

# Process presence, continuous stability hold, and clean shutdown
expect process("extensionHost.mjs").running
expect(for=2s) not process("tsserver.js").running
expect(timeout=45s) process("deps/typescript/lib/tsserver.js").running
app.press("Alt+Q")
expect app.stopped
expect not process("tsserver.js").running
expect app.children.stopped

# Scoped filesystem watcher
fswatch("profile/User/workspaceStorage", "reload-files.log") {
    app.type(key("Ctrl+P"), ">Reload Window")
    expect screen(.picker) contains "Reload Window"
    app.press("Enter")
    expect file("logs/main.log").text contains "window reloaded"
}
```

---

## 6. Zig Implementation Architecture

Split the monolithic `scripts/e2e/dsl.zig` into a small, layered frontend and evaluator
under `scripts/e2e/dsl/`:

```text
scripts/e2e/dsl/
├── lexer.zig    # Single-pass tokenizer with spans, fenced raw strings, durations, selectors
├── ast.zig      # Tiny non-ambiguous AST (Stmt[3], Expr[6], Literal, CallExpr)
├── parser.zig   # Zero-backtracking LL(2) recursive-descent parser
├── check.zig    # Table-driven object/method schema, typechecker, literal checks, session FSM
└── eval.zig     # Tree-walk evaluator driving Fixture, Session, and Screen
```

### Core AST Types (`scripts/e2e/dsl/ast.zig`)

```zig
pub const Span = struct { line: usize, col: usize, start: usize, end: usize };

pub const Stmt = union(enum) {
    call: CallExpr,
    expect: ExpectStmt,
    fswatch: FsWatchStmt,
};

pub const ExpectStmt = struct {
    span: Span,
    timeout_ms: ?u64 = null,
    hold_ms: ?u64 = null,
    exprs: []const Expr,
};

pub const FsWatchStmt = struct {
    span: Span,
    dir: Expr,
    log: Expr,
    body: []const Stmt,
};

pub const Expr = union(enum) {
    literal: Literal,
    ident: Ident,
    member: MemberExpr,
    call: CallExpr,
    unary: UnaryExpr,
    binary: BinaryExpr,
};
```

### Runtime Simplifications
- **`runner.zig`**: Replaces the 15-branch `executeStep` switch and `matches`/`matchesComparison`
  split with `eval.execStmt` + two clean loops (`waitExpect` for retry-until-true and
  `holdExpect` for continuous-duration assertions). Removes the hardcoded `sidepanel.scm`
  prefix branch (`runner.zig:375-379`).
- **`screen.zig`**: Replaces `Step` dependency in `Screen.search`/`Screen.matches`/`mouse`
  with a dedicated `ScreenQuery` struct (`locator`, `fg`, `bg`, `text`).
- **`smoke.zig`**: Removes the `"$SITE"` AST mutation hack (`smoke.zig:88-90`); `Site.start`
  sets `SITE` in the fixture environment so `smoke/simple-browser.e2e` reads `env("SITE")`.
- **Diagnostics**: Every syntax, type, and runtime timeout error reports `file:line:col`,
  the failing sub-expression, and observed LHS/RHS values (plus `observed.txt` /
  `observed.snapshot` in failure artifacts).

---

## 7. Phased Migration Plan

### Phase 1 — Frontend (`lexer.zig`, `ast.zig`, `parser.zig`, `check.zig`)
- Implement the lexer, AST, parser, and table-driven static checker in `scripts/e2e/dsl/`.
- Add comprehensive Zig unit tests covering:
  - Selector vs member-access lexing (`screen(.editor.content).highlights`,
    `screen(:last).text`, `screen(.context-menu)`).
  - Fenced raw strings (`` ```lang ... ``` ``, 4+ backtick fences, closing-fence
    dedent at col 0 vs indented, insufficient-indent errors) and multi-line calls/maps.
  - Operator precedence and `expect(timeout=...)` vs `expect (...)` disambiguation.
  - All negative validation cases (ported from `scripts/e2e/dsl.zig:798-913` plus type
    errors, invalid durations, and `for` vs `timeout` conflicts).

### Phase 2 — Runtime (`eval.zig`, `runner.zig`, `screen.zig`, `session.zig`, `fixture.zig`)
- Implement `eval.zig` and switch `runner.zig`, `screen.zig`, `session.zig`, `fixture.zig`,
  and `main.zig` to execute the checked AST.
- Update `scripts/e2e/smoke.zig` (`probe()` script generator + `SITE` env var) and
  `scripts/e2e/runner_test.zig`.
- Verify `zig build test-e2e-runner`.

### Phase 3 — Mechanical Migration of All 142 `.e2e` Scripts
- Run a one-off deterministic translator script over `scripts/e2e/{cases,extensions,pinned,gallery,smoke}/**/*.e2e`
  and `scripts/e2e/syntax/heredoc-languages.e2e`.
- Where existing SCM tests relied on the old hardcoded `sidepanel.scm` negative-check rule,
  emit explicit `screen(.sidepanel.scm.<group>).visible` assertions alongside
  `not contains`.
- Validate every script with `zig build test-e2e -- --check --suite all` and review diffs.

### Phase 4 — TextMate Grammar, Snapshots & Documentation
- Update `scripts/e2e/generate_e2e_grammar.py` and regenerate
  `.minecode/extensions/minecode-e2e/syntaxes/minecode-e2e.tmLanguage.json` for the new
  keywords, operators, selectors, durations, and fenced raw string (`` ```lang ... ``` ``)
  embedded language rules.
- Re-record `scripts/e2e/syntax/heredoc-languages.snapshot.json` via
  `node scripts/e2e/record-vscode-highlighting.mjs`.
- Update `scripts/e2e/README.md` with the new syntax reference and remove legacy parser
  code.
- Run `zig build test-e2e-runner`, `zig build test-e2e -- --check --suite all`, and the
  offline E2E suite to confirm zero regressions.

---

## 8. Open Design Decisions

Confirm preferences on these four minor trade-offs before implementation:

1. **Wait / retry / hold syntax on `expect`**:
   - **A (recommended)**: `expect(timeout=45s) <expr>`, `expect(for=2s) <expr>`,
     `expect(timeout=45s) { <expr>* }` (single keyword, LL(2) disambiguated).
   - **B**: Separate leading keywords: `wait(45s) expect <expr>`, `hold(2s) expect <expr>`,
     `wait(45s) { expect ... }` (pure LL(1)).
2. **`screen(...)` substring checks** (~1,845 occurrences):
   - **A (recommended)**: Allow `expect screen(.editor) contains "Hello"` directly on
     `Screen`, and use `.text` for exact equality (`screen(:2).text == file("...").text`).
   - **B**: Require `.text` everywhere (`expect screen(.editor).text contains "Hello"`).
3. **Action namespacing**:
   - **A (recommended)**: Attach actions to objects (`app.launch(...)`, `app.setSettings(...)`,
     `app.installExtension(...)`, `app.type(...)`, `app.press(...)`, `app.resize(...)`,
     `file("a").write(...)`, `screen(.picker).click(...)`).
   - **B**: Keep frequent verbs top-level (`launch(...)`, `type(...)`, `press(...)`,
     `resize(...)`) while keeping objects for queries.
4. **CSS-style selector syntax inside `screen(...)`**:
   - **A (recommended)**: Unquoted selector literals (`screen(.sidepanel.scm.changes)`,
     `screen(.picker:2)`, `screen(:last)`).
   - **B**: Quoted selector strings (`screen(".sidepanel.scm.changes")`, zero special
     selector token in the lexer).
