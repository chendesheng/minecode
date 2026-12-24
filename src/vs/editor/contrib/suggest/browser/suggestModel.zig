// Port of the trigger/session subset of
// `src/vs/editor/contrib/suggest/browser/suggestModel.ts`.
//
// Terminal adaptation: quick suggestions are scheduled with a 10 ms deadline
// on the window dispatcher; trigger characters and explicit invocation open
// immediately. Provider results live in an arena for the completion session.

const std = @import("std");
const Allocator = std.mem.Allocator;
const editor_mod = @import("../../../browser/widget/codeEditor/codeEditorWidgetTerminal.zig");
const Editor = editor_mod.Editor;
const TextEdit = editor_mod.TextEdit;
const Position = @import("../../../common/core/position.zig").Position;
const Selection = @import("../../../common/core/selection.zig").Selection;
const ICursorSelectionChangedEvent = @import("../../../common/cursorEvents.zig").ICursorSelectionChangedEvent;
const ModelContentChange = @import("../../../common/textModelEvents.zig").InternalModelContentChangeEvent;
const ModelLanguageChange = @import("../../../common/textModelEvents.zig").ModelLanguageChangedEvent;
const ViewEventHandler = @import("../../../common/viewEventHandler.zig").ViewEventHandler;
const ViewFocusChangedEvent = @import("../../../common/viewEvents.zig").ViewFocusChangedEvent;
const time_compat = @import("../../../../base/common/timeCompat.zig");
const Range = @import("../../../common/core/range.zig").Range;
const completion = @import("../../../common/languages/completion.zig");
const CancellationToken = @import("../../../../base/common/cancellation.zig").CancellationToken;
const CompletionModel = @import("./completionModel.zig").CompletionModel;
const SuggestMemory = @import("./suggestMemory.zig").SuggestMemory;
const snippetParser = @import("../../snippet/browser/snippetParser.zig");
const SnippetController2 = @import("../../snippet/browser/snippetController2.zig").SnippetController2;
const window_dispatch = @import("../../../../base/common/windowDispatch.zig");
const snippet_variables = @import("../../snippet/browser/snippetVariables.zig");

pub const quick_suggest_delay_ms: i64 = 10;

pub const Trigger = enum {
    quick,
    character,
    explicit,
    /// Auto-retrigger from `SuggestController._insertSuggestion` when an
    /// accepted item's command is `editor.action.triggerSuggest`.
    retrigger,
};

const IDisposable = @import("../../../../base/common/lifecycle.zig").IDisposable;

const PendingRequest = struct {
    provider_index: usize,
    request: completion.CompletionRequest,
};

const Session = struct {
    position: Position,
    allocator: Allocator,
    items: std.ArrayList(completion.CompletionItem),
    pending: std.ArrayList(PendingRequest),
    lists: std.ArrayList(IDisposable) = .empty,

    fn retainList(self: *Session, list: completion.CompletionList) !void {
        if (list.disposable.isNone()) return;
        errdefer list.dispose();
        try self.lists.append(self.allocator, list.disposable);
    }

    fn init(allocator: Allocator, position: Position) Session {
        return .{
            .position = position,
            .allocator = allocator,
            .items = .empty,
            .pending = .empty,
        };
    }

    fn deinit(self: *Session) void {
        for (self.lists.items) |list| list.dispose();
        self.lists.deinit(self.allocator);
        self.items.deinit(self.allocator);
        self.pending.deinit(self.allocator);
    }
};

const CompletionRegistry = @import("../../../common/languageFeatureRegistry.zig").LanguageFeatureRegistry(completion.CompletionItemProvider);

pub const SuggestModel = struct {
    allocator: Allocator,
    editor: *Editor,
    providers: []const completion.CompletionItemProvider,
    registry: ?*CompletionRegistry = null,
    active_providers: []const completion.CompletionItemProvider = &.{},
    arena: std.heap.ArenaAllocator,
    /// Mirror of upstream `SuggestModel._completionDisposables`: completion
    /// list caches are retained across cancel/retrigger sessions and released
    /// only by `clear()` or disposal.
    completion_disposables: std.ArrayList(IDisposable) = .empty,
    completion: ?CompletionModel = null,
    session: ?Session = null,
    resolving: ?*const completion.CompletionItem = null,
    resolve_request: ?IDisposable = null,
    remember_selection: bool = false,
    memory: SuggestMemory,
    open: bool = false,
    trigger: Trigger = .quick,
    /// `editor.quickSuggestions`, `quickSuggestionsDelay` and
    /// `editor.suggestOnTriggerCharacters`; the controller refreshes these
    /// from the computed editor options.
    quick_suggestions: @import("../../../common/config/editorOptions.zig").QuickSuggestionsOptions = .{},
    quick_suggestions_delay_ms: i64 = quick_suggest_delay_ms,
    suggest_on_trigger_characters: bool = true,
    /// `editor.suggest.insertMode` and `editor.suggest.showDeprecated`.
    insert_mode_replace: bool = false,
    show_deprecated: bool = true,
    suggest_filters: @import("../../../browser/config/terminalEditorConfiguration.zig").SuggestFilters = .{},
    selection_mode: @import("../../../browser/config/terminalEditorConfiguration.zig").SuggestSelection = .first,
    snippet_policy: @import("../../../common/config/editorOptions.zig").SnippetSuggestions = .@"inline",
    deadline_ms: ?i64 = null,
    deadline_task: window_dispatch.Task = .{},
    listener: ?Listener = null,
    current_selection: Selection,
    cursor_listener: ?usize = null,
    provider_listener: ?@import("../../../../base/common/event.zig").SignalSubscription = null,
    content_listener: ?usize = null,
    language_listener: ?usize = null,
    type_listener: ?usize = null,
    focus_handler: ViewEventHandler = .{},
    focus_handler_registered: bool = false,
    refilter_task: window_dispatch.Task = .{},
    suspend_events: bool = false,

    anchor: ?Position = null,
    empty_explicit: bool = false,
    overtyping_capturer: ?snippet_variables.OvertypingCapturer = null,

    pub const Listener = struct {
        context: *anyopaque,
        on_change: *const fn (*anyopaque) void,
    };

    pub fn init(
        allocator: Allocator,
        editor: *Editor,
        providers: []const completion.CompletionItemProvider,
    ) SuggestModel {
        return initWithRegistry(allocator, editor, providers, null);
    }

    pub fn initWithRegistry(
        allocator: Allocator,
        editor: *Editor,
        providers: []const completion.CompletionItemProvider,
        registry: ?*CompletionRegistry,
    ) SuggestModel {
        return .{
            .allocator = allocator,
            .editor = editor,
            .providers = providers,
            .registry = registry,
            .active_providers = providers,
            .arena = std.heap.ArenaAllocator.init(allocator),
            .memory = SuggestMemory.init(allocator),
            // getSelection() is nullable upstream while a pooled editor has no model.
            .current_selection = if (editor.hasModel()) editor.getSelection() else Selection.init(1, 1, 1, 1),
        };
    }

    // A pooled terminal editor can receive language services after its view.
    // Listen on the current completion registry for the model lifetime.
    pub fn setRegistry(self: *SuggestModel, registry: ?*CompletionRegistry) !void {
        if (self.registry == registry) return;
        if (self.provider_listener) |sub| sub.dispose();
        self.provider_listener = null;
        self.registry = registry;
        if (self.cursor_listener != null) {
            try self.listenForProviderChanges();
            try self.updateActiveSuggestSession();
        }
    }

    fn listenForProviderChanges(self: *SuggestModel) !void {
        if (self.registry) |registry| self.provider_listener = try registry.on_did_change.listenSignal(self, updateActiveSuggestSession);
    }

    fn updateActiveSuggestSession(self: *SuggestModel) !void {
        if (!self.open) return;
        // Trigger characters are read directly from the registry on each type.
        // Discard lists and outstanding requests while the old provider lives.
        if (!self.editor.hasModel() or self.registry == null or !self.registry.?.has(self.editor.model)) {
            self.cancel();
            // Terminal adaptation: extension providers unregister before
            // their RPC proxy is released, so release provider-owned caches
            // before dropping the old session.
            self.clear();
        } else {
            // A retrigger preserves automatic invocation after punctuation,
            // but no longer restricts providers to the original character.
            const trigger = self.trigger;
            self.cancel();
            self.clear();
            _ = try self.triggerNow(time_compat.milliTimestamp(self.editor.clockIo()), trigger, null);
        }
        self.notifyChanged();
    }

    pub fn unregisterListeners(self: *SuggestModel) void {
        if (self.provider_listener) |sub| sub.dispose();
        self.provider_listener = null;
        if (self.cursor_listener) |id| self.editor.on_did_change_cursor_selection.unlisten(id);
        self.cursor_listener = null;
        if (self.type_listener) |id| self.editor.on_did_type.unlisten(id);
        self.type_listener = null;
        if (self.content_listener) |id| self.editor.model.removeDidChangeContentListener(id);
        self.content_listener = null;
        if (self.language_listener) |id| self.editor.model.removeDidChangeLanguageListener(id);
        self.language_listener = null;
        if (self.focus_handler_registered) self.editor.removeViewEventHandler(&self.focus_handler);
        self.focus_handler_registered = false;
    }

    pub fn deinit(self: *SuggestModel) void {
        self.unregisterListeners();
        self.resetSession();
        self.clear();
        self.completion_disposables.deinit(self.allocator);
        self.memory.deinit();
        self.arena.deinit();
    }

    pub fn registerListeners(self: *SuggestModel) !void {
        errdefer self.unregisterListeners();
        self.current_selection = self.editor.modelSelection();
        self.cursor_listener = try self.editor.on_did_change_cursor_selection.listen(self, onCursorSelectionChanged);
        self.content_listener = try self.editor.model.onDidChangeContentWithContextId(self, onModelContentChanged);
        self.language_listener = try self.editor.model.listenDidChangeLanguage(self, onLanguageChanged);
        self.type_listener = try self.editor.on_did_type.listen(self, onDidType);
        try self.listenForProviderChanges();
        self.focus_handler = ViewEventHandler.init(self, .{ .onFocusChanged = onFocusChanged });
        self.editor.addViewEventHandler(&self.focus_handler);
        self.focus_handler_registered = true;
    }

    fn notifyChanged(self: *SuggestModel) void {
        if (self.listener) |listener| listener.on_change(listener.context);
    }

    fn onCursorSelectionChanged(event: ICursorSelectionChangedEvent, self: *SuggestModel) !void {
        const previous = self.current_selection;
        self.current_selection = event.selection;
        if (self.suspend_events) return;
        const keyboard = std.mem.eql(u8, event.source, "keyboard") or std.mem.eql(u8, event.source, "deleteLeft");
        if (!keyboard or !event.selection.isEmpty() or (event.reason != .NotSet and event.reason != .Explicit)) {
            if (self.open or self.hasPendingTrigger()) {
                self.cancel();
                self.notifyChanged();
            }
            return;
        }
        if (self.open) {
            // Cursor and content callbacks both describe the new line context.
            // The cursor event follows terminal edit application.
            self.refilter_task.schedule(null);
            if (try self.refilterCompletionItems()) self.notifyChanged();
        } else if (event.reason == .NotSet) {
            const position = event.selection.getPosition();
            const previous_range = Range.init(previous.startLineNumber, previous.startColumn, previous.endLineNumber, previous.endColumn);
            if (previous_range.containsPosition(&position) or previous.getEndPosition().isBeforeOrEqual(position)) {
                var line = try self.editor.model.getLineContent(position.lineNumber);
                defer line.deinit();
                if (wordStartColumn(line.items, position.column) < position.column) {
                    if (self.quickSuggestionsEnabled()) self.setDeadline(time_compat.milliTimestamp(self.editor.clockIo()) + self.quick_suggestions_delay_ms);
                } else self.setDeadline(null);
            }
        }
    }

    fn onModelContentChanged(_: ModelContentChange, self: *SuggestModel) !void {
        if (self.suspend_events or !self.open) return;
        // Model delivery precedes the terminal editor's final cursor state.
        // Refilter on the window turn if no subsequent cursor event already
        // did so; no host snapshot comparison or tick is needed.
        self.refilter_task.post();
    }

    fn onRefilterDeadline(context: *anyopaque, _: i64, _: bool) bool {
        const self: *SuggestModel = @ptrCast(@alignCast(context));
        if (self.suspend_events or !self.open) return false;
        const changed = self.refilterCompletionItems() catch false;
        if (changed) self.notifyChanged();
        return changed;
    }

    fn onLanguageChanged(_: ModelLanguageChange, self: *SuggestModel) !void {
        if (!self.open and !self.hasPendingTrigger()) return;
        self.cancel();
        self.notifyChanged();
    }

    fn onDidType(text: []const u8, self: *SuggestModel) !void {
        if (self.suspend_events or text.len == 0) return;
        // Upstream's onDidType listener handles completion-provider trigger
        // characters; quick suggestions originate in the cursor listener. The
        // event carries UTF-8 text, so take the last complete scalar instead
        // of the last byte (which would split CJK punctuation or emoji).
        if (try self.triggerCharacterText(lastCodePoint(text), time_compat.milliTimestamp(self.editor.clockIo()))) self.notifyChanged();
    }

    fn onFocusChanged(context: *anyopaque, event: *const ViewFocusChangedEvent) bool {
        const self: *SuggestModel = @ptrCast(@alignCast(context));
        if (!event.isFocused) {
            const changed = self.open or self.hasPendingTrigger();
            self.cancel();
            self.clear();
            if (changed) self.notifyChanged();
        }
        return false;
    }

    pub fn isOpen(self: *const SuggestModel) bool {
        return self.open;
    }

    pub fn isExplicitEmpty(self: *const SuggestModel) bool {
        return self.open and self.empty_explicit;
    }

    pub fn isLoading(self: *const SuggestModel) bool {
        const session = self.session orelse return false;
        return self.open and session.pending.items.len > 0;
    }

    pub fn completionModel(self: *const SuggestModel) ?*const CompletionModel {
        return if (self.completion) |*model| model else null;
    }

    pub fn hasPendingTrigger(self: *const SuggestModel) bool {
        if (self.deadline_ms != null) return true;
        if (self.session) |session| return session.pending.items.len > 0;
        return false;
    }

    pub fn attachWindow(self: *SuggestModel, window: *window_dispatch.Queue, context: *anyopaque, run: window_dispatch.Callback) void {
        self.deadline_task.schedule(null);
        self.deadline_task = .{ .queue = window, .context = context, .run = run };
        self.deadline_task.schedule(self.deadline_ms);
        self.refilter_task.schedule(null);
        self.refilter_task = .{ .queue = window, .context = self, .run = onRefilterDeadline };
    }

    fn setDeadline(self: *SuggestModel, deadline: ?i64) void {
        self.deadline_ms = deadline;
        self.deadline_task.schedule(deadline);
    }

    fn quickSuggestionsEnabled(self: *const SuggestModel) bool {
        if (self.quick_suggestions.other and self.quick_suggestions.comments and self.quick_suggestions.strings) return true;
        const position = self.editor.modelCursorPosition();
        const token_type = self.editor.model.getTokenTypeIfInsertingCharacter(position.lineNumber, position.column, " ") catch return self.quick_suggestions.other;
        return self.quick_suggestions.allows(token_type);
    }

    /// Called after a printable character was inserted.
    pub fn onTypedCharacter(self: *SuggestModel, ch: u8, now_ms: i64) !bool {
        var buffer = [_]u8{ch};
        return self.onTypedCharacterText(buffer[0..1], now_ms);
    }

    pub fn onTypedCharacterText(self: *SuggestModel, ch: []const u8, now_ms: i64) !bool {
        if (ch.len == 0) return false;
        if (self.suggest_on_trigger_characters and self.isProviderTriggerCharacterText(ch)) {
            self.setDeadline(null);
            return try self.triggerNow(now_ms, .character, ch);
        }
        if (isWordCharText(ch)) {
            if (self.open) {
                try self.refilter();
                return true;
            }
            if (self.quickSuggestionsEnabled()) {
                self.setDeadline(now_ms + self.quick_suggestions_delay_ms);
            }
            return false;
        }
        const was_open = self.open;
        self.cancel();
        return was_open;
    }

    /// Refilters an active completion session against its new line context.
    fn refilterCompletionItems(self: *SuggestModel) !bool {
        if (!self.open) return false;
        if (self.editor.modelSelection().startLineNumber != self.anchor.?.lineNumber) {
            self.cancel();
            return true;
        }
        const position = self.editor.modelCursorPosition();
        if (position.lineNumber != self.anchor.?.lineNumber) {
            self.cancel();
            return true;
        }
        var line = try self.editor.model.getLineContent(position.lineNumber);
        defer line.deinit();
        if (wordStartColumn(line.items, position.column) == position.column) {
            self.cancel();
            return true;
        }
        try self.refilter();
        return true;
    }

    pub fn onCursorMoved(self: *SuggestModel) bool {
        if (!self.open) return false;
        self.cancel();
        return true;
    }

    pub fn onTick(self: *SuggestModel, now_ms: i64) !bool {
        var changed = false;
        if (self.deadline_ms) |deadline| {
            if (now_ms >= deadline) {
                self.setDeadline(null);
                if (try self.triggerNow(now_ms, .quick, null)) changed = true;
            }
        }
        return changed;
    }

    /// Shows a fixed list of completion items for a snippet choice. Upstream
    /// registers a temporary completion provider; the terminal model can open
    /// the same widget directly with the choice options.
    pub fn showChoice(self: *SuggestModel, options: []const []const u8, range: Range) !void {
        self.cancel();
        const arena = self.arena.allocator();
        var session = Session.init(self.allocator, self.editor.modelCursorPosition());
        errdefer session.deinit();
        for (options, 0..) |option, index| {
            var sort_buffer: [32]u8 = undefined;
            const sort_text = std.fmt.bufPrint(&sort_buffer, "a{d}", .{index + 1}) catch "a";
            try session.items.append(session.allocator, .{
                .label = option,
                .insert_text = option,
                .sort_text = try arena.dupe(u8, sort_text),
                .range = range,
                .resolved = true,
            });
        }
        self.session = session;
        self.open = true;
        self.trigger = .explicit;
        self.anchor = range.endPosition();
        self.completion = try CompletionModel.init(self.allocator, session.items.items);
    }

    pub fn triggerExplicit(self: *SuggestModel, now_ms: i64) !bool {
        self.setDeadline(null);
        return try self.triggerNow(now_ms, .explicit, null);
    }

    /// Upstream `model.trigger({ auto: true, retrigger: true })` used by
    /// `SuggestController._insertSuggestion` for the trigger-suggest command.
    pub fn triggerAutoRetrigger(self: *SuggestModel, now_ms: i64) !bool {
        self.setDeadline(null);
        return try self.triggerNow(now_ms, .retrigger, null);
    }

    pub fn triggerCharacter(self: *SuggestModel, ch: u8, now_ms: i64) !bool {
        var buffer = [_]u8{ch};
        return self.triggerCharacterText(buffer[0..1], now_ms);
    }

    pub fn triggerCharacterText(self: *SuggestModel, ch: []const u8, now_ms: i64) !bool {
        if (ch.len == 0 or !self.suggest_on_trigger_characters or !self.isProviderTriggerCharacterText(ch)) return false;
        self.setDeadline(null);
        return try self.triggerNow(now_ms, .character, ch);
    }

    pub fn move(self: *SuggestModel, delta: isize) bool {
        const model = if (self.completion) |*value| value else return false;
        model.move(delta);
        return true;
    }

    pub fn selectedItem(self: *const SuggestModel) ?*const completion.CompletionItem {
        const model = if (self.completion) |*value| value else return null;
        return model.selected();
    }

    fn cancelResolve(self: *SuggestModel) void {
        self.resolving = null;
        if (self.resolve_request) |request| request.dispose();
        self.resolve_request = null;
    }

    fn onResolved(context: *anyopaque, result: anyerror!completion.CompletionItem) void {
        const self: *SuggestModel = @ptrCast(@alignCast(context));
        const item = self.resolving orelse return;
        self.resolving = null;
        self.resolve_request = null;
        if (item != self.selectedItem()) return;
        var resolved = result catch item.*;
        resolved.resolved = true;
        resolved.provider_index = item.provider_index;
        @constCast(item).* = resolved;
        self.notifyChanged();
    }

    pub fn resolveSelected(self: *SuggestModel) !bool {
        const selected = self.selectedItem();
        if (self.resolving != null and self.resolving == selected) return false;
        self.cancelResolve();
        const item = selected orelse return false;
        if (item.resolved or item.provider_index >= self.active_providers.len) return false;
        const provider = self.active_providers[item.provider_index];
        if (provider.request_resolve_completion_item) |request| {
            self.resolving = item;
            errdefer self.cancelResolve();
            const pending = try request(provider.context, self.arena.allocator(), self.editor.model.interface(), item.*, .None, .{
                .context = self,
                .complete = onResolved,
            });
            if (self.resolving == item) self.resolve_request = pending;
            return true;
        }
        const resolve = provider.resolve_completion_item orelse return false;
        var resolved = try resolve(
            provider.context,
            self.arena.allocator(),
            self.editor.model.interface(),
            item.*,
        );
        resolved.provider_index = item.provider_index;
        resolved.resolved = true;
        @constCast(item).* = resolved;
        return true;
    }

    pub fn hasCommitCharacter(self: *const SuggestModel, ch: u8) bool {
        var buffer = [_]u8{ch};
        return self.hasCommitCharacterText(buffer[0..1]);
    }

    pub fn hasCommitCharacterText(self: *const SuggestModel, ch: []const u8) bool {
        if (ch.len == 0) return false;
        const item = self.selectedItem() orelse return false;
        for (item.commit_characters) |commit| {
            if (std.mem.eql(u8, commit, ch)) return true;
        }
        return false;
    }

    pub fn select(self: *SuggestModel, index: usize) bool {
        const model = if (self.completion) |*value| value else return false;
        if (index >= model.count()) return false;
        model.selection_enabled = true;
        model.selection = index;
        return true;
    }

    pub fn page(self: *SuggestModel, rows: usize, down: bool) bool {
        const model = if (self.completion) |*value| value else return false;
        model.page(rows, down);
        return true;
    }

    pub const AcceptResult = struct {
        inserted_snippet: bool = false,
        snippet_anchor: ?Position = null,
    };

    // SuggestController.getOverwriteInfo: provider ranges refer to the
    // request position. Keep the start fixed as the prefix grows and
    // preserve the original amount of text to overwrite after the caret.
    fn overwriteRange(self: *const SuggestModel, replace: bool, item: *const completion.CompletionItem, position: Position, line: []const u8) Range {
        const request = self.session.?.position;
        const edit = if (replace) item.range else item.insert_range orelse item.range;
        if (edit) |range| {
            if (range.startLineNumber == request.lineNumber and range.endLineNumber == request.lineNumber and
                range.startColumn <= request.column and request.column <= range.endColumn and position.column >= range.startColumn)
            {
                const after = range.endColumn - request.column;
                return Range.init(position.lineNumber, range.startColumn, position.lineNumber, @min(position.column + after, line.len + 1));
            }
        }
        const start = wordStartColumn(line, position.column);
        var end = position.column;
        if (replace) {
            while (end <= line.len and isWordChar(line[end - 1])) end += 1;
        }
        return Range.init(position.lineNumber, start, position.lineNumber, end);
    }

    pub fn accept(self: *SuggestModel) !?AcceptResult {
        return self.acceptWithMode(false);
    }

    /// Upstream `SuggestModel.clear()`: dispose all retained completion list
    /// caches. This is separate from `cancel()` so command execution can still
    /// reference provider-owned data until the controller finishes the task.
    pub fn clear(self: *SuggestModel) void {
        for (self.completion_disposables.items) |item| item.dispose();
        self.completion_disposables.clearRetainingCapacity();
    }

    pub fn acceptWithMode(self: *SuggestModel, toggle_mode: bool) !?AcceptResult {
        const replace = self.insert_mode_replace != toggle_mode;
        const old_suspend = self.suspend_events;
        self.suspend_events = true;
        defer self.suspend_events = old_suspend;
        const completion_model = if (self.completion) |*value| value else return null;
        const item = completion_model.selected() orelse return null;
        if (self.remember_selection) self.memory.memorize(self.editor.model.getLanguageId(), item.label) catch {};

        if (item.insert_text_rules & @backingInt(completion.CompletionItemInsertTextRule.InsertAsSnippet) != 0) {
            return self.acceptSnippet(item, replace);
        }

        const insert_text: []const u8 = item.insert_text;

        const selections = try self.editor.getModelSelections();
        defer self.allocator.free(selections);
        if (selections.len == 0) return null;

        var edits: std.ArrayList(TextEdit) = .empty;
        defer edits.deinit(self.allocator);
        var main_indices: std.ArrayList(usize) = .empty;
        defer main_indices.deinit(self.allocator);
        var targets: std.ArrayList(usize) = .empty;
        defer targets.deinit(self.allocator);

        for (selections) |selection| {
            const position = selection.getPosition();
            var line = try self.editor.model.getLineContent(position.lineNumber);
            defer line.deinit();
            const range = if (selections.len == 1) self.overwriteRange(replace, item, position, line.items) else Range.init(position.lineNumber, wordStartColumn(line.items, position.column), position.lineNumber, position.column);
            try main_indices.append(self.allocator, edits.items.len);
            try edits.append(self.allocator, .{ .range = range, .text = insert_text });
        }

        // Additional edits are global to the model, so include them once and
        // skip any that overlap a main replacement.
        for (item.additional_text_edits) |extra| {
            var overlaps = false;
            for (edits.items) |edit| {
                if (rangesOverlap(edit.range, extra.range)) {
                    overlaps = true;
                    break;
                }
            }
            if (!overlaps) try edits.append(self.allocator, .{ .range = extra.range, .text = extra.new_text });
        }

        // Compute final cursor offsets before applying, accounting for every
        // edit that starts before the main replacement.
        for (main_indices.items) |index| {
            const main = edits.items[index];
            const main_start = self.editor.model.getOffsetAt(main.range.startPosition());
            var target = main_start + main.text.len;
            for (edits.items, 0..) |edit, edit_index| {
                if (edit_index == index) continue;
                const start = self.editor.model.getOffsetAt(edit.range.startPosition());
                if (start >= main_start) continue;
                const end = self.editor.model.getOffsetAt(edit.range.endPosition());
                target += edit.text.len - (end - start);
            }
            try targets.append(self.allocator, target);
        }

        // Additional/main edits form their own undo group, like upstream's
        // before/after `pushUndoStop` around the suggest insertion.
        self.editor.pushUndoStop();
        try self.editor.applyTextEdits(edits.items, &.{});
        self.editor.pushUndoStop();
        var cursors: std.ArrayList(Position) = .empty;
        defer cursors.deinit(self.allocator);
        for (targets.items) |offset| try cursors.append(self.allocator, self.editor.model.getPositionAt(offset));
        if (cursors.items.len > 0) {
            try self.editor.setCursorPosition(cursors.items[0]);
            if (cursors.items.len > 1) {
                // Keep all cursors from the accepted edits.
                const selections_after = try self.allocator.alloc(@import("../../../common/core/selection.zig").Selection, cursors.items.len);
                defer self.allocator.free(selections_after);
                for (cursors.items, 0..) |position, i| {
                    selections_after[i] = @import("../../../common/core/selection.zig").Selection.init(position.lineNumber, position.column, position.lineNumber, position.column);
                }
                try self.editor.setSelections(selections_after);
            }
        }
        self.cancel();
        return .{};
    }

    fn acceptSnippet(self: *SuggestModel, item: *const completion.CompletionItem, replace: bool) !?AcceptResult {
        const selections = try self.editor.getModelSelections();
        defer self.allocator.free(selections);
        if (selections.len == 0) return null;

        const primary = selections[0];
        const position = primary.getPosition();
        var line = try self.editor.model.getLineContent(position.lineNumber);
        defer line.deinit();
        const range = self.overwriteRange(replace, item, position, line.items);

        const overwrite_before = if (range.startLineNumber == position.lineNumber)
            position.column -| range.startColumn
        else
            0;
        const overwrite_after = if (range.endLineNumber == position.lineNumber)
            range.endColumn -| position.column
        else
            0;

        const controller = self.editor.getContribution(SnippetController2) orelse return null;
        try controller.insert(item.insert_text, .{
            .overwrite_before = overwrite_before,
            .overwrite_after = overwrite_after,
            .overtyping_capturer = self.overtyping_capturer,
        });
        self.cancel();
        return .{ .inserted_snippet = true };
    }

    pub fn cancel(self: *SuggestModel) void {
        self.resetSession();
    }

    fn triggerNow(self: *SuggestModel, now_ms: i64, trigger: Trigger, trigger_character: ?[]const u8) !bool {
        _ = now_ms;
        const position = self.editor.modelCursorPosition();
        var line = try self.editor.model.getLineContent(position.lineNumber);
        defer line.deinit();
        const start_column = wordStartColumn(line.items, position.column);
        const prefix = line.items[start_column - 1 .. position.column - 1];
        if (prefix.len == 0 and trigger == .quick) return false;

        self.resetSession();
        const arena_allocator = self.arena.allocator();
        self.active_providers = if (self.registry) |registry|
            registry.ordered(arena_allocator, self.editor.model, false) catch self.providers
        else
            self.providers;
        var session = Session.init(self.allocator, position);
        var transferred = false;
        errdefer if (transferred) {
            self.resetSession();
        } else {
            for (session.pending.items) |pending| pending.request.cancel(pending.request.context);
            session.deinit();
        };

        const trigger_text = trigger_character;
        for (self.active_providers, 0..) |provider, provider_index| {
            if (trigger_character) |ch| {
                if (!provider.is_snippet_provider and !triggerCharIn(&.{provider}, ch)) continue;
            }
            const context = completion.CompletionContext{
                .trigger_kind = if (trigger_character != null) .TriggerCharacter else .Invoke,
                .trigger_character = trigger_text,
            };
            if (provider.provide_completion_items_deferred) |deferred| {
                const request = deferred(
                    provider.context,
                    arena_allocator,
                    self.editor.model.interface(),
                    position,
                    context,
                    CancellationToken.None,
                ) catch continue;
                if (request) |value| {
                    session.pending.append(session.allocator, .{ .provider_index = provider_index, .request = value }) catch |err| {
                        value.cancel(value.context);
                        return err;
                    };
                }
                continue;
            }
            const list = provider.provide_completion_items(
                provider.context,
                arena_allocator,
                self.editor.model.interface(),
                position,
                context,
                CancellationToken.None,
            ) catch continue;
            try session.retainList(list);
            for (list.items) |item| {
                if (!self.show_deprecated and item.deprecated) continue;
                if (!self.suggest_filters.allows(item.kind)) continue;
                var copy = item;
                copy.provider_index = provider_index;
                try session.items.append(session.allocator, copy);
            }
        }

        self.session = session;
        transferred = true;
        self.trigger = trigger;
        try self.rebuildCompletion(prefix);
        self.open = true;
        self.anchor = position;
        self.empty_explicit = trigger == .explicit and self.completion.?.isEmpty();
        if (self.completion.?.isEmpty() and session.pending.items.len == 0 and trigger != .explicit) {
            self.cancel();
            return false;
        }
        // Install the session before subscribing: even an already-resolved
        // promise may deliver synchronously. The callback may cancel it.
        const requests = try self.allocator.dupe(PendingRequest, session.pending.items);
        defer self.allocator.free(requests);
        for (requests) |pending| {
            if (self.session == null) break;
            pending.request.on_complete(pending.request.context, self, onRequestCompleted);
        }
        return self.open;
    }

    fn rebuildCompletion(self: *SuggestModel, prefix: []const u8) !void {
        const session = self.session orelse return;
        if (self.completion) |*old| old.deinit();
        self.completion = null;
        var model = try CompletionModel.init(self.allocator, session.items.items);
        errdefer model.deinit();
        model.snippet_policy = self.snippet_policy;
        try model.filter(prefix);
        self.selectOnSuggest(&model);
        self.completion = model;
        self.empty_explicit = self.trigger == .explicit and model.isEmpty();
    }

    fn selectOnSuggest(self: *SuggestModel, model: *CompletionModel) void {
        model.selection_enabled = switch (self.selection_mode) {
            .never => self.trigger == .explicit,
            .trigger => self.trigger == .character or self.trigger == .explicit,
            .quick => self.trigger == .quick or self.trigger == .retrigger or self.trigger == .explicit,
            .first, .always => true,
        };
        model.selection = SuggestMemory.first(model.prefix, model.filtered.items);
        if (self.remember_selection and model.selection_enabled) {
            if (self.memory.select(self.editor.model.getLanguageId(), model.filtered.items)) |index| model.selection = index;
        }
    }

    fn onRequestCompleted(context: *anyopaque, request_context: *anyopaque, result: anyerror!completion.CompletionList) void {
        const self: *SuggestModel = @ptrCast(@alignCast(context));
        self.acceptRequestResult(request_context, result) catch self.cancel();
        if (self.listener) |listener| listener.on_change(listener.context);
    }

    fn acceptRequestResult(self: *SuggestModel, request_context: *anyopaque, result: anyerror!completion.CompletionList) !void {
        var pending_list: ?completion.CompletionList = null;
        if (result) |list| pending_list = list else |_| {}
        const session = if (self.session) |*value| value else {
            if (pending_list) |list| list.dispose();
            return;
        };
        for (session.pending.items, 0..) |pending, index| {
            if (pending.request.context != request_context) continue;
            _ = session.pending.orderedRemove(index);
            pending.request.cancel(request_context);
            if (pending_list) |list| {
                pending_list = null;
                // Appending may move the backing items. The new focus event
                // resolves the selected item on the rebuilt list.
                self.cancelResolve();
                try session.retainList(list);
                for (list.items) |item| {
                    if (!self.show_deprecated and item.deprecated) continue;
                    if (!self.suggest_filters.allows(item.kind)) continue;
                    var copy = item;
                    copy.provider_index = pending.provider_index;
                    try session.items.append(session.allocator, copy);
                }
            }
            break;
        } else {
            if (pending_list) |list| list.dispose();
            return;
        }

        const position = self.editor.modelCursorPosition();
        var line = try self.editor.model.getLineContent(position.lineNumber);
        defer line.deinit();
        const start_column = wordStartColumn(line.items, position.column);
        if (start_column == position.column and self.trigger == .quick) {
            self.cancel();
            return;
        }
        const prefix = line.items[@min(start_column - 1, position.column - 1) .. position.column - 1];
        try self.rebuildCompletion(prefix);
        self.anchor = position;
        if (self.completion.?.isEmpty() and session.pending.items.len == 0 and self.trigger != .explicit) self.cancel();
    }

    fn refilter(self: *SuggestModel) !void {
        const model = if (self.completion) |*value| value else return;
        const position = self.editor.modelCursorPosition();
        var line = try self.editor.model.getLineContent(position.lineNumber);
        defer line.deinit();
        const start_column = wordStartColumn(line.items, position.column);
        if (start_column == position.column and self.trigger == .quick) {
            self.cancel();
            return;
        }
        const prefix = line.items[@min(start_column - 1, position.column - 1) .. position.column - 1];
        try model.filter(prefix);
        self.selectOnSuggest(model);
        self.anchor = position;
        self.empty_explicit = self.trigger == .explicit and model.isEmpty();
    }

    fn resetSession(self: *SuggestModel) void {
        self.cancelResolve();
        self.refilter_task.schedule(null);
        if (self.completion) |*model| model.deinit();
        self.completion = null;
        self.open = false;
        self.empty_explicit = false;
        if (self.session) |*session| {
            for (session.pending.items) |pending| pending.request.cancel(pending.request.context);
            for (session.lists.items) |list| {
                self.completion_disposables.append(self.allocator, list) catch list.dispose();
            }
            session.lists.clearRetainingCapacity();
            session.deinit();
        }
        self.session = null;
        self.setDeadline(null);
        self.anchor = null;
        _ = self.arena.reset(.retain_capacity);
    }

    fn isProviderTriggerCharacterText(self: *SuggestModel, ch: []const u8) bool {
        if (self.registry) |registry| {
            const providers = registry.ordered(self.allocator, self.editor.model, false) catch return false;
            defer self.allocator.free(providers);
            return triggerCharIn(providers, ch);
        }
        return triggerCharIn(self.providers, ch);
    }

    fn triggerCharIn(providers: []const completion.CompletionItemProvider, ch: []const u8) bool {
        for (providers) |provider| {
            for (provider.trigger_characters) |trigger| {
                if (std.mem.eql(u8, trigger, ch)) return true;
            }
        }
        return false;
    }
};

const SnippetVariableContext = struct {
    editor: *Editor,
};

fn resolveSnippetVariable(context: *anyopaque, allocator: Allocator, variable: *const snippetParser.Marker) anyerror!?[]u8 {
    const self: *SnippetVariableContext = @ptrCast(@alignCast(context));
    const editor = self.editor;
    const name = variable.name;
    if (std.ascii.eqlIgnoreCase(name, "TM_FILENAME") or std.ascii.eqlIgnoreCase(name, "TM_FILENAME_BASE")) {
        return try allocator.dupe(u8, std.fs.path.basename(editor.path));
    }
    if (std.ascii.eqlIgnoreCase(name, "TM_DIRECTORY")) {
        return try allocator.dupe(u8, std.fs.path.dirname(editor.path) orelse "");
    }
    if (std.ascii.eqlIgnoreCase(name, "TM_FILEPATH")) return try allocator.dupe(u8, editor.path);
    if (std.ascii.eqlIgnoreCase(name, "TM_LINE_NUMBER")) {
        return try std.fmt.allocPrint(allocator, "{d}", .{editor.modelCursorPosition().lineNumber});
    }
    if (std.ascii.eqlIgnoreCase(name, "TM_LINE_INDEX")) {
        return try std.fmt.allocPrint(allocator, "{d}", .{editor.modelCursorPosition().lineNumber - 1});
    }
    if (std.ascii.eqlIgnoreCase(name, "TM_CURRENT_LINE")) {
        var line = try editor.model.getLineContent(editor.modelCursorPosition().lineNumber);
        defer line.deinit();
        return try allocator.dupe(u8, line.items);
    }
    if (std.ascii.eqlIgnoreCase(name, "TM_CURRENT_WORD")) {
        var line = try editor.model.getLineContent(editor.modelCursorPosition().lineNumber);
        defer line.deinit();
        const position = editor.modelCursorPosition();
        const start = wordStartColumn(line.items, position.column);
        return try allocator.dupe(u8, line.items[start - 1 .. position.column - 1]);
    }
    if (std.ascii.eqlIgnoreCase(name, "TM_SELECTED_TEXT")) {
        const selection = editor.modelSelection();
        var text = try editor.model.getValueInRange(.{
            .startLineNumber = selection.startLineNumber,
            .startColumn = selection.startColumn,
            .endLineNumber = selection.endLineNumber,
            .endColumn = selection.endColumn,
        }, .TextDefined);
        defer text.deinit();
        return try allocator.dupe(u8, text.items);
    }
    return try allocator.dupe(u8, "");
}

fn rangesOverlap(a: Range, b: Range) bool {
    if (a.endLineNumber < b.startLineNumber or b.endLineNumber < a.startLineNumber) return false;
    if (a.startLineNumber == a.endLineNumber and b.startLineNumber == b.endLineNumber and
        a.startLineNumber == b.startLineNumber)
    {
        return a.startColumn < b.endColumn and b.startColumn < a.endColumn;
    }
    return true;
}

pub fn wordStartColumn(line: []const u8, column: usize) usize {
    if (column == 0) return 1;
    var start = @min(column - 1, line.len);
    while (start > 0 and isWordChar(line[start - 1])) start -= 1;
    return start + 1;
}

pub fn isWordChar(ch: u8) bool {
    return std.ascii.isAlphanumeric(ch) or ch == '_';
}

fn isWordCharText(ch: []const u8) bool {
    if (ch.len == 0) return false;
    for (ch) |byte| if (!isWordChar(byte)) return false;
    return true;
}

/// Slice of the final Unicode scalar in `text`, mirroring upstream's
/// `lastChar` extraction (a surrogate pair stays together).
pub fn lastCodePoint(text: []const u8) []const u8 {
    if (text.len == 0) return text;
    var start = text.len - 1;
    while (start > 0 and (text[start] & 0xc0) == 0x80) start -= 1;
    return text[start..];
}

test "suggestModel: word character trigger" {
    try std.testing.expect(isWordChar('a'));
    try std.testing.expect(isWordChar('_'));
    try std.testing.expect(isWordChar('1'));
    try std.testing.expect(!isWordChar('.'));
}

test "suggestModel: last code point keeps CJK punctuation and emoji intact" {
    try std.testing.expectEqualStrings("。", lastCodePoint("你好。"));
    try std.testing.expectEqualStrings("😀", lastCodePoint("a😀"));
    try std.testing.expectEqualStrings("a", lastCodePoint("a"));
    try std.testing.expectEqualStrings("", lastCodePoint(""));
}
