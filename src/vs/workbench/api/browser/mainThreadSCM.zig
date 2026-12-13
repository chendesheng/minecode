// Port of source-control registration, provider/group/resource updates and
// input/focus events in src/vs/workbench/api/browser/mainThreadSCM.ts.
// Each source control handle owns its registration and its input subscription.
const std = @import("std");
const ext_host_proxy = @import("../common/extHostProxy.zig");
const scm = @import("../../contrib/scm/common/scm.zig");
const rpc = @import("../../services/extensions/common/rpcProtocol.zig");
const std_uri = @import("../../../base/common/stdUri.zig");
const event = @import("../../../base/common/event.zig");
const observableModule = @import("../../../base/common/observableInternal/observables/observableValue.zig");
const observableDebug = @import("../../../base/common/observableInternal/debugName.zig");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const history_api = @import("../../contrib/scm/common/history.zig");
const quick = @import("mainThreadQuickDiff.zig");
const QuickProvider = quick.MainThreadQuickDiff.Provider;
const Subscription = event.SignalSubscription;

pub const MainThreadSCM = struct {
    allocator: Allocator,
    service: scm.ISCMService,
    view_service: scm.ISCMViewService,
    host: Host,
    quick_diff: ?@import("../../contrib/scm/common/quickDiff.zig").IQuickDiffService = null,
    proxy: ?quick.HostProxy = null,
    providers: std.AutoHashMapUnmanaged(i64, *Provider) = .empty,
    removed_listener: ?usize = null,
    focus_listener: ?usize = null,

    pub const Host = struct {
        context: *anyopaque,
        execute: ?*const fn (*anyopaque, []const u8, []const Value) anyerror!void = null,
        refresh: ?*const fn (*anyopaque) void = null,
        notify: *const fn (*anyopaque, []const u8, []const rpc.Arg) anyerror!void,
    };

    pub fn attach(self: *MainThreadSCM) !void {
        self.removed_listener = try self.service.on_did_remove_repository.listen(self, repositoryRemoved);
        errdefer self.service.on_did_remove_repository.unlisten(self.removed_listener.?);
        self.focus_listener = try self.view_service.on_did_focus_repository.listen(self, repositoryFocused);
    }

    pub fn deinit(self: *MainThreadSCM) void {
        if (self.removed_listener) |listener| self.service.on_did_remove_repository.unlisten(listener);
        if (self.focus_listener) |listener| self.view_service.on_did_focus_repository.unlisten(listener);
        var it = self.providers.valueIterator();
        while (it.next()) |provider| provider.*.destroy();
        self.providers.deinit(self.allocator);
    }

    fn repositoryRemoved(repository: *scm.ISCMRepository, self: *MainThreadSCM) !void {
        var it = self.providers.valueIterator();
        while (it.next()) |p| {
            if (p.*.repository == repository) p.*.unbind();
        }
    }

    fn repositoryFocused(repository: ?*scm.ISCMRepository, self: *MainThreadSCM) !void {
        const selected = repository orelse return;
        var it = self.providers.valueIterator();
        while (it.next()) |p| {
            if (p.*.repository == selected) try self.host.notify(self.host.context, "$setSelectedSourceControl", &.{integer(p.*.handle)});
        }
    }

    pub fn setGitProjection(self: *MainThreadSCM, iface: *scm.ISCMProvider, value: ?@import("mainThreadGitExtensionService.zig").Projection) void {
        var it = self.providers.valueIterator();
        while (it.next()) |entry| {
            const provider = entry.*;
            if (provider.interface() != iface) continue;
            iface.fresh_repository = if (value) |v| v.fresh else false;
            const first = provider.projection == null;
            provider.projection = value;
            if (first) provider.publishHistory("$onDidChangeHistoryProviderCurrentHistoryItemRefs") catch {};
            provider.updateHistoryProvider();
            provider.change.fire({}) catch {};
            return;
        }
    }

    fn register(self: *MainThreadSCM, args: []const rpc.Arg) !void {
        const handle = intArg(args, 0) orelse return error.InvalidArguments;
        if (self.providers.fetchRemove(handle)) |old| old.value.destroy();
        const id = str(arg(args, 2)) orelse return error.InvalidArguments;
        const label = str(arg(args, 3)) orelse return error.InvalidArguments;
        const provider = try Provider.create(self, handle, id, label, arg(args, 4), boolValue(arg(args, 6)) orelse false);
        errdefer provider.destroy();
        if (intArg(args, 1)) |parent| provider.iface.parent_id = try std.fmt.allocPrint(provider.arena.allocator(), "scm{d}", .{parent});
        try self.providers.put(self.allocator, handle, provider);
        errdefer _ = self.providers.remove(handle);
        try provider.bind();
    }

    pub fn invoke(self: *MainThreadSCM, method: []const u8, args: []const rpc.Arg, arena: Allocator) !rpc.HandlerReply {
        if (eq(method, "$registerSourceControl")) {
            try self.register(args);
            return .empty;
        }
        const handle = intArg(args, 0) orelse return error.InvalidArguments;
        if (eq(method, "$unregisterSourceControl")) {
            if (self.providers.fetchRemove(handle)) |entry| entry.value.destroy();
            return .empty;
        }
        const provider = self.providers.get(handle) orelse return .empty;
        if (eq(method, "$updateSourceControl")) {
            try provider.update(arg(args, 1));
        } else if (eq(method, "$registerGroups")) {
            const groups = arg(args, 1);
            if (groups != .array) return error.InvalidArguments;
            for (groups.array.items) |dto| try provider.registerGroup(dto);
            try provider.spliceGroups(arg(args, 2));
        } else if (eq(method, "$spliceResourceStates")) {
            try provider.spliceGroups(arg(args, 1));
        } else if (eq(method, "$updateGroup") or eq(method, "$updateGroupLabel") or eq(method, "$unregisterGroup")) {
            const group_handle = intArg(args, 1) orelse return error.InvalidArguments;
            if (eq(method, "$unregisterGroup")) {
                try provider.unregisterGroup(group_handle);
            } else if (provider.groups.get(group_handle)) |group| {
                if (eq(method, "$updateGroup")) try group.update(arg(args, 2)) else try group.setLabel(str(arg(args, 2)) orelse return error.InvalidArguments);
            }
        } else if (eq(method, "$setInputBoxValue") or eq(method, "$setInputBoxPlaceholder") or eq(method, "$setInputBoxEnablement") or eq(method, "$setInputBoxVisibility")) {
            if (provider.repository) |repo| {
                provider.updating_input = true;
                defer provider.updating_input = false;
                if (eq(method, "$setInputBoxValue")) repo.input.setValue(str(arg(args, 1)) orelse return error.InvalidArguments, false) else if (eq(method, "$setInputBoxPlaceholder")) repo.input.setPlaceholder(str(arg(args, 1)) orelse return error.InvalidArguments) else if (eq(method, "$setInputBoxEnablement")) repo.input.setEnabled(boolValue(arg(args, 1)) orelse return error.InvalidArguments) else repo.input.setVisible(boolValue(arg(args, 1)) orelse return error.InvalidArguments);
                try provider.rememberInput();
            }
        } else if (eq(method, "$onDidChangeHistoryProviderCurrentHistoryItemRefs") or eq(method, "$onDidChangeHistoryProviderHistoryItemRefs")) {
            try provider.historyChanged(method, args[1..]);
        } else return ext_host_proxy.unsupportedActorReply(@backingInt(@import("../common/extHost.protocol.zig").MainContext.MainThreadSCM), method, arena);
        return .empty;
    }
};

const Provider = struct {
    owner: *MainThreadSCM,
    handle: i64,
    arena: std.heap.ArenaAllocator,
    metadata: std.heap.ArenaAllocator,
    button_arena: std.heap.ArenaAllocator,
    action_button: *observableModule.ObservableValue(?*const scm.ActionButton, void),
    history: std.heap.ArenaAllocator,
    history_refs: Value = .null,
    projection: ?@import("mainThreadGitExtensionService.zig").Projection = null,
    quick_providers: [2]?*QuickProvider = @splat(null),
    features: Value = .null,
    iface: scm.ISCMProvider,
    groups: std.AutoArrayHashMapUnmanaged(i64, *Group) = .empty,
    group_interfaces: std.ArrayList(*scm.ISCMResourceGroup) = .empty,
    change: event.Emitter(void),
    groups_change: event.Emitter(void),
    resources_change: event.Emitter(void),
    repository: ?*scm.ISCMRepository = null,
    input_listener: ?Subscription = null,
    input_value: ?[]u8 = null,
    updating_input: bool = false,
    count_observable: *observableModule.ObservableValue(?usize, void),
    active_repository_name_observable: *observableModule.ObservableValue(?[]const u8, void),
    context_value_observable: *observableModule.ObservableValue(?[]const u8, void),
    status_bar_commands_observable: *observableModule.ObservableValue([]const scm.Command, void),
    history_provider_observable: *observableModule.ObservableValue(?*@import("../../contrib/scm/common/history.zig").ISCMHistoryProvider, void),

    fn create(owner: *MainThreadSCM, handle: i64, id: []const u8, label: []const u8, uri: Value, hidden: bool) !*Provider {
        const a = owner.allocator;
        const self = try a.create(Provider);
        errdefer a.destroy(self);
        var storage = std.heap.ArenaAllocator.init(a);
        errdefer storage.deinit();
        const s = storage.allocator();
        const root: ?[]const u8 = if (uri == .object) try resourcePath(s, uri) else null;
        const owned_label = try s.dupe(u8, label);
        const provider_id = try s.dupe(u8, id);
        const repository_id = try std.fmt.allocPrint(s, "scm{d}", .{handle});
        self.* = .{
            .owner = owner,
            .handle = handle,
            .arena = storage,
            .metadata = .init(a),
            .button_arena = .init(a),
            .action_button = try observableModule.observableValue(?*const scm.ActionButton, void, a, "MainThreadSCM.actionButton", null, null),
            .history = .init(a),
            .change = .init(a),
            .groups_change = .init(a),
            .resources_change = .init(a),
            .iface = undefined,
            .count_observable = undefined,
            .active_repository_name_observable = undefined,
            .context_value_observable = undefined,
            .status_bar_commands_observable = undefined,
            .history_provider_observable = undefined,
        };
        errdefer self.action_button.destroy();
        self.count_observable = try observableModule.ObservableValue(?usize, void).init(a, observableDebug.DebugNameData.init(null, "MainThreadSCM.count", null), null, optionalCountEquals, null);
        errdefer self.count_observable.destroy();
        self.active_repository_name_observable = try observableModule.ObservableValue(?[]const u8, void).init(a, observableDebug.DebugNameData.init(null, "MainThreadSCM.activeRepositoryName", null), null, optionalStringEquals, null);
        errdefer self.active_repository_name_observable.destroy();
        self.active_repository_name_observable.dispose_value = disposeOptionalString;
        self.context_value_observable = try observableModule.ObservableValue(?[]const u8, void).init(a, observableDebug.DebugNameData.init(null, "MainThreadSCM.contextValue", null), null, optionalStringEquals, null);
        errdefer self.context_value_observable.destroy();
        self.context_value_observable.dispose_value = disposeOptionalString;
        self.status_bar_commands_observable = try observableModule.ObservableValue([]const scm.Command, void).init(a, observableDebug.DebugNameData.init(null, "MainThreadSCM.statusBarCommands", null), &.{}, commandsEqual, null);
        errdefer self.status_bar_commands_observable.destroy();

        self.history_provider_observable = try observableModule.ObservableValue(?*@import("../../contrib/scm/common/history.zig").ISCMHistoryProvider, void).init(a, observableDebug.DebugNameData.init(null, "MainThreadSCM.historyProvider", null), null, historyProviderEquals, null);
        errdefer self.history_provider_observable.destroy();
        self.iface = .{
            .context = self,
            .id = repository_id,
            .label = owned_label,
            .name = if (root) |path| std.fs.path.basename(path) else owned_label,
            .provider_id = provider_id,
            .root_path = root,
            .is_hidden = hidden,
            .count = self.count_observable.observable(),
            .active_repository_name = self.active_repository_name_observable.observable(),
            .context_value = self.context_value_observable.observable(),
            .status_bar_commands = self.status_bar_commands_observable.observable(),
            .history_provider = self.history_provider_observable.observable(),
            .action_button = self.action_button.observable(),
            .execute_command = executeCommand,
            .refresh_fn = if (eq(id, "git")) refresh else null,
            .groups_fn = getGroups,
            .on_did_change = &self.change,
            .on_did_change_resource_groups = &self.groups_change,
            .on_did_change_resources = &self.resources_change,
        };
        return self;
    }

    pub fn interface(self: *Provider) *scm.ISCMProvider {
        return &self.iface;
    }

    fn bind(self: *Provider) !void {
        const repository = try self.owner.service.registerSCMProvider(self.interface());
        self.repository = repository;
        try self.rememberInput();
        self.input_listener = try repository.input.on_did_change.listenSignal(self, inputChanged);
        if (self.owner.view_service.focusedRepository() == repository) try self.owner.host.notify(self.owner.host.context, "$setSelectedSourceControl", &.{integer(self.handle)});
        if (repository.input.value().len > 0) try self.sendInput(repository.input.value());
    }

    fn unbind(self: *Provider) void {
        if (self.input_listener) |listener| listener.dispose();
        self.input_listener = null;
        self.repository = null;
    }

    fn destroy(self: *Provider) void {
        const a = self.owner.allocator;
        const repository = self.repository;
        self.unbind();
        if (repository) |repo| repo.dispose();
        for (self.quick_providers) |provider| if (provider) |q| q.destroy();
        if (self.input_value) |value| a.free(value);
        for (self.groups.values()) |group| group.destroy();
        self.groups.deinit(a);
        self.group_interfaces.deinit(a);
        self.change.deinit();
        self.groups_change.deinit();
        self.resources_change.deinit();
        self.history_provider_observable.destroy();
        self.status_bar_commands_observable.destroy();
        self.context_value_observable.destroy();
        self.active_repository_name_observable.destroy();
        self.count_observable.destroy();
        self.history.deinit();
        self.action_button.destroy();
        self.button_arena.deinit();
        self.metadata.deinit();
        self.arena.deinit();
        a.destroy(self);
    }

    fn rememberInput(self: *Provider) !void {
        const repo = self.repository orelse return;
        const copy = try self.owner.allocator.dupe(u8, repo.input.value());
        if (self.input_value) |value| self.owner.allocator.free(value);
        self.input_value = copy;
    }

    fn inputChanged(self: *Provider) !void {
        if (self.updating_input) return;
        const repo = self.repository orelse return;
        const value = repo.input.value();
        if (self.input_value) |prior| if (eq(prior, value)) return;
        try self.rememberInput();
        try self.sendInput(value);
    }

    fn sendInput(self: *Provider, value: []const u8) !void {
        try self.owner.host.notify(self.owner.host.context, "$onInputBoxValueChange", &.{ integer(self.handle), .{ .json = .{ .string = value } } });
    }

    fn executeCommand(context: *anyopaque, cmd: scm.Command) !void {
        const self: *Provider = @ptrCast(@alignCast(context));
        const host = self.owner.host;
        const execute = host.execute orelse return error.CommandNotFound;
        const args = cmd.arguments orelse .null;
        try execute(host.context, cmd.id, if (args == .array) args.array.items else &.{});
    }

    fn setActionButton(self: *Provider, value: Value) !void {
        var arena = std.heap.ArenaAllocator.init(self.owner.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const next = try copyValue(a, value);
        const descriptor = if (command(field(next, "command"))) |cmd| blk: {
            const groups = field(next, "secondaryCommands");
            var secondary: std.ArrayList([]const scm.Command) = .empty;
            if (groups == .array) for (groups.array.items) |group| {
                if (group != .array) continue;
                var commands: std.ArrayList(scm.Command) = .empty;
                for (group.array.items) |dto| {
                    if (command(dto)) |entry| try commands.append(a, entry);
                }
                if (commands.items.len != 0) try secondary.append(a, commands.items);
            };
            const button = try a.create(scm.ActionButton);
            button.* = .{ .command = cmd, .enabled = boolValue(field(next, "enabled")) orelse true, .secondary = secondary.items };
            break :blk button;
        } else null;
        std.mem.swap(std.heap.ArenaAllocator, &self.button_arena, &arena);
        self.action_button.set(descriptor, null, null);
    }

    fn refresh(context: *anyopaque) void {
        const self: *Provider = @ptrCast(@alignCast(context));
        if (self.owner.host.refresh) |run| run(self.owner.host.context);
    }

    fn getGroups(context: *anyopaque) []const *scm.ISCMResourceGroup {
        const self: *Provider = @ptrCast(@alignCast(context));
        return self.group_interfaces.items;
    }

    fn update(self: *Provider, patch: Value) !void {
        if (patch != .object) return error.InvalidArguments;
        var storage = std.heap.ArenaAllocator.init(self.owner.allocator);
        defer storage.deinit();
        const a = storage.allocator();
        var merged: std.json.ObjectMap = .empty;
        if (self.features == .object) for (self.features.object.keys(), self.features.object.values()) |key, value| try merged.put(a, try a.dupe(u8, key), try copyValue(a, value));
        for (patch.object.keys(), patch.object.values()) |key, value| try merged.put(a, try a.dupe(u8, key), try copyValue(a, value));
        const next: Value = .{ .object = merged };
        const commands = field(next, "statusBarCommands");
        var status_commands: std.ArrayList(scm.Command) = .empty;
        if (commands == .array) for (commands.array.items) |dto| {
            if (command(dto)) |entry| try status_commands.append(a, entry);
        };
        std.mem.swap(std.heap.ArenaAllocator, &self.metadata, &storage);
        self.features = next;
        self.iface.accept_input_command = command(field(next, "acceptInputCommand"));
        self.status_bar_commands_observable.set(status_commands.items, null, null);
        if (patch.object.get("actionButton")) |button| try self.setActionButton(button);
        self.count_observable.set(if (integerValue(field(next, "count"))) |value| std.math.cast(usize, value) else null, null, null);
        try setOwnedString(self.owner.allocator, self.context_value_observable, str(field(next, "contextValue")));
        try setOwnedString(self.owner.allocator, self.active_repository_name_observable, str(field(next, "activeRepositoryName")));
        if (patch.object.contains("hasHistoryProvider")) self.updateHistoryProvider();
        if (self.owner.quick_diff) |service| {
            inline for (.{ "hasQuickDiffProvider", "hasSecondaryQuickDiffProvider" }, .{ "quickDiffLabel", "secondaryQuickDiffLabel" }, 0..) |flag, label, index| {
                if (boolValue(field(patch, flag))) |enabled| {
                    const slot = &self.quick_providers[index];
                    if (enabled and slot.* == null) {
                        slot.* = try QuickProvider.registerSCM(self.owner.allocator, self.owner.proxy.?, service, self.handle, if (index == 0) .primary else .secondary, self.iface.provider_id, str(field(patch, label)) orelse self.iface.label, self.iface.root_path);
                    } else if (!enabled) {
                        if (slot.*) |p| p.destroy();
                        slot.* = null;
                    }
                }
            }
        }
        self.change.fire({}) catch {};
    }

    fn historyChanged(self: *Provider, method: []const u8, args: []const rpc.Arg) !void {
        var storage = std.heap.ArenaAllocator.init(self.owner.allocator);
        defer storage.deinit();
        const a = storage.allocator();
        var data: std.json.ObjectMap = .empty;
        if (self.history_refs == .object) for (self.history_refs.object.keys(), self.history_refs.object.values()) |key, value| try data.put(a, try a.dupe(u8, key), try copyValue(a, value));
        var entries = std.json.Array.init(a);
        for (args) |entry| try entries.append(try copyValue(a, entry.jsonValue() orelse .null));
        try data.put(a, try a.dupe(u8, method), .{ .array = entries });
        std.mem.swap(std.heap.ArenaAllocator, &self.history, &storage);
        self.history_refs = .{ .object = data };
        try self.publishHistory(method);
    }

    fn updateHistoryProvider(self: *Provider) void {
        const enabled = boolValue(field(self.features, "hasHistoryProvider")) orelse false;
        const projection = self.projection;
        self.history_provider_observable.set(if (enabled and projection != null) projection.?.history else null, null, null);
    }

    fn historyRef(value: Value) ?history_api.ISCMHistoryItemRef {
        return .{
            .id = str(field(value, "id")) orelse return null,
            .name = str(field(value, "name")) orelse return null,
            .revision = str(field(value, "revision")),
            .category = str(field(value, "category")),
            .description = str(field(value, "description")),
            .color = str(field(field(value, "color"), "id")),
        };
    }

    fn refs(a: Allocator, value: Value) ![]const history_api.ISCMHistoryItemRef {
        if (value != .array) return &.{};
        const result = try a.alloc(history_api.ISCMHistoryItemRef, value.array.items.len);
        for (value.array.items, result) |entry, *item| item.* = historyRef(entry) orelse return error.InvalidArguments;
        return result;
    }

    fn publishHistory(self: *Provider, method: []const u8) !void {
        const projection = self.projection orelse return;
        const provider = projection.history orelse return;
        const args = field(self.history_refs, method);
        if (args != .array or args.array.items.len == 0) return;
        if (eq(method, "$onDidChangeHistoryProviderCurrentHistoryItemRefs")) {
            var current: [3]?history_api.ISCMHistoryItemRef = @splat(null);
            for (args.array.items[0..@min(3, args.array.items.len)], 0..) |value, i| current[i] = historyRef(value);
            try projection.current_refs(provider.context, current);
        } else {
            const change = args.array.items[0];
            var scratch = std.heap.ArenaAllocator.init(self.owner.allocator);
            defer scratch.deinit();
            const a = scratch.allocator();
            try projection.ref_changes(provider.context, .{
                .added = try refs(a, field(change, "added")),
                .modified = try refs(a, field(change, "modified")),
                .removed = try refs(a, field(change, "removed")),
                .silent = boolValue(field(change, "silent")) orelse false,
            });
        }
    }

    fn registerGroup(self: *Provider, dto: Value) !void {
        if (dto != .array or dto.array.items.len < 5) return error.InvalidArguments;
        const items = dto.array.items;
        const handle = integerValue(items[0]) orelse return error.InvalidArguments;
        if (self.groups.contains(handle)) return;
        const group = try Group.create(self, handle, str(items[1]) orelse return error.InvalidArguments, str(items[2]) orelse return error.InvalidArguments, items[3], boolValue(items[4]) orelse false);
        errdefer group.destroy();
        try self.groups.ensureUnusedCapacity(self.owner.allocator, 1);
        try self.group_interfaces.ensureUnusedCapacity(self.owner.allocator, 1);
        self.groups.putAssumeCapacity(handle, group);
        self.group_interfaces.appendAssumeCapacity(group.interface());
        self.groups_change.fire({}) catch {};
    }

    fn unregisterGroup(self: *Provider, handle: i64) !void {
        const entry = self.groups.fetchOrderedRemove(handle) orelse return;
        const group = entry.value;
        if (std.mem.indexOfScalar(*scm.ISCMResourceGroup, self.group_interfaces.items, group.interface())) |index| _ = self.group_interfaces.orderedRemove(index);
        self.groups_change.fire({}) catch {};
        self.resources_change.fire({}) catch {};
        group.destroy();
    }

    fn spliceGroups(self: *Provider, value: Value) !void {
        if (value == .null) return;
        if (value != .array) return error.InvalidArguments;
        for (value.array.items) |group_splice| {
            if (group_splice != .array or group_splice.array.items.len != 2) return error.InvalidArguments;
            const handle = integerValue(group_splice.array.items[0]) orelse return error.InvalidArguments;
            const group = self.groups.get(handle) orelse continue;
            const splices = group_splice.array.items[1];
            if (splices != .array) return error.InvalidArguments;
            var index = splices.array.items.len;
            while (index > 0) {
                index -= 1;
                try group.splice(splices.array.items[index]);
            }
        }
        self.resources_change.fire({}) catch {};
    }
};

const Group = struct {
    provider: *Provider,
    handle: i64,
    id: []u8,
    label: []u8,
    context_value: ?[]u8 = null,
    iface: scm.ISCMResourceGroup,
    resources: std.ArrayList(*Resource) = .empty,
    resource_interfaces: std.ArrayList(scm.ISCMResource) = .empty,
    changed: event.Emitter(void),
    resources_changed: event.Emitter(void),

    fn create(provider: *Provider, handle: i64, id: []const u8, label: []const u8, features: Value, multi_diff: bool) !*Group {
        const a = provider.owner.allocator;
        const self = try a.create(Group);
        errdefer a.destroy(self);
        const owned_id = try a.dupe(u8, id);
        errdefer a.free(owned_id);
        const owned_label = try a.dupe(u8, label);
        errdefer a.free(owned_label);
        self.* = .{ .provider = provider, .handle = handle, .id = owned_id, .label = owned_label, .changed = .init(a), .resources_changed = .init(a), .iface = .{
            .context = self,
            .id = owned_id,
            .label = owned_label,
            .provider = &provider.iface,
            .multi_diff_editor_enable_view_changes = multi_diff,
            .resources_fn = getResources,
            .on_did_change_resources = &self.resources_changed,
            .on_did_change = &self.changed,
        } };
        errdefer {
            self.changed.deinit();
            self.resources_changed.deinit();
        }
        try self.update(features);
        return self;
    }
    pub fn interface(self: *Group) *scm.ISCMResourceGroup {
        return &self.iface;
    }

    fn destroy(self: *Group) void {
        const a = self.provider.owner.allocator;
        for (self.resources.items) |item| item.destroy();
        self.resources.deinit(a);
        self.resource_interfaces.deinit(a);
        self.changed.deinit();
        self.resources_changed.deinit();
        a.free(self.id);
        a.free(self.label);
        if (self.context_value) |value| a.free(value);
        a.destroy(self);
    }
    fn setLabel(self: *Group, label: []const u8) !void {
        const a = self.provider.owner.allocator;
        const copy = try a.dupe(u8, label);
        a.free(self.label);
        self.label = copy;
        self.iface.label = copy;
        self.changed.fire({}) catch {};
    }
    fn update(self: *Group, patch: Value) !void {
        const a = self.provider.owner.allocator;
        if (patch == .object) {
            if (patch.object.get("hideWhenEmpty")) |value| self.iface.hide_when_empty = boolValue(value) orelse false;
            if (patch.object.get("contextValue")) |value| {
                const copy = if (str(value)) |text| try a.dupe(u8, text) else null;
                if (self.context_value) |prior| a.free(prior);
                self.context_value = copy;
                self.iface.context_value = copy;
            }
        }
        self.changed.fire({}) catch {};
    }
    fn getResources(context: *anyopaque) []const scm.ISCMResource {
        const self: *Group = @ptrCast(@alignCast(context));
        return self.resource_interfaces.items;
    }
    fn splice(self: *Group, dto: Value) !void {
        if (dto != .array or dto.array.items.len != 3) return error.InvalidArguments;
        const args = dto.array.items;
        const start = std.math.cast(usize, integerValue(args[0]) orelse return error.InvalidArguments) orelse return error.InvalidArguments;
        const count = std.math.cast(usize, integerValue(args[1]) orelse return error.InvalidArguments) orelse return error.InvalidArguments;
        if (args[2] != .array or start > self.resources.items.len or count > self.resources.items.len - start) return error.InvalidArguments;
        const a = self.provider.owner.allocator;
        const added = try a.alloc(*Resource, args[2].array.items.len);
        defer a.free(added);
        var ready: usize = 0;
        errdefer for (added[0..ready]) |item| item.destroy();
        for (args[2].array.items, added) |raw, *slot| {
            slot.* = try Resource.create(self, raw);
            ready += 1;
        }
        const old = try a.dupe(*Resource, self.resources.items[start..][0..count]);
        defer a.free(old);
        try self.resources.ensureTotalCapacity(a, self.resources.items.len - count + added.len);
        try self.resource_interfaces.ensureTotalCapacity(a, self.resources.items.len - count + added.len);
        self.resources.replaceRangeAssumeCapacity(start, count, added);
        self.resource_interfaces.items.len = self.resources.items.len;
        for (self.resources.items, self.resource_interfaces.items) |item, *iface| iface.* = item.interface();
        self.resources_changed.fire({}) catch {};
        for (old) |item| item.destroy();
    }
};

const Resource = struct {
    group: *Group,
    handle: i64,
    arena: std.heap.ArenaAllocator,
    iface: scm.ISCMResource,
    fn create(group: *Group, raw: Value) !*Resource {
        if (raw != .array or raw.array.items.len < 8) return error.InvalidArguments;
        const args = raw.array.items;
        const a = group.provider.owner.allocator;
        const self = try a.create(Resource);
        errdefer a.destroy(self);
        var storage = std.heap.ArenaAllocator.init(a);
        errdefer storage.deinit();
        const s = storage.allocator();
        const copied = try copyValue(s, raw);
        const dto = copied.array.items;
        // Finish all allocations through the local arena before transferring
        // its state into the Resource. Large URI strings may grow its block
        // list, so copying the arena before these calls loses that storage.
        const source_path = try resourcePath(s, dto[1]);
        const original_uri = if (dto.len > 8 and dto[8] == .object) try std_uri.encodedResourceFromJson(s, dto[8]) else null;
        const modified_uri = if (dto.len > 9 and dto[9] == .object) try std_uri.encodedResourceFromJson(s, dto[9]) else null;
        self.* = .{ .group = group, .handle = integerValue(args[0]) orelse return error.InvalidArguments, .arena = storage, .iface = .{
            .context = self,
            .resource_group = group.interface(),
            .source_path = source_path,
            .decorations = .{ .tooltip = str(dto[3]), .strike_through = boolValue(dto[4]) orelse false, .faded = boolValue(dto[5]) orelse false },
            .context_value = str(dto[6]),
            .command = command(dto[7]),
            .multi_diff_original_uri = original_uri,
            .multi_diff_modified_uri = modified_uri,
            .execute_command_fn = executeCommand,
            .open_fn = open,
        } };
        return self;
    }
    pub fn interface(self: *Resource) scm.ISCMResource {
        return self.iface;
    }

    fn destroy(self: *Resource) void {
        const a = self.group.provider.owner.allocator;
        self.arena.deinit();
        a.destroy(self);
    }
    fn executeCommand(context: *anyopaque, id: []const u8) !void {
        const self: *Resource = @ptrCast(@alignCast(context));
        const provider = self.group.provider;
        const host = provider.owner.host;
        const execute = host.execute orelse return error.CommandNotFound;
        var arena = std.heap.ArenaAllocator.init(provider.owner.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        // MarshalledId.ScmResource, revived by ExtHostSCM's argument processor.
        var arg_object: std.json.ObjectMap = .empty;
        try arg_object.put(a, "$mid", .{ .integer = 3 });
        try arg_object.put(a, "sourceControlHandle", .{ .integer = provider.handle });
        try arg_object.put(a, "groupHandle", .{ .integer = self.group.handle });
        try arg_object.put(a, "handle", .{ .integer = self.handle });
        try execute(host.context, id, &.{.{ .object = arg_object }});
    }

    fn open(context: *anyopaque, preserve_focus: bool) !void {
        const self: *Resource = @ptrCast(@alignCast(context));
        const provider = self.group.provider;
        try provider.owner.host.notify(provider.owner.host.context, "$executeResourceCommand", &.{ integer(provider.handle), integer(self.group.handle), integer(self.handle), .{ .json = .{ .bool = preserve_focus } } });
    }
};
fn resourcePath(a: Allocator, dto: Value) ![]const u8 {
    const encoded = try std_uri.encodedResourceFromJson(a, dto);
    const uri = try std.Uri.parse(encoded);
    if (!eq(uri.scheme, "file")) return encoded;
    return std_uri.fsPath(uri, a);
}
fn copyValue(a: Allocator, value: Value) Allocator.Error!Value {
    return switch (value) {
        .string => |text| .{ .string = try a.dupe(u8, text) },
        .number_string => |text| .{ .number_string = try a.dupe(u8, text) },
        .array => |array| blk: {
            var next = std.json.Array.init(a);
            for (array.items) |entry| try next.append(try copyValue(a, entry));
            break :blk .{ .array = next };
        },
        .object => |object| blk: {
            var next: std.json.ObjectMap = .empty;
            for (object.keys(), object.values()) |key, entry| try next.put(a, try a.dupe(u8, key), try copyValue(a, entry));
            break :blk .{ .object = next };
        },
        else => value,
    };
}
fn optionalCountEquals(a: ?usize, b: ?usize) bool {
    return a == b;
}

fn optionalStringEquals(a: ?[]const u8, b: ?[]const u8) bool {
    if (a == null or b == null) return a == null and b == null;
    return eq(a.?, b.?);
}

fn setOwnedString(
    allocator: std.mem.Allocator,
    obs: *observableModule.ObservableValue(?[]const u8, void),
    value: ?[]const u8,
) !void {
    const copy = if (value) |text| try allocator.dupe(u8, text) else null;
    if (optionalStringEquals(obs.get(), copy)) {
        if (copy) |text| allocator.free(text);
        return;
    }
    obs.set(copy, null, null);
}

fn disposeOptionalString(_: ?*anyopaque, allocator: std.mem.Allocator, value: ?[]const u8) void {
    if (value) |text| allocator.free(text);
}

fn historyProviderEquals(
    a: ?*@import("../../contrib/scm/common/history.zig").ISCMHistoryProvider,
    b: ?*@import("../../contrib/scm/common/history.zig").ISCMHistoryProvider,
) bool {
    return a == b;
}

fn commandsEqual(a: []const scm.Command, b: []const scm.Command) bool {
    return a.ptr == b.ptr and a.len == b.len;
}

fn command(value: Value) ?scm.Command {
    return .{ .id = str(field(value, "id")) orelse return null, .title = str(field(value, "title")) orelse "", .tooltip = str(field(value, "tooltip")), .arguments = if (field(value, "arguments") != .null) field(value, "arguments") else null };
}
fn arg(args: []const rpc.Arg, index: usize) Value {
    return if (index < args.len) args[index].jsonValue() orelse .null else .null;
}
fn intArg(args: []const rpc.Arg, index: usize) ?i64 {
    return integerValue(arg(args, index));
}
fn integerValue(value: Value) ?i64 {
    return if (value == .integer) value.integer else null;
}
fn boolValue(value: Value) ?bool {
    return if (value == .bool) value.bool else null;
}
fn str(value: Value) ?[]const u8 {
    return if (value == .string) value.string else null;
}
fn field(value: Value, key: []const u8) Value {
    return if (value == .object) value.object.get(key) orelse .null else .null;
}
fn integer(value: i64) rpc.Arg {
    return .{ .json = .{ .integer = value } };
}
fn eq(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

test "MainThreadSCM: resource URI storage survives arena growth and is released" {
    const a = std.testing.allocator;
    var actor: MainThreadSCM = undefined;
    actor.allocator = a;
    var provider: Provider = undefined;
    provider.owner = &actor;
    var group: Group = undefined;
    group.provider = &provider;
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    const temp = scratch.allocator();
    const long_path = try temp.alloc(u8, 40_000);
    @memset(long_path, 'a');
    long_path[0] = '/';
    var uri: std.json.ObjectMap = .empty;
    try uri.put(temp, "scheme", .{ .string = "file" });
    try uri.put(temp, "path", .{ .string = long_path });
    const value: Value = .{ .object = uri };
    var raw = std.json.Array.init(temp);
    try raw.appendSlice(&.{ .{ .integer = 1 }, value, .null, .{ .string = "Modified" }, .{ .bool = false }, .{ .bool = false }, .null, .null, value, value });
    const resource = try Resource.create(&group, .{ .array = raw });
    defer resource.destroy();
    try std.testing.expect(resource.iface.source_path.len >= 39_999);
    try std.testing.expect(resource.iface.multi_diff_modified_uri.?.len > 40_000);
    try std.testing.expectEqualStrings(resource.iface.multi_diff_original_uri.?, resource.iface.multi_diff_modified_uri.?);
}

const TestView = struct {
    active: event.Emitter(?scm.ActiveRepository),
    focused: event.Emitter(?*scm.ISCMRepository),
    selection: ?*scm.ISCMRepository = null,
    fn focusedFn(context: *anyopaque) ?*scm.ISCMRepository {
        const self: *TestView = @ptrCast(@alignCast(context));
        return self.selection;
    }
    fn focusFn(context: *anyopaque, repository: *scm.ISCMRepository) void {
        const self: *TestView = @ptrCast(@alignCast(context));
        self.selection = repository;
        self.focused.fire(repository) catch {};
    }
    fn pinFn(_: *anyopaque, _: ?*scm.ISCMRepository) void {}
    fn interface(self: *@This()) scm.ISCMViewService {
        return .{ .context = self, .focused_repository_fn = focusedFn, .focus_fn = focusFn, .pin_active_repository_fn = pinFn, .on_did_change_active_repository = &self.active, .on_did_focus_repository = &self.focused };
    }
};

test "MainThreadSCM: each handle owns its repository even with equal roots and provider ids" {
    const a = std.testing.allocator;
    var service = @import("../../contrib/scm/common/scmService.zig").SCMService.init(a);
    defer service.deinit();
    var view: TestView = .{ .active = .init(a), .focused = .init(a) };
    defer view.active.deinit();
    defer view.focused.deinit();
    const Capture = struct {
        sent: bool = false,
        fn notify(context: *anyopaque, method: []const u8, args: []const rpc.Arg) !void {
            const self: *@This() = @ptrCast(@alignCast(context));
            if (eq(method, "$onInputBoxValueChange")) self.sent = eq(str(arg(args, 1)).?, "next");
        }
    };
    var capture: Capture = .{};
    var actor: MainThreadSCM = .{ .allocator = a, .service = service.interface(), .view_service = view.interface(), .host = .{ .context = &capture, .notify = Capture.notify } };
    defer actor.deinit();
    try actor.attach();
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    const temp = scratch.allocator();
    const root = try std.Io.Dir.cwd().realPathFileAlloc(std.testing.io, ".", temp);
    const dto = try std_uri.jsonComponents(temp, .{ .scheme = "file", .path = .{ .raw = root } });
    const args = [_]rpc.Arg{ integer(1), .{ .json = .null }, .{ .json = .{ .string = "git" } }, .{ .json = .{ .string = "Git" } }, .{ .json = dto } };
    _ = try actor.invoke("$registerSourceControl", &args, temp);
    const provider = actor.providers.get(1).?;
    view.interface().focus(provider.repository.?);
    provider.repository.?.input.setValue("draft", true);
    var second = args;
    second[0] = integer(2);
    _ = try actor.invoke("$registerSourceControl", &second, temp);
    const other = actor.providers.get(2).?.repository.?;
    try std.testing.expectEqual(@as(usize, 2), service.repositoryCount());
    try std.testing.expect(view.selection == provider.repository);
    try std.testing.expectEqualStrings("", other.input.value());
    other.input.setValue("next", true);
    try std.testing.expect(capture.sent);
    try std.testing.expectEqualStrings("draft", provider.repository.?.input.value());
    _ = try actor.invoke("$unregisterSourceControl", &.{integer(2)}, temp);
    try std.testing.expectEqual(@as(usize, 1), service.repositoryCount());
    try std.testing.expect(provider.repository.?.provider == provider.interface());
}

test "MainThreadSCM: provider lifecycle, groups, resource commands and input events" {
    const a = std.testing.allocator;
    var scm_service = @import("../../contrib/scm/common/scmService.zig").SCMService.init(a);
    defer scm_service.deinit();
    var view: TestView = .{ .active = .init(a), .focused = .init(a) };
    defer view.active.deinit();
    defer view.focused.deinit();
    const Capture = struct {
        input_changed: bool = false,
        opened: bool = false,
        fn notify(context: *anyopaque, method: []const u8, args: []const rpc.Arg) !void {
            const self: *@This() = @ptrCast(@alignCast(context));
            if (eq(method, "$onInputBoxValueChange")) {
                self.input_changed = eq(str(arg(args, 1)).?, "typed");
            } else if (eq(method, "$executeResourceCommand")) {
                self.opened = intArg(args, 0) == 1 and intArg(args, 1) == 2 and intArg(args, 2) == 3 and boolValue(arg(args, 3)).?;
            }
        }
    };
    var capture: Capture = .{};
    var actor: MainThreadSCM = .{ .allocator = a, .service = scm_service.interface(), .view_service = view.interface(), .host = .{ .context = &capture, .notify = Capture.notify } };
    defer actor.deinit();
    try actor.attach();
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    const temp = scratch.allocator();
    _ = try actor.invoke("$registerSourceControl", &.{ integer(1), .{ .json = .null }, .{ .json = .{ .string = "fixture" } }, .{ .json = .{ .string = "Fixture" } } }, temp);
    const repo = actor.providers.get(1).?.repository.?;
    try std.testing.expectEqual(@as(usize, 1), scm_service.repositoryCount());
    const features = try std.json.parseFromSliceLeaky(Value, temp,
        \\{"actionButton":{"command":{"id":"run","title":"Apply","arguments":["primary"]},"enabled":true,"secondaryCommands":[[{"id":"other","title":"Other"}]]},"statusBarCommands":[{"id":"delegate","arguments":["cached-id"]}]}
    , .{});
    _ = try actor.invoke("$updateSourceControl", &.{ integer(1), .{ .json = features } }, temp);
    const metadata = try std.json.parseFromSliceLeaky(Value, temp, "{\"count\":2}", .{});
    _ = try actor.invoke("$updateSourceControl", &.{ integer(1), .{ .json = metadata } }, temp);
    const button = repo.provider.action_button.?.get().?;
    try std.testing.expect(button.enabled);
    try std.testing.expectEqualStrings("other", button.secondary[0][0].id);
    try std.testing.expectEqualStrings("primary", button.command.arguments.?.array.items[0].string);
    try std.testing.expectEqualStrings("cached-id", repo.provider.status_bar_commands.?.get()[0].arguments.?.array.items[0].string);
    const groups = try std.json.parseFromSliceLeaky(Value, temp, "[[2,\"changes\",\"Changes\",{\"hideWhenEmpty\":true},false]]", .{});
    const splices = try std.json.parseFromSliceLeaky(Value, temp, "[[2,[[0,0,[[3,{\"scheme\":\"file\",\"path\":\"/probe.txt\"},[null,null],\"Modified\",false,false,\"changed\",null,null,null]]]]]]", .{});
    _ = try actor.invoke("$registerGroups", &.{ integer(1), .{ .json = groups }, .{ .json = splices } }, temp);
    const group = repo.provider.groups()[0];
    try std.testing.expectEqualStrings("Changes", group.label);
    try std.testing.expect(group.hide_when_empty);
    try std.testing.expectEqual(@as(usize, 1), group.resources().len);
    try group.resources()[0].open(true);
    try std.testing.expect(capture.opened);
    _ = try actor.invoke("$setInputBoxValue", &.{ integer(1), .{ .json = .{ .string = "from extension" } } }, temp);
    try std.testing.expectEqualStrings("from extension", repo.input.value());
    try std.testing.expect(!capture.input_changed);
    repo.input.setValue("typed", true);
    try std.testing.expect(capture.input_changed);
    _ = try actor.invoke("$unregisterSourceControl", &.{integer(1)}, temp);
    try std.testing.expectEqual(@as(usize, 0), scm_service.repositoryCount());
}
