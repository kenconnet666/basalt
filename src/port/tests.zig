//! 移植的 easy-query-ts 单元测试（分类、分批和逐条状态见 docs/tests.md）。
//! 一个文件对应原版的一组：suite.ts 的一个 describe，或 packages/test/test 下的一个文件。

test {
    _ = @import("fixture.zig");
    _ = @import("column_types.zig");
    _ = @import("json.zig");
    _ = @import("embed.zig");
    _ = @import("variants.zig");
    _ = @import("runtime.zig");
    _ = @import("ddl.zig");
    _ = @import("filter_search.zig");
    _ = @import("table_mapping.zig");
    _ = @import("queries.zig");
    _ = @import("writes.zig");
    _ = @import("interceptors.zig");
    _ = @import("relations.zig");
    _ = @import("saves.zig");
    _ = @import("transactions.zig");
    _ = @import("column_rules.zig");
    _ = @import("joins.zig");
    _ = @import("keys.zig");
    _ = @import("tree.zig");
    _ = @import("scope.zig");
    _ = @import("tenant.zig");
    _ = @import("toggles.zig");
    _ = @import("table.zig");
    _ = @import("filter_by.zig");
    _ = @import("sql_text.zig");
    _ = @import("write_regressions.zig");
    _ = @import("functions.zig");
    _ = @import("dialect.zig");
    _ = @import("aggregates.zig");
    _ = @import("views.zig");
    _ = @import("pg_functions.zig");
    _ = @import("one_of_many.zig");
    _ = @import("path.zig");
    _ = @import("relation_rules.zig");
    _ = @import("subqueries.zig");
    _ = @import("group_join.zig");
    _ = @import("fill.zig");
    _ = @import("changes.zig");
    _ = @import("guards.zig");
    _ = @import("write_events.zig");
    _ = @import("bulk.zig");
}
