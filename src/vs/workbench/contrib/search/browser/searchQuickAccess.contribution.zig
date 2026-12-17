// Port of `src/vs/workbench/contrib/search/browser/searchQuickAccess.contribution.ts`.
// Factories capture the window's search and editor services explicitly.
const std = @import("std");
const quick = @import("../../../../platform/quickinput/common/quickAccess.zig");
const anything = @import("anythingQuickAccess.zig");
const SymbolsQuickAccessProvider = @import("symbolsQuickAccess.zig").SymbolsQuickAccessProvider;

pub const Search = struct {
    source: anything.FileSource,
    open_file: anything.OpenFile,
    window: ?*@import("../../../../base/common/windowDispatch.zig").Queue,
    editors: ?*const @import("../../../services/editor/common/editorService.zig").IEditorService,
    symbols: ?@import("../common/search.zig").WorkspaceSymbolRegistryRef,

    pub fn register(self: *Search, registry: *quick.Registry) !void {
        _ = try registry.registerQuickAccessProvider(.{ .context = self, .prefix = anything.AnythingQuickAccessProvider.PREFIX, .context_key = "inFilesPicker", .ctor = createAnything });
        if (self.symbols != null) _ = try registry.registerQuickAccessProvider(.{ .context = self, .prefix = SymbolsQuickAccessProvider.PREFIX, .ctor = createSymbols });
    }

    fn createAnything(context: *anyopaque, allocator: std.mem.Allocator) !quick.Provider {
        const self: *Search = @ptrCast(@alignCast(context));
        return (try anything.AnythingQuickAccessProvider.init(allocator, self.source, self.open_file)).interface();
    }

    fn createSymbols(context: *anyopaque, allocator: std.mem.Allocator) !quick.Provider {
        const self: *Search = @ptrCast(@alignCast(context));
        return (try SymbolsQuickAccessProvider.create(allocator, self.window, self.editors, try self.symbols.?.get())).interface();
    }
};
