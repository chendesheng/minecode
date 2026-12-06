// Port of `src/vs/base/common/observable.ts`.
//
// This is the public facade for the observable implementation. Only import
// from here in feature code; the `observableInternal` files are the
// implementation mirror.
const std = @import("std");
const base = @import("observableInternal/base.zig");
const deps = @import("observableInternal/commonFacade/deps.zig");
const debugName = @import("observableInternal/debugName.zig");
const debugLocation = @import("observableInternal/debugLocation.zig");
const changeTracker = @import("observableInternal/changeTracker.zig");
const transactionModule = @import("observableInternal/transaction.zig");
const observableValueModule = @import("observableInternal/observables/observableValue.zig");
const observableValueOptsModule = @import("observableInternal/observables/observableValueOpts.zig");
const constObservableModule = @import("observableInternal/observables/constObservable.zig");
const derivedModule = @import("observableInternal/observables/derived.zig");
const derivedImpl = @import("observableInternal/observables/derivedImpl.zig");
const lazyObservableValueModule = @import("observableInternal/observables/lazyObservableValue.zig");
const observableSignalModule = @import("observableInternal/observables/observableSignal.zig");
const observableSignalFromEventModule = @import("observableInternal/observables/observableSignalFromEvent.zig");
const observableFromEventModule = @import("observableInternal/observables/observableFromEvent.zig");
const autorunModule = @import("observableInternal/reactions/autorun.zig");
const autorunImpl = @import("observableInternal/reactions/autorunImpl.zig");
const utils = @import("observableInternal/utils/utils.zig");
const utilsCancellation = @import("observableInternal/utils/utilsCancellation.zig");
const runOnChangeModule = @import("observableInternal/utils/runOnChange.zig");
const valueWithChangeEventModule = @import("observableInternal/utils/valueWithChangeEvent.zig");
const experimentalUtils = @import("observableInternal/experimental/utils.zig");
const experimentalTime = @import("observableInternal/experimental/time.zig");
const experimentalReducer = @import("observableInternal/experimental/reducer.zig");
const promiseUtils = @import("observableInternal/utils/promise.zig");
const mapModule = @import("observableInternal/map.zig");
const setModule = @import("observableInternal/set.zig");

// Base contracts.
pub const Observable = base.Observable;
pub const IObservable = base.Observable;
pub const ErasedObservable = base.ErasedObservable;
pub const IObserver = base.IObserver;
pub const IReader = base.IReader;
pub const IReaderWithStore = base.IReaderWithStore;
pub const ITransaction = base.ITransaction;
pub const ISettable = base.ISettable;
pub const DebugOwner = debugName.DebugOwner;
pub const DebugNameData = debugName.DebugNameData;
pub const DebugLocation = debugLocation.DebugLocation;

// Change tracking.
pub const IChangeContext = changeTracker.IChangeContext;
pub const IChangeTracker = changeTracker.IChangeTracker;
pub const recordChanges = changeTracker.recordChanges;
pub const recordChangesLazy = changeTracker.recordChangesLazy;
pub const RecordChangesTracker = changeTracker.RecordChangesTracker;
pub const RecordChangesSummary = changeTracker.RecordChangesSummary;

// Transactions.
pub const transaction = transactionModule.transaction;
pub const transactionWithName = transactionModule.transactionWithName;
pub const asyncTransaction = transactionModule.asyncTransaction;
pub const globalTransaction = transactionModule.globalTransaction;
pub const subtransaction = transactionModule.subtransaction;
pub const TransactionImpl = transactionModule.TransactionImpl;

// Observable values.
pub const ObservableValue = observableValueModule.ObservableValue;
pub const observableValue = observableValueModule.observableValue;
pub const disposableObservableValue = observableValueModule.disposableObservableValue;
pub const observableValueOpts = observableValueOptsModule.observableValueOpts;
pub const ObservableValueOptions = observableValueOptsModule.ObservableValueOptions;
pub const SettableObservable = observableValueOptsModule.SettableObservable;
pub const LazyObservableValue = lazyObservableValueModule.LazyObservableValue;
pub const constObservable = constObservableModule.constObservable;
pub const ConstObservable = constObservableModule.ConstObservable;

// Derived values.
pub const derived = derivedModule.derived;
pub const derivedOpts = derivedModule.derivedOpts;
pub const derivedHandleChanges = derivedModule.derivedHandleChanges;
pub const derivedWithStore = derivedModule.derivedWithStore;
pub const derivedDisposable = derivedModule.derivedDisposable;
pub const derivedWithSetter = derivedModule.derivedWithSetter;
pub const DerivedWithSetter = derivedModule.DerivedWithSetter;
pub const Derived = derivedModule.Derived;
pub const DerivedReader = derivedModule.DerivedReader;
pub const DerivedOptions = derivedModule.DerivedOptions;
pub const DerivedState = derivedModule.DerivedState;
pub const IDerivedReader = derivedModule.DerivedReader;

// Reactions.
pub const autorun = autorunModule.autorun;
pub const autorunOpts = autorunModule.autorunOpts;
pub const autorunHandleChanges = autorunModule.autorunHandleChanges;
pub const autorunDelta = autorunModule.autorunDelta;
pub const autorunWithStore = autorunModule.autorunWithStore;
pub const autorunWithStoreHandleChanges = autorunModule.autorunWithStoreHandleChanges;
pub const autorunPerKeyedItem = autorunModule.autorunPerKeyedItem;
pub const PerKeyedAutorun = autorunModule.PerKeyedAutorun;
pub const autorunIterableDelta = autorunModule.autorunIterableDelta;
pub const IterableDeltaAutorun = autorunModule.IterableDeltaAutorun;
pub const autorunSelfDisposable = autorunModule.autorunSelfDisposable;
pub const registerAutorunSelfDisposable = autorunModule.registerAutorunSelfDisposable;
pub const StoredAutorun = autorunModule.StoredAutorun;
pub const AutorunObserver = autorunImpl.AutorunObserver;
pub const AutorunReader = autorunImpl.AutorunReader;
pub const AutorunOptions = autorunImpl.AutorunOptions;
pub const AutorunState = autorunImpl.AutorunState;

// Signals and event adapters.
pub const observableSignal = observableSignalModule.observableSignal;
pub const ObservableSignal = observableSignalModule.ObservableSignal;
pub const IObservableSignal = observableSignalModule.ObservableSignal;
pub const observableSignalFromEvent = observableSignalFromEventModule.observableSignalFromEvent;
pub const ObservableSignalFromEvent = observableSignalFromEventModule.ObservableSignalFromEvent;
pub const observableFromEvent = observableFromEventModule.observableFromEvent;
pub const observableFromEventOpts = observableFromEventModule.observableFromEventOpts;
pub const FromEventObservable = observableFromEventModule.FromEventObservable;
pub const FromEventOptions = observableFromEventModule.FromEventOptions;
pub const batchEventsGlobally = observableFromEventModule.batchEventsGlobally;
pub const ObservableMap = mapModule.ObservableMap;
pub const ObservableSet = setModule.ObservableSet;

// Utilities.
pub const keepObserved = utils.keepObserved;
pub const recomputeInitiallyAndOnChange = utils.recomputeInitiallyAndOnChange;
pub const KeepAliveObserver = utils.KeepAliveObserver;
pub const signalFromObservable = utils.signalFromObservable;
pub const derivedObservableWithCache = utils.derivedObservableWithCache;
pub const derivedObservableWithWritableCache = utils.derivedObservableWithWritableCache;
pub const WritableCachedDerived = utils.WritableCachedDerived;
pub const debouncedObservable2 = utils.debouncedObservable2;
pub const DebouncedObservable2 = utils.DebouncedObservable2;
pub const isObservable = utils.isObservable;
pub const RemoveUndefined = runOnChangeModule.RemoveUndefined;
pub const mapObservableArrayCached = utils.mapObservableArrayCached;
pub const wasEventTriggeredRecently = utils.wasEventTriggeredRecently;
pub const WasEventTriggeredRecently = utils.WasEventTriggeredRecently;
pub const debouncedObservable = utils.debouncedObservable;
pub const throttledObservable = utils.throttledObservable;
pub const DebouncedObservable = utils.DebouncedObservable;
pub const ThrottledObservable = utils.ThrottledObservable;
pub const Clock = utils.Clock;
pub const observableFromValueWithChangeEvent = valueWithChangeEventModule.observableFromValueWithChangeEvent;
pub const ValueWithChangeEventFromObservable = valueWithChangeEventModule.ValueWithChangeEventFromObservable;
pub const IValueWithChangeEvent = valueWithChangeEventModule.IValueWithChangeEvent;
pub const derivedConstOnceDefined = experimentalUtils.derivedConstOnceDefined;
pub const latestChangedValue = experimentalUtils.latestChangedValue;
pub const LatestChangedValue = experimentalUtils.LatestChangedValue;
pub const observableReducer = experimentalReducer.observableReducer;
pub const observableReducerSettable = experimentalReducer.observableReducerSettable;
pub const ObservableReducer = experimentalReducer.ObservableReducer;
pub const ReducerOptions = experimentalReducer.ReducerOptions;
pub const TotalTrueTime = experimentalTime.TotalTrueTime;
pub const WasTrueRecently = experimentalTime.WasTrueRecently;
pub const wasTrueRecently = experimentalTime.wasTrueRecently;
pub const waitForState = utilsCancellation.waitForState;
pub const WaitForState = utilsCancellation.WaitForState;
pub const WaitResult = utilsCancellation.WaitResult;
pub const runOnChange = runOnChangeModule.runOnChange;
pub const runOnChangeWithStore = runOnChangeModule.runOnChangeWithStore;
pub const runOnChangeWithCancellationToken = runOnChangeModule.runOnChangeWithCancellationToken;
pub const RunOnChange = runOnChangeModule.RunOnChange;
pub const derivedWithCancellationToken = utilsCancellation.derivedWithCancellationToken;
pub const ObservableLazy = promiseUtils.ObservableLazy;
pub const ObservablePromise = promiseUtils.ObservablePromise;
pub const ObservableLazyPromise = promiseUtils.ObservableLazyPromise;
pub const ObservableResolvedPromise = promiseUtils.ObservableResolvedPromise;
pub const observableFromPromise = promiseUtils.observableFromPromise;
pub const PromiseValue = promiseUtils.PromiseValue;
pub const PromiseResult = promiseUtils.PromiseResult;
pub const WaitForStateError = utilsCancellation.WaitForStateError;
pub const waitForStateWithError = utilsCancellation.waitForStateWithError;
pub const waitForStateCancelable = utilsCancellation.waitForStateCancelable;

// Debugger/logging hooks. The console logger and debugger RPC live in the
// logging subfolder and are initialized by the host.
pub const logging = @import("observableInternal/logging/logging.zig");
pub const consoleObservableLogger = @import("observableInternal/logging/consoleObservableLogger.zig");
pub const strictEquals = deps.strictEquals;

pub fn log(observable_handle: anytype) void {
    if (@TypeOf(observable_handle) == ErasedObservable) {
        consoleObservableLogger.logObservableToConsole(observable_handle);
        return;
    }
    consoleObservableLogger.logObservableToConsole(observable_handle.erased);
}

test "observable facade is importable" {
    _ = std;
}
