// Port of SearchConfigurationModel in
// src/vs/workbench/contrib/searchEditor/browser/searchEditorModel.ts.
// The in-memory editor owns the submitted configuration. Widget buffers
// can change independently while results for an earlier search arrive.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Emitter = @import("../../../../base/common/event.zig").Emitter;

pub const Config = struct {
    query: []const u8 = "",
    includes: []const u8 = "",
    excludes: []const u8 = "",
    match_case: bool = false,
    whole_word: bool = false,
    regex: bool = false,
    use_excludes: bool = true,
    show_details: bool = false,
    context_lines: usize = 0,
};

pub const SearchConfigurationModel = struct {
    allocator: Allocator,
    config: Config,
    storage: []u8,
    on_config_did_update: Emitter(Config),

    pub fn init(allocator: Allocator, config: Config) !SearchConfigurationModel {
        var self: SearchConfigurationModel = .{
            .allocator = allocator,
            .config = config,
            .storage = &.{},
            .on_config_did_update = .init(allocator),
        };
        try self.assign(config);
        return self;
    }

    pub fn deinit(self: *SearchConfigurationModel) void {
        self.on_config_did_update.deinit();
        self.allocator.free(self.storage);
    }

    fn assign(self: *SearchConfigurationModel, config: Config) !void {
        const storage = try std.mem.concat(self.allocator, u8, &.{ config.query, config.includes, config.excludes });
        self.storage = storage;
        self.config = config;
        self.config.query = storage[0..config.query.len];
        const rest = storage[config.query.len..];
        self.config.includes = rest[0..config.includes.len];
        self.config.excludes = rest[config.includes.len..];
    }

    pub fn updateConfig(self: *SearchConfigurationModel, config: Config) !void {
        const previous = self.storage;
        try self.assign(config);
        defer self.allocator.free(previous);
        try self.on_config_did_update.fire(self.config);
    }
};
