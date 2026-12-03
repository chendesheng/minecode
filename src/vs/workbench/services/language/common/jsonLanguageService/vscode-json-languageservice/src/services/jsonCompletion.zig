// Port of `vscode-json-languageservice/src/services/jsonCompletion.ts`.
//
// Native UTF-8 adaptation: all offsets, overwrite ranges, and text edits use
// 0-based line and 0-based UTF-8 byte columns.

const std = @import("std");
const Allocator = std.mem.Allocator;
const jsonc = @import("../../../jsonc-parser/src/main.zig");
const types = @import("../jsonLanguageTypes.zig");
const schema_mod = @import("../jsonSchema.zig");
const parser = @import("../parser/jsonParser.zig");
const schema_service_mod = @import("jsonSchemaService.zig");
const contrib_mod = @import("../jsonContributions.zig");
const json_util = @import("../utils/json.zig");
const strings = @import("../utils/strings.zig");
const TextDocument = @import("../textDocument.zig").TextDocument;

const ASTNode = types.ASTNode;
const ClientCapabilities = types.ClientCapabilities;
const Command = types.Command;
const CompletionItem = types.CompletionItem;
const CompletionItemKind = types.CompletionItemKind;
const CompletionItemLabelDetails = types.CompletionItemLabelDetails;
const CompletionList = types.CompletionList;
const InsertTextFormat = types.InsertTextFormat;
const MarkupContent = types.MarkupContent;
const Position = types.Position;
const Range = types.Range;
const TextEdit = types.TextEdit;
const SchemaObject = schema_mod.SchemaObject;
const SchemaValue = schema_mod.SchemaValue;
const JSONSchemaService = schema_service_mod.JSONSchemaService;
const ResolvedSchema = schema_service_mod.ResolvedSchema;
const CompletionsCollector = contrib_mod.CompletionsCollector;
const JSONWorkerContribution = contrib_mod.JSONWorkerContribution;

const TypesSet = struct {
    object: bool = false,
    array: bool = false,
    boolean: bool = false,
    null: bool = false,
    string: bool = false,
    number: bool = false,
    integer: bool = false,

    fn mark(self: *TypesSet, name: []const u8) void {
        if (std.mem.eql(u8, name, "object")) {
            self.object = true;
        } else if (std.mem.eql(u8, name, "array")) {
            self.array = true;
        } else if (std.mem.eql(u8, name, "boolean")) {
            self.boolean = true;
        } else if (std.mem.eql(u8, name, "null")) {
            self.null = true;
        } else if (std.mem.eql(u8, name, "string")) {
            self.string = true;
        } else if (std.mem.eql(u8, name, "number")) {
            self.number = true;
        } else if (std.mem.eql(u8, name, "integer")) {
            self.integer = true;
        }
    }
};

const CollectorState = struct {
    allocator: Allocator,
    overwrite_range: Range,
    is_incomplete: bool = false,
    items: std.ArrayListUnmanaged(CompletionItem) = .empty,
    /// Maps label -> index into `items`, or `SENTINEL` for already-present object properties.
    proposed: std.StringHashMapUnmanaged(usize) = .empty,
    /// Owned keys stored in `proposed` (only for sentinels; item labels are owned by `items`).
    sentinel_keys: std.ArrayListUnmanaged([]u8) = .empty,

    const SENTINEL: usize = std.math.maxInt(usize);

    fn deinit(self: *CollectorState) void {
        for (self.items.items) |*item| item.deinit(self.allocator);
        self.items.deinit(self.allocator);
        self.proposed.deinit(self.allocator);
        for (self.sentinel_keys.items) |k| self.allocator.free(k);
        self.sentinel_keys.deinit(self.allocator);
    }

    fn deinitKeepItems(self: *CollectorState) void {
        self.proposed.deinit(self.allocator);
        for (self.sentinel_keys.items) |k| self.allocator.free(k);
        self.sentinel_keys.deinit(self.allocator);
    }

    fn markExistingProperty(self: *CollectorState, key: []const u8) Allocator.Error!void {
        if (self.proposed.contains(key)) return;
        const copy = try self.allocator.dupe(u8, key);
        errdefer self.allocator.free(copy);
        try self.sentinel_keys.append(self.allocator, copy);
        try self.proposed.put(self.allocator, copy, SENTINEL);
    }

    fn interface(self: *CollectorState) CompletionsCollector {
        return .{
            .context = self,
            .addFn = addFn,
            .errorFn = errorFn,
            .setAsIncompleteFn = setAsIncompleteFn,
            .getNumberOfProposalsFn = getNumberOfProposalsFn,
        };
    }

    fn addFn(ctx: *anyopaque, suggestion_in: CompletionItem) Allocator.Error!void {
        const self: *CollectorState = @ptrCast(@alignCast(ctx));
        var suggestion = suggestion_in;
        errdefer suggestion.deinit(self.allocator);

        if (self.proposed.get(suggestion.label)) |existing_idx| {
            if (existing_idx != SENTINEL) {
                const existing = &self.items.items[existing_idx];
                if (existing.documentation == null and suggestion.documentation != null) {
                    existing.documentation = suggestion.documentation;
                    suggestion.documentation = null;
                }
                if (existing.detail == null and suggestion.detail != null) {
                    existing.detail = suggestion.detail;
                    suggestion.detail = null;
                }
                if (existing.label_details == null and suggestion.label_details != null) {
                    existing.label_details = suggestion.label_details;
                    suggestion.label_details = null;
                }
            }
            suggestion.deinit(self.allocator);
            return;
        }

        // Fast path: keep `suggestion.label` in place when it has no `\n` and fits <= 60 bytes.
        const has_nl = std.mem.indexOfScalar(u8, suggestion.label, '\n') != null;
        if (has_nl or suggestion.label.len > 60) {
            var label: []u8 = if (has_nl)
                try replaceNewlinesWithReturnArrow(self.allocator, suggestion.label)
            else
                try self.allocator.dupe(u8, suggestion.label);
            errdefer self.allocator.free(label);

            if (label.len > 60) {
                const cut = utf8FloorBoundary(label, 57);
                const trimmed = std.mem.trim(u8, label[0..cut], " \t\r\n");
                const shortened = try std.mem.concat(self.allocator, u8, &.{ trimmed, "..." });
                if (!self.proposed.contains(shortened)) {
                    self.allocator.free(label);
                    label = shortened;
                } else {
                    self.allocator.free(shortened);
                }
            }

            self.allocator.free(suggestion.label);
            suggestion.label = label;
        }

        const insert_str = suggestion.insert_text orelse "";
        const edit_text = try self.allocator.dupe(u8, insert_str);
        if (suggestion.text_edit) |*old_te| old_te.deinit(self.allocator);
        suggestion.text_edit = TextEdit.replace(self.overwrite_range, edit_text);

        const idx = self.items.items.len;
        try self.items.append(self.allocator, suggestion);
        try self.proposed.put(self.allocator, self.items.items[idx].label, idx);
    }

    fn errorFn(_: *anyopaque, _: []const u8) void {}

    fn setAsIncompleteFn(ctx: *anyopaque) void {
        const self: *CollectorState = @ptrCast(@alignCast(ctx));
        self.is_incomplete = true;
    }

    fn getNumberOfProposalsFn(ctx: *anyopaque) usize {
        const self: *CollectorState = @ptrCast(@alignCast(ctx));
        return self.items.items.len;
    }
};

const UniqueItemsFilter = struct {
    inner: CompletionsCollector,
    allocator: Allocator,
    existing_values: *const std.StringHashMapUnmanaged(void),

    fn interface(self: *UniqueItemsFilter) CompletionsCollector {
        return .{
            .context = self,
            .addFn = addFn,
            .errorFn = errorFn,
            .setAsIncompleteFn = setAsIncompleteFn,
            .getNumberOfProposalsFn = getNumberOfProposalsFn,
        };
    }

    fn addFn(ctx: *anyopaque, suggestion_in: CompletionItem) Allocator.Error!void {
        const self: *UniqueItemsFilter = @ptrCast(@alignCast(ctx));
        var suggestion = suggestion_in;
        if (self.existing_values.contains(suggestion.label)) {
            suggestion.deinit(self.allocator);
            return;
        }
        return self.inner.add(suggestion);
    }

    fn errorFn(ctx: *anyopaque, msg: []const u8) void {
        const self: *UniqueItemsFilter = @ptrCast(@alignCast(ctx));
        self.inner.@"error"(msg);
    }

    fn setAsIncompleteFn(ctx: *anyopaque) void {
        const self: *UniqueItemsFilter = @ptrCast(@alignCast(ctx));
        self.inner.setAsIncomplete();
    }

    fn getNumberOfProposalsFn(ctx: *anyopaque) usize {
        const self: *UniqueItemsFilter = @ptrCast(@alignCast(ctx));
        return self.inner.getNumberOfProposals();
    }
};

pub const JSONCompletion = struct {
    schema_service: *JSONSchemaService,
    contributions: []const JSONWorkerContribution = &.{},
    client_capabilities: ClientCapabilities = .{},

    pub fn init(
        schema_service: *JSONSchemaService,
        contributions: []const JSONWorkerContribution,
        client_capabilities: ClientCapabilities,
    ) JSONCompletion {
        return .{
            .schema_service = schema_service,
            .contributions = contributions,
            .client_capabilities = client_capabilities,
        };
    }

    pub fn doResolve(self: *JSONCompletion, allocator: Allocator, item: *CompletionItem) Allocator.Error!void {
        var i = self.contributions.len;
        while (i > 0) {
            i -= 1;
            if (self.contributions[i].resolveCompletionFn) |f| {
                try f(self.contributions[i].context, allocator, item);
                return;
            }
        }
    }

    pub fn doComplete(
        self: *JSONCompletion,
        allocator: Allocator,
        document: *TextDocument,
        position: Position,
        doc: *const parser.JSONDocument,
    ) Allocator.Error!CompletionList {
        const text = document.getText();
        const offset = document.offsetAt(position);
        var node = doc.getNodeFromOffset(offset, true);

        if (try isInComment(allocator, document, if (node) |n| n.offset else 0, offset)) {
            return .{};
        }

        if (node) |n| {
            if (offset == n.offset + n.length and offset > 0 and offset <= text.len) {
                const ch = text[offset - 1];
                if ((n.type == .object and ch == '}') or (n.type == .array and ch == ']')) {
                    node = n.parent;
                }
            }
        }

        const current_word = getCurrentWord(document, offset);
        const overwrite_range = if (node != null and isPrimitiveNode(node.?))
            Range.create(document.positionAt(node.?.offset), document.positionAt(node.?.offset + node.?.length))
        else blk: {
            var overwrite_start = offset - current_word.len;
            if (overwrite_start > 0 and text[overwrite_start - 1] == '"') {
                overwrite_start -= 1;
            }
            break :blk Range.create(document.positionAt(overwrite_start), position);
        };

        var state = CollectorState{
            .allocator = allocator,
            .overwrite_range = overwrite_range,
        };
        errdefer state.deinit();
        const collector = state.interface();

        const resolved_schema = try self.schema_service.getSchemaForResource(document.uri, doc);

        var add_value = true;
        var current_key: []const u8 = "";
        var current_property: ?*const ASTNode = null;

        if (node) |n| {
            if (n.type == .string) {
                if (n.parent) |parent| {
                    if (parent.type == .property and parent.keyNode() == n) {
                        add_value = parent.valueNode() == null;
                        current_property = parent;
                        if (n.length >= 2 and n.offset + n.length <= text.len) {
                            current_key = text[n.offset + 1 .. n.offset + n.length - 1];
                        }
                        node = parent.parent;
                    }
                }
            }
        }

        // Proposals for properties
        if (node) |n| {
            if (n.type == .object) {
                if (n.offset == offset) {
                    state.deinitKeepItems();
                    return .{
                        .is_incomplete = state.is_incomplete,
                        .items = try state.items.toOwnedSlice(allocator),
                    };
                }
                for (n.properties()) |p| {
                    if (current_property == null or current_property.? != p) {
                        try state.markExistingProperty(p.keyNode().stringValue());
                    }
                }
                const separator_after: []const u8 = if (add_value)
                    try evaluateSeparatorAfter(allocator, document, document.offsetAt(overwrite_range.end))
                else
                    "";

                if (resolved_schema) |rs| {
                    try self.getPropertyCompletions(allocator, rs, doc, n, add_value, separator_after, collector);
                } else {
                    try self.getSchemaLessPropertyCompletions(allocator, doc, n, current_key, collector);
                }

                if (self.contributions.len > 0) {
                    const location = try parser.getNodePath(allocator, n);
                    defer freePath(allocator, location);
                    for (self.contributions) |c| {
                        if (c.collectPropertyCompletionsFn) |f| {
                            try f(c.context, document.uri, location, current_word, add_value, separator_after.len == 0, collector);
                        }
                    }
                }

                if (resolved_schema == null and current_word.len > 0 and (offset <= current_word.len or text[offset - current_word.len - 1] != '"')) {
                    try collector.add(.{
                        .kind = .Property,
                        .label = try getLabelForValue(allocator, .{ .string = current_word }),
                        .insert_text = try getInsertTextForProperty(allocator, current_word, null, false, separator_after),
                        .insert_text_format = .Snippet,
                    });
                    collector.setAsIncomplete();
                }
            }
        }

        // Proposals for values
        var types_set = TypesSet{};
        if (resolved_schema) |rs| {
            try self.getValueCompletions(allocator, rs, doc, node, offset, document, collector, &types_set);
        } else {
            try self.getSchemaLessValueCompletions(allocator, doc, node, offset, document, collector);
        }
        if (self.contributions.len > 0) {
            try self.getContributedValueCompletions(allocator, node, offset, document, collector);
        }

        if (collector.getNumberOfProposals() == 0) {
            var offset_for_separator = offset;
            if (node) |n| {
                if (isPrimitiveNode(n)) {
                    offset_for_separator = n.offset + n.length;
                }
            }
            const separator_after = try evaluateSeparatorAfter(allocator, document, offset_for_separator);
            try addFillerValueCompletions(allocator, types_set, separator_after, collector);
        }

        const items = try state.items.toOwnedSlice(allocator);
        state.deinitKeepItems();
        return .{
            .is_incomplete = state.is_incomplete,
            .items = items,
        };
    }

    fn getPropertyCompletions(
        self: *JSONCompletion,
        allocator: Allocator,
        resolved: *const ResolvedSchema,
        doc: *const parser.JSONDocument,
        node: *const ASTNode,
        add_value: bool,
        separator_after: []const u8,
        collector: CompletionsCollector,
    ) Allocator.Error!void {
        const matching = try doc.getMatchingSchemasWithCache(
            allocator,
            resolved.schema,
            node.offset,
            null,
            if (resolved.active_vocabularies) |*v| v else null,
            &self.schema_service.regex_cache,
        );
        defer allocator.free(matching);

        for (matching) |s| {
            if (s.node != node or s.inverted) continue;
            if (s.schema.getObject("properties")) |schema_props| {
                var it = schema_props.props.iterator();
                while (it.next()) |entry| {
                    const key = entry.key_ptr.*;
                    if (entry.value_ptr.* != .object) continue;
                    const prop_schema = entry.value_ptr.object;
                    if (prop_schema.getString("deprecationMessage") != null) continue;
                    if (prop_schema.getBool("doNotSuggest") == true) continue;

                    const insert_text = try getInsertTextForProperty(allocator, key, prop_schema, add_value, separator_after);
                    errdefer allocator.free(insert_text);
                    const label = try allocator.dupe(u8, key);
                    errdefer allocator.free(label);
                    const filter_text = try getFilterTextForValue(allocator, .{ .string = key });
                    errdefer allocator.free(filter_text);
                    var doc_markup = try self.docFromSchema(allocator, prop_schema);
                    errdefer if (doc_markup) |*d| d.deinit(allocator);
                    const detail = if (prop_schema.getString("completionDetail")) |cd| try allocator.dupe(u8, cd) else null;
                    errdefer if (detail) |d| allocator.free(d);
                    const sort_text = if (prop_schema.getString("suggestSortText")) |st| try allocator.dupe(u8, st) else null;
                    errdefer if (sort_text) |st| allocator.free(st);

                    var proposal = CompletionItem{
                        .kind = .Property,
                        .label = label,
                        .insert_text = insert_text,
                        .insert_text_format = .Snippet,
                        .filter_text = filter_text,
                        .documentation = doc_markup,
                        .detail = detail,
                        .sort_text = sort_text,
                    };
                    if (endsWithTriggerPlaceholder(insert_text, separator_after)) {
                        proposal.command = .{ .title = "Suggest", .command = "editor.action.triggerSuggest" };
                    }
                    try collector.add(proposal);
                }
            }

            if (s.schema.getObject("propertyNames")) |prop_names| {
                if (prop_names.getString("deprecationMessage") == null and prop_names.getBool("doNotSuggest") != true) {
                    if (prop_names.getArray("enum")) |enum_arr| {
                        const md_descs = prop_names.getArray("markdownEnumDescriptions");
                        const descs = prop_names.getArray("enumDescriptions");
                        const sort_texts = prop_names.getArray("enumSortTexts");
                        const details = prop_names.getArray("enumDetails");
                        for (enum_arr, 0..) |ev, i| {
                            if (ev != .string) continue;
                            var enum_doc: ?MarkupContent = null;
                            if (md_descs != null and i < md_descs.?.len and md_descs.?[i] == .string) {
                                enum_doc = try self.fromMarkup(allocator, md_descs.?[i].string);
                            } else if (descs != null and i < descs.?.len and descs.?[i] == .string) {
                                enum_doc = .{ .kind = .plaintext, .value = try allocator.dupe(u8, descs.?[i].string) };
                            }
                            const enum_sort = if (sort_texts != null and i < sort_texts.?.len and sort_texts.?[i] == .string) sort_texts.?[i].string else null;
                            const enum_detail = if (details != null and i < details.?.len and details.?[i] == .string) details.?[i].string else null;
                            try self.addPropertyNameCompletionItem(allocator, prop_names, ev.string, enum_doc, enum_detail, enum_sort, add_value, separator_after, collector);
                        }
                    }
                    if (prop_names.getArray("examples")) |examples| {
                        for (examples) |ex| {
                            if (ex != .string) continue;
                            try self.addPropertyNameCompletionItem(allocator, prop_names, ex.string, null, null, null, add_value, separator_after, collector);
                        }
                    }
                    if (prop_names.getString("const")) |cval| {
                        try self.addPropertyNameCompletionItem(
                            allocator,
                            prop_names,
                            cval,
                            null,
                            prop_names.getString("completionDetail"),
                            prop_names.getString("suggestSortText"),
                            add_value,
                            separator_after,
                            collector,
                        );
                    }
                }
            }
        }
    }

    fn addPropertyNameCompletionItem(
        self: *JSONCompletion,
        allocator: Allocator,
        schema_prop_names: *const SchemaObject,
        name: []const u8,
        explicit_doc: ?MarkupContent,
        detail_opt: ?[]const u8,
        sort_text_opt: ?[]const u8,
        add_value: bool,
        separator_after: []const u8,
        collector: CompletionsCollector,
    ) Allocator.Error!void {
        var doc_val = explicit_doc;
        errdefer if (doc_val) |*d| d.deinit(allocator);
        if (doc_val == null) {
            doc_val = try self.docFromSchema(allocator, schema_prop_names);
        }
        const label = try allocator.dupe(u8, name);
        errdefer allocator.free(label);
        const insert_text = try getInsertTextForProperty(allocator, name, null, add_value, separator_after);
        errdefer allocator.free(insert_text);
        const filter_text = try getFilterTextForValue(allocator, .{ .string = name });
        errdefer allocator.free(filter_text);
        const detail = if (detail_opt) |d| try allocator.dupe(u8, d) else null;
        errdefer if (detail) |d| allocator.free(d);
        const sort_text = if (sort_text_opt) |s| try allocator.dupe(u8, s) else null;
        errdefer if (sort_text) |s| allocator.free(s);

        var proposal = CompletionItem{
            .kind = .Property,
            .label = label,
            .insert_text = insert_text,
            .insert_text_format = .Snippet,
            .filter_text = filter_text,
            .documentation = doc_val,
            .detail = detail,
            .sort_text = sort_text,
        };
        if (endsWithTriggerPlaceholder(insert_text, separator_after)) {
            proposal.command = .{ .title = "Suggest", .command = "editor.action.triggerSuggest" };
        }
        try collector.add(proposal);
    }

    fn getSchemaLessPropertyCompletions(
        self: *JSONCompletion,
        allocator: Allocator,
        doc: *const parser.JSONDocument,
        node: *const ASTNode,
        _: []const u8,
        collector: CompletionsCollector,
    ) Allocator.Error!void {
        _ = self;
        const SimilarCtx = struct {
            allocator: Allocator,
            collector: CompletionsCollector,
            parent_node: *const ASTNode,
            parent_key: []const u8,
            oom: bool = false,

            fn collectForObj(ctx: *@This(), obj: *const ASTNode) void {
                for (obj.properties()) |p| {
                    const key = p.keyNode().stringValue();
                    const label = ctx.allocator.dupe(u8, key) catch {
                        ctx.oom = true;
                        return;
                    };
                    const insert_text = getInsertTextForValue(ctx.allocator, .{ .string = key }, "") catch {
                        ctx.allocator.free(label);
                        ctx.oom = true;
                        return;
                    };
                    const filter_text = getFilterTextForValue(ctx.allocator, .{ .string = key }) catch {
                        ctx.allocator.free(label);
                        ctx.allocator.free(insert_text);
                        ctx.oom = true;
                        return;
                    };
                    ctx.collector.add(.{
                        .kind = .Property,
                        .label = label,
                        .insert_text = insert_text,
                        .insert_text_format = .Snippet,
                        .filter_text = filter_text,
                    }) catch {
                        ctx.oom = true;
                        return;
                    };
                }
            }

            fn visit(raw: *anyopaque, n: *const ASTNode) bool {
                const ctx: *@This() = @ptrCast(@alignCast(raw));
                if (ctx.oom) return false;
                if (n.type == .property and n != ctx.parent_node and std.mem.eql(u8, n.keyNode().stringValue(), ctx.parent_key)) {
                    if (n.valueNode()) |vn| {
                        if (vn.type == .object) ctx.collectForObj(vn);
                    }
                }
                return !ctx.oom;
            }
        };

        if (node.parent) |parent| {
            if (parent.type == .property) {
                var ctx = SimilarCtx{
                    .allocator = allocator,
                    .collector = collector,
                    .parent_node = parent,
                    .parent_key = parent.keyNode().stringValue(),
                };
                doc.visit(&ctx, SimilarCtx.visit);
                if (ctx.oom) return error.OutOfMemory;
            } else if (parent.type == .array) {
                var ctx = SimilarCtx{
                    .allocator = allocator,
                    .collector = collector,
                    .parent_node = parent,
                    .parent_key = "",
                };
                for (parent.items()) |item| {
                    if (item.type == .object and item != node) {
                        ctx.collectForObj(item);
                        if (ctx.oom) return error.OutOfMemory;
                    }
                }
            }
        } else if (node.type == .object) {
            const label = try allocator.dupe(u8, "$schema");
            errdefer allocator.free(label);
            const insert_text = try getInsertTextForProperty(allocator, "$schema", null, true, "");
            errdefer allocator.free(insert_text);
            const filter_text = try getFilterTextForValue(allocator, .{ .string = "$schema" });
            errdefer allocator.free(filter_text);
            try collector.add(.{
                .kind = .Property,
                .label = label,
                .insert_text = insert_text,
                .insert_text_format = .Snippet,
                .filter_text = filter_text,
            });
        }
    }

    fn getSchemaLessValueCompletions(
        self: *JSONCompletion,
        allocator: Allocator,
        doc: *const parser.JSONDocument,
        node_in: ?*const ASTNode,
        offset: usize,
        document: *TextDocument,
        collector: CompletionsCollector,
    ) Allocator.Error!void {
        var offset_for_separator = offset;
        var node = node_in;
        if (node) |n| {
            if (isPrimitiveNode(n)) {
                offset_for_separator = n.offset + n.length;
                node = n.parent;
            }
        }

        if (node == null) {
            var empty_obj = SchemaObject{};
            try collector.add(.{
                .kind = getSuggestionKind(.{ .string = "object" }),
                .label = try allocator.dupe(u8, "Empty object"),
                .insert_text = try getInsertTextForValue(allocator, .{ .object = &empty_obj }, ""),
                .insert_text_format = .Snippet,
            });
            try collector.add(.{
                .kind = getSuggestionKind(.{ .string = "array" }),
                .label = try allocator.dupe(u8, "Empty array"),
                .insert_text = try getInsertTextForValue(allocator, .{ .array = .empty }, ""),
                .insert_text_format = .Snippet,
            });
            return;
        }

        const n = node.?;
        const separator_after = try evaluateSeparatorAfter(allocator, document, offset_for_separator);

        const ValCtx = struct {
            allocator: Allocator,
            document: *TextDocument,
            offset: usize,
            separator_after: []const u8,
            collector: CompletionsCollector,
            parent_key: []const u8,
            expect_array: bool,
            oom: bool = false,

            fn collectValue(ctx: *@This(), value: *const ASTNode) void {
                if (value.parent) |vp| {
                    if (!parser.contains(vp, ctx.offset, true)) {
                        const label = getLabelTextForMatchingNode(ctx.allocator, value, ctx.document) catch {
                            ctx.oom = true;
                            return;
                        };
                        const insert_text = getInsertTextForMatchingNode(ctx.allocator, value, ctx.document, ctx.separator_after) catch {
                            ctx.allocator.free(label);
                            ctx.oom = true;
                            return;
                        };
                        ctx.collector.add(.{
                            .kind = getSuggestionKindForAst(value.type),
                            .label = label,
                            .insert_text = insert_text,
                            .insert_text_format = .Snippet,
                        }) catch {
                            ctx.oom = true;
                            return;
                        };
                    }
                }
                if (value.type == .boolean) {
                    addBooleanValueCompletion(ctx.allocator, !value.boolValue(), ctx.separator_after, ctx.collector) catch {
                        ctx.oom = true;
                    };
                }
            }

            fn visit(raw: *anyopaque, cur: *const ASTNode) bool {
                const ctx: *@This() = @ptrCast(@alignCast(raw));
                if (ctx.oom) return false;
                if (cur.type == .property and std.mem.eql(u8, cur.keyNode().stringValue(), ctx.parent_key)) {
                    if (cur.valueNode()) |vn| {
                        if (ctx.expect_array) {
                            if (vn.type == .array) {
                                for (vn.items()) |item| {
                                    ctx.collectValue(item);
                                    if (ctx.oom) return false;
                                }
                            }
                        } else {
                            ctx.collectValue(vn);
                        }
                    }
                }
                return !ctx.oom;
            }
        };

        if (n.type == .property) {
            if (offset > (n.colonOffset() orelse 0)) {
                if (n.valueNode()) |vn| {
                    if (offset > vn.offset + vn.length or vn.type == .object or vn.type == .array) return;
                }
                const parent_key = n.keyNode().stringValue();
                var ctx = ValCtx{
                    .allocator = allocator,
                    .document = document,
                    .offset = offset,
                    .separator_after = separator_after,
                    .collector = collector,
                    .parent_key = parent_key,
                    .expect_array = false,
                };
                doc.visit(&ctx, ValCtx.visit);
                if (ctx.oom) return error.OutOfMemory;

                if (std.mem.eql(u8, parent_key, "$schema") and n.parent != null and n.parent.?.parent == null) {
                    try self.addDollarSchemaCompletions(allocator, separator_after, collector);
                }
            }
        }
        if (n.type == .array) {
            if (n.parent != null and n.parent.?.type == .property) {
                var ctx = ValCtx{
                    .allocator = allocator,
                    .document = document,
                    .offset = offset,
                    .separator_after = separator_after,
                    .collector = collector,
                    .parent_key = n.parent.?.keyNode().stringValue(),
                    .expect_array = true,
                };
                doc.visit(&ctx, ValCtx.visit);
                if (ctx.oom) return error.OutOfMemory;
            } else {
                var ctx = ValCtx{
                    .allocator = allocator,
                    .document = document,
                    .offset = offset,
                    .separator_after = separator_after,
                    .collector = collector,
                    .parent_key = "",
                    .expect_array = false,
                };
                for (n.items()) |item| {
                    ctx.collectValue(item);
                    if (ctx.oom) return error.OutOfMemory;
                }
            }
        }
    }

    fn getValueCompletions(
        self: *JSONCompletion,
        allocator: Allocator,
        resolved: *const ResolvedSchema,
        doc: *const parser.JSONDocument,
        node_in: ?*const ASTNode,
        offset: usize,
        document: *TextDocument,
        collector: CompletionsCollector,
        types_set: *TypesSet,
    ) Allocator.Error!void {
        var offset_for_separator = offset;
        var parent_key: ?[]const u8 = null;
        var value_node: ?*const ASTNode = null;
        var node = node_in;

        if (node) |n| {
            if (isPrimitiveNode(n)) {
                offset_for_separator = n.offset + n.length;
                value_node = n;
                node = n.parent;
            }
        }

        if (node == null) {
            try self.addSchemaValueCompletions(allocator, .{ .object = resolved.schema }, "", collector, types_set);
            return;
        }

        if (node.?.type == .property and offset > (node.?.colonOffset() orelse 0)) {
            if (node.?.valueNode()) |vn| {
                if (offset > vn.offset + vn.length) return;
            }
            parent_key = node.?.keyNode().stringValue();
            node = node.?.parent;
        }

        if (node) |n| {
            if (parent_key != null or n.type == .array) {
                const separator_after = try evaluateSeparatorAfter(allocator, document, offset_for_separator);
                const matching = try doc.getMatchingSchemasWithCache(
                    allocator,
                    resolved.schema,
                    n.offset,
                    value_node,
                    if (resolved.active_vocabularies) |*v| v else null,
                    &self.schema_service.regex_cache,
                );
                defer allocator.free(matching);

                for (matching) |s| {
                    if (s.node != n or s.inverted) continue;
                    if (n.type == .array) {
                        if (s.schema.get("items")) |items_val| {
                            var existing_values: std.StringHashMapUnmanaged(void) = .empty;
                            defer {
                                var it = existing_values.keyIterator();
                                while (it.next()) |k| allocator.free(k.*);
                                existing_values.deinit(allocator);
                            }
                            var unique_filter = UniqueItemsFilter{
                                .inner = collector,
                                .allocator = allocator,
                                .existing_values = &existing_values,
                            };
                            var c = collector;
                            if (s.schema.getBool("uniqueItems") == true) {
                                for (n.items()) |child| {
                                    if (child.type != .array and child.type != .object) {
                                        var jv = try parser.getNodeValue(allocator, child);
                                        defer jv.deinit(allocator);
                                        const lbl = try jsonc.stringifyJsonValue(allocator, jv);
                                        if (existing_values.contains(lbl)) {
                                            allocator.free(lbl);
                                        } else {
                                            try existing_values.put(allocator, lbl, {});
                                        }
                                    }
                                }
                                c = unique_filter.interface();
                            }
                            switch (items_val) {
                                .array => |arr| {
                                    const idx = try findItemAtOffset(allocator, n, document, offset);
                                    if (idx < arr.items.len) {
                                        try self.addSchemaValueCompletions(allocator, arr.items[idx], separator_after, c, types_set);
                                    }
                                },
                                else => try self.addSchemaValueCompletions(allocator, items_val, separator_after, c, types_set),
                            }
                        }
                    }
                    if (parent_key) |pk| {
                        var prop_matched = false;
                        if (s.schema.getObject("properties")) |props| {
                            if (props.get(pk)) |ps| {
                                prop_matched = true;
                                try self.addSchemaValueCompletions(allocator, ps, separator_after, collector, types_set);
                            }
                        }
                        if (!prop_matched) {
                            if (s.schema.getObject("patternProperties")) |pat_props| {
                                var it = pat_props.props.iterator();
                                while (it.next()) |entry| {
                                    if (self.schema_service.regex_cache.getExtended(entry.key_ptr.*)) |re| {
                                        if (re.testMatch(pk)) {
                                            prop_matched = true;
                                            try self.addSchemaValueCompletions(allocator, entry.value_ptr.*, separator_after, collector, types_set);
                                        }
                                    }
                                }
                            }
                        }
                        if (!prop_matched) {
                            if (s.schema.get("additionalProperties")) |add_ps| {
                                try self.addSchemaValueCompletions(allocator, add_ps, separator_after, collector, types_set);
                            }
                        }
                    }
                }
                if (parent_key != null and std.mem.eql(u8, parent_key.?, "$schema") and n.parent == null) {
                    try self.addDollarSchemaCompletions(allocator, separator_after, collector);
                }
                if (types_set.boolean) {
                    try addBooleanValueCompletion(allocator, true, separator_after, collector);
                    try addBooleanValueCompletion(allocator, false, separator_after, collector);
                }
                if (types_set.null) {
                    try addNullValueCompletion(allocator, separator_after, collector);
                }
            }
        }
    }

    fn getContributedValueCompletions(
        self: *JSONCompletion,
        allocator: Allocator,
        node_in: ?*const ASTNode,
        offset: usize,
        document: *TextDocument,
        collector: CompletionsCollector,
    ) Allocator.Error!void {
        var node = node_in;
        if (node == null) {
            for (self.contributions) |c| {
                if (c.collectDefaultCompletionsFn) |f| {
                    try f(c.context, document.uri, collector);
                }
            }
            return;
        }
        if (isPrimitiveNode(node.?)) {
            node = node.?.parent;
        }
        if (node) |n| {
            if (n.type == .property and offset > (n.colonOffset() orelse 0)) {
                const parent_key = n.keyNode().stringValue();
                const vn = n.valueNode();
                if ((vn == null or offset <= vn.?.offset + vn.?.length) and n.parent != null) {
                    const location = try parser.getNodePath(allocator, n.parent.?);
                    defer freePath(allocator, location);
                    for (self.contributions) |c| {
                        if (c.collectValueCompletionsFn) |f| {
                            try f(c.context, document.uri, location, parent_key, collector);
                        }
                    }
                }
            }
        }
    }

    fn addSchemaValueCompletions(
        self: *JSONCompletion,
        allocator: Allocator,
        schema_val: SchemaValue,
        separator_after: []const u8,
        collector: CompletionsCollector,
        types_set: *TypesSet,
    ) Allocator.Error!void {
        if (schema_val != .object) return;
        const s = schema_val.object;
        try self.addEnumValueCompletions(allocator, s, separator_after, collector);
        try self.addDefaultValueCompletions(allocator, s, separator_after, collector, 0);
        collectTypes(s, types_set);
        if (s.getArray("allOf")) |arr| {
            for (arr) |sub| try self.addSchemaValueCompletions(allocator, sub, separator_after, collector, types_set);
        }
        if (s.getArray("anyOf")) |arr| {
            for (arr) |sub| try self.addSchemaValueCompletions(allocator, sub, separator_after, collector, types_set);
        }
        if (s.getArray("oneOf")) |arr| {
            for (arr) |sub| try self.addSchemaValueCompletions(allocator, sub, separator_after, collector, types_set);
        }
    }

    fn addDefaultValueCompletions(
        self: *JSONCompletion,
        allocator: Allocator,
        s: *const SchemaObject,
        separator_after: []const u8,
        collector: CompletionsCollector,
        array_depth: usize,
    ) Allocator.Error!void {
        var has_proposals = false;
        var wrap_arena = std.heap.ArenaAllocator.init(allocator);
        defer wrap_arena.deinit();
        const wa = wrap_arena.allocator();

        if (s.get("default")) |def_val| {
            var schema_type = s.get("type");
            var val = def_val;
            for (0..array_depth) |_| {
                var list: std.ArrayListUnmanaged(SchemaValue) = .empty;
                try list.append(wa, val);
                val = .{ .array = list };
                schema_type = .{ .string = "array" };
            }
            const label = try getLabelForValue(allocator, val);
            errdefer allocator.free(label);
            const insert_text = try getInsertTextForValue(allocator, val, separator_after);
            errdefer allocator.free(insert_text);
            var item = CompletionItem{
                .kind = getSuggestionKind(schema_type),
                .label = label,
                .insert_text = insert_text,
                .insert_text_format = .Snippet,
            };
            if (self.client_capabilities.completion_label_details_support) {
                item.label_details = .{ .description = try allocator.dupe(u8, "Default value") };
            } else {
                item.detail = try allocator.dupe(u8, "Default value");
            }
            try collector.add(item);
            has_proposals = true;
        }

        if (s.getArray("examples")) |examples| {
            for (examples) |example| {
                var schema_type = s.get("type");
                var val = example;
                for (0..array_depth) |_| {
                    var list: std.ArrayListUnmanaged(SchemaValue) = .empty;
                    try list.append(wa, val);
                    val = .{ .array = list };
                    schema_type = .{ .string = "array" };
                }
                const label = try getLabelForValue(allocator, val);
                errdefer allocator.free(label);
                const insert_text = try getInsertTextForValue(allocator, val, separator_after);
                errdefer allocator.free(insert_text);
                try collector.add(.{
                    .kind = getSuggestionKind(schema_type),
                    .label = label,
                    .insert_text = insert_text,
                    .insert_text_format = .Snippet,
                });
                has_proposals = true;
            }
        }

        if (s.getArray("defaultSnippets")) |snippets| {
            for (snippets) |snip_val| {
                if (snip_val != .object) continue;
                const snip = snip_val.object;
                var schema_type = s.get("type");
                var label_opt: ?[]u8 = if (snip.getString("label")) |l| try allocator.dupe(u8, l) else null;
                errdefer if (label_opt) |l| allocator.free(l);
                var insert_text: []u8 = undefined;
                var filter_text: []u8 = undefined;

                if (snip.get("body")) |body_val| {
                    var val = body_val;
                    for (0..array_depth) |_| {
                        var list: std.ArrayListUnmanaged(SchemaValue) = .empty;
                        try list.append(wa, val);
                        val = .{ .array = list };
                        schema_type = .{ .string = "array" };
                    }
                    insert_text = try getInsertTextForSnippetValue(allocator, val, separator_after);
                    errdefer allocator.free(insert_text);
                    filter_text = try getFilterTextForSnippetValue(allocator, val);
                    errdefer allocator.free(filter_text);
                    if (label_opt == null) {
                        label_opt = try getLabelForSnippetValue(allocator, val);
                    }
                } else if (snip.getString("bodyText")) |body_text| {
                    var prefix: std.ArrayListUnmanaged(u8) = .empty;
                    defer prefix.deinit(allocator);
                    var suffix: std.ArrayListUnmanaged(u8) = .empty;
                    defer suffix.deinit(allocator);
                    var indent: std.ArrayListUnmanaged(u8) = .empty;
                    defer indent.deinit(allocator);

                    for (0..array_depth) |_| {
                        try prefix.appendSlice(allocator, indent.items);
                        try prefix.appendSlice(allocator, "[\n");
                        try suffix.append(allocator, '\n');
                        try suffix.appendSlice(allocator, indent.items);
                        try suffix.append(allocator, ']');
                        try indent.append(allocator, '\t');
                        schema_type = .{ .string = "array" };
                    }
                    var joined: std.ArrayListUnmanaged(u8) = .empty;
                    errdefer joined.deinit(allocator);
                    try joined.appendSlice(allocator, prefix.items);
                    try joined.appendSlice(allocator, indent.items);
                    var lines = std.mem.splitScalar(u8, body_text, '\n');
                    var first = true;
                    while (lines.next()) |line| {
                        if (!first) {
                            try joined.append(allocator, '\n');
                            try joined.appendSlice(allocator, indent.items);
                        }
                        first = false;
                        try joined.appendSlice(allocator, line);
                    }
                    try joined.appendSlice(allocator, suffix.items);
                    try joined.appendSlice(allocator, separator_after);
                    insert_text = try joined.toOwnedSlice(allocator);
                    errdefer allocator.free(insert_text);
                    if (label_opt == null) {
                        label_opt = try allocator.dupe(u8, insert_text);
                    }
                    filter_text = try stripNewlines(allocator, insert_text);
                    errdefer allocator.free(filter_text);
                } else {
                    if (label_opt) |l| allocator.free(l);
                    continue;
                }

                var doc_markup = try self.docFromSchema(allocator, snip);
                errdefer if (doc_markup) |*d| d.deinit(allocator);

                try collector.add(.{
                    .kind = getSuggestionKind(schema_type),
                    .label = label_opt.?,
                    .documentation = doc_markup,
                    .insert_text = insert_text,
                    .insert_text_format = .Snippet,
                    .filter_text = filter_text,
                });
                has_proposals = true;
            }
        }

        if (!has_proposals and array_depth < 5) {
            if (s.getObject("items")) |items_obj| {
                try self.addDefaultValueCompletions(allocator, items_obj, separator_after, collector, array_depth + 1);
            }
        }
    }

    fn addEnumValueCompletions(
        self: *JSONCompletion,
        allocator: Allocator,
        s: *const SchemaObject,
        separator_after: []const u8,
        collector: CompletionsCollector,
    ) Allocator.Error!void {
        if (s.get("const")) |cval| {
            const label = try getLabelForValue(allocator, cval);
            errdefer allocator.free(label);
            const insert_text = try getInsertTextForValue(allocator, cval, separator_after);
            errdefer allocator.free(insert_text);
            var doc_markup = try self.docFromSchema(allocator, s);
            errdefer if (doc_markup) |*d| d.deinit(allocator);
            try collector.add(.{
                .kind = getSuggestionKind(s.get("type")),
                .label = label,
                .insert_text = insert_text,
                .insert_text_format = .Snippet,
                .documentation = doc_markup,
            });
        }

        if (s.getArray("enum")) |enum_arr| {
            const md_descs = s.getArray("markdownEnumDescriptions");
            const descs = s.getArray("enumDescriptions");
            const sort_texts = s.getArray("enumSortTexts");
            const details = s.getArray("enumDetails");

            for (enum_arr, 0..) |enm, i| {
                var doc_markup: ?MarkupContent = null;
                if (md_descs != null and i < md_descs.?.len and md_descs.?[i] == .string and self.client_capabilities.completion_documentation_markdown) {
                    doc_markup = try self.fromMarkup(allocator, md_descs.?[i].string);
                } else if (descs != null and i < descs.?.len and descs.?[i] == .string) {
                    doc_markup = .{ .kind = .plaintext, .value = try allocator.dupe(u8, descs.?[i].string) };
                } else {
                    doc_markup = try self.docFromSchema(allocator, s);
                }
                errdefer if (doc_markup) |*d| d.deinit(allocator);

                const label = try getLabelForValue(allocator, enm);
                errdefer allocator.free(label);
                const insert_text = try getInsertTextForValue(allocator, enm, separator_after);
                errdefer allocator.free(insert_text);
                const sort_text = if (sort_texts != null and i < sort_texts.?.len and sort_texts.?[i] == .string)
                    try allocator.dupe(u8, sort_texts.?[i].string)
                else
                    null;
                errdefer if (sort_text) |st| allocator.free(st);
                const detail = if (details != null and i < details.?.len and details.?[i] == .string)
                    try allocator.dupe(u8, details.?[i].string)
                else
                    null;
                errdefer if (detail) |d| allocator.free(d);

                try collector.add(.{
                    .kind = getSuggestionKind(s.get("type")),
                    .label = label,
                    .insert_text = insert_text,
                    .insert_text_format = .Snippet,
                    .sort_text = sort_text,
                    .detail = detail,
                    .documentation = doc_markup,
                });
            }
        }
    }

    fn addDollarSchemaCompletions(
        self: *JSONCompletion,
        allocator: Allocator,
        separator_after: []const u8,
        collector: CompletionsCollector,
    ) Allocator.Error!void {
        const filter_fn = struct {
            fn f(scheme: []const u8) bool {
                return std.mem.eql(u8, scheme, "http") or std.mem.eql(u8, scheme, "https");
            }
        }.f;
        const schema_ids = try self.schema_service.getRegisteredSchemaIds(allocator, filter_fn);
        defer {
            for (schema_ids) |id| allocator.free(id);
            allocator.free(schema_ids);
        }
        for (schema_ids) |raw_id| {
            var id_owned: ?[]u8 = null;
            defer if (id_owned) |o| allocator.free(o);
            const schema_id: []const u8 = if (std.mem.startsWith(u8, raw_id, "https://json-schema.org/draft-")) blk: {
                id_owned = try std.mem.concat(allocator, u8, &.{ raw_id, "#" });
                break :blk id_owned.?;
            } else raw_id;

            const label = try getLabelForValue(allocator, .{ .string = schema_id });
            errdefer allocator.free(label);
            const filter_text = try getFilterTextForValue(allocator, .{ .string = schema_id });
            errdefer allocator.free(filter_text);
            const insert_text = try getInsertTextForValue(allocator, .{ .string = schema_id }, separator_after);
            errdefer allocator.free(insert_text);

            try collector.add(.{
                .kind = .Module,
                .label = label,
                .filter_text = filter_text,
                .insert_text = insert_text,
                .insert_text_format = .Snippet,
            });
        }
    }

    fn fromMarkup(self: *const JSONCompletion, allocator: Allocator, markup: []const u8) Allocator.Error!?MarkupContent {
        if (markup.len > 0 and self.client_capabilities.completion_documentation_markdown) {
            return .{
                .kind = .markdown,
                .value = try allocator.dupe(u8, markup),
            };
        }
        return null;
    }

    fn docFromSchema(self: *const JSONCompletion, allocator: Allocator, s: *const SchemaObject) Allocator.Error!?MarkupContent {
        if (s.getString("markdownDescription")) |md| {
            if (try self.fromMarkup(allocator, md)) |m| return m;
        }
        if (s.getString("description")) |desc| {
            if (desc.len > 0) {
                return .{
                    .kind = .plaintext,
                    .value = try allocator.dupe(u8, desc),
                };
            }
        }
        return null;
    }
};

fn collectTypes(s: *const SchemaObject, types_set: *TypesSet) void {
    if (s.getArray("enum") != null or s.has("const")) return;
    if (s.get("type")) |t| {
        switch (t) {
            .array => |arr| {
                for (arr.items) |item| {
                    if (item == .string) types_set.mark(item.string);
                }
            },
            .string => |str| types_set.mark(str),
            else => {},
        }
    }
}

fn addFillerValueCompletions(allocator: Allocator, types_set: TypesSet, separator_after: []const u8, collector: CompletionsCollector) Allocator.Error!void {
    if (types_set.object) {
        var empty_obj = SchemaObject{};
        const label = try allocator.dupe(u8, "{}");
        errdefer allocator.free(label);
        const insert_text = try getInsertTextForGuessedValue(allocator, .{ .object = &empty_obj }, separator_after);
        errdefer allocator.free(insert_text);
        const detail = try allocator.dupe(u8, "New object");
        errdefer allocator.free(detail);
        try collector.add(.{
            .kind = getSuggestionKind(.{ .string = "object" }),
            .label = label,
            .insert_text = insert_text,
            .insert_text_format = .Snippet,
            .detail = detail,
        });
    }
    if (types_set.array) {
        const label = try allocator.dupe(u8, "[]");
        errdefer allocator.free(label);
        const insert_text = try getInsertTextForGuessedValue(allocator, .{ .array = .empty }, separator_after);
        errdefer allocator.free(insert_text);
        const detail = try allocator.dupe(u8, "New array");
        errdefer allocator.free(detail);
        try collector.add(.{
            .kind = getSuggestionKind(.{ .string = "array" }),
            .label = label,
            .insert_text = insert_text,
            .insert_text_format = .Snippet,
            .detail = detail,
        });
    }
}

fn addBooleanValueCompletion(allocator: Allocator, value: bool, separator_after: []const u8, collector: CompletionsCollector) Allocator.Error!void {
    const label = try allocator.dupe(u8, if (value) "true" else "false");
    errdefer allocator.free(label);
    const insert_text = try getInsertTextForValue(allocator, .{ .bool = value }, separator_after);
    errdefer allocator.free(insert_text);
    try collector.add(.{
        .kind = getSuggestionKind(.{ .string = "boolean" }),
        .label = label,
        .insert_text = insert_text,
        .insert_text_format = .Snippet,
    });
}

fn addNullValueCompletion(allocator: Allocator, separator_after: []const u8, collector: CompletionsCollector) Allocator.Error!void {
    const label = try allocator.dupe(u8, "null");
    errdefer allocator.free(label);
    const insert_text = try std.mem.concat(allocator, u8, &.{ "null", separator_after });
    errdefer allocator.free(insert_text);
    try collector.add(.{
        .kind = getSuggestionKind(.{ .string = "null" }),
        .label = label,
        .insert_text = insert_text,
        .insert_text_format = .Snippet,
    });
}

fn getLabelForValue(allocator: Allocator, value: SchemaValue) Allocator.Error![]u8 {
    return schema_mod.stringifySchemaValue(allocator, value);
}

fn isPlainJsonKey(s: []const u8) bool {
    for (s) |ch| {
        if (ch < 0x20 or ch == '"' or ch == '\\') return false;
    }
    return true;
}

fn isPlainSnippetText(s: []const u8) bool {
    for (s) |ch| {
        if (ch == '\\' or ch == '$' or ch == '}') return false;
    }
    return true;
}

fn getFilterTextForValue(allocator: Allocator, value: SchemaValue) Allocator.Error![]u8 {
    if (value == .string and isPlainJsonKey(value.string)) {
        const s = value.string;
        const out = try allocator.alloc(u8, s.len + 2);
        out[0] = '"';
        @memcpy(out[1 .. 1 + s.len], s);
        out[1 + s.len] = '"';
        return out;
    }
    return schema_mod.stringifySchemaValue(allocator, value);
}

fn stripSnippetPlaceholders(allocator: Allocator, input: []const u8) Allocator.Error![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(allocator);
    var i: usize = 0;
    while (i < input.len) {
        if (input[i] == '$' and i + 1 < input.len) {
            if (input[i + 1] == '{') {
                // Match `${\d+:([^}]+)}`
                var j = i + 2;
                const d_start = j;
                while (j < input.len and std.ascii.isDigit(input[j])) : (j += 1) {}
                if (j > d_start and j < input.len and input[j] == ':') {
                    const text_start = j + 1;
                    if (std.mem.indexOfScalarPos(u8, input, text_start, '}')) |close| {
                        if (close > text_start) {
                            try out.appendSlice(allocator, input[text_start..close]);
                            i = close + 1;
                            continue;
                        }
                    }
                }
            } else if (std.ascii.isDigit(input[i + 1])) {
                // Match `$\d+`
                var j = i + 1;
                while (j < input.len and std.ascii.isDigit(input[j])) : (j += 1) {}
                i = j;
                continue;
            }
        }
        try out.append(allocator, input[i]);
        i += 1;
    }
    return out.toOwnedSlice(allocator);
}

fn getFilterTextForSnippetValue(allocator: Allocator, value: SchemaValue) Allocator.Error![]u8 {
    const raw = try schema_mod.stringifySchemaValue(allocator, value);
    defer allocator.free(raw);
    return stripSnippetPlaceholders(allocator, raw);
}

fn getLabelForSnippetValue(allocator: Allocator, value: SchemaValue) Allocator.Error![]u8 {
    const raw = try schema_mod.stringifySchemaValue(allocator, value);
    defer allocator.free(raw);
    return stripSnippetPlaceholders(allocator, raw);
}

fn getInsertTextForPlainText(allocator: Allocator, text: []const u8) Allocator.Error![]u8 {
    if (isPlainSnippetText(text)) return allocator.dupe(u8, text);
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.ensureTotalCapacity(allocator, text.len + 4);
    for (text) |ch| {
        if (ch == '\\' or ch == '$' or ch == '}') {
            try out.append(allocator, '\\');
        }
        try out.append(allocator, ch);
    }
    return out.toOwnedSlice(allocator);
}

fn getInsertTextForValue(allocator: Allocator, value: SchemaValue, separator_after: []const u8) Allocator.Error![]u8 {
    if (value == .string and isPlainJsonKey(value.string) and isPlainSnippetText(value.string) and isPlainSnippetText(separator_after)) {
        const s = value.string;
        const out = try allocator.alloc(u8, s.len + 2 + separator_after.len);
        out[0] = '"';
        @memcpy(out[1 .. 1 + s.len], s);
        out[1 + s.len] = '"';
        if (separator_after.len > 0) @memcpy(out[2 + s.len ..], separator_after);
        return out;
    }
    const text = try json_util.stringifyObject(allocator, value, "", .{
        .stringifyFn = json_util.defaultLiteralStringifier,
    });
    defer allocator.free(text);
    if (std.mem.eql(u8, text, "{}")) {
        return std.mem.concat(allocator, u8, &.{ "{$1}", separator_after });
    }
    if (std.mem.eql(u8, text, "[]")) {
        return std.mem.concat(allocator, u8, &.{ "[$1]", separator_after });
    }
    if (separator_after.len == 0) {
        return getInsertTextForPlainText(allocator, text);
    }
    const combined = try std.mem.concat(allocator, u8, &.{ text, separator_after });
    defer allocator.free(combined);
    return getInsertTextForPlainText(allocator, combined);
}

fn snippetLiteralReplacer(_: ?*anyopaque, allocator: Allocator, value: SchemaValue) Allocator.Error![]u8 {
    if (value == .string and value.string.len > 0 and value.string[0] == '^') {
        return allocator.dupe(u8, value.string[1..]);
    }
    return schema_mod.stringifySchemaValue(allocator, value);
}

fn getInsertTextForSnippetValue(allocator: Allocator, value: SchemaValue, separator_after: []const u8) Allocator.Error![]u8 {
    const body = try json_util.stringifyObject(allocator, value, "", .{
        .stringifyFn = snippetLiteralReplacer,
    });
    defer allocator.free(body);
    return std.mem.concat(allocator, u8, &.{ body, separator_after });
}

fn getInsertTextForGuessedValue(allocator: Allocator, value: SchemaValue, separator_after: []const u8) Allocator.Error![]u8 {
    return switch (value) {
        .null => std.mem.concat(allocator, u8, &.{ "${1:null}", separator_after }),
        .object, .array => getInsertTextForValue(allocator, value, separator_after),
        .string => |s| blk: {
            const quoted = try schema_mod.stringifySchemaValue(allocator, .{ .string = s });
            defer allocator.free(quoted);
            const inner = if (quoted.len >= 2) quoted[1 .. quoted.len - 1] else quoted;
            const escaped = try getInsertTextForPlainText(allocator, inner);
            defer allocator.free(escaped);
            break :blk std.mem.concat(allocator, u8, &.{ "\"${1:", escaped, "}\"", separator_after });
        },
        .number, .bool => blk: {
            const lit = try schema_mod.stringifySchemaValue(allocator, value);
            defer allocator.free(lit);
            break :blk std.mem.concat(allocator, u8, &.{ "${1:", lit, "}", separator_after });
        },
    };
}

fn getSuggestionKind(schema_type: ?SchemaValue) CompletionItemKind {
    const tv = schema_type orelse return .Value;
    const type_str: ?[]const u8 = switch (tv) {
        .array => |arr| if (arr.items.len > 0 and arr.items[0] == .string) arr.items[0].string else null,
        .string => |s| s,
        else => null,
    };
    const ts = type_str orelse return .Value;
    if (std.mem.eql(u8, ts, "object")) return .Module;
    if (std.mem.eql(u8, ts, "property")) return .Property;
    return .Value;
}

fn getSuggestionKindForAst(t: types.ASTNodeType) CompletionItemKind {
    return switch (t) {
        .object => .Module,
        .property => .Property,
        else => .Value,
    };
}

fn getLabelTextForMatchingNode(allocator: Allocator, node: *const ASTNode, document: *TextDocument) Allocator.Error![]u8 {
    return switch (node.type) {
        .array => allocator.dupe(u8, "[]"),
        .object => allocator.dupe(u8, "{}"),
        else => blk: {
            const text = document.getText();
            const end = @min(node.offset + node.length, text.len);
            const start = @min(node.offset, end);
            break :blk allocator.dupe(u8, text[start..end]);
        },
    };
}

fn getInsertTextForMatchingNode(allocator: Allocator, node: *const ASTNode, document: *TextDocument, separator_after: []const u8) Allocator.Error![]u8 {
    var empty_obj = SchemaObject{};
    return switch (node.type) {
        .array => getInsertTextForValue(allocator, .{ .array = .empty }, separator_after),
        .object => getInsertTextForValue(allocator, .{ .object = &empty_obj }, separator_after),
        else => blk: {
            const text = document.getText();
            const end = @min(node.offset + node.length, text.len);
            const start = @min(node.offset, end);
            const combined = try std.mem.concat(allocator, u8, &.{ text[start..end], separator_after });
            defer allocator.free(combined);
            break :blk getInsertTextForPlainText(allocator, combined);
        },
    };
}

fn getInsertTextForProperty(
    allocator: Allocator,
    key: []const u8,
    property_schema: ?*const SchemaObject,
    add_value: bool,
    separator_after: []const u8,
) Allocator.Error![]u8 {
    const plain_key = isPlainJsonKey(key) and isPlainSnippetText(key);
    if (!add_value) {
        return getInsertTextForValue(allocator, .{ .string = key }, "");
    }

    var value_owned: ?[]u8 = null;
    defer if (value_owned) |v| allocator.free(v);
    var value_static: ?[]const u8 = null;
    var n_value_proposals: usize = 0;

    if (property_schema) |ps| {
        if (ps.getArray("defaultSnippets")) |snippets| {
            n_value_proposals += snippets.len;
            if (snippets.len == 1 and n_value_proposals == 1 and snippets[0] == .object) {
                if (snippets[0].object.get("body")) |body| {
                    value_owned = try getInsertTextForSnippetValue(allocator, body, "");
                }
            }
        }
        if (ps.getArray("enum")) |enum_arr| {
            n_value_proposals += enum_arr.len;
            if (value_owned == null and n_value_proposals == 1 and enum_arr.len == 1) {
                value_owned = try getInsertTextForGuessedValue(allocator, enum_arr[0], "");
            }
        }
        if (ps.get("const")) |cval| {
            n_value_proposals += 1;
            if (value_owned == null and n_value_proposals == 1) {
                value_owned = try getInsertTextForGuessedValue(allocator, cval, "");
            }
        }
        if (ps.get("default")) |def_val| {
            n_value_proposals += 1;
            if (value_owned == null and n_value_proposals == 1) {
                value_owned = try getInsertTextForGuessedValue(allocator, def_val, "");
            }
        }
        if (ps.getArray("examples")) |examples| {
            if (examples.len > 0) {
                n_value_proposals += examples.len;
                if (value_owned == null and n_value_proposals == 1) {
                    value_owned = try getInsertTextForGuessedValue(allocator, examples[0], "");
                }
            }
        }
        if (n_value_proposals == 0) {
            var schema_type: ?[]const u8 = null;
            if (ps.get("type")) |tv| {
                schema_type = switch (tv) {
                    .array => |arr| if (arr.items.len > 0 and arr.items[0] == .string) arr.items[0].string else null,
                    .string => |s| s,
                    else => null,
                };
            }
            if (schema_type == null) {
                if (ps.getObject("properties") != null) {
                    schema_type = "object";
                } else if (ps.has("items")) {
                    schema_type = "array";
                }
            }
            if (schema_type) |t| {
                if (std.mem.eql(u8, t, "boolean")) {
                    value_static = "$1";
                } else if (std.mem.eql(u8, t, "string")) {
                    value_static = "\"$1\"";
                } else if (std.mem.eql(u8, t, "object")) {
                    value_static = "{$1}";
                } else if (std.mem.eql(u8, t, "array")) {
                    value_static = "[$1]";
                } else if (std.mem.eql(u8, t, "number") or std.mem.eql(u8, t, "integer")) {
                    value_static = "${1:0}";
                } else if (std.mem.eql(u8, t, "null")) {
                    value_static = "${1:null}";
                } else {
                    return getInsertTextForValue(allocator, .{ .string = key }, "");
                }
            } else {
                return getInsertTextForValue(allocator, .{ .string = key }, "");
            }
        }
    }

    const final_val: []const u8 = if (n_value_proposals > 1)
        "$1"
    else
        value_owned orelse value_static orelse "$1";

    if (plain_key) {
        const total = key.len + 4 + final_val.len + separator_after.len;
        const out = try allocator.alloc(u8, total);
        out[0] = '"';
        @memcpy(out[1 .. 1 + key.len], key);
        out[1 + key.len] = '"';
        out[2 + key.len] = ':';
        out[3 + key.len] = ' ';
        @memcpy(out[4 + key.len .. 4 + key.len + final_val.len], final_val);
        if (separator_after.len > 0) {
            @memcpy(out[4 + key.len + final_val.len ..], separator_after);
        }
        return out;
    }
    const property_text = try getInsertTextForValue(allocator, .{ .string = key }, "");
    defer allocator.free(property_text);
    return std.mem.concat(allocator, u8, &.{ property_text, ": ", final_val, separator_after });
}

fn getCurrentWord(document: *TextDocument, offset: usize) []const u8 {
    const text = document.getText();
    const clamped = @min(offset, text.len);
    var i: usize = clamped;
    while (i > 0) {
        const ch = text[i - 1];
        if (std.mem.indexOfScalar(u8, " \t\n\r\x0b\":{[,]}", ch) != null) break;
        i -= 1;
    }
    return text[i..clamped];
}

fn evaluateSeparatorAfter(allocator: Allocator, document: *TextDocument, offset: usize) Allocator.Error![]const u8 {
    var sc = jsonc.createScanner(allocator, document.getText(), true);
    defer sc.deinit();
    sc.setPosition(offset);
    return switch (sc.scan()) {
        .CommaToken, .CloseBraceToken, .CloseBracketToken, .EOF => "",
        else => ",",
    };
}

fn findItemAtOffset(allocator: Allocator, node: *const ASTNode, document: *TextDocument, offset: usize) Allocator.Error!usize {
    var sc = jsonc.createScanner(allocator, document.getText(), true);
    defer sc.deinit();
    const children = node.items();
    var i = children.len;
    while (i > 0) {
        i -= 1;
        const child = children[i];
        if (offset > child.offset + child.length) {
            sc.setPosition(child.offset + child.length);
            const tok = sc.scan();
            if (tok == .CommaToken and offset >= sc.getTokenOffset() + sc.getTokenLength()) {
                return i + 1;
            }
            return i;
        } else if (offset >= child.offset) {
            return i;
        }
    }
    return 0;
}

fn isInComment(allocator: Allocator, document: *TextDocument, start: usize, offset: usize) Allocator.Error!bool {
    var sc = jsonc.createScanner(allocator, document.getText(), false);
    defer sc.deinit();
    sc.setPosition(start);
    var tok = sc.scan();
    while (tok != .EOF and (sc.getTokenOffset() + sc.getTokenLength() < offset)) {
        tok = sc.scan();
    }
    return (tok == .LineCommentTrivia or tok == .BlockCommentTrivia) and sc.getTokenOffset() <= offset;
}

fn isPrimitiveNode(node: *const ASTNode) bool {
    return node.type == .string or node.type == .number or node.type == .boolean or node.type == .null;
}

fn endsWithTriggerPlaceholder(insert_text: []const u8, separator_after: []const u8) bool {
    if (!std.mem.endsWith(u8, insert_text, separator_after)) return false;
    const prefix = insert_text[0 .. insert_text.len - separator_after.len];
    return std.mem.endsWith(u8, prefix, "$1");
}

fn replaceNewlinesWithReturnArrow(allocator: Allocator, s: []const u8) Allocator.Error![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(allocator);
    for (s) |ch| {
        if (ch == '\n') {
            try out.appendSlice(allocator, "↵");
        } else {
            try out.append(allocator, ch);
        }
    }
    return out.toOwnedSlice(allocator);
}

fn stripNewlines(allocator: Allocator, s: []const u8) Allocator.Error![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(allocator);
    for (s) |ch| {
        if (ch != '\n') try out.append(allocator, ch);
    }
    return out.toOwnedSlice(allocator);
}

fn utf8FloorBoundary(s: []const u8, max_bytes: usize) usize {
    var idx = @min(max_bytes, s.len);
    while (idx > 0 and (s[idx] & 0xC0) == 0x80) {
        idx -= 1;
    }
    return idx;
}

fn freePath(allocator: Allocator, path: []types.Segment) void {
    for (path) |seg| {
        if (seg == .property) allocator.free(seg.property);
    }
    allocator.free(path);
}
