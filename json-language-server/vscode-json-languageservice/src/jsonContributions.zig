// Port of `vscode-json-languageservice/src/jsonContributions.ts`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const types = @import("jsonLanguageTypes.zig");

pub const JSONPath = types.JSONPath;
pub const Segment = types.Segment;
pub const CompletionItem = types.CompletionItem;
pub const MarkupContent = types.MarkupContent;

pub const CompletionsCollector = struct {
    context: *anyopaque,
    addFn: *const fn (ctx: *anyopaque, suggestion: CompletionItem) Allocator.Error!void,
    errorFn: *const fn (ctx: *anyopaque, message: []const u8) void,
    setAsIncompleteFn: *const fn (ctx: *anyopaque) void,
    getNumberOfProposalsFn: *const fn (ctx: *anyopaque) usize,

    pub fn add(self: CompletionsCollector, suggestion: CompletionItem) Allocator.Error!void {
        return self.addFn(self.context, suggestion);
    }

    pub fn @"error"(self: CompletionsCollector, message: []const u8) void {
        self.errorFn(self.context, message);
    }

    pub fn setAsIncomplete(self: CompletionsCollector) void {
        self.setAsIncompleteFn(self.context);
    }

    pub fn getNumberOfProposals(self: CompletionsCollector) usize {
        return self.getNumberOfProposalsFn(self.context);
    }
};

pub const JSONWorkerContribution = struct {
    context: *anyopaque,
    getInfoContributionFn: ?*const fn (ctx: *anyopaque, allocator: Allocator, uri: []const u8, location: JSONPath) Allocator.Error![]MarkupContent = null,
    collectPropertyCompletionsFn: ?*const fn (ctx: *anyopaque, uri: []const u8, location: JSONPath, current_word: []const u8, add_value: bool, is_last: bool, result: CompletionsCollector) Allocator.Error!void = null,
    collectValueCompletionsFn: ?*const fn (ctx: *anyopaque, uri: []const u8, location: JSONPath, property_key: []const u8, result: CompletionsCollector) Allocator.Error!void = null,
    collectDefaultCompletionsFn: ?*const fn (ctx: *anyopaque, uri: []const u8, result: CompletionsCollector) Allocator.Error!void = null,
    resolveCompletionFn: ?*const fn (ctx: *anyopaque, allocator: Allocator, item: *CompletionItem) Allocator.Error!void = null,
};
