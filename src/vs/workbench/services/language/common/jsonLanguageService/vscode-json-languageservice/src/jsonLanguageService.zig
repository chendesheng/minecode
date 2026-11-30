// Port of `vscode-json-languageservice/src/jsonLanguageService.ts`.
//
// Native UTF-8 facade assembling the JSON schema service, validation,
// completion, hover, document symbols, document colors, folding, selection
// ranges, document links, formatting, and sorting.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const types = @import("jsonLanguageTypes.zig");
pub const schema = @import("jsonSchema.zig");
pub const contributions = @import("jsonContributions.zig");
pub const text_document = @import("textDocument.zig");
pub const uri = @import("uri.zig");
pub const parser = @import("parser/jsonParser.zig");
pub const schema_service = @import("services/jsonSchemaService.zig");
pub const configuration = @import("services/configuration.zig");
pub const validation = @import("services/jsonValidation.zig");
pub const completion = @import("services/jsonCompletion.zig");
pub const hover = @import("services/jsonHover.zig");
pub const document_symbols = @import("services/jsonDocumentSymbols.zig");
pub const folding = @import("services/jsonFolding.zig");
pub const selection_ranges = @import("services/jsonSelectionRanges.zig");
pub const links = @import("services/jsonLinks.zig");
pub const format_util = @import("utils/format.zig");
pub const sort_util = @import("utils/sort.zig");
pub const colors_util = @import("utils/colors.zig");
pub const strings_util = @import("utils/strings.zig");
pub const glob_util = @import("utils/glob.zig");
pub const objects_util = @import("utils/objects.zig");
pub const json_util = @import("utils/json.zig");
pub const vocabularies = @import("services/vocabularies.zig");

pub const TextDocument = text_document.TextDocument;
pub const JSONDocument = parser.JSONDocument;
pub const ASTNode = types.ASTNode;
pub const Position = types.Position;
pub const Range = types.Range;
pub const Diagnostic = types.Diagnostic;
pub const CompletionItem = types.CompletionItem;
pub const CompletionList = types.CompletionList;
pub const Hover = types.Hover;
pub const MarkupContent = types.MarkupContent;
pub const DocumentSymbol = types.DocumentSymbol;
pub const SymbolInformation = types.SymbolInformation;
pub const Color = types.Color;
pub const ColorInformation = types.ColorInformation;
pub const ColorPresentation = types.ColorPresentation;
pub const FoldingRange = types.FoldingRange;
pub const SelectionRange = types.SelectionRange;
pub const DocumentLink = types.DocumentLink;
pub const TextEdit = types.TextEdit;
pub const FormattingOptions = types.FormattingOptions;
pub const SortOptions = types.SortOptions;
pub const LanguageSettings = types.LanguageSettings;
pub const DocumentLanguageSettings = types.DocumentLanguageSettings;
pub const MatchingSchema = types.MatchingSchema;
pub const JSONLanguageStatus = types.JSONLanguageStatus;
pub const FoldingRangesContext = types.FoldingRangesContext;
pub const DocumentSymbolsContext = types.DocumentSymbolsContext;
pub const ColorInformationContext = types.ColorInformationContext;
pub const ClientCapabilities = types.ClientCapabilities;
pub const SchemaRequestService = types.SchemaRequestService;
pub const WorkspaceContextService = types.WorkspaceContextService;
pub const JSONWorkerContribution = contributions.JSONWorkerContribution;
pub const SchemaObject = schema.SchemaObject;

pub const LanguageServiceParams = struct {
    schema_request_service: ?SchemaRequestService = null,
    workspace_context: ?WorkspaceContextService = null,
    contributions: []const JSONWorkerContribution = &.{},
    client_capabilities: ClientCapabilities = .{},
};

pub const LanguageService = struct {
    allocator: Allocator,
    meta_arena: std.heap.ArenaAllocator,
    json_schema_service: *schema_service.JSONSchemaService,
    json_completion: completion.JSONCompletion,
    json_hover: hover.JSONHover,
    json_document_symbols: document_symbols.JSONDocumentSymbols,
    json_validation: validation.JSONValidation,

    pub fn init(allocator: Allocator, params: LanguageServiceParams) !LanguageService {
        var meta_arena = std.heap.ArenaAllocator.init(allocator);
        errdefer meta_arena.deinit();

        const jss = try allocator.create(schema_service.JSONSchemaService);
        errdefer allocator.destroy(jss);
        jss.* = schema_service.JSONSchemaService.init(allocator, params.schema_request_service, params.workspace_context);
        errdefer jss.deinit();

        const meta_entries = try configuration.buildBuiltInMetaSchemas(meta_arena.allocator());
        const contrib_entries = try meta_arena.allocator().alloc(schema_service.SchemaContributionEntry, meta_entries.len);
        for (meta_entries, 0..) |e, i| {
            contrib_entries[i] = .{ .uri = e.uri, .schema = e.schema };
        }
        try jss.setSchemaContributions(contrib_entries, &.{});

        return .{
            .allocator = allocator,
            .meta_arena = meta_arena,
            .json_schema_service = jss,
            .json_completion = completion.JSONCompletion.init(jss, params.contributions, params.client_capabilities),
            .json_hover = hover.JSONHover.init(jss, params.contributions),
            .json_document_symbols = document_symbols.JSONDocumentSymbols.init(jss),
            .json_validation = validation.JSONValidation.init(jss),
        };
    }

    pub fn deinit(self: *LanguageService) void {
        self.json_schema_service.deinit();
        self.allocator.destroy(self.json_schema_service);
        self.meta_arena.deinit();
        self.* = undefined;
    }

    pub fn configure(self: *LanguageService, settings: LanguageSettings) !void {
        self.json_schema_service.clearExternalSchemas();
        if (settings.schemas) |schemas| {
            for (schemas) |cfg| {
                _ = try self.json_schema_service.registerExternalSchema(cfg);
            }
        }
        self.json_validation.configure(settings);
    }

    pub fn resetSchema(self: *LanguageService, uri_in: []const u8) bool {
        return self.json_schema_service.onResourceChange(uri_in);
    }

    pub fn parseJSONDocument(self: *LanguageService, document: *TextDocument) !JSONDocument {
        return parser.parse(self.allocator, document, .{ .collect_comments = true });
    }

    pub fn doValidation(
        self: *LanguageService,
        allocator: Allocator,
        document: *TextDocument,
        json_document: *const JSONDocument,
        document_settings: ?DocumentLanguageSettings,
        explicit_schema: ?*SchemaObject,
    ) ![]Diagnostic {
        return self.json_validation.doValidation(allocator, document, json_document, document_settings, explicit_schema);
    }

    pub fn getLanguageStatus(self: *const LanguageService, allocator: Allocator, document: *const TextDocument, json_document: *const JSONDocument) !JSONLanguageStatus {
        return self.json_validation.getLanguageStatus(allocator, document, json_document);
    }

    pub fn getMatchingSchemas(
        self: *LanguageService,
        allocator: Allocator,
        document: *TextDocument,
        json_document: *const JSONDocument,
        explicit_schema: ?*SchemaObject,
    ) ![]MatchingSchema {
        return self.json_schema_service.getMatchingSchemas(allocator, document, json_document, explicit_schema);
    }

    pub fn doResolve(self: *LanguageService, allocator: Allocator, item: *CompletionItem) !void {
        return self.json_completion.doResolve(allocator, item);
    }

    pub fn doComplete(self: *LanguageService, allocator: Allocator, document: *TextDocument, position: Position, doc: *const JSONDocument) !CompletionList {
        return self.json_completion.doComplete(allocator, document, position, doc);
    }

    pub fn findDocumentSymbols(
        self: *const LanguageService,
        allocator: Allocator,
        document: *TextDocument,
        doc: *const JSONDocument,
        context: DocumentSymbolsContext,
    ) ![]SymbolInformation {
        return self.json_document_symbols.findDocumentSymbols(allocator, document, doc, context);
    }

    pub fn findDocumentSymbols2(
        self: *const LanguageService,
        allocator: Allocator,
        document: *TextDocument,
        doc: *const JSONDocument,
        context: DocumentSymbolsContext,
    ) ![]DocumentSymbol {
        return self.json_document_symbols.findDocumentSymbols2(allocator, document, doc, context);
    }

    pub fn findDocumentColors(
        self: *LanguageService,
        allocator: Allocator,
        document: *TextDocument,
        doc: *const JSONDocument,
        context: ColorInformationContext,
    ) ![]ColorInformation {
        return self.json_document_symbols.findDocumentColors(allocator, document, doc, context);
    }

    pub fn getColorPresentations(allocator: Allocator, color: Color, range: Range) ![]ColorPresentation {
        return document_symbols.JSONDocumentSymbols.getColorPresentations(allocator, color, range);
    }

    pub fn doHover(self: *LanguageService, allocator: Allocator, document: *TextDocument, position: Position, doc: *const JSONDocument) !?Hover {
        return self.json_hover.doHover(allocator, document, position, doc);
    }

    pub fn getFoldingRanges(allocator: Allocator, document: *TextDocument, context: ?FoldingRangesContext) ![]FoldingRange {
        return folding.getFoldingRanges(allocator, document, context);
    }

    pub fn getSelectionRanges(allocator: Allocator, document: *TextDocument, positions: []const Position, doc: *const JSONDocument) ![]SelectionRange {
        return selection_ranges.getSelectionRanges(allocator, document, positions, doc);
    }

    pub fn findLinks(allocator: Allocator, document: *TextDocument, doc: *const JSONDocument) ![]DocumentLink {
        return links.findLinks(allocator, document, doc);
    }

    pub fn format(allocator: Allocator, document: *TextDocument, range: ?Range, options: FormattingOptions) ![]TextEdit {
        return format_util.format(allocator, document, options, range);
    }

    pub fn sort(allocator: Allocator, document: *TextDocument, options: SortOptions) ![]TextEdit {
        return sort_util.sort(allocator, document, options);
    }
};

pub fn getLanguageService(allocator: Allocator, params: LanguageServiceParams) !LanguageService {
    return LanguageService.init(allocator, params);
}
