// SQL 查询的 select：选的每一列翻成节点（flat_select），lambda 里换成类型对得上的替身（select_stand_in），嵌套投影（u.posts.select(…).to_list()）

import std.core.mem;
import std.core.fmt;
import std.core.collections.{RawList};
import basalt.syntax.ast;
import basalt.syntax.lexer.{Tok};

// 一行写成的字面量：.{ … }，或者标了 Row 的结构体 ShelfCount{ … }（settle_rows 收拾过：每一项照字段的先后）；不是给 null
pub fn row_items(v: *const ast.Node) ?[]ast.InitItem {
    return switch (v.data) {
        .anon_init => |its| its,
        .typed_init => |x| x.items,
        else => null,
    };
}

// 同一种字面量（位置、类型照 v），每一项换成 items
pub fn row_with(cx: *Cx, v: *const ast.Node, items: []ast.InitItem) *ast.Node {
    const n = mem.create(cx.al(), ast.Node);
    n.* = .{
        .span = v.span,
        .data = if (v.data is .typed_init x) .{ .typed_init = .{ .ty = x.ty, .items } } else .{ .anon_init = items }
    };
    return n;
}

// 选成自己的结构体（select(|g| => ShelfCount{ .shelf = g.key, .n = g.count() })）：类型要标 basalt-query 的 Row——行里挨着的几列按它的
// 字段一个个读；没标的结构体在行里是一列 JSON，两样分不开。每一项排成字段声明的先后（解码按它），少写、写错的字段照普通的字面量报。
// 每一项的值里（往里一层层）也一样。body 是拷过的，就地改；不用范围变量的（一个算好的值）不管。报了错是 false
pub fn settle_rows(b: *Body, body: *ast.Node, scope: []const []const u8) bool {
    if (body.data == .anon_init) {
        for *it in body.data.anon_init { if (!settle_rows(b, it.value, scope)) return false; }
        return true;
    }
    if (body.data != .typed_init or !mentions(b, body, scope)) return true;
    const t = resolve_type(b.ctx(), body.data.typed_init.ty);
    if (t.data != .struct_) return !is_err(t); // 数组这些：下面照旧
    if (!has_mark(t, "Row")) {
        rep(
            b, "S002", body.data.typed_init.ty.span,
            $"to select into '{tname(b, t)}', mark it '@Row' (import query.{{Row}}): its fields are then read as the row's columns; '.{{ … }}' without a type needs no mark"
        );
        return false;
    }
    const its = body.data.typed_init.items;
    for *it in its { if (!settle_rows(b, it.value, scope)) return false; }
    var at: usize = 0;
    for f in t.data.struct_.fields.items { // 就地换到字段的先后
        var k = at;
        while (k < its.len and its[k].name != f.name) k += 1;
        if (k == its.len) { // 有默认值的也要写：读的时候一个字段一列
            rep(
                b, "S002", body.span, $"'{f.name}' isn't selected: every field of '{tname(b, t)}' is read from the row"
            );
            return false;
        }
        const x = its[k];
        while (k > at) : (k -= 1) { its[k] = its[k - 1]; }
        its[at] = x;
        at += 1;
    }
    return true;
}

// select 里以 left join 的变量 v 为根的字段访问：v.x 当 v?.x 走（v 在 lambda 里是 ?实体；查询里取可空变量的字段遇到 null 整个是 null）
pub fn mark_opt(n: *ast.Node, v: []const u8) void {
    switch (n.data) {
        .field => |f| {
            if (f.base.data == .ident and f.base.data.ident == v) {
                n.data.field.opt = true;
            } else {
                mark_opt(f.base, v);
            }
        },
        .binary => |x| {
            mark_opt(x.lhs, v);
            mark_opt(x.rhs, v);
        },
        .unary => |x| mark_opt(x.operand, v),
        .as_expr => |x| mark_opt(x.value, v),
        .call => |c| {
            mark_opt(c.callee, v);
            for a in c.args {
                mark_opt(a, v);
            }
        },
        .anon_init, .typed_init => { for it in row_items(n) ?? &.{} { mark_opt(it.value, v); } },
        else => {},
    }
}

// select 里的一项是子查询（.posts = u.posts.where(…).order_by(…).select(|p| => …)）：序列化进 Tree.nested（terms），
// 返回它在 lambda 里的替身 `源.rel("posts").nest(|p| => 子查询的 select)`（类型是 Nested(子行的类型)）；不合规矩报错、给 null
// 范围变量 name 的源（lambda 里替身的源）：from 的、join 的、嵌套投影的变量；别的（any 的 lambda 参数）给 null
pub fn src_of(cx: *Cx, name: []const u8) ?*ast.Node {
    for e in cx.extra.items {
        if (e.name == name) return e.src;
    }
    for v, i in cx.vars.items, [0..) {
        if (v != name) continue;
        if (i == 0) return cx.src;
        if (i - 1 < cx.join_srcs.items.len) return cx.join_srcs.items[i - 1];
        return null;
    }
    return null;
}

// 查询里 x as T 的 T：整数 → cast_int、浮点 → cast_float、十进制 → cast_decimal、[]const u8 → cast_text；别的给 null
pub fn cast_kind(t: *ast.Node) ?[]const u8 {
    switch (t.data) {
        .ident => |nm| {
            if (nm == "f64" or nm == "f32") return "cast_float";
            if (nm == "d64" or nm == "d128" or nm == "d256" or nm == "d512") return "cast_decimal";
            const ints = [_][]const u8{ "i8", "i16", "i32", "i64", "u8", "u16", "u32", "u64", "isize", "usize" };
            if (ints[0..].contains(nm)) return "cast_int";
            return null;
        },
        .slice_type => |sl| {
            if (sl.elem.data == .ident and sl.elem.data.ident == "u8") return "cast_text";
            return null;
        },
        else => return null,
    }
}

// u.posts.select(|p| => 值).first() / .at(i)：标量子查询（取关系里第一行 / 第 i 行的一个值）
pub fn scalar_query(c: ast.Call) ?*ast.Node {
    if (c.callee.data != .field) return null;
    const f = c.callee.data.field;
    if (f.base.data != .query) return null;
    if ((f.name == "first" and c.args.len == 0) or (f.name == "at" and c.args.len == 1)) return f.base;
    return null;
}

// 一条关系的链（u.posts、c.bank.cards）在 lambda 里的替身：源.rel("bank").rel("cards")；头是范围变量、嵌套投影和子查询的变量。不是给 null
fn rel_chain(cx: *Cx, n: *ast.Node) ?*ast.Node {
    if (n.data == .ident) return src_of(cx, n.data.ident);
    if (n.data != .field) return null;
    const f = n.data.field;
    const from = rel_chain(cx, f.base) ?? return null;
    return cx.call(cx.field(from, "rel"), mem.dupe(cx.al(), *ast.Node, &.{cx.str(f.name)}));
}

// 源.shape().nav_of(|c| => c.name)：只为推类型
fn shape_call(cx: *Cx, src: *ast.Node, name: []const u8, lam: *ast.Node) *ast.Node {
    return cx.call(cx.field(cx.call(cx.field(src, "shape"), &.{}), name), mem.dupe(cx.al(), *ast.Node, &.{lam}));
}

fn rel_stand_in(cx: *Cx, src: *ast.Node, at: ast.Span) ?*ast.Node {
    if (src.data != .field) return null;
    return rel_chain(cx, src) ?? {
        rep(
            cx.b, "S002", at,
            $"a scalar subquery in select reads a relation of the selected entity: {cx.vars.items[0]}.posts.select(|p| => …).first()"
        );
        cx.failed = true;
        return null;
    };
}

// 子查询的 lambda 的体换成替身：name 是它的行，从 src 来，类型是 ty（不知道是 null）
fn body_stand_in(cx: *Cx, name: []const u8, src: *ast.Node, ty: ?*Type, body: *ast.Node) *ast.Node {
    cx.extra.push(cx.al(), .{ .name, .idx = 0, .src }); // idx 不用：这里只换替身，不翻成节点
    cx.lambda_vars.push(cx.al(), .{ .name, .span = cx.synth(), .ty });
    const out = select_stand_in(cx, body);
    cx.lambda_vars.pop();
    cx.extra.pop();
    return out;
}

// 子查询读的那张表的行的类型
fn row_type(cx: *Cx, src: *ast.Node) ?*Type {
    if (cx.free_source(src)) |t| return if (type_member(cx.b.x.c.w, t, "Entity")) |m| m.ty else null;
    if (src.data != .field) return null;
    const bt = cx.chain_type(src.data.field.base) ?? return null;
    return (cx.relation_of(bt, src.data.field.name) ?? return null).target;
}

// 聚合的参数（|p| => p.bank.name）里的导航、子查询换成替身；没有可换的给原来的
fn agg_stand_in(cx: *Cx, arg: *ast.Node, rows: *ast.Node, from: *ast.Node) *ast.Node {
    if (arg.data != .lambda) return arg;
    const l = arg.data.lambda;
    if (l.params.len != 1 or l.body == null) return arg;
    const body = body_stand_in(cx, l.params[0].pattern.name, from, row_type(cx, rows), l.body);
    return if (body == l.body) arg else with_body(cx, arg, body);
}

// 一个参数的 lambda 换个体；参数在新的体里可能没用到，不提醒
fn with_body(cx: *Cx, arg: *ast.Node, body: *ast.Node) *ast.Node {
    const cap = mem.create(cx.al(), ast.Capture);
    cap.* = arg.data.lambda.params[0].pattern.*;
    cap.quiet = true;
    const params = mem.dupe(cx.al(), ast.LambdaParam, arg.data.lambda.params);
    params[0].pattern = cap;
    const out = mem.create(cx.al(), ast.Node);
    out.* = arg.*;
    out.data.lambda = .{ .params, .body = body };
    return out;
}

// 标量子查询在 lambda 里的替身：源.rel("posts").nav_of(|p| => 值)（?值：没有行时是 null）；认 select 的实体、嵌套投影的变量的关系
pub fn scalar_stand_in(cx: *Cx, qn: *ast.Node) ?*ast.Node {
    const nq = qn.data.query;
    const c0 = nq.clauses[0];
    const src = c0.expr ?? return null;
    const sel = nq.select ?? return null;
    const from = if (cx.free_source(src) != null) src else rel_stand_in(cx, src, qn.span) ?? return null;
    const cap = mem.create(cx.al(), ast.Capture);
    cap.* = .{ .name = c0.name, .span = c0.name_span, .quiet = true };
    const lam = cx.mk(.{ .lambda = .{
        .params = mem.dupe(cx.al(), ast.LambdaParam, &.{.{ .pattern = cap }}),
        .body = body_stand_in(cx, c0.name, from, row_type(cx, src), sel)
    } });
    return shape_call(cx, from, "nav_of", lam);
}

// select 里的一项是不是整个实体：范围变量 / 嵌套投影的变量本身，或者最后一步是关系的链（u.company）；给实体的类型。
// JSON 列（p.settings：最后一步是结构体的字段，不是关系）不算——照旧是一列
pub fn entity_of(cx: *Cx, v: *ast.Node) ?*Type {
    if (cx.group_name != null) return null; // 分组以后 select 的是 g.key、聚合，不会是整个实体
    switch (v.data) {
        .ident => |nm| {
            _ = src_of(cx, nm) ?? return null;
            const t = cx.chain_type(v) ?? return null;
            return if (t.data == .struct_ and t.data.struct_.shape == .declared) t else null;
        },
        .field => |f| {
            var root = f.base; // 链的头是范围变量 / 嵌套投影的变量才看（g.key.u 这种分组以后的不算）
            while (root.data == .field) root = root.data.field.base;
            if (root.data != .ident or src_of(cx, root.data.ident) == null) return null;
            const bt = cx.chain_type(f.base) ?? return null;
            const r = cx.relation_of(bt, f.name) ?? return whole_field(bt, f.name);
            const t = r.target ?? return null;
            return if (t.data == .struct_) t else null;
        },
        else => return null,
    }
}

// 源是另一条查询时，它的结果行里占着几列的一项：选出来的整个实体（.bank = b 以后的 x.bank）、套着的一行（.by = .{ … }、.by = Who{ … }）。
// JSON 列里的结构体不是
fn whole_field(row: *Type, name: []const u8) ?*Type {
    if (row.data != .struct_) return null;
    const i = row.data.struct_.field_index(name) ?? return null;
    const ft = row.data.struct_.fields.items[i].ty;
    const t = if (ft.data == .optional) ft.data.optional else ft;
    if (t.data != .struct_) return null;
    if (t.data.struct_.shape != .declared) return t;
    return if (has_mark(t, "Table") or has_mark(t, "Row")) t else null;
}

// 类型上写着 basalt-query 的一个属性（@Table、@query.Row）
fn has_mark(t: *Type, name: []const u8) bool {
    for u in (t.named() ?? return false).udas {
        if (u.ty.data == .struct_ and u.ty.data.struct_.named.display == name) return true;
    }
    return false;
}

// 查询里能用的数学内建 → ORM 的函数名（Func 的成员）；#trunc(T, x) 两个参数的是整数截断，不认
pub fn math_func(name: []const u8, n: usize) ?[]const u8 {
    if (n == 2) return if (name == "pow") "power" else if (name == "atan2") "atan2" else null;
    if (n != 1) return null;
    if (name == "log") return "ln";
    if (name == "trunc") return "trunc_num";
    const ones = [_][]const u8{
        "sqrt", "floor", "ceil", "round", "exp", "log2", "log10", "sin", "cos", "tan", "asin", "acos", "atan"
    };
    for o in ones {
        if (o == name) return o;
    }
    return null;
}

// callee 是有 $T 参数的用户函数
pub fn generic_fn(cx: *Cx, callee: *ast.Node) bool {
    const s = callee_symbol(cx, callee) ?? return false;
    if (s.kind != .fn_) return false;
    const d = s.decl ?? return false;
    if (d.data != .fn_decl) return false;
    for p in d.data.fn_decl.params {
        if (p.ty) |t| {
            if (t.data == .infer_type) return true;
        }
    }
    return false;
}

// x.group_join()（没有参数）：给 x；不是给 null
pub fn group_join_of(n: *ast.Node) ?*ast.Node {
    if (n.data != .call or n.data.call.args.len != 0 or n.data.call.callee.data != .field) return null;
    const f = n.data.call.callee.data.field;
    return if (f.name == "group_join") f.base else null;
}

// u.posts.sum(|p| => …) / min / max / avg / count_distinct：关系上的聚合（参数是 lambda；x.min(y) 那种两个值的不是）
pub fn is_rel_agg(c: ast.Call) bool {
    if (c.callee.data != .field or c.args.len == 0 or c.args[0].data != .lambda) return false;
    const nm = c.callee.data.field.name;
    if (is_join_text(nm)) return c.args.len == 2 and c.args[1].data == .string_lit; // u.posts.join_text(|p| => p.title, "、")
    if (c.args.len != 1) return false;
    return one_value_agg(nm);
}

// 拼成一段文字的两种：全部的、去重的；第二个参数是分隔符
pub fn is_join_text(name: []const u8) bool {
    return name == "join_text" or name == "join_text_distinct";
}

// 收一个 lambda、给一个值的聚合：分组的、关系上的都认这几个
pub fn one_value_agg(name: []const u8) bool {
    for x in ([_][]const u8{ "sum", "min", "max", "avg", "count_distinct", "sum_distinct", "avg_distinct" }) {
        if (x == name) return true;
    }
    return false;
}

fn is_comparison(op: Tok) bool {
    return switch (op) { .eq_eq, .bang_eq, .lt, .lt_eq, .gt, .gt_eq => true, else => false };
}

// 列可空，或者它所在的那行可能没配上（left join 的右边）
fn may_be_null(cx: *Cx, n: *ast.Node) bool {
    if (n.data is .field f) { // 直接看字段的声明：chain_type 给的是去掉可空的
        const bt = cx.chain_type(f.base);
        if (bt != null and bt.data == .struct_) {
            if (bt.data.struct_.field_index(f.name)) |i| {
                if (bt.data.struct_.fields.items[i].ty.data == .optional) return true;
            }
        }
    }
    var at = n;
    while (at.data == .field) at = at.data.field.base;
    if (at.data != .ident or at == n) return false;
    const i = cx.var_index(at.data.ident) ?? return false;
    return i < cx.nullable.len and cx.nullable[i];
}

// 一个 bool，值是什么不能当编译期知道的
fn some_bool(cx: *Cx) *ast.Node {
    return cx.mk(.{ .builtin_call = .{
        .name = "black_box",
        .args = mem.dupe(cx.al(), *ast.Node, &.{cx.mk(.{ .bool_lit = false })})
    } });
}

// select 的体（lambda 里，只为推结果的类型）：关系上的 count() / any(…) / sum(…)…… 在内存里没有对应的东西，换成同类型的替身——
// count 是 i64、any 是 bool，聚合是 源.rel("posts").max_of(|p| => p.title)（?R；avg 是 ?f64）；聚合只认 select 的那个实体的关系
pub fn select_stand_in(cx: *Cx, v: *ast.Node) *ast.Node {
    switch (v.data) {
        .anon_init, .typed_init => {
            const out = mem.dupe(cx.al(), ast.InitItem, row_items(v) ?? &.{});
            for *x in out {
                const was = x.value;
                if (nested_query(was) == null) x.value = select_stand_in(cx, was);
                if (x.value != was and x.value.span.end == x.value.span.begin) x.value.span = was.span; // 类型对不上时指着这一项
            }
            return row_with(cx, v, out);
        },
        .field => return nav_stand_in(cx, v) ?? through_empty(cx, v),
        .istring => return cx.str(""), // 文字模板：SQL 里拼出来的是文本（内存里的 $"…" 是插值、不是 []const u8）
        .as_expr => |x| { // 数 ↔ 文字：SQL 里是 CAST，语言里转不了，换成那个类型的一个值；可空的列不换（照旧报类型）
            const kind = cast_kind(x.ty) ?? return v;
            const t = cx.chain_type(x.value) ?? return v;
            if (may_be_null(cx, x.value) or (kind == "cast_text") == is_string(t)) return v;
            if (kind == "cast_text") return if (t.is_numeric()) cx.str("") else v;
            var nv = v.*;
            nv.data = .{ .as_expr = x };
            nv.data.as_expr.value = cx.mk(.{ .int_lit = "0" });
            const p = mem.create(cx.al(), ast.Node);
            p.* = nv;
            return p;
        },
        .in_expr => |x| return if (x.set.data == .query) some_bool(cx) else v,
        .if_expr => |x| { // if (t.title == "a") … else if …：两支各自换
            if (x.else_capture != null) return v;
            var held: ?*ast.Capture = null;
            if (x.capture) |c| { // if (e.parent) |p| … else …：p 照样是不空的那个
                held = mem.create(cx.al(), ast.Capture);
                held.* = c.*;
                held.quiet = true;
            }
            const p = mem.create(cx.al(), ast.Node);
            p.* = v.*;
            p.data = .{ .if_expr = .{
                .cond = if (held == null) some_bool(cx) else select_stand_in(cx, x.cond), // 只推两支的类型；条件对不对翻成 SQL 时查
                .then = select_stand_in(cx, x.then),
                .otherwise = if (x.otherwise) |o| select_stand_in(cx, o) else null,
                .capture = held,
                .else_capture = null
            } };
            return p;
        },
        .unwrap_error => |x| { // u.company.name.!
            const o = select_stand_in(cx, x);
            if (o == x) return v;
            const p = mem.create(cx.al(), ast.Node);
            p.* = v.*;
            p.data = .{ .unwrap_error = o };
            return p;
        },
        .unary => |x| {
            const o = select_stand_in(cx, x.operand);
            if (o == x.operand) return v;
            const p = mem.create(cx.al(), ast.Node);
            p.* = v.*;
            p.data = .{ .unary = .{ .op = x.op, .operand = o } };
            return p;
        },
        .binary => |x| { // u.company.name ?? "-"：两边各自换
            if (is_comparison(x.op)
                    and x.lhs.data != .null_lit
                    and x.rhs.data != .null_lit
                    and (may_be_null(cx, x.lhs) or may_be_null(cx, x.rhs))) {
                return some_bool(cx); // 可空的列和值比：SQL 里照写，语言里 ?T 和 T 比不了，这里只要它是 bool
            }
            const l = select_stand_in(cx, x.lhs);
            const r = select_stand_in(cx, x.rhs);
            if (l == x.lhs and r == x.rhs) return v;
            var nx = x;
            nx.lhs = l;
            nx.rhs = r;
            const p = mem.create(cx.al(), ast.Node);
            p.* = v.*;
            p.data = .{ .binary = nx };
            return p;
        },
        .call => |c| {
            if (scalar_query(c)) |qn| return scalar_stand_in(cx, qn) ?? v;
            if (is_free_sql_fn(cx, c.callee)) { // dates.format(a, l.order.made, "yyyy-MM")：参数里也能点到关系上去
                const args = mem.dupe(cx.al(), *ast.Node, c.args);
                var changed = false;
                for *x in args {
                    const was = x.*;
                    x.* = select_stand_in(cx, was);
                    changed = changed or x.* != was;
                }
                if (!changed) return v;
                var nc = c;
                nc.args = args;
                const p = mem.create(cx.al(), ast.Node);
                p.* = v.*;
                p.data = .{ .call = nc };
                return p;
            }
            // 参数是 $U 的用户函数（计算属性：体里用到关系）：先内联再换（按实体实例化时实体上没有关系的字段）
            if (c.callee.data == .ident and generic_fn(cx, c.callee) and cx.inline_depth < 16) {
                if (inline_call(cx, c)) |body| {
                    cx.inline_depth += 1;
                    defer cx.inline_depth -= 1;
                    return select_stand_in(cx, body);
                }
            }
            if (c.callee.data != .field) return v;
            const f = c.callee.data.field;
            if (cx.group_name != null and f.base.data == .ident and f.base.data.ident == cx.group_name) {
                cx.note_rows(v, c);
                return group_stand_in(cx, v, c);
            }
            const fb = agg_source(group_join_of(f.base) ?? f.base); // u.posts.group_join().count()：换法同 u.posts.count()
            if (free_agg(cx, c)) { // posts.count(|p| => p.user_id == u.id)：别的源上的子查询，聚合的类型从那个源推
                if (f.name == "count" or f.name == "count_distinct") return cx.as_i64(cx.mk(.{ .int_lit = "0" }));
                if (f.name == "any" or f.name == "all") return cx.mk(.{ .bool_lit = false });
                const from = agg_source(f.base);
                return shape_call(
                    cx, from, fmt.alloc_print(cx.al(), $"{f.name}_of"), agg_stand_in(cx, c.args[0], from, from)
                );
            }
            if (fb.data != .field) return v;
            if (nav_method(cx, v, c)) |r| return r;
            const rel = fb.data.field;
            const bt = cx.chain_type(rel.base) ?? return v;
            if (cx.relation_of(bt, rel.name) == null) { // 不是关系：JSON 列里的数组（o.body.items.count() / any(…)）也换
                const at = cx.chain_type(fb) ?? return v;
                const arr = if (at.data == .optional) at.data.optional else at;
                if (arr.data != .slice) return v;
                if (f.name == "count" and c.args.len == 0) return cx.as_i64(cx.mk(.{ .int_lit = "0" }));
                if (f.name == "any" and c.args.len <= 1) return cx.mk(.{ .bool_lit = false });
                return v;
            }
            if ((f.name == "count" and c.args.len <= 1) or f.name == "count_distinct")
                return cx.as_i64(cx.mk(.{ .int_lit = "0" }));
            if ((f.name == "any" and c.args.len <= 1) or f.name == "all") return cx.mk(.{ .bool_lit = false });
            if (!is_rel_agg(c)) return v;
            const rel_call = rel_chain(cx, fb) ?? {
                rep(
                    cx.b, "S002", v.span,
                    $"an aggregate over a relation in select works on a range variable's relations ({cx.vars.items[0]}.{rel.name}.{f.name}(…))"
                );
                cx.failed = true;
                return v;
            };
            return shape_call(
                cx, rel_call, fmt.alloc_print(cx.al(), $"{f.name}_of"), agg_stand_in(cx, c.args[0], fb, rel_call)
            );
        },
        else => return v,
    }
}

// 分组里的聚合 g.count(|u| => u.cards.any(…))：参数里用到关系的换成替身（行是分组前的实体，上面没有关系的字段）
fn group_stand_in(cx: *Cx, v: *ast.Node, c: ast.Call) *ast.Node {
    if (c.args.len == 0 or c.args[0].data != .lambda) return v;
    const l = c.args[0].data.lambda;
    if (l.params.len != 1 or l.body == null) return v;
    const was = mem.replace(&cx.group_name, null); // 里面的变量是行，不是组
    const body = body_stand_in(cx, l.params[0].pattern.name, cx.src, cx.entity, l.body);
    cx.group_name = was;
    if (body == l.body) return v;
    const args = mem.dupe(cx.al(), *ast.Node, c.args);
    args[0] = with_body(cx, c.args[0], body);
    const out = mem.create(cx.al(), ast.Node);
    out.* = v.*;
    out.data.call.args = args;
    return out;
}

// 导航到的列上调方法（s.class.name.to_upper_ascii(a)）：没有关联的行时整个是 null——if (替身) |x| x.方法(…) else null
fn nav_method(cx: *Cx, v: *ast.Node, c: ast.Call) ?*ast.Node {
    const f = c.callee.data.field;
    if (f.base.data != .field or is_rel_agg(c)) return null;
    const bt = cx.chain_type(f.base) ?? return null;
    const text = if (bt.data == .optional) bt.data.optional else bt;
    if (text.data != .slice or text.data.slice.elem != cx.b.tt().u8_t()) return null;
    const col = nav_stand_in(cx, f.base) ?? return null;
    const ty = check(cx.b, col, null).ty;
    const cap = mem.create(cx.al(), ast.Capture);
    cap.* = .{ .name = "nav_col", .span = cx.synth(), .quiet = true };
    const on = if (ty.data == .optional) cx.ident("nav_col") else col;
    const callee = mem.create(cx.al(), ast.Node);
    callee.* = c.callee.*;
    callee.data.field.base = on;
    const call = mem.create(cx.al(), ast.Node);
    call.* = .{ .span = v.span, .data = .{ .call = .{ .callee, .args = c.args } } };
    if (ty.data != .optional) return call;
    return cx.mk(.{ .if_expr = .{
        .cond = col,
        .capture = cap,
        .then = call,
        .else_capture = null,
        .otherwise = cx.mk(.null_lit)
    } });
}

// 经过关系的字段链（u.company.name、u.company.owner.name、整个 u.company）：多对一的导航，SQL 里是 LEFT JOIN 出来的列；
// lambda 里换成 源.rel("company").rel("owner").nav_of(|t| => t.name)（?R：没有关联的行时是 null）。认 select 的那个实体、嵌套投影的变量起头的链
pub fn nav_stand_in(cx: *Cx, v: *ast.Node) ?*ast.Node {
    var segs = RawList([]const u8){};
    defer segs.deinit(cx.al());
    var at = v;
    while (at.data == .field) {
        segs.push(cx.al(), at.data.field.name);
        at = at.data.field.base;
    }
    if (at.data != .ident) return null;
    var src = src_of(cx, at.data.ident) ?? return null; // 范围变量（from、join 的）、嵌套投影的变量：从它的源接着 .rel
    var lo: usize = 0; // 收的是从外往里：倒过来成 company、name 的次序
    var hi = segs.items.len;
    while (lo + 1 < hi) {
        hi -= 1;
        const tmp = segs.items[lo];
        segs.items[lo] = segs.items[hi];
        segs.items[hi] = tmp;
        lo += 1;
    }
    var t = cx.chain_type(at) ?? return null;
    var i: usize = 0;
    var all_required = true; // 一路都是 required 的关系：点出来的不可空（nav_req_of）
    while (i < segs.items.len) {
        const r = cx.relation_of(t, segs.items[i]) ?? break;
        if (!r.required) all_required = false;
        t = r.target ?? return null;
        src = cx.call(cx.field(src, "rel"), mem.dupe(cx.al(), *ast.Node, &.{cx.str(segs.items[i])}));
        i += 1;
    }
    if (i == 0) return null;
    const nm = "nav_row__";
    var body = cx.mk(.{ .ident = nm });
    for sg in segs.items[i..] {
        body = cx.field(body, sg);
    }
    const cap = mem.create(cx.al(), ast.Capture);
    cap.* = .{ .name = nm, .span = v.span, .quiet = true };
    const lam = cx.mk(.{ .lambda = .{
        .params = mem.dupe(cx.al(), ast.LambdaParam, &.{.{ .pattern = cap }}),
        .body = body
    } });
    return shape_call(cx, src, if (all_required) "nav_req_of" else "nav_of", lam);
}

// 经过可空的值对象的字段链（c.work.city，work 是 ?Address；值对象里的值对象一样）：库里那几列都是 NULL 时值是 null，
// 照 c.work?.city 推类型（条件、排序里本来就这样：它们不当代码查，直接翻成列）。没有这样的环节给原来的节点
fn through_empty(cx: *Cx, v: *ast.Node) *ast.Node {
    if (v.data != .field) return v;
    const f = v.data.field;
    const base = through_empty(cx, f.base);
    var opt = f.opt;
    if (f.base.data is .field g) {
        if (cx.chain_type(g.base)) |bt| {
            if (bt.data == .struct_) {
                if (bt.data.struct_.field_index(g.name)) |i| {
                    const sf = bt.data.struct_.fields.items[i];
                    if (sf.ty.data == .optional and embedded_struct(sf) != null) opt = true;
                }
            }
        }
    }
    if (base == f.base and opt == f.opt) return v;
    const p = mem.create(cx.al(), ast.Node);
    p.* = v.*;
    p.data = .{ .field = .{ .base, .name = f.name, .name_span = f.name_span, .opt } };
    return p;
}

// 值对象 vt（item 取到它）的每个字段一列；字段又是值对象（结构体）的接着展开（u.home.geo.lat）
fn embed_columns(cx: *Cx, item: *ast.Node, vt: *Type, ids: *RawList(u32)) void {
    for leaf in vt.data.struct_.fields.items {
        const sub = cx.field(item, leaf.name);
        if (embedded_struct(leaf)) |inner| {
            if (inner.data == .struct_) {
                embed_columns(cx, sub, inner, ids);
                continue;
            }
        }
        ids.push(cx.al(), cx.ser(sub));
    }
}

// 实体的字段带着叫 Embed 的属性（basalt-query 的值对象）、类型是结构体或者带标签的联合（或它们的可空）：给那个类型
pub fn embedded_struct(sf: StructField) ?*Type {
    var embed = false;
    for u in sf.udas {
        if (u.ty.data == .struct_ and u.ty.data.struct_.named.display == "Embed") embed = true;
    }
    if (!embed) return null;
    const t = if (sf.ty.data == .optional) sf.ty.data.optional else sf.ty;
    return if (t.data == .struct_ or t.data == .union_) t else null;
}

// select 的一项：套着的对象（.stats = .{ .posts = u.posts.count(), … }）按叶子拆成一列一列（次序同字段，解码时按 #is_anon 拼回），别的是一列
pub fn flat_select(cx: *Cx, v: *ast.Node, ids: *RawList(u32)) void {
    if (list_of(cx, v)) |name| {
        rep(
            cx.b, "S002", v.span,
            $"'{name}' is a list of rows: select it as a field ('.{name} = …') at the top level, or pick from it with .{name}.select(|x| => …)"
        );
        cx.failed = true;
        return;
    }
    if (entity_of(cx, v)) |et| { // 整个实体（.user = u、.company = u.company、嵌套投影的 select p）：展开成它的每一列（解码时按字段接着读回实体）
        for sf in et.data.struct_.fields.items {
            const item = cx.field(v, sf.name);
            if (embedded_struct(sf)) |vt| { // 值对象（basalt-query 的 @Embed）：它的每个字段一列（u.home.city …）
                if (vt.data is .union_ ut) { // 多态：一列标签（是哪个变体），再是每个变体的每个字段一列
                    ids.push(cx.al(), cx.ser(item));
                    for vr in ut.variants.items {
                        const p = vr.payload;
                        if (p.data != .struct_) continue;
                        for leaf in p.data.struct_.fields.items {
                            ids.push(cx.al(), cx.ser(cx.field(cx.field(item, vr.name), leaf.name)));
                        }
                    }
                    continue;
                }
                embed_columns(cx, item, vt, ids);
                continue;
            }
            ids.push(cx.al(), cx.ser(item));
        }
        return;
    }
    if (v.data == .call and cx.inline_depth < 16) {
        // 函数返回一行（体是 return .{ … }）：以前的视图写法。函数体照普通代码查，导航、嵌套的列表写不了——改成 query.view
        if (inline_call(cx, v.data.call)) |body| {
            if (body.data == .anon_init) {
                rep(
                    cx.b, "S002", v.span,
                    $"a function that builds a row can't be selected; declare a view instead: 'const v = query.view(Schema, Entity, |p| => .{{ … }})'"
                );
                cx.failed = true;
                return;
            }
        }
    }
    const its = (if (v.data == .typed_init and !cx.uses_var(v)) null else row_items(v)) ?? { // 不用范围变量的 T{ … } 是一个算好的值
        ids.push(cx.al(), cx.ser(v));
        return;
    };
    for x in its {
        if (nested_query(x.value) != null) {
            rep(
                cx.b, "S002", x.value.span,
                $"a nested projection goes at the top level of select, not inside another object"
            );
            cx.failed = true;
            continue;
        }
        flat_select(cx, x.value, ids);
    }
}

// 视图当整个 select、或者 select 里的一项：post_card(p)（链里写的 select(post_card) 在 query_chain 里已经是这个样子）。
// 换成视图的 lambda 的体、参数换成 p，体里的链（u.posts.select(…)）改写成嵌套的查询；不是视图的原样给回。
// 视图的名字在这里照普通的表达式查一遍：算用过，LSP 能着色、跳到声明
pub fn expand_view(cx: *Cx, v: *ast.Node) *ast.Node {
    if (v.data != .call or v.data.call.args.len != 1) return v;
    const c = v.data.call;
    var home = cx.b.x.c;
    const lam = view_lambda(cx, c.callee, &home) ?? {
        // select(名字) 合成的调用（实参没有长度）：这个名字不是视图
        const arg = c.args[0];
        if (arg.data == .ident
                and arg.span.end == arg.span.begin
                and (c.callee.data == .ident or c.callee.data == .field)) {
            rep(cx.b, "S002", c.callee.span, $"'select' takes (|x| => …) or a view (query.view); this is not a view");
            cx.failed = true;
            return cx.mk(.error_node);
        }
        return v;
    };
    const l = lam.data.lambda;
    const body = l.body ?? return v;
    if (homed(cx, c.callee) == null) { // 贴进来的体里的名字在它自己的文件里查过了
        const vt = check(cx.b, c.callee, null).ty;
        const want: ?*Type = if (type_member(cx.b.x.c.w, vt, "Entity")) |es| es.ty else null;
        const got = cx.chain_type(c.args[0]);
        if (want != null and got != null and got != want and !(got.data == .optional and got.data.optional == want)) {
            rep(
                cx.b, "S002", v.span,
                $"this view is for rows of {tname(cx.b, want)}; the row here is {tname(cx.b, got)}"
            );
            cx.failed = true;
            return cx.mk(.error_node);
        }
    }
    cx.views += 1;
    if (l.params.len != 1 or cx.views > 64) {
        const why = if (l.params.len != 1) "a view's lambda takes one parameter, the row"
            else "views nest too deep here (does a view select itself?)";
        rep(cx.b, "S002", v.span, why);
        cx.failed = true;
        return cx.mk(.error_node);
    }
    const ps = [_]ast.Param{.{ .name = l.params[0].pattern.name }};
    const out = subst(cx, home, body, &ps, c.args) ?? {
        rep(
            cx.b, "S002", v.span,
            $"this view can't be used here: its lambda may use its parameter, literals, functions of its own module and other views"
        );
        cx.failed = true;
        return cx.mk(.error_node);
    };
    var scope = RawList([]const u8){};
    defer scope.deinit(cx.al());
    scope.append_slice(cx.al(), cx.vars.items);
    for e in cx.extra.items { scope.push(cx.al(), e.name); }
    nest_chains(cx.b, out, scope.items);
    if (!settle_rows(cx.b, out, scope.items)) {
        cx.failed = true;
        return cx.mk(.error_node);
    }
    return open_views(cx, out);
}

// select 的值里的视图都展开：它自己是视图，或者是 .{ … }、里面某一项（一层层往里）是视图
pub fn open_views(cx: *Cx, v: *ast.Node) *ast.Node {
    if (v.data == .call) return expand_view(cx, v);
    const its = row_items(v) ?? return v;
    var out: ?[]ast.InitItem = null; // 有展开的才拷一份
    for given, i in its, [0..) {
        const opened = open_views(cx, given.value);
        if (opened == given.value) continue;
        if (out == null) out = mem.dupe(cx.al(), ast.InitItem, its);
        out[i].value = opened;
    }
    return row_with(cx, v, out ?? return v);
}

// select 里直接写一对多的关系（.posts = u.posts）：就是 u.posts.select(|p| => p)，子行整个读出来（对照 easy-query 的 include）
pub fn whole_list(cx: *Cx, it: ast.InitItem) ast.InitItem {
    if (list_of(cx, it.value) == null) return it;
    const row = "_#row";
    const span = ast.Span{ .begin = it.value.span.begin, .end = it.value.span.begin }; // 写不出来的变量：不占地方，LSP 不看
    const q = mem.create(cx.al(), ast.Query);
    q.* = .{
        .clauses = mem.dupe(cx.al(), ast.QueryClause, &.{
            .{ .kind = .from, .name = row, .name_span = span, .expr = it.value, .span = it.value.span }
        }),
        .select = cx.ident(row),
        .select_span = span
    };
    const n = mem.create(cx.al(), ast.Node);
    n.* = .{ .span = it.value.span, .data = .{ .query = q } };
    var out = it;
    out.value = n;
    return out;
}

// v 是一对多、多对多的关系本身（u.posts）：给它的名字；别的给 null
fn list_of(cx: *Cx, v: *ast.Node) ?[]const u8 {
    if (v.data != .field or entity_of(cx, v) == null) return null;
    const f = v.data.field;
    const r = cx.relation_of(cx.chain_type(f.base) ?? return null, f.name) ?? return null;
    return if (r.many) f.name else null;
}

pub fn nested_query(v: *ast.Node) ?*ast.Node {
    if (v.data == .query) return v;
    if (v.data == .call and v.data.call.args.len == 1 and v.data.call.callee.data == .field) {
        const f = v.data.call.callee.data.field;
        if (f.name == "take" and f.base.data == .query) return f.base;
    }
    return null;
}

pub fn nested_item(cx: *Cx, it: ast.InitItem, terms: *RawList(ast.InitItem), count: *usize) ?*ast.Node {
    const b = cx.b;
    const qn = nested_query(it.value).!;
    if (it.value.data == .call) // (u.posts.….select(…)).take(n)：每个父行取前几条
        cx.note_step(it.value.data.call.callee.data.field.name_span, "take(n): the first n rows for each parent row");
    const nq = qn.data.query;
    const c0 = &nq.clauses[0];
    const src = c0.expr ?? return null;
    const root_name = cx.vars.items[0];
    // 关系的基：select 的那个实体，或者外一层嵌套投影的范围变量（两层：.comments = p.comments.select(…)）
    var owner_src: ?*ast.Node = null;
    if (c0.kind == .from and src.data == .field and src.data.field.base.data == .ident) {
        const bn = src.data.field.base.data.ident;
        if (bn == root_name) owner_src = cx.src;
        for e in cx.extra.items {
            if (e.name == bn) owner_src = e.src;
        }
    }
    if (owner_src == null) {
        rep(
            b, "S002", qn.span,
            $"a nested projection reads a relation of the selected entity (or of the outer nested projection's row): {root_name}.posts.select(|p| => …)"
        );
        cx.failed = true;
        return null;
    }
    const rel = src.data.field.name;
    const vi = nested_var_base + count.*;
    count.* += 1;
    const my_src = cx.call(cx.field(owner_src, "rel"), mem.dupe(cx.al(), *ast.Node, &.{cx.str(rel)}));
    cx.extra.push(cx.al(), .{ .name = c0.name, .idx = vi, .src = my_src });
    // LSP：关系名指到实体的 relations 那一项，内层的范围变量（p）有声明、类型是关系的目标实体（p.title 的字段也能查）
    var target: ?*Type = null;
    if (cx.chain_type(src.data.field.base)) |bt| {
        if (cx.relation_of(bt, rel)) |r| {
            cx.note_relation(src.data.field.name_span, rel, r);
            target = r.target;
        }
    }
    cx.lambda_vars.push(cx.al(), .{ .name = c0.name, .span = c0.name_span, .ty = target });
    defer _ = cx.lambda_vars.pop();
    cx.note_params(nq);
    const owner = cx.ser(src.data.field.base);
    const was_in = cx.in_nested; // 两层时外一层的要恢复
    const was_self = cx.nested_self;
    const was_outer = cx.nested_outer;
    cx.in_nested = true;
    cx.nested_self = c0.name;
    cx.nested_outer = cx.vars.items.len;
    defer {
        cx.in_nested = was_in;
        cx.nested_self = was_self;
        cx.nested_outer = was_outer;
    }
    var wheres = RawList(u32){};
    var orders = RawList(ast.InitItem){};
    for *c, i in nq.clauses, [0..) {
        if (i == 0) continue;
        switch (c.kind) {
            .where => wheres.push(cx.al(), cx.ser(c.expr.!)),
            .orderby => {
                for key in c.keys {
                    orders.push(
                        cx.al(),
                        cx.item(
                            "",
                            cx.anon(&.{
                                cx.item("node", cx.int(cx.ser(key.expr))),
                                cx.item("desc", cx.mk(.{ .bool_lit = key.desc }))
                            })
                        )
                    );
                }
            },
            else => {
                rep(b, "S002", c.span, $"a nested projection supports where, order_by and select");
                cx.failed = true;
            },
        }
    }
    const nsel = open_views(cx, nq.select ?? {
        rep(b, "S002", nq.select_span, $"a nested projection needs a select(|p| => …)");
        cx.failed = true;
        return null;
    });
    var ids = RawList(u32){};
    var body = nsel; // lambda 里的体：再一层的嵌套投影、关系上的聚合换成替身
    switch (nsel.data) {
        .anon_init, .typed_init => {
            var new_items = RawList(ast.InitItem){};
            for given in row_items(nsel) ?? &.{} {
                const x = whole_list(cx, given);
                var changed = x;
                if (nested_query(x.value) != null) { // 两层：子行里再有一对多的列表
                    changed.value = nested_item(cx, x, terms, count) ?? continue;
                } else {
                    flat_select(cx, x.value, &ids);
                    changed.value = select_stand_in(cx, x.value);
                }
                new_items.push(cx.al(), changed);
            }
            body = row_with(cx, nsel, new_items.to_owned_slice(cx.al()));
        },
        else => {
            flat_select(cx, nsel, &ids); // select p：整个实体展开成列
            body = select_stand_in(cx, nsel);
        },
    }
    cx.extra.items = cx.extra.items[0 .. cx.extra.items.len - 1];
    terms.push(cx.al(), cx.item("", cx.anon(&.{
        cx.item("field", cx.str(it.name)),
        cx.item("owner", cx.int(owner)),
        cx.item("rel", cx.str(rel)),
        cx.item("var_", cx.int(vi)),
        cx.item("select", index_list(cx, ids.to_owned_slice(cx.al()))),
        cx.item("wheres", index_list(cx, wheres.to_owned_slice(cx.al()))),
        cx.item("orders", cx.addr(cx.anon(orders.to_owned_slice(cx.al())))),
        cx.item("limit", cx.int(if (qn != it.value) cx.ser(as_limit(cx, it.value.data.call.args[0])) + 1 else 0)),
    })));
    // 替身：源.rel("posts").nest(|p| => nsel)
    const cap = mem.create(cx.al(), ast.Capture);
    cap.* = .{ .name = c0.name, .span = c0.name_span, .quiet = true };
    const lam = cx.mk(.{ .lambda = .{
        .params = mem.dupe(cx.al(), ast.LambdaParam, &.{.{ .pattern = cap }}),
        .body = body
    } });
    return cx.call(cx.field(my_src, "nest"), mem.dupe(cx.al(), *ast.Node, &.{lam}));
}

// take(n) 的 n：字面量直接用，别的当 i64 参数（字面量的算式推不出类型）
pub fn as_limit(cx: *Cx, n: *ast.Node) *ast.Node {
    if (n.data == .int_lit) return n;
    return cx.as_i64(n);
}
