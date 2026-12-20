// Port of `src/vs/base/common/observableInternal/changeTracker.ts`.
//
// Adaptation: the upstream change summary is a garbage-collected value. The
// Zig tracker explicitly creates and destroys summaries through its vtable, so
// summaries that own arrays have a deterministic owner. `handleChange` and
// `beforeUpdate` may fail; the derived/autorun machinery reports the error and
// keeps the previous state, like upstream's `onBugIndicatingError`.
const std = @import("std");
const Allocator = std.mem.Allocator;
const base = @import("base.zig");
const deps = @import("commonFacade/deps.zig");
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

fn RecordValuesStruct(comptime Entries: type) type {
    const info = @typeInfo(Entries).@"struct";
    const count = info.field_names.len;
    var field_types: [count]type = undefined;
    var field_attrs: [count]std.builtin.Type.Struct.FieldAttributes = undefined;
    for (info.field_types, &field_types, &field_attrs) |FieldType, *NewType, *new_attrs| {
        const ValueType = @field(FieldType, "ValueType");
        NewType.* = ?ValueType;
        const default: ?ValueType = null;
        new_attrs.* = .{ .default_value_ptr = &default };
    }
    return @Struct(.auto, null, info.field_names, &field_types, &field_attrs);
}

/// Summary produced by `recordChanges`.
///
/// Field values are stored inline in a comptime-generated struct mirroring
/// `Entries` (zero per-field heap allocations or string-map lookups).
pub fn RecordChangesSummary(comptime Entries: type, comptime TChange: type) type {
    const Values = RecordValuesStruct(Entries);
    return struct {
        pub const Change = struct {
            key: []const u8,
            change: if (TChange == void) void else ?TChange,
        };
        allocator: Allocator,
        values: Values = .{},
        changes: std.ArrayList(Change),

        pub fn value(self: *const @This(), comptime T: type, key: []const u8) ?T {
            const info = @typeInfo(Entries).@"struct";
            inline for (info.field_names, info.field_types) |name, FieldType| {
                const ValueType = @field(FieldType, "ValueType");
                if (comptime ValueType == T) {
                    if (std.mem.eql(u8, key, name)) return @field(self.values, name);
                }
            }
            return null;
        }
    };
}

pub fn RecordChangesTracker(comptime Entries: type, comptime TChange: type) type {
    return struct {
        const Self = @This();
        pub const Summary = RecordChangesSummary(Entries, TChange);
        const Tracker = IChangeTracker(*Summary);

        allocator: Allocator,
        entries: Entries,
        tracker: Tracker = undefined,
        recycled: ?*Summary = null,
        destroyed: bool = false,

        pub fn init(allocator: Allocator, entries: Entries) !*Self {
            const self = try allocator.create(Self);
            self.* = .{
                .allocator = allocator,
                .entries = entries,
            };
            self.tracker = .{ .context = self, .vtable = &vtable };
            return self;
        }

        /// Consumes the tracker for reactions/derived values. The tracker
        /// object must outlive them.
        pub fn handle(self: *Self) Tracker {
            return self.tracker;
        }

        pub fn destroy(self: *Self) void {
            if (self.destroyed) return;
            self.destroyed = true;
            if (self.recycled) |summary| {
                summary.changes.deinit(summary.allocator);
                summary.allocator.destroy(summary);
                self.recycled = null;
            }
            self.allocator.destroy(self);
        }

        const vtable = Tracker.VTable{
            .create_change_summary = createSummary,
            .handle_change = handleChange,
            .before_update = beforeUpdate,
            .destroy_change_summary = destroySummary,
        };

        fn createSummary(context: *anyopaque, previous: ?*const *Summary) *Summary {
            _ = previous;
            const self: *Self = @ptrCast(@alignCast(context));
            if (self.recycled) |reused| {
                self.recycled = null;
                return reused;
            }
            const summary = self.allocator.create(Summary) catch |err| {
                deps.onUnexpectedError(err, "recordChanges summary");
                @panic("recordChanges could not allocate a summary");
            };
            summary.* = .{
                .allocator = self.allocator,
                .changes = .empty,
            };
            return summary;
        }

        fn handleChange(context: *anyopaque, change_context: IChangeContext, summary_ptr: **Summary) anyerror!bool {
            const self: *Self = @ptrCast(@alignCast(context));
            const summary = summary_ptr.*;
            const info = @typeInfo(Entries).@"struct";
            inline for (info.field_names) |name| {
                const entry = @field(self.entries, name);
                if (change_context.didChange(entry.erased)) {
                    if (comptime TChange == void) {
                        try summary.changes.append(summary.allocator, .{ .key = name, .change = {} });
                    } else {
                        const change_val: ?TChange = if (change_context.changeAs(TChange)) |change| change.* else null;
                        try summary.changes.append(summary.allocator, .{ .key = name, .change = change_val });
                    }
                }
            }
            return true;
        }

        fn beforeUpdate(context: *anyopaque, reader: *const IReader, summary_ptr: **Summary) anyerror!void {
            const self: *Self = @ptrCast(@alignCast(context));
            const summary = summary_ptr.*;
            summary.values = .{};
            const info = @typeInfo(Entries).@"struct";
            inline for (info.field_names) |name| {
                if (comptime std.mem.eql(u8, name, "changes")) return error.BugIndicatingError;
                const entry = @field(self.entries, name);
                @field(summary.values, name) = entry.read(reader);
            }
        }

        fn destroySummary(context: *anyopaque, summary_ptr: **Summary) void {
            const self: *Self = @ptrCast(@alignCast(context));
            const summary = summary_ptr.*;
            if (!self.destroyed and self.recycled == null) {
                summary.values = .{};
                summary.changes.clearRetainingCapacity();
                self.recycled = summary;
                return;
            }
            summary.changes.deinit(summary.allocator);
            summary.allocator.destroy(summary);
        }
    };
}

/// Subscribes to and records changes and the last value of the given
/// observables. All entries must share `TChange`.
pub fn recordChanges(
    comptime Entries: type,
    comptime TChange: type,
    allocator: Allocator,
    entries: Entries,
) !*RecordChangesTracker(Entries, TChange) {
    return RecordChangesTracker(Entries, TChange).init(allocator, entries);
}

test "recordChanges records values and keyed changes" {
    const observableValueModule = @import("observables/observableValue.zig");
    const autorun = @import("reactions/autorun.zig");
    const a = std.testing.allocator;
    const first = try observableValueModule.observableValue(i32, i32, a, "first", 1, null);
    defer first.destroy();
    const second = try observableValueModule.observableValue(i32, i32, a, "second", 2, null);
    defer second.destroy();

    const Entries = struct {
        first: base.Observable(i32),
        second: base.Observable(i32),
    };
    const tracker = try recordChanges(Entries, i32, a, .{
        .first = first.observable(),
        .second = second.observable(),
    });
    defer tracker.destroy();

    const Ctx = struct {
        tracker: *RecordChangesTracker(Entries, i32),
        total: i32 = 0,
        changes: usize = 0,
        fn run(
            self: *@This(),
            reader: *autorun.AutorunReader,
            summary_ptr: **RecordChangesSummary(Entries, i32),
        ) anyerror!void {
            _ = reader;
            const summary = summary_ptr.*;
            self.total = summary.value(i32, "first").? + summary.value(i32, "second").?;
            self.changes = summary.changes.items.len;
        }
    };
    var ctx = Ctx{ .tracker = tracker };
    const observer = try autorun.autorunHandleChanges(
        *RecordChangesSummary(Entries, i32),
        a,
        .{},
        tracker.handle(),
        &ctx,
        Ctx.run,
    );
    defer observer.destroy();

    var tx_ctx = struct {
        first: *observableValueModule.ObservableValue(i32, i32),
        second: *observableValueModule.ObservableValue(i32, i32),
        fn run(self: *@This(), tx: base.ITransaction) !void {
            self.first.set(5, tx, 5);
            self.second.set(7, tx, 7);
        }
    }{ .first = first, .second = second };
    try @import("transaction.zig").transaction(a, &tx_ctx, null, @TypeOf(tx_ctx).run);
    try std.testing.expectEqual(@as(i32, 12), ctx.total);
    try std.testing.expectEqual(@as(usize, 2), ctx.changes);
}

/// Port of `recordChangesLazy`: the entries are obtained on first use instead
/// of at construction.
pub fn RecordChangesLazyTracker(comptime Entries: type, comptime TChange: type) type {
    return struct {
        const Self = @This();
        pub const Summary = RecordChangesSummary(Entries, TChange);
        const Tracker = IChangeTracker(*Summary);

        allocator: Allocator,
        get_context: *anyopaque,
        get_entries: *const fn (context: *anyopaque) Entries,
        entries: ?Entries = null,
        tracker: Tracker = undefined,
        recycled: ?*Summary = null,
        destroyed: bool = false,

        pub fn init(
            allocator: Allocator,
            get_context: anytype,
            comptime get_entries: fn (@TypeOf(get_context)) Entries,
        ) !*Self {
            const self = try allocator.create(Self);
            self.* = .{
                .allocator = allocator,
                .get_context = @ptrCast(@alignCast(get_context)),
                .get_entries = struct {
                    fn call(raw_context: *anyopaque) Entries {
                        const typed: @TypeOf(get_context) = @ptrCast(@alignCast(raw_context));
                        return get_entries(typed);
                    }
                }.call,
            };
            self.tracker = .{ .context = self, .vtable = &vtable };
            return self;
        }

        pub fn handle(self: *Self) Tracker {
            return self.tracker;
        }

        pub fn destroy(self: *Self) void {
            if (self.destroyed) return;
            self.destroyed = true;
            if (self.recycled) |summary| {
                summary.changes.deinit(summary.allocator);
                summary.allocator.destroy(summary);
                self.recycled = null;
            }
            self.allocator.destroy(self);
        }

        fn ensureEntries(self: *Self) *Entries {
            if (self.entries == null) self.entries = self.get_entries(self.get_context);
            return &self.entries.?;
        }

        const vtable = Tracker.VTable{
            .create_change_summary = createSummary,
            .handle_change = handleChange,
            .before_update = beforeUpdate,
            .destroy_change_summary = destroySummary,
        };

        fn createSummary(context: *anyopaque, previous: ?*const *Summary) *Summary {
            _ = previous;
            const self: *Self = @ptrCast(@alignCast(context));
            if (self.recycled) |reused| {
                self.recycled = null;
                return reused;
            }
            const summary = self.allocator.create(Summary) catch |err| {
                deps.onUnexpectedError(err, "recordChangesLazy summary");
                @panic("recordChangesLazy could not allocate a summary");
            };
            summary.* = .{
                .allocator = self.allocator,
                .changes = .empty,
            };
            return summary;
        }

        fn handleChange(context: *anyopaque, change_context: IChangeContext, summary_ptr: **Summary) anyerror!bool {
            const self: *Self = @ptrCast(@alignCast(context));
            const entries = self.ensureEntries();
            const summary = summary_ptr.*;
            const info = @typeInfo(Entries).@"struct";
            inline for (info.field_names) |name| {
                const entry = @field(entries.*, name);
                if (change_context.didChange(entry.erased)) {
                    if (comptime TChange == void) {
                        try summary.changes.append(summary.allocator, .{ .key = name, .change = {} });
                    } else {
                        const change_val: ?TChange = if (change_context.changeAs(TChange)) |change| change.* else null;
                        try summary.changes.append(summary.allocator, .{ .key = name, .change = change_val });
                    }
                }
            }
            return true;
        }

        fn beforeUpdate(context: *anyopaque, reader: *const IReader, summary_ptr: **Summary) anyerror!void {
            const self: *Self = @ptrCast(@alignCast(context));
            const entries = self.ensureEntries();
            const summary = summary_ptr.*;
            summary.values = .{};
            const info = @typeInfo(Entries).@"struct";
            inline for (info.field_names) |name| {
                if (comptime std.mem.eql(u8, name, "changes")) return error.BugIndicatingError;
                const entry = @field(entries.*, name);
                @field(summary.values, name) = entry.read(reader);
            }
        }

        fn destroySummary(context: *anyopaque, summary_ptr: **Summary) void {
            const self: *Self = @ptrCast(@alignCast(context));
            const summary = summary_ptr.*;
            if (!self.destroyed and self.recycled == null) {
                summary.values = .{};
                summary.changes.clearRetainingCapacity();
                self.recycled = summary;
                return;
            }
            summary.changes.deinit(summary.allocator);
            summary.allocator.destroy(summary);
        }
    };
}

pub fn recordChangesLazy(
    comptime Entries: type,
    comptime TChange: type,
    allocator: Allocator,
    get_context: anytype,
    comptime get_entries: fn (@TypeOf(get_context)) Entries,
) !*RecordChangesLazyTracker(Entries, TChange) {
    return RecordChangesLazyTracker(Entries, TChange).init(allocator, get_context, get_entries);
}

test "recordChangesLazy reads entries on demand" {
    const observableValueModule = @import("observables/observableValue.zig");
    const autorun = @import("reactions/autorun.zig");
    const a = std.testing.allocator;
    const source = try observableValueModule.observableValue(i32, i32, a, "lazy", 0, null);
    defer source.destroy();

    const Entries = struct { lazy: base.Observable(i32) };
    const Getter = struct {
        source: *observableValueModule.ObservableValue(i32, i32),
        fn get(self: *@This()) Entries {
            return .{ .lazy = self.source.observable() };
        }
    };
    var getter = Getter{ .source = source };
    const tracker = try recordChangesLazy(Entries, i32, a, &getter, Getter.get);
    defer tracker.destroy();

    var total: i32 = 0;
    const Ctx = struct {
        total: *i32,
        fn run(self: *@This(), _: *autorun.AutorunReader, summary_ptr: **RecordChangesSummary(Entries, i32)) !void {
            self.total.* = summary_ptr.*.value(i32, "lazy").?;
        }
    };
    var ctx = Ctx{ .total = &total };
    const watcher = try autorun.autorunHandleChanges(
        *RecordChangesSummary(Entries, i32),
        a,
        .{},
        tracker.handle(),
        &ctx,
        Ctx.run,
    );
    defer watcher.destroy();
    try std.testing.expectEqual(@as(i32, 0), total);
    source.set(3, null, 7);
    try std.testing.expectEqual(@as(i32, 3), total);
}
