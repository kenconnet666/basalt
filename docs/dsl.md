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

### 0.1 补全（ZLS 0.17.0 实测：`zig build test-completion` 起 ZLS，在 `src/completion.zig` 的 49 个位置发 completion 请求）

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
| 查询上 | `where orderBy select groupBy having limit offset without forUpdate sortBy table toList first count exists toPage render` |
| `parseTableRequest(…)` 的结果 | `page page_size sort total filters searches condition params param` |
| `.without(.`、`db.without(.`（参数是枚举 `orm.Filter`） | `soft_delete tenant` |
| `db.with(.{ … }).`（带上下文的执行器） | `query exec begin without` |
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

全部 30 个用例在 `src/compile_errors.zig`（还有比较的类型、列当条件、元素用在 any 外面、写入的列名和类型、更新里用导航、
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
软删除（`pub const soft_delete`：根表 WHERE、JOIN 的 ON、子查询、对象树的第二条查询都加，`.without(.soft_delete)` 关掉）、
租户 / 自动填列 / 乐观锁 / `forUpdate()`（第 6 节）、
显式 join（`refs.post.as("p")` + `innerJoin` / `leftJoin`，left join 的列在结果里必须可空）、多对多（`orm.manyToMany`，写法同一对多）、
按列类型的函数库（文本 / 数字 / 其他三个方法集）、`between` / `notIn` / `endsWith` / `contains`、窗口函数（`rowNumber().over(…)`、聚合 `.over(…)`）、
upsert（`onConflict(.{列}).ignore()` / `merge(.{列})`）、MySQL 方言。测试里的每句 SQL 都拿 PG 17 和 MySQL 8.4 容器 PREPARE 过（`zig build test-sql`）。

和 easy-query-ts 逐项的对照、还没做的几项列在 [parity.md](parity.md)。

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
| 一个可选条件 + orderBy + limit（2026-12-03 重量） | 200 / 185 ns |
| 同上 + `sortBy("-age,name", .all)`（含解析排序参数） | 307 / 351 ns |
| `table`：解析查询串 + 表头多选 + 关键字 + 排序 + 分页，运行期规划、渲染（带 total，不 COUNT；不连库） | 3.5 / 3.0 µs |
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
- `std.http.Server` + `std.Io.Threaded` 在本机回环地址上实测收发成功；正式的 HTTP 服务见第 8 节。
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
| HTTP、路由和注入 | 见第 8 节 | 见第 8 节 |
| 和 zig-world 的关系 | 包依赖（`build.zig.zon` 写路径）/ 另起进程走 HTTP | 先不定，等 zig-world 真要服务端时再说 |

## 5. 定下来以后的阶段（草案）

1. 核心：元数据 + IR + 两个阶段共用的规划器 + PG / MySQL 渲染；选定的写法和 DTO；SQL 文字断言和实库 PREPARE 的测试。**（已做）**
2. PG 驱动 + 连接池 + 实库测试。**（已做：用户 2026-12-03 定用 pg.zig 当依赖，basalt 只写执行器 `postgres.Db`）**
3. 写入（insert / update / delete / upsert）、事务。
4. HTTP 服务（`std.Io`）、路由、JSON、一个示例应用。**（已做，见第 8 节）**
5. 拦截器（租户、软删除，在 IR 上加条件，所有写法都生效）、迁移、SQLite / MySQL。拦截器见第 6 节（已做）。

## 6. 拦截器、写入时自动填列、乐观锁（用户 2026-12-03 定、已做）

参考了 easy-query 的 `PredicateFilterInterceptor`、`EntityInterceptor`、`@Version`，以及 easy-query-ts 的 `tenant()`、`touch()`、列修饰器 `version()` / `$default` / `$onUpdate`。
用户按推荐定了：

- **运行期的值来自执行器的上下文**：`db.with(.{ .tenant_id = t, .user_id = u })` 返回 `orm.Scoped`，查询和写入照常写，`begin()` 开的事务也带着上下文。
  实体要的字段上下文里没有时编译报错，所以不会漏掉租户条件。
  没选的两种：线程局部变量（隐式状态；协程式的 `std.Io` 里一个线程交替跑多个请求，值会串）；每条语句自己传（等于没有租户功能）。
- **规则写在实体上**：和 `soft_delete`、`primary_key` 一样是声明，进元数据 `Table`，规划器按它处理。
  没选的是声明在上下文类型上：每种上下文都要单独规划一遍，看实体的声明也看不出它会被过滤。
- **乐观锁改到 0 行时报 `error.VersionConflict`**。
- **锁行用查询链上的 `forUpdate()`**，不另做 `tx.lock`。
- **`afterCommit` 不做**：Zig 没有闭包，回调要带上下文指针，不如调用方收集起来、在 `try tx.commit();` 之后做。

```zig
pub const Note = struct {
    id: i64, tenant_id: i64, title: []const u8, version: i64, token: []const u8,
    created_by: i64, created_at: i64, updated_at: ?i64, deleted_at: ?i64,

    pub const table = "t_note";
    pub const tenant = .tenant_id;                // 读、改、删加 tenant_id = 上下文的值，insert 时从上下文填
    pub const optimistic_lock = .version;         // insert 写 0，update 加一，entity(row) 带版本条件
    pub const soft_delete = "deleted_at";         // delete 改写成 UPDATE … SET deleted_at = 当前时间
    pub const on_insert = .{ .created_by = orm.ctx(.user_id), .created_at = orm.now, .token = newToken };
    pub const on_update = .{ .updated_at = orm.now };
};

const db1 = db.with(.{ .tenant_id = req.tenant, .user_id = req.user });
_ = try chain.update(Note).entity(row).execute(db1, arena);       // 别人先改过：error.VersionConflict
_ = try chain.from(Note).without(.tenant).count(db1, arena);       // 单条语句关掉；整段关掉用 db.without(.tenant)
var tx = try db1.begin(); defer tx.end();
const locked = try chain.from(Note).forUpdate().find(&tx, arena, id);
```

| 规则 | 行为 |
|---|---|
| 租户 | 条件加在根表 WHERE、JOIN 的 ON、子查询、第二条查询、多对多的中间表；update / delete 的 WHERE 也加。过滤条件不算作「有条件」，只剩它们的 update / delete 仍是 `error.UnconditionalWrite`。insert 时租户列从上下文填，自己写租户列是编译错误（`.without(.tenant)` 以后可以） |
| 关掉 | 语句上 `.without(.tenant)` / `.without(.soft_delete)`（查询、insert、update、delete 都有）；执行器上 `db.without(.tenant)`；`delete(X).hardDelete()` 就是 `.without(.soft_delete)` |
| 自动填列 | 值是 `orm.now`、`orm.ctx(.字段)` 或函数（`fn () T` / `fn (ctx: anytype) T`）。values / set 里显式给了的列用给的值；传整个实体 insert 时总是按规则填；`entity(row)` 更新时不改 on_insert 的列、租户列、软删除列，on_update 的列按规则写 |
| 乐观锁 | 整数列。insert 写 0；update（包括软删除改写的 UPDATE）`version = version + 1`，set 里显式给了就用给的；`update(X).entity(row)`、`entities`、`delete(X).entity(row)` 带 `AND version = $n`，改到 0 行是 `error.VersionConflict` |
| forUpdate | `FOR UPDATE OF 根表`（PG 不允许锁 LEFT JOIN 可空的一侧）；执行器不是事务时编译报错；count / exists 不锁 |

实现：

- 规划器统一处理这些规则。它需要的运行期值（租户、`orm.ctx`、函数）记成「上下文参数」（`Template.ctx`，序号排在前端参数后面）。
- 前端渲染时按名字从执行器的上下文取值、或调用实体上的函数，接在自己的参数后面。
- 执行器关掉的过滤条件（`Scoped.filters`）在编译期和语句上的合并后再规划，所以模板还是编译期常量。
- 语句的 `render(target, arena)`：target 可以是方言，也可以是执行器（按它的上下文和开关渲染）。

和方案的两处出入：

- 版本列的声明叫 `optimistic_lock`，不叫 `version`：Zig 里字段和声明不能同名，`pub const version = .version` 编不过。
- `orm.now` 写成库里的 Unix 毫秒（PG `CAST(EXTRACT(EPOCH FROM now()) * 1000 AS bigint)`），只能用在整数列上：`Value` 还没有时间类型，现在的时间列都是整数。软删除列因此也要是可空整数。

## 7. 动态查询（用户 2026-12-03 定、已做）

参考了 easy-query 的 `whereObject` / `orderByObject`，以及 easy-query-ts 的 `filterBy`、`sortBy`、`table(parseTableRequest(query))`（`packages/core/src/table.ts`）。
用户按推荐定了：

- **排序键来自请求时，编译期备好候选、运行期按键挑**（`sortBy`）。没选运行期规划：每次多约 1.6 µs，模板不能复用。
- **通用的表格请求照 easy-query-ts 的 `table(request)` 做**：请求格式相同，走运行期规划器。没选「只有表单」：对接表格组件时每一列都要手写。
- **严格模式**，每页上限 2000。

**表单式的筛选不另做 API**，用可选条件写：`.where(.{ if (form.name) |v| u.name.contains(v) else null })`。它有补全和类型检查，模板是编译期常量；
easy-query-ts 的 `filterBy(form, rules)` 在 Zig 里规则表是匿名字面量，键反而补全不出来。

```zig
// 排序键来自请求：候选是结果里的标量字段（.all），或自己列
const q = try chain.from(User).select(Card, .{ .company = u.company().name }).orderBy(.{u.id})
    .sortBy(form.sort, .all, &diag);                                  // form.sort = "-age,name" 或 "age desc, name asc"
_ = try chain.from(User).sortBy(form.sort, .{ .hot = u.posts().count(), .company = u.company().name }, &diag);

// 表格请求：GET /users?page=2&pageSize=20&sort=-age&filter.company=Acme&search.name=an&condition={…}
fn list(ctx: *Ctx, req: chain.TableRequest) !chain.Page(Card) {    // router 用 TableRequest.fromQuery 解析，不对时回 400
    var diag: chain.Diag = .{};
    return chain.from(User).select(Card, .{ .company = u.company().name })
        .table(ctx.db, ctx.arena, req, .{ .filterable = .all, .sortable = .all }, &diag);
}
```

| 部分 | 做法 |
|---|---|
| sortBy | 每个候选在编译期规划成模板里的一个 choice 部分；选中的键打包成一个整数参数（每个键一个字节：候选序号和倒序标记，最多 8 个键、126 个候选），渲染时 sort 部分按它写 `ORDER BY`，排在静态的 orderBy 前面。`.all` 有 select 时按结果的列名排（`ORDER BY company`，和前端看到的字段名一致），没有 select 时是实体的列。select 要写在 sortBy 前面（编译期检查） |
| table 的请求 | `chain.parseTableRequest(arena, 查询串, &diag)`：百分号和 `+` 解码；`filter.键`（多选，值在其中）、`search.键`（包含）、`sort`、`page`、`pageSize`（上限 2000）、`total`（带了就不再 COUNT）、`condition`（条件树 JSON），其余参数放进 `params` 交给使用方 |
| table 的白名单 | `.all` 是结果里的标量字段，条件用 select 里的那一项（导航的列也行）；也可以自己列 `.{ .name = u.name }`；没写的一项是都不允许。请求里的文字按字段的类型解析（整数、小数、布尔、枚举、文字），解析不了是错误 |
| 条件树 | 同组件库 ConditionBuilder：`{ field, op, value }` 或 `{ all / any: [...] }`、`{ not: ... }`；op 是 `eq ne gt gte lt lte between in notIn contains notContains startsWith endsWith exists empty isNull notNull`。between 的一端为空时不限；文字列上 exists / empty 把空串也算空 |
| 关键字 | `search.键` 和条件树的 contains / startsWith / endsWith 里的 `\ % _` 按字面匹配（加反斜杠；PG 和 MySQL 的 LIKE 默认都以反斜杠转义），只能用在文字列上 |
| 执行 | 请求拼出的条件和排序加进编译期降好的 IR（参数排在前端参数后面），用运行期规划器规划主查询和 COUNT；租户等过滤条件照常加，上下文字段按名字取值（不带请求部分的模板要的字段仍在编译期检查）。toList 的第二条查询照常跑 |
| 耗时 | sortBy 比不带它的同一条多约 120–150 ns（比方案里估的几十 ns 多：解析排序参数、按键写候选；没有其它带条件部分的查询还会因此不再是常量 SQL）；table 整条约 3–3.5 µs（见 1.2 节的表） |
| 报错 | 请求不对是 `error.InvalidRequest`，原因写进 `diag`（`cannot sort by 'city' (allowed: id, name, age, company)`、`'age' expects an integer, got 'old'`）；`.strict = false` 时忽略不认识的键。router 遇到 `error.InvalidRequest` 回 400 |

## 8. HTTP 服务（用户 2026-12-03 定、已做）

用户按推荐定了：

- **引擎**：`std.http.Server` + `std.Io`，不加依赖。没选 http.zig（多一个依赖，绕开 `std.Io`；它在 Windows 上也是一个连接一个线程）和 zio（现在没有证据说需要）。
- **处理函数拿到什么**：`App` 是全局的，`Ctx` 是自己声明的请求上下文，其余参数是按类型注入的提取器。没选 tokamak 式的运行期依赖注入容器（少了依赖到运行期才发现），也没选只给一个上下文。
- **中间件**挂在分组上，编译期展开。
- **错误体**用 RFC 9457 problem+json。
- **JSON 用强类型的**，和 zig-world 一样。直接移植了 zig-world 的 `src/core/data/jsonc.zig`、`typed.zig`，放在 `src/`：按类型严格解码、写回、从类型生成 JSON Schema。

```zig
pub const Api = http.Router(App, Ctx, .{
    .{ "GET /health", health },                                 // fn () []const u8
    .{ "/api", .{noStore}, .{                                   // 分组：前缀、中间件、路由
        .{ "GET /notes", listNotes },                           // fn (ctx: *Ctx, req: *http.Request, t: chain.TableRequest) !chain.Page(NoteCard)
        .{ "GET /notes/{id}", getNote },                        // fn (ctx: *Ctx, id: i64) !Note
        .{ "POST /notes", createNote },                         // fn (ctx: *Ctx, req: *http.Request, body: http.Json(NewNote)) !http.Created(Note)
        .{ "PUT /notes/{id}", editNote },                       // 版本对不上 → error.VersionConflict → 409
        .{ "DELETE /notes/{id}", deleteNote },                  // !http.NoContent
    } },
});

var listener = try addr.listen(io, .{ .reuse_address = true });
http.serve(io, gpa, &listener, Api.handler(&app), .{});        // 放进 io.concurrent，取消就是停机
```

完整的例子是 `examples/notes/main.zig`。跑它用 `zig build notes -- 8080`；它的集成测试在 `zig build test-sql` 里，在回环地址上用 `std.http.Client` 发真的请求。

| 部分 | 做法 |
|---|---|
| 文件 | `src/http/`：`server.zig`（请求、连接循环、限额、停机）、`router.zig`（路由表、分组、中间件、参数注入）、`response.zig`（返回值和错误转响应）。`src/basalt.zig` 是给应用 import 的入口（`@import("basalt")`） |
| 连接 | 每个连接交给 `Group.concurrent`。同时处理的连接数有上限（`max_connections`，满了不再 accept）。请求头上限 8 KiB（超了 431），请求体上限 1 MiB（超了 413），每个连接最多处理 1000 个请求（keep-alive）。每个请求一个 arena，同一连接上的请求复用这块内存 |
| 停机 | 取消 `serve` 的 Future：不再 accept，等请求头的空闲连接立刻关掉；正在处理的请求在取消保护里（`swapCancelProtection`），写完响应再关 |
| 上下文 | `Ctx.init(app, req) !Ctx` 只在用得到 Ctx 的路由上调：处理函数收 `*Ctx`，或者在有中间件的分组里。所以公开路由（`/health`）不受它的鉴权影响。有 `deinit` 就在响应后调 |
| 参数注入 | 能注入的参数：<br>• `*App`、`*Ctx`、`*Request`<br>• `Path(struct{ id: i64 })`：名字在编译期和路由里的 `{id}` 对上<br>• `Query(T)`<br>• `Json(T)`：按类型严格解码；不认识的键、缺的键、类型不对都是 400，原因带路径和行列号<br>• 有 `fromRequest` 或 `fromQuery` 的类型（如 `chain.TableRequest`）<br>• 其余标量按顺序对应路径参数<br>参数类型注入不了、路径参数没被接收、Path 的字段不在路由里，都是编译错误 |
| 中间件 | `fn (ctx: *Ctx, req: *Request, next: anytype) !Response`，`try next.run()` 往下走。处理函数的错误在到达中间件前已经变成错误响应，日志类中间件看得到状态码 |
| 响应 | 普通值 → 200 JSON（按类型写，字段名照 Zig 原样）；`[]const u8` → 纯文本；`Created(T)` → 201，可带 Location；`void` / `NoContent` → 204；`Response` 原样；有 `respond(self, arena)` 的类型自己写。响应头里有换行就回 500（std 只在安全构建里断言） |
| 错误 | 错误名对应状态码：<br>• `NotFound` → 404<br>• `InvalidRequest`、`BadRequest` → 400<br>• `Unauthorized` → 401<br>• `Forbidden` → 403<br>• `VersionConflict`、`Conflict`、PG 的 `UniqueViolation` / `ForeignKeyViolation` → 409<br>• `PayloadTooLarge` → 413<br>• 其余 → 500，响应不带错误名，交给 `App.onError`（没有就记日志）<br>`App.errorStatus` 可以补充或覆盖。没有这条路由是 404，路径对但方法不对是 405。4xx 的 detail 来自 `req.diag`：`table(…, &req.diag)`、`sortBy`、提取器都往里写 |

压测（2026-12-03，`oha -z 10s -c 50`，示例应用 ReleaseFast + LLVM，本机 Windows；PG 在 WSL2 的 Docker 里，连接池 8 个连接）：

| 接口 | 吞吐 | p50 / p99 |
|---|---|---|
| `GET /health`（不碰库） | 93 000 req/s | 0.51 / 0.93 ms |
| `GET /api/notes/100`（按主键查一行，带租户条件） | 3 800 req/s | 12.7 / 27 ms |
| `GET /api/notes?pageSize=20&sort=-id&search.title=note`（table：运行期规划，列表 + COUNT 两条查询） | 1 800 req/s | 25 / 85 ms |

查库的两个接口卡在连接池（8 个连接）和 WSL2 的网络上，HTTP 层本身每秒能处理 9 万多个请求，现在不需要换引擎。

PG 的错误（自己定的，接在 HTTP 后面做）：连接池上的执行器 `postgres.Db` 会被并发的请求共用，不再有可变的状态（原来的 `db.last_error`
会被同时出错的请求互相覆盖）。PG 报的错按 SQLSTATE 分成具名错误（`postgres.ServerError`：`UniqueViolation` 23505、`ForeignKeyViolation` 23503、
`NotNullViolation`、`CheckViolation`、`SerializationFailure`、`DeadlockDetected`、`QueryCanceled`，其余 `error.PG`），上层按名字处理；
原因的细节（SQLSTATE、约束名、消息）在事务的 `tx.last_error` 里（事务只有一个使用者），要细节就把语句放进事务。

已知的限制：

- 请求体用 jsonc 解析，所以也接受注释和尾逗号，比标准 JSON 宽松。
- 没有路由树：路由按顺序逐条比较。几十条够用，多了再在编译期建前缀树。
- 没有超时：慢请求和空闲连接靠前面的反向代理。HTTPS 也交给反向代理（std 只有 TLS 客户端）。
- 示例应用借用测试用的 `Folder` / `Note` 实体。原因是 refgen 生成的引用按相对路径 import，做成包时再给示例单独的实体。

## 9. 派生表、CTE、UNION（用户 2026-12-03 定：先做常见用途的专门写法，通用的按代码生成做；都已做）

easy-query-ts 把子查询的结果当作「合成的派生实体」，列名取 select 的键（`asTable()`、`union`、`db.with` / `withRecursive`）。
basalt 的难点在补全：派生表的列引用要按结果类型造出来，而用真的 ZLS 0.17.0 实测：

| 写法 | 补全 |
|---|---|
| 参数类型是 `std.meta.FieldEnum(R)` 的方法，`t.col(.` | 没有 |
| `@Struct` 造的类型，`t.` | 没有 |
| 字段类型是调用方声明的结果类型 R，`t.row.` | 有（但字段的值是 i32 这类，不是能比较的列） |

所以通用派生表的列要有补全，只能代码生成，或者手写列引用。

用户按推荐定了：

- **先把常见用途做成专门写法**，都用实体自己的引用，有补全。
- **通用的派生表 / CTE / union**，按代码生成做：派生表的行类型声明在实体模块里，由 refgen 生成引用。
- **不做编译期造引用**（`t.col(.rn)`），因为没有补全。

通用的写法（移植 easy-query-ts 「后做」那组用例时做的；具体写法是自己定的）：

```zig
// 实体模块里：派生实体。列名就是字段名，名字是当 CTE 时的名字；refgen 给它生成 refs.top_post（列 + as + of）
pub const TopPost = struct { id: i64, user_id: i64, rn: i64, pub const derived = "top_post"; };

const t = refs.top_post;
const top = chain.from(Post).select(TopPost, .{ .rn = chain.rowNumber().over(.{p.user_id}, .{p.amount.desc()}) }).asTable();
top.where(.{t.rn.eq(1)}).orderBy(.{t.id}).toList(db, arena)           // FROM (…) t0 WHERE t0.rn = $1

adults.union_(minors).orderBy(.{na.name}).limit(10)                   // 两边选同一个派生实体；unionAll

const totals = chain.from(Big).with(big_q).groupBy(.{b.user_id}).select(Totals, .{ .total = b.amount.sum() });
chain.from(User).with(totals).innerJoin(refs.totals.as("t"), .{…})    // WITH big AS (…), totals AS (…) SELECT …
chain.from(Seq).withRecursive(anchor_q, step_q)                        // WITH RECURSIVE seq (n) AS (anchor UNION ALL step)

const s = refs.post_stats.as("s");
chain.from(User).leftJoin(s.of(stats_q), .{s.user_id.eq(u.id)})        // LEFT JOIN (…) t1 ON …
```

- 外层根表上的条件能换成子查询里的表达式时推进去（条件穿透）；子查询有窗口 / 聚合 / 分组 / 分页 / DISTINCT / UNION 时一条都不推。
- union_ 的两边结果类型不同、成员带 orderBy / limit，with 的查询不是选派生实体、CTE 读后面才定义的 CTE、读没有来源的派生实体、
  给派生实体建表，都是编译错误。
- CTE 写在查询上，不在执行器上（原版 `db.with('big', q)`）：查询不绑定库，哪条语句带哪些 CTE 在类型里。
- 子查询里不能有可选条件和 sortBy（和 in(子查询) 一样）。

先做的三项专门写法：

| 写法 | SQL | 说明 |
|---|---|---|
| `chain.from(Post).perGroup(.{p.user_id}, .{p.score.desc()}, 3)` | 里层加 `ROW_NUMBER() OVER (PARTITION BY … ORDER BY …) AS __rn`，外层 `SELECT * FROM (…) t_rn WHERE t_rn.__rn <= $n` | 每组前 n 条（派生表最常见的用途：按窗口结果过滤）。<br>n 是第三个参数，没用方案里的 `.limit(n)`：查询自己的 limit / offset 还要用来分页。<br>查询自己的 orderBy 在外层：里层把它的表达式各加一列 `__o0`…，外层按这些列排。limit / offset / toPage 也在外层。<br>和 groupBy、sortBy 一起用是编译错误。<br>对象树里「每个父项前 n 条」是同一段规划器代码 |
| `chain.descendantsOf(Dept, id, .{ .max_depth = 3 })`、`chain.ancestorsOf(Dept, id, .{})` | 前面加 `WITH RECURSIVE t_tree (node, depth) AS (起点 UNION ALL 递归的一步)`；根表照旧，条件里加 `t0.id IN (SELECT node FROM t_tree)` | 实体上声明 `pub const tree = .{ .parent = .parent_id };`，主键要是一列。<br>不含起点自己；最多 max_depth 层（默认 100，有环也会停）。<br>租户、软删除的条件在 CTE 里也加：走不到别的租户，也走不到删掉的节点下面。<br>返回普通的查询，where / select / 导航 / count / toPage 照常 |
| 分组查询、perGroup 的 `count()` / `toPage` | `SELECT COUNT(*) AS v FROM (…) t_g` | 原来分组查询的 count 是编译错误。exists 不管 perGroup（每组至少一条） |

## 10. 数据权限的过滤、写入后的审计事件（用户 2026-12-03 定、已做）

参考：

- easy-query 的 `PredicateFilterInterceptor`、审计日志（替换 `EntityExpressionExecutor`）；
- easy-query-ts 的 `filter(ref, entity, { kind })`、`afterWrite`。

用户按推荐定了：

- **数据权限的规则写在实体上**，运行期的值来自执行器的上下文，`without(.data_scope)` 关掉。
  没选的：规则登记在上下文类型上（每种上下文都要单独规划一遍）；只给共享的条件函数（每条语句都要记得加）。
- **审计是上下文类型上的 `onWrite` 钩子**，在同一个事务里写审计表。
  没选的：实体上按类型的钩子（工作量大，以后在它上面补）；每条语句的 `onExecute`（不知道业务含义，是日志、指标的事，要时另做）。

```zig
pub const Doc = struct {
    id: i64, owner_id: i64, title: []const u8, public: bool,
    pub const table = "t_doc";
    // 查：自己的和公开的；改、删：只有自己的。refs.doc_self 是「这张表本身」的引用，refgen 生成，有补全
    pub const data_scope = .{
        .select = .{chain.or_(.{ refs.doc_self.owner_id.eq(chain.ctxValue(.user_id)), refs.doc_self.public.eq(true) })},
        .update = .{refs.doc_self.owner_id.eq(chain.ctxValue(.user_id))},
        .delete = .{refs.doc_self.owner_id.eq(chain.ctxValue(.user_id))},
    };
};

const Ctx = struct {
    user_id: i64,
    pub fn onWrite(ctx: Ctx, db: anytype, ev: chain.WriteEvent) !void {        // 每次写入成功后
        _ = try chain.insert(AuditEntry).values(.{ .user_id = ctx.user_id, .action = @tagName(ev.kind), .table_name = ev.table,
            .affected = @as(i64, @intCast(ev.affected)) }).execute(db, ev.arena);  // db：同一个事务、不带上下文，不会递归
    }
};
var tx = try db.with(Ctx{ .user_id = uid }).begin();       // 查询自动加数据权限条件；写入后写审计表
```

| 部分 | 做法 |
|---|---|
| data_scope 的写法 | 元组是对所有语句都一样的条件；结构体 `.{ .select, .update, .delete }` 是按语句种类给，没写的种类用 select 的条件 |
| 降成 IR | 实体的元数据里在编译期降好。<br>• 常量（`true`、`"public"`）变成 SQL 字面量；字符串里有反斜杠不收（MySQL 默认当转义）。<br>• 运行期的值用 `chain.ctxValue(.字段)`：IR 里是新的 `ctx` 节点，规划器当上下文参数，渲染时从执行器的上下文取，缺字段是编译错误。普通查询里也能用 `ctxValue` |
| 加在哪 | 和租户同一处，规划器按表出现的别名写出来：根表的 WHERE、JOIN 的 ON、子查询、第二条查询、update / delete 的 WHERE（insert 不加）；递归 CTE 里也加 |
| 关掉 | 语句上 `.without(.data_scope)`，执行器上 `db.without(.data_scope)`（管理员的路径） |
| 限制 | 条件里只能用这张表自己的列，不能用导航和子查询。原因：隐式 join 进来的表在规划器里没有自己的作用域，导航没处挂。<br>这是和方案的出入；用到时再给隐式 join 的表也建作用域 |
| onWrite 的事件 | 种类（insert / update / delete / soft_delete）、表名、实体名、SQL 和参数、影响的行数、主键（按主键的写入是主键值，返回 id 的插入是新 id）、这次写入的 arena |
| onWrite 的行为 | 每次写入成功后调用（execute、returnId / returnIds / returnEntity、entity / entities）。<br>钩子拿到的执行器是去掉上下文的那个，在它上面写不会再触发钩子，也没有租户等上下文。<br>钩子返回错误时这次写入失败；在事务里写入和审计记录一起回滚 |

和方案的另一处出入：规则写成 `pub const data_scope = .{…}`，不是方案里的 `pub fn dataScope(n: refs.NoteSelf)`。
原因是 Zig 的函数要写明返回类型，条件元组的类型很长，写不出来。改成常量以后和 `soft_delete`、`tenant`、`on_insert` 是同一种写法；「这张表本身」的引用由 refgen 生成成 `refs.xxx_self`（只给有 data_scope 的实体），照样有补全。

refgen 现在经 `basalt` 包拿实体模块：实体会用到 chain（data_scope），模块根要是 `src` 才 import 得到 src 下的所有文件。