// Port of `vscode-json-languageservice/src/services/jsonValidation.ts`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const types = @import("../jsonLanguageTypes.zig");
const schema_mod = @import("../jsonSchema.zig");
const parser = @import("../parser/jsonParser.zig");
const schema_service_mod = @import("jsonSchemaService.zig");
const TextDocument = @import("../textDocument.zig").TextDocument;

const Diagnostic = types.Diagnostic;
const DiagnosticRelatedInformation = types.DiagnosticRelatedInformation;
const DiagnosticSeverity = types.DiagnosticSeverity;
const DocumentLanguageSettings = types.DocumentLanguageSettings;
const ErrorCode = types.ErrorCode;
const JSONLanguageStatus = types.JSONLanguageStatus;
const LanguageSettings = types.LanguageSettings;
const Range = types.Range;
const SeverityLevel = types.SeverityLevel;
const SchemaObject = schema_mod.SchemaObject;
const SchemaValue = schema_mod.SchemaValue;
const JSONSchemaService = schema_service_mod.JSONSchemaService;
const ResolvedSchema = schema_service_mod.ResolvedSchema;

pub const JSONValidation = struct {
    json_schema_service: *JSONSchemaService,
    validation_enabled: bool = true,
    comment_severity: ?DiagnosticSeverity = null,
    id_counter: u64 = 0,

    pub fn init(json_schema_service: *JSONSchemaService) JSONValidation {
        return .{
            .json_schema_service = json_schema_service,
            .validation_enabled = true,
            .comment_severity = null,
        };
    }

    pub fn configure(self: *JSONValidation, raw: ?LanguageSettings) void {
        if (raw) |settings| {
            self.validation_enabled = settings.validate != false;
            self.comment_severity = if (settings.allow_comments == true) null else .Error;
        }
    }

    pub fn doValidation(
        self: *JSONValidation,
        allocator: Allocator,
        text_document: *TextDocument,
        json_document: *const parser.JSONDocument,
        document_settings: ?DocumentLanguageSettings,
        explicit_schema: ?*SchemaObject,
    ) Allocator.Error![]Diagnostic {
        if (!self.validation_enabled) {
            return allocator.alloc(Diagnostic, 0);
        }

        var resolved_opt: ?*ResolvedSchema = null;
        if (explicit_schema) |schema| {
            const uri_owned = if (schema.getString("$id") orelse schema.getString("id")) |id|
                try allocator.dupe(u8, id)
            else blk: {
                const c = self.id_counter;
                self.id_counter += 1;
                break :blk try std.fmt.allocPrint(allocator, "schemaservice://untitled/{d}", .{c});
            };
            defer allocator.free(uri_owned);
            const handle = try self.json_schema_service.registerExternalSchemaObject(uri_owned, schema);
            resolved_opt = try self.json_schema_service.getHandleResolvedSchema(handle);
        } else {
            resolved_opt = try self.json_schema_service.getSchemaForResource(text_document.uri, json_document);
        }

        var diagnostics: std.ArrayListUnmanaged(Diagnostic) = .empty;
        errdefer {
            for (diagnostics.items) |*d| d.deinit(allocator);
            diagnostics.deinit(allocator);
        }
        var added: std.StringHashMapUnmanaged(void) = .empty;
        defer {
            var it = added.keyIterator();
            while (it.next()) |k| allocator.free(k.*);
            added.deinit(allocator);
        }

        const ds = document_settings orelse DocumentLanguageSettings{};
        var trailing_comma_severity: ?DiagnosticSeverity = if (ds.trailing_commas) |tc| toDiagnosticSeverity(tc) else .Error;
        var comment_severity: ?DiagnosticSeverity = if (ds.comments) |c| toDiagnosticSeverity(c) else self.comment_severity;
        const schema_validation: ?DiagnosticSeverity = if (ds.schema_validation) |sv| toDiagnosticSeverity(sv) else .Warning;
        const schema_request: ?DiagnosticSeverity = if (ds.schema_request) |sr| toDiagnosticSeverity(sr) else .Warning;

        if (resolved_opt) |resolved| {
            if (resolved.errors.len > 0) {
                const err0 = resolved.errors[0];
                try addSchemaProblem(allocator, text_document, json_document, schema_request, err0.message, err0.code, err0.related_information, &diagnostics, &added);
            } else if (schema_validation) |sv_sev| {
                for (resolved.warnings) |w| {
                    try addSchemaProblem(allocator, text_document, json_document, schema_request, w.message, w.code, w.related_information, &diagnostics, &added);
                }
                const semantic_opt = try json_document.validateWithCache(
                    allocator,
                    text_document,
                    resolved.schema,
                    sv_sev,
                    ds.schema_draft,
                    if (resolved.active_vocabularies) |*v| v else null,
                    &self.json_schema_service.regex_cache,
                );
                if (semantic_opt) |semantic| {
                    defer allocator.free(semantic);
                    for (semantic) |diag| {
                        try addProblemOwned(allocator, diag, &diagnostics, &added);
                    }
                }
            }
            if (schemaAllowsComments(.{ .object = resolved.schema }) == true) {
                comment_severity = null;
            }
            if (schemaAllowsTrailingCommas(.{ .object = resolved.schema }) == true) {
                trailing_comma_severity = null;
            }
        }

        for (json_document.syntax_errors) |p| {
            var copy = p;
            if (p.code == @backingInt(ErrorCode.TrailingComma)) {
                if (trailing_comma_severity) |tc_sev| {
                    copy.severity = tc_sev;
                } else {
                    continue;
                }
            }
            const cloned = try cloneDiagnostic(allocator, copy);
            try addProblemOwned(allocator, cloned, &diagnostics, &added);
        }

        if (comment_severity) |c_sev| {
            for (json_document.comments) |c| {
                const diag = Diagnostic{
                    .range = c,
                    .message = try allocator.dupe(u8, "Comments are not permitted in JSON."),
                    .severity = c_sev,
                    .code = @backingInt(ErrorCode.CommentNotPermitted),
                };
                try addProblemOwned(allocator, diag, &diagnostics, &added);
            }
        }

        return diagnostics.toOwnedSlice(allocator);
    }

    pub fn getLanguageStatus(self: *const JSONValidation, allocator: Allocator, text_document: *const TextDocument, json_document: *const parser.JSONDocument) Allocator.Error!JSONLanguageStatus {
        const uris = try self.json_schema_service.getSchemaURIsForResource(allocator, text_document.uri, json_document);
        return .{ .schemas = uris };
    }
};

fn addSchemaProblem(
    allocator: Allocator,
    text_document: *TextDocument,
    json_document: *const parser.JSONDocument,
    schema_request: ?DiagnosticSeverity,
    error_message: []const u8,
    error_code: u32,
    related_information: ?[]const DiagnosticRelatedInformation,
    diagnostics: *std.ArrayListUnmanaged(Diagnostic),
    added: *std.StringHashMapUnmanaged(void),
) Allocator.Error!void {
    const ast_root = json_document.root orelse return;
    const req_sev = schema_request orelse return;

    var range: Range = undefined;
    if (ast_root.type == .object and ast_root.properties().len > 0 and std.mem.eql(u8, ast_root.properties()[0].keyNode().stringValue(), "$schema")) {
        const prop = ast_root.properties()[0];
        const node = prop.valueNode() orelse prop;
        range = Range.create(text_document.positionAt(node.offset), text_document.positionAt(node.offset + node.length));
    } else {
        range = Range.create(text_document.positionAt(ast_root.offset), text_document.positionAt(ast_root.offset + 1));
    }

    var rel_copy: ?[]DiagnosticRelatedInformation = null;
    if (related_information) |rel| {
        const list = try allocator.alloc(DiagnosticRelatedInformation, rel.len);
        var built: usize = 0;
        errdefer {
            for (list[0..built]) |*item| item.deinit(allocator);
            allocator.free(list);
        }
        for (rel, 0..) |item, i| {
            list[i] = .{
                .location = .{
                    .uri = try allocator.dupe(u8, item.location.uri),
                    .range = item.location.range,
                },
                .message = try allocator.dupe(u8, item.message),
            };
            built = i + 1;
        }
        rel_copy = list;
    }

    const diag = Diagnostic{
        .range = range,
        .message = try allocator.dupe(u8, error_message),
        .severity = req_sev,
        .code = error_code,
        .source = try allocator.dupe(u8, "json"),
        .related_information = rel_copy,
    };
    try addProblemOwned(allocator, diag, diagnostics, added);
}

fn cloneDiagnostic(allocator: Allocator, d: Diagnostic) Allocator.Error!Diagnostic {
    const msg = try allocator.dupe(u8, d.message);
    errdefer allocator.free(msg);
    const src = if (d.source) |s| try allocator.dupe(u8, s) else null;
    errdefer if (src) |s| allocator.free(s);
    var rel_copy: ?[]DiagnosticRelatedInformation = null;
    if (d.related_information) |rel| {
        const list = try allocator.alloc(DiagnosticRelatedInformation, rel.len);
        var built: usize = 0;
        errdefer {
            for (list[0..built]) |*item| item.deinit(allocator);
            allocator.free(list);
        }
        for (rel, 0..) |item, i| {
            list[i] = .{
                .location = .{
                    .uri = try allocator.dupe(u8, item.location.uri),
                    .range = item.location.range,
                },
                .message = try allocator.dupe(u8, item.message),
            };
            built = i + 1;
        }
        rel_copy = list;
    }
    return .{
        .range = d.range,
        .severity = d.severity,
        .code = d.code,
        .source = src,
        .message = msg,
        .related_information = rel_copy,
    };
}

fn addProblemOwned(
    allocator: Allocator,
    problem: Diagnostic,
    diagnostics: *std.ArrayListUnmanaged(Diagnostic),
    added: *std.StringHashMapUnmanaged(void),
) Allocator.Error!void {
    var owned = problem;
    const sig = try std.fmt.allocPrint(allocator, "{d} {d} {s}", .{ owned.range.start.line, owned.range.start.character, owned.message });
    if (added.contains(sig)) {
        allocator.free(sig);
        owned.deinit(allocator);
        return;
    }
    errdefer {
        allocator.free(sig);
        owned.deinit(allocator);
    }
    try added.put(allocator, sig, {});
    try diagnostics.append(allocator, owned);
}

fn schemaAllowsComments(schema_ref: SchemaValue) ?bool {
    if (schema_ref != .object) return null;
    const obj = schema_ref.object;
    if (obj.getBool("allowComments")) |b| return b;
    if (obj.getArray("allOf")) |all_of| {
        for (all_of) |sub| {
            if (schemaAllowsComments(sub)) |b| return b;
        }
    }
    return null;
}

fn schemaAllowsTrailingCommas(schema_ref: SchemaValue) ?bool {
    if (schema_ref != .object) return null;
    const obj = schema_ref.object;
    if (obj.getBool("allowTrailingCommas")) |b| return b;
    if (obj.getBool("allowsTrailingCommas")) |b| return b;
    if (obj.getArray("allOf")) |all_of| {
        for (all_of) |sub| {
            if (schemaAllowsTrailingCommas(sub)) |b| return b;
        }
    }
    return null;
}

fn toDiagnosticSeverity(level: SeverityLevel) ?DiagnosticSeverity {
    return switch (level) {
        .@"error" => .Error,
        .warning => .Warning,
        .ignore => null,
    };
}
