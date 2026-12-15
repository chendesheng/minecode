// Port of the portable list contracts in `src/vs/base/browser/ui/list/list.ts`.
//
// Elements are carried as opaque pointers. `DomRenderer` ports the browser
// `IListRenderer` template contract for DOM-backed lists. Virtualization,
// scrolling and row geometry stay in `listView.zig`.

const ui = @import("ui");

pub const Element = *const anyopaque;

/// Port of `IListVirtualDelegate`.
pub const VirtualDelegate = struct {
    context: *anyopaque,
    get_height: *const fn (context: *anyopaque, element: Element) f64,
    get_template_id: *const fn (context: *anyopaque, element: Element) usize,

    pub fn height(self: VirtualDelegate, element: Element) f64 {
        return self.get_height(self.context, element);
    }

    pub fn templateId(self: VirtualDelegate, element: Element) usize {
        return self.get_template_id(self.context, element);
    }
};

/// Port of `IListRenderer` for DOM rows. Templates are opaque pointers built
/// from `ui` nodes; `renderTemplate` creates the row structure once and
/// `renderElement` updates it for an item. The contract is owned by the UI row
/// host.
pub const DomRowDetails = ui.RowDetails;
pub const DomRenderer = ui.RowRenderer;
