// Port of src/vs/workbench/services/decorations/common/decorations.ts.
// Synchronous resource labels borrow theme identifiers and tooltip literals.
// The terminal uses cell attributes in place of generated CSS classes.
const std = @import("std");
const Emitter = @import("../../../../base/common/event.zig").Emitter;

pub const IDecorationData = struct {
    color: ?[]const u8 = null,
    strikethrough: bool = false,
    tooltip: ?[]const u8 = null,
};

pub const IDecorationsProvider = struct {
    context: *anyopaque,
    on_did_change: *Emitter(std.Uri),
    provide_decorations: *const fn (*anyopaque, std.Uri) ?IDecorationData,
};

pub const IDecorationsService = struct {
    context: *anyopaque,
    on_did_change_decorations: *Emitter(?std.Uri),
    get_decoration: *const fn (*anyopaque, std.Uri) ?IDecorationData,

    pub fn getDecoration(self: IDecorationsService, resource: std.Uri) ?IDecorationData {
        return self.get_decoration(self.context, resource);
    }
};

pub const decorations_service_id = @import("../../../../platform/instantiation/common/instantiation.zig").ServiceIdentifier(IDecorationsService, "IFileDecorationsService");
