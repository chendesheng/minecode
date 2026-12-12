// Port of `vscode-json-languageservice/src/services/jsonSchemaService.ts`.
//
// Synchronous in-process port (promise chains replaced by direct calls;
// worker-level async scheduling happens in `JsonService`/`Client`).
// All schema nodes live in service-owned arenas so cyclic `$ref` graphs are
// freed cleanly without leaks.

const std = @import("std");
const Allocator = std.mem.Allocator;
const jsonc = @import("../../../jsonc-parser/src/main.zig");
const types = @import("../jsonLanguageTypes.zig");
const schema_mod = @import("../jsonSchema.zig");
const parser = @import("../parser/jsonParser.zig");
const uri_util = @import("../uri.zig");
const strings = @import("../utils/strings.zig");
const glob = @import("../utils/glob.zig");
const TextDocument = @import("../textDocument.zig").TextDocument;

const ErrorCode = types.ErrorCode;
const SchemaDraft = types.SchemaDraft;
const Vocabularies = types.Vocabularies;
const SchemaConfiguration = types.SchemaConfiguration;
const SchemaRequestService = types.SchemaRequestService;
const WorkspaceContextService = types.WorkspaceContextService;
const DiagnosticRelatedInformation = types.DiagnosticRelatedInformation;
const Range = types.Range;
const MatchingSchema = types.MatchingSchema;
const SchemaObject = schema_mod.SchemaObject;
const SchemaValue = schema_mod.SchemaValue;
const DynamicRefInfo = schema_mod.DynamicRefInfo;
const AnchorMaps = schema_mod.AnchorMaps;

pub const SchemaDiagnostic = struct {
    message: []const u8,
    code: u32,
    related_information: ?[]const DiagnosticRelatedInformation = null,
};

fn toDiagnostic(arena: Allocator, message: []const u8, code: u32, related_url: ?[]const u8) Allocator.Error!SchemaDiagnostic {
    const msg_copy = try arena.dupe(u8, message);
    var rel: ?[]const DiagnosticRelatedInformation = null;
    if (related_url) |url| {
        const list = try arena.alloc(DiagnosticRelatedInformation, 1);
        list[0] = .{
            .location = .{
                .uri = try arena.dupe(u8, url),
                .range = Range.createCoords(0, 0, 0, 0),
            },
            .message = msg_copy,
        };
        rel = list;
    }
    return .{
        .message = msg_copy,
        .code = code,
        .related_information = rel,
    };
}

pub const UnresolvedSchema = struct {
    schema: *SchemaObject,
    errors: []const SchemaDiagnostic = &.{},
};

pub const ResolvedSchema = struct {
    schema: *SchemaObject,
    errors: []const SchemaDiagnostic = &.{},
    warnings: []const SchemaDiagnostic = &.{},
    schema_draft: ?SchemaDraft = null,
    active_vocabularies: ?Vocabularies = null,

    pub fn getSection(self: *const ResolvedSchema, arena: Allocator, path: []const []const u8) Allocator.Error!?*SchemaObject {
        const ref = getSectionRecursive(arena, path, .{ .object = self.schema }) orelse return null;
        return schema_mod.asSchema(arena, ref);
    }

    fn getSectionRecursive(arena: Allocator, path: []const []const u8, schema_val: SchemaValue) ?SchemaValue {
        if (schema_val != .object or path.len == 0) return schema_val;
        const obj = schema_val.object;
        const next = path[0];
        const rest = path[1..];

        if (obj.getObject("properties")) |props| {
            if (props.get(next)) |prop_val| {
                return getSectionRecursive(arena, rest, prop_val);
            }
        }
        if (obj.getObject("patternProperties")) |pat_props| {
            var it = pat_props.props.iterator();
            while (it.next()) |entry| {
                if (strings.extendedRegExp(arena, entry.key_ptr.*)) |re| {
                    defer re.deinit();
                    if (re.testMatch(next)) {
                        return getSectionRecursive(arena, rest, entry.value_ptr.*);
                    }
                }
            }
        }
        if (obj.getObject("additionalProperties")) |add_props| {
            return getSectionRecursive(arena, rest, .{ .object = add_props });
        }
        if (isDigits(next)) {
            if (obj.get("items")) |items_val| {
                switch (items_val) {
                    .array => |arr| {
                        const idx = std.fmt.parseInt(usize, next, 10) catch return null;
                        if (idx < arr.items.len) {
                            return getSectionRecursive(arena, rest, arr.items[idx]);
                        }
                    },
                    .object, .bool => return getSectionRecursive(arena, rest, items_val),
                    else => {},
                }
            }
        }
        return null;
    }
};

fn isDigits(s: []const u8) bool {
    if (s.len == 0) return false;
    for (s) |ch| {
        if (!std.ascii.isDigit(ch)) return false;
    }
    return true;
}

const GlobWrapper = struct {
    regexp: strings.JsRegExp,
    include: bool,
};

pub const FilePatternAssociation = struct {
    allocator: Allocator,
    glob_wrappers: std.ArrayListUnmanaged(GlobWrapper) = .empty,
    folder_uri: ?[]u8 = null,
    uris: [][]u8,

    pub fn init(allocator: Allocator, patterns: []const []const u8, folder_uri_in: ?[]const u8, uris_in: []const []const u8) Allocator.Error!FilePatternAssociation {
        var wrappers: std.ArrayListUnmanaged(GlobWrapper) = .empty;
        errdefer {
            for (wrappers.items) |*w| w.regexp.deinit();
            wrappers.deinit(allocator);
        }
        var uris = try allocator.alloc([]u8, uris_in.len);
        var built: usize = 0;
        errdefer {
            for (uris[0..built]) |u| allocator.free(u);
            allocator.free(uris);
        }
        for (uris_in, 0..) |u, i| {
            uris[i] = try allocator.dupe(u8, u);
            built = i + 1;
        }

        var failed = false;
        for (patterns) |raw_pat| {
            var pat = raw_pat;
            const include = !(pat.len > 0 and pat[0] == '!');
            if (!include) pat = pat[1..];
            if (pat.len > 0) {
                if (pat[0] == '/') pat = pat[1..];
                const full_pat = try std.mem.concat(allocator, u8, &.{ "**/", pat });
                defer allocator.free(full_pat);
                if (glob.createRegex(allocator, full_pat, .{ .extended = true, .globstar = true })) |re| {
                    try wrappers.append(allocator, .{ .regexp = re, .include = include });
                } else {
                    failed = true;
                    break;
                }
            }
        }

        var folder_uri: ?[]u8 = null;
        if (!failed) {
            if (folder_uri_in) |fu| {
                const norm = try uri_util.normalizeResourceForMatching(allocator, fu);
                if (norm.len > 0 and norm[norm.len - 1] != '/') {
                    defer allocator.free(norm);
                    folder_uri = try std.mem.concat(allocator, u8, &.{ norm, "/" });
                } else {
                    folder_uri = norm;
                }
            }
        } else {
            for (wrappers.items) |*w| w.regexp.deinit();
            wrappers.clearRetainingCapacity();
            for (uris) |u| allocator.free(u);
            allocator.free(uris);
            uris = try allocator.alloc([]u8, 0);
        }

        return .{
            .allocator = allocator,
            .glob_wrappers = wrappers,
            .folder_uri = folder_uri,
            .uris = uris,
        };
    }

    pub fn deinit(self: *FilePatternAssociation) void {
        for (self.glob_wrappers.items) |*w| w.regexp.deinit();
        self.glob_wrappers.deinit(self.allocator);
        if (self.folder_uri) |fu| self.allocator.free(fu);
        for (self.uris) |u| self.allocator.free(u);
        self.allocator.free(self.uris);
    }

    pub fn matchesPattern(self: *const FilePatternAssociation, file_name: []const u8) bool {
        if (self.folder_uri) |fu| {
            if (!std.mem.startsWith(u8, file_name, fu)) return false;
        }
        var match = false;
        for (self.glob_wrappers.items) |w| {
            if (w.regexp.testMatch(file_name)) {
                match = w.include;
            }
        }
        return match;
    }
};

pub const SchemaHandle = struct {
    uri: []const u8,
    dependencies: std.StringHashMapUnmanaged(void) = .empty,
    anchors: ?std.StringHashMapUnmanaged(*SchemaObject) = null,
    unresolved_schema: ?UnresolvedSchema = null,
    resolved_schema: ?ResolvedSchema = null,
    is_contribution: bool = false,
    /// Original unmutated schema snapshot for contribution schemas so
    /// re-resolution after `clearExternalSchemas` starts cleanly.
    contribution_source: ?*SchemaObject = null,

    pub fn clearSchema(self: *SchemaHandle, allocator: Allocator) bool {
        const has_changes = self.unresolved_schema != null;
        self.resolved_schema = null;
        self.unresolved_schema = null;
        self.dependencies.deinit(allocator);
        self.dependencies = .empty;
        self.anchors = null;
        return has_changes;
    }

    pub fn setSchemaContent(self: *SchemaHandle, schema_content: *SchemaObject) void {
        self.unresolved_schema = .{ .schema = schema_content, .errors = &.{} };
        self.resolved_schema = null;
        self.anchors = null;
    }
};

pub const SchemaAssociationInput = struct {
    pattern: []const []const u8,
    uris: []const []const u8,
    folder_uri: ?[]const u8 = null,
};

pub const SchemaContributionEntry = struct {
    uri: []const u8,
    schema: *SchemaObject,
};

pub const JSONSchemaService = struct {
    allocator: Allocator,
    contribution_arena: std.heap.ArenaAllocator,
    external_arena: std.heap.ArenaAllocator,

    contribution_schemas: std.StringArrayHashMapUnmanaged(*SchemaHandle) = .empty,
    contribution_associations: std.ArrayListUnmanaged(*FilePatternAssociation) = .empty,

    schemas_by_id: std.StringArrayHashMapUnmanaged(*SchemaHandle) = .empty,
    file_pattern_associations: std.ArrayListUnmanaged(*FilePatternAssociation) = .empty,
    registered_schema_ids: std.StringArrayHashMapUnmanaged(void) = .empty,

    context_service: ?WorkspaceContextService = null,
    request_service: ?SchemaRequestService = null,

    cached_resource: ?[]u8 = null,
    cached_schema: ?*ResolvedSchema = null,

    regex_cache: strings.RegexCache,

    id_counter: u64 = 0,

    pub fn init(allocator: Allocator, request_service: ?SchemaRequestService, context_service: ?WorkspaceContextService) JSONSchemaService {
        return .{
            .allocator = allocator,
            .contribution_arena = std.heap.ArenaAllocator.init(allocator),
            .external_arena = std.heap.ArenaAllocator.init(allocator),
            .request_service = request_service,
            .context_service = context_service,
            .regex_cache = strings.RegexCache.init(allocator),
        };
    }

    pub fn deinit(self: *JSONSchemaService) void {
        self.regex_cache.deinit();
        if (self.cached_resource) |r| self.allocator.free(r);
        self.freeExternalAssociations();
        for (self.contribution_associations.items) |fpa| {
            fpa.deinit();
            self.allocator.destroy(fpa);
        }
        self.contribution_associations.deinit(self.allocator);
        self.file_pattern_associations.deinit(self.allocator);

        for (self.schemas_by_id.values()) |h| {
            if (!h.is_contribution) {
                h.dependencies.deinit(self.allocator);
            }
        }
        for (self.contribution_schemas.values()) |h| {
            h.dependencies.deinit(self.allocator);
        }
        self.schemas_by_id.deinit(self.allocator);
        self.contribution_schemas.deinit(self.allocator);
        self.registered_schema_ids.deinit(self.allocator);
        self.external_arena.deinit();
        self.contribution_arena.deinit();
        self.* = undefined;
    }

    fn freeExternalAssociations(self: *JSONSchemaService) void {
        for (self.file_pattern_associations.items) |fpa| {
            if (std.mem.indexOfScalar(*FilePatternAssociation, self.contribution_associations.items, fpa) == null) {
                fpa.deinit();
                self.allocator.destroy(fpa);
            }
        }
        self.file_pattern_associations.clearRetainingCapacity();
    }

    pub fn setRequestService(self: *JSONSchemaService, request_service: ?SchemaRequestService) void {
        self.request_service = request_service;
    }

    pub fn setWorkspaceContext(self: *JSONSchemaService, context_service: ?WorkspaceContextService) void {
        self.context_service = context_service;
    }

    pub fn nextUntitledId(self: *JSONSchemaService, allocator: Allocator, prefix: []const u8) ![]u8 {
        const id = self.id_counter;
        self.id_counter += 1;
        return std.fmt.allocPrint(allocator, "{s}{d}", .{ prefix, id });
    }

    pub fn setSchemaContributions(self: *JSONSchemaService, schemas: []const SchemaContributionEntry, associations: []const SchemaAssociationInput) !void {
        const ca = self.contribution_arena.allocator();
        for (schemas) |entry| {
            const norm = try uri_util.normalizeId(ca, entry.uri);
            const cloned = try entry.schema.deepClone(ca);
            const handle = try ca.create(SchemaHandle);
            handle.* = .{
                .uri = norm,
                .is_contribution = true,
                .contribution_source = cloned,
            };
            try self.contribution_schemas.put(self.allocator, norm, handle);
            try self.schemas_by_id.put(self.allocator, norm, handle);
            try self.registered_schema_ids.put(self.allocator, norm, {});
        }
        try self.addContributionAssociations(associations);
    }

    /// Registers contribution schemas that were already constructed directly in
    /// `self.contribution_arena`, avoiding a redundant `deepClone`.
    pub fn setSchemaContributionsOwned(self: *JSONSchemaService, schemas: []const SchemaContributionEntry, associations: []const SchemaAssociationInput) !void {
        const ca = self.contribution_arena.allocator();
        for (schemas) |entry| {
            const norm = try uri_util.normalizeId(ca, entry.uri);
            const handle = try ca.create(SchemaHandle);
            handle.* = .{
                .uri = norm,
                .is_contribution = true,
                .contribution_source = entry.schema,
            };
            try self.contribution_schemas.put(self.allocator, norm, handle);
            try self.schemas_by_id.put(self.allocator, norm, handle);
            try self.registered_schema_ids.put(self.allocator, norm, {});
        }
        try self.addContributionAssociations(associations);
    }

    fn addContributionAssociations(self: *JSONSchemaService, associations: []const SchemaAssociationInput) !void {
        for (associations) |assoc| {
            var norm_uris = try self.allocator.alloc([]u8, assoc.uris.len);
            defer {
                for (norm_uris) |u| self.allocator.free(u);
                self.allocator.free(norm_uris);
            }
            for (assoc.uris, 0..) |u, i| {
                norm_uris[i] = try uri_util.normalizeId(self.allocator, u);
            }
            const fpa = try self.allocator.create(FilePatternAssociation);
            errdefer self.allocator.destroy(fpa);
            fpa.* = try FilePatternAssociation.init(self.allocator, assoc.pattern, assoc.folder_uri, norm_uris);
            try self.contribution_associations.append(self.allocator, fpa);
            try self.file_pattern_associations.append(self.allocator, fpa);
        }
    }

    pub fn getRegisteredSchemaIds(self: *const JSONSchemaService, allocator: Allocator, filter: ?*const fn ([]const u8) bool) ![][]u8 {
        var out: std.ArrayListUnmanaged([]u8) = .empty;
        errdefer {
            for (out.items) |s| allocator.free(s);
            out.deinit(allocator);
        }
        for (self.registered_schema_ids.keys()) |key| {
            const scheme = uri_util.schemeOf(key);
            if (std.mem.eql(u8, scheme, "schemaservice")) continue;
            if (filter) |f| {
                if (!f(scheme)) continue;
            }
            try out.append(allocator, try allocator.dupe(u8, key));
        }
        return out.toOwnedSlice(allocator);
    }

    pub fn clearCache(self: *JSONSchemaService) void {
        if (self.cached_resource) |r| {
            self.allocator.free(r);
            self.cached_resource = null;
        }
        self.cached_schema = null;
    }

    pub fn onResourceChange(self: *JSONSchemaService, uri_in: []const u8) bool {
        self.clearCache();
        var has_changes = false;
        const norm = uri_util.normalizeId(self.allocator, uri_in) catch return false;
        defer self.allocator.free(norm);

        var to_walk: std.ArrayListUnmanaged([]const u8) = .empty;
        defer to_walk.deinit(self.allocator);
        to_walk.append(self.allocator, norm) catch return false;

        var all: std.ArrayListUnmanaged(?*SchemaHandle) = .empty;
        defer all.deinit(self.allocator);
        for (self.schemas_by_id.values()) |h| {
            all.append(self.allocator, h) catch return false;
        }

        while (to_walk.pop()) |curr| {
            for (all.items) |*slot| {
                const handle = slot.* orelse continue;
                if (std.mem.eql(u8, handle.uri, curr) or handle.dependencies.contains(curr)) {
                    if (!std.mem.eql(u8, handle.uri, curr)) {
                        to_walk.append(self.allocator, handle.uri) catch {};
                    }
                    if (handle.clearSchema(self.allocator)) {
                        has_changes = true;
                    }
                    slot.* = null;
                }
            }
        }
        return has_changes;
    }

    fn addSchemaHandle(self: *JSONSchemaService, id: []const u8, unresolved_content: ?*SchemaObject) Allocator.Error!*SchemaHandle {
        const ea = self.external_arena.allocator();
        const id_copy = try ea.dupe(u8, id);
        if (self.schemas_by_id.get(id_copy)) |old| {
            if (!old.is_contribution) {
                old.dependencies.deinit(self.allocator);
            }
        }
        const handle = try ea.create(SchemaHandle);
        handle.* = .{
            .uri = id_copy,
            .unresolved_schema = if (unresolved_content) |c| .{ .schema = c, .errors = &.{} } else null,
        };
        try self.schemas_by_id.put(self.allocator, id_copy, handle);
        return handle;
    }

    fn getOrAddSchemaHandle(self: *JSONSchemaService, id: []const u8, unresolved_content: ?*SchemaObject) Allocator.Error!*SchemaHandle {
        if (self.schemas_by_id.get(id)) |existing| return existing;
        return self.addSchemaHandle(id, unresolved_content);
    }

    pub fn registerExternalSchema(self: *JSONSchemaService, config: SchemaConfiguration) Allocator.Error!*SchemaHandle {
        const ea = self.external_arena.allocator();
        const id = try uri_util.normalizeId(ea, config.uri);
        try self.registered_schema_ids.put(self.allocator, id, {});
        self.clearCache();

        if (config.file_match) |fm| {
            if (fm.len > 0) {
                const fpa = try self.allocator.create(FilePatternAssociation);
                errdefer self.allocator.destroy(fpa);
                fpa.* = try FilePatternAssociation.init(self.allocator, fm, config.folder_uri, &.{id});
                try self.file_pattern_associations.append(self.allocator, fpa);
            }
        }
        if (config.schema) |sval| {
            const sv = try SchemaValue.fromJsonValue(ea, sval);
            const obj = (try schema_mod.asSchema(ea, sv)) orelse try SchemaObject.create(ea);
            return self.addSchemaHandle(id, obj);
        }
        return self.getOrAddSchemaHandle(id, null);
    }

    pub fn registerExternalSchemaObject(self: *JSONSchemaService, uri: []const u8, schema_obj: *SchemaObject) Allocator.Error!*SchemaHandle {
        const ea = self.external_arena.allocator();
        const id = try uri_util.normalizeId(ea, uri);
        try self.registered_schema_ids.put(self.allocator, id, {});
        self.clearCache();
        const cloned = try schema_obj.deepClone(ea);
        return self.addSchemaHandle(id, cloned);
    }

    pub fn clearExternalSchemas(self: *JSONSchemaService) void {
        self.clearCache();
        self.regex_cache.clear();
        self.freeExternalAssociations();

        for (self.schemas_by_id.values()) |h| {
            if (!h.is_contribution) {
                h.dependencies.deinit(self.allocator);
            } else {
                _ = h.clearSchema(self.allocator);
            }
        }
        self.schemas_by_id.clearRetainingCapacity();
        self.registered_schema_ids.clearRetainingCapacity();
        _ = self.external_arena.reset(.retain_capacity);

        var cit = self.contribution_schemas.iterator();
        while (cit.next()) |entry| {
            self.schemas_by_id.put(self.allocator, entry.key_ptr.*, entry.value_ptr.*) catch {};
            self.registered_schema_ids.put(self.allocator, entry.key_ptr.*, {}) catch {};
        }
        for (self.contribution_associations.items) |fpa| {
            self.file_pattern_associations.append(self.allocator, fpa) catch {};
        }
    }

    pub fn getUnresolvedSchema(self: *JSONSchemaService, handle: *SchemaHandle) Allocator.Error!UnresolvedSchema {
        if (handle.unresolved_schema) |u| return u;
        if (handle.contribution_source) |src| {
            const ea = self.external_arena.allocator();
            const cloned = try src.deepClone(ea);
            handle.unresolved_schema = .{ .schema = cloned, .errors = &.{} };
            return handle.unresolved_schema.?;
        }
        const loaded = try self.loadSchema(handle.uri);
        handle.unresolved_schema = loaded;
        return loaded;
    }

    pub fn getHandleResolvedSchema(self: *JSONSchemaService, handle: *SchemaHandle) Allocator.Error!*ResolvedSchema {
        if (handle.resolved_schema) |*r| return r;
        const unresolved = try self.getUnresolvedSchema(handle);
        handle.resolved_schema = try self.resolveSchemaContent(unresolved, handle);
        return &handle.resolved_schema.?;
    }

    pub fn getResolvedSchema(self: *JSONSchemaService, schema_id: []const u8) Allocator.Error!?*ResolvedSchema {
        const norm = try uri_util.normalizeId(self.allocator, schema_id);
        defer self.allocator.free(norm);
        const handle = self.schemas_by_id.get(norm) orelse return null;
        return try self.getHandleResolvedSchema(handle);
    }

    pub fn loadSchema(self: *JSONSchemaService, url: []const u8) Allocator.Error!UnresolvedSchema {
        const ea = self.external_arena.allocator();
        const req_svc = self.request_service orelse {
            const display = try uri_util.toDisplayString(ea, url);
            const msg = try std.fmt.allocPrint(ea, "Unable to load schema from '{s}'. No schema request service available", .{display});
            const errs = try ea.alloc(SchemaDiagnostic, 1);
            errs[0] = try toDiagnostic(ea, msg, @backingInt(ErrorCode.SchemaResolveError), url);
            return .{ .schema = try SchemaObject.create(ea), .errors = errs };
        };

        var result = req_svc.getContent(self.allocator, url);
        defer result.deinit(self.allocator);

        switch (result) {
            .ok => |raw_content| {
                const display = try uri_util.toDisplayString(ea, url);
                if (raw_content.len == 0) {
                    const msg = try std.fmt.allocPrint(ea, "Unable to load schema from '{s}': No content.", .{display});
                    const errs = try ea.alloc(SchemaDiagnostic, 1);
                    errs[0] = try toDiagnostic(ea, msg, @backingInt(ErrorCode.SchemaResolveError), url);
                    return .{ .schema = try SchemaObject.create(ea), .errors = errs };
                }
                var errors: std.ArrayListUnmanaged(SchemaDiagnostic) = .empty;
                var content: []const u8 = raw_content;
                // UTF-8 BOM detection (0xEF 0xBB 0xBF)
                if (content.len >= 3 and content[0] == 0xEF and content[1] == 0xBB and content[2] == 0xBF) {
                    const msg = try std.fmt.allocPrint(ea, "Problem reading content from '{s}': UTF-8 with BOM detected, only UTF 8 is allowed.", .{display});
                    try errors.append(ea, try toDiagnostic(ea, msg, @backingInt(ErrorCode.SchemaResolveError), url));
                    content = std.mem.trimStart(u8, content[3..], " \t\r\n");
                }

                var json_errors: std.ArrayListUnmanaged(jsonc.ParseError) = .empty;
                defer json_errors.deinit(self.allocator);
                const parsed_opt = try SchemaValue.parseJson(ea, self.allocator, content, &json_errors, .{});

                if (json_errors.items.len > 0) {
                    const msg = try std.fmt.allocPrint(ea, "Unable to parse content from '{s}': Parse error at offset {d}.", .{ display, json_errors.items[0].offset });
                    try errors.append(ea, try toDiagnostic(ea, msg, @backingInt(ErrorCode.SchemaResolveError), url));
                }

                var schema_obj: *SchemaObject = undefined;
                if (parsed_opt) |sv| {
                    schema_obj = (try schema_mod.asSchema(ea, sv)) orelse try SchemaObject.create(ea);
                } else {
                    schema_obj = try SchemaObject.create(ea);
                }
                return .{
                    .schema = schema_obj,
                    .errors = try errors.toOwnedSlice(ea),
                };
            },
            .err => |e| {
                const display = try uri_util.toDisplayString(ea, url);
                var msg_text: []const u8 = e.message;
                if (std.mem.indexOf(u8, msg_text, "Error: ")) |idx| {
                    msg_text = msg_text[idx + "Error: ".len ..];
                }
                if (msg_text.len > 0 and msg_text[msg_text.len - 1] == '.') {
                    msg_text = msg_text[0 .. msg_text.len - 1];
                }
                var err_code: u32 = @backingInt(ErrorCode.SchemaResolveError);
                if (e.code) |c| {
                    if (c < 0x10000) err_code += c;
                }
                const full_msg = try std.fmt.allocPrint(ea, "Unable to load schema from '{s}': {s}.", .{ display, msg_text });
                const errs = try ea.alloc(SchemaDiagnostic, 1);
                errs[0] = try toDiagnostic(ea, full_msg, err_code, url);
                return .{ .schema = try SchemaObject.create(ea), .errors = errs };
            },
        }
    }

    pub fn resolveSchemaContent(self: *JSONSchemaService, schema_to_resolve: UnresolvedSchema, handle: *SchemaHandle) Allocator.Error!ResolvedSchema {
        const ea = self.external_arena.allocator();
        var resolve_errors: std.ArrayListUnmanaged(SchemaDiagnostic) = .empty;
        try resolve_errors.appendSlice(ea, schema_to_resolve.errors);
        const schema = schema_to_resolve.schema;

        const schema_draft: ?SchemaDraft = if (schema.getString("$schema")) |s| parser.getSchemaDraftFromId(ea, s) else null;
        if (schema_draft == .v3) {
            const errs = try ea.alloc(SchemaDiagnostic, 1);
            errs[0] = try toDiagnostic(ea, "Draft-03 schemas are not supported.", @backingInt(ErrorCode.SchemaUnsupportedFeature), null);
            return .{
                .schema = try SchemaObject.create(ea),
                .errors = errs,
                .schema_draft = schema_draft,
            };
        }

        var resolver = Resolver{
            .service = self,
            .ea = ea,
            .root_handle = handle,
            .schema_draft = schema_draft,
            .resolve_errors = &resolve_errors,
        };

        try resolver.registerEmbeddedSchemas(schema, handle.uri);
        handle.anchors = try resolver.collectAnchors(schema);
        try resolver.collectDynamicAnchors(schema);

        var active_vocabs: ?Vocabularies = null;
        if (schema.getString("$schema")) |ms_raw| {
            var ms_uri: []const u8 = ms_raw;
            if (self.context_service) |ctx| {
                if (!uri_util.hasSchemeWithSlash(ms_uri)) {
                    ms_uri = try ctx.resolveRelativePath(ea, ms_uri, handle.uri);
                }
            }
            const norm_ms = try uri_util.normalizeId(ea, ms_uri);
            const ms_handle = try self.getOrAddSchemaHandle(norm_ms, null);
            const ms_unresolved = try self.getUnresolvedSchema(ms_handle);
            const ms_draft: ?SchemaDraft = if (ms_unresolved.schema.getString("$schema")) |s| parser.getSchemaDraftFromId(ea, s) else null;
            const is_2019_plus = ms_draft != null and @backingInt(ms_draft.?) >= @backingInt(SchemaDraft.v2019_09);
            const has_vocab = ms_unresolved.schema.getObject("$vocabulary") != null;
            if (has_vocab or is_2019_plus) {
                active_vocabs = try extractVocabularies(ea, ms_unresolved.schema);
            }
        }

        try resolver.resolveRefs(schema, schema, handle);

        return .{
            .schema = schema,
            .errors = try resolve_errors.toOwnedSlice(ea),
            .warnings = &.{},
            .schema_draft = schema_draft,
            .active_vocabularies = active_vocabs,
        };
    }

    fn extractVocabularies(ea: Allocator, metaschema: *const SchemaObject) Allocator.Error!?Vocabularies {
        const vocab_obj = metaschema.getObject("$vocabulary") orelse return null;
        var vocabs: Vocabularies = .empty;
        var it = vocab_obj.props.iterator();
        while (it.next()) |entry| {
            if (entry.value_ptr.* == .bool) {
                try vocabs.put(ea, try ea.dupe(u8, entry.key_ptr.*), entry.value_ptr.bool);
            }
        }
        return if (vocabs.count() > 0) vocabs else null;
    }

    fn getSchemaFromProperty(self: *const JSONSchemaService, allocator: Allocator, resource: []const u8, document: *const parser.JSONDocument) Allocator.Error!?[]u8 {
        const root = document.root orelse return null;
        if (root.type != .object) return null;
        for (root.properties()) |prop| {
            if (std.mem.eql(u8, prop.keyNode().stringValue(), "$schema")) {
                if (prop.valueNode()) |vn| {
                    if (vn.type == .string) {
                        const val = vn.stringValue();
                        if (self.context_service) |ctx| {
                            if (!uri_util.hasScheme(val)) {
                                return try ctx.resolveRelativePath(allocator, val, resource);
                            }
                        }
                        return try allocator.dupe(u8, val);
                    }
                }
            }
        }
        return null;
    }

    fn getAssociatedSchemas(self: *const JSONSchemaService, allocator: Allocator, resource: []const u8) Allocator.Error![][]u8 {
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        defer seen.deinit(allocator);
        var out: std.ArrayListUnmanaged([]u8) = .empty;
        errdefer {
            for (out.items) |s| allocator.free(s);
            out.deinit(allocator);
        }
        const norm_res = try uri_util.normalizeResourceForMatching(allocator, resource);
        defer allocator.free(norm_res);

        for (self.file_pattern_associations.items) |entry| {
            if (entry.matchesPattern(norm_res)) {
                for (entry.uris) |schema_id| {
                    if (!seen.contains(schema_id)) {
                        try seen.put(allocator, schema_id, {});
                        try out.append(allocator, try allocator.dupe(u8, schema_id));
                    }
                }
            }
        }
        return out.toOwnedSlice(allocator);
    }

    pub fn getSchemaURIsForResource(self: *const JSONSchemaService, allocator: Allocator, resource: []const u8, document: ?*const parser.JSONDocument) Allocator.Error![][]u8 {
        if (document) |doc| {
            if (try self.getSchemaFromProperty(allocator, resource, doc)) |schema_id| {
                const out = try allocator.alloc([]u8, 1);
                out[0] = schema_id;
                return out;
            }
        }
        return self.getAssociatedSchemas(allocator, resource);
    }

    pub fn getSchemaForResource(self: *JSONSchemaService, resource: []const u8, document: ?*const parser.JSONDocument) Allocator.Error!?*ResolvedSchema {
        if (document) |doc| {
            if (try self.getSchemaFromProperty(self.allocator, resource, doc)) |schema_id| {
                defer self.allocator.free(schema_id);
                const norm = try uri_util.normalizeId(self.allocator, schema_id);
                defer self.allocator.free(norm);
                const handle = try self.getOrAddSchemaHandle(norm, null);
                return try self.getHandleResolvedSchema(handle);
            }
        }
        if (self.cached_resource) |cr| {
            if (std.mem.eql(u8, cr, resource)) return self.cached_schema;
        }
        const schemas = try self.getAssociatedSchemas(self.allocator, resource);
        defer {
            for (schemas) |s| self.allocator.free(s);
            self.allocator.free(schemas);
        }
        var resolved: ?*ResolvedSchema = null;
        if (schemas.len > 0) {
            const handle = try self.createCombinedSchema(resource, schemas);
            resolved = try self.getHandleResolvedSchema(handle);
        }
        if (self.cached_resource) |old| self.allocator.free(old);
        self.cached_resource = try self.allocator.dupe(u8, resource);
        self.cached_schema = resolved;
        return resolved;
    }

    fn createCombinedSchema(self: *JSONSchemaService, resource: []const u8, schema_ids: []const []u8) Allocator.Error!*SchemaHandle {
        if (schema_ids.len == 1) {
            return self.getOrAddSchemaHandle(schema_ids[0], null);
        }
        const ea = self.external_arena.allocator();
        const encoded = try uri_util.percentEncodeComponent(ea, resource);
        const combined_id = try std.mem.concat(ea, u8, &.{ "schemaservice://combinedSchema/", encoded });
        const combined = try SchemaObject.create(ea);
        var all_of: std.ArrayListUnmanaged(SchemaValue) = .empty;
        for (schema_ids) |sid| {
            const ref_obj = try SchemaObject.create(ea);
            try ref_obj.props.put(ea, "$ref", .{ .string = try ea.dupe(u8, sid) });
            try all_of.append(ea, .{ .object = ref_obj });
        }
        try combined.props.put(ea, "allOf", .{ .array = all_of });
        return self.addSchemaHandle(combined_id, combined);
    }

    pub fn getMatchingSchemas(self: *JSONSchemaService, allocator: Allocator, document: *TextDocument, json_doc: *const parser.JSONDocument, explicit_schema: ?*SchemaObject) Allocator.Error![]MatchingSchema {
        var resolved_opt: ?*ResolvedSchema = null;
        if (explicit_schema) |es| {
            const id = if (es.getString("id")) |i| try self.allocator.dupe(u8, i) else try self.nextUntitledId(self.allocator, "schemaservice://untitled/matchingSchemas/");
            defer self.allocator.free(id);
            const cloned = try es.deepClone(self.external_arena.allocator());
            const handle = try self.addSchemaHandle(id, cloned);
            resolved_opt = try self.getHandleResolvedSchema(handle);
        } else {
            resolved_opt = try self.getSchemaForResource(document.uri, json_doc);
        }
        const resolved = resolved_opt orelse return try allocator.alloc(MatchingSchema, 0);
        const raw = try json_doc.getMatchingSchemasWithCache(allocator, resolved.schema, null, null, if (resolved.active_vocabularies) |*v| v else null, &self.regex_cache);
        defer allocator.free(raw);

        var out: std.ArrayListUnmanaged(MatchingSchema) = .empty;
        errdefer out.deinit(allocator);
        for (raw) |item| {
            if (!item.inverted) {
                try out.append(allocator, .{ .node = item.node, .schema = item.schema });
            }
        }
        return out.toOwnedSlice(allocator);
    }
};

const Resolver = struct {
    service: *JSONSchemaService,
    ea: Allocator,
    root_handle: *SchemaHandle,
    schema_draft: ?SchemaDraft,
    resolve_errors: *std.ArrayListUnmanaged(SchemaDiagnostic),
    embedded_registered_for: std.StringHashMapUnmanaged(void) = .empty,
    embedded_schema_uris: std.StringHashMapUnmanaged(void) = .empty,

    fn dynamicRefInfoOf(self: *Resolver, node: *SchemaObject) Allocator.Error!*DynamicRefInfo {
        if (node.dynamic_ref_info) |info| return info;
        const info = try self.ea.create(DynamicRefInfo);
        info.* = .{};
        node.dynamic_ref_info = info;
        return info;
    }

    fn unionAnchorMaps(self: *Resolver, target: *SchemaObject, src_maps_opt: ?*const AnchorMaps) Allocator.Error!void {
        const src_maps = src_maps_opt orelse return;
        var maps = target.anchor_maps orelse blk: {
            const m = try self.ea.create(AnchorMaps);
            m.* = .{};
            target.anchor_maps = m;
            break :blk m;
        };
        var it = src_maps.dynamic.iterator();
        while (it.next()) |entry| {
            if (!maps.dynamic.contains(entry.key_ptr.*)) {
                try maps.dynamic.put(self.ea, entry.key_ptr.*, entry.value_ptr.*);
            }
        }
    }

    fn isDefsProp(key: []const u8) bool {
        return std.mem.eql(u8, key, "definitions") or std.mem.eql(u8, key, "$defs");
    }

    fn isOtherMapSchemaProp(key: []const u8) bool {
        return std.mem.eql(u8, key, "properties") or
            std.mem.eql(u8, key, "patternProperties") or
            std.mem.eql(u8, key, "dependencies") or
            std.mem.eql(u8, key, "dependentSchemas");
    }

    fn isDirectSchemaProp(key: []const u8) bool {
        return std.mem.eql(u8, key, "additionalItems") or
            std.mem.eql(u8, key, "additionalProperties") or
            std.mem.eql(u8, key, "not") or
            std.mem.eql(u8, key, "contains") or
            std.mem.eql(u8, key, "propertyNames") or
            std.mem.eql(u8, key, "if") or
            std.mem.eql(u8, key, "then") or
            std.mem.eql(u8, key, "else") or
            std.mem.eql(u8, key, "unevaluatedItems") or
            std.mem.eql(u8, key, "unevaluatedProperties") or
            std.mem.eql(u8, key, "items") or
            std.mem.eql(u8, key, "anyOf") or
            std.mem.eql(u8, key, "allOf") or
            std.mem.eql(u8, key, "oneOf") or
            std.mem.eql(u8, key, "prefixItems");
    }

    fn traverseSchemaProperties(node: *SchemaObject, ctx: anytype, comptime cb: anytype) Allocator.Error!void {
        const keys = node.props.keys();
        const vals = node.props.values();
        // Preserve upstream priority: `definitions`/`$defs` first, then other map
        // properties (`properties`, `patternProperties`, `dependencies`,
        // `dependentSchemas`), then single/array schema properties.
        var has_other_map = false;
        var has_direct = false;
        for (keys, vals) |key, val| {
            switch (val) {
                .object => |obj| {
                    if (isDefsProp(key)) {
                        for (obj.props.values()) |mv| {
                            try visitSchemaValue(mv, ctx, cb);
                        }
                    } else if (isOtherMapSchemaProp(key)) {
                        has_other_map = true;
                    } else if (isDirectSchemaProp(key)) {
                        has_direct = true;
                    }
                },
                .array => {
                    if (isDirectSchemaProp(key)) {
                        has_direct = true;
                    }
                },
                else => {},
            }
        }
        if (has_other_map) {
            for (keys, vals) |key, val| {
                if (val == .object and isOtherMapSchemaProp(key)) {
                    for (val.object.props.values()) |mv| {
                        try visitSchemaValue(mv, ctx, cb);
                    }
                }
            }
        }
        if (has_direct) {
            for (keys, vals) |key, val| {
                switch (val) {
                    .object => |obj| {
                        if (isDirectSchemaProp(key)) {
                            try cb(ctx, obj);
                        }
                    },
                    .array => |arr| {
                        if (isDirectSchemaProp(key)) {
                            for (arr.items) |item| try visitSchemaValue(item, ctx, cb);
                        }
                    },
                    else => {},
                }
            }
        }
    }

    fn visitSchemaValue(val: SchemaValue, ctx: anytype, comptime cb: anytype) Allocator.Error!void {
        switch (val) {
            .object => |obj| try cb(ctx, obj),
            .array => |arr| {
                for (arr.items) |item| try visitSchemaValue(item, ctx, cb);
            },
            else => {},
        }
    }

    fn resolveIdUri(self: *Resolver, id: []const u8, current_base_uri: []const u8) Allocator.Error![]u8 {
        if (self.service.context_service) |ctx| {
            if (!uri_util.hasSchemeWithSlash(id)) {
                const resolved = try ctx.resolveRelativePath(self.ea, id, current_base_uri);
                return uri_util.normalizeId(self.ea, resolved);
            }
        }
        return uri_util.normalizeId(self.ea, id);
    }

    fn registerEmbeddedSchemas(self: *Resolver, root: *SchemaObject, base_uri: []const u8) Allocator.Error!void {
        var seen: std.AutoHashMapUnmanaged(*SchemaObject, void) = .empty;
        defer seen.deinit(self.service.allocator);
        try self.visitEmbedded(root, base_uri, true, &seen);
    }

    fn visitEmbedded(self: *Resolver, node: *SchemaObject, current_base_uri: []const u8, is_document_root: bool, seen: *std.AutoHashMapUnmanaged(*SchemaObject, void)) Allocator.Error!void {
        const gop = try seen.getOrPut(self.service.allocator, node);
        if (gop.found_existing) return;

        var new_base_uri = current_base_uri;
        if (node.getSchemaId()) |id| {
            if (id.len > 0 and id[0] != '#') {
                const resolved_uri = try self.resolveIdUri(id, current_base_uri);
                if (!is_document_root) {
                    try self.embedded_schema_uris.put(self.ea, resolved_uri, {});
                }
                if (self.service.schemas_by_id.get(resolved_uri)) |existing| {
                    if (existing != self.root_handle) {
                        existing.setSchemaContent(node);
                    }
                } else {
                    _ = try self.service.addSchemaHandle(resolved_uri, node);
                }
                new_base_uri = resolved_uri;
            }
        }

        const Ctx = struct {
            r: *Resolver,
            base: []const u8,
            seen: *std.AutoHashMapUnmanaged(*SchemaObject, void),
            fn call(c: @This(), child: *SchemaObject) Allocator.Error!void {
                try c.r.visitEmbedded(child, c.base, false, c.seen);
            }
        };
        try traverseSchemaProperties(node, Ctx{ .r = self, .base = new_base_uri, .seen = seen }, Ctx.call);
    }

    fn collectAnchors(self: *Resolver, root: *SchemaObject) Allocator.Error!std.StringHashMapUnmanaged(*SchemaObject) {
        var result: std.StringHashMapUnmanaged(*SchemaObject) = .empty;
        var seen: std.AutoHashMapUnmanaged(*SchemaObject, void) = .empty;
        defer seen.deinit(self.service.allocator);
        const draft: ?SchemaDraft = if (root.getString("$schema")) |s| parser.getSchemaDraftFromId(self.ea, s) else self.schema_draft;
        try self.traverseForAnchors(root, true, draft, &result, &seen);
        return result;
    }

    fn traverseForAnchors(
        self: *Resolver,
        node: *SchemaObject,
        is_root: bool,
        draft: ?SchemaDraft,
        result: *std.StringHashMapUnmanaged(*SchemaObject),
        seen: *std.AutoHashMapUnmanaged(*SchemaObject, void),
    ) Allocator.Error!void {
        const gop = try seen.getOrPut(self.service.allocator, node);
        if (gop.found_existing) return;

        const id = node.getSchemaId();
        if (!is_root and id != null and id.?.len > 0 and id.?[0] != '#') {
            return;
        }

        const fragment_anchor: ?[]const u8 = if ((draft == null or @backingInt(draft.?) < @backingInt(SchemaDraft.v2019_09)) and id != null and id.?.len > 1 and id.?[0] == '#')
            id.?[1..]
        else
            null;
        const dollar_anchor: ?[]const u8 = if (draft == null or @backingInt(draft.?) >= @backingInt(SchemaDraft.v2019_09))
            node.getString("$anchor")
        else
            null;
        const dynamic_anchor: ?[]const u8 = if (draft == null or @backingInt(draft.?) >= @backingInt(SchemaDraft.v2020_12))
            node.getString("$dynamicAnchor")
        else
            null;

        const anchors_to_register = [_]?[]const u8{ fragment_anchor orelse dollar_anchor, dynamic_anchor };
        for (anchors_to_register) |anchor_opt| {
            const anchor = anchor_opt orelse continue;
            if (anchor.len == 0) continue;
            if (result.get(anchor)) |existing| {
                if (existing != node) {
                    const msg = try std.fmt.allocPrint(self.ea, "Duplicate anchor declaration: '{s}'", .{anchor});
                    try self.resolve_errors.append(self.ea, try toDiagnostic(self.ea, msg, @backingInt(ErrorCode.SchemaResolveError), null));
                }
            } else {
                try result.put(self.ea, anchor, node);
            }
        }

        const Ctx = struct {
            r: *Resolver,
            draft: ?SchemaDraft,
            result: *std.StringHashMapUnmanaged(*SchemaObject),
            seen: *std.AutoHashMapUnmanaged(*SchemaObject, void),
            fn call(c: @This(), child: *SchemaObject) Allocator.Error!void {
                try c.r.traverseForAnchors(child, false, c.draft, c.result, c.seen);
            }
        };
        try traverseSchemaProperties(node, Ctx{ .r = self, .draft = draft, .result = result, .seen = seen }, Ctx.call);
    }

    fn collectDynamicAnchors(self: *Resolver, root: *SchemaObject) Allocator.Error!void {
        const draft: ?SchemaDraft = if (root.getString("$schema")) |s| parser.getSchemaDraftFromId(self.ea, s) else self.schema_draft;
        if (!(draft == null or @backingInt(draft.?) >= @backingInt(SchemaDraft.v2020_12))) return;
        var seen: std.AutoHashMapUnmanaged(*SchemaObject, void) = .empty;
        defer seen.deinit(self.service.allocator);
        try self.visitDynamicAnchors(root, root, root, &seen);
    }

    fn visitDynamicAnchors(self: *Resolver, root: *SchemaObject, node: *SchemaObject, resource_root: *SchemaObject, seen: *std.AutoHashMapUnmanaged(*SchemaObject, void)) Allocator.Error!void {
        const gop = try seen.getOrPut(self.service.allocator, node);
        if (gop.found_existing) return;

        var current_root = resource_root;
        const id = node.getSchemaId();
        if (node == root or (id != null and id.?.len > 0 and id.?[0] != '#')) {
            current_root = node;
            if (current_root.anchor_maps == null) {
                const maps = try self.ea.create(AnchorMaps);
                maps.* = .{};
                current_root.anchor_maps = maps;
            }
        }

        const maps = current_root.anchor_maps.?;
        if (node.getString("$dynamicAnchor")) |da| {
            if (!maps.dynamic.contains(da)) try maps.dynamic.put(self.ea, da, node);
            if (!maps.local.contains(da)) try maps.local.put(self.ea, da, node);
        }
        if (node.getString("$anchor")) |a| {
            if (!maps.local.contains(a)) try maps.local.put(self.ea, a, node);
        }
        if (node.getString("$dynamicRef") != null) {
            const info = try self.dynamicRefInfoOf(node);
            info.scope = current_root;
        }

        const Ctx = struct {
            r: *Resolver,
            root: *SchemaObject,
            current_root: *SchemaObject,
            seen: *std.AutoHashMapUnmanaged(*SchemaObject, void),
            fn call(c: @This(), child: *SchemaObject) Allocator.Error!void {
                try c.r.visitDynamicAnchors(c.root, child, c.current_root, c.seen);
            }
        };
        try traverseSchemaProperties(node, Ctx{ .r = self, .root = root, .current_root = current_root, .seen = seen }, Ctx.call);
    }

    fn findSectionAndBase(self: *Resolver, root: *SchemaObject, raw_path: []const u8, base_handle: *SchemaHandle) Allocator.Error!struct { section: ?SchemaValue, base_handle: *SchemaHandle } {
        const decoded: []const u8 = if (std.mem.indexOfScalar(u8, raw_path, '%') != null)
            try uri_util.percentDecode(self.ea, raw_path)
        else
            raw_path;
        var path: []const u8 = decoded;
        if (path.len > 0 and path[0] == '/') path = path[1..];

        var current: ?SchemaValue = .{ .object = root };
        var current_base = base_handle;

        var it = std.mem.splitScalar(u8, path, '/');
        while (it.next()) |raw_part| {
            const part = try unescapeJsonPointerSegment(self.ea, raw_part);
            const cur = current orelse break;
            switch (cur) {
                .object => |obj| {
                    current = obj.get(part);
                },
                .array => |arr| {
                    const idx = std.fmt.parseInt(usize, part, 10) catch {
                        current = null;
                        break;
                    };
                    current = if (idx < arr.items.len) arr.items[idx] else null;
                },
                else => {
                    current = null;
                    break;
                },
            }
            if (current == null or current.? == .null) {
                if (current != null and current.? == .null) current = null;
                break;
            }
            if (current.? == .object) {
                if (current.?.object.getSchemaId()) |id| {
                    if (id.len > 0 and id[0] != '#') {
                        const resolved_uri = try self.resolveIdUri(id, current_base.uri);
                        current_base = try self.service.getOrAddSchemaHandle(resolved_uri, null);
                    }
                }
            }
        }
        return .{ .section = current, .base_handle = current_base };
    }

    fn findSchemaById(self: *Resolver, schema: *SchemaObject, handle: *SchemaHandle, id: []const u8) Allocator.Error!?*SchemaObject {
        if (handle.anchors == null) {
            handle.anchors = try self.collectAnchors(schema);
        }
        return handle.anchors.?.get(id);
    }

    fn isIgnoredRefSiblingKeyword(key: []const u8) bool {
        return std.mem.eql(u8, key, "$ref") or
            std.mem.eql(u8, key, "$schema") or
            std.mem.eql(u8, key, "$id") or
            std.mem.eql(u8, key, "id") or
            std.mem.eql(u8, key, "$comment");
    }

    fn hasRefSiblingKeywords(schema: *const SchemaObject) bool {
        for (schema.props.keys()) |k| {
            if (!isIgnoredRefSiblingKeyword(k)) return true;
        }
        return false;
    }

    fn isReservedKey(key: []const u8) bool {
        return std.mem.eql(u8, key, "$ref") or
            std.mem.eql(u8, key, "$defs") or
            std.mem.eql(u8, key, "definitions") or
            std.mem.eql(u8, key, "$schema") or
            std.mem.eql(u8, key, "$id") or
            std.mem.eql(u8, key, "id");
    }

    fn isKeepOnWrapperKey(key: []const u8) bool {
        return std.mem.eql(u8, key, "$recursiveAnchor") or
            std.mem.eql(u8, key, "$dynamicAnchor") or
            std.mem.eql(u8, key, "unevaluatedItems") or
            std.mem.eql(u8, key, "unevaluatedProperties");
    }

    fn hasAny(schema: *const SchemaObject, keys: []const []const u8) bool {
        for (keys) |k| {
            if (schema.has(k)) return true;
        }
        return false;
    }

    fn needsScopeIsolation(self: *const Resolver, referenced: *const SchemaObject, referencing: *const SchemaObject) bool {
        const obj_props = [_][]const u8{ "properties", "patternProperties" };
        const obj_evals = [_][]const u8{ "properties", "patternProperties", "additionalProperties", "dependentSchemas", "allOf", "anyOf", "oneOf", "if", "then", "else" };
        const arr_evals = [_][]const u8{ "items", "additionalItems", "prefixItems", "allOf", "anyOf", "oneOf", "if", "then", "else" };
        const contains_bounds = [_][]const u8{ "minContains", "maxContains" };
        const cond_branches = [_][]const u8{ "then", "else" };
        const arr_applicators = [_][]const u8{ "items", "prefixItems", "additionalItems" };
        const uses_2020_12 = self.schema_draft == null or @backingInt(self.schema_draft.?) >= @backingInt(SchemaDraft.v2020_12);

        if (referenced.has("additionalProperties") and hasAny(referencing, &obj_props)) return true;
        if (referenced.has("additionalItems") and referencing.getArray("items") != null) return true;
        if (referenced.has("unevaluatedProperties") and hasAny(referencing, &obj_evals)) return true;

        const has_sibling_arr_eval = hasAny(referencing, &arr_evals) or (uses_2020_12 and referencing.has("contains"));
        if (referenced.has("unevaluatedItems") and has_sibling_arr_eval) return true;
        if (referencing.has("unevaluatedItems") and hasAny(referenced, &arr_applicators)) return true;
        if (referenced.has("contains") and hasAny(referencing, &contains_bounds)) return true;
        if (referenced.getArray("items") != null and referencing.getArray("items") != null) return true;
        if (hasAny(referenced, &contains_bounds) and referencing.has("contains")) return true;
        if (referenced.has("if") and hasAny(referencing, &cond_branches)) return true;
        if (hasAny(referenced, &cond_branches) and referencing.has("if")) return true;
        return uses_2020_12 and referenced.has("items") and referencing.has("prefixItems");
    }

    fn merge(self: *Resolver, target: *SchemaObject, section: *SchemaObject) Allocator.Error!void {
        const target_has_siblings = hasRefSiblingKeywords(target);
        var it = section.props.iterator();
        while (it.next()) |entry| {
            const key = entry.key_ptr.*;
            if (std.mem.eql(u8, key, "id") or std.mem.eql(u8, key, "$id")) continue;

            const is_merge_map = std.mem.eql(u8, key, "properties") or std.mem.eql(u8, key, "patternProperties");
            if (is_merge_map and entry.value_ptr.* == .object) {
                if (target.getObject(key)) |existing_map| {
                    const merged_map = try SchemaObject.create(self.ea);
                    var eit = existing_map.props.iterator();
                    while (eit.next()) |e| try merged_map.props.put(self.ea, e.key_ptr.*, e.value_ptr.*);
                    var sit = entry.value_ptr.object.props.iterator();
                    while (sit.next()) |e| try merged_map.props.put(self.ea, e.key_ptr.*, e.value_ptr.*);
                    try target.props.put(self.ea, key, .{ .object = merged_map });
                    continue;
                }
            }
            try target.props.put(self.ea, key, entry.value_ptr.*);
        }

        if (section.getSchemaId()) |id| {
            if (target.getSchemaId() == null and !target_has_siblings) {
                target.original_id = id;
            }
        }
        if (section.dynamic_ref_info != null and target.dynamic_ref_info == null) {
            target.dynamic_ref_info = section.dynamic_ref_info;
        }
        try self.unionAnchorMaps(target, section.anchor_maps);
    }

    fn mergeRef(self: *Resolver, target: *SchemaObject, source_root: *SchemaObject, source_handle: *SchemaHandle, ref_segment: ?[]const u8, isolate_external: bool) Allocator.Error!void {
        var section_val: ?SchemaValue = null;
        var section_base_handle = source_handle;

        if (ref_segment == null or ref_segment.?.len == 0) {
            section_val = .{ .object = source_root };
        } else if (ref_segment.?[0] == '/') {
            const found = try self.findSectionAndBase(source_root, ref_segment.?, source_handle);
            section_val = found.section;
            section_base_handle = found.base_handle;
        } else {
            if (try self.findSchemaById(source_root, source_handle, ref_segment.?)) |found_obj| {
                section_val = .{ .object = found_obj };
            }
        }

        var section_obj: ?*SchemaObject = null;
        if (section_val) |sv| {
            switch (sv) {
                .bool => |b| section_obj = if (b) try SchemaObject.create(self.ea) else try SchemaObject.createNotEmpty(self.ea),
                .object => |obj| section_obj = obj,
                else => {},
            }
        }

        const section_initial = section_obj orelse {
            const msg = try std.fmt.allocPrint(self.ea, "$ref '{s}' in '{s}' can not be resolved.", .{ ref_segment orelse "", source_handle.uri });
            try self.resolve_errors.append(self.ea, try toDiagnostic(self.ea, msg, @backingInt(ErrorCode.SchemaResolveError), null));
            return;
        };

        var section = section_initial;
        if (section.getString("$ref")) |inner_ref| {
            if (section_base_handle != source_handle or hasRefSiblingKeywords(target)) {
                const split = splitHash(inner_ref);
                if (split.doc.len > 0 and self.service.context_service != null and !uri_util.hasSchemeWithSlash(split.doc)) {
                    const resolved_doc = try self.service.context_service.?.resolveRelativePath(self.ea, split.doc, section_base_handle.uri);
                    const new_ref = if (split.frag) |f|
                        try std.mem.concat(self.ea, u8, &.{ resolved_doc, "#", f })
                    else
                        resolved_doc;
                    section = try section.shallowClone(self.ea);
                    try section.props.put(self.ea, "$ref", .{ .string = new_ref });
                }
            }
        }

        const is_pre_2019_09 = self.schema_draft != null and @backingInt(self.schema_draft.?) < @backingInt(SchemaDraft.v2019_09);
        if (is_pre_2019_09) {
            var keys_to_remove: std.ArrayListUnmanaged([]const u8) = .empty;
            for (target.props.keys()) |k| {
                if (!isReservedKey(k)) try keys_to_remove.append(self.ea, k);
            }
            for (keys_to_remove.items) |k| _ = target.props.orderedRemove(k);
            try self.merge(target, section);
        } else if (isolate_external or self.needsScopeIsolation(section, target)) {
            const sibling_schema = try SchemaObject.create(self.ea);
            const ref_schema = try section.shallowClone(self.ea);
            if (isolate_external) {
                var resource_uri = section_base_handle.uri;
                const section_id = section.getString("$id") orelse section.getString("id");
                if (section_id) |sid| {
                    if (sid.len > 0 and sid[0] != '#') {
                        resource_uri = if (self.service.context_service != null and !uri_util.hasSchemeWithSlash(sid))
                            try self.service.context_service.?.resolveRelativePath(self.ea, sid, section_base_handle.uri)
                        else
                            sid;
                    }
                }
                _ = ref_schema.props.orderedRemove("$id");
                _ = ref_schema.props.orderedRemove("id");
                ref_schema.original_id = try uri_util.normalizeId(self.ea, resource_uri);
            }

            var keys_to_move: std.ArrayListUnmanaged([]const u8) = .empty;
            for (target.props.keys()) |k| {
                if (!isReservedKey(k) and !isKeepOnWrapperKey(k)) {
                    try keys_to_move.append(self.ea, k);
                }
            }
            for (keys_to_move.items) |k| {
                if (target.props.fetchOrderedRemove(k)) |kv| {
                    try sibling_schema.props.put(self.ea, kv.key, kv.value);
                }
            }

            var all_of: std.ArrayListUnmanaged(SchemaValue) = .empty;
            try all_of.append(self.ea, .{ .object = ref_schema });
            try all_of.append(self.ea, .{ .object = sibling_schema });
            try target.props.put(self.ea, "allOf", .{ .array = all_of });
        } else {
            try self.merge(target, section);
        }
    }

    fn getExternalSchemaHandle(self: *Resolver, uri_in: []const u8, parent_handle: *SchemaHandle) Allocator.Error!*SchemaHandle {
        var uri = uri_in;
        if (self.service.context_service) |ctx| {
            if (!uri_util.hasSchemeWithSlash(uri)) {
                uri = try ctx.resolveRelativePath(self.ea, uri, parent_handle.uri);
            }
        }
        const norm = try uri_util.normalizeId(self.ea, uri);
        return self.service.getOrAddSchemaHandle(norm, null);
    }

    fn resolveExternalLink(
        self: *Resolver,
        node: *SchemaObject,
        uri_in: []const u8,
        ref_segment: ?[]const u8,
        parent_handle: *SchemaHandle,
        continuation_base: ?*SchemaObject,
        continuation_handle: ?*SchemaHandle,
        followed_redirects: *std.StringHashMapUnmanaged(void),
    ) Allocator.Error!void {
        const referenced_handle = try self.getExternalSchemaHandle(uri_in, parent_handle);
        const uri = referenced_handle.uri;
        const unresolved = try self.service.getUnresolvedSchema(referenced_handle);
        try parent_handle.dependencies.put(self.service.allocator, uri, {});

        const already_followed = followed_redirects.contains(uri);
        try followed_redirects.put(self.service.allocator, uri, {});
        if (!already_followed and ref_segment != null and unresolved.schema.props.count() == 1) {
            if (unresolved.schema.getString("$ref")) |root_ref| {
                const split = splitHash(root_ref);
                if (split.doc.len > 0 and split.frag == null) {
                    return self.resolveExternalLink(node, split.doc, ref_segment, referenced_handle, continuation_base, continuation_handle, followed_redirects);
                }
            }
        }

        if (unresolved.errors.len > 0) {
            const err0 = unresolved.errors[0];
            const msg = if (ref_segment) |rs|
                try std.fmt.allocPrint(self.ea, "Problems loading reference '{s}': {s}", .{ rs, err0.message })
            else
                err0.message;
            try self.resolve_errors.append(self.ea, try toDiagnostic(self.ea, msg, err0.code, uri));
        }

        if (!self.embedded_registered_for.contains(uri)) {
            try self.embedded_registered_for.put(self.ea, uri, {});
            try self.registerEmbeddedSchemas(unresolved.schema, uri);
        }

        if (unresolved.schema.anchor_maps == null) {
            try self.collectDynamicAnchors(unresolved.schema);
        }

        const isolate_ext = continuation_base != null and !self.embedded_schema_uris.contains(referenced_handle.uri);
        try self.mergeRef(node, unresolved.schema, referenced_handle, ref_segment, isolate_ext);
        try self.unionAnchorMaps(node, unresolved.schema.anchor_maps);
        try self.resolveRefs(node, continuation_base orelse unresolved.schema, continuation_handle orelse referenced_handle);
    }

    fn resolveDynamicRef(self: *Resolver, schema: *SchemaObject, new_base: *SchemaObject, new_base_handle: *SchemaHandle, current_base_handle: *SchemaHandle) Allocator.Error!void {
        const info = try self.dynamicRefInfoOf(schema);
        const ref = schema.getString("$dynamicRef") orelse return;
        const split = splitHash(ref);
        _ = schema.props.orderedRemove("$dynamicRef");

        const dynamic_name: ?[]const u8 = if (split.frag) |f| (if (f.len > 0 and f[0] != '/') f else null) else null;
        if (dynamic_name) |dn| info.name = dn;

        if (split.doc.len > 0) {
            const target = try SchemaObject.create(self.ea);
            info.target = target;
            const ref_base = if (new_base == schema) current_base_handle else new_base_handle;
            var redirects: std.StringHashMapUnmanaged(void) = .empty;
            defer redirects.deinit(self.service.allocator);
            try self.resolveExternalLink(target, split.doc, split.frag, ref_base, null, null, &redirects);
            return;
        }

        var target: ?*SchemaObject = null;
        if (dynamic_name) |dn| {
            if (info.scope) |scope| {
                if (scope.anchor_maps) |maps| {
                    target = maps.local.get(dn);
                }
            }
        }
        if (target == null) {
            const container = try SchemaObject.create(self.ea);
            try self.mergeRef(container, new_base, new_base_handle, split.frag, false);
            target = container;
        }
        info.target = target;
    }

    fn resolveRefs(self: *Resolver, node: *SchemaObject, parent_schema: *SchemaObject, parent_handle: *SchemaHandle) Allocator.Error!void {
        var seen: std.AutoHashMapUnmanaged(*SchemaObject, void) = .empty;
        defer seen.deinit(self.service.allocator);
        try self.traverseWithBaseTracking(node, parent_schema, parent_handle, &seen);
    }

    fn traverseWithBaseTracking(
        self: *Resolver,
        schema: *SchemaObject,
        current_base: *SchemaObject,
        current_base_handle: *SchemaHandle,
        seen: *std.AutoHashMapUnmanaged(*SchemaObject, void),
    ) Allocator.Error!void {
        const gop = try seen.getOrPut(self.service.allocator, schema);
        if (gop.found_existing) return;

        var new_base = current_base;
        var new_base_handle = current_base_handle;
        if (schema.getSchemaId()) |id| {
            if (id.len > 0 and id[0] != '#') {
                const resolved_uri = try self.resolveIdUri(id, current_base_handle.uri);
                new_base = schema;
                new_base_handle = try self.service.getOrAddSchemaHandle(resolved_uri, schema);
            }
        }

        var first_ref: ?[]const u8 = null;
        var seen_refs: ?std.StringHashMapUnmanaged(void) = null;
        defer if (seen_refs) |*sr| sr.deinit(self.service.allocator);
        while (schema.getString("$ref")) |ref| {
            const split = splitHash(ref);
            const is_pre_2019_09 = self.schema_draft != null and @backingInt(self.schema_draft.?) < @backingInt(SchemaDraft.v2019_09);
            const has_siblings = !is_pre_2019_09 and hasRefSiblingKeywords(schema);
            const preserves_own_base = has_siblings and (new_base == schema or self.schema_draft != null);
            _ = schema.props.orderedRemove("$ref");

            if (split.doc.len > 0) {
                const ref_base_handle = if (is_pre_2019_09 and new_base == schema) current_base_handle else new_base_handle;
                const cont_handle = if (new_base == schema) current_base_handle else new_base_handle;
                var redirects: std.StringHashMapUnmanaged(void) = .empty;
                defer redirects.deinit(self.service.allocator);
                try self.resolveExternalLink(
                    schema,
                    split.doc,
                    split.frag,
                    ref_base_handle,
                    if (preserves_own_base) new_base else null,
                    if (preserves_own_base) cont_handle else null,
                    &redirects,
                );
                return;
            } else {
                if (first_ref == null) {
                    first_ref = ref;
                    try self.mergeRef(schema, new_base, new_base_handle, split.frag, false);
                } else if (seen_refs == null and std.mem.eql(u8, first_ref.?, ref)) {
                    // Self-loop on first ref: already resolved.
                } else {
                    if (seen_refs == null) {
                        var map: std.StringHashMapUnmanaged(void) = .empty;
                        errdefer map.deinit(self.service.allocator);
                        try map.put(self.service.allocator, first_ref.?, {});
                        seen_refs = map;
                    }
                    const ref_gop = try seen_refs.?.getOrPut(self.service.allocator, ref);
                    if (!ref_gop.found_existing) {
                        try self.mergeRef(schema, new_base, new_base_handle, split.frag, false);
                    }
                }
            }
        }

        if (schema.getString("$dynamicRef") != null and (self.schema_draft == null or @backingInt(self.schema_draft.?) >= @backingInt(SchemaDraft.v2020_12))) {
            try self.resolveDynamicRef(schema, new_base, new_base_handle, current_base_handle);
        }

        const Ctx = struct {
            r: *Resolver,
            base: *SchemaObject,
            base_handle: *SchemaHandle,
            seen: *std.AutoHashMapUnmanaged(*SchemaObject, void),
            fn call(c: @This(), child: *SchemaObject) Allocator.Error!void {
                try c.r.traverseWithBaseTracking(child, c.base, c.base_handle, c.seen);
            }
        };
        try traverseSchemaProperties(schema, Ctx{ .r = self, .base = new_base, .base_handle = new_base_handle, .seen = seen }, Ctx.call);
    }
};

fn splitHash(ref: []const u8) struct { doc: []const u8, frag: ?[]const u8 } {
    if (std.mem.indexOfScalar(u8, ref, '#')) |idx| {
        return .{ .doc = ref[0..idx], .frag = ref[idx + 1 ..] };
    }
    return .{ .doc = ref, .frag = null };
}

fn unescapeJsonPointerSegment(arena: Allocator, seg: []const u8) Allocator.Error![]const u8 {
    if (std.mem.indexOfScalar(u8, seg, '~') == null) return seg;
    var out: std.ArrayListUnmanaged(u8) = .empty;
    try out.ensureTotalCapacity(arena, seg.len);
    var i: usize = 0;
    while (i < seg.len) {
        if (seg[i] == '~' and i + 1 < seg.len) {
            if (seg[i + 1] == '1') {
                out.appendAssumeCapacity('/');
                i += 2;
                continue;
            } else if (seg[i + 1] == '0') {
                out.appendAssumeCapacity('~');
                i += 2;
                continue;
            }
        }
        out.appendAssumeCapacity(seg[i]);
        i += 1;
    }
    return out.toOwnedSlice(arena);
}
