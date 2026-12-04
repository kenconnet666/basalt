# 查询 DSL 和总体设计：实验结论与待定选项（2026-12-03）

代码在 `src/`（ORM 在 `src/orm/`），工具在 `tools/`。`zig build test` 跑单元测试，`zig build test-completion` 用真的 ZLS 查补全，`zig build test-errors` 查编译报错，
`zig build test-all` 三个一起跑；`zig build test-sql` 把测试里的 SQL 拿到 PG 和 MySQL 容器（`db.sh`）里 PREPARE。本文先写量过、跑过的结论，再列待用户定的选项和我的建议。和 easy-query-ts 逐项对照的功能清单见 [parity.md](parity.md)。

## 0. 推荐写法：链式 + 代码生成的引用 + 声明的结果类型（`src/orm/chain.zig`）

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

const j = refs.post.as("j");                           // 显式 join：带别名的引用，和 refs.post 同一个类型
chain.from(User).leftJoin(j, .{j.user_id.eq(u.id)}).select(struct { id: i64, title: ?[]const u8 }, .{ .title = j.title })
chain.from(Post).select(Ranked, .{ .rn = chain.rowNumber().over(.{p.user_id}, .{p.score.desc()}) })   // 窗口函数
chain.insert(Company).values(.{ .name = "Acme", .city = "HZ" }).onConflict(.{c.name}).merge(.{c.city})  // upsert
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

### 0.1 补全（ZLS 0.17.0 实测：`zig build test-completion` 起 ZLS，在 `src/orm/completion.zig` 的 49 个位置发 completion 请求）

| 位置 | 补全出来的 |
|---|---|
| `u.` | 列 `id`、`name`、`age` ……，导航 `company()`、`posts()`、`roles()`（多对多），显式 join 用的 `as(别名)` |
| `u.posts().` | `it`、`where`、`orderBy`、`any`、`none`、`count`、`sum` / `avg` / `max` / `min`、`toList` |
| `u.name.`（文本列） | 比较、`in notIn isNull isNotNull asc desc count max min`，`like startsWith endsWith contains lower upper trim length` |
| `u.age.`（数字列） | 比较、`in notIn isNull isNotNull asc desc count max min`，`between plus minus times div abs sum avg`（没有 `like`） |
| `u.age.plus(1).`、`u.name.length().` | 数字的方法集；`u.name.lower().` 是文本的方法集 |
| `chain.rowNumber().`、`p.score.sum().over(…).` | `over`；`asc desc` |
| `refs.post.as("j").` | 和 `refs.post.` 一样 |
| `chain.count().`、`p.score.max().` | `eq ne lt le gt ge asc desc`（聚合可以进 having / orderBy） |
| 查询上 | `where orderBy select groupBy having limit offset withDeleted toList first count exists toPage render` |
| `page.`、`page.rows[0].`（`toPage` 的结果） | `rows total page size`、结果类型的字段 |
| `nested[0].company.?.`（嵌套对象） | 子结果类型的字段 |
| `rows[0].`（`select(UserCard, …)` 的结果，**不写类型标注**，顺着 where / orderBy / select / toList 推下来） | `id: i64`、`company: ?[]const u8` |
| 就地写的 `select(struct { … }, …)` 的结果 | 一样能补全 |
| 不写 select 时的结果行 | 实体的列 |
| 对照：编译期展开的引用 `chain.ref(User).`（已删） | 0 项 |
| 对照：由形状推出的结果行（已去掉） | 给的是实体的列——**错的**：`Row = if (没写 select) 实体 else 推出的类型` 这种分支 ZLS 算不了，取了第一支 |

做对补全的几条（写进了代码）：结果类型直接是 `Query` 的类型参数，不是编译期算出来的；生成的列把类型写成字面的 `i64`、`?i32`，
可空性单独传（`NumCol(scope, path, "age", ?i32, nullable)`），否则 ZLS 显示 `Col(either type)`；列的类别（文本 / 数字 / 其他）在生成时选好；
比较方法在各类型上直接定义（别名在链式表达式上会被 ZLS 丢掉）。全部规律和 ZLS 上发现的问题见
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
no field or member function named 'sum' in 'chain.Text(…"title"…)'      // 文本列没有 sum
merge: column 'city' is not in values(...)
the ON condition of join 'j' navigates from 'j', which is not joined yet; compare foreign keys instead
```

全部 30 个用例在 `src/orm/compile_errors.zig`（还有比较的类型、列当条件、元素用在 any 外面、写入的列名和类型、更新里用导航、
join 的别名和 ON、left join 的可空、upsert 的列、窗口放进 groupBy 等）。

结果类型是普通结构体，可以直接当 HTTP 接口的响应类型（`std.json` 序列化），多处复用。easy-query-ts 的视图（`defineView`）在这里就是
「结果类型 + 一个返回映射的函数」。

### 0.3 实现和已经验证的

- 引用由 `refgen.zig`（约 90 行，`zig build gen-refs`）生成：它 `@import` 实体模块，给每个实体写一个普通的泛型结构体（示例实体的生成结果见 `refs.zig`，
  进仓库，`zig build test` 核对它和实体对得上），
  列是零大小的字段，导航是方法。和 easy-query Java 版用 APT 生成代理类一个思路，列比 Java 的 `u.name()` 少一对括号。
  方法的返回类型用到才分析：层数不限（`refs.comment.post().user().company().city` 走四层），只展开用到的路径。
- 引用的路径在类型里，条件的结构编译期已知，降到 `orm.zig` 的 IR（和第一版同一套，同一条查询得到的 SQL 逐字相同）。
- 可选条件：元素类型是 `?条件`，运行期看是不是 null 决定留不留；编译期就是 null 的直接丢掉。
- 每个 `toList` 一条第二查询，按父键 `= ANY()` 批量取回、按 `__parent` 拼回父项；导航上的 `where` / `orderBy` 进第二条查询。两层 `toList` 用假执行器跑通。
- 写入：`insert / update / delete`，`set` 里可以是表达式；更新、删除的条件全被跳过时拒绝执行（`error.UnconditionalWrite`），里面用多对一导航是编译错误（同 easy-query-ts）。
- 构建器不可变：每一步返回新类型，`const base = chain.from(User).where(…)` 以后可以分别接不同的 `select` / `limit`。
- 对照过不用代码生成、编译期用 `@Struct` 展开的引用（导航是字段，`u.company.city`，和 easy-query-ts 一模一样）：
  只能展开有限层（字段的类型造结构体时就要定）、ZLS 补全是 0 项、关系多时编译慢（见下表），已删。

编译耗时（50 个实体、200 条查询、冷编译、自带后端，各量两次；基线 2.72～2.90 s；样板由 `tools/stress_gen.zig` 生成）：

| 样板 | 代码生成的引用（导航是方法） | 编译期展开，3 层 | 编译期展开，2 层 | 对照：第一版字面量 |
|---|---|---|---|---|
| 每个实体 2 个关系 | — | 4.15 / 4.30 s | 3.93 / 4.04 s | 3.59 / 3.76 s |
| 每个实体 6 个关系（4 多对一 + 2 一对多） | **3.97 / 3.91 s** | 13.53 / 13.46 s | 6.25 / 5.39 s | 3.89 / 3.85 s |

编译期展开要把每条路径的类型都预先造出来：6 个关系、展开 3 层是 6 + 36 + 216 ≈ 258 个类型，每个被查的根实体一份，约 0.2 s。
代码生成的引用只分析用到的路径，和第一版的字面量一样，每条查询约 5 ms（这是当时的数；正式核心之后的见 1.3 节）。

后来补上的（都有单元测试、补全探针和报错用例）：`groupBy` / `having` 和聚合（结果类型按聚合算：count i64、sum / avg / max / min 可空）、
一对多上的 `sum` / `avg` / `max` / `min` 子查询、`first` / `count` / `exists` / `toPage`、`offset`、结果里的嵌套对象（`company: ?CompanyCard`，按同名的多对一取）、
软删除（`pub const soft_delete`：根表 WHERE、JOIN 的 ON、子查询、对象树的第二条查询都加，`withDeleted()` 关掉）、
显式 join（`refs.post.as("p")` + `innerJoin` / `leftJoin`，left join 的列在结果里必须可空）、多对多（`orm.manyToMany`，写法同一对多）、
按列类型的函数库（文本 / 数字 / 其他三个方法集）、`between` / `notIn` / `endsWith` / `contains`、窗口函数（`rowNumber().over(…)`、聚合 `.over(…)`）、
upsert（`onConflict(.{列}).ignore()` / `merge(.{列})`）、MySQL 方言。测试里的每句 SQL 都拿 PG 17 和 MySQL 8.4 容器 PREPARE 过（`zig build test-sql`）。

还没做的逐项列在 [parity.md](parity.md)（每父项 `limit`、派生表 / CTE、`caseWhen`、主键声明、租户、动态查询的公开写法……），
每项都写了打算的写法；都是在同一个框架里加类型和 IR 节点，没有新的未知数。

用户 2026-12-03 定：

1. **生成的引用进仓库**（放在实体旁边），实体变了 `zig build gen-refs`，`zig build test` 里检查和实体对得上。ZLS 和人都能直接看到生成的代码。
2. **只留链式写法**，第一版（第 2 节）的代码已删。原生 SQL 片段以后用 `chain.sql(…)` 补（同 easy-query-ts 的 sql 标签模板）。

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

### 1.2 一套 IR、两个阶段共用的规划器、方言

```
前端（chain.zig，编译期做类型检查） → IR（orm.zig：列、比较、AND/OR、EXISTS、聚合、可选条件……）+ 元数据（Table：表名、列、关系）
  → 规划（sql.zig）：分配别名、多对一路径变 LEFT JOIN、一对多变相关子查询、按方言写 → 模板（片段 + 带条件的部分）
  → 渲染：取参数、决定可选部分写不写、写参数位（PG 的 $n、MySQL 的 ? 和展开的 IN (?, ?)）
```

- **规划器只看 IR 和元数据**（都是不含 `type` 的普通数据；元数据由 `orm.tableOf(E)` 在编译期从实体生成，关系用指针互相指向），
  同一份代码在编译期跑（`sql.compile`，写错是编译错误）、在运行期跑（`sql.planSelect`，写错是 `error.InvalidQuery` 加同一句原因）。
  两者只差在增长的列表：编译期用 `++` 拼常量，运行期用分配器（`@inComptime()` 分支）。
- 每条语句按顺序走一遍，片段分成若干部分，顶层的 FROM（含隐式 join）最后拼、放在列后面；子查询的 JOIN 要写在它的 WHERE 前面，
  第一次写子查询时先把它里面走一遍只登记，再写。收尾时把相邻的文字合成一段（不合并时一列是好几段，渲染慢两倍多）。
- 方言在执行器的类型上声明（`pub const dialect: sql.Dialect = .postgres;`），模板按它在编译期规划。
- 没有可选部分时**整条 SQL 是编译期常量**（`Template.constant`），渲染只取参数。

渲染耗时（ReleaseFast，每条结果和参数分配在每次重置的 arena 里，200 万次取平均，各量两次）：

| 场景 | 耗时 |
|---|---|
| 链式查询：两个可选条件 + 隐式 join + 排序 + limit（4 个参数、约 200 字节） | 252 / 243 ns（重写前 173 ns，当时写进固定缓冲、不分配） |
| 常量模板（2 个参数） | 61 / 52 ns |
| 运行期规划 + 渲染（动态查询，字段名来自字符串，含一个隐式 join） | 1.6 / 1.6 µs |
- 写错都是编译错误（见 0.2 节和 `compile_errors.zig`）。报错先显示库里 `@compileError` 那一行，调用处在 “called at comptime here” 链的末尾（Zig 的限制），
  所以报错文字里要写清楚是哪个字段、怎么改。

### 1.3 编译耗时

50 个实体、200 条查询（两层导航、子查询里再导航、可选条件、排序分页），自带后端，本地缓存每次新建、只编这 200 条（`--test-filter`），各量两次：

| | 比基线多 | 每条 |
|---|---|---|
| 重写前（规划器直接拿 `type`，只能在编译期跑） | 1.46 / 1.77 s | 约 8 ms |
| 正式核心（规划器只看元数据，编译期和运行期共用） | 2.52 / 2.41 s | 约 12 ms |

其中前端（类型检查、降成 IR）约 7 ms，两版一样；多出来的是规划。增量编译时只重算改动的那条查询。

调的时候量出来的编译期代价（Zig 0.17.1，写编译期要跑的代码时参考）：

- `++` 每次都把已有的内容复制一遍，且每次有几十微秒的固定开销：逐段 `++` 拼 80 段字符串要 22 ms。改成先收集片段、
  算好总长度后在刚好那么大的数组里 `@memcpy`（`sql.join`）。
- 往编译期可变数组里存一个元素也要约 25 µs，和 `++` 差不多：省时间只能靠少做事。所以语句只走一遍（子查询里的东西先登记再写，只有它们走两遍），
  编译期写的文字按部分合成一段，列写成 `t0.` + 列名两段。
- `std.fmt.comptimePrint` 一次约 2 ms（相同参数会记住）：别名表、`$n` 用手写的数字转字符串。
- 元数据的查找在编译期交给只收编译期参数的函数，Zig 记住结果，同一组参数只算一次。

量法：对同一个文件跑 100 次不同参数的 `sql.compile`，和只跑 1 次的比（`zig build --time-report` 把编译期执行算在调用处的声明上，拆不开）。
还能再省的地方：编译期的列表先计数、再在定长数组里一次填好；查询多到编译变慢时再做。

### 1.4 服务端

- Windows 上 `std.Io.Evented` 是 `void`（0.17.1 只有 Linux 的 io_uring、BSD 的 kqueue、苹果的 Dispatch），只有 `std.Io.Threaded`（线程池 + 阻塞调用）。
  `C:\code\refs\zio` 是完整实现 `std.Io` 接口的协程运行时，Windows 上走 IOCP。**业务代码写在 `std.Io` 接口上，入口处换实现即可**。
- `std.http.Server` + `std.Io.Threaded` 在本机回环地址上实测收发成功（`src/router.zig` 的测试）。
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

- **没有 lambda**：easy-query 的 `u.posts().any(p -> ...)` 写不出来。用导航上的 `it` 当元素（`const p = u.posts().it;`），可选条件用 `if … else null`。
- **结构体的字段类型造类型时就要定**：没有懒字段，互相引用的导航写成字段只能限层数展开；方法的返回类型用到才分析，写成方法就不限。
  `@Struct` 造的类型不能带方法，所以「导航是方法」只能代码生成。
- **ZLS 不执行编译期代码**：`@Struct` 造的类型（编译期展开的引用、形状推出的结果行）没有补全；匿名结构体字面量没有目标类型，也没有补全。
  调用方自己声明的结构体（实体、DTO）和代码生成的引用 ZLS 看得见。
- 匿名字面量里的数字是 `comptime_int`：存进表达式字段前要定成 `i64`，取参数的函数返回类型不能是只在编译期存在的类型（实验里踩过，已修）。

## 2. 第一版的写法（用户看过，都不满意；代码已删）

| 写法 | 样子 | 为什么不要 |
|---|---|---|
| A 字面量（Prisma / jetquery） | `.where = .{ .age = .{ .ge = opt(min_age) }, .posts = .{ .any = .{ .score = .{ .gt = 10 } } } }` | 写不出表达式（列对列、算术、函数），是配置不像代码；字面量里没有补全 |
| B 代理（早期 easy-query / drizzle） | `u.c.age.ge(…)`、`u.one(.company).c.city`、`u.many(.posts).ref()` | 要写 `.c.`、`one(.x)` / `many(.x)`，子查询的表要先 `ref()`；引用是 `@Struct` 造的，没有补全 |
| C 查询文字（JPQL / EdgeQL） | `"where age >= :min_age? and posts.any(score > :score)"` | 另一门语言，字符串里没有补全和高亮；编译期解析每条多 4 ms |
| D 按 DTO 声明取（`pub const paths = .{ .company_name = "company.name" }`） | 和 A / B / C 搭配 | 路径写在字符串里；由 `select(T, 映射)` 取代，对象树（第二条查询）的做法留下了 |

## 3. SQL 在什么时候生成（已定、已做）

用户 2026-12-03 定：先做正式核心，即**两个阶段共用同一份规划器**（实现见 1.2 节）。另外两个选项没选：全在编译期（原型的做法，
任意的动态排序、条件树做不了）、全在运行期（easy-query-ts 的做法，写错变成运行期错误、每条多约 2 µs）。
类型检查留在前端（编译期）；运行期拼出来的部分（字段名来自请求）由规划器对着元数据检查。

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

1. 核心：元数据 + IR + 两个阶段共用的规划器 + PG / MySQL 渲染；选定的写法和 DTO；SQL 文字断言和实库 PREPARE 的测试。**（已做）**
2. PG 驱动 + 连接池 + 实库测试。**（已做：用户 2026-12-03 定用 pg.zig 当依赖，basalt 只写执行器 `postgres.Db`）**
3. 写入（insert / update / delete / upsert）、事务。
4. HTTP 服务（`std.Io`）、路由、JSON、一个示例应用。
5. 拦截器（租户、软删除，在 IR 上加条件，所有写法都生效）、迁移、SQLite / MySQL。拦截器的方案见第 6 节。

## 6. 待定：拦截器、写入时自动填列、乐观锁（方案，2026-12-03）

参考了 easy-query 的 `PredicateFilterInterceptor`、`EntityInterceptor`、`@Version`，以及 easy-query-ts 的 `tenant()`、`touch()` 和列修饰器 `version()`、`$default`、`$onUpdate`
（见 easy-query-ts 的 `docs/decisions/0003-extension-points.md`、`docs/features/ts-column-rules.md`）。
它们有两个共同点：

- **规则写一处，所有写法都生效**：查询、导航的 JOIN 和子查询、第二条查询，以及增删改。
- **运行期的值来自请求上下文**：当前租户、当前用户这类值，Java 版放在 ThreadLocal，TS 版放在 AsyncLocalStorage。

basalt 要先定两件事：运行期的值从哪来（6.1），规则写在哪（6.2）。

### 6.1 运行期的值从哪来

| 选项 | 写法 | 好处 | 坏处 |
|---|---|---|---|
| **A 执行器带上下文（推荐）** | `const db = pool.with(Ctx{ .tenant_id = req.tenant, .user_id = req.user });`，之后照常 `from(User).toList(db, arena)`；`db.begin()` 得到的事务也带着上下文 | 上下文的类型编译期已知：实体要租户而执行器的上下文里没有 `tenant_id` 时，编译就报错，不会漏加条件。没有全局状态，`std.Io` 换成协程也没影响。`with` 只是一个值（指针 + 上下文），每个请求一份。`Ctx` 是自己声明的结构体，ZLS 能补全 | 处理器要把 `db` 往下传（本来就要传） |
| B 线程局部变量 | 实体上写 `pub fn tenant() i64`，读一个 `threadlocal var` | 不用传 | 状态是隐式的，忘了设就是运行期错误。协程式的 `std.Io` 里一个线程交替跑多个请求，值会串 |
| C 每条语句给 | `.ctx(.{ .tenant_id = t })` | 显式 | 租户条件的价值就在于不会忘；逐条写等于没有这个功能 |

### 6.2 规则写在哪

| 选项 | 写法 | 好处 | 坏处 |
|---|---|---|---|
| **A 实体上声明（推荐）** | `pub const tenant = .tenant_id;`<br>`pub const version = .version;`<br>`pub const on_insert = .{ .created_at = orm.now, .created_by = orm.ctx(.user_id) };`<br>`pub const on_update = .{ .updated_at = orm.now };` | 和已有的 `soft_delete`、`primary_key` 写法一致。规则进元数据 `Table`，规划器在软删除加条件的那几处一起加（根表 WHERE、JOIN 的 ON、子查询、第二条查询）。计划不依赖执行器类型，`render(.postgres, arena)` 照旧能测 | 每个有租户列的实体都要写一行 |
| B 上下文类型上声明 | `const Ctx = struct { tenant_id: i64, pub const rules = .{ orm.tenant(.tenant_id), orm.onUpdate(.updated_at, orm.now) }; };`，对所有有这一列的实体生效 | 写一次 | 计划要按执行器类型分别规划，编译耗时乘以上下文类型的个数；`render` 要改成传执行器类型；看实体的声明看不出它会被过滤 |

自定义过滤（数据权限之类）两种做法都放得下：实体上写 `pub fn filter(e: anytype, ctx: anytype)`，返回一个条件。

### 6.3 具体规则（按 6.1 A + 6.2 A）

**租户**：`pub const tenant = .tenant_id;`，值取上下文里的同名字段。

- **读**：加条件的位置和软删除相同，即根表 WHERE、JOIN 的 ON、子查询、第二条查询；多对多的中间表如果有租户列也加。
- **改、删**：WHERE 里加 `tenant_id = $n`。这个条件不算作「有条件」：只剩租户条件的 update 仍然是 `error.UnconditionalWrite`。
- **插入**：租户列从上下文填；在 `values` 里写租户列是编译错误。
- **关掉**：单条语句用 `.without(.tenant)`，后台任务整段用 `db.without(.tenant)`。软删除现在的 `withDeleted()` 并进来，改成 `.without(.soft_delete)`。参数是枚举，ZLS 能补全。

**自动填列**：实体上声明 `on_insert` / `on_update`。值有三种：

- `orm.now`：写成 SQL 的 `now()`，取库里的时间，所以不用先给 `Value` 加时间类型。
- `orm.ctx(.user_id)`：取上下文的字段。
- 函数 `fn (ctx: anytype) T`：比如生成 uuid。

优先级：

- `values(.{…})` / `set(.{…})` 里显式给了的列，用给的值。
- 传整个实体插入、`entity(row)` 更新时，规则覆盖实体里的值（和自增列的处理一样）。
- `entity(row)` 更新时不改 `on_insert` 的列。

**乐观锁**：`pub const version = .version;`，限整数列。

- **插入**：版本列写 0（和 `on_insert` 一样处理）。
- **`update(X).entity(row)` / `entities`**：生成 `SET …, version = version + 1 WHERE 主键 AND version = $v`。
- **`delete(X).entity(row)`**：WHERE 带上 `AND version = $v`。
- **`update(X).set(…)`**：不带版本条件，但版本照样加一，别人手里的旧版本随之失效。
- **改到 0 行时（行被别人改过或删了）**，两个选项：
  - ① 报 `error.VersionConflict`（推荐，easy-query 也是这样）。
  - ② 返回 0，由调用方判断。这和现在 entity 写入的「0 表示这行不在了」一致，但两种原因就分不开了。

**软删除的删除一侧**（和上面同一批做）：有 `soft_delete` 的实体，`delete(X)` 改写成 `UPDATE … SET deleted_at = now()`；`.hardDelete()` 才是物理删除。

### 6.4 事务里的 `lock`、`afterCommit`

- **`lock`**：做成查询链上的 `.forUpdate()`，如 `from(User).forUpdate().find(tx, arena, id)`，不另外做 `tx.lock`。这样能补全，where、select 照常能用；对不是事务的执行器调用时编译报错。
- **`afterCommit`：建议不做**。
  - Zig 没有闭包，回调得带一个上下文指针，写起来比 `try tx.commit(); 发通知();` 还啰嗦。
  - 它的用处是深层函数登记提交后的副作用；这可以由调用方收集起来，在 commit 之后再做。
  - 真用到时再加 `tx.afterCommit(ptr, fn)`。

### 6.5 推荐的组合

- 6.1 选 A，6.2 选 A；乐观锁改到 0 行时报错；锁行用 `forUpdate()`；`afterCommit` 不做。
- 实现上，带上下文的执行器是 `orm.Scoped(Db, Ctx)`，`Db` 和 `Tx` 都有 `with`。
- 链式前端从执行器取出 `ctx`，参数按 `ctx.字段` 的路径取，和第二条查询取父键用的是同一种扩展参数。
