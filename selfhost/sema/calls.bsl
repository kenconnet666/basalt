//*
调用（同 C++ 的 check/exprs.cpp 的调用、generics.cpp、lambdas.cpp）：直接调和方法、默认值，泛型函数的实例，
lambda、函数当值、调一个值，贴进来的 inline fn 和尾随块。
*//

import std.core.mem;
import std.core.fmt;
import std.core.collections.{List};
import ..syntax.ast;
import .hir;
import .types;

// ---------------------------------------------------------------- 调用：函数、方法（经值的自动取地址）、参数的默认值

pub fn call(b: *Body, n: *ast.Node, c: ast.Call) *hir.Expr {
    switch (c.callee.data) {
        .ident => |name| {
            if (b.paste) |pf| { // inline fn 的体里调了交过来的块
                if (b.find_local(name) == null) {
                    if (find_pasted(pf, name)) |pb| return paste_body(b, n, pf, pb, c.args);
                }
            }
            if (bound(b.x, name) != null) return todo(b, n.span);
            if (b.find_local(name) != null or has_outer(b, name)) return call_value(b, n, check(b, c.callee, null), c.args); // 调一个值：Fn / *fn
            // 类型里不带 self 的函数先找（类型自己的名字，里层盖住外层）：Math(T) 里的 dot 调的是这个实例的，不是模块里同名的；
            // 带 self 的方法照旧排在模块后面（方法里直接写 close(fd) 是模块里的 C 函数，不是同名的方法 self.close(f)）
            if (type_fn_call(b, n, c, name, false)) |e| return e;
            const s = lookup(b.x.c, name, b.at(c.callee.span)) orelse {
                if (type_fn_call(b, n, c, name, true)) |e| return e; // 类型里带 self 的方法：在它的方法里直接写名字（参数全写）
                if (b.tt().builtin(name) != null) return todo(b, n.span); // 内建的类型转换这些
                rep(b, "S001", c.callee.span, $"unknown function '{name}'");
                return error_expr(b, n.span);
            };
            if (s.kind == .global) {
                resolve(b.x.c, s);
                return call_value(b, n, check(b, c.callee, null), c.args); // 全局的 *fn / Fn（分派表这类）：调它的值
            }
            if (s.kind == .type) {
                rep(b, "S011", c.callee.span, $"'{name}' is a type; initialize it with '{name}{{ … }}'");
                return error_expr(b, n.span);
            }
            if (s.kind != .fn_) return todo(b, n.span);
            resolve(b.x.c, s);
            if (s.generic) return generic_call(b, n, s.decl.?.data.fn_decl, s.owner, null, c.args, null);
            const func = s.func orelse return error_expr(b, n.span);
            return call_direct(b, n, func, null, c);
        },
        .field => |f| {
            if (module_named(b.x, f.base)) |m| { // geo.area(…)
                const s = module_member(b.x, m, f.base, f.name, f.name_span, false) orelse return error_expr(b, n.span);
                if (s.kind != .fn_) return todo(b, n.span);
                if (s.generic) return generic_call(b, n, s.decl.?.data.fn_decl, s.owner, null, c.args, null);
                const func = s.func orelse return error_expr(b, n.span);
                return call_direct(b, n, func, null, c);
            }
            if (as_type_name(b.x, f.base)) |t| { // Vec2.len(…)：类型上的函数，self 也要自己传
                if (t.named() == null) return todo(b, n.span);
                if (t.named().?.generic_fns.get(f.name)) |gf| return generic_call(b, n, gf, t.named().?.unit, t, c.args, null);
                const func = method_of(b.x.c.w, t, f.name) orelse return todo(b, n.span);
                return call_direct(b, n, func, null, c);
            }
            const base = check(b, f.base, null);
            if (is_err(base.ty)) return base;
            if (base.ty.data == .interface_) return iface_method_call(b, n, base.ty, base, f, c.args); // 经函数表调
            if (base.ty.data == .pointer and !base.ty.data.pointer.many and base.ty.data.pointer.elem.data == .interface_) {
                const iv = base.ty.data.pointer.elem;
                return iface_method_call(b, n, iv, mk_at(b, iv, base.span, .{ .deref = base }), f, c.args);
            }
            var t = base.ty;
            if (t.data == .pointer and !t.data.pointer.many) t = t.data.pointer.elem;
            const nd = t.named() orelse return todo(b, n.span); // 内建类型上的方法（s.trim()）、Fn 的字段
            if (nd.generic_fns.get(f.name)) |gf| { // 泛型的方法：x 是 self（自动取地址同普通方法）
                const no_self = gf.params.len == 0 or gf.params[0].is_comptime or is_type_kw(gf.params[0].ty) or has_infer(gf.params[0].ty);
                if (no_self) {
                    rep(b, "S012", c.callee.span, $"'{nd.display}.{f.name}' has no self parameter; call it as '{nd.display}.{f.name}(…)'");
                    return error_expr(b, n.span);
                }
                const self_t = resolve_type(Ctx.in_type(b.x.c.w, t), gf.params[0].ty);
                const self_arg = self_value(b, base, self_t, t, f.name_span) orelse return error_expr(b, n.span);
                return generic_call(b, n, gf, nd.unit, t, c.args, self_arg);
            }
            const func = method_of(b.x.c.w, t, f.name) orelse {
                if (t.data == .struct_ and t.data.struct_.field_index(f.name) != null) return call_value(b, n, field(b, c.callee, f, null), c.args); // 字段是 Fn / *fn
                return todo(b, n.span);
            };
            const sig = func.ty orelse return error_expr(b, n.span);
            if (sig.data.function.params.len == 0) return todo(b, n.span);
            if (f.name == "deinit" or func.releases) { // x.deinit()（常在 defer 里）、@releases 的方法（t.join()）：S106 不管它了
                if (base.data == .local) base.data.local.released = true;
            }
            const self_arg = self_value(b, base, sig.data.function.params[0], t, f.name_span) orelse return error_expr(b, n.span);
            return call_direct(b, n, func, self_arg, c);
        },
        else => return todo(b, n.span),
    }
}

// 类型里按名字调的函数（从正在查的类型往外一层层找）：with_self 为假时只找不带 self 的，为真时只找带 self 的；没有给 null
fn type_fn_call(b: *Body, n: *ast.Node, c: ast.Call, name: []const u8, with_self: bool) ?*hir.Expr {
    var tp = b.x.owner;
    while (tp) |t| {
        const nd = t.named() orelse break;
        if (method_of(b.x.c.w, t, name)) |mf| {
            if (has_self(mf.decl) == with_self) return call_direct(b, n, mf, null, c);
        }
        if (nd.generic_fns.get(name)) |gf| {
            if (has_self(gf) == with_self) return generic_call(b, n, gf, nd.unit, t, c.args, null);
        }
        tp = nd.outer;
    }
    return null;
}

fn has_self(d: *const ast.FnDecl) bool {
    return d.params.len != 0 and d.params[0].name == "self";
}

// 方法的 self：要 T 给值（经指针的解一层），要 *T / *const T 自动取地址；对不上的那一步再细说
pub fn self_value(b: *Body, base: *hir.Expr, self_t: *Type, t: *Type, at: ast.Span) ?*hir.Expr {
    if (self_t == t) return if (base.ty.data == .pointer) mk_at(b, t, base.span, .{ .deref = base }) else base;
    if (self_t.data != .pointer) return null;
    const sp = self_t.data.pointer;
    if (sp.elem != t or sp.many) return null;
    if (base.ty.data == .pointer) {
        if (base.ty.data.pointer.is_const and !sp.is_const) {
            mark_todo(b);
            return null;
        }
        return coerce(b, base, self_t);
    }
    if (!is_place(base)) {
        mark_todo(b); // 临时值上调要 *T 的方法：那一步
        return null;
    }
    if (!sp.is_const and !is_mutable(base)) {
        mark_todo(b);
        return null;
    }
    _ = at;
    if (base.data == .local) base.data.local.used = true;
    return mk_at(b, self_t, base.span, .{ .addr_of = base });
}

// 直接调一个函数：inline fn 带尾随块、表达式 lambda 时贴进来，别的照普通的调
fn call_direct(b: *Body, n: *ast.Node, func: *hir.Function, self_arg: ?*hir.Expr, c: ast.Call) *hir.Expr {
    const self_n: usize = if (self_arg != null) 1 else 0;
    if (wants_paste(func, c, self_n)) return paste_call(b, n, func, self_arg, c);
    if (c.trailing) |tb| {
        rep(b, "S010", tb.span, $"a trailing block goes to an 'inline fn' whose last parameter is 'Fn'; '{func.display}' isn't one");
        return error_expr(b, n.span);
    }
    return call_fn(b, n, func, self_arg, c.args, self_n);
}

// 调一个定了签名的函数：实参落到参数的类型上，少了的用默认值（默认值是表达式那一步，先记成没移植）
fn call_fn(b: *Body, n: *ast.Node, func: *hir.Function, self_arg: ?*hir.Expr, args: []*ast.Node, first: usize) *hir.Expr {
    const sig = func.ty orelse return error_expr(b, n.span);
    if (func.owner != null and func.body == null and !b.x.c.w.first_call.contains(func)) b.x.c.w.first_call.put(b.al(), func, b.at(n.span)).!; // 方法体里报错时附注指到这里
    const params = sig.data.function.params;
    if (func.comptime_only or func.variadic) return todo(b, n.span);
    for (func.decl.params) |p| {
        if (p.is_comptime or is_type_kw(p.ty)) return todo(b, n.span);
    }
    var out: List(*hir.Expr) = .{};
    if (self_arg) |s| out.push(b.al(), s).!;
    const given = first + args.len;
    if (given > params.len) {
        rep(b, "S010", n.span, $"'{func.display}' takes {params.len - first} arguments, got {args.len}");
        for (args) |a| _ = check(b, a, null);
        return error_expr(b, n.span);
    }
    for (args, 0..) |a, i| out.push(b.al(), expr(b, a, params[first + i])).!;
    for (given..params.len) |i| { // 少了的用默认值（在调用处补上）
        const d = if (i < func.defaults.len) func.defaults[i] else null;
        if (d == null) {
            if (func.decl.params[i].value == null) {
                rep(b, "S010", n.span, $"'{func.display}' needs an argument for '{func.decl.params[i].name}'");
                return error_expr(b, n.span);
            }
            return todo(b, n.span); // #src() 这类每次调用不一样的默认值：那一步
        }
        out.push(b.al(), d.?).!;
    }
    return mk(b, sig.data.function.ret, n.span, .{ .call = .{ .callee = func, .args = out.to_owned_slice(b.al()).! } });
}

// ---------------------------------------------------------------- 泛型函数的调用和实例（syntax.md 第 12 节）

// $T 这些推断变量（按第一次出现的先后）
fn infer_vars(n0: ?*ast.Node, out: *List([]const u8), a: mem.Allocator) void {
    const n = n0 orelse return;
    switch (n.data) {
        .infer_type => |name| {
            if (!out.items.contains(name)) out.push(a, name).!;
        },
        .ptr_type => |p| infer_vars(p.elem, out, a),
        .slice_type => |s| infer_vars(s.elem, out, a),
        .array_type => |x| infer_vars(x.elem, out, a),
        .optional_type => |e| infer_vars(e, out, a),
        .error_union_type => |u| infer_vars(u.payload, out, a),
        .call => |c| {
            for (c.args) |x| infer_vars(x, out, a);
        },
        .fn_type => |ft| {
            for (ft.params) |x| infer_vars(x, out, a);
            infer_vars(ft.ret, out, a);
        },
        else => {},
    }
}

// 推断：参数的类型模式（$T、*T、[]T、?T、[N]T）对上实参的类型，绑还没绑的推断变量；碰到还没移植的模式（List($T)、Fn(…) $R）给 false
fn infer(b: *Body, pat0: ?*ast.Node, t: *Type, env: *hir.Env, vars: []const []const u8) bool {
    const pat = pat0 orelse return true;
    if (is_err(t) or t.is_untyped()) return true;
    switch (pat.data) {
        .infer_type, .ident => {
            const name = if (pat.data == .infer_type) pat.data.infer_type else pat.data.ident;
            if (vars.contains(name) and !env.contains(name)) env.put(b.al(), name, .{ .ty = t }).!;
            return true;
        },
        .ptr_type => |p| {
            if (t.data == .pointer) return infer(b, p.elem, t.data.pointer.elem, env, vars);
            return t.data != .closure;
        },
        .slice_type => |s| {
            return switch (t.data) {
                .slice => |x| infer(b, s.elem, x.elem, env, vars),
                .array => |x| infer(b, s.elem, x.elem, env, vars),
                .pointer => |x| if (x.elem.data == .array) infer(b, s.elem, x.elem.data.array.elem, env, vars) else true,
                else => true,
            };
        },
        .array_type => |x| return if (t.data == .array) infer(b, x.elem, t.data.array.elem, env, vars) else true,
        .optional_type => |e| return infer(b, e, if (t.data == .optional) t.data.optional else t, env, vars),
        .call, .fn_type => return false, // 按构造器的实例、Fn 的签名推：那一步
        else => return true,
    }
}

// 泛型函数的调用：实参在这里查，推断和实例在模板所在的模块里；owner 是泛型方法所在的类型，self_arg 是 x.f() 的 x
fn generic_call(b: *Body, n: *ast.Node, f: *ast.FnDecl, unit: u32, owner: ?*Type, call_args: []*ast.Node, self_arg: ?*hir.Expr) *hir.Expr {
    if (f.is_inline or f.where.len != 0) return todo(b, n.span); // 贴进来的、带 where 的：那一步
    const w = b.x.c.w;
    const first: usize = if (self_arg != null) 1 else 0;
    if (call_args.len + first > f.params.len) {
        rep(b, "S010", n.span, $"'{f.name}' takes {f.params.len - first} arguments, got {call_args.len}");
        return error_expr(b, n.span);
    }
    const m = &w.mods[unit];
    const tpl = Ctx{ .c = m, .owner, .env = if (owner) |o| o.named().?.env else null };
    const checked = mem.alloc(b.al(), ?*hir.Expr, f.params.len).!;
    const fixed = mem.alloc(b.al(), ?hir.Value, f.params.len).!;
    for (checked) |*c| c.* = null;
    for (fixed) |*x| x.* = null;
    if (self_arg) |s| checked[0] = s;
    for (call_args, 0..) |a, k| {
        const i = k + first;
        const p = f.params[i];
        if (a.data == .lambda) return todo(b, n.span); // lambda 实参：那一步
        if (is_type_kw(p.ty)) {
            fixed[i] = .{ .ty = resolve_type(b.x, a) };
            continue;
        }
        // 参数的类型不靠推断：照它查实参（.{ … }、.red、null 要它落地）；类型里用到别的编译期参数解析不了时不给（报的错退回去）
        var want: ?*Type = null;
        if (!has_infer(p.ty)) {
            const mark = w.mark();
            const t = resolve_type(tpl, p.ty);
            if (w.errors != mark.errors or is_err(t)) w.rewind(mark) else want = t;
        }
        if (p.is_comptime) {
            const e = ct_value(b, check(b, a, want));
            fixed[i] = switch (e.data) {
                .int => |v| .{ .int = .{ .v = v as i128, .ty = e.ty } },
                .bool_ => |v| .{ .bool_ = v },
                .str => |v| .{ .str = .{ .text = v, .at = e.span } },
                else => return todo(b, n.span), // 结构体这些编译期的值：那一步
            };
            continue;
        }
        if (want) |t| {
            checked[i] = check(b, a, t);
        } else if ((a.data != .anon_init or p.ty.?.data == .infer_type) and a.data != .enum_lit and a.data != .null_lit) {
            checked[i] = check(b, a, null);
        }
    }
    const inst = fn_instance(b, m, f, owner, fixed, checked, n.span) orelse return error_expr(b, n.span);
    const sig = inst.ty orelse return error_expr(b, n.span);
    if (sig.data.function.ret.data == .meta) return type_fn_result(b, inst, n.span); // 类型函数：检查时就跑完
    var args: List(*hir.Expr) = .{};
    var rt: usize = 0; // 实例里第几个运行时参数（编译期的不传）
    for (f.params, 0..) |p, i| {
        if (p.is_comptime or is_type_kw(p.ty)) continue;
        const pt = sig.data.function.params[rt];
        if (checked[i]) |c| {
            args.push(b.al(), coerce(b, c, pt)).!;
        } else if (i >= first and i - first < call_args.len) {
            args.push(b.al(), expr(b, call_args[i - first], pt)).!;
        } else if (rt < inst.defaults.len and inst.defaults[rt] != null) {
            args.push(b.al(), inst.defaults[rt].?).!;
        } else if (p.value != null) {
            return todo(b, n.span);
        } else {
            rep(b, "S010", n.span, $"'{f.name}' needs an argument for '{p.name}'");
            return error_expr(b, n.span);
        }
        rt += 1;
    }
    return mk(b, sig.data.function.ret, n.span, .{ .call = .{ .callee = inst, .args = args.to_owned_slice(b.al()).! } });
}

// 类型函数的实例在检查时跑一遍（eval.bsl），得到类型；同一个实例只跑一次，各处拿到同一个类型；类型函数自己不生成
fn type_fn_result(b: *Body, inst: *hir.Function, at: ast.Span) *hir.Expr {
    if (inst.type_result) |t| return type_value(b, t, at);
    if (inst.ty.?.data.function.params.len != 0) {
        rep(b, "S005", at, $"a type function runs at compile time, so its parameters must be too: write 'T: type' or 'comptime n: usize' ('{inst.display}')");
        return error_expr(b, at);
    }
    if (inst.making) {
        rep(b, "S028", at, $"'{inst.display}' needs its own result while making it (a type function can't use itself)");
        return error_expr(b, at);
    }
    inst.making = true;
    inst.comptime_only = true;
    const tt = b.tt();
    const run = mk(b, tt.meta_t, at, .{ .call = .{ .callee = inst, .args = &.{} } });
    const r = ct_eval(b, run, b.at(at), false);
    inst.making = false;
    const t = if (r != null and r.?.data == .type_value) r.?.data.type_value else tt.error_t;
    inst.type_result = t;
    return type_value(b, t, at);
}

// Fn 的函数真正的签名：前面多一个上下文（不透明的指针）
pub fn with_ctx(b: *Body, sig: *Type) *Type {
    const tt = b.tt();
    const f = sig.data.function;
    var ps: List(*Type) = .{};
    defer ps.deinit(b.al());
    ps.push(b.al(), tt.pointer(tt.u8_t(), true, false, false)).!;
    ps.append_slice(b.al(), f.params).!;
    return tt.function(ps.items, f.ret);
}

// 按绑定造（或者找到已经造过的）泛型函数的实例；在模板所在的模块 m 里
fn fn_instance(b: *Body, m: *Checker, f: *ast.FnDecl, owner: ?*Type, fixed: []?hir.Value, checked: []?*hir.Expr, at: ast.Span) ?*hir.Function {
    const a = b.al();
    const env = mem.create(a, hir.Env).!;
    env.* = .{};
    if (owner) |o| {
        if (o.named().?.env) |te| {
            var it = te.iter();
            while (it.next()) |e| env.put(a, e.key, e.value).!;
        }
    }
    var vars: List([]const u8) = .{};
    defer vars.deinit(a);
    for (f.params) |p| infer_vars(p.ty, &vars, a);
    const tpl = Ctx{ .c = m, .owner, .env };
    for (f.params, 0..) |p, i| {
        const v = fixed[i] orelse continue;
        var x = v;
        if (x == .int) x = .{ .int = .{ .v = x.int.v, .ty = resolve_type(tpl, p.ty) } }; // 落到参数的类型上
        env.put(a, p.name, x).!;
    }
    for (f.params, 0..) |p, i| { // 按位置推；第一个实参推不出时后面写 T 的实参也能推
        const c = checked[i] orelse continue;
        if (!infer(b, p.ty, c.ty, env, vars.items)) {
            mark_todo(b);
            return null;
        }
    }
    var key_args: List(hir.Value) = .{};
    defer key_args.deinit(a);
    for (vars.items) |v| {
        const bound_v = env.get(v) orelse {
            var who: []const u8 = v;
            for (f.params) |p| {
                var mine: List([]const u8) = .{};
                defer mine.deinit(a);
                infer_vars(p.ty, &mine, a);
                if (mine.items.contains(v)) {
                    who = p.name;
                    break;
                }
            }
            rep(b, "S026", at, $"can't infer the type of '{who}': give the literal a type, e.g. '3 as i32'");
            return null;
        };
        key_args.push(a, bound_v).!;
    }
    for (f.params) |p| {
        if (p.is_comptime or is_type_kw(p.ty)) key_args.push(a, env.get(p.name) orelse return null).!;
    }
    for (key_args.items) |k| {
        if (k == .ty and types.has_error(k.ty)) return null; // 实参里带着报过错的类型：不造实例（错报过了）
    }
    const shown = args_text(a, key_args.items, false);
    const key_text = args_text(a, key_args.items, true);
    const fp: u64 = #int_from_ptr(f);
    const op: u64 = if (owner) |o| #int_from_ptr(o) else 0;
    const key = fmt.alloc_print(a, $"{fp}/{op}{key_text}").!;
    if (m.fn_instances.get(key)) |fn_| {
        used_by(b, fn_);
        return fn_;
    }
    const func = new_function(Ctx{ .c = m, .owner, .env }, f, owner, true);
    used_by(b, func);
    if (key_args.items.len != 0) {
        func.symbol = fmt.alloc_print(a, $"{func.symbol}{key_text}").!;
        func.display = fmt.alloc_print(a, $"{func.display}{shown}").!;
    }
    func.site = b.at(at);
    m.fn_instances.put(a, key, func).!;
    const first_diag = m.w.diags.items.len;
    resolve_signature(m.w, func);
    if (m.w.diags.items.len > first_diag) m.w.note_since(first_diag, func.site, fmt.alloc_print(a, $"in the instance '{func.display}' made here").!); // 签名里的错也指到调用处
    return func;
}

// 记下实例是在哪个函数里要的（lambda、贴进来的体算写它们的那个函数）；实例已经查完、没移植完时这里也算没查完
fn used_by(b: *Body, inst: *hir.Function) void {
    var x = b;
    while (true) {
        if (x.parent) |p| {
            x = p;
        } else if (x.paste) |pf| {
            x = pf.caller;
        } else {
            break;
        }
    }
    const user = x.func orelse return;
    if (inst.body != null and inst.todo) mark_todo(b);
    inst.users.push(b.al(), user).!;
}

// 没移植完的实例：要它的函数（一层层往上）也算没查完
pub fn spread_todo(f: *hir.Function) void {
    for (f.users.items) |u| {
        if (u.todo) continue;
        u.todo = true;
        spread_todo(u);
    }
}

// ---------------------------------------------------------------- lambda、函数当值、调一个值（syntax.md 第 13 节）

// lambda 的体是单独的一段（单独的 Body），外层的局部变量经上下文拿：上下文的第 j 个字段是 captured[j] 的地址
pub const Frame = struct {
    ctx: ?*hir.Local, // 没有的是交给 *fn 的（C 的函数指针，不能捕获）
    ctx_type: ?*Type, // 上下文的结构体
    captured: List(*hir.Local) = .{},
};

// 外层（写这个 lambda 的那些段）有没有叫 name 的局部变量
fn has_outer(b: *const Body, name: []const u8) bool {
    var p = b.parent;
    while (p) |o| {
        if (o.find_local(name) != null) return true;
        p = o.parent;
    }
    return false;
}

// 这一段自己作用域里有没有 l
fn owns(b: *const Body, l: *const hir.Local) bool {
    for (b.names.items) |e| {
        if (e.local == l) return true;
    }
    return false;
}

// 外层的局部变量：从里往外找；找到了按这一段到它那一段之间的 lambda 一层层捕获
pub fn outer_local(b: *Body, name: []const u8, span: ast.Span) ?*hir.Expr {
    var p = b.parent;
    while (p) |o| {
        if (o.find_local(name)) |l| {
            l.used = true;
            if (o.ct_values.get(l)) |v| return mk(b, v.ty, span, v.data); // 没定类型的常量：直接是值，不用捕获
            return place_in(b, l, span);
        }
        p = o.parent;
    }
    return null;
}

// l 在 b 这一段里怎么拿：自己的就是它，外层的经上下文（捕获一律取地址，改了外面看得见）
fn place_in(b: *Body, l: *hir.Local, span: ast.Span) *hir.Expr {
    if (owns(b, l) or b.frame == null) return local_ref(b, l, span);
    const fr = b.frame.?;
    const ctx = fr.ctx orelse {
        rep(b, "S002", span, $"this lambda is passed as a '*fn' (a C function pointer, no context), so it can't use '{l.name}'");
        return error_expr(b, span);
    };
    const st_info = fr.ctx_type.?.data.struct_;
    var j: usize = 0;
    while (j < fr.captured.items.len and fr.captured.items[j] != l) j += 1;
    if (j == fr.captured.items.len) {
        fr.captured.push(b.al(), l).!;
        st_info.fields.push(b.al(), .{ .name = l.name, .ty = b.tt().pointer(l.ty, !l.is_mut, false, false), .span = .{} }).!;
    }
    const pt = st_info.fields.items[j].ty;
    const c = mk(b, fr.ctx_type.?, span, .{ .deref = local_ref(b, ctx, span) });
    const f = mk(b, pt, span, .{ .field = .{ .base = c, .index = j as u32 } });
    return mk(b, l.ty, span, .{ .deref = f });
}

// |x| …：一个单独的函数（名字是所在函数.l序号）+ 这一帧里的上下文；交给 *fn 的没有上下文、不能捕获
pub fn lambda(b: *Body, n: *ast.Node, lam: ast.Lambda, expected0: ?*Type) *hir.Expr {
    var expected = expected0 orelse {
        rep(b, "S006", n.span, $"a lambda needs to know its function type here: give the variable a type ('Fn(…) R')");
        return error_expr(b, n.span);
    };
    if (is_err(expected)) return error_expr(b, n.span);
    if (expected.data == .optional) expected = expected.data.optional; // ?Fn(…)：按 Fn 查、调用方再包上
    const tt = b.tt();
    var sig: ?*Type = null;
    if (expected.data == .closure) sig = expected.data.closure;
    if (expected.data == .pointer and expected.data.pointer.elem.data == .function) sig = expected.data.pointer.elem;
    const outer_fn = b.func orelse {
        rep(b, "S005", n.span, $"a lambda goes inside a function");
        return error_expr(b, n.span);
    };
    const s = sig orelse {
        rep(b, "S006", n.span, $"a lambda needs to know its function type here: give the variable a type ('Fn(…) R')");
        return error_expr(b, n.span);
    };
    const want = s.data.function;
    if (lam.params.len != want.params.len) {
        const plural = if (lam.params.len == 1) "" else "s";
        rep(b, "S010", n.span, $"this lambda takes {lam.params.len} parameter{plural}, but here it must take {want.params.len}");
        return error_expr(b, n.span);
    }
    const c_ptr = expected.data != .closure;
    const c = b.x.c;
    c.lambda_count += 1;
    const id = c.lambda_count;
    const decl = mem.create(b.al(), ast.FnDecl).!;
    decl.* = .{ .name = fmt.alloc_print(b.al(), $"{outer_fn.display}.l{id}").!, .name_span = n.span, .body = lam.body };
    const func = mem.create(b.al(), hir.Function).!;
    func.* = .{ .decl, .display = decl.name, .symbol = fmt.alloc_print(b.al(), $"{outer_fn.symbol}.l{id}").!, .unit = c.unit };
    var frame = Frame{ .ctx = null, .ctx_type = null };
    var params: List(*hir.Local) = .{};
    var ps: List(*Type) = .{};
    defer ps.deinit(b.al());
    if (!c_ptr) {
        const ctx_t = tt.new_struct();
        const nd = ctx_t.named().?;
        nd.name = fmt.alloc_print(b.al(), $"{func.symbol}.ctx").!;
        nd.display = fmt.alloc_print(b.al(), $"{func.display} context").!;
        nd.state = .resolved;
        nd.unit = c.unit;
        const ctx = hidden_local(b, "__ctx", tt.pointer(ctx_t, true, false, false), n.span);
        ctx.is_param = true;
        params.push(b.al(), ctx).!;
        ps.push(b.al(), ctx.ty).!;
        frame = .{ .ctx, .ctx_type = ctx_t };
    }
    const errors = c.w.errors;
    var inner = Body{ .x = b.x, .func, .parent = b, .frame = &frame };
    inner.push_scope();
    for (lam.params, 0..) |lp, i| {
        const t = want.params[i];
        if (lp.ty) |tn| {
            const w2 = resolve_type(b.x, tn);
            if (w2 != t and !is_err(w2) and !is_err(t)) rep(b, "S002", tn.span, $"this parameter is {tname(b, t)} here, not {tname(b, w2)}");
        }
        const cap = lp.pattern;
        if (cap.by_ref) rep(b, "S005", cap.span, $"a lambda parameter is a name or a pattern ('|*x|' is for captures of 'for', 'if' and 'switch')");
        if (cap.destructure) return todo(b, n.span); // |.{ .x, .y }|：解构那一步
        const l = mem.create(b.al(), hir.Local).!;
        l.* = .{ .name = cap.name, .ty = t, .span = b.at(cap.span), .is_param = true, .param_index = ps.items.len as u32 };
        if (cap.name != "_") inner.names.push(b.al(), .{ .name = cap.name, .local = l }).!;
        params.push(b.al(), l).!;
        ps.push(b.al(), t).!;
    }
    func.ty = tt.function(ps.items, want.ret);
    func.params = params.to_owned_slice(b.al()).!;
    const body_node = lam.body orelse return error_expr(b, n.span);
    const blk = new_block(&inner, body_node.span);
    if (body_node.data == .block) {
        push_stmts(&inner, blk, body_node.data.block.stmts);
    } else if (want.ret.data == .void_) {
        if (stmt(&inner, body_node)) |x| blk.stmts.push(b.al(), x).!; // |x| io.print(…)：当语句
    } else {
        blk.stmts.push(b.al(), make_return(&inner, body_node.span, expr(&inner, body_node, want.ret))).!;
    }
    func.body = blk;
    finish_body(&inner, func, n.span, errors);
    func.todo = inner.todo;
    if (inner.todo) b.todo = true; // lambda 里还没移植的：外面的函数一起不比
    c.w.functions.push(c.w.a, func).!;
    if (c_ptr) return mk(b, expected, n.span, .{ .fn_ref = func });
    if (frame.captured.items.len == 0) return mk(b, expected, n.span, .{ .make_closure = .{ .func, .ctx = null } });
    // 上下文是这一帧里的一个隐藏变量，放抓到的变量的地址（外层也是 lambda 时从它的上下文拿）
    const ctx_t = frame.ctx_type.?;
    var inits: List(*hir.Expr) = .{};
    for (frame.captured.items, 0..) |l, j| {
        const place = place_in(b, l, n.span);
        inits.push(b.al(), coerce(b, addr_of(b, place, n.span), ctx_t.data.struct_.fields.items[j].ty)).!;
    }
    const cl = hidden_local(b, "__ctx", ctx_t, n.span);
    const pre = new_block(b, n.span);
    pre.stmts.push(b.al(), var_stmt(b, n.span, cl, mk(b, ctx_t, n.span, .{ .struct_init = inits.to_owned_slice(b.al()).! }))).!;
    const addr = mk(b, tt.pointer(ctx_t, true, false, false), n.span, .{ .addr_of = local_ref(b, cl, n.span) });
    return stmt_expr(b, expected, n.span, pre, mk(b, expected, n.span, .{ .make_closure = .{ .func, .ctx = addr } }));
}

// 一个函数（具名的、别的模块的、类型上的方法）当值：交给 Fn 的用转接函数，交给 *fn 的是它的地址，没有期望的类型时是 Fn(…) R
pub fn fn_value_of(b: *Body, f: *hir.Function, name: []const u8, span: ast.Span, expected0: ?*Type) *hir.Expr {
    const sig = f.ty orelse return error_expr(b, span);
    var expected = expected0;
    if (expected != null and expected.?.data == .optional) expected = expected.?.data.optional;
    if (expected) |t| {
        if (is_err(t)) return error_expr(b, span);
        if (t.data == .closure) {
            if (t.data.closure != sig) {
                rep(b, "S002", span, $"expected {tname(b, t)}, found '{name}' of type {tname(b, sig)}");
                return error_expr(b, span);
            }
            return mk(b, t, span, .{ .make_closure = .{ .func = thunk_for(b, f), .ctx = null } });
        }
        if (t.data == .pointer and t.data.pointer.elem.data == .function) {
            if (t.data.pointer.elem != sig) {
                rep(b, "S002", span, $"expected {tname(b, t)}, found '{name}' of type {tname(b, sig)}");
                return error_expr(b, span);
            }
            return mk(b, t, span, .{ .fn_ref = f });
        }
        if (t.data != .anyval) {
            rep(b, "S006", span, $"'{name}' used as a value needs a function type: 'Fn(…) R' or '*fn (…) R'");
            return error_expr(b, span);
        }
    }
    return mk(b, b.tt().closure(sig), span, .{ .make_closure = .{ .func = thunk_for(b, f), .ctx = null } });
}

// 具名函数交给 Fn：在用到的模块里生成 f.fn(ctx, …) { return f(…); }（每个模块一份）
fn thunk_for(b: *Body, f: *hir.Function) *hir.Function {
    const c = b.x.c;
    if (c.thunks.get(f)) |t| return t;
    const tt = b.tt();
    const sig = f.ty.?.data.function;
    const fn_ = mem.create(b.al(), hir.Function).!;
    fn_.* = .{ .decl = f.decl, .display = f.display, .symbol = fmt.alloc_print(b.al(), $"{f.symbol}.fn").!, .unit = c.unit };
    var params: List(*hir.Local) = .{};
    var ps: List(*Type) = .{};
    defer ps.deinit(b.al());
    const span = f.decl.name_span;
    const ctx = mem.create(b.al(), hir.Local).!;
    ctx.* = .{ .name = "__ctx", .ty = tt.pointer(tt.u8_t(), true, false, false), .span = .{ .unit = f.unit, .begin = span.begin, .end = span.end }, .is_param = true, .hidden = true };
    params.push(b.al(), ctx).!;
    ps.push(b.al(), ctx.ty).!;
    var args: List(*hir.Expr) = .{};
    for (sig.params, 0..) |pt, i| {
        const l = mem.create(b.al(), hir.Local).!;
        l.* = .{ .name = fmt.alloc_print(b.al(), $"a{i}").!, .ty = pt, .span = ctx.span, .is_param = true, .hidden = true, .param_index = ps.items.len as u32 };
        params.push(b.al(), l).!;
        ps.push(b.al(), pt).!;
        args.push(b.al(), mk_at(b, pt, ctx.span, .{ .local = l })).!;
    }
    fn_.ty = tt.function(ps.items, sig.ret);
    fn_.params = params.to_owned_slice(b.al()).!;
    const call_e = mk_at(b, sig.ret, ctx.span, .{ .call = .{ .callee = f, .args = args.to_owned_slice(b.al()).! } });
    const blk = mem.create(b.al(), hir.Block).!;
    blk.* = .{ .span = ctx.span };
    const s = mem.create(b.al(), hir.Stmt).!;
    s.* = .{ .span = ctx.span, .data = if (sig.ret.data == .void_) .{ .expr = call_e } else .{ .return_ = .{ .value = call_e } } };
    blk.stmts.push(b.al(), s).!;
    fn_.body = blk;
    c.w.functions.push(c.w.a, fn_).!;
    c.thunks.put(b.al(), f, fn_).!;
    return fn_;
}

// 调一个值：Fn（上下文排在实参前面）或者 *fn（C 的函数指针）
fn call_value(b: *Body, n: *ast.Node, callee: *hir.Expr, args: []*ast.Node) *hir.Expr {
    if (is_err(callee.ty)) return error_expr(b, n.span);
    const tt = b.tt();
    var sig: ?*Type = null;
    var closure = false;
    if (callee.ty.data == .closure) {
        sig = callee.ty.data.closure;
        closure = true;
    } else if (callee.ty.data == .pointer and callee.ty.data.pointer.elem.data == .function) {
        sig = callee.ty.data.pointer.elem;
    }
    const s = sig orelse {
        b.x.c.err("S011", callee.span, fmt.alloc_print(b.al(), $"this is {tname(b, callee.ty)}, not a function, so it can't be called").!);
        return error_expr(b, n.span);
    };
    const want = s.data.function;
    if (args.len != want.params.len) {
        const plural = if (want.params.len == 1) "" else "s";
        rep(b, "S010", n.span, $"this {tname(b, callee.ty)} takes {want.params.len} argument{plural}, got {args.len}");
        return error_expr(b, n.span);
    }
    var out: List(*hir.Expr) = .{};
    for (args, 0..) |a, i| out.push(b.al(), expr(b, a, if (want.params[i] == tt.per_paste()) null else want.params[i])).!;
    const lowered = if (closure) with_ctx(b, s) else s;
    const cv = mem.create(b.al(), hir.CallValue).!;
    cv.* = .{ .callee, .lowered, .closure, .args = out.to_owned_slice(b.al()).! };
    return mk(b, want.ret, n.span, .{ .call_value = cv });
}

// ---------------------------------------------------------------- 贴进来的 inline fn 和尾随块（syntax.md 第 13.1 节）

// 交给 Fn 参数的尾随块 / 表达式 lambda：等 inline fn 的体里调到时，回到调用处查
const PastedBody = struct {
    name: []const u8,
    lam: ast.Lambda,
    span: ast.Span,
    sig: *Type, // Fn 的签名
};

// 正在贴的 inline fn
pub const Paste = struct {
    func: *hir.Function,
    caller: *Body, // 调用处（块回到这里查）
    bodies: List(PastedBody) = .{},
    interps: List(InterpArg) = .{}, // fmt.Interp 参数拿到的插值字符串
    result: ?*hir.Local = null, // 结果（void / noreturn 的没有）
    exit: *hir.While, // inline fn 的 return：写结果、跳出
};

pub fn find_pasted(pf: *Paste, name: []const u8) ?*PastedBody {
    for (pf.bodies.items) |*pb| {
        if (pb.name == name) return pb;
    }
    return null;
}

// 要不要贴：有尾随块，或者有表达式 lambda 交给 Fn 参数（体是块的 lambda 照普通的交）
fn wants_paste(func: *hir.Function, c: ast.Call, self_n: usize) bool {
    if (!func.decl.is_inline or func.ty == null) return false;
    if (c.trailing != null) return true;
    const params = func.ty.?.data.function.params;
    for (params) |p| {
        if (is_interp(p)) return true; // 收 fmt.Interp 的一定贴（插值字符串在这里展开）
    }
    for (c.args, 0..) |a, k| {
        if (a.data != .lambda) continue;
        const body = a.data.lambda.body orelse continue;
        if (body.data != .block and k + self_n < params.len and params[k + self_n].data == .closure) return true;
    }
    return false;
}

// inline fn 的调用贴进来：交给 Fn 参数的尾随块和表达式 lambda 记下来、等体里调到时贴；别的实参在这里算好
fn paste_call(b: *Body, n: *ast.Node, func: *hir.Function, self_arg: ?*hir.Expr, c: ast.Call) *hir.Expr {
    const f = func.decl;
    const sig = func.ty.?.data.function;
    const tt = b.tt();
    const self_n: usize = if (self_arg != null) 1 else 0;
    // 运行时的参数和它们的实参：self 的实参是空的，最后一个可能是尾随块
    var rparams: List(*ast.Param) = .{};
    defer rparams.deinit(b.al());
    var rargs: List(?*ast.Node) = .{};
    defer rargs.deinit(b.al());
    for (f.params, 0..) |*p, k| {
        if (p.is_comptime or is_type_kw(p.ty)) return todo(b, n.span); // 编译期的参数：泛型的贴那一步
        rparams.push(b.al(), p).!;
        rargs.push(b.al(), if (k < self_n) null else if (k - self_n < c.args.len) c.args[k - self_n] else c.trailing).!;
    }
    const total = self_n + c.args.len + (if (c.trailing != null) 1 else 0);
    if (c.trailing) |tb| {
        if (sig.params.len == 0 or sig.params[sig.params.len - 1].data != .closure) {
            rep(b, "S010", tb.span, $"a trailing block goes to an 'inline fn' whose last parameter is 'Fn'; '{func.display}' has none");
            return error_expr(b, n.span);
        }
    }
    if (total != f.params.len) {
        const note = if (c.trailing != null) " (the trailing block is the last)" else "";
        rep(b, "S010", n.span, $"'{func.display}' takes {f.params.len - self_n} arguments{note}, got {total - self_n}");
        return error_expr(b, n.span);
    }
    const errors_at_start = b.x.c.w.mark();
    const exit = new_while(b);
    exit.once = true;
    var pf = Paste{ .func, .caller = b, .exit };
    const blk = new_block(b, n.span);
    blk.inlined = func;
    blk.call_site = b.at(n.span);
    var binds: List(*hir.Local) = .{};
    defer binds.deinit(b.al());
    for (sig.params, 0..) |pt, i| {
        const arg = rargs.items[i];
        const p = rparams.items[i];
        if (is_interp(pt) and arg != null) { // fmt.Interp：插值字符串留着等 #write 展开（洞到时候回到这里查），别的要是一个字符串
            const a = arg.?;
            if (a.data == .istring) {
                pf.interps.push(b.al(), .{ .name = p.name, .parts = a.data.istring }).!;
                continue;
            }
            if (a.data == .ident and b.paste != null and find_interp(b.paste.?, a.data.ident) != null) return todo(b, n.span); // 外层 inline fn 的 Interp 转交下去：那一步
            const v0 = check(b, a, null);
            var v = v0;
            if (v.ty.data == .pointer and !v.ty.data.pointer.many and v.ty.data.pointer.elem.data == .array) v = coerce(b, v, tt.slice(v.ty.data.pointer.elem.data.array.elem, true)); // &buf
            if (is_err(v.ty)) return error_expr(b, n.span);
            if (is_interp(v.ty)) { // inline fn 自己的体按普通函数查的那一遍：它的 fmt.Interp 参数交下去，只查不展开
                pf.interps.push(b.al(), .{ .name = p.name }).!;
                continue;
            }
            if (!types.is_string(v.ty)) {
                rep(b, "S002", a.span, $"this takes a string or an interpolated string, found {tname(b, v.ty)}");
                return error_expr(b, n.span);
            }
            pf.interps.push(b.al(), .{ .name = p.name, .value = coerce(b, v, tt.slice(tt.u8_t(), true)) }).!;
            continue;
        }
        if (pt.data == .closure and arg != null and arg.?.data == .lambda) {
            const lam = arg.?.data.lambda;
            const body_is_block = lam.body != null and lam.body.?.data == .block;
            if (arg == c.trailing or !body_is_block) {
                if (body_is_block and pt.data.closure.data.function.ret.data != .void_) {
                    rep(b, "S010", arg.?.span, $"a trailing block gives no value, and '{p.name}' needs {tname(b, pt.data.closure.data.function.ret)}; pass a lambda '|…| value' in the parentheses");
                    return error_expr(b, n.span);
                }
                pf.bodies.push(b.al(), .{ .name = p.name, .lam, .span = arg.?.span, .sig = pt.data.closure }).!;
                continue;
            }
        }
        if (arg != null and arg == c.trailing) {
            rep(b, "S010", arg.?.span, $"a trailing block goes to an 'inline fn' whose last parameter is 'Fn'; '{p.name}' is {tname(b, pt)}");
            return error_expr(b, n.span);
        }
        const v = if (i < self_n) coerce(b, self_arg.?, pt) else expr(b, arg.?, pt);
        const l = mem.create(b.al(), hir.Local).!;
        l.* = .{ .name = p.name, .ty = v.ty, .span = b.at(p.span) };
        blk.stmts.push(b.al(), var_stmt(b, p.span, l, v)).!;
        binds.push(b.al(), l).!;
    }
    const ret = sig.ret;
    if (ret.data != .void_ and ret.data != .noreturn and !is_err(ret)) {
        const r = hidden_local(b, "__inline", ret, n.span);
        r.is_mut = true;
        pf.result = r;
        blk.stmts.push(b.al(), var_stmt(b, n.span, r, null)).!;
    }
    // inline fn 的体：在它所在的模块里、带着它的绑定查；作用域只有参数，没有循环
    var ib = Body{ .x = .{ .c = &b.x.c.w.mods[func.unit], .owner = func.owner, .env = func.env, .self_t = func.self_t }, .func = b.func, .paste = &pf };
    ib.push_scope();
    for (binds.items) |l| ib.names.push(b.al(), .{ .name = l.name, .local = l }).!;
    const fbody = f.body.?;
    const inner = new_block(b, fbody.span);
    if (f.is_arrow) {
        const v = expr(&ib, fbody, if (ret.data == .void_) null else ret);
        if (pf.result) |r| {
            inner.stmts.push(b.al(), st(b, fbody.span, .{ .assign = .{ .lhs = local_ref(b, r, fbody.span), .rhs = v } })).!;
        } else {
            inner.stmts.push(b.al(), st(b, fbody.span, .{ .expr = v })).!;
        }
    } else {
        push_stmts(&ib, inner, fbody.data.block.stmts);
    }
    if (ib.todo) b.todo = true;
    // !void 走到末尾：结果是没错
    const whole = hir.Stmt{ .span = b.at(fbody.span), .data = .{ .block = inner } };
    if (ret.data == .error_union and ret.data.error_union.payload.data == .void_ and !terminates(&whole)) {
        inner.stmts.push(b.al(), st(b, n.span, .{ .assign = .{ .lhs = local_ref(b, pf.result.?, n.span), .rhs = mk(b, ret, n.span, .{ .err_wrap_ok = null }) } })).!;
    }
    exit.body = st(b, fbody.span, .{ .block = inner });
    blk.stmts.push(b.al(), st(b, n.span, .{ .while_ = exit })).!;
    // inline fn 自己的体里、贴到这里才出的错：C++ 版改报在调用处，这里先当还没移植（那一步）
    if (moved_errors(b.x.c.w, errors_at_start, func)) mark_todo(b);
    const value = if (pf.result) |r| local_ref(b, r, n.span) else mk(b, if (is_err(ret)) tt.error_t else ret, n.span, .undef);
    return stmt_expr(b, value.ty, n.span, blk, value);
}

// 贴的时候 inline fn 自己的体里报了错：去掉（C++ 版改报在调用处，那一步），说有没有
fn moved_errors(w: *World, m: World.Mark, func: *hir.Function) bool {
    const fb = func.decl.body orelse return false;
    var kept: List(Diag) = .{};
    defer kept.deinit(w.a);
    var dropped = false;
    for (w.diags.items[m.diags..]) |d| {
        if (d.span.unit == func.unit and d.span.begin >= func.decl.name_span.begin and d.span.begin < fb.span.end) {
            dropped = true;
            if (d.severity == .error_) w.errors -= 1;
            continue;
        }
        kept.push(w.a, d).!;
    }
    if (!dropped) return false;
    w.diags.items = w.diags.items[0..m.diags];
    w.diags.append_slice(w.a, kept.items).!;
    return true;
}

// inline fn 的体里调了贴进来的 Fn 参数：实参在这里（inline fn 的体里）算，块回到调用处查
fn paste_body(b: *Body, n: *ast.Node, pf: *Paste, pb: *PastedBody, args: []*ast.Node) *hir.Expr {
    const sig = pb.sig.data.function;
    if (args.len != sig.params.len) {
        rep(b, "S010", n.span, $"this takes {sig.params.len} arguments, got {args.len}");
        return error_expr(b, n.span);
    }
    if (pb.lam.params.len != sig.params.len) {
        const plural = if (pb.lam.params.len == 1) "" else "s";
        pf.caller.x.c.err("S010", pf.caller.at(pb.span), fmt.alloc_print(b.al(), $"this trailing block takes {pb.lam.params.len} value{plural}, and the inline fn passes {sig.params.len}").!);
        return error_expr(b, n.span);
    }
    var vals: List(*hir.Expr) = .{};
    defer vals.deinit(b.al());
    for (args, 0..) |a, i| {
        if (sig.params[i] == b.tt().per_paste()) return todo(b, n.span); // 每次贴时定的类型（Fn($X)）：那一步
        vals.push(b.al(), expr(b, a, sig.params[i])).!;
    }
    // 块在调用处查（作用域、循环、它所在的 inline fn 是调用处的）
    const cb = pf.caller;
    const lam = pb.lam;
    cb.push_scope();
    const blk = new_block(cb, pb.span);
    blk.back_to_caller = true;
    for (lam.params, 0..) |lp, i| {
        if (lp.ty) |tn| {
            const w2 = resolve_type(cb.x, tn);
            if (w2 != sig.params[i] and !is_err(w2)) cb.x.c.err("S002", cb.at(tn.span), fmt.alloc_print(cb.al(), $"this parameter is {tname(cb, sig.params[i])} here, not {tname(cb, w2)}").!);
        }
        bind_capture(cb, lp.pattern, vals.items[i], blk);
    }
    var value: ?*hir.Expr = null;
    const body = lam.body.?;
    if (body.data == .block) {
        push_stmts(cb, blk, body.data.block.stmts);
    } else if (sig.ret.data == .void_) {
        if (stmt(cb, body)) |x| blk.stmts.push(cb.al(), x).!;
    } else {
        value = expr(cb, body, sig.ret);
    }
    cb.pop_scope();
    if (cb.todo) b.todo = true;
    const v = value orelse mk(b, sig.ret, n.span, .undef);
    return stmt_expr(b, v.ty, n.span, blk, v);
}

// inline fn 的体里的 return：写结果、跳出贴进来的代码
pub fn paste_return(b: *Body, pf: *Paste, n: *ast.Node, value: ?*ast.Node) *hir.Stmt {
    const blk = new_block(b, n.span);
    const ret = pf.func.ty.?.data.function.ret;
    var v: ?*hir.Expr = null;
    if (value) |x| {
        if (ret.data == .void_) {
            rep(b, "S002", x.span, $"'{pf.func.display}' returns void; remove the value");
        } else {
            v = expr(b, x, ret);
        }
    } else if (ret.data == .error_union and ret.data.error_union.payload.data == .void_) {
        v = mk(b, ret, n.span, .{ .err_wrap_ok = null });
    } else if (ret.data != .void_ and !is_err(ret)) {
        rep(b, "S002", n.span, $"'{pf.func.display}' returns {tname(b, ret)}; 'return' needs a value");
    }
    var br = hir.Break{ .target = pf.exit };
    if (v) |x| {
        if (pf.result) |r| {
            blk.stmts.push(b.al(), st(b, n.span, .{ .assign = .{ .lhs = local_ref(b, r, n.span), .rhs = x } })).!;
            if (ret.data == .error_union and x.data != .err_wrap_ok) {
                br.path = if (x.data == .err_wrap_err) .err else .unknown;
                br.code = mk(b, ret.data.error_union.set, n.span, .{ .err_code = local_ref(b, r, n.span) });
            }
        }
    }
    blk.stmts.push(b.al(), st(b, n.span, .{ .break_ = br })).!;
    return st(b, n.span, .{ .block = blk });
}
