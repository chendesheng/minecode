// Focused tests for the portable drop controller, covering the upstream
// `DocumentDropEditProvider` contract for text and resource/uri-list drops,
// yield-to ordering, configured default selection and async cancellation.
const ITextModel = @import("../../../../common/model.zig").ITextModel;
const std = @import("std");
const Allocator = std.mem.Allocator;

const data_transfer = @import("../../../../../base/common/dataTransfer.zig");
const HierarchicalKind = @import("../../../../../base/common/hierarchicalKind.zig").HierarchicalKind;
const cancellation = @import("../../../../../base/common/cancellation.zig");
const IDisposable = @import("../../../../../base/common/lifecycle.zig").IDisposable;
const languages = @import("../../../../common/languages.zig");
const Position = @import("../../../../common/core/position.zig").Position;
const features = @import("../../../../common/services/languageFeaturesService.zig");
const controller_mod = @import("../../browser/dropIntoEditorController.zig");
const TestHost = @import("testHost.zig").TestHost;

const Provider = struct {
    released: usize = 0,
    async_provide: bool = false,
    edits: [2]languages.DocumentDropEdit = .{ .{ .title = "" }, .{ .title = "" } },
    edit_count: usize = 0,
    pending_callback: ?languages.DocumentDropEditsCallback = null,

    fn dispose(self: *Provider) void {
        self.released += 1;
    }

    fn session(self: *Provider) languages.DocumentDropEditsSession {
        return .{
            .edits = self.edits[0..self.edit_count],
            .disposable = IDisposable.from(Provider, self, Provider.dispose),
        };
    }

    fn provide(
        context: *anyopaque,
        allocator: Allocator,
        model: ITextModel,
        position: Position,
        transfer: *const data_transfer.VSDataTransfer,
        token: cancellation.CancellationToken,
        callback: languages.DocumentDropEditsCallback,
    ) anyerror!?IDisposable {
        _ = allocator;
        _ = model;
        _ = position;
        _ = transfer;
        _ = token;
        const self: *Provider = @ptrCast(@alignCast(context));
        if (self.async_provide) {
            self.pending_callback = callback;
            return IDisposable.none;
        }
        callback.complete(callback.context, self.session());
        return null;
    }

    fn completeProvide(self: *Provider) void {
        const callback = self.pending_callback orelse return;
        self.pending_callback = null;
        callback.complete(callback.context, self.session());
    }
};

fn interface(provider: *Provider, mime_types: ?[]const []const u8) languages.DocumentDropEditProvider {
    return .{
        .context = provider,
        .id = "test",
        .drop_mime_types = mime_types,
        .provided_drop_edit_kinds = &.{},
        .provide_document_drop_edits = Provider.provide,
    };
}

fn dropHost(host: *TestHost) controller_mod.DropEditorHost {
    return .{
        .context = host,
        .get_model = TestHost.getModel,
        .focus = TestHost.focus,
        .set_position = TestHost.setDropPosition,
        .show_drop_selector_after_drop = TestHost.showDropSelectorAfterDrop,
        .watch_editor_state = TestHost.watch,
        .get_drop_preferences = TestHost.getDropPreferences,
        .post_edit = host.postHost(),
    };
}

fn expectText(host: *TestHost, expected: []const u8) !void {
    const text = try host.getValue();
    defer host.allocator.free(text);
    try std.testing.expectEqualStrings(expected, text);
}

const Setup = struct {
    allocator: Allocator,
    lf: *features.LanguageFeaturesService,
    iface: *@import("../../../../common/services/languageFeatures.zig").ILanguageFeaturesService,
    controller: *controller_mod.DropIntoEditorController.Session,

    fn deinit(self: *Setup) void {
        self.controller.deinit();
        self.allocator.destroy(self.controller);
        self.lf.deinit();
        self.allocator.destroy(self.lf);
        self.allocator.destroy(self.iface);
    }
};

fn setup(host: *TestHost) !Setup {
    const allocator = host.allocator;
    const lf = try allocator.create(features.LanguageFeaturesService);
    errdefer allocator.destroy(lf);
    lf.* = features.LanguageFeaturesService.init(allocator);
    errdefer lf.deinit();
    const iface = try allocator.create(@import("../../../../common/services/languageFeatures.zig").ILanguageFeaturesService);
    errdefer allocator.destroy(iface);
    iface.* = lf.interface();
    const controller = try allocator.create(controller_mod.DropIntoEditorController.Session);
    errdefer allocator.destroy(controller);
    controller.* = try controller_mod.DropIntoEditorController.Session.init(allocator, dropHost(host), iface);
    return .{ .allocator = allocator, .lf = lf, .iface = iface, .controller = controller };
}

test "DropIntoEditorController: uri-list edits are sorted and the configured kind is the default" {
    const allocator = std.testing.allocator;
    var host = try TestHost.init(allocator, "");
    defer host.deinit();
    host.drop_preferences = &.{"text.html"};
    var state = Provider{};
    state.edits = .{
        .{
            .title = "Insert text",
            .insert_text = .{ .plain = "TEXT" },
            .kind = HierarchicalKind.init("text.html"),
            .handled_mime_type = "text/html",
            .yield_to = &.{.{ .mime_type = "text/uri-list" }},
        },
        .{
            .title = "Insert Path",
            .insert_text = .{ .plain = "PATH" },
            .kind = HierarchicalKind.init("uri.path.absolute"),
            .handled_mime_type = "text/uri-list",
        },
    };
    state.edit_count = 2;
    const provider = interface(&state, &.{"text/uri-list"});

    var setup_state = try setup(&host);
    defer setup_state.deinit();
    const registration = try setup_state.iface.document_drop_edit_provider.register(.{ .language = "*" }, provider);
    defer registration.dispose();

    var transfer = data_transfer.VSDataTransfer.init(allocator);
    defer transfer.deinit();
    try transfer.append("text/uri-list", data_transfer.createStringDataTransferItem("file:///a", null));

    setup_state.controller.onDropIntoEditor(Position.init(1, 1), &transfer);
    try std.testing.expectEqual(@as(?bool, true), setup_state.controller.finishedDrop());
    try expectText(&host, "TEXT");
    try std.testing.expectEqual(@as(usize, 0), state.released);

    setup_state.controller.changeDropType();
    try std.testing.expectEqual(@as(usize, 1), host.picker_show_count);
    try std.testing.expectEqual(@as(usize, 2), host.picker_items.len);
    try std.testing.expectEqualStrings("Insert Path", host.picker_items[0].label);
    try std.testing.expectEqualStrings("Insert text", host.picker_items[1].label);
    try std.testing.expectEqual(@as(usize, 1), host.picker_active_index);

    host.completePick(0);
    try expectText(&host, "PATH");
    setup_state.controller.clearWidgets();
    try std.testing.expectEqual(@as(usize, 1), state.released);
}

test "DropIntoEditorController: text drops choose the first edit after yield sorting" {
    const allocator = std.testing.allocator;
    var host = try TestHost.init(allocator, "");
    defer host.deinit();
    var state = Provider{};
    state.edits[0] = .{
        .title = "Plain",
        .insert_text = .{ .plain = "TEXT" },
        .kind = HierarchicalKind.init("text.plain"),
        .handled_mime_type = "text/plain",
    };
    state.edit_count = 1;
    const provider = interface(&state, &.{"text/plain"});

    var setup_state = try setup(&host);
    defer setup_state.deinit();
    const registration = try setup_state.iface.document_drop_edit_provider.register(.{ .language = "*" }, provider);
    defer registration.dispose();

    var transfer = data_transfer.VSDataTransfer.init(allocator);
    defer transfer.deinit();
    try transfer.append("text/plain", data_transfer.createStringDataTransferItem("TEXT", null));
    setup_state.controller.onDropIntoEditor(Position.init(1, 3), &transfer);
    try std.testing.expectEqual(@as(?bool, true), setup_state.controller.finishedDrop());
    try expectText(&host, "TEXT");
    try std.testing.expectEqual(@as(usize, 1), state.released);
}

test "DropIntoEditorController: async provider completion drives the drop result" {
    const allocator = std.testing.allocator;
    var host = try TestHost.init(allocator, "");
    defer host.deinit();
    var state = Provider{ .async_provide = true };
    state.edits[0] = .{
        .title = "Plain",
        .insert_text = .{ .plain = "TEXT" },
        .kind = HierarchicalKind.init("text.plain"),
        .handled_mime_type = "text/plain",
    };
    state.edit_count = 1;
    const provider = interface(&state, &.{"text/plain"});

    var setup_state = try setup(&host);
    defer setup_state.deinit();
    const registration = try setup_state.iface.document_drop_edit_provider.register(.{ .language = "*" }, provider);
    defer registration.dispose();

    var transfer = data_transfer.VSDataTransfer.init(allocator);
    defer transfer.deinit();
    try transfer.append("text/plain", data_transfer.createStringDataTransferItem("TEXT", null));
    setup_state.controller.onDropIntoEditor(Position.init(1, 1), &transfer);
    try std.testing.expectEqual(@as(?bool, null), setup_state.controller.finishedDrop());
    state.completeProvide();
    try std.testing.expectEqual(@as(?bool, true), setup_state.controller.finishedDrop());
    try expectText(&host, "TEXT");
    try std.testing.expectEqual(@as(usize, 1), state.released);
}

test "DropIntoEditorController: cancellation detaches a pending drop" {
    const allocator = std.testing.allocator;
    var host = try TestHost.init(allocator, "");
    defer host.deinit();
    var state = Provider{ .async_provide = true };
    state.edits[0] = .{
        .title = "Plain",
        .insert_text = .{ .plain = "TEXT" },
        .kind = HierarchicalKind.init("text.plain"),
        .handled_mime_type = "text/plain",
    };
    state.edit_count = 1;
    const provider = interface(&state, &.{"text/plain"});

    var setup_state = try setup(&host);
    defer setup_state.deinit();
    const registration = try setup_state.iface.document_drop_edit_provider.register(.{ .language = "*" }, provider);
    defer registration.dispose();

    var transfer = data_transfer.VSDataTransfer.init(allocator);
    defer transfer.deinit();
    try transfer.append("text/plain", data_transfer.createStringDataTransferItem("TEXT", null));
    setup_state.controller.onDropIntoEditor(Position.init(1, 1), &transfer);
    try std.testing.expectEqual(@as(?bool, null), setup_state.controller.finishedDrop());
    host.notifyStateChanged();
    try std.testing.expectEqual(@as(?bool, false), setup_state.controller.finishedDrop());
    state.completeProvide();
    try expectText(&host, "");
    try std.testing.expectEqual(@as(usize, 1), state.released);
}
