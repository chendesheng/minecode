// Port of the portable editor configuration and `TextEditorPaneSelection` portions of
// `src/vs/workbench/browser/parts/editor/textEditor.ts`.
const std = @import("std");
const editor = @import("../../../common/editor.zig");
const Selection = @import("../../../../editor/common/core/selection.zig").Selection;

pub const TextEditorPaneSelection = @import("editor.zig").TextEditorPaneSelection;

test "TextEditorPaneSelection compares by line proximity" {
    var a = TextEditorPaneSelection.init(std.testing.allocator, Selection.init(1, 1, 2, 2));
    var a_interface = a.interface();
    var b = TextEditorPaneSelection.init(std.testing.allocator, Selection.init(1, 5, 3, 2));
    const b_interface = b.interface();
    try std.testing.expectEqual(editor.EditorPaneSelectionCompareResult.IDENTICAL, a_interface.compare(&b_interface));

    var c = TextEditorPaneSelection.init(std.testing.allocator, Selection.init(5, 1, 6, 2));
    const c_interface = c.interface();
    try std.testing.expectEqual(editor.EditorPaneSelectionCompareResult.SIMILAR, a_interface.compare(&c_interface));

    var d = TextEditorPaneSelection.init(std.testing.allocator, Selection.init(50, 1, 60, 2));
    const d_interface = d.interface();
    try std.testing.expectEqual(editor.EditorPaneSelectionCompareResult.DIFFERENT, a_interface.compare(&d_interface));

    const restored = a_interface.restore(.{});
    try std.testing.expect(restored.center_selection_if_outside_viewport);
    try std.testing.expect(restored.selection != null);
}

const Tab = @import("editorPane.zig").Tab;
const GroupPane = @import("editorGroupView.zig").EditorGroupView(*Tab);
const EditorPart = @import("editorPart.zig").EditorPart(GroupPane);
const ConfigurationServiceBinding = @import("../../../services/configuration/browser/configurationService.zig").ConfigurationServiceBinding;
const config = @import("../../../../platform/configuration/common/configuration.zig");
const terminal_config = @import("../../../../editor/browser/config/terminalEditorConfiguration.zig");
const RenderLineNumbersType = @import("../../../../editor/common/config/editorOptions.zig").RenderLineNumbersType;
const ThemeColors = @import("../../themeColors.zig").ThemeColors;
const SignalSubscription = @import("../../../../base/common/event.zig").SignalSubscription;
const text_mate = @import("../../../services/textMate/browser/textMateTokenizationFeature.zig");

/// TextEditor configuration listener. The terminal keeps a mounted control
/// for every tab, so the collection applies the resource/language-aware
/// options to those controls directly rather than deferring hidden DOM panes.
/// Zen Mode is a temporary override delivered by Layout, never a setting
/// written back to IConfigurationService.
pub const TextEditorConfiguration = struct {
    part: *EditorPart,
    io: std.Io,
    configuration: *ConfigurationServiceBinding,
    theme: *const ?*ThemeColors,
    tab_focus: ?*@import("../../../../editor/browser/config/tabFocus.zig").TabFocus = null,
    listener: ?SignalSubscription = null,
    files_configuration: ?*@import("../../../services/filesConfiguration/common/filesConfigurationService.zig").FilesConfigurationService = null,
    readonly_listener: ?SignalSubscription = null,
    zen_hide_line_numbers: bool = false,

    pub fn attach(self: *TextEditorConfiguration) !void {
        if (self.files_configuration) |files| self.readonly_listener = try files.on_did_change_readonly.listenDisposable(self, onReadonlyChanged);
        errdefer if (self.readonly_listener) |listener| listener.dispose();
        self.listener = try self.configuration.on_did_change_configuration.listenDisposable(self, onConfigurationChanged);
    }

    pub fn deinit(self: *TextEditorConfiguration) void {
        if (self.readonly_listener) |listener| listener.dispose();
        if (self.listener) |listener| listener.dispose();
        self.listener = null;
    }

    fn onReadonlyChanged(_: void, self: *TextEditorConfiguration) !void {
        for (self.part.group_views.items) |pane| for (pane.tabs.items) |tab| self.applyReadonly(tab);
    }

    fn setFileCapabilities(self: *TextEditorConfiguration, input: *@import("../../../common/editor/fileEditorInput.zig").FileEditorInput) void {
        const service = self.files_configuration orelse return;
        const flag = @import("../../../common/editor.zig").EditorInputCapabilities.Readonly;
        const readonly = service.isReadonly(input.document.model.uri());
        input.base.setCapabilities(if (readonly) input.base.capabilities | flag else input.base.capabilities & ~flag) catch {};
    }

    fn applyReadonly(self: *TextEditorConfiguration, tab: *Tab) void {
        if (self.files_configuration == null) return;
        if (tab.diff) |diff| {
            if (diff.original_input.fileInput()) |file| self.setFileCapabilities(file);
            if (diff.modified_input.fileInput()) |file| self.setFileCapabilities(file);
            _ = diff.updateOptions(diff.widget.currentOptions()) catch {};
        } else if (tab.file_input) |file| {
            self.setFileCapabilities(file);
            tab.editor.setReadOnly(file.base.isReadonly());
        }
    }

    fn onConfigurationChanged(change: config.Change, self: *TextEditorConfiguration) !void {
        if (self.configuration.service == null) return;
        if (config.affectsConfiguration(change, "files.readonlyInclude") or config.affectsConfiguration(change, "files.readonlyExclude")) try onReadonlyChanged({}, self);
        if (config.affectsConfiguration(change, "editor") or config.affectsConfiguration(change, "diffEditor") or config.affectsConfiguration(change, "accessibility.verbosity.diffEditor") or
            (change.source == .DEFAULT and change.keys.len == 0))
            self.applyToAllTabs();
    }

    fn readSetting(context: *anyopaque, key: []const u8, language_id: ?[]const u8, resource: ?[]const u8) ?*const config.Value {
        const self: *TextEditorConfiguration = @ptrCast(@alignCast(context));
        const service = self.configuration.service orelse return null;
        return service.getValue(key, .{ .override_identifier = language_id, .resource = resource });
    }

    fn reader(self: *TextEditorConfiguration) terminal_config.Reader {
        return .{ .context = self, .get_value = readSetting };
    }

    /// The workbench owns `editor.maxTokenizationLineLength` and the TextMate
    /// tokenizer registration; the editor only consumes the registry.
    fn applyTokenization(self: *TextEditorConfiguration, language_id: ?[]const u8, resource: ?[]const u8) bool {
        const language = language_id orelse return false;
        const settings = self.reader();
        const value = terminal_config.readInt(settings, "editor.maxTokenizationLineLength", language, resource) orelse @as(i64, text_mate.default_limit);
        text_mate.requestTokenizer(self.io, language);
        return text_mate.setLanguageLineLimit(language, @intCast(@max(value, 0)));
    }

    pub fn applyToDiffWidget(self: *TextEditorConfiguration, widget: *@import("editorPane.zig").DiffWidget) void {
        const settings = self.reader();
        for ([_]*@import("../../../../editor/browser/widget/codeEditor/codeEditorWidgetTerminal.zig").Editor{ widget.original_editor, widget.modified_editor }, [_]@TypeOf(widget.original_view){ widget.original_view, widget.modified_view }) |control, view| {
            if (self.tab_focus) |mode| view.bindTabFocus(mode) catch {};
            _ = control.applyEditorSettings(settings, control.languageId(), control.path) catch false;
            _ = view.applyEditorSettings(settings, control.languageId(), control.path) catch false;
            if (self.applyTokenization(control.languageId(), control.path)) control.model.tokenization().resetTokenization();
            control.setLineDecorationsWidth(if (widget.currentOptions().render_indicators) 1 else 0);
            if (self.zen_hide_line_numbers) view.applyLineNumbersOverride(.Off) catch {};
        }
        widget.setThemeColors(if (self.theme.*) |value| value.interface() else null);
    }

    pub fn applyToTab(self: *TextEditorConfiguration, tab: *Tab) void {
        self.applyReadonly(tab);
        if (tab.multi_diff) |multi| {
            if (self.configuration.service) |service| {
                for (0..multi.vtable.count(multi.context)) |entry_index| {
                    const entry = multi.vtable.entry(multi.context, entry_index);
                    const source = entry.item.modified orelse entry.item.original.?;
                    var scratch = std.heap.ArenaAllocator.init(tab.allocator);
                    defer scratch.deinit();
                    const resource = @import("../../../../base/common/stdUri.zig").fsPath(source.uri, scratch.allocator()) catch "";
                    const language = if (source.textModel) |document| document.model.getLanguageId() else null;
                    var options = @import("textDiffEditor.zig").computeConfigurationForResource(service.interface(), .{ .resource = resource, .override_identifier = language });
                    options.original_editable = entry.item.options.original_editable;
                    options.read_only = entry.item.options.read_only;
                    entry.item.updateOptions(options) catch {};
                }
            }
            for (multi.widget.impl.manager.items) |managed| if (managed.binding()) |binding| if (binding.editor) |widget| self.applyToDiffWidget(widget);
            multi.vtable.set_theme_colors(multi.context, self.theme.*);
            return;
        }
        if (tab.diff) |diff| {
            if (self.configuration.service) |service| {
                var scratch = std.heap.ArenaAllocator.init(tab.editor.allocator);
                defer scratch.deinit();
                const resource = @import("../../../../base/common/stdUri.zig").fsPath(diff.widget.modifiedModel().uri(), scratch.allocator()) catch diff.widget.modified_editor.path;
                const options = @import("textDiffEditor.zig").computeConfigurationForResource(service.interface(), .{ .resource = resource, .override_identifier = diff.widget.modified_editor.languageId() });
                if (diff.updateOptions(options) catch false) tab.syncDiffViews();
            }
            const settings = self.reader();
            for ([_]*@import("../../../../editor/browser/widget/codeEditor/codeEditorWidgetTerminal.zig").Editor{ diff.widget.original_editor, diff.widget.modified_editor }, [_]@TypeOf(tab.view){ diff.widget.original_view, diff.widget.modified_view }) |control, view| {
                if (self.tab_focus) |mode| view.bindTabFocus(mode) catch {};
                _ = control.applyEditorSettings(settings, control.languageId(), control.path) catch false;
                _ = view.applyEditorSettings(settings, control.languageId(), control.path) catch false;
                if (self.applyTokenization(control.languageId(), control.path)) control.model.tokenization().resetTokenization();
                control.setLineDecorationsWidth(if (diff.widget.currentOptions().render_indicators) 1 else 0);
            }
            if (self.zen_hide_line_numbers) applyLineNumbers(tab, .Off);
            tab.setThemeColors(self.theme.*);
            return;
        }
        const settings = self.reader();
        const language_id = tab.editor.languageId();
        const resource = tab.editor.path;
        if (self.tab_focus) |mode| tab.view.bindTabFocus(mode) catch {};
        _ = tab.editor.applyEditorSettings(settings, language_id, resource) catch false;
        _ = tab.view.applyEditorSettings(settings, language_id, resource) catch false;
        if (self.applyTokenization(language_id, resource)) tab.editor.model.tokenization().resetTokenization();
        if (tab.text_editor_header) |header| {
            if (self.configuration.service) |service| header.configure(header.context, service);
            tab.view.applyLineNumbersOverride(.Off) catch {};
        } else if (self.zen_hide_line_numbers and !tab.isImage()) {
            tab.view.applyLineNumbersOverride(.Off) catch {};
        }
        if (self.theme.*) |palette| {
            tab.view.setThemeColors(palette.interface());
            if (tab.image_preview) |pane| pane.theme(pane.context, palette);
        }
    }

    fn applyToAllTabs(self: *TextEditorConfiguration) void {
        for (self.part.group_views.items) |pane| {
            for (pane.tabs.items) |tab| self.applyToTab(tab);
        }
    }

    pub fn setZenLineNumbers(self: *TextEditorConfiguration, hidden: bool) void {
        self.zen_hide_line_numbers = hidden;
        self.applyToAllTabs();
        if (hidden) return;
        // Restore the configured value (or the upstream default) even when
        // the key was absent. Search result editors keep their own override.
        const settings = self.reader();
        for (self.part.group_views.items) |pane| {
            for (pane.tabs.items) |tab| {
                if (tab.isImage()) continue;
                const value = if (tab.text_editor_header != null) .Off else terminal_config.lineNumbersSetting(settings, tab.editor.languageId(), tab.editor.path) orelse .On;
                applyLineNumbers(tab, value);
            }
        }
    }

    fn applyLineNumbers(tab: *Tab, value: RenderLineNumbersType) void {
        if (tab.multi_diff) |multi| {
            for (multi.widget.impl.manager.items) |managed| if (managed.binding()) |binding| if (binding.editor) |widget| {
                widget.original_view.applyLineNumbersOverride(value) catch {};
                widget.modified_view.applyLineNumbersOverride(value) catch {};
            };
        } else if (tab.diff) |diff| {
            diff.widget.original_view.applyLineNumbersOverride(value) catch {};
            diff.widget.modified_view.applyLineNumbersOverride(value) catch {};
        } else if (!tab.isImage()) {
            tab.view.applyLineNumbersOverride(value) catch {};
        }
    }
};
