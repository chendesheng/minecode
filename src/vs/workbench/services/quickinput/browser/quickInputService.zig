// Port of src/vs/workbench/services/quickinput/browser/quickInputService.ts.
// The terminal composes this binding with the shared quick-access presenter
// instead of subclassing the platform service.
const contextkey = @import("../../../../platform/contextkey/common/contextkey.zig");
const SignalSubscription = @import("../../../../base/common/event.zig").SignalSubscription;
const IQuickInputService = @import("../../../../platform/quickinput/common/quickInput.zig").IQuickInputService;

pub const QuickInputContext = struct {
    in_quick_input: contextkey.IContextKey,
    show: SignalSubscription = undefined,
    hide: SignalSubscription = undefined,

    pub fn init(keys: contextkey.IContextKeyService) !@This() {
        return .{ .in_quick_input = try keys.createKey("inQuickOpen", .{ .boolean = false }) };
    }

    pub fn registerListeners(self: *@This(), service: IQuickInputService) !void {
        self.show = try service.on_show.listenSignal(self, onShow);
        errdefer self.show.dispose();
        self.hide = try service.on_hide.listenSignal(self, onHide);
    }

    fn onShow(self: *@This()) !void {
        self.in_quick_input.set(.{ .boolean = true });
    }

    fn onHide(self: *@This()) !void {
        self.in_quick_input.reset();
    }

    pub fn dispose(self: *@This()) void {
        self.show.dispose();
        self.hide.dispose();
        self.in_quick_input.reset();
        self.in_quick_input.dispose();
    }
};
