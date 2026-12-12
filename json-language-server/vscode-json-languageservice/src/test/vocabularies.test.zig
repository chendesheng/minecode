// Port of `vscode-json-languageservice/src/test/vocabularies.test.ts`.

const std = @import("std");
const types = @import("../jsonLanguageTypes.zig");
const vocab = @import("../services/vocabularies.zig");

test "json-languageservice vocabularies: isKeywordEnabled" {
    const allocator = std.testing.allocator;
    // No constraints -> all enabled
    try std.testing.expect(vocab.isKeywordEnabled("type", null));
    try std.testing.expect(vocab.isKeywordEnabled("properties", null));

    var active: types.Vocabularies = .empty;
    defer active.deinit(allocator);
    try active.put(allocator, "https://json-schema.org/draft/2020-12/vocab/core", true);
    try active.put(allocator, "https://json-schema.org/draft/2020-12/vocab/validation", true);

    try std.testing.expect(vocab.isKeywordEnabled("$id", &active));
    try std.testing.expect(vocab.isKeywordEnabled("type", &active));
    try std.testing.expect(vocab.isKeywordEnabled("minLength", &active));
    try std.testing.expect(!vocab.isKeywordEnabled("properties", &active));
    try std.testing.expect(!vocab.isKeywordEnabled("unevaluatedProperties", &active));
}

test "json-languageservice vocabularies: isFormatAssertionEnabled" {
    const allocator = std.testing.allocator;
    // Pre-2019-09 or unspecified -> asserts
    try std.testing.expect(vocab.isFormatAssertionEnabled(null, null));
    try std.testing.expect(vocab.isFormatAssertionEnabled(null, .v7));
    // Explicit 2019-09 / 2020-12 without vocab -> annotation-only
    try std.testing.expect(!vocab.isFormatAssertionEnabled(null, .v2019_09));
    try std.testing.expect(!vocab.isFormatAssertionEnabled(null, .v2020_12));

    var v_annot: types.Vocabularies = .empty;
    defer v_annot.deinit(allocator);
    try v_annot.put(allocator, "https://json-schema.org/draft/2020-12/vocab/format-annotation", true);
    try std.testing.expect(!vocab.isFormatAssertionEnabled(&v_annot, .v2020_12));

    var v_assert: types.Vocabularies = .empty;
    defer v_assert.deinit(allocator);
    try v_assert.put(allocator, "https://json-schema.org/draft/2020-12/vocab/format-assertion", true);
    try std.testing.expect(vocab.isFormatAssertionEnabled(&v_assert, .v2020_12));

    var v_19_opt: types.Vocabularies = .empty;
    defer v_19_opt.deinit(allocator);
    try v_19_opt.put(allocator, "https://json-schema.org/draft/2019-09/vocab/format", false);
    try std.testing.expect(!vocab.isFormatAssertionEnabled(&v_19_opt, .v2019_09));

    var v_19_req: types.Vocabularies = .empty;
    defer v_19_req.deinit(allocator);
    try v_19_req.put(allocator, "https://json-schema.org/draft/2019-09/vocab/format", true);
    try std.testing.expect(vocab.isFormatAssertionEnabled(&v_19_req, .v2019_09));
}
