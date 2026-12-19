# Workbench shell inventory

This snapshot covers the 2026-12-17 working tree based on `fa66142f2`.
Line counts help locate large owners. Completion depends on the responsibilities
and event paths in the [removal plan](tui-workbench-removal-plan.md).

## Production ownership

Paths are relative to `src/vs/workbench/`.

| File | Lines | Responsibility | Remaining work |
| --- | ---: | --- | --- |
| `browser/workbench.zig` | 333 | Strict instantiation, registry startup, context-key handler, lifecycle listeners, part construction, notifications, layout and restore | Separate the cell geometry and editor listener dependencies still reached through Layout |
| `electron-browser/desktop.main.zig` | 932 | DesktopMain.open, launch setup, restore and reload, initial editor requests | Workspace replacement and launch operand application now expire once; remaining setup is native composition |
| `electron-browser/window.zig` | 143 | NativeWindow shutdown subscription and editor wait lifetime | Bind remaining native lifecycle hooks through services |
| `electron-browser/terminalHost.zig` | 257 | Readiness, decoded input, suspend, resize, presentation and image reports | Keep terminal report normalization at the boundary |
| `electron-browser/terminalWorkbench.zig` | 2541 | Concrete storage, service and context bindings, part wiring and feature adapters | Workspace reactions now use subscribers; provider setup and remaining feature callbacks stay at the composition boundary |

The production import graph has no `src/tui/` exceptions. The earlier
`terminalServices.zig` adapter and `browser/workbenchHost.zig` have been
removed. TerminalWorkbench imports DesktopMain for the portable Workbench
and options types. DesktopMain constructs the workbench. Only DesktopMain
imports TerminalHost in production.

## Original declarations and callers

The [baseline CSV](workbench-shell-baseline.csv) indexes `77bfe5bd2`.
The six files are historical. For example, `git show 77bfe5bd2:src/tui/app.zig`
shows the original implementation of `startWorkbench` at line 97.

| File under `src/tui/` | Named functions | Named fields |
| --- | ---: | ---: |
| `app.zig` | 29 | 27 |
| `workbench.zig` | 88 | 15 |
| `workbenchWindow.zig` | 584 | 295 |
| `workbenchServices.zig` | 65 | 0 |
| `pager.zig` | 16 | 26 |
| `pagerDiff.zig` | 11 | 13 |

The Zig 0.17.1 syntax tree supplied 793 named function declarations,
including nested callback implementations, and 376 named container
fields. `line` and `end` are one-based. The filename and declaration line
distinguish repeated names such as `init` and `run`. The standalone
preview was removed before this six-file inventory.

ZLS 0.17.0 provided same-file references and definition lookups for
member accesses in the baseline consumers. The index follows top-level
function aliases in the tests. It counts each referring line once per
declaration, including uses as values and callback registrations.
`same_file_lines` contains 4,367 such lines. `other_files` contains
6,607, grouped by path relative to `src/`. All indexed source files were
checked against the Git objects, including the uninstrumented benchmark.

### Application declaration review

These are the 56 declarations in `app.zig`. Ranges use the first line
of each declaration. Nested fields have their own rows even when their
enclosing function spans the same lines. The last column names the
corresponding evidence in the [migration ledger](#migration-ledger) or
a direct check. No CSS belongs to the launcher. Mounted controls own
their presentation and hit targets.

| Lines | Responsibility | First difference from the pin and current effect | Evidence |
| --- | --- | --- | --- |
| 67, 111–123 | Native | `CodeApplication.startup` uses a log service. The Zig process hook and report helpers in `platform/log/common/processLog.zig` suppress writes to the interactive screen while file logging owns diagnostics. | `platform/log/test/common/log.test.zig` processLog case |
| 97–101 | Application | `DesktopMain.open` awaits services and DOM readiness in the pin. The terminal already owns a document. Both factories transfer the service collection, register listeners, run startup and instantiate NativeWindow before opening paths. | Desktop storage, host startup callbacks |
| 133 | Application | `WindowsMainService.doResolveFilePath` splits the position before stat. The old renderer parsed it after classification and treated the column as a model offset. The launch request now carries a UTF-16 position for the editor service to resolve against the model. | `windowsMainService.zig` local launch goto, extpath cases |
| 157 | Native | The process launcher calls `code/electron-main/app.main` and enters the renderer in process. No Electron application, OS tab group or separate renderer process is created. | Installed CLI and reload checks |
| 315 | Application | `finishWindow` consumes shutdown state and retains the serialized reload data in the caller. The next window receives it through normal startup. | Shutdown, storage and reload cases |
| 331–339 | Native | `terminalHost.suspendToBackground` releases the TTY before job control suspension and invalidates the shared window on resume. Windows has no SIGTSTP operation. | Suspend command registration and terminal lifecycle |
| 349 | Native | The renderer launcher `desktop.main.runWindow` owns profile, streams, terminal session and deferred teardown. It invokes the same `DesktopMain` as tests. Native service setup and application composition still share a process. | Host startup callbacks, first frame and input batches |
| 375, 732 | Application | `WindowsMainService.getPathsToOpen` resolves local operands before launching the renderer. Minecode requires the exact operand count and no folders. `Layout.resolveEditorsToOpen` chooses merge, diff or ordinary files. `MergeEditorInput` creates a missing output exclusively on open because the session needs a file-backed document. | Local launch comparison, reload and merge output tests |
| 847–852, 862 | Native | `WindowExtensionHost.start` handles the native catalog and process completions through `onStatus` and `onCatalogStart`. Detach precedes window destruction. | Extension transport, local extension host |
| 952, 1041 | Browser | A window clock and scheduled presentation replace browser frame timing. The first frame uses `TerminalHostLoop.render` without forcing the active tab. | First frame and input batches |
| 1049, 1055, 1057–1058, 1070–1078 | Native | `TerminalHostLoop.dispatchInput` owns text until the handler returns. `handleInput` stamps clicks, resets them on blur, scopes the event context and sends focus, keyboard or mouse input to the window. There is no desktop input receiver. | Window pointer input, decoded key cancellation |
| 1050–1054, 1066 | Application | Shutdown, merge, extension and modal runtime slots left the input receiver. Lifecycle, command and extension owners handle requests. | Merge input, extension input, dialog and global keys |
| 1056 | Native | The old refresh pointer no longer forces an editor repaint. The window presentation request coalesces input. | First frame and input batches |
| 1060 | Application | The terminal idle deadline calls `TerminalHostLoop.restore` for deferred contributions. Lifecycle barriers still order startup. | Delayed services |
| 1097–1111 | Product | Focus hints generate a press and release through window pointer delivery. The old nested call to `route` is gone. | Focus hints |
| 1118, 1443 | Browser | `route` and the mouse shortcut collapse into dispatch to the focused or captured target. Bubbling reaches the window keybinding listener. The migration ledger lists individual targets. | Window pointer input, dialog and global keys |
| 1391 | Application | Quick Input handles its focused keys. Inline completion commands use scoped preconditions in the keybinding service. | Quick Input, inline completions |
| 1425 | Product | Built-in modal editing receives the focused editor event. Multi Diff uses the active inner editor and its scroll listeners. | Extension input, editor bindings and watermark |
| 1450 | Application | Merge actions use the active result editor's scope. The old key switch no longer precedes focused controls. | Merge input |
| 1499–1504 | Product | `ModalExtensions` in `workbench.desktop.main.zig` owns mutual exclusion. VS Code has no corresponding pair of built-in modal runtimes. | Installed Vim and Helix scenarios |

### Workbench declaration review

These ranges cover the 103 declarations in the original `workbench.zig`.
The first line identifies a declaration. Multiple fields on one line
share the same finding. Evidence names refer to the [ledger](#migration-ledger)
and the [window event audit](view-audit.md#window-input-and-mounting-update-2026-12-17). Terminal input
decoding and presentation have no upstream CSS. The parts below retain
their own styles, focus targets and hit regions.

| Lines | Responsibility | First difference from the pin and current effect | Evidence |
| --- | --- | --- | --- |
| 34 | Browser | The browser supplies the main window document. `initUiWindow` creates one retained root before part creation. | First frame and input batches |
| 42–46, 51–61, 74–84, 88, 95 | Native | Electron's main loop supplies wakeups and input buffering. `TerminalHostLoop` binds the writer and keyboard to the UI host loop and owns shutdown of those bindings. | First frame and input batches |
| 65–69 | Browser | Browser frame callbacks wake automatically. The host forwards the UI window's frame request to the loop so a scheduled frame needs no new key. | Surface preparation |
| 47, 49, 114–208 | Native | Terminal process events arrive via IPC upstream. The PTY client registers its socket or Windows pipe deadline. Process IDs select the receiving instance. | Terminal panel |
| 214–220 | Native | Browser resize updates geometry. The host applies the terminal size, reports available pixel measurements and resets terminal output on resize. | Image measurements, terminal panel |
| 227–254 | Native | The browser supplies keyboard and paste events. The UI decoder consumes terminal bytes, keeping incomplete sequences for the next read. | First frame and input batches |
| 258, 267 | Browser | Browser paint follows event delivery. The old render path also prepared features. Host and fixture now present the retained UI window and the host flushes its writer. | Surface preparation |
| 293–376 | Browser | Browser selection places the caret. The old feature switch chose the caret during output. Focused controls publish relative positions for UI geometry and clipping. | List search and tree find, panel key forwarding, Search Editor |
| 396, 801–821 | Application | `ViewContainerActivityAction` observes activity. The old strip queried badges while drawing. Each mounted action now follows its own container. | Composite badges |
| 415–484 | Browser | The old strip assembled labels and measured text on paint. List and tree events update retained title controls at the placement supplied by the sidebar. | List search and tree find |
| 527, 633, 777 | Application | `PaneCompositePart` mounts and lays out the selected body. The shell used to select bodies and paint placeholders. Availability and layout now control missing-body messages. | View lifetime, empty pane messages |
| 587, 741 | Application | `EditorPart` and the mounted pane own layout and visibility. A frame no longer chooses the current group or reconstructs the workbench layout. | Editor and composite layout |
| 599 | Application | Context views and status entries own their updates. The old output pass imposed a shared overlay and status render order. | Status bar keyboard focus, notification center and toasts |
| 694, 719 | Application | `ViewFilter` and `SearchEditor` receive placement and focus through their mounts. The shell formerly selected the visible controls during paint. | Problems toolbar, Search Editor |
| 833–837, 933, 1526 | Browser | Sash hover follows hit testing and leave events. The host used to select styles by separator class. Mounted dividers own hover and capture. | Split dividers |
| 901–910, 1043, 1410–1414 | Browser | Modal keys use capture and popup presses use document targeting. The former priority chain manually picked Quick Input, dialogs and overlays. | Modal input, context menu |
| 918, 1034, 1061, 1463–1468 | Browser | Window dispatch tracks boundaries and capture, replacing manual forwarding to a drag handler. Escape cancellation still has a desktop binding. | Tab gestures, pointer boundaries |
| 956, 969, 1013, 1497–1508 | Application | Modal parts, group tabs and watermark actions take events on mounted nodes. The old shell selected a group by walking targets itself. | Modal editor, initial editor presses, watermark |
| 1083–1098 | Native | Browser image rendering uses browser measurements. Terminal reports update the image service and invalidate affected stores. | Image measurements |
| 1110–1170, 1516 | Application | `TerminalTabbedView` and terminal editors deliver focused keys, paste and surface-relative pointer input. The old host chose the terminal and routed PTY operations itself. | Terminal panel, terminal hints |
| 1199–1209 | Application | KeybindingService resolves commands with focus and context. The shell used to intercept quit and global keys separately. | Modal input, editor command focus |
| 1224–1236, 1278 | Application | Window bars now receive target events and status navigation uses focused bindings. The old shell translated window coordinates and matched keys. | Window bars, status keys |
| 1246–1268, 1282–1358 | Application | Part focus and the mounted body determine delivery. The former dispatcher selected the active composite for keys and mouse. | Sidebar and panel keyboard input, sidebar and panel mouse |
| 1381–1388 | Application | Search Editor's mounted form receives keydown and presses. Result navigation still uses the editor adapter. | Search Editor |
| 1401, 1424–1453 | Application | `BreadcrumbsControl` and its picker own keyboard focus and tree targeting. ContextView handles outside presses. | Breadcrumb input |
| 1478, 1531 | Browser | Browser editors share a document. Embedded terminal views convert cells at the editor mount and forward the event through the editor view. The old host synchronized the target and assembled a second event. | Mounted editor, editor keydown |

### Service declaration review

The 65 functions of `workbenchServices.zig` adapted service calls.
There were no styles or view nodes in this adapter. Ranges include
nested context casts. Removing the file left several callbacks at the
composition boundary in `TerminalWorkbench`. Those are identified below.

| Lines | Responsibility | First difference from the pin and current effect | Evidence in the migration ledger |
| --- | --- | --- | --- |
| 25–33 | Application | Theme selection used a shell callback to initialize themes or open extension search. Theme actions now call the theme and Extensions controllers directly. The product gallery uses Open VSX. | Delayed services, shared view lookup |
| 45–54, 60–66, 78–84 | Application | Terminal actions used to query panel geometry and control visibility through host callbacks. The terminal controller coordinates reveal, visibility, removal and layout with the panel and views services. | Terminal panel |
| 57, 69–75 | Application | Editor and panel focus used to select a terminal from the host. The active terminal surface and editor bindings provide the focused instance. | Sidebar and panel keyboard input, terminal panel |
| 114–122, 132 | Product | The in-process modal extensions use a compiled API. `builtinExtensionServices` supplies the language and configuration services directly. Window startup initializes settings before activation. | Local extension host, window-owned language registrations |
| 125–128, 137 | Product | The compiled API formerly supplied terminal launch, lookup and messages via host functions. It now borrows the terminal controller and status bar. | Extension prompts, terminal hints |
| 140–149 | Product | Built-in navigation uses editor opening and group services. Force-close and relative switching use GroupActions directly. The group releases the mounted tab through its pane lifecycle. | Group actions, extension input |
| 152–161 | Product | The compiled word hint and navigation operations used callback wrappers. Their service bundle now borrows focus hints and history directly. | Focus hints, editor history and recents |
| 192–207, 222 | Application | Main-thread extension adapters use service dependencies upstream. The port supplies a shared binding plus window-specific services. The extension hosts share IConfigurationService. The adapter takes context keys directly, and inline completion requests depend on CodeEditorWidget.hasTextFocus. | Local extension host, editor command scope |
| 210–219 | Application | Extension terminals previously reached the window for service creation, visibility and disposal. Terminal operations share the controller used by built-in actions. | Terminal panel |
| 225–237 | Application | Extension commands manipulated the active tab directly. Command registrations now resolve group operations, movement and tab index arguments. | Extension command forwarding, group actions |
| 240–246 | Application | Hover, symbol and language actions previously selected an editor in the host. Editor commands resolve their text target and language providers. | Window link and symbol callbacks, window-owned language registrations |
| 309–320 | Native | The local RPC runtime now borrows the event queue, configuration and window services. DesktopMain supplies typed endpoints once for initial startup and restarts. Detach removes the borrowed service before releasing listeners. | Extension transport, local extension host |
| 338–385 | Application | The old adapter attached workspace, status, theme and frame callbacks while constructing the Extensions view. Mounted view ownership now follows the registered container and service lifetimes. | Shared view lookup, view lifetime |
| 394 | Application | The adapter used to open the extension editor and theme the active tab unconditionally. Extension editor opening goes through the editor service and presentation follows the mounted pane. | Shared view lookup, pane input |

### Window declaration review

The following tables identify the rows of `workbenchWindow.zig` by
declaration start line in the [baseline](workbench-shell-baseline.csv).
The [callback review](#receiver-and-callback-review) covers indirect calls.
The [ledger](#migration-ledger) lists mounted behavior and tests.
A service field indicates storage. Its presence alone does not establish
that a window owns the corresponding feature.

#### Fields and service storage

| Lines | Responsibility | First divergence and current binding |
| --- | --- | --- |
| 260–271, 501–505, 516–517 | Native | The browser exposes its color scheme. The terminal theme controller adapts scheme changes and initializes the picker service. Window bindings still supply the palette. |
| 301–302, 461–462, 522–525 | Application | The old window stored core startup state alongside features. DesktopMain initializes services and Workbench starts contributions, parts and restoration. |
| 303–307, 582 | Application | ListService and tree controllers now drive the retained title control. The old window kept the query label beside both services. |
| 308–310, 333, 411–412, 455 | Native | Concrete host, storage, secrets, opener and environment bindings replace the desktop process boundary. The desktop supplies window-scoped instances. |
| 311–312, 315, 318–319, 322 | Application | Code editors register through CodeEditorService. Editors and groups expose services. Cross-editor highlights and diff commands use editor registrations. |
| 313–314, 390–392, 401–405, 426 | Application | Views and containers now follow the registries. The old window cached active lists directly. Extensions builds its lists at composite creation. Activity subscriptions belong to container actions. |
| 316–317, 366–372, 376–377, 418, 424–425 | Application | EditorPart owns groups and placement. The composition root still supplies concrete factories and editor opening services. Multi Diff resources come from registered sources. |
| 320–321, 529–532 | Application | Preferences and preview editors use editor registrations and the resolver. Native bindings still assemble the factories. |
| 323–325, 329–332 | Native | Zig allocators, the terminal view constructor and worker I/O replace ambient browser and worker facilities. The window owns the worker lifetime. |
| 334–338, 351–358, 362–363 | Application | File, text model, working copy and bulk edit operations use registered services. The local disk provider and native opener remain injected bindings. |
| 339–350 | Application | Output, Debug Console and testing use registered views. The old window retained panel instances and task terminal IDs. Task lifetime now follows the task controller. |
| 359–361, 467–471, 488–490, 499–500 | Application | Actions and keybindings use scoped services and menus. Editor targeting follows the active control. The old host selected handlers directly. |
| 373–374, 378, 393, 422–423, 539–541 | Browser | Window size, event delivery, pointer state and presentation scheduling now use the UI window and its queue. Size changes still enter through native resize. |
| 380, 395–400, 554–557 | Application | Workbench creates the registered parts. Layout supplies placement and the parts own drag listeners, tab input, menus and presentation. |
| 381, 384–386, 521, 527–528 | Application | Explorer and Outline now follow registered view creation and disposal. Breadcrumbs bind per group. The old host kept pane models and references between mounts. |
| 394 | Application | Search requests can outlive the sidebar body. The workspace search service supplies both the mounted view and Search Editor. |
| 406–409, 427–431 | Application | Status entries use StatusbarService. The old window maintained a fixed hint buffer and accessor. Editor and language status follow service events. |
| 410, 414–415, 624–626 | Application | Notifications are created during Workbench startup. Dialog capture precedes the keybinding listener. The window still supplies concrete service instances. |
| 413, 464–466 | Application | History and view state use window storage. Navigation and reopening resolve history through the service collection. |
| 416 | Native | The terminal image service supplies protocol and cell measurements and propagates changes to stores. |
| 417, 533–534, 537–538, 572, 575–581 | Application | Editor services and contributions own preview inputs, references, navigation, command targets and peek lifetime. Native link launching remains a service binding. |
| 433–441, 443–444, 583, 587–590 | Application | The original window retained the Problems view, request, picker rows, memento and filter label. Marker services outlive the view. The mounted view controls quick fixes and filter layout. |
| 442, 584–585 | Application | The panel creates Refactor Preview on demand. Placeholder visibility follows body availability and placement. |
| 445–454, 463 | Application | WorkbenchContextKeysHandler follows workspace changes. Settings apply before Ready. The desktop still supplies configuration, paths and language defaults. |
| 456–458 | Native | File watcher readiness enters the window queue. The settings binding consumes changes without inspecting state at paint. |
| 472–478 | Application | Working copies and backups feed shutdown and editor services. The window retains concrete workspace service storage. |
| 480–485, 546–548, 605 | Application | The clipboard contribution owns actions and service metadata. Native transport and terminal paste boundaries remain platform bindings. |
| 494–498, 597, 599–604 | Application | Workbench, editor groups, parts and lists now set scoped contexts from focus and selection events. The old window kept subscriptions and updated unrelated keys together. |
| 509–512, 515 | Browser | Terminal icon presentation maps registered icons to glyphs. Theme and token changes request presentation. The browser would apply icon fonts and style sheets. |
| 518–520, 543–545, 549–553 | Application | Quick Input, accessible views, context menus and action widgets use mounted controls and scoped listeners. The window still supplies concrete services. |
| 535–536 | Application | Tunnels use a registered view. The built-in extension host follows the active editor through its own subscriptions. |
| 559–561 | Application | Contribution registration uses the common entry point and extension points. Window storage holds the enabled declarations and registry bindings. |
| 564–571, 573–574, 586, 591–596 | Application | Language registrations now follow editor contributions and language owners. Semantic tokens subscribe to theme events. The desktop still assembles language adapters. |
| 598 | Product | Minecode focus hints use the mounted target and window command context. |
| 606–607, 610–612 | Application | Terminal service, suggestions, input and tabbed presentation follow terminal controllers and mounted instances. Focus determines the command target. |
| 608–609 | Native | The native PTY host supplies process readiness to the terminal service. |
| 629–630 | Application | The old PreviousState paired serialized groups with a factory registry. DesktopMain supplies the restoration payload and an initialized registry before opening the groups. |
| 613–622 | Application | Git activation, model, revision provider, publish commands, SCM and Quick Diff used to share window storage. SCM mounts independently of activation and Git owns its provider and commands. Workspace trust mediates activation. |

#### Construction, startup and teardown

| Lines | Responsibility | Original callback or method and current binding |
| --- | --- | --- |
| 635, 1545, 1564–1600 | Application | `init` and `startup` supplied six feature-aware hooks to Workbench. DesktopMain opens the window and supplies registries. Workbench starts services, contributions, serializers, context handling, listeners, parts, layout and restoration through typed dependencies. |
| 730, 1020–1026, 1109, 1139 | Application | Focused terminal lookup, rename and panel transfers used the whole window. The terminal controller supplies a single set of tab operations for the context menu and drops. Its panel geometry excludes the outer glyph border. |
| 963–972, 1445–1463 | Application | Markdown and link handlers lazily reached through the host for clients, workspace and editor lookup. The language adapter, editor service and opener service now handle resolution and side placement. |
| 983, 1014, 1074, 1102, 1115, 1420, 1676 | Browser | Layout, overlay document, hover reset and frame callbacks used the shell. The UI window supplies presentation, pointer boundaries and retained nodes. Layout still converts terminal geometry. |
| 999, 1362, 2155 | Application | The window initialized a custom status hint and forwarded messages into it. StatusbarService now owns the entry. |
| 1058, 1066, 1092, 1121–1133, 1145–1157 | Application | Editor open, breadcrumb focus, activation, transfer and empty group cleanup came through the shell. Registered group actions and editor opening own targeting. The composition root binds the tab control, opening service and native focus for group operations. |
| 1084, 1414, 1778 | Application | Global context and focus updates previously ran through window callbacks. Groups, parts and scoped services now deliver the corresponding changes. |
| 1189–1240 | Application | Git requested files, working text, revisions, refresh, input and resource selection directly from the host. The extension model and command contribution resolve resources. File events and SCM subscriptions deliver changes. |
| 1271–1321, 1402–1408, 1427 | Application | Editor, comparison and merge setup used window configuration callbacks. EditorOpening supplies IConfigurationService to the file diff and MergeEditorInput. MergeEditor.setInput binds the active result and still uses the concrete result tab for disposal. |
| 1338–1351 | Application | Working copy changes and close requests entered through tab callbacks. EditorOpening now resolves the requested group, forwards preserve-focus to group close and holds working copy references through WorkingCopyService. Final disposal remains a concrete group binding. |
| 1475–1509 | Application | Window callbacks supplied peek lifecycle, model lookup and reveal. ReferencesController, navigation actions and Outline services now follow editor and model events. |
| 1608–1616 | Application | Notification callbacks directly requested frames, focus and link opening. The notifications factory supplies the registered list controller with editor and opener services. |
| 1625, 1645–1651, 1684 | Native | Native listener and service registration also installed history callbacks. Desktop bindings precede startup and history uses the editor service and group navigation. |
| 1858, 2166 | Application | The host handled preview completion and destruction. PaneCompositePart owns the Refactor Preview body and releases it on teardown. |
| 1879–1908 | Application | Restore once supplied serialized groups and a file serializer directly. Editor restoration runs after registration. EditorOpening configures restored inputs. |
| 1914, 2171, 2541 | Application | Shell construction and shutdown mixed service and feature lifetimes. Concrete storage still requires ordered construction and teardown. Contributions and registered bodies dispose their own state. |
| 2039, 2059–2141 | Application | `initExplorerContainer` assembled Explorer, Outline, Changes and Graph with focus and menu callbacks. ExplorerViewPaneContainer, OutlineView and SCMContribution now mount these views through registrations. |
| 2262, 2485–2498 | Application | Quick Access, dialog visibility and Search activation used window helpers. Quick Input, dialogs and Search have service bindings. Window convenience methods remain. |
| 2345–2353 | Application | See the [service declaration review](#service-declaration-review) for the three remaining extension composition methods. |
| 2357, 2371, 2440–2455 | Application | The window overrode commands and installed argument wrappers for reopening and Markdown rename. Action and extension registrations supply command handlers through the common entry point. |
| 2463 | Native | Menu error reporting still enters through the composition root. |
| 2468 | Application | ContextMenuService resolves defaultMenuStyles and updates the open popup on palette and icon events. |
| 2506 | Native | Background tokenization uses explicitly supplied worker I/O. |
| 2523–2533 | Browser | Title and filter labels used to be detached by the window. Retained controls release their own nodes. Selection still detaches from the window document. |

#### Workspace, panels, tasks and terminals

| Lines | Responsibility | Original methods and current bindings |
| --- | --- | --- |
| 2766–2787, 2804–2820, 3185–3256 | Application | The window toggled and selected sidebar activities, estimated preferred width and reported visibility. Layout, SidebarPart and PaneCompositePart own geometry, visibility and mounting. Desktop methods still prepare the workspace and reveal composites. |
| 2795–2799, 4316–4323 | Browser | Terminal cell geometry substitutes for client rectangles. Part placement drives editor and terminal resize before paint. |
| 2831, 2850–2865, 4359 | Application | Open-path checks and workspace replacement previously selected feature recipients in the window. ConfigurationService swaps the workspace and reloads its models before folder notifications. The desktop still prepares folder descriptors, resets the view workspace and opens launch targets. |
| 2933–2986, 3044 | Application | Settings, defaults and keybindings use the configuration and keybinding services. Initial settings precede Ready. ConfigurationService owns SettingsWatcher and updates profile paths in place. Desktop bindings still initialize the service and wire editor options. |
| 3039, 3270–3316 | Browser | The old window selected a part on Tab. Focus now follows the mounted node, the UI default action and focus events. Commands can still explicitly focus a part. |
| 3096, 3172–3179 | Native | Watcher batches enter through the disk provider and file service. The window reports watcher diagnostics. History and language services observe files independently. |
| 3142–3165 | Application | Shared working documents and registration use working copy and model services. EditorOpening and resolver entries hold independent references to the same registration. Multi Diff retains unchanged file identities across resource updates. |
| 3331–3383, 3753 | Application | Problems previously assembled diagnostics, located models and changed range highlights through the shell. The panel mounts MarkersView, which follows markers, active editor and selection. |
| 3397–3519 | Application | The window kept outstanding requests, actions and picker labels. MarkerViewModel now waits for the model, cancels requests and releases results. QuickFixAction signals the picker. |
| 3536–3608 | Application | Problems mode and filter persistence moved from window getters and setters to the view and its memento. Applied filters update context after projection. |
| 3627–3664, 3738 | Application | Show, hide and toggle now use views and pane composite services. Visibility and focus follow the mounted body. |
| 3715–3734 | Application | Progress and output previously called window refresh and channel helpers. OutputService follows view visibility and task output is created lazily. |
| 3759–3767, 4077–4114, 4122–4171, 4192–4277, 4282 | Application | Terminal service creation, panel and editor transfers, focus, rename, paste eligibility and instance commands use terminal controllers. PTY sizing comes from terminal surfaces. A launch adapter still opens a profile in an editor. |
| 3784–3870, 4044–4061 | Application | The shell installed tasks, attached extension services, chose configuration paths and maintained recents. The delayed task service resolves configuration when used and owns task lifetime. |
| 3875–4038 | Application | The old task host opened links, resolved variables, tracked reusable terminals and forwarded task output and termination. Task bindings now use the terminal controller, editor and output services. |
| 4071, 4118, 4287–4309 | Native | The PTY backend starts processes and delivers exit status. The terminal controller disposes exited instances and updates terminal UI. |
| 4335–4354, 4365–4374 | Application | Pane lifetime, lookup and active input follow EditorPart and group models. Concrete window helpers still expose these to callers. |

#### Languages, Git and editor opening

| Lines | Responsibility | Original methods and current bindings |
| --- | --- | --- |
| 4385, 4797–4808 | Application | The old activation method installed language providers and decorated current panes. Editor registrations follow CodeEditorService and marker events, including editors inside Multi Diff. |
| 4523–4563, 4697–4703, 4791 | Application | Provider command execution, links and inlay menus used a window callback with its own retained label. Commands, navigation and opener services supply those operations. |
| 4630–4640, 4814–4858 | Application | JSON, Markdown and declarative defaults formerly queried window configuration helpers. Language adapters follow workspace and configuration events. Extension registration and defaults still have desktop bindings. |
| 4646–4674, 4738–4786 | Application | Sticky definition lookup and peek ownership used window state. Definition navigation and ReferencesController own pending work, model changes and disposal. |
| 4862–4870 | Native | The JSON process launch and cancellation belong to the language runtime. The desktop supplies access to the client. |
| 4888–4950, 5006, 5095 | Application | The shell activated Git, registered revision reads and refreshed status. The extension activates separately from SCM mounting. The provider and model own repository lifetime. |
| 4963, 5101–5139, 5187–5193 | Application | Changes and Graph formerly called the window for group changes, resource commands, refresh, commit and navigation. SCM commands and the Git command contribution supply these handlers. |
| 5016–5024, 5085 | Application | Desktop comparison launch uses editor opening and diff inputs. Revision comparison uses live or virtual models. Neither consumes a pager stream. |
| 5026–5056 | Native | Comparison file reads require owned paths, worker I/O and cleanup. File launch still supplies those bindings independently of the patch parser. |
| 5145–5181 | Application | The shell mounted, rendered and selected input for Changes and Graph. SCMContribution registers the model and a composite factory. The first open creates both lists and attaches menus. |
| 5201–5243 | Application | Configuration, URI conversion and Extensions setup used concrete window helpers. Desktop bindings still supply the extension service. Part and view storage own visibility and restoration. |
| 5250–5262 | Application | Window wrappers recorded and navigated locations. Registered commands resolve the history service and use the group's navigation host. |
| 5266–5287, 5300–5304, 5329 | Application | EditorOpening owns resource matching, preview options, group choice and pending opens. ImagePreviewPane uses its bound input. The window still exposes path helpers. |
| 5293, 5314 | Native | Worker creation and cancellation use the owning window's I/O and event queue. Editor and image requests detach before teardown. |
| 5308 | Application | StatusbarService supplies hints to callers formerly using the shell. |
| 5336–5369, 5473–5502 | Application | The old window dispatched provider actions and notified extensions of keys. Symbol navigation uses editor services. BuiltinExtensionHost subscribes to the focused text editor. |
| 5403–5440 | Application | URL and side editor routing used a window callback. LinkDetector and the Markdown adapter supply target and column preferences through the opener. Native launching remains a boundary. |
| 5509–5565, 5581–5609, 5618–5642 | Application | GroupActions and editor commands now select, move and close editors through groups. MultiEditorTabsControl selects the mounted group and calls GroupActions. The window index helper is gone. Desktop helpers still expose pane focus and some close operations. |
| 5570, 5614 | Application | Group focus events update the active editor. The desktop still supplies a concrete pane destruction callback. |

#### Group operations, presentation and input

| Lines | Responsibility | Original methods and current bindings |
| --- | --- | --- |
| 5646, 6316–6321, 6627 | Application | Explorer reveal and active container lookup use sidebar and workspace services. Desktop helpers still expose container and folder lookup. |
| 5653–5670, 5849, 6282–6286 | Application | Split, copy, move and expand use GroupActions and EditorPart. Group geometry is available before the active group event. |
| 5674–5731, 5836–5844, 6272, 6290–6300 | Application | Transfer and tab disposal used window callbacks for drag cleanup, layout, copied pane setup and focus. EditorPart owns removal and transfer. EditorDropTarget uses the same group transfer bindings as actions. EditorOpening configures copied files and the terminal controller copies terminal inputs. Source group move events cancel drags. The part has a narrow capture cancellation interface for closes and group removal. The group releases tab control and working-copy registrations before destroying a discarded pane. History listens to the pane disposal event. EditorGroupView.focus activates the group through EditorPart. Moves, splits and dialog completion no longer call a desktop focus function. |
| 5737, 5768–5823 | Application | EditorGroupView coordinates dirty confirmation. EditorPart supplies group membership, drag cancellation, focus restoration and error reporting to the pending operation. The group releases the pane and uses the native focus binding. |
| 5743–5754 | Product | Modal extension force-close bypasses dirty confirmation. GroupActions cancels drags and closes within the captured group through the same EditorPart close path. |
| 5828 | Application | Reopening closed editors resolves the history service in the registered action. |
| 5853–5910, 6582–6613 | Application | The old window refreshed unrelated context keys on focus, list, scroll and activity events. Scoped services, parts, lists and tree controls now update their keys. Desktop dialog and part focus bindings remain. |
| 6005–6009, 6056–6195, 7110 | Application | The shell used to refresh all open views on a theme change. WorkbenchThemeController and the icon presenter deliver theme changes to consumers. The controller registers theme sources and installs document colors before publishing the palette. |
| 6014–6048, 6203–6221 | Application | KeybindingService and editor scopes resolve removals, overrides and command context. WindowKeybindings subscribes to the profile and supplies both resolvers. The desktop binds the active editor lookup. |
| 6242–6248, 6894 | Native | Reload, shutdown and suspend requests cross the desktop lifetime boundary. |
| 6254, 6305–6311, 6353 | Browser | Sash cancellation and hover clearing follow capture and leave events. The desktop still cancels pointer interactions. EditorDropTarget clears tab and breadcrumb hover at drag start. |
| 6328–6334, 6926 | Application | Title controls and ViewPaneContainer resolve scoped actions. MultiEditorTabsControl reports action failures through the status service. |
| 6358–6376 | Application | The editor watermark subscribes to visible shortcut changes. Its controls receive events through the mounted group. |
| 6382–6503, 6534–6539 | Product | Minecode focus and word hints used to enumerate targets and apply actions in the window. FocusHintsController remembers the focused layout part before the overlay takes DOM focus. It uses the active editor group for word positions and reads visible targets from the panel, sidebar and status bar. |
| 6514, 6550 | Browser | The window used to dispatch to a second focused document. Mounted controls now receive keyboard events from the UI window. The desktop retains part focus requests. |
| 6636–6706 | Application | Layout controls part visibility, centered layout and zen mode. Terminal focus callbacks select the corresponding mounted part. |
| 6736, 7022 | Application | BreadcrumbsControlCollection owns group binding and input context. The host formerly created a single control and handled return focus. |
| 6740–6795 | Application | Editor resolver and registered reopen actions handle editor overrides and side placement. The editor resolver derives unnamed patterns from the shared model’s language service. |
| 6805–6814, 6935–6981, 7011–7017, 7616 | Application | Outline creation, visibility, rendering, symbol filtering, position and focus used shell lookups. OutlineView and OutlinePane follow the active text control, workspace configuration and model service. |
| 6831–6835, 6877, 7006 | Browser | The UI window schedules presentation and supplies a shared overlay document. Resize updates part placement. |
| 6855–6872, 6883–6887, 6901 | Native | Terminal border and pointer capabilities are supplied by the desktop. Controls use the shared pointer service. |
| 6906–6920, 6931, 7609 | Application | ExplorerViewPaneContainer creates and disposes the view. The old window mounted its body and fetched the active instance for input. |
| 6987, 7028–7034 | Application | Testing and navigation resolve the current editor and open locations through editor services. |
| 7041–7073 | Application | Keybinding labels, default content and accessibility actions use service lookups and the mounted Accessible View. |
| 7078–7099, 7115–7149 | Application | History scope and exclude patterns, file search settings, container focus, popup cancellation and errors were supplied by shell functions. History and Quick Access use their own service bindings. Quick Access construction still lives in the window. |
| 7157–7191 | Application | The window tracked synchronous completion, errors, result ownership and picker cleanup for a marker. MarkerViewModel and QuickFixAction now own requests and results. |
| 7197–7272 | Application | Problems used window callbacks for workspace filtering, sibling tests, editor selection, mode and focus. The mounted view follows configuration, editor and marker events. |
| 7278–7311 | Application | Status entries and command service handle messages, commands and return focus. A concrete editor focus callback remains for transfers. |
| 7322–7418 | Application | TypeNavigationController and tree find handle capture, query changes, termination and focus. The window no longer routes keys by querying their visibility. |
| 7424–7456, 7550–7564 | Application | Editor targeting, keybindings and global commands resolve through scoped services. The built-in host receives the focused control's original event. |
| 7468–7527 | Application | Clipboard actions and PostEditWidget own copy, cut, paste, edit type selection and dismissal. Native clipboard transport remains separate. |
| 7534–7540 | Application | Markdown references use the active text editor and references provider. |
| 7575–7598 | Native | Owned path copies and the worker environment follow the lifetime of the native options and background work. |
| 7623–7630 | Application | The two SCM input adapters looked up Changes and Graph on the concrete window. The registered panes now own both lists. |

### Pager declaration review

The ranges below refer to declaration lines at `77bfe5bd2`, including
fields used by the named methods. They cover the 42 declarations in
`pager.zig` and 24 in `pagerDiff.zig`. No CSS or browser widget is
registered for either protocol. The editors they open use the ordinary
diff, Multi Diff and text editor views.

The pinned CLI (`src/vs/code/node/cli.ts:274`) handles redirected stdin
with a dash argument. `platform/environment/node/stdin.ts` checks the TTY,
chooses a temporary path and queues decoded appends for another process.
Minecode selects an interactive session with `--pager`. Its native binding
is [stdin.zig](../src/vs/platform/environment/node/stdin.zig). The rest
of [Page](../src/vs/workbench/contrib/files/browser/pager.zig) implements
Minecode product behavior.

| pager.zig | First difference and effect | Coverage |
| --- | --- | --- |
| 18–51 | `Input.openFor` reads before acquiring the controlling keyboard. `stdin.read` maps EOF to zero. Empty or redirected streams bypass the workbench. `deinit` releases the keyboard and buffer. | `stdin.test.zig`, installed redirected and empty input |
| 55–74 | `Text.decode` accepts incremental UTF-8 and removes ANSI controls, carrying CR across reads. Only the displayed copy is normalized. | Split UTF-8, CRLF and escape test in `pager.zig` |
| 90–109, 111–149 | `Page.open` creates a read-only generated resource and a wait invocation from the first chunk. `deinit` releases snapshots, input, scratch storage and text after stop. | Focused modal editor and streamed comparison tests in `app.test.zig` |
| 153–205 | `start` issues one read. `readNext` posts to the window. `complete` passes failures to the host. `consume` appends before issuing another read and checks the active editor after parsing. | Installed stream before EOF, late editor switch regression in `app.test.zig` |
| 207–253 | `prepareComparison` submits completed text to Git. `snapshot` keeps both sides alive. `openComparison` selects a single diff or transient Multi Diff. | `git-pager.e2e` checks both sides and file headers |
| 255–286 | `onActive` retargets the wait only for the requested input. `closeStream` keeps the commit message available. `stop` detaches both tasks and cancels outstanding work. | Git caller exit and rename metadata, separate PTY quit with an open writer |

The pin registers `git.viewCommit` in `extensions/git/package.json`.
`commands.ts:5121` resolves the commit, first parent or empty tree,
then calls `diffBetweenWithStats` and passes URI pairs to
`_workbench.openMultiDiffEditor`. It has no stdin patch parser or
corresponding parser tests. All the following are Minecode product
behavior in [patch.zig](../src/extensions/git/src/patch.zig). The four
parser tests there run independently of editor and terminal services.

| pagerDiff.zig | First difference and effect | Coverage |
| --- | --- | --- |
| 11–71 | `Range.parse` and `hunk` reconstruct both sides from counts, context and missing-newline markers. | Zero-context and missing-final-newline cases |
| 75–106 | `fileName` decodes quoted Git labels for virtual resources. The paths never select a file to read. | Quoted labels and additions/deletions |
| 108–142 | `localBlob` reads a named local object with lazy fetching disabled. `apply` rejects a mismatched base. | Zero-context application and installed Git comparisons |
| 144–208 | `parseFile` pairs paths and hunks. With no base, shared hunk headers separate partial snapshots. | Partial snapshots, additions, deletions, binary and incomplete input |
| 211–248 | `isCandidate` and `commitId` restrict recognition to Git patches and commit headers. `commitLabel` validates the medium format and uses the default seven-character prefix without reading Git configuration. | Decorated commit header and mixed output |
| 250–279 | `parse` skips `pureRename` sections only for a commit. The original editor retains that metadata. Unsupported output stays text. | Pure rename test and installed Git show |

### Receiver and callback review

The [reference review](workbench-shell-references.csv) joins to the
original index by file, declaration line and name. It lists the 440
declarations with a generic candidate, a function used as a value or
a call through the scheduler field. A dot in a path column means the
declaration file. Other paths are relative to `src/` at `77bfe5bd2`.

The review followed the type arguments at all eleven `tui_tests.zig`
instantiations, both `extension_host_tests.zig` instantiations and
`workbenchTestServices.TestWindow`. The alias in `tui/workbench.zig`
points at `workbenchWindow.TerminalWorkbench`. The adapter tests,
Helix and Vim settings helpers and Hints pass that type through the
fixture, including their `anytype` parameters. Of 1,098 candidate lines,
1,092 use the concrete window and five use the terminal module passed
to Hints. These include 436 function references and 661 field references.
The excluded line is `workbenchTestServices.zig:21`. It creates the
`ui.Window`. Line 27 constructs the workbench. All 132 generic uses of
`commands` name the field at line 467, not the nested field at line 4552.

Of the 4,475 indexed references to functions outside the generic column,
4,087 use call syntax. The other 388 span 344 declarations. They comprise
228 assignments to named slots, 99 inline struct methods selected directly
after their definitions, 52 callback arguments and nine aliases. The
aliases include the two test render helpers and the benchmark. The
`closeActive` and `requestFrame` pairs in `workbenchServices.zig` bind to
different local adapters. `TerminalHostLoop.resize` at `app.zig:1015`
binds to `workbench.zig:214`. The frame scheduler's `request` field is
invoked at `workbenchWindow.zig:6832`, installed at `workbench.zig:66`
and replaced in the test at `tui/workbench.test.zig:9401`.

This is a source index. It cannot establish every runtime target of a
vtable, callback or generic call. Thirty-three declarations have no
recorded reference or candidate. All 33 are in `workbenchWindow.zig`.
A separate whole-word search of the baseline Zig sources found no other
code use for 20 names. For the other 13, the matches were on different
receivers. They included editor group actions, History, Terminal actions,
JSON runtime, Search and image editors. For example, `previousEditor`
at line 5634 delegates to `GroupActions.previousEditor`. The call on line
5635 refers to the action. No direct caller of those
33 declarations was identified. A blank cell cannot rule out dynamic
use. Confirm call paths and lifetimes before closing a migration.

### Downstream callback sites

[Invocation index](workbench-shell-invocations.csv) records source locations
at `77bfe5bd2`. Join `file`, `line` and `name` to the declaration index.
`binding_file` and `binding_line` identify the assignment. `via` records
intermediate references such as an optional function unwrapped into a
local. `invocations` groups calls by path relative to `src/`. These are
possible call sites per binding. They do not establish runtime frequency
or ordering.

The 52 bindings in `workbenchServices.zig` have 113 call sites. The
extension host forwards the status callback to Accounts at
`extensionHostAdapter.zig:809`. The theme getter reaches the list through
`extensionsViews.zig:810`. The two frame requests serve the extension host
runtime and the Extensions view respectively. Detaching the view releases
its attachment at lines 385–392 of the services file. No invocation was
found for the `close_path` binding at line 296.

The window assigns 253 named slots. The 510 binding-to-call entries
count shared dispatch sites once for each binding that uses them. For
example, the four sidebar panes reach the same section mount and render
callbacks. The fixed header has separate calls. The collector's
`resource_open` comes from the task service's `is_resource_open`.
Git resource actions call the contribution's `refresh_resources`
through `commands.zig:400`. Its repository refresh has a different
entry at line 2136. The GitHub publish status callback belongs to
`extensions/github/src/commands.zig`.

No invocation was identified for the Changes pane's `status` or the
Outline pane's `active_resource` and `is_symbol_visible` slots. The
Graph pane does use its own status callback. The index distinguishes
the extension editor callback declared in the services file from its
binding at `workbenchWindow.zig:5227`.

The complete index has 388 binding rows. The other 83 cover subscriptions,
callback arguments, inline functions, test and benchmark aliases and
terminal integration. For subscriptions, `via` records publishers and
`invocations` records the final typed call in the emitter. The raw
listener dispatch is at `event.zig:94,110`. Configuration subscribes to
`change_emitter`, which publishes workspace and user changes at
`configurationService.zig:292,504`. The Quick Fix picker defers cleanup
until the accept handler returns and also cleans up on dismissal.

Eight rows have no in-tree call recorded. Four are the unused slots
described above. The other four enter Zig's standard library through
`std.Options.logFn` or `std.Io.concurrent` (two pager reads and comparison
preparation). The dispatcher calls a handler directly without a scheduler
or through WorkerIo with one. Paths starting with `../ui/` are relative to
`src/` too. These rows describe dispatch possibilities, including tests.
They do not prove execution, disposal order or coverage of every branch.

## Command and interaction captures

The [command changes](workbench-command-changes.csv) compare `77bfe5bd2`
with `780a82a4a` on macOS arm64, Zig 0.17.1. Two temporary source
exports ran the same TUI probe in Debug with `-Dfast-dev -j2`. Each
created an empty 110×24 TestWindow. The probe called
`commands.menus.getMenuItems` for every registered menu ID before
opening `workbench.action.openDefaultKeybindingsFile` and reading the
editor model. Conditions use `Expr.serialize`. Registration order
within each menu and file order for shortcuts are zero-based. The CSV
omits identical rows, comparing them with multiplicity and ignoring
index shifts. Changed rows appear once per revision. Submenus have
no command precondition, alternate or hidden flag in this capture.

| Surface | Baseline | Candidate | Observed change |
| --- | ---: | ---: | --- |
| Menu IDs | 31 | 38 | Seven new menus |
| Menu rows including CommandPalette | 728 | 775 | 47 additions and 12 replacements |
| Default keybindings | 343 | 382 | 39 additions and four changed conditions |
| Registered command fixture | 800 | 823 | 23 additions and three replacements |

All original menu and item ID pairs and command and key pairs remain.
Unchanged rows retain their relative order. The Markdown shortcuts now
exclude notebook focus and the toggle also guards terminal focus. The
Problems shortcuts use the registered view visibility key. These are
registration snapshots. They do not establish visibility, precedence or
handler behavior in every possible context.

The [palette fixture](../src/tui/fixtures/workbench-palette.jsonl)
also captures commands outside the palette. The 80×24 test takes
picks before and after opening `palette.txt` containing `palette`.
The empty window now has the same default tab setting as an editing
window. The precondition on Show Multiple Editor Tabs excludes the
command from both lists until a different tab mode is selected.
The registration metadata for both breadcrumb focus actions and
`rerunSearchEditorSearch` changed. The [frame fixtures](../src/tui/test/golden/)
for the empty window, workspace and dirty close dialog are byte-identical
to the baseline. The latter two now request a 28-column sidebar explicitly.
At 80 columns the new default is narrower. The cases in
`src/tui/workbench.test.zig` define the exact file contents, settings
and input sequences.

The startup probe in the same suite observes Ready, user settings and
native listeners before contributions, editor serializers before context
keys and mounted parts, and native window construction after startup.
The shutdown cases cover outstanding restore callbacks and Quick Diff
disposal while its editor is still alive. The application test checks
session persistence between willShutdown and didShutdown. Tab body
focus, strip insertion, cross-group moves, sash release and cancellation
are asserted by the cases indexed in the [view audit](view-audit.md).
These assertions cover specific transitions. They do not trace every
object's lifetime.

## Direct importers

These are explicit Zig imports. Paths here are relative to `src/`, with
`desktop/` standing for `vs/workbench/electron-browser/`.

| Module | Production | Tests and benchmarks |
| --- | --- | --- |
| `desktop/terminalWorkbench.zig` | `desktop/terminalHost.zig`, `desktop/desktop.main.zig` | `tui/workbench.test.zig`, `tui/gitTestFixture.zig` |
| `desktop/terminalHost.zig` | `desktop/desktop.main.zig` | `tui/app.test.zig`, `tui/benchmark.zig`, `tui/test/goldenFrame.zig`, `tui/windowTestFixture.zig`, `tui/workbench.test.zig`, `tui_tests.zig`, `extension_host_tests.zig`, `vs/workbench/test/browser/workbenchTestServices.zig` |
| `desktop/desktop.main.zig` | `main.zig`, `vs/code/electron-main/app.zig`, `desktop/terminalWorkbench.zig` | `tui/app.test.zig`, `tui/benchmark.zig`, `tui/workbench.test.zig`, `vs/workbench/test/browser/workbenchTestServices.zig` |
| `desktop/window.zig` | `vs/code/electron-main/app.zig`, `desktop/desktop.main.zig`, `desktop/terminalWorkbench.zig`, `vs/workbench/contrib/files/browser/pager.zig` | `tui/app.test.zig` |

The pager and application use the invocation data from `window.zig`.
They do not construct a second NativeWindow. The two entries for the portable
Workbench in `scripts/workbench-imports.txt` are the desktop composition
entry and the generic workbench test fixture.

## Method review for testing and repository activation

The baseline lines here refer to `workbenchWindow.zig` at `77bfe5bd2`.
The corresponding TS paths below start in `src/vs/workbench/` unless
they name an extension. These are application responsibilities. The
native adaptations are the in-process activation call, terminal view
factories and URI conversion.

| Baseline method | First difference from the pin | Current owner and regression coverage |
| --- | --- | --- |
| `openTestingLocation` (6987) | The old host opened a local file, selected the whole range and focused the editor. `contrib/testing/browser/testingExplorerView.ts` handles tree open on a leaf with a URI and requests preserved focus. `testing.contribution.ts` uses the command, stat and opener services. | The command uses the test ID and original range start. `testingExplorerView.test.zig` opens an encoded path and checks parent, leaf, caret and tree selection. `platform/opener/test/common/opener.test.zig` covers the colon fragment. Decorated positions, filter reveal and error peeks are open. |
| `activateGit` and `activateGitWithHelpers` (4892, 4896) | The window assembled the model, services and registrations. The Git manifest depends on Git Base. `api/common/extHostExtensionActivator.ts` resolves dependencies and reuses previous activations. | `WorkspaceExtensions` supplies the fixed compiled order and `BuiltinExtensionRegistry` owns activation stores. `extensions/git/src/test/smoke.test.zig` checks a repeated request and disabled/enabled transitions. The compiled path omits the folding contribution without language services. |
| `registerGitFileSystem`, `gitOpenDocuments` and `deinitGit` (4927, 4931, 4943) | Window cleanup coupled view teardown to provider lifetime. `extensions/git/src/fileSystemProvider.ts` registers a read-only filesystem, listens to model changes and retains open documents during cleanup. `api/browser/mainThreadSCM.ts` disposes input listeners before repository disposal. | `GitExtension.configure` and `stop` own registration and cancellation. The model resolver supplies open-document identity. `Repository.unregisterSourceControl` releases input and Quick Diff registrations. The smoke cases check URI discovery, read-only snapshots, a draft across remount and disabling Git. |
| `initSCM` (4950), `scmChangesMount` (5145) and `scmHistoryMount` (5166) | Startup created the views before discovery. `contrib/scm/browser/scm.contribution.ts` registers descriptors. `browser/parts/compositePart.ts` creates the composite on demand. `services/views/browser/viewsService.ts` resolves an active descriptor before opening the view. | `SCMContribution.bindServices` binds events and registers a factory. `createComposite` mounts the panes. `services/views/test/browser/viewsService.test.zig` exercises command and direct opens, repeated opens, disposal and Escape. The mounted Graph still follows its provider while hidden. The pin clears visibility subscriptions and creates its tree view model when visible. |

The pinned Testing view tests cover shortcut focus. The local Enter case
also covers shutdown with the tree still focused. The Testing stylesheet
(`contrib/testing/browser/media/testing.css`, lines 76 and 106) controls
row action visibility. The SCM stylesheet (`contrib/scm/browser/media/scm.css`,
lines 190–205) uses focus and selection to style graph SVGs. Neither
stylesheet determines activation order. The lifecycle tests above do
not establish visual parity for row actions or graph strokes.

### Configured language associations

The baseline `workbenchWindow.zig:453` supplied a group-backed binding.
The pinned `WorkbenchLanguageService.updateMime` registers patterns and
fires the language change event. Minecode gives each shared document a
language registry. The old loop missed models without a tab and applied
the same change once per split. `ConfiguredLanguageAssociations` observes
model publication and reads the model service once per configuration
change. `EditorDocument.applyFileAssociations` owns the pattern strings,
resolves the MIME type and notifies the registry before detection.
`configurationService.test.zig` checks that an open file and an unmounted
reference receive the same pattern and immediately lose it on removal.

### Group pointer and Tab dispatch

In `editorGroupView.ts`, `layout` assigns the editor container its own
bounds under the title. `focus` focuses the pane and then fires the group
event. Browser mouse handlers register on their view nodes. The terminal
formerly walked from the hit node to a group CSS class, searched every
group for that node, then subtracted the group origin and title rows.

The group handles activation and sequential focus. The old
`onPaneMouse` intercepted events before the target and discarded document,
target and trust information. Like `DiffEditorWidget` and
`DiffEditorItemTemplate` in the pin, the two editors now mount under the
same parent. Diff controls handle the sash, overview, inline deletion
and gutter before the event reaches a side. Multi Diff handles the outer
scroll position, item activation and binary action. Header buttons run
their own listeners. The widget removes its listener when unbound.

`MouseHandler._createMouseTarget` in the pin uses the event target and
last render data. Repainting on pointer lookup replaced a gutter cell
during capture. Repainting while handling the move then lost the hover
path needed for leave. The terminal now retains the window target through
both steps. `contentHover.test.zig` checks trusted moves on both sides,
settings changes, leave and text selection. The Git smoke cases exercise
the gutter, virtualized editor and disclosure button. Direct widget
tests can still supply local samples without a document event.

In the pin, `SearchEditor.createEditor` mounts the query and result
containers as siblings. `SearchWidget` emits `onDidToggleContext`, which
reruns the query without resetting the cursor. The native query and results
share a top inset instead of the flex column in `searchEditor.css`. Group
focus could detach the toggle during capture and cause the results handler
to claim its press. Results now use the ordinary mounted editor listener.
The form receives its own press through the retained path. The test in
`searchEditorModel.test.zig` verifies focus, context count, pending work
and the resulting lines.

The same group owns the native Tab default after bubbling. It offers
focus to the pane first and uses `BaseFocusAction` in `navigationActions.ts`
for part traversal when Tab moves focus. The terminal uses this default
for the browser’s sequential focus step. `textEditorPane.test.zig` covers
resource-specific and global focus mode. `workbench.test.zig` checks
cancellation by an editor keydown listener.

### Markdown preview input

The old pane adapter translated the group rectangle and called the
preview delegate even when the window had already targeted its body.
The pin registers document listeners in
`extensions/markdown-language-features/preview-src/index.ts` for links
and double-click source navigation. Its `preview.ts` message handler checks
the active resource. These handlers depend on the target and the current
preview, independently of how the theme styles the link.

The mounted preview receives the original event.
`ViewBody.mountWithListener` preserves the
listener on reparenting. `Surface.onMouse` rejects an obsolete body after
a source switch. Only the extension translates virtual row coordinates.
The window resolves the pointer from the rendered link or text box.
The mounted preview cases send presses, motion, releases and wheel events
through the window. Browser navigation and OS selection are represented
by the opener service and virtual selection provider.

### Markdown preview configuration

Baseline `workbenchWindow.zig` stored the manager and registration at
417 and 532. Profile changes detached and reattached the settings listener
at 2887, 2949 and 3024. The pinned `extension.shared.ts` registers a
workspace configuration listener with the preview provider. The pinned
`previewManager.ts` updates the previews and `previewConfig.ts` reads
settings for each source URI. This is extension behavior.

The previous manager loaded window settings once for all tabs. Switching
the source of an unlocked preview reused the last file’s options.
`previewManager.zig` now subscribes through the shared configuration
interface at provider registration and disposes the listener with the
manager. Opening, switching and updating use the source document’s path.
The resource test in `previewConfig.zig` uses two folders with the same
filename. The mounted case in `preview.test.zig` changes and resets scroll
sync. Webview font and style options remain outside the cell renderer.

### Registered pane pointer handlers

At `workbench.zig:1061` and `:1478`, the shell queried the current tab
for the pointer and sent another event with group-relative coordinates.
The registered pane interface no longer accepts a mouse or pointer callback.
Settings, Extension Details and Image Preview use body listeners.

* `contrib/mediaPreview/browser/imageViewer.ts` registers press, click and
  wheel listeners in `_registerListeners`. The old terminal path zoomed on
  press based on the workbench focus flag. It could zoom when switching
  groups and used the next preset for each modified wheel sample.
  `ImagePreviewPane.onMouse` reads the focused element before the group's
  bubble listener, retains the zoom direction until release and uses the
  pinned 0.075 factor. The message button uses a DOM click. The viewer
  stylesheet's zoom cursors and the keyboard context menu in
  `imageViewer.test.ts` remain separate gaps. The mounted test checks
  focus, click timing, modifier release and modified wheel scale.
* `contrib/extensions/browser/extensionEditor.ts` binds action and tab
  controls and receives scroll events from the current webview. The
  terminal body handles the original pointer sample and projects it into
  the virtual Markdown layout. The dependency test verifies that a press
  alone never opens an editor. The link opens asynchronously on release.
  Header actions, navbar tabs and feature rows are retained DOM controls
  updated by the upstream `createEditor`/`render`/`open` lifecycle instead
  of per-frame paint rebuilds. Markdown link activation still resolves
  through the projected document layout.

## Method review for themes and menus

Line numbers refer to the original `workbenchWindow.zig`. The caller
columns in the [baseline CSV](workbench-shell-baseline.csv) record
each use. The theme service pin is
`services/themes/browser/workbenchThemeService.ts` under the workbench.
The terminal replaces CSS variables and font classes with resolved cell
colors and glyphs. It has no browser font loader.

| Original method | First difference and effect | Replacement and regression coverage |
| --- | --- | --- |
| 2468 `applyContextMenuTheme` | The desktop copied glyphs only on a color change. `ContextMenuHandler.showContextMenu` passes `defaultMenuStyles` to Menu. `menu.ts` uses the menu-specific selection and submenu classes. A product theme or plain-mode switch could leave stale glyphs in a popup. | `platform/theme/browser/defaultStyles.zig` resolves list hover colors and the editor widget border fallback. ContextMenuService updates the existing popup. The mounted iconMode test checks identity, focus and three glyphs. The palette test checks the colors. |
| 6005 `getFileIconTheme`, 7110 `currentFileIconTheme` | The window and picker forwarded the same lookup. `BreadcrumbsFilePicker` reads the theme service and subscribes to file icon changes. Anything Quick Access resolves resource classes lazily. | Breadcrumbs and Quick Access read the stable file icon slot also used by Search and Multi Diff. The picker fixture disables icons on an open tree. Its rendering and the Quick Access resolver are exercised in their own suites. |
| 6009 `themeColor` | The old compositor looked up colors for individual cells. `browser/style.ts` registers workbench rules with the theme service. | Layout and parts bind the palette and resolve their own colors. The palette and mounted status bar tests exercise colors and fallback glyphs. |
| 6056 `ensureThemeService` | Several view factories could initiate construction. The pin registers an eager singleton. | `Controller.registerService` creates the window instance and installs the service interface. The palette test resolves that instance from the service collection and compares event identity. |
| 6075 `registerThemeSources`, 6079 `applyThemeSettings`, 6087 `ensureThemesForPicker` | The window registered a pre-scanned catalog and could create configuration on a picker read. The pin registers extension points and observes configuration. | Startup still supplies the native catalog. The controller receives configuration before Ready and restores the selected theme. The picker preview, cancel and persistence cases exercise this path. |
| 6092 `onFileIconThemeChanged` | The old callback refreshed Quick Access, history and breadcrumbs in sequence. The pin applies the icon rules and fires the file icon event. | The picker, breadcrumbs and editor part listen separately. The controller requests presentation. The file icon picker test selects None and checks persistence. |
| 6099 `onProductIconThemeChanged`, 6108 `syncIconPresentation`, 6120 `iconFontMode` | The pin applies product font CSS. Minecode also has a plain glyph preference. The window used to invalidate specific consumers directly. | The controller updates the presenter before publishing icons. Product icon picker and mounted iconMode tests cover separate changes. |
| 6129 `onColorThemeChanged`, 6145 `applyThemeToParts` | The window walked tabs and views. The pin's `applyTheme` installs `updateDynamicCSSRules` before firing the color change. | The controller installs shared contribution styles once, then publishes colors. Copy feedback retains its queue. The palette test changes hover and copy colors without a frame. |
| 6178 `refreshSyntaxTheme`, 6195 `refreshOpenViews` | Syntax theme replacement was followed by another full tab walk. The pin delivers a view theme event to affected editors. | The controller refreshes syntax before publication. Mounted panes own subscriptions. The themed-file and semantic-token cases exercise initial styling and editor updates. |

## Language activation and workspace registration

These are application registrations and native document bindings. They
do not change the CSS or rendering of the symbols picker.

| Baseline in `workbenchWindow.zig` | Pinned owner and first difference | Result and regression coverage |
| --- | --- | --- |
| `initQuickAccess` (2262), `enableLanguageFeatures` (4385) | The picker owned the provider array. In `contrib/search/common/search.ts` the registry belongs to Search. `MainThreadLanguageFeatures.$registerWorkspaceSymbolProvider` and `symbolsQuickAccess.ts` share it. | The shared entry point registers one delayed Search registry per window. Markdown registers through the accessor. The picker and RPC actor resolve the same registry. `markdownEditorLanguageFeatures.test.zig` verifies identity, one registration after repeated activation and a live symbol query. |
| `json_features` and Markdown client fields (566–571), `enableLanguageFeatures` (4385) | The shell built providers and connected editors. `MainThreadDocumentAndEditorStateComputer` in `mainThreadDocumentsAndEditors.ts` subscribes to model events before computing initial state and filters models with `shouldSynchronizeModel`. | The native document is a typed borrow on the model handle. The main-thread mirror and embedded clients use the same filtered subscription. `mainThreadDocumentsAndEditors.test.zig` covers restored, newly published and excluded models and disposal. Each consumer still owns its per-document cleanup. |
| `maybeStartJsonLanguageServer`, `cancelJsonActivation`, `setJsonLanguageClient` (4862–4870) | Activation formerly needed an editor. `WorkbenchLanguageService` listens to rich language requests and fires the language activation event independently of document synchronization. | `LanguageActivation` listens to the window model service and each document’s rich language requests. JSON releases the listeners when the worker starts. The desktop JSON tests cover an existing model and a language change with no tab. |
| Preferences (320–321), `ensureConfiguration` (2976), `configureJsonLanguage` and `jsonSchemasValue` (4853–4858) | The window patched Preferences after construction. The pin’s `DesktopMain.initServices` supplies workspace and configuration together. Preferences consults `Extensions.Configuration` and the JSON client reads workspace settings. | DesktopMain registers the workspace, settings interface and window-owned registry before native services. Feature owners receive the configured service during construction before commands bind. Preferences and JSON share the registry for schema lookup, checked by the desktop activation test. |

## Workspace and profile changes

The original `workbenchWindow.zig` replaced configuration consumers even
when the document was unchanged. The pinned `DesktopMain.initServices`
registers the workspace and configuration services together. Minecode
keeps the window context stable and swaps the workspace data.

| Baseline method | First difference and effect | Current owner and evidence |
| --- | --- | --- |
| `setWorkspaceFolders` (2850), `replaceWorkspace` (2865) | Reattaching services disposed the breadcrumb controls, picker and outline. In the pin, `BreadcrumbsModel._onDidChangeWorkspaceFolders` recomputes file info and calls the existing control through `onDidUpdate`. | Each model subscribes to the workspace service. The terminal resolves the relative CLI path against a relative root and keeps the canonical path for other roots. The picker owns its folder inputs. `breadcrumbModel.test.zig` checks the update count and disposal. `breadcrumbsControl.test.zig` changes and removes the root before presentation. |
| `setUserConfigurationValue` (2933), `setUserSettingsPaths` (2938) | A settings path change tore down listeners, watchers and the service. Profile updates now replace the settings inputs on the existing service. | The controller reads the initial notification position through `IConfigurationService` and subscribes during construction. The layout test checks service identity, changes and reset for the shared center, status and toast position. |
| `ensureConfiguration` (2976) | The window used to reattach existing consumers, including Search and notifications. At startup those objects do not yet exist. The pin constructs SearchView with configuration and creates notification handlers during Workbench rendering. | `SearchView.init` installs one listener on the same service passed into its controller. Disposal removes it. The notification factory resolves configuration through the accessor. At `fa66142f2` DesktopMain creates the workspace and live service before constructing the workbench. At `bd54e720f` theme creation, the Git model, the terminal controller and the breadcrumb collection receive that settings service during construction; `TerminalWorkbench.bindConfiguration` and `BreadcrumbsControlCollection.attachServices` are removed. Migrations bind during construction and still start at Eventually. The startup-order, teardown and restored-window tests in `src/tui/workbench.test.zig` and `configurationService.test.zig` cover empty and restored windows, initial profile values, profile and folder switches, one subscription per owner, a single refresh on the first edit and teardown before startup. |

## Keybinding lookup and invalidation

The input and label changes use existing widget styles. The pin's
`platform/keybinding/test/common/abstractKeybindingService.test.ts` exercises
dispatch and soft dispatch. The mounted tests below also exercise the
terminal's two resolver scopes and Quick Input capture.

| Baseline method and line | First difference from the pin and effect | Owner and coverage |
| --- | --- | --- |
| `workbenchWindow.lookupCommandLabel` (4791) | The old callback returned nothing without a cached service, then took the first matching item. `AbstractKeybindingService.lookupKeybinding` asks the resolver for the primary binding in context. Hover and code actions could miss a user override after reload. | `WindowKeybindings.commandLabels` shares lookup with menus. The mounted command-label test in `quickAccess.test.zig` checks a user binding before input, after invalidation and for an unknown command. |
| `onUserKeybindingsChanged`, `disposeKeybindingServices`, `applyKeybindingConsumers` (6031–6048), `ensureGlobalService` and `ensureEditorService` (6203–6221) | The window scanned groups to invalidate watermarks and reached into Search. The pinned `KeybindingService.updateResolver` drops its cache before firing the event. `EditorGroupWatermark` subscribes while showing shortcuts. | `WindowKeybindings` receives the context service, clears both scopes before publishing and schedules presentation through the UI window. The list-focus override case in `workbench.test.zig` observes both empty slots in the callback. `editorGroupWatermark.test.zig` covers displayed shortcuts. |
| `lookupCommandBinding`, `quickLookupKeycaps`, `accessibilityKeybindingLabel` (7052–7067) | The desktop formatted shortcuts for three consumers. The pin's `commandsQuickAccess.ts` and `accessibleView.ts` query the service inside the provider and Accessible View. | The provider formats terminal keycaps and Accessible View asks for an ARIA label. The window resolver tries the primary binding first. `EditorService.lookupShortcut` keeps the terminal fallback for an active tab outside diff and multi-diff. The mounted row-button test checks the Ctrl+Alt+B override. |
| `workbench.handleQuitKeybinding` (1199) | The shell intercepted Quit before delivery. The pin processes keyboard events through registered listeners. Terminal Quick Input captures unknown keys, so the picker must offer Quit to the resolver while retaining its own navigation. A cached-slot check lost Quit after reload. | `QuickAccessService.onKeyDown` consults the lazy resolver. The mounted Quit test removes Alt+Q, invalidates the resolver with the picker open and verifies Alt+X starts shutdown. |

## Native host requests

The pinned `workbench/services/host/electron-browser/nativeHostService.ts`
registers `WorkbenchHostService` for the desktop. In the terminal, focus
reports stand in for native focus events. The service latches those reports
and publishes only changes. These methods have no associated styles.

| Baseline method and line | First difference from the pin and effect | Owner and coverage |
| --- | --- | --- |
| `openWindowTarget` (2854) | `WorkbenchHostService.doOpenWindow` sends openables to the native process. The shell dispatched file and workspace requests itself. | `WorkbenchHostService.openWindow` launches files through the terminal launcher. A typed workspace callback retains in-process switching, including names and configuration. `fileCommands.test.zig` records the requested file without launching a terminal and opens a named folder from a workspace file. Workspace replacement and view teardown still run on the desktop. |
| `requestReload` (6242), `requestQuit` (6248) | Pinned `reload` and `shutdown` send native requests. The shell patched one callback onto an existing interface and supplied the other at construction. | The native host now supplies both. An existing dialog blocks either request. The single-process adapter invokes the lifecycle service with the original reason. `NativeWindow` observes completed shutdown after vetoes and joiners. The dirty Ctrl-W test observes zero before-shutdown events while the save dialog is open. The reload tests in `app.test.zig` cover cancellation, autosave and backup restoration. |

## Terminal transport readiness

The pinned `PtyHostService` forwards data and exit events with process IDs.
`LocalTerminalBackend` looks up each ID in its PTY map. There are no styles
on this path. The pinned `ptyHostService.test.ts` covers listener disposal
on restart. Reconnecting a running terminal across reload is still open.

| Baseline method and line in workbench.zig | First difference and effect | Owner and coverage |
| --- | --- | --- |
| `wait` (95), `hostPollingRequired` (114), `waitPosix` (121) | The window rebuilt the descriptor list and inspected terminal state to shorten Windows waits. A connected named pipe can signal before a frame is available. | `PtyHostService.attachReadiness` arms the socket or a cancellable queue task when connected. The Windows task peeks before reading and waits 16 ms on idle. The in-process POSIX fallback updates registrations on instance changes. The IPC test detaches, reattaches and delivers child output and exit via the native loop. |
| `pumpPtyHost` (151) | The shell scanned all instances after a read. A frame for another ID consumed inside `waitResponse` could stay buffered until an unrelated wakeup. | `PtyHostService.dispatch` queues only the matching process from both read paths. `TerminalInstance` drains data before exit and detaches the task on reuse or disposal. `ptyHostService.test.zig` interleaves a second spawn with data and exit. `terminalInstance.test.zig` checks the replacement process and its exit code. |

## Quick Input and editor blur

The old `workbenchWindow.zig:7149` callback canceled suggestions in
both diff editors before the picker took focus. The pin’s
`QuickInputController.show` focuses its UI. `CodeEditorWidget` observes
focus changes and `SuggestController` cancels on widget blur. These
are application behaviors and require no change to picker CSS.

The terminal text view reports `ViewFocusChanged` to `SuggestModel`.
That listener already cancels the current session and pending triggers.
`QuickAccessService.showWidget` now relies on this event. Quick Input can
cover a stationary pointer without a mouseleave. `EditorPart.onQuickInputShow`
dismisses the active pane’s hovers when the picker appears. As in the pin’s
`QuickInputController.show`, the widget takes focus after the show event.
Closing a keyboard hover can return focus to the editor during that event.

The provider in `hoverAccessibleViews.ts` keeps the hover alive
and listens for content changes while Accessible View has focus. Dismissing
hovers on every blocked editor focus change cleared its text. The mounted
diff test in `contentHover.test.zig` checks both sides through verbosity
changes, Help, focus restoration and opening Quick Input.

The error callback at baseline 7127 now receives the editor part.
`quickAccess.test.zig` opens suggestions, dispatches Ctrl+P and Escape
through the document and checks text focus before and after dismissal.
The terminal still shares a focus event for this path where the pin
has separate widget and text focus events.

## Editor navigation and picker focus

| Baseline method and line in workbenchWindow.zig | First difference from the pin and effect | Owner and coverage |
| --- | --- | --- |
| `registerNativeListeners` callbacks (1645, 1651), `goBackInHistory` (5258), `goForwardInHistory` (5262) | `historyService.ts` calls the editor service for stack navigation and reopening. The window supplied functions for opening paths and forcing editor focus. Focus bypassed group activation events. | The history descriptor resolves `IEditorService` and `IWorkbenchLayoutService`. The terminal activates the target group before opening the local resource, restores selection and top line, then focuses the editor part. The mounted group-aware Back and Forward test follows the pinned `historyService.test.ts` case with a shared file in two groups. |
| `statusFocusEditor` (7298) | The shell forced focus after every picker action. The pinned `editorStatus.ts` focuses the active control before running an indentation action and after encoding and line-ending changes. | `EditorStatus` focuses the active group through its editor service. The picker test in `statusbarPart.test.zig` checks text focus immediately after accepting encoding, line-ending, language, position and indentation choices. |

The mounted case also exposed a second difference. The pinned
`EditorNavigationStack.doNavigate` supplies the recorded group ID.
`editorGroupFinder.ts` resolves that ID before considering other open
copies. Activating the group alone left Minecode free to reveal the file
in a different split. `restoreNavigation` now passes an explicit group to
`findGroup` when reopening the path.

These changes use the existing mounted group and picker styles. The terminal
uses the group's focus event to restore the active part and controller bindings.

## Untitled editor matching and extension runtime

| Baseline declaration | Comparison and effect | Current owner and coverage |
| --- | --- | --- |
| `workbenchWindow.zig:6740` • `untitledExtensionForResource` | The original callback searched mounted tabs and recognized only Markdown. The pinned `EditorResolverService.getResourceForPatternMatching` uses the first registered language extension on a resolved unnamed model. `UntitledTextEditorService.isUntitledWithAssociatedResource` excludes associated paths. | `EditorResolverService` looks up the model by URI. The language service belongs to that document in Minecode. The pinned `editorResolverService.test.ts` case now exercises unmounted models, filename associations, the real URI check in `canSupportResource` and persistence in the matching Zig suite. |
| `workbenchServices.zig:192,309`, `workbenchWindow.zig:2349,2353` | The local runtime asked the window to recreate its API bindings on each process start. The pinned `nativeExtensionService.ts` creates local hosts through instantiation. `AbstractExtensionService.startExtensionHosts` renews the process and replays activation events within the window’s service lifetime. | DesktopMain supplies the typed services after workspace activation. The catalog and managed launch paths borrow them. The pager skips this launch. `extensionHostRuntime.test.zig` covers startup, disposal, vetoes, restart and live installation alongside the stop cases in `extensionService.test.ts`. |

These service methods have no CSS. The native runtime can detach before
the service collection is destroyed. Previously the restart action could
still look up an interface whose stop event had been released. Detach and
failed attachment now remove that instance before disposing the event.
A replacement binding remains intact.

## Mounted test classification

At `455f83f55`, `src/tui/workbench.test.zig` contained 311 top-level
tests. A first pass by test name identifies 222 candidates for owner
review and 89 likely window integration cases. These are review queues.
Check each test body and the pinned suite before moving it. Some exercise
more than one service. A mounted test can still use TestWindow and run
in the TUI root after it moves.

Numbers below are one-based test ordinals at that revision, independent
of later line edits. To look up an entry, run

```sh
git show 455f83f55:src/tui/workbench.test.zig | awk '/^test "/ {print ++n, NR, $0}'
```

| Initial destination for review | Cases | Ordinals |
| --- | ---: | --- |
| Owner · Editor groups, commands, models and transfers | 34 | 11–12, 14, 18–26, 30–33, 35, 52, 107–108, 115, 134–135, 168, 203–204, 206–207, 223–224, 259, 270, 273, 304 |
| Owner · Explorer, reveal and file commands | 16 | 36, 46–47, 49–51, 91, 98, 127–131, 277, 297–298 |
| Owner · Layout, composites, bars and context keys | 48 | 1, 3–4, 37–39, 42–44, 77, 81–82, 85–86, 103, 105–106, 116, 132, 137, 139, 147–150, 161–164, 174–178, 181–183, 193, 199–200, 208, 225–227, 272, 278, 290–291 |
| Owner · Quick access, lists and history | 24 | 53–56, 61–63, 151–160, 197–198, 209, 246, 274, 301, 305 |
| Owner · Editor contributions, actions and navigation | 38 | 6, 10, 79, 117–118, 122, 133, 136, 194, 201, 213–214, 229–235, 243–244, 254–255, 258, 260–265, 269, 271, 275–276, 280, 296, 299–300 |
| Owner · Files, providers, workspace and services | 31 | 2, 8–9, 34, 45, 65, 67–73, 75–76, 80, 87, 92–96, 99, 165, 179–180, 210–211, 239, 241, 302 |
| Owner · Bulk edits, comparison and workspace undo | 10 | 215–222, 228, 252 |
| Owner · Extension, terminal and task owners | 21 | 123–124, 169, 236, 281–289, 292–295, 303, 309–311 |
| Window · Window lifecycle, bootstrap and native event order | 27 | 5, 13, 66, 97, 110–114, 138, 184–192, 195–196, 202, 205, 237–238, 240, 245 |
| Window · Window input, modal editing, capture and clipboard | 36 | 16–17, 27–29, 40–41, 48, 57–60, 64, 78, 83–84, 88–90, 100–102, 104, 109, 121, 125, 140, 142, 171–173, 212, 266–268, 306 |
| Window · Presentation, integrated providers and installed services | 26 | 7, 15, 74, 119–120, 126, 141, 143–146, 166–167, 170, 242, 247–251, 253, 256–257, 279, 307–308 |

At `22d2d4534` the following 56 cases have moved from this snapshot.
The window file has 255 cases left, including 166 owner candidates.
The counts refer to the table above. New tests at their destination
are outside the snapshot.

| Suite | Original ordinals |
| --- | --- |
| `editorGroupsService.test.zig` | 11–12, 14, 18–26, 30–33, 35, 52, 107–108, 115, 134, 203–204, 206–207, 224, 270, 273 |
| `editorGroupWatermark.test.zig` | 1, 4 |
| `breadcrumbsControl.test.zig` | 103, 105–106, 116, 132, 139 |
| `editorTypePicker.test.zig` | 290–291 |
| `statusbarPart.test.zig` | 81–82, 85–86, 164, 226 |
| `explorerView.test.zig` | 36, 46–47, 49–51, 127–131 |

Through `667735ddc`, another 78 cases moved. Case 97 followed the
file tracker fixture with cases 94–96. The 177 remaining cases comprise
89 owner candidates and 88 initial window cases.

| Suite | Original ordinals |
| --- | --- |
| `layout.test.zig` | 3, 38–39, 137, 147–148, 161–163, 174, 181–183, 193, 199, 208, 225, 227, 272, 278 |
| `historyService.test.zig` | 198, 209, 246, 274 |
| `quickAccess.test.zig` | 53–54, 197, 301 |
| `fileCommands.test.zig` | 98, 277, 297–298 |
| `preferencesService.test.zig` | 73, 75–76 |
| `workbenchThemeService.test.zig` | 65, 67–72 |
| `bulkEditPreview.test.zig` | 215–216, 221, 252 |
| `bulkFileEdits.test.zig` | 217–220, 222 |
| `editorPane.test.zig` | 304 |
| `editorCommandsContext.test.zig` | 223 |
| `workingCopyService.test.zig` | 99 |
| `contextViewService.test.zig` | 2 |
| `activitybarPart.test.zig` | 37, 77 |
| `paneCompositePart.test.zig` | 42–44 |
| `titlebarPart.test.zig` | 149–150 |
| `sidebarPart.test.zig` | 175 |
| `textFileEditorTracker.test.zig` | 94–97, 165 |
| `terminalActions.test.zig` | 123–124 |
| `terminalEditor.test.zig` | 169, 311 |
| `terminalSuggestAddon.test.zig` | 303 |
| `abstractTaskService.test.zig` | 292–294 |
| `extensionEditor.test.zig` | 236 |
| `workspaceTrust.test.zig` | 302 |

By `12be5829d`, the following 70 additional cases had moved. All 204
moves retain the original title. The TUI test root instantiates the
mounted suites. Editor suites take the window fixture as a parameter,
keeping their imports independent of the workbench and terminal.

| Suite | Original ordinals |
| --- | --- |
| `configurationService.test.zig` | 8–9, 80, 91 |
| `multiEditorTabsControl.test.zig` | 135, 168, 259 |
| `diffEditorInput.test.zig` | 228 |
| `codeeditor.test.zig` | 194, 201, 254, 258, 260 |
| `textEditorPane.test.zig` | 10 |
| `extHostApiCommands.test.zig` | 34 |
| `stickyScroll.test.zig` | 6 |
| `findController.test.zig` | 79, 136, 269, 276 |
| `linesOperations.test.zig` | 261, 271 |
| `multicursor.test.zig` | 262 |
| `wordPartOperations.test.zig` | 263 |
| `cursorUndo.test.zig` | 264 |
| `indentation.test.zig` | 275 |
| `viewportSemanticTokens.test.zig` | 296 |
| `wordHighlighter.test.zig` | 235 |
| `referencesModel.test.zig` | 117–118, 255, 280 |
| `contentHover.test.zig` | 133, 229, 234, 299, 300 |
| `markerHoverParticipant.test.zig` | 230–231, 233 |
| `codeAction.test.zig` | 214 |
| `openDocumentLink.test.zig` | 281, 287 |
| `markdownEditorDiagnostics.test.zig` | 282–284 |
| `markdownEditorRename.test.zig` | 288–289 |
| `markdownEditorLanguageFeatures.test.zig` | 285–286 |
| `github.test.zig` | 309 |
| `smoke.test.zig` | 295, 310 |
| `diffEditorCommandsService.test.zig` | 213, 232 |
| `documentSymbolsOutline.test.zig` | 176–177 |
| `editorService.test.zig` | 122 |
| `statusbarPart.test.zig` | 87 |
| `explorerView.test.zig` | 45, 55–56, 61–63, 305 |
| `layout.test.zig` | 178, 200 |
| `modelInjectedText.test.zig` | 243–244 |

The 107 cases remaining in `src/tui/workbench.test.zig` include 88
initial window cases (all except 97) and the 19 cases below. Each tests
an interaction across owners. The pin has no matching single-owner test
for the complete interaction. In particular, `treeview.test.ts` tests
the extension tree data provider and `listWidget.test.ts` exercises
the base widget. Neither owns workbench list commands or their settings.

| Ordinals | Window interaction under test |
| --- | --- |
| 92–93 | Restoration creates the workspace watcher, then workspace and settings changes reach the native disk provider. |
| 151–160 | Workbench commands, focus and context keys target the registered lists. Settings propagate to live Explorer and Search trees. |
| 179–180 | Simple Browser command and API share the window opener. Ports use Quick Input and the workspace tunnel provider with a fake terminal. |
| 210–211, 239, 241 | Markdown and JSON clients respond to window configuration, workspace changes, shared models and activation without visible editors. |
| 265 | Clipboard commands and caret edits share the mounted editor's undo stack, selection and UTF-8 ranges. |

### Baseline declaration audit closure

The [baseline CSV](workbench-shell-baseline.csv) has 1,169 data rows:
793 named functions and 376 named fields across the six retired files. Each
row has a responsibility classification (`Native`, `Browser`, `Application`
or `Product`) through the grouped ranges in the declaration reviews above.
The CSV retains the per-declaration source line, same-file callers, other
files and generic receiver candidates. The [receiver and callback
review](#receiver-and-callback-review) and [downstream callback
sites](#downstream-callback-sites) account for indirect registrations and
stored callbacks; the [method reviews](#method-review-for-themes-and-menus)
and the migration ledger record the first divergence and owner effect for
each uncovered path.

| Baseline file | Declarations | Method and caller record | CSS scope | Upstream test and divergence record | Regression evidence |
| --- | ---: | --- | --- | --- | --- |
| `app.zig` | 56 | [Application declaration review](#application-declaration-review); CSV same-file lines, other files and generic candidates | No stylesheet in the launcher; mounted controls own geometry and hit targets | Launcher/process differences recorded per range; `platform/log` process tests, local launch, reload and host startup cases | `scripts/e2e/cases`, `app.test.zig`, `platform/log/test/common/log.test.zig` |
| `workbench.zig` | 103 | [Workbench declaration review](#workbench-declaration-review); CSV callers and generic candidates | Part and controls map to retained `*_css.zig` sheets; documented in [css.md](css.md) | Command, menu, keybinding and frame captures; upstream registrations reviewed per range | TUI workbench suite, palette fixture, golden frames and mounted control suites |
| `workbenchServices.zig` | 65 | [Service declaration review](#service-declaration-review); no CSS or view nodes in the adapter | No direct CSS; moved feature views own their sheets | Service contracts compared in the service review; remaining composition boundaries named below | Service, part and feature suites; callback closures in the migration ledger |
| `workbenchWindow.zig` | 879 | [Window declaration review](#window-declaration-review), [method review for themes and menus](#method-review-for-themes-and-menus), [language activation](#language-activation-and-workspace-registration) and CSV callers | Window CSS split into part, editor, widget and contribution `*_css.zig` modules; upstream rules recorded in `css.md` | Per-range first divergence, upstream tests and product choices are recorded in the declaration tables and method reviews | Migration ledger rows plus owner suites; open portable gaps stay listed with their current owner |
| `pager.zig` | 16 functions, 26 fields | [Pager declaration review](#pager-declaration-review); stdin and owned-snapshot lifetimes | No CSS in the stream owner; generated resources use ordinary editor styles | Product behavior with no upstream equivalent; recorded in the review | `stdin.test.zig`, `app.test.zig` streamed cases, installed PTY and Git pager cases |
| `pagerDiff.zig` | 11 functions, 13 fields | [Pager declaration review](#pager-declaration-review); patch parsing retired into the Git extension | No CSS in the parser | Patch reconstruction and fail-to-text behavior recorded in the review | `extensions/git/src/patch.test.zig` and `scripts/e2e/cases/git-pager.e2e` |

The 2026-12-18 follow-up closed the remaining method-level gaps found during
that review:

* Layout, parts and editor services read configuration through
  `IConfigurationService` with injected `WorkspaceContextService` targets.
  `layout.test.zig` covers workspace resource overrides and keyless reloads;
  `configurationService.test.zig` covers language overrides reaching open
  editors.
* Workspace replacement saves the old view state, publishes configuration
  before folder-event delivery, and updates Search, Quick Access, Multi Diff
  file lists and the terminal root through `onDidChangeWorkspaceFolders`
  subscribers. Failed/canceled replacements preserve the old workspace,
  terminal root, settings and mounted Search view; multi-root and empty
  transitions are covered in `configurationService.test.zig` and the Quick
  Access and Multi Diff owner suites.
* The extension adapter registers `deleteLeft`, `deleteRight`,
  `default:type` and `type` as core editor commands and accepts both typed
  and JSON location arguments for location commands. Typing, deletion and
  insertion execute registered command handlers once, with JSON and typed
  references regressions.
* Retained editor layout updates geometry and tab targets on configuration
  and focus events; idle renders emit no delta. Multi Diff scrollbar drags
  capture the pointer, update while outside the pane and release on up,
  capture loss or destruction. Clipped/recycled rows, inline deleted ranges
  and the drag matrix have owner-suite plus mounted coverage.
* Launch operands open once after restoration and are skipped during reload;
  the PTY host idle named-pipe deadline reschedules at 16 ms and cancels on
  detach. Wait-file, shutdown veto, backup recovery, UI queue reader/writer
  cancellation and streaming/Git pager ownership remain covered by their
  existing suites.

## Migration ledger

| Previous entry point | Current owner and lifetime | Verification |
| --- | --- | --- |
| Tab label computation | EditorGroupView delivers model events to the title control. MultiEditorTabsControl retains names and shortened descriptions for the group. EditorPart delivers label format changes. TerminalEditorInput removes the instance listener before disposal. | Mounted duplicate rename, format update, terminal rename after panel transfer and Search Editor submission. See the [input label audit](workbench-audit.md#editor-input-label-events) for per-input differences. |
| Delayed services | InstantiationService queues activation in the descriptor owner and hands off early subscriptions. The CodeLens controller requests its cache after the model and option guards. | Child scope disposal, idle and explicit activation, early cancellation, diff pane enablement |
| Desktop storage | DesktopMain initializes storage before Workbench construction. The window releases storage after the root service collection. | Failure before adoption, disposal before startup, profile and workspace reload |
| Host startup callbacks | DesktopMain supplies window-scoped registries. Workbench.startup starts contributions and serializers before WorkbenchContextKeysHandler and parts. BlockRestore can use the root context service. NativeWindow is created after startup returns. | Startup ordering, duplicate startup, disposal before startup, restore and reload tests |
| Tab focus | In the baseline the window applied settings and requested presentation. Following `editorStatus.ts` TabFocusMode, EditorStatus now listens to the window configuration binding and TabFocus. StatusbarPart requests presentation on entry insertion or removal. | Resource override combined with global toggle, user configuration, status entry lifetime |
| Tasks output | The old settings listener cleared the channel before task initialization. As in `AbstractTaskService`, the lazy service gates clearing on task use. Local workspace tasks are read on demand. A file-service notification substitutes for the tasks.json configuration event. | Unused and initialized channel, automatic task configuration and task log tests |
| Late document pass | Margin, scrollbar, content and overlay widgets and zones render in View.renderParts. The scrollbar shares cells with the ruler. The content and margin overlay parts collect dirty children before callbacks. ViewLine consumes per-line guide and background data. The terminal borrows roots until the synchronous flush returns. | View scheduling, retained widgets, ruler and scroll separation, hidden and embedded zones, partial paint failure and retry. |
| Editor widgets | ViewContentWidgets measures placements before widget callbacks. ViewOverlayWidgets keeps its node across updates, updates minimum width on registration and removes its DOM and box subtrees on unregister. The terminal places nodes during projection and uses cell coordinates. | Two content widgets with a mutating callback, optional stacking order, static node across resize, focused overlay removal |
| Settings and listener order | DesktopMain.initServices applies user settings and editor options before Ready. The window retains native subscriptions before Workbench.startup. Workbench creates and releases WorkbenchContextKeysHandler. Menus subscribe to their own scopes. The context factory only supplies context keys. | Startup probe checks settings and listeners before the context service is resolved, plus disposal and partial startup tests |
| Host notification and restore callbacks | Notifications factory in `browser/parts/notifications/notificationsCommands.zig` and one-shot Restoration in `browser/parts/editor/editorRestoration.zig` | Notification, session and workspace restoration tests |
| Panel tab visibility | ViewContainerModel evaluates registered conditions. PaneCompositeBar observes active descriptors. Output and terminal changes no longer refresh every tab. | Hidden active views, direct opens, listener disposal, preview activation before input and reset after restore |
| Panel body lifetime | PaneCompositePart creates Output, Debug Console and Refactor Preview on demand. Each factory owns its view and releases it during part disposal. The preview contribution handles completion. | First reveal, switching, restore, preview cancellation and teardown with an active themed panel |
| Focus and view visibility | ViewsService publishes focusedView and `view.<id>.visible` from panel and shared pane events. ContextKeyService retains generated names. SCM emits registered view IDs. | Reused key buffers, late blur, collapse, registration disposal, panel restore and Graph clicks |
| Output channels | OutputService reveals channels and observes body visibility. Output actions and the mounted view share a picker. | Task log focus, active channel reopen, extension channel selection and saving the original channel |
| Test Explorer | The leaf open event invokes `vscode.revealTest` through the command service. The handler resolves the item, file service and opener. Test Explorer and Test Results request UI presentation directly. | `testingExplorerView.test.zig` exercises parent and leaf activation, encoded paths, range fragments, focus and disposal. `viewsService.test.zig` covers focus during replacement. |
| Shared view lookup | ViewPaneContainer resolves live views using the public descriptor ID and stored layout alias. Extensions constructs its lists and search header through a composite factory. ViewDescriptorService owns contributed models until deregistration. | Retry after failure, first open, retained header, Graph moves, Testing controller and panel remount |
| Explorer filter | FilesFilter listens to visible editor and settings changes. EditorService iterates one active input per group. ExplorerItem follows path components. | Mixed case, trailing separators, nested workspace, tab switches, configuration reload and listener disposal |
| Panel view lookup | ViewsService resolves the active descriptor and the live single-view body. PaneCompositePart tracks the focused composite. | Problems on first mount, preview lookup before and after activation, Debug Console and Output focus |
| Title menus | PanelPart creates PanelTitle with the mounted title. The Problems and Refactor Preview bodies declare their menus. EditorGroupView creates actions for a mounted pane and releases them when empty. | Startup before presentation, merged panel actions, close and reopen, Multi Diff toolbar context |
| Editor history and recents | Navigation and Reopen Closed Editor resolve `IHistoryService` through Action2. `NativeWorkspacesService` owns application recents and publishes changes. The history descriptor resolves storage, workspaces, files, context keys, editors and layout before restoration. EditorPart supplies group navigation. | Reopen a batch and a moved tab, filtered navigation, cancellation, global before workspace clear, removal of a missing entry |
| Task lifetime | The delayed `ITaskService` descriptor owns construction. The terminal controller unregisters commands and releases the instance before the context service goes away. `TaskStatusBar` and `RunAutomaticTasks` consume the interface. The extension host still needs concrete attachment and cancellation hooks. | First command before Restored, shared status events, running and finished tasks, build progress, trust change, explicit opt-out, command replacement and shutdown |
| Snippet completion | Shared composition registers the extension point and delayed service. The service consumes catalog changes and Restored manifests. Desktop composition supplies the local resource loader. EditorFeatures releases the registration before root disposal. | Late lookup, replacement, disposal before Restored, scoped prefixes and live extension updates |
| Workspace and comparison context | WorkbenchContextKeysHandler listens to folder changes. EditorGroupView follows active panes and visible inputs. DiffEditorWidget publishes both model URIs and comparison state. MultiDiffEditor listens to layout, control, preference and list changes. | Active versus visible across modal open and close, retained model replacement, swap and focused file list |
| Input and picker contexts | InputContextKeys observes focused inputs. The workbench quick-input service binds Quick Open. The active provider supplies its own key. BreadcrumbsControl owns picker focus. | Switch file and command pickers, dismiss, focus a search field, move to results |
| Editor command scope | WorkbenchContextKeysHandler listens to editor-service and document focus events. Widget subscriptions follow language, model, read-only and tab-mode changes. EditorStatus removes document encoding listeners before a model swap. | Inactive editor edits, pooled Multi Diff control release, switching preview in place, terminal resource menus |
| Part and list contexts | EditorPart and ModalEditorPart supply command focus. PaneCompositePart binds the active panel and viewlet, visibility and focus. ListService activates a list's own keys. StatusbarPart and the terminal controller bind their focus keys. | Hidden and reopened panel, preserved focus, Search input versus results, terminal transfer, status entry navigation |
| Settings context | The pane publishes query, search focus, suggestions and defaults through its factory. The active editor event selects the pane for the shared command scope. | Query edits, opening Settings over a comparison, clearing keys on close |
| Window link and symbol callbacks | LinkDetector uses IOpenerService. The Markdown adapter supplies the column preference. SymbolNavigationAction resolves target models and owns cancellation. ReferencesController is lazy per editor. Inlay and sticky-scroll actions use the shared navigation path. The symbol picker observes IEditorService. The extension adapter runs registered commands. | Cross-document UTF-16 offsets, canceled resolution, closing a split, command URI opt-in and ordered multi-cursor links |
| Window-owned language registrations | `vs/editor/editor.all.zig` owns provider registrations, marker navigation and semantic tokens. CodeEditorService announces changes after updating its lists. EditorFeatures resolves typed marker, configuration, model, outline and theme services. It binds PasteDropHost per control through CodeEditorService. The JSON and Markdown extensions own their clients and subscribe to file and settings changes. LanguageActivation follows rich language requests from shared models. DesktopMain starts the compiled language extensions through the service accessor. DesktopMain supplies window and worker I/O. Search owns the workspace symbol registry. The clients resolve models and settings through the service accessor. LanguageExtensions shares activation with the Markdown preview. Native settings and theme callbacks remain in the window. | Late activation on file and diff, split paste, close, unshown models and last reference |
| Clipboard and edit options | The clipboard contribution registers actions. IClipboardService owns copy metadata. PostEditWidget owns the selector and its tracked range. ViewContentWidgets releases the layout subtree on removal. The shared ActionWidget lists alternatives. | Both diff sides, editor focus, split editors, provider failure, range exit, click, checkmark, dismissal and focus return |
| Theme service creation | Shared preferences color registration and the extension and language registries replace the desktop preparation callback. Parts bind color changes at startup and release their own listeners. | Color picker preview and restore, file icon changes, product icon reset and workbench service identity |
| Semantic token themes | DocumentSemanticTokensFeature subscribes to IThemeService and releases previous results before a full request. EditorFeatures disconnects editor listeners and stops requests before theme teardown. | Editor theme switch, foreground change, release IDs, scroll and shutdown |
| Outline service creation | `workbench.common.main` registers the delayed `IOutlineService`. The Eventually creator resolves it alongside configuration and OutlineModelService. The latter binds timers through the owner’s window queue, removing startup and post-frame attachment. | Pre-start descriptor, caller override, exact deadline, cancel on root disposal |
| Outline preferences | OutlineViewState restores workspace settings before OutlinePane observes changes. The pane updates the tree, requests presentation and uses layout for editor focus. | Invalid JSON, older settings, title commands and storage round trip |
| Outline inputs and lifetime | OutlineView owns the lazy pane. OutlinePane binds the active pane and control, including the modified side of a text diff. DocumentSymbolsOutline takes language and marker services from the selected editor and configuration from the accessor. | Shared symbol request, visibility settings, original-side focus, marker changes without replacement, control disposal |
| Explorer, Outline and panel mounting | ExplorerViewPaneContainer, OutlineView and PaneCompositePart register, show and detach bodies. View owners release them on disposal. | Sidebar visibility, panel switching and Refactor Preview reopen tests |
| Extension transport | HostManager signals its frame queue on complete payloads and EOF. Startup borrows the host during Ready, wakes on cancellation and detaches before teardown. The reader posts the RPC task after window attachment. | Legacy launcher, silent-peer timeout and cancellation, slow pinned Node startup and installed transport |
| Local extension host | ModalExtensions owns Vim and Helix startup and teardown. WindowExtensionHost owns the initial process request and cancellation. ExtensionHostRuntime handles description changes, vetoes, replay and restart. The built-in catalog can start without the management service. | Empty inventory, cancellation before dispatch, async start, veto and restart tests |
| SCM views and repository actions | SCMContribution observes provider events independently of the mounted Changes and Graph lists. Group subscriptions own the inline menus. Git owns the accept command, the observable button and repository refresh after operations. Graph opens provider revisions through IEditorService. Changes resolves resource menus in group scope. Git supplies default commands and editor commands open provider URIs. | Repeated attach and detach, disabled group action, commit retry, local sync and installed Graph add/delete/rename |
| Git resource commands | CommandContribution resolves URIs or the active editor. The model re-resolves confirmed paths and the disk provider receives changes. History observes operation results on the affected repository. | `extensions/git/src/test/smoke.test.zig`, operation ordering, discard confirmation and Graph refresh |
| Group actions | EditorPart assigns bounds before announcing changes. ModalEditorPart observes its group and configuration. Tests use registered focus and split actions. | Directional focus, Vim and Helix cursor overrides, modal tab count and live configuration |
| Extension command forwarding | MainThreadCommands forwards the argument array. The registered handlers own tab moves, indices, core movement and folding. | Fixed and dynamic indices, argument validation, explicit fold rows and empty selections |
| Layout and tabs | Layout owns grid placement, Zen Mode and centered layout. The rail, panel and sidebar observe their settings independently. EditorPart listens to the configuration binding and applies disposable overrides. Groups own the resulting title height. | Zen Mode transitions, ordered disposal, startup settings and modal group layout |
| Terminal panel | PanelPart provides inner bounds. TerminalTabbedView sizes the PTYs before paint, including after a split or join. | Mounted split sash, hidden-panel capture and glyph frame insets |
| Sidebar view factories | Registered descriptors build the movable pane adapters. ViewDescriptorService saves models with registered sidebar storage IDs. | Moving a view, restoring saved placement and switching workspaces |
| Window notification callbacks | The list opens links via IOpenerService and returns focus via IEditorGroupsService. Window layout resizes the toast stack. | Mounted list focus, link activation and row retention cases |
| Overlay hooks | Quick Input and editor drags register while active. Graph rows use a cancellable hover deadline. | Watermark picker, drop and cancellation, Graph and Quick Pick hover cases |
| Container layout | Layout emits main, active and container events after updating sashes. ContextView subscribes while shown. | Resize ordering, listener disposal, picker input, retained Accessible View title |
| Bracket matching | The editor contribution owns the deadline and decoration collection. Paint reads the resulting view lines. | Delay, focus, configuration, enclosing pairs, overview and colorization |
| Problems filter toolbar | FilterWidget binds the scoped dropdown. MarkersView owns the five filter options and their aggregate checked state. | Keyboard and mouse selection, filter state and focus return |
| Editor and terminal caret | The focused editor root publishes its primary ViewCursor. TerminalRenderer supplies the active split or terminal editor caret. UI box paint applies offsets and clipping. | UI clip and blur, terminal cursor position and hide, split editor placement |
| Repository selection | `scm.setActiveProvider` creates RepositoryPicker through the instantiation service. ISCMViewService supplies non-hidden repositories including those outside the current view selection. Quick Input owns the interaction. The picker retains copied labels and checks registration before pinning. | Hosted unregister while open, Git multi-root pin and Auto |
| Git activation dependencies | `extensions/git/src/main.zig` owns the model, commands and filesystem provider. CommandContribution resolves services at startup. Model tracks SCMViewService selection while enabled. Each Git Repository owns its SCM registration and Quick Diff handles. SCMViewPane releases any item mounted before a canceled registration event. WorkspaceExtensions registers Git Base before Git. The host activates and disposes them. Git command tests now call the extension directly. | Git activation, SCM view remount with a live draft, and Git pager scenarios |
| Dialog and global keys | The window identifies modal layers. Dialog capture precedes focused controls and the window keybinding listener. WindowKeybindings keeps the subscription when the user file changes and rebuilds its resolver on demand. | Modal interception, bubbling and shortcut tests |
| Editor bindings and watermark | Editor defaults and clipboard shortcuts register in `editor.all`. WindowKeybindings owns the editor target, both resolver lifetimes and the change event. EditorGroupWatermark owns its subscription. | Both diff sides, scoped soft dispatch, unchanged reload, invalidation order, watermark label and release |
| Search mounting | The Search descriptor resolves the registered body on first reveal. Search Editor shares the workspace service independently. Tab.focusEditor lets the header restore the query or results on group focus. The sidebar transfers body focus. | First Search Editor query, workspace replacement, repeated focus, switching away and reopening |
| Problems visibility | ViewsService publishes the body key. MarkersView updates the tree key from applied filter results. | Empty panel, severity toggles and restoring a filter with no results |
| Search form | Composite layout places the sidebar controls. Height and Replace events lay out newly visible inputs. The shared widget updates its toolbar, focus and input text directly. | Same-batch typing, option color before presentation, toolbar identity after presentation and Replace All enablement |
| Search keyboard focus | SearchView scopes the form and results under its mounted element. The window resolves the original event target. Search actions register option, details and replace shortcuts. | User removals before mount and on reload, conflicting Alt+P, immediate Replace focus, confirmation and opening results |
| Context menus | ContextMenuService attaches capture and blur listeners for the popup lifetime. Context and floating menus request labels at display time. | Open, Escape, pointer, blur and reopen. Shortcut display before first key and zero hidden menu lookups |
| Quick Input | QuickAccessService observes document input for the controller lifetime. The query or list receives focus on show. Context View and Quick Input use the active layout container. Layout focuses the primary component if the invoker disappears. The picker resolves Quit in capture. Ctrl+P navigates its list while visible. The input box receives the original hit-tested event. | Open, switch, close and reopen, inline suggestion precedence, double and triple click |
| Accessible View | ContextView hosts the view. Its listeners forward body clicks once to the embedded editor and let matching shortcuts bubble. | Caret position, close, outside dismissal and diff focus |
| Notifications | NotificationsController binds keyboard, pointer, blur and leave events to the mounted list. The list uses inline fragments and cell hit regions. | Pre-paint Escape, blur, toast hover, double click, focus and primary action |
| Editor titles | EditorGroupView supplies per-group menu context and listens to the mounted model’s language changes. MultiEditorTabsControl dispatches toolbar and dropdown events. TerminalEditor supplies the profile dropdown. | Markdown source, preview and side opens, Search Again, terminal profiles and narrow tab strips |
| Editor overrides | EditorTypePicker, editorCommands and EditorService resolve the selected inputs and group. EditorResolverService invokes the registered text provider and leaves working copies in place. | Breadcrumbs, Alt-open with selection, multi-selection, default association and provider disposal |
| Breadcrumb input | BreadcrumbsControlCollection binds the active group’s context keys. The mounted bar and picker receive DOM focus. ContextView handles outside presses. Picker keys reach the tree and chord continuations bubble to the window. | Focus, blur, arrows, Enter, Escape, picker chords and palette snapshot |
| Merge input | MergeEditor scopes four actions to the active result pane. Title navigation uses orders 2 and 3. MergeEditorInput.resolve owns one model until pane disposal. | Missing source and retry, repeated resolution, inactive and closed result, ordinary file Save and installed merge case |
| Inline completions | Editor commands use the active controller’s visibility, indentation and edit position keys. The session releases provider lists and clears context when the editor detaches. | Resolver, pending Escape, tab focus, extension host and installed inline-completion cases |
| Extension prompts | The status bar mounts the borrowed input on activation. Its label adopts the same node at paint. The entry captures editing and outside presses. The compiled host follows active text editor mouse events. | Pre-paint typing, prompt disposal, focus restoration and modal switch |
| Initial editor presses | Mounted groups, tabs and crumbs handle presses. The text editor root converts window cells at its mount. EditorPart still selects pane-local controls. ModalEditorPart owns its backdrop, title and drag capture. | Split focus, breadcrumb picker, double-click, resize, release and blur |
| List search and tree find | Sidebar layout and color theme changes supply the title placement. TypeNavigationController input and the tree's pattern and render events update the retained text. The focused query publishes a clipped DOM caret. The breadcrumb picker relays its active tree. | Query and ordinal before paint, filter toggle, focus handoff, close and workspace replacement, UTF-8 boundary, measured caret |
| Sidebar and panel keyboard input | PaneCompositePart focuses mounted content on open. ViewPaneContainer transfers focus on press. List search listens during capture. TerminalTabbedView focuses the active surface or tabs before presentation. | Type navigation, tree find, sidebar shortcuts, Debug Console and commit input to Graph |
| Global tab drag forwarding | EditorDropTarget and PanelPart capture the window pointer. Release, Escape, loss of capture, blur and disposal end gestures. | Tab transfer, copy, double-click and panel reorder tests |
| Surface preparation | Layout owns background changes. ActivityBarPart, SidebarPart, EditorPart, PanelPart and StatusbarPart own presentation registrations and dispose them with the parts. The native frame entry renders the window. | Resize, focus, theme, retained tab, badge and workspace tests |
| Editor and composite layout | EditorGroupView renders titles and panes. SidebarPart and PanelPart lay out active CompositeBody implementations. The mounted EditorPart listener uses the original window target. EditorGroupView converts window cells to pane cells for local controls. | Modal and split editors, extension trees and Refactor Preview reopen |
| First frame and input batches | TerminalHostLoop presents the same window at startup, after input and on wake. The active editor no longer receives a forced refresh. | Two frames with one editor render, SVG startup and installed editing |
| Window pointer input | Native reports and synthetic hint clicks enter `WindowQueue.dispatchPointerInput`. Capture owners handle cancellation on blur or a real resize. | Press and release ordering, cancellation before leave, same-size resize during a drag |
| List and tree context | ListService binds selection, focus and find state to each registration. The focused registration supplies collapse, expand, parent and child keys. Blur reveals false defaults. Last selection remains available independently. | Direct find, blur and disposal, paged multi-selection, hidden tree, scope reuse |
| Image measurements | The image runtime notifies subscribed panes and stores when the protocol or cell size changes. | Replacement store, disposal, visible uploads and cell-only changes |
| Pointer boundaries | Window dispatches mouse enter and leave. The editor view forwards leave through ViewController to content and glyph hovers. Part listeners clear their own highlights. | Hover after repaint, Settings, diff glyph, title bar and status entry |
| Sidebar and panel mouse | SidebarPart and PanelPart focus mounted content on press. ViewPaneContainer, SearchView and TerminalTabbedView own target feedback. | Right sidebar, Search links, panel tabs, Refactor Preview and terminal input |
| Split dividers | Sash and view containers update hover, capture and pointer shape from DOM events. The host no longer looks up separator classes. | Native and glyph borders, Alt resize, snap, collapse, double-click, out-of-window drags and wheel during capture |
| Native file events | The disk provider emits native writes, watcher batches and Git restores. History, editor opening and both language clients subscribe to file service events. | Relative editor opens, public folder deletes, private watches, external reload, dirty conflicts, Markdown diagnostics |
| Empty pane messages | `PaneCompositePart.layoutComposite` uses the active body on open, close, layout, theme and registration changes. Terminal attachment notifies the open panel. | Body registered after open, deregistration, lazy service attachment, retained node identity |
| Composite badges | ViewContainerActivityAction listens to the matching container. Sidebar, panel and activity bar detach on removal and read the action at paint. | Initial binding, reorder, remove and re-add, unrelated activities, ninth horizontal badge and Problems text |
| Problems badges | ActivityUpdater and the status contribution resolve the shared marker service at restoration. PanelPart displays the activity without querying diagnostics. | Initial and changed diagnostic counts, disposal |
| Problems mounting and selection | The panel creates the view on first mount. MarkersView resolves its services, follows list focus and opens through IEditorService. | Direct open and remount, focus loss before paint, multi-root labels and sibling exclusions |
| Problems quick fixes | MarkerViewModel waits for a text model and owns pending work and results. QuickFixAction signals a picker. | Delayed model, removal, replacement during a pick, command and edit |
| Problems filters | FilterWidget owns focus, input, history, deadline and badge. MarkersView listens for file exclusions and MarkersFilters changes. MarkersViewModel publishes mode changes to the view and persisted state. | Marker replacement before expiry, disposal, reloading, title actions, table row identity and 48→110 column resize |
| Terminal panel | The registered merged view handles reveal and close through IViewsService. The controller uses panel layout insets for PTY sizing, and borrows editor focus, keybindings and workspace state. | Reopen with a live service, split sizing and move between editor and panel |
| Panel key forwarding | PanelPart targets the active mounted view. The Problems filter receives mounted control layout on reveal, resize and theme changes. Its focused node owns keyboard input and the clipped caret. | Problems filter history, switching to Debug Console, Escape and panel shortcuts |
| Terminal hints | StatusbarService owns the right-hand entry and its borrowed text. The editor, merge result, Graph, Git and extension integrations use the service. GitHub publish and split actions resolve it on demand. | Caller buffer reuse, overflow, clearing, unsupported split, merge conflict changes, missing publish folder |
| Status keys | The window listener resolves navigation and Escape. StatusbarPart focuses its own container after clearing the entry. StatusbarItem dispatches the current command and arguments, reporting errors via notifications. | Entry navigation, hover dismissal, two Escape presses, Ctrl-Alt-S and command replacement with no open editor |
| Status bar presentation | The registered part schedules a row update on layout, focus, entry visibility, content and style changes. A borrowed input owns a hook only while mounted. | Focus underline, hide/show, accessor update, unchanged label identity and disposal |
| Image keyboard and mouse | ImagePreviewPane binds the selected image input at creation. ImagePreviewPane disposes it after the view and reopens the bound input through IEditorService. | Zoom after activation, fallback with another group active, reload and session restore |
| Settings pointer input | SettingsEditor2 listens on the mounted body. The window owns click activation and default focus. Clear Search returns focus to the query. | Checkbox press and release across repaint, description click, category focus, hover and enum popup |
| Group changes | EditorPart reports grid order changes to EditorGroupView. The mounted empty container receives focus before keyboard input. | Split, move, remove, restore and watermark shortcuts |
| Extension input | BuiltinExtensionHost shares a window registry with its children. EditorPane selects the focused text control. The view relays keydown through ViewController. BuiltinExtensionHost listens on the active editor and detaches with its mouse subscription. | Registration removal during delivery, Vim, Helix, canceled keydown and Tab |
| Focus hints | A desktop action binds F4. Closing the overlay restores focus and applies the chosen action. The controller applies word selection and closes on the window resize event. | Remapping, wheel dismissal, word selection and both Multi Diff fold glyphs |
| Pane input | Registered panes and Markdown listen on their mounted bodies. Text and diff panes apply uncanceled keydown as a native default. Each EditorGroupView registers Tab traversal on its own editor container. The receiving editor inserts each decoded paste as one edit. The editor selection listener sends the delta directly to the extension host. The preview delegate owns clipboard and link actions. Search Editor lays out the query form on mount, resize, height and theme changes. Its focused inputs update before paint. | Preview links, selection copy, side-by-side navigation and inactive query rejection |
| Composite opening | PaneCompositePartService delegates to SidebarPart and PanelPart. Layout reveals a hidden part before opening. A synchronous nested restore returns to the original caller. Menu and drag actions reveal moved views. ViewDescriptorService saves moves. | Hidden sidebar and panel, opening a different composite, preserveFocus, restoration |
| Late language activation | Delayed language and marker decoration singletons serve Problems and Outline. Model events update decorations. DocumentSymbolsOutline observes the provider registry even before activation. | Early diagnostics, deferred quick fixes, Markdown outline created before activation, transient model removal |
| Search model lifetime | SearchResult borrows the window launch directory and binds existing and newly registered models synchronously through IModelService. FileMatch observes edits and model disposal. SearchWindow still collects open paths and manages highlights through groups. | Inactive model, relative paths and late registration |
| Editor disposal | EditorOpening resolves explicit closes and file deletion by group and input. Tab cleanup uses the same disposal function as group transfers. | `editorService.test.zig` closeEditor, Git smoke live resource changes, restored tabs |
| Editor controls | Text panes attach code-editor services, keybindings and labels before opening. DiffEditorWidget binds the registered contributions, breadcrumbs and menus through the instantiation scope. Search Editor uses TextEditorConfiguration directly. | `editorService.test.zig` live lists, contributions, split service identity and teardown. `editorGroupsService.test.zig` preserve-focus moves and reverse moves |
| File opening | EditorOpening uses findGroup once for side requests, including asynchronous reads with preserveFocus. It tracks pending reads by target group. A replacement cancels the read for that group. Closed groups drop their completions. | Overlapping requests in adjacent groups and Markdown navigation |
| Color theme | WorkbenchThemeController publishes the cell palette synchronously. Parts, editor panes and mounted views own subscriptions. Window listeners bind document styles, copy feedback, menu colors and controls. | Change colors with two open tabs, dispose one and update the survivor |
| Icon presentation | WorkbenchThemeController observes product icons and terminal font mode. Problems, language status, notifications and Testing subscribe to the presenter. SCM history subscribes to file icons while mounted. SCMContribution requests presentation after applying settings. | Status bar glyph changes, Changes and Graph configuration |
| Terminal reports | TerminalEditor binds its instance element. TerminalTabbedView receives panel input. TerminalInstance resolves shortcuts before encoding keys, ordered paste and local mouse reports. TerminalConfigurationService detaches its settings listener before replacement. | Repaint, scroll without focus, resize, move between hosts and detached node |
| Native wait and input loop | NativeWindow observes shutdown and owns WaitWindow. TerminalHostLoop drives readiness and joins handlers before returning. | Dirty close, external editor, streamed pager and installed PTY cases |

Earlier extractions include task terminal hosting, focus hints, list search,
theme lifecycle, Problems state and quick fixes, SCM panes, paste and drop,
and presentation hooks. See the [ownership audit](workbench-contribution-ownership.md)
for the distinction between registered contributions and service-owned features.
