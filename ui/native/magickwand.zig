//! Static MagickWand build for the standalone UI package.
//!
//! The sources are pinned git submodules under `third_party/`. The generated
//! configuration headers in `native/config/<target>/` were produced from those
//! sources with Q8, HDRI disabled, no modules and no external delegates except
//! JPEG, PNG, TIFF, WebP and zlib. Keeping the target headers here makes the
//! editor, library tests, examples and release builds share one C build.
//!
//! Only the coders the terminal preview needs are registered. BMP, GIF and ICO
//! use MagickCore itself. JPEG, PNG, TIFF and WebP use the pinned codec
//! libraries. Nothing is loaded from the host at run time.

const std = @import("std");

pub const image_magick_version = "7.1.2-36";

/// The pinned C codecs are optimized even in Debug application builds.
/// Unoptimized ImageMagick/libpng took ~39s to decode and PNG-encode the
/// 117-frame Swift walkthrough GIF; an optimized build takes ~2s. Keeping
/// the C libraries optimized makes UI tests and Debug examples usable without
/// changing Zig's own debug checks.
fn nativeOptimize(optimize: std.builtin.Optimize) std.builtin.Optimize {
    return if (optimize == .debug) .fast else optimize;
}

pub fn configKey(target: std.Build.ResolvedTarget) []const u8 {
    return switch (target.result.os.tag) {
        .windows => "windows-x86_64",
        .macos => "macos-arm64",
        .linux => switch (target.result.cpu.arch) {
            .aarch64 => "linux-aarch64-musl",
            else => "linux-x86_64",
        },
        else => @panic("the MagickWand build has no configuration for this target"),
    };
}

/// Binding used by `-Dmagickwand=false`: the same decoder API, no native
/// ImageMagick, zlib, PNG, JPEG or TIFF sources.
pub fn addStubBinding(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.Optimize,
) *std.Build.Module {
    return b.createModule(.{
        .root_source_file = b.path("native/magickwand_stub.zig"),
        .target = target,
        .optimize = optimize,
    });
}

/// Adds a translated MagickWand binding and all static dependencies to `ui`.
pub fn addBinding(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.Optimize,
) *std.Build.Module {
    const native_optimize = nativeOptimize(optimize);
    const key = configKey(target);
    const config_root = b.path(b.fmt("native/config/{s}", .{key}));
    const common_config = b.path("native/config/common");
    const image_magick = b.path("third_party/ImageMagick");
    const zlib_root = b.path("third_party/zlib");
    const png_root = b.path("third_party/libpng");
    const jpeg_root = b.path("third_party/libjpeg-turbo");
    const webp_root = b.path("third_party/libwebp");

    const zlib = b.addLibrary(.{
        .name = "minecode_zlib",
        .linkage = .static,
        .root_module = b.createModule(.{ .target = target, .optimize = native_optimize, .link_libc = true }),
    });
    if (target.result.os.tag == .linux) {
        zlib.root_module.addCSourceFiles(.{
            .root = zlib_root,
            .files = &zlib_sources,
            .flags = &.{ "-std=gnu11", "-D_DEFAULT_SOURCE=1", "-D_LARGEFILE64_SOURCE=1", "-DHAVE_UNISTD_H=1", "-DHAVE_STDARG_H=1" },
        });
    } else {
        zlib.root_module.addCSourceFiles(.{
            .root = zlib_root,
            .files = &zlib_sources,
            .flags = &.{ "-std=gnu11", "-DHAVE_UNISTD_H=1", "-DHAVE_STDARG_H=1" },
        });
    }
    zlib.root_module.addIncludePath(zlib_root);

    const png = b.addLibrary(.{
        .name = "minecode_png",
        .linkage = .static,
        .root_module = b.createModule(.{ .target = target, .optimize = native_optimize, .link_libc = true }),
    });
    png.root_module.addCSourceFiles(.{
        .root = png_root,
        .files = &png_sources,
        .flags = &.{ "-std=gnu11", "-DPNG_NO_CONFIG_H", "-DPNG_ARM_NEON_OPT=0", "-DPNG_INTEL_SSE_OPT=0" },
    });
    png.root_module.addIncludePath(common_config);
    png.root_module.addIncludePath(png_root);
    png.root_module.addIncludePath(zlib_root);
    png.root_module.linkLibrary(zlib);

    const jpeg = b.addLibrary(.{
        .name = "minecode_jpeg",
        .linkage = .static,
        .root_module = b.createModule(.{ .target = target, .optimize = native_optimize, .link_libc = true }),
    });
    jpeg.root_module.addCSourceFiles(.{
        .root = jpeg_root,
        .files = &jpeg_sources,
        .flags = &.{ "-std=gnu11", "-DWITH_SIMD=0" },
    });
    jpeg.root_module.addIncludePath(b.path(b.fmt("native/config/{s}/jpeg", .{key})));
    jpeg.root_module.addIncludePath(jpeg_root);
    jpeg.root_module.addIncludePath(b.path("third_party/libjpeg-turbo/src"));

    const tiff = b.addLibrary(.{
        .name = "minecode_tiff",
        .linkage = .static,
        .root_module = b.createModule(.{ .target = target, .optimize = native_optimize, .link_libc = true }),
    });
    if (target.result.os.tag == .windows) {
        tiff.root_module.addCSourceFiles(.{
            .root = b.path("third_party/libtiff/libtiff"),
            .files = &tiff_sources_windows,
            .flags = &.{ "-std=gnu11", "-DTIFF_DO_NOT_USE_NON_EXT_ALLOC_FUNCTIONS", "-DUSE_WIN32_FILEIO=1", "-D_CRT_SECURE_NO_WARNINGS" },
        });
        tiff.root_module.addCSourceFiles(.{
            .root = b.path("third_party/libtiff/libtiff"),
            .files = &.{"tif_open.c"},
            .flags = &.{ "-std=gnu11", "-DALLOW_TIFF_NON_EXT_ALLOC_FUNCTIONS", "-DUSE_WIN32_FILEIO=1", "-D_CRT_SECURE_NO_WARNINGS" },
        });
        tiff.root_module.addCSourceFiles(.{
            .root = b.path("third_party/libtiff/libtiff"),
            .files = &.{"tif_win32.c"},
            .flags = &.{ "-std=gnu11", "-DALLOW_TIFF_NON_EXT_ALLOC_FUNCTIONS", "-DUSE_WIN32_FILEIO=1", "-D_CRT_SECURE_NO_WARNINGS" },
        });
    } else {
        tiff.root_module.addCSourceFiles(.{
            .root = b.path("third_party/libtiff/libtiff"),
            .files = &tiff_sources,
            .flags = &.{ "-std=gnu11", "-DTIFF_DO_NOT_USE_NON_EXT_ALLOC_FUNCTIONS" },
        });
        tiff.root_module.addCSourceFiles(.{
            .root = b.path("third_party/libtiff/libtiff"),
            .files = &.{ "tif_open.c", "tif_unix.c" },
            .flags = &.{ "-std=gnu11", "-DALLOW_TIFF_NON_EXT_ALLOC_FUNCTIONS" },
        });
    }
    tiff.root_module.addIncludePath(b.path(b.fmt("native/config/{s}/tiff", .{key})));
    tiff.root_module.addIncludePath(b.path("third_party/libtiff/libtiff"));
    tiff.root_module.addIncludePath(zlib_root);
    tiff.root_module.addIncludePath(b.path(b.fmt("native/config/{s}/jpeg", .{key})));
    tiff.root_module.addIncludePath(jpeg_root);
    tiff.root_module.addIncludePath(b.path("third_party/libjpeg-turbo/src"));
    tiff.root_module.linkLibrary(zlib);
    tiff.root_module.linkLibrary(jpeg);

    const webp = b.addLibrary(.{
        .name = "minecode_webp",
        .linkage = .static,
        .root_module = b.createModule(.{ .target = target, .optimize = native_optimize, .link_libc = true }),
    });
    webp.root_module.addCSourceFiles(.{
        .root = webp_root,
        .files = &webp_sources,
        .flags = &.{ "-std=gnu11", "-DHAVE_CONFIG_H=1" },
    });
    webp.root_module.addIncludePath(b.path("native/config/libwebp"));
    webp.root_module.addIncludePath(webp_root);
    webp.root_module.addIncludePath(b.path("third_party/libwebp/src"));
    if (target.result.os.tag != .windows) {
        webp.root_module.linkSystemLibrary("m", .{});
        webp.root_module.linkSystemLibrary("pthread", .{});
    }

    const core = b.addLibrary(.{
        .name = "minecode_MagickCore",
        .linkage = .static,
        .root_module = b.createModule(.{ .target = target, .optimize = native_optimize, .link_libc = true }),
    });
    core.root_module.addCSourceFiles(.{
        .root = image_magick,
        .files = if (target.result.os.tag == .windows) &magick_core_sources_windows else &magick_core_sources,
        .flags = &core_flags,
    });
    core.root_module.addCSourceFiles(.{
        .root = image_magick,
        .files = &magick_coder_sources,
        .flags = &core_flags,
    });
    core.root_module.addIncludePath(common_config);
    core.root_module.addIncludePath(config_root);
    core.root_module.addIncludePath(image_magick);
    core.root_module.addIncludePath(zlib_root);
    core.root_module.addIncludePath(b.path("native/config/common"));
    core.root_module.addIncludePath(png_root);
    core.root_module.addIncludePath(b.path("native/config/common"));
    core.root_module.addIncludePath(b.path(b.fmt("native/config/{s}/jpeg", .{key})));
    core.root_module.addIncludePath(jpeg_root);
    core.root_module.addIncludePath(b.path("third_party/libjpeg-turbo/src"));
    core.root_module.addIncludePath(b.path(b.fmt("native/config/{s}/tiff", .{key})));
    core.root_module.addIncludePath(b.path("third_party/libtiff/libtiff"));
    core.root_module.addIncludePath(webp_root);
    core.root_module.addIncludePath(b.path("third_party/libwebp/src"));
    core.root_module.linkLibrary(zlib);
    core.root_module.linkLibrary(png);
    core.root_module.linkLibrary(jpeg);
    core.root_module.linkLibrary(tiff);
    core.root_module.linkLibrary(webp);
    if (target.result.os.tag == .windows) {
        core.root_module.linkSystemLibrary("ws2_32", .{});
        core.root_module.linkSystemLibrary("advapi32", .{});
        core.root_module.linkSystemLibrary("user32", .{});
        core.root_module.linkSystemLibrary("gdi32", .{});
    } else {
        core.root_module.linkSystemLibrary("m", .{});
        core.root_module.linkSystemLibrary("pthread", .{});
    }

    const wand = b.addLibrary(.{
        .name = "minecode_MagickWand",
        .linkage = .static,
        .root_module = b.createModule(.{ .target = target, .optimize = native_optimize, .link_libc = true }),
    });
    wand.root_module.addCSourceFiles(.{
        .root = image_magick,
        .files = &magick_wand_sources,
        .flags = &core_flags,
    });
    wand.root_module.addCSourceFile(.{
        .file = b.path("src/image/magickwand_shim.c"),
        .flags = &core_flags,
    });
    wand.root_module.addIncludePath(common_config);
    wand.root_module.addIncludePath(config_root);
    wand.root_module.addIncludePath(image_magick);
    wand.root_module.linkLibrary(core);

    const translate = b.addTranslateC(.{
        .root_source_file = b.path("src/image/magickwand.h"),
        .target = target,
        .optimize = optimize,
    });
    translate.addIncludePath(common_config);
    translate.addIncludePath(config_root);
    translate.addIncludePath(image_magick);
    translate.addIncludePath(zlib_root);
    translate.addIncludePath(png_root);
    translate.addIncludePath(b.path(b.fmt("native/config/{s}/jpeg", .{key})));
    translate.addIncludePath(jpeg_root);
    translate.addIncludePath(b.path("third_party/libjpeg-turbo/src"));
    translate.addIncludePath(b.path(b.fmt("native/config/{s}/tiff", .{key})));
    translate.addIncludePath(b.path("third_party/libtiff/libtiff"));
    translate.addIncludePath(webp_root);
    translate.addIncludePath(b.path("third_party/libwebp/src"));
    for (core_macros) |macro| translate.defineCMacro(macro.name, macro.value);

    const module = translate.createModule();
    module.addIncludePath(common_config);
    module.addIncludePath(config_root);
    module.addIncludePath(image_magick);
    module.linkLibrary(wand);
    return module;
}

const Macro = struct { name: []const u8, value: []const u8 };

const core_macros = [_]Macro{
    .{ .name = "MAGICKCORE_QUANTUM_DEPTH", .value = "8" },
    .{ .name = "MAGICKCORE_HDRI_ENABLE", .value = "0" },
    .{ .name = "MAGICKCORE_CHANNEL_MASK_DEPTH", .value = "32" },
    .{ .name = "MAGICKCORE_JPEG_DELEGATE", .value = "1" },
    .{ .name = "MAGICKCORE_PNG_DELEGATE", .value = "1" },
    .{ .name = "MAGICKCORE_TIFF_DELEGATE", .value = "1" },
    .{ .name = "MAGICKCORE_WEBP_DELEGATE", .value = "1" },
    .{ .name = "MAGICKCORE_WEBPMUX_DELEGATE", .value = "1" },
    .{ .name = "MAGICKCORE_ZLIB_DELEGATE", .value = "1" },
    .{ .name = "_LIB", .value = "1" },
};

const core_flags = [_][]const u8{
    "-std=gnu11",
    "-DMAGICKCORE_QUANTUM_DEPTH=8",
    "-DMAGICKCORE_HDRI_ENABLE=0",
    "-DMAGICKCORE_CHANNEL_MASK_DEPTH=32",
    "-DMAGICKCORE_JPEG_DELEGATE=1",
    "-DMAGICKCORE_PNG_DELEGATE=1",
    "-DMAGICKCORE_TIFF_DELEGATE=1",
    "-DMAGICKCORE_WEBP_DELEGATE=1",
    "-DMAGICKCORE_WEBPMUX_DELEGATE=1",
    "-DMAGICKCORE_ZLIB_DELEGATE=1",
    "-D_LIB=1",
};

const zlib_sources = [_][]const u8{
    "adler32.c", "compress.c", "crc32.c",   "deflate.c", "gzclose.c", "gzlib.c",
    "gzread.c",  "gzwrite.c",  "infback.c", "inffast.c", "inflate.c", "inftrees.c",
    "trees.c",   "uncompr.c",  "zutil.c",
};

const png_sources = [_][]const u8{
    "png.c",      "pngerror.c", "pngget.c",   "pngmem.c",   "pngpread.c",
    "pngread.c",  "pngrio.c",   "pngrtran.c", "pngrutil.c", "pngset.c",
    "pngtrans.c", "pngwio.c",   "pngwrite.c", "pngwtran.c", "pngwutil.c",
};

const jpeg_sources = [_][]const u8{
    "src/jcapimin.c",
    "src/wrapper/jcapistd-8.c",
    "src/wrapper/jcapistd-12.c",
    "src/wrapper/jcapistd-16.c",
    "src/wrapper/jccoefct-8.c",
    "src/wrapper/jccoefct-12.c",
    "src/wrapper/jccolor-8.c",
    "src/wrapper/jccolor-12.c",
    "src/wrapper/jccolor-16.c",
    "src/wrapper/jcdctmgr-8.c",
    "src/wrapper/jcdctmgr-12.c",
    "src/wrapper/jcdiffct-8.c",
    "src/wrapper/jcdiffct-12.c",
    "src/wrapper/jcdiffct-16.c",
    "src/jchuff.c",
    "src/jcicc.c",
    "src/jcinit.c",
    "src/jclhuff.c",
    "src/wrapper/jclossls-8.c",
    "src/wrapper/jclossls-12.c",
    "src/wrapper/jclossls-16.c",
    "src/wrapper/jcmainct-8.c",
    "src/wrapper/jcmainct-12.c",
    "src/wrapper/jcmainct-16.c",
    "src/jcmarker.c",
    "src/jcmaster.c",
    "src/jcomapi.c",
    "src/jcparam.c",
    "src/jcphuff.c",
    "src/wrapper/jcprepct-8.c",
    "src/wrapper/jcprepct-12.c",
    "src/wrapper/jcprepct-16.c",
    "src/wrapper/jcsample-8.c",
    "src/wrapper/jcsample-12.c",
    "src/wrapper/jcsample-16.c",
    "src/jctrans.c",
    "src/jdapimin.c",
    "src/wrapper/jdapistd-8.c",
    "src/wrapper/jdapistd-12.c",
    "src/wrapper/jdapistd-16.c",
    "src/jdatadst.c",
    "src/jdatasrc.c",
    "src/wrapper/jdcoefct-8.c",
    "src/wrapper/jdcoefct-12.c",
    "src/wrapper/jdcolor-8.c",
    "src/wrapper/jdcolor-12.c",
    "src/wrapper/jdcolor-16.c",
    "src/wrapper/jddctmgr-8.c",
    "src/wrapper/jddctmgr-12.c",
    "src/wrapper/jddiffct-8.c",
    "src/wrapper/jddiffct-12.c",
    "src/wrapper/jddiffct-16.c",
    "src/jdhuff.c",
    "src/jdicc.c",
    "src/jdinput.c",
    "src/jdlhuff.c",
    "src/wrapper/jdlossls-8.c",
    "src/wrapper/jdlossls-12.c",
    "src/wrapper/jdlossls-16.c",
    "src/wrapper/jdmainct-8.c",
    "src/wrapper/jdmainct-12.c",
    "src/wrapper/jdmainct-16.c",
    "src/jdmarker.c",
    "src/jdmaster.c",
    "src/wrapper/jdmerge-8.c",
    "src/wrapper/jdmerge-12.c",
    "src/jdphuff.c",
    "src/wrapper/jdpostct-8.c",
    "src/wrapper/jdpostct-12.c",
    "src/wrapper/jdpostct-16.c",
    "src/wrapper/jdsample-8.c",
    "src/wrapper/jdsample-12.c",
    "src/wrapper/jdsample-16.c",
    "src/jdtrans.c",
    "src/jerror.c",
    "src/jfdctflt.c",
    "src/wrapper/jfdctfst-8.c",
    "src/wrapper/jfdctfst-12.c",
    "src/wrapper/jfdctint-8.c",
    "src/wrapper/jfdctint-12.c",
    "src/wrapper/jidctflt-8.c",
    "src/wrapper/jidctflt-12.c",
    "src/wrapper/jidctfst-8.c",
    "src/wrapper/jidctfst-12.c",
    "src/wrapper/jidctint-8.c",
    "src/wrapper/jidctint-12.c",
    "src/wrapper/jidctred-8.c",
    "src/wrapper/jidctred-12.c",
    "src/jmemmgr.c",
    "src/jmemnobs.c",
    "src/jpeg_nbits.c",
    "src/wrapper/jquant1-8.c",
    "src/wrapper/jquant1-12.c",
    "src/wrapper/jquant2-8.c",
    "src/wrapper/jquant2-12.c",
    "src/wrapper/jutils-8.c",
    "src/wrapper/jutils-12.c",
    "src/wrapper/jutils-16.c",
    "src/jaricom.c",
    "src/jcarith.c",
    "src/jdarith.c",
};

const tiff_sources = [_][]const u8{
    "tif_aux.c",      "tif_close.c",    "tif_codec.c",    "tif_color.c",
    "tif_compress.c", "tif_dir.c",      "tif_dirinfo.c",  "tif_dirread.c",
    "tif_dirwrite.c", "tif_dumpmode.c", "tif_error.c",    "tif_extension.c",
    "tif_fax3.c",     "tif_fax3sm.c",   "tif_flush.c",    "tif_getimage.c",
    "tif_hash_set.c", "tif_jbig.c",     "tif_jpeg.c",     "tif_jpeg_12.c",
    "tif_lerc.c",     "tif_luv.c",      "tif_lzma.c",     "tif_lzw.c",
    "tif_next.c",     "tif_ojpeg.c",    "tif_packbits.c", "tif_pixarlog.c",
    "tif_predict.c",  "tif_print.c",    "tif_read.c",     "tif_strip.c",
    "tif_swab.c",     "tif_thunder.c",  "tif_tile.c",     "tif_version.c",
    "tif_warning.c",  "tif_webp.c",     "tif_write.c",    "tif_zip.c",
    "tif_zstd.c",
};

const tiff_sources_windows = [_][]const u8{
    "tif_aux.c",      "tif_close.c",    "tif_codec.c",    "tif_color.c",
    "tif_compress.c", "tif_dir.c",      "tif_dirinfo.c",  "tif_dirread.c",
    "tif_dirwrite.c", "tif_dumpmode.c", "tif_error.c",    "tif_extension.c",
    "tif_fax3.c",     "tif_fax3sm.c",   "tif_flush.c",    "tif_getimage.c",
    "tif_hash_set.c", "tif_jbig.c",     "tif_jpeg.c",     "tif_jpeg_12.c",
    "tif_lerc.c",     "tif_luv.c",      "tif_lzma.c",     "tif_lzw.c",
    "tif_next.c",     "tif_ojpeg.c",    "tif_packbits.c", "tif_pixarlog.c",
    "tif_predict.c",  "tif_print.c",    "tif_read.c",     "tif_strip.c",
    "tif_swab.c",     "tif_thunder.c",  "tif_tile.c",     "tif_version.c",
    "tif_warning.c",  "tif_webp.c",     "tif_write.c",    "tif_zip.c",
    "tif_zstd.c",
};

const magick_coder_sources = [_][]const u8{
    "coders/bmp.c",
    "coders/gif.c",
    "coders/icon.c",
    "coders/jpeg.c",
    "coders/png.c",
    "coders/psd.c",
    "coders/tiff.c",
    "coders/webp.c",
};

const magick_wand_sources = [_][]const u8{
    "MagickWand/animate.c",        "MagickWand/compare.c",
    "MagickWand/composite.c",      "MagickWand/conjure.c",
    "MagickWand/deprecate.c",      "MagickWand/display.c",
    "MagickWand/drawing-wand.c",   "MagickWand/identify.c",
    "MagickWand/import.c",         "MagickWand/magick-cli.c",
    "MagickWand/magick-image.c",   "MagickWand/magick-property.c",
    "MagickWand/magick-wand.c",    "MagickWand/mogrify.c",
    "MagickWand/montage.c",        "MagickWand/operation.c",
    "MagickWand/pixel-iterator.c", "MagickWand/pixel-wand.c",
    "MagickWand/script-token.c",   "MagickWand/stream.c",
    "MagickWand/wand-view.c",      "MagickWand/wand.c",
    "MagickWand/wandcli.c",
};

const magick_core_sources = [_][]const u8{
    "MagickCore/accelerate.c",
    "MagickCore/animate.c",
    "MagickCore/annotate.c",
    "MagickCore/artifact.c",
    "MagickCore/attribute.c",
    "MagickCore/blob.c",
    "MagickCore/cache-view.c",
    "MagickCore/cache.c",
    "MagickCore/channel.c",
    "MagickCore/cipher.c",
    "MagickCore/client.c",
    "MagickCore/coder.c",
    "MagickCore/color.c",
    "MagickCore/colormap.c",
    "MagickCore/colorspace.c",
    "MagickCore/compare.c",
    "MagickCore/composite.c",
    "MagickCore/compress.c",
    "MagickCore/configure.c",
    "MagickCore/constitute.c",
    "MagickCore/decorate.c",
    "MagickCore/delegate.c",
    "MagickCore/deprecate.c",
    "MagickCore/display.c",
    "MagickCore/distort.c",
    "MagickCore/distribute-cache.c",
    "MagickCore/draw.c",
    "MagickCore/effect.c",
    "MagickCore/enhance.c",
    "MagickCore/exception.c",
    "MagickCore/feature.c",
    "MagickCore/fourier.c",
    "MagickCore/fx.c",
    "MagickCore/gem.c",
    "MagickCore/geometry.c",
    "MagickCore/histogram.c",
    "MagickCore/identify.c",
    "MagickCore/image-view.c",
    "MagickCore/image.c",
    "MagickCore/layer.c",
    "MagickCore/linked-list.c",
    "MagickCore/list.c",
    "MagickCore/locale.c",
    "MagickCore/log.c",
    "MagickCore/magic.c",
    "MagickCore/magick.c",
    "MagickCore/matrix.c",
    "MagickCore/memory.c",
    "MagickCore/mime.c",
    "MagickCore/module.c",
    "MagickCore/monitor.c",
    "MagickCore/montage.c",
    "MagickCore/morphology.c",
    "MagickCore/opencl.c",
    "MagickCore/option.c",
    "MagickCore/paint.c",
    "MagickCore/pixel.c",
    "MagickCore/policy.c",
    "MagickCore/prepress.c",
    "MagickCore/profile.c",
    "MagickCore/property.c",
    "MagickCore/quantize.c",
    "MagickCore/quantum-export.c",
    "MagickCore/quantum-import.c",
    "MagickCore/quantum.c",
    "MagickCore/random.c",
    "MagickCore/registry.c",
    "MagickCore/resample.c",
    "MagickCore/resize.c",
    "MagickCore/resource.c",
    "MagickCore/segment.c",
    "MagickCore/semaphore.c",
    "MagickCore/shear.c",
    "MagickCore/signature.c",
    "MagickCore/splay-tree.c",
    "MagickCore/static.c",
    "MagickCore/statistic.c",
    "MagickCore/stream.c",
    "MagickCore/string.c",
    "MagickCore/thread.c",
    "MagickCore/threshold.c",
    "MagickCore/timer.c",
    "MagickCore/token.c",
    "MagickCore/transform.c",
    "MagickCore/type.c",
    "MagickCore/utility.c",
    "MagickCore/version.c",
    "MagickCore/vision.c",
    "MagickCore/visual-effects.c",
    "MagickCore/widget.c",
    "MagickCore/xml-tree.c",
    "MagickCore/xwindow.c",
};

const magick_core_sources_windows = magick_core_sources ++ [_][]const u8{
    "MagickCore/nt-base.c",
    "MagickCore/nt-feature.c",
};

const webp_sources = [_][]const u8{
    "src/dec/alpha_dec.c",
    "src/dec/buffer_dec.c",
    "src/dec/frame_dec.c",
    "src/dec/idec_dec.c",
    "src/dec/io_dec.c",
    "src/dec/quant_dec.c",
    "src/dec/tree_dec.c",
    "src/dec/vp8_dec.c",
    "src/dec/vp8l_dec.c",
    "src/dec/webp_dec.c",
    "src/dsp/alpha_processing.c",
    "src/dsp/cost.c",
    "src/dsp/cpu.c",
    "src/dsp/dec.c",
    "src/dsp/dec_clip_tables.c",
    "src/dsp/enc.c",
    "src/dsp/filters.c",
    "src/dsp/lossless.c",
    "src/dsp/lossless_enc.c",
    "src/dsp/rescaler.c",
    "src/dsp/ssim.c",
    "src/dsp/upsampling.c",
    "src/dsp/yuv.c",
    "src/utils/bit_reader_utils.c",
    "src/utils/bit_writer_utils.c",
    "src/utils/color_cache_utils.c",
    "src/utils/filters_utils.c",
    "src/utils/huffman_encode_utils.c",
    "src/utils/huffman_utils.c",
    "src/utils/palette.c",
    "src/utils/quant_levels_dec_utils.c",
    "src/utils/quant_levels_utils.c",
    "src/utils/random_utils.c",
    "src/utils/rescaler_utils.c",
    "src/utils/thread_utils.c",
    "src/utils/utils.c",
    "src/enc/alpha_enc.c",
    "src/enc/analysis_enc.c",
    "src/enc/backward_references_cost_enc.c",
    "src/enc/backward_references_enc.c",
    "src/enc/config_enc.c",
    "src/enc/cost_enc.c",
    "src/enc/filter_enc.c",
    "src/enc/frame_enc.c",
    "src/enc/histogram_enc.c",
    "src/enc/iterator_enc.c",
    "src/enc/near_lossless_enc.c",
    "src/enc/picture_csp_enc.c",
    "src/enc/picture_enc.c",
    "src/enc/picture_psnr_enc.c",
    "src/enc/picture_rescale_enc.c",
    "src/enc/picture_tools_enc.c",
    "src/enc/predictor_enc.c",
    "src/enc/quant_enc.c",
    "src/enc/syntax_enc.c",
    "src/enc/token_enc.c",
    "src/enc/tree_enc.c",
    "src/enc/vp8l_enc.c",
    "src/enc/webp_enc.c",
    "src/demux/anim_decode.c",
    "src/demux/demux.c",
    "src/mux/anim_encode.c",
    "src/mux/muxedit.c",
    "src/mux/muxinternal.c",
    "src/mux/muxread.c",
    "sharpyuv/sharpyuv.c",
    "sharpyuv/sharpyuv_cpu.c",
    "sharpyuv/sharpyuv_csp.c",
    "sharpyuv/sharpyuv_dsp.c",
    "sharpyuv/sharpyuv_gamma.c",
};
