// Port of `src/vs/workbench/services/editor/browser/editorResolverService.ts`.
//
// Terminal adaptation: editor registration matching, priority sorting, user/
// workspace/default association merging and `setDefaultEditor` persistence are
// ported over `IConfigurationService`. Text-backed editors use a registered
// provider to switch the presentation of an existing input in its group.
const EditorInput = @import("../../../common/editor/editorInput.zig").EditorInput;

const std = @import("std");
const support_sort = @import("../../../../../support/sort.zig");
const Allocator = std.mem.Allocator;
const Emitter = @import("../../../../base/common/event.zig").Emitter;
const IDisposable = @import("../../../../base/common/lifecycle.zig").IDisposable;
const configuration = @import("../../../../platform/configuration/common/configuration.zig");
const IConfigurationService = configuration.IConfigurationService;
const editor_common = @import("../../../common/editor.zig");
const DEFAULT_EDITOR_ASSOCIATION = editor_common.DEFAULT_EDITOR_ASSOCIATION;
const common = @import("../common/editorResolverService.zig");

pub const EditorAssociation = common.EditorAssociation;
pub const EditorMatches = common.EditorMatches;
pub const EditorMatchRule = common.EditorMatchRule;
pub const EditorMatchRuleSource = common.EditorMatchRuleSource;
pub const GetEditorMatchesOptions = common.GetEditorMatchesOptions;
pub const IEditorResolverService = common.IEditorResolverService;
pub const RegisteredEditorInfo = common.RegisteredEditorInfo;
pub const RegisteredEditorOptions = common.RegisteredEditorOptions;
pub const RegisteredEditorPriority = common.RegisteredEditorPriority;
pub const editors_associations_setting_id = common.editors_associations_setting_id;
pub const diff_editors_associations_setting_id = common.diff_editors_associations_setting_id;

const EditorAssociationType = enum {
    editor,
    diff_editor,
    merge_editor,
};

const EditorSelectionSource = enum {
    user_association,
    editor_priority,
    none,
};

const DefaultEditorSelection = struct {
    editor: ?RegisteredEditor = null,
    source: EditorSelectionSource = .none,
    association: ?EditorAssociation = null,
    conflicting_default: bool = false,
};

const RegisteredEditor = struct {
    token: usize,
    glob_pattern: []u8,
    editor_info: RegisteredEditorInfo,
    owned_id: []u8,
    owned_label: []u8,
    owned_detail: ?[]u8,
    options: RegisteredEditorOptions,
    supports_diff: bool,

    fn deinit(self: *RegisteredEditor, allocator: Allocator) void {
        allocator.free(self.glob_pattern);
        allocator.free(self.owned_id);
        allocator.free(self.owned_label);
        if (self.owned_detail) |detail| allocator.free(detail);
    }
};

const IModelService = @import("../../../../editor/common/services/modelService.zig").IModelService;
const UntitledTextEditorService = @import("../../untitled/common/untitledTextEditorService.zig").UntitledTextEditorService;

pub const EditorResolverService = struct {
    allocator: Allocator,
    configuration: IConfigurationService,
    models: ?IModelService = null,
    editors: std.ArrayList(RegisteredEditor) = .empty,
    next_token: usize = 1,
    on_did_change_editor_registrations: Emitter(void),

    const RegistrationHandle = struct {
        service: *EditorResolverService,
        token: usize,
    };

    pub fn init(
        allocator: Allocator,
        config: IConfigurationService,
        models: ?IModelService,
    ) EditorResolverService {
        return .{
            .allocator = allocator,
            .configuration = config,
            .models = models,
            .on_did_change_editor_registrations = Emitter(void).init(allocator),
        };
    }

    pub fn deinit(self: *EditorResolverService) void {
        for (self.editors.items) |*entry| entry.deinit(self.allocator);
        self.editors.deinit(self.allocator);
        self.on_did_change_editor_registrations.deinit();
    }

    pub fn interface(self: *EditorResolverService) IEditorResolverService {
        return .{
            .context = self,
            .register_editor = registerEditorFn,
            .get_editor_matches = getEditorMatchesFn,
            .set_default_editor = setDefaultEditorFn,
            .remove_diff_editor_association = removeDiffEditorAssociationFn,
            .get_all_user_associations = getAllUserAssociationsFn,
            .resolve_text_editor = resolveTextEditorFn,
            .resolve_default_editor_id = resolveDefaultEditorIdFn,
            .on_did_change_editor_registrations = &self.on_did_change_editor_registrations,
        };
    }

    fn registerEditorFn(
        context: *anyopaque,
        glob_pattern: []const u8,
        editor_info: RegisteredEditorInfo,
        options: RegisteredEditorOptions,
        supports_diff: bool,
    ) anyerror!IDisposable {
        const self: *EditorResolverService = @ptrCast(@alignCast(context));
        return self.registerEditor(glob_pattern, editor_info, options, supports_diff);
    }

    fn getEditorMatchesFn(
        context: *anyopaque,
        allocator: Allocator,
        resource: []const u8,
        options: GetEditorMatchesOptions,
    ) anyerror!EditorMatches {
        const self: *EditorResolverService = @ptrCast(@alignCast(context));
        return self.getEditorMatches(allocator, resource, options);
    }

    fn setDefaultEditorFn(
        context: *anyopaque,
        resource: []const u8,
        editor_id: []const u8,
        for_diff_editor: bool,
    ) anyerror!void {
        const self: *EditorResolverService = @ptrCast(@alignCast(context));
        try self.setDefaultEditor(resource, editor_id, for_diff_editor);
    }

    fn removeDiffEditorAssociationFn(
        context: *anyopaque,
        resource: []const u8,
        filename_pattern: []const u8,
    ) anyerror!void {
        const self: *EditorResolverService = @ptrCast(@alignCast(context));
        try self.removeDiffEditorAssociation(resource, filename_pattern);
    }

    fn getAllUserAssociationsFn(
        context: *anyopaque,
        allocator: Allocator,
    ) anyerror![]const EditorAssociation {
        const self: *EditorResolverService = @ptrCast(@alignCast(context));
        return self.getAllUserAssociations(allocator);
    }

    fn resolveTextEditorFn(context: *anyopaque, group: editor_common.GroupIdentifier, input: *EditorInput, id: []const u8) anyerror!void {
        const self: *EditorResolverService = @ptrCast(@alignCast(context));
        // Returning to source dismisses the provider on this group’s input.
        const custom = !std.mem.eql(u8, id, DEFAULT_EDITOR_ASSOCIATION.id);
        const provider_id = if (custom) id else input.editor_id orelse return;
        const entry = findEditor(input.resource orelse "", .editor, self.editors.items, provider_id) orelse return;
        const resolve = entry.options.resolve_custom_text_editor orelse return;
        try resolve(entry.options.context, group, input, custom);
    }

    fn resolveDefaultEditorIdFn(
        context: *anyopaque,
        allocator: Allocator,
        resource: []const u8,
        is_diff_editor: bool,
    ) anyerror![]const u8 {
        const self: *EditorResolverService = @ptrCast(@alignCast(context));
        var matches = try self.getEditorMatches(allocator, resource, .{ .is_diff_editor = is_diff_editor });
        defer matches.deinit();
        return allocator.dupe(u8, matches.defaultRule().editor.id);
    }

    pub fn registerEditor(
        self: *EditorResolverService,
        glob_pattern: []const u8,
        editor_info: RegisteredEditorInfo,
        options: RegisteredEditorOptions,
        supports_diff: bool,
    ) !IDisposable {
        const owned_glob = try self.allocator.dupe(u8, glob_pattern);
        errdefer self.allocator.free(owned_glob);
        const owned_id = try self.allocator.dupe(u8, editor_info.id);
        errdefer self.allocator.free(owned_id);
        const owned_label = try self.allocator.dupe(u8, editor_info.label);
        errdefer self.allocator.free(owned_label);
        const owned_detail: ?[]u8 = if (editor_info.detail) |d| try self.allocator.dupe(u8, d) else null;
        errdefer if (owned_detail) |d| self.allocator.free(d);

        const token = self.next_token;
        self.next_token += 1;

        try self.editors.append(self.allocator, .{
            .token = token,
            .glob_pattern = owned_glob,
            .owned_id = owned_id,
            .owned_label = owned_label,
            .owned_detail = owned_detail,
            .editor_info = .{
                .id = owned_id,
                .label = owned_label,
                .detail = owned_detail,
                .priority = editor_info.priority,
            },
            .options = options,
            .supports_diff = supports_diff,
        });
        errdefer {
            var removed = self.editors.pop().?;
            removed.deinit(self.allocator);
        }

        const handle = try self.allocator.create(RegistrationHandle);
        handle.* = .{ .service = self, .token = token };

        self.on_did_change_editor_registrations.fire({}) catch {};
        return IDisposable.from(RegistrationHandle, handle, disposeRegistration);
    }

    fn disposeRegistration(handle: *RegistrationHandle) void {
        const self = handle.service;
        for (self.editors.items, 0..) |*entry, index| {
            if (entry.token == handle.token) {
                var removed = self.editors.orderedRemove(index);
                removed.deinit(self.allocator);
                break;
            }
        }
        self.allocator.destroy(handle);
        self.on_did_change_editor_registrations.fire({}) catch {};
    }

    pub fn getAllUserAssociations(self: *EditorResolverService, allocator: Allocator) ![]const EditorAssociation {
        return self.getAllUserAssociationsForSetting(allocator, editors_associations_setting_id);
    }

    pub fn getAssociationsForResource(self: *EditorResolverService, allocator: Allocator, resource: []const u8) ![]const EditorAssociation {
        return self.getAssociationsForResourceFromSetting(allocator, resource, editors_associations_setting_id);
    }

    pub fn getEditorMatches(
        self: *EditorResolverService,
        allocator: Allocator,
        resource: []const u8,
        options: GetEditorMatchesOptions,
    ) !EditorMatches {
        var arena = std.heap.ArenaAllocator.init(allocator);
        errdefer arena.deinit();
        const a = arena.allocator();

        const pattern_resource = try self.getResourceForPatternMatching(a, resource);
        const association_type: EditorAssociationType = if (options.is_diff_editor) .diff_editor else .editor;
        const associations = try self.getAssociationsForResourceByType(a, pattern_resource, association_type);
        const editors = try self.findMatchingEditors(a, resource, association_type, associations, pattern_resource);
        const selection = self.getDefaultEditorSelection(resource, association_type, false, editors, associations);
        const natural_editors = try self.findMatchingEditors(a, resource, association_type, &.{}, pattern_resource);
        const natural_selection = self.getDefaultEditorSelection(resource, association_type, false, natural_editors, &.{});

        var unique_editors: std.ArrayList(RegisteredEditor) = .empty;
        for (editors) |entry| {
            const exists = for (unique_editors.items) |existing| {
                if (std.mem.eql(u8, existing.editor_info.id, entry.editor_info.id)) break true;
            } else false;
            if (!exists) try unique_editors.append(a, entry);
        }

        const default_editor_id = if (selection.editor) |ed| ed.editor_info.id else DEFAULT_EDITOR_ASSOCIATION.id;
        const natural_default_editor_id = if (natural_selection.editor) |ed| ed.editor_info.id else DEFAULT_EDITOR_ASSOCIATION.id;

        var matches: std.ArrayList(EditorMatchRule) = .empty;
        for (unique_editors.items) |entry| {
            try matches.append(a, try self.createEditorMatchRule(a, pattern_resource, association_type, entry, associations, selection));
        }

        const has_default_in_matches = for (matches.items) |match| {
            if (std.mem.eql(u8, match.editor.id, DEFAULT_EDITOR_ASSOCIATION.id)) break true;
        } else false;
        if (!has_default_in_matches and
            (std.mem.eql(u8, default_editor_id, DEFAULT_EDITOR_ASSOCIATION.id) or
                std.mem.eql(u8, natural_default_editor_id, DEFAULT_EDITOR_ASSOCIATION.id)))
        {
            const registered_default: ?RegisteredEditorInfo = for (self.editors.items) |entry| {
                if (std.mem.eql(u8, entry.editor_info.id, DEFAULT_EDITOR_ASSOCIATION.id)) break try cloneEditorInfo(a, entry.editor_info);
            } else null;
            const editor_info = registered_default orelse RegisteredEditorInfo{
                .id = DEFAULT_EDITOR_ASSOCIATION.id,
                .label = DEFAULT_EDITOR_ASSOCIATION.display_name,
                .detail = DEFAULT_EDITOR_ASSOCIATION.provider_display_name,
                .priority = common.toRegisteredEditorPriorityInfo(.builtin),
            };
            try matches.insert(a, 0, .{
                .editor = editor_info,
                .priority = .builtin,
                .source = .fallback,
                .association_pattern = try getDefaultAssociationPattern(a, pattern_resource, null),
            });
        }

        const default_rule_index = for (matches.items, 0..) |match, idx| {
            if (std.mem.eql(u8, match.editor.id, default_editor_id)) break idx;
        } else return error.MissingDefaultEditorRule;
        const natural_default_rule_index = for (matches.items, 0..) |match, idx| {
            if (std.mem.eql(u8, match.editor.id, natural_default_editor_id)) break idx;
        } else return error.MissingNaturalDefaultEditorRule;

        var has_exclusive = false;
        for (matches.items) |match| {
            if (match.priority == .exclusive) {
                has_exclusive = true;
                break;
            }
        }

        return .{
            .arena = arena,
            .matches = try matches.toOwnedSlice(a),
            .default_rule_index = default_rule_index,
            .natural_default_rule_index = natural_default_rule_index,
            .conflicting_default = selection.conflicting_default,
            .has_exclusive_match = has_exclusive,
        };
    }

    pub fn setDefaultEditor(
        self: *EditorResolverService,
        resource: []const u8,
        editor_id: []const u8,
        for_diff_editor: bool,
    ) !void {
        const setting_id = if (for_diff_editor) diff_editors_associations_setting_id else editors_associations_setting_id;
        const association_type: EditorAssociationType = if (for_diff_editor) .diff_editor else .editor;
        var matches = try self.getEditorMatches(self.allocator, resource, .{ .is_diff_editor = for_diff_editor });
        defer matches.deinit();

        const default_rule = matches.defaultRule();
        const natural_default_rule = matches.naturalDefaultRule();
        const association_pattern = default_rule.association_pattern;

        if (std.mem.eql(u8, editor_id, natural_default_rule.editor.id)) {
            if (default_rule.source == .user_association) {
                if (try self.getDefaultEditorIdAfterRemovingAssociation(resource, association_type, setting_id, association_pattern)) |next_id| {
                    defer self.allocator.free(next_id);
                    if (std.mem.eql(u8, next_id, editor_id)) {
                        try self.removeUserAssociationForSetting(setting_id, association_pattern);
                        return;
                    }
                }
            }
            if (default_rule.source != .user_association and
                std.mem.eql(u8, default_rule.editor.id, editor_id) and
                !matches.conflicting_default)
            {
                return;
            }
        }

        try self.updateUserAssociationsForSetting(setting_id, association_pattern, editor_id);
    }

    pub fn removeDiffEditorAssociation(
        self: *EditorResolverService,
        resource: []const u8,
        filename_pattern: []const u8,
    ) !void {
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const raw = try self.getRawAssociationsForResourceFromSetting(arena.allocator(), resource, diff_editors_associations_setting_id);
        for (raw) |association| {
            if (association.filename_pattern) |pattern| {
                if (std.mem.eql(u8, pattern, filename_pattern)) {
                    try self.removeUserAssociationForSetting(diff_editors_associations_setting_id, pattern);
                    return;
                }
            }
        }
    }

    fn getResourceForPatternMatching(self: *EditorResolverService, arena: Allocator, resource: []const u8) ![]const u8 {
        const scheme = common.resourceScheme(resource) orelse return resource;
        if (!std.mem.eql(u8, scheme, "untitled") or common.extnameAny(resource).len > 0) {
            return resource;
        }
        const models = self.models orelse return resource;
        const uri = std.Uri.parse(resource) catch return resource;
        if (try UntitledTextEditorService.isUntitledWithAssociatedResource(arena, uri)) return resource;
        const model = models.getModel(uri) orelse return resource;
        const extensions = model.getLanguageExtensions();
        if (extensions.len == 0 or extensions[0].len == 0) return resource;
        // This synthetic path is only for associations and registration globs.
        // canSupportResource still sees the original URI.
        const end = std.mem.indexOfAny(u8, resource, "?#") orelse resource.len;
        return std.fmt.allocPrint(arena, "{s}{s}", .{ resource[0..end], extensions[0] });
    }

    fn createEditorMatchRule(
        self: *EditorResolverService,
        arena: Allocator,
        pattern_resource: []const u8,
        association_type: EditorAssociationType,
        editor: RegisteredEditor,
        associations: []const EditorAssociation,
        selection: DefaultEditorSelection,
    ) !EditorMatchRule {
        _ = self;
        const info = try cloneEditorInfo(arena, editor.editor_info);
        const priority = getEffectivePriority(info, association_type);

        if (selection.editor == null and std.mem.eql(u8, info.id, DEFAULT_EDITOR_ASSOCIATION.id)) {
            return .{
                .editor = info,
                .priority = priority,
                .source = .fallback,
                .association_pattern = try getDefaultAssociationPattern(arena, pattern_resource, null),
            };
        }

        if (selection.editor) |sel| {
            if (std.mem.eql(u8, sel.editor_info.id, info.id)) {
                if (selection.source == .user_association) {
                    const assoc = selection.association.?;
                    return .{
                        .editor = info,
                        .priority = priority,
                        .source = .user_association,
                        .association = assoc,
                        .association_pattern = assoc.filename_pattern orelse try getDefaultAssociationPattern(arena, pattern_resource, sel),
                    };
                }
                if (selection.source == .editor_priority) {
                    return .{
                        .editor = info,
                        .priority = priority,
                        .source = .editor_registration,
                        .glob_pattern = try arena.dupe(u8, sel.glob_pattern),
                        .association_pattern = try getDefaultAssociationPattern(arena, pattern_resource, sel),
                    };
                }
            }
        }

        for (associations) |association| {
            if (std.mem.eql(u8, association.view_type, info.id) and priority != .exclusive) {
                return .{
                    .editor = info,
                    .priority = priority,
                    .source = .user_association,
                    .association = association,
                    .association_pattern = association.filename_pattern orelse try getDefaultAssociationPattern(arena, pattern_resource, editor),
                };
            }
        }

        return .{
            .editor = info,
            .priority = priority,
            .source = .editor_registration,
            .glob_pattern = try arena.dupe(u8, editor.glob_pattern),
            .association_pattern = try getDefaultAssociationPattern(arena, pattern_resource, editor),
        };
    }

    fn getDefaultAssociationPattern(arena: Allocator, resource: []const u8, selected_editor: ?RegisteredEditor) ![]const u8 {
        if (selected_editor) |editor| {
            if (common.globMatchesResource(arena, editor.glob_pattern, resource)) {
                return arena.dupe(u8, editor.glob_pattern);
            }
        }
        return std.fmt.allocPrint(arena, "*{s}", .{common.extnameAny(resource)});
    }

    fn getAssociationsForResourceByType(
        self: *EditorResolverService,
        arena: Allocator,
        resource: []const u8,
        association_type: EditorAssociationType,
    ) ![]const EditorAssociation {
        if (association_type == .editor) {
            return self.getAssociationsForResource(arena, resource);
        }
        const mode_associations = try self.getAssociationsForResourceFromSetting(arena, resource, diff_editors_associations_setting_id);
        if (mode_associations.len > 0) return mode_associations;

        const base = try self.getAssociationsForResource(arena, resource);
        var filtered: std.ArrayList(EditorAssociation) = .empty;
        for (base) |association| {
            if (!self.isExplicitForAssociationType(association.view_type, association_type)) {
                try filtered.append(arena, association);
            }
        }
        return filtered.toOwnedSlice(arena);
    }

    fn isExplicitForAssociationType(self: *const EditorResolverService, view_type: []const u8, association_type: EditorAssociationType) bool {
        for (self.editors.items) |entry| {
            if (std.mem.eql(u8, entry.editor_info.id, view_type)) {
                return getEffectivePriority(entry.editor_info, association_type) == .explicit;
            }
        }
        return false;
    }

    fn getAssociationsForResourceFromSetting(self: *EditorResolverService, arena: Allocator, resource: []const u8, setting_id: []const u8) ![]const EditorAssociation {
        const all = try self.getAllUserAssociationsForSetting(arena, setting_id);
        return self.getMatchingAssociationsForResource(arena, resource, all);
    }

    fn getRawAssociationsForResourceFromSetting(self: *EditorResolverService, arena: Allocator, resource: []const u8, setting_id: []const u8) ![]const EditorAssociation {
        const all = try self.getAllUserAssociationsForSetting(arena, setting_id);
        return getMatchingRawAssociationsForResource(arena, resource, all);
    }

    fn getMatchingAssociationsForResource(
        self: *const EditorResolverService,
        arena: Allocator,
        resource: []const u8,
        associations: []const EditorAssociation,
    ) ![]const EditorAssociation {
        const raw = try getMatchingRawAssociationsForResource(arena, resource, associations);
        var filtered: std.ArrayList(EditorAssociation) = .empty;
        for (raw) |association| {
            const registered = for (self.editors.items) |entry| {
                if (std.mem.eql(u8, entry.editor_info.id, association.view_type)) break true;
            } else false;
            if (registered) try filtered.append(arena, association);
        }
        return filtered.toOwnedSlice(arena);
    }

    fn getMatchingRawAssociationsForResource(
        arena: Allocator,
        resource: []const u8,
        associations: []const EditorAssociation,
    ) ![]const EditorAssociation {
        var matched: std.ArrayList(EditorAssociation) = .empty;
        for (associations) |association| {
            if (association.filename_pattern) |pattern| {
                if (common.globMatchesResource(arena, pattern, resource)) {
                    try matched.append(arena, association);
                }
            }
        }
        support_sort.stable(EditorAssociation, matched.items, {}, struct {
            fn lessThan(_: void, a: EditorAssociation, b: EditorAssociation) bool {
                const a_len = if (a.filename_pattern) |p| p.len else 0;
                const b_len = if (b.filename_pattern) |p| p.len else 0;
                return b_len < a_len;
            }
        }.lessThan);
        return matched.toOwnedSlice(arena);
    }

    fn getAllUserAssociationsForSetting(self: *EditorResolverService, arena: Allocator, setting_id: []const u8) ![]const EditorAssociation {
        const inspected = self.configuration.inspect(setting_id, .{});
        return mergeEditorAssociationSettings(
            arena,
            objectMapOrEmpty(inspected.default),
            objectMapOrEmpty(inspected.workspace),
            objectMapOrEmpty(inspected.user),
        );
    }

    fn mergeEditorAssociationSettings(
        arena: Allocator,
        default_associations: ?std.json.ObjectMap,
        workspace_associations: ?std.json.ObjectMap,
        user_associations: ?std.json.ObjectMap,
    ) ![]const EditorAssociation {
        var raw = std.StringArrayHashMapUnmanaged([]const u8).empty;
        defer raw.deinit(arena);
        // Precedence: workspace > user > default (duplicate keys keep the higher-precedence layer).
        for ([_]?std.json.ObjectMap{ workspace_associations, user_associations, default_associations }) |maybe_map| {
            if (maybe_map) |map| {
                var it = map.iterator();
                while (it.next()) |entry| {
                    if (entry.value_ptr.* != .string) continue;
                    if (raw.contains(entry.key_ptr.*)) continue;
                    try raw.put(arena, try arena.dupe(u8, entry.key_ptr.*), try arena.dupe(u8, entry.value_ptr.string));
                }
            }
        }
        var associations: std.ArrayList(EditorAssociation) = .empty;
        var it = raw.iterator();
        while (it.next()) |entry| {
            try associations.append(arena, .{
                .filename_pattern = entry.key_ptr.*,
                .view_type = entry.value_ptr.*,
            });
        }
        return associations.toOwnedSlice(arena);
    }

    fn updateUserAssociationsForSetting(
        self: *EditorResolverService,
        setting_id: []const u8,
        glob_pattern: []const u8,
        editor_id: []const u8,
    ) !void {
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const current = try self.getAllUserAssociationsForSetting(a, setting_id);
        var map = try toEditorAssociationSetting(a, current, null);
        try map.put(a, try a.dupe(u8, glob_pattern), .{ .string = try a.dupe(u8, editor_id) });
        _ = try self.configuration.requestUpdateResourceValue(setting_id, .{ .object = map }, .{}, null, null);
    }

    fn removeUserAssociationForSetting(
        self: *EditorResolverService,
        setting_id: []const u8,
        glob_pattern: []const u8,
    ) !void {
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const current = try self.getAllUserAssociationsForSetting(a, setting_id);
        const found = for (current) |association| {
            if (association.filename_pattern) |pattern| {
                if (std.mem.eql(u8, pattern, glob_pattern)) break true;
            }
        } else false;
        if (!found) return;
        const map = try toEditorAssociationSetting(a, current, glob_pattern);
        _ = try self.configuration.requestUpdateResourceValue(setting_id, .{ .object = map }, .{}, null, null);
    }

    fn toEditorAssociationSetting(
        arena: Allocator,
        associations: []const EditorAssociation,
        excluded_pattern: ?[]const u8,
    ) !std.json.ObjectMap {
        var map: std.json.ObjectMap = .empty;
        for (associations) |association| {
            if (association.filename_pattern) |pattern| {
                if (excluded_pattern) |excluded| {
                    if (std.mem.eql(u8, pattern, excluded)) continue;
                }
                try map.put(arena, try arena.dupe(u8, pattern), .{ .string = try arena.dupe(u8, association.view_type) });
            }
        }
        return map;
    }

    fn getDefaultEditorIdAfterRemovingAssociation(
        self: *EditorResolverService,
        resource: []const u8,
        association_type: EditorAssociationType,
        setting_id: []const u8,
        glob_pattern: []const u8,
    ) !?[]const u8 {
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const a = arena.allocator();

        const remaining_setting = (try self.getAssociationsAfterRemovingAssociation(a, setting_id, glob_pattern)) orelse return null;
        const pattern_resource = try self.getResourceForPatternMatching(a, resource);
        var associations = try self.getMatchingAssociationsForResource(a, pattern_resource, remaining_setting);
        if (association_type == .diff_editor and associations.len == 0) {
            const base = try self.getAssociationsForResource(a, pattern_resource);
            var filtered: std.ArrayList(EditorAssociation) = .empty;
            for (base) |association| {
                if (!self.isExplicitForAssociationType(association.view_type, association_type)) {
                    try filtered.append(a, association);
                }
            }
            associations = try filtered.toOwnedSlice(a);
        }

        const editors = try self.findMatchingEditors(a, resource, association_type, associations, pattern_resource);
        const selection = self.getDefaultEditorSelection(resource, association_type, false, editors, associations);
        if (selection.conflicting_default) return null;
        const result_id = if (selection.editor) |ed| ed.editor_info.id else DEFAULT_EDITOR_ASSOCIATION.id;
        return try self.allocator.dupe(u8, result_id);
    }

    fn getAssociationsAfterRemovingAssociation(
        self: *EditorResolverService,
        arena: Allocator,
        setting_id: []const u8,
        glob_pattern: []const u8,
    ) !?[]const EditorAssociation {
        const inspected = self.configuration.inspect(setting_id, .{});
        const has_user = inspected.user != null;
        const has_workspace = inspected.workspace != null;
        const has_folder = inspected.workspace_folder != null;
        const configured_target_count = @as(usize, @intFromBool(has_folder)) + @intFromBool(has_workspace) + @intFromBool(has_user);
        if (configured_target_count != 1) return null;

        const current = try self.getAllUserAssociationsForSetting(arena, setting_id);
        const updated_setting = try toEditorAssociationSetting(arena, current, glob_pattern);
        if (has_workspace) {
            return try mergeEditorAssociationSettings(
                arena,
                objectMapOrEmpty(inspected.default),
                updated_setting,
                objectMapOrEmpty(inspected.user),
            );
        }
        if (has_user) {
            return try mergeEditorAssociationSettings(
                arena,
                objectMapOrEmpty(inspected.default),
                objectMapOrEmpty(inspected.workspace),
                updated_setting,
            );
        }
        return null;
    }

    fn findMatchingEditors(
        self: *const EditorResolverService,
        arena: Allocator,
        resource: []const u8,
        association_type: EditorAssociationType,
        user_settings: []const EditorAssociation,
        pattern_resource: []const u8,
    ) ![]const RegisteredEditor {
        var matching: std.ArrayList(RegisteredEditor) = .empty;
        for (self.editors.items) |entry| {
            if (association_type == .diff_editor and !entry.supports_diff) continue;
            if (entry.options.can_support_resource) |can_support| {
                if (!can_support(entry.options.context, resource)) continue;
            }
            const found_in_settings = for (user_settings) |setting| {
                if (std.mem.eql(u8, setting.view_type, entry.editor_info.id)) break true;
            } else false;
            if ((found_in_settings and getEffectivePriority(entry.editor_info, association_type) != .exclusive) or
                common.globMatchesResource(arena, entry.glob_pattern, pattern_resource))
            {
                try matching.append(arena, entry);
            }
        }
        const SortCtx = struct {
            assoc_type: EditorAssociationType,
            fn lessThan(ctx: @This(), a: RegisteredEditor, b: RegisteredEditor) bool {
                const a_rank = common.priorityToRank(getEffectivePriority(a.editor_info, ctx.assoc_type));
                const b_rank = common.priorityToRank(getEffectivePriority(b.editor_info, ctx.assoc_type));
                if (a_rank == b_rank) {
                    return b.glob_pattern.len < a.glob_pattern.len;
                }
                return b_rank < a_rank;
            }
        };
        support_sort.stable(RegisteredEditor, matching.items, SortCtx{ .assoc_type = association_type }, SortCtx.lessThan);
        return matching.toOwnedSlice(arena);
    }

    fn getDefaultEditorSelection(
        self: *const EditorResolverService,
        resource: []const u8,
        association_type: EditorAssociationType,
        exclusive_only: bool,
        editors: []const RegisteredEditor,
        associations_from_setting: []const EditorAssociation,
    ) DefaultEditorSelection {
        _ = self;
        const min_priority: RegisteredEditorPriority = if (exclusive_only) .exclusive else .builtin;
        const min_rank = common.priorityToRank(min_priority);

        var possible_count: usize = 0;
        var first_possible: ?RegisteredEditor = null;
        var first_supported: ?RegisteredEditor = null;
        var non_exclusive_supported_count: usize = 0;

        for (editors) |entry| {
            const priority = getEffectivePriority(entry.editor_info, association_type);
            if (common.priorityToRank(priority) >= min_rank and !std.mem.eql(u8, entry.editor_info.id, DEFAULT_EDITOR_ASSOCIATION.id)) {
                possible_count += 1;
                if (first_possible == null) first_possible = entry;
                const supported = if (entry.options.can_support_resource) |cb| cb(entry.options.context, resource) else true;
                if (supported) {
                    if (first_supported == null) first_supported = entry;
                    if (priority != .exclusive) non_exclusive_supported_count += 1;
                }
            }
        }

        if (possible_count == 0) {
            const association = if (!exclusive_only and associations_from_setting.len > 0) associations_from_setting[0] else null;
            const editor = if (association) |assoc| findEditor(resource, association_type, editors, assoc.view_type) else null;
            return if (editor != null and association != null)
                .{ .editor = editor, .source = .user_association, .association = association, .conflicting_default = false }
            else
                .{ .editor = null, .source = .none, .conflicting_default = false };
        }

        const configured_editor = if (associations_from_setting.len > 0)
            findEditor(resource, association_type, editors, associations_from_setting[0].view_type)
        else
            null;
        const exclusive_editor: ?RegisteredEditor = if (first_possible != null and getEffectivePriority(first_possible.?.editor_info, association_type) == .exclusive)
            first_possible
        else
            null;

        if (configured_editor != null and exclusive_editor == null) {
            return .{
                .editor = configured_editor,
                .source = .user_association,
                .association = associations_from_setting[0],
                .conflicting_default = false,
            };
        }

        const selected_editor = exclusive_editor orelse first_supported orelse first_possible;
        const conflicting_default = associations_from_setting.len == 0 and non_exclusive_supported_count > 1;
        return .{
            .editor = selected_editor,
            .source = .editor_priority,
            .conflicting_default = conflicting_default,
        };
    }

    fn findEditor(
        resource: []const u8,
        association_type: EditorAssociationType,
        editors: []const RegisteredEditor,
        editor_id: []const u8,
    ) ?RegisteredEditor {
        for (editors) |entry| {
            if (association_type == .diff_editor and !entry.supports_diff) continue;
            if (!std.mem.eql(u8, entry.editor_info.id, editor_id)) continue;
            if (entry.options.can_support_resource) |cb| {
                if (!cb(entry.options.context, resource)) continue;
            }
            return entry;
        }
        return null;
    }

    fn getEffectivePriority(editor_info: RegisteredEditorInfo, association_type: EditorAssociationType) RegisteredEditorPriority {
        return switch (association_type) {
            .diff_editor => editor_info.priority.diff,
            .merge_editor => editor_info.priority.merge,
            .editor => editor_info.priority.editor,
        };
    }

    fn cloneEditorInfo(arena: Allocator, info: RegisteredEditorInfo) !RegisteredEditorInfo {
        return .{
            .id = try arena.dupe(u8, info.id),
            .label = try arena.dupe(u8, info.label),
            .detail = if (info.detail) |d| try arena.dupe(u8, d) else null,
            .priority = info.priority,
        };
    }

    fn objectMapOrEmpty(value: ?*const configuration.Value) ?std.json.ObjectMap {
        const ptr = value orelse return null;
        return switch (ptr.*) {
            .object => |map| map,
            else => null,
        };
    }
};
