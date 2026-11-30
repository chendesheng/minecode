# libwcwidth (vendored)

- Project: <https://github.com/jquast/wcwidth> (`libwcwidth/`)
- Version: 0.9.5 (`wcwidth_config.h`)
- Commit: `9991855` (2025-11-21)
- License: MIT (see `LICENSE`)
- Use: terminal Unicode display width, grapheme-cluster segmentation and the
  `wcwidth`/`wcswidth` tables behind `ui.text` and the default document width.

The Python package, tests, examples and build files are not vendored. Only
`include/`, `src/` and the license are kept so the standalone `ui` package can
compile the C11 library from source on every platform.
