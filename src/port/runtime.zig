//! 移植自 easy-query-ts（提交 817d60b）的运行时一组：流式读、只读事务 / 只读的执行器、取消和超时（含服务器端取消）、
//! 原生 SQL、执行钩子和可观测性、读写分离、咨询锁和 NOTIFY。
//! 和原版的不同：没有 Promise 和 AbortSignal——取消是令牌（`postgres.Cancel`），另一个线程 `cancel()`，正在跑的语句用
//! pg_cancel_backend 在服务器上停掉；超时是 PG 的 statement_timeout（连接池的默认值写启动参数），withTimeout(0) 是不限。
//! 流式读是服务器端游标（一批一条 FETCH，钩子里是每批的行数）。钩子是执行器的包装 `orm.observe(&db, io, &hook)`，
//! 几个钩子用 `orm.executors.hooks(.{…})` 合起来；只读的执行器上写入是编译错误（compile_errors.zig），
//! 直接发的写语句是 error.ReadOnly。读写分离的从库是另外的连接池（这里用记录语句的执行器看读落在哪里）。
//! prepare（prepare.test.ts 的 3 个）不移植：查询在编译期规划好，渲染只是拼模板，没有要省的。

const std = @import("std");
const orm = @import("../orm/orm.zig");
const chain = @import("../orm/chain.zig");
const postgres = @import("../orm/postgres.zig");
const fixture = @import("fixture.zig");
const refs = @import("refs.zig");

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const io = std.testing.io;
const gpa = std.testing.allocator;

fn elapsedMs(t0: std.Io.Timestamp) i64 {
    return @intCast(@divFloor(t0.untilNow(io, .awake).nanoseconds, std.time.ns_per_ms));
}

/// 过 ms 毫秒取消（另一个线程）
fn cancelLater(token: *postgres.Cancel, ms: i64) !std.Thread {
    return std.Thread.spawn(.{}, struct {
        fn run(t: *postgres.Cancel, wait: i64) void {
            io.sleep(.fromMilliseconds(wait), .awake) catch {};
            t.cancel();
        }
    }.run, .{ token, ms });
}

// suite.ts:2612 streams rows in batches without loading everything first
test "流式读：一批批取，不先把全部读进来；读到一半不读了，连接照常还回去" {
    var env = try fixture.seeded();
    defer env.deinit();
    const db = env.db;
    const arena = env.arena();
    const p = refs.post;
    const rows = try arena.alloc(struct { user_id: i64, title: []const u8, amount: []const u8 }, 1200);
    for (rows, 0..) |*r, i| r.* = .{ .user_id = 1, .title = try arena.print("bulk {d}", .{i}), .amount = "1.00" };
    _ = try chain.insert(fixture.Post).values(@as([]const @TypeOf(rows[0]), rows)).execute(db, arena);
    var it = try chain.from(fixture.Post).orderBy(.{p.id}).stream(db, gpa, .{ .batch_size = 500 });
    defer it.deinit();
    var count: usize = 0;
    var batches: usize = 0;
    while (try it.next()) |row| {
        count += 1;
        if (@mod(row.id, 500) == 0) batches += 1;
    }
    try expectEqual(1204, count);
    try expect(batches >= 2);
    {
        var first = try chain.from(fixture.Post).orderBy(.{p.id}).stream(db, gpa, .{});
        defer first.deinit();
        try expectEqualStrings("orm tips", (try first.next()).?.title);
    }
    try expectEqual(1204, try chain.from(fixture.Post).count(db, arena));
}

const Recorded = struct {
    events: std.ArrayList(orm.ExecEvent) = .empty,
    arena: std.mem.Allocator,
    pub fn onExecute(self: *Recorded, ev: orm.ExecEvent) void {
        var e = ev;
        e.sql = self.arena.dupe(u8, ev.sql) catch ev.sql;
        self.events.append(self.arena, e) catch {};
    }
};

// suite.ts:2653 streams inside a transaction and reports the streamed rows to onExecute
test "事务里流式读，读到的行数交给执行钩子" {
    var env = try fixture.seeded();
    defer env.deinit();
    const arena = env.arena();
    var rec: Recorded = .{ .arena = arena };
    var obs = orm.observe(env.db, io, &rec);
    var tx = try obs.begin();
    defer tx.end();
    _ = try chain.insert(fixture.Comment).values(.{ .post_id = @as(i64, 1), .body = "inside" }).execute(&tx, arena);
    var it = try chain.from(fixture.Comment).orderBy(.{refs.comment.id}).stream(&tx, gpa, .{ .batch_size = 2 });
    var bodies: std.ArrayList([]const u8) = .empty;
    while (try it.next()) |c| try bodies.append(arena, try arena.dupe(u8, c.body));
    it.deinit();
    try tx.commit();
    try expectEqual(3, bodies.items.len);
    try expectEqualStrings("nice", bodies.items[0]);
    try expectEqualStrings("inside", bodies.items[2]);
    var fetched: u64 = 0;
    for (rec.events.items) |e| if (std.mem.startsWith(u8, e.sql, "FETCH") and e.err == null) {
        fetched += e.rows;
    };
    try expectEqual(3, fetched);
}

// suite.ts:2751 rejects writes in a read-only transaction
test "只读事务里照常读，写入报错；结束后连接恢复可写" {
    var env = try fixture.seeded();
    defer env.deinit();
    const db = env.db;
    const arena = env.arena();
    {
        var tx = try db.beginOpts(.{ .read_only = true });
        defer tx.end();
        try expectEqual(4, try chain.from(fixture.Post).count(&tx, arena));
    }
    {
        var tx = try db.beginOpts(.{ .read_only = true });
        defer tx.end();
        try std.testing.expectError(error.ReadOnlyTransaction, chain.insert(fixture.Post).values(.{ .user_id = @as(i64, 1), .title = "ro", .amount = "1.00" }).execute(&tx, arena));
    }
    _ = try chain.insert(fixture.Post).values(.{ .user_id = @as(i64, 1), .title = "rw", .amount = "1.00" }).execute(db, arena);
    try expectEqual(5, try chain.from(fixture.Post).count(db, arena));
}

// suite.ts:2772 stops waiting when the signal is aborted
test "取消了的令牌：语句不再发；没取消的不影响结果；流式读也停" {
    var env = try fixture.seeded();
    defer env.deinit();
    const arena = env.arena();
    var canceled: postgres.Cancel = .init(env.db);
    canceled.cancel();
    try std.testing.expectError(error.Canceled, chain.from(fixture.User).toList(env.db.withCancel(&canceled), arena));
    var fresh: postgres.Cancel = .init(env.db);
    try expectEqual(3, (try chain.from(fixture.User).toList(env.db.withCancel(&fresh), arena)).len);
    try std.testing.expectError(error.Canceled, chain.from(fixture.User).stream(env.db.withCancel(&canceled), gpa, .{}));
}

// cancellation.test.ts:27 stops waiting as soon as the signal aborts, with the signal reason
test "执行中取消：立刻停，不等语句跑完" {
    var env = try fixture.open();
    defer env.deinit();
    var token: postgres.Cancel = .init(env.db);
    const t0 = std.Io.Clock.awake.now(io);
    const th = try cancelLater(&token, 100);
    defer th.join();
    try std.testing.expectError(error.Canceled, chain.native("SELECT pg_sleep(3)", .{}).rows(env.db.withCancel(&token), env.arena()));
    try expect(elapsedMs(t0) < 2000);
}

// cancellation.test.ts:37 supports AbortSignal.timeout
test "超时：到点是 error.Timeout" {
    var env = try fixture.open();
    defer env.deinit();
    try std.testing.expectError(error.Timeout, chain.native("SELECT pg_sleep(3)", .{}).rows(env.db.withTimeout(50), env.arena()));
}

// cancellation.test.ts:44 does not disturb a query that finishes in time
test "时间够的查询不受影响" {
    var env = try fixture.seeded();
    defer env.deinit();
    var token: postgres.Cancel = .init(env.db);
    try expectEqual(3, (try chain.from(fixture.User).toList(env.db.withTimeout(2000).withCancel(&token), env.arena())).len);
}

// cancel.test.ts:18 每条语句各自计时：到点以 TimeoutError 失败
test "每条语句各自计时：前一条没到点不影响后一条，到点的很快失败" {
    var env = try fixture.open();
    defer env.deinit();
    const db = env.db.withTimeout(300);
    _ = try chain.native("SELECT pg_sleep(0.2)", .{}).rows(db, env.arena());
    const t0 = std.Io.Clock.awake.now(io);
    try std.testing.expectError(error.Timeout, chain.native("SELECT pg_sleep(0.2), pg_sleep(0.2)", .{}).rows(db, env.arena()));
    try expect(elapsedMs(t0) < 1000);
    // 不在事务里的超时用完就还原：同一个连接池上不带超时的照常
    _ = try chain.native("SELECT pg_sleep(0.4)", .{}).rows(env.db, env.arena());
}

// cancel.test.ts:33 Db 的信号与超时谁先到算谁
test "取消和超时谁先到算谁" {
    var env = try fixture.open();
    defer env.deinit();
    var token: postgres.Cancel = .init(env.db);
    const th = try cancelLater(&token, 100);
    defer th.join();
    try std.testing.expectError(error.Canceled, chain.native("SELECT pg_sleep(3)", .{}).rows(env.db.withTimeout(5000).withCancel(&token), env.arena()));
    var other: postgres.Cancel = .init(env.db);
    try std.testing.expectError(error.Timeout, chain.native("SELECT pg_sleep(3)", .{}).rows(env.db.withTimeout(100).withCancel(&other), env.arena()));
}

/// 别的连接上还在跑的 pg_sleep(3) 有几条（取消是异步的，等一会儿）
fn stillRunning(env: *fixture.Env) !i64 {
    for (0..40) |_| {
        const rows = try chain.native("SELECT count(*) FROM pg_stat_activity WHERE query LIKE {} AND state = 'active' AND pid <> pg_backend_pid()", .{"%pg_sleep(3)%"}).rows(env.db, env.arena());
        if (rows[0][0].int == 0) return 0;
        io.sleep(.fromMilliseconds(50), .awake) catch {};
    }
    return 1;
}

// live.test.ts:108 stops the statement on the server when the timeout fires or the signal aborts, also inside a transaction
test "服务器端取消：超时或取消时语句在服务器上也停了，事务里也是；连接照常可用" {
    var env = try fixture.open();
    defer env.deinit();
    const arena = env.arena();
    const t0 = std.Io.Clock.awake.now(io);
    try std.testing.expectError(error.Timeout, chain.native("SELECT pg_sleep(3)", .{}).rows(env.db.withTimeout(300), arena));
    try expect(elapsedMs(t0) < 2000);
    try expectEqual(0, try stillRunning(&env));

    var token: postgres.Cancel = .init(env.db);
    {
        var tx = try env.db.withCancel(&token).begin();
        defer tx.end();
        const th = try cancelLater(&token, 200);
        defer th.join();
        try std.testing.expectError(error.Canceled, chain.native("SELECT pg_sleep(3)", .{}).rows(&tx, arena));
    }
    try expectEqual(0, try stillRunning(&env));
    const one = try chain.native("SELECT 1", .{}).rows(env.db, arena);
    try expectEqual(1, one[0][0].int);
}

// suite.ts:3902 runs db.sql with bound values, expanded arrays and quoted identifiers
test "原生 SQL：绑定的值、展开的数组、加引号的标识符" {
    var env = try fixture.seeded();
    defer env.deinit();
    const db = env.db;
    const arena = env.arena();
    const t = chain.ident;
    const rows = try chain.native("SELECT COUNT(*) FROM {} WHERE {} > {} AND {} IN ({})", .{ t("t_user"), t("age"), 20, t("name"), @as([]const []const u8, &.{ "alice", "bob" }) }).rows(db, arena);
    try expectEqual(1, rows[0][0].int);
    try expectEqual(2, try chain.native("UPDATE {} SET {} = {} WHERE {} IN ({})", .{ t("t_post"), t("title"), "renamed", t("id"), @as([]const i64, &.{ 1, 2 }) }).execute(db, arena));
    try expectEqual(2, try chain.from(fixture.Post).where(.{refs.post.title.eq("renamed")}).count(db, arena));
    const st = try chain.native("SELECT {} FROM {}", .{ t("we\"ird"), t("t_user") }).render(.postgres, arena);
    try expectEqualStrings("SELECT \"we\"\"ird\" FROM \"t_user\"", st.sql);
    // 按顺序解码成结构体（这边新增）
    const named = try chain.native("SELECT id, name FROM t_user WHERE id = {}", .{1}).toList(struct { id: i64, name: []const u8 }, db, arena);
    try expectEqualStrings("alice", named[0].name);
}

// suite.ts:3921 rejects undefined values and empty arrays instead of sending a broken statement
test "原生 SQL：空数组不发出去，直接报错" {
    var env = try fixture.open();
    defer env.deinit();
    try std.testing.expectError(error.EmptyList, chain.native("SELECT 1 WHERE 1 IN ({})", .{@as([]const i64, &.{})}).rows(env.db, env.arena()));
}

// suite.ts:3927 reports every statement to onExecute, with rows, duration and errors
test "执行钩子：每条语句都报，带行数、耗时、错误；事务里的也是" {
    var env = try fixture.seeded();
    defer env.deinit();
    const arena = env.arena();
    var rec: Recorded = .{ .arena = arena };
    var obs = orm.observe(env.db, io, &rec);
    _ = try chain.from(fixture.User).toList(obs, arena);
    _ = try chain.delete(fixture.Post).where(.{refs.post.id.eq(1)}).execute(obs, arena);
    try std.testing.expect(std.meta.isError(chain.native("SELECT * FROM {}", .{chain.ident("eqts_no_such_table")}).rows(obs, arena)));
    {
        var tx = try obs.begin();
        defer tx.end();
        _ = try chain.from(fixture.Company).count(&tx, arena);
        try tx.commit();
    }
    const ev = rec.events.items;
    try expectEqual(.query, ev[0].kind);
    try expectEqual(3, ev[0].rows);
    try expect(ev[0].err == null);
    try expectEqual(.exec, ev[1].kind);
    try expectEqual(1, ev[1].rows);
    try expect(ev[2].err != null);
    try expect(ev.len >= 4 and ev[3].in_transaction);
    try expect(std.mem.find(u8, ev[3].sql, "COUNT") != null);
}

// sqlite.sql.test.ts:212 binds values, expands arrays and quotes identifiers
test "原生 SQL 的渲染：PG 的 $n、展开的数组、标识符的引号" {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const st = try chain.native("SELECT * FROM {} WHERE id IN ({}) AND name = {}", .{ chain.ident("t_user"), @as([]const i64, &.{ 1, 2 }), "a" }).render(.postgres, arena_state.allocator());
    try expectEqualStrings("SELECT * FROM \"t_user\" WHERE id IN ($1, $2) AND name = $3", st.sql);
    try std.testing.expectEqualDeep(@as([]const orm.Value, &.{ .{ .int = 1 }, .{ .int = 2 }, .{ .text = "a" } }), st.params);
}

// sqlite.sql.test.ts:220 encodes dates and booleans like the builders do
test "原生 SQL 的参数和写法生成的一样编码：时刻、布尔" {
    var env = try fixture.seeded();
    defer env.deinit();
    const t = try orm.DateTime.parse("2026-01-02T03:04:05.006Z");
    const rows = try chain.native("SELECT count(*) FROM t_user WHERE created_at = {} AND {}", .{ t, true }).rows(env.db, env.arena());
    try expectEqual(3, rows[0][0].int);
}

const Tracer = struct {
    spans: std.ArrayList(orm.executors.Span) = .empty,
    arena: std.mem.Allocator,
    pub fn onSpan(self: *Tracer, s: orm.executors.Span) void {
        var c = s;
        c.query_text = self.arena.dupe(u8, s.query_text) catch s.query_text;
        self.spans.append(self.arena, c) catch {};
    }
};

const Reporter = struct {
    warnings: std.ArrayList(orm.executors.Warning) = .empty,
    arena: std.mem.Allocator,
    pub fn report(self: *Reporter, w: orm.executors.Warning) void {
        self.warnings.append(self.arena, w) catch {};
    }
};

// observe.test.ts:68 每条语句一个 span：语义约定的属性，失败时记错误状态
test "每条语句一个 span：操作名、库、语句、行数，失败时带错误" {
    var env = try fixture.seeded();
    defer env.deinit();
    const arena = env.arena();
    var tracer: Tracer = .{ .arena = arena };
    var spans = orm.executors.statementSpans(&tracer);
    const obs = orm.observe(env.db, io, &spans);
    _ = try chain.from(fixture.User).toList(obs, arena);
    try expect(std.meta.isError(chain.native("SELECT * FROM t_missing", .{}).rows(obs, arena)));
    try expectEqual(2, tracer.spans.items.len);
    const ok = tracer.spans.items[0];
    try expectEqualStrings("SELECT", ok.name);
    try expectEqualStrings("postgresql", ok.system);
    try expectEqual(3, ok.rows);
    try expect(std.mem.find(u8, ok.query_text, "FROM t_user") != null);
    try expect(tracer.spans.items[1].err != null);
}

// observe.test.ts:89 一个范围里同一条读 SQL 到 repeat 次报一次；范围外不计数
test "一个范围里同一条读 SQL 到 repeat 次报一次（N+1）；范围外不计数" {
    var env = try fixture.seeded();
    defer env.deinit();
    const arena = env.arena();
    var rep: Reporter = .{ .arena = arena };
    var watch = orm.executors.queryWatch(arena, &rep, .{ .repeat = 3, .slow_ms = 100_000 });
    var tracer: Tracer = .{ .arena = arena };
    var spans = orm.executors.statementSpans(&tracer);
    var both = orm.executors.hooks(.{ &spans, &watch });
    const obs = orm.observe(env.db, io, &both);
    const u = refs.user;
    watch.begin();
    for ([_]i64{ 1, 2, 3, 1, 2 }) |id| _ = try chain.from(fixture.User).where(.{u.id.eq(id)}).first(obs, arena);
    _ = try chain.from(fixture.User).count(obs, arena);
    watch.end();
    try expectEqual(1, rep.warnings.items.len);
    try expectEqual(3, rep.warnings.items[0].repeated.count);
    try expect(std.mem.find(u8, rep.warnings.items[0].repeated.sql, "WHERE t0.id = $1") != null);
    for ([_]i64{ 1, 2, 3, 1 }) |id| _ = try chain.from(fixture.User).where(.{u.id.eq(id)}).first(obs, arena);
    try expectEqual(1, rep.warnings.items.len);
    // 两个钩子都收到了
    try expectEqual(10, tracer.spans.items.len);
}

// observe.test.ts:109 慢查询：耗时到 slowMs 就报，不论在不在范围里
test "慢查询：耗时到 slow_ms 就报，不论在不在范围里" {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var rep: Reporter = .{ .arena = arena };
    var watch = orm.executors.queryWatch(arena, &rep, .{ .slow_ms = 50 });
    watch.onExecute(.{ .kind = .query, .sql = "SELECT 1", .params = &.{}, .rows = 1, .duration_ns = 80 * std.time.ns_per_ms, .err = null, .in_transaction = false });
    try expectEqual(1, rep.warnings.items.len);
    try expectEqualStrings("SELECT 1", rep.warnings.items[0].slow.sql);
    try expectEqual(80, rep.warnings.items[0].slow.duration_ms);
}

// observe.test.ts:123 慢的读语句带上执行计划（explain），写语句与 EXPLAIN 自己照常报
test "慢的读语句带上执行计划，写语句和 EXPLAIN 自己不取计划" {
    var env = try fixture.seeded();
    defer env.deinit();
    const arena = env.arena();
    var rep: Reporter = .{ .arena = arena };
    var watch = orm.executors.queryWatch(arena, &rep, .{ .slow_ms = 0, .explain = env.db });
    const obs = orm.observe(env.db, io, &watch);
    _ = try chain.from(fixture.User).where(.{refs.user.id.eq(1)}).toList(obs, arena);
    _ = try chain.update(fixture.User).set(.{ .age = @as(?i32, 31) }).where(.{refs.user.id.eq(1)}).execute(obs, arena);
    _ = try chain.native("EXPLAIN SELECT 1", .{}).rows(obs, arena);
    const w = rep.warnings.items;
    try expectEqual(3, w.len);
    try expect(w[0].slow.plan != null);
    try expect(std.mem.find(u8, w[0].slow.plan.?, "t_user") != null);
    try expect(w[1].slow.plan == null);
    try expect(w[2].slow.plan == null);
}

/// 记下执行了哪些语句的包装（看读写落在哪个库）
const Tagged = struct {
    db: *postgres.Db,
    hits: u32 = 0,
    pub const dialect = postgres.Db.dialect;
    pub fn query(self: *Tagged, arena: std.mem.Allocator, text: []const u8, params: []const orm.Value) ![]const []const orm.Value {
        self.hits += 1;
        return self.db.query(arena, text, params);
    }
    pub fn exec(self: *Tagged, arena: std.mem.Allocator, text: []const u8, params: []const orm.Value) !u64 {
        self.hits += 1;
        return self.db.exec(arena, text, params);
    }
    pub fn begin(self: *Tagged) !postgres.Tx {
        self.hits += 1;
        return self.db.begin();
    }
};

// replicas.test.ts:33 事务外的读按轮询分给从库
test "读写分离：事务外的读按轮询分给从库" {
    var env = try fixture.seeded();
    defer env.deinit();
    var primary: Tagged = .{ .db = env.db };
    var a: Tagged = .{ .db = env.db };
    var b: Tagged = .{ .db = env.db };
    var next: std.atomic.Value(usize) = .init(0);
    const replicas = [_]*Tagged{ &a, &b };
    const db = orm.replicated(&primary, &replicas, &next);
    for (0..3) |_| _ = try chain.from(fixture.User).find(db, env.arena(), 1);
    try expectEqual(0, primary.hits);
    try expectEqual(2, a.hits);
    try expectEqual(1, b.hits);
}

// replicas.test.ts:41 写入、事务里的读、usePrimary 走主库
test "读写分离：写入、事务里的读、usePrimary、带 RETURNING 的写入走主库" {
    var env = try fixture.seeded();
    defer env.deinit();
    const arena = env.arena();
    var primary: Tagged = .{ .db = env.db };
    var a: Tagged = .{ .db = env.db };
    var next: std.atomic.Value(usize) = .init(0);
    const replicas = [_]*Tagged{&a};
    const db = orm.replicated(&primary, &replicas, &next);
    const u = refs.user;
    _ = try chain.update(fixture.User).set(.{ .age = @as(?i32, 99) }).where(.{u.id.eq(1)}).execute(db, arena);
    try expectEqual(1, primary.hits);
    {
        var tx = try db.begin();
        defer tx.end();
        _ = try chain.from(fixture.User).find(&tx, arena, 1);
    }
    try expectEqual(2, primary.hits);
    _ = try chain.from(fixture.User).find(db.usePrimary(), arena, 1);
    try expectEqual(3, primary.hits);
    _ = try chain.insert(fixture.Company).values(.{ .name = "dave" }).returning(fixture.Company).execute(db, arena);
    try expectEqual(4, primary.hits);
    try expectEqual(0, a.hits);
}

// readonly.test.ts:40 只读的 Db 照常查询、开事务；类型上没有写方法
test "只读的执行器照常查询、开事务（事务也是只读的）；带上下文的也是" {
    var env = try fixture.seeded();
    defer env.deinit();
    const arena = env.arena();
    const reader = orm.readOnly(env.db);
    try expectEqual(3, (try chain.from(fixture.User).toList(reader, arena)).len);
    {
        var tx = try reader.begin();
        defer tx.end();
        try expectEqual(2, try chain.from(fixture.Company).count(&tx, arena));
        // 事务是只读的：绕过写法的写入在库里也写不进去
        try std.testing.expectError(error.ReadOnly, chain.native("DELETE FROM t_company", .{}).execute(&tx, arena));
    }
    try expectEqual(3, (try chain.from(fixture.User).toList(reader.with(.{ .user = "x" }), arena)).len);
}

// readonly.test.ts:75 绕过类型的写入在运行时报错
test "只读的执行器上直接发的写语句是 error.ReadOnly；原来的 Db 不受影响" {
    var env = try fixture.seeded();
    defer env.deinit();
    const arena = env.arena();
    const reader = orm.readOnly(env.db);
    try std.testing.expectError(error.ReadOnly, chain.native("DELETE FROM t_comment", .{}).execute(reader, arena));
    try std.testing.expectError(error.ReadOnly, chain.native("DELETE FROM t_comment RETURNING id", .{}).rows(reader, arena));
    try expectEqual(2, try chain.from(fixture.Comment).count(env.db, arena));
}

// live.test.ts:56 serializes by lock name until the transaction ends; notify reaches listeners after commit
test "咨询锁按名字排队到事务结束；NOTIFY 在提交以后到听的人那里" {
    var env = try fixture.open();
    defer env.deinit();
    const db = env.db;
    const arena = env.arena();
    {
        var first = try db.begin();
        defer first.end();
        try expect(try first.advisoryLock(arena, "report:2026-10", .{}));
        // 同名的锁别的事务拿不到，别的名字照常
        {
            var other = try db.begin();
            defer other.end();
            try expect(!try other.advisoryLock(arena, "report:2026-10", .{ .wait = false }));
            try expect(try other.advisoryLock(arena, "report:2026-11", .{ .wait = false }));
        }
    }
    {
        var again = try db.begin();
        defer again.end();
        try expect(try again.advisoryLock(arena, "report:2026-10", .{ .wait = false }));
    }

    var listener = try db.listen("eqts_evict");
    defer listener.deinit();
    const Got = struct { payload: [32]u8 = undefined, len: usize = 0, done: std.atomic.Value(bool) = .init(false) };
    var got: Got = .{};
    const th = try std.Thread.spawn(.{}, struct {
        fn run(l: *postgres.Listener, g: *Got) void {
            if (l.next()) |n| {
                g.len = @min(n.payload.len, g.payload.len);
                @memcpy(g.payload[0..g.len], n.payload[0..g.len]);
            }
            g.done.store(true, .release);
        }
    }.run, .{ &listener, &got });
    // 中途失败时先让等着的线程返回，再放掉连接
    errdefer {
        listener.stop();
        th.join();
    }
    {
        var tx = try db.begin();
        defer tx.end();
        try tx.notify(arena, "eqts_evict", "user:7");
        // 提交之前收不到
        io.sleep(.fromMilliseconds(100), .awake) catch {};
        try expect(!got.done.load(.acquire));
        try tx.commit();
    }
    th.join();
    try expectEqualStrings("user:7", got.payload[0..got.len]);
}
