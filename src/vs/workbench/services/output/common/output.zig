// Port of the channel/update contract in
// `src/vs/workbench/services/output/common/output.ts`.
//
// The browser service represents the editor model and filter view state in
// this contract. The terminal port keeps the same descriptors, update modes
// and channel identity; source-less channels (the task log) are backed by an
// owned buffer instead of an editor text model.
const std = @import("std");

pub const OUTPUT_VIEW_ID = "workbench.panel.output";
pub const OUTPUT_MIME = "text/x-code-output";
pub const OUTPUT_MODE_ID = "Log";
pub const LOG_MIME = "text/x-code-log-output";
pub const LOG_MODE_ID = "log";
pub const CONTEXT_IN_OUTPUT = "inOutput";
pub const CONTEXT_ACTIVE_FILE_OUTPUT = "activeLogOutput";
pub const CONTEXT_ACTIVE_LOG_FILE_OUTPUT = "activeLogOutput.isLog";
pub const CONTEXT_ACTIVE_OUTPUT_LEVEL_SETTABLE = "activeLogOutput.levelSettable";
pub const CONTEXT_ACTIVE_OUTPUT_LEVEL = "activeLogOutput.level";
pub const CONTEXT_ACTIVE_OUTPUT_LEVEL_IS_DEFAULT = "activeLogOutput.levelIsDefault";
pub const CONTEXT_OUTPUT_SCROLL_LOCK = "outputView.scrollLock";
pub const ACTIVE_OUTPUT_CHANNEL_CONTEXT = "activeOutputChannel";
pub const SHOW_TRACE_FILTER_CONTEXT = "output.filter.trace";
pub const SHOW_DEBUG_FILTER_CONTEXT = "output.filter.debug";
pub const SHOW_INFO_FILTER_CONTEXT = "output.filter.info";
pub const SHOW_WARNING_FILTER_CONTEXT = "output.filter.warning";
pub const SHOW_ERROR_FILTER_CONTEXT = "output.filter.error";
pub const OUTPUT_FILTER_FOCUS_CONTEXT = "outputFilterFocus";
pub const HIDE_CATEGORY_FILTER_CONTEXT = "output.filter.categories";
pub const TASKS_OUTPUT_CHANNEL_ID = "tasks";
pub const TASKS_OUTPUT_CHANNEL_LABEL = "Tasks";

pub const OutputChannelUpdateMode = enum(u8) { Append = 1, Replace = 2, Clear = 3 };

pub const IOutputChannelDescriptor = struct {
    id: []const u8,
    label: []const u8,
    /// A file-backed channel has a source resource. Source-less channels are
    /// delegated channels in upstream and are kept in memory by the terminal
    /// output service.
    source: ?std.Uri = null,
    log: bool = false,
    language_id: ?[]const u8 = null,
    extension_id: ?[]const u8 = null,
    user: bool = false,
};

/// Mirrors upstream `OutputChannel` language selection: an explicit channel
/// `languageId` wins, otherwise log channels use the `log` grammar mode and
/// ordinary output channels use the plain `Log` mode.
pub fn outputLanguageId(descriptor: IOutputChannelDescriptor) []const u8 {
    if (descriptor.language_id) |id| return id;
    return if (descriptor.log) LOG_MODE_ID else OUTPUT_MODE_ID;
}

pub const output_service_id = @import("../../../../platform/instantiation/common/instantiation.zig").ServiceIdentifier(IOutputService, "outputService");
pub const OutputLogLevel = enum { trace, debug, info, warning, error_level };

/// Borrowed for the current action. Prompts copy the channel ID since a
/// channel can be removed or replaced while a picker is open.
pub const IOutputChannel = struct {
    id: []const u8,
    label: []const u8,
    source: ?std.Uri,
    context: *anyopaque,
    clear_fn: *const fn (*anyopaque) anyerror!void,

    pub fn clear(self: IOutputChannel) !void {
        try self.clear_fn(self.context);
    }
};

/// The native save prompt supplies a file URI and a single channel ID.
/// Compound channels and category filters are still unported.
pub const IOutputService = struct {
    allocator: std.mem.Allocator,
    context: *anyopaque,
    get_active_channel: *const fn (*anyopaque) ?IOutputChannel,
    get_channel_descriptors: *const fn (*anyopaque, std.mem.Allocator) anyerror![]IOutputChannelDescriptor,
    get_channel_descriptor: *const fn (*anyopaque, []const u8) ?IOutputChannelDescriptor,
    show_channel: *const fn (*anyopaque, []const u8, bool) anyerror!bool,
    save_output_as: *const fn (*anyopaque, std.Uri, []const u8) anyerror!void,
    set_filter_text: *const fn (*anyopaque, []const u8) anyerror!void,
    set_filter_level: *const fn (*anyopaque, OutputLogLevel, bool) void,
    filter_level_enabled: *const fn (*anyopaque, OutputLogLevel) bool,
    can_set_log_level: *const fn (*anyopaque, IOutputChannelDescriptor) bool,
    get_log_level: *const fn (*anyopaque, IOutputChannelDescriptor) ?@import("../../../../platform/log/common/log.zig").LogLevel,
    set_log_level: *const fn (*anyopaque, IOutputChannelDescriptor, @import("../../../../platform/log/common/log.zig").LogLevel) void,

    pub fn setFilterLevel(self: IOutputService, level: OutputLogLevel, enabled: bool) void {
        self.set_filter_level(self.context, level, enabled);
    }

    pub fn filterLevelEnabled(self: IOutputService, level: OutputLogLevel) bool {
        return self.filter_level_enabled(self.context, level);
    }

    pub fn setFilterText(self: IOutputService, text: []const u8) !void {
        try self.set_filter_text(self.context, text);
    }

    pub fn getActiveChannel(self: IOutputService) ?IOutputChannel {
        return self.get_active_channel(self.context);
    }

    /// The caller owns the outer slice. Channel data is borrowed.
    pub fn getChannelDescriptors(self: IOutputService, allocator: std.mem.Allocator) ![]IOutputChannelDescriptor {
        return self.get_channel_descriptors(self.context, allocator);
    }

    pub fn getChannelDescriptor(self: IOutputService, id: []const u8) ?IOutputChannelDescriptor {
        return self.get_channel_descriptor(self.context, id);
    }

    pub fn showChannel(self: IOutputService, id: []const u8, preserve_focus: bool) !bool {
        return self.show_channel(self.context, id, preserve_focus);
    }

    pub fn saveOutputAs(self: IOutputService, path: std.Uri, id: []const u8) !void {
        try self.save_output_as(self.context, path, id);
    }

    pub fn canSetLogLevel(self: IOutputService, channel: IOutputChannelDescriptor) bool {
        return self.can_set_log_level(self.context, channel);
    }

    pub fn getLogLevel(self: IOutputService, channel: IOutputChannelDescriptor) ?@import("../../../../platform/log/common/log.zig").LogLevel {
        return self.get_log_level(self.context, channel);
    }

    pub fn setLogLevel(self: IOutputService, channel: IOutputChannelDescriptor, level: @import("../../../../platform/log/common/log.zig").LogLevel) void {
        self.set_log_level(self.context, channel, level);
    }
};
