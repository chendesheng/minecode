// Port of the command metadata in
// `src/vs/workbench/contrib/mediaPreview/browser/mediaPreviewActions.ts`.
//
// Zoom actions resolve the active editor and quick input through Action2.
// The active image context gates the zoom commands. imagePreview.openInTextEditor
// is the terminal counterpart of the upstream failed-load message button and
// `reopenInTextEditor`. The SVG reopen actions switch between the source text
// editor and the image preview through `reopenActiveEditorWith`.

pub const category = "Image Preview";

pub const zoom_in_id = "imagePreview.zoomIn";
pub const zoom_in_title = "Zoom In";

pub const zoom_out_id = "imagePreview.zoomOut";
pub const zoom_out_title = "Zoom Out";

pub const select_zoom_level_id = "imagePreview.selectZoomLevel";
pub const select_zoom_level_title = "Select Zoom Level";

pub const open_in_text_id = "imagePreview.openInTextEditor";
pub const open_in_text_title = "Open in Text Editor";

pub const reopen_as_text_id = "imagePreview.reopenAsText";
pub const reopen_as_text_title = "Reopen as Source Text";

pub const reopen_as_preview_id = "imagePreview.reopenAsPreview";
pub const reopen_as_preview_title = "Reopen as Image Preview";

test "mediaPreviewActions: command ids and metadata match upstream" {
    try @import("std").testing.expectEqualStrings("imagePreview.zoomIn", zoom_in_id);
    try @import("std").testing.expectEqualStrings("imagePreview.zoomOut", zoom_out_id);
    try @import("std").testing.expectEqualStrings("imagePreview.selectZoomLevel", select_zoom_level_id);
    try @import("std").testing.expectEqualStrings("imagePreview.reopenAsText", reopen_as_text_id);
    try @import("std").testing.expectEqualStrings("Reopen as Source Text", reopen_as_text_title);
    try @import("std").testing.expectEqualStrings("imagePreview.reopenAsPreview", reopen_as_preview_id);
    try @import("std").testing.expectEqualStrings("Reopen as Image Preview", reopen_as_preview_title);
    try @import("std").testing.expectEqualStrings("go-to-file", svg_actions[0].command.icon.?);
    try @import("std").testing.expectEqualStrings("preview", svg_actions[1].command.icon.?);
    try @import("std").testing.expect(svg_actions[0].f1 and svg_actions[1].f1);
    try @import("std").testing.expect(svg_actions[0].command.precondition != null);
    try @import("std").testing.expect(svg_actions[1].command.precondition != null);
}

const std = @import("std");
const actions = @import("../../../../platform/actions/common/actions.zig");
const Expr = @import("../../../../platform/contextkey/common/contextkey.zig").Expr;
const ServicesAccessor = @import("../../../../platform/instantiation/common/instantiation.zig").ServicesAccessor;
const editor_service = @import("../../../services/editor/common/editorService.zig");
const quick_input = @import("../../../../platform/quickinput/common/quickInput.zig");
const active = @import("activeMediaPreview.zig");
const getImageViewer = active.getImageViewer;
const image_preview_editor = @import("imagePreviewEditor.zig");
const media_preview = @import("../common/mediaPreview.zig");
const editor_commands = @import("../../../browser/parts/editor/editorCommands.zig");
const DEFAULT_EDITOR_ASSOCIATION = @import("../../../common/editor.zig").DEFAULT_EDITOR_ASSOCIATION;
const workbench_commands = @import("../../../browser/commands.zig");
const commands_mod = @import("../../../../platform/commands/common/commands.zig");
const text_editor_id = @import("../../../services/textfile/common/textFileEditorModel.zig").TYPE_ID;

const image_preview_active = Expr{ .Equals = .{ .key = "activeEditor", .value = .{ .string = image_preview_editor.ImagePreviewEditor.ID } } };
const resource_svg = Expr{ .Equals = .{ .key = "resourceExtname", .value = .{ .string = ".svg" } } };
const svg_image_preview_active = Expr{ .And = @constCast(&[_]*const Expr{ &image_preview_active, &resource_svg }) };
const text_editor_active = Expr{ .Equals = .{ .key = "activeEditor", .value = .{ .string = text_editor_id } } };
const svg_text_editor_active = Expr{
    .And = @constCast(&[_]*const Expr{
        &text_editor_active,
        &resource_svg,
        // Extensions can hide this action by setting the context key.
        &.{ .Not = "hasCustomImagePreview" },
    }),
};

fn zoomIn(_: *anyopaque, accessor: ServicesAccessor) anyerror!void {
    if (getImageViewer((try accessor.get(editor_service.editor_service_id)).*)) |viewer| viewer.zoomIn();
}

fn zoomOut(_: *anyopaque, accessor: ServicesAccessor) anyerror!void {
    if (getImageViewer((try accessor.get(editor_service.editor_service_id)).*)) |viewer| viewer.zoomOut();
}

const zoom_items = [_]quick_input.QuickPickItem{
    .{ .item = .{ .id = "10", .label = "1000%" } },
    .{ .item = .{ .id = "5", .label = "500%" } },
    .{ .item = .{ .id = "2", .label = "200%" } },
    .{ .item = .{ .id = "1", .label = "100%" } },
    .{ .item = .{ .id = "0.5", .label = "50%" } },
    .{ .item = .{ .id = "0.2", .label = "20%" } },
    .{ .item = .{ .id = "fit", .label = "Whole Image" } },
};

fn selectZoomLevel(_: *anyopaque, accessor: ServicesAccessor) anyerror!void {
    const editors = try accessor.get(editor_service.editor_service_id);
    const viewer = getImageViewer(editors.*) orelse return;
    const active_id = switch (viewer.currentScale()) {
        .fit => "fit",
        .number => |value| blk: {
            for (zoom_items[0 .. zoom_items.len - 1]) |entry| {
                if (value == (std.fmt.parseFloat(f64, entry.item.id) catch continue)) break :blk entry.item.id;
            }
            break :blk "";
        },
    };
    const input = try accessor.get(quick_input.quick_input_service_id);
    try input.pick(&zoom_items, .{ .placeholder = "Select zoom level", .active_id = if (active_id.len > 0) active_id else null }, onZoomLevelAccepted, editors);
}

fn onZoomLevelAccepted(context: *anyopaque, result: ?*const quick_input.Item) anyerror!void {
    const item = result orelse return;
    const editors: *editor_service.IEditorService = @ptrCast(@alignCast(context));
    const viewer = getImageViewer(editors.*) orelse return;
    if (std.mem.eql(u8, item.id, "fit")) {
        viewer.setScale(.fit);
    } else {
        const value = std.fmt.parseFloat(f64, item.id) catch return;
        viewer.setScale(.{ .number = value });
    }
}

fn scrollAction(comptime movement: @import("imagePreviewPane.zig").ImagePreviewPane.Movement, title: []const u8) actions.Action2 {
    return .{
        .command = .{ .id = "imagePreview." ++ @tagName(movement), .title = title, .category = category, .precondition = &active.ActiveImagePreviewContext },
        .context = @constCast(&{}),
        .run_fn = struct {
            fn run(_: *anyopaque, accessor: ServicesAccessor) !void {
                const viewer = getImageViewer((try accessor.get(editor_service.editor_service_id)).*) orelse return;
                _ = viewer.navigate(movement, try @import("../../../browser/parts/editor/editorPane.zig").previewScrollCount(accessor));
            }
        }.run,
    };
}

pub const scroll_actions = [_]actions.Action2{
    scrollAction(.scrollUp, "Scroll Up"),
    scrollAction(.scrollDown, "Scroll Down"),
    scrollAction(.scrollLeft, "Scroll Left"),
    scrollAction(.scrollRight, "Scroll Right"),
    scrollAction(.halfPageUp, "Scroll Half Page Up"),
    scrollAction(.halfPageDown, "Scroll Half Page Down"),
    scrollAction(.pageUp, "Page Up"),
    scrollAction(.pageDown, "Page Down"),
    scrollAction(.scrollToTop, "Scroll to Top"),
    scrollAction(.scrollToBottom, "Scroll to Bottom"),
};

pub const zoom_actions = [_]actions.Action2{
    .{ .command = .{ .id = zoom_in_id, .title = zoom_in_title, .category = category, .precondition = &active.ActiveImagePreviewContext }, .f1 = true, .context = @constCast(&{}), .run_fn = zoomIn },
    .{ .command = .{ .id = zoom_out_id, .title = zoom_out_title, .category = category, .precondition = &active.ActiveImagePreviewContext }, .f1 = true, .context = @constCast(&{}), .run_fn = zoomOut },
    .{ .command = .{ .id = select_zoom_level_id, .title = select_zoom_level_title, .category = category, .precondition = &active.ActiveImagePreviewContext }, .f1 = true, .context = @constCast(&{}), .run_fn = selectZoomLevel },
};

pub fn reopenActiveImageAsText(editors: editor_service.IEditorService) !void {
    if (getImageViewer(editors) == null) return;
    const input = editors.activeEditor() orelse return;
    try @import("mediaPreviewErrors.zig").reopenInTextEditor(input, editors);
}

fn openInTextEditor(_: *anyopaque, accessor: ServicesAccessor) !void {
    try reopenActiveImageAsText((try accessor.get(editor_service.editor_service_id)).*);
}

pub const open_in_text_action: actions.Action2 = .{
    .command = .{ .id = open_in_text_id, .title = open_in_text_title, .category = category },
    .f1 = true,
    .context = @constCast(&{}),
    .run_fn = openInTextEditor,
};

fn executeReopen(accessor: ServicesAccessor, editor_id: []const u8) !void {
    const registry = try accessor.get(workbench_commands.commands_id);
    const args = editor_commands.ReopenActiveEditorWithArgs{ .editor_id = editor_id };
    _ = try registry.platform.executeWithArgument(
        editor_commands.REOPEN_ACTIVE_EDITOR_WITH_COMMAND_ID,
        commands_mod.CommandArgument.from(editor_commands.ReopenActiveEditorWithArgs, &args),
    );
}

fn reopenAsText(_: *anyopaque, accessor: ServicesAccessor) anyerror!void {
    try executeReopen(accessor, DEFAULT_EDITOR_ASSOCIATION.id);
}

fn reopenAsPreview(_: *anyopaque, accessor: ServicesAccessor) anyerror!void {
    try executeReopen(accessor, media_preview.IMAGE_PREVIEW_EDITOR_ID);
}

pub const svg_actions = [_]actions.Action2{
    .{
        .command = .{
            .id = reopen_as_text_id,
            .title = reopen_as_text_title,
            .category = category,
            .icon = "go-to-file",
            .precondition = &svg_image_preview_active,
        },
        .f1 = true,
        .menus = &.{.{ .id = actions.menu_ids.EditorTitle, .group = "navigation", .when = &svg_image_preview_active }},
        .context = @constCast(&{}),
        .run_fn = reopenAsText,
    },
    .{
        .command = .{
            .id = reopen_as_preview_id,
            .title = reopen_as_preview_title,
            .category = category,
            .icon = "preview",
            .precondition = &svg_text_editor_active,
        },
        .f1 = true,
        .menus = &.{.{ .id = actions.menu_ids.EditorTitle, .group = "navigation", .when = &svg_text_editor_active }},
        .context = @constCast(&{}),
        .run_fn = reopenAsPreview,
    },
};
