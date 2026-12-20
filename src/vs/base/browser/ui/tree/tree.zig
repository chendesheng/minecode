// Port of the portable tree contracts in `src/vs/base/browser/ui/tree/tree.ts`.
//
// Terminal adaptation: `TFilterData` generics, drag/drop contracts
// (`ITreeDragAndDrop`) and browser ARIA accessibility interfaces are omitted
// until their consumers are ported. Model event contracts
// (`CollapseStateChangeEvent`, `TreeListSpliceData`, `TreeModelSpliceEvent`),
// `TreeSorter`, `ObjectTreeElementCollapseState`, `TreeElement`, and
// `IdentityProvider` match upstream.

const std = @import("std");

pub const TreeVisibility = enum { hidden, visible, recurse };

pub fn IdentityProvider(comptime T: type) type {
    return struct {
        context: *anyopaque,
        get_id: *const fn (context: *anyopaque, element: T) []const u8,
    };
}

pub fn TreeFilter(comptime T: type) type {
    return struct {
        context: *anyopaque,
        filter: *const fn (context: *anyopaque, element: T, parent_visibility: TreeVisibility) TreeVisibility,
    };
}

/// Port of `ITreeSorter<T>` from `tree.ts`.
pub fn TreeSorter(comptime T: type) type {
    return struct {
        context: *anyopaque,
        compare: *const fn (context: *anyopaque, element: T, other_element: T) i32,
    };
}

pub const TreeError = error{
    InvalidTreeLocation,
    TreeNotFound,
};

/// Port of `ITreeElement<T>` from `tree.ts`.
/// `collapsible` is tristate (`null` defaults to `collapsed != null` or
/// `children.len > 0` when `allow_non_collapsible_parents` is false).
pub fn TreeElement(comptime T: type) type {
    return struct {
        element: T,
        children: []const TreeElement(T) = &.{},
        collapsible: ?bool = null,
        collapsed: ?bool = null,
    };
}

/// Port of `ObjectTreeElementCollapseState` from `tree.ts`.
pub const ObjectTreeElementCollapseState = enum {
    expanded,
    collapsed,
    /// If the element is already in the tree, preserve its current state. Else, expand it.
    preserve_or_expanded,
    /// If the element is already in the tree, preserve its current state. Else, collapse it.
    preserve_or_collapsed,
};

/// Port of `ICollapseStateChangeEvent<T, TFilterData>` from `tree.ts`.
pub fn CollapseStateChangeEvent(comptime Node: type) type {
    return struct {
        node: *Node,
        deep: bool,
    };
}

/// Port of `ITreeListSpliceData<T, TFilterData>` from `tree.ts`.
pub fn TreeListSpliceData(comptime Node: type) type {
    return struct {
        start: usize,
        delete_count: usize,
        elements: []const *Node,
    };
}

/// Port of `ITreeModelSpliceEvent<T, TFilterData>` from `tree.ts`.
pub fn TreeModelSpliceEvent(comptime Node: type) type {
    return struct {
        inserted_nodes: []const *Node,
        deleted_nodes: []const *Node,
    };
}
