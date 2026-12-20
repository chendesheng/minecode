// Port of `FilesFilter`, `ExplorerDataSource` and
// `ExplorerCompressionDelegate` from
// `src/vs/workbench/contrib/files/browser/views/explorerViewer.ts`.
//
// The browser filter owns a parsed `files.exclude` expression per workspace
// root, an ignore tree per root and the "folder leads to an exception" state
// used by `evaluateExcludeTreeEntry`. This port keeps that behavior and the
// upstream method names (`filter`, `isIgnored`, `isExcepted` through the
// parsed expression, `prepare` for ignore files).
//
// Terminal adaptations:
// - resources are canonical path strings, not `URI` objects;
// - directory listings, symlink type resolution and the directory's
//   `.gitignore`/`.ignore` reads run on the async Io through
//   `ExplorerDataSource`; `prepare` remains a synchronous fallback for model
//   tests, replacing the browser's `processIgnoreFile` and file watcher;
// - the local Explorer model supplies closest-root lookup. Visible editors
//   are borrowed from IEditorService for the duration of each query;
// - `files.exclude` sibling clauses (`{ when: ... }`) are evaluated through
//   the `hasSibling` query, like upstream; the terminal query reads the
//   parent's resolved children.
//
// `ExplorerDataSource` and `ExplorerCompressionDelegate` are ported below.
// `ExplorerDelegate` and `FilesRenderer` from the same upstream file are not
// part of this port; the terminal tree owns row virtualization and painting.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const dispatch = @import("../../../../../base/common/windowDispatch.zig");

const glob = @import("../../../../../base/common/glob.zig");
const tree = @import("../../../../../base/browser/ui/tree/tree.zig");
const TreeVisibility = tree.TreeVisibility;
const async_tree = @import("../../../../../base/browser/ui/tree/asyncDataTree.zig");
const explorer = @import("../../common/explorerModel.zig");
const ExplorerItem = explorer.ExplorerItem;
const ExplorerInput = explorer.ExplorerInput;
const ignore_file_module = @import("../../../../services/search/common/ignoreFile.zig");
const IgnoreFile = ignore_file_module.IgnoreFile;
const configuration_mod = @import("../../../../../platform/configuration/common/configuration.zig");
const IConfigurationService = configuration_mod.IConfigurationService;

const max_ignore_file_size: usize = 1024 * 1024;

/// One ignore file read by the async directory job. `name` is a static
/// `ignore_file_names` entry; `contents` is owned by the job result until the
/// filter parses it on the TUI thread.
pub const IgnoreFileContents = struct {
    name: []const u8,
    contents: []const u8,
};

const IEditorService = @import("../../../../services/editor/common/editorService.zig").IEditorService;
const EditorInput = @import("../../../../common/editor/editorInput.zig").EditorInput;
const paths = @import("../../../../../platform/files/common/files.zig");

/// Changes to excludes, ignore files or editor visibility refresh the tree.
pub const ChangeCallback = struct {
    context: *anyopaque,
    callback: *const fn (context: *anyopaque) void,
};

/// Upstream `FilesFilter` asks `IExplorerService.getEditableData(stat)` so the
/// item currently being edited stays visible regardless of exclusions, ignore
/// files or editor visibility. This callback is the terminal owner lookup.
pub const EditablePredicate = struct {
    context: *anyopaque,
    is_editable: *const fn (context: *anyopaque, item: *ExplorerItem) bool,
};

/// Applies the Explorer's `files.exclude` expression and, when enabled, one
/// ignore chain per resolved directory. Both settings are resource-scoped, so
/// each workspace root gets its own parsed root filter; the ignore-chain map is
/// keyed by the directory whose children are being resolved, mirroring
/// upstream's per-root ignore tree.
pub const FilesFilter = struct {
    allocator: Allocator,
    io: Io,
    configuration: IConfigurationService,
    /// Owns every ignore file loaded while resolving directories.
    files: std.ArrayList(*IgnoreFile),
    /// Directory item -> ignore chain that applies to its children.
    chains: std.AutoHashMap(*ExplorerItem, ?*const IgnoreFile),
    /// Workspace root -> parsed `files.exclude` and ignore setting.
    roots: std.AutoHashMap(*ExplorerItem, *RootFilter),
    /// Excluded folders that are shown because an exception could match
    /// beneath them, mirroring upstream `foldersLeadingToExceptions`.
    folders_leading_to_exceptions: std.AutoHashMap(*ExplorerItem, void),
    editors: ?*const IEditorService = null,
    model: ?*explorer.ExplorerModel = null,
    editable_predicate: ?EditablePredicate = null,
    configuration_listener: ?@import("../../../../../base/common/event.zig").SignalSubscription = null,
    visible_listener: ?@import("../../../../../base/common/event.zig").SignalSubscription = null,
    // Input identity only. An input that left the visible set can already be disposed.
    editors_affecting_filter: std.AutoHashMapUnmanaged(*EditorInput, void) = .empty,
    on_change: ?ChangeCallback = null,

    const RootFilter = struct {
        parsed: glob.ParsedExcludeExpression,
        exclude_git_ignore: bool,
    };

    pub fn init(
        allocator: Allocator,
        io: Io,
        configuration: IConfigurationService,
    ) FilesFilter {
        return .{
            .allocator = allocator,
            .io = io,
            .configuration = configuration,
            .files = .empty,
            .chains = std.AutoHashMap(*ExplorerItem, ?*const IgnoreFile).init(allocator),
            .roots = std.AutoHashMap(*ExplorerItem, *RootFilter).init(allocator),
            .folders_leading_to_exceptions = std.AutoHashMap(*ExplorerItem, void).init(allocator),
        };
    }

    pub fn attachConfiguration(self: *FilesFilter) !void {
        if (self.configuration_listener != null) return;
        const changes = self.configuration.on_did_change_configuration orelse return;
        self.configuration_listener = try changes.listenDisposable(self, onConfigurationChanged);
    }

    fn onConfigurationChanged(change: configuration_mod.Change, self: *FilesFilter) !void {
        // A replaced configuration source publishes a full default reset.
        if ((change.source == .DEFAULT and change.keys.len == 0) or
            configuration_mod.affectsConfiguration(change, "files.exclude") or
            configuration_mod.affectsConfiguration(change, "explorer.excludeGitIgnore"))
        {
            self.updateConfiguration();
        }
    }

    pub fn deinit(self: *FilesFilter) void {
        if (self.configuration_listener) |listener| listener.dispose();
        if (self.visible_listener) |listener| listener.dispose();
        self.editors_affecting_filter.deinit(self.allocator);
        var roots = self.roots.valueIterator();
        while (roots.next()) |root_filter| {
            root_filter.*.parsed.deinit();
            self.allocator.destroy(root_filter.*);
        }
        self.roots.deinit();
        for (self.files.items) |ignore_file| ignore_file.deinit();
        self.files.deinit(self.allocator);
        self.chains.deinit();
        self.folders_leading_to_exceptions.deinit();
    }

    pub fn attachEditors(self: *FilesFilter, model: *explorer.ExplorerModel, editors: *const IEditorService) !void {
        const listener = try editors.on_did_visible_editors_change.listenSignal(self, onVisibleEditorsChanged);
        if (self.visible_listener) |old| old.dispose();
        self.visible_listener = listener;
        self.editors = editors;
        self.model = model;
    }

    fn onVisibleEditorsChanged(self: *FilesFilter) !void {
        var editors = self.editors.?.visibleEditors();
        var should_fire = false;
        while (editors.next()) |editor| {
            const item = self.model.?.findClosest(editor.resource orelse continue) orelse continue;
            if (item.is_excluded) {
                should_fire = true;
                break;
            }
        }
        var affected = self.editors_affecting_filter.keyIterator();
        while (affected.next()) |editor| {
            var visible = self.editors.?.visibleEditors();
            while (visible.next()) |input| {
                if (editor.* == input) break;
            } else {
                should_fire = true;
                break;
            }
        }
        if (should_fire) {
            self.editors_affecting_filter.clearRetainingCapacity();
            if (self.on_change) |callback| callback.callback(callback.context);
        }
    }

    pub fn setOnChange(self: *FilesFilter, callback: ?ChangeCallback) void {
        self.on_change = callback;
    }

    /// Re-parses every root configuration after `files.exclude` or
    /// `explorer.excludeGitIgnore` changes. Existing ignore chains are kept.
    pub fn updateConfiguration(self: *FilesFilter) void {
        var roots = self.roots.valueIterator();
        while (roots.next()) |root_filter| {
            root_filter.*.parsed.deinit();
            self.allocator.destroy(root_filter.*);
        }
        self.roots.clearRetainingCapacity();
        self.folders_leading_to_exceptions.clearRetainingCapacity();
        self.editors_affecting_filter.clearRetainingCapacity();
        if (self.on_change) |callback| callback.callback(callback.context);
    }

    /// Reads `<directory>/.gitignore` and `.ignore` on top of the enclosing
    /// directory's chain and records the chain for `directory`'s children.
    /// Kept for model tests and callers outside the async Explorer path.
    pub fn prepare(self: *FilesFilter, directory: *ExplorerItem) !void {
        const root_filter = try self.rootFilter(directory.root());
        if (!root_filter.exclude_git_ignore or self.chains.contains(directory)) return;

        var contents_list: std.ArrayList(IgnoreFileContents) = .empty;
        defer {
            for (contents_list.items) |entry| self.allocator.free(entry.contents);
            contents_list.deinit(self.allocator);
        }
        for (ignore_file_module.ignore_file_names) |name| {
            const path = try std.fs.path.join(self.allocator, &.{ directory.resource, name });
            defer self.allocator.free(path);
            const contents = Io.Dir.cwd().readFileAlloc(
                self.io,
                path,
                self.allocator,
                .limited(max_ignore_file_size),
            ) catch continue;
            try contents_list.append(self.allocator, .{ .name = name, .contents = contents });
        }
        try self.prepareWithContents(directory, contents_list.items);
    }

    /// Applies ignore-file contents read by the asynchronous directory job.
    /// The parser copies what it needs into the ignore-file arena, so the
    /// caller may free the slices after this returns.
    pub fn prepareWithContents(
        self: *FilesFilter,
        directory: *ExplorerItem,
        contents_list: []const IgnoreFileContents,
    ) !void {
        const root_filter = try self.rootFilter(directory.root());
        if (!root_filter.exclude_git_ignore or self.chains.contains(directory)) return;

        var current: ?*const IgnoreFile = null;
        if (directory.parent) |parent| {
            if (self.chains.get(parent)) |chain| current = chain;
        }

        var changed = false;
        for (contents_list) |entry| {
            const ignore_file = try IgnoreFile.init(
                self.allocator,
                entry.contents,
                directory.resource,
                current,
                false,
            );
            errdefer ignore_file.deinit();
            try self.files.append(self.allocator, ignore_file);
            current = ignore_file;
            changed = true;
        }

        try self.chains.put(directory, current);
        if (changed and self.on_change != null) {
            const callback = self.on_change.?;
            callback.callback(callback.context);
        }
    }

    /// Upstream `FilesFilter.filter`: updates `item.is_excluded`, returns
    /// whether the tree should show the item. `parent_visibility == .hidden`
    /// keeps the whole subtree hidden. An excluded folder is still visible when
    /// an exception could match beneath it, so the walker can reveal the
    /// exception.
    pub fn filter(
        self: *FilesFilter,
        item: *ExplorerItem,
        parent_visibility: TreeVisibility,
    ) bool {
        item.is_excluded = false;
        _ = self.folders_leading_to_exceptions.remove(item);

        if (parent_visibility == .hidden) {
            item.is_excluded = true;
            return false;
        }
        if (self.editable_predicate) |predicate| {
            if (predicate.is_editable(predicate.context, item)) return true;
        }

        const root_filter = self.rootFilter(item.root()) catch return true;
        // Upstream always shows the ignore file itself so the user can edit
        // the file that hides its siblings. This port also reads `.ignore`.
        if (root_filter.exclude_git_ignore and isIgnoreFile(item.name)) return true;

        const parent = item.parent;
        const parent_excluded = if (parent) |value|
            value.is_excluded or self.folders_leading_to_exceptions.contains(value)
        else
            false;

        var hidden_context = HiddenContext{ .filter = self, .item = item };
        var sibling_context = SiblingContext{ .parent = parent };
        const result = glob.evaluateExcludeTreeEntry(&root_filter.parsed, .{
            .path = relativePath(item),
            .basename = item.name,
            .is_directory = item.is_directory,
            .is_parent_excluded = parent_excluded,
            .is_hidden = if (root_filter.exclude_git_ignore)
                .{ .context = &hidden_context, .callback = isHiddenCallback }
            else
                null,
            .has_sibling = if (parent != null)
                .{ .context = &sibling_context, .callback = hasSiblingCallback }
            else
                null,
        });

        if (!result.is_excluded) return true;

        if (result.is_visited) {
            self.folders_leading_to_exceptions.put(item, {}) catch {};
            return true;
        }

        item.is_excluded = true;
        const service = self.editors orelse return false;
        var visible = service.visibleEditors();
        while (visible.next()) |editor| {
            const resource = editor.resource orelse continue;
            if (!paths.pathEqual(resource, item.resource, explorer.ignore_path_case) and
                !paths.isParent(resource, item.resource, explorer.ignore_path_case)) continue;
            const folder = self.model.?.context.getWorkspaceFolder(item.resource) orelse return false;
            if (!paths.pathEqual(folder.resource, item.root().resource, explorer.ignore_path_case)) return false;
            self.editors_affecting_filter.put(self.allocator, editor, {}) catch return true;
            return true;
        }
        return false;
    }

    /// Upstream `isIgnored`: whether the resource is hidden by an ignore file
    /// and not re-included by an exclude exception or an exception-leading
    /// folder.
    pub fn isIgnored(self: *FilesFilter, item: *ExplorerItem) bool {
        if (!self.isGitIgnored(item)) return false;

        const root_filter = self.rootFilter(item.root()) catch return false;
        const relative = relativePath(item);
        if (root_filter.parsed.isExcepted(relative, item.name)) return false;
        if (item.is_directory and root_filter.parsed.couldExceptionMatchBeneath(relative)) return false;
        return true;
    }

    fn isGitIgnored(self: *FilesFilter, item: *ExplorerItem) bool {
        const chain = self.chainFor(item) orelse return false;
        return !ignore_file_module.isPathIncluded(chain, item.resource, item.is_directory);
    }

    /// Nearest prepared ignore chain for the item's parent. The terminal
    /// Explorer prepares a directory before resolving its children; this walk
    /// keeps nested items correct when only an ancestor was prepared.
    fn chainFor(self: *FilesFilter, item: *ExplorerItem) ?*const IgnoreFile {
        var parent = item.parent;
        while (parent) |value| {
            if (self.chains.get(value)) |chain| return chain;
            parent = value.parent;
        }
        return null;
    }

    fn rootFilter(self: *FilesFilter, root: *ExplorerItem) !*RootFilter {
        if (self.roots.get(root)) |root_filter| return root_filter;

        const entries = try buildExcludeEntries(self.allocator, self.configuration, root.resource);
        defer self.allocator.free(entries);

        const root_filter = try self.allocator.create(RootFilter);
        errdefer self.allocator.destroy(root_filter);
        root_filter.* = .{
            .parsed = try glob.ParsedExcludeExpression.init(self.allocator, entries, .{}),
            .exclude_git_ignore = getBoolForResource(
                self.configuration,
                "explorer.excludeGitIgnore",
                root.resource,
                true,
            ),
        };
        errdefer root_filter.parsed.deinit();
        try self.roots.put(root, root_filter);
        return root_filter;
    }
};

const HiddenContext = struct {
    filter: *FilesFilter,
    item: *ExplorerItem,
};

const SiblingContext = struct {
    parent: ?*ExplorerItem,
};

fn hasSiblingCallback(context: *anyopaque, name: []const u8) bool {
    const sibling: *SiblingContext = @ptrCast(@alignCast(context));
    const parent = sibling.parent orelse return false;
    return parent.getChild(name) != null;
}

fn isHiddenCallback(context: *anyopaque) bool {
    const hidden: *HiddenContext = @ptrCast(@alignCast(context));
    return hidden.filter.isGitIgnored(hidden.item);
}

fn isIgnoreFile(name: []const u8) bool {
    return std.mem.eql(u8, name, ".gitignore") or std.mem.eql(u8, name, ".ignore");
}

fn getBoolForResource(
    configuration: IConfigurationService,
    section: []const u8,
    resource: []const u8,
    default: bool,
) bool {
    const value = configuration.getValueWithOverrides(section, .{ .resource = resource }) orelse return default;
    return switch (value.*) {
        .bool => |inner| inner,
        else => default,
    };
}

/// The `files.exclude` object is an ordered expression: `true` enables a
/// pattern, `false` disables it, and a leading `!` marks an exception.
/// Object values are sibling clauses: `{ when: "..." }` becomes an
/// `ExcludeEntry.when` and is evaluated with the sibling query.
fn buildExcludeEntries(
    allocator: Allocator,
    configuration: IConfigurationService,
    resource: []const u8,
) ![]glob.ExcludeEntry {
    const value = configuration.getValueWithOverrides("files.exclude", .{ .resource = resource }) orelse
        return allocator.alloc(glob.ExcludeEntry, 0);

    var entries: std.ArrayList(glob.ExcludeEntry) = .empty;
    errdefer entries.deinit(allocator);
    if (value.* == .object) {
        var iterator = value.object.iterator();
        while (iterator.next()) |entry| {
            switch (entry.value_ptr.*) {
                .object => |clause| {
                    const when = if (clause.get("when")) |when_value| switch (when_value) {
                        .string => |text| text,
                        else => null,
                    } else null;
                    try entries.append(allocator, .{
                        .pattern = entry.key_ptr.*,
                        .when = when,
                    });
                },
                .bool => |enabled| try entries.append(allocator, .{
                    .pattern = entry.key_ptr.*,
                    .enabled = enabled,
                }),
                else => {},
            }
        }
    }
    return entries.toOwnedSlice(allocator);
}

fn relativePath(item: *ExplorerItem) []const u8 {
    const root = item.root();
    if (item == root) return "";
    const resource = item.resource;
    const root_resource = root.resource;
    if (std.mem.startsWith(u8, resource, root_resource)) {
        var index = root_resource.len;
        if (index < resource.len and (resource[index] == '/' or resource[index] == '\\')) index += 1;
        return resource[index..];
    }
    return resource;
}

/// Port of `ExplorerDataSource.getChildren` from `explorerViewer.ts`.
///
/// The synchronous branch is upstream's fast path for already-resolved
/// children. A directory that has not been listed yet returns a pending
/// request; the actual `readdir` and symlink `stat` run on the workbench async
/// Io. Job-owned entry data uses the thread-safe smp allocator and is copied
/// into `ExplorerItem`s on the window thread when the listing completes.
pub const ExplorerDataSource = struct {
    pub const Children = async_tree.Children(*ExplorerItem);
    pub const Interface = async_tree.IAsyncDataSource(ExplorerInput, *ExplorerItem);

    delivery: @import("../../../../../base/common/windowDispatch.zig").Task = .{},
    allocator: Allocator,
    io: Io,
    filter: *FilesFilter,
    sort_order: explorer.SortOrder,

    const Entry = struct {
        name: []u8,
        file_type: u8,
    };

    const LoadedEntries = struct {
        entries: []Entry,
        ignore_files: []IgnoreFileContents,
    };

    const LoadResult = union(enum) {
        entries: LoadedEntries,
        err: anyerror,
    };

    const LoadJob = struct {
        owner: *ExplorerDataSource,
        future: Io.Future(LoadResult),
        done: std.atomic.Value(bool) = .init(false),
        item: *ExplorerItem,
        path: []u8,
        io: Io,
    };

    pub fn init(
        allocator: Allocator,
        io: Io,
        filter: *FilesFilter,
        sort_order: explorer.SortOrder,
    ) ExplorerDataSource {
        return .{
            .allocator = allocator,
            .io = io,
            .filter = filter,
            .sort_order = sort_order,
        };
    }

    pub fn interface(self: *ExplorerDataSource) Interface {
        return .{
            .context = self,
            .has_children = hasChildren,
            .get_children = getChildren,
        };
    }

    pub fn setSortOrder(self: *ExplorerDataSource, sort_order: explorer.SortOrder) void {
        self.sort_order = sort_order;
    }

    fn hasChildren(_: *anyopaque, element: *ExplorerItem) bool {
        return element.is_directory;
    }

    fn getChildren(context: *anyopaque, element: async_tree.DataElement(ExplorerInput, *ExplorerItem)) Children {
        const self: *ExplorerDataSource = @ptrCast(@alignCast(context));
        switch (element) {
            .input => |input| switch (input) {
                .roots => |roots| return .{ .items = roots },
                .folder => |root| return self.childrenFor(root),
            },
            .item => |item| return self.childrenFor(item),
        }
    }

    fn childrenFor(self: *ExplorerDataSource, item: *ExplorerItem) Children {
        if (!item.is_directory) return .{ .items = &.{} };
        if (item.is_directory_resolved) return .{ .items = item.children.items };

        const job = self.createJob(item) catch return .{ .items = &.{} };
        const pending = async_tree.Pending(*ExplorerItem){
            .context = job,
            .poll = pollJob,
            .cancel = cancelJob,
        };
        return .{ .pending = pending };
    }

    fn createJob(self: *ExplorerDataSource, item: *ExplorerItem) !*LoadJob {
        const job = try self.allocator.create(LoadJob);
        errdefer self.allocator.destroy(job);
        const path = try self.allocator.dupe(u8, item.resource);
        errdefer self.allocator.free(path);
        job.* = .{
            .owner = self,
            .future = undefined,
            .item = item,
            .path = path,
            .io = self.io,
        };
        job.future = self.io.async(runLoad, .{job});
        return job;
    }

    fn runLoad(job: *LoadJob) LoadResult {
        defer job.owner.delivery.post();
        defer job.done.store(true, .release);
        return dispatch.workerCall(job.io, loadDetached, .{ dispatch.backingIo(job.io), job.path });
    }

    fn loadDetached(io: Io, directory_path: []const u8) LoadResult {
        const allocator = std.heap.smp_allocator;
        var dir = Io.Dir.cwd().openDir(io, directory_path, .{ .iterate = true }) catch |err| return .{ .err = err };
        defer dir.close(io);

        var entries: std.ArrayList(Entry) = .empty;
        var iterator = dir.iterate();
        while (true) {
            const next = iterator.next(io) catch |err| {
                freeEntryList(allocator, &entries);
                return .{ .err = err };
            };
            const entry = next orelse break;
            if (std.mem.eql(u8, entry.name, ".") or std.mem.eql(u8, entry.name, "..")) continue;
            const name = allocator.dupe(u8, entry.name) catch |err| {
                freeEntryList(allocator, &entries);
                return .{ .err = err };
            };
            entries.append(allocator, .{
                .name = name,
                .file_type = explorer.entryFileType(io, allocator, directory_path, entry),
            }) catch |err| {
                allocator.free(name);
                freeEntryList(allocator, &entries);
                return .{ .err = err };
            };
        }
        const owned_entries = entries.toOwnedSlice(allocator) catch |err| {
            freeEntryList(allocator, &entries);
            return .{ .err = err };
        };
        errdefer freeEntries(owned_entries);

        var ignore_files: std.ArrayList(IgnoreFileContents) = .empty;
        errdefer {
            for (ignore_files.items) |entry| allocator.free(entry.contents);
            ignore_files.deinit(allocator);
        }
        for (ignore_file_module.ignore_file_names) |name| {
            const path = std.fs.path.join(allocator, &.{ directory_path, name }) catch continue;
            defer allocator.free(path);
            const contents = Io.Dir.cwd().readFileAlloc(
                io,
                path,
                allocator,
                .limited(max_ignore_file_size),
            ) catch continue;
            ignore_files.append(allocator, .{ .name = name, .contents = contents }) catch |err| {
                allocator.free(contents);
                freeEntries(owned_entries);
                return .{ .err = err };
            };
        }
        return .{ .entries = .{
            .entries = owned_entries,
            .ignore_files = ignore_files.toOwnedSlice(allocator) catch |err| {
                for (ignore_files.items) |entry| allocator.free(entry.contents);
                ignore_files.deinit(allocator);
                freeEntries(owned_entries);
                return .{ .err = err };
            },
        } };
    }

    fn freeEntryList(allocator: Allocator, entries: *std.ArrayList(Entry)) void {
        for (entries.items) |entry| allocator.free(entry.name);
        entries.deinit(allocator);
    }

    fn pollJob(context: *anyopaque) ?async_tree.Result(*ExplorerItem) {
        const job: *LoadJob = @ptrCast(@alignCast(context));
        if (!job.done.load(.acquire)) return null;
        const result = job.future.await(job.io);
        const item = job.item;
        const self = job.owner;
        defer destroyJob(job);
        switch (result) {
            .entries => |loaded| {
                defer freeEntries(loaded.entries);
                defer freeIgnoreContents(loaded.ignore_files);
                for (loaded.entries) |entry| {
                    const path = std.fs.path.join(self.allocator, &.{ item.resource, entry.name }) catch continue;
                    defer self.allocator.free(path);
                    const child = ExplorerItem.createWithFileType(
                        self.allocator,
                        path,
                        entry.name,
                        item,
                        entry.file_type,
                    ) catch continue;
                    item.children.append(self.allocator, child) catch {
                        child.destroy();
                        continue;
                    };
                }
                item.sortChildren(self.sort_order);
                item.is_directory_resolved = true;
                self.filter.prepareWithContents(item, loaded.ignore_files) catch {};
                return .{ .items = item.children.items };
            },
            .err => |err| return .{ .err = err },
        }
    }

    fn cancelJob(context: *anyopaque) void {
        const job: *LoadJob = @ptrCast(@alignCast(context));
        const result = job.future.cancel(job.io);
        switch (result) {
            .entries => |loaded| {
                freeEntries(loaded.entries);
                freeIgnoreContents(loaded.ignore_files);
            },
            .err => {},
        }
        destroyJob(job);
    }

    fn freeEntries(entries: []Entry) void {
        const allocator = std.heap.smp_allocator;
        for (entries) |entry| allocator.free(entry.name);
        allocator.free(entries);
    }

    fn freeIgnoreContents(entries: []IgnoreFileContents) void {
        const allocator = std.heap.smp_allocator;
        for (entries) |entry| allocator.free(entry.contents);
        allocator.free(entries);
    }

    fn destroyJob(job: *LoadJob) void {
        job.owner.allocator.free(job.path);
        job.owner.allocator.destroy(job);
    }
};
