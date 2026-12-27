// Port of `src/vs/platform/environment/common/argv.ts`.
//
// The TypeScript interface lists every switch the desktop CLI accepts. Minecode
// surfaces the launch and extension-management switches it implements as typed
// fields here; the remaining upstream switches stay declared in the option
// table in `../node/argv.zig` so aliases, deprecations and unknown-option
// diagnostics keep matching the pinned CLI. Strings in this struct are owned by
// `arena`; call `deinit` once.
const std = @import("std");
const Allocator = std.mem.Allocator;

pub const NativeParsedArgs = struct {
    arena: std.heap.ArenaAllocator,

    /// Upstream `_`: positional operands after the `--` terminator and after
    /// empty values are removed, in command-line order.
    positionals: []const []const u8 = &.{},

    help: bool = false,
    version: bool = false,
    telemetry: bool = false,
    status: bool = false,
    wait: bool = false,
    wait_marker_file_path: ?[]const u8 = null,
    diff: bool = false,
    merge: bool = false,
    add: bool = false,
    remove: bool = false,
    goto: bool = false,
    new_window: bool = false,
    reuse_window: bool = false,
    agents: bool = false,
    session_title_base64: ?[]const u8 = null,
    locale: ?[]const u8 = null,
    user_data_dir: ?[]const u8 = null,
    profile: ?[]const u8 = null,
    prof_startup: bool = false,
    verbose: bool = false,
    trace: bool = false,
    open_devtools: bool = false,
    log: ?[]const []const u8 = null,
    extensions_dir: ?[]const u8 = null,
    extensions_download_dir: ?[]const u8 = null,
    builtin_extensions_dir: ?[]const u8 = null,
    shared_data_dir: ?[]const u8 = null,

    extension_development_path: ?[]const []const u8 = null,
    extension_tests_path: ?[]const u8 = null,
    extension_development_kind: ?[]const []const u8 = null,
    extension_environment: ?[]const u8 = null,
    inspect_extensions: ?[]const u8 = null,
    inspect_brk_extensions: ?[]const u8 = null,

    disable_extensions: bool = false,
    disable_extension: ?[]const []const u8 = null,
    list_extensions: bool = false,
    show_versions: bool = false,
    category: ?[]const u8 = null,
    install_extension: ?[]const []const u8 = null,
    git_arg: ?[]const []const u8 = null,
    npm_script: ?[]const u8 = null,
    pre_release: bool = false,
    install_builtin_extension: ?[]const []const u8 = null,
    uninstall_extension: ?[]const []const u8 = null,
    update_extensions: bool = false,
    do_not_include_pack_dependencies: bool = false,
    locate_extension: ?[]const []const u8 = null,
    enable_proposed_api: ?[]const []const u8 = null,
    install_source: ?[]const u8 = null,
    force: bool = false,
    do_not_sync: bool = false,

    open_url: bool = false,
    skip_release_notes: bool = false,
    skip_welcome: bool = false,
    disable_telemetry: bool = false,
    telemetry_level: ?[]const u8 = null,
    export_default_configuration: ?[]const u8 = null,
    disable_updates: bool = false,
    disable_workspace_trust: bool = false,
    disable_crash_reporter: bool = false,
    crash_reporter_directory: ?[]const u8 = null,
    logs_path: ?[]const u8 = null,
    remote: ?[]const u8 = null,
    folder_uri: ?[]const []const u8 = null,
    file_uri: ?[]const []const u8 = null,

    /// Minecode additions, not upstream `code` switches.
    editor: bool = false,
    zen: bool = false,
    pager: bool = false,
    /// Private AppKit launch operand, consumed before public CLI parsing.
    desktop_socket: ?[]const u8 = null,
    session: ?[]const u8 = null,

    /// The selected native subcommand (`tunnel`, `serve-web`, `agent` or
    /// `chat`). Minecode rejects these in dispatch; keeping the field lets the
    /// parser and help code follow the upstream subcommand branch.
    subcommand: ?[]const u8 = null,

    pub fn init(allocator: Allocator) NativeParsedArgs {
        return .{ .arena = .init(allocator) };
    }

    pub fn deinit(self: *NativeParsedArgs) void {
        self.arena.deinit();
        self.* = undefined;
    }

    pub const EditorMode = enum { files, goto, diff, merge };

    /// Upstream `code` opens files unless one of the resource-combining modes
    /// is present. `--goto` still opens ordinary files but with positions.
    pub fn editorMode(self: NativeParsedArgs) EditorMode {
        if (self.merge) return .merge;
        if (self.diff) return .diff;
        if (self.goto) return .goto;
        return .files;
    }

    /// Whether the launch is a headless extension-management command.
    pub fn isExtensionManagementCommand(self: NativeParsedArgs) bool {
        return self.list_extensions or
            self.install_extension != null or
            self.install_builtin_extension != null or
            self.uninstall_extension != null or
            self.update_extensions or
            self.locate_extension != null or
            self.install_source != null;
    }

    pub fn hasProposedApiRequest(self: NativeParsedArgs) bool {
        const ids = self.enable_proposed_api orelse return false;
        return ids.len > 0;
    }

    /// The legacy empty-value form `--enable-proposed-api` enables every
    /// extension, matching the previous Minecode startup loop.
    pub fn enablesAllProposedApi(self: NativeParsedArgs) bool {
        const ids = self.enable_proposed_api orelse return false;
        for (ids) |id| if (id.len == 0) return true;
        return false;
    }

    pub fn proposedApiIds(self: NativeParsedArgs) []const []const u8 {
        return self.enable_proposed_api orelse &.{};
    }
};

test "NativeParsedArgs: editor modes and extension dispatch" {
    var args = NativeParsedArgs.init(std.testing.allocator);
    defer args.deinit();
    try std.testing.expectEqual(NativeParsedArgs.EditorMode.files, args.editorMode());
    args.goto = true;
    try std.testing.expectEqual(NativeParsedArgs.EditorMode.goto, args.editorMode());
    args.diff = true;
    try std.testing.expectEqual(NativeParsedArgs.EditorMode.diff, args.editorMode());
    args.merge = true;
    try std.testing.expectEqual(NativeParsedArgs.EditorMode.merge, args.editorMode());

    var extension = NativeParsedArgs.init(std.testing.allocator);
    defer extension.deinit();
    try std.testing.expect(!extension.isExtensionManagementCommand());
    extension.update_extensions = true;
    try std.testing.expect(extension.isExtensionManagementCommand());
}
