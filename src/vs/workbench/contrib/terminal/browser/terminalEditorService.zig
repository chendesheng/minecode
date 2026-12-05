// Port of terminalEditorService.ts instance registration and detachment.
// Editor groups supply placement. The local PTY remains alive across moves.

const std = @import("std");
const Tab = @import("../../../browser/parts/editor/editorPane.zig").Tab;
const TerminalEditorInput = @import("terminalEditorInput.zig").TerminalEditorInput;
const GroupView = @import("../../../browser/parts/editor/editorGroupView.zig").EditorGroupView(*Tab);
const TerminalInstance = @import("./terminalInstance.zig").TerminalInstance;

pub const TerminalEditorService = struct {
    allocator: std.mem.Allocator,
    instances: std.ArrayList(*TerminalInstance),
    on_did_change_instances: @import("../../../../base/common/event.zig").Emitter(void),

    pub fn init(allocator: std.mem.Allocator) TerminalEditorService {
        return .{ .allocator = allocator, .instances = .empty, .on_did_change_instances = .init(allocator) };
    }

    pub fn deinit(self: *TerminalEditorService) void {
        for (self.instances.items) |instance| instance.deinit();
        self.instances.deinit(self.allocator);
        self.on_did_change_instances.deinit();
    }

    /// The terminal resource is represented by TerminalEditorInput. The
    /// caller chooses the editor group (equivalent to the upstream viewColumn).
    pub fn openEditor(self: *TerminalEditorService, allocator: std.mem.Allocator, pane: *GroupView, instance: *TerminalInstance) !*Tab {
        const input = try TerminalEditorInput.init(allocator, instance);
        const dims = pane.contentDimensions();
        const tab = pane.createPaneAt(input.interface(), .{ .width = dims.width, .height = dims.height }) catch |err| {
            input.deinit();
            return err;
        };
        errdefer tab.deinit();
        try pane.tabs.ensureUnusedCapacity(pane.allocator, 1);
        try self.instances.ensureUnusedCapacity(self.allocator, 1);
        _ = try pane.group.model.openEditor(tab.input, .{ .pinned = true, .active = true });
        errdefer _ = pane.group.model.closeEditor(tab.input, .UNKNOWN, true) catch {};
        try pane.addTab(tab);
        input.registerInstance(self);
        pane.group.service.activateGroup(pane.group);
        return tab;
    }

    pub fn registerInstance(self: *TerminalEditorService, instance: *TerminalInstance) void {
        self.instances.appendAssumeCapacity(instance);
        self.on_did_change_instances.fire({}) catch {};
    }

    pub fn detachInstance(self: *TerminalEditorService, instance: *TerminalInstance) void {
        for (self.instances.items, 0..) |candidate, index| {
            if (candidate != instance) continue;
            _ = self.instances.orderedRemove(index);
            self.on_did_change_instances.fire({}) catch {};
            return;
        }
    }

    pub fn disposeInstance(self: *TerminalEditorService, instance: *TerminalInstance) void {
        self.detachInstance(instance);
        instance.deinit();
    }
};
