// Port of `extensions/markdown-language-features/src/languageFeatures/fileReferences.ts`.
//
// `markdown.findAllFileReferences` asks the native language client for every
// workspace link to a resource and shows the result through the existing
// `editor.action.showReferences` contract (the terminal references picker).
//
// Native adaptations:
// - the command argument is an optional resource URI string; without one the
//   active editor's resource is used, like `vscode.window.activeTextEditor`;
// - upstream temporarily switches `references.preferredLocation` to `view`
//   and passes a `vscode.Position(0, 0)` (one-based 1,1 at this boundary).
//   The terminal has a single references surface, so no configuration
//   round-trip is needed;
// - `withProgress(ProgressLocation.Window)` is mapped to the workbench status
//   message service, which the terminal renders in the status bar;
// - the host supplies only the active resource and the references picker
//   adapter; the lookup, progress and error policy stay here.
//
// The command is registered as an editor action for the Markdown selector, so
// the command palette also requires an active editor resource, matching
// upstream's `editorLangId` when clause.

const std = @import("std");
const Allocator = std.mem.Allocator;

const actions = @import("../../../../vs/platform/actions/common/actions.zig");
const Action2 = actions.Action2;
const commands = @import("../../../../vs/platform/commands/common/commands.zig");
const CommandArgument = commands.CommandArgument;
const contextkey = @import("../../../../vs/platform/contextkey/common/contextkey.zig");
const Expr = contextkey.Expr;
const notification = @import("../../../../vs/platform/notification/common/notification.zig");
const INotificationService = notification.INotificationService;
const IStatusHandle = notification.IStatusHandle;
const ServicesAccessor = @import("../../../../vs/platform/instantiation/common/instantiation.zig").ServicesAccessor;
const IDisposable = @import("../../../../vs/base/common/lifecycle.zig").IDisposable;

const features_mod = @import("../../../../vs/workbench/services/language/common/markdownLanguageFeatures.zig");
const MarkdownLanguageFeatures = features_mod.MarkdownLanguageFeatures;
const markdown_language = @import("../../../../vs/workbench/services/language/common/markdownLanguageClient.zig");
const ReferenceLocation = markdown_language.ReferenceLocation;

pub const id = "markdown.findAllFileReferences";
pub const title = "Find File References";
pub const category = "Markdown";

pub const no_resource_message = "Find file references failed. No resource provided.";
pub const failed_message = "Find file references failed.";
pub const progress_message = "Finding file references";

/// Palette visibility: an active Markdown editor. `editorLangId` is empty when
/// no editor resource is active, so the expression also encodes upstream's
/// resource-availability condition.
const markdown_language_when: Expr = .{ .Regex = .{
    .key = "editorLangId",
    .source = "^(markdown|prompt|instructions|chatagent|skill)$",
    .flags = "",
} };
pub const when: Expr = markdown_language_when;

/// Terminal bindings of the two host capabilities the command needs. Feature
/// policy (lookup, progress, error reporting) stays in `Command`.
pub const Host = struct {
    context: *anyopaque,
    /// Resource of the active editor as a URI string, allocated from `arena`.
    active_resource: *const fn (*anyopaque, Allocator) ?[]const u8,
    /// Shows `locations` for `resource` at position 1,1 through
    /// `editor.action.showReferences`. Results remain valid for the call only.
    show_references: *const fn (*anyopaque, resource: []const u8, locations: []const ReferenceLocation) anyerror!void,
};

pub const Command = struct {
    allocator: Allocator,
    features: *MarkdownLanguageFeatures,
    notifications: INotificationService,
    host: Host,
    pending: ?*Pending = null,

    pub fn create(
        allocator: Allocator,
        features: *MarkdownLanguageFeatures,
        notifications: INotificationService,
        host: Host,
    ) !*Command {
        const self = try allocator.create(Command);
        self.* = .{
            .allocator = allocator,
            .features = features,
            .notifications = notifications,
            .host = host,
        };
        return self;
    }

    pub fn deinit(self: *Command) void {
        self.cancelPending();
        self.allocator.destroy(self);
    }

    pub fn actionDescriptor(self: *Command) Action2 {
        return .{
            .command = .{
                .id = id,
                .title = title,
                .category = category,
                .precondition = &when,
            },
            .f1 = true,
            .context = self,
            .run_fn = struct {
                fn run(context: *anyopaque, _: ServicesAccessor) !void {
                    const command: *Command = @ptrCast(@alignCast(context));
                    try command.execute(null);
                }
            }.run,
            .run_with_argument_fn = struct {
                fn run(context: *anyopaque, _: ServicesAccessor, argument: CommandArgument) !void {
                    const command: *Command = @ptrCast(@alignCast(context));
                    if (argument.as([]const u8)) |resource| return command.execute(resource.*);
                    if (argument.as(std.json.Value)) |value| switch (value.*) {
                        .string => |resource| return command.execute(resource),
                        else => return error.InvalidArguments,
                    };
                    return error.InvalidArguments;
                }
            }.run,
        };
    }

    /// Port of `FindFileReferencesCommand.execute`. Starts the asynchronous
    /// lookup; the picker is shown from `Pending.ready`.
    pub fn execute(self: *Command, argument_resource: ?[]const u8) !void {
        self.cancelPending();

        var arena_state = std.heap.ArenaAllocator.init(self.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const resource = argument_resource orelse
            self.host.active_resource(self.host.context, arena) orelse {
            self.notifications.err(.{ .text = no_resource_message });
            return;
        };
        if (resource.len == 0) {
            self.notifications.err(.{ .text = no_resource_message });
            return;
        }

        const resource_copy = try self.allocator.dupe(u8, resource);
        errdefer self.allocator.free(resource_copy);
        const pending = try self.allocator.create(Pending);
        errdefer self.allocator.destroy(pending);
        pending.* = .{
            .command = self,
            .resource = resource_copy,
            .status = self.notifications.status(.{ .text = progress_message }, null),
        };

        const request = self.features.requestFileReferences(
            self.allocator,
            resource_copy,
            .{ .context = pending, .complete = Pending.ready },
        ) catch {
            pending.dispose();
            self.notifications.err(.{ .text = failed_message });
            return;
        };
        pending.request = request orelse {
            pending.dispose();
            self.notifications.err(.{ .text = failed_message });
            return;
        };
        self.pending = pending;
    }

    fn cancelPending(self: *Command) void {
        const pending = self.pending orelse return;
        self.pending = null;
        pending.dispose();
    }

    const Pending = struct {
        command: *Command,
        resource: []u8,
        status: IStatusHandle,
        request: ?IDisposable = null,

        fn dispose(self: *Pending) void {
            if (self.request) |request| request.dispose();
            self.request = null;
            self.status.close();
            self.status.release();
            const allocator = self.command.allocator;
            allocator.free(self.resource);
            allocator.destroy(self);
        }

        fn ready(context: *anyopaque, result: anyerror!?[]ReferenceLocation) void {
            const self: *Pending = @ptrCast(@alignCast(context));
            const command = self.command;
            if (command.pending == self) command.pending = null;
            self.status.close();
            self.status.release();
            defer {
                const allocator = command.allocator;
                allocator.free(self.resource);
                allocator.destroy(self);
            }

            const maybe_locations = result catch {
                command.notifications.err(.{ .text = failed_message });
                return;
            };
            const locations = maybe_locations orelse {
                command.notifications.err(.{ .text = failed_message });
                return;
            };
            defer {
                for (locations) |*location| location.deinit(command.allocator);
                command.allocator.free(locations);
            }
            command.host.show_references(command.host.context, self.resource, locations) catch {
                command.notifications.err(.{ .text = failed_message });
            };
        }
    };
};
