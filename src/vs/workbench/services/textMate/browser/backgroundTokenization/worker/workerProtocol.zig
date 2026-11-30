// Cross-thread protocol for the terminal adaptation of
// `textMateTokenizationWorker.worker.ts` and `textMateWorkerHost.ts`.
//
// Upstream sends these values through the browser `postMessage` boundary.
// Here one `ui.Worker` thread owns the worker side and the renderer drains
// results over the same non-blocking message channel. Edit text is shared as
// `ui.SharedBytes`, full-document and token buffers move as `ui.Transfer`, and
// themes are atomically refcounted snapshots.
const std = @import("std");
const Allocator = std.mem.Allocator;
const ui = @import("ui");
const Range = @import("../../../../../../editor/common/core/range.zig").Range;
const EOL = @import("../../../../../../editor/common/core/misc/eolCounter.zig").EOL;
const tm_main = @import("vscode_textmate").main;
const textMateTokenizer = @import("../../../../../../editor/common/model/tokens/textMateTokenizer.zig");

pub const Change = struct {
    range: Range,
    /// Immutable text shared with the controller's `PendingChange`.
    text: ui.SharedBytes,

    pub fn deinit(self: *Change, allocator: Allocator) void {
        _ = allocator;
        self.text.release();
        self.* = undefined;
    }
};

pub const ModelChanged = struct {
    controller_id: u64,
    version_id: i64,
    eol: EOL,
    changes: []Change,

    pub fn deinit(self: *ModelChanged, allocator: Allocator) void {
        for (self.changes) |*change| change.deinit(allocator);
        allocator.free(self.changes);
        self.* = undefined;
    }
};

pub const RawModelData = struct {
    controller_id: u64,
    version_id: i64,
    /// Transferred directly from `TextModel.getValue` without a second copy.
    text: ui.Transfer(ui.OwnedBytes),
    eol: EOL,
    language_id: []u8,
    encoded_language_id: u8,
    max_tokenization_line_length: usize,

    pub fn deinit(self: *RawModelData, allocator: Allocator) void {
        self.text.deinit(allocator);
        allocator.free(self.language_id);
        self.* = undefined;
    }
};

pub const StateDeltas = struct {
    start_line_number: usize,
    // Null means the state for that line did not change.
    state_deltas: []?*tm_main.StackDiff,

    pub fn deinit(self: *StateDeltas, allocator: Allocator) void {
        for (self.state_deltas) |maybe_delta| {
            if (maybe_delta) |delta| {
                delta.deinit(allocator);
                allocator.destroy(delta);
            }
        }
        allocator.free(self.state_deltas);
        self.* = undefined;
    }
};

pub const TokensAndStates = struct {
    controller_id: u64,
    version_id: i64,
    token_bytes: ui.Transfer(ui.OwnedBytes),
    state_deltas: []StateDeltas,

    pub fn deinit(self: *TokensAndStates, allocator: Allocator) void {
        self.token_bytes.deinit(allocator);
        for (self.state_deltas) |*deltas| deltas.deinit(allocator);
        allocator.free(self.state_deltas);
        self.* = undefined;
    }
};

pub const Command = union(enum) {
    accept_new_model: RawModelData,
    accept_model_changed: ModelChanged,
    retokenize: struct {
        controller_id: u64,
        start_line_number: usize,
        end_line_number_exclusive: usize,
    },
    accept_language_changed: struct {
        controller_id: u64,
        language_id: []u8,
        encoded_language_id: u8,
    },
    accept_removed_model: u64,
    accept_max_tokenization_line_length: struct {
        controller_id: u64,
        value: usize,
    },
    accept_theme: ?textMateTokenizer.SharedThemeSnapshot,
    pub fn deinit(self: *Command, allocator: Allocator) void {
        switch (self.*) {
            .accept_new_model => |*data| data.deinit(allocator),
            .accept_model_changed => |*event| event.deinit(allocator),
            .accept_language_changed => |*event| allocator.free(event.language_id),
            .accept_theme => |maybe_snapshot| if (maybe_snapshot) |snapshot| {
                var owned = snapshot;
                owned.release();
            },
            else => {},
        }
        self.* = undefined;
    }
};

/// Message channel between the renderer and the dedicated tokenization
/// worker. Commands carry shared/transferred buffers; results carry a
/// transferred serialized token buffer.
pub const Worker = ui.Worker(Command, TokensAndStates, .{ .capacity = 1024 });
pub const Port = Worker.MainPort;
pub const ParentPort = Worker.ParentPort;
