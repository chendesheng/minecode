//! Layer test root: vs/base (common, browser, parts and their tests).
//!
//! Registered by `zig build test`, `zig build test-base` and
//! `zig build check-tests`. `src/tests.zig` re-exports every layer root for the
//! benchmarks that still need one monolithic test binary.

comptime {
    _ = @import("./support/sort.test.zig");
    _ = @import("./vs/base/test/node/processes/processes.test.zig");
    _ = @import("./vs/base/test/browser/ui/grid/grid.test.zig");
    _ = @import("./vs/base/test/browser/ui/sash/sash.test.zig");
    _ = @import("./vs/base/test/browser/ui/splitview/splitview.test.zig");
    _ = @import("./vs/base/test/browser/ui/centered/centeredViewLayout.test.zig");
    _ = @import("./vs/base/test/common/labels.test.zig");
    _ = @import("./vs/base/test/common/resourceTree.test.zig");
    _ = @import("./vs/base/parts/storage/test/node/storage.test.zig");
    _ = @import("./vs/base/common/glob.zig");
    _ = @import("./vs/base/common/comparers.zig");
    _ = @import("./vs/base/common/buffer.zig");
    _ = @import("./vs/base/common/strings.zig");
    _ = @import("./vs/base/test/common/strings.test.zig");
    _ = @import("./vs/base/common/network.zig");
    _ = @import("./vs/base/common/extpath.zig");
    _ = @import("./vs/base/common/uri.zig");
    _ = @import("./vs/base/test/browser/ui/breadcrumbs/breadcrumbsWidget.test.zig");
    _ = @import("./vs/base/browser/ui/breadcrumbs/breadcrumbsWidget.zig");
    _ = @import("./vs/base/common/cache.zig");
    _ = @import("./vs/base/common/dataTransfer.zig");
    _ = @import("./vs/base/common/mime.zig");
    _ = @import("./vs/base/common/event.zig");
    _ = @import("./vs/base/common/windowDispatch.zig");
    _ = @import("./vs/base/common/promise.zig");
    _ = @import("./vs/base/common/observable.zig");
    _ = @import("./vs/base/common/observableInternal/logging/consoleObservableLogger.zig");
    _ = @import("./vs/base/common/observableInternal/logging/debugger/rpc.zig");
    _ = @import("./vs/base/common/observableInternal/logging/debugger/debuggerRpc.zig");
    _ = @import("./vs/base/common/observableInternal/base.zig");
    _ = @import("./vs/base/common/observableInternal/debugName.zig");
    _ = @import("./vs/base/common/observableInternal/debugLocation.zig");
    _ = @import("./vs/base/common/observableInternal/transaction.zig");
    _ = @import("./vs/base/common/observableInternal/changeTracker.zig");
    _ = @import("./vs/base/common/observableInternal/logging/logging.zig");
}
comptime {
    _ = @import("./vs/base/common/observableInternal/logging/debugGetDependencyGraph.zig");
    _ = @import("./vs/base/common/observableInternal/observables/baseObservable.zig");
    _ = @import("./vs/base/common/observableInternal/observables/observableValue.zig");
    _ = @import("./vs/base/common/observableInternal/observables/observableValueOpts.zig");
    _ = @import("./vs/base/common/observableInternal/observables/lazyObservableValue.zig");
    _ = @import("./vs/base/common/observableInternal/observables/constObservable.zig");
    _ = @import("./vs/base/common/observableInternal/observables/derived.zig");
    _ = @import("./vs/base/common/observableInternal/observables/derivedImpl.zig");
    _ = @import("./vs/base/common/observableInternal/observables/observableSignal.zig");
    _ = @import("./vs/base/common/observableInternal/observables/observableSignalFromEvent.zig");
    _ = @import("./vs/base/common/observableInternal/observables/observableFromEvent.zig");
    _ = @import("./vs/base/common/observableInternal/reactions/autorun.zig");
    _ = @import("./vs/base/common/observableInternal/reactions/autorunImpl.zig");
    _ = @import("./vs/base/common/observableInternal/utils/utils.zig");
    _ = @import("./vs/base/common/observableInternal/utils/utilsCancellation.zig");
    _ = @import("./vs/base/common/observableInternal/utils/runOnChange.zig");
    _ = @import("./vs/base/common/observableInternal/utils/promise.zig");
    _ = @import("./vs/base/common/observableInternal/experimental/reducer.zig");
    _ = @import("./vs/base/common/observableInternal/experimental/utils.zig");
    _ = @import("./vs/base/common/observableInternal/experimental/time.zig");
    _ = @import("./vs/base/common/observableInternal/utils/valueWithChangeEvent.zig");
    _ = @import("./vs/base/common/observableInternal/map.zig");
    _ = @import("./vs/base/common/observableInternal/set.zig");
    _ = @import("./vs/base/common/map.zig");
    _ = @import("./vs/base/common/unicodeCharacters.zig");
}
comptime {
    _ = @import("./vs/base/common/numbers.zig");
    _ = @import("./vs/base/common/utils.zig");
    _ = @import("./vs/base/common/collections.zig");
    _ = @import("./vs/base/common/deadlineTimer.zig");
    _ = @import("./vs/base/common/scrollable.zig");
    _ = @import("./vs/base/browser/ui/scrollbar/scrollbarState.zig");
    _ = @import("./vs/base/browser/ui/scrollbar/horizontalScrollbar.zig");
    _ = @import("./vs/base/test/browser/ui/scrollbar/scrollbarState.test.zig");
    _ = @import("./vs/base/test/browser/ui/list/rangeMap.test.zig");
    _ = @import("./vs/base/test/browser/ui/list/listView.test.zig");
    _ = @import("./vs/base/test/browser/ui/list/listWidget.test.zig");
    _ = @import("./vs/base/test/browser/ui/list/listPaging.test.zig");
    _ = @import("./vs/base/test/browser/ui/table/tableWidget.test.zig");
    _ = @import("./vs/base/test/browser/ui/tree/indexTreeModel.test.zig");
    _ = @import("./vs/base/test/browser/ui/tree/objectTreeModel.test.zig");
    _ = @import("./vs/base/test/browser/ui/tree/abstractTree.test.zig");
    _ = @import("./vs/base/test/browser/ui/tree/compressedObjectTreeModel.test.zig");
    _ = @import("./vs/base/test/browser/ui/tree/objectTree.test.zig");
    _ = @import("./vs/base/test/browser/ui/tree/indexTree.test.zig");
    _ = @import("./vs/base/test/browser/ui/tree/dataTree.test.zig");
    _ = @import("./vs/base/test/browser/ui/tree/asyncDataTree.test.zig");
    _ = @import("./vs/base/test/browser/ui/tree/treeBenchmark.test.zig");
    _ = @import("./vs/base/common/charCode.zig");
    _ = @import("./vs/base/common/color.zig");
    _ = @import("./vs/base/common/arraysFind.zig");
    _ = @import("./vs/base/common/errors.zig");
    _ = @import("./vs/base/common/lifecycle.zig");
    _ = @import("./vs/base/common/cancellation.zig");
}
comptime {
    _ = @import("./vs/base/common/hash.zig");
    _ = @import("./vs/base/common/diff/diffChange.zig");
    _ = @import("./vs/base/common/diff/diff.zig");
    _ = @import("./vs/base/common/search.zig");
    _ = @import("./vs/base/common/hierarchicalKind.zig");
    _ = @import("./vs/base/common/filters.zig");
    _ = @import("./vs/base/test/common/filters.test.zig");
    _ = @import("./vs/base/common/errorMessage.zig");
    _ = @import("./vs/base/common/linkedList.zig");
    _ = @import("./vs/base/test/common/linkedList.test.zig");
    _ = @import("./vs/base/common/linkedText.zig");
    _ = @import("./vs/base/common/fuzzyScorer.zig");
    _ = @import("./vs/base/test/common/fuzzyScorer.test.zig");
    _ = @import("./vs/base/test/browser/comparers.test.zig");
    _ = @import("./vs/base/test/browser/keyboardEvent.test.zig");
    _ = @import("./vs/base/common/severity.zig");
    _ = @import("./vs/base/test/common/linkedText.test.zig");
    _ = @import("./vs/base/common/iconLabels.zig");
    _ = @import("./vs/base/common/actions.zig");
    _ = @import("./vs/base/common/keyCodes.zig");
    _ = @import("./vs/base/common/keybindings.zig");
    _ = @import("./vs/base/test/common/keybindings.test.zig");
    _ = @import("./vs/base/common/platform.zig");
    _ = @import("./vs/base/test/common/keyCodes.test.zig");
    _ = @import("./vs/base/common/keybindingLabels.zig");
    _ = @import("./vs/base/common/keybindingParser.zig");
    _ = @import("./vs/base/parts/ipc/test/node/ipc.net.test.zig");
}
comptime {
    _ = @import("./vs/base/common/paging.zig");
    _ = @import("./vs/base/common/stdUri.zig");
    _ = @import("./vs/base/parts/request/common/request.zig");
    _ = @import("./vs/base/test/common/observables/observable.test.zig");
    _ = @import("./vs/base/test/common/observables/debug.test.zig");
    _ = @import("./vs/base/test/common/observables/debouncedObservable.test.zig");
    _ = @import("./vs/base/test/common/observables/throttledObservable.test.zig");
    _ = @import("./vs/base/test/common/observableInternal/logging/debugger/rpc.test.zig");
    _ = @import("./vs/base/test/common/codicons.test.zig");
}
