// Port of `src/vs/editor/contrib/dropOrPasteInto/test/browser/copyPasteController.test.ts`.
const ITextModel = @import("../../../../common/model.zig").ITextModel;
const std = @import("std");
const Allocator = std.mem.Allocator;

const data_transfer = @import("../../../../../base/common/dataTransfer.zig");
const HierarchicalKind = @import("../../../../../base/common/hierarchicalKind.zig").HierarchicalKind;
const cancellation = @import("../../../../../base/common/cancellation.zig");
const IDisposable = @import("../../../../../base/common/lifecycle.zig").IDisposable;
const languages = @import("../../../../common/languages.zig");
const Selection = @import("../../../../common/core/selection.zig").Selection;
const Range = @import("../../../../common/core/range.zig").Range;
const features = @import("../../../../common/services/languageFeaturesService.zig");
const controller_mod = @import("../../browser/copyPasteController.zig");
const post_edit = @import("../../browser/postEditWidget.zig");
const TestHost = @import("testHost.zig").TestHost;

const Provider = struct {
    released: usize = 0,
    resolves: usize = 0,
    async_provide: bool = false,
    async_resolve: bool = false,
    prepare_calls: usize = 0,
    edits: [2]languages.DocumentPasteEdit = .{ .{ .title = "" }, .{ .title = "" } },
    edit_count: usize = 0,
    pending_callback: ?languages.DocumentPasteEditsCallback = null,
    pending_session: ?languages.DocumentPasteEditsSession = null,
    pending_resolve: ?languages.DocumentPasteEditResolveCallback = null,
    pending_resolve_edit: languages.DocumentPasteEdit = .{ .title = "" },
    resolved_text: []const u8 = "RESOLVED",

    fn dispose(self: *Provider) void {
        self.released += 1;
    }

    fn session(self: *Provider) languages.DocumentPasteEditsSession {
        return .{
            .edits = self.edits[0..self.edit_count],
            .disposable = IDisposable.from(Provider, self, Provider.dispose),
        };
    }

    fn provide(
        context: *anyopaque,
        allocator: Allocator,
        model: ITextModel,
        ranges: []const Range,
        transfer: *const data_transfer.VSDataTransfer,
        paste_context: languages.DocumentPasteContext,
        token: cancellation.CancellationToken,
        callback: languages.DocumentPasteEditsCallback,
    ) anyerror!?IDisposable {
        _ = allocator;
        _ = model;
        _ = ranges;
        _ = transfer;
        _ = paste_context;
        _ = token;
        const self: *Provider = @ptrCast(@alignCast(context));
        if (self.async_provide) {
            self.pending_callback = callback;
            return IDisposable.none;
        }
        const value = self.session();
        callback.complete(callback.context, value);
        return null;
    }

    fn completeProvide(self: *Provider) void {
        const callback = self.pending_callback orelse return;
        self.pending_callback = null;
        callback.complete(callback.context, self.session());
    }

    fn resolve(
        context: *anyopaque,
        allocator: Allocator,
        edit: languages.DocumentPasteEdit,
        token: cancellation.CancellationToken,
        callback: languages.DocumentPasteEditResolveCallback,
    ) anyerror!?IDisposable {
        _ = allocator;
        _ = token;
        const self: *Provider = @ptrCast(@alignCast(context));
        self.resolves += 1;
        if (self.async_resolve and std.mem.eql(u8, edit.title, "Resolve test")) {
            self.pending_resolve = callback;
            self.pending_resolve_edit = edit;
            return IDisposable.none;
        }
        var resolved = edit;
        if (std.mem.eql(u8, edit.title, "Resolve test")) resolved.insert_text = .{ .plain = self.resolved_text };
        callback.complete(callback.context, resolved);
        return null;
    }

    fn completeResolve(self: *Provider) void {
        const callback = self.pending_resolve orelse return;
        self.pending_resolve = null;
        var resolved = self.pending_resolve_edit;
        resolved.insert_text = .{ .plain = self.resolved_text };
        callback.complete(callback.context, resolved);
    }

    fn prepare(
        context: *anyopaque,
        allocator: Allocator,
        model: ITextModel,
        ranges: []const Range,
        transfer: *const data_transfer.VSDataTransfer,
        token: cancellation.CancellationToken,
        callback: languages.PrepareDocumentPasteCallback,
    ) anyerror!?IDisposable {
        _ = allocator;
        _ = model;
        _ = ranges;
        _ = transfer;
        _ = token;
        const self: *Provider = @ptrCast(@alignCast(context));
        self.prepare_calls += 1;
        var prepared = data_transfer.VSDataTransfer.init(std.heap.page_allocator);
        prepared.append("text/x-prepared", data_transfer.createStringDataTransferItem("prepared", null)) catch {
            prepared.deinit();
            return null;
        };
        callback.complete(callback.context, prepared);
        return null;
    }
};

fn providerInterface(provider: *Provider) languages.DocumentPasteEditProvider {
    return .{
        .context = provider,
        .id = "test",
        .copy_mime_types = &.{},
        .paste_mime_types = &.{"text/plain"},
        .provided_paste_edit_kinds = &.{HierarchicalKind.init("test")},
        .provide_document_paste_edits = Provider.provide,
        .resolve_document_paste_edit = Provider.resolve,
    };
}

fn triggerPaste(context: *anyopaque, payload: controller_mod.PastePayload) anyerror!void {
    const host: *TestHost = @ptrCast(@alignCast(context));
    try host.setValue(payload.text);
}

fn pasteHost(host: *TestHost) controller_mod.PasteEditorHost {
    return .{
        .context = host,
        .has_text_focus = TestHost.hasTextFocus,
        .get_model = TestHost.getModel,
        .get_selections = TestHost.getSelections,
        .is_read_only = TestHost.isReadOnly,
        .is_paste_as_enabled = TestHost.isPasteAsEnabled,
        .show_paste_selector_after_paste = TestHost.showPasteSelectorAfterPaste,
        .focus = TestHost.focus,
        .trigger_paste = triggerPaste,
        .watch_editor_state = TestHost.watch,
        .execute_command = TestHost.executeCommand,
        .write_clipboard_metadata = TestHost.writeClipboardMetadata,
        .clear_clipboard_internal_state = TestHost.clearInternalState,
        .get_paste_as_preferences = TestHost.getPastePreferences,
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
    shared: *controller_mod.CopyPasteControllerShared,
    controller: *controller_mod.CopyPasteController.Session,

    fn deinit(self: *Setup) void {
        self.controller.deinit();
        self.allocator.destroy(self.controller);
        self.shared.deinit();
        self.allocator.destroy(self.shared);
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
    const shared = try allocator.create(controller_mod.CopyPasteControllerShared);
    errdefer allocator.destroy(shared);
    shared.* = controller_mod.CopyPasteControllerShared.init(allocator);
    errdefer shared.deinit();
    const controller = try allocator.create(controller_mod.CopyPasteController.Session);
    errdefer allocator.destroy(controller);
    controller.* = try controller_mod.CopyPasteController.Session.init(allocator, std.testing.io, pasteHost(host), shared, iface);
    return .{ .allocator = allocator, .lf = lf, .iface = iface, .shared = shared, .controller = controller };
}

test "CopyPasteController: resolves alternatives after the initial paste and releases edits on clear" {
    const allocator = std.testing.allocator;
    var host = try TestHost.init(allocator, "");
    defer host.deinit();
    var state = Provider{};
    state.edits = .{
        .{ .title = "Resolve test", .insert_text = .{ .plain = "UNRESOLVED" }, .kind = HierarchicalKind.init("test"), .yield_to = &.{.{ .kind = HierarchicalKind.init("text.plain") }} },
        .{ .title = "Plain text", .insert_text = .{ .plain = "PLAIN" }, .kind = HierarchicalKind.init("text.plain") },
    };
    state.edit_count = 2;
    const provider = providerInterface(&state);

    var setup_state = try setup(&host);
    defer setup_state.deinit();

    var transfer = data_transfer.VSDataTransfer.init(allocator);
    defer transfer.deinit();
    try transfer.append("text/plain", data_transfer.createStringDataTransferItem("PLAIN", null));
    const selections = [_]Selection{Selection.init(1, 1, 1, 1)};

    setup_state.controller.doPasteInline(&.{provider}, &selections, &transfer, null);
    try std.testing.expectEqual(@as(?bool, true), setup_state.controller.finishedPaste());
    try expectText(&host, "PLAIN");
    try std.testing.expectEqual(@as(usize, 0), state.released);
    try std.testing.expectEqual(@as(usize, 1), state.resolves);

    setup_state.controller.changePasteType();
    try std.testing.expectEqual(@as(usize, 1), host.picker_show_count);
    try std.testing.expectEqualStrings("Plain text", host.picker_items[0].label);
    try std.testing.expectEqualStrings("Resolve test", host.picker_items[1].label);
    host.completePick(1);
    try expectText(&host, "RESOLVED");
    try std.testing.expectEqual(@as(usize, 2), state.resolves);

    setup_state.controller.changePasteType();
    host.completePick(0);
    try expectText(&host, "PLAIN");
    try std.testing.expectEqual(@as(usize, 3), state.resolves);

    setup_state.controller.clearWidgets();
    try std.testing.expectEqual(@as(usize, 1), state.released);
}

test "CopyPasteController: releases edits when the selector is disabled or there is a single edit" {
    const allocator = std.testing.allocator;
    inline for (.{ true, false }) |selector_enabled| {
        var host = try TestHost.init(allocator, "");
        defer host.deinit();
        host.paste_selector_after_paste = selector_enabled;
        var state = Provider{};
        state.edits[0] = .{ .title = "Plain text", .insert_text = .{ .plain = "PLAIN" }, .kind = HierarchicalKind.init("text.plain") };
        state.edit_count = if (selector_enabled) 1 else 2;
        if (!selector_enabled) {
            state.edits[1] = .{ .title = "Second", .insert_text = .{ .plain = "SECOND" }, .kind = HierarchicalKind.init("test") };
        }
        const provider = providerInterface(&state);

        var setup_state = try setup(&host);
        defer setup_state.deinit();

        var transfer = data_transfer.VSDataTransfer.init(allocator);
        defer transfer.deinit();
        try transfer.append("text/plain", data_transfer.createStringDataTransferItem("PLAIN", null));
        const selections = [_]Selection{Selection.init(1, 1, 1, 1)};
        setup_state.controller.doPasteInline(&.{provider}, &selections, &transfer, null);
        try std.testing.expectEqual(@as(?bool, true), setup_state.controller.finishedPaste());
        try expectText(&host, "PLAIN");
        try std.testing.expectEqual(@as(usize, 1), state.released);
    }
}

test "CopyPasteController: async provider completion drives the paste result" {
    const allocator = std.testing.allocator;
    var host = try TestHost.init(allocator, "");
    defer host.deinit();
    var state = Provider{ .async_provide = true };
    state.edits[0] = .{ .title = "Plain text", .insert_text = .{ .plain = "PLAIN" }, .kind = HierarchicalKind.init("text.plain") };
    state.edit_count = 1;
    const provider = providerInterface(&state);

    var setup_state = try setup(&host);
    defer setup_state.deinit();

    var transfer = data_transfer.VSDataTransfer.init(allocator);
    defer transfer.deinit();
    try transfer.append("text/plain", data_transfer.createStringDataTransferItem("PLAIN", null));
    const selections = [_]Selection{Selection.init(1, 1, 1, 1)};
    setup_state.controller.doPasteInline(&.{provider}, &selections, &transfer, null);
    try std.testing.expectEqual(@as(?bool, null), setup_state.controller.finishedPaste());
    try expectText(&host, "");

    state.completeProvide();
    try std.testing.expectEqual(@as(?bool, true), setup_state.controller.finishedPaste());
    try expectText(&host, "PLAIN");
    try std.testing.expectEqual(@as(usize, 1), state.released);
}

test "CopyPasteController: cancellation detaches a pending provider and releases its session" {
    const allocator = std.testing.allocator;
    var host = try TestHost.init(allocator, "");
    defer host.deinit();
    var state = Provider{ .async_provide = true };
    state.edits[0] = .{ .title = "Plain text", .insert_text = .{ .plain = "PLAIN" }, .kind = HierarchicalKind.init("text.plain") };
    state.edit_count = 1;
    const provider = providerInterface(&state);

    var setup_state = try setup(&host);
    defer setup_state.deinit();

    var transfer = data_transfer.VSDataTransfer.init(allocator);
    defer transfer.deinit();
    try transfer.append("text/plain", data_transfer.createStringDataTransferItem("PLAIN", null));
    const selections = [_]Selection{Selection.init(1, 1, 1, 1)};
    setup_state.controller.doPasteInline(&.{provider}, &selections, &transfer, null);
    try std.testing.expectEqual(@as(?bool, null), setup_state.controller.finishedPaste());

    host.notifyStateChanged();
    try std.testing.expectEqual(@as(?bool, false), setup_state.controller.finishedPaste());
    try expectText(&host, "");

    state.completeProvide();
    try std.testing.expectEqual(@as(usize, 1), state.released);
    try expectText(&host, "");
}

test "CopyPasteController: a model version change rejects a pending provider result" {
    const allocator = std.testing.allocator;
    var host = try TestHost.init(allocator, "");
    defer host.deinit();
    var state = Provider{ .async_provide = true };
    state.edits[0] = .{ .title = "Plain text", .insert_text = .{ .plain = "PLAIN" }, .kind = HierarchicalKind.init("text.plain") };
    state.edit_count = 1;
    const provider = providerInterface(&state);

    var setup_state = try setup(&host);
    defer setup_state.deinit();

    var transfer = data_transfer.VSDataTransfer.init(allocator);
    defer transfer.deinit();
    try transfer.append("text/plain", data_transfer.createStringDataTransferItem("PLAIN", null));
    const selections = [_]Selection{Selection.init(1, 1, 1, 1)};
    setup_state.controller.doPasteInline(&.{provider}, &selections, &transfer, null);

    // Change the model without firing the editor-state watcher: the captured
    // model version still guards the result.
    try host.setValue("changed");
    state.completeProvide();
    try std.testing.expectEqual(@as(?bool, false), setup_state.controller.finishedPaste());
    try std.testing.expectEqual(@as(usize, 1), state.released);
    try expectText(&host, "changed");
}

test "CopyPasteController: finishedPaste reports cancellation of an explicit paste" {
    const allocator = std.testing.allocator;
    var host = try TestHost.init(allocator, "");
    defer host.deinit();
    var state = Provider{ .async_provide = true };
    state.edits[0] = .{ .title = "Plain text", .insert_text = .{ .plain = "PLAIN" }, .kind = HierarchicalKind.init("text.plain") };
    state.edit_count = 1;
    const provider = providerInterface(&state);

    var setup_state = try setup(&host);
    defer setup_state.deinit();

    var transfer = data_transfer.VSDataTransfer.init(allocator);
    defer transfer.deinit();
    try transfer.append("text/plain", data_transfer.createStringDataTransferItem("PLAIN", null));
    const selections = [_]Selection{Selection.init(1, 1, 1, 1)};
    setup_state.controller.showPasteAsPick(.{ .provider_id = "test" }, &.{provider}, &selections, &transfer, null);
    try std.testing.expectEqual(@as(?bool, null), setup_state.controller.finishedPaste());

    try host.contentChanged("Changed draft");
    try std.testing.expectEqual(@as(?bool, false), setup_state.controller.finishedPaste());
    state.completeProvide();
    try expectText(&host, "Changed draft");
}

test "CopyPasteController: preference chooses the initial active edit" {
    const allocator = std.testing.allocator;
    var host = try TestHost.init(allocator, "");
    defer host.deinit();
    host.paste_preferences = &.{"text.b"};
    var state = Provider{};
    state.edits = .{
        .{ .title = "A", .insert_text = .{ .plain = "A" }, .kind = HierarchicalKind.init("text.a") },
        .{ .title = "B", .insert_text = .{ .plain = "B" }, .kind = HierarchicalKind.init("text.b") },
    };
    state.edit_count = 2;
    const provider = providerInterface(&state);

    var setup_state = try setup(&host);
    defer setup_state.deinit();

    var transfer = data_transfer.VSDataTransfer.init(allocator);
    defer transfer.deinit();
    try transfer.append("text/plain", data_transfer.createStringDataTransferItem("PLAIN", null));
    const selections = [_]Selection{Selection.init(1, 1, 1, 1)};
    setup_state.controller.doPasteInline(&.{provider}, &selections, &transfer, null);
    try expectText(&host, "B");
    try std.testing.expectEqual(@as(usize, 0), state.released);
    setup_state.controller.clearWidgets();
    try std.testing.expectEqual(@as(usize, 1), state.released);
}

test "CopyPasteController: a failed undo reports an error and releases the transferred session" {
    const allocator = std.testing.allocator;
    var host = try TestHost.init(allocator, "");
    defer host.deinit();
    host.undo_fails = true;
    var state = Provider{};
    state.edits = .{
        .{ .title = "Plain text", .insert_text = .{ .plain = "PLAIN" }, .kind = HierarchicalKind.init("text.plain") },
        .{ .title = "Second", .insert_text = .{ .plain = "SECOND" }, .kind = HierarchicalKind.init("test") },
    };
    state.edit_count = 2;
    const provider = providerInterface(&state);

    var setup_state = try setup(&host);
    defer setup_state.deinit();

    var transfer = data_transfer.VSDataTransfer.init(allocator);
    defer transfer.deinit();
    try transfer.append("text/plain", data_transfer.createStringDataTransferItem("PLAIN", null));
    const selections = [_]Selection{Selection.init(1, 1, 1, 1)};
    setup_state.controller.doPasteInline(&.{provider}, &selections, &transfer, null);
    setup_state.controller.changePasteType();
    host.completePick(1);
    try std.testing.expect(host.notification_count >= 1);
    try std.testing.expectEqual(@as(usize, 1), state.released);
    try expectText(&host, "PLAIN");
}

test "CopyPasteController: cancellation during alternative resolution drops the replacement" {
    const allocator = std.testing.allocator;
    var host = try TestHost.init(allocator, "");
    defer host.deinit();
    var state = Provider{ .async_resolve = true };
    state.edits = .{
        .{ .title = "Resolve test", .insert_text = .{ .plain = "UNRESOLVED" }, .kind = HierarchicalKind.init("test"), .yield_to = &.{.{ .kind = HierarchicalKind.init("text.plain") }} },
        .{ .title = "Plain text", .insert_text = .{ .plain = "PLAIN" }, .kind = HierarchicalKind.init("text.plain") },
    };
    state.edit_count = 2;
    const provider = providerInterface(&state);

    var setup_state = try setup(&host);
    defer setup_state.deinit();

    var transfer = data_transfer.VSDataTransfer.init(allocator);
    defer transfer.deinit();
    try transfer.append("text/plain", data_transfer.createStringDataTransferItem("PLAIN", null));
    const selections = [_]Selection{Selection.init(1, 1, 1, 1)};
    setup_state.controller.doPasteInline(&.{provider}, &selections, &transfer, null);
    try expectText(&host, "PLAIN");

    setup_state.controller.changePasteType();
    host.completePick(1);
    try std.testing.expectEqual(@as(usize, 2), state.resolves);
    try host.contentChanged("changed");
    state.completeResolve();
    try expectText(&host, "changed");
    try std.testing.expectEqual(@as(usize, 1), state.released);
    setup_state.controller.clearWidgets();
    try std.testing.expectEqual(@as(usize, 1), state.released);
}

test "CopyPasteController: copy preparation metadata is merged into a later paste" {
    const allocator = std.testing.allocator;
    var host = try TestHost.init(allocator, "");
    defer host.deinit();
    var state = Provider{};
    state.edits[0] = .{ .title = "Prepared", .insert_text = .{ .plain = "PREPARED" }, .kind = HierarchicalKind.init("test") };
    state.edit_count = 1;
    var provider = providerInterface(&state);
    provider.copy_mime_types = &.{"text/x-prepared"};
    provider.paste_mime_types = &.{"text/x-prepared"};
    provider.prepare_document_paste = Provider.prepare;

    var setup_state = try setup(&host);
    defer setup_state.deinit();

    // Register the provider so handleCopy and handlePaste discover it.
    const registration = try setup_state.iface.document_paste_edit_provider.register(.{ .language = "*" }, provider);
    defer registration.dispose();

    const copy_ranges = [_]Range{Range.init(1, 1, 1, 1)};
    setup_state.controller.handleCopy(.{ .source_ranges = &copy_ranges });
    try std.testing.expectEqual(@as(usize, 1), state.prepare_calls);
    try std.testing.expect(host.clipboard_metadata != null);

    // The metadata handle written by handleCopy identifies the prepared data.
    const metadata_mime = "application/vnd.code.copymetadata";
    var paste_transfer = data_transfer.VSDataTransfer.init(allocator);
    defer paste_transfer.deinit();
    try paste_transfer.append(metadata_mime, data_transfer.createStringDataTransferItem(host.clipboard_metadata.?, null));
    var event = controller_mod.ClipboardPasteEvent{ .data_transfer = &paste_transfer };
    setup_state.controller.handlePaste(&event);
    try std.testing.expect(event.handled);
    try std.testing.expectEqual(@as(?bool, true), setup_state.controller.finishedPaste());
    try expectText(&host, "PREPARED");
}

test "CopyPasteController: getInitialActiveEditIndex follows configured kinds" {
    const allocator = std.testing.allocator;
    var host = try TestHost.init(allocator, "");
    defer host.deinit();
    host.paste_preferences = &.{ "text.missing", "text.b" };
    var setup_state = try setup(&host);
    defer setup_state.deinit();

    const edits = [_]controller_mod.PasteEditWithProvider{
        .{ .edit = .{ .title = "A", .kind = HierarchicalKind.init("text.a") }, .provider = .{ .context = &host } },
        .{ .edit = .{ .title = "B", .kind = HierarchicalKind.init("text.b") }, .provider = .{ .context = &host } },
    };
    try std.testing.expectEqual(@as(usize, 1), setup_state.controller.getInitialActiveEditIndex(host.textModel(), &edits));
}

test "CopyPasteController: providerMatchesPreference uses provided kinds, prefix kinds and provider ids" {
    const allocator = std.testing.allocator;
    var host = try TestHost.init(allocator, "");
    defer host.deinit();
    var setup_state = try setup(&host);
    defer setup_state.deinit();

    var state = Provider{};
    var provider = providerInterface(&state);
    provider.provided_paste_edit_kinds = &.{ HierarchicalKind.init("text.plain"), HierarchicalKind.init("text.html") };
    try std.testing.expect(setup_state.controller.providerMatchesPreference(provider, .{ .only = HierarchicalKind.init("text") }));
    try std.testing.expect(setup_state.controller.providerMatchesPreference(provider, .{ .preferences = &.{HierarchicalKind.init("text.html")} }));
    try std.testing.expect(setup_state.controller.providerMatchesPreference(provider, .{ .provider_id = "test" }));
    try std.testing.expect(!setup_state.controller.providerMatchesPreference(provider, .{ .only = HierarchicalKind.init("source") }));
}
