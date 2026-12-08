// Tests for the workbench-owned Markdown language features: lazy client
// start, structural provider registration, window-dispatched document symbols
// and folding, and deferred request conversion into editor ranges.

const editor_all = @import("../../../../editor/editor.all.zig");
const std = @import("std");
const testing = std.testing;
const features_mod = @import("markdownLanguageFeatures.zig");
const MarkdownLanguageFeatures = features_mod.MarkdownLanguageFeatures;
const LanguageFeaturesService = @import("../../../../editor/common/services/languageFeaturesService.zig").LanguageFeaturesService;
const languages = @import("../../../../editor/common/languages.zig");
const completion = @import("../../../../editor/common/languages/completion.zig");
const Position = @import("../../../../editor/common/core/position.zig").Position;

test "markdown features: lazy client registers structural providers" {
    const allocator = testing.allocator;
    const catalog = try @import("languageCatalog.zig").WorkbenchLanguageCatalog.create(allocator, testing.io);
    defer catalog.deinit();
    var features = LanguageFeaturesService.init(allocator);
    defer features.deinit();
    const markdown = try MarkdownLanguageFeatures.create(allocator, &features, testing.io, null);
    defer markdown.deinit();

    const editor = try editor_all.createFromTextWithLanguageCatalog(
        allocator,
        testing.io,
        "# One\n\ntext\n",
        "test.md",
        80,
        24,
        catalog.interface(),
    );
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    markdown.attachDocument(editor.document);

    try testing.expect(markdown.client != null);
    try testing.expect(features.document_symbol_provider.has(editor.model));
    try testing.expect(features.folding_range_provider.has(editor.model));
}

test "markdown features: document symbols and folding complete through the window dispatcher" {
    const allocator = testing.allocator;
    const catalog = try @import("languageCatalog.zig").WorkbenchLanguageCatalog.create(allocator, testing.io);
    defer catalog.deinit();
    var features = LanguageFeaturesService.init(allocator);
    defer features.deinit();
    const markdown = try MarkdownLanguageFeatures.create(allocator, &features, testing.io, null);
    defer markdown.deinit();

    const editor = try editor_all.createFromTextWithLanguageCatalog(
        allocator,
        testing.io,
        "# One\n\n## Two\ntext\n",
        "test.md",
        80,
        24,
        catalog.interface(),
    );
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    markdown.attachDocument(editor.document);

    const providers = try features.document_symbol_provider.ordered(allocator, editor.model, false);
    defer allocator.free(providers);
    try testing.expectEqual(@as(usize, 1), providers.len);

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const SymbolHarness = struct {
        calls: usize = 0,
        value: []const languages.DocumentSymbol = &.{},
        fn ready(context: *anyopaque, symbols: []const languages.DocumentSymbol) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.calls += 1;
            self.value = symbols;
        }
    };
    var symbols = SymbolHarness{};
    const disposable = try providers[0].request_document_symbols.?(
        providers[0].context,
        arena.allocator(),
        editor.model.interface(),
        .{ .context = &symbols, .complete = SymbolHarness.ready },
    );
    defer if (disposable) |value| value.dispose();
    _ = markdown.dispatchResponses(true);
    try testing.expectEqual(@as(usize, 1), symbols.calls);
    try testing.expectEqual(@as(usize, 1), symbols.value.len);
    try testing.expectEqualStrings("# One", symbols.value[0].name);
    try testing.expectEqual(@as(u32, 14), symbols.value[0].kind); // editor SymbolKind.String
    try testing.expectEqual(@as(usize, 1), symbols.value[0].children.len);
    try testing.expectEqual(@as(usize, 3), symbols.value[0].children[0].range.startLineNumber);

    const folding_providers = try features.folding_range_provider.ordered(allocator, editor.model, false);
    defer allocator.free(folding_providers);
    try testing.expectEqual(@as(usize, 1), folding_providers.len);
    const FoldHarness = struct {
        calls: usize = 0,
        value: anyerror!?[]const languages.FoldingRange = null,
        fn ready(context: *anyopaque, ranges: anyerror!?[]const languages.FoldingRange) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.calls += 1;
            self.value = ranges;
        }
    };
    var folds = FoldHarness{};
    const fold_disposable = try folding_providers[0].request_folding_ranges.?(
        folding_providers[0].context,
        arena.allocator(),
        editor.model.interface(),
        .{ .context = &folds, .complete = FoldHarness.ready },
    );
    defer fold_disposable.dispose();
    _ = markdown.dispatchResponses(true);
    try testing.expectEqual(@as(usize, 1), folds.calls);
    const range_list = try folds.value;
    try testing.expect(range_list != null);
    try testing.expectEqual(@as(usize, 2), range_list.?.len);
    try testing.expectEqual(@as(usize, 1), range_list.?[0].start);
}

test "markdown features: incremental edits resynchronize document symbols" {
    const allocator = testing.allocator;
    const catalog = try @import("languageCatalog.zig").WorkbenchLanguageCatalog.create(allocator, testing.io);
    defer catalog.deinit();
    var service = LanguageFeaturesService.init(allocator);
    defer service.deinit();
    const markdown = try MarkdownLanguageFeatures.create(allocator, &service, testing.io, null);
    defer markdown.deinit();

    const editor = try editor_all.createFromTextWithLanguageCatalog(
        allocator,
        testing.io,
        "# One\ntext\n",
        "test.md",
        80,
        24,
        catalog.interface(),
    );
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    markdown.attachDocument(editor.document);

    const providers = try service.document_symbol_provider.ordered(allocator, editor.model, false);
    defer allocator.free(providers);
    try testing.expectEqual(@as(usize, 1), providers.len);

    const Harness = struct {
        value: []const languages.DocumentSymbol = &.{},
        fn ready(context: *anyopaque, symbols: []const languages.DocumentSymbol) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.value = symbols;
        }
    };
    var harness = Harness{};
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    const first = try providers[0].request_document_symbols.?(
        providers[0].context,
        arena.allocator(),
        editor.model.interface(),
        .{ .context = &harness, .complete = Harness.ready },
    );
    defer if (first) |value| value.dispose();
    _ = markdown.dispatchResponses(true);
    try testing.expectEqual(@as(usize, 1), harness.value.len);
    try testing.expectEqualStrings("# One", harness.value[0].name);

    try editor.applyTextEdits(&.{.{ .range = @import("../../../../editor/common/core/range.zig").Range.init(1, 1, 1, 2), .text = "##" }}, &.{});
    const second = try providers[0].request_document_symbols.?(
        providers[0].context,
        arena.allocator(),
        editor.model.interface(),
        .{ .context = &harness, .complete = Harness.ready },
    );
    defer if (second) |value| value.dispose();
    _ = markdown.dispatchResponses(true);
    try testing.expectEqual(@as(usize, 1), harness.value.len);
    try testing.expectEqualStrings("## One", harness.value[0].name);
}

test "markdown features: definitions, highlights and document links" {
    const allocator = testing.allocator;
    const catalog = try @import("languageCatalog.zig").WorkbenchLanguageCatalog.create(allocator, testing.io);
    defer catalog.deinit();
    var features = LanguageFeaturesService.init(allocator);
    defer features.deinit();
    const markdown = try MarkdownLanguageFeatures.create(allocator, &features, testing.io, null);
    defer markdown.deinit();

    const editor = try editor_all.createFromTextWithLanguageCatalog(
        allocator,
        testing.io,
        "# Head\n\n[ref]: http://example.com\n\n[ref] [head](#head)\n",
        "test.md",
        80,
        24,
        catalog.interface(),
    );
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    markdown.attachDocument(editor.document);

    const definitions = try features.definition_provider.ordered(allocator, editor.model, false);
    defer allocator.free(definitions);
    try testing.expectEqual(@as(usize, 1), definitions.len);
    const links = try definitions[0].provide_definition(
        definitions[0].context,
        allocator,
        editor.model.interface(),
        .{ .lineNumber = 5, .column = 2 },
        .None,
    );
    defer {
        for (links) |link| allocator.free(link.uri);
        allocator.free(links);
    }
    try testing.expectEqual(@as(usize, 1), links.len);
    try testing.expectEqual(@as(usize, 3), links[0].range.startLineNumber);

    const highlights = try features.document_highlight_provider.ordered(allocator, editor.model, false);
    defer allocator.free(highlights);
    try testing.expectEqual(@as(usize, 1), highlights.len);
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const HighlightHarness = struct {
        calls: usize = 0,
        value: anyerror!?[]const languages.DocumentHighlight = null,
        fn ready(context: *anyopaque, result: anyerror!?[]const languages.DocumentHighlight) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.calls += 1;
            self.value = result;
        }
    };
    var highlight_harness = HighlightHarness{};
    const disposable = try highlights[0].request_document_highlights.?(
        highlights[0].context,
        arena.allocator(),
        editor.model.interface(),
        .{ .lineNumber = 3, .column = 2 },
        .None,
        .{ .context = &highlight_harness, .complete = HighlightHarness.ready },
    );
    defer if (disposable) |value| value.dispose();
    _ = markdown.dispatchResponses(true);
    try testing.expectEqual(@as(usize, 1), highlight_harness.calls);
    const highlight_values = try highlight_harness.value;
    try testing.expect(highlight_values != null);
    try testing.expect(highlight_values.?.len >= 2);

    const link_providers = try features.link_provider.ordered(allocator, editor.model, false);
    defer allocator.free(link_providers);
    try testing.expectEqual(@as(usize, 1), link_providers.len);
    const LinkHarness = struct {
        calls: usize = 0,
        value: anyerror!?languages.LinksList = null,
        fn ready(context: *anyopaque, result: anyerror!?languages.LinksList) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.calls += 1;
            self.value = result;
        }
    };
    var link_harness = LinkHarness{};
    const link_request = try markdown.requestLinksForModel(
        arena.allocator(),
        editor.model.interface(),
        .{ .context = &link_harness, .complete = LinkHarness.ready },
    );
    try testing.expect(link_request != null);
    defer link_request.?.dispose();
    _ = markdown.dispatchResponses(true);
    try testing.expectEqual(@as(usize, 1), link_harness.calls);
    const link_list = try link_harness.value;
    try testing.expect(link_list != null);
    try testing.expect(link_list.?.links.len >= 1);
    try testing.expect(std.mem.indexOf(u8, link_list.?.links[0].url.?, "#L1") != null or
        std.mem.indexOf(u8, link_list.?.links[0].url.?, "#L2") != null);
}

test "markdown features: path completions complete through the deferred request" {
    const allocator = testing.allocator;
    const catalog = try @import("languageCatalog.zig").WorkbenchLanguageCatalog.create(allocator, testing.io);
    defer catalog.deinit();
    var features = LanguageFeaturesService.init(allocator);
    defer features.deinit();
    const markdown = try MarkdownLanguageFeatures.create(allocator, &features, testing.io, null);
    defer markdown.deinit();

    const editor = try editor_all.createFromTextWithLanguageCatalog(
        allocator,
        testing.io,
        "# Head\n\n[link](#)\n",
        "test.md",
        80,
        24,
        catalog.interface(),
    );
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    markdown.attachDocument(editor.document);

    const providers = try features.completion_provider.ordered(allocator, editor.model, false);
    defer allocator.free(providers);
    try testing.expectEqual(@as(usize, 1), providers.len);

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const request = (try providers[0].provide_completion_items_deferred.?(
        providers[0].context,
        arena.allocator(),
        editor.model.interface(),
        .{ .lineNumber = 3, .column = 9 },
        .{},
        .None,
    )).?;

    const Harness = struct {
        calls: usize = 0,
        value: anyerror!completion.CompletionList = .{},
        fn ready(context: *anyopaque, _: *anyopaque, result: anyerror!completion.CompletionList) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.calls += 1;
            self.value = result;
        }
    };
    var harness = Harness{};
    request.on_complete(request.context, &harness, Harness.ready);
    _ = markdown.dispatchResponses(true);
    try testing.expectEqual(@as(usize, 1), harness.calls);
    const list = try harness.value;
    try testing.expect(list.items.len >= 1);
    var found = false;
    for (list.items) |item| {
        if (std.mem.indexOf(u8, item.label, "head") != null) found = true;
    }
    try testing.expect(found);
    request.cancel(request.context);
}

test "markdown features: selection ranges complete through the deferred request" {
    const allocator = testing.allocator;
    const catalog = try @import("languageCatalog.zig").WorkbenchLanguageCatalog.create(allocator, testing.io);
    defer catalog.deinit();
    var features = LanguageFeaturesService.init(allocator);
    defer features.deinit();
    const markdown = try MarkdownLanguageFeatures.create(allocator, &features, testing.io, null);
    defer markdown.deinit();

    const editor = try editor_all.createFromTextWithLanguageCatalog(
        allocator,
        testing.io,
        "# Head\n\nparagraph text\n",
        "test.md",
        80,
        24,
        catalog.interface(),
    );
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    markdown.attachDocument(editor.document);

    const providers = try features.selection_range_provider.ordered(allocator, editor.model, false);
    defer allocator.free(providers);
    try testing.expectEqual(@as(usize, 1), providers.len);

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const Harness = struct {
        calls: usize = 0,
        value: anyerror![]const []const languages.SelectionRange = &.{},
        fn ready(context: *anyopaque, result: anyerror![]const []const languages.SelectionRange) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.calls += 1;
            self.value = result;
        }
    };
    var harness = Harness{};
    const positions = [_]Position{.{ .lineNumber = 3, .column = 4 }};
    const disposable = try providers[0].request_selection_ranges.?(
        providers[0].context,
        arena.allocator(),
        editor.model.interface(),
        &positions,
        .{ .context = &harness, .complete = Harness.ready },
    );
    defer disposable.dispose();
    _ = markdown.dispatchResponses(true);
    try testing.expectEqual(@as(usize, 1), harness.calls);
    const buckets = try harness.value;
    try testing.expectEqual(@as(usize, 1), buckets.len);
    try testing.expect(buckets[0].len >= 2);
}

test "markdown features: reference provider returns link and heading locations" {
    const allocator = testing.allocator;
    const catalog = try @import("languageCatalog.zig").WorkbenchLanguageCatalog.create(allocator, testing.io);
    defer catalog.deinit();
    var features = LanguageFeaturesService.init(allocator);
    defer features.deinit();
    const markdown = try MarkdownLanguageFeatures.create(allocator, &features, testing.io, null);
    defer markdown.deinit();

    const editor = try editor_all.createFromTextWithLanguageCatalog(
        allocator,
        testing.io,
        "# Head\n\n[link](#head)\n",
        "test.md",
        80,
        24,
        catalog.interface(),
    );
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    markdown.attachDocument(editor.document);

    const providers = try features.reference_provider.ordered(allocator, editor.model, false);
    defer allocator.free(providers);
    try testing.expectEqual(@as(usize, 1), providers.len);
    const locations = try providers[0].provide_references(
        providers[0].context,
        allocator,
        editor.model.interface(),
        .{ .lineNumber = 1, .column = 4 },
        .{ .include_declaration = true },
        .None,
    );
    defer {
        for (locations) |location| allocator.free(location.uri);
        allocator.free(locations);
    }
    try testing.expectEqual(@as(usize, 2), locations.len);
}

test "markdown features: rename prepares and edits a heading" {
    const allocator = testing.allocator;
    const catalog = try @import("languageCatalog.zig").WorkbenchLanguageCatalog.create(allocator, testing.io);
    defer catalog.deinit();
    var features = LanguageFeaturesService.init(allocator);
    defer features.deinit();
    const markdown = try MarkdownLanguageFeatures.create(allocator, &features, testing.io, null);
    defer markdown.deinit();

    const editor = try editor_all.createFromTextWithLanguageCatalog(
        allocator,
        testing.io,
        "# Head\n\n[link](#head)\n",
        "test.md",
        80,
        24,
        catalog.interface(),
    );
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    markdown.attachDocument(editor.document);

    const providers = try features.rename_provider.ordered(allocator, editor.model, false);
    defer allocator.free(providers);
    try testing.expectEqual(@as(usize, 1), providers.len);
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    const LocationHarness = struct {
        calls: usize = 0,
        value: anyerror!?languages.RenameLocation = null,
        fn ready(context: *anyopaque, result: anyerror!?languages.RenameLocation) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.calls += 1;
            self.value = result;
        }
    };
    var location = LocationHarness{};
    const location_request = try providers[0].request_rename_location.?(
        providers[0].context,
        arena.allocator(),
        editor.model.interface(),
        .{ .lineNumber = 1, .column = 4 },
        .{ .context = &location, .complete = LocationHarness.ready },
    );
    defer location_request.dispose();
    _ = markdown.dispatchResponses(true);
    try testing.expectEqual(@as(usize, 1), location.calls);
    const prepared = (try location.value).?;
    try testing.expectEqualStrings("Head", prepared.text);
    try testing.expect(prepared.reject_reason == null);
    try testing.expectEqual(@as(usize, 1), prepared.range.?.startLineNumber);
    try testing.expectEqual(@as(usize, 3), prepared.range.?.startColumn);

    const EditsHarness = struct {
        calls: usize = 0,
        value: anyerror!?languages.RenameEdit = null,
        fn ready(context: *anyopaque, result: anyerror!?languages.RenameEdit) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.calls += 1;
            self.value = result;
        }
    };
    var edits = EditsHarness{};
    const edits_request = try providers[0].request_rename_edits.?(
        providers[0].context,
        arena.allocator(),
        editor.model.interface(),
        .{ .lineNumber = 1, .column = 4 },
        "New Head",
        .{ .context = &edits, .complete = EditsHarness.ready },
    );
    defer edits_request.dispose();
    _ = markdown.dispatchResponses(true);
    try testing.expectEqual(@as(usize, 1), edits.calls);
    const rename_edit = (try edits.value).?;
    // One edit for the heading declaration and one for the link fragment.
    try testing.expectEqual(@as(usize, 2), rename_edit.edit.edits.len);

    var text_edits = std.array_list.Managed(@import("../../../../editor/browser/widget/codeEditor/codeEditorWidgetTerminal.zig").TextEdit).init(allocator);
    defer text_edits.deinit();
    for (rename_edit.edit.edits) |resource_edit| switch (resource_edit) {
        .text => |text_edit| try text_edits.append(.{ .range = text_edit.range.?, .text = text_edit.text }),
        .file => {},
    };
    try editor.applyTextEdits(text_edits.items, &.{});
    var value = try editor.model.getValue(.TextDefined, false);
    defer value.deinit();
    try testing.expectEqualStrings("# New Head\n\n[link](#new-head)\n", value.items);
}

test "markdown features: rename skeleton drives the registered async provider" {
    const allocator = testing.allocator;
    const catalog = try @import("languageCatalog.zig").WorkbenchLanguageCatalog.create(allocator, testing.io);
    defer catalog.deinit();
    var features = LanguageFeaturesService.init(allocator);
    defer features.deinit();
    const markdown = try MarkdownLanguageFeatures.create(allocator, &features, testing.io, null);
    defer markdown.deinit();

    const editor = try editor_all.createFromTextWithLanguageCatalog(
        allocator,
        testing.io,
        "# Head\n\n[link](#head)\n",
        "test.md",
        80,
        24,
        catalog.interface(),
    );
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    markdown.attachDocument(editor.document);

    const RenameSkeleton = @import("../../../../editor/contrib/rename/browser/rename.zig").RenameSkeleton;
    var skeleton = try RenameSkeleton.init(allocator, editor.model, .{ .lineNumber = 3, .column = 9 }, &features.rename_provider);
    defer skeleton.deinit();

    const LocationHarness = struct {
        calls: usize = 0,
        value: anyerror!?languages.RenameLocation = null,
        fn ready(context: *anyopaque, result: anyerror!?languages.RenameLocation) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.calls += 1;
            self.value = result;
        }
    };
    var location = LocationHarness{};
    skeleton.resolveRenameLocation(.{ .context = &location, .complete = LocationHarness.ready });
    _ = markdown.dispatchResponses(true);
    try testing.expectEqual(@as(usize, 1), location.calls);
    const prepared = (try location.value).?;
    try testing.expectEqualStrings("Head", prepared.text);

    const EditHarness = struct {
        calls: usize = 0,
        value: anyerror!?languages.RenameEdit = null,
        fn ready(context: *anyopaque, result: anyerror!?languages.RenameEdit) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.calls += 1;
            self.value = result;
        }
    };
    var edited = EditHarness{};
    skeleton.provideRenameEdits("Renamed", .{ .context = &edited, .complete = EditHarness.ready });
    _ = markdown.dispatchResponses(true);
    try testing.expectEqual(@as(usize, 1), edited.calls);
    const rename_edit = (try edited.value).?;
    try testing.expectEqual(@as(usize, 2), rename_edit.edit.edits.len);
}

test "markdown features: rename reports the provider rejection message" {
    const allocator = testing.allocator;
    const catalog = try @import("languageCatalog.zig").WorkbenchLanguageCatalog.create(allocator, testing.io);
    defer catalog.deinit();
    var features = LanguageFeaturesService.init(allocator);
    defer features.deinit();
    const markdown = try MarkdownLanguageFeatures.create(allocator, &features, testing.io, null);
    defer markdown.deinit();

    const editor = try editor_all.createFromTextWithLanguageCatalog(
        allocator,
        testing.io,
        "# Head\n\nplain text\n",
        "test.md",
        80,
        24,
        catalog.interface(),
    );
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    markdown.attachDocument(editor.document);

    const providers = try features.rename_provider.ordered(allocator, editor.model, false);
    defer allocator.free(providers);
    try testing.expectEqual(@as(usize, 1), providers.len);
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    const Harness = struct {
        value: anyerror!?languages.RenameLocation = null,
        fn ready(context: *anyopaque, result: anyerror!?languages.RenameLocation) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.value = result;
        }
    };
    var harness = Harness{};
    const request = try providers[0].request_rename_location.?(
        providers[0].context,
        arena.allocator(),
        editor.model.interface(),
        .{ .lineNumber = 3, .column = 4 },
        .{ .context = &harness, .complete = Harness.ready },
    );
    defer request.dispose();
    _ = markdown.dispatchResponses(true);
    const prepared = (try harness.value).?;
    try testing.expect(prepared.reject_reason != null);
    try testing.expectEqualStrings(
        @import("markdownLanguageService/vscode-markdown-languageservice/src/languageFeatures/rename.zig").rename_not_supported_message,
        prepared.reject_reason.?,
    );
}

test "markdown features: organize link definitions action applies its workspace edit" {
    const allocator = testing.allocator;
    const catalog = try @import("languageCatalog.zig").WorkbenchLanguageCatalog.create(allocator, testing.io);
    defer catalog.deinit();
    var features = LanguageFeaturesService.init(allocator);
    defer features.deinit();
    const markdown = try MarkdownLanguageFeatures.create(allocator, &features, testing.io, null);
    defer markdown.deinit();

    const editor = try editor_all.createFromTextWithLanguageCatalog(
        allocator,
        testing.io,
        "[b]: http://b\n[a]: http://a\n\n[b] [a]\n",
        "test.md",
        80,
        24,
        catalog.interface(),
    );
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    markdown.attachDocument(editor.document);

    const providers = try features.code_action_provider.ordered(allocator, editor.model, false);
    defer allocator.free(providers);
    try testing.expectEqual(@as(usize, 1), providers.len);
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    const Harness = struct {
        calls: usize = 0,
        value: anyerror!languages.CodeActionList = .{},
        fn ready(context: *anyopaque, result: anyerror!languages.CodeActionList) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.calls += 1;
            self.value = result;
        }
    };
    var harness = Harness{};
    const request = (try providers[0].request_code_actions.?(
        providers[0].context,
        arena.allocator(),
        editor.model.interface(),
        .{ .startLineNumber = 1, .startColumn = 1, .endLineNumber = 4, .endColumn = 9 },
        .{ .only = "source", .trigger_kind = 1 },
        .None,
        .{ .context = &harness, .complete = Harness.ready },
    )).?;
    defer request.dispose();
    _ = markdown.dispatchResponses(true);
    try testing.expectEqual(@as(usize, 1), harness.calls);
    const list = try harness.value;
    try testing.expectEqual(@as(usize, 1), list.actions.len);
    try testing.expectEqualStrings("Organize link definitions", list.actions[0].title);
    try testing.expectEqualStrings("source.organizeLinkDefinitions", list.actions[0].kind.?);

    var text_edits = std.array_list.Managed(@import("../../../../editor/browser/widget/codeEditor/codeEditorWidgetTerminal.zig").TextEdit).init(allocator);
    defer text_edits.deinit();
    for (list.actions[0].edit.?.edits) |resource_edit| switch (resource_edit) {
        .text => |text_edit| try text_edits.append(.{ .range = text_edit.range.?, .text = text_edit.text }),
        .file => {},
    };
    try testing.expect(text_edits.items.len >= 1);
    try editor.applyTextEdits(text_edits.items, &.{});
    var value = try editor.model.getValue(.TextDefined, false);
    defer value.deinit();
    try testing.expectEqualStrings("\n\n[b] [a]\n\n[a]: http://a\n[b]: http://b", value.items);
}

test "markdown features: extract link definition action returns its edit and rename command" {
    const allocator = testing.allocator;
    const catalog = try @import("languageCatalog.zig").WorkbenchLanguageCatalog.create(allocator, testing.io);
    defer catalog.deinit();
    var features = LanguageFeaturesService.init(allocator);
    defer features.deinit();
    const markdown = try MarkdownLanguageFeatures.create(allocator, &features, testing.io, null);
    defer markdown.deinit();

    const editor = try editor_all.createFromTextWithLanguageCatalog(
        allocator,
        testing.io,
        "[link](other.md)\n",
        "test.md",
        80,
        24,
        catalog.interface(),
    );
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    markdown.attachDocument(editor.document);

    const providers = try features.code_action_provider.ordered(allocator, editor.model, false);
    defer allocator.free(providers);
    try testing.expectEqual(@as(usize, 1), providers.len);
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    const Harness = struct {
        value: anyerror!languages.CodeActionList = .{},
        fn ready(context: *anyopaque, result: anyerror!languages.CodeActionList) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.value = result;
        }
    };
    var harness = Harness{};
    const request = (try providers[0].request_code_actions.?(
        providers[0].context,
        arena.allocator(),
        editor.model.interface(),
        .{ .startLineNumber = 1, .startColumn = 1, .endLineNumber = 1, .endColumn = 17 },
        .{ .only = "refactor", .trigger_kind = 1 },
        .None,
        .{ .context = &harness, .complete = Harness.ready },
    )).?;
    defer request.dispose();
    _ = markdown.dispatchResponses(true);
    const list = try harness.value;
    try testing.expectEqual(@as(usize, 1), list.actions.len);
    try testing.expectEqualStrings("Extract to link definition", list.actions[0].title);
    try testing.expectEqualStrings("refactor.extract.linkDefinition", list.actions[0].kind.?);
    try testing.expect(list.actions[0].edit != null);
    try testing.expect(list.actions[0].command != null);
    try testing.expectEqualStrings("vscodeMarkdownLanguageservice.rename", list.actions[0].command.?.id);
    try testing.expect(list.actions[0].command.?.arguments != null);
}

test "markdown features: unused link definition quick fix applies its workspace edit" {
    const allocator = testing.allocator;
    const catalog = try @import("languageCatalog.zig").WorkbenchLanguageCatalog.create(allocator, testing.io);
    defer catalog.deinit();
    var features = LanguageFeaturesService.init(allocator);
    defer features.deinit();
    const markdown = try MarkdownLanguageFeatures.create(allocator, &features, testing.io, null);
    defer markdown.deinit();

    const editor = try editor_all.createFromTextWithLanguageCatalog(
        allocator,
        testing.io,
        "[unused]: http://example.com\n",
        "test.md",
        80,
        24,
        catalog.interface(),
    );
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    markdown.attachDocument(editor.document);

    const providers = try features.code_action_provider.ordered(allocator, editor.model, false);
    defer allocator.free(providers);
    try testing.expectEqual(@as(usize, 1), providers.len);
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    var diagnostics = std.json.Array.init(arena.allocator());
    var diagnostic: std.json.ObjectMap = .empty;
    try diagnostic.put(arena.allocator(), "code", .{ .string = "link.unused-definition" });
    var range_object: std.json.ObjectMap = .empty;
    var start_object: std.json.ObjectMap = .empty;
    try start_object.put(arena.allocator(), "line", .{ .integer = 0 });
    try start_object.put(arena.allocator(), "character", .{ .integer = 0 });
    var end_object: std.json.ObjectMap = .empty;
    try end_object.put(arena.allocator(), "line", .{ .integer = 0 });
    try end_object.put(arena.allocator(), "character", .{ .integer = 28 });
    try range_object.put(arena.allocator(), "start", .{ .object = start_object });
    try range_object.put(arena.allocator(), "end", .{ .object = end_object });
    try diagnostic.put(arena.allocator(), "range", .{ .object = range_object });
    try diagnostics.append(.{ .object = diagnostic });

    const Harness = struct {
        calls: usize = 0,
        value: anyerror!languages.CodeActionList = .{},
        fn ready(context: *anyopaque, result: anyerror!languages.CodeActionList) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.calls += 1;
            self.value = result;
        }
    };
    var harness = Harness{};
    const request = (try providers[0].request_code_actions.?(
        providers[0].context,
        arena.allocator(),
        editor.model.interface(),
        .{ .startLineNumber = 1, .startColumn = 1, .endLineNumber = 1, .endColumn = 30 },
        .{
            .only = "quickfix",
            .diagnostics = .{ .array = diagnostics },
            .trigger_kind = 1,
        },
        .None,
        .{ .context = &harness, .complete = Harness.ready },
    )).?;
    defer request.dispose();
    _ = markdown.dispatchResponses(true);
    try testing.expectEqual(@as(usize, 1), harness.calls);
    const list = try harness.value;
    var found = false;
    for (list.actions) |action| {
        if (std.mem.eql(u8, action.title, "Remove unused link definition")) {
            found = true;
            try testing.expect(action.edit != null);
            var text_edits = std.array_list.Managed(@import("../../../../editor/browser/widget/codeEditor/codeEditorWidgetTerminal.zig").TextEdit).init(allocator);
            defer text_edits.deinit();
            for (action.edit.?.edits) |resource_edit| switch (resource_edit) {
                .text => |text_edit| try text_edits.append(.{ .range = text_edit.range.?, .text = text_edit.text }),
                .file => {},
            };
            try editor.applyTextEdits(text_edits.items, &.{});
        }
    }
    try testing.expect(found);
    var value = try editor.model.getValue(.TextDefined, false);
    defer value.deinit();
    try testing.expectEqualStrings("", value.items);
}

test "markdown features: occurrencesHighlight disabled suppresses document highlights" {
    const allocator = testing.allocator;
    const catalog = try @import("languageCatalog.zig").WorkbenchLanguageCatalog.create(allocator, testing.io);
    defer catalog.deinit();
    var features = LanguageFeaturesService.init(allocator);
    defer features.deinit();
    const markdown = try MarkdownLanguageFeatures.create(allocator, &features, testing.io, null);
    defer markdown.deinit();

    var enabled = false;
    markdown.setOccurrencesHighlightEnabled(&enabled, struct {
        fn get(ctx: *anyopaque, _: ?[]const u8) bool {
            const flag: *const bool = @ptrCast(@alignCast(ctx));
            return flag.*;
        }
    }.get);

    const editor = try editor_all.createFromTextWithLanguageCatalog(
        allocator,
        testing.io,
        "# Head\n[go](#head)\n",
        "test.md",
        80,
        24,
        catalog.interface(),
    );
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    markdown.attachDocument(editor.document);

    const providers = try features.document_highlight_provider.ordered(allocator, editor.model, false);
    defer allocator.free(providers);
    try testing.expectEqual(@as(usize, 1), providers.len);

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const Harness = struct {
        calls: usize = 0,
        value: anyerror!?[]const languages.DocumentHighlight = null,
        fn ready(ctx: *anyopaque, result: anyerror!?[]const languages.DocumentHighlight) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.calls += 1;
            self.value = result;
        }
    };
    var harness = Harness{};
    const req = try providers[0].request_document_highlights.?(
        providers[0].context,
        arena.allocator(),
        editor.model.interface(),
        .{ .lineNumber = 1, .column = 3 },
        .None,
        .{ .context = &harness, .complete = Harness.ready },
    );
    try testing.expect(req == null);
    try testing.expectEqual(@as(usize, 1), harness.calls);
    try testing.expect((try harness.value) == null);
}
