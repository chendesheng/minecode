// Port of `vscode-json-languageservice/src/jsonLanguageTypes.ts`.
//
// Native UTF-8 adaptation: replaces `vscode-languageserver-types` and
// `vscode-languageserver-textdocument` with native Zig types using 0-based
// line and 0-based UTF-8 byte character offsets.

const std = @import("std");
const Allocator = std.mem.Allocator;
const jsonc = @import("../../jsonc-parser/src/main.zig");
const schema_mod = @import("jsonSchema.zig");

pub const Segment = jsonc.Segment;
pub const JSONPath = jsonc.JSONPath;
pub const SchemaObject = schema_mod.SchemaObject;
pub const SchemaValue = schema_mod.SchemaValue;

pub const Position = struct {
    line: u32,
    character: u32,

    pub fn create(line: u32, character: u32) Position {
        return .{ .line = line, .character = character };
    }

    pub fn eql(a: Position, b: Position) bool {
        return a.line == b.line and a.character == b.character;
    }
};

pub const Range = struct {
    start: Position,
    end: Position,

    pub fn create(start: Position, end: Position) Range {
        return .{ .start = start, .end = end };
    }

    pub fn createCoords(start_line: u32, start_char: u32, end_line: u32, end_char: u32) Range {
        return .{
            .start = .{ .line = start_line, .character = start_char },
            .end = .{ .line = end_line, .character = end_char },
        };
    }

    pub fn eql(a: Range, b: Range) bool {
        return a.start.eql(b.start) and a.end.eql(b.end);
    }
};

pub const Location = struct {
    uri: []const u8,
    range: Range,
};

pub const DiagnosticSeverity = enum(u8) {
    Error = 1,
    Warning = 2,
    Information = 3,
    Hint = 4,
};

pub const DiagnosticRelatedInformation = struct {
    location: Location,
    message: []const u8,

    pub fn deinit(self: *DiagnosticRelatedInformation, allocator: Allocator) void {
        allocator.free(self.location.uri);
        allocator.free(self.message);
    }
};

pub const Diagnostic = struct {
    range: Range,
    severity: DiagnosticSeverity = .Error,
    code: ?u32 = null,
    source: ?[]const u8 = null,
    message: []const u8,
    related_information: ?[]DiagnosticRelatedInformation = null,

    pub fn deinit(self: *Diagnostic, allocator: Allocator) void {
        allocator.free(self.message);
        if (self.source) |s| allocator.free(s);
        if (self.related_information) |rel| {
            for (rel) |*item| item.deinit(allocator);
            allocator.free(rel);
        }
    }
};

pub const TextEdit = struct {
    range: Range,
    new_text: []const u8,

    pub fn replace(range: Range, new_text: []const u8) TextEdit {
        return .{ .range = range, .new_text = new_text };
    }

    pub fn deinit(self: *TextEdit, allocator: Allocator) void {
        allocator.free(self.new_text);
    }
};

pub const MarkupKind = enum {
    plaintext,
    markdown,
};

pub const MarkupContent = struct {
    kind: MarkupKind = .markdown,
    value: []const u8,

    pub fn deinit(self: *MarkupContent, allocator: Allocator) void {
        allocator.free(self.value);
    }
};

pub const InsertTextFormat = enum(u8) {
    PlainText = 1,
    Snippet = 2,
};

pub const CompletionItemKind = enum(u8) {
    Text = 1,
    Method = 2,
    Function = 3,
    Constructor = 4,
    Field = 5,
    Variable = 6,
    Class = 7,
    Interface = 8,
    Module = 9,
    Property = 10,
    Unit = 11,
    Value = 12,
    Enum = 13,
    Keyword = 14,
    Snippet = 15,
    Color = 16,
    File = 17,
    Reference = 18,
    Folder = 19,
    EnumMember = 20,
    Constant = 21,
    Struct = 22,
    Event = 23,
    Operator = 24,
    TypeParameter = 25,
};

pub const CompletionItemTag = enum(u8) {
    Deprecated = 1,
};

pub const CompletionItemLabelDetails = struct {
    detail: ?[]const u8 = null,
    description: ?[]const u8 = null,

    pub fn deinit(self: *CompletionItemLabelDetails, allocator: Allocator) void {
        if (self.detail) |d| allocator.free(d);
        if (self.description) |d| allocator.free(d);
    }
};

pub const Command = struct {
    title: []const u8,
    command: []const u8,
};

pub const CompletionItem = struct {
    label: []const u8,
    label_details: ?CompletionItemLabelDetails = null,
    kind: ?CompletionItemKind = null,
    tags: ?[]CompletionItemTag = null,
    detail: ?[]const u8 = null,
    documentation: ?MarkupContent = null,
    deprecated: ?bool = null,
    preselect: ?bool = null,
    sort_text: ?[]const u8 = null,
    filter_text: ?[]const u8 = null,
    insert_text: ?[]const u8 = null,
    insert_text_format: ?InsertTextFormat = null,
    text_edit: ?TextEdit = null,
    commit_characters: ?[]const []const u8 = null,
    command: ?Command = null,

    pub fn deinit(self: *CompletionItem, allocator: Allocator) void {
        allocator.free(self.label);
        if (self.label_details) |*ld| ld.deinit(allocator);
        if (self.tags) |t| allocator.free(t);
        if (self.detail) |d| allocator.free(d);
        if (self.documentation) |*doc| doc.deinit(allocator);
        if (self.sort_text) |s| allocator.free(s);
        if (self.filter_text) |f| allocator.free(f);
        if (self.insert_text) |i| allocator.free(i);
        if (self.text_edit) |*te| te.deinit(allocator);
    }
};

pub const CompletionList = struct {
    is_incomplete: bool = false,
    items: []CompletionItem = &.{},

    pub fn deinit(self: *CompletionList, allocator: Allocator) void {
        for (self.items) |*item| item.deinit(allocator);
        if (self.items.len > 0) allocator.free(self.items);
        self.* = .{};
    }
};

pub const Hover = struct {
    contents: []MarkupContent = &.{},
    range: ?Range = null,

    pub fn deinit(self: *Hover, allocator: Allocator) void {
        for (self.contents) |*c| c.deinit(allocator);
        if (self.contents.len > 0) allocator.free(self.contents);
        self.* = .{};
    }
};

pub const SymbolKind = enum(u32) {
    File = 1,
    Module = 2,
    Namespace = 3,
    Package = 4,
    Class = 5,
    Method = 6,
    Property = 7,
    Field = 8,
    Constructor = 9,
    Enum = 10,
    Interface = 11,
    Function = 12,
    Variable = 13,
    Constant = 14,
    String = 15,
    Number = 16,
    Boolean = 17,
    Array = 18,
    Object = 19,
    Key = 20,
    Null = 21,
    EnumMember = 22,
    Struct = 23,
    Event = 24,
    Operator = 25,
    TypeParameter = 26,
};

pub const DocumentSymbol = struct {
    name: []const u8,
    detail: ?[]const u8 = null,
    kind: SymbolKind,
    range: Range,
    selection_range: Range,
    children: []DocumentSymbol = &.{},

    pub fn deinit(self: *DocumentSymbol, allocator: Allocator) void {
        allocator.free(self.name);
        if (self.detail) |d| allocator.free(d);
        for (self.children) |*c| c.deinit(allocator);
        if (self.children.len > 0) allocator.free(self.children);
    }
};

pub const SymbolInformation = struct {
    name: []const u8,
    kind: SymbolKind,
    location: Location,
    container_name: ?[]const u8 = null,

    pub fn deinit(self: *SymbolInformation, allocator: Allocator) void {
        allocator.free(self.name);
        allocator.free(self.location.uri);
        if (self.container_name) |c| allocator.free(c);
    }
};

pub const Color = struct {
    red: f64,
    green: f64,
    blue: f64,
    alpha: f64,
};

pub const ColorInformation = struct {
    range: Range,
    color: Color,
};

pub const ColorPresentation = struct {
    label: []const u8,
    text_edit: ?TextEdit = null,

    pub fn deinit(self: *ColorPresentation, allocator: Allocator) void {
        allocator.free(self.label);
        if (self.text_edit) |*te| te.deinit(allocator);
    }
};

pub const FoldingRangeKind = enum {
    comment,
    imports,
    region,
    object,
    array,

    pub fn toString(self: FoldingRangeKind) []const u8 {
        return switch (self) {
            .comment => "comment",
            .imports => "imports",
            .region => "region",
            .object => "object",
            .array => "array",
        };
    }
};

pub const FoldingRange = struct {
    start_line: u32,
    end_line: u32,
    kind: ?FoldingRangeKind = null,
};

pub const SelectionRange = struct {
    range: Range,
    parent: ?*SelectionRange = null,

    pub fn deinit(self: *SelectionRange, allocator: Allocator) void {
        if (self.parent) |p| {
            p.deinit(allocator);
            allocator.destroy(p);
        }
    }
};

pub const DocumentLink = struct {
    range: Range,
    target: ?[]const u8 = null,

    pub fn deinit(self: *DocumentLink, allocator: Allocator) void {
        if (self.target) |t| allocator.free(t);
    }
};

pub const CodeActionKind = enum {
    quickfix,
    source_sort,

    pub fn toString(self: CodeActionKind) []const u8 {
        return switch (self) {
            .quickfix => "quickfix",
            .source_sort => "source.sort.json",
        };
    }
};

pub const CodeAction = struct {
    title: []const u8,
    kind: CodeActionKind,
    edits: []TextEdit = &.{},

    pub fn deinit(self: *CodeAction, allocator: Allocator) void {
        allocator.free(self.title);
        for (self.edits) |*e| e.deinit(allocator);
        if (self.edits.len > 0) allocator.free(self.edits);
    }
};

pub const FormattingOptions = struct {
    tab_size: u32 = 4,
    insert_spaces: bool = true,
    insert_final_newline: bool = false,
    keep_lines: bool = false,
};

pub const SortOptions = struct {
    tab_size: u32 = 4,
    insert_spaces: bool = true,
    insert_final_newline: bool = false,
};

pub const Vocabularies = std.StringHashMapUnmanaged(bool);

pub const ErrorCode = enum(u32) {
    Undefined = 0,
    EnumValueMismatch = 1,
    Deprecated = 2,
    UnexpectedEndOfComment = 0x101,
    UnexpectedEndOfString = 0x102,
    UnexpectedEndOfNumber = 0x103,
    InvalidUnicode = 0x104,
    InvalidEscapeCharacter = 0x105,
    InvalidCharacter = 0x106,
    PropertyExpected = 0x201,
    CommaExpected = 0x202,
    ColonExpected = 0x203,
    ValueExpected = 0x204,
    CommaOrCloseBacketExpected = 0x205,
    CommaOrCloseBraceExpected = 0x206,
    TrailingComma = 0x207,
    DuplicateKey = 0x208,
    CommentNotPermitted = 0x209,
    PropertyKeysMustBeDoublequoted = 0x210,
    SchemaUnsupportedFeature = 0x301,
    SchemaResolveError = 0x10000,
};

pub fn isSchemaResolveError(code: u32) bool {
    return code >= @backingInt(ErrorCode.SchemaResolveError);
}

pub const ASTNodeType = enum {
    object,
    array,
    property,
    string,
    number,
    boolean,
    null,
};

pub const ASTNode = struct {
    type: ASTNodeType,
    flags: packed struct(u8) {
        is_integer: bool = false,
        has_colon: bool = false,
        _pad: u6 = 0,
    } = .{},
    colon_delta: u32 = 0,
    parent: ?*ASTNode = null,
    offset: usize,
    length: usize = 0,
    data: Data,

    pub const Data = union {
        object: struct {
            properties: []*ASTNode = &.{},
        },
        property: struct {
            key_node: *ASTNode,
            value_node: ?*ASTNode = null,
        },
        array: struct {
            items: []*ASTNode = &.{},
        },
        string: struct {
            value: []const u8,
        },
        number: struct {
            value: f64,
        },
        boolean: struct {
            value: bool,
        },
        null: void,
    };

    pub fn stringValue(self: *const ASTNode) []const u8 {
        std.debug.assert(self.type == .string);
        return self.data.string.value;
    }

    pub fn numberValue(self: *const ASTNode) f64 {
        std.debug.assert(self.type == .number);
        return self.data.number.value;
    }

    pub fn isInteger(self: *const ASTNode) bool {
        std.debug.assert(self.type == .number);
        return self.flags.is_integer;
    }

    pub fn boolValue(self: *const ASTNode) bool {
        std.debug.assert(self.type == .boolean);
        return self.data.boolean.value;
    }

    pub fn properties(self: *const ASTNode) []*ASTNode {
        std.debug.assert(self.type == .object);
        return self.data.object.properties;
    }

    pub fn items(self: *const ASTNode) []*ASTNode {
        std.debug.assert(self.type == .array);
        return self.data.array.items;
    }

    pub fn keyNode(self: *const ASTNode) *ASTNode {
        std.debug.assert(self.type == .property);
        return self.data.property.key_node;
    }

    pub fn valueNode(self: *const ASTNode) ?*ASTNode {
        std.debug.assert(self.type == .property);
        return self.data.property.value_node;
    }

    pub fn colonOffset(self: *const ASTNode) ?usize {
        std.debug.assert(self.type == .property);
        return if (self.flags.has_colon) self.offset + self.colon_delta else null;
    }

    pub fn childCount(self: *const ASTNode) usize {
        return switch (self.type) {
            .object => self.data.object.properties.len,
            .array => self.data.array.items.len,
            .property => if (self.data.property.value_node != null) 2 else 1,
            else => 0,
        };
    }

    pub fn childAt(self: *const ASTNode, idx: usize) *ASTNode {
        return switch (self.type) {
            .object => self.data.object.properties[idx],
            .array => self.data.array.items[idx],
            .property => if (idx == 0) self.data.property.key_node else self.data.property.value_node.?,
            else => unreachable,
        };
    }
};

pub const MatchingSchema = struct {
    node: *const ASTNode,
    schema: *SchemaObject,
};

pub const JSONLanguageStatus = struct {
    schemas: [][]u8 = &.{},

    pub fn deinit(self: *JSONLanguageStatus, allocator: Allocator) void {
        for (self.schemas) |s| allocator.free(s);
        if (self.schemas.len > 0) allocator.free(self.schemas);
        self.* = .{};
    }
};

pub const SeverityLevel = enum {
    @"error",
    warning,
    ignore,
};

pub const SchemaDraft = enum(u8) {
    v3 = 3,
    v4 = 4,
    v6 = 6,
    v7 = 7,
    v2019_09 = 19,
    v2020_12 = 20,
};

pub const DocumentLanguageSettings = struct {
    comments: ?SeverityLevel = null,
    trailing_commas: ?SeverityLevel = null,
    schema_validation: ?SeverityLevel = null,
    schema_request: ?SeverityLevel = null,
    schema_draft: ?SchemaDraft = null,
};

pub const SchemaConfiguration = struct {
    uri: []const u8,
    file_match: ?[]const []const u8 = null,
    schema: ?jsonc.JsonValue = null,
    folder_uri: ?[]const u8 = null,
};

pub const LanguageSettings = struct {
    validate: ?bool = null,
    allow_comments: ?bool = null,
    schemas: ?[]const SchemaConfiguration = null,
};

pub const WorkspaceContextService = struct {
    context: *anyopaque,
    resolveRelativePathFn: *const fn (ctx: *anyopaque, allocator: Allocator, relative_path: []const u8, resource: []const u8) Allocator.Error![]u8,

    pub fn resolveRelativePath(self: WorkspaceContextService, allocator: Allocator, relative_path: []const u8, resource: []const u8) Allocator.Error![]u8 {
        return self.resolveRelativePathFn(self.context, allocator, relative_path, resource);
    }
};

pub const SchemaRequestResult = union(enum) {
    ok: []u8,
    err: struct {
        message: []u8,
        code: ?u32 = null,
    },

    pub fn deinit(self: *SchemaRequestResult, allocator: Allocator) void {
        switch (self.*) {
            .ok => |s| allocator.free(s),
            .err => |e| allocator.free(e.message),
        }
    }
};

pub const SchemaRequestService = struct {
    context: *anyopaque,
    getContentFn: *const fn (ctx: *anyopaque, allocator: Allocator, uri: []const u8) SchemaRequestResult,

    pub fn getContent(self: SchemaRequestService, allocator: Allocator, uri: []const u8) SchemaRequestResult {
        return self.getContentFn(self.context, allocator, uri);
    }
};

pub const ClientCapabilities = struct {
    completion_documentation_markdown: bool = true,
    completion_commit_characters_support: bool = true,
    completion_label_details_support: bool = true,
    completion_snippet_support: bool = true,
    hover_markdown: bool = true,

    pub const LATEST: ClientCapabilities = .{
        .completion_documentation_markdown = true,
        .completion_commit_characters_support = true,
        .completion_label_details_support = true,
        .completion_snippet_support = true,
        .hover_markdown = true,
    };

    pub const EMPTY: ClientCapabilities = .{
        .completion_documentation_markdown = false,
        .completion_commit_characters_support = false,
        .completion_label_details_support = false,
        .completion_snippet_support = false,
        .hover_markdown = true,
    };
};

pub const LimitCallback = struct {
    context: *anyopaque,
    onExceeded: *const fn (ctx: *anyopaque, uri: []const u8) void,
};

pub const FoldingRangesContext = struct {
    range_limit: ?usize = null,
    on_range_limit_exceeded: ?LimitCallback = null,
};

pub const DocumentSymbolsContext = struct {
    result_limit: ?usize = null,
    on_result_limit_exceeded: ?LimitCallback = null,
};

pub const ColorInformationContext = struct {
    result_limit: ?usize = null,
    on_result_limit_exceeded: ?LimitCallback = null,
};
