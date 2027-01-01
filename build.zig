const std = @import("std");

/// Per-module codegen settings shared by every Zig module in the build.
///
/// Zig emits one LLVM compilation unit per `-M` module, so `-fstrip`,
/// `-fno-error-tracing` and `-fno-unwind-tables` must be set on the root
/// module *and* every imported Zig module; otherwise DWARF is still generated
/// for the imported packages and the fast-development build loses most of its
/// speedup.
const CodegenOptions = struct {
    optimize: ?std.builtin.Optimize = null,
    strip: ?bool = null,
    error_tracing: ?bool = null,
    unwind_tables: ?std.builtin.UnwindTables = null,
    use_llvm: ?bool = null,
    zig_lib_dir: ?std.Build.LazyPath = null,
};

fn applyCodegen(module: *std.Build.Module, options: CodegenOptions) void {
    if (options.optimize) |value| {
        if (module.optimize == null) module.optimize = value;
    }
    if (options.strip) |value| module.strip = value;
    if (options.error_tracing) |value| module.error_tracing = value;
    if (options.unwind_tables) |value| module.unwind_tables = value;
}

/// Apply codegen options to a module and every module reachable from it.
/// Imported modules each become their own `-M` compilation unit, so the
/// optimization only materializes when none of them keeps its default DWARF
/// settings. Module import cycles are permitted in Zig, so track visited
/// modules instead of assuming a tree.
fn applyCodegenDeep(b: *std.Build, module: *std.Build.Module, options: CodegenOptions) void {
    applyCodegen(module, options);
    var visited: std.ArrayList(*std.Build.Module) = .empty;
    defer visited.deinit(b.allocator);
    visited.append(b.allocator, module) catch @panic("OOM");
    var index: usize = 0;
    while (index < visited.items.len) : (index += 1) {
        for (visited.items[index].import_table.values()) |import| {
            if (std.mem.indexOfScalar(*std.Build.Module, visited.items, import) != null) continue;
            visited.append(b.allocator, import) catch @panic("OOM");
            applyCodegen(import, options);
        }
    }
}

fn applyCompileOptions(compile: *std.Build.Step.Compile, options: CodegenOptions) void {
    if (options.use_llvm) |value| compile.use_llvm = value;
    if (options.zig_lib_dir) |lib| {
        compile.zig_lib_dir = lib;
        lib.addStepDependencies(&compile.step);
    }
}

/// Use the pinned SDK's implementation with narrow Windows process and I/O
/// backports.
/// The generated library lives in the build cache, never in the installed SDK.
fn windowsZigLib(b: *std.Build, target: std.Build.ResolvedTarget) ?std.Build.LazyPath {
    if (target.result.os.tag != .windows) return null;
    const sdk: std.Build.LazyPath = .zig_lib;
    const patcher = b.addExecutable(.{
        .name = "patch-zig-windows",
        .root_module = b.createModule(.{
            .root_source_file = b.path("scripts/patch-zig-windows.zig"),
            .target = b.graph.host,
            .optimize = .ReleaseSafe,
        }),
    });
    const patch = b.addRunArtifact(patcher);
    patch.addFileArg(sdk.path(b, "std/Io/Threaded.zig"));
    const patched = patch.addOutputFileArg("Threaded.zig");
    const lib = b.addWriteFiles();
    _ = lib.addCopyDirectory(sdk, "", .{ .exclude_extensions = &.{"Threaded.zig"} });
    _ = lib.addCopyFile(patched, "std/Io/Threaded.zig");
    return lib.getDirectory();
}

/// Dependency build options shared by local path packages (`ui`, `vscode_textmate`,
/// `iconv-lite` and `minimist`) apply to their exported modules.
fn codegenDependencyArgs(options: CodegenOptions) struct {
    strip: bool,
    @"fast-dev": bool,
} {
    return .{
        .strip = options.strip orelse false,
        .@"fast-dev" = options.error_tracing == false,
    };
}

/// Expose each standalone package command in the checkout's build graph.
fn addPackageSteps(b: *std.Build, prefix: []const u8, dep: *std.Build.Dependency) void {
    var steps = dep.builder.top_level_steps.iterator();
    while (steps.next()) |entry| {
        const name = entry.key_ptr.*;
        if (std.mem.eql(u8, name, "install") or std.mem.eql(u8, name, "uninstall")) continue;
        const package_step = entry.value_ptr.*;
        b.step(b.fmt("{s}-{s}", .{ prefix, name }), package_step.description).dependOn(&package_step.step);
    }
}

// Although this function looks imperative, note that its job is to
// declaratively construct a build graph that will be executed by an external
// runner.
pub fn build(b: *std.Build) void {
    const boundary_check = b.addExecutable(.{
        .name = "check-workbench",
        .root_module = b.createModule(.{
            .root_source_file = b.path("scripts/check-workbench.zig"),
            .target = b.graph.host,
        }),
    });
    const check = b.addRunArtifact(boundary_check);
    check.setCwd(b.path("."));
    // The checker reads the worktree at runtime, including unregistered files.
    check.has_side_effects = true;
    const boundaries = b.step("check-workbench", "Check workbench composition and import boundaries");
    boundaries.dependOn(&check.step);
    const policy_tests = b.addTest(.{ .root_module = boundary_check.root_module });
    boundaries.dependOn(&b.addRunArtifact(policy_tests).step);
    @import("scripts/check-workbench-fixtures.zig").addTests(b, boundaries, boundary_check);

    const target = @import("ui").windowTarget(b);

    // Standard optimization options allow the person running `zig build` to select
    // between Debug, ReleaseSafe, ReleaseFast, and ReleaseSmall. Here we do not
    // set a preferred release mode, allowing the user to decide how to optimize.
    const optimize = b.standardOptimizeOption(.{});

    // Fast local iteration: skipping DWARF, unwind tables and error tracing
    // halves LLVM codegen time and peak RAM in Debug builds. Keep the default
    // `zig build` fully debuggable; this is opt-in.
    const fast_dev = b.option(bool, "fast-dev", "Skip DWARF, unwind tables and error tracing in Debug builds (~2x faster LLVM)") orelse false;
    const strip = b.option(bool, "strip", "Strip debug info from compiled Zig modules (defaults to -Dfast-dev)") orelse fast_dev;
    const use_llvm = b.option(bool, "use-llvm", "Override Zig's LLVM codegen backend (e.g. -Duse-llvm=false on x86_64-linux)");
    const watcher_only = b.option(bool, "watcher-only", "Build only the file-watcher tests") orelse false;
    const skip_boundaries = b.option(bool, "skip-boundaries", "Skip check-workbench when running `zig build test`") orelse false;
    const magickwand = b.option(bool, "magickwand", "Link ImageMagick and LunaSVG (disable for text-only fast dev builds)") orelse !watcher_only;
    const native_macos = target.result.os.tag == .macos and b.graph.host.result.os.tag == .macos;
    const gui_enabled = b.option(bool, "gui", "Build the native GUI executable (minecode-gui)") orelse native_macos;
    const codegen = CodegenOptions{
        .optimize = optimize,
        .strip = if (strip) true else null,
        .error_tracing = if (fast_dev) false else null,
        .unwind_tables = if (fast_dev) .none else null,
        .use_llvm = use_llvm,
        .zig_lib_dir = windowsZigLib(b, target),
    };

    // User installations get these features from Open VSX. The complete pinned
    // bundles can still be staged in a separate prefix for interoperability tests.
    const gallery_extensions = b.option(bool, "gallery-extensions", "Omit optional Open VSX language-feature packages from the install") orelse true;
    const enable_fsevents = fseventsEnabled(b, target);
    const onig_paths = OnigPaths{
        .include_dir = b.option([]const u8, "onig-include", "Directory containing oniguruma.h"),
        .lib_dir = b.option([]const u8, "onig-lib", "Directory containing the oniguruma library"),
    };
    // Use the same pinned Oniguruma sources for development, CI and releases.
    // Explicit system paths or -Donig-static=false select a system library.
    const onig_static = b.option(bool, "onig-static", "Compile and statically link the vendored Oniguruma sources") orelse
        (onig_paths.include_dir == null and onig_paths.lib_dir == null);

    // The Windows spawn regression needs no editor or workbench dependencies.
    const process_tests = b.addTest(.{
        .name = "process_tests",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/process_tests.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    if (target.result.os.tag == .windows) linkWindowsProcessJob(b, process_tests.root_module);
    applyCompileOptions(process_tests, codegen);
    b.step("test-processes", "Run the Windows process regression tests").dependOn(&b.addRunArtifact(process_tests).step);
    b.step("check-processes", "Compile the process regression tests").dependOn(&process_tests.step);

    const dependency_codegen = codegenDependencyArgs(codegen);
    const ui_bench_args = b.option(
        []const u8,
        "bench-args",
        "Extra arguments for ui-bench (for example -Dbench-args=\"--runs 3 --markdown\")",
    ) orelse "";
    const ui_dep = b.dependency("ui", .{
        .target = target,
        .optimize = optimize,
        .strip = dependency_codegen.strip,
        .@"fast-dev" = dependency_codegen.@"fast-dev",
        .magickwand = magickwand,
        .@"bench-args" = ui_bench_args,
        .url = b.option([]const u8, "url", "Image URL for the UI examples") orelse "",
    });
    const ui = ui_dep.module("ui");
    const ui_gui = ui_dep.module("ui_gui");
    const host = setupExtensionHost(b, gallery_extensions, target);
    const gallery_test_step = setupGalleryQualification(b, target, optimize, codegen, ui, magickwand);

    if (!watcher_only) {
        const onig = onigModule(b, target, optimize, onig_paths, onig_static);

        // A static build translates the same vendored header and lets this
        // build link one Oniguruma archive instead of a second system copy.
        const textmate_onig_include = if (onig_static)
            vendoredOnigInclude(b)
        else
            onig_paths.include_dir orelse "";
        const vscode_textmate_dep = b.dependency("vscode_textmate", .{
            .target = target,
            .optimize = optimize,
            .@"onig-include" = textmate_onig_include,
            .@"onig-lib" = onig_paths.lib_dir orelse "",
            .@"onig-link" = !onig_static,
            .strip = dependency_codegen.strip,
            .@"fast-dev" = dependency_codegen.@"fast-dev",
        });
        const vscode_textmate = vscode_textmate_dep.module("vscode_textmate");
        // Standalone test, inspect and bench targets all use this module.
        if (onig_static) vscode_textmate.addImport("oniguruma", onig);
        const minimist_dep = b.dependency("minimist", .{
            .target = target,
            .optimize = optimize,
            .strip = dependency_codegen.strip,
            .@"fast-dev" = dependency_codegen.@"fast-dev",
        });
        const minimist = minimist_dep.module("minimist");
        const iconv_dep = b.dependency("iconv_lite", .{
            .target = target,
            .optimize = optimize,
            .strip = dependency_codegen.strip,
            .@"fast-dev" = dependency_codegen.@"fast-dev",
        });
        const iconv = iconv_dep.module("iconv_lite");
        addPackageSteps(b, "iconv-lite", iconv_dep);
        const chardet_dep = b.dependency("chardet", .{
            .target = target,
            .optimize = optimize,
            .strip = dependency_codegen.strip,
            .@"fast-dev" = dependency_codegen.@"fast-dev",
        });
        const chardet = chardet_dep.module("chardet");
        addPackageSteps(b, "chardet", chardet_dep);
        addPackageSteps(b, "ui", ui_dep);
        if (ui_dep.builder.top_level_steps.get("gui-examples")) |gui_examples| {
            b.step("gui-examples", gui_examples.description).dependOn(&gui_examples.step);
        }
        addPackageSteps(b, "textmate", vscode_textmate_dep);
        addPackageSteps(b, "minimist", minimist_dep);
        const servers = LanguageServers.init(b, target, optimize, onig);
        if (!onig_static) {
            addOnigLibraryPath(b, servers.regexp, onig_paths);
            servers.regexp.linkSystemLibrary("onig", .{});
        }
        const vscode_syntax = vscodeSyntaxAssets(b, target, optimize);
        const vt = terminalVtModule(b, target, optimize, codegen);
        const terminal_vt = vt.module;
        const sqlite = sqliteModule(b, target, optimize, codegen);
        applyCodegenDeep(b, terminal_vt, codegen);
        applyCodegenDeep(b, servers.markdown, codegen);
        applyCodegenDeep(b, servers.json, codegen);
        applyCodegenDeep(b, vscode_syntax, codegen);

        // We will also create a module for our other entry point, 'main.zig'.
        const exe = b.addExecutable(.{
            .name = "minecode",
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/main.zig"),
                .target = target,
                .optimize = optimize,
            }),
        });
        applyCompileOptions(exe, codegen);

        const app_build_options = b.addOptions();
        app_build_options.addOption(bool, "host_integration", false);
        app_build_options.addOption(bool, "fsevents", enable_fsevents);
        app_build_options.addOption([]const u8, "version", b.option([]const u8, "version", "Product version printed by --version") orelse "0.15.0");
        app_build_options.addOption([]const u8, "commit", b.option([]const u8, "commit", "Revision printed by --version") orelse "Unknown commit");
        app_build_options.addOption(bool, "allocator_stack_traces", b.option(bool, "allocator-stack-traces", "Record allocation stack traces in Debug editor builds") orelse false);
        exe.root_module.addOptions("build_options", app_build_options);
        const workspace_search = createWorkspaceSearchDeps(b, target, optimize);
        exe.root_module.addImport("oniguruma", onig);
        addWorkspaceSearchDeps(exe.root_module, workspace_search);
        exe.root_module.addImport("vscode_textmate", vscode_textmate);
        exe.root_module.addImport("ui", ui);
        exe.root_module.addImport("minimist", minimist);
        exe.root_module.addImport("iconv_lite", iconv);
        exe.root_module.addImport("chardet", chardet);
        servers.addImports(exe.root_module);
        exe.root_module.addImport("vscode-syntax", vscode_syntax);
        exe.root_module.addImport("terminal-vt", terminal_vt);
        exe.root_module.addImport("sqlite", sqlite);
        if (!onig_static) {
            addOnigLibraryPath(b, exe.root_module, onig_paths);
            exe.root_module.linkSystemLibrary("onig", .{});
        }
        linkPtyLibraries(b, exe.root_module, target);
        linkMacFrameworks(exe.root_module, target, enable_fsevents);
        applyCodegenDeep(b, exe.root_module, codegen);

        // The macOS bundle uses Swift's linker driver for AppKit and GhosttyKit.
        // Reuse the CLI module, including its startup code and native libraries.
        if (target.result.os.tag == .macos) {
            const editor = b.addLibrary(.{ .name = "minecode", .root_module = exe.root_module });
            applyCompileOptions(editor, codegen);
            const link = b.step("macos-editor", "Stage static editor libraries for Minecode.app");
            for (editor.getCompileDependencies(false)) |dep| {
                // GhosttyKit itself exports the VT ABI in the desktop build.
                if (!dep.isStaticLibrary() or dep == vt.archive) continue;
                const install = b.addInstallFile(dep.getEmittedBin(), b.pathJoin(&.{ "macos-editor", dep.out_filename }));
                link.dependOn(&install.step);
            }
        }

        // This declares intent for the executable to be installed into the
        // standard location when the user invokes the "install" step (the default
        // step when running `zig build`).
        b.installArtifact(exe);

        // Install only the binary, skipping the ~390 built-in extension asset
        // steps that a full `zig build` stages for the workbench.
        const exe_install = b.addInstallArtifact(exe, .{});
        const exe_step = b.step("exe", "Install only the minecode binary (skips built-in extension assets)");
        exe_step.dependOn(&exe_install.step);

        // Compile minecode without LLVM codegen or linking. Zig passes
        // `-fno-emit-bin` automatically when no step consumes the emitted
        // binary, so this is a parse + AstGen + Sema + AIR check (~7s).
        const check_exe = b.addExecutable(.{
            .name = "minecode-check",
            .root_module = exe.root_module,
        });
        applyCompileOptions(check_exe, codegen);
        const check_step = b.step("check", "Type-check minecode without LLVM codegen or linking (~7s)");
        check_step.dependOn(&check_exe.step);

        // This *creates* a Run step in the build graph, to be executed when another
        // step is evaluated that depends on it. The next line below will establish
        // such a dependency.
        const run_cmd = b.addRunFile(b.graph.path(.install_bin, exe.out_filename));
        const catalog_step = b.step("builtin-extensions", "Install the pinned built-in extension manifests and declarative assets");
        installBuiltinExtensions(b, catalog_step, gallery_extensions) catch |err| {
            std.debug.panic("Could not stage built-in extensions: {s}", .{@errorName(err)});
        };
        b.getInstallStep().dependOn(catalog_step);
        run_cmd.step.dependOn(b.getInstallStep());
        run_cmd.addPassthruArgs();

        // This creates a build step. It will be visible in the `zig build --help` menu,
        // and can be selected like this: `zig build run`
        const run_step = b.step("run", "Run the app");
        run_step.dependOn(&run_cmd.step);

        // Native GUI executable (`minecode-gui`), importing `ui_gui` while
        // keeping `minecode` strictly TUI-only.
        const gui_exe = b.addExecutable(.{
            .name = "minecode-gui",
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/gui_main.zig"),
                .target = target,
                .optimize = optimize,
            }),
        });
        applyCompileOptions(gui_exe, codegen);
        gui_exe.root_module.addOptions("build_options", app_build_options);
        gui_exe.root_module.addImport("oniguruma", onig);
        addWorkspaceSearchDeps(gui_exe.root_module, workspace_search);
        gui_exe.root_module.addImport("vscode_textmate", vscode_textmate);
        gui_exe.root_module.addImport("ui", ui_gui);
        gui_exe.root_module.addImport("minimist", minimist);
        gui_exe.root_module.addImport("iconv_lite", iconv);
        gui_exe.root_module.addImport("chardet", chardet);
        servers.addImports(gui_exe.root_module);
        gui_exe.root_module.addImport("vscode-syntax", vscode_syntax);
        gui_exe.root_module.addImport("terminal-vt", terminal_vt);
        gui_exe.root_module.addImport("sqlite", sqlite);
        if (!onig_static) {
            addOnigLibraryPath(b, gui_exe.root_module, onig_paths);
            gui_exe.root_module.linkSystemLibrary("onig", .{});
        }
        linkPtyLibraries(b, gui_exe.root_module, target);
        linkMacFrameworks(gui_exe.root_module, target, enable_fsevents);
        applyCodegenDeep(b, gui_exe.root_module, codegen);

        const gui_install = b.addInstallArtifact(gui_exe, .{});
        if (gui_enabled) b.getInstallStep().dependOn(&gui_install.step);
        const gui_step = b.step("gui", "Install the native GUI minecode-gui binary and built-in extensions");
        gui_step.dependOn(&gui_install.step);
        gui_step.dependOn(catalog_step);

        const check_gui_exe = b.addExecutable(.{
            .name = "minecode-gui-check",
            .root_module = gui_exe.root_module,
        });
        applyCompileOptions(check_gui_exe, codegen);
        b.step("check-gui", "Type-check minecode-gui without LLVM codegen or linking").dependOn(&check_gui_exe.step);

        const run_gui_cmd = b.addRunFile(b.graph.path(.install_bin, gui_exe.out_filename));
        run_gui_cmd.step.dependOn(gui_step);
        run_gui_cmd.addPassthruArgs();
        b.step("run-gui", "Run the native GUI app (minecode-gui)").dependOn(&run_gui_cmd.step);

        const pool = TestPoolOptions{
            .workers = b.option(u16, "test-workers", "Shared unit and E2E worker limit (default: logical CPUs minus one)"),
            .timeout_ms = b.option(u32, "test-case-timeout-ms", "Wall-clock timeout for each parallel test case in milliseconds (E2E adds a 5s teardown grace to the worker kill)"),
        };
        if (pool.workers == 0) @panic("-Dtest-workers must be at least 1");
        const tests = setupTests(b, pool, target, optimize, codegen, onig, workspace_search, vscode_textmate, ui, ui_dep.module("ui_tests"), minimist, iconv, chardet, servers, vscode_syntax, terminal_vt, sqlite, onig_paths, onig_static, ui_bench_args);
        tests.dependOn(setupInstalledTests(b, pool, target, optimize, codegen, terminal_vt, ui, workspace_search.pcre2, host, gallery_test_step));
        if (!skip_boundaries) tests.dependOn(boundaries);
    }

    setupWatcherTests(b, target, optimize, codegen, ui);
}

const TestPoolOptions = struct {
    workers: ?u16,
    timeout_ms: ?u32,

    fn addArgs(self: TestPoolOptions, b: *std.Build, run: *std.Build.Step.Run) void {
        run.addArg(if (self.workers) |n| b.fmt("--minecode-test-workers={d}", .{n}) else "--minecode-test-workers=auto");
        if (self.timeout_ms) |ms| run.addArg(b.fmt("--minecode-test-timeout-ms={d}", .{ms}));
    }
    fn addE2eArgs(self: TestPoolOptions, b: *std.Build, run: *std.Build.Step.Run) void {
        run.addArg(if (self.workers) |n| b.fmt("--minecode-test-workers={d}", .{n}) else "--minecode-test-workers=auto");
        if (self.timeout_ms) |ms| {
            const hard = @min(@as(u64, ms) + 5_000, std.math.maxInt(u32));
            run.addArg(b.fmt("--minecode-test-timeout-ms={d}", .{hard}));
            run.addArg("--case-timeout-ms");
            run.addArg(b.fmt("{d}", .{ms}));
        }
    }
};

fn setupInstalledTests(b: *std.Build, pool: TestPoolOptions, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, codegen: CodegenOptions, vt: *std.Build.Module, ui: *std.Build.Module, pcre2: *std.Build.Module, host: *std.Build.Step, gallery: *std.Build.Step) *std.Build.Step {
    const support = b.createModule(.{ .root_source_file = b.path("src/e2e_support.zig"), .target = target, .optimize = optimize, .link_libc = true });
    support.addImport("terminal-vt", vt);
    support.addImport("ui", ui);
    linkPtyLibraries(b, support, target);
    const module = b.createModule(.{ .root_source_file = b.path("scripts/e2e/main.zig"), .target = target, .optimize = optimize, .link_libc = true });
    module.addImport("support", support);
    module.addImport("parallel-tests", b.createModule(.{ .root_source_file = b.path("scripts/parallel-tests.zig"), .target = target, .optimize = optimize }));
    module.addCSourceFile(.{ .file = b.path("scripts/e2e/watch.c") });
    linkMacFrameworks(module, target, target.result.os.tag == .macos);
    applyCodegenDeep(b, module, codegen);
    module.addImport("pcre2", pcre2);
    const runner = b.addExecutable(.{ .name = "minecode-e2e", .root_module = module });
    applyCompileOptions(runner, codegen);
    b.step("e2e-runner", "Build the standalone installed test driver").dependOn(&b.addInstallArtifact(runner, .{}).step);
    const unit = b.addTest(.{ .name = "e2e_runner_tests", .root_module = module });
    applyCompileOptions(unit, codegen);
    const test_step = b.step("test-e2e-runner", "Check the installed test driver and script syntax");
    test_step.dependOn(&b.addRunArtifact(unit).step);
    const fixture = b.addExecutable(.{
        .name = "parallel_case_fixture",
        .root_module = b.createModule(.{ .root_source_file = b.path("scripts/parallel-tests-fixture.zig"), .target = target, .optimize = optimize }),
    });
    applyCompileOptions(fixture, codegen);
    const overlap = b.addRunArtifact(fixture);
    overlap.addArgs(&.{ "--minecode-test-workers=2", "--minecode-test-slot-dir=." });
    overlap.setCwd(b.addTempFiles().getDirectory());
    test_step.dependOn(&overlap.step);
    const check = b.addRunArtifact(runner);
    check.addArgs(&.{ "--suite", "all", "--check" });
    test_step.dependOn(&check.step);
    const integration = b.addExecutable(.{
        .name = "e2e_runner_integration",
        .root_module = b.createModule(.{ .root_source_file = b.path("scripts/e2e/runner_test.zig"), .target = target, .optimize = optimize }),
    });
    applyCompileOptions(integration, codegen);
    const stub = b.addExecutable(.{
        .name = "e2e_runner_stub",
        .root_module = b.createModule(.{ .root_source_file = b.path("scripts/e2e/runner_stub.zig"), .target = target, .optimize = optimize }),
    });
    applyCompileOptions(stub, codegen);
    const run_integration = b.addRunArtifact(integration);
    run_integration.addArtifactArg(runner);
    run_integration.addArtifactArg(stub);
    // The timeout fixture measures the entire child process. Keep its
    // worker slot independent of other suites waiting on the checkout cache.
    run_integration.setCwd(b.addTempFiles().getDirectory());
    run_integration.stdio = .inherit;
    test_step.dependOn(&run_integration.step);
    const run = b.addRunArtifact(runner);
    pool.addE2eArgs(b, run);
    run.stdio = .inherit;
    const local = b.addRunArtifact(runner);
    pool.addE2eArgs(b, local);
    stageInstalledTests(b, local, host);
    local.addPassthruArgs();
    b.step("test-e2e-local", "Stage Minecode and run the installed workflows").dependOn(&local.step);
    run.addPassthruArgs();
    b.step("test-e2e", "Drive installed Minecode through a PTY or ConPTY").dependOn(&run.step);
    const typescript = b.addRunArtifact(runner);
    pool.addE2eArgs(b, typescript);
    stageInstalledTests(b, typescript, host);
    typescript.addArgs(&.{ "--suite", "gallery", "--test", "typescript-*" });
    b.step("test-gallery-typescript", "Exercise installed TypeScript through the terminal").dependOn(&typescript.step);
    const downloaded = b.addRunArtifact(runner);
    pool.addE2eArgs(b, downloaded);
    stageInstalledTests(b, downloaded, host);
    downloaded.addArgs(&.{ "--suite", "gallery" });
    gallery.dependOn(&downloaded.step);
    return test_step;
}

fn stageInstalledTests(b: *std.Build, run: *std.Build.Step.Run, host: *std.Build.Step) void {
    run.stdio = .inherit;
    run.step.dependOn(b.getInstallStep());
    run.step.dependOn(host);
    run.addArg("--package-dir");
    run.addDirectoryArg(b.graph.path(.install_prefix, ""));
}
// Keep public-registry downloads out of the deterministic local suites.
fn setupGalleryQualification(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.Optimize, codegen: CodegenOptions, ui: *std.Build.Module, magickwand: bool) *std.Build.Step {
    const capture = b.addExecutable(.{
        .name = "gallery-qualification-lock",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/gallery_qualification.zig"),
            .target = b.graph.host,
            .optimize = .ReleaseSafe,
            .link_libc = true,
        }),
    });
    // RequestService shares the UI package's HTTP cache, including the
    // standalone signed gallery installation and lock-capture tools.
    const host_release_ui = if (optimize == .safe and
        target.result.os.tag == b.graph.host.result.os.tag and
        target.result.cpu.arch == b.graph.host.result.cpu.arch)
        ui
    else
        b.dependency("ui", .{ .target = b.graph.host, .optimize = .ReleaseSafe, .magickwand = magickwand }).module("ui");
    capture.root_module.addImport("ui", host_release_ui);
    capture.root_module.addImport("language_support", languageSupport(b, b.graph.host, .safe));
    const run_capture = b.addRunArtifact(capture);
    run_capture.stdio = .inherit;
    b.step("capture-gallery-lock", "Resolve the frozen gallery targets and emit their package lock").dependOn(&run_capture.step);

    const filter = b.option([]const u8, "gallery-install-filter", "Filter downloaded gallery installation tests") orelse "Gallery install:";
    const tests = b.addTest(.{
        .name = "gallery_qualification_tests",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/gallery_qualification_tests.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
        .filters = &.{filter},
    });
    applyCompileOptions(tests, codegen);
    tests.root_module.addImport("ui", ui);
    tests.root_module.addImport("language_support", languageSupport(b, target, optimize));
    const run_tests = std.Build.Step.Run.create(b, "run gallery installation tests");
    run_tests.addArtifactArg(tests);
    run_tests.stdio = .inherit;
    const step = b.step("test-gallery-extensions", "Run real Open VSX package qualification tests");
    step.dependOn(&run_tests.step);
    return step;
}

const catalog_path = "share/minecode/extensions";

/// Install only data consumed by the workbench. Executable bundles use the
/// separate host build and are never loaded from this manifest directory.
fn installBuiltinExtensions(b: *std.Build, step: *std.Build.Step, gallery_extensions: bool) !void {
    const io = b.graph.io;
    const source = try b.root.joinString(b.allocator, "vscode/extensions");
    // Editor builds without the optional upstream submodule retain embedded
    // fallbacks. Do not register the configure dependency in that case: a
    // missing tracked directory makes a fresh configure fail with
    // FileSystemFailure before the fallback can be used.
    if (!fileExists(b, "vscode/extensions")) return;
    b.dependOnDirectoryContents(b.path("vscode/extensions"));
    var root = std.Io.Dir.cwd().openDir(io, source, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    defer root.close(io);
    var entries = root.iterate();
    while (try entries.next(io)) |entry| {
        if (entry.kind != .directory) continue;
        if (isDeferredOrTestExtension(entry.name) or (gallery_extensions and isGalleryExtension(entry.name))) continue;
        const src = b.pathJoin(&.{ source, entry.name });
        const dest = b.pathJoin(&.{ catalog_path, entry.name });
        const manifest = b.pathJoin(&.{ src, "package.json" });
        if (!fileExists(b, manifest)) continue;
        // node_modules and helper directories are not extension packages.
        b.dependOnFileContents(b.path(b.pathJoin(&.{ "vscode/extensions", entry.name, "package.json" })));
        const raw = try std.Io.Dir.cwd().readFileAlloc(io, manifest, b.allocator, .unlimited);
        defer b.allocator.free(raw);
        const data = try std.json.parseFromSlice(std.json.Value, b.allocator, raw, .{});
        defer data.deinit();
        const engines = data.value.object.get("engines") orelse continue;
        if (engines != .object or !engines.object.contains("vscode")) continue;
        var dir = try root.openDir(io, entry.name, .{ .iterate = true });
        defer dir.close(io);
        b.dependOnDirectoryContents(b.path(b.pathJoin(&.{ "vscode/extensions", entry.name })));
        var resources = dir.iterate();
        while (try resources.next(io)) |resource| {
            const from = b.path(b.pathJoin(&.{ "vscode/extensions", entry.name, resource.name }));
            const to = b.pathJoin(&.{ dest, resource.name });
            switch (resource.kind) {
                .file => {
                    if (std.mem.eql(u8, resource.name, "package.json") or
                        std.mem.eql(u8, resource.name, "package.nls.json") or
                        std.mem.endsWith(u8, resource.name, "configuration.json"))
                        step.dependOn(&b.addInstallFile(from, to).step);
                },
                .directory => {
                    if (std.mem.eql(u8, entry.name, "git") and std.mem.eql(u8, resource.name, "resources")) {
                        step.dependOn(&b.addInstallDirectory(.{ .source_dir = from, .install_dir = .prefix, .install_subdir = to }).step);
                    }
                    for ([_][]const u8{ "languages", "syntaxes", "snippets", "themes", "icons", "fileicons" }) |name| {
                        if (std.mem.eql(u8, resource.name, name)) {
                            step.dependOn(&b.addInstallDirectory(.{ .source_dir = from, .install_dir = .prefix, .install_subdir = to }).step);
                            break;
                        }
                    }
                },
                else => {},
            }
        }
    }
}

// One inventory is shared by the build, host bundler and release packager.
fn isGalleryExtension(name: []const u8) bool {
    var names = std.mem.tokenizeAny(u8, @embedFile("src/vs/platform/product/common/galleryExtensions.txt"), "\r\n");
    while (names.next()) |optional| if (std.mem.eql(u8, optional, name)) return true;
    return false;
}

fn isDeferredOrTestExtension(name: []const u8) bool {
    const excluded = [_][]const u8{
        "debug-auto-launch", "debug-server-ready",    "ipynb",                      "notebook-renderers",
        "vscode-api-tests",  "vscode-colorize-tests", "vscode-colorize-perf-tests", "vscode-test-resolver",
    };
    for (excluded) |entry| if (std.mem.eql(u8, name, entry)) return true;
    return false;
}

/// The extension host is a runtime asset, not a Zig artifact: bundling it
/// needs Bun 1.5+ and the `host/` dependencies. Keep it behind an explicit
/// step so `zig build` stays hermetic. CI supplies bundles built from the same
/// pinned checkout and still stages the target-specific runtime below.
fn setupExtensionHost(b: *std.Build, gallery_extensions: bool, target: std.Build.ResolvedTarget) *std.Build.Step {
    const host_step = b.step("host", "Bundle the extension host (host/dist/extensionHost.mjs)");
    const prebuilt = b.option(bool, "prebuilt-host", "Install existing host/dist bundles without rebuilding them") orelse false;
    const runtime_dir = "lib/minecode";
    const install_host = b.addInstallFile(b.path("host/dist/extensionHost.mjs"), runtime_dir ++ "/extensionHost.mjs");
    host_step.dependOn(&install_host.step);
    const math_renderer = b.addInstallFile(b.path("host/render-math.mjs"), runtime_dir ++ "/render-math.mjs");
    host_step.dependOn(&math_renderer.step);
    const product = b.addInstallFile(b.path("vscode/product.json"), runtime_dir ++ "/product.json");
    host_step.dependOn(&product.step);
    const install_extensions = b.addInstallDirectory(.{
        .source_dir = b.path(if (gallery_extensions) "host/dist/gallery-release-extensions" else "host/dist/extensions"),
        .install_dir = .prefix,
        .install_subdir = runtime_dir ++ "/extensions",
    });
    if (!prebuilt) {
        const host_build = b.addSystemCommand(&.{ "bun", "build.js" });
        host_build.setCwd(b.path("host"));
        install_host.step.dependOn(&host_build.step);
        const extensions_build = b.addSystemCommand(&.{ "bun", "build-builtin-extensions.js" });
        extensions_build.setCwd(b.path("host"));
        if (gallery_extensions) extensions_build.addArg("--gallery-extensions");
        install_extensions.step.dependOn(&extensions_build.step);
    }
    host_step.dependOn(&install_extensions.step);
    const runtime = b.addSystemCommand(&.{"bun"});
    runtime.addFileArg(b.path("host/runtime/stage.mjs"));
    runtime.addFileArg(b.path("host/runtime/package.json"));
    runtime.addFileArg(b.path("host/runtime/bun.lock"));
    runtime.addArg(switch (target.result.os.tag) {
        .macos => "darwin",
        .windows => "win32",
        else => @tagName(target.result.os.tag),
    });
    runtime.addArg(switch (target.result.cpu.arch) {
        .aarch64 => "arm64",
        .x86_64 => "x64",
        else => @tagName(target.result.cpu.arch),
    });
    const staged = runtime.addOutputDirectoryArg2("runtime", .{});
    const modules = b.addInstallDirectory(.{
        .source_dir = staged.path(b, "node_modules"),
        .install_dir = .prefix,
        .install_subdir = runtime_dir ++ "/node_modules",
    });
    host_step.dependOn(&modules.step);
    return host_step;
}

fn linkWindowsProcessJob(b: *std.Build, module: *std.Build.Module) void {
    module.link_libc = true;
    module.addCSourceFile(.{ .file = b.path("src/vs/base/node/processesWindows.c") });
}

fn linkPtyLibraries(b: *std.Build, module: *std.Build.Module, target: std.Build.ResolvedTarget) void {
    if (target.result.os.tag == .windows) {
        linkWindowsProcessJob(b, module);
        module.addCSourceFile(.{ .file = b.path("src/vs/platform/terminal/node/ptyWindows.c") });
    } else {
        module.addCSourceFile(.{ .file = b.path("src/vs/platform/terminal/node/processExit.c") });
    }
    // glibc keeps forkpty in libutil; macOS exposes it through libSystem and
    // musl includes it in libc.
    if (target.result.os.tag == .linux and target.result.abi == .gnu) {
        module.linkSystemLibrary("util", .{});
    }
}

/// The FSEvents backend is selected on macOS when the host can link the
/// CoreServices framework. Cross-compiling a macOS watcher test from Linux
/// keeps the kqueue fallback so the CI type-check does not need an SDK.
fn fseventsEnabled(b: *std.Build, target: std.Build.ResolvedTarget) bool {
    return target.result.os.tag == .macos and b.graph.host.result.os.tag == .macos;
}

fn linkMacFrameworks(module: *std.Build.Module, target: std.Build.ResolvedTarget, enabled: bool) void {
    if (!enabled) return;
    // Zig does not discover framework search paths for an explicit macOS
    // triple, even on a macOS host with the SDK installed.
    if (!target.query.isNativeOs()) {
        const b = module.owner;
        if (std.zig.system.darwin.getSdk(b.allocator, b.graph.io, &target.result)) |sdk| {
            module.addFrameworkPath(.{ .cwd_relative = b.pathJoin(&.{ sdk, "System/Library/Frameworks" }) });
            module.addLibraryPath(.{ .cwd_relative = b.pathJoin(&.{ sdk, "usr/lib" }) });
        }
    }
    module.linkFramework("CoreServices", .{});
    module.linkFramework("CoreFoundation", .{});
}

const TerminalVt = struct {
    module: *std.Build.Module,
    archive: *std.Build.Step.Compile,
};

fn terminalVtModule(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.Optimize, codegen: CodegenOptions) TerminalVt {
    // Kitty graphics is the integrated terminal's image protocol. Ghostty
    // wires its Wuffs pixel helpers into the ghostty-vt module when the
    // feature is on; the engine reuses that same module for PNG decoding.
    //
    // Ghostty's SIMD path also needs libc++ and the simdutf/highway C++
    // sources. The MSVC-targeted build does not supply them, and in a
    // cross-compiled aarch64 build the simdutf/highway artifacts are built
    // for the host. Use the scalar fallback for those targets.
    // Ghostty switches an unspecified Windows ABI to MSVC internally, but the
    // rest of this build uses Zig's native GNU ABI. Wuffs cannot be translated
    // with that mixed ABI, so make the matching GNU target explicit here.
    const ghostty_target = if (target.result.os.tag == .windows and target.query.abi == null) blk: {
        var query = target.query;
        query.abi = .gnu;
        break :blk b.resolveTargetQuery(query);
    } else target;
    const dep = b.lazyDependency("ghostty", .{
        .target = ghostty_target,
        .optimize = optimize,
        .@"vt-features" = "+kitty-graphics",
        .simd = target.result.os.tag != .windows and target.result.cpu.arch != .aarch64,
    }) orelse @panic("libghostty-vt dependency was not resolved");
    const abi_source = b.path("src/vs/workbench/contrib/terminal/browser/terminalVtAbi.zig");
    const abi = b.createModule(.{ .root_source_file = abi_source, .target = target, .optimize = optimize });
    // Wuffs exports weak calloc/free stubs when compiled without libc.
    // In a static musl executable those can satisfy other libraries' calls
    // before libc is searched, breaking Oniguruma during editor startup.
    const engine = b.createModule(.{ .root_source_file = b.path("src/vs/workbench/contrib/terminal/browser/terminalVtEngine.zig"), .target = target, .optimize = optimize, .link_libc = true });
    const ghostty_vt = dep.module("ghostty-vt");
    engine.addImport("ghostty-vt", ghostty_vt);
    // Ghostty adds the Wuffs module to the ghostty-vt import table only when
    // kitty graphics is enabled. The engine decodes PNG transmissions with
    // the same module instead of carrying a second C decoder build.
    if (ghostty_vt.import_table.get("wuffs")) |wuffs| engine.addImport("wuffs", wuffs);
    // The engine uses the same ABI declarations without linking back to itself.
    const types = b.createModule(.{ .root_source_file = abi_source });
    engine.addImport("terminal-vt", types);
    engine.addImport("cell-attrs", b.createModule(.{ .root_source_file = b.path("ui/src/render/attributes.zig") }));
    applyCodegenDeep(b, engine, codegen);
    const archive = b.addLibrary(.{ .name = "ghostty_vt_shim", .linkage = .static, .root_module = engine });
    applyCompileOptions(archive, codegen);
    b.step("terminal-vt-shim", "Install the terminal archive for symbol inspection").dependOn(&b.addInstallArtifact(archive, .{}).step);
    abi.linkLibrary(archive);
    return .{ .module = abi, .archive = archive };
}

const LanguageServers = struct {
    json: *std.Build.Module,
    markdown: *std.Build.Module,
    support: *std.Build.Module,
    regexp: *std.Build.Module,
    parser: *std.Build.Module,
    entities: *std.Build.Module,

    fn init(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.Optimize, onig: *std.Build.Module) LanguageServers {
        const json = b.dependency("json_language_server", .{ .target = target, .optimize = optimize, .@"external-onig" = true });
        const markdown = b.dependency("markdown_language_server", .{ .target = target, .optimize = optimize });
        const shared = b.dependency("language_server", .{ .target = target, .optimize = optimize });
        const regexp = shared.module("regexp");
        regexp.addImport("oniguruma", onig);
        return .{
            .json = json.module("json_language_server"),
            .markdown = markdown.module("markdown_language_server"),
            .support = shared.module("language_support"),
            .regexp = regexp,
            .parser = markdown.module("markdown"),
            .entities = markdown.module("markdown_entities"),
        };
    }

    fn addImports(self: LanguageServers, module: *std.Build.Module) void {
        module.addImport("json_language_server", self.json);
        module.addImport("markdown_language_server", self.markdown);
        module.addImport("language_support", self.support);
        module.addImport("regexp", self.regexp);
        module.addImport("markdown", self.parser);
        module.addImport("markdown_entities", self.entities);
    }
};

fn languageSupport(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.Optimize) *std.Build.Module {
    return b.dependency("language_server", .{ .target = target, .optimize = optimize }).module("language_support");
}

const VscodeGrammar = struct {
    language: []const u8,
    scope: []const u8,
    /// Path in the pinned VS Code checkout.
    path: []const u8,
    /// Vendored copy for checkouts without the `vscode/` submodule.
    fallback_path: []const u8 = "",
};

/// Grammars taken from the VS Code checkout, mirroring the extensions those
/// languages ship in. `src/support/grammars` keeps vendored fallbacks for the
/// languages without a usable extension grammar (zig, toml, yaml) and for the
/// pinned Markdown grammar.
const vscode_grammars = [_]VscodeGrammar{
    .{ .language = "json", .scope = "source.json", .path = "vscode/extensions/json/syntaxes/JSON.tmLanguage.json" },
    .{ .language = "jsonc", .scope = "source.json.comments", .path = "vscode/extensions/json/syntaxes/JSONC.tmLanguage.json" },
    .{ .language = "javascript", .scope = "source.js", .path = "vscode/extensions/javascript/syntaxes/JavaScript.tmLanguage.json" },
    .{ .language = "javascriptreact", .scope = "source.js.jsx", .path = "vscode/extensions/javascript/syntaxes/JavaScriptReact.tmLanguage.json" },
    .{ .language = "typescript", .scope = "source.ts", .path = "vscode/extensions/typescript-basics/syntaxes/TypeScript.tmLanguage.json" },
    .{ .language = "typescriptreact", .scope = "source.tsx", .path = "vscode/extensions/typescript-basics/syntaxes/TypeScriptReact.tmLanguage.json" },
    .{ .language = "python", .scope = "source.python", .path = "vscode/extensions/python/syntaxes/MagicPython.tmLanguage.json" },
    .{ .language = "ruby", .scope = "source.ruby", .path = "vscode/extensions/ruby/syntaxes/ruby.tmLanguage.json" },
    .{ .language = "rust", .scope = "source.rust", .path = "vscode/extensions/rust/syntaxes/rust.tmLanguage.json" },
    .{ .language = "go", .scope = "source.go", .path = "vscode/extensions/go/syntaxes/go.tmLanguage.json" },
    .{ .language = "c", .scope = "source.c", .path = "vscode/extensions/cpp/syntaxes/c.tmLanguage.json" },
    .{ .language = "cpp", .scope = "source.cpp", .path = "vscode/extensions/cpp/syntaxes/cpp.tmLanguage.json" },
    .{ .language = "", .scope = "source.cpp.embedded.macro", .path = "vscode/extensions/cpp/syntaxes/cpp.embedded.macro.tmLanguage.json" },
    .{ .language = "csharp", .scope = "source.cs", .path = "vscode/extensions/csharp/syntaxes/csharp.tmLanguage.json" },
    .{ .language = "java", .scope = "source.java", .path = "vscode/extensions/java/syntaxes/java.tmLanguage.json" },
    .{ .language = "swift", .scope = "source.swift", .path = "vscode/extensions/swift/syntaxes/swift.tmLanguage.json" },
    .{ .language = "html", .scope = "text.html.basic", .path = "vscode/extensions/html/syntaxes/html.tmLanguage.json" },
    .{ .language = "", .scope = "text.html.derivative", .path = "vscode/extensions/html/syntaxes/html-derivative.tmLanguage.json" },
    .{ .language = "css", .scope = "source.css", .path = "vscode/extensions/css/syntaxes/css.tmLanguage.json" },
    .{ .language = "scss", .scope = "source.css.scss", .path = "vscode/extensions/scss/syntaxes/scss.tmLanguage.json" },
    .{ .language = "markdown", .scope = "text.html.markdown", .path = "vscode/extensions/markdown-basics/syntaxes/markdown.tmLanguage.json", .fallback_path = "src/support/grammars/markdown.json" },
    .{ .language = "search-result", .scope = "text.searchResult", .path = "vscode/extensions/search-result/syntaxes/searchResult.tmLanguage.json" },
    .{ .language = "log", .scope = "text.log", .path = "vscode/extensions/log/syntaxes/log.tmLanguage.json" },
    .{ .language = "shellscript", .scope = "source.shell", .path = "vscode/extensions/shellscript/syntaxes/shell-unix-bash.tmLanguage.json" },
    .{ .language = "bash", .scope = "source.shell", .path = "vscode/extensions/shellscript/syntaxes/shell-unix-bash.tmLanguage.json" },
};

fn fileExists(b: *std.Build, path: []const u8) bool {
    std.Io.Dir.cwd().access(b.graph.io, path, .{}) catch return false;
    return true;
}

const VscodeLanguageConfiguration = struct {
    language: []const u8,
    /// Path in the pinned VS Code checkout.
    path: []const u8,
    /// Vendored copy for checkouts without `vscode`.
    fallback_path: []const u8 = "",
};

/// Language configurations from the VS Code extensions that contribute the
/// bundled languages. Upstream keeps them next to each extension manifest;
/// embedding them here lets the TUI consume the same comments, brackets,
/// auto-closing pairs, folding flag and indentation rules as VS Code.
const vscode_language_configurations = [_]VscodeLanguageConfiguration{
    .{ .language = "json", .path = "vscode/extensions/json/language-configuration.json", .fallback_path = "src/support/languageConfigurations/json.json" },
    .{ .language = "jsonc", .path = "vscode/extensions/json/language-configuration.json", .fallback_path = "src/support/languageConfigurations/json.json" },
    .{ .language = "javascript", .path = "vscode/extensions/javascript/javascript-language-configuration.json" },
    .{ .language = "javascriptreact", .path = "vscode/extensions/javascript/javascript-language-configuration.json" },
    .{ .language = "typescript", .path = "vscode/extensions/typescript-basics/language-configuration.json" },
    .{ .language = "typescriptreact", .path = "vscode/extensions/typescript-basics/language-configuration.json" },
    .{ .language = "python", .path = "vscode/extensions/python/language-configuration.json" },
    .{ .language = "rust", .path = "vscode/extensions/rust/language-configuration.json" },
    .{ .language = "go", .path = "vscode/extensions/go/language-configuration.json" },
    .{ .language = "c", .path = "vscode/extensions/cpp/language-configuration.json" },
    .{ .language = "cpp", .path = "vscode/extensions/cpp/language-configuration.json" },
    .{ .language = "java", .path = "vscode/extensions/java/language-configuration.json" },
    .{ .language = "html", .path = "vscode/extensions/html/language-configuration.json" },
    .{ .language = "css", .path = "vscode/extensions/css/language-configuration.json" },
    .{ .language = "scss", .path = "vscode/extensions/scss/language-configuration.json" },
    .{ .language = "markdown", .path = "vscode/extensions/markdown-basics/language-configuration.json" },
    .{ .language = "yaml", .path = "vscode/extensions/yaml/language-configuration.json" },
    .{ .language = "shellscript", .path = "vscode/extensions/shellscript/language-configuration.json" },
};

/// Builds a module containing the VS Code grammars and Dark+ theme files
/// embedded from the upstream checkout. When the checkout is unavailable the
/// package's own Dark+ theme is used and the package grammars stay in effect.
fn vscodeSyntaxAssets(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.Optimize,
) *std.Build.Module {
    const files = b.addWriteFiles();
    var source: std.ArrayList(u8) = .empty;
    source.appendSlice(b.allocator,
        \\const std = @import("std");
        \\
        \\pub const Grammar = struct { language: []const u8, scope: []const u8, data: []const u8 };
        \\pub const grammars = [_]Grammar{
        \\
    ) catch @panic("OOM");

    var missing_grammars: usize = 0;
    for (vscode_grammars) |grammar| {
        const source_path = if (fileExists(b, grammar.path))
            grammar.path
        else if (grammar.fallback_path.len > 0 and fileExists(b, grammar.fallback_path))
            grammar.fallback_path
        else {
            missing_grammars += 1;
            continue;
        };
        const file_name = std.fs.path.basename(source_path);
        const dest = std.fmt.allocPrint(b.allocator, "grammars/{s}", .{file_name}) catch @panic("OOM");
        _ = files.addCopyFile(.{ .cwd_relative = source_path }, dest);
        const line = std.fmt.allocPrint(
            b.allocator,
            "    .{{ .language = \"{s}\", .scope = \"{s}\", .data = @embedFile(\"{s}\") }},\n",
            .{ grammar.language, grammar.scope, dest },
        ) catch @panic("OOM");
        source.appendSlice(b.allocator, line) catch @panic("OOM");
    }
    if (missing_grammars > 0) {
        std.debug.print(
            "warning: {d} VS Code grammar(s) missing; run `git submodule update --init --depth 1 vscode` and rebuild for every language\n",
            .{missing_grammars},
        );
    }

    _ = files.add(
        "grammars/markdown-code-fences.tmLanguage.json",
        @embedFile("src/support/markdownCodeFences.tmLanguage.json"),
    );
    source.appendSlice(b.allocator,
        \\    .{ .language = "", .scope = "markdown.code.fences", .data = @embedFile("grammars/markdown-code-fences.tmLanguage.json") },
        \\
    ) catch @panic("OOM");

    // Languages without a usable VS Code grammar use local fallback
    // grammars under `src/support/grammars`.
    const fallback_grammars = [_]VscodeGrammar{
        .{ .language = "git-show", .scope = "text.git-show", .path = "src/support/grammars/git-show.json" },
        .{ .language = "zig", .scope = "source.zig", .path = "src/support/grammars/zig.json" },
        .{ .language = "toml", .scope = "source.toml", .path = "src/support/grammars/toml.json" },
        .{ .language = "yaml", .scope = "source.yaml", .path = "src/support/grammars/yaml.json" },
    };
    for (fallback_grammars) |grammar| {
        const file_name = std.fs.path.basename(grammar.path);
        const dest = std.fmt.allocPrint(b.allocator, "grammars/{s}", .{file_name}) catch @panic("OOM");
        _ = files.addCopyFile(.{ .cwd_relative = grammar.path }, dest);
        const line = std.fmt.allocPrint(
            b.allocator,
            "    .{{ .language = \"{s}\", .scope = \"{s}\", .data = @embedFile(\"{s}\") }},\n",
            .{ grammar.language, grammar.scope, dest },
        ) catch @panic("OOM");
        source.appendSlice(b.allocator, line) catch @panic("OOM");
    }

    source.appendSlice(b.allocator,
        \\};
        \\
        \\pub fn scopeForLanguage(language: []const u8) ?[]const u8 {
        \\    inline for (grammars) |grammar| {
        \\        if (grammar.language.len > 0 and std.mem.eql(u8, grammar.language, language)) return grammar.scope;
        \\    }
        \\    return null;
        \\}
        \\
        \\pub fn dataForScope(scope: []const u8) ?[]const u8 {
        \\    inline for (grammars) |grammar| {
        \\        if (std.mem.eql(u8, grammar.scope, scope)) return grammar.data;
        \\    }
        \\    return null;
        \\}
        \\
    ) catch @panic("OOM");

    source.appendSlice(b.allocator,
        \\pub const LanguageConfiguration = struct { language: []const u8, data: []const u8 };
        \\pub const language_configurations = [_]LanguageConfiguration{
        \\
    ) catch @panic("OOM");
    for (vscode_language_configurations) |configuration| {
        var path: ?[]const u8 = null;
        if (fileExists(b, configuration.path)) {
            path = configuration.path;
        } else if (configuration.fallback_path.len > 0 and fileExists(b, configuration.fallback_path)) {
            path = configuration.fallback_path;
        }
        const source_path = path orelse continue;
        const dest = std.fmt.allocPrint(b.allocator, "language-configurations/{s}.json", .{configuration.language}) catch @panic("OOM");
        _ = files.addCopyFile(.{ .cwd_relative = source_path }, dest);
        const line = std.fmt.allocPrint(
            b.allocator,
            "    .{{ .language = \"{s}\", .data = @embedFile(\"{s}\") }},\n",
            .{ configuration.language, dest },
        ) catch @panic("OOM");
        source.appendSlice(b.allocator, line) catch @panic("OOM");
    }
    source.appendSlice(b.allocator,
        \\};
        \\
        \\pub fn languageConfigurationData(language: []const u8) ?[]const u8 {
        \\    inline for (language_configurations) |configuration| {
        \\        if (std.mem.eql(u8, configuration.language, language)) return configuration.data;
        \\    }
        \\    return null;
        \\}
        \\
    ) catch @panic("OOM");

    const dark_plus_path = "vscode/extensions/theme-defaults/themes/dark_plus.json";
    const dark_vs_path = "vscode/extensions/theme-defaults/themes/dark_vs.json";
    if (fileExists(b, dark_plus_path) and fileExists(b, dark_vs_path)) {
        _ = files.addCopyFile(.{ .cwd_relative = dark_plus_path }, "themes/dark_plus.json");
        _ = files.addCopyFile(.{ .cwd_relative = dark_vs_path }, "themes/dark_vs.json");
        source.appendSlice(b.allocator,
            \\pub const dark_plus = @embedFile("themes/dark_plus.json");
            \\pub const dark_vs = @embedFile("themes/dark_vs.json");
            \\pub fn themeData(name: []const u8) ?[]const u8 {
            \\    if (std.mem.eql(u8, name, "dark_plus.json")) return dark_plus;
            \\    if (std.mem.eql(u8, name, "dark_vs.json")) return dark_vs;
            \\    return null;
            \\}
            \\
        ) catch @panic("OOM");
    } else {
        _ = files.addCopyFile(.{ .cwd_relative = "src/support/themes/dark-plus.json" }, "themes/dark_plus.json");
        source.appendSlice(b.allocator,
            \\pub const dark_plus = @embedFile("themes/dark_plus.json");
            \\pub fn themeData(name: []const u8) ?[]const u8 {
            \\    if (std.mem.eql(u8, name, "dark_plus.json")) return dark_plus;
            \\    return null;
            \\}
            \\
        ) catch @panic("OOM");
    }

    const root = files.add("syntax.zig", source.items);
    return b.createModule(.{
        .root_source_file = root,
        .target = target,
        .optimize = optimize,
    });
}

/// Translates the oniguruma C header into a Zig module. Zig 0.17 removed
/// `@cImport`, so C headers must be translated by the build system instead.
///
/// Search the usual Linux and macOS install prefixes instead of assuming a
/// single Homebrew location.
const OnigPaths = struct {
    include_dir: ?[]const u8 = null,
    lib_dir: ?[]const u8 = null,
};

fn onigModule(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.Optimize,
    paths: OnigPaths,
    static: bool,
) *std.Build.Module {
    if (static) {
        const include_dir = "third_party/oniguruma/src";
        if (!fileExists(b, include_dir ++ "/oniguruma.h")) @panic("vendored Oniguruma not found; run `git submodule update --init --depth 1 third_party/oniguruma`");
        const translate = b.addTranslateC(.{
            .root_source_file = b.path("src/support/oniguruma.h"),
            .target = target,
            .optimize = optimize,
        });
        translate.addIncludePath(b.path(include_dir));
        translate.defineCMacro("ONIG_STATIC", "1");

        const module = translate.createModule();
        module.addIncludePath(b.path(include_dir));
        module.linkLibrary(onigStaticLibrary(b, target, optimize));
        return module;
    }

    const include_dir = onigIncludeDir(b, paths) orelse @panic(
        "oniguruma.h not found; install oniguruma " ++
            "(macOS: brew install oniguruma, Debian/Ubuntu: apt install libonig-dev)",
    );

    const translate = b.addTranslateC(.{
        .root_source_file = b.path("src/support/oniguruma.h"),
        .target = target,
        .optimize = optimize,
    });
    translate.addIncludePath(.{ .cwd_relative = include_dir });

    const module = translate.createModule();
    module.addIncludePath(.{ .cwd_relative = include_dir });
    addOnigLibraryPath(b, module, paths);
    module.linkSystemLibrary("onig", .{});
    return module;
}

/// Absolute include directory for the vendored Oniguruma header. Dependency
/// build options take a path string, so this cannot stay a LazyPath.
fn vendoredOnigInclude(b: *std.Build) []const u8 {
    const build_dir = std.fs.path.dirname(@src().file) orelse ".";
    const absolute_build_dir = std.Io.Dir.cwd().realPathFileAlloc(
        b.graph.io,
        build_dir,
        b.allocator,
    ) catch @panic("could not resolve the build root");
    return b.pathJoin(&.{ absolute_build_dir, "third_party/oniguruma/src" });
}

/// Native static Oniguruma library built from the pinned submodule. POSIX
/// 64-bit targets share the LP64 configuration used by the aarch64 script;
/// Windows is LLP64 and uses Oniguruma's own win64 configuration.
fn onigStaticLibrary(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.Optimize) *std.Build.Step.Compile {
    const library = b.addLibrary(.{
        .name = "onig",
        .linkage = .static,
        .root_module = b.createModule(.{
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    library.root_module.addCSourceFiles(.{
        .root = b.path("third_party/oniguruma"),
        .files = &onig_sources,
        .flags = &.{ "-DHAVE_CONFIG_H", "-DONIG_STATIC" },
    });
    // The submodule stays untouched: config.h is supplied from this repository.
    if (target.result.os.tag == .windows) {
        const config = b.addWriteFiles();
        _ = config.addCopyFile(
            b.path("third_party/oniguruma/src/config.h.win64"),
            "config.h",
        );
        library.root_module.addIncludePath(config.getDirectory());
    } else {
        library.root_module.addIncludePath(b.path("third_party/oniguruma-config-aarch64"));
    }
    library.root_module.addIncludePath(b.path("third_party/oniguruma"));
    library.root_module.addIncludePath(b.path("third_party/oniguruma/src"));
    return library;
}

const onig_include_candidates = [_][]const u8{
    "/opt/homebrew/include", // Homebrew on Apple Silicon
    "/usr/local/include", // Homebrew on Intel macOS and /usr/local installs
    "/usr/include",
};

const onig_lib_candidates = [_][]const u8{
    "/opt/homebrew/lib",
    "/usr/local/lib",
    "/usr/lib/x86_64-linux-gnu", // Debian/Ubuntu multiarch
    "/usr/lib64",
    "/usr/lib",
};

fn onigIncludeDir(b: *std.Build, paths: OnigPaths) ?[]const u8 {
    if (paths.include_dir) |dir| {
        const header = std.fmt.allocPrint(b.allocator, "{s}/oniguruma.h", .{dir}) catch @panic("OOM");
        if (std.Io.Dir.accessAbsolute(b.graph.io, header, .{})) |_| return dir else |_| {}
    }
    for (onig_include_candidates) |dir| {
        const header = std.fmt.allocPrint(b.allocator, "{s}/oniguruma.h", .{dir}) catch @panic("OOM");
        if (std.Io.Dir.accessAbsolute(b.graph.io, header, .{})) |_| return dir else |_| {}
    }
    return null;
}

fn addOnigLibraryPath(b: *std.Build, module: *std.Build.Module, paths: OnigPaths) void {
    if (paths.lib_dir) |dir| {
        module.addLibraryPath(.{ .cwd_relative = dir });
        return;
    }
    for (onig_lib_candidates) |dir| {
        const names = [_][]const u8{ "libonig.so", "libonig.dylib", "libonig.a", "onig.lib" };
        for (names) |name| {
            const lib = std.fmt.allocPrint(b.allocator, "{s}/{s}", .{ dir, name }) catch @panic("OOM");
            if (std.Io.Dir.accessAbsolute(b.graph.io, lib, .{})) |_| {
                module.addLibraryPath(.{ .cwd_relative = dir });
                return;
            } else |_| {}
        }
    }
}

/// Sources needed by the native static library. The Oniguruma submodule also
/// contains helper programs (`mktable.c`) and the POSIX/Windows shims, which
/// are not part of the editor's regex/tokenizer path.
const onig_sources = [_][]const u8{
    "src/regparse.c",
    "src/regcomp.c",
    "src/regexec.c",
    "src/regenc.c",
    "src/regerror.c",
    "src/regext.c",
    "src/regsyntax.c",
    "src/regtrav.c",
    "src/regversion.c",
    "src/st.c",
    "src/reggnu.c",
    "src/unicode.c",
    "src/unicode_unfold_key.c",
    "src/unicode_fold1_key.c",
    "src/unicode_fold2_key.c",
    "src/unicode_fold3_key.c",
    "src/ascii.c",
    "src/utf8.c",
    "src/utf16_be.c",
    "src/utf16_le.c",
    "src/utf32_be.c",
    "src/utf32_le.c",
    "src/euc_jp.c",
    "src/euc_jp_prop.c",
    "src/sjis.c",
    "src/sjis_prop.c",
    "src/iso8859_1.c",
    "src/iso8859_2.c",
    "src/iso8859_3.c",
    "src/iso8859_4.c",
    "src/iso8859_5.c",
    "src/iso8859_6.c",
    "src/iso8859_7.c",
    "src/iso8859_8.c",
    "src/iso8859_9.c",
    "src/iso8859_10.c",
    "src/iso8859_11.c",
    "src/iso8859_13.c",
    "src/iso8859_14.c",
    "src/iso8859_15.c",
    "src/iso8859_16.c",
    "src/euc_tw.c",
    "src/euc_kr.c",
    "src/big5.c",
    "src/gb18030.c",
    "src/koi8_r.c",
    "src/cp1251.c",
    "src/onig_init.c",
};

fn setupWatcherTests(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.Optimize, codegen: CodegenOptions, ui: *std.Build.Module) void {
    // Watcher-only tests: compile and run without the POSIX TUI. This root is
    // also used to cross-check the Linux/macOS/Windows backends on a host that
    // cannot run the other targets' tests.
    const watcher_module = b.createModule(.{
        .root_source_file = b.path("src/watcher_tests.zig"),
        .target = target,
        .optimize = optimize,
    });
    // `vs/base/common/windowDispatch.zig` schedules timers through the UI
    // library's WorkerIo, so the watcher root needs the same module import as
    // the full test roots.
    watcher_module.addImport("ui", ui);
    watcher_module.addImport("language_support", languageSupport(b, target, optimize));
    const enable_fsevents = fseventsEnabled(b, target);
    const watcher_options = b.addOptions();
    watcher_options.addOption(bool, "fsevents", enable_fsevents);
    watcher_module.addOptions("build_options", watcher_options);
    linkMacFrameworks(watcher_module, target, enable_fsevents);
    applyCodegenDeep(b, watcher_module, codegen);
    const watcher_tests = b.addTest(.{
        .name = "watcher_tests",
        .root_module = watcher_module,
    });
    applyCompileOptions(watcher_tests, codegen);
    const run_watcher_tests = b.addRunArtifact(watcher_tests);
    const watcher_test_step = b.step("test-watcher", "Run file-watcher tests");
    watcher_test_step.dependOn(&run_watcher_tests.step);

    const check_watcher_step = b.step("check-watcher", "Compile the file-watcher tests without running them");
    check_watcher_step.dependOn(&watcher_tests.step);
}

/// SQLite is consumed through the `zig-sqlite` package: the amalgamation and
/// its Zig bindings are fetched into the Zig cache, never committed here.
fn sqliteModule(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.Optimize, codegen: CodegenOptions) *std.Build.Module {
    const module = b.dependency("sqlite", .{ .target = target, .optimize = optimize }).module("sqlite");
    applyCodegenDeep(b, module, codegen);
    return module;
}

const WorkspaceSearchDeps = struct {
    pcre2: *std.Build.Module,
    zlob: *std.Build.Module,
};

fn createWorkspaceSearchDeps(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.Optimize) WorkspaceSearchDeps {
    const generated = b.addWriteFiles();
    _ = generated.addCopyFile(b.path("third_party/pcre2/src/pcre2.h.generic"), "pcre2.h");
    _ = generated.addCopyFile(b.path("third_party/pcre2/src/config.h.generic"), "config.h");
    const tables = generated.addCopyFile(b.path("third_party/pcre2/src/pcre2_chartables.c.dist"), "pcre2_chartables.c");
    const header = b.addTranslateC(.{ .root_source_file = b.path("src/support/pcre2.h"), .target = target, .optimize = optimize, .link_libc = true });
    header.addIncludePath(generated.getDirectory());
    const bindings = header.createModule();
    bindings.addIncludePath(generated.getDirectory());
    bindings.addIncludePath(b.path("third_party/pcre2/src"));
    for ([_][]const u8{
        "HAVE_CONFIG_H",
        "PCRE2_STATIC",
        "SUPPORT_UNICODE",
        "SUPPORT_JIT",
        "SUPPORT_PCRE2_8",
        "HAVE_STDINT_H",
        "HAVE_STDLIB_H",
        "HAVE_STRING_H",
        "HAVE_BUILTIN_UNREACHABLE",
        "HAVE_BUILTIN_MUL_OVERFLOW",
    }) |name| bindings.addCMacro(name, "1");
    bindings.addCMacro("PCRE2_CODE_UNIT_WIDTH", "8");
    bindings.addCSourceFile(.{ .file = tables });
    bindings.addCSourceFiles(.{ .root = b.path("third_party/pcre2"), .files = &.{
        "src/pcre2_auto_possess.c",
        "src/pcre2_chkdint.c",
        "src/pcre2_compile.c",
        "src/pcre2_compile_cgroup.c",
        "src/pcre2_compile_class.c",
        "src/pcre2_config.c",
        "src/pcre2_context.c",
        "src/pcre2_convert.c",
        "src/pcre2_dfa_match.c",
        "src/pcre2_error.c",
        "src/pcre2_extuni.c",
        "src/pcre2_find_bracket.c",
        "src/pcre2_jit_compile.c",
        "src/pcre2_maketables.c",
        "src/pcre2_match.c",
        "src/pcre2_match_data.c",
        "src/pcre2_match_next.c",
        "src/pcre2_newline.c",
        "src/pcre2_ord2utf.c",
        "src/pcre2_pattern_info.c",
        "src/pcre2_script_run.c",
        "src/pcre2_serialize.c",
        "src/pcre2_string_utils.c",
        "src/pcre2_study.c",
        "src/pcre2_substitute.c",
        "src/pcre2_substring.c",
        "src/pcre2_tables.c",
        "src/pcre2_ucd.c",
        "src/pcre2_valid_utf.c",
        "src/pcre2_xclass.c",
    } });
    return .{
        .pcre2 = bindings,
        .zlob = b.dependency("zlob", .{ .target = target, .optimize = optimize }).module("zlob"),
    };
}

fn addWorkspaceSearchDeps(module: *std.Build.Module, deps: WorkspaceSearchDeps) void {
    module.addImport("pcre2", deps.pcre2);
    module.addImport("zlob", deps.zlob);
}

fn createTestRootModule(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.Optimize,
    codegen: CodegenOptions,
    onig: *std.Build.Module,
    workspace_search: WorkspaceSearchDeps,
    vscode_textmate: *std.Build.Module,
    ui: *std.Build.Module,
    minimist: *std.Build.Module,
    iconv: *std.Build.Module,
    chardet: *std.Build.Module,
    servers: LanguageServers,
    vscode_syntax: *std.Build.Module,
    terminal_vt: *std.Build.Module,
    sqlite: *std.Build.Module,
    onig_paths: OnigPaths,
    onig_static: bool,
    bench: bool,
    host_integration: bool,
    bench_file: []const u8,
    root_source_file: []const u8,
) *std.Build.Module {
    const module = b.createModule(.{
        .root_source_file = b.path(root_source_file),
        .target = target,
        .optimize = optimize,
    });
    module.addImport("oniguruma", onig);
    addWorkspaceSearchDeps(module, workspace_search);
    module.addImport("vscode_textmate", vscode_textmate);
    module.addImport("ui", ui);
    module.addImport("minimist", minimist);
    module.addImport("iconv_lite", iconv);
    module.addImport("chardet", chardet);
    servers.addImports(module);
    module.addImport("vscode-syntax", vscode_syntax);
    module.addImport("terminal-vt", terminal_vt);
    module.addImport("sqlite", sqlite);
    applyCodegenDeep(b, module, codegen);
    if (!onig_static) {
        addOnigLibraryPath(b, module, onig_paths);
        module.linkSystemLibrary("onig", .{});
    }
    linkPtyLibraries(b, module, target);

    const build_options = b.addOptions();
    build_options.addOption(bool, "bench", bench);
    build_options.addOption(bool, "host_integration", host_integration);
    build_options.addOption([]const u8, "bench_file", bench_file);
    const enable_fsevents = fseventsEnabled(b, target);
    build_options.addOption(bool, "fsevents", enable_fsevents);
    module.addOptions("build_options", build_options);
    linkMacFrameworks(module, target, enable_fsevents);
    return module;
}

/// A separately compiled and cached test executable, owned by one architectural
/// layer. Adding a root here is the only registration needed for `zig build
/// test`, `zig build check-tests` and the `test-<layer>` step.
const TestLayer = struct {
    artifact_name: []const u8,
    step_name: []const u8,
    root_source_file: []const u8,
};

const test_layers = [_]TestLayer{
    .{ .artifact_name = "base_tests", .step_name = "base", .root_source_file = "src/base_tests.zig" },
    .{ .artifact_name = "platform_tests", .step_name = "platform", .root_source_file = "src/platform_tests.zig" },
    .{ .artifact_name = "editor_core_tests", .step_name = "editor-core", .root_source_file = "src/editor_core_tests.zig" },
    .{ .artifact_name = "editor_tests", .step_name = "editor", .root_source_file = "src/editor_tests.zig" },
    .{ .artifact_name = "workbench_tests", .step_name = "workbench", .root_source_file = "src/workbench_tests.zig" },
    .{ .artifact_name = "tui_tests", .step_name = "tui", .root_source_file = "src/tui_tests.zig" },
};

/// Add one filtered test binary per given layer module to `step`. Focused
/// steps select only the layers that own matching test code so they do not
/// rebuild the rest of the tree.
fn addFocusedTestRuns(
    b: *std.Build,
    step: *std.Build.Step,
    name: []const u8,
    filters: []const []const u8,
    modules: []const *std.Build.Module,
    codegen: CodegenOptions,
) void {
    for (modules, 0..) |module, index| {
        const artifact = b.addTest(.{
            .name = b.fmt("{s}_{d}", .{ name, index }),
            .root_module = module,
            .filters = filters,
        });
        applyCompileOptions(artifact, codegen);
        step.dependOn(&b.addRunArtifact(artifact).step);
    }
}

/// Generate the layer runner from this SDK so Zig still owns test discovery,
/// reporting and allocator setup. The E2E executable imports the pool directly.
fn layerTestRunner(b: *std.Build, generator: *std.Build.Step.Compile, omit_traces: bool) std.Build.Step.Compile.TestRunner {
    const run = b.addRunArtifact(generator);
    run.addFileArg(std.Build.LazyPath.zig_lib.path(b, "compiler/test_runner.zig"));
    run.addArg(if (omit_traces) "no-traces" else "traces");
    const files = b.addWriteFiles();
    _ = files.addCopyFile(b.path("scripts/parallel-tests.zig"), "parallel-tests.zig");
    return .{ .path = files.addCopyFile(run.addOutputFileArg("test_runner.zig"), "test_runner.zig"), .mode = .server };
}

fn setupTests(b: *std.Build, pool: TestPoolOptions, target: std.Build.ResolvedTarget, optimize: std.builtin.Optimize, codegen: CodegenOptions, onig: *std.Build.Module, workspace_search: WorkspaceSearchDeps, vscode_textmate: *std.Build.Module, ui: *std.Build.Module, ui_tests_module: *std.Build.Module, minimist: *std.Build.Module, iconv: *std.Build.Module, chardet: *std.Build.Module, servers: LanguageServers, vscode_syntax: *std.Build.Module, terminal_vt: *std.Build.Module, sqlite: *std.Build.Module, onig_paths: OnigPaths, onig_static: bool, ui_bench_args: []const u8) *std.Build.Step {
    const test_step = b.step("test", "Run all tests");
    const test_shard_core = b.step("test-shard-core", "Run the core unit test shard (base, platform, editor, ui, textmate, minimist)");
    const test_shard_workbench = b.step("test-shard-workbench", "Run the workbench and TUI unit test shard (workbench, tui)");
    test_step.dependOn(test_shard_core);
    test_step.dependOn(test_shard_workbench);
    const bench_file = b.option(
        []const u8,
        "bench-file",
        "File opened by the benchmark tests (default src/vs/workbench/browser/workbench.zig)",
    ) orelse "src/vs/workbench/browser/workbench.zig";
    const test_filter = b.option(
        []const u8,
        "test-filter",
        "Only build and run tests whose name contains this string",
    );

    // One test binary per architectural layer. They compile independently and
    // in parallel, so editing vs/workbench or src/tui leaves the other roots
    // cached. `src/tests.zig` re-exports every root for benchmarks.
    const traces = b.option(bool, "tui-alloc-traces", "Record allocation stack traces in the macOS Debug TUI test suite") orelse false;
    const simple_backend = codegen.use_llvm == false and switch (target.result.cpu.arch) {
        .aarch64, .aarch64_be, .powerpc, .powerpcle, .powerpc64, .powerpc64le, .riscv64 => true,
        else => false,
    };
    const native_pool = !simple_backend and switch (target.result.os.tag) {
        .macos, .linux, .windows => true,
        else => false,
    };
    const generator = b.addExecutable(.{
        .name = "configure-layer-test-runner",
        .root_module = b.createModule(.{
            .root_source_file = b.path("scripts/configure-layer-test-runner.zig"),
            .target = b.graph.host,
            .optimize = .safe,
        }),
    });
    const runner = if (native_pool) layerTestRunner(b, generator, false) else null;
    const no_traces = target.result.os.tag == .macos and optimize == .debug and !traces;
    const no_traces_runner = if (no_traces) blk: {
        var configured = layerTestRunner(b, generator, true);
        if (simple_backend) configured.mode = .simple;
        break :blk configured;
    } else runner;
    if (runner != null and (pool.workers orelse 2) > 1 and test_filter == null) {
        const fixture = b.addTest(.{
            .name = "parallel_runner_fixture",
            .root_module = b.createModule(.{ .root_source_file = b.path("scripts/parallel-tests-fixture.zig"), .target = target, .optimize = optimize }),
            .test_runner = runner,
        });
        applyCompileOptions(fixture, codegen);
        const run = b.addRunArtifact(fixture);
        run.addArg("--minecode-test-workers=2");
        // The overlap test needs two slots even when every layer slot is busy.
        run.addArg("--minecode-test-slot-dir=.");
        run.setCwd(b.addTempFiles().getDirectory());
        test_shard_core.dependOn(&run.step);
    }
    var layer_steps: [test_layers.len]*std.Build.Step = undefined;
    var layer_modules: [test_layers.len]*std.Build.Module = undefined;
    for (test_layers, 0..) |layer, index| {
        const module = createTestRootModule(
            b,
            target,
            optimize,
            codegen,
            onig,
            workspace_search,
            vscode_textmate,
            ui,
            minimist,
            iconv,
            chardet,
            servers,
            vscode_syntax,
            terminal_vt,
            sqlite,
            onig_paths,
            onig_static,
            false,
            false,
            bench_file,
            layer.root_source_file,
        );
        layer_modules[index] = module;
        const uses_no_traces = std.mem.eql(u8, layer.step_name, "editor") or
            std.mem.eql(u8, layer.step_name, "workbench") or
            std.mem.eql(u8, layer.step_name, "tui");
        const artifact = b.addTest(.{
            .name = layer.artifact_name,
            .test_runner = if (uses_no_traces) no_traces_runner else runner,
            .filters = if (test_filter) |f| &.{f} else &.{},
            .root_module = module,
        });
        applyCompileOptions(artifact, codegen);
        const run = b.addRunArtifact(artifact);
        if (artifact.test_runner) |configured| {
            switch (configured.mode) {
                .simple => run.expectExitCode(0),
                .server => pool.addArgs(b, run),
            }
        }
        if (std.mem.eql(u8, layer.step_name, "workbench") or std.mem.eql(u8, layer.step_name, "tui")) {
            test_shard_workbench.dependOn(&run.step);
        } else {
            test_shard_core.dependOn(&run.step);
        }
        const layer_step = b.step(b.fmt("test-{s}", .{layer.step_name}), b.fmt("Run the {s} tests", .{layer.step_name}));
        layer_step.dependOn(&run.step);
        layer_steps[index] = layer_step;
    }
    const base_tests_module = layer_modules[0];
    const platform_tests_module = layer_modules[1];
    const editor_core_tests_module = layer_modules[2];
    const editor_tests_module = layer_modules[3];
    const workbench_tests_module = layer_modules[4];
    const tui_tests_module = layer_modules[5];

    // Type-check every layer test binary without LLVM codegen or linking.
    const check_tests_step = b.step("check-tests", "Type-check every test layer without LLVM codegen or linking");
    for (test_layers, 0..) |layer, index| {
        const artifact = b.addTest(.{
            .name = b.fmt("{s}_check", .{layer.artifact_name}),
            .filters = if (test_filter) |f| &.{f} else &.{},
            .root_module = layer_modules[index],
        });
        applyCompileOptions(artifact, codegen);
        check_tests_step.dependOn(&artifact.step);
    }

    // Focused parity runner for the terminal image decoder and its MagickWand
    // fixtures. It avoids the unrelated long-running search suites.
    const media_image_step = b.step("test-media-image", "Run terminal image decoder parity tests");
    addFocusedTestRuns(b, media_image_step, "media_image_tests", &.{"mediaImage"}, &.{workbench_tests_module}, codegen);
    test_shard_core.dependOn(&b.top_level_steps.get("iconv-lite-test").?.step);
    test_shard_core.dependOn(&b.top_level_steps.get("chardet-test").?.step);

    // Standalone minimist package tests run with the normal test target.
    const minimist_test_module = b.createModule(.{
        .root_source_file = b.path("minimist/test/tests.zig"),
        .target = target,
        .optimize = optimize,
    });
    minimist_test_module.addImport("minimist", minimist);
    applyCodegenDeep(b, minimist_test_module, codegen);
    const minimist_tests = b.addTest(.{
        .name = "minimist_tests",
        .root_module = minimist_test_module,
    });
    applyCompileOptions(minimist_tests, codegen);
    test_shard_core.dependOn(&b.addRunArtifact(minimist_tests).step);

    // Focused runner for the VS Code CLI parser and extension-management
    // command suites.
    const cli_test_step = b.step("test-cli", "Run CLI argument and extension-management tests");
    addFocusedTestRuns(
        b,
        cli_test_step,
        "cli_tests",
        &.{ "formatOptions", "parseArgs", "argvHelper", "ExtensionManagementCLI", "merge editor model", "mapping:", "mergeEditorSession", "app:" },
        &.{ platform_tests_module, workbench_tests_module, tui_tests_module },
        codegen,
    );

    // Focused runner for the editor core (`src/vs/editor/common/core`).
    const core_test_step = b.step("test-core", "Run editor core tests");
    addFocusedTestRuns(b, core_test_step, "core_tests", &.{"common.core."}, &.{editor_core_tests_module}, codegen);

    // Focused runner for the editor view-part suites. The full suite can block
    // in unrelated long-running search tests on some hosts.
    const view_test_step = b.step("test-view", "Run editor view-part tests");
    addFocusedTestRuns(
        b,
        view_test_step,
        "view_tests",
        &.{ "block decorations", "View:", "TerminalViewHost", "terminal view host", "view zones keep insertion order", "view collects content and margin overlays", "view overlays concatenate", "view fans configuration", "view exposes line widths", "view layout:", "renderLine:", "terminalEditorConfiguration:", "find widget:", "SearchWidget:", "FindController:", "FindModel:", "SuggestController:", "completionModel:", "suggestMemory:", "anchorSelect:", "parameterHints:", "codeLens:", "codeActionMenu:", "contentHoverStatusBar:", "margin:", "Editor:", "EditorGroupView:", "EditorPart:", "stickyScroll", "Statusbar", "activityBar", "tabBar", "Workbench: right click", "breadcrumbs", "breadcrumb", "Workbench: inactive breadcrumbs", "status bar context menu", "status bar escape", "tab context menu", "content widgets", "overlay widgets", "overlay surface paints", "golden frame", "tab overflow", "tab close button", "view pane header", "hiding the tab row", "snippet placeholder navigation", "top inset reserves", "find bar reserves", "addExtraSpaceOnTop", "input history", "replace input history", "findOnType and closeOnResult", "seedSearchStringFromSelection", "autoFindInSelection", "find history can be disabled", "dragging the sash", "diffEditorWidget:", "diffProviderFactory:", "gutterFeature:", "Workbench: git scm integration", "Diff editor commands", "command palette preserves registration order", "editorWorkerService:", "moved blocks create", "hide unchanged regions", "inline mode", "inline mode hides unchanged", "inline mode surfaces moved", "inline mode adds character", "closes to the right", "splits the captured tab", "closes saved tabs", "keeps dirty tabs", "duplicate tab", "split duplicates", "split copy shares", "editor group focus", "new group below", "move and duplicate editor group", "move editor into group", "splitEditorToRightGroup creates", "Workbench: clicking a pane body", "directional split commands", "splitEditor follows openSideBySideDirection", "directional group navigation", "closing the last tab", "dragging a tab", "dragging over a tab strip", "dropping a tab", "editor drag", "editorDropTarget:", "double click still pins", "openPath reveals", "serialize and restore multiple", "cell borders", "workbench.editor.navigationScope" },
        &.{ editor_tests_module, workbench_tests_module, tui_tests_module },
        codegen,
    );

    // Focused runner for the native Vim and editor-history suites. The full
    // suite occasionally blocks in unrelated long-running search tests.
    const vim_test_step = b.step("test-vim", "Run Vim and editor-history tests");
    addFocusedTestRuns(
        b,
        vim_test_step,
        "vim_tests",
        &.{ "Vim:", "Vim runtime", "historyService:", "TextEditorPaneSelection", "TokenizationUndo" },
        &.{ editor_tests_module, workbench_tests_module, tui_tests_module },
        codegen,
    );

    // Focused runner for the ported base storage library (Storage + SQLite).
    const storage_test_step = b.step("test-storage", "Run the base storage library tests");
    addFocusedTestRuns(
        b,
        storage_test_step,
        "storage_tests",
        &.{ "Storage Library:", "storage get/store", "storage emits", "storage keys", "application storage is independent", "Get Data", "Keys (", "Remove Data", "Exceptions (", "Persistence (", "imports legacy" },
        &.{ base_tests_module, platform_tests_module },
        codegen,
    );

    // Focused runner for the native Helix editing suite.
    const helix_test_step = b.step("test-helix", "Run Helix editing tests");
    addFocusedTestRuns(b, helix_test_step, "helix_tests", &.{"Helix"}, &.{ editor_tests_module, tui_tests_module }, codegen);

    // Strict reference cassette suite. This is a separate root and binary:
    // failures are engine-conformance work and do not block normal tests.
    const oracle_module = createTestRootModule(
        b,
        target,
        optimize,
        codegen,
        onig,
        workspace_search,
        vscode_textmate,
        ui,
        minimist,
        iconv,
        chardet,
        servers,
        vscode_syntax,
        terminal_vt,
        sqlite,
        onig_paths,
        onig_static,
        false,
        false,
        bench_file,
        "src/oracle_tests.zig",
    );
    const oracle_tests = b.addTest(.{
        .name = "oracle_tests",
        .root_module = oracle_module,
        .filters = &.{ "Vim cassette:", "Helix cassette:", "oracle cassette" },
    });
    applyCompileOptions(oracle_tests, codegen);
    const run_oracle_tests = b.addRunArtifact(oracle_tests);
    const oracle_test_step = b.step("test-oracle", "Run reference cassette tests");
    oracle_test_step.dependOn(&run_oracle_tests.step);

    // Per-engine lanes so CI can gate each recorder independently. Both
    // cassette suites are expected to stay green.
    const helix_oracle_tests = b.addTest(.{
        .name = "helix_oracle_tests",
        .root_module = oracle_module,
        .filters = &.{"Helix cassette:"},
    });
    applyCompileOptions(helix_oracle_tests, codegen);
    const run_helix_oracle_tests = b.addRunArtifact(helix_oracle_tests);
    const helix_oracle_test_step = b.step("test-oracle-helix", "Run Helix reference cassette tests");
    helix_oracle_test_step.dependOn(&run_helix_oracle_tests.step);

    const vim_oracle_tests = b.addTest(.{
        .name = "vim_oracle_tests",
        .root_module = oracle_module,
        .filters = &.{"Vim cassette:"},
    });
    applyCompileOptions(vim_oracle_tests, codegen);
    const run_vim_oracle_tests = b.addRunArtifact(vim_oracle_tests);
    const vim_oracle_test_step = b.step("test-oracle-vim", "Run Vim reference cassette tests");
    vim_oracle_test_step.dependOn(&run_vim_oracle_tests.step);

    // Multi-buffer/split window cassettes replay through the terminal
    // workbench, outside the editor-level oracle modules.
    const window_test_step = b.step("test-window-cassettes", "Run Vim and Helix split/buffer window cassettes");
    addFocusedTestRuns(b, window_test_step, "window_cassette_tests", &.{"window cassettes:"}, &.{tui_tests_module}, codegen);

    // Terminal-only test root: keeps the integrated-terminal tests runnable
    // without compiling the whole editor. `zig build test` covers them too.
    const terminal_tests = b.addTest(.{
        .name = "terminal_tests",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/terminal_tests.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    applyCompileOptions(terminal_tests, codegen);
    terminal_tests.root_module.addImport("ui", ui);
    terminal_tests.root_module.addImport("vscode_textmate", vscode_textmate);
    terminal_tests.root_module.addImport("vscode-syntax", vscode_syntax);
    servers.addImports(terminal_tests.root_module);
    terminal_tests.root_module.addImport("oniguruma", onig);
    if (!onig_static) {
        addOnigLibraryPath(b, terminal_tests.root_module, onig_paths);
        terminal_tests.root_module.linkSystemLibrary("onig", .{});
    }
    terminal_tests.root_module.addImport("terminal-vt", terminal_vt);
    terminal_tests.root_module.addImport("sqlite", sqlite);
    const terminal_options = b.addOptions();
    const enable_fsevents = fseventsEnabled(b, target);
    terminal_options.addOption(bool, "fsevents", enable_fsevents);
    terminal_tests.root_module.addOptions("build_options", terminal_options);
    linkPtyLibraries(b, terminal_tests.root_module, target);
    linkMacFrameworks(terminal_tests.root_module, target, enable_fsevents);
    applyCodegenDeep(b, terminal_tests.root_module, codegen);
    const run_terminal_tests = b.addRunArtifact(terminal_tests);
    const terminal_test_step = b.step("test-terminal", "Run integrated-terminal tests");
    terminal_test_step.dependOn(&run_terminal_tests.step);

    // The Node extension-host interop test needs Node and the esbuild bundle
    // in host/dist. Keep it out of the hermetic `test` step. The build option
    // `host_integration` replaces the old environment gate.
    const interop_progress = b.option(bool, "interop-progress", "Stream integration test names and results directly") orelse false;
    const interop_runner: ?std.Build.Step.Compile.TestRunner = if (no_traces) blk: {
        var configured = layerTestRunner(b, generator, true);
        if (interop_progress or simple_backend) configured.mode = .simple;
        break :blk configured;
    } else null;
    const extension_host_tests = b.addTest(.{
        .name = "extension_host_tests",
        .test_runner = interop_runner,
        .root_module = createTestRootModule(
            b,
            target,
            optimize,
            codegen,
            onig,
            workspace_search,
            vscode_textmate,
            ui,
            minimist,
            iconv,
            chardet,
            servers,
            vscode_syntax,
            terminal_vt,
            sqlite,
            onig_paths,
            onig_static,
            false,
            true,
            bench_file,
            "src/extension_host_tests.zig",
        ),
        .filters = &.{b.option([]const u8, "interop-filter", "Filter extension-host integration tests") orelse "Host integration:"},
    });
    applyCompileOptions(extension_host_tests, codegen);
    // The server-mode test runner reports after each test returns. In CI a
    // stuck interoperability test must also identify itself before it runs.
    const run_extension_host_tests = if (interop_progress) blk: {
        const run = std.Build.Step.Run.create(b, "run integration tests with progress");
        run.addArtifactArg(extension_host_tests);
        run.stdio = .inherit;
        break :blk run;
    } else b.addRunArtifact(extension_host_tests);
    const interop_step = b.step("test-extension-host", "Run the extension-host interop tests");
    interop_step.dependOn(&run_extension_host_tests.step);

    // Reuse the same workbench and pinned extension-host integration harness
    // without adding network-dependent tests to the ordinary integration suite.
    const gallery_workflows = b.addTest(.{
        .name = "gallery_workflow_tests",
        .root_module = extension_host_tests.root_module,
        .filters = &.{b.option([]const u8, "gallery-workflow-filter", "Filter downloaded gallery workflow tests") orelse "Gallery integration:"},
    });
    applyCompileOptions(gallery_workflows, codegen);
    const run_gallery_workflows = std.Build.Step.Run.create(b, "run gallery workflow tests");
    run_gallery_workflows.addArtifactArg(gallery_workflows);
    run_gallery_workflows.stdio = .inherit;
    // Elm may download the fixture's exact dependencies. Keep the compiler
    // cache separate from the user's ordinary ELM_HOME.
    run_gallery_workflows.setEnvironmentVariable("ELM_HOME", b.root.joinString(b.allocator, ".zig-cache/gallery-elm-home") catch @panic("OOM"));
    // The declarative tests need the normal built-in catalog.
    run_gallery_workflows.step.dependOn(b.getInstallStep());
    b.step("test-gallery-integration", "Exercise gallery extension internals").dependOn(&run_gallery_workflows.step);

    const markdown_test_step = b.step("test-markdown", "Run markdown/TextMate syntax tests");
    addFocusedTestRuns(b, markdown_test_step, "markdown_tests", &.{"markdown"}, &.{ editor_tests_module, workbench_tests_module }, codegen);

    // Native Markdown language-service suite. This is the focused runner for
    // `src/markdown_language_tests.zig`; the same tests are part of the
    // unconditional layer roots through `src/workbench_tests.zig`.
    const markdown_language_tests = b.addTest(.{
        .name = "markdown_language_service_tests",
        .filters = if (test_filter) |f| &.{f} else &.{},
        .root_module = createTestRootModule(
            b,
            target,
            optimize,
            codegen,
            onig,
            workspace_search,
            vscode_textmate,
            ui,
            minimist,
            iconv,
            chardet,
            servers,
            vscode_syntax,
            terminal_vt,
            sqlite,
            onig_paths,
            onig_static,
            false,
            false,
            bench_file,
            "src/markdown_language_tests.zig",
        ),
    });
    const run_markdown_language_tests = b.addRunArtifact(markdown_language_tests);
    const markdown_language_test_step = b.step("test-markdown-language-service", "Run native Markdown language service tests");
    markdown_language_test_step.dependOn(&run_markdown_language_tests.step);

    const json_filter = b.option([]const u8, "json-filter", "Filter native JSON language service tests");
    const json_tests = b.addTest(.{
        .name = "json_language_service_tests",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/json_tests.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
        .filters = if (json_filter) |f| &.{f} else &.{},
    });
    applyCompileOptions(json_tests, codegen);
    json_tests.root_module.addImport("oniguruma", onig);
    json_tests.root_module.addImport("ui", ui);
    servers.addImports(json_tests.root_module);
    applyCodegenDeep(b, json_tests.root_module, codegen);
    if (!onig_static) {
        addOnigLibraryPath(b, json_tests.root_module, onig_paths);
        json_tests.root_module.linkSystemLibrary("onig", .{});
    }
    const run_json_tests = b.addRunArtifact(json_tests);
    const json_test_step = b.step("test-json", "Run native JSON language service tests");
    json_test_step.dependOn(&run_json_tests.step);

    // Named modules own their tests. Keep them in the usual shards and
    // focused client suites while allowing independent server-only runs.
    for ([_]struct {
        name: []const u8,
        module: *std.Build.Module,
        focused: ?*std.Build.Step = null,
        filter: ?[]const u8 = null,
    }{
        .{ .name = "json-language-server", .module = servers.json, .focused = json_test_step, .filter = json_filter orelse test_filter },
        .{ .name = "markdown-language-server", .module = servers.markdown, .focused = markdown_language_test_step },
        .{ .name = "language-support", .module = servers.support },
        .{ .name = "regexp", .module = servers.regexp },
    }) |suite| {
        const tests = b.addTest(.{
            .name = suite.name,
            .root_module = suite.module,
            .filters = if (suite.filter orelse test_filter) |f| &.{f} else &.{},
        });
        applyCompileOptions(tests, codegen);
        const run = b.addRunArtifact(tests);
        if (suite.focused) |focused| {
            run.setCwd(b.path(suite.name));
            focused.dependOn(&run.step);
            test_shard_workbench.dependOn(&run.step);
            layer_steps[4].dependOn(&run.step);
        } else {
            test_shard_core.dependOn(&run.step);
            layer_steps[0].dependOn(&run.step);
        }
        b.step(b.fmt("{s}-test", .{suite.name}), b.fmt("Run the {s} package tests", .{suite.name})).dependOn(&run.step);
        check_tests_step.dependOn(&tests.step);
    }

    for ([_]struct { id: []const u8, name: []const u8, module: *std.Build.Module }{
        .{ .id = "json", .name = "JSON", .module = servers.json },
        .{ .id = "markdown", .name = "Markdown", .module = servers.markdown },
    }) |suite| {
        const directory = b.fmt("{s}-language-server", .{suite.id});
        const module = b.createModule(.{
            .root_source_file = b.path(b.fmt("{s}/bench.zig", .{directory})),
            .target = target,
            .optimize = optimize,
            // Both benchmark suites count allocations over std.heap.c_allocator.
            .link_libc = true,
        });
        // Benchmarks exercise the same sources with a different test root.
        var imports = suite.module.import_table.iterator();
        while (imports.next()) |entry| module.addImport(entry.key_ptr.*, entry.value_ptr.*);
        const options = b.addOptions();
        options.addOption(bool, "bench", true);
        module.addOptions("build_options", options);
        applyCodegenDeep(b, module, codegen);
        const filter = b.option([]const u8, b.fmt("{s}-bench-filter", .{suite.id}), b.fmt("Filter native {s} language service benchmarks", .{suite.name}));
        const tests = b.addTest(.{
            .name = b.fmt("{s}_bench", .{suite.id}),
            .root_module = module,
            .filters = &.{filter orelse b.fmt("benchmark: {s}", .{suite.name})},
        });
        applyCompileOptions(tests, codegen);
        const description = b.fmt("Run the native {s} language service benchmarks", .{suite.name});
        const run = std.Build.Step.Run.create(b, description);
        run.setCwd(b.path(directory));
        run.addArtifactArg(tests);
        run.stdio = .inherit;
        b.step(b.fmt("bench-{s}", .{suite.id}), description).dependOn(&run.step);
        test_shard_core.dependOn(&tests.step);
    }

    // Debug-build performance harness for the file-open/edit hot paths. The
    // tests are skipped in the normal suite unless this step enables them.
    const bench_tests = b.addTest(.{
        .name = "open_bench",
        .root_module = createTestRootModule(
            b,
            target,
            optimize,
            codegen,
            onig,
            workspace_search,
            vscode_textmate,
            ui,
            minimist,
            iconv,
            chardet,
            servers,
            vscode_syntax,
            terminal_vt,
            sqlite,
            onig_paths,
            onig_static,
            true,
            false,
            bench_file,
            "src/tests.zig",
        ),
        .filters = &.{b.option([]const u8, "bench-filter", "Filter file-open performance benchmarks") orelse "benchmark:"},
    });
    applyCompileOptions(bench_tests, codegen);
    const run_bench_tests = b.addRunArtifact(bench_tests);
    const bench_test_step = b.step("bench-open", "Run the Debug open/edit benchmarks");
    bench_test_step.dependOn(&run_bench_tests.step);

    const model_bench_tests = b.addTest(.{
        .name = "model_bench",
        .root_module = createTestRootModule(
            b,
            target,
            optimize,
            codegen,
            onig,
            workspace_search,
            vscode_textmate,
            ui,
            minimist,
            iconv,
            chardet,
            servers,
            vscode_syntax,
            terminal_vt,
            sqlite,
            onig_paths,
            onig_static,
            true,
            false,
            bench_file,
            "src/model_bench_tests.zig",
        ),
        .filters = &.{b.option([]const u8, "model-bench-filter", "Filter TextModel interface benchmarks") orelse "benchmark: TextModel"},
    });
    applyCompileOptions(model_bench_tests, codegen);
    const run_model_bench = std.Build.Step.Run.create(b, "run TextModel benchmarks");
    run_model_bench.addArtifactArg(model_bench_tests);
    run_model_bench.stdio = .inherit;
    const model_bench_step = b.step("bench-model", "Run the TextModel interface benchmarks");
    model_bench_step.dependOn(&run_model_bench.step);

    const diff_bench_module = b.createModule(.{
        .root_source_file = b.path("src/diff_bench_tests.zig"),
        .target = target,
        .optimize = optimize,
    });
    diff_bench_module.addImport("oniguruma", onig);
    diff_bench_module.addImport("vscode_textmate", vscode_textmate);
    diff_bench_module.addImport("ui", ui);
    servers.addImports(diff_bench_module);
    diff_bench_module.addImport("vscode-syntax", vscode_syntax);
    if (!onig_static) {
        addOnigLibraryPath(b, diff_bench_module, onig_paths);
        diff_bench_module.linkSystemLibrary("onig", .{});
    }
    const diff_bench_options = b.addOptions();
    diff_bench_options.addOption(bool, "bench", true);
    diff_bench_module.addOptions("build_options", diff_bench_options);
    applyCodegenDeep(b, diff_bench_module, codegen);
    const diff_bench_tests = b.addTest(.{
        .name = "diff_bench",
        .root_module = diff_bench_module,
        .filters = &.{b.option([]const u8, "diff-bench-filter", "Filter editor/common/diff benchmarks") orelse "benchmark: Diff"},
    });
    applyCompileOptions(diff_bench_tests, codegen);
    const run_diff_bench = std.Build.Step.Run.create(b, "run diff benchmarks");
    run_diff_bench.addArtifactArg(diff_bench_tests);
    run_diff_bench.stdio = .inherit;
    const diff_bench_step = b.step("bench-diff", "Run the editor/common/diff allocation and performance benchmarks");
    diff_bench_step.dependOn(&run_diff_bench.step);

    const diff_tests = b.addTest(.{
        .name = "diff_tests",
        .root_module = editor_core_tests_module,
        .filters = &.{
            "SequenceDiff:",
            "DynamicProgrammingDiffing:",
            "MyersDiffAlgorithm:",
            "computeMovedLines:",
            "DefaultLinesDiffComputer:",
            "optimizeSequenceDiffs:",
            "removeShortMatches:",
            "extendDiffsToEntireWordIfAppropriate:",
            "removeVeryShortMatchingLinesBetweenDiffs:",
            "LineSequence:",
            "LinesSliceCharSequence:",
            "Array2D",
            "isSpace",
            "LineRangeFragment:",
            "RangeMapping:",
            "verifyLinesDiff:",
            "DiffComputer",
            "LegacyLinesDiffComputer",
            "nullDocumentDiff",
            "LineDiffProvider:",
            "DiffAlgorithmName",
            "getBuiltin computes a diff",
            "resolves the default computer",
            "falls back to the built-in computer",
            "propagates errors for built-in algorithms",
        },
    });
    applyCompileOptions(diff_tests, codegen);
    const run_diff_tests = b.addRunArtifact(diff_tests);
    const diff_test_step = b.step("test-diff", "Run editor/common/diff unit tests");
    diff_test_step.dependOn(&run_diff_tests.step);

    const tree_bench_module = b.createModule(.{
        .root_source_file = b.path("src/tree_bench_tests.zig"),
        .target = target,
        .optimize = optimize,
    });
    tree_bench_module.addImport("ui", ui);
    servers.addImports(tree_bench_module);
    const tree_bench_options = b.addOptions();
    tree_bench_options.addOption(bool, "bench", true);
    tree_bench_module.addOptions("build_options", tree_bench_options);
    applyCodegenDeep(b, tree_bench_module, codegen);
    const tree_bench_tests = b.addTest(.{
        .name = "tree_bench",
        .root_module = tree_bench_module,
        .filters = &.{b.option([]const u8, "tree-bench-filter", "Filter base/ui/tree benchmarks") orelse "benchmark: Tree"},
    });
    applyCompileOptions(tree_bench_tests, codegen);
    const run_tree_bench = std.Build.Step.Run.create(b, "run tree benchmarks");
    run_tree_bench.addArtifactArg(tree_bench_tests);
    run_tree_bench.stdio = .inherit;
    const tree_bench_step = b.step("bench-tree", "Run the base/ui/tree allocation and performance benchmarks");
    tree_bench_step.dependOn(&run_tree_bench.step);

    const observable_bench_module = b.createModule(.{
        .root_source_file = b.path("src/observable_bench_tests.zig"),
        .target = target,
        .optimize = optimize,
    });
    const observable_bench_options = b.addOptions();
    observable_bench_options.addOption(bool, "bench", true);
    observable_bench_module.addOptions("build_options", observable_bench_options);
    applyCodegenDeep(b, observable_bench_module, codegen);
    const observable_bench_tests = b.addTest(.{
        .name = "observable_bench",
        .root_module = observable_bench_module,
        .filters = &.{b.option([]const u8, "observable-bench-filter", "Filter base/common/observable benchmarks") orelse "benchmark: Observable"},
    });
    applyCompileOptions(observable_bench_tests, codegen);
    const run_observable_bench = std.Build.Step.Run.create(b, "run observable benchmarks");
    run_observable_bench.addArtifactArg(observable_bench_tests);
    run_observable_bench.stdio = .inherit;
    const observable_bench_step = b.step("bench-observable", "Run the base/common/observable allocation and performance benchmarks");
    observable_bench_step.dependOn(&run_observable_bench.step);

    // The base tree implementations and their workbench consumers live in
    // different layers, so the focused step runs one filtered binary per layer.
    const tree_filters = &.{
        "IndexTreeModel:",
        "IndexTree:",
        "ObjectTreeModel:",
        "ObjectTree:",
        "CompressedObjectTreeModel:",
        "CompressibleObjectTree:",
        "AbstractTree:",
        "DataTree:",
        "AsyncDataTree:",
        "Explorer",
        "TreeView",
        "Outline",
        "BulkEdit",
        "MultiDiffEditor",
        "Breadcrumbs",
    };
    const tree_tests = b.addTest(.{
        .name = "tree_tests",
        .root_module = base_tests_module,
        .filters = tree_filters,
    });
    applyCompileOptions(tree_tests, codegen);
    const tree_workbench_tests = b.addTest(.{
        .name = "tree_workbench_tests",
        .root_module = workbench_tests_module,
        .filters = tree_filters,
    });
    applyCompileOptions(tree_workbench_tests, codegen);
    const tree_test_step = b.step("test-tree", "Run base/ui/tree and tree-consumer tests");
    tree_test_step.dependOn(&b.addRunArtifact(tree_tests).step);
    tree_test_step.dependOn(&b.addRunArtifact(tree_workbench_tests).step);

    const ui_bench_exe = b.addExecutable(.{
        .name = "ui_bench",
        .root_module = b.createModule(.{
            .root_source_file = b.path("ui/bench/run.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    ui_bench_exe.root_module.addImport("ui", ui);
    applyCodegenDeep(b, ui_bench_exe.root_module, codegen);
    applyCompileOptions(ui_bench_exe, codegen);
    const run_ui_bench = b.addRunArtifact(ui_bench_exe);
    var ui_bench_args_it = std.mem.tokenizeScalar(u8, ui_bench_args, ' ');
    while (ui_bench_args_it.next()) |arg| run_ui_bench.addArg(arg);
    const ui_bench_step = b.step("bench-ui", "Run the UI library stress benchmarks");
    ui_bench_step.dependOn(&run_ui_bench.step);
    // Compile the benchmark as part of `test` so it cannot rot; do not run it.
    test_shard_core.dependOn(&ui_bench_exe.step);

    const ui_tests = b.addTest(.{
        .name = "ui_tests",
        .root_module = ui_tests_module,
    });
    applyCompileOptions(ui_tests, codegen);
    const run_ui_tests = b.addRunArtifact(ui_tests);
    test_shard_core.dependOn(&run_ui_tests.step);

    // The textmate test binary is the exported package module itself; no
    // second dependency evaluation is needed.
    const vscode_textmate_tests = b.addTest(.{
        .name = "vscode_textmate_tests",
        .root_module = vscode_textmate,
    });
    applyCompileOptions(vscode_textmate_tests, codegen);
    const run_vscode_textmate_tests = b.addRunArtifact(vscode_textmate_tests);
    test_shard_core.dependOn(&run_vscode_textmate_tests.step);

    const textmate_bench_exe = b.addExecutable(.{
        .name = "textmate_bench",
        .root_module = b.createModule(.{
            .root_source_file = b.path("textmate/benchmark/benchmark.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    textmate_bench_exe.root_module.addImport("vscode_textmate", vscode_textmate);
    applyCodegenDeep(b, textmate_bench_exe.root_module, codegen);
    applyCompileOptions(textmate_bench_exe, codegen);
    const run_textmate_bench = b.addRunArtifact(textmate_bench_exe);
    run_textmate_bench.addPassthruArgs();
    const textmate_bench_step = b.step("bench-textmate", "Run the vscode-textmate tokenization benchmarks");
    textmate_bench_step.dependOn(&run_textmate_bench.step);
    test_shard_core.dependOn(&textmate_bench_exe.step);

    const search_bench_module = b.createModule(.{
        .root_source_file = b.path("src/search_bench_tests.zig"),
        .target = target,
        .optimize = optimize,
    });
    addWorkspaceSearchDeps(search_bench_module, workspace_search);
    search_bench_module.addImport("ui", ui);
    servers.addImports(search_bench_module);
    const search_bench_options = b.addOptions();
    search_bench_options.addOption(bool, "bench", true);
    search_bench_module.addOptions("build_options", search_bench_options);
    applyCodegenDeep(b, search_bench_module, codegen);
    const search_bench_tests = b.addTest(.{
        .name = "search_bench",
        .root_module = search_bench_module,
        .filters = &.{b.option([]const u8, "search-bench-filter", "Filter workspace text-search benchmarks") orelse "benchmark: Search"},
    });
    applyCompileOptions(search_bench_tests, codegen);
    const run_search_bench = std.Build.Step.Run.create(b, "run workspace search benchmarks");
    run_search_bench.addArtifactArg(search_bench_tests);
    run_search_bench.stdio = .inherit;
    const search_bench_step = b.step("bench-search", "Run the workspace text-search performance benchmarks");
    search_bench_step.dependOn(&run_search_bench.step);
    return test_step;
}
