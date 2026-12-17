// Port of `src/vs/workbench/services/editor/common/editorResolverService.ts`.
//
// Terminal adaptation: resources are canonical path or URI strings (matching
// `EditorInput.resource` in this repository) rather than `URI` objects, and
// text-backed providers resolve the mounted input in its group so the
// terminal can keep the same text model and working copy across switches.
const EditorInput = @import("../../../common/editor/editorInput.zig").EditorInput;
const GroupIdentifier = @import("../../../common/editor.zig").GroupIdentifier;

const std = @import("std");
const Allocator = std.mem.Allocator;
const Emitter = @import("../../../../base/common/event.zig").Emitter;
const glob = @import("../../../../base/common/glob.zig");
const IDisposable = @import("../../../../base/common/lifecycle.zig").IDisposable;
const PropertySchema = @import("../../../../platform/configuration/common/configurationRegistry.zig").PropertySchema;
const instantiation = @import("../../../../platform/instantiation/common/instantiation.zig");

pub const editor_resolver_service_id = instantiation.ServiceIdentifier(IEditorResolverService, "editorResolverService");

pub const editors_associations_setting_id = "workbench.editorAssociations";
pub const diff_editors_associations_setting_id = "workbench.diffEditorAssociations";
pub const hidden_editor_types_setting_id = "workbench.editor.hiddenEditorTypes";

pub const properties = [_]PropertySchema{
    .{
        .key = editors_associations_setting_id,
        .value_type = "object",
        .markdown_description = "Configure [glob patterns](https://aka.ms/vscode-glob-patterns) to editors (for example `\"*.hex\": \"hexEditor.hexedit\"`). These have precedence over the default behavior.",
        .scope = .WINDOW,
    },
    .{
        .key = diff_editors_associations_setting_id,
        .value_type = "object",
        .markdown_description = "Configure [glob patterns](https://aka.ms/vscode-glob-patterns) to editors for diff views (for example `\"*.md\": \"vscode.markdown.preview.editor\"`). These override `workbench.editorAssociations` for diffs.",
        .scope = .WINDOW,
    },
    .{
        .key = hidden_editor_types_setting_id,
        .value_type = "array",
        .markdown_description = "Configure editor types that are hidden from the editor type picker. The active editor type remains visible.",
        .scope = .WINDOW,
    },
};

pub const EditorAssociation = struct {
    view_type: []const u8,
    filename_pattern: ?[]const u8 = null,
};

pub const RegisteredEditorPriority = enum {
    builtin,
    option,
    exclusive,
    default,
    explicit,
};

pub const RegisteredEditorPriorityInfo = struct {
    editor: RegisteredEditorPriority,
    diff: RegisteredEditorPriority,
    merge: RegisteredEditorPriority,
};

pub fn toRegisteredEditorPriorityInfo(priority: RegisteredEditorPriority) RegisteredEditorPriorityInfo {
    return .{
        .editor = priority,
        .diff = priority,
        .merge = priority,
    };
}

pub const RegisteredEditorInfo = struct {
    id: []const u8,
    label: []const u8,
    detail: ?[]const u8 = null,
    priority: RegisteredEditorPriorityInfo,
};

pub const RegisteredEditorOptions = struct {
    single_per_resource: bool = false,
    resolve_custom_text_editor: ?*const fn (?*anyopaque, GroupIdentifier, *EditorInput, bool) anyerror!void = null,
    can_support_resource: ?*const fn (?*anyopaque, []const u8) bool = null,
    context: ?*anyopaque = null,
};

pub const GetEditorMatchesOptions = struct {
    is_diff_editor: bool = false,
};

pub const EditorMatchRuleSource = enum {
    user_association,
    editor_registration,
    fallback,
};

pub const EditorMatchRule = struct {
    editor: RegisteredEditorInfo,
    priority: RegisteredEditorPriority,
    source: EditorMatchRuleSource,
    association_pattern: []const u8,
    glob_pattern: ?[]const u8 = null,
    association: ?EditorAssociation = null,
};

pub fn isUnconfiguredUniversalOptionalEditorMatch(rule: EditorMatchRule) bool {
    const pattern = rule.glob_pattern orelse return false;
    return rule.source == .editor_registration and
        std.mem.eql(u8, pattern, "*") and
        rule.priority == .option;
}

pub const EditorMatches = struct {
    arena: std.heap.ArenaAllocator,
    matches: []const EditorMatchRule,
    default_rule_index: usize,
    natural_default_rule_index: usize,
    conflicting_default: bool,
    has_exclusive_match: bool,

    pub fn defaultRule(self: *const EditorMatches) EditorMatchRule {
        return self.matches[self.default_rule_index];
    }

    pub fn naturalDefaultRule(self: *const EditorMatches) EditorMatchRule {
        return self.matches[self.natural_default_rule_index];
    }

    pub fn deinit(self: *EditorMatches) void {
        self.arena.deinit();
    }
};

pub const IEditorResolverService = struct {
    context: *anyopaque,
    register_editor: *const fn (*anyopaque, []const u8, RegisteredEditorInfo, RegisteredEditorOptions, bool) anyerror!IDisposable,
    get_editor_matches: *const fn (*anyopaque, Allocator, []const u8, GetEditorMatchesOptions) anyerror!EditorMatches,
    set_default_editor: *const fn (*anyopaque, []const u8, []const u8, bool) anyerror!void,
    remove_diff_editor_association: *const fn (*anyopaque, []const u8, []const u8) anyerror!void,
    get_all_user_associations: *const fn (*anyopaque, Allocator) anyerror![]const EditorAssociation,
    resolve_text_editor: *const fn (*anyopaque, GroupIdentifier, *EditorInput, []const u8) anyerror!void,
    resolve_default_editor_id: *const fn (*anyopaque, Allocator, []const u8, bool) anyerror![]const u8,
    on_did_change_editor_registrations: *Emitter(void),

    pub fn resolveTextEditor(self: IEditorResolverService, group: GroupIdentifier, input: *EditorInput, id: []const u8) !void {
        try self.resolve_text_editor(self.context, group, input, id);
    }

    pub fn registerEditor(
        self: IEditorResolverService,
        glob_pattern: []const u8,
        editor_info: RegisteredEditorInfo,
        options: RegisteredEditorOptions,
        supports_diff: bool,
    ) !IDisposable {
        return self.register_editor(self.context, glob_pattern, editor_info, options, supports_diff);
    }

    pub fn getEditorMatches(
        self: IEditorResolverService,
        allocator: Allocator,
        resource: []const u8,
        options: GetEditorMatchesOptions,
    ) !EditorMatches {
        return self.get_editor_matches(self.context, allocator, resource, options);
    }

    pub fn setDefaultEditor(
        self: IEditorResolverService,
        resource: []const u8,
        editor_id: []const u8,
        for_diff_editor: bool,
    ) !void {
        try self.set_default_editor(self.context, resource, editor_id, for_diff_editor);
    }

    pub fn removeDiffEditorAssociation(
        self: IEditorResolverService,
        resource: []const u8,
        filename_pattern: []const u8,
    ) !void {
        try self.remove_diff_editor_association(self.context, resource, filename_pattern);
    }

    pub fn getAllUserAssociations(self: IEditorResolverService, allocator: Allocator) ![]const EditorAssociation {
        return self.get_all_user_associations(self.context, allocator);
    }

    /// Resolves the effective default editor id for `resource`, freeing the
    /// temporary match structure and returning an owned copy of the id.
    pub fn resolveDefaultEditorId(
        self: IEditorResolverService,
        allocator: Allocator,
        resource: []const u8,
        is_diff_editor: bool,
    ) ![]const u8 {
        return self.resolve_default_editor_id(self.context, allocator, resource, is_diff_editor);
    }
};

pub fn priorityToRank(priority: RegisteredEditorPriority) u8 {
    return switch (priority) {
        .exclusive => 5,
        .default => 4,
        .builtin => 3,
        // Text editor is priority 2
        .option => 1,
        .explicit => 0,
    };
}

pub fn resourceScheme(resource: []const u8) ?[]const u8 {
    const colon = std.mem.indexOfScalar(u8, resource, ':') orelse return null;
    if (colon == 0) return null;
    // Windows drive letter (e.g. `C:\...` or `C:/...`).
    if (colon == 1 and std.ascii.isAlphabetic(resource[0])) return null;
    for (resource[0..colon]) |ch| {
        if (!std.ascii.isAlphanumeric(ch) and ch != '+' and ch != '-' and ch != '.') return null;
    }
    return resource[0..colon];
}

pub fn resourcePathWithoutScheme(resource: []const u8) []const u8 {
    const scheme = resourceScheme(resource) orelse return resource;
    var rest = resource[scheme.len + 1 ..];
    if (std.mem.startsWith(u8, rest, "//")) {
        rest = rest[2..];
        if (std.mem.indexOfScalar(u8, rest, '/')) |slash| {
            return rest[slash..];
        }
        return "";
    }
    return rest;
}

pub fn basenameAny(resource: []const u8) []const u8 {
    const path = resourcePathWithoutScheme(resource);
    var end = path.len;
    while (end > 0 and (path[end - 1] == '/' or path[end - 1] == '\\')) end -= 1;
    var index = end;
    while (index > 0) : (index -= 1) {
        if (path[index - 1] == '/' or path[index - 1] == '\\') return path[index..end];
    }
    return path[0..end];
}

pub fn extnameAny(resource: []const u8) []const u8 {
    const base = basenameAny(resource);
    const dot = std.mem.lastIndexOfScalar(u8, base, '.') orelse return "";
    if (dot == 0) return "";
    return base[dot..];
}

pub fn globMatchesResource(allocator: Allocator, glob_pattern: []const u8, resource: []const u8) bool {
    if (resourceScheme(resource)) |scheme| {
        for ([_][]const u8{ "extension", "webview-panel", "vscode-workspace-trust", "vscode-settings" }) |excluded| {
            if (std.mem.eql(u8, scheme, excluded)) return false;
        }
    }
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();

    const match_on_path = std.mem.indexOfScalar(u8, glob_pattern, '/') != null;
    const target = if (match_on_path) blk: {
        const scheme = resourceScheme(resource) orelse "file";
        const path = resourcePathWithoutScheme(resource);
        break :blk std.fmt.allocPrint(scratch, "{s}:{s}", .{ scheme, path }) catch return false;
    } else basenameAny(resource);

    const expr = glob.Expression.init(scratch, &.{glob_pattern}, .{ .ignore_case = true }) catch return false;
    return expr.matches(target);
}
