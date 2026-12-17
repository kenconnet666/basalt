//*
调用（同 C++ 的 check/exprs.cpp 的调用、generics.cpp、lambdas.cpp）：直接调和方法、默认值，泛型函数的实例，
lambda、函数当值、调一个值，贴进来的 fn 和回调。
*//

import std.core.mem;
import std.core.fmt;
import std.core.collections.{List};
import ..syntax.ast;
import .hir;
import .types;
import .code_index;

// ---------------------------------------------------------------- 调用：函数、方法（经值的自动取地址）、参数的默认值

// 调用查不下去（找不到函数、模块没读进来）：实参不查了，但里面用到的变量照样算用过（不连带报“没用过”）
fn call_failed(b: *Body, n: *ast.Node, c: ast.Call) *hir.Expr {
    for x in c.args { mark_used_in(b, x); }
    return error_expr(b, n.span);
}

// 这些名字只在没有同名声明的直接调用位置生效。交给标准库做实际调度，再复用 await 的类型检查和挂起路径。
const WaitForm = struct { name: []const u8, module: []const u8, target: []const u8, signature: []const u8, arity: usize = 2 };
pub const wait_forms = [_]WaitForm{
    .{ .name = "await_all", .module = "std.io.group", .target = "all", .signature = "await_all(io, tasks) -> results in input order" },
    .{ .name = "await_any", .module = "std.io.group", .target = "any", .signature = "await_any(io, tasks) -> First(T)" },
    .{ .name = "await_sleep", .module = "std.io.fs", .target = "sleep_op", .signature = "await_sleep(io, duration) -> Canceled!void" },
    .{ .name = "await_timeout", .module = "std.io.group", .target = "timed", .signature = "await_timeout(io, duration, task) -> Timed(T)", .arity = 3 },
};

fn named_wait(b: *Body, n: *ast.Node, c: ast.Call, name: []const u8) ?*hir.Expr {
    for form in wait_forms {
        if (name != form.name) continue;
        if (!can_await(b, n, name)) return call_failed(b, n, c);
        if (c.args.len != form.arity) {
            rep(b, "S010", n.span, $"'{name}' takes {form.arity} arguments, got {c.args.len}");
            return call_failed(b, n, c);
        }
        const s = std_decl(b.x.c.w, form.module, form.target);
        if (s == null) {
            rep(b, "S004", c.callee.span, $"'{name}' needs 'import std.io;'");
            return call_failed(b, n, c);
        }
        if (s.kind != .fn_ or s.decl == null or s.decl.!.data != .fn_decl) return call_failed(b, n, c);
        code_index.index_builtin(b.x.c, b.at(c.callee.span), form.signature, .function, s.span);
        const op = if (s.generic) generic_call(b, n, s.decl.!.data.fn_decl, s.owner, null, c, null, name)
            else call_direct(b, n, s.func orelse return call_failed(b, n, c), null, c);
        return await_value(b, n, n, op);
    }
    return null;
}
// 在标准库泛型实例化前报到调用处。使用已经检查过的实参，不重复检查任务构造表达式。
fn wait_args(b: *Body, name: []const u8, last: ?*hir.Expr, at: ast.Span) bool {
    const task = last;
    if (task == null) {
        rep(b, "S002", at, $"'{name}' needs a task or a tuple of tasks");
        return false;
    }
    const t = task.ty;
    if (is_err(t)) return false;
    if (name == "await_timeout") {
        if (joined_output(b.x.c.w, t) != null) return true;
        rep(b, "S002", at, $"'await_timeout' needs a task 'co.Task(T)', found {tname(b, t)}");
        return false;
    }
    if (t.data != .struct_ or t.data.struct_.shape != .tuple or t.data.struct_.fields.items.len == 0) {
        rep(b, "S002", at, $"'{name}' needs a nonempty tuple of tasks");
        return false;
    }
    var first: ?*Type = null;
    for f, i in t.data.struct_.fields.items, [0..) {
        const output = joined_output(b.x.c.w, f.ty);
        if (output == null) {
            rep(b, "S002", at, $"'{name}' item {i} needs a task 'co.Task(T)', found {tname(b, f.ty)}");
            return false;
        }
        if (name == "await_any" and first != null and output != first.!) {
            rep(b, "S002", at, $"'await_any' needs the same result type for every task, found {tname(b, first.!)} and {tname(b, output)}");
            return false;
        }
        first = output;
    }
    return true;
}

pub fn call(b: *Body, n: *ast.Node, c: ast.Call, expected: ?*Type) *hir.Expr {
    // 写在值的位置上的 List(u8)、schema.Object(F, T)：类型构造器造出的类型当值；List(u8){}：空的字面量
    if (ctor_symbol(b.ctx(), c.callee)) |cs| {
        const t = instantiate_type(b.ctx(), cs, c.args, n.span);
        if (is_err(t)) return call_failed(b, n, c);
        return type_value(b, t, n.span);
    }
    switch (c.callee.data) {
        .ident => |name| {
            if (b.paste) |pf| { // fn 的体里调了交过来的块
                if (b.find_local(name) == null) {
                    if (find_pasted(pf, name)) |pb| return paste_body(b, n, pf, pb, c.args);
                }
            }
            if (bound(b.x, name)) |v| { // 泛型的绑定（类型、编译期的值）不能调
                const what = if (v.* == .ty) "a type: build it with 'T{ … }' or convert with 'x as T'" else "a compile-time value, not a function";
                rep(b, "S011", c.callee.span, $"'{name}' is {what}");
                return call_failed(b, n, c);
            }
            if (b.find_local(name) != null or has_outer(b, name)) return call_value(b, n, check(b, c.callee, null), c.args); // 调一个值：Fn / *fn
            // 类型里不带 self 的函数先找（类型自己的名字，里层盖住外层）：Math(T) 里的 dot 调的是这个实例的，不是模块里同名的；
            // 带 self 的方法照旧排在模块后面（方法里直接写 close(fd) 是模块里的 C 函数，不是同名的方法 self.close(f)）
            if (type_fn_call(b, n, c, name, false)) |e| return e;
            const s = lookup(b.x.c, name, b.at(c.callee.span));
            if (s == null) {
                if (type_fn_call(b, n, c, name, true)) |e| return e; // 类型里带 self 的方法：在它的方法里直接写名字（参数全写）
                if (name.starts_with("await_")) {
                    if (named_wait(b, n, c, name)) |e| return e;
                }
                if (b.tt().builtin(name) != null) { // u32(x)：内建的类型不能调，转换写 as
                    rep(b, "S011", c.callee.span, $"'{name}' is a type: convert with 'x as {name}'");
                    return call_failed(b, n, c);
                }
                rep(b, "S001", c.callee.span, $"unknown function '{name}'");
                return call_failed(b, n, c);
            }
            if (s.kind == .global) {
                resolve(b.x.c, s);
                return call_value(b, n, check(b, c.callee, null), c.args); // 全局的 *fn / Fn（分派表这类）：调它的值
            }
            if (s.kind == .type) {
                rep(b, "S011", c.callee.span, $"'{name}' is a type; initialize it with '{name}{{ … }}'");
                return call_failed(b, n, c);
            }
            if (s.kind != .fn_) { // 模块、import 进来的名字这些
                rep(b, "S011", c.callee.span, $"'{name}' isn't a function");
                return call_failed(b, n, c);
            }
            resolve(b.x.c, s);
            if (s.generic) return generic_call(b, n, s.decl.!.data.fn_decl, s.owner, null, c, null);
            const func = s.func;
            if (func == null) return call_failed(b, n, c);
            return call_direct(b, n, func, null, c);
        },
        .field => |f| {
            if (module_named(b.ctx(), f.base)) |m| { // geo.area(…)
                const s = module_member(b.x, m, f.base, f.name, f.name_span, false);
                if (s == null) return call_failed(b, n, c);
                if (s.kind == .type) {
                    rep(b, "S011", c.callee.span, $"'{f.name}' is a type; initialize it with '{n_text(b, f.base.span)}.{f.name}{{ … }}'");
                    return call_failed(b, n, c);
                }
                if (s.kind != .fn_) {
                    rep(b, "S011", c.callee.span, $"this is not a function, so it can't be called");
                    return call_failed(b, n, c);
                }
                if (s.generic) return generic_call(b, n, s.decl.!.data.fn_decl, s.owner, null, c, null);
                const func = s.func;
                if (func == null) return call_failed(b, n, c);
                return call_direct(b, n, func, null, c);
            }
            if (as_type_name(b.ctx(), f.base)) |t| { // Vec2.len(…)：类型上的函数，self 也要自己传；Shape.area(&x)：接口的方法对具体的类型调
                if (t.data == .interface_) return iface_static_call(b, n, t.data.interface_, f, c);
                if (t.named()) |nd| {
                    if (nd.generic_fns.get(f.name)) |gf| return generic_call(b, n, gf, nd.unit, t, c, null);
                }
                const func = (if (t.named() != null) method_of(b.x.c.w, t, f.name) else null);
                if (func == null) {
                    if (!is_err(t)) rep(b, "S012", f.name_span, $"'{tname(b, t)}' has no function '{f.name}'"); // 类型报过错的不再连带
                    return call_failed(b, n, c);
                }
                return call_direct(b, n, func, null, c);
            }
            const base = field_base(b, c.callee, f);
            if (is_err(base.ty)) return call_failed(b, n, c);
            if (base.ty.data == .interface_) return iface_method_call(b, n, base.ty, base, f, c); // 经函数表调
            if (base.ty.data == .pointer and !base.ty.data.pointer.many and base.ty.data.pointer.elem.data == .interface_) {
                const iv = base.ty.data.pointer.elem;
                return iface_method_call(b, n, iv, mk_at(b, iv, base.span, .{ .deref = base }), f, c);
            }
            var t = base.ty;
            if (t.data == .pointer and !t.data.pointer.many) t = t.data.pointer.elem;
            const nd0 = t.named();
            if (nd0 != null and nd0.!.generic_fns.get(f.name) != null) { // 泛型的方法：x 是 self（自动取地址同普通方法）
                const nd = nd0.!;
                const gf = nd.generic_fns.get(f.name).!;
                if (nd.unit != b.x.c.unit and !gf.is_pub) {
                    not_pub(b, c.callee.span, fmt.alloc_print(b.al(), $"{nd.display}.{f.name}").!, nd.unit, gf.name_span);
                    return call_failed(b, n, c);
                }
                const no_self = gf.params.len == 0 or gf.params[0].is_comptime or is_type_kw(gf.params[0].ty) or has_infer(gf.params[0].ty);
                if (no_self) {
                    rep(b, "S012", c.callee.span, $"'{nd.display}.{f.name}' has no self parameter; call it as '{nd.display}.{f.name}(…)'");
                    return call_failed(b, n, c);
                }
                const self_t = resolve_type(Ctx.in_type(b.x.c.w, t), gf.params[0].ty);
                const self_arg = self_value(b, base, self_t, t, f.name_span, f.name);
                if (self_arg == null) return call_failed(b, n, c);
                return generic_call(b, n, gf, nd.unit, t, c, self_arg);
            }
            var found: ?*hir.Function = if (nd0 != null) method_of(b.x.c.w, t, f.name) else null;
            if (found == null) found = default_for(b, t, f.name); // 接口的默认实现（在默认实现里、或者 where 约束了这个类型）
            if (found == null and (nd0 == null or flags_enum(base.ty))) { // 内建的类型（切片、数组、字符串）：std 给它挂的方法，接收者当第一个实参
                if (call_builtin_method(b, n, c, base, f.base.span, f.name)) |result| return result;
            }
            const func = found;
            if (func == null) {
                if (t.data == .struct_ and t.data.struct_.field_index(f.name) != null) return call_value(b, n, field(b, c.callee, f, null), c.args); // 字段是 Fn / *fn
                // 切片上的方法来自 std（std.core.text.str、std.core.collections.slice）：程序一个 std.core 的模块都没 import 时它们不在
                const no_std = (base.ty.data == .slice and std_decl(b.x.c.w, "std.core.collections.slice", "contains") == null) or
                    ((base.ty.data == .int or base.ty.data == .float) and !base.ty.is_untyped() and std_decl(b.x.c.w, "std.core.math.num", "clamp") == null);
                const hint = if (no_std) " (methods on numbers, slices and strings come from std: import any std.core module)" else "";
                rep(b, "S012", f.name_span, $"{tname(b, base.ty)} has no method '{f.name}'{hint}");
                return call_failed(b, n, c);
            }
            const sig = func.ty;
            if (sig == null) return call_failed(b, n, c);
            if (sig.data.function.params.len == 0) {
                rep(b, "S012", f.name_span, $"'{tname(b, t)}.{f.name}' has no self parameter; call it as '{tname(b, t)}.{f.name}(…)'");
                return call_failed(b, n, c);
            }
            if (f.name == "deinit" or func.releases) { // x.deinit()、@releases 的方法（t.join()）：S106 不管它了
                if (base.data == .local) base.data.local.released = true;
            }
            const self_arg = self_value(b, base, sig.data.function.params[0], t, f.name_span, f.name);
            if (self_arg == null) return call_failed(b, n, c);
            return call_direct(b, n, func, self_arg, c);
        },
        .enum_lit => |name| { // .make(…)：声明字面量，期望的类型里的函数（syntax.md 第 5.4 节）
            const func = decl_fn(b, c.callee, name, expected);
            if (func == null) return call_failed(b, n, c);
            return call_direct(b, n, func, null, c);
        },
        else => return call_value(b, n, check(b, c.callee, null), c.args), // f(x)：Fn / *fn 的值
    }
}

// 类型里按名字调的函数（从正在查的类型往外一层层找）：with_self 为假时只找不带 self 的，为真时只找带 self 的；没有给 null
fn type_fn_call(b: *Body, n: *ast.Node, c: ast.Call, name: []const u8, with_self: bool) ?*hir.Expr {
    var tp = b.x.owner;
    while (tp) |t| {
        const nd = t.named();
        if (nd == null) break;
        if (method_of(b.x.c.w, t, name)) |mf| {
            if (has_self(mf.decl) == with_self) return call_direct(b, n, mf, null, c);
        }
        if (nd.generic_fns.get(name)) |gf| {
            if (has_self(gf) == with_self) return generic_call(b, n, gf, nd.unit, t, c, null);
        }
        tp = nd.outer;
    }
    return null;
}

// 普通方法调用与成员判断共用接收者转换、字符串优先级和泛型实参推断。
pub fn call_builtin_method(b: *Body, n: *ast.Node, c: ast.Call, base: *hir.Expr, span: ast.Span, name: []const u8) ?*hir.Expr {
    const recv = builtin_receiver(b, base, span);
    if (recv == null) return null;
    const s = builtin_method(b, recv.ty, name);
    if (s == null) return null;
    if (s.generic) return generic_call(b, n, s.decl.!.data.fn_decl, s.owner, null, c, recv);
    const sf = s.func;
    if (sf == null) return call_failed(b, n, c);
    const ssig = sf.ty;
    if (ssig == null) return call_failed(b, n, c);
    if (ssig.data.function.params.len == 0) return call_failed(b, n, c);
    return call_direct(b, n, sf, coerce(b, recv, ssig.data.function.params[0]), c);
}

// 内建类型的方法的接收者：切片原样；指向数组的指针、能取地址的数组变成整个数组的切片；别的不是
pub fn builtin_receiver(b: *Body, base: *hir.Expr, at: ast.Span) ?*hir.Expr {
    const tt = b.tt();
    switch (base.ty.data) {
        .slice => return base,
        .enum_ => return if (flags_enum(base.ty)) base else null,
        .int, .float => return if (base.ty.is_untyped()) null else base, // 数：x.clamp(lo, hi)（没定类型的字面量先写 as）
        .pointer => |p| {
            if (p.many or p.elem.data != .array) return null;
            return coerce(b, base, tt.slice(p.elem.data.array.elem, p.is_const));
        },
        .array => |a| {
            if (!is_place(base)) return null;
            const ptr = addr_of(b, base, at);
            return coerce(b, ptr, tt.slice(a.elem, ptr.ty.data.pointer.is_const));
        },
        else => return null,
    }
}

// 内建类型的方法（syntax.md 第 8 节：s.trim()、xs.contains(x)、x.clamp(lo, hi)；只来自 std 固定的模块，用户不能加）：
// 字节的切片先找 std.core.text.str（按字符串的意思）、再找 std.core.collections.slice，别的切片只找后者；整数、浮点找 std.core.math.num；要是 pub 的函数
pub fn builtin_method(b: *Body, recv: *Type, name: []const u8) ?*Symbol {
    const flags = flags_enum(recv);
    if (flags and name != "has_all" and name != "has_any") return null;
    if (flags or recv.data == .int or recv.data == .float) {
        const s = std_decl(b.x.c.w, "std.core.math.num", name);
        if (s == null) return null;
        return if (s.kind == .fn_ and s.is_pub) s else null;
    }
    if (recv.data != .slice) return null;
    const e = recv.data.slice.elem;
    const bytes = e.data == .int and e.data.int.bits == 8 and !e.data.int.is_signed;
    const mods = [_][]const u8{ "std.core.text.str", "std.core.collections.slice" };
    for mod in mods {
        if (!bytes and mod == "std.core.text.str") continue;
        const s = std_decl(b.x.c.w, mod, name);
        if (s == null) continue;
        if (s.kind == .fn_ and s.is_pub) return s;
    }
    return null;
}

// recv.name(args…)：按名字调方法（self 自动取地址同 x.f()），给 for 的迭代器、查询用；没有这个方法报 S012、给 null
pub fn method_call(b: *Body, recv: *hir.Expr, name: []const u8, args: []const *hir.Expr, at: ast.Span) ?*hir.Expr {
    var t = recv.ty;
    if (t.data == .pointer and !t.data.pointer.many) t = t.data.pointer.elem;
    const func = method_of(b.x.c.w, t, name);
    const sig: ?*Type = if (func != null) func.!.ty else null;
    if (sig == null or sig.!.data.function.params.len == 0) {
        rep(b, "S012", at, $"{tname(b, recv.ty)} has no method '{name}'");
        return null;
    }
    note_first_call(b, func.!, at);
    const ps = sig.!.data.function.params;
    const self = self_value(b, recv, ps[0], t, at, name);
    if (self == null) return null;
    var all: List(*hir.Expr) = .{};
    all.push(b.al(), self).!;
    for a, i in args, [0..) {
        if (i + 1 < ps.len) all.push(b.al(), coerce(b, a, ps[i + 1])).!;
    }
    return mk(b, sig.!.data.function.ret, at, .{ .call = .{ .callee = func.!, .args = all.to_owned_slice(b.al()).! } });
}

// 泛型类型实例的方法第一次在哪里调、谁调的（方法体里报错时附注指到这里，再一层层往外：note_made_chain）
fn note_first_call(b: *Body, func: *hir.Function, at: ast.Span) void {
    if (func.owner == null or b.x.c.w.first_call.contains(func)) return;
    b.x.c.w.first_call.put(b.al(), func, b.at(at)).!;
    if (func.made_in == null) func.made_in = b.func;
}

// S017：不是 pub 的，附注指到声明
fn not_pub(b: *Body, at: ast.Span, display: []const u8, unit: u32, decl: ast.Span) void {
    rep(b, "S017", at, $"'{display}' is not pub");
    b.x.c.note(.{ .unit, .begin = decl.begin, .end = decl.end }, "declared here");
}

fn has_self(d: *const ast.FnDecl) bool {
    return d.params.len != 0 and d.params[0].name == "self";
}

// 方法、运算符的 self（what 是报错里的名字）：要 T 给值（经指针的解一层），要 *T / *const T 自动取地址（要能取、要改时要能改）；
// 参数不是 self 的形式返回空（调用处报）；取不了地址、不能改报错返回空（同 C++ 的 self_arg）
pub fn self_value(b: *Body, base: *hir.Expr, self_t: *Type, t: *Type, at: ast.Span, what: []const u8) ?*hir.Expr {
    if (self_t == t) return if (base.ty.data == .pointer) mk_at(b, t, base.span, .{ .deref = base }) else base;
    if (self_t.data != .pointer) return null;
    const sp = self_t.data.pointer;
    if (sp.elem != t or sp.many) return null;
    const shown = if (t.named()) |nt| nt.display else tname(b, t);
    if (base.ty.data == .pointer) {
        if (base.ty.data.pointer.is_const and !sp.is_const) {
            rep(b, "S009", at, $"'{what}' takes *{shown} but this is a *const pointer");
            return null;
        }
        return coerce(b, base, self_t);
    }
    if (!is_place(base)) {
        rep(b, "S016", at, $"'{what}' takes a pointer to self; store the value in a variable first");
        return null;
    }
    if (!sp.is_const and !is_mutable(base)) {
        rep(b, "S009", at, $"'{what}' changes self (takes *{shown}); declare the variable with 'var'");
        return null;
    }
    if (unaligned_place(base)) {
        rep(b, "S016", at, $"'{what}' takes a pointer to self, and a field of a '@layout(.packed)' struct may be unaligned; copy it into a variable first");
        return null;
    }
    if (base.data == .local) base.data.local.used = true;
    return mk_at(b, self_t, base.span, .{ .addr_of = base });
}

// 直接调一个函数：fn 带回调、表达式 lambda 时贴进来，别的照普通的调
pub fn call_direct(b: *Body, n: *ast.Node, func: *hir.Function, self_arg: ?*hir.Expr, c: ast.Call) *hir.Expr {
    if (func.owner != null and func.unit != b.x.c.unit and !func.decl.is_pub) { // 别的模块里类型的方法：要是 pub 的
        not_pub(b, c.callee.span, func.display, func.unit, func.decl.name_span);
        return error_expr(b, n.span);
    }
    deprecated_use(b.x.c, deprecated_in(func.decl.attrs), func.decl.name, b.at(c.callee.span));
    const self_n: usize = if (self_arg != null) 1 else 0;
    if (wants_paste(b, func)) return paste_call(b, n, func, self_arg, c, &.{});
    return call_fn(b, n, func, self_arg, c.args, self_n);
}

// 调一个定了签名的函数：实参落到参数的类型上，少给的尾巴上的参数用默认值（在调用处补上），extern fn 的 ... 照 C 的默认提升
fn call_fn(b: *Body, n: *ast.Node, func: *hir.Function, self_arg: ?*hir.Expr, args: []*ast.Node, first: usize) *hir.Expr {
    const sig = func.ty;
    if (sig == null) return error_expr(b, n.span);
    note_first_call(b, func, n.span);
    const params = sig.data.function.params;
    // 编译期的参数、类型参数的函数按泛型调（generic_call 造实例）；走到这里的是经值、经接口这类拿不到实参的调法
    var ct_param = func.comptime_only;
    for p in func.decl.params { ct_param = ct_param or p.is_comptime or is_type_kw(p.ty); }
    if (ct_param) {
        rep(b, "S005", n.span, $"'{func.display}' takes compile-time arguments: call it by its name ('{func.decl.name}(…)'), not through a value");
        for x in args { mark_used_in(b, x); }
        return error_expr(b, n.span);
    }
    const want = params.len - first;
    var need = want;
    while (need > 0 and need + first - 1 < func.decl.params.len and func.decl.params[need + first - 1].value != null) need -= 1;
    if ((args.len > want and !func.variadic) or args.len < need) {
        const range = if (need == want) fmt.alloc_print(b.al(), $"{want}").! else fmt.alloc_print(b.al(), $"{need} to {want}").!;
        const more = if (func.variadic) " or more" else "";
        const plural = if (want == 1) "" else "s";
        rep(b, "S010", n.span, $"'{func.display}' takes {range}{more} argument{plural}, got {args.len}");
        return error_expr(b, n.span);
    }
    var out: List(*hir.Expr) = .{};
    if (self_arg != null) out.push(b.al(), self_arg).!;
    for a, i in args, [0..) {
        if (first + i >= params.len) { // extern fn 的 ... 部分
            out.push(b.al(), c_vararg(b, a)).!;
            continue;
        }
        out.push(b.al(), expr(b, a, params[first + i])).!;
    }
    for i in [first + args.len .. params.len) {
        const d = call_default(b, func, i, i, n.span);
        if (d == null) return error_expr(b, n.span); // 默认值报过错
        out.push(b.al(), d).!;
    }
    return mk(b, sig.data.function.ret, n.span, .{ .call = .{ .callee = func, .args = out.to_owned_slice(b.al()).! } });
}

// 交给 C 的 ... 的实参：照 C 的默认提升（不到 32 位的整数和 bool 变 i32 / u32、f32 变 f64、没写类型的整数是 i32、浮点是 f64；
// f16 / bf16 也变 f64（自己定的：C 里 _Float16 不提升，但 printf 这些只认 double，提了才对得上）、f80 / f128 照原样）；
// 只收数和指针（结构体、切片这些经 ... 传不对，syntax.md 第 17.2 节）
fn c_vararg(b: *Body, n: *ast.Node) *hir.Expr {
    const tt = b.tt();
    const e = check(b, n, null);
    const t = e.ty;
    if (is_err(t)) return e;
    if (t.data == .untyped_int) return coerce(b, e, tt.int_t(32, true, false));
    if (t.data == .untyped_float) return coerce(b, e, tt.f64_t());
    if (t.data == .bool_) return mk(b, tt.int_t(32, true, false), n.span, .{ .cast = .{ .kind = .bool_to_int, .value = e } });
    if (t.data == .float) return if (t.data.float.widens_to(.f64) and t.data.float != .f64) mk(b, tt.f64_t(), n.span, .{ .cast = .{ .kind = .float_resize, .value = e } }) else e;
    const it: ?*Type = if (t.is_int()) t else if (t.data == .enum_) t.data.enum_.tag else null;
    if (it != null) {
        const bits = it.data.int.bits;
        if (bits < 32) return mk(b, tt.int_t(32, it.data.int.is_signed, false), n.span, .{ .cast = .{ .kind = .int_resize, .value = e } });
        if (bits == 32 or bits == 64) return e;
    }
    if (t.data == .pointer or (t.data == .optional and t.data.optional.data == .pointer)) return e;
    if (types.is_string(t)) { // "…" 给 %s：字面量本来就以 0 结尾，传它的指针
        if (e.data == .str) return mk(b, tt.pointer(tt.u8_t(), true, true, false), n.span, .{ .cast = .{ .kind = .slice_ptr, .value = e } });
        rep(b, "S002", n.span, $"a slice can't go through '...'; pass a 0-terminated pointer (a string literal, or 'mem.dupe_z(a, s)')");
        return error_expr(b, n.span);
    }
    rep(b, "S002", n.span, $"only numbers and pointers go through a C function's '...', found {tname(b, t)}");
    return error_expr(b, n.span);
}

// 调用处补上没写的参数（syntax.md 第 4 节）：#src() 给调用处的位置和调用方的函数（同 C# 的 CallerLineNumber），
// 别的是签名里查好的；ri 是运行时参数的下标、di 是声明里的下标
fn call_default(b: *Body, func: *hir.Function, ri: usize, di: usize, at: ast.Span) ?*hir.Expr {
    const dv = func.decl.params[di].value;
    if (dv == null) return null;
    if (is_src_call(dv)) return src_value(b, at);
    return if (ri < func.defaults.len) func.defaults[ri] else null;
}

// ---------------------------------------------------------------- 泛型函数的调用和实例（syntax.md 第 12 节）

// $T 这些推断变量（按第一次出现的先后）
pub fn infer_vars(n0: ?*ast.Node, out: *List([]const u8), a: mem.Allocator) void {
    const n = n0;
    if (n == null) return;
    switch (n.data) {
        .infer_type => |name| {
            if (!out.items.contains(name)) out.push(a, name).!;
        },
        .ptr_type => |p| infer_vars(p.elem, out, a),
        .slice_type => |s| infer_vars(s.elem, out, a),
        .array_type => |x| infer_vars(x.elem, out, a),
        .optional_type, .error_enum_type => |e| infer_vars(e, out, a),
        .error_union_type => |u| infer_vars(u.payload, out, a),
        .call => |c| {
            for x in c.args { infer_vars(x, out, a); }
        },
        .builtin_call => |c| {
            for x in c.args { infer_vars(x, out, a); }
        },
        .fn_type => |ft| {
            for x in ft.params { infer_vars(x, out, a); }
            infer_vars(ft.ret, out, a);
        },
        else => {},
    }
}

// 推断：参数的类型模式（$T、*T、[]T、?T、[N]T、List($T)、Fn(A) $R、#Vector($N, $T)、#Matrix($R, $C, $T)）对上实参的类型，绑还没绑的推断变量
pub fn infer(b: *Body, pat0: ?*ast.Node, t: *Type, env: *hir.Env, vars: []const []const u8) void {
    const pat = pat0;
    if (pat == null) return;
    if (is_err(t) or t.is_untyped()) return;
    switch (pat.data) {
        .infer_type, .ident => {
            const name = if (pat.data == .infer_type) pat.data.infer_type else pat.data.ident;
            if (vars.contains(name) and !env.contains(name)) env.put(b.al(), name, .{ .ty = t }).!;
        },
        .ptr_type => |p| {
            if (t.data == .pointer) {
                infer(b, p.elem, t.data.pointer.elem, env, vars);
            } else if (t.data == .closure and p.elem.data == .fn_type) {
                infer(b, p.elem, t, env, vars); // *fn (…) 对上具名函数（先当 Fn 查的）
            }
        },
        .slice_type => |s| switch (t.data) {
            .slice => |x| infer(b, s.elem, x.elem, env, vars),
            .array => |x| infer(b, s.elem, x.elem, env, vars),
            .pointer => |x| {
                if (x.elem.data == .array) infer(b, s.elem, x.elem.data.array.elem, env, vars);
            },
            else => {},
        },
        .array_type => |x| {
            if (t.data == .array) infer(b, x.elem, t.data.array.elem, env, vars);
        },
        .error_enum_type => |e| if (t.error_base) |base| infer(b, e, base, env, vars),
        .optional_type => |e| infer(b, e, if (t.data == .optional) t.data.optional else t, env, vars),
        .fn_type => |ft| { // Fn(A) $R 对上 Fn(i32) u8：参数、结果按位置
            if (t.data != .closure) return;
            const sig = t.data.closure.data.function;
            for p, i in ft.params, [0..) {
                if (i < sig.params.len) infer(b, p, sig.params[i], env, vars);
            }
            infer(b, ft.ret, sig.ret, env, vars);
        },
        .builtin_call => |c| { // #Vector($N, $T)、#Matrix($R, $C, $T)：分量的个数绑成编译期的 usize，元素绑成类型
            if (t.data != .vector) return;
            const v = t.data.vector;
            const matrix = c.name == "Matrix";
            if ((c.name != "Vector" and !matrix) or matrix != (v.rows > 0)) return;
            const dims: usize = if (matrix) 2 else 1;
            if (c.args.len != dims + 1) return;
            const lens = if (matrix) [2]u32{ v.rows, v.len / v.rows } else [2]u32{ v.len, 1 };
            for i in [0..dims) {
                const arg = c.args[i];
                if (arg.data != .infer_type) continue; // 写的是常量、已经绑了的名字：造实例时照常查
                const name = arg.data.infer_type;
                if (vars.contains(name) and !env.contains(name)) env.put(b.al(), name, .{ .int = .{ .v = lens[i] as i128, .ty = b.tt().usize_t() } }).!;
            }
            infer(b, c.args[dims], v.elem, env, vars);
        },
        .call => |c| { // List($T)：实参是同一个构造器的实例，按位置对它的绑定
            const nd = t.named();
            if (nd == null) return;
            const ctor = nd.ctor;
            if (ctor == null) return;
            const te = nd.env;
            if (te == null) return;
            for a, i in c.args, [0..) {
                if (i >= ctor.params.len) break;
                const v = te.get(ctor.params[i].name);
                if (v == null) continue;
                if (v == .ty) infer(b, a, v.ty, env, vars);
            }
        },
        else => {},
    }
}

// 泛型函数的调用：实参在这里查（字面量不落地、.{ … } 和 lambda 等实例的参数类型定了再查），推断和实例在模板所在的模块里；
// owner 是泛型方法所在的类型，self_arg 是 x.f() 的 x
fn generic_call(b: *Body, n: *ast.Node, f: *ast.FnDecl, unit: u32, owner: ?*Type, c: ast.Call, self_arg: ?*hir.Expr, wait_name: []const u8 = "") *hir.Expr {
    const w = b.x.c.w;
    const first: usize = if (self_arg != null) 1 else 0;
    if (c.args.len + first > f.params.len) {
        rep(b, "S010", n.span, $"'{f.name}' takes {f.params.len - first} arguments, got {c.args.len}");
        return error_expr(b, n.span);
    }
    const m = &w.mods[unit];
    // 模板的绑定：所在类型实例的，加上前面已经给了的类型参数、编译期参数（mem.dupe(a, []const u8, &.{ x })：xs 的类型 []const T 知道了，
    // &.{ … } 照它查）
    const tpl_env = mem.create(b.al(), hir.Env).!;
    tpl_env.* = .{};
    if (owner != null) {
        if (owner.named().!.env) |te| {
            var it = te.iter();
            while (it.next()) |e| tpl_env.put(b.al(), e.key, e.value).!;
        }
    }
    const tpl = Ctx{ .c = m, .owner, .env = tpl_env };
    const np = f.params.len;
    const checked = mem.alloc(b.al(), ?*hir.Expr, np).!;
    const fixed = mem.alloc(b.al(), ?hir.Value, np).!;
    const lams = mem.alloc(b.al(), ?*ast.Node, np).!; // lambda 实参：推 Fn(T) $R 的 $R 时试查它的体
    const recheck = mem.alloc(b.al(), bool, np).!; // 只拿来推断、实例定了再照参数的类型重新查的实参
    for i in [0..np) {
        checked[i] = null;
        fixed[i] = null;
        lams[i] = null;
        recheck[i] = false;
    }
    if (self_arg != null) checked[0] = self_arg;
    for a, k in c.args, [0..) {
        const i = k + first;
        const p = f.params[i];
        if (is_type_kw(p.ty)) {
            fixed[i] = .{ .ty = resolve_type(b.ctx(), a) };
            tpl_env.put(b.al(), p.name, fixed[i].!).!;
            continue;
        }
        if (a.data == .lambda) lams[i] = a;
        // 参数的类型不靠推断：照它查实参（.{ … }、.red、null 要它落地）；类型里用到别的编译期参数解析不了时不给（报的错退回去）
        var want: ?*Type = null;
        if (!has_infer(p.ty) and (p.is_comptime or a.data != .lambda)) {
            const mark = w.mark();
            const t = resolve_type(tpl, p.ty);
            if (w.errors != mark.errors or is_err(t)) w.rewind(mark) else want = t;
        }
        if (p.is_comptime) {
            const e = ct_value(b, check(b, a, want));
            switch (e.data) {
                .int => |v| fixed[i] = .{ .int = .{ .v = v as i128, .ty = e.ty } },
                .bool_ => |v| fixed[i] = .{ .bool_ = v },
                .str => |v| fixed[i] = .{ .str = .{ .text = v, .at = e.span } },
                else => {
                    if (is_err(e.ty)) return error_expr(b, n.span);
                    if (!(is_constant(e) and const_key(b.al(), e) != null)) {
                        rep(b, "S019", a.span, $"a comptime argument must be a compile-time integer, bool, string, or a struct / array built from them");
                        return error_expr(b, n.span);
                    }
                    fixed[i] = .{ .expr = e }; // 常量的结构体、数组：按渲染出的键分实例
                },
            }
            tpl_env.put(b.al(), p.name, fixed[i].!).!;
            continue;
        }
        if (want) |t| {
            checked[i] = check(b, a, t);
        } else if ((a.data != .anon_init or p.ty.!.data == .infer_type) and a.data != .enum_lit and a.data != .null_lit and a.data != .lambda) {
            const e = check(b, a, null); // 参数就是 $T 时 .{ … } 自己定类型（元组、编译器造的结构体）
            checked[i] = e;
            // 具名函数交给函数类型的参数（less: *fn (*const T, *const T) bool）：没有期望的类型时它是 Fn，只拿来推断，
            // 实例定了再照参数的类型重新查（*fn 的就是它的地址）
            if (e.data == .make_closure and (a.data == .ident or a.data == .field) and p.ty.!.data != .infer_type) recheck[i] = true;
        }
    }
    if (wait_name.len != 0 and !wait_args(b, wait_name, checked[^1], c.args[^1].span)) return error_expr(b, n.span);
    const inst = fn_instance(b, m, f, owner, fixed, checked, lams, n.span);
    if (inst == null) return error_expr(b, n.span);
    const sig = inst.ty;
    if (sig == null) return error_expr(b, n.span);
    if (sig.data.function.ret.data == .meta) return type_fn_result(b, inst, n.span);
    if (wants_paste(b, inst)) {
        var pre: List(?*hir.Expr) = .{};
        for p, i in f.params, [0..) {
            if (!compile_time_param(p)) pre.push(b.al(), if (i < first or recheck[i]) null else checked[i]).!;
        }
        const exit_value: *hir.Expr = paste_call(b, n, inst, self_arg, c, pre.items);
        pre.deinit(b.al());
        return exit_value;
    }
    var args: List(*hir.Expr) = .{};
    var rt: usize = 0; // 实例里第几个运行时参数（编译期的不传）
    for p, i in f.params, [0..) {
        if (compile_time_param(p)) continue;
        const pt = sig.data.function.params[rt];
        if (checked[i] != null and !recheck[i]) {
            args.push(b.al(), coerce(b, checked[i].!, pt)).!;
        } else if (i >= first and i - first < c.args.len) {
            args.push(b.al(), expr(b, c.args[i - first], pt)).!;
        } else if (p.value != null) {
            const d = call_default(b, inst, rt, i, n.span);
            if (d == null) return error_expr(b, n.span); // 默认值报过错
            args.push(b.al(), d).!;
        } else {
            rep(b, "S010", n.span, $"'{f.name}' needs an argument for '{p.name}'");
            return error_expr(b, n.span);
        }
        rt += 1;
    }
    if (args.items.len == 0) {
        if (constant_inline(b, inst)) |k| {
            index_callee(b, c, inst); // 折成常量：没有调用的 HIR
            return k;
        }
    }
    return mk(b, sig.data.function.ret, n.span, .{ .call = .{ .callee = inst, .args = args.to_owned_slice(b.al()).! } });
}

// 没有运行时实参的 fn 实例、体走下去就是 return 一个常量（simd.has("sse2") 在 --cpu 的档里）：调用处直接是这个常量，
// #is_constant、编译期就知道条件的 if / switch（包括提前 return 的写法）都认（不然要等 LLVM 内联完才折掉）。
// 实例的体这时查（只查这种小的：几句以内）
fn constant_inline(b: *Body, inst: *hir.Function) ?*hir.Expr {
    if (!inst.inline_always or inst.decl.body == null) return null;
    const fb = inst.decl.body.!;
    if (fb.data != .block or fb.data.block.stmts.len > 4) return null;
    if (!ensure_body(b.x.c.w, inst)) return null;
    const body = inst.body;
    if (body == null) return null;
    const v = sole_return(body.stmts.items);
    if (v == null) return null;
    return if (is_constant(v)) v else null;
}

// 体走下去只有一句 return：它的值。编译期就知道条件的 if / switch（查的时候换成了 if (true) { 走到的那支 }）照走进去，
// 空的跳过；有别的语句是 null
fn sole_return(stmts: []*hir.Stmt) ?*hir.Expr {
    for s in stmts {
        if (empty_stmt(s)) continue;
        return returned(s);
    }
    return null;
}

fn returned(s: *hir.Stmt) ?*hir.Expr {
    switch (s.data) {
        .return_ => |r| return r.value,
        .block => |blk| return sole_return(blk.stmts.items),
        .if_ => |i| {
            if (i.otherwise != null or !(i.cond.data == .bool_ and i.cond.data.bool_)) return null;
            return returned(i.then);
        },
        else => return null,
    }
}

fn empty_stmt(s: *const hir.Stmt) bool {
    switch (s.data) {
        .block => |blk| {
            for x in blk.stmts.items {
                if (!empty_stmt(x)) return false;
            }
            return true;
        },
        .if_ => |i| return i.otherwise == null and i.cond.data == .bool_ and i.cond.data.bool_ and empty_stmt(i.then),
        else => return false,
    }
}

// lambda 实参的体按参数的类型试查一遍，拿它的类型（推 Fn(T) $R 的 $R）：报的错、顺带造的 lambda 都不留
// （造出来的泛型实例留着：实例的缓存记着它）
fn lambda_body_type(b: *Body, lam: ast.Lambda, ps: []const *Type) ?*Type {
    const body = lam.body;
    if (body == null) return null;
    if (body.data == .block or lam.params.len != ps.len) return null;
    const w = b.x.c.w;
    const mark = w.mark();
    const fns = w.functions.items.len;
    b.push_scope();
    for lp, i in lam.params, [0..) {
        const cap = lp.pattern;
        if (cap.destructure or cap.name == "_") continue;
        b.names.push(b.al(), .{ .name = cap.name, .local = hidden_local(b, cap.name, ps[i], cap.span) }).!;
    }
    const v = check(b, body, null);
    b.pop_scope();
    w.rewind(mark);
    if (b.func) |of| {
        const pre = fmt.alloc_print(b.al(), $"{of.symbol}.").!;
        var k = fns;
        for x in w.functions.items[fns..] {
            if (x.symbol.starts_with(pre)) continue;
            w.functions.items[k] = x;
            k += 1;
        }
        w.functions.items = w.functions.items[0..k];
    }
    if (is_err(v.ty) or v.ty.is_untyped()) return null;
    return v.ty;
}

// 类型函数的实例在检查时跑一遍（eval.bsl），得到类型；同一个实例只跑一次，各处拿到同一个类型；类型函数自己不生成
fn type_fn_result(b: *Body, inst: *hir.Function, at: ast.Span) *hir.Expr {
    if (inst.type_result) |t| return type_value(b, t, at);
    if (inst.ty.!.data.function.params.len != 0) {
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
    const t = if (r != null and r.!.data == .type_value) r.!.data.type_value else tt.error_t;
    inst.type_result = t;
    return type_value(b, t, at);
}

// Fn 的函数真正的签名：前面多一个上下文（不透明的指针）
pub fn with_ctx(b: *Body, sig: *Type) *Type {
    const tt = b.tt();
    const f = sig.data.function;
    var ps: List(*Type) = .{};
    ps.push(b.al(), tt.pointer(tt.u8_t(), true, false, false)).!;
    ps.append_slice(b.al(), f.params).!;
    const exit_value: *Type = tt.function(ps.items, f.ret);
    ps.deinit(b.al());
    return exit_value;
}

// 按绑定造（或者找到已经造过的）泛型函数的实例；在模板所在的模块 m 里
pub fn fn_instance(b: *Body, m: *Checker, f: *ast.FnDecl, owner: ?*Type, fixed: []?hir.Value, checked: []?*hir.Expr, lams: []?*ast.Node, at: ast.Span) ?*hir.Function {
    const a = b.al();
    const env = mem.create(a, hir.Env).!;
    env.* = .{};
    if (owner != null) {
        if (owner.named().!.env) |te| {
            var it = te.iter();
            while (it.next()) |e| env.put(a, e.key, e.value).!;
        }
    }
    var vars: List([]const u8) = .{};
    for p in f.params { infer_vars(p.ty, &vars, a); }
    const tpl = Ctx{ .c = m, .owner, .env };
    for p, i in f.params, [0..) {
        const v = fixed[i];
        if (v == null) continue;
        var x = v;
        if (x == .int) x = .{ .int = .{ .v = x.int.v, .ty = resolve_type(tpl, p.ty) } }; // 落到参数的类型上
        env.put(a, p.name, x).!;
    }
    for p, i in f.params, [0..) { // 按位置推；第一个实参推不出时后面写 T 的实参也能推
        if (checked[i]) |c| {
            infer(b, p.ty, c.ty, env, vars.items);
        } else if (fixed[i]) |v| {
            if (v == .expr) infer(b, p.ty, v.expr.ty, env, vars.items); // comptime s: $S：按常量的类型推
        }
    }
    // Fn(T) $R 的 $R：别的推出来以后，lambda 实参的体在调用处试着查一遍得到它的类型
    for p, i in f.params, [0..) {
        const ln = lams[i];
        if (ln == null) continue;
        const pt = p.ty;
        if (pt == null) continue;
        if (pt.data != .fn_type or !pt.data.fn_type.closure or pt.data.fn_type.ret == null) continue;
        const ft = pt.data.fn_type;
        var rv: List([]const u8) = .{};
        infer_vars(ft.ret, &rv, a);
        var known = true;
        for v in rv.items { known = known and env.contains(v); }
        if (known) { rv.deinit(a); continue; };
        const mark = m.w.mark();
        var ps: List(*Type) = .{};
        var ok = true;
        for q in ft.params {
            const qt = resolve_type(tpl, q);
            ok = ok and !is_err(qt);
            ps.push(a, qt).!;
        }
        ok = ok and m.w.errors == mark.errors;
        m.w.rewind(mark);
        if (!ok) { ps.deinit(a); rv.deinit(a); continue; };
        if (lambda_body_type(b, ln.data.lambda, ps.items)) |rt| infer(b, ft.ret, rt, env, vars.items);
        ps.deinit(a);
        rv.deinit(a);
    }
    // where T: Shape：在调用处查满足没有；记在实例上（T 没有的方法用接口的默认实现）
    var unbound = false;
    for v in vars.items { unbound = unbound or !env.contains(v); }
    var bounds: List(hir.Bound) = .{};
    for wi in f.where {
        if (unbound) break;
        const st = resolve_type(tpl, wi.subject);
        const it_t = resolve_type(tpl, wi.iface);
        if (it_t.data != .interface_) {
            if (!is_err(it_t)) m.err("S027", m.at(wi.iface.!.span), fmt.alloc_print(a, $"'where' needs an interface, found {tname(b, it_t)}").!);
            continue;
        }
        if (!is_err(st)) {
            if (satisfies(b, st, it_t.data.interface_)) |why| {
                rep(b, "S027", at, $"{why}");
                vars.deinit(a);
                return null;
            }
        }
        // where T: A + B：拼起来的接口里同名的方法用哪个的默认实现看不出来，报错
        for prev in bounds.items {
            if (prev.ty != st or prev.iface == it_t.data.interface_) continue;
            for mm in it_t.data.interface_.methods.items {
                if (prev.iface.method_index(mm.name) != null) {
                    m.err("S027", m.at(wi.iface.!.span), fmt.alloc_print(a, $"'{tname(b, st)}' is constrained by two interfaces that both have a method '{mm.name}': which default to use is unclear; drop one, or put the method in one interface that uses the other").!);
                }
            }
        }
        bounds.push(a, .{ .ty = st, .iface = it_t.data.interface_ }).!;
    }
    // 只在回调参数中出现的类型，按回调每次调用的实参推断（如 SIMD 尾部的宽度）。
    if (vars.items.len != 0) {
        var in_blocks: List([]const u8) = .{};
        var elsewhere: List([]const u8) = .{};
        for p in f.params {
            if (p.ty != null and p.ty.!.data == .fn_type and p.ty.!.data.fn_type.closure) {
                for q in p.ty.!.data.fn_type.params { infer_vars(q, &in_blocks, a); }
                infer_vars(p.ty.!.data.fn_type.ret, &elsewhere, a);
            } else {
                infer_vars(p.ty, &elsewhere, a);
            }
        }
        infer_vars(f.ret, &elsewhere, a);
        for v in in_blocks.items {
            if (!env.contains(v) and !elsewhere.items.contains(v)) env.put(a, v, .{ .ty = b.tt().per_paste() }).!;
        }
        elsewhere.deinit(a);
        in_blocks.deinit(a);
    }
    var key_args: List(hir.Value) = .{};
    for v in vars.items {
        const bound_v = env.get(v);
        if (bound_v == null) {
            var who: []const u8 = v;
            for p in f.params {
                var mine: List([]const u8) = .{};
                infer_vars(p.ty, &mine, a);
                if (mine.items.contains(v)) {
                    who = p.name;
                    mine.deinit(a);
                    break;
                }
                mine.deinit(a);
            }
            rep(b, "S026", at, $"can't infer the type of '{who}': give the literal a type, e.g. '3 as i32'");
            key_args.deinit(a);
            vars.deinit(a);
            return null;
        }
        key_args.push(a, bound_v).!;
    }
    for p in f.params {
        if (p.is_comptime or is_type_kw(p.ty)) key_args.push(a, env.get(p.name) orelse { key_args.deinit(a); vars.deinit(a); return null; }).!;
    }
    for k in key_args.items {
        if (k == .ty and types.has_error(k.ty)) { key_args.deinit(a); vars.deinit(a); return null; }; // 实参里带着报过错的类型：不造实例（错报过了）
    }
    const shown = args_text(a, key_args.items, false);
    const key_text = args_text(a, key_args.items, true);
    const fp: u64 = #int_from_ptr(f);
    const op: u64 = if (owner != null) #int_from_ptr(owner) else 0;
    const key = fmt.alloc_print(a, $"{fp}/{op}{key_text}").!;
    if (m.fn_instances.get(key)) |fn_| { const outcome: ?*hir.Function = fn_; key_args.deinit(a); vars.deinit(a); return outcome; };
    const func = new_function(Ctx{ .c = m, .owner, .env }, f, owner, true);
    if (key_args.items.len != 0) {
        func.symbol = fmt.alloc_print(a, $"{func.symbol}{key_text}").!;
        func.display = fmt.alloc_print(a, $"{func.display}{shown}").!;
    }
    func.site = b.at(at);
    func.made_in = b.func;
    func.bounds = bounds.to_owned_slice(a).!;
    m.fn_instances.put(a, key, func).!;
    const first_diag = m.w.diags.items.len;
    resolve_signature(m.w, func);
    if (m.w.diags.items.len > first_diag) { // 签名里的错也指到调用处
        m.w.note_since(first_diag, func.site, fmt.alloc_print(a, $"in the instance '{func.display}' made here").!);
        note_made_chain(m.w, first_diag, func);
    }
    const outcome: ?*hir.Function = func;
    key_args.deinit(a);
    vars.deinit(a);
    return outcome;
}

// ---------------------------------------------------------------- lambda、函数当值、调一个值（syntax.md 第 13 节）

// lambda 的体是单独的一段（单独的 Body），外层的局部变量经上下文拿：上下文的第 j 个字段是 captured[j] 的地址
pub const Frame = struct {
    ctx: ?*hir.Local, // 没有的是交给 *fn 的（C 的函数指针，不能捕获）
    ctx_type: ?*Type, // 上下文的结构体
    captured: List(*hir.Local) = .{},
    by_value: bool = false, // 查询当值的生成器：用到什么拷什么（上下文是按值传的结构体参数，字段就是值）
    boxed: bool = false, // #fn_box：只能用列出来的（一开始就在 captured 里，字段是拷来的值，改不了）
};

// 外层（写这个 lambda 的那些段）有没有叫 name 的局部变量
pub fn has_outer(b: *const Body, name: []const u8) bool {
    var p = b.parent;
    while (p) |o| {
        if (o.find_local(name) != null) return true;
        p = o.parent;
    }
    return false;
}

// 这一段自己作用域里有没有 l
fn owns(b: *const Body, l: *const hir.Local) bool {
    for e in b.names.items {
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
pub fn place_in(b: *Body, l: *hir.Local, span: ast.Span) *hir.Expr {
    if (owns(b, l) or b.frame == null) return local_ref(b, l, span);
    const fr = b.frame.!;
    const ctx = fr.ctx;
    if (ctx == null) {
        rep(b, "S002", span, $"this lambda is passed as a '*fn' (a C function pointer, no context), so it can't use '{l.name}'");
        return error_expr(b, span);
    }
    const st_info = fr.ctx_type.!.data.struct_;
    var j: usize = 0;
    while (j < fr.captured.items.len and fr.captured.items[j] != l) j += 1;
    if (fr.boxed) {
        if (j == fr.captured.items.len) {
            rep(b, "S002", span, $"#fn_box keeps only the values it lists; add '{l.name}' to its list");
            return error_expr(b, span);
        }
        const bc = mk(b, fr.ctx_type.!, span, .{ .deref = local_ref(b, ctx, span) });
        return mk(b, st_info.fields.items[j].ty, span, .{ .field = .{ .base = bc, .index = j as u32 } });
    }
    if (j == fr.captured.items.len) {
        fr.captured.push(b.al(), l).!;
        const ft = if (fr.by_value) l.ty else b.tt().pointer(l.ty, !l.is_mut, false, false);
        st_info.fields.push(b.al(), .{ .name = l.name, .ty = ft, .span = .{} }).!;
    }
    const pt = st_info.fields.items[j].ty;
    if (fr.by_value) return mk(b, pt, span, .{ .field = .{ .base = local_ref(b, ctx, span), .index = j as u32 } }); // 字段就是值
    const c = mk(b, fr.ctx_type.!, span, .{ .deref = local_ref(b, ctx, span) });
    const f = mk(b, pt, span, .{ .field = .{ .base = c, .index = j as u32 } });
    return mk(b, l.ty, span, .{ .deref = f });
}

// lambda 里要拆的参数（|.{ .x, .y }|）：参数是一个隐藏的局部变量，体的开头拆
const ParamPattern = struct { cap: *ast.Capture, local: *hir.Local };

// |x| …：一个单独的函数（名字是所在函数.l序号）+ 这一帧里的上下文；交给 *fn 的没有上下文、不能捕获
pub fn lambda(b: *Body, n: *ast.Node, lam: ast.Lambda, expected0: ?*Type) *hir.Expr {
    return lambda_with(b, n, lam, expected0, null, null);
}

// boxed：#fn_box 列出来的局部变量——上下文按值放它们（类型交给 box_ctx），结果的 make_closure 不带上下文，由 #fn_box 接上
fn lambda_with(b: *Body, n: *ast.Node, lam: ast.Lambda, expected0: ?*Type, boxed: ?[]const *hir.Local, box_ctx: ?**Type) *hir.Expr {
    const found_expected = expected0;
    if (found_expected == null) {
        rep(b, "S006", n.span, $"a lambda needs to know its function type here: give the variable a type ('Fn(…) R')");
        return error_expr(b, n.span);
    }
    var expected = found_expected;
    if (is_err(expected)) return error_expr(b, n.span);
    if (expected.data == .optional) expected = expected.data.optional; // ?Fn(…)：按 Fn 查、调用方再包上
    const tt = b.tt();
    var sig: ?*Type = null;
    if (expected.data == .closure) sig = expected.data.closure;
    if (expected.data == .pointer and expected.data.pointer.elem.data == .function) sig = expected.data.pointer.elem;
    const outer_fn = b.func;
    if (outer_fn == null) {
        rep(b, "S005", n.span, $"a lambda goes inside a function");
        return error_expr(b, n.span);
    }
    const s = sig;
    if (s == null) {
        rep(b, "S006", n.span, $"a lambda needs to know its function type here: give the variable a type ('Fn(…) R')");
        return error_expr(b, n.span);
    }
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
    func.* = .{ .decl, .display = decl.name, .symbol = fmt.alloc_print(b.al(), $"{outer_fn.symbol}.l{id}").!, .unit = c.unit, .home = outer_fn.home }; // 跟着所在的函数生成
    var frame = Frame{ .ctx = null, .ctx_type = null };
    var params: List(*hir.Local) = .{};
    var ps: List(*Type) = .{};
    if (!c_ptr) {
        const ctx_t = tt.new_struct();
        const nd = ctx_t.named().!;
        nd.name = fmt.alloc_print(b.al(), $"{func.symbol}.ctx").!;
        nd.display = fmt.alloc_print(b.al(), $"{func.display} context").!;
        nd.state = .resolved;
        nd.unit = c.unit;
        const ctx = hidden_local(b, "__ctx", tt.pointer(ctx_t, true, false, false), n.span);
        ctx.is_param = true;
        params.push(b.al(), ctx).!;
        ps.push(b.al(), ctx.ty).!;
        frame = .{ .ctx, .ctx_type = ctx_t, .boxed = boxed != null };
        if (boxed != null) {
            for l in boxed {
                frame.captured.push(b.al(), l).!;
                ctx_t.data.struct_.fields.push(b.al(), .{ .name = l.name, .ty = l.ty, .span = .{} }).!;
            }
        }
    }
    const errors = c.w.errors;
    var inner = Body{ .x = b.x, .func, .parent = b, .frame = &frame };
    inner.push_scope();
    var patterns: List(ParamPattern) = .{};
    for lp, i in lam.params, [0..) {
        const t = want.params[i];
        if (lp.ty) |tn| {
            const w2 = resolve_type(b.ctx(), tn);
            if (w2 != t and !is_err(w2) and !is_err(t)) rep(b, "S002", tn.span, $"this parameter is {tname(b, t)} here, not {tname(b, w2)}");
        }
        const cap = lp.pattern;
        if (cap.by_ref) rep(b, "S005", cap.span, $"a lambda parameter is a name or a pattern ('|*x|' is for captures of 'for', 'if' and 'switch')");
        const l = mem.create(b.al(), hir.Local).!;
        const pname = if (cap.destructure) fmt.alloc_print(b.al(), $"__arg{i}").! else cap.name;
        l.* = .{ .name = pname, .ty = t, .span = b.at(cap.span), .is_param = true, .hidden = cap.destructure, .param_index = ps.items.len as u32 };
        if (cap.destructure) {
            patterns.push(b.al(), .{ .cap, .local = l }).!; // |.{ .x, .y }|：体的开头拆
        } else if (cap.name != "_") {
            inner.names.push(b.al(), .{ .name = cap.name, .local = l }).!;
        }
        params.push(b.al(), l).!;
        ps.push(b.al(), t).!;
    }
    func.ty = tt.function(ps.items, want.ret);
    func.params = params.to_owned_slice(b.al()).!;
    const body_node = lam.body;
    if (body_node == null) { const outcome: *hir.Expr = error_expr(b, n.span); patterns.deinit(b.al()); ps.deinit(b.al()); return outcome; }
    const blk = new_block(&inner, body_node.span);
    for pp in patterns.items { destructure(&inner, pp.cap, local_ref(&inner, pp.local, pp.cap.span), blk, false); }
    if (body_node.data == .block) {
        push_stmts(&inner, blk, body_node.data.block.stmts);
    } else if (want.ret.data == .void_) {
        if (stmt(&inner, body_node)) |x| blk.stmts.push(b.al(), x).!; // |x| io.print(…)：当语句
    } else {
        blk.stmts.push(b.al(), make_return(&inner, body_node.span, expr(&inner, body_node, want.ret))).!;
    }
    func.body = blk;
    finish_body(&inner, func, n.span, errors);
    func.captured = mem.dupe(b.al(), *hir.Local, frame.captured.items).!; // 调试信息：抓到的变量按原名看（生成时 debug.captured_vars）
    func.captured_by_value = frame.boxed;
    func.nullable_context = !c_ptr and frame.captured.items.len == 0;
    c.w.functions.push(c.w.a, func).!;
    if (c_ptr) { const outcome: *hir.Expr = mk(b, expected, n.span, .{ .fn_ref = func }); patterns.deinit(b.al()); ps.deinit(b.al()); return outcome; };
    if (box_ctx != null) {
        box_ctx.* = frame.ctx_type.!;
        const outcome: *hir.Expr = mk(b, expected, n.span, .{ .make_closure = .{ .func, .ctx = null } });
        patterns.deinit(b.al());
        ps.deinit(b.al());
        return outcome;
    }
    if (frame.captured.items.len == 0) { const outcome: *hir.Expr = mk(b, expected, n.span, .{ .make_closure = .{ .func, .ctx = null } }); patterns.deinit(b.al()); ps.deinit(b.al()); return outcome; };
    // 上下文是这一帧里的一个隐藏变量，放抓到的变量的地址（外层也是 lambda 时从它的上下文拿）
    const ctx_t = frame.ctx_type.!;
    var inits: List(*hir.Expr) = .{};
    for l, j in frame.captured.items, [0..) {
        const place = place_in(b, l, n.span);
        inits.push(b.al(), coerce(b, addr_of(b, place, n.span), ctx_t.data.struct_.fields.items[j].ty)).!;
    }
    const cl = hidden_local(b, "__ctx", ctx_t, n.span);
    const pre = new_block(b, n.span);
    pre.stmts.push(b.al(), var_stmt(b, n.span, cl, mk(b, ctx_t, n.span, .{ .struct_init = inits.to_owned_slice(b.al()).! }))).!;
    const addr = mk(b, tt.pointer(ctx_t, true, false, false), n.span, .{ .addr_of = local_ref(b, cl, n.span) });
    const outcome: *hir.Expr = stmt_expr(b, expected, n.span, pre, mk(b, expected, n.span, .{ .make_closure = .{ .func, .ctx = addr } }));
    patterns.deinit(b.al());
    ps.deinit(b.al());
    return outcome;
}

// ---------------------------------------------------------------- #fn_box / #fn_free（syntax.md 第 13.3 节）

// std.core.mem 的 Allocator（接口）和 Error（错误集）；没 import 时是空的
fn mem_allocator(w: *World) ?*Type {
    const s = std_decl(w, "std.core.mem", "Allocator");
    if (s == null) return null;
    const t = s.ty;
    if (t == null) return null;
    return if (s.kind == .type and t.data == .interface_) t else null;
}

fn mem_error(w: *World) ?*Type {
    const s = std_decl(w, "std.core.mem", "Error");
    if (s == null) return null;
    const t = s.ty;
    if (t == null) return null;
    return if (s.kind == .type and t.data == .error_set) t else null;
}

// 外层（自己和写这一段的那些段）叫 name 的局部变量
fn any_local(b: *Body, name: []const u8) ?*hir.Local {
    var p: ?*Body = b;
    while (p) |o| {
        if (o.find_local(name)) |l| return l;
        p = o.parent;
    }
    return null;
}

// #fn_box(a, [x, y] |e| => …)：要活得比这一帧长的 lambda。列出来的值按值拷进 a 分配的上下文，上下文前面 16 个字节的头
// 记大小和对齐（#fn_free 只拿到 Fn 也知道还多少）；lambda 里只能用列出来的外层变量；结果是 mem.Error!Fn(…)，
// 要知道是哪种 Fn（变量的类型、try / catch 前面的赋值）
pub fn fn_box(b: *Body, n: *ast.Node, bc: ast.BuiltinCall, expected: ?*Type) *hir.Expr {
    const s = n.span;
    if (bc.args.len != 2 or !bc.has_keep or bc.args[1].data != .lambda) {
        rep(b, "S010", s, $"#fn_box takes an allocator and a lambda with the values it keeps: '#fn_box(a, [x, y] |e| => …)'");
        return error_expr(b, s);
    }
    var ct: ?*Type = null;
    if (expected != null) {
        if (expected.data == .closure) ct = expected;
        if (expected.data == .error_union and expected.data.error_union.payload.data == .closure) ct = expected.data.error_union.payload;
    }
    const w = b.x.c.w;
    const tt = b.tt();
    const ai = mem_allocator(w);
    const err = mem_error(w);
    const a = check(b, bc.args[0], null);
    if (is_err(a.ty)) return error_expr(b, s);
    if (ai == null or err == null or a.ty != ai.!) {
        const hint = if (ai != null) "" else " (import std.core.mem)";
        rep(b, "S002", bc.args[0].span, $"#fn_box needs a mem.Allocator first, found {tname(b, a.ty)}{hint}");
        return error_expr(b, s);
    }
    const fn_t = ct;
    if (fn_t == null) {
        rep(b, "S006", s, $"#fn_box needs to know its function type here: give the variable a type ('Fn(…) R')");
        return error_expr(b, s);
    }
    var keep: List(*hir.Local) = .{};
    // lambda 的帧拷了一份
    var vals: List(*hir.Expr) = .{};
    for k in bc.keep {
        const l = any_local(b, k.name);
        if (l == null) {
            rep(b, "S001", k.span, $"unknown local '{k.name}' in the list of #fn_box (it keeps values of local variables)");
            const outcome: *hir.Expr = error_expr(b, s);
            keep.deinit(b.al());
            return outcome;
        }
        l.used = true;
        keep.push(b.al(), l).!;
        vals.push(b.al(), place_in(b, l, k.span)).!; // 在这里算（lambda 里的 #fn_box 从外一层的上下文拿）
    }
    var ctx_t: *Type = tt.error_t;
    const made = lambda_with(b, bc.args[1], bc.args[1].data.lambda, fn_t, keep.items, &ctx_t);
    if (is_err(made.ty) or made.data != .make_closure) { const outcome: *hir.Expr = error_expr(b, s); keep.deinit(b.al()); return outcome; };
    const it = ai.!.data.interface_;
    const alloc_slot = it.method_index("alloc");
    if (alloc_slot == null) { const outcome: *hir.Expr = error_expr(b, s); keep.deinit(b.al()); return outcome; }
    const alloc_sig = iface_slot_sig(w, it, alloc_slot);
    const eut = tt.error_union(err.!, fn_t);
    const size = types.type_size(&tt.layout, ctx_t);
    const align = #max(types.type_align(&tt.layout, ctx_t), 16);
    const bytes = tt.pointer(tt.u8_t(), false, true, false);
    const pre = new_block(b, s);
    const av = hoist(b, a, pre, "__alloc");
    const p = hidden_local(b, "__box", alloc_sig.data.function.ret, s);
    const ic = mem.create(b.al(), hir.IfaceCall).!;
    const alloc_args = [_]*hir.Expr{ num(b, s, 16 + size), num(b, s, align) };
    ic.* = .{ .iface = av, .slot = alloc_slot as u32, .sig = alloc_sig, .args = mem.dupe(b.al(), *hir.Expr, &alloc_args).! };
    pre.stmts.push(b.al(), var_stmt(b, s, p, mk(b, alloc_sig.data.function.ret, s, .{ .iface_call = ic }))).!;
    const r = hidden_local(b, "__boxed", eut, s);
    r.is_mut = true;
    pre.stmts.push(b.al(), var_stmt(b, s, r, null)).!;
    // 要不到：error.out_of_memory
    w.note_error("out_of_memory");
    const none = new_block(b, s);
    const oom = mk(b, eut, s, .{ .err_wrap_err = mk(b, err.!, s, .{ .error_const = "out_of_memory" }) });
    none.stmts.push(b.al(), st(b, s, .{ .assign = .{ .lhs = local_ref(b, r, s), .rhs = oom } })).!;
    // 头：大小、对齐；上下文在头后面，放拷的值
    const got = new_block(b, s);
    const raw = mk(b, bytes, s, .{ .opt_value = .{ .opt = local_ref(b, p, s), .checked = false } });
    got.stmts.push(b.al(), st(b, s, .{ .assign = .{ .lhs = word_at(b, s, raw), .rhs = num(b, s, size) } })).!;
    got.stmts.push(b.al(), st(b, s, .{ .assign = .{ .lhs = word_at(b, s, byte_at(b, s, raw, 8)), .rhs = num(b, s, align) } })).!;
    const ctx_ptr = tt.pointer(ctx_t, false, false, false);
    const cl = hidden_local(b, "__ctx", ctx_ptr, s);
    got.stmts.push(b.al(), var_stmt(b, s, cl, mk(b, ctx_ptr, s, .{ .cast = .{ .kind = .ptr_cast, .value = byte_at(b, s, raw, 16) } }))).!;
    const whole = mk(b, ctx_t, s, .{ .deref = local_ref(b, cl, s) });
    got.stmts.push(b.al(), st(b, s, .{ .assign = .{ .lhs = whole, .rhs = mk(b, ctx_t, s, .{ .struct_init = vals.to_owned_slice(b.al()).! }) } })).!;
    const cc = mk(b, tt.pointer(ctx_t, true, false, false), s, .{ .cast = .{ .kind = .slice_to_const, .value = local_ref(b, cl, s) } });
    const closure = mk(b, fn_t, s, .{ .make_closure = .{ .func = made.data.make_closure.func, .ctx = cc } });
    got.stmts.push(b.al(), st(b, s, .{ .assign = .{ .lhs = local_ref(b, r, s), .rhs = mk(b, eut, s, .{ .err_wrap_ok = closure }) } })).!;
    const has = mk(b, tt.bool_t, s, .{ .opt_has = local_ref(b, p, s) });
    pre.stmts.push(b.al(), st(b, s, .{ .if_ = .{ .cond = has, .then = st(b, s, .{ .block = got }), .otherwise = st(b, s, .{ .block = none }) } })).!;
    const res = stmt_expr(b, eut, s, pre, local_ref(b, r, s));
    const outcome: *hir.Expr = if (expected != null and expected.!.data == .error_union) coerce(b, res, expected.!) else res;
    keep.deinit(b.al());
    return outcome;
}

// #fn_free(a, f)：还回 #fn_box 分配的上下文（头里记着大小和对齐）
pub fn fn_free(b: *Body, n: *ast.Node, bc: ast.BuiltinCall) *hir.Expr {
    const s = n.span;
    if (bc.args.len != 2) {
        rep(b, "S010", s, $"#fn_free takes the allocator and the Fn from #fn_box: '#fn_free(a, f)'");
        return error_expr(b, s);
    }
    const w = b.x.c.w;
    const tt = b.tt();
    const ai = mem_allocator(w);
    const a = check(b, bc.args[0], null);
    const f = check(b, bc.args[1], null);
    if (is_err(a.ty) or is_err(f.ty)) return error_expr(b, s);
    if (ai == null or a.ty != ai.!) {
        rep(b, "S002", bc.args[0].span, $"#fn_free needs the mem.Allocator the Fn was boxed with, found {tname(b, a.ty)}");
        return error_expr(b, s);
    }
    if (f.ty.data != .closure) {
        rep(b, "S002", bc.args[1].span, $"#fn_free takes an Fn from #fn_box, found {tname(b, f.ty)}");
        return error_expr(b, s);
    }
    const it = ai.!.data.interface_;
    const free_slot = it.method_index("free");
    if (free_slot == null) return error_expr(b, s);
    const free_sig = iface_slot_sig(w, it, free_slot);
    const bytes = tt.pointer(tt.u8_t(), false, true, false);
    const pre = new_block(b, s);
    const av = hoist(b, a, pre, "__alloc");
    const raw = hidden_local(b, "__box", bytes, s);
    const ctx = mk(b, bytes, s, .{ .cast = .{ .kind = .closure_ctx, .value = f } });
    pre.stmts.push(b.al(), var_stmt(b, s, raw, mk(b, bytes, s, .{ .binary = .{ .op = .sub, .lhs = ctx, .rhs = num(b, s, 16) } }))).!;
    const size = word_at(b, s, local_ref(b, raw, s));
    const align = word_at(b, s, byte_at(b, s, local_ref(b, raw, s), 8));
    const total = mk(b, tt.usize_t(), s, .{ .binary = .{ .op = .add, .lhs = size, .rhs = num(b, s, 16) } });
    const ic = mem.create(b.al(), hir.IfaceCall).!;
    const free_args = [_]*hir.Expr{ local_ref(b, raw, s), total, align };
    ic.* = .{ .iface = av, .slot = free_slot as u32, .sig = free_sig, .args = mem.dupe(b.al(), *hir.Expr, &free_args).! };
    pre.stmts.push(b.al(), st(b, s, .{ .expr = mk(b, free_sig.data.function.ret, s, .{ .iface_call = ic }) })).!;
    return stmt_expr(b, tt.void_t, s, pre, null);
}

fn num(b: *Body, s: ast.Span, v: u64) *hir.Expr {
    return mk(b, b.tt().usize_t(), s, .{ .int = v as i512 });
}

// p + off（p 是 [*]u8）
fn byte_at(b: *Body, s: ast.Span, p: *hir.Expr, off: u64) *hir.Expr {
    return mk(b, p.ty, s, .{ .binary = .{ .op = .add, .lhs = p, .rhs = num(b, s, off) } });
}

// p 处的一个 usize（头里的大小、对齐）
fn word_at(b: *Body, s: ast.Span, p: *hir.Expr) *hir.Expr {
    const tt = b.tt();
    const word = tt.pointer(tt.usize_t(), false, false, false);
    return mk(b, tt.usize_t(), s, .{ .deref = mk(b, word, s, .{ .cast = .{ .kind = .ptr_cast, .value = p } }) });
}

// 一个函数（具名的、别的模块的、类型上的方法）当值：交给 Fn 的用转接函数，交给 *fn 的是它的地址，没有期望的类型时是 Fn(…) R
pub fn fn_value_of(b: *Body, f: *hir.Function, name: []const u8, span: ast.Span, expected0: ?*Type) *hir.Expr {
    const sig = f.ty;
    if (sig == null) return error_expr(b, span);
    var expected = expected0;
    if (expected != null and expected.!.data == .optional) expected = expected.!.data.optional;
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
    const sig = f.ty.!.data.function;
    const fn_ = mem.create(b.al(), hir.Function).!;
    fn_.* = .{ .decl = f.decl, .display = f.display, .symbol = fmt.alloc_print(b.al(), $"{f.symbol}.fn").!, .unit = c.unit, .home = f.home, .udas = f.udas }; // 属性跟着（#attr(f, T)）；跟着原函数生成
    var params: List(*hir.Local) = .{};
    var ps: List(*Type) = .{};
    const span = f.decl.name_span;
    const ctx = mem.create(b.al(), hir.Local).!;
    ctx.* = .{ .name = "__ctx", .ty = tt.pointer(tt.u8_t(), true, false, false), .span = .{ .unit = f.unit, .begin = span.begin, .end = span.end }, .is_param = true, .hidden = true };
    params.push(b.al(), ctx).!;
    ps.push(b.al(), ctx.ty).!;
    var args: List(*hir.Expr) = .{};
    for pt, i in sig.params, [0..) {
        const l = mem.create(b.al(), hir.Local).!;
        l.* = .{ .name = fmt.alloc_print(b.al(), $"a{i}").!, .ty = pt, .span = ctx.span, .is_param = true, .hidden = true, .param_index = ps.items.len as u32 };
        params.push(b.al(), l).!;
        ps.push(b.al(), pt).!;
        args.push(b.al(), mk_at(b, pt, ctx.span, .{ .local = l })).!;
    }
    fn_.ty = tt.function(ps.items, sig.ret);
    fn_.nullable_context = true;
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
    const exit_value = fn_;
    ps.deinit(b.al());
    return exit_value;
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
    const s = sig;
    if (s == null) {
        b.x.c.err("S011", callee.span, fmt.alloc_print(b.al(), $"this is {tname(b, callee.ty)}, not a function, so it can't be called").!);
        return error_expr(b, n.span);
    }
    const want = s.data.function;
    if (args.len != want.params.len) {
        const plural = if (want.params.len == 1) "" else "s";
        rep(b, "S010", n.span, $"this {tname(b, callee.ty)} takes {want.params.len} argument{plural}, got {args.len}");
        return error_expr(b, n.span);
    }
    var out: List(*hir.Expr) = .{};
    for a, i in args, [0..) { out.push(b.al(), expr(b, a, if (want.params[i] == tt.per_paste()) null else want.params[i])).!; }
    const lowered = if (closure) with_ctx(b, s) else s;
    const cv = mem.create(b.al(), hir.CallValue).!;
    cv.* = .{ .callee, .lowered, .closure, .args = out.to_owned_slice(b.al()).! };
    return mk(b, want.ret, n.span, .{ .call_value = cv });
}

// 插值字符串和参数类型随调用点变化的泛型回调需要在调用处特化。
const PastedBody = struct { name: []const u8, node: *ast.Node, sig: *Type };

pub const Paste = struct {
    func: *hir.Function,
    caller: *Body, // 调用处（块回到这里查）
    bodies: List(PastedBody) = .{},
    interps: List(InterpArg) = .{}, // fmt.Interp 参数拿到的插值字符串
    result: ?*hir.Local = null, // 结果（void / noreturn 的没有）
    exit: *hir.While, // fn 的 return：写结果、跳出
};

pub fn find_pasted(pf: *Paste, name: []const u8) ?*PastedBody {
    for *pb in pf.bodies.items {
        if (pb.name == name) return pb;
    }
    return null;
}

fn generic_callback(b: *Body, t: *Type) bool {
    if (t.data != .closure) return false;
    for pt in t.data.closure.data.function.params { if (pt == b.tt().per_paste()) return true; }
    return false;
}

fn wants_paste(b: *Body, func: *hir.Function) bool {
    if (!func.comptime_only or func.ty == null or func.decl.body == null) return false;
    for p in func.ty.!.data.function.params { if (is_interp(p) or generic_callback(b, p)) return true; }
    return false;
}

// LSP：没有留下调用的 HIR 的调用（贴进来的、折成常量的），被调的名字在这里记（着色、跳转、找引用）
fn index_callee(b: *Body, c: ast.Call, func: *hir.Function) void {
    switch (c.callee.data) {
        .ident => code_index.index_fn_use(b.x.c, b.at(c.callee.span), func),
        .field => |fl| code_index.index_fn_use(b.x.c, b.at(fl.name_span), func),
        else => {},
    }
}

// 提前求出普通参数，只有插值和待特化的闭包需要保留语法树。
// pre 是泛型调用里已经查过的实参（按运行时的参数排，没有的是 null）
pub fn paste_call(b: *Body, n: *ast.Node, func: *hir.Function, self_arg: ?*hir.Expr, c: ast.Call, pre: []const ?*hir.Expr) *hir.Expr {
    const f = func.decl;
    index_callee(b, c, func); // 贴进来的没有调用的 HIR
    const sig = func.ty.!.data.function;
    const tt = b.tt();
    const self_n: usize = if (self_arg != null) 1 else 0;
    // 运行时的参数和它们的实参：编译期的参数也写在实参里（simd.each(8, xs, ys)），按位置对上、跳过它们；
    // self 的实参在 self_arg 中。
    var rparams: List(*ast.Param) = .{};
    var rargs: List(?*ast.Node) = .{};
    var rdecl: List(usize) = .{}; // 运行时参数在声明里是第几个（取默认值用）
    for *p, k in f.params, [0..) {
        if (compile_time_param(p.*)) continue;
        rparams.push(b.al(), p).!;
        rdecl.push(b.al(), k).!;
        rargs.push(b.al(), if (k < self_n) null else if (k - self_n < c.args.len) c.args[k - self_n] else null).!;
    }
    const total = self_n + c.args.len;
    var missing_ok = total <= f.params.len;
    for p in f.params[#min(total, f.params.len)..] { missing_ok = missing_ok and p.value != null; }
    if (!missing_ok) {
        rep(b, "S010", n.span, $"'{func.display}' takes {f.params.len - self_n} arguments, got {total - self_n}");
        const exit_value: *hir.Expr = error_expr(b, n.span);
        rdecl.deinit(b.al());
        rargs.deinit(b.al());
        rparams.deinit(b.al());
        return exit_value;
    }
    const errors_at_start = b.x.c.w.mark();
    const exit = new_while(b);
    exit.once = true;
    var pf = Paste{ .func, .caller = b, .exit };
    const blk = new_block(b, n.span);
    blk.inlined = func;
    blk.call_site = b.at(n.span);
    var binds: List(*hir.Local) = .{};
    const run_paste_call: Fn() *hir.Expr = || => {
        for pt, i in sig.params, [0..) {
            const arg = rargs.items[i];
            const p = rparams.items[i];
            if (is_interp(pt) and arg != null) { // fmt.Interp：插值字符串留着等 #write 展开（洞到时候回到这里查），别的要是一个字符串
                const a = arg.!;
                if (a.data == .istring) {
                    pf.interps.push(b.al(), .{ .name = p.name, .parts = a.data.istring }).!;
                    continue;
                }
                if (a.data == .ident and b.paste != null) { // 外层 fn 的 Interp 原样转交下去：洞还在最初的调用处算
                    if (find_interp(b.paste.!, a.data.ident)) |outer| {
                        pf.interps.push(b.al(), .{ .name = p.name, .parts = outer.parts, .value = outer.value, .at = outer.at orelse b.paste.!.caller }).!;
                        continue;
                    }
                }
                const v0 = check(b, a, null);
                var v = v0;
                if (v.ty.data == .pointer and !v.ty.data.pointer.many and v.ty.data.pointer.elem.data == .array) v = coerce(b, v, tt.slice(v.ty.data.pointer.elem.data.array.elem, true)); // &buf
                if (is_err(v.ty)) return error_expr(b, n.span);
                if (is_interp(v.ty)) { // fn 自己的体按普通函数查的那一遍：它的 fmt.Interp 参数交下去，只查不展开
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
            if (generic_callback(b, pt)) {
                if (arg == null or arg.!.data != .lambda) {
                    rep(b, "S026", n.span, $"'{p.name}' needs a lambda whose parameter types can be inferred at each call");
                    return error_expr(b, n.span);
                }
                pf.bodies.push(b.al(), .{ .name = p.name, .node = arg.!, .sig = pt.data.closure }).!;
                continue;
            }
            const given = if (i < pre.len) pre[i] else null;
            var v: *hir.Expr = undefined;
            if (i < self_n) {
                v = coerce(b, self_arg.!, pt);
            } else if (given != null) {
                v = coerce(b, given, pt);
            } else if (arg != null) {
                v = expr(b, arg, pt);
            } else { // 没给：默认值（#src() 是调用处）
                const d = call_default(b, func, i, rdecl.items[i], n.span);
                if (d == null) return error_expr(b, n.span); // 默认值报过错
                v = coerce(b, d, pt);
            }
            const l = mem.create(b.al(), hir.Local).!;
            // 参数的声明属于被展开的函数。实参表达式 v 保留调用方自己的源码位置。
            l.* = .{ .name = p.name, .ty = v.ty, .span = b.x.c.at_unit(func.unit, p.span) };
            const binding = var_stmt(b, p.span, l, v);
            binding.span = l.span;
            blk.stmts.push(b.al(), binding).!;
            binds.push(b.al(), l).!;
        }
        const ret = sig.ret;
        if (ret.data != .void_ and ret.data != .noreturn and !is_err(ret)) {
            const r = hidden_local(b, "__inline", ret, n.span);
            r.is_mut = true;
            pf.result = r;
            blk.stmts.push(b.al(), var_stmt(b, n.span, r, null)).!;
        }
        // fn 的体：在它所在的模块里、带着它的绑定查；作用域只有参数，没有循环
        var ib = Body{ .x = .{ .c = &b.x.c.w.mods[func.unit], .owner = func.owner, .env = func.env, .self_t = func.self_t, .iface = func.iface, .bounds = func.bounds }, .func = b.func, .paste = &pf };
        ib.push_scope();
        for l in binds.items { ib.names.push(b.al(), .{ .name = l.name, .local = l }).!; }
        // 体的位置在 fn 自己的模块里（经 ib 换算：b 的是调用方的模块）——覆盖率的区域、调试信息记在它的文件里（同 C++ 版：位置带着文件）
        const fbody = f.body.!;
        const inner = new_block(&ib, fbody.span);
        push_stmts(&ib, inner, fbody.data.block.stmts);
        // anyerror!void 走到末尾：结果是没错
        const whole = hir.Stmt{ .span = ib.at(fbody.span), .data = .{ .block = inner } };
        if (ret.data == .error_union and ret.data.error_union.payload.data == .void_ and !terminates(&whole)) {
            inner.stmts.push(b.al(), st(b, n.span, .{ .assign = .{ .lhs = local_ref(b, pf.result.!, n.span), .rhs = mk(b, ret, n.span, .{ .err_wrap_ok = null }) } })).!;
        }
        exit.body = st(&ib, fbody.span, .{ .block = inner });
        blk.stmts.push(b.al(), st(b, n.span, .{ .while_ = exit })).!;
        // fn 自己的体里、贴到这里才出的错：报在调用处（它自己的体另外按普通函数查过）
        retarget(b, errors_at_start.diags, func, n.span);
        const value = if (pf.result) |r| local_ref(b, r, n.span) else mk(b, if (is_err(ret)) tt.error_t else ret, n.span, .undef);
        return stmt_expr(b, value.ty, n.span, blk, value);
    };
    const outcome = run_paste_call();
    binds.deinit(b.al());
    rdecl.deinit(b.al());
    rargs.deinit(b.al());
    rparams.deinit(b.al());
    return outcome;
}

// first 以后报在 fn 的声明里的改报在调用处，说法前面说明是贴的时候出的
fn retarget(b: *Body, first: usize, func: *hir.Function, at: ast.Span) void {
    const fb = func.decl.body;
    if (fb == null) return;
    const w = b.x.c.w;
    const to = b.at(at);
    for *d in w.diags.items[first..] {
        if (d.span.unit != func.unit or d.span.begin < func.decl.name_span.begin or d.span.end > fb.span.end) continue;
        d.span = to;
        d.message = fmt.alloc_print(w.a, $"'{func.display}' can't be pasted here: {d.message}").!;
    }
}

// 每次调用分别定参数类型，再按普通闭包检查和调用。return 和循环 始终属于 lambda。
fn paste_body(b: *Body, n: *ast.Node, pf: *Paste, pb: *PastedBody, args: []*ast.Node) *hir.Expr {
    const sig = pb.sig.data.function;
    if (args.len != sig.params.len) {
        rep(b, "S010", n.span, $"this takes {sig.params.len} arguments, got {args.len}");
        return error_expr(b, n.span);
    }
    const tt = b.tt();
    const values = mem.alloc(b.al(), *hir.Expr, args.len).!;
    const params = mem.alloc(b.al(), *Type, args.len).!;
    for a, i in args, [0..) {
        const want: ?*Type = if (sig.params[i] == tt.per_paste()) null else sig.params[i];
        const v = expr(b, a, want);
        if (v.ty.is_untyped()) {
            rep(b, "S026", a.span, $"a generic callback argument needs a type, e.g. '3 as i32'");
            return error_expr(b, n.span);
        }
        values[i] = v;
        params[i] = v.ty;
    }
    const concrete = tt.function(params, sig.ret);
    const callee = expr(pf.caller, pb.node, tt.closure(concrete));
    if (is_err(callee.ty)) return error_expr(b, n.span);
    const cv = mem.create(b.al(), hir.CallValue).!;
    cv.* = .{ .callee, .lowered = with_ctx(b, concrete), .closure = true, .args = values };
    return mk(b, sig.ret, n.span, .{ .call_value = cv });
}

// fn 的体里的 return：写结果、跳出贴进来的代码
pub fn paste_return(b: *Body, pf: *Paste, n: *ast.Node, value: ?*ast.Node) *hir.Stmt {
    const blk = new_block(b, n.span);
    const ret = pf.func.ty.!.data.function.ret;
    var v: ?*hir.Expr = null;
    if (value != null) {
        if (ret.data == .void_) {
            rep(b, "S002", value.span, $"'{pf.func.display}' returns void; remove the value");
        } else {
            v = expr(b, value, ret);
        }
    } else if (empty_return(b, ret, n.span)) |ok| {
        v = ok;
    } else if (ret.data != .void_ and !is_err(ret)) {
        rep(b, "S002", n.span, $"'{pf.func.display}' returns {tname(b, ret)}; 'return' needs a value");
    }
    if (v) |x| {
        if (pf.result) |r| {
            blk.stmts.push(b.al(), st(b, n.span, .{ .assign = .{ .lhs = local_ref(b, r, n.span), .rhs = x } })).!;
        }
    }
    blk.stmts.push(b.al(), st(b, n.span, .{ .break_ = .{ .target = pf.exit } })).!;
    return st(b, n.span, .{ .block = blk });
}
