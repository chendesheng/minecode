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
const Editor = @import("../../../browser/widget/codeEditor/codeEditorWidgetTerminal.zig").Editor;
const LanguageFeaturesService = @import("../../../common/services/languageFeaturesService.zig").LanguageFeaturesService;
const Position = @import("../../../common/core/position.zig").Position;
const Range = @import("../../../common/core/range.zig").Range;
const references_model = @import("referencesModel.zig");
const ReferencesModel = references_model.ReferencesModel;
const std_uri = @import("../../../../base/common/stdUri.zig");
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
    text_model_service: ?resolver.ITextModelService = null,
    workspace: *const @import("../../../../platform/workspace/common/workspace.zig").Workspace,
    pending_locations: ?struct {
        links: []LocationLink,
        position: Position,
        multiple: @FieldType(GenericLocationsArgs, "multiple"),
        no_results_message: ?[]const u8,
        open_in_peek: bool,
        editor: ?*Editor = null,
        conversion_index: usize = 0,
        conversion_request: ?resolver.ModelReferenceRequest = null,
    } = null,
    alternative_chain: [8][]const u8 = undefined,
    alternative_chain_len: usize = 0,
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
            .command = .{
                .id = action.id,
                .title = action.label,
                .category = "Go",
                .tooltip = action.description,
                .precondition = comptime providerPrecondition(action),
            },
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

    fn providerPrecondition(comptime action: ActionDescriptor) ?*const contextkey.Expr {
        const name = action.precondition orelse return null;
        const Holder = struct {
            const value = contextkey.Expr{ .Defined = name };
        };
        return &Holder.value;
    }

    pub fn referenceActions(self: *SymbolNavigationActionHost) [7]platform_actions.Action2 {
        return .{
            .{ .command = .{ .id = "closeReferenceSearch", .title = "Close Reference Search", .precondition = &reference_visible }, .keybindings = &close_reference_bindings, .context = self, .run_fn = struct {
                fn run(context: *anyopaque, _: ServicesAccessor) !void {
                    const owner: *SymbolNavigationActionHost = @ptrCast(@alignCast(context));
                    const editor = ReferencesController.outerEditor(owner.editors.*) orelse return;
                    if (ReferencesController.fromEditor(editor)) |controller| controller.closeReferenceSearch();
                }
            }.run },
            .{ .command = .{ .id = "togglePeekWidgetFocus", .title = "Switch Focus Between Editor and Peek", .precondition = &ref_or_peek_when }, .keybindings = &toggle_focus_bindings, .context = self, .run_fn = struct {
                fn run(context: *anyopaque, _: ServicesAccessor) !void {
                    const owner: *SymbolNavigationActionHost = @ptrCast(@alignCast(context));
                    const editor = ReferencesController.outerEditor(owner.editors.*) orelse return;
                    if (ReferencesController.fromEditor(editor)) |controller| controller.changeFocusBetweenPreviewAndReferences();
                }
            }.run },
            .{ .command = .{ .id = "goToNextReference", .title = "Go to Next Reference", .precondition = &ref_or_peek_when }, .keybindings = &next_reference_bindings, .context = self, .run_fn = struct {
                fn run(context: *anyopaque, _: ServicesAccessor) !void {
                    const owner: *SymbolNavigationActionHost = @ptrCast(@alignCast(context));
                    const editor = ReferencesController.outerEditor(owner.editors.*) orelse return;
                    if (ReferencesController.fromEditor(editor)) |controller| controller.goToNextOrPreviousReference(true);
                }
            }.run },
            .{ .command = .{ .id = "goToPreviousReference", .title = "Go to Previous Reference", .precondition = &ref_or_peek_when }, .keybindings = &previous_reference_bindings, .context = self, .run_fn = struct {
                fn run(context: *anyopaque, _: ServicesAccessor) !void {
                    const owner: *SymbolNavigationActionHost = @ptrCast(@alignCast(context));
                    const editor = ReferencesController.outerEditor(owner.editors.*) orelse return;
                    if (ReferencesController.fromEditor(editor)) |controller| controller.goToNextOrPreviousReference(false);
                }
            }.run },
            .{ .command = .{ .id = "revealReference", .title = "Reveal Reference", .precondition = &reference_visible }, .keybindings = &reveal_reference_bindings, .context = self, .run_fn = struct {
                fn run(context: *anyopaque, _: ServicesAccessor) !void {
                    const owner: *SymbolNavigationActionHost = @ptrCast(@alignCast(context));
                    const editor = ReferencesController.outerEditor(owner.editors.*) orelse return;
                    const controller = ReferencesController.fromEditor(editor) orelse return;
                    const reference = controller.getFocusedReference() orelse return;
                    controller.revealReference(reference);
                }
            }.run },
            .{ .command = .{ .id = "openReferenceToSide", .title = "Open Reference to the Side", .precondition = &reference_visible }, .keybindings = &open_reference_side_bindings, .context = self, .run_fn = struct {
                fn run(context: *anyopaque, _: ServicesAccessor) !void {
                    const owner: *SymbolNavigationActionHost = @ptrCast(@alignCast(context));
                    const editor = ReferencesController.outerEditor(owner.editors.*) orelse return;
                    if (ReferencesController.fromEditor(editor)) |controller| controller.openSelectedToSide();
                }
            }.run },
            .{ .command = .{ .id = "openReference", .title = "Open Reference", .precondition = &reference_visible }, .context = self, .run_fn = struct {
                fn run(context: *anyopaque, _: ServicesAccessor) !void {
                    const owner: *SymbolNavigationActionHost = @ptrCast(@alignCast(context));
                    const editor = ReferencesController.outerEditor(owner.editors.*) orelse return;
                    if (ReferencesController.fromEditor(editor)) |controller| controller.openSelected();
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
        _ = self.arena.reset(.retain_capacity);
        const arena = self.arena.allocator();
        // Command arguments are borrowed until dispatch returns. Retain
        // reference data before openCodeEditor can start an asynchronous read.
        const links = try arena.dupe(LocationLink, args.locations);
        for (links) |*link| link.uri = try arena.dupe(u8, link.uri);
        self.pending_locations = .{
            .links = links,
            .position = args.position,
            .multiple = args.multiple,
            .no_results_message = if (args.no_results_message) |message| try arena.dupe(u8, message) else null,
            .open_in_peek = args.open_in_peek,
        };
        errdefer self.pending_locations = null;
        try self.editors.openCodeEditor(.{
            .resource = try std.Uri.parse(args.resource),
            .on_opened = .{ .context = self, .run = onLocationEditorOpened },
        });
    }

    fn onLocationEditorOpened(ctx: ?*anyopaque, control: @import("../../../browser/editorBrowser.zig").ICodeEditor) void {
        const self: *SymbolNavigationActionHost = @ptrCast(@alignCast(ctx orelse return));
        const editor = Editor.fromInterface(control) orelse return;
        const pending = if (self.pending_locations) |*value| value else return;
        pending.editor = editor;
        self.advanceLocationConversion();
    }

    /// Converts UTF-16 location ranges against each target model. Unopened
    /// target models are resolved asynchronously through ITextModelService.
    fn advanceLocationConversion(self: *SymbolNavigationActionHost) void {
        while (true) {
            const pending = if (self.pending_locations) |*value| value else return;
            if (pending.conversion_index >= pending.links.len) {
                self.finishLocationsInEditor();
                return;
            }
            const link = &pending.links[pending.conversion_index];
            const parsed = std.Uri.parse(link.uri) catch {
                pending.conversion_index += 1;
                continue;
            };
            if (self.models.getModel(parsed)) |resolved| {
                convertLocationLinkToUtf8(link, resolved.textEditorModel);
                pending.conversion_index += 1;
                continue;
            }
            if (pending.editor) |editor| {
                if (@import("../../../common/model.zig").uriEql(parsed, editor.model.uri())) {
                    convertLocationLinkToUtf8(link, editor.model);
                    pending.conversion_index += 1;
                    continue;
                }
            }
            const service = self.text_model_service orelse {
                pending.conversion_index += 1;
                continue;
            };
            const request = service.createModelReference(parsed, .{ .context = self, .complete = onLocationModelResolved }) catch {
                pending.conversion_index += 1;
                continue;
            };
            pending.conversion_request = request;
            return;
        }
    }

    fn onLocationModelResolved(context: *anyopaque, result: resolver.ModelReferenceResult) void {
        const self: *SymbolNavigationActionHost = @ptrCast(@alignCast(context));
        const pending = if (self.pending_locations) |*value| value else {
            switch (result) {
                .resolved => |reference| {
                    var owned = reference;
                    owned.dispose();
                },
                .failure => {},
            }
            return;
        };
        pending.conversion_request = null;
        switch (result) {
            .resolved => |reference| {
                var resolved = reference;
                defer resolved.dispose();
                convertLocationLinkToUtf8(&pending.links[pending.conversion_index], resolved.object.textEditorModel);
                pending.conversion_index += 1;
                self.advanceLocationConversion();
            },
            .failure => {
                pending.conversion_index += 1;
                self.advanceLocationConversion();
            },
        }
    }

    fn finishLocationsInEditor(self: *SymbolNavigationActionHost) void {
        self.finishLocationsInEditorChecked() catch |err| {
            if (self.activeEditor()) |active| active.setMessage("Navigation failed: {s}", .{@errorName(err)});
        };
    }

    fn finishLocationsInEditorChecked(self: *SymbolNavigationActionHost) !void {
        const args = self.pending_locations orelse return;
        self.pending_locations = null;
        const editor = args.editor orelse return;
        const links = args.links;
        const model_line_count = editor.model.getLineCount();
        const line_number = std.math.clamp(args.position.lineNumber, 1, model_line_count);
        var line_content = editor.model.getLineContent(line_number) catch return;
        const line_column = @import("../../../../base/common/utf16Position.zig").columnForUtf16Offset(line_content.items, args.position.column);
        line_content.deinit();
        const position = Position.init(line_number, line_column);
        editor.setCursorPosition(position) catch {};
        _ = editor.revealRange(Range.fromPositions(position, position), .CenterIfOutsideViewport);
        if (links.len == 0) {
            if (args.no_results_message) |message| editor.setMessage("{s}", .{message});
            return;
        }
        const widget_range = Range.fromPositions(position, position);
        const model = try ReferencesModel.init(self.allocator, links, "Locations");
        var owned = true;
        defer if (owned) model.deinit();
        if (args.open_in_peek) {
            const controller = editor.getContribution(ReferencesController) orelse return;
            owned = false;
            controller.toggleWidget(widget_range, model, true);
            return;
        }
        switch (args.multiple) {
            .goto => {
                const next = model.firstReference() orelse return;
                try self.navigateToReference(next, false);
            },
            .peek => {
                if (model.references.len > 1) {
                    const controller = editor.getContribution(ReferencesController) orelse return;
                    owned = false;
                    controller.toggleWidget(widget_range, model, false);
                } else {
                    const next = model.firstReference() orelse return;
                    try self.navigateToReference(next, false);
                }
            },
            .goto_and_peek => {
                const next = model.firstReference() orelse return;
                if (model.references.len == 1) {
                    try self.navigateToReference(next, false);
                    return;
                }
                owned = false;
                if (!(self.openReferenceAndPeek(editor, next, false, model, false) catch |err| {
                    model.deinit();
                    return err;
                })) model.deinit();
            },
        }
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
        if (self.pending_locations) |*pending| {
            if (pending.conversion_request) |request| request.cancel();
        }
        self.pending_locations = null;
        const request = self.pending_navigation orelse return;
        self.pending_navigation = null;
        request.completion.detach();
        request.source.cancel();
        _ = request.future.cancel(request.window.io) catch &.{};
        request.dispose();
    }

    fn showNavigationResult(self: *SymbolNavigationActionHost, editor: *Editor, action: *const ActionDescriptor, position: Position, links: []LocationLink) anyerror!bool {
        const model = try ReferencesModel.init(self.allocator, links, action.title);
        var owned = true;
        defer if (owned) model.deinit();
        if (model.references.len == 0) {
            if (!action.mute_message) self.setNoResultMessage(editor, action.kind, position);
            return false;
        }
        const widget_range = Range.fromPositions(position, position);
        // `editor.action.findReferences` is the reference-search command; it
        // always opens the reference widget in non-peek mode, even for one
        // reference.
        if (std.mem.eql(u8, action.id, find_references.id)) {
            const controller = editor.getContribution(ReferencesController) orelse return false;
            owned = false;
            controller.toggleWidget(widget_range, model, false);
            return true;
        }
        const preference = gotoLocationPreference(editor, action.kind);
        // A single result at the current position runs the configured
        // alternative command (for example Definition -> Go to References).
        if (model.references.len == 1 and self.alternative_chain_len < self.alternative_chain.len) {
            if (editor.hasModel()) {
                const key = try std_uri.resourceKey(self.arena.allocator(), editor.model.uri());
                const cursor = editor.modelCursorPosition();
                if (model.referenceAt(key, cursor) != null) {
                    if (alternativeCommand(editor, action.kind)) |alt_id| {
                        if (!self.isAlternativeActive(alt_id) and !std.mem.eql(u8, alt_id, action.id)) {
                            if (find(alt_id)) |alt_action| {
                                self.alternative_chain[self.alternative_chain_len] = action.id;
                                self.alternative_chain_len += 1;
                                defer self.alternative_chain_len -= 1;
                                return self.runInEditor(editor, alt_action);
                            }
                        }
                    }
                }
            }
        }
        if (action.open_in_peek or (preference == .peek and model.references.len > 1)) {
            const controller = editor.getContribution(ReferencesController) orelse return false;
            owned = false;
            controller.toggleWidget(widget_range, model, action.open_in_peek);
            return true;
        }
        const next = model.firstReference() orelse return false;
        const peek_after_goto = model.references.len > 1 and preference == .goto_and_peek;
        if (peek_after_goto) {
            owned = false;
            return self.openReferenceAndPeek(editor, next, action.open_to_side, model, false) catch |err| {
                model.deinit();
                editor.setMessage("Navigation failed: {s}", .{@errorName(err)});
                return false;
            };
        }
        self.navigateToReference(next, action.open_to_side) catch |err| {
            editor.setMessage("Navigation failed: {s}", .{@errorName(err)});
            return false;
        };
        return true;
    }

    fn isAlternativeActive(self: *const SymbolNavigationActionHost, id: []const u8) bool {
        for (self.alternative_chain[0..self.alternative_chain_len]) |active| {
            if (std.mem.eql(u8, active, id)) return true;
        }
        return false;
    }

    const PendingPeekOpen = struct {
        allocator: Allocator,
        model: *ReferencesModel,
        peek_mode: bool,
    };

    fn openReferenceAndPeek(
        self: *SymbolNavigationActionHost,
        editor: *Editor,
        reference: *const references_model.OneReference,
        side_by_side: bool,
        model: *ReferencesModel,
        peek_mode: bool,
    ) !bool {
        _ = editor;
        const link = reference.link;
        const range = if (link.is_location_link) link.target_selection_range else link.range;
        const pending = try self.allocator.create(PendingPeekOpen);
        errdefer self.allocator.destroy(pending);
        pending.* = .{ .allocator = self.allocator, .model = model, .peek_mode = peek_mode };
        self.editors.openCodeEditor(.{
            .resource = try std.Uri.parse(link.uri),
            .selection = range.collapseToStart(),
            .selection_source = .JUMP,
            .side_by_side = side_by_side,
            .on_opened = .{ .context = pending, .run = onPeekTargetOpened },
        }) catch |err| {
            self.allocator.destroy(pending);
            return err;
        };
        return true;
    }

    fn onPeekTargetOpened(context: ?*anyopaque, control: @import("../../../browser/editorBrowser.zig").ICodeEditor) void {
        const pending: *PendingPeekOpen = @ptrCast(@alignCast(context orelse return));
        const allocator = pending.allocator;
        defer allocator.destroy(pending);
        const editor = Editor.fromInterface(control) orelse {
            pending.model.deinit();
            return;
        };
        const controller = editor.getContribution(ReferencesController) orelse {
            pending.model.deinit();
            return;
        };
        const position = editor.modelCursorPosition();
        controller.toggleWidget(Range.fromPositions(position, position), pending.model, pending.peek_mode);
    }

    fn navigateToReference(self: *SymbolNavigationActionHost, reference: *const references_model.OneReference, side: bool) !void {
        const link = reference.link;
        const range = if (link.is_location_link) link.target_selection_range else link.range;
        try self.editors.openCodeEditor(.{
            .resource = try std.Uri.parse(link.uri),
            .selection = range.collapseToStart(),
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
};

fn utf16RangeToUtf8(model: *TextModel, range: Range) Range {
    const start_line = std.math.clamp(range.startLineNumber, 1, model.getLineCount());
    const end_line = std.math.clamp(range.endLineNumber, 1, model.getLineCount());
    var start_content = model.getLineContent(start_line) catch return range;
    defer start_content.deinit();
    var end_content = model.getLineContent(end_line) catch return range;
    defer end_content.deinit();
    return Range.init(
        start_line,
        @import("../../../../base/common/utf16Position.zig").columnForUtf16Offset(start_content.items, range.startColumn),
        end_line,
        @import("../../../../base/common/utf16Position.zig").columnForUtf16Offset(end_content.items, range.endColumn),
    );
}

fn convertLocationLinkToUtf8(link: *LocationLink, model: *TextModel) void {
    link.range = utf16RangeToUtf8(model, link.range);
    link.target_selection_range = utf16RangeToUtf8(model, link.target_selection_range);
    link.range_utf16 = null;
    link.target_selection_range_utf16 = null;
}

const key_codes = @import("../../../../base/common/keyCodes.zig");
const bindings = @import("../../../../platform/keybinding/common/keybindingsRegistry.zig");
const contextkey = @import("../../../../platform/contextkey/common/contextkey.zig");
const configuration_mod = @import("../../../../platform/configuration/common/configuration.zig");
const text_focus = contextkey.Expr{ .Defined = "editorTextFocus" };
const reference_visible = contextkey.Expr{ .Defined = "referenceSearchVisible" };
const in_peek_editor = contextkey.Expr{ .Defined = "inReferenceSearchEditor" };
// Terminal adaptation: the reference tree is not registered with the
// workbench list service, so the widget owns this focus key in place of
// WorkbenchListFocusContextKey plus the tree collapse/expand predicates.
const reference_tree_focus = contextkey.Expr{ .Defined = "referenceTreeFocus" };
const ref_or_peek_when = contextkey.Expr{ .Or = @constCast(&[_]*const contextkey.Expr{ &reference_visible, &in_peek_editor }) };
const reference_tree_when = contextkey.Expr{ .And = @constCast(&[_]*const contextkey.Expr{ &reference_visible, &reference_tree_focus }) };

const stable_peek_disabled = contextkey.Expr{ .Not = "config.editor.stablePeek" };
const input_not_focused = contextkey.Expr{ .Not = "inputFocus" };
const close_focus = contextkey.Expr{ .Or = @constCast(&[_]*const contextkey.Expr{ &text_focus, &input_not_focused }) };
const close_when = contextkey.Expr{ .And = @constCast(&[_]*const contextkey.Expr{ &reference_visible, &stable_peek_disabled, &close_focus }) };
const close_embedded_when = contextkey.Expr{ .And = @constCast(&[_]*const contextkey.Expr{ &in_peek_editor, &stable_peek_disabled }) };
const close_reference_bindings = [_]bindings.IKeybindingRule{
    .{
        .id = "closeReferenceSearch",
        .weight = @backingInt(bindings.KeybindingWeight.EditorContrib) - 101,
        .when = &close_embedded_when,
        .bindings = .{ .primary = @backingInt(key_codes.KeyCode.Escape), .secondary = &.{key_codes.KeyMod.Shift | @backingInt(key_codes.KeyCode.Escape)} },
    },
    .{
        .id = "closeReferenceSearch",
        .weight = @backingInt(bindings.KeybindingWeight.WorkbenchContrib) + 50,
        .when = &close_when,
        .bindings = .{ .primary = @backingInt(key_codes.KeyCode.Escape), .secondary = &.{key_codes.KeyMod.Shift | @backingInt(key_codes.KeyCode.Escape)} },
    },
};
const toggle_focus_bindings = [_]bindings.IKeybindingRule{.{
    .id = "togglePeekWidgetFocus",
    .weight = @backingInt(bindings.KeybindingWeight.EditorContrib),
    .when = &ref_or_peek_when,
    .bindings = .{ .primary = key_codes.KeyChord(key_codes.KeyMod.CtrlCmd | @backingInt(key_codes.KeyCode.KeyK), @backingInt(key_codes.KeyCode.F2)) },
}};
const next_reference_bindings = [_]bindings.IKeybindingRule{.{
    .id = "goToNextReference",
    .weight = @backingInt(bindings.KeybindingWeight.EditorContrib) - 10,
    .when = &ref_or_peek_when,
    .bindings = .{ .primary = @backingInt(key_codes.KeyCode.F4), .secondary = &.{@backingInt(key_codes.KeyCode.F12)} },
}};
const previous_reference_bindings = [_]bindings.IKeybindingRule{.{
    .id = "goToPreviousReference",
    .weight = @backingInt(bindings.KeybindingWeight.EditorContrib) - 10,
    .when = &ref_or_peek_when,
    .bindings = .{ .primary = key_codes.KeyMod.Shift | @backingInt(key_codes.KeyCode.F4), .secondary = &.{key_codes.KeyMod.Shift | @backingInt(key_codes.KeyCode.F12)} },
}};
const reveal_reference_bindings = [_]bindings.IKeybindingRule{.{
    .id = "revealReference",
    .weight = @backingInt(bindings.KeybindingWeight.WorkbenchContrib),
    .when = &reference_tree_when,
    .bindings = .{
        .primary = @backingInt(key_codes.KeyCode.Enter),
        .mac = .{ .primary = @backingInt(key_codes.KeyCode.Enter), .secondary = &.{key_codes.KeyMod.CtrlCmd | @backingInt(key_codes.KeyCode.DownArrow)} },
    },
}};
const open_reference_side_bindings = [_]bindings.IKeybindingRule{.{
    .id = "openReferenceToSide",
    .weight = @backingInt(bindings.KeybindingWeight.EditorContrib),
    .when = &reference_tree_when,
    .bindings = .{
        .primary = key_codes.KeyMod.CtrlCmd | @backingInt(key_codes.KeyCode.Enter),
        .mac = .{ .primary = key_codes.KeyMod.WinCtrl | @backingInt(key_codes.KeyCode.Enter) },
    },
}};

const GotoPreference = enum { peek, goto_and_peek, goto };

fn configService(editor: *Editor) ?configuration_mod.IConfigurationService {
    const services = editor.contribution_services orelse return null;
    const Resolver = struct {
        fn get(accessor: ServicesAccessor) !?configuration_mod.IConfigurationService {
            if (accessor.get(configuration_mod.configuration_service_id)) |value| return value.* else |_| return null;
        }
    };
    return services.invokeFunction(Resolver.get, .{}) catch null;
}

fn gotoLocationPreference(editor: *Editor, kind: Kind) GotoPreference {
    const key = switch (kind) {
        .definition => "editor.gotoLocation.multipleDefinitions",
        .declaration => "editor.gotoLocation.multipleDeclarations",
        .type_definition => "editor.gotoLocation.multipleTypeDefinitions",
        .implementation => "editor.gotoLocation.multipleImplementations",
        .references => "editor.gotoLocation.multipleReferences",
    };
    const config = configService(editor) orelse return .peek;
    const value = config.getString(key) orelse config.getString("editor.gotoLocation.multiple") orelse "peek";
    if (std.mem.eql(u8, value, "goto")) return .goto;
    if (std.mem.eql(u8, value, "gotoAndPeek")) return .goto_and_peek;
    return .peek;
}

fn alternativeCommand(editor: *Editor, kind: Kind) ?[]const u8 {
    const key = switch (kind) {
        .definition => "editor.gotoLocation.alternativeDefinitionCommand",
        .declaration => "editor.gotoLocation.alternativeDeclarationCommand",
        .type_definition => "editor.gotoLocation.alternativeTypeDefinitionCommand",
        .implementation => "editor.gotoLocation.alternativeImplementationCommand",
        .references => "editor.gotoLocation.alternativeReferenceCommand",
    };
    const default_value = switch (kind) {
        .definition, .declaration, .type_definition => "editor.action.goToReferences",
        .implementation, .references => "",
    };
    const config = configService(editor) orelse return if (default_value.len > 0) default_value else null;
    const value = config.getString(key) orelse default_value;
    return if (value.len > 0) value else null;
}

fn navigationBindings(comptime action: ActionDescriptor) []const bindings.IKeybindingRule {
    if (action.open_to_side) return &.{.{ .id = action.id, .weight = @backingInt(bindings.KeybindingWeight.EditorContrib), .when = &text_focus, .bindings = .{ .primary = key_codes.KeyChord(key_codes.KeyMod.CtrlCmd | @backingInt(key_codes.KeyCode.KeyK), @backingInt(key_codes.KeyCode.F12)) } }};
    if (action.open_in_peek and action.kind == .definition) return &.{.{ .id = action.id, .weight = @backingInt(bindings.KeybindingWeight.EditorContrib), .when = &text_focus, .bindings = .{ .primary = key_codes.KeyMod.Alt | @backingInt(key_codes.KeyCode.F12), .linux = .{ .primary = key_codes.KeyMod.CtrlCmd | key_codes.KeyMod.Shift | @backingInt(key_codes.KeyCode.F10) } } }};
    if (action.open_in_peek and action.kind == .implementation) return &.{.{ .id = action.id, .weight = @backingInt(bindings.KeybindingWeight.EditorContrib), .when = &text_focus, .bindings = .{ .primary = key_codes.KeyMod.CtrlCmd | key_codes.KeyMod.Shift | @backingInt(key_codes.KeyCode.F12) } }};
    return &.{};
}
