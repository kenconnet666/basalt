# 数据库驱动和 `std.db`（2026-12-20 设计，待做）

用户 2026-12-20 定：三个驱动各开一个公开仓库，做好驱动，有用的通用部分可以进 `std`：
[basalt-sqlite](https://github.com/kenconnet666/basalt-sqlite)、[basalt-postgres](https://github.com/kenconnet666/basalt-postgres)、[basalt-mysql](https://github.com/kenconnet666/basalt-mysql)（Apache-2.0）。
查询（LINQ）和 SQL 翻译见 [query.md](query.md)（以后的 `basalt-orm` 仓库）。参考仓库在 `C:\code\refs`：`pgx`、`rust-postgres`、`pg.zig`、`go-sql-driver-mysql`、
`mysql_async`、`mysql_common`、`myzql`、`rusqlite`、`zig-sqlite`、`sqlx`、`efcore`、`linq2db`、`npgsql`，`db-docs/` 里有 PG 的协议文档和 SQLite 的 amalgamation（3.50.4）。

## 1. 接法

| | 接法 | 理由 |
|---|---|---|
| SQLite | 直接调 C：官方 amalgamation 的 `sqlite3.c`（放驱动仓库的 `vendor/`），我们的 clang 编、按内容缓存；经 `sqlite3_config` 的钩子（`MALLOC` / `MUTEX` / `LOG`）接上 basalt 的分配器、锁、日志；调用是阻塞的，事件版 `Io` 下放到任务池的阻塞线程 | 用户 2026-12-10 定（build.md 5.1）：几十万行、安全相关 |
| PostgreSQL | 纯 basalt 的线协议 v3，不用 libpq：认证（明文 / md5 / SCRAM-SHA-256）、`SSLRequest` 后 `std.tls`；扩展查询协议、预编译语句名由编译期的 SQL 哈希算好、流水线、二进制结果、`= ANY($1)` 数组参数、连接池、`CancelRequest`、`COPY`、`LISTEN / NOTIFY` | libpq 要拖 OpenSSL / GSS，自带阻塞 IO 和线程，接不进事件版 `Io` 和结构化取消；协议公开稳定 |
| MySQL / MariaDB | 纯 basalt 的协议，不用 libmysqlclient：握手 v10、`caching_sha2_password` / `mysql_native_password`、握手里 TLS 升级；`COM_QUERY` 和 `COM_STMT_PREPARE / EXECUTE`（二进制）；`IN (…)` 按 1、2、4、8… 分档生成语句变体、参数补齐（没有数组参数） | 同上；libmysqlclient 是 GPL、Connector/C 是 LGPL |

有的零件：`std.io.net` 的 `TcpStream`（阻塞和事件两种 `Io`）、`std.tls.Conn.connect`（HTTP 客户端在用）、`std.crypto`（SHA-1 / SHA-2 / HMAC / HKDF、RSA、`kdf`）。
先做 SQLite（整条流水线端到端、测试用 `:memory:` 零依赖），再 PostgreSQL，再 MySQL。

## 2. `std.db` 里放什么、驱动仓库放什么

| 放哪 | 内容 |
|---|---|
| `std.db`（新包，小而稳） | 驱动协议（编译期接口：占位符风格、`connect` / `exec` / `query`、事务、预编译语句、能力表）；行解码（`Row` 的 `#fields` 编译期循环、按位置读）；类型映射的钩子（`db_encode` / `db_decode` / `db_type`，照 `json_parse` / `json_write`）；错误种类（`ConnectionFailed`、`AuthFailed`、`Syntax`、`UniqueViolation`、`ForeignKeyViolation`、`Deadlock`、`Timeout`、`Canceled`，带 SQLSTATE / 原始码）；泛型连接池 `Pool(Conn)`、语句缓存（LRU）、URI 解析、事务助手（`begin` + `errdefer rollback`） |
| `std.crypto` 补缺 | MD5（PG 的 md5 认证）；MySQL `caching_sha2_password` 完整认证要 RSA-OAEP（`pk/rsa.bsl` 已有 RSA，缺 OAEP；多数部署走 TLS，可以先只支持 TLS 下的完整认证） |
| `std.core` 补缺 | 字节序读写（`read_u32_be`、`write_i64_le` 这类；现在只有 `fmt.write_int`）；`Uuid`；`Date` / `Time` / `DateTime` / `Instant`（`std.core.time` 现在只有时钟）；decimal（`d64`…`d512`）和 `big` 已有 |
| 驱动仓库 | 线协议本体、各自的认证、各自的类型编码（PG 的二进制格式、MySQL 的二进制协议）、方言细节、真数据库的测试 |
| `basalt-orm`（以后） | LINQ 的 `translate`、`orm.one / many`、方言渲染器和函数白名单、`Plan(Row)` |

具体的数据库驱动不进 `std`（`std` 保持小，驱动的版本跟着数据库走）。

## 3. 类型映射

机制：每个驱动声明一张“能直接支持的类型表”；用户类型走钩子；编译期按 `Row` 字段类型选编码和解码；**不支持的类型在查询处就是编译错误**，不留到运行时。

| basalt | PostgreSQL（二进制） | MySQL（二进制协议） | SQLite |
|---|---|---|---|
| `bool` | `bool` | `TINYINT(1)` | INTEGER 0/1 |
| `i8` / `i16` / `i32` / `i64` | `int2` / `int2` / `int4` / `int8` | `TINYINT` / `SMALLINT` / `INT` / `BIGINT` | INTEGER |
| `u8` / `u16` / `u32` | `int2` / `int4` / `int8`（PG 无无符号，放大一级） | 对应的 `UNSIGNED` | INTEGER |
| `u64` | `numeric` | `BIGINT UNSIGNED` | INTEGER，超过 `i64` 最大值运行时报错 |
| `f32` / `f64` | `float4` / `float8` | `FLOAT` / `DOUBLE` | REAL |
| `d64`…`d512`（decimal） | `numeric` | `DECIMAL`（文本） | 文本（默认，避免精度丢失） |
| `[]const u8`（文本） | `text` / `varchar` | `VARCHAR` / `TEXT`（`utf8mb4`） | TEXT |
| `Bytes`（字节，与文本区分） | `bytea` | `BLOB` | BLOB |
| `Date` / `Time` / `DateTime`（无时区） | `date` / `time` / `timestamp` | `DATE` / `TIME` / `DATETIME(6)` | 文本 ISO 8601 |
| `Instant`（UTC 时间点） | `timestamptz` | `TIMESTAMP`（连接时区设成 UTC） | ISO 文本（列属性可选整数毫秒） |
| `Uuid` | `uuid` | `BINARY(16)` | BLOB（列属性可选文本） |
| `json.Value` / 可 `json_parse` 的类型 | `jsonb` | `JSON` | TEXT |
| `[]T`（数组） | 原生数组 | 编译错误（或 JSON） | 编译错误（或 JSON） |
| 枚举 | 文本名（或 PG 的 `ENUM`）；`@column(.as = .int)` 存整数 | `ENUM` 或整数 | 文本名或整数 |
| `?T` | `NULL` | `NULL`（二进制协议是 NULL 位图） | `NULL` |
| 值对象（嵌套结构体） | 展开成多列，列名带前缀 | 同 | 同 |

解码规则：
1. **按位置解码**：`Plan(Row)` 的 SQL 里列的顺序就是 `Row` 字段展开后的顺序，不按列名查；
2. **首次执行校验一次**：预编译语句第一次执行时核对服务器返回的列类型和 `Row` 字段（“第 3 列是 text，期望 i64”），以后不再查；
3. 文本和字节的切片只在下一次 `next()` 之前有效，`collect` 时拷进分配器（同 SQLite 的 `sqlite3_column_text`）；
4. 默认规则用列属性覆盖：`@column(.type = .text)`、`@column(.name = "user_name")`、`@column(.time = .unix_ms)`。

用户自己的类型：

```zig
pub const Money = struct {
    cents: i64,
    pub const db_type = db.Kind.int8;                                                  // 占哪种列类型
    pub fn db_encode(self: Money, e: *db.Encoder) !void { try e.int8(self.cents); }
    pub fn db_decode(d: *db.Decoder) !Money { return .{ .cents = try d.int8() }; }
};
```

## 4. 已定（用户 2026-12-20 答的，都按推荐）

做到哪了（2026-12-20）：`std/db/`（`decode`、`parse_text`）已建；`basalt-sqlite`（`Db` / `Stmt`、绑参、解码、事务，SQLite 3.55.0）、`basalt-postgres`（线协议、SCRAM-SHA-256、简单查询，对 PG 19 实测）、`basalt-mysql`（协议、native / caching_sha2 快速认证、文本查询，对 MySQL 9.7 实测）都能连、能查、能解码成结构体；TLS、连接池、日期时间、Uuid 后来都做了；**类型钩子做了（2026-12-20，用户定约定）**：用户自己的类型写 `pub const DbType = i64;`（库里存什么，标量类型）、`pub fn to_db(self) DbType`（写：`query.value_of` 认）、`pub fn from_db(x: DbType) Self` 或 `!Self`（读：`std.db.read_column` 认；没有失败路径的不用写 `!`），可选的 `?Self` 的 NULL 是 null、不进钩子，单列的结果也走钩子，SQLite / PG / MySQL 都测过；语句缓存（三个库都做，用户 2026-12-21 定）在做，MySQL 要实现二进制预备语句协议。

1. `std.db` 现在就开：先在本仓库建最小的（协议接口、`Row` 解码、错误种类、类型钩子），用 SQLite 驱动验证形状，再长出 PG 和 MySQL；
2. `std.core` 补的零件：`Date` / `DateTime` / `Instant` 放 `std/core/time/`，`Uuid` 和字节序读写放新建的 `std/core/bytes/`，放不下的再议；
3. SQLite 的时间默认存 ISO 8601 文本（可读、好调试，和 PG / MySQL 的行为一致），列属性可以改成整数毫秒。

待查：LINQ 里对 `?T` 取字段（left join 要用）怎么传播 null——用户要先看 C# 的 LINQ 和 EasyQuery-TS 各是什么行为再定。
