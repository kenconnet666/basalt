//*
SQL 数据源上的查询（docs/query.md 第 8 节，用户 2026-12-20 定的方案 A）：数据源类型带 `Entity`、`Tree`、`param` 和 `run_query`。
链式的写法先由 query_chain.bsl 拼成一个查询（ast.Query），这里把 where / order_by / select 的表达式翻成一棵平铺的节点树（Tree 的字面量，常量），
范围变量以外的子表达式（参数）按普通表达式检查，交给 `源.run_query(树, &参数们, |u| => 选的值)`。
翻不了的写法（调自己的函数、switch、闭包……）直接是编译错误。树的约定在 basalt-query 的 query/sql/translate.bsl。

    users.where(|u| => u.age >= min_age and u.name.starts_with("a")).order_by(|u| => u.name).select(|u| => u.name)
    ⇒ users.run_query(.{ .nodes = … }, &.{ users.param(min_age) }, |u| => u.name)
*//

import std.core.mem;
import std.core.fmt;
import std.core.collections.{RawList};
import std.core.text.ascii;
import basalt.syntax.ast;
import .hir;
import .code_index;

// 数据源是不是 SQL 的：类型上有 Entity 和 run_query；树是匿名字面量，按 run_query 的参数类型（Tree）转换
pub fn is_sql_source(b: *Body, t: *Type) bool {
    const nd = t.named() ?? return false;
    return type_member(b.x.c.w, t, "Entity") != null
        and (method_of(b.x.c.w, t, "run_query") != null or nd.generic_fns.contains("run_query")); // run_query 带 $R，是泛型方法
}

// 一条查询：按写的先后收下各子句（clause），再是 select，最后拼成 源.run_query(树, &参数们, |u| => 选的值) 的调用（call）
const Plan = struct {
    cx: Cx,
    q: *const ast.Query,
    wheres: RawList(u32) = .{},
    havings: RawList(u32) = .{}, // 分组以后的 where
    orders: RawList(ast.InitItem) = .{},
    joins: RawList(ast.InitItem) = .{}, // Tree.joins 的元素；连接的源在 cx.join_srcs
    nullable: RawList(bool) = .{}, // 每个范围变量在 lambda 里是不是 ?实体（left join 的右边、right join 前面的）：select 里它们的字段访问当 ?. 走
    group: ?Group = null,
    select: RawList(u32) = .{},
    nested: RawList(ast.InitItem) = .{}, // Tree.nested 的元素
    nested_count: usize = 0,
    body: ?*ast.Node = null, // lambda 的体：select 的表达式；有嵌套投影、关系上的聚合时是换了替身的那份

    const Group = struct {
        key: *ast.Node, // 键的表达式（分组前的范围变量上）
        node: u32, // 键的节点号 + 1
        keys: []const u32 = &.{}, // 多列的键：各列的节点号
        mode: ?[]const u8 = null, // rollup / cube
        vars: []const []const u8, // 分组前的范围变量名：键的 lambda 的参数
    };

    fn bad(self: *Plan, at: ast.Span, what: fmt.Interp) void {
        rep(self.cx.b, "S002", at, what);
        self.cx.failed = true;
    }

    // 第 at 个子句
    fn clause(self: *Plan, c: *const ast.QueryClause, at: usize) void {
        const cx = &self.cx;
        const al = cx.al();
        if (c.kind in .{ .where, .group, .orderby }) self.note(at); // 连表的等多出来的那张进来了再登记
        switch (c.kind) {
            .where => {
                const id = cx.ser(c.expr.!);
                if (self.group != null) self.havings.push(al, id) else self.wheres.push(al, id);
            },
            .group => self.group_by(c),
            .from, .join, .left_join, .right_join => self.source(c, at),
            .orderby => for k in c.keys {
                const id = cx.ser(k.expr);
                self.orders.push(
                    al,
                    cx.item(
                        "",
                        cx.anon(&.{ cx.item("node", cx.int(id)), cx.item("desc", cx.mk(.{ .bool_lit = k.desc })) })
                    )
                );
            },
        }
    }

    // 这个子句的 lambda 的参数：照现在各个范围变量的类型登记给 LSP
    fn note(self: *Plan, at: usize) void {
        const cx = &self.cx;
        if (cx.b.x.c.w.opts.index == null) return;
        cx.shown = if (self.group == null) self.row_types() else &.{};
        cx.note_params(self.q, at);
    }

    // 再来一个源：join / left_join / right_join(源, |o, b| => 条件)；.from 是 cross_join（每一对；条件写在 where 里），当 ON 恒真的内连接（拦截器的条件照常进 ON）
    fn source(self: *Plan, c: *const ast.QueryClause, at: usize) void {
        const cx = &self.cx;
        const al = cx.al();
        const src = c.expr.!;
        const t = if (is_source_expr(src)) check(cx.b, src, null).ty else null;
        if (t == null or !is_sql_source(cx.b, t)) {
            const text = n_text(cx.b, src.span);
            return self.bad(
                src.span, if (text.len != 0 and ascii.is_upper(text[0]))
                    $"a join takes another source: a table goes through the session, 'join(db.from({text}), …)'"
                    else "a join on a SQL source takes another SQL source (a name or a field: 'join(db.orders, …)')"
            );
        }
        cx.vars.push(al, c.name);
        cx.join_entities.push(al, if (type_member(cx.b.x.c.w, t, "Entity")) |m| m.ty else null);
        cx.join_srcs.push(al, src);
        self.nullable.push(al, false); // ON 里两边都是真的行，配不上是以后的事
        self.note(at);
        const on = if (c.kind == .from) cx.push_node("boolean", &.{cx.item("n", cx.int(1))})
            else if (c.key_r) |r| cx.bin("eq", c.key_l.!, r) else cx.ser(c.key_l.!);
        if (c.kind == .right_join) { // 前面的变量都可能没配上
            for *x in self.nullable.items[0..^1] { x.* = true; }
        }
        self.nullable.items[^1] = c.kind == .left_join;
        const how: []const u8 = switch (c.kind) { .left_join => "left", .right_join => "right", else => "inner" };
        self.joins.push(
            al,
            cx.item(
                "",
                cx.anon(&.{
                    cx.item("var_", cx.int(cx.vars.items.len - 1)), cx.item("kind", cx.enum_of(how)),
                    cx.item("on", cx.int(on))
                })
            )
        );
    }

    // group_by(|o| => 键)：GROUP BY 键；以后的 where 是 HAVING，order_by / select 里用 g.key 和 g.count() / g.sum(|x| => …) 这些
    fn group_by(self: *Plan, c: *const ast.QueryClause) void {
        const cx = &self.cx;
        const al = cx.al();
        const gv = c.expr.!;
        const known = gv.data == .ident and cx.var_index(gv.data.ident) != null;
        if (known) cx.note_var_use(gv, gv.data.ident); // o 的用处登记给 LSP
        if (self.group != null or !known)
            return self.bad(c.span, $"a query on a SQL source is grouped once: use a subquery to group again");
        if (self.orders.items.len != 0)
            return self.bad(
                c.span,
                $"order_by before group_by means nothing in SQL: put it after group_by (order by g.key or an aggregate)"
            );
        // 带 @SqlGroup(.{ .mode = "rollup" }) 的函数（grouping.rollup / cube）：小计、总计（GROUP BY ROLLUP / CUBE）；键是 .{ … } 时一列一列分组
        var key = c.key_l.!;
        var mode: ?[]const u8 = null;
        if (key.data is .call k) {
            mode = if (k.args.len == 1) group_mode_of(cx, k.callee) else null;
            if (mode != null) {
                code_index.index_callee(cx.b, k.callee);
                key = k.args[0];
                if (key.data != .anon_init)
                    return self.bad(key.span, $"this grouping takes the key columns as .{{ .a = …, .b = … }}");
            }
        }
        var keys = RawList(u32){};
        if (key.data is .anon_init its) {
            for it in its {
                cx.group_dates.push(al, cx.date_type_of(it.value));
                const id = cx.ser(it.value);
                keys.push(al, id);
                cx.group_ints.push(al, cx.is_int(id));
                cx.group_fields.push(al, it.name);
            }
        }
        if (keys.items.len == 0) cx.group_dates.push(al, cx.date_type_of(key));
        const node = if (keys.items.len != 0) keys.items[0] else cx.ser(key);
        if (keys.items.len == 0) cx.group_ints.push(al, cx.is_int(node));
        // g.key 的类型从键的 lambda 来：走关系的（l.order.who）内存里没有，换成同类型的替身（同 select 的体）。在范围变量换成 g 以前换
        const typed = select_stand_in(cx, key);
        self.group = .{
            .key = if (mode == null) typed else with_arg(cx, c.key_l.!, typed),
            .node = node + 1,
            .keys = keys.to_owned_slice(al),
            .mode,
            .vars = mem.dupe(al, []const u8, cx.vars.items)
        };
        cx.group_name = c.name;
        cx.group_decl = c.name_span;
        cx.group_vars = cx.vars.items.len;
        cx.group_rows = self.row_types();
        cx.nullable = self.nullable.items;
        cx.vars.items = cx.vars.items[0..1];
        cx.vars.items[0] = c.name; // 从这里起范围变量叫 g（也是 select 的 lambda 的参数名）
    }

    // f(x) 换成 f(arg)
    fn with_arg(cx: *Cx, call: *ast.Node, arg: *ast.Node) *ast.Node {
        const n = mem.create(cx.al(), ast.Node);
        n.* = call.*;
        n.data = .{ .call = .{ .callee = call.data.call.callee, .args = mem.dupe(cx.al(), *ast.Node, &.{arg}) } };
        return n;
    }

    fn select_as(self: *Plan, written: *ast.Node) void {
        const cx = &self.cx;
        cx.nullable = self.nullable.items;
        const al = cx.al();
        const sel = open_views(cx, written); // select(post_card)、select(|p| => post_card(p))、.card = post_card(p)：视图先展开
        self.body = sel;
        switch (sel.data) {
            .ident => |nm| {
                if (nm != self.q.clauses[0].name) flat_select(cx, sel, &self.select); // select u：全部的列（空）；连进来的那个（select(|t, b| => b)）展开成它的每一列
            },
            .anon_init, .typed_init => {
                var items = RawList(ast.InitItem){};
                for given in row_items(sel) ?? &.{} {
                    const it = whole_list(cx, given);
                    var changed = it;
                    if (nested_query(it.value) != null) {
                        changed.value = nested_item(cx, it, &self.nested, &self.nested_count) ?? continue;
                    } else {
                        flat_select(cx, it.value, &self.select);
                        changed.value = select_stand_in(cx, it.value);
                    }
                    items.push(al, changed);
                }
                self.body = row_with(cx, sel, items.to_owned_slice(al));
            },
            else => {
                flat_select(cx, sel, &self.select); // 一个值；视图（post_card(p)）、整个实体展开成各列
                self.body = select_stand_in(cx, sel);
            },
        }
    }

    // Tree 的字面量
    fn tree(self: *Plan) *ast.Node {
        const cx = &self.cx;
        const al = cx.al();
        var items = RawList(ast.InitItem){};
        items.push(al, cx.item("nodes", cx.addr(cx.anon(node_items(cx)))));
        items.push(al, cx.item("joins", cx.addr(cx.anon(self.joins.items))));
        const names = [_][]const u8{ "nested", "scalars", "rows", "rel_filters", "windows" };
        const lists = [_][]const ast.InitItem{
            self.nested.items, cx.scalars.items, cx.rows.items, cx.filters.items, cx.windows.items
        };
        for name, xs in names, lists {
            if (xs.len != 0) items.push(al, cx.item(name, cx.addr(cx.anon(xs))));
        }
        if (cx.frees.items.len != 0) { // 子查询直接读的源：元数据和关掉的拦截器从它的类型来
            const xs = mem.alloc(al, ast.InitItem, cx.frees.items.len);
            for x, i in cx.frees.items, [0..) {
                const t = cx.mk(.{ .builtin_call = .{ .name = "TypeOf", .args = mem.dupe(al, *ast.Node, &.{x}) } });
                xs[i] = cx.item(
                    "",
                    cx.anon(&.{ cx.item("meta", cx.field(t, "meta")), cx.item("skip", cx.field(t, "skips")) })
                );
            }
            items.push(al, cx.item("frees", cx.addr(cx.anon(xs))));
        }
        if (self.group) |g| {
            items.push(al, cx.item("group", cx.int(g.node)));
            if (g.keys.len != 0) items.push(al, cx.item("group_keys", index_list(cx, g.keys)));
            if (g.mode) |m| items.push(al, cx.item("group_mode", cx.enum_of(m)));
            items.push(al, cx.item("having", index_list(cx, self.havings.items)));
        }
        items.push(al, cx.item("wheres", index_list(cx, self.wheres.items)));
        items.push(al, cx.item("orders", cx.addr(cx.anon(self.orders.items))));
        items.push(al, cx.item("select", index_list(cx, self.select.items)));
        return cx.anon(items.to_owned_slice(al));
    }

    // 各个范围变量在 lambda 里的类型：源的实体，可空的源是 ?实体
    fn row_types(self: *Plan) []const *Type {
        const cx = &self.cx;
        const out = mem.alloc(cx.al(), *Type, self.nullable.items.len);
        for *t, i in out, [0..) {
            const e = (if (i == 0) cx.entity else cx.join_entities.items[i - 1]) ?? cx.b.tt().error_t;
            t.* = if (self.nullable.items[i] and e.data != .optional) cx.b.tt().optional(e) else e;
        }
        return out;
    }

    // |各个范围变量| => 体：结果的类型从它来（select u 就是实体自己）
    fn lambda(self: *Plan, names: []const []const u8, body: *ast.Node) *ast.Node {
        const cx = &self.cx;
        const params = mem.alloc(cx.al(), ast.LambdaParam, names.len);
        for name, i in names, [0..) {
            const cap = mem.create(cx.al(), ast.Capture);
            cap.* = .{
                .name,
                .span = cx.decl_span(name) ?? (if (i == 0) self.q.clauses[0].name_span else cx.span),
                .quiet = true
            }; // 只用在 on / group 里也算用了
            params[i] = .{ .pattern = cap };
        }
        const n = cx.mk(.{ .lambda = .{ .params, .body } });
        if (names.len > 1) know_lambda(cx.b, n, self.row_types()); // 几张表的：run_join 的 f 是 $F，参数的类型由这里给
        return n;
    }

    // 源.run_query(树, &参数们, |u| => 值)；有连接时是 run_join(树, &参数们, &.{ 连接的源… }, |u, o| => 值)——连接的源
    // 按地址给（用户 2026-12-24 定：查询值借用；数据源只留一个指回这里的指针，不按张数定长拷走，连几张表都行）；
    // 分组：源.grouped_by(|o| => 键).run_query(…)（有连接：源.group_join(&.{ 连接的源… }, |o, b| => 键)），select 的 lambda 的参数是 GroupView（g.key、g.count() 的类型从它来）
    fn call(self: *Plan) ?*ast.Node {
        const cx = &self.cx;
        const al = cx.al();
        const body = self.body.!;
        for name, i in cx.vars.items, [0..) {
            if (self.group == null and self.nullable.items[i]) mark_opt(body, name); // 分组以后只有 g，它不可空
        }
        const srcs = cx.join_srcs.items; // 连几张表这里不设限：数据源自己有上限的（basalt-query 按张数定长）由它的 run_join 在编译期报
        var args = RawList(*ast.Node){};
        args.push(al, self.tree());
        const params = mem.alloc(al, ast.InitItem, cx.params.items.len);
        for p, i in cx.params.items, [0..) { params[i] = cx.item("", p); }
        args.push(al, cx.addr(cx.anon(params)));
        var recv = self.source_arg(cx.src, 0);
        const joined = mem.alloc(al, ast.InitItem, srcs.len); // 连进来的源：一个元组 .{ b, c }
        for x, i in srcs, [0..) { joined[i] = cx.item("", self.source_arg(x, i + 1)); }
        var method: []const u8 = "run_query";
        if (self.group) |g| {
            if (cx.subs.items.len != 0)
                self.bad(cx.span, $"'in' a subquery isn't supported in a grouped query on a SQL source yet");
            if (cx.frees.items.len != 0)
                self.bad(
                    cx.span, $"a subquery over another source isn't supported in a grouped query on a SQL source yet"
                );
            if (cx.failed) return null;
            for name, i in g.vars, [0..) { if (self.nullable.items[i]) mark_opt(g.key, name); } // 键里左连接那张表的列：没连上是 null
            const key = self.lambda(g.vars, g.key);
            recv = if (srcs.len == 0) cx.call(cx.field(recv, "grouped_by"), mem.dupe(al, *ast.Node, &.{key}))
                else cx.call(
                    cx.field(recv, "group_join"),
                    mem.dupe(al, *ast.Node, &.{ cx.addr(cx.anon(joined)), key })
                );
        } else if (srcs.len != 0) {
            method = "run_join";
            args.push(al, cx.addr(cx.anon(joined)));
        }
        args.push(al, self.lambda(cx.vars.items, body));
        if (cx.subs.items.len != 0 or cx.frees.items.len != 0) { // x in 子查询：子查询的计划当最后一个参数（as_sub：编译期的计划和它自己的参数）
            const subs = mem.alloc(al, ast.InitItem, cx.subs.items.len);
            for x, i in cx.subs.items, [0..) { subs[i] = cx.item("", cx.call(cx.field(x, "as_sub"), &.{})); }
            args.push(al, cx.addr(cx.anon(subs)));
        }
        if (cx.frees.items.len != 0) { // 子查询直接读的源换成了哪张表（运行时的）
            const at = mem.alloc(al, ast.InitItem, cx.frees.items.len);
            for x, i in cx.frees.items, [0..) { at[i] = cx.item("", cx.call(cx.field(x, "own_table"), &.{})); }
            args.push(al, cx.addr(cx.anon(at)));
        }
        return cx.call(cx.field(recv, method), args.to_owned_slice(al));
    }

    // 可空的源（left join 的右边、right join 前面的）用 .left() 包一下：lambda 里是 ?实体
    fn source_arg(self: *Plan, src: *ast.Node, i: usize) *ast.Node {
        const cx = &self.cx;
        return if (self.nullable.items[i]) cx.call(cx.field(src, "left"), &.{}) else src;
    }
};

pub fn query_sql(b: *Body, n: *ast.Node, q: *const ast.Query) *hir.Expr {
    const first = &q.clauses[0];
    var p = Plan{ .cx = .{ .b, .span = n.span, .src = first.expr.!, .clauses = q.clauses }, .q };
    const cx = &p.cx;
    cx.vars.push(cx.al(), first.name);
    p.nullable.push(cx.al(), false);
    const w = b.x.c.w;
    const root = check(b, first.expr.!, null).ty;
    if (type_member(w, root, "Entity")) |m| cx.entity = m.ty;
    if (type_member(w, root, "Methods")) |m| cx.methods = m.ty;
    if (type_member(w, root, "Schema")) |m| cx.schema = m.ty; // query.NoSchema 没有 graph：照旧读实体上的 relations
    var group_view: ?*Type = null; // 分组的 g 是哪种
    defer cx.note_groups(group_view);
    for *c, i in q.clauses[1..], [1..) { p.clause(c, i); }
    p.note(q.clauses.len); // select 的
    const sel = q.select ?? {
        rep(b, "S002", q.select_span, $"a query on a SQL source needs a select(…)");
        return error_expr(b, n.span);
    };
    p.select_as(sel);
    if (cx.failed) return error_expr(b, n.span);
    const call = p.call() ?? return error_expr(b, n.span);
    const outer = mem.replace(&b.query_at, n.span);
    defer b.query_at = outer;
    const made = check(b, call, null);
    if (made.data is .call x and x.args.len != 0) { // 分组以后的源.run_query(…)：源的 Entity 就是 g
        const src = if (x.args[0].ty.data == .pointer) x.args[0].ty.data.pointer.elem else x.args[0].ty;
        if (type_member(w, src, "Entity")) |m| group_view = m.ty;
    }
    if (made.data == .call) made.data.call.keeps = .all; // 查询值借着这次调用的实参：交出函数照 S031 报（hir.Keeps）
    return made;
}
