// Port of `src/vs/workbench/api/browser/mainThreadQuickOpen.ts`.
// The terminal quick input service presents one owner at a time; RPC replies
// remain pending until that owner accepts, hides or is cancelled.
const std = @import("std");
const rpc = @import("../../services/extensions/common/rpcProtocol.zig");
const quick = @import("../../../platform/quickinput/common/quickInput.zig");
const cancellation = @import("../../../base/common/cancellation.zig");
const IDisposable = @import("../../../base/common/lifecycle.zig").IDisposable;
const Allocator = std.mem.Allocator;
const Value = std.json.Value;

pub const HostProxy = struct {
    context: *anyopaque,
    notify: *const fn (*anyopaque, []const u8, []const rpc.Arg) anyerror!void,
    request: *const fn (*anyopaque, []const u8, []const rpc.Arg, rpc.ReplyCallback) anyerror!IDisposable,
};

pub const MainThreadQuickOpen = struct {
    allocator: Allocator,
    service: quick.IQuickInputService,
    proxy: HostProxy,
    pending: std.ArrayList(*Session) = .empty,
    sessions: std.AutoHashMapUnmanaged(i64, *Session) = .empty,

    pub fn init(a: Allocator, service: quick.IQuickInputService, proxy: HostProxy) MainThreadQuickOpen {
        return .{ .allocator = a, .service = service, .proxy = proxy };
    }

    pub fn deinit(self: *MainThreadQuickOpen) void {
        while (self.pending.items.len > 0) {
            const session = self.pending.items[self.pending.items.len - 1];
            if (session.visible) self.service.hideSession(session) else session.finish();
        }
        self.pending.deinit(self.allocator);
        var iterator = self.sessions.valueIterator();
        while (iterator.next()) |session| {
            if (session.*.visible) self.service.hideSession(session.*);
            session.*.destroy();
        }
        self.sessions.deinit(self.allocator);
    }

    pub fn invoke(self: *MainThreadQuickOpen, method: []const u8, args: []const rpc.Arg, token: ?cancellation.CancellationToken) !rpc.HandlerReply {
        if (eq(method, "$show") or eq(method, "$input")) {
            if (token) |t| if (t.isCancellationRequested()) return .empty;
            const pick = eq(method, "$show");
            const session = try Session.create(self, if (pick) .pick else .input, if (pick) integer(arg(args, 0)) orelse return error.InvalidArguments else 0);
            errdefer session.destroy();
            session.token = token;
            session.options.free_input = !pick;
            session.options.busy = pick;
            const opts = arg(args, if (pick) 1 else 0);
            _ = try session.apply(opts);
            session.options.ignore_focus_out = boolean(field(opts, if (pick) "ignoreFocusLost" else "ignoreFocusOut")) orelse false;
            session.options.placeholder = try session.copyText(field(opts, "placeHolder"));
            if (pick) {
                session.options.can_select_many = boolean(field(opts, "canPickMany")) orelse false;
            } else {
                session.validate = boolean(arg(args, 1)) orelse false;
            }
            try self.pending.append(self.allocator, session);
            return .{ .deferred = .{ .context = session, .start = Session.start } };
        }
        if (eq(method, "$setItems") or eq(method, "$setError")) {
            const instance = integer(arg(args, 0)) orelse return error.InvalidArguments;
            for (self.pending.items) |session| {
                if (session.mode != .pick or session.id != instance or !session.options.busy) continue;
                if (eq(method, "$setError")) {
                    const message = try session.copyText(field(arg(args, 1), "message"));
                    session.result = .{ .err = .{ .name = "Error", .message = message } };
                    self.service.hideSession(session);
                } else {
                    const items = try session.parseItems(arg(args, 1), true);
                    session.options.items = items;
                    session.options.busy = false;
                    _ = try self.service.updateSession(session, .{ .items = items, .selected_ids = session.options.selected_ids, .busy = false });
                }
                break;
            }
            return .empty;
        }
        if (eq(method, "$createOrUpdate")) {
            const params = arg(args, 0);
            const id = integer(field(params, "id")) orelse return error.InvalidArguments;
            const session = self.sessions.get(id) orelse blk: {
                const kind = str(field(params, "type")) orelse return error.InvalidArguments;
                const created = try Session.create(self, .persistent, id);
                errdefer created.destroy();
                created.options.free_input = eq(kind, "inputBox");
                created.options.sort_by_label = true;
                try self.sessions.put(self.allocator, id, created);
                break :blk created;
            };
            const delta = try session.apply(params);
            if (session.visible) _ = try self.service.updateSession(session, delta);
            if (boolean(field(params, "visible"))) |visible| {
                if (visible and !session.visible) try session.show() else if (!visible and session.visible) self.service.hideSession(session);
            }
            return .empty;
        }
        if (eq(method, "$dispose")) {
            const id = integer(arg(args, 0)) orelse return error.InvalidArguments;
            if (self.sessions.fetchRemove(id)) |entry| {
                if (entry.value.visible) self.service.hideSession(entry.value);
                entry.value.destroy();
            }
            return .empty;
        }
        return .{ .err = .{ .name = "Unsupported", .message = method } };
    }

    const Session = struct {
        owner: *MainThreadQuickOpen,
        storage: std.heap.ArenaAllocator,
        /// Dedicated arena for replaceable `items` payloads so dynamic fuzzy
        /// pickers do not leak memory on every `$createOrUpdate`/`$setItems`.
        items_storage: std.heap.ArenaAllocator,
        mode: enum { pick, input, persistent },
        id: i64,
        options: quick.SessionOptions = .{},
        visible: bool = false,
        token: ?cancellation.CancellationToken = null,
        cancel_registration: IDisposable = .none,
        validation_request: IDisposable = .none,
        validate: bool = false,
        accept_after_validation: bool = false,
        channel: ?*rpc.RpcProtocol = null,
        request_id: u32 = 0,
        result: rpc.HandlerReply = .empty,

        fn create(owner: *MainThreadQuickOpen, mode: @FieldType(Session, "mode"), id: i64) !*Session {
            const self = try owner.allocator.create(Session);
            self.* = .{ .owner = owner, .storage = .init(owner.allocator), .items_storage = .init(owner.allocator), .mode = mode, .id = id };
            return self;
        }

        fn destroy(self: *Session) void {
            self.cancel_registration.dispose();
            self.validation_request.dispose();
            const a = self.owner.allocator;
            self.items_storage.deinit();
            self.storage.deinit();
            a.destroy(self);
        }

        fn finish(self: *Session) void {
            self.cancel_registration.dispose();
            self.cancel_registration = .none;
            if (self.channel) |channel| channel.sendReply(self.request_id, self.result);
            for (self.owner.pending.items, 0..) |session, i| {
                if (session == self) {
                    _ = self.owner.pending.swapRemove(i);
                    break;
                }
            }
            self.destroy();
        }

        fn start(context: *anyopaque, channel: *rpc.RpcProtocol, request_id: u32) void {
            const self: *Session = @ptrCast(@alignCast(context));
            self.channel = channel;
            self.request_id = request_id;
            if (self.token) |token| {
                if (token.isCancellationRequested()) return self.finish();
                self.cancel_registration = token.onCancellationRequested(cancellation.CancellationListener.from(Session, self, cancel)) catch return self.fail("Could not register input cancellation");
            }
            self.show() catch return self.fail("Could not show quick input");
            if (self.validate) self.check(self.options.value, false);
        }

        fn fail(self: *Session, message: []const u8) void {
            self.result = .{ .err = .{ .name = "Error", .message = message } };
            if (self.visible) self.owner.service.hideSession(self) else self.finish();
        }

        fn show(self: *Session) !void {
            self.visible = true;
            errdefer self.visible = false;
            try self.owner.service.showSession(self.options, .{
                .context = self,
                .on_accept = onAccept,
                .on_hide = onHide,
                .on_value = onValue,
                .on_active = onActive,
                .on_selection = onSelection,
                .on_button = onButton,
            });
        }

        fn cancel(self: *Session) void {
            if (self.visible) self.owner.service.hideSession(self) else self.finish();
        }

        fn onHide(context: *anyopaque) void {
            const self: *Session = @ptrCast(@alignCast(context));
            self.visible = false;
            if (self.mode == .persistent) {
                self.emit("$onDidHide", &.{});
            } else self.finish();
        }

        fn onAccept(context: *anyopaque, value: []const u8, ids: []const []const u8) void {
            const self: *Session = @ptrCast(@alignCast(context));
            switch (self.mode) {
                .persistent => self.emit("$onDidAccept", &.{}),
                .input => {
                    self.options.value = self.storage.allocator().dupe(u8, value) catch return;
                    if (self.validate) self.check(self.options.value, true) else self.acceptInput();
                },
                .pick => {
                    if (self.options.busy) return;
                    if (self.options.can_select_many) {
                        self.result = .{ .json = handlesJson(self.storage.allocator(), ids) catch return };
                    } else if (ids.len > 0) {
                        self.result = .{ .json = .{ .integer = parseHandle(ids[0]) orelse return } };
                    } else return;
                    self.owner.service.hideSession(self);
                },
            }
        }

        fn acceptInput(self: *Session) void {
            self.result = .{ .json = .{ .string = self.options.value } };
            self.owner.service.hideSession(self);
        }

        fn onValue(context: *anyopaque, value: []const u8) void {
            const self: *Session = @ptrCast(@alignCast(context));
            self.options.value = self.storage.allocator().dupe(u8, value) catch return;
            if (self.mode == .persistent) {
                self.emit("$onDidChangeValue", &.{.{ .json = .{ .string = value } }});
            } else if (self.validate) self.check(self.options.value, false);
        }

        fn onActive(context: *anyopaque, id: ?[]const u8) void {
            const self: *Session = @ptrCast(@alignCast(context));
            if (self.mode == .pick) {
                if (id) |handle| self.owner.proxy.notify(self.owner.proxy.context, "$onItemSelected", &.{.{ .json = .{ .integer = parseHandle(handle) orelse return } }}) catch {};
            } else if (self.mode == .persistent and !self.options.free_input) {
                const next = id orelse "";
                if (eq(self.options.active_id orelse "", next)) return;
                self.options.active_id = self.storage.allocator().dupe(u8, next) catch return;
                self.emitHandles("$onDidChangeActive", if (id) |handle| &.{handle} else &.{});
            }
        }

        fn onSelection(context: *anyopaque, ids: []const []const u8) void {
            const self: *Session = @ptrCast(@alignCast(context));
            if (self.mode != .persistent or self.options.free_input) return;
            const owned = self.storage.allocator().alloc([]const u8, ids.len) catch return;
            for (ids, 0..) |id, i| owned[i] = self.storage.allocator().dupe(u8, id) catch return;
            self.options.selected_ids = owned;
            self.emitHandles("$onDidChangeSelection", ids);
        }

        fn onButton(context: *anyopaque, id: ?[]const u8, button: quick.Button) void {
            const self: *Session = @ptrCast(@alignCast(context));
            if (self.mode != .persistent) return;
            const checked: Value = if (button.checked) |value| .{ .bool = value } else .null;
            const handle: rpc.Arg = .{ .json = .{ .integer = button.handle } };
            if (id) |item| {
                self.emit("$onDidTriggerItemButton", &.{ .{ .json = .{ .integer = parseHandle(item) orelse return } }, handle, .{ .json = checked } });
            } else self.emit("$onDidTriggerButton", &.{ handle, .{ .json = checked } });
        }

        fn emitHandles(self: *Session, method: []const u8, ids: []const []const u8) void {
            var arena = std.heap.ArenaAllocator.init(self.owner.allocator);
            defer arena.deinit();
            self.emit(method, &.{.{ .json = handlesJson(arena.allocator(), ids) catch return }});
        }

        fn emit(self: *Session, method: []const u8, args: []const rpc.Arg) void {
            var list: std.ArrayList(rpc.Arg) = .empty;
            defer list.deinit(self.owner.allocator);
            list.append(self.owner.allocator, .{ .json = .{ .integer = self.id } }) catch return;
            list.appendSlice(self.owner.allocator, args) catch return;
            self.owner.proxy.notify(self.owner.proxy.context, method, list.items) catch {};
        }

        fn check(self: *Session, value: []const u8, accept: bool) void {
            self.validation_request.dispose();
            self.validation_request = .none;
            self.accept_after_validation = accept;
            self.validation_request = self.owner.proxy.request(self.owner.proxy.context, "$validateInput", &.{.{ .json = .{ .string = value } }}, .{ .context = self, .callback = validationReply }) catch {
                _ = self.owner.service.updateSession(self, .{ .validation_message = "Input validation failed" }) catch false;
                return;
            };
        }

        fn validationReply(context: *anyopaque, reply: rpc.Reply) void {
            const self: *Session = @ptrCast(@alignCast(context));
            self.validation_request = .none;
            var invalid = false;
            const message: []const u8 = switch (reply) {
                .json => |v| if (str(v)) |s| blk: {
                    invalid = s.len > 0;
                    break :blk s;
                } else blk: {
                    const content = str(field(v, "content")) orelse "";
                    invalid = content.len > 0 and (integer(field(v, "severity")) orelse 3) == 3;
                    break :blk content;
                },
                .err => blk: {
                    invalid = true;
                    break :blk "Input validation failed";
                },
                else => "",
            };
            self.options.validation_message = self.storage.allocator().dupe(u8, message) catch return;
            _ = self.owner.service.updateSession(self, .{ .validation_message = self.options.validation_message }) catch return;
            if (self.accept_after_validation and !invalid) self.acceptInput();
        }

        fn copyTextTo(a: Allocator, value: Value) ![]const u8 {
            return a.dupe(u8, str(value) orelse "");
        }

        fn copyText(self: *Session, value: Value) ![]const u8 {
            return copyTextTo(self.storage.allocator(), value);
        }

        fn parseItems(self: *Session, value: Value, picked: bool) ![]const quick.QuickPickItem {
            _ = self.items_storage.reset(.retain_capacity);
            if (value != .array) {
                if (picked) self.options.selected_ids = &.{};
                return &.{};
            }
            const a = self.items_storage.allocator();
            const items = try a.alloc(quick.QuickPickItem, value.array.items.len);
            var selected: std.ArrayList([]const u8) = .empty;
            for (value.array.items, items) |entry, *item| {
                const label = try copyTextTo(a, field(entry, "label"));
                if (eq(str(field(entry, "type")) orelse "", "separator")) {
                    item.* = .{ .separator = .{ .label = label } };
                    continue;
                }
                const handle = integer(field(entry, "handle")) orelse return error.InvalidArguments;
                const id = try std.fmt.allocPrint(a, "{d}", .{handle});
                item.* = .{ .item = .{
                    .id = id,
                    .label = label,
                    .description = try copyTextTo(a, field(entry, "description")),
                    .detail = try copyTextTo(a, field(entry, "detail")),
                    .always_show = boolean(field(entry, "alwaysShow")) orelse false,
                    .buttons = try parseButtonsTo(a, field(entry, "buttons")),
                } };
                if (picked and (boolean(field(entry, "picked")) orelse false)) try selected.append(a, id);
            }
            if (picked) self.options.selected_ids = try selected.toOwnedSlice(a);
            return items;
        }

        fn parseButtonsTo(a: Allocator, value: Value) ![]const quick.Button {
            if (value != .array) return &.{};
            const buttons = try a.alloc(quick.Button, value.array.items.len);
            for (value.array.items, buttons) |entry, *button| {
                const handle = integer(field(entry, "handle")) orelse return error.InvalidArguments;
                button.* = .{
                    .handle = handle,
                    .tooltip = try copyTextTo(a, field(entry, "tooltip")),
                    .checked = boolean(field(field(entry, "toggle"), "checked")),
                    .glyph = if (handle == -1) '←' else '⋯',
                };
            }
            return buttons;
        }

        fn parseButtons(self: *Session, value: Value) ![]const quick.Button {
            return parseButtonsTo(self.storage.allocator(), value);
        }

        fn apply(self: *Session, params: Value) !quick.SessionUpdate {
            var update: quick.SessionUpdate = .{};
            inline for (.{
                .{ "title", "title" }, .{ "placeholder", "placeholder" }, .{ "prompt", "prompt" },
                .{ "value", "value" },
            }) |pair| {
                if (has(params, pair[0])) {
                    const value = try self.copyText(field(params, pair[0]));
                    @field(self.options, pair[1]) = value;
                    @field(update, pair[1]) = value;
                }
            }
            if (has(params, "validationMessage")) {
                const raw = field(params, "validationMessage");
                const text = str(raw) orelse str(field(raw, "content")) orelse "";
                const value = try self.storage.allocator().dupe(u8, text);
                self.options.validation_message = value;
                update.validation_message = value;
            }
            inline for (.{
                .{ "enabled", "enabled" },               .{ "busy", "busy" },                       .{ "password", "password" },
                .{ "canSelectMany", "can_select_many" }, .{ "ignoreFocusOut", "ignore_focus_out" }, .{ "matchOnDescription", "match_on_description" },
                .{ "matchOnDetail", "match_on_detail" }, .{ "sortByLabel", "sort_by_label" },
            }) |pair| {
                if (boolean(field(params, pair[0]))) |value| {
                    @field(self.options, pair[1]) = value;
                    @field(update, pair[1]) = value;
                }
            }
            if (has(params, "buttons")) {
                self.options.buttons = try self.parseButtons(field(params, "buttons"));
                update.buttons = self.options.buttons;
            }
            if (has(params, "items")) {
                self.options.items = try self.parseItems(field(params, "items"), false);
                update.items = self.options.items;
            }
            if (has(params, "activeItems")) {
                const values = try self.parseHandles(field(params, "activeItems"));
                self.options.active_id = if (values.len > 0) values[0] else "";
                update.active_id = self.options.active_id;
            }
            if (has(params, "selectedItems")) {
                self.options.selected_ids = try self.parseHandles(field(params, "selectedItems"));
                update.selected_ids = self.options.selected_ids;
            }
            const selection = field(params, "valueSelection");
            if (selection == .array and selection.array.items.len == 2) {
                const selection_start = integer(selection.array.items[0]) orelse 0;
                const end = integer(selection.array.items[1]) orelse 0;
                self.options.value_selection = .{
                    .start = utf16Offset(self.options.value, selection_start),
                    .end = utf16Offset(self.options.value, end),
                };
                update.value_selection = self.options.value_selection;
            }
            return update;
        }

        fn parseHandles(self: *Session, value: Value) ![]const []const u8 {
            if (value != .array) return &.{};
            const a = self.storage.allocator();
            const items = try a.alloc([]const u8, value.array.items.len);
            for (value.array.items, items) |entry, *id| id.* = try std.fmt.allocPrint(a, "{d}", .{integer(entry) orelse return error.InvalidArguments});
            return items;
        }
    };
};

fn eq(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}
fn arg(args: []const rpc.Arg, i: usize) Value {
    return if (i < args.len and args[i] == .json) args[i].json else .null;
}
fn field(value: Value, key: []const u8) Value {
    return if (value == .object) value.object.get(key) orelse .null else .null;
}
fn has(value: Value, key: []const u8) bool {
    return value == .object and value.object.contains(key);
}
fn str(value: Value) ?[]const u8 {
    return if (value == .string) value.string else null;
}
fn integer(value: Value) ?i64 {
    return if (value == .integer) value.integer else null;
}
fn boolean(value: Value) ?bool {
    return if (value == .bool) value.bool else null;
}
fn parseHandle(id: []const u8) ?i64 {
    return std.fmt.parseInt(i64, id, 10) catch null;
}

fn handlesJson(a: Allocator, ids: []const []const u8) !Value {
    var array = std.json.Array.init(a);
    for (ids) |id| if (parseHandle(id)) |handle| try array.append(.{ .integer = handle });
    return .{ .array = array };
}

fn utf16Offset(value: []const u8, offset: i64) usize {
    if (offset <= 0) return 0;
    var units: i64 = 0;
    var i: usize = 0;
    while (i < value.len and units < offset) {
        const len = std.unicode.utf8ByteSequenceLength(value[i]) catch 1;
        if (i + len > value.len) break;
        units += if (len == 4) @as(i64, 2) else 1;
        i += len;
    }
    return i;
}

test "MainThreadQuickOpen: value selection maps UTF-16 offsets to bytes" {
    try std.testing.expectEqual(@as(usize, 5), utf16Offset("a😀b", 3));
    try std.testing.expectEqual(@as(usize, 6), utf16Offset("a😀b", 99));
}
