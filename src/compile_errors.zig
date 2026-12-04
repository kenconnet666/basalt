//! 编译报错用例：`zig build test-errors` 把每段（`// case:` 开头）拼上这里的开头单独编译，要求编译失败、报错里有 `// error:` 那一段
//! （规则见 tools/check.zig）。常见的写错都要有一段，报错要说清楚是哪个字段、该怎么改。这个文件本身不编译。
const std = @import("std");
const chain = @import("orm/chain.zig");
const orm = @import("orm/orm.zig");
const testing = @import("orm/testing.zig");
const refs = @import("orm/refs.zig");
const s = @import("orm/schema.zig");
const http = @import("basalt.zig").http;

/// HTTP：路由表编译一遍（处理一个请求，把分发和参数注入都分析到）
fn sinkRoutes(comptime routes: anytype) void {
    const App = struct {};
    var app: App = .{};
    var req: http.Request = .init(std.heap.page_allocator, .GET, "/", "");
    _ = http.Router(App, void, routes).handle(&app, &req);
}
const u = refs.user;
const p = u.posts().it;

/// 查询：走一遍 toList（连 include 的第二条查询一起分析）
fn sink(q: anytype) void {
    var db: testing.FakeDb = .{ .responses = &.{} };
    _ = q.toList(&db, std.heap.page_allocator) catch {};
}

/// 写入：渲染一遍（规划模板）
fn sinkWrite(q: anytype) void {
    _ = q.render(.postgres, std.heap.page_allocator) catch {};
}

// case: 比较的类型不对
// error: column type ?i32 is not comparable with
test { sink(chain.from(s.User).where(.{u.age.eq("x")})); }

// case: LIKE 用在数字列上（数字列没有这个方法）
// error: no field or member function named 'like'
test { sink(chain.from(s.User).where(.{u.age.like("1%")})); }

// case: 条件的位置放了一列
// error: is not a condition (missing .eq / .gt / .any
test { sink(chain.from(s.User).where(.{u.age})); }

// case: 一对多的元素用在了 any / toList 外面
// error: column refers to scope '/posts' which is not part of this statement
test { sink(chain.from(s.User).where(.{p.score.gt(1)})); }

// case: toList 的条件里引用外层的列（第二条查询里没有外层；移植自 easy-query-ts suite.ts:359）
// error: not part of this statement
test { sink(chain.from(s.User).select(struct { posts: []const struct { title: []const u8 } }, .{ .posts = u.posts().where(.{p.title.eq(u.name)}).toList(.{}) })); }

// case: orderBy 里放了条件
// error: orderBy items must be columns, .asc() or .desc()
test { sink(chain.from(s.User).orderBy(.{u.age.gt(1)})); }

// case: 导航不存在（Zig 自己的报错，编辑器里也会标红）
// error: no field or member function named 'owner'
test { sink(chain.from(s.User).where(.{u.company().owner().name.eq("x")})); }

// case: select 的结果类型里有映射没给、根表也没有的字段
// error: nickname is not in the select mapping and orm.schema.User has no column with that name
test { sink(chain.from(s.User).select(struct { id: i64, nickname: []const u8 }, .{})); }

// case: 可能为 NULL 却声明成非可空
// error: company is []const u8 but the value may be NULL (?[]const u8); declare it as ?[]const u8
test { sink(chain.from(s.User).select(struct { company: []const u8 }, .{ .company = u.company().name })); }

// case: 映射里多了结果类型没有的字段
// error: has no field 'company' (it is in the select mapping)
test { sink(chain.from(s.User).select(struct { id: i64 }, .{ .company = u.company().name })); }

// case: 结果字段的类型和列对不上
// error: id is []const u8 but the value is i64
test { sink(chain.from(s.User).select(struct { id: []const u8 }, .{})); }

// case: toList 给了不是切片的字段
// error: posts gets a toList(...); declare it as []const SomeView
test { sink(chain.from(s.User).select(struct { posts: i64 }, .{ .posts = u.posts().toList(.{}) })); }

// case: toList 的元素类型里有子表没有的列
// error: nope is not in the select mapping and orm.schema.Post has no column with that name
test { sink(chain.from(s.User).select(struct { id: i64, posts: []const struct { nope: i64 } }, .{ .posts = u.posts().toList(.{}) })); }

// case: 嵌套对象的外键可空，却把对象声明成非可空
// error: the relation 'company' may find no row; declare it as ?
test { sink(chain.from(s.User).select(struct { company: struct { name: []const u8 } }, .{})); }

// case: 分组查询里 select 了不在 groupBy、也不在聚合里的列
// error: select field 'title': title must be in groupBy(...) or inside an aggregate
test { sink(chain.from(s.Post).groupBy(.{refs.post.user_id}).select(struct { title: []const u8, n: i64 }, .{ .n = chain.count() })); }

// case: sum 用在文本列上（文本列没有这个方法）
// error: no field or member function named 'sum'
test { sink(chain.from(s.Post).groupBy(.{refs.post.user_id}).select(struct { user_id: i64, t: ?i64 }, .{ .t = refs.post.title.sum() })); }

// case: 聚合结果可能为 NULL（没有行时），却声明成非可空
// error: best is i32 but the value may be NULL (?i32)
test { sink(chain.from(s.User).select(struct { best: i32 }, .{ .best = u.posts().max(p.score) })); }

// case: insert 写了不存在的列
// error: schema.User has no column 'nope'
test { sinkWrite(chain.insert(s.User).values(.{ .nope = @as(i64, 1) })); }

// case: insert 的值类型不对
// error: schema.User.name: column type []const u8 is not comparable with
test { sinkWrite(chain.insert(s.User).values(.{ .name = @as(i64, 1) })); }

// case: 字符串函数用在数字列上
// error: no field or member function named 'lower'
test { sink(chain.from(s.User).where(.{u.age.lower().eq("x")})); }

// case: 文本函数的结果和数字比较
// error: column type []const u8 is not comparable with
test { sink(chain.from(s.User).where(.{u.name.trim().eq(1)})); }

// case: 窗口函数放进 groupBy
// error: window functions are only allowed in select and orderBy, not in groupBy
test { sink(chain.from(s.Post).groupBy(.{chain.rowNumber().over(.{}, .{})})); }

// case: left join 的列放进非可空字段
// error: title is []const u8 but the value may be NULL (?[]const u8); declare it as ?[]const u8
test {
    const j = refs.post.as("j");
    sink(chain.from(s.User).leftJoin(j, .{j.user_id.eq(u.id)}).select(struct { title: []const u8 }, .{ .title = j.title }));
}

// case: join 根上的引用（没有别名）
// error: a joined table needs its own name: refs.post.as("p")
test { sink(chain.from(s.User).innerJoin(refs.post, .{refs.post.user_id.eq(u.id)})); }

// case: 同一个别名 join 两次
// error: table name 'j' is joined twice
test {
    const j = refs.post.as("j");
    sink(chain.from(s.User).innerJoin(j, .{j.user_id.eq(u.id)}).leftJoin(j, .{j.user_id.eq(u.id)}));
}

// case: join 没有 ON（也是 easy-query-ts suite.ts:3880 的一半）
// error: join 'j' needs an ON condition
test { sink(chain.from(s.User).innerJoin(refs.post.as("j"), .{})); }

// case: ON 里从还没 join 的表导航
// error: the ON condition of join 'j' navigates from 'j', which is not joined yet
test {
    const j = refs.post.as("j");
    sink(chain.from(s.User).innerJoin(j, .{j.user().name.eq("x")}));
}

// case: upsert 覆盖了没插入的列
// error: merge: column 'city' is not in values(...)
test { sinkWrite(chain.insert(s.Company).values(.{ .name = "a" }).onConflict(.{refs.company.name}).merge(.{refs.company.city})); }

// case: upsert 覆盖冲突列自己
// error: merge: column 'name' is the conflict key
test { sinkWrite(chain.insert(s.Company).values(.{ .name = "a" }).onConflict(.{refs.company.name}).merge(.{refs.company.name})); }

// case: 冲突列写成导航上的列
// error: onConflict takes columns of orm.schema.User, not navigations or expressions
test { sinkWrite(chain.insert(s.User).values(.{ .name = "a" }).onConflict(.{u.company().name}).ignore()); }

// case: find 的主键类型不对
// error: schema.User.id: column type i64 is not comparable with
test {
    var db: testing.FakeDb = .{ .responses = &.{} };
    _ = chain.from(s.User).find(&db, std.heap.page_allocator, "x") catch {};
}

// case: jsonb 的键条件没给键（移植自 easy-query-ts pg/test/functions.test.ts:59）
// error: jsonb key test needs at least one key
test {
    sink(chain.from(@import("port/fixture.zig").FnItem).where(.{chain.pg.jsonb(@import("port/refs.zig").fn_item.attrs).hasAnyKey(.{})}));
}

// case: 写在整个查询上的聚合用在分组查询上
// error: aggregate over a grouped / perGroup query
test {
    var db: testing.FakeDb = .{ .responses = &.{} };
    _ = chain.from(s.Post).groupBy(.{p.user_id}).sum(&db, std.heap.page_allocator, p.score) catch {};
}

// case: 日期的相差用了只给时刻的 diff
// error: diff(...) is for date-times; use diffDays on dates
test {
    const D = struct {
        id: i64,
        day: orm.Date,
        pub const table = "t_d";
    };
    const R = struct {
        pub fn D_(comptime scope: []const u8) type {
            return struct { day: chain.TimeCol(scope, "", "day", orm.Date, false) = .{} };
        }
    };
    const d: R.D_("") = .{};
    sink(chain.from(D).select(struct { n: i64 }, .{ .n = d.day.diff(d.day, .day) }));
}

// case: 和可空的值比较（值是 null 时永远不成立；移植自 easy-query-ts sqlite.sql.test.ts:82）
// error: comparing with an optional value
test {
    const age: ?i32 = null;
    sink(chain.from(s.User).where(.{u.age.eq(age)}));
}

// case: 过滤条件的名字写错（Zig 自己的报错；移植自 easy-query-ts interceptor-toggles.test.ts:152）
// error: has no member named 'tenatn'
test { sink(chain.from(s.Folder).without(.tenatn)); }

// case: 条件函数用在没有那一列的实体上（Zig 自己的报错；移植自 easy-query-ts scope.test.ts:43）
// error: no field named 'name'
test {
    const named = struct {
        fn like(t: anytype) @TypeOf(t.name.startsWith("a")) {
            return t.name.startsWith("a");
        }
    };
    sink(chain.from(s.Post).where(.{named.like(p)}));
}

// case: 复合主键的 find 只给了一个值（移植自 easy-query-ts keys.test.ts:56）
// error: has a composite primary key; pass a struct with its fields
test {
    var db: testing.FakeDb = .{ .responses = &.{} };
    _ = chain.from(s.UserRole).find(&db, std.heap.page_allocator, @as(i64, 7)) catch {};
}

// case: 复合主键的 find 少了一个字段（也是 easy-query-ts keys.test.ts:56）
// error: the key of orm.schema.UserRole needs field 'role_id'
test {
    var db: testing.FakeDb = .{ .responses = &.{} };
    _ = chain.from(s.UserRole).find(&db, std.heap.page_allocator, .{ .user_id = 1 }) catch {};
}

// case: 全是主键列的表按主键整行更新（没有可改的列）
// error: no column to update (all are primary key, generated or filled by rules)
test { sinkWrite(chain.update(s.UserRole).entity(.{ .user_id = 1, .role_id = 2 })); }

// case: 多行 insert 用了 returnId
// error: returnId inserts one row; use returnIds for a slice of rows
test {
    var db: testing.FakeDb = .{ .responses = &.{} };
    const rows = [_]s.Role{.{ .id = 0, .name = "a" }};
    _ = chain.insert(s.Role).values(&rows).returnId(&db, std.heap.page_allocator) catch {};
}

// case: 分批更新（orderBy + limit）的 set 里用了导航
// error: orderBy / limit on a write cannot be combined with navigations in set(...)
test { sinkWrite(chain.update(s.User).set(.{ .name = u.company().name }).where(.{u.id.gt(0)}).orderBy(.{u.id}).limit(1)); }

// case: 经导航的写入带 returning（自连接时返回的行对不上；移植自 easy-query-ts suite.ts:1763）
// error: returning() cannot be used with navigations in a write
test {
    var db: testing.FakeDb = .{ .responses = &.{} };
    _ = chain.delete(s.User).where(.{u.company().city.eq("a")}).returning(struct { id: i64 }).execute(&db, std.heap.page_allocator) catch {};
}

// case: 只插入的列写进了 update 的 set（移植自 easy-query-ts suite.ts:3055）
// error: is insert-only; it cannot be updated
test {
    const Bad = struct {
        id: i64,
        created_by: []const u8,
        pub const table = "t_bad";
        pub const insert_only = .{.created_by};
    };
    sinkWrite(chain.update(Bad).set(.{ .created_by = "bob" }).where(.{chain.sql(bool, "TRUE", .{})}));
}

// case: 没有版本列的实体用 withVersion（移植自 easy-query-ts suite.ts:3016）
// error: has no version column
test { sinkWrite(chain.delete(s.Comment).where(.{refs.comment.id.eq(1)}).withVersion(1)); }

// case: 自定义版本规则少了 next（移植自 easy-query-ts changes.test.ts:79）
// error: a custom version needs .{ .field, .initial, .next }
test {
    const Bad = struct {
        id: i64,
        rev: []const u8,
        pub const table = "t_bad";
        pub const optimistic_lock = .{ .field = .rev };
    };
    sinkWrite(chain.insert(Bad).values(.{ .id = @as(i64, 1) }));
}

// case: INSERT … SELECT 的查询选了目标表没有的列（移植自 easy-query-ts suite.ts:2453）
// error: has no column 'nope' (it is selected by the query given to fromQuery)
test { sinkWrite(chain.insert(s.Post).fromQuery(chain.from(s.User).select(struct { nope: []const u8 }, .{ .nope = u.name }))); }

// case: returning 的结果类型里有表里没有的列
// error: has no column 'nope'
test {
    var db: testing.FakeDb = .{ .responses = &.{} };
    _ = chain.update(s.User).set(.{ .name = "x" }).where(.{u.id.eq(1)}).returning(struct { nope: i64 }).execute(&db, std.heap.page_allocator) catch {};
}

// case: 执行器上下文禁止物理删除时删没有软删除的实体（移植自 easy-query-ts guards.test.ts:85）
// error: physical delete of t_comment is forbidden
test {
    const Guarded = struct {
        pub const hard_delete = .forbid;
    };
    var db: testing.FakeDb = .{ .responses = &.{} };
    _ = chain.delete(s.Comment).where(.{refs.comment.id.eq(1)}).execute(db.with(Guarded{}), std.heap.page_allocator) catch {};
}

// case: save 的值里有导航，include 里没列（移植自 easy-query-ts suite.ts:1500）
// error: is a navigation; list it in include to save it
test {
    var db: testing.FakeDb = .{ .responses = &.{} };
    _ = chain.save(s.User, .{ .id = @as(i64, 1), .posts = .{} }, .{}).execute(&db, std.heap.page_allocator) catch {};
}

// case: save 任意条件 / 直达 / oneOfMany 的关系（移植自 easy-query-ts suite.ts:1500、one-of-many.test.ts:182）
// error: is a path / on / oneOfMany relation; it cannot be saved
test {
    const port = @import("port/fixture.zig");
    var db: testing.FakeDb = .{ .responses = &.{} };
    _ = chain.save(port.Author, .{ .id = @as(i32, 9), .name = "x", .latest_book = .{ .title = "t" } }, .{ .latest_book = .{} }).execute(&db, std.heap.page_allocator) catch {};
}

// case: 外键不可空却要把移除的子项 unlink
// error: removed = .unlink needs a nullable foreign key
test {
    var db: testing.FakeDb = .{ .responses = &.{} };
    _ = chain.save(s.User, .{ .id = @as(i64, 1), .posts = .{} }, .{ .posts = .{ .removed = .unlink } }).execute(&db, std.heap.page_allocator) catch {};
}

// case: 有租户列的实体，执行器没带上下文（不会漏掉租户条件）
// error: the executor has no context field 'tenant_id' (a tenant column or orm.ctx needs it); pass it with db.with(.{ .tenant_id = … })
test { sink(chain.from(s.Folder)); }

// case: 上下文里缺 orm.ctx 要的字段
// error: the executor has no context field 'user_id'
test {
    var db: testing.FakeDb = .{ .responses = &.{} };
    _ = chain.insert(s.Note).values(.{ .folder_id = @as(i64, 1), .title = "a" }).execute(db.with(.{ .tenant_id = @as(i64, 1) }), std.heap.page_allocator) catch {};
}

// case: insert 自己写租户列
// error: schema.Folder.tenant_id is the tenant column, filled from the executor context; use .without(.tenant) to write it yourself
test { sinkWrite(chain.insert(s.Folder).values(.{ .tenant_id = @as(i64, 1), .name = "a" })); }

// case: forUpdate 不在事务里
// error: forUpdate() locks rows until the transaction ends; run it on a transaction (db.begin())
test { sink(chain.from(s.User).forUpdate()); }

// case: on_insert 里写了常量
// error: on_insert.n: the value must be orm.now, orm.ctx(.field), orm.raw("…") or a function
test {
    const Bad = struct {
        id: i64,
        n: i64,
        pub const table = "t_bad";
        pub const on_insert = .{ .n = 1 };
    };
    sinkWrite(chain.insert(Bad).values(.{ .id = @as(i64, 1) }));
}

// case: sortBy 的 keys 写成了一个字段名
// error: sortBy keys: .all or a struct of columns, e.g. .{ .name = u.name }
test {
    var diag: chain.Diag = .{};
    sink(chain.from(s.User).sortBy("name", .name, &diag) catch unreachable);
}

// case: sortBy 的候选带了值
// error: sortBy: 'older' carries a value; sort candidates must be columns or expressions without parameters
test {
    var diag: chain.Diag = .{};
    sink(chain.from(s.User).sortBy("older", .{ .older = u.age.plus(1) }, &diag) catch unreachable);
}

// case: sortBy 之后又 select（候选是结果的字段，要先 select）
// error: call sortBy after select(...): its keys are the fields of the result
test {
    var diag: chain.Diag = .{};
    const q = chain.from(s.User).sortBy("name", .all, &diag) catch unreachable;
    sink(q.select(struct { id: i64 }, .{}));
}

// case: table 的白名单里放了带值的表达式
// error: table: 'older' carries a value; allowed keys must be columns or expressions without parameters
test {
    var diag: chain.Diag = .{};
    var db: testing.FakeDb = .{ .responses = &.{} };
    _ = chain.from(s.User).table(&db, std.heap.page_allocator, .{}, .{ .filterable = .{ .older = u.age.plus(1) } }, &diag) catch {};
}

// case: 路由写成了只有路径（少了方法）
// error: route '/users' must look like 'GET /path'
test {
    sinkRoutes(.{.{ "/users", struct {
        fn h() []const u8 {
            return "";
        }
    }.h }});
}

// case: 处理函数的参数注入不了，路径里也没有参数了
// error: handler parameter of type f32 is not injectable and the route has no more {params}
test {
    sinkRoutes(.{.{ "GET /users", struct {
        fn h(_: f32) []const u8 {
            return "";
        }
    }.h }});
}

// case: Path 的字段不在路由里
// error: Path field 'uid' is not a {param} of the route
test {
    sinkRoutes(.{.{ "GET /users/{id}", struct {
        fn h(_: http.Path(struct { uid: i64 })) []const u8 {
            return "";
        }
    }.h }});
}

// case: 路由有路径参数，处理函数没收
// error: the route has path parameters the handler does not take
test {
    sinkRoutes(.{.{ "GET /users/{id}", struct {
        fn h() []const u8 {
            return "";
        }
    }.h }});
}

// case: 导航上的 limit 接了 any（limit 只对 toList / first 有意义）
// error: limit(n) on 'posts' only applies to toList / first, not to any / none / count / aggregates
test { sink(chain.from(s.User).where(.{u.posts().limit(2).any(.{})})); }

// case: first(...) 的字段声明成了切片
// error: gets a first(...); declare it as ?SomeView (null when there is no child)
test { sink(chain.from(s.User).select(struct { best: []const struct { title: []const u8 } }, .{ .best = u.posts().first(.{}) })); }

// case: 不是树的实体用 descendantsOf
// error: orm.schema.User is not a tree; declare `pub const tree = .{ .parent = .parent_id };`
test { sink(chain.descendantsOf(s.User, 1, .{})); }

// case: perGroup 设了两次
// error: perGroup(...) is already set on this query
test { sink(chain.from(s.Post).perGroup(.{refs.post.user_id}, .{}, 1).perGroup(.{refs.post.user_id}, .{}, 2)); }

// case: 有数据权限的实体，执行器上下文里没有条件要的字段
// error: the executor has no context field 'user_id'
test { sink(chain.from(s.Doc)); }

// case: data_scope 里用了导航（只支持这张表自己的列）
// error: .data_scope can only use the table's own columns (navigations are not supported yet)
test {
    const Bad = struct {
        id: i64,
        pub const table = "t_user";
        pub const data_scope = .{refs.user.company().name.eq("x")};
    };
    sink(chain.from(Bad));
}

// case: 复合外键两边的列数对不上
// error: relation: the columns of from and to must match in number
test {
    const B = struct {
        x: i64,
        y: i64,
        pub const table = "t_b";
    };
    const A = struct {
        x: i64,
        y: i64,
        pub const table = "t_a";
        pub const relations = .{ .b = orm.one(B, .{ .x, .y }, .x) };
    };
    sink(chain.from(A));
}

// case: 复合外键里写了目标没有的列
// error: has no column 'nope'
test {
    const B = struct {
        x: i64,
        y: i64,
        pub const table = "t_b";
    };
    const A = struct {
        x: i64,
        y: i64,
        pub const table = "t_a";
        pub const relations = .{ .b = orm.one(B, .{ .x, .y }, .{ .x, .nope }) };
    };
    sink(chain.from(A));
}

// case: 多对多没写 from / to，目标又没有主键
// error: many-to-many relation needs from / to or a primary key
test {
    const NoKey = struct {
        v: i64,
        pub const table = "t_nokey";
    };
    const Link = struct {
        a_id: i64,
        no_id: i64,
        pub const table = "t_link";
    };
    const A = struct {
        id: i64,
        pub const table = "t_a";
        pub const relations = .{ .others = orm.manyToMany(NoKey, .{ .through = Link, .through_from = .a_id, .through_to = .no_id }) };
    };
    sink(chain.from(A));
}

// case: 直达关系里写了不存在的导航
// error: has no navigation 'nope'
test {
    const Bad = struct {
        id: i64,
        company_id: ?i64,
        pub const table = "t_user";
        pub const relations = .{ .x = orm.pathMany(s.Post, .{ .nope, .posts }) };
    };
    sink(chain.from(Bad));
}

// case: 直达关系走到的不是声明的目标
// error: the path ends at orm.schema.User, not orm.schema.Company
test {
    const Bad = struct {
        id: i64,
        company_id: ?i64,
        pub const table = "t_user";
        pub const relations = .{
            .company = orm.one(s.Company, .company_id, .id),
            .x = orm.pathMany(s.Company, .{ .company, .users }),
        };
    };
    sink(chain.from(Bad));
}

// case: pathOne 经过了对多的导航
// error: is a to-many navigation; use orm.pathMany
test {
    const Bad = struct {
        id: i64,
        company_id: ?i64,
        pub const table = "t_user";
        pub const relations = .{
            .company = orm.one(s.Company, .company_id, .id),
            .x = orm.pathOne(s.User, .{ .company, .users }),
        };
    };
    sink(chain.from(Bad));
}

// case: oneOfMany 取自的导航不存在
// error: has no navigation 'nope'
test {
    const Bad = struct {
        id: i64,
        pub const table = "t_user";
        pub const relations = .{
            .posts = orm.many(s.Post, .id, .user_id),
            .bad = orm.oneOfMany(s.Post, .nope, .{ .order = .{refs.post.id} }),
        };
    };
    sink(chain.from(Bad));
}

// case: required 写在对多的关系上
// error: required only applies to to-one relations
test {
    const Bad = struct {
        id: i64,
        pub const table = "t_user";
        pub const relations = .{ .posts = orm.many(s.Post, .id, .user_id).with(.{ .required = true }) };
    };
    sink(chain.from(Bad));
}

// case: in(子查询) 的子查询选了不止一列
// error: a subquery must select exactly one column
test { sink(chain.from(s.User).where(.{u.id.in(chain.from(s.Post).select(struct { id: i64, user_id: i64 }, .{}))})); }

// case: 没写 select 的查询当子查询（选的是整行）
// error: a subquery must select exactly one column
test { sink(chain.from(s.User).where(.{u.id.in(chain.from(s.Post))})); }

// case: fillMany 的查询带了 limit
// error: fillMany / fillOne: the query cannot use limit / offset
test {
    const T = struct { title: []const u8 };
    const posts = chain.from(s.Post).select(T, .{}).limit(1);
    sink(chain.from(s.User).select(struct { posts: []const T }, .{ .posts = posts.fillMany(refs.post.user_id, u.id) }));
}

// case: fillMany 的字段声明成了别的行类型
// error: gets a fillMany; declare it as []const
test {
    const posts = chain.from(s.Post).select(struct { title: []const u8 }, .{});
    sink(chain.from(s.User).select(struct { posts: []const struct { id: i64 } }, .{ .posts = posts.fillMany(refs.post.user_id, u.id) }));
}

// case: joinWithout 前面没有 join
// error: joinWithout: there is no join yet
test { sink(chain.from(s.User).joinWithout(.soft_delete)); }

// case: groupJoin 写在关联子查询里
// error: groupJoin is only supported on the query's own tables, not inside a subquery
test { sink(chain.from(s.User).where(.{u.posts().any(.{p.comments().groupJoin().count().gt(0)})})); }

// case: right join 之前的表变成可空，字段却是非可空的
// error: is []const u8 but the value may be NULL
test {
    const c = refs.company.as("c");
    sink(chain.from(s.User).rightJoin(c, .{c.id.eq(u.company_id)}).select(struct { name: []const u8 }, .{ .name = u.name }));
}

// case: 整行映射到 left join 进来的表，字段却是非可空的
// error: comes from an outer join; declare it as ?
test {
    const j = refs.post.as("j");
    sink(chain.from(s.User).leftJoin(j, .{j.user_id.eq(u.id)}).select(struct { post: s.Post }, .{ .post = j }));
}

// case: 乐观锁的版本列是可空的
// error: optimistic_lock: 'v' must be a non-null integer column
test {
    const Bad = struct {
        id: i64,
        v: ?i64,
        pub const table = "t_bad";
        pub const optimistic_lock = .v;
    };
    sinkWrite(chain.insert(Bad).values(.{ .v = @as(i64, 1) }));
}

// case: JSON 路径上没有这个字段（移植自 easy-query-ts test/test/json-functions.test.ts:90）
// error: has no field 'nope'
test {
    const t = @import("port/refs.zig").topic;
    sink(chain.from(@import("port/fixture.zig").Topic).select(struct { v: ?[]const u8 }, .{ .v = t.extra.jsonText(.{.nope}) }));
}

// case: 字符串当数字取（移植自 easy-query-ts test/test/json-functions.test.ts:90）
// error: jsonNumber(...): the path ends at []const u8, not a number
test {
    const t = @import("port/refs.zig").topic;
    sink(chain.from(@import("port/fixture.zig").Topic).select(struct { v: ?f64 }, .{ .v = t.extra.jsonNumber(.{.code}) }));
}

// case: 数组上写了字段名（移植自 easy-query-ts test/test/json-functions.test.ts:90）
// error: has no field 'name'
test {
    const t = @import("port/refs.zig").topic;
    sink(chain.from(@import("port/fixture.zig").Topic).select(struct { v: ?[]const u8 }, .{ .v = t.extra.jsonText(.{ .items, .name }) }));
}

// case: 对象上写了数组下标
// error: is not an array; use a field name
test {
    const t = @import("port/refs.zig").topic;
    sink(chain.from(@import("port/fixture.zig").Topic).select(struct { v: ?[]const u8 }, .{ .v = t.extra.jsonText(.{ .profile, 0 }) }));
}

// case: jsonSome 的条件里用了元素没有的字段（移植自 easy-query-ts suite.ts:924）
// error: jsonSome: the elements
test {
    const o = @import("port/refs.zig").j_order;
    sink(chain.from(@import("port/fixture.zig").JOrder).where(.{o.body.jsonSome(.{.items}, .{chain.elemNum(.price).gt(1)})}));
}

// case: jsonSet 的值类型和路径的终点对不上
// error: is not comparable with
test {
    const pr = @import("port/refs.zig").pref;
    sinkWrite(chain.update(@import("port/fixture.zig").Pref).set(.{ .settings = pr.settings.jsonSet(.{.theme}, 1) }).all());
}

// case: 不可分段的加密列上按字面找（移植自 easy-query-ts test/test/guards.test.ts:65；生成的引用上就没有这个方法）
// error: no field or member function named 'contains'
test {
    const su = @import("port/refs.zig").secret_user;
    sink(chain.from(@import("port/fixture.zig").SecretUser).where(.{su.id_card.contains("x")}));
}

// case: 加密列上写原样的 like 模式
// error: like takes a raw pattern, which cannot be encrypted
test {
    const su = @import("port/refs.zig").secret_user;
    sink(chain.from(@import("port/fixture.zig").SecretUser).where(.{su.phone.like("%88%")}));
}

// case: 加密列上比大小
// error: is meaningless on cipher text
test {
    const su = @import("port/refs.zig").secret_user;
    sink(chain.from(@import("port/fixture.zig").SecretUser).where(.{su.phone.gt("1")}));
}

// case: 主键放进了值对象（移植自 easy-query-ts test/test/embed.test.ts:159）
// error: the primary key column cannot be inside an embedded value object
test {
    const Key = struct { id: i64 };
    const Bad = struct {
        key: Key,
        name: []const u8,
        pub const table = "t_bad";
        pub const primary_key = .key;
        pub const embedded = .{ .key = .{} };
    };
    sink(chain.from(Bad));
}

// case: 值对象的一项给了不是结构体的值
// error: is an embedded value object; give a struct with some of its fields
test {
    sinkWrite(chain.update(@import("port/fixture.zig").Shop).set(.{ .address = "hz" }).all());
}

// case: 值对象里没有这个字段
// error: has no field 'town'
test {
    sinkWrite(chain.update(@import("port/fixture.zig").Shop).set(.{ .address = .{ .town = "x" } }).all());
}

// case: 不存在的子类型（移植自 easy-query-ts test/test/union.test.ts:92）
// error: has no member named 'cash'
test {
    var db: testing.FakeDb = .{ .responses = &.{} };
    _ = chain.from(@import("port/fixture.zig").Payment).variant(.cash).toList(&db, std.heap.page_allocator) catch {};
}

// case: 子类型里写了别的子类型的列（移植自 easy-query-ts test/test/union.test.ts:70）
// error: no field named 'card_no'
test {
    const F = @import("port/fixture.zig");
    _ = orm.fromVariant(F.Payment, .{ .wechat = .{ .amount = undefined, .open_id = "x", .card_no = "1" } });
}

// case: 子类型的列不是每种都有，却不可空
// error: is not in every variant, so it must be nullable
test {
    const Kind = enum { a, b };
    const Row = union(Kind) { a: struct { id: i64, x: i64 }, b: struct { id: i64 } };
    const Bad = struct {
        id: i64,
        kind: Kind,
        x: i64,
        pub const table = "t_bad";
        pub const variants = orm.variants(.kind, Row);
    };
    _ = orm.fromVariant(Bad, .{ .b = .{ .id = 1 } });
}

// case: 计算属性和列重名（移植自 easy-query-ts test/test/computed.test.ts:60）
// error: has the same name as a column
test {
    const Bad = struct {
        id: i64,
        name: []const u8,
        pub const table = "t_bad";
        pub const computed = struct {
            pub fn name(x: anytype) @TypeOf(x.id) {
                return x.id;
            }
        };
    };
    sink(chain.from(Bad));
}

// case: 计算属性和导航重名（移植自 easy-query-ts test/test/computed.test.ts:60）
// error: has the same name as a navigation
test {
    const Bad = struct {
        id: i64,
        pub const table = "t_bad";
        pub const relations = .{ .posts = orm.many(s.Post, .id, .user_id) };
        pub const computed = struct {
            pub fn posts(x: anytype) @TypeOf(x.id) {
                return x.id;
            }
        };
    };
    sink(chain.from(Bad));
}

// case: 品牌对不上：OrderId 当 CustomerId 用（移植自 easy-query-ts test/test/brand.check.ts）
// error: is not comparable with port.fixture.OrderId
test {
    const F = @import("port/fixture.zig");
    const oid: F.OrderId = @enumFromInt(1);
    sink(chain.from(F.BOrder).where(.{@import("port/refs.zig").b_order.customer_id.eq(oid)}));
}

// case: 没品牌的数字当带品牌的键用（移植自 easy-query-ts test/test/brand.check.ts）
// error: is not comparable with
test {
    const F = @import("port/fixture.zig");
    sink(chain.from(F.BOrder).where(.{@import("port/refs.zig").b_order.customer_id.eq(@as(i64, 1))}));
}

// case: 关系两端的品牌对不上（移植自 easy-query-ts test/test/brand.check.ts）
// error: branded keys must match
test {
    const F = @import("port/fixture.zig");
    const Bad = struct {
        id: F.OrderId,
        seller_id: i64,
        pub const table = "t_border";
        pub const relations = .{ .seller = orm.one(F.BCustomer, .seller_id, .id) };
    };
    sink(chain.from(Bad));
}

// case: 只读的执行器上写入（移植自 easy-query-ts test/test/readonly.test.ts:40）
// error: this executor is read-only
test {
    var db: testing.FakeDb = .{ .responses = &.{} };
    _ = chain.delete(s.Post).all().execute(orm.readOnly(&db), std.heap.page_allocator) catch {};
}

// case: 只读的执行器上加锁（移植自 easy-query-ts test/test/readonly.test.ts:40）
// error: which a read-only executor (orm.readOnly) does not allow
test {
    var db: testing.FakeDb = .{ .responses = &.{} };
    _ = chain.from(s.Post).forUpdate().toList(orm.readOnly(&db), std.heap.page_allocator) catch {};
}

// case: 带 toList 导航的查询流式读（移植自 easy-query-ts suite.ts:2644）
// error: stream() reads one batch at a time
test {
    var db: testing.FakeDb = .{ .responses = &.{} };
    const P = struct { title: []const u8 };
    var it = chain.from(s.User).select(struct { posts: []const P }, .{ .posts = u.posts().toList(.{}) }).stream(&db, std.heap.page_allocator, .{}) catch return;
    it.deinit();
}

// case: 原生 SQL 的 {} 和值的个数对不上
// error: native: the SQL has 2 {} but 1 values are given
test {
    _ = chain.native("SELECT {} + {}", .{1});
}

// case: 从库不是同一种库（移植自 easy-query-ts test/test/replicas.test.ts:59）
// error: read replicas must use the same dialect as the primary
test {
    var db: testing.FakeDb = .{ .responses = &.{} };
    const My = struct {
        pub const dialect = @import("orm/sql.zig").Dialect.mysql;
        pub fn query(_: *@This(), _: std.mem.Allocator, _: []const u8, _: []const orm.Value) ![]const []const orm.Value {
            return &.{};
        }
    };
    var m: My = .{};
    var next: std.atomic.Value(usize) = .init(0);
    _ = orm.replicated(&db, &[_]*My{&m}, &next);
}

// case: 写库里算的列（移植自 easy-query-ts suite.ts:1976）
// error: is generated by the database (db_generated); it cannot be written
test {
    const F = @import("port/fixture.zig");
    sinkWrite(chain.insert(F.Line).values(.{ .id = @as(i32, 2), .sku = "B", .qty = @as(i32, 1), .price = @as(i32, 1), .total = @as(i32, 9) }));
}

// case: 迁移的 id 里有不许的字符（移植自 easy-query-ts test/test/migrate.test.ts:64）
// error: may only contain letters, digits and _
test {
    _ = orm.ddl.migration("bad id", .{ .up = &.{} });
}

// case: 索引的声明写错了选项
// error: unknown option 'colums'
test {
    const Bad = struct {
        id: i64,
        pub const table = "t_bad";
        pub const indexes = .{.{ .colums = .{.id} }};
    };
    _ = orm.ddl.createStatements(Bad);
}

// case: filterBy 里不同名的键没写列（移植自 easy-query-ts test/test/filter-by.test.ts:41）
// error: 'min_amount' is not a column of
test {
    const F = @import("port/fixture.zig");
    sink(chain.from(F.Post).filterBy(.{ .min_amount = @as(?[]const u8, "5") }, .{ .min_amount = .ge }));
}

// case: filterBy 的区间不是两端的元组
// error: is a range; the form field must be a tuple
test {
    const F = @import("port/fixture.zig");
    sink(chain.from(F.User).filterBy(.{ .age = @as(?i32, 18) }, .{ .age = chain.by(.between, @import("port/refs.zig").user.age) }));
}

// case: mapTables 的一项不是实体
// error: mapTables: each item is .{ Entity, "new_table" }
test {
    var db: testing.FakeDb = .{ .responses = &.{} };
    _ = orm.mapTables(&db, .{.{ "t_post", "t_post_old" }});
}

// case: union_ 的两边选的结果类型不一样（移植自 easy-query-ts suite.ts:3330）
// error: union_: both queries must select the same result type
test {
    const F = @import("port/fixture.zig");
    sink(chain.from(F.User).select(F.NameRow, .{}).union_(chain.from(F.User).select(F.PostId, .{})));
}

// case: union_ 的成员带排序（移植自 easy-query-ts suite.ts:3330）
// error: union_: a member query cannot have orderBy / limit / offset
test {
    const F = @import("port/fixture.zig");
    const R = @import("port/refs.zig");
    sink(chain.from(F.User).orderBy(.{R.user.id}).select(F.NameRow, .{}).union_(chain.from(F.User).select(F.NameRow, .{})));
}

// case: 给派生实体建表（移植自 easy-query-ts test/test/sqlite.sql.test.ts:238）
// error: is a derived entity (rows of a subquery / CTE); there is no table to create
test {
    const F = @import("port/fixture.zig");
    _ = orm.ddl.createTable(F.Big, .postgres);
}

// case: asTable 的结果类型不是派生实体（没有列的引用）
// error: asTable(): the result type
test {
    const F = @import("port/fixture.zig");
    sink(chain.from(F.User).select(struct { id: i64 }, .{}).asTable());
}

// case: 从派生实体查，却没给它的查询
// error: is a derived entity with no rows here
test {
    const F = @import("port/fixture.zig");
    sink(chain.from(F.Big));
}

// case: CTE 读了还没定义的 CTE
// error: which is not defined before it
test {
    const F = @import("port/fixture.zig");
    const R = @import("port/refs.zig");
    sink(chain.from(F.User).with(chain.from(F.Big).groupBy(.{R.big.user_id}).select(F.Totals, .{ .total = R.big.amount.sum() })));
}

// case: 递归 CTE 的一步不读它自己
// error: withRecursive: the step query must read from the CTE itself
test {
    const F = @import("port/fixture.zig");
    const R = @import("port/refs.zig");
    const anchor = chain.from(F.Company).select(F.Seq, .{ .n = R.company.id });
    sink(chain.from(F.Seq).withRecursive(anchor, anchor));
}

// case: join 派生表时查询选的不是这个派生实体
// error: s.of(q): q selects
test {
    const F = @import("port/fixture.zig");
    const R = @import("port/refs.zig");
    const s2 = R.post_stats.as("s");
    sink(chain.from(F.User).leftJoin(s2.of(chain.from(F.User).select(F.NameRow, .{})), .{s2.user_id.eq(R.user.id)}));
}

// case: 派生实体声明了表才有的东西
// error: is a derived entity (rows of a subquery / CTE); it cannot declare `table`
test {
    const Bad = struct {
        id: i64,
        pub const derived = "bad";
        pub const table = "t_bad";
    };
    _ = orm.tableOf(Bad);
}

// case: MySQL 的执行器上用了 PG 才有的写法（方言在编译期选定，没有的能力是编译错误）
// error: DISTINCT ON is only supported on PostgreSQL
test {
    var db: testing.Fake(.mysql) = .{};
    _ = chain.from(s.Post).distinctOn(.{refs.post.user_id}).toList(&db, std.heap.page_allocator) catch {};
}

// case: sql_convert 的模板里没有 {}
// error: the template needs one {} for the column
test {
    const Bad = struct {
        id: i64,
        phone: []const u8,
        pub const table = "t_bad";
        pub const sql_convert = .{ .phone = .{ .read = "upper(phone)" } };
    };
    sink(chain.from(Bad));
}
