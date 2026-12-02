// Tests for the workbench-owned language catalog (bundled and contributed
// language registrations, language-configuration loading and declarative
// grammar registration). The editor contract implementation lives in
// `languageCatalog.zig`; editor tests exercise it through a small fake.
const std = @import("std");
const testing = std.testing;

const catalog_mod = @import("languageCatalog.zig");
const WorkbenchLanguageCatalog = catalog_mod.WorkbenchLanguageCatalog;
const extensions_registry = @import("../../extensions/common/extensionsRegistry.zig");
const LanguageIdCodec = @import("../../../../editor/common/languages.zig").LanguageIdCodec;
const LanguageService = @import("../../../../editor/common/services/languageService.zig").LanguageService;
const Editor = @import("../../../../editor/browser/widget/codeEditor/codeEditorWidgetTerminal.zig").Editor;
const TokenizationRegistry = @import("../../../../editor/common/tokenizationRegistry.zig").TokenizationRegistry;

const Harness = struct {
    codec: LanguageIdCodec,
    service: LanguageService,

    fn init(self: *Harness, allocator: std.mem.Allocator) !void {
        self.codec = try LanguageIdCodec.init(allocator);
        errdefer self.codec.deinit();
        self.service = LanguageService.init(allocator, &self.codec);
    }

    fn deinit(self: *Harness) void {
        self.service.deinit();
        self.codec.deinit();
    }
};

test "languageCatalog: bundled languages and synthesized fallback configurations" {
    const allocator = testing.allocator;
    var catalog = try WorkbenchLanguageCatalog.create(allocator, testing.io);
    defer catalog.deinit();
    var harness: Harness = undefined;
    try harness.init(allocator);
    defer harness.deinit();

    const interface = catalog.interface();
    try interface.register_languages(interface.context, &harness.service);

    try testing.expectEqualStrings("zig", harness.service.guessLanguageIdByFilepathOrFirstLine("src/main.zig", null).?);
    try testing.expectEqualStrings("typescript", harness.service.guessLanguageIdByFilepathOrFirstLine("app.ts", null).?);
    try testing.expectEqualStrings("markdown", harness.service.guessLanguageIdByFilepathOrFirstLine("README.md", null).?);
    const selection = try harness.service.createByFilepathOrFirstLine("src/component.tsx", null);
    defer selection.deinit();
    try testing.expectEqualStrings("typescriptreact", selection.interface().languageId());

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    // Zig has no upstream configuration file: the catalog synthesizes the
    // terminal fallback (comments, standard brackets, folding flag).
    const zig = (try interface.configure_language(interface.context, arena.allocator(), "zig")).?;
    try testing.expect(zig.comments != null);
    try testing.expectEqualStrings("//", zig.comments.?.lineComment.?.comment);
    try testing.expect(zig.brackets != null and zig.brackets.?.len == 3);
    try testing.expect(zig.folding != null);
    // Bundled upstream configurations parse from the embedded assets.
    const markdown = (try interface.configure_language(interface.context, arena.allocator(), "markdown")).?;
    try testing.expect(markdown.comments != null);
    try testing.expectEqualStrings("<!--", markdown.comments.?.blockComment.?[0]);
    try testing.expect((try interface.configure_language(interface.context, arena.allocator(), "no-such-language")) == null);
}

test "languageCatalog: contributed markdown-basics configuration reaches the editor" {
    const allocator = testing.allocator;
    var registry = extensions_registry.scan(allocator, testing.io, &.{"vscode/extensions/markdown-basics"}) catch return error.SkipZigTest;
    defer registry.deinit();
    if (registry.language("markdown") == null) return error.SkipZigTest;

    var catalog = try WorkbenchLanguageCatalog.create(allocator, testing.io);
    defer catalog.deinit();
    try catalog.setDeclarative(&registry);

    const editor = try Editor.createWithLanguageCatalog(allocator, testing.io, "README.md", 40, 8, catalog.interface());
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    try testing.expectEqualStrings("markdown", editor.languageId());
    const config = editor.language_service.getLanguageConfiguration("markdown") orelse return error.TestUnexpectedResult;
    try testing.expect(config.comments != null);
    try testing.expect(config.comments.?.blockComment != null);
    try testing.expectEqualStrings("<!--", config.comments.?.blockComment.?[0]);
    try testing.expectEqualStrings("-->", config.comments.?.blockComment.?[1]);
    try testing.expect(config.folding != null);
    try testing.expect(config.folding.?.offSide orelse false);
    try testing.expect(config.brackets != null and config.brackets.?.len >= 3);
}

test "languageCatalog: a late contribution configures file detection and manual language changes" {
    const allocator = testing.allocator;
    std.Io.Dir.cwd().access(testing.io, "vscode/extensions/lua/package.json", .{}) catch return error.SkipZigTest;
    var registry = try extensions_registry.scan(allocator, testing.io, &.{"vscode/extensions/lua"});
    defer registry.deinit();

    var catalog = try WorkbenchLanguageCatalog.create(allocator, testing.io);
    defer catalog.deinit();
    try catalog.setDeclarative(&registry);

    const editor = try Editor.createFromText(allocator, testing.io, "-- hello", "script.lua", 32, 6);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    try testing.expectEqualStrings("plaintext", editor.languageId());
    try testing.expect(registry.grammarForLanguage("lua") != null);
    try editor.applyLanguageCatalog(catalog.interface());
    try testing.expectEqualStrings("lua", editor.languageId());
    try editor.setLanguage("plaintext");
    try editor.setLanguage("lua");
    const config = editor.language_service.getLanguageConfiguration("lua") orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("--", config.comments.?.lineComment.?.comment);
}

// A contributed grammar whose includes are local, so the tokenizer can be
// compiled without an installed catalog of external scopes. This exercises
// the catalog's declarative grammar registration path end to end.
test "languageCatalog: contributed grammar registers a tokenizer" {
    const allocator = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "fixture/syntaxes");
    try tmp.dir.writeFile(io, .{ .sub_path = "fixture/package.json", .data =
        \\{
        \\  "name": "catalog-fixture",
        \\  "version": "1.0.0",
        \\  "publisher": "example",
        \\  "engines": { "vscode": "*" },
        \\  "contributes": {
        \\    "languages": [ { "id": "catalog-fixture-lang", "extensions": [".fixture"] } ],
        \\    "grammars": [ {
        \\      "language": "catalog-fixture-lang",
        \\      "scopeName": "source.catalog-fixture-lang",
        \\      "path": "./syntaxes/fixture.tmLanguage.json"
        \\    } ]
        \\  }
        \\}
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "fixture/syntaxes/fixture.tmLanguage.json", .data =
        \\{"scopeName":"source.catalog-fixture-lang","patterns":[{"match":"probe","name":"comment.line.fixture"}]}
    });
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(io, &buffer);
    var registry = try extensions_registry.scan(allocator, io, &.{buffer[0..length]});
    defer registry.deinit();

    var catalog = try WorkbenchLanguageCatalog.create(allocator, io);
    defer catalog.deinit();
    try catalog.setDeclarative(&registry);

    const editor = try Editor.createWithLanguageCatalog(allocator, io, "file.fixture", 40, 8, catalog.interface());
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    try testing.expectEqualStrings("catalog-fixture-lang", editor.languageId());
    try testing.expect(TokenizationRegistry.instance.get("catalog-fixture-lang") != null);
    editor.model.forceTokenization(1);
    var tokens = try editor.model.tokenization().getLineTokens(1);
    defer tokens.deinit();
}

test "languageCatalog: manifest first-line and MIME associations survive configuration reload" {
    const allocator = testing.allocator;
    std.Io.Dir.cwd().access(testing.io, "vscode/extensions/python/package.json", .{}) catch return error.SkipZigTest;
    var registry = try extensions_registry.scan(allocator, testing.io, &.{ "vscode/extensions/python", "vscode/extensions/javascript" });
    defer registry.deinit();

    var catalog = try WorkbenchLanguageCatalog.create(allocator, testing.io);
    defer catalog.deinit();
    try catalog.setDeclarative(&registry);

    const editor = try Editor.createFromText(allocator, testing.io, "#!/usr/bin/env python3.12\npass", "executable", 40, 6);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    try editor.applyLanguageCatalog(catalog.interface());
    try testing.expectEqualStrings("python", editor.languageId());
    try editor.applyFileAssociations(&.{});
    try testing.expectEqualStrings("python", editor.languageId());
    try testing.expectEqualStrings("javascript", editor.language_service.getLanguageIdByMimeType("text/javascript").?);
    try testing.expectEqualStrings("javascript", editor.language_service.guessLanguageIdByFilepathOrFirstLine("extension.js", "#!/usr/bin/python").?);
}
