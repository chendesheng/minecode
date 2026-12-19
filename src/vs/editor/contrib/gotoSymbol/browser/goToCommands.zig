// Portable action metadata for
// `src/vs/editor/contrib/gotoSymbol/browser/goToCommands.ts`.
//
// Both commands and the mouse gesture invoke the same navigation actions.
// The active editor and reference labels come from the editor and model
// services. Terminal picker labels use loaded models only. Upstream also
// resolves file previews for unopened resources in the references tree.
const std = @import("std");
const editorExtensions = @import("../../../browser/editorExtensions.zig");

pub const Kind = enum {
    definition,
    declaration,
    type_definition,
    implementation,
    references,
};

pub const ActionDescriptor = struct {
    kind: Kind,
    id: []const u8,
    label: []const u8,
    description: []const u8 = "",
    precondition: ?[]const u8 = null,
    keybinding: ?editorExtensions.Keybinding = null,
    title: []const u8,
    no_result_template: []const u8,
    no_result_generic: []const u8,
    always_show_list: bool = false,
    mute_message: bool = false,
    open_to_side: bool = false,
    open_in_peek: bool = false,
    compact_references: bool = true,

    /// Portable provider dispatch of SymbolNavigationAction's concrete subclasses.
    pub fn getLocationLinks(action: *const ActionDescriptor, arena: std.mem.Allocator, features: *@import("../../../common/services/languageFeaturesService.zig").LanguageFeaturesService, model: *@import("../../../common/model/textModel.zig").TextModel, position: @import("../../../common/core/position.zig").Position) ![]@import("../../../common/languages.zig").LocationLink {
        return action.getLocationLinksWithToken(arena, features, model, position, .None);
    }

    pub fn getLocationLinksWithToken(action: *const ActionDescriptor, arena: std.mem.Allocator, features: *LanguageFeaturesService, model: *TextModel, position: Position, token: CancellationToken) ![]LocationLink {
        const symbols = @import("goToSymbol.zig");
        return switch (action.kind) {
            .definition => try symbols.getDefinitionsAtPosition(arena, &features.definition_provider, model, position, false, token),
            .declaration => try symbols.getDeclarationsAtPosition(arena, &features.declaration_provider, model, position, false, token),
            .type_definition => try symbols.getTypeDefinitionsAtPosition(arena, &features.type_definition_provider, model, position, false, token),
            .implementation => try symbols.getImplementationsAtPosition(arena, &features.implementation_provider, model, position, false, token),
            .references => try symbols.getReferencesAtPosition(arena, &features.reference_provider, model, position, action.compact_references, false, token),
        };
    }
};

pub const definition = ActionDescriptor{
    .kind = .definition,
    .id = "editor.action.revealDefinition",
    .label = "Go to Definition",
    .description = "Go to the definition of the symbol at the cursor.",
    .precondition = "editorHasDefinitionProvider",
    .keybinding = .{ .key = "F12", .weight = .editor_contrib },
    .title = "Definitions",
    .no_result_template = "No definition found for '{s}'",
    .no_result_generic = "No definition found",
};

pub const declaration = ActionDescriptor{
    .kind = .declaration,
    .id = "editor.action.revealDeclaration",
    .label = "Go to Declaration",
    .description = "Go to the declaration of the symbol at the cursor.",
    .precondition = "editorHasDeclarationProvider",
    .title = "Declarations",
    .no_result_template = "No declaration found for '{s}'",
    .no_result_generic = "No declaration found",
};

pub const type_definition = ActionDescriptor{
    .kind = .type_definition,
    .id = "editor.action.goToTypeDefinition",
    .label = "Go to Type Definition",
    .description = "Go to the type definition of the symbol at the cursor.",
    .precondition = "editorHasTypeDefinitionProvider",
    .title = "Type Definitions",
    .no_result_template = "No type definition found for '{s}'",
    .no_result_generic = "No type definition found",
};

pub const implementation = ActionDescriptor{
    .kind = .implementation,
    .id = "editor.action.goToImplementation",
    .label = "Go to Implementations",
    .description = "Go to the implementations of the symbol at the cursor.",
    .precondition = "editorHasImplementationProvider",
    .keybinding = .{ .key = "F12", .ctrl = true, .weight = .editor_contrib },
    .title = "Implementations",
    .no_result_template = "No implementation found for '{s}'",
    .no_result_generic = "No implementation found",
};

pub const go_to_references = ActionDescriptor{
    .kind = .references,
    .id = "editor.action.goToReferences",
    .label = "Go to References",
    .description = "Go to the references of the symbol at the cursor.",
    .precondition = "editorHasReferenceProvider",
    .keybinding = .{ .key = "F12", .shift = true, .weight = .editor_contrib },
    .title = "References",
    .no_result_template = "No references found for '{s}'",
    .no_result_generic = "No references found",
    .compact_references = true,
};

pub const peek_references = ActionDescriptor{
    .kind = .references,
    .id = "editor.action.referenceSearch.trigger",
    .label = "Peek References",
    .description = "Show the references of the symbol at the cursor.",
    .precondition = "editorHasReferenceProvider",
    .title = "References",
    .no_result_template = "No references found for '{s}'",
    .no_result_generic = "No references found",
    .always_show_list = true,
    .compact_references = false,
};

pub const find_references = ActionDescriptor{
    .kind = .references,
    .id = "editor.action.findReferences",
    .label = "Find All References",
    .description = "Find all references of the symbol at the cursor.",
    .precondition = "editorHasReferenceProvider",
    .title = "References",
    .no_result_template = "No references found for '{s}'",
    .no_result_generic = "No references found",
    .always_show_list = true,
    .compact_references = false,
};

fn withNavigationMode(base: ActionDescriptor, id: []const u8, label: []const u8, side: bool, peek: bool) ActionDescriptor {
    var action = base;
    action.id = id;
    action.label = label;
    action.description = "";
    action.keybinding = null;
    action.open_to_side = side;
    action.open_in_peek = peek;
    action.always_show_list = peek;
    return action;
}

pub const definition_aside = withNavigationMode(definition, "editor.action.revealDefinitionAside", "Open Definition to the Side", true, false);
pub const peek_definition = withNavigationMode(definition, "editor.action.peekDefinition", "Peek Definition", false, true);
pub const peek_declaration = withNavigationMode(declaration, "editor.action.peekDeclaration", "Peek Declaration", false, true);
pub const peek_type_definition = withNavigationMode(type_definition, "editor.action.peekTypeDefinition", "Peek Type Definition", false, true);
pub const peek_implementation = withNavigationMode(implementation, "editor.action.peekImplementation", "Peek Implementations", false, true);

pub const actions = [_]ActionDescriptor{
    definition,
    declaration,
    type_definition,
    implementation,
    go_to_references,
    peek_references,
    find_references,
    definition_aside,
    peek_definition,
    peek_declaration,
    peek_type_definition,
    peek_implementation,
};

pub fn find(id: []const u8) ?*const ActionDescriptor {
    for (&actions) |*action| {
        if (std.mem.eql(u8, action.id, id)) return action;
    }
    return null;
}

test "goToCommands: descriptors keep upstream ids and keybindings" {
    try std.testing.expectEqualStrings("editor.action.revealDefinition", definition.id);
    try std.testing.expectEqualStrings("F12", definition.keybinding.?.key);
    try std.testing.expect(definition.keybinding.?.ctrl == false);
    try std.testing.expect(implementation.keybinding.?.ctrl);
    try std.testing.expect(go_to_references.keybinding.?.shift);
    try std.testing.expect(peek_references.always_show_list);
    try std.testing.expect(!peek_references.compact_references);
    try std.testing.expect(find("editor.action.findReferences") != null);
    try std.testing.expect(find("missing.action") == null);
}

const platform_actions = @import("../../../../platform/actions/common/actions.zig");
const ServicesAccessor = @import("../../../../platform/instantiation/common/instantiation.zig").ServicesAccessor;
const QuickInputService = @import("../../../../platform/quickinput/browser/quickInputService.zig").QuickInputService;
const QuickPick = @import("../../../../platform/quickinput/browser/quickInput.zig").QuickPick;
const QuickPickItem = @import("../../../../platform/quickinput/common/quickInput.zig").QuickPickItem;
const Editor = @import("../../../browser/widget/codeEditor/codeEditorWidgetTerminal.zig").Editor;
const LanguageFeaturesService = @import("../../../common/services/languageFeaturesService.zig").LanguageFeaturesService;
const Position = @import("../../../common/core/position.zig").Position;
const Range = @import("../../../common/core/range.zig").Range;
const references_model = @import("referencesModel.zig");
const ReferencesModel = references_model.ReferencesModel;
const std_uri = @import("../../../../base/common/stdUri.zig");
const strings = @import("../../../../base/common/strings.zig");
const Allocator = std.mem.Allocator;
const TextModel = @import("../../../common/model/textModel.zig").TextModel;
const LocationLink = @import("../../../common/languages.zig").LocationLink;
const EditorDocument = @import("../../../browser/widget/codeEditor/codeEditorWidgetTerminal.zig").EditorDocument;
const window_dispatch = @import("../../../../base/common/windowDispatch.zig");
const CancellationToken = @import("../../../../base/common/cancellation.zig").CancellationToken;
const CancellationTokenSource = @import("../../../../base/common/cancellation.zig").CancellationTokenSource;
const RegistryChange = @import("../../../../base/common/event.zig").Emitter(usize);

/// Terminal adapter of SymbolNavigationAction.runEditorCommand. The native
/// picker is used instead of the browser peek widget; resource opening is
/// delegated to the window's code editor service boundary.
/// Arguments of upstream editor.action.goToLocations and its peek alias.
pub const GenericLocationsArgs = struct {
    resource: []const u8,
    position: Position, // UTF-16 at the extension API boundary
    locations: []const LocationLink,
    multiple: enum { peek, goto, goto_and_peek } = .peek,
    no_results_message: ?[]const u8 = null,
    open_in_peek: bool = false,
};

fn genericLocationsInteger(object: std.json.ObjectMap, name: []const u8) ?usize {
    const value = object.get(name) orelse return null;
    if (value != .integer or value.integer < 0) return null;
    return @intCast(value.integer);
}

fn genericLocationsRange(value: std.json.Value) ?Range {
    if (value != .object) return null;
    const object = value.object;
    const start_line = genericLocationsInteger(object, "startLineNumber") orelse return null;
    const start_column = genericLocationsInteger(object, "startColumn") orelse return null;
    const end_line = genericLocationsInteger(object, "endLineNumber") orelse return null;
    const end_column = genericLocationsInteger(object, "endColumn") orelse return null;
    return Range.init(start_line, start_column, end_line, end_column);
}

const ReferencesController = @import("peek/referencesController.zig").ReferencesController;
const resolver = @import("../../../common/services/resolverService.zig");
const SymbolNavigationAnchor = struct {
    model: *TextModel,
    position: Position,
    // The widget belongs to the source editor even for a foreign symbol.
    widget_position: Position,
};

pub const SymbolNavigationActionHost = struct {
    pub const service_id = @import("../../../../platform/instantiation/common/instantiation.zig").ServiceIdentifier(SymbolNavigationActionHost, "symbolNavigationActionHost");

    allocator: Allocator,
    arena: std.heap.ArenaAllocator,
    quick_input: *QuickInputService,
    language_features: *const ?*LanguageFeaturesService,
    editors: *const @import("../../../browser/services/codeEditorService.zig").ICodeEditorService,
    models: @import("../../../common/services/modelService.zig").IModelService,
    workspace: *const @import("../../../../platform/workspace/common/workspace.zig").Workspace,
    pending_locations: ?struct {
        links: []LocationLink,
        multiple: @FieldType(GenericLocationsArgs, "multiple"),
        no_results_message: ?[]const u8,
        open_in_peek: bool,
    } = null,
    pending_references: ?*ReferencesModel = null,
    pending_open_side: bool = false,
    window: ?*window_dispatch.Queue = null,
    pending_navigation: ?*NavigationRequest = null,
    pending_anchor: ?struct {
        request: resolver.ModelReferenceRequest,
        editor: *Editor,
        action: ActionDescriptor,
        position_utf16: Position,
        widget_position: Position,
        dispose: @import("../../../../base/common/event.zig").SignalSubscription,
        model: @import("../../../../base/common/event.zig").SignalSubscription,
    } = null,

    fn activeEditor(self: *SymbolNavigationActionHost) ?*Editor {
        return Editor.fromInterface(self.editors.getFocusedCodeEditor() orelse self.editors.getActiveCodeEditor());
    }

    pub fn deinit(self: *SymbolNavigationActionHost) void {
        self.cancelNavigation();
        if (self.quick_input.handler_context == @as(*anyopaque, self)) self.quick_input.hide();
        self.arena.deinit();
    }

    fn cleanupReferencePicker(context: *anyopaque) void {
        const self: *SymbolNavigationActionHost = @ptrCast(@alignCast(context));
        self.pending_references = null;
        self.pending_open_side = false;
    }

    pub fn actionDescriptors(self: *SymbolNavigationActionHost) [actions.len]platform_actions.Action2 {
        var result: [actions.len]platform_actions.Action2 = undefined;
        inline for (actions, 0..) |action, index| result[index] = self.actionDescriptor(action);
        return result;
    }

    pub fn registerContextMenu(_: *SymbolNavigationActionHost, registry: *platform_actions.MenuRegistry) !void {
        try registry.appendSubmenuItem(platform_actions.menu_ids.EditorContext, .{
            .submenu = platform_actions.menu_ids.EditorContextPeek,
            .title = "Peek",
            .group = "navigation",
            .order = 100,
        });
    }

    // SymbolNavigationAction patches each menu's when clause with its
    // provider precondition. Inlay menus inspect the unfiltered registry.
    fn navigationMenus(comptime action: ActionDescriptor) []const platform_actions.MenuRegistration {
        if (action.open_to_side or std.mem.eql(u8, action.id, find_references.id)) return &.{};
        const Menu = struct {
            const peek = action.open_in_peek or std.mem.eql(u8, action.id, peek_references.id);
            const provider = contextkey.Expr{ .Defined = action.precondition.? };
            const outer = contextkey.Expr{ .Not = "isInEmbeddedEditor" };
            const outside_peek = contextkey.Expr{ .Not = "inReferenceSearchEditor" };
            const when = if (peek or action.kind == .references)
                contextkey.Expr{ .And = @constCast(&[_]*const contextkey.Expr{ &provider, &outside_peek, &outer }) }
            else if (action.kind == .declaration)
                contextkey.Expr{ .And = @constCast(&[_]*const contextkey.Expr{ &provider, &outer }) }
            else
                provider;
            const items = [_]platform_actions.MenuRegistration{.{
                .id = if (peek) platform_actions.menu_ids.EditorContextPeek else platform_actions.menu_ids.EditorContext,
                .group = if (peek) "peek" else "navigation",
                .order = switch (action.kind) {
                    .definition => if (peek) 2 else 1.1,
                    .declaration => if (peek) 3 else 1.3,
                    .type_definition => if (peek) 4 else 1.4,
                    .implementation => if (peek) 5 else 1.45,
                    .references => if (peek) 6 else 1.45,
                },
                .when = &when,
            }};
        };
        return &Menu.items;
    }

    fn actionDescriptor(self: *SymbolNavigationActionHost, comptime action: ActionDescriptor) platform_actions.Action2 {
        return .{
            .command = .{ .id = action.id, .title = action.label, .category = "Go", .tooltip = action.description },
            .f1 = true,
            .keybindings = comptime navigationBindings(action),
            .menus = comptime navigationMenus(action),
            .context = self,
            .run_fn = struct {
                fn run(context: *anyopaque, _: ServicesAccessor) !void {
                    const navigation: *SymbolNavigationActionHost = @ptrCast(@alignCast(context));
                    _ = navigation.runEditorCommand(&action) catch |err| {
                        if (navigation.activeEditor()) |editor| editor.setMessage("Navigation failed: {s}", .{@errorName(err)});
                        return;
                    };
                }
            }.run,
        };
    }

    pub fn referenceActions(self: *SymbolNavigationActionHost) [2]platform_actions.Action2 {
        return .{
            .{ .command = .{ .id = "closeReferenceSearch", .title = "Close Reference Search", .precondition = &reference_visible }, .keybindings = &close_reference_bindings, .context = self, .run_fn = struct {
                fn run(context: *anyopaque, _: ServicesAccessor) !void {
                    const owner: *SymbolNavigationActionHost = @ptrCast(@alignCast(context));
                    const editor = Editor.fromInterface(owner.editors.getActiveCodeEditor()) orelse return;
                    if (editor.getInstantiatedContribution(ReferencesController)) |controller| controller.dismiss();
                }
            }.run },
            .{ .command = .{ .id = "openReference", .title = "Open Reference", .precondition = &reference_visible }, .context = self, .run_fn = struct {
                fn run(context: *anyopaque, _: ServicesAccessor) !void {
                    const owner: *SymbolNavigationActionHost = @ptrCast(@alignCast(context));
                    const editor = Editor.fromInterface(owner.editors.getActiveCodeEditor()) orelse return;
                    if (editor.getInstantiatedContribution(ReferencesController)) |controller| controller.openSelected();
                }
            }.run },
        };
    }

    pub fn genericActions(self: *SymbolNavigationActionHost) [3]platform_actions.Action2 {
        return .{ self.genericAction("editor.action.goToLocations", false), self.genericAction("editor.action.peekLocations", true), self.genericAction("editor.action.showReferences", true) };
    }

    fn genericAction(self: *SymbolNavigationActionHost, comptime id: []const u8, comptime peek: bool) platform_actions.Action2 {
        return .{
            .command = .{ .id = id, .title = if (peek) "Peek Locations" else "Go to Locations" },
            .context = self,
            .run_fn = struct {
                fn run(_: *anyopaque, _: ServicesAccessor) !void {
                    return error.InvalidArgument;
                }
            }.run,
            .run_with_argument_fn = struct {
                fn run(context: *anyopaque, _: ServicesAccessor, argument: @import("../../../../platform/commands/common/commands.zig").CommandArgument) !void {
                    const owner: *SymbolNavigationActionHost = @ptrCast(@alignCast(context));
                    if (argument.as(GenericLocationsArgs)) |typed| {
                        var args = typed.*;
                        if (peek) args.open_in_peek = true;
                        try owner.showLocations(args);
                        return;
                    }
                    const values = argument.jsonArguments() orelse return error.InvalidArgument;
                    if (values.len < 3 or values[1] != .object or values[2] != .array) return error.InvalidArgument;
                    var scratch = std.heap.ArenaAllocator.init(owner.allocator);
                    defer scratch.deinit();
                    const a = scratch.allocator();
                    const resource = try std_uri.resourceKeyFromComponents(a, try std_uri.componentsFromJson(values[0], a));
                    const line = genericLocationsInteger(values[1].object, "lineNumber") orelse return error.InvalidArgument;
                    const column = genericLocationsInteger(values[1].object, "column") orelse return error.InvalidArgument;
                    if (line == 0 or column == 0) return error.InvalidArgument;
                    const links = try a.alloc(LocationLink, values[2].array.items.len);
                    for (values[2].array.items, links) |value, *target| {
                        if (value != .object) return error.InvalidArgument;
                        const uri = value.object.get("uri") orelse return error.InvalidArgument;
                        const range = genericLocationsRange(value.object.get("range") orelse return error.InvalidArgument) orelse return error.InvalidArgument;
                        const selection = if (value.object.get("targetSelectionRange")) |dto| genericLocationsRange(dto) orelse range else range;
                        target.* = .{
                            .uri = try std_uri.resourceKeyFromComponents(a, try std_uri.componentsFromJson(uri, a)),
                            .range = range,
                            .target_selection_range = selection,
                            .range_utf16 = range,
                            .target_selection_range_utf16 = selection,
                        };
                    }
                    try owner.showLocations(.{
                        .resource = resource,
                        .position = Position.init(line, column),
                        .locations = links,
                        .multiple = if (values.len > 3 and values[3] == .string)
                            if (std.mem.eql(u8, values[3].string, "goto"))
                                .goto
                            else if (std.mem.eql(u8, values[3].string, "gotoAndPeek"))
                                .goto_and_peek
                            else
                                .peek
                        else
                            .peek,
                        .no_results_message = if (values.len > 4 and values[4] == .string) values[4].string else null,
                        .open_in_peek = peek or (values.len > 5 and values[5] == .bool and values[5].bool),
                    });
                }
            }.run,
        };
    }

    fn showLocations(self: *SymbolNavigationActionHost, args: GenericLocationsArgs) !void {
        self.cancelNavigation();
        if (self.quick_input.isVisible()) self.quick_input.hide();
        self.pending_references = null;
        _ = self.arena.reset(.retain_capacity);
        const arena = self.arena.allocator();
        const start = Range.fromPositions(args.position, args.position);
        // Command arguments are borrowed until dispatch returns. Retain
        // reference data before openCodeEditor can start an asynchronous read.
        const links = try arena.dupe(LocationLink, args.locations);
        for (links) |*link| link.uri = try arena.dupe(u8, link.uri);
        self.pending_locations = .{
            .links = links,
            .multiple = args.multiple,
            .no_results_message = if (args.no_results_message) |message| try arena.dupe(u8, message) else null,
            .open_in_peek = args.open_in_peek,
        };
        errdefer self.pending_locations = null;
        try self.editors.openCodeEditor(.{
            .resource = try std.Uri.parse(args.resource),
            .selection = start,
            .selection_utf16 = start,
            .on_opened = .{ .context = self, .run = onLocationEditorOpened },
        });
    }

    fn onLocationEditorOpened(ctx: ?*anyopaque, control: @import("../../../browser/editorBrowser.zig").ICodeEditor) void {
        const self: *SymbolNavigationActionHost = @ptrCast(@alignCast(ctx orelse return));
        const editor = Editor.fromInterface(control) orelse return;
        self.showLocationsInEditor(editor) catch |err| {
            if (self.activeEditor()) |active| active.setMessage("Navigation failed: {s}", .{@errorName(err)});
        };
    }

    fn showLocationsInEditor(self: *SymbolNavigationActionHost, editor: *Editor) !void {
        const args = self.pending_locations orelse return;
        self.pending_locations = null;
        const arena = self.arena.allocator();
        const links = args.links;
        if (links.len == 0) {
            if (args.no_results_message) |message| editor.setMessage("{s}", .{message});
            return;
        }
        const descriptor: ActionDescriptor = .{ .kind = .references, .id = "editor.action.goToLocation", .label = "Go to Any Symbol", .title = "Locations", .no_result_template = "No results for '{s}'", .no_result_generic = "No results", .always_show_list = args.open_in_peek };
        if (!args.open_in_peek and args.multiple != .peek) {
            const references = try arena.create(ReferencesModel);
            references.* = try ReferencesModel.init(arena, links, descriptor.title);
            if (references.references.len == 0) return;
            try self.navigateToReference(&references.references[0], false);
            if (args.multiple == .goto or references.references.len < 2) return;
            self.pending_references = references;
            try self.showReferencePicker(self.activeEditor() orelse editor, references, &descriptor);
            return;
        }
        _ = try self.showNavigationResult(editor, &descriptor, editor.modelCursorPosition(), links);
    }

    pub fn runEditorCommand(self: *SymbolNavigationActionHost, action: *const ActionDescriptor) !bool {
        return self.runInEditor(self.activeEditor() orelse return false, action);
    }

    pub fn runInEditor(self: *SymbolNavigationActionHost, editor: *Editor, action: *const ActionDescriptor) !bool {
        if (!editor.hasModel()) return false;
        return self.runAtPosition(editor, action, editor.modelCursorPosition());
    }

    pub fn runAtPosition(self: *SymbolNavigationActionHost, editor: *Editor, action: *const ActionDescriptor, position: Position) !bool {
        self.cancelNavigation();
        if (!editor.hasModel()) return false;
        return self.runAtAnchor(editor, action, .{ .model = editor.model, .position = position, .widget_position = position }, null);
    }

    /// The embedded client supplies an extension position in UTF-16. Wait
    /// for the actual text model before converting it to a byte column.
    pub fn runAtLocation(self: *SymbolNavigationActionHost, editor: *Editor, action: ActionDescriptor, service: resolver.ITextModelService, location: @import("../../../common/languages.zig").Location, widget_position: Position) !void {
        self.cancelNavigation();
        if (!editor.hasModel()) return;
        const dispose = try editor.on_will_dispose.listenSignal(self, cancelAnchor);
        errdefer dispose.dispose();
        const model = try editor.on_will_change_model.listenSignal(self, cancelAnchor);
        errdefer model.dispose();
        const request = try service.createModelReference(try std.Uri.parse(location.uri), .{ .context = self, .complete = anchorResolved });
        self.pending_anchor = .{
            .request = request,
            .editor = editor,
            .action = action,
            .position_utf16 = (location.range_utf16 orelse location.range).getStartPosition(),
            .widget_position = widget_position,
            .dispose = dispose,
            .model = model,
        };
    }

    fn cancelAnchor(self: *SymbolNavigationActionHost) !void {
        self.cancelNavigation();
    }

    fn anchorResolved(context: *anyopaque, result: resolver.ModelReferenceResult) void {
        const self: *SymbolNavigationActionHost = @ptrCast(@alignCast(context));
        const pending = self.pending_anchor orelse unreachable;
        self.pending_anchor = null;
        pending.dispose.dispose();
        pending.model.dispose();
        var reference = switch (result) {
            .failure => |err| return pending.editor.setMessage("Navigation failed: {s}", .{@errorName(err)}),
            .resolved => |value| value,
        };
        if (self.activeEditor() != pending.editor) return reference.dispose();
        const model = reference.object.textEditorModel;
        const line = std.math.clamp(pending.position_utf16.lineNumber, 1, model.getLineCount());
        const content = model.getLineContent(line) catch return reference.dispose();
        const column = @import("../../../../base/common/utf16Position.zig").columnForUtf16Offset(content.items, pending.position_utf16.column);
        content.deinit();
        _ = self.runAtAnchor(pending.editor, &pending.action, .{
            .model = model,
            .position = .init(line, column),
            .widget_position = pending.widget_position,
        }, reference) catch |err| {
            if (self.activeEditor()) |editor| editor.setMessage("Navigation failed: {s}", .{@errorName(err)});
        };
    }

    fn runAtAnchor(self: *SymbolNavigationActionHost, editor: *Editor, action: *const ActionDescriptor, anchor: SymbolNavigationAnchor, owned: ?resolver.ModelReference) !bool {
        var reference = owned;
        defer if (reference) |*ref| ref.dispose();
        const features = self.language_features.* orelse return false;
        if (self.quick_input.isVisible()) self.quick_input.hide();

        self.pending_references = null;
        _ = self.arena.reset(.retain_capacity);
        const arena = self.arena.allocator();

        const model = anchor.model;
        if (self.window) |window| {
            const needs_fiber = switch (action.kind) {
                .definition => try requiresFiber(&features.definition_provider, arena, model),
                .declaration => try requiresFiber(&features.declaration_provider, arena, model),
                .implementation => try requiresFiber(&features.implementation_provider, arena, model),
                .type_definition => try requiresFiber(&features.type_definition_provider, arena, model),
                .references => try requiresFiber(&features.reference_provider, arena, model),
            };
            if (window.scheduler != null and needs_fiber) {
                try self.startNavigation(window, action, editor, features, anchor, reference);
                reference = null;
                return true;
            }
        }
        const links = try action.getLocationLinks(arena, features, model, anchor.position);
        return self.showNavigationResult(editor, action, anchor.widget_position, links);
    }

    fn requiresFiber(registry: anytype, arena: Allocator, model: *TextModel) !bool {
        const providers = try registry.ordered(arena, model, false);
        defer arena.free(providers);
        for (providers) |provider| if (provider.requires_window_fiber) return true;
        return false;
    }

    const NavigationRequest = struct {
        owner: *SymbolNavigationActionHost,
        window: *window_dispatch.Queue,
        document: *EditorDocument,
        anchor: SymbolNavigationAnchor,
        reference: ?resolver.ModelReference,
        editor: *Editor,
        action: ActionDescriptor,
        position: Position,
        version: u32,
        features: *LanguageFeaturesService,
        source: CancellationTokenSource,
        registry: *RegistryChange,
        listener: RegistryChange.ListenerId,
        content_listener: ?usize = null,
        editor_listeners: [3]?@import("../../../../base/common/event.zig").SignalSubscription = @splat(null),
        future: std.Io.Future(anyerror![]LocationLink),
        completion: window_dispatch.Task,

        fn changed(_: usize, self: *NavigationRequest) !void {
            self.source.cancel();
        }

        fn cancelOnChange(self: *NavigationRequest) !void {
            self.source.cancel();
        }

        fn contentChanged(_: @import("../../../common/textModelEvents.zig").InternalModelContentChangeEvent, self: *NavigationRequest) !void {
            self.source.cancel();
        }

        fn editorDisposed(self: *NavigationRequest) !void {
            self.owner.cancelNavigation();
        }

        fn detachEditorListeners(self: *NavigationRequest) void {
            for (&self.editor_listeners) |*listener| {
                if (listener.*) |value| value.dispose();
                listener.* = null;
            }
        }

        fn run(self: *NavigationRequest) anyerror![]LocationLink {
            defer self.completion.post();
            const token = try self.source.token();
            try token.throwIfCancellationRequested();
            return self.action.getLocationLinksWithToken(self.owner.arena.allocator(), self.features, self.anchor.model, self.anchor.position, token);
        }

        fn dispose(self: *NavigationRequest) void {
            self.registry.unlisten(self.listener);
            self.detachEditorListeners();
            if (self.content_listener) |listener| self.document.model.removeDidChangeContentListener(listener);
            self.source.deinit();
            self.completion.schedule(null);
            if (self.reference) |*ref| ref.dispose();
            self.document.release();
            self.owner.allocator.destroy(self);
        }

        fn complete(context: *anyopaque, _: i64, _: bool) bool {
            const self: *NavigationRequest = @ptrCast(@alignCast(context));
            const owner = self.owner;
            owner.pending_navigation = null;
            defer self.dispose();
            const links = self.future.await(self.window.io) catch return false;
            const token = self.source.token() catch return false;
            if (token.isCancellationRequested()) return false;
            const editor = owner.activeEditor() orelse return false;
            if (editor != self.editor or editor.document != self.document or editor.model.getVersionId() != self.version or !editor.modelCursorPosition().equals(self.position)) return false;
            self.detachEditorListeners();
            _ = owner.showNavigationResult(editor, &self.action, self.anchor.widget_position, links) catch |err| {
                if (owner.activeEditor()) |active| active.setMessage("Navigation failed: {s}", .{@errorName(err)});
                return true;
            };
            return true;
        }
    };

    fn startNavigation(self: *SymbolNavigationActionHost, window: *window_dispatch.Queue, action: *const ActionDescriptor, editor: *Editor, features: *LanguageFeaturesService, anchor: SymbolNavigationAnchor, reference: ?resolver.ModelReference) !void {
        const registry = switch (action.kind) {
            .definition => &features.definition_provider.on_did_change,
            .declaration => &features.declaration_provider.on_did_change,
            .implementation => &features.implementation_provider.on_did_change,
            .type_definition => &features.type_definition_provider.on_did_change,
            .references => &features.reference_provider.on_did_change,
        };
        const request = try self.allocator.create(NavigationRequest);
        errdefer self.allocator.destroy(request);
        var source = try CancellationTokenSource.init(self.allocator);
        errdefer source.deinit();
        editor.document.retain();
        errdefer editor.document.release();
        request.* = .{
            .owner = self,
            .window = window,
            .document = editor.document,
            .editor = editor,
            .action = action.*,
            .anchor = anchor,
            .reference = reference,
            .position = editor.modelCursorPosition(),
            .version = editor.model.getVersionId(),
            .features = features,
            .source = source,
            .registry = registry,
            .listener = undefined,
            .future = undefined,
            .completion = .{ .queue = window, .context = request, .run = NavigationRequest.complete, .progress = true },
        };
        request.listener = try registry.listen(request, NavigationRequest.changed);
        errdefer registry.unlisten(request.listener);
        request.content_listener = try editor.model.onDidChangeContentWithContextId(request, NavigationRequest.contentChanged);
        errdefer editor.model.removeDidChangeContentListener(request.content_listener.?);
        errdefer request.detachEditorListeners();
        request.editor_listeners[0] = try editor.on_did_change_cursor_position.listenSignal(request, NavigationRequest.cancelOnChange);
        request.editor_listeners[1] = try editor.on_will_change_model.listenSignal(request, NavigationRequest.cancelOnChange);
        request.editor_listeners[2] = try editor.on_will_dispose.listenSignal(request, NavigationRequest.editorDisposed);
        request.future = try window.io.concurrent(NavigationRequest.run, .{request});
        self.pending_navigation = request;
    }

    fn cancelNavigation(self: *SymbolNavigationActionHost) void {
        if (self.pending_anchor) |pending| {
            self.pending_anchor = null;
            pending.dispose.dispose();
            pending.model.dispose();
            pending.request.cancel();
        }
        self.pending_locations = null;
        const request = self.pending_navigation orelse return;
        self.pending_navigation = null;
        request.completion.detach();
        request.source.cancel();
        _ = request.future.cancel(request.window.io) catch &.{};
        request.dispose();
    }

    fn showNavigationResult(self: *SymbolNavigationActionHost, editor: *Editor, action: *const ActionDescriptor, position: Position, links: []LocationLink) !bool {
        const arena = self.arena.allocator();
        const references = try arena.create(ReferencesModel);
        references.* = try ReferencesModel.init(arena, links, action.title);
        if (references.references.len == 0) {
            if (!action.mute_message) self.setNoResultMessage(editor, action.kind, position);
            return false;
        }
        if (action.open_in_peek) {
            if (editor.getContribution(ReferencesController)) |controller| {
                const unique = try arena.alloc(LocationLink, references.references.len);
                for (unique, references.references) |*link, reference| link.* = reference.link;
                controller.show(unique, position, action.title);
                return true;
            }
        }
        if (references.references.len == 1 and !action.always_show_list) {
            self.navigateToReference(&references.references[0], action.open_to_side) catch |err| {
                editor.setMessage("Navigation failed: {s}", .{@errorName(err)});
                return false;
            };
            return true;
        }

        self.pending_references = references;
        self.pending_open_side = action.open_to_side;
        self.showReferencePicker(editor, references, action) catch |err| {
            self.pending_references = null;
            editor.setMessage("References failed: {s}", .{@errorName(err)});
            return false;
        };
        return true;
    }

    fn showReferencePicker(
        self: *SymbolNavigationActionHost,
        editor: *Editor,
        references: *ReferencesModel,
        action: *const ActionDescriptor,
    ) !void {
        const arena = self.arena.allocator();
        const current_uri = try std_uri.resourceKey(arena, editor.model.uri());
        const current_reference = references.referenceAt(current_uri, editor.modelCursorPosition());

        var items: std.ArrayList(QuickPickItem) = .empty;
        var active_id: ?[]const u8 = null;
        var index: usize = 0;
        for (references.groups) |*group| {
            const path = pathForUri(arena, group.uri);
            const basename = std.fs.path.basename(path);
            const separator_label = try std.fmt.allocPrint(arena, "{s} ({d})", .{ basename, group.children.len });
            try items.append(arena, .{ .separator = .{ .label = separator_label } });

            const description = if (self.workspace.getFolder(path)) |folder|
                @import("../../../../base/common/extpath.zig").relativeToRoot(path, folder.resource) orelse path
            else
                path;
            for (group.children) |*reference| {
                const id = try std.fmt.allocPrint(arena, "ref:{d}", .{index});
                const label = try self.referenceItemLabel(arena, reference);
                try items.append(arena, .{ .item = .{
                    .id = id,
                    .label = label,
                    .description = description,
                } });
                if (current_reference != null and current_reference.? == reference) active_id = id;
                index += 1;
            }
        }

        self.quick_input.showPick(
            items.items,
            .{ .placeholder = action.title, .active_id = active_id, .cleanup = cleanupReferencePicker, .cleanup_context = self },
            onReferencePick,
            self,
        ) catch |err| {
            self.pending_references = null;
            editor.setMessage("References failed: {s}", .{@errorName(err)});
        };
    }

    fn referenceItemLabel(self: *SymbolNavigationActionHost, allocator: Allocator, reference: *const references_model.OneReference) ![]u8 {
        const path = pathForUri(allocator, reference.uri());
        const basename = std.fs.path.basename(path);
        const range = reference.range();
        var preview: []const u8 = "";
        const resource = std.Uri.parse(reference.uri()) catch null;
        if (if (resource) |uri| self.models.getModel(uri) else null) |input| {
            const line = input.textEditorModel.getLineContent(range.startLineNumber) catch null;
            if (line) |value| {
                var owned_line = value;
                defer owned_line.deinit();
                const trimmed = std.mem.trim(u8, owned_line.items, " \t\r");
                preview = try allocator.dupe(u8, strings.safeUtf8Prefix(trimmed, 60));
            }
        }
        if (preview.len > 0) {
            return std.fmt.allocPrint(allocator, "{s}:{d}:{d}  {s}", .{
                basename,
                range.startLineNumber,
                range.startColumn,
                preview,
            });
        }
        return std.fmt.allocPrint(allocator, "{s}:{d}:{d}", .{
            basename,
            range.startLineNumber,
            range.startColumn,
        });
    }

    fn navigateToReference(self: *SymbolNavigationActionHost, reference: *const references_model.OneReference, side: bool) !void {
        const link = reference.link;
        const range = if (link.is_location_link) link.target_selection_range else link.range;
        const utf16 = if (link.is_location_link) link.target_selection_range_utf16 else link.range_utf16;
        try self.editors.openCodeEditor(.{
            .resource = try std.Uri.parse(link.uri),
            .selection = range.collapseToStart(),
            .selection_utf16 = if (utf16) |selection| selection.collapseToStart() else null,
            .selection_source = .JUMP,
            .side_by_side = side,
        });
    }

    fn setNoResultMessage(self: *SymbolNavigationActionHost, editor: *Editor, kind: Kind, position: Position) void {
        _ = self;
        const word = editor.model.getWordAtPosition(position);
        if (word) |value| {
            var owned = value;
            defer owned.deinit();
            switch (kind) {
                .definition => editor.setMessage("No definition found for '{s}'", .{owned.word.items}),
                .declaration => editor.setMessage("No declaration found for '{s}'", .{owned.word.items}),
                .type_definition => editor.setMessage("No type definition found for '{s}'", .{owned.word.items}),
                .implementation => editor.setMessage("No implementation found for '{s}'", .{owned.word.items}),
                .references => editor.setMessage("No references found for '{s}'", .{owned.word.items}),
            }
        } else {
            switch (kind) {
                .definition => editor.setMessage("No definition found", .{}),
                .declaration => editor.setMessage("No declaration found", .{}),
                .type_definition => editor.setMessage("No type definition found", .{}),
                .implementation => editor.setMessage("No implementation found", .{}),
                .references => editor.setMessage("No references found", .{}),
            }
        }
    }

    fn onReferencePick(context: *anyopaque, picker: *QuickPick) anyerror!void {
        const self: *SymbolNavigationActionHost = @ptrCast(@alignCast(context));
        const model = self.pending_references orelse return;
        const item = picker.selectedItem() orelse picker.activeItem() orelse return;
        self.pending_references = null;
        const index = itemIndex(item.id, "ref:") orelse return;
        if (index >= model.references.len) return;
        ReferencesController.openReference(self.editors, model.references[index].link, self.pending_open_side, true) catch |err| {
            if (self.activeEditor()) |editor| editor.setMessage("Navigation failed: {s}", .{@errorName(err)});
        };
    }
};

fn pathForUri(allocator: Allocator, uri: []const u8) []const u8 {
    const parsed = std.Uri.parse(uri) catch return uri;
    if (!std.mem.eql(u8, parsed.scheme, "file")) return uri;
    return std_uri.fsPath(parsed, allocator) catch uri;
}

fn itemIndex(id: []const u8, prefix: []const u8) ?usize {
    if (!std.mem.startsWith(u8, id, prefix)) return null;
    return std.fmt.parseInt(usize, id[prefix.len..], 10) catch null;
}

const key_codes = @import("../../../../base/common/keyCodes.zig");
const bindings = @import("../../../../platform/keybinding/common/keybindingsRegistry.zig");
const contextkey = @import("../../../../platform/contextkey/common/contextkey.zig");
const text_focus = contextkey.Expr{ .Defined = "editorTextFocus" };
const reference_visible = contextkey.Expr{ .Defined = "referenceSearchVisible" };

const stable_peek_disabled = contextkey.Expr{ .Not = "config.editor.stablePeek" };
const input_not_focused = contextkey.Expr{ .Not = "inputFocus" };
const close_focus = contextkey.Expr{ .Or = @constCast(&[_]*const contextkey.Expr{ &text_focus, &input_not_focused }) };
const close_when = contextkey.Expr{ .And = @constCast(&[_]*const contextkey.Expr{ &reference_visible, &stable_peek_disabled, &close_focus }) };
const close_reference_bindings = [_]bindings.IKeybindingRule{.{
    .id = "closeReferenceSearch",
    .weight = @backingInt(bindings.KeybindingWeight.WorkbenchContrib) + 50,
    .when = &close_when,
    .bindings = .{ .primary = @backingInt(key_codes.KeyCode.Escape), .secondary = &.{key_codes.KeyMod.Shift | @backingInt(key_codes.KeyCode.Escape)} },
}};

fn navigationBindings(comptime action: ActionDescriptor) []const bindings.IKeybindingRule {
    if (action.open_to_side) return &.{.{ .id = action.id, .weight = @backingInt(bindings.KeybindingWeight.EditorContrib), .when = &text_focus, .bindings = .{ .primary = key_codes.KeyChord(key_codes.KeyMod.CtrlCmd | @backingInt(key_codes.KeyCode.KeyK), @backingInt(key_codes.KeyCode.F12)) } }};
    if (action.open_in_peek and action.kind == .definition) return &.{.{ .id = action.id, .weight = @backingInt(bindings.KeybindingWeight.EditorContrib), .when = &text_focus, .bindings = .{ .primary = key_codes.KeyMod.Alt | @backingInt(key_codes.KeyCode.F12), .linux = .{ .primary = key_codes.KeyMod.CtrlCmd | key_codes.KeyMod.Shift | @backingInt(key_codes.KeyCode.F10) } } }};
    if (action.open_in_peek and action.kind == .implementation) return &.{.{ .id = action.id, .weight = @backingInt(bindings.KeybindingWeight.EditorContrib), .when = &text_focus, .bindings = .{ .primary = key_codes.KeyMod.CtrlCmd | key_codes.KeyMod.Shift | @backingInt(key_codes.KeyCode.F12) } }};
    return &.{};
}
