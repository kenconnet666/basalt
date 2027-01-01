// SQL 查询里调的函数：带 @SqlFn、@SqlCall、@SqlGroup、@SqlWindow 的库函数（basalt-query 的 model/attrs.bsl），一句 return 的用户函数（体贴进来）

import std.core.mem;
import std.core.fmt;
import std.core.collections.{List, RawList};
import basalt.syntax.ast;
import .hir;
import .code_index;

// 带 @SqlFn(.{ .sqlite = "…", .postgres = "…", .mysql = "…" })（basalt-query 的 model/attrs.bsl）的函数：不看体，按方言的模板翻（渲染时才知道方言）。
// f(…)、模块.f(…)；x.replace(a, …) 这样的方法在数据源的 Methods 里找同名的函数（$1 是 x）
pub fn sql_fn_call(cx: *Cx, c: ast.Call) ?u32 {
    var recv: ?*ast.Node = null;
    var func: ?*hir.Function = null;
    const d = sql_fn_decl(cx, c.callee, &recv, &func) ?? return null;
    if (cx.b.x.c.w.opts.probe) |p| { // 补全：实参多半还没写全，后面数个数就停了——先看探针在不在里面
        for x in c.args { if (!p.hit and cx.uses_var(x)) _ = cx.ser(x); }
    }
    if (fn_attr(d, "SqlCall")) |a| return sql_call(cx, c, d, a);
    const attr = fn_attr(d, "SqlFn") ?? return null;
    index_call(cx, c.callee);
    if (recv != null and c.callee.data == .field) cx.note_method(c.callee.data.field); // 列上的方法（b.id.replace(…)）：指到 std 的
    const at_over = window_at(cx, c); // 有个参数是窗口：函数(…) OVER (…)
    const over = if (at_over) |i| c.args[i] else null;
    var args = RawList(*ast.Node){};
    defer args.deinit(cx.al());
    if (recv) |r| args.push(cx.al(), r);
    for x, i in c.args, [0..) { if (i != at_over) args.push(cx.al(), x); }
    if (over == null and !sql_fn_args(cx, c, d, func, args.items, recv != null)) return 0;
    if (over != null) {
        for p in d.params[#min(c.args.len, d.params.len)..] { // 没写的用默认值（字面量：win.lag 的隔几行）
            const v = p.value ?? break;
            if (v.data != .int_lit) break;
            args.push(cx.al(), cx.mk(v.data));
        }
        if (args.items.len + 1 != d.params.len) {
            var names = List(u8).init(cx.al());
            for p in d.params { names.print($"{if (names.items.len == 0) "" else ", "}{p.name}"); }
            cx.bad(c.callee.span, fmt.alloc_print(cx.al(), $"'{d.name}' takes ({names.items})"));
            return 0;
        }
    }
    var used: u32 = 0; // 模板用到第几个参数（从 1 数）的位图
    var sqls = RawList(ast.InitItem){};
    const items: []const ast.InitItem = if (attr.args.len == 1
        and attr.args[0].data == .anon_init) attr.args[0].data.anon_init
        else &.{};
    for it in items {
        if (it.value.data != .string_lit) {
            cx.bad(c.callee.span, "the SQL of an @SqlFn function must be a string literal");
            return 0;
        }
        const text = it.value.data.string_lit;
        for ch, i in text, [0..) {
            if (ch == '$' and i + 1 < text.len and text[i + 1] >= '1' and text[i + 1] <= '9')
                used |= (1 as u32) << ((text[i + 1] - '0') as u5);
        }
        sqls.push(cx.al(), cx.item(it.name, cx.str(text)));
    }
    var ids = RawList(ast.InitItem){};
    var first: ?u32 = null; // 第一个参数的节点
    for x, i in args.items, [0..) { // 模板没用到的参数（分配器）不翻
        const v: u32 = if (i < 9 and (used >> ((i + 1) as u5)) & 1 == 1) cx.ser(x) + 1 else 0;
        if (v == 0) cx.skipped(x); // 模板没用到的（分配器）：不翻，照普通的表达式登记
        if (i == 0 and v != 0) first = v - 1;
        ids.push(cx.al(), cx.item("", cx.int(v)));
    }
    const sql = cx.item("sql", cx.anon(sqls.to_owned_slice(cx.al())));
    const list = cx.item("args", cx.addr(cx.anon(ids.to_owned_slice(cx.al()))));
    const id = if (over) |o| window(cx, o, sql, list) else cx.push_node("native", &.{ sql, list });
    return cx.int_if(id, returns_int(cx, d, first));
}

// 函数的返回类型是整数；写成 T（win.sum(v: $T, …) T）的看第一个参数的节点
fn returns_int(cx: *Cx, d: *const ast.FnDecl, first: ?u32) bool {
    var t = d.ret ?? return false;
    if (t.data == .optional_type) t = t.data.optional_type;
    if (cast_kind(t)) |k| return k == "cast_int";
    if (t.data != .ident or d.params.len == 0) return false;
    const p = d.params[0].ty ?? return false;
    return p.data == .infer_type and first != null and cx.is_int(first);
}

// 带 @SqlCall(.{ .func = "ts_trunc_$2" }) 的函数：计划里有的函数（plan.Func），每个方言自己知道怎么写。
// 名字里的 $n 换成第 n 个参数（枚举字面量）的名字；实参是 .args 里写的那几个（"$2 $3"，至多两个），没写时是剩下的参数。
// 编译期的参数（comptime pattern）要写成字面量：渲染的时候拿它拼 SQL
pub fn sql_call(cx: *Cx, c: ast.Call, d: *ast.FnDecl, attr: ast.Attr) u32 {
    index_call(cx, c.callee);
    const spec = attr_text(attr, "func") ?? {
        cx.bad(c.callee.span, "@SqlCall needs .func, a string literal");
        return 0;
    };
    if (c.args.len != d.params.len) {
        cx.bad(c.callee.span, "wrong number of arguments");
        return 0;
    }
    var name = RawList(u8){};
    defer name.deinit(cx.al());
    var used: u32 = 0;
    var i: usize = 0;
    while (i < spec.len) : (i += 1) {
        if (spec[i] != '$' or i + 1 >= spec.len or spec[i + 1] < '1' or spec[i + 1] > '9') {
            name.push(cx.al(), spec[i]);
            continue;
        }
        i += 1;
        const at = (spec[i] - '1') as usize;
        if (at < c.args.len and c.args[at].data is .enum_lit word) if (code_index.probing(cx.b.x.c, word)) { // 补全：dates.trunc(x, .探针)
            const owner = &cx.b.x.c.w.mods[(callee_symbol(cx, c.callee) ?? return 0).owner];
            if (d.params[at].ty) |ty| code_index.probe_type(cx.b.x.c, resolve_type(.{ .c = owner }, ty), true);
            cx.failed = true;
            return 0;
        };
        if (at >= c.args.len or c.args[at].data != .enum_lit) {
            cx.bad(
                if (at < c.args.len) c.args[at].span else c.callee.span,
                "this argument is a literal here, like .month (it picks the SQL at compile time)"
            );
            return 0;
        }
        used |= (1 as u32) << (at as u5);
        name.append_slice(cx.al(), c.args[at].data.enum_lit);
    }
    const picked = attr_text(attr, "args");
    var ids = [_]u32{ 0, 0 };
    var n: usize = 0;
    for x, k in c.args, [0..) {
        if ((used >> (k as u5)) & 1 == 1) continue;
        if (picked) |names| {
            if (!names.contains(&.{ '$', '1' + #trunc(u8, k) })) {
                cx.skipped(x); // 用不到的（分配器）：照普通的表达式登记
                continue;
            }
        }
        if (d.params[k].is_comptime and x.data != .string_lit) {
            cx.bad(x.span, "this argument is a string literal here (it picks the SQL at compile time)");
            return 0;
        }
        if (n == ids.len) {
            cx.bad(c.callee.span, "@SqlCall functions take at most two values");
            return 0;
        }
        ids[n] = cx.ser(x);
        n += 1;
    }
    const id = cx.call_node(mem.dupe(cx.al(), u8, name.items), ids[0], if (n == 2) ids[1] else ids[0]);
    return cx.int_if(id, returns_int(cx, d, ids[0]));
}

// 键外面套的函数带 @SqlGroup：分组的方式（plan.GroupMode 的成员名）
pub fn group_mode_of(cx: *Cx, callee: *ast.Node) ?[]const u8 {
    var recv: ?*ast.Node = null;
    var func: ?*hir.Function = null;
    const d = sql_fn_decl(cx, callee, &recv, &func) ?? return null;
    return attr_text(fn_attr(d, "SqlGroup") ?? return null, "mode");
}

// 库里翻成 SQL 的函数，而且不是列上的方法：dates.format(…)、win.sum(…)，参数全写在括号里
pub fn is_free_sql_fn(cx: *Cx, callee: *ast.Node) bool {
    var recv: ?*ast.Node = null;
    var func: ?*hir.Function = null;
    const d = sql_fn_decl(cx, callee, &recv, &func) ?? return false;
    return recv == null and (fn_attr(d, "SqlFn") != null or fn_attr(d, "SqlCall") != null);
}

pub fn is_sql_fn(cx: *Cx, callee: *ast.Node) bool {
    var recv: ?*ast.Node = null;
    var func: ?*hir.Function = null;
    const d = sql_fn_decl(cx, callee, &recv, &func) ?? return false;
    return fn_attr(d, "SqlFn") != null or fn_attr(d, "SqlCall") != null;
}

// 翻成 SQL 函数、给文字的（dates.format(a, u.created_at, "yyyy-MM")）：后面能接着取子串、找
pub fn gives_text(cx: *Cx, callee: *ast.Node) bool {
    var recv: ?*ast.Node = null;
    var func: ?*hir.Function = null;
    const d = sql_fn_decl(cx, callee, &recv, &func) ?? return false;
    if (fn_attr(d, "SqlFn") == null and fn_attr(d, "SqlCall") == null) return false;
    var t = d.ret ?? return false;
    while (t.data == .optional_type or t.data == .error_union_type) {
        t = if (t.data == .optional_type) t.data.optional_type else t.data.error_union_type;
    }
    return t.data == .slice_type
        and t.data.slice_type.elem.data == .ident
        and t.data.slice_type.elem.data.ident == "u8";
}

// where 里的 lambda 不当普通函数查：个数、类型在这里照声明查（不然到数据库才报）。不带范围变量的实参当普通表达式查一遍
// （模板没用到的分配器也算用过了），字段比类型（可空的不管：NULL 在 SQL 里传下去；数之间不分宽度）
pub fn sql_fn_args(cx: *Cx, c: ast.Call, d: *ast.FnDecl, func: ?*hir.Function, args: []*ast.Node, method: bool) bool {
    const first: usize = if (method) 1 else 0;
    if (args.len != d.params.len) {
        const want = d.params.len -| first;
        const plural = if (want == 1) "" else "s";
        if (!cx.failed) rep(cx.b, "S010", c.callee.span, $"'{d.name}' takes {want} argument{plural}, got {c.args.len}");
        cx.failed = true;
        return false;
    }
    const sig = if (func) |f| f.ty else null;
    const errors = cx.b.x.c.w.errors;
    for x, i in args, [0..) {
        const want = if (sig) |t| t.data.function.params[i] else null;
        if (!cx.uses_var(x)) {
            _ = expr(cx.b, x, want);
            if (cx.b.x.c.w.errors != errors) cx.failed = true;
        } else if (want) |w| {
            const have = cx.chain_type(x) ?? continue;
            const to = if (w.data == .optional) w.data.optional else w;
            if (have == to or (have.is_numeric() and to.is_numeric())) continue;
            if (!cx.failed) rep(cx.b, "S002", x.span, $"expected {tname(cx.b, to)}, found {tname(cx.b, have)}");
            cx.failed = true;
        }
    }
    return !cx.failed;
}

pub fn sql_fn_decl(cx: *Cx, callee: *ast.Node, recv: *?*ast.Node, func: *?*hir.Function) ?*ast.FnDecl {
    const w = cx.b.x.c.w;
    if (callee.data == .field and homed(cx, callee) == null and cx.uses_var(callee.data.field.base)) {
        const f = callee.data.field;
        const nd = (cx.methods ?? return null).named() ?? return null;
        recv.* = f.base;
        if (method_of(w, cx.methods.!, f.name)) |m| {
            func.* = m;
            return m.decl;
        }
        return nd.generic_fns.get(f.name);
    }
    const sym = callee_symbol(cx, callee) ?? return null;
    const d = sym.decl ?? return null;
    if (d.data != .fn_decl) return null;
    if (!sym.generic) {
        resolve(&w.mods[sym.owner], sym);
        func.* = sym.func;
    }
    return d.data.fn_decl;
}

// callee 指的函数：f、模块.f；贴进来的函数体里的按它自己的模块查好的那个
pub fn callee_symbol(cx: *Cx, callee: *ast.Node) ?*Symbol {
    if (homed(cx, callee)) |s| return s;
    switch (callee.data) {
        .ident => |name| return if (cx.var_index(name) == null) lookup(cx.b.x.c, name, cx.b.at(callee.span)) else null,
        .field => |f| {
            if (cx.uses_var(f.base)) return null;
            const m = module_named(cx.b.ctx(), f.base) ?? return null;
            return module_member(cx.b.ctx(), m, f.base, f.name, f.name_span, true);
        },
        else => return null,
    }
}

pub fn homed(cx: *Cx, callee: *ast.Node) ?*Symbol {
    for h in cx.homes.items { if (h.node == callee) return h.sym; }
    return null;
}

// LSP：函数名着色、跳到函数（贴进来的体里的不登记：它在自己的文件里登记过）
fn index_call(cx: *Cx, callee: *ast.Node) void {
    if (homed(cx, callee) == null) code_index.index_callee(cx.b, callee);
}

// 查询里调用户的函数：体是一句 return（前面可以有 comptime { … } 的检查）、参数个数对得上时，复制返回的表达式、参数换成实参。
// 体里只认参数、字面量、字段、运算、方法调用、别的函数的调用（在函数自己的模块里查；别的名字不内联，照旧报“翻不了”）。
// 复制出的节点用零长度的位置（函数体在别的文件：原位置拿到这里会登记错地方），换进去的实参是调用处的节点、位置照旧
pub fn inline_call(cx: *Cx, c: ast.Call) ?*ast.Node {
    const s = callee_symbol(cx, c.callee) ?? return null;
    if (s.kind != .fn_) return null;
    const d = s.decl ?? return null;
    if (d.data != .fn_decl) return null;
    const f = d.data.fn_decl;
    if (f.params.len != c.args.len) return null;
    const body = f.body ?? return null;
    cx.b.x.c.w.borrow(f);
    if (body.data != .block) return null;
    var ret: ?*ast.Node = null;
    for st in body.data.block.stmts {
        switch (st.data) {
            .comptime_expr => {},
            .return_expr => |v| {
                if (ret != null) return null;
                ret = v ?? return null;
            },
            else => return null,
        }
    }
    const e = subst(cx, &cx.b.x.c.w.mods[s.owner], ret ?? return null, f.params, c.args) ?? return null;
    index_call(cx, c.callee); // LSP：函数名着色、跳到函数
    return e;
}

// callee 指的是视图（query.view 声明的常量）时给出它的 lambda；home 给出它写在哪个模块（体里的名字在那里查）
pub fn view_lambda(cx: *Cx, callee: *ast.Node, home: **Checker) ?*ast.Node {
    home.* = cx.b.x.c;
    var s = homed(cx, callee);
    if (s == null) {
        switch (callee.data) {
            .ident => |name| {
                if (cx.var_index(name) != null) return null;
                if (cx.b.find_local(name)) |l| return local_view(cx.b, l);
                s = lookup(cx.b.x.c, name, cx.b.at(callee.span));
            },
            .field => |f| {
                if (cx.uses_var(f.base)) return null;
                const m = module_named(cx.b.ctx(), f.base) ?? return null;
                s = module_member(cx.b.ctx(), m, f.base, f.name, f.name_span, true);
            },
            else => return null,
        }
    }
    const sym = s ?? return null;
    const lam = symbol_view(cx, sym) ?? return null;
    home.* = &cx.b.x.c.w.mods[sym.owner];
    return lam;
}

// 全局常量 s 是视图（初值是带 @SqlView 的函数的调用、最后一个实参是 lambda）时给出那个 lambda
fn symbol_view(cx: *Cx, s: *Symbol) ?*ast.Node {
    if (s.kind != .global) return null;
    const d = s.decl ?? return null;
    if (d.data != .var_decl) return null;
    const v = d.data.var_decl.value ?? return null;
    if (v.data != .call or v.data.call.args.len == 0 or v.data.call.args[^1].data != .lambda) return null;
    const home = &cx.b.x.c.w.mods[s.owner];
    const callee = v.data.call.callee;
    var f: ?*Symbol = null;
    switch (callee.data) {
        .ident => |name| f = lookup(home, name, home.at(callee.span)),
        .field => |fd| {
            var x = cx.b.x;
            x.c = home;
            if (module_named(x, fd.base)) |m| f = module_member(x, m, fd.base, fd.name, fd.name_span, true);
        },
        else => {},
    }
    const fd = (f ?? return null).decl ?? return null;
    if (fd.data != .fn_decl or fn_attr(fd.data.fn_decl, "SqlView") == null) return null;
    return v.data.call.args[^1];
}

// home：n 写在哪个模块里（它调的函数在那里查）
pub fn subst(cx: *Cx, home: *Checker, n: *ast.Node, params: []const ast.Param, args: []*ast.Node) ?*ast.Node {
    switch (n.data) {
        .ident => |x| {
            var k = cx.bound.items.len;
            while (k > 0) { // 体里的 lambda 自己的参数（里层的先找：同名时盖住外面的）
                k -= 1;
                if (cx.bound.items[k] == x) return cx.mk(n.data);
            }
            for p, i in params, [0..) {
                if (p.name != x) continue;
                cx.param_uses += 1;
                return args[i];
            }
            // 别的视图（u.posts.select(post_card) 的 post_card）：局部的原样留着（用的地方就在同一个函数里），
            // 全局的在视图自己的模块里查好、带过去
            if (home == cx.b.x.c) {
                if (cx.b.find_local(x)) |l| return if (local_view(cx.b, l) != null) cx.mk(n.data) else null;
            }
            const s = lookup(home, x, home.at(n.span)) ?? return null;
            return if (symbol_view(cx, s) != null) keep_callee(cx, n, s) else null;
        },
        .lambda => |lam| { // 体里的 lambda（u.posts.count(|p| => …)、嵌套的 select(|p| => …)）：它的参数原样留着，体照换
            const body = lam.body ?? return null;
            for p in lam.params { if (p.pattern.destructure or p.pattern.fields.len != 0) return null; }
            const ps = mem.alloc(cx.al(), ast.LambdaParam, lam.params.len);
            const mark = cx.bound.items.len;
            for p, i in lam.params, [0..) {
                const cap = mem.create(cx.al(), ast.Capture);
                cap.* = .{ .name = p.pattern.name, .span = cx.synth(), .quiet = true };
                ps[i] = .{ .pattern = cap };
                cx.bound.push(cx.al(), p.pattern.name);
            }
            const out = subst(cx, home, body, params, args);
            cx.bound.items = cx.bound.items[0..mark];
            return cx.mk(.{ .lambda = .{ .params = ps, .body = out ?? return null } });
        },
        .int_lit, .float_lit, .string_lit, .bool_lit, .null_lit, .enum_lit, .char_lit => return cx.mk(n.data),
        .field => |f| {
            const base = subst(cx, home, f.base, params, args) ?? return null;
            return cx.mk(.{ .field = .{ .base, .name = f.name, .name_span = cx.synth(), .opt = f.opt } });
        },
        .binary => |x| {
            const l = subst(cx, home, x.lhs, params, args) ?? return null;
            const r = subst(cx, home, x.rhs, params, args) ?? return null;
            return cx.mk(.{ .binary = .{ .op = x.op, .op_span = cx.synth(), .lhs = l, .rhs = r } });
        },
        .unary => |x| {
            const o = subst(cx, home, x.operand, params, args) ?? return null;
            return cx.mk(.{ .unary = .{ .op = x.op, .operand = o } });
        },
        .call => |cc| {
            // x.starts_with("…")：方法；f(…)、模块.f(…)：别的函数，在 home 里查好、记在节点上（翻的时候按模板翻或再内联它）
            const own = home_symbol(cx, home, cc.callee, params);
            const callee = if (own) |s| keep_callee(cx, cc.callee, s)
                else (subst(cx, home, cc.callee, params, args) ?? return null);
            const used = cx.param_uses;
            const out = mem.alloc(cx.al(), *ast.Node, cc.args.len);
            for x, i in cc.args, [0..) { out[i] = subst(cx, home, x, params, args) ?? return null; }
            if (own) |s| { // 没有用到参数的当普通表达式在调用处查：名字在那里得是同一个函数
                if (cx.param_uses == used and !same_here(cx, cc.callee, s)) return null;
            }
            return cx.mk(.{ .call = .{ .callee, .args = out } });
        },
        .if_expr => |x| { // if (c) a else b：CASE（带捕获的、没有 else 的不内联）
            if (x.capture != null or x.else_capture != null) return null;
            const other = x.otherwise ?? return null;
            var y = x;
            y.cond = subst(cx, home, x.cond, params, args) ?? return null;
            y.then = subst(cx, home, x.then, params, args) ?? return null;
            y.otherwise = subst(cx, home, other, params, args) ?? return null;
            return cx.mk(.{ .if_expr = y });
        },
        .builtin_call => |x| { // #sqrt(x) 这些
            var y = x;
            const out = mem.alloc(cx.al(), *ast.Node, x.args.len);
            for a, i in x.args, [0..) { out[i] = subst(cx, home, a, params, args) ?? return null; }
            y.args = out;
            return cx.mk(.{ .builtin_call = y });
        },
        .slice => |x| { // p.title[0..6]
            const base = subst(cx, home, x.base, params, args) ?? return null;
            const lo = subst(cx, home, x.lo, params, args) ?? return null;
            const hi = if (x.hi) |h| subst(cx, home, h, params, args) ?? return null else null;
            return cx.mk(.{ .slice = .{ .base, .lo, .hi } });
        },
        .index => |x| {
            if (x.more.len != 0) return null;
            const base = subst(cx, home, x.base, params, args) ?? return null;
            return cx.mk(.{ .index = .{ .base, .index = subst(cx, home, x.index, params, args) ?? return null } });
        },
        .range => |x| {
            var y = x;
            if (x.lo) |v| y.lo = subst(cx, home, v, params, args) ?? return null;
            if (x.hi) |v| y.hi = subst(cx, home, v, params, args) ?? return null;
            return cx.mk(.{ .range = y });
        },
        .in_expr => |x| {
            var y = x;
            y.value = subst(cx, home, x.value, params, args) ?? return null;
            y.set = subst(cx, home, x.set, params, args) ?? return null;
            y.op_span = cx.synth();
            return cx.mk(.{ .in_expr = y });
        },
        .unwrap_error => |x| return cx.mk(.{ .unwrap_error = subst(cx, home, x, params, args) ?? return null }),
        .istring => |parts| { // $"{u.last}{u.first}"
            const out = mem.dupe(cx.al(), ast.IStringPart, parts);
            for *x in out { if (x.expr) |e| x.expr = subst(cx, home, e, params, args) ?? return null; }
            return cx.mk(.{ .istring = out });
        },
        .as_expr => |x| return cx.mk(.{ .as_expr = .{
            .value = subst(cx, home, x.value, params, args) ?? return null,
            .ty = x.ty
        } }), // 类型照抄
        .anon_init, .typed_init => { // 视图的体 .{ .title = p.title, … }：每一项换掉参数
            const its = row_items(n) ?? return null;
            const out = mem.alloc(cx.al(), ast.InitItem, its.len);
            for x, i in its, [0..) {
                if (x.spread) return null;
                out[i] = .{
                    .name = x.name,
                    .name_span = cx.synth(),
                    .value = subst(cx, home, x.value, params, args) ?? return null
                };
            }
            const row = row_with(cx, n, out);
            if (row.data == .typed_init) row.data.typed_init.ty = carry_type(cx, home, row.data.typed_init.ty);
            return row;
        },
        else => return null,
    }
}

// callee 是 home 里的函数（f、模块.f）时给出它；参数上的方法（x.starts_with）给 null
fn home_symbol(cx: *Cx, home: *Checker, callee: *ast.Node, params: []const ast.Param) ?*Symbol {
    var root = callee;
    while (root.data == .field) root = root.data.field.base;
    if (root.data != .ident) return null;
    for p in params { if (p.name == root.data.ident) return null; }
    if (callee.data == .ident) return lookup(home, callee.data.ident, home.at(callee.span));
    var x = cx.b.x;
    x.c = home;
    const f = callee.data.field;
    const m = module_named(x, f.base) ?? return null;
    return module_member(x, m, f.base, f.name, f.name_span, true);
}

fn keep_callee(cx: *Cx, callee: *ast.Node, s: *Symbol) *ast.Node {
    const n = cx.mk(callee.data);
    cx.homes.push(cx.al(), .{ .node = n, .sym = s });
    return n;
}

// 视图里写的类型（ShelfCount{ … }）在它自己的模块里查好、带到用它的地方：名字换成写不出来的一个，resolve_type 认得
fn carry_type(cx: *Cx, home: *Checker, n: *ast.Node) *ast.Node {
    const w = cx.b.x.c.w;
    const t = resolve_type(.{ .c = home }, n);
    var k: usize = 0;
    while (k < w.carried_types.items.len and w.carried_types.items[k] != t) k += 1;
    if (k == w.carried_types.items.len) w.carried_types.push(w.a, t);
    return cx.mk(.{ .ident = fmt.alloc_print(cx.al(), $"{carried}{k}") });
}

const carried = "_#t";

pub fn carried_type(w: *World, name: []const u8) ?*Type {
    const k = fmt.parse_int(usize, name.strip_prefix(carried) ?? return null, 10) catch return null;
    return if (k < w.carried_types.items.len) w.carried_types.items[k] else null;
}

fn same_here(cx: *Cx, callee: *ast.Node, s: *Symbol) bool {
    if (callee.data != .ident) return false;
    return lookup(cx.b.x.c, callee.data.ident, cx.b.at(cx.synth())) == s;
}

// 第几个参数是窗口（类型上带 @SqlWindow，basalt-query 的 win.Over）；没有是 null
pub fn window_at(cx: *Cx, c: ast.Call) ?usize {
    return c.args.index_where(|x| => is_window(cx, x));
}

fn is_window(cx: *Cx, x: *ast.Node) bool {
    var o = x;
    while (o.data == .call and o.data.call.callee.data == .field and o.data.call.callee.data.field.base.data == .call)
        o = o.data.call.callee.data.field.base; // 链的开头：win.over()
    if (o.data != .call or o.data.call.args.len != 0 or cx.uses_var(o)) return false;
    const nd = check(cx.b, o, null).ty.named() ?? return false;
    return nd.attrs.any(|a| => a.name == "SqlWindow" or a.name.ends_with(".SqlWindow"));
}

// 一个键，或者 .{ m.year, m.month } 里的几个（同查询自己的 order_by）；倒着给：窗口的链从外往里走，走完整个再倒回来
fn keys_back(cx: *Cx, n: *ast.Node) []const *ast.Node {
    var out = RawList(*ast.Node){};
    if (n.data is .anon_init items) {
        for x in items { out.push(cx.al(), x.value); }
    } else out.push(cx.al(), n);
    out.items.reverse();
    return out.items;
}

// 函数(…) OVER (…)：Tree.windows 里记一项（函数的模板、参数、分区、排序、框），表达式里放 window 节点
pub fn window(cx: *Cx, spec: *ast.Node, sql: ast.InitItem, args: ast.InitItem) u32 {
    var parts = RawList(u32){};
    var orders = RawList(ast.InitItem){};
    var frame: ?*ast.Node = null; // .rows(…) / .range(…)：最后写的那个（从外往里走，先看到的就是）
    var o = spec;
    while (o.data.call.callee.data == .field and o.data.call.callee.data.field.base.data == .call) { // 从外往里走：最后写的在最外面，到开头的 win.over() 为止
        const of = o.data.call.callee.data.field;
        const given = o.data.call.args;
        if ((of.name == "rows" or of.name == "range") and given.len == 2) {
            const lo = frame_bound(cx, given[0]) ?? return 0;
            const hi = frame_bound(cx, given[1]) ?? return 0;
            if (frame == null)
                frame = cx.anon(&.{ cx.item("kind", cx.enum_of(of.name)), cx.item("from", lo), cx.item("to", hi) });
        } else if (of.name == "partition_by" and given.len == 1) {
            for k in keys_back(cx, given[0]) { parts.push(cx.al(), cx.ser(k)); }
        } else if (of.name in .{ "order_by", "order_by_desc", "then_by", "then_by_desc" } and given.len == 1) {
            const desc = of.name.ends_with("_desc");
            for k in keys_back(cx, given[0]) {
                orders.push(cx.al(), cx.item("", cx.anon(&.{
                    cx.item("node", cx.int(cx.ser(k))), cx.item("desc", cx.mk(.{ .bool_lit = desc }))
                })));
            }
        } else {
            cx.bad(
                o.span,
                "a window takes partition_by(…), order_by(…), order_by_desc(…), then_by(…), then_by_desc(…), rows(…) and range(…)"
            );
            return 0;
        }
        o = of.base;
    }
    parts.items.reverse(); // 按写的先后
    orders.items.reverse();
    cx.windows.push(cx.al(), cx.item("", cx.anon(&.{
        sql,
        args,
        cx.item("partition", index_list(cx, parts.to_owned_slice(cx.al()))),
        cx.item("orders", cx.addr(cx.anon(orders.to_owned_slice(cx.al())))),
        cx.item("frame", frame ?? cx.anon(&.{})),
    })));
    return cx.push_node("window", &.{cx.item("n", cx.int(cx.windows.items.len - 1))});
}

// 框的一个边界：.unbounded_preceding / .current_row / .unbounded_following，或者 .{ .preceding = 2 } / .{ .following = 2 }（n 是字面量）
pub fn frame_bound(cx: *Cx, n: *ast.Node) ?*ast.Node {
    switch (n.data) {
        .enum_lit => |name| {
            if (name == "unbounded_preceding" or name == "current_row" or name == "unbounded_following")
                return cx.anon(&.{cx.item("kind", cx.enum_of(name))});
        },
        .anon_init => |its| {
            if (its.len == 1
                    and (its[0].name == "preceding" or its[0].name == "following")
                    and its[0].value.data == .int_lit) {
                return cx.anon(&.{
                    cx.item("kind", cx.enum_of(its[0].name)),
                    cx.item("n", cx.mk(.{ .int_lit = its[0].value.data.int_lit }))
                });
            }
        },
        else => {},
    }
    cx.bad(
        n.span,
        "a window frame bound is .unbounded_preceding, .current_row, .unbounded_following, .{ .preceding = n } or .{ .following = n } (n a literal)"
    );
    return null;
}

// 函数上名叫 name 的属性（@SqlFn、@query.SqlFn 都算）：编译器按属性认库里的函数，不认模块、函数的名字
pub fn fn_attr(d: *const ast.FnDecl, name: []const u8) ?ast.Attr {
    for x in d.attrs {
        if (x.name == name
                or (x.name.ends_with(name) and x.name.len > name.len and x.name[x.name.len - name.len - 1] == '.'))
            return x;
    }
    return null;
}

// 属性里 .key = "…" 的文字：@SqlCall(.{ .func = "same" })
pub fn attr_text(x: ast.Attr, key: []const u8) ?[]const u8 {
    if (x.args.len != 1 or x.args[0].data != .anon_init) return null;
    for it in x.args[0].data.anon_init {
        if (it.name == key and it.value.data == .string_lit) return it.value.data.string_lit;
    }
    return null;
}
