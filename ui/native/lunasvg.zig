//! Static LunaSVG and its bundled PlutoVG, built from the pinned source lists.
const std = @import("std");

pub fn link(b: *std.Build, ui: *std.Build.Module, target: std.Build.ResolvedTarget, optimize: std.builtin.Optimize) void {
    const module = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .link_libcpp = true,
    });
    const root = b.path("third_party/lunasvg");
    module.addIncludePath(root.path(b, "include"));
    module.addIncludePath(root.path(b, "plutovg/include"));
    module.addCSourceFiles(.{
        .root = root.path(b, "plutovg/source"),
        .files = &.{
            "plutovg-blend.c",     "plutovg-canvas.c",     "plutovg-font.c",
            "plutovg-matrix.c",    "plutovg-paint.c",      "plutovg-path.c",
            "plutovg-rasterize.c", "plutovg-surface.c",    "plutovg-ft-math.c",
            "plutovg-ft-raster.c", "plutovg-ft-stroker.c",
        },
        .flags = &.{ "-std=gnu11", "-DPLUTOVG_BUILD_STATIC", "-DSTBI_MAX_DIMENSIONS=16384" },
    });
    const cpp_flags = &.{
        "-std=c++17",
        "-DLUNASVG_BUILD_STATIC",
        "-DPLUTOVG_BUILD_STATIC",
        // Redirect only LunaSVG's external image lookup, leaving embedded data
        // images and PlutoVG's own system font discovery intact.
        "-Dplutovg_surface_load_from_image_file=minecode_svg_external_image",
    };
    module.addCSourceFiles(.{
        .root = root.path(b, "source"),
        .files = &.{
            "lunasvg.cpp",        "graphics.cpp",        "svgelement.cpp", "svggeometryelement.cpp",
            "svglayoutstate.cpp", "svgpaintelement.cpp", "svgparser.cpp",  "svgproperty.cpp",
            "svgrenderstate.cpp", "svgtextelement.cpp",
        },
        .flags = cpp_flags,
    });
    module.addCSourceFile(.{ .file = b.path("src/image/lunasvg_shim.cpp"), .flags = cpp_flags });
    ui.linkLibrary(b.addLibrary(.{ .name = "minecode_lunasvg", .linkage = .static, .root_module = module }));
}
