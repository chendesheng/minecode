// Port of the provider-facing inline completion contracts from
// `src/vs/editor/common/languages/inlineCompletions.ts`.
//
// The full item/list model is owned by the inline completions contribution.
// The language-feature registry only needs the transport handle and the
// provider's event capability, so those stay here as a portable value.
const std = @import("std");

pub const InlineCompletionTriggerKind = enum {
    automatic,
    explicit,
};

/// Registered extension-host provider. `handle` is the extension side's
/// reference id; `supports_events` enables shown/partial-accept/rejection
/// notifications for providers that implement the proposed handlers.
pub const Provider = struct {
    handle: u32,
    supports_events: bool = false,
    /// Optional provider label from the registration metadata. Borrowed from
    /// the bridge registration for the provider's lifetime.
    display_name: ?[]const u8 = null,
    /// Provider-specific request delay from the registration metadata.
    debounce_delay_ms: ?u32 = null,
};

test "inline completion trigger kinds match the upstream automatic/explicit values" {
    try std.testing.expectEqual(@as(u2, 0), @backingInt(InlineCompletionTriggerKind.automatic));
    try std.testing.expectEqual(@as(u2, 1), @backingInt(InlineCompletionTriggerKind.explicit));
}
