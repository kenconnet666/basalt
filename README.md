# basalt

Zig 写的后端服务器和 ORM。思路来自 [easy-query](https://github.com/dromara/easy-query)：实体 + 导航、隐式 join 和隐式子查询、
对象树结果；用 Zig 的编译期把列名、类型、关系写错都变成编译错误，条件结构固定时 SQL 在编译期就拼好。

现在是设计阶段：`prototypes/orm-dsl/` 是几种写法的实验，结论见 [docs/dsl.md](docs/dsl.md)。

```zig
const q = literal.select(User, .{
    .where = .{
        .name = .{ .like = "ts%" },
        .age = .{ .ge = literal.opt(form.min_age) },        // 没填就不加这一条
        .company = .{ .city = "Hangzhou" },                  // 多对一：隐式 LEFT JOIN
        .posts = .{ .any = .{ .score = .{ .gt = 10 } } },    // 一对多：EXISTS 子查询
    },
    .order_by = .{ .created_at = .desc },
});
```

需要 Zig 0.17.1。`zig build test` 跑测试。

许可：Apache-2.0。
