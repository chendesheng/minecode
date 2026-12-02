// Port of `src/vs/base/common/observableInternal/changeTracker.ts` (interfaces).
//
// Adaptation: the upstream change summary is a garbage-collected value. The
// Zig tracker explicitly creates and destroys summaries through its vtable, so
// summaries that own arrays have a deterministic owner. `handleChange` and
// `beforeUpdate` may fail; the derived/autorun machinery reports the error and
// keeps the previous state, like upstream's `onBugIndicatingError`.
const std = @import("std");
const Allocator = std.mem.Allocator;
const base = @import("base.zig");
const ErasedObservable = base.ErasedObservable;
const IReader = base.IReader;

pub const IChangeContext = struct {
    changed_observable: ErasedObservable,
    change: ?*const anyopaque,

    /// Returns whether the given observable caused the change.
    pub fn didChange(self: IChangeContext, observable: ErasedObservable) bool {
        return self.changed_observable.sameAs(observable);
    }

    /// Casts the erased change payload back to the observable's change type.
    /// The caller is responsible for passing the type the observable was
    /// created with.
    pub fn changeAs(self: IChangeContext, comptime TChange: type) ?*const TChange {
        return switch (@typeInfo(TChange)) {
            .void => null,
            else => if (self.change) |change| @ptrCast(@alignCast(change)) else null,
        };
    }
};

/// Port of upstream `IChangeTracker<TChangeSummary>`.
pub fn IChangeTracker(comptime TChangeSummary: type) type {
    return struct {
        context: *anyopaque,
        vtable: *const VTable,

        pub const VTable = struct {
            create_change_summary: *const fn (
                context: *anyopaque,
                previous_change_summary: ?*const TChangeSummary,
            ) TChangeSummary,
            handle_change: *const fn (
                context: *anyopaque,
                change_context: IChangeContext,
                change_summary: *TChangeSummary,
            ) anyerror!bool,
            before_update: ?*const fn (
                context: *anyopaque,
                reader: *const IReader,
                change_summary: *TChangeSummary,
            ) anyerror!void = null,
            destroy_change_summary: ?*const fn (
                context: *anyopaque,
                change_summary: *TChangeSummary,
            ) void = null,
        };

        pub fn createChangeSummary(self: @This(), previous: ?*const TChangeSummary) TChangeSummary {
            return self.vtable.create_change_summary(self.context, previous);
        }

        pub fn handleChange(self: @This(), change_context: IChangeContext, summary: *TChangeSummary) anyerror!bool {
            return self.vtable.handle_change(self.context, change_context, summary);
        }

        pub fn beforeUpdate(self: @This(), reader: *const IReader, summary: *TChangeSummary) anyerror!void {
            if (self.vtable.before_update) |before| return before(self.context, reader, summary);
        }

        pub fn destroyChangeSummary(self: @This(), summary: *TChangeSummary) void {
            if (self.vtable.destroy_change_summary) |destroy| destroy(self.context, summary);
        }
    };
}

test "IChangeContext changeAs casts non-void changes" {
    var value: u32 = 42;
    const context = IChangeContext{
        .changed_observable = undefined,
        .change = @ptrCast(&value),
    };
    const change = context.changeAs(u32).?;
    try std.testing.expectEqual(@as(u32, 42), change.*);
}
