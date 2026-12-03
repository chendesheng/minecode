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

    var seen = std.array_list.Managed(bool).init(testing.allocator);
    defer seen.deinit();
    const Context = struct {
        config: *platform.ConfigurationObservable(bool),
        seen: *std.array_list.Managed(bool),
        fn run(context: *@This(), reader: *autorunModule.AutorunReader) !void {
            try context.seen.append(reader.read(bool, context.config.observable()));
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
