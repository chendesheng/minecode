// Port of `src/vs/editor/contrib/bracketMatching/browser/bracketMatching.ts`.
//
// The editor contribution wrapper (decorations, events, keybinding registry)
// is not portable here. This module keeps the controller logic: jump, select
// and remove bracket actions, plus the cached bracket-match data used by the
// visual contribution.
const ICodeEditor = @import("../../../browser/editorBrowser.zig").ICodeEditor;
const std = @import("std");
const support_sort = @import("../../../../../support/sort.zig");
const Allocator = std.mem.Allocator;
const ArrayList = std.array_list.Managed;

const Position = @import("../../../common/core/position.zig").Position;
const Range = @import("../../../common/core/range.zig").Range;
const range_mod = @import("../../../common/core/range.zig");
const Selection = @import("../../../common/core/selection.zig").Selection;

const TextModel = @import("../../../common/model/textModel.zig").TextModel;

pub const MatchBracketsMode = enum {
    never,
    near,
    always,
};

pub const Brackets = [2]Range;

pub const DecorationKind = enum {
    with_overview_ruler,
    without_overview_ruler,
};

pub const BracketsData = struct {
    position: Position,
    brackets: ?Brackets,
    options: DecorationKind,
};

pub const BracketMatchingController = struct {
    allocator: Allocator,
    model: *TextModel,
    match_brackets: MatchBracketsMode = .near,
    has_focus: bool = true,

    last_brackets_data: std.ArrayList(BracketsData),
    last_version_id: u32 = 0,
    /// Incremented whenever the visual match data is recomputed or cleared;
    /// the view uses it to avoid rebuilding identical model decorations.
    match_generation: usize = 0,

    pub fn init(allocator: Allocator, model: *TextModel) BracketMatchingController {
        return .{
            .allocator = allocator,
            .model = model,
            .last_brackets_data = .empty,
        };
    }

    pub fn deinit(self: *BracketMatchingController) void {
        self.last_brackets_data.deinit(self.allocator);
    }

    fn modelBrackets(self: *BracketMatchingController) *@import("../../../common/model/bracketPairsTextModelPart/bracketPairsImpl.zig").BracketPairsTextModelPart {
        return self.model.bracketPairs();
    }

    /// Finds matching brackets for the start position of `selection` and moves
    /// the cursor to the other bracket.
    pub fn jumpToBracket(self: *BracketMatchingController, selection: Selection) ?Selection {
        const position = selection.getStartPosition();
        const brackets = self.modelBrackets().matchBracket(position, 20);
        var new_position: ?Position = null;
        if (brackets) |pair| {
            if (pair[0].containsPosition(&position) and !pair[1].containsPosition(&position)) {
                new_position = pair[1].getStartPosition();
            } else if (pair[1].containsPosition(&position)) {
                new_position = pair[0].getStartPosition();
            }
        } else {
            if (self.modelBrackets().findEnclosingBrackets(position, 20)) |enclosing| {
                new_position = enclosing[1].getStartPosition();
            } else if (self.modelBrackets().findNextBracket(position)) |next| {
                new_position = next.range.getStartPosition();
            }
        }

        if (new_position) |target| {
            return Selection.init(target.lineNumber, target.column, target.lineNumber, target.column);
        }
        return Selection.init(position.lineNumber, position.column, position.lineNumber, position.column);
    }

    /// Selects the bracket pair around `selection`. When `select_brackets` is
    /// false, only the text inside the brackets is selected.
    pub fn selectToBracketForSelection(
        self: *BracketMatchingController,
        selection: Selection,
        select_brackets: bool,
    ) ?Selection {
        const position = selection.getStartPosition();
        var brackets = self.modelBrackets().matchBracket(position, 20);

        if (brackets == null) {
            brackets = self.modelBrackets().findEnclosingBrackets(position, 20);
            if (brackets == null) {
                if (self.modelBrackets().findNextBracket(position)) |next| {
                    brackets = self.modelBrackets().matchBracket(next.range.getStartPosition(), 20);
                }
            }
        }

        const pair = brackets orelse return null;
        const ordered = orderBrackets(pair);
        const open = ordered[0];
        const close = ordered[1];

        var select_from = if (select_brackets) open.getStartPosition() else open.getEndPosition();
        var select_to = if (select_brackets) close.getEndPosition() else close.getStartPosition();

        if (close.containsPosition(&position)) {
            const swap = select_from;
            select_from = select_to;
            select_to = swap;
        }

        return Selection.init(select_from.lineNumber, select_from.column, select_to.lineNumber, select_to.column);
    }

    /// Applies select-to-bracket to all selections. Returns null if no
    /// selection had brackets; the caller keeps its previous selections then.
    pub fn selectToBracket(
        self: *BracketMatchingController,
        selections: []const Selection,
        select_brackets: bool,
    ) !?[]Selection {
        var result: std.ArrayList(Selection) = .empty;
        errdefer result.deinit(self.allocator);

        for (selections) |selection| {
            if (self.selectToBracketForSelection(selection, select_brackets)) |new_selection| {
                try result.append(self.allocator, new_selection);
            }
        }

        if (result.items.len == 0) {
            result.deinit(self.allocator);
            return null;
        }
        return try result.toOwnedSlice(self.allocator);
    }

    /// Returns the two bracket ranges to delete for `selection`, if any.
    pub fn removeBracketsForSelection(self: *BracketMatchingController, selection: Selection) ?Brackets {
        const position = selection.getPosition();
        var brackets = self.modelBrackets().matchBracket(position, 20);
        if (brackets == null) {
            brackets = self.modelBrackets().findEnclosingBrackets(position, 20);
        }
        return brackets;
    }

    /// Recomputes the bracket data used for visual highlighting. This mirrors
    /// the contribution's cache: data is reused while the model version stays
    /// the same, only collapsed selections are matched, and more than 100
    /// selections disables matching.
    pub fn updateBrackets(self: *BracketMatchingController, selections: []const Selection) ![]const BracketsData {
        if (self.match_brackets == .never or !self.has_focus) {
            if (self.last_brackets_data.items.len > 0 or self.last_version_id != 0) {
                self.match_generation += 1;
            }
            self.last_brackets_data.clearRetainingCapacity();
            self.last_version_id = 0;
            return self.last_brackets_data.items;
        }

        if (selections.len > 100) {
            if (self.last_brackets_data.items.len > 0 or self.last_version_id != 0) {
                self.match_generation += 1;
            }
            self.last_brackets_data.clearRetainingCapacity();
            self.last_version_id = 0;
            return self.last_brackets_data.items;
        }

        const version_id = self.model.getVersionId();

        var positions: std.ArrayList(Position) = .empty;
        defer positions.deinit(self.allocator);
        for (selections) |selection| {
            if (selection.isEmpty()) try positions.append(self.allocator, selection.getStartPosition());
        }
        if (positions.items.len > 1) {
            support_sort.unstable(Position, positions.items, {}, struct {
                fn lessThan(_: void, a: Position, b: Position) bool {
                    return Position.compare(a, b) < 0;
                }
            }.lessThan);
        }

        // A redraw with the same version and cursor positions reuses the
        // previous matches, as upstream does. Bracket queries consume the
        // model's initial or token-aware tree; they never force TextMate.
        if (self.last_version_id == version_id and
            samePositions(positions.items, self.last_brackets_data.items))
        {
            return self.last_brackets_data.items;
        }

        self.match_generation += 1;

        var previous: std.ArrayList(BracketsData) = .empty;
        defer previous.deinit(self.allocator);
        if (self.last_version_id == version_id) {
            try previous.appendSlice(self.allocator, self.last_brackets_data.items);
        }

        var new_data: std.ArrayList(BracketsData) = .empty;
        errdefer new_data.deinit(self.allocator);

        var previous_index: usize = 0;
        for (positions.items) |position| {
            while (previous_index < previous.items.len and previous.items[previous_index].position.isBefore(position)) {
                previous_index += 1;
            }

            if (previous_index < previous.items.len and previous.items[previous_index].position.equals(position)) {
                try new_data.append(self.allocator, previous.items[previous_index]);
                continue;
            }

            var brackets = self.modelBrackets().matchBracket(position, 20);
            var options: DecorationKind = .with_overview_ruler;
            if (brackets == null and self.match_brackets == .always) {
                brackets = self.modelBrackets().findEnclosingBrackets(position, 20);
                options = .without_overview_ruler;
            }
            try new_data.append(self.allocator, .{ .position = position, .brackets = brackets, .options = options });
        }

        self.last_brackets_data.deinit(self.allocator);
        self.last_brackets_data = new_data;
        self.last_version_id = version_id;
        return self.last_brackets_data.items;
    }

    pub fn matchGeneration(self: *const BracketMatchingController) usize {
        return self.match_generation;
    }
};

fn samePositions(positions: []const Position, data: []const BracketsData) bool {
    if (positions.len != data.len) return false;
    for (positions, data) |position, entry| {
        if (!position.equals(entry.position)) return false;
    }
    return true;
}

fn orderBrackets(pair: Brackets) Brackets {
    if (range_mod.compareRangesUsingStarts(&pair[0], &pair[1]) <= 0) {
        return pair;
    }
    return .{ pair[1], pair[0] };
}

const ActionEditor = @import("../../../browser/widget/codeEditor/codeEditorWidgetTerminal.zig").Editor;
const ActionCommand = @import("../../../browser/editorExtensions.zig").EditorCommand;
const action_registry = @import("../../../../platform/actions/common/actions.zig");
fn selectToBracketDefault(editor: ICodeEditor) !void {
    try selectToBracket(editor, true);
}

const key_codes = @import("../../../../base/common/keyCodes.zig");
const keybindings = @import("../../../../platform/keybinding/common/keybindingsRegistry.zig");
const contextkey = @import("../../../../platform/contextkey/common/contextkey.zig");
const editor_text_focus = contextkey.Expr{ .Defined = "editorTextFocus" };

pub const editor_actions = [_]action_registry.Action2{
    ActionCommand.action(.{ .id = "editor.action.jumpToBracket", .title = "Go to Bracket", .category = "Go" }, false, jumpToBracket),
    ActionCommand.action(.{ .id = "editor.action.selectToBracket", .title = "Select to Bracket", .category = "Selection" }, false, selectToBracketDefault),
    ActionCommand.action(.{ .id = "editor.action.removeBrackets", .title = "Remove Brackets", .category = "Editor" }, false, removeBrackets),
};

const ModelChangedEvent = @import("../../../common/editorCommon.zig").IModelChangedEvent;
const cursorCommon = @import("../../../common/cursorCommon.zig");

pub const BracketMatchingContribution = struct {
    pub const ID = "editor.contrib.bracketMatchingController";
    editor: *ActionEditor,
    controller: ?BracketMatchingController = null,
    will_change: usize,
    did_change: usize,

    pub fn create(editor: *ActionEditor) !*BracketMatchingContribution {
        const self = try editor.allocator.create(BracketMatchingContribution);
        errdefer editor.allocator.destroy(self);
        self.* = .{ .editor = editor, .will_change = undefined, .did_change = undefined };
        self.will_change = try editor.on_will_change_model.listen(self, willChange);
        errdefer editor.on_will_change_model.unlisten(self.will_change);
        self.did_change = try editor.on_did_change_model.listen(self, didChange);
        self.attach();
        return self;
    }

    fn attach(self: *BracketMatchingContribution) void {
        if (self.editor.getModel()) |model| self.controller = BracketMatchingController.init(self.editor.allocator, model);
    }

    fn detach(self: *BracketMatchingContribution) void {
        if (self.controller) |*controller| controller.deinit();
        self.controller = null;
    }

    fn willChange(_: ModelChangedEvent, self: *BracketMatchingContribution) !void {
        self.detach();
    }
    fn didChange(_: ModelChangedEvent, self: *BracketMatchingContribution) !void {
        self.attach();
    }

    pub fn get(editor: anytype) ?*BracketMatchingController {
        const self = editor.getContribution(BracketMatchingContribution) orelse return null;
        return if (self.controller) |*controller| controller else null;
    }

    pub fn dispose(self: *BracketMatchingContribution) void {
        self.editor.on_will_change_model.unlisten(self.will_change);
        self.editor.on_did_change_model.unlisten(self.did_change);
        self.detach();
        self.editor.allocator.destroy(self);
    }
};
pub fn updateBracketMatches(self: *ActionEditor, has_focus: bool) ![]const BracketsData {
    const controller = BracketMatchingContribution.get(self) orelse return &.{};
    controller.has_focus = has_focus;
    const selections = try self.getModelSelections();
    defer self.allocator.free(selections);
    return controller.updateBrackets(selections);
}

pub fn jumpToBracket(self: ICodeEditor) !void {
    const controller = BracketMatchingContribution.get(self) orelse return;
    const selection = self.getSelection();
    const target = controller.jumpToBracket(selection) orelse return;
    try self.updateSelectionsWithReason(&[_]Selection{target}, .Explicit);
    self.ensureCursorVisible();
}

pub fn selectToBracket(self: ICodeEditor, select_brackets: bool) !void {
    const controller = BracketMatchingContribution.get(self) orelse return;
    const selections = try self.getSelections();
    defer self.allocator.free(selections);

    const selected = try controller.selectToBracket(selections, select_brackets) orelse return;
    defer self.allocator.free(selected);

    try self.updateSelectionsWithReason(selected, .Explicit);
    self.ensureCursorVisible();
}

pub fn removeBrackets(self: ICodeEditor) !void {
    const controller = BracketMatchingContribution.get(self) orelse return;
    const selection = self.getSelection();
    const pair = controller.removeBracketsForSelection(selection) orelse return;

    self.closeTypingGroup();
    const commands = [_]?cursorCommon.ReplaceCommand{
        cursorCommon.ReplaceCommand.init(pair[0], ""),
        cursorCommon.ReplaceCommand.init(pair[1], ""),
    };
    try self.executeReplaceCommands(&commands);
    try self.killSecondaryCursors();
    self.emitCursorStateChanged(.NotSet);
    self.pushUndoStop();
}

pub const shortcuts = [_]ActionEditor.ShortcutAction{
    ActionEditor.ShortcutAction.initWithKeybindings("editor.action.jumpToBracket", jumpToBracket, &.{
        .{ .weight = @backingInt(keybindings.KeybindingWeight.EditorContrib), .when = &editor_text_focus, .bindings = .{
            .primary = key_codes.KeyMod.CtrlCmd | key_codes.KeyMod.Shift | @backingInt(key_codes.KeyCode.Backslash),
            .secondary = &.{key_codes.KeyMod.CtrlCmd | @backingInt(key_codes.KeyCode.Backslash)},
        } },
    }),
    ActionEditor.ShortcutAction.initWithKeybindings("editor.action.selectToBracket", selectToBracketDefault, &.{
        .{ .weight = @backingInt(keybindings.KeybindingWeight.EditorContrib), .when = &editor_text_focus, .bindings = .{ .primary = key_codes.KeyMod.Alt | @backingInt(key_codes.KeyCode.KeyB) } },
    }),
    ActionEditor.ShortcutAction.initWithKeybindings("editor.action.removeBrackets", removeBrackets, &.{
        .{ .weight = @backingInt(keybindings.KeybindingWeight.EditorContrib), .when = &editor_text_focus, .bindings = .{
            .primary = key_codes.KeyMod.CtrlCmd | key_codes.KeyMod.Alt | @backingInt(key_codes.KeyCode.Backspace),
            .secondary = &.{key_codes.KeyMod.Alt | key_codes.KeyMod.Shift | @backingInt(key_codes.KeyCode.KeyB)},
        } },
    }),
};
