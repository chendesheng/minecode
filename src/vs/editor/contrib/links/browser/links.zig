// Port of LinkDetector and OpenLinkAction from `src/vs/editor/contrib/links/browser/links.ts`.
// The editor owns pending provider work and resolves URLs through
// IOpenerService. The current command queries providers on demand;
// continuous link decoration and ClickLinkGesture remain unported.
const std = @import("std");
const Allocator = std.mem.Allocator;

const IDisposable = @import("../../../../base/common/lifecycle.zig").IDisposable;
const Position = @import("../../../common/core/position.zig").Position;
const opener = @import("../../../../platform/opener/common/opener.zig");
const languages = @import("../../../common/languages.zig");
const LanguageFeaturesService = @import("../../../common/services/languageFeaturesService.zig").LanguageFeaturesService;
const Editor = @import("../../../browser/widget/codeEditor/codeEditorWidgetTerminal.zig").Editor;

pub fn openLinkAction() @import("../../../../platform/actions/common/actions.zig").Action2 {
    return .{
        .command = .{ .id = "editor.action.openLink", .title = "Open Link" },
        .f1 = true,
        .context = @constCast(&{}),
        .run_fn = struct {
            fn run(_: *anyopaque, accessor: @import("../../../../platform/instantiation/common/instantiation.zig").ServicesAccessor) !void {
                const editors = try accessor.get(@import("../../../browser/services/codeEditorService.zig").code_editor_service_id);
                const editor = editors.getFocusedCodeEditor() orelse editors.getActiveCodeEditor() orelse return;
                const detector = editor.getContribution(LinkDetector) orelse return;
                try detector.openLinks((try accessor.get(opener.opener_service_id)).*);
            }
        }.run,
    };
}

pub const LinkDetector = struct {
    pub const ID = "editor.linkDetector";
    editor: *Editor,
    pending: ?*PendingOpenLink = null,
    model_listener: ?usize = null,
    features_listener: ?usize = null,

    pub fn create(editor: *Editor) !*LinkDetector {
        const self = try editor.allocator.create(LinkDetector);
        self.* = .{ .editor = editor };
        errdefer self.dispose();
        self.model_listener = try editor.on_will_change_model.listen(self, onModelChanged);
        self.features_listener = try editor.on_did_change_language_features.listen(self, onFeaturesChanged);
        return self;
    }

    fn onModelChanged(_: @import("../../../common/editorCommon.zig").IModelChangedEvent, self: *LinkDetector) !void {
        self.stop();
    }

    fn onFeaturesChanged(_: ?*LanguageFeaturesService, self: *LinkDetector) !void {
        self.stop();
    }

    fn stop(self: *LinkDetector) void {
        if (self.pending) |pending| pending.deinit();
    }

    pub fn dispose(self: *LinkDetector) void {
        self.stop();
        if (self.model_listener) |id| self.editor.on_will_change_model.unlisten(id);
        if (self.features_listener) |id| self.editor.on_did_change_language_features.unlisten(id);
        self.editor.allocator.destroy(self);
    }

    pub fn openLinks(self: *LinkDetector, service: opener.IOpenerService) !void {
        self.stop();
        const editor = self.editor;
        const features = editor.language_features orelse return;
        if (!editor.hasModel()) return;
        const allocator = editor.allocator;
        const selections = try editor.getSelections();
        defer allocator.free(selections);
        if (selections.len == 0) return;
        const pending = try allocator.create(PendingOpenLink);
        pending.* = .{
            .controller = self,
            .allocator = allocator,
            .service = service,
            .arena = std.heap.ArenaAllocator.init(allocator),
            .editor = editor,
            .features = features,
        };
        self.pending = pending;
        errdefer pending.deinit();
        pending.targets = try pending.arena.allocator().alloc(Target, selections.len);
        for (selections, pending.targets) |selection, *target| target.* = .{ .position = selection.getEndPosition() };
        pending.registry_listener = try features.link_provider.on_did_change.listen(pending, PendingOpenLink.onProvidersChanged);
        pending.language_listener = try editor.model.listenDidChangeLanguage(pending, PendingOpenLink.onLanguageChanged);
        pending.providers = features.link_provider.ordered(
            pending.arena.allocator(),
            editor.model,
            false,
        ) catch {
            pending.deinit();
            return;
        };
        if (pending.providers.len == 0) {
            pending.deinit();
            editor.setMessage("No link provider for this document", .{});
            return;
        }
        pending.requestNext();
    }

    const Target = struct { position: Position, url: ?[]const u8 = null, open_to_side: bool = false };

    const PendingOpenLink = struct {
        controller: *LinkDetector,
        allocator: Allocator,
        service: opener.IOpenerService,
        arena: std.heap.ArenaAllocator,
        editor: *Editor,
        targets: []Target = &.{},
        features: *LanguageFeaturesService,
        registry_listener: ?usize = null,
        language_listener: ?usize = null,
        requesting: bool = false,
        synchronous_result: ?anyerror!?languages.LinksList = null,
        providers: []const languages.LinkProvider = &.{},
        next_index: usize = 0,
        active_provider: ?languages.LinkProvider = null,
        active_list: ?languages.LinksList = null,
        resolving_target_index: usize = 0,
        resolving_sync: bool = false,
        synchronous_resolve: ?(anyerror!?languages.ILink) = null,
        request: ?IDisposable = null,
        finished: bool = false,

        fn onProvidersChanged(_: usize, self: *PendingOpenLink) !void {
            self.deinit();
        }

        fn onLanguageChanged(_: @import("../../../common/textModelEvents.zig").ModelLanguageChangedEvent, self: *PendingOpenLink) !void {
            self.deinit();
        }

        fn ready(context: *anyopaque, result: anyerror!?languages.LinksList) void {
            const self: *PendingOpenLink = @ptrCast(@alignCast(context));
            if (self.finished) return;
            if (self.requesting) {
                self.synchronous_result = result;
                return;
            }
            self.request = null;
            const list = result catch {
                self.requestNext();
                return;
            };
            if (list) |links| {
                if (self.open(links)) return;
            }
            self.requestNext();
        }

        fn requestNext(self: *PendingOpenLink) void {
            while (self.next_index < self.providers.len) {
                const provider = self.providers[self.next_index];
                self.next_index += 1;
                self.active_provider = provider;
                if (provider.request_links) |request| {
                    self.requesting = true;
                    self.request = request(
                        provider.context,
                        self.arena.allocator(),
                        self.editor.model.interface(),
                        .{ .context = self, .complete = ready },
                    ) catch null;
                    self.requesting = false;
                    if (self.synchronous_result) |completion| {
                        self.request = null;
                        self.synchronous_result = null;
                        if (completion catch null) |links| if (self.open(links)) return;
                        continue;
                    }
                    if (self.request == null) continue;
                    return;
                }
                const result = provider.provide_links(
                    provider.context,
                    self.arena.allocator(),
                    self.editor.model.interface(),
                    .None,
                ) catch continue;
                if (result) |links| {
                    if (self.open(links)) return;
                }
            }
            self.finish();
        }

        fn open(self: *PendingOpenLink, list: languages.LinksList) bool {
            self.disposeActiveList();
            self.active_list = list;
            self.resolving_target_index = 0;
            return self.processActiveList();
        }

        fn processActiveList(self: *PendingOpenLink) bool {
            const list = self.active_list orelse return false;
            const arena = self.arena.allocator();
            while (self.resolving_target_index < self.targets.len) {
                const target = &self.targets[self.resolving_target_index];
                self.resolving_target_index += 1;
                if (target.url != null) continue;
                for (list.links) |link| {
                    if (!link.range.containsPosition(&target.position)) continue;
                    var resolved = link;
                    if (resolved.url == null) {
                        if (self.active_provider.?.request_resolve_link) |request_resolve| {
                            self.resolving_sync = true;
                            self.request = request_resolve(
                                self.active_provider.?.context,
                                arena,
                                link,
                                .{ .context = self, .complete = resolveReady },
                            ) catch null;
                            self.resolving_sync = false;
                            if (self.synchronous_resolve) |completion| {
                                self.request = null;
                                self.synchronous_resolve = null;
                                resolved = (completion catch null) orelse continue;
                            } else if (self.request != null) {
                                // Suspend until async resolution completes;
                                // keep `active_list` alive so its cache stays valid.
                                return true;
                            } else {
                                continue;
                            }
                        } else {
                            const resolve = self.active_provider.?.resolve_link orelse continue;
                            resolved = (resolve(self.active_provider.?.context, arena, link, .None) catch null) orelse continue;
                        }
                    }
                    self.applyResolvedTarget(target, list, resolved);
                    break;
                }
            }
            self.disposeActiveList();
            var complete = true;
            for (self.targets) |target| {
                if (target.url == null) {
                    complete = false;
                    break;
                }
            }
            if (complete) self.finish();
            return complete;
        }

        fn applyResolvedTarget(self: *PendingOpenLink, target: *Target, list: languages.LinksList, resolved: languages.ILink) void {
            const arena = self.arena.allocator();
            const url = resolved.url orelse return;
            target.url = arena.dupe(u8, url) catch null;
            if (list.open_to_side) |column| target.open_to_side = column.beside(column.context, url);
        }

        fn resolveReady(context: *anyopaque, result: anyerror!?languages.ILink) void {
            const self: *PendingOpenLink = @ptrCast(@alignCast(context));
            if (self.finished) return;
            if (self.resolving_sync) {
                self.synchronous_resolve = result;
                return;
            }
            self.request = null;
            if (self.active_list) |list| {
                if (result catch null) |resolved| {
                    if (self.resolving_target_index > 0) {
                        self.applyResolvedTarget(&self.targets[self.resolving_target_index - 1], list, resolved);
                    }
                }
            }
            if (!self.processActiveList()) self.requestNext();
        }

        fn disposeActiveList(self: *PendingOpenLink) void {
            if (self.active_list) |list| {
                if (list.disposable) |disposable| disposable.dispose();
                self.active_list = null;
            }
        }

        fn finish(self: *PendingOpenLink) void {
            // An opener can replace the model or dispose the source editor.
            self.detach();
            defer self.destroy();
            var found = false;
            for (self.targets) |target| {
                const url = target.url orelse continue;
                found = true;
                self.service.openUrl(url, .{ .allow_commands = true, .open_to_side = target.open_to_side }) catch |err| std.log.scoped(.links).warn("Cannot open link: {s}", .{@errorName(err)});
            }
            if (!found) self.editor.setMessage("No link at cursor", .{});
        }

        fn detach(self: *PendingOpenLink) void {
            self.finished = true;
            self.controller.pending = null;
            if (self.registry_listener) |id| self.features.link_provider.on_did_change.unlisten(id);
            if (self.language_listener) |id| self.editor.model.removeDidChangeLanguageListener(id);
            if (self.request) |request| request.dispose();
            self.disposeActiveList();
        }

        fn deinit(self: *PendingOpenLink) void {
            self.detach();
            self.destroy();
        }

        fn destroy(self: *PendingOpenLink) void {
            const allocator = self.allocator;
            self.arena.deinit();
            allocator.destroy(self);
        }
    };
};
