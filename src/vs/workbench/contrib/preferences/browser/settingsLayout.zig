// Port of `src/vs/workbench/contrib/preferences/browser/settingsLayout.ts`.
//
// Terminal adaptations:
// - `localize(key, "Text")` labels are inlined as English literals.
// - Platform checks use Zig's `builtin`: `isWeb` is always false because this
//   port has no browser host, and `isWindows` is `builtin.os.tag == .windows`.
// - `ChatAIDisabledSettingId` is inlined as its literal setting id
//   (`chat.disableAIFeatures`, from
//   `src/vs/platform/chat/common/chatSettings.ts`).
// - `getCommonlyUsedData` takes an explicit allocator because upstream builds
//   its key map and result array through the JavaScript runtime. The returned
//   `settings` slice is owned by the caller.

const std = @import("std");
const builtin = @import("builtin");

// The terminal port has no browser host, so upstream's `isWeb` is always false.
const is_web = false;

// `isWindows` from `src/vs/base/common/platform.ts`.
const is_windows = builtin.os.tag == .windows;

/// A settings-tree filter. Upstream's optional `include`/`exclude` records are
/// anonymous structs here because they have no other identity.
pub const ITOCFilter = struct {
    include: ?struct {
        key_patterns: ?[]const []const u8 = null,
        tags: ?[]const []const u8 = null,
    } = null,
    exclude: ?struct {
        key_patterns: ?[]const []const u8 = null,
        tags: ?[]const []const u8 = null,
    } = null,
};

/// One entry in the settings table of contents. `T` is the leaf payload:
/// settings-id patterns for `tocData`, resolved settings for the tree the
/// preferences editor builds at runtime.
pub fn TOCEntry(comptime T: type) type {
    return struct {
        id: []const u8,
        label: []const u8,
        order: ?i64 = null,
        children: []const TOCEntry(T) = &.{},
        settings: []const T = &.{},
        hide: bool = false,
    };
}

/// The settings shown in the "Commonly Used" group, in upstream order.
pub const COMMONLY_USED_SETTINGS: []const []const u8 = &.{
    "editor.fontSize",
    "editor.formatOnSave",
    "files.autoSave",
    "GitHub.copilot-chat.manageExtension",
    "editor.defaultFormatter",
    "editor.fontFamily",
    "editor.wordWrap",
    "chat.agent.maxRequests",
    "files.exclude",
    "workbench.colorTheme",
    "editor.tabSize",
    "editor.mouseWheelZoom",
    "editor.formatOnPaste",
};

/// A settings group as consumed by `getCommonlyUsedData`. The full upstream
/// `ISettingsGroup` also carries group and section titles; this resolver only
/// reads section settings, so the generic contract stays minimal.
pub fn SettingGroup(comptime Setting: type) type {
    return struct {
        sections: []const struct {
            settings: []const Setting,
        },
    };
}

/// Resolves `COMMONLY_USED_SETTINGS` to the settings present in
/// `setting_groups`. `Setting` must expose a `key: []const u8` field.
///
/// Upstream builds a `Map<string, ISetting>` (last duplicate key wins) and then
/// the result array. Zig needs the caller's allocator for that temporary map
/// and the returned `settings` slice. The caller owns the returned slice and
/// frees it with `allocator.free`.
pub fn getCommonlyUsedData(
    comptime Setting: type,
    setting_groups: []const SettingGroup(Setting),
    allocator: std.mem.Allocator,
) !TOCEntry(Setting) {
    var all_settings = std.StringHashMap(Setting).init(allocator);
    defer all_settings.deinit();
    for (setting_groups) |group| {
        for (group.sections) |section| {
            for (section.settings) |setting| {
                try all_settings.put(setting.key, setting);
            }
        }
    }

    var settings: std.ArrayList(Setting) = .empty;
    errdefer settings.deinit(allocator);
    for (COMMONLY_USED_SETTINGS) |id| {
        if (all_settings.get(id)) |setting| {
            try settings.append(allocator, setting);
        }
    }

    return .{
        .id = "commonlyUsed",
        .label = "Commonly Used",
        .settings = try settings.toOwnedSlice(allocator),
    };
}

pub const tocData: TOCEntry([]const u8) = .{
    .id = "root",
    .label = "root",
    .children = &.{
        .{
            .id = "editor",
            .label = "Text Editor",
            .settings = &.{"editor.*"},
            .children = &.{
                .{
                    .id = "editor/cursor",
                    .label = "Cursor",
                    .settings = &.{"editor.cursor*"},
                },
                .{
                    .id = "editor/find",
                    .label = "Find",
                    .settings = &.{"editor.find.*"},
                },
                .{
                    .id = "editor/font",
                    .label = "Font",
                    .settings = &.{"editor.font*"},
                },
                .{
                    .id = "editor/format",
                    .label = "Formatting",
                    .settings = &.{"editor.format*"},
                },
                .{
                    .id = "editor/diffEditor",
                    .label = "Diff Editor",
                    .settings = &.{"diffEditor.*"},
                },
                .{
                    .id = "editor/multiDiffEditor",
                    .label = "Multi-File Diff Editor",
                    .settings = &.{"multiDiffEditor.*"},
                },
                .{
                    .id = "editor/minimap",
                    .label = "Minimap",
                    .settings = &.{"editor.minimap.*"},
                },
                .{
                    .id = "editor/suggestions",
                    .label = "Suggestions",
                    .settings = &.{"editor.*suggest*"},
                },
                .{
                    .id = "editor/files",
                    .label = "Files",
                    .settings = &.{"files.*"},
                },
            },
        },
        .{
            .id = "workbench",
            .label = "Workbench",
            .settings = &.{"workbench.*"},
            .children = &.{
                .{
                    .id = "workbench/appearance",
                    .label = "Appearance",
                    .settings = &.{
                        "workbench.activityBar.*",
                        "workbench.*color*",
                        "workbench.fontAliasing",
                        "workbench.iconTheme",
                        "workbench.sidebar.location",
                        "workbench.*.visible",
                        "workbench.tips.enabled",
                        "workbench.tree.*",
                        "workbench.view.*",
                    },
                },
                .{
                    .id = "workbench/breadcrumbs",
                    .label = "Breadcrumbs",
                    .settings = &.{"breadcrumbs.*"},
                },
                .{
                    .id = "workbench/editor",
                    .label = "Editor Management",
                    .settings = &.{"workbench.editor.*"},
                },
                .{
                    .id = "workbench/settings",
                    .label = "Settings Editor",
                    .settings = &.{"workbench.settings.*"},
                },
                .{
                    .id = "workbench/zenmode",
                    .label = "Zen Mode",
                    .settings = &.{"zenmode.*"},
                },
                .{
                    .id = "workbench/screencastmode",
                    .label = "Screencast Mode",
                    .settings = &.{"screencastMode.*"},
                },
                .{
                    .id = "workbench/browser",
                    .label = "Browser",
                    .settings = &.{"workbench.browser.*"},
                },
            },
        },
        .{
            .id = "window",
            .label = "Window",
            .settings = &.{"window.*"},
            .children = &.{
                .{
                    .id = "window/newWindow",
                    .label = "New Window",
                    .settings = &.{"window.*newwindow*"},
                },
            },
        },
        .{
            .id = "chat",
            .label = "Chat",
            .children = &.{
                .{
                    .id = "chat/agent",
                    .label = "Agent",
                    .settings = &.{
                        "chat.agent.*",
                        "chat.checkpoints.*",
                        "chat.editRequests",
                        "chat.requestQueuing.*",
                        "chat.undoRequests.*",
                        "chat.customAgentInSubagent.*",
                        "chat.editing.autoAcceptDelay",
                        "chat.editing.confirmEditRequest*",
                        "chat.planAgent.defaultModel",
                    },
                },
                .{
                    .id = "chat/appearance",
                    .label = "Appearance",
                    .settings = &.{
                        "chat.editor.*",
                        "chat.fontFamily",
                        "chat.fontSize",
                        "chat.math.*",
                        "chat.agentsControl.*",
                        "chat.alternativeToolAction.*",
                        "chat.codeBlock.*",
                        "chat.editing.explainChanges.enabled",
                        "chat.editorAssociations",
                        "chat.extensionUnification.*",
                        "chat.inlineReferences.*",
                        "chat.notifyWindow*",
                        "chat.statusWidget.*",
                        "chat.tips.*",
                        "chat.unifiedAgentsBar.*",
                        "accessibility.signals.chatUserActionRequired",
                        "accessibility.signals.chatResponseReceived",
                    },
                },
                .{
                    .id = "chat/sessions",
                    .label = "Sessions",
                    .settings = &.{
                        "chat.agentSessionProjection.*",
                        "chat.sessions.*",
                        "chat.viewProgressBadge.*",
                        "chat.viewSessions.*",
                        "chat.restoreLastPanelSession",
                        "chat.exitAfterDelegation",
                        "chat.repoInfo.*",
                    },
                },
                .{
                    .id = "chat/tools",
                    .label = "Tools",
                    .settings = &.{
                        "chat.tools.*",
                        "chat.extensionTools.*",
                    },
                },
                .{
                    .id = "chat/mcp",
                    .label = "MCP",
                    .settings = &.{ "mcp", "chat.mcp.*", "mcp.*" },
                },
                .{
                    .id = "chat/context",
                    .label = "Context",
                    .settings = &.{
                        "chat.detectParticipant.*",
                        "chat.experimental.detectParticipant.*",
                        "chat.implicitContext.*",
                        "chat.promptFilesLocations",
                        "chat.instructionsFilesLocations",
                        "chat.modeFilesLocations",
                        "chat.agentFilesLocations",
                        "chat.agentSkillsLocations",
                        "chat.hookFilesLocations",
                        "chat.promptFilesRecommendations",
                        "chat.useAgentsMdFile",
                        "chat.useNestedAgentsMdFiles",
                        "chat.useAgentSkills",
                        "chat.experimental.useSkillAdherencePrompt",
                        "chat.useHooks",
                        "chat.includeApplyingInstructions",
                        "chat.includeReferencedInstructions",
                        "chat.useClaudeMdFile",
                    },
                },
                .{
                    .id = "chat/inlineChat",
                    .label = "Inline Chat",
                    .settings = &.{"inlineChat.*"},
                },
                .{
                    .id = "chat/miscellaneous",
                    .label = "Miscellaneous",
                    .settings = &.{
                        // `ChatAIDisabledSettingId` in chatSettings.ts.
                        "chat.disableAIFeatures",
                        "chat.allowAnonymousAccess",
                    },
                },
            },
        },
        .{
            .id = "features",
            .label = "Features",
            .children = &.{
                .{
                    .id = "features/accessibilitySignals",
                    .label = "Accessibility Signals",
                    .settings = &.{"accessibility.signal*"},
                },
                .{
                    .id = "features/accessibility",
                    .label = "Accessibility",
                    .settings = &.{"accessibility.*"},
                },
                .{
                    .id = "features/explorer",
                    .label = "Explorer",
                    .settings = &.{ "explorer.*", "outline.*" },
                },
                .{
                    .id = "features/search",
                    .label = "Search",
                    .settings = &.{"search.*"},
                },
                .{
                    .id = "features/debug",
                    .label = "Debug",
                    .settings = &.{ "debug.*", "launch" },
                },
                .{
                    .id = "features/testing",
                    .label = "Testing",
                    .settings = &.{"testing.*"},
                },
                .{
                    .id = "features/scm",
                    .label = "Source Control",
                    .settings = &.{"scm.*"},
                },
                .{
                    .id = "features/extensions",
                    .label = "Extensions",
                    .settings = &.{"extensions.*"},
                },
                .{
                    .id = "features/terminal",
                    .label = "Terminal",
                    .settings = &.{"terminal.*"},
                },
                .{
                    .id = "features/task",
                    .label = "Task",
                    .settings = &.{"task.*"},
                },
                .{
                    .id = "features/problems",
                    .label = "Problems",
                    .settings = &.{"problems.*"},
                },
                .{
                    .id = "features/output",
                    .label = "Output",
                    .settings = &.{"output.*"},
                },
                .{
                    .id = "features/comments",
                    .label = "Comments",
                    .settings = &.{"comments.*"},
                },
                .{
                    .id = "features/remote",
                    .label = "Remote",
                    .settings = &.{"remote.*"},
                },
                .{
                    .id = "features/timeline",
                    .label = "Timeline",
                    .settings = &.{"timeline.*"},
                },
                .{
                    .id = "features/notebook",
                    .label = "Notebook",
                    .settings = &.{ "notebook.*", "interactiveWindow.*" },
                },
                .{
                    .id = "features/mergeEditor",
                    .label = "Merge Editor",
                    .settings = &.{"mergeEditor.*"},
                },
                .{
                    .id = "features/issueReporter",
                    .label = "Issue Reporter",
                    .settings = &.{"issueReporter.*"},
                    // Upstream: `hide: !isWeb`.
                    .hide = true,
                },
            },
        },
        .{
            .id = "application",
            .label = "Application",
            .children = &.{
                .{
                    .id = "application/http",
                    .label = "Proxy",
                    .settings = &.{"http.*"},
                },
                .{
                    .id = "application/keyboard",
                    .label = "Keyboard",
                    .settings = &.{"keyboard.*"},
                },
                .{
                    .id = "application/update",
                    .label = "Update",
                    .settings = &.{"update.*"},
                },
                .{
                    .id = "application/telemetry",
                    .label = "Telemetry",
                    .settings = &.{"telemetry.*"},
                },
                .{
                    .id = "application/settingsSync",
                    .label = "Settings Sync",
                    .settings = &.{"settingsSync.*"},
                },
                .{
                    .id = "application/network",
                    .label = "Network",
                    .settings = &.{"network.*"},
                },
                .{
                    .id = "application/experimental",
                    .label = "Experimental",
                    .settings = &.{"application.experimental.*"},
                },
                .{
                    .id = "application/other",
                    .label = "Other",
                    .settings = &.{"application.*"},
                    // Upstream: `hide: isWindows`.
                    .hide = is_windows,
                },
            },
        },
        .{
            .id = "security",
            .label = "Security",
            .settings = &.{"security.*"},
            .children = &.{
                .{
                    .id = "security/workspace",
                    .label = "Workspace",
                    .settings = &.{"security.workspace.*"},
                },
            },
        },
    },
};

fn findEntry(entry: TOCEntry([]const u8), id: []const u8) ?TOCEntry([]const u8) {
    if (std.mem.eql(u8, entry.id, id)) return entry;
    for (entry.children) |child| {
        if (findEntry(child, id)) |found| return found;
    }
    return null;
}

test "root has seven top-level groups in order" {
    try std.testing.expectEqualStrings("root", tocData.id);
    try std.testing.expectEqualStrings("root", tocData.label);

    const expected = [_][]const u8{
        "editor",
        "workbench",
        "window",
        "chat",
        "features",
        "application",
        "security",
    };
    try std.testing.expectEqual(@as(usize, expected.len), tocData.children.len);
    for (expected, tocData.children) |id, child| {
        try std.testing.expectEqualStrings(id, child.id);
    }
}

test "editor group has upstream children and font patterns" {
    const editor = findEntry(tocData, "editor") orelse return error.MissingEditorTocEntry;
    try std.testing.expectEqualStrings("Text Editor", editor.label);
    try std.testing.expectEqualStrings("editor.*", editor.settings[0]);

    const expected = [_][]const u8{
        "editor/cursor",
        "editor/find",
        "editor/font",
        "editor/format",
        "editor/diffEditor",
        "editor/multiDiffEditor",
        "editor/minimap",
        "editor/suggestions",
        "editor/files",
    };
    try std.testing.expectEqual(@as(usize, expected.len), editor.children.len);
    for (expected, editor.children) |id, child| {
        try std.testing.expectEqualStrings(id, child.id);
    }

    const font = findEntry(editor, "editor/font") orelse return error.MissingFontTocEntry;
    try std.testing.expectEqual(@as(usize, 1), font.settings.len);
    try std.testing.expectEqualStrings("editor.font*", font.settings[0]);
}

test "platform-hidden entries keep upstream semantics" {
    try std.testing.expect(!is_web);

    const issue_reporter = findEntry(tocData, "features/issueReporter") orelse return error.MissingIssueReporterTocEntry;
    try std.testing.expect(issue_reporter.hide);

    const other = findEntry(tocData, "application/other") orelse return error.MissingOtherTocEntry;
    try std.testing.expectEqual(builtin.os.tag == .windows, other.hide);
}

test "commonly used settings match the upstream list" {
    try std.testing.expectEqual(@as(usize, 13), COMMONLY_USED_SETTINGS.len);
    try std.testing.expectEqualStrings("editor.fontSize", COMMONLY_USED_SETTINGS[0]);

    const expected = [_][]const u8{
        "editor.fontSize",
        "editor.formatOnSave",
        "files.autoSave",
        "GitHub.copilot-chat.manageExtension",
        "editor.defaultFormatter",
        "editor.fontFamily",
        "editor.wordWrap",
        "chat.agent.maxRequests",
        "files.exclude",
        "workbench.colorTheme",
        "editor.tabSize",
        "editor.mouseWheelZoom",
        "editor.formatOnPaste",
    };
    try std.testing.expectEqualSlices([]const u8, &expected, COMMONLY_USED_SETTINGS);
}

test "labels are the upstream english literals" {
    const cases = [_]struct { id: []const u8, label: []const u8 }{
        .{ .id = "editor", .label = "Text Editor" },
        .{ .id = "workbench", .label = "Workbench" },
        .{ .id = "window", .label = "Window" },
        .{ .id = "chat", .label = "Chat" },
        .{ .id = "features", .label = "Features" },
        .{ .id = "application", .label = "Application" },
        .{ .id = "security", .label = "Security" },
        .{ .id = "editor/font", .label = "Font" },
        .{ .id = "features/accessibilitySignals", .label = "Accessibility Signals" },
        .{ .id = "features/issueReporter", .label = "Issue Reporter" },
        .{ .id = "application/settingsSync", .label = "Settings Sync" },
        .{ .id = "security/workspace", .label = "Workspace" },
    };
    for (cases) |case| {
        const entry = findEntry(tocData, case.id) orelse return error.MissingSettingsTocEntry;
        try std.testing.expectEqualStrings(case.label, entry.label);
    }
}

test "getCommonlyUsedData resolves present settings in upstream order" {
    const Setting = struct {
        key: []const u8,
    };
    const groups = [_]SettingGroup(Setting){
        .{ .sections = &.{
            .{ .settings = &.{
                .{ .key = "files.autoSave" },
                .{ .key = "editor.fontSize" },
            } },
        } },
        .{ .sections = &.{
            .{ .settings = &.{
                .{ .key = "GitHub.copilot-chat.manageExtension" },
            } },
        } },
    };

    const commonly_used = try getCommonlyUsedData(Setting, &groups, std.testing.allocator);
    defer std.testing.allocator.free(commonly_used.settings);

    try std.testing.expectEqualStrings("commonlyUsed", commonly_used.id);
    try std.testing.expectEqualStrings("Commonly Used", commonly_used.label);
    try std.testing.expectEqual(@as(usize, 3), commonly_used.settings.len);
    try std.testing.expectEqualStrings("editor.fontSize", commonly_used.settings[0].key);
    try std.testing.expectEqualStrings("files.autoSave", commonly_used.settings[1].key);
    try std.testing.expectEqualStrings("GitHub.copilot-chat.manageExtension", commonly_used.settings[2].key);
}
