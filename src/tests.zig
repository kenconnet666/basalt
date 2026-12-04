//! 测试入口。也是 refgen 拿实体的地方（tools/refgen.zig）。

/// ORM 自己的测试实体
pub const schema = @import("orm/schema.zig");
/// 移植的 easy-query-ts 测试的实体（docs/tests.md）
pub const port = @import("port/fixture.zig");
/// refgen 用（关系可不可空）
pub const orm = @import("orm/orm.zig");

test {
    _ = @import("orm/orm.zig");
    _ = @import("orm/types.zig");
    _ = @import("orm/crypto.zig");
    _ = @import("orm/exec.zig");
    _ = @import("orm/ddl.zig");
    _ = @import("orm/sql.zig");
    _ = @import("orm/postgres.zig");
    _ = @import("orm/schema.zig");
    _ = @import("orm/chain.zig");
    _ = @import("orm/dynamic.zig");
    _ = @import("http/server.zig");
    _ = @import("http/response.zig");
    _ = @import("http/router.zig");
    _ = @import("jsonc.zig");
    _ = @import("typed.zig");
    _ = @import("port/tests.zig");
}