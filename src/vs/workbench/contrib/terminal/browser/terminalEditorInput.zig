// Port of terminalEditorInput.ts's resource, label and instance lifetime.
// Local terminal sessions have no persistent process to serialize.

const std = @import("std");
const EditorInput = @import("../../../common/editor/editorInput.zig").EditorInput;
const TerminalInstance = @import("./terminalInstance.zig").TerminalInstance;
const TerminalEditorService = @import("./terminalEditorService.zig").TerminalEditorService;

pub const TerminalEditorInput = struct {
    pub const ID = "workbench.editors.terminal";

    pub const editor_id = "terminalEditor";

    pub fn get(base: *EditorInput) ?*TerminalEditorInput {
        if (!std.mem.eql(u8, base.type_id, ID)) return null;
        return @ptrCast(@alignCast(base.impl orelse return null));
    }

    pub fn instanceOf(base: *EditorInput) ?*TerminalInstance {
        return (get(base) orelse return null).instance;
    }

    base: EditorInput,
    allocator: std.mem.Allocator,
    resource: []u8,
    instance: *TerminalInstance,
    host: ?*TerminalEditorService = null,
    menu_actions: ?*@import("./terminalActions.zig").TerminalActionServices = null,
    title_listener: ?@import("../../../../base/common/event.zig").SignalSubscription = null,

    pub fn init(allocator: std.mem.Allocator, instance: *TerminalInstance) !*TerminalEditorInput {
        const self = try allocator.create(TerminalEditorInput);
        errdefer allocator.destroy(self);
        const resource = try std.fmt.allocPrint(allocator, "vscode-terminal:/{d}", .{instance.id});
        self.* = .{
            .base = EditorInput.init(allocator, ID),
            .allocator = allocator,
            .resource = resource,
            .instance = instance,
        };
        const caps = @import("../../../common/editor.zig").EditorInputCapabilities;
        self.base.capabilities = caps.Readonly | caps.ForceReveal | caps.CanDropIntoEditor | caps.ForceDescription;
        self.base.impl = self;
        self.base.editor_id = editor_id;
        self.base.resource = resource;
        self.base.get_name_fn = getName;
        self.base.get_description_fn = getDescription;
        self.base.can_reopen_fn = canReopen;
        errdefer {
            self.base.deinit();
            allocator.free(resource);
        }
        // The input remains alive during a panel transfer that can roll back.
        if (instance.onDidChangeTitle) |*changes| self.title_listener = try changes.listenSignal(&self.base, EditorInput.fireLabel);
        return self;
    }

    pub fn interface(self: *TerminalEditorInput) *EditorInput {
        return &self.base;
    }

    pub fn deinit(self: *TerminalEditorInput) void {
        if (self.instance.context_menu) |menu| {
            if (menu.context == @as(*anyopaque, @ptrCast(self))) self.instance.context_menu = null;
        }
        self.menu_actions = null;
        if (self.title_listener) |listener| listener.dispose();
        self.base.dispose();
        self.base.deinit();
        if (self.host) |host| host.disposeInstance(self.instance);
        self.allocator.free(self.resource);
        self.allocator.destroy(self);
    }

    pub fn registerInstance(self: *TerminalEditorInput, host: *TerminalEditorService) void {
        self.host = host;
        host.registerInstance(self.instance);
    }

    pub fn detachInstance(self: *TerminalEditorInput) *TerminalInstance {
        if (self.host) |host| host.detachInstance(self.instance);
        self.host = null;
        return self.instance;
    }

    fn fromBase(base: *const EditorInput) *const TerminalEditorInput {
        return @ptrCast(@alignCast(base.impl.?));
    }

    fn getName(base: *const EditorInput) []const u8 {
        return fromBase(base).instance.displayTitle();
    }

    fn getDescription(base: *const EditorInput, _: @import("../../../common/editor.zig").Verbosity) ?[]const u8 {
        const description = fromBase(base).instance.labels.description;
        return if (description.len > 0) description else null;
    }

    fn canReopen(_: *const EditorInput) bool {
        return false;
    }
};
