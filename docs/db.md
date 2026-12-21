# 数据库驱动

用户 2026-12-20 定三个驱动做成公开仓库；2026-12-21 定把三个驱动仓库和原来的 `std.db` 并成一个仓库
[basalt-sql-drive](https://github.com/kenconnet666/basalt-sql-drive)：一个工作区、四个包——`sql`（统一抽象：驱动契约 `sql.Conn`、参数值、按位置解码成结构体和类型钩子、
连接串的公共部分、连接池）和具体的驱动 `sqlite`（直接调 C 的 amalgamation）、`postgres`、`mysql`（纯 basalt 的线协议）。设计和类型映射在那个仓库的 `docs/design.md`。
查询（LINQ）和 SQL 翻译在 [basalt-query](https://github.com/kenconnet666/basalt-query)，它的核心包照 `sql.Conn` 写泛型执行，见 [query.md](query.md)。

`std` 里不再有数据库的东西（驱动的版本跟着数据库走，`std` 保持小）。驱动用到、又是通用的零件留在 `std`：
`std.core.time`（`Date` / `DateTime` / `Instant`）、`std.core.bytes`（`Uuid`、字节序读写）、`std.core.text.url`（URL 解析）、`std.crypto`（SHA-1 / SHA-2 / HMAC / PBKDF2 / MD5 / RSA-OAEP）、
`std.tls`、`std.io.net`。
