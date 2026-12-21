# 查询（LINQ）：内存查询和编译期翻成 SQL（2026-12-20 设计，待做）

用户 2026-12-20 定：LINQ 参考 C# 的写法；**翻译不了的写法是编译错误**；范围变量保持 `from u in users`（不加隐含的 `it`）；
`into` 的收集器改叫 `collect`（`select x into y` 只保留“继续查询”一个意思）。
参考：C# 的查询表达式（语言规范 12.23）、用户自己的 TS 版 ORM `C:\Users\lionheart\IdeaProjects\easy-query-ts`（`docs/features`、`packages/test/test` 的 SQL 对照测试）。
现状（已做完的内存部分）见 [syntax.md](syntax.md) 第 14 节；旧的 ORM 设想在 `C:\code\basalt-llvm\docs\orm.md`（类型推导那部分照旧有效）。

## 0. 仓库的边界（用户 2026-12-20 定）

**本仓库**做内存查询和留给数据库的口子；**SQL 翻译、方言、驱动、实体关系**放以后新开的仓库（作为 basalt 的包依赖本仓库）。口子就这四个：

| 口子 | 内容 | 在哪做 |
|---|---|---|
| 查询语法和内存展开 | 第 2 节的子句、`collect`、`group … into g` 继续、`where` 接 `?bool`；展开成循环 / 生成器 | 本仓库（编译器） |
| 可翻译数据源的协议 | 数据源的类型有 `pub fn translate(comptime q: #QueryExpr) type` 时，查询不展开、整棵树交给它 | 本仓库（编译器） |
| `#QueryExpr` | 编译期的查询表达式树：节点种类、类型、源码位置、捕获的外层变量（绑定参数）；第 3 节 | 本仓库（编译器），带 `#compile_error` 指到节点的位置 |
| 查询里的语义规则 | 第 5 节的可空传播、比较、三值逻辑（内存展开和翻译器共用同一张表）；关系成员的类型协议（第 4 节：成员是个带 `relation_type()` 的编译期常量时，`u.company` 按它给的类型检查） | 本仓库（编译器） |
| 其余：`orm.one / many`、`translate`（SQLite / PG / MySQL）、渲染器和函数白名单、驱动、`Plan(Row)`、SQL 对照测试、写入 API、拦截器、校验器、DDL | 第 4、6、7、8 节 | **新仓库** |

本仓库自己的测试用一个**假的数据源**（测试里的 `translate`，把树渲染成字符串）验证口子：树的形状、类型、位置、绑定参数、编译错误的位置都能断言，不依赖任何数据库。

## 1. 要什么

| 要的 | 做法 |
|---|---|
| 一种写法，两种数据源 | 数据源是内存里的序列：展开成循环（不分配）；数据源是数据库的表：编译期翻成 SQL |
| 写错在编译期报 | 列名、类型、翻译不了的调用，都是编译错误，带源码位置和原因 |
| 同一条查询能拿内存数据测 | 内存和 SQL 的语义对齐（第 5 节：空值、比较、字符串函数） |
| 不求全 | 写入、实体追踪、缓存、分库分表都不放进 LINQ（第 9 节） |

## 2. 语法（和 C# 的对照）

子句：`from`、`let`、`where`、`join … on … equals …`（内连接）、`orderby 键 [descending], …`、`group 值 by 键 [into g]`、`select 值 [into y]`、`collect 收集器`。
都是上下文关键字（第 14 节的规则不变：只有表达式以 `from 名字 in` 开头才按查询解析）。`ascending` 是默认，不再作关键字。

与现状相比的改动：

1. **`collect` 取代 `into` 的收集器**：`… select x collect list(a)`、`collect sum`、`collect count`、`collect first`、`collect map(a)`、`collect set(a)`。
   `into` 只剩“继续查询”：`select x into y` 和 `group … into g`（C# 同款）。范围变量叫 `count`、`sum` 不再撞车。迁移：`basalt fix` 批量改。
2. **`group … by … into g` 可以继续写**（现在只能收尾）：
   ```zig
   from u in users
       group u by u.city into g
       where g.count() > 1                              // 内存：分组后再筛；SQL：HAVING count(*) > 1
       orderby g.key
       select .{ .city = g.key, .n = g.count(), .oldest = g.max(|x| => x.age) }
       collect list(a)
   ```
   `g` 是 `Group(K, V)`：`g.key`；聚合方法 `count()`、`sum(f)`、`min(f)`、`max(f)`、`avg(f)`、`any(f)`、`all(f)`、`first(f)`；`from x in g` 能再遍历成员。
3. **`where` 的条件可以是 `?bool`**：`null` 表示“没有这个条件”，写动态条件不用拼接：
   `where if (min_age) |a| u.age >= a else null`。内存里 `null` 当 `true`；SQL 里按运行时有没有值挑片段（第 7 节）。
4. 暂不做：`join … into g`（分组连接，2026-12-21 又定不做，见 6.3）和 `left join`——有导航（第 4 节）以后大多数联接写成 `u.company.name`；没外键的左连接以后再加 `left join` 子句。
5. 不加 `skip` / `take` / `distinct` 子句：它们是计划对象和 `seq` 的方法（第 6 节）。聚合不用占关键字，只在 `collect` 后面认。

## 3. 数据源：两类，按类型分

| 类型 | 查询怎么处理 |
|---|---|
| 内存里能遍历的（数组、切片、`lo..hi`、`List`、带 `next()` 的迭代器、带 `iter()` 的容器） | 展开成循环，现在的实现（`selfhost/front/sema/query.bsl`） |
| 带 `Entity` 和 `run_query` 的（数据库的表、视图；2026-12-20 实现，`selfhost/front/sema/query_sql.bsl`） | 不展开成循环：`from … where … orderby … select` 改写成 `源.run_query(树, &.{ 源.param(外面的变量), … }, \|u\| => 选的值)` |

**现在的协议（取代了原来的 `translate(comptime q: #QueryExpr)` 草案）**：编译器把 where / orderby / select 里用到范围变量的部分翻成一棵**平铺的节点数组**（`Tree`，basalt-query 的 `query/translate.bsl`；字段 `u.x`、导航 `u.a.b`、比较、`and`/`or`/`!`、`== null`、算术、`contains`/`starts_with`/`ends_with` 对字符串字面量），
不用范围变量的子表达式整个当**参数**（`源.param(e)`，运行时取值）；树是匿名字面量，按 `run_query` 的参数类型（`Tree`）转换，数据源类型不用被编译器按名字找。
结果类型 R 由最后那个 lambda `|u| => 选的值` 推出（`Fn(E) $R`）；select 一个范围变量就是整个实体（空的选列表），`select .{ … }` 的每个值是一列、按位置解码。
翻不了的写法（调自己的函数、switch、闭包、join / let / group 等还没支持的子句）是编译错误 S002。
**已做**：外面的变量当参数；字段名对着实体的结构体编译期查（关系名放行）；一对多、多对多关系的 `any(|p| => …)` / `count()`（相关子查询）；显式 `join` / `left join` / `right join`（最多连两个别的 SQL 源，对应 `run_join` / `run_join3`，可以混着写）：lambda 的参数类型取各源的 `Entity`；可空的变量（`left join` 右边的、`right join` 前面的）用 `源.left()` 包一下（它的 `Entity` 是 `?实体`），select 里它们的字段访问编译器标成 `?.`；`take` / `skip` 是结果上的方法。
**编译期整棵翻成 Plan（已做，2026-12-20）**：现在 `translate` 在运行时跑，编译期只跑不分配的 `check_tree`。要把整棵树在编译期翻成 `Plan` 常量，编译期解释器要三样：① 堆分配；② 接口值；③ 把结果物化成运行时的常量。**这三样已经做了**（`run/comptime_alloc`）：`std.core.mem` 的 `try_alloc` / `try_create` / `try_realloc` / `realloc_bytes` / `free` / `destroy` 在编译期是内建（落在求值的格子上，分配器参数只是占位，所以 `List(T)` 的扩容、`mem.create` 都能跑；`HashMap` 不行：`#hash` 依赖运行时的种子）；接口值编译期是 `[指针, 各槽的函数]`，按槽调用；结果里的 `*const T`（指向单个值）物化成只有一个元素的私有常量数组、指针指着它（每个指针各拷一份，不保持别名）。探针里 `plan.bsl` 的 `bin(a, …)` 在编译期造的 `Expr`（带 `*const Bin`）运行时读对了。**basalt-query 这边也做了**：Plan 有 `Expr.param(i)` 占位和 `Select.bound`；`run_query` / `run_join` 在编译期跑 `translate_sym`，`Query.plan` 在运行时只填参数、`limit` / `offset`，聚合由 `apply_agg` 套上去；`plan_nested` 的父键是运行时的值，仍在运行时翻。

**编译期校验（已做）**：数据源的 `run_query` / `run_join` 把树收成 `comptime` 参数，里面编译期跑一个不分配的校验（basalt-query 的 `check_tree`）：字段名、关系名拼错、对一对多关系直接导航都是编译错误（S029）。这靠编译期求值能通过函数指针调用具名函数（2026-12-20，`tests/cases/run/comptime_fn_ptr.bsl`；闭包不行）。
**聚合和分组（已做，2026-12-20）**：`from p in people where … select p.age collect sum`（`count` / `sum` / `min` / `max` / `avg` / `first`）：编译器在 `run_*` 的结果上接同名方法，`Query` 改 `Tree.agg`，`translate` 把选的值包进聚合函数（`count` 是 `COUNT(*)`，没有行时 `sum` / `min` / `max` / `avg` 是 `null`，结果类型是 `?T`）；适配器用 `scalar`（聚合的值）、`fetch_one`（`first`，没有行是 `null`）取。`select p.name` 这类一列的结果，行类型就是那一列的类型（`sql.decode` 对非结构体读第 0 列）。
`group o by o.user_id into g where g.count() >= 2 orderby g.key descending select .{ .user = g.key, .n = g.count(), .sum = g.sum(|x| => x.total) }`：`GROUP BY 键`，`g` 后面的 `where` 是 `HAVING`，`g.key` 是键表达式，`g.count()` / `sum` / `min` / `max` / `avg` 是聚合；lambda 里的 `g` 是 `GroupView(E, K)`（只为推类型，运行时不构造）。可以接一个 `join`（`from o in orders join b in buyers on … group o by b.name into g …`，聚合的 lambda 收所有范围变量：`g.sum(|x, y| => x.total)`，对应 `group_join` / `GroupView2`）。限制：`orderby` 要写在 `group` 后面，最多一个 `join`，`any` / `all` / `first` 这类聚合还没有。
**嵌套投影（已做，2026-12-20）**：`select .{ .name = u.name, .posts = from p in u.posts where … orderby … select .{ .title = p.title } }`。编译器把子查询序列化进 `Tree.nested`（关系名、内层范围变量、列、条件、排序），在 lambda 里换成占位 `源.rel("posts").nest(|p| => …)`（类型是 `Nested(子行的类型)`，结果行里字段 `posts.items` 是子行）。主查询只多选一列父键（实体的主键，要单列主键），适配器（`query.fetch_nested`）再发**一条**按外键 `IN (所有父键)` 的子查询，按键拼回——两条查询，不是 N+1。子查询的列和外键之间是 `sql.decode_keyed`（跳过 `Nested` 占位字段、读后面的键列）。认一对多（`has_many`）和多对多（`many_to_many`：子查询从中间表出发连目标表）、单列外键、子查询的基是 select 的那个实体。每个父行最多 n 条写 `(from p in u.posts orderby … select …).take(n)`（2026-12-21）：子查询里 `ROW_NUMBER() OVER (PARTITION BY 外键 ORDER BY …)`、外面套派生表取 `rn <= n`。两层（2026-12-21）：子行的 select 里再写 `.comments = from c in p.comments select …`，子查询多选子行自己的主键（`sql.decode_keyed2_owned`），孙行再发一条按它的 `IN` 拼回——一层一条查询；结果行里的占位是 `Nested(子行的类型, 子行的实体)`，一条查询最多 4 个嵌套投影。子查询是另一条语句：它的 where / orderby / select 里读外层的行（`where p.title == u.name`）是编译错误（S002），要的话在外层过滤、或者把那个值选在列表旁边。
**还没做的（⏸ 以后再说）**：编译期就把树翻成 Plan：要编译期求值能用分配器（解释器还不支持接口调用，`mem.Arena.allocator()` 就是一次接口调用）；做法是给 `translate` 一个编译期用的、写进固定缓冲区的分配器，或者让 Plan 的节点用索引放进定长数组。现在的编译期校验（`check_tree`）已经拦住字段名、关系名写错这类最常见的错误。

翻译函数是库代码，不是编译器的一部分：SQLite、PG、MySQL 各自一份（方言就是数据源类型的一个参数，`Db(Postgres)`），
共用 basalt-query 核心包里的渲染器和白名单；执行照 basalt-sql-drive 的驱动契约 `sql.Conn` 写一份泛型（`query.Adapter`）。

## 4. 实体和关系：结构体加编译期声明

```zig
pub const User = struct {
    pub const table = "t_user";
    @primary_key @generated id: i64,
    name: []const u8,
    age: ?i32,
    company_id: ?i64,
    pub const company = orm.one(Company, .{ .local = .company_id, .remote = .id });          // 外键可空 → 导航可空
    pub const posts = orm.many(Post, .{ .local = .id, .remote = .user_id });
    pub const big_posts = orm.many(Post, .{ .local = .id, .remote = .user_id }, .{ .where = |p| => p.amount > 100 }); // 固定条件
    pub const roles = orm.many_to_many(Role, .{ .through = UserRole, .through_local = .user_id, .through_remote = .role_id });
};
```

- `.local` / `.remote` 的类型是字段名枚举：写错是编译错误；类型对不上（`?i64` 对 `i32`）报“外键 company_id 是 ?i64，Company.id 是 i32”。
- 复合外键写字段名数组；`orm.path(Menu, .{ .roles, .menus })` 经几个导航到目标（去重）。
- 关系上的固定条件：多对一放进 `LEFT JOIN … ON`（不满足时导航为空、不过滤主表的行），一对多放进子查询（来自 easy-query-ts 的 `relation-filter` 测试）。

查询里的使用（`from u in db.users` 的 `u` 是行引用，字段和导航都按类型检查）：

| 写法 | SQL |
|---|---|
| `u.company.name` | `LEFT JOIN t_company t1 ON t1.id = t0.company_id`，同一个导航只 join 一次；结果 `?[]const u8` |
| `u.posts.any(\|p\| => p.title.starts_with("orm"))` | `EXISTS (SELECT 1 FROM t_post … WHERE t2.user_id = t0.id AND …)` |
| `u.posts.count()`、`.sum(f)`、`.min(f)`、`.max(f)`、`.avg(f)`、`.none(f)` | 相关的标量子查询；空集合 `count` 是 0、`sum` / `min` / `max` 是 `null`（返回 `?T`） |
| `u.posts.where(f).count()`、`u.big_posts.count()` | 条件叠加在关系上 |
| `from p in u.posts orderby p.id select .{ .title = p.title }` | 嵌套投影：一对多的列表（第 6 节） |
| select 里 `u.company.name`（多对一的导航） | LEFT JOIN 出来的列，结果是 `?T`（2026-12-21；lambda 里换成替身 `源.rel("company").nav_of(\|t\| => t.name)`，只为推类型） |
| select 里 `u.posts.count()` / `count(\|p\| => …)` / `any(…)` / `sum(\|p\| => …)` / `min` / `max` / `avg` | 标量子查询（2026-12-21）；聚合是 `?R`（没有相关的行是 null）、`avg` 是 `?f64`；聚合只认 select 的那个实体的关系 |
| `u.posts.all(\|p\| => …)` / `u.posts.count_distinct(\|p\| => …)` | `NOT EXISTS (… AND NOT 条件)`（没有相关的行也算满足）/ `COUNT(DISTINCT …)` 的标量子查询（2026-12-21） |
| `(from p in u.posts orderby p.id descending select p.title).first()` / `.at(1)` | 标量子查询：`(SELECT 值 … ORDER BY … LIMIT 1 OFFSET i)`，`?T`（没有行是 null），select、where 里都能用；`i` 是整数字面量（2026-12-21） |
| `u.latest_post.title`（`one_of_many(Post, .{ .to, .order_by, .descending })`） | 一对多里排序取第一行当一对一：LEFT JOIN，ON 里“主键 = (SELECT 主键 … ORDER BY … LIMIT 1)”（2026-12-21，basalt-query 的关系） |
| `from t in (from p in posts orderby p.id select …).take(2) …` | 查询上返回同类的方法（`take` / `skip` / `distinct_rows` / `with_deleted`……）的结果也能当源：派生表里的 take 在外层排序之前生效（2026-12-21） |
| select 里调体是 `.{ … }` 的用户函数：`select post_card(p)`（视图） | 内联、展开成各列（2026-12-21）；basalt-query 按 `@View` 的结构体读回。视图的体照常类型检查：里面不能写导航、嵌套投影 |
| select 里整个实体：`.user = u`、`.company = u.company`、嵌套投影的 `select p` | 展开成那个实体的每一列（2026-12-21）；basalt-query 解码时按字段接着读回实体（标了 @Table 的结构体），`?实体` 看主键是 NULL 就是 null——对照 easy-query 的 include |
| `group p by .{ .u = p.user_id, .big = p.amount > 100.0 } into g` | 多列的键：一列一列 GROUP BY，`g.key.u` 取那一列（2026-12-21） |
| `group p by grouping.rollup(.{ … }) into g` / `grouping.cube(…)` | 小计、总计（basalt-query 的 query.grouping）：`g.key` 的每一列都是可空的；PG `ROLLUP(…)` / `CUBE(…)`、MySQL `… WITH ROLLUP`（没有 CUBE）、SQLite 都没有（2026-12-21） |
| 数、布尔的字面量（`> 100.0`、`== 1`、`true`） | 直接写进 SQL 文本（不当参数）：GROUP BY 和 SELECT 里同一个式子文本才一样（2026-12-21） |
| `p.settings.tags[0]`（JSON 列里数组的元素） | 下标是整数字面量，接在 JSON 路径后面（SQLite / MySQL `$.tags[0]`、PG `#>> '{tags,0}'`）；`p.settings.tags.count()` 在 select 里也行（2026-12-21） |
| `u.age as f64` / `as i64` / `as d64` / `as []const u8` | `CAST(… AS 各家的类型名)`（2026-12-21；SQLite REAL / INTEGER / NUMERIC / TEXT，PG double precision / bigint / numeric / text，MySQL DOUBLE / SIGNED / DECIMAL(38, 10) / CHAR） |
| `$"用户 {u.name}，{u.age} 岁"`（文字模板） | 文字和洞（`CAST(… AS 文本)`）一段段拼起来（2026-12-21）；洞里不能写格式 `{x:…}` |
| `d.status == .published`（枚举字面量） | 成员名的文本（basalt-query 把枚举列存成成员名；2026-12-21） |
| select 里套着的对象 `.stats = .{ .posts = …, .max = … }` | 按叶子拆成一列一列，解码时按 `#is_anon` 拼回（2026-12-21）；嵌套投影要写在最外层 |

- **同一个一对多导航上的几个聚合**，翻译器合成**一个**分组的 `LEFT JOIN (SELECT user_id, count(*), sum(amount) … GROUP BY user_id)`，不发一串相关子查询（easy-query-ts 的 `groupJoin`，由翻译器自动选，用户不用写）。
- **子查询的边界**（照搬 easy-query-ts 的规则，翻译器因此简单）：`in (子查询)` 和标量子查询是**独立**的、不能引用外层的行；
  要引用外层的一律用导航的 `any` / `count` / …。
- **同一份导航在内存里也能用**：内存数据的 `User` 若有 `posts: []Post` 字段，`u.posts.any(…)` 是普通的 `seq` 方法，一条查询两边通用。

## 5. 语义：内存和 SQL 对齐

编译期在查询的表达式里，**可空值按 SQL 的规则传播**（只在查询里；普通代码照旧：可空要先判断）：

| 写法 | 规则 |
|---|---|
| `u.company.name`，`company` 可空 | 结果 `?T`（`NULL` 传播） |
| `u.age >= 18`，`age` 是 `?i32` | 允许；`age` 为 `null` 时结果是“未知”，`where` 里当 `false`。内存展开成 `age != null and age.? >= 18` |
| JSON 列（`@Column(.{ .store = .json })`）里的字段：`p.settings.level` | 按路径取值（2026-12-21）：SQLite `json_extract`、PG `#>>` 再按叶子的类型 CAST、MySQL `JSON_EXTRACT` 再 CAST / `JSON_UNQUOTE`；编译器给字段节点带叶子的类型；JSON 数组 `o.body.items.any(\|i\| => …)` / `.count()` 是元素当表的子查询（json_each / jsonb_array_elements / JSON_TABLE） |
| `nulls.same(a, b)`（basalt-query 的 query.nulls） | 空值也能比的相等：SQLite `IS`、PG `IS NOT DISTINCT FROM`、MySQL `<=>`（内存里 null 和 null 相等；`==` 照旧是 `=`） |
| `u.age == null`、`u.age != null` | `IS NULL` / `IS NOT NULL`（TS 版要求写 `isNull()`，我们 `== null` 本来就是可空的判断） |
| `a and b`、`a or b`、`not a` | 三值逻辑照 SQL；内存里按同一张真值表展开 |
| 两个 `from`（`from o in orders from u in users where …`） | cross join（已做，2026-12-21）：每一对，条件写在 where 里；SQL 里是 ON 恒真的内连接（拦截器的条件照常加） |
| `x in ids`（运行时的切片）、`x in [lo..hi)`（区间）、`x in 子查询` | 切片：`IN (…)`（已做，2026-12-21：参数是 `sql.Value.many`，渲染时展开；空列表是常量 `1 = 0`，`not in` 空是 `1 = 1`）；区间翻成比较（已做）；子查询（已做：另一条 SQL 源上的查询，run_query 多给一个参数带过去；不能用外层的范围变量） |
| `s.starts_with(p)`、`ends_with`、`contains`、`like` | `LIKE ? ESCAPE '\'`，参数里的 `%` `_` `\` 转义，前后缀的 `%` 在渲染时加 |
| `a ?? b` | `COALESCE(a, b)`（已做） |
| `if (c) a else b`（不带捕获） | `CASE WHEN … THEN … ELSE … END`（已做）；带捕获的 `if (x) \|v\| …` 翻不了 |
| `+ - * /`、`%`、`x.abs()`、`x.min(y)` / `x.max(y)`（两个值） | 算术（已做）；`min` / `max` 是 `LEAST` / `GREATEST`（SQLite 的两参数 `min` / `max`）；整数除是整数除；`decimal` 类型走数值文字（不经浮点） |
| 字符串：`s.len`、`s.to_lower_ascii(a)` / `to_upper_ascii(a)`、`s.trim()` / `trim_start()` / `trim_end()` | 已做：std 里真实的方法（内存里照常跑），SQL 里 `len` 是字节数（`octet_length`，MySQL 的 `length`），大小写的分配器实参在 SQL 里不用；截取 `s[i..j]` / `s[i..]` 翻成 `substr`（SQL 按字符，只有 ASCII 时和内存里按字节切的一样，用户 2026-12-21 同意；起点、长度没用到列时在 basalt 里算好当参数）；拼接写 `fmt.alloc_print(a, $"{p.name}#{p.id}")`，SQLite / PG 是 `\|\|`、MySQL 是 `CONCAT`（插值里不能带格式），任何一段是 NULL 结果就是 NULL |
| 时间：`d.year` / `month` / `day`（`DateTime` 还有 `hour` / `minute` / `second`）、`d.add_days(n)`、`d.to_days()`、截断 `dates.trunc(dt, .month)` / `dates.trunc_date(d, .week)`（basalt-query 的 query.dates，内存里照常算） | 已做：std.core.time 的 Date / DateTime 的字段和方法；SQL 按方言的模板写（SQLite `strftime` / `date` / `julianday`，PG `EXTRACT` / 日期加整数，MySQL `YEAR()` / `DATE_ADD` / `DATEDIFF`） |

**白名单之外的一切都是编译错误**（用户 2026-12-20 定），报错带源码位置和原因，例如：

```
q.bsl:12:30: error[Q003]: this call can't be translated to SQL (sqlite): 'my_fn'
    where u.age >= my_fn(u.name)
                   ^^^^^^^^^^^^^
  note: a query on a database table can call: (列出这个方言支持的函数)
  note: the same query on an in-memory slice has no such limit
```

编译错误的目录（照 easy-query-ts 的类型负例测试，`types.check.ts`）：数字和字符串比较、`like` 用在非字符串、不存在的列、一对多导航直接取列、
对非数值列 `sum`、从非日期取年份、字符串做算术、对没声明关系的类型用导航、参数类型不能绑定、方言不支持的写法（没有 `RETURNING` 等）。
捕获的外层变量（`min_age`）变成绑定参数；类型不能绑定（切片的切片、指针）时报错。

## 6. 查询值、计划对象、终结

没有 `collect` 的查询是**值**：

| 数据源 | 查询值 | 怎么用 |
|---|---|---|
| 内存 | 惰性序列（有栈的生成器；热的地方写 `for` 或 `collect` 展开成循环） | 现状，不变 |
| 数据库 | `Plan(Row)`：SQL 文本和参数个数是编译期常量；运行时只填参数 | `.take(n)`、`.skip(n)`、`.distinct()`、`.to_list(io, a)`、`.first(io)`、`.count(io)`、`.to_page(io, a, page, size)`（带总数）、`.stream(io)` |

- `collect list(a)` 对数据库是 `Plan(Row).to_list`（需要 `io`：`collect list(io, a)`）；内存里 `collect` 的聚合展开成循环里的累加。
- `skip` / `take` 在内存里是 `seq` 的方法，在数据库里是 `OFFSET` / `LIMIT`：同名，**不加关键字**。
- `prepare` 不需要：SQL 本来就是常量。
- **嵌套投影**：`select .{ .name = u.name, .posts = from p in u.posts select … }` 在编译期定好计划：主查询一条，一对多的子列表再发**一条**按 `IN (父键…)` 的查询拼回（避免 N+1）；
  方言支持 JSON 聚合时翻译器可以选一条语句的做法。结果类型是 `.{ name, posts: []struct{…} }`，不用写 DTO。
- **形状推导**：`select .{ … }` 是没写类型的结构体，字段类型由表达式推出，可空沿导航传递。

## 6.1 结果类型的推导（用户 2026-12-20 按建议定）

结果类型都是推出来的，不写 DTO。三种情形、三种写法，不加新的语言特性：

| 情形 | 做法 |
|---|---|
| 局部用，不命名 | 直接用推出来的没写类型的结构体（按结构判同：同名同类型的字段就是同一个类型，`select .{ .id = u.id, .name = u.name }` 和手写的 `struct { id: i64, name: []const u8 }` 是一个类型） |
| 跨函数、要命名 | `const Card = #TypeOf(行)`，或者让 `select` 直接造具名结构体：`select Card{ .id = u.id, .name = u.name }` |
| 泛型函数接任意形状 | `fn show(row: $R)` 配 `#fields(R)` 反射 |

三件要做的事（都不碰语言核心）：

1. **约定 `Item`**：每个序列类型（查询值、`Plan(Row)`、`seq` 的各节、`co.Generator(T)`）有 `pub const Item = T;`，再给内建 `#Item(x)` 取任意序列 / 计划 / 迭代器的元素类型
   （现在要写 `#elem(#return_type(#TypeOf(I.next)))`，`seq.bsl` 里就是这么取的）。`Plan(Row).Item = Row`。**编译器的小改动，先做。**
2. **按形状读（已做，2026-12-20）**：不另起 `std.core.shape` 和 `Selected(X)`——`json.read(a, text, |j| => .{ .id = j.i64("id"), … })` 直接放在 `std.core.fmt.json` 里，读取器 `j`（`json.Reader`）的方法：`i64` / `int(key, T)` / `f64` / `str` / `boolean`（必需成员）、`maybe_…`（可选，缺或 null 是 null）、`obj(key)`（子对象）、`list(key, |x| => …)` / `each(|x| => …)`（数组每项读成结果）、`has(key)`；读错（缺字段、类型不对、整数装不下）在读取器里记下、`read` 最后统一返回错误，lambda 里不用处处写 `try`。不建树：读取器只持有原文里这个值的片段，取成员时在原文里扫一遍对象、不要的值跳过（不分配），只解析要的那个——只读用到的字段（没用到的部分语法对不对不查，要整段校验先 `json.parse`）。原先的设想：`std.core.shape` 放 `Selected(X)`（编译期循环 `#fields(X)`、用 `#Struct` 把 `Node(T)` 换成 `T`），`json.read(a, text, |j| => .{ .id = j.i64("id"), … })`
   的结果类型由 lambda 推（现有的 `Fn(T) $R` 机制），第一个使用者是 JSON，以后 CSV、配置、命令行参数共用。读取器只取用到的字段，其余跳过（同数据库 `select` 的投影下推）。
   做法照 easy-query-ts 的 `Selected<X>`，用 comptime 的循环代替映射类型。
3. **和数据库 `select` 的分工**：数据库的 `select` 是把**带类型的表达式树**交给翻译器（`u.id` 本来就有类型），结果类型就是表达式的类型，不需要 `Node(T)`；
   JSON 没有静态结构，所以要读取器 DSL。两套机制各管各的、互不拖累。

## 6.2 复用、计算属性、临时属性（照 easy-query-ts 的 `defineComputed` / `defineView` / `defineScope` / `include`，2026-12-20）

easy-query-ts 里这几样各是一套 API；在我们这里**都归结成同一件事：查询里调用的纯函数，翻译器把函数体内联进表达式树**。
内存里它就是普通函数（直接执行），SQL 里被翻译；翻译不了的写法照第 5 节报编译错误，位置指到函数体里。

| easy-query-ts | 我们的写法 | 说明 |
|---|---|---|
| **计算属性** `defineComputed(User, { label, stage, postCount, companyName })`：像列一样用在 `where` / `orderBy` / `select` / `table` 筛选里 | 实体上的**方法**（可选 `@computed`）：`pub fn stage(self: User) []const u8 { return if (self.age == null) "未知" else if (self.age.? >= 18) "成年" else "未成年"; }`、`pub fn post_count(self: User) i64 { return self.posts.count(); }`、`pub fn label(self: User) []const u8 { return $"{self.name}#{self.id}"; }` | 查询里 `u.stage()` 内联成 `CASE WHEN …`；`u.post_count()` 成相关子查询；内存里同一个方法直接跑。名字和字段、导航重名是错误 |
| **临时属性** `include(u => ({ stage: u.stage }))`：整行外加几个算出来的值 | `let stage = u.stage()` 是查询里的临时变量；要“整行加几个值”写 `select .{ ..u, .stage = u.stage() }`（展开整行再加字段，结果是新的匿名结构体） | `let` 翻译器只把用到的算出来；展开要语言支持结构体的“展开”写法（`..`），没有时先写 `select .{ .id = u.id, … }` |
| **视图** `defineView(User, u => ({ id, company: u.company.name, posts: u.posts.toList(PostCard) }))`：可复用、可嵌套的投影 | 普通函数 `fn user_card(u: User) UserCard { return .{ .id = u.id, .company = u.company.name, .posts = from p in u.posts select post_card(p) }; }`，查询里 `select user_card(u)` | 内联；嵌套的视图就是函数调用函数；结果类型就是函数的返回类型（第 6.1 节） |
| **scope** `defineScope<{ tenantId: number }>(row => row.tenantId.eq(id))`：只声明依赖的列的结构类型 | 泛型函数 `fn of_tenant(row: $R, id: i64) bool where #has_field(R, "tenant_id") { return row.tenant_id == id; }`，查询里 `where of_tenant(u, 7)` | 没有这个字段的类型用它是编译错误（同它的类型负例）；多个 scope 就是多个 `where` |
| 自动带上的条件（租户、逻辑删除）`interceptor` | 数据源类型上的编译期声明（`@scope` 或 `Table(User, .{ .scopes = … })`），翻译器每次都加 | 新仓库；和上面的 scope 是同一种函数，只是自动加 |
| **可复用的 SQL 片段** `asTable()` 派生表、`union`、CTE | 查询值可以当数据源：`from t in (from p in posts select … )`；函数返回查询值就是复用：`fn adults(users: Source(User)) Query(User)` | 翻译器把内层查询合并进外层（没有 `LIMIT` 和聚合的直接并 `WHERE`），不能并的才生成派生表 |
| DTO 驱动的筛选 `filterBy(form, { title: 'startsWith', … })`、`table(request)`（前端表格的筛选 / 排序 / 分页白名单）、search 协议 | `where` 的条件接 `?bool`（第 2 节）：`where if (form.title) \|t\| p.title.starts_with(t) else null`；整套“按表单对象筛选”是库函数（遍历 `#fields(Form)` 生成这些 `?bool` 条件） | 新仓库，不进编译器 |

编译器要给的就一样东西：**`#QueryExpr` 里的函数调用节点带着被调函数的体**（被调函数是“单个 return 表达式”的纯函数、或标了 `@computed`），翻译器递归处理。除此以外这些都是库。

### 联接、关系种类（补充第 2、4 节）

- **`left join` / `right join` 进语言**：有了查询里的可空传播，`from u in users left join o in orders on u.id equals o.user_id select .{ u.name, o.total }` 里 `o` 的类型是 `?Order`（`right join` 则此前的范围变量变 `?T`），`o.total` 是 `?i64`。
  比 C# 的 `join … into g` 加 `DefaultIfEmpty()` 直白；SQL 里是 `LEFT JOIN`，内存里是循环里没匹配就给 `null`。`ON` 必须有条件（条件全被跳过时报错，免得悄悄变成笛卡尔积，来自它的 `joins` 文档）。**第 3 批就做**，不再是“后续”。
- **查询里对 `?T` 取字段的规则（用户 2026-12-20 定：学 EasyQuery-TS）**：`left join` 的范围变量是 `?T`，查询表达式里 `o.total` 就是 `o?.total`——`o` 是 null 整个是 null，类型自动变 `?i64`（字段本来可空的不再包一层，`o.user.name` 整条链同理）；
- **查询的 where 里 `?T` 比 `T`（2026-12-20，学 SQL 的 NULL）**：`where u.age >= 18`，`age` 是 `?i32`：没有值算不成立，有值按 `i32` 比（`==`、`!=`、`<`……都一样，不是 C# 的“null != 5 为真”）；要判断没有值写 `u.age == null`。只在 where 条件里这样（内存查询和 SQL 数据源一致）；两边都是 `?T` 或类型对不上照常处理 / 报错。
  只在查询表达式里隐式传播，普通代码仍要显式写 `?.` / `??`。C# 的 LINQ 在内存里是 `NullReferenceException`、翻成 SQL 后又变成 NULL，同一句话两种行为；EasyQuery-TS 里 left join 那张表的列类型就是 `T | null`、没配上整行是 `null`，内存和 SQL 一致——我们照它。
  所以内存里和 SQL 里必须同一个行为，以后用同一批查询在内存和真数据库上做差分测试。
- 内连接要求导航非空时，在关系上声明 `required`（得 `INNER JOIN`、导航不可空）。
- 关系的种类补上：`one_of_many(Book, .books, .{ .order_by = |b| => b.year desc })`（从一对多里取最新 / 最贵的一条当一对一）、`many_on(Book, |reader, book| => book.id.in_csv(reader.book_ids))`
  （任意条件的关系：逗号分隔的外键列、路径前缀的树；条件是对两个行引用的表达式，同样被翻译）、`path` / `path_one`（经几个导航到目标）、关系上的 `where`（固定条件）、关联键为空串时不查子项。
- **值对象**（easy-query-ts 的 `embed`）：结构体里的结构体字段就是值对象，列名默认带字段名前缀（`address_city`），`@prefix("geo_")` 换；全可空时整个可省。
- 树（`toTree`、递归 CTE）：库函数。

## 6.3 联接和各种查询的写法（2026-12-20）

**选择原则**：有关系声明就用导航（隐式 `LEFT JOIN` / `EXISTS`）；没有外键、或要把一对多展平成“父子对”时才写显式 `join`。

| 联接 | 写法 | 范围变量的类型 | SQL |
|---|---|---|---|
| 内连接 | `join o in orders on u.id equals o.user_id` | `o: Order` | `INNER JOIN` |
| 左连接 | `left join o in orders on …` | **`o: ?Order`** | `LEFT JOIN`；内存里没匹配就给 `null` |
| 右连接（2026-12-20 内存的做了） | `from u in users right join o in orders on u.id equals o.user_id`（`u` 变 `?T`） | `u: ?User` | `RIGHT JOIN` |
| | 内存的做法：循环倒过来（外层遍历右边、内层遍历左边，一个也没配上 `u = null`）；只能紧跟第一个 `from`，左边的数据源要能重复遍历（数组、切片、`List`、区间） | | |
| 全连接 | `full join`（两边都 `?T`；方言不支持时编译错误） | | `FULL JOIN` |
| 交叉连接 | 两个 `from` | 都非空 | `CROSS JOIN`，条件写 `where` |
| 自连接 | 同一个表两个名字：`from c in depts join p in depts on c.parent_id equals p.id` | | 两个别名 |
| 多键 | `on .{ u.tenant, u.id } equals .{ o.tenant, o.user_id }` | | `ON … AND …` |
| 非等值 / 任意条件 | `join o in orders on o.created_at >= u.joined_at`（`on` 后面是 `bool`，不写 `equals`） | | 原样进 `ON`；内存里是循环加条件 |

- `ON` 必须有条件：条件全被 `?bool` 跳过时是编译错误（免得悄悄变成笛卡尔积，来自 easy-query-ts 的 `joins` 文档）。
- 关系上的固定条件（`big_posts`）进 `ON`，`left join` 因此不会丢主表的行。联接以后导航照样能用（`o.user.name`）。
- **分组连接 `join … into g` 不做（用户 2026-12-21 定）**：每个左边带一组右边，用下面三种写法之一：
  ① 有关系声明就用导航：`u.orders.count()` / `u.orders.any(…)`（SQL 里是 `EXISTS` / `COUNT` 子查询）或嵌套投影 `.orders = from o in u.orders select …`（一条主查询加一条 `IN` 子查询拼回，没订单是空列表）——最直接，推荐；
  ② 没声明外键的关系：`left join` 再 `group o by u.name into g`（见下）；
  ③ 只要每个订单一行：`left join`（不学 C# 的 `into g` 加 `DefaultIfEmpty()`）。
- **`left join` 再 `group … into g` 的口径**（`run/query_left_join_group`）：没配上的左边在 `left join` 以后是**一个 `null` 成员**，所以 `g.count()` 数的是成员个数——没有订单的用户是 1，不是 0；
  只数配上的写 `g.count_if(|x| => x != null)`；取值的聚合把 `null` 成员当 0（`g.sum(|x| => x?.total ?? 0)`），或者 `g.all(|x| => x == null)` 找出没配上的。SQL 数据源里同理：`COUNT(*)` 数那一行，要数配上的用关系的 `count()`。

| 查询 | 写法 | SQL |
|---|---|---|
| 排序、分页、去重 | 查询值（计划对象）接 `.take(n).skip(m)`、`.distinct()`、`.to_page(io, a, page, size)` | `ORDER BY … LIMIT n OFFSET m`；`to_page` 另发 `COUNT(*)` 拿总数 |
| 分组加 HAVING | `group o by o.user_id into g where g.count() > 3 orderby … select .{ … }` | `GROUP BY … HAVING … ORDER BY …` |
| IN 子查询（独立，不能引用外层） | `where u.id in (from p in posts select p.user_id)` | `IN (SELECT …)` |
| EXISTS / NOT EXISTS | 导航：`u.posts.any(f)`、`u.posts.none()` | `EXISTS` / `NOT EXISTS` |
| 标量子查询 | `select p.amount collect avg` 先算成一个值，作为绑定参数；翻译器认出来时内联成标量子查询 | |
| 联合 | `q1.union(q2)`、`.union_all`：两边按列名对齐，结果是派生表，可以接 `orderby` / `take` | `UNION` |
| 派生表、窗口函数 | 窗口函数（已做，2026-12-21）是 basalt-query 的 `query.win` 模块：`win.row_number(win.over().partition_by(p.user_id).order_by_desc(p.id))`、`win.sum(p.amount, win.over()…)`、`rank` / `dense_rank` / `count` / `avg` / `min` / `max` / `lag` / `lead` / `first_value` / `last_value`，框 `.rows(.{ .preceding = 1 }, .current_row)` / `.range(…)`，编译器按模块（单元前缀 query.win）认出来翻成 `… OVER (…)`；不加关键字。查询值当数据源也做了（2026-12-21）：`from t in (from p in posts select .{ … }) where t.rn == 1 select …`，或者先 `const ranked = from …;` 再 `from t in ranked`——basalt-query 的 `Query` 带 `Entity` 和 `run_query`，编译器就当它是 SQL 源（from 后面可以直接写一条 SQL 源上的查询）；外层 plan 时内层的计划成派生表 `(SELECT … AS 字段名) t0`，内层的参数各用各的 | `FROM (SELECT … ROW_NUMBER() OVER …) t` |
| 递归（树、层级） | `db.with_recursive(...)`（库函数） | 递归 CTE |
| 行锁 | `(from … select u).for_update().first(io)` | `FOR UPDATE` |

内存里同一份写法能跑（除了方言专属的窗口、CTE、锁）：`join` 是又一层循环加比键，分组连接建哈希表，`left join` 没匹配时给 `null`。
所以同一批数据能拿内存和 SQLite 各跑一遍、结果必须一致（批 4 的差分测试）。

## 7. 动态条件和参数

`where` 里 `?bool` 的条件是运行时才知道有没有：翻译器把 `WHERE` 拆成片段，每个可选条件一个标志位；
运行时只按标志拼已经渲染好的片段（常量字符串的连接，没有逐字符的构造），参数按同一个顺序绑定。
同一条语句的组合数有上限（超过 8 个可选条件报错，让用户拆查询）。

## 8. 分批做

| 批 | 仓库 | 内容 | 验证 |
|---|---|---|---|
| 1 | 本仓库 | 内存侧：`collect`（取代 `into` 的收集器，旧写法报带改法的错）、`group … into g` 可继续、`where` 接 `?bool` | `tests/cases/run/query*.bsl`、`sema/query.bsl` 补 |
| 2 | 本仓库 | 联接：`left join` / `right join` / `full join`、`join … into g`、`on` 接任意 `bool`；口子：`#QueryExpr`（函数调用节点带被调函数的体）、`translate` 协议、查询里的可空传播、关系成员的类型协议；`left join` / `right join` 子句（范围变量是 `?T`） | 假数据源的 sema 用例（树的形状、类型、位置、绑定参数、错误位置） |
| 3 | 新仓库 | basalt-query：`orm.one / many`、SQLite 的 `translate`（from / where / orderby / select / take / skip / 导航 `any` `count` 和隐式 JOIN / 白名单函数 / 参数绑定）、SQLite 驱动 | **SQL 文本的对照测试**：照 easy-query-ts 的 `sqlite.sql.test.ts`、`relation-filter`、`group-join` 逐条移植；再跑真 SQLite（内存库）核对和内存查询结果一致 |
| 4 | 新仓库 | 嵌套投影、`to_page`、`having`、一对多聚合合并成分组 JOIN、多对多、`path` | 同上；差分测试：同一批查询在内存数据和 SQLite 上结果一样 |
| 5 | 新仓库 | PG、MySQL 的方言；方言能力（`RETURNING`、`ON CONFLICT`、行锁）写进数据源类型 | |
| 后续 | 新仓库 | 写入（`insert` / `update` / `delete` / `save` 一棵树）、拦截器（租户、逻辑删除）、`validators(Entity)`、DDL 与迁移快照——都不是 LINQ，是 basalt-query 的方法 API | |

## 9. 不做

- `join … into g`（分组连接，C# 的 GroupJoin；2026-12-20 自己定的不做）：要把每个左边元素匹配上的右边元素收成集合，得隐式分配，和语言“不藏分配”冲突。同样的效果：内存里用 `left join` 加 `group … into g`，SQL 数据源里用关系的 `any` / `count`（一对多、多对多都有）。

实体追踪和工作单元（easy-query-ts 也明确不做）；运行时拼 SQL 的字符串构建器（SQL 是编译期常量）；翻译不了时悄悄退回内存里过滤；
LINQ 里的写入；`join … into g`、`left join`（第 2 节，导航够用以后再说）。
