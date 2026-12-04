//! 执行器的包装：观察每条语句（observe）、只读（readOnly）、读写分离（replicated）。
//! 都只依赖执行器接口（query / exec / begin / commit / rollback / end、`dialect`、`transactional`），包谁都行，也能叠着包：
//! `orm.observe(orm.readOnly(&db), io, &hook)`。带上下文的写在最外层：`.with(ctx)`。

const std = @import("std");
const orm = @import("orm.zig");
const Allocator = std.mem.Allocator;
const Value = orm.Value;

fn Deref(comptime T: type) type {
    return if (@typeInfo(T) == .pointer) @typeInfo(T).pointer.child else T;
}

/// 执行器 begin() 得到的事务类型
fn TxOf(comptime Db: type) type {
    const R = @typeInfo(@TypeOf(Deref(Db).begin)).@"fn".return_type.?;
    return @typeInfo(R).error_union.payload;
}

fn isTransactional(comptime T: type) bool {
    return @hasDecl(T, "transactional") and T.transactional;
}

// ───────── 观察 ─────────

/// 一条语句执行完（成功或失败）的记录。文字和参数是调用方的，只在钩子里有效
pub const ExecEvent = struct {
    kind: enum { query, exec },
    sql: []const u8,
    params: []const Value,
    /// 查询读到的行数、写入改到的行数；出错时是 0
    rows: u64,
    duration_ns: u64,
    err: ?anyerror,
    /// 在事务里
    in_transaction: bool,
};

/// 每条语句交给钩子：`hook.onExecute(ev)`（Hook 是自己的类型，放计数、日志、span …）。事务、保存点里的语句也经过它
pub fn Observed(comptime Inner: type, comptime Hook: type) type {
    return struct {
        inner: Inner,
        hook: *Hook,
        io: std.Io,

        const Self = @This();
        const by_ptr = @typeInfo(Inner) == .pointer;
        const Base = Deref(Inner);
        /// 不是事务的包装按值传（便宜的拷贝）；事务本身收指针（要改它的状态）
        const by_value = by_ptr or !isTransactional(Base);
        const Recv = if (by_value) Self else *Self;

        pub const dialect = Base.dialect;
        pub const transactional = isTransactional(Base);
        pub const read_only = @hasDecl(Base, "read_only") and Base.read_only;

        fn innerPtr(self: Recv) if (by_value) Inner else *Inner {
            return if (by_value) self.inner else &self.inner;
        }

        pub fn query(self: Recv, arena: Allocator, text: []const u8, params: []const Value) ![]const []const Value {
            const t0 = std.Io.Clock.awake.now(self.io);
            const rows = self.innerPtr().query(arena, text, params) catch |err| {
                self.report(.query, text, params, 0, t0, err);
                return err;
            };
            self.report(.query, text, params, rows.len, t0, null);
            return rows;
        }

        pub fn exec(self: Recv, arena: Allocator, text: []const u8, params: []const Value) !u64 {
            const t0 = std.Io.Clock.awake.now(self.io);
            const n = self.innerPtr().exec(arena, text, params) catch |err| {
                self.report(.exec, text, params, 0, t0, err);
                return err;
            };
            self.report(.exec, text, params, n, t0, null);
            return n;
        }

        fn report(self: Recv, kind: @FieldType(ExecEvent, "kind"), text: []const u8, params: []const Value, rows: u64, t0: std.Io.Timestamp, err: ?anyerror) void {
            const ns = t0.untilNow(self.io, .awake).nanoseconds;
            self.hook.onExecute(.{ .kind = kind, .sql = text, .params = params, .rows = rows, .duration_ns = @intCast(@max(ns, 0)), .err = err, .in_transaction = transactional });
        }

        pub fn begin(self: Recv) !Observed(TxOf(Base), Hook) {
            return .{ .inner = try self.innerPtr().begin(), .hook = self.hook, .io = self.io };
        }

        pub fn commit(self: Recv) !void {
            return self.innerPtr().commit();
        }

        pub fn rollback(self: Recv) !void {
            return self.innerPtr().rollback();
        }

        pub fn end(self: Recv) void {
            self.innerPtr().end();
        }

        /// 带上下文（租户等）
        pub fn with(self: Self, ctx: anytype) orm.Scoped(Self, @TypeOf(ctx), .{}) {
            if (!by_value) @compileError("call with(...) before observe on a transaction");
            return .{ .inner = self, .ctx = ctx };
        }
    };
}

/// 观察每条语句：`orm.observe(&db, io, &hook)`，hook 是有 `onExecute(*Hook, ExecEvent) void` 的值的指针
pub fn observe(db: anytype, io: std.Io, hook: anytype) Observed(@TypeOf(db), @typeInfo(@TypeOf(hook)).pointer.child) {
    return .{ .inner = db, .hook = hook, .io = io };
}

/// 几个钩子合成一个：`orm.observe(&db, io, &orm.executors.hooks(.{ &spans, &watch }))` —— 按顺序都调
pub fn Hooks(comptime T: type) type {
    return struct {
        list: T,
        pub fn onExecute(self: *@This(), ev: ExecEvent) void {
            inline for (@typeInfo(T).@"struct".field_names) |f| @field(self.list, f).onExecute(ev);
        }
    };
}

pub fn hooks(list: anytype) Hooks(@TypeOf(list)) {
    return .{ .list = list };
}

/// 一条语句的 span（OpenTelemetry 数据库语义约定的属性）：语句执行完才交出去，开始时刻是执行前的
pub const Span = struct {
    /// 操作名：语句的第一个词（SELECT / INSERT …）
    name: []const u8,
    /// db.system.name
    system: []const u8,
    /// db.query.text
    query_text: []const u8,
    /// db.response.returned_rows（查询）/ 改到的行数（写入）
    rows: u64,
    duration_ns: u64,
    /// 失败时是错误名（span 的状态是 error）
    err: ?[]const u8,
};

/// 把每条语句交给 tracer：`tracer.onSpan(span)`（接到 OpenTelemetry 或自己的追踪系统）
pub fn StatementSpans(comptime Tracer: type, comptime system: []const u8) type {
    return struct {
        tracer: *Tracer,
        pub fn onExecute(self: *@This(), ev: ExecEvent) void {
            self.tracer.onSpan(.{
                .name = firstWord(ev.sql),
                .system = system,
                .query_text = ev.sql,
                .rows = ev.rows,
                .duration_ns = ev.duration_ns,
                .err = if (ev.err) |e| @errorName(e) else null,
            });
        }
    };
}

pub fn statementSpans(tracer: anytype) StatementSpans(@typeInfo(@TypeOf(tracer)).pointer.child, "postgresql") {
    return .{ .tracer = tracer };
}

fn firstWord(text: []const u8) []const u8 {
    const t = std.mem.trimStart(u8, text, " \t\r\n(");
    const end = std.mem.findAny(u8, t, " \t\r\n(") orelse t.len;
    return t[0..end];
}

/// 查询的警告：一个范围里同一条读 SQL 反复执行（N+1）、慢查询（读语句带上执行计划）
pub const Warning = union(enum) {
    repeated: struct { sql: []const u8, count: u32 },
    slow: struct { sql: []const u8, duration_ms: u64, plan: ?[]const u8 },
};

/// 盯着查询的钩子（挂在 observe 上）：
/// - repeat：`begin()` 到 `end()` 之间同一条读 SQL（文字相同）执行到 repeat 次报一次；范围外不计数
/// - slow_ms：耗时到了就报（不论在不在范围里）；给了 explain（一个不被观察的执行器）时慢的读语句带上 EXPLAIN 的计划，
///   写语句和 EXPLAIN 自己不取计划。Report 是 `report(*Report, Warning)` 的类型；警告里的文字在 arena 里
pub fn QueryWatch(comptime Report: type, comptime Explain: type) type {
    return struct {
        arena: Allocator,
        report: *Report,
        repeat: u32 = 0,
        slow_ms: ?u64 = null,
        explain: Explain,
        counts: std.StringHashMapUnmanaged(u32) = .empty,
        active: bool = false,

        const Self = @This();

        /// 开始一个范围（一次请求、一个任务）
        pub fn begin(self: *Self) void {
            self.counts.clearRetainingCapacity();
            self.active = true;
        }

        pub fn end(self: *Self) void {
            self.active = false;
        }

        pub fn onExecute(self: *Self, ev: ExecEvent) void {
            const read = ev.kind == .query and isRead(ev.sql);
            if (self.active and self.repeat > 0 and read and ev.err == null) {
                const gop = self.counts.getOrPut(self.arena, ev.sql) catch return;
                if (!gop.found_existing) {
                    gop.key_ptr.* = self.arena.dupe(u8, ev.sql) catch return;
                    gop.value_ptr.* = 0;
                }
                gop.value_ptr.* += 1;
                if (gop.value_ptr.* == self.repeat) self.report.report(.{ .repeated = .{ .sql = gop.key_ptr.*, .count = self.repeat } });
            }
            if (self.slow_ms) |limit| if (ev.duration_ns / std.time.ns_per_ms >= limit) {
                const explainable = read and !std.ascii.startsWithIgnoreCase(std.mem.trimStart(u8, ev.sql, " \t\r\n"), "EXPLAIN");
                const plan = if (Explain != void and explainable) self.planOf(ev) else null;
                self.report.report(.{ .slow = .{ .sql = self.arena.dupe(u8, ev.sql) catch ev.sql, .duration_ms = ev.duration_ns / std.time.ns_per_ms, .plan = plan } });
            };
        }

        fn planOf(self: *Self, ev: ExecEvent) ?[]const u8 {
            const text = std.mem.concat(self.arena, u8, &.{ "EXPLAIN (FORMAT JSON) ", ev.sql }) catch return null;
            const rows = self.explain.query(self.arena, text, ev.params) catch return null;
            if (rows.len == 0 or rows[0].len == 0 or rows[0][0] != .text) return null;
            return rows[0][0].text;
        }
    };
}

/// `orm.executors.queryWatch(arena, &reporter, .{ .repeat = 3, .slow_ms = 1000, .explain = &db })`（explain 可以不给）
pub fn queryWatch(arena: Allocator, report: anytype, opts: anytype) QueryWatch(@typeInfo(@TypeOf(report)).pointer.child, if (@hasField(@TypeOf(opts), "explain")) @TypeOf(opts.explain) else void) {
    return .{
        .arena = arena,
        .report = report,
        .repeat = if (@hasField(@TypeOf(opts), "repeat")) opts.repeat else 0,
        .slow_ms = if (@hasField(@TypeOf(opts), "slow_ms")) opts.slow_ms else null,
        .explain = if (@hasField(@TypeOf(opts), "explain")) opts.explain else {},
    };
}

// ───────── 只读 ─────────

/// 只读的执行器：类型上声明 `read_only`，写入（insert / update / delete / save / forUpdate）是编译错误；
/// 绕过写法直接发的写语句（exec，或不是 SELECT / WITH 开头的查询）是 error.ReadOnly。
/// begin() 开的是只读事务（执行器有 beginOpts 时）
pub fn ReadOnly(comptime Inner: type) type {
    return struct {
        inner: Inner,

        const Self = @This();
        const by_ptr = @typeInfo(Inner) == .pointer;
        const Base = Deref(Inner);
        /// 不是事务的包装按值传（便宜的拷贝）；事务本身收指针（要改它的状态）
        const by_value = by_ptr or !isTransactional(Base);
        const Recv = if (by_value) Self else *Self;
        const BeginT = if (@hasDecl(Base, "beginOpts")) @typeInfo(@typeInfo(@TypeOf(Base.beginOpts)).@"fn".return_type.?).error_union.payload else TxOf(Base);

        pub const dialect = Base.dialect;
        pub const transactional = isTransactional(Base);
        pub const read_only = true;

        fn innerPtr(self: Recv) if (by_value) Inner else *Inner {
            return if (by_value) self.inner else &self.inner;
        }

        pub fn query(self: Recv, arena: Allocator, text: []const u8, params: []const Value) ![]const []const Value {
            if (!isRead(text)) return error.ReadOnly;
            return self.innerPtr().query(arena, text, params);
        }

        pub fn exec(_: Recv, _: Allocator, _: []const u8, _: []const Value) !u64 {
            return error.ReadOnly;
        }

        pub fn begin(self: Recv) !ReadOnly(BeginT) {
            if (@hasDecl(Base, "beginOpts")) return .{ .inner = try self.innerPtr().beginOpts(.{ .read_only = true }) };
            return .{ .inner = try self.innerPtr().begin() };
        }

        pub fn commit(self: Recv) !void {
            return self.innerPtr().commit();
        }

        pub fn rollback(self: Recv) !void {
            return self.innerPtr().rollback();
        }

        pub fn end(self: Recv) void {
            self.innerPtr().end();
        }

        pub fn with(self: Self, ctx: anytype) orm.Scoped(Self, @TypeOf(ctx), .{}) {
            if (!by_value) @compileError("call with(...) before readOnly on a transaction");
            return .{ .inner = self, .ctx = ctx };
        }
    };
}

pub fn readOnly(db: anytype) ReadOnly(@TypeOf(db)) {
    return .{ .inner = db };
}

/// 读语句：SELECT / WITH / EXPLAIN / SHOW / VALUES 开头（大小写不分）
pub fn isRead(text: []const u8) bool {
    const t = std.mem.trimStart(u8, text, " \t\r\n(");
    inline for (.{ "SELECT", "WITH", "EXPLAIN", "SHOW", "VALUES", "FETCH" }) |kw| {
        if (t.len >= kw.len and std.ascii.eqlIgnoreCase(t[0..kw.len], kw)) return true;
    }
    return false;
}

// ───────── 换表名 ─────────

/// 换表名：发出去的每条语句里，整词匹配的表名换成另一个（前面已经有 `schema.` 的不换）。同一个实体、同样的查询代码，
/// 读写的是归档表 / 另一个 schema 里的表；导航、子查询、建删表（orm.ddl）都跟着换。字符串里的同名词也会被换
/// （tableExists 靠它）。pairs 是编译期的 `原表名 → 新名字`
pub fn Mapped(comptime Inner: type, comptime pairs: []const [2][]const u8) type {
    return struct {
        inner: Inner,

        const Self = @This();
        const by_ptr = @typeInfo(Inner) == .pointer;
        const Base = Deref(Inner);
        /// 不是事务的包装按值传（便宜的拷贝）；事务本身收指针（要改它的状态）
        const by_value = by_ptr or !isTransactional(Base);
        const Recv = if (by_value) Self else *Self;

        pub const dialect = Base.dialect;
        pub const transactional = isTransactional(Base);
        pub const read_only = @hasDecl(Base, "read_only") and Base.read_only;

        fn innerPtr(self: Recv) if (by_value) Inner else *Inner {
            return if (by_value) self.inner else &self.inner;
        }

        pub fn query(self: Recv, arena: Allocator, text: []const u8, params: []const Value) ![]const []const Value {
            return self.innerPtr().query(arena, try rewrite(arena, text, pairs), params);
        }

        pub fn exec(self: Recv, arena: Allocator, text: []const u8, params: []const Value) !u64 {
            return self.innerPtr().exec(arena, try rewrite(arena, text, pairs), params);
        }

        pub fn begin(self: Recv) !Mapped(TxOf(Base), pairs) {
            return .{ .inner = try self.innerPtr().begin() };
        }

        pub fn commit(self: Recv) !void {
            return self.innerPtr().commit();
        }

        pub fn rollback(self: Recv) !void {
            return self.innerPtr().rollback();
        }

        pub fn end(self: Recv) void {
            self.innerPtr().end();
        }

        pub fn with(self: Self, ctx: anytype) orm.Scoped(Self, @TypeOf(ctx), .{}) {
            if (!by_value) @compileError("call with(...) before mapTables on a transaction");
            return .{ .inner = self, .ctx = ctx };
        }
    };
}

/// `orm.mapTables(&db, .{ .{ Post, "t_post_old" } })`
pub fn mapTables(db: anytype, comptime map: anytype) Mapped(@TypeOf(db), pairsOf(map)) {
    return .{ .inner = db };
}

/// 把这些实体的表放到另一个 schema 下：`orm.inSchema(&db, "archive", .{ Order, Customer })`（再包一层可以把其中几张放到别处）
pub fn inSchema(db: anytype, comptime schema: []const u8, comptime entities: anytype) Mapped(@TypeOf(db), schemaPairs(schema, entities)) {
    return .{ .inner = db };
}

fn pairsOf(comptime map: anytype) []const [2][]const u8 {
    comptime {
        var out: []const [2][]const u8 = &.{};
        for (@typeInfo(@TypeOf(map)).@"struct".field_names) |i| {
            const p = @field(map, i);
            if (@TypeOf(p[0]) != type or !@hasDecl(p[0], "table")) @compileError("mapTables: each item is .{ Entity, \"new_table\" }");
            out = out ++ &[_][2][]const u8{.{ p[0].table, p[1] }};
        }
        return out;
    }
}

fn schemaPairs(comptime schema: []const u8, comptime entities: anytype) []const [2][]const u8 {
    comptime {
        var out: []const [2][]const u8 = &.{};
        for (@typeInfo(@TypeOf(entities)).@"struct".field_names) |i| {
            const E = @field(entities, i);
            out = out ++ &[_][2][]const u8{.{ E.table, schema ++ "." ++ E.table }};
        }
        return out;
    }
}

fn isWord(ch: u8) bool {
    return std.ascii.isAlphanumeric(ch) or ch == '_';
}

/// 整词替换表名；前面是 `.` 的（已经带 schema、或是别名.列）不换
fn rewrite(arena: Allocator, text: []const u8, comptime pairs: []const [2][]const u8) ![]const u8 {
    if (pairs.len == 0) return text;
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    var changed = false;
    while (i < text.len) {
        if (isWord(text[i]) and (i == 0 or !isWord(text[i - 1]))) {
            var j = i;
            while (j < text.len and isWord(text[j])) j += 1;
            const word = text[i..j];
            const after_dot = i > 0 and text[i - 1] == '.';
            const to: ?[]const u8 = if (after_dot) null else inline for (pairs) |p| {
                if (std.mem.eql(u8, word, p[0])) break p[1];
            } else null;
            if (to) |t| {
                try out.appendSlice(arena, t);
                changed = true;
            } else try out.appendSlice(arena, word);
            i = j;
            continue;
        }
        try out.append(arena, text[i]);
        i += 1;
    }
    return if (changed) out.items else text;
}

// ───────── 读写分离 ─────────

/// 读写分离：事务外的读语句按轮询分给从库，写入、事务（begin 之后的全部）、usePrimary() 走主库。
/// 从库要是同一种库（方言不同是编译错误）。轮询的计数在调用方给的原子量里（并发的请求共用一个）
pub fn Replicated(comptime Primary: type, comptime Replica: type) type {
    if (Deref(Replica).dialect != Deref(Primary).dialect) @compileError("read replicas must use the same dialect as the primary (" ++ @tagName(Deref(Primary).dialect) ++ "), got " ++ @tagName(Deref(Replica).dialect));
    if (@typeInfo(Primary) != .pointer or @typeInfo(Replica) != .pointer) @compileError("replicated: pass the primary and the replicas as pointers (&db)");
    return struct {
        primary: Primary,
        replicas: []const Replica,
        next: *std.atomic.Value(usize),

        const Self = @This();
        pub const dialect = Deref(Primary).dialect;

        pub fn query(self: Self, arena: Allocator, text: []const u8, params: []const Value) ![]const []const Value {
            if (self.replicas.len == 0 or !isRead(text)) return self.primary.query(arena, text, params);
            const i = self.next.fetchAdd(1, .monotonic) % self.replicas.len;
            return self.replicas[i].query(arena, text, params);
        }

        pub fn exec(self: Self, arena: Allocator, text: []const u8, params: []const Value) !u64 {
            return self.primary.exec(arena, text, params);
        }

        /// 事务在主库上（里面的读也是）
        pub fn begin(self: Self) !TxOf(Primary) {
            return self.primary.begin();
        }

        /// 这一次的读也走主库（刚写完就要读到的地方）
        pub fn usePrimary(self: Self) Primary {
            return self.primary;
        }

        pub fn with(self: Self, ctx: anytype) orm.Scoped(Self, @TypeOf(ctx), .{}) {
            return .{ .inner = self, .ctx = ctx };
        }
    };
}

/// `orm.replicated(&primary, &[_]*Db{ &a, &b }, &counter)`：replicas 是切片或指向数组的指针
pub fn replicated(primary: anytype, replicas: anytype, next: *std.atomic.Value(usize)) Replicated(@TypeOf(primary), ElemOf(@TypeOf(replicas))) {
    return .{ .primary = primary, .replicas = replicas, .next = next };
}

fn ElemOf(comptime T: type) type {
    const p = @typeInfo(T).pointer;
    return switch (p.size) {
        .slice => p.child,
        .one => @typeInfo(p.child).array.child,
        else => @compileError("replicated: give the replicas as a slice"),
    };
}

test "换表名：整词、带 schema 的不再换" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const pairs = comptime &[_][2][]const u8{ .{ "t_post", "t_post_old" }, .{ "t_order", "archive.t_order" } };
    try std.testing.expectEqualStrings("SELECT t0.id FROM t_post_old t0 WHERE t0.t_post_id = 1 AND x.t_post = 2", try rewrite(arena_state.allocator(), "SELECT t0.id FROM t_post t0 WHERE t0.t_post_id = 1 AND x.t_post = 2", pairs));
    try std.testing.expectEqualStrings("FROM archive.t_order JOIN hot.t_order", try rewrite(arena_state.allocator(), "FROM t_order JOIN hot.t_order", pairs));
}

test "读语句的判断" {
    try std.testing.expect(isRead(" select 1"));
    try std.testing.expect(isRead("WITH RECURSIVE t AS (SELECT 1) SELECT * FROM t"));
    try std.testing.expect(!isRead("INSERT INTO t VALUES (1)"));
    try std.testing.expect(!isRead("DELETE FROM t"));
}
