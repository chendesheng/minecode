//! Umbrella test root.
//!
//! `zig build test` compiles and runs the layer roots (`base_tests`,
//! `platform_tests`, `editor_core_tests`, `editor_tests`, `workbench_tests`,
//! `tui_tests`) as separate, parallel, independently cached binaries. This
//! file re-exports them as one compilation unit for the tools that still need
//! a single test binary: the extension-host E2E suite and the benchmarks.
//!
//! Register new tests in the layer root that owns the upstream path, not here:
//!
//! - `vs/base/**`                  -> `src/base_tests.zig`
//! - `vs/platform/**`              -> `src/platform_tests.zig`
//! - `vs/editor/common/{core,diff}/**` (and their tests)
//!                                 -> `src/editor_core_tests.zig`
//! - `vs/editor/**`                -> `src/editor_tests.zig`
//! - `vs/workbench/**`, `json_tests.zig`
//!                                 -> `src/workbench_tests.zig`
//! - `tui/**`, `extensions/**`, and workbench suites instantiated with the
//!   terminal workbench -> `src/tui_tests.zig`

comptime {
    _ = @import("./base_tests.zig");
    _ = @import("./platform_tests.zig");
    _ = @import("./editor_core_tests.zig");
    _ = @import("./editor_tests.zig");
    _ = @import("./workbench_tests.zig");
    _ = @import("./tui_tests.zig");
}

comptime {
    _ = @import("./vs/base/common/dataTransfer.zig");
    _ = @import("./vs/base/common/mime.zig");
    _ = @import("./vs/editor/contrib/dropOrPasteInto/test/browser/editSort.test.zig");
    _ = @import("./vs/editor/contrib/dropOrPasteInto/test/browser/copyPasteController.test.zig");
    _ = @import("./vs/editor/contrib/dropOrPasteInto/test/browser/dropIntoEditorController.test.zig");
}
