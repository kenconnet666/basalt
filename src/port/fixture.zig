//! 移植自 easy-query-ts `packages/test/src/fixture.ts`（提交 817d60b）：各用例共用的实体、种子数据和实库环境。
//!
//! 和原版的对应：列名、表名、种子数据一致（字段用 snake_case）。原版里写在 Db 上的拦截器，这边是实体上的声明（用户定：
//! 规则写在实体上），所以只有某个用例要的规则写成同一张表的另一个实体（`Adults*`、`Filled*`）。
//! 还没做的关系（直达关系、任意条件的关系、oneOfMany、复合外键）和扩展列类型的 t_ext 表跟着对应的批次加（docs/tests.md）。
//!
//! 实库：环境变量 BASALT_PG_URL（zig build test-sql 从 .local/db.env 读来），没有就跳过。表建在 basalt_port schema 里，
//! 第一次用时重建；每个用例开头清空全部表、主键从 1 起（同原版「每个用例一个新库」）。

const std = @import("std");
const orm = @import("../orm/orm.zig");
const sql = @import("../orm/sql.zig");
const postgres = @import("../orm/postgres.zig");
const chain = @import("../orm/chain.zig");
const testing = @import("../orm/testing.zig");
const refs = @import("refs.zig");

const Allocator = std.mem.Allocator;

// ───────── 实体 ─────────

pub const Company = struct {
    id: i64,
    name: []const u8,

    pub const table = "t_company";
    pub const relations = .{
        .users = orm.many(User, .id, .company_id),
    };
};

pub const Attrs = struct { tags: []const []const u8 = &.{} };

pub const User = struct {
    id: i64,
    name: []const u8,
    age: ?i32,
    company_id: ?i64,
    attrs: Attrs,
    created_at: orm.DateTime,

    pub const table = "t_user";
    pub const relations = .{
        .company = orm.one(Company, .company_id, .id),
        .posts = orm.many(Post, .id, .user_id),
        .roles = orm.manyToMany(Role, .{ .through = UserRole, .from = .id, .through_from = .user_id, .through_to = .role_id, .to = .id }),
    };
};

pub const Amount = orm.Decimal(12, 2);

pub const Post = struct {
    id: i64,
    user_id: i64,
    title: []const u8,
    amount: Amount,

    pub const table = "t_post";
    pub const relations = .{
        .user = orm.one(User, .user_id, .id),
        .comments = orm.many(Comment, .id, .post_id),
    };
};

pub const Comment = struct {
    id: i64,
    post_id: i64,
    body: []const u8,

    pub const table = "t_comment";
    pub const relations = .{
        .post = orm.one(Post, .post_id, .id),
    };
};

/// 多对多：角色，经 UserRole 中间表与用户相连
pub const Role = struct {
    id: i64,
    name: []const u8,

    pub const table = "t_role";
    pub const relations = .{
        .users = orm.manyToMany(User, .{ .through = UserRole, .from = .id, .through_from = .role_id, .through_to = .user_id, .to = .id }),
    };
};

pub const UserRole = struct {
    user_id: i64,
    role_id: i64,

    pub const table = "t_user_role";
    pub const primary_key = .{ .user_id, .role_id };
};

/// 复合主键：成员以 (tenant_id, id) 为主键；笔记按这一对列引用成员（复合外键的关系在 P3 加）
pub const Member = struct {
    tenant_id: i32,
    id: i32,
    name: []const u8,

    pub const table = "t_member";
    pub const primary_key = .{ .tenant_id, .id };
    pub const generated = .{};
};

pub const Note = struct {
    id: i64,
    tenant_id: i32,
    member_id: i32,
    body: []const u8,

    pub const table = "t_note";
};

/// 自关联的树：部门的上级是另一个部门（descendantsOf、ancestorsOf、toTree 的用例）
pub const Dept = struct {
    id: i64,
    parent_id: ?i64,
    name: []const u8,

    pub const table = "t_dept";
    pub const generated = .{};
    pub const tree = .{ .parent = .parent_id };
    pub const relations = .{
        .parent = orm.one(Dept, .parent_id, .id),
        .children = orm.many(Dept, .id, .parent_id),
    };
};

/// 凯撒位移 13：确定性的「加密」，测透明加解密用。列类型自己声明编解码（orm/types.zig 的约定），
/// 库里存密文；和同类型的值比较时参数也先加密
pub const Secret = struct {
    text: []const u8,

    pub const column_type = .{ .postgres = "text", .mysql = "varchar(255)" };

    pub fn toSql(s: Secret, arena: Allocator) !orm.Value {
        return .{ .text = try rot13(arena, s.text) };
    }

    pub fn fromSql(v: orm.Value, arena: Allocator) !Secret {
        if (v != .text) return error.TypeMismatch;
        return .{ .text = try rot13(arena, v.text) };
    }

    fn rot13(arena: Allocator, s: []const u8) ![]const u8 {
        const out = try arena.dupe(u8, s);
        for (out) |*ch| ch.* = switch (ch.*) {
            'a'...'z' => 'a' + (ch.* - 'a' + 13) % 26,
            'A'...'Z' => 'A' + (ch.* - 'A' + 13) % 26,
            else => ch.*,
        };
        return out;
    }
};

pub const DocStatus = enum { draft, published };

/// 用到全部列规则的实体：逻辑删除（布尔列）、乐观锁、插入时的默认值、更新时填值、库里的默认值、枚举、透明加密。
/// 原版还有「只插入」的 created_by（P4）
pub const Doc = struct {
    id: i64,
    title: []const u8,
    status: DocStatus,
    deleted: bool,
    version: i32,
    created_by: []const u8,
    token: []const u8,
    updated_at: ?orm.DateTime,
    secret: Secret,

    pub const table = "t_doc";
    pub const soft_delete = "deleted";
    pub const optimistic_lock = .version;
    pub const db_defaults = .{ .status = "'draft'" };
    pub const on_insert = .{ .token = defaultToken };
    pub const on_update = .{ .updated_at = touchedAt };

    fn defaultToken() []const u8 {
        return "tok";
    }

    fn touchedAt() orm.DateTime {
        return orm.DateTime.parse("2026-05-06T07:08:09.000Z") catch unreachable;
    }
};

// 原版写在 Db 上、只给一个用例用的拦截器：这边是同一组表的另一组实体，规则写在实体上。

/// suite.ts「applies filters to the root, joins, subqueries, toList and writes」的 adults 拦截器：只看成年用户
pub const AdultsUser = struct {
    id: i64,
    name: []const u8,
    age: ?i32,
    company_id: ?i64,

    pub const table = "t_user";
    pub const data_scope = .{refs.adults_user_self.age.ge(18)};
    pub const relations = .{
        .posts = orm.many(AdultsPost, .id, .user_id),
    };
};

pub const AdultsPost = struct {
    id: i64,
    user_id: i64,
    title: []const u8,

    pub const table = "t_post";
    pub const relations = .{
        .user = orm.one(AdultsUser, .user_id, .id),
    };
};

pub const AdultsCompany = struct {
    id: i64,
    name: []const u8,

    pub const table = "t_company";
    pub const relations = .{
        .users = orm.many(AdultsUser, .id, .company_id),
    };
};

/// suite.ts「fills values before insert and update」：插入时没给 age 就填 1
pub const FilledUser = struct {
    id: i64,
    name: []const u8,
    age: ?i32,
    company_id: ?i64,
    attrs: Attrs,
    created_at: orm.DateTime,

    pub const table = "t_user";
    pub const on_insert = .{ .age = defaultAge };

    fn defaultAge() i32 {
        return 1;
    }
};

/// 同上：更新时把 title 写成 touched（原版的 touch('title', …)）
pub const FilledPost = struct {
    id: i64,
    user_id: i64,
    title: []const u8,
    amount: Amount,

    pub const table = "t_post";
    pub const on_update = .{ .title = touched };

    fn touched() []const u8 {
        return "touched";
    }
};

/// pg/test/functions.test.ts：JSON 列上的 PG 函数（数据用 SQL 写进去，键有哪些由用例控制）
pub const FnItem = struct {
    id: i32,
    name: []const u8,
    attrs: FnAttrs,

    pub const table = "t_fn_item";
    pub const generated = .{};
};

pub const FnAttrs = struct { a: ?i64 = null, b: ?i64 = null, c: ?i64 = null };

/// pg/test/pglite-types.test.ts：小数、日期、时刻列，参数在 CASE、GROUP BY 里的类型
pub const Item = struct {
    id: i32,
    name: []const u8,
    price: orm.Decimal(10, 2),
    stock: i32,
    day: orm.Date,
    at: orm.DateTime,

    pub const table = "t_item";
    pub const generated = .{};
};

// packages/test/test 下的文件自己定义的实体（只断言 SQL 文字，不在实库上用）。

/// sqlite.tenant.test.ts：租户条件
pub const TenantOrder = struct {
    id: i64,
    tenant_id: i32,
    customer_id: i32,

    pub const table = "t_order";
    pub const tenant = .tenant_id;
    pub const relations = .{
        .customer = orm.one(TenantCustomer, .customer_id, .id),
    };
};

pub const TenantCustomer = struct {
    id: i32,
    tenant_id: i32,
    name: []const u8,

    pub const table = "t_customer";
    pub const generated = .{};
    pub const tenant = .tenant_id;
    pub const relations = .{
        .orders = orm.many(TenantOrder, .id, .customer_id),
    };
};

/// interceptor-toggles.test.ts：租户、布尔软删除，和只给改、删加的条件（原版的 writeGuard 拦截器）
pub const GuardCustomer = struct {
    id: i32,
    tenant_id: i32,
    owner_id: i32,
    deleted: bool,

    pub const table = "t_guard_customer";
    pub const generated = .{};
    pub const tenant = .tenant_id;
    pub const soft_delete = "deleted";
    pub const data_scope = .{
        .select = .{},
        .update = .{refs.guard_customer_self.owner_id.gt(0)},
        .delete = .{refs.guard_customer_self.owner_id.gt(0)},
    };
};

// ───────── 实库环境 ─────────

/// 一个用例的环境：连接池（search_path 是 basalt_port）和一个 arena（结果、字符串都在里面，用例结束一起释放）。
/// 连接池是整个测试进程共用的（每个用例新建一个要重新认证 4 条连接，整套慢一倍多），用例结束不关
pub const Env = struct {
    db: *postgres.Db,
    arena_state: std.heap.ArenaAllocator,

    pub fn arena(env: *Env) Allocator {
        return env.arena_state.allocator();
    }

    pub fn deinit(env: *Env) void {
        env.arena_state.deinit();
    }

    /// 直接执行一句不带参数的 SQL（建表、清表、把坏数据写进库里这类测试准备）
    pub fn exec(env: *Env, text: []const u8) !void {
        _ = try env.db.pool.exec(text, .{});
    }
};

/// 只断言 SQL 文字的用例：按 PG 渲染（ctx 是执行器的上下文，租户等从这里取值），比较 SQL 和参数。
/// 移植的用例只做 PG（用户定），不渲染 MySQL
pub fn expectSql(q: anytype, ctx: anytype, expected: []const u8, params: []const orm.Value) !void {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    var fake: testing.FakeDb = .{};
    const st = try q.render(fake.with(ctx), arena_state.allocator());
    try std.testing.expectEqualStrings(expected, st.sql);
    try std.testing.expectEqualDeep(params, st.params);
}

/// 记下执行过的语句的执行器（原版的 TestEnv.statements）：包着连接池，语句文字在调用给的 arena 里
pub const Recorder = struct {
    db: *postgres.Db,
    statements: std.ArrayList([]const u8) = .empty,

    pub const dialect = postgres.Db.dialect;

    pub fn query(r: *Recorder, arena: Allocator, text: []const u8, params: []const orm.Value) ![]const []const orm.Value {
        try r.statements.append(arena, text);
        return r.db.query(arena, text, params);
    }

    pub fn exec(r: *Recorder, arena: Allocator, text: []const u8, params: []const orm.Value) !u64 {
        try r.statements.append(arena, text);
        return r.db.exec(arena, text, params);
    }
};

/// 建的表：同一张表只建一次（变体实体共用表），按声明顺序
const tables = blk: {
    var out: []const type = &.{};
    for (@typeInfo(@This()).@"struct".decl_names) |name| {
        const E = @field(@This(), name);
        if (@TypeOf(E) != type or @typeInfo(E) != .@"struct" or !@hasDecl(E, "table")) continue;
        const seen = for (out) |T| {
            if (std.mem.eql(u8, T.table, E.table)) break true;
        } else false;
        if (!seen) out = out ++ &[_]type{E};
    }
    break :blk out;
};

const truncate_all = blk: {
    var s: []const u8 = "TRUNCATE ";
    for (tables, 0..) |E, i| s = s ++ (if (i > 0) ", " else "") ++ E.table;
    break :blk s ++ " RESTART IDENTITY";
};

/// 整个测试进程共用的连接池：第一次用时连上、重建 schema 和表，进程结束时随进程释放。
/// 分配在 smp_allocator 上：放在 testing.allocator 上会被第一个用例当成泄漏
var shared: ?postgres.Db = null;

fn sharedDb() !*postgres.Db {
    if (shared) |*db| return db;
    const gpa = std.heap.smp_allocator;
    const url = std.testing.environ.getAlloc(gpa, "BASALT_PG_URL") catch |err| switch (err) {
        error.EnvironmentVariableMissing => return error.SkipZigTest,
        else => return err,
    };
    defer gpa.free(url);
    var startup = std.StringHashMap([]const u8).init(gpa);
    defer startup.deinit();
    try startup.put("search_path", "basalt_port");
    // 并发事务的用例要几条连接同时开着
    var db = try postgres.Db.initUri(std.testing.io, gpa, url, .{ .size = 4, .auth = .{ .startup_parameters = startup } });
    errdefer db.deinit();
    _ = try db.pool.exec("DROP SCHEMA IF EXISTS basalt_port CASCADE", .{});
    _ = try db.pool.exec("CREATE SCHEMA basalt_port", .{});
    inline for (tables) |E| _ = try db.pool.exec(sql.createTable(E, .postgres), .{});
    shared = db;
    return &shared.?;
}

/// 空库（表都在、都是空的、主键从 1 起）。没有连接串时 error.SkipZigTest
pub fn open() !Env {
    const db = try sharedDb();
    _ = try db.pool.exec(truncate_all, .{});
    return .{ .db = db, .arena_state = .init(std.testing.allocator) };
}

/// 两家公司、三个用户（一个没有公司）、四篇帖子、两条评论（同 fixture.ts 的 seed）
pub fn seeded() !Env {
    var env = try open();
    errdefer env.deinit();
    const db = env.db;
    const arena = env.arena();
    const acme = try chain.insert(Company).values(.{ .name = "acme" }).returnId(db, arena);
    _ = try chain.insert(Company).values(.{ .name = "globex" }).execute(db, arena);
    const t = try orm.DateTime.parse("2026-01-02T03:04:05.006Z");
    const alice = try chain.insert(User).values(.{ .name = "alice", .age = @as(?i32, 30), .company_id = @as(?i64, acme), .attrs = Attrs{ .tags = &.{"vip"} }, .created_at = t }).returnId(db, arena);
    const bob = try chain.insert(User).values(.{ .name = "bob", .age = @as(?i32, null), .company_id = @as(?i64, acme), .attrs = Attrs{}, .created_at = t }).returnId(db, arena);
    _ = try chain.insert(User).values(.{ .name = "carol", .age = @as(?i32, 17), .company_id = @as(?i64, null), .attrs = Attrs{}, .created_at = t }).execute(db, arena);
    const posts = [_]struct { user_id: i64, title: []const u8, amount: Amount }{
        .{ .user_id = alice, .title = "orm tips", .amount = try Amount.parse("10.50") },
        .{ .user_id = alice, .title = "sql 100%", .amount = try Amount.parse("2000.00") },
        .{ .user_id = bob, .title = "orm_v2", .amount = try Amount.parse("1.25") },
        .{ .user_id = bob, .title = "hello", .amount = try Amount.parse("3.00") },
    };
    _ = try chain.insert(Post).values(@as([]const @TypeOf(posts[0]), &posts)).execute(db, arena);
    const comments = [_]struct { post_id: i64, body: []const u8 }{ .{ .post_id = 1, .body = "nice" }, .{ .post_id = 1, .body = "thanks" } };
    _ = try chain.insert(Comment).values(@as([]const @TypeOf(comments[0]), &comments)).execute(db, arena);
    return env;
}

/// 多对多的用例用：alice 是 admin + dev，bob 是 dev，carol 没有角色（同 suite.ts 的 withRoles）
pub fn withRoles() !Env {
    var env = try seeded();
    errdefer env.deinit();
    const roles = [_]struct { name: []const u8 }{ .{ .name = "admin" }, .{ .name = "dev" }, .{ .name = "ops" } };
    _ = try chain.insert(Role).values(@as([]const @TypeOf(roles[0]), &roles)).execute(env.db, env.arena());
    const links = [_]UserRole{ .{ .user_id = 1, .role_id = 1 }, .{ .user_id = 1, .role_id = 2 }, .{ .user_id = 2, .role_id = 2 } };
    _ = try chain.insert(UserRole).values(@as([]const UserRole, &links)).execute(env.db, env.arena());
    return env;
}
