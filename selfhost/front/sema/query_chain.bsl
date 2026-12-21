//*
链式的查询（用户 2026-12-21 定：去掉 from … select，改成 easy-query-ts 式的链；方案 B：编译器翻译调用链）。
SQL 数据源上的子句方法拼成一个查询（ast.Query），照旧交给 query_sql 翻成节点树：

    db.from(User).where(|u| => u.age > n).order_by(|u| => u.name).select(|u| => .{ .id = u.id }).to_list()
    ⇒ (from u in db.from(User) where u.age > n orderby u.name select .{ .id = u.id }).to_list()

子句方法：where（group_by 以后是 HAVING）、order_by / order_by_desc（开始排序）、then_by / then_by_desc（再加一个键）、
join / left_join / right_join(另一个源, |u, p| => u.x == p.y)、cross_join(另一个源)（每一对；条件写在后面的 where，下一个 lambda 多一个参数）、group_by(|u| => 键)（后面的 lambda 的参数是分组 g）、select（最后一个）。
lambda 的参数就是范围变量：里面是真的实体类型、原生的运算符；同一条查询里名字要一样（自己定的：翻译按名字认范围变量，
不一样的名字没有好处、只让翻译和 LSP 的跳转变复杂）。链里子句方法以外的（take、with_deleted、to_list……）是运行时的方法，
接在拼好的查询值上。lambda 里写在关系上的链（u.posts.where(…).select(…)：嵌套投影）、另一个数据源上的链
（x in db.from(E)….select(…)：子查询）也一样拼。
*//

import std.core.mem;
import std.core.collections.{RawList};
import basalt.syntax.ast;

pub fn is_clause_method(name: []const u8) bool {
    return name == "where" or name == "order_by" or name == "order_by_desc" or name == "then_by" or name == "then_by_desc" or
        name == "select" or name == "join" or name == "left_join" or name == "right_join" or name == "cross_join" or name == "group_by";
}

// 链上的一个子句方法的调用
const Link = struct { name: []const u8, name_span: ast.Span, args: []*ast.Node, span: ast.Span };

// n 是链最外面的子句方法调用：整条链的根是 SQL 数据源时改写成查询（n.data 换成 .query）、给 true；不是给 false（照普通的方法调用查）
pub fn chain_to_query(b: *Body, n: *ast.Node) bool {
    var links = RawList(Link){};
    defer links.deinit(b.al());
    const root = collect(b, n, &links);
    if (links.items.len == 0) return false;
    if (!is_sql_root(b, root)) return false;
    rewrite(b, n, root, links.items, &.{});
    return true;
}

// 从外往里收集子句方法的调用（links 按写的先后：里面的在前），给链的根
fn collect(b: *Body, n: *ast.Node, links: *RawList(Link)) *ast.Node {
    var cur = n;
    while (cur.data == .call) {
        const c = cur.data.call;
        if (c.callee.data != .field) break;
        const f = c.callee.data.field;
        if (!is_clause_method(f.name)) break;
        if (f.name == "select" and links.items.len != 0) break; // (….select(…)).where(…)：里面那条查询是派生表，当根
        links.push(b.al(), .{ .name = f.name, .name_span = f.name_span, .args = c.args, .span = cur.span });
        cur = f.base;
    }
    var i: usize = 0;
    var j = links.items.len;
    while (i + 1 < j) {
        j -= 1;
        const t = links.items[i];
        links.items[i] = links.items[j];
        links.items[j] = t;
        i += 1;
    }
    return cur;
}

// 根是 SQL 数据源（类型带 Entity 和 run_query：db.from(User)、局部变量里的 query.Source(User){}、它们的字段）。
// 先看写法再查类型：模块里的函数（query.select(…)）、类型的名字不当根（查成值会报错）
fn is_sql_root(b: *Body, root: *ast.Node) bool {
    if (!root_shape(b, root)) return false;
    const t = check(b, root, null).ty;
    return !is_err(t) and is_sql_source(b, t);
}

// 写法上像数据源：局部变量（和它的字段）、db.from(E)、源或查询上返回同类的方法（.take(2)、.skipping(…)）、另一条链（派生表）
fn root_shape(b: *Body, n: *ast.Node) bool {
    return switch (n.data) {
        .ident => |nm| b.find_local(nm) != null,
        .field => |f| root_shape(b, f.base),
        .call => |c| c.callee.data == .field and (is_clause_method(c.callee.data.field.name) or is_source_method(c.callee.data.field.name)) and root_shape(b, c.callee.data.field.base),
        .query => true,
        else => false,
    };
}

// 把链改写成查询放进 n；outer 是外层查询的范围变量（嵌套的链：u.posts.where(…) 的根是外层的变量上的关系，不查类型）
fn rewrite(b: *Body, n: *ast.Node, root: *ast.Node, links: []const Link, outer: []const []const u8) void {
    var clauses = RawList(ast.QueryClause){};
    clauses.push(b.al(), .{ .kind = .from, .expr = root, .span = root.span });
    var names = RawList([]const u8){}; // 现在的范围变量（第一个 lambda 定下；join 以后多一个；group_by 以后是分组 g）
    defer names.deinit(b.al());
    var named = false;
    var keys = RawList(ast.OrderKey){}; // 正在攒的排序键（order_by 开始、then_by 接着）
    var order_at: ?usize = null;
    var group_at: ?usize = null; // group_by 的子句：分组变量的名字等下一个 lambda 定
    var sel: ?*ast.Node = null;
    var sel_span = n.span;
    var failed = false;
    var cross_at: ?usize = null; // cross_join 的子句：变量的名字等下一个 lambda 的最后一个参数定
    for l in links {
        if (sel != null) {
            rep(b, "S002", l.name_span, $"'select' ends a query: put '{l.name}' before it");
            failed = true;
            break;
        }
        if (l.name == "cross_join") {
            if (l.args.len != 1 or cross_at != null) {
                rep(b, "S002", l.name_span, $"'cross_join' takes another source");
                failed = true;
                break;
            }
            cross_at = clauses.items.len;
            clauses.push(b.al(), .{ .kind = .from, .expr = l.args[0], .span = l.span });
            continue;
        }
        const is_join = l.name == "join" or l.name == "left_join" or l.name == "right_join";
        const want_args: usize = if (is_join) 2 else 1;
        if (l.args.len != want_args or l.args[want_args - 1].data != .lambda) {
            const shape = if (is_join) "(another source, |a, b| => a.x == b.y)" else "(|x| => …)";
            rep(b, "S002", l.name_span, $"'{l.name}' takes {shape}");
            failed = true;
            break;
        }
        const lam = l.args[want_args - 1].data.lambda;
        const body = lam.body ?? {
            failed = true;
            break;
        };
        // lambda 的参数：第一个 lambda 定下范围变量的名字；group_by 后面第一个定分组的名字；join 多出最后一个
        const extra: usize = if (is_join or cross_at != null) 1 else 0;
        if (lam.params.len != names.items.len + extra and named) {
            rep(b, "S002", l.args[want_args - 1].span, $"this lambda takes {names.items.len + extra} parameter(s): the query's range variables{if (is_join) " and the joined one" else ""}");
            failed = true;
            break;
        }
        if (!named) {
            if (lam.params.len != 1 + extra and group_at == null) {
                rep(b, "S002", l.args[want_args - 1].span, $"this lambda takes {1 + extra} parameter(s)");
                failed = true;
                break;
            }
            const p0 = lam.params[0].pattern;
            names.push(b.al(), p0.name);
            if (group_at) |gi| {
                clauses.items[gi].name = p0.name;
                clauses.items[gi].name_span = p0.span;
            } else {
                clauses.items[0].name = p0.name;
                clauses.items[0].name_span = p0.span;
            }
            named = true;
            if (cross_at) |ci| { // 第一个 lambda 前面就 cross_join 了：第二个参数是连进来的变量
                const p = lam.params[lam.params.len - 1].pattern;
                clauses.items[ci].name = p.name;
                clauses.items[ci].name_span = p.span;
                names.push(b.al(), p.name);
                cross_at = null;
            }
        } else {
            for nm, k in names.items, [0..) {
                if (lam.params[k].pattern.name != nm) {
                    rep(b, "S002", lam.params[k].pattern.span, $"the lambdas of one query name the range variable the same: '{nm}'");
                    failed = true;
                }
            }
            if (failed) break;
            if (cross_at) |ci| { // cross_join 以后第一个 lambda：最后一个参数是连进来的变量
                const p = lam.params[lam.params.len - 1].pattern;
                clauses.items[ci].name = p.name;
                clauses.items[ci].name_span = p.span;
                names.push(b.al(), p.name);
                cross_at = null;
            }
        }
        var scope = RawList([]const u8){};
        defer scope.deinit(b.al());
        scope.append_slice(b.al(), outer);
        for p in lam.params { scope.push(b.al(), p.pattern.name); }
        nest_chains(b, body, scope.items);
        if (l.name != "then_by" and l.name != "then_by_desc") {
            if (order_at) |oi| {
                clauses.items[oi].keys = keys.to_owned_slice(b.al());
                keys = .{};
                order_at = null;
            }
        }
        if (l.name == "where") {
            clauses.push(b.al(), .{ .kind = .where, .expr = body, .span = l.span });
        } else if (l.name == "order_by" or l.name == "order_by_desc") {
            order_at = clauses.items.len;
            clauses.push(b.al(), .{ .kind = .orderby, .span = l.span });
            keys.push(b.al(), .{ .expr = body, .desc = l.name == "order_by_desc" });
        } else if (l.name == "then_by" or l.name == "then_by_desc") {
            if (order_at == null) {
                rep(b, "S002", l.name_span, $"'{l.name}' adds a key to an 'order_by' right before it");
                failed = true;
                break;
            }
            keys.push(b.al(), .{ .expr = body, .desc = l.name == "then_by_desc" });
        } else if (is_join) {
            const p = lam.params[lam.params.len - 1].pattern;
            if (body.data != .binary or body.data.binary.op != .eq_eq) {
                rep(b, "S002", body.span, $"a join's condition is one equality 'a.x == b.y' (more conditions go in a 'where')");
                failed = true;
                break;
            }
            const kind: ast.ClauseKind = if (l.name == "left_join") .left_join else if (l.name == "right_join") .right_join else .join;
            clauses.push(b.al(), .{ .kind = kind, .name = p.name, .name_span = p.span, .expr = l.args[0], .key_l = body.data.binary.lhs, .key_r = body.data.binary.rhs, .span = l.span });
            names.push(b.al(), p.name);
        } else if (l.name == "group_by") {
            const v = mk_ident(b, names.items[0], lam.params[0].pattern.span);
            group_at = clauses.items.len;
            clauses.push(b.al(), .{ .kind = .group, .expr = v, .key_l = body, .span = l.span });
            names.items = names.items[0..0]; // 后面的 lambda 的参数是分组 g，名字由第一个 lambda 定
            named = false;
        } else if (l.name == "select") {
            sel = body;
            sel_span = l.span;
        }
    }
    if (order_at) |oi| clauses.items[oi].keys = keys.to_owned_slice(b.al());
    if (group_at != null and !named and !failed) {
        rep(b, "S002", n.span, $"after 'group_by' write a 'select(|g| => …)' (g.key, g.count(), g.sum(|x| => …))");
        failed = true;
    }
    if (failed) {
        n.data = .error_node;
        return;
    }
    // 没写 select：选整个范围变量
    const s = sel ?? mk_ident(b, if (names.items.len != 0) names.items[0] else "it", n.span);
    if (names.items.len == 0) {
        clauses.items[0].name = "it";
    }
    const q = mem.create(b.al(), ast.Query);
    q.* = .{ .clauses = clauses.to_owned_slice(b.al()), .select = s, .select_span = sel_span };
    n.data = .{ .query = q };
}

// lambda 体里的链：外层范围变量上的关系（u.posts.where(…).select(…)：嵌套投影）、另一个 SQL 数据源（子查询）上的，改写成查询
fn nest_chains(b: *Body, n: *ast.Node, scope: []const []const u8) void {
    if (n.data == .call and n.data.call.callee.data == .field and is_clause_method(n.data.call.callee.data.field.name)) {
        var links = RawList(Link){};
        defer links.deinit(b.al());
        const root = collect(b, n, &links);
        if (rooted_in(root, scope) or (!mentions(b, root, scope) and is_sql_root(b, root))) {
            rewrite(b, n, root, links.items, scope);
            return;
        }
    }
    if (n.data == .lambda) { // 里层的 lambda（any(|p| => …)）：它的参数也算
        var inner = RawList([]const u8){};
        defer inner.deinit(b.al());
        inner.append_slice(b.al(), scope);
        for p in n.data.lambda.params { inner.push(b.al(), p.pattern.name); }
        if (n.data.lambda.body) |body| nest_chains(b, body, inner.items);
        return;
    }
    var kids = RawList(*ast.Node){};
    defer kids.deinit(b.al());
    ast.children(b.al(), n, &kids);
    for k in kids.items { nest_chains(b, k, scope); }
}

// u.posts、u.company.members：链从一个范围变量起
fn rooted_in(n: *ast.Node, scope: []const []const u8) bool {
    var cur = n;
    while (cur.data == .field) cur = cur.data.field.base;
    if (cur.data != .ident or cur == n) return false;
    for s in scope {
        if (s == cur.data.ident) return true;
    }
    return false;
}

// 子树里用到了范围变量（这样的根不能单独查类型）
fn mentions(b: *Body, n: *ast.Node, scope: []const []const u8) bool {
    if (n.data == .ident) {
        for s in scope {
            if (s == n.data.ident) return true;
        }
        return false;
    }
    var kids = RawList(*ast.Node){};
    defer kids.deinit(b.al());
    ast.children(b.al(), n, &kids);
    for k in kids.items {
        if (mentions(b, k, scope)) return true;
    }
    return false;
}

fn mk_ident(b: *Body, name: []const u8, at: ast.Span) *ast.Node {
    const x = mem.create(b.al(), ast.Node);
    x.* = .{ .span = .{ .begin = at.begin, .end = at.begin }, .data = .{ .ident = name } };
    return x;
}
