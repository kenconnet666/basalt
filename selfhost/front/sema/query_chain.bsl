//*
链式的查询（用户 2026-12-21 定：去掉 from … select，改成 easy-query-ts 式的链；方案 B：编译器翻译调用链）。
SQL 数据源上的子句方法拼成一个查询（ast.Query），照旧交给 query_sql 翻成节点树：

    db.from(User).where(|u| => u.age > n).order_by(|u| => u.name).select(|u| => .{ .id = u.id }).to_list()
    ⇒ 一个查询（源 db.from(User)、where、orderby 两步、select）的值上调 .to_list()

子句方法：where（group_by 以后是 HAVING）、order_by / order_by_desc（开始排序）、then_by / then_by_desc（再加一个键；一次写几个键：order_by(|x| => .{ x.a, x.b })，同 group_by 的写法）、
join / left_join / right_join(另一个源, |u, p| => u.x == p.y)、cross_join(另一个源)（每一对；条件写在后面的 where，下一个 lambda 多一个参数）、group_by(|u| => 键)（后面的 lambda 的参数是分组 g）、select。
select 后面再接子句是派生表（在投影的结果上再查：(….select(…)).where(…)）。
lambda 的参数就是范围变量：里面是真的实体类型、原生的运算符；同一条查询里名字要一样（自己定的：翻译按名字认范围变量，
不一样的名字没有好处、只让翻译和 LSP 的跳转变复杂）。链里子句方法以外的（take、with_deleted、to_list……）是运行时的方法，
接在拼好的查询值上：修饰（where_key、with_deleted、no_interceptor……）写在子句中间也行（同 easy-query：whereKey 写在哪都行），
编译器收起来、按写的先后接在拼好的查询后面；take、skip、去重会定下留哪几行，后面再写的子句对着留下的那几行：
db.from(P).take(10).where(…) 是先取十行再筛（派生表），和内存里、和先存成变量再写的一样（2026-12-22 改的，自己定的：以前照 easy-query 是先筛再取）；数据源上直接写出口或修饰（db.from(User).count()、db.from(User).where_key(1).first()）是整行的查询。lambda 里写在关系上的链（u.posts.where(…).select(…)：嵌套投影）、另一个数据源上的链
（x in db.from(E)….select(…)：子查询）也一样拼。
语法树是只读的（几份分析、泛型的几个实例共用）：拼出来的是新节点，子句的 lambda 体先拷一份、在拷的上面改写里面的链；
原来的节点改写成了什么记在最外层的 Body 上（rewrites），同一处查几遍用同一份。
*//

import std.core.mem;
import std.core.fmt;
import std.core.collections.{RawList, HashMap};
import std.core.text.{Nearest, same_loosely};
import basalt.syntax.ast;
import .code_index.{index_builtin, index_decl};
import .hir;

pub fn is_clause_method(name: []const u8) bool {
    return name == "where"
        or name == "order_by"
        or name == "order_by_desc"
        or name == "then_by"
        or name == "then_by_desc" or
        name == "select"
        or name == "join"
        or name == "left_join"
        or name == "right_join"
        or name == "cross_join"
        or name == "group_by";
}

// 悬停里的说明
pub fn clause_doc(name: []const u8) []const u8 {
    if (name == "where")
        return "where(|x| => condition): keep the rows that match (WHERE; after group_by it filters the groups, HAVING)";
    if (name == "order_by")
        return "order_by(|x| => key): sort by a key, ascending (several at once: .{ x.a, x.b }; then_by adds more)";
    if (name == "order_by_desc")
        return "order_by_desc(|x| => key): sort by a key, descending (several at once: .{ x.a, x.b }; then_by adds more)";
    if (name == "then_by") return "then_by(|x| => key): the next key of the 'order_by' before it, ascending";
    if (name == "then_by_desc") return "then_by_desc(|x| => key): the next key of the 'order_by' before it, descending";
    if (name == "select")
        return "select(|x| => value): what each row of the result is (a column, .{ … }, or the whole row without a select)";
    if (name == "join")
        return "join(source, |a, b| => a.x == b.y): the rows of both that match (INNER JOIN); later lambdas take both";
    if (name == "left_join")
        return "left_join(source, |a, b| => a.x == b.y): every row before it, with the matching row or null (LEFT JOIN)";
    if (name == "right_join")
        return "right_join(source, |a, b| => a.x == b.y): every row of the joined source; the ones before it may be null (RIGHT JOIN)";
    if (name == "cross_join")
        return "cross_join(source): every pair of rows (CROSS JOIN); the next lambda takes one more parameter";
    return "group_by(|x| => key): group the rows by a key (GROUP BY); later lambdas take the group: g.key, g.count(), g.sum(|x| => …)";
}

// 别的查询库里管这些子句叫什么（EF Core、Prisma、Drizzle、SQLAlchemy、Django、Knex、jOOQ）
const Elsewhere = struct { clause: []const u8, names: []const []const u8 };
const elsewhere = [_]Elsewhere{
    .{ .clause = "where", .names = &.{ "filter", "filter_by", "having", "find_all", "and_where", "matching" } },
    .{ .clause = "select", .names = &.{ "map", "project", "projection", "pluck", "columns", "values", "select_from" } },
    .{ .clause = "order_by", .names = &.{ "sort", "sort_by", "order", "order_by_asc", "order_by_ascending" } },
    .{
        .clause = "order_by_desc",
        .names = &.{ "order_by_descending", "sort_desc", "sort_by_desc", "sort_descending" }
    },
    .{ .clause = "then_by", .names = &.{ "then_order_by", "add_order_by", "then_by_ascending" } },
    .{ .clause = "then_by_desc", .names = &.{ "then_by_descending", "then_order_by_desc" } },
    .{ .clause = "join", .names = &.{ "inner_join", "join_on" } },
    .{ .clause = "left_join", .names = &.{ "left_outer_join", "outer_join" } },
    .{ .clause = "right_join", .names = &.{"right_outer_join"} },
    .{ .clause = "group_by", .names = &.{ "group", "group_on" } },
};
const relation_loaders = [_][]const u8{
    "include", "populate", "preload", "with", "then_include", "select_related", "prefetch_related", "joinedload",
    "eager_load", "fetch_join", "left_join_and_select", "with_relations"
};

/// 子句 clause 的别的叫法（补全里打这些名字也找得到它）；带关系的那些都是 select
pub fn other_names(clause: []const u8) []const []const u8 {
    for e in elsewhere { if (e.clause == clause) return e.names; }
    return &.{};
}

/// 查询上没有 name：是某个子句的别的叫法、写法时说这里怎么写，fix 是换成哪个名字（换了名字还得改写法的是空的）。
/// 不像哪个子句是 null
pub fn clause_for(name: []const u8) ?struct { how: []const u8, fix: []const u8 } {
    for x in relation_loaders {
        if (same_loosely(x, name)) return .{
            .how = "part of the 'select', related rows come along: 'select(|u| => .{ .name = u.name, .posts = u.posts })'",
            .fix = ""
        };
    }
    if (name in .{
        "where_if", "when", "filter_if", "and_where_if", "where_some", "filter_some", "where_when", "apply_if"
    })
        return .{
            .how = "an 'if' around the 'where', one step at a time: 'var q = db.from(T); if (word) |w| q = q.where(|x| => …);'",
            .fix = ""
        };
    var n = Nearest.to(name);
    for e in elsewhere {
        for x in e.names { if (same_loosely(x, name)) return .{ .how = clause_doc(e.clause), .fix = e.clause }; }
        n.offer(e.clause);
    }
    const like = n.pick();
    return if (like.len == 0) null else .{ .how = clause_doc(like), .fix = like };
}

/// 分组后面写了别的库里的子句名（.group_by(…).having(…)）：先说名字。不说的话前面那半条没有 select，当整条查询查，
/// 报出来的是键不能整个读，和写错的地方不相干。报了是 true
pub fn misnamed_after_group(b: *Body, f: ast.FieldExpr) bool {
    if (!elsewhere.any(|e| => e.names.any(|x| => x == f.name))) return false;
    var links = RawList(Link){};
    defer links.deinit(b.al());
    var mods = RawList(Link){};
    defer mods.deinit(b.al());
    const root = collect(b, f.base, &links, &mods);
    const grouped = links.items.index_where(|l| => l.name == "group_by") ?? return false;
    if (links.items[grouped..].any(|l| => l.name == "select") or !is_sql_root(b, root)) return false;
    const x = clause_for(f.name) ?? return false;
    rep(b, "S012", f.name_span, $"a query has no method '{f.name}'; here it's {x.how}");
    if (x.fix.len != 0) b.x.c.guess(fmt.alloc_print(b.al(), $"change to '{x.fix}'"), b.at(f.name_span), x.fix);
    return true;
}

/// 查询值上的运行时修饰里能挪到最后的：写在子句中间也行，收起来接到最后（挪了意思会变的见 cuts_before）。
/// 只能按名字定：union_all 这样的前后的子句意思不一样，不能挪，从类型上看不出来。直接接在数据源、查询后面的不用在这里（照普通的方法查）
pub fn is_runtime_modifier(name: []const u8) bool {
    return name == "take"
        or name == "skip"
        or name == "where_key"
        or name == "where_keys"
        or name == "distinct_rows"
        or name == "with_deleted" or
        name == "no_interceptor"
        or name == "use_interceptor"
        or name == "with_interceptors"
        or name == "for_update"
        or name == "for_share" or
        name == "for_update_nowait"
        or name == "for_update_skip_locked"
        or name == "expect_rows"
        or name == "with_version"
        or name == "descendants_of"
        or name == "ancestors_of" or
        name == "distinct_on"
        or name == "optimizer_hint"
        or name == "for_no_key_update"
        or name == "for_key_share"
        or name == "ignore_version";
}

// 链上的一个子句方法的调用
const Link = struct { name: []const u8, name_span: ast.Span, args: []*ast.Node, span: ast.Span };

// 最外层的 Body（lambda 的体有自己的 Body）：改写表、局部的视图记在它上面
fn top_body(b: *Body) *Body {
    var top = b;
    while (top.parent) |p| top = p;
    return top;
}

// 这个函数体（连同它的 lambda）的改写表
pub fn rewrites(b: *Body) *HashMap(*ast.Node, *ast.Node) {
    return &top_body(b).rewrites;
}

// n 换成改写过的样子：它自己、或者它接着的那条链（(….select(…)).union_all(…) 的括号里）是链时
fn settled(b: *Body, n: *ast.Node) *ast.Node {
    if (rewrites(b).get(n)) |r| return r;
    if (n.data != .call or n.data.call.callee.data != .field) return n;
    const base = settled(b, n.data.call.callee.data.field.base);
    return if (base == n.data.call.callee.data.field.base) n else with_base(b, n, base);
}

// 方法调用 n 的接收者换成 base 的一份
fn with_base(b: *Body, n: *ast.Node, base: *ast.Node) *ast.Node {
    const c = n.data.call;
    const callee = mem.create(b.al(), ast.Node);
    callee.* = c.callee.*;
    callee.data.field.base = base;
    return mk_node(b, n.span, .{ .call = .{ .callee, .args = c.args } });
}

fn mk_node(b: *Body, span: ast.Span, data: ast.Data) *ast.Node {
    const x = mem.create(b.al(), ast.Node);
    x.* = .{ .span, .data };
    return x;
}

// n 是链最外面的子句方法调用：整条链的根是 SQL 数据源时给改写成的查询（修饰接在外面的是方法调用；出过错的是 error_node）；
// 不是的给 null（照普通的方法调用查）
pub fn chain_to_query(b: *Body, n: *ast.Node) ?*ast.Node {
    if (rewrites(b).get(n)) |r| return r;
    var links = RawList(Link){};
    defer links.deinit(b.al());
    var mods = RawList(Link){};
    defer mods.deinit(b.al());
    const root = collect(b, n, &links, &mods);
    if (links.items.len == 0 and mods.items.len == 0) return null;
    if (links.items.len == 0 and root.data == .query) return null; // 拼好的查询上只有修饰：普通的方法调用（不然接回去的修饰又进来，一层层套派生表）
    if (!is_sql_root(b, root)) return null;
    if (links.items.len == 0 and is_query_value(b, root)) return null; // 查询值（Query / Bound：带 Row）上的修饰是它自己的方法
    const cur = modified(b, n.span, rewrite(b, n.span, settled(b, root), links.items, &.{}), mods.items);
    rewrites(b).put(b.al(), n, cur);
    return cur;
}

// 视图的声明：query.view(App, Post, |p| => .{ … })——被调的函数带 @SqlView、最后一个实参是 lambda（用户 2026-12-24 定：
// 视图写成交给 ORM 的 lambda；以前是普通函数，函数体照普通代码查，导航和嵌套的列表写不了）。当成
//     view(App, Post, .{}).select(|p| => .{ … }).as_view()
// 查：view 自己给出数据源，lambda 照 select 翻译（导航、关系上的聚合、嵌套的列表都认，报错和 LSP 就在声明这里），
// as_view() 把行的类型落在视图的类型上。用的地方（select(post_card)、post_card(p)）见 query_select.bsl 的 expand_view
pub fn view_to_query(b: *Body, n: *ast.Node) ?*ast.Node {
    const c = n.data.call;
    if (c.args.len == 0 or c.args[^1].data != .lambda) return null;
    if (rewrites(b).get(n)) |r| return r;
    if (!is_view_fn(b, c.callee)) return null;
    const lam = c.args[^1];
    const z = ast.Span{ .begin = lam.span.begin, .end = lam.span.begin };
    const args = mem.dupe(b.al(), *ast.Node, c.args);
    args[args.len - 1] = mk_node(b, z, .{ .anon_init = &.{} });
    const src = mk_node(b, n.span, .{ .call = .{ .callee = c.callee, .args } });
    const link = Link{ .name = "select", .name_span = z, .args = c.args[c.args.len - 1 ..], .span = n.span };
    const q = rewrite(b, n.span, src, &.{link}, &.{});
    const as_view = mk_node(b, z, .{ .field = .{ .base = q, .name = "as_view", .name_span = z } });
    const made = mk_node(b, n.span, .{ .call = .{ .callee = as_view, .args = &.{} } });
    rewrites(b).put(b.al(), n, made);
    return made;
}

// callee 指的是带 @SqlView 的函数（view、模块.view）
pub fn is_view_fn(b: *Body, callee: *ast.Node) bool {
    var s: ?*Symbol = null;
    switch (callee.data) {
        .ident => |name| { if (b.find_local(name) == null) s = lookup(b.x.c, name, b.at(callee.span)); },
        .field => |f| {
            if (module_named(b.ctx(), f.base)) |m| s = module_member(b.ctx(), m, f.base, f.name, f.name_span, true);
        },
        else => {},
    }
    const d = (s ?? return false).decl ?? return false;
    return d.data == .fn_decl and fn_attr(d.data.fn_decl, "SqlView") != null;
}

// const post_card = query.view(…)：记下这个局部常量是视图（value 是声明的初值；全局的常量按符号找，不用记）
pub fn note_local_view(b: *Body, name_span: ast.Span, value: *ast.Node) void {
    if (value.data != .call or value.data.call.args.len == 0) return;
    const made = rewrites(b).get(value) ?? return;
    if (made.data != .call or made.data.call.callee.data != .field) return;
    if (made.data.call.callee.data.field.name != "as_view") return;
    top_body(b).local_views.put(b.al(), b.at(name_span).begin, value.data.call.args[^1]);
}

// 局部常量 l 是视图时给出它的 lambda
pub fn local_view(b: *Body, l: *const hir.Local) ?*ast.Node {
    return top_body(b).local_views.get(l.span.begin);
}

// select(post_card)：整个投影就是这个视图——当成 select(|u| => post_card(u))（u 是这条查询的范围变量；连了别的表的，
// 视图对着第一张）。是不是视图到翻译 select 时才查（expand_view），不是的在那里报。合成的参数没有长度：LSP、改名不看
fn view_select(b: *Body, v: *ast.Node, names: []const []const u8) *ast.Node {
    const z = ast.Span{ .begin = v.span.begin, .end = v.span.begin };
    const n = if (names.len == 0) 1 else names.len;
    const ps = mem.alloc(b.al(), ast.LambdaParam, n);
    for *p, i in ps, [0..) {
        const cap = mem.create(b.al(), ast.Capture);
        var name: []const u8 = "";
        if (names.len == 0) {
            const top = top_body(b);
            top.view_seq += 1;
            name = fmt.alloc_print(b.al(), $"_#v{top.view_seq}");
        } else {
            name = names[i];
        }
        cap.* = .{ .name, .span = z, .quiet = true };
        p.* = .{ .pattern = cap };
    }
    const arg = mk_node(b, z, .{ .ident = ps[0].pattern.name });
    const body = mk_node(b, v.span, .{ .call = .{ .callee = v, .args = mem.dupe(b.al(), *ast.Node, &.{arg}) } });
    return mk_node(b, v.span, .{ .lambda = .{ .params = ps, .body } });
}

// 修饰按写的先后接在查询值后面：(查询).take(2).where_key(k)
fn modified(b: *Body, at: ast.Span, query: *ast.Node, mods: []const Link) *ast.Node {
    var cur = query;
    if (cur.data != .query) return cur;
    for m in mods {
        const callee = mk_node(b, .{ .begin = at.begin, .end = m.name_span.end }, .{ .field = .{
            .base = cur,
            .name = m.name,
            .name_span = m.name_span
        } });
        cur = mk_node(b, at, .{ .call = .{ .callee, .args = m.args } });
    }
    return cur;
}

/// base 是数据源（还不是查询）时，它整行的那条查询；不是的给 null
pub fn whole_rows(b: *Body, base: *ast.Node) ?*ast.Node {
    if (base.data == .query or !is_sql_root(b, base) or is_query_value(b, base)) return null;
    return rewrite(b, base.span, settled(b, base), &.{}, &.{});
}

/// 数据源上没有的方法（出口、修饰：db.from(User).count()）是整行的查询上的：给接收者换成那条查询的调用；接收者不是数据源的给 null
pub fn bare_source_to_query(b: *Body, n: *ast.Node) ?*ast.Node {
    if (rewrites(b).get(n)) |r| return r;
    const base = n.data.call.callee.data.field.base;
    const made = with_base(b, n, whole_rows(b, base) ?? return null);
    rewrites(b).put(b.al(), n, made);
    return made;
}

/// var q = db.from(User); if (…) q = q.where(…);：接着要往上加条件的，变量一开始就是整行的查询——不然它是数据源的类型，
/// where 出来的查询赋不回去（2026-12-28 自己定的，只管 var；const 的还是数据源）。不是这样的给 null
pub fn growing_query(b: *Body, value: *ast.Node) ?*ast.Node {
    if (value.data != .call
            or value.data.call.callee.data != .field
            or value.data.call.callee.data.field.name != "from")
        return null;
    if (!is_sql_root(b, value) or is_query_value(b, value)) return null;
    return rewrite(b, value.span, settled(b, value), &.{}, &.{});
}

// 从外往里收集子句方法的调用（links 按写的先后：里面的在前），给链的根
fn collect(b: *Body, n: *ast.Node, links: *RawList(Link), mods: *RawList(Link)) *ast.Node {
    var cur = n;
    while (cur.data == .call) {
        const c = cur.data.call;
        if (c.callee.data != .field) break;
        const f = c.callee.data.field;
        if (is_runtime_modifier(f.name)) { // 修饰：收起来，拼好以后接回去
            // 已经收了子句、修饰又直接接在投影（….select(…)）上：那是派生表里的（(….select(…)).take(2).order_by(…)：take 在外层排序之前），照旧当根
            if (links.items.len != 0 and (ends_in_select(f.base) or cuts_before(f.name, links.items))) break;
            mods.push(b.al(), .{ .name = f.name, .name_span = f.name_span, .args = c.args, .span = cur.span });
            cur = f.base;
            continue;
        }
        if (!is_clause_method(f.name)) break;
        if (f.name == "select" and links.items.len != 0) break; // (….select(…)).where(…)：里面那条查询是派生表，当根
        links.push(b.al(), .{ .name = f.name, .name_span = f.name_span, .args = c.args, .span = cur.span });
        cur = f.base;
    }
    links.items.reverse();
    mods.items.reverse();
    return cur;
}

// 修饰 name 定下了留哪几行，它后面还有子句（links）是对着留下的行说的：不能挪到最后，它和前面的自己是一条查询。
// 挪了也一样的不算：先取再选列；整行去重再筛、再排；distinct_on 后面的排序定的是每组留哪一行
fn cuts_before(name: []const u8, links: []const Link) bool {
    const cut = name == "take" or name == "skip";
    const whole = name == "distinct_rows";
    if (!cut and !whole and name != "distinct_on") return false;
    for l in links {
        const sorts = l.name.starts_with("order_by") or l.name.starts_with("then_by");
        const fine = if (cut) l.name == "select"
            else if (whole) sorts or l.name == "where"
            else sorts or l.name == "select";
        if (!fine) return true;
    }
    return false;
}

// 越过修饰以后是 select 的调用（一条投影过的查询）
fn ends_in_select(n0: *ast.Node) bool {
    var n = n0;
    while (true) {
        if (n.data != .call or n.data.call.callee.data != .field) return n.data == .query;
        const nm = n.data.call.callee.data.field.name;
        if (nm == "select") return true;
        if (!is_runtime_modifier(nm)) return false;
        n = n.data.call.callee.data.field.base;
    }
}

// .{ .id = 3, .name = "x" }（Prisma、Sequelize 的写法）→ |x| => x.id == 3 and x.name == "x"；不是只有名字的字面量是 null
fn as_condition(b: *Body, n: *const ast.Node) ?[]const u8 {
    if (n.data != .anon_init or n.data.anon_init.len == 0) return null;
    var out: []const u8 = "|x| =>";
    for it, i in n.data.anon_init, [0..) {
        if (it.name.len == 0 or it.spread) return null;
        const v = b.x.c.span_text(b.at(it.value.span));
        out = fmt.alloc_print(b.al(), $"{out}{if (i == 0) "" else " and"} x.{it.name} == {v}");
    }
    return out;
}

// 根是 SQL 数据源（类型带 Entity 和 run_query：db.from(User)、局部变量里的 query.Source(User){}、它们的字段）。
// 先看写法再查类型：模块里的函数（query.select(…)）、类型的名字不当根（查成值会报错）
fn is_sql_root(b: *Body, root: *ast.Node) bool {
    if (!root_shape(b, root)) return false;
    const t = check(b, root, null).ty;
    return !is_err(t) and is_sql_source(b, t);
}

// 查询值（Query / Bound，带 Row）：能当派生表的源，但它上面的修饰、出口是它自己的方法，不改写
fn is_query_value(b: *Body, n: *ast.Node) bool {
    var t = check(b, n, null).ty;
    if (t.data == .pointer) t = t.data.pointer.elem;
    return type_member(b.x.c.w, t, "Row") != null;
}

// 查询值的类型（带 Row、自己也能当数据源；视图只带 Row，不算）：这样的值借着造它的调用的实参，交出函数照 S031 报
pub fn is_query_type(b: *Body, t0: *Type) bool {
    var t = t0;
    if (t.data == .optional) t = t.data.optional; // 存进 ?Query 的全局变量
    if (t.data == .pointer) t = t.data.pointer.elem;
    if (t.data != .struct_) return false;
    return type_member(b.x.c.w, t, "Row") != null and is_sql_source(b, t);
}

// 调用返回的是查询值：记下它借着实参里的查询值（q.take(2)、a.union_all(b)、orm.query(q)）
pub fn keeps_queries(b: *Body, e: *hir.Expr) *hir.Expr {
    if (e.data == .call and e.data.call.keeps == .none and is_query_type(b, e.ty)) e.data.call.keeps = .queries;
    return e;
}

// 写法上像数据源：局部变量（和它的字段）、它们上面的方法调用（db.from(E)、.skipping(…)）、另一条链（派生表）。
// 方法的参数里有 lambda、又不是子句方法的不算：是内存里的链（xs.map(|x| => …).where(…)），查类型会白查一遍 lambda 的体
pub fn root_shape(b: *Body, n: *ast.Node) bool {
    return switch (n.data) {
        .ident => |nm| b.find_local(nm) != null,
        .field => |f| root_shape(b, f.base),
        .call => |c| c.callee.data == .field
            and (is_clause_method(c.callee.data.field.name) or !has_lambda(c.args))
            and root_shape(b, c.callee.data.field.base),
        .query, .typed_init => true,
        else => false,
    };
}

fn has_lambda(args: []*ast.Node) bool {
    for a in args { if (a.data == .lambda) return true; }
    return false;
}

// 范围变量的名字；写 `_`（用不到这张表）的给一个写不出来的名字
fn range_name(b: *Body, p: *const ast.Capture) []const u8 {
    return if (p.name == "_") fmt.alloc_print(b.al(), $"_#{p.span.begin}") else p.name;
}

fn is_unnamed(name: []const u8) bool {
    return name.starts_with("_#");
}

// 排序的键：一个式子；.{ x.a, x.b }（.{ .a = x.a } 也行）是几个，依次比
fn add_keys(b: *Body, keys: *RawList(ast.OrderKey), body: *ast.Node, desc: bool) void {
    const items = if (body.data is .anon_init x) x else {
        keys.push(b.al(), .{ .expr = body, .desc });
        return;
    };
    for i in items { keys.push(b.al(), .{ .expr = i.value, .desc }); }
}

// 把链改写成查询（at 是整条链的位置；出过错的给 error_node）；outer 是外层查询的范围变量（嵌套的链：u.posts.where(…) 的根是外层的变量上的关系，不查类型）
fn rewrite(b: *Body, at: ast.Span, root: *ast.Node, links: []const Link, outer: []const []const u8) *ast.Node {
    var clauses = RawList(ast.QueryClause){};
    clauses.push(b.al(), .{ .kind = .from, .expr = root, .span = root.span });
    var names = RawList([]const u8){}; // 现在的范围变量（第一个 lambda 定下；join 以后多一个；group_by 以后是分组 g）
    defer names.deinit(b.al());
    var owners = RawList(usize){}; // names 里每个是哪个子句的变量：写 `_` 的，后面的 lambda 起了名再换上
    defer owners.deinit(b.al());
    var named = false;
    var written = RawList(ast.RangeParam){};
    var params: HashMap([]const u8, ast.Span) = .{}; // LSP：范围变量第一次写在哪
    defer params.deinit(b.al());
    var keys = RawList(ast.OrderKey){}; // 正在攒的排序键（order_by 开始、then_by 接着）
    var order_at: ?usize = null;
    var group_at: ?usize = null; // group_by 的子句：分组变量的名字等下一个 lambda 定
    var sel: ?*ast.Node = null;
    var sel_span = at;
    var failed = false;
    var cross_at: ?usize = null; // cross_join 的子句：变量的名字等下一个 lambda 的最后一个参数定
    for l in links {
        index_builtin(b.x.c, b.at(l.name_span), clause_doc(l.name), .method, .{}); // LSP：着色、悬停（库里没有声明可跳）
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
        if (is_join and clauses.items.any(|x| => x.kind == .group)) {
            rep(
                b, "S002", l.name_span,
                $"a join goes before 'group_by': '.{l.name}(…).group_by(|a, b| => …)', and what the groups need from the other table joins the key"
            );
            failed = true;
            break;
        }
        const want_args: usize = if (is_join) 2 else 1;
        var given = l.args;
        if (l.name == "select" and given.len == 1 and (given[0].data == .ident or given[0].data == .field)) {
            given = mem.dupe(b.al(), *ast.Node, &.{view_select(b, given[0], names.items)}); // select(post_card)
        }
        if (l.name == "where" and given.len == 1 and as_condition(b, given[0]) != null) { // where(.{ .id = 3 })
            const how = as_condition(b, given[0]).!;
            rep(b, "S002", given[0].span, $"'where' takes a condition on the row: 'where({how})'");
            b.x.c.fix(fmt.alloc_print(b.al(), $"write '{how}'"), b.at(given[0].span), how);
            failed = true;
            break;
        }
        if (given.len != want_args or given[want_args - 1].data != .lambda) {
            const shape = if (is_join) "(another source, |a, b| => a.x == b.y)"
                else if (l.name == "select") "(|x| => …) or a view (query.view)"
                else "(|x| => …)";
            rep(b, "S002", l.name_span, $"'{l.name}' takes {shape}");
            failed = true;
            break;
        }
        const lam = given[want_args - 1].data.lambda;
        const body = ast.clone(b.al(), lam.body ?? {
            failed = true;
            break;
        });
        // lambda 的参数：第一个 lambda 定下范围变量的名字；group_by 后面第一个定分组的名字；join 多出最后一个
        const extra: usize = if (is_join or cross_at != null) 1 else 0;
        if (lam.params.len != names.items.len + extra and named) {
            rep(
                b, "S002", given[want_args - 1].span,
                $"this lambda takes {names.items.len + extra} parameter(s): the query's range variables{if (is_join) " and the joined one" else ""}"
            );
            failed = true;
            break;
        }
        if (!named) {
            if (lam.params.len != 1 + extra and group_at == null) {
                rep(
                    b, "S002", given[want_args - 1].span,
                    $"this lambda takes {1 + extra} parameter(s): a stored query is one source here, its rows; tables it joined are only in reach in the chain that joins them"
                );
                failed = true;
                break;
            }
            const p0 = lam.params[0].pattern;
            const first_at = group_at ?? 0;
            names.push(b.al(), range_name(b, p0));
            owners.push(b.al(), first_at);
            clauses.items[first_at].name = names.items[0];
            clauses.items[first_at].name_span = p0.span;
            named = true;
            if (cross_at) |ci| { // 第一个 lambda 前面就 cross_join 了：第二个参数是连进来的变量
                const p = lam.params[lam.params.len - 1].pattern;
                names.push(b.al(), range_name(b, p));
                owners.push(b.al(), ci);
                clauses.items[ci].name = names.items[^1];
                clauses.items[ci].name_span = p.span;
                cross_at = null;
            }
        } else {
            for *nm, k in names.items, [0..) {
                const p = lam.params[k].pattern;
                if (p.name == "_") continue; // 这个 lambda 用不到它
                if (is_unnamed(nm.*)) { // 前面都写的 `_`：名字从这里起
                    nm.* = p.name;
                    clauses.items[owners.items[k]].name = p.name;
                    clauses.items[owners.items[k]].name_span = p.span;
                } else if (p.name != nm.*) {
                    rep(
                        b, "S002", lam.params[k].pattern.span,
                        $"the lambdas of one query name the range variable the same: '{nm.*}'"
                    );
                    failed = true;
                }
            }
            if (failed) break;
            if (cross_at) |ci| { // cross_join 以后第一个 lambda：最后一个参数是连进来的变量
                const p = lam.params[lam.params.len - 1].pattern;
                names.push(b.al(), range_name(b, p));
                owners.push(b.al(), ci);
                clauses.items[ci].name = names.items[^1];
                clauses.items[ci].name_span = p.span;
                cross_at = null;
            }
        }
        for p in lam.params { // 后面的 lambda 里同名的指着第一个：改名要一起改
            const here = p.pattern.span;
            if (p.pattern.name == "_" or here.end == here.begin) continue; // 没有长度的：select(视图) 合成的参数
            const first = params.get(p.pattern.name) ?? here;
            if (first.begin == here.begin) {
                params.put(b.al(), p.pattern.name, here);
                index_decl(b.x.c, b.at(here), p.pattern.name, .param, false);
            }
            // then_by 的键并在前面那个 order_by 里
            const clause = if (l.name.starts_with("then_by")) order_at ?? clauses.items.len else clauses.items.len;
            written.push(b.al(), .{ .name = p.pattern.name, .at = here, .first, .clause });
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
            add_keys(b, &keys, body, l.name == "order_by_desc");
        } else if (l.name == "then_by" or l.name == "then_by_desc") {
            if (order_at == null) {
                rep(b, "S002", l.name_span, $"'{l.name}' adds a key to an 'order_by' right before it");
                failed = true;
                break;
            }
            add_keys(b, &keys, body, l.name == "then_by_desc");
        } else if (is_join) {
            const p = lam.params[lam.params.len - 1].pattern;
            // 一个相等的分成两边的键（两边一个可空、一个不可空也行）；别的条件整个进 ON，规矩同 where
            const keys_only = body.data == .binary and body.data.binary.op == .eq_eq;
            const kind: ast.ClauseKind = if (l.name == "left_join") .left_join
                else if (l.name == "right_join") .right_join
                else .join;
            clauses.push(b.al(), .{
                .kind = kind,
                .name = range_name(b, p),
                .name_span = p.span,
                .expr = given[0],
                .key_l = if (keys_only) body.data.binary.lhs else body,
                .key_r = if (keys_only) body.data.binary.rhs else null,
                .span = l.span
            });
            owners.push(b.al(), clauses.items.len - 1);
            names.push(b.al(), clauses.items[^1].name);
        } else if (l.name == "group_by") {
            const v = mk_ident(b, names.items[0], lam.params[0].pattern.span);
            group_at = clauses.items.len;
            clauses.push(b.al(), .{ .kind = .group, .expr = v, .key_l = body, .span = l.span });
            owners.items = owners.items[0..0];
            names.items = names.items[0..0]; // 后面的 lambda 的参数是分组 g，名字由第一个 lambda 定
            named = false;
            params.clear();
        } else if (l.name == "select") {
            sel = body;
            sel_span = l.span;
            if (!settle_rows(b, body, names.items)) failed = true;
        }
    }
    if (order_at) |oi| clauses.items[oi].keys = keys.to_owned_slice(b.al());
    if (group_at) |gi| { // 分组以后没写 lambda（group_by(…).count() 数有几组）：选分组的键
        if (!named and !failed) {
            const gname = "__group";
            clauses.items[gi].name = gname;
            clauses.items[gi].name_span = at;
            names.push(b.al(), gname);
            owners.push(b.al(), gi);
            sel = mk_node(b, at, .{ .field = .{ .base = mk_ident(b, gname, at), .name = "key", .name_span = at } });
        }
    }
    if (failed) return mk_node(b, at, .error_node);
    // 没写 select：选整个范围变量
    const s = sel ?? mk_ident(b, if (names.items.len != 0) names.items[0] else "it", at);
    if (names.items.len == 0) {
        clauses.items[0].name = "it";
    }
    const q = mem.create(b.al(), ast.Query);
    q.* = .{
        .clauses = clauses.to_owned_slice(b.al()),
        .select = s,
        .select_span = sel_span,
        .params = written.to_owned_slice(b.al())
    };
    return mk_node(b, at, .{ .query = q });
}

// n（子句的 lambda 体，拷过的，能改）里的链：外层范围变量上的关系（u.posts.where(…).select(…)：嵌套投影）、另一个 SQL 数据源（子查询）上的，改写成查询
pub fn nest_chains(b: *Body, n: *ast.Node, scope: []const []const u8) void {
    if (n.data == .call
            and n.data.call.callee.data == .field
            and is_clause_method(n.data.call.callee.data.field.name)) {
        var links = RawList(Link){};
        defer links.deinit(b.al());
        var mods = RawList(Link){}; // 修饰写在 select 前面（….take(2).select(…)）和写在后面一样；别的子句前面有修饰的照普通的方法调用
        defer mods.deinit(b.al());
        const root = collect(b, n, &links, &mods);
        const plain = mods.items.len == 0 or n.data.call.callee.data.field.name == "select";
        if (plain and (rooted_in(root, scope) or (!mentions(b, root, scope) and is_sql_root(b, root)))) {
            n.* = modified(b, n.span, rewrite(b, n.span, settled(b, root), links.items, scope), mods.items).*;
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
pub fn mentions(b: *Body, n: *ast.Node, scope: []const []const u8) bool {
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
    return mk_node(b, .{ .begin = at.begin, .end = at.begin }, .{ .ident = name });
}
