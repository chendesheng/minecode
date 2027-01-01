//! Layer test root: vs/editor (common, browser and contrib).
//!
//! Registered by `zig build test`, `zig build test-editor` and
//! `zig build check-tests`. `src/tests.zig` re-exports every layer root for the
//! benchmarks that still need one monolithic test binary.

comptime {
    _ = @import("./vs/editor/contrib/colorPicker/test/browser/defaultDocumentColorProvider.test.zig");
    _ = @import("./vs/editor/contrib/colorPicker/test/browser/colorPickerPointerMonitor.test.zig");
    _ = @import("./vs/editor/contrib/colorPicker/test/browser/colorDetector.test.zig");
    _ = @import("./vs/editor/contrib/linkedEditing/test/browser/linkedEditing.test.zig");
    _ = @import("./vs/editor/contrib/symbolIcons/browser/symbolIcons.zig");
    _ = @import("./vs/editor/test/browser/services/decorationRenderOptions.test.zig");
    _ = @import("./vs/editor/test/browser/services/openerService.test.zig");
    _ = @import("./vs/editor/test/browser/defaultKeybindings.test.zig");
    _ = @import("./vs/editor/test/common/services/modelService.test.zig");
    _ = @import("./vs/editor/common/model/fixedArray.zig");
    _ = @import("./vs/editor/common/services/semanticTokensDto.zig");
    _ = @import("./vs/editor/test/common/services/semanticTokensProviderStyling.test.zig");
    _ = @import("./vs/editor/contrib/semanticTokens/test/browser/getSemanticTokens.test.zig");
    _ = @import("./vs/editor/contrib/semanticTokens/test/browser/documentSemanticTokens.test.zig");
    _ = @import("./vs/editor/common/services/textModelSync/textModelSync.protocol.zig");
    _ = @import("./vs/editor/common/services/findSectionHeaders.zig");
    _ = @import("./vs/editor/common/model/bracketPairsTextModelPart/fixBrackets.zig");
    _ = @import("./vs/editor/common/model/bracketPairsTextModelPart/bracketTextObjects.zig");
    _ = @import("./vs/editor/common/services/completionsEnablement.zig");
    _ = @import("./vs/editor/common/services/languageFeatureDebounce.zig");
    _ = @import("./vs/editor/common/services/languageService.zig");
    _ = @import("./vs/editor/common/services/languagesAssociations.zig");
    _ = @import("./vs/editor/test/common/services/languageService.test.zig");
    _ = @import("./vs/editor/common/services/unicodeTextModelHighlighter.zig");
    _ = @import("./vs/editor/test/common/services/unicodeTextModelHighlighter.test.zig");
    _ = @import("./vs/editor/common/standalone/standaloneEnums.zig");
    _ = @import("./vs/editor/common/model/editStack.zig");
    _ = @import("./vs/editor/common/encodedTokenAttributes.zig");
    _ = @import("./vs/editor/common/model/indentationGuesser.zig");
    _ = @import("./vs/editor/common/model/intervalTree.zig");
    _ = @import("./vs/editor/test/common/model/intervalTree.test.zig");
    _ = @import("./vs/editor/common/model/prefixSumComputer.zig");
    _ = @import("./vs/editor/common/model/textModelPart.zig");
}
comptime {
    _ = @import("./vs/editor/common/inputMode.zig");
    _ = @import("./vs/editor/common/viewLayout/linePart.zig");
    _ = @import("./vs/editor/common/config/editorConfigurationSchema.zig");
    _ = @import("./vs/editor/common/model/decorationProvider.zig");
    _ = @import("./vs/editor/common/model.zig");
    _ = @import("./vs/editor/common/model/pieceTreeTextBuffer/pieceTreeBase.zig");
    _ = @import("./vs/editor/common/model/pieceTreeTextBuffer/pieceTreeTextBufferBuilder.zig");
    _ = @import("./vs/editor/common/model/pieceTreeTextBuffer/pieceTreeTextBuffer.zig");
    _ = @import("./vs/editor/common/model/pieceTreeTextBuffer/rbTreeBase.zig");
    _ = @import("./vs/editor/common/model/textModel.zig");
    _ = @import("./vs/editor/common/textModelEvents.zig");
    _ = @import("./vs/editor/common/model/textModelSearch.zig");
    _ = @import("./vs/editor/common/model/textModelTokens.zig");
    _ = @import("./vs/editor/common/model/tokens/abstractSyntaxTokenBackend.zig");
    _ = @import("./vs/editor/common/model/tokens/tokenizerSyntaxTokenBackend.zig");
    _ = @import("./vs/editor/common/model/tokens/tokenizationTextModelPart.zig");
    _ = @import("./vs/editor/common/model/tokens/test/browser/tokenizationUndo.test.zig");
    _ = @import("./vs/editor/common/tokenizationRegistry.zig");
    _ = @import("./vs/editor/common/tokens/common.zig");
    _ = @import("./vs/editor/common/tokens/lineTokens.zig");
    _ = @import("./vs/editor/common/markdown/markdownDomRenderer.zig");
    _ = @import("./vs/editor/common/tokens/contiguousTokensStore.zig");
    _ = @import("./vs/editor/common/tokens/contiguousTokensEditing.zig");
    _ = @import("./vs/editor/common/tokens/sparseMultilineTokens.zig");
    _ = @import("./vs/editor/common/tokens/tokenWithTextArray.zig");
    _ = @import("./vs/editor/test/common/port/smokeTests.zig");
}
comptime {
    _ = @import("./vs/editor/test/common/model/tokensStore.test.zig");
    _ = @import("./vs/editor/test/common/model/editStack.test.zig");
    _ = @import("./vs/editor/test/common/model/textModelSearch.test.zig");
    _ = @import("./vs/editor/test/common/model/pieceTreeTextBuffer/pieceTreeTextBuffer.test.zig");
    _ = @import("./vs/editor/test/common/model/annotations.test.zig");
    _ = @import("./vs/editor/test/common/model/modelModesTests.zig");
    _ = @import("./vs/editor/test/common/model/textModelWithTokens.test.zig");
    _ = @import("./vs/editor/test/common/port/integrationTests.zig");
    _ = @import("./vs/editor/test/common/model/wordTests.zig");
    _ = @import("./vs/editor/test/common/model/tokens/tokenPrimitivesTests.zig");
    _ = @import("./vs/editor/test/common/model/bracketPairColorizer/bracketPairsTests.zig");
    _ = @import("./vs/editor/test/common/model/bracketPairColorizer/combineTextEditInfos.test.zig");
    _ = @import("./vs/editor/test/common/model/bracketPairColorizer/concat23Trees.test.zig");
    _ = @import("./vs/editor/test/common/model/bracketPairColorizer/tokenizer.test.zig");
    _ = @import("./vs/editor/test/common/model/bracketPairColorizer/brackets.test.zig");
    _ = @import("./vs/editor/test/common/model/bracketPairColorizer/length.test.zig");
    _ = @import("./vs/editor/test/common/model/bracketPairColorizer/smallImmutableSet.test.zig");
    _ = @import("./vs/editor/test/common/model/bracketPairColorizer/getBracketPairsInRange.test.zig");
    _ = @import("./vs/editor/test/common/model/bracketPairColorizer/beforeEditPositionMapper.test.zig");
    _ = @import("./vs/editor/test/common/model/bracketPairColorizer/astTests.zig");
    _ = @import("./vs/editor/standalone/browser/standaloneThemeService.zig");
    _ = @import("./vs/editor/test/common/languages/languageSupportTests.zig");
    _ = @import("./vs/editor/common/model/utils.zig");
    _ = @import("./vs/editor/common/cursor/cursorAtomicMoveOperations.zig");
    _ = @import("./vs/editor/common/cursorEvents.zig");
}
comptime {
    _ = @import("./vs/editor/common/cursorCommon.zig");
    _ = @import("./vs/editor/common/cursor/cursorColumnSelection.zig");
    _ = @import("./vs/editor/common/cursor/cursorContext.zig");
    _ = @import("./vs/editor/common/cursor/cursorMoveOperations.zig");
    _ = @import("./vs/editor/common/cursor/cursorWordOperations.zig");
    _ = @import("./vs/editor/common/cursor/oneCursor.zig");
    _ = @import("./vs/editor/common/cursor/cursorCollection.zig");
    _ = @import("./vs/editor/common/cursor/cursor.zig");
    _ = @import("./vs/editor/common/cursor/cursorDeleteOperations.zig");
    _ = @import("./vs/editor/common/cursor/cursorMoveCommands.zig");
    _ = @import("./vs/editor/common/cursor/cursorTypeOperations.zig");
    _ = @import("./vs/editor/common/cursor/cursorTypeEditOperations.zig");
    _ = @import("./vs/editor/test/common/cursor/cursorTests.zig");
    _ = @import("./vs/editor/common/viewModel/monospaceLineBreaksComputer.zig");
    _ = @import("./vs/editor/test/common/viewModel/monospaceLineBreaksComputer.test.zig");
    _ = @import("./vs/editor/common/viewModel/modelLineProjection.zig");
    _ = @import("./vs/editor/common/viewModel/viewModelLines.zig");
    _ = @import("./vs/editor/common/viewModel/glyphLanesModel.zig");
    _ = @import("./vs/editor/common/viewModel.zig");
    _ = @import("./vs/editor/common/viewLayout/lineHeights.zig");
    _ = @import("./vs/editor/common/viewLayout/linesLayout.zig");
    _ = @import("./vs/editor/common/viewLayout/viewLayout.zig");
    _ = @import("./vs/editor/common/viewLayout/viewLinesViewportData.zig");
    _ = @import("./vs/editor/common/viewModel/overviewZoneManager.zig");
    _ = @import("./vs/editor/browser/viewParts/overviewRuler/decorationsOverviewRuler.zig");
}
comptime {
    _ = @import("./vs/editor/common/viewModel/minimapTokensColorTracker.zig");
    _ = @import("./vs/editor/common/viewModel/viewModelDecorations.zig");
    _ = @import("./vs/editor/common/viewModel/viewModelImpl.zig");
    _ = @import("./vs/editor/common/viewModelEventDispatcher.zig");
    _ = @import("./vs/editor/browser/widget/codeEditor/codeEditorWidgetTerminal.zig");
    _ = @import("./vs/editor/browser/controller/mouseHandler.zig");
    _ = @import("./vs/editor/common/tokens/contiguousMultilineTokens.zig");
    _ = @import("./vs/editor/common/tokens/contiguousMultilineTokensBuilder.zig");
    _ = @import("./vs/editor/common/tokens/sparseTokensStore.zig");
    _ = @import("./vs/editor/common/editorCommon.zig");
    _ = @import("./vs/editor/common/viewEvents.zig");
    _ = @import("./vs/editor/common/viewEventHandler.zig");
    _ = @import("./vs/editor/common/config/editorZoom.zig");
    _ = @import("./vs/editor/common/config/fontInfo.zig");
    _ = @import("./vs/editor/common/editorTheme.zig");
    _ = @import("./vs/editor/common/textModelGuides.zig");
    _ = @import("./vs/editor/common/modelLineProjectionData.zig");
    _ = @import("./vs/editor/common/model/mirrorTextModel.zig");
    _ = @import("./vs/editor/common/viewLayout/lineDecorations.zig");
    _ = @import("./vs/editor/test/common/viewLayout/lineDecorations.test.zig");
    _ = @import("./vs/editor/common/viewModel/screenReaderSimpleModel.zig");
    _ = @import("./vs/editor/common/config/diffEditor.zig");
    _ = @import("./vs/editor/common/languages/linkComputer.zig");
}
comptime {
    _ = @import("./vs/editor/common/languages/supports/indentationLineProcessor.zig");
    _ = @import("./vs/editor/common/languages/autoIndent.zig");
    _ = @import("./vs/editor/common/languages/enterAction.zig");
    _ = @import("./vs/editor/common/languages/language.zig");
    _ = @import("./vs/editor/common/languages/modesRegistry.zig");
    _ = @import("./vs/editor/common/languages/textToHtmlTokenizer.zig");
    _ = @import("./vs/editor/common/languages/nullTokenize.zig");
    _ = @import("./vs/editor/common/languages/supports/tokenization.zig");
    _ = @import("./vs/editor/common/languages/defaultDocumentColorsComputer.zig");
    _ = @import("./vs/editor/common/commands/replaceCommand.zig");
    _ = @import("./vs/editor/common/commands/shiftCommand.zig");
    _ = @import("./vs/editor/common/commands/surroundSelectionCommand.zig");
    _ = @import("./vs/editor/common/commands/trimTrailingWhitespaceCommand.zig");
    _ = @import("./vs/editor/common/commands/columnSelectionPasteCommand.zig");
    _ = @import("./vs/editor/common/languages/supports/inplaceReplaceSupport.zig");
    _ = @import("./vs/editor/common/model/textModelStringEdit.zig");
    _ = @import("./vs/editor/common/model/textModelText.zig");
    _ = @import("./vs/editor/common/model/tokens/annotations.zig");
    _ = @import("./vs/editor/common/commands/commandRunner.zig");
    _ = @import("./vs/editor/contrib/find/browser/replacePattern.zig");
    _ = @import("./vs/editor/contrib/find/browser/replaceAllCommand.zig");
    _ = @import("./vs/editor/contrib/find/browser/findState.zig");
    _ = @import("./vs/editor/contrib/find/browser/findDecorations.zig");
    _ = @import("./vs/editor/contrib/find/browser/findModel.zig");
    _ = @import("./vs/editor/contrib/find/browser/findWidget.zig");
}
comptime {
    _ = @import("./vs/editor/contrib/find/browser/findController.zig");
    _ = @import("./vs/editor/contrib/find/test/browser/replacePattern.test.zig");
    _ = @import("./vs/editor/contrib/find/test/browser/findModel.test.zig");
    _ = @import("./vs/editor/contrib/find/test/browser/findController.test.zig").Tests(@import("./vs/editor/standalone/browser/terminalEditorView.zig").View);
    _ = @import("./vs/editor/contrib/lineSelection/browser/lineSelection.zig");
    _ = @import("./vs/editor/contrib/caretOperations/browser/moveCaretCommand.zig");
    _ = @import("./vs/editor/contrib/caretOperations/browser/caretOperations.zig");
    _ = @import("./vs/editor/contrib/cursorUndo/browser/cursorUndo.zig");
    _ = @import("./vs/editor/contrib/clipboard/browser/clipboard.zig");
    _ = @import("./vs/editor/contrib/toggleTabFocusMode/browser/toggleTabFocusMode.zig");
    _ = @import("./vs/editor/contrib/wordOperations/browser/wordOperations.zig");
    _ = @import("./vs/editor/contrib/wordPartOperations/browser/wordPartOperations.zig");
    _ = @import("./vs/editor/contrib/caretOperations/test/browser/moveCarretCommand.test.zig");
    _ = @import("./vs/editor/contrib/wordOperations/test/browser/wordOperations.test.zig");
    _ = @import("./vs/editor/contrib/wordPartOperations/test/browser/wordPartOperations.test.zig");
    _ = @import("./vs/editor/contrib/cursorUndo/test/browser/cursorUndo.test.zig");
    _ = @import("./vs/editor/contrib/folding/test/browser/foldingRanges.test.zig");
    _ = @import("./vs/editor/contrib/folding/test/browser/indentRangeProvider.test.zig");
    _ = @import("./vs/editor/contrib/folding/test/browser/syntaxFold.test.zig");
    _ = @import("./vs/editor/contrib/folding/test/browser/hiddenRangeModel.test.zig");
    _ = @import("./vs/editor/contrib/stickyScroll/test/browser/stickyScroll.test.zig").Tests(@import("./vs/editor/standalone/browser/terminalEditorView.zig").View);
    _ = @import("./vs/editor/browser/viewParts/margin/foldingDecorations.zig");
    _ = @import("./vs/editor/contrib/insertFinalNewLine/browser/insertFinalNewLineCommand.zig");
    _ = @import("./vs/editor/contrib/linesOperations/browser/copyLinesCommand.zig");
}
comptime {
    _ = @import("./vs/editor/contrib/linesOperations/browser/moveLinesCommand.zig");
    _ = @import("./vs/editor/contrib/linesOperations/browser/sortLinesCommand.zig");
    _ = @import("./vs/editor/contrib/linesOperations/browser/linesOperations.zig");
    _ = @import("./vs/editor/contrib/comment/browser/comment.zig");
    _ = @import("./vs/editor/contrib/comment/browser/blockCommentCommand.zig");
    _ = @import("./vs/editor/contrib/comment/browser/lineCommentCommand.zig");
    _ = @import("./vs/editor/contrib/bracketMatching/browser/bracketMatching.zig");
    _ = @import("./vs/editor/contrib/bracketMatching/test/browser/bracketMatching.test.zig");
    _ = @import("./vs/editor/contrib/indentation/common/indentUtils.zig");
    _ = @import("./vs/editor/contrib/indentation/common/indentation.zig");
    _ = @import("./vs/editor/contrib/indentation/browser/indentation.zig");
    _ = @import("./vs/editor/contrib/indentation/test/browser/indentation.test.zig");
    _ = @import("./vs/editor/contrib/multicursor/browser/multicursor.zig");
    _ = @import("./vs/editor/contrib/multicursor/test/browser/multicursor.test.zig");
    _ = @import("./vs/editor/contrib/hover/browser/hoverTypes.zig");
    _ = @import("./vs/editor/contrib/hover/browser/hoverUtils.zig");
    _ = @import("./vs/editor/contrib/hover/browser/getHover.zig");
    _ = @import("./vs/editor/contrib/hover/browser/hoverOperation.zig");
    _ = @import("./vs/editor/contrib/hover/browser/contentHoverTypes.zig");
    _ = @import("./vs/editor/contrib/hover/browser/contentHoverComputer.zig");
    _ = @import("./vs/editor/common/markdown/html.zig");
    _ = @import("./vs/editor/common/markdown/markdownTerminalRenderer.zig");
    _ = @import("./vs/editor/common/markdown/slugify.zig");
    _ = @import("./vs/editor/contrib/hover/browser/markdownHoverParticipant.zig");
    _ = @import("./vs/editor/contrib/hover/browser/markerHoverParticipant.zig");
    _ = @import("./vs/editor/contrib/hover/browser/contentHoverStatusBar.zig");
}
comptime {
    _ = @import("./vs/editor/contrib/hover/browser/contentHoverRendered.zig");
    _ = @import("./vs/editor/contrib/hover/browser/contentHoverWidget.zig");
    _ = @import("./vs/editor/contrib/hover/browser/contentHoverWidgetWrapper.zig");
    _ = @import("./vs/editor/contrib/hover/browser/contentHoverController.zig");
    _ = @import("./vs/editor/contrib/hover/test/browser/contentHover.test.zig");
    _ = @import("./vs/editor/contrib/codeAction/test/browser/codeAction.test.zig");
    _ = @import("./vs/editor/contrib/codeAction/test/browser/codeActionModel.test.zig");
    _ = @import("./vs/editor/contrib/hover/test/browser/glyphHoverComputer.test.zig");
    _ = @import("./vs/editor/contrib/hover/test/browser/markerHoverParticipant.test.zig");
    _ = @import("./vs/editor/contrib/gotoError/test/browser/markerNavigationService.test.zig");
    _ = @import("./vs/editor/contrib/wordHighlighter/browser/highlightDecorations.zig");
    _ = @import("./vs/editor/contrib/wordHighlighter/browser/textualHighlightProvider.zig");
    _ = @import("./vs/editor/contrib/wordHighlighter/browser/wordHighlighter.zig");
    _ = @import("./vs/editor/contrib/wordHighlighter/test/browser/wordHighlighter.test.zig");
    _ = @import("./vs/editor/browser/editorExtensions.zig");
    _ = @import("./vs/editor/test/common/port/commandTestSupport.zig");
    _ = @import("./vs/editor/contrib/linesOperations/test/browser/copyLinesCommand.test.zig");
    _ = @import("./vs/editor/contrib/linesOperations/test/browser/moveLinesCommand.test.zig");
    _ = @import("./vs/editor/contrib/linesOperations/test/browser/sortLinesCommand.test.zig");
    _ = @import("./vs/editor/contrib/linesOperations/test/browser/linesOperations.test.zig");
    _ = @import("./vs/editor/contrib/lineSelection/test/browser/lineSelection.test.zig");
    _ = @import("./vs/editor/contrib/comment/test/browser/lineCommentCommand.test.zig");
    _ = @import("./vs/editor/contrib/comment/test/browser/blockCommentCommand.test.zig");
    _ = @import("./vs/editor/contrib/insertFinalNewLine/test/browser/insertFinalNewLineCommand.test.zig");
    _ = @import("./vs/editor/common/model/guidesTextModelPart.zig");
}
comptime {
    _ = @import("./vs/editor/common/languages/completion.zig");
    _ = @import("./vs/editor/contrib/suggest/browser/wordBasedSuggestions.zig");
    _ = @import("./vs/editor/contrib/suggest/browser/completionModel.zig");
    _ = @import("./vs/editor/contrib/suggest/browser/suggestModel.zig");
    _ = @import("./vs/editor/contrib/suggest/browser/suggestWidget.zig");
    _ = @import("./vs/editor/contrib/suggest/browser/suggestController.zig");
    _ = @import("./vs/editor/contrib/suggest/test/browser/suggest.test.zig").Tests(@import("./vs/editor/standalone/browser/terminalEditorView.zig").View);
    _ = @import("./vs/editor/contrib/suggest/test/browser/suggestOvertypingCapturer.test.zig");
    _ = @import("./vs/editor/contrib/snippet/test/browser/snippetParser.test.zig");
    _ = @import("./vs/editor/contrib/snippet/test/browser/snippetSession.test.zig");
    _ = @import("./vs/editor/contrib/snippet/test/browser/snippetVariables.test.zig");
    _ = @import("./vs/editor/contrib/snippet/test/browser/snippetController2.test.zig");
    _ = @import("./vs/editor/contrib/snippet/test/browser/snippetController2.old.test.zig");
    _ = @import("./vs/editor/contrib/smartSelect/test/browser/smartSelect.test.zig");
    _ = @import("./vs/editor/contrib/parameterHints/test/browser/parameterHintsModel.test.zig");
    _ = @import("./vs/editor/contrib/inPlaceReplace/test/browser/inPlaceReplace.test.zig");
    _ = @import("./vs/editor/common/languages/languageConfigurationRegistry.zig");
    _ = @import("./vs/editor/browser/view/renderingContext.zig");
    _ = @import("./vs/editor/browser/view.zig");
    _ = @import("./vs/editor/browser/editorCss.zig");
    _ = @import("./vs/editor/browser/view/viewUserInputEvents.zig");
    _ = @import("./vs/editor/browser/view/viewController.zig");
    _ = @import("./vs/editor/test/browser/view/viewController.test.zig");
    _ = @import("./vs/editor/common/viewModel/viewContext.zig");
    _ = @import("./vs/editor/browser/view/viewPart.zig");
}
comptime {
    _ = @import("./vs/editor/browser/view/dynamicViewOverlay.zig");
    _ = @import("./vs/editor/browser/view/viewLayer.zig");
    _ = @import("./vs/editor/test/browser/view/viewLayer.test.zig");
    _ = @import("./vs/editor/browser/view/viewOverlays.zig");
    _ = @import("./vs/editor/common/config/editorConfiguration.zig");
    _ = @import("./vs/editor/browser/config/editorConfiguration.zig");
    _ = @import("./vs/editor/browser/config/terminalEditorConfiguration.zig");
    _ = @import("./vs/editor/browser/viewParts/viewLines/viewLineOptions.zig");
    _ = @import("./vs/editor/browser/viewParts/viewLines/viewLine.zig");
    _ = @import("./vs/editor/browser/viewParts/viewLines/viewLines.zig");
    _ = @import("./vs/editor/browser/viewParts/overlayWidgets/overlayWidgets.zig");
    _ = @import("./vs/editor/browser/viewParts/lineNumbers/lineNumbers.zig");
    _ = @import("./vs/editor/browser/viewParts/currentLineHighlight/currentLineHighlight.zig");
    _ = @import("./vs/editor/browser/viewParts/selections/selections.zig");
    _ = @import("./vs/editor/browser/viewParts/wordWrapIndicator/wordWrapIndicator.zig");
    _ = @import("./vs/editor/browser/viewParts/glyphMargin/glyphMargin.zig");
    _ = @import("./vs/editor/browser/viewParts/decorations/decorations.zig");
    _ = @import("./vs/editor/browser/widget/diffEditor/diffEditorViewModel.zig");
    _ = @import("./vs/editor/browser/widget/diffEditor/diffProviderFactoryService.zig");
    _ = @import("./vs/editor/browser/services/editorWorkerService.zig");
    _ = @import("./vs/editor/test/common/services/editorWebWorker.test.zig");
    _ = @import("./vs/editor/browser/widget/diffEditor/components/diffEditorViewZones/diffEditorViewZones.zig");
    _ = @import("./vs/editor/browser/widget/diffEditor/components/diffEditorDecorations.zig");
    _ = @import("./vs/editor/browser/widget/diffEditor/components/diffEditorEditors.zig");
    _ = @import("./vs/editor/browser/widget/diffEditor/diffEditorOptions.zig");
}
comptime {
    _ = @import("./vs/editor/browser/widget/diffEditor/utils/editorGutter.zig");
    _ = @import("./vs/editor/browser/widget/diffEditor/diffEditorWidget.zig");
    _ = @import("./vs/editor/browser/widget/diffEditor/diffEditorChromeSurface.zig");
    _ = @import("./vs/editor/browser/widget/diffEditor/components/diffEditorSash.zig");
    _ = @import("./vs/editor/browser/widget/codeEditor/terminalViewHost.zig").EditorTests(@import("./vs/editor/editor.all.zig"));
    _ = @import("./vs/editor/browser/widget/diffEditor/features/gutterFeature.zig").EditorTests(@import("./vs/editor/editor.all.zig"));
    _ = @import("./vs/editor/browser/widget/diffEditor/features/overviewRulerFeature.zig").EditorTests(@import("./vs/editor/editor.all.zig"));
    _ = @import("./vs/editor/browser/viewParts/editorScrollbar/editorScrollbar.zig").EditorTests(@import("./vs/editor/editor.all.zig"));
    _ = @import("./vs/editor/browser/viewParts/margin/margin.zig").EditorTests(@import("./vs/editor/editor.all.zig"));
    _ = @import("./vs/editor/contrib/anchorSelect/browser/anchorSelect.zig").EditorTests(@import("./vs/editor/editor.all.zig"));
    _ = @import("./vs/editor/contrib/inlayHints/browser/inlayHintsController.zig").EditorTests(@import("./vs/editor/editor.all.zig"));
    _ = @import("./vs/editor/contrib/inlineCompletions/browser/ghostText.zig").EditorTests(@import("./vs/editor/editor.all.zig"));
    _ = @import("./vs/editor/test/browser/controller/cursor.test.zig");
    _ = @import("./vs/editor/test/browser/widget/codeEditorWidget.test.zig");
    _ = @import("./vs/editor/test/browser/widget/diffEditorWidget.test.zig").Tests(@import("./vs/editor/standalone/browser/terminalEditorView.zig").View);
    _ = @import("./vs/editor/test/browser/widget/compressedVirtualizedScrollLayout.test.zig");
    _ = @import("./vs/editor/test/browser/widget/virtualizedItemManager.test.zig");
    _ = @import("./vs/editor/test/browser/widget/multiDiffEditorWidget.test.zig");
    _ = @import("./vs/editor/test/browser/widget/multiDiffEditorWidget.test.zig").Tests(@import("./vs/editor/standalone/browser/terminalEditorView.zig").View);
    _ = @import("./vs/editor/browser/viewParts/linesDecorations/linesDecorations.zig");
    _ = @import("./vs/editor/browser/viewParts/marginDecorations/marginDecorations.zig");
    _ = @import("./vs/editor/browser/viewParts/blockDecorations/blockDecorations.zig");
    _ = @import("./vs/editor/browser/viewParts/viewCursors/viewCursor.zig");
    _ = @import("./vs/editor/browser/viewParts/viewCursors/viewCursors.zig");
    _ = @import("./vs/editor/test/browser/config/editorLayoutProvider.test.zig");
    _ = @import("./vs/editor/test/common/modes/languageConfiguration.test.zig");
    _ = @import("./vs/editor/test/common/modes/supports/onEnter.test.zig");
    _ = @import("./vs/editor/contrib/helix/browser/helixEngine.zig");
    _ = @import("./vs/editor/contrib/helix/browser/helixSelection.zig");
    _ = @import("./vs/editor/contrib/helix/test/browser/helixEngine.test.zig");
    _ = @import("./vs/editor/contrib/vim/browser/vimEngine.zig");
    _ = @import("./vs/editor/contrib/vim/test/browser/vimEngine.test.zig");
    _ = @import("./vs/editor/test/common/oracleCassette.zig");
}
comptime {
    _ = @import("./vs/editor/common/languageSelector.zig");
    _ = @import("./vs/editor/common/languageFeatureRegistry.zig");
    _ = @import("./vs/editor/common/services/languageFeaturesService.zig");
    _ = @import("./vs/editor/common/languages/inlineCompletions.zig");
    _ = @import("./vs/editor/contrib/inlineCompletions/browser/model/singleTextEditHelpers.zig");
    _ = @import("./vs/editor/contrib/inlineCompletions/browser/model/inlineCompletionIsVisible.zig");
    _ = @import("./vs/editor/contrib/inlineCompletions/browser/model/computeGhostText.zig");
    _ = @import("./vs/editor/contrib/inlineCompletions/browser/model/textModelValueReference.zig");
    _ = @import("./vs/editor/contrib/inlineCompletions/browser/model/typingSpeed.zig");
    _ = @import("./vs/editor/contrib/inlineCompletions/browser/model/graph.zig");
    _ = @import("./vs/editor/contrib/inlineCompletions/browser/model/inlineSuggestAlternativeAction.zig");
    _ = @import("./vs/editor/contrib/inlineCompletions/browser/view/inlineEdits/inlineEditsViewInterface.zig");
    _ = @import("./vs/editor/test/common/modes/languageSelector.test.zig");
    _ = @import("./vs/editor/test/common/languageFeatureRegistry.test.zig");
    _ = @import("./vs/editor/common/services/markerDecorations.zig");
    _ = @import("./vs/editor/common/services/markerDecorationsService.zig");
    _ = @import("./vs/editor/test/common/services/markerDecorationsService.test.zig");
    _ = @import("./vs/editor/contrib/documentSymbols/browser/outlineModel.zig");
    _ = @import("./vs/editor/contrib/documentSymbols/test/browser/outlineModel.test.zig");
    _ = @import("./vs/editor/contrib/diffEditorBreadcrumbs/test/browser/contribution.test.zig");
    _ = @import("./vs/editor/contrib/codelens/test/browser/codelens.test.zig");
    _ = @import("./vs/editor/contrib/gotoSymbol/browser/goToSymbol.zig");
    _ = @import("./vs/editor/contrib/gotoSymbol/browser/referencesModel.zig");
    _ = @import("./vs/editor/contrib/gotoSymbol/browser/goToCommands.zig");
    _ = @import("./vs/editor/contrib/gotoSymbol/test/browser/referencesModel.test.zig");
}
comptime {
    _ = @import("./vs/editor/test/common/model/textModelBenchmark.test.zig");
}

comptime {
    _ = @import("./vs/editor/test/common/viewModel/viewModelTests.zig");
}

// Added upstream while the layer roots were being split.
comptime {
    _ = @import("./vs/editor/contrib/dropOrPasteInto/browser/copyPasteController.zig");
    _ = @import("./vs/editor/contrib/dropOrPasteInto/browser/dropIntoEditorController.zig");
    _ = @import("./vs/editor/contrib/dropOrPasteInto/browser/edit.zig");
    _ = @import("./vs/editor/contrib/dropOrPasteInto/test/browser/copyPasteController.test.zig");
    _ = @import("./vs/editor/contrib/dropOrPasteInto/test/browser/dropIntoEditorController.test.zig");
    _ = @import("./vs/editor/contrib/dropOrPasteInto/test/browser/editSort.test.zig");
}

comptime {
    _ = @import("./vs/editor/test/browser/viewModel/viewModelImpl.test.zig");
}

comptime {
    _ = @import("./vs/editor/contrib/editorContribCss.zig");
    _ = @import("./vs/editor/test/browser/widget/observableCodeEditor.test.zig");
}
