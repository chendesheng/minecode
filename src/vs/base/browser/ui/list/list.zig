// Port of the portable list contracts in `src/vs/base/browser/ui/list/list.ts`.
//
// Elements are carried as opaque pointers. `DomRenderer` ports the browser
// `IListRenderer` template contract for DOM-backed lists. Virtualization,
// scrolling and row geometry stay in `listView.zig`.

const std = @import("std");
const ui = @import("ui");

pub const Element = *const anyopaque;

/// Port of `IListVirtualDelegate`.
pub const VirtualDelegate = struct {
    context: *anyopaque,
    get_height: *const fn (context: *anyopaque, element: Element) f64,
    get_template_id: *const fn (context: *anyopaque, element: Element) usize,
    has_dynamic_height: ?*const fn (context: *anyopaque, element: Element) bool = null,
    get_dynamic_height: ?*const fn (context: *anyopaque, element: Element) ?f64 = null,
    set_dynamic_height: ?*const fn (context: *anyopaque, element: Element, height: f64) void = null,
    /// Terminal adaptation for upstream's `getContentWidth(domNode)` reading:
    /// a delegate may publish the content width of a row in cells. When
    /// omitted, `ListView` measures the materialized row's natural cell width.
    get_width: ?*const fn (context: *anyopaque, element: Element) ?usize = null,

    pub fn height(self: VirtualDelegate, element: Element) f64 {
        return self.get_height(self.context, element);
    }

    pub fn templateId(self: VirtualDelegate, element: Element) usize {
        return self.get_template_id(self.context, element);
    }

    pub fn hasDynamicHeight(self: VirtualDelegate, element: Element) bool {
        const callback = self.has_dynamic_height orelse return false;
        return callback(self.context, element);
    }

    pub fn dynamicHeight(self: VirtualDelegate, element: Element) ?f64 {
        const callback = self.get_dynamic_height orelse return null;
        return callback(self.context, element);
    }

    pub fn setDynamicHeight(self: VirtualDelegate, element: Element, value: f64) void {
        const callback = self.set_dynamic_height orelse return;
        callback(self.context, element, value);
    }

    pub fn width(self: VirtualDelegate, element: Element) ?usize {
        const callback = self.get_width orelse return null;
        return callback(self.context, element);
    }
};

/// Port of `CachedListVirtualDelegate<T>`. The upstream subclass provides
/// `estimateHeight` and `getTemplateId`; here those are callbacks, while
/// heights published via `setDynamicHeight` are cached for `getHeight`.
pub const CachedListVirtualDelegate = struct {
    allocator: std.mem.Allocator,
    context: *anyopaque,
    estimate_height: *const fn (context: *anyopaque, element: Element) f64,
    get_template_id: *const fn (context: *anyopaque, element: Element) usize,
    cache: std.AutoHashMapUnmanaged(Element, f64) = .empty,

    pub fn init(
        allocator: std.mem.Allocator,
        context: *anyopaque,
        estimate_height: *const fn (context: *anyopaque, element: Element) f64,
        get_template_id: *const fn (context: *anyopaque, element: Element) usize,
    ) CachedListVirtualDelegate {
        return .{
            .allocator = allocator,
            .context = context,
            .estimate_height = estimate_height,
            .get_template_id = get_template_id,
        };
    }

    pub fn deinit(self: *CachedListVirtualDelegate) void {
        self.cache.deinit(self.allocator);
    }

    pub fn getHeight(self: *const CachedListVirtualDelegate, element: Element) f64 {
        return self.cache.get(element) orelse self.estimate_height(self.context, element);
    }

    pub fn getCachedHeight(self: *const CachedListVirtualDelegate, element: Element) ?f64 {
        return self.cache.get(element);
    }

    pub fn getTemplateId(self: *const CachedListVirtualDelegate, element: Element) usize {
        return self.get_template_id(self.context, element);
    }

    pub fn setDynamicHeight(self: *CachedListVirtualDelegate, element: Element, value: f64) void {
        if (value > 0) self.cache.put(self.allocator, element, value) catch {};
    }

    pub fn interface(self: *CachedListVirtualDelegate) VirtualDelegate {
        return .{
            .context = self,
            .get_height = getHeightCallback,
            .get_template_id = getTemplateIdCallback,
            .set_dynamic_height = setDynamicHeightCallback,
        };
    }

    fn getHeightCallback(context: *anyopaque, element: Element) f64 {
        const self: *CachedListVirtualDelegate = @ptrCast(@alignCast(context));
        return self.getHeight(element);
    }

    fn getTemplateIdCallback(context: *anyopaque, element: Element) usize {
        const self: *CachedListVirtualDelegate = @ptrCast(@alignCast(context));
        return self.getTemplateId(element);
    }

    fn setDynamicHeightCallback(context: *anyopaque, element: Element, value: f64) void {
        const self: *CachedListVirtualDelegate = @ptrCast(@alignCast(context));
        self.setDynamicHeight(element, value);
    }
};

/// Port of `IListRenderer` for DOM rows. Templates are opaque pointers built
/// from `ui` nodes; `renderTemplate` creates the row structure once and
/// `renderElement` updates it for an item. The contract is owned by the UI row
/// host.
pub const DomRowDetails = ui.RowDetails;
pub const DomRenderer = ui.RowRenderer;
