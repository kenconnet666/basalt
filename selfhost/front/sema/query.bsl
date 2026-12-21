//*
查询写法（syntax.md 第 14 节，同 C++ 的 check/query.cpp）：整个查询展开成循环——from / join 是一层循环，where 是 if，
let / select … into y 是局部变量；for y in (查询) 的体放在最里层（break 跳出整个、continue 到最里层的下一个）；
collect list(a) 收进 List（出错时放掉收了的、交出错误）；orderby 先把当时的范围变量收成记录、用 std.core.sort.sort_by 排好（稳定）
再接着查；group … by … collect map(a) 收成 HashMap(K, RawList(V))；聚合（collect count / sum / min …）展开成循环里的累加；
不收的查询当值是一个惰性的序列（std.core.co 的有栈生成器）。
*//

import std.core.mem;
import std.core.fmt;
import std.core.collections.{List, RawList};
import basalt.syntax.ast;
import .hir;
import .types;

// 一次展开：all 包住整个查询（break 跳出它）；inner 是最里层的循环（continue 到它的下一个）；vars 是现在看得见的范围变量；
// tail 往最里层写（select 之后）
const QueryRun = struct {
    q: *const ast.Query,
    all: *hir.While,
    inner: ?*hir.While = null,
    vars: RawList(*hir.Local) = .{},
    raw: ?*hir.Local = null, // left join：范围变量没包成 ?T 的那个（比较键时 o 指它：键里的 o.user_id 是 u32，不是 ?u32）
    elem_ty: ?*Type = null, // query_source 最近一次绑的范围变量的类型（left join 没匹配上时要自己声明同类型的 null）
    tail: Fn(*hir.Block, *QueryRun) void, // 第二个参数是这次展开自己（最里层的循环、范围变量）
};

// std 的泛型类型的实例（RawList(T)、HashMap(K, V)）：在它所在的模块里造；没 import 时报 S004
fn std_instance(b: *Body, module: []const u8, name: []const u8, args: []const *Type, at: ast.Span) ?*Type {
    const w = b.x.c.w;
    const s = std_decl(w, module, name);
    if (s == null or s.kind != .ctor) {
        rep(b, "S004", at, $"this needs {module}.{name} (import std.core.collections)");
        return null;
    }
    var given: RawList(hir.Value) = .{};
    defer given.deinit(b.al());
    for t in args { given.push(b.al(), .{ .ty = t }); }
    const t = type_instance(&w.mods[s.owner], s.decl.!.data.var_decl, &given, b.at(at));
    return if (is_err(t)) null else t;
}

// 调 std 的泛型函数 module.name：fixed[k] 是第 k 个形参的编译期实参（类型这些），args[k] 是运行时的实参；
// 找不到报 S004（need 是让人 import 的模块），给 null
fn std_call(b: *Body, module: []const u8, name: []const u8, need: []const u8, fixed: []const ?hir.Value, args: []const ?*hir.Expr, s: ast.Span) ?*hir.Expr {
    const w = b.x.c.w;
    const ss = std_decl(w, module, name);
    if (ss == null or ss.kind != .fn_) {
        rep(b, "S004", s, $"this needs {module}.{name} (import {need})");
        return null;
    }
    const sf = ss.decl.!.data.fn_decl;
    const np = sf.params.len;
    const fx = mem.alloc(b.al(), ?hir.Value, np);
    const checked = mem.alloc(b.al(), ?*hir.Expr, np);
    const lams = mem.alloc(b.al(), ?*ast.Node, np);
    for k in [0..np) {
        fx[k] = if (k < fixed.len) fixed[k] else null;
        checked[k] = if (k < args.len) args[k] else null;
        lams[k] = null;
    }
    const inst = fn_instance(b, &w.mods[ss.owner], sf, null, fx, checked, lams, s) ?? return null;
    var call_args = List(*hir.Expr).init(b.al());
    const ips = inst.ty.!.data.function.params;
    for x in args {
        const e = x ?? continue; // 编译期的那几个不在运行时的形参里
        if (call_args.items.len < ips.len) call_args.push(coerce(b, e, ips[call_args.items.len]));
    }
    return mk(b, inst.ty.!.data.function.ret, s, .{ .call = .{ .callee = inst, .args = call_args.to_owned_slice() } });
}

// 选出来的值（最里层的作用域里查）：字面量要有类型
fn query_select(b: *Body, q: *const ast.Query) *hir.Expr {
    const sel = q.select ?? return error_expr(b, q.select_span);
    const v = check(b, sel, null);
    if (v.ty.is_untyped()) {
        rep(b, "S006", sel.span, $"give the selected value a type: '{n_text(b, sel.span)} as u32'");
        return error_expr(b, sel.span);
    }
    return v;
}

// 一个 from / join 的数据源：一层循环，c.name 绑上当前的元素（在新的作用域里），inner 往循环体里接着写
fn query_source(b: *Body, r: *QueryRun, c: *const ast.QueryClause, out: *hir.Block, nullable: bool, inner: Fn(*hir.Block) void) bool {
    const s = c.span;
    const tt = b.tt();
    const loop = new_while(b);
    const body = new_block(b, s);
    var elem: *hir.Expr = undefined; // 循环体里当前的元素（还没绑名字）
    const src_n = c.expr.!;
    if (src_n.data == .range) { // lo..hi
        const rg = src_n.data.range;
        var lo = check(b, rg.lo ?? return false, null);
        var hi = if (rg.hi) |h| check(b, h, null) else error_expr(b, src_n.span);
        if (!unify(b, &lo, &hi, src_n.span)) return false;
        const t = if (lo.ty.is_untyped()) tt.usize_t() else lo.ty;
        lo = coerce(b, lo, t);
        hi = coerce(b, hi, t);
        if (!t.is_int()) {
            rep(b, "S002", src_n.span, $"a range needs integers, found {tname(b, t)}");
            return false;
        }
        const i = hidden_local(b, "__i", t, s);
        i.is_mut = true;
        const end = hidden_local(b, "__hi", t, s);
        out.stmts.push(b.al(), var_stmt(b, s, i, lo));
        out.stmts.push(b.al(), var_stmt(b, s, end, hi));
        loop.cond = mk(b, tt.bool_t, s, .{ .compare = .{ .op = if (rg.inclusive) .le else .lt, .lhs = local_ref(b, i, s), .rhs = local_ref(b, end, s) } });
        loop.cont = st(b, s, .{ .compound_assign = .{ .op = .add_wrap, .lhs = local_ref(b, i, s), .rhs = mk(b, t, s, .{ .int = 1 }) } });
        elem = local_ref(b, i, s);
    } else {
        var src = check(b, src_n, null);
        if (is_err(src.ty)) return false;
        var t = src.ty;
        if (t.data == .pointer and !t.data.pointer.many and t.data.pointer.elem.data == .array) {
            src = mk(b, t.data.pointer.elem, s, .{ .deref = src });
            t = t.data.pointer.elem;
        }
        if (t.data == .struct_) { // List：它的 items
            if (t.data.struct_.field_index("items")) |ii| {
                const ft = t.data.struct_.fields.items[ii].ty;
                if (ft.data == .slice) {
                    src = mk(b, ft, s, .{ .field = .{ .base = src, .index = ii as u32 } });
                    t = ft;
                }
            }
        }
        const nd = t.named();
        if (t.data == .slice or t.data == .array) {
            const seq = hoist(b, src, out, "__seq");
            const i = hidden_local(b, "__i", tt.usize_t(), s);
            i.is_mut = true;
            const n = hidden_local(b, "__n", tt.usize_t(), s);
            out.stmts.push(b.al(), var_stmt(b, s, n, mk(b, tt.usize_t(), s, .{ .len = seq })));
            out.stmts.push(b.al(), var_stmt(b, s, i, mk(b, tt.usize_t(), s, .{ .int = 0 })));
            loop.cond = mk(b, tt.bool_t, s, .{ .compare = .{ .op = .lt, .lhs = local_ref(b, i, s), .rhs = local_ref(b, n, s) } });
            loop.cont = st(b, s, .{ .compound_assign = .{ .op = .add_wrap, .lhs = local_ref(b, i, s), .rhs = mk(b, tt.usize_t(), s, .{ .int = 1 }) } });
            const et = if (t.data == .slice) t.data.slice.elem else t.data.array.elem;
            elem = mk(b, et, s, .{ .index = .{ .base = seq, .index = local_ref(b, i, s), .checked = false } });
        } else if (nd != null and (nd.methods.contains("next") or nd.methods.contains("iter"))) {
            // 迭代器：next(self: *Self) ?T；容器先 iter() 拿迭代器
            var it_v = src;
            if (!nd.methods.contains("next")) {
                if (!is_place(src)) src = hoist(b, src, out, "__src");
                it_v = method_call(b, src, "iter", &.{}, s) ?? return false;
            }
            const it = hidden_local(b, "__it", it_v.ty, s);
            it.is_mut = true;
            out.stmts.push(b.al(), var_stmt(b, s, it, it_v));
            const nx = method_call(b, local_ref(b, it, s), "next", &.{}, s) ?? return false;
            if (nx.ty.data != .optional) {
                rep(b, "S002", src_n.span, $"a query's 'next()' returns ?T, found {tname(b, nx.ty)}");
                return false;
            }
            const o = hidden_local(b, "__next", nx.ty, s);
            body.stmts.push(b.al(), var_stmt(b, s, o, nx));
            const empty = mk(b, tt.bool_t, s, .{ .unary = .{ .op = .not, .operand = mk(b, tt.bool_t, s, .{ .opt_has = local_ref(b, o, s) }) } });
            body.stmts.push(b.al(), st(b, s, .{ .if_ = .{ .cond = empty, .then = st(b, s, .{ .break_ = .{ .target = loop } }), .otherwise = null } }));
            elem = mk(b, nx.ty.data.optional, s, .{ .opt_value = .{ .opt = local_ref(b, o, s), .checked = false } });
        } else {
            rep(b, "S002", src_n.span, $"a query takes an array, a slice, a range, a List or something with 'next()' / 'iter()', found {tname(b, src.ty)}");
            return false;
        }
    }
    b.push_scope();
    if (nullable) { // left join：范围变量是 ?T；没包的那个另存一份给比较键用
        const raw = hidden_local(b, "__raw", elem.ty, c.name_span); // 键里的 o 指它：声明处登记成用户写的 o
        raw.index_name = c.name;
        body.stmts.push(b.al(), var_stmt(b, s, raw, elem));
        r.raw = raw;
        elem = mk(b, tt.optional(elem.ty), s, .{ .opt_wrap = local_ref(b, raw, s) });
    }
    r.elem_ty = elem.ty;
    const x = declare_query_var(b, c.name, c.name_span, elem.ty);
    x.query_nullable = nullable;
    body.stmts.push(b.al(), var_stmt(b, s, x, elem));
    const nvars = r.vars.items.len;
    r.vars.push(b.al(), x);
    const outer_inner = r.inner;
    r.inner = loop;
    inner(body);
    r.inner = outer_inner;
    r.vars.items = r.vars.items[0..nvars];
    b.pop_scope();
    loop.body = st(b, s, .{ .block = body });
    out.stmts.push(b.al(), st(b, s, .{ .while_ = loop }));
    return true;
}

fn declare_query_var(b: *Body, name: []const u8, span: ast.Span, ty: *Type) *hir.Local {
    const l = mem.create(b.al(), hir.Local);
    l.* = .{ .name, .ty, .span = b.at(span) };
    if (b.find_local(name)) |prev| {
        rep(b, "S003", span, $"'{name}' shadows another local; give it another name");
        b.x.c.note(prev.span, "the other one is here");
    }
    b.locals.push(b.al(), l);
    b.names.push(b.al(), .{ .name, .local = l });
    return l;
}

// join 的体：两边的键相等才往下走（left join 还要记下“配上了”）
// raw_name：键里要当没包 ?T 的那个变量（left join 是 join 自己的变量，right join 是左边的）
fn join_match(b: *Body, r: *QueryRun, c: *const ast.QueryClause, i: usize, last: usize, body: *hir.Block, matched: ?*hir.Local, raw_name: []const u8) void {
    const nnames = b.names.items.len;
    if (matched != null) b.names.push(b.al(), .{ .name = raw_name, .local = r.raw.! }); // 键里的 o 是没包 ?T 的
    var kl = check(b, c.key_l.!, null);
    var kr = check(b, c.key_r.!, null);
    b.names.items = b.names.items[0..nnames];
    if (is_err(kl.ty) or is_err(kr.ty)) return;
    const w = b.x.c.w;
    const mark = w.mark();
    if (!unify(b, &kl, &kr, c.span)) {
        w.rewind(mark);
        rep(b, "S002", .{ .begin = c.key_l.!.span.begin, .end = c.key_r.!.span.end }, $"the keys of 'join' don't match: operands don't match: {tname(b, kl.ty)} and {tname(b, kr.ty)}");
        return;
    }
    const eq = value_eq(b, kl, kr, c.span);
    if (eq == null) {
        rep(b, "S002", c.key_l.!.span, $"the keys of 'join' can't be compared with == ({tname(b, kl.ty)})");
        return;
    }
    const then = new_block(b, c.span);
    if (matched) |m| then.stmts.push(b.al(), st(b, c.span, .{ .assign = .{ .lhs = local_ref(b, m, c.span), .rhs = mk(b, b.tt().bool_t, c.span, .{ .bool_ = true }) } }));
    query_clauses(b, r, i + 1, last, then);
    body.stmts.push(b.al(), st(b, c.span, .{ .if_ = .{ .cond = eq, .then = st(b, c.span, .{ .block = then }), .otherwise = null } }));
}

// from x in xs right join y in ys on kx equals ky（clauses[0]、[1]）：循环倒过来——外层 ys 的每个 y，内层 xs 的每个 x（?T），键对上才往下走；
// y 一个也没配上就把 x 绑成 null 再走一遍后面的。xs 每个 y 都要重新走一遍，所以得是能重复遍历的（数组、切片、List、区间）
fn right_join(b: *Body, r: *QueryRun, last: usize, out: *hir.Block) void {
    const c0 = &r.q.clauses[0];
    const c1 = &r.q.clauses[1];
    const s = c1.span;
    const tt = b.tt();
    _ = query_source(b, r, c1, out, false, |body| => {
        const matched = hidden_local(b, "__matched", tt.bool_t, s);
        matched.is_mut = true;
        body.stmts.push(b.al(), var_stmt(b, s, matched, mk(b, tt.bool_t, s, .{ .bool_ = false })));
        if (!query_source(b, r, c0, body, true, |inner| => join_match(b, r, c1, 1, last, inner, matched, c0.name))) return;
        const none = new_block(b, s);
        b.push_scope();
        const x = declare_query_var(b, c0.name, c0.name_span, r.elem_ty.!);
        x.query_nullable = true;
        none.stmts.push(b.al(), var_stmt(b, s, x, mk(b, x.ty, s, .opt_none)));
        const nvars = r.vars.items.len;
        r.vars.push(b.al(), x);
        query_clauses(b, r, 2, last, none);
        r.vars.items = r.vars.items[0..nvars];
        b.pop_scope();
        const unmatched = mk(b, tt.bool_t, s, .{ .unary = .{ .op = .not, .operand = local_ref(b, matched, s) } });
        body.stmts.push(b.al(), st(b, s, .{ .if_ = .{ .cond = unmatched, .then = st(b, s, .{ .block = none }), .otherwise = null } }));
    });
}

// clauses[i..last) 展开进 out；都展开完时调 r.tail（最里层，select 之后）
fn query_clauses(b: *Body, r: *QueryRun, i: usize, last: usize, out: *hir.Block) void {
    if (i == last) {
        r.tail(out, r);
        return;
    }
    const tt = b.tt();
    const c = &r.q.clauses[i];
    switch (c.kind) {
        .from => {
            if (i == 0 and i + 1 < last and r.q.clauses[i + 1].kind == .right_join) {
                right_join(b, r, last, out);
                return;
            }
            _ = query_source(b, r, c, out, false, |body| => query_clauses(b, r, i + 1, last, body));
        },
        .right_join => rep(b, "S002", c.span, $"'right join' must directly follow the first 'from' (from x in xs right join y in ys on …)"),
        .join => { // join y in ys on kx equals ky：又一层循环，先比两边的键
            _ = query_source(b, r, c, out, false, |body| => join_match(b, r, c, i, last, body, null, c.name));
        },
        .left_join => { // left join y in ys on kx equals ky：y 是 ?T；一个也没配上就把 y 绑成 null 再走一遍后面的
            const s = c.span;
            const matched = hidden_local(b, "__matched", tt.bool_t, s);
            matched.is_mut = true;
            out.stmts.push(b.al(), var_stmt(b, s, matched, mk(b, tt.bool_t, s, .{ .bool_ = false })));
            if (!query_source(b, r, c, out, true, |body| => join_match(b, r, c, i, last, body, matched, c.name))) return;
            const none = new_block(b, s);
            b.push_scope();
            const x = declare_query_var(b, c.name, c.name_span, r.elem_ty.!);
            x.query_nullable = true;
            none.stmts.push(b.al(), var_stmt(b, s, x, mk(b, x.ty, s, .opt_none)));
            const nvars = r.vars.items.len;
            r.vars.push(b.al(), x);
            query_clauses(b, r, i + 1, last, none);
            r.vars.items = r.vars.items[0..nvars];
            b.pop_scope();
            const unmatched = mk(b, tt.bool_t, s, .{ .unary = .{ .op = .not, .operand = local_ref(b, matched, s) } });
            out.stmts.push(b.al(), st(b, s, .{ .if_ = .{ .cond = unmatched, .then = st(b, s, .{ .block = none }), .otherwise = null } }));
        },
        .where => {
            // 条件是 bool，或者 ?bool：null 表示“没有这个条件”（动态条件不用拼接：where if (min_age) |a| u.age >= a else null）
            b.query_cmp += 1;
            var cond = check(b, c.expr.!, null);
            b.query_cmp -= 1;
            if (cond.ty.data == .optional and cond.ty.data.optional == tt.bool_t) {
                const h = hoist(b, cond, out, "__where");
                const none = mk(b, tt.bool_t, c.span, .{ .unary = .{ .op = .not, .operand = mk(b, tt.bool_t, c.span, .{ .opt_has = h }) } });
                const value = mk(b, tt.bool_t, c.span, .{ .opt_value = .{ .opt = h, .checked = false } });
                cond = mk(b, tt.bool_t, c.span, .{ .logical = .{ .lhs = none, .rhs = value, .is_and = false } });
            } else {
                cond = coerce(b, cond, tt.bool_t);
            }
            const then = new_block(b, c.span);
            query_clauses(b, r, i + 1, last, then);
            out.stmts.push(b.al(), st(b, c.span, .{ .if_ = .{ .cond, .then = st(b, c.span, .{ .block = then }), .otherwise = null } }));
        },
        .let, .into => {
            var v = check(b, c.expr.!, null);
            if (v.ty.is_untyped()) {
                rep(b, "S006", c.expr.!.span, $"give this value a type: '{n_text(b, c.expr.!.span)} as u32'");
                v = error_expr(b, c.expr.!.span);
            }
            b.push_scope();
            const l = declare_query_var(b, c.name, c.name_span, v.ty);
            out.stmts.push(b.al(), var_stmt(b, c.span, l, v));
            const nvars = r.vars.items.len;
            r.vars.push(b.al(), l);
            query_clauses(b, r, i + 1, last, out);
            r.vars.items = r.vars.items[0..nvars];
            b.pop_scope();
        },
        .orderby => rep(b, "S002", c.span, $"'orderby' collects and sorts first: end the query with 'collect list(a)'"),
        .group => rep(b, "S002", c.span, $"'group … into' collects the groups first: end the query with 'collect list(a)' / 'collect set(a)' / 'collect map(a)'"),
    }
}

// for y in (查询) 体：查询展开成循环、体在最里层；break（带标签的同样）跳出整个，continue 到最里层的下一个
pub fn query_for(b: *Body, n: *ast.Node, f: *ast.For, q: *const ast.Query) ?*hir.Stmt {
    if (q.into != .none) {
        rep(b, "S002", q.into_span, $"a loop takes the query itself: drop 'into …' (or store the list and loop over it)");
        return null;
    }
    if (q.group_key != null) {
        rep(b, "S002", q.select_span, $"'group … by …' ends the query with 'collect map(a)'");
        return null;
    }
    if (f.captures.len > 1) {
        rep(b, "S010", n.span, $"a query gives one value per round: 'for x in query'");
        return null;
    }
    const all = new_while(b); // 包住整个查询：break 跳出它
    all.once = true;
    const outer = new_block(b, n.span);
    var r = QueryRun{ .q, .all, .tail = |body, run| => {
        const v = query_select(b, q);
        b.push_scope();
        if (f.captures.len != 0) {
            const c = &f.captures[0];
            if (!c.destructure and c.name != "_" and b.find_local(c.name) != null) { // 范围变量在体里也看得见，不能同名
                rep(b, "S003", c.span, $"'{c.name}' shadows a local of the query (its range variables are visible in the loop body)");
            } else {
                bind_capture(b, c, v, body);
            }
        }
        b.loops.push(b.al(), .{ .label = f.label, .w = all, .cont = run.inner });
        const inner = branch(b, f.body);
        _ = b.loops.pop();
        b.pop_scope();
        body.stmts.push(b.al(), inner);
    } };
    query_clauses(b, &r, 0, q.clauses.len, outer);
    all.body = st(b, n.span, .{ .block = outer });
    return st(b, n.span, .{ .while_ = all });
}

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

// e 是不是一条 SQL 源上的查询（它自己的 from 是 SQL 源）：只有这样才把它当外层查询的数据源（内存里的查询照旧展开成循环）
fn is_sql_query(b: *Body, e: *ast.Node) bool {
    const iq = e.data.query;
    if (iq.clauses.len == 0 or iq.clauses[0].kind != .from) return false;
    const src = iq.clauses[0].expr ?? return false;
    if (src.data == .query) return is_sql_query(b, src);
    if (!is_source_expr(src)) return false;
    const t = check(b, src, null).ty;
    return !is_err(t) and is_sql_source(b, t);
}

// 查询当值：collect list(a) / set(a) / group … collect map(a)，或者聚合；没有 into 的是惰性的序列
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
    b.runtime_depth += 1;
    defer b.runtime_depth -= 1;
    switch (q.into) {
        .count, .sum, .min, .max, .first, .last, .any, .all, .avg => {
            if (q.group_key != null) {
                rep(b, "S002", q.into_span, $"'group … by …' collects with 'collect map(a)'");
                return error_expr(b, n.span);
            }
            return query_aggregate(b, n, q);
        },
        .none => return query_gen(b, n, q),
        else => {},
    }
    if (q.group_key != null and q.into != .map) {
        rep(b, "S002", q.into_span, $"'group … by …' collects with 'collect map(a)'");
        return error_expr(b, n.span);
    }
    if (q.group_key == null and q.into == .map) {
        rep(b, "S002", q.into_span, $"'collect map(a)' collects groups: write 'group e by key collect map(a)'");
        return error_expr(b, n.span);
    }
    return query_collect(b, n, q);
}

// 没有 into、不在 for 里的查询：一个惰性的序列——展开的循环包成生成器的体（所在函数.q序号，fn (y: *co.Yielder(T), ctx) !void，
// select 的地方 try y.put(值)），用到的外层变量按值拷进它的上下文 ctx：它可能活得比这一帧久（能返回、能先存着）。
// 结果是 co.generator(T, .{}, 体, .{ctx}) 给的 co.Generator(T)（有栈，T 是 select 的值的类型）
fn query_gen(b: *Body, n: *ast.Node, q: *const ast.Query) *hir.Expr {
    const s = n.span;
    if (q.group_key != null) {
        rep(b, "S002", q.select_span, $"'group … by …' ends the query with 'collect map(a)'");
        return error_expr(b, s);
    }
    const outer_fn = b.func;
    if (outer_fn == null) {
        rep(b, "S005", s, $"a query as a lazy sequence goes inside a function");
        return error_expr(b, s);
    }
    const c = b.x.c;
    const tt = b.tt();
    c.lambda_count += 1;
    const id = c.lambda_count;
    const decl = mem.create(b.al(), ast.FnDecl);
    decl.* = .{ .name = fmt.alloc_print(b.al(), $"{outer_fn.display}.q{id}"), .name_span = s };
    const func = mem.create(b.al(), hir.Function);
    func.* = .{ .decl, .display = decl.name, .symbol = fmt.alloc_print(b.al(), $"{outer_fn.symbol}.q{id}"), .unit = c.unit };
    const ctx_t = tt.new_struct();
    const nd = ctx_t.named().!;
    nd.name = fmt.alloc_print(b.al(), $"{func.symbol}.ctx");
    nd.display = fmt.alloc_print(b.al(), $"{func.display} context");
    nd.state = .resolved;
    nd.unit = c.unit;
    const ctx = hidden_local(b, "__ctx", ctx_t, s);
    ctx.is_param = true;
    var frame = Frame{ .ctx, .ctx_type = ctx_t, .by_value = true };
    var inner = Body{ .x = b.x, .func, .parent = b, .frame = &frame };
    inner.push_scope();
    const all = new_while(&inner);
    all.once = true;
    const top = new_block(&inner, s);
    var yt: ?*Type = null; // select 的值的类型：第一次查到时定，y 的类型跟着定
    var y: ?*hir.Local = null;
    var r = QueryRun{ .q, .all, .tail = |body, _| => {
        const v = query_select(&inner, q);
        if (is_err(v.ty)) return;
        if (yt == null) {
            const yd = std_instance(b, "std.core.co", "Yielder", &.{v.ty}, s) ?? return;
            yt = v.ty;
            const yl = hidden_local(&inner, "__y", tt.pointer(yd, false, false, false), s);
            yl.is_param = true;
            y = yl;
        }
        const sp = q.select.!.span;
        const put = method_call(&inner, local_ref(&inner, y.!, sp), "put", &.{coerce(&inner, v, yt.!)}, sp) ?? return;
        const res = hidden_local(&inner, "__put", put.ty, sp); // 生成器被放掉时 put 给 error.canceled：交出去，体退出
        body.stmts.push(inner.al(), var_stmt(&inner, sp, res, put));
        const failed = mk(&inner, tt.bool_t, sp, .{ .err_is_err = local_ref(&inner, res, sp) });
        const leave = st(&inner, sp, .{ .return_ = .{ .value = local_ref(&inner, res, sp) } });
        body.stmts.push(inner.al(), st(&inner, sp, .{ .if_ = .{ .cond = failed, .then = leave, .otherwise = null } }));
    } };
    query_clauses(&inner, &r, 0, q.clauses.len, top);
    all.body = st(&inner, s, .{ .block = top });
    const body = new_block(&inner, s);
    body.stmts.push(b.al(), st(&inner, s, .{ .while_ = all }));
    const ret_t = tt.error_union(tt.void_t);
    body.stmts.push(b.al(), st(&inner, s, .{ .return_ = .{ .value = mk(&inner, ret_t, s, .{ .err_wrap_ok = null }) } })); // 跑完了：没出错
    inner.pop_scope();
    const item = yt ?? return error_expr(b, s);
    const yl = y.!;
    func.ty = tt.function(&.{ yl.ty, ctx_t }, ret_t);
    const params = mem.alloc(b.al(), *hir.Local, 2);
    params[0] = yl;
    params[1] = ctx;
    func.params = params;
    func.body = body;
    c.w.functions.push(c.w.a, func);
    var inits = List(*hir.Expr).init(b.al()); // 外层这一帧里去拿（外层也是 lambda 时经它的上下文）
    for l in frame.captured.items { inits.push(place_in(b, l, s)); }
    const ctx_v = mk(b, ctx_t, s, .{ .struct_init = inits.to_owned_slice() });
    const tup_t = tt.tuple(&.{ctx_t});
    const tup = mk(b, tup_t, s, .{ .struct_init = mem.dupe(b.al(), *hir.Expr, &.{ctx_v}) });
    const opts_s = std_decl(c.w, "std.core.co", "Options");
    if (opts_s == null or opts_s.kind != .type or opts_s.ty == null) {
        rep(b, "S004", s, $"a query as a lazy sequence is a std.core.co generator (import std.core.co)");
        return error_expr(b, s);
    }
    const opts = empty_init(b, opts_s.ty.!, s);
    const fp = mk(b, tt.pointer(func.ty.!, false, false, false), s, .{ .fn_ref = func });
    return std_call(b, "std.core.co", "generator", "std.core.co", &.{hir.Value{ .ty = item }}, &.{ null, opts, fp, tup }, s) ?? error_expr(b, s);
}

// 聚合（collect count / sum / min / max / first / last / any / all / avg，syntax.md 第 14.1 节）：不分配，展开成循环里的累加；
// min / max / first / last / avg 的结果是 ?T（没有元素时是 null）；first / any / all 知道结果就跳出
fn query_aggregate(b: *Body, n: *ast.Node, q: *const ast.Query) *hir.Expr {
    const s = n.span;
    const tt = b.tt();
    for c in q.clauses {
        if (c.kind == .orderby) {
            rep(b, "S002", c.span, $"'orderby' collects and sorts first: it goes with 'collect list(a)'");
            return error_expr(b, s);
        }
    }
    const pre = new_block(b, s);
    const all = new_while(b);
    all.once = true;
    const top = new_block(b, s);
    var acc: ?*hir.Local = null; // 结果、个数（avg）
    var cnt: ?*hir.Local = null;
    var r = QueryRun{ .q, .all, .tail = |body, _| => {
        const v: ?*hir.Expr = if (q.into == .count) null else query_select(b, q);
        if (v != null and is_err(v.ty)) return;
        switch (q.into) {
            .count => {
                if (q.select) |sel| _ = check(b, sel, null); // 照样查（有没有写错）
                if (acc == null) acc = agg_start(b, pre, tt.usize_t(), zero_of(b, tt.usize_t(), s), s);
                body.stmts.push(b.al(), st(b, s, .{ .compound_assign = .{ .op = .add, .lhs = local_ref(b, acc.!, s), .rhs = mk(b, tt.usize_t(), s, .{ .int = 1 }) } }));
            },
            .sum => {
                const x = v.!;
                if (!x.ty.is_numeric()) {
                    rep(b, "S002", q.select.!.span, $"'collect sum' adds numbers, found {tname(b, x.ty)}");
                    return;
                }
                if (acc == null) acc = agg_start(b, pre, x.ty, zero_of(b, x.ty, s), s);
                body.stmts.push(b.al(), st(b, s, .{ .compound_assign = .{ .op = .add, .lhs = local_ref(b, acc.!, s), .rhs = coerce(b, x, acc.!.ty) } }));
            },
            .avg => {
                const x = v.!;
                if (!x.ty.is_numeric()) {
                    rep(b, "S002", q.select.!.span, $"'collect avg' averages numbers, found {tname(b, x.ty)}");
                    return;
                }
                const f64t = tt.f64_t();
                if (acc == null) {
                    acc = agg_start(b, pre, f64t, zero_of(b, f64t, s), s);
                    cnt = agg_start(b, pre, tt.usize_t(), zero_of(b, tt.usize_t(), s), s);
                }
                const xf = if (x.ty.is_int()) mk(b, f64t, s, .{ .cast = .{ .kind = .int_to_float, .value = x } }) else coerce(b, x, f64t);
                body.stmts.push(b.al(), st(b, s, .{ .compound_assign = .{ .op = .add, .lhs = local_ref(b, acc.!, s), .rhs = xf } }));
                body.stmts.push(b.al(), st(b, s, .{ .compound_assign = .{ .op = .add, .lhs = local_ref(b, cnt.!, s), .rhs = mk(b, tt.usize_t(), s, .{ .int = 1 }) } }));
            },
            .any, .all => {
                const any = q.into == .any;
                const bv = coerce(b, v.!, tt.bool_t);
                if (is_err(bv.ty)) return;
                if (acc == null) acc = agg_start(b, pre, tt.bool_t, mk(b, tt.bool_t, s, .{ .bool_ = !any }), s);
                const hit = new_block(b, s); // any 碰到 true、all 碰到 false：结果定了，跳出
                hit.stmts.push(b.al(), st(b, s, .{ .assign = .{ .lhs = local_ref(b, acc.!, s), .rhs = mk(b, tt.bool_t, s, .{ .bool_ = any }) } }));
                hit.stmts.push(b.al(), st(b, s, .{ .break_ = .{ .target = all } }));
                const cond = if (any) bv else mk(b, tt.bool_t, s, .{ .unary = .{ .op = .not, .operand = bv } });
                body.stmts.push(b.al(), st(b, s, .{ .if_ = .{ .cond, .then = st(b, s, .{ .block = hit }), .otherwise = null } }));
            },
            else => { // min / max / first / last：?T
                const x0 = v.!;
                const ot = tt.optional(x0.ty);
                if (acc == null) acc = agg_start(b, pre, ot, mk(b, ot, s, .opt_none), s);
                const x = hoist(b, x0, body, "__val");
                const set = st(b, s, .{ .assign = .{ .lhs = local_ref(b, acc.!, s), .rhs = mk(b, ot, s, .{ .opt_wrap = x }) } });
                if (q.into == .last) {
                    body.stmts.push(b.al(), set);
                    return;
                }
                if (q.into == .first) {
                    const blk = new_block(b, s);
                    blk.stmts.push(b.al(), set);
                    blk.stmts.push(b.al(), st(b, s, .{ .break_ = .{ .target = all } }));
                    body.stmts.push(b.al(), st(b, s, .{ .block = blk }));
                    return;
                }
                const cur = mk(b, x0.ty, s, .{ .opt_value = .{ .opt = local_ref(b, acc.!, s), .checked = false } });
                const better = (if (q.into == .min) value_lt(b, x, cur, s) else value_lt(b, cur, x, s));
                if (better == null) {
                    rep(b, "S012", q.select.!.span, $"{tname(b, x0.ty)} has no 'operator<' ('collect min' / 'collect max' compare with <)");
                    return;
                }
                const empty = mk(b, tt.bool_t, s, .{ .unary = .{ .op = .not, .operand = mk(b, tt.bool_t, s, .{ .opt_has = local_ref(b, acc.!, s) }) } });
                body.stmts.push(b.al(), st(b, s, .{ .if_ = .{ .cond = mk(b, tt.bool_t, s, .{ .logical = .{ .is_and = false, .lhs = empty, .rhs = better } }), .then = set, .otherwise = null } }));
            },
        }
    } };
    query_clauses(b, &r, 0, q.clauses.len, top);
    all.body = st(b, s, .{ .block = top });
    pre.stmts.push(b.al(), st(b, s, .{ .while_ = all }));
    const a = acc ?? return error_expr(b, s);
    if (q.into == .avg) { // 没有元素时是 null
        const ot = tt.optional(a.ty);
        const none = mk(b, tt.bool_t, s, .{ .compare = .{ .op = .eq, .lhs = local_ref(b, cnt.!, s), .rhs = zero_of(b, tt.usize_t(), s) } });
        const mean = mk(b, a.ty, s, .{ .binary = .{ .op = .div, .lhs = local_ref(b, a, s), .rhs = mk(b, a.ty, s, .{ .cast = .{ .kind = .int_to_float, .value = local_ref(b, cnt.!, s) } }) } });
        return stmt_expr(b, ot, s, pre, mk(b, ot, s, .{ .if_expr = .{ .cond = none, .then = mk(b, ot, s, .opt_none), .otherwise = mk(b, ot, s, .{ .opt_wrap = mean }) } }));
    }
    return stmt_expr(b, a.ty, s, pre, local_ref(b, a, s));
}

// 结果的变量：类型在最里层查出值才知道，放在最前面
fn agg_start(b: *Body, pre: *hir.Block, t: *Type, init: *hir.Expr, s: ast.Span) *hir.Local {
    const l = hidden_local(b, "__agg", t, s);
    l.is_mut = true;
    pre.stmts.insert(b.al(), 0, var_stmt(b, s, l, init));
    return l;
}

fn zero_of(b: *Body, t: *Type, s: ast.Span) *hir.Expr {
    return if (t.data == .float) mk(b, t, s, .{ .float = 0 }) else mk(b, t, s, .{ .int = 0 });
}

// 收进容器、排序的一步：当语句算（push / put 分配失败停下，同 std 的容器）
fn query_step(b: *Body, into: *hir.Block, call: ?*hir.Expr, s: ast.Span) void {
    const c = call ?? return;
    if (!is_err(c.ty)) into.stmts.push(b.al(), st(b, s, .{ .expr = c }));
}

// collect list(a) / set(a) / group … by … collect map(a)：收进 std 的容器（RawList(T) / Set(T) / HashMap(K, RawList(V))，
// 分配失败停下，同 push）；
// orderby 前面的子句展开时把范围变量收成记录（push 进临时的 List），排好以后一个个记录接着查后面的
// 收进 List / Set / Map 的查询按“段”展开：orderby 和 group … into g 是段的分界——前一段把当时的范围变量（或键和值）收进临时的表，
// 排好序 / 分好组以后，后一段在一条条记录（一组组）上接着查；后面还有分界就再来一段。final_tail 是最后一段里 select 的地方
const Phases = struct {
    b: *Body,
    q: *const ast.Query,
    s: ast.Span,
    av: *hir.Expr,
    pre: *hir.Block,
    all: *hir.While,
    final_tail: Fn(*hir.Block, *QueryRun) void,
    temps: RawList(*hir.Local) = .{}, // 要在整个查询后 deinit 的临时表
};

// 从第 start 个子句起的一段：找下一个分界（orderby / group 继续），没有就一口气查到 select；vars 是这一段开头就看得见的范围变量。
// out 是这一段的循环体（往里收记录 / 查 select）；after 是 out 所在的循环**之后**的位置：分界要把“排序 / 分组完再一条条接着查”放在那里，
// 放进循环体里就每转一圈重复一遍
fn phase(cx: *Phases, start: usize, out: *hir.Block, after: *hir.Block, vars: []const *hir.Local, inner: ?*hir.While) void {
    const q = cx.q;
    var brk = q.clauses.len;
    for i in [start..q.clauses.len) {
        const k = q.clauses[i].kind;
        if (k == .orderby or k == .group) {
            brk = i;
            break;
        }
    }
    var r = QueryRun{ .q, .all = cx.all, .inner = inner, .tail = cx.final_tail };
    for v in vars { r.vars.push(cx.b.al(), v); }
    if (brk == q.clauses.len) {
        query_clauses(cx.b, &r, start, q.clauses.len, out);
        return;
    }
    const bc = &q.clauses[brk];
    if (bc.kind == .orderby) phase_order(cx, start, brk, out, after, vars, inner) else phase_group(cx, start, brk, out, after, vars, inner);
}

// 重新绑定范围变量（orderby 后、group 后）以前，上一段那几个的名字先藏起来：它们已经收进记录 / 分组了，新绑的同名变量不算遮蔽；
// 这一段查完用 restore_names 还原
const Hidden = struct { at: usize, name: []const u8 };

fn hide_names(b: *Body, vars: []const *hir.Local) RawList(Hidden) {
    var saved: RawList(Hidden) = .{};
    for i in [0..b.names.items.len) {
        for v in vars {
            if (b.names.items[i].local == v) {
                saved.push(b.al(), .{ .at = i, .name = b.names.items[i].name });
                b.names.items[i].name = "";
                break;
            }
        }
    }
    return saved;
}

fn restore_names(b: *Body, saved: *RawList(Hidden)) void {
    for h in saved.items { b.names.items[h.at].name = h.name; }
}

// 一个循环（i 从 0 到 n）：先在 out 里放好 i，返回循环和循环体
const IndexLoop = struct { loop: *hir.While, body: *hir.Block, i: *hir.Local };

fn index_loop(cx: *Phases, out: *hir.Block, n: *hir.Expr) IndexLoop {
    const b = cx.b;
    const s = cx.s;
    const tt = b.tt();
    const loop = new_while(b);
    const body = new_block(b, s);
    const i = hidden_local(b, "__i", tt.usize_t(), s);
    i.is_mut = true;
    const cnt = hidden_local(b, "__n", tt.usize_t(), s);
    out.stmts.push(b.al(), var_stmt(b, s, cnt, n));
    out.stmts.push(b.al(), var_stmt(b, s, i, mk(b, tt.usize_t(), s, .{ .int = 0 })));
    loop.cond = mk(b, tt.bool_t, s, .{ .compare = .{ .op = .lt, .lhs = local_ref(b, i, s), .rhs = local_ref(b, cnt, s) } });
    loop.cont = st(b, s, .{ .compound_assign = .{ .op = .add_wrap, .lhs = local_ref(b, i, s), .rhs = mk(b, tt.usize_t(), s, .{ .int = 1 }) } });
    return .{ .loop, .body, .i };
}

// orderby：当时的范围变量收成记录、排好（稳定），再一条条记录接着查
fn phase_order(cx: *Phases, start: usize, brk: usize, out: *hir.Block, after: *hir.Block, vars: []const *hir.Local, inner: ?*hir.While) void {
    const b = cx.b;
    const q = cx.q;
    const s = cx.s;
    const av = cx.av;
    const tt = b.tt();
    const oc = &q.clauses[brk];
    var recs: ?*hir.Local = null; // orderby 的临时记录
    var rec_t: ?*Type = null;
    var recs_t: ?*Type = null;
    var names: RawList([]const u8) = .{};
    var spans: RawList(ast.Span) = .{};
    var nullable: RawList(bool) = .{}; // 和 names 一一对应：这个范围变量是不是 left join 的（过了分界要还原 query_nullable）
    var r = QueryRun{ .q, .all = cx.all, .inner = inner, .tail = |body, run| => {
        var types_l = List(*Type).init(b.al());
        var vals = List(*hir.Expr).init(b.al());
        names.items = names.items[0..0];
        spans.items = spans.items[0..0];
        nullable.items = nullable.items[0..0];
        for l in run.vars.items { // 收进记录就是用到了（只在 orderby 的键里用的也不报 S103）
            l.used = true;
            names.push(b.al(), l.name);
            spans.push(b.al(), .{ .begin = l.span.begin, .end = l.span.end });
            nullable.push(b.al(), l.query_nullable);
            types_l.push(l.ty);
            vals.push(local_ref(b, l, s));
        }
        rec_t = tt.anon_struct(names.items, types_l.items);
        types_l.deinit();
        recs_t = std_instance(b, "std.core.collections.list", "RawList", &.{rec_t.!}, s);
        const rt = recs_t;
        if (rt == null) {
            vals.deinit();
            return;
        }
        // 这一步会被展开不止一遍（left join 配上的循环里一遍、没配上时再一遍）：记录表只建一个，都往里放
        if (recs == null) {
            const fresh = hidden_local(b, "__records", rt, s);
            fresh.is_mut = true;
            recs = fresh;
            cx.pre.stmts.push(b.al(), var_stmt(b, s, fresh, empty_init(b, rt, s))); // 在整个查询前面（出错跳出也放得掉）
        }
        const rl = recs.!;
        query_step(b, body, method_call(b, local_ref(b, rl, s), "push", &.{ av, mk(b, rec_t.!, s, .{ .struct_init = vals.to_owned_slice() }) }, s), s);
    } };
    for v in vars { r.vars.push(b.al(), v); }
    query_clauses(b, &r, start, brk, out);
    if (recs) |rl| {
        cx.temps.push(b.al(), rl);
        const items_t = recs_t.!.data.struct_;
        const ii = items_t.field_index("items").!;
        if (order_fn(b, oc, rec_t.!, names.items, spans.items)) |less| {
            const items = mk(b, items_t.fields.items[ii].ty, s, .{ .field = .{ .base = local_ref(b, rl, s), .index = ii as u32 } });
            const fp = mk(b, tt.pointer(less.ty.!, false, false, false), s, .{ .fn_ref = less });
            query_step(b, after, std_call(b, "std.core.collections.sort", "sort_by", "std.core.collections", &.{}, &.{ av, items, fp }, oc.span), s);
        }
        // 一个个记录：范围变量重新绑成记录的字段，接着查后面的子句
        const items = hoist(b, mk(b, items_t.fields.items[ii].ty, s, .{ .field = .{ .base = local_ref(b, rl, s), .index = ii as u32 } }), after, "__sorted");
        const il = index_loop(cx, after, mk(b, tt.usize_t(), s, .{ .len = items }));
        const rec = mk(b, rec_t.!, s, .{ .index = .{ .base = items, .index = local_ref(b, il.i, s), .checked = false } });
        b.push_scope();
        var hidden = hide_names(b, vars);
        defer hidden.deinit(b.al());
        var rebound = List(*hir.Local).init(b.al());
        for nm, k in names.items, [0..) {
            const ft = rec_t.!.data.struct_.fields.items[k].ty;
            const l = declare_query_var(b, nm, spans.items[k], ft);
            l.used = true; // 编译器重新绑的（用户写的那个已经查过）
            l.query_nullable = nullable.items[k]; // left join 的变量过了分界还是“取字段遇 null 整个是 null”
            il.body.stmts.push(b.al(), var_stmt(b, s, l, mk(b, ft, s, .{ .field = .{ .base = rec, .index = k as u32 } })));
            rebound.push(l);
        }
        const post = new_block(b, s); // 这个循环之后要做的（后面还有分界时）
        phase(cx, brk + 1, il.body, post, rebound.items, il.loop);
        b.pop_scope();
        restore_names(b, &hidden);
        rebound.deinit();
        il.loop.body = st(b, s, .{ .block = il.body });
        after.stmts.push(b.al(), st(b, s, .{ .while_ = il.loop }));
        after.stmts.push(b.al(), st(b, s, .{ .block = post }));
    }
    spans.deinit(b.al());
    names.deinit(b.al());
    nullable.deinit(b.al());
}

// group 值 by 键 into g：前一段把（键，值）收进 Grouping(K, V)，再一组组（g 是 Group(K, V)）接着查
fn phase_group(cx: *Phases, start: usize, brk: usize, out: *hir.Block, after: *hir.Block, vars: []const *hir.Local, inner: ?*hir.While) void {
    const b = cx.b;
    const q = cx.q;
    const s = cx.s;
    const av = cx.av;
    const tt = b.tt();
    const gc = &q.clauses[brk];
    var grouping: ?*hir.Local = null;
    var r = QueryRun{ .q, .all = cx.all, .inner = inner, .tail = |body, run| => {
        const k = check(b, gc.key_l.!, null);
        const v = check(b, gc.expr.!, null);
        if (k.ty.is_untyped()) {
            rep(b, "S006", gc.key_l.!.span, $"give the key a type: '{n_text(b, gc.key_l.!.span)} as u32'");
            return;
        }
        if (v.ty.is_untyped()) {
            rep(b, "S006", gc.expr.!.span, $"give the grouped value a type: '{n_text(b, gc.expr.!.span)} as u32'");
            return;
        }
        if (is_err(k.ty) or is_err(v.ty)) return;
        _ = run;
        if (grouping == null) {
            const gt = std_instance(b, "std.core.collections.grouping", "Grouping", &.{ k.ty, v.ty }, gc.span) ?? return;
            const gl = hidden_local(b, "__grouping", gt, s);
            gl.is_mut = true;
            cx.pre.stmts.push(b.al(), var_stmt(b, s, gl, empty_init(b, gt, s)));
            grouping = gl;
        }
        query_step(b, body, method_call(b, local_ref(b, grouping.!, s), "push", &.{ av, k, v }, s), s);
    } };
    for v in vars { r.vars.push(b.al(), v); }
    query_clauses(b, &r, start, brk, out);
    const gl = grouping ?? return; // 查出键、值的地方报过错了
    cx.temps.push(b.al(), gl);
    const n = method_call(b, local_ref(b, gl, s), "len", &.{}, s) ?? return;
    const il = index_loop(cx, after, n);
    const g = method_call(b, local_ref(b, gl, s), "at", &.{local_ref(b, il.i, s)}, s) ?? return;
    b.push_scope();
    var hidden = hide_names(b, vars);
    defer hidden.deinit(b.al());
    const gv = declare_query_var(b, gc.name, gc.name_span, g.ty);
    il.body.stmts.push(b.al(), var_stmt(b, s, gv, g));
    const post = new_block(b, s);
    phase(cx, brk + 1, il.body, post, &.{gv}, il.loop);
    b.pop_scope();
    restore_names(b, &hidden);
    il.loop.body = st(b, s, .{ .block = il.body });
    after.stmts.push(b.al(), st(b, s, .{ .while_ = il.loop }));
    after.stmts.push(b.al(), st(b, s, .{ .block = post }));
    _ = tt;
}

fn query_collect(b: *Body, n: *ast.Node, q: *const ast.Query) *hir.Expr {
    const s = n.span;
    const tt = b.tt();
    const w = b.x.c.w;
    const as_s = std_decl(w, "std.core.mem", "Allocator");
    const ai: ?*Type = if (as_s != null and as_s.kind == .type and as_s.ty != null and as_s.ty.!.data == .interface_) as_s.ty else null;
    const a = if (q.alloc) |x| check(b, x, null) else error_expr(b, s);
    if (is_err(a.ty)) return error_expr(b, s);
    if (ai == null or a.ty != ai) {
        rep(b, "S002", q.alloc.!.span, $"'collect list(a)' takes a mem.Allocator, found {tname(b, a.ty)}");
        return error_expr(b, s);
    }
    const pre = new_block(b, s);
    const av = hoist(b, a, pre, "__alloc");
    const all = new_while(b);
    all.once = true;
    const top = new_block(b, s);
    var coll: ?*hir.Local = null; // 收进去的 RawList(T) / HashMap(K, RawList(V))：类型在最里层查出值才知道，变量放在最前面
    var group_list: ?*Type = null;
    const final_tail: Fn(*hir.Block, *QueryRun) void = |body, _| => {
        if (q.group_key) |gk| {
            const k = check(b, gk, null);
            const v = query_select(b, q);
            if (k.ty.is_untyped()) {
                rep(b, "S006", gk.span, $"give the key a type: '{n_text(b, gk.span)} as u32'");
                return;
            }
            if (is_err(k.ty) or is_err(v.ty)) return;
            if (coll == null) {
                group_list = std_instance(b, "std.core.collections.list", "RawList", &.{v.ty}, s);
                const gl = group_list ?? return;
                const map = std_instance(b, "std.core.collections.hash_map", "HashMap", &.{ k.ty, gl }, s) ?? return;
                coll = coll_start(b, pre, map, s);
            }
            const kk = hoist(b, k, body, "__key");
            const found = method_call(b, local_ref(b, coll.!, s), "get_ptr", &.{kk}, s) ?? return;
            const slot = hidden_local(b, "__group", found.ty, s);
            slot.is_mut = true;
            body.stmts.push(b.al(), var_stmt(b, s, slot, found));
            const fresh = new_block(b, s); // 没有这一组：放一个空的 List
            query_step(b, fresh, method_call(b, local_ref(b, coll.!, s), "put", &.{ av, kk, empty_init(b, group_list.!, s) }, s), s);
            if (method_call(b, local_ref(b, coll.!, s), "get_ptr", &.{kk}, s)) |again| fresh.stmts.push(b.al(), st(b, s, .{ .assign = .{ .lhs = local_ref(b, slot, s), .rhs = again } }));
            const missing = mk(b, tt.bool_t, s, .{ .unary = .{ .op = .not, .operand = mk(b, tt.bool_t, s, .{ .opt_has = local_ref(b, slot, s) }) } });
            body.stmts.push(b.al(), st(b, s, .{ .if_ = .{ .cond = missing, .then = st(b, s, .{ .block = fresh }), .otherwise = null } }));
            const list = mk(b, found.ty.data.optional, s, .{ .opt_value = .{ .opt = local_ref(b, slot, s), .checked = false } });
            query_step(b, body, method_call(b, list, "push", &.{ av, v }, s), s);
            return;
        }
        const v = query_select(b, q);
        if (is_err(v.ty)) return;
        const set = q.into == .set; // collect set(a)：Set(T)，重复的只留一个
        if (coll == null) {
            const lt = (if (set) std_instance(b, "std.core.collections.hash_map", "Set", &.{v.ty}, s) else std_instance(b, "std.core.collections.list", "RawList", &.{v.ty}, s)) ?? return;
            coll = coll_start(b, pre, lt, s);
        }
        query_step(b, body, method_call(b, local_ref(b, coll.!, s), if (set) "put" else "push", &.{ av, v }, s), s);
    };
    var cx = Phases{ .b, .q, .s, .av, .pre, .all, .final_tail };
    phase(&cx, 0, top, top, &.{}, null);
    all.body = st(b, s, .{ .block = top });
    pre.stmts.push(b.al(), st(b, s, .{ .while_ = all }));
    for t in cx.temps.items { // 排序的临时记录、分组的临时表：放掉（放在整个查询后面）
        if (method_call(b, local_ref(b, t, s), "deinit", &.{av}, s)) |free| pre.stmts.push(b.al(), st(b, s, .{ .expr = free }));
    }
    cx.temps.deinit(b.al());
    const cl = coll;
    if (cl == null) return error_expr(b, s); // 查出值的地方报过错了
    return stmt_expr(b, cl.ty, s, pre, local_ref(b, cl, s));
}

fn coll_start(b: *Body, pre: *hir.Block, t: *Type, s: ast.Span) *hir.Local {
    const l = hidden_local(b, "__collect", t, s);
    l.is_mut = true;
    pre.stmts.insert(b.al(), 0, var_stmt(b, s, l, empty_init(b, t, s)));
    return l;
}

// 一个结构体的空字面量（字段都用默认值）：RawList(T){}
pub fn empty_init(b: *Body, t: *Type, s: ast.Span) *hir.Expr {
    const node = mem.create(b.al(), ast.Node);
    node.* = .{ .span = s, .data = .{ .anon_init = &.{} } };
    return struct_init(b, node, t, t.data.struct_, &.{});
}

// orderby 的比较函数（编译器造的 外层.order序号）：less(x: *const 记录, y: *const 记录) bool；键按写的先后，
// x 的键 < y 的键就是 true、反过来就是 false、一样看下一个（descending 的反过来）；键里的范围变量是记录的字段
fn order_fn(b: *Body, oc: *const ast.QueryClause, rec_t: *Type, names: []const []const u8, spans: []const ast.Span) ?*hir.Function {
    const s = oc.span;
    const tt = b.tt();
    const c = b.x.c;
    const w = c.w;
    const outer_fn = b.func.!;
    c.lambda_count += 1;
    const id = c.lambda_count;
    const decl = mem.create(b.al(), ast.FnDecl);
    decl.* = .{ .name = fmt.alloc_print(b.al(), $"{outer_fn.display}.order{id}"), .name_span = s };
    const func = mem.create(b.al(), hir.Function);
    func.* = .{ .decl, .display = decl.name, .symbol = fmt.alloc_print(b.al(), $"{outer_fn.symbol}.order{id}"), .unit = c.unit };
    const rp = tt.pointer(rec_t, true, false, false);
    const params = mem.alloc(b.al(), *hir.Local, 2);
    for k in [0..2) {
        const l = mem.create(b.al(), hir.Local);
        l.* = .{ .name = if (k == 1) "__y" else "__x", .ty = rp, .span = b.at(s), .is_param = true, .used = true, .param_index = k as u32 };
        params[k] = l;
    }
    func.params = params;
    func.ty = tt.function(&.{ rp, rp }, tt.bool_t);
    var inner = Body{ .x = b.x, .func };
    inner.push_scope();
    const body = new_block(&inner, s);
    const ms = std_decl(w, "std.core.mem", "less");
    var ok = true;
    for key in oc.keys {
        var side: [2]*hir.Expr = undefined;
        for k in [0..2) { // 一边的键：范围变量绑成这条记录的字段
            inner.push_scope();
            const rec = mk(&inner, rec_t, s, .{ .deref = local_ref(&inner, params[k], s) });
            for nm, f in names, [0..) {
                const ft = rec_t.data.struct_.fields.items[f].ty;
                const l = declare_query_var(&inner, nm, spans[f], ft);
                l.used = true;
                body.stmts.push(b.al(), var_stmt(&inner, s, l, mk(&inner, ft, s, .{ .field = .{ .base = rec, .index = f as u32 } })));
            }
            const mark = w.mark();
            const v = check(&inner, key.expr, null);
            if (w.diags.items.len > mark.diags) ok = false; // 只报一次（两边是同一个写法）
            if (k == 1 and !ok) w.rewind(mark);
            inner.pop_scope();
            const h = hidden_local(&inner, if (k == 1) "__ky" else "__kx", v.ty, s);
            body.stmts.push(b.al(), var_stmt(&inner, s, h, v));
            side[k] = local_ref(&inner, h, s);
        }
        if (!ok or is_err(side[0].ty)) break;
        var before_lt = order_lt(&inner, side[0], side[1], ms, s);
        var after_lt = order_lt(&inner, side[1], side[0], ms, s);
        if (before_lt == null or after_lt == null) {
            rep(&inner, "S012", key.expr.span, $"{tname(&inner, side[0].ty)} has no 'operator<' (orderby compares keys with <: numbers, enums, bool, strings, or a type with 'operator<')");
            ok = false;
            break;
        }
        if (key.desc) {
            const t = before_lt;
            before_lt = after_lt;
            after_lt = t;
        }
        body.stmts.push(b.al(), st(&inner, s, .{ .if_ = .{ .cond = before_lt.!, .then = st(&inner, s, .{ .return_ = .{ .value = mk(&inner, tt.bool_t, s, .{ .bool_ = true }) } }), .otherwise = null } }));
        body.stmts.push(b.al(), st(&inner, s, .{ .if_ = .{ .cond = after_lt.!, .then = st(&inner, s, .{ .return_ = .{ .value = mk(&inner, tt.bool_t, s, .{ .bool_ = false }) } }), .otherwise = null } }));
    }
    body.stmts.push(b.al(), st(&inner, s, .{ .return_ = .{ .value = mk(&inner, tt.bool_t, s, .{ .bool_ = false }) } }));
    inner.pop_scope();
    func.body = body;
    w.functions.push(w.a, func);
    return if (ok) func else null;
}

// 键的 <：字符串按字节（std.core.mem.less），别的照 <
fn order_lt(b: *Body, x: *hir.Expr, y: *hir.Expr, ms: ?*Symbol, s: ast.Span) ?*hir.Expr {
    if (types.is_string(x.ty) and ms != null and ms.kind == .fn_ and ms.func != null) {
        const args = mem.alloc(b.al(), *hir.Expr, 2);
        args[0] = x;
        args[1] = y;
        return mk(b, b.tt().bool_t, s, .{ .call = .{ .callee = ms.func.!, .args } });
    }
    return value_lt(b, x, y, s);
}
