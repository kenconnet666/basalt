//! 测试入口。

test {
    _ = @import("orm/orm.zig");
    _ = @import("orm/sql.zig");
    _ = @import("orm/postgres.zig");
    _ = @import("orm/schema.zig");
    _ = @import("orm/chain.zig");
    _ = @import("orm/table.zig");
    _ = @import("router.zig");
}
