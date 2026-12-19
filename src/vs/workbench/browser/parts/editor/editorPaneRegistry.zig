// Port of the portable part of
// `src/vs/workbench/browser/editor.ts` (`EditorPaneRegistry` and
// `EditorPaneDescriptor`).
//
// Upstream registers an editor pane class with the editor-input classes it
// serves; the registry finds the descriptor by constructor. Zig has no
// constructor identity for inputs, so the terminal matches
// `EditorInput.type_id` instead. The descriptor owns a context and a factory
// returning the terminal `Tab` that hosts the pane. Target-group dimensions,
// focus, restoration and native I/O delivery are supplied when the pane opens.
const std = @import("std");
const EditorPaneService = @import("../../../services/editor/browser/editorPaneService.zig").EditorPaneService;
const Allocator = std.mem.Allocator;
const EditorInput = @import("../../../common/editor/editorInput.zig").EditorInput;
const Tab = @import("editorPane.zig").Tab;

pub const CreateFn = *const fn (context: *anyopaque, input: *EditorInput, placement: PanePlacement) anyerror!*Tab;

pub const PanePlacement = struct {
    width: usize,
    height: usize,
    restoring: bool = false,
    preserve_focus: bool = false,
    window: ?*@import("../../../../base/common/windowDispatch.zig").Queue = null,
};

pub const ResourceInputFactory = struct {
    /// Editor resolver id of the resource editor this factory creates.
    editor_id: []const u8 = "",
    matches: *const fn ([]const u8) bool,
    create: *const fn (Allocator, []const u8) anyerror!@import("editor.zig").ResourceInput,
};

pub const Descriptor = struct {
    id: []const u8,
    input_type_id: []const u8,
    context: *anyopaque,
    create: CreateFn,
    pane_service: ?*EditorPaneService = null,
    resource_input: ?ResourceInputFactory = null,

    pub fn createPane(self: Descriptor, input: *EditorInput, placement: PanePlacement) !*Tab {
        if (self.pane_service) |service| try service.on_will_instantiate_editor_pane.fire(self.id);
        const tab = try self.create(self.context, input, placement);
        if (self.pane_service) |service| service.instantiated.put(service.allocator, self.id, {}) catch |err| {
            std.log.warn("Recording editor pane {s}: {s}", .{ self.id, @errorName(err) });
        };
        tab.pane_id = self.id;
        return tab;
    }
};

pub const Registry = struct {
    allocator: Allocator,
    pane_service: EditorPaneService,
    descriptors: std.ArrayList(Descriptor) = .empty,

    pub fn init(allocator: Allocator) Registry {
        return .{ .allocator = allocator, .pane_service = .init(allocator) };
    }

    pub fn deinit(self: *Registry) void {
        self.pane_service.deinit();
        self.descriptors.deinit(self.allocator);
    }

    pub fn registerEditorPane(self: *Registry, descriptor: Descriptor) !void {
        for (self.descriptors.items) |existing| {
            if (std.mem.eql(u8, existing.id, descriptor.id)) return error.DuplicateEditorPane;
        }
        var registered = descriptor;
        registered.pane_service = &self.pane_service;
        try self.descriptors.append(self.allocator, registered);
    }

    pub fn resourceInputFor(self: *const Registry, path: []const u8) ?ResourceInputFactory {
        for (self.descriptors.items) |descriptor| {
            if (descriptor.resource_input) |factory| {
                if (factory.matches(path)) return factory;
            }
        }
        return null;
    }

    pub fn getEditorPane(self: *const Registry, input_type_id: []const u8) ?Descriptor {
        for (self.descriptors.items) |descriptor| {
            if (std.mem.eql(u8, descriptor.input_type_id, input_type_id)) return descriptor;
        }
        return null;
    }
};

test "EditorPaneRegistry: registers and finds by input type id" {
    const allocator = std.testing.allocator;
    var registry = Registry.init(allocator);
    defer registry.deinit();
    var marker: u8 = 0;
    try registry.registerEditorPane(.{
        .id = "test.pane",
        .input_type_id = "test.input",
        .context = &marker,
        .create = struct {
            fn create(_: *anyopaque, _: *EditorInput, _: PanePlacement) anyerror!*Tab {
                return error.NotImplemented;
            }
        }.create,
    });
    try std.testing.expect(registry.getEditorPane("test.input") != null);
    try std.testing.expect(registry.getEditorPane("other.input") == null);
    try std.testing.expectError(error.DuplicateEditorPane, registry.registerEditorPane(.{
        .id = "test.pane",
        .input_type_id = "test.input2",
        .context = &marker,
        .create = struct {
            fn create(_: *anyopaque, _: *EditorInput, _: PanePlacement) anyerror!*Tab {
                return error.NotImplemented;
            }
        }.create,
    }));
}
