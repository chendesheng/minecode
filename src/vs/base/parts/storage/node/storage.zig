// Port of `src/vs/base/parts/storage/node/storage.ts`.
//
// Terminal adaptation: `@vscode/sqlite3` is replaced by the `zig-sqlite`
// package (SQLite amalgamation fetched as a Zig dependency). The upstream
// callback/promise style becomes synchronous; `onDidChangeItemsExternal` is
// `Event.None` because the database has exactly one client, like upstream.
// The `VSCODE_TRACE_STORAGE` environment gate is the caller's responsibility:
// pass `log_trace` only when storage tracing is enabled.
const std = @import("std");
const Allocator = std.mem.Allocator;
const sqlite = @import("sqlite");
const common = @import("../common/storage.zig");

pub const LoggingOptions = struct {
    context: *anyopaque = undefined,
    log_error: ?*const fn (context: *anyopaque, message: []const u8) void = null,
    log_trace: ?*const fn (context: *anyopaque, message: []const u8) void = null,
};

pub const Options = struct {
    logging: ?LoggingOptions = null,
    use_wal: bool = false,
    /// Configures SQLite's busy timeout when another process holds a write
    /// lock (upstream `busyTimeout`).
    busy_timeout_ms: ?u32 = null,
};

pub const SQLiteStorageDatabase = struct {
    pub const in_memory_path = ":memory:";

    /// Timeout in ms to retry when opening the DB fails with SQLITE_BUSY.
    const busy_open_timeout_ms = 2000;
    /// Maximum number of host parameters within one statement.
    const max_host_parameters = 256;

    const Row = struct { key: []const u8, value: []const u8 };

    const Connection = struct {
        db: sqlite.Db,
        is_in_memory: bool,
        is_erroneous: bool = false,
        last_error: ?[]u8 = null,

        fn deinit(self: *Connection, allocator: Allocator) void {
            self.db.deinit();
            if (self.last_error) |message| allocator.free(message);
            self.* = undefined;
        }
    };

    const RawStatement = struct {
        stmt: *sqlite.c.sqlite3_stmt,
        db: *sqlite.c.sqlite3,

        fn finalize(self: RawStatement) void {
            _ = sqlite.c.sqlite3_finalize(self.stmt);
        }
    };

    allocator: Allocator,
    io: std.Io,
    path: []u8,
    options: Options,
    logger: Logger,
    connection: Connection,
    /// The connection is consumed by `close`; `deinit` must not close it again.
    closed: bool = false,

    /// Opens (and initializes) the database. Upstream connects from the
    /// constructor; a failing connection falls back to the backup and finally
    /// to an in-memory database, so `open` only fails when even that fails.
    pub fn open(allocator: Allocator, io: std.Io, path: []const u8, options: Options) !SQLiteStorageDatabase {
        const owned_path = try allocator.dupe(u8, path);
        errdefer allocator.free(owned_path);
        var self = SQLiteStorageDatabase{
            .allocator = allocator,
            .io = io,
            .path = owned_path,
            .options = options,
            .logger = Logger.init(options.logging),
            .connection = undefined,
            .closed = false,
        };
        self.connection = try self.connect(path, true);
        return self;
    }

    pub fn deinit(self: *SQLiteStorageDatabase) void {
        if (!self.closed) self.connection.deinit(self.allocator);
        self.allocator.free(self.path);
        self.* = undefined;
    }

    pub fn interface(self: *SQLiteStorageDatabase) common.IStorageDatabase {
        return .{
            .context = self,
            .on_did_change_items_external = null, // upstream Event.None: single client
            .get_items = interfaceGetItems,
            .update_items = interfaceUpdateItems,
            .optimize = interfaceOptimize,
            .close = interfaceClose,
        };
    }

    fn interfaceGetItems(context: *anyopaque, allocator: Allocator) anyerror!common.StringMap {
        const self: *SQLiteStorageDatabase = @ptrCast(@alignCast(context));
        return self.getItems(allocator);
    }

    pub fn getItems(self: *SQLiteStorageDatabase, allocator: Allocator) !common.StringMap {
        return self.selectItems(allocator, null);
    }

    /// The native storage channel resolves a batch of changed keys from one
    /// committed SQLite snapshot, in place of the Electron main process cache.
    pub fn getItemsByKeys(self: *SQLiteStorageDatabase, allocator: Allocator, keys: []const []const u8) !common.StringMap {
        const json = try std.json.Stringify.valueAlloc(allocator, keys, .{});
        defer allocator.free(json);
        return self.selectItems(allocator, json);
    }

    pub fn isInMemory(self: *const SQLiteStorageDatabase) bool {
        return self.connection.is_in_memory;
    }

    fn selectItems(self: *SQLiteStorageDatabase, allocator: Allocator, keys: ?[]const u8) !common.StringMap {
        // Raw statements keep runtime-corruption failures out of the binding's
        // finalize logging, matching node-sqlite3's error reporting.
        const sql = if (keys != null) "SELECT key, value FROM ItemTable WHERE key IN (SELECT value FROM json_each(?))" else "SELECT * FROM ItemTable";
        const stmt = try self.prepareRaw(&self.connection, sql);
        defer stmt.finalize();
        if (keys) |json| {
            const result = sqlite.c.sqlite3_bind_text(stmt.stmt, 1, json.ptr, @intCast(json.len), null);
            if (result != sqlite.c.SQLITE_OK) return sqlite.errorFromResultCode(result);
        }

        var items = common.StringMap.init(allocator);
        errdefer common.freeStringMap(allocator, &items);

        while (true) {
            const result = sqlite.c.sqlite3_step(stmt.stmt);
            if (result == sqlite.c.SQLITE_DONE) break;
            if (result != sqlite.c.SQLITE_ROW) {
                self.handleSQLiteError("all() failed");
                return sqlite.errorFromResultCode(result);
            }
            const key_length: usize = @intCast(sqlite.c.sqlite3_column_bytes(stmt.stmt, 0));
            const value_length: usize = @intCast(sqlite.c.sqlite3_column_bytes(stmt.stmt, 1));
            const key_pointer = sqlite.c.sqlite3_column_text(stmt.stmt, 0);
            const value_pointer = sqlite.c.sqlite3_column_text(stmt.stmt, 1);
            const key = try allocator.dupe(u8, if (key_pointer) |pointer| pointer[0..key_length] else "");
            errdefer allocator.free(key);
            const value = try allocator.dupe(u8, if (value_pointer) |pointer| pointer[0..value_length] else "");
            errdefer allocator.free(value);
            try items.put(key, value);
        }

        if (self.logger.isTracing()) self.logger.traceFmt(self.allocator, "[storage {s}] getItems(): {d} rows", .{ self.name(), items.count() });
        return items;
    }

    fn prepareRaw(self: *SQLiteStorageDatabase, connection: *Connection, sql: []const u8) !RawStatement {
        const sql_z = try self.allocator.allocSentinel(u8, sql.len, 0);
        defer self.allocator.free(sql_z);
        @memcpy(sql_z, sql);
        var statement: ?*sqlite.c.sqlite3_stmt = null;
        const result = sqlite.c.sqlite3_prepare_v2(connection.db.db, sql_z, @intCast(sql.len), &statement, null);
        if (statement != null) {
            if (result != sqlite.c.SQLITE_OK) _ = sqlite.c.sqlite3_finalize(statement.?);
        }
        if (result != sqlite.c.SQLITE_OK or statement == null) {
            self.handleSQLiteError("prepare() failed");
            return sqlite.errorFromResultCode(result);
        }
        return .{ .stmt = statement.?, .db = connection.db.db };
    }

    fn interfaceUpdateItems(context: *anyopaque, request: common.IUpdateRequest) anyerror!void {
        const self: *SQLiteStorageDatabase = @ptrCast(@alignCast(context));
        return self.updateItems(request);
    }

    pub fn updateItems(self: *SQLiteStorageDatabase, request: common.IUpdateRequest) !void {
        return self.doUpdateItems(&self.connection, request);
    }

    fn doUpdateItems(self: *SQLiteStorageDatabase, connection: *Connection, request: common.IUpdateRequest) !void {
        if (self.logger.isTracing()) self.logger.traceFmt(self.allocator, "[storage {s}] updateItems()", .{self.name()});

        self.execRaw(&connection.db, "BEGIN TRANSACTION") catch |err| {
            self.handleSQLiteError("transaction() failed");
            return err;
        };
        var committed = false;
        defer if (!committed) self.execRaw(&connection.db, "ROLLBACK") catch {};

        try self.insertItems(connection, request.insert);
        try self.deleteItems(connection, request.delete);

        self.execRaw(&connection.db, "END TRANSACTION") catch |err| {
            self.handleSQLiteError("transaction() failed");
            return err;
        };
        committed = true;
    }

    fn insertItems(self: *SQLiteStorageDatabase, connection: *Connection, insert: ?*const common.StringMap) !void {
        const map = insert orelse return;
        if (map.count() == 0) return;

        // Split key/values into chunks of `max_host_parameters` so that the
        // INSERT runs with as many host parameters as possible. Upstream's
        // `> MAX` check admits one extra pair; this port caps at the documented
        // 256 host parameters, which is the same observable behavior.
        var values: std.ArrayList([]const u8) = .empty;
        defer values.deinit(self.allocator);
        var iterator = map.iterator();
        while (iterator.next()) |entry| {
            try values.append(self.allocator, entry.key_ptr.*);
            try values.append(self.allocator, entry.value_ptr.*);
        }

        var sql: std.ArrayList(u8) = .empty;
        defer sql.deinit(self.allocator);

        var start: usize = 0;
        while (start < values.items.len) {
            const chunk_len = @min(values.items.len - start, max_host_parameters);
            const pairs = chunk_len / 2;

            sql.clearRetainingCapacity();
            try sql.appendSlice(self.allocator, "INSERT INTO ItemTable VALUES ");
            for (0..pairs) |index| {
                if (index > 0) try sql.appendSlice(self.allocator, ",");
                try sql.appendSlice(self.allocator, "(?,?)");
            }
            try sql.appendSlice(self.allocator, " ON CONFLICT (key) DO UPDATE SET value = excluded.value WHERE value != excluded.value");

            try self.runStatement(connection, sql.items, values.items[start..][0..chunk_len]);
            start += chunk_len;
        }
    }

    fn deleteItems(self: *SQLiteStorageDatabase, connection: *Connection, delete: ?*const common.KeySet) !void {
        const set = delete orelse return;
        if (set.count() == 0) return;

        var keys: std.ArrayList([]const u8) = .empty;
        defer keys.deinit(self.allocator);
        var iterator = set.iterator();
        while (iterator.next()) |entry| try keys.append(self.allocator, entry.key_ptr.*);

        var sql: std.ArrayList(u8) = .empty;
        defer sql.deinit(self.allocator);

        var start: usize = 0;
        while (start < keys.items.len) {
            const chunk_len = @min(keys.items.len - start, max_host_parameters);

            sql.clearRetainingCapacity();
            try sql.appendSlice(self.allocator, "DELETE FROM ItemTable WHERE key IN (");
            for (0..chunk_len) |index| {
                if (index > 0) try sql.appendSlice(self.allocator, ",");
                try sql.appendSlice(self.allocator, "?");
            }
            try sql.appendSlice(self.allocator, ")");

            try self.runStatement(connection, sql.items, keys.items[start..][0..chunk_len]);
            start += chunk_len;
        }
    }

    fn runStatement(self: *SQLiteStorageDatabase, connection: *Connection, sql: []const u8, texts: []const []const u8) !void {
        const stmt = self.prepareRaw(connection, sql) catch |err| return err;
        defer stmt.finalize();
        for (texts, 0..) |text, index| {
            // The slice outlives the step call, so SQLITE_STATIC (null
            // destructor) is enough.
            _ = sqlite.c.sqlite3_bind_text(stmt.stmt, @intCast(index + 1), text.ptr, @intCast(text.len), null);
        }
        if (sqlite.c.sqlite3_step(stmt.stmt) != sqlite.c.SQLITE_DONE) {
            const code = sqlite.c.sqlite3_errcode(stmt.db);
            self.handleSQLiteError("prepare() failed");
            return sqlite.errorFromResultCode(code);
        }
    }

    fn interfaceOptimize(context: *anyopaque) anyerror!void {
        const self: *SQLiteStorageDatabase = @ptrCast(@alignCast(context));
        return self.optimize();
    }

    pub fn optimize(self: *SQLiteStorageDatabase) !void {
        if (self.logger.isTracing()) self.logger.traceFmt(self.allocator, "[storage {s}] vacuum()", .{self.name()});
        self.execRaw(&self.connection.db, "VACUUM") catch |err| {
            self.handleSQLiteError("exec() failed");
            return err;
        };
    }

    fn interfaceClose(context: *anyopaque, recovery: ?common.IStorageDatabase.Recovery) anyerror!void {
        const self: *SQLiteStorageDatabase = @ptrCast(@alignCast(context));
        return self.close(recovery);
    }

    pub fn close(self: *SQLiteStorageDatabase, recovery: ?common.IStorageDatabase.Recovery) !void {
        if (self.closed) return;
        if (self.logger.isTracing()) self.logger.traceFmt(self.allocator, "[storage {s}] close()", .{self.name()});
        const was_erroneous = self.connection.is_erroneous;
        const was_in_memory = self.connection.is_in_memory;
        self.connection.deinit(self.allocator);
        self.closed = true;

        // Return early if this storage was created only in-memory.
        if (std.mem.eql(u8, self.path, in_memory_path)) return;

        // A healthy file database keeps a backup for the next connect failure.
        if (!was_erroneous and !was_in_memory) {
            self.backup() catch |err| self.logger.errorFmt(self.allocator, "[storage {s}] backup(): {s}", .{ self.name(), @errorName(err) });
            return;
        }

        // Recovery: recreate the DB from the data the caller still has.
        if (recovery) |restore| {
            std.Io.Dir.cwd().deleteFile(self.io, self.path) catch |err| {
                self.logger.errorFmt(self.allocator, "[storage {s}] close(): cannot delete database: {s}", .{ self.name(), @errorName(err) });
                return error.DatabaseNotWritable;
            };
            var fresh = self.doConnect(self.path) catch |err| {
                self.logger.errorFmt(self.allocator, "[storage {s}] close(): cannot recreate database: {s}", .{ self.name(), @errorName(err) });
                return err;
            };
            defer fresh.deinit(self.allocator);

            var items = restore.run(restore.context, self.allocator) catch |err| {
                self.logger.errorFmt(self.allocator, "[storage {s}] close(): cannot read recovery data: {s}", .{ self.name(), @errorName(err) });
                return err;
            };
            defer common.freeStringMap(self.allocator, &items);
            try self.doUpdateItems(&fresh, .{ .insert = &items });
            // The recovered database is healthily closed by upstream, which
            // also refreshes the backup copy.
            self.backup() catch |err| self.logger.errorFmt(self.allocator, "[storage {s}] backup(): {s}", .{ self.name(), @errorName(err) });
            return;
        }

        // Upstream rejects here: the database had errors or the requested file
        // database could only be opened in memory and no recovery data exists.
        return error.DatabaseHasErrors;
    }

    fn backup(self: *SQLiteStorageDatabase) !void {
        const backup_path = try std.fmt.allocPrint(self.allocator, "{s}.backup", .{self.path});
        defer self.allocator.free(backup_path);
        try std.Io.Dir.cwd().copyFile(self.path, std.Io.Dir.cwd(), backup_path, self.io, .{});
    }

    pub fn checkIntegrity(self: *SQLiteStorageDatabase, full: bool) ![]u8 {
        const sql = if (full) "PRAGMA integrity_check" else "PRAGMA quick_check";
        const stmt = self.prepareRaw(&self.connection, sql) catch |err| return err;
        defer stmt.finalize();
        const result = sqlite.c.sqlite3_step(stmt.stmt);
        if (result != sqlite.c.SQLITE_ROW and result != sqlite.c.SQLITE_DONE) {
            self.handleSQLiteError("get() failed");
            return sqlite.errorFromResultCode(result);
        }
        const integrity: []u8 = if (result == sqlite.c.SQLITE_ROW) blk: {
            const length: usize = @intCast(sqlite.c.sqlite3_column_bytes(stmt.stmt, 0));
            const pointer = sqlite.c.sqlite3_column_text(stmt.stmt, 0);
            break :blk try self.allocator.dupe(u8, if (pointer) |value| value[0..length] else "");
        } else try self.allocator.dupe(u8, "");
        errdefer self.allocator.free(integrity);

        if (self.connection.is_erroneous) {
            const out = try std.fmt.allocPrint(self.allocator, "{s} (last error: {s})", .{ integrity, self.connection.last_error orelse "" });
            self.allocator.free(integrity);
            return out;
        }
        if (self.connection.is_in_memory) {
            const out = try std.fmt.allocPrint(self.allocator, "{s} (in-memory!)", .{integrity});
            self.allocator.free(integrity);
            return out;
        }
        return integrity;
    }

    fn connect(self: *SQLiteStorageDatabase, path: []const u8, retry_on_busy: bool) !Connection {
        self.logger.traceFmt(self.allocator, "[storage {s}] open({s}, retryOnBusy: {})", .{ self.name(), path, retry_on_busy });

        return self.doConnect(path) catch |err| {
            self.logger.errorFmt(self.allocator, "[storage {s}] open(): Unable to open DB due to {s}", .{ self.name(), @errorName(err) });

            // SQLITE_BUSY normally means another process still holds the DB
            // (for example a window reload). Wait once and retry.
            if (err == error.SQLiteBusy and retry_on_busy) {
                std.Io.sleep(self.io, .fromMilliseconds(busy_open_timeout_ms), .awake) catch {};
                return self.connect(path, false);
            }

            // Otherwise recover from the backup: move it into place and try
            // again. A failing backup leaves a newly created empty DB.
            std.Io.Dir.cwd().deleteFile(self.io, path) catch {};
            const backup_path = std.fmt.allocPrint(self.allocator, "{s}.backup", .{path}) catch return err;
            defer self.allocator.free(backup_path);
            std.Io.Dir.cwd().rename(backup_path, std.Io.Dir.cwd(), path, self.io) catch {};

            return self.doConnect(path) catch |backup_err| {
                self.logger.errorFmt(self.allocator, "[storage {s}] open(): Unable to use backup due to {s}", .{ self.name(), @errorName(backup_err) });
                // Last resort: an in-memory DB always works.
                return self.doConnect(in_memory_path);
            };
        };
    }

    fn doConnect(self: *SQLiteStorageDatabase, path: []const u8) !Connection {
        const path_z = try self.allocator.allocSentinel(u8, path.len, 0);
        defer self.allocator.free(path_z);
        @memcpy(path_z, path);

        var db = sqlite.Db.init(.{
            .mode = .{ .File = path_z },
            .open_flags = .{ .write = true, .create = true },
            .threading_mode = .Serialized,
        }) catch |err| return err;
        errdefer db.deinit();

        // Create the DB if needed and validate that it is not corrupt (open()
        // alone does not throw otherwise).
        // Native adaptation: probe user_version, ItemTable, and journal_mode
        // read-only first so already-initialized DBs skip startup write
        // transactions while still rejecting corrupt files.
        if (self.options.busy_timeout_ms) |timeout| {
            var timeout_buf: [64]u8 = undefined;
            const timeout_sql = try std.fmt.bufPrint(&timeout_buf, "PRAGMA busy_timeout={d};", .{timeout});
            self.execRaw(&db, timeout_sql) catch |err| {
                self.logger.errorFmt(self.allocator, "[storage {s}] open(): unable to initialize database: {s}", .{ self.name(), @errorName(err) });
                return err;
            };
        }

        const already_initialized = isSchemaInitialized(&db, self.options.use_wal) catch |err| {
            self.logger.errorFmt(self.allocator, "[storage {s}] open(): unable to initialize database: {s}", .{ self.name(), @errorName(err) });
            return err;
        };
        if (!already_initialized.schema_ready) {
            var pragmas: std.Io.Writer.Allocating = .init(self.allocator);
            defer pragmas.deinit();
            try pragmas.writer.writeAll("PRAGMA user_version = 1;");
            try pragmas.writer.writeAll("CREATE TABLE IF NOT EXISTS ItemTable (key TEXT UNIQUE ON CONFLICT REPLACE, value BLOB);");
            if (self.options.use_wal and !already_initialized.is_wal) try pragmas.writer.writeAll("PRAGMA journal_mode=WAL;");
            self.execRaw(&db, pragmas.written()) catch |err| {
                self.logger.errorFmt(self.allocator, "[storage {s}] open(): unable to initialize database: {s}", .{ self.name(), @errorName(err) });
                return err;
            };
        } else if (self.options.use_wal and !already_initialized.is_wal) {
            self.execRaw(&db, "PRAGMA journal_mode=WAL;") catch |err| {
                self.logger.errorFmt(self.allocator, "[storage {s}] open(): unable to initialize database: {s}", .{ self.name(), @errorName(err) });
                return err;
            };
        }

        return .{ .db = db, .is_in_memory = std.mem.eql(u8, path, in_memory_path) };
    }

    const InitProbe = struct {
        schema_ready: bool,
        is_wal: bool,
    };

    fn isSchemaInitialized(db: *sqlite.Db, check_wal: bool) !InitProbe {
        const user_version = try querySingleInt(db, "PRAGMA user_version;");
        if (user_version != 1) return .{ .schema_ready = false, .is_wal = false };
        const has_table = (try querySingleInt(db, "SELECT 1 FROM sqlite_master WHERE type='table' AND name='ItemTable';")) == 1;
        if (!has_table) return .{ .schema_ready = false, .is_wal = false };
        if (!check_wal) return .{ .schema_ready = true, .is_wal = false };
        var mode_buf: [32]u8 = undefined;
        const mode = try querySingleText(db, "PRAGMA journal_mode;", &mode_buf);
        return .{ .schema_ready = true, .is_wal = std.ascii.eqlIgnoreCase(mode, "wal") };
    }

    fn querySingleInt(db: *sqlite.Db, sql: [:0]const u8) !i32 {
        var statement: ?*sqlite.c.sqlite3_stmt = null;
        const prep = sqlite.c.sqlite3_prepare_v2(db.db, sql.ptr, @intCast(sql.len), &statement, null);
        if (statement != null and prep != sqlite.c.SQLITE_OK) _ = sqlite.c.sqlite3_finalize(statement.?);
        if (prep != sqlite.c.SQLITE_OK or statement == null) return sqlite.errorFromResultCode(prep);
        defer _ = sqlite.c.sqlite3_finalize(statement.?);
        const step = sqlite.c.sqlite3_step(statement.?);
        if (step == sqlite.c.SQLITE_DONE) return 0;
        if (step != sqlite.c.SQLITE_ROW) return sqlite.errorFromResultCode(step);
        return sqlite.c.sqlite3_column_int(statement.?, 0);
    }

    fn querySingleText(db: *sqlite.Db, sql: [:0]const u8, buffer: []u8) ![]const u8 {
        var statement: ?*sqlite.c.sqlite3_stmt = null;
        const prep = sqlite.c.sqlite3_prepare_v2(db.db, sql.ptr, @intCast(sql.len), &statement, null);
        if (statement != null and prep != sqlite.c.SQLITE_OK) _ = sqlite.c.sqlite3_finalize(statement.?);
        if (prep != sqlite.c.SQLITE_OK or statement == null) return sqlite.errorFromResultCode(prep);
        defer _ = sqlite.c.sqlite3_finalize(statement.?);
        const step = sqlite.c.sqlite3_step(statement.?);
        if (step == sqlite.c.SQLITE_DONE) return "";
        if (step != sqlite.c.SQLITE_ROW) return sqlite.errorFromResultCode(step);
        const len: usize = @intCast(sqlite.c.sqlite3_column_bytes(statement.?, 0));
        const ptr = sqlite.c.sqlite3_column_text(statement.?, 0) orelse return "";
        const copied = @min(len, buffer.len);
        @memcpy(buffer[0..copied], ptr[0..copied]);
        return buffer[0..copied];
    }

    /// Raw `sqlite3_exec`, matching the node binding's `exec()`: multiple
    /// statements, no prepare/finalize logging from the Zig wrapper.
    fn execRaw(self: *SQLiteStorageDatabase, db: *sqlite.Db, sql: []const u8) !void {
        const sql_z = try self.allocator.allocSentinel(u8, sql.len, 0);
        defer self.allocator.free(sql_z);
        @memcpy(sql_z, sql);
        var error_message: [*c]u8 = null;
        const result = sqlite.c.sqlite3_exec(db.db, sql_z, null, null, &error_message);
        if (error_message != null) sqlite.c.sqlite3_free(error_message);
        if (result != sqlite.c.SQLITE_OK) return sqlite.errorFromResultCode(result);
    }

    fn handleSQLiteError(self: *SQLiteStorageDatabase, message: []const u8) void {
        const connection = &self.connection;
        connection.is_erroneous = true;
        if (connection.last_error) |old| self.allocator.free(old);
        connection.last_error = self.allocator.dupe(u8, message) catch null;
        self.logger.errorFmt(self.allocator, "[storage {s}] {s}", .{ self.name(), message });
    }

    fn name(self: *const SQLiteStorageDatabase) []const u8 {
        return std.fs.path.basename(self.path);
    }
};

const Logger = struct {
    options: ?LoggingOptions,

    fn init(options: ?LoggingOptions) Logger {
        return .{ .options = options };
    }

    fn isTracing(self: Logger) bool {
        const options = self.options orelse return false;
        return options.log_trace != null;
    }

    fn traceFmt(self: Logger, allocator: Allocator, comptime format: []const u8, args: anytype) void {
        const options = self.options orelse return;
        const log = options.log_trace orelse return;
        const message = std.fmt.allocPrint(allocator, format, args) catch return;
        defer allocator.free(message);
        log(options.context, message);
    }

    fn errorFmt(self: Logger, allocator: Allocator, comptime format: []const u8, args: anytype) void {
        const options = self.options orelse return;
        const log = options.log_error orelse return;
        const message = std.fmt.allocPrint(allocator, format, args) catch return;
        defer allocator.free(message);
        log(options.context, message);
    }
};
