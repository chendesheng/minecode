// Port of the default-configuration subset of
// `src/vs/platform/configuration/common/configurationRegistry.ts`.
//
// Upstream keeps a global registry of JSON schemas, default values, policy
// metadata and experiment overrides. This port keeps an owned registry of
// default settings documents and the configuration scope enum; schema
// validation, policy/experiment metadata, excluded properties and the Settings
// editor schema are not ported.

const std = @import("std");
const Allocator = std.mem.Allocator;
const configuration = @import("./configuration.zig");
const configurationModels = @import("./configurationModels.zig");
const Emitter = @import("../../../base/common/event.zig").Emitter;
const ConfigurationModel = configurationModels.ConfigurationModel;

pub const ConfigurationScope = configuration.ConfigurationScope;

/// Window-scoped counterpart of Registry.as(Extensions.Configuration).
/// The workspace configuration service owns the registered instance.
pub const configuration_registry_id = @import("../../instantiation/common/instantiation.zig").ServiceIdentifier(ConfigurationRegistry, "base.contributions.configuration");

/// Upstream derives a default from the first schema type when the property
/// does not declare one. An explicit JSON null remains an explicit default.
pub fn getDefaultValue(allocator: Allocator, value_type: ?[]const u8) std.json.Value {
    const kind = value_type orelse return .null;
    if (std.mem.eql(u8, kind, "boolean")) return .{ .bool = false };
    if (std.mem.eql(u8, kind, "integer") or std.mem.eql(u8, kind, "number")) return .{ .integer = 0 };
    if (std.mem.eql(u8, kind, "string")) return .{ .string = "" };
    if (std.mem.eql(u8, kind, "array")) return .{ .array = std.json.Array.init(allocator) };
    if (std.mem.eql(u8, kind, "object")) return .{ .object = .{} };
    return .null;
}

pub const PolicyValueDescription = *const fn (std.mem.Allocator, std.json.Value, std.json.Value) anyerror!?[]const u8;

/// OVERRIDE_PROPERTY_PATTERN: one or more nonempty bracketed identifiers.
pub fn isOverrideProperty(key: []const u8) bool {
    var rest = key;
    while (rest.len != 0) {
        if (rest[0] != '[') return false;
        const end = std.mem.indexOfScalar(u8, rest, ']') orelse return false;
        if (end == 1) return false;
        rest = rest[end + 1 ..];
    }
    return key.len != 0;
}

pub const PropertySchema = struct {
    minimum: ?f64 = null,
    maximum: ?f64 = null,
    any_of: ?std.json.Value = null,
    key: []const u8,
    value_types: ?[]const []const u8 = null,
    enum_values: ?[]const std.json.Value = null,
    enum_descriptions: ?[]const []const u8 = null,
    tags: ?[]const []const u8 = null,
    agents_window_default: ?std.json.Value = null,
    value_type: []const u8 = "object",
    default: ?std.json.Value = null,
    // Static declarations can supply structured JSON without a comptime allocator.
    default_json: ?[]const u8 = null,
    any_of_json: ?[]const u8 = null,
    items_json: ?[]const u8 = null,
    scope: ConfigurationScope = .WINDOW,
    restricted: bool = false,
    disallow_configuration_default: bool = false,
    policy: ?[]const u8 = null,
    policy_value_description: ?PolicyValueDescription = null,
    policy_reference: ?[]const u8 = null,
    policy_managed_settings: ?bool = null,
    policy_restricted_value: ?std.json.Value = null,
    included: bool = true,
    agent_host_key: ?[]const u8 = null,
    experiment_mode: ?[]const u8 = null,
    // UI metadata consumed by the Settings editor catalog
    // (`DefaultSettings.parseProperties`). See the upstream
    // `IConfigurationPropertySchema` fields in `configurationRegistry.ts`.
    title: ?[]const u8 = null,
    description: ?[]const u8 = null,
    markdown_description: ?[]const u8 = null,
    deprecation_message: ?[]const u8 = null,
    markdown_deprecation_message: ?[]const u8 = null,
    deprecation_message_severity: ?[]const u8 = null,
    deprecation_message_show_in_settings: bool = false,
    keywords: ?[]const []const u8 = null,
    enum_item_labels: ?[]const []const u8 = null,
    markdown_enum_descriptions: ?[]const []const u8 = null,
    order: ?i64 = null,
    edit_presentation: ?[]const u8 = null,
    unique_items: ?bool = null,
    items: ?std.json.Value = null,
    object_properties: ?std.json.Value = null,
    pattern_properties: ?std.json.Value = null,
    additional_properties: ?std.json.Value = null,
    property_names: ?std.json.Value = null,
    ignore_sync: bool = false,
    disallow_sync_ignore: bool = false,
};

/// A registered configuration node. Upstream passes an
/// `IConfigurationNode` to `registerConfiguration`; the terminal keeps the
/// node metadata on the properties so the settings catalog can recover the
/// owning section and extension without a global schema registry.
pub const ConfigurationNode = struct {
    id: []const u8,
    title: ?[]const u8 = null,
    order: ?i64 = null,
    extension_info: ?ExtensionSource = null,
    properties: []const PropertySchema = &.{},
};

pub const Property = struct {
    minimum: ?f64 = null,
    maximum: ?f64 = null,
    any_of: ?std.json.Value = null,
    value_types: ?[]const []const u8 = null,
    enum_values: ?[]const std.json.Value = null,
    enum_descriptions: ?[]const []const u8 = null,
    tags: ?[]const []const u8 = null,
    agents_window_default: ?std.json.Value = null,
    value_type: []const u8,
    default: std.json.Value = .null,
    scope: ConfigurationScope = .WINDOW,
    restricted: bool = false,
    disallow_configuration_default: bool = false,
    policy: ?[]const u8 = null,
    policy_value_description: ?PolicyValueDescription = null,
    policy_reference: ?[]const u8 = null,
    policy_managed_settings: ?bool = null,
    policy_restricted_value: ?std.json.Value = null,
    included: bool = true,
    agent_host_key: ?[]const u8 = null,
    experiment_mode: ?[]const u8 = null,
    default_value_source: ?ConfigurationDefaultSource = null,
    title: ?[]const u8 = null,
    description: ?[]const u8 = null,
    markdown_description: ?[]const u8 = null,
    deprecation_message: ?[]const u8 = null,
    markdown_deprecation_message: ?[]const u8 = null,
    deprecation_message_severity: ?[]const u8 = null,
    deprecation_message_show_in_settings: bool = false,
    keywords: ?[]const []const u8 = null,
    enum_item_labels: ?[]const []const u8 = null,
    markdown_enum_descriptions: ?[]const []const u8 = null,
    order: ?i64 = null,
    edit_presentation: ?[]const u8 = null,
    unique_items: ?bool = null,
    items: ?std.json.Value = null,
    object_properties: ?std.json.Value = null,
    pattern_properties: ?std.json.Value = null,
    additional_properties: ?std.json.Value = null,
    property_names: ?std.json.Value = null,
    ignore_sync: bool = false,
    disallow_sync_ignore: bool = false,
    section_id: ?[]const u8 = null,
    section_title: ?[]const u8 = null,
    section_order: ?i64 = null,
    extension_id: ?[]const u8 = null,
    extension_display_name: ?[]const u8 = null,
};

pub const AgentHostConfig = struct {
    key: []const u8,
};

pub const DefaultOverride = struct {
    key: []const u8,
    value: std.json.Value,
    source: ?ConfigurationDefaultSource = null,
};

pub const ConfigurationRegistry = struct {
    allocator: Allocator,
    arena: std.heap.ArenaAllocator,
    defaults: std.array_list.Managed(*ConfigurationModel),
    properties: std.StringHashMap(Property),
    policies: std.StringHashMap(void),
    policy_configurations: std.StringHashMap([]const u8),
    policy_reference_configurations: std.StringHashMap(std.ArrayList([]const u8)),
    base_defaults: std.StringHashMap(std.json.Value),
    contributions: std.array_list.Managed(Contribution),
    excluded_properties: std.StringHashMap(Property),
    agent_host_configurations: std.StringHashMap(AgentHostConfig),
    nodes: std.StringHashMap(std.ArrayList([]const u8)),
    /// First-registration order of the included properties. Upstream iterates
    /// the registry object it builds from the registration sequence; the
    /// settings catalog needs the same stable order.
    property_order: std.ArrayList([]const u8),
    on_did_update_configuration: Emitter([]const []const u8),

    const Contribution = struct {
        source: ?ConfigurationDefaultSource,
        entries: []const DefaultOverride,
    };

    pub fn init(allocator: Allocator) !*ConfigurationRegistry {
        const self = try allocator.create(ConfigurationRegistry);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .arena = std.heap.ArenaAllocator.init(allocator),
            .defaults = std.array_list.Managed(*ConfigurationModel).init(allocator),
            .properties = std.StringHashMap(Property).init(allocator),
            .policies = std.StringHashMap(void).init(allocator),
            .policy_configurations = std.StringHashMap([]const u8).init(allocator),
            .policy_reference_configurations = std.StringHashMap(std.ArrayList([]const u8)).init(allocator),
            .base_defaults = std.StringHashMap(std.json.Value).init(allocator),
            .contributions = std.array_list.Managed(Contribution).init(allocator),
            .excluded_properties = std.StringHashMap(Property).init(allocator),
            .agent_host_configurations = std.StringHashMap(AgentHostConfig).init(allocator),
            .nodes = std.StringHashMap(std.ArrayList([]const u8)).init(allocator),
            .property_order = .empty,
            .on_did_update_configuration = Emitter([]const []const u8).init(allocator),
        };
        return self;
    }

    pub fn deinit(self: *ConfigurationRegistry) void {
        for (self.defaults.items) |model| {
            model.deinit();
            self.allocator.destroy(model);
        }
        self.defaults.deinit();
        self.properties.deinit();
        self.policies.deinit();
        self.policy_configurations.deinit();
        var references = self.policy_reference_configurations.valueIterator();
        while (references.next()) |list| list.deinit(self.arena.allocator());
        self.policy_reference_configurations.deinit();
        self.base_defaults.deinit();
        self.contributions.deinit();
        self.excluded_properties.deinit();
        self.agent_host_configurations.deinit();
        var nodes = self.nodes.valueIterator();
        while (nodes.next()) |keys| keys.deinit(self.arena.allocator());
        self.nodes.deinit();
        self.property_order.deinit(self.allocator);
        self.on_did_update_configuration.deinit();
        self.arena.deinit();
        self.allocator.destroy(self);
    }

    fn cloneStrings(allocator: Allocator, values: ?[]const []const u8) !?[]const []const u8 {
        const strings = values orelse return null;
        const copy = try allocator.alloc([]const u8, strings.len);
        for (strings, copy) |value, *owned| owned.* = try allocator.dupe(u8, value);
        return copy;
    }

    fn cloneValues(arena: Allocator, values: ?[]const std.json.Value) !?[]const std.json.Value {
        const source = values orelse return null;
        const copy = try arena.alloc(std.json.Value, source.len);
        for (source, copy) |value, *owned| owned.* = try cloneValue(arena, value);
        return copy;
    }

    fn cloneOptString(allocator: Allocator, value: ?[]const u8) !?[]const u8 {
        return if (value) |text| try allocator.dupe(u8, text) else null;
    }

    /// Registers configuration properties. A property whose policy name was
    /// already registered is skipped (upstream logs and ignores it).
    pub fn registerConfiguration(self: *ConfigurationRegistry, id: []const u8, properties: []const PropertySchema) !void {
        return self.registerConfigurationNode(.{ .id = id, .properties = properties });
    }

    /// Registers a configuration node with its section metadata. The metadata
    /// is copied onto each property so `DefaultSettings` can rebuild the
    /// Settings editor groups without a global schema registry.
    pub fn registerConfigurationNode(self: *ConfigurationRegistry, node: ConfigurationNode) !void {
        const arena = self.arena.allocator();
        const node_entry = try self.nodes.getOrPut(try arena.dupe(u8, node.id));
        if (!node_entry.found_existing) node_entry.value_ptr.* = .empty;
        const section_title = try cloneOptString(arena, node.title);
        const extension_id = if (node.extension_info) |info| try arena.dupe(u8, info.id) else null;
        const extension_display_name = if (node.extension_info) |info| try cloneOptString(arena, info.display_name) else null;
        for (node.properties) |schema| {
            // A default-only placeholder does not own the property schema.
            // Reject a duplicate real property before recording its owner:
            // an extension point removal must never deregister another node.
            if (self.base_defaults.contains(schema.key) or self.excluded_properties.contains(schema.key)) continue;
            if (schema.policy != null and schema.policy_reference != null) continue;
            if (schema.policy) |policy| {
                if (self.policies.contains(policy)) continue;
                try self.policies.put(try arena.dupe(u8, policy), {});
                try self.policy_configurations.put(try arena.dupe(u8, policy), try arena.dupe(u8, schema.key));
            }
            if (schema.policy_reference) |reference| {
                const entry = try self.policy_reference_configurations.getOrPut(try arena.dupe(u8, reference));
                if (!entry.found_existing) entry.value_ptr.* = .empty;
                try entry.value_ptr.append(self.arena.allocator(), try arena.dupe(u8, schema.key));
            }
            try node_entry.value_ptr.append(self.arena.allocator(), try arena.dupe(u8, schema.key));
            const base_value = if (schema.default_json) |json| try std.json.parseFromSliceLeaky(std.json.Value, arena, json, .{}) else if (schema.default) |value| try cloneValue(arena, value) else getDefaultValue(arena, if (schema.value_types) |types| if (types.len > 0) types[0] else null else schema.value_type);
            const default_value = try cloneValue(arena, base_value);
            const property = Property{
                .minimum = schema.minimum,
                .maximum = schema.maximum,
                .any_of = if (schema.any_of_json) |json| try std.json.parseFromSliceLeaky(std.json.Value, arena, json, .{}) else if (schema.any_of) |value| try cloneValue(arena, value) else null,
                .value_type = try arena.dupe(u8, schema.value_type),
                .value_types = try cloneStrings(arena, schema.value_types),
                .enum_values = try cloneValues(arena, schema.enum_values),
                .enum_descriptions = try cloneStrings(arena, schema.enum_descriptions),
                .tags = try cloneStrings(arena, schema.tags),
                .agents_window_default = if (schema.agents_window_default) |value| try cloneValue(arena, value) else null,
                .default = default_value,
                .scope = schema.scope,
                .restricted = schema.restricted,
                .disallow_configuration_default = schema.disallow_configuration_default,
                .policy = if (schema.policy) |policy| try arena.dupe(u8, policy) else null,
                .policy_value_description = schema.policy_value_description,
                .policy_reference = if (schema.policy_reference) |reference| try arena.dupe(u8, reference) else null,
                .policy_managed_settings = schema.policy_managed_settings,
                .policy_restricted_value = if (schema.policy_restricted_value) |value| try cloneValue(arena, value) else null,
                .included = schema.included,
                .agent_host_key = if (schema.agent_host_key) |key| try arena.dupe(u8, key) else null,
                .experiment_mode = if (schema.experiment_mode) |mode| try arena.dupe(u8, mode) else null,
                .title = try cloneOptString(arena, schema.title),
                .description = try cloneOptString(arena, schema.description),
                .markdown_description = try cloneOptString(arena, schema.markdown_description),
                .deprecation_message = try cloneOptString(arena, schema.deprecation_message),
                .markdown_deprecation_message = try cloneOptString(arena, schema.markdown_deprecation_message),
                .deprecation_message_severity = try cloneOptString(arena, schema.deprecation_message_severity),
                .deprecation_message_show_in_settings = schema.deprecation_message_show_in_settings,
                .keywords = try cloneStrings(arena, schema.keywords),
                .enum_item_labels = try cloneStrings(arena, schema.enum_item_labels),
                .markdown_enum_descriptions = try cloneStrings(arena, schema.markdown_enum_descriptions),
                .order = schema.order,
                .edit_presentation = try cloneOptString(arena, schema.edit_presentation),
                .unique_items = schema.unique_items,
                .items = if (schema.items_json) |json| try std.json.parseFromSliceLeaky(std.json.Value, arena, json, .{}) else if (schema.items) |value| try cloneValue(arena, value) else null,
                .object_properties = if (schema.object_properties) |value| try cloneValue(arena, value) else null,
                .pattern_properties = if (schema.pattern_properties) |value| try cloneValue(arena, value) else null,
                .additional_properties = if (schema.additional_properties) |value| try cloneValue(arena, value) else null,
                .property_names = if (schema.property_names) |value| try cloneValue(arena, value) else null,
                .ignore_sync = schema.ignore_sync,
                .disallow_sync_ignore = schema.disallow_sync_ignore,
                .section_id = try arena.dupe(u8, node.id),
                .section_title = section_title,
                .section_order = node.order,
                .extension_id = extension_id,
                .extension_display_name = extension_display_name,
            };
            if (schema.included) {
                try self.property_order.append(self.allocator, try arena.dupe(u8, schema.key));
                try self.base_defaults.put(try arena.dupe(u8, schema.key), try cloneValue(arena, base_value));
                try self.properties.put(try arena.dupe(u8, schema.key), property);
            } else if (!self.excluded_properties.contains(schema.key)) {
                try self.excluded_properties.put(try arena.dupe(u8, schema.key), property);
            }
            if (schema.agent_host_key) |agent_key| {
                if (!self.agent_host_configurations.contains(agent_key)) {
                    try self.agent_host_configurations.put(try arena.dupe(u8, agent_key), .{ .key = try arena.dupe(u8, schema.key) });
                }
            }
        }
        var keys: std.ArrayList([]const u8) = .empty;
        for (node.properties) |schema| try keys.append(arena, schema.key);
        self.on_did_update_configuration.fire(keys.items) catch {};
    }

    /// Merges registered default overrides into the property defaults. Later
    /// object defaults merge recursively; a disallowing property is untouched.
    pub fn registerDefaultConfigurations(self: *ConfigurationRegistry, overrides: []const DefaultOverride) !void {
        return self.registerDefaultConfigurationsWithSource(overrides, null);
    }

    pub fn registerDefaultConfigurationsWithSource(self: *ConfigurationRegistry, overrides: []const DefaultOverride, source: ?ConfigurationDefaultSource) !void {
        const arena = self.arena.allocator();
        const owned_source = try cloneSource(arena, source);
        var entries = std.array_list.Managed(DefaultOverride).init(arena);
        for (overrides) |override_value| {
            try entries.append(.{
                .key = try arena.dupe(u8, override_value.key),
                .value = try cloneValue(arena, override_value.value),
                .source = owned_source,
            });
        }
        try self.contributions.append(.{ .source = owned_source, .entries = try entries.toOwnedSlice() });
        try self.rebuildDefaults();
        var keys: std.ArrayList([]const u8) = .empty;
        for (overrides) |override_value| try keys.append(arena, override_value.key);
        self.on_did_update_configuration.fire(keys.items) catch {};
    }

    pub fn hasDefaultConfigurations(self: *const ConfigurationRegistry, overrides: []const DefaultOverride, source: ?ConfigurationDefaultSource) bool {
        for (self.contributions.items) |contribution| {
            if (isConfigurationDefaultSourceEquals(contribution.source, source) and sameOverrides(contribution.entries, overrides)) return true;
        }
        return false;
    }

    /// The configuration extension point applies defaults before schemas in
    /// the same delta. Reapply the contributed overrides after schema changes.
    pub fn refreshDefaultOverrides(self: *ConfigurationRegistry) !void {
        try self.rebuildDefaults();
    }

    /// Removes the first contribution matching `overrides` (and source when
    /// given), then rebuilds the effective defaults.
    pub fn deregisterDefaultConfigurations(self: *ConfigurationRegistry, overrides: []const DefaultOverride, source: ?ConfigurationDefaultSource) !void {
        var index: usize = 0;
        while (index < self.contributions.items.len) : (index += 1) {
            const contribution = self.contributions.items[index];
            if (!isConfigurationDefaultSourceEquals(contribution.source, source)) continue;
            if (!sameOverrides(contribution.entries, overrides)) continue;
            _ = self.contributions.orderedRemove(index);
            try self.rebuildDefaults();
            var keys: std.ArrayList([]const u8) = .empty;
            for (overrides) |override_value| try keys.append(self.arena.allocator(), override_value.key);
            self.on_did_update_configuration.fire(keys.items) catch {};
            return;
        }
    }

    fn rebuildDefaults(self: *ConfigurationRegistry) !void {
        const arena = self.arena.allocator();
        var iterator = self.properties.iterator();
        while (iterator.next()) |entry| {
            if (self.base_defaults.get(entry.key_ptr.*)) |base| {
                entry.value_ptr.default = try cloneValue(arena, base);
            }
            entry.value_ptr.default_value_source = null;
        }
        // Drop properties that only existed because of default overrides.
        var removals: std.ArrayList([]const u8) = .empty;
        defer removals.deinit(self.allocator);
        iterator = self.properties.iterator();
        while (iterator.next()) |entry| {
            if (self.base_defaults.contains(entry.key_ptr.*)) continue;
            try removals.append(self.allocator, entry.key_ptr.*);
        }
        for (removals.items) |key| _ = self.properties.remove(key);

        for (self.contributions.items) |contribution| {
            for (contribution.entries) |override_value| {
                const entry = try self.properties.getOrPut(try arena.dupe(u8, override_value.key));
                if (!entry.found_existing) entry.value_ptr.* = .{ .value_type = "object", .default = .{ .object = .{} } };
                const property = entry.value_ptr;
                if (property.disallow_configuration_default) continue;
                if (contribution.source != null) property.default_value_source = contribution.source;
                switch (property.default) {
                    .object => {
                        if (override_value.value == .object) {
                            try mergeObjects(arena, &property.default, override_value.value);
                        } else {
                            property.default = try cloneValue(arena, override_value.value);
                        }
                    },
                    else => property.default = try cloneValue(arena, override_value.value),
                }
            }
        }
    }

    /// Snapshot of the registry's property/default-contribution state. The
    /// snapshot owns a detached registry; `restore` consumes it.
    pub const Snapshot = struct {
        registry: *ConfigurationRegistry,

        /// Discards a snapshot that will not be restored. Must not be called
        /// after `restore` (the snapshot's registry is consumed there).
        pub fn deinit(self: *Snapshot) void {
            self.registry.deinit();
            self.registry = undefined;
        }
    };

    pub fn record(self: *ConfigurationRegistry, allocator: Allocator) !Snapshot {
        const clone = try ConfigurationRegistry.init(allocator);
        errdefer clone.deinit();
        const arena = clone.arena.allocator();
        var properties = self.properties.iterator();
        while (properties.next()) |entry| {
            try clone.properties.put(try arena.dupe(u8, entry.key_ptr.*), try cloneProperty(arena, entry.value_ptr.*));
        }
        var excluded = self.excluded_properties.iterator();
        while (excluded.next()) |entry| {
            try clone.excluded_properties.put(try arena.dupe(u8, entry.key_ptr.*), try cloneProperty(arena, entry.value_ptr.*));
        }
        var bases = self.base_defaults.iterator();
        while (bases.next()) |entry| {
            try clone.base_defaults.put(try arena.dupe(u8, entry.key_ptr.*), try cloneValue(arena, entry.value_ptr.*));
        }
        var policies = self.policies.keyIterator();
        while (policies.next()) |key| try clone.policies.put(try arena.dupe(u8, key.*), {});
        var policy_configs = self.policy_configurations.iterator();
        while (policy_configs.next()) |entry| {
            try clone.policy_configurations.put(try arena.dupe(u8, entry.key_ptr.*), try arena.dupe(u8, entry.value_ptr.*));
        }
        var references = self.policy_reference_configurations.iterator();
        while (references.next()) |entry| {
            var keys: std.ArrayList([]const u8) = .empty;
            for (entry.value_ptr.items) |key| try keys.append(arena, try arena.dupe(u8, key));
            try clone.policy_reference_configurations.put(try arena.dupe(u8, entry.key_ptr.*), keys);
        }
        var agents = self.agent_host_configurations.iterator();
        while (agents.next()) |entry| {
            try clone.agent_host_configurations.put(try arena.dupe(u8, entry.key_ptr.*), .{ .key = try arena.dupe(u8, entry.value_ptr.key) });
        }
        var nodes = self.nodes.iterator();
        while (nodes.next()) |entry| {
            var keys: std.ArrayList([]const u8) = .empty;
            for (entry.value_ptr.items) |key| try keys.append(arena, try arena.dupe(u8, key));
            try clone.nodes.put(try arena.dupe(u8, entry.key_ptr.*), keys);
        }
        for (self.property_order.items) |key| {
            try clone.property_order.append(self.allocator, try arena.dupe(u8, key));
        }
        for (self.contributions.items) |contribution| {
            var entries = std.array_list.Managed(DefaultOverride).init(arena);
            for (contribution.entries) |entry| {
                try entries.append(.{
                    .key = try arena.dupe(u8, entry.key),
                    .value = try cloneValue(arena, entry.value),
                    .source = try cloneSource(arena, entry.source),
                });
            }
            try clone.contributions.append(.{ .source = try cloneSource(arena, contribution.source), .entries = try entries.toOwnedSlice() });
        }
        for (self.defaults.items) |model| {
            const cloned_model = try self.allocator.create(ConfigurationModel);
            cloned_model.* = try ConfigurationModel.merge(self.allocator, &.{model});
            try clone.defaults.append(cloned_model);
        }
        return .{ .registry = clone };
    }

    /// Replaces this registry's property/contribution state with a snapshot.
    /// The snapshot's registry is consumed.
    pub fn restore(self: *ConfigurationRegistry, snapshot: *Snapshot) !void {
        self.clearState();
        const clone = snapshot.registry;
        self.arena = clone.arena;
        self.properties = clone.properties;
        self.excluded_properties = clone.excluded_properties;
        self.base_defaults = clone.base_defaults;
        self.policies = clone.policies;
        self.policy_configurations = clone.policy_configurations;
        self.policy_reference_configurations = clone.policy_reference_configurations;
        self.agent_host_configurations = clone.agent_host_configurations;
        self.nodes = clone.nodes;
        self.property_order = clone.property_order;
        self.contributions = clone.contributions;
        self.defaults = clone.defaults;
        // The moved lists were allocated by the snapshot's arena allocator.
        // Rebind them to the (moved) arena so their allocator context is valid.
        var references = self.policy_reference_configurations.valueIterator();
        while (references.next()) |list| {
            var rebound: std.ArrayList([]const u8) = .empty;
            for (list.items) |key| try rebound.append(self.arena.allocator(), key);
            list.* = rebound;
        }
        var nodes = self.nodes.valueIterator();
        while (nodes.next()) |list| {
            var rebound: std.ArrayList([]const u8) = .empty;
            for (list.items) |key| try rebound.append(self.arena.allocator(), key);
            list.* = rebound;
        }
        self.allocator.destroy(clone);
        self.on_did_update_configuration.fire(&.{}) catch {};
    }

    fn clearState(self: *ConfigurationRegistry) void {
        for (self.defaults.items) |model| {
            model.deinit();
            self.allocator.destroy(model);
        }
        self.defaults.deinit();
        self.properties.deinit();
        self.excluded_properties.deinit();
        self.base_defaults.deinit();
        self.policies.deinit();
        self.policy_configurations.deinit();
        var references = self.policy_reference_configurations.valueIterator();
        while (references.next()) |list| list.deinit(self.arena.allocator());
        self.policy_reference_configurations.deinit();
        self.agent_host_configurations.deinit();
        var nodes = self.nodes.valueIterator();
        while (nodes.next()) |keys| keys.deinit(self.arena.allocator());
        self.nodes.deinit();
        self.property_order.deinit(self.allocator);
        self.contributions.deinit();
        self.arena.deinit();
        self.properties = std.StringHashMap(Property).init(self.allocator);
        self.excluded_properties = std.StringHashMap(Property).init(self.allocator);
        self.base_defaults = std.StringHashMap(std.json.Value).init(self.allocator);
        self.policies = std.StringHashMap(void).init(self.allocator);
        self.policy_configurations = std.StringHashMap([]const u8).init(self.allocator);
        self.policy_reference_configurations = std.StringHashMap(std.ArrayList([]const u8)).init(self.allocator);
        self.agent_host_configurations = std.StringHashMap(AgentHostConfig).init(self.allocator);
        self.nodes = std.StringHashMap(std.ArrayList([]const u8)).init(self.allocator);
        self.property_order = .empty;
        self.contributions = std.array_list.Managed(Contribution).init(self.allocator);
        self.defaults = std.array_list.Managed(*ConfigurationModel).init(self.allocator);
        self.arena = std.heap.ArenaAllocator.init(self.allocator);
    }

    fn cloneProperty(arena: Allocator, property: Property) !Property {
        return .{
            .minimum = property.minimum,
            .maximum = property.maximum,
            .any_of = if (property.any_of) |value| try cloneValue(arena, value) else null,
            .value_type = try arena.dupe(u8, property.value_type),
            .value_types = try cloneStrings(arena, property.value_types),
            .enum_values = try cloneValues(arena, property.enum_values),
            .enum_descriptions = try cloneStrings(arena, property.enum_descriptions),
            .tags = try cloneStrings(arena, property.tags),
            .agents_window_default = if (property.agents_window_default) |value| try cloneValue(arena, value) else null,
            .default = try cloneValue(arena, property.default),
            .scope = property.scope,
            .restricted = property.restricted,
            .disallow_configuration_default = property.disallow_configuration_default,
            .policy = try cloneOptString(arena, property.policy),
            .policy_value_description = property.policy_value_description,
            .policy_reference = try cloneOptString(arena, property.policy_reference),
            .policy_managed_settings = property.policy_managed_settings,
            .policy_restricted_value = if (property.policy_restricted_value) |value| try cloneValue(arena, value) else null,
            .included = property.included,
            .agent_host_key = try cloneOptString(arena, property.agent_host_key),
            .experiment_mode = try cloneOptString(arena, property.experiment_mode),
            .default_value_source = try cloneSource(arena, property.default_value_source),
            .title = try cloneOptString(arena, property.title),
            .description = try cloneOptString(arena, property.description),
            .markdown_description = try cloneOptString(arena, property.markdown_description),
            .deprecation_message = try cloneOptString(arena, property.deprecation_message),
            .markdown_deprecation_message = try cloneOptString(arena, property.markdown_deprecation_message),
            .deprecation_message_severity = try cloneOptString(arena, property.deprecation_message_severity),
            .deprecation_message_show_in_settings = property.deprecation_message_show_in_settings,
            .keywords = try cloneStrings(arena, property.keywords),
            .enum_item_labels = try cloneStrings(arena, property.enum_item_labels),
            .markdown_enum_descriptions = try cloneStrings(arena, property.markdown_enum_descriptions),
            .order = property.order,
            .edit_presentation = try cloneOptString(arena, property.edit_presentation),
            .unique_items = property.unique_items,
            .items = if (property.items) |value| try cloneValue(arena, value) else null,
            .object_properties = if (property.object_properties) |value| try cloneValue(arena, value) else null,
            .pattern_properties = if (property.pattern_properties) |value| try cloneValue(arena, value) else null,
            .additional_properties = if (property.additional_properties) |value| try cloneValue(arena, value) else null,
            .property_names = if (property.property_names) |value| try cloneValue(arena, value) else null,
            .ignore_sync = property.ignore_sync,
            .disallow_sync_ignore = property.disallow_sync_ignore,
            .section_id = try cloneOptString(arena, property.section_id),
            .section_title = try cloneOptString(arena, property.section_title),
            .section_order = property.section_order,
            .extension_id = try cloneOptString(arena, property.extension_id),
            .extension_display_name = try cloneOptString(arena, property.extension_display_name),
        };
    }

    fn cloneSource(arena: Allocator, source: ?ConfigurationDefaultSource) !?ConfigurationDefaultSource {
        const value = source orelse return null;
        return switch (value) {
            .string => |string| .{ .string = try arena.dupe(u8, string) },
            .extension => |extension| .{ .extension = .{ .id = try arena.dupe(u8, extension.id), .display_name = if (extension.display_name) |name| try arena.dupe(u8, name) else null } },
        };
    }

    pub fn getConfigurationProperties(self: *ConfigurationRegistry) *std.StringHashMap(Property) {
        return &self.properties;
    }

    pub const OrderedProperty = struct {
        key: []const u8,
        property: *const Property,
    };

    /// Registered included properties in first-registration order, skipping
    /// keys removed by deregistration or by default-only property cleanup.
    /// The caller owns the returned slice.
    pub fn getConfigurationPropertiesInOrder(self: *ConfigurationRegistry, allocator: Allocator) ![]OrderedProperty {
        var result = std.array_list.Managed(OrderedProperty).init(allocator);
        errdefer result.deinit();
        for (self.property_order.items) |key| {
            const property = self.properties.getPtr(key) orelse continue;
            try result.append(.{ .key = key, .property = property });
        }
        return result.toOwnedSlice();
    }

    pub fn getExcludedConfigurationProperties(self: *ConfigurationRegistry) *std.StringHashMap(Property) {
        return &self.excluded_properties;
    }

    pub fn getAgentHostSyncConfigurations(self: *ConfigurationRegistry) *std.StringHashMap(AgentHostConfig) {
        return &self.agent_host_configurations;
    }

    /// Flattened registered default overrides (borrowed from the registry).
    pub fn getRegisteredDefaultConfigurations(self: *ConfigurationRegistry, allocator: Allocator) ![]DefaultOverride {
        var result = std.array_list.Managed(DefaultOverride).init(allocator);
        errdefer result.deinit();
        for (self.contributions.items) |contribution| try result.appendSlice(contribution.entries);
        return result.toOwnedSlice();
    }

    /// Removes every property contributed by the node id.
    pub fn deregisterConfigurations(self: *ConfigurationRegistry, id: []const u8) void {
        const keys = self.nodes.get(id) orelse return;
        for (keys.items) |key| {
            _ = self.properties.remove(key);
            _ = self.excluded_properties.remove(key);
            _ = self.base_defaults.remove(key);
        }
        var agents = self.agent_host_configurations.iterator();
        var removed_agents: std.ArrayList([]const u8) = .empty;
        defer removed_agents.deinit(self.allocator);
        while (agents.next()) |entry| {
            for (keys.items) |key| {
                if (std.mem.eql(u8, entry.value_ptr.key, key)) removed_agents.append(self.allocator, entry.key_ptr.*) catch break;
            }
        }
        for (removed_agents.items) |key| _ = self.agent_host_configurations.remove(key);
        // Policy owner entries and reference keys point at this node's settings.
        var removed_policies: std.ArrayList([]const u8) = .empty;
        defer removed_policies.deinit(self.allocator);
        var owners = self.policy_configurations.iterator();
        while (owners.next()) |entry| {
            for (keys.items) |key| {
                if (std.mem.eql(u8, entry.value_ptr.*, key)) removed_policies.append(self.allocator, entry.key_ptr.*) catch break;
            }
        }
        for (removed_policies.items) |policy| {
            _ = self.policy_configurations.remove(policy);
            _ = self.policies.remove(policy);
        }
        var references = self.policy_reference_configurations.iterator();
        while (references.next()) |entry| {
            var index: usize = 0;
            while (index < entry.value_ptr.items.len) {
                var remove = false;
                for (keys.items) |key| {
                    if (std.mem.eql(u8, entry.value_ptr.items[index], key)) {
                        remove = true;
                        break;
                    }
                }
                if (remove) {
                    _ = entry.value_ptr.orderedRemove(index);
                } else {
                    index += 1;
                }
            }
        }
        var order_index: usize = 0;
        while (order_index < self.property_order.items.len) {
            var remove = false;
            for (keys.items) |key| {
                if (std.mem.eql(u8, self.property_order.items[order_index], key)) {
                    remove = true;
                    break;
                }
            }
            if (remove) {
                _ = self.property_order.orderedRemove(order_index);
            } else {
                order_index += 1;
            }
        }
        _ = self.nodes.remove(id);
        self.on_did_update_configuration.fire(keys.items) catch {};
    }

    pub fn getPolicyConfigurations(self: *ConfigurationRegistry) *std.StringHashMap([]const u8) {
        return &self.policy_configurations;
    }

    pub fn getPolicyReferenceConfigurations(self: *ConfigurationRegistry) *std.StringHashMap(std.ArrayList([]const u8)) {
        return &self.policy_reference_configurations;
    }

    /// Registers a JSON settings document as configuration defaults. Later
    /// registrations override earlier ones, matching upstream's
    /// default-configuration contribution order.
    pub fn registerDefaultsJson(self: *ConfigurationRegistry, text: []const u8) !void {
        const model = try self.allocator.create(ConfigurationModel);
        errdefer self.allocator.destroy(model);
        model.* = try ConfigurationModel.fromJson(self.allocator, text);
        errdefer model.deinit();
        try self.defaults.append(model);
        self.on_did_update_configuration.fire(&.{}) catch {};
    }

    /// Produces the merged default model. The caller owns the returned model.
    ///
    /// Registered configuration properties contribute their `default` values
    /// too: upstream's default configuration is the merged property defaults,
    /// not only the JSON fragments registered with `registerDefaultsJson`.
    pub fn buildDefaultModel(self: *const ConfigurationRegistry, allocator: Allocator) !ConfigurationModel {
        var models = std.array_list.Managed(*const ConfigurationModel).init(allocator);
        defer models.deinit();
        for (self.defaults.items) |model| try models.append(model);

        var property_model: ?ConfigurationModel = null;
        defer if (property_model) |*model| model.deinit();
        if (self.properties.count() > 0) {
            var arena = std.heap.ArenaAllocator.init(allocator);
            defer arena.deinit();
            const scratch = arena.allocator();
            var raw: std.json.ObjectMap = .empty;
            var iterator = self.properties.iterator();
            while (iterator.next()) |entry| {
                try raw.put(scratch, entry.key_ptr.*, entry.value_ptr.default);
            }
            property_model = try ConfigurationModel.fromValue(allocator, .{ .object = raw });
            try models.append(&property_model.?);
        }
        return ConfigurationModel.merge(allocator, models.items);
    }
};

fn sameOverrides(a: []const DefaultOverride, b: []const DefaultOverride) bool {
    if (a.len != b.len) return false;
    for (a, b) |left, right| {
        if (!std.mem.eql(u8, left.key, right.key)) return false;
        if (!valueEquals(left.value, right.value)) return false;
    }
    return true;
}

fn valueEquals(a: std.json.Value, b: std.json.Value) bool {
    if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
    return switch (a) {
        .null => true,
        .bool => |value| value == b.bool,
        .integer => |value| value == b.integer,
        .float => |value| value == b.float,
        .number_string => |value| std.mem.eql(u8, value, b.number_string),
        .string => |value| std.mem.eql(u8, value, b.string),
        .array => |array| blk: {
            if (array.items.len != b.array.items.len) break :blk false;
            for (array.items, b.array.items) |item_a, item_b| {
                if (!valueEquals(item_a, item_b)) break :blk false;
            }
            break :blk true;
        },
        .object => |object| blk: {
            if (object.count() != b.object.count()) break :blk false;
            var iterator = object.iterator();
            while (iterator.next()) |entry| {
                const other = b.object.get(entry.key_ptr.*) orelse break :blk false;
                if (!valueEquals(entry.value_ptr.*, other)) break :blk false;
            }
            break :blk true;
        },
    };
}

fn cloneValue(arena: Allocator, value: std.json.Value) !std.json.Value {
    return switch (value) {
        .object => |object| blk: {
            var result = std.json.ObjectMap{};
            var iterator = object.iterator();
            while (iterator.next()) |entry| {
                try result.put(arena, try arena.dupe(u8, entry.key_ptr.*), try cloneValue(arena, entry.value_ptr.*));
            }
            break :blk .{ .object = result };
        },
        .array => |array| blk: {
            var result = std.json.Array.init(arena);
            for (array.items) |item| try result.append(try cloneValue(arena, item));
            break :blk .{ .array = result };
        },
        .string => |text| .{ .string = try arena.dupe(u8, text) },
        .number_string => |text| .{ .number_string = try arena.dupe(u8, text) },
        else => value,
    };
}

fn mergeObjects(arena: Allocator, target: *std.json.Value, source: std.json.Value) !void {
    var iterator = source.object.iterator();
    while (iterator.next()) |entry| {
        const existing = target.object.getPtr(entry.key_ptr.*);
        if (existing) |value| {
            if (value.* == .object and entry.value_ptr.* == .object) {
                try mergeObjects(arena, value, entry.value_ptr.*);
            } else {
                value.* = try cloneValue(arena, entry.value_ptr.*);
            }
        } else {
            try target.object.put(arena, try arena.dupe(u8, entry.key_ptr.*), try cloneValue(arena, entry.value_ptr.*));
        }
    }
}

/// The defaults registered by the terminal workbench. `explorer.excludeGitIgnore`
/// is on by default here: the Explorer hid `.gitignore` entries before the
/// configuration service existed, and the TUI keeps that behavior unless the
/// user disables it in settings. `files.exclude` matches VS Code's default VCS
/// and OS metadata excludes.
pub const tui_defaults_json =
    \\{
    \\  "files": {
    \\    "exclude": {
    \\      "**/.git": true,
    \\      "**/.svn": true,
    \\      "**/.hg": true,
    \\      "**/.jj": true,
    \\      "**/.DS_Store": true,
    \\      "**/Thumbs.db": true
    \\    },
    \\    "watcherExclude": {
    \\      ".git/objects/**": true,
    \\      ".git/subtree-cache/**": true,
    \\      ".hg/store/**": true,
    \\      "*/.git/objects/**": true,
    \\      "*/.git/subtree-cache/**": true,
    \\      "*/.hg/store/**": true
    \\    },
    \\    "watcherInclude": []
    \\  },
    \\  "workbench": {
    \\    "tree": {
    \\      "indent": 2,
    \\      "renderIndentGuides": "onHover",
    \\      "enableStickyScroll": true,
    \\      "stickyScrollMaxItemCount": 7
    \\    }
    \\  },
    \\  "explorer": {
    \\    "excludeGitIgnore": true
    \\  },
    \\  "git": {
    \\    "enabled": true,
    \\    "path": null,
    \\    "countBadge": "all"
    \\  },
    \\  "scm": {
    \\    "diffDecorations": "all",
    \\    "diffDecorationsGutterWidth": 3,
    \\    "diffDecorationsGutterVisibility": "always",
    \\    "diffDecorationsGutterPattern": {
    \\      "added": false,
    \\      "modified": true
    \\    },
    \\    "diffDecorationsIgnoreTrimWhitespace": false,
    \\    "countBadge": "all"
    \\  },
    \\  "diffEditor": {
    \\    "ignoreTrimWhitespace": true,
    \\    "renderSideBySide": true,
    \\    "renderIndicators": true,
    \\    "renderOverviewRuler": true,
    \\    "enableSplitViewResizing": true,
    \\    "splitViewDefaultRatio": 0.5,
    \\    "maxComputationTime": 5000,
    \\    "maxFileSize": 50,
    \\    "diffAlgorithm": "advanced",
    \\    "experimental": {
    \\      "showMoves": false
    \\    }
    \\  }
    \\}
;

test "ConfigurationRegistry: later defaults win and build a merged model" {
    const allocator = std.testing.allocator;
    const registry = try ConfigurationRegistry.init(allocator);
    defer registry.deinit();

    try registry.registerDefaultsJson("{\"editor.tabSize\": 4}");
    try registry.registerDefaultsJson("{\"editor.tabSize\": 2, \"files.eol\": \"\\n\"}");

    var model = try registry.buildDefaultModel(allocator);
    defer model.deinit();

    try std.testing.expectEqual(@as(i64, 2), model.getValue("editor.tabSize").?.integer);
    try std.testing.expectEqualStrings("\n", model.getValue("files.eol").?.string);
}

test "ConfigurationRegistry: terminal defaults hide VCS metadata and ignore files" {
    const allocator = std.testing.allocator;
    const registry = try ConfigurationRegistry.init(allocator);
    defer registry.deinit();
    try registry.registerDefaultsJson(tui_defaults_json);

    var model = try registry.buildDefaultModel(allocator);
    defer model.deinit();

    try std.testing.expect(model.getValue("explorer.excludeGitIgnore").?.bool);
    const exclude = model.getValue("files.exclude").?;
    try std.testing.expect(exclude.object.get("**/.git").?.bool);
    try std.testing.expect(exclude.object.get("**/.DS_Store").?.bool);
    const watcher_exclude = model.getValue("files.watcherExclude").?;
    try std.testing.expect(watcher_exclude.object.get(".git/objects/**").?.bool);
    try std.testing.expect(watcher_exclude.object.get("*/.git/objects/**").?.bool);
    try std.testing.expectEqual(@as(usize, 0), model.getValue("files.watcherInclude").?.array.items.len);
    try std.testing.expect(model.getValue("git.enabled").?.bool);
    try std.testing.expectEqualStrings("all", model.getValue("scm.diffDecorations").?.string);
    try std.testing.expectEqual(@as(i64, 3), model.getValue("scm.diffDecorationsGutterWidth").?.integer);
    try std.testing.expect(model.getValue("scm.diffDecorationsGutterPattern").?.object.get("modified").?.bool);
    try std.testing.expect(model.getValue("diffEditor.ignoreTrimWhitespace").?.bool);
    try std.testing.expectEqual(@as(i64, 50), model.getValue("diffEditor.maxFileSize").?.integer);
    try std.testing.expectEqualStrings("advanced", model.getValue("diffEditor.diffAlgorithm").?.string);
}

test "ConfigurationRegistry: keeps registration order and node metadata" {
    const allocator = std.testing.allocator;
    const registry = try ConfigurationRegistry.init(allocator);
    defer registry.deinit();

    try registry.registerConfigurationNode(.{
        .id = "editor",
        .title = "Text Editor",
        .order = 1,
        .properties = &.{
            .{ .key = "editor.fontSize", .value_type = "number", .description = "Controls the font size." },
            .{ .key = "editor.fontFamily", .value_type = "string", .description = "Controls the font family." },
        },
    });
    try registry.registerConfiguration("files", &.{
        .{ .key = "files.autoSave", .value_type = "string", .enum_values = &.{ .{ .string = "off" }, .{ .string = "afterDelay" } } },
    });

    const ordered = try registry.getConfigurationPropertiesInOrder(allocator);
    defer allocator.free(ordered);
    try std.testing.expectEqual(@as(usize, 3), ordered.len);
    try std.testing.expectEqualStrings("editor.fontSize", ordered[0].key);
    try std.testing.expectEqualStrings("editor.fontFamily", ordered[1].key);
    try std.testing.expectEqualStrings("files.autoSave", ordered[2].key);
    try std.testing.expectEqualStrings("Text Editor", ordered[0].property.section_title.?);
    try std.testing.expectEqual(@as(?i64, 1), ordered[0].property.section_order);
    try std.testing.expectEqualStrings("editor", ordered[0].property.section_id.?);
    try std.testing.expectEqualStrings("Controls the font size.", ordered[0].property.description.?);

    // Snapshot/restore keeps the ordered catalog.
    var snapshot = try registry.record(allocator);
    var snapshot_live = true;
    defer if (snapshot_live) snapshot.deinit();
    registry.deregisterConfigurations("editor");
    const after_deregister = try registry.getConfigurationPropertiesInOrder(allocator);
    defer allocator.free(after_deregister);
    try std.testing.expectEqual(@as(usize, 1), after_deregister.len);
    try registry.restore(&snapshot);
    snapshot_live = false;
    const restored = try registry.getConfigurationPropertiesInOrder(allocator);
    defer allocator.free(restored);
    try std.testing.expectEqual(@as(usize, 3), restored.len);
    try std.testing.expectEqualStrings("editor.fontSize", restored[0].key);
}

pub const ExtensionSource = struct {
    id: []const u8,
    display_name: ?[]const u8 = null,
};

pub const ConfigurationDefaultSource = union(enum) {
    string: []const u8,
    extension: ExtensionSource,
};

/// Port of `isConfigurationDefaultSourceEquals`: same kind and value/id.
pub fn isConfigurationDefaultSourceEquals(a: ?ConfigurationDefaultSource, b: ?ConfigurationDefaultSource) bool {
    if (a == null and b == null) return true;
    if (a == null or b == null) return false;
    return switch (a.?) {
        .string => |value| switch (b.?) {
            .string => |other| std.mem.eql(u8, value, other),
            else => false,
        },
        .extension => |value| switch (b.?) {
            .extension => |other| std.mem.eql(u8, value.id, other.id),
            else => false,
        },
    };
}
