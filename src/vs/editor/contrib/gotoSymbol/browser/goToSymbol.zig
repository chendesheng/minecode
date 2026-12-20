// Port of the portable helper subset of
// `src/vs/editor/contrib/gotoSymbol/browser/goToSymbol.ts`.
//
// Terminal adaptations: providers are called synchronously with an explicit
// allocator, provider failures are skipped, and the caller owns the returned
// `LocationLink` slice (including each URI). `freeLocationLinks` releases it.
const ITextModel = @import("../../../common/model.zig").ITextModel;
const std = @import("std");
const Allocator = std.mem.Allocator;

const registry_mod = @import("../../../common/languageFeatureRegistry.zig");
const languages = @import("../../../common/languages.zig");
const network = @import("../../../../base/common/network.zig");
const TextModel = @import("../../../common/model/textModel.zig").TextModel;
const Position = @import("../../../common/core/position.zig").Position;
const Range = @import("../../../common/core/range.zig").Range;
const CancellationToken = @import("../../../../base/common/cancellation.zig").CancellationToken;

// The pinned API commands use the same model-and-position helpers as editor
// navigation, but return sorted/deduplicated locations instead of opening UI.
const LanguageFeaturesService = @import("../../../common/services/languageFeaturesService.zig").LanguageFeaturesService;
const Action2 = @import("../../../../platform/actions/common/actions.zig").Action2;
const ServicesAccessor = @import("../../../../platform/instantiation/common/instantiation.zig").ServicesAccessor;
const CommandArgument = @import("../../../../platform/commands/common/commands.zig").CommandArgument;

pub const ProviderCommand = enum {
    definition,
    definition_recursive,
    declaration,
    declaration_recursive,
    implementation,
    implementation_recursive,
    type_definition,
    type_definition_recursive,
    references,
    references_recursive,

    pub fn id(self: ProviderCommand) []const u8 {
        return switch (self) {
            .definition => "_executeDefinitionProvider",
            .definition_recursive => "_executeDefinitionProvider_recursive",
            .declaration => "_executeDeclarationProvider",
            .declaration_recursive => "_executeDeclarationProvider_recursive",
            .implementation => "_executeImplementationProvider",
            .implementation_recursive => "_executeImplementationProvider_recursive",
            .type_definition => "_executeTypeDefinitionProvider",
            .type_definition_recursive => "_executeTypeDefinitionProvider_recursive",
            .references => "_executeReferenceProvider",
            .references_recursive => "_executeReferenceProvider_recursive",
        };
    }

    pub fn fromId(value: []const u8) ?ProviderCommand {
        for (std.enums.values(ProviderCommand)) |command| if (std.mem.eql(u8, value, command.id())) return command;
        return null;
    }

    pub fn registryChanged(self: ProviderCommand, features: *LanguageFeaturesService) *@import("../../../../base/common/event.zig").Emitter(usize) {
        return switch (self) {
            .definition, .definition_recursive => &features.definition_provider.on_did_change,
            .declaration, .declaration_recursive => &features.declaration_provider.on_did_change,
            .implementation, .implementation_recursive => &features.implementation_provider.on_did_change,
            .type_definition, .type_definition_recursive => &features.type_definition_provider.on_did_change,
            .references, .references_recursive => &features.reference_provider.on_did_change,
        };
    }

    pub fn referencesOnly(self: ProviderCommand) bool {
        return self == .references or self == .references_recursive;
    }

    fn recursive(self: ProviderCommand) bool {
        return switch (self) {
            .definition_recursive, .declaration_recursive, .implementation_recursive, .type_definition_recursive, .references_recursive => true,
            else => false,
        };
    }

    pub fn collect(self: ProviderCommand, args: ExecuteLocationProviderArgs) ![]languages.LocationLink {
        const a = args.allocator;
        const recurse = self.recursive();
        const f = args.features;
        const links = switch (self) {
            .definition, .definition_recursive => try getDefinitionsAtPosition(a, &f.definition_provider, args.model, args.position, recurse, args.token),
            .declaration, .declaration_recursive => try getDeclarationsAtPosition(a, &f.declaration_provider, args.model, args.position, recurse, args.token),
            .implementation, .implementation_recursive => try getImplementationsAtPosition(a, &f.implementation_provider, args.model, args.position, recurse, args.token),
            .type_definition, .type_definition_recursive => try getTypeDefinitionsAtPosition(a, &f.type_definition_provider, args.model, args.position, recurse, args.token),
            .references, .references_recursive => try getReferencesAtPosition(a, &f.reference_provider, args.model, args.position, false, recurse, args.token),
        };
        defer freeLocationLinks(a, links);
        var sorted = try @import("referencesModel.zig").ReferencesModel.init(a, links, "");
        defer sorted.deinit();
        const result = try a.alloc(languages.LocationLink, sorted.references.len);
        var count: usize = 0;
        errdefer {
            for (result[0..count]) |link| a.free(link.uri);
            a.free(result);
        }
        for (sorted.references, result) |reference, *target| {
            target.* = reference.link;
            target.uri = try a.dupe(u8, target.uri);
            count += 1;
        }
        return result;
    }
};

pub const ExecuteLocationProviderArgs = struct {
    allocator: Allocator,
    features: *LanguageFeaturesService,
    model: *TextModel,
    position: Position,
    token: CancellationToken,
    result: *[]languages.LocationLink,
};

fn providerAction(comptime command: ProviderCommand) Action2 {
    return .{
        .command = .{ .id = command.id(), .title = "Execute Location Provider" },
        .context = @constCast(&{}),
        .run_fn = struct {
            fn run(_: *anyopaque, _: ServicesAccessor) !void {
                return error.InvalidArgument;
            }
        }.run,
        .run_with_argument_fn = struct {
            fn run(_: *anyopaque, _: ServicesAccessor, argument: CommandArgument) !void {
                const args = argument.as(ExecuteLocationProviderArgs) orelse return error.InvalidArgument;
                args.result.* = try command.collect(args.*);
            }
        }.run,
    };
}

pub const execute_provider_actions = actions: {
    const values = std.enums.values(ProviderCommand);
    var actions: [values.len]Action2 = undefined;
    for (values, 0..) |command, index| actions[index] = providerAction(command);
    break :actions actions;
};

pub fn getDefinitionsAtPosition(
    allocator: Allocator,
    registry: *registry_mod.LanguageFeatureRegistry(languages.DefinitionProvider),
    model: *TextModel,
    position: Position,
    recursive: bool,
    token: CancellationToken,
) ![]languages.LocationLink {
    const providers = try registry.ordered(allocator, model, recursive);
    defer allocator.free(providers);
    var result: std.ArrayList(languages.LocationLink) = .empty;
    errdefer {
        for (result.items) |link| allocator.free(link.uri);
        result.deinit(allocator);
    }
    for (providers) |provider| {
        try token.throwIfCancellationRequested();
        const links = provider.provide_definition(provider.context, allocator, model.interface(), position, token) catch continue;
        try appendLocationLinks(allocator, model, &result, links);
    }
    return result.toOwnedSlice(allocator);
}

pub fn getDeclarationsAtPosition(
    allocator: Allocator,
    registry: *registry_mod.LanguageFeatureRegistry(languages.DeclarationProvider),
    model: *TextModel,
    position: Position,
    recursive: bool,
    token: CancellationToken,
) ![]languages.LocationLink {
    const providers = try registry.ordered(allocator, model, recursive);
    defer allocator.free(providers);
    var result: std.ArrayList(languages.LocationLink) = .empty;
    errdefer {
        for (result.items) |link| allocator.free(link.uri);
        result.deinit(allocator);
    }
    for (providers) |provider| {
        try token.throwIfCancellationRequested();
        const links = provider.provide_declaration(provider.context, allocator, model.interface(), position, token) catch continue;
        try appendLocationLinks(allocator, model, &result, links);
    }
    return result.toOwnedSlice(allocator);
}

pub fn getImplementationsAtPosition(
    allocator: Allocator,
    registry: *registry_mod.LanguageFeatureRegistry(languages.ImplementationProvider),
    model: *TextModel,
    position: Position,
    recursive: bool,
    token: CancellationToken,
) ![]languages.LocationLink {
    const providers = try registry.ordered(allocator, model, recursive);
    defer allocator.free(providers);
    var result: std.ArrayList(languages.LocationLink) = .empty;
    errdefer {
        for (result.items) |link| allocator.free(link.uri);
        result.deinit(allocator);
    }
    for (providers) |provider| {
        try token.throwIfCancellationRequested();
        const links = provider.provide_implementation(provider.context, allocator, model.interface(), position, token) catch continue;
        try appendLocationLinks(allocator, model, &result, links);
    }
    return result.toOwnedSlice(allocator);
}

pub fn getTypeDefinitionsAtPosition(
    allocator: Allocator,
    registry: *registry_mod.LanguageFeatureRegistry(languages.TypeDefinitionProvider),
    model: *TextModel,
    position: Position,
    recursive: bool,
    token: CancellationToken,
) ![]languages.LocationLink {
    const providers = try registry.ordered(allocator, model, recursive);
    defer allocator.free(providers);
    var result: std.ArrayList(languages.LocationLink) = .empty;
    errdefer {
        for (result.items) |link| allocator.free(link.uri);
        result.deinit(allocator);
    }
    for (providers) |provider| {
        try token.throwIfCancellationRequested();
        const links = provider.provide_type_definition(provider.context, allocator, model.interface(), position, token) catch continue;
        try appendLocationLinks(allocator, model, &result, links);
    }
    return result.toOwnedSlice(allocator);
}

pub fn getReferencesAtPosition(
    allocator: Allocator,
    registry: *registry_mod.LanguageFeatureRegistry(languages.ReferenceProvider),
    model: *TextModel,
    position: Position,
    compact: bool,
    recursive: bool,
    token: CancellationToken,
) ![]languages.LocationLink {
    const providers = try registry.ordered(allocator, model, recursive);
    defer allocator.free(providers);
    var result: std.ArrayList(languages.LocationLink) = .empty;
    errdefer {
        for (result.items) |link| allocator.free(link.uri);
        result.deinit(allocator);
    }
    for (providers) |provider| {
        try token.throwIfCancellationRequested();
        try appendProviderReferences(allocator, model, &result, provider, position, compact, token);
    }
    return result.toOwnedSlice(allocator);
}

/// Releases a result returned by the helpers above.
pub fn freeLocationLinks(allocator: Allocator, links: []languages.LocationLink) void {
    for (links) |link| allocator.free(link.uri);
    allocator.free(links);
}

fn appendLocationLinks(
    allocator: Allocator,
    model: *TextModel,
    result: *std.ArrayList(languages.LocationLink),
    links: []languages.LocationLink,
) !void {
    for (links, 0..) |link, index| {
        if (!shouldIncludeUri(model, link.uri)) {
            allocator.free(link.uri);
            continue;
        }
        result.append(allocator, link) catch |err| {
            allocator.free(link.uri);
            for (links[index + 1 ..]) |rest| allocator.free(rest.uri);
            allocator.free(links);
            return err;
        };
    }
    allocator.free(links);
}

fn appendProviderReferences(
    allocator: Allocator,
    model: *TextModel,
    result: *std.ArrayList(languages.LocationLink),
    provider: languages.ReferenceProvider,
    position: Position,
    compact: bool,
    token: CancellationToken,
) !void {
    var chosen = provider.provide_references(
        provider.context,
        allocator,
        model.interface(),
        position,
        .{ .include_declaration = true },
        token,
    ) catch return;

    if (compact and chosen.len == 2 and !token.isCancellationRequested()) {
        const without_declaration = provider.provide_references(
            provider.context,
            allocator,
            model.interface(),
            position,
            .{ .include_declaration = false },
            token,
        ) catch null;
        if (without_declaration) |locations| {
            if (locations.len == 1) {
                freeLocations(allocator, chosen);
                chosen = locations;
            } else {
                freeLocations(allocator, locations);
            }
        }
    }

    for (chosen, 0..) |location, index| {
        if (!shouldIncludeUri(model, location.uri)) {
            allocator.free(location.uri);
            continue;
        }
        result.append(allocator, .{
            .origin_selection_range = null,
            .uri = location.uri,
            .range = location.range,
            .target_selection_range = location.range,
            .range_utf16 = location.range_utf16,
            .target_selection_range_utf16 = location.range_utf16,
            .is_location_link = false,
        }) catch |err| {
            allocator.free(location.uri);
            for (chosen[index + 1 ..]) |rest| allocator.free(rest.uri);
            allocator.free(chosen);
            return err;
        };
    }
    allocator.free(chosen);
}

fn freeLocations(allocator: Allocator, locations: []languages.Location) void {
    for (locations) |location| allocator.free(location.uri);
    allocator.free(locations);
}

fn shouldIncludeUri(model: *TextModel, target_uri: []const u8) bool {
    const source = model.uri();
    const target = std.Uri.parse(target_uri) catch return true;
    if (std.mem.eql(u8, source.scheme, target.scheme)) return true;
    if (std.mem.eql(u8, target.scheme, network.Schemas.walk_through)) return false;
    if (std.mem.eql(u8, target.scheme, network.Schemas.walk_through_snippet)) return false;
    return true;
}

test "goToSymbol: compact references retry and merge" {
    const testing = std.testing;
    const TestModel = @import("../../../test/common/port/testSupport.zig").TestModel;

    const State = struct {
        fn references(context: *anyopaque, allocator: Allocator, _: ITextModel, _: Position, reference_context: languages.ReferenceContext, _: CancellationToken) ![]languages.Location {
            _ = context;
            const count: usize = if (reference_context.include_declaration) 2 else 1;
            const locations = try allocator.alloc(languages.Location, count);
            for (locations, 0..) |*location, index| {
                location.* = .{
                    .uri = try allocator.dupe(u8, "file:///tmp/test.ts"),
                    .range = Range.init(index + 1, 1, index + 1, 2),
                };
            }
            return locations;
        }
        fn failing(_: *anyopaque, _: Allocator, _: ITextModel, _: Position, _: languages.ReferenceContext, _: CancellationToken) ![]languages.Location {
            return error.ProviderFailed;
        }
    };

    var model = try TestModel.init(testing.allocator, "value\nvalue\n", "typescript");
    defer model.deinit();
    var registry = registry_mod.LanguageFeatureRegistry(languages.ReferenceProvider).init(testing.allocator);
    defer registry.deinit();
    var context: u8 = 0;
    const failing_registration = try registry.register(.{ .language = "*" }, .{
        .context = &context,
        .provide_references = State.failing,
    });
    defer failing_registration.dispose();
    const registration = try registry.register(.{ .language = "*" }, .{
        .context = &context,
        .provide_references = State.references,
    });
    defer registration.dispose();

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const links = try getReferencesAtPosition(
        arena.allocator(),
        &registry,
        model.model,
        Position.init(1, 1),
        true,
        false,
        CancellationToken.None,
    );
    try testing.expectEqual(@as(usize, 1), links.len);
    try testing.expectEqualStrings("file:///tmp/test.ts", links[0].uri);
}
