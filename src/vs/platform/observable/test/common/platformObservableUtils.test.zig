// Port of the behavior of `src/vs/platform/observable/common/platformObservableUtils.ts`
// for the terminal configuration service.
const std = @import("std");
const testing = std.testing;
const configuration = @import("../../../configuration/common/configuration.zig");
const Emitter = @import("../../../../base/common/event.zig").Emitter;
const autorunModule = @import("../../../../base/common/observableInternal/reactions/autorun.zig");
const platform = @import("../../common/platformObservableUtils.zig");

const Change = configuration.Change;

const TestConfiguration = struct {
    value: std.json.Value = .null,
    change: Emitter(Change),

    fn init(initial: std.json.Value) TestConfiguration {
        return .{ .value = initial, .change = Emitter(Change).init(testing.allocator) };
    }

    fn deinit(self: *TestConfiguration) void {
        self.change.deinit();
    }

    fn getValue(context: *anyopaque, _: []const u8) ?*const std.json.Value {
        const self: *TestConfiguration = @ptrCast(@alignCast(context));
        return &self.value;
    }

    fn interface(self: *TestConfiguration) configuration.IConfigurationService {
        return .{
            .context = self,
            .get_value = getValue,
            .on_did_change_configuration = &self.change,
        };
    }

    fn set(self: *TestConfiguration, value: std.json.Value) !void {
        self.value = value;
        try self.change.fire(.{ .source = .USER, .keys = &.{"test.enabled"} });
    }
};

test "observableConfigValue: bool initial value, change and unrelated-key suppression" {
    var service = TestConfiguration.init(.{ .bool = true });
    defer service.deinit();

    const config = try platform.observableConfigValue(bool, testing.allocator, service.interface(), "test.enabled", true, null);
    defer config.destroy();

    var seen: std.ArrayList(bool) = .empty;
    defer seen.deinit(std.testing.allocator);
    const Context = struct {
        config: *platform.ConfigurationObservable(bool),
        seen: *std.ArrayList(bool),
        fn run(context: *@This(), reader: *autorunModule.AutorunReader) !void {
            try context.seen.append(std.testing.allocator, reader.read(bool, context.config.observable()));
        }
    };
    var context = Context{ .config = config, .seen = &seen };
    const runner = try autorunModule.autorun(testing.allocator, &context, Context.run, null);
    defer runner.destroy();

    try testing.expectEqual(@as(usize, 1), seen.items.len);
    try testing.expectEqual(true, seen.items[0]);

    try service.set(.{ .bool = false });
    try testing.expectEqual(@as(usize, 2), seen.items.len);
    try testing.expectEqual(false, seen.items[1]);

    // An unrelated key event with an unchanged effective value is suppressed.
    try service.change.fire(.{ .source = .USER, .keys = &.{"other.key"} });
    try testing.expectEqual(@as(usize, 2), seen.items.len);

    // A configuration adapter without notifications rejects the observable.
    const read_only = configuration.IConfigurationService{ .context = &service, .get_value = TestConfiguration.getValue };
    try testing.expectError(error.ConfigurationNotificationsUnavailable, platform.observableConfigValue(bool, testing.allocator, read_only, "test.enabled", true, null));
}

test "observableConfigValue: enum parsing and fallback" {
    const Mode = enum { all, focused, off };
    var service = TestConfiguration.init(.{ .string = "focused" });
    defer service.deinit();

    const config = try platform.observableConfigValue(Mode, testing.allocator, service.interface(), "scm.countBadge", .all, null);
    defer config.destroy();
    try testing.expectEqual(Mode.focused, config.get());

    service.value = .{ .string = "invalid" };
    try service.change.fire(.{ .source = .USER, .keys = &.{"scm.countBadge"} });
    try testing.expectEqual(Mode.all, config.get());

    service.value = .{ .integer = 3 };
    try service.change.fire(.{ .source = .USER, .keys = &.{"scm.countBadge"} });
    try testing.expectEqual(Mode.all, config.get());
}

test "observableConfigValue: integer parsing and clamping" {
    var service = TestConfiguration.init(.{ .integer = 7 });
    defer service.deinit();
    const config = try platform.observableConfigValue(usize, testing.allocator, service.interface(), "test.count", 10, null);
    defer config.destroy();
    try testing.expectEqual(@as(usize, 7), config.get());

    service.value = .{ .integer = -1 };
    try service.change.fire(.{ .source = .USER, .keys = &.{"test.count"} });
    try testing.expectEqual(@as(usize, 10), config.get());
}

test "observableConfigValue: affectsConfiguration skips reading unrelated events" {
    var read_calls: usize = 0;
    const CountingConfig = struct {
        value: std.json.Value = .{ .bool = true },
        change: Emitter(Change),
        reads: *usize,
        fn getValue(ctx: *anyopaque, _: []const u8) ?*const std.json.Value {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.reads.* += 1;
            return &self.value;
        }
        fn interface(self: *@This()) configuration.IConfigurationService {
            return .{ .context = self, .get_value = getValue, .on_did_change_configuration = &self.change };
        }
    };
    var svc = CountingConfig{ .change = Emitter(Change).init(testing.allocator), .reads = &read_calls };
    defer svc.change.deinit();

    const cfg = try platform.observableConfigValue(bool, testing.allocator, svc.interface(), "test.enabled", true, null);
    defer cfg.destroy();

    const Watcher = struct {
        cfg: *platform.ConfigurationObservable(bool),
        runs: usize = 0,
        fn run(self: *@This(), reader: *autorunModule.AutorunReader) !void {
            _ = self.cfg.observable().read(reader);
            self.runs += 1;
        }
    };
    var watcher = Watcher{ .cfg = cfg };
    const ar = try autorunModule.autorun(testing.allocator, &watcher, Watcher.run, null);
    defer ar.destroy();
    try testing.expectEqual(@as(usize, 1), read_calls);

    // Change underlying value without affecting "test.enabled": must NOT re-read.
    svc.value = .{ .bool = false };
    try svc.change.fire(.{ .source = .USER, .keys = &.{"unrelated.key"} });
    try testing.expectEqual(@as(usize, 1), read_calls);
    try testing.expectEqual(@as(usize, 1), watcher.runs);

    // Affected key fires: reads and updates.
    try svc.change.fire(.{ .source = .USER, .keys = &.{"test.enabled"} });
    try testing.expectEqual(@as(usize, 2), read_calls);
    try testing.expectEqual(@as(usize, 2), watcher.runs);
    try testing.expectEqual(false, cfg.get());
}

test "observableConfigValueString suppresses unrelated and unchanged updates" {
    var svc = TestConfiguration.init(.{ .string = "cards" });
    defer svc.deinit();

    const cfg = try platform.observableConfigValueString(testing.allocator, svc.interface(), "multiDiffEditor.variant", "cards", null);
    defer cfg.destroy();

    var runs: usize = 0;
    const Watcher = struct {
        cfg: *platform.StringConfigurationObservable,
        runs: *usize,
        fn run(self: *@This(), reader: *autorunModule.AutorunReader) !void {
            _ = self.cfg.observable().read(reader);
            self.runs.* += 1;
        }
    };
    var watcher = Watcher{ .cfg = cfg, .runs = &runs };
    const ar = try autorunModule.autorun(testing.allocator, &watcher, Watcher.run, null);
    defer ar.destroy();
    try testing.expectEqual(@as(usize, 1), runs);

    // Unrelated key: suppressed.
    try svc.change.fire(.{ .source = .USER, .keys = &.{"other.key"} });
    try testing.expectEqual(@as(usize, 1), runs);

    // Affected key with equal string: suppressed without allocating or notifying.
    try svc.change.fire(.{ .source = .USER, .keys = &.{"multiDiffEditor.variant"} });
    try testing.expectEqual(@as(usize, 1), runs);

    // Affected key with new string: notifies.
    svc.value = .{ .string = "sideBySide" };
    try svc.change.fire(.{ .source = .USER, .keys = &.{"multiDiffEditor.variant"} });
    try testing.expectEqual(@as(usize, 2), runs);
    try testing.expectEqualStrings("sideBySide", cfg.get());
}

test "observableContextKey tracks context key changes lazily" {
    const contextkey = @import("../../../contextkey/common/contextkey.zig");
    var service = contextkey.ContextKeyService.init(testing.allocator);
    defer service.deinit();

    const key = try service.interface().createKey("test.flag", .{ .boolean = false });
    const other = try service.interface().createKey("other.flag", .{ .boolean = false });

    const obs = try platform.observableContextKey(testing.allocator, service.interface(), "test.flag", null);
    defer obs.destroy();

    // Unobserved reads service directly.
    try testing.expectEqual(false, obs.get().boolean);

    var runs: usize = 0;
    var last: bool = false;
    const Watcher = struct {
        obs: *platform.ContextKeyObservable,
        runs: *usize,
        last: *bool,
        fn run(self: *@This(), reader: *autorunModule.AutorunReader) !void {
            const val = self.obs.observable().read(reader);
            self.last.* = val.boolean;
            self.runs.* += 1;
        }
    };
    var watcher = Watcher{ .obs = obs, .runs = &runs, .last = &last };
    const ar = try autorunModule.autorun(testing.allocator, &watcher, Watcher.run, null);
    defer ar.destroy();
    try testing.expectEqual(@as(usize, 1), runs);
    try testing.expectEqual(false, last);

    other.set(.{ .boolean = true });
    try testing.expectEqual(@as(usize, 1), runs);

    key.set(.{ .boolean = true });
    try testing.expectEqual(@as(usize, 2), runs);
    try testing.expectEqual(true, last);

    // Setting equal value suppresses notification.
    key.set(.{ .boolean = true });
    try testing.expectEqual(@as(usize, 2), runs);
}
