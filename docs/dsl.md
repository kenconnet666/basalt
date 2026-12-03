# 查询 DSL 和总体设计：实验结论与待定选项（2026-12-03）

实验代码在 `prototypes/`（`zig build test` 跑全部用例）。本文先写量过、跑过的结论，再列待用户定的选项和我的建议。

## 1. 已经验证的

### 1.1 实体就是普通结构体

```zig
pub const User = struct {
    id: i64,
    name: []const u8,
    age: ?i32,              // 可空列就是可空类型
    company_id: ?i64,

    pub const table = "t_user";
    pub const relations = .{
        .company = orm.one(Company, .company_id, .id),   // 多对一
        .posts = orm.many(Post, .id, .user_id),          // 一对多
    };
};
```

- 一行就是这个结构体；表名、关系、列名映射（`column_names`）写成声明。Zig 字段本来就是 snake_case，默认就是列名（Java / TS 版要做驼峰转下划线）。
- 互相引用的关系（User ↔ Company）直接写在各自的结构体里：Zig 的声明懒分析，没有 TS 那种循环推导错误（easy-query-ts 因此把关系分开写）。
- 导航经过可空的外键时，取出的值是可空类型（`company.name` 是 `?[]const u8`）；外键不可空时不是。

### 1.2 四种前端共用一套 IR 和渲染

```
前端（literal / proxy / text / dto） → IR（列、比较、AND/OR、EXISTS、COUNT、可选条件）
  → 规划：分配别名、多对一路径变 LEFT JOIN、一对多变相关子查询 → SQL 片段模板（文字 + 参数位）
  → 运行期：取参数、决定可选条件留不留、拼出 SQL（PG 的 $n 重新编号）
```

- 前端都很薄（200～350 行），规划和渲染只有一份（`orm.zig` 约 500 行）。同一条查询用前三种写法写，得到逐字相同的 SQL（测试里对过）。
- 条件的结构编译期已知时，**整条 SQL 是编译期常量**（`sql_const`）；有可选条件（搜索表单没填的项，参数为 null 就不加）时，
  运行期按片段拼接：**每条约 200 ns**（ReleaseFast，4 个参数、约 250 字节的 SQL，`prototypes/orm-dsl/bench.zig`）。
- 写错都是编译错误：列名、关系名、关系种类（对多对一写 any）、类型（`?i32` 和字符串比较）、运算符、参数名；
  DTO 字段的类型和路径的类型不一致（可能为 NULL 却写成非可空）也是。查询文字的报错会在字符串里标出位置：

  ```
  error: query error: schema.Company has no column or relation `citty`
         where company.citty = :city
               ^
  ```

  其他写法的报错先显示库里 `@compileError` 那一行，调用处在 “called at comptime here” 链的末尾（Zig 的限制）。

### 1.3 编译耗时

`prototypes/orm-dsl/stress_gen.zig` 生成 50 个实体（每个有多对一和一对多），每种写法 200 条查询（两层导航、子查询里再导航、可选条件、排序分页）。
冷编译、自带后端、新缓存目录，各量两次：

| 样板 | 耗时 | 比基线多 |
|---|---|---|
| 基线（只有实体和一个空测试） | 2.57 / 2.70 s | — |
| 字面量 | 3.58 / 3.78 s | 约 1.0 s（每条 5 ms） |
| 代理 | 3.63 / 3.78 s | 约 1.0 s（每条 5 ms） |
| 查询文字 | 4.47 / 4.45 s | 约 1.8 s（每条 9 ms，含编译期解析） |

增量编译时只重算改动的那条查询，没单独量。

### 1.4 服务端

- Windows 上 `std.Io.Evented` 是 `void`（0.17.1 只有 Linux 的 io_uring、BSD 的 kqueue、苹果的 Dispatch），只有 `std.Io.Threaded`（线程池 + 阻塞调用）。
  `C:\code\refs\zio` 是完整实现 `std.Io` 接口的协程运行时，Windows 上走 IOCP。**业务代码写在 `std.Io` 接口上，入口处换实现即可**。
- `std.http.Server` + `std.Io.Threaded` 在本机回环地址上实测收发成功（`prototypes/router.zig` 的测试）。
- 编译期路由表 + 按处理函数签名注入参数可行：

  ```zig
  const Api = Router(Ctx, .{
      .{ "GET /users/{id}", getUser },     // fn getUser(ctx: *Ctx, id: i64) !User          → JSON
      .{ "GET /users", listUsers },        // fn listUsers(ctx: *Ctx, q: Query(Filter)) ![]const User
      .{ "POST /users", createUser },      // fn createUser(ctx: *Ctx, body: Json(NewUser)) !Created(User)
  });
  ```

  0.17 的 `@typeInfo` 拿不到参数名，路径里的 `{x}` 按顺序对应参数；个数对不上是编译错误。`error.NotFound` → 404，请求体 / 参数解析失败 → 400。

### 1.5 Zig 带来的限制（设计时要绕开的）

- **没有 lambda**：easy-query 的 `u.posts().any(p -> ...)` 写不出来。代理写法里子查询的表要先 `const p = u.many(.posts).ref();` 拿出来；字面量和文字写法用嵌套结构绕开。
- **ZLS 不执行编译期代码**：`@Struct` 造的类型（代理的 `u.c.name`、文字写法推出的结果行）没有补全；匹名结构体字面量没有目标类型，也没有补全。
  调用方自己声明的结构体（实体、DTO）ZLS 看得见。
- 匿名字面量里的数字是 `comptime_int`：存进表达式字段前要定成 `i64`，取参数的函数返回类型不能是只在编译期存在的类型（实验里踩过，已修）。

## 2. 待定：查询写法

同一条查询（公司在杭州、有帖子得分大于 10 的用户，年龄条件可选）三种写法：

```zig
// A 字面量（同 Prisma / jetquery）
literal.select(User, .{ .where = .{
    .age = .{ .ge = literal.opt(form.min_age) },
    .company = .{ .city = "Hangzhou" },
    .posts = .{ .any = .{ .score = .{ .gt = 10 } } },
} });

// B 代理（同 easy-query / drizzle）
const u = proxy.ref(User);
const p = u.many(.posts).ref();
proxy.select(User, .{ .where = .{
    u.c.age.ge(proxy.opt(form.min_age)),
    u.one(.company).c.city.eq("Hangzhou"),
    u.many(.posts).any(.{p.c.score.gt(10)}),
} });

// C 查询文字（同 JPQL / EdgeQL，编译期对照实体检查）
text.select(User, "where age >= :min_age? and company.city = :city and posts.any(score > :score)",
    .{ .min_age = form.min_age, .city = "Hangzhou", .score = 10 });
```

| | A 字面量 | B 代理 | C 查询文字 |
|---|---|---|---|
| 长短 | 短 | 最长 | 最短 |
| 表达力 | 等值、比较、导航、any / count；列对列、算术、函数要另开口子 | 最强：列对列、子查询引用外层、聚合可比较可排序，函数和算术加方法就行 | 强：和 B 一样，加功能是改解析器 |
| 结果类型 | 实体或 DTO | 实体或 DTO | select 列表自动推出（ZLS 看不见），或 DTO |
| 动态条件 | `opt(x)`、按分支选字面量 | `opt(x)`、表达式是值可以拼 | `:x?`；任意拼接不行 |
| 编译耗时 | 每条 5 ms | 每条 5 ms | 每条 9 ms |
| 要维护的 | 最少 | 每种运算一个方法 | 一个小语言的解析器（实验版约 300 行） |
| 编辑器 | 没补全 | 没补全（加代码生成可以有，见下） | 字符串里没补全和高亮（可以给 my-lsp 加） |

D DTO 投影和上面三种都能搭：结果是自己写的结构体，一对多字段自动用第二条查询按 `= ANY($1)` 取回并拼成对象树（easy-query 的 selectAutoInclude），实验里两层 include 跑通。

```zig
const UserView = struct {
    id: i64,
    company_name: ?[]const u8,
    posts: []const PostView,                          // 第二条查询
    pub const from = User;
    pub const paths = .{ .company_name = "company.name" };
};
const users = try dto.fetch(UserView, db, arena, .{ .where = .{ .age = .{ .ge = 18 } } });
```

另一个没做实验的选项：**B' 代码生成的代理**（easy-query 的 APT 生成代理类就是这个）。构建脚本里加一步：生成器 `@import` 实体模块、
反射后写出普通的 Zig 源码（`pub fn name(self) Col(...)`、`pub fn company(self) CompanyRef`），写法变成 `u.company().city().eq("Hangzhou")`，
ZLS 能补全。代价是多一个构建步骤和一批生成的文件。

我的建议：**C 查询文字为主 + D 投影 + A 的字面量用于写入和简单的等值查找**，B 的表达式层留给程序里拼查询（通用条件、表格的动态筛选）。
理由：代码主要由 agent 写、人来审，查询文字最短、最像 SQL、报错直接指到字符串里；编辑器补全对 agent 不重要，编译期检查重要。
如果更看重和 easy-query 一致的写法和 IDE 补全，就选 B'。

## 3. 待定：SQL 在什么时候生成

1. **全在编译期**（实验的做法）：最快、不分配；动态的只有顶层可选条件和有限的分支。任意的动态排序、条件树（easy-query-ts 的 `table(request)`）做不了。
2. **编译期降成 IR、运行期规划渲染**（easy-query-ts 的做法）：什么都能拼，每条多几百纳秒和少量分配。
3. **两个阶段共用同一份规划器**（建议）：规划器只依赖从实体类型生成的元数据（表名、列、关系，都是普通数据、不含 `type`），
   同一个函数在编译期跑就是常量 SQL，在运行期跑就是动态查询。类型检查留在前端（编译期）。实验里的规划器直接拿 `type`，只能在编译期跑，正式版要改。

## 4. 待定：其他

| 项 | 选项 | 建议 |
|---|---|---|
| 实体定义 | ① 普通结构体 + 声明（实验） ② 列构建器生成类型（同 easy-query-ts 的 `col.bigint().primaryKey()`） ③ 从库或 DDL 生成 Zig（sqlc / jet） | ①；以后加一个从库生成实体的命令行 |
| 先做哪个库 | PG（纯 Zig 写协议，参考 pg.zig）、SQLite（C 源码由 Zig 编，属于“体量很大的 C 库”例外）、MySQL（参考 myzql） | 先 PG；实库测试用 easy-query-ts 已有的 WSL 容器（PG 17、MySQL 8.4）；SQLite 第二 |
| 对象树 | include 第二条查询（实验）、JSON 聚合一条查询 | 第二条查询（easy-query-ts 里用户 2026-10-30 定过不做 JSON 聚合） |
| 内存 | 结果里的字符串指向驱动的接收缓冲 / 复制进请求的 arena | 复制进请求 arena（寿命简单，驱动缓冲可以复用） |
| I/O | `std.Io.Threaded` 现在就能用；zio（IOCP 协程）或以后的 `std.Io.Evented` | 写在 `std.Io` 接口上，先用 Threaded，压测后再决定要不要移植 zio |
| HTTP | `std.http.Server` / 移植 http.zig / 自己写 | 先用 std，量过不够再换 |
| 路由和注入 | 编译期路由表 + 签名注入（实验）、处理器结构体的声明名当路由（`pub fn @"GET /users/{id}"`）、tokamak 式的依赖注入容器 | 路由表 + 签名注入，上下文就是一个结构体 |
| 和 zig-world 的关系 | 包依赖（`build.zig.zon` 写路径）/ 另起进程走 HTTP | 先不定，等 zig-world 真要服务端时再说 |

## 5. 定下来以后的阶段（草案）

1. 核心：元数据 + IR + 两个阶段共用的规划器 + PG 渲染；选定的写法和 DTO；SQL 文字断言的测试（对照 easy-query-ts 的用例挑一批）。
2. PG 驱动（纯 Zig：启动、SCRAM 认证、扩展查询协议、二进制格式）+ 连接池 + 实库测试。
3. 写入（insert / update / delete / upsert）、事务。
4. HTTP 服务（`std.Io`）、路由、JSON、一个示例应用。
5. 拦截器（租户、软删除，在 IR 上加条件，所有写法都生效）、迁移、SQLite / MySQL。
