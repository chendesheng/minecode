// Port of the portable part of
// `src/vs/workbench/browser/editor.ts` (`EditorPaneRegistry` and
// `EditorPaneDescriptor`).
//
// Upstream registers an editor pane class with the editor-input classes it
// serves; the registry finds the descriptor by constructor. Zig has no
// constructor identity for inputs, so the terminal matches
// `EditorInput.type_id` instead. The descriptor owns a context and a factory
// returning the terminal `Tab` that hosts the pane. Lifecycle and rendering
// stay in `Tab` until the pane contract is generalized further.
const std = @import("std");
const Allocator = std.mem.Allocator;
const EditorInput = @import("../../../common/editor/editorInput.zig").EditorInput;
const Tab = @import("editorPane.zig").Tab;

pub const CreateFn = *const fn (context: *anyopaque, input: *EditorInput) anyerror!*Tab;

pub const Descriptor = struct {
    id: []const u8,
    input_type_id: []const u8,
    context: *anyopaque,
    create: CreateFn,
};

pub const Registry = struct {
    allocator: Allocator,
    descriptors: std.ArrayList(Descriptor) = .empty,

    pub fn init(allocator: Allocator) Registry {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Registry) void {
        self.descriptors.deinit(self.allocator);
    }

    pub fn registerEditorPane(self: *Registry, descriptor: Descriptor) !void {
        for (self.descriptors.items) |existing| {
            if (std.mem.eql(u8, existing.id, descriptor.id)) return error.DuplicateEditorPane;
        }
        try self.descriptors.append(self.allocator, descriptor);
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
            fn create(_: *anyopaque, _: *EditorInput) anyerror!*Tab {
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
            fn create(_: *anyopaque, _: *EditorInput) anyerror!*Tab {
                return error.NotImplemented;
            }
        }.create,
    }));
}
