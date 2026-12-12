pub const stdUri = @import("stdUri.zig");
pub const glob = @import("glob.zig");
pub const numbers = @import("numbers.zig");
pub const slugify = @import("slugify.zig");

test {
    _ = glob;
    _ = slugify;
}
