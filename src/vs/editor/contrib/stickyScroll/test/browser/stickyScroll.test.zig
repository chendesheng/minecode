// Port of
// `src/vs/editor/contrib/stickyScroll/test/browser/stickyScroll.test.ts`.
//
// Terminal adaptations:
// - the editor has one cell per view line (`lineHeight = 1`), so candidate
//   heights are 1 and scrolling is expressed in whole view lines instead of
//   pixels;
// - the upstream `setScrollTop(n * lineHeight + 1)` cases are expressed as
//   `setTopViewLine(n + 1)`. A terminal row cannot represent the sub-row
//   offset, so a scope whose header is exactly the top visible row is not
//   duplicated; the next scrolled row asserts the sticky state instead.
// - hidden-area cases use the projected view-model line mapping, so the
//   expected sticky lines are the cell equivalents of the upstream states.

// The test root injects the real terminal View; the tests keep their
// upstream contribution path and all existing rendering assertions.
const ITextModel = @import("../../../../common/model.zig").ITextModel;
const editor_all = @import("../../../../editor.all.zig");
pub fn Tests(comptime ViewType: type) type {
    return struct {
        const View = ViewType;
        const testing = std.testing;
        const ui = @import("ui");

        const Editor = @import("../../../../browser/widget/codeEditor/codeEditorWidgetTerminal.zig").Editor;

        const StickyScrollHost = @import("../../browser/stickyScrollHost.zig").StickyScrollHost;
        const sticky_controller = @import("../../browser/stickyScrollController.zig");
        const StickyScrollController = sticky_controller.StickyScrollController;
        const sticky_provider = @import("../../browser/stickyScrollProvider.zig");
        const StickyLineCandidate = sticky_provider.StickyLineCandidate;
        const StickyLineCandidateProvider = sticky_provider.StickyLineCandidateProvider;
        const sticky_element = @import("../../browser/stickyScrollElement.zig");
        const StickyRange = sticky_element.StickyRange;
        const StickyScrollWidgetState = @import("../../browser/stickyScrollWidget.zig").StickyScrollWidgetState;
        const LanguageFeaturesService = @import("../../../../common/services/languageFeaturesService.zig").LanguageFeaturesService;
        const languages = @import("../../../../common/languages.zig");
        const Range = @import("../../../../common/core/range.zig").Range;
        const Position = @import("../../../../common/core/position.zig").Position;
        const CancellationToken = @import("../../../../../base/common/cancellation.zig").CancellationToken;
        const Emitter = @import("../../../../../base/common/event.zig").Emitter;

        const text =
            \\function foo() {
            \\
            \\}
            \\/* comment related to TestClass
            \\ end of the comment */
            \\@classDecorator
            \\class TestClass {
            \\// comment related to the function functionOfClass
            \\functionOfClass(){
            \\function function1(){
            \\}
            \\}}
            \\function bar() { function insideBar() {}
            \\}
        ;

        const scrollable_text = text ++ "\n\n\n\n\n\n\n\n\n\n\n\n";

        const indented_text =
            \\function foo() {
            \\    if (x) {
            \\        y();
            \\    }
            \\}
        ;
        const empty_symbols = [_]languages.DocumentSymbol{};

        const child_inside_bar = [_]languages.DocumentSymbol{
            .{
                .name = "insideBar",
                .detail = "insideBar",
                .kind = 0,
                .range = Range.init(13, 1, 13, 1),
                .selection_range = Range.init(13, 1, 13, 1),
            },
        };

        const child_function1 = [_]languages.DocumentSymbol{
            .{
                .name = "function1",
                .detail = "function1",
                .kind = 0,
                .range = Range.init(10, 1, 11, 1),
                .selection_range = Range.init(10, 1, 10, 1),
            },
        };

        const child_function_of_class = [_]languages.DocumentSymbol{
            .{
                .name = "functionOfClass",
                .detail = "functionOfClass",
                .kind = 0,
                .range = Range.init(8, 1, 12, 1),
                .selection_range = Range.init(9, 1, 9, 1),
                .children = &child_function1,
            },
        };

        const symbols = [_]languages.DocumentSymbol{
            .{
                .name = "foo",
                .detail = "foo",
                .kind = 0,
                .range = Range.init(1, 1, 3, 1),
                .selection_range = Range.init(1, 1, 1, 1),
            },
            .{
                .name = "TestClass",
                .detail = "TestClass",
                .kind = 0,
                .range = Range.init(4, 1, 12, 1),
                .selection_range = Range.init(7, 1, 7, 1),
                .children = &child_function_of_class,
            },
            .{
                .name = "bar",
                .detail = "bar",
                .kind = 0,
                .range = Range.init(13, 1, 14, 1),
                .selection_range = Range.init(13, 1, 13, 1),
                .children = &child_inside_bar,
            },
        };

        const text_with_scopes_with_same_starting_lines =
            \\class TestClass { foo() {
            \\function bar(){
            \\
            \\}}
            \\}
            \\
        ;

        const child_bar_same_line = [_]languages.DocumentSymbol{
            .{
                .name = "bar",
                .detail = "bar",
                .kind = 0,
                .range = Range.init(2, 1, 4, 1),
                .selection_range = Range.init(2, 1, 2, 1),
            },
        };

        const child_foo_same_line = [_]languages.DocumentSymbol{
            .{
                .name = "foo",
                .detail = "foo",
                .kind = 0,
                .range = Range.init(1, 1, 4, 1),
                .selection_range = Range.init(1, 1, 1, 1),
                .children = &child_bar_same_line,
            },
        };

        const symbols_same_start = [_]languages.DocumentSymbol{
            .{
                .name = "TestClass",
                .detail = "TestClass",
                .kind = 0,
                .range = Range.init(1, 1, 5, 1),
                .selection_range = Range.init(1, 1, 1, 1),
                .children = &child_foo_same_line,
            },
        };

        const TestSymbols = struct {
            symbols: []const languages.DocumentSymbol,
            calls: usize = 0,

            fn provide(context: *anyopaque, allocator: std.mem.Allocator, _: ITextModel, _: CancellationToken) anyerror![]languages.DocumentSymbol {
                _ = allocator;
                const self: *TestSymbols = @ptrCast(@alignCast(context));
                self.calls += 1;
                return @constCast(self.symbols);
            }

            fn interface(self: *TestSymbols) languages.DocumentSymbolProvider {
                return .{
                    .context = self,
                    .display_name = "test",
                    .provide_document_symbols = provide,
                };
            }
        };

        const Fixture = struct {
            allocator: std.mem.Allocator,
            editor: *Editor,
            features: LanguageFeaturesService,
            view: ?*View = null,
            host: StickyScrollHost = undefined,
            controller: ?*StickyScrollController = null,
            symbol_set: TestSymbols,
            registration: ?@import("../../../../../base/common/lifecycle.zig").IDisposable = null,

            fn init(
                self: *Fixture,
                allocator: std.mem.Allocator,
                content: []const u8,
                symbols_value: []const languages.DocumentSymbol,
            ) !void {
                const io = std.testing.io;
                self.allocator = allocator;
                self.editor = try editor_all.createFromText(allocator, io, content, "test.txt", 80, 12);
                errdefer {
                    self.editor.deinit();
                    allocator.destroy(self.editor);
                }
                self.features = LanguageFeaturesService.init(allocator);
                errdefer self.features.deinit();
                self.editor.attachLanguageServices(&self.features, null, null);
                errdefer self.editor.attachLanguageServices(null, null, null);
                self.symbol_set = .{ .symbols = symbols_value };
                self.registration = try self.features.document_symbol_provider.register(
                    .{ .language = "*" },
                    self.symbol_set.interface(),
                );
            }

            fn deinit(self: *Fixture) void {
                if (self.controller) |controller| {
                    controller.deinit();
                    self.controller = null;
                }
                if (self.registration) |registration| registration.dispose();
                if (self.view) |view| view.deinit();
                self.editor.deinit();
                self.allocator.destroy(self.editor);
                self.features.deinit();
            }

            fn createView(self: *Fixture) !void {
                self.view = try View.init(self.allocator, self.editor);
                self.host = self.view.?.stickyScrollHost();
                self.controller = try StickyScrollController.init(
                    self.allocator,
                    self.editor,
                    self.host.interface(),
                );
                self.host.attach(self.controller.?);
                try self.view.?.addOverlayWidget(self.controller.?.widget.interface());
            }

            fn updateProvider(self: *Fixture) !void {
                try self.controller.?.getStickyScrollCandidateProvider().update();
            }

            fn stateForTopLine(self: *Fixture, top: usize) !StickyScrollWidgetState {
                _ = self.editor.setTopViewLine(top);
                return self.controller.?.findScrollWidgetState();
            }
        };

        fn expectLines(state: StickyScrollWidgetState, expected: []const usize) !void {
            try testing.expectEqualSlices(usize, expected, state.start_line_numbers);
        }

        test "View: Sticky Scroll contribution, provider and widget survive pooled editor model replacement" {
            const a = testing.allocator;
            const Document = @import("../../../../browser/widget/codeEditor/codeEditorWidgetTerminal.zig").EditorDocument;
            const first = try Document.createFromText(a, testing.io, "first.txt", indented_text, null);
            defer first.release();
            const next = try Document.createFromText(a, testing.io, "next.txt", "single line", null);
            defer next.release();
            const editor = try editor_all.createViewFromDocument(first, 80, 8, .{});
            defer {
                editor.deinit();
                a.destroy(editor);
            }
            var retained: *StickyScrollController = undefined;
            var provider_identity: *@import("../../browser/stickyScrollProvider.zig").StickyLineCandidateProvider = undefined;
            {
                const view = try View.init(a, editor);
                defer view.deinit();
                var host = view.stickyScrollHost();
                retained = editor.getContribution(StickyScrollController) orelse return error.MissingStickyScroll;
                retained.bindHost(host.interface());
                defer retained.unbindHost();
                host.attach(retained);
                provider_identity = retained.getStickyScrollCandidateProvider();
                provider_identity.default_model = .indentation_model;
                try provider_identity.update();
                try testing.expect(provider_identity.getVersionId() != null);
            }
            try editor.setModel(null);
            try testing.expectEqual(retained, editor.getContribution(StickyScrollController).?);
            try testing.expect(provider_identity.getVersionId() == null);
            try testing.expect(retained.getStickyScrollWidgetState() == null);
            try editor.setModel(next);
            const view = try View.init(a, editor);
            defer view.deinit();
            var host = view.stickyScrollHost();
            const rebound = editor.getContribution(StickyScrollController) orelse return error.MissingStickyScroll;
            rebound.bindHost(host.interface());
            defer rebound.unbindHost();
            host.attach(rebound);
            try testing.expectEqual(retained, rebound);
            try testing.expectEqual(retained.widget, rebound.widget);
            try testing.expectEqual(provider_identity, rebound.getStickyScrollCandidateProvider());
            try provider_identity.update();
            try testing.expectEqual(next.model.getVersionId(), provider_identity.getVersionId().?);
            try testing.expectEqual(@as(usize, 0), rebound.getStickyScrollWidgetHeight());
        }

        test "Testing the function getCandidateStickyLinesIntersecting" {
            const allocator = testing.allocator;
            var plain_features = LanguageFeaturesService.init(allocator);
            defer plain_features.deinit();
            const io = std.testing.io;
            const editor = try editor_all.createFromText(allocator, io, text, "test.txt", 80, 20);
            defer {
                editor.deinit();
                allocator.destroy(editor);
            }
            editor.attachLanguageServices(&plain_features, null, null);
            var symbol_set = TestSymbols{ .symbols = &symbols };
            const registration = try plain_features.document_symbol_provider.register(.{ .language = "*" }, symbol_set.interface());
            defer registration.dispose();

            const provider = try allocator.create(StickyLineCandidateProvider);
            provider.* = StickyLineCandidateProvider.init(allocator, editor);
            defer {
                provider.dispose();
                allocator.destroy(provider);
            }
            try provider.update();

            const first = try provider.getCandidateStickyLinesIntersecting(allocator, StickyRange.init(1, 4));
            defer allocator.free(first);
            try testing.expectEqual(@as(usize, 1), first.len);
            try testing.expectEqual(@as(usize, 1), first[0].start_line_number);
            try testing.expectEqual(@as(usize, 2), first[0].end_line_number);
            try testing.expectEqual(@as(usize, 0), first[0].top);
            try testing.expectEqual(@as(usize, 1), first[0].height);

            const second = try provider.getCandidateStickyLinesIntersecting(allocator, StickyRange.init(8, 10));
            defer allocator.free(second);
            try testing.expectEqual(@as(usize, 2), second.len);
            try testing.expectEqual(@as(usize, 7), second[0].start_line_number);
            try testing.expectEqual(@as(usize, 11), second[0].end_line_number);
            try testing.expectEqual(@as(usize, 0), second[0].top);
            try testing.expectEqual(@as(usize, 9), second[1].start_line_number);
            try testing.expectEqual(@as(usize, 11), second[1].end_line_number);
            try testing.expectEqual(@as(usize, 1), second[1].top);

            const third = try provider.getCandidateStickyLinesIntersecting(allocator, StickyRange.init(10, 13));
            defer allocator.free(third);
            try testing.expectEqual(@as(usize, 2), third.len);
            try testing.expectEqual(@as(usize, 7), third[0].start_line_number);
            try testing.expectEqual(@as(usize, 9), third[1].start_line_number);
        }

        const TestFolds = struct {
            ranges: []const languages.FoldingRange,
            calls: usize = 0,

            fn provide(context: *anyopaque, allocator: std.mem.Allocator, _: ITextModel, _: CancellationToken) anyerror!?[]const languages.FoldingRange {
                _ = allocator;
                const self: *TestFolds = @ptrCast(@alignCast(context));
                self.calls += 1;
                return @constCast(self.ranges);
            }

            fn interface(self: *TestFolds) languages.FoldingRangeProvider {
                return .{
                    .context = self,
                    .provide_folding_ranges = provide,
                };
            }
        };

        const TestAsyncFolds = struct {
            callback: ?languages.FoldingRangesCallback = null,

            fn provide(_: *anyopaque, _: std.mem.Allocator, _: ITextModel, _: CancellationToken) anyerror!?[]const languages.FoldingRange {
                return null;
            }

            fn request(context: *anyopaque, _: std.mem.Allocator, _: ITextModel, callback: languages.FoldingRangesCallback) anyerror!@import("../../../../../base/common/lifecycle.zig").IDisposable {
                const self: *TestAsyncFolds = @ptrCast(@alignCast(context));
                self.callback = callback;
                return .none;
            }

            fn interface(self: *TestAsyncFolds) languages.FoldingRangeProvider {
                return .{
                    .context = self,
                    .provide_folding_ranges = provide,
                    .request_folding_ranges = request,
                };
            }
        };

        const flat_text =
            \\alpha
            \\beta
            \\gamma
            \\delta
            \\
            \\
            \\
            \\
            \\
            \\
            \\
            \\
        ;

        fn switchToFoldingProvider(
            features: *LanguageFeaturesService,
            editor: *Editor,
            ranges: []const languages.FoldingRange,
            folds: *TestFolds,
        ) !@import("../../../../../base/common/lifecycle.zig").IDisposable {
            folds.* = .{ .ranges = ranges };
            editor.attachLanguageServices(features, null, null);
            return features.folding_range_provider.register(.{ .language = "*" }, folds.interface());
        }

        test "sticky scroll uses syntax folding ranges when no document symbols exist" {
            const allocator = testing.allocator;
            var features = LanguageFeaturesService.init(allocator);
            defer features.deinit();
            const editor = try editor_all.createFromText(allocator, std.testing.io, flat_text, "test.md", 80, 20);
            defer {
                editor.deinit();
                allocator.destroy(editor);
            }
            var folds: TestFolds = undefined;
            const registration = try switchToFoldingProvider(&features, editor, &.{
                .{ .start = 1, .end = 3 },
            }, &folds);
            defer registration.dispose();

            const provider = try allocator.create(StickyLineCandidateProvider);
            provider.* = StickyLineCandidateProvider.init(allocator, editor);
            defer {
                provider.dispose();
                allocator.destroy(provider);
            }
            provider.default_model = .folding_provider_model;
            try provider.update();

            try testing.expect(provider.getVersionId() != null);
            const candidates = try provider.getCandidateStickyLinesIntersecting(allocator, StickyRange.init(2, 3));
            defer allocator.free(candidates);
            try testing.expectEqual(@as(usize, 1), candidates.len);
            try testing.expectEqual(@as(usize, 1), candidates[0].start_line_number);
            try testing.expectEqual(@as(usize, 3), candidates[0].end_line_number);
        }

        test "sticky scroll stops at an empty syntax folding result instead of indentation" {
            const allocator = testing.allocator;
            var features = LanguageFeaturesService.init(allocator);
            defer features.deinit();
            const editor = try editor_all.createFromText(allocator, std.testing.io, indented_text ++ "\n\n\n\n", "test.txt", 80, 20);
            defer {
                editor.deinit();
                allocator.destroy(editor);
            }
            var folds: TestFolds = undefined;
            const registration = try switchToFoldingProvider(&features, editor, &.{}, &folds);
            defer registration.dispose();

            const provider = try allocator.create(StickyLineCandidateProvider);
            provider.* = StickyLineCandidateProvider.init(allocator, editor);
            defer {
                provider.dispose();
                allocator.destroy(provider);
            }
            provider.default_model = .folding_provider_model;
            try provider.update();

            // Valid empty result: a sticky model is published and the
            // indentation fallback is not consulted.
            try testing.expect(provider.getVersionId() != null);
            const candidates = try provider.getCandidateStickyLinesIntersecting(allocator, StickyRange.init(2, 4));
            defer allocator.free(candidates);
            try testing.expectEqual(@as(usize, 0), candidates.len);
        }

        test "sticky scroll falls back to indentation when syntax folding sends no result" {
            const allocator = testing.allocator;
            var features = LanguageFeaturesService.init(allocator);
            defer features.deinit();
            const editor = try editor_all.createFromText(allocator, std.testing.io, indented_text ++ "\n\n\n\n", "test.txt", 80, 20);
            defer {
                editor.deinit();
                allocator.destroy(editor);
            }
            editor.attachLanguageServices(&features, null, null);
            var folds = TestAsyncFolds{};
            const registration = try features.folding_range_provider.register(.{ .language = "*" }, folds.interface());
            defer registration.dispose();

            const provider = try allocator.create(StickyLineCandidateProvider);
            provider.* = StickyLineCandidateProvider.init(allocator, editor);
            defer {
                provider.dispose();
                allocator.destroy(provider);
            }
            provider.default_model = .folding_provider_model;
            try provider.update();
            try testing.expect(provider.getVersionId() == null);
            try testing.expect(folds.callback != null);
            folds.callback.?.complete(folds.callback.?.context, null);

            try testing.expect(provider.getVersionId() != null);
            const candidates = try provider.getCandidateStickyLinesIntersecting(allocator, StickyRange.init(3, 4));
            defer allocator.free(candidates);
            try testing.expect(candidates.len > 0);
        }

        test "sticky scroll does not query outline providers when the default model is folding" {
            const allocator = testing.allocator;
            var features = LanguageFeaturesService.init(allocator);
            defer features.deinit();
            const editor = try editor_all.createFromText(allocator, std.testing.io, flat_text, "test.md", 80, 20);
            defer {
                editor.deinit();
                allocator.destroy(editor);
            }
            editor.attachLanguageServices(&features, null, null);
            const empty_symbols_local = [_]languages.DocumentSymbol{};
            var symbol_set = TestSymbols{ .symbols = &empty_symbols_local };
            const symbols_registration = try features.document_symbol_provider.register(.{ .language = "*" }, symbol_set.interface());
            defer symbols_registration.dispose();
            var folds: TestFolds = undefined;
            folds = .{ .ranges = &.{.{ .start = 1, .end = 3 }} };
            const folds_registration = try features.folding_range_provider.register(.{ .language = "*" }, folds.interface());
            defer folds_registration.dispose();

            const provider = try allocator.create(StickyLineCandidateProvider);
            provider.* = StickyLineCandidateProvider.init(allocator, editor);
            defer {
                provider.dispose();
                allocator.destroy(provider);
            }
            provider.default_model = .folding_provider_model;
            try provider.update();

            try testing.expectEqual(@as(usize, 0), symbol_set.calls);
            try testing.expectEqual(@as(usize, 1), folds.calls);
            try testing.expect(provider.getVersionId() != null);
        }

        test "sticky scroll falls from an empty outline to syntax folding" {
            const allocator = testing.allocator;
            var features = LanguageFeaturesService.init(allocator);
            defer features.deinit();
            const editor = try editor_all.createFromText(allocator, std.testing.io, flat_text, "test.md", 80, 20);
            defer {
                editor.deinit();
                allocator.destroy(editor);
            }
            editor.attachLanguageServices(&features, null, null);
            const no_symbols = [_]languages.DocumentSymbol{};
            var symbol_set = TestSymbols{ .symbols = &no_symbols };
            const symbols_registration = try features.document_symbol_provider.register(.{ .language = "*" }, symbol_set.interface());
            defer symbols_registration.dispose();
            var folds: TestFolds = undefined;
            folds = .{ .ranges = &.{.{ .start = 1, .end = 3 }} };
            const folds_registration = try features.folding_range_provider.register(.{ .language = "*" }, folds.interface());
            defer folds_registration.dispose();

            const provider = try allocator.create(StickyLineCandidateProvider);
            provider.* = StickyLineCandidateProvider.init(allocator, editor);
            defer {
                provider.dispose();
                allocator.destroy(provider);
            }
            provider.default_model = .outline_model;
            try provider.update();

            try testing.expectEqual(@as(usize, 1), symbol_set.calls);
            try testing.expectEqual(@as(usize, 1), folds.calls);
            const candidates = try provider.getCandidateStickyLinesIntersecting(allocator, StickyRange.init(2, 3));
            defer allocator.free(candidates);
            try testing.expectEqual(@as(usize, 1), candidates.len);
            try testing.expectEqual(@as(usize, 1), candidates[0].start_line_number);
        }

        test "sticky controller refreshes when a syntax folding provider is registered" {
            const allocator = testing.allocator;
            var fixture: Fixture = undefined;
            try fixture.init(allocator, flat_text, &empty_symbols);
            defer fixture.deinit();
            try fixture.createView();

            _ = fixture.controller.?.onTick(std.math.maxInt(i64));
            var empty_state = try fixture.stateForTopLine(2);
            defer empty_state.deinit();
            try expectLines(empty_state, &.{});

            var folds = TestFolds{ .ranges = &.{.{ .start = 1, .end = 3 }} };
            const registration = try fixture.features.folding_range_provider.register(
                .{ .language = "*" },
                folds.interface(),
            );
            defer registration.dispose();

            _ = fixture.controller.?.onTick(std.math.maxInt(i64));
            var folded_state = try fixture.stateForTopLine(2);
            defer folded_state.deinit();
            try expectLines(folded_state, &.{1});
        }

        test "sticky controller detaches folding provider listeners before emitter disposal" {
            const allocator = testing.allocator;
            var fixture: Fixture = undefined;
            try fixture.init(allocator, flat_text, &empty_symbols);
            defer fixture.deinit();
            try fixture.createView();

            const changed = try allocator.create(Emitter(void));
            changed.* = Emitter(void).init(allocator);
            var changed_owned = true;
            defer if (changed_owned) {
                changed.deinit();
                allocator.destroy(changed);
            };

            var folds = TestFolds{ .ranges = &.{.{ .start = 1, .end = 3 }} };
            var provider = folds.interface();
            provider.on_did_change = changed;
            const registration = try fixture.features.folding_range_provider.register(
                .{ .language = "*" },
                provider,
            );
            var registered = true;
            defer if (registered) registration.dispose();

            _ = fixture.controller.?.onTick(std.math.maxInt(i64));
            try testing.expectEqual(@as(usize, 1), fixture.controller.?.provider.fold_provider_listeners.items.len);

            registration.dispose();
            registered = false;
            changed.deinit();
            allocator.destroy(changed);
            changed_owned = false;

            try testing.expectEqual(@as(usize, 0), fixture.controller.?.provider.fold_provider_listeners.items.len);
        }

        test "issue #157180: Render the correct line corresponding to the scope definition" {
            const allocator = testing.allocator;
            var fixture: Fixture = undefined;
            try fixture.init(allocator, scrollable_text, &symbols);
            defer fixture.deinit();
            try fixture.createView();
            try fixture.updateProvider();

            var state = try fixture.stateForTopLine(1);
            defer state.deinit();
            try expectLines(state, &.{});

            var state_2 = try fixture.stateForTopLine(2);
            defer state_2.deinit();
            try expectLines(state_2, &.{1});

            var state_5 = try fixture.stateForTopLine(5);
            defer state_5.deinit();
            try expectLines(state_5, &.{});

            _ = fixture.editor.setTopViewLine(9);
            var state_9 = try fixture.stateForTopLine(9);
            defer state_9.deinit();
            try expectLines(state_9, &.{ 7, 9 });

            var state_10 = try fixture.stateForTopLine(10);
            defer state_10.deinit();
            try expectLines(state_10, &.{ 7, 9 });

            var state_11 = try fixture.stateForTopLine(11);
            defer state_11.deinit();
            try expectLines(state_11, &.{7});
        }

        test "issue #156268: Do not reveal sticky lines when they are in a folded region" {
            const allocator = testing.allocator;
            var fixture: Fixture = undefined;
            try fixture.init(allocator, scrollable_text, &symbols);
            defer fixture.deinit();
            try fixture.createView();
            try fixture.updateProvider();

            try fixture.editor.setHiddenAreas(&[_]Range{
                Range.init(2, 1, 2, 1),
                Range.init(10, 1, 11, 1),
            });

            var state_1 = try fixture.stateForTopLine(1);
            defer state_1.deinit();
            try expectLines(state_1, &.{});

            var state_2 = try fixture.stateForTopLine(2);
            defer state_2.deinit();
            try expectLines(state_2, &.{});

            var state_7 = try fixture.stateForTopLine(7);
            defer state_7.deinit();
            try expectLines(state_7, &.{7});

            var state_8 = try fixture.stateForTopLine(8);
            defer state_8.deinit();
            try expectLines(state_8, &.{7});

            var state_11 = try fixture.stateForTopLine(11);
            defer state_11.deinit();
            try expectLines(state_11, &.{});
        }

        test "issue #159271: render the correct widget state when the child scope starts on the same line as the parent scope" {
            const allocator = testing.allocator;
            var fixture: Fixture = undefined;
            try fixture.init(allocator, text_with_scopes_with_same_starting_lines ++ "\n\n\n\n\n\n\n\n\n\n", &symbols_same_start);
            defer fixture.deinit();
            try fixture.createView();
            try fixture.updateProvider();

            var state_1 = try fixture.stateForTopLine(1);
            defer state_1.deinit();
            try expectLines(state_1, &.{});

            var state_2 = try fixture.stateForTopLine(2);
            defer state_2.deinit();
            try expectLines(state_2, &.{ 1, 2 });

            var state_3 = try fixture.stateForTopLine(3);
            defer state_3.deinit();
            try expectLines(state_3, &.{1});

            var state_4 = try fixture.stateForTopLine(4);
            defer state_4.deinit();
            try expectLines(state_4, &.{1});

            var state_5 = try fixture.stateForTopLine(5);
            defer state_5.deinit();
            try expectLines(state_5, &.{});
        }

        test "sticky widget paints header rows above the scrolled text" {
            const allocator = testing.allocator;
            var fixture: Fixture = undefined;
            try fixture.init(allocator, scrollable_text, &symbols);
            defer fixture.deinit();
            try fixture.createView();
            try fixture.updateProvider();
            _ = fixture.editor.setTopViewLine(9);
            try fixture.view.?.refresh();
            try fixture.view.?.surface.paintFrame();

            const window = &fixture.view.?.surface;
            const row0 = try window.grid().rowText(allocator, 0);
            defer allocator.free(row0);
            const row1 = try window.grid().rowText(allocator, 1);
            defer allocator.free(row1);
            const row2 = try window.grid().rowText(allocator, 2);
            defer allocator.free(row2);

            try testing.expect(std.mem.indexOf(u8, row0, "class TestClass") != null);
            try testing.expect(std.mem.indexOf(u8, row1, "functionOfClass") != null);
            try testing.expect(std.mem.indexOf(u8, row2, "functionOfClass") == null);
            try testing.expect(std.mem.indexOf(u8, row0, "7") != null);
        }

        test "sticky widget click reveals the scope line and shift-click the scope end" {
            const allocator = testing.allocator;
            var fixture: Fixture = undefined;
            try fixture.init(allocator, scrollable_text, &symbols);
            defer fixture.deinit();
            try fixture.createView();
            try fixture.updateProvider();
            _ = fixture.editor.setTopViewLine(9);
            try fixture.view.?.refresh();
            try fixture.view.?.paint();

            var down = ui.MouseEvent{ .kind = .down, .x = 10, .y = 0, .button = .left };
            _ = try fixture.view.?.dispatchMouse(&down);
            try testing.expectEqual(@as(usize, 1), fixture.editor.modelCursorPosition().lineNumber);
            down.kind = .up;
            _ = try fixture.view.?.dispatchMouse(&down);
            try testing.expectEqual(@as(usize, 7), fixture.editor.modelCursorPosition().lineNumber);
            _ = fixture.editor.setTopViewLine(9);
            try fixture.view.?.refresh();
            try fixture.view.?.paint();

            var shift_down = ui.MouseEvent{
                .kind = .down,
                .x = 10,
                .y = 0,
                .button = .left,
                .mods = .{ .shift = true },
            };
            _ = try fixture.view.?.dispatchMouse(&shift_down);
            shift_down.kind = .up;
            _ = try fixture.view.?.dispatchMouse(&shift_down);
            try testing.expectEqual(@as(usize, 12), fixture.editor.modelCursorPosition().lineNumber);
        }

        test "sticky scroll retains unchanged rows and root across renders" {
            const allocator = testing.allocator;
            var fixture: Fixture = undefined;
            try fixture.init(allocator, scrollable_text, &symbols);
            defer fixture.deinit();
            try fixture.createView();
            try fixture.updateProvider();
            _ = fixture.editor.setTopViewLine(9);
            try fixture.view.?.refresh();
            try fixture.view.?.paint();
            const widget = fixture.controller.?.widget;
            const root = widget.root_node.?;
            const first = widget.rendered_rows.items[0].node;
            try fixture.view.?.refresh();
            try fixture.view.?.paint();
            try testing.expectEqual(root, widget.root_node.?);
            try testing.expectEqual(first, widget.rendered_rows.items[0].node);
            _ = fixture.editor.setTopViewLine(10);
            try fixture.view.?.refresh();
            try fixture.view.?.paint();
            try testing.expectEqual(root, widget.root_node.?);
            try testing.expectEqual(first, widget.rendered_rows.items[0].node);
        }

        test "sticky header navigation followed by content clicks preserves the visible viewport" {
            const allocator = testing.allocator;
            var fixture: Fixture = undefined;
            try fixture.init(allocator, scrollable_text, &symbols);
            defer fixture.deinit();
            try fixture.createView();
            try fixture.updateProvider();
            const view = fixture.view.?;

            // Repeatedly reveal either nested sticky header, then click each
            // uncovered row without moving the viewport.
            for (0..2) |header| {
                _ = fixture.editor.setTopViewLine(9);
                try view.refresh();
                try view.paint();
                const expected = fixture.controller.?.widget.getLineNumberAt(header).?;
                var down = ui.MouseEvent{ .kind = .down, .x = 10, .y = header, .button = .left };
                _ = try view.dispatchMouse(&down);
                var up = ui.MouseEvent{ .kind = .up, .x = 10, .y = header, .button = .left };
                _ = try view.dispatchMouse(&up);
                try view.paint();
                try testing.expectEqual(expected, fixture.editor.modelCursorPosition().lineNumber);
                const scroll_top = fixture.editor.scrollTop();
                const cursor_row = view.visibleRowOf(Position.init(expected, 1)).?;
                try testing.expect(cursor_row >= fixture.controller.?.getStickyScrollWidgetHeight());
                const first = fixture.controller.?.getStickyScrollWidgetHeight();
                for (first..fixture.editor.textHeight()) |row| {
                    const line = fixture.editor.viewLineAtViewportRow(row) orelse continue;
                    const model_line = fixture.editor.modelLineNumber(line);
                    down = .{ .kind = .down, .x = 10, .y = row, .button = .left };
                    _ = try view.dispatchMouse(&down);
                    up = .{ .kind = .up, .x = 10, .y = row, .button = .left };
                    _ = try view.dispatchMouse(&up);
                    try view.paint();
                    try testing.expectEqual(model_line, fixture.editor.modelCursorPosition().lineNumber);
                    try testing.expectEqual(scroll_top, fixture.editor.scrollTop());
                }
            }
        }

        test "sticky navigation in mounted editor preserves scroll on content click" {
            const allocator = testing.allocator;
            var surface = try ui.Window.init(allocator, .{ .cols = 100, .rows = 20 });
            defer surface.deinit();
            const doc = surface.document();
            try @import("../../../../browser/editorCss.zig").register(doc);
            const root = try doc.createElement(.div);
            doc.setRoot(root);
            const pane = try doc.createElement(.div);
            try pane.setStyle(.{
                .position = .absolute,
                .left = .{ .cells = 12 },
                .top = .{ .cells = 3 },
                .width = .{ .cells = 80 },
                .height = .{ .cells = 12 },
            });
            _ = try root.appendChild(pane);

            var fixture: Fixture = undefined;
            try fixture.init(allocator, scrollable_text, &symbols);
            defer fixture.deinit();
            try fixture.createView();
            try fixture.updateProvider();
            const view = fixture.view.?;
            try view.mountInto(pane, 12, 3, 0);
            for (0..2) |header| {
                _ = fixture.editor.setTopViewLine(9);
                try view.refresh();
                try surface.paintFrame();
                const expected = fixture.controller.?.widget.getLineNumberAt(header).?;
                var down = ui.MouseEvent{ .kind = .down, .x = 10, .y = header, .button = .left };
                _ = try view.dispatchMouse(&down);
                var up = ui.MouseEvent{ .kind = .up, .x = 10, .y = header, .button = .left };
                _ = try view.dispatchMouse(&up);
                try view.paint();
                try surface.paintFrame();
                try testing.expectEqual(expected, fixture.editor.modelCursorPosition().lineNumber);
                const scroll_top = fixture.editor.scrollTop();
                const first = fixture.controller.?.getStickyScrollWidgetHeight();
                for (first..fixture.editor.textHeight()) |row| {
                    const line = fixture.editor.viewLineAtViewportRow(row) orelse continue;
                    const model_line = fixture.editor.modelLineNumber(line);
                    down = .{ .kind = .down, .x = 10, .y = row, .button = .left };
                    _ = try view.dispatchMouse(&down);
                    up = .{ .kind = .up, .x = 10, .y = row, .button = .left };
                    _ = try view.dispatchMouse(&up);
                    try view.paint();
                    try surface.paintFrame();
                    try testing.expectEqual(model_line, fixture.editor.modelCursorPosition().lineNumber);
                    try testing.expectEqual(scroll_top, fixture.editor.scrollTop());
                }
            }
        }

        test "sticky scroll survives an unchanged editor layout before a mouse click" {
            const allocator = testing.allocator;
            var fixture: Fixture = undefined;
            try fixture.init(allocator, scrollable_text, &symbols);
            defer fixture.deinit();
            try fixture.createView();
            try fixture.updateProvider();
            const editor = fixture.editor;
            const view = fixture.view.?;

            // Wheel scrolling can leave the caret on line one. A repeated
            // CodeEditorWidget.layout at the same size must not reveal it.
            _ = editor.setTopViewLine(9);
            try view.refresh();
            try view.paint();
            try testing.expectEqual(@as(usize, 1), editor.modelCursorPosition().lineNumber);
            const scroll_top = editor.scrollTop();
            editor.setViewport(editor.screen_width, editor.screen_height);
            try testing.expectEqual(scroll_top, editor.scrollTop());

            // Click the rendered sticky line, not the old caret's line.
            var down = ui.MouseEvent{ .kind = .down, .x = 10, .y = 0, .button = .left };
            _ = try view.dispatchMouse(&down);
            var up = ui.MouseEvent{ .kind = .up, .x = 10, .y = 0, .button = .left };
            _ = try view.dispatchMouse(&up);
            try testing.expectEqual(@as(usize, 7), editor.modelCursorPosition().lineNumber);

            _ = editor.setTopViewLine(12);
            try view.refresh();
            try view.paint();
            const clicked_row: usize = 3;
            const clicked_line = editor.modelLineNumber(editor.viewLineAtViewportRow(clicked_row).?);
            const before_content_click = editor.scrollTop();
            editor.setViewport(editor.screen_width, editor.screen_height);
            down = .{ .kind = .down, .x = 10, .y = clicked_row, .button = .left };
            _ = try view.dispatchMouse(&down);
            up = .{ .kind = .up, .x = 10, .y = clicked_row, .button = .left };
            _ = try view.dispatchMouse(&up);
            try testing.expectEqual(clicked_line, editor.modelCursorPosition().lineNumber);
            try testing.expectEqual(before_content_click, editor.scrollTop());
        }

        test "sticky fold glyph toggles the indentation folding region" {
            const allocator = testing.allocator;
            var fixture: Fixture = undefined;
            try fixture.init(allocator, indented_text, &empty_symbols);
            defer fixture.deinit();
            try fixture.createView();
            try fixture.updateProvider();
            fixture.editor.refreshFoldingIfDirty();
            _ = fixture.editor.setTopViewLine(3);
            try fixture.view.?.refresh();
            try fixture.view.?.paint();

            const fold_column = fixture.editor.foldCellColumn();
            var down = ui.MouseEvent{
                .kind = .down,
                .x = fold_column,
                .y = 0,
                .button = .left,
            };
            _ = try fixture.view.?.dispatchMouse(&down);
            down.kind = .up;
            _ = try fixture.view.?.dispatchMouse(&down);
            try testing.expectEqual(
                @import("../../../folding/browser/folding.zig").FoldState.collapsed,
                fixture.editor.foldStateAtModelLine(1),
            );
        }

        test "sticky configuration disable and enable clears and restores the overlay" {
            const allocator = testing.allocator;
            var fixture: Fixture = undefined;
            try fixture.init(allocator, scrollable_text, &symbols);
            defer fixture.deinit();
            try fixture.createView();
            try fixture.updateProvider();
            _ = fixture.editor.setTopViewLine(9);
            try fixture.view.?.refresh();

            var options = fixture.view.?.terminal_view_host.options.get(.stickyScroll);
            options.enabled = false;
            fixture.view.?.terminal_view_host.options.set(.stickyScroll, options);
            fixture.controller.?.onConfigurationChanged();
            try testing.expectEqual(@as(usize, 0), fixture.controller.?.getStickyScrollWidgetHeight());

            options.enabled = true;
            fixture.view.?.terminal_view_host.options.set(.stickyScroll, options);
            fixture.controller.?.onConfigurationChanged();
            _ = fixture.controller.?.onTick(std.math.maxInt(i64));
            try testing.expectEqual(@as(usize, 2), fixture.controller.?.getStickyScrollWidgetHeight());
        }

        test "sticky widget takes focus and handles row navigation keys" {
            const allocator = testing.allocator;
            var fixture: Fixture = undefined;
            try fixture.init(allocator, scrollable_text, &symbols);
            defer fixture.deinit();
            try fixture.createView();
            try fixture.updateProvider();
            _ = fixture.editor.setTopViewLine(9);
            try fixture.view.?.refresh();

            fixture.controller.?.focus();
            try fixture.view.?.refresh();
            try testing.expect(fixture.controller.?.isFocused());
            try testing.expect(!fixture.view.?.hasEditorFocus());

            var up = ui.KeyEvent{ .key = .up };
            try testing.expect(fixture.view.?.dispatchKey(&up));
            try testing.expectEqual(@as(?usize, 0), fixture.controller.?.widget.focused_index);

            fixture.controller.?.focusPrevious();
            try testing.expectEqual(@as(?usize, 0), fixture.controller.?.widget.focused_index);
            fixture.controller.?.focusNext();
            try testing.expectEqual(@as(?usize, 1), fixture.controller.?.widget.focused_index);

            var escape = ui.KeyEvent{ .key = .escape };
            try testing.expect(fixture.view.?.dispatchKey(&escape));
            try testing.expect(!fixture.controller.?.isFocused());
            try testing.expectEqual(null, fixture.controller.?.widget.focused_index);
        }

        test "sticky widget state exposes displayed line numbers and caps height" {
            const allocator = testing.allocator;
            var state = try StickyScrollWidgetState.init(allocator, &.{ 3, 5 }, &.{ 8, 9 }, 0, 1);
            defer state.deinit();
            try testing.expectEqualSlices(usize, &.{ 3, 5 }, state.start_line_numbers);
            try testing.expectEqualSlices(usize, &.{ 8, 9 }, state.end_line_numbers);
            try testing.expectEqual(@as(?usize, 1), state.show_end_for_line);
        }

        const code_web_symbols = [_]languages.DocumentSymbol{
            .{
                .name = "directoryExists",
                .kind = 0,
                .range = Range.init(106, 1, 112, 1),
                .selection_range = Range.init(106, 1, 106, 1),
            },
            .{
                .name = "downloadPlaygroundFile",
                .kind = 0,
                .range = Range.init(115, 1, 129, 1),
                .selection_range = Range.init(115, 1, 115, 1),
            },
            .{
                .name = "ensureWebDevExtensions",
                .kind = 0,
                .range = Range.init(131, 1, 180, 1),
                .selection_range = Range.init(131, 1, 131, 1),
            },
        };

        test "outline symbols keep the scope above the viewport sticky" {
            const allocator = testing.allocator;
            const io = std.testing.io;
            const source = std.Io.Dir.cwd().readFileAlloc(
                io,
                "vscode/scripts/code-web.js",
                allocator,
                .limited(1024 * 1024),
            ) catch return error.SkipZigTest;
            defer allocator.free(source);
            var fixture: Fixture = undefined;
            try fixture.init(allocator, source, &code_web_symbols);
            defer fixture.deinit();
            try fixture.createView();
            try fixture.updateProvider();
            const top_view_line = fixture.editor.viewPositionOfModelPosition(Position.init(120, 1)).lineNumber;
            _ = fixture.editor.setTopViewLine(top_view_line);
            var state = try fixture.controller.?.findScrollWidgetState();
            defer state.deinit();
            try testing.expectEqualSlices(usize, &.{115}, state.start_line_numbers);
        }

        test "real JavaScript file produces sticky scopes from indentation" {
            const allocator = testing.allocator;
            const io = std.testing.io;
            const source = std.Io.Dir.cwd().readFileAlloc(
                io,
                "vscode/scripts/code-web.js",
                allocator,
                .limited(1024 * 1024),
            ) catch return error.SkipZigTest;
            defer allocator.free(source);
            const editor = try editor_all.createFromText(allocator, io, source, "test.js", 120, 40);
            defer {
                editor.deinit();
                allocator.destroy(editor);
            }
            const view = try View.init(allocator, editor);
            defer view.deinit();
            var host = view.stickyScrollHost();
            const controller = try StickyScrollController.init(allocator, editor, host.interface());
            defer controller.deinit();
            host.attach(controller);
            try view.addOverlayWidget(controller.widget.interface());
            try controller.getStickyScrollCandidateProvider().update();
            _ = editor.setTopViewLine(120);
            var state120 = try controller.findScrollWidgetState();
            defer state120.deinit();
            try testing.expect(std.mem.indexOfScalar(usize, state120.start_line_numbers, 115) != null);
            _ = editor.setTopViewLine(135);
            try view.refresh();
            try view.surface.paintFrame();
            try testing.expect(controller.getStickyScrollWidgetHeight() > 0);
            const row0 = try view.surface.grid().rowText(allocator, 0);
            defer allocator.free(row0);
            try testing.expect(std.mem.indexOf(u8, row0, "async function ensureWebDevExtensions") != null);
        }
    };
}

const std = @import("std");
const Io = std.Io;

pub fn MountedTests(comptime Desktop: type, comptime createView: anytype, comptime native: type, comptime window_fixture: type) type {
    const TestWindow = window_fixture.TestWindow(Desktop.TerminalWorkbench, createView);
    const renderFrame = Desktop.renderFrame;
    const frameText = native.frameText;
    const seedFile = window_fixture.seedFile;
    return struct {
        test "Workbench: sticky scroll paints scope headers" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();

            var source: std.ArrayList(u8) = .empty;
            defer source.deinit(allocator);
            try source.appendSlice(allocator, "async function stickyScope() {\n");
            var line_buffer: [64]u8 = undefined;
            for (0..30) |index| {
                const line = try std.fmt.bufPrint(&line_buffer, "\tconst value{d} = {d};\n", .{ index, index });
                try source.appendSlice(allocator, line);
            }
            try source.appendSlice(allocator, "}\n");

            const path = try seedFile(allocator, io, &tmp, "sticky.js", source.items);
            defer allocator.free(path);

            const workbench_window = try TestWindow.init(allocator, io, &.{path}, 80, 12);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();
            const tab = workbench.activeTab().?;
            try tab.ensureControllers();
            if (tab.controllers) |controllers| {
                const sticky = controllers.editor.getContribution(@import("../../browser/stickyScrollController.zig").StickyScrollController).?;
                _ = sticky.onTick(std.math.maxInt(i64));
            }
            _ = tab.editor.setTopViewLine(5);

            var out: std.Io.Writer.Allocating = .init(allocator);
            defer out.deinit();
            try renderFrame(workbench, &out.writer);
            const text = try frameText(allocator, workbench.ui_window.grid());
            defer allocator.free(text);
            try std.testing.expect(std.mem.indexOf(u8, text, "async function stickyScope") != null);
        }
    };
}
