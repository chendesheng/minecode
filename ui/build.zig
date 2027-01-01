const std = @import("std");
const magickwand = @import("native/magickwand.zig");

/// Shared by the editor and standalone UI builds, including their tests.
pub fn windowTarget(b: *std.Build) std.Build.ResolvedTarget {
    var query = b.standardTargetOptionsQueryOnly(.{});
    const host = b.graph.host.result;
    if ((query.cpu_arch orelse host.cpu.arch) == .aarch64 and (query.os_tag orelse host.os.tag) != .windows) {
        if (query.cpu_model == .determined_by_arch_os and query.isNativeOs() and query.cpu_arch == null) {
            query.cpu_model = .native;
        }
        // Zig 0.17.1's fiber switch declares x30 clobbered, but LLVM can keep
        // live pointers in LR across the switch on POSIX, including the Linux
        // aarch64 guest used by the Pages demo. Reserve it for return addresses.
        const lr = @backingInt(std.Target.aarch64.Feature.reserve_lr_for_ra);
        if (!query.cpu_features_sub.isEnabled(lr)) query.cpu_features_add.addFeature(lr);
        // The fiber switch also omits x18 from its clobber list. Darwin
        // reserves that platform register already; Linux allows allocation
        // of live values there, which cannot survive a fiber switch.
        const x18 = @backingInt(std.Target.aarch64.Feature.reserve_x18);
        if (!query.cpu_features_sub.isEnabled(x18)) query.cpu_features_add.addFeature(x18);
    }
    return b.resolveTargetQuery(query);
}

/// Per-module codegen flags forwarded by the root build. Zig compiles every
/// imported module as its own compilation unit, so stripping only the root
/// module still emits DWARF for this package.
fn applyCodegen(module: *std.Build.Module, strip: bool, fast_dev: bool) void {
    if (strip) module.strip = true;
    if (fast_dev) {
        module.error_tracing = false;
        module.unwind_tables = .none;
    }
}

pub fn build(b: *std.Build) void {
    const target = windowTarget(b);
    const optimize = b.standardOptimizeOption(.{});
    const strip = b.option(bool, "strip", "Strip debug info from the ui library modules") orelse false;
    const fast_dev = b.option(bool, "fast-dev", "Skip DWARF, unwind tables and error tracing in Debug builds") orelse false;
    // Text-only fast development: keep PNG pass-through, drop the ~96 MB of
    // static ImageMagick/codec archives and every non-PNG decoder.
    const magickwand_enabled = b.option(bool, "magickwand", "Link ImageMagick and LunaSVG (disable for text-only builds)") orelse true;
    const gui_enabled = b.option(bool, "gui", "Enable native macOS GUI backend (AppKit + Metal + CoreText)") orelse false;

    const ui_options = b.addOptions();
    ui_options.addOption(bool, "gui", gui_enabled and target.result.os.tag == .macos);

    const ui = b.addModule("ui", .{
        .root_source_file = b.path("src/ui.zig"),
        // Window fibers use libc's mprotect for the guarded stack on POSIX.
        .link_libc = true,
        .target = target,
        .optimize = optimize,
    });
    ui.addOptions("build_options", ui_options);
    // Share the private scroll state with its unit tests only.
    const scroll = b.createModule(.{ .root_source_file = b.path("src/widgets/scroll.zig") });
    ui.addImport("scroll", scroll);
    if (gui_enabled and target.result.os.tag == .macos) {
        attachMacosGui(b, ui);
    }
    const magickwand_binding = if (magickwand_enabled)
        magickwand.addBinding(b, target, optimize)
    else
        magickwand.addStubBinding(b, target, optimize);
    ui.addImport("magickwand", magickwand_binding);
    if (magickwand_enabled) @import("native/lunasvg.zig").link(b, ui, target, optimize);
    applyCodegen(ui, strip, fast_dev);

    const test_module = b.addModule("ui_tests", .{
        .root_source_file = b.path("tests/tests.zig"),
        .link_libc = true,
        .target = target,
        .optimize = optimize,
    });
    test_module.addImport("ui", ui);
    test_module.addImport("scroll", scroll);
    test_module.addImport("magickwand", magickwand_binding);
    test_module.addAnonymousImport("bench_harness", .{ .root_source_file = b.path("bench/harness.zig") });
    test_module.addAnonymousImport("bench_baseline", .{ .root_source_file = b.path("bench/baseline.zig") });
    applyCodegen(test_module, strip, fast_dev);
    const tests = b.addTest(.{ .root_module = test_module });
    const run_tests = b.addRunArtifact(tests);

    const test_step = b.step("test", "Run the ui library tests");
    test_step.dependOn(&run_tests.step);

    // Cross-target validation cannot execute the test binary. This step builds
    // the tests, benchmarks, examples and gallery so every native dependency is
    // compiled and linked for the requested target.
    const check_step = b.step("check", "Compile tests and examples without running them");
    check_step.dependOn(&tests.step);
    b.step("check-magickwand", "Compile the native image path without running it").dependOn(&tests.step);

    const runtime_module = b.createModule(.{
        .root_source_file = b.path("src/runtime/root.zig"),
        .link_libc = true,
        .target = target,
        .optimize = optimize,
    });
    applyCodegen(runtime_module, strip, fast_dev);

    const fiber_test_module = b.createModule(.{
        .root_source_file = b.path("tests/worker_io_tests.zig"),
        .link_libc = true,
        .target = target,
        .optimize = optimize,
    });
    fiber_test_module.addImport("ui", runtime_module);
    applyCodegen(fiber_test_module, strip, fast_dev);

    const fiber_tests = b.addTest(.{
        .name = "ui_worker_io_tests",
        .root_module = fiber_test_module,
        .filters = &.{"WorkerIo"},
    });
    b.step("test-worker-io", "Run the WorkerIo fiber regression tests").dependOn(&b.addRunArtifact(fiber_tests).step);

    // Filtered stress-only run for CI reports. The full suite also includes
    // these cases; this step just gives the report a small, named workload.
    const stress_tests = b.addTest(.{
        .name = "ui_stress_tests",
        .root_module = tests.root_module,
        .filters = &.{"stress:"},
    });
    const run_stress_tests = b.addRunArtifact(stress_tests);
    const stress_step = b.step("stress", "Run the ui library stress tests");
    stress_step.dependOn(&run_stress_tests.step);

    const bench_exe = b.addExecutable(.{
        .name = "ui-bench",
        .root_module = b.createModule(.{
            .root_source_file = b.path("bench/run.zig"),
            .link_libc = true,
            .target = target,
            .optimize = optimize,
        }),
    });
    applyCodegen(bench_exe.root_module, strip, fast_dev);
    bench_exe.root_module.addImport("ui", ui);
    const run_bench = b.addRunArtifact(bench_exe);
    const bench_args = b.option(
        []const u8,
        "bench-args",
        "Extra arguments for ui-bench (for example -Dbench-args=\"--runs 3 --markdown\")",
    ) orelse "";
    var bench_args_it = std.mem.tokenizeScalar(u8, bench_args, ' ');
    while (bench_args_it.next()) |arg| run_bench.addArg(arg);
    const bench_step = b.step("bench", "Run the UI stress benchmarks");
    bench_step.dependOn(&run_bench.step);
    // Compile the benchmark as part of `test` so it cannot rot; do not run it.
    test_step.dependOn(&bench_exe.step);
    check_step.dependOn(&bench_exe.step);

    const example_url = b.option(
        []const u8,
        "url",
        "Image URL loaded by example-image (default: the scene's built-in URL)",
    ) orelse "";

    // Same pinned GFM parser as the editor. Keep it out of the UI module.
    const parser = b.dependency("markdown_zig", .{ .target = target, .optimize = optimize });
    const markdown = b.createModule(.{ .root_source_file = parser.path("src/root.zig"), .target = target, .optimize = optimize });
    markdown.addImport("entities", b.createModule(.{ .root_source_file = parser.path("src/entities.zig"), .target = target, .optimize = optimize }));

    const examples = [_]struct {
        step: []const u8,
        path: []const u8,
        description: []const u8,
    }{
        .{ .step = "example-hello", .path = "examples/hello.zig", .description = "Run the hello example" },
        .{ .step = "example-list", .path = "examples/list.zig", .description = "Run the list example" },
        .{ .step = "example-icons", .path = "examples/icons.zig", .description = "Run the icon list example" },
        .{ .step = "example-spinner", .path = "examples/spinner.zig", .description = "Run the activity indicator spinner example" },
        .{ .step = "example-layout", .path = "examples/layout.zig", .description = "Run the layout example" },
        .{ .step = "example-flex", .path = "examples/flex.zig", .description = "Run the flex layout example" },
        .{ .step = "example-flex-toolbar", .path = "examples/flex_toolbar.zig", .description = "Run the flex toolbar example" },
        .{ .step = "example-flex-cards", .path = "examples/flex_cards.zig", .description = "Run the wrapping flex cards example" },
        .{ .step = "example-flex-columns", .path = "examples/flex_columns.zig", .description = "Run the nested flex column example" },
        .{ .step = "example-flex-reverse", .path = "examples/flex_reverse.zig", .description = "Run the flex reverse-direction example" },
        .{ .step = "example-width-bounds", .path = "examples/width_bounds.zig", .description = "Run the block width-bounds example" },
        .{ .step = "example-flex-bounds", .path = "examples/flex_bounds.zig", .description = "Run the flex width-bounds example" },
        .{ .step = "example-overflow", .path = "examples/overflow.zig", .description = "Run the overflow example" },
        .{ .step = "example-cjk", .path = "examples/cjk.zig", .description = "Run the CJK and emoji text layout example" },
        .{ .step = "example-wrap", .path = "examples/wrap.zig", .description = "Run the text wrapping example" },
        .{ .step = "example-borders", .path = "examples/borders.zig", .description = "Run the borders example" },
        .{ .step = "example-table", .path = "examples/table.zig", .description = "Run the table example" },
        .{ .step = "example-markdown", .path = "examples/markdown.zig", .description = "Run the markdown example" },
        .{ .step = "example-image", .path = "examples/image.zig", .description = "Run the terminal image example" },
        .{ .step = "example-tree", .path = "examples/tree.zig", .description = "Run the tree example" },
        .{ .step = "example-styling", .path = "examples/styling.zig", .description = "Run the styling example" },
        .{ .step = "example-css", .path = "examples/css.zig", .description = "Run the class/cascade example" },
        .{ .step = "example-focus", .path = "examples/focus.zig", .description = "Run the interactive focus example" },
        .{ .step = "example-mouse", .path = "examples/mouse.zig", .description = "Run the interactive mouse example" },
        .{ .step = "example-mouse-events", .path = "examples/mouse_events.zig", .description = "Run the interactive mouse event log" },
        .{ .step = "example-todo", .path = "examples/todo.zig", .description = "Run the interactive TodoMVC example" },
        .{ .step = "example-inputbox", .path = "examples/inputbox.zig", .description = "Run the interactive input box example" },
        .{ .step = "example-context-menu", .path = "examples/context_menu.zig", .description = "Run the native context menu example" },
        .{ .step = "example-select", .path = "examples/select.zig", .description = "Run the interactive select/option drop-down example" },
    };

    const all_examples = b.step("examples", "Open the fullscreen examples gallery");
    inline for (examples) |example| {
        const exe = b.addExecutable(.{
            .name = example.step,
            .root_module = b.createModule(.{
                .root_source_file = b.path(example.path),
                .target = target,
                .optimize = optimize,
            }),
        });
        applyCodegen(exe.root_module, strip, fast_dev);
        exe.root_module.addImport("ui", ui);
        if (std.mem.eql(u8, example.step, "example-markdown")) exe.root_module.addImport("markdown", markdown);

        const run = b.addRunArtifact(exe);
        // `-Durl=<url>` selects the internet image for `example-image`.
        if (example_url.len > 0 and std.mem.eql(u8, example.step, "example-image")) {
            run.addArg("--url");
            run.addArg(example_url);
        }
        const step = b.step(example.step, example.description);
        step.dependOn(&run.step);

        // Compile the examples as part of `test` so they cannot rot.
        test_step.dependOn(&exe.step);
        check_step.dependOn(&exe.step);
    }

    inline for (.{ "wrap", "markdown" }) |name| {
        const example_tests = b.addTest(.{ .root_module = b.createModule(.{
            .root_source_file = b.path("examples/" ++ name ++ ".zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "ui", .module = ui }},
        }) });
        applyCodegen(example_tests.root_module, strip, fast_dev);
        if (comptime std.mem.eql(u8, name, "markdown")) example_tests.root_module.addImport("markdown", markdown);
        const run_example_tests = b.addRunArtifact(example_tests);
        b.step("test-" ++ name ++ "-example", "Test the " ++ name ++ " example layout").dependOn(&run_example_tests.step);
        test_step.dependOn(&run_example_tests.step);
        check_step.dependOn(&example_tests.step);
    }

    // `zig build examples` opens the fullscreen gallery; the individual
    // `example-*` steps above still run one scene directly.
    const gallery_exe = b.addExecutable(.{
        .name = "examples-gallery",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/gallery.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    applyCodegen(gallery_exe.root_module, strip, fast_dev);
    gallery_exe.root_module.addImport("ui", ui);
    gallery_exe.root_module.addImport("markdown", markdown);
    const run_gallery = b.addRunArtifact(gallery_exe);
    all_examples.dependOn(&run_gallery.step);
    test_step.dependOn(&gallery_exe.step);
    check_step.dependOn(&gallery_exe.step);

    // Native macOS GUI module (always enables AppKit + Metal + CoreText on macOS;
    // falls back to headless backend on other platforms so consumers can still
    // type-check and run headless GUI tests cross-platform).
    const gui_ui_module = if (target.result.os.tag == .macos and !gui_enabled) blk: {
        const gui_opts = b.addOptions();
        gui_opts.addOption(bool, "gui", true);
        const mod = b.addModule("ui_gui", .{
            .root_source_file = b.path("src/ui.zig"),
            .link_libc = true,
            .target = target,
            .optimize = optimize,
        });
        mod.addOptions("build_options", gui_opts);
        mod.addImport("scroll", scroll);
        attachMacosGui(b, mod);
        mod.addImport("magickwand", magickwand_binding);
        if (magickwand_enabled) @import("native/lunasvg.zig").link(b, mod, target, optimize);
        applyCodegen(mod, strip, fast_dev);
        break :blk mod;
    } else blk: {
        b.modules.put(b.allocator, "ui_gui", ui) catch @panic("OOM");
        break :blk ui;
    };

    const gui_todo_exe = b.addExecutable(.{
        .name = "gui-example-todo",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/gui_todo.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    applyCodegen(gui_todo_exe.root_module, strip, fast_dev);
    gui_todo_exe.root_module.addImport("ui", gui_ui_module);
    const run_gui_todo = b.addRunArtifact(gui_todo_exe);
    b.step("gui-example-todo", "Run the TodoMVC example in a native GUI window").dependOn(&run_gui_todo.step);

    const gui_markdown_exe = b.addExecutable(.{
        .name = "gui-example-markdown",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/gui_markdown.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    applyCodegen(gui_markdown_exe.root_module, strip, fast_dev);
    gui_markdown_exe.root_module.addImport("ui", gui_ui_module);
    gui_markdown_exe.root_module.addImport("markdown", markdown);
    const run_gui_markdown = b.addRunArtifact(gui_markdown_exe);
    b.step("gui-example-markdown", "Run the Markdown example in a native GUI window").dependOn(&run_gui_markdown.step);

    const gui_select_exe = b.addExecutable(.{
        .name = "gui-example-select",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/gui_select.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    applyCodegen(gui_select_exe.root_module, strip, fast_dev);
    gui_select_exe.root_module.addImport("ui", gui_ui_module);
    const run_gui_select = b.addRunArtifact(gui_select_exe);
    b.step("gui-example-select", "Run the Select example in a native GUI window").dependOn(&run_gui_select.step);

    const gui_context_menu_exe = b.addExecutable(.{
        .name = "gui-example-context-menu",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/gui_context_menu.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    applyCodegen(gui_context_menu_exe.root_module, strip, fast_dev);
    gui_context_menu_exe.root_module.addImport("ui", gui_ui_module);
    const run_gui_context_menu = b.addRunArtifact(gui_context_menu_exe);
    b.step("gui-example-context-menu", "Run the Context Menu example in a native GUI window").dependOn(&run_gui_context_menu.step);

    const gui_gallery_exe = b.addExecutable(.{
        .name = "gui-examples-gallery",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/gui_gallery.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    applyCodegen(gui_gallery_exe.root_module, strip, fast_dev);
    gui_gallery_exe.root_module.addImport("ui", gui_ui_module);
    gui_gallery_exe.root_module.addImport("markdown", markdown);
    const run_gui_gallery = b.addRunArtifact(gui_gallery_exe);
    b.step("gui-examples", "Open the fullscreen examples gallery in a native GUI window").dependOn(&run_gui_gallery.step);

    const check_gui_step = b.step("check-gui", "Compile the native GUI examples without running them");
    check_gui_step.dependOn(&gui_todo_exe.step);
    check_gui_step.dependOn(&gui_markdown_exe.step);
    check_gui_step.dependOn(&gui_select_exe.step);
    check_gui_step.dependOn(&gui_context_menu_exe.step);
    check_gui_step.dependOn(&gui_gallery_exe.step);
}

fn attachMacosGui(b: *std.Build, module: *std.Build.Module) void {
    module.addIncludePath(b.path("src/platform/macos"));
    module.addCSourceFiles(.{
        .files = &.{
            "src/platform/macos/app_window.m",
            "src/platform/macos/metal_renderer.m",
            "src/platform/macos/coretext_bridge.m",
        },
        .flags = &.{"-fobjc-arc"},
    });
    module.linkFramework("AppKit", .{});
    module.linkFramework("Metal", .{});
    module.linkFramework("QuartzCore", .{});
    module.linkFramework("CoreText", .{});
    module.linkFramework("CoreGraphics", .{});
    module.linkFramework("CoreFoundation", .{});
}
