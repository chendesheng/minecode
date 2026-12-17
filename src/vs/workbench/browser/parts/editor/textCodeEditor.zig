// Port of src/vs/workbench/browser/parts/editor/textCodeEditor.ts.
// AbstractTextCodeEditor.createEditorControl constructs CodeEditorWidget
// through the pane's instantiation service. Terminal panes allocate the view
// alongside its document, then bind these services before exposing the pane.
const Editor = @import("../../../../editor/browser/widget/codeEditor/codeEditorWidgetTerminal.zig").Editor;

pub const CodeEditorServices = struct {
    labels: @import("../../../../platform/label/common/label.zig").ILabelService,
    editors: @import("../../../../editor/browser/services/codeEditorService.zig").ICodeEditorService,
    instantiation: *@import("../../../../platform/instantiation/common/instantiationService.zig").InstantiationService,
    keybindings: @import("../../../../editor/browser/services/keybindingDispatch.zig").KeybindingDispatch,
    language_catalog: *const ?*const @import("../../../../editor/common/services/languageCatalog.zig").LanguageCatalog,

    pub fn attach(self: *const CodeEditorServices, editor: *Editor) !void {
        editor.document.label_service = self.labels;
        try editor.attachCodeEditorService(self.editors, self.instantiation);
        editor.attachKeybindingDispatch(self.keybindings);
        if (self.language_catalog.*) |catalog| try editor.applyLanguageCatalog(catalog);
    }
};
