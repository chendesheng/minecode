# Settings (configuration) UI port plan

**Status:** P0-P9 terminal slice implemented; deferred browser-only details are listed below.
**Date:** 2026-12-02
**Upstream:** VS Code 1.147.0, `vscode/` pinned at
`e31c2e52f563620846caab877103f630ea361b9c`

This document plans the port of VS Code's Settings editor: the GUI opened by
`workbench.action.openSettings` (`Ctrl+,`), its search, table of contents,
setting rows and widgets, the preference services behind them, and the
configuration-editing path that persists an edit. It covers the editor pane and
the JSON settings entry points that share the same services; it does not cover
the keybindings editor, which is a separate UI contribution.

Upstream paths are relative to `vscode/src/vs/` unless they start with
`vscode/`. Port paths are relative to the repository root.

**Pane update (2026-12-06)**

The terminal pane has separate category and result trees, a single search
caret, non-collapsible group headings, wrapped setting descriptions and
target tabs. Enum, array, scalar-object and pattern edits stay in the list.
Selecting a category preserves its siblings and search counts. The catalog
covers registered Minecode settings and contributed extension settings.
Multiline input, object-property dropdowns and browser list drag-and-drop
remain open.

**Earlier implementation status (2026-12-03):** the vertical slice is implemented and
the full `zig build test --summary all` suite is green. P0 (schema metadata,
ordered registry, `inspect`/`keys` on the interface, extension-point metadata),
P1 (JSONC-preserving configuration editing), P2's catalog/layout/tree models
(including upstream title/id/extension grouping), P3 (local `SettingMatches`
search), P4 (`SettingsEditor2Input`, `EditorPaneRegistry`/
`EditorPaneDescriptor`, cached preferences service, generic `openEditorInput`,
`Ctrl+,`/`openSettings` commands), and P5/P6's terminal pane (search, TOC,
group/setting rows, user/workspace/folder targets, bool/enum/number/string
edits, row actions, 200 ms debounce) are covered by the workbench tests. P7
adds indicators, a modal array list editor, a flat-object key/value editor
(exclude/include maps use pattern wording), `@` completion and the header
filter menu. P8 adds `smartSnippetInserter.zig`, a registry-generated JSON
schema for settings files, `preferencesValidation.zig` before writes,
default-settings JSONC rendering, the read-only default-settings view, and
cursor-key navigation from `settings.json`; the split editor is a read-only
terminal view rather than a web side-by-side editor. A curated
workbench/editor/terminal/search/SCM/files catalog (including side-bar, panel
and tree settings), the activity-bar gear's
manage menu and the row context menu also landed.

**Deferred terminal adaptations** (implemented substitute in parentheses):

- Clickable JSON cogs and unsupported-setting code actions. (Gutter cog/warning markers,
  the `workbench.action.openSettingsFromJson` cursor command, cursor-key
  navigation.)
- The side-by-side split default-settings editor and the
  `vscode://schemas/settings/default` filesystem provider.
  (`workbench.action.openDefaultSettings` renders the same generated JSONC in a
  read-only scrolling view; the registry-generated inline schema validates
  settings.json.)
- `ui.TextArea` multiline rows. (No registered setting currently uses
  `editPresentation: multilineText`; multiline values fall back to inline JSON.)
- The full upstream settings catalog and the AI/sandbox/profile-specific
  preference test suites. (Every setting the terminal workbench evaluates is
  registered with metadata; extension-contributed metadata is preserved.)
- Deeper pixel-level exclude/include visuals and drag/drop in list widgets.
  (Pattern wording, boolean toggles and keyboard add/remove are ported.)

The scope boxes in §2.3 and the milestones in §11 describe the upstream
contracts behind these adaptations.

## 1. Goal

Open a **Settings** tab in the terminal workbench, find a setting by typing,
inspect its effective value and scope, and change it with the keyboard or the
pointer. The edit must persist to the right settings file, preserve that file's
comments and formatting, and be reflected in the open tab and in every service
that consumes the configuration.

Success means all of the following work in a built workbench:

- `Ctrl+,` (and **Preferences: Open Settings (UI)**) opens one Settings tab;
  opening it again activates the existing tab.
- The TOC lists the upstream categories and the **Commonly Used** section;
  selecting a category filters the tree to it.
- Typing `font size` filters within the upstream 200 ms debounce, shows a
  result count, and renders matching settings with their descriptions.
- `@modified`, `@tag:`, `@id:`, `@lang:` and `@ext:` filters behave like
  upstream's local search provider.
- A boolean, enum, number, string, string-array and object setting can be
  edited from the row; the row shows `Modified` and the TOC count updates.
- The user/workspace/folder target selector writes to the corresponding
  `settings.json`, including a multi-root folder target and `[language]`
  overrides. The JSONC file keeps comments, key order and indentation.
- Reopening the tab restores the query and target; closing it and shutting down
  does not lose a started edit.
- The existing **Open User Settings (JSON)** command and its tests keep working.

## 2. Scope

### 2.1 What the port already has

- Platform configuration models, the registry, JSONC-tolerant reads, language
  overrides, workspace/folder/user scopes, the settings watcher and an
  asynchronous write queue (see §3.2).
- `updateValue` and `updateResourceValue` are implemented on the workbench
  service, contrary to `docs/design.md` and `docs/terminal-ui.md`.
- A `ui` DOM/layout/paint library with `InputBox`, `Select`, `ScrollView`, a
  virtualized DOM row host, context menus and dialogs.
- A workbench with editor groups, tabs, non-text panes, actions, menus,
  keybindings, context keys, notifications, storage and a command palette.

### 2.2 In scope

| Area | Included |
| --- | --- |
| Pane | `SettingsEditor2`, `SettingsEditor2Input`, editor factory serializer, singleton/dedupe, state restore |
| Services | `IPreferencesService` settings methods, `PreferencesSearchService` local provider, `ConfigurationEditing` |
| Models | `ISetting`/`ISettingsGroup`, `DefaultSettings`, `Settings2EditorModel`, `SettingsTreeModel`, `SearchResultModel`, `parseQuery`, `TOCTreeModel`, `SettingsTreeSettingElement` inspection |
| Layout | `settingsLayout.zig` (`tocData`, commonly used, `resolveSettingsTree`) |
| View | TOC tree, settings tree, grouping, search header, result count, target selector, modified indicator, filter menu |
| Controls | bool toggle, enum select, text/number input, string/number array list, object key/value rows, include/exclude rows, complex-object "edit in JSON" fallback |
| Editing | user/workspace/folder targets, language overrides, reset, dirty-file handling, validation errors, JSONC-preserving writes |
| Entry points | `workbench.action.openSettings`, `openSettings2`, `openSettingsJson`, `openGlobalSettings`, `openWorkspaceSettings`, `openFolderSettings`, their JSON variants, `settings.switchToJSON`, gear/global activity menu, `Ctrl+,` |
| JSON editor | cog action menu, `#setting#` links, "edit in settings.json" glyph, unsupported-setting markers, smart snippet insertion, split default-settings editor (last milestone) |

### 2.3 Explicitly out of scope

These upstream surfaces require services or product infrastructure the terminal
workbench deliberately does not have. They must not be faked:

- Settings sync (`SyncControls`, "Last synced" label, sync-ignored indicator,
  **Sync This Setting**).
- Profiles (`IUserDataProfileService`, **Apply Setting to All Profiles**), the
  application target and remote settings.
- Workspace trust (`IWorkspaceTrustManagementService`), managed/policy settings
  and `IManagedSettingsPresentationService`, `@hasPolicy`, `@expassigned`.
- Natural-language remote search, TF-IDF ranking, embeddings and AI search
  (`@ai`, AI toggle, chat entitlement). The provider interfaces remain so a
  later port can add them without reshaping the pane.
- Recommended-extension toggles (`SettingsExtensionToggleRenderer`) and the
  "new extensions" tree node.
- The keybindings editor and its model.
- The legacy `PreferencesEditor` tabbed wrapper: at this pin nothing registers
  a preferences editor pane, so upstream's wrapper renders an empty body. It is
  dead surface and is not ported.
- Telemetry, ARIA announcements, hover tooltips, codicons and drag-and-drop
  reordering. Browser-only markdown/HTML behavior is replaced by the existing
  terminal markdown renderer (see §7.6).

If a later change wants any of these, it must port the owning service first and
add a new milestone to this plan.

## 3. Current state

### 3.1 Upstream architecture

The settings UI is one editor pane over three model layers and two services:

```text
workbench.action.openSettings("query")
  -> IPreferencesService.openSettings(options)
       -> SettingsEditor2Input            (cached singleton, typeId workbench.input.settings2)
            holds Settings2EditorModel    (DefaultSettings groups from IConfigurationRegistry)
       -> EditorPaneRegistry.getEditorPane(input) -> SettingsEditor2 pane
            header: search InputBox, result count, target selector, filter menu
            body:   SplitView(TOCTree, SettingsTree)
                      TOCTreeModel
                      SettingsTreeModel | SearchResultModel
                        SettingsTreeGroupElement -> SettingsTreeSettingElement
                      SettingTreeRenderers -> settingsWidgets controls
  -> edit: IWorkbenchConfigurationService.updateValue(key, value, target, overrides)
       -> ConfigurationEditing -> JSONC setProperty + save
  -> change: onDidChangeConfiguration -> refresh affected elements / TOC counts
```

Key upstream facts:

- There are two registrations that matter: `SettingsEditor2` with
  `SettingsEditor2Input`, and `PreferencesEditor` with `PreferencesEditorInput`
  (`vscode/src/vs/workbench/contrib/preferences/browser/preferences.contribution.ts:74`
  and `:85`). `PreferencesEditor` is the legacy tabbed wrapper;
  `SettingsEditor2` is the pane `openSettings` uses.
- The settings list is not built from `defaultSettings.json` at runtime in this
  path: `DefaultSettings.getRegisteredGroups` merges
  `IConfigurationRegistry.getConfigurationProperties()` and the excluded
  properties (`vscode/src/vs/workbench/services/preferences/common/preferencesModels.ts:507`),
  then `parseProperties` (`:579`) and `parseSetting` (`:655`) map the schema to
  `ISetting`. The `defaultSettings` JSON content is used by the JSON-side
  models, not the GUI.
- Search is a service with a local provider and optional remote providers
  (`vscode/src/vs/workbench/contrib/preferences/browser/preferencesSearch.ts:27`).
  `SettingMatches` (`:136`) scores key/label/id/description/enum/value and
  returns ranges; the local provider filters `ISettingsEditorModel`.
- The tree is a `WorkbenchObjectTree` (`settingsTree.ts:2677`) with one
  renderer per value type and dynamic heights. The TOC is a second
  `WorkbenchObjectTree` (`tocTree.ts:207`).
- The edited value's display precedence and "modified in" list are computed in
  `SettingsTreeSettingElement.update`
  (`vscode/src/vs/workbench/contrib/preferences/browser/settingsTreeModels.ts:312`)
  from `inspectSetting` (`:759`).
- A setting change is debounced 200 ms for cheap controls and 1000 ms for text
  (`settingsEditor2.ts:125-128`), then written with
  `updateValue(key, value, target, overrides, { handleDirtyFile: 'save' })`
  (`settingsEditor2.ts:1307`, `:1326`).

### 3.2 Port status

| Layer | Port state | Evidence |
| --- | --- | --- |
| Configuration models/registry | Ported subset | `src/vs/platform/configuration/common/configurationModels.zig`, `configurationRegistry.zig` |
| Schema metadata | **Partial: descriptions, order, enum labels dropped** | `configurationRegistry.zig:31-71` keeps only defaults/type/enums/tags/scope/restricted/policy |
| Built-in schema catalog | **~32 properties** | `src/vs/workbench/workbench.common.main.zig:43-52`, `editorConfigurationSchema.zig:10-27`, `themeConfiguration.zig:64-120` |
| Extension-contributed schema | Defaults preserved, **UI metadata dropped** | `src/vs/workbench/api/common/configurationExtensionPoint.zig:55-100` reads only type/default/scope/included/restricted; header notes the Settings editor projection is unported |
| Workbench configuration service | Reads all scopes, `inspect`, `updateValue` (user only), `updateResourceValue` (workspace/folder/language), watcher, serialized updates | `src/vs/workbench/services/configuration/browser/configurationService.zig:595`, `:652`, `:671`, `:722`, `:1139` |
| `IConfigurationService` interface | **No `inspect`, no per-scope `IInspectValue`** | `src/vs/platform/configuration/common/configuration.zig:100-166` |
| Settings writes | Whole-file JSON re-serialize; comments/formatting lost | `configurationService.zig:722-758` |
| JSONC edit primitives | Ported and unused for settings | `src/vs/workbench/services/language/common/jsonLanguageService/jsonc-parser/src/main.zig:303-318` |
| `ConfigurationEditing` | **Missing** (no error codes, target validation, dirty-file handling) | upstream `services/configuration/common/configurationEditing.ts` (668 lines) |
| `IPreferencesService` | 2 of ~18 methods | `src/vs/workbench/services/preferences/common/preferences.zig:8-19` |
| Preferences models/search | Missing | no `preferencesModels.zig` / `preferencesSearch.zig` |
| Settings UI | Missing | `src/vs/workbench/contrib/preferences/browser/preferences.contribution.zig` is 20 lines |
| Editor pane contract | **Missing: `Tab` has hardcoded pane slots** | `src/vs/workbench/browser/parts/editor/editorPane.zig:200-253`, `editorPanes.zig:1-17`, `editorFactory.zig` header |
| Generic `openEditorInput(input)` | Missing | `services/editor/browser/editorService.zig:1319` (`openExtension`) is the recipe |
| Tree/list + DOM rows | Available, no shared abstraction | `src/vs/base/browser/ui/tree/abstractTree.zig:24`, `ui/src/widgets/list_view_dom.zig:51`, Explorer loop `explorerView.zig:762` |
| Form controls | `InputBox`, `Select`, context menu, dialog; **no checkbox/action bar/textarea** | `ui/src/widgets/inputbox.zig:47`, `select.zig:65`, `ui/src/dom/dom.zig:42` |
| CSS/theme | Infrastructure ready; settings sheets missing | `docs/css.md:131-165` (last block `0x01e0`), `themeColors.zig:18` |
| Storage/debounce | Profile/workspace storage and `DeadlineTimer` available | `storage.zig:58`, `deadlineTimer.zig:10` |

### 3.3 Why this is not just a widget port

Three facts shape the plan:

1. **A GUI can only show settings the registry knows.** About 32 built-in
   properties are registered against more than a hundred dotted setting keys
   read by production code. Extension-contributed settings are registered, but
   their descriptions are dropped at the extension point. Building the pane
   first would produce a mostly empty list with blank descriptions.
2. **The current write path is destructive.** It parses the settings file and
   writes the whole JSON tree back with `std.json.Stringify`, discarding
   comments and formatting and rewriting every key. A UI that writes on every
   toggle makes that unacceptable.
3. **`Tab` is the pane.** There is no pane registry, and every custom pane adds
   a field plus branches across `createPane`, `mount`, `paint`, `layoutCells`,
   `focus`, `pointerAt` and `deinit`. Adding another settings-only field would
   extend the pattern the porting rules call debt.

The plan therefore starts with metadata and the editing path, then builds the
models, and only then the pane and view.

## 4. Target architecture

### 4.1 Layers and ownership

The port keeps the upstream layer boundaries:

| Layer | Owner | Terminal form |
| --- | --- | --- |
| Schema | `platform/configuration/common/configurationRegistry.zig` | Schema node + property records with UI metadata |
| Settings catalog | `services/preferences/common/preferencesModels.zig` | `DefaultSettings`, `Settings2EditorModel`, `ISetting` groups |
| Settings tree model | `contrib/preferences/browser/settingsTreeModels.zig` | `SettingsTreeModel`, `SearchResultModel`, element inspection, filters |
| Layout | `contrib/preferences/browser/settingsLayout.zig` | `tocData`, commonly used, `resolveSettingsTree` |
| Search | `contrib/preferences/browser/preferencesSearch.zig` | `PreferencesSearchService`, `LocalSearchProvider`, `SettingMatches` |
| Pane | `contrib/preferences/browser/settingsEditor2.zig` | Settings editor pane and state machine |
| View | `settingsTree.zig`, `tocTree.zig`, `settingsWidgets.zig`, `preferencesWidgets.zig` | `ui` nodes and cell rows, one renderer per value type |
| Write | `services/configuration/common/configurationEditing.zig` + `base/common/jsonEdit.zig` | JSONC edit, validation, queue, error codes |
| Host | `services/preferences/browser/preferencesService.zig` | `openSettings`, target URIs, cached input/model |
| Integration | `src/tui/` | Command registration, pane mounting, focus/input routing |

No feature policy is added to `src/tui/` or to the workbench composition root.
The pane resolves the services it uses at construction, like the other panes.

### 4.2 Open and set-input flow

1. `workbench.action.openSettings` calls
   `IPreferencesService.openSettings(options)`.
2. The service chooses GUI or JSON from `workbench.settings.editor` (upstream
   default `ui`; the explicit JSON commands and paths keep their current
   behavior), detects a setting-id query and turns it into `revealSetting`, and caches one
   `SettingsEditor2Input` per window (upstream `createOrGetCachedSettingsEditor2Input`,
   `preferencesService.ts:126`).
3. The input builds `Settings2EditorModel` from `DefaultSettings` over the
   registry. `EditorInput.type_id` is `workbench.input.settings2`; the resource
   string is `vscode-settings://settingseditor` for memento identity.
4. `IEditorService.openEditorInput(input)` (new generic entry) dedupes through
   `EditorInput.matches` and the group model. A new tab is created through the
   **pane registry**, not a hardcoded `Tab` branch.
5. `Tab` receives the pane handle; `setInput`, `layout`, `focus` and the
   active/inactive transition are forwarded to it. The placeholder
   `Editor`/`View` that every non-text tab carries stays only to satisfy the
   tab contract until the pane refactor removes it.
6. `setOptions` applies `{query, target, focusSearch, revealSetting}` on every
   open, including when the tab already exists; the pane updates its query and
   target without recreating the model (upstream `editorPanes.doSetInput`
   calls `setOptions` for a matching input).

### 4.3 Search flow

- The search box is a `ui.InputBox` in the header, with a 200 ms
  `DeadlineTimer` debounce (upstream `SEARCH_DEBOUNCE`).
- `parseQuery` splits free text and filters (`@modified`, `@id:`, `@tag:`,
  `@lang:`, `@ext:`, `@feature:`) into `ISettingsEditorViewState`.
- `LocalSearchProvider` + `SettingMatches` score the current group list and
  produce `ISearchResult` groups. A filter-only query (for example `@modified`)
  uses the synthetic `SearchResultModel` path (`createFilterModel`).
- Results render through `SettingsTree.filter` and update the TOC counts; the
  TOC behavior follows `workbench.settings.settingsSearchTocBehavior`
  (`hide`/`filter`), registered with the other settings-UI settings.
- Search history is stored per profile (`settingsEditor2.searchHistory`, max 50)
  through `IStorageService`; Up/Down in an empty query walks it.

No polling: the input event triggers the debounce, the debounce callback runs
one search, and the result event updates the tree. A stale search is cancelled
through the request generation/cancellation handle, mirroring upstream's
`searchInProgress`.

### 4.4 Edit flow

1. A renderer emits `ISettingChangeEvent {key, value, type, manualReset, scope}`.
2. The pane selects the fast (200 ms) or slow (1000 ms) debounce from the value
   type; a pending update for a different key is flushed immediately
   (`settingsEditor2.ts:1307`).
3. `updateChangedSetting` builds
   `Overrides { resource, override_identifier }` from the current target and
   language filter, converts "value equals default" to a reset unless the
   setting is workspace-scoped or language-overridden, then calls
   `requestUpdateResourceValue` (the port's serialized queue).
4. `ConfigurationEditing` validates the target/scope (unknown key, application
   or machine setting in workspace, policy/restricted, dirty file), performs a
   JSONC `setProperty`/`removeProperty` edit, saves, and lets the configuration
   service apply the sources and fire `onDidChangeConfiguration`.
5. The pane rerenders the affected element, updates `@modified` and the TOC
   count. Errors surface through `INotificationService`; the row reverts to the
   inspected value.

### 4.5 Change and schema flows

- `onDidChangeConfiguration` with a non-default source refreshes only the
  affected keys (`updateElementsByKey`), not the whole tree. A source `DEFAULT`
  change is ignored to avoid reacting to the pane's own optimistic writes.
- A registry/schema change (`onDidChangeSchema`) rebuilds models after the
  upstream 500 ms delayer, preserving query and target.
- The settings watcher already reloads external file edits; the same change
  event refreshes the pane. No render-time scan is added.

### 4.6 Terminal view structure

```text
+ Settings ---------------------------------------------------------------+
| Search: [ font size                  ]  12 Settings Found   [User  v]   |
+------------------------+-----------------------------------------------+
| > Commonly Used     6  | [x] Editor: Font Size                         |
| v Editor           124 |     Controls the font size in pixels.        •  |
|   v Font            18 |     [ 14            ]                        |
|   - Cursor          22 |                                               |
| v Workbench          80 | [ ] Editor: Word Wrap                         |
| ...                    |     Controls how lines should wrap.          |
+------------------------+-----------------------------------------------+
```

The pane owns a `ui.Document` and paints through a body surface like
`ExtensionEditor` (`contrib/extensions/browser/extensionEditor.zig:601`). The
header is two cell rows (search/target, count) and the body is a horizontal
split: TOC on the left, tree on the right. At narrow widths the TOC is hidden
and the tree takes the full width (upstream `narrow-width` behavior).

## 5. Settings catalog and metadata

The GUI's content comes from the registry. This plan treats catalog coverage as
a first-class workstream, not an afterthought.

### 5.1 Schema shape

Extend `PropertySchema` and `Property` with the fields `DefaultSettings`
consumes (upstream `IConfigurationPropertySchema`,
`vscode/src/vs/platform/configuration/common/configurationRegistry.ts:225-290`):

- `title`, `description`, `markdown_description`
- `deprecation_message`, `markdown_deprecation_message`,
  `deprecation_message_severity`, `deprecation_message_show_in_settings`
- `keywords`, `order`
- `enum_item_labels`, `markdown_enum_descriptions` (in addition to the existing
  `enum_values`/`enum_descriptions`)
- `edit_presentation` (`singleline` / `multiline`)
- `unique_items`, `items` (array item schema)
- `properties`, `pattern_properties`, `additional_properties`,
  `property_names` (enough to classify object settings and build suggestions)
- `ignore_sync`, `disallow_sync_ignore`

Registration metadata is separate from the JSON schema: the owning section
(`id`, `title`, `order`) and the contributing extension (`source` /
`extension_info` with id and display name) are stored on the registry record.
`category_label` and `is_language_tag_setting` are derived when the setting is
parsed, not schema fields.

Also port the node shape (`id`, `title`, `order`) and keep properties in
registration order. `nodes` already preserves per-node key order; add an
ordered, allocation-free accessor for `DefaultSettings` instead of iterating the
`StringHashMap`. `registerConfiguration` keeps its current call sites; a new
`registerConfigurationNode` entry takes the upstream node shape and is used by
the extension point and the built-in contributions.

### 5.2 Extension contributions

`configurationExtensionPoint.zig` currently drops everything except defaults.
Copy `title`, `description`, `markdownDescription`, `enum`, `enumDescriptions`,
`enumItemLabels`, `markdownEnumDescriptions`, `keywords`, `tags`, `scope`,
`order`, `editPresentation`, deprecation fields, `restricted`, `included`,
`ignoreSync`, `disallowSyncIgnore` and the object/array shape, and set the
section/source metadata from the contributing extension id. This one change makes
built-in and user extension settings render with real labels and descriptions.

Respect upstream's schema validation rules enough to reject invalid nodes
without invalidating the extension (the existing collector behavior), but do
not port NLS translation; the terminal uses the manifest's literal strings.

### 5.3 Built-in catalog

Register the settings the workbench evaluates, with upstream descriptions,
scopes, defaults, enum labels and tags. Work in category-sized changes:

| Category | Source of truth | Notes |
| --- | --- | --- |
| Editor options | upstream `editor/common/config/editorConfigurationSchema.ts` | The port's `editorOptions.zig` evaluates these defaults; port the descriptions for the options the TUI supports, keep ids/defaults exact |
| Diff/multi-diff | `editorConfigurationSchema.ts`, `multiDiffEditor.ts` | Already partly registered |
| Files/explorer | `files.contribution.ts`, `explorer` contribution | Already partly registered |
| Search | search contribution schema | Currently read as literals |
| SCM/Git | `scm.contribution.ts`, `git.contribution.ts` | 37 keys read today |
| Workbench/window/zen | `workbench.contribution.ts`, layout service | Activity bar, tips, tabs, status bar, zoom |
| Terminal | `terminalConfiguration.ts` | Settings defaults and read subset already ported |
| Extensions/debug/markdown/json | their contributions | Register what the terminal evaluates |

Do not register settings the TUI does not read. If the TUI reads a setting
upstream does not have, it is a documented terminal adaptation and gets an
explicit schema entry with a comment.

### 5.4 Catalog acceptance

- Every key a production module reads through
  `getValue`/`getBool`/`getString`/`getValueWithOverrides` is either registered
  with metadata or listed in the plan's catalog backlog with an owner.
- `Settings2EditorModel` group ordering matches upstream: group `order`, then
  section title, then setting key.
- A registry test asserts that every registered property has a non-empty
  `description` (or an explicit `included=false` exemption).
- The extension point test asserts descriptions/enums survive the manifest
  round trip.

## 6. Implementation plan

Phases are ordered by dependency. P0-P3 can land as separate reviewable steps
before the pane (each depends on the previous metadata/model step) and are
useful without it; P4 and later form the vertical slice.

### P0 — Configuration contracts and metadata

**Upstream:** `platform/configuration/common/configurationRegistry.ts`,
`workbench/services/configuration/common/configuration.ts`,
`workbench/api/common/configurationExtensionPoint.ts`.

**Port target:** `configuration.zig`, `configurationRegistry.zig`,
`configurationExtensionPoint.zig`, `workbench/services/configuration/browser/configurationService.zig`.

Work:

1. Add `inspect` to `IConfigurationService` with the upstream
   `IInspectValue`-shaped result: per-scope `{value, override, overrides}`
   instead of the current flat pointers, plus `override_identifiers`, `value`,
   `policy`, `memory`, `application`, `user_local`, `user_remote`.
   Both concrete services already expose the underlying per-scope data; adapt
   them to the interface.
2. Add `keys()` to the interface (the settings catalog needs the policy keys
   to re-include excluded properties, upstream `getRegisteredGroups`). Add
   `getConfigurationData()` only if the JSON/schema path needs it; it is an
   extension-host concern, not a GUI one.
3. Extend the schema/property shape from §5.1 and preserve registration order.
4. Extend the extension point per §5.2 and keep a test for the full field set.
5. Add `getConfigurationPropertiesInOrder` (or equivalent) for
   `DefaultSettings`.
6. Add the settings-UI settings themselves:
   `workbench.settings.editor` (`ui`/`json`, default `ui`),
   `workbench.settings.openDefaultSettings`, `workbench.settings.useSplitJSON`,
   `workbench.settings.settingsSearchTocBehavior` (`hide`/`filter`).
   `workbench.settings.enableNaturalLanguageSearch` is registered but the
   remote paths stay unimplemented.

**Tests:** extend `configurationRegistry.test.zig`,
`configurationService.test.zig`, `configurationExtensionPoint` tests; add a
round-trip test for descriptions/enums/order.

**Exit:** a test can enumerate registered properties with descriptions in
registration order; extension manifests contribute UI metadata; `inspect`
returns per-scope values through the interface.

**Size/risk:** medium; the interface change touches every adapter
(`ConfigurationServiceBinding`, test services). Low behavioral risk.

### P1 — JSONC-preserving configuration editing

**Upstream:** `base/common/jsonEdit.ts`, `base/common/jsonFormatter.ts`,
`workbench/services/configuration/common/configurationEditing.ts` (668).

`jsonEditing.ts`/`jsonEditingService.ts` are for tasks/launch configuration
editing and are not needed by the settings UI; they are not part of this phase.

**Port target:** complete `src/vs/base/common/jsonEdit.zig` (the
`setProperty` path), add `src/vs/base/common/jsonFormatter.zig` if the formatter
is not reachable through the ported `jsonc-parser`, and add
`src/vs/workbench/services/configuration/common/configurationEditing.zig`;
route `ConfigurationService.updateValue`/`updateResourceValue` through it.

Work:

1. Use the ported `jsonc-parser` `modify`/`format`/`applyEdits` (or
   `base/common/jsonEdit.zig`) to compute edits over the live text model:
   property insert/replace/remove, preserving comments and indentation. Add
   `removeProperty` handling for resets.
2. `configurationEditing.zig`: port `ConfigurationEditing.writeConfiguration`
   with `EditableConfigurationTarget`, `IConfigurationValue`, the upstream
   validation pass (unknown key, application/machine setting in workspace,
   policy, restricted, dirty file), the upstream error codes
   (`ERROR_UNKNOWN_KEY`, `ERROR_INVALID_WORKSPACE_CONFIGURATION_APPLICATION`,
   `ERROR_INVALID_WORKSPACE_CONFIGURATION_MACHINE`,
   `ERROR_INVALID_FOLDER_CONFIGURATION`, `ERROR_INVALID_USER_TARGET`,
   `ERROR_INVALID_WORKSPACE_TARGET`, `ERROR_INVALID_FOLDER_TARGET`,
   `ERROR_INVALID_RESOURCE_LANGUAGE_CONFIGURATION`,
   `ERROR_NO_WORKSPACE_OPENED`, `ERROR_CONFIGURATION_FILE_DIRTY`,
   `ERROR_CONFIGURATION_FILE_MODIFIED_SINCE`, `ERROR_INVALID_CONFIGURATION`,
   `ERROR_POLICY_CONFIGURATION`, `ERROR_INTERNAL`) and
   `handleDirtyFile: 'save'`.
3. Resolve a target to the same paths the read path uses:
   - user → highest-precedence user settings file,
   - workspace → the `.code-workspace` `settings` key or the single-folder
     `.minecode/settings.json`,
   - folder → the selected folder's `.minecode/settings.json`.
   Reuse `settingsFilePaths()` and the workspace configuration path.
4. Preserve the existing write queue semantics (started writes finish during
   shutdown; `cancelUpdates` still covers pending work). Dirty open models are
   edited through `ITextModelService`, not by rewriting the file underneath an
   editor.
5. Route `updateValue`/`updateResourceValue` through
   `ConfigurationEditing`; keep their public signatures.

**Tests:** port the settings-relevant cases from
`workbench/services/configuration/test/browser/configurationEditing.test.ts`
(461 lines): comment preservation, key order, nested paths, language blocks,
workspace files, unknown/invalid targets, policy, dirty files. The upstream
suite also covers remote profiles, keybindings editing and a user-data provider
that do not exist in the terminal; list those exact cases as documented
omissions in the test file header rather than silently dropping them. Add a
byte-level test: a settings file with comments and trailing commas is unchanged
except for the edited key.

**Exit:** toggling a value twice preserves comments and formatting; all upstream
error-code cases are covered; no path writes with `std.json.Stringify` for an
edit.

**Size/risk:** medium-high. This is the data-loss boundary; land it before the
UI.

### P2 — Preferences models and layout (pure logic)

**Upstream:** `workbench/services/preferences/common/preferences.ts` (340),
`preferencesModels.ts` (1206), `preferencesValidation.ts` (426),
`contrib/preferences/browser/settingsLayout.ts` (444),
`settingsTreeModels.ts` (1331, model half),
`contrib/preferences/browser/preferencesSearch.ts` (local half).

**Port target:**

- expand `src/vs/workbench/services/preferences/common/preferences.zig`
  (`ISetting`/`IPreferencesService` half)
- new `src/vs/workbench/contrib/preferences/common/preferences.zig`
  (`IPreferencesSearchService`, context keys, search tags, settings
  configuration types)
- new `preferencesModels.zig`, `preferencesValidation.zig`
- new `contrib/preferences/browser/settingsLayout.zig`
- new `contrib/preferences/browser/settingsTreeModels.zig`

Work:

1. Port `ISetting`, `ISettingsGroup`, `ISettingsSection`,
   `SettingValueType`, `ISettingsEditorModel`, `ISettingsEditorOptions`,
   `IFilterResult`, `ISettingMatch`, `SettingMatchType` into the services
   module, and the search contract, filter tags, context-key constants and
   `IWorkbenchSettingsConfiguration` into the contribution module, matching the
   upstream file split.
2. Port `DefaultSettings`:
   `getRegisteredGroups` from the ordered registry, `parseProperties`,
   `parseSetting`, group/section merge and sort rules, `matchesScope`,
   `toContent` only if the JSON path needs it.
   `Settings2EditorModel` exposes groups and `onDidChangeGroups`.
3. Port `settingsLayout.zig`: `ITOCEntry`/`ITOCFilter`, `tocData` (all seven
   top entries and their children, same ids/labels/order), `COMMONLY_USED_SETTINGS`
   (13 ids), `getCommonlyUsedData`, `resolveSettingsTree` /
   `_resolveSettingsTree` / `getMatchingSettings` / `sortSettings`. Keep
   `resolveSettingsTree` in this module (upstream keeps it in `settingsTree.ts`;
   the split is documented in the file header).
4. Port `SettingsTreeElement`, `SettingsTreeGroupElement`,
   `SettingsTreeSettingElement` (including `initSettingValueType`, value
   precedence, `overriddenScopeList`, `overriddenDefaultsLanguageList`,
   `isConfigured`, tags), `SettingsTreeModel`, `SearchResultModel`,
   `parseQuery`, `sanitizeId`, `settingKeyToDisplayFormat`, the `matches*`
   predicates and `inspectSetting` over the P0 `inspect`.
5. Port `preferencesValidation.zig` (`createValidator`,
   `getInvalidTypeError`) because `ISetting.validator` is part of the model.
6. Keep the model free of `ui` imports; it takes a narrow
   `SettingsLanguageService` (`id`, `name`), a narrow configuration view and a
   narrow product/extension view (for extension toggles; may be null).

**Tests:** port `services/preferences/test/common/preferencesModels.test.zig`
(416), `preferencesValidation.test.zig` (522), and the pure cases of
`contrib/preferences/test/browser/settingsTreeModels.test.zig` (1247):
group merge/order, deprecation visibility, value precedence per target,
language overrides, modified/tag/id filters, `parseQuery`,
`settingKeyToDisplayFormat`, search result merge/order, `@modified` counts,
TOCTree counts.

**Exit:** the full settings catalog resolves into groups and a resolved TOC
tree with the same ordering as upstream; search predicates and inspection match
upstream cases; `zig build test` covers them.

**Size/risk:** large but mechanical. Test coverage is the guardrail.

### P3 — Local search service

**Upstream:** `preferencesSearch.ts` (local provider and `SettingMatches`),
`settingsEditor2.ts` search state machine.

**Port target:** new
`src/vs/workbench/contrib/preferences/browser/preferencesSearch.zig`.

Work:

1. Port `PreferencesSearchService` with
   `getLocalSearchProvider`; keep `getRemoteSearchProvider`/`getAiSearchProvider`
   returning null with the documented reason.
2. Port `LocalSearchProvider`, `SettingMatches` (key/label/id/description/enum/
   value matching, `IRange`, `SettingMatchType` bitmask, exact-match tiering),
   `SettingsRecordProvider`, and the model-side `filterSettings`.
3. Port the filter-only synthetic result path used by `@modified` and
   `@tag:`; no remote merge.
4. Cancellation: a search carries a token/generation; a newer query drops the
   older result.

**Tests:** port the local search cases from the upstream suites (search-result
merge/order in `settingsTreeModels.test.ts`, setting-match cases embedded in
`settingsTree.test.ts`); add a table test for `font size`, `@modified`,
`@id:editor.`, `@lang:typescript`, `@tag:experimental`.

**Exit:** a model-level search returns the expected groups and match ranges for
the upstream query set; remote/AI paths are absent, not stubbed with fake data.

### P4 — Pane infrastructure, input, service and command

This is the architectural prerequisite that keeps the settings UI from becoming
another `Tab` field.

**Upstream:** `workbench/browser/parts/editor/editorPane.ts` (455),
`workbench/browser/editor.ts:89` (`EditorPaneRegistry`),
`services/preferences/common/preferencesEditorInput.ts` (134),
`services/preferences/browser/preferencesService.ts` (719),
`contrib/preferences/browser/preferences.contribution.ts:227-420`.

**Port target:**

- `src/vs/workbench/browser/parts/editor/editorPane.zig` (add the contract;
  keep the existing `Tab` adapter for now)
- `src/vs/workbench/browser/parts/editor/editorPanes.zig` (pane handle)
- `src/vs/workbench/common/editor/editorInput.zig` (pane id support if needed)
- new `src/vs/workbench/services/preferences/common/preferencesEditorInput.zig`
- expand `src/vs/workbench/services/preferences/browser/preferencesService.zig`
- expand `src/vs/workbench/contrib/preferences/browser/preferences.contribution.zig`

Work:

1. Port `IEditorPane`/`EditorPane` as a Zig interface with `id`, `input`,
   `create/mount`, `setInput`, `clearInput`, `layout`, `focus`, `setVisible`,
   `getControl`, `getViewState`/`saveState`, `dispose`, and the size
   constraints. Port `EditorPaneDescriptor` and `EditorPaneRegistry`
   (`registerEditorPane`, `getEditorPane`, `getEditorPaneByType`), keyed by
   `EditorInput.type_id` (the Zig equivalent of upstream's constructor
   matching; document the adaptation).
2. Add `Tab.pane: ?*IEditorPane` and route `mount`, `paint`, `layoutCells`,
   `focusEditor`, `setEditorFocused`, `pointerAt`, `cursorCell`, `deinit` and
   `getControl` through it when present. Existing pane slots remain until their
   own migration; record that debt.
3. Add `IEditorService.openEditorInput(input: *EditorInput, options)` and implement
   it in `EditorOpening` by generalizing the `openExtension` sequence
   (`editorService.zig:1319`): dedupe via the group model, create the tab
   through the registry, add/activate, prune. No typed `openSettings` copy of
   that sequence.
4. `SettingsEditor2Input`: type id `workbench.input.settings2`, resource
   `vscode-settings://settingseditor`, name "Settings", matches any other
   settings input, resolves the cached `Settings2EditorModel`. Register an
   `IEditorSerializer` that writes an empty payload and recreates the input
   (`preferences.contribution.ts:150-156`), and teach
   `RestoredEditorPanes.createPane` about it.
5. Expand `IPreferencesService`: `settingsService` dependencies, `openSettings`,
   `openSettingsJson`, `openUserSettings`, `openWorkspaceSettings`,
   `openFolderSettings`, `openRawDefaultSettings`,
   `openAccessibilitySettings`, `getEditableSettingsURI`,
   `createSettings2EditorModel`, `getSetting`, `getFolderSettingsResource`,
   `onDidDefaultSettingsContentChanged`, `createSplitJsonEditorInput` (stub
   until P8). Keep `openGlobalKeybindingSettings`.
   The terminal adaptation (last profile path editable, earlier paths
   read-only) stays and moves into `getEditableSettingsURI`.
6. `PreferencesService` dependencies: configuration service, workspace context,
   text model resolver, file service, editor service and text file service.
   Update `src/tui/workbenchWindow.zig` construction.
7. Commands and menus:
   - `workbench.action.openSettings` with `Ctrl+,` (WorkbenchContrib weight, no
     `when` clause), query/options arguments and `GlobalActivity` (group
     `2_configuration`, order 2) + `MenubarPreferencesMenu` registrations,
   - `workbench.action.openSettings2`, `openSettingsJson`,
     `openGlobalSettings`, `openWorkspaceSettings`, `openWorkspaceSettingsFile`,
     `openFolderSettings`, `openFolderSettingsFile`, `openRawDefaultSettings`,
     `openAccessibilitySettings`,
   - keep the existing `workbench.action.openGlobalKeybindingsFile`,
   - context keys `inSettingsEditor`, `inSettingsSearch`, `settingRowFocus`,
     `settingFirstRowFocus`, `settingsTocRowFocus`,
   - the pane state machine's search/focus commands land with the view (P6).

**Tests:** pane registry unit test (descriptor lookup by type id, disposal),
`SettingsEditor2Input.matches`/serializer test, `preferencesService` open-path
test (user/workspace/folder, JSON vs GUI, options preserved), command tests for
ids/titles/keybindings/menus, and a `workbench.test.zig` case that executes
`workbench.action.openSettings` and asserts one Settings tab.

**Exit:** `Ctrl+,` opens a Settings tab with the correct title; reopening
activates it; a restored session with a Settings tab recreates it; the old JSON
command still works.

**Size/risk:** medium; the pane contract touches the tab lifecycle. Mitigate by
landing the registry with the Settings pane as its only new consumer and
keeping existing pane slots untouched.

### P5 — Settings pane skeleton and read-only view

**Upstream:** `settingsEditor2.ts` (header/body/layout part),
`tocTree.ts` (267), `settingsTree.ts` (tree/renderer part),
`settingsLayout.ts` constants.

**Port target:**

- new `src/vs/workbench/contrib/preferences/browser/settingsEditor2.zig`
- new `.../settingsTree.zig`, `.../tocTree.zig`
- new `.../settingsEditor2_css.zig`, `.../settingsWidgets_css.zig`
- register the sheets in `src/vs/workbench/browser/workbenchCss.zig`

Work:

1. Pane lifecycle: create the document and body surface, header (search
   `ui.InputBox`, count label, target selector placeholder), TOC and tree,
   split view, layout in cells, focus contexts, `setInput`/`clearInput`.
2. `SettingsTree` over the ported object tree, rendering rows into the DOM row
   host:
   - group rows (1 cell row, twistie, label, count),
   - setting rows (label, indicators, description spans from the markdown
     renderer, control slot),
   - `SettingsTreeDelegate` height logic (group 1; simple setting = label row +
     wrapped description rows; dynamic height for widgets) and a prefix-sum
     range map for scrolling.
3. `TOCTree` + `TOCTreeModel` (label, count, selection/filter, keyboard).
   TOC width constants in cells derived from upstream pixels (min 12, reset 25);
   hidden under 88 cells.
4. Row templates for the read-only state: bool, enum, number, string,
   array/object placeholder; values from `SettingsTreeSettingElement`.
5. Theme colors: `settings.headerForeground`, `headerBorder`,
   `sashBorder`, `focusedRowBackground`, `rowHoverBackground`,
   `modifiedItemIndicator`, input/select colors. Port the ids from
   `settingsEditorColorRegistry.ts` into the existing color registration in
   `themeColors.zig` rather than a separate registry file (documented
   adaptation).
6. CSS sheets: claim blocks `0x01f0` (`settingsEditor2.css`) and `0x0200`
   (`settingsWidgets.css`), port the structural rules only (row layout,
   clipping, control spacing, header/TOC sizing), omit pixel metrics,
   transitions, codicons, hover pseudo-classes and descendant selectors per
   `docs/css.md`.
7. Interaction: pointer hit testing for row selection, group collapse,
   TOC selection; keyboard focus traversal (search -> tree -> control -> TOC)
   using the context keys from P4.

**Tests:** `settingsEditor2.test.zig` for pane state (deferred refresh while
focused, batched rebuilds, search up-to-date guard), `tocTree` counts and
filter behavior, tree delegate heights and range map, CSS registration and class
attachment, and a `TestWindow` render test asserting the Settings title, group
rows and a known setting label on the cell grid.

**Exit:** the tab renders the TOC, groups and read-only setting rows at 80 and
120 columns; narrow mode hides the TOC; scrolling and resizing keep the pane
usable.

### P6 — Editing controls and actions

**Upstream:** `settingsTree.ts` renderers (bool/text/number/enum at minimum),
`settingsWidgets.ts`, `preferencesWidgets.ts` (targets/search),
`settingsEditor2.ts` update/search state.

**Port target:** `settingsTree.zig` renderers, new `settingsWidgets.zig`,
`preferencesWidgets.zig`, pane update logic.

Work:

1. Controls:
   - bool: `☑`/`☐` checkbox beside the description; Space/Enter and click;
   - enum: `ui.Select` with the default entry and enum descriptions; cycling
     with arrow keys when focused;
   - number: `ui.InputBox` with numeric validation, `step`, nullable handling;
   - string: `ui.InputBox`, placeholder, validation;
   - multiline: deferred to P7's textarea;
   - array/object: read-only fallback to "Edit in settings.json" in this phase.
2. `ISettingChangeEvent` plumbing, fast/slow debounces, pending-key flush,
   reset-to-default comparison, setting validation before write.
3. Target selector (`User`, `Workspace`, `Folder`) with folder dropdown for
   multi-root; switching rebuilds the model and preserves the query.
4. `Modified` indicator and TOC counts after updates; `@modified` refresh.
5. Actions: reset, copy setting id, copy as JSON, copy as URL, context menu
   (`Shift+F9`) and a row action cell. Clipboard service is ported; URL copy is
   the upstream `vscode://settings/<key>` URL.
6. Search commands and focus ladder: `Ctrl+F` focus search, Down/Up history,
   Enter/Down into results, Enter to control, Escape back to tree/search, TOC
   focus on Left, filter-clear action.
7. `Configure Language Specific Settings` using the ported quick pick, then
   open the settings editor with `@lang:<id>`; language overrides write through
   the same target path.
8. `settings.switchToJSON` title action, `workbench.settings.editor` honored,
   `workbench.settings.settingsSearchTocBehavior` implemented.
9. Errors: notification for validation/target failures; row reverts.

**Tests:** port the editable cases from `settingsTree.test.ts` (array and
deprecation cases land with P7), plus new tests: bool/number/string/enum writes,
debounce, reset, target switching, language override write, modified counts,
search/focus command behavior, comment preservation through the UI path.

**Exit:** the milestone acceptance in §11 for M5 passes.

### P7 — Complex widgets and indicators

Work:

1. `settingsWidgets.zig`: port `ListSettingListModel` and
   `AbstractListSettingWidget` data/event behavior, then terminal views for
   `ListSettingWidget` (string/number/enum arrays), `ExcludeSettingWidget`,
   `IncludeSettingWidget`, `ObjectSettingDropdownWidget` (enum/string/bool
   value cells, key suggestions) and `ObjectSettingCheckboxWidget`.
2. A `ui.TextArea` (or an equivalent multiline field) for
   `editPresentation: multilineText`; keep it in `ui/` with tests rather than
   in the settings widget.
3. `settingsEditorSettingIndicators.zig`: scope/override/default-override,
   preview/experimental, advanced, restricted/trust and deprecation labels as
   inline text; hover is not available, so the label is always visible.
4. `settingsSearchMenu.zig`: the filter dropdown (modified, id, tag, language,
   extension, advanced) appending tokens to the query.
5. `@` completion suggestions in the search box.
6. `SettingNewExtensionsRenderer` is omitted until extension recommendation
   services exist; extension groups render as normal groups.

**Tests:** port the widget cases (list add/remove/move/reset, object
enum/bool cells, include/exclude), indicator label text, filter-menu token
toggling, and a textarea unit suite in `ui/tests`.

### P8 — JSON settings editor and remaining entry points

Work:

1. `preferencesRenderers.zig`: cog action menu, `#setting#` links,
   "edit in settings.json" glyph, unsupported-setting markers and code actions,
   workspace-configuration renderer. Port the JSON-side models from
   `preferencesModels.ts` (`SettingsEditorModel`,
   `WorkspaceConfigurationEditorModel`, `DefaultSettingsEditorModel`) with
   them. This makes the JSON experience work without the GUI.
2. `smartSnippetInserter.zig` (pure; can land earlier) and its 164-line test.
3. `settingsFilesystemProvider.zig` for `vscode:` resources with the
   `defaultsettings` authority, needed by the split default-settings editor.
4. Register the settings JSON schemas
   (`vscode://schemas/settings/{default,user,profile,machine,workspace,folder,configurationDefaults}`)
   from the configuration registry, as upstream
   `configurationService.registerSchemas` does, so the JSON settings editor
   gets completion, validation and hover for the same catalog.
5. `SettingsEditor2` split JSON/default-settings behavior
   (`workbench.settings.useSplitJSON`, `openDefaultSettings`),
   `SplitSettingsEditorInput` and the `settings.json` editor resolver from
   `contrib/preferences/common/preferencesContribution.ts`.
6. Activity bar gear (`workbench.actions.manage` global activity) with the
   Settings and Keyboard Shortcuts items; keep the existing "no Settings view
   container" decision.
7. `workbench.action.openGlobalKeybindingsFile` remains a JSON text editor
   until the keybindings editor is ported.

**Tests:** port `preferencesRenderers.test.ts` (87),
`preferencesContribution.test.ts` (52), `settingsSearchMenu.test.ts` (53),
`smartSnippetInserter.test.ts` (164), `splitSettingsEditorInput.test.ts` (128)
as the features land; add gear-menu and JSON-renderer integration tests.

### P9 — Catalog completion and parity audit

Run after the vertical slice:

1. Walk the catalog backlog (§5.3) category by category; register descriptions.
2. Audit every settings-UI file against the pinned upstream source; record
   deviations in the file headers and `docs/design.md`.
3. Re-run the upstream test suites ported so far and close gaps.
4. Update the porting inventory and remove stale "not ported" claims.

## 7. Terminal view specification

### 7.1 Geometry

- Cell constants derived from upstream pixels at 8 px/cell: TOC min 12 cells,
  TOC reset 25, editor min 63, narrow threshold 88.
- Group row: 1 cell row.
- Simple setting: 1 label row + wrapped description rows (minimum 1, clipped
  only when the row is off-screen); the control sits on the label row.
- Widget rows (array/object/multiline): dynamic height, measured from the item
  count and field heights; the tree delegate reports `hasDynamicHeight`.
- Gutter: 2 cells (indent + modified dot). Control column: 3 cells for a bool,
  12–30 for an enum/input, full width for block widgets.

### 7.2 Controls

| Upstream | Terminal |
| --- | --- |
| `InputBox` | `ui.InputBox` (borderless in a row, framed when focused if it improves visibility) |
| `SelectBox` | `ui.Select` anchored popup; the row shows `value ▾` |
| `Toggle` | `[x]`/`[ ]` cells with the focused-row background |
| `TextArea` | `ui.TextArea` (P7) or "Edit in settings.json" until then |
| `ActionBar`/`ToolBar` | Context menu (`Shift+F9`) and a right-aligned `…` action cell |
| drag and drop in list widgets | omitted; add/remove/move via commands |

### 7.3 Rendering and scrolling

- Use the retained DOM row host (`ui/src/widgets/list_view_dom.zig`) with a
  prefix-sum range map; only visible rows are materialized.
- Row nodes are `ui` nodes with class IDs from the settings sheets; computed
  geometry may use inline `Style` (row top/height), theme colors come from
  `ThemeColors`.
- Group headers scroll with their rows. The host's sticky overlay is available
  if a later change needs pinned headers; the TOC remains the primary category
  navigation, as upstream.
- Render consumes state already computed by the model; input handlers update
  state and request a frame. No render-time search, inspection or file scan.

### 7.4 Search header

- Row 1: search `ui.InputBox`, result count, target select, filter `…`.
- Row 2 (when a query is active): "N Settings Found" plus the active filter
  tokens and a clear action.
- The search box keeps focus after a query, like upstream; `Down` moves into
  results when the search reflects the current query.

### 7.5 Keys

Preserve upstream bindings and preconditions:

- `Ctrl+,` open settings.
- `Ctrl+F` focus search (`inSettingsEditor`).
- `Escape` clear results/search filters, then the focus ladder
  (control -> tree -> TOC -> search).
- `Down`/`Up` in search history, `Enter` focus first result.
- `Enter` on a setting row focuses its control; `Left` focuses the TOC.
- `Shift+F9` opens the row context menu.

TUI-specific key handling is limited to the terminal focus model; document any
key that has no upstream equivalent.

### 7.6 Deliberate terminal limitations

- No ARIA/screen-reader announcements; the indicator label text is still
  computed so it can be tested and later consumed by an accessible view.
- No hover tooltips or hover action bars; the actions are in the context menu.
- No codicons; text glyphs and one-cell markers are used.
- Markdown descriptions use the existing terminal markdown renderer
  (`src/vs/editor/common/markdown/markdownTerminalRenderer.zig`, the port's
  replacement for `IMarkdownRendererService`): paragraphs are flattened into
  description rows, links render their text underlined with the URL in dim
  text when it fits, raw HTML is dropped and images render their alt text.
- No CSS selectors, pixel geometry, transitions or animations; class sheets
  carry the structural rules.

These are view substitutions, not reasons to skip model behavior. The model and
event flow stay upstream-shaped.

## 8. Tests

### 8.1 Upstream suites to port

| Upstream test | Lines | Phase | Adaptation |
| --- | --- | --- | --- |
| `services/configuration/test/browser/configurationEditing.test.ts` | 461 | P1 | Text model + file service harness; settings cases and error-code matrix, remote/keybinding cases documented as absent |
| `services/preferences/test/common/preferencesModels.test.ts` | 416 | P2 | Registry + configuration service fixture |
| `services/preferences/test/common/preferencesValidation.test.ts` | 522 | P2 | Pure |
| `contrib/preferences/test/browser/settingsTreeModels.test.ts` | 1247 | P2/P3 | Pure model cases; language service stub |
| `contrib/preferences/test/browser/settingsTree.test.ts` | 451 | P5/P6 | Renderer behavior through `ui` nodes and events; keep every case |
| `contrib/preferences/test/browser/settingsEditor2.test.ts` | 526 | P5/P6 | `TestWindow` + `settingsEditor2` pane harness |
| `services/preferences/test/browser/preferencesService.test.ts` | 170 | P4 | Editor service stub; options/group assertions |
| `services/preferences/test/browser/splitSettingsEditorInput.test.ts` | 128 | P8 | Workbench test harness |
| `contrib/preferences/test/browser/preferencesRenderers.test.ts` | 87 | P8 | Editor/text model harness |
| `contrib/preferences/test/browser/settingsEditorSettingIndicators.test.ts` | 74 | P7 | Plain text labels |
| `contrib/preferences/test/browser/settingsSearchMenu.test.ts` | 53 | P7 | Context menu stub |
| `contrib/preferences/test/browser/preferencesContribution.test.ts` | 52 | P8 | Split-settings resolver |
| `contrib/preferences/test/common/smartSnippetInserter.test.ts` | 164 | P8 | Pure |

Register every new test file in `src/tests.zig` at the upstream path. Do not
rename or relocate suites.

### 8.2 New tests

- `configurationRegistry`: UI metadata round trip, ordered properties,
  description-required check.
- `configurationExtensionPoint`: descriptions/enums/tags/source survive a
  manifest.
- `configurationEditing` (new): comments/order/indentation preserved,
  user/workspace/folder/language targets, dirty settings file, atomic save,
  shutdown queue.
- `settingsEditor2` integration in `src/tui/workbench.test.zig`:
  - `Ctrl+,` opens one Settings tab, twice activates it,
  - after the debounce deadline elapses, search updates the count and rows
    without requiring a render tick,
  - editing a bool/number/string writes the expected JSON and updates
    `@modified`,
  - target switch writes the workspace file,
  - reopening restores query/target,
  - resize across the narrow threshold keeps focus and selection.
- `ui` tests for any new widget (`TextArea`) and for settings sheet
  registration/class attachment.

### 8.3 Test constraints

- Model tests must not require a terminal or a window; use in-memory services
  and `std.testing.io`.
- Pane tests use the existing `TestWindow` harness; no new global state and no
  real user settings directory. Use a temporary directory and explicit
  `setUserSettingsPaths`.
- Timing tests drive `DeadlineTimer` with an explicit clock; do not sleep.
- The same suite runs on Linux, macOS and Windows; no platform-specific skips.

## 9. Documentation

Update in the same change that invalidates each statement:

- `docs/design.md`: replace the "Settings editor/view not ported" text in the
  configuration-service section and the activity-bar section; add a Settings
  editor subsection with the ported scope, the catalog coverage and the
  remaining limitations. Fix the stale "`updateValue` not ported" claim.
- `docs/terminal-ui.md`: add the settings row/table/TOC geometry, the control
  substitutions and the ARIA/hover/markdown limitations; remove the stale
  settings-editor claim.
- `docs/usage.md`: replace "There is no Settings editor yet" with `Ctrl+,`,
  target selection, search filters and the JSON fallback.
- `docs/porting-inventory.md`: update the P5h status and the configuration/
  preferences file table; record the pane-registry debt.
- `docs/css.md`: add the two class blocks and the omitted rules.
- `README.md`: update the user-facing supported scope when the GUI ships.
- File headers: every ported file names its upstream source and any deliberate
  terminal adaptation.

## 10. Risks and open questions

| Risk | Impact | Mitigation |
| --- | --- | --- |
| Catalog coverage is far behind the UI | Empty-looking Settings tab; misleading "ported" claim | Land P0/P1 metadata first; catalog workstream with acceptance and a backlog table; do not claim full coverage in docs |
| Destructive writes | User settings lose comments/formatting | P1 before the pane; byte-level tests; route all writes through `ConfigurationEditing` |
| Pane registry refactor destabilizes tabs | Regressions in diff/extension/image/markdown panes | Registry only used by the new pane first; keep existing slots until separately migrated; test tab lifecycle |
| `inspect` interface change ripples through adapters | Build breaks, test fixtures | Mechanical adapter update in P0; both concrete services already implement the data |
| Model rebuild cost on large catalogs | Search lag | Build groups once per schema revision; filter models, not registry; 200 ms debounce; virtualized rows |
| Focus/context handling in the terminal differs from DOM | Keybinding preconditions fail | Bind the upstream context keys in the pane; test the focus ladder in `TestWindow` |
| Multi-root folder writes | Wrong file or lost folder selection | Use the workspace folder resource in `Overrides.resource`; test folder targets and `.code-workspace` |
| Dirty settings file open in a tab | Edit clobbers the buffer | Use `ITextModelService` and `handleDirtyFile: 'save'`; test both dirty and clean |
| Scope creep from sync/trust/policy/AI | Endless milestone | Explicit exclusions; provider interfaces only; document the reason |

Open questions to resolve before P4:

1. **Pane registry scope.** Does the first milestone port the full
   `EditorPane`/`EditorPaneRegistry` contract, or a narrow `IEditorPane` plus
   `Tab.pane` with the registry added immediately after? The plan requires the
   interface and registry to land in P4; the migration of existing pane slots is
   deferred debt either way.
2. **Default editor setting.** When does `workbench.settings.editor` switch its
   default to `ui`? Proposal: after P6 acceptance, and only with a release note;
   until then the new `Ctrl+,` binding uses the JSON path.
3. **Catalog policy for unregistered reads.** Should every read key be
   registered, or do TUI-internal knobs stay undocumented? Proposal: register
   anything a user could reasonably change; list the rest in the backlog with a
   reason.
4. **Description markdown.** Reuse `markdownTerminalRenderer` per visible row,
   or add a lighter inline-only path in `ui`? Proposal: reuse the existing
   renderer; fall back to plain text only if profiling shows the per-row parse
   cost is visible.

## 11. Milestones and acceptance

| Milestone | Contents | Acceptance |
| --- | --- | --- |
| M0 Metadata | P0 | `inspect` on the interface, descriptions/enums/order round trip, extension metadata preserved, settings-UI settings registered |
| M1 Write path | P1 | Comment/format-preserving edits for user/workspace/folder/language; upstream error matrix; no whole-file rewrite |
| M2 Models | P2 + P3 | Catalog resolves to upstream-ordered groups/TOC; local search and filters match upstream cases; tests ported |
| M3 Pane | P4 | `Ctrl+,` opens one Settings tab; dedupe/restore works; JSON commands unchanged |
| M4 Read-only UI | P5 | TOC + tree render at 80/120 columns; narrow mode; scrolling/resizing |
| M5 Editable UI | P6 | Bool/enum/number/string edits persist with comments intact; `@modified` and targets work; search/focus commands work; the §1 success criteria hold for these controls |
| M6 Complex UI | P7 | Arrays/objects/include-exclude/multiline, indicators, filter menu, `@` completion |
| M7 JSON + entry points | P8 | Cog menu/links/markers, smart snippets, split default settings, gear menu |
| M8 Catalog + audit | P9 | Backlog closed or explicitly deferred; docs and inventory accurate |

### Verification for every milestone

```sh
zig build
zig build test --summary all
zig build check-workbench
zig fmt --check <changed files>
git diff --check
```

CI must pass the same `zig build test` and `zig build test-e2e` matrix on Linux,
macOS and Windows. A settings milestone is not complete while a suite is
skipped on a platform or an upstream case was dropped.

## Appendix A — Upstream entry points and contracts

Commands and defaults:

- `workbench.action.openSettings` (`Ctrl+,`, `GlobalActivity` group
  `2_configuration`, `MenubarPreferencesMenu` group `2_configuration`)
- `workbench.action.openSettings2` (**Open Settings (UI)**)
- `workbench.action.openSettingsJson` (**Open User Settings (JSON)**)
- `workbench.action.openGlobalSettings`, `openRawDefaultSettings`,
  `openWorkspaceSettings`, `openWorkspaceSettingsFile`, `openFolderSettings`,
  `openFolderSettingsFile`, `openAccessibilitySettings`,
  `configureLanguageBasedSettings`
- `settings.action.search`, `clearSearchResults`, `focusSettingsFile`,
  `focusSettingsFromSearch`, `focusSearchFromSettings`, `focusSettingsList`,
  `focusTOC`, `focusSettingControl`, `focusLevelUp`, `showContextMenu`,
  `suggestFilters`, `toggleAiSearch`
- `settings.switchToJSON`

Context keys: `inSettingsEditor`, `inSettingsJSONEditor`, `inSettingsSearch`,
`settingsTocRowFocus`, `settingRowFocus`, `settingFirstRowFocus`,
`aiSettingResultsAvailable`, `inPreferencesSearch`.

Search tags: `modified`, `ext:`, `feature:`, `id:`, `lang:`, `tag:`,
`hasPolicy`, `workspaceTrust`, `requireTrustedWorkspace`, `advanced`,
`expassigned`, `usesOnlineServices`.

Theme colors: `settings.headerForeground`, `settings.headerBorder`,
`settings.sashBorder`, `settings.modifiedItemIndicator`,
`settings.focusedRowBackground`, `settings.rowHoverBackground`,
`settings.dropdown*`, `settings.checkbox*`, `settings.textInput*`,
`settings.numberInput*`.

## Appendix B — Catalog backlog categories

An approximate backlog measured from literal setting keys passed to getters in
production Zig code (the scan includes a few non-setting dotted strings),
against the ~32 registered built-in properties:

| Prefix | Read keys | Registration action |
| --- | --- | --- |
| `scm`, `git` | 37 | Port the SCM/Git contribution schema |
| `search` | 16 | Port the search contribution schema |
| `diffEditor` | 14 | Extend the existing diff schema |
| `editor` | 11 + options tables | Port the editor options schema descriptions |
| `workbench` | 9 | Port layout/tips/tabs/activity-bar entries |
| `zenMode` | 8 | Port the zen-mode contribution schema |
| `json`, `markdown` | 13 | Port their contribution schemas |
| `files`, `explorer` | 13 | Extend the existing file schema |
| `extensions`, `terminal`, `breadcrumbs`, `accessibility`, `http`, `problems` | 15 | Port the owning contribution schemas |

The count is a starting point, not an acceptance target; the P9 audit closes
the list item by item.

## Appendix C — File map

| Upstream | Port target | Phase |
| --- | --- | --- |
| `platform/configuration/common/configurationRegistry.ts` | `src/vs/platform/configuration/common/configurationRegistry.zig` | P0 |
| `workbench/api/common/configurationExtensionPoint.ts` | `src/vs/workbench/api/common/configurationExtensionPoint.zig` | P0 |
| `base/common/jsonEdit.ts`, `base/common/jsonFormatter.ts` | `src/vs/base/common/jsonEdit.zig` (complete `setProperty`); formatter only if `jsonc-parser` cannot provide it | P1 |
| `workbench/services/configuration/common/configurationEditing.ts` | `.../common/configurationEditing.zig` (new) | P1 |
| `workbench/services/configuration/browser/configurationService.ts` | `src/vs/workbench/services/configuration/browser/configurationService.zig` | P0/P1/P8 |
| `workbench/services/preferences/common/preferences.ts` | `src/vs/workbench/services/preferences/common/preferences.zig` | P2 |
| `contrib/preferences/common/preferences.ts` | `src/vs/workbench/contrib/preferences/common/preferences.zig` (new) | P2 |
| `workbench/services/preferences/common/preferencesModels.ts` | `.../common/preferencesModels.zig` (new) | P2/P8 |
| `workbench/services/preferences/common/preferencesValidation.ts` | `.../common/preferencesValidation.zig` (new) | P2 |
| `workbench/services/preferences/common/preferencesEditorInput.ts` | `.../common/preferencesEditorInput.zig` (new) | P4 |
| `workbench/services/preferences/browser/preferencesService.ts` | `.../browser/preferencesService.zig` | P4 |
| `contrib/preferences/browser/settingsLayout.ts` | `.../browser/settingsLayout.zig` (new) | P2 |
| `contrib/preferences/browser/settingsTreeModels.ts` | `.../browser/settingsTreeModels.zig` (new) | P2 |
| `contrib/preferences/browser/preferencesSearch.ts` | `.../browser/preferencesSearch.zig` (new) | P3 |
| `contrib/preferences/browser/settingsEditor2.ts` | `.../browser/settingsEditor2.zig` (new) | P5 |
| `contrib/preferences/browser/settingsTree.ts` | `.../browser/settingsTree.zig` (new) | P5/P6 |
| `contrib/preferences/browser/settingsWidgets.ts` | `.../browser/settingsWidgets.zig` (new) | P7 |
| `contrib/preferences/browser/tocTree.ts` | `.../browser/tocTree.zig` (new) | P5 |
| `contrib/preferences/browser/preferencesWidgets.ts` | `.../browser/preferencesWidgets.zig` (new) | P6 |
| `contrib/preferences/browser/settingsEditorSettingIndicators.ts` | `.../browser/settingsEditorSettingIndicators.zig` (new) | P7 |
| `contrib/preferences/browser/settingsSearchMenu.ts` | `.../browser/settingsSearchMenu.zig` (new) | P7 |
| `contrib/preferences/browser/preferencesRenderers.ts` | `.../browser/preferencesRenderers.zig` (new) | P8 |
| `contrib/preferences/common/smartSnippetInserter.ts` | `.../common/smartSnippetInserter.zig` (new) | P8 |
| `contrib/preferences/common/settingsFilesystemProvider.ts` | `.../common/settingsFilesystemProvider.zig` (new) | P8 |
| `contrib/preferences/browser/preferences.contribution.ts` | `.../browser/preferences.contribution.zig` | P4/P6 |
| `contrib/preferences/common/preferencesContribution.ts` | `.../common/preferencesContribution.zig` (new) | P8 |
| `contrib/preferences/common/settingsEditorColorRegistry.ts` | ids in `src/vs/workbench/browser/themeColors.zig` | P5 |
| `browser/parts/editor/editorPane.ts`, `browser/editor.ts` | `src/vs/workbench/browser/parts/editor/editorPane.zig`, `src/vs/workbench/browser/editor.zig` (new) | P4 |
| `contrib/preferences/browser/media/settingsEditor2.css` | `.../browser/settingsEditor2_css.zig` (new) | P5 |
| `contrib/preferences/browser/media/settingsWidgets.css` | `.../browser/settingsWidgets_css.zig` (new) | P7 |

Skipped on purpose: `preferencesEditor.ts`, `preferencesEditorRegistry.ts`,
`keybindingsEditor.ts`, `keyboardLayoutPicker.ts`, `preferencesIcons.ts` and
`settingsEditorSettingIndicators`' sync/policy branches. The reasons are in
§2.3 and must also be recorded in `docs/design.md`.
