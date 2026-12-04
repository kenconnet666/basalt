//! PostgreSQL 执行器：在 pg.zig（karlseguin/pg.zig，MIT，纯 Zig 的协议实现和连接池）上实现 basalt 的执行器接口。
//! 用户 2026-12-03 定：用 pg.zig，当依赖用（build.zig.zon 锁定版本）。
//!
//! 执行器接口（前端只依赖这些，换驱动不影响上层）：
//! - `pub const dialect: sql.Dialect`
//! - `query(arena, sql, params) ![]const []const Value`：结果行，字符串复制进 arena（驱动的接收缓冲可以复用）
//! - `exec(arena, sql, params) !u64`：影响的行数
//! - 可选：`pub const transactional = true`（事务，forUpdate() 要求）；`with(ctx)` / `without(filter)` 返回 `orm.Scoped`（带上下文的执行器）
//!
//! 参数在运行期逐个绑定（可选条件会跳过参数，个数编译期不固定），结果按列的类型（oid）解码成 Value。

const std = @import("std");
const pg = @import("pg");
const orm = @import("orm.zig");
const sql = @import("sql.zig");

const Allocator = std.mem.Allocator;
const Value = orm.Value;

/// PG 报的错按 SQLSTATE 分出常用的几种，上层按名字处理（HTTP 把 UniqueViolation、ForeignKeyViolation 回成 409）；其余是 error.PG。
/// 原因的细节（约束名、消息）在事务的 `tx.last_error` 里；连接池上直接执行的语句没地方放（执行器是并发共用的），要细节就放进事务。
pub const ServerError = error{ PG, UniqueViolation, ForeignKeyViolation, NotNullViolation, CheckViolation, SerializationFailure, DeadlockDetected, QueryCanceled, ReadOnlyTransaction };

const sqlstates = [_]struct { []const u8, ServerError }{
    .{ "23505", error.UniqueViolation },
    .{ "23503", error.ForeignKeyViolation },
    .{ "23502", error.NotNullViolation },
    .{ "23514", error.CheckViolation },
    .{ "40001", error.SerializationFailure },
    .{ "40P01", error.DeadlockDetected },
    .{ "57014", error.QueryCanceled },
    .{ "25006", error.ReadOnlyTransaction },
};

fn classify(code: []const u8) ServerError {
    for (sqlstates) |s| if (std.mem.eql(u8, s[0], code)) return s[1];
    return error.PG;
}

/// 这个错误是不是 PG 报的（事务里出了这种错只能回滚）
fn isServerError(err: anyerror) bool {
    if (err == error.PG) return true;
    for (sqlstates) |s| if (err == s[1]) return true;
    return false;
}

/// PG 的错误：code 是 SQLSTATE（如唯一约束冲突 23505）
pub const PgError = struct { code: []const u8, message: []const u8, detail: ?[]const u8, constraint: ?[]const u8 };

/// 连接池上的执行器。可以被多个请求同时用：除了连接池没有可变的状态。
pub const Db = struct {
    pool: *pg.Pool,

    pub const dialect: sql.Dialect = .postgres;

    pub const Opts = pg.Pool.Opts;

    pub fn init(io: std.Io, gpa: Allocator, opts: Opts) !Db {
        return .{ .pool = try pg.Pool.init(io, gpa, opts) };
    }

    /// 连接串 `postgres://用户:密码@主机:端口/库`；其余设置（池大小、启动参数）在 opts 里
    pub fn initUri(io: std.Io, gpa: Allocator, uri: []const u8, opts: Opts) !Db {
        return .{ .pool = try pg.Pool.initUri(io, gpa, try std.Uri.parse(uri), opts) };
    }

    pub fn deinit(db: *Db) void {
        db.pool.deinit();
    }

    pub fn query(db: *Db, arena: Allocator, text: []const u8, params: []const Value) ![]const []const Value {
        const conn = try db.pool.acquire();
        defer conn.release();
        return queryOn(conn, arena, text, params, null);
    }

    pub fn exec(db: *Db, arena: Allocator, text: []const u8, params: []const Value) !u64 {
        const conn = try db.pool.acquire();
        defer conn.release();
        return execOn(conn, arena, text, params, null);
    }

    /// 带上下文的执行器：租户条件、`orm.ctx(.f)` 填的列从这里取值（`db.with(.{ .tenant_id = t, .user_id = u })`）
    pub fn with(db: *Db, ctx: anytype) orm.Scoped(*Db, @TypeOf(ctx), .{}) {
        return .{ .inner = db, .ctx = ctx };
    }

    /// 关掉一个过滤条件的执行器（后台任务、管理端不按租户过滤：`db.without(.tenant)`）
    pub fn without(db: *Db, comptime f: orm.Filter) orm.Scoped(*Db, struct {}, (orm.Filters{}).off(f)) {
        return .{ .inner = db, .ctx = .{} };
    }

    /// 开一个事务：从池里拿一个连接一直用到提交或回滚。
    /// `var tx = try db.begin(); defer tx.end(); …; try tx.commit();`，tx 也是执行器，查询和写入的写法不变。
    pub fn begin(db: *Db) !Tx {
        const conn = try db.pool.acquire();
        errdefer conn.release();
        try conn.begin();
        return .{ .db = db, .conn = conn };
    }

    /// 带选项的事务：只读（写入是 error.ReadOnlyTransaction）、隔离级别
    pub fn beginOpts(db: *Db, opts: TxOpts) !Tx {
        const conn = try db.pool.acquire();
        errdefer conn.release();
        var buf: [96]u8 = undefined;
        _ = try conn.exec(try opts.beginSql(&buf), .{});
        return .{ .db = db, .conn = conn };
    }

    /// 发通知（pg_notify）：在事务里发的要等提交以后才到听的人那里
    pub fn notify(db: *Db, arena: Allocator, channel: []const u8, payload: []const u8) !void {
        _ = try db.query(arena, "SELECT pg_notify($1, $2)", &.{ .{ .text = channel }, .{ .text = payload } });
    }

    /// 听一个频道：另开一条连接（不占连接池），`next()` 等到下一条通知；别的线程调 `stop()` 让它返回 null
    pub fn listen(db: *Db, channel: []const u8) !Listener {
        var l: Listener = .{ .inner = try db.pool.newListener() };
        errdefer l.inner.deinit();
        try l.inner.listen(channel, .{});
        return l;
    }

    /// 每条语句的超时（毫秒）：用 PG 的 statement_timeout，到点服务器自己停掉语句，返回 error.Timeout。
    /// 整个连接池的默认值写在启动参数里（`startup_parameters` 的 statement_timeout）
    pub fn withTimeout(db: *Db, ms: u32) Limited(*Db) {
        return (Limited(*Db){ .inner = db }).withTimeout(ms);
    }

    /// 可以取消的执行器：另一个线程调 `token.cancel()` 时，正在跑的语句在服务器上被停掉，之后的语句不再发，都是 error.Canceled
    pub fn withCancel(db: *Db, token: *Cancel) Limited(*Db) {
        return (Limited(*Db){ .inner = db }).withCancel(token);
    }
};

/// 事务的选项
pub const TxOpts = struct {
    read_only: bool = false,
    isolation: ?enum { read_committed, repeatable_read, serializable } = null,

    fn beginSql(o: TxOpts, buf: []u8) ![]const u8 {
        const iso = if (o.isolation) |i| switch (i) {
            .read_committed => " ISOLATION LEVEL READ COMMITTED",
            .repeatable_read => " ISOLATION LEVEL REPEATABLE READ",
            .serializable => " ISOLATION LEVEL SERIALIZABLE",
        } else "";
        return std.mem.print(buf, "BEGIN{s}{s}", .{ iso, if (o.read_only) " READ ONLY" else "" });
    }
};

/// 取消的令牌：`var token: Cancel = .init(&db);`，执行器 `db.withCancel(&token)`，别的线程 `token.cancel()`。
/// 正在跑的语句用 pg_cancel_backend 在服务器上停掉（pg.zig 不留 BackendKeyData，发不了协议里的 CancelRequest，
/// 所以每条语句前先取一下这条连接的 pid）；之后的语句不再发。一个令牌只管一条正在跑的语句（一个请求一个）
pub const Cancel = struct {
    db: *Db,
    canceled: std.atomic.Value(bool) = .init(false),
    /// 正在跑的语句所在连接的 pid（0 是没有）
    pid: std.atomic.Value(i64) = .init(0),

    pub fn init(db: *Db) Cancel {
        return .{ .db = db };
    }

    pub fn isCanceled(c: *const Cancel) bool {
        return c.canceled.load(.acquire);
    }

    /// 取消：可以在别的线程调，重复调也行
    pub fn cancel(c: *Cancel) void {
        c.canceled.store(true, .release);
        const pid = c.pid.load(.acquire);
        if (pid == 0) return;
        const conn = c.db.pool.acquire() catch return;
        defer conn.release();
        _ = conn.exec("SELECT pg_cancel_backend($1::int)", .{pid}) catch {};
    }
};

/// 带超时 / 可取消的执行器（Db.withTimeout / withCancel，事务上同样有）：两个都给时谁先到算谁。
/// Inner 是 `*Db`、`*Tx`，或 begin() 得到的事务本身（方法收指针）；开的事务、保存点继承超时和令牌
pub fn Limited(comptime Inner: type) type {
    return struct {
        inner: Inner,
        timeout_ms: u32 = 0,
        token: ?*Cancel = null,

        const Self = @This();
        const by_ptr = @typeInfo(Inner) == .pointer;
        const Base = if (by_ptr) @typeInfo(Inner).pointer.child else Inner;
        const Recv = if (by_ptr) Self else *Self;
        const is_tx = Base == Tx;

        pub const dialect = Db.dialect;
        pub const transactional = is_tx;

        pub fn withTimeout(self: Self, ms: u32) Self {
            var out = self;
            out.timeout_ms = ms;
            return out;
        }

        pub fn withCancel(self: Self, token: *Cancel) Self {
            var out = self;
            out.token = token;
            return out;
        }

        /// 带上下文（租户等）：执行器本身按值包进去；事务上的先 with 再 withTimeout
        pub fn with(self: Self, ctx: anytype) orm.Scoped(Self, @TypeOf(ctx), .{}) {
            if (!by_ptr) @compileError("call with(...) on the transaction first, then withTimeout / withCancel");
            return .{ .inner = self, .ctx = ctx };
        }

        pub fn query(self: Recv, arena: Allocator, text: []const u8, params: []const Value) ![]const []const Value {
            return self.run([]const []const Value, arena, text, params);
        }

        pub fn exec(self: Recv, arena: Allocator, text: []const u8, params: []const Value) !u64 {
            return self.run(u64, arena, text, params);
        }

        fn txPtr(self: Recv) *Tx {
            return if (by_ptr) self.inner else &self.inner;
        }

        fn run(self: Recv, comptime R: type, arena: Allocator, text: []const u8, params: []const Value) !R {
            if (self.token) |t| if (t.isCanceled()) return error.Canceled;
            if (is_tx) {
                const tx = self.txPtr();
                try tx.usable();
                return runOn(R, tx.conn, true, self.timeout_ms, self.token, arena, text, params, &tx.last_error) catch |err| return tx.failed(err);
            }
            const conn = try self.inner.pool.acquire();
            defer conn.release();
            return runOn(R, conn, false, self.timeout_ms, self.token, arena, text, params, null);
        }

        /// 事务 / 保存点：超时和令牌跟着走
        pub fn begin(self: Recv) !Limited(Tx) {
            if (self.token) |t| if (t.isCanceled()) return error.Canceled;
            const tx = if (is_tx) try self.txPtr().begin() else try self.inner.begin();
            return .{ .inner = tx, .timeout_ms = self.timeout_ms, .token = self.token };
        }

        pub fn commit(self: Recv) !void {
            return self.txPtr().commit();
        }

        pub fn rollback(self: Recv) !void {
            return self.txPtr().rollback();
        }

        pub fn end(self: Recv) void {
            self.txPtr().end();
        }
    };
}

/// 带超时 / 令牌在一条连接上执行：超时是 statement_timeout（事务里 SET LOCAL，不在事务里用完 RESET），
/// 令牌记下这条连接的 pid；服务器停掉的语句（57014）按原因返回 error.Canceled / error.Timeout
fn runOn(comptime R: type, conn: *pg.Conn, in_tx: bool, timeout_ms: u32, token: ?*Cancel, arena: Allocator, text: []const u8, params: []const Value, slot: ?*?PgError) !R {
    if (timeout_ms > 0) {
        var buf: [64]u8 = undefined;
        _ = try check(conn, arena, slot, conn.exec(try std.mem.print(&buf, "SET {s}statement_timeout = {d}", .{ if (in_tx) "LOCAL " else "", timeout_ms }), .{}));
    }
    defer if (timeout_ms > 0 and !in_tx) {
        _ = conn.exec("RESET statement_timeout", .{}) catch {};
    };
    if (token) |t| {
        const row = (try check(conn, arena, slot, conn.row("SELECT pg_backend_pid()::bigint", .{}))) orelse return error.PG;
        var r = row;
        defer r.deinit() catch {};
        t.pid.store(try r.get(i64, 0), .release);
    }
    defer if (token) |t| t.pid.store(0, .release);
    // 取到 pid 以后再看一遍：刚才那一下里取消了的就不发了
    if (token) |t| if (t.isCanceled()) return error.Canceled;
    const out = (if (R == u64) execOn(conn, arena, text, params, slot) else queryOn(conn, arena, text, params, slot)) catch |err| {
        if (err == error.QueryCanceled) {
            if (token) |t| if (t.isCanceled()) return error.Canceled;
            if (timeout_ms > 0) return error.Timeout;
        }
        return err;
    };
    return out;
}

/// LISTEN 的连接（Db.listen）
pub const Listener = struct {
    inner: pg.Listener,

    pub const Notification = struct { channel: []const u8, payload: []const u8 };

    /// 下一条通知（文字在连接的接收缓冲里，下次调用前有效）；stop() 之后或出错时是 null
    pub fn next(l: *Listener) ?Notification {
        const n = l.inner.next() orelse return null;
        return .{ .channel = n.channel, .payload = n.payload };
    }

    /// 让等着的 next() 返回 null（可以在别的线程调）
    pub fn stop(l: *Listener) void {
        l.inner.stop() catch {};
    }

    pub fn deinit(l: *Listener) void {
        l.inner.deinit();
    }
};

// 一个连接上的执行（Db 用池里临时拿的连接，Tx 用自己的连接）。slot：PG 报错时把细节写到哪（null 是不记）。

fn queryOn(conn: *pg.Conn, arena: Allocator, text: []const u8, params: []const Value, slot: ?*?PgError) ![]const []const Value {
    const result = try start(conn, arena, text, params, slot);
    defer result.deinit();
    var rows: std.ArrayList([]const Value) = .empty;
    while (try check(conn, arena, slot, result.next())) |row| {
        const out = try arena.alloc(Value, row.values.len);
        for (out, row.values, row.oids) |*o, v, oid| o.* = if (v.is_null) .null else try decode(arena, oid, v.data);
        try rows.append(arena, out);
    }
    return rows.items;
}

fn execOn(conn: *pg.Conn, arena: Allocator, text: []const u8, params: []const Value, slot: ?*?PgError) !u64 {
    const result = try start(conn, arena, text, params, slot);
    result.deinit();
    // 同 pg.zig 的 Conn.execOpts：读到 CommandComplete，从它的标签（如 "UPDATE 3"）取影响的行数。
    // pg.zig 的 exec 只收编译期的参数元组，这里的参数是运行期的，只好照着它写；升级 pg.zig 时实库测试会发现变化。
    var affected: u64 = 0;
    while (true) {
        const msg = conn.read() catch |err| {
            if (err == error.PG) {
                const mapped = serverError(conn, arena, slot);
                try conn.recoverFromError();
                return mapped;
            }
            return err;
        };
        switch (msg.type) {
            'C' => affected = rowsAffected(msg.data),
            'D' => {},
            'Z' => return affected,
            else => return conn.unexpectedDBMessage(),
        }
    }
}

/// 解析、绑定参数、执行。返回的 Result 由调用方 deinit；出错时这里收拾好语句
fn start(conn: *pg.Conn, arena: Allocator, text: []const u8, params: []const Value, slot: ?*?PgError) !*pg.Result {
    var stmt = try check(conn, arena, slot, conn.prepare(text));
    {
        errdefer stmt.deinit();
        if (params.len != stmt.param_count) return error.WrongNumberOfParameters;
        for (params) |v| try bind(&stmt, arena, v);
    }
    return check(conn, arena, slot, stmt.execute()) catch |err| {
        stmt.deinit();
        return err;
    };
}

fn Checked(comptime R: type) type {
    const info = @typeInfo(R).error_union;
    return (info.error_set || ServerError)!info.payload;
}

/// error.PG 换成按 SQLSTATE 分的错误，细节写进 slot
fn check(conn: *pg.Conn, arena: Allocator, slot: ?*?PgError, r: anytype) Checked(@TypeOf(r)) {
    return r catch |err| {
        if (err == error.PG) return serverError(conn, arena, slot);
        return err;
    };
}

fn serverError(conn: *pg.Conn, arena: Allocator, slot: ?*?PgError) ServerError {
    const e = conn.err orelse return error.PG;
    // 复制进 arena 失败（内存不够）时只丢掉细节，错误照样返回给调用方
    if (slot) |s| s.* = copyError(arena, e) catch null;
    return classify(e.code);
}

fn copyError(arena: Allocator, e: pg.Error) !PgError {
    return .{
        .code = try arena.dupe(u8, e.code),
        .message = try arena.dupe(u8, e.message),
        .detail = if (e.detail) |d| try arena.dupe(u8, d) else null,
        .constraint = if (e.constraint) |c| try arena.dupe(u8, c) else null,
    };
}

/// 事务（也是执行器）。level 0 是最外层的事务，n 是第 n 层保存点（`tx.begin()`）。
/// 没有闭包，用 defer：`end()` 在没提交时回滚，所以 commit 失败也会被它回滚。
/// 一条语句失败后 PG 把整个事务标成失败，之后的语句都会被拒绝（error.TransactionAborted），只能回滚；
/// 失败发生在保存点里时，回滚这个保存点以后外层照样能用。
pub const Tx = struct {
    db: *Db,
    conn: *pg.Conn,
    level: u16 = 0,
    parent: ?*Tx = null,
    state: enum { open, committed, rolled_back } = .open,
    /// 里层保存点还没结束时外层不能用（不然语句会落在里层的保存点里）
    child_open: bool = false,
    /// 这一层里有语句失败了
    aborted: bool = false,
    /// 这一层里最近一次 PG 报的错（约束名、消息），文字在那次调用给的 arena 里。事务只有一个使用者，放这里不会被别的请求覆盖
    last_error: ?PgError = null,

    pub const dialect = Db.dialect;
    pub const transactional = true;

    /// 同 Db.with
    pub fn with(tx: *Tx, ctx: anytype) orm.Scoped(*Tx, @TypeOf(ctx), .{}) {
        return .{ .inner = tx, .ctx = ctx };
    }

    pub fn without(tx: *Tx, comptime f: orm.Filter) orm.Scoped(*Tx, struct {}, (orm.Filters{}).off(f)) {
        return .{ .inner = tx, .ctx = .{} };
    }

    pub fn query(tx: *Tx, arena: Allocator, text: []const u8, params: []const Value) ![]const []const Value {
        try tx.usable();
        return queryOn(tx.conn, arena, text, params, &tx.last_error) catch |err| return tx.failed(err);
    }

    pub fn exec(tx: *Tx, arena: Allocator, text: []const u8, params: []const Value) !u64 {
        try tx.usable();
        return execOn(tx.conn, arena, text, params, &tx.last_error) catch |err| return tx.failed(err);
    }

    /// 按名字的事务级咨询锁（pg_advisory_xact_lock）：同名的只有一个事务拿得到，事务结束时放掉。
    /// wait = false 时不等，拿不到返回 false。只在事务里有：Db 上没有这个方法
    pub fn advisoryLock(tx: *Tx, arena: Allocator, name: []const u8, opts: struct { wait: bool = true }) !bool {
        const text = if (opts.wait) "SELECT true FROM (SELECT pg_advisory_xact_lock(hashtextextended($1, 0))) AS l" else "SELECT pg_try_advisory_xact_lock(hashtextextended($1, 0))";
        const rows = try tx.query(arena, text, &.{.{ .text = name }});
        return rows[0][0] == .boolean and rows[0][0].boolean;
    }

    /// 同 Db.notify：提交以后听的人才收得到
    pub fn notify(tx: *Tx, arena: Allocator, channel: []const u8, payload: []const u8) !void {
        _ = try tx.query(arena, "SELECT pg_notify($1, $2)", &.{ .{ .text = channel }, .{ .text = payload } });
    }

    /// 同 Db.withTimeout
    pub fn withTimeout(tx: *Tx, ms: u32) Limited(*Tx) {
        return (Limited(*Tx){ .inner = tx }).withTimeout(ms);
    }

    /// 同 Db.withCancel
    pub fn withCancel(tx: *Tx, token: *Cancel) Limited(*Tx) {
        return (Limited(*Tx){ .inner = tx }).withCancel(token);
    }

    /// 保存点：用法和外层一样（`var sp = try tx.begin(); defer sp.end(); …; try sp.commit();`），里层回滚不影响外层。
    pub fn begin(tx: *Tx) !Tx {
        try tx.usable();
        var buf: [32]u8 = undefined;
        _ = tx.conn.exec(try savepoint(&buf, "SAVEPOINT ", tx.level + 1), .{}) catch |err| return tx.failed(err);
        tx.child_open = true;
        return .{ .db = tx.db, .conn = tx.conn, .level = tx.level + 1, .parent = tx };
    }

    /// 提交（保存点是 RELEASE）。失败时事务还开着，由 defer 里的 end() 回滚
    pub fn commit(tx: *Tx) !void {
        try tx.usable();
        if (tx.level == 0) {
            tx.conn.commit() catch |err| return tx.failed(err);
        } else {
            var buf: [32]u8 = undefined;
            _ = tx.conn.exec(try savepoint(&buf, "RELEASE SAVEPOINT ", tx.level), .{}) catch |err| return tx.failed(err);
        }
        tx.close(.committed);
    }

    /// 回滚（保存点是 ROLLBACK TO + RELEASE）。一般不用直接调，end() 会做
    pub fn rollback(tx: *Tx) !void {
        if (tx.state != .open) return error.TransactionClosed;
        if (tx.child_open) return error.SavepointOpen;
        // 不管成不成都算结束：回滚失败时连接不是空闲状态，还给连接池时会被关掉，不会带着半个事务回到池里
        defer tx.close(.rolled_back);
        if (tx.level == 0) return tx.conn.rollback();
        var buf: [40]u8 = undefined;
        try tx.conn.execIgnoringState(try savepoint(&buf, "ROLLBACK TO SAVEPOINT ", tx.level));
        try tx.conn.execIgnoringState(try savepoint(&buf, "RELEASE SAVEPOINT ", tx.level));
    }

    /// 没提交就回滚；放在 defer 里。回滚本身失败时只能丢掉这个连接（见 rollback）
    pub fn end(tx: *Tx) void {
        if (tx.state != .open) return;
        tx.rollback() catch {};
    }

    fn usable(tx: *const Tx) !void {
        if (tx.state != .open) return error.TransactionClosed;
        if (tx.child_open) return error.SavepointOpen;
        if (tx.aborted) return error.TransactionAborted;
    }

    /// 语句失败：PG 报错时这一层就只能回滚了
    fn failed(tx: *Tx, err: anytype) @TypeOf(err) {
        if (isServerError(err)) tx.aborted = true;
        return err;
    }

    fn close(tx: *Tx, state: @FieldType(Tx, "state")) void {
        tx.state = state;
        if (tx.parent) |p| {
            p.child_open = false;
        } else {
            tx.conn.release();
        }
    }

    fn savepoint(buf: []u8, comptime verb: []const u8, level: u16) ![]const u8 {
        return std.mem.print(buf, verb ++ "basalt_sp{d}", .{level});
    }
};

/// 绑定一个参数。一组值（`= ANY($1)`）按 PG 推出的参数类型选元素的宽度，空的也要有对的数组类型。
fn bind(stmt: *pg.Stmt, arena: Allocator, v: Value) !void {
    switch (v) {
        .null => try stmt.bind(null),
        // 整数绑到浮点参数上（POWER(x, 2) 这类，PG 把参数推成 double）：pg.zig 不自己转
        .int => |x| switch (stmt.param_oids[stmt.param_index]) {
            700, 701 => try stmt.bind(@as(f64, @floatFromInt(x))),
            else => try stmt.bind(x),
        },
        .float => |x| try stmt.bind(x),
        .text => |x| try stmt.bind(x),
        .boolean => |x| try stmt.bind(x),
        .list => |items| switch (stmt.param_oids[stmt.param_index]) {
            1005 => try stmt.bind(try listOf(i16, arena, items)),
            1007 => try stmt.bind(try listOf(i32, arena, items)),
            1016 => try stmt.bind(try listOf(i64, arena, items)),
            // text[]、varchar[]；批量写入的文字数组可以有 NULL 元素
            1009, 1015 => if (hasNull(items)) try stmt.bind(try nullableText(arena, items)) else try stmt.bind(try listOf([]const u8, arena, items)),
            else => return error.BindWrongType,
        },
    }
}

fn hasNull(items: []const Value) bool {
    for (items) |x| if (x == .null) return true;
    return false;
}

fn nullableText(arena: Allocator, items: []const Value) ![]const ?[]const u8 {
    const out = try arena.alloc(?[]const u8, items.len);
    for (out, items) |*o, item| o.* = switch (item) {
        .null => null,
        .text => |s| s,
        else => return error.BindWrongType,
    };
    return out;
}

fn listOf(comptime T: type, arena: Allocator, items: []const Value) ![]const T {
    const out = try arena.alloc(T, items.len);
    for (out, items) |*o, item| o.* = switch (T) {
        []const u8 => if (item == .text) item.text else return error.BindWrongType,
        else => if (item == .int) std.math.cast(T, item.int) orelse return error.IntWontFit else return error.BindWrongType,
    };
    return out;
}

/// 一列的值 → Value（按 PG 的类型 oid）。文字复制进 arena。
fn decode(arena: Allocator, oid: i32, data: []const u8) anyerror!Value {
    const t = pg.types;
    return switch (oid) {
        16 => .{ .boolean = t.Bool.decodeKnown(data) },
        21 => .{ .int = t.Int16.decodeKnown(data) },
        23 => .{ .int = t.Int32.decodeKnown(data) },
        20 => .{ .int = t.Int64.decodeKnown(data) },
        700 => .{ .float = t.Float32.decodeKnown(data) },
        701 => .{ .float = t.Float64.decodeKnown(data) },
        // numeric：精确的十进制文字（orm.Decimal 解析；f64 / 整数的结果字段也接受文字，如 AVG、SUM(bigint)）
        1700 => blk: {
            const n = t.Numeric.decodeKnown(data);
            const buf = try arena.alloc(u8, n.estimatedStringLen());
            break :blk .{ .text = try n.toString(buf) };
        },
        // timestamptz / timestamp：1970 起的微秒数（orm.DateTime）
        1184, 1114 => .{ .int = t.Timestamp.decodeKnown(data) },
        // date：2000-01-01 起的天数 → 1970 起的天数（orm.Date）
        1082 => .{ .int = @as(i64, std.mem.readInt(i32, data[0..4], .big)) + 10957 },
        // jsonb 的二进制格式是版本号加文字，json 就是文字
        3802 => .{ .text = try arena.dupe(u8, t.JSONB.decodeKnown(data)) },
        // text、varchar、bpchar、name、json：文字格式，就是原样的字节
        25, 1043, 1042, 19, 114 => .{ .text = try arena.dupe(u8, data) },
        // bytea：原样的字节（orm.Bytes）
        17 => .{ .text = try arena.dupe(u8, data) },
        // time：0 点起的微秒数（orm.Time）
        1083 => .{ .int = std.mem.readInt(i64, data[0..8], .big) },
        // uuid：16 个字节 → 小写的标准写法（orm.Uuid，字符串字段也读得懂）
        2950 => .{ .text = try arena.print("{f}", .{orm.Uuid{ .bytes = data[0..16].* }}) },
        // 一维数组（bool、int2/4/8、text、varchar、bpchar、float4/8、numeric、date、timestamp(tz)、time、uuid、jsonb）：一组值
        1000, 1005, 1007, 1016, 1009, 1015, 1014, 1021, 1022, 1231, 1182, 1115, 1185, 1183, 2951, 3807 => try decodeArray(arena, data),
        // interval：按 PG 的文字写法（`1 mon 2 days 03:04:05`）
        1186 => .{ .text = try intervalText(arena, data) },
        // 别的类型（自己建的枚举、citext … oid 不固定）：它们的二进制格式就是文字
        else => .{ .text = try arena.dupe(u8, data) },
    };
}

/// interval 的二进制：微秒（i64）、天、月 → PG 默认的输出写法
fn intervalText(arena: Allocator, data: []const u8) ![]const u8 {
    if (data.len < 16) return error.InvalidInterval;
    const us = std.mem.readInt(i64, data[0..8], .big);
    const days = std.mem.readInt(i32, data[8..12], .big);
    const months = std.mem.readInt(i32, data[12..16], .big);
    var out: std.ArrayList(u8) = .empty;
    const years = @divTrunc(months, 12);
    const mons = @rem(months, 12);
    if (years != 0) try out.print(arena, "{d} year{s} ", .{ years, if (years == 1 or years == -1) "" else "s" });
    if (mons != 0) try out.print(arena, "{d} mon{s} ", .{ mons, if (mons == 1 or mons == -1) "" else "s" });
    if (days != 0) try out.print(arena, "{d} day{s} ", .{ days, if (days == 1 or days == -1) "" else "s" });
    if (us != 0 or out.items.len == 0) {
        const neg = us < 0;
        const a: u64 = @abs(us);
        const secs = a / std.time.us_per_s;
        try out.print(arena, "{s}{d:0>2}:{d:0>2}:{d:0>2}", .{ if (neg) "-" else "", secs / 3600, secs / 60 % 60, secs % 60 });
        if (a % std.time.us_per_s != 0) try out.print(arena, ".{d:0>6}", .{a % std.time.us_per_s});
    }
    return std.mem.trimEnd(u8, out.items, " ");
}

/// PG 的二进制数组：维数、有没有 NULL、元素的 oid，每维的长度和下界，再是一个个元素（长度 -1 是 NULL）。只接一维
fn decodeArray(arena: Allocator, data: []const u8) anyerror!Value {
    if (data.len < 12) return error.InvalidArray;
    const ndim = std.mem.readInt(i32, data[0..4], .big);
    const elem_oid = std.mem.readInt(i32, data[8..12], .big);
    if (ndim == 0) return .{ .list = &.{} };
    if (ndim != 1) return error.MultiDimensionalArray;
    const n: usize = @intCast(std.mem.readInt(i32, data[12..16], .big));
    var at: usize = 20;
    const out = try arena.alloc(Value, n);
    for (out) |*o| {
        const len = std.mem.readInt(i32, data[at..][0..4], .big);
        at += 4;
        if (len < 0) {
            o.* = .null;
            continue;
        }
        const l: usize = @intCast(len);
        o.* = try decode(arena, elem_oid, data[at..][0..l]);
        at += l;
    }
    return .{ .list = out };
}

/// CommandComplete 的标签（"INSERT 0 1"、"UPDATE 3"、"DELETE 0"，以 0 结尾）里最后一个数；没有数（建表等）是 0
fn rowsAffected(data: []const u8) u64 {
    const tag = std.mem.sliceTo(data, 0);
    var at = tag.len;
    while (at > 0 and std.ascii.isDigit(tag[at - 1])) at -= 1;
    return std.fmt.parseInt(u64, tag[at..], 10) catch 0;
}

// ───────── 实库测试 ─────────

const schema = @import("schema.zig");
const chain = @import("chain.zig");
const refs = @import("refs.zig");

/// 实库测试连的库：环境变量 BASALT_PG_URL（zig build test-sql 从 .local/db.env 读来），没有就跳过。
/// 表建在每次重建的 basalt_it schema 里（连接的 search_path 指向它）。
fn testDb(gpa: Allocator) !Db {
    const url = std.testing.environ.getAlloc(gpa, "BASALT_PG_URL") catch |err| switch (err) {
        error.EnvironmentVariableMissing => return error.SkipZigTest,
        else => return err,
    };
    defer gpa.free(url);
    var startup = std.StringHashMap([]const u8).init(gpa);
    defer startup.deinit();
    try startup.put("search_path", "basalt_it");
    var db = try Db.initUri(std.testing.io, gpa, url, .{ .size = 1, .auth = .{ .startup_parameters = startup } });
    errdefer db.deinit();
    _ = try db.pool.exec("DROP SCHEMA IF EXISTS basalt_it CASCADE", .{});
    _ = try db.pool.exec("CREATE SCHEMA basalt_it", .{});
    inline for (@typeInfo(schema).@"struct".decl_names) |name| {
        const E = @field(schema, name);
        if (@TypeOf(E) == type and @hasDecl(E, "table")) _ = try db.pool.exec(orm.ddl.createTable(E, .postgres), .{});
    }
    return db;
}

const ItCard = struct {
    id: i64,
    name: []const u8,
    company: ?[]const u8,
    post_count: i64,
    posts: []const struct { title: []const u8, score: i32, comments: []const struct { body: []const u8 } },
    roles: []const struct { name: []const u8 },
};

test "实库：写入、对象树、多对多、分页、聚合、upsert、更新、删除、软删除、约束冲突" {
    const gpa = std.testing.allocator;
    var db = try testDb(gpa);
    defer db.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const S = schema;

    // 写入：取回新行的 id
    const acme = try chain.insert(S.Company).values(.{ .name = "Acme", .city = "Hangzhou" }).returnId(&db, arena);
    _ = try chain.insert(S.Company).values(.{ .name = "Beta", .city = null }).returnId(&db, arena);
    const ann = try chain.insert(S.User).values(.{ .name = "ann", .age = @as(i32, 30), .company_id = acme, .created_at = @as(i64, 1) }).returnId(&db, arena);
    const bob = try chain.insert(S.User).values(.{ .name = "bob", .age = @as(i32, 17), .company_id = null, .created_at = @as(i64, 2) }).returnId(&db, arena);
    const p1 = try chain.insert(S.Post).values(.{ .user_id = ann, .title = "orm in zig", .score = @as(i32, 10) }).returnId(&db, arena);
    _ = try chain.insert(S.Post).values(.{ .user_id = ann, .title = "comptime", .score = @as(i32, 3) }).returnId(&db, arena);
    for ([_][]const u8{ "nice", "+1" }) |body| _ = try chain.insert(S.Comment).values(.{ .post_id = p1, .body = body }).returnId(&db, arena);
    const admin = try chain.insert(S.Role).values(.{ .name = "admin" }).returnId(&db, arena);
    const dev = try chain.insert(S.Role).values(.{ .name = "dev" }).returnId(&db, arena);
    // 没有 id 列的表：execute 返回插入的行数
    for ([_][2]i64{ .{ ann, admin }, .{ ann, dev }, .{ bob, dev } }) |ur| {
        try std.testing.expectEqual(@as(u64, 1), try chain.insert(S.UserRole).values(.{ .user_id = ur[0], .role_id = ur[1] }).execute(&db, arena));
    }

    // 对象树：隐式 join、子查询计数、两层 toList、多对多的 toList
    const u = refs.user;
    const p = u.posts().it;
    const r = u.roles().it;
    const cards = try chain.from(S.User).where(.{u.age.ge(18)}).orderBy(.{u.id}).select(ItCard, .{
        .company = u.company().name,
        .post_count = u.posts().count(),
        .posts = u.posts().orderBy(.{p.score.desc()}).toList(.{ .comments = p.comments().toList(.{}) }),
        .roles = u.roles().orderBy(.{r.name}).toList(.{}),
    }).toList(&db, arena);
    try std.testing.expectEqual(1, cards.len);
    const c = cards[0];
    try std.testing.expectEqualStrings("ann", c.name);
    try std.testing.expectEqualStrings("Acme", c.company.?);
    try std.testing.expectEqual(2, c.post_count);
    try std.testing.expectEqualStrings("orm in zig", c.posts[0].title);
    try std.testing.expectEqual(2, c.posts[0].comments.len);
    try std.testing.expectEqual(0, c.posts[1].comments.len);
    try std.testing.expectEqualStrings("admin", c.roles[0].name);
    try std.testing.expectEqualStrings("dev", c.roles[1].name);

    // 可选条件、LIKE、计数、存在、分页
    const prefix: ?[]const u8 = "b";
    const min_age: ?i32 = null;
    try std.testing.expectEqual(1, try chain.from(S.User).where(.{ if (prefix) |s| u.name.startsWith(s) else null, if (min_age) |a| u.age.ge(a) else null }).count(&db, arena));
    try std.testing.expect(try chain.from(S.User).where(.{u.roles().any(.{r.name.eq("admin")})}).exists(&db, arena));
    const page = try chain.from(S.User).orderBy(.{u.id}).toPage(&db, arena, 2, 1);
    try std.testing.expectEqual(2, page.total);
    try std.testing.expectEqualStrings("bob", page.rows[0].name);

    // 聚合：AVG(整数列) 是 numeric，取成浮点数
    const ps = refs.post;
    const stats = try chain.from(S.Post).groupBy(.{ps.user_id}).select(struct { user_id: i64, n: i64, best: ?i32, mean: ?f64 }, .{
        .n = chain.count(),
        .best = ps.score.max(),
        .mean = ps.score.avg(),
    }).toList(&db, arena);
    try std.testing.expectEqual(1, stats.len);
    try std.testing.expectEqual(2, stats[0].n);
    try std.testing.expectEqual(10, stats[0].best.?);
    try std.testing.expectApproxEqAbs(6.5, stats[0].mean.?, 1e-9);

    // upsert：冲突时覆盖 / 什么都不做
    const co = refs.company;
    try std.testing.expectEqual(1, try chain.insert(S.Company).values(.{ .name = "Acme", .city = "Shanghai" }).onConflict(.{co.name}).merge(.{co.city}).execute(&db, arena));
    try std.testing.expectEqualStrings("Shanghai", (try chain.from(S.Company).where(.{co.name.eq("Acme")}).first(&db, arena)).?.city.?);
    try std.testing.expectEqual(0, try chain.insert(S.Company).values(.{ .name = "Acme", .city = "X" }).onConflict(.{co.name}).ignore().execute(&db, arena));
    try std.testing.expectError(error.NotInserted, chain.insert(S.Company).values(.{ .name = "Acme", .city = "X" }).onConflict(.{co.name}).ignore().returnId(&db, arena));

    // 更新（算术）和删除：返回影响的行数
    try std.testing.expectEqual(1, try chain.update(S.User).set(.{ .age = u.age.plus(1) }).where(.{u.company_id.isNull()}).execute(&db, arena));
    try std.testing.expectEqual(18, (try chain.from(S.User).where(.{u.id.eq(bob)}).first(&db, arena)).?.age.?);
    try std.testing.expectEqual(1, try chain.delete(S.Comment).where(.{refs.comment.body.eq("+1")}).execute(&db, arena));

    // 软删除：默认看不到删掉的行，without(.soft_delete) 看得到
    _ = try chain.insert(S.Article).values(.{ .title = "live", .author_id = ann, .deleted_at = null }).returnId(&db, arena);
    _ = try chain.insert(S.Article).values(.{ .title = "gone", .author_id = ann, .deleted_at = @as(i64, 1) }).returnId(&db, arena);
    try std.testing.expectEqual(1, try chain.from(S.Article).count(&db, arena));
    try std.testing.expectEqual(2, try chain.from(S.Article).without(.soft_delete).count(&db, arena));

    // 约束冲突：按 SQLSTATE 分出的错误；连接之后照样能用
    try std.testing.expectError(error.UniqueViolation, chain.insert(S.Company).values(.{ .name = "Beta", .city = null }).execute(&db, arena));
    try std.testing.expectEqual(2, try chain.from(S.Company).count(&db, arena));
    // 外键不存在、NOT NULL（建表时按非可空字段加的）
    try std.testing.expectError(error.NotNullViolation, db.exec(arena, "INSERT INTO t_company (name) VALUES (NULL)", &.{}));
    try std.testing.expectError(error.PG, db.exec(arena, "SELECT * FROM no_such_table", &.{}));
}

test "实库：事务提交 / 没提交就回滚、失败后只能回滚、保存点、用错的报错" {
    const gpa = std.testing.allocator;
    // 连接池只有一个连接：事务结束后 db 还能查，说明连接回到了池里（没回去会等到超时）
    var db = try testDb(gpa);
    defer db.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const S = schema;
    const co = refs.company;

    // 提交
    {
        var tx = try db.begin();
        defer tx.end();
        _ = try chain.insert(S.Company).values(.{ .name = "kept", .city = null }).returnId(&tx, arena);
        try std.testing.expectEqual(1, try chain.from(S.Company).count(&tx, arena));
        try tx.commit();
        // 提交以后再用是错误
        try std.testing.expectError(error.TransactionClosed, chain.from(S.Company).count(&tx, arena));
    }
    try std.testing.expectEqual(1, try chain.from(S.Company).count(&db, arena));

    // 没提交：end() 回滚
    {
        var tx = try db.begin();
        defer tx.end();
        _ = try chain.insert(S.Company).values(.{ .name = "dropped", .city = null }).execute(&tx, arena);
    }
    try std.testing.expectEqual(1, try chain.from(S.Company).count(&db, arena));

    // 一条语句失败：之后的语句和提交都被拒绝，只能回滚；回滚后连接照样能用
    {
        var tx = try db.begin();
        defer tx.end();
        _ = try chain.insert(S.Company).values(.{ .name = "lost", .city = null }).execute(&tx, arena);
        try std.testing.expectError(error.UniqueViolation, chain.insert(S.Company).values(.{ .name = "kept", .city = null }).execute(&tx, arena));
        // 细节跟着事务走
        try std.testing.expectEqualStrings("23505", tx.last_error.?.code);
        try std.testing.expect(tx.last_error.?.constraint != null);
        try std.testing.expectError(error.TransactionAborted, chain.from(S.Company).count(&tx, arena));
        try std.testing.expectError(error.TransactionAborted, tx.commit());
    }
    try std.testing.expectEqual(1, try chain.from(S.Company).count(&db, arena));

    // 保存点：里层回滚（包括里层语句失败）不影响外层，里层提交的跟着外层一起生效
    {
        var tx = try db.begin();
        defer tx.end();
        _ = try chain.insert(S.Company).values(.{ .name = "outer", .city = null }).execute(&tx, arena);
        {
            var sp = try tx.begin();
            defer sp.end();
            _ = try chain.insert(S.Company).values(.{ .name = "inner-rolled-back", .city = null }).execute(&sp, arena);
            // 里层没结束时外层不能用
            try std.testing.expectError(error.SavepointOpen, chain.from(S.Company).count(&tx, arena));
            try std.testing.expectError(error.UniqueViolation, chain.insert(S.Company).values(.{ .name = "outer", .city = null }).execute(&sp, arena));
        }
        {
            var sp = try tx.begin();
            defer sp.end();
            _ = try chain.insert(S.Company).values(.{ .name = "inner-kept", .city = null }).execute(&sp, arena);
            {
                var sp2 = try sp.begin();
                defer sp2.end();
                _ = try chain.update(S.Company).set(.{ .city = "x" }).where(.{co.name.eq("inner-kept")}).execute(&sp2, arena);
                try sp2.commit();
            }
            try sp.commit();
        }
        try tx.commit();
    }
    const names = try chain.from(S.Company).orderBy(.{co.name}).select(struct { name: []const u8, city: ?[]const u8 }, .{}).toList(&db, arena);
    try std.testing.expectEqual(3, names.len);
    try std.testing.expectEqualStrings("inner-kept", names[0].name);
    try std.testing.expectEqualStrings("x", names[0].city.?);
    try std.testing.expectEqualStrings("kept", names[1].name);
    try std.testing.expectEqualStrings("outer", names[2].name);
}

test "实库：按主键读写、多行 insert、returnEntity、复合主键" {
    const gpa = std.testing.allocator;
    var db = try testDb(gpa);
    defer db.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const S = schema;

    // 多行 insert（传整个实体，id 由库生成），按顺序取回 id；空切片不发语句
    var companies = [_]S.Company{ .{ .id = 0, .name = "Acme", .city = "Hangzhou" }, .{ .id = 0, .name = "Beta", .city = null } };
    const ids = try chain.insert(S.Company).values(&companies).returnIds(&db, arena);
    try std.testing.expectEqual(2, ids.len);
    try std.testing.expectEqual(0, try chain.insert(S.Company).values(@as([]const S.Company, &.{})).execute(&db, arena));

    // find：按主键取一行，前面的 select 照样生效
    const acme = (try chain.from(S.Company).find(&db, arena, ids[0])).?;
    try std.testing.expectEqualStrings("Acme", acme.name);
    const beta_name = (try chain.from(S.Company).select(struct { name: []const u8 }, .{}).find(&db, arena, ids[1])).?;
    try std.testing.expectEqualStrings("Beta", beta_name.name);

    // returnEntity：库里的整行（含生成的 id）
    const ann = try chain.insert(S.User).values(.{ .name = "ann", .age = @as(i32, 30), .company_id = ids[0], .created_at = @as(i64, 5) }).returnEntity(&db, arena);
    try std.testing.expect(ann.id > 0);
    try std.testing.expectEqualStrings("ann", ann.name);
    try std.testing.expectEqual(ids[0], ann.company_id.?);

    // 按主键整行更新：改了的列生效，主键不动
    var changed = ann;
    changed.age = 31;
    changed.company_id = null;
    try std.testing.expectEqual(1, try chain.update(S.User).entity(changed).execute(&db, arena));
    const again = (try chain.from(S.User).find(&db, arena, ann.id)).?;
    try std.testing.expectEqual(31, again.age.?);
    try std.testing.expectEqual(null, again.company_id);

    // 逐行更新：返回总行数
    companies[0].id = ids[0];
    companies[1].id = ids[1];
    companies[0].city = "Shanghai";
    companies[1].city = "Beijing";
    try std.testing.expectEqual(2, try chain.update(S.Company).entities(&companies).execute(&db, arena));
    try std.testing.expectEqualStrings("Beijing", (try chain.from(S.Company).find(&db, arena, ids[1])).?.city.?);

    // 按主键删除；再删一次是 0 行
    try std.testing.expectEqual(1, try chain.delete(S.User).entity(again).execute(&db, arena));
    try std.testing.expectEqual(null, try chain.from(S.User).find(&db, arena, ann.id));
    try std.testing.expectEqual(0, try chain.delete(S.User).entity(again).execute(&db, arena));

    // 复合主键：多行 insert、按两列 find、按主键删除
    const bob = try chain.insert(S.User).values(.{ .name = "bob", .age = null, .company_id = null, .created_at = @as(i64, 6) }).returnId(&db, arena);
    const role = try chain.insert(S.Role).values(.{ .name = "dev" }).returnId(&db, arena);
    const admin = try chain.insert(S.Role).values(.{ .name = "admin" }).returnId(&db, arena);
    const links = [_]S.UserRole{ .{ .user_id = bob, .role_id = role }, .{ .user_id = bob, .role_id = admin } };
    try std.testing.expectEqual(2, try chain.insert(S.UserRole).values(&links).execute(&db, arena));
    try std.testing.expect(try chain.from(S.UserRole).find(&db, arena, .{ .user_id = bob, .role_id = admin }) != null);
    try std.testing.expectEqual(1, try chain.delete(S.UserRole).entity(links[1]).execute(&db, arena));
    try std.testing.expectEqual(null, try chain.from(S.UserRole).find(&db, arena, .{ .user_id = bob, .role_id = admin }));
    try std.testing.expectEqual(1, try chain.from(S.UserRole).count(&db, arena));
}

test "实库：租户隔离、自动填列、乐观锁、软删除的删除、forUpdate" {
    const gpa = std.testing.allocator;
    var db = try testDb(gpa);
    defer db.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const S = schema;
    const n = refs.note;
    const f = refs.folder;
    // 两个租户的执行器（同一个连接池）
    const t1 = db.with(.{ .tenant_id = @as(i64, 1), .user_id = @as(i64, 42) });
    const t2 = db.with(.{ .tenant_id = @as(i64, 2), .user_id = @as(i64, 7) });

    // insert：租户、创建人、创建时间、token、版本都由规则填
    const f1 = try chain.insert(S.Folder).values(.{ .name = "inbox" }).returnId(t1, arena);
    const f2 = try chain.insert(S.Folder).values(.{ .name = "inbox" }).returnId(t2, arena);
    const note = try chain.insert(S.Note).values(.{ .folder_id = f1, .title = "a" }).returnEntity(t1, arena);
    try std.testing.expectEqual(1, note.tenant_id);
    try std.testing.expectEqual(42, note.created_by);
    try std.testing.expectEqual(0, note.version);
    try std.testing.expectEqualStrings("tok-42", note.token);
    try std.testing.expect(note.created_at > 1_700_000_000_000); // Unix 毫秒
    try std.testing.expectEqual(null, note.updated_at);
    _ = try chain.insert(S.Note).values(.{ .folder_id = f2, .title = "b" }).returnId(t2, arena);
    // 租户 2 的一条指向租户 1 的文件夹
    const cross = try chain.insert(S.Note).values(.{ .folder_id = f1, .title = "cross" }).returnId(t2, arena);

    // 读：根表、导航的 JOIN、子查询都只看自己租户的；执行器关掉租户过滤时看全部
    try std.testing.expectEqual(1, try chain.from(S.Note).count(t1, arena));
    try std.testing.expectEqual(2, try chain.from(S.Note).count(t2, arena));
    try std.testing.expectEqual(3, try chain.from(S.Note).count(db.without(.tenant), arena));
    const rows = try chain.from(S.Note).where(.{n.id.eq(cross)}).select(struct { folder: ?[]const u8 }, .{ .folder = n.folder().name }).toList(t2, arena);
    try std.testing.expectEqual(null, rows[0].folder);
    try std.testing.expectEqual(1, try chain.from(S.Folder).where(.{f.notes().any(.{})}).count(t1, arena));
    const tree = try chain.from(S.Folder).select(struct { name: []const u8, notes: []const struct { title: []const u8 } }, .{ .notes = f.notes().toList(.{}) }).toList(t1, arena);
    try std.testing.expectEqual(1, tree.len);
    try std.testing.expectEqual(1, tree[0].notes.len);

    // 改：别的租户的行改不到
    try std.testing.expectEqual(0, try chain.update(S.Note).set(.{ .title = "hack" }).where(.{n.id.eq(note.id)}).execute(t2, arena));

    // 乐观锁：按主键整行更新带版本，改完版本加一、updated_at 由规则写；拿旧版本再改是冲突
    var edited = note;
    edited.title = "a2";
    try std.testing.expectEqual(1, try chain.update(S.Note).entity(edited).execute(t1, arena));
    const after = (try chain.from(S.Note).find(t1, arena, note.id)).?;
    try std.testing.expectEqual(1, after.version);
    try std.testing.expectEqualStrings("a2", after.title);
    try std.testing.expectEqualStrings("tok-42", after.token);
    try std.testing.expect(after.updated_at != null);
    try std.testing.expectError(error.VersionConflict, chain.update(S.Note).entity(edited).execute(t1, arena));

    // 软删除：delete 改写成 UPDATE（旧版本同样冲突），之后查不到；without(.soft_delete) 看得到；hardDelete 真删
    try std.testing.expectError(error.VersionConflict, chain.delete(S.Note).entity(edited).execute(t1, arena));
    try std.testing.expectEqual(1, try chain.delete(S.Note).entity(after).execute(t1, arena));
    try std.testing.expectEqual(null, try chain.from(S.Note).find(t1, arena, note.id));
    const gone = (try chain.from(S.Note).without(.soft_delete).find(t1, arena, note.id)).?;
    try std.testing.expect(gone.deleted_at != null);
    try std.testing.expectEqual(2, gone.version);
    try std.testing.expectEqual(1, try chain.delete(S.Note).hardDelete().where(.{n.id.eq(note.id)}).execute(t1, arena));
    try std.testing.expectEqual(null, try chain.from(S.Note).without(.soft_delete).find(t1, arena, note.id));

    // forUpdate：带上下文的事务里锁行，别的租户的行找不到
    {
        var tx = try t2.begin();
        defer tx.end();
        try std.testing.expect(try chain.from(S.Folder).forUpdate().find(&tx, arena, f2) != null);
        try std.testing.expectEqual(null, try chain.from(S.Folder).forUpdate().find(&tx, arena, f1));
        _ = try chain.update(S.Folder).set(.{ .name = "locked" }).where(.{f.id.eq(f2)}).execute(&tx, arena);
        try tx.commit();
    }
    try std.testing.expectEqualStrings("locked", (try chain.from(S.Folder).find(t2, arena, f2)).?.name);
}

test "实库：sortBy、table（表头筛选、关键字按字面匹配、条件树、排序、分页）、租户条件照样加" {
    const gpa = std.testing.allocator;
    var db = try testDb(gpa);
    defer db.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const S = schema;
    const u = refs.user;
    var diag: chain.Diag = .{};

    const acme = try chain.insert(S.Company).values(.{ .name = "Acme", .city = null }).returnId(&db, arena);
    const beta = try chain.insert(S.Company).values(.{ .name = "Beta", .city = null }).returnId(&db, arena);
    const people = [_]struct { []const u8, ?i32, ?i64 }{ .{ "ann", 30, acme }, .{ "bob", 17, null }, .{ "cat", 45, beta }, .{ "d_x", 20, acme }, .{ "dax", 25, acme } };
    for (people) |p| _ = try chain.insert(S.User).values(.{ .name = p[0], .age = p[1], .company_id = p[2], .created_at = @as(i64, 0) }).execute(&db, arena);

    // sortBy：按请求里的键排，静态的 orderBy 排在后面
    // （不按名字排：PG 默认的排序规则忽略 _，结果和库的 locale 有关）
    const Name = struct { name: []const u8, age: ?i32 };
    const by_age = try chain.from(S.User).select(Name, .{}).orderBy(.{u.name}).sortBy("-age", .all, &diag);
    const names = try by_age.toList(&db, arena);
    try std.testing.expectEqualStrings("cat", names[0].name);
    try std.testing.expectEqualStrings("bob", names[4].name);

    // table：查询串解析成请求；关键字里的 _ 按字面匹配（只匹配 d_x，不匹配 dax）
    const Card = struct { id: i64, name: []const u8, age: ?i32, company: ?[]const u8 };
    const cards = chain.from(S.User).select(Card, .{ .company = u.company().name });
    const allow = .{ .filterable = .all, .sortable = .all };
    var req = try chain.parseTableRequest(arena, "search.name=d_x", &diag);
    var page = try cards.table(&db, arena, req, allow, &diag);
    try std.testing.expectEqual(1, page.total);
    try std.testing.expectEqualStrings("d_x", page.rows[0].name);
    // 表头多选 + 条件树 + 排序 + 分页：Acme 的人里年龄在 [21, 40] 之间或没填的，按年龄倒序，每页 1 行的第 2 页
    req = try chain.parseTableRequest(arena, "filter.company=Acme&sort=age+desc&pageSize=1&page=2&condition=" ++
        "%7B%22any%22%3A%5B%7B%22field%22%3A%22age%22%2C%22op%22%3A%22between%22%2C%22value%22%3A%5B21%2C40%5D%7D%2C%7B%22field%22%3A%22age%22%2C%22op%22%3A%22isNull%22%7D%5D%7D", &diag);
    page = try cards.table(&db, arena, req, allow, &diag);
    try std.testing.expectEqual(2, page.total); // ann 30、dax 25
    try std.testing.expectEqual(1, page.rows.len);
    try std.testing.expectEqualStrings("dax", page.rows[0].name);
    try std.testing.expectEqualStrings("Acme", page.rows[0].company.?);
    // 不认识的键：原因里列出能用的
    try std.testing.expectError(error.InvalidRequest, cards.table(&db, arena, try chain.parseTableRequest(arena, "sort=city", &diag), allow, &diag));
    try std.testing.expectFmt("cannot sort by 'city' (allowed: id, name, age, company)", "{f}", .{diag});

    // 租户：运行期规划的查询照样加租户条件（上下文按名字取值）
    const t1 = db.with(.{ .tenant_id = @as(i64, 1), .user_id = @as(i64, 1) });
    const t2 = db.with(.{ .tenant_id = @as(i64, 2), .user_id = @as(i64, 2) });
    _ = try chain.insert(S.Folder).values(.{ .name = "inbox" }).execute(t1, arena);
    _ = try chain.insert(S.Folder).values(.{ .name = "inbox" }).execute(t2, arena);
    _ = try chain.insert(S.Folder).values(.{ .name = "archive" }).execute(t2, arena);
    const folders = try chain.from(S.Folder).table(t2, arena, try chain.parseTableRequest(arena, "filter.name=inbox&filter.name=archive", &diag), allow, &diag);
    try std.testing.expectEqual(2, folders.total);
    try std.testing.expectEqual(2, folders.rows.len);
}

test "实库：每个父项前 n 条 / 第一条（一对多和多对多）" {
    const gpa = std.testing.allocator;
    var db = try testDb(gpa);
    defer db.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const S = schema;
    const u = refs.user;
    const p = u.posts().it;
    const r = u.roles().it;

    var ids: [3]i64 = undefined;
    for (&ids, [_][]const u8{ "ann", "bob", "cat" }) |*id, name| id.* = try chain.insert(S.User).values(.{ .name = name, .age = null, .company_id = null, .created_at = @as(i64, 0) }).returnId(&db, arena);
    // ann 4 篇、bob 1 篇、cat 没有
    for ([_]struct { usize, []const u8, i32 }{ .{ 0, "a1", 1 }, .{ 0, "a9", 9 }, .{ 0, "a5", 5 }, .{ 0, "a7", 7 }, .{ 1, "b3", 3 } }) |x| {
        _ = try chain.insert(S.Post).values(.{ .user_id = ids[x[0]], .title = x[1], .score = x[2] }).execute(&db, arena);
    }
    const dev = try chain.insert(S.Role).values(.{ .name = "dev" }).returnId(&db, arena);
    const admin = try chain.insert(S.Role).values(.{ .name = "admin" }).returnId(&db, arena);
    for ([_][2]i64{ .{ ids[0], dev }, .{ ids[0], admin }, .{ ids[1], dev } }) |ur| _ = try chain.insert(S.UserRole).values(.{ .user_id = ur[0], .role_id = ur[1] }).execute(&db, arena);

    const Title = struct { title: []const u8, score: i32 };
    const Name = struct { name: []const u8 };
    const Card = struct { name: []const u8, top: []const Title, best: ?Title, first_role: ?Name };
    const cards = try chain.from(S.User).orderBy(.{u.id}).select(Card, .{
        .top = u.posts().orderBy(.{p.score.desc()}).limit(2).toList(.{}),
        .best = u.posts().orderBy(.{p.score.desc()}).first(.{}),
        .first_role = u.roles().orderBy(.{r.name}).first(.{}),
    }).toList(&db, arena);
    try std.testing.expectEqual(3, cards.len);
    try std.testing.expectEqual(2, cards[0].top.len);
    try std.testing.expectEqualStrings("a9", cards[0].top[0].title);
    try std.testing.expectEqualStrings("a7", cards[0].top[1].title);
    try std.testing.expectEqualStrings("a9", cards[0].best.?.title);
    try std.testing.expectEqualStrings("admin", cards[0].first_role.?.name);
    try std.testing.expectEqual(1, cards[1].top.len);
    try std.testing.expectEqualStrings("dev", cards[1].first_role.?.name);
    try std.testing.expectEqual(0, cards[2].top.len);
    try std.testing.expectEqual(null, cards[2].best);
    try std.testing.expectEqual(null, cards[2].first_role);
}

test "实库：递归取下级 / 上级、perGroup（含 count / toPage）、分组查询的 toPage" {
    const gpa = std.testing.allocator;
    var db = try testDb(gpa);
    defer db.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const S = schema;
    const d = refs.dept;

    // A → B → D → E，A → C
    const a = try chain.insert(S.Dept).values(.{ .parent_id = null, .name = "A" }).returnId(&db, arena);
    const b = try chain.insert(S.Dept).values(.{ .parent_id = a, .name = "B" }).returnId(&db, arena);
    _ = try chain.insert(S.Dept).values(.{ .parent_id = a, .name = "C" }).returnId(&db, arena);
    const dd = try chain.insert(S.Dept).values(.{ .parent_id = b, .name = "D" }).returnId(&db, arena);
    const e = try chain.insert(S.Dept).values(.{ .parent_id = dd, .name = "E" }).returnId(&db, arena);
    const Name = struct { name: []const u8 };
    const names = struct {
        fn of(rows: []const Name, arena_: std.mem.Allocator) ![]const u8 {
            var out: std.ArrayList(u8) = .empty;
            for (rows) |r| try out.appendSlice(arena_, r.name);
            return out.items;
        }
    }.of;
    try std.testing.expectEqualStrings("BCDE", try names(try chain.descendantsOf(S.Dept, a, .{}).select(Name, .{}).orderBy(.{d.name}).toList(&db, arena), arena));
    try std.testing.expectEqualStrings("BC", try names(try chain.descendantsOf(S.Dept, a, .{ .max_depth = 1 }).select(Name, .{}).orderBy(.{d.name}).toList(&db, arena), arena));
    try std.testing.expectEqualStrings("ABD", try names(try chain.ancestorsOf(S.Dept, e, .{}).select(Name, .{}).orderBy(.{d.name}).toList(&db, arena), arena));
    try std.testing.expectEqual(2, try chain.descendantsOf(S.Dept, b, .{}).count(&db, arena));
    try std.testing.expectEqual(0, try chain.ancestorsOf(S.Dept, a, .{}).count(&db, arena));

    // perGroup：每个用户分数最高的 1 篇，结果按分数倒序、分页
    const ann = try chain.insert(S.User).values(.{ .name = "ann", .age = null, .company_id = null, .created_at = @as(i64, 0) }).returnId(&db, arena);
    const bob = try chain.insert(S.User).values(.{ .name = "bob", .age = null, .company_id = null, .created_at = @as(i64, 0) }).returnId(&db, arena);
    for ([_]struct { i64, []const u8, i32 }{ .{ ann, "a1", 1 }, .{ ann, "a9", 9 }, .{ bob, "b5", 5 }, .{ bob, "b7", 7 } }) |x| {
        _ = try chain.insert(S.Post).values(.{ .user_id = x[0], .title = x[1], .score = x[2] }).execute(&db, arena);
    }
    const p = refs.post;
    const best = chain.from(S.Post).perGroup(.{p.user_id}, .{p.score.desc()}, 1).orderBy(.{p.score.desc()});
    const page = try best.select(struct { title: []const u8 }, .{}).toPage(&db, arena, 1, 1);
    try std.testing.expectEqual(2, page.total);
    try std.testing.expectEqualStrings("a9", page.rows[0].title);
    const second = try best.select(struct { title: []const u8 }, .{}).toPage(&db, arena, 2, 1);
    try std.testing.expectEqualStrings("b7", second.rows[0].title);

    // 分组查询的 toPage：总数是组数
    const per_user = try chain.from(S.Post).groupBy(.{p.user_id}).select(struct { user_id: i64, n: i64 }, .{ .n = chain.count() }).orderBy(.{p.user_id}).toPage(&db, arena, 1, 10);
    try std.testing.expectEqual(2, per_user.total);
    try std.testing.expectEqual(2, per_user.rows[0].n);
}

/// 审计钩子：用钩子拿到的执行器（同一个事务、不带上下文）写审计表
const LiveAudit = struct {
    user_id: i64,

    pub fn onWrite(ctx: LiveAudit, db: anytype, ev: chain.WriteEvent) !void {
        _ = try chain.insert(schema.AuditEntry).values(.{ .user_id = ctx.user_id, .action = @tagName(ev.kind), .table_name = ev.table, .affected = @as(i64, @intCast(ev.affected)) }).execute(db, ev.arena);
    }
};

test "实库：数据权限（查自己的和公开的，改删只能自己的）、审计钩子在同一个事务里写审计表" {
    const gpa = std.testing.allocator;
    var db = try testDb(gpa);
    defer db.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const S = schema;
    const dt = refs.doc;

    const me = db.with(.{ .user_id = @as(i64, 1) });
    for ([_]struct { i64, []const u8, bool }{ .{ 1, "mine", false }, .{ 2, "theirs-private", false }, .{ 2, "theirs-public", true } }) |x| {
        _ = try chain.insert(S.Doc).values(.{ .owner_id = x[0], .title = x[1], .public = x[2] }).execute(me, arena);
    }
    // 查：自己的和公开的；改、删：别人的（哪怕公开）改不到；管理员的路径看全部
    try std.testing.expectEqual(2, try chain.from(S.Doc).count(me, arena));
    try std.testing.expectEqual(0, try chain.update(S.Doc).set(.{ .title = "hack" }).where(.{dt.title.eq("theirs-public")}).execute(me, arena));
    try std.testing.expectEqual(0, try chain.delete(S.Doc).where(.{dt.title.eq("theirs-private")}).execute(me, arena));
    try std.testing.expectEqual(3, try chain.from(S.Doc).count(db.without(.data_scope), arena));

    // 审计：钩子在同一个事务里写，提交就一起生效
    {
        var tx = try db.with(LiveAudit{ .user_id = 1 }).begin();
        defer tx.end();
        _ = try chain.update(S.Doc).set(.{ .title = "mine2" }).where(.{dt.title.eq("mine")}).execute(&tx, arena);
        _ = try chain.insert(S.Doc).values(.{ .owner_id = @as(i64, 1), .title = "new", .public = false }).execute(&tx, arena);
        try tx.commit();
    }
    const Entry = struct { action: []const u8, table_name: []const u8, affected: i64 };
    var entries = try chain.from(S.AuditEntry).orderBy(.{refs.audit_entry.id}).select(Entry, .{}).toList(&db, arena);
    try std.testing.expectEqual(2, entries.len);
    try std.testing.expectEqualStrings("update", entries[0].action);
    try std.testing.expectEqualStrings("t_doc", entries[0].table_name);
    try std.testing.expectEqual(1, entries[0].affected);
    try std.testing.expectEqualStrings("insert", entries[1].action);
    // 没提交：写入和它的审计记录一起回滚
    {
        var tx = try db.with(LiveAudit{ .user_id = 1 }).begin();
        defer tx.end();
        _ = try chain.delete(S.Doc).where(.{dt.title.eq("new")}).execute(&tx, arena);
    }
    entries = try chain.from(S.AuditEntry).select(Entry, .{}).toList(&db, arena);
    try std.testing.expectEqual(2, entries.len);
    try std.testing.expectEqual(3, try chain.from(S.Doc).count(me, arena));
}

test "PG 的错误按 SQLSTATE 分成具名错误，其余是 error.PG" {
    try std.testing.expectEqual(error.UniqueViolation, classify("23505"));
    try std.testing.expectEqual(error.DeadlockDetected, classify("40P01"));
    try std.testing.expectEqual(error.PG, classify("42P01"));
    try std.testing.expect(isServerError(error.ForeignKeyViolation));
    try std.testing.expect(!isServerError(error.OutOfMemory));
}

test "CommandComplete 的行数" {
    try std.testing.expectEqual(@as(u64, 1), rowsAffected("INSERT 0 1\x00"));
    try std.testing.expectEqual(@as(u64, 12), rowsAffected("UPDATE 12\x00"));
    try std.testing.expectEqual(@as(u64, 0), rowsAffected("CREATE TABLE\x00"));
}
