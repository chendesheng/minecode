// Workbench adapter bridging `MarkdownLanguageFeatures` and the built-in
// `markdown-language-features` paste/drop/copy-files providers to workspace,
// configuration, file, marker, and command services.
// The embedded client subscribes to workspace and configuration events
// directly in place of the client synchronization in client/client.ts.
//
// Portable adaptation of the VS Code API callbacks that
// `extensions/markdown-language-features/src/languageFeatures/...` reads from
// `vscode.workspace` and `vscode.languages`.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const markdown_ls = @import("markdown_language_server");
const markdown_service_config = markdown_ls.config;
const markdown_service_workspace = markdown_ls.workspace;
const markdown_paste_drop = @import("../languageFeatures/pasteDropProviders.zig");
const markdown_smart = @import("../languageFeatures/copyFiles/smartDropOrPaste.zig");
const markdown_copy_files = @import("../languageFeatures/copyFiles/copyFiles.zig");
const markdown_drop_resource = @import("../languageFeatures/copyFiles/dropOrPasteResource.zig");
const markdown_uri = @import("../util/uri.zig");

const markdown_client = @import("../../../../vs/workbench/services/language/common/markdownLanguageClient.zig");
const markdown_features_mod = @import("../../../../vs/workbench/services/language/common/markdownLanguageFeatures.zig");
const WorkspaceContextService = @import("../../../../vs/workbench/services/workspaces/common/workspaceContextService.zig").WorkspaceContextService;
const configuration = @import("../../../../vs/platform/configuration/common/configuration.zig");
const files = @import("../../../../vs/platform/files/common/files.zig");
const MarkerService = @import("../../../../vs/platform/markers/common/markerService.zig").MarkerService;
const markers_mod = @import("../../../../vs/platform/markers/common/markers.zig");
const client_commands = @import("client.zig");
const platform_commands = @import("../../../../vs/platform/commands/common/commands.zig");
const ITextModel = @import("../../../../vs/editor/common/model.zig").ITextModel;
const Range = @import("../../../../vs/editor/common/core/range.zig").Range;
const Position = @import("../../../../vs/editor/common/core/position.zig").Position;
const languages = @import("../../../../vs/editor/common/languages.zig");
const go_to_commands = @import("../../../../vs/editor/contrib/gotoSymbol/browser/goToCommands.zig");
const time_compat = @import("../../../../vs/base/common/timeCompat.zig");

const Subscription = @import("../../../../vs/base/common/event.zig").SignalSubscription;

pub const MarkdownWorkbenchAdapter = struct {
    allocator: Allocator,
    io: Io,
    workspace: *WorkspaceContextService,
    configuration_api: configuration.IConfigurationService,
    file_service_api: files.IFileService,
    marker_service: ?*MarkerService,
    features: *markdown_features_mod.MarkdownLanguageFeatures,
    commands: *platform_commands.CommandRegistry,
    editors: @import("../../../../vs/editor/browser/services/codeEditorService.zig").ICodeEditorService,
    file_listener: ?Subscription = null,
    workspace_listener: ?Subscription = null,
    configuration_listener: ?Subscription = null,

    /// Wires workspace, configuration, paste/drop, diagnostics, and code-action
    /// callbacks into `self.features`. The caller must keep `self` at a stable
    /// address while `self.features` is active.
    pub fn attach(self: *MarkdownWorkbenchAdapter) !void {
        errdefer self.detach();
        self.file_listener = try self.file_service_api.on_did_files_change.listenDisposable(self, onDidFilesChange);
        self.workspace_listener = try self.workspace.on_did_change_workspace_folders.listenSignal(self, onWorkspaceFoldersChanged);
        if (self.configuration_api.on_did_change_configuration) |event|
            self.configuration_listener = try event.listenDisposable(self, onConfigurationChanged);
        self.syncWorkspaceFolders();
        self.syncConfiguration();

        self.features.setPasteDropWorkspace(.{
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
        self.features.link_column = .{ .context = self, .beside = openBeside };
        self.features.setOccurrencesHighlightEnabled(self, occurrencesHighlightEnabled);
        self.features.setPathCompletionsSettings(self, pathCompletionSettingsCallback);
        self.features.setPasteDropSettings(.{
            .context = self,
            .update_links_on_paste = updateLinksOnPaste,
            .paste_url = pasteUrlSetting,
            .paste_enabled = pasteEnabledSetting,
            .drop_enabled = dropEnabledSetting,
            .drop_copy_into_workspace = dropCopyIntoWorkspaceSetting,
            .paste_copy_into_workspace = pasteCopyIntoWorkspaceSetting,
        });
        self.features.setDiagnosticsOptions(self, diagnosticOptions);
        self.features.setDiagnosticsPublisher(self, publishDiagnostics);
        self.features.setCodeActionDiagnostics(self, collectCodeActionDiagnostics);
        try client_commands.registerCommands(self.commands);
    }

    pub fn detach(self: *MarkdownWorkbenchAdapter) void {
        client_commands.unregisterCommands(self.commands);
        self.features.link_column = null;
        if (self.configuration_listener) |listener| listener.dispose();
        if (self.workspace_listener) |listener| listener.dispose();
        self.configuration_listener = null;
        self.workspace_listener = null;
        if (self.file_listener) |listener| listener.dispose();
        self.file_listener = null;
    }

    // The embedded server also needs linked resources and directory
    // notifications. Match its open documents by canonical URI identity.
    fn onDidFilesChange(event: files.FileChangesEvent, self: *MarkdownWorkbenchAdapter) !void {
        if (self.features.client == null) return;
        var scratch = std.heap.ArenaAllocator.init(self.allocator);
        defer scratch.deinit();
        for (event.changes) |change| {
            const uri = std.Uri.parse(change.resource) catch continue;
            if (!std.ascii.eqlIgnoreCase(uri.scheme, "file")) continue;
            const key = try @import("../../../../vs/base/common/stdUri.zig").resourceKey(scratch.allocator(), uri);
            self.features.notifyFileChange(key, switch (change.type) {
                .UPDATED => .changed,
                .ADDED => .created,
                .DELETED => .deleted,
            });
        }
    }

    fn onWorkspaceFoldersChanged(self: *MarkdownWorkbenchAdapter) !void {
        self.syncWorkspaceFolders();
    }

    fn onConfigurationChanged(change: configuration.Change, self: *MarkdownWorkbenchAdapter) !void {
        // Rebinding the complete settings model emits an empty key list.
        if ((change.keys.len != 0 or change.overrides.len != 0) and
            !configuration.affectsConfiguration(change, "markdown")) return;
        self.syncConfiguration();
        self.features.refreshDiagnostics();
    }

    fn syncWorkspaceFolders(self: *MarkdownWorkbenchAdapter) void {
        const folders = self.workspace.getWorkspace().folders.items;
        if (folders.len == 0) {
            self.features.setWorkspaceFolders(&.{});
            return;
        }
        var arena_state = std.heap.ArenaAllocator.init(self.allocator);
        defer arena_state.deinit();
        const paths = arena_state.allocator().alloc([]const u8, folders.len) catch return;
        for (folders, 0..) |folder, index| {
            paths[index] = folder.resource;
        }
        self.features.setWorkspaceFolders(paths);
    }

    fn syncConfiguration(self: *MarkdownWorkbenchAdapter) void {
        const style: markdown_client.PreferredMdPathExtensionStyle = blk: {
            const text = self.configuration_api.getString("markdown.preferredMdPathExtensionStyle") orelse break :blk .include_extension;
            if (std.mem.eql(u8, text, "removeExtension")) break :blk .remove_extension;
            break :blk .include_extension;
        };
        self.features.setPreferredMdPathExtensionStyle(style);
    }

    // MdLinkOpener.openResolvedDocumentLink consults open text editors
    // before applying markdown.links.openLocation to a new destination.
    fn openBeside(context: *anyopaque, url: []const u8) bool {
        const self: *MarkdownWorkbenchAdapter = @ptrCast(@alignCast(context));
        const location = self.configuration_api.getString("markdown.links.openLocation") orelse return false;
        if (!std.mem.eql(u8, location, "beside")) return false;
        const target = std.Uri.parse(url) catch return false;
        if (!std.mem.eql(u8, target.scheme, "file")) return false;
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const resources = @import("../../../../vs/base/common/stdUri.zig");
        const path = resources.fsPath(target, arena.allocator()) catch return false;
        for (self.editors.listCodeEditors()) |editor| {
            const model = editor.getModel() orelse continue;
            const resource = model.uri();
            if (!std.mem.eql(u8, resource.scheme, "file")) continue;
            const current = resources.fsPath(resource, arena.allocator()) catch continue;
            if (std.mem.eql(u8, path, current)) return false;
        }
        return true;
    }

    pub fn activeResource(context: *anyopaque, arena: Allocator) ?[]const u8 {
        const self: *MarkdownWorkbenchAdapter = @ptrCast(@alignCast(context));
        const editor = self.editors.getActiveCodeEditor() orelse return null;
        const model = editor.getModel() orelse return null;
        return @import("../../../../vs/base/common/stdUri.zig").resourceKey(arena, model.uri()) catch null;
    }

    pub fn showFileReferences(
        context: *anyopaque,
        resource: []const u8,
        locations: []const markdown_client.ReferenceLocation,
    ) !void {
        const self: *MarkdownWorkbenchAdapter = @ptrCast(@alignCast(context));
        var arena_state = std.heap.ArenaAllocator.init(self.allocator);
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
        _ = try self.commands.executeWithArgument(
            "editor.action.showReferences",
            platform_commands.CommandArgument.from(go_to_commands.GenericLocationsArgs, &args),
        );
    }

    fn configResource(arena: Allocator, document_uri: ?[]const u8) ?[]const u8 {
        const text = document_uri orelse return null;
        const parsed = markdown_uri.parse(arena, text) catch return text;
        if (std.ascii.eqlIgnoreCase(parsed.scheme, "file")) {
            return markdown_uri.nativeFsPath(arena, parsed) catch text;
        }
        return text;
    }

    fn occurrencesHighlightEnabled(context: *anyopaque, document_uri: ?[]const u8) bool {
        const self: *MarkdownWorkbenchAdapter = @ptrCast(@alignCast(context));
        var arena_state = std.heap.ArenaAllocator.init(self.allocator);
        defer arena_state.deinit();
        const resource = configResource(arena_state.allocator(), document_uri);
        if (self.configuration_api.getValueWithOverrides("markdown.occurrencesHighlight.enabled", .{ .resource = resource })) |value| {
            if (value.* == .bool) return value.bool;
        }
        return false;
    }

    fn pathCompletionSettingsCallback(
        context: *anyopaque,
        document_uri: ?[]const u8,
    ) markdown_features_mod.PathCompletionSettings {
        const self: *MarkdownWorkbenchAdapter = @ptrCast(@alignCast(context));
        return self.pathCompletionSettings(document_uri);
    }

    fn pathCompletionSettings(
        self: *MarkdownWorkbenchAdapter,
        document_uri: ?[]const u8,
    ) markdown_features_mod.PathCompletionSettings {
        var settings = markdown_features_mod.PathCompletionSettings{};
        var arena_state = std.heap.ArenaAllocator.init(self.allocator);
        defer arena_state.deinit();
        const resource = configResource(arena_state.allocator(), document_uri);
        if (self.configuration_api.getValueWithOverrides("markdown.suggest.paths.enabled", .{ .resource = resource })) |value| {
            if (value.* == .bool) settings.enabled = value.bool;
        }
        const path_completions = markdown_ls.pathCompletions;
        if (self.configuration_api.getValueWithOverrides("markdown.suggest.paths.includeWorkspaceHeaderCompletions", .{ .resource = resource })) |value| {
            if (value.* == .string) {
                settings.include_workspace_header_completions = path_completions.includeWorkspaceHeaderCompletionsFromSetting(value.string);
            }
        }
        return settings;
    }

    fn diagnosticOptions(
        context: *anyopaque,
        arena: Allocator,
        document_uri: ?[]const u8,
    ) markdown_ls.diagnostics.DiagnosticOptions {
        const self: *MarkdownWorkbenchAdapter = @ptrCast(@alignCast(context));
        const resource = configResource(arena, document_uri);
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
            .validate_references = self.diagnosticLevelFor("markdown.validate.referenceLinks.enabled", resource),
            .validate_fragment_links = self.diagnosticLevelFor("markdown.validate.fragmentLinks.enabled", resource),
            .validate_file_links = self.diagnosticLevelFor("markdown.validate.fileLinks.enabled", resource),
            .validate_markdown_file_link_fragments = self.diagnosticLevelFor("markdown.validate.fileLinks.markdownFragmentLinks", resource),
            .validate_unused_link_definitions = self.diagnosticLevelFor("markdown.validate.unusedLinkDefinitions.enabled", resource),
            .validate_duplicate_link_definitions = self.diagnosticLevelFor("markdown.validate.duplicateLinkDefinitions.enabled", resource),
            .ignore_links = ignore_links,
        };
    }

    fn diagnosticLevelFor(
        self: *MarkdownWorkbenchAdapter,
        key: []const u8,
        resource: ?[]const u8,
    ) ?markdown_ls.diagnostics.DiagnosticLevel {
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

    fn publishDiagnostics(
        context: *anyopaque,
        resource: []const u8,
        version: u32,
        values: []const markdown_ls.diagnostics.Diagnostic,
    ) void {
        const self: *MarkdownWorkbenchAdapter = @ptrCast(@alignCast(context));
        const service = self.marker_service orelse return;
        var arena_state = std.heap.ArenaAllocator.init(self.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const parsed = std.Uri.parse(resource) catch return;
        const marker_resource = markers_mod.Resource.fromUri(arena, parsed) catch return;
        var data: std.ArrayList(markers_mod.MarkerData) = .empty;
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
            data.append(arena, .{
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
    fn collectCodeActionDiagnostics(
        context: *anyopaque,
        allocator: Allocator,
        model: ITextModel,
        range: Range,
    ) anyerror![]const markdown_client.CodeActionDiagnostic {
        const self: *MarkdownWorkbenchAdapter = @ptrCast(@alignCast(context));
        const service = self.marker_service orelse return &.{};
        var arena_state = std.heap.ArenaAllocator.init(self.allocator);
        defer arena_state.deinit();
        const scratch = arena_state.allocator();
        const resource = try markers_mod.Resource.fromUri(scratch, model.uri());
        const found = try service.read(scratch, .{ .resource = resource, .owner = "markdown" });
        var result: std.ArrayList(markdown_client.CodeActionDiagnostic) = .empty;
        errdefer result.deinit(allocator);
        for (found) |marker| {
            const marker_range = Range.init(
                marker.start_line_number,
                marker.start_column,
                marker.end_line_number,
                marker.end_column,
            );
            if (Range.intersectRanges(&range, &marker_range) == null) continue;
            const code_text = marker.code orelse continue;
            const code = markdown_features_mod.diagnosticCodeFromString(code_text) orelse continue;
            try result.append(allocator, .{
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
        return result.toOwnedSlice(allocator);
    }

    fn updateLinksOnPaste(context: *anyopaque) bool {
        const self: *MarkdownWorkbenchAdapter = @ptrCast(@alignCast(context));
        return self.configuration_api.getBool("markdown.editor.updateLinksOnPaste.enabled", true);
    }

    fn pasteUrlSetting(context: *anyopaque) markdown_smart.InsertMarkdownLink {
        const self: *MarkdownWorkbenchAdapter = @ptrCast(@alignCast(context));
        return markdown_paste_drop.insertMarkdownLinkFromSetting(
            self.configuration_api.getString("markdown.editor.pasteUrlAsFormattedLink.enabled"),
            .smartWithSelection,
        );
    }

    fn pasteEnabledSetting(context: *anyopaque) markdown_smart.InsertMarkdownLink {
        const self: *MarkdownWorkbenchAdapter = @ptrCast(@alignCast(context));
        if (self.configuration_api.getValue("markdown.editor.filePaste.enabled") != null) {
            return copyFilesInsertSetting(self.configuration_api, "markdown.editor.filePaste.enabled");
        }
        return copyFilesInsertSetting(self.configuration_api, "markdown.editor.paste.enabled");
    }

    fn dropEnabledSetting(context: *anyopaque) markdown_smart.InsertMarkdownLink {
        const self: *MarkdownWorkbenchAdapter = @ptrCast(@alignCast(context));
        return copyFilesInsertSetting(self.configuration_api, "markdown.editor.drop.enabled");
    }

    fn dropCopyIntoWorkspaceSetting(context: *anyopaque) markdown_drop_resource.CopyFilesSettings {
        const self: *MarkdownWorkbenchAdapter = @ptrCast(@alignCast(context));
        return markdown_drop_resource.readCopyFilesSettings(
            self.configuration_api.getString("markdown.editor.drop.copyIntoWorkspace"),
        );
    }

    fn pasteCopyIntoWorkspaceSetting(context: *anyopaque) markdown_drop_resource.CopyFilesSettings {
        const self: *MarkdownWorkbenchAdapter = @ptrCast(@alignCast(context));
        return markdown_drop_resource.readCopyFilesSettings(
            self.configuration_api.getString("markdown.editor.paste.copyIntoWorkspace"),
        );
    }

    /// Builds a `file:` URI for a workspace folder path, matching the language
    /// client's `file://{path}` convention.
    fn pasteDropFolderUri(arena: Allocator, folder: []const u8) ?markdown_uri.URI {
        const text = std.fmt.allocPrint(arena, "file://{s}", .{folder}) catch return null;
        return markdown_uri.parse(arena, text) catch null;
    }

    fn pasteDropGetWorkspaceFolder(context: *anyopaque, arena: Allocator, uri: markdown_uri.URI) ?markdown_uri.URI {
        const self: *MarkdownWorkbenchAdapter = @ptrCast(@alignCast(context));
        const path = markdown_uri.fsPath(arena, uri) catch return null;
        const folder = self.workspace.getWorkspaceFolder(path) orelse return null;
        return pasteDropFolderUri(arena, folder.resource);
    }

    fn pasteDropGetWorkspaceFolders(context: *anyopaque, arena: Allocator) ![]const markdown_uri.URI {
        const self: *MarkdownWorkbenchAdapter = @ptrCast(@alignCast(context));
        const folders = self.workspace.getWorkspace().folders.items;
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
        const self: *MarkdownWorkbenchAdapter = @ptrCast(@alignCast(context));
        var arena_state = std.heap.ArenaAllocator.init(self.allocator);
        defer arena_state.deinit();
        const resource = try std.Uri.parse(try uri.toString(arena_state.allocator()));
        const stat = try self.file_service_api.stat(resource);
        return .{ .type = stat.type };
    }

    fn pasteDropOpenDocument(context: *anyopaque, arena: Allocator, uri: markdown_uri.URI) anyerror!?markdown_service_workspace.OwnedTextDocument {
        const self: *MarkdownWorkbenchAdapter = @ptrCast(@alignCast(context));
        // Open editor documents win over the file service, exactly like
        // `vscode.workspace.openTextDocument`.
        if (try self.features.openDocumentText(arena, uri)) |document| return document;
        const document_uri = try uri.toString(arena);
        const resource = try std.Uri.parse(document_uri);
        const contents = self.file_service_api.readFile(arena, resource) catch return null;
        return try markdown_service_workspace.OwnedTextDocument.initOwned(arena, document_uri, "markdown", 0, contents);
    }

    fn pasteDropCopyFileConfiguration(context: *anyopaque, arena: Allocator, uri: markdown_uri.URI) !markdown_copy_files.CopyFileConfiguration {
        const self: *MarkdownWorkbenchAdapter = @ptrCast(@alignCast(context));
        // Resource-scoped lookups take the native path identity the workspace
        // context and configuration services use.
        const resource = markdown_uri.nativeFsPath(arena, uri) catch try uri.toString(arena);
        const overrides: configuration.Overrides = .{ .resource = resource };

        var destinations: std.ArrayList(markdown_copy_files.DestinationEntry) = .empty;
        if (self.configuration_api.getValueWithOverrides("markdown.copyFiles.destination", overrides)) |value| {
            switch (value.*) {
                .object => |object| {
                    for (object.keys(), object.values()) |pattern, item| {
                        switch (item) {
                            .string => |dest| try destinations.append(arena, .{ .glob = pattern, .dest = dest }),
                            else => {},
                        }
                    }
                },
                else => {},
            }
        }

        var overwrite: markdown_copy_files.OverwriteBehavior = .name_incrementally;
        if (self.configuration_api.getValueWithOverrides("markdown.copyFiles.overwriteBehavior", overrides)) |value| {
            switch (value.*) {
                .string => |text| overwrite = markdown_copy_files.readOverwriteBehavior(text),
                else => {},
            }
        }
        return .{ .destination = try destinations.toOwnedSlice(arena), .overwrite_behavior = overwrite };
    }

    fn pasteDropConfigFor(context: *anyopaque, arena: Allocator, uri: markdown_uri.URI) markdown_service_config.LsConfiguration {
        const self: *MarkdownWorkbenchAdapter = @ptrCast(@alignCast(context));
        var config = markdown_service_config.LsConfiguration{};
        const resource = markdown_uri.nativeFsPath(arena, uri) catch uri.toString(arena) catch return config;
        if (self.configuration_api.getValueWithOverrides("markdown.preferredMdPathExtensionStyle", .{ .resource = resource })) |value| {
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
        const self: *MarkdownWorkbenchAdapter = @ptrCast(@alignCast(context));
        var snippets = markdown_paste_drop.MediaSnippets{};
        const resource = markdown_uri.nativeFsPath(arena, uri) catch uri.toString(arena) catch return snippets;
        const overrides: configuration.Overrides = .{ .resource = resource };
        if (self.configuration_api.getValueWithOverrides("markdown.editor.filePaste.videoSnippet", overrides)) |value| {
            switch (value.*) {
                .string => |text| snippets.video = text,
                else => {},
            }
        }
        if (self.configuration_api.getValueWithOverrides("markdown.editor.filePaste.audioSnippet", overrides)) |value| {
            switch (value.*) {
                .string => |text| snippets.audio = text,
                else => {},
            }
        }
        return snippets;
    }

    fn pasteDropNowMs(context: *anyopaque) i64 {
        const self: *MarkdownWorkbenchAdapter = @ptrCast(@alignCast(context));
        return time_compat.milliTimestamp(self.io);
    }

    fn copyFilesInsertSetting(config: configuration.IConfigurationService, key: []const u8) markdown_smart.InsertMarkdownLink {
        const value = config.getValue(key) orelse return .smart;
        return switch (value.*) {
            .bool => |enabled| if (enabled) .smart else .never,
            .string => |text| markdown_paste_drop.insertMarkdownLinkFromSetting(text, .smart),
            else => .smart,
        };
    }
};
