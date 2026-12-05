// Port of `src/vs/editor/contrib/find/browser/replacePattern.ts`.
// Workspace search also consumes the replacement parser.
const search = @import("../../../../base/common/search.zig");

pub const Kind = search.Kind;
pub const Piece = search.Piece;
pub const ReplacePattern = search.ReplacePattern;
pub const parseReplaceString = search.parseReplaceString;
