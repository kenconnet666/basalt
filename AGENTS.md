# basalt

Zig 写的后端服务器和 ORM。

## 用户定的

2026-12-03：
- 做 Zig 的后端服务器和 ORM，**独立仓库、独立项目**（不放在 zig-world 里）；zig-world 以后可以拿它当服务端。
- 名字叫 **basalt**；仓库在 `C:\code\basalt`，**GitHub 公开仓库**（kenconnet666/basalt，Apache-2.0，同 zig-world）。
- 做法：先学本机的 Zig skill，多做 DSL 的研究和实验，再和用户讨论设计（给出不同的建议让用户挑）；
  不只参考 easy-query，可以主动克隆其他参考项目。
- 查询 DSL：第一版的几种写法都不满意，照 easy-query-ts 的语法做；**优先选代码提示好的方案**，只要是合法的 Zig 就行，
  必要时可以改 ZLS 或做插件，能直接支持补全更好。
- 代码生成的表引用进仓库；只留链式写法（第一版删掉）。
- 开发和实库测试的数据库建在 WSL 的 Docker 里：PostgreSQL 和 MySQL。
- 先做正式核心（编译期和运行期共用的规划器 + MySQL 方言），再做驱动。
- PG 驱动用 pg.zig（karlseguin/pg.zig，MIT），**当依赖用**（`build.zig.zon` 锁定提交），不复制进仓库。
- **目前只做 PG**。将来要 MySQL 时走纯 Zig（myzql，MIT）；官方 C 驱动是 GPL / LGPL，不用。
  自己定的：已有的 MySQL 方言代码和它的测试留着（现在不费事），新功能不再要求 MySQL；哪天维护它开始费事了就删掉。
- 拦截器按推荐做：运行期的值（租户、当前用户）来自执行器的上下文（`db.with(ctx)`），规则写在实体上；
  乐观锁改到 0 行报错；锁行用查询链上的 `forUpdate()`；`afterCommit` 不做（见 docs/dsl.md 第 6 节）。
- 动态查询按推荐做：`sortBy` 编译期备好候选、运行期按键挑；通用表格请求照 easy-query-ts 的 `table(request)`（同一套请求格式，
  走运行期规划器）；严格模式、每页上限 2000（见 docs/dsl.md 第 7 节）。
- HTTP 服务按推荐做：`std.http.Server` + `std.Io`（不加依赖）；`App` + 自己声明的请求上下文 `Ctx.init` + 按类型注入的提取器；
  分组上的中间件编译期展开；错误体用 RFC 9457 problem+json（见 docs/dsl.md 第 8 节）。
- 派生表 / CTE：先把常见用途做成专门写法（perGroup、descendantsOf / ancestorsOf、分组查询的 count / toPage），
  通用的派生表 / CTE / union 等用到时按代码生成做；不做没有补全的编译期造引用（见 docs/dsl.md 第 9 节）。
- 数据权限规则写在实体上（值来自执行器上下文，`without(.data_scope)` 关掉）；审计是上下文类型上的 `onWrite` 钩子，
  同一个事务里写审计表（见 docs/dsl.md 第 10 节）。
- JSON 和 zig-world 一样用强类型的：按 Zig 类型严格解码（报错带路径和行列号）、写回、从类型生成 JSON Schema。
  自己定的：直接移植 zig-world 的 `src/core/data/jsonc.zig`、`typed.zig`（同一作者、同一许可），放在 `src/`，文件头写明提交；不用 `std.json.Value`。
- 把 easy-query-ts 的单元测试全部过一遍，分成移植的、不适合的、这边新增的三类，一边移植测试一边做新功能；规划完按推荐做（见 docs/tests.md）。

2026-12-04：
- 「把没做的做完」：通用的派生表 / CTE / union 按上面定的代码生成做了（派生实体 `pub const derived`，见 docs/dsl.md 第 9 节），后做的用例一起移植完。

下面标“自己定的”是自己做的决定，理由写在旁边。

## 现状

ORM 的正式核心和 PG 驱动做完了，在 `src/orm/`：
`orm.zig`（实体声明、元数据、值、IR）、`types.zig`（列类型：时刻、日期、定点小数、uuid、数组、JSON、枚举的编解码约定）、`crypto.zig`（列加密：AES / SM4、可分段搜索、密钥表）、`exec.zig`（执行器的包装：观察、只读、读写分离）、`ddl.zig`（建表、同步、迁移、由库生成实体）、`sql.zig`（编译期和运行期共用的规划器 + PG / MySQL 方言）、`chain.zig`（链式前端）、`dynamic.zig`（动态查询：sortBy 的排序参数、table 的请求解析和运行期拼条件）、
`postgres.zig`（pg.zig 上的执行器和事务 / 保存点，接口写在文件开头）、`testing.zig`（假执行器、SQL 断言）；工具（补全 / 报错 / 实库检查、生成引用）在 `tools/`。结论和待用户定的选项见
[docs/dsl.md](docs/dsl.md)，和 easy-query-ts 逐项对照的功能清单见 [docs/parity.md](docs/parity.md)，
移植 easy-query-ts 单元测试的分类、分批和逐条状态见 [docs/tests.md](docs/tests.md)：移植的测试在 `src/port/`，
`fixture.zig` 照原版的 fixture.ts（实体、种子、共用的连接池），`refs.zig` 也由 `zig build gen-refs` 生成；每个用例前一行注释写原位置。
做完一批：tests.md 的状态和「已移植」、parity.md 对应的项一起改。

HTTP 服务在 `src/http/`：`server.zig`（连接循环、限额、停机）、`router.zig`（路由表、分组、中间件、参数注入）、`response.zig`（响应、problem+json）；
强类型 JSON 是 `src/jsonc.zig`、`src/typed.zig`；给应用 import 的入口是 `src/basalt.zig`（模块名 `basalt`）。
示例应用 `examples/notes/`：`zig build notes -- 端口` 跑，集成测试在 `zig build test-sql` 里。

测试的实体和生成的引用（`schema.zig`、`refs.zig`）和 ORM 放在一起（自己定的：生成的引用按相对路径 import，
等做成给 zig-world 用的包时再改成具名模块；示例应用暂时借用这里的 Folder / Note）。
补全探针 `src/completion.zig`、报错用例 `src/compile_errors.zig` 放在 `src/` 下：用例单独编译时模块根是它所在的目录。

数据库：`db.sh`（PG 17.11 在 45432、MySQL 8.4.11 在 43306，库名 `basalt`，密码和连接串在不提交的 `.local/db.env`）。
启动：`wsl -d Debian --cd C:\code\basalt -e bash db.sh up -d --wait`（容器 `restart: unless-stopped`，Docker 起来就起来）。
`zig build test-sql`：实库执行的测试（连接串从 `.local/db.env` 读，表建在每次重建的 `basalt_it` schema，移植的测试在 `basalt_port`）+ 两个库上逐句 PREPARE。

加公开写法时同时加补全探针（`src/completion.zig`）和常见写错的报错用例（`src/compile_errors.zig`，放在 src 下：用例单独编译时模块根是它所在的目录，要能 import 到 src 下的所有文件），
`zig build test-all` 一起跑（自己定的：用户要求优先补全，补全不出来的写法不收）。

## 参考

- easy-query（Java）：`C:\Users\lionheart\IdeaProjects\easy-query`；easy-query-ts：`C:\Users\lionheart\IdeaProjects\easy-query-ts`
  （设计见其 `docs/decisions/0002-ts-design.md`、`0003-extension-points.md`，语法树 `packages/core/src/ast.ts`）。
  思路：实体 + 导航、隐式 join / 子查询、对象树结果（include 是第二条查询，不做 JSON 聚合）、拦截器、方言。
- `C:\Users\lionheart\IdeaProjects\orm-references`：jOOQ、querydsl、jimmer、easy-query 官方仓库和文档。
- `C:\code\refs\`（2026-12-03 浅克隆）：
  - Zig：`fridge`（SQLite 查询构建器，0.17.1）、`jetquery`（编译期生成 SQL，0.15）、`zig-sqlite`（编译期检查绑定参数，0.17）、
    `pg.zig`、`myzql`（纯 Zig 的 PG / MySQL 协议）、`http.zig`、`tokamak`（依赖注入 + 路由，0.17.1）、`zzz`、`zio`（std.Io 的异步实现，Windows 上是 IOCP）。
  - 其他语言：`drizzle-orm`、`kysely`、`diesel`、`sqlx`、`sea-query`、`ecto`、`jet`（Go）、`sqlc`、`toasty`、`Exposed`、`axum`。

## 约定

- 和用户用中文沟通。提交说明、代码注释（含 `///`、`//!`）、文档、测试名用中文；标识符、文件名、报错和日志用英文。
- **Zig 0.17.1**（自己定的：和 zig-world 一致，zig-world 能直接引用）。写 Zig 前看 skill `zig-0.17`，标准库以 `C:\code\refs\zig-0.17.1` 为准。
  `zig.exe` 在 `%LOCALAPPDATA%\zig\0.17.1\zig.exe`。开发构建用自带后端（`.use_llvm = false, .use_lld = false`），不走安装步骤。
- 工作区用 `mat` MCP（搜索、批量读改、pwsh）。mat 的项目根跟着会话目录走（靠 my-workbench 插件告诉它）；`mat_info` 看当前的根目录，不对时用绝对路径。
- 先弄清现状再动手，参考成熟实现，查源码不凭印象；修根因。大的架构取舍、公共接口先给方案等用户定。
- “用户定”只写用户自己说过的；自己做的决定写“自己定的”并写理由。
- 一个文件把一个组件讲完；文件夹里少于 3 个文件时合并或上提。测试写在文件末尾。
- 说完成之前要实际跑过；性能结论记数字。文档只留结论，被取代的内容改写原处；整理和功能分开提交；做到一个阶段就提交推送。
- 第三方代码：优先移植成 Zig（文件头写明来源、提交、许可）；已经是 Zig 的成熟库由用户定是否当依赖（pg.zig 已定）；
  只读参考放 `C:\code\refs`，不进仓库。不用 GPL / LGPL。
