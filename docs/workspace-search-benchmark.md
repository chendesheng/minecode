# Workspace search benchmark

On the Minecode checkout, the standalone Zig + PCRE2 JIT prototype finished four of five queries faster than ripgrep's default engine. The date regex took 65.5 ms versus 129.6 ms. Ripgrep finished the multiline Zig query faster, at 154.9 ms versus 244.2 ms. All five queries produced identical per-file match counts. These measurements cover the standalone prototype. The integrated editor search has a different output and threading model.

## PCRE2 JIT results

Median elapsed time in milliseconds over nine warm-cache runs. This checkout contained 34,513 visible regular files totaling 894,449,128 bytes. The prototype used PCRE2 10.49 with JIT. The baseline used ripgrep 16.0.0's default regex engine.

| Query | Zig + PCRE2 JIT (ms) | rg (ms) |
| --- | ---: | ---: |
| Fixed string | 56.8 | 97.0 |
| ASCII case-insensitive fixed string | 73.0 | 118.6 |
| Date-shaped regex | 65.5 | 129.6 |
| Getter/setter call | 62.8 | 120.5 |
| Multiline Zig function | 244.2 | 154.9 |

## Earlier Oniguruma prototype

The optimized prototype used dedicated literal search for fixed strings. For regexes with one or two required literal prefixes, it checked 16 candidate positions per SIMD operation and called Oniguruma 6.9.10 to verify candidates. Patterns without a usable prefix went directly to Oniguruma.

The optimized prototype and rg columns give medians over 15 warm-cache runs on 34,510 files totaling 894,449,314 bytes. The earlier prototype column gives the medians from the original seven-run benchmark. All four optimized queries matched rg's counts for every file.

| Query | Matches | Earlier prototype (ms) | Optimized prototype (ms) | rg (ms) | Optimized / rg |
| --- | ---: | ---: | ---: | ---: | ---: |
| Fixed string | 2,269 | 142.4 | 56.7 | 99.3 | 0.57× |
| ASCII case-insensitive fixed string | 2,892 | — | 57.9 | 118.2 | 0.49× |
| Getter/setter call | 223,800 | 415.1 | 115.6 | 128.3 | 0.90× |
| Multiline Zig function | 25,567 | 3,149.0 | 76.6 | 153.3 | 0.50× |

In a separate run on 34,510 files totaling 894,449,469 bytes, both tools found 7,993 date-shaped matches with identical per-file counts. The optimized prototype took 427.5 ms and rg took 129.7 ms. The leading digit class sent this query through unfiltered Oniguruma search.

## Method

The machine was an eight-core Apple M1 running ARM64 Linux. The prototype was built with Zig 0.17.1 in ReleaseFast mode and used zlob 1.8.1 for traversal. Both tools used eight workers and searched the checkout from its root, including submodules, local packages and build products. Ignore rules were disabled. Both tools skipped hidden entries and symlinks and searched binary files as raw bytes. Case-insensitive literal matching folded ASCII letters only.

Each prototype worker read files up to 32 KiB into a reusable buffer and memory-mapped larger files, falling back to buffered reads when mapping failed. An untimed pass warmed the filesystem cache and compared every path and match count against rg, including files with zero matches. Timed runs alternated tool order and sent output to the null device. Wall time included process startup, traversal, reads, matching, formatting and shutdown. The tables measure nonempty, non-overlapping match counts. Line-number output was available separately.

## Queries and ripgrep options

The driver ran the following command from the checkout root, adding the per-query flags below before `--`.

```sh
rg --no-config --no-ignore --no-hidden --no-follow --encoding none \
  --no-unicode --text --count-matches --include-zero --with-filename \
  --null --color never --threads 8 -- "$pattern" .
```

**Fixed string** (-F)

```text
TextSearch
```

**ASCII case-insensitive fixed string** (-F -i)

```text
TextSearch
```

**Date-shaped regex**

```text
[0-9]{4}-[0-9]{2}-[0-9]{2}
```

**Getter/setter call**

```text
\b(?:get|set)[A-Z][A-Za-z0-9_]{2,24}\(
```

**Multiline Zig function** (-U)

```text
\b(?:pub[ \t]+)?fn[ \t]+[A-Za-z_][A-Za-z_0-9]*\([^\r\n()]{0,180}\)[^\r\n{]{0,64}\{[ \t]*\r?\n[ \t]+(?:const|var|return|try)\b
```
