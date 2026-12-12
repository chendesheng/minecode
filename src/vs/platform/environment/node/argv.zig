// Port of `src/vs/platform/environment/node/argv.ts`.
//
// Terminal adaptation: the upstream option descriptions are localized at
// runtime; Minecode ships one English table. Descriptions for switches that
// Minecode does not implement yet are still carried here so aliases,
// deprecations, defaults and unknown-option diagnostics match the pinned CLI.
// Help output only shows options with a help category, exactly as upstream.
const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const minimist = @import("minimist");
const common = @import("../common/argv.zig");

/// Upstream `helpCategories` in declaration order.
pub const Category = enum {
    options,
    extensions_management,
    troubleshooting,
    mcp,

    pub fn label(self: Category) []const u8 {
        return switch (self) {
            .options => "Options",
            .extensions_management => "Extensions Management",
            .troubleshooting => "Troubleshooting",
            .mcp => "Model Context Protocol",
        };
    }
};

pub const OptionType = enum { boolean, string, string_array };

pub const Option = struct {
    type: OptionType,
    alias: ?[]const u8 = null,
    /// Old deprecated ids accepted in place of this option.
    deprecates: []const []const u8 = &.{},
    /// Help placeholders; `&.{"file", "file"}` renders `<file> <file>`.
    args: []const []const u8 = &.{},
    description: ?[]const u8 = null,
    deprecation_message: ?[]const u8 = null,
    allow_empty_value: bool = false,
    cat: ?Category = null,
    global: bool = false,
};

pub const Subcommand = struct {
    description: ?[]const u8 = null,
    deprecation_message: ?[]const u8 = null,
    options: []const Entry,
};

pub const Entry = struct {
    id: []const u8,
    option: ?Option = null,
    subcommand: ?Subcommand = null,
};

/// Upstream `NATIVE_CLI_COMMANDS`. The pinned desktop CLI also has a `chat`
/// subcommand, but it is not part of this list.
pub const NATIVE_CLI_COMMANDS = [_][]const u8{ "tunnel", "serve-web", "agent" };

pub const Fields = struct {
    alias: ?[]const u8 = null,
    deprecates: []const []const u8 = &.{},
    args: []const []const u8 = &.{},
    description: ?[]const u8 = null,
    deprecation_message: ?[]const u8 = null,
    allow_empty_value: bool = false,
    cat: ?Category = null,
    global: bool = false,
};

fn makeEntry(id: []const u8, option_type: OptionType, fields: Fields) Entry {
    return .{ .id = id, .option = .{
        .type = option_type,
        .alias = fields.alias,
        .deprecates = fields.deprecates,
        .args = fields.args,
        .description = fields.description,
        .deprecation_message = fields.deprecation_message,
        .allow_empty_value = fields.allow_empty_value,
        .cat = fields.cat,
        .global = fields.global,
    } };
}

pub fn flag(id: []const u8, fields: Fields) Entry {
    return makeEntry(id, .boolean, fields);
}

pub fn string(id: []const u8, fields: Fields) Entry {
    return makeEntry(id, .string, fields);
}

pub fn strings(id: []const u8, fields: Fields) Entry {
    return makeEntry(id, .string_array, fields);
}

pub fn command(id: []const u8, description: ?[]const u8, options: []const Entry) Entry {
    return .{ .id = id, .subcommand = .{ .description = description, .options = options } };
}

// ---------------------------------------------------------------------------
// Subcommands. Kept for parser/help parity with the pinned CLI; Minecode
// dispatch rejects them with the upstream "not supported" message.
// ---------------------------------------------------------------------------

const chat_options = [_]Entry{
    strings("_", .{ .description = "The prompt to use as chat." }),
    string("mode", .{ .alias = "m", .args = &.{"mode"}, .cat = .options, .description = "The mode to use for the chat session. Available options: 'ask', 'edit', 'agent', or the identifier of a custom mode. Defaults to 'agent'." }),
    strings("add-file", .{ .alias = "a", .args = &.{"path"}, .cat = .options, .description = "Add files as context to the chat session." }),
    flag("maximize", .{ .cat = .options, .description = "Maximize the chat session view." }),
    flag("reuse-window", .{ .alias = "r", .cat = .options, .description = "Force to use the last active window for the chat session." }),
    flag("new-window", .{ .alias = "n", .cat = .options, .description = "Force to open an empty window for the chat session." }),
    string("profile", .{ .args = &.{"profileName"}, .cat = .options, .description = "Opens the provided folder or workspace with the given profile and associates the profile with the workspace. If the profile does not exist, a new empty one is created." }),
    flag("help", .{ .alias = "h", .description = "Print usage." }),
};

const cli_options = [_]Entry{
    string("cli-data-dir", .{ .args = &.{"dir"}, .description = "Directory where CLI metadata should be stored." }),
    flag("disable-telemetry", .{}),
    string("telemetry-level", .{}),
};

const tunnel_login_options = [_]Entry{
    string("provider", .{}),
    string("access-token", .{}),
};

const tunnel_user_options = [_]Entry{
    command("login", null, &tunnel_login_options),
};

const tunnel_options = [_]Entry{
    string("cli-data-dir", .{ .args = &.{"dir"}, .description = "Directory where CLI metadata should be stored." }),
    flag("disable-telemetry", .{}),
    string("telemetry-level", .{}),
    command("user", null, &tunnel_user_options),
};

// ---------------------------------------------------------------------------
// `OPTIONS`: the pinned native option table, plus Minecode's own
// `--preview`/`--session` switches.
// ---------------------------------------------------------------------------
pub const OPTIONS = [_]Entry{
    command("chat", "Pass in a prompt to run in a chat session in the current working directory.", &chat_options),
    command("serve-web", "Run a server that displays the editor UI in browsers.", &cli_options),
    command("agent", "Start and interact with AI agent hosts.", &cli_options),
    command("tunnel", "Make the current machine accessible from vscode.dev or other machines through a secure tunnel.", &tunnel_options),

    flag("diff", .{ .alias = "d", .args = &.{ "file", "file" }, .cat = .options, .description = "Compare two files with each other." }),
    flag("merge", .{ .alias = "m", .args = &.{ "path1", "path2", "base", "result" }, .cat = .options, .description = "Perform a three-way merge by providing paths for two modified versions of a file, the common origin of both modified versions and the output file to save merge results." }),
    flag("add", .{ .alias = "a", .args = &.{"folder"}, .cat = .options, .description = "Add folder(s) to the last active window." }),
    flag("remove", .{ .args = &.{"folder"}, .cat = .options, .description = "Remove folder(s) from the last active window." }),
    flag("goto", .{ .alias = "g", .args = &.{"file:line[:character]"}, .cat = .options, .description = "Open a file at the path on the specified line and character position." }),
    flag("new-window", .{ .alias = "n", .cat = .options, .description = "Force to open a new window." }),
    flag("reuse-window", .{ .alias = "r", .cat = .options, .description = "Force to open a file or folder in an already opened window." }),
    flag("agents", .{ .deprecates = &.{"sessions"}, .cat = .options, .description = "Opens the agents window. If a folder is provided, opens a new session with that folder selected." }),
    string("session-title-base64", .{}),
    flag("wait", .{ .alias = "w", .cat = .options, .description = "Wait for the files to be closed before returning." }),
    string("waitMarkerFilePath", .{}),
    string("locale", .{ .args = &.{"locale"}, .cat = .options, .description = "The locale to use (e.g. en-US or zh-TW)." }),
    string("user-data-dir", .{ .args = &.{"dir"}, .cat = .options, .description = "Specifies the directory that user data is kept in. Can be used to open multiple distinct instances of Code." }),
    string("profile", .{ .args = &.{"profileName"}, .cat = .options, .description = "Opens the provided folder or workspace with the given profile and associates the profile with the workspace. If the profile does not exist, a new empty one is created." }),
    flag("help", .{ .alias = "h", .cat = .options, .description = "Print usage." }),

    string("extensions-dir", .{ .deprecates = &.{"extensionHomePath"}, .cat = .extensions_management, .args = &.{"dir"}, .description = "Set the root path for extensions." }),
    string("extensions-download-dir", .{}),
    string("builtin-extensions-dir", .{}),
    string("shared-data-dir", .{}),
    flag("list-extensions", .{ .cat = .extensions_management, .description = "List the installed extensions." }),
    string("agent-plugins-dir", .{}),
    string("agents-user-data-dir", .{}),
    string("agents-extensions-dir", .{}),
    flag("show-versions", .{ .cat = .extensions_management, .description = "Show versions of installed extensions, when using --list-extensions." }),
    string("category", .{ .allow_empty_value = true, .cat = .extensions_management, .description = "Filters installed extensions by provided category, when using --list-extensions.", .args = &.{"category"} }),
    strings("install-extension", .{ .cat = .extensions_management, .args = &.{"ext-id | path | git-url"}, .description = "Installs or updates an extension. The argument is an extension id, a path to a VSIX, or an HTTPS or SSH Git repository URL. The identifier of an extension is '${publisher}.${name}'. Use '--force' argument to update to latest version. To install a specific version provide '@${version}'. For example: 'vscode.csharp@1.2.3'." }),
    strings("git-arg", .{ .cat = .extensions_management, .args = &.{"arg"}, .description = "Pass one argument to git clone for Git extension installs. Repeat for additional arguments." }),
    string("npm-script", .{ .cat = .extensions_management, .args = &.{"name"}, .description = "Run this repository npm script to produce the extension VSIX." }),
    flag("pre-release", .{ .cat = .extensions_management, .description = "Installs the pre-release version of the extension, when using --install-extension" }),
    strings("uninstall-extension", .{ .cat = .extensions_management, .args = &.{"ext-id"}, .description = "Uninstalls an extension." }),
    flag("update-extensions", .{ .cat = .extensions_management, .description = "Update the installed extensions." }),
    strings("enable-proposed-api", .{ .allow_empty_value = true, .cat = .extensions_management, .args = &.{"ext-id"}, .description = "Enables proposed API features for extensions. Can receive one or more extension IDs to enable individually." }),

    strings("add-mcp", .{ .cat = .mcp, .args = &.{"json"}, .description = "Adds a Model Context Protocol server definition to the user profile. Accepts JSON input in the form '{\"name\":\"server-name\",\"command\":...}'" }),

    flag("version", .{ .alias = "v", .cat = .troubleshooting, .description = "Print version." }),
    flag("verbose", .{ .cat = .troubleshooting, .global = true, .description = "Print verbose output (implies --wait)." }),
    strings("log", .{ .cat = .troubleshooting, .args = &.{"level"}, .global = true, .description = "Log level to use. Default is 'info'. Allowed values are 'critical', 'error', 'warn', 'info', 'debug', 'trace', 'off'. You can also configure the log level of an extension by passing extension id and log level in the following format: '${publisher}.${name}:${logLevel}'. For example: 'vscode.csharp:trace'. Can receive one or more such entries." }),
    flag("status", .{ .alias = "s", .cat = .troubleshooting, .description = "Print process usage and diagnostics information." }),
    flag("prof-startup", .{ .cat = .troubleshooting, .description = "Run CPU profiler during startup." }),
    string("prof-append-timers", .{}),
    strings("prof-duration-markers", .{}),
    string("prof-duration-markers-file", .{}),
    flag("no-cached-data", .{}),
    string("prof-startup-prefix", .{}),
    flag("prof-v8-extensions", .{}),
    flag("disable-extensions", .{ .deprecates = &.{"disableExtensions"}, .cat = .troubleshooting, .description = "Disable all installed extensions. This option is not persisted and is effective only when the command opens a new window." }),
    strings("disable-extension", .{ .cat = .troubleshooting, .args = &.{"ext-id"}, .description = "Disable the provided extension. This option is not persisted and is effective only when the command opens a new window." }),
    string("sync", .{ .cat = .troubleshooting, .description = "Turn sync on or off.", .args = &.{"on | off"} }),

    string("inspect-extensions", .{ .allow_empty_value = true, .deprecates = &.{"debugPluginHost"}, .args = &.{"port"}, .cat = .troubleshooting, .description = "Allow debugging and profiling of extensions. Check the developer tools for the connection URI." }),
    string("inspect-brk-extensions", .{ .allow_empty_value = true, .deprecates = &.{"debugBrkPluginHost"}, .args = &.{"port"}, .cat = .troubleshooting, .description = "Allow debugging and profiling of extensions with the extension host being paused after start. Check the developer tools for the connection URI." }),
    flag("disable-lcd-text", .{ .cat = .troubleshooting, .description = "Disable LCD font rendering." }),
    flag("disable-gpu", .{ .cat = .troubleshooting, .description = "Disable GPU hardware acceleration." }),
    flag("disable-chromium-sandbox", .{ .cat = .troubleshooting, .description = "Use this option only when there is requirement to launch the application as sudo user on Linux or when running as an elevated user in an applocker environment on Windows." }),
    flag("sandbox", .{}),
    string("locate-shell-integration-path", .{ .cat = .troubleshooting, .args = &.{"shell"}, .description = "Print the path to a terminal shell integration script. Allowed values are 'bash', 'pwsh', 'zsh' or 'fish'." }),
    flag("telemetry", .{ .cat = .troubleshooting, .description = "Shows all telemetry events which VS code collects." }),

    string("remote", .{ .allow_empty_value = true }),
    strings("folder-uri", .{ .cat = .options, .args = &.{"uri"} }),
    strings("file-uri", .{ .cat = .options, .args = &.{"uri"} }),

    strings("locate-extension", .{}),
    strings("extensionDevelopmentPath", .{}),
    strings("extensionDevelopmentKind", .{}),
    string("extensionTestsPath", .{}),
    string("extensionEnvironment", .{}),
    string("debugId", .{}),
    flag("debugRenderer", .{}),
    string("inspect-ptyhost", .{ .allow_empty_value = true }),
    string("inspect-brk-ptyhost", .{ .allow_empty_value = true }),
    string("inspect-agenthost", .{ .allow_empty_value = true }),
    string("inspect-brk-agenthost", .{ .allow_empty_value = true }),
    string("inspect-sharedprocess", .{ .allow_empty_value = true }),
    string("inspect-brk-sharedprocess", .{ .allow_empty_value = true }),
    string("export-default-configuration", .{}),
    string("export-policy-data", .{ .allow_empty_value = true }),
    string("export-default-keybindings", .{ .allow_empty_value = true }),
    string("install-source", .{}),
    flag("enable-smoke-test-driver", .{}),
    flag("skip-sessions-welcome", .{}),
    flag("logExtensionHostCommunication", .{}),
    flag("skip-release-notes", .{}),
    flag("skip-welcome", .{}),
    flag("disable-telemetry", .{}),
    string("telemetry-level", .{}),
    flag("disable-updates", .{}),
    flag("share-secrets-with-agents-app", .{}),
    flag("transient", .{ .cat = .troubleshooting, .description = "Run with temporary data and extension directories, as if launched for the first time." }),
    flag("use-inmemory-secretstorage", .{ .deprecates = &.{"disable-keytar"} }),
    string("password-store", .{}),
    flag("disable-workspace-trust", .{}),
    flag("disable-crash-reporter", .{}),
    string("crash-reporter-directory", .{}),
    string("crash-reporter-id", .{}),
    flag("skip-add-to-recently-opened", .{}),
    flag("open-url", .{}),
    flag("file-write", .{}),
    flag("file-chmod", .{}),
    strings("install-builtin-extension", .{}),
    flag("force", .{}),
    flag("do-not-sync", .{}),
    flag("do-not-include-pack-dependencies", .{}),
    flag("trace", .{}),
    flag("trace-memory-infra", .{}),
    string("trace-category-filter", .{}),
    string("trace-options", .{}),
    flag("preserve-env", .{}),
    flag("force-user-env", .{}),
    flag("force-disable-user-env", .{}),
    flag("open-devtools", .{}),
    flag("disable-gpu-sandbox", .{}),
    string("logsPath", .{}),
    flag("__enable-file-policy", .{}),
    string("editSessionId", .{}),
    string("continueOn", .{}),
    flag("enable-coi", .{}),
    string("unresponsive-sample-interval", .{}),
    string("unresponsive-sample-period", .{}),
    flag("enable-rdp-display-tracking", .{}),
    flag("disable-layout-restore", .{}),
    flag("disable-experiments", .{}),

    // Chromium flags.
    flag("no-proxy-server", .{}),
    // Minimist would otherwise treat `--no-sandbox` as `--sandbox=false`.
    flag("no-sandbox", .{ .alias = "sandbox" }),
    string("proxy-server", .{}),
    string("proxy-bypass-list", .{}),
    string("proxy-pac-url", .{}),
    string("js-flags", .{}),
    string("inspect", .{ .allow_empty_value = true }),
    string("inspect-brk", .{ .allow_empty_value = true }),
    flag("nolazy", .{}),
    string("force-device-scale-factor", .{}),
    flag("force-renderer-accessibility", .{}),
    flag("ignore-certificate-errors", .{}),
    flag("allow-insecure-localhost", .{}),
    string("log-net-log", .{}),
    string("vmodule", .{}),
    strings("_urls", .{}),
    flag("disable-dev-shm-usage", .{}),
    flag("profile-temp", .{}),
    string("ozone-platform", .{}),
    string("enable-tracing", .{}),
    string("trace-startup-format", .{}),
    string("trace-startup-file", .{}),
    string("trace-startup-duration", .{}),
    string("xdg-portal-required-version", .{}),

    // Minecode additions for terminal launches.
    flag("editor", .{ .cat = .options, .description = "Edit files for a calling program and return when they close. Discarding changes returns failure." }),
    flag("zen", .{ .cat = .options, .description = "Start the workbench in Zen Mode." }),
    flag("pager", .{ .cat = .options, .description = "Read standard input in the interactive read-only pager." }),
    flag("preview", .{ .cat = .options, .description = "Open a single file in the read-only terminal preview." }),
    string("session", .{ .cat = .options, .args = &.{"file"}, .description = "Restore the saved editor group from a session file." }),
};

// ---------------------------------------------------------------------------
// Parsing
// ---------------------------------------------------------------------------

pub const Value = union(enum) {
    boolean: bool,
    string: []const u8,
    strings: []const []const u8,
};

/// A parsed option set. All strings are allocated in the arena supplied to
/// `parseArgs`; the caller owns that arena. `values` keeps upstream's
/// insertion-ordered object semantics.
pub const Parsed = struct {
    positionals: []const []const u8 = &.{},
    values: std.StringArrayHashMapUnmanaged(Value) = .empty,
    subcommand: ?[]const u8 = null,
    subcommand_values: ?*Parsed = null,

    pub fn get(self: *const Parsed, id: []const u8) ?Value {
        return self.values.get(id);
    }

    pub fn getBool(self: *const Parsed, id: []const u8) bool {
        const value = self.get(id) orelse return false;
        return value == .boolean and value.boolean;
    }

    pub fn getString(self: *const Parsed, id: []const u8) ?[]const u8 {
        const value = self.get(id) orelse return null;
        return switch (value) {
            .string => |text| text,
            else => null,
        };
    }

    pub fn getStrings(self: *const Parsed, id: []const u8) ?[]const []const u8 {
        const value = self.get(id) orelse return null;
        return switch (value) {
            .strings => |list| list,
            .string => |text| &.{text},
            .boolean => null,
        };
    }
};

pub const ErrorReporter = struct {
    context: *anyopaque = undefined,
    on_unknown_option: *const fn (context: *anyopaque, id: []const u8) void = noopUnknown,
    on_multiple_values: *const fn (context: *anyopaque, id: []const u8, used_value: []const u8) void = noopMultiple,
    on_empty_value: *const fn (context: *anyopaque, id: []const u8) void = noopEmpty,
    on_deprecated_option: *const fn (context: *anyopaque, deprecated_id: []const u8, message: []const u8) void = noopDeprecated,
    get_subcommand_reporter: ?*const fn (context: *anyopaque, command: []const u8) ?ErrorReporter = null,

    fn noopUnknown(_: *anyopaque, _: []const u8) void {}
    fn noopMultiple(_: *anyopaque, _: []const u8, _: []const u8) void {}
    fn noopEmpty(_: *anyopaque, _: []const u8) void {}
    fn noopDeprecated(_: *anyopaque, _: []const u8, _: []const u8) void {}

    pub fn ignoring() ErrorReporter {
        return .{ .context = undefined };
    }
};

fn findEntry(entries: []const Entry, id: []const u8) ?*const Entry {
    for (entries) |*candidate| {
        if (std.mem.eql(u8, candidate.id, id)) return candidate;
    }
    return null;
}

fn isSubcommand(entry: *const Entry) bool {
    return entry.subcommand != null;
}

fn subcommandOf(entry: *const Entry) Subcommand {
    return entry.subcommand.?;
}

/// Port of upstream `parseArgs`. The option table is explicit instead of a
/// TypeScript mapped type. A subcommand result is stored in
/// `subcommand_values`; the caller owns the supplied arena.
pub fn parseArgs(
    arena: Allocator,
    args: []const []const u8,
    options: []const Entry,
    error_reporter: ?ErrorReporter,
) !Parsed {
    const reporter = error_reporter orelse ErrorReporter.ignoring();

    // Find the first non-option arg that names a subcommand. Like upstream,
    // this happens before values are paired with flags.
    var first_possible_command: ?[]const u8 = null;
    for (args) |arg| {
        if (arg.len == 0 or arg[0] == '-') continue;
        if (findEntry(options, arg)) |entry| {
            if (isSubcommand(entry)) {
                first_possible_command = arg;
                break;
            }
        }
    }

    var alias_map = std.ArrayListUnmanaged(minimist.Alias).empty;
    var string_options = std.ArrayListUnmanaged([]const u8).empty;
    var boolean_options = std.ArrayListUnmanaged([]const u8).empty;
    var global_options = std.ArrayListUnmanaged(Entry).empty;
    try string_options.append(arena, "_");

    var selected_command: ?Subcommand = null;
    for (options) |*entry| {
        if (isSubcommand(entry)) {
            if (first_possible_command != null and std.mem.eql(u8, entry.id, first_possible_command.?)) {
                selected_command = subcommandOf(entry);
            }
        } else {
            const option = entry.option.?;
            if (option.alias) |alias| {
                // The alias slice must outlive the loop iteration; `&.{alias}`
                // would point at a stack temporary.
                const aliases = try arena.alloc([]const u8, 1);
                aliases[0] = alias;
                try alias_map.append(arena, .{ .name = entry.id, .aliases = aliases });
            }
            switch (option.type) {
                .string, .string_array => {
                    try string_options.append(arena, entry.id);
                    try string_options.appendSlice(arena, option.deprecates);
                },
                .boolean => {
                    try boolean_options.append(arena, entry.id);
                    try boolean_options.appendSlice(arena, option.deprecates);
                },
            }
            if (option.global) try global_options.append(arena, entry.*);
        }
    }

    if (selected_command != null and first_possible_command != null) {
        var sub_entries = std.ArrayListUnmanaged(Entry).empty;
        try sub_entries.appendSlice(arena, global_options.items);
        try sub_entries.appendSlice(arena, selected_command.?.options);
        var sub_args = std.ArrayListUnmanaged([]const u8).empty;
        for (args) |arg| {
            if (std.mem.eql(u8, arg, first_possible_command.?)) continue;
            try sub_args.append(arena, arg);
        }
        const sub_reporter = if (reporter.get_subcommand_reporter) |get| get(reporter.context, first_possible_command.?) else null;
        const parsed_sub = try arena.create(Parsed);
        parsed_sub.* = try parseArgs(arena, sub_args.items, sub_entries.items, sub_reporter);
        return .{
            .positionals = &.{},
            .subcommand = first_possible_command,
            .subcommand_values = parsed_sub,
        };
    }

    // Pre-process `--no-KEY` where `no-KEY` is a declared boolean: minimist
    // would otherwise strip the prefix and set KEY=false.
    var no_booleans = std.ArrayListUnmanaged([]const u8).empty;
    var filtered_args = std.ArrayListUnmanaged([]const u8).empty;
    for (args) |arg| {
        if (std.mem.startsWith(u8, arg, "--no-")) {
            const no_key = arg[2..];
            for (boolean_options.items) |boolean_id| {
                if (std.mem.eql(u8, boolean_id, no_key)) {
                    try no_booleans.append(arena, no_key);
                    break;
                }
            } else {
                try filtered_args.append(arena, arg);
                continue;
            }
            continue;
        }
        try filtered_args.append(arena, arg);
    }

    var parsed_min = try minimist.parse(arena, filtered_args.items, .{
        .string = string_options.items,
        .boolean = boolean_options.items,
        .alias = alias_map.items,
    });

    for (no_booleans.items) |no_key| {
        try parsed_min.setBoolean(no_key, true);
    }

    var result = Parsed{};
    result.positionals = try parsed_min.positionals(arena);

    // Upstream deletes `_` first and then walks the declared option table,
    // consuming canonical ids, aliases and deprecated spellings. Everything
    // left is reported as unknown.
    var consumed = std.StringHashMapUnmanaged(void).empty;
    try consumed.put(arena, "_", {});

    // Preserve every top-level key before mutating the parsed tree, because
    // minimist's result keeps insertion order and upstream reports leftovers
    // in that order.
    const keys = try parsed_min.topLevelKeys(arena);

    for (options) |*entry| {
        if (isSubcommand(entry)) continue;
        // Upstream deletes `_` before walking the table, so a declared `_`
        // option never reads a value here; positionals were normalized above.
        if (std.mem.eql(u8, entry.id, "_")) {
            try consumed.put(arena, entry.id, {});
            continue;
        }
        const option = entry.option.?;
        if (option.alias) |alias| try consumed.put(arena, alias, {});

        var val: ?minimist.Value = parsed_min.get(entry.id);
        if (option.deprecates.len > 0) {
            for (option.deprecates) |deprecated_id| {
                if (parsed_min.get(deprecated_id)) |deprecated_value| {
                    const val_present = if (val) |current| valueTruthy(current) else false;
                    if (!val_present) {
                        val = deprecated_value;
                        if (valueTruthy(deprecated_value)) {
                            const message = option.deprecation_message orelse (try std.fmt.allocPrint(arena, "Use {s} instead.", .{entry.id}));
                            reporter.on_deprecated_option(reporter.context, deprecated_id, message);
                        }
                    }
                    try consumed.put(arena, deprecated_id, {});
                }
            }
        }

        if (val) |unwrapped| {
            switch (option.type) {
                .string_array => {
                    const list = unwrapped.toStrings(arena) catch &[_][]const u8{};
                    if (option.allow_empty_value) {
                        try result.values.put(arena, entry.id, .{ .strings = list });
                    } else {
                        var sanitized = std.ArrayListUnmanaged([]const u8).empty;
                        for (list) |value| if (value.len > 0) try sanitized.append(arena, value);
                        if (sanitized.items.len != list.len) {
                            reporter.on_empty_value(reporter.context, entry.id);
                        }
                        if (sanitized.items.len > 0) {
                            try result.values.put(arena, entry.id, .{ .strings = sanitized.items });
                        }
                    }
                },
                .string => {
                    if (unwrapped.isArray()) {
                        const list = try unwrapped.toStrings(arena);
                        if (list.len > 0) {
                            const last = list[list.len - 1];
                            reporter.on_multiple_values(reporter.context, entry.id, last);
                            try result.values.put(arena, entry.id, .{ .string = last });
                        }
                    } else {
                        const text = switch (unwrapped) {
                            .string => |value| value,
                            else => "",
                        };
                        if (text.len == 0 and !option.allow_empty_value) {
                            reporter.on_empty_value(reporter.context, entry.id);
                        } else {
                            try result.values.put(arena, entry.id, .{ .string = text });
                        }
                    }
                },
                .boolean => {
                    const enabled = valueTruthy(unwrapped);
                    try result.values.put(arena, entry.id, .{ .boolean = enabled });
                },
            }
            if (option.deprecation_message) |message| {
                reporter.on_deprecated_option(reporter.context, entry.id, message);
            }
        }
        try consumed.put(arena, entry.id, {});
    }

    for (keys) |key| {
        if (consumed.contains(key)) continue;
        reporter.on_unknown_option(reporter.context, key);
    }

    return result;
}

fn valueTruthy(value: minimist.Value) bool {
    return switch (value) {
        .boolean => |flag_value| flag_value,
        .number => |number| number != 0 and !std.math.isNan(number),
        .string => |text| text.len > 0,
        .array => |items| items.len > 0,
        .object => true,
        .null => false,
    };
}

// ---------------------------------------------------------------------------
// Help and version formatting
// ---------------------------------------------------------------------------

fn formatUsage(arena: Allocator, option_id: []const u8, option: Option) ![]const u8 {
    var args_text = std.ArrayListUnmanaged([]const u8).empty;
    if (option.args.len > 0) {
        for (option.args) |arg| try args_text.append(arena, try std.fmt.allocPrint(arena, "<{s}>", .{arg}));
    }
    const suffix = if (args_text.items.len > 0) try std.mem.concat(arena, u8, &.{ " ", try std.mem.join(arena, " ", args_text.items) }) else "";
    if (option.alias) |alias| {
        return std.fmt.allocPrint(arena, "-{s} --{s}{s}", .{ alias, option_id, suffix });
    }
    return std.fmt.allocPrint(arena, "--{s}{s}", .{ option_id, suffix });
}

const UsageText = struct { usage: []const u8, description: []const u8 };

fn wrapText(arena: Allocator, text: []const u8, columns: usize) ![]const []const u8 {
    var lines = std.ArrayListUnmanaged([]const u8).empty;
    var remaining = text;
    while (remaining.len > 0) {
        var index: usize = undefined;
        if (remaining.len < columns) {
            index = remaining.len;
        } else {
            // JS `lastIndexOf(' ', columns)` searches from `columns` backwards.
            var found: ?usize = null;
            var position = @min(columns, remaining.len - 1);
            while (true) {
                if (remaining[position] == ' ') {
                    found = position;
                    break;
                }
                if (position == 0) break;
                position -= 1;
            }
            if (found) |found_index| {
                index = found_index;
            } else {
                // Upstream would slice with -1 here; a long unbroken word wraps
                // at the terminal width instead of dropping its last character.
                index = columns;
            }
        }
        if (index == 0) index = @min(columns, remaining.len);
        const line = std.mem.trim(u8, remaining[0..index], " ");
        remaining = std.mem.trimStart(u8, remaining[index..], " ");
        try lines.append(arena, line);
    }
    return lines.items;
}

fn formatUsageTexts(arena: Allocator, usages: []const UsageText, columns: usize) ![]const []const u8 {
    var max_length: usize = 12;
    for (usages) |usage| max_length = @max(max_length, usage.usage.len);
    const arg_length = max_length + 3; // left padding + right padding

    var result = std.ArrayListUnmanaged([]const u8).empty;
    if (columns < arg_length + 25) {
        // Condensed version on narrow terminals.
        for (usages) |usage| {
            try result.append(arena, try std.fmt.allocPrint(arena, "  {s}", .{usage.usage}));
            try result.append(arena, try std.fmt.allocPrint(arena, "      {s}", .{usage.description}));
        }
        return result.items;
    }

    const description_columns = columns - arg_length - 1;
    for (usages) |usage| {
        const wrapped = try wrapText(arena, usage.description, description_columns);
        const padding = if (arg_length > usage.usage.len + 2) try arena.alloc(u8, arg_length - usage.usage.len - 2) else try arena.alloc(u8, 0);
        @memset(padding, ' ');
        var first = try std.fmt.allocPrint(arena, "  {s}{s}", .{ usage.usage, padding });
        if (wrapped.len > 0) first = try std.mem.concat(arena, u8, &.{ first, wrapped[0] });
        try result.append(arena, first);
        var line_index: usize = 1;
        while (line_index < wrapped.len) : (line_index += 1) {
            const indent = try arena.alloc(u8, arg_length);
            @memset(indent, ' ');
            try result.append(arena, try std.mem.concat(arena, u8, &.{ indent, wrapped[line_index] }));
        }
    }
    return result.items;
}

fn optionUsageTexts(arena: Allocator, options: []const Entry, category: ?Category) ![]const UsageText {
    var usages = std.ArrayListUnmanaged(UsageText).empty;
    for (options) |*entry| {
        if (isSubcommand(entry)) {
            const sub = subcommandOf(entry);
            if (category != null) continue;
            if (sub.description) |description| {
                try usages.append(arena, .{
                    .usage = try std.fmt.allocPrint(arena, "--{s}", .{entry.id}),
                    .description = description,
                });
            }
            continue;
        }
        const option = entry.option.?;
        if (category) |wanted| {
            if (option.cat != wanted) continue;
        } else {
            if (option.cat != null) continue;
        }
        const description = option.description orelse continue;
        try usages.append(arena, .{
            .usage = try formatUsage(arena, entry.id, option),
            .description = description,
        });
    }
    return usages.items;
}

/// Upstream `formatOptions`: returns the help lines for one option table.
pub fn formatOptions(arena: Allocator, options: []const Entry, columns: usize) ![]const []const u8 {
    var usages = std.ArrayListUnmanaged(UsageText).empty;
    for (options) |*entry| {
        if (isSubcommand(entry)) {
            const description = subcommandOf(entry).description orelse continue;
            try usages.append(arena, .{
                .usage = try std.fmt.allocPrint(arena, "--{s}", .{entry.id}),
                .description = description,
            });
            continue;
        }
        const option = entry.option.?;
        try usages.append(arena, .{
            .usage = try formatUsage(arena, entry.id, option),
            .description = option.description orelse "",
        });
    }
    return formatUsageTexts(arena, usages.items, columns);
}

pub const HelpCapabilities = struct {
    no_pipe: bool = false,
    no_input_files: bool = false,
    is_chat: bool = false,
};

pub fn buildStdinMessage(arena: Allocator, executable_name: []const u8, is_chat: bool) ![]const u8 {
    const example = if (builtin.os.tag == .windows)
        if (is_chat)
            try std.fmt.allocPrint(arena, "echo Hello World | {s} chat <prompt> -", .{executable_name})
        else
            try std.fmt.allocPrint(arena, "echo Hello World | {s} -", .{executable_name})
    else if (is_chat)
        try std.fmt.allocPrint(arena, "ps aux | grep code | {s} chat <prompt> -", .{executable_name})
    else
        try std.fmt.allocPrint(arena, "ps aux | grep code | {s} -", .{executable_name});
    return std.fmt.allocPrint(arena, "To read from stdin, append '-' (e.g. '{s}')", .{example});
}

/// Upstream `buildHelpMessage`. `columns` comes from the caller because
/// `process.stdout.isTTY/columns` is a terminal-host concern.
pub fn buildHelpMessage(
    arena: Allocator,
    product_name: []const u8,
    executable_name: []const u8,
    version: []const u8,
    options: []const Entry,
    columns: usize,
    capabilities: HelpCapabilities,
) ![]const u8 {
    var lines = std.ArrayListUnmanaged([]const u8).empty;
    try lines.append(arena, try std.fmt.allocPrint(arena, "{s} {s}", .{ product_name, version }));
    try lines.append(arena, "");

    const input_files = if (capabilities.no_input_files)
        ""
    else if (capabilities.is_chat)
        " [prompt]"
    else
        " [paths...]";
    const subcommand = if (capabilities.is_chat) " chat" else "";
    try lines.append(arena, try std.fmt.allocPrint(arena, "Usage: {s}{s} [options]{s}", .{ executable_name, subcommand, input_files }));
    try lines.append(arena, "");

    if (!capabilities.no_pipe) {
        try lines.append(arena, try buildStdinMessage(arena, executable_name, capabilities.is_chat));
        try lines.append(arena, "");
    }

    // Categories appear in first-declaration order, as in JS object insertion
    // order.
    var seen_categories = std.ArrayListUnmanaged(Category).empty;
    for (options) |*entry| {
        const option = entry.option orelse continue;
        const category = option.cat orelse continue;
        if (!containsCategory(seen_categories.items, category)) try seen_categories.append(arena, category);
    }
    for (seen_categories.items) |category| {
        try lines.append(arena, category.label());
        const usages = try optionUsageTexts(arena, options, category);
        try lines.appendSlice(arena, try formatUsageTexts(arena, usages, columns));
        try lines.append(arena, "");
    }

    var subcommand_usages = std.ArrayListUnmanaged(UsageText).empty;
    for (options) |*entry| {
        if (!isSubcommand(entry)) continue;
        const sub = subcommandOf(entry);
        const description = sub.description orelse continue;
        try subcommand_usages.append(arena, .{ .usage = entry.id, .description = description });
    }
    if (subcommand_usages.items.len > 0) {
        try lines.append(arena, "Subcommands");
        try lines.appendSlice(arena, try formatUsageTexts(arena, subcommand_usages.items, columns));
        try lines.append(arena, "");
    }

    return std.mem.join(arena, "\n", lines.items);
}

fn containsCategory(categories: []const Category, category: Category) bool {
    for (categories) |candidate| if (candidate == category) return true;
    return false;
}

/// Upstream `buildVersionMessage` prints version, commit and the Node
/// `process.arch` name on consecutive lines.
pub fn buildVersionMessage(arena: Allocator, version: ?[]const u8, commit: ?[]const u8, arch: []const u8) ![]const u8 {
    return std.fmt.allocPrint(arena, "{s}\n{s}\n{s}", .{
        version orelse "Unknown version",
        commit orelse "Unknown commit",
        arch,
    });
}

/// Node's `process.arch` spelling for the host target, so `--version` keeps
/// the upstream build-information format.
pub fn nativeArchName() []const u8 {
    return switch (builtin.cpu.arch) {
        .x86_64 => "x64",
        .aarch64 => "arm64",
        .arm, .armeb => "arm",
        .x86 => "ia32",
        .riscv64 => "riscv64",
        .powerpc64le => "ppc64",
        .s390x => "s390x",
        else => @tagName(builtin.cpu.arch),
    };
}

/// Convert the generic parsed option set into Minecode's typed native result.
/// Values stay arena-owned by the returned struct.
pub fn parseNativeArgs(allocator: Allocator, args: []const []const u8, reporter: ?ErrorReporter) !common.NativeParsedArgs {
    var result = common.NativeParsedArgs.init(allocator);
    errdefer result.deinit();
    const arena = result.arena.allocator();
    const parsed = try parseArgs(arena, args, &OPTIONS, reporter);

    // The desktop CLI splits subcommands off before normalizing options;
    // Minecode dispatch rejects them, but remember which one was selected.
    if (parsed.subcommand) |subcommand| {
        result.subcommand = subcommand;
        return result;
    }

    result.positionals = parsed.positionals;
    result.help = parsed.getBool("help");
    result.version = parsed.getBool("version");
    result.telemetry = parsed.getBool("telemetry");
    result.status = parsed.getBool("status");
    result.wait = parsed.getBool("wait");
    result.wait_marker_file_path = parsed.getString("waitMarkerFilePath");
    result.diff = parsed.getBool("diff");
    result.merge = parsed.getBool("merge");
    result.add = parsed.getBool("add");
    result.remove = parsed.getBool("remove");
    result.goto = parsed.getBool("goto");
    result.new_window = parsed.getBool("new-window");
    result.reuse_window = parsed.getBool("reuse-window");
    result.agents = parsed.getBool("agents");
    result.session_title_base64 = parsed.getString("session-title-base64");
    result.locale = parsed.getString("locale");
    result.user_data_dir = parsed.getString("user-data-dir");
    result.profile = parsed.getString("profile");
    result.prof_startup = parsed.getBool("prof-startup");
    result.verbose = parsed.getBool("verbose");
    result.trace = parsed.getBool("trace");
    result.open_devtools = parsed.getBool("open-devtools");
    result.log = parsed.getStrings("log");
    result.extensions_dir = parsed.getString("extensions-dir");
    result.extensions_download_dir = parsed.getString("extensions-download-dir");
    result.builtin_extensions_dir = parsed.getString("builtin-extensions-dir");
    result.shared_data_dir = parsed.getString("shared-data-dir");

    result.extension_development_path = parsed.getStrings("extensionDevelopmentPath");
    result.extension_tests_path = parsed.getString("extensionTestsPath");
    result.extension_development_kind = parsed.getStrings("extensionDevelopmentKind");
    result.extension_environment = parsed.getString("extensionEnvironment");
    result.inspect_extensions = parsed.getString("inspect-extensions");
    result.inspect_brk_extensions = parsed.getString("inspect-brk-extensions");

    result.disable_extensions = parsed.getBool("disable-extensions");
    result.disable_extension = parsed.getStrings("disable-extension");
    result.list_extensions = parsed.getBool("list-extensions");
    result.show_versions = parsed.getBool("show-versions");
    result.category = parsed.getString("category");
    result.install_extension = parsed.getStrings("install-extension");
    result.git_arg = parsed.getStrings("git-arg");
    result.npm_script = parsed.getString("npm-script");
    result.pre_release = parsed.getBool("pre-release");
    result.install_builtin_extension = parsed.getStrings("install-builtin-extension");
    result.uninstall_extension = parsed.getStrings("uninstall-extension");
    result.update_extensions = parsed.getBool("update-extensions");
    result.do_not_include_pack_dependencies = parsed.getBool("do-not-include-pack-dependencies");
    result.locate_extension = parsed.getStrings("locate-extension");
    result.enable_proposed_api = parsed.getStrings("enable-proposed-api");
    result.install_source = parsed.getString("install-source");
    result.force = parsed.getBool("force");
    result.do_not_sync = parsed.getBool("do-not-sync");

    result.open_url = parsed.getBool("open-url");
    result.skip_release_notes = parsed.getBool("skip-release-notes");
    result.skip_welcome = parsed.getBool("skip-welcome");
    result.disable_telemetry = parsed.getBool("disable-telemetry");
    result.telemetry_level = parsed.getString("telemetry-level");
    result.export_default_configuration = parsed.getString("export-default-configuration");
    result.disable_updates = parsed.getBool("disable-updates");
    result.disable_workspace_trust = parsed.getBool("disable-workspace-trust");
    result.disable_crash_reporter = parsed.getBool("disable-crash-reporter");
    result.crash_reporter_directory = parsed.getString("crash-reporter-directory");
    result.logs_path = parsed.getString("logsPath");
    result.remote = parsed.getString("remote");
    result.folder_uri = parsed.getStrings("folder-uri");
    result.file_uri = parsed.getStrings("file-uri");

    result.editor = parsed.getBool("editor");
    result.zen = parsed.getBool("zen");
    result.pager = parsed.getBool("pager");
    result.preview = parsed.getBool("preview");
    result.session = parsed.getString("session");
    return result;
}
