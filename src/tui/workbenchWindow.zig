//! Native terminal workbench window and composition adapter. The portable
//! Workbench in src/vs/workbench/browser/workbench.zig owns layout, startup,
//! notifications and lifecycle. This window owns native service instances
//! and host wiring; remaining feature commands are audited in
//! docs/workbench-audit.md. Terminal input/rendering live in workbench.zig.
//!
//! Every group gets a tab row and an editor pane, groups are arranged in an
//! oriented split tree, and src/tui/workbench.zig composites visible panes into
//! one frame before encoding the ANSI diff. Each
//! tab owns a persistent `View`, so switching tabs or groups keeps scroll
//! position and decorations. The port keeps Grid's branch-demotion behavior
//! when a group empties, its sash resize, and tab drag/drop into a group,
//! onto a pane edge, or onto a tab strip with an insertion preview; the full
//! N-ary branch model is not ported yet.
//!
//! Like VS Code's editorBorder.css, the rounded outline encloses the entire
//! editor area. The split tree draws straight sashes inside it. Cell borders
//! draw both on cell edges; the glyph fallback reserves a cell for each line.
//! The sidebar and panel use the same rounded frame treatment, adapting
//! the outlines in upstream's `floatingPanels.css` to the terminal grid.
//! The SCM history hover adapts the rounded workbench hover from
//! `src/vs/platform/hover/browser/hover.css` to the terminal cell grid.
//!
//! A split duplicates the active input into the new group, matching upstream
//! `EditorGroupView.copyEditor`: both panes show the same `EditorDocument` and
//! share its text model, undo history and dirty state, while wrapping, cursors,
//! scroll and folding are independent per view. `workbench.action.splitEditor`
//! follows `workbench.editor.openSideBySideDirection`; the Left/Right/Up/Down
//! command variants place the copy on the requested side.
//!
//! Text reads, color themes, keybindings and image previews post completion
//! to the window thread. Startup and session restore can open files synchronously.
//! Explorer and Markdown workers still have separate completion paths.

const ViewBinding = @import("../vs/editor/browser/widget/codeEditor/terminalEditorView.zig").ViewBinding;
const ITextModel = @import("../vs/editor/common/model.zig").ITextModel;
const multi_diff_editor_mod = @import("../vs/workbench/contrib/multiDiffEditor/browser/multiDiffEditor.zig");
const editor_contrib_css = @import("../vs/editor/contrib/editorContribCss.zig");
const std = @import("std");
const terminal_markdown_preview = @import("../vs/workbench/contrib/markdown/browser/markdownPreview.zig");
const editor_resolver_common = @import("../vs/workbench/services/editor/common/editorResolverService.zig");
const editor_resolver_impl = @import("../vs/workbench/services/editor/browser/editorResolverService.zig");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const ui = @import("ui");
const hint_overlay = @import("hintOverlay.zig");
const list_service = @import("../vs/platform/list/browser/listService.zig");
const grid_mod = @import("../vs/base/browser/ui/grid/grid.zig");
const sash_css = @import("../vs/base/browser/ui/sash/sash_css.zig");
const editor_drop_target = @import("../vs/workbench/browser/parts/editor/editorDropTarget.zig");
const paste_drop_host_mod = @import("pasteDropHost.zig");
const copy_paste_controller_mod = @import("../vs/editor/contrib/dropOrPasteInto/browser/copyPasteController.zig");
const drop_into_editor_controller_mod = @import("../vs/editor/contrib/dropOrPasteInto/browser/dropIntoEditorController.zig");
const markdown_paste_drop = @import("../extensions/markdown-language-features/src/languageFeatures/pasteDropProviders.zig");
const markdown_smart = @import("../extensions/markdown-language-features/src/languageFeatures/copyFiles/smartDropOrPaste.zig");
const markdown_copy_files = @import("../extensions/markdown-language-features/src/languageFeatures/copyFiles/copyFiles.zig");
const markdown_drop_resource = @import("../extensions/markdown-language-features/src/languageFeatures/copyFiles/dropOrPasteResource.zig");
const markdown_uri = @import("../extensions/markdown-language-features/src/util/uri.zig");
const markdown_service_config = @import("markdown_language_server").config;
const markdown_service_workspace = @import("markdown_language_server").workspace;
const editor_group_view = @import("../vs/workbench/browser/parts/editor/editorGroupView.zig");
const editor_group_watermark = @import("../vs/workbench/browser/parts/editor/editorGroupWatermark.zig");
const editor_part = @import("../vs/workbench/browser/parts/editor/editorPart.zig");
const Tab = @import("../vs/workbench/browser/parts/editor/editorPane.zig").Tab;
const FileEditorInput = @import("../vs/workbench/contrib/files/browser/editors/fileEditorInputTerminal.zig").FileEditorInput;
const FileEditorSerializer = @import("../vs/workbench/contrib/files/browser/editors/fileEditorInputTerminal.zig").FileEditorSerializer;
const editor_factory = @import("../vs/workbench/common/editor/editorFactory.zig");
const tui_editor_mod = @import("../vs/editor/browser/widget/codeEditor/codeEditorWidgetTerminal.zig");
const Editor = tui_editor_mod.Editor;
const file_icon = @import("../vs/workbench/services/themes/browser/fileIconThemeData.zig");
const Sidebar = @import("../vs/workbench/contrib/files/browser/views/explorerView.zig").Sidebar;
const activity_bar_mod = @import("../vs/workbench/browser/parts/activitybar/activitybarPart.zig");
const TitlebarPart = @import("../vs/workbench/browser/parts/titlebar/titlebarPart.zig").TitlebarPart;
const ActivityBarPart = @import("../vs/workbench/browser/parts/activitybar/activitybarPart.zig").ActivityBarPart;
const sidebar_part_mod = @import("../vs/workbench/browser/parts/sidebar/sidebarPart.zig");
const SidebarPart = sidebar_part_mod.SidebarPart;
const layout_service_mod = @import("../vs/workbench/services/layout/browser/layoutService.zig");
const workbench_layout = @import("../vs/workbench/browser/layout.zig");
const Layout = workbench_layout.Layout;
const workbench_core = @import("../vs/workbench/browser/workbench.zig");
const code_editor_service = @import("../vs/editor/browser/services/codeEditorService.zig");
const CodeEditorService = @import("../vs/workbench/services/editor/browser/codeEditorService.zig").CodeEditorService;
const WorkbenchGrid = workbench_layout.WorkbenchGrid;
const statusbar_mod = @import("../vs/workbench/browser/parts/statusbar/statusbarPart.zig");
const StatusbarService = statusbar_mod.StatusbarService;
const EntryAccessor = statusbar_mod.EntryAccessor;
const statusbar_types = @import("../vs/workbench/services/statusbar/browser/statusbar.zig");
const ActivityService = @import("../vs/workbench/services/activity/browser/activityService.zig").ActivityService;
const history_mod = @import("../vs/workbench/services/history/browser/historyService.zig");
const HistoryService = history_mod.HistoryService;
const history_common = @import("../vs/workbench/services/history/common/history.zig");
const commands_mod = @import("../vs/workbench/browser/commands.zig");
const CommandRegistry = commands_mod.CommandRegistry;
const platform_commands = @import("../vs/platform/commands/common/commands.zig");
const SimpleBrowserManager = @import("../extensions/simple-browser/src/simpleBrowserManager.zig").SimpleBrowserManager;
const terminal_platform = @import("../vs/platform/terminal/common/terminal.zig");
const quick_access_mod = @import("../vs/workbench/contrib/quickaccess/browser/quickAccess.zig");
const QuickAccessService = quick_access_mod.QuickAccessService;
const editor_status_mod = @import("../vs/workbench/browser/parts/editor/editorStatus.zig");
const EditorStatus = editor_status_mod.EditorStatus;
const workspace_context = @import("../vs/workbench/services/workspaces/common/workspaceContextService.zig");
const WorkspaceContextService = workspace_context.WorkspaceContextService;
const configuration_mod = @import("../vs/workbench/services/configuration/browser/configurationService.zig");
const workbench_configuration = @import("../vs/workbench/browser/workbenchConfiguration.zig");
const zen_mode_contribution = @import("../vs/workbench/browser/workbench.zenMode.contribution.zig");

const ConfigurationService = configuration_mod.ConfigurationService;
const contributions_mod = @import("../vs/workbench/common/contributions.zig");
const workspace_watcher_mod = @import("../vs/workbench/contrib/files/browser/workspaceWatcher.zig");
const WorkspaceWatcher = workspace_watcher_mod.WorkspaceWatcher;
const working_copy_service_mod = @import("../vs/workbench/services/workingCopy/common/workingCopyService.zig");
const WorkingCopyService = working_copy_service_mod.WorkingCopyService;
const WorkingCopyBackupTracker = @import("../vs/workbench/services/workingCopy/electron-browser/workingCopyBackupTracker.zig").WorkingCopyBackupTracker;
const keybinding_service = @import("../vs/workbench/services/keybinding/browser/keybindingService.zig");
const key_codes = @import("../vs/base/common/keyCodes.zig");
const keybinding_registry = @import("../vs/platform/keybinding/common/keybindingsRegistry.zig");
const resolved_keybinding_item = @import("../vs/platform/keybinding/common/resolvedKeybindingItem.zig");
const keybinding_io = @import("../vs/workbench/services/keybinding/common/keybindingIO.zig");
const context_key_mod = @import("../vs/platform/contextkey/common/contextkey.zig");
const user_keybindings_mod = @import("../vs/workbench/services/keybinding/browser/userKeybindings.zig");
const theme_service_mod = @import("../vs/workbench/services/themes/browser/workbenchThemeService.zig");
const theme_configuration_mod = @import("../vs/workbench/services/themes/common/themeConfiguration.zig");
const themes_contribution = @import("../vs/workbench/contrib/themes/browser/themes.contribution.zig");
const host_color_scheme_mod = @import("../vs/workbench/services/themes/common/hostColorSchemeService.zig");
const syntax_theme_mod = @import("../vs/workbench/services/themes/browser/syntaxTheme.zig");
const textmate_background_mod = @import("../vs/workbench/services/textMate/browser/backgroundTokenization/threadedBackgroundTokenizerFactory.zig");
const textmate_feature_mod = @import("../vs/workbench/services/textMate/browser/textMateTokenizationFeature.zig");
const TokenizationRegistry = @import("../vs/editor/common/tokenizationRegistry.zig").TokenizationRegistry;
const theme_colors_mod = @import("../vs/workbench/browser/themeColors.zig");
const icon_registry_mod = @import("../vs/platform/theme/common/iconRegistry.zig");
const icon_presentation_mod = @import("../vs/workbench/services/themes/browser/iconPresentation.zig");
const codicons = @import("../vs/base/common/codicons.zig");
const SettingsWatcher = configuration_mod.SettingsWatcher;
const IDisposable = @import("../vs/base/common/lifecycle.zig").IDisposable;
const breadcrumbs_control_mod = @import("../vs/workbench/browser/parts/editor/breadcrumbsControl.zig");
const BreadcrumbsControl = breadcrumbs_control_mod.BreadcrumbsControl;
const outline_service_mod = @import("../vs/workbench/services/outline/browser/outlineService.zig");
const OutlineService = outline_service_mod.OutlineService;
const outline_mod = @import("../vs/workbench/services/outline/browser/outline.zig");
const OutlineEditor = outline_mod.OutlineEditor;
const IOutlineCreator = outline_mod.IOutlineCreator;
const DocumentSymbolsOutlineCreator = @import("../vs/workbench/contrib/codeEditor/browser/outline/documentSymbolsOutline.zig").DocumentSymbolsOutlineCreator;
const outline_model = @import("../vs/editor/contrib/documentSymbols/browser/outlineModel.zig");
const Emitter = @import("../vs/base/common/event.zig").Emitter;
const lifecycle_mod = @import("../vs/workbench/services/lifecycle/common/lifecycle.zig");
const ServiceCollection = @import("../vs/platform/instantiation/common/serviceCollection.zig").ServiceCollection;
const InstantiationService = @import("../vs/platform/instantiation/common/instantiationService.zig").InstantiationService;
const outline_pane_mod = @import("../vs/workbench/contrib/outline/browser/outlinePane.zig");
const OutlinePane = outline_pane_mod.OutlinePane;
const outline_contrib = @import("../vs/workbench/contrib/outline/browser/outline.zig");
const OutlineSortOrder = outline_contrib.OutlineSortOrder;
const quick_input_common = @import("../vs/platform/quickinput/common/quickInput.zig");
const QuickPickItem = quick_input_common.QuickPickItem;
const QuickPick = @import("../vs/platform/quickinput/browser/quickInput.zig").QuickPick;
const dialogs = @import("../vs/platform/dialogs/common/dialogs.zig");
const markers_common = @import("../vs/workbench/contrib/markers/common/markers.zig");
const markers_contribution = @import("../vs/workbench/contrib/markers/browser/markers.contribution.zig");
const MarkersStatusBar = @import("../vs/workbench/contrib/markers/browser/markersStatusBar.zig").MarkersStatusBar;

/// Upstream `Markers.MARKERS_CONTAINER_ID` and `TERMINAL_VIEW_ID`.
const PROBLEMS_CONTAINER_ID = markers_common.Markers.MARKERS_CONTAINER_ID;
const BulkEditPane = @import("../vs/workbench/contrib/bulkEdit/browser/preview/bulkEditPane.zig").BulkEditPane;
const BulkEditPreviewContribution = @import("../vs/workbench/contrib/bulkEdit/browser/preview/bulkEdit.contribution.zig").BulkEditPreviewContribution;
const TERMINAL_CONTAINER_ID = "terminal";
const DEBUG_PANEL_ID = @import("../vs/workbench/contrib/debug/browser/debug.contribution.zig").DEBUG_PANEL_ID;
const Repl = @import("../vs/workbench/contrib/debug/browser/repl.zig").Repl;
const OUTPUT_VIEW_ID = @import("../vs/workbench/services/output/common/output.zig").OUTPUT_VIEW_ID;
const MarkersView = @import("../vs/workbench/contrib/markers/browser/markersView.zig").MarkersView;
const panel_part_mod = @import("../vs/workbench/browser/parts/panel/panelPart.zig");
const PanelPart = panel_part_mod.PanelPart;
const views_mod = @import("../vs/workbench/common/views.zig");
const view_descriptor_service_mod = @import("../vs/workbench/services/views/browser/viewDescriptorService.zig");
const ViewDescriptorService = view_descriptor_service_mod.ViewDescriptorService;
const range_highlight_mod = @import("../vs/workbench/browser/codeeditor.zig");
const RangeHighlightDecorations = range_highlight_mod.RangeHighlightDecorations;

const search_view_mod = @import("../vs/workbench/contrib/search/browser/searchViewTerminal.zig");
const SearchView = search_view_mod.SearchView;
const glob = @import("../vs/base/common/glob.zig");
const search_types = @import("../vs/workbench/services/search/common/search.zig");
const FileContentProvider = search_types.FileContentProvider;
const search_configuration = @import("../vs/workbench/contrib/search/common/searchConfiguration.zig");
const tree = @import("../vs/workbench/contrib/search/browser/searchTreeModel/searchTreeCommon.zig");
const group_mod = @import("../vs/workbench/common/editor/editorGroupModel.zig");
const editor_service_mod = @import("../vs/workbench/services/editor/browser/editorService.zig");
const editor_pane_registry = @import("../vs/workbench/browser/parts/editor/editorPaneRegistry.zig");
const editor_groups = @import("../vs/workbench/services/editor/common/editorGroupsService.zig");
const extensions_registry = @import("../vs/workbench/services/extensions/common/extensionsRegistry.zig");
const json_language = @import("../vs/workbench/services/language/common/jsonLanguageClient.zig");
const configuration_extension_point = @import("../vs/workbench/api/common/configurationExtensionPoint.zig");
const editor_input = @import("../vs/workbench/common/editor/editorInput.zig");
const EditorInput = editor_input.EditorInput;
const Range = @import("../vs/editor/common/core/range.zig").Range;
const LanguageFeaturesService = @import("../vs/editor/common/services/languageFeaturesService.zig").LanguageFeaturesService;
const languages = @import("../vs/editor/common/languages.zig");
const go_to_commands = @import("../vs/editor/contrib/gotoSymbol/browser/goToCommands.zig");
const goto_symbol_quick_access = @import("../vs/workbench/contrib/codeEditor/browser/quickaccess/gotoSymbolQuickAccess.zig");
const hover_actions = @import("../vs/editor/contrib/hover/browser/hoverActions.zig");
const MarkdownPreviewManager = @import("../extensions/markdown-language-features/src/preview/previewManager.zig").MarkdownPreviewManager;
const ImagePreviewEditorInput = @import("../vs/workbench/contrib/mediaPreview/browser/imagePreviewEditorInput.zig").ImagePreviewEditorInput;
const ImagePreviewEditorInputSerializer = @import("../vs/workbench/contrib/mediaPreview/browser/imagePreviewEditorInput.zig").ImagePreviewEditorInputSerializer;
const MediaPreviewStatus = @import("../vs/workbench/contrib/mediaPreview/browser/mediaPreviewStatusBar.zig").MediaPreviewStatus;
const media_actions = @import("../vs/workbench/contrib/mediaPreview/browser/mediaPreviewActions.zig");
const std_uri = @import("../vs/base/common/stdUri.zig");
const definitions_peek_mod = @import("definitionsPeek.zig");
const MarkerService = @import("../vs/platform/markers/common/markerService.zig").MarkerService;
const MarkerChangeEvent = @import("../vs/platform/markers/common/markerService.zig").MarkerChangeEvent;
const MarkerDecorationsService = @import("../vs/editor/common/services/markerDecorationsService.zig").MarkerDecorationsService;
const markers_mod = @import("../vs/platform/markers/common/markers.zig");
const SnippetCompletionProvider = @import("../vs/workbench/contrib/snippets/browser/snippetCompletionProvider.zig").SnippetCompletionProvider;
const WordBasedCompletionProvider = @import("../vs/editor/contrib/suggest/browser/wordBasedSuggestions.zig").WordBasedCompletionProvider;
const Position = @import("../vs/editor/common/core/position.zig").Position;
const Selection = @import("../vs/editor/common/core/selection.zig").Selection;
const EOL = @import("../vs/editor/common/core/misc/eolCounter.zig").EOL;
const terminal_service_mod = @import("../vs/workbench/contrib/terminal/browser/terminalService.zig");
const terminal_configuration = @import("../vs/workbench/contrib/terminal/common/terminalConfiguration.zig");
const terminal_actions = @import("../vs/workbench/contrib/terminal/browser/terminalActions.zig");
const terminal_common = @import("../vs/workbench/contrib/terminal/common/terminal.zig");
const terminal_panel = @import("../vs/workbench/contrib/terminal/browser/terminalTabbedView.zig");
const terminal_input_mod = @import("../vs/workbench/contrib/terminal/browser/terminalInput.zig");
const git_model_mod = @import("../extensions/git/src/model.zig");
const git_mod = @import("../extensions/git/src/git.zig");
const scm_contribution = @import("../vs/workbench/contrib/scm/browser/scm.contribution.zig");
const SCMContribution = scm_contribution.SCMContribution;
const extensions_workbench_service = @import("../vs/workbench/contrib/extensions/browser/extensionsWorkbenchService.zig");
const extensions_views = @import("../vs/workbench/contrib/extensions/browser/extensionsViews.zig");
const extensions_viewlet = @import("../vs/workbench/contrib/extensions/browser/extensionsViewlet.zig");
const extensions_view_host = @import("extensionsViewHost.zig");
const scm_common = @import("../vs/workbench/contrib/scm/common/scm.zig");
const repository_mod = @import("../extensions/git/src/repository.zig");
const scm_view_mod = @import("../vs/workbench/contrib/scm/browser/scmViewPane.zig");
const scm_history_view_mod = @import("../vs/workbench/contrib/scm/browser/scmHistoryViewPane.zig");
const scm_common_history = @import("../vs/workbench/contrib/scm/common/history.zig");
const view_container_model_mod = @import("../vs/workbench/services/views/common/viewContainerModel.zig");
const view_pane_container_mod = @import("../vs/workbench/browser/parts/views/viewPaneContainer.zig");
const storage_mod = @import("../vs/platform/storage/common/storage.zig");
const secrets_mod = @import("../vs/platform/secrets/common/secrets.zig");
const secret_backend_mod = @import("secretStorage.zig");
const TerminalService = terminal_service_mod.TerminalService;

pub const TabKeyResult = enum { unhandled, handled, quit };
pub const SplitDirection = grid_mod.Orientation;
/// Target selector shared by the move/copy editor and group commands, port of
/// upstream `SelectedEditorsMoveCopyArguments.to`.
pub const GroupLocation = editor_groups.GroupLocation;
pub const Focus = enum { editor, sidebar, statusbar, breadcrumbs, terminal, problems, bulk_edit, output, repl, panel };

/// Handles for the context keys the workbench maintains. User keybindings use
/// them in `when` clauses; keys the terminal cannot know stay undefined, which
/// evaluates to false (e.g. `treeFindOpen`).
/// Terminal host color scheme. The terminal has no portable OS color-scheme
/// API, so the default is dark; `COLORFGBG`-style detection is left to the
/// host application. High contrast is reported as false.
const TerminalColorSchemeHost = struct {
    dark: bool = true,
    high_contrast: bool = false,

    fn isDark(context: *anyopaque) bool {
        return @as(*TerminalColorSchemeHost, @ptrCast(@alignCast(context))).dark;
    }

    fn isHighContrast(context: *anyopaque) bool {
        return @as(*TerminalColorSchemeHost, @ptrCast(@alignCast(context))).high_contrast;
    }

    fn interface(self: *TerminalColorSchemeHost) host_color_scheme_mod.IHostColorSchemeService {
        return .{
            .context = self,
            .is_dark = isDark,
            .is_high_contrast = isHighContrast,
        };
    }
};
pub const DiffRef = git_mod.DiffRef;

const LayoutNode = grid_mod.Node(*GroupPane);

/// One editor group in the terminal editor part: the ported group view holds
/// the group model, the tabs (views/controllers), the tab-strip hit cache and
/// the cell rectangle it occupies.
pub const GroupPane = editor_group_view.EditorGroupView(*Tab);

const editor_mod = @import("../vs/workbench/common/editor.zig");

const text_files = @import("../vs/workbench/services/textfile/common/textFileService.zig");

const context_menus = @import("../vs/platform/contextview/browser/contextMenuService.zig");
const Menu = context_menus.Menu;
const MenuAnchor = context_menus.Anchor;

pub const IWorkbenchOptions = workbench_core.IWorkbenchOptions;

const views_service = @import("../vs/workbench/services/views/common/viewsService.zig");

const ViewsService = @import("../vs/workbench/services/views/browser/viewsService.zig").ViewsService;
const ViewRegistration = @import("../vs/workbench/services/views/browser/viewsService.zig").ViewRegistration;

/// Terminal type-navigation (`/`) state. The query is rendered in the side bar
/// title row and matched against the focused list's visible labels.
const ListSearch = struct {
    active: bool = false,
    query: [128]u8 = undefined,
    query_len: usize = 0,
    /// Visible index selected when the input opened; Escape restores it.
    origin: ?usize = null,
    widget: ?list_service.WorkbenchListWidget = null,
};

pub const TerminalWorkbench = struct {
    core: workbench_core.Workbench,
    previous_state: ?PreviousState,
    lists: @import("../vs/platform/list/browser/listService.zig").ListService,
    list_api: @import("../vs/platform/list/browser/listService.zig").IListService,
    list_search_api: list_service.IListSearchService,
    list_search: ListSearch = .{},
    host_service: @import("../vs/workbench/services/host/browser/browserHostService.zig").BrowserHostService,
    host_api: @import("../vs/workbench/services/host/browser/host.zig").IHostService,
    storage_api: storage_mod.IStorageService,
    code_editors: CodeEditorService,
    word_highlight_session: @import("../vs/editor/contrib/wordHighlighter/browser/wordHighlighter.zig").WordHighlighterSession,
    window_views: ViewsService,
    views_api: views_service.IViewsService,
    code_editor_api: code_editor_service.ICodeEditorService,
    editors: editor_service_mod.EditorService,
    diff_commands: @import("../vs/workbench/browser/parts/editor/diffEditorCommandsService.zig").DiffEditorCommandsService,
    diff_commands_api: @import("../vs/workbench/browser/parts/editor/diffEditorCommandsService.zig").IDiffEditorCommandsService,
    editor_api: @import("../vs/workbench/services/editor/common/editorService.zig").IEditorService,
    preferences: @import("../vs/workbench/services/preferences/browser/preferencesService.zig").PreferencesService,
    preferences_api: @import("../vs/workbench/services/preferences/common/preferences.zig").IPreferencesService,
    editor_groups_api: editor_groups.IEditorGroupsService,
    allocator: Allocator,
    view_factory: @import("../vs/workbench/browser/parts/editor/editorPane.zig").EditorViewFactory,
    io: Io,
    /// Window-owned async workflows suspend on the serial WorkerIo runtime.
    /// Its separate threaded backend handles detached file/process/CPU work;
    /// the terminal's synchronous/startup Io is borrowed from the host.
    worker_io_state: Io.Threaded,
    worker_io: Io,
    async_io_state: ui.WorkerIo,
    async_io: Io,
    external_opener: @import("../vs/platform/opener/common/opener.zig").ExternalOpener,
    disk_files: @import("../vs/platform/files/common/fileService.zig").DiskFileService,
    text_file_service: text_files.TextFileService,
    resource_file_service: @import("../vs/platform/files/common/fileService.zig").ProviderFileService,
    disk_resource_provider: @import("../vs/platform/files/node/diskFileSystemProvider.zig").DiskFileSystemProvider,
    disk_resource_registration: @import("../vs/base/common/lifecycle.zig").IDisposable,
    progress_service: @import("../vs/workbench/services/progress/browser/progressService.zig").ProgressService,
    extension_logger_service: @import("../vs/platform/log/common/fileLog.zig").FileLoggerService,
    output_service: @import("../vs/workbench/contrib/output/browser/outputServices.zig").OutputService,
    task_service: ?*@import("../vs/workbench/contrib/tasks/browser/abstractTaskService.zig").AbstractTaskService = null,
    task_user_tasks_path: ?[]u8 = null,
    /// Task id -> panel terminal id for reuse across reruns.
    task_terminal_ids: std.StringHashMapUnmanaged(usize) = .empty,
    testing_contribution: *@import("../vs/workbench/contrib/testing/browser/testing.contribution.zig").TestingContribution,
    debug_service: @import("../vs/workbench/contrib/debug/browser/debugService.zig").DebugService,
    testing_service: @import("../vs/workbench/contrib/testing/common/testServiceImpl.zig").TestService,
    output_view: ?@import("../vs/workbench/contrib/output/browser/outputView.zig").OutputViewPane,
    repl_view: ?@import("../vs/workbench/contrib/debug/browser/repl.zig").Repl = null,
    file_service_api: @import("../vs/platform/files/common/files.zig").IFileService,
    working_copy_file_service: @import("../vs/workbench/services/workingCopy/common/workingCopyFileService.zig").WorkingCopyFileService,
    working_copy_file_api: @import("../vs/workbench/services/workingCopy/common/workingCopyFileService.zig").IWorkingCopyFileService,
    text_file_model_manager: @import("../vs/workbench/services/textfile/common/textFileEditorModelManager.zig").TextFileEditorModelManager,
    text_model_resolver: @import("../vs/workbench/services/textmodelResolver/common/textModelResolverService.zig").TextModelResolverService,
    text_model_api: @import("../vs/editor/common/services/resolverService.zig").ITextModelService,
    bulk_edit_service: @import("../vs/workbench/contrib/bulkEdit/browser/bulkEditService.zig").BulkEditService,
    opener_api: @import("../vs/platform/opener/common/opener.zig").IOpenerService = undefined,
    keybinding_labels: @import("../vs/platform/keybinding/common/keybinding.zig").CommandKeybindingLabels = undefined,
    inlay_menu: @import("../vs/editor/contrib/inlayHints/browser/inlayHintsController.zig").LabelMenu = undefined,
    provider_command_api: @import("../vs/editor/common/languages.zig").CommandHost = undefined,
    bulk_edit_api: @import("../vs/editor/browser/services/bulkEditService.zig").IBulkEditService,
    model_service_api: @import("../vs/editor/common/services/modelService.zig").IModelService,
    /// Registered non-resource editor panes (the Settings editor is the first
    /// descriptor).
    editor_panes: editor_pane_registry.Registry,
    settings_editor_factory: @import("../vs/workbench/contrib/preferences/browser/settingsEditor2.zig").PaneFactory,
    extension_editor_factory: @import("../vs/workbench/contrib/extensions/browser/extensionEditor.zig").PaneFactory,
    /// Native file opening and event-driven reload owner.
    editor_opening: editor_service_mod.EditorOpening,
    multi_diff_opening: @import("../vs/workbench/contrib/multiDiffEditor/browser/multiDiffEditor.contribution.zig").MultiDiffEditorOpening,
    cols: usize,
    rows: usize,

    service: *editor_groups.EditorGroupsService,
    part: *editor_part.EditorPart(GroupPane),
    frame: *ui.Frame,
    ui_window: *ui.Window,

    editor_drop_target: editor_drop_target.EditorDropTarget,
    sidebar: ?*Sidebar = null,
    /// Port of the Explorer viewlet's view-pane container: the Explorer tree
    /// and the Outline view are stacked sections in the same SidebarPart.
    explorer_container: ?*view_pane_container_mod.ViewPaneContainer = null,
    explorer_view_model: ?*view_container_model_mod.ViewContainerModel = null,
    explorer_panes: ?[]view_pane_container_mod.Pane = null,
    /// Port of the Extensions viewlet: its workbench service, mounted
    /// pane-composite container and the list view resolved by the refresh and
    /// clear-search commands through the views service.
    extensions_service: ?*extensions_workbench_service.ExtensionsWorkbenchService = null,
    extensions_view: ?*extensions_viewlet.ExtensionsViewPaneContainer = null,
    extensions_list: ?*extensions_views.ExtensionsListView = null,
    window_events: @import("../vs/base/common/windowDispatch.zig").Queue,
    search_window: search_view_mod.SearchWindow,
    layout: *Layout,
    titlebar_part: TitlebarPart,
    activity_bar_part: ActivityBarPart,
    sidebar_part: SidebarPart,
    panel_part: PanelPart,
    pane_composite_service: @import("../vs/workbench/browser/parts/paneCompositePartService.zig").PaneCompositePartService,
    pane_composite_api: @import("../vs/workbench/services/panecomposite/browser/panecomposite.zig").IPaneCompositePartService,
    view_containers_registry: views_mod.ViewContainersRegistry,
    views_registry: views_mod.ViewsRegistry,
    view_descriptor_service: ViewDescriptorService,
    statusbar: StatusbarService,
    language_status: @import("../vs/workbench/services/languageStatus/common/languageStatusService.zig").LanguageStatusService,
    language_status_api: @import("../vs/workbench/services/languageStatus/common/languageStatusService.zig").ILanguageStatusService,
    language_status_contribution: ?*@import("../vs/workbench/contrib/languageStatus/browser/languageStatus.zig").LanguageStatusContribution,
    statusbar_api: statusbar_types.IStatusbarService,
    notification_storage: *storage_mod.StorageService,
    secrets_service: *secrets_mod.SecretStorageService,
    secret_backend: ?secret_backend_mod.FileSecretBackend = null,
    history_initialized: bool = false,
    notification_service: *@import("../vs/workbench/services/notification/common/notificationService.zig").NotificationService,
    notification_api: @import("../vs/platform/notification/common/notification.zig").INotificationService,
    images: ui.image.Runtime,
    markdown_previews: MarkdownPreviewManager,
    group_actions: @import("../vs/workbench/browser/parts/editor/editorActions.zig").GroupActions,
    /// Desired OSC 22 mouse pointer shape for the next frame. Only the
    /// composited renderer writes it; pane surfaces resolve shapes but never
    /// emit them.
    pointer: ui.Pointer = .default,
    pointer_state: ui.pointer.State = .{},
    pointer_shapes: bool = false,
    media_status: ?*MediaPreviewStatus = null,
    multi_diff_sources: @import("../vs/workbench/contrib/multiDiffEditor/browser/multiDiffSourceResolverService.zig").MultiDiffSourceResolverService,
    multi_diff_sources_api: @import("../vs/workbench/contrib/multiDiffEditor/browser/multiDiffSourceResolverService.zig").IMultiDiffSourceResolverService,
    scm_multi_diff_resolvers: *@import("../vs/workbench/contrib/multiDiffEditor/browser/scmMultiDiffSourceResolver.zig").ScmMultiDiffSourceResolverContribution,
    activity_service: ActivityService,
    editor_status: ?*EditorStatus = null,
    status_hint_accessor: ?EntryAccessor = null,
    /// Stable storage for the transient "Opening ..." status hint; the
    /// status-bar entry keeps the slice.
    status_hint_buf: [256]u8 = undefined,
    /// Branch-aware placeholder for the Source Control commit input.
    markers_status: ?*MarkersStatusBar = null,
    task_status: ?*@import("../vs/workbench/contrib/tasks/browser/task.contribution.zig").TaskStatusBar = null,
    problems_view: ?MarkersView = null,
    bulk_edit_preview: ?BulkEditPane = null,
    bulk_edit_preview_contribution: ?BulkEditPreviewContribution = null,
    marker_listener: ?Emitter(MarkerChangeEvent).ListenerId = null,
    range_highlights: ?*RangeHighlightDecorations = null,
    workspace: *WorkspaceContextService,
    label_service: @import("../vs/workbench/services/label/common/labelService.zig").LabelService,
    label_api: @import("../vs/platform/label/common/label.zig").ILabelService,
    configuration: ?*ConfigurationService,
    configuration_registry: ?*@import("../vs/platform/configuration/common/configurationRegistry.zig").ConfigurationRegistry = null,
    configuration_migrations: @import("../vs/workbench/common/configuration.zig").ConfigurationMigrationWorkbenchContribution,
    configuration_binding: configuration_mod.ConfigurationServiceBinding,
    editor_configuration: @import("../vs/workbench/browser/parts/editor/textEditor.zig").TextEditorConfiguration,
    configured_languages: @import("../vs/workbench/services/language/common/languageService.zig").ConfiguredLanguageAssociations,
    configuration_api: @import("../vs/platform/configuration/common/configuration.zig").IConfigurationService,
    environment_api: @import("../vs/workbench/services/environment/common/environmentService.zig").IWorkbenchEnvironmentService,
    settings_watcher: ?*SettingsWatcher = null,
    /// Window file service shared by workspace and configuration watchers.
    files_change_listener: usize,
    /// Port of the `workspaceWatcher.ts` contribution. Instantiated by the
    /// upstream `AfterRestored` phase, after the first frame.
    workspace_watcher: ?*WorkspaceWatcher = null,
    contributions: contributions_mod.WorkbenchContributions,
    lifecycle: @import("../vs/workbench/services/lifecycle/common/lifecycleService.zig").LifecycleService,
    user_settings_paths: []const []const u8,
    history: HistoryService,
    files_configuration: @import("../vs/workbench/services/filesConfiguration/common/filesConfigurationService.zig").FilesConfigurationService,
    view_state_storage: ?view_container_model_mod.ViewDescriptorsState = null,
    sidebar_action_anchor: ?MenuAnchor = null,
    commands: CommandRegistry,
    /// Editor-owned default keybindings (core commands, contribution
    /// shortcuts and clip chords). The editor host resolves them after focused
    /// widgets had their chance, preserving the terminal dispatch order.
    editor_bindings: @import("../vs/platform/keybinding/common/keybindingsRegistry.zig").KeybindingsRegistry,
    working_copy_service: WorkingCopyService,
    /// Port of the native working-copy backup tracker's shutdown veto.
    shutdown_tracker: ?*WorkingCopyBackupTracker = null,
    working_copy_backups: ?*@import("../vs/workbench/services/workingCopy/common/workingCopyBackupService.zig").WorkingCopyBackupService = null,
    tab_service: ?*keybinding_service.KeybindingService,
    tab_command_result: ?TabKeyResult = null,
    /// Workbench-created service for the editor action table. The widget no
    /// longer creates one; it dispatches through the editor-owned contract.
    editor_service: ?*keybinding_service.KeybindingService = null,
    /// Window-owned copy/paste/drop controllers; one binding per editor view.
    paste_drop: ?*paste_drop_host_mod.PasteDropHost = null,
    /// Portable clipboard contribution handlers captured before the terminal
    /// paste/drop host overrides them; used when no paste host is attached.
    clipboard_copy_fallback: ?platform_commands.Command = null,
    clipboard_cut_fallback: ?platform_commands.Command = null,
    clipboard_paste_fallback: ?platform_commands.Command = null,
    /// Editor that owns the key event currently being dispatched through the
    /// editor keybinding service.
    editor_keybinding_target: ?*Editor = null,
    global_service: ?*keybinding_service.KeybindingService,
    context_keys: ?*context_key_mod.ContextKeyService,
    /// True while `workbench_context` is bound to the live key service.
    /// Breadcrumb picker visibility can change during teardown (after the
    /// handler is disposed), so derived context updates must stop there.
    workbench_context_bound: bool = false,
    tab_focus: @import("../vs/editor/browser/config/tabFocus.zig").TabFocus,
    configuration_context: @import("../vs/platform/contextkey/browser/contextKeyService.zig").ConfigAwareContextValuesContainer,
    workbench_context: @import("../vs/workbench/browser/contextkeys.zig").WorkbenchContextKeysHandler,
    word_wrap_context_tracker: @import("../vs/workbench/contrib/codeEditor/browser/toggleWordWrap.zig").EditorWordWrapContextKeyTracker = .{},
    terminal_context: @import("../vs/workbench/contrib/terminal/browser/terminalContextKeys.zig").TerminalContextKeysHandler,
    terminal_action_services: terminal_actions.TerminalActionServices,
    user_keybindings: *user_keybindings_mod.UserKeybindingsLoader,
    theme_service: ?*theme_service_mod.ThemeService,
    /// Installed-theme pickers and the theme commands. Initialized to an empty
    /// state so teardown after a failed startup is safe; `registerActions`
    /// installs the host and descriptors.
    themes_actions: themes_contribution.ThemesActions,
    /// Codicon catalog and the terminal presentation built over it. The
    /// registry is owned here so contributions can register feature icons;
    /// the presentation is pointed at the active product icon theme and mode.
    icon_registry: icon_registry_mod.IconRegistry,
    icon_presentation: icon_presentation_mod.IconPresentation,
    syntax_theme: syntax_theme_mod.SyntaxTheme,
    syntax_theme_ready: bool,
    /// Process-wide async TextMate tokenizer. Created lazily by
    /// `enableAsyncTokenization`, so tests keep the synchronous fallback.
    textmate_background: ?*textmate_background_mod.Factory = null,
    theme_scheme_host: TerminalColorSchemeHost,
    theme_palette: ?*theme_colors_mod.ThemeColors,
    quick_access: *QuickAccessService,
    quick_input_api: @import("../vs/platform/quickinput/common/quickInput.zig").IQuickInputService,
    simple_browser: SimpleBrowserManager,
    outline_service: OutlineService,
    services: ServiceCollection,
    instantiation: *InstantiationService,
    layout_api: layout_service_mod.IWorkbenchLayoutService,
    lifecycle_api: lifecycle_mod.ILifecycleService,
    /// Terminal Outline side panel (`outline` view container).
    outline_view: ?*OutlinePane = null,
    breadcrumbs: breadcrumbs_control_mod.BreadcrumbsControlCollection,
    editor_resolver: editor_resolver_impl.EditorResolverService,
    editor_resolver_api: editor_resolver_common.IEditorResolverService,
    default_editor_registration: IDisposable = .none,
    markdown_preview_registration: IDisposable = .none,
    symbol_navigation: go_to_commands.SymbolNavigationActionHost,
    symbol_quick_access: goto_symbol_quick_access.GotoSymbolQuickAccessProvider,
    tunnel_view: ?@import("../vs/workbench/contrib/remote/browser/tunnelView.zig").TunnelView = null,
    builtin_host: *@import("../vs/workbench/api/browser/builtinExtensionHost.zig").BuiltinExtensionHost,
    references_view_registered: bool,
    references_view: @import("../extensions/references-view/referencesView.zig").SymbolsTree,
    frame_scheduler: ?struct {
        context: *anyopaque,
        request: *const fn (*anyopaque) void,
    } = null,
    context_menu_service: context_menus.ContextMenuService,
    accessible_view: @import("../vs/workbench/contrib/accessibility/browser/accessibleView.zig").AccessibleViewService,
    accessible_view_api: @import("../vs/platform/accessibility/browser/accessibleView.zig").IAccessibleViewService,
    clipboard_service: @import("clipboardService.zig").ClipboardService,
    copy_support: ui.text_selection.CopySupport,
    clipboard_api: @import("../vs/platform/clipboard/common/clipboardService.zig").IClipboardService,
    context_view_service: @import("../vs/platform/contextview/browser/contextViewService.zig").ContextViewService,
    context_view_api: @import("../vs/platform/contextview/browser/contextView.zig").IContextViewService,
    context_menu_api: context_menus.IContextMenuService,
    action_widget_service: @import("../vs/platform/actionWidget/browser/actionWidget.zig").ActionWidgetService,
    action_widget_api: @import("../vs/platform/actionWidget/browser/actionWidget.zig").IActionWidgetService,
    sidebar_menus: sidebar_part_mod.SidebarViewMenus,
    editor_tab_menus: @import("../vs/workbench/browser/parts/editor/editorTabsControl.zig").EditorTabsControl,
    menu_service: @import("../vs/platform/actions/common/menuService.zig").MenuService,
    hovered_tab: ?*Tab = null,
    hovered_pane: ?*GroupPane = null,
    hovered_title_action_pane: ?*GroupPane = null,
    hovered_title_toolbar_id: ?[]const u8 = null,
    /// Pointer capture for the side-bar divider drag.
    hovered_sash: ?union(enum) { workbench: WorkbenchGrid.Sash, editor: *LayoutNode } = null,
    declarative: ?*const extensions_registry.Registry = null,
    extension_points: extensions_registry.ExtensionsRegistry,
    configuration_point_handlers: [2]IDisposable = .{ .none, .none },
    /// Workbench-owned bundled/contributed language catalog consumed by every
    /// editor document.
    language_catalog: ?*@import("../vs/workbench/services/language/common/languageCatalog.zig").WorkbenchLanguageCatalog = null,
    language_catalog_api: ?*const @import("../vs/editor/common/services/languageCatalog.zig").LanguageCatalog = null,
    json_client: ?*json_language.Client = null,
    json_features: ?*@import("../vs/workbench/services/language/common/jsonLanguageFeatures.zig").JsonLanguageFeatures = null,
    json_activation: ?*JsonClientActivation = null,
    markdown_features: ?*@import("../vs/workbench/services/language/common/markdownLanguageFeatures.zig").MarkdownLanguageFeatures = null,
    markdown_file_references: ?*@import("../vs/workbench/contrib/markdown/browser/fileReferences.zig").Command = null,
    markdown_link_updater: ?*@import("../vs/workbench/contrib/markdown/browser/linkUpdater.zig").UpdateLinksOnFileRenameHandler = null,
    markdown_link_updater_edits: ?*@import("../vs/workbench/contrib/markdown/browser/linkUpdater.zig").FeaturesEditsProvider = null,
    markdown_workspace_symbols: ?*@import("../vs/workbench/contrib/markdown/browser/markdownWorkspaceSymbols.zig").Provider = null,
    markdown_workspace_symbols_registration: ?IDisposable = null,
    markdown_open_link: ?*PendingOpenLink = null,
    language_features: ?*LanguageFeaturesService = null,
    language_features_api: @import("../vs/editor/common/services/languageFeatures.zig").ILanguageFeaturesService = undefined,
    sticky_definition_position: ?@import("../vs/editor/common/core/position.zig").Position = null,
    sticky_definition_version: u64 = std.math.maxInt(u64),
    sticky_definition_present: bool = false,
    definitions_peek: ?*definitions_peek_mod.DefinitionsPeek = null,
    definitions_peek_owner: ?*Tab = null,
    definitions_peek_dispose_listener: ?usize = null,
    definitions_peek_model_listener: ?usize = null,
    list_search_label: ?*ui.Node = null,
    sidebar_placeholder: ?*ui.Node = null,
    panel_placeholder: ?*ui.Node = null,
    document_semantic_tokens: ?*@import("../vs/editor/contrib/semanticTokens/browser/documentSemanticTokens.zig").DocumentSemanticTokensFeature = null,
    marker_service: ?*MarkerService = null,
    marker_decorations: ?*MarkerDecorationsService = null,
    marker_navigation: ?@import("../vs/editor/contrib/gotoError/browser/markerNavigationService.zig").MarkerNavigationService = null,
    marker_navigation_api: ?@import("../vs/editor/contrib/gotoError/browser/markerNavigationService.zig").IMarkerNavigationService = null,
    snippet_provider: SnippetCompletionProvider,
    snippet_registration: ?IDisposable = null,
    word_completion_provider: ?*WordBasedCompletionProvider = null,
    word_completion_registration: ?IDisposable = null,
    textual_highlight_feature: ?*@import("../vs/editor/contrib/wordHighlighter/browser/textualHighlightProvider.zig").TextualMultiDocumentHighlightFeature = null,
    outline_creator: ?DocumentSymbolsOutlineCreator = null,
    code_lens_cache: ?*@import("../vs/editor/contrib/codelens/browser/codeLensCache.zig").CodeLensCache = null,
    focus: Focus = .editor,
    focus_hints: ?hint_overlay.Overlay = null,
    focus_subscriptions: [5]?@import("../vs/base/common/event.zig").SignalSubscription = .{ null, null, null, null, null },
    terminal_focus_subscription: ?@import("../vs/base/common/event.zig").SignalSubscription = null,
    activity_bar_subscription: ?@import("../vs/base/common/event.zig").SignalSubscription = null,
    is_pasting: bool = false,
    terminal_service: ?*TerminalService = null,
    pty_host: ?*@import("../vs/platform/terminal/node/ptyHostService.zig").PtyHostService = null,
    pty_host_enabled: bool = false,
    terminal_input: terminal_input_mod.Encoder = .{},
    terminal_tabbed_view: terminal_panel.TerminalTabbedView = .{},
    suppress_global_command: bool = false,
    git_model: git_model_mod.Model,
    hosted_scm: bool = false,
    git_file_provider: @import("../extensions/git/src/fileSystemProvider.zig").GitFileSystemProvider,
    github_publish: @import("../extensions/github/src/commands.zig").PublishCommand,
    git_commands: @import("../extensions/git/src/commands.zig").CommandContribution,
    scm: SCMContribution,
    quick_diff: @import("../vs/workbench/contrib/scm/browser/quickDiff.contribution.zig").Registration,
    /// The modal save confirmation, if one is open.
    dialog_service: @import("../vs/workbench/services/dialogs/common/dialogService.zig").DialogService,
    dialog_handler: *@import("../vs/workbench/browser/parts/dialogs/dialog.web.contribution.zig").DialogHandlerContribution,
    dialog_api: dialogs.IDialogService,

    pub const PreviousState = struct {
        data: ?editor_groups.SerializedEditorPart = null,
        registry: *editor_factory.EditorFactoryRegistry,
    };

    /// Constructs the window. The host owns the surface and the option slices
    /// through startup. Service instances supplied by the host remain borrowed.
    pub fn init(allocator: Allocator, io: Io, view_factory: @import("../vs/workbench/browser/parts/editor/editorPane.zig").EditorViewFactory, surface: *ui.Window, services: *ServiceCollection, options: IWorkbenchOptions, state: ?PreviousState) !*TerminalWorkbench {
        const parent = surface.document().root orelse return error.MissingWorkbenchParent;
        const self = try allocator.create(TerminalWorkbench);
        errdefer allocator.destroy(self);

        self.* = undefined;
        self.themes_actions = .{};
        self.environment_api = .{ .cwd = try @import("../vs/workbench/services/textfile/common/textFileService.zig").absolutePath(allocator, io, ".") };
        errdefer allocator.free(self.environment_api.cwd);
        self.editor_panes = editor_pane_registry.Registry.init(allocator);
        errdefer self.editor_panes.deinit();
        // A construction failure can reach `deinit` before the service block
        // below initializes PreferencesService. Start with empty caches so the
        // unconditional teardown is safe; the service block replaces this.
        self.preferences = .{
            .allocator = allocator,
            .editor_service = undefined,
            .text_file_service = undefined,
            .settings_paths = undefined,
            .keybindings_paths = undefined,
        };
        self.previous_state = state;
        self.working_copy_backups = options.working_copy_backups;
        const previous_editor_state = if (state) |previous| previous.data else null;
        self.references_view_registered = false;
        self.sticky_definition_position = null;
        self.sticky_definition_version = std.math.maxInt(u64);
        self.sticky_definition_present = false;
        self.focus_hints = null;
        self.definitions_peek = null;
        self.definitions_peek_owner = null;
        self.definitions_peek_dispose_listener = null;
        self.definitions_peek_model_listener = null;
        self.list_search_label = null;
        self.sidebar_placeholder = null;
        self.panel_placeholder = null;
        self.allocator = allocator;
        self.view_factory = view_factory;
        self.io = io;
        self.worker_io_state = Io.Threaded.init(allocator, .{
            .async_limit = .unlimited,
            .environ = asyncEnviron(),
        });
        errdefer self.worker_io_state.deinit();
        self.worker_io = self.worker_io_state.io();
        try self.async_io_state.initInPlace(allocator, self.worker_io, .{});
        errdefer self.async_io_state.deinit();
        self.async_io = self.async_io_state.io();
        self.disk_files = .init(allocator, self.worker_io);
        errdefer self.disk_files.deinit();
        self.text_file_service = .init(allocator, &self.disk_files);
        errdefer self.text_file_service.deinit();
        self.ui_window = surface;
        self.cols = surface.document().cols;
        self.tab_service = null;
        self.tab_command_result = null;
        self.editor_service = null;
        self.editor_keybinding_target = null;
        self.global_service = null;
        self.context_keys = null;
        self.workbench_context_bound = false;
        self.word_wrap_context_tracker = .{};
        self.secret_backend = null;
        self.history_initialized = false;
        self.editor_status = null;
        self.status_hint_accessor = null;
        self.tunnel_view = null;
        self.markers_status = null;
        self.problems_view = null;
        self.bulk_edit_preview = null;
        self.bulk_edit_preview_contribution = null;
        self.marker_listener = null;
        self.view_state_storage = null;
        self.sidebar_action_anchor = null;
        self.hovered_title_action_pane = null;
        self.hovered_title_toolbar_id = null;
        self.code_lens_cache = null;
        self.tab_focus = .init(allocator);
        errdefer self.tab_focus.deinit();
        self.theme_service = null;
        self.icon_registry = icon_registry_mod.IconRegistry.init(allocator);
        errdefer self.icon_registry.deinit();
        try self.icon_registry.seedCatalog();
        self.icon_presentation = .{ .registry = &self.icon_registry };
        self.syntax_theme = .{};
        self.syntax_theme_ready = false;
        self.textmate_background = null;
        self.theme_scheme_host = .{};
        self.theme_palette = null;
        self.rows = surface.document().rows;
        self.is_pasting = false;
        self.terminal_service = null;
        self.pty_host = null;
        self.pty_host_enabled = options.pty_host;
        self.terminal_input = .{};
        self.terminal_tabbed_view = .{ .on_list_focus = .{ .context = self, .changed = onTerminalListFocus } };
        self.terminal_focus_subscription = null;
        self.focus_subscriptions = .{ null, null, null, null, null };
        self.activity_bar_subscription = null;
        self.suppress_global_command = false;
        self.git_model = git_model_mod.Model.init(allocator);
        self.scm = SCMContribution.init(allocator);
        self.shutdown_tracker = null;
        self.images = ui.image.Runtime.init(allocator);
        self.pointer = .default;
        self.pointer_state = .{};
        self.pointer_shapes = false;
        self.media_status = null;
        self.focus = .editor;
        self.list_search = .{};
        self.sidebar = null;
        self.hovered_sash = null;
        self.explorer_container = null;
        self.explorer_view_model = null;
        self.explorer_panes = null;
        self.extensions_service = null;
        self.extensions_view = null;
        self.extensions_list = null;
        self.window_events = @import("../vs/base/common/windowDispatch.zig").Queue.initWithWorkerIoAndEvents(allocator, &self.async_io_state);
        self.external_opener = .{ .allocator = allocator, .window = &self.window_events, .io = self.worker_io };
        errdefer self.window_events.deinitWindowEvents();
        self.resource_file_service = .init(allocator);
        errdefer self.resource_file_service.deinit();
        self.file_service_api = self.resource_file_service.interface();
        self.extension_logger_service = .init(allocator, self.async_io, self.file_service_api);
        errdefer self.extension_logger_service.deinit();
        self.disk_resource_provider = .init(allocator, self.worker_io);
        self.disk_resource_provider.attachWindow(&self.window_events);
        errdefer self.disk_resource_provider.deinit();
        self.disk_resource_registration = try self.file_service_api.registerProvider("file", self.disk_resource_provider.interface());
        errdefer self.disk_resource_registration.dispose();
        self.output_service = .init(allocator, self.file_service_api, &self.extension_logger_service);
        errdefer self.output_service.deinit();
        try self.output_service.attach();
        // The tasks log channel is registered before the task service starts,
        // matching the task contribution registering its output channel.
        _ = try self.output_service.registerChannel(.{
            .id = @import("../vs/workbench/services/output/common/output.zig").TASKS_OUTPUT_CHANNEL_ID,
            .label = @import("../vs/workbench/services/output/common/output.zig").TASKS_OUTPUT_CHANNEL_LABEL,
        });
        self.output_view = null;
        self.repl_view = null;
        self.task_service = null;
        self.task_user_tasks_path = null;
        self.task_terminal_ids = .empty;
        self.task_status = null;
        self.working_copy_file_service = .init(allocator, self.file_service_api, &self.working_copy_service);
        errdefer self.working_copy_file_service.deinit();
        self.working_copy_file_api = self.working_copy_file_service.interface();
        self.text_model_resolver = .init(allocator, self.worker_io, &self.window_events);
        self.text_model_resolver.text_files = &self.text_file_service;
        errdefer self.text_model_resolver.deinit();
        try self.text_model_resolver.bindFileService(self.file_service_api);
        _ = try self.text_model_resolver.undoRedoStore();
        self.text_model_api = self.text_model_resolver.interface();
        const FileModelAccessAdapter = @import("../vs/workbench/services/textmodelResolver/common/textModelResolverService.zig").TextModelResolverService.FileModelAccessAdapter;
        self.text_file_model_manager = .init(allocator, self.file_service_api, (FileModelAccessAdapter{ .service = &self.text_model_resolver }).interface());
        errdefer self.text_file_model_manager.deinit();
        try self.text_file_model_manager.bind(self.working_copy_file_api);
        self.bulk_edit_service = .{ .allocator = allocator, .window = &self.window_events, .resolver_service = self.text_model_api, .working_copy_service = &self.working_copy_service, .undo_redo_service = &self.text_model_resolver.undo_store.?.service, .file_services = .{ .files = self.file_service_api, .working_copies = self.working_copy_file_api, .undo_redo = &self.text_model_resolver.undo_store.?.service } };
        self.bulk_edit_api = self.bulk_edit_service.interface();
        self.model_service_api = self.text_model_resolver.modelService();
        self.git_file_provider = .init(allocator, &self.git_model, self.worker_io);
        errdefer self.git_file_provider.deinit();
        self.git_file_provider.setRepositoryDiscovery(.{ .context = self, .open = discoverGitResourceRepository, .capture = captureGitResourceRepository, .publish = publishGitResourceRepository });
        try self.git_file_provider.register(self.file_service_api, .{
            .context = &self.text_model_resolver,
            .is_open = struct {
                fn isOpen(context: *anyopaque, path: []const u8) bool {
                    const resolver: *@import("../vs/workbench/services/textmodelResolver/common/textModelResolverService.zig").TextModelResolverService = @ptrCast(@alignCast(context));
                    return resolver.hasResolvedModel(.{ .scheme = "file", .path = .{ .raw = path } });
                }
            }.isOpen,
        });
        self.user_keybindings = try user_keybindings_mod.UserKeybindingsLoader.create(allocator, io, self.async_io, &self.window_events);
        errdefer self.user_keybindings.destroy();
        _ = try self.user_keybindings.on_did_change.listen(self, onUserKeybindingsChanged);
        self.search_window = undefined;
        self.search_window.view = null;
        self.search_window.service = null;
        try self.initShellModels(parent, options, previous_editor_state != null);
        errdefer self.notification_storage.deinit();
        errdefer self.core.deinit();
        errdefer self.deinitShellModels();
        self.outline_service = OutlineService.init(allocator);
        errdefer self.outline_service.deinit();
        self.frame_scheduler = null;
        self.context_menu_service = .init(allocator, self, reportMenuError);
        errdefer self.context_menu_service.deinit();
        self.context_menu_api = self.context_menu_service.interface();
        self.action_widget_service = .{ .allocator = allocator, .context_menu = self.context_menu_service.interface() };
        self.action_widget_api = self.action_widget_service.interface();
        errdefer self.action_widget_service.deinit();
        self.accessible_view = .init(allocator, io, view_factory, .{ .context = self, .request_frame = requestWorkbenchFrame, .lookup_keybinding = accessibilityKeybindingLabel, .visibility_changed = accessibilityVisibilityChanged, .window = &self.window_events });
        errdefer self.accessible_view.deinit();
        try @import("../vs/workbench/workbench.common.main.zig").registerAccessibleViews(&self.accessible_view.registry);
        self.accessible_view_api = self.accessible_view.interface();
        self.clipboard_service = .init(allocator);
        errdefer self.clipboard_service.deinit();
        self.clipboard_api = self.clipboard_service.interface();
        self.copy_support = .{
            .clipboard = .{ .context = self.clipboard_api.context, .write = self.clipboard_api.write_text },
            .feedback = theme_colors_mod.ThemeColors.flashFeedback(self.theme_palette, &self.window_events),
        };
        self.ui_window.document().copy_support = &self.copy_support;
        errdefer self.detachSelectionDocument();
        self.hovered_tab = null;
        self.hovered_pane = null;
        self.declarative = options.initial_declarative;
        self.extension_points = .init(allocator);
        self.configuration_point_handlers = .{ .none, .none };
        errdefer self.extension_points.deinit();
        self.language_catalog = try @import("../vs/workbench/services/language/common/languageCatalog.zig").WorkbenchLanguageCatalog.create(allocator, io);
        errdefer if (self.language_catalog) |catalog| catalog.deinit();
        try self.language_catalog.?.registerExtensionPoints(&self.extension_points);
        if (self.declarative) |registry| self.language_catalog.?.setDeclarative(registry) catch {};
        self.language_catalog_api = self.language_catalog.?.interface();
        self.text_model_resolver.language_catalog = self.language_catalog_api;
        self.json_client = null;
        self.json_features = null;
        self.json_activation = null;
        self.markdown_features = null;
        self.markdown_file_references = null;
        self.markdown_link_updater = null;
        self.markdown_link_updater_edits = null;
        self.markdown_workspace_symbols = null;
        self.markdown_workspace_symbols_registration = null;
        self.markdown_open_link = null;
        self.paste_drop = null;
        self.clipboard_copy_fallback = null;
        self.clipboard_cut_fallback = null;
        self.clipboard_paste_fallback = null;
        self.language_features = null;
        self.document_semantic_tokens = null;
        self.marker_service = null;
        self.marker_decorations = null;
        self.marker_navigation = null;
        self.marker_navigation_api = null;
        self.snippet_provider = SnippetCompletionProvider.init(allocator, io);
        errdefer self.snippet_provider.deinit();
        try self.snippet_provider.registerExtensionPoint(&self.extension_points);
        if (self.declarative) |catalog| self.snippet_provider.setCatalog(catalog);
        self.snippet_registration = null;
        self.word_completion_provider = null;
        self.word_completion_registration = null;
        self.textual_highlight_feature = null;
        self.outline_creator = null;
        self.outline_view = null;
        self.workspace = if (options.initial_workspace_folders.len > 0)
            try WorkspaceContextService.initWithFolders(allocator, "workspace", options.initial_workspace_folders)
        else
            try WorkspaceContextService.initEmpty(allocator, "workspace");
        errdefer self.workspace.deinit();
        for (options.initial_workspace_names, 0..) |name, index| {
            if (index >= self.workspace.workspace.folders.items.len) break;
            const folder = &self.workspace.workspace.folders.items[index];
            const replacement = try allocator.dupe(u8, name);
            allocator.free(folder.name);
            folder.name = replacement;
        }
        try self.workspace.setConfiguration(options.initial_workspace_configuration);
        self.label_service = .{ .workspace = self.workspace };
        self.label_api = self.label_service.interface();
        self.configuration = null;
        self.configuration_registry = null;
        self.configuration_migrations = .init(allocator);
        errdefer self.configuration_migrations.deinit();
        try @import("../vs/workbench/workbench.common.main.zig").registerConfigurationMigrations(&self.configuration_migrations.registry);
        self.configuration_binding = .init(allocator);
        errdefer self.configuration_binding.deinit();
        self.configuration_api = self.configuration_binding.interface();
        self.settings_watcher = null;
        self.workspace_watcher = null;
        self.contributions = contributions_mod.WorkbenchContributions.init(allocator);
        self.lifecycle = .init(allocator);
        errdefer self.lifecycle.deinit();
        errdefer self.contributions.deinit();
        try self.contributions.register(.after_restored, self, initAfterRestoredWorkspaceWatcher);
        try self.contributions.register(.after_restored, self, runAutomaticTaskGroup);
        try self.contributions.register(.after_restored, self, initAfterRestoredWordWrapContextTracker);
        try self.contributions.register(.eventually, &self.configuration_migrations, @TypeOf(self.configuration_migrations).start);
        self.user_settings_paths = try dupeOwnedPaths(allocator, options.initial_user_settings_paths);
        errdefer freeOwnedPaths(allocator, self.user_settings_paths);

        self.service = if (previous_editor_state) |previous|
            try editor_groups.EditorGroupsService.prepareSerializedPart(allocator, previous, .{})
        else
            try editor_groups.EditorGroupsService.init(allocator, .{});
        errdefer self.service.deinit();
        self.part = try editor_part.EditorPart(GroupPane).initWithState(allocator, self.service, if (previous_editor_state) |previous| previous.serialized_grid else null);
        self.code_editors = .init(allocator, self.part);
        self.code_editor_api = self.code_editors.interface();
        self.word_highlight_session = .init(allocator);
        self.word_highlight_session.editors = self.code_editor_api;
        errdefer {
            self.part.deinit();
            self.word_highlight_session.deinit();
            self.code_editors.deinit();
        }
        self.configured_languages = .{ .allocator = allocator, .part = self.part, .configuration = &self.configuration_binding };
        try self.configured_languages.attach();
        errdefer self.configured_languages.deinit();
        self.files_configuration = .{ .allocator = self.allocator, .configuration = &self.configuration_api, .workspace = self.workspace, .on_did_change_readonly = .init(self.allocator) };
        errdefer self.files_configuration.deinit();
        self.editor_configuration = .{ .files_configuration = &self.files_configuration, .part = self.part, .io = self.io, .configuration = &self.configuration_binding, .theme = &self.theme_palette, .tab_focus = &self.tab_focus };
        try self.editor_configuration.attach();
        errdefer self.editor_configuration.deinit();
        self.markdown_previews = .{
            .allocator = allocator,
            .part = self.part,
            .configuration = &self.configuration,
            .theme_palette = &self.theme_palette,
            .link_host = .{
                .context = self,
                .get_client = struct {
                    fn get(context: *anyopaque) !*@import("../vs/workbench/services/language/common/markdownLanguageClient.zig").Client {
                        const host: *TerminalWorkbench = @ptrCast(@alignCast(context));
                        try host.enableLanguageFeatures();
                        const features = host.markdown_features orelse return error.LanguageFeaturesUnavailable;
                        try features.ensureClient();
                        return features.client.?;
                    }
                }.get,
                .open_external = struct {
                    fn open(context: *anyopaque, href: []const u8) !void {
                        const host: *TerminalWorkbench = @ptrCast(@alignCast(context));
                        try host.external_opener.requestOpen(href);
                    }
                }.open,
                .models = self.text_model_api,
                .commands = &self.commands.platform,
                .editors = &self.editor_api,
            },
            .copy_host = self.copyEditorHost(),
            .layout = struct {
                fn run(context: *anyopaque) void {
                    const host: *TerminalWorkbench = @ptrCast(@alignCast(context));
                    host.layoutAll();
                }
            }.run,
            .focus_editor = focusWindowEditor,
        };
        errdefer self.markdown_previews.deinit();
        self.group_actions = .{
            .part = self.part,
            .transfer = self.groupTransferHost(),
            .configuration = &self.configuration,
            .close_host = self.closeEditorHost(),
            .dialog_service = &self.dialog_api,
            .history = &self.history,
            .report_status = struct {
                fn report(context: *anyopaque, message: []const u8) void {
                    const host: *TerminalWorkbench = @ptrCast(@alignCast(context));
                    host.setStatusHint("{s}", .{message});
                }
            }.report,
        };
        self.editor_tab_menus = .{
            .allocator = allocator,
            .groups = &self.group_actions,
            .menus = &self.menu_service,
            .context_menu = &self.context_menu_service,
            .context_keys = &self.core.context_keys,
            .host = .{
                .context = self,
                .request_frame = struct {
                    fn run(context: *anyopaque) void {
                        const host: *TerminalWorkbench = @ptrCast(@alignCast(context));
                        host.requestFrame();
                    }
                }.run,
                .move_terminal_to_panel = struct {
                    fn run(context: *anyopaque, pane: *GroupPane, tab: *Tab) !void {
                        const host: *TerminalWorkbench = @ptrCast(@alignCast(context));
                        try host.moveTerminalToPanel(pane, tab);
                    }
                }.run,
                .rename_terminal = struct {
                    fn run(context: *anyopaque, tab: *Tab) !void {
                        const host: *TerminalWorkbench = @ptrCast(@alignCast(context));
                        if (@import("../vs/workbench/contrib/terminal/browser/terminalEditorInput.zig").TerminalEditorInput.instanceOf(tab.input)) |instance| try host.showTerminalRename(instance);
                    }
                }.run,
            },
        };
        self.range_highlights = try RangeHighlightDecorations.create(allocator, @import("../vs/workbench/browser/codeeditor.zig").Host.forEditorPart(self.part));
        self.part.attachWindow(&self.window_events);
        try self.part.base.register(self.layout.interface());
        self.frame = surface.frame();
        self.editor_resolver = editor_resolver_impl.EditorResolverService.init(allocator, self.configuration_api, .{
            .context = self,
            .get_extension = untitledExtensionForResource,
        });
        errdefer self.editor_resolver.deinit();
        self.editor_resolver_api = self.editor_resolver.interface();
        self.default_editor_registration = try self.editor_resolver_api.registerEditor("*", .{
            .id = @import("../vs/workbench/common/editor.zig").DEFAULT_EDITOR_ASSOCIATION.id,
            .label = @import("../vs/workbench/common/editor.zig").DEFAULT_EDITOR_ASSOCIATION.display_name,
            .detail = @import("../vs/workbench/common/editor.zig").DEFAULT_EDITOR_ASSOCIATION.provider_display_name,
            .priority = editor_resolver_common.toRegisteredEditorPriorityInfo(.builtin),
        }, .{}, true);
        errdefer self.default_editor_registration.dispose();
        self.markdown_preview_registration = try MarkdownPreviewManager.registerCustomEditor(self.editor_resolver_api);
        errdefer self.markdown_preview_registration.dispose();
        self.context_view_service = .{ .host = self, .active_container = quickActiveContainer };
        self.context_view_api = self.context_view_service.interface();
        errdefer self.context_view_service.deinit();
        try self.breadcrumbs.init(allocator, self.io, self.part, self.workspace, &self.outline_service, .{
            .context = self,
            .file_icon_theme = currentFileIconTheme,
            .open_file = struct {
                fn run(context: *anyopaque, path: []const u8) anyerror!void {
                    const host: *TerminalWorkbench = @ptrCast(@alignCast(context));
                    host.requestOpenPath(path);
                }
            }.run,
            .request_render = requestWorkbenchFrame,
            .focus_editor = breadcrumbFocusEditor,
            .focus_breadcrumbs = struct {
                fn run(context: *anyopaque) void {
                    const host: *TerminalWorkbench = @ptrCast(@alignCast(context));
                    host.setFocus(.breadcrumbs);
                    host.statusbar.main_part.clearFocus();
                    if (host.search_window.view) |view| view.blur();
                }
            }.run,
            .layout_changed = struct {
                fn run(context: *anyopaque) void {
                    const host: *TerminalWorkbench = @ptrCast(@alignCast(context));
                    host.layoutAll();
                }
            }.run,
            .editor_resolver = self.editor_resolver_api,
            .context_view = self.context_view_api,
            .context_menu = self.context_menu_api,
            .list_service = &self.lists,
            .context_changed = struct {
                fn run(context: *anyopaque) void {
                    const host: *TerminalWorkbench = @ptrCast(@alignCast(context));
                    host.updateContextKeys();
                }
            }.run,
            .reopen_editor_with = reopenEditorWithArgs,
            .open_editor_to_side = openEditorTypeToSide,
            .open_resource = struct {
                fn run(context: *anyopaque, path: []const u8) anyerror!void {
                    const host: *TerminalWorkbench = @ptrCast(@alignCast(context));
                    host.requestOpenPath(path);
                }
            }.run,
        });
        errdefer self.breadcrumbs.deinit();
        self.editor_drop_target.init(allocator, self.part, &self.window_events, &self.configuration, &self.theme_palette, &self.pointer, .{
            .context = self,
            .overlay_document = struct {
                fn run(context: *anyopaque) *ui.Document {
                    const host: *TerminalWorkbench = @ptrCast(@alignCast(context));
                    return host.overlayDocument();
                }
            }.run,
            .file_icon_theme = currentFileIconTheme,
            .terminal_panel_rect = struct {
                fn run(context: *anyopaque) ?ui.Rect {
                    const host: *TerminalWorkbench = @ptrCast(@alignCast(context));
                    return if (host.terminalPanelActive()) host.geometry().panelRect() else null;
                }
            }.run,
            .clear_hover = struct {
                fn run(context: *anyopaque) void {
                    const host: *TerminalWorkbench = @ptrCast(@alignCast(context));
                    host.clearTabHover();
                }
            }.run,
            .activate_index = struct {
                fn run(context: *anyopaque, index: usize) !void {
                    const host: *TerminalWorkbench = @ptrCast(@alignCast(context));
                    try host.activateIndex(index);
                }
            }.run,
            .copy_editor = struct {
                fn run(context: *anyopaque, pane: *GroupPane, tab: *Tab, open_options: group_mod.EditorOpenOptions) !*Tab {
                    const host: *TerminalWorkbench = @ptrCast(@alignCast(context));
                    return host.copyTabIntoPaneWithOptions(pane, tab, open_options);
                }
            }.run,
            .move_editor = struct {
                fn run(context: *anyopaque, source: *GroupPane, target: *GroupPane, tab: *Tab, open_options: group_mod.EditorOpenOptions) !*Tab {
                    const host: *TerminalWorkbench = @ptrCast(@alignCast(context));
                    return host.moveTabToPaneWithOptions(source, target, tab, open_options);
                }
            }.run,
            .move_terminal_to_panel = struct {
                fn run(context: *anyopaque, pane: *GroupPane, tab: *Tab) !void {
                    const host: *TerminalWorkbench = @ptrCast(@alignCast(context));
                    try host.moveTerminalToPanel(pane, tab);
                }
            }.run,
            .destroy_pane = struct {
                fn run(context: *anyopaque, pane: *GroupPane) void {
                    const host: *TerminalWorkbench = @ptrCast(@alignCast(context));
                    host.destroyPane(pane);
                }
            }.run,
            .collapse_empty_pane = struct {
                fn run(context: *anyopaque, pane: *GroupPane) void {
                    const host: *TerminalWorkbench = @ptrCast(@alignCast(context));
                    host.collapseEmptyPane(pane);
                }
            }.run,
            .focus_pane = struct {
                fn run(context: *anyopaque, pane: *GroupPane) !void {
                    const host: *TerminalWorkbench = @ptrCast(@alignCast(context));
                    try host.focusPane(pane);
                }
            }.run,
        });
        errdefer self.editor_drop_target.deinit();
        self.services = .init(allocator);
        std.mem.swap(ServiceCollection, services, &self.services);
        errdefer self.services.deinit();
        _ = try self.services.set(@import("../vs/editor/contrib/wordHighlighter/browser/wordHighlighter.zig").session_service_id, &self.word_highlight_session);
        try self.initQuickAccess();
        errdefer self.text_model_resolver.bindWorkingCopyService(null) catch {};
        try self.initTaskService();
        try self.text_model_resolver.bindWorkingCopyService(&self.working_copy_service);
        self.git_commands = .{
            .allocator = allocator,
            .model = &self.git_model,
            .io = self.io,
            .snapshot_io = self.worker_io,
            .quick_input = self.quick_access.inputService(),
            .configuration = &self.configuration_api,
            .editors = &self.editor_api,
            .dialogs = &self.dialog_api,
            .publish_arena = std.heap.ArenaAllocator.init(allocator),
            .host = .{
                .context = self,
                .focus_editor = scmFocusEditor,
                .refresh_resources = scmRefresh,
                .did_run_operation = onScmOperation,
                .request_frame = requestWorkbenchFrame,
                .files_changed = struct {
                    fn run(context: *anyopaque, changes: []const @import("../vs/platform/files/common/files.zig").FileChange) void {
                        const host: *TerminalWorkbench = @ptrCast(@alignCast(context));
                        host.handleFileChanges(changes);
                    }
                }.run,
                .report_status = scmViewStatus,
                .working_text = struct {
                    fn get(context: *anyopaque, allocator_: Allocator, path: []const u8) !?[]u8 {
                        const host: *TerminalWorkbench = @ptrCast(@alignCast(context));
                        const input = host.findOpenInput(path) orelse return null;
                        var value = try input.document.model.getValue(.TextDefined, true);
                        defer value.deinit();
                        return try allocator_.dupe(u8, value.items);
                    }
                }.get,
                .has_diff = struct {
                    fn get(context: *anyopaque, path: []const u8, left: []const u8, right: []const u8) bool {
                        const host: *TerminalWorkbench = @ptrCast(@alignCast(context));
                        return (editor_service_mod.EditorService{ .part = host.part }).findDiffTab(path, left, right) != null;
                    }
                }.get,
                .open_snapshot = struct {
                    fn open(context: *anyopaque, path: []const u8, source: @import("../vs/editor/browser/widget/diffEditor/diffProviderFactoryService.zig").SnapshotSource, left: []const u8, right: []const u8) !void {
                        const host: *TerminalWorkbench = @ptrCast(@alignCast(context));
                        try host.openSnapshotDiff(path, source, left, right);
                    }
                }.open,
                .refresh = struct {
                    fn refresh(context: *anyopaque) void {
                        const host: *TerminalWorkbench = @ptrCast(@alignCast(context));
                        host.refreshGitStatus();
                        if (host.scm.history) |view| {
                            view.outdated = false;
                            view.refresh(.reload) catch {};
                        }
                    }
                }.refresh,
                .commit_input = struct {
                    fn commit(context: *anyopaque) void {
                        const host: *TerminalWorkbench = @ptrCast(@alignCast(context));
                        if (host.scm.changes) |view| _ = view.commitInput();
                    }
                }.commit,
                .selected_resource = struct {
                    fn selected(context: *anyopaque) ?*scm_common.ISCMResource {
                        const host: *TerminalWorkbench = @ptrCast(@alignCast(context));
                        const view = host.scm.changes orelse return null;
                        return view.selectedResource();
                    }
                }.selected,
                .open_active_diff = struct {
                    fn open(context: *anyopaque) !void {
                        const host: *TerminalWorkbench = @ptrCast(@alignCast(context));
                        const tab = host.activeTab() orelse return;
                        const diff = tab.diff orelse return;
                        try host.openPath(diff.model.modified_path);
                    }
                }.open,
            },
        };
        self.editor_opening = .{
            .copy_support = &self.copy_support,
            .configuration = &self.configuration_api,
            .theme_palette = &self.theme_palette,
            .external_opener = &self.external_opener,
            .allocator = allocator,
            .part = self.part,
            .group_actions = &self.group_actions,
            .editor_resolver = self.editor_resolver_api,
            .io = self.io,
            .view_factory = self.view_factory,
            .images = &self.images,
            .window_events = &self.window_events,
            .text_file_service = &self.text_file_service,
            .text_model_resolver = &self.text_model_resolver,
            .history = &self.history,
            .language_catalog = &self.language_catalog_api,
            .language_features = &self.language_features,
            .reload_jobs = .init(allocator),
            .host = .{
                .context = self,
                .configure_editor = struct {
                    fn configure(context: *anyopaque, editor: *Editor) void {
                        const host: *TerminalWorkbench = @ptrCast(@alignCast(context));
                        host.ensureConfiguration() catch {};
                        // File lifecycle (encoding/save/working copy) is attached
                        // by the workbench text model resolver when this editor's
                        // document is registered.
                        editor.document.label_service = host.label_api;
                        editor.attachCodeEditorService(host.code_editor_api, host.instantiation) catch {};
                        host.instantiation.invokeFunction(@import("../vs/workbench/workbench.common.main.zig").attachCodeEditorContributions, .{editor}) catch {};
                        editor.attachKeybindingDispatch(.{ .context = host, .dispatch = dispatchEditorKeybinding, .lookup = lookupEditorKeybinding });
                        if (host.paste_drop) |paste_drop| paste_drop.attach(editor) catch {};
                        host.configured_languages.applyToEditor(editor);
                        if (host.language_catalog_api) |catalog| editor.applyLanguageCatalog(catalog) catch {};
                        if (host.language_features) |features| editor.attachLanguageServices(features, host.marker_service, host.marker_decorations);
                        host.maybeStartJsonLanguageServer(editor);
                    }
                }.configure,
                .apply_editor_override = struct {
                    fn apply(context: *anyopaque, pane: *GroupPane, tab: *Tab, editor_id: []const u8) !void {
                        const host: *TerminalWorkbench = @ptrCast(@alignCast(context));
                        try host.applyEditorOverride(pane, tab, editor_id);
                    }
                }.apply,
                .configure_tab = struct {
                    fn rendererDeinit(context: *anyopaque) void {
                        const Renderer = @import("../vs/workbench/contrib/preferences/browser/settingsJsonRenderer.zig").Renderer;
                        const renderer: *Renderer = @ptrCast(@alignCast(context));
                        renderer.deinit();
                    }

                    fn configure(context: *anyopaque, tab: *Tab) void {
                        const host: *TerminalWorkbench = @ptrCast(@alignCast(context));
                        host.editor_configuration.applyToTab(tab);
                        if (host.json_features) |json| json.attachDocument(tab.editor.document);
                        if (host.markdown_features) |markdown| markdown.attachDocument(tab.editor.document);
                        host.attachLanguageContributionServices(tab);
                        if (tab.settings_json_renderer == null) {
                            if (host.configuration) |service| {
                                const Renderer = @import("../vs/workbench/contrib/preferences/browser/settingsJsonRenderer.zig").Renderer;
                                if (Renderer.attach(host.allocator, tab.editor, service.registry) catch null) |renderer| {
                                    tab.settings_json_renderer = .{ .context = renderer, .deinit = rendererDeinit };
                                }
                            }
                        }
                        host.instantiation.invokeFunction(@import("../vs/workbench/workbench.common.main.zig").attachDiffEditorContributions, .{tab}) catch {};
                        tab.attachDiffActionServices(host.clipboard_api, host.context_menu_api);
                        if (tab.diff != null) {
                            tab.attachDiffGutterServices(&host.menu_service, host.core.context_keys.getContext(), host.context_menu_api);
                        }
                    }
                }.configure,
                .configure_diff_widget = struct {
                    fn configure(context: *anyopaque, widget: *@import("../vs/workbench/browser/parts/editor/editorPane.zig").DiffWidget) !void {
                        const host: *TerminalWorkbench = @ptrCast(@alignCast(context));
                        host.editor_configuration.applyToDiffWidget(widget);
                        if (widget.native_input_services == null) {
                            widget.attachNativeInputServices(try @import("../vs/workbench/browser/parts/editor/editorPane.zig").MultiDiffBindingServices.create(host.allocator, widget, &host.window_events));
                        }
                        host.attachMultiDiffLanguageServices(widget);
                        try host.instantiation.invokeFunction(@import("../vs/workbench/workbench.common.main.zig").attachDiffWidgetContributions, .{widget});
                        widget.attachActionServices(host.clipboard_api, host.context_menu_api);
                        try widget.attachGutterServices(&host.menu_service, host.core.context_keys.getContext(), host.context_menu_api);
                    }
                }.configure,
                .dispose_diff_widget = struct {
                    fn dispose(context: *anyopaque, widget: *@import("../vs/workbench/browser/parts/editor/editorPane.zig").DiffWidget) void {
                        const host: *TerminalWorkbench = @ptrCast(@alignCast(context));
                        if (host.context_keys != null) {
                            host.workbench_context.detachEditor(widget.original_editor);
                            host.workbench_context.detachEditor(widget.modified_editor);
                        }
                        if (host.editor_status) |status| {
                            status.detachDisposedEditor(widget.original_editor);
                            status.detachDisposedEditor(widget.modified_editor);
                        }
                        if (host.outline_view) |view| {
                            view.detachDisposedEditor(widget.original_editor);
                            view.detachDisposedEditor(widget.modified_editor);
                        }
                    }
                }.dispose,
                .register_working_copy = struct {
                    fn register(context: *anyopaque, tab: *Tab) void {
                        const host: *TerminalWorkbench = @ptrCast(@alignCast(context));
                        host.registerWorkingCopy(tab);
                    }
                }.register,
                .change_working_copy = struct {
                    fn change(context: *anyopaque, document: *@import("../vs/editor/common/services/editorDocument.zig").EditorDocument, add: bool) void {
                        const host: *TerminalWorkbench = @ptrCast(@alignCast(context));
                        if (add) host.acquireWorkingDocument(document) else host.releaseWorkingDocument(document);
                    }
                }.change,
                .discard_tab = discardTransferPane,
                .request_close_editor = struct {
                    fn close(context: *anyopaque, group_id: editor_mod.GroupIdentifier, input: *EditorInput, preserve_focus: bool) !void {
                        const host: *TerminalWorkbench = @ptrCast(@alignCast(context));
                        const group = host.service.getGroup(group_id) orelse return;
                        const pane = host.part.viewForGroup(group) orelse return;
                        const tab = pane.tabForInput(input) orelse return;
                        try pane.closeEditorsWithOptions(&.{tab}, host.dialog_api, host.closeEditorHost(), .{ .preserve_focus = preserve_focus });
                    }
                }.close,
                .focus_editor = focusWindowEditor,
                .request_frame = requestWorkbenchFrame,
                .show_status = struct {
                    fn show(context: *anyopaque, message: []const u8) void {
                        const host: *TerminalWorkbench = @ptrCast(@alignCast(context));
                        host.setStatusHint("{s}", .{message});
                    }
                }.show,
            },
        };
        self.multi_diff_opening = .{
            .opening = &self.editor_opening,
            .services = .{
                .configuration = &self.configuration_api,
                .resolver = self.multi_diff_sources_api,
                .storage = &self.storage_api,
                .workspace = self.workspace,
                .lists = &self.lists,
                .menus = &self.menu_service,
                .context_keys = &self.core.context_keys,
                .context_menu = &self.context_menu_api,
            },
        };
        self.editor_opening.multi_diff_opener = self.multi_diff_opening.interface();
        try self.editor_opening.bindWorkingCopyFileService(self.working_copy_file_api, self.file_service_api);
        errdefer self.editor_opening.unbindWorkingCopyFileService();
        self.search_window = .{
            .bulk_edit = self.bulk_edit_api,
            .working_copies = &self.working_copy_service,
            .lists = &self.lists,
            .allocator = allocator,
            .io = self.io,
            .part = self.part,
            .workspace = self.workspace,
            .configuration = &self.configuration,
            .editor_opening = &self.editor_opening,
            .activity_service = &self.activity_service,
            .title_pane = &self.sidebar_part.pane,
            .dialog_service = &self.dialog_service,
            .window = &self.window_events,
            .host = .{
                .context = self,
                .ensure_configuration = struct {
                    fn run(context: *anyopaque) !void {
                        const host: *TerminalWorkbench = @ptrCast(@alignCast(context));
                        try host.ensureConfiguration();
                    }
                }.run,
                .configure_tab = struct {
                    fn run(context: *anyopaque, tab: *Tab) void {
                        const host: *TerminalWorkbench = @ptrCast(@alignCast(context));
                        host.editor_configuration.applyToTab(tab);
                    }
                }.run,
                .update_focus = struct {
                    fn run(context: *anyopaque) !void {
                        const host: *TerminalWorkbench = @ptrCast(@alignCast(context));
                        try host.updatePartFocus();
                    }
                }.run,
                .layout = struct {
                    fn run(context: *anyopaque) void {
                        const host: *TerminalWorkbench = @ptrCast(@alignCast(context));
                        host.layoutAll();
                    }
                }.run,
                .focus_editor = focusWindowEditor,
                .focus_result = struct {
                    fn run(context: *anyopaque) void {
                        const host: *TerminalWorkbench = @ptrCast(@alignCast(context));
                        host.setFocus(.editor);
                    }
                }.run,
            },
        };
        self.search_window.bindEditorFactory();
        self.symbol_navigation = .{
            .window = &self.window_events,
            .allocator = allocator,
            .arena = std.heap.ArenaAllocator.init(allocator),
            .quick_input = self.quick_access.inputService(),
            .language_features = &self.language_features,
            .host = .{
                .context = self,
                .active_editor = navigationActiveEditor,
                .workspace_root = struct {
                    fn root(context: *anyopaque) ?[]const u8 {
                        const host: *TerminalWorkbench = @ptrCast(@alignCast(context));
                        return host.workspaceFolderPath();
                    }
                }.root,
                .find_open_editor = struct {
                    fn find(context: *anyopaque, path: []const u8) ?*Editor {
                        const host: *TerminalWorkbench = @ptrCast(@alignCast(context));
                        return if ((editor_service_mod.EditorService{ .part = host.part }).findOpenFileTab(host.io, path)) |tab| tab.editor else null;
                    }
                }.find,
                .open_link = struct {
                    fn open(context: *anyopaque, link: languages.LocationLink) !void {
                        const host: *TerminalWorkbench = @ptrCast(@alignCast(context));
                        try host.navigateToLink(link, .{});
                    }
                }.open,
                .open_link_side = struct {
                    fn open(context: *anyopaque, link: languages.LocationLink) !void {
                        const host: *TerminalWorkbench = @ptrCast(@alignCast(context));
                        try host.code_editor_api.openCodeEditor(.{
                            .resource = try std.Uri.parse(link.uri),
                            .selection = link.target_selection_range,
                            .selection_utf16 = link.target_selection_range_utf16,
                            .pinned = true,
                            .side_by_side = true,
                        });
                    }
                }.open,
                .show_peek = struct {
                    fn show(context: *anyopaque, links: []const languages.LocationLink, anchor: @import("../vs/editor/common/core/position.zig").Position, title: []const u8) void {
                        const host: *TerminalWorkbench = @ptrCast(@alignCast(context));
                        host.showDefinitionsPeek(links, anchor, title);
                    }
                }.show,
                .close_peek = struct {
                    fn close(context: *anyopaque) void {
                        const host: *TerminalWorkbench = @ptrCast(@alignCast(context));
                        if (host.definitions_peek_owner == host.activeTab()) host.dismissDefinitionsPeek();
                    }
                }.close,
                .open_peek = struct {
                    fn open(context: *anyopaque) void {
                        const host: *TerminalWorkbench = @ptrCast(@alignCast(context));
                        if (host.definitions_peek_owner == host.activeTab()) if (host.definitions_peek) |peek| peek.openSelected();
                    }
                }.open,
            },
        };
        self.symbol_quick_access = .{
            .allocator = allocator,
            .arena = std.heap.ArenaAllocator.init(allocator),
            .quick_input = self.quick_access.inputService(),
            .language_features = &self.language_features,
            .host = .{
                .context = self,
                .active_editor = navigationActiveEditor,
                .outline_models = struct {
                    fn models(context: *anyopaque) ?*outline_model.OutlineModelService {
                        const host: *TerminalWorkbench = @ptrCast(@alignCast(context));
                        return if (host.outline_creator) |creator| creator.models else null;
                    }
                }.models,
                .reveal_editor = struct {
                    fn reveal(context: *anyopaque) void {
                        const host: *TerminalWorkbench = @ptrCast(@alignCast(context));
                        host.focusEditor();
                    }
                }.reveal,
            },
        };
        self.editors = .{ .part = self.part, .opening = &self.editor_opening };
        self.quick_diff = .{
            .allocator = allocator,
            .providers = self.scm.quick_diff_api.?.*,
            .models = self.scm.quick_diff_model_service.?,
            .editors = .{ .part = self.part },
            .configuration = self.configuration_api,
            .view_factory = self.view_factory,
            .quick_input = self.quick_access.inputService(),
            .menus = &self.menu_service,
            .context_keys = &self.core.context_keys,
        };
        try @import("../vs/workbench/workbench.common.main.zig").registerWorkbenchContributions(&self.contributions, &self.quick_diff);
        try self.editors.watchVisibleEditors(self.file_service_api, self.workspace);
        errdefer self.editors.disposeVisibleEditorWatches();
        self.files_change_listener = try self.file_service_api.on_did_files_change.listen(self, onWorkspaceFileChanges);
        return self;
    }

    pub fn startup(self: *TerminalWorkbench) !*InstantiationService {
        return self.core.startup(&self.services, .{
            .context = self,
            .part = self.part,
            .commands = &self.commands,
            .contributions = &self.contributions,
            .editor_factory_registry = if (self.previous_state) |previous| previous.registry else null,
            .lifecycle = &self.lifecycle,
            .notification_service = self.notification_service,
            .statusbar = &self.statusbar,
            .window = &self.window_events,
            .configuration = &self.configuration,
            .notification_host = .{
                .context = self,
                .request_frame = notificationFrame,
                .open_link = notificationOpenLink,
                .focus_editor = notificationFocusEditor,
            },
            .register_services = struct {
                fn run(context: *anyopaque) !void {
                    const host: *TerminalWorkbench = @ptrCast(@alignCast(context));
                    try host.registerNativeServices();
                }
            }.run,
            .register_commands = struct {
                fn run(context: *anyopaque) !void {
                    const host: *TerminalWorkbench = @ptrCast(@alignCast(context));
                    try host.registerActions();
                }
            }.run,
            .register_menus = struct {
                fn run(_: *anyopaque, menus: *@import("../vs/platform/actions/common/actions.zig").MenuRegistry) !void {
                    try @import("../vs/workbench/workbench.common.main.zig").registerMenus(menus);
                }
            }.run,
            .context_keys = struct {
                fn run(context: *anyopaque) !@import("../vs/platform/contextkey/common/contextkey.zig").IContextKeyService {
                    const host: *TerminalWorkbench = @ptrCast(@alignCast(context));
                    if (host.user_settings_paths.len > 0) try host.ensureConfiguration();
                    return (try host.ensureContextKeys()).interface();
                }
            }.run,
            .register_listeners = struct {
                fn run(context: *anyopaque) !void {
                    const host: *TerminalWorkbench = @ptrCast(@alignCast(context));
                    try host.registerNativeListeners();
                }
            }.run,
            .restore_editors = struct {
                fn run(context: *anyopaque) !void {
                    const host: *TerminalWorkbench = @ptrCast(@alignCast(context));
                    try host.restoreEditors();
                }
            }.run,
            .layout = struct {
                fn run(context: *anyopaque) void {
                    const host: *TerminalWorkbench = @ptrCast(@alignCast(context));
                    host.layoutAll();
                }
            }.run,
        });
    }

    fn notificationFrame(context: *anyopaque) void {
        const self: *TerminalWorkbench = @ptrCast(@alignCast(context));
        self.requestFrame();
    }
    fn notificationFocusEditor(context: *anyopaque) void {
        const self: *TerminalWorkbench = @ptrCast(@alignCast(context));
        self.focusEditor();
    }
    fn notificationOpenLink(context: *anyopaque, href: []const u8) !void {
        const self: *TerminalWorkbench = @ptrCast(@alignCast(context));
        if (std.mem.startsWith(u8, href, "command:")) {
            try self.commands.execute(href["command:".len..]);
        } else if (std.mem.startsWith(u8, href, "file://")) {
            self.requestOpenPath(href["file://".len..]);
        } else try self.external_opener.requestOpen(href);
    }

    fn registerNativeListeners(self: *TerminalWorkbench) !void {
        if (self.task_service) |service| {
            if (self.context_keys) |keys| {
                service.execution_context.bind(keys.interface()) catch {};
                service.bindContextKeys(keys.interface()) catch {};
            }
        }
        _ = try self.dialog_api.on_will_show_dialog.listenSignal(self, onDialogStateChanged);
        _ = try self.dialog_api.on_did_show_dialog.listenSignal(self, onDialogStateChanged);
        _ = try self.part.on_did_focus.listen(self, onEditorPartFocus);
        _ = try self.part.on_did_add_group.listenSignal(self, onEditorGroupsChanged);
        _ = try self.part.on_did_move_group.listenSignal(self, onEditorGroupsChanged);
        _ = try self.part.on_did_change_group_maximized.listenSignal(self, onEditorGroupsChanged);
        try self.markdown_previews.registerListeners();
        try self.history.registerListeners(.{
            .context = self,
            .context_keys = self.core.context_keys,
            .navigation = self.part.navigationHost(),
            .io = self.io,
            .open_path = struct {
                fn run(context: *anyopaque, path: []const u8) !void {
                    const host: *TerminalWorkbench = @ptrCast(@alignCast(context));
                    try host.openPath(path);
                }
            }.run,
            .focus_editor = struct {
                fn run(context: *anyopaque) void {
                    const host: *TerminalWorkbench = @ptrCast(@alignCast(context));
                    host.focusEditor();
                }
            }.run,
        });
        self.focus_subscriptions[0] = try self.service.on_did_active_editor_change.listenSignal(self, updatePartFocus);
        self.focus_subscriptions[1] = try self.service.on_did_visible_editors_change.listenSignal(self, updatePartFocus);
        self.focus_subscriptions[2] = try self.quick_input_api.on_show.listenSignal(self, updatePartFocus);
        self.focus_subscriptions[3] = try self.quick_input_api.on_hide.listenSignal(self, updatePartFocus);
        self.focus_subscriptions[4] = try self.activity_bar_part.on_did_change.listenSignal(self, updatePartFocus);
        self.activity_bar_subscription = try self.activity_service.on_did_change_activity.listenSignal(self, updateActivityBar);
        _ = try self.layout.on_did_change.listen(self, onGridChanged);
        self.menu_service.useContextService(self.context_keys.?);
        try self.part.attachTitleMenus(.{ .menus = &self.menu_service, .parent_context = self.core.context_keys.getContext(), .context = self, .request_frame = requestWorkbenchFrame });
        errdefer self.part.disposeTitleMenus();
        try self.panel_part.attachTitleMenu(&self.menu_service, self.core.context_keys.getContext());
        try self.panel_part.attachViewTitleMenu(BulkEditPane.ID, BulkEditPane.title_menu_id, &self.menu_service, self.core.context_keys.getContext());
        _ = try self.panel_part.on_did_change.listenSignal(self, struct {
            fn run(host: *TerminalWorkbench) !void {
                host.requestFrame();
            }
        }.run);
        const editor_service = @import("../vs/workbench/services/editor/browser/editorService.zig").EditorService{ .part = self.part };
        if (self.editor_status) |status| try status.bindActiveEditor(editor_service);
        if (self.media_status) |status| try status.bindActiveEditor(editor_service);
    }

    fn registerNativeServices(self: *TerminalWorkbench) !void {
        _ = try self.services.set(workspace_context.workspace_context_service_id, self.workspace);
        _ = try self.services.set(@import("../vs/editor/browser/config/tabFocus.zig").tab_focus_id, &self.tab_focus);
        _ = try self.tab_focus.on_did_change_tab_focus.listen(self, onTabFocusChanged);
        self.context_menu_api = self.context_menu_service.interface();
        _ = try self.services.set(context_menus.context_menu_service_id, &self.context_menu_api);
        _ = try self.services.set(@import("../vs/platform/contextview/browser/contextView.zig").context_view_service_id, &self.context_view_api);
        _ = try self.services.set(editor_resolver_common.editor_resolver_service_id, &self.editor_resolver_api);
        _ = try self.services.set(@import("../vs/platform/actionWidget/browser/actionWidget.zig").action_widget_service_id, &self.action_widget_api);
        _ = try self.services.set(@import("../vs/platform/clipboard/common/clipboardService.zig").clipboard_service_id, &self.clipboard_api);
        self.statusbar_api = self.statusbar.interface();
        _ = try self.services.set(statusbar_types.statusbar_service_id, &self.statusbar_api);
        self.sidebar_menus = .{
            .allocator = self.allocator,
            .sidebar = &self.sidebar_part,
            .descriptors = &self.view_descriptor_service,
            .context_menu = self.context_menu_api,
            .menus = &self.menu_service,
            .context_keys = &self.core.context_keys,
            .commands = &self.commands,
            .host = .{
                .context = self,
                .anchor = struct {
                    fn run(context: *anyopaque, id: []const u8) MenuAnchor {
                        const host: *TerminalWorkbench = @ptrCast(@alignCast(context));
                        return host.sidebarMenuAnchor(id);
                    }
                }.run,
            },
        };
        _ = try self.services.set(sidebar_part_mod.sidebar_view_menus_id, &self.sidebar_menus);
        self.list_api = self.lists.interface();
        _ = try self.services.set(@import("../vs/platform/list/browser/listService.zig").list_service_id, &self.list_api);
        self.list_search_api = .{ .context = self, .start_fn = startListSearch };
        _ = try self.services.set(list_service.list_search_service_id, &self.list_search_api);

        self.lifecycle_api = self.lifecycle.interface();
        self.layout_api = self.layout.interface();
        self.pane_composite_service = .{
            .sidebar = &self.sidebar_part,
            .panel = &self.panel_part,
            .host = .{ .context = self, .open = openNativePaneComposite },
        };
        self.pane_composite_api = self.pane_composite_service.interface();
        _ = try self.services.set(@import("../vs/workbench/services/panecomposite/browser/panecomposite.zig").pane_composite_part_service_id, &self.pane_composite_api);
        self.layout.pane_composite_service = self.pane_composite_api;
        self.layout.view_descriptor_service = &self.view_descriptor_service;
        self.window_views.attach(self.pane_composite_api, self.layout_api);
        self.window_views.panel = &self.panel_part;
        for ([_]ViewRegistration{
            ViewRegistration.valueSlot(MarkersView, &self.problems_view, .{ .container = PROBLEMS_CONTAINER_ID }),
            ViewRegistration.valueSlot(@import("../vs/workbench/contrib/output/browser/outputView.zig").OutputViewPane, &self.output_view, .{ .container = @import("../vs/workbench/services/output/common/output.zig").OUTPUT_VIEW_ID }),
            ViewRegistration.valueSlot(Repl, &self.repl_view, .{ .container = DEBUG_PANEL_ID }),
            ViewRegistration.valueSlot(BulkEditPane, &self.bulk_edit_preview, .{ .container = BulkEditPane.ID }),
            ViewRegistration.pointerSlot(SearchView, &self.search_window.view, .{ .container = "search" }),
            ViewRegistration.pointerSlot(Sidebar, &self.sidebar, .{ .descriptor = "explorer" }),
            ViewRegistration.pointerSlot(OutlinePane, &self.outline_view, .{ .descriptor = "outline" }),
            ViewRegistration.pointerSlot(scm_view_mod.SCMViewPane, &self.scm.changes, .{ .descriptor = "changes" }),
            ViewRegistration.pointerSlot(scm_history_view_mod.SCMHistoryViewPane, &self.scm.history, .{ .descriptor = "graph" }),
            ViewRegistration.pointerSlot(extensions_views.ExtensionsListView, &self.extensions_list, .{ .container = extensions_views.ExtensionsListView.ID }),
        }) |registration| try self.window_views.registerView(registration);
        self.views_api = self.window_views.interface();
        self.output_view = .{ .service = &self.output_service, .views = self.views_api, .pane = &self.panel_part.pane, .layout = self.layout_api, .host = .{ .context = self, .changed = outputViewChanged, .open_path = openOutputPathHost }, .quick_input = self.quick_access.inputService() };
        errdefer {
            self.output_view.?.deinit();
            self.output_view = null;
        }
        try self.output_view.?.attach();
        self.repl_view = .{};
        _ = try self.services.set(views_service.views_service_id, &self.views_api);
        self.editor_groups_api = self.part.interface();
        _ = try self.services.set(editor_groups.editor_groups_service_id, &self.editor_groups_api);
        _ = try self.services.set(code_editor_service.code_editor_service_id, &self.code_editor_api);
        self.code_editors.opening = .{ .context = &self.editor_opening, .open = editor_service_mod.EditorOpening.requestOpenCodeEditor };
        self.editor_opening.panes = &self.editor_panes;
        self.part.attachPaneRegistry(&self.editor_panes);
        try self.editor_panes.registerEditorPane(self.multi_diff_opening.descriptor());
        try self.editor_panes.registerEditorPane(@import("../vs/workbench/contrib/mediaPreview/browser/imagePreviewPane.zig").descriptor(&self.editor_opening));
        try self.editor_panes.registerEditorPane(@import("../vs/workbench/contrib/terminal/browser/terminalEditor.zig").descriptor(&self.editor_opening));
        try @import("../vs/workbench/contrib/searchEditor/browser/searchEditor.contribution.zig").registerPane(&self.editor_opening, &self.editor_panes, &self.icon_registry);
        self.extension_editor_factory = .{ .opening = &self.editor_opening, .service = &self.extensions_service, .clipboard = self.clipboard_api };
        try self.extension_editor_factory.register(&self.editor_panes, &self.icon_registry);
        self.settings_editor_factory = .{
            .opening = &self.editor_opening,
            .context_changed = struct {
                fn changed(context: *anyopaque) void {
                    const host: *TerminalWorkbench = @ptrCast(@alignCast(context));
                    host.updateContextKeys();
                }
            }.changed,
        };
        try self.settings_editor_factory.register(&self.editor_panes, &self.icon_registry);
        self.editor_api = self.editors.interface();
        self.language_status_api = self.language_status.interface();
        _ = try self.services.set(@import("../vs/workbench/services/languageStatus/common/languageStatusService.zig").language_status_service_id, &self.language_status_api);
        self.language_status_contribution = try @import("../vs/workbench/contrib/languageStatus/browser/languageStatus.zig").LanguageStatusContribution.create(self.allocator, self.language_status_api, &self.statusbar, self.editors);
        errdefer {
            self.language_status_contribution.?.deinit();
            self.language_status_contribution = null;
        }
        _ = try self.services.set(@import("../vs/workbench/services/editor/common/editorService.zig").editor_service_id, &self.editor_api);
        const scm_view = try self.scm.ensureViewService(self.editor_api);
        _ = try self.services.set(@import("../vs/workbench/contrib/scm/common/scm.zig").scm_view_service_id, scm_view);
        _ = try self.services.set(@import("../vs/workbench/contrib/scm/common/scm.zig").scm_service_id, try self.scm.ensureService());
        _ = try scm_view.on_did_change_active_repository.listen(self, onActiveScmRepositoryChanged);
        _ = try self.services.set(@import("../vs/platform/files/common/files.zig").file_service_id, &self.file_service_api);
        _ = try self.services.set(@import("../vs/workbench/services/workingCopy/common/workingCopyFileService.zig").working_copy_file_service_id, &self.working_copy_file_api);
        _ = try self.services.set(@import("../vs/editor/common/services/resolverService.zig").text_model_service_id, &self.text_model_api);
        self.opener_api = (editor_service_mod.EditorOpening.OpenerAdapter{ .opening = &self.editor_opening }).interface();
        self.keybinding_labels = .{ .context = self, .lookup = lookupCommandLabel };
        self.inlay_menu = .{ .context = self, .show = inlayHintMenu };
        _ = try self.services.set(@import("../vs/platform/opener/common/opener.zig").opener_service_id, &self.opener_api);
        _ = try self.services.set(@import("../vs/platform/actions/common/menuService.zig").menu_service_id, &self.menu_service);
        _ = try self.services.set(context_key_mod.context_key_service_id, &self.core.context_keys);
        _ = try self.services.set(@import("../vs/platform/keybinding/common/keybinding.zig").command_labels_id, &self.keybinding_labels);
        _ = try self.services.set(@import("../vs/editor/contrib/inlayHints/browser/inlayHintsController.zig").label_menu_id, &self.inlay_menu);
        self.provider_command_api = self.providerCommandHost();
        _ = try self.services.set(@import("../vs/editor/common/languages.zig").provider_command_host_id, &self.provider_command_api);
        _ = try self.services.set(@import("../vs/editor/browser/services/bulkEditService.zig").bulk_edit_service_id, &self.bulk_edit_api);
        _ = try self.services.set(@import("../vs/editor/common/services/modelService.zig").model_service_id, &self.model_service_api);
        _ = try self.services.set(@import("../vs/workbench/contrib/scm/common/quickDiff.zig").quick_diff_service_id, self.scm.quick_diff_api.?);
        _ = try self.services.set(@import("../vs/workbench/contrib/scm/browser/quickDiffModel.zig").quick_diff_model_service_id, self.scm.quick_diff_model_api.?);
        _ = try self.services.set(@import("../vs/workbench/contrib/multiDiffEditor/browser/multiDiffSourceResolverService.zig").multi_diff_source_resolver_service_id, &self.multi_diff_sources_api);
        self.diff_commands = .{
            .editor_service = &self.editors,
            .snapshot_provider = .{ .context = &self.git_commands, .refresh = @import("../extensions/git/src/commands.zig").CommandContribution.refreshSnapshot },
        };
        self.diff_commands_api = self.diff_commands.interface();
        _ = try self.services.set(@import("../vs/workbench/browser/parts/editor/diffEditorCommandsService.zig").diff_editor_commands_service_id, &self.diff_commands_api);
        self.preferences = .{ .allocator = self.allocator, .editor_service = &self.editor_api, .text_file_service = &self.text_file_service, .settings_paths = &self.user_settings_paths, .keybindings_paths = &self.user_keybindings.paths, .configuration = if (self.configuration) |service| service.interface() else null, .registry = if (self.configuration) |service| service.registry else null, .workspace = self.workspace, .clipboard = self.clipboard_api, .context_menu = self.context_menu_api, .default_keybindings_content = .{ .context = self, .get = defaultKeybindingsContent }, .io = self.io };
        self.preferences_api = self.preferences.interface();
        _ = try self.services.set(@import("../vs/workbench/services/preferences/common/preferences.zig").preferences_service_id, &self.preferences_api);
        self.dialog_api = self.dialog_service.interface();
        _ = try self.services.set(dialogs.dialog_service_id, &self.dialog_api);
        self.shutdown_tracker = try WorkingCopyBackupTracker.init(self.allocator, &self.working_copy_service, &self.lifecycle, self.dialog_api);
        errdefer if (self.shutdown_tracker) |tracker| {
            tracker.deinit();
            self.shutdown_tracker = null;
        };
        _ = try self.lifecycle.on_before_shutdown.listen(&self.text_model_resolver, @TypeOf(self.text_model_resolver).onBeforeShutdown);

        _ = try self.services.set(@import("../vs/workbench/services/environment/common/environmentService.zig").workbench_environment_service_id, &self.environment_api);
        self.configuration_api = self.configuration_binding.interface();
        self.text_model_resolver.undo_store.?.configuration_service = self.configuration_api;
        self.bulk_edit_service.file_services.?.configuration_service = self.configuration_api;
        _ = try self.services.set(@import("../vs/platform/configuration/common/configuration.zig").configuration_service_id, &self.configuration_api);
        try self.accessible_view.bindServices(self.configuration_api, self.editor_api, self.clipboard_api);
        _ = try self.services.set(@import("../vs/platform/accessibility/browser/accessibleView.zig").accessible_view_service_id, &self.accessible_view_api);
        self.host_api = self.host_service.interface();
        self.host_api.request_reload = .{ .context = self, .run = requestReload };
        if (self.working_copy_backups) |backups| {
            const tracker = try @import("../vs/workbench/services/workingCopy/common/workingCopyBackupTracker.zig").BackupTracker.init(self.allocator, &self.working_copy_service, backups, &self.window_events, &self.files_configuration);
            try self.shutdown_tracker.?.attachBackups(tracker, self.notification_api);
        }
        self.host_api.open_window_context = self;
        self.host_api.open_window_fn = openWindowTarget;
        _ = try self.services.set(@import("../vs/workbench/services/filesConfiguration/common/filesConfigurationService.zig").service_id, &self.files_configuration);
        _ = try self.services.set(@import("../vs/workbench/services/history/browser/historyService.zig").history_service_id, &self.history);
        self.storage_api = self.notification_storage.interface();
        if (self.task_service) |service| service.loadRecentTasks();
        self.panel_part.attachWindow(&self.window_events);
        self.panel_part.attachStorage(self.storage_api);
        try self.panel_part.restoreCompositeBarOrder();
        self.syncPanelContainerVisibility() catch {};
        self.history.setStorageService(self.storage_api);
        for (self.workspace.getWorkspace().folders.items) |folder| try @import("../vs/platform/workspaces/common/workspaces.zig").record(self.allocator, self.storage_api, .{ .kind = .folder, .path = folder.resource });
        _ = try self.services.set(@import("../vs/workbench/services/host/browser/host.zig").host_service_id, &self.host_api);
        _ = try self.services.set(storage_mod.storage_service_id, &self.storage_api);
        _ = try self.services.set(@import("../vs/platform/label/common/label.zig").label_service_id, &self.label_api);
        self.bulk_edit_preview_contribution = .{ .allocator = self.allocator, .views_service = self.views_api, .panes = self.pane_composite_api, .layout = self.layout_api, .editors = self.editor_api, .dialogs = self.dialog_api };
        self.bulk_edit_preview = BulkEditPane.init(self.allocator, .{ .files = self.file_service_api, .models = self.model_service_api, .text = self.text_model_api, .editors = self.editor_api, .window = &self.window_events, .dialogs = self.dialog_api, .storage = self.storage_api, .menus = &self.menu_service, .context_menu = self.context_menu_api }, .{ .context = self, .changed = requestWorkbenchFrame, .finished = struct {
            fn finish(context: *anyopaque) void {
                const host: *TerminalWorkbench = @ptrCast(@alignCast(context));
                if (host.bulk_edit_preview_contribution) |*contribution| contribution.onPaneFinished();
            }
        }.finish });
        try self.bulk_edit_preview_contribution.?.register(self.bulk_edit_api);
        self.terminal_action_services = @import("workbenchServices.zig").terminalActionServices(self);
        self.github_publish = .{
            .allocator = self.allocator,
            .io = self.io,
            .repository = &self.git_model.repository,
            .workspace = &self.workspace,
            .terminal = &self.terminal_action_services,
            .status_context = self,
            .report_status = scmViewStatus,
        };
        _ = try self.services.set(terminal_actions.terminal_action_services_id, &self.terminal_action_services);
        _ = try self.services.set(lifecycle_mod.lifecycle_service_id, &self.lifecycle_api);
        _ = try self.services.set(@import("../vs/platform/notification/common/notification.zig").notification_service_id, &self.notification_api);
    }

    fn restoreEditors(self: *TerminalWorkbench) !void {
        const states: []const editor_groups.SerializedEditorViewState = if (self.previous_state) |previous| if (previous.data) |data| blk: {
            try self.service.restoreSerializedEditors(data, previous.registry);
            break :blk data.editor_view_states;
        } else &.{} else &.{};
        self.previous_state = null;
        const panes = @import("../vs/workbench/browser/parts/editor/editorRestoration.zig").RestoredEditorPanes{
            .window = &self.window_events,
            .view_factory = self.view_factory,
            .io = self.io,
            .width = self.cols,
            .height = @max(self.rows -| 2, 1),
            .images = &self.images,
            .history = self.history.interface(),
            .working_copies = &self.working_copy_service,
            .diff_options = @import("../vs/workbench/browser/parts/editor/textDiffEditor.zig").computeConfiguration(self.configuration_api),
            .editor_view_states = states,
            .share_view_state = self.configuration_api.getBool("workbench.editor.sharedViewState", false),
            .registry = &self.editor_panes,
            .on_restore = .{ .context = &self.editor_opening, .run = struct {
                fn configure(context: *anyopaque, tab: *Tab) !void {
                    const opening: *editor_service_mod.EditorOpening = @ptrCast(@alignCast(context));
                    try opening.configureRestoredTab(tab);
                }
            }.configure },
        };
        try self.part.restoreEditors(panes);
    }

    pub fn createFileSerializer(self: *TerminalWorkbench) FileEditorSerializer {
        var serializer = FileEditorSerializer.init(self.allocator, self.io, self.cols, self.editorContentHeight());
        serializer.undo_store = self.text_model_resolver.undo_store;
        return serializer;
    }

    fn initShellModels(self: *TerminalWorkbench, parent: *ui.Node, options: IWorkbenchOptions, has_previous_state: bool) !void {
        self.lists = .init(self.allocator);
        errdefer self.lists.deinit();
        self.list_search = .{};
        self.host_service = .init(self.allocator, .{ .context = self, .run = requestQuit });
        errdefer self.host_service.deinit();
        self.dialog_service = .init(self.allocator);
        errdefer self.dialog_service.deinit();
        self.dialog_handler = try @import("../vs/workbench/browser/parts/dialogs/dialog.web.contribution.zig").DialogHandlerContribution.create(self.allocator, &self.dialog_service.model);
        errdefer self.dialog_handler.destroy();
        self.problems_view = null;
        self.bulk_edit_preview = null;
        self.bulk_edit_preview_contribution = null;
        self.marker_listener = null;
        self.markers_status = null;
        self.range_highlights = null;
        try @import("../vs/editor/editor.all.zig").registerStylesheets(parent.document);
        self.core = workbench_core.Workbench.init(self.allocator, parent, options, has_previous_state);
        self.layout = &self.core.layout;
        self.instantiation = &self.core.instantiation;
        self.layout.zen_host = .{
            .context = self,
            .get_configuration = readZenModeConfiguration,
            .get_centered_options = centeredEditorOptions,
            .configured_visible = configuredPartVisible,
            .get_focused_part = focusedLayoutPart,
            .focus_part = focusLayoutPart,
            .apply_line_numbers = applyZenLineNumbers,
        };
        errdefer self.core.deinit();
        self.titlebar_part = TitlebarPart.init(self.allocator);
        errdefer self.titlebar_part.base.deinit();
        self.activity_bar_part = ActivityBarPart.init(self.allocator);
        errdefer self.activity_bar_part.deinit();
        self.sidebar_part = SidebarPart.init(self.allocator, self.async_io);
        errdefer self.sidebar_part.deinit();
        self.sidebar_part.attachActivityBar(&self.activity_bar_part);
        self.panel_part = PanelPart.init(self.allocator);
        errdefer self.panel_part.deinit();
        self.sidebar_part.base.resize_primary = SidebarPart.resizeWidth;
        const layout_service = self.layout.interface();
        try self.titlebar_part.base.register(layout_service);
        try self.sidebar_part.base.register(layout_service);
        try self.panel_part.base.register(layout_service);
        try self.activity_bar_part.base.register(layout_service);
        self.view_containers_registry = views_mod.ViewContainersRegistry.init(self.allocator);
        errdefer self.view_containers_registry.deinit();
        self.views_registry = .init(self.allocator);
        errdefer self.views_registry.deinit();
        self.view_descriptor_service = ViewDescriptorService.init(self.allocator, &self.view_containers_registry);
        errdefer self.view_descriptor_service.deinit();
        self.window_views = ViewsService.init(self.allocator, &self.view_descriptor_service, &self.sidebar_part);
        self.window_views.activity_bar = &self.activity_bar_part;
        errdefer self.window_views.deinit();
        self.view_descriptor_service.views_registry = &self.views_registry;
        try self.view_descriptor_service.attach();
        _ = try self.view_descriptor_service.on_did_change_container.listen(self, onViewContainerChanged);
        self.debug_service = .init(self.allocator, self.io);
        errdefer self.debug_service.deinit();
        self.testing_service = .init(self.allocator, self.io);
        errdefer self.testing_service.deinit();
        self.notification_storage = try storage_mod.StorageService.init(self.allocator);
        errdefer self.notification_storage.deinit();
        self.secret_backend = null;
        if (options.application_storage_path) |path| if (std.fs.path.dirname(path)) |directory| {
            const secret_path = try std.fs.path.join(self.allocator, &.{ directory, "secrets.json" });
            defer self.allocator.free(secret_path);
            self.secret_backend = try secret_backend_mod.FileSecretBackend.init(self.allocator, self.io, secret_path);
        };
        errdefer if (self.secret_backend) |*backend| backend.deinit();
        self.secrets_service = try secrets_mod.SecretStorageService.init(self.allocator, if (self.secret_backend) |*backend| backend.backend() else null);
        errdefer self.secrets_service.deinit();
        if (options.application_storage_path) |path| self.notification_storage.attachApplicationStorage(self.io, path) catch |err| std.log.scoped(.storage).warn("Application storage unavailable: {s}", .{@errorName(err)});
        if (options.profile_storage_path) |path| self.notification_storage.attachProfileStorage(self.io, path) catch |err| std.log.scoped(.storage).warn("Profile storage unavailable: {s}", .{@errorName(err)});
        if (options.workspace_storage_path) |path| self.notification_storage.attachWorkspaceStorage(self.io, path) catch |err| std.log.scoped(.storage).warn("Workspace storage unavailable: {s}", .{@errorName(err)});
        self.notification_storage.initialize();
        self.notification_service = try @import("../vs/workbench/services/notification/common/notificationService.zig").NotificationService.create(self.allocator, self.notification_storage);
        errdefer self.notification_service.deinit();
        self.notification_api = self.notification_service.interface();
        self.text_file_service.notifications = self.notification_api;
        self.layout.notification_service = self.notification_api;
        self.statusbar = try StatusbarService.init(self.allocator);
        errdefer self.statusbar.deinit();
        self.progress_service = .{ .allocator = self.allocator, .notifications = self.notification_api, .statusbar = &self.statusbar, .window = &self.window_events, .changed = .{ .context = self, .run = progressChanged } };
        errdefer self.progress_service.deinit();
        self.language_status = .init(self.allocator);
        errdefer self.language_status.deinit();
        self.language_status_contribution = null;
        try self.statusbar.main_part.base.register(layout_service);
        self.activity_service = ActivityService.init(self.allocator);
        errdefer self.activity_service.deinit();
        const scm_api = try self.scm.ensureService();
        errdefer self.scm.deinit();
        _ = try self.scm.ensureQuickDiffServices(&self.window_events, self.text_model_api, self.notification_storage);
        const sources = @import("../vs/workbench/contrib/multiDiffEditor/browser/multiDiffSourceResolverService.zig");
        self.multi_diff_sources = sources.MultiDiffSourceResolverService.init(self.allocator);
        errdefer self.multi_diff_sources.deinit();
        self.multi_diff_sources_api = self.multi_diff_sources.interface();
        self.scm_multi_diff_resolvers = try @import("../vs/workbench/contrib/multiDiffEditor/browser/scmMultiDiffSourceResolver.zig").ScmMultiDiffSourceResolverContribution.create(self.allocator, scm_api.*, &self.activity_service, self.multi_diff_sources_api);
        errdefer self.scm_multi_diff_resolvers.dispose();

        try self.layout.setSize(.sidebar, 28);

        for (activity_bar_mod.default_activities) |activity| {
            try self.activity_bar_part.addActivity(activity);
        }
        try self.activity_bar_part.setVisible(true);

        try @import("../vs/workbench/workbench.common.main.zig").registerViewContainers(&self.view_containers_registry, &self.icon_registry);
        try @import("../vs/workbench/workbench.common.main.zig").registerViews(&self.views_registry);
        try @import("../vs/workbench/browser/parts/paneCompositePartService.zig").PaneCompositePartService.populateParts(&self.sidebar_part, &self.panel_part, &self.view_descriptor_service);
        self.testing_contribution = try @import("../vs/workbench/contrib/testing/browser/testing.contribution.zig").TestingContribution.create(self.allocator, &self.testing_service, &self.window_views, &self.window_events, .{ .context = self, .changed = requestWorkbenchFrame, .open_test = openTestingLocation });
        errdefer self.testing_contribution.deinit();
        try self.initExplorerContainer();
        try self.sidebar_part.setWidth(28);
        try self.initStatusHint();
    }

    /// Port of the Explorer viewlet's two stacked views. Upstream registers
    /// Explorer and Outline in the Explorer view container; the terminal
    /// `ViewPaneContainer` renders their section headers and splits the body.
    fn initExplorerContainer(self: *TerminalWorkbench) !void {
        const model = try self.allocator.create(view_container_model_mod.ViewContainerModel);
        errdefer self.allocator.destroy(model);
        model.* = view_container_model_mod.ViewContainerModel.init(self.allocator, .{
            .id = "explorer",
            .title = "Explorer",
            .icon = "E",
        });
        errdefer model.deinit();

        const panes = try self.allocator.alloc(view_pane_container_mod.Pane, 4);
        errdefer self.allocator.free(panes);
        panes[0] = .{
            .id = "explorer",
            .title = "Explorer",
            .context = self,
            .mount = explorerPaneMount,
            .render_body = explorerPaneRenderBody,
            .handle_key = explorerPaneHandleKey,
            .set_focused = struct {
                fn run(context: *anyopaque, focused: bool) void {
                    const host: *TerminalWorkbench = @ptrCast(@alignCast(context));
                    if (host.sidebar) |pane| pane.setPaneFocused(focused);
                }
            }.run,
            .handle_mouse = explorerPaneHandleMouse,
            .title_actions = explorerPaneTitleActions,
            .set_body_visible = explorerPaneBodyVisible,
        };
        panes[1] = .{
            .id = "outline",
            .title = "Outline",
            .context = self,
            .mount = outlinePaneMount,
            .render_body = outlinePaneRenderBody,
            .handle_key = outlinePaneHandleKey,
            .set_focused = struct {
                fn run(context: *anyopaque, focused: bool) void {
                    const host: *TerminalWorkbench = @ptrCast(@alignCast(context));
                    if (host.outline_view) |pane| pane.setPaneFocused(focused);
                }
            }.run,
            .handle_mouse = outlinePaneHandleMouse,
            .title_actions = outlinePaneTitleActions,
            .overflow_action_id = OutlinePane.more_actions_id,
            .set_visible = outlinePaneViewVisible,
            .set_body_visible = outlinePaneBodyVisible,
            .append_secondary_actions = struct {
                fn run(context: *anyopaque, menu: *Menu, service: *@import("../vs/platform/actions/common/menuService.zig").MenuService, keys: @import("../vs/platform/contextkey/common/contextkey.zig").IContext) !void {
                    const host: *TerminalWorkbench = @ptrCast(@alignCast(context));
                    if (host.outline_view) |view| try @import("../vs/workbench/contrib/outline/browser/outlineActions.zig").appendSecondary(menu, service, keys, &view.view_state);
                }
            }.run,
        };
        panes[2] = .{
            .id = "changes",
            .title = "Changes",
            .context = self,
            .mount = scmChangesMount,
            .render_body = scmChangesRenderBody,
            .handle_key = scmChangesHandleKey,
            .set_focused = struct {
                fn run(context: *anyopaque, focused: bool) void {
                    const host: *TerminalWorkbench = @ptrCast(@alignCast(context));
                    if (host.scm.changes) |pane| pane.setPaneFocused(focused);
                }
            }.run,
            .handle_mouse = scmChangesHandleMouse,
            .title_actions = scmChangesTitleActions,
            .overflow_action_id = scm_view_mod.CHANGES_MENU_ACTION_ID,
            .append_secondary_actions = struct {
                fn run(context: *anyopaque, menu: *Menu, service: *@import("../vs/platform/actions/common/menuService.zig").MenuService, keys: @import("../vs/platform/contextkey/common/contextkey.zig").IContext) !void {
                    const host: *TerminalWorkbench = @ptrCast(@alignCast(context));
                    if (host.scm.changes) |view| try scm_view_mod.appendSecondary(menu, service, keys, view);
                }
            }.run,
        };
        panes[3] = .{
            .id = "graph",
            .title = "Graph",
            .context = self,
            .mount = scmHistoryMount,
            .render_body = scmHistoryRenderBody,
            .handle_key = scmHistoryHandleKey,
            .set_focused = struct {
                fn run(context: *anyopaque, focused: bool) void {
                    const host: *TerminalWorkbench = @ptrCast(@alignCast(context));
                    if (host.scm.history) |pane| pane.setPaneFocused(focused);
                }
            }.run,
            .handle_mouse = scmHistoryHandleMouse,
            .title_actions = scmHistoryTitleActions,
            .overflow_action_id = scm_history_view_mod.GRAPH_MENU_ACTION_ID,
            .append_secondary_actions = struct {
                fn run(context: *anyopaque, menu: *Menu, service: *@import("../vs/platform/actions/common/menuService.zig").MenuService, keys: @import("../vs/platform/contextkey/common/contextkey.zig").IContext) !void {
                    const host: *TerminalWorkbench = @ptrCast(@alignCast(context));
                    if (host.scm.history) |view| try scm_history_view_mod.appendSecondary(menu, service, keys, view);
                }
            }.run,
            .show_actions = .when_expanded,
        };
        for (panes) |*pane| pane.run_title_action = runPaneTitleAction;
        const container = try self.sidebar_part.createViewPaneContainer(&self.view_descriptor_service, model, panes);
        self.explorer_panes = panes;
        self.explorer_view_model = model;
        self.explorer_container = container;
    }

    fn initStatusHint(self: *TerminalWorkbench) !void {
        // VS Code's status bar has no quit hint. The entry is kept for the
        // Source Control messages set through `status_hint_accessor`, but it
        // starts empty: the status bar and focus navigation skip empty
        // entries, so it only appears once a message replaces the text.
        self.status_hint_accessor = try self.statusbar.addEntry(.{
            .name = "Source Control",
            .text = "",
        }, "workbench.hint", .right, .{ .number = 0 });
        self.markers_status = try MarkersStatusBar.init(self.allocator, &self.statusbar);
        if (self.task_service) |service| self.task_status = try @import("../vs/workbench/contrib/tasks/browser/task.contribution.zig").TaskStatusBar.init(self.allocator, &self.statusbar, service);
    }

    fn deinitBulkEditPreview(self: *TerminalWorkbench) void {
        if (self.bulk_edit_preview) |*pane| pane.deinit();
        self.bulk_edit_preview = null;
        if (self.bulk_edit_preview_contribution) |*contribution| contribution.deinit();
        self.bulk_edit_preview_contribution = null;
    }

    fn deinitShellModels(self: *TerminalWorkbench) void {
        extensions_view_host.detach(self);
        self.testing_contribution.deinit();
        self.deinitBulkEditPreview();
        self.lists.deinit();
        self.core.disposeListeners();
        // Unregister before the panel and Problems views are disposed: later
        // owners (e.g. Markdown features) clear their markers during deinit.
        if (self.marker_listener) |listener| {
            if (self.marker_service) |service| service.on_marker_changed.unlisten(listener);
            self.marker_listener = null;
        }
        self.dialog_handler.destroy();
        self.dialog_service.deinit();
        if (self.problems_view) |*view| {
            view.deinit();
            self.problems_view = null;
        }
        if (self.range_highlights) |highlights| {
            highlights.destroy();
            self.range_highlights = null;
        }
        if (self.markers_status) |status| {
            status.deinit();
            self.markers_status = null;
        }
        if (self.task_status) |status| {
            status.deinit();
            self.task_status = null;
        }
        if (self.explorer_container) |container| {
            self.sidebar_part.disposeViewPaneContainer(&self.view_descriptor_service, container);
            self.explorer_container = null;
        }
        if (self.explorer_view_model) |model| {
            model.deinit();
            self.allocator.destroy(model);
            self.explorer_view_model = null;
        }
        if (self.explorer_panes) |panes| {
            self.allocator.free(panes);
            self.explorer_panes = null;
        }
        self.scm_multi_diff_resolvers.dispose();
        self.multi_diff_sources.deinit();
        self.scm.deinit();
        self.activity_service.deinit();
        self.core.disposeNotifications();
        self.host_service.deinit();
        if (self.task_service) |service| {
            service.deinit();
            self.allocator.destroy(service);
            self.task_service = null;
        }
        if (self.task_user_tasks_path) |path| {
            self.allocator.free(path);
            self.task_user_tasks_path = null;
        }
        var terminal_keys = self.task_terminal_ids.keyIterator();
        while (terminal_keys.next()) |key| self.allocator.free(key.*);
        self.task_terminal_ids.deinit(self.allocator);
        if (self.output_view) |*view| view.deinit();
        self.output_view = null;
        if (self.repl_view) |*view| view.deinit();
        self.repl_view = null;
        self.language_status.deinit();
        self.progress_service.deinit();
        self.statusbar.deinit();
        self.notification_service.deinit();
        self.secrets_service.deinit();
        if (self.secret_backend) |*backend| backend.deinit();
        self.testing_service.deinit();
        self.debug_service.deinit();
        self.panel_part.deinit();
        self.window_views.deinit();
        self.sidebar_part.deinit();
        self.view_descriptor_service.deinit();
        self.views_registry.deinit();
        self.view_containers_registry.deinit();
        self.activity_bar_part.deinit();
        self.titlebar_part.base.deinit();
        self.core.dispose();
    }

    fn initQuickAccess(self: *TerminalWorkbench) !void {
        self.view_state_storage = null;
        self.sidebar_action_anchor = null;
        self.history = HistoryService.init(self.allocator);
        errdefer self.history.deinit();
        self.history.setExcludeProvider(.{ .context = self, .get = historyGetExcludes });
        self.history.setWorkspaceContext(self.workspace);
        self.history_initialized = true;

        self.commands = CommandRegistry.init(self.allocator);
        errdefer self.commands.deinit();
        self.editor_bindings = @import("../vs/platform/keybinding/common/keybindingsRegistry.zig").KeybindingsRegistry.init(self.allocator);
        errdefer self.editor_bindings.deinit();
        // Upstream registers every `kbOpts` with the KeybindingsRegistry when
        // its command registers. The terminal's built-in editor commands are
        // static, so register their declarations here, before any keybinding
        // service or menu label lookup can capture a snapshot.
        for (@import("../vs/editor/editor.all.zig").shortcut_commands) |action| {
            for (action.keybindings) |rule| {
                var keybinding = rule;
                keybinding.id = action.id;
                _ = try self.editor_bindings.registerKeybindingRule(keybinding);
            }
        }
        for (@import("../vs/editor/contrib/clipboard/browser/clipboard.zig").editor_keybindings) |rule| {
            _ = try self.editor_bindings.registerKeybindingRule(rule);
        }
        self.working_copy_service = WorkingCopyService.init(self.allocator);
        errdefer self.working_copy_service.deinit();
        self.menu_service = .initWithKeybindings(self.allocator, &self.commands.menus, &self.commands.platform, &self.commands.bindings);
        errdefer self.menu_service.deinit();
        self.commands.setEditorAvailability(self, hasActiveEditor);

        self.quick_access = try QuickAccessService.init(
            self.allocator,
            self.io,
            self.workspace,
            &self.history,
            &self.commands,
            .{
                .context = self,
                .window = &self.window_events,
                .configuration = &self.configuration_api,
                .editor_service = &self.editor_api,
                .preferences = &self.preferences_api,
                .code_editors = &self.code_editor_api,
                .lookup_keycaps = quickLookupKeycaps,
                .report_error = quickReportError,
                .cancel_popups = quickCancelPopups,
                .active_container = quickActiveContainer,
                .return_focus = quickReturnFocus,
                .get_excludes = quickGetExcludes,
                .get_file_search_settings = quickGetFileSearchSettings,
                .file_icon_theme = currentFileIconTheme,
            },
        );
        errdefer self.quick_access.deinit();
        self.quick_access.widget.input.copy_support = &self.copy_support;
        self.quick_input_api = self.quick_access.interface();
        self.testing_contribution.view.quick_input_service = self.quick_input_api;
        _ = try self.services.set(@import("../vs/platform/quickinput/common/quickInput.zig").quick_input_service_id, &self.quick_input_api);

        self.editor_status = try EditorStatus.init(
            self.allocator,
            &self.statusbar,
            self.quick_access.inputService(),
            .{ .context = self, .focus = statusFocusEditor },
        );
        errdefer {
            if (self.editor_status) |status| status.deinit();
            self.editor_status = null;
        }
        try self.editor_status.?.bindTabFocus(&self.tab_focus);
        self.media_status = try MediaPreviewStatus.init(self.allocator, &self.statusbar);
        errdefer {
            if (self.media_status) |status| status.deinit();
            self.media_status = null;
        }

        self.simple_browser = .{ .allocator = self.allocator, .io = self.io, .quick_input = self.quick_access.inputService(), .context = self, .open_editor = openTerminalEditorWithProfile, .report_error = reportEditorMessage };
        self.builtin_host = try @import("../vs/workbench/api/browser/builtinExtensionHost.zig").BuiltinExtensionHost.init(self.allocator, self.builtinExtensionServices());
        self.statusbar.setCommandExecutor(.{
            .context = self,
            .execute = executeStatusbarCommand,
        });
    }

    pub fn builtinExtensionServices(self: *TerminalWorkbench) @import("../vs/workbench/api/browser/builtinExtensionHost.zig").Services {
        return @import("workbenchServices.zig").builtinExtensionServices(self);
    }

    pub fn extensionHostServices(self: *TerminalWorkbench) @import("../vs/workbench/api/browser/extensionHostServices.zig").Services {
        return @import("workbenchServices.zig").extensionHostServices(self);
    }

    fn overrideCommand(
        self: *TerminalWorkbench,
        id: []const u8,
        run: *const fn (*anyopaque) anyerror!void,
        fallback: *?platform_commands.Command,
    ) !void {
        fallback.* = self.commands.platform.get(id);
        try self.commands.platform.register(.{
            .id = id,
            .context = self,
            .run = run,
        });
    }

    fn registerActions(self: *TerminalWorkbench) !void {
        const main = @import("../vs/workbench/workbench.common.main.zig");
        self.themes_actions.setup(
            self.allocator,
            self.io,
            @import("workbenchServices.zig").themesContributionHost(self),
            &self.window_events,
        );
        const theme_actions = self.themes_actions.descriptors();
        try main.registerActions(&self.commands, self.instantiation, .{
            .editor_status = self.editor_status.?,
            .groups = &self.group_actions,
            .breadcrumbs = &self.breadcrumbs,
            .search_editor = &self.search_window.factory,
            .github_publish = self.github_publish.descriptor(),
            .scm_set_active_provider = scm_contribution.setActiveProviderAction(&self.scm),
            .simple_browser = &self.simple_browser.actions(),
            .git_refresh = &self.git_commands.refreshActions(),
            .git_checkout = &self.git_commands.checkoutActions(),
            .git_cancel_operation = self.git_commands.cancelOperationAction(),
            .git_remote = &self.git_commands.remoteActions(),
            .git_open = &self.git_commands.openActions(),
            .git_diff = &(self.git_commands.diffActions() ++ self.git_commands.multiDiffActions()),
            .markdown = &self.markdown_previews.actionDescriptors(),
            .themes = &theme_actions,
        });
        try self.commands.registerAction(self.instantiation, @import("../vs/workbench/electron-browser/desktop.contribution.zig").quit_action);
        // POSIX job control only. Windows consoles have no equivalent stop and
        // must keep Ctrl+Z for the editor's undo.
        if (builtin.os.tag != .windows)
            try self.commands.registerAction(self.instantiation, @import("../vs/workbench/electron-browser/desktop.contribution.zig").suspend_action);
        self.tunnel_view = .{
            .commands = &self.commands.platform,
            .message_context = self,
            .set_message = reportPortMessage,
            .quick_input = self.quick_access.inputService(),
            .tunnels = &self.builtin_host.tunnel_service,
            .arena = .init(self.allocator),
        };
        try main.registerPortActions(&self.commands, self.instantiation, &self.tunnel_view.?);
        try self.references_view.init(&self.builtin_host.context, self.quick_access.inputService());
        self.references_view_registered = true;
        try main.registerEditorNavigationActions(&self.commands, self.instantiation, &self.symbol_navigation, &self.symbol_quick_access);
        try self.commands.registerEditorAction(self.instantiation, .{
            .command = .{ .id = "editor.action.openLink", .title = "Open Link" },
            .f1 = true,
            .context = self,
            .run_fn = struct {
                fn run(context: *anyopaque, _: @import("../vs/platform/instantiation/common/instantiation.zig").ServicesAccessor) !void {
                    const host: *TerminalWorkbench = @ptrCast(@alignCast(context));
                    try host.openLinkAtCursor();
                }
            }.run,
        });
        // The portable clipboard contribution owns the palette entries. Keep
        // those registrations, but route their command handlers through the
        // terminal paste/drop host so copy metadata and paste providers stay
        // active for palette and keybinding execution alike.
        try self.overrideCommand("editor.action.clipboardCopyAction", runCopyAction, &self.clipboard_copy_fallback);
        try self.overrideCommand("editor.action.clipboardCutAction", runCutAction, &self.clipboard_cut_fallback);
        try self.overrideCommand("editor.action.clipboardPasteAction", runPasteAction, &self.clipboard_paste_fallback);
        // Upstream `editor.changePasteType`/`editor.changeDropType` open the
        // post-edit variant picker for the pending edit.
        try self.commands.registerEditorAction(self.instantiation, .{
            .command = .{ .id = copy_paste_controller_mod.changePasteTypeCommandId, .title = "Show Paste Options..." },
            .f1 = true,
            .context = self,
            .run_fn = runChangePasteTypeAction,
        });
        try self.commands.registerEditorAction(self.instantiation, .{
            .command = .{ .id = drop_into_editor_controller_mod.changeDropTypeCommandId, .title = "Show Drop Options..." },
            .f1 = true,
            .context = self,
            .run_fn = runChangeDropTypeAction,
        });
        try self.commands.platform.register(.{
            .id = @import("../vs/workbench/browser/parts/editor/editorCommands.zig").REOPEN_ACTIVE_EDITOR_WITH_COMMAND_ID,
            .context = self,
            .run = struct {
                fn run(_: *anyopaque) !void {
                    return error.InvalidArguments;
                }
            }.run,
            .run_with_argument = executeReopenActiveEditorWith,
        });
        try self.commands.platform.register(.{
            .id = "vscodeMarkdownLanguageservice.rename",
            .context = self,
            .run = struct {
                fn run(_: *anyopaque) !void {
                    return error.InvalidArguments;
                }
            }.run,
            .run_with_argument = struct {
                fn run(context: *anyopaque, argument: @import("../vs/platform/commands/common/commands.zig").CommandArgument) !void {
                    const host: *TerminalWorkbench = @ptrCast(@alignCast(context));
                    try host.renameFromMarkdownCommand(argument);
                }
            }.run,
        });
    }

    fn reportMenuError(context: *anyopaque, err: anyerror) void {
        const self: *TerminalWorkbench = @ptrCast(@alignCast(context));
        if (self.activeTab()) |tab| tab.editor.setMessage("Menu action failed: {s}", .{@errorName(err)});
    }

    fn applyContextMenuTheme(self: *TerminalWorkbench, palette: ?*const theme_colors_mod.ThemeColors) void {
        var theme = ui.ContextMenuTheme{};
        if (palette) |colors| {
            theme.background = colors.colorOr("menu.background", theme.background);
            theme.foreground = colors.colorOr("menu.foreground", theme.foreground);
            theme.border = colors.colorOr("menu.border", theme.border);
            theme.separator = colors.colorOr("menu.separatorBackground", theme.separator);
            theme.selection_background = colors.colorOr("menu.selectionBackground", theme.selection_background);
            theme.selection_foreground = colors.colorOr("menu.selectionForeground", theme.selection_foreground);
            theme.disabled = colors.colorOr("disabledForeground", theme.disabled);
            theme.check_text = colors.icon(.{ .theme_icon = codicons.Codicon.check, .fallback = "✓" });
            theme.radio_text = colors.icon(.{ .theme_icon = codicons.Codicon.circleFilled, .fallback = "●" });
            theme.submenu_text = colors.icon(.{ .theme_icon = codicons.Codicon.chevronRight, .fallback = "›" });
        }
        self.context_menu_service.theme = theme;
    }

    pub fn isDialogOpen(self: *const TerminalWorkbench) bool {
        return self.dialog_service.hasDialog();
    }

    pub fn isQuickAccessOpen(self: *const TerminalWorkbench) bool {
        return self.quick_access.isOpen();
    }

    pub fn findInFiles(self: *TerminalWorkbench) !void {
        const search = @import("../vs/workbench/contrib/search/browser/searchActionsBase.zig");
        if (try search.openSearchView(self.views_api, true)) |view| try search.findInFiles(view);
    }

    pub fn replaceInFiles(self: *TerminalWorkbench) !void {
        const search = @import("../vs/workbench/contrib/search/browser/searchActionsBase.zig");
        if (try search.openSearchView(self.views_api, true)) |view| search.replaceInFiles(view);
    }

    /// Enables the threaded TextMate background tokenizer. The TUI calls
    /// this after construction; tests leave it off so they keep the
    /// synchronous default background tokenizer.
    pub fn enableAsyncTokenization(self: *TerminalWorkbench) void {
        textmate_feature_mod.attachAsyncLoader(self.worker_io, &self.window_events);
        if (self.textmate_background != null) return;
        const factory = textmate_background_mod.Factory.init(self.allocator) catch return;
        factory.attachWindow(&self.window_events);
        self.textmate_background = factory;
        if (self.language_catalog) |catalog| catalog.grammar_point.worker = factory.grammarLifecycle();
        TokenizationRegistry.instance.setBackgroundTokenizerFactory(factory.interface());

        for (self.part.group_views.items) |pane| {
            for (pane.tabs.items) |tab| {
                tab.editor.model.tokenization().resetTokenization();
                if (tab.diff) |diff| diff.widget.original_editor.model.tokenization().resetTokenization();
            }
        }
    }

    pub fn removeHostLabels(self: *TerminalWorkbench) void {
        for ([_]*?*ui.Node{ &self.list_search_label, &self.sidebar_placeholder, &self.panel_placeholder }) |slot| {
            if (slot.*) |node| {
                node.remove();
                node.release();
                slot.* = null;
            }
        }
    }

    fn detachSelectionDocument(self: *TerminalWorkbench) void {
        // The caller owns the surface and can reuse it after this window closes.
        const document = self.ui_window.document();
        if (document.copy_support != &self.copy_support) return;
        document.text_selection.flash.cancel();
        document.copy_support = &.{};
    }

    pub fn deinit(self: *TerminalWorkbench) void {
        if (self.focus_hints) |*overlay| overlay.deinit();
        self.focus_hints = null;
        self.window_events.joinHandlers();
        // Hide open pickers while their providers and focus targets are still alive.
        self.quick_access.input.hide();
        self.quick_access.controller.hide();
        self.themes_actions.deinit();
        self.detachSelectionDocument();
        // Direct teardown (including a failed startup) has no did-shutdown event.
        self.contributions.dispose();
        self.editors.disposeVisibleEditorWatches();
        self.file_service_api.on_did_files_change.unlisten(self.files_change_listener);
        self.dismissDefinitionsPeek();
        self.removeHostLabels();
        if (self.language_status_contribution) |contribution| contribution.deinit();
        self.language_status_contribution = null;
        self.cancelJsonActivation();
        // The tracker owns a lifecycle shutdown listener (and, while a save
        // confirmation is open, a veto handle). Detach it before the shell
        // models and working copies it refers to are destroyed.
        if (self.shutdown_tracker) |tracker| {
            tracker.deinit();
            self.shutdown_tracker = null;
        }
        if (self.json_features) |features| features.setClient(null);
        if (self.configuration) |configuration| configuration.cancelUpdates();
        self.text_model_resolver.cancelPendingSaves();
        self.deinitBulkEditPreview();
        self.bulk_edit_service.cancelFileJobs();
        self.editor_opening.unbindWorkingCopyFileService();
        self.text_file_model_manager.deinit();
        self.accessible_view.deinit();
        self.sidebar_part.setFocused(false);
        for (self.focus_subscriptions) |subscription| if (subscription) |value| value.dispose();
        if (self.terminal_focus_subscription) |subscription| subscription.dispose();
        self.terminal_tabbed_view.on_list_focus = null;
        if (self.activity_bar_subscription) |subscription| subscription.dispose();
        self.activity_bar_subscription = null;
        self.core.cancelRestoreTimer();
        // Title menus subscribe to the shared registry and scoped contexts.
        // Detach them before those services are disposed, not with the later
        // native tab/view teardown.
        self.part.disposeTitleMenus();
        // The diff breadcrumb contribution borrows the shared outline service.
        for (self.part.group_views.items) |pane| for (pane.tabs.items) |tab| {
            tab.detachMultiDiffControls();
            tab.detachDiffBreadcrumbs();
            if (tab.controllers) |controls| ViewBinding.setView(controls.editor, null) catch {};
            if (tab.original_controllers) |controls| ViewBinding.setView(controls.editor, null) catch {};
            if (tab.diff) |diff| diff.widget.detachContributions();
        };
        if (self.context_keys != null) {
            self.word_wrap_context_tracker.deinit();
            self.terminal_context.deinit();
            // Closing the breadcrumb picker during teardown must not touch the
            // disposed window context handler.
            self.workbench_context_bound = false;
            self.workbench_context.deinit();
        }
        self.saveSidebarViewStates() catch {};
        if (self.view_state_storage) |state| state.deinit();
        self.view_state_storage = null;
        self.editor_drop_target.deinit();
        self.cancelAsyncJobs();
        textmate_feature_mod.detachAsyncLoader();
        if (self.textmate_background) |factory| {
            TokenizationRegistry.instance.setBackgroundTokenizerFactory(null);
            factory.shutdown();
        }
        self.breadcrumbs.deinit();
        self.context_view_service.deinit();
        self.markdown_preview_registration.dispose();
        self.default_editor_registration.dispose();
        self.editor_resolver.deinit();
        self.symbol_navigation.deinit();
        self.symbol_quick_access.deinit();
        if (self.outline_creator) |*creator| creator.dispose();
        self.action_widget_service.deinit();
        self.context_menu_service.deinit();
        self.clipboard_service.deinit();
        if (self.references_view_registered) self.references_view.deinit();
        if (self.tunnel_view) |*view| view.deinit();
        self.builtin_host.deinit();
        if (self.outline_view) |view| {
            view.deinit();
            self.outline_view = null;
        }
        self.outline_service.deinit();
        if (self.media_status) |status| {
            status.deinit();
            self.media_status = null;
        }
        if (self.editor_status) |status| {
            status.deinit();
            self.editor_status = null;
        }
        self.git_commands.deinit();
        self.deinitGit();
        self.git_file_provider.deinit();
        self.search_window.destroy();
        if (self.sidebar) |sidebar| sidebar.deinit();
        self.sidebar = null;
        self.deinitShellModels();
        if (self.tab_service) |service| service.deinit();
        if (self.editor_service) |service| service.deinit();
        if (self.global_service) |service| {
            service.deinit();
        }
        self.user_keybindings.destroy();
        if (self.context_keys) |service| {
            self.configuration_context.deinit();
            service.deinit();
            self.allocator.destroy(service);
        }
        if (self.theme_palette) |palette| self.allocator.destroy(palette);
        self.icon_registry.deinit();
        if (self.document_semantic_tokens) |feature| feature.shutdown();
        if (self.syntax_theme_ready) syntax_theme_mod.deinit(&self.syntax_theme);
        if (self.theme_service) |service| service.deinit();
        if (self.markdown_workspace_symbols_registration) |registration| registration.dispose();
        self.markdown_workspace_symbols_registration = null;
        if (self.markdown_workspace_symbols) |provider| provider.deinit();
        self.markdown_workspace_symbols = null;
        self.quick_access.deinit();
        self.text_model_resolver.bindWorkingCopyService(null) catch {};
        self.working_copy_service.deinit();
        self.menu_service.deinit();
        self.editor_bindings.deinit();
        self.commands.deinit();
        self.allocator.free(self.environment_api.cwd);
        self.history.deinit();
        // Dispose the service (and unregister editor listeners) before tab
        // inputs/emitters are destroyed.
        self.editor_configuration.deinit();
        self.files_configuration.deinit();
        self.configured_languages.deinit();
        self.part.disposeGroupModelListeners();
        self.markdown_previews.deinit();
        self.service.deinit();
        if (self.settings_watcher) |watcher| watcher.deinit();
        if (self.workspace_watcher) |watcher| {
            watcher.deinit();
            self.workspace_watcher = null;
        }
        self.contributions.deinit();
        self.lifecycle.deinit();
        self.configuration_migrations.deinit();
        if (self.text_model_resolver.undo_store) |store| store.configuration_service = null;
        if (self.json_features) |features| features.deinit();
        self.json_features = null;
        if (self.markdown_open_link) |pending| pending.deinit();
        if (self.markdown_link_updater) |handler| handler.deinit();
        self.markdown_link_updater = null;
        if (self.markdown_link_updater_edits) |provider| self.allocator.destroy(provider);
        self.markdown_link_updater_edits = null;
        if (self.markdown_file_references) |command| command.deinit();
        self.markdown_file_references = null;
        if (self.markdown_features) |features| features.detach();
        // The part owns the group views; disposing it disposes the tab views.
        self.part.deinit();
        // Editor contributions borrow root singletons. CodeLensCache, in
        // turn, removes its storage subscription when that root is released.
        self.core.deinit();
        self.services.deinit();
        self.notification_storage.deinit();
        if (self.paste_drop) |paste_drop| {
            paste_drop.deinit();
            self.allocator.destroy(paste_drop);
            self.paste_drop = null;
        }
        // The cached Settings editor input/model reference the configuration
        // registry; release them with the window, after the panes.
        self.configuration_binding.deinit();
        for (self.configuration_point_handlers) |handler| handler.dispose();
        if (self.configuration) |configuration| configuration.deinit();
        freeOwnedPaths(self.allocator, self.user_settings_paths);
        self.workspace.deinit();
        self.preferences.deinit();
        if (self.configuration_registry) |registry| registry.deinit();
        if (self.document_semantic_tokens) |feature| feature.dispose();
        self.document_semantic_tokens = null;
        self.tab_focus.deinit();
        self.text_model_resolver.deinit();
        if (self.language_catalog) |catalog| catalog.deinit();
        self.language_catalog = null;
        self.language_catalog_api = null;
        self.word_highlight_session.deinit();
        self.code_editors.deinit();
        // Disposing diff editors and their controllers can cancel pending JSON/Markdown requests.
        if (self.json_client) |client| client.deinit();
        if (self.markdown_features) |features| features.deinit();
        self.markdown_features = null;
        self.working_copy_file_service.deinit();
        self.output_service.deinit();
        self.extension_logger_service.deinit();
        self.disk_resource_registration.dispose();
        self.disk_resource_provider.deinit();
        self.resource_file_service.deinit();
        self.window_events.deinitWindowEvents();
        if (self.layout.main_container) |main| main.remove();
        self.terminal_tabbed_view.deinit(self.allocator);
        if (self.terminal_service) |service| {
            service.deinit();
            self.terminal_service = null;
        }
        if (self.pty_host) |host| {
            host.deinit();
            self.pty_host = null;
        }
        if (self.textmate_background) |factory| {
            factory.deinit();
            self.textmate_background = null;
        }
        self.images.deinit();
        if (self.snippet_registration) |registration| registration.dispose();
        self.snippet_provider.deinit();
        self.extension_points.deinit();
        if (self.word_completion_registration) |registration| registration.dispose();
        if (self.textual_highlight_feature) |feature| feature.dispose();
        if (self.word_completion_provider) |provider| self.allocator.destroy(provider);
        if (self.marker_decorations) |service| service.deinit();
        if (self.marker_navigation) |*service| service.deinit();
        self.files_configuration.marker_service = null;
        if (self.marker_service) |service| {
            service.deinit();
            self.allocator.destroy(service);
        }
        if (self.language_features) |service| {
            service.deinit();
            self.allocator.destroy(service);
        }
        self.editor_opening.deinit();
        self.editor_panes.deinit();
        self.text_file_service.deinit();
        self.disk_files.deinit();
        self.async_io_state.deinit();
        self.worker_io_state.deinit();
        self.allocator.destroy(self);
    }

    /// The terminal supplies only its cell dimensions and a view of the
    /// registered parts. Layout owns the grid and size constraints.
    pub fn geometry(self: *const TerminalWorkbench) workbench_layout.TerminalGeometry {
        return .{ .layout = self.layout, .cols = self.cols, .rows = self.rows, .part = self.part, .sidebar_part = &self.sidebar_part, .activity_bar_part = &self.activity_bar_part, .panel_part = &self.panel_part, .sidebar_available = self.sidebar != null };
    }

    /// The Terminal container is active and has at least one instance.
    pub fn terminalVisible(self: *const TerminalWorkbench) bool {
        if (!self.geometry().panelShown()) return false;
        if (!std.mem.eql(u8, self.geometry().activePanelId(), TERMINAL_CONTAINER_ID)) return false;
        return self.terminal_service != null and self.terminal_service.?.count() > 0;
    }

    /// Editor content height: the rows above the workbench status bar minus the
    /// group chrome (tab strip plus the optional breadcrumb row).
    fn editorContentHeight(self: *TerminalWorkbench) usize {
        return @max(self.geometry().editorRows() -| self.chromeHeight(), 1);
    }

    fn chromeHeight(self: *TerminalWorkbench) usize {
        const tabs: usize = if (self.part.part_options.show_tabs == .none) 0 else editor_group_view.title_height;
        return tabs + (if (self.breadcrumbs.settings.enabled) editor_group_view.breadcrumbs_height else 0);
    }

    pub fn setSidebarVisible(self: *TerminalWorkbench, visible: bool) !void {
        try self.layout.setPartHidden(!visible, .sidebar);
        if (visible) try self.syncActivityBarVisibility();
    }

    fn onGridChanged(_: void, self: *TerminalWorkbench) !void {
        self.layoutAll();
        self.updatePartFocus() catch {};
        self.requestFrame();
    }

    fn sidebarMenuAnchor(self: *TerminalWorkbench, id: []const u8) MenuAnchor {
        if (self.sidebar_action_anchor) |anchor| return anchor;
        if (self.activeSidebarViewContainer()) |container| {
            if (container.titleActionRect(id)) |rect| return .{ .x = rect.x.snap(), .y = rect.bottom().snap() };
        }
        const rect = self.geometry().sidebarRect();
        return .{ .x = rect.right().snap() -| 1, .y = rect.y.snap() + 1 };
    }

    pub fn runSidebarTitleAction(self: *TerminalWorkbench, id: []const u8, event: ?*const ui.MouseEvent) void {
        const previous = self.sidebar_action_anchor;
        defer self.sidebar_action_anchor = previous;
        self.sidebar_action_anchor = if (event) |e| MenuAnchor.mouse(e) else null;
        self.commands.execute(id) catch {};
    }

    pub fn activeActivity(self: *const TerminalWorkbench) usize {
        return self.activity_bar_part.activeIndex() orelse 0;
    }

    /// Shows the activity container with `id` (for example `workbench.view.scm`).
    pub fn showActivityById(self: *TerminalWorkbench, id: []const u8) !bool {
        for (self.activity_bar_part.activities.items) |activity| {
            if (!std.mem.eql(u8, activity.id, id)) continue;
            try self.openActivity(activity.id, true);
            return true;
        }
        return false;
    }

    /// Open-editor query for the Explorer filter. A file is visible when it is
    /// open, and a folder is visible when an open file is below it.
    fn isPathOpen(context: *anyopaque, resource: []const u8) bool {
        const self: *TerminalWorkbench = @ptrCast(@alignCast(context));
        for (self.part.group_views.items) |pane| {
            for (pane.tabs.items) |tab| {
                const path = tab.editor.path;
                if (std.mem.eql(u8, path, resource)) return true;
                if (std.mem.startsWith(u8, path, resource) and path.len > resource.len and
                    (path[resource.len] == '/' or path[resource.len] == '\\'))
                {
                    return true;
                }
            }
        }
        return false;
    }

    /// Sets the workspace folders and rebuilds the Explorer roots. Upstream
    /// the workspace context service is set by the workbench startup; here the
    /// CLI folder arguments replace the empty workspace.
    pub fn setWorkspaceFolders(self: *TerminalWorkbench, folders: []const []const u8) !void {
        try self.replaceWorkspace(folders, &.{}, null);
    }

    fn openWindowTarget(ctx: *anyopaque, target: @import("../vs/workbench/services/host/browser/host.zig").WindowTarget) !void {
        const self: *TerminalWorkbench = @ptrCast(@alignCast(ctx));
        switch (target) {
            .workspace => |w| {
                try self.replaceWorkspace(w.folders, w.names, w.configuration);
                if (w.folders.len > 0) try self.initSidebarFromWorkspace();
            },
            .file => |path| try @import("workbenchServices.zig").openFileInNewTerminal(self.allocator, self.io, path),
        }
    }

    fn replaceWorkspace(self: *TerminalWorkbench, folders: []const []const u8, names: []const ?[]const u8, configuration_path: ?[]const u8) !void {
        const replacement = try WorkspaceContextService.initEmpty(self.allocator, "workspace");
        defer replacement.deinit();
        for (folders, 0..) |path, i| {
            const name = if (i < names.len) names[i] else null;
            _ = try replacement.workspace.addFolder(path, name orelse std.fs.path.basename(path));
        }
        try replacement.setConfiguration(configuration_path);
        self.sidebar_part.setFocused(false);
        if (self.sidebar) |sidebar| {
            sidebar.deinit();
            self.sidebar = null;
        }
        self.search_window.destroy();
        // The contribution watches the current workspace/configuration; stop
        // it before either is replaced and recreate it below when startup has
        // already reached the AfterRestored phase.
        if (self.workspace_watcher) |watcher| {
            watcher.deinit();
            self.workspace_watcher = null;
        }
        if (self.settings_watcher) |watcher| {
            watcher.deinit();
            self.settings_watcher = null;
        }
        self.breadcrumbs.detachServices();
        if (self.configuration) |configuration| {
            configuration.cancelUpdates();
            if (self.terminal_service) |service| service.options.configuration = null;
            self.markdown_previews.detachConfiguration();
            if (self.search_window.view) |view| view.detachConfiguration();
            self.git_model.detachConfiguration();
            self.scm.detachConfiguration();
            if (self.theme_service) |service| service.detachConfiguration();
            if (self.core.notification_controller) |controller| try controller.attachConfiguration(null);
            try self.configuration_migrations.bind(null);
            try self.configuration_binding.bind(null);
            configuration.deinit();
            self.configuration = null;
        }
        // Stop the quick-open listing while the old workspace snapshot is
        // still alive; the worker owns copies, but this keeps the ordering
        // explicit and drops picker items that borrow old paths.
        self.quick_access.endFileSession();
        if (self.terminal_service) |service| service.options.workspace_root = null;
        self.saveSidebarViewStates() catch {};
        // The context service (and its subscribers) has window lifetime.
        // Keep the previous model alive in replacement until the event has
        // delivered both added and removed folder descriptors.
        self.workspace.swapWorkspace(replacement);
        self.syncMarkdownWorkspaceFolders();
        self.multi_diff_opening.setMultiDiffWorkspace(self.workspace);
        self.search_window.setWorkspace(self.workspace);
        if (self.view_state_storage != null) {
            try self.view_descriptor_service.resetRegisteredModels();
            try self.restoreSidebarViewStates();
        }
        try self.ensureConfiguration();
        if (self.terminal_service) |service| {
            service.options.workspace_root = self.workspaceFolderPath();
            service.options.multi_root = self.workspace.getWorkspace().folders.items.len > 1;
        }
        self.layoutAll();
        try self.quick_access.setWorkspace(self.workspace);
        try self.workspace.notifyWorkspaceFoldersChanged(replacement.getWorkspace());
        const recent = @import("../vs/platform/workspaces/common/workspaces.zig");
        if (configuration_path) |path| {
            try recent.record(self.allocator, self.storage_api, .{ .kind = .workspace, .path = path });
        } else for (folders) |path| try recent.record(self.allocator, self.storage_api, .{ .kind = .folder, .path = path });
        self.updateContextKeys();
        if (self.lifecycle.phase.reached(.Restored) and self.workspace.getWorkspace().folders.items.len > 0) {
            self.ensureWorkspaceWatcher() catch |err| {
                std.log.scoped(.file_watcher).err("failed to start workspace watcher: {s}", .{@errorName(err)});
            };
        }
    }

    /// Sets the user settings files before the Explorer/configuration service
    /// is created. The app derives them from the VS Code profile and the
    /// terminal's own config directory; later layers override earlier ones.
    pub fn setUserConfigurationValue(self: *TerminalWorkbench, key: []const u8, value: ?std.json.Value) !void {
        try self.ensureConfiguration();
        try self.configuration_api.updateValue(key, value, .USER);
    }

    pub fn setUserSettingsPaths(self: *TerminalWorkbench, paths: []const []const u8) !void {
        freeOwnedPaths(self.allocator, self.user_settings_paths);
        self.user_settings_paths = try dupeOwnedPaths(self.allocator, paths);
        if (self.configuration) |configuration| {
            configuration.cancelUpdates();
            self.breadcrumbs.detachServices();
            if (self.workspace_watcher) |watcher| {
                watcher.deinit();
                self.workspace_watcher = null;
            }
            if (self.settings_watcher) |watcher| {
                watcher.deinit();
                self.settings_watcher = null;
            }
            if (self.terminal_service) |service| service.options.configuration = null;
            self.markdown_previews.detachConfiguration();
            if (self.search_window.view) |view| view.detachConfiguration();
            self.git_model.detachConfiguration();
            self.scm.detachConfiguration();
            if (self.theme_service) |service| service.detachConfiguration();
            if (self.core.notification_controller) |controller| try controller.attachConfiguration(null);
            try self.configuration_migrations.bind(null);
            try self.configuration_binding.bind(null);
            configuration.deinit();
            self.configuration = null;
        }
        // The first call may arrive before startup initialized configuration
        // (tests and `--user-settings` both set paths early). Build it from
        // the new paths so the Settings editor and every consumer see them.
        try self.ensureConfiguration();
        self.configureJsonLanguage();
        try self.layout.onZenModeConfigurationChange(null);
        self.layoutAll();
        if (self.lifecycle.phase.reached(.Restored) and self.workspace.getWorkspace().folders.items.len > 0) {
            self.ensureWorkspaceWatcher() catch |err| {
                std.log.scoped(.file_watcher).err("failed to restart workspace watcher: {s}", .{@errorName(err)});
            };
        }
    }

    /// Sets the user keybinding files. They are watched by the settings
    /// watcher; the keymap itself is rebuilt by the keybinding phase.
    pub fn setKeybindingsPaths(self: *TerminalWorkbench, paths: []const []const u8) !void {
        try self.user_keybindings.setPaths(paths, self.file_service_api);
    }

    fn ensureConfiguration(self: *TerminalWorkbench) !void {
        if (self.configuration != null) return;
        self.configuration = try ConfigurationService.init(
            self.allocator,
            self.io,
            self.workspace,
            .{
                .registry = self.configuration_registry,
                .user_settings_paths = self.user_settings_paths,
                .register_configuration = @import("../vs/workbench/workbench.common.main.zig").registerConfigurations,
                .defaults_json = &.{
                    search_configuration.defaults_json,
                    terminal_configuration.defaults_json,
                    theme_configuration_mod.defaults_json,
                    workbench_configuration.defaults_json,
                    zen_mode_contribution.defaults_json,
                    @import("../vs/workbench/contrib/accessibility/browser/accessibilityConfiguration.zig").defaults_json,
                },
                .extra_register_context = if (self.declarative) |catalog| catalog else null,
                .extra_register = if (self.declarative != null) registerDeclarativeDefaults else null,
            },
        );
        if (self.configuration_registry == null) {
            // Like upstream's configuration registry, the extension schema
            // and default registrations outlive workspace/profile models.
            self.configuration_registry = self.configuration.?.registry;
            self.configuration.?.owns_registry = false;
            self.configuration_point_handlers = try configuration_extension_point.registerExtensionPoints(&self.extension_points, self.configuration_registry.?);
        }
        self.configuration.?.attachWindow(&self.window_events);
        // The preferences service is constructed before the configuration
        // service; attach the settings-editor dependencies once they exist.
        self.preferences.configuration = self.configuration_api;
        self.preferences.registry = self.configuration.?.registry;
        if (self.history_initialized) {
            self.history.setNavigationScope(historyNavigationScope(self.configuration.?));
            self.history.refreshExcludes();
        }
        try self.configuration_binding.bind(self.configuration);
        const themes = try self.ensureThemeService();
        try themes.setConfiguration(self.configuration.?);
        try self.git_model.setConfiguration(self.configuration);
        try self.scm.setConfiguration(self.configuration);
        try self.markdown_previews.attachConfiguration(self.configuration.?);
        if (self.search_window.view) |view| try view.attachConfiguration(self.configuration.?);
        if (self.core.notification_controller) |controller| try controller.attachConfiguration(self.configuration);
        try self.configuration.?.onDidChangeConfiguration(self, onWorkbenchConfigurationChange);
        try self.tab_focus.setTabFocusMode(self.configuration.?.getBool("editor.tabFocusMode", false));
        if (self.terminal_service) |service| service.options.configuration = self.configuration;
        self.settings_watcher = SettingsWatcher.init(self.allocator, self.io, self.configuration.?, self.file_service_api, &self.window_events) catch null;
        if (self.settings_watcher) |watcher| {
            watcher.setAsyncIo(self.async_io);
        }
        try self.breadcrumbs.attachServices(self.workspace, self.configuration);
        try self.configuration_migrations.bind(self.configuration);
        self.applyLayoutSettings(null);
    }

    fn onTabFocusChanged(_: bool, self: *TerminalWorkbench) !void {
        self.updateContextKeys();
        self.requestFrame();
    }

    fn onWorkbenchConfigurationChange(change: configuration_mod.Change, self: *TerminalWorkbench) !void {
        const config = @import("../vs/platform/configuration/common/configuration.zig");
        if (config.affectsConfiguration(change, "editor.tabFocusMode")) {
            try self.tab_focus.setTabFocusMode(self.configuration.?.getBool("editor.tabFocusMode", false));
        }
        if (config.affectsConfiguration(change, "workbench") or config.affectsConfiguration(change, "zenMode")) {
            self.applyLayoutSettings(change);
            try self.layout.onZenModeConfigurationChange(change);
        }
        if (config.affectsConfiguration(change, theme_service_mod.ThemeSettings.ICON_MODE)) {
            self.syncIconPresentation();
            self.requestFrame();
        }
        if (config.affectsConfiguration(change, "scm") or config.affectsConfiguration(change, "git") or
            config.affectsConfiguration(change, "explorer.decorations") or config.affectsConfiguration(change, "workbench.tree.renderIndentGuides"))
        {
            self.requestFrame();
        }
        if (config.affectsConfiguration(change, "markdown.validate") or
            config.affectsConfiguration(change, "markdown.occurrencesHighlight") or
            config.affectsConfiguration(change, "markdown.suggest.paths") or
            config.affectsConfiguration(change, "markdown.preferredMdPathExtensionStyle"))
        {
            self.syncMarkdownConfiguration();
            if (self.markdown_features) |features| features.refreshDiagnostics();
        }
        if (config.affectsConfiguration(change, layout_service_mod.LayoutSettings.editor_centered_layout_auto_resize) or
            config.affectsConfiguration(change, "diffEditor.renderSideBySide"))
        {
            try self.layout.centerMainEditorLayout(self.layout.isMainEditorCentered(), false);
        }
        if (config.affectsConfiguration(change, "tasks")) {
            self.output_service.clearChannel(@import("../vs/workbench/services/output/common/output.zig").TASKS_OUTPUT_CHANNEL_ID) catch {};
        }
        if (config.affectsConfiguration(change, "files.exclude") or
            config.affectsConfiguration(change, "search.exclude"))
        {
            self.history.refreshExcludes();
        }
        if (config.affectsConfiguration(change, "workbench.editor.navigationScope")) {
            self.history.setNavigationScope(historyNavigationScope(self.configuration.?));
        }
        if (config.affectsConfiguration(change, "json") or
            config.affectsConfiguration(change, "http") or
            config.affectsConfiguration(change, "editor.foldingMaximumRegions") or
            config.affectsConfiguration(change, "editor.colorDecoratorsLimit"))
        {
            self.configureJsonLanguage();
        }
    }

    pub fn handleFileChanges(self: *TerminalWorkbench, changes: []const @import("../vs/platform/files/common/files.zig").FileChange) void {
        for (changes) |change| {
            if (change.type == .DELETED) self.history.removeDeleted(change.resource);
        }
        self.editor_opening.handleFileChanges(changes);
        if (self.json_client) |client| {
            var arena = std.heap.ArenaAllocator.init(self.allocator);
            defer arena.deinit();
            var uris: std.ArrayListUnmanaged([]const u8) = .empty;
            for (changes) |change| {
                if (std.ascii.endsWithIgnoreCase(change.resource, ".json") or
                    std.ascii.endsWithIgnoreCase(change.resource, ".jsonc"))
                {
                    const uri = std_uri.encodedResource(arena.allocator(), .{
                        .scheme = "file",
                        .path = .{ .raw = change.resource },
                    }) catch continue;
                    uris.append(arena.allocator(), uri) catch continue;
                }
            }
            if (uris.items.len > 0) {
                client.notifySchemaContentChanged(uris.items) catch {};
                if (self.json_features) |features| features.refreshDiagnostics();
            }
        }
        if (self.markdown_features) |features| {
            var arena = std.heap.ArenaAllocator.init(self.allocator);
            defer arena.deinit();
            for (changes) |change| {
                const kind: @import("../vs/workbench/services/language/common/markdownLanguageClient.zig").FileChangeKind = switch (change.type) {
                    .UPDATED => .changed,
                    .ADDED => .created,
                    .DELETED => .deleted,
                };
                // Use the same canonical identity as editor model resources
                // (`std_uri.resourceKey`), not the percent-encoded form, so
                // cache invalidation matches open-document entries.
                const uri = std_uri.resourceKey(arena.allocator(), .{
                    .scheme = "file",
                    .path = .{ .raw = change.resource },
                }) catch continue;
                features.notifyFileChange(uri, kind);
            }
        }
    }

    pub fn workingCopyService(self: *TerminalWorkbench) *WorkingCopyService {
        return &self.working_copy_service;
    }

    fn acquireWorkingDocument(self: *TerminalWorkbench, document: *@import("../vs/editor/common/services/editorDocument.zig").EditorDocument) void {
        document.undo_redo.setNotificationService(self.notification_api);
        if (!self.working_copy_service.hasResource(document.path)) {
            if (self.search_window.view) |view| view.model.result.onModelAdded(document.path, document.model) catch {};
        }
        self.working_copy_service.acquireWorkingCopy(@import("../vs/workbench/services/textfile/common/textFileEditorModel.zig").workingCopyInterface(document)) catch {};
    }

    fn releaseWorkingDocument(self: *TerminalWorkbench, document: *@import("../vs/editor/common/services/editorDocument.zig").EditorDocument) void {
        _ = self.working_copy_service.releaseWorkingCopy(@import("../vs/workbench/services/textfile/common/textFileEditorModel.zig").workingCopyInterface(document));
    }

    fn registerWorkingCopy(self: *TerminalWorkbench, tab: *Tab) void {
        for (0..tab.workingCopyCount()) |index| {
            const document = tab.workingCopyAt(index) orelse continue;
            self.acquireWorkingDocument(document);
        }
    }

    fn unregisterWorkingCopy(self: *TerminalWorkbench, tab: *Tab) void {
        for (0..tab.workingCopyCount()) |index| {
            const document = tab.workingCopyAt(index) orelse continue;
            self.releaseWorkingDocument(document);
        }
    }

    /// Runs workspace tasks whose `runOptions.runOn` is `folderOpen` when the
    /// user enabled `task.allowAutomaticTasks`. Upstream's trust/prompt flow is
    /// replaced by the explicit setting; the workspace is always trusted here.
    fn runAutomaticTaskGroup(context: *anyopaque) !void {
        const self: *TerminalWorkbench = @ptrCast(@alignCast(context));
        const service = self.task_service orelse return;
        const configured = self.configuration_api.getValue("task.allowAutomaticTasks") orelse return;
        if (configured.* != .string or !std.mem.eql(u8, configured.string, "on")) return;
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const tasks = @import("../vs/workbench/contrib/tasks/common/taskConfiguration.zig").load(a, self.io, self.workspace) catch return;
        for (tasks) |task| {
            const run_options = @import("../vs/workbench/contrib/tasks/common/tasks.zig").field(task, "runOptions");
            const run_on = @import("../vs/workbench/contrib/tasks/common/tasks.zig").field(run_options, "runOn");
            const folder_open = (run_on == .string and std.mem.eql(u8, run_on.string, "folderOpen")) or (run_on == .integer and run_on.integer == 2);
            if (!folder_open) continue;
            service.interface().runTask(task) catch |err|
                service.logOutput(if (std.mem.eql(u8, @errorName(err), "TaskAlreadyRunning")) "Task system: automatic task is already running\n" else "Task system: automatic task could not be started\n");
        }
    }

    fn initAfterRestoredWorkspaceWatcher(context: *anyopaque) !void {
        const self: *TerminalWorkbench = @ptrCast(@alignCast(context));
        try self.ensureWorkspaceWatcher();
    }

    fn initAfterRestoredWordWrapContextTracker(context: *anyopaque) !void {
        const self: *TerminalWorkbench = @ptrCast(@alignCast(context));
        try self.word_wrap_context_tracker.start(self.editor_api, self.code_editor_api, self.core.context_keys);
    }

    fn ensureWorkspaceWatcher(self: *TerminalWorkbench) !void {
        if (self.workspace.getWorkspace().folders.items.len == 0) return;
        if (self.configuration == null) try self.ensureConfiguration();
        const configuration = self.configuration orelse return;

        if (self.workspace_watcher == null) {
            self.workspace_watcher = try WorkspaceWatcher.init(
                self.allocator,
                configuration,
                self.workspace,
                self.file_service_api,
                .{ .context = self, .callback = reportWatcherMessage },
            );
        }
        if (!self.hosted_scm) for (self.git_model.repositories()) |provider| provider.watch(self.file_service_api) catch {};
    }

    fn onWorkspaceFileChanges(event: @import("../vs/platform/files/common/files.zig").FileChangesEvent, self: *TerminalWorkbench) !void {
        var scratch = std.heap.ArenaAllocator.init(self.allocator);
        defer scratch.deinit();
        const changes = try event.nativeFileChanges(scratch.allocator());
        if (changes.len > 0) self.handleFileChanges(changes);
    }

    fn reportWatcherMessage(_: *anyopaque, message: []const u8) void {
        std.log.scoped(.file_watcher).warn("{s}", .{message});
    }

    /// Test/standalone helper: set a single-folder workspace and open the
    /// Explorer on it.
    pub fn initSidebar(self: *TerminalWorkbench, root_path: []const u8) !void {
        try self.setWorkspaceFolders(&.{root_path});
        try self.initSidebarFromWorkspace();
    }

    pub fn initSidebarFromWorkspace(self: *TerminalWorkbench) !void {
        try self.openActivity(self.activity_bar_part.activities.items[0].id, false);
    }

    /// Mount native view adapters without choosing which pane is visible.
    /// Layout restores the active pane and visibility after storage is loaded.
    pub fn prepareSidebarFromWorkspace(self: *TerminalWorkbench) !void {
        try self.ensureConfiguration();
        if (self.sidebar == null) {
            self.sidebar = try Sidebar.initWithAsyncIo(
                self.allocator,
                self.io,
                self.async_io,
                self.workspace,
                self.configuration.?,
                &self.window_events,
            );
            try self.sidebar.?.registerList(&self.lists, &self.editor_api);
            try self.sidebar.?.attachEditorService(&self.editor_api, self.configuration_api);
            self.sidebar.?.setThemeColors(self.theme_palette);
        }
        if (self.search_window.view == null) try self.search_window.initFromWorkspace();
        self.sidebar.?.theme_service = self.theme_service;
        self.sidebar.?.setOpenEditorQuery(.{ .context = self, .is_open = isPathOpen });
        try extensions_view_host.attach(self);
        self.layoutAll();
    }

    pub fn showActivity(self: *TerminalWorkbench, index: usize) !void {
        const activity = self.activity_bar_part.activityAtVisibleIndex(index) orelse return;
        try self.openActivity(activity.id, true);
    }

    fn openActivity(self: *TerminalWorkbench, id: []const u8, focus: bool) !void {
        if (self.sidebar == null or self.search_window.view == null) try self.prepareSidebarFromWorkspace();
        // Switching the visible view container invalidates the hover state
        // painted by the previous one.
        self.clearSidebarViewHover();
        if (self.activeSidebarViewContainer()) |container| container.cancelHeaderDrag();
        _ = try self.activity_bar_part.setActive(id);
        if (!std.mem.eql(u8, id, "search")) if (self.search_window.view) |view| {
            view.blur();
            view.widget.detach();
            view.body.deinit();
        };
        _ = try self.sidebar_part.openPaneComposite(id);
        try self.setSidebarVisible(true);
        try self.syncActivityBarVisibility();
        self.layoutAll();
        if (std.mem.eql(u8, id, "search")) {
            if (self.search_window.view) |view| {
                const content = sidebar_part_mod.contentRect(&self.sidebar_part, self.geometry().sidebarRect());
                try view.mount(self.layout.getContainer(.sidebar).?, content, false);
            }
        }
        if (focus) {
            self.setFocus(.sidebar);
            self.statusbar.main_part.clearFocus();
            if (std.mem.eql(u8, id, "search")) {
                if (self.search_window.view) |view| view.focus();
            }
        }
        if (self.range_highlights) |highlights| highlights.removeHighlightRange();
    }

    pub fn toggleSidebar(self: *TerminalWorkbench) !void {
        if (self.sidebar == null) try self.prepareSidebarFromWorkspace();
        const visible = !self.layout.isVisible(.sidebar);
        try self.setSidebarVisible(visible);
        self.setFocus(if (visible) .sidebar else .editor);
        self.statusbar.main_part.clearFocus();
        if (!visible) {
            if (self.range_highlights) |highlights| highlights.removeHighlightRange();
        }
        self.layoutAll();
    }

    /// Browser Tab navigation crosses workbench DOM parts. Native parts
    /// have independent focus surfaces, so move between their registered
    /// layout containers only when the focused control has no next stop.
    pub fn handleTabFocus(self: *TerminalWorkbench, event: *ui.KeyEvent) bool {
        if (self.part.modal.view != null) return false;
        if (event.mods.ctrl or event.mods.alt or self.isDialogOpen() or self.quick_access.isOpen() or self.accessible_view.visible()) return false;
        const target = self.code_editor_api.getFocusedCodeEditor() orelse self.code_editor_api.getActiveCodeEditor();
        const configured = self.focus == .editor and if (target) |editor| editor.getTabFocusMode() else false;
        if (!self.tab_focus.getTabFocusMode() and !configured) return false;
        if (event.key != .tab and event.key != .backtab) return false;
        const direction: ui.dom.FocusDirection = if (event.key == .backtab or event.mods.shift) .backward else .forward;
        const layout_api = self.layout.interface();
        const part: layout_service_mod.Parts = switch (self.focus) {
            .editor => .editor,
            .sidebar => .sidebar,
            .terminal, .problems, .bulk_edit, .output, .repl, .panel => .panel,
            .statusbar => .statusbar,
            .breadcrumbs => return false,
        };
        if (part == .editor) if (self.activeTab()) |tab| {
            if (tab.dispatchTabFocus(event, direction)) {
                self.requestFrame();
                return true;
            }
        };
        const parts = [_]layout_service_mod.Parts{ .sidebar, .editor, .panel, .statusbar };
        const current = for (parts, 0..) |candidate, index| {
            if (candidate == part) break index;
        } else return false;
        for (1..parts.len) |offset| {
            const index = if (direction == .forward) (current + offset) % parts.len else (current + parts.len - offset) % parts.len;
            const next = parts[index];
            if (!layout_api.isVisible(next)) continue;
            layout_api.focusPart(next);
            if (next == .editor) if (self.activeTab()) |tab| tab.focusTabEdge(direction);
            self.requestFrame();
            return true;
        }
        return true;
    }

    pub fn focusSidebar(self: *TerminalWorkbench) void {
        if (!self.geometry().sidebarShown()) return;
        self.setFocus(.sidebar);
        self.updateProblemsHighlight();
        if (self.breadcrumbs.activeControl()) |control| control.setFocused(false);
        self.statusbar.main_part.clearFocus();
        if (std.mem.eql(u8, self.activity_bar_part.active_id orelse "", "search")) {
            if (self.search_window.view) |view| view.focus();
        }
    }

    pub fn focusEditor(self: *TerminalWorkbench) void {
        if (!self.layout.isVisible(.editor)) self.layout.setPartHidden(false, .editor) catch {};
        self.setFocus(.editor);
        if (self.activeSidebarViewContainer()) |container| {
            container.cancelHeaderDrag();
            container.focused_header = null;
        }
        if (self.scm.changes) |view| view.blurInput();
        if (self.range_highlights) |highlights| highlights.removeHighlightRange();
        if (self.breadcrumbs.activeControl()) |control| control.setFocused(false);
        self.statusbar.main_part.clearFocus();
        if (self.search_window.view) |view| view.blur();
    }

    pub fn focusStatusBar(self: *TerminalWorkbench) void {
        if (!self.geometry().statusBarVisible()) return;
        self.setFocus(.statusbar);
        self.updateProblemsHighlight();
        if (self.range_highlights) |highlights| highlights.removeHighlightRange();
        if (self.breadcrumbs.activeControl()) |control| control.setFocused(false);
        if (self.statusbar.main_part.focusedHandle() == null) {
            self.statusbar_api.focus(true);
            if (self.statusbar.main_part.focusedHandle() == null) {
                _ = self.statusbar.main_part.focusNextEntry();
            }
        }
        if (self.search_window.view) |view| view.blur();
    }

    fn ensureProblemsView(self: *TerminalWorkbench) !void {
        if (self.problems_view != null) return;
        self.problems_view = MarkersView.init(self.allocator);
        errdefer {
            self.problems_view.?.deinit();
            self.problems_view = null;
        }
        try self.problems_view.?.attach(self.marker_service, .{
            .context = self,
            .open_editor = problemsOpenEditor,
            .selection_changed = problemsSelectionChanged,
            .workspace_root = problemsWorkspaceRoot,
            .focus_editor = problemsFocusEditor,
        });
    }

    /// Upstream `workbench.actions.view.problems`: open the Problems container
    /// in the panel and move focus to the list.
    pub fn showProblems(self: *TerminalWorkbench) !void {
        try markers_contribution.show(self.views_api);
    }

    pub fn toggleProblems(self: *TerminalWorkbench) !void {
        try markers_contribution.toggle(self.views_api);
    }

    fn problemsVisible(self: *const TerminalWorkbench) bool {
        return self.geometry().panelShown() and std.mem.eql(u8, self.geometry().activePanelId(), PROBLEMS_CONTAINER_ID);
    }

    fn problemsFocused(self: *const TerminalWorkbench) bool {
        return self.focus == .problems and self.problemsVisible();
    }

    pub fn hidePanel(self: *TerminalWorkbench) void {
        self.layout.setPartHidden(true, .panel) catch {};
    }

    /// Native mounting and focus, behind IPaneCompositePartService.
    fn openNativePaneComposite(context: *anyopaque, id: []const u8, location: views_mod.ViewContainerLocation, focus: bool) !bool {
        const self: *TerminalWorkbench = @ptrCast(@alignCast(context));
        switch (location) {
            .sidebar => {
                try self.openActivity(id, focus);
                return true;
            },
            .panel => return self.openPanelContainerWithFocus(id, focus),
            .auxiliary_bar => return false,
        }
    }

    pub fn openPanelContainer(self: *TerminalWorkbench, id: []const u8) !bool {
        return self.openPanelContainerWithFocus(id, true);
    }

    fn openPanelContainerWithFocus(self: *TerminalWorkbench, id: []const u8, focus: bool) !bool {
        const was_hidden = !self.layout.isVisible(.panel);
        if (self.output_view) |*view| if (!std.mem.eql(u8, id, OUTPUT_VIEW_ID)) view.body.deinit();
        if (self.repl_view) |*view| if (!std.mem.eql(u8, id, DEBUG_PANEL_ID)) view.body.deinit();
        if (self.problems_view) |*view| if (!std.mem.eql(u8, id, PROBLEMS_CONTAINER_ID)) view.body.deinit();
        if (self.bulk_edit_preview) |*view| if (!std.mem.eql(u8, id, BulkEditPane.ID)) view.body.deinit();
        if (!std.mem.eql(u8, id, TERMINAL_CONTAINER_ID)) self.terminal_tabbed_view.body.deinit();
        if (!try self.panel_part.openPaneCompositeWithFocus(id, focus)) return false;
        if (was_hidden) try self.layout.onPanelOpened();
        try self.syncPanelContainerVisibility();
        if (std.mem.eql(u8, id, PROBLEMS_CONTAINER_ID)) {
            try self.ensureProblemsView();
            if (focus) self.setFocus(.problems);
        } else if (focus and std.mem.eql(u8, id, OUTPUT_VIEW_ID)) {
            self.setFocus(.output);
        } else if (focus and std.mem.eql(u8, id, DEBUG_PANEL_ID)) {
            self.setFocus(.repl);
        } else if (focus and std.mem.eql(u8, id, BulkEditPane.ID)) {
            self.setFocus(.bulk_edit);
        } else if (focus and std.mem.eql(u8, id, TERMINAL_CONTAINER_ID)) {
            self.setFocus(.terminal);
        } else if (focus and self.panel_part.getViewPaneContainer(id) != null) {
            self.setFocus(.panel);
        }
        if (focus) {
            self.statusbar.main_part.clearFocus();
            if (self.breadcrumbs.activeControl()) |control| control.setFocused(false);
            if (self.search_window.view) |view| view.blur();
        }
        self.updateProblemsHighlight();
        self.layoutAll();
        return true;
    }

    /// Keeps the composite-bar title items visible. Upstream `hideIfEmpty`
    /// hides a container only when its active view descriptors are empty;
    /// the built-in Problems/Output/Debug Console/Terminal views have no
    /// `when`, so their tabs stay visible regardless of content. Refactor
    /// Preview's view has `when: ctxEnabled`, and the preview input stands in
    /// for that condition here.
    fn progressChanged(context: *anyopaque) void {
        const self: *TerminalWorkbench = @ptrCast(@alignCast(context));
        self.requestFrame();
    }

    fn outputViewChanged(context: *anyopaque) void {
        const self: *TerminalWorkbench = @ptrCast(@alignCast(context));
        self.syncPanelContainerVisibility() catch {};
        self.requestFrame();
    }

    /// Selects an output channel and reveals the Output view, matching
    /// `IOutputService.showChannel` plus the view reveal used by task logging.
    pub fn showOutputChannel(self: *TerminalWorkbench, id: []const u8, focus: bool) !void {
        if (!try self.output_service.showChannel(id)) return;
        _ = try self.views_api.openView(@import("../vs/workbench/contrib/output/browser/outputView.zig").OutputViewPane, focus);
    }

    /// Appends task-system diagnostics to the `tasks` output channel.
    pub fn appendTaskOutput(self: *TerminalWorkbench, bytes: []const u8) void {
        self.output_service.append(@import("../vs/workbench/services/output/common/output.zig").TASKS_OUTPUT_CHANNEL_ID, bytes) catch {};
    }

    fn syncPanelContainerVisibility(self: *TerminalWorkbench) !void {
        // Built-in panel views have no `when`: upstream `hideIfEmpty` keeps
        // their containers active no matter whether the view body is empty.
        _ = try self.panel_part.pane.setPaneCompositeVisible(PROBLEMS_CONTAINER_ID, true);
        _ = try self.panel_part.pane.setPaneCompositeVisible(OUTPUT_VIEW_ID, true);
        _ = try self.panel_part.pane.setPaneCompositeVisible(DEBUG_PANEL_ID, true);
        _ = try self.panel_part.pane.setPaneCompositeVisible(TERMINAL_CONTAINER_ID, true);
        const bulk_active = std.mem.eql(u8, self.geometry().activePanelId(), BulkEditPane.ID);
        const bulk_has_input = if (self.bulk_edit_preview) |*preview| preview.hasInput() else false;
        _ = try self.panel_part.pane.setPaneCompositeVisible(BulkEditPane.ID, bulk_active or bulk_has_input);
    }

    /// Keeps the editor range highlight in sync with the Problems selection.
    /// The highlight is only shown while Problems owns focus, matching the
    /// upstream `updateRangeHighlights` rule.
    pub fn updateProblemsHighlight(self: *TerminalWorkbench) void {
        const highlights = self.range_highlights orelse return;
        const view = if (self.problems_view) |*value| value else return highlights.removeHighlightRange();
        view.updateRangeHighlights(self.problemsFocused(), if (self.activeTab()) |tab| tab.editor else null, highlights, self.io);
    }

    pub fn setTerminalProfileStorage(self: *TerminalWorkbench, user_data_dir: []const u8) !void {
        try self.terminal_tabbed_view.setProfileStorage(self.allocator, self.io, user_data_dir);
    }

    pub fn terminalFocused(self: *const TerminalWorkbench) bool {
        return self.focusedTerminal() != null;
    }

    pub fn ensureTerminalService(self: *TerminalWorkbench) !*TerminalService {
        if (self.terminal_service) |service| return service;
        if (self.pty_host == null and self.pty_host_enabled) {
            self.pty_host = @import("../vs/platform/terminal/node/ptyHostService.zig").PtyHostService.start(self.allocator, self.io) catch |err| blk: {
                std.log.warn("pty host unavailable, using in-process terminal: {s}", .{@errorName(err)});
                break :blk null;
            };
        }
        const service = try TerminalService.init(self.allocator, self.io, .{
            .workspace_root = self.workspaceFolderPath(),
            .window = &self.window_events,
            .exit_handler = .{ .context = self, .callback = onNativeTerminalExit },
            .configuration = self.configuration,
            .multi_root = self.workspace.getWorkspace().folders.items.len > 1,
            .pty_host = self.pty_host,
        });
        try self.attachTerminalService(service);
        return service;
    }

    fn userTasksPath(self: *TerminalWorkbench, allocator: std.mem.Allocator) !?[]u8 {
        for (self.user_settings_paths) |path| {
            if (!std.mem.endsWith(u8, path, "settings.json")) continue;
            return try std.fs.path.join(allocator, &.{ std.fs.path.dirname(path) orelse path, "tasks.json" });
        }
        return null;
    }

    fn initTaskService(self: *TerminalWorkbench) !void {
        const TaskService = @import("../vs/workbench/contrib/tasks/browser/abstractTaskService.zig").AbstractTaskService;
        self.task_user_tasks_path = self.userTasksPath(self.allocator) catch null;
        const service = try self.allocator.create(TaskService);
        errdefer self.allocator.destroy(service);
        try service.init(self.allocator, &self.commands, self.quick_access.inputService(), &.{}, .{
            .context = self,
            .window = &self.window_events,
            .workspace = .{ .context = self.workspace, .io = self.io },
            .marker_service = self.marker_service,
            .user_tasks_path = self.task_user_tasks_path,
            .output = &self.output_service,
            .run_terminal = runTaskInTerminalHost,
            .reuse_terminal = reuseTaskTerminalHost,
            .terminate_terminal = terminateTaskTerminalHost,
            .show_terminal = showTaskTerminalHost,
            .show_output = showTaskOutputHost,
            .open_tasks_config = openTasksConfigHost,
            .resolve_config = resolveTaskConfigVariable,
            .recent_tasks_get = loadRecentTasksHost,
            .recent_tasks_store = storeRecentTasksHost,
            .is_resource_open = isTaskResourceOpen,
            .save_all = saveEditorsBeforeTaskHost,
            .set_configuration = setTaskConfigurationHost,
            .is_quick_input_visible = taskQuickInputVisibleHost,
        });
        errdefer service.deinit();
        self.task_service = service;
        service.runAutomaticTasks() catch {};
        _ = self.commands.bindings.registerKeybindingRule(.{
            .id = "workbench.action.tasks.build",
            .weight = @backingInt(@import("../vs/platform/keybinding/common/keybindingsRegistry.zig").KeybindingWeight.WorkbenchContrib),
            .bindings = .{ .primary = key_codes.KeyMod.CtrlCmd | key_codes.KeyMod.Shift | @backingInt(key_codes.KeyCode.KeyB) },
        }) catch {};
    }

    /// Called after the extension host has published its task descriptions.
    pub fn attachTaskExtensionHost(self: *TerminalWorkbench, descriptions: []const @import("../vs/workbench/services/extensions/common/extensionHostManager.zig").ExtensionDescription, hooks: @import("../vs/workbench/contrib/tasks/browser/abstractTaskService.zig").ExtensionHooks) void {
        if (self.task_service) |service| service.attachExtensionHost(descriptions, hooks);
    }

    pub fn detachTaskExtensionHost(self: *TerminalWorkbench) void {
        if (self.task_service) |service| {
            service.cancelPending();
            service.detachExtensionHost();
        }
    }

    const task_recent_storage_key = "workbench.tasks.recent";

    fn loadRecentTasksHost(context: *anyopaque, a: std.mem.Allocator) anyerror!?[]const std.json.Value {
        const self: *TerminalWorkbench = @ptrCast(@alignCast(context));
        const text = self.storage_api.get(task_recent_storage_key, .profile, null) orelse return null;
        const value = std.json.parseFromSliceLeaky(std.json.Value, a, text, .{}) catch return null;
        return if (value == .array) value.array.items else null;
    }

    fn storeRecentTasksHost(context: *anyopaque, tasks: []const std.json.Value) anyerror!void {
        const self: *TerminalWorkbench = @ptrCast(@alignCast(context));
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var array = std.json.Array.init(a);
        try array.appendSlice(tasks);
        const text = try std.json.Stringify.valueAlloc(a, std.json.Value{ .array = array }, .{});
        try self.storage_api.store(task_recent_storage_key, .{ .string = text }, .profile, .user);
    }

    fn taskQuickInputVisibleHost(context: *anyopaque) bool {
        const self: *TerminalWorkbench = @ptrCast(@alignCast(context));
        return self.quick_access.isOpen();
    }

    fn setTaskConfigurationHost(context: *anyopaque, key: []const u8, value: []const u8) anyerror!void {
        const self: *TerminalWorkbench = @ptrCast(@alignCast(context));
        try self.configuration_api.updateValue(key, .{ .string = value }, .USER);
    }

    fn saveEditorsBeforeTaskHost(context: *anyopaque) anyerror!void {
        const self: *TerminalWorkbench = @ptrCast(@alignCast(context));
        if (!try self.editors.saveAll(&self.window_events, false)) return error.SaveFailed;
    }

    fn openOutputPathHost(context: *anyopaque, path: []const u8) void {
        const self: *TerminalWorkbench = @ptrCast(@alignCast(context));
        if (std.fs.path.isAbsolute(path)) {
            self.openPathWithOptions(path, .{ .force_text = true }) catch {};
            return;
        }
        const root = self.workspaceFolderPath() orelse return;
        const full = std.fs.path.join(self.allocator, &.{ root, path }) catch return;
        defer self.allocator.free(full);
        self.openPathWithOptions(full, .{ .force_text = true }) catch {};
    }

    fn isTaskResourceOpen(context: ?*anyopaque, path: []const u8) bool {
        const self: *TerminalWorkbench = @ptrCast(@alignCast(context orelse return false));
        return (editor_service_mod.EditorService{ .part = self.part }).findOpenFileTab(self.io, path) != null;
    }

    fn resolveTaskConfigVariable(context: *anyopaque, a: std.mem.Allocator, key: []const u8) anyerror!?[]const u8 {
        const self: *TerminalWorkbench = @ptrCast(@alignCast(context));
        const value = self.configuration_api.getValue(key) orelse return null;
        return switch (value.*) {
            .string => |text| try a.dupe(u8, text),
            .integer => |number| try std.fmt.allocPrint(a, "{d}", .{number}),
            .float => |number| try std.fmt.allocPrint(a, "{d}", .{number}),
            .bool => |flag| if (flag) "true" else "false",
            else => null,
        };
    }

    fn shouldReuseTaskTerminal(task: std.json.Value) bool {
        const task_types = @import("../vs/workbench/contrib/tasks/common/tasks.zig");
        if (task_types.field(task, "isBackground") == .bool and task_types.field(task, "isBackground").bool) return false;
        const presentation = task_types.field(task, "presentationOptions");
        if (task_types.string(presentation, "panel")) |panel| if (std.mem.eql(u8, panel, "new")) return false;
        if (task_types.field(presentation, "close") == .bool and task_types.field(presentation, "close").bool) return false;
        return true;
    }

    fn displayId(task: std.json.Value) []const u8 {
        const task_types = @import("../vs/workbench/contrib/tasks/common/tasks.zig");
        return task_types.string(task, "_id") orelse "";
    }

    fn allowsSharedTaskTerminal(_: *TerminalWorkbench, task: std.json.Value) bool {
        const task_types = @import("../vs/workbench/contrib/tasks/common/tasks.zig");
        const presentation = task_types.field(task, "presentationOptions");
        const panel = task_types.string(presentation, "panel") orelse return true;
        return std.mem.eql(u8, panel, "shared");
    }

    fn rememberTaskTerminal(self: *TerminalWorkbench, task: std.json.Value, terminal_id: usize) void {
        const task_types = @import("../vs/workbench/contrib/tasks/common/tasks.zig");
        const id = task_types.string(task, "_id") orelse return;
        if (self.task_terminal_ids.fetchRemove(id)) |removed| self.allocator.free(removed.key);
        const key = self.allocator.dupe(u8, id) catch return;
        self.task_terminal_ids.put(self.allocator, key, terminal_id) catch self.allocator.free(key);
    }

    fn forgetTaskTerminal(self: *TerminalWorkbench, id: []const u8) void {
        if (self.task_terminal_ids.fetchRemove(id)) |removed| self.allocator.free(removed.key);
    }

    fn reuseTaskTerminalHost(context: *anyopaque, arena: std.mem.Allocator, task: std.json.Value) anyerror!?*terminal_service_mod.TerminalInstance {
        const self: *TerminalWorkbench = @ptrCast(@alignCast(context));
        const task_types = @import("../vs/workbench/contrib/tasks/common/tasks.zig");
        const id = task_types.string(task, "_id") orelse return null;
        const service = try self.ensureTerminalService();
        var terminal_id: ?usize = self.task_terminal_ids.get(id);
        var instance: ?*terminal_service_mod.TerminalInstance = if (terminal_id) |candidate| service.getInstanceFromId(candidate) else null;
        if (instance == null or !instance.?.canReuseProcess()) {
            if (!self.allowsSharedTaskTerminal(task)) return null;
            const presentation = task_types.field(task, "presentationOptions");
            const desired_group = task_types.string(presentation, "group") orelse displayId(task);
            var candidates = self.task_terminal_ids.valueIterator();
            while (candidates.next()) |candidate_id| {
                const candidate = service.getInstanceFromId(candidate_id.*) orelse continue;
                if (!candidate.canReuseProcess()) continue;
                if (candidate.task_group) |group| if (!std.mem.eql(u8, group, desired_group)) continue;
                terminal_id = candidate.id;
                instance = candidate;
                break;
            }
        }
        const reusable = instance orelse return null;
        if (!reusable.canReuseProcess()) return null;
        const terminal_id_value = terminal_id orelse return null;
        const system = @import("../vs/workbench/contrib/tasks/browser/terminalTaskSystem.zig");
        const shell = if (service.profiles.defaultProfile()) |profile| profile.path else if (@import("builtin").os.tag == .windows) "C:\\Windows\\System32\\cmd.exe" else "/bin/sh";
        const launch = try system.launchConfig(arena, task, shell);
        const reused = try service.reuseTaskTerminal(terminal_id_value, launch) orelse {
            self.forgetTaskTerminal(id);
            return null;
        };
        self.rememberTaskTerminal(task, reused.id);
        const presentation_options = task_types.field(task, "presentationOptions");
        if (task_types.field(presentation_options, "clear") == .bool and task_types.field(presentation_options, "clear").bool) {
            reused.emulator.feed("\x1b[2J\x1b[3J\x1b[H");
        }
        const show_reuse = task_types.field(presentation_options, "showReuseMessage");
        reused.show_reuse_message = show_reuse != .bool or show_reuse.bool;
        reused.setTaskGroup(task_types.string(presentation_options, "group") orelse displayId(task));
        if (task_types.field(presentation_options, "echo") != .bool or task_types.field(presentation_options, "echo").bool) {
            if (try system.commandDisplay(arena, task)) |command_line| {
                reused.emulator.feed(try std.fmt.allocPrint(arena, "\r\n> {s}\r\n", .{command_line}));
            }
        }
        const presentation = task_types.field(task, "presentationOptions");
        const reveal = task_types.field(presentation, "reveal");
        const focus = task_types.field(presentation, "focus");
        if (reveal != .integer or reveal.integer == 1) try self.showExtensionTerminal(reused.id, !(focus == .bool and focus.bool));
        self.requestFrame();
        return reused;
    }

    fn runTaskInTerminalHost(context: *anyopaque, arena: std.mem.Allocator, task: std.json.Value) anyerror!?*terminal_service_mod.TerminalInstance {
        const self: *TerminalWorkbench = @ptrCast(@alignCast(context));
        const system = @import("../vs/workbench/contrib/tasks/browser/terminalTaskSystem.zig");
        const task_types = @import("../vs/workbench/contrib/tasks/common/tasks.zig");
        const service = try self.ensureTerminalService();
        const shell = if (service.profiles.defaultProfile()) |profile| profile.path else if (@import("builtin").os.tag == .windows) "C:\\Windows\\System32\\cmd.exe" else "/bin/sh";
        const launch = try system.launchConfig(arena, task, shell);
        const instance = try service.createExtensionTerminal(launch);
        instance.reuse_on_exit = shouldReuseTaskTerminal(task);
        const presentation = task_types.field(task, "presentationOptions");
        const show_reuse = task_types.field(presentation, "showReuseMessage");
        instance.show_reuse_message = show_reuse != .bool or show_reuse.bool;
        instance.setTaskGroup(task_types.string(presentation, "group") orelse displayId(task));
        if (task_types.field(presentation, "echo") != .bool or task_types.field(presentation, "echo").bool) {
            if (try system.commandDisplay(arena, task)) |command_line| {
                instance.emulator.feed(try std.fmt.allocPrint(arena, "\r\n> {s}\r\n", .{command_line}));
            }
        }
        self.rememberTaskTerminal(task, instance.id);
        const reveal = task_types.field(presentation, "reveal");
        const focus = task_types.field(presentation, "focus");
        const show = reveal != .integer or reveal.integer == 1;
        if (show) try self.showExtensionTerminal(instance.id, !(focus == .bool and focus.bool));
        self.requestFrame();
        return instance;
    }

    fn terminateTaskTerminalHost(context: *anyopaque, id: usize) anyerror!void {
        const self: *TerminalWorkbench = @ptrCast(@alignCast(context));
        const service = try self.ensureTerminalService();
        if (service.disposePanelInstance(id, .user)) {
            _ = try self.onPanelTerminalsRemoved(service);
            return;
        }
        for (self.part.group_views.items) |pane| {
            for (pane.tabs.items) |tab| {
                const instance = @import("../vs/workbench/contrib/terminal/browser/terminalEditorInput.zig").TerminalEditorInput.instanceOf(tab.input) orelse continue;
                if (instance.id != id) continue;
                instance.exit_reason = .user;
                return self.performCloseTab(pane, tab);
            }
        }
    }

    fn showTaskTerminalHost(context: *anyopaque, id: usize, focus: bool) anyerror!void {
        const self: *TerminalWorkbench = @ptrCast(@alignCast(context));
        try self.showExtensionTerminal(id, !focus);
    }

    fn showTaskOutputHost(context: *anyopaque) void {
        const self: *TerminalWorkbench = @ptrCast(@alignCast(context));
        self.showOutputChannel(@import("../vs/workbench/services/output/common/output.zig").TASKS_OUTPUT_CHANNEL_ID, true) catch {};
        self.requestFrame();
    }

    fn tasksConfigPath(self: *TerminalWorkbench, allocator: std.mem.Allocator, file: @import("../vs/workbench/contrib/tasks/browser/abstractTaskService.zig").TaskConfigFile) !?[]u8 {
        switch (file) {
            .workspace => {
                const folder = self.workspaceFolderPath() orelse return null;
                return try @import("../vs/workbench/services/configuration/common/configuration.zig").folderConfigPath(allocator, folder, "tasks.json");
            },
            .user => {
                if (self.user_settings_paths.len == 0) return null;
                for (self.user_settings_paths) |path| {
                    if (!std.mem.endsWith(u8, path, "settings.json")) continue;
                    return try std.fs.path.join(allocator, &.{ std.fs.path.dirname(path) orelse path, "tasks.json" });
                }
                return null;
            },
        }
    }

    fn openTasksConfigHost(context: *anyopaque, file: @import("../vs/workbench/contrib/tasks/browser/abstractTaskService.zig").TaskConfigFile) anyerror!void {
        const self: *TerminalWorkbench = @ptrCast(@alignCast(context));
        const path = (try self.tasksConfigPath(self.allocator, file)) orelse return error.TaskConfigUnavailable;
        defer self.allocator.free(path);
        if (!self.text_file_service.exists(path)) {
            self.text_file_service.write(path, "{\n\t\"version\": \"2.0.0\",\n\t\"tasks\": []\n}\n") catch {};
        }
        try self.openPathWithOptions(path, .{});
    }

    fn onNativeTerminalExit(context: *anyopaque, id: usize) void {
        const self: *TerminalWorkbench = @ptrCast(@alignCast(context));
        const service = self.terminal_service orelse return;
        if (service.getInstanceFromId(id)) |instance| self.disposeExitedTerminal(instance) catch |err| std.log.scoped(.terminal).warn("Could not dispose exited terminal: {s}", .{@errorName(err)});
    }

    pub fn attachTerminalService(self: *TerminalWorkbench, service: *TerminalService) !void {
        errdefer service.deinit();
        service.options.configuration_api = self.configuration_api;
        self.terminal_focus_subscription = try service.group.on_did_change_active_instance.listenSignal(self, updatePartFocus);
        errdefer {
            self.terminal_focus_subscription.?.dispose();
            self.terminal_focus_subscription = null;
        }
        if (self.context_keys != null) try self.terminal_context.attach(service);
        self.terminal_service = service;
    }

    pub fn showTerminal(self: *TerminalWorkbench) !void {
        const service = try self.ensureTerminalService();
        if (service.count() == 0) _ = try service.create();
        self.terminal_tabbed_view.setListFocused(false);
        _ = try self.openPanelContainer(TERMINAL_CONTAINER_ID);
        self.revealActiveTerminalTab();
    }

    pub fn toggleTerminal(self: *TerminalWorkbench) !void {
        try self.terminal_action_services.run(.toggle);
    }

    fn terminalConfig(self: *const TerminalWorkbench) terminal_configuration.Config {
        return terminal_configuration.Config.load(self.configuration);
    }

    pub fn focusedTerminal(self: *const TerminalWorkbench) ?*terminal_service_mod.TerminalInstance {
        if (self.focus == .terminal and self.terminalVisible()) return self.terminal_tabbed_view.focusedInstance(self.terminal_service.?);
        if (self.focus != .editor) return null;
        const pane = self.part.viewForGroup(self.service.activeGroup()) orelse return null;
        const tab = pane.activeTab() orelse return null;
        return @import("../vs/workbench/contrib/terminal/browser/terminalEditorInput.zig").TerminalEditorInput.instanceOf(tab.input);
    }

    pub fn newTerminal(self: *TerminalWorkbench) !void {
        try self.terminal_action_services.run(.new);
    }

    pub fn launchTerminalProcess(self: *TerminalWorkbench, name: []const u8, executable: []const u8, args: []const []const u8, cwd: ?[]const u8) !*terminal_service_mod.TerminalInstance {
        return self.terminal_action_services.launchProcess(name, executable, args, cwd);
    }

    pub fn newPanelTerminal(self: *TerminalWorkbench) !void {
        try self.terminal_action_services.newPanelTerminal();
    }

    fn openTerminalEditorWithProfile(context: *anyopaque, profile: terminal_platform.ITerminalProfile) !void {
        const self: *TerminalWorkbench = @ptrCast(@alignCast(context));
        const pane = self.activePane() orelse return error.GroupPaneMissing;
        const service = try self.ensureTerminalService();
        _ = try service.createEditorWithProfile(pane, profile, true);
        self.revealTerminalEditor();
    }

    pub fn createTerminalInEditor(self: *TerminalWorkbench, pane: *GroupPane, parent: ?*terminal_service_mod.TerminalInstance) !*Tab {
        const service = try self.ensureTerminalService();
        const tab = try service.createEditor(pane, parent);
        self.revealTerminalEditor();
        return tab;
    }

    fn revealTerminalEditor(self: *TerminalWorkbench) void {
        self.layoutAll();
        self.focusEditor();
    }

    pub fn openTerminalEditorToSide(self: *TerminalWorkbench, parent: ?*terminal_service_mod.TerminalInstance) !void {
        try self.terminal_action_services.openEditorToSide(parent);
    }

    pub fn movePanelInstanceToEditor(self: *TerminalWorkbench, service: *TerminalService, pane: *GroupPane, index: usize) !void {
        try service.moveToEditor(pane, index);
        try self.revealTerminalEditorMoved(true);
    }

    pub fn revealTerminalEditorMoved(self: *TerminalWorkbench, moved: bool) !void {
        if (moved) {
            if (self.terminal_service.?.count() == 0 and self.terminalPanelActive()) self.hidePanel();
            try self.syncPanelContainerVisibility();
        }
        self.revealTerminalEditor();
    }

    fn moveTerminalToPanel(self: *TerminalWorkbench, pane: *GroupPane, tab: *Tab) !void {
        if (tab.terminal_control == null) return;
        const service = self.terminal_service orelse return;
        try service.moveToTerminalView(pane, tab, self.closeEditorHost());
        try self.showTerminal();
    }

    /// Native presentation boundary for MainThreadTerminalService.
    pub fn showExtensionTerminal(self: *TerminalWorkbench, id: usize, preserve_focus: bool) !void {
        const service = self.terminal_service orelse return;
        if (try service.showInstance(id)) {
            self.terminal_tabbed_view.setListFocused(false);
            _ = try self.openPanelContainerWithFocus(TERMINAL_CONTAINER_ID, !preserve_focus);
            self.revealActiveTerminalTab();
            return;
        }
        for (self.part.group_views.items) |pane| {
            for (pane.tabs.items) |tab| {
                const instance = @import("../vs/workbench/contrib/terminal/browser/terminalEditorInput.zig").TerminalEditorInput.instanceOf(tab.input) orelse continue;
                if (instance.id != id) continue;
                try pane.activateTab(tab);
                pane.group.service.activateGroup(pane.group);
                self.layoutAll();
                if (!preserve_focus) self.focusEditor();
                return;
            }
        }
    }

    pub fn hideExtensionTerminal(self: *TerminalWorkbench, id: usize) void {
        const service = self.terminal_service orelse return;
        if (service.active()) |instance| {
            if (instance.id == id and self.terminalPanelActive()) self.hidePanel();
        }
    }

    pub fn disposeExtensionTerminal(self: *TerminalWorkbench, id: usize) !void {
        const service = self.terminal_service orelse return;
        if (service.disposePanelInstance(id, .extension)) return self.onPanelTerminalsRemoved(service);
        for (self.part.group_views.items) |pane| {
            for (pane.tabs.items) |tab| {
                const instance = @import("../vs/workbench/contrib/terminal/browser/terminalEditorInput.zig").TerminalEditorInput.instanceOf(tab.input) orelse continue;
                if (instance.id != id) continue;
                instance.exit_reason = .extension;
                return self.performCloseTab(pane, tab);
            }
        }
    }

    pub fn killTerminal(self: *TerminalWorkbench) !void {
        try self.terminal_action_services.run(.kill);
    }

    pub fn killPanelTerminal(self: *TerminalWorkbench, index: usize) !void {
        const service = self.terminal_service orelse return;
        service.kill(index);
        try self.onPanelTerminalsRemoved(service);
    }

    pub fn onPanelTerminalsRemoved(self: *TerminalWorkbench, service: *TerminalService) !void {
        if (service.count() == 0) {
            if (self.terminalPanelActive() and self.terminalConfig().hide_on_last_closed) self.hidePanel();
            try self.syncPanelContainerVisibility();
        }
        self.layoutAll();
        self.revealActiveTerminalTab();
    }

    pub fn focusPanelPane(self: *TerminalWorkbench, next: bool) bool {
        return self.terminal_action_services.focusPane(next);
    }

    pub fn focusTerminalListRow(self: *TerminalWorkbench, next: bool) void {
        const service = self.terminal_service orelse return;
        self.terminal_tabbed_view.focusListRow(service, self.geometry().panelRect(), next);
    }

    pub fn terminalPanelActive(self: *const TerminalWorkbench) bool {
        return self.geometry().panelShown() and std.mem.eql(u8, self.geometry().activePanelId(), TERMINAL_CONTAINER_ID);
    }

    fn revealActiveTerminalTab(self: *TerminalWorkbench) void {
        const service = self.terminal_service orelse return;
        self.terminal_tabbed_view.revealActive(service, self.geometry().panelRect());
    }

    pub fn focusTerminal(self: *TerminalWorkbench) !void {
        try self.terminal_action_services.run(.focus);
    }

    pub fn focusNextTerminal(self: *TerminalWorkbench) void {
        self.terminal_action_services.run(.focus_next) catch {};
    }

    pub fn focusPreviousTerminal(self: *TerminalWorkbench) void {
        self.terminal_action_services.run(.focus_previous) catch {};
    }

    pub fn terminalAcceptsPaste(self: *const TerminalWorkbench) bool {
        return self.terminalFocused() and self.context_menu_service.current == null and !self.quick_access.isOpen() and !self.isDialogOpen();
    }

    pub fn splitTerminalTabs(self: *TerminalWorkbench, index: usize) !void {
        const service = self.terminal_service orelse return;
        try service.splitSelectedTabs(index);
        try self.showTerminal();
    }

    pub fn killTerminalTabs(self: *TerminalWorkbench, index: usize) !void {
        const service = self.terminal_service orelse return;
        service.killSelectedTabs(index);
        try self.onPanelTerminalsRemoved(service);
    }

    fn showTerminalRename(self: *TerminalWorkbench, instance: *terminal_service_mod.TerminalInstance) !void {
        const service = self.terminal_service orelse return;
        try terminal_actions.showRenamePicker(service, self.quick_access.inputService(), instance);
    }

    pub fn terminalCount(self: *const TerminalWorkbench) usize {
        const service = self.terminal_service orelse return 0;
        return service.instanceCount();
    }

    pub fn disposeExitedTerminal(self: *TerminalWorkbench, instance: *terminal_service_mod.TerminalInstance) !void {
        const service = self.terminal_service orelse return;
        const exit = instance.exit orelse return;
        reportTerminalExit(exit);
        if (instance.reuse_on_exit and instance.exit_reason == .process) {
            if (instance.show_reuse_message and !instance.reuse_message_shown) {
                instance.emulator.feed("\r\nTerminal will be reused by tasks, press any key to close it.\r\n");
                instance.reuse_message_shown = true;
            }
            return;
        }
        if (service.disposeBackgroundInstance(instance.id, .process)) return;
        for (service.group.instances.items, 0..) |candidate, index| {
            if (candidate == instance) return self.killPanelTerminal(index);
        }
        for (self.part.group_views.items) |pane| {
            for (pane.tabs.items) |tab| {
                if (@import("../vs/workbench/contrib/terminal/browser/terminalEditorInput.zig").TerminalEditorInput.instanceOf(tab.input) == instance) return self.performCloseTab(pane, tab);
            }
        }
    }

    fn reportTerminalExit(exit: @import("../vs/platform/terminal/node/pty.zig").Exit) void {
        if (exit.code) |code| {
            if (code != 0) std.log.scoped(.terminal).warn("Terminal process exited with code {d}", .{code});
        }
        if (exit.signal) |number| std.log.scoped(.terminal).warn("Terminal process exited on signal {d}", .{number});
    }

    pub fn layoutAll(self: *TerminalWorkbench) void {
        const override = if (self.layout.isZenModeActive()) self.zenModeConfiguration().show_tabs else null;
        self.part.handleChangedPartOptions(self.configuration, override);
        self.hovered_sash = null;
        self.layout.layoutTerminal(self.geometry());
        self.syncTerminalSize();
    }

    pub fn syncTerminalSize(self: *TerminalWorkbench) void {
        const service = self.terminal_service orelse return;
        if (!self.terminalVisible()) return;
        self.terminal_tabbed_view.layoutInstances(self.geometry().panelRect(), service);
    }

    fn paneExists(self: *const TerminalWorkbench, pane: *GroupPane) bool {
        for (self.part.group_views.items) |candidate| {
            if (candidate == pane) return true;
        }
        return false;
    }

    fn collapseEmptyPane(self: *TerminalWorkbench, pane: *GroupPane) void {
        self.part.collapseGroup(pane, self.groupTransferHost());
    }

    fn activeGroup(self: *TerminalWorkbench) *editor_groups.EditorGroup {
        return self.service.activeGroup();
    }

    fn paneForGroup(self: *TerminalWorkbench, group: *editor_groups.EditorGroup) ?*GroupPane {
        return self.part.viewForGroup(group);
    }

    pub fn activePane(self: *TerminalWorkbench) ?*GroupPane {
        return self.part.activeView();
    }

    /// First workspace folder, used for the extension host's workspace data.
    pub fn workspaceFolderPath(self: *TerminalWorkbench) ?[]const u8 {
        const folders = self.workspace.getWorkspace().folders.items;
        if (folders.len == 0) return null;
        return folders[0].resource;
    }

    pub fn activeTab(self: *TerminalWorkbench) ?*Tab {
        const pane = self.activePane() orelse return null;
        return pane.activeTab();
    }

    pub fn tabCount(self: *TerminalWorkbench) usize {
        return (editor_service_mod.EditorService{ .part = self.part }).tabCount();
    }

    pub fn groupCount(self: *const TerminalWorkbench) usize {
        return self.service.count();
    }

    pub const OpenOptions = editor_service_mod.OpenOptions;

    /// Opens a path through the editor-groups service. If the resource is
    /// already open in another group, the service reveals that group and the
    /// newly created input is discarded.
    /// Creates the shared language-feature and marker services. Idempotent;
    /// app startup calls it before the extension host and JSON client attach.
    pub fn enableLanguageFeatures(self: *TerminalWorkbench) !void {
        if (self.language_features != null) return;
        try self.ensureConfiguration();
        const features = try self.allocator.create(LanguageFeaturesService);
        errdefer self.allocator.destroy(features);
        features.* = LanguageFeaturesService.init(self.allocator);
        errdefer features.deinit();
        const paste_drop = try paste_drop_host_mod.PasteDropHost.init(self.allocator, .{
            .io = self.io,
            .clipboard = &self.clipboard_service,
            .language_features = features.interface(),
            .bulk_edit = self.bulk_edit_api,
            .configuration = self.configuration_api,
            .notify_context = self,
            .notify = notifyPasteDropError,
            .status_context = self,
            .show_status = showPasteDropSelector,
            .hide_status = hidePasteDropSelector,
            .focus_context = self,
            .has_text_focus = pasteDropHasTextFocus,
            .quick_input = self.quick_input_api,
        });
        errdefer paste_drop.deinit();
        const textual_highlights = try @import("../vs/editor/contrib/wordHighlighter/browser/textualHighlightProvider.zig").TextualMultiDocumentHighlightFeature.create(self.allocator, features.interface());
        errdefer textual_highlights.dispose();
        const marker_service = try self.allocator.create(MarkerService);
        errdefer self.allocator.destroy(marker_service);
        marker_service.* = MarkerService.init(self.allocator);
        errdefer marker_service.deinit();
        const marker_decorations = try MarkerDecorationsService.init(self.allocator, marker_service);
        errdefer marker_decorations.deinit();

        const word_provider = try self.allocator.create(WordBasedCompletionProvider);
        errdefer self.allocator.destroy(word_provider);
        word_provider.* = WordBasedCompletionProvider.init();

        const snippets = try features.completion_provider.register(.{ .language = "*" }, self.snippet_provider.interface());
        errdefer snippets.dispose();
        const words = try features.completion_provider.register(.{ .language = "*" }, word_provider.interface());
        errdefer words.dispose();
        const listener = try marker_service.on_marker_changed.listen(self, onMarkersChanged);
        errdefer marker_service.on_marker_changed.unlisten(listener);
        self.outline_creator = .{
            .models = try self.instantiation.invokeFunction(outline_model.getOutlineModelService, .{}),
            .features = features,
            .configuration = &self.configuration,
            .markers = marker_decorations,
        };
        errdefer self.outline_creator = null;
        try self.outline_creator.?.register(&self.outline_service);
        self.outline_creator.?.models.attachWindow(&self.window_events);
        const json_features = try @import("../vs/workbench/services/language/common/jsonLanguageFeatures.zig").JsonLanguageFeatures.create(self.allocator, features, marker_service);
        errdefer json_features.deinit();
        if (self.json_client) |client| json_features.setClient(client);
        const markdown_features = try @import("../vs/workbench/services/language/common/markdownLanguageFeatures.zig").MarkdownLanguageFeatures.create(
            self.allocator,
            features,
            self.worker_io,
            &self.window_events,
        );
        errdefer markdown_features.deinit();
        markdown_features.setWorkspaceFolder(self.workspaceFolderPath());
        markdown_features.setPasteDropWorkspace(.{
            .context = self,
            .get_workspace_folder = pasteDropGetWorkspaceFolder,
            .get_workspace_folders = pasteDropGetWorkspaceFolders,
            .is_trusted = pasteDropIsTrusted,
            .stat = pasteDropStat,
            .open_text_document = pasteDropOpenDocument,
            .copy_files_configuration = pasteDropCopyFileConfiguration,
            .config_for = pasteDropConfigFor,
            .media_snippets = pasteDropMediaSnippets,
            .now_ms = pasteDropNowMs,
        });
        markdown_features.setOccurrencesHighlightEnabled(self, struct {
            fn enabled(context: *anyopaque, document_uri: ?[]const u8) bool {
                const host: *TerminalWorkbench = @ptrCast(@alignCast(context));
                var arena_state = std.heap.ArenaAllocator.init(host.allocator);
                defer arena_state.deinit();
                const resource = host.markdownConfigResource(arena_state.allocator(), document_uri);
                if (host.configuration_api.getValueWithOverrides("markdown.occurrencesHighlight.enabled", .{ .resource = resource })) |value| {
                    if (value.* == .bool) return value.bool;
                }
                return false;
            }
        }.enabled);
        markdown_features.setPathCompletionsSettings(self, struct {
            fn settings(context: *anyopaque, document_uri: ?[]const u8) @import("../vs/workbench/services/language/common/markdownLanguageFeatures.zig").PathCompletionSettings {
                const host: *TerminalWorkbench = @ptrCast(@alignCast(context));
                return host.markdownPathCompletionSettings(document_uri);
            }
        }.settings);
        markdown_features.setPasteDropSettings(.{
            .context = self,
            .update_links_on_paste = struct {
                fn get(context: *anyopaque) bool {
                    const host: *TerminalWorkbench = @ptrCast(@alignCast(context));
                    return host.configuration_api.getBool("markdown.editor.updateLinksOnPaste.enabled", true);
                }
            }.get,
            .paste_url = struct {
                fn get(context: *anyopaque) markdown_smart.InsertMarkdownLink {
                    const host: *TerminalWorkbench = @ptrCast(@alignCast(context));
                    return markdown_paste_drop.insertMarkdownLinkFromSetting(
                        host.configuration_api.getString("markdown.editor.pasteUrlAsFormattedLink.enabled"),
                        .smartWithSelection,
                    );
                }
            }.get,
            .paste_enabled = struct {
                fn get(context: *anyopaque) markdown_smart.InsertMarkdownLink {
                    const host: *TerminalWorkbench = @ptrCast(@alignCast(context));
                    if (host.configuration_api.getValue("markdown.editor.filePaste.enabled") != null) {
                        return copyFilesInsertSetting(host.configuration_api, "markdown.editor.filePaste.enabled");
                    }
                    return copyFilesInsertSetting(host.configuration_api, "markdown.editor.paste.enabled");
                }
            }.get,
            .drop_enabled = struct {
                fn get(context: *anyopaque) markdown_smart.InsertMarkdownLink {
                    const host: *TerminalWorkbench = @ptrCast(@alignCast(context));
                    return copyFilesInsertSetting(host.configuration_api, "markdown.editor.drop.enabled");
                }
            }.get,
            .drop_copy_into_workspace = struct {
                fn get(context: *anyopaque) markdown_drop_resource.CopyFilesSettings {
                    const host: *TerminalWorkbench = @ptrCast(@alignCast(context));
                    return markdown_drop_resource.readCopyFilesSettings(
                        host.configuration_api.getString("markdown.editor.drop.copyIntoWorkspace"),
                    );
                }
            }.get,
            .paste_copy_into_workspace = struct {
                fn get(context: *anyopaque) markdown_drop_resource.CopyFilesSettings {
                    const host: *TerminalWorkbench = @ptrCast(@alignCast(context));
                    return markdown_drop_resource.readCopyFilesSettings(
                        host.configuration_api.getString("markdown.editor.paste.copyIntoWorkspace"),
                    );
                }
            }.get,
        });
        markdown_features.setDiagnosticsOptions(self, markdownDiagnosticOptions);
        markdown_features.setDiagnosticsPublisher(self, publishMarkdownDiagnostics);
        markdown_features.setCodeActionDiagnostics(self, collectMarkdownCodeActionDiagnostics);
        const workspace_symbols = try @import("../vs/workbench/contrib/markdown/browser/markdownWorkspaceSymbols.zig").Provider.create(self.allocator, markdown_features);
        errdefer workspace_symbols.deinit();
        self.markdown_workspace_symbols_registration = try self.quick_access.workspace_symbols.registry.register(workspace_symbols.interface());
        self.markdown_workspace_symbols = workspace_symbols;
        self.code_lens_cache = try self.instantiation.invokeFunction(@import("../vs/editor/contrib/codelens/browser/codeLensCache.zig").getCodeLensCache, .{});
        const DocumentSemanticTokensFeature = @import("../vs/editor/contrib/semanticTokens/browser/documentSemanticTokens.zig").DocumentSemanticTokensFeature;
        self.document_semantic_tokens = try DocumentSemanticTokensFeature.create(self.allocator, self.model_service_api, &features.document_semantic_tokens_provider, &self.window_events, self.textResourceConfiguration(), self.configuration_api.on_did_change_configuration, if (self.theme_service) |service| service.getActiveTheme().interface() else null);
        self.language_features_api = features.interface();
        _ = try self.services.set(@import("../vs/editor/common/services/languageFeatures.zig").language_features_service_id, &self.language_features_api);
        _ = try self.services.set(@import("../vs/editor/contrib/semanticTokens/browser/documentSemanticTokens.zig").document_semantic_tokens_id, self.document_semantic_tokens.?);
        self.language_features = features;
        self.marker_service = marker_service;
        if (self.task_service) |service| service.host.marker_service = marker_service;
        self.files_configuration.marker_service = marker_service;
        self.marker_decorations = marker_decorations;
        self.json_features = json_features;
        self.markdown_features = markdown_features;
        self.syncMarkdownWorkspaceFolders();
        self.syncMarkdownConfiguration();
        self.paste_drop = paste_drop;
        errdefer self.paste_drop = null;
        const link_edits = try self.allocator.create(@import("../vs/workbench/contrib/markdown/browser/linkUpdater.zig").FeaturesEditsProvider);
        errdefer self.allocator.destroy(link_edits);
        link_edits.* = .{ .features = markdown_features };
        const link_updater = try @import("../vs/workbench/contrib/markdown/browser/linkUpdater.zig").UpdateLinksOnFileRenameHandler.create(self.allocator, .{
            .working_copy_file = self.working_copy_file_api,
            .files = self.file_service_api,
            .bulk_edit = self.bulk_edit_api,
            .dialogs = self.dialog_api,
            .configuration = self.configuration_api,
            .models = self.model_service_api,
            .edits = link_edits.interface(),
        });
        errdefer link_updater.deinit();
        self.markdown_link_updater = link_updater;
        self.markdown_link_updater_edits = link_edits;
        self.marker_navigation = .{ .allocator = self.allocator, .markers = marker_service, .configuration = self.configuration_api };
        self.marker_navigation_api = self.marker_navigation.?.interface();
        _ = try self.services.set(@import("../vs/editor/contrib/gotoError/browser/markerNavigationService.zig").marker_navigation_service_id, &self.marker_navigation_api.?);
        self.word_completion_provider = word_provider;
        self.snippet_registration = snippets;
        self.word_completion_registration = words;
        self.textual_highlight_feature = textual_highlights;
        self.marker_listener = listener;
        if (self.markers_status) |status| status.attach(marker_service);
        if (self.problems_view) |*view| view.setService(marker_service);
        if (self.outline_view) |view| try view.attachMarkerService(marker_service);

        for (self.part.group_views.items) |pane| {
            for (pane.tabs.items) |tab| {
                if (multi_diff_editor_mod.fromTab(tab)) |multi| {
                    for (multi.widget.impl.manager.items) |managed| if (managed.binding()) |binding| if (binding.editor) |widget| {
                        self.attachMultiDiffLanguageServices(widget);
                        self.instantiation.invokeFunction(@import("../vs/editor/editor.all.zig").attachDiffBreadcrumbs, .{widget}) catch {};
                    };
                    continue;
                }
                tab.editor.attachLanguageServices(features, marker_service, marker_decorations);
                paste_drop.attach(tab.editor) catch {};
                json_features.attachDocument(tab.editor.document);
                markdown_features.attachDocument(tab.editor.document);
                if (tab.diff) |diff| {
                    diff.widget.original_editor.attachLanguageServices(features, marker_service, marker_decorations);
                    diff.widget.modified_editor.attachLanguageServices(features, marker_service, marker_decorations);
                    paste_drop.attach(diff.widget.original_editor) catch {};
                    paste_drop.attach(diff.widget.modified_editor) catch {};
                    self.instantiation.invokeFunction(@import("../vs/editor/editor.all.zig").attachDiffBreadcrumbs, .{diff.widget}) catch {};
                }
                self.attachLanguageContributionServices(tab);
            }
        }

        const file_references = try @import("../vs/workbench/contrib/markdown/browser/fileReferences.zig").Command.create(
            self.allocator,
            markdown_features,
            self.notification_api,
            .{
                .context = self,
                .active_resource = markdownFileReferencesActiveResource,
                .show_references = markdownFileReferencesShow,
            },
        );
        errdefer file_references.deinit();
        try self.commands.registerEditorAction(self.instantiation, file_references.actionDescriptor());
        self.markdown_file_references = file_references;
    }

    fn providerCommandHost(self: *TerminalWorkbench) @import("../vs/editor/common/languages.zig").CommandHost {
        return .{ .context = self, .execute = struct {
            fn execute(context: *anyopaque, command: @import("../vs/editor/common/languages.zig").Command) !void {
                const host: *TerminalWorkbench = @ptrCast(@alignCast(context));
                const registered = host.commands.get(command.id) orelse return error.CommandNotFound;
                if (command.arguments) |args| {
                    try registered.executeWithArgument(@import("../vs/platform/commands/common/commands.zig").CommandArgument.from(std.json.Value, &args));
                } else try registered.execute();
            }
        }.execute };
    }

    fn inlayHintMenu(
        context: *anyopaque,
        _: *@import("../vs/editor/browser/widget/codeEditor/codeEditorWidgetTerminal.zig").Editor,
        part: *const @import("../vs/editor/contrib/inlayHints/browser/inlayHints.zig").RenderedInlayHintLabelPart,
        x: usize,
        y: usize,
    ) void {
        const self: *TerminalWorkbench = @ptrCast(@alignCast(context));
        if (part.index >= part.item.hint.label.len) return;
        const label = part.item.hint.label[part.index];
        if (label.location == null and label.command == null) return;
        const tab = self.activeTab() orelse return;
        const ContextMenu = @import("../vs/platform/contextview/browser/contextMenuHandler.zig").Menu;
        const lang = @import("../vs/editor/common/languages.zig");
        const Context = struct {
            allocator: std.mem.Allocator,
            opener: @import("../vs/platform/opener/common/opener.zig").IOpenerService,
            commands: lang.CommandHost,
            workbench: *TerminalWorkbench,
            label: lang.InlayHintLabelPart,
        };
        const menu = ContextMenu.init(self.allocator, Context{
            .allocator = self.allocator,
            .opener = (editor_service_mod.EditorOpening.OpenerAdapter{ .opening = &self.editor_opening }).interface(),
            .commands = self.providerCommandHost(),
            .workbench = self,
            .label = .{ .label = "" },
        }, struct {
            fn run(menu_context: *Context, id: []const u8) anyerror!void {
                const locations = @import("../vs/editor/contrib/inlayHints/browser/inlayHintsLocations.zig");
                if (std.mem.eql(u8, id, "inlay.openLocation")) {
                    if (menu_context.label.location) |location| {
                        if (try menu_context.workbench.openInlayLocation(location)) return;
                    }
                    try locations.openPart(menu_context.allocator, menu_context.label, menu_context.opener, menu_context.commands);
                } else if (std.mem.eql(u8, id, "inlay.goTypeDefinition")) {
                    if (menu_context.label.location) |location| {
                        _ = menu_context.workbench.openInlayNavigation(location, .type_definition, false) catch false;
                    }
                } else if (std.mem.eql(u8, id, "inlay.goImplementation")) {
                    if (menu_context.label.location) |location| {
                        _ = menu_context.workbench.openInlayNavigation(location, .implementation, false) catch false;
                    }
                } else if (std.mem.eql(u8, id, "inlay.goReferences")) {
                    if (menu_context.label.location) |location| {
                        _ = menu_context.workbench.openInlayNavigation(location, .references, false) catch false;
                    }
                } else if (std.mem.eql(u8, id, "inlay.peekDefinition")) {
                    if (menu_context.label.location) |location| {
                        _ = menu_context.workbench.openInlayNavigation(location, .definition, true) catch false;
                    }
                } else if (std.mem.eql(u8, id, "inlay.peekTypeDefinition")) {
                    if (menu_context.label.location) |location| {
                        _ = menu_context.workbench.openInlayNavigation(location, .type_definition, true) catch false;
                    }
                } else if (std.mem.eql(u8, id, "inlay.peekImplementation")) {
                    if (menu_context.label.location) |location| {
                        _ = menu_context.workbench.openInlayNavigation(location, .implementation, true) catch false;
                    }
                } else if (std.mem.eql(u8, id, "inlay.peekReferences")) {
                    if (menu_context.label.location) |location| {
                        _ = menu_context.workbench.openInlayNavigation(location, .references, true) catch false;
                    }
                } else if (std.mem.eql(u8, id, "inlay.runCommand")) {
                    if (menu_context.label.command) |command| try menu_context.commands.execute(menu_context.commands.context, command);
                }
            }
        }.run) catch return;
        const arena = menu.arena.allocator();
        const menu_context = menu.getActionsContext(Context).?;
        menu_context.label = .{
            .label = arena.dupe(u8, label.label) catch "",
            .tooltip = null,
            .location = if (label.location) |location| .{ .uri = arena.dupe(u8, location.uri) catch "", .range = location.range } else null,
            .command = if (label.command) |command| .{ .id = arena.dupe(u8, command.id) catch "", .title = arena.dupe(u8, command.title) catch "" } else null,
        };
        if (menu_context.label.location != null) {
            menu.add("inlay.openLocation", .{ .label = "Go to Definition" }) catch {};
            menu.add("inlay.goTypeDefinition", .{ .label = "Go to Type Definition" }) catch {};
            menu.add("inlay.goImplementation", .{ .label = "Go to Implementations" }) catch {};
            menu.add("inlay.goReferences", .{ .label = "Go to References" }) catch {};
            menu.separator() catch {};
            menu.add("inlay.peekDefinition", .{ .label = "Peek Definition" }) catch {};
            menu.add("inlay.peekTypeDefinition", .{ .label = "Peek Type Definition" }) catch {};
            menu.add("inlay.peekImplementation", .{ .label = "Peek Implementations" }) catch {};
            menu.add("inlay.peekReferences", .{ .label = "Peek References" }) catch {};
        }
        if (menu_context.label.command != null) {
            menu.separator() catch {};
            menu.add("inlay.runCommand", .{ .label = menu_context.label.command.?.title }) catch {};
        }
        const surface = tab.view.surfaceContext();
        self.context_menu_api.showContextMenu(menu, .{ .x = surface.x + x, .y = surface.y + y, .opening_press = true }) catch menu.deinit();
    }

    fn syncMarkdownWorkspaceFolders(self: *TerminalWorkbench) void {
        const features = self.markdown_features orelse return;
        const folders = self.workspace.getWorkspace().folders.items;
        if (folders.len == 0) {
            features.setWorkspaceFolders(&.{});
            return;
        }
        var arena_state = std.heap.ArenaAllocator.init(self.allocator);
        defer arena_state.deinit();
        const paths = arena_state.allocator().alloc([]const u8, folders.len) catch return;
        for (folders, 0..) |folder, index| {
            paths[index] = folder.resource;
        }
        features.setWorkspaceFolders(paths);
    }

    fn syncMarkdownConfiguration(self: *TerminalWorkbench) void {
        const features = self.markdown_features orelse return;
        const style: @import("../vs/workbench/services/language/common/markdownLanguageClient.zig").PreferredMdPathExtensionStyle = blk: {
            const text = self.configuration_api.getString("markdown.preferredMdPathExtensionStyle") orelse break :blk .include_extension;
            if (std.mem.eql(u8, text, "removeExtension")) break :blk .remove_extension;
            break :blk .include_extension;
        };
        features.setPreferredMdPathExtensionStyle(style);
    }

    fn markdownConfigResource(self: *TerminalWorkbench, arena: std.mem.Allocator, document_uri: ?[]const u8) ?[]const u8 {
        _ = self;
        const text = document_uri orelse return null;
        const parsed = markdown_uri.parse(arena, text) catch return text;
        if (std.ascii.eqlIgnoreCase(parsed.scheme, "file")) {
            return markdown_uri.nativeFsPath(arena, parsed) catch text;
        }
        return text;
    }

    fn markdownDiagnosticOptions(
        context: *anyopaque,
        arena: std.mem.Allocator,
        document_uri: ?[]const u8,
    ) @import("markdown_language_server").diagnostics.DiagnosticOptions {
        const self: *TerminalWorkbench = @ptrCast(@alignCast(context));
        const resource = self.markdownConfigResource(arena, document_uri);
        const enabled = if (self.configuration_api.getValueWithOverrides("markdown.validate.enabled", .{ .resource = resource })) |value|
            (value.* == .bool and value.bool)
        else
            false;
        if (!enabled) return .{};
        const ignore_links: []const []const u8 = blk: {
            const value = self.configuration_api.getValueWithOverrides("markdown.validate.ignoredLinks", .{ .resource = resource }) orelse break :blk &.{};
            if (value.* != .array) break :blk &.{};
            var list: std.ArrayList([]const u8) = .empty;
            for (value.array.items) |item| {
                if (item == .string) list.append(arena, item.string) catch break :blk &.{};
            }
            break :blk list.toOwnedSlice(arena) catch &.{};
        };
        return .{
            .validate_references = markdownDiagnosticLevelFor(self, "markdown.validate.referenceLinks.enabled", resource),
            .validate_fragment_links = markdownDiagnosticLevelFor(self, "markdown.validate.fragmentLinks.enabled", resource),
            .validate_file_links = markdownDiagnosticLevelFor(self, "markdown.validate.fileLinks.enabled", resource),
            .validate_markdown_file_link_fragments = markdownDiagnosticLevelFor(self, "markdown.validate.fileLinks.markdownFragmentLinks", resource),
            .validate_unused_link_definitions = markdownDiagnosticLevelFor(self, "markdown.validate.unusedLinkDefinitions.enabled", resource),
            .validate_duplicate_link_definitions = markdownDiagnosticLevelFor(self, "markdown.validate.duplicateLinkDefinitions.enabled", resource),
            .ignore_links = ignore_links,
        };
    }

    fn markdownPathCompletionSettings(
        self: *TerminalWorkbench,
        document_uri: ?[]const u8,
    ) @import("../vs/workbench/services/language/common/markdownLanguageFeatures.zig").PathCompletionSettings {
        var settings = @import("../vs/workbench/services/language/common/markdownLanguageFeatures.zig").PathCompletionSettings{};
        var arena_state = std.heap.ArenaAllocator.init(self.allocator);
        defer arena_state.deinit();
        const resource = self.markdownConfigResource(arena_state.allocator(), document_uri);
        if (self.configuration_api.getValueWithOverrides("markdown.suggest.paths.enabled", .{ .resource = resource })) |value| {
            if (value.* == .bool) settings.enabled = value.bool;
        }
        const path_completions = @import("markdown_language_server").pathCompletions;
        if (self.configuration_api.getValueWithOverrides("markdown.suggest.paths.includeWorkspaceHeaderCompletions", .{ .resource = resource })) |value| {
            if (value.* == .string) {
                settings.include_workspace_header_completions = path_completions.includeWorkspaceHeaderCompletionsFromSetting(value.string);
            }
        }
        return settings;
    }

    fn markdownDiagnosticLevelFor(
        self: *TerminalWorkbench,
        key: []const u8,
        resource: ?[]const u8,
    ) ?@import("markdown_language_server").diagnostics.DiagnosticLevel {
        const value = self.configuration_api.getValueWithOverrides(key, .{ .resource = resource }) orelse return null;
        const text = switch (value.*) {
            .string => |text| text,
            else => return null,
        };
        if (std.mem.eql(u8, text, "inherit")) return null;
        if (std.mem.eql(u8, text, "ignore")) return .ignore;
        if (std.mem.eql(u8, text, "hint")) return .hint;
        if (std.mem.eql(u8, text, "warning")) return .warning;
        if (std.mem.eql(u8, text, "error")) return .@"error";
        return null;
    }

    fn publishMarkdownDiagnostics(
        context: *anyopaque,
        resource: []const u8,
        version: u32,
        values: []const @import("markdown_language_server").diagnostics.Diagnostic,
    ) void {
        const self: *TerminalWorkbench = @ptrCast(@alignCast(context));
        const service = self.marker_service orelse return;
        var arena_state = std.heap.ArenaAllocator.init(self.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const parsed = std.Uri.parse(resource) catch return;
        const marker_resource = markers_mod.Resource.fromUri(arena, parsed) catch return;
        var data = std.array_list.Managed(markers_mod.MarkerData).init(arena);
        for (values) |value| {
            const severity = switch (value.severity) {
                .@"error" => markers_mod.MarkerSeverity.Error,
                .warning => markers_mod.MarkerSeverity.Warning,
                .information => markers_mod.MarkerSeverity.Info,
                .hint => markers_mod.MarkerSeverity.Hint,
            };
            const tags: []const u32 = if (value.tags.unnecessary) blk: {
                const list = arena.alloc(u32, 1) catch break :blk &.{};
                list[0] = markers_mod.MarkerTag.unnecessary;
                break :blk list;
            } else &.{};
            data.append(.{
                .code = value.codeString(),
                .severity = severity,
                .message = value.message,
                .source = "markdown",
                .start_line_number = @intCast(value.range.start.line + 1),
                .start_column = @intCast(value.range.start.character + 1),
                .end_line_number = @intCast(value.range.end.line + 1),
                .end_column = @intCast(value.range.end.character + 1),
                .model_version_id = version,
                .tags = tags,
            }) catch return;
        }
        service.changeOne("markdown", marker_resource, data.items, null) catch {};
    }

    /// Supplies `CodeActionContext.diagnostics` from the Markdown-owned
    /// markers, mirroring the diagnostics the VS Code LSP client attaches to
    /// code-action requests.
    fn collectMarkdownCodeActionDiagnostics(
        context: *anyopaque,
        allocator: std.mem.Allocator,
        model: ITextModel,
        range: Range,
    ) anyerror![]const @import("../vs/workbench/services/language/common/markdownLanguageClient.zig").CodeActionDiagnostic {
        const self: *TerminalWorkbench = @ptrCast(@alignCast(context));
        const service = self.marker_service orelse return &.{};
        var arena_state = std.heap.ArenaAllocator.init(self.allocator);
        defer arena_state.deinit();
        const scratch = arena_state.allocator();
        const resource = try markers_mod.Resource.fromUri(scratch, model.uri());
        const found = try service.read(scratch, .{ .resource = resource, .owner = "markdown" });
        var result = std.array_list.Managed(@import("../vs/workbench/services/language/common/markdownLanguageClient.zig").CodeActionDiagnostic).init(allocator);
        errdefer result.deinit();
        for (found) |marker| {
            const marker_range = Range.init(
                marker.start_line_number,
                marker.start_column,
                marker.end_line_number,
                marker.end_column,
            );
            if (Range.intersectRanges(&range, &marker_range) == null) continue;
            const code_text = marker.code orelse continue;
            const code = @import("../vs/workbench/services/language/common/markdownLanguageFeatures.zig").diagnosticCodeFromString(code_text) orelse continue;
            try result.append(.{
                .code = code,
                .range = .{
                    .start = .{
                        .line = marker.start_line_number - 1,
                        .character = marker.start_column - 1,
                    },
                    .end = .{
                        .line = marker.end_line_number - 1,
                        .character = marker.end_column - 1,
                    },
                },
            });
        }
        return result.toOwnedSlice();
    }

    fn textResourceConfiguration(self: *TerminalWorkbench) ?@import("../vs/editor/common/services/textResourceConfiguration.zig").ITextResourceConfigurationService {
        return self.instantiation.invokeFunction(struct {
            fn get(accessor: @import("../vs/platform/instantiation/common/instantiation.zig").ServicesAccessor) !@import("../vs/editor/common/services/textResourceConfiguration.zig").ITextResourceConfigurationService {
                return (try accessor.get(@import("../vs/editor/common/services/textResourceConfiguration.zig").text_resource_configuration_service_id)).*;
            }
        }.get, .{}) catch null;
    }

    fn stickyHasDefinition(context: *anyopaque, position: @import("../vs/editor/common/core/position.zig").Position) bool {
        const self: *TerminalWorkbench = @ptrCast(@alignCast(context));
        const tab = self.activeTab() orelse return false;
        if (!tab.editor.hasModel()) return false;
        const version = tab.editor.model.getVersionId();
        if (self.sticky_definition_position) |cached| {
            if (std.meta.eql(cached, position) and self.sticky_definition_version == version) return self.sticky_definition_present;
        }
        self.sticky_definition_position = position;
        self.sticky_definition_version = version;
        self.sticky_definition_present = false;
        const features = self.language_features orelse return false;
        const links = @import("../vs/editor/contrib/gotoSymbol/browser/goToSymbol.zig").getDefinitionsAtPosition(
            self.allocator,
            &features.definition_provider,
            tab.editor.model,
            position,
            false,
            .None,
        ) catch return false;
        defer {
            for (links) |link| self.allocator.free(link.uri);
            self.allocator.free(links);
        }
        self.sticky_definition_present = links.len > 0;
        return self.sticky_definition_present;
    }

    fn stickyGoToDefinition(context: *anyopaque, position: @import("../vs/editor/common/core/position.zig").Position) void {
        const self: *TerminalWorkbench = @ptrCast(@alignCast(context));
        const features = self.language_features orelse return;
        const tab = self.activeTab() orelse return;
        if (!tab.editor.hasModel()) return;
        const links = @import("../vs/editor/contrib/gotoSymbol/browser/goToSymbol.zig").getDefinitionsAtPosition(
            self.allocator,
            &features.definition_provider,
            tab.editor.model,
            position,
            false,
            .None,
        ) catch return;
        defer {
            for (links) |link| self.allocator.free(link.uri);
            self.allocator.free(links);
        }
        if (links.len == 0) return;
        self.navigateDefinitionLinks(links, position);
    }

    /// Resolves the target location's symbol definitions for the inlay go-to
    /// action; returns false when the location is in another file/unresolved.
    fn openInlayLocation(self: *TerminalWorkbench, location: @import("../vs/editor/common/languages.zig").Location) !bool {
        return self.openInlayNavigation(location, .definition, false);
    }

    const InlayNavigation = enum { definition, type_definition, implementation, references };

    fn openInlayNavigation(self: *TerminalWorkbench, location: @import("../vs/editor/common/languages.zig").Location, kind: InlayNavigation, force_peek: bool) !bool {
        const tab = self.activeTab() orelse return false;
        if (!tab.editor.hasModel()) return false;
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const current = std_uri.resourceKey(arena.allocator(), tab.editor.model.uri()) catch return false;
        if (!std.mem.eql(u8, current, location.uri)) return false;
        const features = self.language_features orelse return false;
        const symbols = @import("../vs/editor/contrib/gotoSymbol/browser/goToSymbol.zig");
        const position = location.range.getStartPosition();
        const links = switch (kind) {
            .definition => try symbols.getDefinitionsAtPosition(self.allocator, &features.definition_provider, tab.editor.model, position, false, .None),
            .type_definition => try symbols.getTypeDefinitionsAtPosition(self.allocator, &features.type_definition_provider, tab.editor.model, position, false, .None),
            .implementation => try symbols.getImplementationsAtPosition(self.allocator, &features.implementation_provider, tab.editor.model, position, false, .None),
            .references => try symbols.getReferencesAtPosition(self.allocator, &features.reference_provider, tab.editor.model, position, true, false, .None),
        };
        defer {
            for (links) |link| self.allocator.free(link.uri);
            self.allocator.free(links);
        }
        if (links.len == 0) return false;
        if (force_peek) {
            const title = switch (kind) {
                .definition => "Definitions",
                .type_definition => "Type Definitions",
                .implementation => "Implementations",
                .references => "References",
            };
            self.showDefinitionsPeek(links, location.range.getStartPosition(), title);
        } else {
            self.navigateDefinitionLinks(links, location.range.getStartPosition());
        }
        return true;
    }

    fn navigateDefinitionLinks(self: *TerminalWorkbench, links: []const @import("../vs/editor/common/languages.zig").LocationLink, anchor: @import("../vs/editor/common/core/position.zig").Position) void {
        if (links.len == 1) {
            self.navigateToLink(links[0], .{}) catch {};
            return;
        }
        self.showDefinitionsPeek(links, anchor, "Definitions");
    }

    pub fn showDefinitionsPeek(self: *TerminalWorkbench, links: []const @import("../vs/editor/common/languages.zig").LocationLink, anchor: @import("../vs/editor/common/core/position.zig").Position, title: []const u8) void {
        const tab = self.activeTab() orelse return;
        self.dismissDefinitionsPeek();
        const peek = definitions_peek_mod.DefinitionsPeek.create(self.allocator, tab.view, .{
            .context = self,
            .navigate = definitionsPeekNavigate,
        }) catch return;
        self.definitions_peek = peek;
        self.definitions_peek_owner = tab;
        self.definitions_peek_dispose_listener = tab.listenWillDispose(self, definitionsPeekOwnerDisposed) catch {
            self.dismissDefinitionsPeek();
            return;
        };
        self.definitions_peek_model_listener = tab.editor.on_will_change_model.listen(self, definitionsPeekModelChanging) catch {
            self.dismissDefinitionsPeek();
            return;
        };
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var entries: std.ArrayList(definitions_peek_mod.Entry) = .empty;
        defer entries.deinit(self.allocator);
        for (links) |link| {
            const parsed = std.Uri.parse(link.uri) catch continue;
            const path = std_uri.path(parsed, a) catch link.uri;
            const label = std.fmt.allocPrint(a, "{s}:{d}:{d}", .{
                std.fs.path.basename(path),
                link.target_selection_range.startLineNumber,
                link.target_selection_range.startColumn,
            }) catch continue;
            var detail: []const u8 = "";
            if (tab.editor.hasModel()) {
                const current = std_uri.resourceKey(a, tab.editor.model.uri()) catch "";
                if (std.mem.eql(u8, current, link.uri)) {
                    const line = tab.editor.model.getLineContent(link.target_selection_range.startLineNumber) catch null;
                    if (line) |content| {
                        defer content.deinit();
                        var value = content.items;
                        while (value.len > 0 and (value[value.len - 1] == '\n' or value[value.len - 1] == '\r')) value = value[0 .. value.len - 1];
                        detail = std.fmt.allocPrint(a, "{s}", .{value}) catch "";
                    }
                }
            }
            entries.append(self.allocator, .{ .link = link, .label = label, .detail = detail }) catch break;
        }
        peek.show(anchor, title, entries.items) catch self.dismissDefinitionsPeek();
    }

    fn definitionsPeekOwnerDisposed(_: void, self: *TerminalWorkbench) !void {
        self.dismissDefinitionsPeek();
    }

    fn definitionsPeekModelChanging(_: @import("../vs/editor/common/editorCommon.zig").IModelChangedEvent, self: *TerminalWorkbench) !void {
        self.dismissDefinitionsPeek();
    }

    fn dismissDefinitionsPeek(self: *TerminalWorkbench) void {
        if (self.definitions_peek_owner) |owner| {
            if (self.definitions_peek_dispose_listener) |id| owner.unlistenWillDispose(id);
            if (self.definitions_peek_model_listener) |id| owner.editor.on_will_change_model.unlisten(id);
        }
        self.definitions_peek_model_listener = null;
        self.definitions_peek_owner = null;
        self.definitions_peek_dispose_listener = null;
        if (self.definitions_peek) |peek| peek.deinit();
        self.definitions_peek = null;
    }

    fn definitionsPeekNavigate(context: *anyopaque, link: @import("../vs/editor/common/languages.zig").LocationLink) void {
        const self: *TerminalWorkbench = @ptrCast(@alignCast(context));
        self.navigateToLink(link, .{}) catch {};
    }

    fn lookupCommandLabel(context: ?*anyopaque, id: []const u8) ?[]const u8 {
        const self: *TerminalWorkbench = @ptrCast(@alignCast(context orelse return null));
        const service = self.global_service orelse return null;
        return service.labelForCommand(id);
    }

    fn attachLanguageContributionServices(self: *TerminalWorkbench, tab: *Tab) void {
        tab.attachStickyMenuServices(.{ .menu = self.context_menu_api, .commands = self.providerCommandHost() });
        tab.attachStickyDefinitionHost(.{ .context = self, .go = stickyGoToDefinition, .has = stickyHasDefinition });
    }

    fn attachMultiDiffLanguageServices(self: *TerminalWorkbench, widget: *@import("../vs/workbench/browser/parts/editor/editorPane.zig").DiffWidget) void {
        const features = self.language_features orelse return;
        widget.original_editor.attachLanguageServices(features, self.marker_service, self.marker_decorations);
        widget.modified_editor.attachLanguageServices(features, self.marker_service, self.marker_decorations);
    }

    fn onMarkersChanged(_: MarkerChangeEvent, self: *TerminalWorkbench) !void {
        try self.syncPanelContainerVisibility();
    }

    /// Applies declarative language/grammar contributions to the open tabs and
    /// to tabs opened later.
    pub fn setDeclarativeExtensions(self: *TerminalWorkbench, registry: *const extensions_registry.Registry) void {
        if (self.declarative == registry) return;
        self.snippet_provider.setCatalog(registry);
        self.declarative = registry;
        if (self.language_catalog) |catalog| catalog.setDeclarative(registry) catch {};
        if (self.ensureThemeService()) |service| service.setFileIconThemeRegistry(registry) else |_| {}
        self.applyExtensionDefaults(registry) catch {};
    }

    fn registerDeclarativeDefaults(context: *const anyopaque, registry: *@import("../vs/platform/configuration/common/configurationRegistry.zig").ConfigurationRegistry) !void {
        const catalog: *const extensions_registry.Registry = @ptrCast(@alignCast(context));
        for (catalog.extensions) |extension| {
            if (extension.configuration_defaults) |defaults| {
                try configuration_extension_point.registerExtensionDefaults(registry, defaults, extension.id());
            }
        }
    }

    fn applyExtensionDefaults(self: *TerminalWorkbench, catalog: *const extensions_registry.Registry) !void {
        const config = self.configuration orelse return;
        try registerDeclarativeDefaults(catalog, config.registry);
        try config.reload();
    }

    /// Ensures the workspace configuration service exists. Extension
    /// contributions are registered before the host starts, so this can run
    /// before the first settings path/workspace folder is installed.
    pub fn ensureConfigurationReady(self: *TerminalWorkbench) void {
        self.ensureConfiguration() catch {};
    }

    /// Effective configuration data for the extension host's
    /// `$initializeConfiguration` payload.
    pub fn configurationData(self: *TerminalWorkbench, arena: Allocator) !std.json.Value {
        self.ensureConfigurationReady();
        const config = self.configuration orelse return .null;
        return config.getConfigurationData(arena);
    }

    pub fn configureJsonLanguage(self: *TerminalWorkbench) void {
        const client = self.json_client orelse return;
        if (self.configuration == null) return;
        const json_settings = @import("../vs/workbench/services/language/common/jsonLanguageSettings.zig");
        const WorkspaceTrust = @import("../vs/workbench/services/workspaces/common/workspaceTrust.zig").WorkspaceTrustManagementService;

        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const alloc = arena.allocator();

        var folder_uris: std.ArrayListUnmanaged([]const u8) = .empty;
        for (self.workspace.getWorkspace().folders.items) |folder| {
            const uri = std_uri.encodedResource(alloc, .{
                .scheme = "file",
                .path = .{ .raw = folder.resource },
            }) catch continue;
            folder_uris.append(alloc, uri) catch continue;
        }
        const trusted = (WorkspaceTrust{ .io = self.io, .workspace = self.workspace }).isWorkspaceTrusted();
        const task_schema = @import("../vs/workbench/contrib/tasks/common/taskSchema.zig").setting(alloc) catch null;
        const extra_schemas = if (task_schema) |schema| &[_]json_language.JsonSchemaSetting{schema} else &[_]json_language.JsonSchemaSetting{};
        const mapped = json_settings.mapFromConfiguration(alloc, self.configuration_api, folder_uris.items, trusted, if (self.configuration) |service| service.registry else null, extra_schemas) catch return;
        client.configure(mapped.options, mapped.schemas, mapped.policy) catch return;
        if (self.json_features) |features| features.refreshDiagnostics();
    }

    /// Raw `json.schemas` setting used by the JSON language service.
    pub fn jsonSchemasValue(self: *TerminalWorkbench) ?*const std.json.Value {
        const config = self.configuration orelse return null;
        return config.getValue("json.schemas", .{});
    }

    const JsonClientActivation = struct {
        owner: *TerminalWorkbench,
        result: ?*json_language.Client = null,
        completion: @import("../vs/base/common/windowDispatch.zig").Task,
        future: Io.Future(void) = undefined,

        fn run(self: *JsonClientActivation) void {
            defer self.completion.post();
            const dispatch = @import("../vs/base/common/windowDispatch.zig");
            self.result = dispatch.workerCall(self.completion.queue.?.io, json_language.Client.start, .{ self.owner.allocator, self.owner.worker_io }) catch null;
        }

        fn complete(context: *anyopaque, _: i64, _: bool) bool {
            const self: *JsonClientActivation = @ptrCast(@alignCast(context));
            const owner = self.owner;
            self.future.await(self.completion.queue.?.io);
            owner.json_activation = null;
            const client = self.result;
            owner.allocator.destroy(self);
            if (client) |started| {
                if (owner.json_client != null) {
                    started.deinit();
                    return false;
                }
                owner.setJsonLanguageClient(started);
                owner.configureJsonLanguage();
                owner.requestFrame();
                return true;
            }
            return false;
        }

        fn cancel(self: *JsonClientActivation) void {
            self.completion.detach();
            self.future.cancel(self.completion.queue.?.io);
            if (self.result) |client| client.deinit();
            self.owner.allocator.destroy(self);
        }
    };

    fn isJsonLanguage(language_id: []const u8) bool {
        return std.mem.eql(u8, language_id, "json") or
            std.mem.eql(u8, language_id, "jsonc") or
            std.mem.eql(u8, language_id, "snippets");
    }

    /// Lazily activates the in-process JSON language service on the first
    /// `json`, `jsonc`, or `snippets` document, running initialization off the
    /// terminal thread via the window-fiber / window-dispatcher path.
    fn maybeStartJsonLanguageServer(self: *TerminalWorkbench, editor: *Editor) void {
        if (self.json_client != null or self.json_activation != null) return;
        if (!isJsonLanguage(editor.languageId())) return;
        const job = self.allocator.create(JsonClientActivation) catch return;
        job.* = .{
            .owner = self,
            .completion = .{ .queue = &self.window_events, .context = job, .run = JsonClientActivation.complete, .progress = true },
        };
        job.future = self.window_events.io.concurrent(JsonClientActivation.run, .{job}) catch {
            self.allocator.destroy(job);
            return;
        };
        self.json_activation = job;
    }

    fn cancelJsonActivation(self: *TerminalWorkbench) void {
        const job = self.json_activation orelse return;
        self.json_activation = null;
        job.cancel();
    }

    pub fn setJsonLanguageClient(self: *TerminalWorkbench, client: ?*json_language.Client) void {
        if (self.json_client != client) {
            if (self.json_client) |previous| {
                previous.attachWindow(null);
                previous.deinit();
            }
            if (client) |value| value.attachWindow(&self.window_events);
        }
        self.json_client = client;
        if (self.json_features) |features| features.setClient(client);
    }

    // --- begin git / source control

    fn onActiveScmRepositoryChanged(active: ?@import("../vs/workbench/contrib/scm/common/scm.zig").ActiveRepository, self: *TerminalWorkbench) !void {
        self.git_model.setActiveRepository(if (active) |entry| entry.repository.id else null);
    }

    const git_bridge = @import("../vs/workbench/api/browser/mainThreadGitExtensionService.zig");

    pub fn gitConsumer(self: *TerminalWorkbench) ?git_bridge.Consumer {
        if (!self.hosted_scm) return null;
        return .{ .context = self, .update = acceptGitState, .close = closeHostedGit };
    }

    fn acceptGitState(context: *anyopaque, provider: *scm_common.ISCMProvider, state: @import("../vs/workbench/contrib/git/common/gitService.zig").GitRepositoryState) !git_bridge.Projection {
        const self: *TerminalWorkbench = @ptrCast(@alignCast(context));
        const root = provider.root_path.?;
        const first = self.git_model.repositoryForRoot(root) == null;
        const repository = try self.git_model.acceptRepositoryState(provider, state, self.gitOpenOptions());
        if (first) {
            errdefer self.git_model.closeRepository(repository);
            try self.git_file_provider.attachRepository(repository, &self.window_events, self.host_api);
            errdefer self.git_file_provider.detachSingleRepository(repository);
            try onActiveScmRepositoryChanged(self.scm.view_service_api.?.activeRepository(), self);
        }
        if (self.scm.resource_events) |events| events.fire({}) catch {};
        self.requestFrame();
        return .{ .current_refs = repository_mod.GitHistoryProvider.acceptCurrentRefs, .ref_changes = repository_mod.GitHistoryProvider.acceptRefChanges, .history = if (repository.history) |history| history.interface() else null, .fresh = if (state.head) |head| head.ref.commit == null else true };
    }

    fn closeHostedGit(context: *anyopaque, provider: *scm_common.ISCMProvider) void {
        const self: *TerminalWorkbench = @ptrCast(@alignCast(context));
        const repository = self.git_model.repositoryForRoot(provider.root_path.?) orelse return;
        self.git_file_provider.detachSingleRepository(repository);
        self.git_model.closeRepository(repository);
    }

    fn deinitGit(self: *TerminalWorkbench) void {
        self.git_file_provider.detachRepository();
        self.scm.detachProvider();
        self.git_model.deinit();
    }

    /// Creates the git CLI/service, the SCM provider/view and the quick-diff
    /// controller for the workspace folder. A missing git binary, a disabled
    /// `git.enabled` or a non-repository leaves the editor untouched.
    pub fn initGit(self: *TerminalWorkbench) !void {
        try self.git_model.bindWorkspace(self.workspace, self.editor_api, .{ .context = self, .open_repository = scanGitRepository, .close_repository = closeGitRepository });
        for (self.workspace.getWorkspace().folders.items) |folder| {
            try self.openGitRepository(folder.resource);
        }
    }

    /// Asynchronous startup counterpart of `initGit`: binds workspace folder
    /// listeners and launches Git discovery/status on `worker_io` so startup
    /// never blocks the first frame on Git CLI latency.
    pub fn initGitAsync(self: *TerminalWorkbench) !void {
        try self.git_model.bindWorkspace(self.workspace, self.editor_api, .{ .context = self, .open_repository = scanGitRepository, .close_repository = closeGitRepository });
        for (self.workspace.getWorkspace().folders.items) |folder| {
            try scanGitRepository(self, folder.resource);
        }
    }

    fn discoverGitResourceRepository(context: *anyopaque, path: []const u8) !void {
        const self: *TerminalWorkbench = @ptrCast(@alignCast(context));
        // The Git filesystem provider implicitly opens repositories only when
        // there are no workspace folders (the native equivalent of an empty
        // editor window). Normal workspaces use their discovered repositories.
        if (self.hosted_scm or self.workspaceFolderPath() != null) return;
        try self.openGitRepository(path);
    }

    fn captureGitResourceRepository(context: *anyopaque, path: []const u8) !?*@import("../extensions/git/src/model.zig").RepositoryOpenRequest {
        const self: *TerminalWorkbench = @ptrCast(@alignCast(context));
        if (self.hosted_scm or self.workspaceFolderPath() != null) return null;
        return self.git_model.captureRepositoryOpen(path, self.gitOpenOptions());
    }

    fn publishGitResourceRepository(context: *anyopaque, request: *@import("../extensions/git/src/model.zig").RepositoryOpenRequest) !void {
        const self: *TerminalWorkbench = @ptrCast(@alignCast(context));
        if (try self.git_model.publishRepositoryOpen(request, self.gitOpenOptions())) |provider| try self.registerOpenedGitRepository(provider);
    }

    fn scanGitRepository(context: *anyopaque, root: []const u8) !void {
        const self: *TerminalWorkbench = @ptrCast(@alignCast(context));
        try self.git_model.requestRepositoryOpen(root, self.gitOpenOptions(), .{ .context = self, .publish = publishGitResourceRepository });
    }

    fn closeGitRepository(context: *anyopaque, provider: *@import("../extensions/git/src/repository.zig").Repository) void {
        const self: *TerminalWorkbench = @ptrCast(@alignCast(context));
        self.git_file_provider.detachSingleRepository(provider);
        self.scm.unregisterProvider(provider.interface());
        self.git_model.closeRepository(provider);
    }

    fn gitOpenOptions(self: *TerminalWorkbench) @import("../extensions/git/src/model.zig").Model.OpenOptions {
        return .{
            .io = self.io,
            .configuration = self.configuration,
            .context_keys = if (self.context_keys) |keys| keys.interface() else null,
            .window = &self.window_events,
            .host_service = self.host_api,
            .host = .{ .context = self, .open_change = providerOpenChange },
            .on_disabled = gitDisabled,
            .on_disabled_context = self,
            .scan_repository = scanGitRepository,
            .notifications = self.notification_api,
        };
    }

    fn openGitRepository(self: *TerminalWorkbench, root: []const u8) !void {
        const provider = (try self.git_model.openRepository(root, self.gitOpenOptions())) orelse return;
        try self.registerOpenedGitRepository(provider);
    }

    fn registerOpenedGitRepository(self: *TerminalWorkbench, provider: *@import("../extensions/git/src/repository.zig").Repository) !void {
        const scm_api = try self.scm.ensureService();
        if (scm_api.getRepository(provider.id) != null) return;
        const first = self.scm.changes == null;
        errdefer {
            if (first) self.scm.detachProvider();
            self.git_file_provider.detachSingleRepository(provider);
            self.git_model.closeRepository(provider);
        }
        try self.git_file_provider.attachRepository(provider, &self.window_events, self.host_api);
        const quick_providers = provider.quickDiffProviders();
        if (!first) {
            try self.scm.registerProvider(provider.interface(), &quick_providers);
            provider.watch(self.file_service_api) catch {};
            self.requestFrame();
            return;
        }
        try self.mountSCM(provider);
        provider.watch(self.file_service_api) catch {};
    }

    /// SCM views exist independently of extension activation. Only the bundled
    /// Git extension discovers and registers repositories in a hosted window.
    pub fn initSCM(self: *TerminalWorkbench) !void {
        self.hosted_scm = true;
        try self.mountSCM(null);
        self.scm.view_service.?.attachWindow(&self.window_events);
    }

    fn mountSCM(self: *TerminalWorkbench, provider: ?*repository_mod.Repository) !void {
        const file_icons = &(try self.ensureThemeService()).current_file_icon_theme;
        try self.scm.attachViews(.{
            .text_model_service = self.text_model_api,
            .activity_service = &self.activity_service,
            .statusbar_service = &self.statusbar,
            .window = &self.window_events,
            .configuration = self.configuration,
            .context_keys = if (self.context_keys) |keys| keys.interface() else null,
            .changes_host = .{
                .context = self,
                .open_change = scmViewOpen,
                .open_group_changes = struct {
                    fn run(context: *anyopaque, group: *const @import("../vs/workbench/contrib/scm/common/scm.zig").ISCMResourceGroup) !void {
                        const host: *TerminalWorkbench = @ptrCast(@alignCast(context));
                        const command = @import("../extensions/git/src/commands.zig").CommandContribution.multiDiffGroupCommandId(group) orelse return;
                        _ = try host.commands.platform.executeWithArgument(command, @import("../vs/platform/commands/common/commands.zig").CommandArgument.from(@import("../vs/workbench/contrib/scm/common/scm.zig").ISCMResourceGroup, group));
                    }
                }.run,
                .editor_service = self.editor_api,
                .resource_action = scmViewResourceAction,
                .refresh = scmRefresh,
                .focus_editor = scmFocusEditor,
                .commit = scmViewCommit,
                .context_menu = self.context_menu_api,
                .views_service = self.views_api,
                .branch_action = scmBranchAction,
                .status = scmViewStatus,
            },
            .quick_input = self.quick_access.inputService(),
            .history_host = .{
                .context = self,
                .window = &self.window_events,
                .open_change = historyOpenChange,
                .open_changes = historyOpenChanges,
                .status = scmViewStatus,
                .focus_editor = scmFocusEditor,
            },
        });
        if (provider) |native| {
            const quick = native.quickDiffProviders();
            try self.scm.registerProvider(native.interface(), &quick);
            self.scm.attachHistoryProvider(native.interface(), self.theme_palette);
        } else if (self.theme_palette) |theme| {
            self.scm.history.?.setThemeColors(theme);
        }
        if (self.scm.changes) |view| {
            view.input_box.copy_support = &self.copy_support;
            try view.registerList(&self.lists);
            view.file_icons = file_icons;
            view.setThemeColors(self.theme_palette);
        }
        if (self.scm.history) |view| {
            view.file_icons = file_icons;
            try view.registerList(&self.lists);
        }

        try self.scm.attachContainer(&self.sidebar_part, &self.view_descriptor_service, self.explorer_panes.?, self.scm.history.?.provider != null);
        self.requestFrame();
    }

    /// Re-reads git status, the SCM rows, the quick-diff baselines, the
    /// branch/status entry and the activity badge.
    pub fn refreshGitStatus(self: *TerminalWorkbench) void {
        if (self.hosted_scm) {
            if (self.scm.view_service_api.?.activeRepository()) |entry| {
                const provider = entry.repository.provider;
                if (provider.refresh_fn) |refresh| refresh(provider.context);
            }
            return;
        }
        for (self.git_model.repositories()) |provider| {
            provider.refresh() catch {};
            _ = provider.refreshHistoryRefs(true);
        }
    }

    /// Opens a diff between two refs of `path`. `working` uses the open buffer
    /// (including unsaved edits) when the file is open, otherwise the file on
    /// disk. `empty` produces the untracked/deleted side.
    pub fn openDiff(self: *TerminalWorkbench, path: []const u8, left_ref: DiffRef, right_ref: DiffRef) !void {
        try self.git_commands.openDiff(path, left_ref, right_ref);
    }

    /// Opens two file operands as one diff editor, preserving original/modified
    /// order (`code --diff original modified`). The snapshot source reads both
    /// files and marks them as working-file resources; the existing diff pane
    /// owns the side order and labels.
    pub fn openFileDiff(self: *TerminalWorkbench, original_path: []const u8, modified_path: []const u8) !void {
        const DiffSource = struct {
            allocator: Allocator,
            io: Io,
            original_path: []u8,
            modified_path: []u8,

            fn read(context: *anyopaque, allocator: Allocator) anyerror!@import("../vs/editor/browser/widget/diffEditor/diffProviderFactoryService.zig").SnapshotSource.Texts {
                const state: *@This() = @ptrCast(@alignCast(context));
                const original = try std.Io.Dir.cwd().readFileAlloc(state.io, state.original_path, allocator, .limited(256 * 1024 * 1024));
                errdefer allocator.free(original);
                const modified = try std.Io.Dir.cwd().readFileAlloc(state.io, state.modified_path, allocator, .limited(256 * 1024 * 1024));
                errdefer allocator.free(modified);
                const original_resource = try allocator.dupe(u8, state.original_path);
                errdefer allocator.free(original_resource);
                const modified_resource = try allocator.dupe(u8, state.modified_path);
                return .{
                    .original = original,
                    .modified = modified,
                    .original_resource = .{
                        .path = original_resource,
                        .uri = .{ .scheme = "file", .path = .{ .raw = original_resource } },
                        .is_working_file = true,
                    },
                    .modified_resource = .{
                        .path = modified_resource,
                        .uri = .{ .scheme = "file", .path = .{ .raw = modified_resource } },
                        .is_working_file = true,
                    },
                };
            }

            fn destroy(context: *anyopaque) void {
                const state: *@This() = @ptrCast(@alignCast(context));
                state.allocator.free(state.original_path);
                state.allocator.free(state.modified_path);
                state.allocator.destroy(state);
            }
        };

        const source = try self.allocator.create(DiffSource);
        errdefer self.allocator.destroy(source);
        const original_copy = try self.allocator.dupe(u8, original_path);
        errdefer self.allocator.free(original_copy);
        const modified_copy = try self.allocator.dupe(u8, modified_path);
        errdefer self.allocator.free(modified_copy);
        source.* = .{
            .allocator = self.allocator,
            .io = self.io,
            .original_path = original_copy,
            .modified_path = modified_copy,
        };
        try self.editor_opening.requestOpenSnapshotDiff(
            if (self.configuration) |config| config.interface() else null,
            modified_copy,
            .{ .context = source, .read = DiffSource.read, .destroy = DiffSource.destroy },
            std.fs.path.basename(original_copy),
            std.fs.path.basename(modified_copy),
        );
    }

    fn openSnapshotDiff(
        self: *TerminalWorkbench,
        path: []const u8,
        source: @import("../vs/editor/browser/widget/diffEditor/diffProviderFactoryService.zig").SnapshotSource,
        left_label: []const u8,
        right_label: []const u8,
    ) !void {
        try self.editor_opening.requestOpenSnapshotDiff(if (self.configuration) |config| config.interface() else null, path, source, left_label, right_label);
    }

    fn gitDisabled(context: ?*anyopaque, reason: []const u8) void {
        const raw_context = context orelse return;
        const self: *TerminalWorkbench = @ptrCast(@alignCast(raw_context));
        self.setStatusHint("Source Control disabled: {s}", .{reason});
    }

    fn providerOpenChange(context: *anyopaque, provider: *repository_mod.Repository, resource: *repository_mod.GitScmResource) anyerror!void {
        const self: *TerminalWorkbench = @ptrCast(@alignCast(context));
        return self.git_commands.commandsFor(provider).openChange(resource);
    }

    fn scmViewOpen(context: *anyopaque, resource: *scm_common.ISCMResource) !void {
        const self: *TerminalWorkbench = @ptrCast(@alignCast(context));
        if (self.hosted_scm and std.mem.eql(u8, resource.resource_group.provider.provider_id, "git")) {
            return self.git_commands.runResourceAction(.open_change, resource);
        }
        try resource.open(false);
    }

    fn scmViewResourceAction(context: *anyopaque, action: scm_view_mod.ResourceAction, resource: *scm_common.ISCMResource) anyerror!void {
        const self: *TerminalWorkbench = @ptrCast(@alignCast(context));
        self.git_commands.runResourceAction(action, resource);
    }

    fn scmRefresh(context: *anyopaque) void {
        const self: *TerminalWorkbench = @ptrCast(@alignCast(context));
        self.refreshGitStatus();
    }

    fn scmFocusEditor(context: *anyopaque) void {
        const self: *TerminalWorkbench = @ptrCast(@alignCast(context));
        self.focusEditor();
    }

    fn scmViewCommit(context: *anyopaque, message: []const u8, action: scm_view_mod.CommitAction) anyerror!void {
        const self: *TerminalWorkbench = @ptrCast(@alignCast(context));
        try self.git_commands.commitMessage(message, action);
    }

    fn scmViewStatus(context: *anyopaque, message: []const u8) void {
        const self: *TerminalWorkbench = @ptrCast(@alignCast(context));
        self.setStatusHint("{s}", .{message});
    }

    fn scmBranchAction(context: *anyopaque, action: scm_view_mod.BranchAction) void {
        const self: *TerminalWorkbench = @ptrCast(@alignCast(context));
        self.git_commands.runBranchAction(action);
    }

    fn onScmOperation(context: *anyopaque) void {
        const self: *TerminalWorkbench = @ptrCast(@alignCast(context));
        self.refreshGitStatus();
        if (self.scm.history) |view| view.refresh(.reload) catch {};
    }

    fn scmChangesMount(context: *anyopaque, parent: *ui.Node) !void {
        const self: *TerminalWorkbench = @ptrCast(@alignCast(context));
        if (self.scm.changes) |view| try view.mountInput(parent);
    }

    fn scmChangesRenderBody(
        context: *anyopaque,
        grid: *ui.CellGrid,
        rect: ui.Rect,
        focused: bool,
    ) anyerror!void {
        const self: *TerminalWorkbench = @ptrCast(@alignCast(context));
        const view = self.scm.changes orelse return;
        try view.render(grid, rect, focused, .{
            .show_header = false,
            .cell_borders = self.part.cell_borders,
            .border_capabilities = self.part.cell_border_capabilities,
        });
    }

    fn scmChangesHandleKey(context: *anyopaque, event: *ui.KeyEvent) anyerror!bool {
        const self: *TerminalWorkbench = @ptrCast(@alignCast(context));
        const view = self.scm.changes orelse return false;
        return view.handleKey(event);
    }

    fn scmChangesHandleMouse(context: *anyopaque, event: *const ui.MouseEvent, rect: ui.Rect) anyerror!bool {
        const self: *TerminalWorkbench = @ptrCast(@alignCast(context));
        const view = self.scm.changes orelse return false;
        return view.handleMouse(@constCast(event), rect);
    }

    fn scmChangesTitleActions(context: *anyopaque) []const views_mod.TitleAction {
        const self: *TerminalWorkbench = @ptrCast(@alignCast(context));
        const view = self.scm.changes orelse return &.{};
        return view.titleActions();
    }

    fn scmHistoryMount(context: *anyopaque, parent: *ui.Node) !void {
        const self: *TerminalWorkbench = @ptrCast(@alignCast(context));
        if (self.scm.history) |view| try view.body.mount(parent);
    }

    fn scmHistoryRenderBody(
        context: *anyopaque,
        grid: *ui.CellGrid,
        rect: ui.Rect,
        focused: bool,
    ) anyerror!void {
        const self: *TerminalWorkbench = @ptrCast(@alignCast(context));
        const view = self.scm.history orelse return;
        try view.renderWithBorderCapabilities(grid, rect, focused, if (self.part.cell_borders) self.part.cell_border_capabilities else .{});
    }

    fn scmHistoryHandleKey(context: *anyopaque, event: *ui.KeyEvent) anyerror!bool {
        const self: *TerminalWorkbench = @ptrCast(@alignCast(context));
        const view = self.scm.history orelse return false;
        return view.handleKey(event);
    }

    fn scmHistoryHandleMouse(context: *anyopaque, event: *const ui.MouseEvent, rect: ui.Rect) anyerror!bool {
        const self: *TerminalWorkbench = @ptrCast(@alignCast(context));
        const view = self.scm.history orelse return false;
        return view.handleMouse(event, rect);
    }

    fn scmHistoryTitleActions(context: *anyopaque) []const views_mod.TitleAction {
        const self: *TerminalWorkbench = @ptrCast(@alignCast(context));
        const view = self.scm.history orelse return &.{};
        return view.titleActions();
    }

    fn historyOpenChange(context: *anyopaque, item: *const scm_common_history.ISCMHistoryItem, change: *const scm_common_history.ISCMHistoryItemChange) !void {
        const self: *TerminalWorkbench = @ptrCast(@alignCast(context));
        const revision = if (self.scm.history) |view| view.itemRevision(item.*) else item.id;
        try (try self.git_commands.commands()).openHistoryChange(item, change, revision);
    }

    fn historyOpenChanges(context: *anyopaque, item: *const scm_common_history.ISCMHistoryItem, changes: []const scm_common_history.ISCMHistoryItemChange) !void {
        const self: *TerminalWorkbench = @ptrCast(@alignCast(context));
        const revision = if (self.scm.history) |view| view.itemRevision(item.*) else item.id;
        try self.git_commands.openHistoryChanges(item, changes, revision);
    }

    const ShowTabs = layout_service_mod.EditorTabsMode;

    fn boolSetting(self: *TerminalWorkbench, key: []const u8, default: bool) bool {
        const configuration = self.configuration orelse return default;
        return configuration.getBool(key, default);
    }

    fn pathForUri(allocator: Allocator, uri: []const u8) []const u8 {
        const parsed = std.Uri.parse(uri) catch return uri;
        if (!std.mem.eql(u8, parsed.scheme, "file")) return uri;
        return std_uri.fsPath(parsed, allocator) catch uri;
    }

    // --- end git / source control

    /// Borrows the app-owned extension inventory for the Extensions panel and
    /// its enablement actions. Called before the sidebar mounts the container.
    pub fn setExtensionsService(self: *TerminalWorkbench, service: *extensions_workbench_service.ExtensionsWorkbenchService) void {
        if (self.extensions_service) |old| if (old != service) old.detachWindow();
        self.extensions_service = service;
        if (service.feature_registry.getExtensionFeatures().len == 0) @import("../vs/workbench/workbench.common.main.zig").registerExtensionFeatures(&service.feature_registry) catch {};
        _ = self.services.set(extensions_workbench_service.extensions_workbench_service_id, service) catch {};
        service.attachWindow(&self.window_events);
        service.attachWorkspace(self.workspace) catch {};
        service.quick_input = self.quick_input_api;
        service.pane_service = self.pane_composite_api;
        service.dialog_service = self.dialog_api;
        service.context_menu = self.context_menu_api;
        service.open_editor = .{ .context = self, .run = @import("extensionsViewHost.zig").openExtension };
        if (self.extensions_view) |contribution| contribution.setService(service) catch {};
    }

    pub fn setSidebarViewStorage(self: *TerminalWorkbench, user_data_dir: []const u8) !void {
        const state = try view_container_model_mod.ViewDescriptorsState.init(self.allocator, self.io, user_data_dir);
        if (self.view_state_storage) |old| old.deinit();
        self.view_state_storage = state;
        try self.restoreSidebarViewStates();
    }

    fn restoreSidebarViewStates(self: *TerminalWorkbench) !void {
        const state = self.view_state_storage orelse return;
        try state.restore(self.workspace.getWorkspace().folders.items, &.{ self.explorer_view_model, self.scm.view_model });
    }

    fn saveSidebarViewStates(self: *TerminalWorkbench) !void {
        const state = self.view_state_storage orelse return;
        try state.save(self.workspace.getWorkspace().folders.items, &.{ self.explorer_view_model, self.scm.view_model });
    }

    /// Snapshots the active editor's pane selection into the ported editor
    /// navigation history. Called before a jump or before an editor switch.
    pub fn recordNavigation(self: *TerminalWorkbench) void {
        self.recordNavigationWithReason(.USER);
    }

    pub fn recordNavigationWithReason(self: *TerminalWorkbench, reason: editor_mod.EditorPaneSelectionChangeReason) void {
        self.history.recordActiveNavigation(reason);
    }

    pub fn goBackInHistory(self: *TerminalWorkbench) bool {
        return self.history.goBackInHistory();
    }

    pub fn goForwardInHistory(self: *TerminalWorkbench) bool {
        return self.history.goForwardInHistory();
    }

    pub fn openPath(self: *TerminalWorkbench, path: []const u8) !void {
        return self.openPathWithOptions(path, .{});
    }

    pub fn openPreviewPath(self: *TerminalWorkbench, path: []const u8) !void {
        return self.openPathWithOptions(path, .{ .pinned = false });
    }

    fn samePath(self: *TerminalWorkbench, left: []const u8, right: []const u8) bool {
        return text_files.samePath(self.allocator, self.io, left, right);
    }

    pub fn findOpenInput(self: *TerminalWorkbench, path: []const u8) ?*FileEditorInput {
        return (editor_service_mod.EditorService{ .part = self.part }).findOpenFileInput(self.io, path);
    }

    pub fn findOpenImageInput(self: *TerminalWorkbench, path: []const u8) ?*ImagePreviewEditorInput {
        const input = (editor_service_mod.EditorService{ .part = self.part }).findOpenImageInput(self.io, path) orelse return null;
        return @ptrCast(@alignCast(input.context));
    }

    pub fn openPathWithOptions(self: *TerminalWorkbench, path: []const u8, options: OpenOptions) !void {
        try self.editor_opening.openPathWithOptions(path, options);
    }

    /// Window-owned asynchronous execution. Detached reads/decodes are sent
    /// to the backing worker without moving editor state off the window thread.
    pub fn asyncIo(self: *const TerminalWorkbench) Io {
        return self.async_io;
    }

    /// Interactive open: reads/decodes on the async Io and applies the result
    /// on read completion. The synchronous `openPath` remains for startup,
    /// session restore, tests and callers that already run off the TUI thread.
    pub fn requestOpenPath(self: *TerminalWorkbench, path: []const u8) void {
        self.requestOpenPathWithOptions(path, .{});
    }

    pub fn requestOpenPathWithOptions(self: *TerminalWorkbench, path: []const u8, options: OpenOptions) void {
        self.editor_opening.requestOpenPathWithOptions(path, options);
    }

    pub fn setStatusHint(self: *TerminalWorkbench, comptime fmt: []const u8, args: anytype) void {
        const accessor = self.status_hint_accessor orelse return;
        const text = std.fmt.bufPrint(&self.status_hint_buf, fmt, args) catch return;
        accessor.update(.{ .name = "Source Control", .text = text });
    }

    fn cancelAsyncJobs(self: *TerminalWorkbench) void {
        self.external_opener.cancel();
        self.editor_opening.cancel();
        if (self.theme_service) |service| service.cancelColorThemeLoad();
        self.user_keybindings.cancelReload();
        if (self.settings_watcher) |watcher| watcher.cancelReload();
        if (self.sidebar) |sidebar| sidebar.cancelLoad();
        for (self.part.group_views.items) |pane| {
            for (pane.tabs.items) |tab| {
                if (@import("../vs/workbench/contrib/mediaPreview/browser/imagePreviewPane.zig").fromTab(tab)) |preview| preview.cancelLoad();
                if (terminal_markdown_preview.fromTab(tab)) |preview| preview.cancelImageLoads();
            }
        }
    }

    pub fn openActiveImageAsText(self: *TerminalWorkbench) !void {
        try media_actions.reopenActiveImageAsText(self.editor_api);
    }

    /// Opens the first definition target for the cursor. Ports the action
    /// behind upstream's `editor.action.revealDefinition` (F12 in VS Code);
    /// the terminal surfaces it as `Ctrl-]` and through the command bridge.
    pub fn revealDefinition(self: *TerminalWorkbench) !bool {
        return self.runLspAction(go_to_commands.definition.id);
    }

    pub fn revealDeclaration(self: *TerminalWorkbench) !bool {
        return self.runLspAction(go_to_commands.declaration.id);
    }

    pub fn goToTypeDefinition(self: *TerminalWorkbench) !bool {
        return self.runLspAction(go_to_commands.type_definition.id);
    }

    pub fn goToImplementation(self: *TerminalWorkbench) !bool {
        return self.runLspAction(go_to_commands.implementation.id);
    }

    pub fn goToReferences(self: *TerminalWorkbench) !bool {
        return self.runLspAction(go_to_commands.go_to_references.id);
    }

    pub fn showReferences(self: *TerminalWorkbench) !bool {
        return self.runLspAction(go_to_commands.find_references.id);
    }

    pub fn runLspAction(self: *TerminalWorkbench, id: []const u8) !bool {
        const action = go_to_commands.find(id) orelse return false;
        return self.executeSymbolNavigation(action);
    }

    pub fn executeSymbolNavigation(self: *TerminalWorkbench, action: *const go_to_commands.ActionDescriptor) !bool {
        return self.symbol_navigation.runEditorCommand(action);
    }

    fn renameFromMarkdownCommand(self: *TerminalWorkbench, argument: @import("../vs/platform/commands/common/commands.zig").CommandArgument) !void {
        const value = argument.as(std.json.Value) orelse return error.InvalidArguments;
        const array = switch (value.*) {
            .array => |items| items,
            else => return error.InvalidArguments,
        };
        if (array.items.len < 2) return error.InvalidArguments;
        const uri_text = switch (array.items[0]) {
            .string => |text| text,
            else => return error.InvalidArguments,
        };
        const position = switch (array.items[1]) {
            .object => |object| object,
            else => return error.InvalidArguments,
        };
        const line_value = position.get("line") orelse return error.InvalidArguments;
        const character_value = position.get("character") orelse return error.InvalidArguments;
        const line: usize = switch (line_value) {
            .integer => |number| if (number < 0) return error.InvalidArguments else @intCast(number),
            else => return error.InvalidArguments,
        };
        const character: usize = switch (character_value) {
            .integer => |number| if (number < 0) return error.InvalidArguments else @intCast(number),
            else => return error.InvalidArguments,
        };
        var arena_state = std.heap.ArenaAllocator.init(self.allocator);
        defer arena_state.deinit();
        const parsed = std.Uri.parse(uri_text) catch return error.InvalidArguments;
        const path = try std_uri.fsPath(parsed, arena_state.allocator());
        const range = Range.init(line + 1, character + 1, line + 1, character + 1);
        try self.openPathWithOptions(path, .{ .force_text = true, .selection_model = range });
        try self.commands.execute("editor.action.rename");
    }

    fn openLinkAtCursor(self: *TerminalWorkbench) !void {
        const tab = self.activeTab() orelse return;
        const features = self.language_features orelse return;
        if (self.markdown_open_link) |pending| pending.deinit();

        const pending = try self.allocator.create(PendingOpenLink);
        pending.* = .{
            .owner = self,
            .arena = std.heap.ArenaAllocator.init(self.allocator),
            .editor = tab.editor,
            .position = tab.editor.modelCursorPosition(),
        };
        self.markdown_open_link = pending;
        pending.providers = features.link_provider.ordered(
            pending.arena.allocator(),
            tab.editor.model,
            false,
        ) catch {
            pending.deinit();
            return;
        };
        if (pending.providers.len == 0) {
            pending.deinit();
            tab.editor.setMessage("No link provider for this document", .{});
            return;
        }
        pending.requestNext();
    }

    const PendingOpenLink = struct {
        owner: *TerminalWorkbench,
        arena: std.heap.ArenaAllocator,
        editor: *Editor,
        position: Position,
        providers: []const languages.LinkProvider = &.{},
        next_index: usize = 0,
        active_provider: ?languages.LinkProvider = null,
        request: ?@import("../vs/base/common/lifecycle.zig").IDisposable = null,
        finished: bool = false,

        fn ready(context: *anyopaque, result: anyerror!?languages.LinksList) void {
            const self: *PendingOpenLink = @ptrCast(@alignCast(context));
            if (self.finished) return;
            self.request = null;
            const list = result catch {
                self.requestNext();
                return;
            };
            if (list) |links| {
                if (self.open(links)) return;
            }
            self.requestNext();
        }

        fn requestNext(self: *PendingOpenLink) void {
            while (self.next_index < self.providers.len) {
                const provider = self.providers[self.next_index];
                self.next_index += 1;
                self.active_provider = provider;
                if (provider.request_links) |request| {
                    self.request = request(
                        provider.context,
                        self.arena.allocator(),
                        self.editor.model.interface(),
                        .{ .context = self, .complete = ready },
                    ) catch continue;
                    if (self.request == null) continue;
                    return;
                }
                const result = provider.provide_links(
                    provider.context,
                    self.arena.allocator(),
                    self.editor.model.interface(),
                    .None,
                ) catch continue;
                if (result) |links| {
                    if (self.open(links)) return;
                }
            }
            self.finish("No link at cursor");
        }

        fn open(self: *PendingOpenLink, list: languages.LinksList) bool {
            var cursor = self.position;
            var selected: ?*const languages.ILink = null;
            for (list.links) |*link| {
                if (link.range.containsPosition(&cursor)) {
                    selected = link;
                    break;
                }
            }
            if (selected) |link| {
                var resolved = link.*;
                if (resolved.url == null) {
                    if (self.active_provider.?.resolve_link) |resolve| {
                        if (resolve(self.active_provider.?.context, self.arena.allocator(), resolved, .None) catch null) |value| {
                            resolved = value;
                        }
                    }
                }
                if (resolved.url) |url| {
                    self.owner.openUrl(url) catch |err| self.editor.setMessage("Cannot open link: {s}", .{@errorName(err)});
                    if (list.disposable) |disposable| disposable.dispose();
                    self.finish(null);
                    return true;
                }
            }
            if (list.disposable) |disposable| disposable.dispose();
            return false;
        }

        fn finish(self: *PendingOpenLink, message: ?[]const u8) void {
            if (message) |text| self.editor.setMessage("{s}", .{text});
            self.deinit();
        }

        fn deinit(self: *PendingOpenLink) void {
            if (self.finished) return;
            self.finished = true;
            if (self.request) |request| request.dispose();
            if (self.owner.markdown_open_link == self) self.owner.markdown_open_link = null;
            const allocator = self.owner.allocator;
            self.arena.deinit();
            allocator.destroy(self);
        }

        fn disposeList(list: languages.LinksList) void {
            if (list.disposable) |disposable| disposable.dispose();
        }
    };

    fn openUrl(self: *TerminalWorkbench, url: []const u8) !void {
        if (std.mem.startsWith(u8, url, "command:")) {
            try self.commands.execute(url["command:".len..]);
            return;
        }
        if (std.mem.startsWith(u8, url, "file:") or std.mem.startsWith(u8, url, "untitled:")) {
            var scratch = std.heap.ArenaAllocator.init(self.allocator);
            defer scratch.deinit();
            const arena = scratch.allocator();
            const range = parseLinkUrlRange(arena, url) orelse Range.init(1, 1, 1, 1);
            const link = languages.LocationLink{
                .uri = try arena.dupe(u8, url),
                .range = range,
                .target_selection_range = range,
            };
            try self.navigateToLink(link, .{ .beside = self.markdownOpenBeside() });
            return;
        }
        try self.external_opener.requestOpen(url);
    }

    fn parseLinkUrlRange(arena: std.mem.Allocator, url: []const u8) ?Range {
        const hash = std.mem.indexOfScalar(u8, url, '#') orelse return null;
        var fragment = url[hash + 1 ..];
        if (fragment.len == 0 or (fragment[0] != 'L' and fragment[0] != 'l')) return null;
        fragment = fragment[1..];
        const comma = std.mem.indexOfScalar(u8, fragment, ',');
        const line_text = if (comma) |index| fragment[0..index] else fragment;
        if (line_text.len == 0) return null;
        const line = std.fmt.parseInt(usize, line_text, 10) catch return null;
        var column: usize = 1;
        if (comma) |index| {
            const rest = fragment[index + 1 ..];
            const dash = std.mem.indexOfScalar(u8, rest, '-');
            const col_text = if (dash) |end| rest[0..end] else rest;
            if (col_text.len > 0) column = std.fmt.parseInt(usize, col_text, 10) catch 1;
        }
        _ = arena;
        return Range.init(line, column, line, column);
    }

    fn focusSideEditorGroup(self: *TerminalWorkbench) !void {
        self.editor_opening.group_actions.transfer.layout(self.editor_opening.group_actions.transfer.copy.context);
        const source = self.part.activeView() orelse return error.GroupPaneMissing;
        const direction = self.editor_opening.group_actions.preferredSideBySideDirection();
        const destination = try self.part.findGroup(.{ .direction = direction }, source, false) orelse
            try self.editor_opening.group_actions.newEmptyGroup(direction);
        destination.focus();
    }

    fn markdownOpenBeside(self: *TerminalWorkbench) bool {
        const value = self.configuration_api.getValue("markdown.links.openLocation") orelse return false;
        return switch (value.*) {
            .string => |text| std.mem.eql(u8, text, "beside"),
            else => false,
        };
    }

    const NavigateLinkOptions = struct { beside: bool = false };

    fn navigateToLink(self: *TerminalWorkbench, link: languages.LocationLink, options: NavigateLinkOptions) !void {
        const range = link.target_selection_range;
        const active = self.activeTab() orelse return;
        const parsed = std.Uri.parse(link.uri) catch {
            active.editor.setMessage("Cannot open location: {s}", .{link.uri});
            return;
        };
        if (!std.mem.eql(u8, parsed.scheme, "file")) {
            // `GoToDefinition` opens its URI through ICodeEditorService upstream.
            // A provider-backed document (for example generated metadata) must
            // resolve through the same editor opening service as other resources.
            try self.code_editor_api.openCodeEditor(.{ .resource = parsed, .selection = range, .selection_utf16 = link.target_selection_range_utf16, .pinned = true });
            return;
        }

        var path_arena = std.heap.ArenaAllocator.init(self.allocator);
        defer path_arena.deinit();
        const path = try std_uri.fsPath(parsed, path_arena.allocator());
        var scratch = std.heap.ArenaAllocator.init(self.allocator);
        defer scratch.deinit();
        const current_uri = try std_uri.resourceKey(scratch.allocator(), active.editor.model.uri());
        if (std.mem.eql(u8, current_uri, link.uri) or self.samePath(active.editor.path, path)) {
            if (link.target_selection_range_utf16) |selection| try editor_service_mod.EditorOpening.revealUtf16Range(active.editor, selection) else try active.editor.setSelection(range);
            self.focusEditor();
        } else {
            if (options.beside) try self.focusSideEditorGroup();
            self.openPathWithOptions(path, .{ .force_text = true, .selection_model = if (link.target_selection_range_utf16 == null) range else null, .selection_range_utf16 = link.target_selection_range_utf16 }) catch |err| {
                if (self.activeTab()) |tab| tab.editor.setMessage("Cannot open location: {s}", .{@errorName(err)});
                return;
            };
        }
    }

    pub fn gotoSymbolInEditor(self: *TerminalWorkbench) !bool {
        return self.symbol_quick_access.provide();
    }

    /// Delivers a keydown to the editor contributions before the built-in
    /// extension key handlers run. Upstream's text area fires
    /// `CodeEditorWidget.onKeyDown` to the contributions before keybinding
    /// dispatch, so a Vim motion key must reach the hover first; otherwise a
    /// hover opened with `gh` never sees the motion that should dismiss it.
    ///
    /// Returns true when a focused editor widget (hover, find, suggest, sticky
    /// scroll) owns the keyboard. The extension handler must be skipped then so
    /// the key reaches that widget through the normal view dispatch.
    pub fn notifyEditorKeyDown(self: *TerminalWorkbench, event: *ui.KeyEvent) bool {
        const tab = self.activeTab() orelse return false;
        if (tab.isDiff() or tab.isMultiDiff() or tab.isImage() or tab.hasCustomControl()) return false;
        tab.ensureControllers() catch return false;
        const controllers = tab.controllers orelse return false;
        controllers.editor.onBeforeInteractionEvent();
        if (controllers.editor.getInstantiatedContribution(@import("../vs/editor/contrib/hover/browser/contentHoverController.zig").ContentHoverController)) |hover| {
            _ = self.ensureContextKeys() catch return false;
            const service = self.ensureGlobalService() catch return false;
            _ = hover.onKeyDownWithResolution(event, service.softDispatch(event.*));
        }
        return !tab.view.hasEditorFocus();
    }

    /// Shows or focuses the content hover at the cursor, matching upstream's
    /// `editor.action.showHover`.
    pub fn showHover(self: *TerminalWorkbench) !bool {
        const tab = self.activeTab() orelse return false;
        try tab.ensureControllers();
        const controllers = tab.focusedControllers() orelse return false;
        return hover_actions.showOrFocusHover(controllers.editor.interface(), .FocusIfVisible);
    }

    pub fn activateIndex(self: *TerminalWorkbench, index: usize) !void {
        try self.group_actions.activateIndex(index);
    }

    /// Closes the tab showing `path`, if any. Used by extension tab commands.
    pub fn closePath(self: *TerminalWorkbench, path: []const u8) !bool {
        for (self.part.group_views.items) |pane| {
            for (pane.tabs.items) |tab| {
                if (!self.samePath(tab.editor.path, path)) continue;
                return self.closeTab(pane, tab);
            }
        }
        return false;
    }

    pub fn switchTab(self: *TerminalWorkbench, delta: isize) !void {
        try self.group_actions.switchTab(delta);
    }

    pub fn switchGroup(self: *TerminalWorkbench, delta: isize) !void {
        self.part.setMaximizedGroup(null);
        const groups = try self.service.getGroups(self.allocator, .CREATION_TIME);
        defer self.allocator.free(groups);
        if (groups.len <= 1) return;

        const current = for (groups, 0..) |group, index| {
            if (group == self.service.activeGroup()) break index;
        } else 0;

        const count: isize = @intCast(groups.len);
        var offset: isize = 1;
        while (offset <= count) : (offset += 1) {
            const next_index: usize = @intCast(@mod(@as(isize, @intCast(current)) + delta * offset, count));
            const candidate = groups[next_index];
            if (candidate == self.service.activeGroup()) continue;
            const pane = self.paneForGroup(candidate) orelse continue;
            if (pane.tabs.items.len == 0) continue;
            self.service.activateGroup(candidate);
            pane.syncActivePane();
            if (self.activeTab()) |tab| try tab.ensureControllers();
            return;
        }
    }

    pub const GroupDirection = enum { left, right, up, down };

    fn findAdjacentPane(self: *TerminalWorkbench, direction: editor_groups.GroupDirection, wrap: bool) !?*GroupPane {
        self.layoutAll();
        return self.part.findGroup(.{ .direction = direction }, self.activePane() orelse return null, wrap);
    }

    fn focusPane(_: *TerminalWorkbench, pane: *GroupPane) !void {
        if (pane.activeTab()) |tab| try tab.ensureControllers();
        pane.focus();
    }

    fn onEditorGroupsChanged(self: *TerminalWorkbench) !void {
        self.layoutAll();
        self.requestFrame();
    }

    fn onEditorPartFocus(_: void, self: *TerminalWorkbench) !void {
        const pane = self.activePane() orelse return;
        pane.syncActivePane();
        self.layoutAll();
        if (pane.activeTab()) |tab| try tab.ensureControllers();
        self.focusEditor();
    }

    /// `<C-w>h/j/k/l`: focus the nearest pane in a direction using the laid-out
    /// grid rectangles. This mirrors VS Code's directional group navigation
    /// without needing the browser grid's DOM geometry.
    pub fn navigateGroup(self: *TerminalWorkbench, direction: GroupDirection) !void {
        const target = try self.findAdjacentPane(switch (direction) {
            .left => .LEFT,
            .right => .RIGHT,
            .up => .UP,
            .down => .DOWN,
        }, false) orelse return;
        self.service.activateGroup(target.group);
        if (target.activeTab() == null and target.tabs.items.len > 0) {
            try target.activateTab(target.tabs.items[0]);
        }
        target.syncActivePane();
        if (self.activeTab()) |tab| try tab.ensureControllers();
    }

    /// Port of the `workbench.action.focus*Group` family. `wrap` matches
    /// upstream's focus actions, which wrap at the grid edge.
    pub fn focusGroupDirection(self: *TerminalWorkbench, direction: editor_groups.GroupDirection) !void {
        const target = try self.findAdjacentPane(direction, true) orelse return;
        try self.focusPane(target);
    }

    pub fn focusGroupLocation(self: *TerminalWorkbench, location: GroupLocation) !void {
        self.layoutAll();
        const source = self.activePane() orelse return;
        if (try self.part.findGroup(.{ .location = location }, source, true)) |view| try self.focusPane(view);
    }

    pub fn focusActiveGroup(self: *TerminalWorkbench) !void {
        const pane = self.activePane() orelse return;
        try self.focusPane(pane);
    }

    fn destroyPane(self: *TerminalWorkbench, pane: *GroupPane) void {
        self.part.destroyGroup(pane, self.groupTransferHost());
    }

    pub fn cycleGroup(self: *TerminalWorkbench) !void {
        try self.focusGroupLocation(.next);
    }

    pub fn closeAllEditors(self: *TerminalWorkbench) !void {
        try self.group_actions.closeAllEditors();
    }

    pub fn closeOtherEditors(self: *TerminalWorkbench) !void {
        try self.group_actions.closeOtherEditors();
    }

    pub fn lastEditorInGroup(self: *TerminalWorkbench) !void {
        try self.group_actions.lastEditorInGroup();
    }

    pub fn previousEditor(self: *TerminalWorkbench) !void {
        try self.group_actions.previousEditor();
    }

    pub fn revertAndCloseActiveEditor(self: *TerminalWorkbench) !void {
        try self.group_actions.revertAndCloseActiveEditor();
    }

    pub fn moveActiveEditor(self: *TerminalWorkbench, to: []const u8, by: []const u8, value: usize) !void {
        try @import("../vs/workbench/browser/parts/editor/editorCommands.zig").moveActiveEditor(&self.group_actions, to, by, value);
    }

    pub fn showExplorer(self: *TerminalWorkbench) !void {
        if (try self.showActivityById("explorer")) self.focusSidebar();
    }

    /// Preferred side-by-side split direction from
    /// `workbench.editor.openSideBySideDirection` (upstream
    /// `preferredSideBySideGroupDirection`).
    pub fn preferredSideBySideDirection(self: *TerminalWorkbench) editor_groups.GroupDirection {
        return editor_groups.preferredSideBySideGroupDirection(if (self.configuration) |config| config.interface() else null);
    }

    /// Port of `workbench.action.splitEditor`: duplicate the active editor
    /// into a new group in the preferred side-by-side direction.
    pub fn splitActive(self: *TerminalWorkbench, direction: SplitDirection) !void {
        try self.splitActiveInDirection(switch (direction) {
            .horizontal => .RIGHT,
            .vertical => .DOWN,
        });
    }

    pub fn splitActiveInDirection(self: *TerminalWorkbench, direction: editor_groups.GroupDirection) !void {
        try self.group_actions.splitActiveInDirection(direction);
    }

    fn copyTabIntoPaneWithOptions(self: *TerminalWorkbench, target: *GroupPane, tab: *Tab, options: group_mod.EditorOpenOptions) !*Tab {
        return target.copyEditor(tab, options, self.copyEditorHost());
    }

    fn groupTransferHost(self: *TerminalWorkbench) @import("../vs/workbench/browser/parts/editor/editorPart.zig").EditorPart(GroupPane).TransferHost {
        return .{
            .copy = self.copyEditorHost(),
            .move = .{ .context = self, .will_move = willMoveEditor, .discard = discardTransferPane, .focus_editor = focusEditorAfterTransfer },
            .invalidate_pane = struct {
                fn run(context: *anyopaque, pane: *GroupPane) void {
                    const host: *TerminalWorkbench = @ptrCast(@alignCast(context));
                    host.editor_drop_target.invalidateDragPane(pane);
                }
            }.run,
            .clear_drag = struct {
                fn run(context: *anyopaque) void {
                    const host: *TerminalWorkbench = @ptrCast(@alignCast(context));
                    host.editor_drop_target.clearTabDrag();
                }
            }.run,
            .layout = struct {
                fn run(context: *anyopaque) void {
                    const host: *TerminalWorkbench = @ptrCast(@alignCast(context));
                    host.layoutAll();
                }
            }.run,
            .focus_editor = focusWindowEditor,
        };
    }

    fn copyEditorHost(self: *TerminalWorkbench) GroupPane.CopyEditorHost {
        return .{
            .context = self,
            .view_factory = self.view_factory,
            .async_io = self.async_io,
            .images = &self.images,
            .window = &self.window_events,
            .configure = configureCopiedPane,
            .discard = discardTransferPane,
            .create_terminal = copyTerminalPane,
        };
    }

    fn configureCopiedPane(context: *anyopaque, tab: *Tab) void {
        const self: *TerminalWorkbench = @ptrCast(@alignCast(context));
        self.editor_configuration.applyToTab(tab);
        self.attachLanguageContributionServices(tab);
        self.instantiation.invokeFunction(@import("../vs/workbench/workbench.common.main.zig").attachCodeEditorContributions, .{tab.editor}) catch {};
        // Copied panes are fresh editor views, not fresh inputs: they bypass
        // `configure_editor`, so attach the per-editor paste/drop binding here
        // as well. It is idempotent.
        if (self.paste_drop) |paste_drop| {
            paste_drop.attach(tab.editor) catch {};
            if (tab.diff) |diff| {
                paste_drop.attach(diff.widget.original_editor) catch {};
                paste_drop.attach(diff.widget.modified_editor) catch {};
            }
        }
        if (tab.diff) |diff| {
            self.instantiation.invokeFunction(@import("../vs/workbench/workbench.common.main.zig").attachCodeEditorContributions, .{diff.widget.original_editor}) catch {};
            self.instantiation.invokeFunction(@import("../vs/workbench/workbench.common.main.zig").attachCodeEditorContributions, .{diff.widget.modified_editor}) catch {};
        }
        self.instantiation.invokeFunction(@import("../vs/workbench/workbench.common.main.zig").attachDiffEditorContributions, .{tab}) catch {};
        if (!tab.isImage()) self.registerWorkingCopy(tab);
    }

    fn copyTerminalPane(context: *anyopaque, target: *GroupPane, parent: *anyopaque) !*Tab {
        const self: *TerminalWorkbench = @ptrCast(@alignCast(context));
        const instance: *terminal_service_mod.TerminalInstance = @ptrCast(@alignCast(parent));
        return self.createTerminalInEditor(target, instance);
    }

    pub fn closeActive(self: *TerminalWorkbench) !bool {
        try self.group_actions.closeActiveEditor();
        return false;
    }

    /// Closes the active tab without the dirty confirmation.
    pub fn forceCloseActive(self: *TerminalWorkbench) !void {
        self.part.active_sash = null;
        self.editor_drop_target.clearTabDrag();
        const pane = self.activePane() orelse return;
        const tab = pane.activeTab() orelse return;
        try self.performCloseTab(pane, tab);
    }

    /// Force-closes every tab in the active group without the dirty
    /// confirmation. `:q!` uses this; the group is removed when it empties and
    /// another group remains.
    pub fn forceCloseActiveGroup(self: *TerminalWorkbench) !void {
        self.part.active_sash = null;
        self.editor_drop_target.clearTabDrag();
        const pane = self.activePane() orelse return;
        const tab_count = pane.tabs.items.len;
        var index: usize = 0;
        while (index < tab_count) : (index += 1) {
            const tab = pane.activeTab() orelse break;
            try self.performCloseTab(pane, tab);
        }
    }

    /// The group owns dirty-close confirmation; the host supplies disposal
    /// and focus at the terminal boundary.
    pub fn closeTab(self: *TerminalWorkbench, pane: *GroupPane, tab: *Tab) !bool {
        try self.group_actions.closeEditor(pane, tab);
        return false;
    }

    pub fn closeEditorHost(self: *TerminalWorkbench) GroupPane.CloseHost {
        return .{
            .context = self,
            .prepare_dialog = struct {
                fn run(context: *anyopaque) void {
                    const host: *TerminalWorkbench = @ptrCast(@alignCast(context));
                    host.part.active_sash = null;
                    host.editor_drop_target.clearTabDrag();
                    host.editor_drop_target.last_tab_click = null;
                }
            }.run,
            .focus_editor = struct {
                fn run(context: *anyopaque, tab: ?*Tab) void {
                    const host: *TerminalWorkbench = @ptrCast(@alignCast(context));
                    if (tab) |target| host.focusEditorAfterDialog(target) else host.focusActiveEditor();
                }
            }.run,
            .is_alive = struct {
                fn run(context: *anyopaque, pane: *GroupPane, tab: *Tab) bool {
                    const host: *TerminalWorkbench = @ptrCast(@alignCast(context));
                    return host.paneExists(pane) and pane.indexOfTab(tab) != null;
                }
            }.run,
            .close_tab = struct {
                fn run(context: *anyopaque, pane: *GroupPane, tab: *Tab) !void {
                    const host: *TerminalWorkbench = @ptrCast(@alignCast(context));
                    try host.performCloseTab(pane, tab);
                }
            }.run,
            .report_error = struct {
                fn run(context: *anyopaque, err: anyerror) void {
                    const host: *TerminalWorkbench = @ptrCast(@alignCast(context));
                    host.reportDialogError(err);
                }
            }.run,
        };
    }

    fn reportDialogError(self: *TerminalWorkbench, err: anyerror) void {
        if (self.activeTab()) |tab| {
            tab.editor.setMessage("Close failed: {s}", .{@errorName(err)});
        }
        self.focusActiveEditor();
    }

    fn focusEditorAfterDialog(self: *TerminalWorkbench, tab: *Tab) void {
        self.focusEditor();
        tab.focusEditor();
    }

    fn focusActiveEditor(self: *TerminalWorkbench) void {
        self.focusEditor();
        if (self.activeTab()) |tab| tab.focusEditor();
    }

    pub fn reopenLastClosedEditor(self: *TerminalWorkbench) bool {
        return self.history.reopenLastClosedEditor();
    }

    /// Detaches raw editor view-event handlers before a tab destroys its
    /// editor. Upstream disposes the outline/pane before the editor; the
    /// terminal keeps one shared OutlinePane, so it must let go of the editor
    /// while the editor is still alive.
    fn detachTabViewHandlers(self: *TerminalWorkbench, tab: *Tab) void {
        if (self.context_keys != null) {
            self.workbench_context.detachEditor(tab.editor);
            if (tab.diff) |diff| self.workbench_context.detachEditor(diff.widget.original_editor);
        }
        if (self.outline_view) |view| view.detachDisposedEditor(tab.editor);
    }

    fn performCloseTab(self: *TerminalWorkbench, pane: *GroupPane, tab: *Tab) !void {
        self.editor_drop_target.invalidateDragTab(pane, tab);
        try self.part.closeEditor(pane, tab, self.groupTransferHost());
    }

    pub fn toggleExpandGroup(self: *TerminalWorkbench, pane: *GroupPane) void {
        self.part.toggleExpandGroup(pane);
    }

    pub fn ensureContextKeys(self: *TerminalWorkbench) !*context_key_mod.ContextKeyService {
        if (self.context_keys) |service| return service;
        const service = try self.allocator.create(context_key_mod.ContextKeyService);
        errdefer self.allocator.destroy(service);
        service.* = context_key_mod.ContextKeyService.init(self.allocator);
        errdefer service.deinit();
        _ = try service.createKey("isDevelopment", .{ .boolean = @import("builtin").mode == .debug and !@import("builtin").is_test });
        self.configuration_context = .init(self.allocator, service, self.configuration_api);
        errdefer self.configuration_context.deinit();
        try self.configuration_context.registerListeners();
        try self.workbench_context.init(service.interface(), self.layout.interface(), &self.working_copy_service);
        errdefer self.workbench_context.deinit();
        try self.terminal_context.init(service.interface(), self.part, &self.panel_part, self.layout.interface());
        errdefer self.terminal_context.deinit();
        if (self.terminal_service) |terminal| try self.terminal_context.attach(terminal);
        try self.accessible_view.bindContextKeys(service.interface());
        try self.action_widget_service.bindContextKeys(service.interface());
        if (self.bulk_edit_preview) |*pane| try pane.bindContextKeys(service.interface());
        try self.testing_contribution.bindContextKeys(service.interface());
        self.context_keys = service;
        self.workbench_context_bound = true;
        self.commands.context_keys = service.interface();
        self.updateContextKeys();
        return service;
    }

    fn updateContextKeys(self: *TerminalWorkbench) void {
        if (self.context_keys == null or !self.workbench_context_bound) return;
        const active = self.activeTab();
        const terminal_editor = if (active) |tab| tab.terminal_control != null else false;
        const markdown_preview = if (active) |tab| tab.markdown_preview != null else false;
        const target = Editor.fromInterface(self.code_editor_api.getFocusedCodeEditor() orelse self.code_editor_api.getActiveCodeEditor());
        const text_editor = target != null;
        const active_diff_widget = if (active) |tab| tab.activeDiffWidget() else null;
        const multi_diff = if (active) |tab| multi_diff_editor_mod.fromTab(tab) else null;
        const settings_pane = if (active) |tab| @import("../vs/workbench/contrib/preferences/browser/settingsEditor2.zig").fromTab(tab) else null;
        const geometry_value = self.geometry();
        const visible_diff = blk: {
            for (self.part.group_views.items) |pane| {
                if (pane.activeTab()) |tab| if (tab.isDiff()) break :blk true;
            }
            break :blk false;
        };
        self.workbench_context.updateWindowContext(.{
            .active_editor = target,
            .active_diff = if (active) |tab| tab.isDiff() else false,
            .active_multi_diff = multi_diff != null,
            .editor_part_modal = self.part.modal.view != null and self.focus == .editor,
            .in_settings_editor = if (settings_pane) |pane| !pane.show_defaults else false,
            .settings_search_has_value = if (settings_pane) |pane| pane.search_box.getValue().len != 0 else false,
            .in_settings_search = self.focus == .editor and if (settings_pane) |pane| pane.searchFocused() else false,
            .suggest_widget_visible = if (settings_pane) |pane| pane.suggestion_visible else false,
            .active_pane_id = if (multi_diff != null) @import("../vs/workbench/contrib/multiDiffEditor/common/multiDiffEditor.zig").MULTI_DIFF_EDITOR_ID else if (active) |tab| tab.pane_id orelse tab.input.editor_id orelse tab.input.type_id else "",
            .multi_diff_all_collapsed = if (multi_diff) |multi| multi.widget.impl.allCollapsed() else false,
            .multi_diff_render_side_by_side = if (multi_diff) |multi| multi.widget.impl.config.render_side_by_side orelse true else true,
            .multi_diff_file_list_available = if (multi_diff) |multi| multi.fileListAvailable() else false,
            .multi_diff_file_list_enabled = if (multi_diff) |multi| multi.fileListEnabled() else false,
            .multi_diff_file_list_visible = if (multi_diff) |multi| multi.fileListVisible() else false,
            .multi_diff_file_list_focused = self.focus == .editor and if (multi_diff) |multi| multi.fileListFocused() else false,
            .multi_diff_file_list_view_mode = if (multi_diff) |multi| @tagName(multi.fileListViewMode()) else "list",
            .multi_diff_file_list_position = if (multi_diff) |multi| @tagName(multi.fileListPosition()) else "right",
            .diff_original_uri = if (active_diff_widget) |widget| widget.gutter_toolbar.original_uri else "",
            .diff_modified_uri = if (active_diff_widget) |widget| widget.gutter_toolbar.modified_uri else "",
            .visible_diff = visible_diff,
            .comparing_moved_code = if (active_diff_widget) |widget| widget.view_model.movedTextToCompare() != null else false,
            .language_visible = text_editor,
            .language_id = if (target) |editor| editor.languageId() else "",
            .custom_editor_id = if (markdown_preview and active.?.file_input != null) "vscode.markdown.preview.editor" else "",
            .editor_focused = self.focus == .editor,
            .editor_tab_moves_focus = if (target) |editor| editor.getTabFocusMode() or self.tab_focus.getTabFocusMode() else self.tab_focus.getTabFocusMode(),
            .sidebar_focused = self.focus == .sidebar and geometry_value.sidebarShown(),
            .sidebar_visible = geometry_value.sidebarShown(),
            .active_activity = self.activity_bar_part.active_id orelse "",
            .search_results_focused = if (self.search_window.view) |view| view.results_focused else false,
            .list_search_active = self.list_search.active,
            .breadcrumbs_picker_focused = self.breadcrumbs.pickerVisible(),
            .statusbar_focused = self.focus == .statusbar,
            .terminal_focused = self.terminalFocused(),
            .panel_focused = (self.focus == .terminal or self.focus == .problems or self.focus == .bulk_edit or self.focus == .output or self.focus == .repl or self.focus == .panel) and geometry_value.panelShown(),
            .bulk_edit_preview_focused = self.focus == .bulk_edit,
            .repl_view_focused = self.focus == .repl,
            .active_panel = if (geometry_value.panelShown()) geometry_value.activePanelId() else "",
            .quick_access_open = self.quick_access.isOpen(),
            .files_picker_open = self.quick_access.isOpen() and !self.quick_access.isPickOpen(),
            .workspace_folder_count = self.workspace.getWorkspace().folders.items.len,
            .can_toggle_readonly = if (active) |tab| tab.file_input != null or (tab.diff != null and tab.diff.?.modified_input.fileInput() != null) else false,
            .resource_scheme = if (terminal_editor) "vscode-terminal" else if (target) |editor| editor.model.uri().scheme else "file",
            .editor_read_only = if (target) |editor| editor.isReadOnly() else false,
            .legacy_editor_read_only = if (target) |editor| editor.isReadOnly() else false,
        });
        self.word_wrap_context_tracker.update();
    }

    fn getFileIconTheme(self: *const TerminalWorkbench) file_icon.FileIconThemeData {
        return if (self.theme_service) |service| service.getFileIconTheme() else .{};
    }

    pub fn themeColor(self: *const TerminalWorkbench, id: []const u8, fallback: [3]u8) ui.Color {
        const palette = self.theme_palette orelse return .{ .r = fallback[0], .g = fallback[1], .b = fallback[2] };
        return palette.color(id, fallback);
    }

    fn userRemovalOverrides(self: *TerminalWorkbench) []const *const resolved_keybinding_item.ResolvedKeybindingItem {
        return self.user_keybindings.removals();
    }

    fn isKnownCommand(self: *const TerminalWorkbench, command: []const u8) bool {
        if (self.commands.get(command) != null) return true;
        for (global_keybinding_rules) |rule| {
            if (std.mem.eql(u8, rule.id, command)) return true;
        }
        for (tab_keybinding_rules) |rule| {
            if (std.mem.eql(u8, rule.id, command)) return true;
        }
        return false;
    }

    fn isKnownKeybindingCommand(context: *anyopaque, command: []const u8) bool {
        const self: *TerminalWorkbench = @ptrCast(@alignCast(context));
        return self.isKnownCommand(command);
    }

    fn onUserKeybindingsChanged(_: void, self: *TerminalWorkbench) !void {
        self.disposeKeybindingServices();
        self.applyKeybindingConsumers();
        self.requestFrame();
    }

    fn disposeKeybindingServices(self: *TerminalWorkbench) void {
        if (self.global_service) |service| {
            service.deinit();
            self.global_service = null;
        }
        if (self.tab_service) |service| {
            service.deinit();
            self.tab_service = null;
        }
        if (self.editor_service) |service| {
            service.deinit();
            self.editor_service = null;
        }
    }

    fn applyKeybindingConsumers(self: *TerminalWorkbench) void {
        const removals = self.userRemovalOverrides();
        for (self.part.group_views.items) |pane| {
            if (pane.watermark) |*watermark| watermark.invalidateShortcuts();
        }
        if (self.search_window.view) |view| view.reloadKeybindings(removals);
    }

    fn ensureThemeService(self: *TerminalWorkbench) !*theme_service_mod.ThemeService {
        if (self.theme_service) |service| return service;
        const service = try theme_service_mod.ThemeService.createDefault(self.allocator, self.worker_io, null);
        errdefer service.deinit();
        try @import("../vs/workbench/contrib/preferences/common/settingsEditorColorRegistry.zig").register(service.colors);
        service.attachWindow(.{ .io = self.async_io, .window = &self.window_events, .scheme = self.theme_scheme_host.interface() });
        try service.registerExtensionPoints(&self.extension_points);
        service.setFileIconThemeRegistry(self.declarative);
        _ = try service.onDidColorThemeChange.listen(self, onColorThemeChanged);
        _ = try service.onDidFileIconThemeChange.listenSignal(self, onFileIconThemeChanged);
        _ = try service.onDidProductIconThemeChange.listenSignal(self, onProductIconThemeChanged);
        self.theme_service = service;
        self.search_window.file_icons = &service.current_file_icon_theme;
        self.multi_diff_opening.services.file_icons = &service.current_file_icon_theme;
        if (self.language_catalog) |catalog| service.attachLanguageCatalog(catalog) catch {};
        self.syncIconPresentation();
        return service;
    }

    pub fn registerThemeSources(self: *TerminalWorkbench, themes: []const extensions_registry.Theme) !void {
        try (try self.ensureThemeService()).registerThemeSources(themes);
    }

    pub fn applyThemeSettings(self: *TerminalWorkbench) void {
        self.ensureConfiguration() catch {};
        const service = self.ensureThemeService() catch return;
        service.restoreColorTheme();
    }

    /// Ensures the configuration service (and its attached theme service)
    /// exists before a theme picker reads or writes theme settings.
    pub fn ensureThemesForPicker(self: *TerminalWorkbench) !*theme_service_mod.ThemeService {
        try self.ensureConfiguration();
        return self.ensureThemeService();
    }

    fn onFileIconThemeChanged(self: *TerminalWorkbench) !void {
        defer self.requestFrame();
        self.quick_access.onFileIconThemeChanged();
        if (self.scm.history) |view| view.onFileIconThemeChanged();
        try self.breadcrumbs.onFileIconThemeChanged();
    }

    fn onProductIconThemeChanged(self: *TerminalWorkbench) !void {
        self.syncIconPresentation();
        self.requestFrame();
    }

    /// Points the presentation at the active product icon theme and reads the
    /// terminal font mode. Invalidates cached status-bar surfaces and
    /// pre-formatted icon status entries so a mode or product-icon-theme change
    /// repaints immediately.
    fn syncIconPresentation(self: *TerminalWorkbench) void {
        self.icon_presentation.product_theme = if (self.theme_service) |service| service.getProductIconTheme() else null;
        self.icon_presentation.font_mode = self.iconFontMode();
        self.statusbar.main_part.invalidate();
        if (self.theme_palette) |palette| {
            const icon_presenter = palette.icons;
            if (self.core.notification_controller) |controller| controller.setIconPresenter(icon_presenter);
            if (self.markers_status) |status| status.setIconPresenter(icon_presenter);
            if (self.language_status_contribution) |contribution| contribution.setIconPresenter(icon_presenter);
        }
    }

    fn iconFontMode(self: *TerminalWorkbench) icon_presentation_mod.FontMode {
        const config = self.configuration orelse return .nerd;
        const value = config.getValue(theme_service_mod.ThemeSettings.ICON_MODE, .{}) orelse return .nerd;
        return switch (value.*) {
            .string => |text| if (std.mem.eql(u8, text, "plain")) .plain else .nerd,
            else => .nerd,
        };
    }

    fn onColorThemeChanged(_: void, self: *TerminalWorkbench) !void {
        const service = self.theme_service orelse return;
        self.refreshSyntaxTheme(true);
        if (self.document_semantic_tokens) |feature| feature.setTheme(service.getActiveTheme().interface());
        self.syncIconPresentation();
        const palette = try self.allocator.create(theme_colors_mod.ThemeColors);
        palette.* = theme_colors_mod.ThemeColors.init(service.getActiveTheme());
        palette.icons = self.icon_presentation.interface();
        const previous = self.theme_palette;
        self.theme_palette = palette;
        self.applyThemeToParts(palette);
        if (previous) |old| self.allocator.destroy(old);
        self.refreshOpenViews();
        self.requestFrame();
    }

    fn applyThemeToParts(self: *TerminalWorkbench, palette: ?*const theme_colors_mod.ThemeColors) void {
        self.copy_support.feedback = theme_colors_mod.ThemeColors.flashFeedback(palette, &self.window_events);
        editor_contrib_css.hover.registerTheme(self.ui_window.document(), theme_colors_mod.ThemeColors.hoverTheme(palette)) catch {};
        editor_contrib_css.parameter_hints.registerTheme(self.ui_window.document(), editor_contrib_css.parameter_hints.resolveTheme(if (palette) |colors| colors.interface() else null)) catch {};
        editor_contrib_css.rename.registerTheme(self.ui_window.document(), editor_contrib_css.rename.resolveTheme(if (palette) |colors| colors.interface() else null)) catch {};
        editor_contrib_css.light_bulb.registerTheme(self.ui_window.document(), editor_contrib_css.light_bulb.resolveTheme(if (palette) |colors| colors.interface() else null)) catch {};
        editor_contrib_css.message.registerTheme(self.ui_window.document(), editor_contrib_css.message.resolveTheme(if (palette) |colors| colors.interface() else null)) catch {};
        self.applyContextMenuTheme(palette);
        if (self.sidebar) |sidebar| sidebar.setThemeColors(palette);
        self.search_window.setThemeColors(palette);
        if (self.scm.changes) |view| view.setThemeColors(palette);
        if (self.scm.history) |view| view.setThemeColors(palette);
        if (self.outline_view) |view| view.setThemeColors(palette);
        self.breadcrumbs.setThemeColors(palette);
        self.dialog_handler.setThemeColors(palette);
        self.accessible_view.setThemeColors(palette);
        self.statusbar.main_part.setThemeColors(palette);
        if (self.core.notification_controller) |controller| controller.setIconPresenter(if (palette) |colors| colors.icons else null);
        const icon_presenter = if (palette) |colors| colors.icons else null;
        if (self.problems_view) |*view| view.setIconPresenter(icon_presenter);
        if (self.markers_status) |status| status.setIconPresenter(icon_presenter);
        if (self.language_status_contribution) |contribution| contribution.setIconPresenter(icon_presenter);
        self.testing_contribution.view.setIconPresenter(icon_presenter);
        self.quick_access.setThemeColors(palette);
        for (self.part.group_views.items) |pane| {
            for (pane.tabs.items) |tab| {
                tab.setThemeColors(palette);
                if (terminal_markdown_preview.fromTab(tab)) |preview| preview.setThemeColors(palette);
                if (tab.image_preview) |image_pane| image_pane.theme(image_pane.context, palette);
            }
        }
    }

    fn refreshSyntaxTheme(self: *TerminalWorkbench, loaded: bool) void {
        const service = self.theme_service orelse return;
        if (self.syntax_theme_ready) {
            syntax_theme_mod.deinit(&self.syntax_theme);
            self.syntax_theme_ready = false;
        }
        if (loaded and service.getActiveTheme().is_loaded) {
            if (self.syntax_theme.initFromColorThemeData(self.allocator, self.worker_io, service.getActiveTheme())) |_| {
                self.syntax_theme_ready = true;
            } else |_| {}
        }
        if (!self.syntax_theme_ready) {
            self.syntax_theme.init(self.allocator, self.worker_io) catch return;
            self.syntax_theme_ready = true;
        }
    }

    fn refreshOpenViews(self: *TerminalWorkbench) void {
        for (self.part.group_views.items) |pane| {
            for (pane.tabs.items) |tab| {
                if (!tab.isDiff()) tab.view.invalidate();
            }
        }
    }

    pub fn ensureGlobalService(self: *TerminalWorkbench) !*keybinding_service.KeybindingService {
        if (self.global_service) |service| return service;
        const context = try self.ensureContextKeys();
        const overrides = try self.user_keybindings.filteredOverrides(self, isKnownKeybindingCommand);
        defer self.allocator.free(overrides);
        const service = try keybinding_service.KeybindingService.initWithOptions(self.allocator, .{
            .rules = &global_keybinding_rules,
            .contributions = &self.commands.bindings,
            .executor = .{ .context = self, .execute = executeGlobalCommand },
            .context = context,
            .overrides = overrides,
        });
        self.global_service = service;
        return service;
    }

    pub fn ensureTabService(self: *TerminalWorkbench) !*keybinding_service.KeybindingService {
        if (self.tab_service) |service| return service;
        self.user_keybindings.ensureLoaded() catch {};
        const service = try keybinding_service.KeybindingService.initWithOptions(self.allocator, .{
            .rules = &tab_keybinding_rules,
            .executor = .{ .context = self, .execute = executeTabCommand },
            .overrides = self.userRemovalOverrides(),
        });
        self.tab_service = service;
        return service;
    }

    /// Editor action rules stay in their own workbench-created service so the
    /// tab-level fallbacks in `handleTabKey` (diff navigation, tab switching)
    /// keep precedence over editor chords, matching the former per-editor
    /// dispatch order.
    pub fn ensureEditorService(self: *TerminalWorkbench) !*keybinding_service.KeybindingService {
        if (self.editor_service) |service| return service;
        self.user_keybindings.ensureLoaded() catch {};
        // The editor-owned registry resolves with the shared window context so
        // `when` clauses see the focus keys. The executor runs core editor
        // commands on the focused editor and falls back to workbench commands.
        const context = try self.ensureContextKeys();
        const service = try keybinding_service.KeybindingService.initWithOptions(self.allocator, .{
            .rules = &.{},
            .contributions = &self.editor_bindings,
            .context = context,
            .executor = .{ .context = self, .execute = executeEditorCommand },
            .overrides = self.userRemovalOverrides(),
        });
        self.editor_service = service;
        return service;
    }

    fn runTabCommand(self: *TerminalWorkbench, command: []const u8) !?TabKeyResult {
        if (std.mem.eql(u8, command, "workbench.action.closeActiveEditor")) {
            return if (try self.closeActive()) .quit else .handled;
        }
        if (std.mem.eql(u8, command, "workbench.action.nextEditor")) {
            try self.group_actions.navigateEditor(false);
            return .handled;
        }
        if (std.mem.eql(u8, command, "workbench.action.previousEditor")) {
            try self.group_actions.navigateEditor(true);
            return .handled;
        }
        if (std.mem.eql(u8, command, "workbench.action.focusLeftGroup")) {
            try self.focusGroupDirection(.LEFT);
            return .handled;
        }
        if (std.mem.eql(u8, command, "workbench.action.focusRightGroup")) {
            try self.focusGroupDirection(.RIGHT);
            return .handled;
        }
        if (std.mem.startsWith(u8, command, "workbench.action.openEditorAtIndex")) {
            const digit = command[command.len - 1];
            if (digit >= '1' and digit <= '9') {
                try self.activateIndex(digit - '1');
                return .handled;
            }
        }
        return null;
    }

    /// Port of the window close request: start the lifecycle shutdown. The
    /// host leaves only after `onDidShutdown`; a before-shutdown veto (for
    /// example the working-copy save confirmation) leaves the window open.
    fn requestReload(context: *anyopaque) !void {
        const self: *TerminalWorkbench = @ptrCast(@alignCast(context));
        if (self.isDialogOpen()) return;
        self.lifecycle.shutdown(.reload);
    }

    fn requestQuit(context: *anyopaque) !void {
        const self: *TerminalWorkbench = @ptrCast(@alignCast(context));
        if (self.isDialogOpen()) return;
        self.lifecycle.shutdown(.quit);
    }

    pub fn cancelSashDrag(self: *TerminalWorkbench) bool {
        const grid = &self.layout.workbench_grid;
        var sidebar_drag = false;
        if (self.activeSidebarViewContainer()) |container| {
            sidebar_drag = container.header_press != null or container.sash_dragging != null or container.sash_hovered != null;
            container.cancelHeaderDrag();
            container.sash_dragging = null;
            container.sash_hovered = null;
        }
        if (!sidebar_drag and self.part.active_sash == null and grid.activeSash() == null and self.hovered_sash == null) return false;
        self.part.active_sash = null;
        grid.onSashEnd();
        self.hovered_sash = null;
        self.pointer = .default;
        return true;
    }

    /// Destroys a tab view that lost to an already-open editor, detaching the
    /// workbench registrations that keep raw pointers into it.
    fn discardTab(self: *TerminalWorkbench, tab: *Tab) void {
        self.editor_tab_menus.invalidateTab(tab);
        if (self.hovered_tab == tab) self.hovered_tab = null;
        self.history.detachHistoryTab(tab);
        self.unregisterWorkingCopy(tab);
        self.detachTabViewHandlers(tab);
        self.requestFrame();
        tab.deinit();
    }

    fn moveTabToPane(self: *TerminalWorkbench, source: *GroupPane, dest: *GroupPane, tab: *Tab, index: ?isize) !void {
        _ = try self.moveTabToPaneWithOptions(source, dest, tab, .{ .pinned = true, .active = true, .index = index });
    }

    fn moveTabToPaneWithOptions(self: *TerminalWorkbench, source: *GroupPane, dest: *GroupPane, tab: *Tab, options: group_mod.EditorOpenOptions) !*Tab {
        return source.moveEditor(dest, tab, options, .{ .context = self, .will_move = willMoveEditor, .discard = discardTransferPane, .focus_editor = focusEditorAfterTransfer });
    }

    fn willMoveEditor(context: *anyopaque, source: *GroupPane, tab: *Tab) void {
        const self: *TerminalWorkbench = @ptrCast(@alignCast(context));
        self.editor_drop_target.invalidateDragTab(source, tab);
    }

    fn discardTransferPane(context: *anyopaque, tab: *Tab) void {
        const self: *TerminalWorkbench = @ptrCast(@alignCast(context));
        self.discardTab(tab);
    }

    fn focusEditorAfterTransfer(context: *anyopaque) void {
        const self: *TerminalWorkbench = @ptrCast(@alignCast(context));
        self.setFocus(.editor);
    }

    pub fn leaveEditorHover(self: *TerminalWorkbench) void {
        if (self.activeTab()) |tab| {
            tab.hideEditorHovers();
        }
    }

    /// Clears the side bar view hover state: the Explorer row hover, the SCM
    /// pane header title action highlight and the Graph row hover. Called when
    /// pointer motion leaves the view content for the chrome or another part.
    pub fn clearSidebarViewHover(self: *TerminalWorkbench) void {
        if (self.sidebar) |sidebar| sidebar.clearHover();
        if (self.search_window.view) |view| view.clearHover();
        if (self.scm.container) |container| container.clearHover();
        if (self.scm.changes) |view| view.clearHover();
        if (self.explorer_container) |container| container.clearHover();
        if (self.scm.history) |view| view.clearHover();
        if (self.outline_view) |view| view.clearHover();
    }

    pub fn activeSidebarViewContainer(self: *const TerminalWorkbench) ?*view_pane_container_mod.ViewPaneContainer {
        const id = self.activity_bar_part.active_id orelse return null;
        return self.sidebar_part.getViewPaneContainer(id);
    }

    fn onViewContainerChanged(change: @import("../vs/workbench/services/views/browser/viewDescriptorService.zig").ViewContainerChange, self: *TerminalWorkbench) !void {
        const destination = self.sidebar_part.getViewPaneContainer(change.to.container.id) orelse return;
        _ = try self.showActivityById(change.to.container.id);
        destination.setActive(change.views[0]);
        try self.saveSidebarViewStates();
    }

    pub fn clearTabHover(self: *TerminalWorkbench) void {
        self.hovered_tab = null;
        self.hovered_pane = null;
        self.hovered_title_action_pane = null;
        self.hovered_title_toolbar_id = null;
        if (self.breadcrumbs.activeControl()) |control| control.clearHover();
    }

    fn renderWatermarkShortcuts(context: *anyopaque, watermark: *editor_group_watermark.EditorGroupWatermark) !void {
        const self: *TerminalWorkbench = @ptrCast(@alignCast(context));
        const service = try self.ensureGlobalService();
        var labels: [editor_group_watermark.entries.len]?[]const u8 = @splat(null);
        for (editor_group_watermark.entries, &labels) |entry, *label| {
            if (self.commands.get(entry.id) == null) continue;
            if (try service.service.lookupKeybinding(self.allocator, entry.id, false)) |binding| {
                label.* = binding.getLabel();
            }
        }
        try watermark.renderShortcuts(labels, self, executeWatermarkShortcut);
    }

    fn executeWatermarkShortcut(context: *anyopaque, id: []const u8) void {
        const self: *TerminalWorkbench = @ptrCast(@alignCast(context));
        self.commands.execute(id) catch |err| std.log.warn("Editor shortcut {s} failed: {s}", .{ id, @errorName(err) });
    }

    pub fn watermarkShortcuts(self: *TerminalWorkbench) editor_group_view.WatermarkShortcuts {
        return .{ .context = self, .render = renderWatermarkShortcuts };
    }

    pub const HintClick = struct {
        context: *anyopaque,
        dispatch: *const fn (context: *anyopaque, x: usize, y: usize) anyerror!void,
    };

    pub fn applyHintAction(self: *TerminalWorkbench, action: hint_overlay.Action, click: ?HintClick) !void {
        switch (action) {
            .none => {},
            .area => |area| self.focusHintArea(area),
            .word => |word| try self.selectHintWord(word),
            .click => |rect| {
                if (click) |callback| {
                    const x: usize = @intFromFloat(@max(rect.floatX() + rect.floatW() / 2, 0));
                    const y: usize = @intFromFloat(@max(rect.floatY() + rect.floatH() / 2, 0));
                    try callback.dispatch(callback.context, x, y);
                }
            },
            .dom => |target| {
                const x: usize = @intFromFloat(@max(target.rect.floatX() + target.rect.floatW() / 2, 0));
                const y: usize = @intFromFloat(@max(target.rect.floatY() + target.rect.floatH() / 2, 0));
                const doc = self.ui_window.document();
                if (doc.elementFromPoint(x, y)) |node| {
                    if (node.isFocusable() and node.focus()) return;
                }
                if (click) |callback| try callback.dispatch(callback.context, x, y);
            },
        }
    }

    pub fn handleFocusHintsShortcut(self: *TerminalWorkbench, event: *const ui.KeyEvent) !bool {
        if (event.key != .f4 or event.mods.ctrl or event.mods.alt or event.mods.shift) return false;
        try self.startFocusHints();
        return true;
    }

    pub fn startWordHints(self: *TerminalWorkbench) !void {
        if (self.isDialogOpen() or self.quick_access.isOpen() or self.accessible_view.visible()) return;
        const pane = self.activePane() orelse return;
        const tab = pane.activeTab() orelse return;
        if (self.focus_hints == null) self.focus_hints = hint_overlay.Overlay.init(self.allocator);
        var overlay = &self.focus_hints.?;
        const palette = self.theme_palette;
        const foreground = if (palette) |colors| colors.colorOr("badge.foreground", .{ .r = 0, .g = 0, .b = 0 }) else ui.Color{ .r = 0, .g = 0, .b = 0 };
        const background = if (palette) |colors| colors.colorOr("badge.background", .{ .r = 245, .g = 197, .b = 66 }) else ui.Color{ .r = 245, .g = 197, .b = 66 };
        try overlay.start(self.ui_window.document(), self.cols, self.rows, foreground, background);
        overlay.setCloseListener(self, restoreHintFocus);
        overlay.min_label_len = 2;
        const view: *@import("editorView.zig").View = @ptrCast(@alignCast(tab.view.context));
        const words = try view.visibleWordRects(overlay.allocator());
        if (words.len == 0) {
            overlay.close();
            return;
        }
        const nodes = try overlay.allocator().alloc(*hint_overlay.HintNode, words.len);
        for (words, 0..) |word, index| {
            const node = try overlay.allocator().create(hint_overlay.HintNode);
            node.* = .{
                .rect = ui.Rect.fromFloats(
                    @as(f64, @floatFromInt(pane.rect.x.snap())) + @as(f64, @floatFromInt(word.cell.col)),
                    @as(f64, @floatFromInt(pane.rect.y.snap())) + @as(f64, @floatFromInt(pane.chromeHeight() + word.cell.row)),
                    1,
                    1,
                ),
                .action = .{ .word = word.range },
            };
            nodes[index] = node;
        }
        try overlay.show(nodes);
        self.requestFrame();
    }

    pub fn selectHintWord(self: *TerminalWorkbench, word: @import("../vs/editor/common/core/range.zig").Range) !void {
        const pane = self.activePane() orelse return;
        const tab = pane.activeTab() orelse return;
        self.focusEditor();
        const model = tab.editor.model;
        const start = word.getStartPosition();
        const end = word.getEndPosition();
        const end_offset = model.getOffsetAt(end);
        const TextReader = @import("../vs/editor/contrib/modal/common/textReader.zig").TextReader;
        const helix_selection = @import("../vs/editor/contrib/helix/browser/helixSelection.zig");
        var reader = try TextReader.init(model);
        defer reader.deinit();
        const display_end_offset = try helix_selection.readerPrevBoundary(&reader, end_offset);
        const display_end = model.getPositionAt(display_end_offset);
        const selection = @import("../vs/editor/common/core/selection.zig").Selection.init(
            start.lineNumber,
            start.column,
            @max(display_end.lineNumber, start.lineNumber),
            if (display_end.lineNumber == start.lineNumber) @max(display_end.column, start.column) else display_end.column,
        );
        try tab.editor.setSelections(&.{selection});
        self.ensureHintCursorVisible(tab.editor, selection);
    }

    fn ensureHintCursorVisible(self: *TerminalWorkbench, editor: *Editor, selection: @import("../vs/editor/common/core/selection.zig").Selection) void {
        _ = self;
        const height = editor.textHeight();
        if (height == 0) return;
        const scrolloff = @min(5, (height -| 1) / 2);
        const view_count = editor.viewLineCount();
        const cursor_model = selection.getPosition();
        const cursor = editor.viewPositionOfModelPosition(cursor_model).lineNumber;
        const top = editor.topViewLine();
        var next = top;
        if (cursor < top +| scrolloff) {
            next = cursor -| scrolloff;
        } else if (cursor +| scrolloff >= top +| height) {
            next = cursor -| (height -| scrolloff -| 1);
        }
        next = std.math.clamp(next, 1, view_count);
        if (next != top) _ = editor.setTopViewLine(next);
    }

    pub fn startFocusHints(self: *TerminalWorkbench) !void {
        if (self.isDialogOpen() or self.quick_access.isOpen() or self.accessible_view.visible()) return;
        if (self.focus_hints == null) self.focus_hints = hint_overlay.Overlay.init(self.allocator);
        var overlay = &self.focus_hints.?;
        const palette = self.theme_palette;
        const foreground = if (palette) |colors| colors.colorOr("badge.foreground", .{ .r = 0, .g = 0, .b = 0 }) else ui.Color{ .r = 0, .g = 0, .b = 0 };
        const background = if (palette) |colors| colors.colorOr("badge.background", .{ .r = 245, .g = 197, .b = 66 }) else ui.Color{ .r = 245, .g = 197, .b = 66 };
        try overlay.start(self.ui_window.document(), self.cols, self.rows, foreground, background);
        overlay.setCloseListener(self, restoreHintFocus);
        overlay.min_label_len = 2;
        const viewport = ui.Rect.fromFloats(0, 0, @floatFromInt(self.cols), @floatFromInt(self.rows));
        const flat = try hint_overlay.buildFlatTargets(overlay.allocator(), self.ui_window.document(), viewport);
        var targets: std.ArrayList(*hint_overlay.HintNode) = .empty;
        defer targets.deinit(overlay.allocator());
        try targets.appendSlice(overlay.allocator(), flat);
        try self.appendChromeHintTargets(&targets, overlay.allocator());
        if (targets.items.len == 0) {
            overlay.close();
            return;
        }
        try overlay.show(try targets.toOwnedSlice(overlay.allocator()));
        self.requestFrame();
    }

    fn appendChromeHintTargets(self: *TerminalWorkbench, targets: *std.ArrayList(*hint_overlay.HintNode), allocator: std.mem.Allocator) !void {
        for (self.panel_part.title_nodes.items) |tab| try appendClickHint(targets, allocator, tab.node.boundingRect());
        for (self.panel_part.title_action_nodes.items) |action| try appendClickHint(targets, allocator, action.node.boundingRect());
        for (self.sidebar_part.title_nodes.items) |tab| try appendClickHint(targets, allocator, tab.node.boundingRect());
        for (self.sidebar_part.bar_nodes.items) |button| try appendClickHint(targets, allocator, button.node.boundingRect());
        const bar = self.statusbar.main_part;
        const bar_rect = bar.rect;
        for (bar.nodes.items) |entry| {
            if (entry.hit_width == 0) continue;
            try appendClickHint(targets, allocator, ui.Rect.fromFloats(
                @floatFromInt(bar_rect.x.snap() + entry.hit_x),
                @floatFromInt(bar_rect.y.snap()),
                @floatFromInt(entry.hit_width),
                1,
            ));
        }
    }

    fn appendClickHint(targets: *std.ArrayList(*hint_overlay.HintNode), allocator: std.mem.Allocator, rect: ui.Rect) !void {
        if (rect.floatW() <= 0 or rect.floatH() <= 0) return;
        const x = rect.x.snap();
        const y = rect.y.snap();
        for (targets.items) |existing| {
            if (existing.rect.x.snap() == x and existing.rect.y.snap() == y) return;
        }
        const node = try allocator.create(hint_overlay.HintNode);
        node.* = .{ .rect = rect, .action = .{ .click = rect } };
        try targets.append(allocator, node);
    }

    fn restoreHintFocus(context: *anyopaque) void {
        const self: *TerminalWorkbench = @ptrCast(@alignCast(context));
        switch (self.focus) {
            .editor, .breadcrumbs => self.focusEditor(),
            .sidebar => self.layout_api.focusPart(.sidebar),
            .statusbar => self.layout_api.focusPart(.statusbar),
            else => self.layout_api.focusPart(.panel),
        }
        self.requestFrame();
    }

    pub fn handleHintScroll(self: *TerminalWorkbench) bool {
        if (!self.hintOverlayActive()) return false;
        self.cancelFocusHints();
        return true;
    }

    pub fn hintOverlayActive(self: *const TerminalWorkbench) bool {
        const overlay = &(self.focus_hints orelse return false);
        return overlay.active;
    }

    pub fn cancelFocusHints(self: *TerminalWorkbench) void {
        if (self.focus_hints) |*overlay| {
            if (overlay.active) {
                overlay.close();
                self.requestFrame();
            }
        }
    }

    /// Dispatches keys to a focused DOM node outside the main workbench
    /// container. The hint overlay is such a node; this keeps keyboard
    /// ownership in the DOM instead of adding feature-specific key routing.
    pub fn dispatchFocusedDomKey(self: *TerminalWorkbench, event: *ui.KeyEvent) bool {
        const doc = self.ui_window.document();
        const focused = doc.focusedElement() orelse return false;
        var current: ?*ui.Node = focused;
        while (current) |node| : (current = node.parent) {
            if (node == self.layout.main_container) return false;
        }
        doc.dispatchEvent(event);
        return event.default_prevented or event.propagation_stopped;
    }

    pub fn takeHintAction(self: *TerminalWorkbench) ?hint_overlay.Action {
        const overlay = &(self.focus_hints orelse return null);
        return overlay.takeAction();
    }

    pub fn focusHintArea(self: *TerminalWorkbench, area: hint_overlay.Area) void {
        switch (area) {
            .activitybar => self.layout_api.focusPart(.activitybar),
            .sidebar => self.layout_api.focusPart(.sidebar),
            .editor => self.focusEditor(),
            .panel => self.layout_api.focusPart(.panel),
            .statusbar => self.layout_api.focusPart(.statusbar),
        }
        self.requestFrame();
    }

    pub fn setFocus(self: *TerminalWorkbench, focus: Focus) void {
        if (focus != .sidebar and self.list_search.active) stopListSearch(self, false);
        if (self.focus != focus) {
            // Moving to a native part takes focus out of the previous DOM subtree.
            const previous = self.layout.getContainer(switch (self.focus) {
                .editor, .breadcrumbs => .editor,
                .sidebar => .sidebar,
                .statusbar => .statusbar,
                else => .panel,
            });
            const doc = self.ui_window.document();
            var ancestor = doc.focusedElement();
            while (ancestor) |node| : (ancestor = node.parent) {
                if (node == previous) {
                    doc.blur();
                    break;
                }
            }
        }
        self.focus = focus;
        self.sidebar_part.setFocused(focus == .sidebar);
        self.updatePartFocus() catch {};
    }

    fn onDialogStateChanged(self: *TerminalWorkbench) !void {
        self.pointer = .default;
        self.updatePartFocus() catch {};
        self.requestFrame();
    }

    fn onTerminalListFocus(context: *anyopaque) void {
        const self: *TerminalWorkbench = @ptrCast(@alignCast(context));
        self.updatePartFocus() catch {};
    }

    fn updateActivityBar(self: *TerminalWorkbench) !void {
        self.activity_bar_part.markDirty();
        self.requestFrame();
    }

    fn updatePartFocus(self: *TerminalWorkbench) !void {
        self.activity_bar_part.markDirty();
        const blocked = self.isDialogOpen() or self.quick_access.isOpen() or self.accessible_view.visible();
        self.part.setEditorFocus(!blocked and self.focus == .editor);
        self.panel_part.setFocused(!blocked and self.focus == .panel);
        if (self.bulk_edit_preview) |*pane| pane.setFocus(!blocked and self.focus == .bulk_edit);
        if (self.terminal_service) |service| {
            if (service.setFocusedInstance(if (blocked) null else self.focusedTerminal())) self.terminal_input.button_down = null;
        }
        self.updateContextKeys();
    }

    /// First workspace folder resource, or null for an empty workspace.
    fn workspaceRoot(self: *const TerminalWorkbench) ?[]const u8 {
        const folders = self.workspace.getWorkspace().folders.items;
        if (folders.len == 0) return null;
        return folders[0].resource;
    }

    /// Port of the `workbench.activityBar.location` / `.autoHide` /
    /// `.compact` configuration listener: the side bar part decides where its
    /// composite bar lives and whether the activity bar is shown at all.
    fn applyLayoutSettings(self: *TerminalWorkbench, change: ?configuration_mod.Change) void {
        const values = layout_service_mod.LayoutSettingsValues.load(self.configuration, self.workspaceRoot());
        self.layout.panel_opens_maximized = values.panel_opens_maximized;
        self.panel_part.setShowLabels(values.panel_show_labels) catch {};
        if (change == null) self.layout.initializePanelPosition(values.panel_position) catch {};
        if (change == null or @import("../vs/platform/configuration/common/configuration.zig").affectsConfiguration(change.?, layout_service_mod.LayoutSettings.status_bar_visible))
            self.layout.setStatusBarConfiguration(values.status_bar_visible) catch {};
        if (change == null or @import("../vs/platform/configuration/common/configuration.zig").affectsConfiguration(change.?, layout_service_mod.LayoutSettings.sidebar_position))
            self.layout.setSideBarPosition(values.sidebar_position) catch {};
        self.activity_bar_part.setCompact(values.activity_bar_compact) catch {};
        self.sidebar_part.setLayoutSettings(values) catch {};
        self.layout.setPartHidden(!TitlebarPart.activityActionsEnabled(values.activity_bar_location), .titlebar) catch {};
        self.syncActivityBarVisibility() catch {};
        self.layoutAll();
    }

    /// Port of `SidebarPart.onDidChangeActivityBarLocation`: the rail is shown
    /// while the side bar does not host the composite bar. Zen mode hides the
    /// rail independently of the configured location.
    fn syncActivityBarVisibility(self: *TerminalWorkbench) !void {
        const hidden_by_zen = self.layout.isZenModeActive() and self.zenModeConfiguration().hide_activity_bar;
        const show = !hidden_by_zen and self.sidebar_part.shouldShowActivityBar();
        try self.layout.setPartHidden(!show, .activitybar);
    }

    /// Port of `getZenModeConfiguration` in `layout.ts`.
    fn zenModeConfiguration(self: *TerminalWorkbench) zen_mode_contribution.ZenModeConfiguration {
        return zen_mode_contribution.load(self.configuration, self.workspaceRoot());
    }

    pub fn toggleZenMode(self: *TerminalWorkbench, skip_layout: bool, restoring: bool) !void {
        try self.layout.toggleZenMode(skip_layout, restoring);
    }

    fn readZenModeConfiguration(context: *anyopaque) zen_mode_contribution.ZenModeConfiguration {
        const self: *TerminalWorkbench = @ptrCast(@alignCast(context));
        return self.zenModeConfiguration();
    }

    fn centeredEditorOptions(context: *anyopaque) Layout.CenteredEditorOptions {
        const self: *TerminalWorkbench = @ptrCast(@alignCast(context));
        return .fromEditorPart(self.part, self.configuration);
    }

    fn configuredPartVisible(context: *anyopaque, part: layout_service_mod.Parts) bool {
        const self: *TerminalWorkbench = @ptrCast(@alignCast(context));
        return switch (part) {
            .activitybar => self.sidebar_part.shouldShowActivityBar(),
            else => self.layout.isVisible(part),
        };
    }

    fn applyZenLineNumbers(context: *anyopaque, hidden: bool) void {
        const self: *TerminalWorkbench = @ptrCast(@alignCast(context));
        self.editor_configuration.setZenLineNumbers(hidden);
    }

    fn focusedLayoutPart(context: *anyopaque) layout_service_mod.Parts {
        const self: *TerminalWorkbench = @ptrCast(@alignCast(context));
        return switch (self.focus) {
            .sidebar => .sidebar,
            .terminal, .problems, .bulk_edit, .output, .repl, .panel => .panel,
            .statusbar => .statusbar,
            .breadcrumbs, .editor => .editor,
        };
    }

    fn focusLayoutPart(context: *anyopaque, part: layout_service_mod.Parts) void {
        const self: *TerminalWorkbench = @ptrCast(@alignCast(context));
        switch (part) {
            .sidebar => if (self.geometry().sidebarShown()) self.focusSidebar() else self.focusEditor(),
            .panel => {
                if (self.problemsVisible()) {
                    self.setFocus(.problems);
                    self.updateProblemsHighlight();
                } else if (std.mem.eql(u8, self.geometry().activePanelId(), OUTPUT_VIEW_ID) and self.geometry().panelShown()) {
                    self.setFocus(.output);
                } else if (std.mem.eql(u8, self.geometry().activePanelId(), DEBUG_PANEL_ID) and self.geometry().panelShown()) {
                    self.setFocus(.repl);
                } else if (std.mem.eql(u8, self.geometry().activePanelId(), BulkEditPane.ID) and self.geometry().panelShown()) {
                    self.setFocus(.bulk_edit);
                } else if (self.terminalPanelActive()) {
                    // An empty terminal panel is still a valid focus target;
                    // falling back to the editor would undo maximization.
                    self.setFocus(.terminal);
                } else if (self.panel_part.activeViewPaneContainer() != null and self.geometry().panelShown()) {
                    self.setFocus(.panel);
                } else return self.focusEditor();
                self.statusbar.main_part.clearFocus();
                if (self.search_window.view) |view| view.blur();
            },
            .statusbar => if (self.geometry().statusBarVisible()) self.focusStatusBar() else self.focusEditor(),
            else => self.focusEditor(),
        }
    }

    pub fn ensureBreadcrumbsControl(self: *TerminalWorkbench, pane: *GroupPane) !*BreadcrumbsControl {
        return self.breadcrumbs.getControl(pane) orelse error.NoActiveTab;
    }

    fn untitledExtensionForResource(context: ?*anyopaque, resource: []const u8) ?[]const u8 {
        const self: *TerminalWorkbench = @ptrCast(@alignCast(context orelse return null));
        for (self.part.group_views.items) |pane| {
            for (pane.tabs.items) |tab| {
                const file_input = tab.file_input orelse continue;
                if (std.mem.eql(u8, file_input.document.path, resource)) {
                    if (Tab.isMarkdownLanguage(tab.editor.languageId())) return ".md";
                }
            }
        }
        return null;
    }

    fn reopenEditorWithArgs(context: *anyopaque, group_id: @import("../vs/workbench/common/editor.zig").GroupIdentifier, editor_index: ?usize, editor_id: []const u8) !void {
        const host: *TerminalWorkbench = @ptrCast(@alignCast(context));
        const editor_commands = @import("../vs/workbench/browser/parts/editor/editorCommands.zig");
        const commands = @import("../vs/platform/commands/common/commands.zig");
        const args = editor_commands.ReopenActiveEditorWithArgs{
            .editor_id = editor_id,
            .group_id = group_id,
            .editor_index = editor_index,
        };
        _ = try host.commands.platform.executeWithArgument(
            editor_commands.REOPEN_ACTIVE_EDITOR_WITH_COMMAND_ID,
            commands.CommandArgument.from(editor_commands.ReopenActiveEditorWithArgs, &args),
        );
    }

    fn openEditorTypeToSide(context: *anyopaque, group_id: @import("../vs/workbench/common/editor.zig").GroupIdentifier, resource: []const u8, editor_id: []const u8) !void {
        const host: *TerminalWorkbench = @ptrCast(@alignCast(context));
        if (host.service.getGroup(group_id)) |group| host.service.activateGroup(group);
        try host.editor_opening.requestOpenEditor(resource, .{
            .pinned = true,
            .preserve_focus = false,
            .override_editor_id = editor_id,
        }, .side);
        host.updateContextKeys();
        host.requestFrame();
    }

    fn executeReopenActiveEditorWith(context: *anyopaque, argument: @import("../vs/platform/commands/common/commands.zig").CommandArgument) !void {
        const self: *TerminalWorkbench = @ptrCast(@alignCast(context));
        const editor_commands = @import("../vs/workbench/browser/parts/editor/editorCommands.zig");
        const args = argument.as(editor_commands.ReopenActiveEditorWithArgs) orelse return error.InvalidArguments;
        const target_pane = (if (args.group_id) |gid|
            if (self.service.getGroup(gid)) |group| self.part.viewForGroup(group) else null
        else
            self.activePane()) orelse return;
        const target_tab = (if (args.editor_index) |index|
            if (target_pane.group.model.getEditorByIndex(index)) |input| target_pane.tabForInput(input) else target_pane.activeTab()
        else
            target_pane.activeTab()) orelse return;
        try self.applyEditorOverride(target_pane, target_tab, args.editor_id);
    }

    fn applyEditorOverride(self: *TerminalWorkbench, pane: *GroupPane, tab: *Tab, editor_id: []const u8) !void {
        if (std.mem.eql(u8, editor_id, MarkdownPreviewManager.custom_editor_view_type)) {
            try self.markdown_previews.setPreviewMode(pane, tab, true);
        } else if (std.mem.eql(u8, editor_id, @import("../vs/workbench/common/editor.zig").DEFAULT_EDITOR_ASSOCIATION.id)) {
            try self.markdown_previews.setPreviewMode(pane, tab, false);
        }
        self.updateContextKeys();
        self.requestFrame();
    }

    fn ensureOutlineView(self: *TerminalWorkbench) !*OutlinePane {
        if (self.outline_view) |view| return view;
        const view = try OutlinePane.init(self.allocator, .{
            .context = self,
            .active_editor = outlineActiveEditor,
            .active_resource = outlineActiveResource,
            .current_position = outlineViewCurrentPosition,
            .request_render = requestWorkbenchFrame,
            .title_actions_changed = struct {
                fn changed(context: *anyopaque) void {
                    const workbench: *TerminalWorkbench = @ptrCast(@alignCast(context));
                    workbench.sidebar_part.updateTitleArea();
                }
            }.changed,
            .focus_editor = outlineFocusEditor,
            .is_symbol_visible = outlineSymbolVisible,
        }, &self.outline_service);
        errdefer view.deinit();
        try view.registerList(&self.lists);
        try view.attachMarkerService(self.marker_service);
        view.setThemeColors(self.theme_palette);
        view.setBorderRendering(self.part.cell_borders);
        self.outline_view = view;
        return view;
    }

    pub fn requestFrame(self: *TerminalWorkbench) void {
        if (self.frame_scheduler) |scheduler| scheduler.request(scheduler.context);
    }

    pub fn resize(self: *TerminalWorkbench, cols: usize, rows: usize) !void {
        _ = self.cancelSashDrag();
        self.editor_drop_target.clearTabDrag();
        self.terminal_tabbed_view.tab_list.dragging_sash = false;
        self.terminal_tabbed_view.tab_list.dragging_pane_sash = null;
        self.terminal_tabbed_view.tab_list.dragged_instance = null;
        self.terminal_tabbed_view.tab_list.drag_target = null;
        self.cancelFocusHints();
        const new_cols = @max(cols, 1);
        const new_rows = @max(rows, 1);
        if (new_cols == self.cols and new_rows == self.rows) return;
        self.window_events.fireWindowEvent(.resize);

        self.cols = new_cols;
        self.rows = new_rows;

        try self.ui_window.resize(new_cols, new_rows);

        self.layoutAll();
    }

    /// Hosts call this after the terminal capability probe. Cell borders keep
    /// the split gutters from consuming a column/row; the fallback keeps them.
    pub fn setCellBorders(self: *TerminalWorkbench, enabled: bool) void {
        self.ui_window.setCellBorders(enabled);
        if (self.outline_view) |view| view.setBorderRendering(enabled);
        if (self.part.cell_borders == enabled) return;
        self.part.setCellBorders(enabled);
        if (self.geometry().sidebarShown() or self.geometry().panelShown() or self.part.maximized_group != null) self.layoutAll();
    }

    pub fn setCellBorderCapabilities(self: *TerminalWorkbench, capabilities: ?ui.cell_border.Capabilities) void {
        self.part.cell_border_capabilities = capabilities orelse .{};
        self.ui_window.border_capabilities = self.part.cell_border_capabilities;
        self.setCellBorders(capabilities != null);
    }

    /// Hosts enable OSC 22 emission. Unlike borders and images the TUI does
    /// not probe: a pointer shape is out-of-band terminal state, so terminals
    /// without support ignore the sequence and nothing in the frame changes.
    pub fn setPointerShapes(self: *TerminalWorkbench, enabled: bool) void {
        self.pointer_shapes = enabled;
    }

    /// Native drag images and context views attach to the window document.
    pub fn overlayDocument(self: *TerminalWorkbench) *ui.Document {
        return self.ui_window.document();
    }

    /// The shape the next frame requests; the renderer diffs it against the
    /// shape already written to the terminal.
    pub fn setPointer(self: *TerminalWorkbench, shape: ui.Pointer) void {
        self.pointer = shape;
    }

    pub fn pointerShape(self: *const TerminalWorkbench) ui.Pointer {
        return self.pointer;
    }

    /// Native windows supply the POSIX job-control stop for
    /// `workbench.action.suspend`; a workbench without a native terminal
    /// (tests) leaves the host request unset.
    pub fn setSuspendHandler(self: *TerminalWorkbench, handler: ?@import("../vs/base/common/async.zig").Continuation) void {
        self.host_api.request_suspend = handler;
    }

    /// Restores the terminal pointer shape and forgets the emitted shape so
    /// the next frame re-emits the requested one. The native window calls this
    /// when it hands the terminal back to the shell.
    pub fn resetPointerShape(self: *TerminalWorkbench, writer: *std.Io.Writer) !void {
        try self.pointer_state.reset(writer);
    }
};

fn explorerPaneMount(context: *anyopaque, parent: *ui.Node) !void {
    const self: *TerminalWorkbench = @ptrCast(@alignCast(context));
    if (self.sidebar) |sidebar| try sidebar.mount(parent);
}

fn explorerPaneRenderBody(context: *anyopaque, grid: *ui.CellGrid, rect: ui.Rect, focused: bool) !void {
    const self: *TerminalWorkbench = @ptrCast(@alignCast(context));
    const sidebar = self.sidebar orelse return;
    try sidebar.render(grid, rect, focused, .{
        .show_header = false,
        .cell_borders = self.part.cell_borders,
    });
}

fn explorerPaneBodyVisible(context: *anyopaque, visible: bool) void {
    if (!visible) return;
    const self: *TerminalWorkbench = @ptrCast(@alignCast(context));
    if (self.sidebar) |sidebar| sidebar.selectActiveFile() catch {};
}

fn explorerPaneHandleKey(context: *anyopaque, event: *ui.KeyEvent) !bool {
    const self: *TerminalWorkbench = @ptrCast(@alignCast(context));
    const sidebar = self.sidebar orelse return false;
    switch (try sidebar.handleKey(event)) {
        .open => |path| {
            self.requestOpenPath(path);
            self.setFocus(.editor);
            return true;
        },
        .handled => return true,
        // Unhandled keys fall through to the workbench keybinding resolver in
        // `handleSidebarKey`, matching the browser's DOM bubbling order.
        .none => return false,
    }
}

fn explorerPaneHandleMouse(context: *anyopaque, event: *const ui.MouseEvent, rect: ui.Rect) !bool {
    _ = rect;
    const self: *TerminalWorkbench = @ptrCast(@alignCast(context));
    const sidebar = self.sidebar orelse return false;
    return sidebar.handleMouse(event);
}

fn runPaneTitleAction(context: *anyopaque, id: []const u8) void {
    const self: *TerminalWorkbench = @ptrCast(@alignCast(context));
    self.runSidebarTitleAction(id, null);
}

fn explorerPaneTitleActions(_: *anyopaque) []const views_mod.TitleAction {
    return &.{};
}

fn outlinePaneMount(context: *anyopaque, parent: *ui.Node) !void {
    const self: *TerminalWorkbench = @ptrCast(@alignCast(context));
    if (self.outline_view) |view| try view.body.mount(parent);
}

fn outlinePaneRenderBody(context: *anyopaque, grid: *ui.CellGrid, rect: ui.Rect, focused: bool) !void {
    const self: *TerminalWorkbench = @ptrCast(@alignCast(context));
    if (self.outline_view) |view| try view.render(grid, rect, focused);
}

fn outlinePaneHandleKey(context: *anyopaque, event: *ui.KeyEvent) !bool {
    const self: *TerminalWorkbench = @ptrCast(@alignCast(context));
    if (self.outline_view) |view| return view.handleKey(event);
    return false;
}

fn outlinePaneHandleMouse(context: *anyopaque, event: *const ui.MouseEvent, rect: ui.Rect) !bool {
    const self: *TerminalWorkbench = @ptrCast(@alignCast(context));
    if (self.outline_view) |view| return view.handleMouse(event, rect);
    return false;
}

fn outlinePaneTitleActions(context: *anyopaque) []const views_mod.TitleAction {
    const self: *TerminalWorkbench = @ptrCast(@alignCast(context));
    if (self.outline_view) |view| return view.titleActions();
    return OutlinePane.empty_title_actions;
}

fn outlinePaneViewVisible(context: *anyopaque, visible: bool) void {
    if (!visible) return;
    const self: *TerminalWorkbench = @ptrCast(@alignCast(context));
    _ = self.ensureOutlineView() catch return;
}

fn outlinePaneBodyVisible(context: *anyopaque, visible: bool) void {
    const self: *TerminalWorkbench = @ptrCast(@alignCast(context));
    const view = if (visible) self.ensureOutlineView() catch return else self.outline_view orelse return;
    view.setBodyVisible(visible, self.editor_api) catch {};
}

fn outlineActiveEditor(context: *anyopaque) ?OutlineEditor {
    const self: *TerminalWorkbench = @ptrCast(@alignCast(context));
    const tab = self.activeTab() orelse return null;
    if (tab.isImage() or tab.isDiff() or tab.isMultiDiff() or tab.markdown_panel != null or tab.terminal_control != null or tab.hasCustomControl()) return null;
    return .{
        .context = @ptrCast(tab),
        .control = tab.editor,
        .resource = tab.editor.path,
        .language_id = tab.editor.languageId(),
    };
}

fn outlineActiveResource(context: *anyopaque) ?[]const u8 {
    const self: *TerminalWorkbench = @ptrCast(@alignCast(context));
    const tab = self.activeTab() orelse return null;
    return tab.editor.path;
}

fn outlineViewCurrentPosition(context: *anyopaque) ?Position {
    const self: *TerminalWorkbench = @ptrCast(@alignCast(context));
    const tab = self.activeTab() orelse return null;
    return tab.editor.modelSelection().getStartPosition();
}

fn openTestingLocation(context: *anyopaque, item: std.json.Value) !void {
    const self: *TerminalWorkbench = @ptrCast(@alignCast(context));
    if (item != .object) return;
    const uri = item.object.get("uri") orelse return;
    var arena = std.heap.ArenaAllocator.init(self.allocator);
    defer arena.deinit();
    const encoded = try std_uri.encodedResourceFromJson(arena.allocator(), uri);
    const parsed = try std.Uri.parse(encoded);
    if (!std.mem.eql(u8, parsed.scheme, "file")) return;
    const path = try std_uri.fsPath(parsed, arena.allocator());
    try self.openPath(path);
    if (self.activeTab()) |tab| {
        if (item.object.get("range")) |range| {
            if (@import("../vs/workbench/api/browser/mainThreadLanguageFeatures.zig").rangeFromJson(tab.editor.model.interface(), range)) |selection| try tab.editor.setSelection(selection);
        }
    }
    self.focusEditor();
}

fn requestWorkbenchFrame(context: *anyopaque) void {
    const self: *TerminalWorkbench = @ptrCast(@alignCast(context));
    self.requestFrame();
}

fn outlineFocusEditor(context: *anyopaque) void {
    const self: *TerminalWorkbench = @ptrCast(@alignCast(context));
    self.focusEditor();
    if (self.activeTab()) |tab| tab.focusEditor();
}

fn outlineSymbolVisible(context: *anyopaque, kind: u32) bool {
    const self: *TerminalWorkbench = @ptrCast(@alignCast(context));
    return self.boolSetting(outline_contrib.showConfigForKind(kind), true);
}

fn breadcrumbFocusEditor(context: *anyopaque) void {
    const self: *TerminalWorkbench = @ptrCast(@alignCast(context));
    self.focusEditor();
    if (self.activeTab()) |tab| tab.focusEditor();
}

fn navigationActiveEditor(context: *anyopaque) ?*Editor {
    const host: *TerminalWorkbench = @ptrCast(@alignCast(context));
    const tab = host.activeTab() orelse return null;
    return if (tab.isDiff() or tab.isMultiDiff()) null else tab.editor;
}

fn hasActiveEditor(context: *anyopaque) bool {
    const self: *TerminalWorkbench = @ptrCast(@alignCast(context));
    return self.activeTab() != null;
}

/// Serializes the defaults of both keybinding hosts for
/// `workbench.action.openDefaultKeybindingsFile`.
fn defaultKeybindingsContent(context: *anyopaque, allocator: std.mem.Allocator) ![]u8 {
    const self: *TerminalWorkbench = @ptrCast(@alignCast(context));
    const global = try self.ensureGlobalService();
    const editor = try self.ensureEditorService();
    var items: std.ArrayList(*resolved_keybinding_item.ResolvedKeybindingItem) = .empty;
    defer items.deinit(allocator);
    try items.appendSlice(allocator, global.items.items);
    try items.appendSlice(allocator, editor.items.items);
    return keybinding_io.writeDefaultKeybindings(allocator, items.items);
}

fn lookupCommandBinding(self: *TerminalWorkbench, arena: Allocator, id: []const u8) !?@import("../vs/base/common/keybindings.zig").ResolvedKeybinding {
    const global = try self.ensureGlobalService();
    return try global.service.lookupKeybinding(arena, id, false) orelse try (try self.ensureTabService()).service.lookupKeybinding(arena, id, false) orelse blk: {
        const tab = self.activeTab() orelse return null;
        if (tab.isDiff() or tab.isMultiDiff()) return null;
        break :blk try tab.editor.lookupShortcut(id) orelse return null;
    };
}

fn quickLookupKeycaps(context: *anyopaque, arena: Allocator, id: []const u8) anyerror![]const []const u8 {
    const self: *TerminalWorkbench = @ptrCast(@alignCast(context));
    const binding = (try lookupCommandBinding(self, arena, id)) orelse return &.{};
    return @import("../vs/workbench/contrib/quickaccess/browser/quickAccess.zig").keycaps(arena, binding);
}

fn accessibilityKeybindingLabel(context: *anyopaque, arena: Allocator, id: []const u8) !?[]const u8 {
    const self: *TerminalWorkbench = @ptrCast(@alignCast(context));
    const binding = (try lookupCommandBinding(self, arena, id)) orelse return null;
    return binding.getAriaLabel();
}

fn accessibilityVisibilityChanged(context: *anyopaque) void {
    const self: *TerminalWorkbench = @ptrCast(@alignCast(context));
    self.updatePartFocus() catch {};
}

fn historyNavigationScope(configuration: *configuration_mod.ConfigurationService) history_common.GoScope {
    const value = configuration.getValue("workbench.editor.navigationScope", .{}) orelse return .DEFAULT;
    const raw = switch (value.*) {
        .string => |text| text,
        else => return .DEFAULT,
    };
    if (std.mem.eql(u8, raw, "editorGroup")) return .EDITOR_GROUP;
    if (std.mem.eql(u8, raw, "editor")) return .EDITOR;
    return .DEFAULT;
}

fn historyGetExcludes(context: *anyopaque, allocator: Allocator) anyerror![]glob.ExcludeEntry {
    const self: *TerminalWorkbench = @ptrCast(@alignCast(context));
    const configuration = self.configuration orelse return allocator.alloc(glob.ExcludeEntry, 0);
    return search_types.getExcludes(
        allocator,
        configuration.getValue("files.exclude", .{}),
        configuration.getValue("search.exclude", .{}),
    );
}

fn quickGetExcludes(context: *anyopaque, allocator: Allocator) anyerror![]glob.ExcludeEntry {
    const self: *TerminalWorkbench = @ptrCast(@alignCast(context));
    self.ensureConfiguration() catch {};
    const configuration = self.configuration orelse return allocator.alloc(glob.ExcludeEntry, 0);
    return search_types.getExcludes(
        allocator,
        configuration.getValue("files.exclude", .{}),
        configuration.getValue("search.exclude", .{}),
    );
}

fn currentFileIconTheme(context: *anyopaque) file_icon.FileIconThemeData {
    const host: *TerminalWorkbench = @ptrCast(@alignCast(context));
    return host.getFileIconTheme();
}

fn quickGetFileSearchSettings(context: *anyopaque) search_types.FileSearchSettings {
    const self: *TerminalWorkbench = @ptrCast(@alignCast(context));
    self.ensureConfiguration() catch {};
    const configuration = self.configuration orelse return .{};
    return .{
        .use_ignore_files = configuration.getBool("search.useIgnoreFiles", true),
        .use_parent_ignore_files = configuration.getBool("search.useParentIgnoreFiles", true),
        .use_global_ignore_files = configuration.getBool("search.useGlobalIgnoreFiles", true),
        .follow_symlinks = configuration.getBool("search.followSymlinks", true),
    };
}

fn quickReportError(context: *anyopaque, message: []const u8) void {
    const self: *TerminalWorkbench = @ptrCast(@alignCast(context));
    if (self.activeTab()) |tab| {
        tab.editor.setMessage("Quick open: {s}", .{message});
    }
}

fn quickActiveContainer(context: *anyopaque) ?*ui.Node {
    const self: *TerminalWorkbench = @ptrCast(@alignCast(context));
    return self.layout.getContainer(null);
}

fn quickReturnFocus(context: *anyopaque) void {
    const self: *TerminalWorkbench = @ptrCast(@alignCast(context));
    self.layout_api.focusPart(switch (self.focus) {
        .editor, .breadcrumbs => .editor,
        .sidebar => .sidebar,
        .statusbar => .statusbar,
        else => .panel,
    });
}

fn quickCancelPopups(context: *anyopaque) void {
    const self: *TerminalWorkbench = @ptrCast(@alignCast(context));
    if (self.activeTab()) |tab| {
        tab.cancelEditorPopups();
    }
}

fn problemsWorkspaceRoot(context: *anyopaque) ?[]const u8 {
    const self: *TerminalWorkbench = @ptrCast(@alignCast(context));
    return self.workspaceFolderPath();
}

fn problemsOpenEditor(context: *anyopaque, marker: *const markers_mod.Marker, preserve_focus: bool, pinned: bool) anyerror!void {
    const self: *TerminalWorkbench = @ptrCast(@alignCast(context));
    try self.openPathWithOptions(marker.resource.path, .{ .pinned = pinned, .preserve_focus = preserve_focus });
    const tab = self.activeTab() orelse return;
    try tab.editor.setSelection(tab.editor.model.validateRange(MarkersView.markerRange(marker)));
    if (preserve_focus) {
        self.updateProblemsHighlight();
    } else {
        self.focusEditor();
        tab.focusEditor();
    }
}

fn problemsSelectionChanged(context: *anyopaque) void {
    const self: *TerminalWorkbench = @ptrCast(@alignCast(context));
    self.updateProblemsHighlight();
}

fn problemsFocusEditor(context: *anyopaque) void {
    const self: *TerminalWorkbench = @ptrCast(@alignCast(context));
    self.focusEditor();
    if (self.activeTab()) |tab| tab.focusEditor();
}

fn focusWindowEditor(context: *anyopaque) void {
    const self: *TerminalWorkbench = @ptrCast(@alignCast(context));
    self.focusEditor();
}

fn reportPortMessage(context: *anyopaque, message: []const u8) void {
    const self: *TerminalWorkbench = @ptrCast(@alignCast(context));
    if (self.activeTab()) |tab| {
        if (tab.codeEditorControl()) |editor| return editor.setMessage("{s}", .{message});
    }
    self.setStatusHint("{s}", .{message});
}

fn reportEditorMessage(context: *anyopaque, message: []const u8) bool {
    const self: *TerminalWorkbench = @ptrCast(@alignCast(context));
    const tab = self.activeTab() orelse return false;
    tab.editor.setMessage("{s}", .{message});
    return true;
}

fn statusFocusEditor(context: *anyopaque) void {
    const self: *TerminalWorkbench = @ptrCast(@alignCast(context));
    self.focusEditor();
}

fn executeStatusbarCommand(context: *anyopaque, command: statusbar_types.StatusbarCommand) anyerror!void {
    const self: *TerminalWorkbench = @ptrCast(@alignCast(context));
    if (statusbar_types.isTooltipCommand(command)) return;
    if (command.json_arguments) |arguments| {
        const host = self.providerCommandHost();
        return host.execute(host.context, .{ .id = command.id, .arguments = arguments });
    }
    _ = try self.commands.platform.execute(command.id);
}

const base_tab_keybinding_rules = [_]keybinding_registry.IKeybindingRule{
    .{ .id = "workbench.action.closeActiveEditor", .weight = 200, .bindings = .{ .primary = key_codes.KeyMod.CtrlCmd | @backingInt(key_codes.KeyCode.KeyW) } },
    .{ .id = "workbench.action.nextEditor", .weight = 200, .bindings = .{ .primary = key_codes.KeyMod.CtrlCmd | @backingInt(key_codes.KeyCode.PageDown) } },
    .{ .id = "workbench.action.previousEditor", .weight = 200, .bindings = .{ .primary = key_codes.KeyMod.CtrlCmd | @backingInt(key_codes.KeyCode.PageUp) } },
    .{ .id = "workbench.action.focusLeftGroup", .weight = 200, .bindings = .{ .primary = key_codes.KeyMod.CtrlCmd | key_codes.KeyMod.Alt | @backingInt(key_codes.KeyCode.LeftArrow) } },
    .{ .id = "workbench.action.focusRightGroup", .weight = 200, .bindings = .{ .primary = key_codes.KeyMod.CtrlCmd | key_codes.KeyMod.Alt | @backingInt(key_codes.KeyCode.RightArrow) } },
    .{ .id = "workbench.action.openEditorAtIndex1", .weight = 200, .bindings = .{ .primary = key_codes.KeyMod.Alt | @backingInt(key_codes.KeyCode.Digit1) } },
    .{ .id = "workbench.action.openEditorAtIndex2", .weight = 200, .bindings = .{ .primary = key_codes.KeyMod.Alt | @backingInt(key_codes.KeyCode.Digit2) } },
    .{ .id = "workbench.action.openEditorAtIndex3", .weight = 200, .bindings = .{ .primary = key_codes.KeyMod.Alt | @backingInt(key_codes.KeyCode.Digit3) } },
    .{ .id = "workbench.action.openEditorAtIndex4", .weight = 200, .bindings = .{ .primary = key_codes.KeyMod.Alt | @backingInt(key_codes.KeyCode.Digit4) } },
    .{ .id = "workbench.action.openEditorAtIndex5", .weight = 200, .bindings = .{ .primary = key_codes.KeyMod.Alt | @backingInt(key_codes.KeyCode.Digit5) } },
    .{ .id = "workbench.action.openEditorAtIndex6", .weight = 200, .bindings = .{ .primary = key_codes.KeyMod.Alt | @backingInt(key_codes.KeyCode.Digit6) } },
    .{ .id = "workbench.action.openEditorAtIndex7", .weight = 200, .bindings = .{ .primary = key_codes.KeyMod.Alt | @backingInt(key_codes.KeyCode.Digit7) } },
    .{ .id = "workbench.action.openEditorAtIndex8", .weight = 200, .bindings = .{ .primary = key_codes.KeyMod.Alt | @backingInt(key_codes.KeyCode.Digit8) } },
    .{ .id = "workbench.action.openEditorAtIndex9", .weight = 200, .bindings = .{ .primary = key_codes.KeyMod.Alt | @backingInt(key_codes.KeyCode.Digit9) } },
};

const tab_keybinding_rules = base_tab_keybinding_rules;

const terminal_focus_when = context_key_mod.Expr{ .Defined = "terminalFocus" };
const Expr = context_key_mod.Expr;
const markdown_language_when = Expr{ .Regex = .{ .key = "editorLangId", .source = "^(markdown|prompt|instructions|chatagent|skill)$", .flags = "" } };
const markdown_source_when = Expr{ .And = @constCast(&[_]*const Expr{ &.{ .Defined = "editorFocus" }, &markdown_language_when }) };
const markdown_toggle_when = Expr{ .Or = @constCast(&[_]*const Expr{ &markdown_source_when, &.{ .Equals = .{ .key = "activeCustomEditorId", .value = .{ .string = "vscode.markdown.preview.editor" } } } }) };

const base_global_keybinding_rules = [_]keybinding_registry.IKeybindingRule{
    .{ .id = "workbench.action.splitEditor", .weight = 200, .bindings = .{ .primary = key_codes.KeyMod.CtrlCmd | @backingInt(key_codes.KeyCode.Backslash) } },
    .{ .id = terminal_common.TerminalCommandId.split, .weight = 201, .when = &terminal_focus_when, .bindings = .{
        .primary = key_codes.KeyMod.CtrlCmd | @backingInt(key_codes.KeyCode.Backslash),
        .secondary = &.{key_codes.KeyMod.CtrlCmd | key_codes.KeyMod.Shift | @backingInt(key_codes.KeyCode.Digit5)},
    } },
    .{ .id = "workbench.action.splitEditorOrthogonal", .weight = 200, .bindings = .{ .primary = key_codes.KeyChord(key_codes.KeyMod.CtrlCmd | @backingInt(key_codes.KeyCode.KeyK), key_codes.KeyMod.CtrlCmd | @backingInt(key_codes.KeyCode.Backslash)) } },
    .{ .id = "workbench.action.quickOpen", .weight = 200, .bindings = .{ .primary = key_codes.KeyMod.CtrlCmd | @backingInt(key_codes.KeyCode.KeyP) } },
    .{ .id = "workbench.action.findInFiles", .weight = 200, .bindings = .{ .primary = key_codes.KeyMod.CtrlCmd | key_codes.KeyMod.Shift | @backingInt(key_codes.KeyCode.KeyF), .secondary = &.{key_codes.KeyMod.Alt | @backingInt(key_codes.KeyCode.KeyF)} } },
    .{ .id = "workbench.action.replaceInFiles", .weight = 200, .bindings = .{ .primary = key_codes.KeyMod.CtrlCmd | key_codes.KeyMod.Shift | @backingInt(key_codes.KeyCode.KeyH) } },
    .{ .id = "workbench.action.toggleSidebarVisibility", .weight = 200, .bindings = .{ .primary = key_codes.KeyMod.CtrlCmd | @backingInt(key_codes.KeyCode.KeyB) } },
    .{ .id = "workbench.action.focusSideBar", .weight = 200, .bindings = .{ .primary = key_codes.KeyMod.CtrlCmd | @backingInt(key_codes.KeyCode.Digit0) } },
    .{ .id = "workbench.action.focusStatusBar", .weight = 200, .bindings = .{ .primary = key_codes.KeyMod.CtrlCmd | key_codes.KeyMod.Alt | @backingInt(key_codes.KeyCode.KeyS) } },
    .{ .id = markers_common.Markers.TOGGLE_MARKERS_VIEW_ACTION_ID, .weight = 200, .bindings = .{ .primary = key_codes.KeyMod.CtrlCmd | key_codes.KeyMod.Shift | @backingInt(key_codes.KeyCode.KeyM) } },
    .{ .id = "workbench.action.output.toggleOutput", .weight = 200, .bindings = .{
        .primary = key_codes.KeyMod.CtrlCmd | key_codes.KeyMod.Shift | @backingInt(key_codes.KeyCode.KeyU),
        .linux = .{ .primary = key_codes.KeyChord(key_codes.KeyMod.CtrlCmd | @backingInt(key_codes.KeyCode.KeyK), key_codes.KeyMod.CtrlCmd | @backingInt(key_codes.KeyCode.KeyH)) },
    } },
    .{ .id = "workbench.debug.action.toggleRepl", .weight = 200, .bindings = .{ .primary = key_codes.KeyMod.CtrlCmd | key_codes.KeyMod.Shift | @backingInt(key_codes.KeyCode.KeyY) } },
    .{ .id = "workbench.action.togglePanel", .weight = 200, .bindings = .{ .primary = key_codes.KeyMod.CtrlCmd | @backingInt(key_codes.KeyCode.KeyJ) } },
    .{ .id = "workbench.view.extensions", .weight = 200, .bindings = .{ .primary = key_codes.KeyMod.CtrlCmd | key_codes.KeyMod.Shift | @backingInt(key_codes.KeyCode.KeyX) } },
    .{ .id = "breadcrumbs.focusAndSelect", .weight = 200, .bindings = .{ .primary = key_codes.KeyMod.CtrlCmd | key_codes.KeyMod.Shift | @backingInt(key_codes.KeyCode.Period) } },
    .{ .id = "breadcrumbs.focus", .weight = 200, .bindings = .{ .primary = key_codes.KeyMod.CtrlCmd | key_codes.KeyMod.Shift | @backingInt(key_codes.KeyCode.Semicolon) } },
    .{ .id = "workbench.action.terminal.toggleTerminal", .weight = 200, .bindings = .{ .primary = key_codes.KeyMod.Alt | key_codes.KeyMod.Shift | @backingInt(key_codes.KeyCode.KeyT) } },
    .{ .id = "markdown.showPreviewToSide", .weight = 200, .when = &markdown_source_when, .bindings = .{ .primary = key_codes.KeyChord(key_codes.KeyMod.CtrlCmd | @backingInt(key_codes.KeyCode.KeyK), @backingInt(key_codes.KeyCode.KeyV)) } },
    .{ .id = "markdown.togglePreview", .weight = 200, .when = &markdown_toggle_when, .bindings = .{ .primary = key_codes.KeyMod.CtrlCmd | key_codes.KeyMod.Shift | @backingInt(key_codes.KeyCode.KeyV) } },
    .{ .id = "workbench.action.terminal.new", .weight = 200, .bindings = .{ .primary = key_codes.KeyMod.Alt | key_codes.KeyMod.Shift | @backingInt(key_codes.KeyCode.KeyN) } },
    .{ .id = "workbench.action.terminal.kill", .weight = 200, .bindings = .{ .primary = key_codes.KeyMod.Alt | key_codes.KeyMod.Shift | @backingInt(key_codes.KeyCode.KeyW) } },
    .{ .id = "workbench.action.terminal.resizeUp", .weight = 200, .bindings = .{ .primary = key_codes.KeyMod.Alt | key_codes.KeyMod.Shift | @backingInt(key_codes.KeyCode.UpArrow) } },
    .{ .id = "workbench.action.terminal.resizeDown", .weight = 200, .bindings = .{ .primary = key_codes.KeyMod.Alt | key_codes.KeyMod.Shift | @backingInt(key_codes.KeyCode.DownArrow) } },
    .{ .id = "editor.action.revealDefinition", .weight = 200, .bindings = .{ .primary = @backingInt(key_codes.KeyCode.F12) } },
    .{ .id = "editor.action.goToReferences", .weight = 200, .bindings = .{ .primary = key_codes.KeyMod.Shift | @backingInt(key_codes.KeyCode.F12) } },
    .{ .id = "editor.action.goToImplementation", .weight = 200, .bindings = .{ .primary = key_codes.KeyMod.CtrlCmd | @backingInt(key_codes.KeyCode.F12) } },
    // Legacy terminals cannot distinguish Ctrl+Shift+O from Ctrl+O; the
    // secondary binding keeps Go to Symbol reachable in both cases.
    .{ .id = "workbench.action.gotoSymbol", .weight = 200, .bindings = .{
        .primary = key_codes.KeyMod.CtrlCmd | key_codes.KeyMod.Shift | @backingInt(key_codes.KeyCode.KeyO),
        .secondary = &.{key_codes.KeyMod.CtrlCmd | @backingInt(key_codes.KeyCode.KeyO)},
    } },
};

/// VSCodeVim-compatible list navigation defaults (see the module header).
const global_keybinding_rules = base_global_keybinding_rules ++
    @import("../vs/workbench/contrib/vim/browser/vimListKeybindings.zig").rules;

/// Starts the terminal's visible type-navigation input for a registered list.
/// Lists without `type_navigation` ignore the command.
fn startListSearch(context: *anyopaque, widget: list_service.WorkbenchListWidget) anyerror!void {
    const self: *TerminalWorkbench = @ptrCast(@alignCast(context));
    const navigation = widget.type_navigation orelse return;
    if (self.list_search.active) return;
    // A palette invocation must not open the input over an unfocused or hidden
    // side bar; the `/` keybinding already requires `listFocus`.
    if (!widget.focus.focused or !self.geometry().sidebarShown()) return;
    self.list_search = .{
        .active = true,
        .widget = widget,
        .origin = navigation.selected_index(navigation.context),
    };
    self.updateContextKeys();
    self.requestFrame();
}

pub fn listSearchActive(self: *const TerminalWorkbench) bool {
    return self.list_search.active;
}

/// Routes one key to the `/` input. Returns false for keys the input does not
/// own, so the regular side bar handling continues.
pub fn handleListSearchKey(self: *TerminalWorkbench, event: *const ui.KeyEvent) bool {
    if (!self.list_search.active) return false;
    switch (event.key) {
        .escape => {
            stopListSearch(self, true);
            return true;
        },
        .enter => {
            stopListSearch(self, false);
            return true;
        },
        .backspace => {
            removeListSearchCodepoint(self);
            applyListSearch(self);
            return true;
        },
        .char => |codepoint| {
            if (event.mods.ctrl or event.mods.alt) return false;
            appendListSearch(self, codepoint);
            applyListSearch(self);
            return true;
        },
        // Terminal printable input arrives as a text run, not one char event.
        .text => |text| {
            if (event.mods.ctrl or event.mods.alt) return false;
            var index: usize = 0;
            while (index < text.len) {
                const len = std.unicode.utf8ByteSequenceLength(text[index]) catch break;
                if (index + len > text.len) break;
                const codepoint = std.unicode.utf8Decode(text[index..][0..len]) catch break;
                appendListSearch(self, codepoint);
                index += len;
            }
            applyListSearch(self);
            return true;
        },
        else => return false,
    }
}

fn stopListSearch(self: *TerminalWorkbench, restore: bool) void {
    if (!self.list_search.active) return;
    if (restore) if (self.list_search.widget) |widget| if (widget.type_navigation) |navigation| {
        if (self.list_search.origin) |index| navigation.select_index(navigation.context, index);
    };
    self.list_search = .{};
    self.updateContextKeys();
    self.requestFrame();
}

fn appendListSearch(self: *TerminalWorkbench, codepoint: u21) void {
    var buffer: [4]u8 = undefined;
    const len = std.unicode.utf8Encode(codepoint, &buffer) catch return;
    if (self.list_search.query_len + len > self.list_search.query.len) return;
    @memcpy(self.list_search.query[self.list_search.query_len..][0..len], buffer[0..len]);
    self.list_search.query_len += len;
}

fn removeListSearchCodepoint(self: *TerminalWorkbench) void {
    if (self.list_search.query_len == 0) return;
    var index = self.list_search.query_len - 1;
    while (index > 0 and (self.list_search.query[index] & 0xC0) == 0x80) index -= 1;
    self.list_search.query_len = index;
}

/// Prefix match over the focused list's visible labels, starting at the current
/// selection and wrapping once (upstream `TypeNavigationController.onInput`).
fn applyListSearch(self: *TerminalWorkbench) void {
    const widget = self.list_search.widget orelse return;
    const navigation = widget.type_navigation orelse return;
    if (self.list_search.query_len == 0) return;
    const count = navigation.count(navigation.context);
    if (count == 0) return;
    const query = self.list_search.query[0..self.list_search.query_len];
    const start = navigation.selected_index(navigation.context) orelse 0;
    for (0..count) |offset| {
        const index = (start + offset) % count;
        const label = navigation.label(navigation.context, index) orelse continue;
        if (label.len < query.len) continue;
        if (!std.ascii.eqlIgnoreCase(label[0..query.len], query)) continue;
        navigation.select_index(navigation.context, index);
        return;
    }
}

fn executeTabCommand(context: *anyopaque, command_id: []const u8) anyerror!void {
    const self: *TerminalWorkbench = @ptrCast(@alignCast(context));
    if (try self.runTabCommand(command_id)) |result| self.tab_command_result = result;
}

fn executeEditorCommand(context: *anyopaque, command_id: []const u8) anyerror!void {
    const self: *TerminalWorkbench = @ptrCast(@alignCast(context));
    const editor = self.editor_keybinding_target orelse Editor.fromInterface(self.code_editor_api.getFocusedCodeEditor()) orelse return;
    const paste_drop = self.paste_drop orelse {
        if (try editor.executeShortcutCommand(command_id)) return;
        try self.commands.execute(command_id);
        return;
    };
    if (std.mem.eql(u8, command_id, "editor.action.clipboardCopyAction")) {
        try paste_drop.copy(editor, false);
        return;
    }
    if (std.mem.eql(u8, command_id, "editor.action.clipboardCutAction")) {
        try paste_drop.copy(editor, true);
        return;
    }
    if (std.mem.eql(u8, command_id, "editor.action.clipboardPasteAction")) {
        _ = try paste_drop.pasteFromClipboard(editor);
        return;
    }
    if (std.mem.eql(u8, command_id, copy_paste_controller_mod.changePasteTypeCommandId)) {
        paste_drop.changePasteType(editor);
        return;
    }
    if (std.mem.eql(u8, command_id, drop_into_editor_controller_mod.changeDropTypeCommandId)) {
        paste_drop.changeDropType(editor);
        return;
    }
    if (try editor.executeShortcutCommand(command_id)) return;
    try self.commands.execute(command_id);
}

fn paletteEditor(host: *TerminalWorkbench) ?*Editor {
    if (host.activeTab()) |tab| {
        if (!tab.isDiff() and !tab.isMultiDiff() and !tab.isImage() and
            tab.registered_pane == null and
            tab.markdown_preview == null and tab.terminal_control == null)
        {
            return tab.editor;
        }
    }
    return Editor.fromInterface(host.code_editor_api.getFocusedCodeEditor());
}

fn runCopyAction(context: *anyopaque) anyerror!void {
    const host: *TerminalWorkbench = @ptrCast(@alignCast(context));
    if (host.paste_drop) |paste_drop| {
        const editor = paletteEditor(host) orelse return;
        return paste_drop.copy(editor, false);
    }
    if (host.clipboard_copy_fallback) |command| try command.execute();
}

fn runCutAction(context: *anyopaque) anyerror!void {
    const host: *TerminalWorkbench = @ptrCast(@alignCast(context));
    if (host.paste_drop) |paste_drop| {
        const editor = paletteEditor(host) orelse return;
        return paste_drop.copy(editor, true);
    }
    if (host.clipboard_cut_fallback) |command| try command.execute();
}

fn runPasteAction(context: *anyopaque) anyerror!void {
    const host: *TerminalWorkbench = @ptrCast(@alignCast(context));
    if (host.paste_drop) |paste_drop| {
        const editor = paletteEditor(host) orelse return;
        _ = try paste_drop.pasteFromClipboard(editor);
        return;
    }
    if (host.clipboard_paste_fallback) |command| try command.execute();
}

fn runChangePasteTypeAction(context: *anyopaque, _: @import("../vs/platform/instantiation/common/instantiation.zig").ServicesAccessor) anyerror!void {
    const host: *TerminalWorkbench = @ptrCast(@alignCast(context));
    const paste_drop = host.paste_drop orelse return;
    const editor = paletteEditor(host) orelse return;
    paste_drop.changePasteType(editor);
}

fn runChangeDropTypeAction(context: *anyopaque, _: @import("../vs/platform/instantiation/common/instantiation.zig").ServicesAccessor) anyerror!void {
    const host: *TerminalWorkbench = @ptrCast(@alignCast(context));
    const paste_drop = host.paste_drop orelse return;
    const editor = paletteEditor(host) orelse return;
    paste_drop.changeDropType(editor);
}

fn notifyPasteDropError(context: *anyopaque, message: []const u8) void {
    const host: *TerminalWorkbench = @ptrCast(@alignCast(context));
    host.setStatusHint("{s}", .{message});
}

fn showPasteDropSelector(context: *anyopaque, label: []const u8) void {
    const host: *TerminalWorkbench = @ptrCast(@alignCast(context));
    host.setStatusHint("{s}", .{label});
}

fn hidePasteDropSelector(context: *anyopaque) void {
    const host: *TerminalWorkbench = @ptrCast(@alignCast(context));
    // Empty status entries are skipped by the status bar, so this hides the
    // "Show paste/drop options..." hint when the pending widget is cleared.
    host.setStatusHint("", .{});
}

fn pasteDropHasTextFocus(context: *anyopaque, editor: *Editor) bool {
    const host: *TerminalWorkbench = @ptrCast(@alignCast(context));
    if (host.focus != .editor) return false;
    const tab = host.activeTab() orelse return false;
    return tab.editor == editor;
}

/// Builds a `file:` URI for a workspace folder path, matching the language
/// client's `file://{path}` convention.
fn pasteDropFolderUri(arena: Allocator, folder: []const u8) ?markdown_uri.URI {
    const text = std.fmt.allocPrint(arena, "file://{s}", .{folder}) catch return null;
    return markdown_uri.parse(arena, text) catch null;
}

fn pasteDropGetWorkspaceFolder(context: *anyopaque, arena: Allocator, uri: markdown_uri.URI) ?markdown_uri.URI {
    const host: *TerminalWorkbench = @ptrCast(@alignCast(context));
    const path = markdown_uri.fsPath(arena, uri) catch return null;
    const folder = host.workspace.getWorkspaceFolder(path) orelse return null;
    return pasteDropFolderUri(arena, folder.resource);
}

fn pasteDropGetWorkspaceFolders(context: *anyopaque, arena: Allocator) ![]const markdown_uri.URI {
    const host: *TerminalWorkbench = @ptrCast(@alignCast(context));
    const folders = host.workspace.getWorkspace().folders.items;
    const result = try arena.alloc(markdown_uri.URI, folders.len);
    for (folders, result) |folder, *out| {
        out.* = pasteDropFolderUri(arena, folder.resource) orelse return error.InvalidWorkspaceFolder;
    }
    return result;
}

/// The terminal workbench has no restricted-mode service; the workbench is
/// always trusted, so `markdown.copyFiles.destination` may point outside a
/// workspace folder.
fn pasteDropIsTrusted(_: *anyopaque) bool {
    return true;
}

fn pasteDropStat(context: *anyopaque, uri: markdown_uri.URI) anyerror!markdown_copy_files.FileStat {
    const host: *TerminalWorkbench = @ptrCast(@alignCast(context));
    var arena_state = std.heap.ArenaAllocator.init(host.allocator);
    defer arena_state.deinit();
    const resource = try std.Uri.parse(try uri.toString(arena_state.allocator()));
    const stat = try host.file_service_api.stat(resource);
    return .{ .type = stat.type };
}

fn pasteDropOpenDocument(context: *anyopaque, arena: Allocator, uri: markdown_uri.URI) anyerror!?markdown_service_workspace.OwnedTextDocument {
    const host: *TerminalWorkbench = @ptrCast(@alignCast(context));
    // Open editor documents win over the file service, exactly like
    // `vscode.workspace.openTextDocument`.
    if (host.markdown_features) |features| {
        if (try features.openDocumentText(arena, uri)) |document| return document;
    }
    const document_uri = try uri.toString(arena);
    const resource = try std.Uri.parse(document_uri);
    const contents = host.file_service_api.readFile(arena, resource) catch return null;
    return try markdown_service_workspace.OwnedTextDocument.initOwned(arena, document_uri, "markdown", 0, contents);
}

fn pasteDropCopyFileConfiguration(context: *anyopaque, arena: Allocator, uri: markdown_uri.URI) !markdown_copy_files.CopyFileConfiguration {
    const host: *TerminalWorkbench = @ptrCast(@alignCast(context));
    const configuration = @import("../vs/platform/configuration/common/configuration.zig");
    // Resource-scoped lookups take the native path identity the workspace
    // context and configuration services use.
    const resource = markdown_uri.nativeFsPath(arena, uri) catch try uri.toString(arena);
    const overrides: configuration.Overrides = .{ .resource = resource };

    var destinations = std.array_list.Managed(markdown_copy_files.DestinationEntry).init(arena);
    if (host.configuration_api.getValueWithOverrides("markdown.copyFiles.destination", overrides)) |value| {
        switch (value.*) {
            .object => |object| {
                for (object.keys(), object.values()) |pattern, item| {
                    switch (item) {
                        .string => |dest| try destinations.append(.{ .glob = pattern, .dest = dest }),
                        else => {},
                    }
                }
            },
            else => {},
        }
    }

    var overwrite: markdown_copy_files.OverwriteBehavior = .name_incrementally;
    if (host.configuration_api.getValueWithOverrides("markdown.copyFiles.overwriteBehavior", overrides)) |value| {
        switch (value.*) {
            .string => |text| overwrite = markdown_copy_files.readOverwriteBehavior(text),
            else => {},
        }
    }
    return .{ .destination = try destinations.toOwnedSlice(), .overwrite_behavior = overwrite };
}

fn pasteDropConfigFor(context: *anyopaque, arena: Allocator, uri: markdown_uri.URI) markdown_service_config.LsConfiguration {
    const host: *TerminalWorkbench = @ptrCast(@alignCast(context));
    var config = markdown_service_config.LsConfiguration{};
    const resource = markdown_uri.nativeFsPath(arena, uri) catch uri.toString(arena) catch return config;
    if (host.configuration_api.getValueWithOverrides("markdown.preferredMdPathExtensionStyle", .{ .resource = resource })) |value| {
        switch (value.*) {
            .string => |text| {
                if (std.mem.eql(u8, text, "includeExtension")) {
                    config.preferred_md_path_extension_style = .include_extension;
                } else if (std.mem.eql(u8, text, "removeExtension")) {
                    config.preferred_md_path_extension_style = .remove_extension;
                }
            },
            else => {},
        }
    }
    return config;
}

fn pasteDropMediaSnippets(context: *anyopaque, arena: Allocator, uri: markdown_uri.URI) markdown_paste_drop.MediaSnippets {
    const host: *TerminalWorkbench = @ptrCast(@alignCast(context));
    var snippets = markdown_paste_drop.MediaSnippets{};
    const resource = markdown_uri.nativeFsPath(arena, uri) catch uri.toString(arena) catch return snippets;
    const overrides: @import("../vs/platform/configuration/common/configuration.zig").Overrides = .{ .resource = resource };
    if (host.configuration_api.getValueWithOverrides("markdown.editor.filePaste.videoSnippet", overrides)) |value| {
        switch (value.*) {
            .string => |text| snippets.video = text,
            else => {},
        }
    }
    if (host.configuration_api.getValueWithOverrides("markdown.editor.filePaste.audioSnippet", overrides)) |value| {
        switch (value.*) {
            .string => |text| snippets.audio = text,
            else => {},
        }
    }
    return snippets;
}

fn pasteDropNowMs(context: *anyopaque) i64 {
    const host: *TerminalWorkbench = @ptrCast(@alignCast(context));
    return @import("../vs/base/common/timeCompat.zig").milliTimestamp(host.io);
}

fn markdownFileReferencesActiveResource(context: *anyopaque, arena: Allocator) ?[]const u8 {
    const host: *TerminalWorkbench = @ptrCast(@alignCast(context));
    const tab = host.activeTab() orelse return null;
    return std_uri.resourceKey(arena, tab.editor.model.uri()) catch null;
}

fn markdownFileReferencesShow(
    context: *anyopaque,
    resource: []const u8,
    locations: []const @import("../vs/workbench/services/language/common/markdownLanguageClient.zig").ReferenceLocation,
) !void {
    const host: *TerminalWorkbench = @ptrCast(@alignCast(context));
    var arena_state = std.heap.ArenaAllocator.init(host.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const links = try arena.alloc(languages.LocationLink, locations.len);
    for (locations, 0..) |location, index| {
        const range = Range.init(
            location.range.start.line + 1,
            location.range.start.character + 1,
            location.range.end.line + 1,
            location.range.end.character + 1,
        );
        links[index] = .{
            .uri = try arena.dupe(u8, location.uri),
            .range = range,
            .target_selection_range = range,
            .range_utf16 = range,
            .target_selection_range_utf16 = range,
        };
    }
    var args = go_to_commands.GenericLocationsArgs{
        .resource = resource,
        .position = Position.init(1, 1),
        .locations = links,
        .multiple = .peek,
        .open_in_peek = true,
    };
    _ = try host.commands.platform.executeWithArgument(
        "editor.action.showReferences",
        @import("../vs/platform/commands/common/commands.zig").CommandArgument.from(go_to_commands.GenericLocationsArgs, &args),
    );
}

fn copyFilesInsertSetting(config: @import("../vs/platform/configuration/common/configuration.zig").IConfigurationService, key: []const u8) markdown_smart.InsertMarkdownLink {
    const value = config.getValue(key) orelse return .smart;
    return switch (value.*) {
        .bool => |enabled| if (enabled) .smart else .never,
        .string => |text| markdown_paste_drop.insertMarkdownLinkFromSetting(text, .smart),
        else => .smart,
    };
}

fn dispatchEditorKeybinding(context: *anyopaque, target: *anyopaque, event: @import("ui").KeyEvent) anyerror!bool {
    const self: *TerminalWorkbench = @ptrCast(@alignCast(context));
    self.editor_keybinding_target = @ptrCast(@alignCast(target));
    defer self.editor_keybinding_target = null;
    const service = try self.ensureEditorService();
    return service.dispatch(event);
}

fn lookupEditorKeybinding(context: *anyopaque, allocator: std.mem.Allocator, command_id: []const u8) anyerror!?@import("../vs/base/common/keybindings.zig").ResolvedKeybinding {
    const self: *TerminalWorkbench = @ptrCast(@alignCast(context));
    const service = try self.ensureEditorService();
    return service.service.lookupKeybinding(allocator, command_id, false);
}

fn executeGlobalCommand(context: *anyopaque, command_id: []const u8) anyerror!void {
    const self: *TerminalWorkbench = @ptrCast(@alignCast(context));
    if (self.terminalFocused() and !terminalCommandSkipsShell(command_id)) {
        // The shell owns this chord. Tell handleGlobalKey it was not handled so
        // the app can hand the bytes to the pty instead of the workbench.
        self.suppress_global_command = true;
        return;
    }
    try self.commands.execute(command_id);
}

fn terminalCommandSkipsShell(command_id: []const u8) bool {
    return terminal_common.skipsShell(command_id);
}

fn dupeOwnedPaths(allocator: Allocator, paths: []const []const u8) ![]const []const u8 {
    const copies = try allocator.alloc([]const u8, paths.len);
    errdefer allocator.free(copies);
    var initialized: usize = 0;
    errdefer {
        for (copies[0..initialized]) |path| allocator.free(path);
    }
    for (paths, 0..) |path, index| {
        copies[index] = try allocator.dupe(u8, path);
        initialized += 1;
    }
    return copies;
}

fn freeOwnedPaths(allocator: Allocator, paths: []const []const u8) void {
    for (paths) |path| allocator.free(path);
    if (paths.len > 0) allocator.free(paths);
}

/// Process environment for the async Io instance. Mirrors the worker helpers
/// in `search/node/*Worker.zig` and `extensionHostManager.zig`: the terminal's
/// Io needs the environment for executable resolution/spawn and for HTTP proxy
/// discovery, but the library must not assume libc is linked.
fn asyncEnviron() std.process.Environ {
    return switch (builtin.os.tag) {
        .windows => .{ .block = .global },
        else => if (builtin.link_libc)
            .{ .block = .{ .slice = @ptrCast(@as([:null]?[*:0]u8, std.mem.span(std.c.environ))) } }
        else
            .empty,
    };
}
