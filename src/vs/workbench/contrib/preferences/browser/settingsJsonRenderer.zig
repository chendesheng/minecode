// Port of the editor-side guidance from
// `src/vs/workbench/contrib/preferences/browser/preferencesRenderers.ts`.
//
// Upstream decorates settings.json with a cog action on every setting key,
// an "unsupported setting" warning on unknown keys, `#setting#` links and code
// actions. The terminal has no DOM widgets or code-action UI, so this slice
// ports the portable part: a gutter marker on top-level keys resolved against
// the configuration registry (cog for known, warning for unknown). The command
// `workbench.action.openSettingsFromJson` is the keyboard path for the cog.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Editor = @import("../../../../editor/browser/widget/codeEditor/codeEditorWidgetTerminal.zig").Editor;
const model_mod = @import("../../../../editor/common/model.zig");
const TextModel = @import("../../../../editor/common/model/textModel.zig").TextModel;
const InternalModelContentChangeEvent = @import("../../../../editor/common/textModelEvents.zig").InternalModelContentChangeEvent;
const Range = @import("../../../../editor/common/core/range.zig").Range;
const registry_mod = @import("../../../../platform/configuration/common/configurationRegistry.zig");

pub const owner_id: usize = 0x53455454; // "SETT"

pub const KeyAtLine = struct {
    line: usize,
    key: []const u8,
};

/// Returns the top-level object keys of a JSONC document. It is deliberately
/// tolerant of comments and trailing commas and only needs the key positions
/// for decorations; full validation belongs to the JSON language service.
pub fn scanSettingKeys(allocator: Allocator, text: []const u8) ![]KeyAtLine {
    var keys = std.array_list.Managed(KeyAtLine).init(allocator);
    errdefer keys.deinit();
    var lines = std.mem.splitScalar(u8, text, '\n');
    var line_number: usize = 1;
    var depth: i32 = 0;
    while (lines.next()) |line| : (line_number += 1) {
        var in_string = false;
        var escaped = false;
        var index: usize = 0;
        var key: ?[]const u8 = null;
        while (index < line.len) {
            const char = line[index];
            if (in_string) {
                if (escaped) {
                    escaped = false;
                } else if (char == '\\') {
                    escaped = true;
                } else if (char == '"') {
                    in_string = false;
                }
                index += 1;
                continue;
            }
            if (char == '/' and index + 1 < line.len and (line[index + 1] == '/' or line[index + 1] == '*')) break;
            if (char == '"') {
                const start = index + 1;
                index = start;
                while (index < line.len and line[index] != '"') index += 1;
                if (index >= line.len) break;
                if (depth == 1 and key == null) {
                    var after = index + 1;
                    while (after < line.len and (line[after] == ' ' or line[after] == '\t')) after += 1;
                    if (after < line.len and line[after] == ':') key = line[start..index];
                }
                index += 1;
                continue;
            }
            switch (char) {
                '{', '[' => depth += 1,
                '}', ']' => depth -= 1,
                else => {},
            }
            index += 1;
        }
        if (key) |found| try keys.append(.{ .line = line_number, .key = found });
    }
    return keys.toOwnedSlice();
}

pub const Renderer = struct {
    allocator: Allocator,
    editor: *Editor,
    model: *TextModel,
    registry: *registry_mod.ConfigurationRegistry,
    listener_id: ?usize = null,
    decoration_ids: []u64 = &.{},
    known_options: model_mod.ModelDecorationOptions,
    unknown_options: model_mod.ModelDecorationOptions,

    pub fn attach(allocator: Allocator, editor: *Editor, registry: *registry_mod.ConfigurationRegistry) !?*Renderer {
        if (!std.mem.endsWith(u8, editor.path, "settings.json")) return null;
        const model = editor.getModel() orelse return null;
        const self = try allocator.create(Renderer);
        errdefer allocator.destroy(self);
        var known = model_mod.ModelDecorationOptions.init("settings.cog", .NeverGrowsWhenTypingAtEdges);
        known.glyphMarginClassName = "settings-cog";
        known.isWholeLine = true;
        known.showIfCollapsed = true;
        var unknown = model_mod.ModelDecorationOptions.init("settings.unsupported", .NeverGrowsWhenTypingAtEdges);
        unknown.glyphMarginClassName = "settings-unsupported warning";
        unknown.isWholeLine = true;
        unknown.showIfCollapsed = true;
        self.* = .{
            .allocator = allocator,
            .editor = editor,
            .model = model,
            .registry = registry,
            .known_options = known,
            .unknown_options = unknown,
        };
        self.listener_id = try model.onDidChangeContentWithContextId(self, onChange);
        errdefer if (self.listener_id) |id| model.removeDidChangeContentListener(id);
        try self.refresh();
        return self;
    }

    pub fn deinit(self: *Renderer) void {
        if (self.listener_id) |id| self.model.removeDidChangeContentListener(id);
        if (self.decoration_ids.len > 0) {
            _ = self.model.deltaDecorations(self.decoration_ids, &.{}, owner_id) catch {};
            self.allocator.free(self.decoration_ids);
        }
        self.allocator.destroy(self);
    }

    fn onChange(_: InternalModelContentChangeEvent, self: *Renderer) !void {
        try self.refresh();
    }

    pub fn refresh(self: *Renderer) !void {
        var text = try self.model.getValue(.TextDefined, false);
        defer text.deinit();
        const keys = try scanSettingKeys(self.allocator, text.items);
        defer self.allocator.free(keys);

        var decorations: std.ArrayList(model_mod.ModelDeltaDecoration) = .empty;
        defer decorations.deinit(self.allocator);
        try decorations.ensureTotalCapacity(self.allocator, keys.len);
        for (keys) |entry| {
            const is_known = self.registry.properties.get(entry.key) != null;
            try decorations.append(self.allocator, .{
                .range = Range.init(entry.line, 1, entry.line, 1),
                .options = if (is_known) &self.known_options else &self.unknown_options,
            });
        }

        const ids = try self.model.deltaDecorations(self.decoration_ids, decorations.items, owner_id);
        if (self.decoration_ids.len > 0) self.allocator.free(self.decoration_ids);
        self.decoration_ids = ids;
    }
};

test "settingsJsonRenderer: scans top-level keys and ignores values/comments" {
    const allocator = std.testing.allocator;
    const text =
        \\{
        \\  // "commented": true,
        \\  "editor.tabSize": 4,
        \\  "files.exclude": {
        \\    "nested": true
        \\  },
        \\  "text": "value"
        \\}
    ;
    const keys = try scanSettingKeys(allocator, text);
    defer allocator.free(keys);
    try std.testing.expectEqual(@as(usize, 3), keys.len);
    try std.testing.expectEqual(@as(usize, 3), keys[0].line);
    try std.testing.expectEqualStrings("editor.tabSize", keys[0].key);
    try std.testing.expectEqualStrings("files.exclude", keys[1].key);
    try std.testing.expectEqualStrings("text", keys[2].key);
}
