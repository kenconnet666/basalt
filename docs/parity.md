# basalt 对照 easy-query-ts：功能清单、写法和现状（2026-12-03）

对照的是 easy-query-ts（`C:\Users\lionheart\IdeaProjects\easy-query-ts`）：它自己的对照表 `docs/parity.md`（对 Java 版逐项核过）、
`ROADMAP.md` 的 11b / 16 / 18 / 19 阶段和 `docs/features/` 的各特性说明。basalt 的 ORM 在 `src/orm/`，写法的取舍见 [dsl.md](dsl.md)。

用户定的前提：查询 DSL 照 easy-query-ts 的语法；优先代码提示好的方案，只要是合法的 Zig 就行，必要时可以改 ZLS 或做插件。

状态：

| 标记 | 意思 |
|---|---|
| ✅ | 已经做了，有单元测试；公开写法都有补全探针，常见写错有报错用例 |
| 📐 | 写法想好了（下面写的就是打算的样子，都按「能补全」的规律设计），还没做；没有新的未知数 |
| 🔧 | 要等底层设施做出来才能做（PG 驱动接上以后现在没有这类项） |
| ➖ | 不做，或换一种写法（写了理由） |

写法里的 `u` 是代码生成的引用（`refs.user`），`p` 是 `u.posts().it`，`chain` 是查询入口。

## 1. 概览

| 领域 | ✅ | 📐 | 🔧 | ➖ |
|---|---|---|---|---|
| 实体与列 | 15 | 0 | 0 | 1 |
| 关系与导航 | 12 | 0 | 0 | 0 |
| 条件 | 19 | 0 | 0 | 0 |
| 查询与结果 | 18 | 1 | 0 | 0 |
| 投影与对象树 | 11 | 0 | 0 | 0 |
| 分组、聚合、窗口 | 10 | 0 | 0 | 0 |
| 连接、集合、子查询 | 6 | 0 | 0 | 0 |
| 写入 | 18 | 0 | 0 | 0 |
| 拦截器与全局行为 | 9 | 0 | 0 | 0 |
| 事务与运行时 | 9 | 1 | 0 | 1 |
| 方言与驱动 | 5 | 1 | 0 | 1 |
| 建表、迁移、工具 | 6 | 0 | 0 | 0 |
| 扩展（缓存、分库分表……） | 4 | 0 | 0 | 4 |
| 合计（152 项） | 142 | 3 | 0 | 7 |

影响写法（API 长什么样、能不能补全）的几大块已经做了：引用与导航（含多对多）、条件与可选条件、按列类型的函数库、
`select(结果类型, 映射)`、对象树、嵌套对象、显式 join、分组聚合与窗口函数、终结方法和分页、写入与 upsert、软删除、
租户 / 自动填列 / 乐观锁（规则写在实体上，运行期的值来自执行器的上下文）。
规划器只依赖元数据，编译期和运行期共用（运行期规划是动态查询的基础），SQL 按方言渲染（PostgreSQL、MySQL）。
PG 驱动用 pg.zig（依赖），查询和写入在 PG 17 上真的执行、解码过；原来要等驱动的项（事务、流式读取、建表对比……）都变成了 📐。
剩下的 📐 都是在同一个框架里加类型、IR 节点或执行器功能。
✅ 的项生成的 SQL 都在 PostgreSQL 17 和 MySQL 8.4 上校验过（`zig build test-sql`，见第 17 节）。

## 2. 实体与列

| 能力 | easy-query-ts | basalt | 状态 | 说明 |
|---|---|---|---|---|
| 定义实体 | `entity('t_user', { id: col.bigint()… })` | 普通结构体 + `pub const table = "t_user"` | ✅ | 字段就是列，行类型就是它自己；互相引用直接写 |
| 列名 | 属性名转下划线、`.named()` | 字段名就是列名（Zig 本来 snake_case），`pub const column_names = .{ .body = "content" }` | ✅ | |
| 可空 | `.nullable()` | `?T` | ✅ | 经可空外键的导航自动变可空 |
| 主键 / 自增 | `.primaryKey().generated()` | `pub const primary_key = .id;`（复合主键写元组 `.{ .user_id, .role_id }`）、`pub const generated = .{.id};` | ✅ | 默认：有 id 字段就是主键，只有一列的整数主键是自增。insert 传整个实体时不写自增列，`find`、`entity` 用它，建表语句的 PRIMARY KEY / IDENTITY 也按它 |
| 插入时的默认值 | `$default(() => …)`、`dbDefault` | `pub const on_insert = .{ .created_at = orm.now, .created_by = orm.ctx(.user_id), .token = newToken };`；库里的默认值 `pub const db_defaults = .{ .status = "'draft'" };` | ✅ | values 里没给就按规则填，传整个实体时总是按规则填。`orm.now` 是库里的当前时间（整数列是 Unix 毫秒，`orm.DateTime` 列是 CURRENT_TIMESTAMP），函数是 `fn () T` 或 `fn (ctx: anytype) T`。db_defaults 目前只用在建表语句里 |
| 更新时自动写 | `$onUpdate` | `pub const on_update = .{ .updated_at = orm.now };` | ✅ | set 里没给、`entity(row)` 更新时都按规则写 |
| 乐观锁 | `version()` | `pub const optimistic_lock = .version;` | ✅ | insert 写 0，update 加一；`entity(row)` 的更新 / 删除带 `AND version = $n`，改到 0 行是 `error.VersionConflict`。声明不叫 `version`：Zig 里字段和声明不能同名 |
| 软删除 | `softDelete()` | `pub const soft_delete = "deleted_at";`（`bool`、可空整数或 `?orm.DateTime` 列） | ✅ | 读的一侧见第 10 节；delete 改写成把它设成「删了」的 UPDATE（TRUE / 当前时间），布尔列 insert 时填 FALSE。删除人列未做 |
| 列类型扩展（decimal、日期时间、枚举） | `col.decimal()`、`col.datetime()`、`col.enum()` 和各扩展包 | `orm.Decimal(12, 2)`（i128 定点，PG numeric，用文字传不丢精度）、`orm.DateTime`（UTC 微秒，timestamptz）、`orm.Date`；枚举直接用 Zig 的 enum（存标签名） | ✅ | 类型自己声明编解码（`toSql` / `fromSql` / `column_type`，见 orm/types.zig），用户的类型走同一条路；小数列是数字列（sum 的结果是它自己，算术精确），时间列有比较、区间、max / min、日期函数。另有 `orm.LocalDateTime`（timestamp，不换算时区）、`orm.Time`（time）、`orm.Bytes`（bytea）。时刻只有 UTC，不做带时区名的 ZonedDateTime（自己定的） |
| uuid、数组列 | `col.uuid()`、`col.array()` | `orm.Uuid`（条件里可以和文字比，`Uuid.v7(io)`）、`orm.Array(T)`（字段 `items`，元素是任意列类型、可以可空） | ✅ | 数组写成 PG 的数组字面量、按二进制数组读；引用上 `has` / `hasAll` / `hasAny` / `arrayLength`（`= ANY`、`@>`、`&&`、`cardinality`）。只做 PG |
| JSON 列 | `col.json<T>()` | 字段类型是结构体、切片或数组（没有自己的 toSql）就是 JSON 列 | ✅ | 用 typed.zig 按类型严格编解码，PG jsonb。不用原来打算的 `pub const json` 声明：类型已经说清楚了（自己定的，docs/tests.md 第 2 节）。JSON 路径取值见第 4 节 |
| 值对象 | `embed({ city: … })` | 字段是结构体 + `pub const embedded = .{ .address = .{} };`（`.prefix` 换前缀，可以再嵌一层），列名 `address_city`；引用上是 `s.address.city` | ✅ | 读出是嵌套的结构体；写入可以只给几项、给 null 是每列写 NULL；表格请求的键是 `address.city`；returning、save 照常 |
| 多态实体 | `entity.union('kind', {…})` | 表是普通结构体，收窄的行是自己写的 `union(enum)`：`pub const variants = orm.variants(.kind, PaymentRow);` | ✅ | `toVariants` 读成联合（switch 穷尽检查）、`variant(.card)` 只要一种、`orm.fromVariant` 插入；子类型和列对不上是编译错误 |
| 计算属性 | `defineComputed(schema, 'User', {…})` | 实体上 `pub const computed = struct { pub fn label(u: anytype) @TypeOf(…) {…} };`，引用上是 `u.label()` | ✅ | where / orderBy / select / table() 里像一列一样用；和列、导航重名是编译错误 |
| 带品牌的主键 | `.brand<'UserId'>()` | `const UserId = enum(i64) { _ };` 当列类型 | ✅ | 非穷尽枚举就是新类型，库里是整数（一列的主键照样自增）；条件里品牌不对、没品牌的数字、关系两端类型对不上都是编译错误。品牌值不参与算术（要算先 `@intFromEnum`） |
| 校验器（Standard Schema） | `~standard` | — | ➖ | Zig 里没有对应的生态；表单校验放在 HTTP 层 |

## 3. 关系与导航

| 能力 | easy-query-ts | basalt | 状态 | 说明 |
|---|---|---|---|---|
| 多对一 / 一对多 | `r.one` / `r.many` | `orm.one(Company, .company_id, .id)` / `orm.many(Post, .id, .user_id)` | ✅ | |
| 隐式 join | `u.company.name` | `u.company().name`（导航是方法） | ✅ | 层数不限，只展开用到的路径 |
| 隐式子查询 | `u.posts.any(p => …)` / `none` / `count` / `sum` | `u.posts().any(.{…})` / `none` / `count()` / `sum(p.score)` / `max` … | ✅ | 导航上可以先 `where` |
| 对象树 | `u.posts.toList(p => ({…}))` | `u.posts().where(…).orderBy(…).toList(.{…})` | ✅ | 第二条查询按父键 `= ANY($1)`（MySQL 展开成 `IN (?, ?, …)`） |
| 多对多 | `r.manyToMany(…, { through })` | `orm.manyToMany(Role, .{ .through = UserRole, .from = .id, .through_from = .user_id, .through_to = .role_id, .to = .id })` | ✅ | 写法和一对多一样（`u.roles().any(…)`、`count()`、`toList`），子查询和第二条查询都 JOIN 中间表 |
| 复合外键 | `from` / `to` 写数组 | `orm.many(Note, .{ .tenant_id, .id }, .{ .tenant_id, .member_id })` | ✅ | 每列都比；第二条查询 `(a, b) IN (SELECT * FROM UNNEST(…))`；任一列可空时导航可空；列数对不上、列不存在编译报错 |
| 必有的导航（INNER JOIN） | `{ required: true }` | `orm.one(Org, .org_id, .id).with(.{ .required = true })` | ✅ | INNER JOIN，导航的列不可空 |
| 导航上的固定条件 | `{ where: (p) => … }` | `.with(.{ .where = .{refs.post_self.amount.gt("100")} })` | ✅ | 对多的子项只算满足的（子查询、第二条查询、分组 join），对一的写进 JOIN 的 ON；关系上关掉过滤条件 `.without = .{.soft_delete}` |
| 直达关系 | `r.path('Menu', ['roles', 'menus'])` | `orm.pathMany(Menu, .{ .roles, .menus })`、`orm.pathOne(Company, .{ .user, .company })` | ✅ | 对多的每经过一张表套一层 EXISTS（经几条路到同一行只算一次）；pathOne 的引用就是一段段的多对一路径，和手写的导航共用 JOIN |
| 任意条件的关系 | `r.manyOn` / `r.oneOn` | `orm.manyOn(Post, .{ refs.post_self.user_id.eq(refs.user_owner.id), … })`、`orm.oneOn(…)` | ✅ | `xxx_self` 是目标表、`xxx_owner` 是声明关系的表；逗号分隔列用 `inCsv`、路径左匹配用 `startsWith(列)`；第二条查询 JOIN 本表、按主键取父键 |
| 对多里取一条 | `r.oneOfMany('Post', 'posts', { orderBy })` | `orm.oneOfMany(Post, .posts, .{ .order = .{refs.post_self.id.desc()}, .where = .{…} })` | ✅ | 当对一用（点列、条件、排序、接着导航、整行），带 ROW_NUMBER() 的派生表 LEFT JOIN，排序相同按主键 |
| 每个父项的第一条 / 前 n 条 | `u.posts.orderBy(…).first(…)`、`limit(n).toList` | `u.posts().orderBy(…).first(.{…})`、`.limit(n).toList(.{…})` | ✅ | 第二条查询里 ROW_NUMBER() OVER (PARTITION BY 关联列 ORDER BY 导航的 orderBy)，外面包一层派生表只留编号 <= n 的；多对多按中间表的列分组。first 的字段是 `?T`；limit 接 any / count 是编译错误 |

## 4. 条件

| 能力 | easy-query-ts | basalt | 状态 | 说明 |
|---|---|---|---|---|
| 比较 | `eq ne gt ge lt le` | 同名 | ✅ | 类型对不上编译报错 |
| 列对列 | `p.score.lt(u.age)` | 同样 | ✅ | 子查询里可以引用外层的列 |
| IN 列表 | `in([…])` / `notIn` | `in(.{ … })` / `notIn(.{ … })`，运行期的切片 `in(ids)` | ✅ | 切片是一个数组参数（PG `= ANY($n)`），空切片一行都不匹配；和可空的值比较（`u.age.eq(opt)`）是编译错误，要写 `if (opt) \|v\| … else null` 或 isNull |
| 空值 | `isNull()` / `isNotNull()` | 同名 | ✅ | |
| LIKE 家族 | `like` / `startsWith` / `endsWith` / `contains`、`{ ignoreCase }` | 同名，只在文本列上 | ✅ | startsWith / endsWith / contains 按字面找：模式在参数里拼好、`\ % _` 转义（同 easy-query-ts）；easy-query-ts 的 `like(text)` 是「包含」，对应这边的 `contains`，这边的 `like` 是原样的模式。忽略大小写写成 `u.name.lower().contains(…)` |
| AND / OR / NOT | 数组、`or(…)`、`not(…)` | 元组、`chain.or_(.{…})`、`chain.not_(…)` | ✅ | `or` / `not` 是 Zig 关键字 |
| 空值不生效的条件 | `age != null && u.age.ge(age)` | `if (age) \|a\| u.age.ge(a) else null` | ✅ | 编译期就是 null 的直接丢掉 |
| 算术 | `plus / minus / times / div` | 同名，只在数字上（列、函数结果、子查询的 count / sum） | ✅ | |
| 多次 where 叠加 | 链式 | 同样 | ✅ | |
| BETWEEN | `between(a, b)` | `u.age.between(a, b)` | ✅ | |
| 函数库（字符串、日期、数学） | `u.name.upper()`、`p.createdAt.year()` … | 列上的方法。文本：`lower / upper / trim / ltrim / rtrim / length / substring / substringFrom / replace / indexOf / left / right / padStart / padEnd / compare / concat / collate`；数字：`abs / round / truncate / floor / ceil / sign / mod / power / sqrt / ln / log10 / log / atan2 / castText / castFloat / castDecimal`；时间：`year / month / day / hour / minute / second / dayOfYear / dayOfWeek / isoDayOfWeek / addYears … addMinutes / add(n, .day) / diffDays / diff(…, .hour) / format("yyyy/MM/dd") / dateTrunc(.month)`；都有 `orElse`（COALESCE）、`nullIf`；`chain.text("…{}…", .{…})`、`chain.greatest / least`、`chain.now()` | ✅ | 列分文本 / 数字 / 时间 / 其他四类（生成引用时按字段类型选），补全里只出现合适的；函数的结果接着点。位置从 0 起；时刻按 UTC 取年月日、截断、格式化。新加的函数按 PG 写（docs/tests.md 第 2 节） |
| CASE WHEN | `caseWhen(cond, v).when(…).else(…)` | `chain.caseWhen(.{ .{ u.age.lt(18), "minor" }, .{ u.age.lt(65), "adult" } }, "old")`，没有 ELSE 写 null | ✅ | 结果类型取第一个分支的值的类型；能比较、排序、放进聚合、当分组键（带参数的分组键选出来了就按序号 GROUP BY / ORDER BY）；值参数写明类型（PG 推不出会当 text） |
| 正则 | `matches(re, { ignoreCase })` | `u.name.matches("^a")`、`matchesIgnoreCase`；忽略大小写的 LIKE 是 `startsWithIgnoreCase / endsWithIgnoreCase / containsIgnoreCase`；`notStartsWith / notEndsWith` | ✅ | PG 的 `~` / `~*` / ILIKE |
| JSON 取值 / 更新 | `json`、`jsonSet` … | `u.attrs.jsonText(.{ .items, 0, .name })`、`json` / `jsonNumber` / `jsonBoolean` / `jsonLength` / `jsonHas`；UPDATE 里 `jsonSet` / `jsonAppend` / `jsonRemove` / `jsonMerge`；`jsonSome(.{.items}, .{ chain.elemText(.sku).eq("A1") })` | ✅ | 路径是编译期的元组，按列的 Zig 类型检查，取出的值带类型；路径里的字段名补全不出来（同原版的字符串路径）。改一部分的结果还是这一列，能接着改。JSON 类型的 `validate` 在写入、读出时都查（docs/tests.md 第 2 节） |
| 原生 SQL 片段 | `` sql<T>`…${u.name}…` `` | `chain.sql(bool, "strpos({}, {}) > 0", .{ u.name, "li" })` | ✅ | `{}` 是列 / 表达式（写成它们的 SQL）或值（绑定参数），个数编译期核对；bool 的能直接当条件。也是「自己写的函数」的写法 |
| in(子查询) / 标量子查询 | `u.id.in(query)` | `u.id.in(chain.from(Post).select(struct { user_id: i64 }, .{}))`、`notIn`；标量 `p.amount.gt(avg_q)` | ✅ | 只选一列的查询就是操作数（不是一列编译报错），不关联外层 |
| 导航上的 all / 第 i 条 | `u.posts.all(…)`、`at(i).title` | `u.posts().all(.{…})`、`up.title.nth(u.posts().orderBy(…), 0)`、`u.posts().countDistinct(up.user_id)` | ✅ | all 是 NOT EXISTS (… AND NOT (…))；nth 是列上的方法（结果和那一列同类，ZLS 补全得出），标量子查询 LIMIT 1 OFFSET i |
| 三值逻辑的 NULL 安全相等 | `eqNullSafe` | `u.age.eqNullSafe(x)`（x 可以是可空的值或列） | ✅ | IS NOT DISTINCT FROM |
| 表格的动态筛选 / 排序 | `table(parseTableRequest(query))`、`sortBy` | `.sortBy(form.sort, .all, &diag)`、`.table(db, arena, request, .{ .filterable = .all, .sortable = .all }, &diag)` | ✅ | 见 [dsl.md](dsl.md) 第 7 节：sortBy 的候选在编译期规划；table 的请求格式同 easy-query-ts（表头多选、关键字、条件树、排序、分页），走运行期规划器。表单式的筛选用可选条件 |

## 5. 查询与结果

| 能力 | easy-query-ts | basalt | 状态 | 说明 |
|---|---|---|---|---|
| 列表 | `toList()` | `toList(db, arena)` | ✅ | 字符串都在 arena 里 |
| 第一行 | `first()` / `firstOrThrow()` / `single()` | `first(db, arena)` → `?T`；`firstOrThrow` 没有是 error.NotFound；`single` 恰好一行（多了是 error.TooManyRows） | ✅ | |
| 行数 / 有没有 | `count()` / `any()` | `count(db, arena)` / `exists(db, arena)` | ✅ | 分组查询、perGroup 的 count / toPage 包一层数：`SELECT COUNT(*) FROM (…) t_g` |
| 分页 | `toPage(page, size)` | `toPage(db, arena, page, size)` → `Page(T)` | ✅ | `Page(T)` 是声明的泛型，`page.rows[0].` 能补全 |
| 深分页倒序取 | `reversePageAfter` | 执行器上下文类型上 `pub const reverse_page_after = n;` | ✅ | 偏移量过了 n 且过了一半时倒过来排序从末尾取再翻回来（要有 orderBy） |
| 按表单筛选 | `filterBy(form, {…})` | `q.filterBy(form, .{ .title = .starts_with, .min_amount = chain.by(.ge, p.amount), .keyword = chain.by(.contains, .{ p.title, p.user().name }) })` | ✅ | 没填的不加条件；不同名的键不写列是编译错误；区间是两端的元组 |
| limit / offset | 同名 | 同名 | ✅ | 运行期的可空值，null 就不写 |
| 看 SQL | `toSQL()` | `render(writer, params)` | ✅ | 没有可选条件时整条 SQL 是编译期常量 |
| 不可变的构建器 | 是 | 是（每一步返回新类型） | ✅ | `const base = …; base.count(); base.limit(10).toList()` |
| 不带全局过滤 | `noInterceptor('softDelete')` | `.without(.soft_delete)`、`.without(.tenant)` | ✅ | |
| 按主键找 | `find(key)` / `findOrThrow` | `chain.from(User).find(db, arena, id)`，复合主键 `find(db, arena, .{ .user_id = 1, .role_id = 2 })` | ✅ | 返回 `?R`，之前的 where / select 照样生效；主键的类型、复合主键缺字段都是编译错误。`findOrThrow` 不单做：写 `orelse return error.NotFound`。按主键的条件 `whereKey(k)`、一组主键 `whereKeys(切片)`（复合主键每列一个数组参数） |
| 根查询聚合 | `sum / avg / max / min / countDistinct` | `q.sum(db, arena, p.amount)` …（参数是列或表达式，如 CASE） | ✅ | 条件照常生效、排序不写；带 limit / offset 是 error.AggregateWithLimit；没有行时是 null（countDistinct 是 0） |
| DISTINCT / DISTINCT ON | `distinct()` / `distinctOn` | 同名：`.distinct()`、`.distinctOn(.{p.user_id})` | ✅ | DISTINCT ON 的键自动排在 ORDER BY 最前面。distinct 查询的 count / toPage 还没做（编译错误） |
| 行锁 | `forUpdate` / `forShare` / `nowait` / `skipLocked` | `forUpdate()`、`forUpdateNoWait()`、`forUpdateSkipLocked()`、`forShare()`、`forNoKeyUpdate()` | ✅ | 只锁根表（`OF t0`）；不在事务里编译报错；NOWAIT 碰到锁是 error.PG（SQLSTATE 55P03） |
| 拆成多层的对象树 | `toTree({ id, parent })` | `toTree(db, arena, .{ .id = .id, .parent = .parent_id })`，结果类型里声明 `children: []const @This() = &.{}` | ✅ | 父节点不在结果里的是根；有环是 error.TreeCycle。结果类型里有默认值、映射没给、表里没这列的字段取默认值 |
| 执行计划、优化器提示 | `explain()`、`optimizerHint` | `q.explain(db, arena)`（PG 的 JSON 计划）、`.hint("SeqScan(t0)")` | ✅ | hint 要 PG 装 pg_hint_plan |
| 递归取下级 / 上级 | `descendantsOf` / `ancestorsOf` | `chain.descendantsOf(Dept, id, .{ .max_depth = 3 })` / `ancestorsOf`，实体上 `pub const tree = .{ .parent = .parent_id }` | ✅ | WITH RECURSIVE，默认不含起点自己（`.self = true` 时含；easy-query-ts 默认含）；返回普通的查询（where / select / 导航 / count / toPage 照常）；最多 max_depth 层（默认 100，有环也停）；租户、软删除在递归里也生效 |
| 流式读取 | `stream()` | `var it = try q.stream(&db, gpa, .{ .batch_size = 500 }); defer it.deinit(); while (try it.next()) \|row\|` | ✅ | 服务器端游标（DECLARE / FETCH n），不在事务里时自己开一个；每行在下一次 next() 前有效；带 toList 导航的是编译错误 |
| 解码成驱动的二进制格式 | — | 结果直接解码进声明的类型 | 📐 | 现在是驱动的二进制值 → `Value` 行 → 声明的类型；省掉中间的 `Value` 是优化 |

## 6. 投影与对象树

| 能力 | easy-query-ts | basalt | 状态 | 说明 |
|---|---|---|---|---|
| 按形状取结果 | `select(u => ({…}))`（类型自动推出） | `select(UserCard, .{…})`（类型自己声明） | ✅ | 为了补全：推出来的类型 ZLS 看不见（见第 15 节） |
| 同名自动映射 | `selectAutoInclude` | 映射里不写的字段取同名的列 | ✅ | |
| 就地写的结果类型 | — | `select(struct { id: i64, n: u32 }, .{…})` | ✅ | 一样能补全 |
| 导航列平铺进结果 | `@NavigateFlat` | `.company = u.company().name` | ✅ | |
| 嵌套对象（多对一） | `company: u.company`、`stats: { … }` | 结果类型里写 `company: ?CompanyCard`，按同名关系取；可以给子映射。不走关系、只是把几项归成一组：`.stats = .{ .posts = u.posts().count(), … }` | ✅ | 外键可空时对象必须可空（编译报错） |
| 对象树（一对多多层） | 嵌套 `toList` | `.posts = u.posts().toList(.{ .comments = p.comments().toList(.{}) })` | ✅ | 元素类型取自结果字段（`[]const PostCard`） |
| 对象树的每层都是投影 | 嵌套视图 | 每层都是声明的结果类型 | ✅ | |
| 视图（可复用的投影） | `defineView(schema, Post, p => ({…}))` | 结果类型 + 一个返回映射的函数：`fn postCard(p: anytype) @TypeOf(.{ .owner = p.user().name })`，`toList(postCard(up))`、`select(PostCard, postCard(p))` | ✅ | 同名列不用写；Zig 没有 `...` 展开，多出的字段写在结果类型里、同名列自动取 |
| include（整行 + 导航） | `include(u => ({ posts: … }))` | 声明 `struct { …要的列…, company: ?Company, posts: []const Post }`，映射只写 `.posts = u.posts().toList(.{})` | ✅ | 不做自动推出结果类型的写法糖：推出来的类型 ZLS 补全不了（第 15 节） |
| 按键填充（非导航关联） | `fillMany` / `fillOne` | `.logs = logs.fillMany(l.order_no, o.no)`、`fillOne` | ✅ | 字段声明成 `[]const 那个查询的行` / `?行`；一批键一条查询，里面的 toList 照常；带 limit 编译报错 |
| 内存里算的字段 | 视图里的内存计算 | 结果类型上写方法（`pub fn adult(c: @This()) bool`）；要存下来的写成有默认值的字段，查完填 | ✅ | 解码只看字段；有默认值、映射没给、表里没这列的字段不进 SQL。库里算的计算属性见第 2 节 |

## 7. 分组、聚合、窗口

| 能力 | easy-query-ts | basalt | 状态 | 说明 |
|---|---|---|---|---|
| 分组 | `groupBy(p => ({ userId: p.userId }))` | `groupBy(.{p.user_id})` | ✅ | select 里的列不在 groupBy、也不在聚合里编译报错 |
| HAVING | `having(g => g.count().gt(3))` | `having(.{chain.count().gt(3)})` | ✅ | |
| 聚合 | `g.count()`、`g.sum(p => p.amount)` | `chain.count()`、`p.score.sum()` / `avg` / `max` / `min` / `count` | ✅ | 结果类型：count i64、sum ?i64 / ?f64、avg ?f64、max / min 可空 |
| 一对多上的聚合 | `u.posts.sum(p => p.amount)` | `u.posts().sum(p.score)` | ✅ | |
| 去重计数 | `countDistinct` | `p.user_id.countDistinct()`，整个查询的 `q.countDistinct(db, arena, p.user_id)` | ✅ | |
| 带条件的聚合 | `g.count(p => …)` | `chain.count().filter(.{p.title.startsWith("orm")})`，任何聚合都能接 `.filter` | ✅ | PG 的 FILTER (WHERE …) |
| ROLLUP / CUBE | `groupBy(…, 'rollup')` | `.groupBy(.{p.user_id}).rollup()` / `.cube()`，`chain.grouping(p.user_id)` | ✅ | 小计行里不分的键是 NULL：结果字段声明成可空 |
| 窗口函数 | `win.rowNumber(w => w.partitionBy(…).orderBy(…))` | `chain.rowNumber().over(.{p.user_id}, .{p.id.desc()})`、`rank` / `denseRank`、`p.score.sum().over(…)` | ✅ | 只在 select / orderBy 里（窗口没有比较方法，放进 groupBy 编译报错）；按窗口结果过滤的常见用法是每组前 n 条：`perGroup(分组列, 组内顺序, n)`（里层 ROW_NUMBER，外层过滤，查询自己的 orderBy / limit / toPage 在外层）。`chain.lag / lead / firstValue / lastValue / nthValue(…).over(…)`，帧 `.rows(.unbounded_preceding, .current_row)` |
| 字符串聚合 | `joining(…)` | `p.title.joining(",").orderBy(.{p.id})`，导航上 `u.posts().orderBy(…).joining(up.title, "、")` | ✅ | STRING_AGG，没有行时是 NULL |
| 分组 join（合并多个聚合子查询） | `u.posts.groupJoin()` | `u.posts().groupJoin().count()` / `countWhere(.{…})` / `sum` / `avg` / `max` / `min` / `countDistinct` / `joining` | ✅ | 同一个导航、同样的 where 的聚合共用一个 `LEFT JOIN (… GROUP BY 关联列)`；个数没有子项是 0 |

## 8. 连接、集合、子查询

| 能力 | easy-query-ts | basalt | 状态 | 说明 |
|---|---|---|---|---|
| 显式 join | `innerJoin(Post, (u, p) => …)` / `leftJoin` | `const p = refs.post.as("p");` 再 `.innerJoin(p, .{p.user_id.eq(u.id)})` / `.leftJoin(…)` | ✅ | 带别名的引用和根上的同一个类型，补全不变，也能导航；left join 的列在结果里必须可空（编译期查）；软删除放进 ON |
| 右连接 / 交叉连接 | `rightJoin` / `crossJoin` | `.rightJoin(c, .{…})`、`.crossJoin(b)` | ✅ | right join 之前的表都可空（编译期查），根表的过滤条件移进它的 ON；cross join 的过滤条件在 WHERE；整行映射 `.post = jp` |
| UNION | `union` / `unionAll` | `a.union_(b)` / `a.unionAll(b)`（union 是关键字），结果是以派生实体为根表的查询，接着 where / orderBy / limit / count | ✅ | 两边的结果类型必须一样、成员不带 orderBy / limit（都是编译错误）；接着并的展平 |
| CTE / 递归 CTE | `db.with` / `withRecursive` | 查询上的 `.with(q)` / `.withRecursive(q, step)`，用 `chain.from(Big)` 或 `.innerJoin(refs.big.as("b"), …)` 读；树形的常用写法是 `descendantsOf` / `ancestorsOf`（第 5 节） | ✅ | 名字和列来自派生实体；q 自己的 with 提到外面、同名去重；读没给出来源的派生实体、CTE 读后面的 CTE 是编译错误（dsl.md 第 9 节） |
| 派生表 | `asTable()` | `q.select(TopPost, …).asTable()`；join 子查询是 `.leftJoin(s.of(q), …)`；按窗口结果取每组前 n 条也可以用 `perGroup` | ✅ | 行类型是实体模块里的派生实体（`pub const derived = "名字";`），refgen 生成列的引用（用户定：按代码生成做）。外层的条件能推进子查询时推进去（子查询有窗口 / 聚合 / 分页时不推） |
| 子查询当值 | 标量子查询 | 只选一列的查询直接当值：`p.amount.gt(avg_q)`、select 里 `.x = q` | ✅ | 不加 `chain.scalar`：查询本身就是操作数 |

## 9. 写入

| 能力 | easy-query-ts | basalt | 状态 | 说明 |
|---|---|---|---|---|
| 插入 | `insert(User).values({…}).execute()` | `chain.insert(User).values(.{…}).execute(db, arena)` | ✅ | 列名、类型写错编译报错；返回插入的行数（update / delete 的 `execute` 返回影响的行数） |
| 取回主键 / 整行 | `returnId()` / `returnEntity()` | `.returnId(db, arena)`、多行 `.returnIds(db, arena)`、`.returnEntity(db, arena)`：PG 用 RETURNING | ✅ | `returnEntity` 返回库里的整行（含自增主键和库里的默认值）；upsert 的 ignore 没插入时 `error.NotInserted`；只做 PG |
| 更新 | `update(User).set(u => ({ age: u.age.plus(1) }))` | `chain.update(User).set(.{ .age = u.age.plus(1) })` | ✅ | |
| 删除 | `delete(User).where(…)` | 同样 | ✅ | |
| 没有条件就拒绝 | 是，`all()` 才改整张表 | 条件全被跳过时 `error.UnconditionalWrite`；`update(X).set(…).all()` / `delete(X).all()` | ✅ | 实体声明的过滤条件照样加。更新 / 删除里用多对一导航编译报错 |
| 批量插入 | `values(rows)` | `values(rows)` 接切片，写成一条 `VALUES (…), (…)`；空切片不发语句 | ✅ | 参数个数受 PG 的 65535 限制；行很多时每列一个数组参数（unnest）是以后的优化 |
| INSERT … SELECT | `fromQuery(q)` | `insert(X).fromQuery(q)` | ✅ | 列是 q 的结果类型的字段（目标表没有的是编译错误），不加规则填的列 |
| RETURNING | `returning('id', 'title')` | `.returning(struct { id: i64, title: []const u8 })`，整行写实体 | ✅ | insert / update / delete 都能接，结果按列类型解码 |
| 按主键整行更新 / 删除 | `update(X).entity(row)` / `entities(rows)`、`delete(X).entity(row)` | 同名，`.execute(db, arena)` | ✅ | 更新改主键以外的列（自增列不改）；`entities` 逐行一条语句，要原子性就放进事务；乐观锁的版本列等 `version` 声明 |
| 差异更新 | `changes(before, after)` | `update(X).changes(before, after)`（after 是整行或表单的几项） | ✅ | 按列的编码比（时刻、JSON、小数），只写变了的；没变化不发语句；有版本列时按 before 的版本、写下一个 |
| 批量更新合成一条 | `.batch()`（CASE WHEN） | `update(X).entities(rows).batch()` | ✅ | 一条 `UPDATE … FROM UNNEST(每列一个文字数组)`；配 `columns(.not_null)` 时按写的列分组；多行 insert 达到 100 行也是一条 UNNEST |
| upsert | `onConflict(u => u.id).merge(…)` / `ignore()` | `.onConflict(.{c.name}).merge(.{c.city})` / `.ignore()`，`merge(.{})` 是插入的列除了冲突列都覆盖 | ✅ | 列都写成引用（能补全）；覆盖没插入的列、覆盖冲突列、冲突列写成导航都是编译错误；MySQL 写成 `AS excluded ON DUPLICATE KEY UPDATE`（按表上的唯一键判断冲突，ignore 是冲突列的空更新） |
| 带 join 的更新 / 删除 | `update(X).join(…)` | set / 条件里直接写多对一导航 | ✅ | 按主键自连接：`UPDATE t AS t0_w … FROM t t0 LEFT JOIN …`、`DELETE … WHERE EXISTS (…)` |
| 写入时 orderBy + limit | `orderBy(…).limit(n)` | 同名 | ✅ | `WHERE 主键 IN (SELECT 主键 … ORDER BY … LIMIT n)`，循环到 0 就是分批删完 |
| 写哪些列（notNull 等） | `{ columns: 'notNull' }` | `.columns(.not_null)` / `.columns(.null)`（values、entity、entities） | ✅ | 写哪几列看值，语句在运行期规划（同一个规划器）；多行按写的列分组 |
| 聚合保存一棵对象树 | `db.save(User, tree, { include })` / `remove` | `chain.save(User, 值, include)`、`chain.remove(Post, 主键, include)`，include 是结构体字面量 | ✅ | 多对一先存、子项外键取父行的列；`.removed` / `.key` 选项；多对多按主键连上；在一个事务里 |
| 写入时改之前的整行 | 拦截器 `before: true` | 上下文类型上 `pub const audit_before = true;`，`ev.beforeRows(E)` | ✅ | 按同样的条件先读，和写入在同一个事务里；事件另带 set（写了哪些列） |
| 乐观锁的开关 / 自定义版本 | `ignoreVersion()`、`withVersion(v)`、`version({ initial, next })` | 同名；自定义版本 `pub const optimistic_lock = .{ .field = .rev, .initial = f, .next = g }` | ✅ | 还有只插入的列 `insert_only`、软删除时一并写的 `on_delete`、`expectRows(n, err)`、upsert 的 `onlyIf` |

## 10. 拦截器与全局行为

| 能力 | easy-query-ts | basalt | 状态 | 说明 |
|---|---|---|---|---|
| 软删除过滤 | `softDelete` 拦截器 | `pub const soft_delete`：根表 WHERE、JOIN 的 ON、子查询、toList 的第二条查询 | ✅ | 放 ON 里不会把关联不上的主表行滤掉 |
| 单条查询关掉 | `noInterceptor('softDelete')` | `.without(.soft_delete)` | ✅ | |
| 租户 | `tenant('tenantId', () => id)` | `pub const tenant = .tenant_id;`，值来自执行器的上下文 `db.with(.{ .tenant_id = t })` | ✅ | 读、改、删都加（根表、JOIN 的 ON、子查询、第二条查询、多对多的中间表），insert 时从上下文填。执行器没带 `tenant_id` 时编译报错；自己写租户列也是编译错误（`.without(.tenant)` 以后可以） |
| 更新时间等自动补值 | `touch('updatedAt')` | `pub const on_update`、`on_insert`（见第 2 节） | ✅ | |
| 自定义过滤 | `filter(ref, entity, { kind })` | 实体上 `pub const data_scope = .{ refs.doc_self.owner_id.eq(chain.ctxValue(.user_id)) }`（或按 select / update / delete 分开，给空的 `.{}` 是这种语句不加） | ✅ | 见 [dsl.md](dsl.md) 第 10 节：和租户加在同样的地方；`without(.data_scope)` 关掉；只能用这张表自己的列 |
| 按名字开关 | `noInterceptor(name)` / `useInterceptor` | 语句上 `.without(.tenant)` / `.use(.tenant)` / `.withoutAll()`，整个执行器 `db.without(.tenant)` / `db.use(…)`，只在一个导航上 `u.posts().without(…)`、一张 join 的表上 `.joinWithout(…)`（枚举字面量，ZLS 能补全） | ✅ | 查询、insert、update、delete 都有；withoutAll 不关租户（受保护）；use 是另一层关了也开；data_scope 写 `.opt_in = true` 是默认关着、use 才加 |
| 删除改写成软删除 | delete 自动改 UPDATE | 同样，`hardDelete()`（就是 `.without(.soft_delete)`）才是物理删除 | ✅ | 更新、删除的 WHERE 也加过滤，不算作「有条件」（只剩过滤条件仍是 `error.UnconditionalWrite`） |
| 写入后的审计事件 | `afterWrite` | 上下文类型上的 `pub fn onWrite(ctx, db, ev: chain.WriteEvent) !void` | ✅ | 每次写入成功后调用，同一个事务里用不带上下文的执行器写审计表；事件带种类、表、SQL 和参数、行数、主键；钩子报错写入就失败。按类型的事件、改之前的值未做 |
| 防误删、防误拉整表 | `hardDelete: 'forbid'`、`maxRows` | 执行器上下文类型上 `pub const hard_delete = .forbid;`、`pub const max_rows = n;` | ✅ | 禁止物理删除是编译期检查（要写 hardDelete()）；max_rows 只取 n + 1 行 |

## 11. 事务与运行时（都要等驱动）

| 能力 | easy-query-ts | basalt | 状态 | 说明 |
|---|---|---|---|---|
| 事务 | `db.transaction(async tx => …)` | `var tx = try db.begin(); defer tx.end(); …; try tx.commit();` | ✅ | 没有闭包，用 defer；`end` 没提交就回滚（commit 失败也由它回滚）。tx 也是执行器（持有一个连接），查询写法不变。一条语句失败后之后的语句和提交都是 `error.TransactionAborted`；用已结束的事务是 `error.TransactionClosed`；回滚失败的连接由连接池关掉，不会带着半个事务回到池里 |
| 嵌套事务（保存点） | 自动 | `var sp = try tx.begin(); defer sp.end(); …; try sp.commit();` | ✅ | 里层回滚（包括里层语句失败）不影响外层；里层没结束时用外层是 `error.SavepointOpen` |
| 提交后的回调 | `tx.afterCommit` | 不做：`try tx.commit();` 之后直接写 | ➖ | 用户定（dsl.md 第 6 节）：Zig 没有闭包，回调要带上下文指针，不如调用方收集后在提交后做 |
| 锁一行 | `tx.lock(Entity, key)` | 查询链上的 `.forUpdate()`：`from(User).forUpdate().find(&tx, arena, id)` | ✅ | `FOR UPDATE OF 根表`（PG 不让锁 LEFT JOIN 可空的一侧）；不在事务里编译报错；count / exists 不锁 |
| 只读事务 / 只读 Db | `db.readonly()`、`transaction(…, { readOnly })` | `db.beginOpts(.{ .read_only = true, .isolation = .serializable })`；`orm.readOnly(&db)` | ✅ | 只读的执行器上 insert / update / delete / save / forUpdate 是编译错误，直接发的写语句是 error.ReadOnly，它开的事务是 READ ONLY |
| 读写分离 | `replicas` | `orm.replicated(&primary, &[_]*Db{ &a, &b }, &counter)` | ✅ | 事务外的读语句轮询分给从库，写入、事务、`usePrimary()` 走主库；从库方言不同是编译错误 |
| 取消与超时 | `withSignal` / `withTimeout` | `db.withTimeout(ms)`、`db.withCancel(&token)`（`postgres.Cancel`，别的线程 `token.cancel()`） | ✅ | 超时是 statement_timeout（服务器自己停）；取消用 pg_cancel_backend（pg.zig 不留 BackendKeyData，发不了 CancelRequest）；事务里也行，连接照常可用。连接池的默认超时写启动参数 |
| 预编译语句 | `prepare` | 不做这个写法：查询在编译期规划好，渲染只是拼模板 | 📐 | 按 SQL 缓存 PG 的命名语句（pg.zig 的 `cache_name`）是以后的优化，用不着改写法 |
| 可观测性 | `onExecute`、OpenTelemetry span、N+1 报警 | `orm.observe(&db, io, &hook)`（`hook.onExecute(ev)`）；`orm.executors.statementSpans(&tracer)`、`queryWatch(arena, &reporter, .{ .repeat, .slow_ms, .explain })`、`hooks(.{…})` 合起来 | ✅ | 事务、保存点里的语句也报；慢的读语句带 EXPLAIN 计划 |
| 原生 SQL | `db.sql\`…\``、`ident` | `chain.native("SELECT … {} …", .{…}).rows / toList(T) / execute`，`chain.ident("t_user")` | ✅ | `{}` 个数编译期核对，切片展开成一组参数（空的报错），值按列类型的编码 |
| 咨询锁、通知 | `advisoryLock`、`notify` / `listen` | `tx.advisoryLock(arena, name, .{ .wait })`、`db.notify` / `tx.notify`、`db.listen(channel)` | ✅ | 咨询锁只在事务上有（事务结束时放掉）；listen 另开一条连接，`stop()` 让等着的 next() 返回 |

## 12. 方言与驱动

| 能力 | easy-query-ts | basalt | 状态 | 说明 |
|---|---|---|---|---|
| PG 的 SQL 渲染 | 有 | `$n` 参数、`= ANY($1)`、`\|\|` 拼接、`RETURNING`、`UPDATE … AS t0`、`ON CONFLICT` | ✅ | 测试里的每句都拿 PG 17 容器 PREPARE 过 |
| MySQL 的 SQL 渲染 | 有 | `?` 参数、一组值展开成 `IN (?, ?)`（空的是 `IN (NULL)`）、`CONCAT`、`CHAR_LENGTH`、没有 LIMIT 时的 OFFSET 补最大值、没有 RETURNING、`ON DUPLICATE KEY UPDATE` | ✅ | 方言在执行器的类型上声明（`pub const dialect`），编译期选定；测试里的每句也渲染一份 MySQL 的，拿 MySQL 8.4 容器 PREPARE 过 |
| PG 驱动 | `pg` | pg.zig（纯 Zig，MIT，依赖）上的执行器 `postgres.Db`：连接池、SCRAM、二进制格式，参数运行期逐个绑定，结果按列类型解码；PG 的错误按 SQLSTATE 分成具名错误（`UniqueViolation` 等），细节在事务的 `tx.last_error` | ✅ | 用户定：用 pg.zig 当依赖。不开 TLS 时不链接任何 C；TLS 要 OpenSSL |
| SQLite | 有 | 再加一个方言 | 📐 | SQLite 的 C 源码由 Zig 编 |
| 方言专属函数 | `MySQL.` / `Pg.` 入口 | `chain.pg.jsonb(i.attrs).hasKey(…)` / `hasAnyKey(.{…})` / `hasAllKeys(.{…})` / `contains(json)` / `pathExists(jsonpath)` / `pathMatch`；`chain.pg.array(x).hasAll(.{…})` / `hasAny` / `length()`；`chain.pg.fulltext(p.title).matches(q)` / `rank(q)` | ✅ | 其余的用 `chain.sql` 片段；全文检索是 `simple` 配置 |
| 方言能力进类型 | adapter 的能力标记 | 方言在执行器的类型上（`pub const dialect`），查询按它在编译期规划，没有的能力直接编译报错 | ✅ | 如 MySQL 上的 DISTINCT ON、ILIKE、explain、returning（compile_errors.zig）；同 zig-world 的「编译期选定实现」 |
| 其余 10 种库（Oracle、SQL Server、达梦……） | 有 | — | ➖ | 先只做本机要用的，留接口 |

## 13. 建表、迁移、工具

| 能力 | easy-query-ts | basalt | 状态 | 说明 |
|---|---|---|---|---|
| 由实体生成代码 | —（TS 不需要） | `zig build gen-refs` 生成引用（进仓库） | ✅ | `zig build test` 核对生成的文件和实体对得上 |
| 对比库结构、建表 | `db.syncTables()`、`planSync`、`createTables` / `dropTables` / `tableExists` | `orm.ddl.syncTables(&db, arena, .{ A, B })`、`planSync`（语句 + 不自动改的差异）、`createStatements` / `createTables` / `dropTables` / `tableExists`、`introspect` | ✅ | 加列、改列名（`renamed_from`）、加索引 / 外键 / 枚举值、改注释；类型、可空变了、库里多的列和枚举值只列出来。只做 PG |
| 索引、注释、外键声明 | `index: [[…]]`、`.comment()`、`foreignKey` | 实体上 `indexes`（列 / 表达式 / where / using）、`comment` / `comments`、`foreign_keys`（按多对一关系，on_delete）、`lengths`、`db_defaults`、`db_generated`、枚举的 `pg_type` | ✅ | 库里算的列写入是编译错误；原生枚举先建类型、能重复执行 |
| 迁移历史 | `db.migrate([...])`、`migrationSource` | `orm.ddl.migrate(&db, arena, &.{ m1, m2 }, &diag)`，`orm.ddl.migration(id, .{ .up = &.{…} })` / `.run = 函数`；`migrationSource(arena, id, plan)` | ✅ | 按 id 顺序、每个一个事务、历史表记 SHA-256 校验和（改了报错）、咨询锁排队；id 写错是编译错误。命令行入口没做 |
| 由库生成实体 | `eqts pull` | `orm.ddl.entitySource(arena, (try introspect(&db, arena)).tables, .{ .tables })` | ✅ | 类型、可空、列名、注释、长度、默认值、索引、外键两边的导航；认不得的类型按文字并注明。命令行入口没做 |
| SQL 快照 / 实库校验 | `eqts snapshot` | 测试里直接断言 SQL 文字；`zig build test-sql` 拿到 PG 容器里逐句 PREPARE | ✅ | |

## 14. 扩展

| 能力 | easy-query-ts | basalt | 状态 | 说明 |
|---|---|---|---|---|
| 加密列 | `encrypted({ searchable })`、`-crypto` 包的 AES / SM4 | 列类型 `orm.Encrypted(.{ .key = "phone", .searchable = true })`，密钥 `orm.crypto.setKey(名字, .{ .alg = .aes, .key, .iv })` | ✅ | AES-CBC（128 / 256）、SM4-CBC，密文 Base64，和 Java 版 / OpenSSL 一致；可分段的能 contains / startsWith / endsWith；条件里的值由列类型的 `encodeOperand` 加密，自己写的加密类型一样用 |
| 列值在 SQL 里转换 | `sqlConvert({ read, write })` | 实体上 `pub const sql_convert = .{ .phone = .{ .read = "…{}…", .write = "…{}…" } }` | ✅ | 读列的地方都套 read（条件、排序、选出、RETURNING），写入的值套 write |
| 动态搜索（search） | `parseSearchRequest`（官方 search 的参数约定） | `chain.parseSearchRequest(arena, query, .{ .fields, .default_sort, .strict }, &diag)` → 交给 table() | ✅ | `字段-op` 的 eq / ne / gt / ge / lt / le / lk / nl / lml / nlml / lmr / nlmr / in / ni / rc / ro / roc / rco（及取反）/ inn，`字段-1`、`字段-2`，`sort=id:asc`、`current`、`pageSize` |
| 换表名、换 schema | `mapTables`、`inSchema` | `orm.mapTables(&db, .{ .{ Post, "t_post_old" } })`、`orm.inSchema(&db, "archive", .{ A, B })` | ✅ | 执行器的包装，发出去的语句里整词换表名；导航、子查询、建删表都跟着换；inSchema 要列出实体 |
| 二级缓存 | `-cache` | — | ➖ | easy-query-ts 自己也是后加的可选包，等有热点读再说 |
| 分表 / 分库 | `sharding` | — | ➖ | 先用库自己的分区 |
| 读写分离之外的多库 | — | — | ➖ | |
| 跨库链接 | 不做 | — | ➖ | 同 easy-query-ts |

## 15. 补全的规律（用 ZLS 0.17.0 实测得出的，都写进了代码和测试）

1. **结果类型必须是声明的类型**：实体、DTO、就地写的 `struct {…}`、声明的泛型（`Page(T)`）。`@Struct` 推出来的类型 ZLS 不执行、看不见。
2. **结果类型直接作为类型参数往下传**（`pub const Row = R;`、`toList` 返回 `![]R`）。不要写 `if (…) A else B` 算类型：
   ZLS 算不了分支，取第一支，给出的是**错的**补全（实测：形状推出的结果行显示成实体的列）。
3. **引用用代码生成的普通结构体**：列是零大小的字段，导航是方法。泛型的 `fn User(comptime scope, comptime path, comptime nullable) type` ZLS 能补全，
   和 `std.ArrayList(T)` 是同一种写法。
4. **生成的列把类型写成字面的类型名**（`NumCol(…, ?i32, nullable)`），可空性单独一个参数；写成 `NullableIf(nullable, T)` 时 ZLS 显示 `Col(either type)`。
   类型声明（引用上的 `pub const Entity`）不出现在实例的补全里，可以放心加；字段（包着来源的 `s`）藏不掉。
5. **结果类型不要从 `anytype` 的值里反射出来**：where 的条件元组、映射字面量都是 `anytype`，由它们加工出来的类型
   （`@typeInfo` 遍历、`@Struct` 拼）ZLS 算不了。所以结果类型走显式的类型参数（`select(T, …)`），条件和映射只用来检查和降成 IR。
6. **方法直接定义，不用「声明 = 函数」的别名共用**。`pub const eq = Ops(Self).eq;` 或 `pub const eq = shared.eq;` 在链式表达式的结果上
   （`u.age.plus(1).`、聚合的结果）ZLS 0.17.0 会丢掉一个别名（实测丢过 `eq`、`ge`），直接定义的方法没有这个问题。
   代价是比较方法在文本 / 数字 / 其他 / 聚合四个类型上各写一份。
7. **只对某些类型有意义的方法只挂在那些类型上**：列分文本（LIKE、字符串函数）、数字（算术、区间、sum / avg）、其他（只有比较）三类，
   类别在生成引用时按字段类型选好（不在编译期 `if` 选，见第 2 条）。写错的报错就是 Zig 自己的 “no member function named 'like'”，编辑器里直接标红。
8. **每个公开写法都在 `src/completion.zig` 有一条探针**；补全不出来的写法不收。常见写错在 `compile_errors.zig` 有一段，报错要说清楚字段和改法。

## 16. ZLS 上发现的问题和可以改的地方

推荐的写法不依赖改 ZLS。发现的问题和如果要改 ZLS（用户同意可以改）能得到的：

| 问题 | 影响 | 绕开的办法 | 改 ZLS 能得到什么 |
|---|---|---|---|
| 不执行 `@Struct` | 推出来的结果类型、编译期展开的引用没有补全 | 声明结果类型、代码生成引用 | 能省掉 DTO 和生成步骤，但要在 ZLS 里做一个编译期解释器，工作量大 |
| `if` 算出来的类型取第一支 | 给出错的补全 | 类型直接作类型参数传 | 认不出时不给补全，而不是给错的；改动小 |
| 链式表达式的结果上丢一个别名方法 | 补全少一项 | 直接定义方法（比较方法写了四份） | 查清原因、修掉就能共用一份；像是解析泛型实例的第一个别名时撞上了递归保护，待查 |
| 字符串里的东西不补全 | 若以后加 `chain.sql(…)` 原生片段，占位符里不补全 | 片段里用 `{}` 占位、列仍用引用传入 | 没必要 |

## 17. 测试

`zig build test-all` 跑前三类，`zig build test-sql` 跑后两类（要先用 `db.sh` 起容器；连接串从不提交的 `.local/db.env` 读）：

| 类 | 在哪 | 现在 | 在测什么 |
|---|---|---|---|
| 单元测试 | 各文件末尾，`zig build test`；移植的 easy-query-ts 测试在 `src/port/`（见 [tests.md](tests.md)） | 264 个（`src/port/` 里 210 个，对应 easy-query-ts 的 231 个用例，多数在 PG 上真的执行；其余每个里断言若干句，含 HTTP 的路由 / 响应 / 回环地址上的服务器、强类型 JSON、列类型；实库执行的见下） | 生成的 SQL 和参数（含租户、自动填列、乐观锁、软删除的改写、sortBy、table 的运行期规划）、表格请求和排序参数的解析、假执行器跑对象树 / 分页 / 嵌套对象 / 软删除 / 多对多的解码；运行期规划和编译期结果一致、写错时的原因；MySQL 的写法；元数据；生成的引用和实体对不对得上 |
| 补全 | `src/completion.zig`，`zig build test-completion` | 100 个探针 | 起真的 ZLS，每个公开写法的补全列表（必须有 / 不多不少 / 没有） |
| 编译报错 | `src/compile_errors.zig`，`zig build test-errors` | 62 个用例 | 每个常见写错单独编译，要求失败且第一条报错里有期望的那句话 |
| 实库校验 | 单元测试里渲染出的每句 SQL（`testing.logSql`，`expectSql` 同时渲染 PG 和 MySQL 两份），`zig build test-sql` | PG 80 句、MySQL 68 句，各 13 张表 | 在 PG 17 的临时 schema、MySQL 8.4 的临时库里按实体建表，每句 `PREPARE`（语法、表名列名；PG 还查参数类型、ON CONFLICT 的唯一约束） |
| 实库执行 | `src/orm/postgres.zig` 末尾和 `src/port/`（表在 basalt_port schema，每个用例清空重写种子），`zig build test-sql`（没有连接串时跳过） | 4 个（写入、对象树、多对多、分页、聚合、upsert、更新、删除、软删除、约束冲突；事务和保存点；按主键读写、多行 insert、复合主键；租户隔离、自动填列、乐观锁冲突、软删除的删除、事务里的 forUpdate；sortBy、table 的筛选 / 关键字 / 条件树 / 分页和租户；每个父项前 n 条 / 第一条（一对多和多对多）；递归取下级 / 上级、perGroup 和分组查询的 toPage；数据权限、审计钩子在事务里提交 / 回滚；示例应用经真的 HTTP 的增删改查） | 在 PG 17 的 `basalt_it` schema 里真的执行：用 `returnId` 写入数据，查回来解码成声明的类型再比对；约束冲突的 SQLSTATE、出错后连接还能用 |

这几类测试抓到过的真问题：`.where(.{u.age})` 把一列放在条件位置居然编译通过（没有字段的列类型被当成了空的一组条件）；
ZLS 在链式表达式上丢别名方法；报错用例曾经因为期望的话出现在后面的报错里而误判通过（改成只看第一条）。

## 18. 下一步

正式的核心（规划器只依赖元数据、编译期和运行期共用，PG / MySQL 方言，`test-sql` 两个库都校验）已经做了。

PG 驱动（pg.zig 上的执行器）和实库执行的测试已经有了。

拦截器（租户、自动填列、按名字关掉）、乐观锁、`forUpdate()` 也做了（[dsl.md](dsl.md) 第 6 节）。

动态查询（`sortBy`、`table(request)`）也做了（[dsl.md](dsl.md) 第 7 节）。

HTTP 服务（`src/http/`）和示例应用（`examples/notes/`）也做了（[dsl.md](dsl.md) 第 8 节）。

easy-query-ts 的单元测试已经全部过完：要移植的 303 个都移植了（[tests.md](tests.md)）。

还是 📐 的 3 项：解码时省掉中间的 `Value`、按 SQL 缓存 PG 的命名语句（两项都是优化，不改写法）、SQLite 方言（用户定目前只做 PG）。
