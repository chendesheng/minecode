// Port of vscode/extensions/git-base/src/extension.ts.
// Language declarations come from the pinned declarative catalog.
const api = @import("../../../vs/workbench/api/common/extensionApi.zig");
const LanguageFeatures = @import("../../../vs/editor/common/services/languageFeatures.zig").ILanguageFeaturesService;
const Provider = @import("foldingProvider.zig").GitCommitFoldingProvider;

pub const GitBaseExtension = struct {
    features: *const LanguageFeatures,
    provider: Provider = .{},

    pub fn interface(self: *@This()) api.IBuiltinExtension {
        return .{ .context = self, .id = "vscode.git-base", .display_name = "Git Base", .version = "10.0.0", .activate_fn = activate, .deactivate_fn = deactivate };
    }

    fn activate(context: *anyopaque, services: *const api.IExtensionContext) !void {
        const self: *@This() = @ptrCast(@alignCast(context));
        services.disposables.add(try self.features.folding_range_provider.register(.{ .language = "git-commit" }, self.provider.interface()));
    }
    fn deactivate(_: *anyopaque) void {}
};
