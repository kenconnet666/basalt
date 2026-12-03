# 查询 DSL 和总体设计：实验结论与待定选项（2026-12-03）

实验代码在 `prototypes/`。`zig build test` 跑单元测试，`zig build test-completion` 用真的 ZLS 查补全，`zig build test-errors` 查编译报错，
`zig build test-all` 三个一起跑。本文先写量过、跑过的结论，再列待用户定的选项和我的建议。和 easy-query-ts 逐项对照的功能清单见 [parity.md](parity.md)。

## 0. 推荐写法：链式 + 代码生成的引用 + 声明的结果类型（`prototypes/orm-dsl/chain.zig`）

用户 2026-12-03 定：第一版（第 2 节的 A / B / C）都不满意，照 easy-query-ts 的语法重做；**优先选代码提示好的方案**，
只要是合法的 Zig 就行，必要时可以改 ZLS 或做插件，能直接支持补全更好。下面这套不用改 ZLS，查询和结果两边都能直接补全：

```zig
const PostCard = struct { title: []const u8, author: []const u8 };
const UserCard = struct { id: i64, company: ?[]const u8, post_count: u32, posts: []const PostCard };

const u = refs.user;                                    // refgen.zig 按实体生成的引用
const p = u.posts().it;                                 // 一对多的元素，代替 easy-query-ts 里的 p => …
const rows = try chain.from(User)
    .where(.{
        u.name.like("ts%"),
        if (form.min_age) |a| u.age.ge(a) else null,   // null 就不加这一条，代替 cond && expr
        u.company().city.eq("Hangzhou"),               // 多对一：隐式 LEFT JOIN
        u.posts().any(.{ p.score.gt(10), p.comments().any(.{p.comments().it.body.like("%orm%")}) }),
        chain.or_(.{ u.age.isNull(), u.age.lt(18) }),
    })
    .orderBy(.{ u.created_at.desc(), u.id })
    .select(UserCard, .{
        .company = u.company().name,                    // id 不写：取 User 同名的列
        .post_count = u.posts().count(),
        .posts = u.posts().orderBy(.{p.score.desc()}).toList(.{ .author = p.user().name }), // title 取 Post 同名的列
    })
    .toList(db, arena);                                 // []UserCard；主查询 1 条 + 每个 toList 1 条（按父键 = ANY()）

try chain.update(User).set(.{ .name = "bob", .age = u.age.plus(1) }).where(.{u.id.eq(id)})...
try chain.insert(User).values(.{ .name = "ann", .age = 30 })...
try chain.delete(User).where(.{u.posts().none(.{})})...
```

| easy-query-ts | basalt |
|---|---|
| `db.queryable(User)` | `chain.from(User)` |
| `.where(u => […])` | `.where(.{…})`，`u` 是生成的引用 `refs.user` |
| `u.company.name` | `u.company().name`（导航是方法，列是字段） |
| `u.posts.any(p => p.score.gt(10))` | `u.posts().any(.{p.score.gt(10)})`，`p` 是 `u.posts().it` |
| `age != null && u.age.ge(age)` | `if (age) \|a\| u.age.ge(a) else null` |
| `or(a, b)`、`not(a)` | `chain.or_(.{ a, b })`、`chain.not_(a)`（or / not 是关键字） |
| `.orderBy(u => [u.createdAt.desc(), u.id])` | `.orderBy(.{ u.created_at.desc(), u.id })` |
| `.select(u => ({ … }))`，结果类型自动推出 | `.select(UserCard, .{ … })`，结果类型自己声明，同名列可以不写 |
| `u.posts.where(…).orderBy(…).toList(p => ({ … }))` / `.count()` | `u.posts().where(…).orderBy(…).toList(.{ … })`，元素类型取自结果字段 |
| `db.update(User).set(u => ({ age: u.age.plus(1) })).where(…)` | `chain.update(User).set(.{ .age = u.age.plus(1) }).where(.{…})` |
| `.toList()` | `.toList(db, arena)`（字符串都在 arena 里） |

### 0.1 补全（ZLS 0.17.0 实测：`zig build test-completion` 起 ZLS，在 `prototypes/orm-dsl/completion.zig` 的 37 个位置发 completion 请求）

| 位置 | 补全出来的 |
|---|---|
| `u.` | `id: Col(i64)`、`age: Col(?i32)` ……、`company: fn … Company()`、`posts: fn … ManyQ(User,Post,…)` |
| `u.posts().` | `it`、`where`、`orderBy`、`any`、`none`、`count`、`sum` / `avg` / `max` / `min`、`toList` |
| `u.name.` | `eq ne lt le gt ge like startsWith in isNull isNotNull plus minus asc desc sum avg max min count` |
| `chain.count().`、`p.score.max().` | `eq ne lt le gt ge asc desc`（聚合可以进 having / orderBy） |
| 查询上 | `where orderBy select groupBy having limit offset withDeleted toList first count exists toPage render` |
| `page.`、`page.rows[0].`（`toPage` 的结果） | `rows total page size`、结果类型的字段 |
| `nested[0].company.?.`（嵌套对象） | 子结果类型的字段 |
| `rows[0].`（`select(UserCard, …)` 的结果，**不写类型标注**，顺着 where / orderBy / select / toList 推下来） | `id: i64`、`company: ?[]const u8` |
| 就地写的 `select(struct { … }, …)` 的结果 | 一样能补全 |
| 不写 select 时的结果行 | 实体的列 |
| 对照：编译期展开的引用 `chain.ref(User).` | 0 项 |
| 对照：由形状推出的结果行（已去掉） | 给的是实体的列——**错的**：`Row = if (没写 select) 实体 else 推出的类型` 这种分支 ZLS 算不了，取了第一支 |

做对补全的几条（写进了代码）：结果类型直接是 `Query` 的类型参数，不是编译期算出来的；生成的列把类型写成字面的 `i64`、`?i32`，
可空性单独传（`Col(scope, path, "age", ?i32, nullable)`），否则 ZLS 显示 `Col(either type)`。全部规律和 ZLS 上发现的问题见
[parity.md](parity.md) 第 15、16 节。

### 0.2 select 的规则和报错

结果类型的每个字段：映射里给了就用映射的（列、导航、表达式、`count()`、`toList`），没给就取根表同名的列（同 easy-query 的 selectAutoInclude）。
`toList` 的元素类型取自那个字段（`[]const PostCard`），子映射按同样的规则。整数宽度可以不同（`count()` 是 i64，字段写 u32）。
写错都是编译错误，实测的报错：

```
UserCard.nickname is not in the select mapping and schema.User has no column with that name
UserCard.company is []const u8 but the value may be NULL (?[]const u8); declare it as ?[]const u8
UserCard has no field 'company' (it is in the select mapping)
UserCard.id is []const u8 but the value is i64
UserCard.posts gets a toList(...); declare it as []const SomeView
UserCard.company is CompanyCard but company_id may be NULL; declare it as ?CompanyCard
select field 'title': title must be in groupBy(...) or inside an aggregate
sum() needs a numeric column
```

全部 19 个用例在 `prototypes/orm-dsl/compile_errors.zig`（还有比较的类型、列当条件、元素用在 any 外面、写入的列名和类型、更新里用导航等）。

结果类型是普通结构体，可以直接当 HTTP 接口的响应类型（`std.json` 序列化），多处复用。easy-query-ts 的视图（`defineView`）在这里就是
「结果类型 + 一个返回映射的函数」。

### 0.3 实现和已经验证的

- 引用由 `refgen.zig`（约 60 行）生成：它 `@import` 实体模块，给每个实体写一个普通的泛型结构体（示例实体的生成结果见 `refs.zig`），
  列是零大小的字段，导航是方法。和 easy-query Java 版用 APT 生成代理类一个思路，列比 Java 的 `u.name()` 少一对括号。
  方法的返回类型用到才分析：层数不限（`refs.comment.post().user().company().city` 走四层），只展开用到的路径。
- 引用的路径在类型里，条件的结构编译期已知，和第一版降到同一套 IR：同一条查询得到的 SQL 和第一版逐字相同。
- 可选条件：元素类型是 `?条件`，运行期看是不是 null 决定留不留；编译期就是 null 的直接丢掉。
- 每个 `toList` 一条第二查询，按父键 `= ANY()` 批量取回、按 `__parent` 拼回父项；导航上的 `where` / `orderBy` 进第二条查询。两层 `toList` 用假执行器跑通。
- 写入：`insert / update / delete`，`set` 里可以是表达式；更新、删除的条件全被跳过时拒绝执行（`error.UnconditionalWrite`），里面用多对一导航是编译错误（同 easy-query-ts）。
- 构建器不可变：每一步返回新类型，`const base = chain.from(User).where(…)` 以后可以分别接不同的 `select` / `limit`。
- 也保留了不用代码生成的引用 `chain.ref(User)`：编译期展开，导航是字段（`u.company.city`，和 easy-query-ts 一模一样），
  但只能展开有限层（字段的类型造结构体时就要定）、ZLS 没有补全、关系多时编译慢（见下表）。

编译耗时（和 1.3 同一口径：50 个实体、200 条查询、冷编译、自带后端，各量两次；基线 2.72～2.90 s）：

| 样板 | 代码生成的引用（导航是方法） | 编译期展开，3 层 | 编译期展开，2 层 | 对照：第一版字面量 |
|---|---|---|---|---|
| 每个实体 2 个关系 | — | 4.15 / 4.30 s | 3.93 / 4.04 s | 3.59 / 3.76 s |
| 每个实体 6 个关系（4 多对一 + 2 一对多） | **3.97 / 3.91 s** | 13.53 / 13.46 s | 6.25 / 5.39 s | 3.89 / 3.85 s |

编译期展开要把每条路径的类型都预先造出来：6 个关系、展开 3 层是 6 + 36 + 216 ≈ 258 个类型，每个被查的根实体一份，约 0.2 s。
代码生成的引用只分析用到的路径，和第一版的字面量一样，每条查询约 5 ms。

后来补上的（都有单元测试、补全探针和报错用例）：`groupBy` / `having` 和聚合（结果类型按聚合算：count i64、sum / avg / max / min 可空）、
一对多上的 `sum` / `avg` / `max` / `min` 子查询、`first` / `count` / `exists` / `toPage`、`offset`、结果里的嵌套对象（`company: ?CompanyCard`，按同名的多对一取）、
软删除（`pub const soft_delete`：根表 WHERE、JOIN 的 ON、子查询、对象树的第二条查询都加，`withDeleted()` 关掉）。

还没做的逐项列在 [parity.md](parity.md)（显式 join、窗口函数、每父项 `limit`、函数库、`caseWhen`、upsert、多对多……），
每项都写了打算的写法；都是在同一个框架里加类型和 IR 节点，没有新的未知数。

要用户定的：

1. **生成的引用怎么放**：① 生成文件进仓库（放在实体旁边），`zig build gen-refs` 重生成，`zig build test` 里检查和实体对得上；
   ② 构建脚本每次生成到缓存目录、不进仓库。建议 ①：ZLS 和人都能直接看到生成的代码，和 zig-world 生成 Vulkan 绑定、Unicode 表的做法一致。
2. **第一版的写法留不留**：建议只留链式；查询文字（C）可以当局部的补充（`chain.sql(…)` 写原生片段，同 easy-query-ts 的 sql 标签模板）。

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

### 1.2 各种前端共用一套 IR 和渲染

```
前端（chain；第一版的 literal / proxy / text / dto） → IR（列、比较、AND/OR、EXISTS、COUNT、可选条件）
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

- **没有 lambda**：easy-query 的 `u.posts().any(p -> ...)` 写不出来。第二版用导航上的 `it` 当元素（`const p = u.posts.it;`），可选条件用 `if … else null`。
- **结构体的字段类型造类型时就要定**：没有懒字段，互相引用的导航写成字段只能限层数展开；方法的返回类型用到才分析，写成方法就不限。
  `@Struct` 造的类型不能带方法，所以「导航是方法」只能代码生成。
- **ZLS 不执行编译期代码**：`@Struct` 造的类型（编译期展开的引用、形状推出的结果行）没有补全；匿名结构体字面量没有目标类型，也没有补全。
  调用方自己声明的结构体（实体、DTO）和代码生成的引用 ZLS 看得见。
- 匿名字面量里的数字是 `comptime_int`：存进表达式字段前要定成 `i64`，取参数的函数返回类型不能是只在编译期存在的类型（实验里踩过，已修）。

## 2. 第一版的写法（对照；用户看过，说都不满意）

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
| 编辑器 | 没补全 | 没补全 | 字符串里没补全和高亮 |

不满意的地方（和 easy-query-ts 比）：A 写不出表达式，只是配置不像代码；B 要写 `.c.`、`one(.x)` / `many(.x)`、子查询的表要先 `ref()`；C 是另一门语言；
都没有链式调用和「形状即结果」的 select。第二版（第 0 节）按 easy-query-ts 重做，前端可以换，IR 和渲染没动。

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
