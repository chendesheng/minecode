// Port of `vscode/extensions/git/src/git.ts` (terminal CLI host).
//
// Native Git uses the system executable and implements IGitExtensionDelegate.
// - every invocation is an argv array (never a shell),
// - the repository root is passed as an explicit `cwd`,
// - stdout/stderr are piped and bounded,
// - blocking operations port upstream `exec` (`vscode/extensions/git/src/git.ts`):
//   they wait until the child exits and its pipes close, interrupted only by
//   `ProcessCancellation`, which kills the child. Read-only probes invoked on
//   the window thread keep a deadline (`Options.timeout_ms`) so a wedged probe
//   cannot freeze the workbench.
//
// The read-only diff plan only needs `openRepository`, `status` and `readRef`.
// `getRefs`, `diffBetweenWithStats`, `diffBetweenWithStats2`, `commitFiles`, the
// remote/config reads and the checkout/pull/push commands are implemented with
// real git commands so the delegate, status bar and SCM action button are not
// stubs. `GitRepositoryState` also carries the terminal-only merge/rebase flags
// because this status read owns dotGit resolution; upstream keeps those on the
// extension `Repository`.
//
// Adaptation notes:
// - Resources are local paths instead of `URI` (see the common git service).
// - `IGitRepositoryState` owns its strings; `GitRepository.updateState` clones
//   them into the repository arena.
// - `Git.Cache` keeps blob contents keyed by `<root>\x00<ref>\x00<path>`.
//   The key is logically `<ref>:<path>`, scoped by root so that two open
//   repositories with the same relative path never collide.
// - A missing git binary or `git.enabled=false` disables the provider and is
//   reported once through `Options.on_disabled`. A path that is not inside a
//   repository is not a hard disable: `discover` returns null so another
//   workspace folder can still be opened.
const std = @import("std");
const processes = @import("../../../vs/base/node/processes.zig");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const WorkerIo = @import("ui").WorkerIo;
const util = @import("util.zig");

const git_common = @import("../../../vs/workbench/contrib/git/common/gitService.zig");
const git_browser = @import("../../../vs/workbench/contrib/git/browser/gitService.zig");

pub const GitRepositoryState = git_common.GitRepositoryState;
pub const GitSubmodule = git_common.GitSubmodule;
pub const GitWorktree = git_common.GitWorktree;
pub const GitChange = git_common.GitChange;
pub const GitDiffChange = git_common.GitDiffChange;
pub const GitBranch = git_common.GitBranch;
pub const GitRemote = git_common.GitRemote;
pub const GitRef = git_common.GitRef;
pub const GitRefType = git_common.GitRefType;
pub const GitRefQuery = git_common.GitRefQuery;
pub const GitRefSort = git_common.GitRefSort;
pub const GitUpstreamRef = git_common.GitUpstreamRef;
pub const GitCommitOptions = git_common.GitCommitOptions;
pub const freeGitCommits = git_common.freeGitCommits;
pub const GitCommit = git_common.GitCommit;
pub const GitCommitShortStat = git_common.GitCommitShortStat;
pub const GitLogOptions = git_common.GitLogOptions;
pub const GitDiffShortStat = git_common.GitCommitShortStat;

/// `git log` record format from the upstream extension.
const commit_format = "%H%n%aN%n%aE%n%at%n%ct%n%P%n%D%n%B";
pub const CancellationToken = git_common.CancellationToken;
pub const IGitRepository = git_common.IGitRepository;
pub const IGitExtensionDelegate = git_common.IGitExtensionDelegate;

/// The status entry cap. Records after the cap are parsed (so the byte stream
/// stays in sync for renames) but not added to the state.
pub const max_status_entries: usize = 10_000;

/// Upper bound for a `git status --porcelain=v2 -z --branch -uall` capture.
/// 10k entries with long paths stay well below this.
const status_output_limit: usize = 64 * 1024 * 1024;
const discovery_output_limit: usize = 64 * 1024;
const get_refs_output_limit: usize = 16 * 1024 * 1024;
const diff_output_limit: usize = 64 * 1024 * 1024;
const log_output_limit: usize = 32 * 1024 * 1024;
const merge_base_output_limit: usize = 64 * 1024;

const GitVersion = struct { major: usize, minor: usize };
const stderr_limit: usize = 64 * 1024;

/// A revision that `readRef` can materialize.
/// Terminal equivalent of the Git extension's resource URI references.
pub const DiffRef = enum {
    head,
    index,
    working,
    empty,
    pub fn label(self: DiffRef) []const u8 {
        return switch (self) {
            .head => "HEAD",
            .index => "Index",
            .working => "Working Tree",
            .empty => "Empty",
        };
    }
};
pub const ResolvedDiffTexts = struct {
    original: []u8,
    modified: []u8,
    original_available: bool = true,
    modified_available: bool = true,
};

pub const RefKind = enum {
    head,
    index,
    working,

    pub fn cacheName(self: RefKind) []const u8 {
        return switch (self) {
            .head => "HEAD",
            .index => "index",
            .working => "working",
        };
    }
};

pub const Options = struct {
    /// `git.path` override. When null the executable is looked up on `PATH`
    /// by the spawn implementation (`argv[0] == "git"`).
    git_path: ?[]const u8 = null,
    /// `git.enabled` gate. When false the provider is disabled immediately.
    enabled: bool = true,
    /// `diffEditor.maxFileSize` equivalent, in KiB. Oversized blobs are
    /// skipped by `readRef`; zero means no size limit.
    max_file_size_kb: usize = 50 * 1024,
    /// Default deadline for synchronous read-only probes (status, refs, diffs)
    /// invoked on the window thread, in milliseconds. Blocking operations
    /// override it with `.none`, matching upstream `Git.exec` which waits for
    /// the child and is interrupted only through `ProcessCancellation`.
    timeout_ms: i64 = 5000,
    /// Host I/O implementation. The workbench should pass its own. When null a
    /// dedicated `std.Io.Threaded` is created (and destroyed by `deinit`).
    io: ?std.Io = null,
    /// Environment used for the dedicated `std.Io.Threaded` (and therefore for
    /// PATH lookup and the child environment). Ignored when `io` is provided.
    /// `std.process.Init.Minimal.environ` can be passed here by `main`.
    environ: std.process.Environ = .empty,
    /// Optional cooperative cancellation for one operation. The owning
    /// operation registers its running child so a window-thread cancel can
    /// terminate it directly on every platform.
    cancellation: ?*ProcessCancellation = null,
    /// Called at most once for a hard disable and at most once when a scan
    /// finds a directory that is not a git repository.
    on_disabled: ?*const fn (context: ?*anyopaque, reason: []const u8) void = null,
    on_disabled_context: ?*anyopaque = null,
};

/// Owned blob cache. Keys and values are owned by the cache; `get` returns a
/// borrowed slice valid until the next `invalidate`/`deinit`.
pub const Cache = struct {
    allocator: Allocator,
    map: std.StringHashMap([]u8),

    pub fn init(allocator: Allocator) Cache {
        return .{
            .allocator = allocator,
            .map = std.StringHashMap([]u8).init(allocator),
        };
    }

    pub fn deinit(self: *Cache) void {
        self.invalidate();
        self.map.deinit();
    }

    pub fn get(self: *const Cache, key: []const u8) ?[]u8 {
        return self.map.get(key);
    }

    /// Takes ownership of `key` and `value` on success. On failure the caller
    /// still owns both slices.
    pub fn put(self: *Cache, key: []u8, value: []u8) Allocator.Error!void {
        if (self.map.getEntry(key)) |entry| {
            self.allocator.free(entry.value_ptr.*);
            self.allocator.free(entry.key_ptr.*);
            entry.key_ptr.* = key;
            entry.value_ptr.* = value;
            return;
        }
        try self.map.put(key, value);
    }

    pub fn invalidate(self: *Cache) void {
        var iterator = self.map.iterator();
        while (iterator.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            self.allocator.free(entry.value_ptr.*);
        }
        self.map.clearRetainingCapacity();
    }
};

const RunFailure = error{
    NoGit,
    GitFailed,
    Timeout,
    OutputTooLarge,
} || Allocator.Error;

/// Cancellation shared between the window thread and one operation's Git
/// reader. The operation registers the child process while it reads its pipes;
/// `cancel` signals the running command (its whole job on Windows) while
/// the WorkerIo reader retains ownership of the pipes and reaps the child.
pub const ProcessCancellation = struct {
    /// The critical sections only publish a pointer or request termination, so
    /// a small spin lock avoids pulling a window Io into the Git reader.
    locked: std.atomic.Value(bool) = .init(false),
    child: ?*processes.ChildProcess = null,
    canceled: bool = false,

    fn acquire(self: *ProcessCancellation) void {
        while (self.locked.cmpxchgWeak(false, true, .acquire, .monotonic) != null) std.atomic.spinLoopHint();
    }

    fn release(self: *ProcessCancellation) void {
        self.locked.store(false, .release);
    }

    pub fn cancel(self: *ProcessCancellation) void {
        self.acquire();
        defer self.release();
        self.canceled = true;
        const child = self.child orelse return;
        _ = child.kill();
    }

    pub fn isCanceled(self: *ProcessCancellation) bool {
        self.acquire();
        defer self.release();
        return self.canceled;
    }

    fn register(self: *ProcessCancellation, child: *processes.ChildProcess) bool {
        self.acquire();
        defer self.release();
        if (self.canceled) return false;
        self.child = child;
        return true;
    }

    fn unregister(self: *ProcessCancellation) void {
        self.acquire();
        self.child = null;
        self.release();
    }
};

/// Terminal command-line git adapter. One instance owns the repository list,
/// the delegate vtable and the blob cache.
pub const Git = struct {
    allocator: Allocator,
    exe: []u8,
    io: std.Io,
    /// Only initialized when `owns_io` is true.
    threaded: std.Io.Threaded,
    owns_io: bool,
    timeout: std.Io.Timeout,
    max_file_size: usize,
    environ_map: ?*const std.process.Environ.Map = null,
    cancellation: ?*ProcessCancellation,

    cache: Cache,
    repo_list: std.ArrayList(*git_browser.GitRepository),
    repository_interfaces: std.ArrayList(IGitRepository),
    delegate_interface: IGitExtensionDelegate,

    disabled: bool = false,
    disabled_reason: ?[]const u8 = null,
    disabled_reported: bool = false,
    no_repo_reported: bool = false,
    on_disabled: ?*const fn (context: ?*anyopaque, reason: []const u8) void = null,
    on_disabled_context: ?*anyopaque = null,
    /// Cached `git --version`, probed lazily before options such as
    /// `--diff-merges=first-parent` are used.
    git_version: ?GitVersion = null,
    /// Cached empty tree object IDs keyed by repository root to avoid
    /// spawning `git hash-object -t tree --stdin` repeatedly.
    empty_trees: std.StringHashMapUnmanaged([]u8) = .empty,

    pub fn init(allocator: Allocator, options: Options) !*Git {
        const self = try allocator.create(Git);
        errdefer allocator.destroy(self);

        const exe = if (options.git_path) |path| blk: {
            if (path.len == 0) break :blk try allocator.dupe(u8, "git");
            break :blk try allocator.dupe(u8, path);
        } else try allocator.dupe(u8, "git");
        errdefer allocator.free(exe);

        var threaded: std.Io.Threaded = undefined;
        var io: std.Io = undefined;
        var owns_io = false;
        if (options.io) |provided| {
            io = provided;
        } else {
            threaded = std.Io.Threaded.init(allocator, .{ .environ = options.environ });
            io = threaded.io();
            owns_io = true;
        }

        const max_file_size = if (options.max_file_size_kb == 0 or options.max_file_size_kb > std.math.maxInt(usize) / 1024)
            std.math.maxInt(usize)
        else
            options.max_file_size_kb * 1024;

        self.* = .{
            .allocator = allocator,
            .exe = exe,
            .io = io,
            .cancellation = options.cancellation,
            .threaded = threaded,
            .owns_io = owns_io,
            .timeout = .{ .duration = .{
                .raw = std.Io.Duration.fromMilliseconds(if (options.timeout_ms > 0) options.timeout_ms else 5000),
                .clock = .awake,
            } },
            .max_file_size = max_file_size,
            .cache = Cache.init(allocator),
            .repo_list = .empty,
            .repository_interfaces = .empty,
            .delegate_interface = undefined,
            .on_disabled = options.on_disabled,
            .on_disabled_context = options.on_disabled_context,
        };

        self.delegate_interface = .{
            .context = self,
            .repositories_fn = repositoriesThunk,
            .open_repository_fn = openRepositoryThunk,
            .get_refs_fn = getRefsThunk,
            .diff_between_with_stats_fn = diffBetweenWithStatsThunk,
            .diff_between_with_stats2_fn = diffBetweenWithStats2Thunk,
            .commit_files_fn = commitFilesThunk,
            .log_fn = logThunk,
            .diff_root_commit_fn = diffRootCommitThunk,
            .merge_base_fn = mergeBaseThunk,
            .get_branch_fn = getBranchThunk,
            .get_branch_base_fn = getBranchBaseThunk,
            .read_ref_at_fn = readRefAtThunk,
            .has_git_version_at_least_fn = hasGitVersionAtLeastThunk,
        };

        if (!options.enabled) self.disable("git.enabled is false");
        return self;
    }

    pub fn deinit(self: *Git) void {
        for (self.repo_list.items) |repository| repository.destroy();
        self.repo_list.deinit(self.allocator);
        self.repository_interfaces.deinit(self.allocator);
        self.cache.deinit();
        var empty_it = self.empty_trees.iterator();
        while (empty_it.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            self.allocator.free(entry.value_ptr.*);
        }
        self.empty_trees.deinit(self.allocator);
        if (self.owns_io) self.threaded.deinit();
        self.allocator.free(self.exe);
        const allocator = self.allocator;
        allocator.destroy(self);
    }

    pub fn interface(self: *Git) IGitExtensionDelegate {
        return self.delegate_interface;
    }

    /// Borrowed slice; invalidated by the next successful `openRepository`.
    pub fn repositories(self: *const Git) []const IGitRepository {
        return self.repository_interfaces.items;
    }

    /// The concrete repository for `root`, if it was opened through this
    /// delegate. Used by the TUI SCM provider to refresh status through
    /// `GitRepository.updateState`.
    pub fn repositoryForRoot(self: *Git, root: []const u8) ?*git_browser.GitRepository {
        return self.findRepository(root);
    }

    pub fn removeRepository(self: *Git, repository: *git_browser.GitRepository) void {
        for (self.repo_list.items, 0..) |candidate, index| {
            if (candidate != repository) continue;
            _ = self.repo_list.orderedRemove(index);
            _ = self.repository_interfaces.orderedRemove(index);
            repository.destroy();
            return;
        }
    }

    pub fn isDisabled(self: *const Git) bool {
        return self.disabled;
    }

    pub fn disabledReason(self: *const Git) ?[]const u8 {
        return self.disabled_reason;
    }

    fn disable(self: *Git, reason: []const u8) void {
        self.disabled = true;
        self.disabled_reason = reason;
        if (self.disabled_reported) return;
        self.disabled_reported = true;
        if (self.on_disabled) |callback| callback(self.on_disabled_context, reason);
    }

    /// Worker discovery cannot call the live disabled notification. Apply
    /// its result using stable reason strings on the owning window instead.
    pub fn markUnavailable(self: *Git, reason: []const u8) void {
        if (std.mem.eql(u8, reason, "git executable not found")) return self.disable("git executable not found");
        if (std.mem.eql(u8, reason, "git executable is not accessible")) return self.disable("git executable is not accessible");
        self.disable("git unavailable");
    }

    fn reportNoRepository(self: *Git) void {
        if (self.no_repo_reported) return;
        self.no_repo_reported = true;
        if (self.on_disabled) |callback| callback(self.on_disabled_context, "not a git repository");
    }

    fn directoryExists(self: *const Git, path: []const u8) bool {
        const stat = std.Io.Dir.cwd().statFile(self.io, path, .{}) catch return false;
        return stat.kind == .directory;
    }

    /// Runs git with an explicit cwd, argv-only command line, piped and
    /// bounded stdout/stderr, and the configured deadline. `stdin` is always
    /// ignored by `std.process.run`.
    fn run(
        self: *Git,
        argv: []const []const u8,
        cwd: []const u8,
        stdout_limit: usize,
    ) RunFailure!std.process.RunResult {
        return self.runAlloc(self.allocator, argv, cwd, stdout_limit);
    }

    fn runAlloc(
        self: *Git,
        allocator: Allocator,
        argv: []const []const u8,
        cwd: []const u8,
        stdout_limit: usize,
    ) RunFailure!std.process.RunResult {
        if (self.disabled) return error.NoGit;
        if (self.cancellation) |cancellation| {
            if (cancellation.isCanceled()) return error.GitFailed;
        }
        return self.runCancelableAlloc(allocator, self.cancellation, argv, cwd, stdout_limit) catch |err| self.mapRunFailure(err);
    }

    fn mapRunFailure(self: *Git, err: anyerror) RunFailure {
        return switch (err) {
            error.FileNotFound => {
                self.disable("git executable not found");
                return error.NoGit;
            },
            error.AccessDenied, error.PermissionDenied => {
                self.disable("git executable is not accessible");
                return error.NoGit;
            },
            error.Timeout => error.Timeout,
            error.StreamTooLong => error.OutputTooLarge,
            error.OutOfMemory => error.OutOfMemory,
            else => error.GitFailed,
        };
    }

    /// Same contract as `std.process.run`, with an optional cooperative
    /// cancellation that can signal the running command. The spawn also
    /// suspends this process's unrelated handle inheritance on Windows.
    fn runCancelable(
        self: *Git,
        cancellation: ?*ProcessCancellation,
        argv: []const []const u8,
        cwd: []const u8,
        stdout_limit: usize,
    ) !std.process.RunResult {
        return self.runCancelableAlloc(self.allocator, cancellation, argv, cwd, stdout_limit);
    }

    fn runCancelableAlloc(
        self: *Git,
        allocator: Allocator,
        cancellation: ?*ProcessCancellation,
        argv: []const []const u8,
        cwd: []const u8,
        stdout_limit: usize,
    ) !std.process.RunResult {
        // MultiReader's timed batch is thread-affine on Windows (APCs).
        // Keep spawn, pipe collection and wait on one backing worker rather
        // than forwarding individual operations through the window fiber.
        return WorkerIo.workerCall(self.io, runCancelableOnBackend, .{
            allocator, WorkerIo.backingIo(self.io), self.timeout, cancellation, argv, cwd, stdout_limit, self.environ_map,
        });
    }

    fn runCancelableOnBackend(
        allocator: Allocator,
        io: std.Io,
        timeout: std.Io.Timeout,
        cancellation: ?*ProcessCancellation,
        argv: []const []const u8,
        cwd: []const u8,
        stdout_limit: usize,
        environ_map: ?*const std.process.Environ.Map,
    ) !std.process.RunResult {
        var child = try processes.spawn(io, .{
            .environ_map = environ_map,
            .argv = argv,
            .cwd = .{ .path = cwd },
            .progress_node = std.Progress.Node.none,
            .create_no_window = true,
            .stdin = .ignore,
            .stdout = .pipe,
            .stderr = .pipe,
        });
        defer child.killAndWait(io);
        if (cancellation) |state| {
            if (!state.register(&child)) return error.Canceled;
        }
        defer if (cancellation) |state| state.unregister();
        var multi_reader_buffer: std.Io.File.MultiReader.Buffer(2) = undefined;
        var multi_reader: std.Io.File.MultiReader = undefined;
        multi_reader.init(allocator, io, multi_reader_buffer.toStreams(), &.{ child.stdout.?, child.stderr.? });
        defer multi_reader.deinit();
        const stdout_reader = multi_reader.reader(0);
        const stderr_reader = multi_reader.reader(1);

        while (multi_reader.fill(65536, timeout)) |_| {
            if (stdout_reader.buffered().len > stdout_limit) return error.StreamTooLong;
            if (stderr_reader.buffered().len > stderr_limit) return error.StreamTooLong;
        } else |err| switch (err) {
            error.EndOfStream => {},
            else => |e| return e,
        }
        // The process closed both pipes; stop allowing a kill before wait
        // clears the child id and reuses its memory.
        if (cancellation) |state| state.unregister();
        try multi_reader.checkAnyError();
        const term = try child.wait(io);
        if (cancellation) |state| {
            if (state.isCanceled()) return error.GitFailed;
        }
        const stdout_slice = try multi_reader.toOwnedSlice(0);
        errdefer allocator.free(stdout_slice);
        const stderr_slice = try multi_reader.toOwnedSlice(1);
        return .{ .term = term, .stdout = stdout_slice, .stderr = stderr_slice };
    }

    fn runRevParse(self: *Git, start: []const u8, arguments: []const []const u8) !?[]u8 {
        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(self.allocator);
        try argv.appendSlice(self.allocator, &.{ self.exe, "rev-parse" });
        try argv.appendSlice(self.allocator, arguments);

        var result = self.run(argv.items, start, discovery_output_limit) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return null,
        };
        defer self.allocator.free(result.stderr);
        defer self.allocator.free(result.stdout);
        if (!result.term.success()) return null;

        const trimmed = std.mem.trimEnd(u8, result.stdout, "\r\n");
        if (trimmed.len == 0) return null;
        return try self.allocator.dupe(u8, trimmed);
    }

    pub const DotGit = struct {
        path: []u8,
        common_path: []u8,

        pub fn deinit(self: DotGit, allocator: Allocator) void {
            allocator.free(self.path);
            allocator.free(self.common_path);
        }
    };

    pub fn getRepositoryDotGit(self: *Git, root: []const u8) !DotGit {
        var result = try self.run(&.{ self.exe, "rev-parse", "--git-dir", "--git-common-dir" }, root, discovery_output_limit);
        defer self.allocator.free(result.stderr);
        defer self.allocator.free(result.stdout);
        if (!result.term.success()) return error.NoGit;
        var paths = std.mem.tokenizeAny(u8, result.stdout, "\r\n");
        const path = try std.fs.path.resolveAlloc(self.allocator, &.{ root, paths.next() orelse return error.NoGit });
        errdefer self.allocator.free(path);
        return .{ .path = path, .common_path = try std.fs.path.resolveAlloc(self.allocator, &.{ root, paths.next() orelse return error.NoGit }) };
    }

    pub fn initRepository(self: *Git, root: []const u8, branch: []const u8) !void {
        const argv: []const []const u8 = if (branch.len > 0 and self.hasGitVersionAtLeast(2, 28))
            &.{ self.exe, "init", "-b", branch }
        else
            &.{ self.exe, "init" };
        const result = try self.run(argv, root, status_output_limit);
        defer self.allocator.free(result.stdout);
        defer self.allocator.free(result.stderr);
        if (!result.term.success()) return error.GitFailed;
    }

    /// Resolves `start` to the absolute repository root, or null when git is
    /// unavailable / `start` is not inside a repository. Never panics.
    pub fn discover(self: *Git, path: []const u8) !?[]u8 {
        if (self.disabled) return null;
        // Resource URIs can point at a file or a revision-only path that
        // no longer exists in the working tree. Discover from its nearest
        // existing directory, rather than passing a file as process cwd.
        var start = path;
        while (!self.directoryExists(start)) {
            const parent = std.fs.path.dirname(start) orelse return null;
            if (parent.len == 0 or parent.len >= start.len) return null;
            start = parent;
        }

        if (try self.getRepositoryRoot(start)) |root| return root;

        if (try self.runRevParse(start, &.{"--git-common-dir"})) |common| {
            defer self.allocator.free(common);
            const root = try self.rootFromCommonDir(start, common);
            return normalizeRoot(root, builtin.os.tag == .windows);
        }

        if (!self.disabled) self.reportNoRepository();
        return null;
    }

    fn getRepositoryRoot(self: *Git, start: []const u8) !?[]u8 {
        const a = self.allocator;
        const top = try self.runRevParse(start, &.{"--show-toplevel"}) orelse return null;
        defer a.free(top);
        const root = normalizeRoot(try self.absoluteRoot(start, top), builtin.os.tag == .windows);
        errdefer a.free(root);

        // Git can expand a symlink, a mapped drive or a Windows short name.
        // Resolve its relative answer against the path the workspace opened.
        if (try util.pathEquals(a, start, root) or
            try util.isDescendant(a, root, start) or
            try util.isDescendant(a, start, root) or
            !self.hasGitVersionAtLeast(2, 31)) return root;

        const relative = try self.runRevParse(start, &.{ "--path-format=relative", "--show-toplevel" }) orelse {
            a.free(root);
            return null;
        };
        defer a.free(relative);
        const resolved = try self.absoluteRoot(start, relative);
        a.free(root);
        return resolved;
    }

    /// Compares cached repository roots with a caller's spelling. Windows
    /// treats `/` and `\` as interchangeable separators, so a workspace folder
    /// passed as `C:/repo` still finds the repository discovered as `C:\repo`.
    fn equalRoots(left: []const u8, right: []const u8, comptime windows: bool) bool {
        if (!windows) return std.mem.eql(u8, left, right);
        if (left.len != right.len) return false;
        for (left, right) |left_byte, right_byte| {
            if (left_byte == right_byte) continue;
            const left_sep = left_byte == '/' or left_byte == '\\';
            const right_sep = right_byte == '/' or right_byte == '\\';
            if (!left_sep or !right_sep) return false;
        }
        return true;
    }

    /// Git for Windows prints repository roots with forward slashes, while the
    /// caller spelled the workspace folder with native separators. Normalize
    /// before the root is cached or compared with `repositoryForRoot`/`discover`
    /// results. `/` is only a separator on Windows; it is a legal filename byte
    /// elsewhere.
    fn normalizeRoot(root: []u8, comptime windows: bool) []u8 {
        if (windows) {
            for (root) |*byte| {
                if (byte.* == '/') byte.* = '\\';
            }
        }
        return root;
    }

    fn absoluteRoot(self: *Git, start: []const u8, raw: []const u8) ![]u8 {
        const trimmed = std.mem.trimEnd(u8, raw, "\r\n");
        if (std.fs.path.isAbsolute(trimmed)) return self.allocator.dupe(u8, trimmed);
        const cwd = try std.Io.Dir.cwd().realPathFileAlloc(self.io, ".", self.allocator);
        defer self.allocator.free(cwd);
        return std.fs.path.resolveAlloc(self.allocator, &.{ cwd, start, trimmed });
    }

    fn rootFromCommonDir(self: *Git, start: []const u8, raw: []const u8) ![]u8 {
        const trimmed = std.mem.trimEnd(u8, raw, "\r\n");
        if (trimmed.len == 0) return error.GitFailed;

        const absolute = if (std.fs.path.isAbsolute(trimmed))
            try self.allocator.dupe(u8, trimmed)
        else blk: {
            const cwd = try std.Io.Dir.cwd().realPathFileAlloc(self.io, ".", self.allocator);
            defer self.allocator.free(cwd);
            break :blk try std.fs.path.resolveAlloc(self.allocator, &.{ cwd, start, trimmed });
        };
        defer self.allocator.free(absolute);

        if (std.mem.eql(u8, std.fs.path.basename(absolute), ".git")) {
            if (std.fs.path.dirname(absolute)) |parent| {
                return self.allocator.dupe(u8, parent);
            }
        }
        return self.allocator.dupe(u8, absolute);
    }

    /// Reads the repository status. The returned state owns every string;
    /// callers free it with `state.deinit(allocator)`. This also invalidates
    /// the blob cache, as required by the quick-diff refresh path.
    pub fn status(self: *Git, root: []const u8) !GitRepositoryState {
        if (self.disabled) return error.NoGit;
        if (!self.directoryExists(root)) return error.NoGit;
        self.invalidate();

        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(self.allocator);
        try argv.appendSlice(self.allocator, &.{
            self.exe,
            "-c",
            "core.quotepath=false",
            "--no-optional-locks",
            "status",
            "--porcelain=v2",
            "-z",
            "--branch",
            "-uall",
        });

        var result = self.run(argv.items, root, status_output_limit) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Timeout => return error.Timeout,
            error.NoGit => return error.NoGit,
            error.OutputTooLarge, error.GitFailed => return error.GitFailed,
        };
        defer self.allocator.free(result.stdout);
        defer self.allocator.free(result.stderr);

        if (!result.term.success()) {
            if (isNotARepository(result.stderr)) {
                self.reportNoRepository();
                return error.NoGit;
            }
            return error.GitFailed;
        }

        var state = try parseStatus(self.allocator, result.stdout);
        errdefer state.deinit(self.allocator);
        if (state.head) |*head| {
            if (head.ref.name == null and head.ref.commit != null) {
                // Upstream `getHEADRef`: a detached HEAD pointing at a tag is
                // reported as a tag ref so the status bar/action button can
                // show it and `headLabel` uses the tag name.
                self.resolveDetachedHeadTag(head, root) catch {};
            }
        }
        state.submodules = try self.getSubmodules(root);
        const dot_git = try self.getRepositoryDotGit(root);
        defer dot_git.deinit(self.allocator);
        state.is_worktree = !equalRoots(dot_git.path, dot_git.common_path, builtin.os.tag == .windows);
        state.remotes = try self.getRemotes(dot_git, root);
        state.merge_in_progress = self.pathExistsIn(dot_git.path, "MERGE_HEAD");
        state.rebase_in_progress = self.pathExistsIn(dot_git.path, "rebase-merge") or
            self.pathExistsIn(dot_git.path, "rebase-apply");
        // A successful status requires a working tree, not a bare repository.
        state.worktrees = try self.getWorktreesFS(dot_git, false);
        return state;
    }

    /// Upstream `getHEADRef` tag fallback. The tag's peeled commit is used by
    /// `parseRefs`, so an annotated tag matches the detached commit too.
    fn resolveDetachedHeadTag(self: *Git, head: *GitBranch, root: []const u8) !void {
        const commit = head.ref.commit orelse return;
        const tags = self.getRefs(self.allocator, root, .{ .pattern = "refs/tags" }, CancellationToken.None) catch return;
        defer git_common.freeGitRefs(self.allocator, tags);
        for (tags) |tag| {
            if (tag.ref_type != .tag) continue;
            if (tag.commit == null or !std.mem.eql(u8, tag.commit.?, commit)) continue;
            const name = tag.name orelse continue;
            head.ref.ref_type = .tag;
            head.ref.name = try self.allocator.dupe(u8, name);
            return;
        }
    }

    /// Upstream `getRemotes`: prefer the config file, then fall back to
    /// `git remote --verbose`. A remote without a usable push URL is read-only.
    pub fn getRemotes(self: *Git, dot_git: DotGit, root: []const u8) ![]GitRemote {
        const remotes = self.getRemotesFS(dot_git) catch |err| switch (err) {
            else => self.getRemotesGit(root) catch return error.GitFailed,
        };
        errdefer freeGitRemotes(self.allocator, remotes);
        for (remotes) |*remote| {
            remote.is_read_only = remote.push_url == null or std.mem.eql(u8, remote.push_url.?, "no_push");
        }
        return remotes;
    }

    fn getRemotesFS(self: *Git, dot_git: DotGit) ![]GitRemote {
        const common_config = try std.fs.path.join(self.allocator, &.{ dot_git.common_path, "config" });
        defer self.allocator.free(common_config);
        const raw = std.Io.Dir.cwd().readFileAlloc(self.io, common_config, self.allocator, .unlimited) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => blk: {
                const config = try std.fs.path.join(self.allocator, &.{ dot_git.path, "config" });
                defer self.allocator.free(config);
                break :blk try std.Io.Dir.cwd().readFileAlloc(self.io, config, self.allocator, .unlimited);
            },
            else => return err,
        };
        defer self.allocator.free(raw);
        return parseGitRemotes(self.allocator, raw);
    }

    fn getRemotesGit(self: *Git, root: []const u8) ![]GitRemote {
        const result = try self.run(&.{ self.exe, "remote", "--verbose" }, root, discovery_output_limit);
        defer self.allocator.free(result.stdout);
        defer self.allocator.free(result.stderr);
        if (!result.term.success()) return error.GitFailed;
        var remotes: std.ArrayList(GitRemote) = .empty;
        errdefer freeGitRemotes(self.allocator, remotes.items);
        var lines = std.mem.splitScalar(u8, result.stdout, '\n');
        while (lines.next()) |untrimmed| {
            const line = std.mem.trimEnd(u8, untrimmed, "\r");
            if (line.len == 0) continue;
            var fields = std.mem.tokenizeAny(u8, line, " \t");
            const name = fields.next() orelse continue;
            const url = fields.next() orelse continue;
            const kind = fields.next() orelse {
                // `git remote --verbose` prints fetch and push lines; a lone
                // line without a kind is not expected.
                continue;
            };
            const remote = for (remotes.items) |*candidate| {
                if (std.mem.eql(u8, candidate.name, name)) break candidate;
            } else blk: {
                const owned_name = try self.allocator.dupe(u8, name);
                errdefer self.allocator.free(owned_name);
                try remotes.append(self.allocator, .{ .name = owned_name });
                break :blk &remotes.items[remotes.items.len - 1];
            };
            if (std.mem.eql(u8, kind, "(fetch)")) {
                if (remote.fetch_url) |old| self.allocator.free(old);
                remote.fetch_url = try self.allocator.dupe(u8, url);
            } else {
                if (remote.push_url) |old| self.allocator.free(old);
                remote.push_url = try self.allocator.dupe(u8, url);
            }
        }
        return remotes.toOwnedSlice(self.allocator);
    }

    fn pathExistsIn(self: *Git, directory: []const u8, name: []const u8) bool {
        const path = std.fs.path.join(self.allocator, &.{ directory, name }) catch return false;
        defer self.allocator.free(path);
        _ = std.Io.Dir.cwd().statFile(self.io, path, .{}) catch return false;
        return true;
    }

    pub const CheckoutOptions = struct {
        track: bool = false,
        detached: bool = false,
    };

    /// `git checkout -q [--track] [--detach] <treeish>`.
    pub fn checkout(self: *Git, root: []const u8, treeish: []const u8, options: CheckoutOptions) !void {
        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(self.allocator);
        try argv.appendSlice(self.allocator, &.{ self.exe, "checkout", "-q" });
        if (options.track) try argv.append(self.allocator, "--track");
        if (options.detached) try argv.append(self.allocator, "--detach");
        try argv.append(self.allocator, treeish);
        const result = try self.run(argv.items, root, status_output_limit);
        defer self.allocator.free(result.stdout);
        defer self.allocator.free(result.stderr);
        if (!result.term.success()) {
            // Upstream `Git.checkout` maps the dirty-worktree advice to
            // GitErrorCodes.DirtyWorkTree. Newer Git can omit the advice tail
            // (`advice.commitBeforeMerge`), so match the stable error line as
            // well as the older phrasings.
            if (std.mem.indexOf(u8, result.stderr, "Your local changes to the following files would be overwritten by checkout") != null or
                std.mem.indexOf(u8, result.stderr, "Please commit your changes or stash them") != null or
                std.mem.indexOf(u8, result.stderr, "Please, commit your changes or stash them") != null)
            {
                return error.DirtyWorkTree;
            }
            return error.GitFailed;
        }
    }

    /// Upstream `Git.branch` (renamed to avoid shadowing locals): `git branch
    /// -q <name> [ref]`, or `git checkout -q -b <name> --no-track [ref]` when
    /// checking out.
    pub fn createBranch(self: *Git, root: []const u8, name: []const u8, check_out: bool, ref: ?[]const u8) !void {
        if (name.len == 0 or std.mem.startsWith(u8, name, "-") or std.mem.indexOfScalar(u8, name, 0) != null) return error.InvalidBranchName;
        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(self.allocator);
        if (check_out) {
            try argv.appendSlice(self.allocator, &.{ self.exe, "checkout", "-q", "-b", name, "--no-track" });
        } else {
            try argv.appendSlice(self.allocator, &.{ self.exe, "branch", "-q", name });
        }
        if (ref) |value| {
            if (value.len == 0 or std.mem.startsWith(u8, value, "-")) return error.InvalidRef;
            try argv.append(self.allocator, value);
        }
        const result = try self.run(argv.items, root, status_output_limit);
        defer self.allocator.free(result.stdout);
        defer self.allocator.free(result.stderr);
        if (!result.term.success()) return error.GitFailed;
    }

    /// Upstream `Repository.findTrackingBranches`: local branches whose
    /// configured upstream is `upstream_ref`, in `for-each-ref` order.
    pub fn findTrackingBranch(self: *Git, allocator: Allocator, root: []const u8, upstream_ref: []const u8) !?[]u8 {
        const result = try self.run(&.{ self.exe, "for-each-ref", "--format=%(refname:short)%00%(upstream:short)", "refs/heads" }, root, get_refs_output_limit);
        defer self.allocator.free(result.stdout);
        defer self.allocator.free(result.stderr);
        if (!result.term.success()) return error.GitFailed;
        var lines = std.mem.splitScalar(u8, result.stdout, '\n');
        while (lines.next()) |untrimmed| {
            const line = std.mem.trimEnd(u8, untrimmed, "\r");
            if (line.len == 0) continue;
            var fields = std.mem.splitScalar(u8, line, 0);
            const branch = fields.next() orelse continue;
            const upstream = fields.next() orelse continue;
            if (branch.len == 0 or !std.mem.eql(u8, upstream, upstream_ref)) continue;
            return try allocator.dupe(u8, branch);
        }
        return null;
    }

    /// Upstream `Git.fetch` with an explicit remote and refspec. A rejected
    /// non-fast-forward update is reported separately so branch fast-forwarding
    /// during checkout can ignore it.
    pub fn fetchRef(self: *Git, root: []const u8, remote: []const u8, refspec: []const u8) !void {
        if (remote.len == 0 or std.mem.startsWith(u8, remote, "-")) return error.InvalidRef;
        if (refspec.len == 0 or std.mem.startsWith(u8, refspec, "-")) return error.InvalidRef;
        const result = try self.run(&.{ self.exe, "fetch", remote, refspec }, root, status_output_limit);
        defer self.allocator.free(result.stdout);
        defer self.allocator.free(result.stderr);
        if (!result.term.success()) {
            if (std.mem.indexOf(u8, result.stderr, "! [rejected]") != null and std.mem.indexOf(u8, result.stderr, "non-fast-forward") != null) {
                return error.BranchFastForwardRejected;
            }
            return error.GitFailed;
        }
    }

    /// Upstream `Git.createStash`: `git stash push [-u] [-S] [-m <message>]`.
    pub fn createStash(self: *Git, root: []const u8, message: ?[]const u8, include_untracked: bool, staged: bool) !void {
        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(self.allocator);
        try argv.appendSlice(self.allocator, &.{ self.exe, "stash", "push" });
        if (include_untracked) try argv.append(self.allocator, "-u");
        if (staged) try argv.append(self.allocator, "-S");
        if (message) |value| try argv.appendSlice(self.allocator, &.{ "-m", value });
        const result = try self.run(argv.items, root, status_output_limit);
        defer self.allocator.free(result.stdout);
        defer self.allocator.free(result.stderr);
        if (!result.term.success()) return error.GitFailed;
    }

    /// Upstream `Git.popStash`: `git stash pop [stash@{n}]`.
    pub fn popStash(self: *Git, root: []const u8, index: ?usize) !void {
        try self.restoreStash(root, "pop", index);
    }

    pub fn applyStash(self: *Git, root: []const u8, index: ?usize) !void {
        try self.restoreStash(root, "apply", index);
    }

    pub fn dropStash(self: *Git, root: []const u8, index: ?usize) !void {
        try self.restoreStash(root, "drop", index);
    }

    fn restoreStash(self: *Git, root: []const u8, action: []const u8, index: ?usize) !void {
        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(self.allocator);
        try argv.appendSlice(self.allocator, &.{ self.exe, "stash", action });
        var index_buffer: [32]u8 = undefined;
        if (index) |value| try argv.append(self.allocator, try std.fmt.bufPrint(&index_buffer, "stash@{{{d}}}", .{value}));
        const result = try self.run(argv.items, root, status_output_limit);
        defer self.allocator.free(result.stdout);
        defer self.allocator.free(result.stderr);
        if (!result.term.success()) {
            if (std.mem.indexOf(u8, result.stderr, "No stash found") != null) return error.NoStashFound;
            if (std.mem.indexOf(u8, result.stderr, "Your local changes to the following files would be overwritten") != null) return error.LocalChangesOverwritten;
            if (std.mem.indexOf(u8, result.stdout, "CONFLICT") != null or std.mem.indexOf(u8, result.stderr, "CONFLICT") != null) return error.StashConflict;
            return error.GitFailed;
        }
    }

    /// Upstream `checkIfMaybeRebased` probe: `git log --oneline --cherry
    /// <branch>...<branch>@{upstream} --`. A first line starting with "="
    /// means the branch contains commits whose patches are already upstream,
    /// so it may have been rebased.
    pub fn maybeRebased(self: *Git, allocator: Allocator, root: []const u8, branch: []const u8) !bool {
        if (branch.len == 0 or std.mem.startsWith(u8, branch, "-")) return false;
        const range = try std.fmt.allocPrint(allocator, "{s}...{s}@{{upstream}}", .{ branch, branch });
        defer allocator.free(range);
        const result = self.run(&.{ self.exe, "log", "--oneline", "--cherry", range, "--" }, root, status_output_limit) catch return false;
        defer self.allocator.free(result.stdout);
        defer self.allocator.free(result.stderr);
        if (!result.term.success()) return false;
        return std.mem.startsWith(u8, result.stdout, "=");
    }

    pub const RebaseOptions = struct {
        branch: []const u8,
        onto: ?[]const u8 = null,
        rebase_merges: bool = false,
    };

    fn runBranchOperation(self: *Git, root: []const u8, argv: []const []const u8) !void {
        const result = try self.run(argv, root, status_output_limit);
        defer self.allocator.free(result.stdout);
        defer self.allocator.free(result.stderr);
        if (result.term.success()) return;
        if (std.mem.indexOf(u8, result.stdout, "CONFLICT ") != null) return error.Conflict;
        return error.GitFailed;
    }

    pub fn merge(self: *Git, root: []const u8, ref: []const u8) !void {
        if (ref.len == 0 or ref[0] == '-') return error.InvalidGitReference;
        try self.runBranchOperation(root, &.{ self.exe, "merge", ref });
    }

    pub fn mergeAbort(self: *Git, root: []const u8) !void {
        try self.runBranchOperation(root, &.{ self.exe, "merge", "--abort" });
    }

    pub fn rebase(self: *Git, root: []const u8, options: RebaseOptions) !void {
        if (options.branch.len == 0 or options.branch[0] == '-') return error.InvalidGitReference;
        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(self.allocator);
        try argv.appendSlice(self.allocator, &.{ self.exe, "rebase" });
        if (options.rebase_merges) try argv.append(self.allocator, "--rebase-merges");
        if (options.onto) |onto| try argv.appendSlice(self.allocator, &.{ "--onto", onto });
        try argv.append(self.allocator, options.branch);
        try self.runBranchOperation(root, argv.items);
    }

    pub fn rebaseAbort(self: *Git, root: []const u8) !void {
        try self.runBranchOperation(root, &.{ self.exe, "rebase", "--abort" });
    }

    pub fn rebaseContinue(self: *Git, root: []const u8, base: *const std.process.Environ.Map) !void {
        var env = try base.clone(self.allocator);
        defer env.deinit();
        try env.put("GIT_EDITOR", "true");
        const previous = self.environ_map;
        self.environ_map = &env;
        defer self.environ_map = previous;
        try self.runBranchOperation(root, &.{ self.exe, "rebase", "--continue" });
    }

    pub const PullOptions = struct {
        remote: ?[]const u8 = null,
        branch: ?[]const u8 = null,
        rebase: bool = false,
        tags: bool = false,
        auto_stash: bool = false,
    };

    pub const PullOutcome = union(enum) {
        success,
        /// Raw `git pull --tags` stderr for a tag conflict. Owned by the
        /// caller's allocator (`Git.allocator`).
        tag_conflict: []u8,
    };

    fn isTagConflictStderr(stderr: []const u8) bool {
        var lines = std.mem.splitScalar(u8, stderr, '\n');
        while (lines.next()) |line| {
            if (std.mem.indexOf(u8, line, "! [rejected]") != null and
                std.mem.indexOf(u8, line, "(would clobber existing tag)") != null) return true;
        }
        return false;
    }

    /// `git pull` with the upstream remote/branch. The old-Git auto-stash
    /// wrapper is not ported; `--autostash` is used when Git supports it.
    pub fn pullOutcome(self: *Git, root: []const u8, options: PullOptions) !PullOutcome {
        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(self.allocator);
        try argv.appendSlice(self.allocator, &.{ self.exe, "pull" });
        if (options.tags) try argv.append(self.allocator, "--tags");
        if (options.auto_stash and self.hasGitVersionAtLeast(2, 27)) try argv.append(self.allocator, "--autostash");
        if (options.rebase) try argv.append(self.allocator, "-r");
        if (options.remote) |remote| {
            if (options.branch) |branch| {
                try argv.append(self.allocator, remote);
                try argv.append(self.allocator, branch);
            }
        }
        const result = try self.run(argv.items, root, status_output_limit);
        defer self.allocator.free(result.stdout);
        defer self.allocator.free(result.stderr);
        if (!result.term.success()) {
            if (isTagConflictStderr(result.stderr)) {
                return .{ .tag_conflict = try self.allocator.dupe(u8, result.stderr) };
            }
            return error.GitFailed;
        }
        return .success;
    }

    pub fn pull(self: *Git, root: []const u8, options: PullOptions) !void {
        switch (try self.pullOutcome(root, options)) {
            .success => {},
            .tag_conflict => |stderr| {
                self.allocator.free(stderr);
                return error.TagConflict;
            },
        }
    }

    /// Upstream `Git.fetchTags`: fetches the named tag refs from `remote`,
    /// force-updating local tags when requested.
    pub fn fetchTags(self: *Git, root: []const u8, remote: []const u8, tags: []const []const u8, force: bool) !void {
        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(self.allocator);
        var owned_args: std.ArrayList([]u8) = .empty;
        defer {
            for (owned_args.items) |argument| self.allocator.free(argument);
            owned_args.deinit(self.allocator);
        }
        try argv.appendSlice(self.allocator, &.{ self.exe, "fetch", remote });
        for (tags) |tag| {
            if (tag.len == 0 or std.mem.indexOfScalar(u8, tag, 0) != null) return error.InvalidGitReference;
            const refspec = try std.fmt.allocPrint(self.allocator, "refs/tags/{s}:refs/tags/{s}", .{ tag, tag });
            errdefer self.allocator.free(refspec);
            try argv.append(self.allocator, refspec);
            try owned_args.append(self.allocator, refspec);
        }
        if (force) try argv.append(self.allocator, "--force");
        const result = try self.run(argv.items, root, status_output_limit);
        defer self.allocator.free(result.stdout);
        defer self.allocator.free(result.stderr);
        if (!result.term.success()) return error.GitFailed;
    }

    pub const PushOptions = struct {
        remote: ?[]const u8 = null,
        refspec: ?[]const u8 = null,
        set_upstream: bool = false,
        follow_tags: bool = false,
    };

    /// `git push` with the upstream remote/refspec.
    pub fn push(self: *Git, root: []const u8, options: PushOptions) !void {
        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(self.allocator);
        try argv.appendSlice(self.allocator, &.{ self.exe, "push" });
        if (options.set_upstream) try argv.append(self.allocator, "-u");
        if (options.follow_tags) try argv.append(self.allocator, "--follow-tags");
        if (options.remote) |remote| try argv.append(self.allocator, remote);
        if (options.refspec) |refspec| try argv.append(self.allocator, refspec);
        const result = try self.run(argv.items, root, status_output_limit);
        defer self.allocator.free(result.stdout);
        defer self.allocator.free(result.stderr);
        if (!result.term.success()) return error.GitFailed;
    }

    fn appendWorktree(self: *Git, result: *std.ArrayList(GitWorktree), name: []const u8, path: []const u8, head: []const u8, main: bool) !void {
        const content = std.mem.trim(u8, head, " \t\r\n");
        const symbolic = std.mem.startsWith(u8, content, "ref: ");
        const borrowed: GitWorktree = .{ .name = name, .path = path, .ref = if (symbolic) content[5..] else content, .detached = !symbolic, .main = main };
        const owned = try borrowed.clone(self.allocator);
        errdefer owned.deinit(self.allocator);
        try result.append(self.allocator, owned);
    }

    /// Upstream getWorktreesFS reads HEAD/gitdir files rather than spawning
    /// `git worktree list`. Missing/pruned entries are ignored.
    pub fn getWorktreesFS(self: *Git, dot_git: DotGit, is_bare: bool) ![]GitWorktree {
        var result: std.ArrayList(GitWorktree) = .empty;
        errdefer {
            for (result.items) |worktree| worktree.deinit(self.allocator);
            result.deinit(self.allocator);
        }
        const dir = std.Io.Dir.cwd();
        const common = dot_git.common_path;
        if (!is_bare) {
            const head_path = try std.fs.path.join(self.allocator, &.{ common, "HEAD" });
            defer self.allocator.free(head_path);
            const head = dir.readFileAlloc(self.io, head_path, self.allocator, .unlimited) catch |err| switch (err) {
                error.FileNotFound, error.NotDir => return result.toOwnedSlice(self.allocator),
                else => return err,
            };
            defer self.allocator.free(head);
            const main_path = std.fs.path.dirname(common) orelse common;
            try self.appendWorktree(&result, std.fs.path.basename(main_path), main_path, head, true);
        }
        const worktrees_path = try std.fs.path.join(self.allocator, &.{ common, "worktrees" });
        defer self.allocator.free(worktrees_path);
        var worktrees = dir.openDir(self.io, worktrees_path, .{ .iterate = true }) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => return result.toOwnedSlice(self.allocator),
            else => return err,
        };
        defer worktrees.close(self.io);
        var iterator = worktrees.iterate();
        while (try iterator.next(self.io)) |entry| {
            if (entry.kind != .directory) continue;
            var linked = worktrees.openDir(self.io, entry.name, .{}) catch |err| switch (err) {
                error.FileNotFound => continue,
                error.NotDir => break,
                else => return err,
            };
            defer linked.close(self.io);
            const head = linked.readFileAlloc(self.io, "HEAD", self.allocator, .unlimited) catch |err| switch (err) {
                error.FileNotFound => continue,
                error.NotDir => break,
                else => return err,
            };
            defer self.allocator.free(head);
            const gitdir = linked.readFileAlloc(self.io, "gitdir", self.allocator, .unlimited) catch |err| switch (err) {
                error.FileNotFound => continue,
                error.NotDir => break,
                else => return err,
            };
            defer self.allocator.free(gitdir);
            const content = std.mem.trim(u8, gitdir, " \t\r\n");
            const suffix = std.mem.indexOf(u8, content, "/.git") orelse if (builtin.os.tag == .windows) std.mem.indexOf(u8, content, "\\.git") orelse content.len else content.len;
            // Git uses forward-slash paths on Windows in this file too. Use
            // the native path spelling before repository-root comparison.
            const path = try std.fs.path.resolveAlloc(self.allocator, &.{content[0..suffix]});
            defer self.allocator.free(path);
            try self.appendWorktree(&result, entry.name, path, head, false);
        }
        return result.toOwnedSlice(self.allocator);
    }

    pub fn getSubmodules(self: *Git, root: []const u8) ![]GitSubmodule {
        const path = try std.fs.path.join(self.allocator, &.{ root, ".gitmodules" });
        defer self.allocator.free(path);
        const raw = std.Io.Dir.cwd().readFileAlloc(self.io, path, self.allocator, .unlimited) catch |err| switch (err) {
            error.FileNotFound => return &.{},
            else => return err,
        };
        defer self.allocator.free(raw);
        return parseGitmodules(self.allocator, raw);
    }

    /// Recomputes the status for `repository` and installs it through
    /// `GitRepository.updateState`, then frees the temporary state.
    pub fn refresh(self: *Git, repository: *git_browser.GitRepository) !void {
        var state = try self.status(repository.rootPath());
        defer state.deinit(self.allocator);
        try repository.updateState(state, null);
    }

    /// Reads `path` at `ref`. Returns owned bytes, or null for missing blobs,
    /// deleted files, binary (NUL-containing or invalid UTF-8) content,
    /// oversized blobs and pathological paths. Git failures are reported as
    /// null so a diff request can degrade to an empty side; only allocation
    /// failures propagate.
    pub fn resolveDiffTexts(self: *Git, root: []const u8, relative: []const u8, working: ?[]const u8, left: DiffRef, right: DiffRef) !ResolvedDiffTexts {
        const original_text = try self.diffTextFor(root, relative, working, left);
        const original = original_text orelse try self.allocator.dupe(u8, "");
        errdefer self.allocator.free(original);
        const modified_text = try self.diffTextFor(root, relative, working, right);
        return .{
            .original = original,
            .modified = modified_text orelse try self.allocator.dupe(u8, ""),
            .original_available = original_text != null,
            .modified_available = modified_text != null,
        };
    }
    fn diffTextFor(self: *Git, root: []const u8, relative: []const u8, working: ?[]const u8, ref: DiffRef) !?[]u8 {
        if (ref == .working) if (working) |text| return try self.allocator.dupe(u8, text);
        const kind: RefKind = switch (ref) {
            .head => .head,
            .index => .index,
            .working => .working,
            .empty => return null,
        };
        return self.readRef(root, relative, kind);
    }

    pub fn readRef(self: *Git, root: []const u8, path: []const u8, ref: RefKind) !?[]u8 {
        if (!isSafeRelativePath(path)) return null;
        return switch (ref) {
            .head => self.readGitBlob(root, "HEAD", path),
            .index => self.readGitBlob(root, "index", path),
            .working => self.readWorkingFile(root, path),
        };
    }

    fn blobOutputLimit(self: *const Git) usize {
        if (self.max_file_size == std.math.maxInt(usize)) return std.math.maxInt(usize);
        return self.max_file_size + 1;
    }

    fn readGitBlob(self: *Git, root: []const u8, which: []const u8, path: []const u8) !?[]u8 {
        return self.readGitBlobAlloc(self.allocator, root, which, path);
    }

    fn readGitBlobAlloc(self: *Git, allocator: Allocator, root: []const u8, which: []const u8, path: []const u8) !?[]u8 {
        const bytes = self.readGitBufferAlloc(allocator, root, if (std.mem.eql(u8, which, "index")) "" else which, path) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => return null,
        };
        if (!isValidTextBlob(bytes, self.max_file_size)) {
            allocator.free(bytes);
            return null;
        }
        return bytes;
    }

    /// Upstream Repository.buffer: read raw Git object bytes including
    /// binary contents and encodings, or an explicit resource-not-found error.
    /// Index stages use the real :1/:2/:3 revision syntax.
    pub fn readGitBuffer(self: *Git, root: []const u8, ref: []const u8, path: []const u8) ![]u8 {
        return self.readGitBufferAlloc(self.allocator, root, ref, path);
    }

    pub fn readGitBufferAlloc(self: *Git, allocator: Allocator, root: []const u8, ref: []const u8, path: []const u8) ![]u8 {
        if (!isSafeRelativePath(path) or !self.directoryExists(root)) return error.FileNotFound;
        if (std.mem.indexOfScalar(u8, ref, 0) != null or std.mem.startsWith(u8, ref, "-")) return error.InvalidGitReference;
        if (std.mem.indexOfScalar(u8, ref, ':') != null and !(ref.len == 2 and ref[0] == ':' and std.ascii.isDigit(ref[1]))) return error.InvalidGitReference;
        const revision = try std.fmt.allocPrint(self.allocator, "{s}:{s}", .{ ref, path });
        defer self.allocator.free(revision);
        const result = self.runAlloc(allocator, &.{ self.exe, "show", "--textconv", revision }, root, self.blobOutputLimit()) catch |err| switch (err) {
            error.OutputTooLarge => return error.FileTooLarge,
            else => return err,
        };
        defer allocator.free(result.stderr);
        errdefer allocator.free(result.stdout);
        if (!result.term.success()) {
            if (ref.len == 40 or ref.len == 64) {
                const empty: ?[]u8 = self.getEmptyTree(root) catch |err| switch (err) {
                    error.OutOfMemory => return err,
                    else => null,
                };
                if (empty) |hash| {
                    defer self.allocator.free(hash);
                    if (std.mem.eql(u8, ref, hash)) {
                        const bytes = try allocator.dupe(u8, "");
                        allocator.free(result.stdout);
                        return bytes;
                    }
                }
            }
            return error.FileNotFound;
        }
        if (result.stdout.len > self.max_file_size) return error.FileTooLarge;
        return result.stdout;
    }

    /// Git's empty tree hash depends on the repository object format. Feeding
    /// an empty stdin is the portable equivalent of upstream's /dev/null.
    pub fn getEmptyTree(self: *Git, root: []const u8) ![]u8 {
        if (self.empty_trees.get(root)) |cached| {
            return self.allocator.dupe(u8, cached);
        }
        const result = try self.runWithInput(&.{ self.exe, "hash-object", "-t", "tree", "--stdin" }, root, "");
        defer self.allocator.free(result.stdout);
        defer self.allocator.free(result.stderr);
        if (!result.term.success()) return error.GitFailed;
        const hash = std.mem.trim(u8, result.stdout, " \t\r\n");
        if (hash.len != 40 and hash.len != 64) return error.GitFailed;
        for (hash) |byte| if (!std.ascii.isHex(byte)) return error.GitFailed;
        const owned_hash = try self.allocator.dupe(u8, hash);
        errdefer self.allocator.free(owned_hash);
        const cached_root = try self.allocator.dupe(u8, root);
        errdefer self.allocator.free(cached_root);
        const cached_hash = try self.allocator.dupe(u8, hash);
        errdefer self.allocator.free(cached_hash);
        try self.empty_trees.put(self.allocator, cached_root, cached_hash);
        return owned_hash;
    }

    /// Submodule Git virtual resources contain the patch in the parent
    /// repository rather than a blob from the submodule working directory.
    pub fn readSubmoduleDiff(self: *Git, root: []const u8, path: []const u8, staged: bool) ![]u8 {
        if (!isSafeRelativePath(path) or !self.directoryExists(root)) return error.FileNotFound;
        const args: []const []const u8 = if (staged)
            &.{ self.exe, "--literal-pathspecs", "diff", "--cached", "--", path }
        else
            &.{ self.exe, "--literal-pathspecs", "diff", "--", path };
        const result = self.run(args, root, self.blobOutputLimit()) catch |err| switch (err) {
            error.OutputTooLarge => return error.FileTooLarge,
            else => return err,
        };
        defer self.allocator.free(result.stderr);
        errdefer self.allocator.free(result.stdout);
        if (!result.term.success()) return error.GitFailed;
        if (result.stdout.len > self.max_file_size) return error.FileTooLarge;
        return result.stdout;
    }

    /// Repository.getObjectDetails, reduced to the size needed by stat.
    /// Index stages use ls-files and its first-entry fallback; tree refs use
    /// ls-tree -l so Git links have size zero, as in upstream.
    pub fn getObjectSize(self: *Git, root: []const u8, ref: []const u8, path: []const u8) !u64 {
        if (!isSafeRelativePath(path) or !self.directoryExists(root)) return error.FileNotFound;
        if (std.mem.indexOfScalar(u8, ref, 0) != null or std.mem.startsWith(u8, ref, "-")) return error.InvalidGitReference;
        const index = ref.len == 0 or (ref.len == 2 and ref[0] == ':' and ref[1] >= '1' and ref[1] <= '3');
        if (index) {
            const entries = try self.run(&.{ self.exe, "--literal-pathspecs", "ls-files", "--stage", "-z", "--", path }, root, discovery_output_limit);
            defer self.allocator.free(entries.stdout);
            defer self.allocator.free(entries.stderr);
            if (!entries.term.success()) return error.FileNotFound;
            var records = std.mem.splitScalar(u8, entries.stdout, 0);
            var object: ?[]const u8 = null;
            while (records.next()) |record| {
                if (record.len == 0) continue;
                const tab = std.mem.indexOfScalar(u8, record, '\t') orelse continue;
                var parts = std.mem.tokenizeScalar(u8, record[0..tab], ' ');
                _ = parts.next() orelse continue;
                const oid = parts.next() orelse continue;
                const stage_number = parts.next() orelse continue;
                if (object == null) object = oid;
                if (ref.len != 0 and stage_number.len == 1 and stage_number[0] == ref[1]) {
                    object = oid;
                    break;
                }
            }
            const result = try self.run(&.{ self.exe, "cat-file", "-s", object orelse return error.FileNotFound }, root, 1024);
            defer self.allocator.free(result.stdout);
            defer self.allocator.free(result.stderr);
            if (!result.term.success()) return error.FileNotFound;
            return std.fmt.parseInt(u64, std.mem.trim(u8, result.stdout, " \t\r\n"), 10);
        }
        const entries = try self.run(&.{ self.exe, "--literal-pathspecs", "ls-tree", "-l", "-z", ref, "--", path }, root, discovery_output_limit);
        defer self.allocator.free(entries.stdout);
        defer self.allocator.free(entries.stderr);
        if (entries.term.success() and entries.stdout.len != 0) {
            const tab = std.mem.indexOfScalar(u8, entries.stdout, '\t') orelse return error.FileNotFound;
            var parts = std.mem.tokenizeScalar(u8, entries.stdout[0..tab], ' ');
            _ = parts.next() orelse return error.FileNotFound; // mode
            _ = parts.next() orelse return error.FileNotFound; // type
            _ = parts.next() orelse return error.FileNotFound; // object
            return std.fmt.parseInt(u64, parts.next() orelse return error.FileNotFound, 10) catch 0;
        }
        if (ref.len == 40 or ref.len == 64) {
            const empty = try self.getEmptyTree(root);
            defer self.allocator.free(empty);
            if (std.mem.eql(u8, empty, ref)) return 0;
        }
        return error.FileNotFound;
    }

    fn readWorkingFile(self: *Git, root: []const u8, path: []const u8) !?[]u8 {
        const bytes = self.readWorkingBuffer(root, path) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => return null,
        };
        if (std.mem.indexOfScalar(u8, bytes, 0) != null or !std.unicode.utf8ValidateSlice(bytes)) {
            self.allocator.free(bytes);
            return null;
        }
        return bytes;
    }

    pub fn readWorkingBuffer(self: *Git, root: []const u8, path: []const u8) ![]u8 {
        if (!isSafeRelativePath(path)) return error.FileNotFound;
        const full_path = try std.fs.path.join(self.allocator, &.{ root, path });
        defer self.allocator.free(full_path);
        const limit = if (self.max_file_size == std.math.maxInt(usize))
            std.Io.Limit.unlimited
        else
            std.Io.Limit.limited(self.max_file_size + 1);
        const bytes = try std.Io.Dir.cwd().readFileAlloc(self.io, full_path, self.allocator, limit);
        errdefer self.allocator.free(bytes);
        if (bytes.len > self.max_file_size) return error.FileTooLarge;
        return bytes;
    }

    /// Cache-aware `readRef`. The returned slice is borrowed from the blob
    /// cache and stays valid until `invalidate` (status refresh) or `deinit`.
    /// Callers must not free it.
    pub fn readRefCached(self: *Git, root: []const u8, path: []const u8, ref: RefKind) !?[]u8 {
        const key = try std.fmt.allocPrint(self.allocator, "{s}\x00{s}\x00{s}", .{ root, ref.cacheName(), path });
        defer self.allocator.free(key);
        if (self.cache.get(key)) |cached| return cached;

        const value = try self.readRef(root, path, ref) orelse return null;
        errdefer self.allocator.free(value);

        const owned_key = try self.allocator.dupe(u8, key);
        errdefer self.allocator.free(owned_key);
        try self.cache.put(owned_key, value);
        return value;
    }

    /// Drops every cached blob. Called by every status refresh.
    pub fn invalidate(self: *Git) void {
        self.cache.invalidate();
    }

    /// Discovers the repository for `path` and returns a fresh, reusable
    /// repository interface. Returns null when disabled or outside a
    /// repository.
    pub fn openRepository(self: *Git, path: []const u8) !?IGitRepository {
        if (self.disabled) return null;
        const root = try self.discover(path) orelse return null;
        defer self.allocator.free(root);

        if (self.findRepository(root)) |existing| {
            self.refresh(existing) catch |err| switch (err) {
                error.NoGit => return null,
                else => return err,
            };
            return existing.interface();
        }

        var state = self.status(root) catch |err| switch (err) {
            error.NoGit => return null,
            else => return err,
        };
        defer state.deinit(self.allocator);

        return try self.adoptRepository(root, state);
    }

    /// Publish a repository whose root and initial status were already
    /// resolved on a worker. The delegate and repository interfaces belong
    /// to this live Git instance; no second process runs on the window.
    pub fn adoptRepository(self: *Git, root: []const u8, state: GitRepositoryState) !IGitRepository {
        if (self.findRepository(root)) |existing| return existing.interface();
        const repository = try git_browser.GitRepository.create(self.allocator, root, state, &self.delegate_interface);
        errdefer repository.destroy();
        try self.repo_list.append(self.allocator, repository);
        errdefer _ = self.repo_list.pop();
        try self.repository_interfaces.append(self.allocator, repository.interface());
        return repository.interface();
    }

    fn findRepository(self: *Git, root: []const u8) ?*git_browser.GitRepository {
        for (self.repo_list.items) |repository| {
            if (equalRoots(repository.rootPath(), root, builtin.os.tag == .windows)) return repository;
        }
        return null;
    }

    /// `git for-each-ref`. Returned refs are owned by `allocator`; the caller
    /// owns each name/commit/remote string and the slice.
    pub fn getRefs(
        self: *Git,
        allocator: Allocator,
        root: []const u8,
        query: GitRefQuery,
        token: CancellationToken,
    ) ![]GitRef {
        if (token.isCancellationRequested()) return error.CancellationError;
        if (self.disabled) return error.NoGit;
        if (!self.directoryExists(root)) return error.NoGit;

        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(self.allocator);

        var owned_args: std.ArrayList([]u8) = .empty;
        defer {
            for (owned_args.items) |argument| self.allocator.free(argument);
            owned_args.deinit(self.allocator);
        }

        try argv.appendSlice(self.allocator, &.{ self.exe, "for-each-ref", "--format=%(refname)%00%(objectname)%00%(*objectname)" });

        if (query.count) |count| {
            try owned_args.ensureUnusedCapacity(self.allocator, 1);
            const argument = try std.fmt.allocPrint(self.allocator, "--count={d}", .{count});
            owned_args.appendAssumeCapacity(argument);
            try argv.append(self.allocator, argument);
        }

        if (query.sort) |sort| {
            const sort_argument: ?[]const u8 = switch (sort) {
                .alphabetically => null,
                .committerdate => "-committerdate",
                .creatordate => "-creatordate",
            };
            if (sort_argument) |argument| {
                try argv.append(self.allocator, "--sort");
                try argv.append(self.allocator, argument);
            }
        }

        const patterns: []const []const u8 = if (query.pattern) |pattern| &.{pattern} else query.patterns;
        for (patterns) |pattern| {
            if (pattern.len > 0 and !std.mem.startsWith(u8, pattern, "refs/")) {
                try owned_args.ensureUnusedCapacity(self.allocator, 1);
                const argument = try std.fmt.allocPrint(self.allocator, "refs/{s}", .{pattern});
                owned_args.appendAssumeCapacity(argument);
                try argv.append(self.allocator, argument);
            } else if (pattern.len > 0) {
                try argv.append(self.allocator, pattern);
            }
        }

        if (query.contains) |contains| {
            try argv.append(self.allocator, "--contains");
            try argv.append(self.allocator, contains);
        }

        var result = self.run(argv.items, root, get_refs_output_limit) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Timeout => return error.Timeout,
            error.NoGit => return error.NoGit,
            error.OutputTooLarge, error.GitFailed => return error.GitFailed,
        };
        defer self.allocator.free(result.stdout);
        defer self.allocator.free(result.stderr);

        if (!result.term.success()) return error.GitFailed;
        if (token.isCancellationRequested()) return error.CancellationError;

        var refs = try parseRefs(allocator, result.stdout);
        errdefer {
            freeRefs(allocator, refs);
            allocator.free(refs);
        }
        if (query.count) |count| {
            if (refs.len > count) {
                const truncated = try allocator.alloc(GitRef, count);
                @memcpy(truncated, refs[0..count]);
                for (refs[count..]) |ref| freeRef(allocator, ref);
                allocator.free(refs);
                refs = truncated;
            }
        }
        return refs;
    }

    pub const DiffOptions = struct {
        cached: bool = false,
        ref: ?[]const u8 = null,
        other: ?[]const u8 = null,
        path: ?[]const u8 = null,
        format: enum { patch, shortstat, changes } = .patch,
    };

    /// Git.diff, diffFiles, diffBlobs and diffShortStat share the same
    /// revision and literal path handling. The caller owns the output.
    pub fn diff(self: *Git, root: []const u8, options: DiffOptions) ![]u8 {
        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(self.allocator);
        try argv.appendSlice(self.allocator, &.{ self.exe, "--literal-pathspecs", "diff" });
        if (options.cached) try argv.append(self.allocator, "--cached");
        switch (options.format) {
            .patch => {},
            .shortstat => try argv.append(self.allocator, "--shortstat"),
            .changes => try argv.appendSlice(self.allocator, &.{ "--raw", "--numstat", "--diff-filter=ADMR", "--find-renames=50%", "-z" }),
        }
        for ([_]?[]const u8{ options.ref, options.other }) |maybe| {
            const ref = maybe orelse continue;
            if (ref.len == 0 or ref[0] == '-' or std.mem.indexOfScalar(u8, ref, 0) != null) return error.InvalidGitReference;
            try argv.append(self.allocator, ref);
        }
        try argv.append(self.allocator, "--");
        if (options.path) |path| try argv.append(self.allocator, path);
        const result = try self.run(argv.items, root, diff_output_limit);
        defer self.allocator.free(result.stderr);
        errdefer self.allocator.free(result.stdout);
        if (!result.term.success()) return error.GitFailed;
        return result.stdout;
    }

    pub fn hashObject(self: *Git, root: []const u8, data: []const u8) ![]u8 {
        const result = try self.runWithInput(&.{ self.exe, "hash-object", "--stdin" }, root, data);
        defer self.allocator.free(result.stderr);
        defer self.allocator.free(result.stdout);
        if (!result.term.success()) return error.GitFailed;
        return self.allocator.dupe(u8, std.mem.trim(u8, result.stdout, " \r\n"));
    }

    /// `git diff --numstat` between two refs (three-dot, like the upstream
    /// repository). Result strings are owned by `allocator`.
    pub fn diffBetweenWithStats(
        self: *Git,
        allocator: Allocator,
        root: []const u8,
        ref1: []const u8,
        ref2: []const u8,
        path: ?[]const u8,
    ) ![]GitDiffChange {
        const refspec = try std.fmt.allocPrint(allocator, "{s}...{s}", .{ ref1, ref2 });
        defer allocator.free(refspec);
        return self.diffNumStat(allocator, root, refspec, path);
    }

    /// `git diff --numstat <ref>` (working tree against `ref`).
    pub fn diffBetweenWithStats2(
        self: *Git,
        allocator: Allocator,
        root: []const u8,
        ref: []const u8,
        path: ?[]const u8,
    ) ![]GitDiffChange {
        return self.diffNumStat(allocator, root, ref, path);
    }

    fn diffNumStat(
        self: *Git,
        allocator: Allocator,
        root: []const u8,
        refspec: []const u8,
        path: ?[]const u8,
    ) ![]GitDiffChange {
        const bytes = try self.diff(root, .{ .ref = refspec, .path = path, .format = .changes });
        defer self.allocator.free(bytes);
        return parseGitChangesRaw(allocator, bytes);
    }

    /// Stages `files` (including deleted paths) and commits the index. This is
    /// outside the read-only plan; it is implemented so the delegate contract
    /// is real rather than a stub. A commit with nothing staged resolves
    /// without an error, mirroring upstream.
    pub fn commitFiles(
        self: *Git,
        root: []const u8,
        files: []const []const u8,
        message: []const u8,
        options: GitCommitOptions,
    ) !void {
        if (self.disabled) return error.NoGit;
        if (!self.directoryExists(root)) return error.NoGit;
        if (std.mem.indexOfScalar(u8, message, 0) != null) return error.InvalidPath;
        for (files) |file| {
            if (std.mem.indexOfScalar(u8, file, 0) != null) return error.InvalidPath;
        }

        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(self.allocator);

        if (files.len > 0) {
            try self.runResourceAction(root, .stage, files);
        }

        try argv.append(self.allocator, self.exe);
        if (options.require_user_config) try argv.appendSlice(self.allocator, &.{ "-c", "user.useConfigOnly=true" });
        try argv.appendSlice(self.allocator, &.{ "commit", "--quiet" });
        if (options.verbose) try argv.append(self.allocator, "--verbose");
        if (options.amend) try argv.append(self.allocator, "--amend");
        if (!options.use_editor and options.amend and message.len == 0) {
            try argv.append(self.allocator, "--no-edit");
        } else if (message.len > 0 or !options.use_editor) {
            try argv.appendSlice(self.allocator, &.{ "-m", message });
        }
        if (!options.use_editor) try argv.append(self.allocator, "--allow-empty-message");
        if (options.no_verify orelse false) try argv.append(self.allocator, "--no-verify");
        if (options.sign_off) try argv.append(self.allocator, "--signoff");
        if (options.allow_empty) try argv.append(self.allocator, "--allow-empty");
        if (options.sign_commit) |sign| {
            if (sign) try argv.append(self.allocator, "-S") else try argv.append(self.allocator, "--no-gpg-sign");
        }

        var commit_result = try self.run(argv.items, root, status_output_limit);
        defer self.allocator.free(commit_result.stdout);
        defer self.allocator.free(commit_result.stderr);
        if (!commit_result.term.success()) {
            if (isNothingToCommit(commit_result.stderr)) return;
            return error.GitFailed;
        }
    }

    pub const ResourceAction = enum { stage, unstage, unstage_unborn, restore };

    pub fn runResourceAction(self: *Git, root: []const u8, action: ResourceAction, files: []const []const u8) !void {
        if (files.len == 0) return;
        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(self.allocator);
        try argv.appendSlice(self.allocator, &.{ self.exe, "--literal-pathspecs" });
        try argv.appendSlice(self.allocator, switch (action) {
            .stage => &.{ "add", "-A", "--" },
            .unstage => &.{ "restore", "--staged", "--" },
            .unstage_unborn => &.{ "rm", "--cached", "-r", "-f", "--ignore-unmatch", "--" },
            .restore => &.{ "restore", "--worktree", "--" },
        });
        for (files) |file| {
            if (file.len == 0 or std.mem.indexOfScalar(u8, file, 0) != null) return error.InvalidPath;
        }
        try argv.appendSlice(self.allocator, files);
        const result = try self.run(argv.items, root, status_output_limit);
        defer self.allocator.free(result.stdout);
        defer self.allocator.free(result.stderr);
        if (!result.term.success()) return error.GitFailed;
    }

    /// Repository.stage in upstream: hash the supplied content with the
    /// path's Git filters, then put that blob (not the working-tree file) in
    /// the index while preserving the existing tree/index mode.
    pub fn stage(self: *Git, root: []const u8, path: []const u8, data: []const u8) !void {
        if (!isSafeRelativePath(path)) return error.InvalidPath;
        const result = try self.runWithInput(&.{ self.exe, "hash-object", "--stdin", "-w", "--path", path }, root, data);
        defer self.allocator.free(result.stdout);
        defer self.allocator.free(result.stderr);
        if (!result.term.success()) return error.GitFailed;
        const hash = std.mem.trim(u8, result.stdout, " \t\r\n");
        if (hash.len != 40 and hash.len != 64) return error.GitFailed;
        for (hash) |c| if (!std.ascii.isHex(c)) return error.GitFailed;

        const head = try self.run(&.{ self.exe, "rev-parse", "--verify", "HEAD" }, root, 1024);
        defer self.allocator.free(head.stdout);
        defer self.allocator.free(head.stderr);
        const details = try self.run(if (head.term.success())
            &.{ self.exe, "--literal-pathspecs", "ls-tree", "-z", "HEAD", "--", path }
        else
            &.{ self.exe, "--literal-pathspecs", "ls-files", "--stage", "-z", "--", path }, root, discovery_output_limit);
        defer self.allocator.free(details.stdout);
        defer self.allocator.free(details.stderr);
        if (!details.term.success()) return error.GitFailed;
        const add = details.stdout.len == 0;
        const mode = if (add) "100644" else blk: {
            const end = std.mem.indexOfScalar(u8, details.stdout, ' ') orelse return error.GitFailed;
            break :blk details.stdout[0..end];
        };
        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(self.allocator);
        try argv.appendSlice(self.allocator, &.{ self.exe, "update-index" });
        if (add) try argv.append(self.allocator, "--add");
        try argv.appendSlice(self.allocator, &.{ "--cacheinfo", mode, hash, path });
        const update = try self.run(argv.items, root, discovery_output_limit);
        defer self.allocator.free(update.stdout);
        defer self.allocator.free(update.stderr);
        if (!update.term.success()) return error.GitFailed;
        self.cache.invalidate();
    }

    fn writeChildInput(io: std.Io, input: std.Io.File, data: []const u8) !void {
        defer input.close(io);
        try input.writeStreamingAll(io, data);
    }

    /// std.process.run does not accept stdin. Keep the same bounded output
    /// and deadline, delivering input concurrently so filters cannot deadlock
    /// a full pipe. Only argv arrays are passed to the child.
    fn runWithInput(self: *Git, argv: []const []const u8, cwd: []const u8, data: []const u8) !std.process.RunResult {
        if (self.disabled) return error.NoGit;
        return WorkerIo.workerCall(self.io, runWithInputOnBackend, .{
            self.allocator, WorkerIo.backingIo(self.io), self.timeout, argv, cwd, data,
        });
    }

    fn runWithInputOnBackend(allocator: Allocator, io: std.Io, timeout: std.Io.Timeout, argv: []const []const u8, cwd: []const u8, data: []const u8) !std.process.RunResult {
        var child = try processes.spawn(io, .{ .argv = argv, .cwd = .{ .path = cwd }, .stdin = .pipe, .stdout = .pipe, .stderr = .pipe });
        defer child.killAndWait(io);
        var writer = try io.concurrent(writeChildInput, .{ io, child.stdin.?, data });
        child.stdin = null; // writer owns and closes its end
        defer writer.cancel(io) catch {};
        errdefer child.killAndWait(io);
        var buffer: std.Io.File.MultiReader.Buffer(2) = undefined;
        var reader: std.Io.File.MultiReader = undefined;
        reader.init(allocator, io, buffer.toStreams(), &.{ child.stdout.?, child.stderr.? });
        defer reader.deinit();
        while (reader.fill(65536, timeout)) |_| {
            if (reader.reader(0).buffered().len > discovery_output_limit or reader.reader(1).buffered().len > stderr_limit) return error.OutputTooLarge;
        } else |err| switch (err) {
            error.EndOfStream => {},
            else => return err,
        }
        try reader.checkAnyError();
        try writer.await(io);
        const term = try child.wait(io);
        const stdout = try reader.toOwnedSlice(0);
        errdefer allocator.free(stdout);
        const stderr = try reader.toOwnedSlice(1);
        return .{ .term = term, .stdout = stdout, .stderr = stderr };
    }

    pub const RemoteAction = enum { fetch, fetch_default, fetch_prune, pull, pull_rebase, push, push_follow_tags, publish };

    pub fn runRemoteAction(self: *Git, root: []const u8, action: RemoteAction, remote: ?[]const u8) !void {
        const args: []const []const u8 = switch (action) {
            .fetch => &.{ self.exe, "fetch", "--all" },
            .fetch_default => if (remote) |name| &.{ self.exe, "fetch", "--", name } else &.{ self.exe, "fetch" },
            .fetch_prune => &.{ self.exe, "fetch", "--prune" },
            .pull_rebase => return self.pull(root, .{ .rebase = true }),
            .push_follow_tags => return self.push(root, .{ .follow_tags = true }),
            .pull => &.{ self.exe, "pull" },
            .push => &.{ self.exe, "push" },
            .publish => &.{ self.exe, "push", "--set-upstream", "--", remote orelse return error.NoRemote, "HEAD" },
        };
        const result = try self.run(args, root, status_output_limit);
        defer self.allocator.free(result.stdout);
        defer self.allocator.free(result.stderr);
        if (!result.term.success()) return error.GitFailed;
    }

    /// `git log` with the upstream extension's record format. Returns an owned
    /// (possibly empty) array; a non-zero exit code is an empty/unborn history,
    /// matching the extension.
    pub fn log(
        self: *Git,
        allocator: Allocator,
        root: []const u8,
        options: GitLogOptions,
        token: CancellationToken,
    ) ![]GitCommit {
        if (token.isCancellationRequested()) return error.CancellationError;
        if (self.disabled) return error.NoGit;
        if (!self.directoryExists(root)) return error.NoGit;
        if (!options.all_refs) {
            if (options.ref_names) |ref_names| {
                if (ref_names.len == 0) return allocator.alloc(GitCommit, 0);
            }
        }

        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(self.allocator);
        var owned_args: std.ArrayList([]u8) = .empty;
        defer {
            for (owned_args.items) |argument| self.allocator.free(argument);
            owned_args.deinit(self.allocator);
        }

        try argv.appendSlice(self.allocator, &.{ self.exe, "-c", "i18n.logOutputEncoding=UTF-8", "log", "--format=" ++ commit_format, "-z" });
        if (options.short_stats) {
            try argv.append(self.allocator, "--shortstat");
            if (self.hasGitVersionAtLeast(2, 31)) try argv.append(self.allocator, "--diff-merges=first-parent");
        }
        if (options.reverse) try argv.appendSlice(self.allocator, &.{ "--reverse", "--ancestry-path" });
        if (options.sort_by_author_date) try argv.append(self.allocator, "--author-date-order");
        if (options.range) |range| {
            try argv.append(self.allocator, range);
        } else {
            const limit = options.max_entries orelse 32;
            const argument = try std.fmt.allocPrint(self.allocator, "-n{d}", .{limit});
            try owned_args.append(self.allocator, argument);
            try argv.append(self.allocator, argument);
        }
        if (options.author) |author| {
            const argument = try std.fmt.allocPrint(self.allocator, "--author={s}", .{author});
            try owned_args.append(self.allocator, argument);
            try argv.append(self.allocator, argument);
        }
        if (options.grep) |grep| {
            const argument = try std.fmt.allocPrint(self.allocator, "--grep={s}", .{grep});
            try owned_args.append(self.allocator, argument);
            try argv.append(self.allocator, argument);
            try argv.append(self.allocator, "--extended-regexp");
            try argv.append(self.allocator, "--regexp-ignore-case");
        }
        if (options.max_parents) |max_parents| {
            const argument = try std.fmt.allocPrint(self.allocator, "--max-parents={d}", .{max_parents});
            try owned_args.append(self.allocator, argument);
            try argv.append(self.allocator, argument);
        }
        if (options.skip) |skip| {
            const argument = try std.fmt.allocPrint(self.allocator, "--skip={d}", .{skip});
            try owned_args.append(self.allocator, argument);
            try argv.append(self.allocator, argument);
        }
        if (options.all_refs) {
            try argv.append(self.allocator, "--topo-order");
            try argv.append(self.allocator, "--decorate=full");
            try argv.append(self.allocator, "--all");
        } else if (options.ref_names) |ref_names| {
            try argv.append(self.allocator, "--topo-order");
            try argv.append(self.allocator, "--decorate=full");
            try argv.appendSlice(self.allocator, ref_names);
        }

        if (options.path) |path| try argv.appendSlice(self.allocator, &.{ "--", path });
        var result = self.run(argv.items, root, log_output_limit) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Timeout => return error.Timeout,
            error.NoGit => return error.NoGit,
            error.OutputTooLarge, error.GitFailed => return error.GitFailed,
        };
        defer self.allocator.free(result.stdout);
        defer self.allocator.free(result.stderr);
        if (!result.term.success()) return allocator.alloc(GitCommit, 0);
        if (token.isCancellationRequested()) return error.CancellationError;
        return parseGitCommits(allocator, result.stdout);
    }

    /// `git diff-tree --root` for a root commit; the terminal substitute for
    /// the upstream empty-tree diff.
    pub fn diffRootCommit(
        self: *Git,
        allocator: Allocator,
        root: []const u8,
        commit: []const u8,
    ) ![]GitDiffChange {
        if (self.disabled) return error.NoGit;
        if (!self.directoryExists(root)) return error.NoGit;
        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(self.allocator);
        try argv.appendSlice(self.allocator, &.{
            self.exe,
            "diff-tree",
            "--root",
            "--no-commit-id",
            "-r",
            "--raw",
            "--numstat",
            "--diff-filter=ADMR",
            "--find-renames=50%",
            "-z",
            commit,
            "--",
        });
        var result = self.run(argv.items, root, diff_output_limit) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Timeout => return error.Timeout,
            error.NoGit => return error.NoGit,
            error.OutputTooLarge, error.GitFailed => return error.GitFailed,
        };
        defer self.allocator.free(result.stdout);
        defer self.allocator.free(result.stderr);
        if (!result.term.success()) return allocator.alloc(GitDiffChange, 0);
        return parseGitChangesRaw(allocator, result.stdout);
    }

    /// `git merge-base <refs...>`; null when the refs have no common ancestor.
    pub fn mergeBase(
        self: *Git,
        allocator: Allocator,
        root: []const u8,
        refs: []const []const u8,
    ) !?[]u8 {
        if (refs.len == 0) return null;
        if (self.disabled) return error.NoGit;
        if (!self.directoryExists(root)) return error.NoGit;
        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(self.allocator);
        try argv.append(self.allocator, self.exe);
        try argv.append(self.allocator, "merge-base");
        try argv.appendSlice(self.allocator, refs);
        var result = self.run(argv.items, root, merge_base_output_limit) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Timeout, error.NoGit, error.OutputTooLarge, error.GitFailed => return null,
        };
        defer self.allocator.free(result.stdout);
        defer self.allocator.free(result.stderr);
        if (!result.term.success()) return null;
        const trimmed = std.mem.trim(u8, result.stdout, " \t\r\n");
        if (trimmed.len == 0) return null;
        return try allocator.dupe(u8, trimmed);
    }

    /// `git for-each-ref` for a single branch (local or remote), including its
    /// upstream details. Returns an owned `GitBranch` or null.
    pub fn getBranch(
        self: *Git,
        allocator: Allocator,
        root: []const u8,
        name: []const u8,
    ) !?GitBranch {
        if (self.disabled) return error.NoGit;
        if (!self.directoryExists(root)) return error.NoGit;
        if (name.len == 0 or name.len > 1024) return null;
        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(self.allocator);
        try argv.appendSlice(self.allocator, &.{
            self.exe,
            "for-each-ref",
            "--format=%(refname)%00%(upstream:short)%00%(objectname)%00%(upstream:remotename)%00%(upstream:remoteref)",
        });
        // The two ref arguments must outlive process.spawn, not just this
        // branch. The page allocator makes the previous dangling argv fail
        // immediately during a native workbench repository open.
        var argument_arena = std.heap.ArenaAllocator.init(self.allocator);
        defer argument_arena.deinit();
        if (std.mem.startsWith(u8, name, "refs/")) {
            try argv.append(self.allocator, name);
        } else {
            const local = try std.fmt.allocPrint(argument_arena.allocator(), "refs/heads/{s}", .{name});
            const remote = try std.fmt.allocPrint(argument_arena.allocator(), "refs/remotes/{s}", .{name});
            try argv.append(self.allocator, local);
            try argv.append(self.allocator, remote);
        }
        var result = self.run(argv.items, root, get_refs_output_limit) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Timeout => return error.Timeout,
            error.NoGit => return error.NoGit,
            error.OutputTooLarge, error.GitFailed => return error.GitFailed,
        };
        defer self.allocator.free(result.stdout);
        defer self.allocator.free(result.stderr);
        if (!result.term.success()) return null;
        return parseBranch(allocator, result.stdout);
    }

    /// Read-only port of `repository.getBranchBase`: the branch base from
    /// `branch.<name>.vscode-merge-base`, the creation reflog, or the remote
    /// default branch. Unlike upstream it never writes the config key back.
    pub fn getBranchBase(
        self: *Git,
        allocator: Allocator,
        root: []const u8,
        name: []const u8,
    ) !?GitBranch {
        var branch = (try self.getBranch(allocator, root, name)) orelse return null;
        var branch_owned = true;
        errdefer if (branch_owned) branch.deinit(allocator);

        const local_name = branch.ref.name orelse {
            branch.deinit(allocator);
            return null;
        };
        const config_key = try std.fmt.allocPrint(self.allocator, "branch.{s}.vscode-merge-base", .{local_name});
        defer self.allocator.free(config_key);
        if (try self.getConfig(allocator, root, config_key)) |config_value| {
            defer allocator.free(config_value);
            if (config_value.len > 0) {
                if (try self.getBranch(allocator, root, config_value)) |config_branch| {
                    if (config_branch.ref.remote != null) {
                        branch.deinit(allocator);
                        return config_branch;
                    }
                    var config_owned = config_branch;
                    config_owned.deinit(allocator);
                }
            }
        }

        // Creation reflog.
        const reflog_ref = branch.ref.name orelse {
            branch.deinit(allocator);
            return null;
        };
        if (try self.getReflogSubject(allocator, root, reflog_ref, "branch: Created from *.")) |entry| {
            defer allocator.free(entry);
            if (std.mem.startsWith(u8, entry, "branch: Created from ")) {
                const created_from = entry["branch: Created from ".len..];
                if (created_from.len > 0 and !std.mem.eql(u8, created_from, "HEAD")) {
                    if (try self.branchOrUpstream(allocator, root, created_from)) |base| {
                        branch.deinit(allocator);
                        return base;
                    }
                }
                if (std.mem.eql(u8, created_from, "HEAD")) {
                    const checkout_pattern = try std.fmt.allocPrint(
                        self.allocator,
                        "checkout: moving from .* to {s}",
                        .{if (std.mem.startsWith(u8, local_name, "refs/heads/")) local_name["refs/heads/".len..] else local_name},
                    );
                    defer self.allocator.free(checkout_pattern);
                    if (try self.getReflogSubject(allocator, root, "HEAD", checkout_pattern)) |reflog_checkout| {
                        defer allocator.free(reflog_checkout);
                        if (std.mem.indexOf(u8, reflog_checkout, "checkout: moving from ")) |start| {
                            const rest = reflog_checkout[start + "checkout: moving from ".len ..];
                            if (std.mem.indexOf(u8, rest, " ")) |end| {
                                if (try self.branchOrUpstream(allocator, root, rest[0..end])) |base| {
                                    branch.deinit(allocator);
                                    return base;
                                }
                            }
                        }
                    }
                }
            }
        }

        // Default branch of the first remote.
        if (try self.defaultRemote(allocator, root)) |remote| {
            defer allocator.free(remote);
            const symbolic = try std.fmt.allocPrint(self.allocator, "refs/remotes/{s}/HEAD", .{remote});
            defer self.allocator.free(symbolic);
            if (try self.runOutput(allocator, root, &.{ self.exe, "symbolic-ref", "--short", symbolic }, merge_base_output_limit)) |default_ref| {
                defer allocator.free(default_ref);
                if (try self.branchOrUpstream(allocator, root, default_ref)) |base| {
                    branch.deinit(allocator);
                    return base;
                }
            }
        }

        branch_owned = false;
        return branch;
    }

    fn branchOrUpstream(self: *Git, allocator: Allocator, root: []const u8, name: []const u8) !?GitBranch {
        var branch = (try self.getBranch(allocator, root, name)) orelse return null;
        if (branch.ref.remote != null) return branch;
        const upstream = branch.upstream orelse {
            branch.deinit(allocator);
            return null;
        };
        const full = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ upstream.remote, upstream.name });
        defer allocator.free(full);
        branch.deinit(allocator);
        return try self.getBranch(allocator, root, full);
    }

    fn getConfig(self: *Git, allocator: Allocator, root: []const u8, key: []const u8) !?[]u8 {
        return self.runOutput(allocator, root, &.{ self.exe, "config", "--get", key }, merge_base_output_limit);
    }

    fn getReflogSubject(self: *Git, allocator: Allocator, root: []const u8, ref: []const u8, pattern: []const u8) !?[]u8 {
        const grep = try std.fmt.allocPrint(self.allocator, "--grep-reflog={s}", .{pattern});
        defer self.allocator.free(grep);
        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(self.allocator);
        try argv.appendSlice(self.allocator, &.{ self.exe, "reflog", "show", ref, "--format=%gs", grep });
        const output = (try self.runOutput(allocator, root, argv.items, merge_base_output_limit)) orelse return null;
        defer self.allocator.free(output);
        const trimmed = std.mem.trim(u8, output, "\r\n");
        if (trimmed.len == 0) return null;
        // Upstream requires exactly one matching reflog entry.
        if (std.mem.indexOfScalar(u8, trimmed, '\n') != null) return null;
        return try allocator.dupe(u8, trimmed);
    }

    fn defaultRemote(self: *Git, allocator: Allocator, root: []const u8) !?[]u8 {
        const output = (try self.runOutput(allocator, root, &.{ self.exe, "remote" }, merge_base_output_limit)) orelse return null;
        defer allocator.free(output);
        const trimmed = std.mem.trim(u8, output, "\r\n");
        if (trimmed.len == 0) return null;
        const end = std.mem.indexOfScalar(u8, trimmed, '\n') orelse trimmed.len;
        const first = std.mem.trimEnd(u8, trimmed[0..end], "\r");
        if (first.len == 0) return null;
        return try allocator.dupe(u8, first);
    }

    fn runOutput(
        self: *Git,
        allocator: Allocator,
        root: []const u8,
        argv: []const []const u8,
        limit: usize,
    ) !?[]u8 {
        var result = self.run(argv, root, limit) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return null,
        };
        defer self.allocator.free(result.stdout);
        defer self.allocator.free(result.stderr);
        if (!result.term.success()) return null;
        const trimmed = std.mem.trim(u8, result.stdout, " \t\r\n");
        if (trimmed.len == 0) return null;
        return try allocator.dupe(u8, trimmed);
    }

    /// Reads `path` at an arbitrary revision via `git show <rev>:<path>`.
    pub fn readRefAt(
        self: *Git,
        allocator: Allocator,
        root: []const u8,
        path: []const u8,
        revision: []const u8,
    ) !?[]u8 {
        if (!isSafeRelativePath(path)) return null;
        if (std.mem.indexOfScalar(u8, revision, 0) != null) return null;
        return try self.readGitBlobAlloc(allocator, root, revision, path);
    }

    pub fn hasGitVersionAtLeast(self: *const Git, major: usize, minor: usize) bool {
        const version = self.ensureGitVersion() orelse return false;
        return version.major > major or (version.major == major and version.minor >= minor);
    }

    fn ensureGitVersion(self: *const Git) ?GitVersion {
        if (self.git_version) |version| return version;
        var mutable: *Git = @constCast(self);
        var result = mutable.run(&.{ mutable.exe, "--version" }, ".", merge_base_output_limit) catch return null;
        defer mutable.allocator.free(result.stdout);
        defer mutable.allocator.free(result.stderr);
        if (!result.term.success()) return null;
        const version = parseGitVersion(result.stdout) orelse return null;
        mutable.git_version = version;
        return version;
    }

    fn repositoriesThunk(context: *anyopaque) []const IGitRepository {
        const self: *Git = @ptrCast(@alignCast(context));
        return self.repositories();
    }

    fn openRepositoryThunk(context: *anyopaque, path: []const u8) anyerror!?IGitRepository {
        const self: *Git = @ptrCast(@alignCast(context));
        return self.openRepository(path);
    }

    fn getRefsThunk(
        context: *anyopaque,
        allocator: Allocator,
        root: []const u8,
        query: GitRefQuery,
        token: CancellationToken,
    ) anyerror![]GitRef {
        const self: *Git = @ptrCast(@alignCast(context));
        return self.getRefs(allocator, root, query, token);
    }

    fn diffBetweenWithStatsThunk(
        context: *anyopaque,
        allocator: Allocator,
        root: []const u8,
        ref1: []const u8,
        ref2: []const u8,
        path: ?[]const u8,
    ) anyerror![]GitDiffChange {
        const self: *Git = @ptrCast(@alignCast(context));
        return self.diffBetweenWithStats(allocator, root, ref1, ref2, path);
    }

    fn diffBetweenWithStats2Thunk(
        context: *anyopaque,
        allocator: Allocator,
        root: []const u8,
        ref: []const u8,
        path: ?[]const u8,
    ) anyerror![]GitDiffChange {
        const self: *Git = @ptrCast(@alignCast(context));
        return self.diffBetweenWithStats2(allocator, root, ref, path);
    }

    fn commitFilesThunk(
        context: *anyopaque,
        root: []const u8,
        files: []const []const u8,
        message: []const u8,
        options: GitCommitOptions,
    ) anyerror!void {
        const self: *Git = @ptrCast(@alignCast(context));
        return self.commitFiles(root, files, message, options);
    }
    fn logThunk(
        context: *anyopaque,
        allocator: Allocator,
        root: []const u8,
        options: GitLogOptions,
        token: CancellationToken,
    ) anyerror![]GitCommit {
        const self: *Git = @ptrCast(@alignCast(context));
        return self.log(allocator, root, options, token);
    }

    fn diffRootCommitThunk(
        context: *anyopaque,
        allocator: Allocator,
        root: []const u8,
        commit: []const u8,
    ) anyerror![]GitDiffChange {
        const self: *Git = @ptrCast(@alignCast(context));
        return self.diffRootCommit(allocator, root, commit);
    }

    fn mergeBaseThunk(
        context: *anyopaque,
        allocator: Allocator,
        root: []const u8,
        refs: []const []const u8,
    ) anyerror!?[]u8 {
        const self: *Git = @ptrCast(@alignCast(context));
        return self.mergeBase(allocator, root, refs);
    }

    fn getBranchThunk(
        context: *anyopaque,
        allocator: Allocator,
        root: []const u8,
        name: []const u8,
    ) anyerror!?GitBranch {
        const self: *Git = @ptrCast(@alignCast(context));
        return self.getBranch(allocator, root, name);
    }

    fn getBranchBaseThunk(
        context: *anyopaque,
        allocator: Allocator,
        root: []const u8,
        name: []const u8,
    ) anyerror!?GitBranch {
        const self: *Git = @ptrCast(@alignCast(context));
        return self.getBranchBase(allocator, root, name);
    }

    fn readRefAtThunk(
        context: *anyopaque,
        allocator: Allocator,
        root: []const u8,
        path: []const u8,
        revision: []const u8,
    ) anyerror!?[]u8 {
        const self: *Git = @ptrCast(@alignCast(context));
        return self.readRefAt(allocator, root, path, revision);
    }

    fn hasGitVersionAtLeastThunk(
        context: *anyopaque,
        major: usize,
        minor: usize,
    ) bool {
        const self: *Git = @ptrCast(@alignCast(context));
        return self.hasGitVersionAtLeast(major, minor);
    }
};

// ---------------------------------------------------------------------------
// `git log`, `git for-each-ref` and raw diff parsers
// ---------------------------------------------------------------------------

fn findByte(bytes: []const u8, start: usize, needle: u8) ?usize {
    if (start >= bytes.len) return null;
    return std.mem.indexOfScalarPos(u8, bytes, start, needle);
}

fn nextLine(bytes: []const u8, position: *usize) ?[]const u8 {
    const end = findByte(bytes, position.*, '\n') orelse return null;
    const line = bytes[position.*..end];
    position.* = end + 1;
    return line;
}

pub fn parseGitVersion(bytes: []const u8) ?GitVersion {
    const marker = "git version ";
    const start = std.mem.indexOf(u8, bytes, marker) orelse return null;
    const rest = bytes[start + marker.len ..];
    var index: usize = 0;
    var major: usize = 0;
    while (index < rest.len and rest[index] >= '0' and rest[index] <= '9') : (index += 1) {
        major = major * 10 + (rest[index] - '0');
    }
    if (index >= rest.len or rest[index] != '.') return null;
    index += 1;
    var minor: usize = 0;
    var digits: usize = 0;
    while (index < rest.len and rest[index] >= '0' and rest[index] <= '9') : (index += 1) {
        minor = minor * 10 + (rest[index] - '0');
        digits += 1;
    }
    if (digits == 0) return null;
    return .{ .major = major, .minor = minor };
}

fn parseSpaceList(allocator: Allocator, line: []const u8) ![]const []const u8 {
    var result: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (result.items) |value| allocator.free(value);
        result.deinit(allocator);
    }
    var iterator = std.mem.tokenizeScalar(u8, line, ' ');
    while (iterator.next()) |part| {
        try result.append(allocator, try allocator.dupe(u8, part));
    }
    return result.toOwnedSlice(allocator);
}

fn parseRefNames(allocator: Allocator, line: []const u8) ![]const []const u8 {
    var result: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (result.items) |value| allocator.free(value);
        result.deinit(allocator);
    }
    var iterator = std.mem.splitScalar(u8, line, ',');
    while (iterator.next()) |raw| {
        const name = std.mem.trim(u8, raw, " \t");
        if (name.len == 0) continue;
        try result.append(allocator, try allocator.dupe(u8, name));
    }
    return result.toOwnedSlice(allocator);
}

fn numberBefore(line: []const u8, needle: []const u8) ?usize {
    const at = std.mem.indexOf(u8, line, needle) orelse return null;
    var end = at;
    while (end > 0 and (line[end - 1] == ' ' or line[end - 1] == '\t')) end -= 1;
    var start = end;
    while (start > 0 and line[start - 1] >= '0' and line[start - 1] <= '9') start -= 1;
    if (start == end) return null;
    return std.fmt.parseInt(usize, line[start..end], 10) catch null;
}

pub fn parseGitDiffShortStat(line: []const u8) GitCommitShortStat {
    return .{
        .files = numberBefore(line, "file") orelse 0,
        .insertions = numberBefore(line, "insertion") orelse 0,
        .deletions = numberBefore(line, "deletion") orelse 0,
    };
}

fn isGitShortStatLine(line: []const u8) bool {
    return std.mem.indexOf(u8, line, "file changed") != null or
        std.mem.indexOf(u8, line, "files changed") != null;
}

/// Port of the extension's `parseGitCommits` for the `-z` output described in
/// the module header: seven newline fields, the message up to a NUL, then an
/// optional shortstat line.
pub fn parseGitCommits(allocator: Allocator, bytes: []const u8) ![]GitCommit {
    var commits: std.ArrayList(GitCommit) = .empty;
    errdefer {
        for (commits.items) |*commit| commit.deinit(allocator);
        commits.deinit(allocator);
    }

    var position: usize = 0;
    while (position < bytes.len) {
        const hash = nextLine(bytes, &position) orelse break;
        if (hash.len == 0) break;
        const author_name = nextLine(bytes, &position) orelse break;
        const author_email = nextLine(bytes, &position) orelse break;
        const author_date_line = nextLine(bytes, &position) orelse break;
        const commit_date_line = nextLine(bytes, &position) orelse break;
        const parents_line = nextLine(bytes, &position) orelse break;
        const refs_line = nextLine(bytes, &position) orelse break;

        const nul = findByte(bytes, position, 0) orelse break;
        var message = bytes[position..nul];
        if (message.len > 0 and message[message.len - 1] == '\n') {
            message = message[0 .. message.len - 1];
        }
        position = nul + 1;

        var short_stat: ?GitCommitShortStat = null;
        if (position < bytes.len and bytes[position] == '\n') {
            if (findByte(bytes, position + 1, '\n')) |end| {
                const stat_line = bytes[position + 1 .. end];
                // Upstream matches `files? changed`: git prints "1 file changed"
                // for a single-file commit. Requiring the plural here used to
                // leave the shortstat line in the stream, so the next record
                // was read as a hash and every later commit was dropped.
                if (isGitShortStatLine(stat_line)) {
                    short_stat = parseGitDiffShortStat(stat_line);
                    position = end + 1;
                }
            }
        }

        const owned_hash = try allocator.dupe(u8, hash);
        errdefer allocator.free(owned_hash);
        const owned_message = try allocator.dupe(u8, message);
        errdefer allocator.free(owned_message);
        const owned_author_name = try allocator.dupe(u8, author_name);
        errdefer allocator.free(owned_author_name);
        const owned_author_email = try allocator.dupe(u8, author_email);
        errdefer allocator.free(owned_author_email);
        const parents = try parseSpaceList(allocator, parents_line);
        errdefer {
            for (parents) |parent| allocator.free(parent);
            if (parents.len > 0) allocator.free(parents);
        }
        const ref_names = try parseRefNames(allocator, refs_line);
        errdefer {
            for (ref_names) |name| allocator.free(name);
            if (ref_names.len > 0) allocator.free(ref_names);
        }

        try commits.append(allocator, .{
            .hash = owned_hash,
            .message = owned_message,
            .parents = parents,
            .author_name = owned_author_name,
            .author_email = owned_author_email,
            .author_date = std.fmt.parseInt(i64, std.mem.trim(u8, author_date_line, " \t"), 10) catch null,
            .commit_date = std.fmt.parseInt(i64, std.mem.trim(u8, commit_date_line, " \t"), 10) catch null,
            .ref_names = ref_names,
            .short_stat = short_stat,
        });
    }

    return commits.toOwnedSlice(allocator);
}

pub fn parseBranch(allocator: Allocator, bytes: []const u8) !?GitBranch {
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    const line = blk: {
        while (lines.next()) |candidate| {
            const trimmed = std.mem.trimEnd(u8, candidate, "\r");
            if (trimmed.len > 0) break :blk trimmed;
        }
        return null;
    };

    var fields = std.mem.splitScalar(u8, line, 0);
    const refname = fields.next() orelse return null;
    const upstream_short = fields.next() orelse "";
    const object_name = fields.next() orelse "";
    const remote_name = fields.next() orelse "";
    const upstream_remote_ref = fields.next() orelse "";

    var branch = GitBranch{ .ref = .{ .ref_type = .head } };
    errdefer branch.deinit(allocator);

    if (std.mem.startsWith(u8, refname, "refs/heads/")) {
        branch.ref.ref_type = .head;
        branch.ref.name = try allocator.dupe(u8, refname["refs/heads/".len..]);
        if (object_name.len > 0) branch.ref.commit = try allocator.dupe(u8, object_name);
        if (upstream_short.len > 0) {
            const slash = std.mem.indexOfScalar(u8, upstream_short, '/');
            const remote = if (remote_name.len > 0)
                try allocator.dupe(u8, remote_name)
            else if (slash) |index|
                try allocator.dupe(u8, upstream_short[0..index])
            else
                null;
            const upstream_name = if (upstream_remote_ref.len > 0 and std.mem.startsWith(u8, upstream_remote_ref, "refs/heads/"))
                try allocator.dupe(u8, upstream_remote_ref["refs/heads/".len..])
            else
                try allocator.dupe(u8, if (slash) |index| upstream_short[index + 1 ..] else upstream_short);
            branch.upstream = .{
                .remote = remote orelse try allocator.dupe(u8, ""),
                .name = upstream_name,
            };
        }
    } else if (std.mem.startsWith(u8, refname, "refs/remotes/")) {
        const rest = refname["refs/remotes/".len..];
        const slash = std.mem.indexOfScalar(u8, rest, '/') orelse return null;
        branch.ref.ref_type = .remote_head;
        branch.ref.remote = try allocator.dupe(u8, rest[0..slash]);
        branch.ref.name = try allocator.dupe(u8, rest[slash + 1 ..]);
        if (object_name.len > 0) branch.ref.commit = try allocator.dupe(u8, object_name);
    } else {
        return null;
    }

    return branch;
}

const NumStat = struct { insertions: usize = 0, deletions: usize = 0 };

fn nextNonEmptyNulSegment(bytes: []const u8, pos: *usize) ?[]const u8 {
    while (pos.* < bytes.len) {
        const start = pos.*;
        const end = std.mem.indexOfScalarPos(u8, bytes, start, 0) orelse bytes.len;
        pos.* = if (end < bytes.len) end + 1 else bytes.len;
        if (end > start) return bytes[start..end];
    }
    return null;
}

/// Port of `parseGitChangesRaw`: parses the interleaved `--raw`/`--numstat -z`
/// records into changes with status letters and line counts.
pub fn parseGitChangesRaw(allocator: Allocator, bytes: []const u8) ![]GitDiffChange {
    var changes: std.ArrayList(GitDiffChange) = .empty;
    errdefer {
        for (changes.items) |*change| {
            allocator.free(change.change.path);
            if (change.change.original_path) |path| allocator.free(path);
        }
        changes.deinit(allocator);
    }
    var num_stats = std.StringHashMap(NumStat).init(allocator);
    defer num_stats.deinit();

    var pos: usize = 0;
    while (nextNonEmptyNulSegment(bytes, &pos)) |segment| {
        if (segment[0] == ':') {
            var parts = std.mem.splitScalar(u8, segment, ' ');
            _ = parts.next();
            _ = parts.next();
            _ = parts.next();
            _ = parts.next();
            const status_field = parts.next() orelse continue;
            if (status_field.len == 0) continue;
            const old_path = nextNonEmptyNulSegment(bytes, &pos) orelse break;
            const status = status_field[0];
            var path = old_path;
            var original_path: ?[]const u8 = null;
            if (status == 'R' or status == 'C') {
                if (nextNonEmptyNulSegment(bytes, &pos)) |new_path| {
                    path = new_path;
                    original_path = old_path;
                }
            }
            const owned_path = try allocator.dupe(u8, path);
            errdefer allocator.free(owned_path);
            const owned_original = if (original_path) |value| try allocator.dupe(u8, value) else null;
            errdefer if (owned_original) |value| allocator.free(value);
            try changes.append(allocator, .{
                .change = .{ .path = owned_path, .original_path = owned_original, .status = status },
            });
        } else {
            var parts = std.mem.splitScalar(u8, segment, '\t');
            const insertions_text = parts.next() orelse "";
            const deletions_text = parts.next() orelse "";
            const file_path = parts.next() orelse "";
            var stat_path = file_path;
            if (file_path.len == 0) {
                // Rename numstat: skip the old path and use the new one.
                _ = nextNonEmptyNulSegment(bytes, &pos) orelse break;
                stat_path = nextNonEmptyNulSegment(bytes, &pos) orelse break;
            }
            try num_stats.put(stat_path, .{
                .insertions = std.fmt.parseInt(usize, insertions_text, 10) catch 0,
                .deletions = std.fmt.parseInt(usize, deletions_text, 10) catch 0,
            });
        }
    }

    for (changes.items) |*change| {
        if (num_stats.get(change.change.path)) |stat| {
            change.insertions = stat.insertions;
            change.deletions = stat.deletions;
        }
    }

    return changes.toOwnedSlice(allocator);
}

fn isValidTextBlob(bytes: []const u8, max_file_size: usize) bool {
    if (bytes.len > max_file_size) return false;
    if (std.mem.indexOfScalar(u8, bytes, 0) != null) return false;
    return std.unicode.utf8ValidateSlice(bytes);
}

fn isNotARepository(stderr: []const u8) bool {
    return std.mem.indexOf(u8, stderr, "not a git repository") != null or
        std.mem.indexOf(u8, stderr, "not a git repo") != null;
}

fn isNothingToCommit(stderr: []const u8) bool {
    return std.mem.indexOf(u8, stderr, "nothing to commit") != null or
        std.mem.indexOf(u8, stderr, "no changes added to commit") != null or
        std.mem.indexOf(u8, stderr, "nothing added to commit") != null;
}

pub fn isSafeRelativePath(path: []const u8) bool {
    if (path.len == 0) return false;
    if (std.mem.indexOfScalar(u8, path, 0) != null) return false;
    if (std.fs.path.isAbsolute(path)) return false;
    var components = std.mem.tokenizeAny(u8, path, "/\\");
    while (components.next()) |component| {
        if (std.mem.eql(u8, component, "..")) return false;
    }
    return true;
}

fn freeChange(allocator: Allocator, change: GitChange) void {
    allocator.free(change.path);
    if (change.original_path) |path| allocator.free(path);
    if (change.modified_path) |path| allocator.free(path);
}

fn freeChangeList(list: *std.ArrayList(GitChange), allocator: Allocator) void {
    for (list.items) |change| freeChange(allocator, change);
    list.deinit(allocator);
}

fn freeRef(allocator: Allocator, ref: GitRef) void {
    if (ref.name) |name| allocator.free(name);
    if (ref.commit) |commit| allocator.free(commit);
    if (ref.remote) |remote| allocator.free(remote);
}

fn freeRefs(allocator: Allocator, refs: []const GitRef) void {
    for (refs) |ref| freeRef(allocator, ref);
}

fn freeGitRemotes(allocator: Allocator, remotes: []GitRemote) void {
    for (remotes) |remote| {
        allocator.free(remote.name);
        if (remote.fetch_url) |url| allocator.free(url);
        if (remote.push_url) |url| allocator.free(url);
    }
    if (remotes.len > 0) allocator.free(remotes);
}

fn freeBranch(allocator: Allocator, branch: *GitBranch) void {
    if (branch.ref.name) |name| allocator.free(name);
    if (branch.ref.commit) |commit| allocator.free(commit);
    if (branch.ref.remote) |remote| allocator.free(remote);
    if (branch.upstream) |upstream| {
        allocator.free(upstream.remote);
        allocator.free(upstream.name);
        if (upstream.commit) |commit| allocator.free(commit);
    }
}

/// Upstream GitConfigParser: section/property tokens borrow the input;
/// duplicate property names use the first value. No Git configuration is
/// mutated by this parser.
const GitConfigSection = struct {
    name: []const u8,
    subsection: ?[]const u8 = null,
    properties: std.StringHashMapUnmanaged([]const u8) = .empty,
};

const GitConfigParser = struct {
    const whitespace = " \t\r\n";

    fn parse(allocator: Allocator, raw: []const u8) ![]GitConfigSection {
        var sections: std.ArrayList(GitConfigSection) = .empty;
        errdefer {
            for (sections.items) |*section| section.properties.deinit(allocator);
            sections.deinit(allocator);
        }
        try sections.append(allocator, .{ .name = "DEFAULT" });
        var lines = std.mem.splitScalar(u8, raw, '\n');
        while (lines.next()) |untrimmed| {
            const line = std.mem.trim(u8, untrimmed, whitespace);
            if (parseSection(line)) |section| {
                try sections.append(allocator, section);
                continue;
            }
            if (parseProperty(std.mem.trimEnd(u8, untrimmed, "\r"))) |property| {
                const map = &sections.items[sections.items.len - 1].properties;
                const entry = try map.getOrPut(allocator, property.key);
                if (!entry.found_existing) entry.value_ptr.* = property.value;
            }
        }
        return sections.toOwnedSlice(allocator);
    }

    fn parseSection(line: []const u8) ?GitConfigSection {
        if (line.len < 3 or line[0] != '[' or line[line.len - 1] != ']') return null;
        const body = std.mem.trim(u8, line[1 .. line.len - 1], whitespace);
        if (body.len == 0 or std.mem.indexOfScalar(u8, body, ']') != null) return null;
        const quote = std.mem.indexOfScalar(u8, body, '"') orelse return .{ .name = body };
        if (body[body.len - 1] != '"' or quote + 2 >= body.len) return null;
        const name = std.mem.trimEnd(u8, body[0..quote], whitespace);
        if (name.len == 0) return null;
        const subsection = body[quote + 1 .. body.len - 1];
        if (std.mem.indexOfScalar(u8, subsection, '"') != null) return null;
        return .{ .name = name, .subsection = subsection };
    }

    fn parseProperty(line: []const u8) ?struct { key: []const u8, value: []const u8 } {
        const equals = std.mem.indexOfScalar(u8, line, '=') orelse return null;
        const key = std.mem.trim(u8, line[0..equals], whitespace);
        if (key.len == 0) return null;
        for (key) |byte| if (!std.ascii.isAlphanumeric(byte) and byte != '_') return null;
        var value = std.mem.trimStart(u8, line[equals + 1 ..], whitespace);
        if (value.len > 0 and value[0] == '"') value = value[1..];
        if (value.len > 0 and value[value.len - 1] == '"') value = value[0 .. value.len - 1];
        if (value.len == 0 or std.mem.indexOfScalar(u8, value, '"') != null) return null;
        return .{ .key = key, .value = value };
    }
};

pub fn parseGitmodules(allocator: Allocator, raw: []const u8) ![]GitSubmodule {
    const sections = try GitConfigParser.parse(allocator, raw);
    defer {
        for (sections) |*section| section.properties.deinit(allocator);
        allocator.free(sections);
    }
    var modules: std.ArrayList(GitSubmodule) = .empty;
    errdefer {
        for (modules.items) |module| module.deinit(allocator);
        modules.deinit(allocator);
    }
    for (sections) |section| {
        if (!std.mem.eql(u8, section.name, "submodule")) continue;
        const name = section.subsection orelse continue;
        const path = section.properties.get("path") orelse continue;
        const url = section.properties.get("url") orelse continue;
        const owned = try (GitSubmodule{ .name = name, .path = path, .url = url }).clone(allocator);
        errdefer owned.deinit(allocator);
        try modules.append(allocator, owned);
    }
    return modules.toOwnedSlice(allocator);
}

/// Port of upstream `parseGitRemotes`. Duplicate `url`/`pushurl` keys use
/// the first value, matching `GitConfigParser`.
pub fn parseGitRemotes(allocator: Allocator, raw: []const u8) ![]GitRemote {
    const sections = try GitConfigParser.parse(allocator, raw);
    defer {
        for (sections) |*section| section.properties.deinit(allocator);
        allocator.free(sections);
    }
    var remotes: std.ArrayList(GitRemote) = .empty;
    errdefer freeGitRemotes(allocator, remotes.items);
    for (sections) |section| {
        if (!std.mem.eql(u8, section.name, "remote")) continue;
        const name = section.subsection orelse continue;
        if (name.len == 0) continue;
        const fetch_url = section.properties.get("url");
        const push_url = section.properties.get("pushurl") orelse fetch_url;
        const owned_name = try allocator.dupe(u8, name);
        errdefer allocator.free(owned_name);
        const owned_fetch = if (fetch_url) |value| try allocator.dupe(u8, value) else null;
        errdefer if (owned_fetch) |value| allocator.free(value);
        const owned_push = if (push_url) |value| try allocator.dupe(u8, value) else null;
        errdefer if (owned_push) |value| allocator.free(value);
        try remotes.append(allocator, .{ .name = owned_name, .fetch_url = owned_fetch, .push_url = owned_push });
    }
    return remotes.toOwnedSlice(allocator);
}

// ---------------------------------------------------------------------------
// `git status --porcelain=v2 -z` parser
// ---------------------------------------------------------------------------

/// Extracts the local tag names rejected by `git pull --tags` with
/// "(would clobber existing tag)", matching upstream `handleTagConflict`.
pub fn parseTagConflictTags(allocator: Allocator, raw: []const u8) ![]const []const u8 {
    var tags: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (tags.items) |tag| allocator.free(tag);
        tags.deinit(allocator);
    }
    var lines = std.mem.splitScalar(u8, raw, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        const prefix = " ! [rejected]";
        if (!std.mem.startsWith(u8, line, prefix)) continue;
        const marker = "(would clobber existing tag)";
        if (!std.mem.endsWith(u8, std.mem.trimEnd(u8, line, " \t"), marker)) continue;
        const after_prefix = std.mem.trimStart(u8, line[prefix.len..], " \t");
        const tag_end = std.mem.indexOfAny(u8, after_prefix, " \t") orelse continue;
        const tag_name = after_prefix[0..tag_end];
        if (tag_name.len == 0) continue;
        const rest = std.mem.trimStart(u8, after_prefix[tag_end..], " \t");
        if (!std.mem.startsWith(u8, rest, "->")) continue;
        const after_arrow = std.mem.trimStart(u8, rest[2..], " \t");
        const remote_tag_end = std.mem.indexOfAny(u8, after_arrow, " \t") orelse continue;
        if (remote_tag_end == 0) continue;
        const reason = std.mem.trim(u8, after_arrow[remote_tag_end..], " \t");
        if (!std.mem.eql(u8, reason, marker)) continue;
        const copy = try allocator.dupe(u8, tag_name);
        tags.append(allocator, copy) catch |err| {
            allocator.free(copy);
            return err;
        };
    }
    return tags.toOwnedSlice(allocator);
}

test "parseTagConflictTags extracts rejected tag names" {
    const allocator = std.testing.allocator;
    const raw =
        "From /remote\n" ++
        " * branch            main       -> FETCH_HEAD\n" ++
        " ! [rejected]        nightly    -> nightly  (would clobber existing tag)\n" ++
        " ! [rejected]        release    -> release  (would clobber existing tag)\r\n" ++
        " ! [rejected]        other      -> other    (non-fast-forward)\n";
    const tags = try parseTagConflictTags(allocator, raw);
    defer {
        for (tags) |tag| allocator.free(tag);
        allocator.free(tags);
    }
    try std.testing.expectEqual(@as(usize, 2), tags.len);
    try std.testing.expectEqualStrings("nightly", tags[0]);
    try std.testing.expectEqualStrings("release", tags[1]);
}

const TypeRecord = struct {
    x: u8,
    y: u8,
    submodule: bool,
    path: []const u8,
};

const RenameRecord = struct {
    x: u8,
    y: u8,
    submodule: bool,
    /// May be empty for a structurally complete but malformed record; the
    /// caller still consumes the following original-path field in that case.
    path: []const u8,
};

/// Pure parser for `git status --porcelain=v2 -z --branch -uall` output. The
/// input is a sequence of NUL-terminated fields. Malformed, truncated and
/// unknown records are skipped without failing the whole status. Paths are
/// repository-relative and may contain spaces, UTF-8 or arbitrary bytes.
pub fn parseStatus(allocator: Allocator, bytes: []const u8) !GitRepositoryState {
    var index_changes: std.ArrayList(GitChange) = .empty;
    errdefer freeChangeList(&index_changes, allocator);
    var working_tree_changes: std.ArrayList(GitChange) = .empty;
    errdefer freeChangeList(&working_tree_changes, allocator);
    var merge_changes: std.ArrayList(GitChange) = .empty;
    errdefer freeChangeList(&merge_changes, allocator);
    var untracked_changes: std.ArrayList(GitChange) = .empty;
    errdefer freeChangeList(&untracked_changes, allocator);

    var branch_info_present = false;
    var oid: ?[]const u8 = null;
    var branch_name: ?[]const u8 = null;
    var detached = false;
    var upstream: ?[]const u8 = null;
    var ahead: ?usize = null;
    var behind: ?usize = null;
    var entry_count: usize = 0;

    var position: usize = 0;
    while (nextField(bytes, &position)) |record| {
        if (record.len == 0) continue;

        if (record[0] == '#') {
            if (std.mem.startsWith(u8, record, "# branch.oid ")) {
                branch_info_present = true;
                oid = std.mem.trimEnd(u8, record["# branch.oid ".len..], "\r\n");
            } else if (std.mem.startsWith(u8, record, "# branch.head ")) {
                branch_info_present = true;
                const value = std.mem.trimEnd(u8, record["# branch.head ".len..], "\r\n");
                detached = std.mem.eql(u8, value, "(detached)");
                branch_name = if (detached or value.len == 0) null else value;
            } else if (std.mem.startsWith(u8, record, "# branch.upstream ")) {
                branch_info_present = true;
                const value = std.mem.trimEnd(u8, record["# branch.upstream ".len..], "\r\n");
                upstream = if (value.len == 0) null else value;
            } else if (std.mem.startsWith(u8, record, "# branch.ab ")) {
                branch_info_present = true;
                const value = std.mem.trimEnd(u8, record["# branch.ab ".len..], "\r\n");
                parseAheadBehind(value, &ahead, &behind);
            }
            continue;
        }

        switch (record[0]) {
            '1' => {
                const parsed = parseTypeRecord(record, '1', 6) orelse continue;
                if (parsed.path.len == 0 or std.mem.endsWith(u8, parsed.path, "/")) continue;
                if (entry_count >= max_status_entries) continue;
                entry_count += 1;
                try addXYChange(&index_changes, &working_tree_changes, allocator, parsed, null);
            },
            '2' => {
                const parsed = parseRenameRecord(record) orelse continue;
                // A v2 -z rename/copy record always has the original path in
                // the next NUL-separated field. Consume it even when the entry
                // is over the cap or the new path is empty, so the stream does
                // not desynchronize.
                const original = nextField(bytes, &position) orelse break;
                if (parsed.path.len == 0 or original.len == 0) continue;
                if (std.mem.endsWith(u8, parsed.path, "/") or std.mem.endsWith(u8, original, "/")) continue;
                if (entry_count >= max_status_entries) continue;
                entry_count += 1;
                try addXYChange(
                    &index_changes,
                    &working_tree_changes,
                    allocator,
                    .{ .x = parsed.x, .y = parsed.y, .submodule = parsed.submodule, .path = parsed.path },
                    original,
                );
            },
            'u' => {
                const parsed = parseTypeRecord(record, 'u', 8) orelse continue;
                if (parsed.path.len == 0 or std.mem.endsWith(u8, parsed.path, "/")) continue;
                if (entry_count >= max_status_entries) continue;
                entry_count += 1;
                try appendChange(&merge_changes, allocator, parsed.path, null, 'U', .{ parsed.x, parsed.y }, parsed.submodule);
            },
            '?' => {
                const path = parseSimplePath(record) orelse continue;
                if (path.len == 0 or std.mem.endsWith(u8, path, "/")) continue;
                if (entry_count >= max_status_entries) continue;
                entry_count += 1;
                try appendChange(&untracked_changes, allocator, path, null, '?', null, false);
            },
            '!' => {
                // Ignored entries have no state group in the read-only model.
                // Parse the shape so a malformed record is skipped cleanly.
                _ = parseSimplePath(record);
            },
            else => {},
        }
    }

    var state = GitRepositoryState{};
    errdefer state.deinit(allocator);

    if (branch_info_present) {
        state.head = try buildHead(allocator, oid, branch_name, detached, upstream, ahead, behind);
    }
    state.index_changes = try index_changes.toOwnedSlice(allocator);
    state.working_tree_changes = try working_tree_changes.toOwnedSlice(allocator);
    state.merge_changes = try merge_changes.toOwnedSlice(allocator);
    state.untracked_changes = try untracked_changes.toOwnedSlice(allocator);
    return state;
}

fn nextField(bytes: []const u8, position: *usize) ?[]const u8 {
    if (position.* >= bytes.len) return null;
    const start = position.*;
    const end = std.mem.indexOfScalarPos(u8, bytes, start, 0) orelse return null;
    position.* = end + 1;
    return bytes[start..end];
}

fn parseSimplePath(record: []const u8) ?[]const u8 {
    if (record.len < 3 or record[1] != ' ') return null;
    return record[2..];
}

fn parseTypeRecord(record: []const u8, record_type: u8, spaces_before_path: usize) ?TypeRecord {
    if (record.len < 5 or record[0] != record_type or record[1] != ' ') return null;
    const xy = record[2..4];
    if (record[4] != ' ') return null;

    var index: usize = 5;
    var remaining = spaces_before_path;
    while (remaining > 0) : (remaining -= 1) {
        const space = std.mem.indexOfScalarPos(u8, record, index, ' ') orelse return null;
        index = space + 1;
    }
    if (index > record.len) return null;
    return .{ .x = xy[0], .y = xy[1], .submodule = record.len > 5 and record[5] == 'S', .path = record[index..] };
}

fn parseRenameRecord(record: []const u8) ?RenameRecord {
    const parsed = parseTypeRecord(record, '2', 7) orelse return null;
    return .{ .x = parsed.x, .y = parsed.y, .submodule = parsed.submodule, .path = parsed.path };
}

fn parseAheadBehind(value: []const u8, ahead: *?usize, behind: *?usize) void {
    var tokens = std.mem.tokenizeScalar(u8, value, ' ');
    const ahead_token = tokens.next() orelse return;
    const behind_token = tokens.next() orelse return;
    if (ahead_token.len < 2 or ahead_token[0] != '+') return;
    if (behind_token.len < 2 or behind_token[0] != '-') return;
    const parsed_ahead = std.fmt.parseInt(usize, ahead_token[1..], 10) catch return;
    const parsed_behind = std.fmt.parseInt(usize, behind_token[1..], 10) catch return;
    ahead.* = parsed_ahead;
    behind.* = parsed_behind;
}

fn appendChange(
    list: *std.ArrayList(GitChange),
    allocator: Allocator,
    path: []const u8,
    original: ?[]const u8,
    status: u8,
    conflict: ?[2]u8,
    submodule: bool,
) !void {
    const owned_path = try allocator.dupe(u8, path);
    errdefer allocator.free(owned_path);
    const owned_original = if (original) |value| try allocator.dupe(u8, value) else null;
    errdefer if (owned_original) |value| allocator.free(value);
    try list.append(allocator, .{
        .path = owned_path,
        .original_path = owned_original,
        .status = status,
        .conflict = conflict,
        .submodule = submodule,
    });
}

fn addXYChange(
    index_changes: *std.ArrayList(GitChange),
    working_tree_changes: *std.ArrayList(GitChange),
    allocator: Allocator,
    record: TypeRecord,
    original: ?[]const u8,
) !void {
    if (record.x != '.' and record.x != ' ') {
        try appendChange(index_changes, allocator, record.path, original, record.x, null, record.submodule);
    }
    if (record.y != '.' and record.y != ' ') {
        try appendChange(working_tree_changes, allocator, record.path, original, record.y, null, record.submodule);
    }
}

fn buildUpstream(allocator: Allocator, value: []const u8) !GitUpstreamRef {
    const slash = std.mem.indexOfScalar(u8, value, '/');
    const remote = if (slash) |index| value[0..index] else "";
    const name = if (slash) |index| value[index + 1 ..] else value;
    const owned_remote = try allocator.dupe(u8, remote);
    errdefer allocator.free(owned_remote);
    const owned_name = try allocator.dupe(u8, name);
    return .{ .remote = owned_remote, .name = owned_name };
}

fn buildHead(
    allocator: Allocator,
    oid: ?[]const u8,
    name: ?[]const u8,
    detached: bool,
    upstream: ?[]const u8,
    ahead: ?usize,
    behind: ?usize,
) !GitBranch {
    var branch = GitBranch{ .ref = .{ .ref_type = .head } };
    errdefer freeBranch(allocator, &branch);

    if (!detached) {
        if (name) |value| {
            if (value.len > 0) branch.ref.name = try allocator.dupe(u8, value);
        }
    }
    if (oid) |value| {
        if (value.len > 0 and !std.mem.eql(u8, value, "(initial)")) {
            branch.ref.commit = try allocator.dupe(u8, value);
        }
    }
    if (upstream) |value| {
        if (value.len > 0) branch.upstream = try buildUpstream(allocator, value);
    }
    branch.ahead = ahead;
    branch.behind = behind;
    return branch;
}

// ---------------------------------------------------------------------------
// `git for-each-ref` and `git diff --numstat -z` parsers
// ---------------------------------------------------------------------------

fn makeRef(
    allocator: Allocator,
    ref_type: GitRefType,
    name: []const u8,
    commit: []const u8,
    remote: ?[]const u8,
) !GitRef {
    const owned_name = try allocator.dupe(u8, name);
    errdefer allocator.free(owned_name);
    const owned_commit = try allocator.dupe(u8, commit);
    errdefer allocator.free(owned_commit);
    const owned_remote = if (remote) |value| try allocator.dupe(u8, value) else null;
    return .{
        .ref_type = ref_type,
        .name = owned_name,
        .commit = owned_commit,
        .remote = owned_remote,
    };
}

fn parseRefs(allocator: Allocator, bytes: []const u8) ![]GitRef {
    var refs: std.ArrayList(GitRef) = .empty;
    errdefer {
        freeRefs(allocator, refs.items);
        refs.deinit(allocator);
    }

    var lines = std.mem.splitScalar(u8, bytes, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        if (line.len == 0) continue;

        var fields = std.mem.splitScalar(u8, line, 0);
        const refname = fields.next() orelse continue;
        const objectname = fields.next() orelse continue;
        const peeled = fields.next() orelse "";

        var ref_type: GitRefType = undefined;
        var name: []const u8 = undefined;
        var remote: ?[]const u8 = null;
        if (std.mem.startsWith(u8, refname, "refs/heads/")) {
            ref_type = .head;
            name = refname["refs/heads/".len..];
        } else if (std.mem.startsWith(u8, refname, "refs/remotes/")) {
            const rest = refname["refs/remotes/".len..];
            const slash = std.mem.indexOfScalar(u8, rest, '/') orelse continue;
            if (slash == 0 or slash + 1 >= rest.len) continue;
            ref_type = .remote_head;
            name = rest;
            remote = rest[0..slash];
        } else if (std.mem.startsWith(u8, refname, "refs/tags/")) {
            ref_type = .tag;
            name = refname["refs/tags/".len..];
        } else {
            continue;
        }
        if (name.len == 0) continue;

        const commit = if (ref_type == .tag and peeled.len > 0) peeled else objectname;
        if (commit.len == 0) continue;

        const ref = try makeRef(allocator, ref_type, name, commit, remote);
        refs.append(allocator, ref) catch |err| {
            freeRef(allocator, ref);
            return err;
        };
    }
    return refs.toOwnedSlice(allocator);
}

fn parseNumStatCount(value: []const u8) usize {
    if (value.len == 0 or std.mem.eql(u8, value, "-")) return 0;
    return std.fmt.parseInt(usize, value, 10) catch 0;
}

fn parseNumStat(allocator: Allocator, bytes: []const u8) ![]GitDiffChange {
    var changes: std.ArrayList(GitDiffChange) = .empty;
    errdefer {
        for (changes.items) |change| freeChange(allocator, change.change);
        changes.deinit(allocator);
    }

    var position: usize = 0;
    while (nextField(bytes, &position)) |record| {
        if (record.len == 0) continue;
        const first_tab = std.mem.indexOfScalar(u8, record, '\t') orelse continue;
        const second_tab = std.mem.indexOfScalarPos(u8, record, first_tab + 1, '\t') orelse continue;
        const insertions = parseNumStatCount(record[0..first_tab]);
        const deletions = parseNumStatCount(record[first_tab + 1 .. second_tab]);
        const inline_path = record[second_tab + 1 ..];

        var path: []const u8 = undefined;
        var original: ?[]const u8 = null;
        if (inline_path.len > 0) {
            path = inline_path;
        } else {
            const old_path = nextField(bytes, &position) orelse break;
            const new_path = nextField(bytes, &position) orelse break;
            if (old_path.len == 0 or new_path.len == 0) continue;
            path = new_path;
            original = old_path;
        }
        if (path.len == 0) continue;

        const owned_path = try allocator.dupe(u8, path);
        errdefer allocator.free(owned_path);
        const owned_original = if (original) |value| try allocator.dupe(u8, value) else null;
        errdefer if (owned_original) |value| allocator.free(value);
        try changes.append(allocator, .{
            .change = .{ .path = owned_path, .original_path = owned_original },
            .insertions = insertions,
            .deletions = deletions,
        });
    }
    return changes.toOwnedSlice(allocator);
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

fn buildStatus(allocator: Allocator, fields: []const []const u8) ![]u8 {
    var buffer: std.ArrayList(u8) = .empty;
    errdefer buffer.deinit(allocator);
    for (fields) |field| {
        try buffer.appendSlice(allocator, field);
        try buffer.append(allocator, 0);
    }
    return buffer.toOwnedSlice(allocator);
}

fn expectChangePaths(changes: []const GitChange, expected: []const []const u8) !void {
    try std.testing.expectEqual(expected.len, changes.len);
    for (changes, expected) |change, path| {
        try std.testing.expectEqualStrings(path, change.path);
    }
}

fn hasChangePath(changes: []const GitChange, path: []const u8) bool {
    for (changes) |change| {
        if (std.mem.eql(u8, change.path, path)) return true;
    }
    return false;
}

fn findChange(changes: []const GitChange, path: []const u8) ?GitChange {
    for (changes) |change| {
        if (std.mem.eql(u8, change.path, path)) return change;
    }
    return null;
}

test "parseStatus: branch headers and staged/unstaged groups" {
    const allocator = std.testing.allocator;
    const bytes = try buildStatus(allocator, &.{
        "# branch.oid abc123",
        "# branch.head main",
        "# branch.upstream origin/main",
        "# branch.ab +2 -3",
        "1 M. N... 100644 100644 100644 aaa bbb src/staged.zig",
        "1 .M N... 100644 100644 100644 aaa bbb src/work.zig",
        "1 MM N... 100644 100644 100644 aaa bbb src/both.zig",
    });
    defer allocator.free(bytes);

    var state = try parseStatus(allocator, bytes);
    defer state.deinit(allocator);

    const head = state.head orelse return error.TestExpectedHead;
    try std.testing.expectEqual(GitRefType.head, head.ref.ref_type);
    try std.testing.expectEqualStrings("main", head.ref.name.?);
    try std.testing.expectEqualStrings("abc123", head.ref.commit.?);
    try std.testing.expect(head.upstream != null);
    try std.testing.expectEqualStrings("origin", head.upstream.?.remote);
    try std.testing.expectEqualStrings("main", head.upstream.?.name);
    try std.testing.expectEqual(@as(?usize, 2), head.ahead);
    try std.testing.expectEqual(@as(?usize, 3), head.behind);

    try expectChangePaths(state.index_changes, &.{ "src/staged.zig", "src/both.zig" });
    try expectChangePaths(state.working_tree_changes, &.{ "src/work.zig", "src/both.zig" });
    try std.testing.expectEqual(@as(usize, 0), state.merge_changes.len);
    try std.testing.expectEqual(@as(usize, 0), state.untracked_changes.len);
}

test "parseStatus: detached and unborn HEAD" {
    const allocator = std.testing.allocator;
    {
        const bytes = try buildStatus(allocator, &.{
            "# branch.oid 0123456789abcdef",
            "# branch.head (detached)",
        });
        defer allocator.free(bytes);
        var state = try parseStatus(allocator, bytes);
        defer state.deinit(allocator);
        const head = state.head.?;
        try std.testing.expect(head.ref.name == null);
        try std.testing.expectEqualStrings("0123456789abcdef", head.ref.commit.?);
    }
    {
        const bytes = try buildStatus(allocator, &.{
            "# branch.oid (initial)",
            "# branch.head main",
        });
        defer allocator.free(bytes);
        var state = try parseStatus(allocator, bytes);
        defer state.deinit(allocator);
        const head = state.head.?;
        try std.testing.expectEqualStrings("main", head.ref.name.?);
        try std.testing.expect(head.ref.commit == null);
    }
}

test "parseStatus: spaces and UTF-8 paths" {
    const allocator = std.testing.allocator;
    const bytes = try buildStatus(allocator, &.{
        "1 .M N... 100644 100644 100644 aaa bbb dir with space/ünïcode.zig",
    });
    defer allocator.free(bytes);
    var state = try parseStatus(allocator, bytes);
    defer state.deinit(allocator);
    try expectChangePaths(state.working_tree_changes, &.{"dir with space/ünïcode.zig"});
}

test "parseStatus: rename and copy records with -z original path" {
    const allocator = std.testing.allocator;
    const bytes = try buildStatus(allocator, &.{
        "2 R. N... 100644 100644 100644 aaa bbb R100 new name.zig",
        "old name.zig",
        "2 C. N... 100644 100644 100644 aaa bbb C75 copy.zig",
        "source.zig",
        "2 RM N... 100644 100644 100644 aaa bbb R100 both.zig",
        "both old.zig",
    });
    defer allocator.free(bytes);
    var state = try parseStatus(allocator, bytes);
    defer state.deinit(allocator);

    try std.testing.expectEqual(@as(usize, 3), state.index_changes.len);
    const renamed = findChange(state.index_changes, "new name.zig") orelse return error.TestExpectedChange;
    try std.testing.expectEqualStrings("old name.zig", renamed.original_path.?);
    const copied = findChange(state.index_changes, "copy.zig") orelse return error.TestExpectedChange;
    try std.testing.expectEqualStrings("source.zig", copied.original_path.?);
    const both = findChange(state.index_changes, "both.zig") orelse return error.TestExpectedChange;
    try std.testing.expectEqualStrings("both old.zig", both.original_path.?);

    // `RM` is staged + modified in the working tree.
    try std.testing.expect(hasChangePath(state.working_tree_changes, "both.zig"));
    try std.testing.expectEqual(@as(usize, 1), state.working_tree_changes.len);
}

test "parseStatus: unmerged and untracked records" {
    const allocator = std.testing.allocator;
    const bytes = try buildStatus(allocator, &.{
        "u UU N... 100644 100644 100644 100644 aaa bbb ccc conflict.zig",
        "u AA N... 100644 100644 100644 100644 aaa bbb ccc added.zig",
        "? untracked.zig",
        "? nested-repository/",
        "! ignored.zig",
    });
    defer allocator.free(bytes);
    var state = try parseStatus(allocator, bytes);
    defer state.deinit(allocator);

    try expectChangePaths(state.merge_changes, &.{ "conflict.zig", "added.zig" });
    // The conflict XY pair is preserved for the upstream conflict status map.
    try std.testing.expectEqual(@as(u8, 'U'), state.merge_changes[0].conflict.?[0]);
    try std.testing.expectEqual(@as(u8, 'U'), state.merge_changes[0].conflict.?[1]);
    try std.testing.expectEqual(@as(u8, 'A'), state.merge_changes[1].conflict.?[0]);
    try std.testing.expectEqual(@as(u8, 'A'), state.merge_changes[1].conflict.?[1]);
    try std.testing.expect(state.untracked_changes[0].conflict == null);
    try std.testing.expectEqual(@as(usize, 0), state.index_changes.len);
    try std.testing.expectEqual(@as(usize, 0), state.working_tree_changes.len);
    try expectChangePaths(state.untracked_changes, &.{"untracked.zig"});
}

test "parseStatus: carries Gitlink identity in both change groups" {
    const a = std.testing.allocator;
    const bytes = try buildStatus(a, &.{
        "1 MM SCM. 160000 160000 160000 aaa bbb module",
        "1 .M N... 100644 100644 100644 aaa bbb regular.zig",
    });
    defer a.free(bytes);
    var state = try parseStatus(a, bytes);
    defer state.deinit(a);
    try std.testing.expect(state.index_changes[0].submodule);
    try std.testing.expect(state.working_tree_changes[0].submodule);
    try std.testing.expect(!state.working_tree_changes[1].submodule);
}

test "parseStatus: malformed and truncated records are skipped" {
    const allocator = std.testing.allocator;
    const valid = try buildStatus(allocator, &.{
        "not-a-record",
        "1 M. N... 100644 100644 100644 aaa",
        "u XX too",
        "1 .M N... 100644 100644 100644 aaa bbb kept.zig",
        "2 R. N... 100644 100644 100644 aaa bbb R100 missing-original.zig",
    });
    defer allocator.free(valid);
    var state = try parseStatus(allocator, valid);
    defer state.deinit(allocator);
    try expectChangePaths(state.working_tree_changes, &.{"kept.zig"});

    // A trailing record without its terminating NUL is truncated and dropped.
    var truncated: std.ArrayList(u8) = .empty;
    defer truncated.deinit(allocator);
    try truncated.appendSlice(allocator, "1 .M N... 100644 100644 100644 aaa bbb ok.zig");
    try truncated.append(allocator, 0);
    try truncated.appendSlice(allocator, "1 .M N... 100644 100644 100644 aaa bbb dropped.zig");
    var truncated_state = try parseStatus(allocator, truncated.items);
    defer truncated_state.deinit(allocator);
    try expectChangePaths(truncated_state.working_tree_changes, &.{"ok.zig"});
}

test "parseStatus: entry cap" {
    const allocator = std.testing.allocator;
    var buffer: std.ArrayList(u8) = .empty;
    defer buffer.deinit(allocator);
    for (0..max_status_entries + 50) |index| {
        var line_buffer: [64]u8 = undefined;
        const line = try std.fmt.bufPrint(&line_buffer, "? file{d}.zig", .{index});
        try buffer.appendSlice(allocator, line);
        try buffer.append(allocator, 0);
    }

    var state = try parseStatus(allocator, buffer.items);
    defer state.deinit(allocator);
    try std.testing.expectEqual(max_status_entries, state.untracked_changes.len);
    try std.testing.expectEqualStrings("file0.zig", state.untracked_changes[0].path);
}

test "parseNumStat: ordinary and rename records" {
    const allocator = std.testing.allocator;
    const bytes = try buildStatus(allocator, &.{
        "3\t1\tsrc/a.zig",
        "0\t0\t",
        "old.zig",
        "new.zig",
        "2\t0\tbinary-ish.dat",
    });
    defer allocator.free(bytes);

    const changes = try parseNumStat(allocator, bytes);
    defer {
        for (changes) |change| freeChange(allocator, change.change);
        allocator.free(changes);
    }

    try std.testing.expectEqual(@as(usize, 3), changes.len);
    try std.testing.expectEqualStrings("src/a.zig", changes[0].change.path);
    try std.testing.expectEqual(@as(usize, 3), changes[0].insertions);
    try std.testing.expectEqual(@as(usize, 1), changes[0].deletions);
    try std.testing.expectEqualStrings("new.zig", changes[1].change.path);
    try std.testing.expectEqualStrings("old.zig", changes[1].change.original_path.?);
    try std.testing.expectEqualStrings("binary-ish.dat", changes[2].change.path);
}

test "blob cache: same pointer and invalidate forces a re-read" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buffer);
    const root = root_buffer[0..root_len];

    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "file.txt", .data = "first\n" });

    var cli = try Git.init(allocator, .{ .io = std.testing.io, .max_file_size_kb = 1 });
    defer cli.deinit();

    const first = (try cli.readRefCached(root, "file.txt", .working)).?;
    try std.testing.expectEqualStrings("first\n", first);
    const second = (try cli.readRefCached(root, "file.txt", .working)).?;
    try std.testing.expectEqualStrings("first\n", second);
    try std.testing.expectEqual(first.ptr, second.ptr);

    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "file.txt", .data = "second\n" });
    const still_cached = (try cli.readRefCached(root, "file.txt", .working)).?;
    try std.testing.expectEqual(first.ptr, still_cached.ptr);
    try std.testing.expectEqualStrings("first\n", still_cached);

    cli.invalidate();
    const refreshed = (try cli.readRefCached(root, "file.txt", .working)).?;
    try std.testing.expectEqualStrings("second\n", refreshed);
}

test "readRef: binary, invalid UTF-8 and oversized files are skipped" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buffer);
    const root = root_buffer[0..root_len];

    var exact_data: [1024]u8 = undefined;
    @memset(&exact_data, 'x');
    var oversized_data: [2048]u8 = undefined;
    @memset(&oversized_data, 'x');

    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "binary.dat", .data = "A\x00B" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "invalid.dat", .data = "\xff\xfe" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "exact.txt", .data = &exact_data });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "oversized.txt", .data = &oversized_data });

    var cli = try Git.init(allocator, .{ .io = std.testing.io, .max_file_size_kb = 1 });
    defer cli.deinit();

    try std.testing.expect((try cli.readRef(root, "binary.dat", .working)) == null);
    try std.testing.expect((try cli.readRef(root, "invalid.dat", .working)) == null);
    try std.testing.expect((try cli.readRef(root, "oversized.txt", .working)) == null);
    try std.testing.expect((try cli.readRef(root, "missing.txt", .working)) == null);
    try std.testing.expect((try cli.readRef(root, "..", .working)) == null);

    const exact = (try cli.readRef(root, "exact.txt", .working)).?;
    defer allocator.free(exact);
    try std.testing.expectEqual(@as(usize, 1024), exact.len);

    var unlimited = try Git.init(allocator, .{ .io = std.testing.io, .max_file_size_kb = 0 });
    defer unlimited.deinit();
    const larger = (try unlimited.readRef(root, "oversized.txt", .working)).?;
    defer allocator.free(larger);
    try std.testing.expectEqual(@as(usize, oversized_data.len), larger.len);
    try std.testing.expect((try unlimited.readRef(root, "binary.dat", .working)) == null);
}

fn createExternalTempDir(allocator: Allocator) ![]u8 {
    var random: [12]u8 = undefined;
    std.testing.io.random(&random);
    var encoded: [std.base64.url_safe.Encoder.calcSize(12)]u8 = undefined;
    _ = std.base64.url_safe.Encoder.encode(&encoded, &random);
    const path = try std.fmt.allocPrint(allocator, "/tmp/minecode-gitcli-{s}", .{encoded});
    std.Io.Dir.cwd().createDirPath(std.testing.io, path) catch |err| {
        allocator.free(path);
        return err;
    };
    return path;
}

test "discover: non-repository and disabled provider do not crash" {
    const allocator = std.testing.allocator;
    // `std.testing.tmpDir` lives under the workspace repository, so a
    // non-repository scan needs a directory outside any working tree.
    const root = createExternalTempDir(allocator) catch return error.SkipZigTest;
    defer {
        std.Io.Dir.cwd().deleteTree(std.testing.io, root) catch {};
        allocator.free(root);
    }

    var cli = try Git.init(allocator, .{ .io = std.testing.io, .timeout_ms = 2000 });
    defer cli.deinit();
    try std.testing.expect((try cli.discover(root)) == null);
    try std.testing.expect(!cli.isDisabled());
    try std.testing.expectError(error.NoGit, cli.status(root));

    var disabled = try Git.init(allocator, .{ .io = std.testing.io, .enabled = false });
    defer disabled.deinit();
    try std.testing.expect(disabled.isDisabled());
    try std.testing.expect((try disabled.discover(root)) == null);

    var missing = try Git.init(allocator, .{
        .io = std.testing.io,
        .git_path = "/definitely/not-installed/git",
        .timeout_ms = 2000,
    });
    defer missing.deinit();
    try std.testing.expect((try missing.discover(root)) == null);
    try std.testing.expect(missing.isDisabled());
}

test "discover: preserve the workspace alias when Git returns a different absolute root" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "repo/child");
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);
    if (!try gitOk(a, root, &.{ "init", "repo" })) return error.SkipZigTest;
    const git = try Git.init(a, .{ .io = io });
    defer git.deinit();
    if (!git.hasGitVersionAtLeast(2, 31)) return error.SkipZigTest;
    tmp.dir.symLink(io, "repo", "alias", .{ .is_directory = true }) catch |err| {
        if (builtin.os.tag == .windows) return error.SkipZigTest;
        return err;
    };
    const alias = try std.fs.path.join(a, &.{ root, "alias" });
    defer a.free(alias);
    const child = try std.fs.path.join(a, &.{ alias, "child" });
    defer a.free(child);
    for ([_][]const u8{ alias, child }) |path| {
        const discovered = (try git.discover(path)) orelse return error.TestExpectedRepository;
        defer a.free(discovered);
        try std.testing.expectEqualStrings(alias, discovered);
    }
}

test "discover: git roots are normalized to native separators" {
    // Git for Windows prints `--show-toplevel` with `/`; the workspace folder
    // is spelled with `\`, so both must compare equal after discovery.
    var posix = [_]u8{ '/', 'a', '/', 'b' };
    try std.testing.expectEqualStrings("/a/b", Git.normalizeRoot(&posix, false));

    var windows = [_]u8{ 'C', ':', '/', 'a', '/', 'b' };
    try std.testing.expectEqualStrings("C:\\a\\b", Git.normalizeRoot(&windows, true));
}

test "discover: repository lookup accepts either separator on Windows" {
    try std.testing.expect(Git.equalRoots("C:/a/b", "C:\\a\\b", true));
    try std.testing.expect(!Git.equalRoots("C:/a/b", "C:/a/c", true));
    try std.testing.expect(!Git.equalRoots("C:/a/b", "C:\\a\\c", true));
    try std.testing.expect(!Git.equalRoots("/a/b", "\\a\\b", false));
}

fn runTestGit(allocator: Allocator, cwd: []const u8, args: []const []const u8) !std.process.RunResult {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(allocator);
    try argv.append(allocator, "git");
    try argv.appendSlice(allocator, args);
    return std.process.run(allocator, std.testing.io, .{
        .argv = argv.items,
        .cwd = .{ .path = cwd },
        .stdout_limit = .limited(1024 * 1024),
        .stderr_limit = .limited(1024 * 1024),
        .timeout = .{ .duration = .{ .raw = std.Io.Duration.fromMilliseconds(20_000), .clock = .awake } },
    });
}

fn gitOk(allocator: Allocator, cwd: []const u8, args: []const []const u8) !bool {
    const result = runTestGit(allocator, cwd, args) catch return error.SkipZigTest;
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    return result.term.success();
}

test "integration: Git captures timed process pipes from a WorkerIo fiber" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", a);
    defer a.free(root);
    if (!try gitOk(a, root, &.{"init"})) return error.SkipZigTest;
    var runtime = try WorkerIo.init(a, std.testing.io, .{});
    defer runtime.deinit();
    const git = try Git.init(a, .{ .io = runtime.io() });
    defer git.deinit();
    const Probe = struct {
        fn run(g: *Git, cwd: []const u8) !void {
            const version = try g.run(&.{ g.exe, "--version" }, cwd, discovery_output_limit);
            defer a.free(version.stdout);
            defer a.free(version.stderr);
            try std.testing.expect(version.term.success());
            try std.testing.expect(std.mem.startsWith(u8, version.stdout, "git version "));
            const hash = try g.runWithInput(&.{ g.exe, "hash-object", "--stdin" }, cwd, "worker pipe");
            defer a.free(hash.stdout);
            defer a.free(hash.stderr);
            try std.testing.expect(hash.term.success());
            try std.testing.expect(std.mem.trim(u8, hash.stdout, " \r\n").len > 0);
        }
    };
    try runtime.run(Probe.run, .{ git, root });
}

test "integration: stage supplied contents without changing the working file or executable mode" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buffer);
    const root = root_buffer[0..root_len];
    if (!try gitOk(allocator, root, &.{"init"})) return error.SkipZigTest;
    _ = try gitOk(allocator, root, &.{ "config", "core.autocrlf", "false" });
    _ = try gitOk(allocator, root, &.{ "config", "user.name", "Test User" });
    _ = try gitOk(allocator, root, &.{ "config", "user.email", "test@example.com" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "script.txt", .data = "first\nsecond\n" });
    if (!try gitOk(allocator, root, &.{ "add", "script.txt" })) return error.SkipZigTest;
    if (!try gitOk(allocator, root, &.{ "update-index", "--chmod=+x", "script.txt" })) return error.SkipZigTest;
    if (!try gitOk(allocator, root, &.{ "-c", "commit.gpgsign=false", "commit", "-m", "initial" })) return error.SkipZigTest;
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "script.txt", .data = "FIRST\nSECOND\n" });
    var cli = try Git.init(allocator, .{ .io = std.testing.io, .timeout_ms = 20_000 });
    defer cli.deinit();
    try cli.stage(root, "script.txt", "FIRST\nsecond\n");
    const index = (try cli.readRef(root, "script.txt", .index)).?;
    defer allocator.free(index);
    try std.testing.expectEqualStrings("FIRST\nsecond\n", index);
    const working = (try cli.readRef(root, "script.txt", .working)).?;
    defer allocator.free(working);
    try std.testing.expectEqualStrings("FIRST\nSECOND\n", working);
    const mode = try runTestGit(allocator, root, &.{ "ls-files", "--stage", "--", "script.txt" });
    defer allocator.free(mode.stdout);
    defer allocator.free(mode.stderr);
    try std.testing.expect(std.mem.startsWith(u8, mode.stdout, "100755 "));
    try cli.stage(root, "new.txt", "new\n");
    const added = (try cli.readRef(root, "new.txt", .index)).?;
    defer allocator.free(added);
    try std.testing.expectEqualStrings("new\n", added);
}

test "integration: status reports remotes, merge/rebase state and detached tags" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buffer);
    const root = root_buffer[0..root_len];
    if (!try gitOk(allocator, root, &.{"init"})) return error.SkipZigTest;
    _ = try gitOk(allocator, root, &.{ "config", "core.autocrlf", "false" });
    _ = try gitOk(allocator, root, &.{ "config", "user.name", "Test User" });
    _ = try gitOk(allocator, root, &.{ "config", "user.email", "test@example.com" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "a.txt", .data = "a\n" });
    if (!try gitOk(allocator, root, &.{ "add", "a.txt" })) return error.SkipZigTest;
    if (!try gitOk(allocator, root, &.{ "-c", "commit.gpgsign=false", "commit", "-m", "initial" })) return error.SkipZigTest;
    if (!try gitOk(allocator, root, &.{ "remote", "add", "origin", "file:///tmp/origin.git" })) return error.SkipZigTest;
    if (!try gitOk(allocator, root, &.{ "remote", "set-url", "--push", "origin", "no_push" })) return error.SkipZigTest;

    var cli = try Git.init(allocator, .{ .io = std.testing.io, .timeout_ms = 20_000 });
    defer cli.deinit();

    var state = try cli.status(root);
    try std.testing.expectEqual(@as(usize, 1), state.remotes.len);
    try std.testing.expectEqualStrings("origin", state.remotes[0].name);
    try std.testing.expectEqualStrings("file:///tmp/origin.git", state.remotes[0].fetch_url.?);
    try std.testing.expectEqualStrings("no_push", state.remotes[0].push_url.?);
    try std.testing.expect(state.remotes[0].is_read_only);
    try std.testing.expect(!state.merge_in_progress and !state.rebase_in_progress);
    state.deinit(allocator);

    // A real merge conflict marker makes status report the merge state.
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = ".git/MERGE_HEAD", .data = "0000000000000000000000000000000000000000\n" });
    state = try cli.status(root);
    try std.testing.expect(state.merge_in_progress);
    state.deinit(allocator);
    try tmp.dir.deleteFile(std.testing.io, ".git/MERGE_HEAD");

    var rebase_path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const rebase_path = try std.fmt.bufPrint(&rebase_path_buffer, "{s}/.git/rebase-merge", .{root});
    try std.Io.Dir.cwd().createDirPath(std.testing.io, rebase_path);
    state = try cli.status(root);
    try std.testing.expect(state.rebase_in_progress);
    state.deinit(allocator);
    try std.Io.Dir.cwd().deleteTree(std.testing.io, rebase_path);

    if (!try gitOk(allocator, root, &.{ "tag", "v1" })) return error.SkipZigTest;
    if (!try gitOk(allocator, root, &.{ "checkout", "--detach", "v1" })) return error.SkipZigTest;
    state = try cli.status(root);
    try std.testing.expect(state.head != null);
    try std.testing.expectEqual(GitRefType.tag, state.head.?.ref.ref_type);
    try std.testing.expectEqualStrings("v1", state.head.?.ref.name.?);
    state.deinit(allocator);
}

test "integration: temp repository status and readRef" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buffer);
    const root = root_buffer[0..root_len];

    if (!try gitOk(allocator, root, &.{"init"})) return error.SkipZigTest;
    _ = try gitOk(allocator, root, &.{ "symbolic-ref", "HEAD", "refs/heads/main" });
    _ = try gitOk(allocator, root, &.{ "config", "user.name", "Test User" });
    _ = try gitOk(allocator, root, &.{ "config", "user.email", "test@example.com" });

    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "a.txt", .data = "one\ntwo\n" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "old.txt", .data = "old\n" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "gone.txt", .data = "gone\n" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "binary.dat", .data = "A\x00B" });
    if (!try gitOk(allocator, root, &.{ "add", "a.txt", "old.txt", "gone.txt", "binary.dat" })) return error.SkipZigTest;
    if (!try gitOk(allocator, root, &.{ "-c", "commit.gpgsign=false", "commit", "-m", "initial" })) return error.SkipZigTest;

    // Working-tree modification.
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "a.txt", .data = "one\nTWO\n" });
    // Staged addition.
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "b.txt", .data = "bee\n" });
    // Untracked file.
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "untracked.txt", .data = "untracked\n" });
    // Staged rename.
    if (!try gitOk(allocator, root, &.{ "mv", "old.txt", "new.txt" })) return error.SkipZigTest;
    // Unstaged deletion.
    try tmp.dir.deleteFile(std.testing.io, "gone.txt");
    if (!try gitOk(allocator, root, &.{ "add", "b.txt" })) return error.SkipZigTest;

    var cli = try Git.init(allocator, .{ .io = std.testing.io, .timeout_ms = 20_000 });
    defer cli.deinit();

    const discovered = (try cli.discover(root)) orelse return error.SkipZigTest;
    defer allocator.free(discovered);
    try std.testing.expectEqualStrings(root, discovered);

    var state = try cli.status(discovered);
    defer state.deinit(allocator);

    const head = state.head orelse return error.TestExpectedHead;
    try std.testing.expectEqualStrings("main", head.ref.name.?);
    try std.testing.expect(head.ref.commit != null);
    try std.testing.expectEqual(@as(usize, 40), head.ref.commit.?.len);

    try std.testing.expect(hasChangePath(state.index_changes, "b.txt"));
    try std.testing.expect(hasChangePath(state.index_changes, "new.txt"));
    const renamed = findChange(state.index_changes, "new.txt") orelse return error.TestExpectedChange;
    try std.testing.expectEqualStrings("old.txt", renamed.original_path.?);
    try std.testing.expect(hasChangePath(state.working_tree_changes, "a.txt"));
    try std.testing.expect(hasChangePath(state.working_tree_changes, "gone.txt"));
    try std.testing.expect(hasChangePath(state.untracked_changes, "untracked.txt"));
    try std.testing.expectEqual(@as(usize, 0), state.merge_changes.len);

    {
        const value = (try cli.readRef(discovered, "a.txt", .head)).?;
        defer allocator.free(value);
        try std.testing.expectEqualStrings("one\ntwo\n", value);
    }
    {
        const value = (try cli.readRef(discovered, "a.txt", .index)).?;
        defer allocator.free(value);
        try std.testing.expectEqualStrings("one\ntwo\n", value);
    }
    {
        const value = (try cli.readRef(discovered, "a.txt", .working)).?;
        defer allocator.free(value);
        try std.testing.expectEqualStrings("one\nTWO\n", value);
    }
    try std.testing.expect((try cli.readRef(discovered, "b.txt", .head)) == null);
    {
        const value = (try cli.readRef(discovered, "b.txt", .index)).?;
        defer allocator.free(value);
        try std.testing.expectEqualStrings("bee\n", value);
    }
    {
        const value = (try cli.readRef(discovered, "gone.txt", .head)).?;
        defer allocator.free(value);
        try std.testing.expectEqualStrings("gone\n", value);
    }
    try std.testing.expect((try cli.readRef(discovered, "gone.txt", .working)) == null);
    {
        const value = (try cli.readRef(discovered, "old.txt", .head)).?;
        defer allocator.free(value);
        try std.testing.expectEqualStrings("old\n", value);
    }
    try std.testing.expect((try cli.readRef(discovered, "old.txt", .index)) == null);
    try std.testing.expect((try cli.readRef(discovered, "new.txt", .head)) == null);
    {
        const value = (try cli.readRef(discovered, "new.txt", .index)).?;
        defer allocator.free(value);
        try std.testing.expectEqualStrings("old\n", value);
    }
    try std.testing.expect((try cli.readRef(discovered, "binary.dat", .head)) == null);
    {
        const value = (try cli.readRef(discovered, "untracked.txt", .working)).?;
        defer allocator.free(value);
        try std.testing.expectEqualStrings("untracked\n", value);
    }

    // Cache: same borrowed pointer until invalidated; a status refresh drops it.
    const cached_first = (try cli.readRefCached(discovered, "a.txt", .working)).?;
    try std.testing.expectEqualStrings("one\nTWO\n", cached_first);
    const cached_second = (try cli.readRefCached(discovered, "a.txt", .working)).?;
    try std.testing.expectEqual(cached_first.ptr, cached_second.ptr);

    var fresh_state = try cli.status(discovered);
    defer fresh_state.deinit(allocator);
    const after_refresh = (try cli.readRefCached(discovered, "a.txt", .working)).?;
    try std.testing.expectEqualStrings("one\nTWO\n", after_refresh);
}

test "integration: openRepository reuses a repository and refresh updates state" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buffer);
    const root = root_buffer[0..root_len];

    if (!try gitOk(allocator, root, &.{"init"})) return error.SkipZigTest;
    _ = try gitOk(allocator, root, &.{ "symbolic-ref", "HEAD", "refs/heads/main" });
    _ = try gitOk(allocator, root, &.{ "config", "user.name", "Test User" });
    _ = try gitOk(allocator, root, &.{ "config", "user.email", "test@example.com" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "tracked.txt", .data = "one\n" });
    if (!try gitOk(allocator, root, &.{ "add", "tracked.txt" })) return error.SkipZigTest;
    if (!try gitOk(allocator, root, &.{ "-c", "commit.gpgsign=false", "commit", "-m", "initial" })) return error.SkipZigTest;

    var cli = try Git.init(allocator, .{ .io = std.testing.io, .timeout_ms = 20_000 });
    defer cli.deinit();

    const first = (try cli.openRepository(root)) orelse return error.SkipZigTest;
    try std.testing.expectEqual(@as(usize, 1), cli.repositories().len);
    const first_repo: *git_browser.GitRepository = @ptrCast(@alignCast(first.context));
    try std.testing.expectEqualStrings(root, first.root_path);

    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "tracked.txt", .data = "two\n" });
    const second = (try cli.openRepository(root)) orelse return error.SkipZigTest;
    try std.testing.expectEqual(@as(usize, 1), cli.repositories().len);
    const second_repo: *git_browser.GitRepository = @ptrCast(@alignCast(second.context));
    try std.testing.expectEqual(first_repo, second_repo);
    try std.testing.expect(hasChangePath(second_repo.stateRef().working_tree_changes, "tracked.txt"));

    var delegated = cli.interface();
    try std.testing.expectEqual(@as(usize, 1), delegated.repositories().len);
    const reopened = (try delegated.openRepository(root)) orelse return error.SkipZigTest;
    try std.testing.expectEqual(first_repo, @as(*git_browser.GitRepository, @ptrCast(@alignCast(reopened.context))));
}

test "integration: Git getRefs limits history to the requested reference patterns" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPath(io, &buf)];
    if (!try gitOk(a, root, &.{"init"})) return error.SkipZigTest;
    try std.testing.expect(try gitOk(a, root, &.{ "symbolic-ref", "HEAD", "refs/heads/main" }));
    try std.testing.expect(try gitOk(a, root, &.{ "-c", "user.name=Test", "-c", "user.email=test@example.com", "-c", "commit.gpgsign=false", "commit", "--allow-empty", "-m", "base" }));
    try std.testing.expect(try gitOk(a, root, &.{ "branch", "feature" }));
    try std.testing.expect(try gitOk(a, root, &.{ "update-ref", "refs/tags/release", "HEAD" }));
    const cli = try Git.init(a, .{ .io = io });
    defer cli.deinit();
    const refs = try cli.getRefs(a, root, .{ .patterns = &.{ "refs/heads/feature", "tags/release" } }, CancellationToken.None);
    defer git_common.freeGitRefs(a, refs);
    try std.testing.expectEqual(2, refs.len);
    try std.testing.expectEqualStrings("feature", refs[0].name.?);
    try std.testing.expectEqualStrings("release", refs[1].name.?);
}

test "integration: Git buffer distinguishes binary bytes, missing refs, and conflict stages" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(io, &root_buffer)];
    if (!try gitOk(a, root, &.{"init"})) return error.SkipZigTest;
    try std.testing.expect(try gitOk(a, root, &.{ "symbolic-ref", "HEAD", "refs/heads/main" }));
    try std.testing.expect(try gitOk(a, root, &.{ "config", "core.autocrlf", "false" }));
    try std.testing.expect(try gitOk(a, root, &.{ "config", "user.name", "Test User" }));
    try std.testing.expect(try gitOk(a, root, &.{ "config", "user.email", "test@example.com" }));
    const utf16 = "\xff\xfeA\x00\n\x00";
    try tmp.dir.writeFile(io, .{ .sub_path = "encoded.txt", .data = utf16 });
    try tmp.dir.writeFile(io, .{ .sub_path = "conflict.txt", .data = "base\n" });
    try std.testing.expect(try gitOk(a, root, &.{ "add", "encoded.txt", "conflict.txt" }));
    try std.testing.expect(try gitOk(a, root, &.{ "-c", "commit.gpgsign=false", "commit", "-m", "base" }));
    try std.testing.expect(try gitOk(a, root, &.{ "checkout", "-b", "other" }));
    try tmp.dir.writeFile(io, .{ .sub_path = "conflict.txt", .data = "theirs\n" });
    try std.testing.expect(try gitOk(a, root, &.{ "-c", "commit.gpgsign=false", "commit", "-am", "other" }));
    try std.testing.expect(try gitOk(a, root, &.{ "checkout", "main" }));
    try tmp.dir.writeFile(io, .{ .sub_path = "conflict.txt", .data = "ours\n" });
    try std.testing.expect(try gitOk(a, root, &.{ "-c", "commit.gpgsign=false", "commit", "-am", "main" }));
    try std.testing.expect(!try gitOk(a, root, &.{ "-c", "commit.gpgsign=false", "merge", "other" }));

    var cli = try Git.init(a, .{ .io = io, .timeout_ms = 20_000 });
    defer cli.deinit();
    const bytes = try cli.readGitBuffer(root, "HEAD", "encoded.txt");
    defer a.free(bytes);
    try std.testing.expectEqualSlices(u8, utf16, bytes);
    try std.testing.expect((try cli.readRef(root, "encoded.txt", .head)) == null);
    for ([_][]const u8{ ":1", ":2", ":3" }, [_][]const u8{ "base\n", "ours\n", "theirs\n" }) |ref, expected| {
        const blob = try cli.readGitBuffer(root, ref, "conflict.txt");
        defer a.free(blob);
        try std.testing.expectEqualStrings(expected, blob);
    }
    try std.testing.expectError(error.FileNotFound, cli.readGitBuffer(root, "HEAD", "missing.txt"));
    const empty = try cli.getEmptyTree(root);
    defer a.free(empty);
    const missing_at_empty = try cli.readGitBuffer(root, empty, "conflict.txt");
    defer a.free(missing_at_empty);
    try std.testing.expectEqual(@as(usize, 0), missing_at_empty.len);
}

test "integration: named Git branch argv outlives the local and remote ref construction" {
    const a = std.heap.page_allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(io, &root_buffer)];
    if (!try gitOk(a, root, &.{"init"})) return error.SkipZigTest;
    try std.testing.expect(try gitOk(a, root, &.{ "symbolic-ref", "HEAD", "refs/heads/main" }));
    try std.testing.expect(try gitOk(a, root, &.{ "config", "user.name", "Test User" }));
    try std.testing.expect(try gitOk(a, root, &.{ "config", "user.email", "test@example.com" }));
    try std.testing.expect(try gitOk(a, root, &.{ "-c", "commit.gpgsign=false", "commit", "--allow-empty", "-m", "initial" }));
    var cli = try Git.init(a, .{ .io = io });
    defer cli.deinit();
    var branch = (try cli.getBranch(a, root, "main")) orelse return error.TestExpectedBranch;
    defer branch.deinit(a);
    try std.testing.expectEqualStrings("main", branch.ref.name.?);
}
