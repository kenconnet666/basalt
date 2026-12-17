//*
查询写法（syntax.md 第 14 节，同 C++ 的 check/query.cpp）：整个查询展开成循环——from / join 是一层循环，where 是 if，
let / select … into y 是局部变量；for y in (查询) 的体放在最里层（break 跳出整个、continue 到最里层的下一个）；
into list(a) 收进 List（出错时放掉收了的、交出错误）；orderby 先把当时的范围变量收成记录、用 std.core.sort.sort_by 排好（稳定）
再接着查；group … by … into map(a) 收成 HashMap(K, List(V))；聚合（into count / sum / min …）展开成循环里的累加；
不收的查询当值是一个惰性的序列（生成器）。
*//

import std.core.mem;
import std.core.fmt;
import std.core.collections.{List};
import ..syntax.ast;
import .hir;
import .types;

// 一次展开：all 包住整个查询（break 跳出它）；inner 是最里层的循环（continue 到它的下一个）；vars 是现在看得见的范围变量；
// tail 往最里层写（select 之后）
const QueryRun = struct {
    q: *const ast.Query,
    all: *hir.While,
    inner: ?*hir.While = null,
    vars: List(*hir.Local) = .{},
    tail: Fn(*hir.Block, *QueryRun) void, // 第二个参数是这次展开自己（最里层的循环、范围变量）
};

// std 的泛型类型的实例（List(T)、HashMap(K, V)）：在它所在的模块里造；没 import 时报 S004
fn std_instance(b: *Body, module: []const u8, name: []const u8, args: []const *Type, at: ast.Span) ?*Type {
    const w = b.x.c.w;
    const s = std_decl(w, module, name);
    if (s == null or s.!.kind != .ctor) {
        rep(b, "S004", at, $"this needs {module}.{name} (import std.core.collections)");
        return null;
    }
    var given: List(hir.Value) = .{};
    for t in args { given.push(b.al(), .{ .ty = t }).!; }
    const t = type_instance(&w.mods[s.!.owner], s.!.decl.!.data.var_decl, &given, b.at(at));
    const exit_value: ?*Type = if (is_err(t)) null else t;
    given.deinit(b.al());
    return exit_value;
}

// 选出来的值（最里层的作用域里查）：字面量要有类型
fn query_select(b: *Body, q: *const ast.Query) *hir.Expr {
    const sel = q.select;
    if (sel == null) return error_expr(b, q.select_span);
    const v = check(b, sel, null);
    if (v.ty.is_untyped()) {
        rep(b, "S006", sel.span, $"give the selected value a type: '{n_text(b, sel.span)} as u32'");
        return error_expr(b, sel.span);
    }
    return v;
}

// 一个 from / join 的数据源：一层循环，c.name 绑上当前的元素（在新的作用域里），inner 往循环体里接着写
fn query_source(b: *Body, r: *QueryRun, c: *const ast.QueryClause, out: *hir.Block, inner: Fn(*hir.Block) void) bool {
    const s = c.span;
    const tt = b.tt();
    const loop = new_while(b);
    const body = new_block(b, s);
    var elem: *hir.Expr = undefined; // 循环体里当前的元素（还没绑名字）
    const src_n = c.expr.!;
    if (src_n.data == .range) { // lo..hi
        const rg = src_n.data.range;
        var lo = check(b, rg.lo orelse return false, null);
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
        out.stmts.push(b.al(), var_stmt(b, s, i, lo)).!;
        out.stmts.push(b.al(), var_stmt(b, s, end, hi)).!;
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
            out.stmts.push(b.al(), var_stmt(b, s, n, mk(b, tt.usize_t(), s, .{ .len = seq }))).!;
            out.stmts.push(b.al(), var_stmt(b, s, i, mk(b, tt.usize_t(), s, .{ .int = 0 }))).!;
            loop.cond = mk(b, tt.bool_t, s, .{ .compare = .{ .op = .lt, .lhs = local_ref(b, i, s), .rhs = local_ref(b, n, s) } });
            loop.cont = st(b, s, .{ .compound_assign = .{ .op = .add_wrap, .lhs = local_ref(b, i, s), .rhs = mk(b, tt.usize_t(), s, .{ .int = 1 }) } });
            const et = if (t.data == .slice) t.data.slice.elem else t.data.array.elem;
            elem = mk(b, et, s, .{ .index = .{ .base = seq, .index = local_ref(b, i, s), .checked = false } });
        } else if (nd != null and (nd.!.methods.contains("next") or nd.!.methods.contains("iter"))) {
            // 迭代器：next(self: *Self) ?T；容器先 iter() 拿迭代器
            var it_v = src;
            if (!nd.!.methods.contains("next")) {
                if (!is_place(src)) src = hoist(b, src, out, "__src");
                const found_it_v = method_call(b, src, "iter", &.{}, s);
                if (found_it_v == null) return false;
                it_v = found_it_v;
            }
            const it = hidden_local(b, "__it", it_v.ty, s);
            it.is_mut = true;
            out.stmts.push(b.al(), var_stmt(b, s, it, it_v)).!;
            const nx = method_call(b, local_ref(b, it, s), "next", &.{}, s);
            if (nx == null) return false;
            if (nx.ty.data != .optional) {
                rep(b, "S002", src_n.span, $"a query's 'next()' returns ?T, found {tname(b, nx.ty)}");
                return false;
            }
            const o = hidden_local(b, "__next", nx.ty, s);
            body.stmts.push(b.al(), var_stmt(b, s, o, nx)).!;
            const empty = mk(b, tt.bool_t, s, .{ .unary = .{ .op = .not, .operand = mk(b, tt.bool_t, s, .{ .opt_has = local_ref(b, o, s) }) } });
            body.stmts.push(b.al(), st(b, s, .{ .if_ = .{ .cond = empty, .then = st(b, s, .{ .break_ = .{ .target = loop } }), .otherwise = null } })).!;
            elem = mk(b, nx.ty.data.optional, s, .{ .opt_value = .{ .opt = local_ref(b, o, s), .checked = false } });
        } else {
            rep(b, "S002", src_n.span, $"a query takes an array, a slice, a range, a List or something with 'next()' / 'iter()', found {tname(b, src.ty)}");
            return false;
        }
    }
    b.push_scope();
    const x = declare_query_var(b, c.name, c.name_span, elem.ty);
    body.stmts.push(b.al(), var_stmt(b, s, x, elem)).!;
    const nvars = r.vars.items.len;
    r.vars.push(b.al(), x).!;
    const outer_inner = r.inner;
    r.inner = loop;
    inner(body);
    r.inner = outer_inner;
    r.vars.items = r.vars.items[0..nvars];
    b.pop_scope();
    loop.body = st(b, s, .{ .block = body });
    out.stmts.push(b.al(), st(b, s, .{ .while_ = loop })).!;
    return true;
}

fn declare_query_var(b: *Body, name: []const u8, span: ast.Span, ty: *Type) *hir.Local {
    const l = mem.create(b.al(), hir.Local).!;
    l.* = .{ .name, .ty, .span = b.at(span) };
    if (b.find_local(name)) |prev| {
        rep(b, "S003", span, $"'{name}' shadows another local; give it another name");
        b.x.c.note(prev.span, "the other one is here");
    }
    b.locals.push(b.al(), l).!;
    b.names.push(b.al(), .{ .name, .local = l }).!;
    return l;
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
        .from => _ = query_source(b, r, c, out, |body| => query_clauses(b, r, i + 1, last, body)),
        .join => { // join y in ys on kx equals ky：又一层循环，先比两边的键
            _ = query_source(b, r, c, out, |body| => {
                var kl = check(b, c.key_l.!, null);
                var kr = check(b, c.key_r.!, null);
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
                query_clauses(b, r, i + 1, last, then);
                body.stmts.push(b.al(), st(b, c.span, .{ .if_ = .{ .cond = eq, .then = st(b, c.span, .{ .block = then }), .otherwise = null } })).!;
            });
        },
        .where => {
            const cond = expr(b, c.expr.!, tt.bool_t);
            const then = new_block(b, c.span);
            query_clauses(b, r, i + 1, last, then);
            out.stmts.push(b.al(), st(b, c.span, .{ .if_ = .{ .cond, .then = st(b, c.span, .{ .block = then }), .otherwise = null } })).!;
        },
        .let, .into => {
            var v = check(b, c.expr.!, null);
            if (v.ty.is_untyped()) {
                rep(b, "S006", c.expr.!.span, $"give this value a type: '{n_text(b, c.expr.!.span)} as u32'");
                v = error_expr(b, c.expr.!.span);
            }
            b.push_scope();
            const l = declare_query_var(b, c.name, c.name_span, v.ty);
            out.stmts.push(b.al(), var_stmt(b, c.span, l, v)).!;
            const nvars = r.vars.items.len;
            r.vars.push(b.al(), l).!;
            query_clauses(b, r, i + 1, last, out);
            r.vars.items = r.vars.items[0..nvars];
            b.pop_scope();
        },
        .orderby => rep(b, "S002", c.span, $"'orderby' collects and sorts first: end the query with 'into list(a)'"),
    }
}

// for y in (查询) 体：查询展开成循环、体在最里层；break（带标签的同样）跳出整个，continue 到最里层的下一个
pub fn query_for(b: *Body, n: *ast.Node, f: *ast.For, q: *const ast.Query) ?*hir.Stmt {
    if (q.into != .none) {
        rep(b, "S002", q.into_span, $"a loop takes the query itself: drop 'into …' (or store the list and loop over it)");
        return null;
    }
    if (q.group_key != null) {
        rep(b, "S002", q.select_span, $"'group … by …' ends the query with 'into map(a)'");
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
        b.loops.push(b.al(), .{ .label = f.label, .w = all, .cont = run.inner }).!;
        const inner = branch(b, f.body);
        _ = b.loops.pop();
        b.pop_scope();
        body.stmts.push(b.al(), inner).!;
    } };
    query_clauses(b, &r, 0, q.clauses.len, outer);
    all.body = st(b, n.span, .{ .block = outer });
    return st(b, n.span, .{ .while_ = all });
}

// 查询当值：into list(a) / set(a) / group … into map(a)，或者聚合；没有 into 的是惰性的序列
pub fn query_value(b: *Body, n: *ast.Node, q: *const ast.Query) *hir.Expr {
    b.runtime_depth += 1;
    const run_query_value: Fn() *hir.Expr = || => {
        switch (q.into) {
            .count, .sum, .min, .max, .first, .last, .any, .all, .avg => {
                if (q.group_key != null) {
                    rep(b, "S002", q.into_span, $"'group … by …' collects 'into map(a)'");
                    return error_expr(b, n.span);
                }
                return query_aggregate(b, n, q);
            },
            .none => return query_gen(b, n, q),
            else => {},
        }
        if (q.group_key != null and q.into != .map) {
            rep(b, "S002", q.into_span, $"'group … by …' collects 'into map(a)'");
            return error_expr(b, n.span);
        }
        if (q.group_key == null and q.into == .map) {
            rep(b, "S002", q.into_span, $"'into map(a)' collects groups: write 'group e by key into map(a)'");
            return error_expr(b, n.span);
        }
        return query_collect(b, n, q);
    };
    const outcome = run_query_value();
    b.runtime_depth -= 1;
    return outcome;
}

// 没有 into、不在 for 里的查询：一个惰性的序列——展开的循环包成一个生成器（所在函数.q序号，select 的地方 yield），
// 用到的外层变量按值拷进它的上下文（一个按值传的结构体参数，生成器把它拷进帧）：它可能活得比这一帧久（能返回、能先存着）。
// 结果是 co.Gen(T)，T 是 select 的值的类型
fn query_gen(b: *Body, n: *ast.Node, q: *const ast.Query) *hir.Expr {
    const s = n.span;
    if (q.group_key != null) {
        rep(b, "S002", q.select_span, $"'group … by …' ends the query with 'into map(a)'");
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
    const decl = mem.create(b.al(), ast.FnDecl).!;
    decl.* = .{ .name = fmt.alloc_print(b.al(), $"{outer_fn.display}.q{id}").!, .name_span = s };
    const func = mem.create(b.al(), hir.Function).!;
    func.* = .{ .decl, .display = decl.name, .symbol = fmt.alloc_print(b.al(), $"{outer_fn.symbol}.q{id}").!, .unit = c.unit };
    const ctx_t = tt.new_struct();
    const nd = ctx_t.named().!;
    nd.name = fmt.alloc_print(b.al(), $"{func.symbol}.ctx").!;
    nd.display = fmt.alloc_print(b.al(), $"{func.display} context").!;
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
    var yt: ?*Type = null;
    var r = QueryRun{ .q, .all, .tail = |body, _| => {
        const v = query_select(&inner, q);
        if (is_err(v.ty)) return;
        if (yt == null) yt = v.ty;
        body.stmts.push(inner.al(), st(&inner, q.select.!.span, .{ .yield_ = coerce(&inner, v, yt.!) })).!;
    } };
    query_clauses(&inner, &r, 0, q.clauses.len, top);
    all.body = st(&inner, s, .{ .block = top });
    const body = new_block(&inner, s);
    body.stmts.push(b.al(), st(&inner, s, .{ .while_ = all })).!;
    inner.pop_scope();
    const item = yt;
    if (item == null) return error_expr(b, s);
    const gen = std_instance(b, "std.core.co", "Gen", &.{item}, s);
    if (gen == null) return error_expr(b, s);
    need_frames(b, s);
    func.yields = item;
    func.ty = tt.function(&.{ctx_t}, gen);
    const params = mem.alloc(b.al(), *hir.Local, 1).!;
    params[0] = ctx;
    func.params = params;
    func.body = body;
    c.w.functions.push(c.w.a, func).!;
    var inits: List(*hir.Expr) = .{}; // 外层这一帧里去拿（外层也是 lambda / 生成器时经它的上下文）
    for l in frame.captured.items { inits.push(b.al(), place_in(b, l, s)).!; }
    const args = mem.alloc(b.al(), *hir.Expr, 1).!;
    args[0] = mk(b, ctx_t, s, .{ .struct_init = inits.to_owned_slice(b.al()).! });
    return mk(b, gen, s, .{ .call = .{ .callee = func, .args } });
}

// 聚合（into count / sum / min / max / first / last / any / all / avg，syntax.md 第 14.1 节）：不分配，展开成循环里的累加；
// min / max / first / last / avg 的结果是 ?T（没有元素时是 null）；first / any / all 知道结果就跳出
fn query_aggregate(b: *Body, n: *ast.Node, q: *const ast.Query) *hir.Expr {
    const s = n.span;
    const tt = b.tt();
    for c in q.clauses {
        if (c.kind == .orderby) {
            rep(b, "S002", c.span, $"'orderby' collects and sorts first: it goes with 'into list(a)'");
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
        if (v != null and is_err(v.!.ty)) return;
        switch (q.into) {
            .count => {
                if (q.select) |sel| _ = check(b, sel, null); // 照样查（有没有写错）
                if (acc == null) acc = agg_start(b, pre, tt.usize_t(), zero_of(b, tt.usize_t(), s), s);
                body.stmts.push(b.al(), st(b, s, .{ .compound_assign = .{ .op = .add, .lhs = local_ref(b, acc.!, s), .rhs = mk(b, tt.usize_t(), s, .{ .int = 1 }) } })).!;
            },
            .sum => {
                const x = v.!;
                if (!x.ty.is_numeric()) {
                    rep(b, "S002", q.select.!.span, $"'into sum' adds numbers, found {tname(b, x.ty)}");
                    return;
                }
                if (acc == null) acc = agg_start(b, pre, x.ty, zero_of(b, x.ty, s), s);
                body.stmts.push(b.al(), st(b, s, .{ .compound_assign = .{ .op = .add, .lhs = local_ref(b, acc.!, s), .rhs = coerce(b, x, acc.!.ty) } })).!;
            },
            .avg => {
                const x = v.!;
                if (!x.ty.is_numeric()) {
                    rep(b, "S002", q.select.!.span, $"'into avg' averages numbers, found {tname(b, x.ty)}");
                    return;
                }
                const f64t = tt.f64_t();
                if (acc == null) {
                    acc = agg_start(b, pre, f64t, zero_of(b, f64t, s), s);
                    cnt = agg_start(b, pre, tt.usize_t(), zero_of(b, tt.usize_t(), s), s);
                }
                const xf = if (x.ty.is_int()) mk(b, f64t, s, .{ .cast = .{ .kind = .int_to_float, .value = x } }) else coerce(b, x, f64t);
                body.stmts.push(b.al(), st(b, s, .{ .compound_assign = .{ .op = .add, .lhs = local_ref(b, acc.!, s), .rhs = xf } })).!;
                body.stmts.push(b.al(), st(b, s, .{ .compound_assign = .{ .op = .add, .lhs = local_ref(b, cnt.!, s), .rhs = mk(b, tt.usize_t(), s, .{ .int = 1 }) } })).!;
            },
            .any, .all => {
                const any = q.into == .any;
                const bv = coerce(b, v.!, tt.bool_t);
                if (is_err(bv.ty)) return;
                if (acc == null) acc = agg_start(b, pre, tt.bool_t, mk(b, tt.bool_t, s, .{ .bool_ = !any }), s);
                const hit = new_block(b, s); // any 碰到 true、all 碰到 false：结果定了，跳出
                hit.stmts.push(b.al(), st(b, s, .{ .assign = .{ .lhs = local_ref(b, acc.!, s), .rhs = mk(b, tt.bool_t, s, .{ .bool_ = any }) } })).!;
                hit.stmts.push(b.al(), st(b, s, .{ .break_ = .{ .target = all } })).!;
                const cond = if (any) bv else mk(b, tt.bool_t, s, .{ .unary = .{ .op = .not, .operand = bv } });
                body.stmts.push(b.al(), st(b, s, .{ .if_ = .{ .cond, .then = st(b, s, .{ .block = hit }), .otherwise = null } })).!;
            },
            else => { // min / max / first / last：?T
                const x0 = v.!;
                const ot = tt.optional(x0.ty);
                if (acc == null) acc = agg_start(b, pre, ot, mk(b, ot, s, .opt_none), s);
                const x = hoist(b, x0, body, "__val");
                const set = st(b, s, .{ .assign = .{ .lhs = local_ref(b, acc.!, s), .rhs = mk(b, ot, s, .{ .opt_wrap = x }) } });
                if (q.into == .last) {
                    body.stmts.push(b.al(), set).!;
                    return;
                }
                if (q.into == .first) {
                    const blk = new_block(b, s);
                    blk.stmts.push(b.al(), set).!;
                    blk.stmts.push(b.al(), st(b, s, .{ .break_ = .{ .target = all } })).!;
                    body.stmts.push(b.al(), st(b, s, .{ .block = blk })).!;
                    return;
                }
                const cur = mk(b, x0.ty, s, .{ .opt_value = .{ .opt = local_ref(b, acc.!, s), .checked = false } });
                const better = (if (q.into == .min) value_lt(b, x, cur, s) else value_lt(b, cur, x, s));
                if (better == null) {
                    rep(b, "S012", q.select.!.span, $"{tname(b, x0.ty)} has no 'operator<' ('into min' / 'into max' compare with <)");
                    return;
                }
                const empty = mk(b, tt.bool_t, s, .{ .unary = .{ .op = .not, .operand = mk(b, tt.bool_t, s, .{ .opt_has = local_ref(b, acc.!, s) }) } });
                body.stmts.push(b.al(), st(b, s, .{ .if_ = .{ .cond = mk(b, tt.bool_t, s, .{ .logical = .{ .is_and = false, .lhs = empty, .rhs = better } }), .then = set, .otherwise = null } })).!;
            },
        }
    } };
    query_clauses(b, &r, 0, q.clauses.len, top);
    all.body = st(b, s, .{ .block = top });
    pre.stmts.push(b.al(), st(b, s, .{ .while_ = all })).!;
    const a = acc;
    if (a == null) return error_expr(b, s);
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
    pre.stmts.insert(b.al(), 0, var_stmt(b, s, l, init)).!;
    return l;
}

fn zero_of(b: *Body, t: *Type, s: ast.Span) *hir.Expr {
    return if (t.data == .float) mk(b, t, s, .{ .float = 0 }) else mk(b, t, s, .{ .int = 0 });
}

// 出错就跳出整个查询：算 call，错误记进 res（Set.put 是 E!bool，只看错）
fn query_step(b: *Body, into: *hir.Block, call: ?*hir.Expr, res: *hir.Local, all: *hir.While, s: ast.Span) void {
    const c = call;
    if (c == null) return;
    if (is_err(c.ty) or c.ty.data != .error_union) return;
    const ceu = c.ty.data.error_union;
    const step_t = res.ty;
    const t = hidden_local(b, "__r", c.ty, s);
    into.stmts.push(b.al(), var_stmt(b, s, t, c)).!;
    const bad = new_block(b, s);
    const code = coerce(b, mk(b, ceu.set, s, .{ .err_code = local_ref(b, t, s) }), step_t.data.error_union.set);
    bad.stmts.push(b.al(), st(b, s, .{ .assign = .{ .lhs = local_ref(b, res, s), .rhs = mk(b, step_t, s, .{ .err_wrap_err = code }) } })).!;
    bad.stmts.push(b.al(), st(b, s, .{ .break_ = .{ .target = all } })).!;
    into.stmts.push(b.al(), st(b, s, .{ .if_ = .{ .cond = mk(b, b.tt().bool_t, s, .{ .err_is_err = local_ref(b, t, s) }), .then = st(b, s, .{ .block = bad }), .otherwise = null } })).!;
}

// into list(a) / set(a) / group … by … into map(a)：收进 std 的容器，出错时放掉收了的、交出错误；
// orderby 前面的子句展开时把范围变量收成记录（push 进临时的 List），排好以后一个个记录接着查后面的
fn query_collect(b: *Body, n: *ast.Node, q: *const ast.Query) *hir.Expr {
    const s = n.span;
    const tt = b.tt();
    const w = b.x.c.w;
    const as_s = std_decl(w, "std.core.mem", "Allocator");
    const es_s = std_decl(w, "std.core.mem", "Error");
    const ai: ?*Type = if (as_s != null and as_s.!.kind == .type and as_s.!.ty != null and as_s.!.ty.!.data == .interface_) as_s.!.ty else null;
    const err: ?*Type = if (es_s != null and es_s.!.kind == .type and es_s.!.ty != null and es_s.!.ty.!.data == .error_set) es_s.!.ty else null;
    const a = if (q.alloc) |x| check(b, x, null) else error_expr(b, s);
    if (is_err(a.ty)) return error_expr(b, s);
    if (ai == null or err == null or a.ty != ai.!) {
        rep(b, "S002", q.alloc.!.span, $"'into list(a)' takes a mem.Allocator, found {tname(b, a.ty)}");
        return error_expr(b, s);
    }
    const step_t = tt.error_union(err.!, tt.void_t);
    const pre = new_block(b, s);
    const av = hoist(b, a, pre, "__alloc");
    const res = hidden_local(b, "__step", step_t, s); // 每次 push 的结果：出错就跳出整个
    res.is_mut = true;
    pre.stmts.push(b.al(), var_stmt(b, s, res, mk(b, step_t, s, .{ .err_wrap_ok = null }))).!;
    const all = new_while(b);
    all.once = true;
    const top = new_block(b, s);
    var coll: ?*hir.Local = null; // 收进去的 List(T) / HashMap(K, List(V))：类型在最里层查出值才知道，变量放在最前面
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
                group_list = std_instance(b, "std.core.collections.list", "List", &.{v.ty}, s);
                const gl = group_list;
                if (gl == null) return;
                const map = std_instance(b, "std.core.collections.hash_map", "HashMap", &.{ k.ty, gl }, s);
                if (map == null) return;
                coll = coll_start(b, pre, map, s);
            }
            const kk = hoist(b, k, body, "__key");
            const found = method_call(b, local_ref(b, coll.!, s), "get_ptr", &.{kk}, s);
            if (found == null) return;
            const slot = hidden_local(b, "__group", found.ty, s);
            slot.is_mut = true;
            body.stmts.push(b.al(), var_stmt(b, s, slot, found)).!;
            const fresh = new_block(b, s); // 没有这一组：放一个空的 List
            query_step(b, fresh, method_call(b, local_ref(b, coll.!, s), "put", &.{ av, kk, empty_init(b, group_list.!, s) }, s), res, all, s);
            if (method_call(b, local_ref(b, coll.!, s), "get_ptr", &.{kk}, s)) |again| fresh.stmts.push(b.al(), st(b, s, .{ .assign = .{ .lhs = local_ref(b, slot, s), .rhs = again } })).!;
            const missing = mk(b, tt.bool_t, s, .{ .unary = .{ .op = .not, .operand = mk(b, tt.bool_t, s, .{ .opt_has = local_ref(b, slot, s) }) } });
            body.stmts.push(b.al(), st(b, s, .{ .if_ = .{ .cond = missing, .then = st(b, s, .{ .block = fresh }), .otherwise = null } })).!;
            const list = mk(b, found.ty.data.optional, s, .{ .opt_value = .{ .opt = local_ref(b, slot, s), .checked = false } });
            query_step(b, body, method_call(b, list, "push", &.{ av, v }, s), res, all, s);
            return;
        }
        const v = query_select(b, q);
        if (is_err(v.ty)) return;
        const set = q.into == .set; // into set(a)：Set(T)，重复的只留一个
        if (coll == null) {
            const lt = (if (set) std_instance(b, "std.core.collections.hash_map", "Set", &.{v.ty}, s) else std_instance(b, "std.core.collections.list", "List", &.{v.ty}, s));
            if (lt == null) return;
            coll = coll_start(b, pre, lt, s);
        }
        query_step(b, body, method_call(b, local_ref(b, coll.!, s), if (set) "put" else "push", &.{ av, v }, s), res, all, s);
    };
    var order_at = q.clauses.len;
    for c, i in q.clauses, [0..) {
        if (c.kind != .orderby) continue;
        if (order_at != q.clauses.len) rep(b, "S002", c.span, $"one 'orderby' per query (list all the keys in it)") else order_at = i;
    }
    var recs: ?*hir.Local = null; // orderby 的临时记录
    if (order_at == q.clauses.len) {
        var r = QueryRun{ .q, .all, .tail = final_tail };
        query_clauses(b, &r, 0, q.clauses.len, top);
    } else {
        const oc = &q.clauses[order_at];
        var rec_t: ?*Type = null;
        var recs_t: ?*Type = null;
        var names: List([]const u8) = .{};
        var spans: List(ast.Span) = .{};
        var r = QueryRun{ .q, .all, .tail = |body, run| => {
            var types_l: List(*Type) = .{};
            var vals: List(*hir.Expr) = .{};
            names.items = names.items[0..0];
            spans.items = spans.items[0..0];
            for l in run.vars.items { // 收进记录就是用到了（只在 orderby 的键里用的也不报 S103）
                l.used = true;
                names.push(b.al(), l.name).!;
                spans.push(b.al(), .{ .begin = l.span.begin, .end = l.span.end }).!;
                types_l.push(b.al(), l.ty).!;
                vals.push(b.al(), local_ref(b, l, s)).!;
            }
            rec_t = tt.anon_struct(names.items, types_l.items);
            types_l.deinit(b.al());
            recs_t = std_instance(b, "std.core.collections.list", "List", &.{rec_t.!}, s);
            const rt = recs_t;
            if (rt == null) {
                vals.deinit(b.al());
                return;
            }
            const rl = hidden_local(b, "__records", rt, s);
            rl.is_mut = true;
            recs = rl;
            pre.stmts.push(b.al(), var_stmt(b, s, rl, empty_init(b, rt, s))).!; // 在整个查询前面（出错跳出也放得掉）
            query_step(b, body, method_call(b, local_ref(b, rl, s), "push", &.{ av, mk(b, rec_t.!, s, .{ .struct_init = vals.to_owned_slice(b.al()).! }) }, s), res, all, s);
        } };
        query_clauses(b, &r, 0, order_at, top);
        if (recs) |rl| {
            const items_t = recs_t.!.data.struct_;
            const ii = items_t.field_index("items").!;
            const less = order_fn(b, oc, rec_t.!, names.items, spans.items);
            const ss = std_decl(w, "std.core.collections.sort", "sort_by");
            if (less != null and ss != null and ss.!.kind == .fn_) {
                const sf = ss.!.decl.!.data.fn_decl;
                const items = mk(b, items_t.fields.items[ii].ty, s, .{ .field = .{ .base = local_ref(b, rl, s), .index = ii as u32 } });
                const fp = mk(b, tt.pointer(less.!.ty.!, false, false, false), s, .{ .fn_ref = less.! });
                const args = [_]*hir.Expr{ av, items, fp };
                const np = sf.params.len;
                const fixed = mem.alloc(b.al(), ?hir.Value, np).!;
                const checked = mem.alloc(b.al(), ?*hir.Expr, np).!;
                const lams = mem.alloc(b.al(), ?*ast.Node, np).!;
                for k in [0..np) {
                    fixed[k] = null;
                    checked[k] = if (k < args.len) args[k] else null;
                    lams[k] = null;
                }
                if (fn_instance(b, &w.mods[ss.!.owner], sf, null, fixed, checked, lams, s)) |inst| {
                    var call_args: List(*hir.Expr) = .{};
                    const ips = inst.ty.!.data.function.params;
                    for x, k in args, [0..) {
                        if (k < ips.len) call_args.push(b.al(), coerce(b, x, ips[k])).!;
                    }
                    query_step(b, top, mk(b, inst.ty.!.data.function.ret, s, .{ .call = .{ .callee = inst, .args = call_args.to_owned_slice(b.al()).! } }), res, all, s);
                }
            } else if (ss == null) {
                rep(b, "S004", oc.span, $"'orderby' needs std.core.sort (import std.core.sort)");
            }
            // 一个个记录：范围变量重新绑成记录的字段，接着查后面的子句
            const loop = new_while(b);
            const body = new_block(b, s);
            const items = hoist(b, mk(b, items_t.fields.items[ii].ty, s, .{ .field = .{ .base = local_ref(b, rl, s), .index = ii as u32 } }), top, "__sorted");
            const i = hidden_local(b, "__i", tt.usize_t(), s);
            i.is_mut = true;
            const cnt = hidden_local(b, "__n", tt.usize_t(), s);
            top.stmts.push(b.al(), var_stmt(b, s, cnt, mk(b, tt.usize_t(), s, .{ .len = items }))).!;
            top.stmts.push(b.al(), var_stmt(b, s, i, mk(b, tt.usize_t(), s, .{ .int = 0 }))).!;
            loop.cond = mk(b, tt.bool_t, s, .{ .compare = .{ .op = .lt, .lhs = local_ref(b, i, s), .rhs = local_ref(b, cnt, s) } });
            loop.cont = st(b, s, .{ .compound_assign = .{ .op = .add_wrap, .lhs = local_ref(b, i, s), .rhs = mk(b, tt.usize_t(), s, .{ .int = 1 }) } });
            const rec = mk(b, rec_t.!, s, .{ .index = .{ .base = items, .index = local_ref(b, i, s), .checked = false } });
            b.push_scope();
            var r2 = QueryRun{ .q, .all, .inner = loop, .tail = final_tail };
            for nm, k in names.items, [0..) {
                const ft = rec_t.!.data.struct_.fields.items[k].ty;
                const l = declare_query_var(b, nm, spans.items[k], ft);
                l.used = true; // 编译器重新绑的（用户写的那个已经查过）
                body.stmts.push(b.al(), var_stmt(b, s, l, mk(b, ft, s, .{ .field = .{ .base = rec, .index = k as u32 } }))).!;
                r2.vars.push(b.al(), l).!;
            }
            query_clauses(b, &r2, order_at + 1, q.clauses.len, body);
            b.pop_scope();
            loop.body = st(b, s, .{ .block = body });
            top.stmts.push(b.al(), st(b, s, .{ .while_ = loop })).!;
        }
        spans.deinit(b.al());
        names.deinit(b.al());
    }
    all.body = st(b, s, .{ .block = top });
    pre.stmts.push(b.al(), st(b, s, .{ .while_ = all })).!;
    if (recs) |rl| { // 排序的临时记录：不管成不成都放掉（放在整个查询后面）
        if (method_call(b, local_ref(b, rl, s), "deinit", &.{av}, s)) |free| pre.stmts.push(b.al(), st(b, s, .{ .expr = free })).!;
    }
    const cl = coll;
    if (cl == null) return error_expr(b, s); // 查出值的地方报过错了
    const out_t = tt.error_union(err.!, cl.ty);
    const out = hidden_local(b, "__query", out_t, s);
    out.is_mut = true;
    pre.stmts.push(b.al(), var_stmt(b, s, out, null)).!;
    // 出错：放掉收了的（组里的每个 List 和表），交出错误
    const fail = new_block(b, s);
    if (q.group_key != null) {
        if (method_call(b, local_ref(b, cl, s), "iter", &.{}, s)) |it_v| {
            const it = hidden_local(b, "__it", it_v.ty, s);
            it.is_mut = true;
            fail.stmts.push(b.al(), var_stmt(b, s, it, it_v)).!;
            const loop = new_while(b);
            const body = new_block(b, s);
            if (method_call(b, local_ref(b, it, s), "next", &.{}, s)) |nx| {
                const ot = nx.ty;
                const e = hidden_local(b, "__entry", ot, s);
                body.stmts.push(b.al(), var_stmt(b, s, e, nx)).!;
                const empty = mk(b, tt.bool_t, s, .{ .unary = .{ .op = .not, .operand = mk(b, tt.bool_t, s, .{ .opt_has = local_ref(b, e, s) }) } });
                body.stmts.push(b.al(), st(b, s, .{ .if_ = .{ .cond = empty, .then = st(b, s, .{ .break_ = .{ .target = loop } }), .otherwise = null } })).!;
                const ent = mk(b, ot.data.optional, s, .{ .opt_value = .{ .opt = local_ref(b, e, s), .checked = false } });
                const et = ot.data.optional.data.pointer.elem;
                if (et.data == .struct_) {
                    if (et.data.struct_.field_index("value")) |vi| {
                        const val = mk(b, et.data.struct_.fields.items[vi].ty, s, .{ .field = .{ .base = mk(b, et, s, .{ .deref = ent }), .index = vi as u32 } });
                        if (method_call(b, val, "deinit", &.{av}, s)) |d| body.stmts.push(b.al(), st(b, s, .{ .expr = d })).!;
                    }
                }
            }
            loop.body = st(b, s, .{ .block = body });
            fail.stmts.push(b.al(), st(b, s, .{ .while_ = loop })).!;
        }
    }
    if (method_call(b, local_ref(b, cl, s), "deinit", &.{av}, s)) |d| fail.stmts.push(b.al(), st(b, s, .{ .expr = d })).!;
    fail.stmts.push(b.al(), st(b, s, .{ .assign = .{ .lhs = local_ref(b, out, s), .rhs = mk(b, out_t, s, .{ .err_wrap_err = mk(b, err.!, s, .{ .err_code = local_ref(b, res, s) }) }) } })).!;
    const ok = new_block(b, s);
    ok.stmts.push(b.al(), st(b, s, .{ .assign = .{ .lhs = local_ref(b, out, s), .rhs = mk(b, out_t, s, .{ .err_wrap_ok = local_ref(b, cl, s) }) } })).!;
    pre.stmts.push(b.al(), st(b, s, .{ .if_ = .{ .cond = mk(b, tt.bool_t, s, .{ .err_is_err = local_ref(b, res, s) }), .then = st(b, s, .{ .block = fail }), .otherwise = st(b, s, .{ .block = ok }) } })).!;
    return stmt_expr(b, out_t, s, pre, local_ref(b, out, s));
}

fn coll_start(b: *Body, pre: *hir.Block, t: *Type, s: ast.Span) *hir.Local {
    const l = hidden_local(b, "__collect", t, s);
    l.is_mut = true;
    pre.stmts.insert(b.al(), 0, var_stmt(b, s, l, empty_init(b, t, s))).!;
    return l;
}

// 一个结构体的空字面量（字段都用默认值）：List(T){}
pub fn empty_init(b: *Body, t: *Type, s: ast.Span) *hir.Expr {
    const node = mem.create(b.al(), ast.Node).!;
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
    const decl = mem.create(b.al(), ast.FnDecl).!;
    decl.* = .{ .name = fmt.alloc_print(b.al(), $"{outer_fn.display}.order{id}").!, .name_span = s };
    const func = mem.create(b.al(), hir.Function).!;
    func.* = .{ .decl, .display = decl.name, .symbol = fmt.alloc_print(b.al(), $"{outer_fn.symbol}.order{id}").!, .unit = c.unit };
    const rp = tt.pointer(rec_t, true, false, false);
    const params = mem.alloc(b.al(), *hir.Local, 2).!;
    for k in [0..2) {
        const l = mem.create(b.al(), hir.Local).!;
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
                body.stmts.push(b.al(), var_stmt(&inner, s, l, mk(&inner, ft, s, .{ .field = .{ .base = rec, .index = f as u32 } }))).!;
            }
            const mark = w.mark();
            const v = check(&inner, key.expr, null);
            if (w.diags.items.len > mark.diags) ok = false; // 只报一次（两边是同一个写法）
            if (k == 1 and !ok) w.rewind(mark);
            inner.pop_scope();
            const h = hidden_local(&inner, if (k == 1) "__ky" else "__kx", v.ty, s);
            body.stmts.push(b.al(), var_stmt(&inner, s, h, v)).!;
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
        body.stmts.push(b.al(), st(&inner, s, .{ .if_ = .{ .cond = before_lt.!, .then = st(&inner, s, .{ .return_ = .{ .value = mk(&inner, tt.bool_t, s, .{ .bool_ = true }) } }), .otherwise = null } })).!;
        body.stmts.push(b.al(), st(&inner, s, .{ .if_ = .{ .cond = after_lt.!, .then = st(&inner, s, .{ .return_ = .{ .value = mk(&inner, tt.bool_t, s, .{ .bool_ = false }) } }), .otherwise = null } })).!;
    }
    body.stmts.push(b.al(), st(&inner, s, .{ .return_ = .{ .value = mk(&inner, tt.bool_t, s, .{ .bool_ = false }) } })).!;
    inner.pop_scope();
    func.body = body;
    w.functions.push(w.a, func).!;
    return if (ok) func else null;
}

// 键的 <：字符串按字节（std.core.mem.less），别的照 <
fn order_lt(b: *Body, x: *hir.Expr, y: *hir.Expr, ms: ?*Symbol, s: ast.Span) ?*hir.Expr {
    if (types.is_string(x.ty) and ms != null and ms.!.kind == .fn_ and ms.!.func != null) {
        const args = mem.alloc(b.al(), *hir.Expr, 2).!;
        args[0] = x;
        args[1] = y;
        return mk(b, b.tt().bool_t, s, .{ .call = .{ .callee = ms.!.func.!, .args } });
    }
    return value_lt(b, x, y, s);
}
