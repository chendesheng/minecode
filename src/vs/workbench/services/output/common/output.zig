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
