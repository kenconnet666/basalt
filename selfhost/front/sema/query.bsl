//*
查询的值（用户 2026-12-21 定：去掉 from … select 的写法；查询只由链式的写法拼出来，query_chain.bsl）：SQL 数据源上的查询翻成节点树
（query_sql.bsl）。内存里的数据处理是 std.core.seq 的链。
*//

import basalt.syntax.ast;
import .hir;

// 数据源的写法：名字、字段，或者 源.skipping("…")（这张表上关掉拦截器，可以连着写）
pub fn is_source_expr(e: *ast.Node) bool {
    return switch (e.data) {
        .ident, .field => true,
        // users.skipping(…)、(from p in posts … select …).take(2) / .skip(n) / .distinct_rows()……：SQL 源、查询上返回同类的方法（类型再由调用处查）
        .call => |c| c.callee.data == .field and is_source_method(c.callee.data.field.name) and (c.callee.data.field.base.data == .query or is_source_expr(c.callee.data.field.base)),
        else => false,
    };
}

// basalt-query 的 Src / Query 上返回同类源的方法（当 from 的源时认）
pub fn is_source_method(name: []const u8) bool {
    const names = [_][]const u8{ "from", "skipping", "take", "skip", "distinct_rows", "with_deleted", "no_interceptor", "use_interceptor", "with_interceptors", "union_all", "union_distinct" };
    return names[0..].contains(name);
}

// e 是不是一条 SQL 源上的查询（它自己的 from 是 SQL 源）：外层查询的数据源（派生表）
fn is_sql_query(b: *Body, e: *ast.Node) bool {
    const iq = e.data.query;
    if (iq.clauses.len == 0 or iq.clauses[0].kind != .from) return false;
    const src = iq.clauses[0].expr ?? return false;
    if (src.data == .query) return is_sql_query(b, src);
    if (!is_source_expr(src)) return false;
    const t = check(b, src, null).ty;
    return !is_err(t) and is_sql_source(b, t);
}

// 查询的值：链式查询（query_chain.bsl 拼的）翻成 SQL 的节点树（query_sql.bsl）
pub fn query_value(b: *Body, n: *ast.Node, q: *const ast.Query) *hir.Expr {
    if (q.clauses.len != 0 and q.clauses[0].kind == .from) { // 数据源是 SQL 的（带 Entity 和 run_query）：不展开成循环，翻成节点树（query_sql.bsl）
        if (q.clauses[0].expr) |e| {
            // from t in (from p in posts select …)：内层查询的值（basalt-query 的 Query）也带 Entity 和 run_query，当派生表
            if (is_source_expr(e) or (e.data == .query and is_sql_query(b, e))) {
                const t = check(b, e, null).ty;
                if (!is_err(t) and is_sql_source(b, t)) return query_sql(b, n, q);
            }
        }
    }
    rep(b, "S002", n.span, $"a query runs on a SQL source (db.from(E), query.Source(E){{}}): in memory, chain std.core.seq (items(xs).filter(…).map(…))");
    return error_expr(b, n.span);
}
