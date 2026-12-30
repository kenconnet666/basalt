# 查询：内存里的链和数据库的链

**用户 2026-12-21 定**：去掉 `from … select` 的查询写法（2026-12-20 定的 LINQ 方案作废），内存和数据库都写成链，照 easy-query-ts、
Java Stream、Kotlin Sequence、Rust Iterator、C# 的方法语法。写法和规则在 [syntax.md](syntax.md) 第 14 节；ORM 的设计、出口方法、
实体和关系在 [basalt-query](https://github.com/kenconnet666/basalt-query) 的 docs/design.md。

## 0. 仓库的边界（用户 2026-12-20 定，照旧）

| 部分 | 在哪 |
|---|---|
| 内存的链：`std.core.seq`（不分配的一节、要分配的一节、出口） | 本仓库（std） |
| 数据库的链：SQL 数据源上的子句方法由编译器拼成查询（`selfhost/front/sema/query_chain.bsl`），翻成节点树（`query_sql.bsl`）交给数据源的 `run_query` | 本仓库（编译器） |
| 数据源的协议：类型带 `Entity` 和 `run_query`（`param` / `rel` / `shape` / `grouped_by` / `nest` / `left` 这些翻译时调的方法）；节点树的约定在 basalt-query 的 query/sql/translate.bsl | 两边约好 |
| 视图（可复用的投影）：带 `@SqlView` 的函数、最后一个实参是 lambda 的调用就是声明一个视图，见下面第 3 节 | 两边约好 |
| 实体和关系、翻译成 SQL、方言、驱动、会话、写入、拦截器、迁移 | basalt-query、basalt-sql-drive |

本仓库的测试用**假的数据源**（`tests/cases/run/query_sql_source.bsl`、`sema/query_sql_source.bsl`、`sema/query_chain.bsl`、`sema/query_views.bsl`）验证口子：
树的形状、参数、编译错误的位置都能断言，不依赖数据库。

## 1. 要什么

| 要的 | 做法 |
|---|---|
| 一种写法 | 内存和数据库都是链；同名的方法意思一样（`where` / `select` 只在数据库的链上是子句，内存里是 `filter` / `map`，同 Rust） |
| 写错在编译期报 | 数据库的链：字段名、关系名、翻译不了的写法都是编译错误，带源码位置；lambda 的参数是真的实体类型 |
| 不藏分配 | 内存里要分配的一节（排序、分组、连接、去重）分配器写在调用处 |
| 计划编译期定 | 数据库的链整棵树在编译期翻成 SQL 的计划，运行时只填参数和 take / skip |

## 2. 作废的（2026-12-21）

`from … select` 的语法、上下文关键字（`from in let where select orderby ascending descending group by into collect join on equals`）、
查询展开成循环、查询当值（生成器）、`collect` 收集器、`let`、`into` 续接、查询里 `?T` 比 `T` 的特殊规则——都去掉了；
内存里对应的写法见 syntax.md 第 14.1 节。

## 3. 视图（2026-12-24）

用户定：视图写成**交给 ORM 的 lambda**（以前是普通函数 `fn post_card(p: Post) PostCard { return .{ … }; }`：函数体照普通
代码查，实体上没有关系的字段，导航和嵌套的列表写不了；那种写法现在报错、提示改成视图）。

```
const post_card = query.view(App, Post, |p| => .{ .title = p.title, .author = p.user.name });
const author = query.view(App, User, |u| => .{ .name = u.name, .posts = u.posts.select(post_card) });

db.from(User).where(|u| => u.age > 18).select(author)                 // 整个 select 是它
db.from(Post).select(|p| => .{ .id = p.id, .card = post_card(p) })    // 当其中一项
```

| 哪一步 | 怎么做 | 在哪 |
|---|---|---|
| 声明 | 被调的函数带 `@SqlView`、最后一个实参是 lambda：把 `f(a…, lambda)` 当成 `f(a…, .{}).select(lambda).as_view()` 查——`f` 给出数据源，lambda 照 select 翻译（导航、关系上的聚合、嵌套的列表都认，报错和 LSP 就在声明处），`as_view()` 把行的类型落在视图的类型上 | `query_chain.bsl` 的 `view_to_query` |
| 顶层的声明 | 值不用算（视图只带着类型，是个空的结构体），类型要照查询查出来，而查询翻出来的代码里有 lambda：放进一个不生成的函数里查，查到的类型给这个常量 | `constants.bsl` 的 `view_global` |
| `select(视图)` | 当成 `select(\|u\| => 视图(u))`（u 是这条查询的范围变量，合成的参数没有长度：LSP、改名不看） | `query_chain.bsl` 的 `view_select` |
| `视图(行)` | 翻译 select 以前先展开：换成视图的 lambda 的体、参数换成那一行，体里的链再改写成嵌套的查询；`.{ … }` 里一层层的都展开。体里只认它的参数、字面量、自己模块里的函数和别的视图（它被原样贴进用到它的查询里，别的名字在那里不一定是同一个东西） | `query_select.bsl` 的 `expand_view` / `open_views`，`query_fns.bsl` 的 `view_lambda` / `subst` |

自己定的：
- **属性认函数、不认名字**（同 `@SqlFn`）：编译器不知道 `query.view` 这个名字，别的库可以有自己的视图函数。
- **视图是值不是类型**：行的类型从 lambda 推出来（`#TypeOf(post_card).Row`），不用另写一个结构体。
- **有嵌套列表的视图只能整个当 select**（或者当嵌套列表的 select）：列表是另一条 SQL，只能在 select 的最外层，这是嵌套投影原有的限制。
- 视图对着的实体和那一行对不上、`select(名字)` 的名字不是视图、视图里选自己（展开超过 64 次）都报错。

范围变量的号（同一天改的）：表和 `any` / `count` 的 lambda 参数从 0 起，嵌套投影的内层变量从 `nested_var_base`（1 << 16）起，
关系上固定的条件的变量从 `filter_var_base`（1 << 17）起——以前后两段是 4～7 和 32 起，表连到第五张就和嵌套投影撞上；
“一个 select 最多四个嵌套投影”也随之去掉。连几张表编译器不设限，数据源自己有上限的由它在编译期报。
- **选成有名字的结构体**（2026-12-28 自己定的）：`select(|g| => ShelfCount{ .shelf = g.key, … })`，类型上有叫 `Row` 的属性（basalt-query 的 `@query.Row`）才认——没标的结构体在行里是一列 JSON。
  `query_select.bsl` 的 `settle_rows` 在收 select 的时候把每一项排成字段声明的先后（ORM 按它一列列解码），少写的报错；后面照没写类型的 `.{ … }` 走（`row_items` / `row_with`）。
  视图里写的类型在视图自己的模块里查好，贴过去时名字换成写不出来的 `_#t0`（`carry_type`，`resolve_type` 认得）。

## 4. 查询值是借用的（2026-12-24，用户定）

查询值（链拼出来的那个值）只在写它的函数里有效：参数、连接进来的源、`in` 的子查询、子查询直接读的源都是指回那个函数的
指针和切片。返回出去、存到外面编译器报 S031（safety.md 第 2.1 节）。要复用：投影声明成视图，条件写成函数，或者当场
执行、返回结果。定这条的原因：数据源不用把这些东西按固定的个数拷进查询值——basalt-query 的查询值从 55 KB 降到几 KB，
连几张表、几个子查询都不设上限；而且带参数的查询值本来就不能返回（参数是栈上的切片），只是以前没有检查。

编译器这边跟着改的：连接的源按地址给（`run_join(树, &参数们, &.{ 连接的源… }, lambda)`、`group_join(&.{ … }, 键)`）；
`&.{ … }` 在没有要的类型的地方（泛型的参数 `joins: *const $J`）照字面量自己的类型放成栈上的临时值、取它的地址
（以前报“要知道指着什么”；元素得有类型）。

