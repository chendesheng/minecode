// Port of the shared contribution registrations in `src/vs/workbench/workbench.common.main.ts`.
// Each Zig window owns its registries and delayed singleton instances.
const editor_all = @import("../editor/editor.all.zig");
const std = @import("std");
const ServiceCollection = @import("../platform/instantiation/common/serviceCollection.zig").ServiceCollection;
const SingletonRegistry = @import("../platform/instantiation/common/extensions.zig").SingletonRegistry;
const MenuRegistry = @import("../platform/actions/common/actions.zig").MenuRegistry;

const snippet_contribution = @import("contrib/snippets/browser/snippets.service.contribution.zig");
const settings_editor_color_registry = @import("contrib/preferences/common/settingsEditorColorRegistry.zig");
pub const EditorFeatures = editor_all.EditorFeatures;

/// Preferences editors and symbol icons import their color registrations as
/// module side effects upstream. Register them in the window's own registry.
pub fn registerColors(registry: *@import("../platform/theme/common/colorUtils.zig").ColorRegistry) !void {
    try settings_editor_color_registry.register(registry);
    try editor_all.registerSymbolIconColors(registry);
}

/// The shared editor contributions supply the dynamic stylesheet participant.
/// Standalone views install the same ranges on their own documents.
pub const updateDynamicCSSRules = editor_all.updateDynamicCSSRules;

pub fn registerExtensionPoints(points: *@import("services/extensions/common/extensionsRegistry.zig").ExtensionsRegistry) !void {
    try snippet_contribution.registerExtensionPoint(points);
}

pub fn createEditorFeatures(accessor: @import("../platform/instantiation/common/instantiation.zig").ServicesAccessor, allocator: std.mem.Allocator, io: std.Io) !*EditorFeatures {
    const provider: @import("contrib/snippets/browser/snippetCompletionProvider.zig").SnippetCompletionProvider = .{
        .service = try @import("contrib/snippets/browser/snippets.zig").getSnippetsService(accessor),
    };
    return EditorFeatures.create(accessor, allocator, io, provider.interface());
}

pub const registerFileEditorFactory = @import("contrib/files/browser/files.contribution.zig").registerFileEditorFactory;

/// Editor contribution composition used by the terminal window while its
/// remaining editor registrations migrate here from the shell.
pub fn registerEditorStylesheets(document: *@import("ui").Document) !void {
    try editor_all.registerStylesheets(document);
}

pub const registerEditorShortcutKeybindings = editor_all.registerShortcutKeybindings;

pub const editor_group_context_key_providers = [_]@import("services/editor/common/editorGroupsService.zig").IEditorGroupContextKeyProvider{
    @import("contrib/customEditor/browser/customEditors.zig").active_custom_editor_context_key_provider,
};

pub fn createServices(allocator: std.mem.Allocator) !ServiceCollection {
    var services = ServiceCollection.init(allocator);
    errdefer services.deinit();
    @import("../editor/browser/editorExtensions.zig").EditorExtensionsRegistry(Editor).registerContributions(installEditorContributions);
    var singletons = SingletonRegistry.init(allocator);
    defer singletons.deinit();
    try editor_all.registerSingletonServices(&singletons);
    try @import("../editor/common/services/languageFeaturesService.zig").registerSingleton(&singletons);
    try @import("../editor/common/services/markerDecorationsService.zig").registerSingleton(&singletons);
    try @import("services/outline/browser/outlineService.zig").registerSingleton(&singletons);
    try @import("contrib/git/browser/git.contributions.zig").registerSingleton(&singletons);
    try @import("contrib/search/common/search.zig").registerSingleton(&singletons);
    try snippet_contribution.registerSingleton(&singletons);
    try singletons.apply(&services);
    return services;
}

const OutlineCreator = @import("contrib/codeEditor/browser/outline/documentSymbolsOutline.zig").DocumentSymbolsOutlineCreator;
const WorkspaceWatcher = @import("contrib/files/browser/workspaceWatcher.zig").WorkspaceWatcher;
const WordWrapTracker = @import("contrib/codeEditor/browser/toggleWordWrap.zig").EditorWordWrapContextKeyTracker;
const LanguageStatus = @import("contrib/languageStatus/browser/languageStatus.zig").LanguageStatusContribution;
const MarkersStatus = @import("contrib/markers/browser/markersStatusBar.zig").MarkersStatusBar;
const MediaStatus = @import("contrib/mediaPreview/browser/mediaPreviewStatusBar.zig").MediaPreviewStatus;
const ImageContext = @import("contrib/mediaPreview/browser/activeMediaPreview.zig").ActiveImagePreviewContextKeyContribution;
const TaskStatus = @import("contrib/tasks/browser/task.contribution.zig").TaskStatusBar;
const RunAutomaticTasks = @import("contrib/tasks/browser/runAutomaticTasks.zig").RunAutomaticTasks;
const TrustHandler = @import("contrib/workspace/browser/workspace.contribution.zig").WorkspaceTrustRequestHandler;
const BulkPreview = @import("contrib/bulkEdit/browser/preview/bulkEdit.contribution.zig").BulkEditPreviewContribution;
const SCMContribution = @import("contrib/scm/browser/scm.contribution.zig").SCMContribution;
const ScmResolver = @import("contrib/multiDiffEditor/browser/scmMultiDiffSourceResolver.zig").ScmMultiDiffSourceResolverContribution;
const TextFileSaveErrorHandler = @import("contrib/files/browser/editors/textFileSaveErrorHandler.zig").TextFileSaveErrorHandler;
pub const WorkbenchRegistration = struct {
    quick_diff: *@import("contrib/scm/browser/quickDiff.contribution.zig").Registration,
    watcher: WorkspaceWatcher.Dependencies,
    language_status: LanguageStatus.Dependencies,
    markers: MarkersStatus.Dependencies,
    markers_activity: markers_contribution.ActivityUpdater.Dependencies,
    tasks: TaskStatus.Dependencies,
    automatic_tasks: RunAutomaticTasks.Dependencies,
    media_status: MediaStatus.Dependencies,
    scm_resolver: ScmResolver.Dependencies,
    scm_activity: SCMContribution.ActivityDependencies,
    text_file_save_error: TextFileSaveErrorHandler.Dependencies,
};

pub fn registerWorkbenchContributions(registry: *@import("common/contributions.zig").WorkbenchContributions, bindings: WorkbenchRegistration) !void {
    try registry.registerWorkbenchContribution2(ScmResolver.ID, ScmResolver.createContribution, bindings.scm_resolver, .{ .phase = .block_startup });
    try registry.registerWorkbenchContribution2(TextFileSaveErrorHandler.ID, TextFileSaveErrorHandler.createContribution, bindings.text_file_save_error, .{ .phase = .block_startup });
    try registry.registerWorkbenchContribution2(TrustHandler.ID, TrustHandler.createContribution, registry.allocator, .{ .phase = .block_restore });
    try registry.registerWorkbenchContribution2(BulkPreview.ID, BulkPreview.createContribution, registry.allocator, .{ .phase = .block_restore });
    try registry.registerWorkbenchContribution2(WordWrapTracker.ID, WordWrapTracker.createContribution, registry.allocator, .{ .phase = .after_restored });
    try registry.registerWorkbenchContribution2(WorkspaceWatcher.ID, WorkspaceWatcher.createContribution, bindings.watcher, .{ .phase = .after_restored });
    try registry.registerWorkbenchContribution2(LanguageStatus.ID, LanguageStatus.createContribution, bindings.language_status, .{ .phase = .after_restored });
    try registry.registerWorkbenchContribution2(null, MarkersStatus.createContribution, bindings.markers, .{ .phase = .after_restored });
    try registry.registerWorkbenchContribution2(null, markers_contribution.ActivityUpdater.createContribution, bindings.markers_activity, .{ .phase = .after_restored });
    try registry.registerWorkbenchContribution2(null, TaskStatus.createContribution, bindings.tasks, .{ .phase = .after_restored });
    try registry.registerWorkbenchContribution2(MediaStatus.ID, MediaStatus.createContribution, bindings.media_status, .{ .phase = .after_restored });
    try registry.registerWorkbenchContribution2(ImageContext.ID, ImageContext.createContribution, registry.allocator, .{ .phase = .after_restored });
    try bindings.quick_diff.register(registry);
    try registry.registerWorkbenchContribution2(null, SCMContribution.createActiveRepositoryController, bindings.scm_activity, .{ .phase = .after_restored });
    try registry.registerWorkbenchContribution2(null, OutlineCreator.createContribution, registry.allocator, .{ .phase = .eventually });
    try registry.registerWorkbenchContribution2(null, RunAutomaticTasks.createContribution, bindings.automatic_tasks, .{ .phase = .eventually });
}

pub fn registerAccessibleViews(registry: *@import("../platform/accessibility/browser/accessibleViewRegistry.zig").AccessibleViewRegistry) !void {
    try registry.register(@import("contrib/codeEditor/browser/diffEditorAccessibilityHelp.zig").DiffEditorAccessibilityHelp.registration);
    try registry.register(@import("contrib/multiDiffEditor/browser/multiDiffEditorAccessibilityHelp.zig").MultiDiffEditorFileListAccessibilityHelp.registration);
    try editor_all.registerAccessibleViews(registry);
}

pub fn registerExtensionFeatures(registry: *@import("services/extensionManagement/common/extensionFeatures.zig").ExtensionFeaturesRegistry) !void {
    try registry.registerExtensionFeature(@import("services/actions/common/menusExtensionPoint.zig").commands_feature);
    try registry.registerExtensionFeature(@import("api/common/configurationExtensionPoint.zig").settings_feature);
    try registry.registerExtensionFeature(@import("api/common/configurationExtensionPoint.zig").defaults_feature);
    try registry.registerExtensionFeature(@import("services/language/common/languageService.zig").languages_feature);
    try registry.registerExtensionFeature(@import("services/themes/common/themeExtensionPoints.zig").themes_feature);
    try registry.registerExtensionFeature(@import("api/common/jsonValidationExtensionPoint.zig").json_validation_feature);
    try registry.registerExtensionFeature(@import("contrib/debug/common/debugSchemas.zig").debuggers_feature);
    try registry.registerExtensionFeature(@import("services/themes/common/colorExtensionPoint.zig").colors_feature);
    try registry.registerExtensionFeature(@import("contrib/customEditor/common/extensionPoint.zig").custom_editors_feature);
    try registry.registerExtensionFeature(@import("api/browser/viewsExtensionPoint.zig").containers_feature);
    try registry.registerExtensionFeature(@import("api/browser/viewsExtensionPoint.zig").views_feature);
    try registry.registerExtensionFeature(@import("contrib/localization/common/localization.contribution.zig").localizations_feature);
    try registry.registerExtensionFeature(@import("contrib/authentication/browser/authentication.contribution.zig").authentication_feature);
    try registry.registerExtensionFeature(@import("contrib/notebook/browser/notebookExtensionPoint.zig").notebooks_feature);
    try registry.registerExtensionFeature(@import("contrib/notebook/browser/notebookExtensionPoint.zig").renderers_feature);
    try registry.registerExtensionFeature(@import("services/extensions/common/abstractExtensionService.zig").activation_events_feature);
    try registry.registerExtensionFeature(@import("services/extensions/common/extensionsProposedApi.zig").proposals_feature);
}

// Native defaults still supplied as JSON fragments. Keep their application
// order alongside the typed workbench configuration contributions.
pub const configuration_defaults: []const []const u8 = &.{
    @import("contrib/search/common/searchConfiguration.zig").defaults_json,
    @import("contrib/terminal/browser/terminalWindowController.zig").defaults_json,
    @import("services/themes/common/themeConfiguration.zig").defaults_json,
    @import("browser/workbenchConfiguration.zig").defaults_json,
    @import("contrib/accessibility/browser/accessibilityConfiguration.zig").defaults_json,
};

pub fn registerConfigurations(registry: *@import("../platform/configuration/common/configurationRegistry.zig").ConfigurationRegistry) !void {
    try registry.registerConfiguration("multiDiffEditor", &@import("contrib/multiDiffEditor/common/multiDiffEditor.zig").properties);
    try editor_all.registerConfigurations(registry);
    try registry.registerConfiguration("files", &@import("contrib/bulkEdit/browser/bulkEditService.zig").properties);
    try registry.registerConfiguration("extensions", &@import("contrib/extensions/browser/extensions.contribution.zig").properties);
    try registry.registerConfiguration("problems", &@import("contrib/markers/browser/markers.contribution.zig").properties);
    try registry.registerConfiguration("workbench", &@import("browser/workbenchConfiguration.zig").layout_properties);
    try registry.registerConfiguration("workbench", &@import("browser/workbenchConfiguration.zig").editor_layout_properties);
    try registry.registerConfiguration("breadcrumbs", &@import("browser/parts/editor/breadcrumbs.zig").properties);
    try registry.registerConfiguration("terminal", &@import("contrib/terminal/common/terminalConfiguration.zig").properties);
    try registry.registerConfiguration("files", &@import("contrib/files/browser/files.contribution.zig").properties);
    try registry.registerConfiguration("explorer", &@import("contrib/files/browser/files.contribution.zig").explorer_properties);
    try registry.registerConfiguration("search", &@import("contrib/search/browser/search.contribution.zig").properties);
    try registry.registerConfiguration("output", &@import("contrib/output/browser/output.contribution.zig").properties);
    try registry.registerConfiguration("scm", &@import("contrib/scm/browser/scm.contribution.zig").properties);
    try registry.registerConfiguration("git", &@import("contrib/scm/browser/scm.contribution.zig").git_properties);
    try registry.registerConfiguration("workbench", &@import("browser/workbenchConfiguration.zig").settings_editor_properties);
    try registry.registerConfiguration("workbench", &@import("services/editor/common/editorResolverService.zig").properties);
    try registry.registerConfiguration("task", &@import("contrib/tasks/browser/task.contribution.zig").properties);
    try zen_mode_contribution.registerZenModeConfiguration(registry);
}

pub fn registerConfigurationMigrations(registry: *@import("common/configuration.zig").ConfigurationMigrationRegistry) !void {
    try registry.registerConfigurationMigrations(&@import("contrib/codeEditor/browser/diffEditorHelper.zig").configuration_migrations);
}

/// Workbench diff editor contribution registration, assembled once and
/// instantiated by every normal/restored diff widget at its pane boundary.
const diff_editor_contributions = [_]@import("../editor/browser/editorExtensions.zig").DiffEditorContributionRegistration{
    @import("contrib/codeEditor/browser/diffEditorHelper.zig").DiffEditorHelperContribution.registration,
    @import("contrib/codeEditor/browser/toggleWordWrap.zig").DiffToggleWordWrapController.registration,
};

const Editor = @import("../editor/browser/widget/codeEditor/codeEditorWidgetTerminal.zig").Editor;

pub fn installEditorContributions(editor: *Editor) !void {
    try editor_all.installContributions(editor);
    try editor.registerEditorContribution(@import("contrib/codeEditor/browser/toggleWordWrap.zig").ToggleWordWrapController, .eager);
    try editor.registerEditorContribution(@import("contrib/preferences/browser/preferences.contribution.zig").SettingsEditorContribution, .after_first_render);
    try editor.registerEditorContribution(@import("contrib/scm/browser/quickDiffWidget.zig").QuickDiffEditorController, .after_first_render);
}

pub const diff_editor_registry = @import("../editor/browser/widget/diffEditor/diffEditorWidget.zig").DiffEditorWidget.ContributionRegistry{
    .registrations = &diff_editor_contributions,
    .attach_breadcrumbs = editor_all.attachDiffBreadcrumbs,
};

pub fn registerViewContainers(registry: *@import("common/views.zig").ViewContainersRegistry, keys: @import("../platform/contextkey/common/contextkey.zig").IContextKeyService, icons: *@import("../platform/theme/common/iconRegistry.zig").IconRegistry) !void {
    try @import("contrib/files/browser/explorerViewlet.zig").registerViewContainer(registry, keys);
    try @import("contrib/search/browser/search.contribution.zig").registerViewContainer(registry, keys);
    try @import("contrib/scm/browser/scm.contribution.zig").registerViewContainer(registry, keys);
    try @import("contrib/markers/browser/markers.contribution.zig").registerViewContainer(registry);
    try @import("contrib/output/browser/output.contribution.zig").registerViewContainer(registry);
    try @import("contrib/debug/browser/debug.contribution.zig").registerViewContainer(registry);
    try @import("contrib/terminal/browser/terminal.contribution.zig").registerViewContainer(registry);
    try @import("contrib/extensions/browser/extensions.contribution.zig").registerViewContainer(registry);
    try @import("contrib/bulkEdit/browser/preview/bulkEdit.contribution.zig").registerViewContainer(registry, icons);
    try @import("contrib/testing/browser/testing.contribution.zig").registerViewContainer(registry);
}

pub fn registerViews(registry: *@import("common/views.zig").ViewsRegistry, owners: struct {
    explorer: *@import("contrib/files/browser/explorerViewlet.zig").ExplorerViewPaneContainer,
    outline: *@import("contrib/outline/browser/outlinePane.zig").OutlineView,
    scm: *SCMContribution,
}) !void {
    try @import("contrib/files/browser/explorerViewlet.zig").registerViews(registry, owners.explorer);
    try @import("contrib/outline/browser/outline.contribution.zig").registerViews(registry, owners.outline);
    try @import("contrib/search/browser/search.contribution.zig").registerViews(registry);
    try @import("contrib/scm/browser/scm.contribution.zig").registerViews(registry, owners.scm);
    try @import("contrib/markers/browser/markers.contribution.zig").registerViews(registry);
    try @import("contrib/output/browser/output.contribution.zig").registerViews(registry);
    try @import("contrib/debug/browser/debug.contribution.zig").registerViews(registry);
    try @import("contrib/terminal/browser/terminal.contribution.zig").registerViews(registry);
    try @import("contrib/bulkEdit/browser/preview/bulkEdit.contribution.zig").registerViews(registry);
    try @import("contrib/extensions/browser/extensions.contribution.zig").registerViews(registry);
    try @import("contrib/testing/browser/testing.contribution.zig").registerViews(registry);
}

pub fn registerMenus(menus: *MenuRegistry) !void {
    try @import("contrib/codeEditor/browser/toggleWordWrap.zig").registerMenus(menus);
    try @import("contrib/scm/browser/scmViewPane.zig").registerMenus(menus);
    try @import("contrib/scm/browser/scmHistoryViewPane.zig").registerMenus(menus);
    try @import("contrib/outline/browser/outlineActions.zig").registerMenus(menus);
    try @import("contrib/multiDiffEditor/browser/actions.zig").registerMenus(menus);
    try @import("contrib/webview/browser/webview.contribution.zig").registerMenus(menus);
}

const Action2 = @import("../platform/actions/common/actions.zig").Action2;
const CommandRegistry = @import("browser/commands.zig").CommandRegistry;
const InstantiationService = @import("../platform/instantiation/common/instantiationService.zig").InstantiationService;
const quick_access_mod = @import("contrib/quickaccess/browser/quickAccess.zig");
const terminal_actions = @import("contrib/terminal/browser/terminalActions.zig");
const scm_contribution = @import("contrib/scm/browser/scm.contribution.zig");
const scm_view_mod = @import("contrib/scm/browser/scmViewPane.zig");
const scm_history_view_mod = @import("contrib/scm/browser/scmHistoryViewPane.zig");
const markers_contribution = @import("contrib/markers/browser/markers.contribution.zig");
const zen_mode_contribution = @import("browser/workbench.zenMode.contribution.zig");
const activity_bar_mod = @import("browser/parts/activitybar/activitybarPart.zig");
const media_actions = @import("contrib/mediaPreview/browser/mediaPreviewActions.zig");

/// Explicit Zig registration replaces the side-effect imports of the
/// upstream common main and editor.all.ts. The native window supplies the
/// bound contribution instances, not a service locator or command table.
/// Built-in extension action descriptors retain their existing palette order.
pub const ActionContributions = struct {
    editor_status: *@import("browser/parts/editor/editorStatus.zig").EditorStatus,
    groups: *@import("browser/parts/editor/editorActions.zig").GroupActions,
    breadcrumbs: *@import("browser/parts/editor/breadcrumbsControl.zig").BreadcrumbsControlCollection,
    search_editor: *@import("contrib/searchEditor/browser/searchEditor.contribution.zig").SearchEditorFactory,
    github_publish: Action2,
    simple_browser: []const Action2,
    git_repository: []const Action2,
    git_remote: []const Action2,
    git_resources: []const Action2,
    markdown: []const Action2,
    themes: []const Action2,
};

pub fn registerActions(commands: *CommandRegistry, instantiation: *InstantiationService, contributions: ActionContributions) !void {
    const panel_actions = @import("browser/parts/panel/panelActions.zig");
    try commands.registerAction(instantiation, @import("contrib/commands/common/commands.contribution.zig").run_commands);
    try commands.registerAction(instantiation, quick_access_mod.quick_open_action);
    for (@import("contrib/webviewPanel/browser/webviewCommands.zig").actions) |action| try commands.registerAction(instantiation, action);
    for (@import("contrib/mergeEditor/browser/commands/commands.zig").editor_actions) |action| try commands.registerAction(instantiation, action);
    const testing = @import("contrib/testing/browser/testing.contribution.zig");
    try testing.registerCommands(&commands.platform, instantiation);
    const test_actions = @import("contrib/testing/browser/testExplorerActions.zig");
    try test_actions.registerMenus(&commands.menus);
    for (test_actions.registrations) |action| try commands.registerAction(instantiation, action);
    for (testing.view_actions) |action| try commands.registerAction(instantiation, action);
    try commands.registerAction(instantiation, @import("contrib/quickaccess/browser/commandsQuickAccess.zig").ShowAllCommandsAction.descriptor);
    for (contributions.editor_status.actionDescriptors()) |action| try commands.registerAction(instantiation, action);
    for (@import("contrib/files/browser/fileCommands.zig").editor_actions) |action| try commands.registerAction(instantiation, action);
    for (@import("contrib/files/browser/fileCommands.zig").explorer_actions) |action| try commands.registerAction(instantiation, action);
    try commands.registerAction(instantiation, @import("contrib/files/browser/fileActions.zig").focus_files_explorer);
    try commands.registerAction(instantiation, @import("contrib/files/browser/fileActions.zig").show_active_file_in_explorer);
    for (@import("contrib/files/browser/fileActions.zig").file_actions) |action| try commands.registerAction(instantiation, action);
    for (@import("contrib/files/browser/fileActions.zig").explorer_command_actions) |action| try commands.registerAction(instantiation, action);
    try @import("contrib/files/browser/fileActions.zig").registerExplorerMenus(&commands.menus);
    try @import("contrib/files/browser/fileActions.zig").registerExplorerKeybindings(&commands.bindings);
    try commands.registerAction(instantiation, @import("contrib/files/browser/fileCommands.zig").new_untitled);
    try commands.registerAction(instantiation, @import("contrib/files/browser/fileCommands.zig").compare_saved);
    for (@import("browser/actions/workspaceActions.zig").descriptors) |action| try commands.registerAction(instantiation, action);
    try commands.registerAction(instantiation, @import("browser/actions/windowActions.zig").open_recent);
    try commands.registerAction(instantiation, @import("browser/actions/windowActions.zig").reload_window);
    try commands.registerAction(instantiation, @import("browser/parts/editor/editorActions.zig").clearRecentFilesAction(&commands.allocator));
    for (@import("browser/actions/listCommands.zig").list_actions) |action| try commands.registerAction(instantiation, action);
    try commands.registerAction(instantiation, contributions.github_publish);
    for (contributions.simple_browser) |action| try commands.registerAction(instantiation, action);
    for (@import("contrib/preferences/browser/preferences.contribution.zig").preferences_actions) |action| try commands.registerAction(instantiation, action);
    for (contributions.themes) |action| try commands.registerAction(instantiation, action);
    try @import("browser/parts/editor/editorTabsControl.zig").registerEditorTitleContext(&commands.menus);
    try @import("contrib/terminal/browser/terminalActions.zig").registerEditorTitleContext(&commands.menus);
    for (contributions.groups.closeAndReopenActions()) |action| try commands.registerAction(instantiation, action);
    for (contributions.breadcrumbs.focusActions()) |action| try commands.registerAction(instantiation, action);
    try commands.registerAction(instantiation, @import("browser/parts/editor/breadcrumbsControl.zig").toggle_action);
    const outline_actions = @import("contrib/outline/browser/outlineActions.zig");
    try commands.registerAction(instantiation, outline_actions.focus_action);
    try commands.registerAction(instantiation, outline_actions.more_actions);
    for (outline_actions.outline_actions) |action| try commands.registerAction(instantiation, action);
    for (contributions.groups.splitActions()) |action| try commands.registerAction(instantiation, action);
    for (@import("browser/parts/editor/editorActions.zig").focus_group_actions) |action| try commands.registerAction(instantiation, action);
    const editor_actions = @import("browser/parts/editor/editorActions.zig");
    for (editor_actions.new_group_actions) |action| try commands.registerAction(instantiation, action);
    for (contributions.groups.joinActions()) |action| try commands.registerAction(instantiation, action);
    for (editor_actions.move_group_actions) |action| try commands.registerAction(instantiation, action);
    for (contributions.groups.transferActions()) |action| try commands.registerAction(instantiation, action);
    for (@import("browser/actions/navigationActions.zig").navigation_actions) |action| try commands.registerAction(instantiation, action);
    try commands.registerAction(instantiation, editor_actions.navigate_between_groups_action);
    try commands.registerAction(instantiation, editor_actions.reset_group_sizes_action);
    for (@import("browser/actions/layoutActions.zig").resize_actions) |action| try commands.registerAction(instantiation, action);
    try commands.registerAction(instantiation, editor_actions.maximize_editor_action);
    try commands.registerAction(instantiation, panel_actions.close_panel_action);
    try commands.registerAction(instantiation, panel_actions.toggle_maximized_panel_action);
    for (panel_actions.positioning_actions) |action| try commands.registerAction(instantiation, action);
    const editor_commands = @import("browser/parts/editor/editorCommands.zig");
    try editor_commands.registerApiEditorCommands(&commands.platform, instantiation);
    try editor_commands.registerEditorGroupCommands(&commands.platform, contributions.groups);
    try editor_commands.registerReopenEditorWith(&commands.platform, instantiation);
    for (editor_commands.modalEditorCommands(contributions.groups)) |action| try commands.registerAction(instantiation, action);
    for (contributions.groups.closeEditorsActions()) |action| try commands.registerAction(instantiation, action);
    for (contributions.groups.tabActions()) |action| try commands.registerAction(instantiation, action);
    try commands.registerAction(instantiation, contributions.groups.unlockGroupAction());
    try commands.registerAction(instantiation, contributions.groups.joinAllAction());
    for (contributions.groups.navigationActions()) |action| try commands.registerAction(instantiation, action);
    for (editor_actions.GroupActions.historyActions()) |action| try commands.registerAction(instantiation, action);
    try commands.registerAction(instantiation, terminal_actions.editor_action);
    try commands.registerAction(instantiation, @import("contrib/files/browser/explorerViewlet.zig").show_explorer_action);
    try commands.registerAction(instantiation, scm_contribution.show_scm_action);
    try commands.registerAction(instantiation, @import("services/extensions/electron-browser/nativeExtensionService.zig").restart_extension_host);
    for (@import("contrib/extensions/browser/extensions.contribution.zig").actions) |action| try commands.registerAction(instantiation, action);
    try @import("browser/parts/views/viewFilter.zig").registerFilterMenu(&commands.menus);
    for (markers_contribution.view_actions) |action| try commands.registerAction(instantiation, action);
    for (@import("contrib/output/browser/output.contribution.zig").view_actions) |action| try commands.registerAction(instantiation, action);
    for (@import("contrib/debug/browser/debug.contribution.zig").view_actions) |action| try commands.registerAction(instantiation, action);
    try commands.registerAction(instantiation, panel_actions.toggle_panel_action);
    try panel_actions.registerPanelTitle(&commands.menus);
    try commands.registerAction(instantiation, zen_mode_contribution.toggle_action);
    try commands.registerAction(instantiation, zen_mode_contribution.exit_action);
    try commands.registerAction(instantiation, @import("browser/actions/layoutActions.zig").toggle_centered_layout_action);
    for (@import("browser/actions/layoutActions.zig").appearance_actions) |action| try commands.registerAction(instantiation, action);
    for (@import("browser/actions/layoutActions.zig").zen_tabs_actions) |action| try commands.registerAction(instantiation, action);
    for (panel_actions.focus_and_switch_actions) |action| try commands.registerAction(instantiation, action);
    for (contributions.git_repository) |action| try commands.registerAction(instantiation, action);
    try commands.registerAction(instantiation, scm_view_mod.changes_menu_action);
    try commands.registerAction(instantiation, scm_history_view_mod.graph_menu_action);
    try commands.registerAction(instantiation, scm_history_view_mod.view_changes_action);
    try commands.registerAction(instantiation, scm_contribution.show_menu_action);
    try commands.registerAction(instantiation, scm_contribution.set_active_provider_action);
    for (contributions.git_remote) |action| try commands.registerAction(instantiation, action);
    for (scm_contribution.view_actions) |action| try commands.registerAction(instantiation, action);
    for (contributions.git_resources) |action| try commands.registerAction(instantiation, action);
    const quick_diff_widget = @import("contrib/scm/browser/quickDiffWidget.zig");
    for (quick_diff_widget.editor_actions) |action| try commands.registerEditorAction(instantiation, action);
    for (quick_diff_widget.widget_actions) |action| try commands.registerAction(instantiation, action);
    try quick_diff_widget.registerGoMenu(&commands.menus);
    try @import("contrib/multiDiffEditor/browser/multiDiffEditor.contribution.zig").registerActions(commands, instantiation);
    for (@import("contrib/bulkEdit/browser/preview/bulkEdit.contribution.zig").view_actions) |action| try commands.registerAction(instantiation, action);
    for (@import("browser/parts/editor/diffEditorCommands.zig").diff_actions) |action| try commands.registerAction(instantiation, action);
    try editor_all.registerDiffEditorActions(commands.actionRegistrar(instantiation));
    try commands.registerEditorAction(instantiation, @import("contrib/codeEditor/browser/toggleWordWrap.zig").ToggleWordWrapAction.action);
    const whitespace = @import("contrib/codeEditor/browser/toggleRenderWhitespace.zig");
    for (whitespace.render_actions) |action| try commands.registerAction(instantiation, action);
    try whitespace.registerMenus(&commands.menus);
    try commands.registerAction(instantiation, @import("contrib/codeEditor/browser/toggleRenderControlCharacter.zig").action);
    const cursor_modifier = @import("contrib/codeEditor/browser/toggleMultiCursorModifier.zig");
    try commands.registerAction(instantiation, cursor_modifier.action);
    try commands.registerAction(instantiation, @import("contrib/codeEditor/browser/toggleColumnSelection.zig").action);
    try cursor_modifier.registerMenus(&commands.menus);
    for (@import("contrib/accessibility/browser/accessibleViewActions.zig").accessible_view_actions) |action| try commands.registerAction(instantiation, action);
    try @import("browser/parts/editor/editor.contribution.zig").registerDiffEditorTitle(&commands.menus);
    try commands.registerAction(instantiation, @import("browser/actions/layoutActions.zig").toggle_sidebar_visibility_action);
    for (@import("browser/parts/sidebar/sidebarActions.zig").sidebar_actions) |action| try commands.registerAction(instantiation, action);
    for (activity_bar_mod.switch_sidebar_actions) |action| try commands.registerAction(instantiation, action);
    const statusbar_actions = @import("browser/parts/statusbar/statusbarActions.zig");
    try commands.registerAction(instantiation, statusbar_actions.focus_statusbar_action);
    for (statusbar_actions.navigation_actions) |action| try commands.registerAction(instantiation, action);
    for (terminal_actions.terminal_actions) |action| try commands.registerAction(instantiation, action);
    for (contributions.markdown) |action| try commands.registerEditorAction(instantiation, action);
    for (media_actions.scroll_actions) |action| try commands.registerAction(instantiation, action);
    for (media_actions.zoom_actions) |action| try commands.registerAction(instantiation, action);
    for (media_actions.svg_actions) |action| try commands.registerAction(instantiation, action);
    try commands.registerEditorAction(instantiation, media_actions.open_in_text_action);
    const search_contribution = @import("contrib/search/browser/search.contribution.zig");
    for (search_contribution.search_actions) |action| try commands.registerAction(instantiation, action);
    for (contributions.search_editor.actionDescriptors()) |action| try commands.registerAction(instantiation, action);
    for (search_contribution.result_actions) |action| try commands.registerAction(instantiation, action);
    try editor_all.registerActions(commands.actionRegistrar(instantiation));
    try editor_all.registerInlineCompletionKeybindings(&commands.bindings);
    try editor_all.registerShortcutKeybindings(&commands.bindings);
}

/// The editor navigation actions come after the built-in extensions have
/// registered their own commands, preserving the terminal palette order.
pub fn registerEditorNavigationActions(commands: *CommandRegistry, instantiation: *InstantiationService, navigation: *editor_all.SymbolNavigationActionHost, quick_access: *@import("contrib/codeEditor/browser/quickaccess/gotoSymbolQuickAccess.zig").GotoSymbolQuickAccessProvider) !void {
    try editor_all.registerSymbolNavigationActions(commands.actionRegistrar(instantiation), navigation);
    try commands.registerEditorAction(instantiation, quick_access.actionDescriptor());
    try editor_all.registerPostExtensionEditorActions(commands.actionRegistrar(instantiation));
}

pub fn registerPortActions(commands: *CommandRegistry, instantiation: *InstantiationService, view: *@import("contrib/remote/browser/tunnelView.zig").TunnelView) !void {
    for (view.actions()) |action| try commands.registerAction(instantiation, action);
}
