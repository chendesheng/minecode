// Port of `src/vs/platform/observable/common/platformObservableUtils.ts`.
//
// Terminal adaptation: the Zig configuration service stores `std.json.Value`s,
// so `observableConfigValue` supports bool, integer and enum settings while
// `observableConfigValueString` owns a string copy that is replaced and freed
// when the configured string changes. `bindContextKey` and
// `observableContextKey` adapt the upstream context-key helpers to
// `IContextKeyService`.
const std = @import("std");
const Allocator = std.mem.Allocator;

const configuration = @import("../../configuration/common/configuration.zig");
const observableFromEvent = @import("../../../base/common/observableInternal/observables/observableFromEvent.zig");
const debugName = @import("../../../base/common/observableInternal/debugName.zig");
const base = @import("../../../base/common/observableInternal/base.zig");
const baseObservable = @import("../../../base/common/observableInternal/observables/baseObservable.zig");
const deps = @import("../../../base/common/observableInternal/commonFacade/deps.zig");
const logging = @import("../../../base/common/observableInternal/logging/logging.zig");
const transactionModule = @import("../../../base/common/observableInternal/transaction.zig");
const contextkey = @import("../../contextkey/common/contextkey.zig");
const autorunModule = @import("../../../base/common/observableInternal/reactions/autorun.zig");
const runOnChangeModule = @import("../../../base/common/observableInternal/utils/runOnChange.zig");
const observableSignalFromEventModule = @import("../../../base/common/observableInternal/observables/observableSignalFromEvent.zig");
const observableValueModule = @import("../../../base/common/observableInternal/observables/observableValue.zig");

const Change = configuration.Change;
const Observable = base.Observable;
const ErasedObservable = base.ErasedObservable;
const IObserver = base.IObserver;
const DebugOwner = debugName.DebugOwner;
const DebugNameData = debugName.DebugNameData;

pub const ConfigValueError = error{
    /// The configuration service cannot deliver change events (read-only test
    /// adapters). A live configuration observable cannot be created.
    ConfigurationNotificationsUnavailable,
} || Allocator.Error;

/// Returns the current value of a configuration key and reruns observers when
/// the key's effective value changes.
pub fn ConfigurationObservable(comptime T: type) type {
    return struct {
        const Self = @This();

        const Context = struct {
            service: configuration.IConfigurationService,
            key: []const u8,
            default_value: T,
            has_cached_value: bool = false,
            cached_value: T = undefined,
        };

        allocator: Allocator,
        from_event: *observableFromEvent.FromEventObservable(Change, T),
        context: *Context,

        pub fn observable(self: *const Self) Observable(T) {
            return self.from_event.observable();
        }

        pub fn get(self: *const Self) T {
            return self.from_event.get();
        }

        pub fn destroy(self: *Self) void {
            self.from_event.destroy();
            self.allocator.destroy(self.context);
            self.allocator.destroy(self);
        }

        fn readValue(context: *Context, change: ?Change) anyerror!T {
            const typed: *Context = @ptrCast(@alignCast(context));
            if (change) |c| {
                if (!configuration.affectsConfiguration(c, typed.key) and typed.has_cached_value) {
                    return typed.cached_value;
                }
            }
            const next = readConfigValue(T, typed.service, typed.key, typed.default_value);
            typed.cached_value = next;
            typed.has_cached_value = true;
            return next;
        }
    };
}

/// Port of `observableConfigValue`. The value is typed: booleans use
/// `getBool`, integers use the JSON integer value and enums parse the JSON
/// string with `std.meta.stringToEnum`.
pub fn observableConfigValue(
    comptime T: type,
    allocator: Allocator,
    service: configuration.IConfigurationService,
    key: []const u8,
    default_value: T,
    owner: ?*const DebugOwner,
) !*ConfigurationObservable(T) {
    const emitter = service.on_did_change_configuration orelse return error.ConfigurationNotificationsUnavailable;

    const self = try allocator.create(ConfigurationObservable(T));
    errdefer allocator.destroy(self);
    const context = try allocator.create(ConfigurationObservable(T).Context);
    errdefer allocator.destroy(context);
    context.* = .{ .service = service, .key = key, .default_value = default_value };

    const from_event = try observableFromEvent.observableFromEventOpts(
        Change,
        T,
        allocator,
        .{ .owner = owner, .debug_name = "Configuration Key" },
        emitter,
        context,
        ConfigurationObservable(T).readValue,
        null,
    );
    errdefer from_event.destroy();

    self.* = .{ .allocator = allocator, .from_event = from_event, .context = context };
    return self;
}

fn readConfigValue(comptime T: type, service: configuration.IConfigurationService, key: []const u8, default_value: T) T {
    const value = service.getValue(key) orelse return default_value;
    return switch (@typeInfo(T)) {
        .bool => if (value.* == .bool) value.bool else default_value,
        .int => if (value.* == .integer) std.math.cast(T, value.integer) orelse default_value else default_value,
        .@"enum" => if (value.* == .string) std.meta.stringToEnum(T, value.string) orelse default_value else default_value,
        else => @compileError("observableConfigValue supports bool, integer and enum settings; add an owned string variant explicitly"),
    };
}

/// String variant of `observableConfigValue`. Configuration strings borrow the
/// model, so this observable owns a copy of the current value and releases it
/// when replaced or destroyed.
pub const StringConfigurationObservable = struct {
    const Self = @This();

    const Context = struct {
        allocator: Allocator,
        service: configuration.IConfigurationService,
        key: []const u8,
        default_value: []const u8,
    };

    allocator: Allocator,
    context: *Context,
    value: *observableValueModule.ObservableValue([]const u8, void),
    source: *observableSignalFromEventModule.ObservableSignalFromEvent(Change),
    reaction: *runOnChangeModule.RunOnChange(void, Change),

    pub fn observable(self: *Self) Observable([]const u8) {
        return self.value.observable();
    }

    pub fn get(self: *const Self) []const u8 {
        return self.value.get();
    }

    pub fn destroy(self: *Self) void {
        self.reaction.destroy();
        self.source.destroy();
        self.value.destroy();
        self.allocator.destroy(self.context);
        self.allocator.destroy(self);
    }

    fn freeValue(_: ?*anyopaque, allocator: Allocator, value: []const u8) void {
        if (value.len > 0) allocator.free(value);
    }

    fn onChange(self: *Self, _: void, _: void, deltas: []const Change) anyerror!void {
        var affected = deltas.len == 0;
        for (deltas) |change| {
            if (configuration.affectsConfiguration(change, self.context.key)) {
                affected = true;
                break;
            }
        }
        if (!affected) return;
        try self.refresh();
    }

    fn refresh(self: *Self) !void {
        const raw = self.context.service.getString(self.context.key) orelse self.context.default_value;
        if (std.mem.eql(u8, self.value.get(), raw)) return;
        const copy = try self.allocator.dupe(u8, raw);
        self.value.set(copy, null, null);
    }
};

pub fn observableConfigValueString(
    allocator: Allocator,
    service: configuration.IConfigurationService,
    key: []const u8,
    default_value: []const u8,
    owner: ?*const DebugOwner,
) !*StringConfigurationObservable {
    const emitter = service.on_did_change_configuration orelse return error.ConfigurationNotificationsUnavailable;
    const self = try allocator.create(StringConfigurationObservable);
    errdefer allocator.destroy(self);
    const context = try allocator.create(StringConfigurationObservable.Context);
    errdefer allocator.destroy(context);
    context.* = .{ .allocator = allocator, .service = service, .key = key, .default_value = default_value };
    const initial = try allocator.dupe(u8, service.getString(key) orelse default_value);
    var initial_owned = true;
    errdefer if (initial_owned) allocator.free(initial);
    const value = try observableValueModule.ObservableValue([]const u8, void).init(
        allocator,
        DebugNameData.init(owner, "String Configuration Key", null),
        initial,
        deps.strictEquals([]const u8),
        null,
    );
    value.dispose_value = StringConfigurationObservable.freeValue;
    initial_owned = false;
    errdefer value.destroy();
    const source = try observableSignalFromEventModule.observableSignalFromEvent(
        Change,
        allocator,
        "String Configuration Key Source",
        emitter,
        null,
    );
    errdefer source.destroy();
    const reaction = try runOnChangeModule.runOnChange(void, Change, allocator, source.observable(), self, StringConfigurationObservable.onChange);
    errdefer reaction.destroy();
    self.* = .{ .allocator = allocator, .context = context, .value = value, .source = source, .reaction = reaction };
    return self;
}

/// Binds an observable computation to a context key. The reaction runs
/// immediately and whenever a dependency changes, matching upstream's
/// `bindContextKey` (`derivedOpts(...).recomputeInitiallyAndOnChange`).
pub fn BoundContextKey(comptime Context: type) type {
    return struct {
        const Self = @This();

        allocator: Allocator,
        key: contextkey.IContextKey,
        reaction: *autorunModule.AutorunObserver(void),
        compute_context: Context,
        compute: *const fn (Context, *base.IReader) anyerror!contextkey.ContextKeyValue,

        pub fn destroy(self: *Self) void {
            self.reaction.destroy();
            self.key.dispose();
            self.allocator.destroy(self);
        }

        fn run(self: *Self, reader: *autorunModule.AutorunReader) anyerror!void {
            const value = try self.compute(self.compute_context, &reader.reader);
            self.key.set(value);
        }
    };
}

pub fn bindContextKey(
    allocator: Allocator,
    service: contextkey.IContextKeyService,
    key: []const u8,
    default_value: contextkey.ContextKeyValue,
    context: anytype,
    comptime compute: fn (@TypeOf(context), *base.IReader) anyerror!contextkey.ContextKeyValue,
) !*BoundContextKey(@TypeOf(context)) {
    const Bound = BoundContextKey(@TypeOf(context));
    const bound = try allocator.create(Bound);
    errdefer allocator.destroy(bound);
    bound.* = .{
        .allocator = allocator,
        .key = try service.createKey(key, default_value),
        .reaction = undefined,
        .compute_context = context,
        .compute = compute,
    };
    errdefer bound.key.dispose();
    bound.reaction = try autorunModule.autorun(allocator, bound, Bound.run, null);
    return bound;
}

test "bindContextKey updates when its observable changes" {
    const contextkey_test = @import("../../contextkey/common/contextkey.zig");
    var service = contextkey_test.ContextKeyService.init(std.testing.allocator);
    defer service.deinit();
    const value = try observableValueModule.observableValue(i64, void, std.testing.allocator, "test.value", 1, null);
    defer value.destroy();

    const Context = struct {
        value: *observableValueModule.ObservableValue(i64, void),
        fn compute(context: @This(), reader: *base.IReader) anyerror!contextkey.ContextKeyValue {
            return .{ .number = @floatFromInt(reader.read(i64, context.value.observable())) };
        }
    };
    var bound = try bindContextKey(std.testing.allocator, service.interface(), "test.bindContextKey", .{ .number = 0 }, Context{ .value = value }, Context.compute);
    defer bound.destroy();

    try std.testing.expectEqual(@as(f64, 1), service.interface().getContextKeyValue("test.bindContextKey").number);
    value.set(2, null, null);
    try std.testing.expectEqual(@as(f64, 2), service.interface().getContextKeyValue("test.bindContextKey").number);
}

pub fn contextKeyValuesEqual(a: contextkey.ContextKeyValue, b: contextkey.ContextKeyValue) bool {
    if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
    return switch (a) {
        .null_value, .undefined_value => true,
        .boolean => |v| v == b.boolean,
        .number => |v| v == b.number,
        .string => |v| std.mem.eql(u8, v, b.string),
        .array => |arr| blk: {
            if (arr.len != b.array.len) break :blk false;
            for (arr, b.array) |item_a, item_b| {
                if (!contextKeyValuesEqual(item_a, item_b)) break :blk false;
            }
            break :blk true;
        },
        .object => |ptr| ptr == b.object,
    };
}

/// Port of upstream `observableContextKey`: lazily observes changes to `key`
/// on `IContextKeyService`.
pub const ContextKeyObservable = struct {
    const Self = @This();

    allocator: Allocator,
    base: baseObservable.BaseObservable,
    service: contextkey.IContextKeyService,
    key: []const u8,
    listener_id: ?usize = null,
    cached_value: contextkey.ContextKeyValue = .undefined_value,
    has_value: bool = false,
    destroyed: bool = false,

    pub fn init(
        allocator: Allocator,
        service: contextkey.IContextKeyService,
        key: []const u8,
        owner: ?*const DebugOwner,
    ) !*Self {
        const self = try allocator.create(Self);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .base = baseObservable.BaseObservable.init(
                allocator,
                DebugNameData.init(owner, "Context Key", null),
                null,
                .{
                    .context = self,
                    .on_first_observer_added = onFirstObserverAddedHook,
                    .on_last_observer_removed = onLastObserverRemovedHook,
                },
            ),
            .service = service,
            .key = key,
        };
        self.base.self_handle = self.erased();
        logging.handleObservableCreated(self.erased(), null);
        return self;
    }

    pub fn destroy(self: *Self) void {
        if (self.destroyed) return;
        self.destroyed = true;
        self.onLastObserverRemoved();
        self.base.deinit();
        self.allocator.destroy(self);
    }

    pub fn observable(self: *Self) Observable(contextkey.ContextKeyValue) {
        return .{ .erased = self.erased() };
    }

    fn erased(self: *Self) ErasedObservable {
        return .{ .context = self, .vtable = &vtable };
    }

    pub fn get(self: *Self) contextkey.ContextKeyValue {
        if (self.listener_id != null) {
            if (!self.has_value) {
                self.cached_value = self.service.getContextKeyValue(self.key);
                self.has_value = true;
            }
            return self.cached_value;
        }
        return self.service.getContextKeyValue(self.key);
    }

    pub fn debugName(self: *const Self) []const u8 {
        return self.base.debugName("Context Key");
    }

    fn onFirstObserverAddedHook(context: *anyopaque) void {
        cast(context).onFirstObserverAdded();
    }

    fn onLastObserverRemovedHook(context: *anyopaque) void {
        cast(context).onLastObserverRemoved();
    }

    fn onFirstObserverAdded(self: *Self) void {
        if (self.listener_id != null) return;
        self.listener_id = self.service.listen(.{
            .context = self,
            .callback = onContextChanged,
        }) catch |err| {
            deps.onUnexpectedError(err, "observableContextKey subscribe");
            return;
        };
    }

    fn onLastObserverRemoved(self: *Self) void {
        if (self.listener_id) |id| {
            self.service.unlisten(id);
            self.listener_id = null;
        }
        self.has_value = false;
    }

    fn onContextChanged(event: contextkey.ContextKeyChangeEvent, raw_context: *anyopaque) anyerror!void {
        const self = cast(raw_context);
        if (!event.affectsSome(&.{self.key})) return;

        const new_value = self.service.getContextKeyValue(self.key);
        const old_value = self.cached_value;
        const had_value = self.has_value;
        if (had_value and contextKeyValuesEqual(old_value, new_value)) {
            logging.handleObservableUpdated(self.erased());
            return;
        }
        self.cached_value = new_value;
        self.has_value = true;
        logging.handleObservableUpdated(self.erased());
        if (!had_value) return;

        const VisitCtx = struct {
            observable: ErasedObservable,
            tx: base.ITransaction,
            fn visit(ctx: @This(), observer: *const IObserver) void {
                ctx.tx.updateObserver(observer, ctx.observable);
                observer.handleChange(ctx.observable, null);
            }
        };
        if (observableFromEvent.global_transaction) |existing| {
            baseObservable.forEachObserver(
                self.allocator,
                &self.base.observers,
                VisitCtx{ .observable = self.erased(), .tx = existing },
                VisitCtx.visit,
            );
        } else {
            var tx = transactionModule.TransactionImpl.init(self.allocator, self.debugName());
            defer tx.deinit();
            defer tx.finish();
            baseObservable.forEachObserver(
                self.allocator,
                &self.base.observers,
                VisitCtx{ .observable = self.erased(), .tx = tx.interface() },
                VisitCtx.visit,
            );
        }
    }

    const vtable = ErasedObservable.VTable{
        .get_into = getInto,
        .report_changes = reportChangesThunk,
        .add_observer = addObserverThunk,
        .remove_observer = removeObserverThunk,
        .debug_name = debugNameThunk,
        .debug_kind = debugKind,
        .debug_state = debugStateThunk,
        .debug_observers = debugObserversThunk,
        .destroy = destroyThunk,
    };

    fn cast(context: *anyopaque) *Self {
        return @ptrCast(@alignCast(context));
    }

    fn getInto(context: *anyopaque, out: *anyopaque) void {
        const self = cast(context);
        const target: *contextkey.ContextKeyValue = @ptrCast(@alignCast(out));
        target.* = self.get();
    }

    fn reportChangesThunk(context: *anyopaque) void {
        _ = cast(context).get();
    }

    fn addObserverThunk(context: *anyopaque, observer: *const IObserver) void {
        cast(context).base.addObserver(observer);
    }

    fn removeObserverThunk(context: *anyopaque, observer: *const IObserver) void {
        cast(context).base.removeObserver(observer);
    }

    fn debugNameThunk(context: *anyopaque) []const u8 {
        return cast(context).debugName();
    }

    fn debugKind(_: *anyopaque) base.ObservableKind {
        return .from_event;
    }

    fn debugStateThunk(context: *anyopaque) []const u8 {
        return if (cast(context).has_value) "upToDate" else "initial";
    }

    fn debugObserversThunk(context: *anyopaque, allocator: Allocator) ?[]*const IObserver {
        return cast(context).base.debugGetObservers(allocator);
    }

    fn destroyThunk(context: *anyopaque) void {
        cast(context).destroy();
    }
};

pub fn observableContextKey(
    allocator: Allocator,
    service: contextkey.IContextKeyService,
    key: []const u8,
    owner: ?*const DebugOwner,
) !*ContextKeyObservable {
    return ContextKeyObservable.init(allocator, service, key, owner);
}

test "observableConfigValueString owns and replaces the configured string" {
    const Emitter = @import("../../../base/common/event.zig").Emitter;
    const FakeConfig = struct {
        value: configuration.Value = .{ .string = "cards" },
        changed: Emitter(configuration.Change),
        fn get(context: *anyopaque, _: []const u8) ?*const configuration.Value {
            const self: *@This() = @ptrCast(@alignCast(context));
            return &self.value;
        }
        fn interface(self: *@This()) configuration.IConfigurationService {
            return .{ .context = self, .get_value = get, .on_did_change_configuration = &self.changed };
        }
    };
    var config = FakeConfig{ .changed = .init(std.testing.allocator) };
    defer config.changed.deinit();
    const observable = try observableConfigValueString(std.testing.allocator, config.interface(), "multiDiffEditor.variant", "cards", null);
    defer observable.destroy();
    try std.testing.expectEqualStrings("cards", observable.get());
    config.value = .{ .string = "sideBySide" };
    try config.changed.fire(.{ .source = .USER, .keys = &.{"multiDiffEditor.variant"} });
    try std.testing.expectEqualStrings("sideBySide", observable.get());
}
