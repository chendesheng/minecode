// Port of the dispatch subset of `src/vs/code/node/cli.ts`.
//
// Upstream `main` selects help, version, extension management, file writing or
// an interactive launch from the parsed native arguments. Minecode implements
// help, version and the headless extension commands here, then hands a launch
// result back to `src/tui/app.zig`, which owns profile discovery, terminal
// setup and the workbench. `--wait`, `--locate-shell-integration-path`,
// `--file-write` and the native subcommand processes remain unported.
const std = @import("std");
const Allocator = std.mem.Allocator;
const common = @import("../../platform/environment/common/argv.zig");
const argv = @import("../../platform/environment/node/argv.zig");
const helper = @import("../../platform/environment/node/argvHelper.zig");
const product = @import("../../platform/product/common/product.zig");
const cli_process_main = @import("cliProcessMain.zig");

/// Host locations the headless extension commands operate on. The caller
/// (app.zig) resolves them with the same precedence interactive startup uses.
pub const Environment = struct {
    system_extensions_dir: ?[]const u8 = null,
    extensions_dir: ?[]const u8 = null,
    gallery_url: []const u8 = product.extension_gallery_service_url,
};

pub const Streams = struct {
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
    /// `process.stdout.columns` when it is a TTY, otherwise 80.
    columns: usize = 80,
};

pub const Outcome = union(enum) {
    /// A command completed; the value is the process exit status.
    handled: u8,
    /// Not a headless command: continue with the normal terminal launch.
    launch: common.NativeParsedArgs,
};

/// Help lists only the switches Minecode implements, using the upstream
/// description table and formatter. Unimplemented upstream options remain
/// declared for parsing and diagnostics but are not advertised.
const supported_help_options = [_][]const u8{
    "diff",
    "merge",
    "goto",
    "user-data-dir",
    "help",
    "extensions-dir",
    "list-extensions",
    "show-versions",
    "category",
    "install-extension",
    "git-arg",
    "npm-script",
    "pre-release",
    "uninstall-extension",
    "update-extensions",
    "enable-proposed-api",
    "version",
    "editor",
    "zen",
    "pager",
    "preview",
    "session",
};

fn buildHelpOptions(arena: Allocator) ![]const argv.Entry {
    var entries = std.array_list.Managed(argv.Entry).init(arena);
    for (argv.OPTIONS) |entry| {
        for (supported_help_options) |id| {
            if (std.mem.eql(u8, entry.id, id)) {
                try entries.append(entry);
                break;
            }
        }
    }
    return entries.toOwnedSlice();
}

/// Port of `main`'s parse-then-dispatch order. `raw_args` excludes the
/// executable name. Parse warnings go to `streams.stderr`.
pub fn dispatch(
    allocator: Allocator,
    io: std.Io,
    raw_args: []const []const u8,
    environment: Environment,
    streams: Streams,
    report_warnings: bool,
) !Outcome {
    var args = helper.parseAndValidate(allocator, raw_args, report_warnings, streams.stderr) catch |err| {
        if (err == error.InvalidGotoArgument) {
            try streams.stderr.print("{s}\n", .{helper.goto_validation_message});
        } else {
            try streams.stderr.print("Error parsing arguments: {s}\n", .{@errorName(err)});
        }
        // Upstream catches parse failures in `main`, logs and returns; the
        // process still exits successfully.
        return .{ .handled = 0 };
    };
    errdefer args.deinit();

    if (args.subcommand) |subcommand| {
        // Upstream rejects native subcommands when the product does not ship
        // the tunnel application.
        try streams.stderr.print("'{s}' command not supported in {s}\n", .{ subcommand, product.name_long });
        args.deinit();
        return .{ .handled = 0 };
    }

    if (args.help) {
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const arena_allocator = arena.allocator();
        const entries = try buildHelpOptions(arena_allocator);
        const message = try argv.buildHelpMessage(
            arena_allocator,
            product.name_long,
            product.application_name,
            product.version,
            entries,
            streams.columns,
            // Minecode does not read command input from stdin, so the upstream
            // stdin example is omitted from the supported-usage text.
            .{ .no_pipe = true },
        );
        try streams.stdout.print("{s}\n", .{message});
        args.deinit();
        return .{ .handled = 0 };
    }

    if (args.version) {
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const message = try argv.buildVersionMessage(arena.allocator(), product.version, product.commit, argv.nativeArchName());
        try streams.stdout.print("{s}\n", .{message});
        args.deinit();
        return .{ .handled = 0 };
    }

    if (args.pager and (args.positionals.len != 0 or args.editor or args.preview or args.session != null or args.diff or args.merge or args.goto or args.zen or args.isExtensionManagementCommand())) {
        try streams.stderr.print("Usage: command | minecode --pager\n", .{});
        args.deinit();
        return .{ .handled = 1 };
    }
    if (args.editor and (args.positionals.len == 0 or args.preview or args.session != null or args.diff or args.merge or args.goto or args.isExtensionManagementCommand())) {
        try streams.stderr.print("Usage: minecode --editor [--zen] [--] <file>...\n", .{});
        args.deinit();
        return .{ .handled = 1 };
    }
    if (args.zen and args.preview) {
        try streams.stderr.print("--zen requires a workbench window.\n", .{});
        args.deinit();
        return .{ .handled = 1 };
    }

    if (args.isExtensionManagementCommand()) {
        const status = try cli_process_main.run(allocator, io, &args, environment, streams);
        args.deinit();
        return .{ .handled = status };
    }

    return .{ .launch = args };
}
