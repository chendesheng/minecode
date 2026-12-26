//! Layer test root: vs/platform and the file-watcher tests.
//!
//! Registered by `zig build test`, `zig build test-platform` and
//! `zig build check-tests`. `src/tests.zig` re-exports every layer root for the
//! benchmarks that still need one monolithic test binary.

comptime {
    _ = @import("./vs/platform/windows/electron-main/windowsMainService.zig");
    _ = @import("./vs/platform/opener/test/common/opener.test.zig");
    _ = @import("./vs/platform/terminal/common/terminal.zig");
    _ = @import("./vs/platform/terminal/common/environmentVariableCollection.zig");
    _ = @import("./vs/platform/terminal/common/terminalEnvironment.zig");
    _ = @import("./vs/platform/terminal/common/terminalProfiles.zig");
    _ = @import("./vs/platform/terminal/node/terminalProfiles.zig");
    _ = @import("./vs/platform/terminal/node/pty.zig");
    _ = @import("./vs/platform/terminal/node/ptyWindows.zig");
    _ = @import("./vs/platform/terminal/node/ptyHost.zig");
    _ = @import("./vs/platform/terminal/node/ptyHostService.zig");
    _ = @import("./vs/platform/terminal/test/common/terminalEnvironment.test.zig");
    _ = @import("./vs/platform/terminal/test/node/terminalProfiles.test.zig");
    _ = @import("./vs/platform/terminal/test/node/ptyHostService.test.zig");
    _ = @import("./vs/platform/observable/common/platformObservableUtils.zig");
    _ = @import("./vs/platform/observable/test/common/platformObservableUtils.test.zig");
    _ = @import("./watcher_tests.zig");
    _ = @import("./vs/platform/dialogs/common/dialogs.zig");
    _ = @import("./vs/platform/secrets/test/common/secrets.test.zig");
    _ = @import("./vs/platform/undoRedo/test/common/undoRedoService.test.zig");
    _ = @import("./vs/platform/configuration/common/configuration.zig");
    _ = @import("./vs/platform/configuration/common/configurationVariables.zig");
    _ = @import("./vs/platform/configuration/common/configurations.zig");
    _ = @import("./vs/platform/configuration/common/configurationService.zig");
    _ = @import("./vs/platform/configuration/test/common/configurationService.test.zig");
    _ = @import("./vs/platform/configuration/test/common/configurations.test.zig");
    _ = @import("./vs/platform/configuration/test/common/configurationVariables.test.zig");
    _ = @import("./vs/platform/configuration/test/common/configurationRegistry.test.zig");
    _ = @import("./vs/platform/configuration/test/common/configuration.test.zig");
    _ = @import("./vs/platform/configuration/common/configurationModels.zig");
    _ = @import("./vs/platform/configuration/test/common/configurationModels.test.zig");
    _ = @import("./vs/platform/configuration/common/configurationRegistry.zig");
}
comptime {
    _ = @import("./vs/platform/undoRedo/common/undoRedo.zig");
    _ = @import("./vs/platform/undoRedo/common/undoRedoService.zig");
    _ = @import("./vs/platform/list/test/browser/listService.test.zig");
    _ = @import("./vs/platform/theme/common/theme.zig");
    _ = @import("./vs/platform/theme/common/themeService.zig");
    _ = @import("./vs/platform/theme/common/colorUtils.zig");
    _ = @import("./vs/platform/theme/common/sizeUtils.zig");
    _ = @import("./vs/platform/theme/common/tokenClassificationRegistry.zig");
    _ = @import("./vs/platform/theme/test/common/sizeRegistry.test.zig");
    _ = @import("./vs/platform/theme/test/common/colorUtils.test.zig");
    _ = @import("./vs/platform/commands/common/commands.zig");
    _ = @import("./vs/platform/storage/common/storage.zig");
    _ = @import("./vs/platform/policy/common/policy.zig");
    _ = @import("./vs/platform/files/common/fileService.zig");
    _ = @import("./vs/platform/files/common/inMemoryFilesystemProvider.zig");
    _ = @import("./vs/platform/files/node/diskFileSystemProvider.zig");
    _ = @import("./vs/platform/window/common/window.zig");
    _ = @import("./vs/platform/storage/test/common/storageService.test.zig");
    _ = @import("./vs/platform/commands/test/common/commands.test.zig");
    _ = @import("./vs/platform/progress/common/progress.zig");
    _ = @import("./vs/platform/notification/common/notificationMessage.zig");
    _ = @import("./vs/platform/notification/common/notification.zig");
    _ = @import("./vs/platform/notification/test/common/notificationMessage.test.zig");
    _ = @import("./vs/platform/action/common/action.zig");
    _ = @import("./vs/platform/actions/common/actions.zig");
}
comptime {
    _ = @import("./vs/platform/actions/common/menuService.zig");
    _ = @import("./vs/platform/contextview/browser/contextMenuHandler.zig");
    _ = @import("./vs/platform/keybinding/common/baseResolvedKeybinding.zig");
    _ = @import("./vs/platform/keybinding/common/usLayoutResolvedKeybinding.zig");
    _ = @import("./vs/platform/keybinding/test/common/keybindingsTestUtils.zig");
    _ = @import("./vs/platform/keybinding/test/common/keybindingLabels.test.zig");
    _ = @import("./vs/platform/contextkey/common/scanner.zig");
    _ = @import("./vs/platform/contextkey/common/contextkey.zig");
    _ = @import("./vs/platform/keybinding/common/resolvedKeybindingItem.zig");
    _ = @import("./vs/platform/keybinding/common/keybindingResolver.zig");
    _ = @import("./vs/platform/keybinding/common/keybindingsRegistry.zig");
    _ = @import("./vs/platform/keybinding/common/keybinding.zig");
    _ = @import("./vs/platform/keybinding/common/abstractKeybindingService.zig");
    _ = @import("./vs/platform/keybinding/test/common/abstractKeybindingService.test.zig");
    _ = @import("./vs/platform/keybinding/test/common/keybindingResolver.test.zig");
    _ = @import("./vs/platform/contextkey/test/common/scanner.test.zig");
    _ = @import("./vs/platform/contextkey/test/common/parser.test.zig");
    _ = @import("./vs/platform/contextkey/test/common/contextkey.test.zig");
    _ = @import("./vs/platform/contextkey/test/browser/contextkey.test.zig");
    _ = @import("./vs/platform/log/common/log.zig");
    _ = @import("./vs/platform/log/common/logService.zig");
    _ = @import("./vs/platform/log/test/common/log.test.zig");
    _ = @import("./vs/platform/log/common/bufferLog.zig");
    _ = @import("./vs/platform/log/common/fileLog.zig");
    _ = @import("./vs/platform/hover/test/browser/hoverService.test.zig");
    _ = @import("./vs/platform/quickinput/common/quickInput.zig");
    _ = @import("./vs/platform/quickinput/browser/quickInput.zig");
}
comptime {
    _ = @import("./vs/platform/quickinput/test/browser/quickinput.test.zig");
    _ = @import("./vs/platform/quickinput/common/quickAccess.zig");
    _ = @import("./vs/platform/quickinput/browser/quickAccess.zig");
    _ = @import("./vs/platform/quickinput/browser/pickerQuickAccess.zig");
    _ = @import("./vs/platform/quickinput/browser/commandsQuickAccess.zig");
    _ = @import("./vs/platform/quickinput/browser/quickInputList.zig");
    _ = @import("./vs/platform/extensionManagement/node/extensionSignatureVerificationService.zig");
    _ = @import("./vs/platform/environment/common/environmentService.zig");
    _ = @import("./vs/platform/environment/common/argv.zig");
    _ = @import("./vs/platform/environment/node/argvHelper.zig");
    _ = @import("./vs/platform/environment/test/node/argv.test.zig");
    _ = @import("./vs/platform/environment/test/node/stdin.test.zig");
    _ = @import("./vs/platform/extensionManagement/common/extensionManagementUtil.zig");
    _ = @import("./vs/platform/extensionManagement/test/node/extensionsScannerService.test.zig");
    _ = @import("./vs/platform/extensionManagement/test/common/extensionNls.test.zig");
    _ = @import("./vs/platform/extensionManagement/test/common/extensionGalleryService.test.zig");
    _ = @import("./vs/platform/extensionManagement/test/common/extensionManagementCLI.test.zig");
    _ = @import("./vs/platform/extensionManagement/test/node/extensionManagementService.test.zig");
    _ = @import("./vs/platform/extensions/test/common/extensionValidator.test.zig");
    _ = @import("./vs/platform/markers/common/markers.zig");
    _ = @import("./vs/platform/markers/common/markerService.zig");
    _ = @import("./vs/platform/markers/test/common/markerService.test.zig");
    _ = @import("./vs/platform/files/test/common/files.test.zig");
    _ = @import("./vs/platform/files/test/browser/inmemoryFileService.test.zig");
    _ = @import("./vs/platform/files/test/common/watcher.test.zig");
    _ = @import("./vs/platform/files/test/node/parcelWatcher.test.zig");
}
comptime {
    _ = @import("./vs/platform/files/test/node/nodejsWatcher.test.zig");
    _ = @import("./vs/platform/files/test/node/watcherStats.test.zig");
    _ = @import("./vs/platform/files/test/node/watcherClient.test.zig");
    _ = @import("./vs/platform/request/node/requestService.zig");
    _ = @import("./vs/platform/request/test/node/requestService.test.zig");
    _ = @import("./vs/platform/instantiation/test/common/instantiationService.test.zig");
    _ = @import("./vs/platform/theme/test/common/iconRegistry.test.zig");
    _ = @import("./vs/platform/environment/node/userDataPath.zig");
    _ = @import("./vs/platform/secrets/node/fileSecretBackend.zig");
    _ = @import("./vs/platform/clipboard/browser/clipboardService.zig");
    _ = @import("./vs/platform/product/common/product.zig");
    _ = @import("./vs/platform/telemetry/node/telemetryUtils.zig");
}
