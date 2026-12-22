# 查询：内存里的链和数据库的链

**用户 2026-12-21 定**：去掉 `from … select` 的查询写法（2026-12-20 定的 LINQ 方案作废），内存和数据库都写成链，照 easy-query-ts、
Java Stream、Kotlin Sequence、Rust Iterator、C# 的方法语法。写法和规则在 [syntax.md](syntax.md) 第 14 节；ORM 的设计、出口方法、
实体和关系在 [basalt-query](https://github.com/kenconnet666/basalt-query) 的 docs/design.md。

## 0. 仓库的边界（用户 2026-12-20 定，照旧）

| 部分 | 在哪 |
|---|---|
| 内存的链：`std.core.seq`（不分配的一节、要分配的一节、出口） | 本仓库（std） |
| 数据库的链：SQL 数据源上的子句方法由编译器拼成查询（`selfhost/front/sema/query_chain.bsl`），翻成节点树（`query_sql.bsl`）交给数据源的 `run_query` | 本仓库（编译器） |
| 数据源的协议：类型带 `Entity` 和 `run_query`（`param` / `rel` / `nav_of` / `grouped_by` / `nest` / `left` 这些翻译时调的方法）；节点树的约定在 basalt-query 的 query/sql/translate.bsl | 两边约好 |
| 实体和关系、翻译成 SQL、方言、驱动、会话、写入、拦截器、迁移 | basalt-query、basalt-sql-drive |

本仓库的测试用**假的数据源**（`tests/cases/run/query_sql_source.bsl`、`sema/query_sql_source.bsl`、`sema/query_chain.bsl`）验证口子：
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
