// Shared port of src/vs/base/common/glob.ts.
const shared = @import("language_support").glob;

pub const Options = shared.Options;
pub const RelativePattern = shared.RelativePattern;
pub const Source = shared.Source;
pub const Pattern = shared.Pattern;
pub const Expression = shared.Expression;
pub const ExcludeEntry = shared.ExcludeEntry;
pub const isExcludeException = shared.isExcludeException;
pub const escapeExcludeException = shared.escapeExcludeException;
pub const getExcludeExceptions = shared.getExcludeExceptions;
pub const ParsedExcludeExpression = shared.ParsedExcludeExpression;
pub const parseExcludeExpression = shared.parseExcludeExpression;
pub const IsHidden = shared.IsHidden;
pub const HasSibling = shared.HasSibling;
pub const ExcludeTreeEntry = shared.ExcludeTreeEntry;
pub const ExcludeTreeResult = shared.ExcludeTreeResult;
pub const evaluateExcludeTreeEntry = shared.evaluateExcludeTreeEntry;
pub const GlobList = shared.GlobList;
pub const patternsEquals = shared.patternsEquals;
