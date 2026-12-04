// Native Markdown workspace-symbol provider.
//
// Upstream registers this through the Markdown language client. The native
// service computes the symbols on the worker and this adapter converts them to
// the shared workspace-symbol contract used by the terminal quick access.

const std = @import("std");
const Allocator = std.mem.Allocator;
const search = @import("../../../contrib/search/common/search.zig");
const features_mod = @import("../../../services/language/common/markdownLanguageFeatures.zig");
const MarkdownLanguageFeatures = features_mod.MarkdownLanguageFeatures;
const markdown_language = @import("../../../services/language/common/markdownLanguageClient.zig");
const document_symbol = @import("../../../services/language/common/markdownLanguageService/vscode-markdown-languageservice/src/types/documentSymbol.zig");
const workspace_symbols = @import("../../../services/language/common/markdownLanguageService/vscode-markdown-languageservice/src/languageFeatures/workspaceSymbols.zig");
const Range = @import("../../../../editor/common/core/range.zig").Range;
const IDisposable = @import("../../../../base/common/lifecycle.zig").IDisposable;

pub const Provider = struct {
    allocator: Allocator,
    features: *MarkdownLanguageFeatures,

    const State = struct {
        client_allocator: Allocator,
        allocator: Allocator,
        callback: search.WorkspaceSymbolsCallback,
        active: bool = true,
        request: ?IDisposable = null,

        fn cancel(context: *anyopaque) void {
            const self: *State = @ptrCast(@alignCast(context));
            if (!self.active) return;
            self.active = false;
            if (self.request) |request| request.dispose();
            self.request = null;
        }

        fn ready(context: *anyopaque, result: anyerror!?[]markdown_language.WorkspaceSymbol) void {
            const self: *State = @ptrCast(@alignCast(context));
            if (!self.active) {
                if (result) |maybe| {
                    const owned = maybe;
                    if (owned) |symbols| workspace_symbols.deinitSymbols(self.client_allocator, symbols);
                } else |_| {}
                return;
            }
            self.active = false;
            self.request = null;
            const symbols_opt = result catch {
                self.callback.complete(self.callback.context, &.{});
                return;
            };
            const symbols = symbols_opt orelse {
                self.callback.complete(self.callback.context, &.{});
                return;
            };
            defer workspace_symbols.deinitSymbols(self.client_allocator, symbols);
            const converted = self.allocator.alloc(search.IWorkspaceSymbol, symbols.len) catch {
                self.callback.complete(self.callback.context, error.OutOfMemory);
                return;
            };
            var built: usize = 0;
            for (symbols, 0..) |symbol, index| {
                const name = self.allocator.dupe(u8, symbol.name) catch {
                    for (converted[0..built]) |item| {
                        self.allocator.free(item.name);
                        self.allocator.free(item.resource);
                    }
                    self.allocator.free(converted);
                    self.callback.complete(self.callback.context, error.OutOfMemory);
                    return;
                };
                const resource = self.allocator.dupe(u8, symbol.uri) catch {
                    self.allocator.free(name);
                    for (converted[0..built]) |item| {
                        self.allocator.free(item.name);
                        self.allocator.free(item.resource);
                    }
                    self.allocator.free(converted);
                    self.callback.complete(self.callback.context, error.OutOfMemory);
                    return;
                };
                converted[index] = .{
                    .name = name,
                    .kind = @backingInt(document_symbol.SymbolKind.string),
                    .resource = resource,
                    .range = Range.init(
                        symbol.range.start.line + 1,
                        symbol.range.start.character + 1,
                        symbol.range.end.line + 1,
                        symbol.range.end.character + 1,
                    ),
                };
                built = index + 1;
            }
            self.callback.complete(self.callback.context, converted);
        }
    };

    pub fn create(allocator: Allocator, features: *MarkdownLanguageFeatures) !*Provider {
        const self = try allocator.create(Provider);
        self.* = .{ .allocator = allocator, .features = features };
        return self;
    }

    pub fn deinit(self: *Provider) void {
        self.allocator.destroy(self);
    }

    pub fn interface(self: *Provider) search.IWorkspaceSymbolProvider {
        return .{
            .context = self,
            .provide = provide,
        };
    }

    fn provide(context: *anyopaque, allocator: Allocator, query: []const u8, callback: search.WorkspaceSymbolsCallback) anyerror!IDisposable {
        const self: *Provider = @ptrCast(@alignCast(context));
        const state = try allocator.create(State);
        state.* = .{ .client_allocator = self.features.allocator, .allocator = allocator, .callback = callback };
        const request = self.features.requestWorkspaceSymbols(
            allocator,
            query,
            .{ .context = state, .complete = State.ready },
        ) catch null;
        state.request = request orelse {
            state.active = false;
            callback.complete(callback.context, &.{});
            return .{ .context = state, .disposeFn = State.cancel };
        };
        return .{ .context = state, .disposeFn = State.cancel };
    }
};
