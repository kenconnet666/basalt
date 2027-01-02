//*
编译期的值：什么算常量、要的地方求出来、折成字面量；comptime var、comptime { … }；函数体以外的初值、默认值、长度；
悄悄试查一段（Trial）。
*//

import std.core.mem;
import std.core.fmt;
import std.core.collections.{List, RawList};
import std.core.text.ascii;
import basalt.syntax.ast;
import .hir;
import .types;
import .eval;
import .guesses;

// 类型函数以外的 comptime var / comptime const：只在编译期有，值记在 ct_values（读到的地方直接是常量），不生成；
// 改它的地方在检查时就算（comptime_assign）。类型、#fields 的项这些只在编译期有的值也能放
pub fn comptime_local(b: *Body, n: *ast.Node, v: *ast.VarDecl) ?*hir.Stmt {
    var t: ?*Type = if (v.ty) |tn| resolve_type(b.ctx(), tn) else null;
    var init: ?*hir.Expr = null;
    if (v.value) |value| {
        if (value.data == .undefined_lit) {
            if (t) |tv| {
                init = mk(b, tv, value.span, .undef);
            } else {
                rep(b, "S006", value.span, $"'undefined' needs a type: write 'comptime var x: T = undefined;'");
            }
        } else {
            const e = expr(b, value, t);
            init = e;
            if (t == null) {
                t = e.ty;
                if (e.ty.is_untyped()) {
                    rep(
                        b, "S006", value.span,
                        $"this literal has no type to land on; write it: 'comptime var {v.name}: usize = …'"
                    );
                    t = b.tt().error_t;
                }
            }
        }
    } else {
        rep(b, "S019", v.name_span, $"a comptime var needs an initial value (write '= undefined' to fill it in later)");
    }
    const ty = t ?? b.tt().error_t;
    const l = declare_var(b, v, ty);
    var c: ?*hir.Expr = null;
    if (init != null and !is_err(ty) and !is_err(init.ty))
        c = if (is_constant(init)) init else ct_eval(b, init, b.at(v.value.!.span), false);
    b.ct_values.put(b.al(), l, c ?? error_expr(b, n.span)); // 算不了：读到的地方不再连带报错
    if (l.is_mut) b.ct_vars.put(b.al(), l, b.runtime_depth);
    return st(b, n.span, .{ .block = new_block(b, n.span) });
}

// 改的是 comptime var（x = …、x += …、x.f = …、x[i] = …）：outer 是 lambda 外面的（在 lambda 里改是错）
const CtVar = struct { local: *hir.Local, outer: bool };

pub fn ct_var_of(b: *Body, lhs: *ast.Node) ?CtVar {
    var x = lhs;
    while (true) {
        switch (x.data) {
            .field => |f| x = f.base,
            .index => |ix| x = ix.base,
            .ident => |name| {
                if (b.find_local(name)) |l|
                    return if (b.ct_vars.contains(l) and b.ct_values.contains(l)) CtVar{ .local = l, .outer = false }
                        else null;
                var p = b.parent;
                while (p) |o| {
                    if (o.find_local(name)) |l|
                        return if (o.ct_vars.contains(l)) CtVar{ .local = l, .outer = true } else null;
                    p = o.parent;
                }
                return null;
            },
            else => return null,
        }
    }
}

// 改 comptime var：照常查这句（x 当普通的局部变量），和 x 现在的值一起交给解释器跑，结果记回去。
// 运行时的循环 / 分支 / lambda 里改是错：跑几次、走不走运行时才知道（反射循环、编译期就知道的 if 不算）
pub fn comptime_assign(b: *Body, n: *ast.Node, a: ast.Assign, cv: CtVar) ?*hir.Stmt {
    const l = cv.local;
    const empty = st(b, n.span, .{ .block = new_block(b, n.span) });
    if (cv.outer or b.runtime_depth > b.ct_vars.get(l).!) {
        if (b.x.c.w.opts.index != null) { // LSP：两边的名字照样认（没有实例的泛型里 for x in with { mask |= … } 的体是当运行时的试查的）
            shadow_expr(b, a.lhs);
            shadow_expr(b, a.rhs);
        }
        rep(
            b, "S028", n.span,
            $"'{l.name}' is a comptime var: it changes only where the code runs at compile time, not inside a runtime loop, branch or lambda (a loop runs while compiling when it's written 'for x in comptime xs'; or use an 'if' known at compile time, or a 'comptime {{ … }}' block)"
        );
        return empty;
    }
    const w = b.x.c.w;
    const old = b.ct_values.remove(l).!;
    const depth = b.ct_vars.remove(l).!;
    const errs = w.errors;
    b.ct_block_depth += 1; // 右边也是编译期跑的：s = s ++ f.name、s = $"{s}, {f.name}"
    const s = assign(b, n, a);
    b.ct_block_depth -= 1;
    b.ct_vars.put(b.al(), l, depth);
    var now: ?*hir.Expr = null;
    if (w.errors == errs and !is_err(old.ty)) {
        const pre = new_block(b, n.span);
        pre.stmts.push(b.al(), var_stmt(b, n.span, l, old));
        if (s != null) pre.stmts.push(b.al(), s);
        now = ct_eval(b, stmt_expr(b, l.ty, n.span, pre, local_ref(b, l, n.span)), b.at(n.span), false);
    }
    b.ct_values.put(b.al(), l, now ?? old);
    return empty;
}

const CtVal = struct { local: *hir.Local, value: *hir.Expr };

// comptime { … }（函数里）：块里的代码全在编译期跑（循环、分支在这里也是编译期跑），不生成代码。看得见的 comptime var
// 在块里是普通的变量：求值时先按现在的值声明，跑完把新值记回去；读运行时的局部变量是错（S028）；return / 外面的 break 不能跳出
pub fn comptime_block(b: *Body, blk_n: *ast.Node, at: ast.Span) *hir.Stmt {
    const w = b.x.c.w;
    const tt = b.tt();
    var vars = List(CtVal).init(b.al());
    defer vars.deinit();
    var it = b.ct_vars.iter();
    while (it.next()) |e| {
        const v = b.ct_values.get(e.key) ?? continue;
        if (b.find_local(e.key.name) == e.key) vars.push(.{ .local = e.key, .value = v });
    }
    for x in vars.items { b.ct_values.remove(x.local); }
    const floor = b.loop_floor; // 块里的 break / continue 只找块里的循环
    b.loop_floor = b.loops.items.len;
    b.ct_block_depth += 1;
    const errs = w.errors;
    const body = block(b, blk_n, blk_n.data.block.stmts);
    b.ct_block_depth -= 1;
    b.loop_floor = floor;
    var ok = w.errors == errs;
    for x in vars.items { ok = ok and !is_err(x.value.ty); }
    var r: ?*hir.Expr = null;
    if (ok) {
        const pre = new_block(b, at);
        var ts = List(*Type).init(b.al());
        var outs = List(*hir.Expr).init(b.al());
        for x in vars.items {
            pre.stmts.push(b.al(), var_stmt(b, at, x.local, x.value));
            ts.push(x.local.ty);
            outs.push(local_ref(b, x.local, at));
        }
        pre.stmts.push(b.al(), st(b, at, .{ .block = body }));
        const e = if (vars.items.len == 0) stmt_expr(b, tt.void_t, at, pre, mk(b, tt.void_t, at, .undef))
            else stmt_expr(
                b,
                tt.tuple(ts.items),
                at,
                pre,
                mk(b, tt.tuple(ts.items), at, .{ .struct_init = outs.to_owned_slice() })
            );
        r = ct_eval(b, e, b.at(at), false);
        ts.deinit();
    }
    for x, i in vars.items, [0..) {
        var v = x.value;
        if (r != null and r.data == .struct_init and i < r.data.struct_init.len) v = r.data.struct_init[i];
        b.ct_values.put(b.al(), x.local, v);
    }
    return st(b, at, .{ .block = new_block(b, at) });
}

// 顶层的 comptime { … }：一个编译期跑一次的函数（不生成；断言布局、查编译期算的表对不对用），模块的函数体都查完以后跑
// 实例套实例（泛型函数里又造了别的实例、调了泛型类型实例的方法）：造它的函数也是实例时一层层往外附注，直到用的人自己的代码；最多 8 层
pub fn note_made_chain(w: *World, first_diag: usize, func: *hir.Function) void {
    var f = func.made_in;
    var depth: u32 = 0;
    while (f) |g| : (depth += 1) {
        if (depth >= 8) break;
        // 泛型类型实例的方法：第一次调它的地方（它的 site 是类型实例造出来的地方）；泛型函数的实例：造它的地方
        const at = w.first_call.get(g) ?? (if (g.site.end > g.site.begin) g.site else break);
        w.note_since(first_diag, at, fmt.alloc_print(w.a, $"in '{g.display}', used here"));
        f = g.made_in;
    }
}

// comptime { … } 块：查一遍、在编译期跑一次。x 是它所在的地方（顶层的是模块；类型里的带着类型和泛型实例的绑定），
// site 是类型实例造出来的地方（块里报的错附注指过去：泛型的实参写错了，用的人要看那里）
pub fn run_comptime_block(x: Ctx, n: *ast.Node, symbol: []const u8, site: ?Span) void {
    const blk_n = n.data.comptime_expr;
    if (blk_n.data != .block) return;
    const c = x.c;
    const a = c.al();
    const tt = c.w.types;
    const decl = mem.create(a, ast.FnDecl);
    decl.* = .{ .name = "comptime block", .name_span = n.span, .body = blk_n };
    const func = mem.create(a, hir.Function);
    func.* = .{
        .decl,
        .display = "comptime block",
        .symbol,
        .unit = c.unit,
        .ty = tt.function(&.{}, tt.void_t),
        .comptime_only = true
    };
    c.w.functions.push(c.w.a, func);
    const errors = c.w.errors;
    const first_diag = c.w.diags.items.len;
    defer { if (site != null) {
        if (c.w.diags.items.len > first_diag)
            c.w.note_since(
                first_diag, site, fmt.alloc_print(a, $"in the instance '{types.type_name(a, x.owner.!)}' made here")
            );
    } }
    var b = Body{ .x, .func, .ct_block_depth = 1 };
    b.push_scope();
    const body = new_block(&b, blk_n.span);
    push_stmts(&b, body, blk_n.data.block.stmts);
    func.body = body;
    finish_body(&b, func, blk_n.span, errors);
    if (c.w.errors != errors) return;
    _ = ct_eval(&b, stmt_expr(&b, tt.void_t, n.span, body, mk(&b, tt.void_t, n.span, .undef)), c.at(n.span), false);
}

// 编译期就知道的值（syntax.md 第 16 节）：字面量、它们组成的结构体 / 数组 / 可选、错误、类型、函数的地址
pub fn is_constant(e: *const hir.Expr) bool {
    return constant_like(e, false);
}

/// 全局的初值放得下的：编译期常量，加上链接时才定的地址（同 C 的地址常量）——
/// &全局变量、它的字段、常量下标的元素，全局数组切出来的一段，#ptr_from_int(常量)。在函数里读这样的全局不折成它的值（is_constant 不认），照常从内存读
pub fn is_static_init(e: *const hir.Expr) bool {
    return constant_like(e, true);
}

fn constant_like(e: *const hir.Expr, addresses: bool) bool {
    return switch (e.data) {
        .int, .float, .rat, .float_bits, .bool_, .str, .undef, .type_value, .opt_none, .error_const, .fn_ref => true,
        .struct_init, .array_init => |xs| {
            for x in xs {
                if (!constant_like(x, addresses)) return false;
            }
            return true;
        },
        .union_init => |u| u.payload == null or constant_like(u.payload, addresses),
        .opt_wrap, .const_slice, .err_wrap_err => |x| constant_like(x, addresses),
        .err_wrap_ok => |v| v == null or constant_like(v, addresses), // var last: !i32 = 4;
        .addr_of => |x| hir.static_place(x) and (addresses or of_constant(x)),
        // 读一个放着地址的常量全局（const ops = [_]Op{ op, … }）：把它的初值再放一份
        .global => |g| addresses and !g.is_mut and g.init != null and constant_like(g.init, true),
        .intrinsic => |it| addresses
            and it.op == .ptr_from_int
            and it.args.len == 1
            and hir.const_int(it.args[0]) != null,
        .slice => |s| addresses // arr[1..]：两头是常量，底下的数组在全局里
            and s.base.ty.data == .array and hir.static_place(s.base)
            and hir.const_int(s.lo) != null and (s.hi == null or hir.const_int(s.hi) != null),
        .cast => |c| switch (c.kind) {
            .int_resize => c.value.data == .int,
            .array_ptr_to_slice => addresses and c.value.data in .{ .addr_of, .cast } and constant_like(c.value, true),
            .slice_ptr, .slice_to_const => addresses
                and c.value.data in .{ .addr_of, .cast, .slice, .intrinsic } and constant_like(c.value, true)
                or c.value.data == .str
                or c.value.data == .const_slice and constant_like(c.value, addresses), // "…" 当 [*:0]const u8：字面量的地址链接时就定了；常量数组的地址（编译期算出的 *const T）同理
            .ptr_cast, .const_cast => c.value.data == .cast
                and c.value.data.cast.kind == .slice_ptr
                and is_constant(c.value)
                or c.value.data == .addr_of and constant_like(c.value, addresses)
                or c.value.data == .fn_ref // f as *fn () void
                or addresses
                and (c.value.data == .addr_of or c.value.data == .intrinsic or c.value.data == .cast)
                and constant_like(c.value, true),
            else => false,
        },
        else => false,
    };
}

// 全局常量的（字段、元素的）：地址指着的东西编译期就知道、也不会变，在函数里照样当常量用
fn of_constant(place: *const hir.Expr) bool {
    return switch (place.data) {
        .global => |g| !g.is_mut and g.init != null and !g.checking,
        .field => |f| of_constant(f.base),
        .index => |x| of_constant(x.base),
        else => false,
    };
}

// 表达式里有没有读初值还查到一半的全局（它的初值绕回来读它自己的值；只取地址的不算）
fn reads_checking(e: *hir.Expr) bool {
    if (e.data == .addr_of and hir.static_place(e.data.addr_of)) return false;
    if (e.data is .global g) return g.checking;
    var found = false;
    hir.each_child(e, |c| => {
        found = found or reads_checking(c);
    });
    return found;
}

// 表达式里有没有调函数（全局变量的初值要编译期跑函数得写 comptime）
pub fn calls_function(e: *hir.Expr) bool {
    if (e.data == .call or e.data == .call_value or e.data == .iface_call) return true;
    var found = false;
    hir.each_child(e, |c| => {
        found = found or calls_function(c);
    });
    return found;
}

// 读到的常量全局变量换成它的值（字段的默认值写常量的名字：state: u32 = unlocked）
pub fn ct_known(e: *hir.Expr) *hir.Expr {
    if (e.data is .global g) {
        if (!g.is_mut) {
            if (g.init) |init| {
                if (is_constant(init)) return init;
            }
        }
    }
    return e;
}

// 编译期求值（selfhost/front/sema/eval.bsl）：检查器帮的忙——调到的函数先查体、
// 外层的 const 局部变量的初值；quiet 时算不了不报（不写 comptime 也在编译期算的：全局常量的初值、数组的长度）
pub fn ct_eval(b: *Body, e: *hir.Expr, at: Span, quiet: bool) ?*hir.Expr {
    const w = b.x.c.w;
    const hooks = eval.Hooks{
        .ensure_body = |f| => ensure_body(w, f),
        .const_local = |l| => const_init(b, l),
    };
    return eval.run(w, hooks, e, at, quiet);
}

// 编译期调到的函数：还没查函数体的先查（在它所在的模块里；正在查的不再查）
pub fn ensure_body(w: *World, f: *hir.Function) bool {
    // 从“只要类型对象”的地方（?*const Patch(…)）绕进来查的函数体：里面要的类型照常解析全，不然类型函数里的 #fields 是空的
    const shallow = w.shallow_args;
    w.shallow_args = 0;
    defer w.shallow_args = shallow;
    if (f.body != null) return true;
    if (f.decl.body == null or f.is_extern or f.checking or f.ty == null) return false;
    check_body(&w.mods[f.unit], f);
    return f.body != null;
}

pub fn const_init(b: *Body, l: *hir.Local) ?*hir.Expr {
    var at: ?*Body = b;
    while (at) |x| : (at = x.parent) {
        if (x.const_inits.get(l)) |e| return e;
        if (x.ct_values.get(l)) |e| return e;
    }
    return null;
}

// 函数体里写的类型（n 是它的 struct { … }）能用的绑定：实例的绑定，加上里面提到的、编译期就知道的局部常量和局部类型
pub fn with_consts(b: *Body, n: *ast.Node) Ctx {
    var x = b.ctx();
    const text = x.c.src().text[n.span.begin..n.span.end];
    var env: ?*hir.Env = null;
    for s in b.names.items {
        if (!text.contains(s.name)) continue; // 源码里没提到的不抄
        const e = const_init(b, s.local);
        const whole = if (e) |k| (if (is_constant(k) and has_key(k)) hir.Value{ .expr = k } else null) else null; // 一串结构体也行
        const v = (if (e) |k| plain_value(k) else null) ?? whole ?? {
            if (b.func) |f| x.c.left_out.push(x.al(), .{
                .name = s.name, .inside = b.at(n.span), .owner = f.decl.name,
                .broken = is_err(s.local.ty) or (if (e) |k| broken_init(k) else false) or b.x.c.w.guessing // 参数是猜的那一遍：本来就算不出
            });
            s.local.used = true;
            continue;
        };
        if (env == null) env = own_env(b.al(), x.env);
        env.put(b.al(), s.name, v);
        s.local.used = true;
    }
    if (env != null) x.env = env;
    return x;
}

/// 一个常量的初值是报过错的（const Mask = #Int(.unsigned, 算错了);）：用到它的地方不再说别的
pub fn broken_init(e: *const hir.Expr) bool {
    return is_err(e.ty) or (e.data is .type_value t and is_err(t));
}

/// 函数体里写的 struct 提到了、可是抄不进去的局部变量（跑到才知道的）：里面说“不认识这个名字”时说清楚
pub const LeftOut = struct { name: []const u8, inside: Span, owner: []const u8, broken: bool };

/// at 处的 name 是这样的一个：报了（它自己的初值就错了、报过的不再说）给 true
pub fn said_left_out(c: *Checker, at: Span, name: []const u8) bool {
    for l in c.left_out.items {
        if (l.name != name or l.inside.unit != at.unit or at.begin < l.inside.begin or at.end > l.inside.end) continue;
        if (!l.broken) c.err("S001", at, fmt.alloc_print(
            c.al(),
            $"'{name}' belongs to '{l.owner}' and is known only once that has run: a struct written in there can use what's known before, like a 'const' given by a 'comptime fn' or by another type function (the loops go in those)"
        ));
        return true;
    }
    return false;
}

// 正在查的是类型函数（返回 type 的函数：整个在编译期跑）
pub fn in_type_fn(b: *const Body) bool {
    const f = b.func ?? return false;
    const t = f.ty ?? return false;
    return t.data.function.ret.data == .meta;
}

/// 正在查的这段代码只在编译期跑：comptime { … }、类型函数、签名里有只在编译期有的类型的函数（返回 type、#StructField……）。
/// 这里文字能随便拼、comptime var 就是普通的变量、#compile_error 跑到才报
pub fn at_compile_time(b: *const Body) bool {
    if (b.ct_block_depth != 0) return true;
    return if (b.func) |f| hir.compile_time_sig(f) else false;
}

// 当类型用的值（类型函数的结果、编译期就知道条件的 if 选的类型）：要检查时就知道
pub fn type_of_value(b: *Body, e: *hir.Expr, at: ast.Span) *Type {
    const k = ct_value(b, e);
    if (is_err(k.ty)) return b.tt().error_t;
    if (k.data == .type_value) return k.data.type_value;
    if (k.ty.data == .meta) {
        rep(
            b, "S019", at,
            $"this type must be known while checking (a 'type' variable of a type function can't be used as a type)"
        );
    } else {
        rep(b, "S018", at, $"a type was expected here, found a value of type {tname(b, k.ty)}");
    }
    return b.tt().error_t;
}

// 函数体以外写的、要查成值才知道的类型（const Owner = OwnerT();、const Slot = if (builtin.profile) On else Off;）
pub fn type_outside(x: Ctx, n: *ast.Node) *Type {
    var b = Body{ .x };
    const e = check(&b, n, null);
    return type_of_value(&b, e, n.span);
}

// 不写 comptime 也在编译期算的（全局常量的初值、数组的长度、默认值）：常量和它们不调函数算出来的折成常量；算不了给 null，不报错
pub fn fold(b: *Body, e: *hir.Expr, at: ast.Span) ?*hir.Expr {
    if (is_constant(e)) return e;
    if (is_err(e.ty) or calls_function(e)) return null;
    return ct_eval(b, e, b.at(at), true);
}

// 编译期就知道的值折成常量（常量、初值是常量的 const 局部变量、常量的全局、它们不调函数算出来的）；不知道的原样返回，不报错
pub fn ct_value(b: *Body, e: *hir.Expr) *hir.Expr {
    if (is_constant(e) or !ct_leaves(b, e)) return e;
    return ct_eval(b, e, e.span, true) ?? e;
}

// '++' 的一边：编译期就知道的切片切出来的一截也算出来（拼出来的是新的常量；别处不折它——切出来的要指着原来那份）
pub fn ct_joined(b: *Body, e: *hir.Expr) *hir.Expr {
    const s = if (e.data is .slice x) x else return ct_value(b, e);
    if (!ct_leaves(b, s.base) or !ct_leaves(b, s.lo)) return e;
    if (s.hi) |hi| if (!ct_leaves(b, hi)) return e;
    return ct_eval(b, e, e.span, true) ?? e;
}

pub fn ct_leaves(b: *Body, e: *hir.Expr) bool {
    switch (e.data) {
        .local => |l| return const_init(b, l) != null,
        .global => |g| return !g.is_mut and g.init != null and is_constant(g.init),
        .binary => |x| return ct_leaves(b, x.lhs) and ct_leaves(b, x.rhs),
        .compare => |x| return ct_leaves(b, x.lhs) and ct_leaves(b, x.rhs),
        .logical => |x| return ct_leaves(b, x.lhs) and ct_leaves(b, x.rhs),
        .unary => |x| return ct_leaves(b, x.operand),
        .cast => |x| return ct_leaves(b, x.value),
        .field => |x| return ct_leaves(b, x.base),
        .index => |x| return ct_leaves(b, x.base) and ct_leaves(b, x.index),
        .len, .opt_wrap => |x| return ct_leaves(b, x),
        .size_of => return true, // #size_of / #align_of：照生成时的布局算
        .struct_init, .array_init => |xs| { // .{ .x = -1e30, … }：字段都算得出就整个折掉
            for x in xs {
                if (!ct_leaves(b, x)) return false;
            }
            return true;
        },
        else => return is_constant(e),
    }
}

// 编译期就知道走不到、没有查的代码（if (builtin.os == .windows) 的另一支）：里面出现的名字对应的局部变量、本模块的声明记成用过
// （不然只在那支里用的参数、import 会报 S103 / S102）
// LSP（索引、补全开着）：不查的那支（别的平台的代码）也试着查一遍，只为它里面的名字的着色、跳转、悬停、补全。
// 报的错、要生成和要查体的函数、登记的局部变量都去掉；按运行时的分支查（里面改不了 comptime var，
// 不然会改掉真走的代码看到的值）
pub fn shadow_check(b: *Body, n: *ast.Node) void {
    shadow(b, n, true, &.{}, &.{});
}

pub fn shadow_expr(b: *Body, n: *ast.Node) void {
    shadow(b, n, false, &.{}, &.{});
}

// 反射循环 一遍都不转时的体：捕获登记成类型是错误的局部变量
pub fn shadow_loop(b: *Body, n: *ast.Node, caps: []ast.Capture) void {
    shadow(b, n, true, caps, &.{});
}

// 捕获的类型知道的（编译期展开一遍都不转的 for f in #fields(T)：f 是 #StructField）：照它声明，体里 f.name 这些照样登记
pub fn shadow_loop_typed(b: *Body, n: *ast.Node, caps: []ast.Capture, cap_types: []const ?*Type) void {
    shadow(b, n, true, caps, cap_types);
}

// 剪掉的分支当值试查，带着它该有的类型（const regs: Regs = if (编译期假) .{ .walk = .above } else …：字段名能登记）
pub fn shadow_typed(b: *Body, n: *ast.Node, expected: ?*Type) void {
    shadow_as(b, n, false, &.{}, &.{}, expected);
}

// cap_types：捕获的类型（下标对上 caps；没给的、null 的是错误类型）
pub fn shadow(b: *Body, n: *ast.Node, is_stmt: bool, caps: []ast.Capture, cap_types: []const ?*Type) void {
    shadow_as(b, n, is_stmt, caps, cap_types, null);
}

// expected：当值试查时期望的类型
fn shadow_as(
    b: *Body, n: *ast.Node, is_stmt: bool, caps: []ast.Capture, cap_types: []const ?*Type, expected: ?*Type
) void {
    const w = b.x.c.w;
    if (b.func) |f| f.pruned = true;
    if (w.opts.index == null and w.opts.probe == null and !w.opts.unused_generics) return;
    // 依赖包里的不管（同 instantiate_unused）：看它的文件时以那个文件当入口另查一份。std 的泛型每个实例都把剪掉的分支重查一遍很费
    if (b.x.c.src().lazy) return;
    // 这里记的索引是“试查的”（CodeIndex.trial）：泛型的另一个实例、编译期循环的另一转里这段可能真走到，那一次查出来的才对
    //（for f in #fields(T) { if (…f.type…) { const Item = ItemOf(f.type); … } }：头一个字段不走这支时 Item 试查出来是个变量，
    // 先登记了的话，后面真走到那一转的“是个类型”就记不上）
    const ix = w.opts.index;
    const was_trial = if (ix) |i| i.trial else false;
    if (ix) |i| i.trial = true;
    var trial = Trial.begin(w);
    const ct_mark = b.ct_error_mark; // 里面记的位置在去掉的诊断里：照原样恢复
    const locals = b.locals.items.len;
    w.shadowing += 1;
    defer {
        w.shadowing -= 1;
        b.ct_error_mark = ct_mark;
        b.locals.items = b.locals.items[0..locals];
        if (ix) |i| i.trial = was_trial;
    }
    b.runtime_depth += 1;
    b.push_scope();
    for *cap, k in caps, [0..) { // 捕获（for 的、catch |e| 的）先声明好
        const t: *Type = if (k < cap_types.len) cap_types[k] ?? b.tt().error_t else b.tt().error_t;
        if (!cap.destructure and cap.name != "_") _ = declare_local(b, cap.name, cap.span, t, false);
    }
    if (is_stmt) {
        const w0 = new_while(b); // 体里的 break / continue 有地方去
        w0.once = true;
        if (caps.len != 0) b.loops.push(b.al(), .{ .label = "", .w = w0, .iter = w0 });
        _ = branch(b, n);
        if (caps.len != 0) _ = b.loops.pop();
    } else {
        _ = check(b, n, expected);
    }
    b.pop_scope();
    guesses.keep_names(w, trial.mark.diags); // 走不到的那支里不认识的名字：换个平台才编到，照样是错
    trial.end(b.at(n.span));
    b.runtime_depth -= 1;
}

// 试查一段：报的错、写在里面的函数（lambda、局部类型的方法）查完都丢掉
const Trial = struct {
    w: *World,
    mark: World.Mark,
    functions: usize,
    queued: []usize, // 每个模块排着几个体

    fn begin(w: *World) Trial {
        const queued = mem.alloc(w.a, usize, w.mods.len);
        for *n, *m in queued, w.mods { n.* = m.bodies.items.len; }
        return .{ .w, .mark = w.mark(), .functions = w.functions.items.len, .queued };
    }

    // at：那一段在哪
    fn end(self: *Trial, at: Span) void {
        const w = self.w;
        w.rewind(self.mark);
        drop_trial(&w.functions, self.functions, at, false);
        for *m, i in w.mods, [0..) { drop_trial(&m.bodies, #max(self.queued[i], m.next_body), at, true); }
        mem.free(w.a, self.queued);
    }
};

// from 往后（到这个函数结束，至多几千个字）有没有拿 name 当下标：xs[name]、xs[name + 1]、xs[0..name]。只看字面，给提示用
pub fn used_as_index(b: *Body, name: []const u8, from: u32) bool {
    if (name.len == 0) return false; // var = 0：名字还没写，找空的字永远在原地
    const text = b.x.c.src().text;
    const end = #min(
        if (b.func) |f| (if (f.decl.body) |x| x.span.end as usize else text.len) else text.len,
        #min(from as usize + 6000, text.len)
    );
    var at = from as usize;
    while (text[at..end].index_of(name)) |i| {
        const lo = at + i;
        const hi = lo + name.len;
        at = hi;
        if (hi >= end or lo == 0) break;
        const open = text[lo - 1] == '[' or (lo >= 2 and text[lo - 2] == '.' and text[lo - 1] == '.');
        if (open and (text[hi] == ']' or text[hi] == ' ' or text[hi] == '.')) return true;
    }
    return false;
}

// from 往后 name 只是数数：加减字面量、和字面量比、写进文字里——写成 i32 不会和谁对不上。只看字面
pub fn only_counts(b: *Body, name: []const u8, from: u32) bool {
    if (name.len == 0) return false;
    const text = b.x.c.src().text;
    const f = b.func ?? return false;
    const end = (f.decl.body ?? return false).span.end as usize;
    var at = from as usize;
    while (at < end) {
        const lo = at + (text[at..end].index_of(name) ?? break);
        const hi = lo + name.len;
        at = hi;
        if (hi >= end or ascii.is_ident(text[lo - 1]) or ascii.is_ident(text[hi])) continue;
        if (text[lo - 1] == '.') continue; // 别的东西的同名字段
        const rest = text[hi..end].trim_start();
        const before = text[from as usize .. lo].trim_end();
        if (before.ends_with("{") and (rest.starts_with("}") or rest.starts_with(":"))) continue; // $"{n}"
        var tail: []const u8 = "";
        for op in [_][]const u8{ "+= ", "-= ", "== ", "!= ", "<= ", ">= ", "< ", "> ", "% ", "= " } {
            if (tail.len == 0) tail = rest.strip_prefix(op) ?? "";
        }
        if (tail.len == 0 or !ascii.is_digit(tail[0])) return false;
    }
    return true;
}

/// 拿 func 的一份影子、换上 decl（测试块是 test_block）的体试查一遍（补全放了探针的那份，glimpse.bsl）：func 不变
pub fn trial_body(c: *Checker, func: *const hir.Function, decl: *ast.FnDecl, test_block: ?*ast.TestDecl) void {
    const w = c.w;
    const f = mem.create(c.al(), hir.Function);
    f.* = func.*;
    f.decl = decl;
    f.body = null;
    f.uses = .{};
    f.test_decl = test_block;
    f.params = mem.alloc(c.al(), *hir.Local, func.params.len);
    for *to, p in f.params, func.params {
        to.* = mem.create(c.al(), hir.Local);
        to.*.* = p.as_param();
    }
    const at = if (test_block) |t| c.at((if (t.table) |tb| tb.span else t.body.!.span)) else c.at(decl.body.!.span);
    const switches = w.error_switches.items.len;
    const guessing = w.guessing;
    w.guessing = func.guessed;
    var trial = Trial.begin(w);
    if (test_block) |t| check_test(c, f, t) else check_body(c, f);
    trial.end(at);
    w.guessing = guessing;
    w.error_switches.items = w.error_switches.items[0..switches];
}

// 试查完 trial 那一段：里面写的函数（lambda、局部类型的方法）从 from 以后去掉。别处的留着——正经的声明恰好在试查里第一次解析到，
// 丢了以后再也不会查（没有着色、也不报错，还跟打开文件的先后有关）。泛型的实例也记在缓存里、之后真用到时拿到的是同一个：
// 排着的体（queue）先不查，标成等用到了再查（reach.bsl）
fn drop_trial(list: *RawList(*hir.Function), from: usize, trial: Span, queue: bool) void {
    var kept = #min(from, list.items.len);
    for f in list.items[kept..] {
        const at = f.decl.name_span;
        if (f.unit == trial.unit and at.begin >= trial.begin and at.end <= trial.end) continue;
        if (queue and (f.env != null or f.self_t != null)) {
            f.body_pending = true;
            continue;
        }
        list.items[kept] = f;
        kept += 1;
    }
    list.items = list.items[0..kept];
}

/// 悄悄看一眼 n 这个值是什么类型（报错的说法用）：不留诊断；查不出来、写法不简单的（里面有调用、lambda）是 null
pub fn glimpse_type(b: *Body, n: *ast.Node) ?*Type {
    var x = n;
    while (true) x = switch (x.data) {
        .field => |f| f.base,
        .index => |i| i.base,
        .slice => |s| s.base,
        .unary => |u| if (u.op == .amp) u.operand else return null,
        .ident, .string_lit => break,
        else => return null,
    };
    const ty = trial_type(b, n);
    return if (is_err(ty)) null else ty;
}

/// 悄悄查一遍 n 当值用行不行：不留诊断，也不留它排上的函数体
pub fn checks_clean(b: *Body, n: *ast.Node) bool {
    return !is_err(trial_type(b, n));
}

/// 悄悄查一遍 n，什么写法都行（调用也查）：给它的类型，查不过去是错误类型
pub fn trial_type(b: *Body, n: *ast.Node) *Type {
    var trial = Trial.begin(b.x.c.w);
    const ty = expr(b, n, null).ty;
    trial.end(b.at(n.span));
    return ty;
}

// 前面出了错、这一段表达式不查了：里面用到的变量照样算用过（不连带报“没用过”）；LSP 时照样试查一遍（里面的名字着色、能跳）
pub fn skip_expr(b: *Body, n: *ast.Node) void {
    const missing = mark_used_in(b, n);
    const o = &b.x.c.w.opts;
    if (o.index != null or o.probe != null) shadow_expr(b, n);
    if (missing and o.probe == null) missing_names(b, n);
}

// 前面出了错、不查的这一段里，哪儿都没有的名字照样报（a + b 两个都没有：一次说全，不是改好一个再看见下一个）。
// 别的错（类型对不上……）可能是前面那个连带的，不报（2027-01-01）
fn missing_names(b: *Body, n: *ast.Node) void {
    const w = b.x.c.w;
    var trial = Trial.begin(w);
    _ = expr(b, n, null);
    var kept: RawList(Span) = .{};
    defer kept.deinit(w.a);
    for *d, i in w.diags.items, [0..) {
        if (i < trial.mark.diags or d.firm or d.code != "S001") continue;
        if (w.diags.items[0..i].any(|x| => x.code == "S001" and x.span == d.span)) continue; // 查实参时报过了
        d.firm = true; // 退回去时留着
        kept.push(w.a, d.span);
    }
    const from = trial.mark.diags;
    trial.end(b.at(n.span));
    for *d in w.diags.items[from..] { if (kept.items.any(|x| => x == d.span)) d.firm = false; } // 外面还套着试查的话随它退
}

// 给 true：有个名字不是局部的、也不是这个模块看得见的（lambda 的参数、捕获的名字也算在里面，只是粗看）
@discardable
pub fn mark_used_in(b: *Body, n: *ast.Node) bool {
    // 依赖包里不报“没用过”，不用走：泛型的每个实例都来一遍，里面编译期走不到的分支（JSON 按类型分的四十来支）各走一棵树
    if (b.x.c.external()) return false;
    var missing = false;
    // 两张表留在 World 上反复用：编译期走不到的分支多的代码里这里叫得很密，原来每次向系统要三张表、用完还掉，
    // 采样里占百分之二。先后的次序无所谓（只是标记）
    const w = b.x.c.w;
    const stack = &w.walk_stack;
    const kids = &w.walk_kids;
    stack.clear();
    stack.push(w.a, n);
    while (stack.pop()) |x| {
        if (x.data == .ident) {
            if (b.find_local(x.data.ident)) |l| {
                l.used = true;
            } else if (hide_symbol(b.x.c, x.data.ident)) |s| {
                s.used = true;
            } else missing = true;
        } else if (x.data is .enum_lit name) { // .{ .env }：同名的简写
            if (b.find_local(name)) |l| l.used = true;
        }
        kids.clear();
        ast.children(w.a, x, kids);
        stack.append_slice(w.a, kids.items);
    }
    return missing;
}

// 函数体以外的一段表达式（初值、默认值、长度……）：在 x 里查、落到 want 上；常量算出来的（n / 8、const m = n * 2）折成常量
pub fn check_outside(x: Ctx, n: *ast.Node, want: ?*Type) *hir.Expr {
    var b = Body{ .x };
    const e = expr(&b, n, want);
    return fold(&b, e, n.span) ?? e;
}

// 编译期的整数（数组的长度、枚举成员的值……）：算不了的是 null；failed 是报过错（不再连着报）
pub const ConstInt = struct { v: ?i512, failed: bool };

// 函数体里的编译期整数（类型里的长度）：局部常量也认（const n = 4; var buf: [n]u8）
pub fn const_int_in(b: *Body, n: *ast.Node, want: ?*Type) ConstInt {
    var e = expr(b, n, want);
    if (fold(b, e, n.span)) |f| e = f;
    var v = const_int(e);
    // 调了函数的（[pk_count(E)]#StructField、[holes(p) + 1]Part）：交给编译期的解释器算（同 Zig：数组长度本来就在编译期算，不用再写 comptime）
    if (v == null and !is_err(e.ty) and calls_function(e)) {
        if (ct_eval(b, e, b.at(n.span), true)) |k| v = const_int(k);
    }
    return .{ .v = v, .failed = is_err(e.ty) };
}

pub fn const_int_of(x: Ctx, n: *ast.Node, want: ?*Type) ConstInt {
    var b = Body{ .x };
    return const_int_in(&b, n, want);
}

// 全局变量的初值：有错的报，没定类型的常量（const page = 4096;）不生成变量；
// 别的常量算出来的（const m = n * 2）编译期直接算（check_outside 里折好了）
// 顶层的视图（const post_card = query.view(App, Post, |p| => .{ … })）：值不用算（视图只带着类型，是个空的结构体），
// 类型要照查询查出来——而查询翻出来的代码里有 lambda，得在函数里。放进一个不生成的函数里查：查到的类型给这个常量
fn view_global(x: Ctx, g: *hir.Global, v: *ast.VarDecl, val: *ast.Node) bool {
    if (val.data != .call or val.data.call.args.len == 0 or val.data.call.args[^1].data != .lambda) return false;
    const c = x.c;
    var probe = Body{ .x };
    if (!is_view_fn(&probe, val.data.call.callee)) return false;
    const decl = mem.create(c.al(), ast.FnDecl);
    decl.* = .{ .name = v.name, .name_span = v.name_span };
    const func = mem.create(c.al(), hir.Function);
    func.* = .{ .decl, .display = v.name, .symbol = fmt.alloc_print(c.al(), $"{g.symbol}.view"), .unit = c.unit };
    var b = Body{ .x, .func };
    b.push_scope();
    const e = expr(&b, val, null);
    g.ty = e.ty;
    if (!is_err(e.ty)) g.init = mk(&b, e.ty, val.span, .{ .struct_init = &.{} });
    return true;
}

pub fn global_init(x: Ctx, g: *hir.Global, v: *ast.VarDecl, val: *ast.Node, t0: ?*Type) void {
    if (t0 == null and v.is_const and view_global(x, g, v, val)) return;
    g.checking = true;
    defer g.checking = false;
    var e = check_outside(x, val, t0);
    var t = t0;
    const c = x.c;
    if (t == null) {
        var et = e.ty;
        if (et.is_untyped() and v.is_const and (e.data == .int or e.data == .rat)) {
            g.ty = et; // const page = 4096;：读到的地方直接是它的值
            g.init = e;
            return;
        }
        if (et.is_untyped()) {
            const kind = if (et.data == .untyped_float) "f64" else "i32";
            c.err("S006", c.at(val.span), if (v.is_const) fmt.alloc_print(
                c.al(),
                $"this constant isn't known when compiling, so it needs a type: 'const {v.name}: {kind} = …'"
            ) else fmt.alloc_print(
                c.al(), $"this literal has no type to land on; write it: 'var {v.name}: {kind} = …'"
            ));
            et = c.w.types.error_t;
        }
        t = et;
    }
    e = ct_known(e);
    if (!is_static_init(e) and !is_err(e.ty)) {
        var b = Body{ .x };
        e = folded_parts(&b, e, c.at(val.span));
    }
    if (!is_static_init(e) and !is_err(e.ty)) {
        if (reads_checking(e)) {
            c.err("S015", c.at(v.name_span), "this declaration depends on itself");
            t = c.w.types.error_t; // 绕着的另一头读到它不再报一遍
        } else if (calls_function(e)) {
            c.err(
                "S019", c.at(val.span),
                "a global's initial value is computed when compiling: to run a function then, write 'comptime f(…)'"
            );
            run_when_compiling(c, val, false); // 也可能是想在程序跑起来以后再算：猜的
        } else {
            c.err("S019", c.at(val.span), "a global's initial value must be a compile-time constant");
        }
    }
    g.ty = t;
    g.init = e;
}

// 一张表里有的字段是链接时才定的地址、有的要在编译期算（.size = #trunc(i32, #size_of(File)), .open = open）：整个算不了，一项项来
fn folded_parts(b: *Body, e: *hir.Expr, at: Span) *hir.Expr {
    if (is_static_init(e)) return e;
    switch (e.data) {
        .struct_init, .array_init => |xs| {
            const each = mem.alloc(b.al(), *hir.Expr, xs.len);
            for *to, x in each, xs { to.* = folded_parts(b, x, at); }
            return mk_at(
                b,
                e.ty,
                e.span,
                if (e.data == .struct_init) .{ .struct_init = each } else .{ .array_init = each }
            );
        },
        .opt_wrap => |x| return mk_at(b, e.ty, e.span, .{ .opt_wrap = folded_parts(b, x, at) }),
        .union_init => |u| {
            const payload = folded_parts(b, u.payload ?? return e, at);
            return mk_at(b, e.ty, e.span, .{ .union_init = .{ .variant = u.variant, .payload } });
        },
        else => return if (calls_function(e)) e else ct_eval(b, e, at, true) ?? e, // 要调函数的得写 comptime，看得出来
    }
}

// 上面那条的改法：整个值前面加上 comptime（猜的：调的函数不一定能在编译期跑）
fn run_when_compiling(c: *Checker, val: *const ast.Node, sure: bool) void {
    const at = c.at(val.span);
    const where = Span{ .unit = at.unit, .begin = at.begin, .end = at.begin };
    if (sure) c.fix("write 'comptime' in front", where, "comptime ")
    else c.guess("write 'comptime' in front", where, "comptime ");
}

// 字段的默认值：编译期常量（写常量的名字、常量算出来的也行：折成它的值）
pub fn field_default(x: Ctx, f: *types.StructField, val: *ast.Node) void {
    const e = ct_known(check_outside(x, val, f.ty));
    if (is_err(e.ty)) return;
    if (!is_constant(e)) {
        if (calls_function(e)) {
            var b = Body{ .x };
            if (ct_eval(&b, e, x.c.at(val.span), true) != null) { // done: Atomic(u32) = .init(0)
                x.c.err(
                    "S019", x.c.at(val.span),
                    "a field's default value is computed when compiling: to run a function then, write 'comptime f(…)'"
                );
                run_when_compiling(x.c, val, true);
            } else x.c.err( // started: Instant = Instant.now()
                "S019", x.c.at(val.span),
                "a field's default value is computed when compiling, and this can only run in the program: give it where the value is made"
            );
        } else {
            x.c.err("S019", x.c.at(val.span), "a field's default value must be a compile-time constant");
        }
        return;
    }
    f.default = e;
}

// 参数的默认值：在调用处补上，要是编译期常量（自己报过错的不再报）；#src() 这类每次调用不一样的给 null（在调用处补）
pub fn param_default(x: Ctx, t: ?*Type, val: *ast.Node) ?*hir.Expr {
    if (val.data == .builtin_call) return null;
    const before = x.c.w.errors;
    const e = ct_known(check_outside(x, val, t));
    if (x.c.w.errors == before and !is_err(e.ty) and !is_constant(e)) {
        var b = Body{ .x };
        const runs = calls_function(e) and ct_eval(&b, e, x.c.at(val.span), true) != null; // comptime less: … = natural(K)
        x.c.err(
            "S024", x.c.at(val.span),
            if (runs) "a default value is computed when compiling and filled in at each call: to run a function then, write 'comptime f(…)'"
            else "a default value must be a compile-time constant (it's filled in at each call)"
        );
        if (runs) run_when_compiling(x.c, val, true);
    }
    return e;
}
