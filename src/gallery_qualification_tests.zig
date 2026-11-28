// Network-dependent test root; ordinary tests remain deterministic.
comptime {
    _ = @import("vs/platform/extensionManagement/test/node/galleryQualification.test.zig");
}
