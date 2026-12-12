// Shared port of extensions/markdown-language-features/src/slugify.ts.
const shared = @import("language_support").slugify;

pub const SlugBuilder = shared.SlugBuilder;
pub const slugify = shared.slugify;
pub const lowercase = shared.lowercase;
pub const normalizeFragment = shared.normalizeFragment;
pub const eqlIgnoreCase = shared.eqlIgnoreCase;
