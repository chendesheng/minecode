// Port of `src/vs/platform/observable/common/platformObservableUtils.ts`.
//
// Terminal adaptation: the Zig configuration service stores `std.json.Value`s,
// so `observableConfigValue` supports bool, integer and enum settings. String
// values are intentionally not exposed: the returned slice would borrow the
// configuration model, and `observableFromEvent` replaces and disposes values
// on every effective change. Callers that need a string setting can add an
// owned variant with an explicit `dispose_value` callback.
const std = @import("std");
const Allocator = std.mem.Allocator;

const configuration = @import("../../configuration/common/configuration.zig");
const observableFromEvent = @import("../../../base/common/observableInternal/observables/observableFromEvent.zig");
const debugName = @import("../../../base/common/observableInternal/debugName.zig");
const base = @import("../../../base/common/observableInternal/base.zig");
const contextkey = @import("../../contextkey/common/contextkey.zig");
const autorunModule = @import("../../../base/common/observableInternal/reactions/autorun.zig");

const Change = configuration.Change;
const Observable = base.Observable;
const DebugOwner = debugName.DebugOwner;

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

        fn readValue(context: *Context, _: ?Change) anyerror!T {
            const typed: *Context = @ptrCast(@alignCast(context));
            return readConfigValue(T, typed.service, typed.key, typed.default_value);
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
    const observableValueModule = @import("../../../base/common/observableInternal/observables/observableValue.zig");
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
