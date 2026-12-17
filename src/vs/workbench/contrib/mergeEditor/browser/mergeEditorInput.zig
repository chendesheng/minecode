// Port of src/vs/workbench/contrib/mergeEditor/browser/mergeEditorInput.ts.
// A terminal merge reuses the file tab for save, dirty events and backup.
// The input owns the resolved merge model until the result tab closes.
// Local resources borrow the launch arena for the lifetime of that tab.
const std = @import("std");
const Session = @import("mergeEditorSession.zig").MergeEditorSession;
const Document = @import("../../../../editor/browser/widget/codeEditor/codeEditorWidgetTerminal.zig").EditorDocument;
const IConfigurationService = @import("../../../../platform/configuration/common/configuration.zig").IConfigurationService;

pub const MergeEditorInput = struct {
    pub const Resources = struct {
        base: []const u8,
        input1: []const u8,
        input2: []const u8,
        result: []const u8,
    };

    resources: Resources,
    input_model: ?*Session = null,

    pub fn resolve(self: *MergeEditorInput, allocator: std.mem.Allocator, io: std.Io, result: *Document, configuration: ?IConfigurationService) !*Session {
        if (self.input_model) |model| return model;
        const resources = self.resources;
        const model = try Session.create(allocator, io, resources.base, resources.input1, resources.input2, resources.result, result, configuration);
        self.input_model = model;
        return model;
    }

    pub fn deinit(self: *MergeEditorInput) void {
        if (self.input_model) |model| model.deinit();
        self.input_model = null;
    }
};
