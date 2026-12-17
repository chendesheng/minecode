// Port of the portable subset of
// `src/vs/workbench/services/language/common/languageService.ts`.
//
// Terminal adaptations: compiled contributions register explicitly. Most
// `isValidLanguageExtensionPoint`
// checks are enforced by the typed `ILanguageExtensionPoint`, and configuration
// changes are delivered by the stable ConfigurationServiceBinding to each
// document language service. `configuration` paths/icon URIs are carried through.
const std = @import("std");
const Allocator = std.mem.Allocator;

const configuration = @import("../../../../platform/configuration/common/configuration.zig");
const editor_language = @import("../../../../editor/common/languages/language.zig");
const language_service_module = @import("../../../../editor/common/services/languageService.zig");

const IConfigurationService = configuration.IConfigurationService;
const ILanguageExtensionPoint = editor_language.ILanguageExtensionPoint;
const LanguageService = language_service_module.LanguageService;

/// Upstream `FILES_ASSOCIATIONS_CONFIG`.
pub const FILES_ASSOCIATIONS_CONFIG = "files.associations";

/// Port of `WorkbenchLanguageService` (registration and `files.associations`).
pub const WorkbenchLanguageService = struct {
    language_service: *LanguageService,
    configuration_service: ?IConfigurationService,

    pub fn init(
        language_service: *LanguageService,
        configuration_service: ?IConfigurationService,
    ) WorkbenchLanguageService {
        return .{
            .language_service = language_service,
            .configuration_service = configuration_service,
        };
    }

    /// Validates a contribution. The typed Zig representation already enforces
    /// the array/string types; the remaining upstream checks are the required
    /// id and the rule that `firstLine` is not empty when present.
    pub fn isValidLanguageExtensionPoint(self: *const WorkbenchLanguageService, contribution: ILanguageExtensionPoint) bool {
        _ = self;
        if (contribution.id.len == 0) return false;
        if (contribution.firstLine) |pattern| {
            if (pattern.len == 0) return false;
        }
        return true;
    }

    /// Registers one language contribution; returns false when it is invalid.
    pub fn registerLanguageContribution(self: *WorkbenchLanguageService, contribution: ILanguageExtensionPoint) !bool {
        if (!self.isValidLanguageExtensionPoint(contribution)) return false;
        try self.language_service.registerLanguage(contribution);
        return true;
    }

    /// Registers every valid contribution and returns the number registered.
    pub fn registerExtensionPoint(self: *WorkbenchLanguageService, contributions: []const ILanguageExtensionPoint) !usize {
        var registered: usize = 0;
        for (contributions) |contribution| {
            if (try self.registerLanguageContribution(contribution)) registered += 1;
        }
        return registered;
    }

    /// Port of `updateMime`: clears the configured associations and registers
    /// the `files.associations` patterns from the configuration.
    pub fn updateMime(self: *WorkbenchLanguageService) !void {
        self.language_service.clearConfiguredLanguageAssociations();

        const configuration_service = self.configuration_service orelse {
            self.language_service.notifyLanguageChange();
            return;
        };
        const associations_value = configuration_service.getValue(FILES_ASSOCIATIONS_CONFIG) orelse {
            self.language_service.notifyLanguageChange();
            return;
        };
        if (associations_value.* != .object) {
            self.language_service.notifyLanguageChange();
            return;
        }

        var iterator = associations_value.object.iterator();
        while (iterator.next()) |entry| {
            const language_id = switch (entry.value_ptr.*) {
                .string => |value| value,
                // Ignore non-string associations (upstream logs a warning).
                else => continue,
            };
            var mime_buffer: [256]u8 = undefined;
            const mime = self.language_service.getMimeType(language_id) orelse
                std.fmt.bufPrint(&mime_buffer, "text/x-{s}", .{language_id}) catch continue;

            try self.language_service.registerConfiguredLanguageAssociation(.{
                .id = language_id,
                .mime = mime,
                .filepattern = entry.key_ptr.*,
            });
        }

        self.language_service.notifyLanguageChange();
    }
};

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;
const Value = configuration.Value;
const languages = @import("../../../../editor/common/languages.zig");
const LanguageIdCodec = languages.LanguageIdCodec;

const TestConfigurationService = struct {
    allocator: Allocator,
    values: std.StringHashMap(*Value),

    fn init(allocator: Allocator) TestConfigurationService {
        return .{ .allocator = allocator, .values = std.StringHashMap(*Value).init(allocator) };
    }

    fn deinit(self: *TestConfigurationService) void {
        var iterator = self.values.valueIterator();
        while (iterator.next()) |value| self.allocator.destroy(value.*);
        self.values.deinit();
    }

    fn setValue(self: *TestConfigurationService, key: []const u8, value: Value) !void {
        if (self.values.get(key)) |existing| {
            existing.* = value;
            return;
        }
        const stored = try self.allocator.create(Value);
        stored.* = value;
        try self.values.put(key, stored);
    }

    fn getValue(context: *anyopaque, key: []const u8) ?*const Value {
        const self: *TestConfigurationService = @ptrCast(@alignCast(context));
        return self.values.get(key);
    }

    fn interface(self: *TestConfigurationService) IConfigurationService {
        return .{ .context = self, .get_value = getValue };
    }
};

const TestHarness = struct {
    codec: LanguageIdCodec,
    language_service: LanguageService,
    workbench_service: WorkbenchLanguageService,

    fn init(self: *TestHarness, allocator: Allocator) !void {
        self.codec = try LanguageIdCodec.init(allocator);
        errdefer self.codec.deinit();
        self.language_service = LanguageService.init(allocator, &self.codec);
        errdefer self.language_service.deinit();
        self.workbench_service = WorkbenchLanguageService.init(&self.language_service, null);
    }

    fn deinit(self: *TestHarness) void {
        self.language_service.deinit();
        self.codec.deinit();
    }
};

test "workbench language service: validates and registers contributions" {
    const allocator = testing.allocator;
    var service: TestHarness = undefined;
    try service.init(allocator);
    defer service.deinit();

    try testing.expect(!try service.workbench_service.registerLanguageContribution(.{ .id = "" }));
    try testing.expect(try service.workbench_service.registerLanguageContribution(.{
        .id = "foo",
        .extensions = &.{".foo"},
        .aliases = &.{"Foo"},
    }));
    try testing.expectEqualStrings("foo", service.language_service.guessLanguageIdByFilepathOrFirstLine("x.foo", null).?);

    // Multi-contribution registration skips invalid entries.
    const contributions = [_]ILanguageExtensionPoint{
        .{ .id = "bar", .extensions = &.{".bar"} },
        .{ .id = "" },
        .{ .id = "baz", .firstLine = "^#!baz" },
    };
    try testing.expectEqual(@as(usize, 2), try service.workbench_service.registerExtensionPoint(&contributions));
    try testing.expectEqualStrings("bar", service.language_service.guessLanguageIdByFilepathOrFirstLine("x.bar", null).?);
    try testing.expectEqualStrings("baz", service.language_service.guessLanguageIdByFilepathOrFirstLine("script", "#!baz").?);
}

test "workbench language service: configured associations from files.associations" {
    const allocator = testing.allocator;
    var codec = try LanguageIdCodec.init(allocator);
    defer codec.deinit();
    var language_service = LanguageService.init(allocator, &codec);
    defer language_service.deinit();

    try language_service.registerLanguage(.{ .id = "foo", .extensions = &.{".foo"} });
    try language_service.registerLanguage(.{ .id = "bar", .filenames = &.{"Makefile"} });
    try language_service.registerLanguage(.{ .id = "qux", .extensions = &.{".qux"} });

    var configuration_service = TestConfigurationService.init(allocator);
    defer configuration_service.deinit();
    var associations: std.json.ObjectMap = .empty;
    defer associations.deinit(allocator);
    try associations.put(allocator, "*.foo", .{ .string = "bar" });
    try associations.put(allocator, "Makefile", .{ .string = "qux" });
    try associations.put(allocator, "*.qux", .{ .integer = 42 });
    try configuration_service.setValue(FILES_ASSOCIATIONS_CONFIG, .{ .object = associations });

    var workbench_service = WorkbenchLanguageService.init(&language_service, configuration_service.interface());
    try workbench_service.updateMime();

    // Configured patterns win over the platform associations.
    try testing.expectEqualStrings("bar", language_service.guessLanguageIdByFilepathOrFirstLine("x.foo", null).?);
    try testing.expectEqualStrings("qux", language_service.guessLanguageIdByFilepathOrFirstLine("Makefile", null).?);
    // Non-string association values are ignored.
    try testing.expectEqualStrings("qux", language_service.guessLanguageIdByFilepathOrFirstLine("x.qux", null).?);

    // Clearing the configured patterns restores the platform associations.
    var empty_associations: std.json.ObjectMap = .empty;
    defer empty_associations.deinit(allocator);
    try configuration_service.setValue(FILES_ASSOCIATIONS_CONFIG, .{ .object = empty_associations });
    try workbench_service.updateMime();
    try testing.expectEqualStrings("foo", language_service.guessLanguageIdByFilepathOrFirstLine("x.foo", null).?);
}

const ConfigurationServiceBinding = @import("../../configuration/browser/configurationService.zig").ConfigurationServiceBinding;
const SignalSubscription = @import("../../../../base/common/event.zig").SignalSubscription;
const ILanguageAssociation = @import("../../../../editor/common/services/languagesAssociations.zig").ILanguageAssociation;

/// WorkbenchLanguageService forwards rich language requests to extension
/// activation. Each native document has its own LanguageService. Subscribe
/// once per shared model and deliver its initial request, which ran during
/// TextModel construction before the model was published.
pub const LanguageActivation = struct {
    const Model = @import("../../../../editor/common/model/textModel.zig").TextModel;
    const Resolved = @import("../../../../editor/common/services/resolverService.zig").IResolvedTextEditorModel;

    allocator: Allocator,
    context: *anyopaque,
    on_language: *const fn (*anyopaque, []const u8) void,
    added: ?SignalSubscription = null,
    removed: ?SignalSubscription = null,
    requests: std.AutoHashMapUnmanaged(*Model, SignalSubscription) = .empty,

    pub fn attach(self: *LanguageActivation, models: @import("../../../../editor/common/services/modelService.zig").IModelService) !void {
        errdefer self.deinit();
        self.removed = try models.on_model_removed.listenDisposable(self, onModelRemoved);
        self.added = try models.observeModels(self.allocator, self, onModelAdded);
    }

    fn onModelAdded(model: Resolved, self: *LanguageActivation) !void {
        const document = model.document orelse return;
        const slot = self.requests.getOrPut(self.allocator, document.model) catch return;
        if (slot.found_existing) return;
        slot.value_ptr.* = document.language_service.onDidRequestRichLanguageFeatures.listenDisposable(self, onDidRequestRichLanguageFeatures) catch {
            _ = self.requests.remove(document.model);
            return;
        };
        self.on_language(self.context, document.model.getLanguageId());
    }

    fn onDidRequestRichLanguageFeatures(language: []const u8, self: *LanguageActivation) !void {
        self.on_language(self.context, language);
    }

    fn onModelRemoved(model: Resolved, self: *LanguageActivation) !void {
        if (self.requests.fetchRemove(model.textEditorModel)) |entry| entry.value.dispose();
    }

    pub fn deinit(self: *LanguageActivation) void {
        if (self.added) |listener| listener.dispose();
        if (self.removed) |listener| listener.dispose();
        self.added = null;
        self.removed = null;
        var listeners = self.requests.valueIterator();
        while (listeners.next()) |listener| listener.dispose();
        self.requests.clearAndFree(self.allocator);
    }
};

/// WorkbenchLanguageService.updateMime targets the shared language registry.
/// Native documents each own a registry, so apply the mapping on model
/// publication and broadcast configuration changes to those same documents.
pub const ConfiguredLanguageAssociations = struct {
    const Resolved = @import("../../../../editor/common/services/resolverService.zig").IResolvedTextEditorModel;
    allocator: Allocator,
    models: @import("../../../../editor/common/services/modelService.zig").IModelService,
    configuration: *ConfigurationServiceBinding,
    listener: ?SignalSubscription = null,
    added: ?SignalSubscription = null,

    pub fn attach(self: *ConfiguredLanguageAssociations) !void {
        self.listener = try self.configuration.on_did_change_configuration.listenDisposable(self, onConfigurationChanged);
        errdefer self.deinit();
        self.added = try self.models.observeModels(self.allocator, self, onModelAdded);
    }

    pub fn deinit(self: *ConfiguredLanguageAssociations) void {
        if (self.added) |listener| listener.dispose();
        self.added = null;
        if (self.listener) |listener| listener.dispose();
        self.listener = null;
    }

    fn onConfigurationChanged(change: configuration.Change, self: *ConfiguredLanguageAssociations) !void {
        if (self.configuration.service == null) return;
        if (!configuration.affectsConfiguration(change, FILES_ASSOCIATIONS_CONFIG) and
            !(change.source == .DEFAULT and change.keys.len == 0)) return;
        const models = try self.models.getModels(self.allocator);
        defer self.allocator.free(models);
        try self.updateMime(models, false);
    }

    fn onModelAdded(model: Resolved, self: *ConfiguredLanguageAssociations) !void {
        try self.updateMime(&.{model}, true);
    }

    fn updateMime(self: *ConfiguredLanguageAssociations, models: []const Resolved, initial: bool) !void {
        const service = self.configuration.service orelse return;
        var associations: std.ArrayList(ILanguageAssociation) = .empty;
        defer associations.deinit(self.allocator);
        if (service.getValue(FILES_ASSOCIATIONS_CONFIG, .{})) |value| {
            if (value.* == .object) {
                var it = value.object.iterator();
                while (it.next()) |entry| {
                    if (entry.value_ptr.* != .string) continue;
                    try associations.append(self.allocator, .{ .id = entry.value_ptr.string, .mime = "", .filepattern = entry.key_ptr.* });
                }
            }
        }
        // A new document already has its detected or explicitly supplied
        // language. Clearing a previous mapping still requires redetection.
        if (initial and associations.items.len == 0) return;
        for (models) |model| if (model.document) |document| {
            try document.applyFileAssociations(associations.items);
        };
    }
};

const extension_features = @import("../../extensionManagement/common/extensionFeatures.zig");
const FeatureLanguage = struct { id: []const u8, name: []const u8, extensions: []const u8 = "", grammar: bool = false, snippets: bool = false };
fn featureLanguageFor(entries: *std.ArrayList(FeatureLanguage), allocator: Allocator, id: []const u8) !*FeatureLanguage {
    for (entries.items) |*language| if (std.mem.eql(u8, language.id, id)) return language;
    try entries.append(allocator, .{ .id = id, .name = id });
    return &entries.items[entries.items.len - 1];
}
fn shouldRenderLanguages(manifest: std.json.Value) bool {
    for ([_][]const u8{ "languages", "grammars", "snippets" }) |key| if (extension_features.contribution(manifest, key) != .null) return true;
    return false;
}
fn renderLanguages(allocator: Allocator, manifest: std.json.Value) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    var entries: std.ArrayList(FeatureLanguage) = .empty;
    for (extension_features.items(extension_features.contribution(manifest, "languages"))) |entry| {
        const id = extension_features.asString(extension_features.property(entry, "id"));
        if (id.len == 0) continue;
        const language = try featureLanguageFor(&entries, scratch, id);
        const aliases = extension_features.items(extension_features.property(entry, "aliases"));
        if (aliases.len > 0 and aliases[0] == .string) language.name = aliases[0].string;
        language.extensions = try extension_features.joinStrings(scratch, extension_features.property(entry, "extensions"));
    }
    for (extension_features.items(extension_features.contribution(manifest, "grammars"))) |entry| {
        const id = extension_features.asString(extension_features.property(entry, "language"));
        if (id.len == 0) continue;
        (try featureLanguageFor(&entries, scratch, id)).grammar = true;
    }
    for (extension_features.items(extension_features.contribution(manifest, "snippets"))) |entry| {
        const id = extension_features.asString(extension_features.property(entry, "language"));
        if (id.len == 0) continue;
        (try featureLanguageFor(&entries, scratch, id)).snippets = true;
    }
    var table: extension_features.Table = .{ .allocator = scratch, .headers = &.{ "ID", "Name", "File Extensions", "Grammar", "Snippets" } };
    for (entries.items) |language| try table.append(&.{ language.id, language.name, language.extensions, if (language.grammar) "✓" else "—", if (language.snippets) "✓" else "—" });
    table.sort();
    return table.markdown(allocator);
}
pub const languages_feature: extension_features.Descriptor = .{ .id = "languages", .label = "Programming Languages", .should_render = shouldRenderLanguages, .render = renderLanguages };
