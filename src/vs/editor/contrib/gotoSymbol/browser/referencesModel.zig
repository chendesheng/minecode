// Port of `src/vs/editor/contrib/gotoSymbol/browser/referencesModel.ts`.
//
// The model is heap-allocated because every `OneReference` and
// `FileReferences` points back to its owning model. That keeps the upstream
// object graph alive across moves and lets the reference widget own the model
// independently of the arena that produced the provider links.
const std = @import("std");
const support_sort = @import("../../../../../support/sort.zig");
const Allocator = std.mem.Allocator;
const strings = @import("../../../../base/common/strings.zig");
const Emitter = @import("../../../../base/common/event.zig").Emitter;
const range_mod = @import("../../../common/core/range.zig");
const Range = range_mod.Range;
const Position = @import("../../../common/core/position.zig").Position;
const LocationLink = @import("../../../common/languages.zig").LocationLink;
const resolver = @import("../../../common/services/resolverService.zig");
const uri_util = @import("../../../../base/common/stdUri.zig");
const filters = @import("../../../../base/common/filters.zig");

const MAX_SAFE_SMALL_INTEGER: usize = 1 << 30;

/// A stable, pointer-identity wrapper passed through the reference tree.
pub const TreeElement = union(enum) {
    file: *FileReferences,
    reference: *OneReference,
};

pub const Preview = struct {
    value: []u8,
    highlight: filters.Match,
};

/// Port of `FilePreview`. Owns the resolved model reference for one file group
/// and creates the one-line source preview shown in the references tree.
pub const FilePreview = struct {
    model_reference: resolver.ModelReference,

    pub fn dispose(self: *FilePreview) void {
        self.model_reference.dispose();
    }

    pub fn textModel(self: *const FilePreview) *@import("../../../common/model/textModel.zig").TextModel {
        return self.model_reference.object.textEditorModel;
    }

    /// Port of `FilePreview.preview(range, n = 8)`. The returned value is
    /// owned by `allocator`; `highlight` covers the matched reference range.
    pub fn preview(self: *const FilePreview, allocator: Allocator, range: Range, n: usize) !?Preview {
        const model = self.textModel();
        const startLine = range.startLineNumber;
        const startColumn = range.startColumn;
        const before_column = @max(1, startColumn -| n);
        var word = model.getWordUntilPosition(Position.init(startLine, before_column));
        defer word.deinit();
        const before_range = Range.init(startLine, word.startColumn, startLine, startColumn);
        const after_range = Range.init(range.endLineNumber, range.endColumn, range.endLineNumber, MAX_SAFE_SMALL_INTEGER);

        var before_owned = try model.getValueInRange(before_range, null);
        defer before_owned.deinit();
        var inside_owned = try model.getValueInRange(range, null);
        defer inside_owned.deinit();
        var after_owned = try model.getValueInRange(after_range, null);
        defer after_owned.deinit();

        const before = std.mem.trimStart(u8, before_owned.items, " \t\r\n");
        const after = std.mem.trimEnd(u8, after_owned.items, " \t\r\n");
        const value = try std.mem.concat(allocator, u8, &.{ before, inside_owned.items, after });
        errdefer allocator.free(value);
        return .{
            .value = value,
            .highlight = .{ .start = before.len, .end = before.len + inside_owned.items.len },
        };
    }
};

pub const ResolveState = enum { unresolved, pending, resolved };

pub const ResolveWaiter = struct {
    context: *anyopaque,
    complete: *const fn (context: *anyopaque, elements: []*TreeElement) void,
    active: bool = true,
};

/// Port of `FileReferences`. Previews are resolved lazily through
/// `ITextModelService`; a shared pending request feeds all tree waiters.
pub const FileReferences = struct {
    parent: *ReferencesModel,
    uri: []const u8,
    index: usize,
    children: []OneReference = &.{},
    child_elements: []*TreeElement = &.{},
    tree_element: *TreeElement = undefined,
    preview: ?FilePreview = null,
    resolve_state: ResolveState = .unresolved,
    resolve_request: ?resolver.ModelReferenceRequest = null,
    waiters: std.ArrayListUnmanaged(*Waiter) = .empty,

    pub const Waiter = ResolveWaiter;

    pub fn dispose(self: *FileReferences) void {
        if (self.resolve_request) |request| {
            request.cancel();
            self.resolve_request = null;
        }
        for (self.waiters.items) |waiter| waiter.active = false;
        self.waiters.clearRetainingCapacity();
        if (self.preview) |*value| value.dispose();
        self.preview = null;
    }

    pub fn isResolved(self: *const FileReferences) bool {
        return self.resolve_state == .resolved;
    }

    /// Returns the preview for `child` when its file has been resolved. All
    /// children of one group share the group's URI and preview.
    pub fn getPreview(self: *const FileReferences, child: *const OneReference) ?*const FilePreview {
        if (!std.mem.eql(u8, child.uri(), self.uri)) return null;
        return if (self.preview) |*value| value else null;
    }

    pub fn addWaiter(self: *FileReferences, waiter: Waiter) !*Waiter {
        const stored = try self.parent.arena.allocator().create(Waiter);
        stored.* = waiter;
        try self.waiters.append(self.parent.arena.allocator(), stored);
        return stored;
    }

    fn resolveComplete(context: *anyopaque, result: resolver.ModelReferenceResult) void {
        const self: *FileReferences = @ptrCast(@alignCast(context));
        if (self.resolve_state != .pending) return;
        self.resolve_request = null;
        self.resolve_state = .resolved;
        switch (result) {
            .resolved => |reference| {
                self.preview = .{ .model_reference = reference };
            },
            .failure => {},
        }
        // Completion may append/remove waiters through user callbacks, but
        // the list is owned by the model arena and only iterated here.
        for (self.waiters.items) |waiter| {
            if (!waiter.active) continue;
            waiter.active = false;
            waiter.complete(waiter.context, self.child_elements);
        }
        self.waiters.clearRetainingCapacity();
    }

    /// Starts resolution when needed. Returns true when the group is already
    /// resolved (including failed resolutions, which keep the fallback label).
    pub fn ensureResolved(self: *FileReferences, service: resolver.ITextModelService) bool {
        if (self.resolve_state == .resolved) return true;
        if (self.resolve_state == .pending) return false;
        const uri = std.Uri.parse(self.uri) catch {
            self.resolve_state = .resolved;
            return true;
        };
        const request = service.createModelReference(uri, .{ .context = self, .complete = resolveComplete }) catch {
            self.resolve_state = .resolved;
            return true;
        };
        self.resolve_request = request;
        self.resolve_state = .pending;
        return false;
    }
};

pub const OneReference = struct {
    id: usize,
    is_provider_first: bool,
    parent: *FileReferences,
    link: LocationLink,
    tree_element: *TreeElement = undefined,
    range_override: ?Range = null,

    pub fn uri(self: *const OneReference) []const u8 {
        return self.link.uri;
    }

    pub fn range(self: *const OneReference) Range {
        if (self.range_override) |value| return value;
        if (self.link.target_selection_range.startLineNumber == 0 or self.link.target_selection_range.endLineNumber == 0) {
            return self.link.range;
        }
        return self.link.target_selection_range;
    }

    /// Updates the tracked range and notifies the model, like the upstream
    /// range setter firing `onDidChangeReferenceRange`.
    pub fn setRange(self: *OneReference, value: Range) void {
        self.range_override = value;
        self.parent.parent.on_did_change_reference_range.fire(self) catch {};
    }

    pub fn ariaMessage(self: *const OneReference, allocator: Allocator) ![]u8 {
        const basename = try resourceBasename(allocator, self.uri());
        defer allocator.free(basename);
        const value_range = self.range();
        if (self.parent.getPreview(self)) |preview| {
            if (try preview.preview(allocator, value_range, 8)) |value| {
                defer allocator.free(value.value);
                return std.fmt.allocPrint(allocator, "{s} in {s} on line {d} at column {d}", .{
                    value.value,
                    basename,
                    value_range.startLineNumber,
                    value_range.startColumn,
                });
            }
        }
        return std.fmt.allocPrint(allocator, "in {s} on line {d} at column {d}", .{
            basename,
            value_range.startLineNumber,
            value_range.startColumn,
        });
    }
};

pub const ReferencesModel = struct {
    allocator: Allocator,
    arena: std.heap.ArenaAllocator,
    title: []const u8,
    links: []LocationLink,
    groups: []FileReferences,
    group_elements: []*TreeElement = &.{},
    references: []OneReference,
    on_did_change_reference_range: Emitter(*OneReference),

    pub fn init(allocator: Allocator, links: []const LocationLink, title: []const u8) !*ReferencesModel {
        const self = try allocator.create(ReferencesModel);
        self.* = .{
            .allocator = allocator,
            .arena = std.heap.ArenaAllocator.init(allocator),
            .title = "",
            .links = &.{},
            .groups = &.{},
            .group_elements = &.{},
            .references = &.{},
            .on_did_change_reference_range = Emitter(*OneReference).init(allocator),
        };
        errdefer {
            self.on_did_change_reference_range.deinit();
            self.arena.deinit();
            allocator.destroy(self);
        }
        const a = self.arena.allocator();

        const owned_title = try a.dupe(u8, title);
        const owned_links = try a.alloc(LocationLink, links.len);
        for (links, 0..) |link, index| {
            var copy = link;
            copy.uri = try a.dupe(u8, link.uri);
            owned_links[index] = copy;
        }

        self.title = owned_title;
        self.links = owned_links;
        if (owned_links.len == 0) return self;

        const Entry = struct {
            link: LocationLink,
            original_index: usize,
        };
        const entries = try allocator.alloc(Entry, owned_links.len);
        defer allocator.free(entries);
        for (owned_links, 0..) |link, index| entries[index] = .{ .link = link, .original_index = index };
        support_sort.stable(Entry, entries, {}, struct {
            fn lessThan(_: void, x: Entry, y: Entry) bool {
                return compareLocations(x.link, y.link) < 0;
            }
        }.lessThan);

        var unique_count: usize = 0;
        var group_count: usize = 0;
        var previous: ?LocationLink = null;
        for (entries) |entry| {
            if (previous) |last| {
                if (sameLocation(last, entry.link)) continue;
                if (!std.mem.eql(u8, last.uri, entry.link.uri)) group_count += 1;
            } else {
                group_count = 1;
            }
            previous = entry.link;
            unique_count += 1;
        }

        // Grouping and sorting. The model arena owns every child slice,
        // reference and identity wrapper, so pointers remain stable for the
        // tree and decorations manager.
        self.groups = try a.alloc(FileReferences, group_count);
        self.references = try a.alloc(OneReference, unique_count);

        var reference_index: usize = 0;
        var group_index: usize = 0;
        var group_start: usize = 0;
        previous = null;
        for (entries) |entry| {
            if (previous) |last| {
                if (sameLocation(last, entry.link)) continue;
                if (!std.mem.eql(u8, last.uri, entry.link.uri)) {
                    self.groups[group_index].children = self.references[group_start..reference_index];
                    group_index += 1;
                    group_start = reference_index;
                    self.groups[group_index] = .{
                        .parent = self,
                        .uri = entry.link.uri,
                        .index = group_index,
                    };
                }
            } else {
                self.groups[0] = .{
                    .parent = self,
                    .uri = entry.link.uri,
                    .index = 0,
                };
            }
            const reference = &self.references[reference_index];
            reference.* = .{
                .id = reference_index + 1,
                .is_provider_first = entry.original_index == 0,
                .parent = &self.groups[group_index],
                .link = entry.link,
            };
            const element = try a.create(TreeElement);
            element.* = .{ .reference = reference };
            reference.tree_element = element;
            reference_index += 1;
            previous = entry.link;
        }
        self.groups[group_index].children = self.references[group_start..reference_index];

        for (self.groups) |*group| {
            const elements = try a.alloc(*TreeElement, group.children.len);
            for (group.children, 0..) |*child, child_index| elements[child_index] = child.tree_element;
            group.child_elements = elements;
            const element = try a.create(TreeElement);
            element.* = .{ .file = group };
            group.tree_element = element;
        }
        const group_elements = try a.alloc(*TreeElement, self.groups.len);
        for (self.groups, 0..) |*group, group_i| group_elements[group_i] = group.tree_element;
        self.group_elements = group_elements;

        return self;
    }

    pub fn deinit(self: *ReferencesModel) void {
        for (self.groups) |*group| group.dispose();
        self.on_did_change_reference_range.deinit();
        self.arena.deinit();
        const allocator = self.allocator;
        allocator.destroy(self);
    }

    pub fn clone(self: *ReferencesModel) !*ReferencesModel {
        return ReferencesModel.init(self.allocator, self.links, self.title);
    }

    pub fn isEmpty(self: *const ReferencesModel) bool {
        return self.groups.len == 0;
    }

    pub fn referenceCount(self: *const ReferencesModel) usize {
        return self.references.len;
    }

    pub fn firstReference(self: *const ReferencesModel) ?*const OneReference {
        for (self.references) |*reference| {
            if (reference.is_provider_first) return reference;
        }
        if (self.references.len == 0) return null;
        return &self.references[0];
    }

    pub fn nextOrPreviousReference(self: *const ReferencesModel, reference: *const OneReference, next: bool) *const OneReference {
        const parent = reference.parent;
        const child_count = parent.children.len;
        if (child_count == 0) return reference;
        var child_index: usize = 0;
        for (parent.children, 0..) |*child, index| {
            if (child == reference) {
                child_index = index;
                break;
            }
        }

        if (self.groups.len == 1 or (next and child_index + 1 < child_count) or (!next and child_index > 0)) {
            const index = if (next)
                (child_index + 1) % child_count
            else
                (child_index + child_count - 1) % child_count;
            return &parent.children[index];
        }

        const group_index = if (next)
            (parent.index + 1) % self.groups.len
        else
            (parent.index + self.groups.len - 1) % self.groups.len;
        const group = &self.groups[group_index];
        if (group.children.len == 0) return reference;
        return if (next) &group.children[0] else &group.children[group.children.len - 1];
    }

    pub fn nearestReference(self: *const ReferencesModel, resource: []const u8, position: Position) ?*const OneReference {
        if (self.references.len == 0) return null;
        var best_index: usize = 0;
        var best_prefix: usize = 0;
        var best_distance: usize = std.math.maxInt(usize);
        for (self.references, 0..) |reference, index| {
            const prefix = strings.commonPrefixLength(reference.uri(), resource);
            const range = reference.range();
            const distance = distanceTo(range.startLineNumber, range.startColumn, position);
            if (prefix > best_prefix or (prefix == best_prefix and distance < best_distance)) {
                best_index = index;
                best_prefix = prefix;
                best_distance = distance;
            }
        }
        return &self.references[best_index];
    }

    pub fn referenceAt(self: *const ReferencesModel, resource: []const u8, position: Position) ?*const OneReference {
        var owned_position = position;
        for (self.references) |*reference| {
            if (!std.mem.eql(u8, reference.uri(), resource)) continue;
            const range = reference.range();
            if (range.containsPosition(&owned_position)) return reference;
        }
        return null;
    }

    pub fn ariaMessage(self: *const ReferencesModel, allocator: Allocator) ![]u8 {
        if (self.isEmpty()) return allocator.dupe(u8, "No results found");
        if (self.references.len == 1) {
            const path = try resourcePath(allocator, self.references[0].uri());
            defer allocator.free(path);
            return std.fmt.allocPrint(allocator, "Found 1 symbol in {s}", .{path});
        }
        if (self.groups.len == 1) {
            const path = try resourcePath(allocator, self.groups[0].uri);
            defer allocator.free(path);
            return std.fmt.allocPrint(allocator, "Found {d} symbols in {s}", .{ self.references.len, path });
        }
        return std.fmt.allocPrint(allocator, "Found {d} symbols in {d} files", .{ self.references.len, self.groups.len });
    }

    pub fn fileAriaMessage(self: *const FileReferences, allocator: Allocator) ![]u8 {
        const basename = try resourceBasename(allocator, self.uri);
        defer allocator.free(basename);
        const path = try resourcePath(allocator, self.uri);
        defer allocator.free(path);
        const len = self.children.len;
        if (len == 1) return std.fmt.allocPrint(allocator, "1 symbol in {s}, full path {s}", .{ basename, path });
        return std.fmt.allocPrint(allocator, "{d} symbols in {s}, full path {s}", .{ len, basename, path });
    }
};

fn resourcePath(allocator: Allocator, uri_text: []const u8) ![]u8 {
    const parsed = std.Uri.parse(uri_text) catch return allocator.dupe(u8, uri_text);
    if (!std.mem.eql(u8, parsed.scheme, "file")) return allocator.dupe(u8, uri_text);
    return uri_util.fsPath(parsed, allocator) catch allocator.dupe(u8, uri_text);
}

fn resourceBasename(allocator: Allocator, uri_text: []const u8) ![]u8 {
    const path = try resourcePath(allocator, uri_text);
    defer allocator.free(path);
    return allocator.dupe(u8, std.fs.path.basename(path));
}

fn compareLocations(a: LocationLink, b: LocationLink) isize {
    const uri_order = std.mem.order(u8, a.uri, b.uri);
    if (uri_order != .eq) return if (uri_order == .lt) -1 else 1;
    return range_mod.compareRangesUsingStarts(&a.range, &b.range);
}

fn sameLocation(a: LocationLink, b: LocationLink) bool {
    return compareLocations(a, b) == 0;
}

fn distanceTo(line: usize, column: usize, position: Position) usize {
    const line_delta = @abs(@as(isize, @intCast(line)) - @as(isize, @intCast(position.lineNumber)));
    const column_delta = @abs(@as(isize, @intCast(column)) - @as(isize, @intCast(position.column)));
    return @intCast(line_delta * 100 + column_delta);
}
