//! 测试入口。

test {
    _ = @import("orm/orm.zig");
    _ = @import("orm/types.zig");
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
}