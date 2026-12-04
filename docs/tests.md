# 移植 easy-query-ts 的单元测试：分类和计划（2026-12-03）

用户定（2026-12-03）：把 easy-query-ts 的单元测试全部过一遍，分成**移植的、不适合的、这边新增的**三类；一边移植测试一边做新功能。
对照的是 easy-query-ts 的提交 817d60b（`C:\Users\lionheart\IdeaProjects\easy-query-ts`）。功能层面的对照见 [parity.md](parity.md)。

## 1. 结论

easy-query-ts 有 80 个测试文件，共 439 个 `it(…)`：其中 13 个是「没给连接串时跳过」的占位，真正的用例有 426 个。
另有 4 个只给 tsc 检查的 `*.check.ts`（45 个 `@ts-expect-error`），算在第 5 节。
不算在内的两个脚本：`apps/docs/test/site.mjs`（文档网站每页的示例在浏览器里跑一遍，basalt 没有文档网站）、
`tests/consumer/run.mjs`（发布的 npm 包装到仓库外的项目里编译、运行）——后者在这边对应「别的项目经 build.zig.zon 引用 basalt 包能编过」，
记在第 5 节。

| 类别 | 个数 | 说明 |
|---|---|---|
| 移植 | 303 | 照原用例的数据和断言写成 Zig 测试；原来在运行期报的错，basalt 能在编译期拦住的就写成报错用例 |
| 不适合 | 123 | 理由见第 4 节：别的方言 67、缓存 20、afterCommit 5、分库分表 7、Standard Schema 7、TS 特有 7、prepare 3、其他 7 |
| 这边新增 | 开始时单元 56 + 探针 75 + 报错用例 54，随每批增加 | basalt 自己的测试：补全探针、编译报错、两库 PREPARE、HTTP、强类型 JSON 等（第 5 节） |

要移植的 308 个按要用到的功能分成 8 批，外加一组「后做」。做到哪一批时发现用例要的功能属于后面的批，就把它挪过去（P1 挪出了 4 个；P3 挪出 1 个：oneOfMany「不能保存」跟聚合保存去 P4；P4 有 2 个改成不适合：SQLite 的参数个数上限；P6 有 3 个改成不适合：prepare）：

| 批 | 主题 | 用例 | 已移植 | 这一批要做的新功能 |
|---|---|---|---|---|
| P1 | 测试夹具 + 已有功能的用例 | 74 | 74 | 移植 fixture（实体、种子数据）；列类型的编解码（时间、小数、JSON、枚举、布尔的软删除）；LIKE 参数转义；写入的 `all()`；录语句的执行器。做的时候顺带加了：`merge(.{})`、select 里归成一组的对象、时间列（比较 / 区间 / max）、`in(切片)`、树的 `.self = true`、data_scope 某种语句给空、`db_defaults`、和可空值比较的编译报错 |
| P2 | 查询补全 | 42 | 42 | 根查询聚合、distinct / distinctOn、countDistinct、CASE、matches / ILIKE、NULL 安全相等、dateTrunc、joining、lag / lead / firstValue…、ROLLUP / CUBE、NOWAIT / SKIP LOCKED、firstOrThrow / single、explain、toTree、include、视图、原生 SQL 片段、函数库（字符串 / 数学 / 日期 / cast / greatest）、Pg.* 函数、whereKey(s) |
| P3 | 关系、连接、子查询、拦截器开关 | 41 | 41 | right / cross join、in(子查询) / 标量子查询、groupJoin、oneOfMany、关系选项（required、固定条件、空键跳过、关系上的开关）、复合外键、直达关系、任意条件的关系、按键填充、只在一个导航上关拦截器、默认关着的拦截器 |
| P4 | 写入 | 39 | 39 | INSERT … SELECT、update / delete 的 RETURNING、写入的 orderBy + limit、经多对一导航的写入、changes / withVersion、batch、按策略写列、expectRows、聚合保存 / 删除、带改之前整行的写入事件、只插入列、按参数上限拆 insert、unnest 批量插入、防误删 / maxRows |
| P5 | 列类型 | 44 | 44 | uuid（v7）、枚举校验、PG 数组、JSON 函数 / 编辑 / jsonSome、值对象、多态实体、计算属性、带品牌的主键、sqlConvert、加密列、小数运算、日期运算 |
| P6 | 运行时 | 25 | 25 | 流式读取、只读事务 / 只读 Db、取消和超时（含服务器端取消）、读写分离、预编译、`db.sql` 原生语句、onExecute / 可观测性、advisory lock / NOTIFY |
| P7 | 建表和工具 | 19 | 19 | 代码优先建表、对比同步、索引 / 注释 / 外键、生成列和索引种类、原生枚举、迁移、由库生成实体 |
| P8 | 其余 | 11 | 11 | filterBy、官方的 search 参数约定、深分页倒序、mapTables、按租户换 schema |
| 后做 | 通用派生表、CTE、union | 8 | 8 | 用户定（dsl.md 第 9 节）：按代码生成做。派生实体（`pub const derived`）、asTable、union_ / unionAll、with / withRecursive、join 子查询、条件穿透 |

## 2. 做法

- **放哪**（自己定的）：移植的测试放 `src/port/`，从 `src/tests.zig` 引入。`fixture.zig` 照 easy-query-ts 的 `packages/test/src/fixture.ts`（实体、关系、种子数据），
  `refs.zig` 是 refgen 按 fixture 生成的引用，其余一个文件对应原来的一组（`queries.zig` 对 suite.ts 的 queries、`keys.zig` 对 keys.test.ts …）。
  放在 `src` 下是因为模块根要是 `src` 才 import 得到 `orm/`；这样也直接用上现有的 `zig build test` / `test-sql`，不另加构建步骤。
- **对得上原用例**：每个 Zig 测试前一行注释写原位置和原名（`// suite.ts:104 reads rows with decoded values`），测试名写中文意思。
  数据、断言照原用例；原来是运行期报错、basalt 在编译期拦得住的，写进 `src/compile_errors.zig`（注释同样写原位置）。
- **实库跑**：原用例大多在 SQLite / 实库上执行再比结果，这边在 PG 17 上跑（`zig build test-sql` 带连接串，没有连接串时跳过）。
  fixture 第一次用时重建 `basalt_port` schema 和表；每个用例开头 `TRUNCATE … RESTART IDENTITY` 再写种子（同原版的「每个用例一个新库」，主键从 1 开始），
  只断言 SQL 文字的用例用假执行器，不连库。只做 PG（用户定），移植的用例不渲染 MySQL。
  连接池是整个测试进程共用的（自己定的：每个用例新建一个时 test-sql 的单元测试要 25 秒，共用以后 5 秒）。
  原版里只给一个用例用的拦截器，这边是 fixture 里同一组表的另一组实体（规则写在实体上是用户定的）；
  packages/test/test 下的文件自己定义的实体也放进 fixture（引用要由 refgen 生成）。
- **一边移植一边做功能**：一批里先移植已有功能的用例，跑不过的先查原因（basalt 的错就修，有意的不同在本文件第 6 节的表里写明）；
  再按用例做这一批的新功能，新的公开写法照惯例同时加补全探针和报错用例。一批做完：本文件的状态改 ✅、parity.md 对应的项改 ✅、提交推送。
- **公开写法**：照 parity.md 里已经写好的打算的写法做（都按能补全的规律设计过）。那里没定的，在这里定（自己定的，理由见下），
  做之前在 dsl.md 写一节；要是碰上大的取舍（像派生表那样有几种做法、影响很大），停下来出方案给用户挑。

### P1 里新定的写法（自己定的）

- **列类型自己声明编解码**：类型上写 `pub fn toSql(self) orm.Value` 和 `pub fn fromSql(v: orm.Value) !T`，再加一个 `pub const pg_type`（建表、参数类型用）。
  内置的几种也是这样写的，没有特殊路径：`orm.DateTime`（UTC 的微秒数，对 PG 的 `timestamptz`）、`orm.Date`（天数，对 `date`）、`orm.Decimal(p, s)`（`i128` 定点小数，对 `numeric(p, s)`，精确运算）。
  理由：parity.md 第 2 节就打算这样做；用户的类型（加密列、品牌主键）走同一条路。
- **JSON 列**：字段类型是结构体、切片（`[]const u8` 除外）或数组，而且这个类型没有自己的 `toSql`，就是 JSON 列（PG 的 `jsonb`），用 `typed.zig` 按类型严格编解码。
  不用 parity.md 原来打算的 `pub const json = .{.attrs}` 声明：类型本身已经说清楚了，少写一处；以后的值对象用 `pub const embedded` 声明来区分。
- **枚举列**：字段类型是 Zig 的 enum，存成文字（标签名）；读到不认识的值报 `error.InvalidEnum`。
- **布尔的软删除**：`pub const soft_delete = "deleted"` 指向 `bool` 列时，删除写 `true`，过滤写 `= false`；指向可空整数列时照旧写删除时间。
- **`all()`**：`delete(X).all()` / `update(X).set(…).all()` 明确要改整张表；没有条件、也没写 `all()` 仍是 `error.UnconditionalWrite`。

### P2 里新定的写法（自己定的）

- **IR 加一个 SQL 模板节点**（`orm.Expr.sql`：文字和参数交错，带「是不是聚合 / 窗口」的标记）。函数库、CASE、CAST、
  `STRING_AGG(… ORDER BY …)`、jsonb 的键运算都用它，不为每个函数加 IR。新加的函数按 PG 写（用户定只做 PG）。
- **函数是列上的方法，按列的类别挂**：文本 / 数字 / 时间 / 其他（时间是这批加的第四类，`temporal` 的列类型）。
  可选参数拆成两个方法（`substring` / `substringFrom`）或写全；位置从 0 起；cast 按目标类型分成 `castText` / `castFloat` /
  `castDecimal(p, s)`（结果的类别不同，写成一个按类型选的方法 ZLS 算不出来）。时刻按 UTC 取年月日、截断、格式化，不看连接的时区。
- **忽略大小写、否定是另一组方法**（`startsWithIgnoreCase`、`notStartsWith`、`matches` / `matchesIgnoreCase`），不加选项参数：
  已有的 `startsWith(v)` 不用改。
- **CASE** 是 `chain.caseWhen(.{ .{ 条件, 值 }, … }, 否则)`，没有 ELSE 写 null；结果的方法集固定（比较、排序、聚合），不按分支的类型选类别。
  CASE、COALESCE、NULLIF、GREATEST 里的值参数写明类型（`CAST($n AS bigint)`），PG 推不出时会当成 text。
- **带参数的分组键 / 排序键**：同一个表达式在 SELECT 里时按序号写 GROUP BY / ORDER BY（两处的参数是不同的 $n，PG 认不出相同）。
- **整个查询的聚合**是查询上的终结方法 `q.sum(db, arena, 列)`，带 limit / offset 是 error.AggregateWithLimit；
  带条件的聚合是聚合上的 `.filter(.{…})`（PG 的 FILTER）。
- **toTree** 的子节点字段要在结果类型里声明（`children: []const @This() = &.{}`）；顺带定了规则：结果类型里有默认值、
  映射没给、表里也没这列的字段取默认值。
- **视图**是「声明的结果类型 + 返回映射的函数」，include 是声明的结果类型：不做自动推出结果类型的写法（ZLS 补全不了）。
- **原生 SQL 片段** `chain.sql(T, "…{}…", .{…})` 也当「自己写的函数」；PG 专属的写法放在 `chain.pg` 下（现在是 jsonb 的键）。

### P3 里新定的写法（自己定的）

- **关系的种类都是 `orm.Relation`**，写在实体的 `relations` 里，不加新的声明方式：
  - 复合外键：from / to 写元组，`orm.many(Note, .{ .tenant_id, .id }, .{ .tenant_id, .member_id })`；
  - 任意条件：`orm.manyOn(Post, .{ refs.post_self.user_id.eq(refs.user_owner.id), … })` / `orm.oneOn(…)`。
    `xxx_self` 是目标表、`xxx_owner` 是声明关系的表（refgen 给每个实体都生成这两个引用），常量变成 SQL 字面量（同 data_scope）；
  - 直达关系：`orm.pathMany(Post, .{ .users, .posts })`，每经过一张中间表套一层 EXISTS（经几条路到同一行只算一次）；
    `orm.pathOne(Company, .{ .user, .company })` 生成的引用就是一段段的多对一路径，和手写的导航共用 JOIN。
    叫 `pathMany` 不叫原版的 `path`：orm.zig 里叫 path 的参数很多，Zig 不许参数和声明同名；
  - 对多里取一条：`orm.oneOfMany(Post, .posts, .{ .order = .{…}, .where = .{…} })`，规划成带 ROW_NUMBER() 的派生表 LEFT JOIN，
    排序相同时按主键定下一条；
  - 选项：`.with(.{ .where = .{…}, .required = true, .without = .{.soft_delete} })`（required 是 INNER JOIN、导航的列不可空）。
  定义写错（列、导航名、直达关系的终点和种类、复合键的列数、多对多缺主键）都是编译错误。
- **第二条查询的父键**：普通的关系是 from 列；任意条件 / 直达关系 JOIN 声明关系的表，按它的主键取；复合键用
  `(a, b) IN (SELECT * FROM UNNEST(CAST($1 AS t1[]), …))`。父键是 NULL、空串、全空白的不去查，字符串的键按内容比。
- **可空的嵌套对象看目标表的主键**（以前看外键）：外键有值、但目标被软删除或被关系条件滤掉时，对象是 null。
- **第 i 条**：原版 `u.posts.orderBy(…).at(i).title` 写成列上的 `up.title.nth(u.posts().orderBy(…), i)`，是标量子查询（LIMIT 1 OFFSET i）。
  试过导航上的 `at(i, 列)`：结果的类别取决于 anytype 参数，ZLS 推不出（实测补全不对）；「at(i) 之后再点列」要生成镜像的引用类型，也补全不出。
- **groupJoin** 之后是 `count()` / `countWhere(.{…})`（FILTER）/ `countDistinct` / `sum` / `avg` / `max` / `min` / `joining`（顺序是导航上的 orderBy）；
  同一个导航、同样的 where（IR 结构相等）的聚合合成一个分组 join；只能挂在查询自己的表上，写在关联子查询里是编译错误。
- **子查询**：只选一列的查询本身就是操作数，`u.id.in(q)`、`p.amount.gt(avg_q)`、select 里的一列都行。另一个规划器从 t0 起规划它，
  不关联外层；它的过滤条件开关和外层的合起来。分过页的查询（`limit()` / `offset()` 的返回类型记下了）才写 LIMIT / OFFSET。
- **right / cross join**：right join 之前的表都可能是 NULL（编译期检查字段可空），根表的过滤条件移进第一个 right join 的 ON；
  cross join 没有 ON，它的过滤条件在 WHERE。
- **整行**：结果类型的字段是实体、映射给表的引用（`.post = jp`），列名 `post__列`；可空时看主键是不是 NULL。原版没写 select 时
  按实体名分组，这边的结果类型都是声明的。
- **过滤条件的开关**：`withoutAll()`（租户受保护，要关得单独 `without(.tenant)`）、`use(.x)`（另一层关了也开、默认关着的也加，
  `orm.Filters.forced`）、执行器上的 `db.use(.x)`、导航上的 `.without(.x)`、join 上的 `.joinWithout(.x)`；
  data_scope 写 `.opt_in = true` 是默认关着（原版 `enabled: false` 的拦截器）。
- **按键填充**：`q.fillMany(q 里的键, 主查询里的值)` / `fillOne`，字段声明成 `[]const q 的行` / `?q 的行`；q 里的 toList 照常，
  q 带 limit 是编译错误。查询不绑定库，原版「查询来自另一个库」不适用。
- **inCsv**：`列.inCsv(文本列或值)`（PG 的 `CAST(列 AS TEXT) = ANY(STRING_TO_ARRAY(串, ','))`），任意条件的关系里用。

### P4 里新定的写法（自己定的）

- **聚合保存**：`chain.save(User, 值, include).execute(db, arena)` 返回读回的根行，`chain.remove(Post, 主键, include)` 返回删没删到。
  值是匿名结构体（只写给了的字段；对多的子项是元组或切片，对一是一个值或 null），带主键的是更新、不带的是插入；
  include 是结构体字面量，每项可选 `.include`（下一层）、`.removed = .delete / .unlink / .keep`、`.key = .title`（业务键）。
  移除的子项没说怎么办时：外键可空就置空，否则 `error.RemovedChildrenNeedPolicy`（不替调用方删）；多对多默认只删中间表的行。
  值里的导航没列进 include、任意条件 / 直达 / oneOfMany 的关系、`.unlink` 用在不可空的外键上，都是编译错误。
  整个保存在一个事务里（在事务里调用时是保存点）；每条语句都在编译期规划好，参数按位置拼。
- **写入的样子**由规划器按用到的东西选：set / 条件里有多对一导航时按主键自连接（update 是 `UPDATE t AS t0_w … FROM t t0 LEFT JOIN …`，
  delete 是 `DELETE … WHERE EXISTS (SELECT 1 FROM t t0 …)`），去掉了原来「写入里不许多对一导航」的编译错误；
  `orderBy(…).limit(n)` 是分批（`WHERE 主键 IN (SELECT 主键 … ORDER BY … LIMIT n)`）。带导航的写入不能 returning，分批时 set 里不能有导航。
- **批量写入走 UNNEST**：多行 insert 达到 100 行（`chain.bulk_rows`）、`entities(rows).batch()` 都是一条语句，每列一个文字数组参数，
  库里 `CAST(u.列 AS 列的类型)`（时刻写 ISO 文字，NULL 元素照传）；PG 上因此没有参数个数的上限，原版按 SQLite 上限分块的两个用例不适合。
  元数据的列上记下了 PG 的类型（`Field.pg_type`）。
- **按值挑列的写入在运行期规划**：`columns(.not_null / .null)`（insert、entity、entities）、`changes(before, after)` 写哪几列要看值，
  用同一个规划器在运行期规划；参数仍按编译期的 Src 取，规则和上下文的值按名字在运行期找。多行时按写的列分组，一组一条。
  `changes` 按列的编码比较（时刻比微秒、JSON 比内容、小数比数值），没有变化时不发语句（render 是 `error.NothingChanged`），改主键是 `error.KeyChanged`。
- **returning(T)**：insert / update / delete 都能接，T 的字段是列名（整行写实体本身），结果按列类型解码。
- **INSERT … SELECT**：`insert(E).fromQuery(q)`，列是 q 的结果类型的字段（目标表没有的是编译错误），不加规则填的列。
- **upsert 的条件**：`merge(…).onlyIf(.{u.age.lt(chain.excluded(u.age))})`，根表的列是现有的行，`chain.excluded(列)` 是要插入的值；
  有条件时 insert 写成 `INSERT INTO t AS t0 …`。
- **版本**：`ignoreVersion()`（不换也不比）、表达式更新的 `withVersion(v)`（条件带版本，改到 0 行是 VersionConflict）、
  自定义版本规则 `pub const optimistic_lock = .{ .field = .rev, .initial = f, .next = g }`（两个实体上的函数）；delete 也能 withVersion。
- **列的规则**：`pub const insert_only = .{.created_by}`（set 里写是编译错误，整行更新不写）、`pub const on_delete = .{ .deleted_by = orm.ctx(.user) }`
  （软删除时一并写）、规则的值可以是库里算的 `orm.raw("…")`。
- **护栏写在执行器上下文的类型上**（和 onWrite 钩子一处）：`pub const hard_delete = .forbid;`（没有软删除的实体要写 `hardDelete()`，否则编译错误）、
  `pub const max_rows = n;`（没写 limit 的 toList 只取 n + 1 行，超了是 `error.TooManyRows`）、`pub const audit_before = true;`
  （改 / 删之前按同样的条件读出整行放进事件，`ev.beforeRows(E)` 解码）。写入事件另带 `set`（写了哪些列，含规则填的）。
- **expectRows(n, err)**：改 / 删到的行数不是 n 时 execute 返回 err（错误值作参数，在事务里由调用方回滚）。

### P6 里新定的写法（自己定的）

- **运行时的能力都是执行器的包装**（只依赖执行器接口，能叠着包，`with(ctx)` 写在最外层）：`orm.observe(&db, io, &hook)`、
  `orm.readOnly(&db)`、`orm.replicated(&primary, replicas, &counter)` 在 `src/orm/exec.zig`；PG 专属的 `db.withTimeout(ms)` / `withCancel(&token)`、
  `beginOpts(.{ .read_only, .isolation })`、`advisoryLock` / `notify` / `listen` 在 postgres.zig。没有 Promise，取消是令牌：别的线程 `token.cancel()`，
  正在跑的语句用 pg_cancel_backend 在服务器上停（pg.zig 不留 BackendKeyData）；超时是 statement_timeout。
- **只读**在类型上：只读的执行器声明 `read_only`，写法的 execute、save、forUpdate 在编译期拒绝；绕过写法的是 error.ReadOnly。
- **流式读**是服务器端游标，迭代器自己管一块每批清空的内存；钩子里是每批 FETCH 的行数。
- **原生 SQL** 是 `chain.native(fmt, args)`（`{}` 是参数，`chain.ident` 是标识符，切片展开），结果按列的顺序解码。
- PG 解码认不得的类型（自己建的枚举、citext、void）按文字读，interval 写成 PG 的文字。
- **prepare** 不做（3 个用例改成不适合）：查询在编译期规划好，渲染只是拼模板，没有要省的。

### P7 里新定的写法（自己定的）

- **DDL 都在 `src/orm/ddl.zig`**（原来 sql.zig 里实验用的 createTable 搬过来，改成 `CREATE TABLE IF NOT EXISTS`）。建表的声明写在实体上：
  `comment` / `comments`、`lengths`（varchar(n)）、`unique`、`indexes`、`foreign_keys`（按多对一关系）、`db_defaults`、`db_generated`（写它是编译错误）、
  `renamed_from`；枚举类型里写 `pg_type` 是原生枚举。语句的名字不加引号（和规划器一致）。
- **同步**按 pg_catalog 读当前 schema（`introspect`）再比：只自动做不丢数据的（建表、加列、改列名、加索引 / 外键 / 枚举值、改注释），
  类型、可空变了、库里多的列和枚举值只列在 differences 里。
- **迁移**是代码里的一组 `orm.ddl.migration(id, .{ .up = &.{SQL} })` / `.run = 函数`：按 id 排序、每个一个事务、
  历史表 basalt_migrations 记 SHA-256；`migrationSource` 把同步计划写成这样的 Zig 文件。
- **由库生成实体**是 `entitySource`（Zig 源码；表名去掉 t_ 前缀转成 PascalCase，外键生成两边的导航）。命令行入口没做。
- 顺带修了（P7）：多行 insert 时 on_insert 的函数规则每行算一次（以前每条语句一次，uuid 主键会重），有这种规则时不走 UNNEST 批量写入。

### P8 里新定的写法（自己定的）

- **按表单筛选**：`q.filterBy(form, spec)`，spec 里同名列写比较方式的枚举字面量（`.title = .starts_with`），别的写 `chain.by(op, 列或列的元组)`；
  每项是一个可空的条件（没填的不加），类型在编译期算好，和手写的 where 一样规划。
- **search 参数**解析成已有的列表请求（条件树、排序、分页），筛选、白名单、规划都走 table()，不另做一套。
- **换表名 / schema** 是执行器的包装：模板在编译期就定了表名，运行期在发出去的语句里整词替换（前面是 `.` 的不换）；
  替换表是编译期的 `(实体, 新名字)`，inSchema 要列出实体（没有「全部表」的清单）。
- **深分页**的门槛是执行器上下文类型上的 `reverse_page_after`（和 max_rows 一处），倒过来的查询是另一个编译期的计划。
- 顺带：按值传的执行器包装（不是事务的）可以再包一层（`orm.mapTables(orm.observe(&db, io, &hook), …)`）。

### 后做那组里定的写法（用户定了做法：行类型声明在实体模块里、由 refgen 生成引用；具体写法是自己定的）

- **派生实体**：实体模块里带 `pub const derived = "名字";` 的结构体，列名就是字段名，名字是当 CTE 时的名字。refgen 给它生成列的引用和 `as` / `of`，
  外层的条件、排序、select 和普通实体一样写、都能补全。它不能声明 table / relations / 过滤条件 / 自动填列，给它建表是编译错误。
- **派生表**：`q.select(TopPost, …).asTable()` 返回以它为根表的查询（`FROM (q) t0`）。外层根表上的条件能换成子查询里的表达式时推进去；
  子查询有窗口 / 聚合 / 分组 / 分页 / DISTINCT / UNION 时一条都不推，可选条件、用到别的表的条件留在外层。
- **UNION**：`a.union_(b)` / `a.unionAll(b)`（union 是关键字），两边选同一个结果类型，列按它的字段对齐；「列不一样」「成员带排序」
  原版是运行期报错，这边是编译错误。接着并的展平成一串。
- **CTE 写在查询上**：`.with(q)` / `.withRecursive(q, step)`，不在执行器上（原版 `db.with('big', q)`）：查询不绑定库，
  哪条语句带哪些 CTE 在类型里。q 自己的 with 提到外面、排在前面、同名的只留一个；读没给出来源的派生实体、CTE 读后面的 CTE 都是编译错误。
  和 descendantsOf 的 t_tree 合在一个 WITH 里。
- **join 子查询**：`.leftJoin(s.of(q), .{…})`，s 是派生实体带别名的引用。原版没写 select 时子查询的行放在 derived 键下，这边是声明的结果类型里的整行字段。
- 子查询里不能有可选条件（`?条件`）和 sortBy（和 in(子查询) 一样，模板在编译期定形）。

### P5 里新定的写法（自己定的）


- **新的列类型**都走「类型自己声明编解码」：`orm.LocalDateTime`（PG `timestamp`，墙上的时间，日期函数不换算时区）、`orm.Time`（`time`）、
  `orm.Bytes`（`bytea`）、`orm.Uuid`（`uuid`，条件里可以和文字比，`Uuid.v7(io)` 按时间有序、同一毫秒里也严格递增）。
  时刻只有 UTC：不做带时区名的 ZonedDateTime（要时区库；展示时换算是应用的事），表格请求里只写了日期的区间按 UTC 的整天算。
- **数组列**是包一层的 `orm.Array(T)`（字段 `items`）：写入是 PG 的数组字面量（文字参数，库里按列的类型解析），读出按驱动给的二进制数组解码；
  元素是任意列类型，可以可空。不直接用切片：切片已经是 JSON 列。生成的引用上是数组列（`has` / `hasAll` / `hasAny` / `arrayLength`）。
- **JSON 路径**是编译期的元组 `.{ .items, 0, .name }`，按列的 Zig 类型检查（没有的字段、对象上写下标、终点类型不对都是编译错误），
  `json(路径)` 的结果解码成路径上的 Zig 类型。路径里的字段名补全不出来（和原版的字符串路径一样），方法本身能补全。
  改一部分的 `jsonSet` / `jsonAppend` / `jsonRemove` / `jsonMerge` 结果还是这一列，能接着改；`jsonSome(路径, .{条件})` 里元素的字段写
  `chain.elemText(.sku)` / `elemNum` / `elemBool`，展开时的类型来自元素的 Zig 类型。JSON 列的类型可以声明 `pub fn validate(self) !void`，写入、读出都查。
- **加密列**是列类型 `orm.Encrypted(.{ .key = "phone", .searchable = true })`，密钥在运行期登记（`orm.crypto.setKey(名字, .{ .alg, .key, .iv })`，
  长度不对直接报错）。AES-CBC 用标准库（只有 128 / 256，AES-192 不支持），SM4 按国标自己写（标准里的例子对过），密文和 OpenSSL 一致；
  可分段的分段、权重同原版 / Java 版。条件里的值由列类型的 `encodeOperand` 编码（自己写的加密类型也一样）：只能比相等、用元组的 in，
  可分段的还能 `contains` / `startsWith` / `endsWith`（生成的引用是文本列）；`like`（原样的模式加密不了）、比大小、`in(切片)` 是编译错误。
- **sqlConvert** 是实体上的 `pub const sql_convert = .{ .phone = .{ .read = "…{}…", .write = "…{}…" } }`（受信任的 SQL 模板）：
  规划器在读列的地方（条件、排序、选出、整行）套 read，写入的值套 write；upsert 的 EXCLUDED 是存的形式，不套；
  RETURNING 套 read（PG 写得了表达式，原版在这里报错）。
- **pg 专属**：`chain.pg.jsonb(x)` 加 `contains` / `pathExists` / `pathMatch`，`chain.pg.array(任意数组表达式)` 的 `hasAll(.{…})` / `hasAny` / `length`，
  `chain.pg.fulltext(列)` 的 `matches(q)` / `rank(q)`（`simple` 配置）。
- typed.zig 写 JSON 时，指向 u8 数组的指针（字符串字面量）写成字符串：JSON 的部分修改里常写 `.theme = "dark"`。
- **值对象**：实体上的结构体字段加 `pub const embedded = .{ .address = .{} }`（结构体里可以再声明 embedded、column_names；
  `.prefix` 换掉默认的「外层前缀 + 字段名 + _」）。元数据和生成的引用里展开成 `address__city`（列名 `address_city`），
  引用上是嵌套的结构体 `s.address.geo.lat`；结果照嵌套对象的规则拼回结构体（整行、导航到的整行、`.where = s.address` 都是）。
  写入时值对象可以只给几项（再嵌一层也行），给 null 是它的每一列写 NULL（都要可空）；表格请求、sortBy 的键是 `address.city`
  （顺带：嵌套对象的列也能按 `company.name` 筛选排序）。主键不许放进值对象。
- **多态实体**：表还是普通的结构体（共有的列、判别列、各子类型的列），按判别列收窄的行是自己写的 `union(判别列的枚举)`，
  `pub const variants = orm.variants(.kind, PaymentRow)`。不用 `@Union` 从声明里造联合：自己写的类型 ZLS 补全得出。
  `toVariants` 读成联合，`variant(.card)` 加条件、结果是这种子类型的行（要的列是 NULL 时 error.InvalidVariant），
  插入用 `orm.fromVariant(E, 行)` 得到整行；子类型和表的列对不上、不是每种都有的列不可空，都是编译错误。
- **带品牌的键**：非穷尽的枚举 `const CustomerId = enum(i64) { _ };` 当列类型，库里存整数；关系两端有一边带品牌时类型要一样
  （brand.check.ts 的负例写在 compile_errors.zig，正例在库上跑一遍）。
- **计算属性的返回类型**写成 ZLS 算得出的样子：对多导航的 count 写 `chain.CountOf(@TypeOf(u.posts()))`（`@TypeOf(u.posts().count())` 补全不出）。
- **计算属性**：实体上 `pub const computed = struct { pub fn label(u: anytype) @TypeOf(表达式) { return 表达式; } }`，
  refgen 在引用上生成同名的方法（`u.label()`），结果的类别和类型来自表达式；名字和列、导航重名是编译错误。## 3. 状态

| 标记 | 意思 |
|---|---|
| ✅ | 已移植、跑通（「basalt」列写 Zig 测试所在的文件） |
| 📐 | 待移植，归在哪一批见「归类」列 |
| ➖ | 不适合，理由见第 4 节 |
| — | 占位，不是用例 |

## 4. 不适合的（123 个）

| 理由 | 个数 | 哪些 |
|---|---|---|
| 别的方言：只做 PG（用户定） | 67 | ClickHouse、达梦、Db2、HANA、SQL Server、MySQL / MariaDB / Doris、Oracle、openGauss / 金仓、TDengine、D1，分析型库的套件（analytic.ts）；「在没有这个能力的方言上报不支持」的用例。MySQL 方言已有的代码和测试照旧留着 |
| 二级缓存不做（parity.md 第 14 节） | 20 | cache、cache-deployments、redis-cache |
| 分库分表不做（parity.md 第 14 节） | 7 | sharding、shards、suite.ts 的 table sharding |
| Standard Schema 校验器不做（parity.md 第 2 节：Zig 没有这个生态，表单校验放在 HTTP 层） | 7 | validators、json-schema 里手写 / 异步 Standard Schema 的两个、多态实体的校验器。JSON 列按类型解码、报错带路径的那几个照样移植（P5） |
| afterCommit 不做（用户定，dsl.md 第 6 节） | 5 | transaction-hooks 的 4 个、suite.ts 的 afterCommit |
| Zig 里实体就是类型，没有 schema 对象 | 4 | compose（合并 / 挂载 schema）、adhoc 的「不在 schema 里的实体」：这边本来就不登记 |
| 表提示、跨库链接 | 2 | PG 没有表提示；跨库链接 easy-query-ts 自己也不对 PG 做 |
| prepare | 3 | prepare.test.ts：查询在编译期规划好，渲染只是拼模板，没有要省的（参数按列编码、缺参数编译报错的断言别的用例已经覆盖） |
| SQL 快照命令 | 2 | 这边直接在测试里断言 SQL，`test-sql` 拿到库里 PREPARE（parity.md 第 13 节） |
| SQLite 的参数个数上限 | 2 | 大的 insert 分块、超长的 in 列表报错：PG 上多行 insert 达到 100 行是一条 UNNEST，`in(切片)` 是一个数组参数，都不受参数个数限制 |
| 其他 | 4 | requestContext（没有 AsyncLocalStorage，上下文显式传 `db.with(ctx)`）；「没有 RETURNING 的库报不支持」（PG 有）；SQLite 的 lock()（这边是 forUpdate）；unsigned 只能用在数值列（Zig 的整数类型自带有无符号，PG 没有 UNSIGNED） |

## 5. 这边新增的

easy-query-ts 没有、basalt 自己要的测试：

| 类 | 现在 | 随移植增加的 |
|---|---|---|
| 补全探针（`src/completion.zig`） | 148 | 每个新的公开写法一条（用户定优先补全） |
| 编译报错（`src/compile_errors.zig`） | 98（其中 29 个是移植的） | 原来运行期报的错、这边编译期拦住的；对应 `types.check.ts`（29 个负例）、`brand.check.ts`（4 个，P5）的负例也写在这里。`capabilities.check.ts`（方言能力，12 个）只留「不在事务里 forUpdate」这类 PG 上有意义的，其余不适合 |
| 两库 PREPARE（`zig build test-sql`） | PG 80 / MySQL 68 句 | 移植的用例在 PG 上真的执行，不再另记 |
| 编译期和运行期规划一致 | 1 | 动态查询用到的新写法各加一句 |
| HTTP、强类型 JSON、动态查询的解析 | 3 + 10 + 2 | — |
| PG 驱动（SQLSTATE 分类、行数） | 2 | 新列类型的编解码（时间、numeric、jsonb、date …） |
| 列类型（`src/orm/types.zig`）、列加密（`src/orm/crypto.zig`） | 2 + 1（SM4 标准里的例子） | 时刻 / 日期的文字和数字互转、定点小数、JSON 列、枚举列 |
| 编译时间压力（`gen_stress_*`） | 有 | 对应 `stress.check.ts` |
| 当依赖用的包 | 没有 | 对应 easy-query-ts 的 `tests/consumer/run.mjs`：一个仓库外的小项目经 build.zig.zon 引用 basalt，编译、跑一遍（做成给 zig-world 用的包时加） |

## 6. 逐条清单

「位置」是 easy-query-ts 的 `packages/` 下的文件和行号。

### test/src/suite.ts

| 行 | 组 | 原用例 | 归类 | 状态 | basalt |
|---|---|---|---|---|---|
| 104 | queries | reads rows with decoded values | P1 | ✅ | queries.zig |
| 123 | queries | escapes LIKE wildcards in the searched text | P1 | ✅ | queries.zig |
| 140 | queries | filters through navigations and implicit subqueries | P1 | ✅ | queries.zig |
| 158 | queries | selects nullable navigations, aggregates and nested objects | P1 | ✅ | queries.zig |
| 180 | queries | assembles object trees with toList, nested two levels | P1 | ✅ | queries.zig |
| 215 | queries | includes navigations on whole rows | P2 | ✅ | queries.zig（声明的结果类型） |
| 232 | queries | groups with conditional aggregates and having | P2 | ✅ | queries.zig |
| 263 | queries | pages with a total count | P1 | ✅ | queries.zig |
| 273 | queries | reuses builders without leaking state | P1 | ✅ | queries.zig |
| 282 | queries | explains a query where the dialect can | P2 | ✅ | queries.zig |
| 301 | queries | likes ignoring case and matches regular expressions | P2 | ✅ | queries.zig |
| 335 | queries | combines and / or / not helpers | P1 | ✅ | queries.zig |
| 344 | queries | uses dialect functions | P2 | ✅ | queries.zig |
| 359 | queries | rejects outer navigations inside toList filters | P1 | ✅ | compile_errors.zig |
| 370 | queries | runs subqueries through deep navigation | P1 | ✅ | queries.zig |
| 389 | writes | updates with expressions and conditions | P1 | ✅ | writes.zig |
| 405 | writes | updates and deletes through many-navigation subqueries | P1 | ✅ | writes.zig |
| 425 | writes | updates a whole row by primary key | P1 | ✅ | writes.zig |
| 447 | writes | updates and deletes in batches with orderBy().limit(n) | P4 | ✅ | writes.zig |
| 485 | writes | deletes everything only with all() | P1 | ✅ | writes.zig |
| 490 | writes | commits and rolls back transactions | P1 | ✅ | writes.zig |
| 521 | writes | serializes concurrent transactions that lock the same row | P1 | ✅ | writes.zig |
| 549 | writes | lock() serializes read-modify-write on the same row and reports whether it exists | P1 | ✅ | writes.zig |
| 567 | writes | afterCommit runs after commit only; afterRollback after rollback only | 不适合：afterCommit | ➖ |  |
| 591 | writes | expectRows throws its error and rolls back when the update hits another number of rows | P4 | ✅ | writes.zig（错误值是 expectRows 的第二个参数） |
| 623 | upsert and interceptors | merges only when the condition on the current and incoming rows holds | P4 | ✅ | interceptors.zig（onlyIf + chain.excluded） |
| 649 | upsert and interceptors | upserts by merging, defaulting the merged columns, and ignoring | P1 | ✅ | interceptors.zig |
| 677 | upsert and interceptors | applies filters to the root, joins, subqueries, toList and writes | P1 | ✅ | interceptors.zig |
| 718 | upsert and interceptors | fills values before insert and update | P1 | ✅ | interceptors.zig |
| 762 | windows and per-parent limits | computes row numbers, running totals, lag and global counts | P2 | ✅ | interceptors.zig |
| 792 | windows and per-parent limits | takes the first row and the top n per parent | P1 | ✅ | interceptors.zig |
| 821 | JSON edits | sets, removes, merges and appends inside a JSON column in one UPDATE | P5 | ✅ | json.zig |
| 869 | JSON edits | filters by the elements of a JSON array with jsonSome | P5 | ✅ | json.zig |
| 936 | functions and CASE | runs string functions | P2 | ✅ | functions.zig |
| 965 | functions and CASE | runs math functions | P2 | ✅ | functions.zig |
| 990 | functions and CASE | adds days and months and diffs dates | P2 | ✅ | functions.zig |
| 1015 | functions and CASE | casts and nullIfs | P2 | ✅ | functions.zig |
| 1035 | functions and CASE | builds CASE WHEN with literal and expression branches | P2 | ✅ | functions.zig |
| 1055 | functions and CASE | uses CASE inside conditions and aggregates | P2 | ✅ | functions.zig |
| 1084 | extension column types | round-trips decimal.js, 64-bit integers and every @internationalized/date type | P5 | ✅ | column_types.zig（时刻只有 UTC，没有时区名） |
| 1105 | extension column types | compares and filters with the extension types | P5 | ✅ | column_types.zig |
| 1161 | extension column types | does exact arithmetic and aggregates on Decimal and bigint | P5 | ✅ | column_types.zig |
| 1206 | extension column types | adds days and diffs dates on @internationalized/date columns | P5 | ✅ | column_types.zig |
| 1240 | many-to-many and composite relations | relations on any condition: manyOn / oneOn (official navigate/dotcolumn, many2many2) | P3 | ✅ | relations.zig（原版 select 里的 any() 改成 where 里断言） |
| 1266 | many-to-many and composite relations | path relations: a de-duplicated bridge over several navigations | P3 | ✅ | relations.zig |
| 1302 | many-to-many and composite relations | filters and counts through the junction table | P1 | ✅ | relations.zig |
| 1329 | many-to-many and composite relations | builds object trees through the junction table, with per-parent limits | P1 | ✅ | relations.zig |
| 1347 | many-to-many and composite relations | works from the other side too | P1 | ✅ | relations.zig |
| 1364 | many-to-many and composite relations | matches composite foreign keys on every column | P3 | ✅ | relations.zig |
| 1434 | save, returnEntity, batch updates and write hooks | saves a new parent together with its children | P4 | ✅ | saves.zig |
| 1460 | save, returnEntity, batch updates and write hooks | updates only the given columns of an existing parent and deletes removed children | P4 | ✅ | saves.zig |
| 1500 | save, returnEntity, batch updates and write hooks | refuses to guess what to do with removed children and unknown navigations | P4 | ✅ | saves.zig（另两条是报错用例） |
| 1519 | save, returnEntity, batch updates and write hooks | matches children by a business key and keeps the rest | P4 | ✅ | saves.zig |
| 1548 | save, returnEntity, batch updates and write hooks | saves a many-to-one target first and nested children after the parent | P4 | ✅ | saves.zig |
| 1587 | save, returnEntity, batch updates and write hooks | unlinks removed children whose foreign key is nullable | P4 | ✅ | saves.zig |
| 1603 | save, returnEntity, batch updates and write hooks | rolls the whole save back when a child fails | P4 | ✅ | saves.zig |
| 1622 | save, returnEntity, batch updates and write hooks | removes a row with the children it owns | P4 | ✅ | saves.zig |
| 1630 | save, returnEntity, batch updates and write hooks | links many-to-many targets by key and saves the new ones | P4 | ✅ | saves.zig |
| 1666 | save, returnEntity, batch updates and write hooks | returns the whole inserted row | P1 | ✅ | saves.zig |
| 1675 | save, returnEntity, batch updates and write hooks | returns database defaults and client defaults of an inserted row | P1 | ✅ | saves.zig |
| 1692 | save, returnEntity, batch updates and write hooks | updates a batch of entities by primary key | P1 | ✅ | saves.zig |
| 1716 | save, returnEntity, batch updates and write hooks | merges a batch of entity updates into one statement per written column set | P4 | ✅ | saves.zig（一条 UPDATE … FROM UNNEST） |
| 1746 | save, returnEntity, batch updates and write hooks | writes only the columns the strategy picks | P4 | ✅ | saves.zig |
| 1763 | save, returnEntity, batch updates and write hooks | updates and deletes through many-to-one navigations | P4 | ✅ | saves.zig（returning 的那条是报错用例） |
| 1809 | save, returnEntity, batch updates and write hooks | hands the rows before an update to interceptors that ask for them | P4 | ✅ | saves.zig（上下文类型上 audit_before = true） |
| 1837 | save, returnEntity, batch updates and write hooks | notifies afterWrite interceptors after every write | P1 | ✅ | saves.zig |
| 1895 | code-first DDL | creates a table from the entity definition and round-trips every column type | P7 | ✅ | ddl.zig |
| 1947 | generated columns and index kinds | computes generated columns in the database, refuses to write them, and builds expression / partial indexes where supported | P7 | ✅ | ddl.zig、compile_errors.zig |
| 1991 | generated columns and index kinds | stores uuids and enums in the native types, finds and filters by them, and syncs to an empty plan | P7 | ✅ | ddl.zig |
| 2085 | code-first sync | creates tables with comments, indexes and foreign keys, then finds nothing left to do | P7 | ✅ | ddl.zig（生成的实体没法在测试里再编译一遍） |
| 2141 | code-first sync | renames, adds and indexes columns of an existing table and lists what it will not change | P7 | ✅ | ddl.zig |
| 2211 | table sharding | routes inserts by the sharding key and prunes the tables a query reads | 不适合：分库分表 | ➖ |  |
| 2256 | table sharding | prunes month tables by range and updates or deletes table by table | 不适合：分库分表 | ➖ |  |
| 2317 | dialect parity (null-safe equality, dateTrunc, row locks, rollup, table mapping) | compares null-safely | P2 | ✅ | dialect.zig |
| 2334 | dialect parity (null-safe equality, dateTrunc, row locks, rollup, table mapping) | truncates dates to a unit | P2 | ✅ | dialect.zig |
| 2374 | dialect parity (null-safe equality, dateTrunc, row locks, rollup, table mapping) | locks rows with NOWAIT and SKIP LOCKED | P2 | ✅ | dialect.zig |
| 2417 | dialect parity (null-safe equality, dateTrunc, row locks, rollup, table mapping) | rolls up subtotals and a grand total | P2 | ✅ | dialect.zig |
| 2440 | dialect parity (null-safe equality, dateTrunc, row locks, rollup, table mapping) | cubes every combination of the keys | P2 | ✅ | dialect.zig |
| 2453 | dialect parity (null-safe equality, dateTrunc, row locks, rollup, table mapping) | inserts from a query without the data leaving the database | P4 | ✅ | dialect.zig（副本表是 fixture 的 PostCopy） |
| 2506 | dialect parity (null-safe equality, dateTrunc, row locks, rollup, table mapping) | returns columns of inserted, updated and deleted rows | P4 | ✅ | dialect.zig（returning(结果类型)） |
| 2546 | dialect parity (null-safe equality, dateTrunc, row locks, rollup, table mapping) | reports returning as unsupported where the database has none | 不适合：PG 有 RETURNING | ➖ |  |
| 2563 | dialect parity (null-safe equality, dateTrunc, row locks, rollup, table mapping) | replaces tables for a whole query tree with mapTables | P8 | ✅ | table_mapping.zig |
| 2612 | streaming, cancellation and transactions | streams rows in batches without loading everything first | P6 | ✅ | runtime.zig |
| 2653 | streaming, cancellation and transactions | streams inside a transaction and reports the streamed rows to onExecute | P6 | ✅ | runtime.zig（钩子里是每批 FETCH 的行数） |
| 2670 | streaming, cancellation and transactions | rolls back only the savepoint when a nested transaction fails | P1 | ✅ | transactions.zig |
| 2722 | streaming, cancellation and transactions | begins a transaction manually and rolls back unless committed | P1 | ✅ | transactions.zig |
| 2751 | streaming, cancellation and transactions | rejects writes in a read-only transaction | P6 | ✅ | runtime.zig |
| 2772 | streaming, cancellation and transactions | stops waiting when the signal is aborted | P6 | ✅ | runtime.zig（取消令牌代替 AbortSignal） |
| 2794 | views | reuses and nests projections | P2 | ✅ | views.zig |
| 2828 | column rules | turns delete into an update and hides soft-deleted rows | P1 | ✅ | column_rules.zig |
| 2884 | column rules | fills client defaults on insert and update-time values on update | P1 | ✅ | column_rules.zig |
| 2933 | column rules | validates enum values on write and read | P5 | ✅ | column_rules.zig（Zig 的枚举写不进不认识的值，只留读出的检查） |
| 2954 | column rules | guards updates by version and bumps it on every update | P1 | ✅ | column_rules.zig |
| 2983 | column rules | merges versioned updates and still encodes encrypted columns | P5 | ✅ | column_rules.zig |
| 3016 | column rules | ignores the version when asked and guards deletes by version (official VersionTest) | P4 | ✅ | column_rules.zig（没有版本列的 withVersion 是报错用例） |
| 3055 | column rules | never updates insert-only columns | P4 | ✅ | column_rules.zig（set 里写只插入的列是报错用例） |
| 3075 | column rules | encrypts transparently, including in equality conditions | P5 | ✅ | column_rules.zig |
| 3092 | subqueries, derived tables, unions and CTEs | groupJoin: aggregates over a grouped LEFT JOIN match the correlated subqueries | P3 | ✅ | subqueries.zig（只数一部分是 groupJoin().countWhere） |
| 3122 | subqueries, derived tables, unions and CTEs | implicit subqueries: all, at(i), countDistinct (official sub-query/README) | P3 | ✅ | subqueries.zig（at(i).列 写成 列.nth(导航, i)；导航上 limit 之后 count 是报错用例） |
| 3167 | subqueries, derived tables, unions and CTEs | oneOfMany: a to-many navigation picks one row and reads like a to-one | P3 | ✅ | subqueries.zig |
| 3194 | subqueries, derived tables, unions and CTEs | uses a subquery in in(...) and as a scalar | P3 | ✅ | subqueries.zig |
| 3241 | subqueries, derived tables, unions and CTEs | rejects subqueries that do not select exactly one column | P3 | ✅ | compile_errors.zig（子查询不是只选一列） |
| 3254 | subqueries, derived tables, unions and CTEs | filters on window results through a derived table (QUALIFY) | 后做 | ✅ | subqueries.zig |
| 3294 | subqueries, derived tables, unions and CTEs | unions and unionAlls queries, aligning columns by name | 后做 | ✅ | subqueries.zig |
| 3330 | subqueries, derived tables, unions and CTEs | rejects unions whose members differ in columns or carry ordering | 后做 | ✅ | compile_errors.zig |
| 3349 | subqueries, derived tables, unions and CTEs | registers CTEs and joins them with real entities, chaining one on another | 后做 | ✅ | subqueries.zig（CTE 写在查询上） |
| 3383 | subqueries, derived tables, unions and CTEs | runs recursive CTEs | 后做 | ✅ | subqueries.zig |
| 3419 | subqueries, derived tables, unions and CTEs | walks a self-referencing tree: descendantsOf, ancestorsOf and toTree | P2 | ✅ | tree.zig |
| 3456 | function library (official func/*) | string functions: pad, trim, compare, notStartsWith, text template | P2 | ✅ | functions.zig |
| 3488 | function library (official func/*) | math functions | P2 | ✅ | functions.zig |
| 3514 | function library (official func/*) | date functions: parts, format, add, diff, now | P2 | ✅ | functions.zig |
| 3566 | function library (official func/*) | greatest / least ignore NULL | P2 | ✅ | functions.zig |
| 3580 | function library (official func/*) | joining: in groups, on navigations and on group joins | P2 | ✅ | functions.zig |
| 3610 | function library (official func/*) | json functions: element, text, length, has (official func/json) | P5 | ✅ | json.zig |
| 3643 | function library (official func/*) | window value functions: firstValue / lastValue / nthValue | P2 | ✅ | functions.zig |
| 3677 | explicit joins | inner joins two tables and selects from both | P1 | ✅ | joins.zig |
| 3697 | explicit joins | left joins and keeps rows without a match | P1 | ✅ | joins.zig |
| 3709 | explicit joins | returns whole rows grouped by entity name when nothing is selected | P3 | ✅ | joins.zig（声明结果类型 struct { user: User, post: ?Post }） |
| 3723 | explicit joins | right joins: keeps every row of the new table, earlier tables become nullable | P3 | ✅ | joins.zig |
| 3748 | explicit joins | joins a subquery as a derived table (official sub-query/join-sub-query) | 后做 | ✅ | joins.zig（`.leftJoin(s.of(q), …)`） |
| 3784 | explicit joins | cross joins: every pair, conditions in where | P3 | ✅ | joins.zig |
| 3795 | explicit joins | joins three tables, filters on joined tables and pages | P1 | ✅ | joins.zig |
| 3814 | explicit joins | uses navigations of a joined table | P1 | ✅ | joins.zig |
| 3829 | explicit joins | groups and aggregates across joined tables | P1 | ✅ | joins.zig（根查询的 sum 在 P2） |
| 3857 | explicit joins | joins the same entity twice only when columns are named by select | P1 | ✅ | joins.zig |
| 3880 | explicit joins | rejects joins after select and joins without a condition | P1 | ✅ | compile_errors.zig（join 写在 select 之后这边允许） |
| 3902 | native SQL and execution hooks | runs db.sql with bound values, expanded arrays and quoted identifiers | P6 | ✅ | runtime.zig |
| 3921 | native SQL and execution hooks | rejects undefined values and empty arrays instead of sending a broken statement | P6 | ✅ | runtime.zig（Zig 没有 undefined，只剩空数组） |
| 3927 | native SQL and execution hooks | reports every statement to onExecute, with rows, duration and errors | P6 | ✅ | runtime.zig |
| 3955 | root aggregates, decimal arithmetic and insert chunking | aggregates a whole query without groupBy | P2 | ✅ | aggregates.zig |
| 3977 | root aggregates, decimal arithmetic and insert chunking | returns null for aggregates over no rows | P2 | ✅ | aggregates.zig |
| 3985 | root aggregates, decimal arithmetic and insert chunking | refuses aggregates combined with limit | P2 | ✅ | aggregates.zig |
| 3997 | root aggregates, decimal arithmetic and insert chunking | does arithmetic on decimal columns with numbers, decimal text and other columns | P5 | ✅ | column_types.zig |
| 4036 | root aggregates, decimal arithmetic and insert chunking | inserts many rows, splitting them into statements below the parameter limit | P4 | ✅ | aggregates.zig（PG 上是一条 UNNEST，不用分块） |

### test/test/adhoc.test.ts

| 行 | 组 | 原用例 | 归类 | 状态 | basalt |
|---|---|---|---|---|---|
| 16 | sqlite: ad-hoc entities, table hints, table links | 不在 schema 里的实体也能查、能写，类型由列推出 | 不适合：没有 schema 对象 | ➖ |  |
| 45 | sqlite: ad-hoc entities, table hints, table links | tableHint 跟在最近加入的表的别名后面 | 不适合：表提示 / 跨库链接 | ➖ |  |
| 60 | sqlite: ad-hoc entities, table hints, table links | withTableLink 给表名加上 @链接 | 不适合：表提示 / 跨库链接 | ➖ |  |

### test/test/array.test.ts

| 行 | 组 | 原用例 | 归类 | 状态 | basalt |
|---|---|---|---|---|---|
| 8 | col.array | 解码数组字面量：引号、反斜杠、逗号、NULL 与 "NULL" 文字 | P5 | ✅ | column_types.zig |
| 23 | col.array | 元素经过元素列的 codec：读出的日期时间文字、写入的 Date | P5 | ✅ | column_types.zig |
| 33 | col.array | 不是 PG 的方言建表时报不支持 | 不适合：别的方言 | ➖ |  |

### test/test/cache.test.ts

| 行 | 组 | 原用例 | 归类 | 状态 | basalt |
|---|---|---|---|---|---|
| 28 | cache: kv and all modes | kv：第二次读走缓存，类型原样读回 | 不适合：二级缓存 | ➖ |  |
| 38 | cache: kv and all modes | 表达式更新、删除按改之前的行失效；查不到的也缓存 | 不适合：二级缓存 | ➖ |  |
| 61 | cache: kv and all modes | 只给缓存的实体多读改之前的行 | 不适合：二级缓存 | ➖ |  |
| 77 | cache: kv and all modes | 事务提交后再删一次：事务里读回缓存的值不会留到提交之后 | 不适合：二级缓存 | ➖ |  |
| 93 | cache: kv and all modes | where 条件是缓存字段的一部分；findMany 按给出的顺序、跳过没有的 | 不适合：二级缓存 | ➖ |  |
| 110 | cache: kv and all modes | all：整表缓存，内存分页；插入后失效 | 不适合：二级缓存 | ➖ |  |
| 128 | cache: kv and all modes | 过期之后重新查；没登记的实体不能用 | 不适合：二级缓存 | ➖ |  |

### test/test/cache-deployments.test.ts

| 行 | 组 | 原用例 | 归类 | 状态 | basalt |
|---|---|---|---|---|---|
| 34 | 多实例：只用外部 Redis | 共用一个存储：B 读得到 A 缓存的；A 改了之后两边都读到新值，不用失效通知 | 不适合：二级缓存 | ➖ |  |
| 73 | 多实例：本机 + 外部 Redis，再加失效通知 | A 改了一行，B 的本机层收到通知后失效，再读是新值 | 不适合：二级缓存 | ➖ |  |
| 86 | 多实例：本机 + 外部 Redis，再加失效通知 | 没配失效通知：B 的本机层要等过期才变新（所以这种部署要配 transport） | 不适合：二级缓存 | ➖ |  |
| 105 | 多实例：本机 + 外部 Redis，再加失效通知 | 写回守卫：读库期间这个键被失效过（本机的或收到的），读到的不写回 | 不适合：二级缓存 | ➖ |  |
| 118 | 多实例：本机 + 外部 Redis，再加失效通知 | 通知断过（reset）：清空本机层，之前开始的读不写回 | 不适合：二级缓存 | ➖ |  |
| 129 | 多实例：本机 + 外部 Redis，再加失效通知 | lateEvictMs：提交后隔一会儿再删一次、再发一次 | 不适合：二级缓存 | ➖ |  |
| 180 | CacheTransport | 超出传输的字节上限时切成几条，键都在 | 不适合：二级缓存 | ➖ |  |
| 195 | CacheTransport | 收到解析不了的文字、自己发的消息时跳过；别的实例的消息删本机层；close 后停止收 | 不适合：二级缓存 | ➖ |  |
| 213 | 存储 | memoryStore：键数超过上限时删最久没用过的 | 不适合：二级缓存 | ➖ |  |
| 225 | 存储 | tieredStore：先本机、再共享（命中时回填本机，过期时间取较短的）；evictLocal 只删本机层 | 不适合：二级缓存 | ➖ |  |

### test/test/cancel.test.ts

| 行 | 组 | 原用例 | 归类 | 状态 | basalt |
|---|---|---|---|---|---|
| 18 | withTimeout / statementTimeout | 每条语句各自计时：到点以 TimeoutError 失败，驱动收到的信号也触发了 | P6 | ✅ | runtime.zig |
| 33 | withTimeout / statementTimeout | Db 的信号与超时谁先到算谁；createDb 的 statementTimeout 是默认值 | P6 | ✅ | runtime.zig（withTimeout(0) 是不限） |
| 50 | advisoryLock / notify on dialects without them | reports them as not supported; advisoryLock also needs a transaction | 不适合：别的方言 | ➖ |  |

### test/test/cancellation.test.ts

| 行 | 组 | 原用例 | 归类 | 状态 | basalt |
|---|---|---|---|---|---|
| 27 | cancellation | stops waiting as soon as the signal aborts, with the signal reason | P6 | ✅ | runtime.zig |
| 37 | cancellation | supports AbortSignal.timeout | P6 | ✅ | runtime.zig |
| 44 | cancellation | does not disturb a query that finishes in time | P6 | ✅ | runtime.zig |

### test/test/changes.test.ts

| 行 | 组 | 原用例 | 归类 | 状态 | basalt |
|---|---|---|---|---|---|
| 11 | sqlite: changes / withVersion | 只 set 变了的列；没有变化不发语句；按列的类型比较 | P4 | ✅ | changes.zig |
| 37 | sqlite: changes / withVersion | 带版本列时按 before 的版本定位，写入下一个版本；旧的 before 再保存就抛错 | P4 | ✅ | changes.zig |
| 51 | sqlite: changes / withVersion | 表达式更新 withVersion：条件带版本、写入下一个；版本对不上就抛错 | P4 | ✅ | changes.zig |
| 79 | sqlite: changes / withVersion | 自定义版本规则：UUID 版本 | P4 | ✅ | changes.zig（版本规则少了 next 是报错用例） |

### test/test/compose.test.ts

| 行 | 组 | 原用例 | 归类 | 状态 | basalt |
|---|---|---|---|---|---|
| 33 | schema 组合 | mergeSchemas：两组的实体、各自的导航与跨组导航都能用 | 不适合：没有 schema 对象 | ➖ |  |
| 75 | schema 组合 | mount：在已有的 Db 上挂另一组，共用事务 | 不适合：没有 schema 对象 | ➖ |  |
| 108 | schema 组合 | 重名在调用处就报类型错误，运行时也拦住 | 不适合：没有 schema 对象 | ➖ |  |

### test/test/computed.test.ts

| 行 | 组 | 原用例 | 归类 | 状态 | basalt |
|---|---|---|---|---|---|
| 22 | sqlite: computed properties | where、orderBy、select、include、table() 里都能用，类型自动推出 | P5 | ✅ | variants.zig（include 写成 select） |
| 60 | sqlite: computed properties | 名字不能与列、导航重名 | P5 | ✅ | compile_errors.zig |

### test/test/crypto.test.ts

| 行 | 组 | 原用例 | 归类 | 状态 | basalt |
|---|---|---|---|---|---|
| 12 | crypto: AES / SM4 column encryption | 切成重叠的窗口：满 4 个单位，中文与 emoji 算 2 个 | P5 | ✅ | orm/crypto.zig |
| 20 | crypto: AES / SM4 column encryption | 加密后能解回原文（含中文、emoji、空串） | P5 | ✅ | orm/crypto.zig（另和 OpenSSL 的密文对照） |
| 32 | crypto: AES / SM4 column encryption | 可分段时，搜索词的密文是整段密文的一部分 | P5 | ✅ | orm/crypto.zig |
| 41 | crypto: AES / SM4 column encryption | 密钥、IV 长度不对时直接报错 | P5 | ✅ | orm/crypto.zig（AES-192 不支持） |
| 47 | crypto: AES / SM4 column encryption | 加密列上照常 like 搜索，读出时解密 | P5 | ✅ | column_rules.zig（like 写成 contains） |

### test/test/embed.test.ts

| 行 | 组 | 原用例 | 归类 | 状态 | basalt |
|---|---|---|---|---|---|
| 62 | sqlite: embed (value objects) | 库里是普通的列，列名是"属性名_子属性名" | P5 | ✅ | embed.zig |
| 72 | sqlite: embed (value objects) | 读出来是嵌套对象；查询里 s.address.city 是一列 | P5 | ✅ | embed.zig |
| 102 | sqlite: embed (value objects) | 更新时值对象可以只给其中几项；entity(row) 整行更新 | P5 | ✅ | embed.zig |
| 132 | sqlite: embed (value objects) | returning、列表请求的筛选排序认值对象的路径；save 照常 | P5 | ✅ | embed.zig |
| 159 | sqlite: embed (value objects) | 主键不能放进值对象；整行带值对象时不能当派生表 | P5 | ✅ | compile_errors.zig（派生表那一半没做） |

### test/test/fill.test.ts

| 行 | 组 | 原用例 | 归类 | 状态 | basalt |
|---|---|---|---|---|---|
| 35 | sqlite: fillMany / fillOne | 按键拼成数组或一行，嵌套的 toList 照常；一批键只查一次 | P3 | ✅ | fill.zig |
| 75 | sqlite: fillMany / fillOne | 查询来自另一个库；include 里也能用；不能带 limit | P3 | ✅ | compile_errors.zig（不能带 limit；查询不绑定库，「另一个库」不适用） |

### test/test/filter-by.test.ts

| 行 | 组 | 原用例 | 归类 | 状态 | basalt |
|---|---|---|---|---|---|
| 18 | sqlite: filterBy / sortBy / table whitelists | 按输入对象筛选：没填的跳过、同名列直接写比较方式、多列任一满足、经过导航 | P8 | ✅ | filter_search.zig（like 写成 contains） |
| 41 | sqlite: filterBy / sortBy / table whitelists | 不同名的键必须写 column（编译期检查） | P8 | ✅ | compile_errors.zig |
| 49 | sqlite: filterBy / sortBy / table whitelists | 区间：任一端为空不限 | P8 | ✅ | filter_search.zig |
| 59 | sqlite: filterBy / sortBy / table whitelists | 动态排序只认登记的名字 | P1 | ✅ | filter_by.zig |
| 76 | sqlite: filterBy / sortBy / table whitelists | table() 的 filterable / sortable 白名单 | P1 | ✅ | filter_by.zig |

### test/test/group-join.test.ts

| 行 | 组 | 原用例 | 归类 | 状态 | basalt |
|---|---|---|---|---|---|
| 10 | sqlite: groupJoin | 同一个导航上的几个聚合共用一个分组 join，结果与关联子查询一致 | P3 | ✅ | group_join.zig |
| 40 | sqlite: groupJoin | 导航的 where 进分组的语句；where、orderBy 里也能用 | P3 | ✅ | group_join.zig |

### test/test/guards.test.ts

| 行 | 组 | 原用例 | 归类 | 状态 | basalt |
|---|---|---|---|---|---|
| 34 | sqlite: column guards | $onDelete：逻辑删除时一并写入删除人 | P4 | ✅ | guards.zig |
| 47 | sqlite: column guards | 插入值与 $default 可以是库里生成的 sql 片段 | P4 | ✅ | guards.zig |
| 65 | sqlite: column guards | 加密列上的 like：可分段的策略加密后匹配，不可分段的报错 | P5 | ✅ | guards.zig、compile_errors.zig |
| 85 | sqlite: column guards | hardDelete: 'forbid'：没有逻辑删除的实体要显式 hard() | P4 | ✅ | guards.zig（没写 hardDelete 是报错用例） |
| 118 | sqlite: column guards | maxRows：没写 limit 的 toList 超了就报错；limit、toPage 不受限 | P4 | ✅ | guards.zig |

### test/test/interceptor-toggles.test.ts

| 行 | 组 | 原用例 | 归类 | 状态 | basalt |
|---|---|---|---|---|---|
| 65 | sqlite: interceptor toggles | 全关时受保护的租户仍在；之后的 use 再打开；Db 级与语句级叠加 | P3 | ✅ | toggles.zig |
| 88 | sqlite: interceptor toggles | 默认关着的拦截器按需打开 | P3 | ✅ | toggles.zig（默认关着的是 opt_in 的 data_scope） |
| 96 | sqlite: interceptor toggles | filter 拿到语句种类：只给改、删加的条件不进查询 | P1 | ✅ | toggles.zig |
| 129 | sqlite: interceptor toggles | 只在一个导航、一张 join 的表上关 | P3 | ✅ | toggles.zig |
| 152 | sqlite: interceptor toggles | 名字写错在编译期报出来 | P1 | ✅ | compile_errors.zig |

### test/test/json-functions.test.ts

| 行 | 组 | 原用例 | 归类 | 状态 | basalt |
|---|---|---|---|---|---|
| 47 | sqlite: json functions | 按字段、数组下标取值；数字、布尔有类型；元素解析成对象 | P5 | ✅ | json.zig |
| 75 | sqlite: json functions | 条件里用：字段等于、数字比较、数组里的对象 | P5 | ✅ | json.zig |
| 90 | sqlite: json functions | 路径与终点类型在编译期检查 | P5 | ✅ | compile_errors.zig |

### test/test/json-schema.test.ts

| 行 | 组 | 原用例 | 归类 | 状态 | basalt |
|---|---|---|---|---|---|
| 28 | json columns with a Standard Schema | round-trips a valid value and infers its type from the schema | P5 | ✅ | json.zig（类型自己的 validate） |
| 38 | json columns with a Standard Schema | rejects an invalid value on write, naming the failing path | P5 | ✅ | json.zig |
| 49 | json columns with a Standard Schema | rejects a stored value that no longer matches the schema on read | P5 | ✅ | json.zig |
| 54 | json columns with a Standard Schema | works with a hand-written Standard Schema and refuses asynchronous ones | 不适合：Standard Schema | ➖ |  |
| 87 | json columns with a Standard Schema | keeps the plain generic form without validation | 不适合：Standard Schema | ➖ |  |

### test/test/keys.test.ts

| 行 | 组 | 原用例 | 归类 | 状态 | basalt |
|---|---|---|---|---|---|
| 24 | sqlite: primary keys | find：单列主键传值，复合主键传 { 列: 值 }；没有时 undefined | P1 | ✅ | keys.zig |
| 30 | sqlite: primary keys | find 之前可以 select、where，按主键再筛一次 | P1 | ✅ | keys.zig |
| 38 | sqlite: primary keys | whereKey / whereKeys：渲染成主键条件；一组主键是 IN，复合主键是 OR，空数组一行都不匹配 | P2 | ✅ | keys.zig |
| 56 | sqlite: primary keys | 复合主键少了列、或只传了一个值时报错，说明要传哪些列 | P1 | ✅ | compile_errors.zig |
| 61 | sqlite: primary keys | firstOrThrow / findOrThrow：查不到时抛 NotFoundError，带上说明 | P2 | ✅ | keys.zig |

### test/test/map-tables-ddl.test.ts

| 行 | 组 | 原用例 | 归类 | 状态 | basalt |
|---|---|---|---|---|---|
| 8 | sqlite: DDL on a Db with mapped tables | createTables、dropTables 传原实体时只动映射后的表 | P8 | ✅ | table_mapping.zig |
| 22 | sqlite: DDL on a Db with mapped tables | createTablesSql 渲染映射后的表名 | P8 | ✅ | table_mapping.zig |

### test/test/migrate.test.ts

| 行 | 组 | 原用例 | 归类 | 状态 | basalt |
|---|---|---|---|---|---|
| 40 | migrate | 按 id 顺序执行（不看传入的顺序），记进历史表；再跑一遍什么都不做 | P7 | ✅ | ddl.zig |
| 54 | migrate | 已经执行过的迁移被改了：报错；id 重复：报错 | P7 | ✅ | ddl.zig、compile_errors.zig |
| 67 | migrate | migrationSource：语句写成字符串，不会自动改的差异写成注释 | P7 | ✅ | ddl.zig |

### test/test/observe.test.ts

| 行 | 组 | 原用例 | 归类 | 状态 | basalt |
|---|---|---|---|---|---|
| 68 | statementSpans 与 queryWatch | 每条语句一个 span：语义约定的属性，失败时记错误状态 | P6 | ✅ | runtime.zig |
| 89 | statementSpans 与 queryWatch | 一个范围里同一条读 SQL 到 repeat 次报一次；范围外不计数 | P6 | ✅ | runtime.zig |
| 109 | statementSpans 与 queryWatch | 慢查询：耗时到 slowMs 就报，不论在不在范围里 | P6 | ✅ | runtime.zig |
| 123 | statementSpans 与 queryWatch | 慢的读语句带上执行计划（explain），写语句与 EXPLAIN 自己照常报 | P6 | ✅ | runtime.zig |

### test/test/one-of-many.test.ts

| 行 | 组 | 原用例 | 归类 | 状态 | basalt |
|---|---|---|---|---|---|
| 85 | sqlite: r.oneOfMany | 像一对一一样点列：最新的、最贵的，没有子项时为 null | P3 | ✅ | one_of_many.zig |
| 103 | sqlite: r.oneOfMany | where 在取之前过滤，不是把取到的那条再筛掉 | P3 | ✅ | one_of_many.zig |
| 113 | sqlite: r.oneOfMany | 能放进条件、排序，也能接着导航 | P3 | ✅ | one_of_many.zig |
| 142 | sqlite: r.oneOfMany | include 带出整行，一条语句，不把父行乘出好几倍 | P3 | ✅ | one_of_many.zig（整行是同名的可空嵌套对象） |
| 157 | sqlite: r.oneOfMany | 排序相同时按主键定下一条；已按主键排序时不重复写这一列 | P3 | ✅ | one_of_many.zig |
| 166 | sqlite: r.oneOfMany | 定义时就报出写错的导航 | P3 | ✅ | compile_errors.zig |
| 182 | sqlite: r.oneOfMany | 不能保存 | P4 | ✅ | compile_errors.zig |

### test/test/path.test.ts

| 行 | 组 | 原用例 | 归类 | 状态 | basalt |
|---|---|---|---|---|---|
| 59 | sqlite: path relations | 一对多的直达关系：count、any、toList 与普通导航一样用 | P3 | ✅ | path.zig |
| 85 | sqlite: path relations | 经几条路径到达同一个目标只算一次 | P3 | ✅ | path.zig |
| 102 | sqlite: path relations | 多对一的直达关系等同于一段段访问导航，共用同样的 JOIN | P3 | ✅ | path.zig |
| 112 | sqlite: path relations | 定义时核对导航名、终点与种类 | P3 | ✅ | compile_errors.zig（三条） |

### test/test/performance.test.ts

| 行 | 组 | 原用例 | 归类 | 状态 | basalt |
|---|---|---|---|---|---|
| 9 | sqlite: performance | 深分页：偏移量过了门槛且超过一半时倒序取再翻回来，结果与正序一致 | P8 | ✅ | filter_search.zig |
| 39 | sqlite: performance | 派生表条件穿透：外层的条件换成子查询里的表达式推进去；子查询有窗口函数时一条都不推 | 后做 | ✅ | filter_search.zig |

### test/test/prepare.test.ts

| 行 | 组 | 原用例 | 归类 | 状态 | basalt |
|---|---|---|---|---|---|
| 11 | db.prepare | 渲染一次，按不同的参数执行；结果类型与查询一样 | 不适合：编译期规划好，没有要省的 | ➖ |  |
| 35 | db.prepare | 参数经过列的编码：日期、加密列 | 不适合：编译期规划好，没有要省的 | ➖ |  |
| 47 | db.prepare | 缺参数、带 toList 导航：报错 | 不适合：编译期规划好，没有要省的 | ➖ |  |

### test/test/pull.test.ts

| 行 | 组 | 原用例 | 归类 | 状态 | basalt |
|---|---|---|---|---|---|
| 18 | eqts pull: entity source | maps database types, nullability, names and comments to column builders | P7 | ✅ | ddl.zig |
| 55 | eqts pull: entity source | turns foreign keys into navigations on both sides without name clashes | P7 | ✅ | ddl.zig |

### test/test/readonly.test.ts

| 行 | 组 | 原用例 | 归类 | 状态 | basalt |
|---|---|---|---|---|---|
| 40 | readonly 与 requestContext | 只读的 Db 照常查询、开事务；类型上没有写方法 | P6 | ✅ | runtime.zig、compile_errors.zig |
| 75 | readonly 与 requestContext | 绕过类型的写入在运行时报错 | P6 | ✅ | runtime.zig |
| 92 | readonly 与 requestContext | 不在 run 里：get 报错、find 是 undefined；嵌套时里层覆盖外层 | 不适合：requestContext | ➖ |  |

### test/test/redis-cache.live.test.ts

| 行 | 组 | 原用例 | 归类 | 状态 | basalt |
|---|---|---|---|---|---|
| 32 | cache on Redis (live) | skipped: set EQTS_REDIS_URL to run | 占位 | — |  |
| 64 | 多实例：只用 Redis | B 读到 A 缓存的行；A 改了之后 Redis 里的键没了，B 再读是新值 | 不适合：二级缓存 | ➖ |  |
| 81 | 多实例：本机 + Redis，再加失效通知 | A 改了一行：Redis 的键马上没了，B 的本机层收到通知后也没了 | 不适合：二级缓存 | ➖ |  |
| 104 | 多实例：本机 + Redis，再加失效通知 | 订阅的连接断过又连上：报 reset，之后的消息照常收到 | 不适合：二级缓存 | ➖ |  |

### test/test/relation-filter.test.ts

| 行 | 组 | 原用例 | 归类 | 状态 | basalt |
|---|---|---|---|---|---|
| 24 | sqlite: relation filters | 一对多：count、any、toList 都只算满足条件的子项；之后的 where 叠加在上面 | P3 | ✅ | relation_rules.zig |
| 49 | sqlite: relation filters | 多对一：条件写进 JOIN 的 ON，不满足时导航为空（不把主表的行过滤掉） | P3 | ✅ | relation_rules.zig |

### test/test/relation-on.test.ts

| 行 | 组 | 原用例 | 归类 | 状态 | basalt |
|---|---|---|---|---|---|
| 66 | sqlite: relations on any condition | 逗号分隔列：两边都能查、能数、能拼成对象树 | P3 | ✅ | relation_rules.zig（逗号分隔列用 inCsv） |
| 91 | sqlite: relations on any condition | 路径左匹配：全部下级与上级 | P3 | ✅ | relation_rules.zig |

### test/test/relation-options.test.ts

| 行 | 组 | 原用例 | 归类 | 状态 | basalt |
|---|---|---|---|---|---|
| 75 | sqlite: relation options | required：INNER JOIN，没有目标的行被过滤，列的类型不可空 | P3 | ✅ | relation_rules.zig |
| 89 | sqlite: relation options | 关系上的拦截器开关：已删除的机构也能显示 | P3 | ✅ | relation_rules.zig |
| 103 | sqlite: relation options | 关联键是空串、全空白的行不去查子项 | P3 | ✅ | relation_rules.zig |

### test/test/relations.test.ts

| 行 | 组 | 原用例 | 归类 | 状态 | basalt |
|---|---|---|---|---|---|
| 10 | relations: SQL text | renders a many-to-many any() as a subquery that joins the junction table | P1 | ✅ | sql_text.zig |
| 29 | relations: definition checks | rejects composite foreign keys whose column counts differ | P3 | ✅ | compile_errors.zig |
| 38 | relations: definition checks | rejects unknown columns in any position of a composite key | P3 | ✅ | compile_errors.zig |
| 49 | relations: definition checks | needs a primary key when many-to-many leaves from / to out | P3 | ✅ | compile_errors.zig |
| 69 | relations: definition checks | makes the target nullable when any column of a composite key is nullable | P3 | ✅ | orm.zig（orm.relNullable） |
| 81 | subqueries: SQL text | renders in(subquery), unions and CTEs in text order so bound parameters line up | P3 | ✅ | subqueries.zig（in(子查询)、UNION） |

### test/test/replicas.test.ts

| 行 | 组 | 原用例 | 归类 | 状态 | basalt |
|---|---|---|---|---|---|
| 33 | sqlite: read replicas | 事务外的读按轮询分给从库 | P6 | ✅ | runtime.zig |
| 41 | sqlite: read replicas | 写入、事务里的读、usePrimary 走主库 | P6 | ✅ | runtime.zig |
| 59 | sqlite: read replicas | 从库要是同一种库 | P6 | ✅ | compile_errors.zig |

### test/test/scope.test.ts

| 行 | 组 | 原用例 | 归类 | 状态 | basalt |
|---|---|---|---|---|---|
| 22 | defineScope | 同一个条件用在不同的实体上；可以连着 apply | P1 | ✅ | scope.zig |
| 43 | defineScope | 实体缺列、参数不对：类型错误 | P1 | ✅ | compile_errors.zig |

### test/test/search.test.ts

| 行 | 组 | 原用例 | 归类 | 状态 | basalt |
|---|---|---|---|---|---|
| 20 | search: official parameter convention | 比较方式：eq ne gt ge lt le、lk nl、lml nlml、lmr nlmr、in ni | P8 | ✅ | filter_search.zig |
| 37 | search: official parameter convention | 区间：rc ro roc rco 与 nrc …；两端用 -1 / -2，缺一端不限 | P8 | ✅ | filter_search.zig |
| 48 | search: official parameter convention | inn、排序、分页、默认排序；严格模式拒绝不认识的字段与比较方式 | P8 | ✅ | filter_search.zig（PG 的 NULL 排序和 SQLite 不同） |

### test/test/sharding.test.ts

| 行 | 组 | 原用例 | 归类 | 状态 | basalt |
|---|---|---|---|---|---|
| 7 | sharding rules | byMod：整数按值取模（负数也落在 0..n-1），文字按稳定的哈希 | 不适合：分库分表 | ➖ |  |
| 20 | sharding rules | byTime：表名按 UTC 的年 / 月 / 日，范围裁剪到 from..to 之内 | 不适合：分库分表 | ➖ |  |

### test/test/shards.test.ts

| 行 | 组 | 原用例 | 归类 | 状态 | basalt |
|---|---|---|---|---|---|
| 34 | sqlite: database sharding | 按分片键路由插入；等于条件只查一个库 | 不适合：分库分表 | ➖ |  |
| 55 | sqlite: database sharding | 跨库排序分页、计数、求和（decimal 精确相加）、最值 | 不适合：分库分表 | ➖ |  |
| 73 | sqlite: database sharding | 更新、删除在裁剪出的库上执行，行数合计 | 不适合：分库分表 | ➖ |  |

### test/test/snapshot.test.ts

| 行 | 组 | 原用例 | 归类 | 状态 | basalt |
|---|---|---|---|---|---|
| 29 | SQL 快照 | 按名字排序，每段是 SQL 与参数；方言不支持的写成 error | 不适合：快照命令 | ➖ |  |
| 51 | SQL 快照 | eqts snapshot 写文件；--check 一致时通过，快照过期时失败并列出文件 | 不适合：快照命令 | ➖ |  |

### test/test/sql-convert.test.ts

| 行 | 组 | 原用例 | 归类 | 状态 | basalt |
|---|---|---|---|---|---|
| 29 | sqlite: sqlConvert | 写入经 write 转换，读出、条件、排序都用 read 转换后的值 | P5 | ✅ | column_rules.zig |
| 59 | sqlite: sqlConvert | upsert 认得转换过的列；RETURNING 拿不到转换后的值，returnEntity 改为插入后查回 | P5 | ✅ | column_rules.zig（RETURNING 返回转换后的值） |

### test/test/sqlite.d1.test.ts

| 行 | 组 | 原用例 | 归类 | 状态 | basalt |
|---|---|---|---|---|---|
| 55 | d1 | 写入、取回自增主键、读回：bigint 与字节转成 D1 能绑定的值 | 不适合：别的方言 | ➖ |  |
| 76 | d1 | 没有交互式事务：类型上没有 transaction、lock、forUpdate | 不适合：别的方言 | ➖ |  |

### test/test/sqlite.sql.test.ts

| 行 | 组 | 原用例 | 归类 | 状态 | basalt |
|---|---|---|---|---|---|
| 10 | sqlite: SQL text | renders conditions, skipping falsy entries | P1 | ✅ | sql_text.zig |
| 32 | sqlite: SQL text | joins a many-to-one navigation once and renders many-navigations as correlated subqueries | P1 | ✅ | sql_text.zig |
| 47 | sqlite: SQL text | encodes parameters with the column codec | P5 | ✅ | column_types.zig |
| 55 | sqlite: SQL text | renders raw fragments with bound parameters | P2 | ✅ | sql_text.zig |
| 65 | sqlite: SQL text | treats empty in-lists as constant conditions | P1 | ✅ | sql_text.zig |
| 82 | sqlite: SQL text | rejects comparing with null | P1 | ✅ | compile_errors.zig |
| 93 | sqlite: SQL text | inserts rows grouped by the columns they set | P4 | ✅ | sql_text.zig（columns(.not_null) 按写的列分组） |
| 112 | sqlite: SQL text | renders updates with expressions | P1 | ✅ | sql_text.zig |
| 124 | sqlite: SQL text | refuses unconditional writes unless all() is called | P1 | ✅ | sql_text.zig |
| 137 | sqlite: SQL text | joins navigations in writes through a self-join on the primary key | P4 | ✅ | sql_text.zig |
| 159 | sqlite: SQL text | renders explicit joins in call order with their ON conditions | P1 | ✅ | sql_text.zig |
| 173 | sqlite: SQL text | splits big inserts into statements that stay below the bind-parameter limit | 不适合：PG 没有参数个数的问题 | ➖ |  |
| 186 | sqlite: SQL text | reports an over-long in-list before it reaches the database | 不适合：PG 没有参数个数的问题 | ➖ |  |
| 198 | sqlite: SQL text | drops ordering when aggregating the whole query | P2 | ✅ | aggregates.zig |
| 212 | sqlite: native SQL | binds values, expands arrays and quotes identifiers | P6 | ✅ | runtime.zig（按 PG 渲染） |
| 220 | sqlite: native SQL | encodes dates and booleans like the builders do | P6 | ✅ | runtime.zig |
| 229 | sqlite: code-first DDL | renders CREATE TABLE from the entity definition | P7 | ✅ | ddl.zig（按 PG 的写法） |
| 238 | sqlite: code-first DDL | refuses to create derived tables | 后做 | ✅ | compile_errors.zig |
| 250 | sqlite: create statements with comments, indexes and foreign keys | renders every statement in order | P7 | ✅ | ddl.zig（按 PG 的写法） |

### test/test/sqlite.tenant.test.ts

| 行 | 组 | 原用例 | 归类 | 状态 | basalt |
|---|---|---|---|---|---|
| 33 | sqlite: tenant() | filters the root, joins and subqueries with the current tenant | P1 | ✅ | tenant.zig |
| 48 | sqlite: tenant() | puts the tenant condition of an explicitly joined table into its ON clause | P1 | ✅ | tenant.zig |
| 63 | sqlite: tenant() | moves the tenant conditions of earlier tables into the ON of a right join | P3 | ✅ | tenant.zig |
| 87 | sqlite: tenant() | inSchema puts every table (or the listed ones) under another schema | P8 | ✅ | table_mapping.zig（inSchema 要列出实体） |
| 106 | sqlite: tenant() | evaluates the tenant per statement and fills it on insert | P1 | ✅ | tenant.zig |
| 124 | sqlite: tenant() | still refuses writes whose only condition is the tenant | P1 | ✅ | tenant.zig |

### test/test/table.test.ts

| 行 | 组 | 原用例 | 归类 | 状态 | basalt |
|---|---|---|---|---|---|
| 9 | parseTableRequest | 读页码、条数、排序、总数、filter.、search.，其余原样留给使用方 | P1 | ✅ | table.zig |
| 30 | parseTableRequest | 框架解析好的 query 对象也认；没写页码、条数时 1、10；也认 `amount desc` 的排序写法 | P1 | ✅ | table.zig |
| 41 | parseTableRequest | 页码、条数不对或条数超过上限时报错 | P1 | ✅ | table.zig |
| 52 | sqlite: Queryable.table | 表头筛选按列的类型读值（数字列的 30）、关键字筛选是包含、排序按结果列；数出总数 | P1 | ✅ | table.zig |
| 64 | sqlite: Queryable.table | 筛选、排序可以用导航带出的列（company）；带了 total 时不再数行数 | P1 | ✅ | table.zig |
| 75 | sqlite: Queryable.table | 只认结果里的列：不在结果里、或不能搜索的列报错，并列出能用哪些 | P1 | ✅ | table.zig |
| 90 | sqlite: Queryable.table | 没有 select 时结果列就是实体的列 | P1 | ✅ | table.zig |
| 97 | sqlite: Queryable.table | 条件树（FilterBar 的高级筛选）：all / any / not、between、in、contains、empty，字段只认结果列 | P1 | ✅ | table.zig |
| 124 | sqlite: Queryable.table | 日期时间列上只写了日期的区间按整天算，时区可以指定；查询栏的区间用 rangeOf | P5 | ✅ | table.zig（整天区间；时区名、rangeOf 不移植） |

### test/test/transaction-hooks.test.ts

| 行 | 组 | 原用例 | 归类 | 状态 | basalt |
|---|---|---|---|---|---|
| 8 | sqlite: transaction hooks and lock | 钩子只能在事务里登记 | 不适合：afterCommit | ➖ |  |
| 14 | sqlite: transaction hooks and lock | 保存点回滚：它登记的提交后的事丢掉、回滚后的事马上执行；成功的保存点并进外层 | 不适合：afterCommit | ➖ |  |
| 34 | sqlite: transaction hooks and lock | 提交后的钩子出错：数据已提交，错误抛给调用方；别的钩子照常执行 | 不适合：afterCommit | ➖ |  |
| 55 | sqlite: transaction hooks and lock | begin()：commit 后执行提交后的事，离开作用域自动回滚时执行回滚后的事 | 不适合：afterCommit | ➖ |  |
| 70 | sqlite: transaction hooks and lock | lock()：SQLite 用一条把主键写回自己的 UPDATE 拿写锁，不经拦截器 | 不适合：SQLite 专属 | ➖ |  |

### test/test/tree.test.ts

| 行 | 组 | 原用例 | 归类 | 状态 | basalt |
|---|---|---|---|---|---|
| 41 | sqlite: trees | toTree：按 id 与 parent 把行挂到父节点下；父节点不在结果里的是根；节点是 select 的形状 | P2 | ✅ | tree.zig |
| 61 | sqlite: trees | 只查出一部分时，父节点不在结果里的行当作根；children 的名字可以换 | P2 | ✅ | tree.zig |
| 71 | sqlite: trees | 行里有环时报错，列出环上的编号 | P2 | ✅ | tree.zig（只报 error.TreeCycle，不列编号） |
| 80 | sqlite: trees | descendantsOf：某个节点的全部下级（默认含它自己），之后照常 where、select、toTree | P1 | ✅ | tree.zig |
| 94 | sqlite: trees | ancestorsOf：某个节点的全部上级（默认含它自己） | P1 | ✅ | tree.zig |

### test/test/union.test.ts

| 行 | 组 | 原用例 | 归类 | 状态 | basalt |
|---|---|---|---|---|---|
| 56 | 多态实体 | 建表：判别列与各子类型的列（表里都可空） | P5 | ✅ | variants.zig |
| 63 | 多态实体 | 插入先选子类型；读出的行按判别列收窄 | P5 | ✅ | variants.zig、compile_errors.zig |
| 95 | 多态实体 | 校验器按子类型检查 | 不适合：Standard Schema | ➖ |  |

### test/test/uuid.test.ts

| 行 | 组 | 原用例 | 归类 | 状态 | basalt |
|---|---|---|---|---|---|
| 10 | col.uuid | 读出：文字转小写，16 个字节（MySQL 的 BINARY(16)）转成标准写法；写入时检查格式 | P5 | ✅ | column_types.zig |
| 21 | col.uuid | uuidv7：版本与变体位正确，连续生成的严格递增 | P5 | ✅ | column_types.zig |
| 32 | col.uuid | unsigned 只能用在数值列上 | 不适合：unsigned | ➖ |  |
| 37 | col.uuid | eqts pull：uuid、uniqueidentifier 生成 col.uuid()，带 unsigned 的整数加 .unsigned()，MySQL 的 enum 生成原生枚举 | P7 | ✅ | ddl.zig |

### test/test/validators.test.ts

| 行 | 组 | 原用例 | 归类 | 状态 | basalt |
|---|---|---|---|---|---|
| 26 | validators | 插入：必填、可省（自增、默认值、可空）、多余字段 | 不适合：Standard Schema | ➖ |  |
| 40 | validators | 更新都可省；整行每列都要有 | 不适合：Standard Schema | ➖ |  |
| 52 | validators | 长度、小数位、枚举、JSON 列的校验器、值对象 | 不适合：Standard Schema | ➖ |  |
| 85 | validators | 实现 Standard Schema：通过时 value 就是输入 | 不适合：Standard Schema | ➖ |  |

### test/test/write-events.test.ts

| 行 | 组 | 原用例 | 归类 | 状态 | basalt |
|---|---|---|---|---|---|
| 15 | sqlite: write events | 审计拦截器按 kind 拿到各自的字段 | P4 | ✅ | write_events.zig |
| 82 | sqlite: write events | 声明 before 的拦截器拿到改之前的整行 | P4 | ✅ | write_events.zig |

### test/test/write-regressions.test.ts

| 行 | 组 | 原用例 | 归类 | 状态 | basalt |
|---|---|---|---|---|---|
| 42 | sqlite: $onUpdate on rows read back | entity(row) 不把读出来的旧值写回去 | P1 | ✅ | write_regressions.zig |
| 55 | sqlite: $onUpdate on rows read back | entities(rows).batch() 也一样 | P4 | ✅ | write_regressions.zig |
| 70 | sqlite: $onUpdate on rows read back | set 明确给的值照用 | P1 | ✅ | write_regressions.zig |
| 84 | sqlite: save with a relation not on the primary key | 父行只给主键时，子项的关联列从库里的行取 | P4 | ✅ | write_regressions.zig |

### pg/test/arrays.ts

| 行 | 组 | 原用例 | 归类 | 状态 | basalt |
|---|---|---|---|---|---|
| 22 | array columns | round-trips arrays of every element type, filters with has / hasAll / hasAny and syncs to an empty plan | P5 | ✅ | column_types.zig（没有迁移的 planSync） |

### pg/test/bulk.ts

| 行 | 组 | 原用例 | 归类 | 状态 | basalt |
|---|---|---|---|---|---|
| 34 | bulk insert with unnest | inserts 150 rows of every column type in one statement and reads them back unchanged | P4 | ✅ | bulk.zig（User、Item 两张表代替原版的全类型表） |

### pg/test/compatible.test.ts

| 行 | 组 | 原用例 | 归类 | 状态 | basalt |
|---|---|---|---|---|---|
| 14 | PG 协议的兼容库: SQL text | openGauss：upsert 写成 ON DUPLICATE KEY UPDATE；自增列是 BIGSERIAL | 不适合：别的方言 | ➖ |  |
| 31 | PG 协议的兼容库: SQL text | openGauss：没有 websearch_to_tsquery，全文检索报不支持；数组长度不用 cardinality | 不适合：别的方言 | ➖ |  |
| 53 | PG 协议的兼容库: SQL text | 金仓（PG 模式）：与 PG 相同 | 不适合：别的方言 | ➖ |  |

### pg/test/compatible-live.test.ts

| 行 | 组 | 原用例 | 归类 | 状态 | basalt |
|---|---|---|---|---|---|
| 57 | (live) | skipped: set ${variable} to run | 占位 | — |  |

### pg/test/enums.ts

| 行 | 组 | 原用例 | 归类 | 状态 | basalt |
|---|---|---|---|---|---|
| 24 | native enums and intervals | creates the enum type before the table, adds new values on sync and reports the ones it cannot drop | P7 | ✅ | ddl.zig |

### pg/test/functions.test.ts

| 行 | 组 | 原用例 | 归类 | 状态 | basalt |
|---|---|---|---|---|---|
| 51 | Pg.jsonb 的键 | hasAnyKey：至少有一个 | P2 | ✅ | pg_functions.zig |
| 55 | Pg.jsonb 的键 | hasAllKeys：全都有 | P2 | ✅ | pg_functions.zig |
| 59 | Pg.jsonb 的键 | 不给键时报错，不生成 ARRAY[] | P2 | ✅ | compile_errors.zig |
| 73 | 自写的方言函数 | 登记过的方言能用，别的方言渲染时报不支持 | P2 | ✅ | pg_functions.zig（用 chain.sql 片段；没有「别的方言报不支持」） |

### pg/test/live.test.ts

| 行 | 组 | 原用例 | 归类 | 状态 | basalt |
|---|---|---|---|---|---|
| 25 | postgres (live) | skipped: set EQTS_PG_URLS to run | 占位 | — |  |
| 56 | postgres : advisory locks and notifications | serializes by lock name until the transaction ends; notify reaches listeners after commit | P6 | ✅ | runtime.zig |
| 108 | postgres : server-side cancellation | stops the statement on the server when the timeout fires or the signal aborts, also inside a transaction | P6 | ✅ | runtime.zig（超时是 statement_timeout，取消是 pg_cancel_backend） |
| 138 | postgres : Pg.* functions | jsonb, arrays and full-text search | P5 | ✅ | pg_functions.zig（DISTINCT ON、锁在 queries.zig、transactions.zig） |

### pg/test/pglite-types.test.ts

| 行 | 组 | 原用例 | 归类 | 状态 | basalt |
|---|---|---|---|---|---|
| 37 | pglite: 参数的类型 | batch：小数、日期、时间列的 CASE 分支按列的类型转换 | P4 | ✅ | pg_functions.zig |
| 61 | pglite: 参数的类型 | GROUP BY 带参数的表达式：键选出来了就按序号分组 | P2 | ✅ | pg_functions.zig |
| 74 | pglite: 参数的类型 | 键里没有参数时照常写表达式 | P2 | ✅ | pg_functions.zig |

### pg/test/sql.test.ts

| 行 | 组 | 原用例 | 归类 | 状态 | basalt |
|---|---|---|---|---|---|
| 18 | postgres: SQL text | numbers placeholders and keeps booleans | P1 | ✅ | sql_text.zig |
| 43 | postgres: JSON edits and jsonSome | renders jsonb_set with a JSONB parameter and jsonb_to_recordset for array elements | P5 | ✅ | json.zig |
| 67 | postgres: query forms | renders DISTINCT ON with its keys leading the ORDER BY, ILIKE, ~*, COLLATE and the lock strengths | P2 | ✅ | sql_text.zig |
| 111 | postgres: generated columns and index kinds | renders GENERATED ALWAYS AS … STORED, USING gin, partial and expression indexes | P7 | ✅ | ddl.zig |
| 125 | postgres: batched writes | rewrites orderBy().limit(n) on a delete into a primary-key IN subquery | P4 | ✅ | sql_text.zig |
| 144 | postgres: code-first DDL | renders array columns as element type plus [] and array conditions with ANY, @> and && | P5 | ✅ | column_types.zig |
| 171 | postgres: code-first DDL | stores uuids in the UUID type, ignores unsigned and creates native enum types first | P7 | ✅ | ddl.zig |
| 183 | postgres: code-first DDL | renders CREATE TABLE with PG types and an identity column | P7 | ✅ | ddl.zig |
| 195 | postgres: create statements with comments, indexes and foreign keys | renders every statement in order | P7 | ✅ | ddl.zig |
| 206 | postgres: create statements with comments, indexes and foreign keys | renames and adds columns in standard syntax | P7 | ✅ | ddl.zig |

### clickhouse/test/live.test.ts

| 行 | 组 | 原用例 | 归类 | 状态 | basalt |
|---|---|---|---|---|---|
| 26 | clickhouse (live) | skipped: set EQTS_CLICKHOUSE_URL to run | 占位 | — |  |

### dameng/test/live.test.ts

| 行 | 组 | 原用例 | 归类 | 状态 | basalt |
|---|---|---|---|---|---|
| 47 | dameng (live) | skipped: set EQTS_DAMENG_URL to run | 占位 | — |  |

### dameng/test/sql.test.ts

| 行 | 组 | 原用例 | 归类 | 状态 | basalt |
|---|---|---|---|---|---|
| 12 | dameng: SQL text | 与 Oracle 相同：:n 参数、表别名不写 AS、OFFSET … FETCH；条件当值写成 CASE WHEN | 不适合：别的方言 | ➖ |  |
| 25 | dameng: SQL text | 多行插入是一条多行 VALUES；给自增列写值时在块里打开 IDENTITY_INSERT | 不适合：别的方言 | ➖ |  |
| 47 | dameng: SQL text | 建表：BIGINT IDENTITY(1, 1)、VARCHAR、BIT、TIME(3)、JSON 存 CLOB | 不适合：别的方言 | ➖ |  |

### db2/test/live.test.ts

| 行 | 组 | 原用例 | 归类 | 状态 | basalt |
|---|---|---|---|---|---|
| 47 | db2 (live) | skipped: set EQTS_DB2_URL to run | 占位 | — |  |

### db2/test/sql.test.ts

| 行 | 组 | 原用例 | 归类 | 状态 | basalt |
|---|---|---|---|---|---|
| 12 | db2: SQL text | OFFSET … FETCH 分页；upsert 写成 MERGE … USING (VALUES …) | 不适合：别的方言 | ➖ |  |
| 36 | db2: SQL text | 递归 CTE 的递归成员不写带 ON 的 join（改成 CROSS JOIN，条件挪进 WHERE） | 不适合：别的方言 | ➖ |  |
| 45 | db2: SQL text | 建表：IDENTITY、VARCHAR(n CODEUNITS32)、BOOLEAN、CLOB、BLOB | 不适合：别的方言 | ➖ |  |

### hana/test/live.test.ts

| 行 | 组 | 原用例 | 归类 | 状态 | basalt |
|---|---|---|---|---|---|
| 24 | hana (live) | skipped: set EQTS_HANA_URL to run | 占位 | — |  |
| 69 | hana : Hana.* functions | contains, fuzzy and score | 不适合：别的方言 | ➖ |  |

### hana/test/sql.test.ts

| 行 | 组 | 原用例 | 归类 | 状态 | basalt |
|---|---|---|---|---|---|
| 21 | hana: SQL text | writes multi-row inserts as SELECT … FROM DUMMY UNION ALL | 不适合：别的方言 | ➖ |  |
| 37 | hana: SQL text | writes upserts as MERGE | 不适合：别的方言 | ➖ |  |
| 58 | hana: SQL text | needs a LIMIT before OFFSET | 不适合：别的方言 | ➖ |  |
| 69 | hana: code-first DDL | renders CREATE COLUMN TABLE with HANA types (no IF NOT EXISTS) | 不适合：别的方言 | ➖ |  |
| 77 | hana: code-first DDL | renders the function library in HANA syntax | 不适合：别的方言 | ➖ |  |
| 111 | hana: create statements with comments, indexes and foreign keys | renders every statement in order | 不适合：别的方言 | ➖ |  |
| 122 | hana: create statements with comments, indexes and foreign keys | renames and adds columns in HANA syntax | 不适合：别的方言 | ➖ |  |

### mssql/test/live.test.ts

| 行 | 组 | 原用例 | 归类 | 状态 | basalt |
|---|---|---|---|---|---|
| 45 | sqlserver (live) | skipped: set EQTS_MSSQL_URL to run | 占位 | — |  |
| 104 | sqlserver : rendering for older versions | 2008：ROW_NUMBER 分页、TOP 之外的偏移、GREATEST 的旧写法 | 不适合：别的方言 | ➖ |  |
| 135 | sqlserver : rendering for older versions | 没有旧写法的特性报出要哪个版本 | 不适合：别的方言 | ➖ |  |

### mssql/test/sql.test.ts

| 行 | 组 | 原用例 | 归类 | 状态 | basalt |
|---|---|---|---|---|---|
| 13 | sqlserver: SQL text | [] 引号、@p 参数、OFFSET … FETCH（没排序时补 ORDER BY (SELECT NULL)） | 不适合：别的方言 | ➖ |  |
| 27 | sqlserver: SQL text | 2008：带偏移的分页用 ROW_NUMBER() 包一层 | 不适合：别的方言 | ➖ |  |
| 42 | sqlserver: SQL text | 条件当值写成 CASE WHEN，布尔列当条件写成 = 1 | 不适合：别的方言 | ➖ |  |
| 53 | sqlserver: SQL text | UPDATE / DELETE 写成 t0 … FROM；upsert 写成 MERGE；给自增列写值时打开 IDENTITY_INSERT | 不适合：别的方言 | ➖ |  |
| 83 | sqlserver: SQL text | 版本门槛：没有旧写法的报出要哪个版本；专属函数只有这个方言认 | 不适合：别的方言 | ➖ |  |
| 102 | sqlserver: SQL text | 建表：IDENTITY、NVARCHAR、DATETIME2、BIT；注释写成扩展属性 | 不适合：别的方言 | ➖ |  |

### mysql/test/doris.test.ts

| 行 | 组 | 原用例 | 归类 | 状态 | basalt |
|---|---|---|---|---|---|
| 35 | doris (live) | skipped: set EQTS_DORIS_URL to run | 占位 | — |  |

### mysql/test/group-ordinal.test.ts

| 行 | 组 | 原用例 | 归类 | 状态 | basalt |
|---|---|---|---|---|---|
| 17 | mysql: 带参数的分组键 | GROUP BY、ORDER BY 写成序号，SELECT 只绑一份参数 | 不适合：别的方言 | ➖ |  |

### mysql/test/live.test.ts

| 行 | 组 | 原用例 | 归类 | 状态 | basalt |
|---|---|---|---|---|---|
| 22 | mysql (live) | skipped: set EQTS_MYSQL_URLS to run | 占位 | — |  |
| 63 | mysql : detect | reads the server version and max_allowed_packet | 不适合：别的方言 | ➖ |  |
| 73 | mysql : server-side cancellation | kills the statement on the server when the timeout fires or the signal aborts, also inside a transaction | 不适合：别的方言 | ➖ |  |
| 104 | mysql : MySQL.* functions | json predicates and full-text match | 不适合：别的方言 | ➖ |  |

### mysql/test/mariadb.test.ts

| 行 | 组 | 原用例 | 归类 | 状态 | basalt |
|---|---|---|---|---|---|
| 19 | mariadb (live) | skipped: set EQTS_MARIADB_URL to run | 占位 | — |  |
| 49 | mariadb: detect | picks the MariaDB dialect from the server version | 不适合：别的方言 | ➖ |  |

### mysql/test/sql.test.ts

| 行 | 组 | 原用例 | 归类 | 状态 | basalt |
|---|---|---|---|---|---|
| 19 | mysql: SQL text | quotes with backticks and relies on the default LIKE escape | 不适合：别的方言 | ➖ |  |
| 32 | mysql: SQL text | adds a LIMIT when only an offset is given | 不适合：别的方言 | ➖ |  |
| 36 | mysql: SQL text | locks rows for update | 不适合：别的方言 | ➖ |  |
| 47 | mysql: SQL text | renders deletes with a table alias (MySQL 8.0.16+) | 不适合：别的方言 | ➖ |  |
| 56 | mysql: SQL text | renders MySQL.* functions | 不适合：别的方言 | ➖ |  |
| 71 | mysql: SQL text | rejects MySQL.* functions on other dialects when rendering | 不适合：别的方言 | ➖ |  |
| 92 | mysql: JSON edits and jsonSome | renders JSON_SET with a JSON parameter and counts JSON_TABLE rows instead of EXISTS | 不适合：别的方言 | ➖ |  |
| 115 | mysql: query forms | renders REGEXP_LIKE, COLLATE, FOR SHARE and optimizer hints; rejects DISTINCT ON and FOR NO KEY UPDATE | 不适合：别的方言 | ➖ |  |
| 163 | mysql: generated columns and index kinds | renders generated columns and multi-valued (expression) indexes; rejects GIN and partial indexes | 不适合：别的方言 | ➖ |  |
| 189 | mysql: batched writes | splits a bulk insert by the server max_allowed_packet | 不适合：别的方言 | ➖ |  |
| 204 | mysql: batched writes | writes orderBy().limit(n) on a delete as ORDER BY … LIMIT | 不适合：别的方言 | ➖ |  |
| 220 | mysql: code-first DDL | renders CREATE TABLE with MySQL types and AUTO_INCREMENT | 不适合：别的方言 | ➖ |  |
| 228 | mysql: code-first DDL | stores uuids as BINARY(16) and binds them as 16 bytes; unsigned columns get UNSIGNED; native enums are ENUM(…) | 不适合：别的方言 | ➖ |  |
| 240 | mysql: code-first DDL | asks for an explicit dbType when the kind has no database type | 不适合：别的方言 | ➖ |  |
| 255 | mysql: create statements with comments, indexes and foreign keys | renders every statement in order | 不适合：别的方言 | ➖ |  |
| 276 | mysql: rendering by server version | upsert：8.0.19 起用行别名，8.0.18（PolarDB）用 VALUES() | 不适合：别的方言 | ➖ |  |
| 281 | mysql: rendering by server version | 用到更高版本的特性时报出最低版本 | 不适合：别的方言 | ➖ |  |
| 304 | mariadb: SQL text | 没有 MEMBER OF：hasMember 渲染时报不支持，JSON_CONTAINS 照常 | 不适合：别的方言 | ➖ |  |
| 322 | mariadb: SQL text | deletes without a table alias, binds uuids as text, and uses REGEXP and LOCK IN SHARE MODE | 不适合：别的方言 | ➖ |  |

### oracle/test/live.test.ts

| 行 | 组 | 原用例 | 归类 | 状态 | basalt |
|---|---|---|---|---|---|
| 48 | oracle (live) | skipped: set EQTS_ORACLE_URL to run | 占位 | — |  |

### oracle/test/sql.test.ts

| 行 | 组 | 原用例 | 归类 | 状态 | basalt |
|---|---|---|---|---|---|
| 13 | oracle: SQL text | :n 参数、表别名不写 AS、OFFSET … FETCH；日期时间参数写成 TO_TIMESTAMP | 不适合：别的方言 | ➖ |  |
| 29 | oracle: SQL text | 11.2：ROWNUM 包两层分页；条件当值写成 CASE WHEN（23ai 之前没有 SQL 的 BOOLEAN） | 不适合：别的方言 | ➖ |  |
| 56 | oracle: SQL text | 多行插入写成匿名块；upsert 写成 MERGE；经过导航的更新写成多列子查询加 EXISTS | 不适合：别的方言 | ➖ |  |
| 79 | oracle: SQL text | 版本门槛：IDENTITY 要 12.1；LISTAGG(DISTINCT) 要 19 | 不适合：别的方言 | ➖ |  |
| 96 | oracle: SQL text | 建表：NUMBER、VARCHAR2(n CHAR)、TIMESTAMP(3)、BOOLEAN（23ai）、DEFAULT 在 NOT NULL 前 | 不适合：别的方言 | ➖ |  |

### tdengine/test/live.test.ts

| 行 | 组 | 原用例 | 归类 | 状态 | basalt |
|---|---|---|---|---|---|
| 29 | tdengine (live) | skipped: set EQTS_TDENGINE_URL to run | 占位 | — |  |
| 73 | tdengine  | 建表：时间戳主键在第一列、列没有 NOT NULL；值写成字面量 | 不适合：别的方言 | ➖ |  |
| 85 | tdengine  | 条件、排序、分页、计数、聚合、分组 | 不适合：别的方言 | ➖ |  |
| 119 | tdengine  | 同一时间戳再插入就是覆盖给出的列；删除按条件；没有 UPDATE | 不适合：别的方言 | ➖ |  |
| 158 | tdengine  | 读库结构后没有要改的 | 不适合：别的方言 | ➖ |  |

### test/src/analytic.ts

| 行 | 组 | 原用例 | 归类 | 状态 | basalt |
|---|---|---|---|---|---|
| 92 | analytic suite | 条件、排序、分页、计数 | 不适合：别的方言 | ➖ |  |
| 106 | analytic suite | 导航 join、分组聚合、子查询、窗口函数；LEFT JOIN 缺的行是 NULL | 不适合：别的方言 | ➖ |  |
| 158 | analytic suite | 函数：字符串、日期、JSON、条件 | 不适合：别的方言 | ➖ |  |
| 192 | analytic suite | 更新、删除（经过导航时按主键圈定范围） | 不适合：别的方言 | ➖ |  |
| 221 | analytic suite | 建表、写入、读回；读库结构后没有要改的 | 不适合：别的方言 | ➖ |  |
