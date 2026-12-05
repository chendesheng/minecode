// Port of the navigation filters and scopes in
// `src/vs/workbench/services/history/common/history.ts`.

pub const GoFilter = enum { NONE, EDITS, NAVIGATION };
pub const GoScope = enum { DEFAULT, EDITOR_GROUP, EDITOR };

pub const NavigationDirection = enum { back, forward, previous, last };

pub const IHistoryService = struct {
    context: *anyopaque,
    add_fn: *const fn (*anyopaque, []const u8) anyerror!void,
    navigate_fn: *const fn (*anyopaque, NavigationDirection, GoFilter) bool,
    reopen_fn: *const fn (*anyopaque) bool,

    pub fn add(self: IHistoryService, resource: []const u8) !void {
        try self.add_fn(self.context, resource);
    }

    pub fn goBack(self: IHistoryService, filter: GoFilter) bool {
        return self.navigate_fn(self.context, .back, filter);
    }

    pub fn goForward(self: IHistoryService, filter: GoFilter) bool {
        return self.navigate_fn(self.context, .forward, filter);
    }

    pub fn goPrevious(self: IHistoryService, filter: GoFilter) bool {
        return self.navigate_fn(self.context, .previous, filter);
    }

    pub fn goLast(self: IHistoryService, filter: GoFilter) bool {
        return self.navigate_fn(self.context, .last, filter);
    }

    pub fn reopenLastClosedEditor(self: IHistoryService) bool {
        return self.reopen_fn(self.context);
    }
};
