// Port of the single-file OutputChannel and OutputService ownership in
// `src/vs/workbench/contrib/output/browser/outputServices.ts`.
// The native view is a separate contribution. File-backed descriptors are owned
// here and file/log registration events update the active model. Each channel
// owns a shared `EditorDocument` with the upstream output/log language and
// mirrors its append/replace/clear buffer into it; the view projects that
// document through the ported editor pane. Channel registration/removal
// events drive the switch-output menu, and log-channel level accessors
// delegate to `FileLoggerService` resources.
const std = @import("std");
const views_mod = @import("../../../services/views/common/viewsService.zig");
const output = @import("../../../services/output/common/output.zig");
const files = @import("../../../../platform/files/common/files.zig");
const FileLoggerService = @import("../../../../platform/log/common/fileLog.zig").FileLoggerService;
const FileOutputChannelModel = @import("../common/outputChannelModel.zig").FileOutputChannelModel;
const EditorDocument = @import("../../../../editor/common/services/editorDocument.zig").EditorDocument;
const LanguageCatalog = @import("../../../../editor/common/services/languageCatalog.zig").LanguageCatalog;
const Emitter = @import("../../../../base/common/event.zig").Emitter;
const log = @import("../../../../platform/log/common/log.zig");
const std_uri = @import("../../../../base/common/stdUri.zig");
const Allocator = std.mem.Allocator;

pub const OutputChannel = struct {
    arena: std.heap.ArenaAllocator,
    descriptor: output.IOutputChannelDescriptor,
    model: FileOutputChannelModel,
    /// Shared editor model for this channel, mirroring the upstream output
    /// channel model's `ITextModel`. It outlives the Output view.
    document: *EditorDocument,
    service: *OutputService,
    synced_len: usize = 0,
    synced_gen: u64 = 0,

    pub fn interface(self: *OutputChannel) output.IOutputChannel {
        return .{ .id = self.descriptor.id, .label = self.descriptor.label, .source = self.descriptor.source, .context = self, .clear_fn = clear };
    }

    fn clear(context: *anyopaque) !void {
        const channel: *OutputChannel = @ptrCast(@alignCast(context));
        try channel.service.clearChannel(channel.descriptor.id);
    }
};

pub const OutputService = struct {
    allocator: Allocator,
    io: std.Io,
    files_service: files.IFileService,
    loggers: *FileLoggerService,
    language_catalog: ?*const LanguageCatalog = null,
    channels: std.ArrayList(*OutputChannel) = .empty,
    active: ?*OutputChannel = null,
    views: ?views_mod.IViewsService = null,
    visibility_listener: ?usize = null,
    visible: bool = false,
    filter_text: ?[]u8 = null,
    filter_trace: bool = true,
    filter_debug: bool = true,
    filter_info: bool = true,
    filter_warning: bool = true,
    filter_error: bool = true,
    on_did_change: Emitter(void),
    on_active_output_channel: Emitter(void),
    on_visible_channel: Emitter(void),
    on_did_register_channel: Emitter([]const u8),
    on_did_remove_channel: Emitter([]const u8),
    file_listener: ?usize = null,
    logger_listener: ?usize = null,

    pub fn init(allocator: Allocator, io: std.Io, service: files.IFileService, loggers: *FileLoggerService) OutputService {
        return .{
            .allocator = allocator,
            .io = io,
            .files_service = service,
            .loggers = loggers,
            .on_did_change = .init(allocator),
            .on_active_output_channel = .init(allocator),
            .on_visible_channel = .init(allocator),
            .on_did_register_channel = .init(allocator),
            .on_did_remove_channel = .init(allocator),
        };
    }

    /// The workbench language catalog is created after the output service so
    /// the task/extension channels can be registered first. Bind it once and
    /// re-apply each channel document's output language.
    pub fn bindLanguageCatalog(self: *OutputService, catalog: *const LanguageCatalog) void {
        self.language_catalog = catalog;
        for (self.channels.items) |channel| {
            channel.document.setLanguageCatalog(catalog) catch {};
            self.applyChannelLanguage(channel) catch {};
        }
    }

    pub fn interface(self: *OutputService) output.IOutputService {
        return .{
            .allocator = self.allocator,
            .context = self,
            .get_active_channel = getActiveChannel,
            .get_channel_descriptors = descriptorsFn,
            .get_channel_descriptor = descriptorFn,
            .show_channel = show,
            .save_output_as = saveOutputAs,
            .set_filter_text = filter,
            .set_filter_level = setLevel,
            .filter_level_enabled = levelEnabled,
            .can_set_log_level = canSetLogLevelFn,
            .get_log_level = getLogLevelFn,
            .set_log_level = setLogLevelFn,
        };
    }

    fn fromContext(context: *anyopaque) *OutputService {
        return @ptrCast(@alignCast(context));
    }

    fn getActiveChannel(context: *anyopaque) ?output.IOutputChannel {
        const active = fromContext(context).active orelse return null;
        return active.interface();
    }

    fn descriptorsFn(context: *anyopaque, allocator: Allocator) ![]output.IOutputChannelDescriptor {
        return fromContext(context).getChannelDescriptors(allocator);
    }

    fn descriptorFn(context: *anyopaque, id: []const u8) ?output.IOutputChannelDescriptor {
        return fromContext(context).getChannelDescriptor(id);
    }

    fn show(context: *anyopaque, id: []const u8, preserve_focus: bool) !bool {
        return fromContext(context).showChannel(id, preserve_focus);
    }

    fn saveOutputAs(context: *anyopaque, path: std.Uri, id: []const u8) !void {
        const self = fromContext(context);
        const channel = self.getChannel(id) orelse return;
        try self.files_service.writeFile(path, channel.model.content, .{ .create = true, .overwrite = true });
    }

    fn filter(context: *anyopaque, text: []const u8) !void {
        try fromContext(context).setFilterText(text);
    }

    fn setLevel(context: *anyopaque, level: OutputLogLevel, enabled: bool) void {
        fromContext(context).setFilterLevel(level, enabled);
    }

    fn levelEnabled(context: *anyopaque, level: OutputLogLevel) bool {
        return fromContext(context).filterLevelEnabled(level);
    }

    fn canSetLogLevelFn(context: *anyopaque, channel: output.IOutputChannelDescriptor) bool {
        return fromContext(context).canSetLogLevel(channel);
    }

    fn getLogLevelFn(context: *anyopaque, channel: output.IOutputChannelDescriptor) ?log.LogLevel {
        return fromContext(context).getLogLevel(channel);
    }

    fn setLogLevelFn(context: *anyopaque, channel: output.IOutputChannelDescriptor, level: log.LogLevel) void {
        fromContext(context).setLogLevel(channel, level);
    }

    pub fn attach(self: *OutputService) !void {
        self.file_listener = try self.files_service.on_did_files_change.listen(self, onFilesChanged);
        errdefer self.files_service.on_did_files_change.unlisten(self.file_listener.?);
        self.logger_listener = try self.loggers.on_did_change_loggers.listen(self, onLoggersChanged);
        errdefer self.loggers.on_did_change_loggers.unlisten(self.logger_listener.?);
        try self.syncLoggers();
    }

    pub fn attachViews(self: *OutputService, views: views_mod.IViewsService) !void {
        self.detachViews();
        if (views.on_did_change_view_visibility) |event| {
            self.visibility_listener = try event.listen(self, onViewVisibilityChanged);
        }
        self.views = views;
        self.setVisible(views.isViewVisible(output.OUTPUT_VIEW_ID));
    }

    pub fn detachViews(self: *OutputService) void {
        if (self.visibility_listener) |listener| self.views.?.on_did_change_view_visibility.?.unlisten(listener);
        self.visibility_listener = null;
        self.views = null;
        self.setVisible(false);
    }

    fn onViewVisibilityChanged(event: views_mod.ViewVisibilityChange, self: *OutputService) !void {
        if (std.mem.eql(u8, event.id, output.OUTPUT_VIEW_ID)) self.setVisible(event.visible);
    }

    pub fn deinit(self: *OutputService) void {
        self.detachViews();
        if (self.file_listener) |id| self.files_service.on_did_files_change.unlisten(id);
        if (self.logger_listener) |id| self.loggers.on_did_change_loggers.unlisten(id);
        for (self.channels.items) |channel| self.destroy(channel);
        self.channels.deinit(self.allocator);
        if (self.filter_text) |text| self.allocator.free(text);
        self.on_did_change.deinit();
        self.on_active_output_channel.deinit();
        self.on_visible_channel.deinit();
        self.on_did_register_channel.deinit();
        self.on_did_remove_channel.deinit();
    }

    fn destroy(self: *OutputService, channel: *OutputChannel) void {
        channel.model.deinit();
        channel.document.release();
        channel.arena.deinit();
        self.allocator.destroy(channel);
    }

    fn applyChannelLanguage(self: *OutputService, channel: *OutputChannel) !void {
        const id = output.outputLanguageId(channel.descriptor);
        if (self.language_catalog != null and !channel.document.language_service.isRegisteredLanguageId(id)) {
            try channel.document.setLanguage("plaintext");
            try channel.document.applyLanguageConfiguration("plaintext");
            return;
        }
        try channel.document.setLanguage(id);
        try channel.document.applyLanguageConfiguration(id);
    }

    /// Mirrors buffer mutations into the channel's shared editor document.
    /// Appends extend the existing model directly in O(delta) without
    /// materializing the full `TextModel`; clears, replacements, and file
    /// rotations replace the full range.
    fn syncChannelDocument(self: *OutputService, channel: *OutputChannel) !void {
        _ = self;
        const target = channel.model.content;
        if (channel.synced_gen == channel.model.replace_gen) {
            if (target.len == channel.synced_len) return;
            if (target.len > channel.synced_len) {
                try channel.document.appendGeneratedContents(target[channel.synced_len..]);
                channel.synced_len = target.len;
                return;
            }
        }
        _ = try channel.document.replaceGeneratedContents(target);
        channel.synced_gen = channel.model.replace_gen;
        channel.synced_len = target.len;
    }

    pub fn setFilterText(self: *OutputService, text: []const u8) !void {
        if (self.filter_text) |old| self.allocator.free(old);
        self.filter_text = if (text.len == 0) null else try self.allocator.dupe(u8, text);
        try self.on_did_change.fire({});
    }

    pub fn filterText(self: *const OutputService) ?[]const u8 {
        return self.filter_text;
    }

    pub fn setFilterLevel(self: *OutputService, level: OutputLogLevel, enabled: bool) void {
        switch (level) {
            .trace => {
                self.filter_trace = enabled;
            },
            .debug => {
                self.filter_debug = enabled;
            },
            .info => {
                self.filter_info = enabled;
            },
            .warning => {
                self.filter_warning = enabled;
            },
            .error_level => {
                self.filter_error = enabled;
            },
        }
        self.on_did_change.fire({}) catch {};
    }

    pub fn filterLevelEnabled(self: *const OutputService, level: OutputLogLevel) bool {
        return switch (level) {
            .trace => self.filter_trace,
            .debug => self.filter_debug,
            .info => self.filter_info,
            .warning => self.filter_warning,
            .error_level => self.filter_error,
        };
    }

    pub fn matchesLine(self: *const OutputService, line: []const u8) bool {
        return matchesOutputFilters(.{
            .text = self.filter_text,
            .trace = self.filter_trace,
            .debug = self.filter_debug,
            .info = self.filter_info,
            .warning = self.filter_warning,
            .error_level = self.filter_error,
        }, line);
    }

    pub fn getChannel(self: *OutputService, id: []const u8) ?*OutputChannel {
        for (self.channels.items) |channel| if (std.mem.eql(u8, channel.descriptor.id, id)) return channel;
        return null;
    }

    pub fn getChannelDescriptors(self: *const OutputService, allocator: Allocator) ![]output.IOutputChannelDescriptor {
        const descriptors = try allocator.alloc(output.IOutputChannelDescriptor, self.channels.items.len);
        for (self.channels.items, descriptors) |channel, *descriptor| descriptor.* = channel.descriptor;
        return descriptors;
    }

    pub fn getChannelDescriptor(self: *const OutputService, id: []const u8) ?output.IOutputChannelDescriptor {
        for (self.channels.items) |channel| {
            if (std.mem.eql(u8, channel.descriptor.id, id)) return channel.descriptor;
        }
        return null;
    }

    /// Upstream `OutputService.canSetLogLevel`: log channels can change their
    /// level, except the telemetry log.
    pub fn canSetLogLevel(self: *const OutputService, channel: output.IOutputChannelDescriptor) bool {
        _ = self;
        return channel.log and !std.mem.eql(u8, channel.id, "telemetry");
    }

    pub fn getLogLevel(self: *OutputService, channel: output.IOutputChannelDescriptor) ?log.LogLevel {
        if (!channel.log) return null;
        const source = channel.source orelse return null;
        return self.loggers.getLogLevel(source) catch null;
    }

    pub fn setLogLevel(self: *OutputService, channel: output.IOutputChannelDescriptor, level: log.LogLevel) void {
        if (!channel.log) return;
        const source = channel.source orelse return;
        _ = self.loggers.setLogLevel(source, level) catch {};
    }

    /// Appends to a source-less channel. File-backed channels receive their
    /// content through `update(.Append)`, matching upstream's delegated model.
    pub fn append(self: *OutputService, id: []const u8, bytes: []const u8) !void {
        const channel = self.getChannel(id) orelse return;
        try channel.model.append(bytes);
        try self.syncChannelDocument(channel);
        if (channel == self.active) try self.on_did_change.fire({});
    }

    pub fn clearChannel(self: *OutputService, id: []const u8) !void {
        const channel = self.getChannel(id) orelse return;
        try channel.model.update(.Clear, null);
        try self.syncChannelDocument(channel);
        if (channel == self.active) try self.on_did_change.fire({});
    }

    pub fn replace(self: *OutputService, id: []const u8, bytes: []const u8) !void {
        const channel = self.getChannel(id) orelse return;
        try channel.model.replace(bytes);
        try self.syncChannelDocument(channel);
        if (channel == self.active) try self.on_did_change.fire({});
    }

    pub fn registerChannel(self: *OutputService, descriptor: output.IOutputChannelDescriptor) !*OutputChannel {
        if (self.getChannel(descriptor.id)) |channel| return channel;
        const channel = try self.allocator.create(OutputChannel);
        errdefer self.allocator.destroy(channel);
        channel.service = self;
        channel.arena = .init(self.allocator);
        errdefer channel.arena.deinit();
        const a = channel.arena.allocator();
        channel.descriptor = .{
            .id = try a.dupe(u8, descriptor.id),
            .label = try a.dupe(u8, descriptor.label),
            .source = if (descriptor.source) |source| try std_uri.clone(a, source) else null,
            .log = descriptor.log,
            .language_id = if (descriptor.language_id) |id| try a.dupe(u8, id) else null,
            .extension_id = if (descriptor.extension_id) |id| try a.dupe(u8, id) else null,
            .user = descriptor.user,
        };
        channel.model = if (channel.descriptor.source) |source|
            .init(self.allocator, self.files_service, source)
        else
            .initBuffer(self.allocator);
        channel.model.io = self.io;
        channel.synced_len = 0;
        channel.synced_gen = channel.model.replace_gen;
        errdefer channel.model.deinit();
        const resource: std.Uri = .{ .scheme = "output", .path = .{ .raw = channel.descriptor.id } };
        channel.document = try EditorDocument.createFromText(self.allocator, self.io, channel.descriptor.id, "", resource);
        errdefer channel.document.release();
        try self.applyChannelLanguage(channel);
        try self.channels.append(self.allocator, channel);
        if (self.active == null) {
            self.active = channel;
            if (self.visible) {
                channel.model.update(.Append, null) catch {};
                self.syncChannelDocument(channel) catch {};
            }
            self.on_active_output_channel.fire({}) catch {};
            self.on_visible_channel.fire({}) catch {};
        }
        self.on_did_register_channel.fire(channel.descriptor.id) catch {};
        self.on_did_change.fire({}) catch {};
        return channel;
    }

    pub fn removeChannel(self: *OutputService, id: []const u8) void {
        for (self.channels.items, 0..) |channel, index| {
            if (!std.mem.eql(u8, channel.descriptor.id, id)) continue;
            self.on_did_remove_channel.fire(channel.descriptor.id) catch {};
            _ = self.channels.orderedRemove(index);
            const changed = self.active == channel;
            if (changed) self.active = if (self.channels.items.len > 0) self.channels.items[0] else null;
            self.destroy(channel);
            if (changed) {
                if (self.visible) if (self.active) |active| {
                    active.model.update(.Append, null) catch {};
                    self.syncChannelDocument(active) catch {};
                };
                self.on_active_output_channel.fire({}) catch {};
                self.on_visible_channel.fire({}) catch {};
            }
            self.on_did_change.fire({}) catch {};
            return;
        }
    }

    /// Upstream showChannel selects the model before opening the view.
    /// The terminal view reads that model when the composite becomes visible.
    pub fn showChannel(self: *OutputService, id: []const u8, preserve_focus: bool) !bool {
        if (!try self.setActiveChannel(id)) return false;
        if (self.views) |views| {
            _ = try views.openView(@import("outputView.zig").OutputViewPane, !preserve_focus);
        }
        return true;
    }

    pub fn setActiveChannel(self: *OutputService, id: []const u8) !bool {
        const channel = self.getChannel(id) orelse return false;
        const changed = self.active != channel;
        self.active = channel;
        try channel.model.update(.Append, null);
        try self.syncChannelDocument(channel);
        if (changed) {
            self.on_active_output_channel.fire({}) catch {};
            self.on_visible_channel.fire({}) catch {};
        }
        try self.on_did_change.fire({});
        return true;
    }

    pub fn setVisible(self: *OutputService, visible: bool) void {
        if (self.visible == visible) return;
        self.visible = visible;
        if (visible) if (self.active) |active| {
            active.model.update(.Append, null) catch {};
            self.syncChannelDocument(active) catch {};
        };
        self.on_visible_channel.fire({}) catch {};
        self.on_did_change.fire({}) catch {};
    }

    pub fn update(self: *OutputService, channel_id: []const u8, mode: output.OutputChannelUpdateMode, till: ?usize) !void {
        const channel = self.getChannel(channel_id) orelse return;
        try channel.model.update(mode, till);
        try self.syncChannelDocument(channel);
        if (channel == self.active) try self.on_did_change.fire({});
    }

    pub fn cycleChannels(self: *OutputService, backwards: bool) !void {
        const active = self.active orelse return;
        const index = std.mem.indexOfScalar(*OutputChannel, self.channels.items, active) orelse return;
        const len = self.channels.items.len;
        _ = try self.setActiveChannel(self.channels.items[if (backwards) (index + len - 1) % len else (index + 1) % len].descriptor.id);
    }

    fn onFilesChanged(event: files.FileChangesEvent, self: *OutputService) !void {
        if (!self.visible) return;
        const active = self.active orelse return;
        const source = active.descriptor.source orelse return;
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const path = try std_uri.fsPath(source, a);
        const legacy_key = try std.fmt.allocPrint(a, "{s}:{s}", .{ source.scheme, path });
        if (!event.contains(legacy_key, &.{}) and !event.contains(try std_uri.encodedResource(a, source), &.{})) return;
        try self.update(active.descriptor.id, .Append, null);
    }

    fn onLoggersChanged(_: void, self: *OutputService) !void {
        try self.syncLoggers();
    }

    fn syncLoggers(self: *OutputService) !void {
        var index: usize = 0;
        while (index < self.channels.items.len) {
            const channel = self.channels.items[index];
            if (channel.descriptor.log) {
                const logger = if (channel.descriptor.source) |source| try self.loggers.getLogger(source) else null;
                if (logger == null or logger.?.options.hidden) {
                    self.removeChannel(channel.descriptor.id);
                    continue;
                }
            }
            index += 1;
        }
        var entries = self.loggers.loggers.valueIterator();
        while (entries.next()) |entry| {
            const logger = entry.*;
            const id = logger.options.id orelse continue;
            if (logger.options.hidden) continue;
            _ = try self.registerChannel(.{ .id = id, .label = logger.options.name orelse id, .source = logger.resource, .log = true, .extension_id = logger.options.extension_id });
        }
        self.on_did_change.fire({}) catch {};
    }
};

pub const OutputLogLevel = output.OutputLogLevel;

pub const OutputFilters = struct {
    text: ?[]const u8 = null,
    trace: bool = true,
    debug: bool = true,
    info: bool = true,
    warning: bool = true,
    error_level: bool = true,
};

/// Output filter text grammar: comma-separated terms; a term starting with
/// `!` excludes lines containing the rest. Matching is ASCII case-insensitive.
/// Log lines carrying `[trace]`/`[debug]`/`[info]`/`[warning]`/`[error]` are
/// also filtered by their level toggles; untagged task output remains visible.
pub fn matchesOutputFilters(filters: OutputFilters, line: []const u8) bool {
    if (lineLogLevel(line)) |level| {
        const enabled = switch (level) {
            .trace => filters.trace,
            .debug => filters.debug,
            .info => filters.info,
            .warning => filters.warning,
            .error_level => filters.error_level,
        };
        if (!enabled) return false;
    }
    const text = filters.text orelse return true;
    if (text.len == 0) return true;
    var terms = std.mem.splitScalar(u8, text, ',');
    while (terms.next()) |raw| {
        const term = std.mem.trim(u8, raw, " \t");
        if (term.len == 0) continue;
        if (term[0] == '!') {
            if (containsIgnoreCase(line, std.mem.trim(u8, term[1..], " \t"))) return false;
        } else if (!containsIgnoreCase(line, term)) return false;
    }
    return true;
}

pub fn lineLogLevel(line: []const u8) ?OutputLogLevel {
    const tags = [_]struct { tag: []const u8, level: OutputLogLevel }{
        .{ .tag = "[trace]", .level = .trace },
        .{ .tag = "[debug]", .level = .debug },
        .{ .tag = "[info]", .level = .info },
        .{ .tag = "[warning]", .level = .warning },
        .{ .tag = "[error]", .level = .error_level },
    };
    for (tags) |entry| if (std.mem.indexOf(u8, line, entry.tag) != null) return entry.level;
    return null;
}

pub fn matchesOutputFilter(filter: ?[]const u8, line: []const u8) bool {
    return matchesOutputFilters(.{ .text = filter }, line);
}

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > haystack.len) return false;
    var index: usize = 0;
    while (index + needle.len <= haystack.len) : (index += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[index .. index + needle.len], needle)) return true;
    }
    return false;
}
