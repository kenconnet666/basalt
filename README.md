# basalt

Zig 写的后端服务器和 ORM。思路来自 [easy-query](https://github.com/dromara/easy-query)：实体 + 导航、隐式 join 和隐式子查询、
对象树结果；用 Zig 的编译期把列名、类型、关系写错都变成编译错误，条件结构固定时 SQL 在编译期就拼好。

现在是设计阶段：ORM 在 `src/orm/`，结论见 [docs/dsl.md](docs/dsl.md)，和 easy-query-ts 的逐项对照见 [docs/parity.md](docs/parity.md)。

```zig
const UserCard = struct { name: []const u8, company: ?[]const u8, posts: []const struct { title: []const u8 } };

const u = refs.user;                                    // 按实体生成的引用，ZLS 能补全
const p = u.posts().it;
const rows = try chain.from(User)
    .where(.{
        u.name.like("ts%"),
        if (form.min_age) |a| u.age.ge(a) else null,   // 没填就不加这一条
        u.company().city.eq("Hangzhou"),               // 多对一：隐式 LEFT JOIN
        u.posts().any(.{p.score.gt(10)}),              // 一对多：EXISTS 子查询
    })
    .orderBy(.{u.created_at.desc()})
    .select(UserCard, .{
        .company = u.company().name,                    // name 不写：取同名的列
        .posts = u.posts().toList(.{}),                 // 第二条查询，拼成对象树
    })
    .toList(db, arena);                                 // []UserCard；字段和类型对不上是编译错误
```

需要 Zig 0.17.1。`zig build test` 跑测试，`zig build test-all` 加上补全（要 ZLS 0.17）和编译报错的检查；
`zig build test-sql` 在 PostgreSQL 里真的执行一遍实库测试，并把生成的 SQL 拿到 PostgreSQL 和 MySQL 里校验（先 `bash db.sh up -d --wait` 起容器）。
PG 驱动用 [pg.zig](https://github.com/karlseguin/pg.zig)。实体改了跑 `zig build gen-refs`。

许可：Apache-2.0。
