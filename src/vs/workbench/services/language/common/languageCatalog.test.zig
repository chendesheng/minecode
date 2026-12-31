// Tests for the workbench-owned language catalog (bundled and contributed
// language registrations, language-configuration loading and declarative
// grammar registration). The editor contract implementation lives in
// `languageCatalog.zig`; editor tests exercise it through a small fake.
const editor_all = @import("../../../../editor/editor.all.zig");
const std = @import("std");
const testing = std.testing;

const catalog_mod = @import("languageCatalog.zig");
const WorkbenchLanguageCatalog = catalog_mod.WorkbenchLanguageCatalog;
const extensions_registry = @import("../../extensions/common/extensionsRegistry.zig");
const LanguageIdCodec = @import("../../../../editor/common/languages.zig").LanguageIdCodec;
const LanguageService = @import("../../../../editor/common/services/languageService.zig").LanguageService;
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

    const editor = try editor_all.createWithLanguageCatalog(allocator, testing.io, "README.md", 40, 8, catalog.interface());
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

test "languageCatalog: retained documents detach before their catalog is disposed" {
    const allocator = testing.allocator;
    const catalog = try WorkbenchLanguageCatalog.create(allocator, testing.io);
    const document = @import("../../../../editor/common/services/editorDocument.zig").EditorDocument.init(allocator, testing.io, "retained.txt", "retained document", catalog.interface(), null, null, null) catch |err| {
        catalog.deinit();
        return err;
    };
    defer document.release();
    catalog.deinit();
    try testing.expect(document.catalog == null);
    try testing.expect(document.catalog_listener == null);
    try testing.expect(document.catalog_dispose_listener == null);
}

test "languageCatalog: a late contribution configures file detection and manual language changes" {
    const allocator = testing.allocator;
    std.Io.Dir.cwd().access(testing.io, "vscode/extensions/lua/package.json", .{}) catch return error.SkipZigTest;
    var registry = try extensions_registry.scan(allocator, testing.io, &.{"vscode/extensions/lua"});
    defer registry.deinit();

    var catalog = try WorkbenchLanguageCatalog.create(allocator, testing.io);
    defer catalog.deinit();
    try catalog.setDeclarative(&registry);

    const editor = try editor_all.createFromText(allocator, testing.io, "-- hello", "script.lua", 32, 6);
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

    const editor = try editor_all.createWithLanguageCatalog(allocator, io, "file.fixture", 40, 8, catalog.interface());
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

    const editor = try editor_all.createFromText(allocator, testing.io, "#!/usr/bin/env python3.12\npass", "executable", 40, 6);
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

test "git-show highlights the medium format header and only the first message line as subject" {
    const textmate = @import("../../textMate/browser/textMateTokenizationFeature.zig");
    var worker = try textmate.WorkerRegistry.init(testing.allocator);
    defer worker.deinit();
    const grammar = (try worker.loadGrammarForLanguage(testing.io, "git-show", 1)).?;
    const lines = [_]struct { line: []const u8, word: []const u8, scope: []const u8 }{
        .{ .line = "commit deadbeef (HEAD -> main)", .word = "deadbeef", .scope = "constant.numeric.hash.git-show" },
        .{ .line = "Merge: 0123456 abcdef0", .word = "abcdef0", .scope = "constant.numeric.hash.git-show" },
        .{ .line = "Author: A Developer <dev@example.org>", .word = "<dev", .scope = "string.unquoted.email.git-show" },
        .{ .line = "Date:   Mon Jun 1 12:00:00 2026 +0000", .word = "Mon", .scope = "string.unquoted.date.git-show" },
        .{ .line = "", .word = "", .scope = "" },
        .{ .line = "    feat: show the commit message", .word = "feat:", .scope = "markup.heading.subject.git-show" },
        .{ .line = "    ", .word = " ", .scope = "meta.scope.message.git-commit" },
        .{ .line = "    diff --git a/f b/f", .word = "diff", .scope = "meta.scope.message.git-commit" },
        .{ .line = "", .word = "", .scope = "" },
        .{ .line = "    Reviewed-by: 東", .word = "Reviewed-by:", .scope = "keyword.other.trailer.git-show" },
    };
    var state: ?*@import("vscode_textmate").main.StateStack = null;
    for (lines) |case| {
        const result = try grammar.tokenizeLine(testing.io, case.line, state, 0);
        state = result.rule_stack;
        if (case.line.len == 0) continue;
        const offset = std.mem.indexOf(u8, case.line, case.word).?;
        try testing.expectEqualStrings(case.scope, lastScopeAt(result.tokens, offset).?);
    }
}

test "workspace extensions: detect .e2e and tokenize the repository grammar" {
    const allocator = testing.allocator;
    const io = testing.io;
    const textmate = @import("../../textMate/browser/textMateTokenizationFeature.zig");
    var registry = try extensions_registry.scanWorkspaceDescriptions(allocator, io, &.{}, &.{}, &.{"."});
    defer registry.deinit();
    textmate.setGrammarCatalog(registry.grammars);
    defer textmate.setGrammarCatalog(&.{});

    var catalog = try WorkbenchLanguageCatalog.create(allocator, io);
    defer catalog.deinit();
    try catalog.setDeclarative(&registry);
    var harness: Harness = undefined;
    try harness.init(allocator);
    defer harness.deinit();
    const interface = catalog.interface();
    try interface.register_languages(interface.context, &harness.service);
    const id = harness.service.guessLanguageIdByFilepathOrFirstLine("scripts/e2e/cases/editor.e2e", null).?;
    try testing.expectEqualStrings("minecode-e2e", id);

    var worker = try textmate.WorkerRegistry.init(allocator);
    defer worker.deinit();
    const grammar = (try worker.loadGrammarForLanguage(io, id, 1)).?;
    const lines = [_]struct { line: []const u8, word: []const u8, scope: []const u8 }{
        .{ .line = "file(\"with spaces.txt\").write(```BODY", .word = "BODY", .scope = "entity.name.tag.fence.minecode-e2e" },
        .{ .line = "# literal content", .word = "#", .scope = "string.unquoted.raw.minecode-e2e" },
        .{ .line = " BODY", .word = "BODY", .scope = "string.unquoted.raw.minecode-e2e" },
        .{ .line = "```)", .word = "```", .scope = "punctuation.definition.string.end.minecode-e2e" },
        .{ .line = "# comment", .word = "#", .scope = "comment.line.number-sign.minecode-e2e" },
        .{ .line = "app.type(\"Ctrl+S\", key(\"Ctrl+S\"))", .word = "\"Ctrl+S", .scope = "string.quoted.double.minecode-e2e" },
        .{ .line = "app.type(\"Ctrl+S\", key(\"Ctrl+S\"))", .word = "key", .scope = "support.function.builtin.minecode-e2e" },
        .{ .line = "    expect screen(.picker:last) not contains \"item\"", .word = ".picker:last", .scope = "variable.parameter.selector.minecode-e2e" },
        .{ .line = "expect file(\"logs/output\").text contains \"text\"", .word = "contains", .scope = "keyword.operator.logical.minecode-e2e" },
        .{ .line = "app.setSettings({\"editor.wordWrap\": true})", .word = "true", .scope = "constant.language.minecode-e2e" },
        .{ .line = "app.launch(cols=100)", .word = "cols", .scope = "variable.parameter.keyword.minecode-e2e" },
        .{ .line = "expect(timeout=45s) app.extensionHost.ready", .word = "45s", .scope = "constant.numeric.duration.minecode-e2e" },
        .{ .line = "screen(top=4, right=68).scroll(\"## Section 01\", \"down\", 25)", .word = "68", .scope = "constant.numeric.minecode-e2e" },
        .{ .line = "screen(top=4, right=68).scroll(\"## Section 01\", \"down\", 25)", .word = "scroll", .scope = "entity.name.function.method.minecode-e2e" },
        // `sh` fenced raw strings embed the shell grammar until the closing fence.
        .{ .line = "sh(```sh", .word = "sh(", .scope = "support.function.builtin.minecode-e2e" },
        .{ .line = "    echo hi", .word = "echo", .scope = "support.function.builtin.shell" },
        .{ .line = "    ```)", .word = "```", .scope = "punctuation.definition.string.end.minecode-e2e" },
        // Fenced raw string tags embed the matching language and close at the fence.
        .{ .line = "file(\"request.json\").write(```json", .word = "json\"", .scope = "string.quoted.double.minecode-e2e" },
        .{ .line = "{\"enabled\": true}", .word = "true", .scope = "constant.language.json" },
        .{ .line = "```)", .word = "```", .scope = "punctuation.definition.string.end.minecode-e2e" },
        .{ .line = "file(\"README.md\").write(```MD", .word = "MD", .scope = "entity.name.tag.fence.minecode-e2e" },
        .{ .line = "# Heading", .word = "Heading", .scope = "entity.name.section.markdown" },
        .{ .line = "```)", .word = "```", .scope = "punctuation.definition.string.end.minecode-e2e" },
        .{ .line = "file(\"src/folding.zig\").write(```ZIG", .word = "ZIG", .scope = "entity.name.tag.fence.minecode-e2e" },
        .{ .line = "pub const marker = 1;", .word = "pub", .scope = "keyword.storage.zig" },
        .{ .line = "```)", .word = "```", .scope = "punctuation.definition.string.end.minecode-e2e" },
        .{ .line = "file(\"app.ts\").write(```TS", .word = "TS", .scope = "entity.name.tag.fence.minecode-e2e" },
        .{ .line = "export const answer = 42;", .word = "export", .scope = "keyword.control.export.ts" },
        .{ .line = "```)", .word = "```", .scope = "punctuation.definition.string.end.minecode-e2e" },
        .{ .line = "file(\"example.py\").write(```PY", .word = "PY", .scope = "entity.name.tag.fence.minecode-e2e" },
        .{ .line = "def hello():", .word = "def", .scope = "storage.type.function.python" },
        .{ .line = "```)", .word = "```", .scope = "punctuation.definition.string.end.minecode-e2e" },
        .{ .line = "file(\"CircularBuffer.cs\").write(```CS", .word = "CS", .scope = "entity.name.tag.fence.minecode-e2e" },
        .{ .line = "class CircularBuffer {}", .word = "class", .scope = "storage.type.class.cs" },
        .{ .line = "```)", .word = "```", .scope = "punctuation.definition.string.end.minecode-e2e" },
        .{ .line = "app.launch(\"app.ts\")", .word = "app", .scope = "variable.language.builtin.minecode-e2e" },
    };
    var state: ?*@import("vscode_textmate").main.StateStack = null;
    for (lines) |case| {
        const result = try grammar.tokenizeLine(io, case.line, state, 0);
        state = result.rule_stack;
        const offset = std.mem.indexOf(u8, case.line, case.word).?;
        for (result.tokens) |token| {
            if (token.start_index <= offset and offset < token.end_index) {
                try testing.expectEqualStrings(case.scope, token.scopes[token.scopes.len - 1]);
                break;
            }
        } else return error.ExpectedToken;
    }
}

test "workspace extensions: embedded file heredocs load language grammars and close at the tag" {
    const allocator = testing.allocator;
    const io = testing.io;
    const textmate = @import("../../textMate/browser/textMateTokenizationFeature.zig");
    var registry = try extensions_registry.scanWorkspaceDescriptions(allocator, io, &.{}, &.{}, &.{"."});
    defer registry.deinit();
    textmate.setGrammarCatalog(registry.grammars);
    defer textmate.setGrammarCatalog(&.{});

    var catalog = try WorkbenchLanguageCatalog.create(allocator, io);
    defer catalog.deinit();
    try catalog.setDeclarative(&registry);
    var harness: Harness = undefined;
    try harness.init(allocator);
    defer harness.deinit();
    const interface = catalog.interface();
    try interface.register_languages(interface.context, &harness.service);
    const id = harness.service.guessLanguageIdByFilepathOrFirstLine("scripts/e2e/cases/editor.e2e", null).?;

    var worker = try textmate.WorkerRegistry.init(allocator);
    defer worker.deinit();
    const grammar = (try worker.loadGrammarForLanguage(io, id, 1)).?;
    const cases = [_]struct { tag: []const u8, content_scope: []const u8, sample: []const u8 }{
        .{ .tag = "ZIG", .content_scope = "meta.embedded.block.zig", .sample = "pub fn main() void {}" },
        .{ .tag = "JSON", .content_scope = "meta.embedded.block.json", .sample = "{\"enabled\": true}" },
        .{ .tag = "json", .content_scope = "meta.embedded.block.json", .sample = "{\"enabled\": true}" },
        .{ .tag = "JSONC", .content_scope = "meta.embedded.block.jsonc", .sample = "{\"enabled\": true}" },
        .{ .tag = "JS", .content_scope = "meta.embedded.block.javascript", .sample = "const value = 1;" },
        .{ .tag = "JSX", .content_scope = "meta.embedded.block.jsx", .sample = "const value = <div />;" },
        .{ .tag = "TS", .content_scope = "meta.embedded.block.typescript", .sample = "export const answer = 42;" },
        .{ .tag = "TSX", .content_scope = "meta.embedded.block.tsx", .sample = "export const App = () => <div />;" },
        .{ .tag = "PY", .content_scope = "meta.embedded.block.python", .sample = "def hello(): pass" },
        .{ .tag = "RUBY", .content_scope = "meta.embedded.block.ruby", .sample = "def hello; end" },
        .{ .tag = "RUST", .content_scope = "meta.embedded.block.rust", .sample = "fn main() {}" },
        .{ .tag = "GO", .content_scope = "meta.embedded.block.go", .sample = "package main" },
        .{ .tag = "C", .content_scope = "meta.embedded.block.c", .sample = "int main(void) { return 0; }" },
        .{ .tag = "CPP", .content_scope = "meta.embedded.block.cpp", .sample = "int main() { return 0; }" },
        .{ .tag = "cs", .content_scope = "meta.embedded.block.csharp", .sample = "class CircularBuffer {}" },
        .{ .tag = "JAVA", .content_scope = "meta.embedded.block.java", .sample = "class Main {}" },
        .{ .tag = "SWIFT", .content_scope = "meta.embedded.block.swift", .sample = "let value = 1" },
        .{ .tag = "HTML", .content_scope = "meta.embedded.block.html", .sample = "<div>text</div>" },
        .{ .tag = "CSS", .content_scope = "meta.embedded.block.css", .sample = "body { color: red; }" },
        .{ .tag = "SCSS", .content_scope = "meta.embedded.block.scss", .sample = "$color: red;" },
        .{ .tag = "MD", .content_scope = "meta.embedded.block.markdown", .sample = "# Heading" },
        .{ .tag = "YAML", .content_scope = "meta.embedded.block.yaml", .sample = "key: value" },
        .{ .tag = "TOML", .content_scope = "meta.embedded.block.toml", .sample = "key = \"value\"" },
        .{ .tag = "SH", .content_scope = "meta.embedded.block.shell", .sample = "echo hi" },
    };
    for (cases) |case| {
        const open = try std.fmt.allocPrint(allocator, "file(\"fixture\").write(```{s}", .{case.tag});
        defer allocator.free(open);
        var state: ?*@import("vscode_textmate").main.StateStack = null;
        var result = try grammar.tokenizeLine(io, open, state, 0);
        state = result.rule_stack;
        result = try grammar.tokenizeLine(io, case.sample, state, 0);
        state = result.rule_stack;
        var has_content_scope = false;
        var has_embedded_scope = false;
        for (result.tokens) |token| {
            if (token.scopes.len > 2) has_embedded_scope = true;
            for (token.scopes) |scope| {
                if (std.mem.eql(u8, scope, case.content_scope)) has_content_scope = true;
            }
        }
        try testing.expect(has_content_scope);
        try testing.expect(has_embedded_scope);
        result = try grammar.tokenizeLine(io, "```)", state, 0);
        state = result.rule_stack;
        try testing.expectEqualStrings("punctuation.definition.string.end.minecode-e2e", lastScopeAt(result.tokens, 0) orelse return error.ExpectedToken);
        result = try grammar.tokenizeLine(io, "app.launch(\"fixture\")", state, 0);
        try testing.expectEqualStrings("variable.language.builtin.minecode-e2e", lastScopeAt(result.tokens, 0) orelse return error.ExpectedToken);
    }
}

test "workspace extensions: heredoc showcase embeds every builtin language" {
    const allocator = testing.allocator;
    const io = testing.io;
    std.Io.Dir.cwd().access(io, "vscode/extensions", .{}) catch return error.SkipZigTest;
    const textmate = @import("../../textMate/browser/textMateTokenizationFeature.zig");
    var builtin = try extensions_registry.scan(allocator, io, &.{"vscode/extensions"});
    defer builtin.deinit();
    var workspace = try extensions_registry.scanWorkspaceDescriptions(allocator, io, &.{}, &.{}, &.{"."});
    defer workspace.deinit();

    const grammar_path = ".minecode/extensions/minecode-e2e/syntaxes/minecode-e2e.tmLanguage.json";
    const grammar_text = try std.Io.Dir.cwd().readFileAlloc(io, grammar_path, allocator, .unlimited);
    defer allocator.free(grammar_text);
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, grammar_text, .{});
    defer parsed.deinit();
    const patterns = parsed.value.object.get("patterns").?.array.items;
    var embedded_scopes: std.StringHashMapUnmanaged(void) = .empty;
    defer embedded_scopes.deinit(allocator);
    var embedded_rules: usize = 0;
    for (patterns) |pattern| {
        if (pattern != .object) continue;
        const object = pattern.object;
        const begin = object.get("begin") orelse continue;
        const content = object.get("contentName") orelse continue;
        if (begin != .string or content != .string) continue;
        if (!std.mem.startsWith(u8, begin.string, "(```+)") or !std.mem.startsWith(u8, content.string, "meta.embedded.block.")) continue;
        embedded_rules += 1;
        const includes = object.get("patterns").?.array.items;
        for (includes) |include| {
            const scope = include.object.get("include").?.string;
            try embedded_scopes.put(allocator, scope, {});
        }
    }
    // Every built-in language contributes at least one grammar scope to the
    // heredoc embeds; each vendored fallback language has one too.
    var expected: std.StringHashMapUnmanaged([]const []const u8) = .empty;
    defer expected.deinit(allocator);
    for (builtin.grammars) |grammar| {
        if (grammar.language.len == 0) continue;
        const entry = try expected.getOrPut(allocator, grammar.language);
        if (!entry.found_existing) {
            const list = try allocator.alloc([]const u8, 1);
            list[0] = grammar.scope;
            entry.value_ptr.* = list;
        } else {
            const next = try allocator.alloc([]const u8, entry.value_ptr.len + 1);
            @memcpy(next[0..entry.value_ptr.len], entry.value_ptr.*);
            next[entry.value_ptr.len] = grammar.scope;
            allocator.free(entry.value_ptr.*);
            entry.value_ptr.* = next;
        }
    }
    defer {
        var lists = expected.valueIterator();
        while (lists.next()) |list| allocator.free(list.*);
    }
    var expected_it = expected.valueIterator();
    while (expected_it.next()) |scopes| {
        var found = false;
        for (scopes.*) |scope| if (embedded_scopes.contains(scope)) {
            found = true;
            break;
        };
        try testing.expect(found);
    }
    try testing.expect(embedded_scopes.contains("source.zig"));
    try testing.expect(embedded_scopes.contains("source.toml"));

    var grammars: std.ArrayList(extensions_registry.Grammar) = .empty;
    defer grammars.deinit(allocator);
    try grammars.appendSlice(allocator, builtin.grammars);
    try grammars.appendSlice(allocator, workspace.grammars);
    textmate.setGrammarCatalog(grammars.items);
    defer textmate.setGrammarCatalog(&.{});

    var worker = try textmate.WorkerRegistry.init(allocator);
    defer worker.deinit();
    const grammar = (try worker.loadGrammarForLanguage(io, "minecode-e2e", 1)).?;
    const sample = try std.Io.Dir.cwd().readFileAlloc(io, "scripts/e2e/syntax/heredoc-languages.e2e", allocator, .unlimited);
    defer allocator.free(sample);
    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, sample, "\r\n"), '\n');
    var state: ?*@import("vscode_textmate").main.StateStack = null;
    var active_tag: ?[]const u8 = null;
    var blocks: usize = 0;
    var block_colored = false;
    while (lines.next()) |raw_line| {
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        const result = try grammar.tokenizeLine(io, line, state, 0);
        state = result.rule_stack;
        if (active_tag == null) {
            if (line.len > 0 and line[0] == '#') continue;
            const marker = std.mem.indexOf(u8, line, "```") orelse return error.ExpectedHeredocStart;
            if (!std.mem.startsWith(u8, line, "file(\"")) return error.ExpectedHeredocStart;
            const tag = line[marker + 3 ..];
            try testing.expectEqualStrings("entity.name.tag.fence.minecode-e2e", lastScopeAt(result.tokens, line.len - 1).?);
            active_tag = tag;
            block_colored = false;
            continue;
        }
        if (std.mem.eql(u8, line, "```)")) {
            const scope = lastScopeAt(result.tokens, 0) orelse "<none>";
            if (!std.mem.eql(u8, scope, "punctuation.definition.string.end.minecode-e2e")) {
                std.debug.print("delimiter mismatch for {s}: {s}\n", .{ active_tag.?, scope });
                return error.BadDelimiterScope;
            }
            if (!block_colored) {
                std.debug.print("uncolored block {s}\n", .{active_tag.?});
                return error.UncoloredBlock;
            }
            active_tag = null;
            blocks += 1;
            continue;
        }
        for (result.tokens) |token| {
            if (token.scopes.len > 2) block_colored = true;
        }
    }
    try testing.expect(active_tag == null);
    try testing.expectEqual(embedded_rules, blocks);
    // Built-in extension languages plus the two vendored fallbacks (Zig/TOML).
    try testing.expectEqual(expected.count() + 2, embedded_rules);
}

fn lastScopeAt(tokens: anytype, offset: usize) ?[]const u8 {
    for (tokens) |token| {
        if (token.start_index <= offset and offset < token.end_index) return token.scopes[token.scopes.len - 1];
    }
    return null;
}

test "workspace extensions: a nested shell heredoc keeps the e2e block scoped" {
    const allocator = testing.allocator;
    const io = testing.io;
    const textmate = @import("../../textMate/browser/textMateTokenizationFeature.zig");
    var registry = try extensions_registry.scanWorkspaceDescriptions(allocator, io, &.{}, &.{}, &.{"."});
    defer registry.deinit();
    textmate.setGrammarCatalog(registry.grammars);
    defer textmate.setGrammarCatalog(&.{});

    var catalog = try WorkbenchLanguageCatalog.create(allocator, io);
    defer catalog.deinit();
    try catalog.setDeclarative(&registry);
    var harness: Harness = undefined;
    try harness.init(allocator);
    defer harness.deinit();
    const interface = catalog.interface();
    try interface.register_languages(interface.context, &harness.service);
    const id = harness.service.guessLanguageIdByFilepathOrFirstLine("scripts/e2e/cases/editor.e2e", null).?;

    var worker = try textmate.WorkerRegistry.init(allocator);
    defer worker.deinit();
    const grammar = (try worker.loadGrammarForLanguage(io, id, 1)).?;
    // A nested shell heredoc inside a `sh` fenced block keeps its body and
    // terminator at column 0, as the shell grammar requires. The outer e2e
    // block must still end at ```) and hand the next line back to e2e highlighting.
    const lines = [_][]const u8{
        "sh(```sh",
        "    set -e",
        "    cat > .git/hooks/pre-push <<'PREPUSH'",
        "#!/bin/sh",
        "exec >/dev/null 2>&1",
        "sleep 6",
        "PREPUSH",
        "    chmod +x .git/hooks/pre-push",
        "```)",
        "expect screen() contains \"ok\"",
    };
    var state: ?*@import("vscode_textmate").main.StateStack = null;
    var nested_body = false;
    var outer_tag = false;
    var next_keyword = false;
    for (lines) |line| {
        const result = try grammar.tokenizeLine(io, line, state, 0);
        state = result.rule_stack;
        if (std.mem.eql(u8, line, "#!/bin/sh")) {
            const scope = lastScopeAt(result.tokens, 0) orelse return error.ExpectedToken;
            nested_body = std.mem.startsWith(u8, scope, "string.quoted.heredoc.no-indent");
        } else if (std.mem.eql(u8, line, "```)")) {
            const scope = lastScopeAt(result.tokens, 0) orelse return error.ExpectedToken;
            outer_tag = std.mem.eql(u8, scope, "punctuation.definition.string.end.minecode-e2e");
        } else if (std.mem.eql(u8, line, "expect screen() contains \"ok\"")) {
            const scope = lastScopeAt(result.tokens, 0) orelse return error.ExpectedToken;
            next_keyword = std.mem.eql(u8, scope, "keyword.control.minecode-e2e");
        }
    }
    try testing.expect(nested_body);
    try testing.expect(outer_tag);
    try testing.expect(next_keyword);
}
